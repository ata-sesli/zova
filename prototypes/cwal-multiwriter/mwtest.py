#!/usr/bin/env python3
"""Tests for the multi-writer CWAL prototype on real SQLite (src/mw.zig).

Runs `mw` processes against real member files, then checks what they
observed and the recovered final state:

  ATOM  every committed transaction is on every member it wrote, in the
        final state and in every reader view;
  DUR   every acknowledged commit, and every commit a reader saw, survives;
  SER   the serialization graph (ww, wr, rw, reader views and real-time
        order) has no cycle: strict serializability;
  REC   recovery did not refuse;
  LIVE  no live commit was taken for a dead one.

  python3 -I mwtest.py --bin BIN --work DIR directed   # C1-C10, X1-X6, N3; each mode/mutation
  python3 -I mwtest.py --bin BIN --work DIR stress --mode occ --rounds 20
  python3 -I mwtest.py --bin BIN --work DIR stress --mode mixed --writers 8 --idle 56   # D18, D20
  python3 -I mwtest.py --bin BIN --work DIR slots --members 31   # 64 writable handles, the 65th refused
  python3 -I mwtest.py --bin BIN --work DIR matrix     # stress per mode and mutation
  python3 -I mwtest.py --bin BIN --work DIR fsyncs     # fsyncs per commit vs plain SQLite
  python3 -I mwtest.py --bin BIN --work DISKDIR throughput --txns 300   # disjoint writers

Power loss (faults `powerloss`, `powerloss-at-point`) uses the shared undo
journals of src/mw.zig: writes reach the file at once, each pre-image is
journaled until some process fsyncs the file, and `mw plapply` rolls the
journals back after every process of the round is dead.
"""
import argparse
import os
import random
import select
import shutil
import signal
import subprocess
import sys
import time

BIN = None
WORK = None


# ---------------------------------------------------------------------------
# Checker
# ---------------------------------------------------------------------------

class Txn:
    __slots__ = ("tid", "begin", "rmask", "wmask", "reads", "writes", "end", "status", "label")

    def __init__(self, tid, begin, rmask, wmask, label):
        self.tid, self.begin, self.rmask, self.wmask, self.label = tid, begin, rmask, wmask, label
        self.reads, self.writes, self.end, self.status = [], [], None, None


def parse_logs(d):
    txns, views, notes = {}, [], []
    for name in sorted(os.listdir(d)):
        if not (name.startswith("log-") and name.endswith(".txt")):
            continue
        label = name[4:-4]
        with open(os.path.join(d, name)) as f:
            for line in f:
                p = line.split()
                if not p:
                    continue
                if p[0] == "B":
                    t = Txn(int(p[1]), int(p[2]), int(p[3], 16), int(p[4], 16), label)
                    txns[t.tid] = t
                elif p[0] == "R":
                    txns[int(p[1])].reads.append((int(p[2]), int(p[3]), int(p[4])))
                elif p[0] == "W":
                    txns[int(p[1])].writes.append((int(p[2]), int(p[3])))
                elif p[0] == "C":
                    t = txns[int(p[1])]
                    t.end, t.status = int(p[2]), p[3]
                elif p[0] == "V":
                    views.append((int(p[1]), int(p[2]), [tuple(int(x) for x in v.split(":")) for v in p[3:]], label))
                elif p[0] in ("X", "Y"):
                    notes.append(label + ": " + line.strip())
    return txns, views, notes


def parse_dump(text, members):
    logs = [[] for _ in range(members)]
    problems = []
    recovery = None
    for line in text.splitlines():
        p = line.split()
        if not p:
            continue
        if p[0] == "L":
            logs[int(p[1])].append(int(p[3]))
        elif p[0] == "recovery":
            recovery = " ".join(p[1:])
        elif p[0] == "integrity":
            problems.append("INTEGRITY " + line)
        elif p[0] in ("open-err", "FAIL"):
            problems.append("REC " + line)
    return logs, recovery, problems


def find_cycle(nodes, edges):
    """Kahn's algorithm; on failure, return one cycle (list of nodes)."""
    indeg = {n: 0 for n in nodes}
    for a, outs in edges.items():
        for b in outs:
            indeg[b] += 1
    queue = [n for n in nodes if indeg[n] == 0]
    seen = 0
    while queue:
        n = queue.pop()
        seen += 1
        for b in edges.get(n, ()):
            indeg[b] -= 1
            if indeg[b] == 0:
                queue.append(b)
    if seen == len(nodes):
        return None
    left = {n for n in nodes if indeg[n] > 0}
    # Every node left over has a predecessor that is also left over: walk
    # predecessors until one repeats.
    preds = {}
    for a, outs in edges.items():
        if a in left:
            for b in outs:
                if b in left:
                    preds.setdefault(b, a)
    path, index = [], {}
    n = next(iter(left))
    while n not in index:
        index[n] = len(path)
        path.append(n)
        n = preds[n]
    cyc = path[index[n]:] + [n]
    return cyc[::-1]


def check(d, members, dump_text):
    txns, views, notes = parse_logs(d)
    logs, recovery, problems = parse_dump(dump_text, members)
    v = list(problems)
    for n in notes:
        if "violation" in n:
            v.append("LIVE " + n if "Live" in n else "PROTOCOL " + n)
    committed = {}
    pos = [dict() for _ in range(members)]
    for m in range(members):
        for i, t in enumerate(logs[m]):
            if t in pos[m]:
                v.append(f"ATOM t{t} twice on m{m}")
            pos[m][t] = i
            committed.setdefault(t, set()).add(m)
    wset = {}
    for t in txns.values():
        wset[t.tid] = {m for m, _ in t.writes}
    for t, ms in committed.items():
        if t not in txns:
            v.append(f"ATOM t{t} committed without a log")
            continue
        if ms != wset[t]:
            v.append(f"ATOM t{t} on {sorted(ms)} but wrote {sorted(wset[t])}")
    for t in txns.values():
        if t.status == "ok" and t.tid not in committed:
            v.append(f"DUR t{t.tid} acknowledged but lost")
        if t.tid in committed:
            for m, k, src in t.reads:
                if src not in (0, t.tid) and src not in committed:
                    v.append(f"SER t{t.tid} read m{m}.{k} from uncommitted t{src}")
    # Reader views.
    for i, (tb, te, mv, label) in enumerate(views):
        visible = set()
        for m, (cnt, last) in enumerate(mv):
            if cnt > len(logs[m]) or (cnt > 0 and logs[m][cnt - 1] != last) or (cnt == 0 and last != 0):
                v.append(f"DUR view {label}#{i} saw m{m}={cnt}:{last}, final log has {len(logs[m])}")
                continue
            visible.update((m2, t) for m2, t in [(m, t) for t in logs[m][:cnt]])
        vis_t = {}
        for m, t in visible:
            vis_t.setdefault(t, set()).add(m)
        for t, ms in vis_t.items():
            if t in committed and ms != committed[t]:
                v.append(f"ATOM view {label}#{i} saw t{t} on {sorted(ms)} of {sorted(committed[t])}")
    # Serialization graph.
    nodes = set(committed)
    edges = {}

    def edge(a, b):
        if a != b:
            edges.setdefault(a, set()).add(b)

    writers = {}
    for m in range(members):
        for i in range(1, len(logs[m])):
            edge(logs[m][i - 1], logs[m][i])
        for t in logs[m]:
            if t in txns:
                for m2, k in txns[t].writes:
                    if m2 == m:
                        lst = writers.setdefault((m, k), [])
                        if not lst or lst[-1] != t:
                            lst.append(t)
    for t in committed:
        if t not in txns:
            continue
        for m, k, src in txns[t].reads:
            lst = writers.get((m, k), [])
            if src == t:
                continue
            if src != 0:
                if src not in committed:
                    continue
                edge(src, t)
                if src not in lst:
                    v.append(f"SER t{t} read m{m}.{k} from t{src}, which did not write it")
                    continue
                nxt = lst[lst.index(src) + 1:]
            else:
                nxt = lst
            nxt = [x for x in nxt if x != t]
            if nxt:
                edge(t, nxt[0])
    for i, (tb, te, mv, label) in enumerate(views):
        node = ("view", label, i)
        nodes.add(node)
        for m, (cnt, last) in enumerate(mv):
            if cnt > len(logs[m]):
                continue
            if cnt > 0:
                edge(logs[m][cnt - 1], node)
            if cnt < len(logs[m]):
                edge(node, logs[m][cnt])
    # Real time: a ends before b begins => a precedes b (chain of end events).
    timed = []
    for t in committed:
        if t in txns:
            x = txns[t]
            timed.append((x.begin, x.end if x.status == "ok" else None, t))
    for i, (tb, te, mv, label) in enumerate(views):
        timed.append((tb, te, ("view", label, i)))
    # Sort by time only: a transaction and a view can end at the same ns.
    ends = sorted(((te, n) for tb, te, n in timed if te is not None), key=lambda e: e[0])
    for j, (te, n) in enumerate(ends):
        cur = ("end", j)
        nodes.add(cur)
        edge(n, cur)
        if j > 0:
            edge(("end", j - 1), cur)
    end_times = [e[0] for e in ends]
    import bisect
    for tb, te, n in timed:
        j = bisect.bisect_left(end_times, tb) - 1
        if j >= 0:
            edge(("end", j), n)
    cyc = find_cycle(nodes, edges)
    if cyc:
        shown = [c for c in cyc if not (isinstance(c, tuple) and c[0] == "end")]
        v.append("SER cycle " + " -> ".join(fmt_node(c) for c in shown[:12]))
    stats = {
        "committed": len(committed),
        "cross": sum(1 for ms in committed.values() if len(ms) > 1),
        "views": len(views),
        "acked": sum(1 for t in txns.values() if t.status == "ok"),
        "recovery": recovery,
    }
    return v, stats


