#!/usr/bin/env python3
"""Explicit-state model check of the CWAL protocol (section 8).

Breadth-first search over every interleaving of one writer, one reader and
crashes on a small set of members. Two models:

  protocol    commits, publication windows, seqlock reads, checkpoints,
              writer kills, crashes, power loss, writer reopen (discard,
              numbering) and recovery. Checks S1 (every completed read sees
              one committed state), S2 (recovery leaves each transaction on
              all of its members or none) and S3 (acknowledged commits
              survive) and S4 (no marker number is used twice). The correct
              protocol must also never be refused.

  ckpt        one member's snapshot open (with the shared checkpoint lock
              skipped and validated by the counter) against a checkpointer
              (exclusive lock, counter, read-mark scan, nBackfillAttempted,
              copy, release). Checks that no checkpoint records an intent
              past an open snapshot (what Conn.snapshotIntact tests).

  own         member ownership (acquireMember) and its interaction with
              recovery: handles of two sets that share a member, plus a
              second handle of one set, open, close and are killed at any
              step. Checks O1 (no two sets have a member open at once) and
              O2 (alone recovery never truncates a member that another
              handle has open).

  membership  live bind, split and unbind (#295) on a multi-writer set:
              a membership-changing writer, an optimistic writer, a reader,
              a foreign set that claims free store files, autocheckpoints of
              main, and a crash with the opener rule at any step. Checks I1
              to I5 of #295 for the rule variants in `Membership` (B and A
              must hold; the issue's rules as written must show the
              counterexample reported in #295).

  marks       a declared transaction's read that answers SQLite's
              read-mark update BUSY when a usable mark exists (#294),
              against another reader and a foreign PASSIVE checkpoint.
              Checks that every begin ends without SQLITE_PROTOCOL, on a
              mark at or below its snapshot, and that no checkpoint copies
              past a held mark.

  ./model.py                       # all models, then every mutation
  ./model.py --model protocol --mutation no-seq-check --trace

Each mutation removes the same mechanism as the prototype's mutation of the
same name. Mechanisms below SQLite's API (the open gate, the late -alive
check, the authorizer, the frame guard) are not modelled; the torture suite
covers them.
"""
import argparse, collections, sys, time

# ---------------------------------------------------------------------------
# Protocol model
# ---------------------------------------------------------------------------

# A frame is one commit on one member: (tid, num, mask). tid identifies the
# transaction for checking; num is its marker number (0: single-member).
P = collections.namedtuple("P", "wal synced mx db shm_ok seq hdr cross broken writer reader hist acked num_hi kills crashes used")


def visible_at(s, m, mx):
    """Frames SQLite shows for member m at wal-index mxFrame mx."""
    db, wal = s.db[m], s.wal[m]
    return db + wal[len(db):mx] if mx >= len(db) else db


def visible(s, m):
    return visible_at(s, m, s.mx[m])


def last_marker(frames):
    for f in reversed(frames):
        if f[1]:
            return f[1], f[2]
    return 0, ()


def setm(t, m, v):
    return t[:m] + (v,) + t[m + 1:]


