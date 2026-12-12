#!/usr/bin/env python3
"""M2: explicit-state model of the standby (#367, Gate A A6).

For every source history of K envelopes drawn from {multi, soloX, soloY,
shrinkX, growX, reuse}, breadth-first search over every interleaving of the
applier, member checkpoints and a crash at any step (inside an apply, inside
recovery and inside redo, repeatedly).

The rules are those of src/replication_standby.zig (`Applier.open`,
`applyEnvelope`, `changeMembership`) and src/replication_sidecar.zig (the
apply record, segment pruning):

  files     a member file per (slot, incarnation): X (slot 0), YA (slot 1),
            and YB, which takes slot 1 after a `reuse` envelope (unbind YA,
            bind YB; P-R8: another incarnation, another file). Pages: m (the
            source's CWAL marker row, carried by the images), d (data), e (a
            page past the end that shrink removes and grow adds back). Each
            file is its database file plus its WAL (a list of commits).
  apply k   1. bootstrap entries: the new member's file, written whole;
            2. a membership change: the reader gate, then the map record of k;
            3. one CWAL transaction over the envelope's members, a WAL commit
               per member in slot order (a crash can tear it); main is
               touched when the membership changes and main has no page;
            4. the commit publishes k to readers (the window close); the gate
               is released;
            5. the apply record names k; segments it covers are deleted.
  recovery  exclusive open on the record's members; CWAL recovery ignores the
            source's markers on a replica (F2, revised); under the gate, redo
            the envelope after the record; readers attach; later envelopes
            are applied as usual.

Checks:
  R1  readers see exactly the source cut of the published k;
  R2  the published k never goes back, across crashes;
  R3  recovery never refuses, and every envelope redo needs is still stored;
  R8  an image of one incarnation is never written into another's file.

  ./m2_standby.py                # A6: K = 3, every mutation
  ./m2_standby.py --k 4          # Gate S S2 bound
"""
import argparse
import itertools
import sys
import time
from collections import deque

TYPES = ("multi", "soloX", "soloY", "shrinkX", "growX", "reuse")
FILES = ("X", "YA", "YB")

MUTATIONS = {
    "marker-recovery": "CWAL recovery rolls back the source's markers (H2, withdrawn)",
    "no-redo": "recovery does not redo stored envelopes",
    "readers-before-redo": "readers attach at the record before the redo of the next envelope",
    "record-before-commit": "the apply record is written before the commit",
    "prune-before-record": "segments are deleted when k is published, before the record",
    "no-incarnation-check": "after a membership change the connection keeps the old member files (no reopen)",
    "no-reader-pause": "a membership envelope is applied without the reader gate",
}


class Viol(Exception):
    pass


def cuts_of(history):
    """Per k: the source cut (membership and page contents) and envelope k."""
    txn = 0
    slot1 = "YA"
    state = {"X": {"m": (0, 0), "d": 0, "e": 0}, "YA": {"m": (0, 0), "d": 0, "e": None}}
    cuts = [({0: "X", 1: "YA"}, {f: dict(v) for f, v in state.items()})]
    envs = []
    for k, t in enumerate(history, 1):
        deltas = {}  # file -> {page: value}
        boot = None  # (file, image)

        def put(f, page, val):
            state[f][page] = val
            deltas.setdefault(f, {})[page] = val

        if t == "multi":
            txn += 1
            put("X", "m", (txn, 3))
            put(slot1, "m", (txn, 3))
            put("X", "d", k)
            put(slot1, "d", k)
        elif t == "soloX":
            put("X", "d", k)
        elif t == "soloY":
            put(slot1, "d", k)
        elif t == "shrinkX":
            put("X", "e", None)
        elif t == "growX":
            put("X", "e", k)
        elif t == "reuse":
            # Unbind YA and bind YB into slot 1: one multi-member commit on
            # main and YB; YB's whole image is its bootstrap entry.
            txn += 1
            slot1 = "YB"
            state["YB"] = {"m": (txn, 3), "d": -k, "e": None}
            boot = ("YB", dict(state["YB"]))
            put("X", "m", (txn, 3))
        members = {0: "X", 1: slot1}
        envs.append((members, deltas, boot))
        cuts.append((members, {f: dict(v) for f, v in state.items()}))
    return cuts, envs


def view(f):
    db, wal = f
    v = dict(db)
    for _, items in wal:
        v.update(items)
    return v


def frz(d):
    return tuple(sorted(d.items(), key=str))