def fmt_node(n):
    if isinstance(n, tuple):
        return f"{n[1]}-view#{n[2]}"
    return f"t{n}"


def dump(d, members, mutate=""):
    env = dict(os.environ)
    if mutate:
        env["MW_MUTATE"] = mutate  # recovery mutations act here
    r = subprocess.run([BIN, "dump", d, "--members", str(members)], capture_output=True, text=True, timeout=120, env=env)
    return r.stdout + "".join("REC " + l + "\n" for l in r.stderr.splitlines() if l.startswith("REC"))


# ---------------------------------------------------------------------------
# Directed scenarios (REPORT.md section 5)
# ---------------------------------------------------------------------------

class Proc:
    def __init__(self, sc, label, role="writer", mode="occ", env=None, wait_ms=3000, wait_ready=True):
        self.sc, self.label, self.mode = sc, label, mode
        e = dict(os.environ)
        e.update({"MW_LABEL": label, "MW_PAUSE_DIR": sc.dir})
        if sc.mutate:
            e["MW_MUTATE"] = sc.mutate
        e.update(env or {})
        self.p = subprocess.Popen(
            [BIN, "exec", sc.dir, "--members", str(sc.members), "--role", role, "--mode", mode, "--wait-ms", str(wait_ms)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=e, text=True, bufsize=1)
        self.buf = ""
        self.log = open(os.path.join(sc.dir, f"log-{label}.txt"), "a")
        self.tid = None
        self.active = False
        if wait_ready:
            first = self.reply()
            if not first or not first.startswith("ready"):
                raise RuntimeError(f"{label}: {first}")
        sc.procs.append(self)

    def ready(self, timeout=30):
        """The first line of a process started with wait_ready=False."""
        return self.reply(timeout)

    def send(self, cmd):
        self.p.stdin.write(cmd + "\n")
        self.p.stdin.flush()

    def reply(self, timeout=15):
        deadline = time.time() + timeout
        fd = self.p.stdout.fileno()
        while "\n" not in self.buf:
            left = deadline - time.time()
            if left <= 0:
                return None
            r, _, _ = select.select([fd], [], [], left)
            if not r:
                return None
            chunk = os.read(fd, 4096).decode()
            if not chunk:
                return None
            self.buf += chunk
        line, self.buf = self.buf.split("\n", 1)
        return line

    def call(self, cmd, timeout=15):
        self.send(cmd)
        return self.reply(timeout)

    # Logged transaction steps (same format as `mw work`).
    # strat: None (the handle's mode), "d" (declared) or "o" (occ).
    def begin(self, tid, r=0, w=0, strat=None):
        self.begin_async(tid, r, w, strat)
        return self.begin_done()

    def begin_async(self, tid, r=0, w=0, strat=None):
        self.tid = tid
        self.pending_tb = time.monotonic_ns()
        self.pending = (tid, r, w, strat)
        self.send(f"begin {tid} {r} {w}" + (f" {strat}" if strat else ""))

    def begin_waits(self, t=0.3):
        """Whether a begin_async is still waiting after t seconds."""
        early = self.reply(t)
        if early is None:
            return True
        self.buf = early + "\n" + self.buf
        return False

    def begin_done(self, timeout=15):
        res = self.reply(timeout)
        tid, r, w, strat = self.pending
        self.active = res == "ok"
        if res == "ok":
            self.log.write(f"B {tid} {self.pending_tb} {r:x} {w:x}" + (f" {strat}" if strat else "") + "\n")
            self.log.flush()
        return res

    def abort(self):
        if self.active:
            self.call("rollback")
        self.active = False

    def get(self, m, k=0):
        if not self.active:
            return "inactive"
        res = self.call(f"get {m} {k}")
        if not (res and res.startswith("ok")):
            self.abort()
        if res and res.startswith("ok"):
            self.log.write(f"R {self.tid} {m} {k} {res.split()[1]}\n")
            self.log.flush()
        return res

    def put(self, m, k=0):
        if not self.active:
            return "inactive"
        res = self.call(f"put {m} {k}")
        if res != "ok":
            self.abort()
        if res == "ok":
            self.log.write(f"W {self.tid} {m} {k}\n")
            self.log.flush()
        return res

    def commit_async(self):
        self.committing = self.active
        self.active = False
        if self.committing:
            self.send("commit")

    def commit_done(self, timeout=15):
        if not self.committing:
            return "inactive"
        res = self.reply(timeout)
        if res is None:
            return None
        self.log.write(f"C {self.tid} {time.monotonic_ns()} {'ok' if res == 'ok' else 'err:' + res.split()[-1]}\n")
        self.log.flush()
        return res

    def commit(self, timeout=15):
        self.commit_async()
        return self.commit_done(timeout)

    def read(self, timeout=15):
        tb = time.monotonic_ns()
        res = self.call("read", timeout)
        return self.read_done(tb, res)

    def read_async(self):
        self.pending_tb = time.monotonic_ns()
        self.send("read")

    def read_done(self, tb=None, res=None, timeout=15):
        if tb is None:
            tb = self.pending_tb
            res = self.reply(timeout)
        if res and res.startswith("ok"):
            parts = [x.split("=")[1] for x in res.split()[1:]]
            self.log.write(f"V {tb} {time.monotonic_ns()} {' '.join(parts)}\n")
            self.log.flush()
        return res

    def reached(self, point, timeout=15):
        path = os.path.join(self.sc.dir, f"{self.label}.{point}.reached")
        deadline = time.time() + timeout
        while not os.path.exists(path):
            if time.time() > deadline or self.p.poll() is not None:
                return False
            time.sleep(0.002)
        return True

    def go(self, point):
        open(os.path.join(self.sc.dir, f"{self.label}.{point}.go"), "w").close()

    def kill(self):
        if self.p.poll() is None:
            self.p.send_signal(signal.SIGKILL)
        self.p.wait()

    def stderr(self):
        try:
            return self.p.stderr.read() if self.p.poll() is not None else ""
        except Exception:
            return ""


class Scenario:
    def __init__(self, name, members, mutate=""):
        self.name, self.members, self.mutate = name, members, mutate
        self.dir = os.path.join(WORK, name)
        shutil.rmtree(self.dir, ignore_errors=True)
        subprocess.run([BIN, "seed", self.dir, "--members", str(members), "--keys", "2"], check=True, capture_output=True)
        self.procs = []
        self.events = []
        w = Proc(self, "init", mode="declared")
        w.begin(1000, 0, (1 << members) - 1)
        for m in range(members):
            w.put(m, 1)
        if w.commit() != "ok" or w.call("close") != "ok":
            raise RuntimeError("warm-up failed")
        w.p.wait()
        self.procs.remove(w)
        w.log.close()

    def proc(self, label, **kw):
        return Proc(self, label, **kw)

    def note(self, s):
        self.events.append(s)

    def finish(self):
        err = ""
        for p in self.procs:
            p.kill()
            err += p.stderr()
            p.log.close()
        text = dump(self.dir, self.members, self.mutate)
        violations, stats = check(self.dir, self.members, text)
        for line in err.splitlines():
            if line.startswith("LIVE") or line.startswith("REC"):
                violations.append(line)
        return violations, stats


def c1(mode, mutate):
    """Write skew: t1 r[0] w[1] and t2 r[1] w[0], overlapping."""
    s = Scenario(f"c1-{mode}-{mutate or 'none'}", 2, mutate)
    a, b = s.proc("a", mode=mode), s.proc("b", mode=mode)
    a.begin(1, 1, 2)
    a.get(0)
    a.put(1)
    if mode == "declared":
        b.begin_async(2, 2, 1)
        s.note(f"t1 commit: {a.commit()}")
        s.note(f"t2 begin: {b.begin_done()}")
    else:
        s.note(f"t2 begin: {b.begin(2, 2, 1)}")
    b.get(1)
    s.note(f"t2 put m0: {b.put(0)}")
    if mode != "declared":
        s.note(f"t1 commit: {a.commit()}")
    s.note(f"t2 commit: {b.commit()}")
    return s.finish(), s.events


def c2(mode, mutate):
    """Read-only anomaly: t1 r[1] w[0] in flight; t2 w[1,2] commits; a reader sees t2 only."""
    s = Scenario(f"c2-{mode}-{mutate or 'none'}", 3, mutate)
    a = s.proc("a", mode=mode, env={"MW_PAUSE": "hook"})
    b, r = s.proc("b", mode=mode), s.proc("r", role="reader", mode=mode)
    a.begin(1, 2, 1)
    a.get(1)
    a.put(0)
    a.commit_async()
    a.reached("hook")
    b.begin(2, 0, 6)
    s.note(f"t2 put m1: {b.put(1)}")
    b.put(2)
    if mode == "declared":
        # t2 waits for R[m1] (t1 holds it shared): let t1 finish first.
        pass
    s.note(f"t2 commit: {b.commit(timeout=1) if mode != 'declared' else 'n/a'}")
    s.note(f"reader: {r.read()}")
    a.go("hook")
    s.note(f"t1 commit: {a.commit_done()}")
    return s.finish(), s.events


def c3_failed_sync(mode, mutate):
    """t1 r[0] w[1] fails its sync; t2 r[1] w[0] commits; process crash."""
    s = Scenario(f"c3a-{mode}-{mutate or 'none'}", 2, mutate)
    a = s.proc("a", mode=mode, env={"CWAL_FAIL_TAG": "sync-wal", "CWAL_FAIL_AT": "1"})
    b = s.proc("b", mode=mode)
    a.begin(1, 1, 2)
    a.get(0)
    a.put(1)
    s.note(f"t1 commit: {a.commit()}")
    b.begin(2, 2, 1)
    b.get(1)
    b.put(0)
    s.note(f"t2 commit: {b.commit()}")
    return s.finish(), s.events


def c3_fence_read_set(mode, mutate):
    """t1 r[1] w[0] fails its sync and its truncation; t2 w[1,2] commits; a reader sees t2."""
    s = Scenario(f"c3b-{mode}-{mutate or 'none'}", 3, mutate)
    a = s.proc("a", mode=mode, env={"CWAL_FAIL_TAG": "sync-wal,rollback-truncate", "CWAL_FAIL_AT": "1", "CWAL_FAIL_STICKY": "1"})
    b, r = s.proc("b", mode=mode), s.proc("r", role="reader", mode=mode)
    a.begin(1, 2, 1)
    a.get(1)
    a.put(0)
    s.note(f"t1 commit: {a.commit()}")
    s.note(f"t2 begin: {b.begin(2, 0, 6)}")
    s.note(f"t2 put m1: {b.put(1)}")
    b.put(2)
    s.note(f"t2 commit: {b.commit()}")
    s.note(f"reader: {r.read()}")
    return s.finish(), s.events


def c3_read_intent(mode, mutate):
    """t1 r[1] w[0] is killed after syncing m0; t2 w[1,2] commits; a reader sees t2."""
    s = Scenario(f"c3c-{mode}-{mutate or 'none'}", 3, mutate)
    a = s.proc("a", mode=mode, env={"MW_KILL": "sync-m0"})
    b, r = s.proc("b", mode=mode), s.proc("r", role="reader", mode=mode)
    a.begin(1, 2, 1)
    a.get(1)
    a.put(0)
    s.note(f"t1 commit: {a.commit(timeout=3)}")
    a.kill()
    s.note(f"t2 begin: {b.begin(2, 0, 6)}")
    s.note(f"t2 put m1: {b.put(1)}")
    b.put(2)
    s.note(f"t2 commit: {b.commit()}")
    s.note(f"reader: {r.read()}")
    return s.finish(), s.events


def c3_solo_discard(mode, mutate):
    """t1 r[0] w[1] killed after syncing m1; a checkpointer clears it; t3 w[0]; a reader sees t3."""
    s = Scenario(f"c3d-{mode}-{mutate or 'none'}", 2, mutate)
    a = s.proc("a", mode=mode, env={"MW_KILL": "sync-m1"})
    b, r = s.proc("b", mode=mode), s.proc("r", role="reader", mode=mode)
    a.begin(1, 1, 2)
    a.get(0)
    a.put(1)
    s.note(f"t1 commit: {a.commit(timeout=3)}")
    a.kill()
    s.note(f"ckpt m1: {b.call('ckpt 1')}")
    b.begin(3, 0, 1)
    b.put(0)
    s.note(f"t3 commit: {b.commit()}")
    s.note(f"reader: {r.read()}")
    return s.finish(), s.events


def c4(mode, mutate):
    """t1 w[0,1] and t2 w[2,3] are both killed after their first member synced."""
    s = Scenario(f"c4-{mode}-{mutate or 'none'}", 4, mutate)
    a = s.proc("a", mode=mode, env={"MW_PAUSE": "sync-m0"})
    b = s.proc("b", mode=mode, env={"MW_PAUSE": "sync-m2"})
    a.begin(1, 0, 3)
    a.put(0)
    a.put(1)
    b.begin(2, 0, 12)
    b.put(2)
    b.put(3)
    a.commit_async()
    b.commit_async()
    s.note(f"paused: {a.reached('sync-m0')} {b.reached('sync-m2')}")
    a.kill()
    b.kill()
    return s.finish(), s.events


def c5(mode, mutate):
    """t1 w[0,1] completes; t2 w[0,1] is killed after syncing m0."""
    s = Scenario(f"c5-{mode}-{mutate or 'none'}", 2, mutate)
    a = s.proc("a", mode=mode, env={"MW_PAUSE": "sync-m0:2"})
    a.begin(1, 0, 3)
    a.put(0)
    a.put(1)
    s.note(f"t1 commit: {a.commit()}")
    a.begin(2, 0, 3)
    a.put(0)
    a.put(1)
    a.commit_async()
    s.note(f"paused: {a.reached('sync-m0')}")
    a.kill()
    return s.finish(), s.events


def c6_death(mode, mutate):
    """t1 w[0,1] killed after publishing m0; a checkpointer takes R[m0]."""
    s = Scenario(f"c6a-{mode}-{mutate or 'none'}", 2, mutate)
    a = s.proc("a", mode=mode, env={"MW_KILL": "write-m1"})
    b = s.proc("b", mode=mode)
    a.begin(1, 0, 3)
    a.put(0)
    a.put(1)
    s.note(f"t1 commit: {a.commit(timeout=3)}")
    a.kill()
    s.note(f"ckpt m0: {b.call('ckpt 0')}")
    return s.finish(), s.events


def c6_rollback(mode, mutate):
    """t1 w[0,1] publishes m0 and fails writing m1; then m0 is checkpointed."""
    s = Scenario(f"c6b-{mode}-{mutate or 'none'}", 2, mutate)
    a = s.proc("a", mode=mode, env={"CWAL_FAIL_TAG": "write-wal", "CWAL_FAIL_AT": "7"})
    b = s.proc("b", mode=mode)
    a.begin(1, 0, 3)
    a.put(0)
    a.put(1)
    s.note(f"t1 commit: {a.commit()}")
    s.note(f"ckpt m0: {b.call('ckpt 0')}")
    return s.finish(), s.events


def c7(mode, mutate):
    """t1 w[0,1] pauses after SQLite released m0's write lock; t2 w[0] begins."""
    s = Scenario(f"c7-{mode}-{mutate or 'none'}", 2, mutate)
    a = s.proc("a", mode=mode, env={"MW_PAUSE": "wunlock-m0"})
    b = s.proc("b", mode=mode, wait_ms=500)
    a.begin(1, 0, 3)
    a.put(0)
    a.put(1)
    a.commit_async()
    s.note(f"paused: {a.reached('wunlock-m0')}")
    if mode == "declared":
        s.note(f"t2 begin: {b.begin(2, 0, 1)}")
    else:
        b.begin(2, 0, 1)
        s.note(f"t2 put m0: {b.put(0)}")
    s.note(f"t2 commit: {b.commit()}")
    a.go("wunlock-m0")
    s.note(f"t1 commit: {a.commit_done()}")
    return s.finish(), s.events


def c8(mode, mutate):
    """A reader copies m0; t1 w[0] commits; then t2 w[1] commits; the reader copies m1."""
    s = Scenario(f"c8-{mode}-{mutate or 'none'}", 2, mutate)
    r = s.proc("r", role="reader", mode=mode, env={"MW_PAUSE": "cut-m0"})
    a, b = s.proc("a", mode=mode), s.proc("b", mode=mode)
    r.read_async()
    s.note(f"paused: {r.reached('cut-m0')}")
    a.begin(1, 0, 1)
    a.put(0)
    s.note(f"t1 commit: {a.commit()}")
    b.begin(2, 0, 2)
    b.put(1)
    s.note(f"t2 commit: {b.commit()}")
    r.go("cut-m0")
    s.note(f"reader: {r.read_done()}")
    return s.finish(), s.events


def c9_no_markers(mode, mutate):
    """t1 w[0,1] is killed after publishing m0 (recovery needs markers)."""
    s = Scenario(f"c9-{mode}-{mutate or 'none'}", 2, mutate)
    a = s.proc("a", mode=mode, env={"MW_KILL": "write-m1"})
    a.begin(1, 0, 3)
    a.put(0)
    a.put(1)
    s.note(f"t1 commit: {a.commit(timeout=3)}")
    return s.finish(), s.events


def c10_fenced_rebuild(mode, mutate):
    """t1 w[0,1] dies at phase two (published on both, windows still open)
    while b holds -alive but has not mapped any -shm yet. Nobody has the
    members' -shm open, so b must rebuild their wal-indexes although the
    dead commit fenced them; then b is alone and recovers."""
    s = Scenario(f"c10-{mode}-{mutate or 'none'}", 2, mutate)
    a = s.proc("a", mode=mode, env={"MW_KILL": "phase2"})
    b = s.proc("b", mode=mode, env={"MW_PAUSE": "open-sqlite"}, wait_ready=False)
    s.note(f"b paused in open: {b.reached('open-sqlite')}")
    a.begin(1, 0, 3)
    a.put(0)
    a.put(1)
    s.note(f"t1 commit: {a.commit(timeout=3)}")
    a.kill()
    b.go("open-sqlite")
    first = b.ready()
    s.note(f"b: {first}")
    violations, stats = s.finish()
    if not (first or "").startswith("ready"):
        violations.append(f"REC b could not open: {first}")
    return (violations, stats), s.events


# ---------------------------------------------------------------------------
# Cross-strategy scenarios (D18): declared and occ transactions in one set.
# x = m0, y = m1. Handles run `--mode mixed`; each begin names its strategy.
# An EXPECT line is a violation only in the unmutated run, so a mutation run
# is caught by the checker (ATOM/SER/DUR) alone.
# ---------------------------------------------------------------------------

def expect(v, mutate, ok, what):
    if not mutate and not ok:
        v.append(f"EXPECT {what}")


def x1(mode, mutate):
    """O (occ) reads x; D (declared r={y} w={x}) reads y, writes x, commits; O writes y: Conflict."""
    s = Scenario(f"x1-{mode}-{mutate or 'none'}", 2, mutate)
    o, d = s.proc("o", mode="mixed"), s.proc("d", mode="mixed")
    o.begin(1, 1, 2, "o")
    o.get(0)
    s.note(f"D begin: {d.begin(2, 2, 1, 'd')}")
    d.get(1)
    d.put(0)
    s.note(f"D commit: {d.commit()}")
    s.note(f"O put y: {o.put(1)}")
    res = o.commit()
    s.note(f"O commit: {res}")
    v, st = s.finish()
    expect(v, mutate, res == "err Conflict", f"O commit Conflict, got {res}")
    return (v, st), s.events


def x2a(mode, mutate):
    """D (declared r={x} w={y}) reads x; O (occ) writes x: Busy. (Mutation: O commits, a reader reads, D commits.)"""
    s = Scenario(f"x2a-{mode}-{mutate or 'none'}", 2, mutate)
    d, o, r = s.proc("d", mode="mixed"), s.proc("o", mode="mixed"), s.proc("r", role="reader", mode="mixed")
    d.begin(1, 1, 2, "d")
    d.get(0)
    o.begin(2, 0, 1, "o")
    res = o.put(0)
    s.note(f"O put x: {res}")
    if res == "ok":
        s.note(f"O commit: {o.commit()}")
        s.note(f"reader: {r.read()}")
    d.put(1)
    dres = d.commit()
    s.note(f"D commit: {dres}")
    v, st = s.finish()
    expect(v, mutate, res == "err Busy", f"O put x Busy, got {res}")
    expect(v, mutate, dres == "ok", f"D commit ok, got {dres}")
    return (v, st), s.events


def x2b(mode, mutate):
    """O (occ) writes x; D (declared r={x} w={y}) waits at begin; O commits; D reads O's x, commits."""
    s = Scenario(f"x2b-{mode}-{mutate or 'none'}", 2, mutate)
    o, d = s.proc("o", mode="mixed"), s.proc("d", mode="mixed")
    o.begin(2, 0, 1, "o")
    o.put(0)
    d.begin_async(3, 1, 2, "d")
    waited = d.begin_waits()
    s.note(f"D waited: {waited}")
    s.note(f"O commit: {o.commit()}")
    s.note(f"D begin: {d.begin_done()}")
    got = d.get(0)
    s.note(f"D get x: {got}")
    d.put(1)
    res = d.commit()
    s.note(f"D commit: {res}")
    v, st = s.finish()
    expect(v, mutate, waited, "D waited for O's R[x]")
    expect(v, mutate, got == "ok 2" and res == "ok", f"D read t2 and committed, got {got}, {res}")
    return (v, st), s.events


def x3a(mode, mutate):
    """D (declared w={x}) holds R[x]; O (occ) writes x: Busy; D commits."""
    s = Scenario(f"x3a-{mode}-{mutate or 'none'}", 2, mutate)
    d, o = s.proc("d", mode="mixed"), s.proc("o", mode="mixed")
    d.begin(1, 0, 1, "d")
    o.begin(2, 0, 1, "o")
    res = o.put(0)
    s.note(f"O put x: {res}")
    d.put(0)
    dres = d.commit()
    s.note(f"D commit: {dres}")
    v, st = s.finish()
    expect(v, mutate, res == "err Busy" and dres == "ok", f"O Busy and D ok, got {res}, {dres}")
    return (v, st), s.events


def x3b(mode, mutate):
    """O (occ) writes x first; D (declared w={x}) waits at begin; O commits; D writes x and commits."""
    s = Scenario(f"x3b-{mode}-{mutate or 'none'}", 2, mutate)
    o, d = s.proc("o", mode="mixed"), s.proc("d", mode="mixed")
    o.begin(1, 0, 1, "o")
    o.put(0)
    d.begin_async(2, 0, 1, "d")
    waited = d.begin_waits()
    ores = o.commit()
    s.note(f"D waited: {waited}; O commit: {ores}")
    s.note(f"D begin: {d.begin_done()}")
    d.put(0)
    res = d.commit()
    s.note(f"D commit: {res}")
    v, st = s.finish()
    expect(v, mutate, waited and ores == "ok" and res == "ok", f"D waited, both committed, got {waited}, {ores}, {res}")
    return (v, st), s.events


def x3c(mode, mutate):
    """O (occ) snapshot reads x; D (declared w={x}) writes x and commits; O writes x: Conflict."""
    s = Scenario(f"x3c-{mode}-{mutate or 'none'}", 2, mutate)
    o, d = s.proc("o", mode="mixed"), s.proc("d", mode="mixed")
    o.begin(1, 0, 1, "o")
    o.get(0)
    d.begin(2, 0, 1, "d")
    d.put(0)
    s.note(f"D commit: {d.commit()}")
    res = o.put(0)
    s.note(f"O put x: {res}")
    o.commit()
    v, st = s.finish()
    expect(v, mutate, res == "err Conflict", f"O put x Conflict, got {res}")
    return (v, st), s.events


def x4a(mode, mutate):
    """O (occ) holds R[x] EX and dies before its commit; the waiting D (declared w={x}) proceeds."""
    s = Scenario(f"x4a-{mode}-{mutate or 'none'}", 2, mutate)
    o, d = s.proc("o", mode="mixed"), s.proc("d", mode="mixed")
    o.begin(1, 0, 1, "o")
    o.put(0)
    d.begin_async(2, 0, 1, "d")
    waited = d.begin_waits()
    o.kill()
    b = d.begin_done()
    d.put(0)
    res = d.commit()
    s.note(f"D waited: {waited}; begin: {b}; commit: {res}")
    v, st = s.finish()
    expect(v, mutate, waited and res == "ok", f"D waited and committed, got {waited}, {res}")
    return (v, st), s.events


def x4b(mode, mutate):
    """O (occ) w={x,y} dies at its commit hook (windows open); the waiting D (declared w={x}) gets Fenced."""
    s = Scenario(f"x4b-{mode}-{mutate or 'none'}", 2, mutate)
    o = s.proc("o", mode="mixed", env={"MW_PAUSE": "hook"})
    d = s.proc("d", mode="mixed")
    o.begin(1, 0, 3, "o")
    o.put(0)
    o.put(1)
    o.commit_async()
    s.note(f"O at hook: {o.reached('hook')}")
    d.begin_async(2, 0, 1, "d")
    waited = d.begin_waits()
    o.kill()
    b = d.begin_done()
    s.note(f"D waited: {waited}; begin: {b}")
    v, st = s.finish()
    expect(v, mutate, waited and b == "err Fenced", f"D waited and was Fenced, got {waited}, {b}")
    return (v, st), s.events


def x5(mode, mutate):
    """D (declared w={y}) reads the undeclared x: refused. (Mutation: O writes x and commits, a reader reads, D commits.)"""
    s = Scenario(f"x5-{mode}-{mutate or 'none'}", 2, mutate)
    d, o, r = s.proc("d", mode="mixed"), s.proc("o", mode="mixed"), s.proc("r", role="reader", mode="mixed")
    d.begin(1, 0, 2, "d")
    res = d.get(0)
    s.note(f"D get undeclared x: {res}")
    o.begin(2, 0, 1, "o")
    o.put(0)
    s.note(f"O commit: {o.commit()}")
    s.note(f"reader: {r.read()}")
    s.note(f"D put y: {d.put(1)}")
    s.note(f"D commit: {d.commit()}")
    v, st = s.finish()
    expect(v, mutate, res == "err Protocol", f"D get x refused with Protocol, got {res}")
    return (v, st), s.events


def x6(mode, mutate, hold_ms=10):
    """Two declared workers hold R[x] SH (read x, write y or z, hold_ms each);
    two occ workers write x. Records occ aborts; passes with progress and no
    violation."""
    s = Scenario(f"x6-{mode}-{mutate or 'none'}", 3, mutate)
    env = dict(os.environ)
    if mutate:
        env["MW_MUTATE"] = mutate
    procs = []
    for i in range(4):
        declared = i < 2
        args = [BIN, "work", s.dir, "--members", "3", "--role", "writer", "--mode", "declared" if declared else "occ",
                "--label", f"x6w{i}", "--base", str(i + 1), "--seed", str(i + 7), "--txns", "40" if declared else "20",
                "--keys", "2", "--wmax", "1", "--rmax", "0", "--cross", "0", "--ckpt", "0", "--wait-ms", "10000",
                "--allow", "6" if declared else "1"] + (["--rfix", "1", "--hold-ms", str(hold_ms)] if declared else [])
        procs.append(subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, text=True))
    agg = {}
    timeout = False
    for p in procs:
        try:
            out, _ = p.communicate(timeout=120)
        except subprocess.TimeoutExpired:
            timeout = True
            p.kill()
            out, _ = p.communicate()
        for line in out.splitlines():
            if line.startswith("stats "):
                kv = dict(x.partition("=")[::2] for x in line.split()[1:])
                for k in ("ok_declared", "ok_occ", "abort_declared", "abort_occ", "busy", "conflict"):
                    agg[k] = agg.get(k, 0) + int(kv[k])
    s.note(f"hold={hold_ms}ms {agg} timeout={timeout}")
    v, st = s.finish()
    expect(v, mutate, not timeout and agg.get("ok_occ", 0) == 40 and agg.get("ok_declared", 0) == 80,
           f"every worker finished, got {agg} timeout={timeout}")
    return (v, st), s.events


