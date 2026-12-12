# Replication models (#367)

Explicit-state models of the replication source and standby, with one
mutation per protocol rule. They are Gate A row A6 and, at larger bounds,
Gate S row S2 (`notes/zova-2.0-replication-design.md`, section 11).

Each model is a breadth-first search over every interleaving of its actors,
in Python with the standard library only. They follow the shipped code, not
the prototype's:

| Model | Follows | Checks |
| --- | --- | --- |
| `m1_source.py` | `src/cwal/repl_source.zig` (`reconcile`, `copy`, `sealIfCopied`, `giveUp`, `postCommit`, `checkOpen`), the gate and close rule in `src/cwal/cwal.zig`, `cut` in `src/cwal/repl_history.zig` | S1 no silent loss, S2 cut atomicity, S3 archive is the committed sequence, G generation positions (F15), FI no false invalidation |
| `m2_standby.py` | `src/replication_standby.zig` (`open`, `applyEnvelope`, `changeMembership`), the apply record and pruning in `src/replication_sidecar.zig` | R1 readers see the published cut, R2 published k never goes back, R3 recovery and redo never fail, R8 no image in another incarnation's file |

Each mutation removes one rule. A mutation counts as caught only in a case
where the unmutated protocol passes at the same bounds.

M1 has one mutation that no reachable state catches: `seal-survives-append`.
`sealIfCopied` overwrites the seal at every gated restart, so a seal that an
append should have cleared is replaced before any rule reads it. The script
reports it without requiring it. That argument relies on seals being
overwritten, so it must be rechecked once the fix for finding 1 below keeps
an earlier seal across an empty generation.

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
python3 -I tests/models/replication/m1_source.py --s2      # S2 bounds
python3 -I tests/models/replication/m2_standby.py --k 4    # S2 bounds
```

`results/` holds the output of the A6 runs. `--case NAME` runs one case and `--trace` prints the shortest trace to each
violation. Both scripts exit 1 when the protocol fails or a mutation is not
caught. CI runs the quick bounds in the repository checks job.

## What is not modelled

- More than one writer process (multi-writer CWAL, D17-D20).
- Retention limits, acknowledgement positions and promotion: S2 work.
- Mechanisms below SQLite's API (the VFS, the authorizer, the page module),
  which the engine tests cover.
- Power loss and `ENOSPC` as such; an I/O failure is a copy or WAL write
  that fails.

## Open findings

Neither is fixed in this directory.

1. **Duplicate archive records after two I/O failures.** With `io_faults=2`,
   M1 finds: `solo0 -> observe -> restart0 -> producer-dies -> inject-io ->
   solo0-write-fails -> solo1 -> observe -> last-close -> reopen -> restart0`.
   The close rule's seal on member 0, whose generation is empty after the
   failed write, overwrites the earlier generation's restart seal. Member 1's
   copy fails, so every WAL is kept. The reopen rebuilds member 0's header
   from the old generation, the resume rule no longer matches, and commit 1 is
   copied again (S3). Candidate fix, as the model option `empty_keeps_seal`:
   an empty generation keeps the earlier generation's seal. With it, M1
   passes with `io_faults=2` at 2 commits (504,355 states) and 3 commits
   (14,970,027 states). Decided 2026-12-12: the engine fix, its regression
   test and a named mutation for it are lane S's work; finding 1 is resolved
   only with those and CI, not by the model alone.
2. **The H10 residual window is wider than documented.** The seen watermarks
   live on the shared page, so after every handle closes or crashes, an
   ungated delete of a WAL with uncopied frames is not detected at the next
   open (`h10 residual window`). A durable "this generation has a frame" bit
   set at the post-commit observation does not close it in the model.
   Decided 2026-12-12: documented as a residual limitation
   (`docs/replication.md`, Unsupported cases); a structural fix is a
   separate decision.
