#!/usr/bin/env python3
"""M2: explicit-state model of the standby (design note 7, M; feasibility B8).

For every source history of K envelopes drawn from {multi, soloX, soloY,
shrinkX, growX, reuse}, breadth-first search over every interleaving of the
applier, member checkpoints, the lazy apply record, envelope deletion and a
crash at any step, including inside recovery and redo (repeatedly).

Standby files: X (slot 0, main) and the slot-1 owner (YA, then YB after a
`reuse` envelope: unbind YA, bind YB into slot 1). Each file has pages:
  m  the CWAL marker row (txn, mask) - the source's, carried by the images;
  d  data;
  e  a page past the end that shrink removes and grow adds back;
  o  (X only) slot 1's owner: the membership the next open reads.
A file is its database file plus its WAL (a list of apply commits, each the
set of page images it wrote). A checkpoint moves the WAL into the file.

Applier (normal operation, envelope k = applied + 1): one commit per member
in slot order (a crash can fall between them), publish k with the window
close (readers see cut k), optionally write the apply record later.

Recovery (exclusive open):
  1. CWAL `recover` over the files X's `o` page names: the newest marker txn;
     torn if a member of its mask lacks it; then, on each member that has it,
     drop the last WAL commit that wrote the marker page, refused
     (ProtocolViolation) if that commit is no longer in the WAL
     (checkpointed). Replica variant: this step is skipped.
  2. redo every stored envelope in (record, L], same path, no readers;
  3. write the record, publish L, readers attach.

Checks:
  R1  whatever readers can see is the source cut of the published k;
  R2  published k never goes back (across crashes), never repeats a cut
      with other content;
  R3  recovery never refuses and ends at L;
  R8  an image of slot 1 from an envelope before the reuse is never written
      into YB, nor YB's into YA.
"""
import itertools
import sys
from collections import deque

TYPES = ("multi", "soloX", "soloY", "shrinkX", "growX", "reuse")
MAX_CRASHES = 3   # redo interrupted up to three times

MUTATIONS = {
    "none": "the design as written (CWAL recover with source markers)",
    "replica-recover": "proposed: replica recovery skips the marker rollback",
    # Mutations of the proposed design (replica recovery):
    "no-redo": "recovery does not redo stored envelopes",
    "readers-before-redo": "readers attach (record published) before redo",
    "delete-past-record": "envelopes deleted up to the published k, not the record",
    "reuse-no-gen-check": "slot 1 images go to the current owner, not the envelope's",
}


def cuts_of(history):
    """Source cut content per k: {file: {page: value}} and envelope images."""
    txn = 0
    owner = "YA"
    state = {
        "X": {"m": (0, 0), "d": 0, "e": 0, "o": "YA"},
        "YA": {"m": (0, 0), "d": 0, "e": None},
        "YB": None,
    }
    cuts = [{f: (dict(v) if v is not None else None) for f, v in state.items()}]
    envs = []
    for k, t in enumerate(history, 1):
        img = {}  # (slot, file) -> {page: value}

        def put(slot, f, page, val):
            state[f][page] = val
            img.setdefault((slot, f), {})[page] = val

        if t == "multi":
            txn += 1
            put(0, "X", "m", (txn, 3))
            put(1, owner, "m", (txn, 3))
            put(0, "X", "d", k)
            put(1, owner, "d", k)
        elif t == "soloX":
            put(0, "X", "d", k)
        elif t == "soloY":
            put(1, owner, "d", k)
        elif t == "shrinkX":
            put(0, "X", "e", None)
        elif t == "growX":
            put(0, "X", "e", k)
        elif t == "reuse":
            # Unbind YA, bind YB into slot 1: one multi-member commit on X and
            # YB (CWAL markers), YB's whole image is its bootstrap.
            owner = "YB"
            state["YB"] = {"m": (0, 0), "d": 0, "e": None}
            txn += 1
            put(0, "X", "o", "YB")
            put(0, "X", "m", (txn, 3))
            for p, v in (("m", (txn, 3)), ("d", -k), ("e", None)):
                put(1, "YB", p, v)
        envs.append(img)
        cuts.append({f: (dict(v) if v is not None else None) for f, v in state.items()})
    return cuts, envs


class Viol(Exception):
    pass