class Protocol:
    def __init__(self, mut, members=3, txns=3, masks=((0,), (1,), (0, 1), (1, 2)), foreign=False, power=True):
        self.mut, self.n, self.k, self.masks, self.foreign, self.power = mut, members, txns, masks, foreign, power

    def m(self, name):
        return name in self.mut

    def init(self):
        e = ((),) * self.n
        z = (0,) * self.n
        return P(e, z, z, e, True, 0, z, 0, 0, ("idle", 0), ("idle",), (), frozenset(), 0, 1, 1, frozenset())

    # -- helpers ----------------------------------------------------------

    def committed(self, s):
        tids = set(s.acked)
        for m in range(self.n):
            tids.update(f[0] for f in visible(s, m))
        return tids

    def consistent(self, s, obs, committed):
        """obs[m]: frames seen on member m. Each transaction is on all of its
        members or none, and no committed transaction is missing before a
        visible later one."""
        seen = {}
        for m in range(self.n):
            for f in obs[m]:
                seen.setdefault(f[0], set()).add(m)
        for tid, mask in s.hist:
            if tid in seen and seen[tid] != set(mask):
                return f"transaction {tid} on members {sorted(seen[tid])} of {list(mask)}"
        if seen:
            newest = max(seen)
            for tid, _ in s.hist:
                if tid < newest and tid in committed and tid not in seen:
                    return f"transaction {newest} visible without earlier committed {tid}"
        return None

    def readable(self, s, role):
        if s.broken:
            return False
        if s.seq % 2 == 0 or not s.cross or self.m("no-cross-flag"):
            return True
        return role == "reader" and s.writer is not None

    def writer_counter(self, s):
        """conn.txn after open: the largest visible marker, then a new epoch."""
        hi = max(last_marker(visible(s, m))[0] for m in range(self.n))
        return hi if self.m("no-txn-epoch") else max(hi, s.num_hi)

    def recover(self, s):
        """Conn.recover on the files: every valid WAL frame counts."""
        full = [visible_at(s, m, max(len(s.wal[m]), len(s.db[m]))) for m in range(self.n)]
        markers = [last_marker(full[m]) for m in range(self.n)]
        newest = max(markers)
        wal = s.wal
        if newest[0]:
            torn = False
            for m in range(self.n):
                if markers[m][0] == newest[0] and (markers[m][1] != newest[1] or m not in newest[1]):
                    return None, "markers disagree"
                if m in newest[1] and markers[m][0] != newest[0]:
                    torn = True
            if torn and not self.m("no-marker-rollback"):
                for m in range(self.n):
                    if markers[m][0] != newest[0]:
                        continue
                    if not wal[m]:
                        return None, "no commit to remove"
                    keep = len(wal[m]) - 1
                    # backfilledPast needs the -shm; the marker-root-page
                    # comparison (pageCheckpointed) reads the database file.
                    # The repair lock keeps checkpoints out until truncation,
                    # so this step is atomic.
                    seen = s.shm_ok or not self.m("no-root-check")
                    if seen and len(s.db[m]) > keep and not self.m("no-backfill-check"):
                        return None, "torn commit already checkpointed"
                    wal = setm(wal, m, wal[m][:keep])
        mx = tuple(len(w) for w in wal)
        s = s._replace(wal=wal, synced=mx, mx=mx, shm_ok=True, seq=0, cross=0, broken=0, reader=("idle",))
        return s._replace(writer=("idle", self.writer_counter(s))), None

    # -- transitions ------------------------------------------------------

    def next(self, s):
        """Yield (action, state, violation)."""
        yield from self.writer_steps(s)
        yield from self.reader_steps(s)
        if s.writer is not None and s.kills:
            yield "kill writer", s._replace(writer=None, kills=s.kills - 1), None
        if s.writer is None and s.reader is not None and self.readable(s, "writer"):
            yield from self.writer_open(s)
        if s.crashes and (s.writer is not None or s.reader is not None):
            yield from self.crash(s)
        if s.writer is None and s.reader is None:
            r, why = self.recover(s)
            if r is None:
                yield "recover: refused", None, ("refused", why)
            else:
                v = self.consistent(r, [visible(r, m) for m in range(self.n)], set())
                if v is None:
                    lost = [t for t in r.acked if all(t not in {f[0] for f in visible(r, m)} for m in range(self.n))]
                    v = f"acknowledged transaction {lost[0]} lost" if lost else None
                yield "recover", r, ("S2/S3", v) if v else None
        if self.foreign or self.m("no-ckpt-gate"):
            # A checkpoint the gate would refuse: a reader's or an outside
            # connection's, at any time.
            for m in range(self.n):
                if s.reader is not None and len(s.db[m]) < s.mx[m]:
                    yield f"foreign checkpoint m{m}", s._replace(db=setm(s.db, m, visible(s, m))), None

    def writer_open(self, s):
        seq = s.seq + 1 if s.seq % 2 else s.seq
        wal, synced = s.wal, s.synced
        if not self.m("no-discard-unpublished"):
            wal = tuple(w[:s.mx[m]] for m, w in enumerate(wal))
            synced = tuple(min(x, s.mx[m]) for m, x in enumerate(synced))
        s = s._replace(seq=seq, wal=wal, synced=synced)
        yield "writer open", s._replace(writer=("idle", self.writer_counter(s))), None

    def crash(self, s):
        dead = s._replace(writer=None, reader=None, crashes=s.crashes - 1)
        yield "kill all", dead, None
        if not self.power:
            return
        # Power loss: unsynced frames may be lost; the -shm may be lost.
        opts = [[w] if len(w) == s.synced[m] else [w, w[:s.synced[m]]] for m, w in enumerate(s.wal)]
        def walk(i, acc):
            if i == self.n:
                yield tuple(acc)
            else:
                for w in opts[i]:
                    yield from walk(i + 1, acc + [w])
        for wal in walk(0, []):
            yield "power loss", dead._replace(wal=wal, synced=tuple(len(w) for w in wal), shm_ok=False), None

    def writer_steps(self, s):
        w = s.writer
        if w is None:
            return
        if w[0] == "idle":
            counter = w[1]
            if len(s.hist) < self.k and not s.broken:
                tid = len(s.hist) + 1
                for mask in self.masks:
                    cross = len(mask) >= 2
                    num = counter + 1 if cross and not self.m("no-markers") else 0
                    c2 = num or counter
                    bad = ("S4", f"marker number {num} reused by t{tid}") if num and num in s.used else None
                    yield f"begin t{tid} {list(mask)}", s._replace(
                        writer=("c", c2, tid, mask, num, 0, False, False), used=s.used | {num} if num else s.used,
                        hist=s.hist + ((tid, mask),), num_hi=max(s.num_hi, c2)), bad
            if not s.broken and any(len(s.db[m]) < s.mx[m] for m in range(self.n)):
                yield "checkpoint", s._replace(db=tuple(visible(s, m) for m in range(self.n))), None
            return
        _, counter, tid, mask, num, step, any_frame, win = w
        steps = [(op, m) for m in mask for op in "wsp"] + [("2", None)]
        op, m = steps[step]
        nxt = lambda **kw: w[:5] + (step + 1, kw.get("any_frame", any_frame), kw.get("win", win))
        if op == "w":
            wal = setm(s.wal, m, s.wal[m][:s.mx[m]] + ((tid, num, mask),))
            yield f"t{tid} write m{m}", s._replace(wal=wal, synced=setm(s.synced, m, min(s.synced[m], s.mx[m])),
                                                   writer=nxt(any_frame=True)), None
        elif op == "s":
            ok = s._replace(synced=setm(s.synced, m, len(s.wal[m])))
            cross = len(mask) >= 2
            if not win and not self.m("no-gate") and (cross or not self.m("no-solo-window")):
                ok = ok._replace(hdr=s.mx, cross=int(cross), seq=s.seq + 1)
                yield f"t{tid} sync m{m}, window opens", ok._replace(writer=nxt(win=True)), None
            else:
                yield f"t{tid} sync m{m}", ok._replace(writer=nxt()), None
            # The sync fails: SQLite rolls back; the rollback hook runs.
            f = s._replace(writer=("idle", counter))
            if cross and any_frame:
                f = f._replace(broken=1)
            if win:
                f = f._replace(seq=f.seq + 1)
            yield f"t{tid} sync m{m} fails", f, None
        elif op == "p":
            yield f"t{tid} publish m{m}", s._replace(mx=setm(s.mx, m, len(s.wal[m])), writer=nxt()), None
        else:
            yield f"t{tid} phase two", s._replace(seq=s.seq + 1 if win else s.seq, writer=("idle", counter),
                                                  acked=s.acked | {tid}), None

    def reader_steps(self, s):
        r = s.reader
        if r is None:
            return
        if r[0] == "idle":
            if not self.readable(s, "reader"):
                return  # Broken: refused, not a violation.
            if s.seq % 2 == 0:
                yield "read: begin", s._replace(reader=("pin", s.seq, (), not self.m("no-seq-check"))), None
            elif self.m("no-snapshot-open"):
                yield "read: begin in window, pin", s._replace(reader=("pin", s.seq, (), False)), None
            else:
                yield "read: copy headers", s._replace(reader=("odd", s.seq, s.hdr)), None
        elif r[0] == "pin":
            _, s1, obs, check = r
            m = len(obs)
            if m < self.n:
                yield f"read: pin m{m}", s._replace(reader=("pin", s1, obs + (visible(s, m),), check)), None
            elif check and s.seq != s1:
                yield "read: seq changed, retry", s._replace(reader=("idle",)), None
            else:
                yield from self.finish_read(s, obs)
        elif r[0] == "odd":
            _, s1, hdrs = r
            if s.seq != s1:
                yield "read: seq changed, retry", s._replace(reader=("idle",)), None
            elif any(len(s.db[m]) > hdrs[m] for m in range(self.n)):
                yield "read: snapshot open fails", s._replace(reader=("wait", s1)), None
            else:
                yield from self.finish_read(s, tuple(visible_at(s, m, hdrs[m]) for m in range(self.n)))
        elif r[0] == "wait":
            if s.seq != r[1]:
                yield "read: window ended", s._replace(reader=("idle",)), None

    def finish_read(self, s, obs):
        v = self.consistent(s, obs, self.committed(s))
        yield "read: done " + " ".join(f"m{m}={[f[0] for f in o]}" for m, o in enumerate(obs)), \
            s._replace(reader=("idle",)), ("S1", v) if v else None


# ---------------------------------------------------------------------------
# Checkpoint-counter model
# ---------------------------------------------------------------------------

# One member. The WAL has frames 1..mx; the reader opens a snapshot at
# snap < mx (it started inside a window). The checkpointer copies frames up
# to the smallest read mark it sees.
C = collections.namedtuple("C", "active started attempted mark rpc rstart rlock wpc wlimit wcount")


