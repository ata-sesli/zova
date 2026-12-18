#!/usr/bin/env python3
"""M1: explicit-state model of the replication source (#367, Gate A A6).

Breadth-first search over every interleaving of one writer, a producer that
dies and restarts, checkpoints, the last close, a crash of every handle and
the next open, on N members. Optionally one ungated process (H10) that
deletes member 0's WAL once, without the gate.

The rules are those of src/cwal/repl_source.zig (`reconcile`, `copy`,
`sealIfCopied`, `giveUp`, `postCommit`, `checkOpen`) and their call sites in
src/cwal/cwal.zig (the (4, 4) lock gate, `replCloseRule`, `replWalHook`,
`beforeRestart`) and src/cwal/repl_history.zig (`cut`):

  WAL file      per member: header salts (0: empty or absent file) and its
                frames (commit ids). A restart keeps the old header and
                frames until the next frame rewrites the header; a truncate
                or delete empties the file.
  wal-index     header (salts, mxFrame) per member while a handle has the
                set open. A restart names new salts with mxFrame 0. The next
                open after every handle is gone rebuilds it from the file:
                (file salts, frames), or zero salts for an empty file.
  first frame   into an empty file: fresh salts; after a restart: the
                restart's salts. Salts are abstract ids; 0 is all-zero.
  state         per member, durable: Zova generation counter (F15), salts,
                copied frame, the checksum stand-in (commit id at that
                frame), seal (kind, salts, frame); the invalidation record.
  seen          per member, volatile (the shared page): the highest frame a
                handle saw in the state's generation, as (salts tag, frame).
                Zero after a page reset (every handle gone).
  archive       per member, the copied records (generation, frame, commit).

Checks:
  S1  no silent loss: a frame leaves the live WAL through a gated path
      (restart, truncate, last close) only if it was copied, or after the
      invalidation record.
  S2  every cut contains each multi-member commit on all of its members or
      on none.
  S3  each member's archive is a prefix of its committed frames, in order.
  G   generation identity (F15): archive positions (generation, frame)
      strictly increase; none is used twice.
  FI  no false invalidation: an invalidation happens only at the copy-lag
      limit or after the H10 process ran.

  ./m1_source.py                 # A6: every case, mutations included
  ./m1_source.py --case none     # one case; --trace prints the trace
  ./m1_source.py --s2            # Gate S S2 bounds (3 members, 4 commits)
  ./m1_source.py --s2 --max-states N --progress
                                 # compact explorer: N states, levels on disk
  ./m1_source.py --parity        # A6: both explorers agree on every case
"""
import argparse
import hashlib
import marshal
import os
import sys
import tempfile
import time
from collections import deque

# Mutations: each removes one rule of the shipped protocol. Every one must
# be caught (a violation) in the case that lists it.
MUTATIONS = {
    "gate-no-copy-check": "the gate allows a restart with uncopied frames",
    "no-close-rule": "the last close deletes the WALs without the copy check",
    "skip-invalidation-record": "the invalidate policy releases the gate without recording the invalidation",
    "gate-error-allows": "a copy error inside the gate allows the restart (report 3.3)",
    "stale-seal": "a seal counts although a frame past it was seen",
    "seal-survives-append": "frames appended past a seal do not clear it",
    "no-resume": "a WAL that reverts to the sealed generation is adopted as a new one",
    "no-seen-in-empty": "an empty generation ignores the seen watermark",
    "no-post-commit": "no post-commit observation",
    "no-gen-advance": "adopting a generation does not advance the generation counter",
    "no-window": "a cut ignores open multi-member windows",
    "overwrite-empty-seal": "an empty generation's seal overwrites the previous generation's seal (#442)",
}


class Disc(Exception):
    """A discontinuity: recorded durably, then reported."""


class Io(Exception):
    """A copy error (short read, injected fault)."""


class Viol(Exception):
    pass


# Invalidation reasons.
NONE, DISC, LAG = 0, 1, 2


