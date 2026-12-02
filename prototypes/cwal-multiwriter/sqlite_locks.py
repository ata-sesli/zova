#!/usr/bin/env python3
"""SQLite lock experiments behind finding F2 of REPORT.md: which attached
members a write transaction locks, and what SQLite validates at commit.

Each member is its own WAL database file in a fresh temporary directory,
attached to every connection as a, b and c. Each claim prints PASS or FAIL;
the exit status is the number of failures.

  python3 -I sqlite_locks.py

Recorded with Python 3.15.0 linked against SQLite 3.53.4, the version Zova
bundles (vendor/sqlite3.53.4). The script prints the version it ran with.
"""
import atexit
import os
import shutil
import sqlite3
import sys
import tempfile
import threading
import time

SQLITE_BUSY_SNAPSHOT = 517  # SQLITE_BUSY | (2 << 8)


def connect(d, timeout=0.0):
    c = sqlite3.connect(os.path.join(d, "main.db"), isolation_level=None, timeout=timeout, check_same_thread=False)
    for m in "abc":
        c.execute(f"attach '{os.path.join(d, m + '.db')}' as {m}")
    return c


def fresh():
    d = tempfile.mkdtemp(prefix="cwal-locks-")
    atexit.register(shutil.rmtree, d, True)
    c = connect(d)
    c.execute("pragma main.journal_mode = wal")
    c.execute("create table main.t(k integer primary key, v integer)")
    c.execute("insert into main.t values (1, 0)")
    for m in "abc":
        c.execute(f"pragma {m}.journal_mode = wal")
        c.execute(f"create table {m}.t(k integer primary key, v integer)")
        c.execute(f"insert into {m}.t values (1, 0)")
    c.close()
    return d


def busy(conn, sql):
    """Run sql in its own transaction; return the error code or None."""
    try:
        conn.execute("begin")
        conn.execute(sql)
        conn.execute("commit")
        return None
    except sqlite3.OperationalError as e:
        if conn.in_transaction:
            conn.execute("rollback")
        return e.sqlite_errorcode


results = []


def claim(name, ok, detail):
    results.append(ok)
    print(f"{'PASS' if ok else 'FAIL'} {name}: {detail}")


def immediate_locks_every_member():
    d = fresh()
    a, b = connect(d), connect(d)
    a.execute("begin immediate")
    got = {m: busy(b, f"update {m}.t set v = v + 1") for m in ("main", "a", "b", "c")}
    a.execute("rollback")
    claim("BEGIN IMMEDIATE write-locks main and every attached member",
          all(v == sqlite3.SQLITE_BUSY for v in got.values()), f"second writer: {got}")


def deferred_locks_written_members_only():
    d = fresh()
    a, b = connect(d), connect(d)
    a.execute("begin")
    a.execute("update a.t set v = v + 1")
    a.execute("update b.t set v = v + 1")
    got = {m: busy(b, f"update {m}.t set v = v + 1") for m in ("a", "b", "c")}
    a.execute("commit")
    claim("BEGIN DEFERRED write-locks only the members it wrote",
          got["a"] == sqlite3.SQLITE_BUSY and got["b"] == sqlite3.SQLITE_BUSY and got["c"] is None,
          f"second writer while the first holds a, b: {got}")


def no_op_update_takes_the_write_lock():
    d = fresh()
    a, b = connect(d), connect(d)
    size = os.path.getsize(os.path.join(d, "a.db-wal"))
    a.execute("begin")
    a.execute("update a.t set v = v where 0")
    held = busy(b, "update a.t set v = v + 1")
    a.execute("commit")
    after = os.path.getsize(os.path.join(d, "a.db-wal"))
    claim("UPDATE x.t SET v = v WHERE 0 takes x's write lock and writes nothing",
          held == sqlite3.SQLITE_BUSY and after == size, f"second writer: {held}; a.db-wal {size} -> {after} bytes")


def stale_read_then_write_is_busy_snapshot():
    d = fresh()
    a, b = connect(d, timeout=2.0), connect(d)
    a.execute("begin")
    a.execute("select v from b.t").fetchall()
    b.execute("update b.t set v = v + 1")
    t0 = time.monotonic()
    try:
        a.execute("update b.t set v = v + 1")
        code = None
    except sqlite3.OperationalError as e:
        code = e.sqlite_errorcode
    waited = time.monotonic() - t0
    a.execute("rollback")
    claim("writing a member changed since this transaction read it fails at once with SQLITE_BUSY_SNAPSHOT",
          code == SQLITE_BUSY_SNAPSHOT and waited < 1.0, f"code {code}, waited {waited:.3f} s with a 2 s busy timeout")


def read_only_member_is_not_validated():
    d = fresh()
    a, b = connect(d), connect(d)
    a.execute("begin")
    seen = a.execute("select v from c.t").fetchone()[0]
    b.execute("update c.t set v = v + 1")
    try:
        a.execute("update a.t set v = v + 1")
        a.execute("commit")
        ok = True
    except sqlite3.OperationalError:
        ok = False
    now = a.execute("select v from c.t").fetchone()[0]
    claim("a transaction that read c and wrote only a commits after c changed (write skew is possible)",
          ok and seen == 0 and now == 1, f"commit {'succeeded' if ok else 'failed'}; c.v read {seen}, now {now}")


def unread_member_waits_for_its_write_lock():
    d = fresh()
    a, b = connect(d, timeout=5.0), connect(d)
    b.execute("begin")
    b.execute("update a.t set v = v + 1")
    threading.Timer(0.3, lambda: b.execute("commit")).start()
    t0 = time.monotonic()
    a.execute("begin")
    a.execute("update a.t set v = v + 1")
    a.execute("commit")
    waited = time.monotonic() - t0
    claim("a write to a member not read yet waits in the busy handler for its write lock",
          0.25 <= waited < 4.0, f"waited {waited:.2f} s for a lock held 0.3 s, then committed")


def main():
    print(f"python {sys.version.split()[0]}, sqlite {sqlite3.sqlite_version}")
    immediate_locks_every_member()
    deferred_locks_written_members_only()
    no_op_update_takes_the_write_lock()
    stale_read_then_write_is_busy_snapshot()
    read_only_member_is_not_validated()
    unread_member_waits_for_its_write_lock()
    sys.exit(results.count(False))


if __name__ == "__main__":
    main()
