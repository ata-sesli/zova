#!/usr/bin/env python3
"""M1: explicit-state model of the replication source (design note 7, M).

Breadth-first search over every interleaving of a writer, a producer that can
die and restart, checkpoints, last close and reopen (with CWAL recovery's -shm
rebuild), on two members. Optionally one incompatible process (H10) that
checkpoints and deletes a member's WAL without the gate.

What is modelled (abstracted from engine/repl.zig and SQLite's WAL):
  WAL file      per member: generation id g of its header (0 = no header),
                frames (commit ids), backfill count. A restart rewinds the
                WAL to a new header id; the frames stay in the file until
                overwritten but are no longer part of the live WAL.
  wal-index     header (gen, mx) per member. After a restart it names the new
                generation with mx 0 while the file still holds the old
                header (the next frame write rewrites it). Recovery's -shm
                rebuild reads the file instead: zero header if the file is
                empty, else the file's generation and frames.
  first frame   into an empty or absent file: a fresh generation id ("random
                salts"); after a restart: the restart's id.
  slot          generation adopted by the copier, copied, seen (highest mx
                any hook saw), seal (kind, gen, mx), empty (last abandoned
                empty generation); invalid flag (durable).
  gate          restart/truncate: allowed iff the live generation is fully
                copied (then sealed), or invalid, or (policy invalidate, at the
                limit) after the invalidation is recorded.
  last close    checkpoints and deletes the WAL iff fully copied (sealed
                delete); otherwise the WAL is kept (NO_CKPT_ON_CLOSE).
  producer      takes a cut (a consistent per-member header: members inside an
                open multi-member window use the saved header) and copies each
                member's frames up to the cut under copyTo's rules.

Checks:
  S1   no silent loss: a frame leaves the live WAL (restart, delete) only if
       it was copied, or after the invalidation record.
  S2   every cut contains each multi-member commit on all of its members or
       on none.
  S3   copied history per member is exactly the committed frame sequence
       (prefix) and positions never go back.
  FI   no false invalidation: the correct protocol invalidates only at the
       copy-lag limit or after an incompatible (ungated) change.
"""
import sys
from collections import deque

LIMIT = 3          # copy-lag limit in frames (policy invalidate)
MAX_COMMITS = 4    # commits in a run
MAX_GENS = 6       # cap on generation ids (state bound)

MUTATIONS = {
    "none": "the protocol as prototyped",
    "no-gate": "restart without the gate",
    "no-close-rule": "last close deletes the WAL without the copy check",
    "inval-after": "invalidation recorded after the restart instead of before",
    "salt-chain": "old rule: new generation only after a seal (no empty/resume rules)",
    "stale-seal": "a seal counts after frames past it were seen (with H10 and post-observe)",
    "no-revert-resume": "post-observe without resuming a sealed generation the WAL reverted to (with H10)",
    "no-seen": "empty-generation rule without the seen watermark (with H10 process)",
    "no-window": "cut ignores open multi-member windows",
    "no-ckpt-copy": "RESTART checkpoint does not copy first (expect only refusals, no violation)",
}


class Viol(Exception):
    pass