class St:
    __slots__ = ("mem", "slot", "seen", "inval", "ns", "commits", "window", "pending",
                 "open", "prod", "hist", "comm", "ung", "io", "failnext")

    def key(self):
        return (tuple(tuple(m) for m in self.mem), tuple(tuple(s) for s in self.slot),
                tuple(tuple(x) for x in self.seen), self.inval, self.ns, self.commits,
                self.window, self.pending, self.open, self.prod, tuple(self.hist),
                tuple(self.comm), self.ung, self.io, self.failnext)

    @staticmethod
    def thaw(k):
        s = St()
        (mem, slot, seen, s.inval, s.ns, s.commits, s.window, s.pending, s.open, s.prod,
         hist, comm, s.ung, s.io, s.failnext) = k
        s.mem = [list(m) for m in mem]
        s.slot = [list(x) for x in slot]
        s.seen = [list(x) for x in seen]
        s.hist = list(hist)
        s.comm = list(comm)
        return s


class Model:
    def __init__(self, mutation=None, members=2, commits=4, salts=6, limit=3,
                 h10=False, h10_closed=True, io_faults=0, crash=True, crash_in_window=True, crash_before_observe=True,
                 reader_blocks=False):
        self.mut = mutation
        self.n = members
        self.max_commits = commits
        self.max_salts = salts
        self.limit = limit
        self.h10 = h10
        self.h10_closed = h10_closed
        self.io_faults = io_faults
        self.crash = crash
        # A reader on a WAL read mark makes walRestartLog append instead
        # of restarting (its (4, 4) lock is busy, so the gate never runs).
        self.reader_blocks = reader_blocks
        self.crash_in_window = crash and crash_in_window
        self.crash_before_observe = crash and crash_before_observe

    # -- initial state: streams started at an empty WAL (enable, #359) ----
    def init(self):
        s = St()
        s.mem = [[0, (), 0, 0, 0] for _ in range(self.n)]
        # (generation, salts, frame, ck, seal kind, seal salts, seal frame)
        s.slot = [[1, 0, 0, 0, 0, 0, 0] for _ in range(self.n)]
        s.seen = [[0, 0] for _ in range(self.n)]
        s.inval, s.ns, s.commits = NONE, 1, 0
        s.window, s.pending = None, ()
        s.open, s.prod = True, True
        s.hist = [() for _ in range(self.n)]
        s.comm = [() for _ in range(self.n)]
        s.ung, s.io, s.failnext = False, self.io_faults, False
        return s

    # -- shared page ----------------------------------------------------
    def seen_frame(self, s, m):
        tag, f = s.seen[m]
        frame = s.slot[m][2]
        return frame if tag != s.slot[m][1] else max(f, frame)

    def raise_seen(self, s, m, salts, mx):
        tag, f = s.seen[m]
        if tag != salts:
            return False
        if f < mx:
            s.seen[m] = [tag, mx]
        return True

    def reset_seen(self, s, m, at):
        s.seen[m] = [s.slot[m][1], at]

    # -- repl_source.zig ------------------------------------------------
    def disc(self, s, m):
        if s.inval == NONE:
            s.inval = DISC
        raise Disc()

    def chain_intact(self, s, m):
        gen, salts, frame, ck = s.slot[m][:4]
        if frame == 0 or ck == 0:
            return True
        fs, fr = s.mem[m][0], s.mem[m][1]
        return fs == salts and len(fr) >= frame and fr[frame - 1] == ck

    def reconcile(self, s, m, live, wal):
        if s.inval:
            return
        gen, salts, frame, ck, sk, ss, sf = s.slot[m]
        ls, lmx = live
        if ls == salts:
            if s.seen[m][0] != salts:
                self.reset_seen(s, m, frame)
            self.raise_seen(s, m, ls, lmx)
            if lmx < frame:
                if not wal or not self.chain_intact(s, m):
                    self.disc(s, m)
            if sk and ss == salts and lmx > sf and self.mut != "seal-survives-append":
                s.slot[m] = [gen, salts, frame, ck, 0, 0, 0]
            return
        seen = self.seen_frame(s, m)
        sealed = sk and ss == salts and sf == frame and (seen <= frame or self.mut == "stale-seal")
        empty = frame == 0 and (seen == 0 or self.mut == "no-seen-in-empty")
        resumed = (empty and sk and ss != salts and ss == ls and lmx >= sf
                   and self.mut != "no-resume")
        if not sealed and not empty:
            self.disc(s, m)
        if self.mut != "no-gen-advance":
            gen += 1
        if resumed:
            s.slot[m] = [gen, ls, sf, 0, 0, 0, 0]
        else:
            s.slot[m] = [gen, ls, 0, 0, sk, ss, sf]
        self.reset_seen(s, m, s.slot[m][2])
        self.raise_seen(s, m, ls, lmx)

    def copy(self, s, m, live):
        self.reconcile(s, m, live, True)
        if s.inval:
            return
        gen, salts, frame, ck, sk, ss, sf = s.slot[m]
        ls, lmx = live
        if lmx <= frame:
            return
        if not self.chain_intact(s, m):
            self.disc(s, m)
        fs, fr = s.mem[m][0], s.mem[m][1]
        if len(fr) < lmx:
            raise Io()
        if fs != ls:
            # Each frame header carries its generation's salts.
            self.disc(s, m)
        if s.failnext:
            s.failnext = False
            raise Io()
        recs = tuple((gen, f, fr[f - 1]) for f in range(frame + 1, lmx + 1))
        s.hist[m] = s.hist[m] + recs
        s.slot[m] = [gen, salts, lmx, fr[lmx - 1], sk, ss, sf]
        self.raise_seen(s, m, ls, lmx)

    def copy_lag(self, s, m, live):
        ls, lmx = live
        if ls == s.slot[m][1]:
            return max(0, max(lmx, self.seen_frame(s, m)) - s.slot[m][2])
        return lmx

    def give_up(self, s, m, live):
        if self.copy_lag(s, m, live) < self.limit:
            return False
        if self.mut == "skip-invalidation-record":
            return True
        if s.inval == NONE:
            s.inval = LAG
        return True

    def seal_if_copied(self, s, m, live, kind, wal):
        if s.inval:
            return True
        try:
            if wal:
                self.copy(s, m, live)
            else:
                self.reconcile(s, m, live, False)
        except Disc:
            return True
        except Io:
            if self.mut == "gate-error-allows":
                return True
            return self.give_up(s, m, live)
        if s.inval:
            return True
        gen, salts, frame, ck, sk, ss, sf = s.slot[m]
        ls, lmx = live
        if self.mut != "gate-no-copy-check":
            if ls != salts or lmx != frame or self.seen_frame(s, m) > frame:
                return self.give_up(s, m, live)
        if sk == kind and ss == salts and sf == frame:
            return True
        if (frame == 0 and self.seen_frame(s, m) == 0 and sk and ss != salts
                and self.mut != "overwrite-empty-seal"):
            # An empty generation needs no seal: keep the previous
            # generation's for the resume rule (#442).
            return True
        s.slot[m] = [gen, salts, frame, ck, kind, salts, frame]
        return True

    def post_commit(self, s, m, live):
        if self.mut == "no-post-commit":
            return
        if self.raise_seen(s, m, live[0], live[1]):
            return
        try:
            self.reconcile(s, m, live, False)
        except Disc:
            pass

    # -- SQLite's WAL ---------------------------------------------------
    def live(self, s, m):
        return (s.mem[m][3], s.mem[m][4])

    def fresh_salts(self, s):
        if s.ns > self.max_salts:
            return None
        v = s.ns
        s.ns += 1
        return v

    def check_loss(self, s, m, why):
        """The live WAL's frames leave it now (a gated path)."""
        if s.inval:
            return
        fs, fr, bf, hs, hm = s.mem[m]
        frames = fr[:hm] if fs == hs else ()
        copied = {r[2] for r in s.hist[m]}
        for c in frames:
            if c not in copied:
                raise Viol(f"S1 silent loss: member {m} commit {c} by {why}")

    def restart(self, s, m, truncate):
        """The (4, 4) lock: the gate, then SQLite's restart. False if refused."""
        if not self.seal_if_copied(s, m, self.live(s, m), 1, False):
            return False
        self.check_loss(s, m, "truncate" if truncate else "restart")
        ns = self.fresh_salts(s)
        if ns is None:
            return None
        fs, fr, bf, hs, hm = s.mem[m]
        s.mem[m] = [0, (), 0, ns, 0] if truncate else [fs, fr, 0, ns, 0]
        return True

    def write(self, s, m, cid, blocked=False):
        """One member's frames of commit cid. None: out of bounds."""
        fs, fr, bf, hs, hm = s.mem[m]
        if hm and bf == hm and not blocked:
            # walRestartLog: every frame backfilled, so ask for the restart.
            if self.restart(s, m, False) is None:
                return None
            fs, fr, bf, hs, hm = s.mem[m]
        if hm == 0:
            if hs == 0:
                hs = self.fresh_salts(s)
                if hs is None:
                    return None
            s.mem[m] = [hs, (cid,), 0, hs, 1]
        else:
            s.mem[m] = [fs, fr[:hm] + (cid,), bf, hs, hm + 1]
        s.comm[m] = s.comm[m] + (cid,)
        return True

    def rebuild(self, s):
        """Every handle is gone: the next open rebuilds the wal-index from
        the files and resets the shared page."""
        for m in range(self.n):
            fs, fr, bf, hs, hm = s.mem[m]
            s.mem[m] = [fs, fr, 0, fs, len(fr)] if fs else [0, (), 0, 0, 0]
            s.seen[m] = [0, 0]

    # -- the producer's cut ----------------------------------------------
    def cut(self, s):
        hdrs = [self.live(s, m) for m in range(self.n)]
        if s.window is not None and self.mut != "no-window":
            # The cut's read transaction does not see an open window: a
            # windowed member is read at its header before the window, or
            # empty if it restarted inside it.
            cid, todo, saved = s.window
            hdrs = [sv if sv[0] == lv[0] else (lv[0], 0) for sv, lv in zip(saved, hdrs)]
        for m in range(self.n):
            self.copy(s, m, hdrs[m])
            if s.inval:
                return

    # -- successors -----------------------------------------------------
    def successors(self, k):
        out = []

        def go(label, fn):
            s = St.thaw(k)
            try:
                r = fn(s)
            except (Disc, Io):
                # The operation failed after its durable effects (an
                # invalidation record) were made.
                r = True
            except Viol as v:
                out.append((label, v))
                return
            if r is None:
                return
            out.append((label, s))

        s0 = St.thaw(k)
        if not s0.open:
            go("reopen", self.ev_reopen)
            if self.h10 and self.h10_closed and not s0.ung:
                go("h10-delete", self.ev_h10)
            return out
        if s0.window is not None:
            cid, todo, saved = s0.window
            go(f"multi-write{todo[0]}", self.ev_multi_write)
            if s0.prod:
                go("cut-in-window", self.ev_cut)
            if self.crash_in_window:
                go("crash-in-window", self.ev_crash)
            return out
        if s0.pending:
            go("observe", self.ev_observe)
            if s0.prod:
                go("cut", self.ev_cut)
            if self.crash_before_observe:
                go("crash-before-observe", self.ev_crash)
            return out
        if s0.commits < self.max_commits:
            for m in range(self.n):
                go(f"solo{m}", lambda s, m=m: self.ev_solo(s, m))
                fs, fr, bf, hs, hm = s0.mem[m]
                if self.reader_blocks and hm and bf == hm:
                    go(f"solo{m}-past-reader", lambda s, m=m: self.ev_solo(s, m, True))
            go("multi-open", self.ev_multi_open)
        for m in range(self.n):
            fs, fr, bf, hs, hm = s0.mem[m]
            if hm > bf:
                go(f"passive{m}", lambda s, m=m: self.ev_passive(s, m))
            if hm:
                for trunc in (False, True):
                    go(f"{'truncate' if trunc else 'restart'}{m}", lambda s, m=m, t=trunc: self.ev_ckpt(s, m, t))
        if s0.prod:
            go("cut", self.ev_cut)
            go("producer-dies", self.ev_prod_dies)
        else:
            go("producer-starts", self.ev_prod_starts)
            go("last-close", self.ev_close)
        if self.crash:
            go("crash", self.ev_crash)
        if s0.io:
            go("inject-io", self.ev_inject)
            if s0.commits < self.max_commits:
                for m in range(self.n):
                    fs, fr, bf, hs, hm = s0.mem[m]
                    if hm and bf == hm:
                        go(f"solo{m}-write-fails", lambda s, m=m: self.ev_write_fails(s, m))
        if self.h10 and not s0.ung:
            go("h10-delete", self.ev_h10)
        return out

    def ev_solo(self, s, m, blocked=False):
        cid = s.commits + 1
        if self.write(s, m, cid, blocked) is None:
            return None
        s.commits = cid
        s.pending = (m,)
        return True

    def ev_multi_open(self, s):
        cid = s.commits + 1
        s.commits = cid
        s.window = (cid, tuple(range(self.n)), tuple(self.live(s, m) for m in range(self.n)))
        return True

    def ev_multi_write(self, s):
        cid, todo, saved = s.window
        if self.write(s, todo[0], cid) is None:
            return None
        rest = todo[1:]
        if rest:
            s.window = (cid, rest, saved)
        else:
            s.window = None
            s.pending = tuple(range(self.n))
        return True

    def ev_observe(self, s):
        for m in s.pending:
            self.post_commit(s, m, self.live(s, m))
        s.pending = ()
        return True

    def ev_passive(self, s, m):
        s.mem[m][2] = s.mem[m][4]
        return True

    def ev_ckpt(self, s, m, truncate):
        # beforeRestart: copy and seal, or refuse at once (F16).
        if not self.seal_if_copied(s, m, self.live(s, m), 1, True):
            return True  # refused; the copy's effects stay
        s.mem[m][2] = s.mem[m][4]
        if not truncate:
            # RESTART takes the (4, 4) lock and releases it; the next
            # writer restarts the WAL (walRestartLog).
            self.seal_if_copied(s, m, self.live(s, m), 1, False)
            return True
        # TRUNCATE: the lock, a new header and an empty file at once.
        r = self.restart(s, m, True)
        return None if r is None else True

    def ev_write_fails(self, s, m):
        # A writer restarts the WAL (walRestartLog), then its frame write
        # fails: the header is restarted, the file still holds the old
        # generation, and nothing commits.
        s.io -= 1
        r = self.restart(s, m, False)
        return None if r is None else True

    def ev_cut(self, s):
        self.cut(s)
        return True

    def ev_prod_dies(self, s):
        s.prod = False
        return True

    def ev_prod_starts(self, s):
        s.prod = True
        return True

    def ev_close(self, s):
        # replCloseRule: every member copied and sealed, or every WAL kept.
        keep = False
        for m in range(self.n):
            if self.mut == "no-close-rule":
                continue
            if not self.seal_if_copied(s, m, self.live(s, m), 2, True):
                keep = True
        if not keep:
            for m in range(self.n):
                self.check_loss(s, m, "last close")
                s.mem[m] = [0, (), 0, 0, 0]
        s.open = False
        return True

    def ev_crash(self, s):
        if s.window is not None:
            # CWAL recovery drops the torn commit from the members that have it.
            cid, todo, saved = s.window
            for m in range(self.n):
                if s.comm[m] and s.comm[m][-1] == cid:
                    fs, fr = s.mem[m][0], s.mem[m][1]
                    s.mem[m] = [fs, fr[:-1], 0, s.mem[m][3], s.mem[m][4] - 1]
                    s.comm[m] = s.comm[m][:-1]
            s.window = None
        s.pending = ()
        s.open = False
        return True

    def ev_reopen(self, s):
        self.rebuild(s)
        s.open, s.prod = True, False
        # checkOpen: reconcile each member with its live WAL.
        for m in range(self.n):
            try:
                self.reconcile(s, m, self.live(s, m), True)
            except Disc:
                return True
        return True

    def ev_inject(self, s):
        s.io -= 1
        s.failnext = True
        return True

    def ev_h10(self, s):
        # An incompatible process checkpoints and deletes member 0's WAL.
        s.mem[0] = [0, (), 0, 0, 0]
        s.ung = True
        return True

    # -- invariants -----------------------------------------------------
    def check(self, s, label):
        for m in range(self.n):
            h = s.hist[m]
            cids = tuple(r[2] for r in h)
            if s.comm[m][:len(cids)] != cids:
                raise Viol(f"S3 archive of member {m} {cids} is not a prefix of its commits {s.comm[m]}")
            pos = [(r[0], r[1]) for r in h]
            if any(a >= b for a, b in zip(pos, pos[1:])):
                raise Viol(f"G archive positions of member {m} do not increase: {pos}")
        if s.window is not None and s.inval == NONE:
            cid = s.window[0]
            inh = [any(r[2] == cid for r in s.hist[m]) for m in range(self.n)]
            if any(inh) and not all(inh):
                raise Viol(f"S2 a cut holds part of multi-member commit {cid}: {inh}")
        if s.inval == DISC and not s.ung:
            raise Viol(f"FI false discontinuity via {label}")

    # -- search ---------------------------------------------------------
    def run(self, trace=False, progress=None, max_states=None, work_dir=None):
        """(states expanded, violation or None, trace or None, states seen).
        With `max_states`, the compact explorer (`run_compact`); otherwise
        the visited set is a Python set and the queue a deque in memory."""
        if max_states is not None and not trace:
            return self.run_compact(max_states, work_dir, progress)
        start = self.init().key()
        enc = marshal.dumps
        dig = lambda b: int.from_bytes(hashlib.blake2b(b, digest_size=16).digest(), "little")
        b0 = enc(start)
        visited = {dig(b0)}
        parents = {b0: None} if trace else None
        q = deque([b0])
        n = 0
        t0 = time.time()
        while q:
            b = q.popleft()
            k = marshal.loads(b)
            n += 1
            if progress and n % 500000 == 0:
                progress(n, len(visited), time.time() - t0)
            for label, s in self.successors(k):
                try:
                    if isinstance(s, Viol):
                        raise s
                    self.check(s, label)
                except Viol as v:
                    return n, str(v), self.trace(parents, b, label) if trace else None, len(visited)
                k2 = s.key()
                b2 = enc(k2)
                d = dig(b2)
                if d not in visited:
                    visited.add(d)
                    if trace:
                        parents[b2] = (b, label)
                    q.append(b2)
        return n, None, None, len(visited)

    def run_compact(self, max_states, work_dir, progress):
        """`run` for bounds whose visited set does not fit a Python set: the
        same breadth-first search, in the same order, with the visited set
        in a `DigestTable` (about 21 bytes per state, allocated whole for
        `max_states`) and each BFS level in a file under `work_dir`."""
        enc = marshal.dumps
        dig = lambda b: hashlib.blake2b(b, digest_size=16).digest()
        visited = DigestTable(max_states)
        b0 = enc(self.init().key())
        visited.add(dig(b0))
        n = 0
        t0 = time.time()
        with tempfile.TemporaryDirectory(prefix="m1-levels-", dir=work_dir) as tmp:
            level = 0
            path = os.path.join(tmp, "level-0")
            with open(path, "wb") as f:
                write_record(f, b0)
            count = 1
            while count:
                next_path = os.path.join(tmp, f"level-{level + 1}")
                count = 0
                with open(path, "rb") as f, open(next_path, "wb") as out:
                    for b in read_records(f):
                        k = marshal.loads(b)
                        n += 1
                        if progress and n % 500000 == 0:
                            progress(n, visited.n, time.time() - t0)
                        for label, s in self.successors(k):
                            try:
                                if isinstance(s, Viol):
                                    raise s
                                self.check(s, label)
                            except Viol as v:
                                return n, str(v), None, visited.n
                            b2 = enc(s.key())
                            if visited.add(dig(b2)):
                                write_record(out, b2)
                                count += 1
                os.unlink(path)
                path = next_path
                level += 1
        return n, None, None, visited.n

    def trace(self, parents, b, label):
        out = [label]
        while parents.get(b):
            b, lab = parents[b]
            out.append(lab)
        return list(reversed(out))


