#!/usr/bin/env python3
"""E5: retention gate and invalidation (design note 7, E5; H8, H12).

Every case starts from a fresh two-store CWAL set with replication enabled,
lets the producer bootstrap both stores and copy everything (two hashed
cuts), then stops the producer, so every later frame is uncopied.

Cases:
  policy-invalidate  under the copy-lag limit a RESTART/TRUNCATE is refused;
                     at the limit the invalidation is recorded and the gate
                     released; the producer then stops with a stable error.
  policy-retain      refused at any lag; the WAL keeps its frames.
  policy-backpressure writes fail once the lag reaches the limit; a producer
                     copy unblocks them.
  bypass (H8)        with uncopied frames: an extension-style
                     sqlite3_wal_checkpoint_v2(TRUNCATE), the pragma,
                     finishUnbind (unbindNamedStore) and the last close.
  crash (H12)        SIGKILL before, between and after the invalidation's
                     in-memory write and its msync.
  adopt-io           a generation adoption that fails with Io inside the gate
                     (fault injection): the gate must not release.
After each case the producer copies whatever is left (when the history is
still valid) and verify_e3.py replays the history against the producer's
page hashes: any frame lost without an invalidation shows as a mismatch.

usage: run_e5.py <zova-repl binary> <work dir> [case ...]
"""
import os, re, shutil, subprocess, sys

R, W = sys.argv[1], sys.argv[2]
only = sys.argv[3:]
HERE = os.path.dirname(os.path.abspath(__file__))
VERIFY = os.path.join(HERE, "..", "e3", "verify_e3.py")
results, problems = [], []


def run(args, env=None, timeout=600):
    e = dict(os.environ)
    for k in ("REPL_FAULT", "REPL_CRASH_INVAL"):
        e.pop(k, None)
    if env:
        e.update(env)
    p = subprocess.run([R] + args, env=e, capture_output=True, text=True, timeout=timeout)
    return p.returncode, (p.stdout + p.stderr).strip()


class Case:
    def __init__(self, name, policy, limit=0):
        self.name = name
        self.d = os.path.join(W, name)
        shutil.rmtree(self.d, ignore_errors=True)
        os.makedirs(self.d)
        self.m = os.path.join(self.d, "m.zova")
        self.log = []
        for a in (["create", self.m, "2"], ["enable", self.m, policy, str(limit)]):
            rc, out = run(a)
            if rc != 0:
                raise SystemExit(f"{name}: {a[0]} failed: {out}")
        self.produce(2)

    def produce(self, cuts):
        rc, out = run(["produce", self.m, "1000", str(cuts), "hash"])
        self.step(f"produce {cuts}", rc, out.splitlines()[-1] if out else "")
        return rc, out

    def e5(self, *a, env=None):
        rc, out = run(["e5", self.m] + list(a), env=env)
        self.step(" ".join(a) + (f" {env}" if env else ""), rc, out.splitlines()[-1] if out else "")
        return rc, out

    def status(self):
        rc, out = run(["status", self.m])
        first = out.splitlines()[0] if out else ""
        self.step("status", rc, first)
        return dict(kv.split("=") for kv in first.split() if "=" in kv)

    def wal(self):
        sizes = {}
        for f in sorted(os.listdir(self.d)):
            if f.endswith(".zova-wal"):
                sizes[f.replace("m.", "").replace(".zova-wal", "") or "main"] = os.path.getsize(os.path.join(self.d, f))
        self.step("wal bytes", 0, " ".join(f"{a}={b}" for a, b in sizes.items()))
        return sizes

    def verify(self):
        p = subprocess.run([sys.executable, VERIFY, self.m + "-repl"], capture_output=True, text=True)
        out = (p.stdout + p.stderr).strip()
        self.step("verify_e3", p.returncode, " | ".join(out.splitlines()[:3]))
        return p.returncode, out

    def step(self, what, rc, out):
        self.log.append(f"  {what}: rc={rc} {out}")

    def done(self, verdict, ok):
        results.append((self.name, verdict, ok))
        print(f"{self.name}: {'ok' if ok else 'PROBLEM'}: {verdict}")
        print("\n".join(self.log), flush=True)
        if not ok:
            problems.append(self.name)


def ms(out):
    m = re.search(r"ms=(\d+)", out)
    return int(m.group(1)) if m else -1


def want(name):
    return not only or name in only


# -- Policies ---------------------------------------------------------------------------
# A public RESTART/TRUNCATE checkpoint copies inline before the gate
# (replCopyLive), so with the producer stopped the copy lag builds up through
# the writers' own WAL restarts, which the gate checks without copying.
if want("policy-invalidate"):
    c = Case("policy-invalidate", "invalidate", 200)
    c.e5("write", "20", "multi")
    rc, out1 = c.e5("ckpt", "truncate")
    st1 = c.status()
    c.e5("write", "400", "multi")
    st2 = c.status()
    w = c.wal()
    rc, out2 = c.e5("ckpt", "truncate")
    rc, pout = c.produce(1)
    ok = st1["invalid"] == "0" and int(st1["inline"]) > 0 and st2["invalid"] == "1" and st2["reason"] == "1" and rc == 3
    c.done(f"a checkpoint copies inline (inline={st1['inline']}, {ms(out1)} ms); writer restarts at the limit invalidate (reason copy_lag, slot {st2['slot']}); producer stops rc={rc}", ok)