class Ckpt:
    """Sequentially consistent (the prototype issues full barriers at both
    points where this matters; see ioShmLock and ckptLockShared).

    Reader (sqlite3_snapshot_open with ckptLockShared):
      take:    load counter; active != 0 (or no-ckpt-skip) -> take SQLite's
               real shared lock instead, which waits for and then excludes
               the checkpointer's exclusive lock; else remember started
      check:   attempted > snap -> open fails (SQLITE_ERROR_SNAPSHOT)
      mark:    store read mark = snap
      release: skipped lock: load counter, started changed -> retry;
               real lock: unlock
    Checkpointer (exclusive checkpoint lock through ioShmLock), twice:
      lock, inc (active += 1, started += 1), scan (limit = min(mx, mark)),
      intent (nBackfillAttempted = limit), dec (active -= 1) and unlock.
    ckpt-inc-late moves inc after scan; ckpt-dec-early moves dec before intent.
    """
    MX, SNAP = 3, 1

    def __init__(self, mut):
        self.mut = mut
        self.order = ["lock", "inc", "scan", "intent", "dec"]
        if "ckpt-inc-late" in mut:
            self.order = ["lock", "scan", "inc", "intent", "dec"]
        if "ckpt-dec-early" in mut:
            self.order = ["lock", "inc", "scan", "dec", "intent"]

    def init(self):
        return C(0, 0, 0, None, "take", 0, False, 0, None, 2)

    def next(self, s):
        m = self.mut
        holding = 0 < s.wpc  # checkpointer holds the exclusive lock
        if s.rpc == "take":
            if s.active or "no-ckpt-skip" in m:
                if not holding:
                    yield "reader takes real shared lock", s._replace(rpc="check", rlock=True), None
            else:
                yield "reader skips lock", s._replace(rpc="check", rstart=s.started), None
        elif s.rpc == "check":
            if s.attempted > self.SNAP:
                yield "reader open fails", s._replace(rpc="done", rlock=False), None
            else:
                yield "reader check ok", s._replace(rpc="mark"), None
        elif s.rpc == "mark":
            yield "reader stores read mark", s._replace(rpc="release", mark=self.SNAP), None
        elif s.rpc == "release":
            if s.rlock:
                yield "reader unlocks: open", s._replace(rpc="open", rlock=False), None
            elif s.started != s.rstart and "no-ckpt-validate" not in m:
                yield "reader: checkpoint started, retry", s._replace(rpc="take", mark=None), None
            else:
                yield "reader: open", s._replace(rpc="open"), None
        if s.wcount:
            op = self.order[s.wpc]
            nxt = (s.wpc + 1) % len(self.order)
            if op == "lock":
                if not s.rlock:
                    yield "ckpt takes exclusive lock", s._replace(wpc=nxt), None
            elif op == "inc":
                yield "ckpt counter += 1", s._replace(active=s.active + 1, started=s.started + 1, wpc=nxt), None
            elif op == "scan":
                limit = self.MX if s.mark is None else min(self.MX, s.mark)
                yield f"ckpt scans read marks: limit {limit}", s._replace(wlimit=limit, wpc=nxt), None
            elif op == "intent":
                yield "ckpt records nBackfillAttempted", s._replace(attempted=max(s.attempted, s.wlimit), wpc=nxt, wcount=s.wcount - (nxt == 0)), None
            else:
                yield "ckpt counter -= 1, unlock", s._replace(active=s.active - 1, wpc=nxt, wcount=s.wcount - (nxt == 0)), None
        if s.rpc == "open" and s.attempted > self.SNAP:
            yield "violation", s, ("snapshot", f"nBackfillAttempted {s.attempted} past open snapshot {self.SNAP}")


# ---------------------------------------------------------------------------
# Member-ownership model
# ---------------------------------------------------------------------------

# Per member m: own[m], the flock holders of m's -cwal-own as (handle, "EX"
# or "SH"); ident[m], its recorded identity (None, ("partial", set) or a
# set); gate[m], the handle holding m's -cwal-mgate. alive[x]: holders of
# set x's -cwal-alive. A handle is (pc, i, owned, opens): pc its step, i the
# member it is acquiring, owned the members whose -cwal-own it holds.
O = collections.namedtuple("O", "own ident gate alive h kills")


class Own:
    """acquireMember, per member in set order:
      gate:   take -cwal-mgate (blocking)
      try:    flock EX|NB on -cwal-own; free -> write, else cmp
      write:  pwrite the identity (a kill leaves it partial)
      trunc:  ftruncate to its length
      unlock: flock(SH) on an EX lock first unlocks (not atomic)
      sh:     ... then takes SH (blocking); release the gate
      cmp:    recorded identity != ours -> MemberOwned (refused)
      shnb:   flock SH|NB; failure -> refused; release the gate
    A refused open releases everything it holds. Then openCoordination:
    -alive EX|NB -> recover (alone) -> SH; else SH (blocking). close():
    unmap and leave -alive, then give up the members. A kill drops every
    flock at once; the identity files stay."""
    SETS = {"A": (0, 1), "B": (1, 2)}
    # Steps in which a handle has its members open: mapped, and (own-early)
    # still mapped after giving up the members.
    OPEN = ("mapped", "unmap")
    HANDLES = (("A1", "A"), ("A2", "A"), ("B1", "B"))

    def __init__(self, mut, opens=2, kills=2):
        self.mut, self.opens, self.kills = mut, opens, kills

    def init(self):
        n = 3
        return O((frozenset(),) * n, (None,) * n, (None,) * n, (("A", frozenset()), ("B", frozenset())),
                 tuple(("idle", 0, frozenset(), self.opens) for _ in self.HANDLES), self.kills)

    def alive_of(self, s, x):
        return dict(s.alive)[x]

    def set_alive(self, s, x, v):
        return s._replace(alive=tuple((k, v if k == x else w) for k, w in s.alive))

    def seth(self, s, k, v):
        return s._replace(h=setm(s.h, k, v))

    def release(self, s, k):
        """Handle k drops every flock it holds (refusal, kill)."""
        own = tuple(frozenset(e for e in o if e[0] != k) for o in s.own)
        gate = tuple(None if g == k else g for g in s.gate)
        s = s._replace(own=own, gate=gate)
        for x, w in s.alive:
            s = self.set_alive(s, x, frozenset(e for e in w if e[0] != k))
        return s

    def mapped(self, s):
        return [(k, self.HANDLES[k][1]) for k, hs in enumerate(s.h) if hs[0] in self.OPEN]

    def next(self, s):
        maps = self.mapped(s)
        for m in range(3):
            sets = {x for k, x in maps if m in self.SETS[x]}
            if len(sets) > 1:
                yield "violation", None, ("O1", f"member m{m} open in sets {sorted(sets)}")
                return
        for k, (name, x) in enumerate(self.HANDLES):
            pc, i, owned, opens = s.h[k]
            ms = self.SETS[x]
            if pc != "idle" and s.kills:
                yield f"kill {name}", self.seth(self.release(s, k), k, ("idle", 0, frozenset(), opens))._replace(kills=s.kills - 1), None
            yield from self.step(s, k, name, x, ms, pc, i, owned, opens)

    def step(self, s, k, name, x, ms, pc, i, owned, opens):
        m = ms[i] if i < len(ms) else None
        others = lambda o: [e for e in o if e[0] != k]
        go = lambda pc2, i2=i, owned2=owned, st=s: self.seth(st, k, (pc2, i2, owned2, opens))
        refuse = lambda why: (f"{name} refused at m{m}: {why}",
                              self.seth(self.release(s, k), k, ("idle", 0, frozenset(), opens)), None)
        def acquired(st):
            # Member m is owned; release its gate, go to the next member.
            st = st._replace(gate=setm(st.gate, m, None))
            return go("gate" if i + 1 < len(ms) else "alive", i + 1, owned | {m}, st)
        if pc == "idle":
            if opens:
                start = "alive" if "no-ownership" in self.mut else "gate"
                yield f"{name} opens", self.seth(s, k, (start, 0, frozenset(), opens - 1)), None
        elif pc == "gate":
            if "no-mgate" in self.mut:
                yield f"{name} m{m}: (no gate)", go("try"), None
            elif s.gate[m] is None:
                yield f"{name} m{m}: takes gate", go("try", st=s._replace(gate=setm(s.gate, m, k))), None
        elif pc == "try":
            if not others(s.own[m]):
                yield f"{name} m{m}: EX", go("write", st=s._replace(own=setm(s.own, m, s.own[m] | {(k, "EX")}))), None
            else:
                yield f"{name} m{m}: owned, compare", go("cmp"), None
        elif pc == "write":
            yield f"{name} m{m}: pwrite identity", go("trunc", st=s._replace(ident=setm(s.ident, m, ("partial", x)))), None
        elif pc == "trunc":
            yield f"{name} m{m}: ftruncate", go("unlock", st=s._replace(ident=setm(s.ident, m, x))), None
        elif pc == "unlock":
            yield f"{name} m{m}: EX released for SH", go("sh", st=s._replace(own=setm(s.own, m, frozenset(others(s.own[m]))))), None
        elif pc == "sh":
            if not any(e[1] == "EX" for e in others(s.own[m])):
                yield f"{name} m{m}: SH", acquired(s._replace(own=setm(s.own, m, s.own[m] | {(k, "SH")}))), None
        elif pc == "cmp":
            if s.ident[m] == x or "no-identity-check" in self.mut:
                yield f"{name} m{m}: identity matches", go("shnb"), None
            else:
                yield refuse("MemberOwned")
        elif pc == "shnb":
            if any(e[1] == "EX" for e in others(s.own[m])):
                yield refuse("SH|NB failed")
            else:
                yield f"{name} m{m}: SH|NB", acquired(s._replace(own=setm(s.own, m, s.own[m] | {(k, "SH")}))), None
        elif pc == "alive":
            w = self.alive_of(s, x)
            if not w:
                yield f"{name} -alive EX (alone)", go("recover", st=self.set_alive(s, x, frozenset({(k, "EX")}))), None
            elif not any(e[1] == "EX" for e in w):
                yield f"{name} -alive SH", go("mapped", st=self.set_alive(s, x, w | {(k, "SH")})), None
        elif pc == "recover":
            for j, hs in enumerate(s.h):
                if j != k and hs[0] in self.OPEN and set(self.SETS[self.HANDLES[j][1]]) & set(ms):
                    yield f"{name} recovers", None, ("O2", f"{name} truncates members of {x} while {self.HANDLES[j][0]} has "
                                                      f"m{sorted(set(self.SETS[self.HANDLES[j][1]]) & set(ms))[0]} open")
                    return
            w = frozenset(e for e in self.alive_of(s, x) if e[0] != k) | {(k, "SH")}
            yield f"{name} recovers, -alive SH", go("mapped", st=self.set_alive(s, x, w)), None
        elif pc == "mapped":
            if "own-early" in self.mut:
                own = tuple(frozenset(e for e in o if e[0] != k) for o in s.own)
                yield f"{name} closes: members first", go("unmap", owned2=frozenset(), st=s._replace(own=own)), None
            else:
                yield f"{name} closes: unmap, leave -alive", go("unmapped", st=self.set_alive(s, x, frozenset(e for e in self.alive_of(s, x) if e[0] != k))), None
        elif pc == "unmapped":
            own = tuple(frozenset(e for e in o if e[0] != k) for o in s.own)
            yield f"{name} closes: gives up members", self.seth(s._replace(own=own), k, ("idle", 0, frozenset(), opens)), None
        elif pc == "unmap":
            st = self.set_alive(s, x, frozenset(e for e in self.alive_of(s, x) if e[0] != k))
            yield f"{name} closes: unmap, leave -alive", self.seth(st, k, ("idle", 0, frozenset(), opens)), None


