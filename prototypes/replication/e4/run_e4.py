#!/usr/bin/env python3
"""E4: standby crash matrix on the real CWAL engine (design note 7, E4).

For one envelope k of each class (ordinary multi-member, shrink, growth,
membership change, slot reuse), the standby is rebuilt to k-1 and killed
(SIGKILL) at each point of k's apply: after-receive, mid-apply,
before-commit, inside COMMIT (every CWAL event d until the commit completes),
after-commit, mid-record (torn record write) and after-record. After each
crash:
  1. a recovery-only run must recover to exactly k (k was durably received,
     so redo applies it) with every member byte-identical to the source's
     digest at k and integrity_check ok;
  2. a continuation run to k+3 must verify the same way.
Then the hazards of recovery itself:
  - crashes inside redo, repeated (three stored envelopes, a crash in the
    COMMIT of each in turn);
  - a crash at each CWAL event of recovery's open after a torn commit;
  - a lagging record (an older valid record over newer applied members);
  - a missing sidecar and a corrupt stored envelope (stable refusal, exit 4);
  - REPL_H2=1: recovery keeps CWAL's marker rollback (hypothesis H2).

usage: run_e4.py <standby binary> <envelope dir> <work dir> [--quick]
"""
import os, shutil, struct, subprocess, sys

B, E, W = sys.argv[1], sys.argv[2], sys.argv[3]
QUICK = "--quick" in sys.argv
MAX_D = 40 if QUICK else 120
os.makedirs(W, exist_ok=True)
fails = []
counts = {"cells": 0, "crashes": 0, "recovered": 0, "continued": 0, "refusals_expected": 0}


def run(S, upto, crash=None, extra=None):
    env = dict(os.environ)
    env.pop("REPL_CRASH", None)
    if crash:
        env["REPL_CRASH"] = crash
    if extra:
        env.update(extra)
    p = subprocess.run(["eatmydata", B, "run", S, E, str(upto)], env=env, capture_output=True, text=True, timeout=300)
    return p.returncode, p.stdout + p.stderr


def applied_of(out):
    for line in out.splitlines():
        if line.startswith("standby: applied="):
            return int(line.split()[1].split("=")[1]), "verify=ok" in line
    return None, False


def base(S, k):
    shutil.rmtree(S, ignore_errors=True)
    subprocess.run([B, "init", S], check=True)
    if k > 0:
        rc, out = run(S, k)
        a, ok = applied_of(out)
        if rc != 0 or a != k or not ok:
            raise SystemExit(f"base to {k} failed rc={rc}: {out[-400:]}")


def note_fail(cell, msg, out):
    fails.append((cell, msg, out.strip().splitlines()[-3:]))
    print(f"  FAIL {cell}: {msg}")


def recover_and_continue(S, cell, k, last):
    """After a crash: recovery-only run to exactly k, then continue."""
    rc, out = run(S, 0)
    a, ok = applied_of(out)
    if rc != 0 or a != k or not ok:
        note_fail(cell, f"recovery rc={rc} applied={a} (want {k}) verify_ok={ok}", out)
        return False
    counts["recovered"] += 1
    nxt = min(k + 3, last)
    rc, out = run(S, nxt)
    a, ok = applied_of(out)
    if rc != 0 or a != nxt or not ok:
        note_fail(cell, f"continue rc={rc} applied={a} (want {nxt}) verify_ok={ok}", out)
        return False
    counts["continued"] += 1
    return True


def crash_cell(S, k, last, point, d=None, extra=None):
    """Returns 'crash', 'nocrash' or 'fail'."""
    cell = f"k={k} {point}" + (f":{d}" if d is not None else "") + (" H2" if extra else "")
    counts["cells"] += 1
    base(S, k - 1)
    spec = f"{point}:{k}" + (f":{d}" if d is not None else "")
    rc, out = run(S, k, spec, extra)
    if rc not in (-9, 137):
        a, ok = applied_of(out)
        if rc == 0 and a == k and ok:
            return "nocrash"
        note_fail(cell, f"crash run rc={rc} applied={a}", out)
        return "fail"
    counts["crashes"] += 1
    return "crash" if recover_and_continue(S, cell, k, last) else "fail"


