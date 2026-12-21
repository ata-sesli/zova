# Replication models (#367)

Explicit-state models of the replication source and standby, with one
mutation per protocol rule. They are Gate A row A6 and, at larger bounds,
Gate S row S2 (`notes/zova-2.0-replication-design.md`, section 11).

Each model is a breadth-first search over every interleaving of its actors,
in Python with the standard library only. They follow the shipped code, not
the prototype's:

| Model | Follows | Checks |
| --- | --- | --- |
| `m1_source.py` | `src/cwal/repl_source.zig` (`reconcile`, `copy`, `sealIfCopied`, `giveUp`, `postCommit`, `checkOpen`), the gate and close rule in `src/cwal/cwal.zig`, `cut` in `src/cwal/repl_history.zig` | S1 no silent loss, S2 cut atomicity, S3 archive is the committed sequence, G generation positions (F15), FI no false invalidation, B bind activation (`bind` case), U, R and I unbind (`unbind` and `rebind` cases) |
| `m2_standby.py` | `src/replication_standby.zig` (`open`, `applyEnvelope`, `changeMembership`), the apply record and pruning in `src/replication_sidecar.zig` | R1 readers see the published cut, R2 published k never goes back, R3 recovery and redo never fail, R8 no image in another incarnation's file |
| `m4_remint.py` | `remintHistory`, `translatePrepares` and the owed translation in `src/database/cwal_set.zig`, the state store in `src/cwal/repl_state.zig` (#489) | V no vote lost, N every file current after an open, D no discontinuity, R no resolve finds its store changed, C no cut of an identity not the state's |

Each mutation removes one rule. A mutation counts as caught only in a case
where the unmutated protocol passes at the same bounds.

M1 has one mutation that no reachable state catches: `seal-survives-append`.
`sealIfCopied` overwrites the seal at every gated restart of a generation
with frames, so a seal that an append should have cleared is replaced before
any rule reads it. The seal an empty generation keeps (finding 1, #442) names
another generation's salts, which the append rule never matches, and a
resume clears it. Rechecked after #442: still not found with two I/O faults
(2 commits), one I/O fault (3 commits, 5.3M states), and H10 with a reader
blocking a restart. The script reports it without requiring it.

M1's `bind` case (#575) binds a new store to a replication-enabled set
once, at 2 members and 3 commits (2 at the CI bounds). It follows the
design on #575: the activation commit B is one CWAL commit over main and the
store and publishes the membership change in its own page update; the
first cut whose snapshot holds the store active starts its stream with a
bootstrap entry, chosen because the previous envelope has no entry for the
slot; a crash may fall between the stored stream start and that cut's
envelope, and the next cut still writes the bootstrap, which supersedes any
frames the gate copied meanwhile; a crash that drops B leaves the slot
pending and the next open undoes the bind. Check B: no cut holds main's
frame of B without the store's entry in that cut or an earlier one. Its
mutations `cut-skips-new-member`, `pending-clear-late` (both break B) and
`delta-after-crash` (breaks S3) must be caught. `results/m1-bind.txt` holds
the A6 run.

M1's `unbind` and `rebind` cases (#594) unbind a streaming store from a
replication-enabled set once, at 2 members and 3 commits (2 at the CI
bounds), and in `rebind` then bind a new store into its slot. They follow
the decisions on #594: the unbind commit R is one main commit (it deletes
the binding row and writes the pending-unbind key) and publishes the
membership change in its own page update; nothing routes to the store after
it; the first cut whose snapshot holds R ends the stream and omits the
entry, in the same state store that makes its envelope durable, so a crash
before that store leaves the slot streaming and the next cut redoes it. The
new store gets a new incarnation and the bind case's events, and a bind
into the slot is `Busy` until an envelope that omits the slot is durable.
Checks: U, no cut holds main's frame of R and an entry for the departed
store; R, a cut writes a bootstrap of a new incarnation into the slot only
if the last durable envelope has no entry for it (no same-cut replacement,
#594 (c)); I, no cut continues the departed store's stream with another
store's frames. The mutations `cut-keeps-departed` (breaks U),
`rebind-before-cut` (breaks I: the slot keeps the old stream, and the next
cut continues it with the new file) and `busy-until-end-stored` (breaks R)
must be caught. The last one stores the stream's end before its envelope is
durable, a state the engine does not have, and refuses the bind only until
the end is stored: after a crash before that envelope, the durable history
holds the old entry in one envelope and R with the new store's bootstrap in
the next. `reuse-same-incarnation` is
reported, not required: with the refusal until a durable envelope omits the
slot, every rebind's first cut is a bootstrap whatever the incarnation, and
no state of M1 tells the two apart; the standby's use of the incarnation is
M2's and the engine tests'. `results/m1-unbind.txt` holds the A6 run.

M1 also reports the H10 residual (`h10 residual window`): an ungated delete of
a WAL whose frames were not all copied, followed by a reset of the shared
page before the next reconcile, loses frames silently. The cases outside that
window (`h10 ... outside the residual window`) must pass.

## Running

```sh
python3 -I tests/models/replication/m1_source.py           # A6 bounds (3 commits)
python3 -I tests/models/replication/m2_standby.py          # A6 bounds (K = 3)
python3 -I tests/models/replication/m1_source.py --quick   # CI bounds
python3 -I tests/models/replication/m2_standby.py --k 2    # CI bounds
python3 -I tests/models/replication/m1_source.py --s2 --max-states N --progress  # S2 bounds
python3 -I tests/models/replication/m2_standby.py --k 4    # S2 bounds
python3 -I tests/models/replication/m1_source.py --parity  # both M1 explorers agree (A6 bounds)
python3 -I tests/models/replication/m4_remint.py           # A6 and CI bounds
python3 -I tests/models/replication/m4_remint.py --files 3 --crashes 3 --faults 2   # S2 bounds
```

M1 has two explorers with the same breadth-first order. The default keeps
the visited set in a Python set and the queue in memory (about 250 bytes
per state), and is the one `--trace` uses; with `--max-states`, `--trace`
reruns a violating case in memory only when it saw at most
`TRACE_MAX_STATES` (1,000,000) states, and otherwise prints the violation
without a trace. With `--max-states N` the visited
set is a table of 16-byte digests sized for N states (about 21 bytes per
state, allocated at the start) and each BFS level is a file under
`--work-dir`; a case with more than N states fails. The S2 bounds (3
members, 4 commits, D2 on #370) need it. `--parity` runs every case with
both and requires the same states expanded, states seen and violation, and
the verdict the case expects, so it can replace a plain run.

`results/` holds the output of the A6 runs. `--case NAME` runs one case and `--trace` prints the shortest trace to each
violation. Both scripts exit 1 when the protocol fails or a mutation is not
caught. CI runs the quick bounds in the repository checks job.

## What is not modelled

- More than one writer process (multi-writer CWAL, D17-D20).
- In the M1 bind case: a bind during a bootstrap export (`Busy`),
  the pending key's main commit (an ordinary main commit), the store file's
  protection (P3, covered by the S1 sweeps); M2 models the standby's apply.
- In the M1 unbind cases: the pending-unbind key's reconcile that makes the
  source file plain (it changes no history), an unbind refused while a
  prepared transaction holds the store or `Busy` during a bootstrap export,
  more than one unbind or rebind, and the standby's deletion of the removed
  file (M2).
- Retention limits, acknowledgement positions and promotion: S2 work.
- Mechanisms below SQLite's API (the VFS, the authorizer, the page module),
  which the engine tests cover.
- Power loss and `ENOSPC` as such in M1 and M2; an I/O failure is a copy or
  WAL write that fails. M4 models power loss as the loss of every write not
  yet synced.
- In M4, the re-mint preflight, a store that changes during the call, and the
  hold: the engine tests cover them (`remint-no-preflight`,
  `remint-outcome-late`, `remint-out-unverified`, `remint-hold-alone-plain`).

## Findings

1. **Duplicate archive records after two I/O failures (fixed in #442).**
   With `io_faults=2`, the shipped rule failed:
   `solo0 -> observe -> restart0 -> producer-dies -> inject-io ->
   solo0-write-fails -> solo1 -> observe -> last-close -> reopen -> restart0`.
   The close rule's seal on member 0, whose generation was empty after the
   failed write, overwrote the earlier generation's restart seal; member 1's
   copy failed, so every WAL was kept; the reopen rebuilt member 0's header
   from the old generation, the resume rule no longer matched, and commit 1
   was copied again (S3). The protocol now keeps the earlier seal across an
   empty generation, and the mutation `overwrite-empty-seal` restores the old
   rule. `results/m1-io2.txt` holds the two-fault runs.
2. **The H10 residual window is wider than first documented.** The seen
   watermarks live on the shared page, so after every handle closes or
   crashes, an ungated delete of a WAL with uncopied frames is not detected
   at the next open (`h10 residual window`). A durable "this generation has
   a frame" bit set at the post-commit observation does not close it in the
   model. Documented as a residual limitation (`docs/replication.md`,
   Unsupported cases); a structural fix is a separate decision.
