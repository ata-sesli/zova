# Discontinuity at open, re-mint and A3 (#360, part 3a)

Part of the source history (#360, RW4; plan in
`notes/replication-source-history-360.md`). Decision F10: a detected
foreign change fails with a stable error until an explicit re-mint;
operations Zova starts mint a new history inside the operation.

## Open-time checks

A read-write open of a replication-enabled set runs both before the handle
is returned:

- `cwal_set.checkHistoryIdentity`, called by `Database.openCwal` inside the
  validation read transaction: main's `_zova_meta` `history_id` against the
  state file's. A mismatch is recorded as a discontinuity at slot 0
  (`Conn.replCheckIdentity`, `Source.invalidate`).
- `Conn.replCheckOpen`, at the end of the CWAL open, where an unstarted
  history would be started instead: `Source.checkOpen` runs `reconcile` for
  each member against its live WAL and a reader of it, as a copy would.

A discontinuity is recorded, not returned: the open succeeds, writes go
on, and cuts and later envelopes fail with `ReplicationHistoryDiscontinuity`
until `remintHistory`. An invalidation recorded already stays as it is.
Read-only and reader handles do not check (they do not store the state).

A main replaced by an older copy *of the same history* keeps the id; its
WALs are then checked against the members' generations, which is best
effort (F10: writes from outside Zova while no handle is open are
unsupported).

## `remintHistory`

`Database.remintHistory()` -> `cwal_set.remintHistory`. Read-write, outside
a transaction (`ObjectTransactionActive`), the set held alone (`Busy`
while any other handle, a producer included, has it open), `Misuse` on a
set without replication. Steps:

1. `Conn.replInvalidateManual`: reason `manual` (4) unless invalidated
   already, so nothing extends the history from here on. Test stop point
   `repl_remint_invalidate`.
2. One commit in main: `replication_identity.mint`. Stop point
   `repl_remint_mint`.
3. `Conn.replRestart`: `Source.restart` stores a new state (the policy and
   limits stay; no envelope, no stream, no invalidation; this is the commit
   point), resets the shared `seen` words, then the old segments are removed
   (`protect.removeSegments`, now public) and `replStart` starts every
   member at its live WAL with a new incarnation and a new archive. The
   first cut bootstraps every member.

Crash windows: after 1, the history is invalidated (`manual`); after 2 it
is also named differently from main, which the open check would report,
but an invalidated history keeps its first reason. Either way it stays
invalidated until `remintHistory` runs again. After 3's store, the history
is unstarted, and the next read-write open starts it (the #359 path);
leftover segments past `durable_k` = 0 are removed by the next load.

## Operations that need a new history

None today. On a replication-enabled set, VACUUM and every write go through
the WAL (the E3 test covers VACUUM); `backupTo` and `compactTo` write other
files and delete `history_id` from the copy; format migration does not
apply to format 16; bind and unbind are refused. A future operation that
replaces a member outside its WAL must mint inside the operation.

## Zig shapes added (for lane C)

- `Database.remintHistory() Error!void`.
- `Database.ReplicationInvalidationReason.manual` (4) is now recorded.
- Engine: `repl_state.InvalidationReason.manual`, `Source.invalidate`,
  `Source.restart`, `Source.checkOpen`, `Conn.replCheckIdentity`,
  `Conn.replInvalidateManual`, `Conn.replRestart`,
  `cwal_set.checkHistoryIdentity`, `cwal_set.remintHistory`,
  `cwal_set.Step.repl_remint_invalidate` / `repl_remint_mint`.

No state-file layout change (reason 4 was reserved), ReplShared unchanged.

## Tests (`src/replication_history_tests.zig`)

- Main's id changed behind the history: the next open reports a
  discontinuity with `last_valid_k` 2; cuts fail; envelope 2 still reads;
  writes go on; re-mint is `Busy` with another handle open; after it, a new
  id equal to main's, no segments, the old id is `ReplicationHistoryMismatch`,
  and the first cut bootstraps both members (main and a vector store) and
  replays to their files; a new handle continues with k 2.
- A writer process killed after a cut and a later commit, then its hidden
  WAL deleted while no handle is open: the open reports the discontinuity
  before any copy or cut; re-mint recovers.
- Re-mint stopped after each step: invalidated (`manual`), id differs from
  main only after the mint, cuts refused, a second re-mint succeeds.
- Re-mint of a valid history; `ObjectTransactionActive`, `ReadOnly`,
  `Misuse`.

Mutations, each caught by exactly one of these tests: no `replCheckOpen`
at open; no identity check; no `manual` invalidation before the mint.

## A3: writer processes with a producer process

`A3: writer processes and a producer process ...` in
`src/replication_history_tests.zig`, through the public API (the raw-CWAL
multi-writer harness of #314/#316, `src/cwal/mw_process_tests.zig`, has no
replication; this test reuses its approach of forked processes):

- three writer processes, 40 transactions each; every transaction writes a
  row in main and a vector with the same id in a bound vector store, and is
  retried on `Busy` or `Conflict` with a 1 ms sleep for up to 120 s per
  writer (a count bound of 10,000 immediate retries ran out on macOS, where
  the holder's F_FULLFSYNC commit or checkpoint is far slower than a
  retry); every tenth is followed by a TRUNCATE
  checkpoint (the inline copy and seal, or an immediate `Busy`);
- a producer process (`min_cut_interval_ms` 5);
- the test process reads every new envelope as it appears, applies it to
  images built only from envelopes, and checks each cut: `integrity_check`
  on both images, the same transactions in main and the store (P-S2), never
  fewer than at the previous cut, the history never invalidated (P-S3,
  P-S4);
- then the producer is killed anywhere, one more cut takes every committed
  transaction (all 120 are in the images, P-S1), and after a TRUNCATE
  checkpoint both images equal the files.

About 25 cuts per run; 5 consecutive runs passed. Mutations: removing
either the checkpoint's copy (`beforeRestart`) or the `ioShmLock` gate alone
is not caught, since each covers for the other (defense in depth, already
covered one at a time by `replication_source_tests.zig`); removing both
is caught (the history is invalidated mid-run).

Not covered by A3: membership operations (refused on a replicated set),
reader processes other than the test process, and kills of writers.

## Not in this part

- A1 source kill rows (copy, cut, invalidation write) and the A1/A2
  invalidation rows of #361: they need #385's subprocess kill harness.