# -- Envelope classes ---------------------------------------------------------------

def read_env(k):
    data = open(os.path.join(E, f"{k:08d}.env"), "rb").read()
    magic, _v, kk, n = struct.unpack_from("<4sIQI", data, 0)
    assert magic == b"ZENV" and kk == k
    off, ents = 20, []
    for _ in range(n):
        slot, stream, kind, psz, size, npages = struct.unpack_from("<IIIIII", data, off)
        off += 24 + 32 + npages * (4 + psz)
        ents.append((slot, stream, kind, size, npages))
    return ents


ks = sorted(int(f[:8]) for f in os.listdir(E) if f.endswith(".env"))
last = ks[-1]
prev, last_stream, classes = {}, {}, {}
for k in ks:
    ents = read_env(k)
    cur = {e[0]: e for e in ents}
    tags = set()
    if set(cur) != set(prev):
        tags.add("membership")
    for slot, (s, stream, kind, size, npages) in cur.items():
        if slot in last_stream and last_stream[slot] != stream:
            tags.add("slot-reuse")
        if slot in prev and prev[slot][1] == stream:
            if size < prev[slot][3]:
                tags.add("shrink")
            elif size > prev[slot][3]:
                tags.add("growth")
    if not tags and len(cur) >= 2 and sum(1 for e in ents if e[4] > 0) >= 2:
        tags.add("ordinary")
    for t in tags:
        if k >= 3 and k + 3 <= last:
            classes.setdefault(t, k)
    for slot, e in cur.items():
        last_stream[slot] = e[1]
    prev = cur
print("classes:", " ".join(f"{t}=k{k}" for t, k in sorted(classes.items())))
missing = {"ordinary", "shrink", "growth", "membership", "slot-reuse"} - set(classes)
if missing:
    print("classes without an envelope:", " ".join(sorted(missing)))

S = os.path.join(W, "sb")

# -- 1. Crash points per class ----------------------------------------------------------
for t, k in sorted(classes.items()):
    res = {}
    for point in ("after-receive", "mid-apply", "before-commit", "after-commit", "mid-record", "after-record"):
        res[point] = crash_cell(S, k, last, point)
    d, crashed = 1, 0
    while d <= MAX_D:
        r = crash_cell(S, k, last, "commit", d)
        if r == "nocrash":
            break
        crashed += 1
        d += 1
    res["commit"] = f"d=1..{crashed} crashed, d={d} completes" if d <= MAX_D else f"d=1..{MAX_D} all crashed (cap)"
    print(f"class {t} k={k}: " + ", ".join(f"{p}={r}" for p, r in res.items()), flush=True)

# -- 2. Repeated crashes inside redo ------------------------------------------------------
k = classes.get("membership", classes.get("ordinary"))
base(S, k - 1)
for j in range(k, k + 3):  # three envelopes received but not applied
    shutil.copy(os.path.join(E, f"{j:08d}.env"), os.path.join(S, "sidecar", "env", f"{j:08d}.env"))
redo = []
for j in range(k, k + 3):
    counts["cells"] += 1
    rc, out = run(S, 0, f"commit:{j}:2")
    redo.append(f"crash in redo commit of {j}: rc={rc}")
    if rc not in (-9, 137):
        note_fail(f"redo k={j}", f"expected a crash, rc={rc}", out)
    else:
        counts["crashes"] += 1
rc, out = run(S, 0)
a, ok = applied_of(out)
if rc != 0 or a != k + 2 or not ok:
    note_fail("redo final", f"rc={rc} applied={a} (want {k + 2}) ok={ok}", out)
else:
    counts["recovered"] += 1
print(f"redo: {'; '.join(redo)}; final recovery applied={a} verify_ok={ok}", flush=True)

