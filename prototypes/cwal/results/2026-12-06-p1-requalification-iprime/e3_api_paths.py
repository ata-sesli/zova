#!/usr/bin/env python3
"""E3: every API path after a failed single-member commit, and VACUUM.

Two-member set (main.a = 0, m1.b = 0; the application keeps a + b <= 1),
as in repro_solo_sync_failure.py. t1 reads a and writes b; its commit
frame's WAL sync fails (CWAL_FAIL_TAG=sync-wal, CWAL_FAIL_AT=4). Then one
API path, then t2 (reads b, writes a), then SIGKILL; reopen alone and read
the state. 1,0 is the only serializable outcome when t1 failed and t2
committed; 1,1 is P1.

For each path the script reports whether discardFailedCommit ran (the
test-hook probe "rollback-begin" in CWAL_TRACE output), whether a
transaction was still open after the failure (the reply to ROLLBACK or the
retried COMMIT), and the state after recovery. Each path runs on the given
binaries, with and without CWAL_MUTATE=no-rollback-discard, so a path where
something else protects the set (the writer-open discard) shows as 1,0
under the mutation.

VACUUM: a failed VACUUM of main (its WAL sync failing at each position),
then t2 on m1, then SIGKILL. Checks that main still holds a = 0 after
recovery, integrity_check, and whether discardFailedCommit ran.

usage: e3_api_paths.py NAME=BIN [NAME=BIN ...]   (writes CSV to stdout)
"""
import os
import shutil
import subprocess
import sys
import tempfile

STATE = "!value select (select v from main.a) || ',' || (select v from m1.b)"
T1 = "update m1.b set v = 1 where id = 1 and v = 0 and (select v from main.a where id = 1) = 0"
T2 = "update main.a set v = 1 where id = 1 and v = 0 and (select v from m1.b where id = 1) = 0"
SETUP = ["create table main.a(id integer primary key, v integer not null)",
         "create table m1.b(id integer primary key, v integer not null)",
         "insert into main.a values (1, 0)", "insert into m1.b values (1, 0)"]

# (name, first process lines, second process lines or None). The first
# process ends with !crash unless a second process follows (then it closes).
PATHS = [
    ("explicit: ROLLBACK", ["begin", T1, "!commit", "rollback", T2, "!crash"], None),
    ("explicit: retry COMMIT", ["begin", T1, "!commit", "commit", T2, "!crash"], None),
    ("explicit: close without ROLLBACK", ["begin", T1, "!commit"], [T2, "!crash"]),
    ("explicit: another statement", ["begin", T1, "!commit", T2, "!crash"], None),
    ("autocommit: ROLLBACK", [T1, "rollback", T2, "!crash"], None),
    ("autocommit: retry statement", [T1, T1, T2, "!crash"], None),
    ("autocommit: close", [T1], [T2, "!crash"]),
    ("autocommit: another statement", [T1, T2, "!crash"], None),
]


def nexec(b, d, lines, env=None):
    e = {k: v for k, v in os.environ.items() if not k.startswith("CWAL_")}
    e.update({k: str(v) for k, v in (env or {}).items()})
    p = subprocess.run([b, "nexec", d, "--files", "2"], input="\n".join(lines) + "\n", capture_output=True, text=True, env=e, timeout=60)
    return p


def fresh(b, work):
    d = os.path.join(work, "set")
    shutil.rmtree(d, ignore_errors=True)
    os.makedirs(d)
    subprocess.run([b, "nseed", d, "--files", "2"], check=True, capture_output=True)
    p = nexec(b, d, SETUP)
    assert p.stdout.split() == ["ok"] * 4, p.stdout
    return d


