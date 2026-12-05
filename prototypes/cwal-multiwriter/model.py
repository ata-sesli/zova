#!/usr/bin/env python3
"""Explicit-state model of a multi-writer CWAL protocol (research prototype).

Not the shipped protocol: see prototypes/cwal/model.py for that. Breadth-first
search over every interleaving of two writer handles, one reader handle, a
writer kill, a crash of every handle and power loss, on three or four members.
Findings: REPORT.md beside this file; README.md lists the artifacts.

Protocol (MW):
  reservations  R[m]: a CWAL-owned shared/exclusive lock per member (an fcntl
                byte lock in the real design). A writer takes R[m] EX before
                SQLite's WAL write lock on m and keeps it until its commit
                window has closed, so SQLite's own early release of the write
                lock (phase two, before FCNTL_COMMIT_PHASETWO) is harmless.
  page          per member: win (open window), hdr (header saved when the
                window opened), ver (bumped when a window closes), owner (the
                writer whose commit window is open on it); fence (members of a
                torn commit). seq is a seqlock counter; page updates are
                serialised by a page lock, so each one is atomic here.
  commit        at the commit hook, under the page lock: validate (by mode),
                take a marker number, open the window on the write set (save
                each header). Then per member in slot order: write, sync,
                publish. Then close the window (ver += 1) and release R.
                A one-member set's commit with no fence or window open skips
                the page (#294): no window, owner entry, ver or seq change; it
                keeps its pre-commit header to itself. Scenario "grow" binds a
                second member with a cross commit, which opens windows.
  readers       copy the cut member by member (hdr for members in a window,
                the live header otherwise) and recheck seq; then open
                snapshots (fails if a checkpoint passed the cut: retry).
  death         an acquirer of R[m] that finds owner[m] set knows the owner
                died (it would still hold R[m]). Cross commit: fence its mask
                (writers refused there; readers keep the saved headers).
                Solo: finish (published) or discard (not published).
  recovery      when every handle is gone: for every marker number on the
                members (not only the newest), the commit is torn if a member
                of its mask lacks it as its last marker; drop it everywhere.

Isolation modes:
  declared   writers declare read and write sets; R taken SH/EX in slot order
             before the snapshot (strict 2PL at member granularity).
  occ        lazy: R[m] EX (try) at first write to m, write member must be
             unchanged since the snapshot; at the commit hook, read-only
             members are validated (ver unchanged, no open window) and taken
             SH (try) until the window closes. Failure: abort (retry).
  occ-nolock occ without the SH read reservations.        (expected unsafe)
  si         occ without read validation (snapshot isolation). (expected unsafe)

Checks:
  ATOM  a reader or a recovered state sees each transaction on all of its
        members or none.
  SER   strict serializability: one serial order of the committed
        transactions explains every transaction's reads, every member's frame
        order, every reader observation and every recovered state (each a
        prefix), and respects real time (closed before another began, or
        before a read began).
  DUR   a transaction that a reader saw or whose window closed survives a
        crash or power loss.
  REC   the correct protocol's recovery is never refused.
  LIVE  a running commit is never taken for a dead one (its reservations
        are still held whenever its page entries exist).

  ./model.py                                    # every scenario, mode and mutation
  ./model.py --mode occ --scenario iso --mutation no-read-intent --trace
  ./model.py --mode occ --scenario solo3 --mutation no-solo-discard \
             --replay solo-discard.trace          # follow one directed trace
"""
import argparse, collections, functools, itertools, sys, time

N = 3                     # members (slot 0 is main)
WRITERS = 2
# Transaction shapes: (read-only members, write members).
SHAPES = (
    ((), (0, 1)),         # cross commit on 0 and 1
    ((), (2,)),           # solo on 2
    ((0,), (1,)),         # reads 0, writes 1
    ((1,), (0,)),         # reads 1, writes 0
    ((), (1, 2)),         # cross commit on 1 and 2
    ((), (2, 3)),         # cross commit on 2 and 3 (needs --members 4)
    ((), (1,)),           # solo on 1
    ((), (0,)),           # solo on 0
)

# Txn record: tid, writer, rset, wset, reads ((m, frames)...), before
# (frozenset of tids closed when it began), status.
T = collections.namedtuple("T", "tid w rset wset reads before status")
S = collections.namedtuple("S", "wal disk mx ck win hdr ver owner rown fence seq ex sh "
                                "wr rd hist obs ctr kills crashes reads")


def setm(t, m, v):
    return t[:m] + (v,) + t[m + 1:]


def tids(frames):
    return tuple(f[0] for f in frames)