# -- 3. Crash inside recovery's open, after a torn commit ---------------------------------
k = classes.get("ordinary")
torn = os.path.join(W, "torn")
rec_res = []
for dc in (3, 6):  # two torn points inside COMMIT
    base(S, k - 1)
    rc, out = run(S, k, f"commit:{k}:{dc}")
    if rc not in (-9, 137):
        rec_res.append(f"commit:{dc} did not crash")
        continue
    shutil.rmtree(torn, ignore_errors=True)
    shutil.copytree(S, torn, symlinks=True)
    d = 1
    while d <= MAX_D:
        counts["cells"] += 1
        shutil.rmtree(S, ignore_errors=True)
        shutil.copytree(torn, S, symlinks=True)
        rc, out = run(S, 0, f"recover:0:{d}")
        if rc not in (-9, 137):
            a, ok = applied_of(out)
            if rc != 0 or a != k or not ok:
                note_fail(f"recover commit:{dc} d={d}", f"uncrashed recovery rc={rc} applied={a}", out)
            break
        counts["crashes"] += 1
        if not recover_and_continue(S, f"recover commit:{dc} d={d}", k, last):
            pass
        d += 1
    rec_res.append(f"torn at commit:{dc}: recover d=1..{d - 1} crashed and recovered")
print("recover: " + "; ".join(rec_res), flush=True)

# -- 4. Lagging record ----------------------------------------------------------------------
k = classes.get("membership", classes.get("ordinary"))
base(S, k)
old_rec = open(os.path.join(S, "sidecar", "rec"), "rb").read()
rc, out = run(S, k + 3)
with open(os.path.join(S, "sidecar", "rec"), "wb") as f:
    f.write(old_rec)
counts["cells"] += 1
rc, out = run(S, 0)
a, ok = applied_of(out)
lag = f"record at {k}, members at {k + 3}: rc={rc} applied={a} verify_ok={ok}"
if rc != 0 or a != k + 3 or not ok:
    note_fail("lagging record", lag, out)
print("lagging record: " + lag + " | " + out.strip().splitlines()[-1], flush=True)

# -- 5. Missing sidecar, corrupt stored envelope ---------------------------------------
k = classes.get("ordinary")
base(S, k)
shutil.rmtree(os.path.join(S, "sidecar"))
counts["cells"] += 1
rc, out = run(S, 0)
ms = f"rc={rc} {out.strip().splitlines()[-1]}"
if rc != 4 or "needs bootstrap" not in out:
    note_fail("missing sidecar", ms, out)
else:
    counts["refusals_expected"] += 1
print("missing sidecar: " + ms)
base(S, k - 1)
rc, out = run(S, k, f"after-receive:{k}")
p = os.path.join(S, "sidecar", "env", f"{k:08d}.env")
b = bytearray(open(p, "rb").read())
b[len(b) // 2] ^= 0xFF
open(p, "wb").write(bytes(b))
counts["cells"] += 1
rc, out = run(S, 0)
cs = f"rc={rc} {out.strip().splitlines()[-1]}"
if rc != 4 or "corrupt" not in out:
    note_fail("corrupt stored envelope", cs, out)
else:
    counts["refusals_expected"] += 1
print("corrupt stored envelope: " + cs, flush=True)

# -- 6. H2: CWAL's marker rollback kept in replica recovery ---------------------------
k = classes.get("ordinary")
h2 = {"recovered": 0, "refused": 0, "other": 0}
d = 1
while d <= MAX_D:
    base(S, k - 1)
    rc, out = run(S, k, f"commit:{k}:{d}", {"REPL_H2": "1"})
    if rc not in (-9, 137):
        break
    rc, out = run(S, 0, None, {"REPL_H2": "1"})
    a, ok = applied_of(out)
    if rc == 0 and a == k and ok:
        h2["recovered"] += 1
    elif rc == 4:
        h2["refused"] += 1
        h2.setdefault("example", out.strip().splitlines()[-1])
    else:
        h2["other"] += 1
        h2.setdefault("other_example", f"rc={rc} " + out.strip().splitlines()[-1])
    d += 1
print(f"H2 (marker rollback kept) k={k} commit d=1..{d - 1}: {h2}", flush=True)

print("counts: " + " ".join(f"{a}={b}" for a, b in counts.items()))
print(f"failures: {len(fails)}")
for cell, msg, tail in fails[:30]:
    print(f"  {cell}: {msg} :: {' | '.join(tail)}")
sys.exit(1 if fails else 0)
