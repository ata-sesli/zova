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
  B   bind (#575, `bind` case): no cut holds main's frame of the activation
      commit unless the new store's bootstrap entry is in that cut or an
      earlier one.
  U   unbind (#594): no cut holds main's frame of the unbind commit and an
      entry for the departed store.
  R   replacement (#594): a cut writes a bootstrap of a new incarnation into
      the slot only if the last durable envelope has no entry for it.
  I   incarnation (#594): no cut continues the departed store's stream
      with another store's frames.

The bind case starts with the last member unbound and binds it once:
prepare (its file checked, WAL empty) and grow it as a pending slot, which
cuts skip and nothing routes to; then the activation commit B, one CWAL
commit over main and the store, which publishes the membership change in
its own page update. Until a cut sees it, the store takes writes,
checkpoints and restarts with no stream and no copy. The first cut whose
snapshot holds the store active and no entry for it starts its stream at
the cut's header with a bootstrap entry (every commit the store holds at the
cut); a crash may fall after the stream start is stored and before that
cut's envelope, and the next cut writes the bootstrap. A crash that drops B
leaves the slot pending, and the next open undoes the bind. The pending
key's main commit is an ordinary main commit and is not modelled.

The unbind case (#594) starts with the last member bound and streaming and
unbinds it once: the unbind commit R, one main commit that deletes the
binding row, writes the pending-unbind key and publishes the membership
change in its own page update. Nothing routes to the store after R, and no
event of the set touches its file. The first cut whose snapshot holds R
ends the stream and omits the entry, in the same state store that makes
its envelope durable (`repl_history.cut`): a crash before it leaves the slot
streaming and the next cut redoes it. The unbind-then-bind case (`rebind`)
then binds a new store into the slot, with a new incarnation, through the
bind case's events; a bind into the slot is Busy until an envelope that
omits it is durable (the slot's state, read under the history lock).
The pending-unbind key's reconcile (the file becomes plain) changes no
history and is not modelled.

  ./m1_source.py                 # A6: every case, mutations included
  ./m1_source.py --case none     # one case; --trace prints the trace
  ./m1_source.py --s2            # Gate S S2 bounds (3 members, 4 commits)
  ./m1_source.py --s2 --max-states N --progress
                                 # compact explorer: N states, levels on disk
  ./m1_source.py --parity        # A6: both explorers agree on every case
  ./m1_source.py --case bind     # the bind case (2 members, 3 commits)
  ./m1_source.py --case unbind --case rebind
                                 # the unbind cases (2 members, 3 commits)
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

# Bind mutations (#575): each must be caught in the bind case.
BIND_MUTATIONS = {
    "cut-skips-new-member": "a cut whose snapshot holds B leaves the new store out and starts it one cut later",
    "pending-clear-late": "B's pending clear is published in a later page update than B",
    "delta-after-crash": "the entry kind follows the stored stream, not the previous envelope, so a cut after a crash between the stream start and its envelope writes a delta",
}

# Unbind mutations (#594): each must be caught in the case that lists it.
UNBIND_MUTATIONS = {
    "cut-keeps-departed": "a cut whose snapshot holds the unbind commit keeps the departed store's entry",
    "reuse-same-incarnation": "a store bound again into the slot keeps the departed store's incarnation",
    "rebind-before-cut": "a bind into the slot is not refused before the cut that ends the departed store's stream",
    "busy-until-end-stored": "a cut stores the stream's end before its envelope is durable, and a bind into the slot is refused only until the end is stored",
}

# Bind states of the last member (bind and unbind cases). DEPARTING: the
# unbind commit is in, the stream not yet ended; END_STORED (the mutation
# busy-until-end-stored only): a cut stored the stream's end and crashed
# before its envelope was durable.
UNBOUND, PENDING, ACTIVE, STREAM_STORED, STREAMING, SKIPPED, B_PENDING, DEPARTING, END_STORED = range(9)


class Disc(Exception):
    """A discontinuity: recorded durably, then reported."""


class Io(Exception):
    """A copy error (short read, injected fault)."""


class Viol(Exception):
    pass


# Invalidation reasons.
NONE, DISC, LAG = 0, 1, 2

# The unbind cases' slot record (St.unb), by index: the unbind commit's id
# (0 before it); the slot's incarnation; the incarnation of the slot's entry
# in the last durable envelope (0: no entry); which file the slot holds (0:
# the departed store, 1: the store bound again); which file the slot's
# stream describes (-1: no stream).
U_R, U_INC, U_ENV, U_FID, U_HFID = range(5)


class St:
    __slots__ = ("mem", "slot", "seen", "inval", "ns", "commits", "window", "pending",
                 "open", "prod", "hist", "comm", "ung", "io", "failnext", "bind", "unb")

    def key(self):
        return (tuple(tuple(m) for m in self.mem), tuple(tuple(s) for s in self.slot),
                tuple(tuple(x) for x in self.seen), self.inval, self.ns, self.commits,
                self.window, self.pending, self.open, self.prod, tuple(self.hist),
                tuple(self.comm), self.ung, self.io, self.failnext, self.bind, self.unb)

    @staticmethod
    def thaw(k):
        s = St()
        (mem, slot, seen, s.inval, s.ns, s.commits, s.window, s.pending, s.open, s.prod,
         hist, comm, s.ung, s.io, s.failnext, s.bind, s.unb) = k
        s.mem = [list(m) for m in mem]
        s.slot = [list(x) for x in slot]
        s.seen = [list(x) for x in seen]
        s.hist = list(hist)
        s.comm = list(comm)
        return s


class Model:
    def __init__(self, mutation=None, members=2, commits=4, salts=6, limit=3,
                 h10=False, h10_closed=True, io_faults=0, crash=True, crash_in_window=True, crash_before_observe=True,
                 reader_blocks=False, bind=False, unbind=False, rebind=False):
        self.mut = mutation
        self.n = members
        # The bind case: the last member starts unbound. The unbind cases:
        # it starts bound and streaming, and is unbound once (and, with
        # rebind, a new store is bound into its slot).
        self.b = members - 1 if bind or unbind else None
        self.unbind = unbind
        self.rebind = rebind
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
        # (bind state of the last member, B's commit id or 0)
        s.bind = (UNBOUND, 0) if self.b is not None else None
        s.unb = None
        if self.unbind:
            # The store is bound and streaming from the start, incarnation 1.
            s.bind = (STREAMING, 0)
            s.unb = (0, 1, 1, 0, 0)
        return s

    # -- unbind (#594) --------------------------------------------------
    def departed(self, s, m):
        """The departed store's file: outside the set, plain once the
        pending-unbind key is reconciled, so no event of the set touches it."""
        return (self.unbind and m == self.b and s.unb[U_FID] == 0
                and s.bind[0] in (DEPARTING, END_STORED, UNBOUND))

    def set_unb(self, s, i, v):
        u = list(s.unb)
        u[i] = v
        s.unb = tuple(u)

    def may_rebind(self, s):
        """A bind into the departed store's slot is allowed now (once)."""
        if not (self.rebind and s.unb[U_R] and s.unb[U_FID] == 0):
            return False
        st = s.bind[0]
        if st == DEPARTING:
            # No cut has ended the stream: Busy.
            return self.mut == "rebind-before-cut"
        if st == END_STORED:
            # The end is stored, its envelope not durable: Busy.
            return self.mut == "busy-until-end-stored"
        # Busy until an envelope that omits the slot is durable.
        return st == UNBOUND and (s.unb[U_ENV] == 0 or self.mut == "busy-until-end-stored")

    # -- bind (#575) ----------------------------------------------------
    def member(self, s, m):
        """Routed: takes writes and checkpoints."""
        return m != self.b or s.bind[0] in (ACTIVE, STREAM_STORED, STREAMING, SKIPPED)

    def streaming(self, s, m):
        """Has a stream: reconciled, copied and gated."""
        return m != self.b or s.bind[0] in (STREAM_STORED, STREAMING)

    def window_members(self, s):
        cid = s.window[0]
        if self.b is not None and s.bind[1] == cid:
            return (0, self.b)
        return tuple(m for m in range(self.n) if self.member(s, m))

    def start_stream(self, s, hdr):
        """The stream starts at the cut's header, and the cut's entry for
        the store is a bootstrap: every commit it holds at the cut."""
        b = self.b
        ls, lmx = hdr
        fr = s.mem[b][1]
        gen = s.slot[b][0]
        s.slot[b] = [gen, ls, lmx, fr[lmx - 1] if lmx else 0, 0, 0, 0]
        self.reset_seen(s, b, lmx)
        open_cid = s.window[0] if s.window is not None else None
        covered = tuple(c for c in s.comm[b] if c != open_cid)
        s.hist[b] = tuple((0, i, c) for i, c in enumerate(covered, 1))
        if self.unbind:
            self.set_unb(s, U_HFID, s.unb[U_FID])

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
        if not (m == self.b and s.bind[0] == STREAM_STORED and self.mut != "delta-after-crash"):
            # A stream whose bootstrap is owed: the next cut's bootstrap
            # entry supersedes the frames copied meanwhile.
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
        if s.inval or not self.streaming(s, m):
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
        if self.mut == "no-post-commit" or not self.streaming(s, m):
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
        if m == self.b and s.bind[0] != STREAMING:
            # No stream, or one whose bootstrap is still owed: the
            # bootstrap reads the database file.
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
    def cut_headers(self, s):
        hdrs = [self.live(s, m) for m in range(self.n)]
        if s.window is not None and self.mut != "no-window":
            # The cut's read transaction does not see an open window: a
            # windowed member is read at its header before the window, or
            # empty if it restarted inside it.
            cid, todo, saved = s.window
            hdrs = [sv if sv[0] == lv[0] else (lv[0], 0) for sv, lv in zip(saved, hdrs)]
        return hdrs

    def cut(self, s):
        hdrs = self.cut_headers(s)
        entry = False  # the cut has an entry for the last member's slot
        for m in range(self.n):
            if self.unbind and m == self.b:
                r = self.unbind_cut(s, hdrs[m])
                if r is None:
                    return
                entry = r
                continue
            if m == self.b:
                st, bcid = s.bind
                if st == ACTIVE and self.mut == "cut-skips-new-member":
                    s.bind = (SKIPPED, bcid)
                    continue
                if st in (ACTIVE, SKIPPED) or (st == STREAM_STORED and self.mut != "delta-after-crash"):
                    # The previous envelope has no entry for the slot.
                    self.start_stream(s, hdrs[m])
                    s.bind = (STREAMING, bcid)
                    continue
                if st == STREAM_STORED:
                    # The mutation: a delta entry from the stored stream.
                    self.copy(s, m, hdrs[m])
                    if not s.inval:
                        s.bind = (STREAMING, bcid)
                    continue
                if st != STREAMING:
                    continue
            self.copy(s, m, hdrs[m])
            if s.inval:
                return
        if self.b is not None and s.inval == NONE:
            st, bcid = s.bind
            if bcid and st != STREAMING and any(r[2] == bcid for r in s.hist[0]):
                raise Viol(f"B a cut holds main's frame of bind commit {bcid} without the new store's entry")
        if self.unbind and s.inval == NONE:
            rc = s.unb[U_R]
            if entry and s.unb[U_FID] == 0 and rc and any(r[2] == rc for r in s.hist[0]):
                raise Viol(f"U a cut holds main's frame of unbind commit {rc} and an entry for the departed store")
            # The envelope is durable.
            self.set_unb(s, U_ENV, s.unb[U_INC] if entry else 0)

    def unbind_cut(self, s, hdr):
        """The cut's entry for the slot in the unbind cases: True with an
        entry, False without, None if the cut stops (an invalidation)."""
        b = self.b
        st, bcid = s.bind
        rc = s.unb[U_R]
        if st in (DEPARTING, END_STORED):
            if st == END_STORED or any(r[2] == rc for r in s.hist[0]):
                # The snapshot holds the unbind commit: the stream ends and
                # the entry is omitted (Source.endMember).
                if st == DEPARTING and self.mut == "cut-keeps-departed":
                    self.copy(s, b, hdr)
                    return None if s.inval else True
                self.end_stream(s)
                s.bind = (UNBOUND, 0)
                return False
            self.copy(s, b, hdr)
            return None if s.inval else True
        if s.unb[U_HFID] >= 0 and s.unb[U_HFID] != s.unb[U_FID]:
            # The slot kept the departed store's stream (the mutation
            # rebind-before-cut): the cut sees it streaming and continues it
            # with the new store's frames.
            raise Viol(f"I a cut continues the departed store's stream in slot {b} "
                       f"with the frames of file {s.unb[U_FID]}")
        if not self.member(s, b):
            return False
        if st == STREAMING or s.unb[U_ENV] == s.unb[U_INC]:
            # The previous envelope has an entry for this incarnation: a
            # delta from the stream.
            if s.unb[U_HFID] != s.unb[U_FID]:
                was = "no stream" if s.unb[U_HFID] < 0 else f"the stream of file {s.unb[U_HFID]}"
                raise Viol(f"I a delta entry for slot {b} continues {was}, and the slot holds file {s.unb[U_FID]}")
            self.copy(s, b, hdr)
            if s.inval:
                return None
            s.bind = (STREAMING, bcid)
            return True
        # No entry for this incarnation in the previous envelope: a
        # bootstrap (the bind case's rule).
        if s.unb[U_ENV]:
            raise Viol(f"R a cut replaces the store in slot {b} (a bootstrap of incarnation {s.unb[U_INC]}) "
                       f"while the last durable envelope holds incarnation {s.unb[U_ENV]}")
        self.start_stream(s, hdr)
        s.bind = (STREAMING, bcid)
        return True

    def end_stream(self, s):
        b = self.b
        s.hist[b] = ()
        self.set_unb(s, U_HFID, -1)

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
                if not self.member(s0, m):
                    continue
                go(f"solo{m}", lambda s, m=m: self.ev_solo(s, m))
                fs, fr, bf, hs, hm = s0.mem[m]
                if self.reader_blocks and hm and bf == hm:
                    go(f"solo{m}-past-reader", lambda s, m=m: self.ev_solo(s, m, True))
            if all(self.member(s0, m) for m in range(self.n)):
                go("multi-open", self.ev_multi_open)
        if self.b is not None:
            st = s0.bind[0]
            if st == UNBOUND and not self.unbind and s0.commits < self.max_commits:
                go("bind-prepare", self.ev_bind_prepare)
            if st == PENDING and s0.commits < self.max_commits:
                go("bind-commit", self.ev_bind_commit)
            if st == B_PENDING:
                go("bind-publish", self.ev_bind_publish)
            if st in (ACTIVE, SKIPPED) and s0.prod and self.crash:
                go("crash-after-stream-start", self.ev_crash_after_stream_start)
        if self.unbind:
            st = s0.bind[0]
            if st == STREAMING and not s0.unb[U_R] and s0.commits < self.max_commits:
                go("unbind", self.ev_unbind)
            if st == DEPARTING and s0.prod and self.crash and self.mut == "busy-until-end-stored":
                go("crash-after-stream-end", self.ev_crash_after_stream_end)
            if s0.commits < self.max_commits and self.may_rebind(s0):
                go("rebind-prepare", self.ev_rebind_prepare)
        for m in range(self.n):
            if self.departed(s0, m):
                continue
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
                    if hm and bf == hm and self.member(s0, m):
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

    def ev_multi_open(self, s, todo=None):
        cid = s.commits + 1
        s.commits = cid
        todo = tuple(range(self.n)) if todo is None else todo
        s.window = (cid, todo, tuple(self.live(s, m) for m in range(self.n)))
        return True

    def ev_multi_write(self, s):
        cid, todo, saved = s.window
        if self.write(s, todo[0], cid) is None:
            return None
        rest = todo[1:]
        if rest:
            s.window = (cid, rest, saved)
        else:
            s.pending = self.window_members(s)
            s.window = None
            if self.b is not None and s.bind[1] == cid:
                # B's page update publishes the membership change, unless
                # the mutation publishes it in a later one.
                late = self.mut == "pending-clear-late"
                s.bind = (B_PENDING if late else ACTIVE, cid)
        return True

    def ev_bind_prepare(self, s):
        # The store file checked and TRUNCATEd, the pending key on main,
        # the slot grown as pending.
        s.bind = (PENDING, 0)
        return True

    def ev_bind_commit(self, s):
        # B: one CWAL commit over main and the store.
        self.ev_multi_open(s, (0, self.b))
        s.bind = (PENDING, s.commits)
        return True

    def ev_bind_publish(self, s):
        s.bind = (ACTIVE, s.bind[1])
        return True

    def ev_crash_after_stream_start(self, s):
        # A cut stores the stream start, then every handle crashes before
        # its envelope is durable: the cut's copies are lost.
        self.start_stream(s, self.cut_headers(s)[self.b])
        s.hist[self.b] = ()
        s.bind = (STREAM_STORED, s.bind[1])
        return self.ev_crash(s)

    def ev_unbind(self, s):
        # R: one main commit deletes the binding row and writes the
        # pending-unbind key, and publishes the membership change in its
        # own page update. Nothing routes to the store after it.
        cid = s.commits + 1
        if self.write(s, 0, cid) is None:
            return None
        s.commits = cid
        s.pending = (0,)
        s.bind = (DEPARTING, 0)
        self.set_unb(s, U_R, cid)
        return True

    def ev_crash_after_stream_end(self, s):
        # The mutation busy-until-end-stored: a cut whose snapshot holds R
        # stores the stream's end on its own, then every handle crashes
        # before its envelope is durable. (The engine stores the end with
        # the envelope's durable position, so the state does not exist.)
        self.end_stream(s)
        s.bind = (END_STORED, 0)
        return self.ev_crash(s)

    def ev_rebind_prepare(self, s):
        # A new store file into the slot: the bind case's prepare, with a
        # new incarnation (the mutation keeps the departed store's).
        # From DEPARTING only with the mutation rebind-before-cut: the
        # departed store's stream is not ended, and the slot keeps it.
        s.mem[self.b] = [0, (), 0, 0, 0]
        s.comm[self.b] = ()
        s.seen[self.b] = [0, 0]
        inc = s.unb[U_INC] + (self.mut != "reuse-same-incarnation")
        self.set_unb(s, U_INC, inc)
        self.set_unb(s, U_FID, 1)
        s.bind = (PENDING, 0)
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
        if self.b is not None:
            st, bcid = s.bind
            if st == PENDING:
                # B was dropped or never written: the bind is undone.
                s.mem[self.b] = [0, (), 0, 0, 0]
                s.bind = (UNBOUND, 0)
            elif st == B_PENDING:
                s.bind = (ACTIVE, bcid)
        # checkOpen: reconcile each member with its live WAL.
        for m in range(self.n):
            if not self.streaming(s, m):
                continue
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
            if self.unbind and m == self.b and s.unb[U_HFID] != s.unb[U_FID]:
                # The slot's stream describes the departed store, and its
                # commits are the new store's: I and R compare them.
                continue
            h = s.hist[m]
            cids = tuple(r[2] for r in h)
            if s.comm[m][:len(cids)] != cids:
                raise Viol(f"S3 archive of member {m} {cids} is not a prefix of its commits {s.comm[m]}")
            pos = [(r[0], r[1]) for r in h]
            if any(a >= b for a, b in zip(pos, pos[1:])):
                raise Viol(f"G archive positions of member {m} do not increase: {pos}")
        if s.window is not None and s.inval == NONE:
            cid = s.window[0]
            inh = [any(r[2] == cid for r in s.hist[m]) for m in self.window_members(s)]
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
    # #575: two members, the second bound once; 3 commits (2 at the CI
    # bounds, which still reach every bind mutation).
    bb = dict(members=2, commits=2 if quick else 3, bind=True)
    out.append(("bind", dict(bb), False))
    for m in BIND_MUTATIONS:
        out.append((f"bind {m}", dict(bb, mutation=m), True))
    # #594: the second member unbound once (unbind), then a new store bound
    # into its slot (rebind); the same bounds as bind.
    ub = dict(members=2, commits=2 if quick else 3, unbind=True)
    rb = dict(ub, rebind=True)
    out.append(("unbind", dict(ub), False))
    out.append(("unbind cut-keeps-departed", dict(ub, mutation="cut-keeps-departed"), True))
    out.append(("rebind", dict(rb), False))
    for m in UNBIND_MUTATIONS:
        # With the refusal until an envelope that omits the slot is
        # durable, every rebind's first cut is a bootstrap whatever the
        # incarnation, so no state of M1 tells a reused incarnation apart
        # (M2 and the engine tests own it). Reported, not required.
        out.append((f"rebind {m}", dict(rb, mutation=m), None if m == "reuse-same-incarnation" else True))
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