# ---------------------------------------------------------------------------
# N3: a member's wal-index needs a rebuild while a declared transaction holds
# R[m] SH. The expected outcome is the declared transaction committing; under
# `no-rebuild-restart` it is refused, which is the failure these catch.
# ---------------------------------------------------------------------------

def shm_header(d, m):
    with open(os.path.join(d, f"m{m}.db-shm"), "rb") as f:
        b = f.read(96)
    return b[:48], b[48:96]


def zero_header(d, m):
    with open(os.path.join(d, f"m{m}.db-shm"), "r+b") as f:
        f.write(b"\0" * 96)


def n3_declared(s, d, tid, strat="d"):
    """D declared r={m1} w={m0}: begin, read m1, write m0, commit."""
    b = d.begin(tid, 2, 1, strat)
    g = d.get(1)
    d.put(0)
    c = d.commit()
    s.note(f"D begin={b} get m1={g} commit={c}")
    return b == "ok" and (g or "").startswith("ok") and c == "ok"


def n3a1(mode, mutate):
    """Every handle with the members' -shm open is gone; a new handle's
    declared transaction reads m1 (SQLite rebuilds the wal-index at open)."""
    s = Scenario(f"n3a1-{mode}-{mutate or 'none'}", 2, mutate)
    a = s.proc("a", mode="mixed")
    a.begin(1, 0, 2, "o")
    a.put(1)
    s.note(f"A commit: {a.commit()}")
    a.kill()
    d = s.proc("d", mode="mixed")
    ok = n3_declared(s, d, 2)
    v, st = s.finish()
    if not ok:
        v.append("N3 declared transaction refused")
    return (v, st), s.events


