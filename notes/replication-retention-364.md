# Acknowledgements and history retention for #364 (part 2)

Status: decisions approved by the maintainer (2026-12-09); implemented on
`work/issue-364-acks`. Part 1 (tokens, `Standby.wait`) merged as #395.
docs/replication-format.md ("Retention", "Replication state file") is the
specification; this note records the decisions and why.

## Approved decisions

1. **History-aware acknowledgements** (option A):
   `Database.acknowledge(standby_name, received: Position, applied: Position)`.
   Another history is `ReplicationHistoryMismatch`. This replaces the
   approved O3 shape `(name, received_k, applied_k)`, which could not detect
   an acknowledgement from a standby of an older history (before a re-mint
   or a promotion).
2. **No registered standby** (option A): the history keeps only the segment
   that holds `durable_k`. `Database.exportBootstrap(dest_dir, standby_name:
   ?[]const u8)` registers the name at its cut k in the same state store as
   the cut. The registration is kept DISTINCT from a receipt (see
   "Representation").
3. **Invalidate at the limit expires only the lagging standbys.** The history
   stays valid; no invalidation is recorded. Expiry and reclamation are
   crash-safe: expiry marks and `first_k` are stored before any unlink,
   orphan segments are removed at load, and the crash suite has a kill
   sweep.
4. **Defaults**: `retention_limit_bytes` 0 = 4 GiB; 32 registered standbys;
   names 1 to 64 bytes. Retention works in whole segments; the bounds are
   stated in docs/replication-format.md.
5. **`retention_full`** is appended to the shared page (`ReplShared`) at
   offset 552 (page offset 11368 + 552 = 11920); the struct grows from 552
   to 560 bytes. `publish` rebuilds it from the state's `retention_full`
   after every store and when an opener that is alone resets the page. It
   is cleared by the retention step that relieves the pressure (after a cut,
   acknowledgement, `forgetStandby` or option change).

Constraints kept: the write gate stays lock-free (atomic loads of the
shared page); normal commits do no added durable work (the retention step
runs only in cuts, acknowledgements, forgets and option changes); no format
identity, version, ABI or SQLite change.

## Representation

The standby table lives in the state slot's reserved area (format 16,
unchanged identity: the area was zero before, which reads as an empty
table). Record of 128 bytes: `name_length`, `registered_k`, `received_k`,
`applied_k`, `expired_k`, `time`, `name`.

- **Registration vs receipt.** An export writes `registered_k = k` and
  leaves `received_k = applied_k = 0`. Only `acknowledge` sets the received
  and applied positions. Retention uses the floor `max(registered_k,
  received_k)`; nothing reports `registered_k` as received or applied (the
  engine has no per-standby status yet; a later status shape must keep the
  three apart).
- An export that fails after its cut forgets the name (best effort); a
  crash can leave it registered: `forgetStandby` or export again.
- Expired standby: `expired_k` = the new `first_k`. Its acknowledgements
  fail with `ReplicationHistoryUnavailable`; an export under its name
  registers it anew, `forgetStandby` removes it.

## Rules

- `applied.k <= received.k <= durable_k`, else `InvalidArgument`; positions
  only advance (a lower value changes nothing).
- A new name is registered by its first acknowledgement unless envelope
  `received.k + 1` is no longer retained (`ReplicationHistoryUnavailable`,
  nothing recorded). A 33rd name or a bad name is `InvalidArgument`.
- `forgetStandby` on an unknown name is not an error.
- Enable and re-mint start an empty table.
- Read-only handles get `ReadOnly`; inside a transaction `Misuse`.

## Algorithm (`repl_history.planRetention`)

Under the state lock, on the state about to be stored:

1. list the segments in `[first_k, durable_k]` and their file sizes;
2. floor = lowest floor of unexpired standbys, or `durable_k` with none;
3. drop leading segments whose last envelope is at or before the floor,
   never the one holding `durable_k`;
4. if the remaining bytes exceed the limit and an older segment remains:
   `invalidate` drops the oldest until within the limit or one is left;
   `retain` nothing; `backpressure` sets `retention_full`;
5. expire unexpired standbys whose floor + 1 is before the new `first_k`;
6. set `first_k`, `history_bytes`, `retention_full`.

Then the state is stored (in a cut, in the cut's own store), and segments
before `first_k` are unlinked, best effort, then the directory is synced.

## Tests

- `src/replication_retention_tests.zig` (test-replication): codec,
  no-standby trimming, acknowledge rules and errors, export registration
  (floor, not receipt) and its forget on failure, the three policies,
  `retention_full` across a page rebuild, orphan removal.
- `src/replication_crash_tests.zig` (test-replication-crash): a kill sweep
  at every event of cuts, acknowledgements, a forget and an expiring option
  change, and kills at `repl-cut-counted`, `repl-retain-stored` and
  `repl-retain-unlinked`. Checked after each: reported acknowledgements,
  forgets and expiries are durable; no unexpired standby needs an envelope
  before `first_k`; every retained envelope reads; orphans go at the next
  step.