def view(fstate):
    db, wal = fstate
    v = dict(db)
    for commit in wal:
        v.update(commit[1])
    return v


def run(history, mutation):
    cuts, envs = cuts_of(history)
    K = len(history)
    files0 = {
        "X": (tuple(sorted(cuts[0]["X"].items(), key=str)), ()),
        "YA": (tuple(sorted(cuts[0]["YA"].items(), key=str)), ()),
        "YB": ((), ()),
    }

    def fz(files):
        return tuple((f, files[f][0], files[f][1]) for f in ("X", "YA", "YB"))

    def unfz(t):
        return {f: (db, wal) for f, db, wal in t}

    # state: (files, record, deleted_upto, mode, published, maxpub, step)
    #   mode: "normal" | "rec" (needs recover) | "redo" | "final"
    #   step: in normal/redo: (k, members done) of an apply in progress or None
    start = (fz(files0), 0, 0, "normal", 0, 0, None, 0)

    def owner_file(files):
        v = view(files["X"])
        return v.get("o", "YA")

    def apply_member(files, k, slot, f_env, mutation):
        """Write envelope k's images for (slot, file) as one WAL commit."""
        f = f_env
        if mutation == "reuse-no-gen-check" and slot == 1:
            f = owner_file(files)
        imgs = envs[k - 1][(slot, f_env)]
        if f != f_env:
            raise_if = (f == "YB" and f_env == "YA") or (f == "YA" and f_env == "YB")
            if raise_if:
                raise Viol(f"R8 envelope {k}: slot 1 image of {f_env} written into {f}")
        db, wal = files[f]
        files = dict(files)
        files[f] = (db, wal + ((k, tuple(sorted(imgs.items(), key=str))),))
        return files

    def members_of(k):
        return sorted(envs[k - 1].keys())

    def check_readers(files, p):
        cut = cuts[p]
        for f in ("X", "YA", "YB"):
            want = cut[f]
            if want is None:
                continue
            # A file still in the set at cut p (YA after reuse is detached).
            if f == "YA" and cut["X"]["o"] != "YA":
                continue
            got = view(files[f])
            for page, val in want.items():
                if got.get(page) != val:
                    raise Viol(f"R1 readers at published {p} see {f}.{page}={got.get(page)}, cut has {val}")

    def wal_dict(files):
        return {f: (db if isinstance(db, dict) else dict(db), wal) for f, (db, wal) in files.items()}

    def successors(st):
        filesz, rec, deleted, mode, pub, maxpub, step, crashes = st
        files = unfz(filesz)
        files = {f: (dict(db), wal) for f, (db, wal) in files.items()}
        out = []

        def emit(label, files2, rec2=rec, deleted2=deleted, mode2=mode, pub2=pub, maxpub2=maxpub, step2=step, crashes2=crashes):
            ff = {f: (tuple(sorted(db.items(), key=str)), wal) for f, (db, wal) in files2.items()}
            out.append((label, (fz(ff), rec2, deleted2, mode2, pub2, maxpub2, step2, crashes2)))

        # Crash: anywhere, any time.
        if mode != "rec" and crashes < MAX_CRASHES:
            emit("crash", files, mode2="rec", pub2=0, step2=None, crashes2=crashes + 1)

        # Checkpoint any member, only between apply commits (the CWAL writer
        # checkpoints between commits, never inside one), in normal
        # operation or during redo.
        between = step is None or step[1] == 0 or step[1] == len(members_of(step[0]))
        for f in ("X", "YA", "YB"):
            db, wal = files[f]
            if wal and mode in ("normal", "redo") and between:
                v = view(files[f])
                f2 = dict(files)
                f2[f] = (v, ())
                emit(f"ckpt-{f}", f2)

        if mode == "normal":
            if step is None:
                k = pub + 1
                if k <= K:
                    if k <= deleted:
                        raise Viol(f"needs envelope {k}, deleted")
                    emit(f"begin-apply-{k}", files, step2=(k, 0))
                if rec < pub:
                    emit("record", files, rec2=pub)
                lim = pub if mutation == "delete-past-record" else rec
                if deleted < lim:
                    emit("delete-envelopes", files, deleted2=lim)
            else:
                k, done = step
                mems = members_of(k)
                if done < len(mems):
                    slot, f = mems[done]
                    f2 = apply_member(files, k, slot, f, mutation)
                    emit(f"apply-{k}-{f}", f2, step2=(k, done + 1))
                else:
                    if k <= maxpub:
                        raise Viol(f"R2 published {k} again after {maxpub}")
                    check_readers(files, k)
                    emit(f"publish-{k}", files, pub2=k, maxpub2=max(maxpub, k), step2=None)
        elif mode == "rec":
            # CWAL recover, atomic here (its truncations are durable before
            # -shm is unlinked; a crash inside leaves it to run again).
            f2 = dict(files)
            # The marker rollback runs only in the design as written; every
            # mutation is applied to the proposed replica recovery.
            if mutation == "none":
                owner = owner_file(files)
                mem = ["X", owner]
                marks = {f: view(files[f]).get("m", (0, 0)) for f in mem}
                newest = max(marks.values())
                torn = newest[0] != 0 and any(marks[f] != newest for f in mem)
                if torn:
                    for f in mem:
                        if marks[f] != newest:
                            continue
                        db, wal = files[f]
                        # The last commit that wrote the marker page.
                        idx = None
                        for i in range(len(wal) - 1, -1, -1):
                            if "m" in dict(wal[i][1]):
                                idx = i
                                break
                        if idx is None or idx != len(wal) - 1 and False:
                            raise Viol(f"R3 recovery refused: {f}'s torn commit (marker {newest}) is checkpointed")
                        f2[f] = (db, wal[:idx])
            if mutation == "no-redo":
                emit("recover", f2, mode2="final", step2=None)
            elif mutation == "readers-before-redo":
                check_readers(f2, rec)
                emit("recover", f2, mode2="redo", pub2=rec, step2=(rec + 1, 0) if rec < K else None)
            else:
                emit("recover", f2, mode2="redo", step2=(rec + 1, 0) if rec < K else None)
        elif mode == "redo":
            if step is None:
                emit("redo-done", files, mode2="final")
            else:
                k, done = step
                if k <= deleted:
                    raise Viol(f"R3 redo needs envelope {k}, already deleted (record {rec})")
                mems = members_of(k)
                if done < len(mems):
                    slot, f = mems[done]
                    f2 = apply_member(files, k, slot, f, mutation)
                    emit(f"redo-{k}-{f}", f2, step2=(k, done + 1))
                else:
                    emit(f"redo-next-{k}", files, step2=(k + 1, 0) if k < K else None)
        elif mode == "final":
            L = K
            target = L if mutation != "no-redo" else rec
            if target < maxpub:
                raise Viol(f"R2 recovery publishes {target} after {maxpub} was published")
            check_readers(files, target)
            emit("open", files, rec2=target, mode2="normal", pub2=target, maxpub2=max(maxpub, target), step2=None)
        return out

    seen = {start: None}
    q = deque([start])
    try:
        while q:
            st = q.popleft()
            for label, s2 in successors(st):
                if s2 not in seen:
                    seen[s2] = (st, label)
                    q.append(s2)
    except Viol as v:
        trace = []
        cur = st
        while seen.get(cur):
            prev, lab = seen[cur]
            trace.append(lab)
            cur = prev
        return len(seen), str(v), list(reversed(trace))
    return len(seen), None, None


def histories(K):
    for h in itertools.product(TYPES, repeat=K):
        if h.count("reuse") > 1:
            continue
        yield h


def main():
    K = int(sys.argv[1]) if len(sys.argv) > 1 and sys.argv[1].isdigit() else 3
    verbose = "-v" in sys.argv
    for mutation in MUTATIONS:
        total = 0
        first = None
        nviol = 0
        nh = 0
        for h in histories(K):
            n, viol, trace = run(h, mutation)
            total += n
            nh += 1
            if viol:
                nviol += 1
                if first is None:
                    first = (h, viol, trace)
        status = "ok" if first is None else f"VIOLATION in {nviol}/{nh} histories"
        print(f"M2 {mutation:20} histories={nh} states={total:8} {status}")
        if first and verbose:
            h, viol, trace = first
            print(f"    history={h}: {viol}")
            print("    trace:", " -> ".join(trace))


if __name__ == "__main__":
    main()