def one_path(b, work, name, first, second, mutate):
    d = fresh(b, work)
    env = {"CWAL_FAIL_TAG": "sync-wal", "CWAL_FAIL_AT": 4, "CWAL_TRACE": 1}
    if mutate:
        env["CWAL_MUTATE"] = mutate
    p1 = nexec(b, d, first, env)
    out = [x for x in p1.stdout.splitlines() if x]
    probes = [x for x in p1.stderr.splitlines() if x.startswith("probe rollback")]
    injected = [x for x in p1.stderr.splitlines() if x.startswith("fail ")]
    p2_out = []
    if second:
        p2 = nexec(b, d, second, {"CWAL_MUTATE": mutate} if mutate else None)
        p2_out = [x for x in p2.stdout.splitlines() if x]
    r = nexec(b, d, [STATE])
    after = next((x for x in r.stdout.splitlines() if x.startswith("value") or x.startswith("err") or x.startswith("open")), "-")
    # Serializable outcomes: t1 failed (its retry, if any, decides) and t2
    # committed. A retried autocommit t1 that succeeded commits t1 first:
    # then t2 reads b = 1 and changes nothing (0,1).
    t1_retried_ok = name == "autocommit: retry statement" and len(out) > 1 and out[1] == "ok"
    want = "value 0,1" if t1_retried_ok else "value 1,0"
    return dict(path=name, mutate=mutate or "-", injected=";".join(injected), hook_entered="rollback-begin" in "".join(probes),
                discard_truncated="rollback-locked" in "".join(probes),
                writer_out=";".join(out), second_out=";".join(p2_out), after=after.replace("value ", ""),
                expected=want.replace("value ", ""), ok=after == want)


def vacuum_runs(b, work, mutate):
    rows = []
    for at in range(1, 12):
        d = fresh(b, work)
        # Free pages so VACUUM has work: a table filled and dropped.
        p = nexec(b, d, ["create table main.junk(x)", "insert into main.junk select randomblob(900) from (with recursive c(i) as (select 1 union all select i + 1 from c where i < 200) select i from c)", "drop table main.junk"])
        env = {"CWAL_FAIL_TAG": "sync-wal", "CWAL_FAIL_AT": at, "CWAL_TRACE": 1}
        if mutate:
            env["CWAL_MUTATE"] = mutate
        # After the failed VACUUM, a commit that writes only m1 (so nothing
        # overwrites main's frames past its mxFrame), then a crash.
        p1 = nexec(b, d, ["!vacuum", "update m1.b set v = 0 where id = 1", "!crash"], env)
        out = [x for x in p1.stdout.splitlines() if x]
        injected = [x for x in p1.stderr.splitlines() if x.startswith("fail ")]
        if not injected:
            break
        probes = [x for x in p1.stderr.splitlines() if x.startswith("probe rollback")]
        r = nexec(b, d, [STATE, "!value pragma main.integrity_check", "!value select count(*) from main.sqlite_schema where name = 'junk'",
                         "!value pragma main.freelist_count"])
        vals = [x for x in r.stdout.splitlines() if x]
        # freelist_count: VACUUM leaves no free page. After a VACUUM that
        # reported an error, 0 means its frames came back at recovery.
        vac_ok = bool(out) and out[0] == "ok"
        revived = len(vals) == 4 and not vac_ok and vals[3] == "value 0"
        rows.append(dict(path=f"VACUUM main; sync-wal fails at {at}; then a commit on m1", mutate=mutate or "-", injected=";".join(injected),
                         hook_entered="rollback-begin" in "".join(probes), discard_truncated="rollback-locked" in "".join(probes),
                         writer_out=";".join(out), second_out="",
                         after=";".join(v.replace("value ", "") for v in vals) + (" (failed VACUUM revived)" if revived else ""),
                         expected="0,0;ok;0;*",
                         ok=len(vals) == 4 and vals[0] == "value 0,0" and vals[1] == "value ok" and vals[2] == "value 0"))
    return rows


def main():
    work = tempfile.mkdtemp(prefix="cwal-e3api-", dir=os.environ.get("CWAL_WORK"))
    cols = ["build", "path", "mutate", "injected", "hook_entered", "discard_truncated", "writer_out", "second_out", "after", "expected", "ok"]
    print(",".join(cols))
    for spec in sys.argv[1:]:
        name, b = spec.split("=", 1)
        for mutate in ("", "no-rollback-discard"):
            rows = [one_path(b, work, n, f, s, mutate) for n, f, s in PATHS] + vacuum_runs(b, work, mutate)
            for row in rows:
                row["build"] = name
                print(",".join('"' + str(row[c]).replace('"', "'") + '"' for c in cols), flush=True)
    shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
