#!/usr/bin/env python3
"""Follow-up A: stronger durable member-file protection against incompatible
openers (notes/zova-2.0-replication-design.md). Not production code.

A replication-enabled set (main.zova + vec.zova) is made by the prototype as
in E1 ("clean", and "frames": a writer killed with frames in both WALs). The
candidate protection is then applied to the member by file manipulation,
standing in for what a CWAL VFS would keep on disk:

  P0  none (E1's state)
  P1  page-1 bytes 18/19 (write/read format version) = 3 in vec.zova
  P2  vec.zova-wal renamed to vec.zova-zwal (the WAL hidden under a name
      only the CWAL VFS would map)
  P3  P1 + P2

Each incompatible opener then runs against the member path; every file in the
set directory is hashed before and after. A cell is "untouched" when nothing
but -shm changed. The protection is then undone (bytes restored, WAL renamed
back) and the prototype's `zova check main.zova` confirms the set still
validates.

usage: member_guard.py   (after setup.sh and e1/run_e1.py built the drivers)
"""
import hashlib, os, shutil, sqlite3, subprocess, sys

OUT = os.path.expanduser(os.environ.get("OUT", "~/.cache/zova-repl-proto-out"))
E1 = os.path.join(OUT, "e1")
WORK = os.path.join(OUT, "fa")


def drv(b):
    return os.path.join(E1, f"e1-{b}")


def cli(b):
    return f"{OUT}/{b}/bin/zova"


def run(argv):
    try:
        r = subprocess.run(argv, capture_output=True, text=True, timeout=60)
        return f"rc={r.returncode} " + (r.stdout + r.stderr).strip().replace("\n", " | ")[:160]
    except subprocess.TimeoutExpired:
        return "TIMEOUT"


def py_open(path, sql, ro=False):
    try:
        uri = f"file:{path}?mode=ro" if ro else f"file:{path}"
        con = sqlite3.connect(uri, uri=True)
        try:
            v = con.execute(sql).fetchall()
            con.commit()
            return f"ok {v[:1]}"
        finally:
            con.close()
    except sqlite3.Error as e:
        return f"{type(e).__name__}: {e}"


def hashes(d):
    out = {}
    for n in sorted(os.listdir(d)):
        p = os.path.join(d, n)
        if os.path.isfile(p):
            out[n] = hashlib.sha256(open(p, "rb").read()).hexdigest()[:16]
    return out


def changed(a, b):
    names = sorted(set(a) | set(b))
    return [n + ("(new)" if n not in a else "(gone)" if n not in b else "") for n in names if a.get(n) != b.get(n)]


def make_state(state, d):
    p = drv("bproto")
    log = run([p, "mkset", f"{d}/main.zova", f"{d}/vec.zova"])
    log += " || " + run([p, "dirtymeta", f"{d}/main.zova"])
    log += " || " + run([p, "open", f"{d}/main.zova"])
    if state == "frames":
        log += " || " + run([p, "dirty", f"{d}/main.zova"])
    return log


def set_version(path, v):
    with open(path, "r+b") as f:
        f.seek(18)
        old = f.read(2)
        f.seek(18)
        f.write(bytes([v, v]))
    return old


def protect(p, d):
    v = f"{d}/vec.zova"
    if p in ("P1", "P3"):
        set_version(v, 3)
    if p in ("P2", "P3") and os.path.exists(v + "-wal"):
        os.rename(v + "-wal", v + "-zwal")


def undo(p, d):
    v = f"{d}/vec.zova"
    notes = []
    if p in ("P2", "P3") and os.path.exists(v + "-zwal"):
        if os.path.exists(v + "-wal"):
            notes.append("foreign -wal present")
            os.replace(v + "-wal", v + "-foreignwal")
        os.rename(v + "-zwal", v + "-wal")
    if p in ("P1", "P3"):
        old = set_version(v, 2)
        if old != b"\x03\x03":
            notes.append(f"bytes18/19 were {old.hex()}")
    return notes


def openers(d, dest):
    v = f"{d}/vec.zova"
    return [
        ("b160 capi open", lambda: run([drv("b160"), "open", v])),
        ("b160 capi open_ro", lambda: run([drv("b160"), "open_ro", v])),
        ("b160 capi bind", lambda: run([drv("b160"), "bindinto", f"{dest}/o160.zova", v])),
        ("b160 cli info", lambda: run([cli("b160"), "info", v])),
        ("b89 capi open", lambda: run([drv("b89"), "open", v])),
        ("b89 capi open_ro", lambda: run([drv("b89"), "open_ro", v])),
        ("b89 capi bind", lambda: run([drv("b89"), "bindinto", f"{dest}/o89.zova", v])),
        ("b89 cli check", lambda: run([cli("b89"), "check", v])),
        ("sqlite3 cli read", lambda: run(["sqlite3", v, "select count(*) from sqlite_schema"])),
        ("python read", lambda: py_open(v, "select count(*) from sqlite_schema")),
        ("python ro", lambda: py_open(v, "select count(*) from sqlite_schema", ro=True)),
        ("python write", lambda: py_open(v, "create table zz_foreign(x)")),
    ]


def main():
    shutil.rmtree(WORK, ignore_errors=True)
    os.makedirs(WORK)
    for b in ("b160", "b89", "bproto"):
        if not os.path.exists(drv(b)):
            sys.exit(f"missing {drv(b)}: run e1/run_e1.py first")
    print(f"sqlite3 module {sqlite3.sqlite_version}; sqlite3 cli {run(['sqlite3', '--version'])[5:30]}")
    rows = []
    for state in ("clean", "frames"):
        for p in ("P0", "P1", "P2", "P3"):
            for name, _ in openers("@", "@"):
                d = os.path.join(WORK, state, p, name.replace(" ", "_"))
                sd, dest = os.path.join(d, "set"), os.path.join(d, "dest")
                os.makedirs(sd)
                os.makedirs(dest)
                make_state(state, sd)
                protect(p, sd)
                before = hashes(sd)
                out = dict(openers(sd, dest))[name]()
                after = hashes(sd)
                ch = changed(before, after)
                real = [c for c in ch if not c.startswith("vec.zova-shm") and not c.startswith("main.zova-shm")]
                notes = undo(p, sd) if p != "P0" else []
                chk = run([cli("bproto"), "check", f"{sd}/main.zova"])
                ok = "check-ok" if chk.startswith("rc=0") else "check-FAIL"
                verdict = "untouched" if not real else "CHANGED"
                rows.append((state, p, name, verdict, ok, ",".join(ch) or "-", ";".join(notes), out))
                print(f"{state:6} {p} {name:18} {verdict:9} {ok:10} changed={','.join(ch) or '-'} {';'.join(notes)} :: {out}", flush=True)
    print("\nsummary: cells untouched (only -shm may change) and set check after undo")
    for state in ("clean", "frames"):
        for p in ("P0", "P1", "P2", "P3"):
            rs = [r for r in rows if r[0] == state and r[1] == p]
            un = sum(r[3] == "untouched" for r in rs)
            ck = sum(r[4] == "check-ok" for r in rs)
            print(f"  {state:6} {p}: untouched {un}/{len(rs)}  check-ok {ck}/{len(rs)}")


if __name__ == "__main__":
    main()