class TableFull(Exception):
    pass


class DigestTable:
    """A set of 16-byte digests: open addressing with linear probing over
    one zeroed bytearray of 16-byte slots, at most 3/4 full. The all-zero
    digest marks an empty slot; a real one (probability 2^-128) is stored
    as the digest 1, which it would collide with in any case."""

    ZERO = bytes(16)
    ONE = (1).to_bytes(16, "little")

    def __init__(self, max_states):
        self.max = max_states
        self.slots = max_states * 4 // 3 + 1
        self.table = bytearray(16 * self.slots)
        self.n = 0

    def add(self, d):
        """True if `d` was not in the set (it is now)."""
        if d == self.ZERO:
            d = self.ONE
        t = self.table
        slots = self.slots
        i = int.from_bytes(d[:8], "little") % slots
        while True:
            o = i << 4
            here = t[o:o + 16]
            if here == d:
                return False
            if here == self.ZERO:
                if self.n >= self.max:
                    raise TableFull(f"more than --max-states {self.max} states")
                t[o:o + 16] = d
                self.n += 1
                return True
            i += 1
            if i == slots:
                i = 0


def write_record(f, b):
    f.write(len(b).to_bytes(4, "little"))
    f.write(b)


def read_records(f):
    while True:
        h = f.read(4)
        if not h:
            return
        yield f.read(int.from_bytes(h, "little"))