def run(mutation, h10=False, policy="invalidate", post_observe=False, verbose=False):
    m_ids = (0, 1)
    # State is a tuple for hashing; helpers convert.
    # member: (file_gen, frames(tuple), backfill, hdr_gen, hdr_mx)
    # slot: (gen, copied, seen, seal_kind, seal_gen, seal_mx, empty_gen)
    # global: (members, slots, invalid, inval_ok, next_gen, commits, window,
    #          saved(hdr per member), producer_alive, history(tuple per member),
    #          ungated_done)
    def init():
        members = tuple((0, (), 0, 0, 0) for _ in m_ids)
        slots = tuple((0, 0, 0, 0, 0, 0, -1) for _ in m_ids)
        return (members, slots, False, False, 1, 0, None, None, True, tuple(() for _ in m_ids), False, tuple(() for _ in m_ids))

    def live_frames(mem):
        fg, fr, bf, hg, hm = mem
        return fr[:hm] if hg == fg else ()

    def copy_to(st, m, gen, mx):
        """copyTo under the slot lock. Returns new state, raises Viol on S1/S3."""
        members, slots, invalid, inval_ok, ng, commits, window, saved, prod, hist, ung, comm = st
        if invalid:
            return st
        sg, cp, seen, sk, sgn, smx, eg = slots[m]
        mem = members[m]
        hist = list(hist)
        # H10 mitigation (with post_observe): the live WAL went back to the
        # sealed generation (a crash-reopen rebuilt the header from the
        # file) while the slot saw nothing in its newer generation: resume
        # the sealed generation at its seal, whatever mx the caller passes.
        revert = (post_observe and mutation != "no-revert-resume" and gen != sg
                  and sk and sgn == gen and cp == 0 and seen == 0)
        if gen != sg:
            if not revert and sk and sgn == gen and mx <= smx:
                return st
            if not revert and mx == 0 and eg == gen:
                return st
            # A seal counts only while nothing past it was seen in its
            # generation (a crash-reopen can resume a sealed generation).
            sealed = sk and sgn == sg and smx == cp and (seen <= smx or mutation == "stale-seal")
            empty = cp == 0 and (seen == 0 or mutation == "no-seen")
            resumed = empty and sk and sgn == gen and (mx > smx or revert)
            if mutation == "salt-chain":
                ok = sealed or (sg == 0 and cp == 0)
                resumed = False
            else:
                ok = sealed or empty
            if not ok:
                slots = list(slots)
                return (members, tuple(slots), True, inval_ok or ung, ng, commits, window, saved, prod, tuple(hist), ung, comm), "discontinuity"
            base = smx if resumed else 0
            neg = sg if (empty and not resumed) else eg
            nsk = 0 if resumed else sk
            slots = list(slots)
            slots[m] = (gen, base, base, nsk, sgn, smx, neg)
            st = (members, tuple(slots), invalid, inval_ok, ng, commits, window, saved, prod, tuple(hist), ung, comm)
            sg, cp, seen, sk, sgn, smx, eg = slots[m]
        elif mx < cp:
            return (members, slots, True, inval_ok or ung, ng, commits, window, saved, prod, tuple(hist), ung, comm), "shrink"
        elif sk and sgn == gen and mx > smx:
            slots = list(slots)
            slots[m] = (sg, cp, seen, 0, sgn, smx, eg)
            st = (members, tuple(slots), invalid, inval_ok, ng, commits, window, saved, prod, tuple(hist), ung, comm)
        if mx <= cp:
            return st
        # Read frames cp+1..mx of generation gen from the file.
        fg, fr, bf, hg, hm = mem
        if fg != gen or len(fr) < mx:
            # The file no longer holds them: copyTo reads garbage salts.
            return (members, slots, True, inval_ok or ung, ng, commits, window, saved, prod, tuple(hist), ung, comm), "frame-salt"
        hist[m] = hist[m] + fr[cp:mx]
        slots = list(slots)
        sg, cp0, seen, sk, sgn, smx, eg = slots[m]
        slots[m] = (sg, mx, max(seen, mx), sk, sgn, smx, eg)
        return (members, tuple(slots), invalid, inval_ok, ng, commits, window, saved, prod, tuple(hist), ung, comm)

    def norm(x):
        return x[0] if isinstance(x, tuple) and len(x) == 2 and isinstance(x[1], str) else x

    def observe(slots, m, gen, mx):
        sg, cp, seen, sk, sgn, smx, eg = slots[m]
        if sg == gen and mx > seen:
            slots = list(slots)
            slots[m] = (sg, cp, mx, sk, sgn, smx, eg)
            return tuple(slots)
        return slots

    def check_loss(st, m, lost, why):
        """Frames `lost` leave the live WAL now."""
        members, slots, invalid, inval_ok, ng, commits, window, saved, prod, hist, ung, comm = st
        if invalid:
            return
        copied = hist[m]
        for f in lost:
            if f not in copied:
                raise Viol(f"S1 silent loss: member {m} frame {f} by {why}, invalid={invalid}")

    def gate(st, m):
        """Restart/truncate request on member m. Returns (allowed, state)."""
        members, slots, invalid, inval_ok, ng, commits, window, saved, prod, hist, ung, comm = st
        mem = members[m]
        fg, fr, bf, hg, hm = mem
        if mutation == "no-gate" or invalid:
            return True, st
        sg, cp, seen, sk, sgn, smx, eg = slots[m]
        if sg != hg:
            r = copy_to(st, m, hg, 0)
            if isinstance(r, tuple) and len(r) == 2 and isinstance(r[1], str):
                return True, r[0]
            st = r
            members, slots, invalid, inval_ok, ng, commits, window, saved, prod, hist, ung, comm = st
        slots = observe(slots, m, hg, hm)
        sg, cp, seen, sk, sgn, smx, eg = slots[m]
        if sg == hg and hm == cp:
            slots = list(slots)
            slots[m] = (sg, cp, seen, 1, sg, cp, eg)
            return True, (members, tuple(slots), invalid, inval_ok, ng, commits, window, saved, prod, hist, ung, comm)
        lag = hm - cp if sg == hg else hm
        if policy == "invalidate" and lag >= LIMIT:
            if mutation == "inval-after":
                return True, ("after", (members, slots, invalid, True, ng, commits, window, saved, prod, hist, ung, comm))
            return True, (members, slots, True, True, ng, commits, window, saved, prod, hist, ung, comm)
        return False, (members, slots, invalid, inval_ok, ng, commits, window, saved, prod, hist, ung, comm)

    def restart(st, m, truncate):
        allowed, st2 = gate(st, m)
        after = False
        if isinstance(st2, tuple) and len(st2) == 2 and st2[0] == "after":
            after, st2 = True, st2[1]
        if not allowed:
            return None
        members, slots, invalid, inval_ok, ng, commits, window, saved, prod, hist, ung, comm = st2
        fg, fr, bf, hg, hm = members[m]
        lost = live_frames(members[m])
        check_loss(st2, m, lost, "restart")
        if ng > MAX_GENS:
            return None
        members = list(members)
        if truncate:
            members[m] = (0, (), 0, ng, 0)
        else:
            members[m] = (fg, fr, 0, ng, 0)  # file keeps old header and frames
        st3 = (tuple(members), slots, invalid or after, inval_ok, ng + 1, commits, window, saved, prod, hist, ung, comm)
        return st3

    def write_frame(st, m, cid):
        members, slots, invalid, inval_ok, ng, commits, window, saved, prod, hist, ung, comm = st
        fg, fr, bf, hg, hm = members[m]
        # writeBlocked: adopt a generation the slot has not seen, observe.
        if not invalid and slots[m][0] != hg:
            r = norm(copy_to(st, m, hg, 0))
            st = r
            members, slots, invalid, inval_ok, ng, commits, window, saved, prod, hist, ung, comm = st
        slots = observe(slots, m, hg, hm)
        st = (members, slots, invalid, inval_ok, ng, commits, window, saved, prod, hist, ung, comm)
        if hm and bf == hm:
            # walRestartLog: every frame backfilled, so the writer asks for
            # the (4,4) lock to restart; no copy happens on this path.
            r = restart(st, m, False)
            if r is not None:
                st = r
                members, slots, invalid, inval_ok, ng, commits, window, saved, prod, hist, ung, comm = st
                fg, fr, bf, hg, hm = members[m]
        live = fr[:hm] if hg == fg else ()
        if hm == 0:
            if hg == 0:
                if ng > MAX_GENS:
                    return None
                newg, ng = ng, ng + 1  # empty file: fresh random salts
            else:
                newg = hg  # restart header
            nf = (cid,)
        else:
            newg = hg
            nf = live + (cid,)
        members = list(members)
        members[m] = (newg, nf, bf if hm else 0, newg, len(nf))
        comm = list(comm)
        comm[m] = comm[m] + (cid,)
        comm = tuple(comm)
        st = (tuple(members), slots, invalid, inval_ok, ng, commits, window, saved, prod, hist, ung, comm)
        if post_observe and not invalid:
            # After the commit, under the write lock: adopt the generation
            # this commit created (a fresh WAL's salts), then record its mx,
            # so a later ungated delete is a discontinuity, not an empty WAL.
            if slots[m][0] != newg:
                st = norm(copy_to(st, m, newg, 0))
            l = list(st)
            l[1] = observe(l[1], m, newg, len(nf))
            st = tuple(l)
        return st

    def successors(st):
        members, slots, invalid, inval_ok, ng, commits, window, saved, prod, hist, ung, comm = st
        out = []
        if window is not None:
            # A multi-member commit in progress: write the next member.
            cid, todo = window
            m = todo[0]
            s2 = write_frame(st, m, cid)
            if s2 is not None:
                l = list(s2)
                rest = todo[1:]
                l[6] = (cid, rest) if rest else None
                l[7] = saved if rest else None
                out.append(("multi-write", tuple(l)))
        elif commits < MAX_COMMITS:
            for m in m_ids:
                s2 = write_frame(st, m, commits + 1)
                if s2 is not None:
                    l = list(s2)
                    l[5] = commits + 1
                    out.append((f"solo{m}", tuple(l)))
            # multi-member commit: open window (save headers), then write.
            l = list(st)
            l[5] = commits + 1
            l[6] = (commits + 1, m_ids)
            l[7] = tuple((mm[3], mm[4]) for mm in members)
            out.append(("multi-open", tuple(l)))
        if window is None:
            for m in m_ids:
                fg, fr, bf, hg, hm = members[m]
                if hm and bf < hm:
                    mm = list(members)
                    mm[m] = (fg, fr, hm, hg, hm)
                    l = list(st)
                    l[0] = tuple(mm)
                    out.append((f"passive{m}", tuple(l)))
                for trunc in (False, True):
                    if hm and bf == hm or (hm and mutation != "none"):
                        s1 = st
                        if mutation != "no-ckpt-copy" and prod is not None:
                            s1 = norm(copy_to(st, m, hg, hm))
                        mm = list(s1[0])
                        f0 = mm[m]
                        mm[m] = (f0[0], f0[1], f0[4], f0[3], f0[4])
                        s1 = (tuple(mm),) + s1[1:]
                        s3 = restart(s1, m, trunc)
                        if s3 is not None:
                            out.append((f"ckpt-{'trunc' if trunc else 'restart'}{m}", s3))
            # last close (no other handle: the producer is dead) and reopen.
            if not prod:
                s1 = st
                ok = True
                allow = []
                for m in m_ids:
                    fg, fr, bf, hg, hm = s1[0][m]
                    if s1[2] or mutation == "no-close-rule":
                        allow.append(True)
                        continue
                    sl = s1[1][m]
                    if sl[0] != hg:
                        s1 = norm(copy_to(s1, m, hg, 0))
                    sl = s1[1][m]
                    if not s1[2] and sl[0] == hg and hm == sl[1]:
                        sll = list(s1[1])
                        sll[m] = (sl[0], sl[1], sl[2], 2, sl[0], sl[1], sl[6])
                        s1 = (s1[0], tuple(sll)) + s1[2:]
                        allow.append(True)
                    else:
                        allow.append(s1[2])
                mm = list(s1[0])
                for m in m_ids:
                    fg, fr, bf, hg, hm = mm[m]
                    if allow[m]:
                        check_loss(s1, m, live_frames(mm[m]), "last close")
                        mm[m] = (0, (), 0, 0, 0)
                # reopen alone: CWAL recovery unlinks -shm; rebuild from file.
                for m in m_ids:
                    fg, fr, bf, hg, hm = mm[m]
                    if fg == 0 or not fr:
                        mm[m] = (fg, fr, 0, 0, 0) if not fr else mm[m]
                        if not fr:
                            mm[m] = (0, (), 0, 0, 0)
                    else:
                        mm[m] = (fg, fr, 0, fg, len(fr))
                out.append(("close-reopen", (tuple(mm),) + s1[1:]))
            # every handle crashes (no close rule runs); the next open recovers
            # alone and rebuilds -shm from the WAL file.
            mm = list(members)
            for m in m_ids:
                fg, fr, bf, hg, hm = mm[m]
                mm[m] = (fg, fr, 0, fg, len(fr)) if fr else (0, (), 0, 0, 0)
            if tuple(mm) != members:
                l = list(st)
                l[0] = tuple(mm)
                out.append(("crash-reopen", tuple(l)))
            # producer
            if prod:
                hdrs = [(mm[3], mm[4]) for mm in members]
                if mutation != "no-window" and saved is not None:
                    hdrs = list(saved)
                s1 = st
                for m in m_ids:
                    s1 = norm(copy_to(s1, m, hdrs[m][0], hdrs[m][1]))
                if s1 != st:
                    out.append(("produce", s1))
                l = list(st)
                l[8] = False
                out.append(("producer-dies", tuple(l)))
            else:
                l = list(st)
                l[8] = True
                out.append(("producer-starts", tuple(l)))
            if h10 and not ung:
                # An incompatible build opens member 0 standalone: checkpoints
                # and deletes its WAL with no gate (H10).
                fg, fr, bf, hg, hm = members[0]
                if hm:
                    mm = list(members)
                    mm[0] = (0, (), 0, 0, 0)
                    l = list(st)
                    l[0] = tuple(mm)
                    l[10] = True
                    out.append(("h10-delete", tuple(l)))
        elif window is not None and mutation == "no-window" and prod:
            pass
        # Producer may also cut while a window is open.
        if window is not None and prod:
            hdrs = [(mm[3], mm[4]) for mm in members]
            if mutation != "no-window" and saved is not None:
                # takeCut: a windowed member uses its saved header, or
                # (live generation, 0) when the live generation differs.
                hdrs = [sv if sv[0] == lv[0] else (lv[0], 0) for sv, lv in zip(saved, hdrs)]
            s1 = st
            for m in m_ids:
                s1 = norm(copy_to(s1, m, hdrs[m][0], hdrs[m][1]))
            if s1 != st:
                out.append(("produce-in-window", s1))
        return out

    def check_state(st, label):
        members, slots, invalid, inval_ok, ng, commits, window, saved, prod, hist, ung, comm = st
        # S3: copied history is the committed frame sequence's prefix.
        for m in m_ids:
            h = hist[m]
            if list(h) != sorted(h) or len(set(h)) != len(h):
                raise Viol(f"S3 history order member {m}: {h}")
            if not invalid and comm[m][:len(h)] != h:
                raise Viol(f"S3 history of member {m} {h} is not a prefix of its commits {comm[m]} (silent gap)")
        # S2: no cut-copied state with part of an open multi commit.
        if window is not None:
            cid, todo = window
            inh = [cid in hist[m] for m in m_ids]
            if any(inh) and not all(inh) and not invalid:
                # Only a violation if the partial commit was copied as part
                # of a cut while incomplete.
                raise Viol(f"S2 cut holds part of multi-member commit {cid}: {inh}")
        if invalid and not inval_ok and not ung and mutation not in ("salt-chain",):
            raise Viol(f"FI false invalidation via {label}")
        if invalid and not inval_ok and not ung and mutation == "salt-chain":
            raise Viol(f"FI false invalidation via {label} (salt-chain rule)")

    start = init()
    seen = {start: None}
    q = deque([start])
    n = 0
    try:
        while q:
            st = q.popleft()
            n += 1
            for label, s2 in successors(st):
                if isinstance(s2, tuple) and len(s2) == 2 and isinstance(s2[1], str):
                    s2 = s2[0]
                check_state(s2, label)
                if s2 not in seen:
                    seen[s2] = (st, label)
                    q.append(s2)
    except Viol as v:
        # Rebuild the trace.
        trace = [label]
        cur = st
        while seen.get(cur):
            prev, lab = seen[cur]
            trace.append(lab)
            cur = prev
        return n, str(v), list(reversed(trace))
    return n, None, None


def main():
    args = sys.argv[1:]
    results = []
    # (mutation, H10 process, observe after commit)
    cases = [("none", False, False), ("none", True, False), ("none", True, True)]
    cases += [(m, m in ("no-seen", "stale-seal", "no-revert-resume"), m in ("no-seen", "stale-seal", "no-revert-resume")) for m in MUTATIONS if m != "none"]
    cases += [("none", False, True)]
    only = [a.split("=", 1)[1] for a in args if a.startswith("--only=")]
    for mutation, h10, post in cases:
        tag = f"{mutation}{' +h10' if h10 else ''}{' +post-observe' if post else ''}"
        if only and tag not in only:
            continue
        n, viol, trace = run(mutation, h10=h10, post_observe=post)
        print(f"M1 {tag:32} states={n:7} {'VIOLATION: ' + viol if viol else 'ok'}")
        if viol and "-v" in args:
            print("    trace:", " -> ".join(trace))
        results.append((tag, n, viol))
    return results


if __name__ == "__main__":
    main()