def n3a2(mode, mutate):
    """m1's wal-index header is uninitialised (zeroed) under a live, idle
    handle: a declared transaction, an occ one and a reader read m1. Stand-in
    for case (a): an open handle keeps every -shm mapped and SQLite's DMS
    lock held, so SQLite does not reinitialise a wal-index under it."""
    s = Scenario(f"n3a2-{mode}-{mutate or 'none'}", 2, mutate)
    a = s.proc("a", mode="mixed")
    a.begin(1, 0, 2, "o")
    a.put(1)
    s.note(f"A commit: {a.commit()}")
    a.kill()
    d = s.proc("d", mode="mixed")
    r = s.proc("r", role="reader", mode="mixed")
    zero_header(s.dir, 1)
    ok = n3_declared(s, d, 2)
    zero_header(s.dir, 1)
    b = d.begin(3, 0, 2, "o")
    g = d.get(1)
    d.put(1)
    c = d.commit()
    s.note(f"O begin={b} get m1={g} commit={c}")
    zero_header(s.dir, 1)
    rv = r.read()
    s.note(f"reader: {rv}")
    v, st = s.finish()
    if not ok:
        v.append("N3 declared transaction refused")
    if not (b == "ok" and (g or "").startswith("ok") and c == "ok" and (rv or "").startswith("ok")):
        v.append("N3 occ transaction or reader refused")
    return (v, st), s.events