# The H10 process outside its residual window: it deletes member 0's WAL
# only while the set is open, and no handle crashes (a page reset loses the
# volatile seen watermarks that detect the deletion).
H10_CAUGHT = dict(h10=True, h10_closed=False, crash=False)

# Per mutation: the case that catches it (the unmutated protocol passes the
# same case, listed above it).
MUTATION_CASES = {
    # The lag must reach the limit: one more commit than the limit.
    "skip-invalidation-record": dict(limit=2, commits=3),
    "no-resume": dict(io_faults=1),
    "overwrite-empty-seal": dict(io_faults=2, commits=2),
    "gate-error-allows": dict(io_faults=1),
    "stale-seal": dict(H10_CAUGHT, reader_blocks=True, commits=3),
    "no-seen-in-empty": dict(H10_CAUGHT),
    "no-post-commit": dict(H10_CAUGHT),
}


def cases(s2=False, quick=False):
    """(name, kwargs, expected): expected False = must pass, True = must be
    caught, None = the documented residual, reported either way."""
    # A6: 3 commits reach every rule (the copy-lag limit is 3).
    # S2 (D2, #370): 3 members and 4 commits; a case that sets its own
    # commit count keeps it.
    b = dict(members=3, commits=4) if s2 else dict(commits=3)
    if quick:
        b = dict(commits=2, limit=2)
    out = [
        ("none", dict(b), False),
        ("none +io", dict(b, io_faults=1), False),
        ("none, copy-lag limit 2", dict(b, limit=2, commits=3), False),
        ("none +2io", dict(b, io_faults=2, commits=2), False),
        ("h10 outside the residual window", dict(b, **H10_CAUGHT), False),
        ("h10 +io outside the residual window", dict(b, **H10_CAUGHT, io_faults=1), False),
        ("h10 +reader outside the residual window",
         dict(b, **H10_CAUGHT, reader_blocks=True, commits=3), False),
        # The residual window: an ungated delete, then a page reset before
        # the next reconcile.
        ("h10 residual window", dict(b, h10=True), None),
    ]
    for m in MUTATIONS:
        kw = dict(b, mutation=m)
        kw.update(MUTATION_CASES.get(m, {}))
        # sealIfCopied overwrites the seal at every gated restart that has
        # frames, so a seal that survives an append is replaced before any
        # rule reads it. The seal an empty generation keeps (#442) names
        # another generation's salts, which the append rule never matches,
        # and a resume clears it. No reachable state tells the two apart.
        # Reported, not required.
        out.append((m, kw, None if m == "seal-survives-append" else True))
    return out