# ---------------------------------------------------------------------------
# Membership model (#295, live bind, unbind and split)
# ---------------------------------------------------------------------------

# A record is one commit on one file: (tid, num, mask, files, op). num and
# mask are the marker the commit writes (num 0: no marker change, except the
# ops "reset" and "clearbit"); files are the commit's files, for checking.
# Files are main (0) and the store files x (1) and y (2). A store's slot is
# its file number, so a mask bit names a file. Slot 3 belongs to a set the
# store file x was bound to before (a stale marker).
MS = collections.namedtuple("MS", "logs ck page ctr w1 w2 r b acked")
# page: (generation, present mask, window, pending member op)
# window: (owner, tid, num, mask, todo files, files, ops per file, member op)
# w1: (pc, op index, own, retained, base members, target members)
# w2: (pc, generation, attached, footprint, transactions left)
# r: (cut or None, generation, attached, reads left)


def bits(files):
    return sum(1 << f for f in files)


def files_of(mask):
    return frozenset(f for f in range(4) if mask >> f & 1)


class Membership:
    """Live membership changes on a multi-writer CWAL set, as #295 and its
    multi-writer amendment propose them, at the level of commits, windows,
    markers, main's checkpoint and member ownership.

    Actors: W1 runs a script of membership changes (bind, split, unbind);
    W2 runs optimistic transactions over the members it has attached; a
    reader R takes cuts; a foreign set claims store x whenever no handle of
    this set holds x; autocheckpoints copy main's WAL into its database
    file (never past R's snapshot). One commit window is open at a time
    (declared reservations serialise the membership commits against the
    writers of their members; disjoint windows are covered by the protocol
    model). A crash kills every handle of the set and ends the run; the
    opener then lists the stores main's database file names (the immutable
    read: rows and the pending key) and those main's WAL names
    (`addWalListed`), runs `Conn.recover`'s decision on the files it
    attached, applies the opener rule, and checks:

      I1  every commit is on all of its member files or on none, and an
          acknowledged commit is never rolled back;
      I2  a reader's cut shows a binding row exactly with its store's
          activation, and the reader has that store attached;
      I3  recovery is not refused, the opener can claim every file it
          lists, and the members are the set before or after the change
          in flight;
      I4  (as I3's claim check) a file the foreign set took is never
          listed by this set again;
      I5  no optimistic commit writes a file outside the present members.

    Variants (`variant`) of the unbind marker rule and the store's prepare
    step, for the maintainer's decision on the counterexample in #295:
      issue      the issue text: unbind clears the bit in main's marker
                 only; prepare keeps an existing marker (`insert or
                 ignore`); a failed bind releases ownership at once;
      issue+reset  the issue text, with prepare resetting the marker to
                 (0, 0) and a failed bind keeping ownership until main's
                 database file no longer lists the store;
      B          as issue+reset, and the removal commit rewrites the marker
                 of every member whose marker names the store;
      A          recovery ignores marker bits of non-members and unbind
                 leaves the markers; prepare gives the store a fresh marker
                 number;
      A-reset    as A, but prepare resets the marker to (0, 0).
    """
    SCENARIOS = {
        # name: (initial stores, script, store x was in another set)
        "grow": (frozenset(), (("bind", 1),), True),
        "bind": (frozenset({2}), (("bind", 1),), True),
        "split": (frozenset({2}), (("split", 1),), True),
        "unbind": (frozenset({1, 2}), (("unbind", 1),), False),
        "rebind": (frozenset({1, 2}), (("unbind", 1), ("bind", 1)), False),
        # The unbind leaves main alone; later main-only commits open no
        # window (#294) while R may still have both members pinned.
        "shrink": (frozenset({1}), (("unbind", 1),), False),
    }

    def __init__(self, mut, scenario, variant="B", txns=2, reads=2):
        self.mut, self.variant, self.txns, self.reads = mut, variant, txns, reads
        self.init_stores, self.script, self.stale = self.SCENARIOS[scenario]

    def m(self, name):
        return name in self.mut

    def init(self):
        main = ((0, 0, 0, frozenset({0}), ("init", self.init_stores)),)
        x = ((0, 50, bits({1, 3}), frozenset({1, 3}), ("stale",)),) if self.stale else ()
        members = frozenset({0}) | self.init_stores
        return MS((main, x, ()), (1, len(x), 0), (0, bits(members), None, None), 1,
                  ("next", 0, frozenset(self.init_stores & {1}), frozenset(), members, members),
                  ("idle", 0, members, frozenset(), self.txns),
                  (None, 0, members, self.reads), False, frozenset())

    # -- Derived state ---------------------------------------------------

    @staticmethod
    def main_state(log):
        """Main's binding rows and pending key after the records in log."""
        rows, key = frozenset(), None
        for _, _, _, _, op in log:
            if op[0] == "init":
                rows = op[1]
            elif op[0] == "key":
                key = op[1]
            elif op[0] == "unkey":
                key = None
            elif op[0] == "bind":
                rows, key = rows | {op[1]}, None
            elif op[0] in ("unbind", "clearbit"):
                rows = rows - {op[1]}
        return rows, key

    @staticmethod
    def marker(log):
        num, mask = 0, 0
        for _, n, msk, _, op in log:
            if n:
                num, mask = n, msk
            elif op[0] == "reset":
                num, mask = 0, 0
            elif op[0] == "clearbit":
                mask &= ~(1 << op[2])
        return num, mask

    @staticmethod
    def marker_index(log):
        """The last record that wrote the marker row (walLastCommit)."""
        for i in range(len(log) - 1, -1, -1):
            if log[i][1] or log[i][4][0] in ("reset", "clearbit"):
                return i
        return None

    def present(self, s):
        return files_of(s.page[1])

    def full_ckpt_ok(self, s):
        """A FULL checkpoint of main can finish: no reader on an older
        snapshot of main."""
        cut = s.r[0]
        return cut is None or cut[0] >= len(s.logs[0])

    def listed_in_db(self, s, f):
        rows, key = self.main_state(s.logs[0][:s.ck[0]])
        return f in rows or key == f

    def held(self, s, f):
        return f in s.w1[2] or any(g == f for g, _ in s.w1[3]) or f in s.w2[2] or f in s.r[2]

    def in_db(self, s, tid):
        return any(r[0] == tid for r in s.logs[0][:s.ck[0]])

    # -- Steps -------------------------------------------------------------

    def next(self, s):
        yield from self.opener(s)
        yield from self.w1_steps(s)
        yield from self.window_steps(s)
        yield from self.w2_steps(s)
        yield from self.reader_steps(s)
        if not s.b and not self.held(s, 1):
            yield "foreign set claims x", s._replace(b=True), None
        win = s.page[2]
        if win is None and s.page[3] is None:
            cut = s.r[0]
            limit = len(s.logs[0]) if cut is None else min(len(s.logs[0]), cut[0])
            if limit > s.ck[0]:
                yield "autocheckpoint main", s._replace(ck=setm(s.ck, 0, limit)), None

    def open_window(self, s, owner, files, ops, member_op, cross):
        tid = s.ctr
        if not cross and member_op is None and set(files) == {0} and self.present(s) == {0}:
            # #294: a commit over the only member opens no window. It is
            # one WAL commit of main, so it lands and is acknowledged in
            # one step.
            rec = (tid, 0, 0, frozenset(files), ops[0])
            return s._replace(ctr=s.ctr + 1, logs=setm(s.logs, 0, s.logs[0] + (rec,)), acked=s.acked | {tid})
        num = tid if cross else 0
        mask = bits(files) if cross else 0
        win = (owner, tid, num, mask, tuple(sorted(files)), frozenset(files), tuple(sorted(ops.items())), member_op)
        return s._replace(ctr=s.ctr + 1, page=(s.page[0], s.page[1], win, s.page[3]))

    def apply_member_op(self, page, op):
        gen, present, win, pend = page
        kind, f = op
        present = present | (1 << f) if kind == "activate" else present & ~(1 << f)
        return (gen + 1, present, win, pend)

    def window_steps(self, s):
        win = s.page[2]
        if win is None:
            if s.page[3] is not None:
                yield "page update: membership op after the window", s._replace(page=self.apply_member_op((s.page[0], s.page[1], None, None), s.page[3])), None
            return
        owner, tid, num, mask, todo, files, ops, member_op = win
        if todo:
            f = todo[0]
            rec = (tid, num, mask, files, dict(ops)[f])
            logs = setm(s.logs, f, s.logs[f] + (rec,))
            yield f"{owner} writes t{tid} on f{f}", s._replace(logs=logs, page=(s.page[0], s.page[1], win[:4] + (todo[1:],) + win[5:], s.page[3])), None
            return
        page = (s.page[0], s.page[1], None, s.page[3])
        if member_op is not None:
            if self.m("generation-outside-window"):
                page = (page[0], page[1], None, member_op)
            else:
                page = self.apply_member_op(page, member_op)
        yield f"{owner} closes window t{tid}", s._replace(page=page, acked=s.acked | {tid}), None

    def w1_steps(self, s):
        pc, i, own, retained, base, target = s.w1
        busy = s.page[2] is not None or s.page[3] is not None
        go = lambda st, pc2, own2=own, ret2=retained, base2=base, target2=target, i2=i: st._replace(w1=(pc2, i2, own2, ret2, base2, target2))
        # A store kept after unbind (or a failed bind) is released once a
        # checkpoint has copied the commit that removed it into main's
        # database file, which an immutable read then sees.
        for f, tid in retained:
            if self.in_db(s, tid):
                yield f"W1 releases retained f{f}", go(s, pc, ret2=retained - {(f, tid)}), None
        if pc == "next":
            if i >= len(self.script):
                return
            kind, f = self.script[i]
            if kind in ("bind", "split"):
                yield f"W1 {kind} f{f}: begin", go(s, "prepare", target2=base | {f}), None
            else:
                yield f"W1 unbind f{f}: begin", go(s, "remove", target2=base - {f}), None
            return
        kind, f = self.script[i]
        # Keeps the ownership the step before left in st.
        done = lambda st, ok: st._replace(w1=("next", i + 1, st.w1[2], st.w1[3], target if ok else base, target if ok else base))
        if pc == "prepare":
            if any(g == f for g, _ in retained):
                return  # this set still owns it: wait for the release
            if s.b:
                yield f"W1 {kind} f{f}: MemberOwned", done(s, False), None
                return
            log = s.logs[f]
            if self.m("no-prepare-truncate"):
                yield f"W1 claims f{f}, prepares nothing", go(s, "key", own2=own | {f}), None
                return
            if self.variant in ("issue+reset", "B", "A-reset"):
                log = log + ((0, 0, 0, frozenset({f}), ("reset",)),)
                ctr = s.ctr
            elif self.variant == "A":
                log = log + ((s.ctr, s.ctr, 1 << f, frozenset({f}), ("mark",)),)
                ctr = s.ctr + 1
            else:
                ctr = s.ctr
            st = s._replace(logs=setm(s.logs, f, log), ck=setm(s.ck, f, len(log)), ctr=ctr)
            yield f"W1 claims f{f}, prepares it, TRUNCATE checkpoint", go(st, "key", own2=own | {f}), None
        elif pc == "key":
            # Step 6: the key is a main-only commit, with no checkpoint after
            # it. Other handles attach f from it before the activation (the
            # Zig suite covers that live use; this model has no partial
            # death), and an opener lists f from it through main's WAL.
            if not busy:
                st = self.open_window(s, "W1", {0}, {0: ("key", f)}, None, False)
                yield f"W1 commits pending key f{f}", go(st, "activate"), None
        elif pc == "undone":
            if not busy:
                yield f"W1 {kind} f{f}: failed, undone", done(s, False), None
        elif pc == "activate":
            if busy:
                return
            ops = {0: ("bind", f), f: ("act", kind)}
            st = self.open_window(s, "W1", {0, f}, ops, ("activate", f), True)
            yield f"W1 opens activation window f{f}", go(st, "activated"), None
            # The activation fails before its commit (its checks refuse the
            # store): the undo deletes the key in a main-only commit and keeps
            # f's ownership until main's database file holds that commit.
            tid = s.ctr
            st = self.open_window(s, "W1", {0}, {0: ("unkey",)}, None, False)
            if self.variant == "issue" or self.m("undo-release-early"):
                yield "W1 activation fails: undo, release", go(st, "undone", own2=own - {f}), None
            else:
                yield "W1 activation fails: undo, keep ownership", go(st, "undone", own2=own - {f}, ret2=retained | {(f, tid)}), None
        elif pc == "activated":
            if not busy:
                st = s._replace(ck=setm(s.ck, 0, len(s.logs[0]))) if self.full_ckpt_ok(s) else s
                yield f"W1 {kind} f{f}: done (best-effort checkpoint)", done(st, True), None
        elif pc == "remove":
            if busy:
                return
            if self.variant == "B":
                naming = {g for g in self.present(s) - {0, f} if self.marker(s.logs[g])[1] >> f & 1}
                files = {0} | naming
                ops = {g: ("mark",) for g in naming}
                ops[0] = ("unbind", f)
                tid = s.ctr
                win = ("W1", tid, tid, bits(files), tuple(sorted(files)), frozenset(files), tuple(sorted(ops.items())), ("remove", f))
                st = s._replace(ctr=s.ctr + 1, page=(s.page[0], s.page[1], win, s.page[3]))
            elif self.variant.startswith("issue"):
                st = self.open_window(s, "W1", {0}, {0: ("clearbit", f, f)}, ("remove", f), False)
            else:
                st = self.open_window(s, "W1", {0}, {0: ("unbind", f)}, ("remove", f), False)
            yield f"W1 opens removal window f{f}", go(st, "removed", i2=i), None
        elif pc == "removed":
            if busy:
                return
            tid = s.logs[0][-1][0]  # the removal commit, main's newest
            if self.full_ckpt_ok(s) or self.m("own-release-early"):
                st = s._replace(ck=setm(s.ck, 0, len(s.logs[0]))) if self.full_ckpt_ok(s) else s
                yield f"W1 checkpoints main, detaches and releases f{f}", done(go(st, pc, own2=own - {f}), True), None
            else:
                yield f"W1 checkpoint blocked: detaches f{f}, keeps ownership", done(go(s, pc, own2=own - {f}, ret2=retained | {(f, tid)}), True), None

    def w2_steps(self, s):
        pc, gen, att, fp, left = s.w2
        page_gen, present = s.page[0], self.present(s)
        if pc == "idle":
            if not left:
                return
            # The begin refreshes the member set (#315).
            if gen != page_gen and s.page[2] is None:
                att = present
                gen = page_gen
            stores = att - {0}
            choices = {att} | {frozenset({g}) for g in stores}
            if len(stores) >= 2:
                choices.add(stores)
            for c in sorted(choices, key=sorted):
                yield f"W2 begins on {sorted(c)}", s._replace(w2=("open", gen, att, c, left)), None
        elif pc == "open":
            if s.page[2] is not None or s.page[3] is not None:
                return
            if page_gen != gen and not self.m("occ-no-generation-check"):
                yield "W2 commit: Conflict (generation)", s._replace(w2=("idle", gen, att, frozenset(), left - 1)), None
                return
            if not fp <= present:
                yield "W2 commits", None, ("I5", f"W2 commits on {sorted(fp - present)} outside the members {sorted(present)}")
                return
            st = self.open_window(s, "W2", fp, {g: ("data",) for g in fp}, None, len(fp) >= 2)
            yield f"W2 commits on {sorted(fp)}", st._replace(w2=("idle", gen, att, frozenset(), left - 1)), None

    def reader_steps(self, s):
        cut, gen, att, left = s.r
        if cut is not None:
            yield "R ends its read", s._replace(r=(None, gen, att, left)), None
            return
        if not left:
            return
        win = s.page[2]
        if gen != s.page[0]:
            att, gen = self.present(s), s.page[0]
        # The cut: a window's frames are not in it (its saved headers).
        cut = tuple(len([r for r in log if win is None or r[0] != win[1]]) for log in s.logs)
        rows, _ = self.main_state(s.logs[0][:cut[0]])
        for g in (1, 2):
            binds = {tid for tid, _, _, _, op in s.logs[0][:cut[0]] if op[0] == "bind" and op[1] == g}
            acts = {tid for tid, _, _, _, op in s.logs[g][:cut[g]] if op[0] == "act"}
            if g in rows and g not in att:
                yield "R begins", None, ("I2", f"R sees the row of f{g} but has not attached it")
                return
            if binds - acts:
                yield "R begins", None, ("I2", f"R sees the row of f{g} without its activation")
                return
            if acts - binds:
                yield "R begins", None, ("I2", f"R sees f{g}'s activation without its row")
                return
        yield "R begins a read", s._replace(r=(cut, gen, att, left - 1)), None

    # -- Crash and the opener ----------------------------------------------

    def opener(self, s):
        why = self.reopen(s)
        yield "crash, reopen", None, ("I1/I3", why) if why else None

    def reopen(self, s):
        main = s.logs[0]
        rows, key = self.main_state(main[:s.ck[0]])
        listed = set(rows) | ({key} if key is not None else set())
        if s.b and 1 in listed:
            return "opener lists x, which another set owns (MemberOwned)"
        # addWalListed: the stores main lists through its WAL as well. One
        # another set owns is skipped; recovery refuses if a marker names
        # it, and the open fails if main still lists it after recovery.
        skipped = set()
        if not self.m("no-wal-listing"):
            wrows, wkey = self.main_state(main)
            for f in set(wrows) | ({wkey} if wkey is not None else set()):
                if f == 1 and s.b and f not in listed:
                    skipped.add(f)
                else:
                    listed.add(f)
        P = {0} | listed
        logs = list(s.logs)
        markers = {f: self.marker(logs[f]) for f in P}
        pbits = bits(P)
        done = set()
        truncate = {}
        while True:
            n = max((markers[f][0] for f in P if f not in done), default=0)
            if n == 0:
                break
            holders, mask = set(), None
            for f in P:
                if markers[f][0] != n:
                    continue
                mk = markers[f][1] & pbits if self.variant.startswith("A") else markers[f][1]
                if mask is not None and mk != mask:
                    return f"recovery refused at marker {n}: markers disagree"
                mask, holders = mk, holders | {f}
            done |= holders
            if mask & bits(holders) != bits(holders) or mask & ~pbits:
                return f"recovery refused at marker {n}: marker outside its member set"
            if any(mask >> f & 1 and markers[f][0] < n for f in P):
                for f in holders:
                    i = self.marker_index(logs[f])
                    if i is None or i < s.ck[f]:
                        return f"recovery refused at marker {n}: torn commit already checkpointed"
                    truncate[f] = i
        for f, i in truncate.items():
            logs[f] = logs[f][:i]
        rows, key = self.main_state(logs[0])
        if skipped & (set(rows) | ({key} if key is not None else set())):
            return "main still lists x, which another set owns (MemberOwned)"
        members = frozenset({0} | rows)
        if not members <= P:
            return f"members {sorted(members)} include a store the opener did not attach"
        if members not in (s.w1[4], s.w1[5]):
            return f"members {sorted(members)} are neither {sorted(s.w1[4])} nor {sorted(s.w1[5])}"
        tids = {f: {r[0] for r in logs[f]} for f in members}
        for f in members:
            for tid, num, _, files, op in logs[f]:
                if op[0] in ("init", "stale"):
                    continue
                for g in files & members:
                    if tid not in tids[g]:
                        return f"t{tid} is on f{f} but not on f{g}"
        for f in members:
            before = {r[0] for r in s.logs[f]}
            lost = (before & s.acked) - tids[f]
            if lost:
                return f"acknowledged t{min(lost)} rolled back on f{f}"
        return None