class Run:
    def __init__(self, history, mutation=None, max_crashes=3):
        self.h = history
        self.mut = mutation
        self.max_crashes = max_crashes
        self.cuts, self.envs = cuts_of(history)
        self.K = len(history)

    def start(self):
        files = (frz(self.cuts[0][1]["X"]), (), frz(self.cuts[0][1]["YA"]), (), None, ())
        # (files, record, map_k, deleted, mode, published, maxpub, step, gate, crashes, att)
        #   mode: "run" | "closed" | "redo1" (the gated redo at open)
        #   step: None or (k, phase, done): phase "boot", "map", "commit", "publish", "record"
        #   att: the k whose membership the applier's connection has attached
        return (files, 0, 0, 0, "run", 0, 0, None, False, 0, 0)

    # files tuple: (X db, X wal, YA db, YA wal, YB db or None, YB wal)
    @staticmethod
    def fget(files, f):
        i = FILES.index(f) * 2
        return files[i], files[i + 1]

    @staticmethod
    def fset(files, f, db, wal):
        i = FILES.index(f) * 2
        l = list(files)
        l[i], l[i + 1] = db, wal
        return tuple(l)

    def members_at(self, k):
        return self.cuts[k][0]

    def check_readers(self, files, p, members=None):
        members = members or self.members_at(p)
        cut = self.cuts[p][1]
        for slot, f in members.items():
            db, wal = self.fget(files, f)
            if db is None:
                raise Viol(f"R1 readers at {p} find no file for slot {slot} ({f})")
            got = view((db, wal))
            want = cut[f] if self.members_at(p)[slot] == f else None
            if want is None:
                raise Viol(f"R1 readers at {p} resolve slot {slot} to {f}, the cut has {self.members_at(p)[slot]}")
            for page, val in want.items():
                if got.get(page) != val:
                    raise Viol(f"R1 readers at {p} see {f}.{page}={got.get(page)}, cut has {val}")

    def commit_order(self, k, files, att):
        """The envelope's WAL commits: (target file, items), slot order."""
        members, deltas, boot = self.envs[k - 1]
        prev = self.members_at(k - 1)
        changed = members != prev
        out = []
        for slot in sorted(members):
            f = members[slot]
            if f not in deltas:
                if slot == 0 and changed:
                    out.append(("X", ()))  # touch main
                continue
            # The connection routes slot s to the file it has attached.
            target = self.members_at(att)[slot]
            if target != f:
                raise Viol(f"R8 envelope {k}: slot {slot} image of {f} written into {target}")
            out.append((target, frz(deltas[f])))
        return out

    def successors(self, st):
        files, rec, map_k, deleted, mode, pub, maxpub, step, gate, crashes, att = st
        out = []

        def emit(label, **kw):
            d = dict(files=files, rec=rec, map_k=map_k, deleted=deleted, mode=mode, pub=pub,
                     maxpub=maxpub, step=step, gate=gate, crashes=crashes, att=att)
            d.update(kw)
            out.append((label, (d["files"], d["rec"], d["map_k"], d["deleted"], d["mode"], d["pub"],
                                d["maxpub"], d["step"], d["gate"], d["crashes"], d["att"])))

        if mode == "closed":
            out.extend(self.recover(st))
            return out

        if crashes < self.max_crashes:
            emit("crash", mode="closed", pub=0, step=None, gate=False, crashes=crashes + 1)

        # Checkpoints, never inside a CWAL transaction.
        if step is None or step[1] != "commit" or step[2] == 0:
            for f in FILES:
                db, wal = self.fget(files, f)
                if db is not None and wal:
                    emit(f"ckpt-{f}", files=self.fset(files, f, frz(view((db, wal))), ()))

        if step is None:
            k = rec + 1
            if k <= self.K:
                if k <= deleted:
                    raise Viol(f"R3 envelope {k} is needed but deleted")
                emit(f"apply-{k}" if mode == "run" else f"redo-{k}", step=(k, "boot", 0))
            elif mode == "redo1":
                emit("redo-none", mode="run", gate=False, **self.publish(files, rec, maxpub))
            return out

        k, phase, done = step
        members, deltas, boot = self.envs[k - 1]
        changed = members != self.members_at(k - 1)
        if phase == "boot":
            nf = files
            if boot is not None and map_k < k:
                f, image = boot
                nf = self.fset(nf, f, frz(image), ())
            nxt = (k, "map", 0)
            if self.mut == "record-before-commit":
                emit(f"record-{k}-early", files=nf, rec=k, step=nxt)
            else:
                emit(f"boot-{k}", files=nf, step=nxt)
        elif phase == "map":
            g = gate
            if changed and self.mut != "no-reader-pause":
                g = True
            if changed and self.mut == "no-reader-pause" and mode == "run":
                # A reader resolves the new members before the commit.
                self.check_readers(files, pub, members)
            # The connection reopens on the cut's members.
            a2 = k if changed and self.mut != "no-incarnation-check" else att
            emit(f"map-{k}", map_k=max(map_k, k) if changed else map_k, gate=g, step=(k, "commit", 0), att=a2)
        elif phase == "commit":
            order = self.commit_order(k, files, att)
            if done < len(order):
                f, items = order[done]
                db, wal = self.fget(files, f)
                emit(f"commit-{k}-{f}", files=self.fset(files, f, db, wal + ((k, items),)), step=(k, "commit", done + 1))
            else:
                emit(f"publish-{k}", step=(k, "record", 0),
                     gate=False if mode == "run" else gate,
                     mode="run" if mode == "redo1" else mode,
                     **self.publish(files, k, maxpub,
                                    deleted=k if self.mut == "prune-before-record" else deleted))
        elif phase == "record":
            emit(f"record-{k}", rec=k, deleted=max(deleted, k), step=None, gate=False)
        return out

    def publish(self, files, k, maxpub, deleted=None):
        if k < maxpub:
            raise Viol(f"R2 published {k} after {maxpub}")
        self.check_readers(files, k)
        d = dict(pub=k, maxpub=max(maxpub, k))
        if deleted is not None:
            d["deleted"] = deleted
        return d

    def recover(self, st):
        files, rec, map_k, deleted, mode, pub, maxpub, step, gate, crashes, att = st
        out = []
        nf = files
        if self.mut == "marker-recovery":
            # CWAL recover with the source's markers: roll back a torn
            # newest commit on the members that have it.
            mem = list(self.members_at(rec).values())
            marks = {f: view(self.fget(files, f)).get("m", (0, 0)) for f in mem}
            newest = max(marks.values())
            if newest[0] and any(marks[f] != newest for f in mem):
                for f in mem:
                    if marks[f] != newest:
                        continue
                    db, wal = self.fget(nf, f)
                    idx = max((i for i, (_, items) in enumerate(wal) if "m" in dict(items)), default=None)
                    if idx is None:
                        raise Viol(f"R3 recovery refused: {f}'s torn commit (marker {newest}) is checkpointed")
                    nf = self.fset(nf, f, db, wal[:idx])
        base = (nf, rec, map_k, deleted)
        if self.mut == "no-redo":
            d = self.publish(nf, rec, maxpub)
            out.append(("open", base + ("run", d["pub"], d["maxpub"], None, False, crashes, rec)))
            # No redo: the next apply starts after the record, as usual.
            return out
        if self.mut == "readers-before-redo":
            d = self.publish(nf, rec, maxpub)
            out.append(("open", base + ("redo1", d["pub"], d["maxpub"], None, True, crashes, rec)))
            return out
        out.append(("open", base + ("redo1", 0, maxpub, None, True, crashes, rec)))
        return out

    def search(self, trace=False):
        s0 = self.start()
        seen = {s0: None}
        q = deque([s0])
        try:
            while q:
                st = q.popleft()
                for label, s2 in self.successors(st):
                    if s2 not in seen:
                        seen[s2] = (st, label)
                        q.append(s2)
        except Viol as v:
            tr = []
            cur = st
            while seen.get(cur):
                prev, lab = seen[cur]
                tr.append(lab)
                cur = prev
            return len(seen), str(v), list(reversed(tr))
        return len(seen), None, None