# With --max-states, --trace reruns a violating case in memory only up to
# this many states seen (a few hundred bytes each).
TRACE_MAX_STATES = 1_000_000


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--case", action="append", help="run only this case (repeatable)")
    ap.add_argument("--s2", action="store_true", help="Gate S S2 bounds")
    ap.add_argument("--trace", action="store_true", help="print the trace of each violation (a second search, in memory; with --max-states only up to TRACE_MAX_STATES states seen)")
    ap.add_argument("--quick", action="store_true", help="CI bounds: 2 commits, copy-lag limit 2")
    ap.add_argument("--members", type=int, help="override the member count")
    ap.add_argument("--commits", type=int, help="override the commit bound")
    ap.add_argument("--progress", action="store_true")
    ap.add_argument("--max-states", type=int,
                    help="compact explorer: room for this many states (about 21 bytes each), BFS levels on disk")
    ap.add_argument("--work-dir", help="directory for the compact explorer's level files (default: the temporary directory)")
    ap.add_argument("--parity", action="store_true",
                    help="run each case with both explorers and require the same states and violation, and the expected verdict")
    a = ap.parse_args()
    if a.parity:
        sys.exit(parity(a))
    failed = 0
    for name, kw, expect in cases(a.s2, a.quick):
        if a.case and name not in a.case:
            continue
        if a.members:
            kw["members"] = a.members
        if a.commits:
            kw["commits"] = a.commits
        t0 = time.time()
        prog = (lambda n, v, t: print(f"  .. {n} states expanded, {v} seen, {t:.0f} s", file=sys.stderr, flush=True)) if a.progress else None
        try:
            n, viol, tr, seen = Model(**kw).run(progress=prog, max_states=a.max_states, work_dir=a.work_dir)
        except TableFull as e:
            print(f"M1 {name:34} {e}", flush=True)
            failed += 1
            continue
        note = ""
        if viol and a.trace:
            # The trace search sees the same states before the violation and
            # keeps each one's parent in memory, which a compact run's
            # bounds may not fit.
            if a.max_states is None or seen <= TRACE_MAX_STATES:
                _, _, tr, _ = Model(**kw).run(trace=True)
            else:
                note = f" (no trace: {seen} states seen, more than the in-memory trace search's {TRACE_MAX_STATES})"
        dt = time.time() - t0
        verdict, bad = verdict_of(viol, expect)
        failed += bad
        print(f"M1 {name:34} states={n:9} {dt:7.1f}s {verdict}{': ' + viol if viol else ''}{note}", flush=True)
        if tr:
            print("    trace:", " -> ".join(tr), flush=True)
    sys.exit(1 if failed else 0)