def n3b(mode, mutate, killed="o"):
    """A writer (strategy `killed`) dies between the two wal-index header
    copies of its solo commit on m1; a declared transaction reads m1."""
    s = Scenario(f"n3b{killed}-{mode}-{mutate or 'none'}", 2, mutate)
    a = s.proc("a", mode="mixed", env={"MW_KILL": "hdr-m1"})
    d = s.proc("d", mode="mixed")
    a.begin(1, 0, 2, killed)
    a.put(1)
    s.note(f"A commit: {a.commit(timeout=3)}")
    a.kill()
    h0, h1 = shm_header(s.dir, 1)
    torn = h0 != h1
    s.note(f"m1 header torn: {torn}")
    ok = n3_declared(s, d, 2)
    v, st = s.finish()
    if not torn:
        v.append("HARNESS m1's header is not torn")
    if not ok:
        v.append("N3 declared transaction refused")
    return (v, st), s.events


def n3b_declared(mode, mutate):
    return n3b(mode, mutate, killed="d")


# (scenario, the defect it targets, which run must fail)
DIRECTED = [
    ("C1 write skew", c1, [("si", "")]),
    ("C2 read-only anomaly", c2, [("occ_nolock", "")]),
    ("C3 failed sync", c3_failed_sync, [("occ", "no-truncate-on-failure"), ("declared", "no-truncate-on-failure")]),
    ("C3 read set not fenced", c3_fence_read_set, [("occ", "fence-wset-only"), ("declared", "fence-wset-only")]),
    ("C3 dead writer read set", c3_read_intent, [("occ", "no-read-intent"), ("declared", "no-read-intent")]),
    ("C3 dead solo commit", c3_solo_discard, [("occ", "no-solo-discard"), ("declared", "no-solo-discard")]),
    ("C4 two torn commits", c4, [("occ", "single-newest-recovery"), ("declared", "single-newest-recovery")]),
    ("C5 != recovery rule", c5, [("occ", "ne-rule"), ("declared", "ne-rule")]),
    ("C6 death without fence", c6_death, [("occ", "no-death-fence"), ("occ", "no-death-check"), ("declared", "no-death-fence")]),
    ("C6 failure without fence", c6_rollback, [("occ", "no-fence-on-rollback"), ("occ", "ckpt-ignores-fence"), ("declared", "no-fence-on-rollback")]),
    ("C7 early release", c7, [("occ", "early-release"), ("declared", "early-release")]),
    ("C8 no solo window", c8, [("occ", "no-solo-window"), ("declared", "no-solo-window")]),
    ("markers", c9_no_markers, [("occ", "no-markers")]),
    ("C10 fenced wal-index rebuild", c10_fenced_rebuild, [("occ", "no-fenced-rebuild"), ("declared", "no-fenced-rebuild")]),
    # Cross-strategy (D18) and N3: mixed handles only.
    ("X1 declared writes, occ read", x1, [("mixed", "occ-no-read-validation")], ("mixed",)),
    ("X2a occ writes, declared read", x2a, [("mixed", "declared-no-read-reservation")], ("mixed",)),
    ("X2b declared waits for occ", x2b, [], ("mixed",)),
    ("X3a ww: declared first", x3a, [], ("mixed",)),
    ("X3b ww: occ first", x3b, [], ("mixed",)),
    ("X3c ww: declared after snap", x3c, [], ("mixed",)),
    ("X4a occ holder dies", x4a, [], ("mixed",)),
    ("X4b occ dies at hook", x4b, [], ("mixed",)),
    ("X5 undeclared member", x5, [("mixed", "no-footprint-gate")], ("mixed",)),
    ("X6 occ under declared SH", x6, [], ("mixed",)),
    ("N3a1 rebuild at open", n3a1, [], ("mixed",)),
    ("N3a2 uninitialised header", n3a2, [("mixed", "no-rebuild-restart")], ("mixed",)),
    ("N3b torn header (occ dies)", n3b, [("mixed", "no-rebuild-restart")], ("mixed",)),
    ("N3b torn header (decl dies)", n3b_declared, [("mixed", "no-rebuild-restart")], ("mixed",)),
]