def histories(K):
    for h in itertools.product(TYPES, repeat=K):
        if h.count("reuse") > 1:
            continue
        yield h


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--k", type=int, default=3, help="envelopes per history (A6: 3, S2: 4)")
    ap.add_argument("--case", action="append", help="none or a mutation (repeatable)")
    ap.add_argument("--trace", action="store_true")
    a = ap.parse_args()
    failed = 0
    for mutation in ["none"] + list(MUTATIONS):
        if a.case and mutation not in a.case:
            continue
        t0 = time.time()
        total = nh = nviol = 0
        first = None
        for h in histories(a.k):
            n, viol, tr = Run(h, None if mutation == "none" else mutation).search()
            total += n
            nh += 1
            if viol:
                nviol += 1
                first = first or (h, viol, tr)
                if mutation != "none":
                    break  # caught
        dt = time.time() - t0
        if mutation == "none":
            verdict = "ok" if not first else f"VIOLATION in {nviol}/{nh} histories"
            failed += bool(first)
        else:
            verdict = "caught" if first else "NOT CAUGHT"
            failed += not first
        print(f"M2 {mutation:22} histories={nh:4} states={total:9} {dt:7.1f}s {verdict}" +
              (f": {first[0]}: {first[1]}" if first else ""), flush=True)
        if first and a.trace:
            print("    trace:", " -> ".join(first[2]), flush=True)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