def last_marker(frames):
    for f in reversed(frames):
        if f[1]:
            return f[1], f[2]
    return 0, ()


class MW:
    def __init__(self, mode, mut, txns, kills, crashes, power, shapes=SHAPES, reads=2, grow=False):
        self.mode, self.mut, self.k, self.reads = mode, mut, txns, reads
        self.kills, self.crashes, self.power, self.shapes = kills, crashes, power, shapes
        self.grow = grow

    def m(self, x):
        return x in self.mut

    def members(self, s):
        """Members in the set. A growing set (#294, #295) starts with m0 only;
        the first cross commit binds m1 at its commit hook, inside its window
        (the hook takes the first marker number)."""
        return 1 if self.grow and s.ctr == 0 else N

    def windowless(self, s, t):
        """At the commit hook: a single-member commit with no read-only
        member skips the page in a one-member set with no fence or window
        open (#294, `soloCommit`). Mutations: solo-skip-any skips it in every
        set; grow-skip-cross decides by the member count alone, so the
        commit that binds the second member skips the page too."""
        if self.m("no-solo-window") or s.fence or any(s.win):
            return False
        if self.members(s) == 1 and self.m("grow-skip-cross"):
            return True
        return len(t.wset) == 1 and not (t.rset - t.wset) and \
            (self.members(s) == 1 or self.m("solo-skip-any"))

    def init(self):
        e, z = ((),) * N, (0,) * N
        return S(e, e, z, z, (0,) * N, z, z, (None,) * N, (frozenset(),) * N, frozenset(), 0, (None,) * N,
                 (frozenset(),) * N, (("idle",),) * WRITERS, ("idle",), (), frozenset(), 0,
                 self.kills, self.crashes, self.reads)

    # -- helpers ----------------------------------------------------------

    def closed(self, s):
        return frozenset(t.tid for t in s.hist if t.status == "closed")

    def cut(self, s, m):
        return s.hdr[m] if s.win[m] else s.mx[m]

    def seth(self, s, tid, **kw):
        return s._replace(hist=tuple(t._replace(**kw) if t.tid == tid else t for t in s.hist))

    def txn(self, s, tid):
        return next(t for t in s.hist if t.tid == tid)

    def release(self, s, w):
        return s._replace(ex=tuple(None if x == w else x for x in s.ex),
                          sh=tuple(h - {w} for h in s.sh))

    def abort(self, s, w, tid, why):
        if why.startswith("!"):
            return f"w{w} t{tid} takes R", s, ("LIVE", why[1:])
        s = self.release(s, w)
        s = s._replace(wr=setm(s.wr, w, ("idle",)))
        return f"w{w} t{tid} aborts: {why}", self.seth(s, tid, status="aborted"), None

    def forget(self, s, tid):
        """Drop tid's owner and read-intent entries from the page."""
        return s._replace(owner=tuple(None if o and o[1] == tid else o for o in s.owner),
                          rown=tuple(frozenset(e for e in r if e[1] != tid) for r in s.rown))

    def take_ex(self, s, w, m):
        """R[m] EX for writer w, which found it free."""
        return self.acquired(s._replace(ex=setm(s.ex, m, w)), m, True)

    def take_sh(self, s, w, m):
        """R[m] SH for writer w (no EX holder)."""
        return self.acquired(s._replace(sh=setm(s.sh, m, s.sh[m] | {w})), m, False)

    def acquired(self, s, m, ex):
        """After taking R[m]. An owner entry on m, or (for EX) a read-intent
        entry on m, belongs to a writer that no longer holds R[m]: it died, or
        failed and could not undo. Its commit's outcome is undecided until
        recovery, so its whole footprint (read and write members) is fenced;
        the one exception is a solo commit, which is finished (published) or
        discarded (unpublished) by the acquirer. Returns (state, why)."""
        dead = []
        if s.owner[m] is not None:
            dead.append(s.owner[m])
        if ex:
            dead.extend(sorted(s.rown[m]))
        for e in dead:
            st = s.wr[e[0]]
            if st is not None and st[0] != "idle" and st[1] == e[1]:
                # LIVE: R[m] was free although its commit is still running.
                return s, f"!t{e[1]} is alive but its R[m{m}] was free"
        if dead and not self.m("no-death-check"):
            for e in dead:
                ow, otid, wset, allm = e[0], e[1], e[-2], e[-1]
                solo = len(wset) == 1 and len(e) == 4
                x = wset[0] if solo else None
                if solo and s.mx[x] > s.hdr[x] and not self.m("no-death-fence"):
                    # The dead solo commit published on its one member: finish it.
                    s = s._replace(win=setm(s.win, x, 0), ver=setm(s.ver, x, s.ver[x] + 1), seq=s.seq + 2)
                    s = self.seth(self.forget(s, otid), otid, status="closed")
                elif solo and not self.m("no-death-fence"):
                    s = self.forget(s._replace(win=setm(s.win, x, 0), seq=s.seq + 2), otid)
                    if not self.m("no-solo-discard"):
                        s = s._replace(wal=setm(s.wal, x, s.wal[x][:s.mx[x]]),
                                       disk=setm(s.disk, x, s.wal[x][:s.mx[x]]))
                elif not self.m("no-death-fence"):
                    fence = frozenset(allm) if not self.m("fence-wset-only") else frozenset(wset)
                    return self.forget(s, otid)._replace(fence=s.fence | fence), "dead commit: fenced"
                else:
                    s = self.forget(s._replace(win=tuple(0 if i in wset else v for i, v in enumerate(s.win)),
                                               seq=s.seq + 2), otid)
        elif dead:
            # no-death-check: carry on as if it had closed.
            for e in dead:
                s = self.forget(s._replace(win=tuple(0 if i in e[-2] else v for i, v in enumerate(s.win)),
                                           seq=s.seq + 2), e[1])
        if m in s.fence:
            return s, "member fenced"
        return s, None

    # -- transitions ------------------------------------------------------

    def next(self, s):
        alive = [w for w in range(WRITERS) if s.wr[w] is not None]
        for w in alive:
            yield from self.writer(s, w)
        if s.rd is not None:
            yield from self.reader(s)
        if s.kills:
            for w in alive:
                if s.wr[w][0] != "idle":
                    d = self.release(s, w)._replace(wr=setm(s.wr, w, None), kills=s.kills - 1)
                    tid = s.wr[w][1]
                    yield f"kill w{w}", self.seth(d, tid, status="dead") if self.txn(s, tid).status == "run" else d, None
        for w in range(WRITERS):
            if s.wr[w] is None and (alive or s.rd is not None):
                yield f"w{w} reopens", s._replace(wr=setm(s.wr, w, ("idle",))), None
        if s.crashes and (alive or s.rd is not None):
            yield from self.crash(s)
        if not alive and s.rd is None:
            yield self.recover(s)

    def crash(self, s):
        dead = s._replace(wr=(None,) * WRITERS, rd=None, crashes=s.crashes - 1, ex=(None,) * N,
                          sh=(frozenset(),) * N)
        dead = dead._replace(hist=tuple(t._replace(status="dead") if t.status == "run" else t for t in dead.hist))
        yield "kill all", dead, None
        if not self.power:
            return
        # Each member's WAL comes back as written or as last synced (which
        # may hold old frames that a later, unsynced write overwrote).
        opts = [[w] if w == s.disk[m] else [w, s.disk[m]] for m, w in enumerate(s.wal)]
        for wal in itertools.product(*opts):
            if wal != s.wal:
                yield "power loss", dead._replace(wal=wal, disk=wal), None

    def writer(self, s, w):
        st = s.wr[w]
        if st[0] == "idle":
            if len(s.hist) < self.k:
                tid = len(s.hist) + 1
                for rset, wset in self.shapes:
                    if self.members(s) == 1 and len(wset) < 2 and any(m > 0 for m in (*rset, *wset)):
                        continue                  # m1 is not bound yet
                    t = T(tid, w, frozenset(rset), frozenset(wset), (), self.closed(s), "run")
                    first = "lock" if self.mode == "declared" else "snap"
                    yield f"w{w} begin t{tid} r{list(rset)} w{list(wset)}", \
                        s._replace(hist=s.hist + (t,), wr=setm(s.wr, w, (first, tid, 0, ()))), None
            for m in range(N):
                if (s.ex[m] is None and not s.sh[m] and s.ck[m] < s.mx[m]) and \
                        ((s.owner[m] is None and m not in s.fence) or self.m("ckpt-ignores-fence")):
                    yield f"w{w} checkpoint m{m}", s._replace(ck=setm(s.ck, m, s.mx[m])), None
            return
        phase, tid, i, sv = st
        t = self.txn(s, tid)
        allm = sorted(t.rset | t.wset)
        go = lambda ph, i2=0, sv2=sv, st2=s: st2._replace(wr=setm(st2.wr, w, (ph, tid, i2, sv2)))
        if phase == "lock":                       # declared: slot order
            m = allm[i]
            nxt = ("lock", i + 1) if i + 1 < len(allm) else ("snap", 0)
            if m in t.wset:
                if s.ex[m] is None and not s.sh[m]:
                    s2, why = self.take_ex(s, w, m)
                    if why:
                        yield self.abort(s2, w, tid, why)
                    else:
                        yield f"w{w} t{tid} R[m{m}] EX", go(*nxt, st2=s2), None
            elif s.ex[m] is None:
                s2, why = self.take_sh(s, w, m)
                if why:
                    yield self.abort(s2, w, tid, why)
                else:
                    yield f"w{w} t{tid} R[m{m}] SH", go(*nxt, st2=s2), None
        elif phase == "snap":
            reads = tuple((m, tids(s.wal[m][:self.cut(s, m)])) for m in allm)
            s2 = self.seth(s, tid, reads=reads)
            sv2 = tuple(s.ver[m] if not s.win[m] else -1 for m in range(N))
            nxt = "xw" if self.mode != "declared" else "hook"
            yield f"w{w} t{tid} snapshot", go(nxt, 0, sv2, s2), None
        elif phase == "xw":                       # occ/si: lazy EX on writes
            ws = sorted(t.wset)
            m = ws[i]
            nxt = ("xw", i + 1) if i + 1 < len(ws) else ("hook", 0)
            if s.ex[m] is not None or s.sh[m] - {w}:
                yield self.abort(s, w, tid, f"R[m{m}] busy")
                return
            s2, why = self.take_ex(s, w, m)
            if why:
                yield self.abort(s2, w, tid, why)
            elif sv[m] != s2.ver[m] or s2.win[m] or dict(t.reads)[m] != tids(s2.wal[m][:s2.mx[m]]):
                yield self.abort(s2, w, tid, f"m{m} changed since the snapshot")
            else:
                yield f"w{w} t{tid} R[m{m}] EX", go(*nxt, st2=s2), None
        elif phase == "hook":
            ro = sorted(t.rset - t.wset)
            if self.mode in ("occ", "occ-nolock"):
                for m in ro:
                    if sv[m] != s.ver[m] or s.win[m] or m in s.fence or s.owner[m] is not None:
                        yield self.abort(s, w, tid, f"read m{m} changed")
                        return
                if self.mode == "occ":
                    if any(s.ex[m] is not None for m in ro):
                        yield self.abort(s, w, tid, "read member reserved by a writer")
                        return
                    s = s._replace(sh=tuple(h | {w} if m in ro else h for m, h in enumerate(s.sh)))
            elif self.mode == "si" and any(m in s.fence for m in ro):
                yield self.abort(s, w, tid, "read member fenced")
                return
            num = s.ctr + 1 if len(t.wset) >= 2 else 0
            wl = self.windowless(s, t)
            # The windowless commit's own copy of its members' headers.
            own = tuple(s.mx[m] if m in t.wset else 0 for m in range(N)) if wl else None
            if wl:
                s2 = s._replace(ctr=max(s.ctr, num))
                yield f"w{w} t{tid} commit hook: no page update", go("w", 0, sv + (num, own), s2), None
                return
            win, hdr, owner, rown = s.win, s.hdr, s.owner, s.rown
            ws, al = tuple(sorted(t.wset)), tuple(allm)
            for m in t.wset:
                if len(t.wset) >= 2 or not self.m("no-solo-window"):
                    win, hdr = setm(win, m, 1), setm(hdr, m, s.mx[m])
                owner = setm(owner, m, (w, tid, ws, al))
            if self.mode in ("declared", "occ") and not self.m("no-read-intent"):
                for m in ro:
                    rown = setm(rown, m, rown[m] | {(w, tid, "r", ws, al)})
            bump = 0 if len(t.wset) == 1 and self.m("no-solo-window") else 2
            s2 = s._replace(win=win, hdr=hdr, owner=owner, rown=rown, seq=s.seq + bump, ctr=max(s.ctr, num))
            yield f"w{w} t{tid} commit hook: window opens", go("w", 0, sv + (num, own), s2), None
        elif phase in "wsp":
            ws = sorted(t.wset)
            m, num, own = ws[i], sv[-2], sv[-1]
            if phase == "w":
                f = (tid, num, tuple(ws))
                s2 = s._replace(wal=setm(s.wal, m, s.wal[m][:s.mx[m]] + (f,)))
                yield f"w{w} t{tid} write m{m}", go("s", i, sv, s2), None
            elif phase == "s":
                yield f"w{w} t{tid} sync m{m}", go("p", i, sv, s._replace(disk=setm(s.disk, m, s.wal[m]))), None
                yield from self.sync_fails(s, w, t, m, own)
            else:
                s2 = s._replace(mx=setm(s.mx, m, len(s.wal[m])))
                if self.m("early-release"):
                    s2 = s2._replace(ex=setm(s2.ex, m, None))
                if not s.win[m] and own is None:
                    s2 = s2._replace(ver=setm(s2.ver, m, s2.ver[m] + 1))  # no-solo-window
                nxt = ("w", i + 1) if i + 1 < len(ws) else ("close", 0)
                yield f"w{w} t{tid} publish m{m}", go(*nxt, sv, s2), None
        elif phase == "close":
            if sv[-1] is not None:
                s2 = self.seth(s, tid, status="closed")
                yield f"w{w} t{tid} phase two: no page update", go("release", 0, sv, s2), None
                return
            win, ver, owner = s.win, s.ver, s.owner
            for m in t.wset:
                if win[m]:
                    ver = setm(ver, m, ver[m] + 1)
                win, owner = setm(win, m, 0), setm(owner, m, None)
            bump = 0 if len(t.wset) == 1 and self.m("no-solo-window") else 2
            s2 = self.forget(s._replace(win=win, ver=ver, owner=owner, seq=s.seq + bump), tid)
            s2 = self.seth(s2, tid, status="closed")
            yield f"w{w} t{tid} phase two: window closes", go("release", 0, sv, s2), None
        elif phase == "release":
            yield f"w{w} t{tid} releases R", self.release(s, w)._replace(wr=setm(s.wr, w, ("idle",))), None

    def sync_fails(self, s, w, t, m, own):
        """SQLite rolls back. Published members cannot be taken back: fence.
        own: a windowless commit's saved headers (`failedSolo`)."""
        hdr = s.hdr if own is None else own
        published = any(s.mx[x] > hdr[x] for x in t.wset)
        s2 = self.forget(self.release(s, w)._replace(wr=setm(s.wr, w, ("idle",))), t.tid)
        foot = t.wset if self.m("fence-wset-only") else t.wset | t.rset
        if own is not None and not published:
            # No page update unless the truncation fails: then fence, with
            # a window at the saved header, as a windowed commit would be.
            wal, disk = s2.wal, s2.disk
            for x in t.wset:
                if not self.m("no-truncate-on-failure"):
                    wal, disk = setm(wal, x, wal[x][:s.mx[x]]), setm(disk, x, wal[x][:s.mx[x]])
            yield f"w{w} t{t.tid} sync m{m} fails: frames truncated", \
                self.seth(s2._replace(wal=wal, disk=disk), t.tid, status="aborted"), None
            win, hdr2 = s2.win, s2.hdr
            for x in t.wset:
                win, hdr2 = setm(win, x, 1), setm(hdr2, x, own[x])
            s4 = s2._replace(win=win, hdr=hdr2, fence=s2.fence | foot, seq=s2.seq + 2)
            yield f"w{w} t{t.tid} sync m{m} fails, truncation fails: fenced", self.seth(s4, t.tid, status="aborted"), None
            return
        if published and not self.m("no-fence-on-rollback"):
            s2 = s2._replace(fence=s2.fence | foot)
            yield f"w{w} t{t.tid} sync m{m} fails: fenced", self.seth(s2, t.tid, status="aborted"), None
            return
        win, wal, disk = s2.win, s2.wal, s2.disk
        for x in t.wset:
            win = setm(win, x, 0)
            if not self.m("no-truncate-on-failure"):
                # Durably truncate this commit's unpublished frames, so that
                # recovery cannot bring back a commit the caller saw fail.
                wal, disk = setm(wal, x, wal[x][:s.mx[x]]), setm(disk, x, wal[x][:s.mx[x]])
        s3 = s2._replace(win=win, wal=wal, disk=disk, seq=s2.seq + 2)
        yield f"w{w} t{t.tid} sync m{m} fails: frames truncated", self.seth(s3, t.tid, status="aborted"), None
        # The truncation's own fsync fails: keep the window and fence.
        s4 = s2._replace(fence=s2.fence | foot)
        yield f"w{w} t{t.tid} sync m{m} fails, truncation fails: fenced", self.seth(s4, t.tid, status="aborted"), None

    def reader(self, s):
        r = s.rd
        if r[0] == "idle":
            if s.seq % 2 == 0 and s.reads:
                yield "read: begin", s._replace(rd=("copy", s.seq, (), self.closed(s)), reads=s.reads - 1), None
        elif r[0] == "copy":
            _, s1, cut, before = r
            m = len(cut)
            if m < N:
                yield f"read: copy m{m}", s._replace(rd=("copy", s1, cut + (self.cut(s, m),), before)), None
            elif s.seq != s1:
                yield "read: seq changed, retry", s._replace(rd=("idle",)), None
            elif any(s.ck[x] > cut[x] for x in range(N)):
                yield "read: snapshot open fails, retry", s._replace(rd=("idle",)), None
            else:
                view = tuple(tids(s.wal[x][:cut[x]]) for x in range(N))
                o = (view, before)
                yield "read: done " + " ".join(f"m{x}={list(v)}" for x, v in enumerate(view)), \
                    s._replace(rd=("idle",), obs=s.obs | {o}), None

    def recover(self, s):
        wal, ck = list(s.wal), s.ck
        markers = [last_marker(w) for w in wal]
        nums = {n for n, _ in markers if n}
        if self.m("single-newest-recovery"):
            nums = {max(nums)} if nums else set()
        # A member of n's mask lacks n when its last marker is older. A newer
        # one means n was complete there before R[m] passed on (dead
        # writers' members are fenced, so nothing commits after them).
        lacks = (lambda x, n: x != n) if self.m("ne-rule") else (lambda x, n: x < n)
        for n in sorted(nums, reverse=True):
            holders = [m for m in range(N) if markers[m][0] == n]
            mask = markers[holders[0]][1]
            if any(markers[m][1] != mask or m not in mask for m in holders):
                return "recover: refused", None, ("REC", f"markers disagree for number {n}")
            if any(lacks(markers[m][0], n) for m in mask):
                for m in holders:
                    keep = len(wal[m]) - 1
                    if ck[m] > keep:
                        return "recover: refused", None, ("REC", f"torn commit {n} already checkpointed on m{m}")
                    wal[m] = wal[m][:keep]
        wal = tuple(wal)
        r = s._replace(wal=wal, disk=wal, mx=tuple(len(w) for w in wal),
                       win=(0,) * N, hdr=(0,) * N, owner=(None,) * N, rown=(frozenset(),) * N,
                       fence=frozenset(), seq=0,
                       wr=(("idle",),) * WRITERS, rd=("idle",))
        view = tuple(tids(w) for w in wal)
        seen = {x for v in view for x in v}
        closed = self.closed(s)
        lost = sorted(closed - seen)
        if lost:
            return "recover", r, ("DUR", f"t{lost[0]} closed (visible) but lost")
        r = r._replace(hist=tuple(t._replace(status="closed" if t.tid in seen else
                                             ("lost" if t.status in ("run", "dead") else t.status)) for t in s.hist),
                       obs=s.obs | {(view, closed)})
        return "recover", r, None


