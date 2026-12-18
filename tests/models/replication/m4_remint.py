#!/usr/bin/env python3
"""M4: explicit-state model of a re-mint over outstanding prepares (#489).

Breadth-first search over every interleaving of a re-mint, a process kill
or a power loss at any step (also inside the writer open that recovers),
an I/O failure inside the call, and the handle's resolves and cuts.

The rules are those of src/database/cwal_set.zig (`remintHistory`,
`translateOut`, `translatePrepares`, `payOwedTranslation`) and of the state
store in src/cwal/repl_state.zig and src/cwal/repl_source.zig
(notes/zova-2.0-remint-prepares-489.md, section 3):

  prepare file  the identity it records for its store: an incarnation
                label (A for history H0's), Z (incarnation 0), or T (torn:
                no vote). A replacement is a synced temporary file renamed
                in place: the rename is volatile until the directory sync.
  state file    two slots; a store writes the other slot, then syncs it.
                A slot: (history, incarnation label or None while
                unstarted, invalidated). A load syncs a slot that is not
                durable yet (`loadDurable`).
  node state    the current history id, written then synced.
  re-mint       invalidate; translate each file out to Z (verified: its
                identity is the state's or Z); mint; restart; start (a
                fresh label); translate each file in.
  writer open   sync the state; start an unstarted history; translate every
                file at Z to the state's label (R-now); a file with another
                identity is a discontinuity.
  failure       an I/O failure in the call fails every later write of the
                call; the call translates back or on at once (`settle`) and,
                if that fails, the handle owes it before a resolve or a
                re-mint (M6).

Checks:
  V   no vote is lost: no file is ever torn;
  N   every completed writer open, settle or owed translation leaves every
      unresolved file at the state's label (R-now);
  D   no open finds a discontinuity: a file with another identity, or a
      node history that differs from a valid state's;
  R   a resolution never finds its unchanged store changed;
  C   a cut never carries an identity that is not the state's.

  ./m4_remint.py                              # A6/CI bounds: 2 files, 2 crashes, 1 fault, 2 re-mints
  ./m4_remint.py --files 3 --crashes 3 --faults 2   # S2 bounds
  ./m4_remint.py --trace                      # the shortest trace to each violation
"""
import argparse
import sys
import time
from collections import deque

MUTATIONS = {
    "remint-restart-before-out": "the state is restarted before the files are at Z (R-keep)",
    "remint-in-before-sync": "files are translated in before the new state's slot is synced (R-sync)",
    "remint-open-skips": "an open leaves files at Z while the history is invalidated (R-now)",
    "remint-tmp-in-place": "a file is rewritten in place, unsynced (R-atomic)",
    "remint-owed-ignored": "a handle resolves without the translation a failed call owes (M6)",
    "reenable-cut-untranslated": "a cut does not wait for files at Z (R-cut)",
}

# Not expressible at this level (the engine tests cover them): the preflight
# (remint-no-preflight, remint-outcome-late), a store that changes under the
# call (remint-out-unverified) and the hold (remint-hold-alone-plain).

N_FILES = 2
MAX_CRASHES = 2
MAX_FAULTS = 1
MAX_REMINTS = 2


class Viol(Exception):
    pass


# A state: (files, state, node, proc, counters)
#   files    tuple per prepare: (vol, dur, unsynced, resolved)
#   state    (vol_slot, dur_slot); slot = (hist, label, invalidated)
#   node     (vol, dur)
#   proc     None (no handle), ("idle", owed), or (kind, pc, i, failing, owed)
#   counters (crashes, faults, remints, next_label, next_hist)