# ---------------------------------------------------------------------------
# Search
# ---------------------------------------------------------------------------


# ---------------------------------------------------------------------------
# Read-mark update model (#294: a declared transaction skips the update)
# ---------------------------------------------------------------------------

NU = 0xFFFFFFFF  # READMARK_NOT_USED
# Per reader: pc, its mxFrame, the scan's (mxI, mxReadMark), loop index,
# retries, the slot it holds (None: none) and the runs it has left.
RD = collections.namedtuple("RD", "pc mx mxi rm i cnt k runs")
MK = collections.namedtuple("MK", "marks bf ex sh d o p")


class Marks:
    """One member whose WAL holds frames 1..H; no writer appends during the
    begin (a declared transaction holds R[m], which excludes CWAL writers and
    checkpoints, and the write-lock pin excludes foreign writers).

    d: the declared transaction's walTryBeginRead (sqlite3.c 70648-70788):
       slot 0 when the WAL is fully backfilled, else scan marks 1..4 for the
       largest at or below its mxFrame, ask each slot EXCLUSIVE to raise one
       to mxFrame when that largest is lower (or none was found), lock the
       chosen slot SHARED and recheck its mark; WAL_RETRY starts over. The
       change: an EXCLUSIVE request on slots 1..4 is answered BUSY when some
       mark is usable (not NOT_USED and at or below the live mxFrame).
    o: another reader, SQLite unchanged (another handle, or a foreign one).
    p: a foreign PASSIVE checkpoint (walCheckpoint): mxSafeFrame = H, for
       each slot whose mark is lower try EXCLUSIVE and raise slot 1 to it or
       retire slots 2..4, else lower mxSafeFrame to the mark; then copy up
       to it under EXCLUSIVE slot 0.

    Checks: every begin ends within CAP retries (SQLite gives up with
    SQLITE_PROTOCOL after about 100); a begin ends holding a slot whose mark
    is at or below its mxFrame, or slot 0 on a fully backfilled WAL; no
    checkpoint copies past a mark a reader holds.

    Mutations: mark-skip-unchecked answers BUSY without a usable mark;
    mark-skip-snapshot applies the skip to a read at an older snapshot
    (mxFrame H-1, as an optimistic transaction's opened snapshot), checking
    usability against the live mxFrame.
    """
    H, CAP = 2, 6
    LAYOUTS = {
        # marks 1..4, nBackfill
        "recovered-empty": ((NU, NU, NU, NU), 0),  # recovery at mxFrame 0, then commits
        "restarted": ((0, NU, NU, NU), 0),         # walRestartHdr
        "behind": ((1, NU, NU, NU), 1),
        "two-marks": ((1, 2, NU, NU), 0),
        "backfilled": ((2, NU, NU, NU), 2),        # slot-0 path
    }

    def __init__(self, mut, layout):
        self.mut = mut
        self.layout = layout

    def init(self):
        marks, bf = self.LAYOUTS[self.layout]
        dmx = self.H - 1 if "mark-skip-snapshot" in self.mut else self.H
        return MK((None,) + marks, bf, (None,) * 5, (frozenset(),) * 5,
                  RD("zero", dmx, 0, 0, 1, 0, None, 1), RD("zero", self.H, 0, 0, 1, 0, None, 2),
                  RD("start", self.H, 0, 0, 1, 0, None, 2))

    def skip(self, s):
        if "mark-skip-unchecked" in self.mut:
            return True
        return any(m != NU and m <= self.H for m in s.marks[1:])

    @staticmethod
    def set(t, i, v):
        return t[:i] + (v,) + t[i + 1:]

    def reader(self, s, who):
        r = getattr(s, who)
        free = lambda i: s.ex[i] is None
        unused = lambda i: s.ex[i] is None and not s.sh[i]
        upd = lambda st, **kw: st._replace(**{who: r._replace(**kw)})

        def retry(st):
            if r.cnt + 1 > self.CAP:
                return st, ("protocol", f"{who}: begin retried {self.CAP} times")
            return upd(st, pc="zero", mxi=0, rm=0, i=1, cnt=r.cnt + 1), None

        if r.pc == "zero":
            if s.bf == r.mx:
                if free(0):
                    yield f"{who} locks slot 0 shared", upd(s._replace(sh=self.set(s.sh, 0, s.sh[0] | {who})), pc="done", k=0), None
                    return
                yield f"{who}: slot 0 busy", upd(s, pc="scan", i=1), None
            else:
                yield f"{who} scans", upd(s, pc="scan", i=1), None
        elif r.pc == "scan":
            m = s.marks[r.i]
            mxi, rm = (r.i, m) if r.rm <= m <= r.mx else (r.mxi, r.rm)
            nxt = "decide" if r.i == 4 else "scan"
            yield f"{who} loads mark {r.i} = {m}", upd(s, pc=nxt, mxi=mxi, rm=rm, i=r.i + 1), None
        elif r.pc == "decide":
            yield f"{who}: best mark {r.rm} at {r.mxi}", upd(s, pc="ex" if r.rm < r.mx or r.mxi == 0 else "sh", i=1), None
        elif r.pc == "ex":
            nxt = "after" if r.i == 4 else "ex"
            if who == "d" and self.skip(s):
                yield f"d: EX slot {r.i} answered BUSY (skip)", upd(s, pc=nxt, i=r.i + 1), None
            elif unused(r.i):
                st = s._replace(marks=self.set(s.marks, r.i, r.mx))
                yield f"{who} raises mark {r.i} to {r.mx}", upd(st, pc="sh", mxi=r.i, rm=r.mx), None
            else:
                yield f"{who}: EX slot {r.i} busy", upd(s, pc=nxt, i=r.i + 1), None
        elif r.pc == "after":
            if r.mxi == 0:
                st, bad = retry(s)
                yield f"{who}: no mark, WAL_RETRY", st, bad
            else:
                yield f"{who}: use mark {r.mxi}", upd(s, pc="sh"), None
        elif r.pc == "sh":
            if free(r.mxi):
                yield f"{who} locks slot {r.mxi} shared", upd(s._replace(sh=self.set(s.sh, r.mxi, s.sh[r.mxi] | {who})), pc="recheck"), None
            else:
                st, bad = retry(s)
                yield f"{who}: slot {r.mxi} busy, WAL_RETRY", st, bad
        elif r.pc == "recheck":
            if s.marks[r.mxi] != r.rm:
                st, bad = retry(s._replace(sh=self.set(s.sh, r.mxi, s.sh[r.mxi] - {who})))
                yield f"{who}: mark {r.mxi} moved, WAL_RETRY", st, bad
            else:
                yield f"{who} reads at slot {r.mxi}", upd(s, pc="done", k=r.mxi), None
        elif r.pc == "done":
            if r.k == 0 and s.bf != r.mx:
                yield "violation", s, ("slot0", f"{who} ignores the WAL at nBackfill {s.bf} < {r.mx}")
            if r.k and s.marks[r.k] > r.mx:
                yield "violation", s, ("mark", f"{who} holds mark {s.marks[r.k]} past its mxFrame {r.mx}")
            st = s._replace(sh=self.set(s.sh, r.k, s.sh[r.k] - {who}))
            if r.runs > 1:
                yield f"{who} ends its read", upd(st, pc="zero", mxi=0, rm=0, i=1, k=None, runs=r.runs - 1), None
            else:
                yield f"{who} ends its read", upd(st, pc="end", k=None), None

    def ckpt(self, s):
        p = s.p
        upd = lambda st, **kw: st._replace(p=p._replace(**kw))
        if p.pc == "start":
            yield "ckpt starts", upd(s, pc="loop", rm=self.H, i=1), None
        elif p.pc == "loop":
            y, nxt = s.marks[p.i], ("copy" if p.i == 4 else "loop")
            if p.rm > y:
                if s.ex[p.i] is None and not s.sh[p.i]:
                    v = p.rm if p.i == 1 else NU
                    yield f"ckpt sets mark {p.i} to {v}", upd(s._replace(marks=self.set(s.marks, p.i, v)), pc=nxt, i=p.i + 1), None
                else:
                    yield f"ckpt: slot {p.i} busy, limit {y}", upd(s, pc=nxt, rm=y, i=p.i + 1), None
            else:
                yield f"ckpt passes slot {p.i}", upd(s, pc=nxt, i=p.i + 1), None
        elif p.pc == "copy":
            if s.bf < p.rm and s.ex[0] is None and not s.sh[0]:
                held = [s.marks[k] for k in range(1, 5) if s.sh[k]]
                if any(p.rm > m for m in held):
                    yield "violation", s, ("copy", f"ckpt copies to {p.rm} past a held mark {min(held)}")
                yield f"ckpt copies to {p.rm}", upd(s._replace(bf=p.rm), pc="next"), None
            else:
                yield "ckpt copies nothing", upd(s, pc="next"), None
        elif p.pc == "next":
            yield "ckpt ends", upd(s, pc="start" if p.runs > 1 else "end", runs=p.runs - 1), None

    def next(self, s):
        for who in ("d", "o"):
            if getattr(s, who).pc != "end":
                yield from self.reader(s, who)
        if s.p.pc != "end":
            yield from self.ckpt(s)