# ---------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------


def atomic(view, hist):
    seen = {}
    for m, v in enumerate(view):
        for x in v:
            seen.setdefault(x, set()).add(m)
    for t in hist:
        if t.tid in seen and seen[t.tid] != set(t.wset):
            return f"t{t.tid} visible on {sorted(seen[t.tid])} of {sorted(t.wset)}"
    return None


@functools.lru_cache(maxsize=None)
def serializable(committed, obs, order):
    """committed: ((tid, wset, reads, before)...); order: per member, the
    committed tids in frame order. Strict: real time is respected."""
    ids = [c[0] for c in committed]
    info = {c[0]: c for c in committed}
    for perm in itertools.permutations(ids):
        pos = {x: i for i, x in enumerate(perm)}
        ok = True
        for m in range(N):
            seq = [x for x in perm if m in info[x][1]]
            if tuple(seq) != order[m]:
                ok = False
                break
        if not ok:
            continue
        for tid, wset, reads, before in committed:
            for b in before:
                if b in pos and pos[b] > pos[tid]:
                    ok = False
            for m, frames in reads:
                if tuple(x for x in perm[:pos[tid]] if m in info[x][1]) != frames:
                    ok = False
            if not ok:
                break
        if not ok:
            continue
        for view, before in obs:
            vis = {x for v in view for x in v}
            if not before <= vis:
                ok = False
                break
            k = len(vis)
            if set(perm[:k]) != vis:
                ok = False
                break
        if ok:
            return None
    return "no serial order explains the reads, frames and observations"


