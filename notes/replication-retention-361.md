# #361: copy-lag limit, policies, ReplicationBackpressure

Lane S, Wave 3. Engine and Zig only; the C ABI, header, bindings and CLI
(#366) are lane C's.

## Copy lag

A member's copy lag is its committed WAL frames that are not yet copied
into its archive, counted as `frames x (page size + 24)`, which is the
number of bytes copying them would add to the archive.

- **Locked** (`Source.copyLag`, for the gates and the status): taken from
  the state's copied frame, the live WAL's `mxFrame` and `Shared.seen`.
  A live WAL in another generation counts all of its frames.
- **Lock-free** (`repl_source.backpressured`, for the write gate): taken
  from `Shared.copied[s]` (`seenTag(salts) << 32 | frame`) and the live
  wal-index header. `Source.publish` publishes the copied positions,
  `gated`, `policy` and `copy_lag_limit` after every state store and at
  open. An opener that is alone zeroes the page before its `Source.open`
  runs.

## Policies

- **invalidate** (default): when the G1 gate, a RESTART/TRUNCATE
  checkpoint (`beforeRestart`) or the last close would refuse because
  frames are uncopied, and the lag has reached the limit, `giveUp`
  records `invalidation = {copy_lag, slot, durable_k, time}` and stores it
  durably (synced), and only then allows. Only an allowed gate lets
  SQLite overwrite or delete a frame, so the record is durable before the
  first frame it gives up can be overwritten. If the store fails, the
  record is cleared again and the gate keeps refusing (fail closed).
- **retain**: unchanged from #360 part 1. The gate keeps refusing and the
  WAL keeps growing.
- **backpressure**: `Conn.gateWrite`, at SQLite's WAL write-lock request
  (the start of each member's write, before any frame), refuses when
  `backpressured` holds: `Refusal.backpressure` and `SQLITE_LOCKED`, so
  the busy handler never retries it. The refusal maps to
  `error.ReplicationBackpressure` in `refusalError`, `commitRefused`, the
  coordinator `refusal` and both cwal_set error maps. It is skipped for a
  checkpoint of the member (`ckpt_member`; a checkpoint copies and writes
  no frame) and for a wal-index rebuild. A full disk still surfaces as
  SQLite's own error.

## Shared page (layout 7, append only)

| offset | field | |
|---|---|---|
| 288 | `copied` | `[31]u64` |
| 536 | `gated` | `u32`: slot mask of streaming members of a valid history |
| 540 | `policy` | `u32` |
| 544 | `copy_lag_limit` | `u64`, 0: none |

`@sizeOf(Shared)` changes from 288 to 552. `standby_applied_k` stays at 280.

## Zig surface (O3 names)

- `Database.setReplicationOptions(options)`.
- `Database.replicationStatus(allocator)` returns `ReplicationStatus`:
  `enabled`, `history_id`, `last_k` (= `durable_k`), `copy_lag_bytes`,
  `retained_bytes` (archive record bytes), `producer_running` (always
  false until #362), `invalidated`, `invalidation_reason`,
  `invalidation_last_valid_k`, and `invalidation_time_ms` (the state file
  keeps seconds, so this is seconds x 1000).
- `Database.default_copy_lag_limit_bytes` = 1 GiB. A zero
  `copy_lag_limit_bytes` in the options selects it, and the state file
  stores the effective value. The state file's 0 still means no limit.
- `error.ReplicationBackpressure` in `sqlite.Error` and `zova_error.Error`.
- `ReplicationInvalidationReason.manual = 4` is reserved for
  `remintHistory` (#360 part 3); nothing records it yet.

## Maintainer decisions (2026-12-08)

1. Approved: 1 GiB is the configurable default copy-lag limit.
2. Accepted: before #362's producer exists, copies happen only at
   RESTART/TRUNCATE checkpoints and at the last close, so under the default
   `invalidate` policy a set that writes 1 GiB without one of those is
   invalidated. No temporary policy semantics and no special case for the
   missing producer. The first replication alpha still requires #362 and
   Gate A.
3. Approved: `invalidation_time_ms` is in milliseconds with one-second
   precision (state-file seconds x 1000), documented as such.

The fail-closed guarantees stay, and the A1/A2 invalidation fault rows are
not waived: this PR is part of #361, not its close.

## Tests (src/replication_source_tests.zig)

- A7: each policy at its byte limit, checked one byte under and at it.
  Backpressure is checked on two handles and is reported as
  `ReplicationBackpressure`, not `Busy` or a disk error. Reads go on, a
  truncate checkpoint releases the writers, and so does a policy change.
- Invalidation write failure: the store fails at `state_written` (ENOSPC
  or EIO at the sync). The gate keeps refusing and the frames stay.
- A6 mutation: `skip_invalidation_record` releases the gate without a
  record, and the accounting check (invalidated, or the archive replays to
  main) catches it.
- Not done here: the A1/A2 invalidation rows (process kills, power loss
  and ENOSPC at the invalidation write). They need the subprocess kill
  harness from #385 (#363 part 5) and land with the source kill matrix in
  #360 part 3. #361 stays open until they pass.
