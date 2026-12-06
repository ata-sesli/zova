#!/usr/bin/env python3
"""Deterministic reproducer: a solo commit whose WAL sync failed comes back
after a crash, behind a later commit that read its absence (P1 in
notes/cwal-multiwriter-research.md).

Two-file CWAL set: main.db holds a(id, v), s1.db (schema m1) holds b(id, v),
both v = 0. The application keeps a + b <= 1: each transaction sets its own
row to 1 only if both rows are 0.

  t1  update m1.b ... where (select v from main.a) = 0   reads a, writes b
      its WAL sync fails (injected EIO): the commit returns an error
  t2  update main.a ... where (select v from m1.b) = 0   reads b = 0, writes a
      commits
  crash (SIGKILL, page cache kept), reopen alone (recovery)

Whatever t1's outcome, a serial history ends with a + b = 1: t1 failed (a=1,
b=0), or t1 committed before t2 (t2 would have read b = 1: a=0, b=1). If t1
comes back after recovery, the set shows a=1, b=1, a state no serial order
of t1 and t2 produces, and a state that differs from what every reader saw
before the crash (a=1, b=0).

usage: repro_solo_sync_failure.py [--bin PATH] [--work DIR] [--fail-at N]
                                  [--mutate LIST] [--end crash|powerloss]
                                  [--seed N] [--sticky]
--end powerloss ends the writer with the harness's simulated power cut
(CWAL_POWERLOSS=1, seed --seed) instead of SIGKILL; --sticky fails every
WAL sync after the first failing one too (t2 then fails as well).
Exit 0: the set ends consistent (a=1, b=0). Exit 1: the defect reproduced.
Needs a binary built with test hooks (Zig 0.17):
  zig build -Dimpl=integrated -Dtest-hooks=true -p zig-out-int-hooks
Before the fix it exits 1; after it, 0, and 1 again with
--mutate no-rollback-discard. `torture.py --only solosync` sweeps every
failure position, layouts, power loss and failed truncations.
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))


def nexec(bin_, d, lines, env=None):
    e = {k: v for k, v in os.environ.items() if not k.startswith("CWAL_")}
    e.update({k: str(v) for k, v in (env or {}).items()})
    p = subprocess.run([bin_, "nexec", d, "--files", "2"], input="\n".join(lines) + "\n",
                       capture_output=True, text=True, env=e, timeout=60)
    return p.returncode, p.stdout.split("\n"), p.stderr


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", default=os.path.join(HERE, "zig-out-int-hooks", "bin", "cwal"))
    ap.add_argument("--work", default=None)
    ap.add_argument("--mutate", default="", help="CWAL_MUTATE for the failing writer")
    ap.add_argument("--fail-at", type=int, default=4, help="which WAL sync fails")
    ap.add_argument("--end", choices=("crash", "powerloss"), default="crash")
    ap.add_argument("--seed", type=int, default=1, help="power-loss seed")
    ap.add_argument("--sticky", action="store_true", help="CWAL_FAIL_STICKY=1")
    a = ap.parse_args()
    work = a.work or tempfile.mkdtemp(prefix="cwal-p1-")
    d = os.path.join(work, "set")
    shutil.rmtree(d, ignore_errors=True)
    os.makedirs(d)
    subprocess.run([a.bin, "nseed", d, "--files", "2"], check=True, capture_output=True)
    state = "!value select (select v from main.a) || ',' || (select v from m1.b)"

    rc, out, err = nexec(a.bin, d, [
        "create table main.a(id integer primary key, v integer not null)",
        "create table m1.b(id integer primary key, v integer not null)",
        "insert into main.a values (1, 0)",
        "insert into m1.b values (1, 0)",
        state,
    ])
    print("setup:", [x for x in out if x])
    if rc != 0 or "value 0,0" not in out:
        sys.exit(f"setup failed: rc={rc} {err}")

    # The failing writer's WAL syncs (synchronous=FULL, counted with
    # CWAL_DEBUG): 1-2 = a commit on main during its open (WAL header, then
    # commit frame); 3 = t1's WAL header on s1; 4 = t1's commit frame on s1.
    # Failing 4 leaves t1's frames written but unsynced past the published
    # end. Failing 3 fails t1 before any frame is written (control case).
    # CWAL_TRACE prints each injected failure.
    env = {"CWAL_FAIL_TAG": "sync-wal", "CWAL_FAIL_AT": a.fail_at, "CWAL_TRACE": 1}
    if a.mutate:
        env["CWAL_MUTATE"] = a.mutate
    if a.sticky:
        env["CWAL_FAIL_STICKY"] = 1
    if a.end == "powerloss":
        env.update(CWAL_POWERLOSS=1, CWAL_SEED=a.seed)
    rc, out, err = nexec(a.bin, d, [
        "update m1.b set v = 1 where id = 1 and v = 0 and (select v from main.a where id = 1) = 0",
        "update main.a set v = 1 where id = 1 and v = 0 and (select v from m1.b where id = 1) = 0",
        state,
        "!" + a.end,
    ], env)
    fails = [x for x in err.split("\n") if x.startswith("fail ")]
    print("writer:", [x for x in out if x], "rc", rc, "injected:", fails)
    expected = len([x for x in out if x]) >= 3 and out[0].startswith("err") and out[1] == "ok"
    if not expected and not a.sticky:
        sys.exit("unexpected writer output: t1 must fail and t2 succeed")
    seen = out[2] if len(out) > 2 else "-"

    rc, out, err = nexec(a.bin, d, [state])
    after = next((x for x in out if x.startswith("value") or x.startswith("err")), "")
    print("before crash, the writer saw:", seen, "| after recovery:", after, "| open rc", rc)
    if after == "value 1,1":
        print("REPRODUCED: the failed t1 came back behind t2, which read its absence")
        sys.exit(1)
    if after == "value 1,0":
        print("consistent: t1 is absent")
        sys.exit(0)
    if a.sticky and after in ("value 0,0", "value 0,1"):
        # Both failed: neither, or only t1 (serializable: t1 alone).
        print("consistent: serializable with both commits failed")
        sys.exit(0)
    print(f"unexpected state after recovery: {after!r} {err}")
    sys.exit(2)


if __name__ == "__main__":
    main()