def check(s, model):
    for view, _ in s.obs:
        a = atomic(view, s.hist)
        if a:
            return "ATOM", a
    # Committed: closed, or published on every write member (published
    # frames are synced, so such a commit is decided even before it closes).
    pub = lambda t: all(t.tid in tids(s.wal[m][:s.mx[m]]) for m in t.wset)
    committed = tuple(sorted((t.tid, frozenset(t.wset), t.reads, frozenset(t.before)) for t in s.hist
                             if t.status == "closed" or (t.status in ("run", "dead") and pub(t))))
    cids = {c[0] for c in committed}
    order = tuple(tuple(x for x in tids(s.wal[m][:s.mx[m]]) if x in cids) for m in range(N))
    obs = frozenset((v, b & frozenset(cids)) for v, b in s.obs)
    for v, _ in obs:
        if {x for vv in v for x in vv} - cids:
            return "SER", "an observation shows a transaction that is not committed"
    r = serializable(committed, obs, order)
    return ("SER", r) if r else None


def search(model, limit=4_000_000):
    start = model.init()
    parent = {start: None}
    queue = collections.deque([start])
    checked = set()
    while queue:
        s = queue.popleft()
        for action, t, bad in model.next(s):
            if not bad and t is not None:
                key = (t.hist, t.obs, t.wal, t.mx)
                if key not in checked:
                    checked.add(key)
                    bad = check(t, model)
            if bad:
                path = [action]
                x = s
                while parent[x] is not None:
                    x, a = parent[x]
                    path.append(a)
                return {"states": len(parent), "violation": f"{bad[0]}: {bad[1]}", "trace": path[::-1]}
            if t is not None and t not in parent:
                parent[t] = (s, action)
                if len(parent) > limit:
                    return {"states": len(parent), "violation": "state limit reached", "trace": []}
                queue.append(t)
    return {"states": len(parent), "violation": None, "trace": []}