if want("policy-retain"):
    c = Case("policy-retain", "retain", 0)
    c.e5("write", "400", "multi")
    st = c.status()
    w = c.wal()
    rc, out = c.e5("ckpt", "truncate")
    after = c.wal()
    c.produce(1)
    vr, _ = c.verify()
    grown = max(w.values()) > 4096 * 1000
    ok = st["invalid"] == "0" and int(st["refusals"]) > 0 and "busy=0" in out and vr == 0
    c.done(f"writer restarts refused ({st['refusals']}), WAL grows to {max(w.values())} bytes; a checkpoint copies inline and truncates ({ms(out)} ms); history verifies", ok)

if want("policy-backpressure"):
    c = Case("policy-backpressure", "backpressure", 100)
    rc, out = c.e5("write", "400", "multi")
    st = c.status()
    blocked = "err=none" not in out
    c.produce(1)
    rc2, out2 = c.e5("write", "10", "multi")
    vr, _ = c.verify()
    ok = blocked and int(st.get("backpressure", 0)) > 0 and "err=none" in out2 and st["invalid"] == "0" and vr == 0
    c.done(f"writes blocked at the limit ({out.split('e5 ')[-1]}); unblocked after a copy; history verifies", ok)

# -- H8: other checkpoint paths with uncopied frames --------------------------------
if want("bypass"):
    c = Case("bypass", "retain", 0)
    c.e5("write", "50", "multi")
    w0 = c.wal()
    outs = {}
    for a in (("sql", "0"), ("sql", "1"), ("pragma", "0"), ("pragma", "1")):
        rc, out = c.e5(*a)
        outs[" ".join(a)] = out
    w1 = c.wal()
    rc, ub = c.e5("unbind", "1")
    stu = c.status()
    w2 = c.wal()
    rc, cl = c.e5("close", "5")
    w3 = c.wal()
    c.produce(1)
    vr, vout = c.verify()
    sql_held = w1 == w0
    close_kept = w3.get("zova-wal", 0) > 0
    ok = sql_held and close_kept and vr == 0 and stu["invalid"] == "0"
    c.done(f"raw/pragma checkpoints held the WAL={sql_held}; unbind: {ub.split('e5 ')[-1]}; last close kept WALs={close_kept}; verify rc={vr}", ok)

# -- H12: crash around the invalidation write -------------------------------------
# The invalidation happens in the writer whose restart reaches the limit.
for at in ("before", "unsynced", "after"):
    name = f"crash-{at}"
    if not want(name):
        continue
    c = Case(name, "invalidate", 100)
    rc, out = c.e5("write", "400", "multi", env={"REPL_CRASH_INVAL": at})
    killed = rc == -9
    st = c.status()
    w = c.wal()
    prc, _ = c.produce(1)
    vr = None
    if st["invalid"] == "0":
        vr, _ = c.verify()
    else:
        c.e5("ckpt", "truncate")
    st2 = c.status()
    # Killed before the record: nothing was released, the producer copies
    # everything and the history verifies. Killed after it (or with the
    # store still unsynced, which a process crash keeps): the history is
    # invalid and the producer stops with the stable error.
    if at == "before":
        ok = killed and st["invalid"] == "0" and prc == 0 and vr == 0
    else:
        ok = killed and st["invalid"] == "1" and prc == 3 and st2["invalid"] == "1"
    c.done(f"killed={killed}; invalid after the crash={st['invalid']}; producer rc={prc}; verify rc={vr}", ok)

# -- Fault: generation adoption fails with Io inside the gate --------------------------
if want("adopt-io"):
    c = Case("adopt-io", "invalidate", 0)
    c.e5("ckpt", "truncate")  # everything copied: sealed, WAL emptied
    c.wal()
    f = {"REPL_FAULT": "adopt-io"}
    c.e5("write", "10", "multi", env=f)  # a new generation nobody adopts
    w0 = c.wal()
    rc, out = c.e5("ckpt", "truncate", env=f)
    w1 = c.wal()
    st = c.status()
    c.e5("write", "5", "multi")
    c.produce(2)
    st2 = c.status()
    vr, vout = c.verify()
    released = w1 != w0
    silent = released and st["invalid"] == "0" and (vr != 0 or st2["invalid"] == "0")
    ok = (not released or st["invalid"] == "1") and (vr == 0 or st2["invalid"] == "1")
    c.done(f"gate released the restart={released}; invalid after={st['invalid']}/{st2['invalid']}; verify rc={vr}" + ("; FRAMES LOST WITHOUT INVALIDATION" if silent and vr != 0 else ""), ok)

print(f"cases={len(results)} problems={len(problems)} {' '.join(problems)}")
sys.exit(1 if problems else 0)