def run_directed(only=None, verbose=False):
    bad = 0
    for title, fn, defects, *modes in DIRECTED:
        if only and not any(o in title for o in only):
            continue
        runs = [(m, "", False) for m in (modes[0] if modes else ("declared", "occ"))] + [(m, mu, True) for m, mu in defects]
        for mode, mutate, must_fail in runs:
            t0 = time.time()
            try:
                (violations, stats), events = fn(mode, mutate)
            except Exception as e:  # harness problem
                violations, stats, events = [f"HARNESS {type(e).__name__}: {e}"], {}, []
            failed = bool(violations)
            ok = failed == must_fail and not any(v.startswith("HARNESS") for v in violations)
            bad += not ok
            want = "caught" if must_fail else "clean"
            got = "caught" if failed else "clean"
            print(f"{'PASS' if ok else 'FAIL'} {title:30} {mode:10} {mutate or '-':28} want={want:6} got={got:6} "
                  f"({time.time() - t0:.1f}s)", flush=True)
            if verbose or not ok or must_fail:
                for v in violations[:4]:
                    print(f"      {v}")
            if verbose or not ok:
                for e in events:
                    print(f"      . {e}")
    print(f"directed: {'all expected' if bad == 0 else f'{bad} unexpected'}", flush=True)
    return bad


# ---------------------------------------------------------------------------
# Randomized stress
# ---------------------------------------------------------------------------

FAULTS = ["none", "kill-one", "kill-all", "powerloss", "powerloss-at-point", "sync-fail", "sync-and-truncate-fail", "kill-at-point"]
POINTS = ["hook", "write-m0", "write-m1", "sync-m0", "sync-m1", "sync-m2", "wunlock-m0", "phase2", "closed", "page", "rex-m1", "rsh-m0",
          "hdr-m0", "hdr-m1"]