def run(label, model, trace):
    t0 = time.time()
    r = search(model)
    status = "VIOLATION " + r["violation"] if r["violation"] else "ok"
    print(f"{label:58} states={r['states']:>9} {time.time() - t0:7.1f}s  {status}", flush=True)
    if trace and r["trace"]:
        for i, a in enumerate(r["trace"], 1):
            print(f"    {i:3} {a}")
    return r


MUTATIONS = ["early-release", "no-solo-window", "single-newest-recovery", "ne-rule", "no-death-check",
             "no-death-fence", "no-fence-on-rollback", "no-solo-discard", "no-truncate-on-failure",
             "ckpt-ignores-fence", "no-read-intent", "fence-wset-only", "grow-skip-cross", "solo-skip-any"]


# Scenario: (members, shapes, txns, reads, power[, grow]). Each is sized to
# finish in about two minutes; one kill and one crash are always allowed.
# grow: the set starts with m0 only and binds m1 at its first cross commit.
SCENARIOS = {
    "iso": (3, (2, 3, 4), 2, 2, True),     # read-write dependencies, write skew
    "fault": (3, (0, 4, 1), 2, 1, True),   # overlapping cross commits and a solo
    "torn4": (4, (0, 5), 2, 1, True),      # disjoint cross commits torn together
    "solo": (3, (7, 6, 1), 2, 1, True),    # solo commits on different members
    "solo3": (3, (2, 6, 7), 3, 1, False),  # a dead solo commit's leftovers, then more
    "one": (1, (7,), 2, 2, True),          # a one-member set: no page updates (#294)
    "grow": (2, (7, 0, 6), 2, 1, True, True),  # one member, then m1 bound by a cross commit
}
EXHAUSTIVE = ("iso", "fault", "torn4", "solo", "one", "grow")   # solo3 exceeds the state limit
# Directed traces for what the exhaustive scenarios are too small to reach:
# (scenario, trace file, mutation that the trace must catch).
REPLAYS = (("solo3", "solo-discard.trace", "no-solo-discard"),)