def search(model, trace=False, limit=5_000_000):
    start = model.init()
    parent = {start: None}
    queue = collections.deque([start])
    refused = 0
    while queue:
        s = queue.popleft()
        for action, t, bad in model.next(s):
            if bad and bad[0] == "refused":
                refused += 1
                bad = None if isinstance(model, Protocol) and (model.foreign or model.mut) else bad
            if bad:
                path = [action]
                x = s
                while parent[x] is not None:
                    x, a = parent[x]
                    path.append(a)
                return {"states": len(parent), "violation": f"{bad[0]}: {bad[1]}", "trace": path[::-1], "refused": refused}
            if t is not None and t not in parent:
                parent[t] = (s, action)
                if len(parent) > limit:
                    return {"states": len(parent), "violation": "state limit reached", "trace": [], "refused": refused}
                queue.append(t)
    return {"states": len(parent), "violation": None, "trace": [], "refused": refused}


PROTOCOL_MUTATIONS = ["no-gate", "no-solo-window", "no-seq-check", "no-snapshot-open", "no-markers",
                      "no-marker-rollback", "no-cross-flag", "no-discard-unpublished", "no-txn-epoch",
                      "no-ckpt-gate", "no-backfill-check", "no-root-check"]
CKPT_MUTATIONS = ["no-ckpt-validate", "no-ckpt-skip", "ckpt-inc-late", "ckpt-dec-early"]
OWN_MUTATIONS = ["no-ownership", "no-mgate", "no-identity-check", "own-early"]
MARKS_MUTATIONS = ["mark-skip-unchecked", "mark-skip-snapshot"]
MEMBERSHIP_MUTATIONS = ["no-wal-listing", "generation-outside-window", "own-release-early",
                        "undo-release-early", "no-prepare-truncate", "occ-no-generation-check"]