def open_idle(d, members, n, mode, label):
    """n writer handles that open and then wait (exec, no commands)."""
    procs, errs = [], []
    for i in range(n):
        env = dict(os.environ)
        env.update({"MW_LABEL": f"{label}i{i}", "MW_PAUSE_DIR": d})
        p = subprocess.Popen([BIN, "exec", d, "--members", str(members), "--role", "writer", "--mode", mode],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, text=True)
        first = p.stdout.readline().strip()
        if not first.startswith("ready"):
            errs.append(f"idle {i}: {first}")
        procs.append(p)
    return procs, errs


def close_idle(procs, kill=False):
    for p in procs:
        if p.poll() is None:
            if kill:
                p.send_signal(signal.SIGKILL)
            else:
                try:
                    p.stdin.write("close\n")
                    p.stdin.flush()
                except BrokenPipeError:
                    pass
    for p in procs:
        try:
            p.wait(timeout=60)
        except subprocess.TimeoutExpired:
            p.send_signal(signal.SIGKILL)
            p.wait()
        for stream in (p.stdin, p.stdout, p.stderr):
            try:
                stream.close()
            except BrokenPipeError:
                pass


def stress(mode, mutate="", rounds=12, writers=3, readers=1, members=4, txns=60, seed=1, faults=None, verbose=False, tag="",
           ckpt=8, cross=50, idle=0):
    rnd = random.Random(seed)
    d = os.path.join(WORK, f"stress-{mode}-{mutate or 'none'}-{seed}{tag}")
    shutil.rmtree(d, ignore_errors=True)
    subprocess.run([BIN, "seed", d, "--members", str(members), "--keys", "3"], check=True, capture_output=True)
    faults = faults or FAULTS
    err_text = ""
    agg = {"killed": 0, "fenced_exit": 0}
    fault_log = []
    for rd in range(rounds):
        fault = rnd.choice(faults)
        fault_log.append(fault)
        powerloss = fault in ("powerloss", "powerloss-at-point")
        # Idle writable handles: open before the round, hold their slots.
        idle_procs, idle_errs = open_idle(d, members, idle, mode, f"r{rd}") if idle else ([], [])
        for e in idle_errs:
            err_text += "REC " + e + "\n"
        procs = []
        for i in range(writers + readers):
            role = "writer" if i < writers else "reader"
            env = dict(os.environ)
            env.update({"CWAL_SEED": str(rnd.randrange(1 << 30)), "MW_LABEL": f"r{rd}p{i}", "MW_PAUSE_DIR": d})
            if mutate:
                env["MW_MUTATE"] = mutate
            if powerloss:
                env["CWAL_POWERLOSS"] = "1"
            if role == "writer" and i == 0:
                if fault == "sync-fail":
                    env.update({"CWAL_FAIL_TAG": "sync-wal", "CWAL_FAIL_AT": str(rnd.randint(1, 30))})
                elif fault == "sync-and-truncate-fail":
                    env.update({"CWAL_FAIL_TAG": "sync-wal,rollback-truncate,discard-truncate", "CWAL_FAIL_AT": str(rnd.randint(1, 30)), "CWAL_FAIL_STICKY": "1"})
                elif fault == "kill-at-point":
                    env["MW_KILL"] = f"{rnd.choice(POINTS)}:{rnd.randint(1, 20)}"
                    fault_log[-1] += f"({env['MW_KILL']})"
                elif fault == "powerloss-at-point":
                    env["MW_STOP"] = f"{rnd.choice(POINTS)}:{rnd.randint(1, 20)}"
                    fault_log[-1] += f"({env['MW_STOP']})"
            allow = (1 << members) - 1
            args = [BIN, "work", d, "--members", str(members), "--role", role, "--mode", mode,
                    "--label", f"r{rd}p{i}", "--base", str(rd * 32 + i + 1), "--seed", str(rnd.randrange(1 << 30)),
                    "--txns", str(txns if role == "writer" else 1_000_000), "--keys", "3",
                    "--wmax", "3", "--rmax", "2", "--cross", str(cross), "--ckpt", str(ckpt), "--allow", str(allow), "--wait-ms", "3000"]
            procs.append(subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, text=True))
        stopper = None
        if fault in ("kill-one", "kill-all", "powerloss"):
            time.sleep(rnd.uniform(0.01, 0.4))
            if fault == "kill-one":
                procs[rnd.randrange(writers)].send_signal(signal.SIGKILL)
            elif fault == "kill-all":
                for p in procs + idle_procs:
                    p.send_signal(signal.SIGKILL)
            else:
                env = dict(os.environ)
                env["CWAL_POWERLOSS"] = "1"
                stopper = subprocess.run([BIN, "exec", d, "--members", str(members), "--role", "reader"],
                                         input="stop\n", capture_output=True, text=True, env=env, timeout=60)
        deadline = time.time() + 120
        for p in procs[:writers]:
            try:
                p.wait(timeout=max(1, deadline - time.time()))
            except subprocess.TimeoutExpired:
                fault_log[-1] += "+timeout"
                p.send_signal(signal.SIGKILL)
                p.wait()
        open(os.path.join(d, "done"), "w").close()
        for p in procs[writers:]:
            try:
                p.wait(timeout=30)
            except subprocess.TimeoutExpired:
                p.send_signal(signal.SIGKILL)
                p.wait()
        os.unlink(os.path.join(d, "done"))
        # A power loss stops every process; idle handles wait on stdin and
        # never see the stop request, so they die here, before plapply.
        close_idle(idle_procs, kill=powerloss)
        for p in procs:
            out, err = p.communicate()
            err_text += err
            if p.returncode == -signal.SIGKILL:
                agg["killed"] += 1
            for line in out.splitlines():
                if line.startswith("stats "):
                    for kv in line.split()[1:]:
                        k, _, val = kv.partition("=")
                        if k in ("finished_dead", "discarded_dead", "fenced_dead", "fenced_failed", "truncated_failed",
                                 "conflict", "busy", "retry", "fenced", "io", "rebuild", "rebuild_restarts",
                                 "ok_declared", "ok_occ", "abort_declared", "abort_occ"):
                            agg[k] = agg.get(k, 0) + int(val)
            if verbose:
                sys.stdout.write(out)
            for line in out.splitlines():
                if line.startswith("open-err"):
                    err_text += "REC " + line + "\n"
        if powerloss:
            # Every process is dead: now the unsynced writes are lost or torn.
            r = subprocess.run([BIN, "plapply", d, "--seed", str(rnd.randrange(1 << 30))], capture_output=True, text=True)
            if r.returncode != 0:
                err_text += "REC plapply failed " + r.stdout + r.stderr + "\n"
            else:
                agg["pl_lost"] = agg.get("pl_lost", 0) + int(r.stdout.split("lost=")[1])
        for name in os.listdir(d):
            if name.endswith(".reached") or name.endswith(".go") or name.endswith("-mw-undo"):
                os.unlink(os.path.join(d, name))
    text = dump(d, members, mutate)
    violations, stats = check(d, members, text)
    drops = 0
    for name in os.listdir(d):
        if name.startswith("log-"):
            with open(os.path.join(d, name)) as f:
                for line in f:
                    drops += line.startswith("Y ") and line.count("drop=")
                    agg["fenced_exit"] += line.startswith("X fenced")
    agg["recovery_drops"] = drops
    stats.update(agg)
    for line in err_text.splitlines():
        if line.startswith("LIVE") or line.startswith("REC") or line.startswith("panic") or "reached unreachable" in line:
            violations.append(line)
    return violations, stats, fault_log