def verdict_of(viol, expect):
    """(verdict text, whether it fails) of a case's violation or None."""
    if expect is None:
        return ("found" if viol else "not found") + " (reported, not required)", False
    if expect:
        return ("caught", False) if viol else ("NOT CAUGHT", True)
    return ("ok", False) if not viol else ("VIOLATION", True)


def parity(a):
    """The compact explorer against the in-memory one, case by case: the
    same states expanded, states seen and violation, and the verdict the
    case expects. The compact table is sized from the in-memory run's
    states seen."""
    failed = 0
    for name, kw, expect in cases(a.s2, a.quick):
        if a.case and name not in a.case:
            continue
        if a.members:
            kw["members"] = a.members
        if a.commits:
            kw["commits"] = a.commits
        t0 = time.time()
        memory = Model(**kw).run()
        t1 = time.time()
        compact = Model(**kw).run(max_states=memory[3], work_dir=a.work_dir)
        t2 = time.time()
        same = (memory[0], memory[1], memory[3]) == (compact[0], compact[1], compact[3])
        verdict, bad = verdict_of(memory[1], expect)
        failed += (not same) or bad
        print(f"M1 parity {name:34} states={memory[0]:9} seen={memory[3]:9} memory {t1 - t0:6.1f}s "
              f"compact {t2 - t1:6.1f}s {'same' if same else f'DIFFERENT: compact states={compact[0]} seen={compact[3]} {compact[1]}'} "
              f"{verdict}{': ' + memory[1] if memory[1] else ''}",
              flush=True)
    return 1 if failed else 0


if __name__ == "__main__":
    main()
