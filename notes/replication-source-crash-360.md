# Source process kills and invalidation faults (#360 part 3b, #361 A1/A2)

Gate A rows (#369) for the source side of the history: A1, process kills at
every step of the copy, the cut and the invalidation write; A2, power loss
and ENOSPC/EIO at the invalidation write. Harness: #385's forked children
(`src/replication_crash_tests.zig`, step `test-replication-crash`, also run
by `test-replication`).

## Production hooks (test builds only)

Everything below compiles out without `cwal_options.test_hooks`; the
generated C is unchanged.

- `repl_state.crashPoint(name)`: a CWAL fault event (counted by
  `CWAL_CRASH_AT`) and a named point (`CWAL_KILL`). Points:
  - `repl-copy-appended`: a copy wrote its archive records, before the
    state store;
  - `repl-invalidate`: the invalidation is set in memory, before its store
    (`giveUp`, `invalidate`);
  - `repl-state-write`, `repl-archive_synced`, `repl-state_written`,
    `repl-state_synced`: every step of `repl_state.File.store`;
  - `repl-cut-appended`, `repl-cut-synced`, `repl-cut-counted`: the
    envelope appended, durable (segment and directory synced), counted
    (`durable_k` stored).
- `cwal.raw_file`: the CWAL power-loss and fault model for a file written
  through a raw descriptor. `File.store` routes its slot write and sync
  through it: under `CWAL_POWERLOSS=1` the slot is held until the sync and a
  crash drops, keeps, tears or scatters it like any unsynced VFS write;
  `CWAL_FAIL_TAG=repl-state-write` fails the write after a torn prefix of
  whole sectors, `repl-state-sync` fails the sync (a random part of the
  held writes persists).

## Rows

| Test | Fault | Checks after each run |
|---|---|---|
| copy and cut, every event | kill at event n, n = 1.. until a run finishes | never invalidated; `durable_k` >= the last cut the child reported; one more cut continues the history; every envelope from 1 applies and is an atomic state of both members; the replay is each member's file |
| invalidation, every event | kill at event n | an invalidation the child acted on (the WAL released) is in the state file; the history accounts for main's WAL (invalidated with reason copy_lag, or the archive replays to main's file); status matches the state; writes and checkpoints go on |
| named steps | `CWAL_KILL` at each point above | as above, per kind |
| power loss, every event | kill at event n with `CWAL_POWERLOSS=1`, seed n | as for the invalidation row |
| ENOSPC/EIO | `CWAL_FAIL_KIND=full`, `CWAL_FAIL_AT=n` for `repl-state-write` and `repl-state-sync`, n = 1.. until no failure | the child completes or fails closed; then as for the invalidation row |

Local run (eatmydata, Linux x86_64): copy and cut 623 runs (622 killed,
317 at k 1, 306 later); invalidation 497 runs (496 killed, 317 not
invalidated, 180 invalidated); power loss 497 runs (318 / 179); 4 failed
stores per ENOSPC tag.

Mutations, each caught by its row and then reverted:

- the state slot never synced: the power-loss row fails (lost state, the
  next open fails closed);
- a failed invalidation store treated as recorded (`giveUp` returns true):
  the ENOSPC row fails (frames given up without a durable record);
- a cut that counts k without storing `durable_k`: the cut row fails at
  event 1.

The kill rows do not lose unsynced raw-descriptor writes (a kill keeps the
page cache); only the power-loss row does, and it covers the state file,
not the archive or segment files.

## Bug found: a torn main opened without the source history

The invalidation row failed at a kill inside the checkpoint's write of main
right after the invalidation was recorded. The next writer opened the set
with `conn.repl == null`: no source history, so no copy and no gate, and
`replicationStatus` reported replication as disabled.

Cause: `cwal_set.open` decides whether to attach the history from
`readMembers`, which reads main's `_zova_meta` through an `immutable=1`
connection. A checkpoint of main interrupted by the kill leaves the file
torn; the read fails with `Corrupt`, and #371's fallback (`mainOnly`) opened
main alone with `replication = false`. On a history that is not invalidated
such a handle would checkpoint main without copying, and the next open would
record a discontinuity.

Fix: main's protection (P3, raw bytes 18/19 = 3, which the VFS keeps across
checkpoint writes) also attaches the history, in `mainOnly` and in
`readMembers` when the protocol row does not say `cwal-2-repl`. A rollback
of replication removes `<main>-repl/` before it unprotects main, so a
protected main without a history directory still attaches nothing
(`Source.open` returns null). The sweep is the regression check: without
the fix it fails at that event.