def scenario_model(mode, mut, sc):
    """The model for scenario sc; sets N."""
    global N
    N, shapes, txns, reads, power, *grow = SCENARIOS[sc]
    return MW(mode, mut, txns, 1, 1, power, tuple(SHAPES[i] for i in shapes), reads, bool(grow and grow[0]))


def job(args):
    """One model run in a worker process: (label, mode, mutations, scenario)."""
    label, mode, mut, sc, trace = args
    t0 = time.time()
    r = search(scenario_model(mode, mut, sc))
    return label, sc, r, time.time() - t0, trace


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=["declared", "occ", "occ-nolock", "si"])
    ap.add_argument("--mutation", default="")
    ap.add_argument("--scenario", choices=sorted(SCENARIOS))
    ap.add_argument("--txns", type=int, default=3)
    ap.add_argument("--kills", type=int, default=1)
    ap.add_argument("--crashes", type=int, default=1)
    ap.add_argument("--no-power", action="store_true")
    ap.add_argument("--shapes", default="", help="comma list of SHAPES indexes")
    ap.add_argument("--reads", type=int, default=2)
    ap.add_argument("--members", type=int, default=3)
    ap.add_argument("--jobs", type=int, default=3)
    ap.add_argument("--trace", action="store_true")
    ap.add_argument("--replay", help="file of action labels, one per line (with --mode, --scenario)")
    a = ap.parse_args()
    global N
    if a.mode:
        mut = set(filter(None, a.mutation.split(",")))
        if a.replay:
            labels = [x.strip() for x in open(a.replay) if x.strip()]
            n, bad = replay(scenario_model(a.mode, mut, a.scenario), labels)
            print(f"{a.mode} {a.mutation} [{a.scenario}] replay: {n}/{len(labels)} steps, {bad or 'ok'}")
            sys.exit(1 if bad else 0)
        if a.scenario:
            label, sc, r, dt, _ = job((a.mode + " " + a.mutation, a.mode, mut, a.scenario, a.trace))
            report(f"{label.strip()} [{sc}]", r, dt, a.trace)
        else:
            N = a.members
            shapes = tuple(SHAPES[int(i)] for i in a.shapes.split(",")) if a.shapes else SHAPES
            r = run(f"{a.mode} {a.mutation}".strip(),
                    MW(a.mode, mut, a.txns, a.kills, a.crashes, not a.no_power, shapes, a.reads), a.trace)
        sys.exit(1 if r["violation"] else 0)
    # Every scenario for the correct modes; the unsafe modes and each mutation
    # must be caught by at least one scenario.
    jobs = [(m, m, set(), sc, False) for m in ("declared", "occ") for sc in EXHAUSTIVE]
    jobs += [(m, m, set(), sc, False) for m in ("occ-nolock", "si") for sc in EXHAUSTIVE]
    jobs += [(f"occ {mu}", "occ", {mu}, sc, False) for mu in MUTATIONS for sc in EXHAUSTIVE]
    jobs += [(f"declared {mu}", "declared", {mu}, sc, False) for mu in ("no-read-intent", "fence-wset-only")
             for sc in EXHAUSTIVE]
    print(f"{len(jobs)} runs, {a.jobs} at a time", flush=True)
    results = collections.defaultdict(list)
    import multiprocessing
    with multiprocessing.Pool(a.jobs) as pool:
        for label, sc, r, dt, _ in pool.imap_unordered(job, jobs):
            report(f"{label} [{sc}]", r, dt, False)
            results[label].append((sc, r))
    here = __file__.rsplit("/", 1)[0] if "/" in __file__ else "."
    for sc, path, mu in REPLAYS:
        labels = [x.strip() for x in open(f"{here}/{path}") if x.strip()]
        for mode, mut in (("occ", set()), ("occ", {mu})):
            label = f"{mode} {' '.join(mut)}".strip()
            n, why = replay(scenario_model(mode, mut, sc), labels)
            r = {"states": n, "violation": why, "trace": []}
            report(f"{label} [{sc} replay {path}]", r, 0.0, False)
            results[label].append((f"{sc}-replay", r))
    bad = 0
    print()
    for label, rs in sorted(results.items()):
        caught = [sc for sc, r in rs if r["violation"] and r["violation"] != "state limit reached"]
        limit = [sc for sc, r in rs if r["violation"] == "state limit reached"]
        expect_ok = label in ("declared", "occ")
        good = (not caught and not limit) if expect_ok else bool(caught)
        bad += not good
        want = "no violation" if expect_ok else "a violation"
        print(f"{'PASS' if good else 'FAIL'} {label:34} expects {want:12} caught in {caught or '-'}"
              + (f" limit in {limit}" if limit else ""))
    sys.exit(1 if bad else 0)


def replay(model, labels):
    """Follow one trace (each label a transition's action text) and check
    every state. Returns (steps taken, violation or None)."""
    s = model.init()
    for i, want in enumerate(labels, 1):
        for action, t, bad in model.next(s):
            if action == want:
                break
        else:
            return i - 1, f"no transition '{want}'"
        bad = bad or (check(t, model) if t is not None else None)
        if bad:
            return i, f"{bad[0]}: {bad[1]}"
        s = t
    return len(labels), None


def report(label, r, dt, trace):
    status = "VIOLATION " + r["violation"] if r["violation"] else "ok"
    print(f"{label:58} states={r['states']:>9} {dt:7.1f}s  {status}", flush=True)
    if trace and r["trace"]:
        for i, x in enumerate(r["trace"], 1):
            print(f"    {i:3} {x}")


if __name__ == "__main__":
    main()