class Run:
    def __init__(self, mut):
        self.mut = mut

    def start(self):
        files = tuple(("A", "A", False, False) for _ in range(N_FILES))
        slot = ("H0", "A", False)
        return (files, (slot, slot), ("H0", "H0"), ("idle", False), (0, 0, 0, 1, 1))

    # -- helpers ---------------------------------------------------------

    @staticmethod
    def label(state):
        hist, lab, _ = state[0]
        return lab if lab is not None else "Z"

    @staticmethod
    def setfile(files, i, **kw):
        f = list(files[i])
        for k, v in kw.items():
            f[("vol", "dur", "unsynced", "resolved").index(k)] = v
        out = list(files)
        out[i] = tuple(f)
        return tuple(out)

    def check_current(self, files, state, rule):
        lab = self.label(state)
        for vol, _, _, resolved in files:
            if not resolved and vol != lab:
                raise Viol(f"{rule}: a file records {vol} under label {lab}")

    def open_checks(self, files, state, node):
        hist, lab, inval = state[0]
        if not inval and node[0] != hist:
            raise Viol(f"D: node history {node[0]} differs from the valid state's {hist}")
        for vol, _, _, resolved in files:
            if resolved:
                continue
            if vol == "T":
                raise Viol("V: a prepare file is torn")
            if vol not in (self.label(state), "Z"):
                raise Viol(f"D: a file records {vol} under label {self.label(state)}")

    # -- successors --------------------------------------------------------

    def successors(self, st):
        files, state, node, proc, ctr = st
        crashes, faults, remints, nlab, nhist = ctr
        out = []
        if proc is not None and crashes < MAX_CRASHES:
            c2 = (crashes + 1, faults, remints, nlab, nhist)
            out.append(("kill", (files, state, node, None, c2)))
            lost = tuple(
                ("T" if uns else dur, "T" if uns else dur, False, res)
                for vol, dur, uns, res in files)
            out.append(("power-loss", (lost, (state[1], state[1]), (node[1], node[1]), None, c2)))
        if proc is None:
            out.append(("open", (files, state, node, ("open", 0, 0, False, False), ctr)))
            return out
        if proc[0] == "idle":
            owed = proc[1]
            out.extend(self.idle(st, owed))
            return out
        out.extend(self.step(st))
        return out

    def idle(self, st, owed):
        files, state, node, proc, ctr = st
        crashes, faults, remints, nlab, nhist = ctr
        out = []
        pay = owed and self.mut != "remint-owed-ignored"
        if remints < MAX_REMINTS:
            c2 = (crashes, faults, remints + 1, nlab, nhist)
            if pay:
                out.append(("pay+remint", (files, state, node, ("pay", 0, 0, False, "remint"), c2)))
            else:
                out.append(("remint", (files, state, node, ("remint", 0, 0, False, owed), c2)))
        for i, (vol, _, _, resolved) in enumerate(files):
            if resolved:
                continue
            if pay:
                out.append((f"pay+resolve{i}", (files, state, node, ("pay", 0, 0, False, f"resolve{i}"), ctr)))
                continue
            if vol != self.label(state):
                raise Viol(f"R: resolve {i} finds {vol} under label {self.label(state)}")
            nf = self.setfile(files, i, resolved=True)
            out.append((f"resolve{i}", (nf, state, node, ("idle", owed), ctr)))
        hist, lab, inval = state[0]
        if not inval and lab is not None:
            stale = any(not r and v != lab for v, _, _, r in files)
            if stale and self.mut == "reenable-cut-untranslated":
                raise Viol("C: a cut carries an identity that is not the state's")
        return out

    def order(self):
        if self.mut == "remint-restart-before-out":
            return ("inval", "inval-sync", "mint", "mint-sync", "restart", "restart-sync", "out", "start", "start-sync", "in", "done")
        return ("inval", "inval-sync", "out", "mint", "mint-sync", "restart", "restart-sync", "start", "start-sync", "in", "done")

    def write_file(self, files, i, value, synced_rename=False):
        uns = self.mut == "remint-tmp-in-place"
        return self.setfile(files, i, vol=value, dur=value if synced_rename else files[i][1], unsynced=uns)

    def step(self, st):
        files, state, node, proc, ctr = st
        crashes, faults, remints, nlab, nhist = ctr
        kind, pc, i, failing, owed = proc
        out = []
        if kind in ("open", "settle", "pay"):
            return self.translate(st)
        # The re-mint.
        name = self.order()[pc]
        nxt = (kind, pc + 1, 0, failing, owed)
        slot = state[0]
        if name == "inval":
            s2 = (slot[0], slot[1], True)
            out.append(("inval", (files, (s2, state[1]), node, nxt, ctr)))
        elif name in ("inval-sync", "restart-sync"):
            out.append((name, (files, (state[0], state[0]), node, nxt, ctr)))
        elif name == "start-sync":
            if self.mut == "remint-in-before-sync":
                out.append((name + "-skipped", (files, state, node, nxt, ctr)))
            else:
                out.append((name, (files, (state[0], state[0]), node, nxt, ctr)))
        elif name in ("out", "in"):
            if i >= N_FILES:
                out.append((name + "-done", (files, state, node, nxt, ctr)))
                return out
            vol, dur, uns, resolved = files[i]
            target = "Z" if name == "out" else self.label(state)
            if not resolved and vol == target and dur != vol:
                # The rename is done: the directory sync ends the write.
                nf = self.setfile(files, i, dur=vol)
                out.append((f"{name}{i}-dirsync", (nf, state, node, (kind, pc, i + 1, failing, owed), ctr)))
                return out
            if resolved or vol == target:
                out.append((f"{name}{i}-skip", (files, state, node, (kind, pc, i + 1, failing, owed), ctr)))
                return out
            if name == "out" and vol not in (self.label(state), "Z"):
                raise Viol(f"D: translate-out finds {vol} under label {self.label(state)}")
            if name == "in" and vol != "Z":
                raise Viol(f"D: translate-in finds {vol} under label {self.label(state)}")
            # The replacement: written, synced and renamed (volatile); the
            # directory sync follows. Or the write fails.
            nf = self.write_file(files, i, target)
            out.append((f"{name}{i}-renamed", (nf, state, node, (kind, pc, i, failing, owed), ctr)))
            if faults < MAX_FAULTS:
                c2 = (crashes, faults + 1, remints, nlab, nhist)
                out.append((f"{name}{i}-fails", (files, state, node, ("settle", 0, 0, True, owed), c2)))
        elif name == "mint":
            out.append(("mint", (files, state, (f"H{nhist}", node[1]), nxt, (crashes, faults, remints, nlab, nhist + 1))))
        elif name == "mint-sync":
            out.append(("mint-sync", (files, state, (node[0], node[0]), nxt, ctr)))
        elif name == "restart":
            s2 = (node[0], None, False)
            out.append(("restart", (files, (s2, state[1]), node, nxt, ctr)))
        elif name == "start":
            s2 = (slot[0], f"L{nlab}", False)
            out.append(("start", (files, (s2, state[1]), node, nxt, (crashes, faults, remints, nlab + 1, nhist))))
        elif name == "done":
            self.check_current(files, state, "N")
            out.append(("remint-done", (files, state, node, ("idle", False), ctr)))
        return out

    def translate(self, st):
        """A writer open, a failed call's settle, or a handle's owed
        translation: sync the state, start it if unstarted, translate every
        file at Z to the state's label. A settle in a failing call fails at
        its first write."""
        files, state, node, proc, ctr = st
        crashes, faults, remints, nlab, nhist = ctr
        kind, pc, i, failing, then = proc
        out = []
        if pc == 0:
            # `loadDurable` syncs the visible slot.
            out.append((f"{kind}-load", (files, (state[0], state[0]), node, (kind, 1, 0, failing, then), ctr)))
            return out
        if pc == 1:
            if state[0][1] is None:
                if failing:
                    return [(f"{kind}-fails", (files, state, node, ("idle", True), ctr))]
                s2 = (state[0][0], f"L{nlab}", False)
                c2 = (crashes, faults, remints, nlab + 1, nhist)
                return [(f"{kind}-start", (files, (s2, s2), node, (kind, 2, 0, failing, then), c2))]
            return [(f"{kind}-started", (files, state, node, (kind, 2, 0, failing, then), ctr))]
        if pc == 2 and i == 0 and kind == "open":
            self.open_checks(files, state, node)
        if i >= N_FILES:
            self.check_current(files, state, "N")
            if kind == "open":
                return [("open-done", (files, state, node, ("idle", False), ctr))]
            if kind == "settle":
                return [("settle-done", (files, state, node, ("idle", False), ctr))]
            # pay, then the call it was owed before.
            if then == "remint":
                c = ("remint", 0, 0, False, False)
                return [("pay-done", (files, state, node, c, ctr))]
            j = int(then[len("resolve"):])
            return [("pay-done", (files, state, node, ("idle", False), ctr)), ] if files[j][3] else \
                [("pay-done+" + then, (self.setfile(files, j, resolved=True), state, node, ("idle", False), ctr))]
        vol, dur, uns, resolved = files[i]
        lab = self.label(state)
        skip = (kind, pc, i + 1, failing, then)
        if resolved or vol == lab:
            if not resolved and dur != vol:
                # A rename not synced yet: the directory sync.
                return [(f"{kind}{i}-dirsync", (self.setfile(files, i, dur=vol), state, node, skip, ctr))]
            return [(f"{kind}{i}-current", (files, state, node, skip, ctr))]
        if vol == "Z":
            if self.mut == "remint-open-skips" and state[0][2]:
                return [(f"{kind}{i}-skips", (files, state, node, skip, ctr))]
            if failing:
                return [(f"{kind}-fails", (files, state, node, ("idle", True), ctr))]
            nf = self.write_file(files, i, lab)
            return [(f"{kind}{i}-renamed", (nf, state, node, (kind, pc, i, failing, then), ctr))]
        if kind == "open":
            raise Viol(f"D: an open finds a file at {vol} under label {lab}")
        # A settle or an owed translation leaves it, as the open does after
        # recording the discontinuity; N then fails.
        return [(f"{kind}{i}-other", (files, state, node, skip, ctr))]

    def search(self):
        s0 = self.start()
        seen = {s0: None}
        q = deque([s0])
        st = s0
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


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--case", action="append", help="none or a mutation (repeatable)")
    ap.add_argument("--files", type=int, default=N_FILES, help="outstanding prepares")
    ap.add_argument("--crashes", type=int, default=MAX_CRASHES, help="kills and power losses per run")
    ap.add_argument("--faults", type=int, default=MAX_FAULTS, help="I/O failures per run")
    ap.add_argument("--remints", type=int, default=MAX_REMINTS, help="re-mint calls per run")
    ap.add_argument("--trace", action="store_true")
    a = ap.parse_args()
    globals().update(N_FILES=a.files, MAX_CRASHES=a.crashes, MAX_FAULTS=a.faults, MAX_REMINTS=a.remints)
    failed = 0
    for mutation in ["none"] + list(MUTATIONS):
        if a.case and mutation not in a.case:
            continue
        t0 = time.time()
        n, viol, tr = Run(None if mutation == "none" else mutation).search()
        dt = time.time() - t0
        if mutation == "none":
            verdict = "ok" if not viol else "VIOLATION"
            failed += bool(viol)
        else:
            verdict = "caught" if viol else "NOT CAUGHT"
            failed += not viol
        print(f"M4 {mutation:26} states={n:8} {dt:6.1f}s {verdict}" + (f": {viol}" if viol else ""), flush=True)
        if viol and a.trace:
            print("    trace:", " -> ".join(tr), flush=True)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