def slots(members):
    """D20: 64 writable handles open at once; the 65th open is refused
    (Busy). Then one of them commits, and a reader checks the set."""
    sc = Scenario(f"slots-{members}", members)
    procs, errs = open_idle(sc.dir, members, 64, "mixed", "s")
    extra = subprocess.run([BIN, "exec", sc.dir, "--members", str(members), "--role", "writer", "--mode", "mixed"],
                           input="close\n", capture_output=True, text=True, timeout=60)
    first = extra.stdout.splitlines()[0] if extra.stdout else ""
    close_idle(procs)
    v, st = sc.finish()
    v += [f"OPEN {e}" for e in errs]
    if not first.startswith("open-err Busy"):
        v.append(f"EXPECT the 65th open refused with Busy, got {first!r}")
    print(f"{'PASS' if not v else 'FAIL'} slots members={members}: 64 open ({len(errs)} failed), 65th: {first}", flush=True)
    for x in v[:6]:
        print(f"      {x}", flush=True)
    return v


def fsyncs(n=50, members=4):
    """fsyncs per successful commit: MW (declared, occ) against plain SQLite
    (synchronous=FULL, same VFS, same rows) for fixed write sets."""
    rows = []
    for wmask in (0b1, 0b11, 0b111):
        d = os.path.join(WORK, f"fsync-plain-{wmask}")
        shutil.rmtree(d, ignore_errors=True)
        subprocess.run([BIN, "seed", d, "--members", str(members), "--keys", "2"], check=True, capture_output=True)
        subprocess.run([BIN, "plain", d, "--members", str(members), "--txns", "1", "--wmask", "15"], check=True, capture_output=True)
        out = subprocess.run([BIN, "plain", d, "--members", str(members), "--txns", str(n), "--wmask", str(wmask)],
                             check=True, capture_output=True, text=True).stdout
        plain = int(out.split("syncs=")[1].split()[0]) / n
        got = {}
        for mode in ("declared", "occ"):
            sc = Scenario(f"fsync-{mode}-{wmask}", members)
            p = sc.proc("w", mode=mode)
            s0 = int(p.call("state").split("syncs=")[1].split()[0])
            for i in range(n):
                p.begin(2000 + i, 0, wmask)
                for m in range(members):
                    if wmask >> m & 1:
                        p.put(m, 0)
                if p.commit() != "ok":
                    raise RuntimeError("commit failed")
            s1 = int(p.call("state").split("syncs=")[1].split()[0])
            got[mode] = (s1 - s0) / n
            v, _ = sc.finish()
            if v:
                raise RuntimeError(f"fsync run violated a check: {v[:3]}")
        rows.append((bin(wmask).count("1"), plain, got["declared"], got["occ"]))
        print(f"members-written={rows[-1][0]} fsyncs/commit plain={plain:.2f} declared={got['declared']:.2f} occ={got['occ']:.2f}", flush=True)
    return rows


def throughput(txns=300, writer_counts=(1, 2, 4), reps=3, members=4):
    """Disjoint writers: writer i commits only to member i. `global` makes
    every writer reserve every member (a set-wide single writer) as the
    baseline. Run WORK on a real disk (fsync cost), not tmpfs."""
    results = {}
    for nw in writer_counts:
        for variant in ("global", "declared", "occ"):
            rates = []
            for rep in range(reps):
                sc = Scenario(f"tput-{variant}-{nw}-{rep}", members)
                mode = "declared" if variant == "global" else variant
                procs = []
                t0 = time.monotonic()
                for i in range(nw):
                    args = [BIN, "work", sc.dir, "--members", str(members), "--role", "writer", "--mode", mode,
                            "--label", f"w{i}", "--base", str(i + 1), "--seed", str(rep * 16 + i), "--txns", str(txns),
                            "--keys", "2", "--wmax", "1", "--rmax", "0", "--cross", "0", "--ckpt", "0",
                            "--allow", str(1 << i), "--wait-ms", "60000", "--global", "1" if variant == "global" else "0"]
                    procs.append(subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True))
                ok = syncs = busy = 0
                for p in procs:
                    out, _ = p.communicate()
                    for line in out.splitlines():
                        if line.startswith("stats "):
                            kv = dict(x.partition("=")[::2] for x in line.split()[1:])
                            ok += int(kv["ok"]); syncs += int(kv["syncs"]); busy += int(kv["busy"])
                wall = time.monotonic() - t0
                if ok != nw * txns:
                    raise RuntimeError(f"{variant} {nw}: {ok} of {nw * txns} commits")
                rates.append(ok / wall)
                v, _ = sc.finish()
                if v:
                    raise RuntimeError(f"throughput run violated a check: {v[:3]}")
                shutil.rmtree(sc.dir, ignore_errors=True)
            rates.sort()
            results[(nw, variant)] = rates
            print(f"writers={nw} {variant:8} commits/s median={rates[len(rates) // 2]:.0f} all={[round(r) for r in rates]} "
                  f"syncs/commit={syncs / ok:.2f} busy={busy}", flush=True)
    return results


def main():
    global BIN, WORK
    ap = argparse.ArgumentParser()
    ap.add_argument("--bin", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("what", choices=["directed", "stress", "matrix", "fsyncs", "throughput", "slots"])
    ap.add_argument("--only", nargs="*")
    ap.add_argument("--mode", default="occ")
    ap.add_argument("--mutate", default="")
    ap.add_argument("--rounds", type=int, default=12)
    ap.add_argument("--seeds", type=int, default=3)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--writers", type=int, default=3)
    ap.add_argument("--members", type=int, default=4)
    ap.add_argument("--txns", type=int, default=60)
    ap.add_argument("--idle", type=int, default=0, help="idle writable handles per round (stress)")
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--faults", default="", help="comma-separated subset of " + ",".join(FAULTS))
    a = ap.parse_args()
    BIN, WORK = os.path.abspath(a.bin), os.path.abspath(a.work)
    os.makedirs(WORK, exist_ok=True)
    if a.what == "directed":
        sys.exit(1 if run_directed(a.only, a.verbose) else 0)
    if a.what == "fsyncs":
        rows = fsyncs()
        sys.exit(0 if all(abs(r[2] - r[1]) < 1e-9 and abs(r[3] - r[1]) < 1e-9 for r in rows) else 1)
    if a.what == "slots":
        sys.exit(1 if slots(a.members) else 0)
    if a.what == "throughput":
        throughput(txns=a.txns)
        sys.exit(0)
    if a.what == "stress":
        bad = 0
        for s in range(a.seed, a.seed + a.seeds):
            t0 = time.time()
            v, st, fl = stress(a.mode, a.mutate, a.rounds, a.writers, 1, a.members, a.txns, s, verbose=a.verbose,
                               faults=a.faults.split(",") if a.faults else None, idle=a.idle)
            bad += bool(v)
            print(f"{'FAIL' if v else 'ok  '} stress {a.mode} {a.mutate or '-'} seed={s} {st} faults={','.join(fl)} ({time.time() - t0:.1f}s)", flush=True)
            for x in v[:6]:
                print(f"      {x}", flush=True)
        sys.exit(1 if bad else 0)
    # matrix: correct modes must stay clean; every unsafe variant should be caught.
    configs = [("declared", ""), ("occ", ""), ("si", ""), ("occ_nolock", "")]
    bad = 0
    for mode, mutate in configs:
        caught = 0
        t0 = time.time()
        for s in range(a.seed, a.seed + a.seeds):
            v, st, fl = stress(mode, mutate, a.rounds, a.writers, 1, a.members, a.txns, s)
            caught += bool(v)
            if v and mode in ("declared", "occ"):
                print(f"      {mode} seed={s}: {v[:3]} faults={fl}", flush=True)
        safe = mode in ("declared", "occ") and not mutate
        ok = (caught == 0) if safe else True
        bad += not ok
        print(f"{'PASS' if ok else 'FAIL'} matrix {mode:10} {mutate or '-':24} caught {caught}/{a.seeds} ({time.time() - t0:.1f}s)", flush=True)
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