# Variants that must hold, and those that must show the #295 counterexample.
MEMBERSHIP_SOUND = ["B", "A"]
MEMBERSHIP_COUNTEREXAMPLES = ["issue", "issue+reset", "A-reset"]


def run(name, model, trace):
    t = time.time()
    r = search(model)
    status = "VIOLATION " + r["violation"] if r["violation"] else "ok"
    extra = f" refused={r['refused']}" if r["refused"] else ""
    print(f"{name:42} states={r['states']:>9} {time.time() - t:6.1f}s  {status}{extra}", flush=True)
    if trace and r["trace"]:
        for i, a in enumerate(r["trace"], 1):
            print(f"    {i:3} {a}")
    return r


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", choices=["protocol", "ckpt", "own", "membership", "marks", "all"], default="all")
    ap.add_argument("--variant", default="B", help="membership: the unbind and prepare rules (see Membership)")
    ap.add_argument("--scenario", default="", help="membership: one scenario; default: every one")
    ap.add_argument("--mutation", default="", help="comma list; default: none, then each in turn")
    ap.add_argument("--txns", type=int, default=3)
    ap.add_argument("--trace", action="store_true")
    a = ap.parse_args()
    bad = 0
    if a.model in ("protocol", "all"):
        if a.mutation:
            run(f"protocol {a.mutation}", Protocol(set(a.mutation.split(",")), txns=a.txns), a.trace)
        else:
            bad += run("protocol", Protocol(set(), txns=a.txns), a.trace)["violation"] is not None
            bad += run("protocol, foreign checkpoints, no power loss", Protocol(set(), txns=a.txns, foreign=True, power=False), a.trace)["violation"] is not None
            bad += run("protocol, foreign checkpoints and power loss", Protocol(set(), txns=a.txns, foreign=True), a.trace)["violation"] is not None
            for mu in PROTOCOL_MUTATIONS:
                kw = {"foreign": True, "power": False} if mu == "no-backfill-check" else {"foreign": True} if mu == "no-root-check" else {}
                # The root-page check refuses a reader's checkpoint of a torn
                # commit, which hides a missing gate; test the gate without it.
                muts = {mu, "no-root-check"} if mu == "no-ckpt-gate" else {mu}
                label = f"protocol {mu}" + (" (foreign)" if kw else "") + (" (with no-root-check)" if len(muts) > 1 else "")
                r = run(label, Protocol(muts, txns=a.txns, **kw), a.trace)
                bad += r["violation"] is None
    if a.model in ("ckpt", "all"):
        if a.mutation and a.model == "ckpt":
            run(f"ckpt {a.mutation}", Ckpt(set(a.mutation.split(","))), a.trace)
        elif not a.mutation:
            bad += run("ckpt", Ckpt(set()), a.trace)["violation"] is not None
            for mu in CKPT_MUTATIONS:
                r = run(f"ckpt {mu}", Ckpt({mu}), a.trace)
                bad += (r["violation"] is None) != (mu == "no-ckpt-skip")
    if a.model in ("own", "all"):
        if a.mutation and a.model == "own":
            run(f"own {a.mutation}", Own(set(a.mutation.split(","))), a.trace)
        elif not a.mutation:
            bad += run("own", Own(set()), a.trace)["violation"] is not None
            for mu in OWN_MUTATIONS:
                bad += run(f"own {mu}", Own({mu}), a.trace)["violation"] is None
    if a.model in ("marks", "all"):
        if a.mutation and a.model == "marks":
            for layout in Marks.LAYOUTS:
                run(f"marks {layout} {a.mutation}", Marks(set(a.mutation.split(",")), layout), a.trace)
        elif not a.mutation:
            for layout in Marks.LAYOUTS:
                bad += run(f"marks {layout}", Marks(set(), layout), a.trace)["violation"] is not None
            for mu in MARKS_MUTATIONS:
                found = [run(f"marks {layout} {mu}", Marks({mu}, layout), a.trace)["violation"] for layout in Marks.LAYOUTS]
                bad += not any(found)
    if a.model in ("membership", "all"):
        scenarios = [a.scenario] if a.scenario else list(Membership.SCENARIOS)
        if a.mutation or a.model == "membership" and (a.scenario or a.variant != "B"):
            muts = set(a.mutation.split(",")) - {""}
            for sc in scenarios:
                run(f"membership {a.variant} {sc} {a.mutation}".rstrip(), Membership(muts, sc, a.variant), a.trace)
        else:
            for variant in MEMBERSHIP_SOUND:
                for sc in scenarios:
                    bad += run(f"membership {variant} {sc}", Membership(set(), sc, variant), a.trace)["violation"] is not None
            # The issue's rules as written: each must show its counterexample.
            for variant in MEMBERSHIP_COUNTEREXAMPLES:
                found = [run(f"membership {variant} {sc}", Membership(set(), sc, variant), a.trace)["violation"] for sc in scenarios]
                bad += not any(found)
            for mu in MEMBERSHIP_MUTATIONS:
                found = [run(f"membership B {sc} {mu}", Membership({mu}, sc, "B"), a.trace)["violation"] for sc in scenarios]
                bad += not any(found)
    sys.exit(1 if bad else 0)


main()
