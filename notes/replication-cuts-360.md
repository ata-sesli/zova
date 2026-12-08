# Source history cuts and envelopes (#360, part 2)

Implementation note for the second part of #360 (RW4): cuts, envelopes and
segments built from the per-member archives of part 1
(`notes/replication-source-history-360.md`), `durable_k`, archive
reclamation, and offline replay that matches every cut (E3). Formats are in
`docs/replication-format.md`. Code: `src/cwal/repl_history.zig`, the hooks
`Conn.replCut`, `Conn.replReadEnvelope` and `Conn.replPosition` in
`src/cwal/cwal.zig`, and `cwal_set.replicationCut`, `readEnvelope` and
`historyPosition`.

## A cut

`Conn.replCut`, in autocommit only:

1. Take the history's state lock, blocking. While it is held, no other
   handle copies, and the G1 gate (which takes the lock without waiting)
   refuses every WAL restart, so no frame at or before the cut can be
   overwritten.
2. Begin a read transaction at a cut with every member's header
   (`takeCut(full)` under one unchanged seq, snapshots opened there;
   `Conn.full_cut`). A checkpoint cannot backfill past the cut's frames
   while the read holds its slots.
3. Copy every member's committed frames up to its header at the cut
   (`Source.copy` with that header as the live WAL). Afterwards the
   member's copied position equals the cut: its `cumulative` is the cut's
   cumulative count `c`.
4. Build envelope `k = durable_k + 1`. Per member, in slot order:
   - **delta** when the previous envelope's entry for the slot has the same
     incarnation: the last archive record of each page among records
     `(prev_c, c]`. A commit record whose database size is below the
     highest page seen drops the pages past it; a page past the smallest
     size since the previous cut that no later record wrote is all zeros,
     so the delta is exact even when a file shrinks and grows again inside
     one interval. Pages past `db_pages` are dropped.
   - **bootstrap** otherwise (k = 1, or a new incarnation): every page
     `1..db_pages`, from the newest WAL frame at or before the cut's frame
     that wrote it, else from the database file (read through SQLite's file
     object, so page 1 bytes 18/19 read as 2), else zeros past a size a
     commit cut off.
   - `db_pages` is `pragma page_count` inside the cut's read transaction.
5. Write the envelope with a running CRC through a 1 MiB buffer (a large
   bootstrap is never held in memory whole), truncate anything after it,
   `fsync` the segment (and the directory for a new segment), then store
   `durable_k = k` (P-S1: the envelope is durable before it is counted).
6. Reclaim: each member's archive is replaced (temporary name, sync,
   rename, directory sync) by an empty one whose `base` is `c`. A failure
   keeps the old archive; the next cut reads past `base`.

The previous envelope's entries (incarnation, cumulative count, page count
per slot) are read back from the segment that holds `durable_k` and cached
in the `Source` while `durable_k` does not change, so the state file layout
does not change.

## Other handles' archive descriptors

A cut replaces the archives. Every handle remembers `durable_k` as of its
archive descriptors (`Source.archives_k`); the outermost `Source.lock`
closes them when the loaded state has another `durable_k`, so a later copy
reopens the new file instead of writing into the replaced one.

## Segments

`<main>-repl/segment-<first_k>` (20 digits). A new segment starts when the
newest one holds 64 MiB or more (`Source.rotate_bytes`, lowered by tests).
Bytes after envelope `durable_k`, and segments whose `first_k` is later
than `durable_k`, come from a cut that did not finish and are truncated or
removed when a handle next loads the history (`loadCache`). Nothing removes
retained segments yet; `first_k` stays 1 (retention is #364).

## Reads

- `Database.readEnvelope(allocator, history_id, k)`: another history is
  `ReplicationHistoryMismatch`; `k` 0 is `InvalidArgument`; `k` past
  `durable_k` is `ReplicationEnvelopeNotReady`, or
  `ReplicationHistoryInvalidated` / `ReplicationHistoryDiscontinuity`
  once the history is invalidated; `k` before `first_k` is
  `ReplicationHistoryUnavailable`. Envelopes up to `durable_k` stay readable
  after an invalidation.
- `Database.historyPosition()`: `{history_id, k = durable_k}`.
- A cut of an invalidated history fails with the same two statuses.
- A corrupt segment or archive is `ReplicationStateCorrupt` inside the
  engine and `ReplicationFormatCorrupt` at the Zova API.

## Membership

A replicated set binds and unbinds nothing yet (`Database` refuses it), so
every member of the cut must be streaming and every stream a member;
anything else fails closed (`ReplicationStateCorrupt`). Bootstrap entries
for a slot that gets a new incarnation already work, for when membership
changes are allowed.

## Tests (`src/replication_history_tests.zig`, `zig build test-replication`)

- E3 per-cut replay, main plus a bound vector store, 14 cuts: inserts,
  updates, deletes, a TRUNCATE checkpoint inside an interval (a new
  generation), VACUUM (the file shrinks), an empty interval, a PASSIVE
  checkpoint, and a new handle that reloads the history. After each cut:
  `historyPosition`, `readEnvelope`, apply to images built only from
  envelopes, the archives are empty again, and after a TRUNCATE checkpoint
  each image equals its member's file except page 1 bytes 18/19, 24-27 and
  92-99.
- Segments: rotation, then a torn envelope appended to the last segment and
  a torn segment past `durable_k` (as a crash leaves them), a new handle,
  the next cut, every envelope read back and replayed.
- Misuse inside a transaction and without replication; an invalidated
  history refuses cuts and later envelopes, earlier ones stay readable.

## Limits

- `readEnvelope` reads one whole envelope into memory; a bootstrap envelope
  of a large set is as large as the set.
- Locating envelope `k` walks the 48-byte envelope headers of its segment.
- Kill and power-loss rows (A1), the multi-writer matrix (A3) and the open
  check are part 3.
