# Replication envelope and segment format

This document specifies the byte format Zova uses for replication history:
the **envelope**, which carries one step of a source's history, and the
**segment file**, which stores consecutive envelopes. Source history segments
and the standby's envelope store use the same format (decision F11).
`src/replication_format.zig` implements it, and `zig build test-replication`
checks the implementation against this document.

Callers treat envelopes as opaque bytes: they ship them from the source to a
standby and never parse them. Only Zova writes and reads this format.

Status: format version 1, introduced in the 2.0 development series with
storage format 16. The source history (#360) writes it, and the standby
(#363) reads and stores it. Version 1 is unreleased, and #409 redefined it
to carry prepared-transaction records.

## Versioning

Every envelope and every segment file header carries `format_version`.

- This release writes version 1 and reads only version 1.
- A reader refuses any other version with `UnsupportedZovaVersion`, before it
  interprets any other field after the version. A standby therefore refuses
  envelopes from a newer source instead of applying them partly.
- Any change to a field, a rule or a value set below needs a new version.
  There are no optional fields and no flags that a reader may ignore: every
  reserved field and every unassigned value must be zero or unused, and a
  reader refuses bytes that break that rule.
- The version of this format is independent of the package version, the C ABI
  version and the storage format (`docs/storage-compatibility.md`).

## Conventions

- All integers are unsigned and little-endian.
- There is no padding and no alignment beyond what the tables list.
- `crc32c` is CRC-32C (Castagnoli: polynomial `0x1EDC6F41`, reflected, initial
  value and final XOR `0xFFFFFFFF`), so `crc32c("123456789") = 0xE3069283`.
- `history_id` is 16 bytes, chosen at random when a history is minted
  (decision F10). Status and errors print it as 32 lowercase hexadecimal
  characters.

## Envelope

Envelope `k` holds, for every member of the set at cut `k`, the final image of
every page that changed between cut `k - 1` and cut `k`, the member's page
count at cut `k`, and the member's position. It then holds a record for every
prepared transaction that opened or closed between the two cuts (see
"Prepared-transaction records"). Applying envelope `k` to a
standby at cut `k - 1` yields cut `k`. Because an envelope holds final page
images, applying it more than once to a member already at cut `k` or later,
during redo, also yields cut `k` (see "Exactly once" in the replication design
note).

An envelope is one record:

| Offset | Size | Field | Rule |
| --- | --- | --- | --- |
| 0 | 4 | `magic` | ASCII `ZENV` |
| 4 | 4 | `format_version` | 1 |
| 8 | 8 | `length` | Bytes of the whole record, from `magic` through `crc`. At least 52 |
| 16 | 16 | `history_id` | The history this envelope belongs to |
| 32 | 8 | `k` | Envelope sequence number, at least 1. Envelope `k` covers cut `k - 1` to cut `k` |
| 40 | 4 | `entry_count` | Members of the set at cut `k`: 1 through 31 |
| 44 | 4 | `record_count` | Prepared-transaction records: 0 through 16 |
| 48 | ... | entries | `entry_count` entries, ascending by `slot` |
| ... | ... | records | `record_count` records, after the last entry, ascending by `xid` |
| `length - 4` | 4 | `crc` | `crc32c` of bytes `0` through `length - 5` |

### Entry

| Offset | Size | Field | Rule |
| --- | --- | --- | --- |
| 0 | 4 | `slot` | Member slot: 0 is main, 1 through 30 a bound store's slot. Strictly ascending within an envelope; slot 0 is always present |
| 4 | 4 | `kind` | 1 = delta, 2 = bootstrap |
| 8 | 4 | `page_size` | A power of two from 512 through 65536 |
| 12 | 4 | `db_pages` | The member's page count at cut `k` |
| 16 | 8 | `incarnation` | Identity of the member that occupies the slot within this history. Nonzero. It changes when the slot gets another member (an unbind followed by a bind) |
| 24 | 8 | `generation` | The member's Zova WAL generation at cut `k` (decision F15). Salts and `mxFrame` are not generation identities |
| 32 | 4 | `frame` | The member's last copied frame in `generation` at cut `k`; 0 if the generation has no frame yet |
| 36 | 4 | `reserved` | 0 |
| 40 | 8 | `cumulative` | Frames copied for this `incarnation` from the start of the history through cut `k`. Never decreases for one incarnation |
| 48 | 4 | `page_count` | Number of page records that follow |
| 52 | 4 | `reserved` | 0 |
| 56 | ... | pages | `page_count` page records, ascending by `pgno` |

A page record is `pgno` (4 bytes, at least 1 and at most `db_pages`) followed
by `page_size` bytes of page image. Page numbers are strictly ascending, so a
page appears at most once.

Kinds:

- **delta**: the member had the same `incarnation` at cut `k - 1`. The page
  records are the pages whose image changed. A `db_pages` smaller than the
  member's page count at cut `k - 1` truncates the member; pages past
  `db_pages` are gone. A larger one grows it, and every new page has a record.
  A delta may have no page records.
- **bootstrap**: the slot is new at cut `k`, or now holds another
  `incarnation`. The page records are every page from 1 through `db_pages`,
  so `page_count = db_pages`. A bootstrap entry replaces whatever the standby
  held in that slot.

Membership: a slot that has an entry at cut `k - 1` and none at cut `k` was
unbound at cut `k`. A membership change is visible to readers only when the
whole envelope is published.

Page 1 bytes 24-27 (file change counter) and 92-99 (version-valid-for and
SQLite version number) may differ between a source member and its standby copy
after apply; every other byte is identical (replication report, P-R7, H7).
The base hash of a prepared transaction reads these 12 bytes as zeros, so
both nodes compute the same one (`docs/storage-compatibility.md`).

An envelope may carry no page record at all: every entry is a delta without
page records. Its only change is then its records, or nothing.

### Prepared-transaction records

A prepared transaction (#401) is not a page change: its images stay in its
sidecar, `<main>-prep/<xid>.zprep` (ZPREP v1), and its hold keeps its members
unchanged until it is resolved. Records carry it to a standby, which needs it
to rebuild the hold at promotion (decisions D-5 and 7.5).

Let `O_k` be the set of prepared transactions whose holds are prepared in cut
`k`'s snapshot. Envelope `k` carries:

- a `prepared` record for every transaction in `O_k` that is not in
  `O_(k-1)`;
- a `resolved` record for every transaction in `O_(k-1)` that is not in
  `O_k`.

A transaction prepared and resolved between two cuts has no record: the
pages carry its outcome. Ids are never reused, so an `xid` appears at most
once in an envelope and identifies one prepared transaction for good. A
bootstrap export carries a `prepared` record for every transaction in `O_k`
at its cut, in the bootstrap's `prepared` file (see "Bootstrap directory"). How a standby stores and applies records is the standby's rule
(#416); a standby applies an envelope's pages and records as one step.

The source (#411) takes `O_k` from the holds in the cut's snapshot, stores it
with `durable_k` in the state file (`open`), and compares it with the stored
`O_(k-1)`. A `prepared` record's images come from the transaction's sidecar.
A `resolved` record's outcome is the one the cut's snapshot reads from the
outcome table: a resolution publishes its commit or abort before it releases
the hold, so a cut without the hold sees the outcome and, for a commit, its
pages. A resolution renames the sidecar to `<main>-prep/<xid>.zprep-retired`
before it releases the hold, so a cut whose snapshot still holds the
transaction can read its images. A retired sidecar is deleted, under the
history lock, by the cut that stores an open set without it (or by a
writer's open, which deletes any left by a crash) once no hold has it and
no live bootstrap export holds a pin (see "Bootstrap export");
enabling, re-minting and disabling replication delete all of them.

A prepare's token is the first cut whose snapshot follows the hold's
install, and a resolution's the first cut after the hold's release. Each
cut announces its number in the shared page before it takes its snapshot,
and the token is the announced number plus one, so the cut it names
contains the change.

Every record starts with `kind` and `xid` at the same offsets.

`prepared` (kind 1), 40 bytes followed by its members:

| Offset | Size | Field | Rule |
| --- | --- | --- | --- |
| 0 | 4 | `kind` | 1 |
| 4 | 4 | `member_count` | The number of bits set in `wmask` |
| 8 | 16 | `xid` | The prepared transaction's 128-bit id |
| 24 | 8 | `number` | The marker number the prepare took, at least 1. Its images carry markers with it, and resolution commits under it, not a new number |
| 32 | 4 | `wmask` | The slots it writes: nonzero, each a member of cut `k` |
| 36 | 4 | `rmask` | The other slots it holds: those it declared as a read, or as a write and did not write. Each a member of cut `k`, none in `wmask` |
| 40 | ... | members | `member_count` members, ascending by `slot` |

A member (one per write slot) is the ZPREP v1 member record followed by its
images:

| Offset | Size | Field | Rule |
| --- | --- | --- | --- |
| 0 | 4 | `slot` | A slot in `wmask` |
| 4 | 4 | `page_size` | The page size of this slot's entry |
| 8 | 4 | `ntrunc` | The member's page count once the images are applied: at least 1 |
| 12 | 4 | `page_count` | Number of page records that follow |
| 16 | 16 | `store` | The store identity (#407): 128 bits derived from the store's `store_id` and incarnation |
| 32 | 4 | `base_pages` | Base identity (#405): the page count the images were taken on |
| 36 | 4 | `base_trunk` | Base identity: page 1's first freelist trunk page |
| 40 | 4 | `base_free` | Base identity: page 1's freelist page count |
| 44 | 4 | `base_cookie` | Base identity: page 1's schema cookie |
| 48 | 16 | `base_hash` | Base identity: the 128-bit hash of the base pages the images replace or remove, without page 1's 12 counter bytes |
| 64 | ... | pages | `page_count` page records, ascending by `pgno` within `1..ntrunc` |

The store and base identities are data: any value is valid here, and the
node that resolves the transaction compares them with its members. Main's
installation identity, which the sidecar also holds, is node-local and is not
carried.

`resolved` (kind 2), 24 bytes:

| Offset | Size | Field | Rule |
| --- | --- | --- | --- |
| 0 | 4 | `kind` | 2 |
| 4 | 4 | `outcome` | 0 = unknown, 1 = committed, 2 = aborted |
| 8 | 16 | `xid` | The resolved transaction's id |

`outcome` is informational: the outcome row in the members' pages is
authoritative, and 0 means the cut's pages do not tell.

### Envelope checks

A reader accepts an envelope only if all of the following hold, in this order;
otherwise it refuses the whole envelope and uses none of it:

1. At least 8 bytes, `magic` is `ZENV`.
2. `format_version` is 1; otherwise `UnsupportedZovaVersion`.
3. `length` equals the number of bytes given and is at least 52, and `crc`
   matches.
4. `k` is at least 1, `entry_count` is 1 through 31, `record_count` is 0
   through 16.
5. Each entry satisfies the entry table, entries ascend by `slot` starting with
   slot 0, `incarnation` is nonzero, every reserved field is 0, page records
   ascend by `pgno` within `1..db_pages`, and a bootstrap entry has exactly
   the pages `1..db_pages`.
6. Each record satisfies its table: `kind` is 1 or 2, records ascend strictly
   by `xid` (compared as bytes), and a `prepared` record's slots, members,
   page sizes and page records follow the rules above.
7. The records end exactly at `length - 4`.

Checks 1 and 3 through 7 fail as a corrupt envelope. Checks that need state,
such as `history_id` against the standby's history, `k` against the expected
next envelope, or `cumulative` against the previous envelope, belong to the
standby and the source, not to this format.

## Segment file

A segment file holds consecutive envelopes of one history. The source writes
its history as segments; the standby keeps received envelopes in the same
format.

A segment file is a 64-byte header followed by envelope records back to back:

| Offset | Size | Field | Rule |
| --- | --- | --- | --- |
| 0 | 8 | `magic` | ASCII `ZOVAHSEG` |
| 8 | 4 | `format_version` | 1 |
| 12 | 4 | `header_length` | 64 |
| 16 | 4 | `role` | 1 = source history segment, 2 = standby envelope store |
| 20 | 4 | `reserved` | 0 |
| 24 | 16 | `history_id` | Every envelope in the file has this `history_id` |
| 40 | 8 | `first_k` | The `k` of the first envelope, at least 1 |
| 48 | 12 | `reserved` | 0 |
| 60 | 4 | `crc` | `crc32c` of bytes 0 through 59 |

Rules:

- The header checks follow the envelope order: `magic`, then
  `format_version` (`UnsupportedZovaVersion`), then `header_length`, `crc`,
  `role`, the reserved fields and `first_k`.
- Envelope `i` (from 0) in the file has `k = first_k + i` and the header's
  `history_id`.
- Only the end of a file can be incomplete. A writer appends an envelope, then
  makes it durable, and only then counts it as written. A reader takes the
  longest prefix of complete envelopes that pass the envelope checks and have
  the expected `k` and `history_id`; anything after that prefix is a torn tail
  that the owner truncates before it appends again. If the first record that
  fails has a `length` that ends inside the file, and a valid envelope with
  the next `k` starts there, the failure cannot come from a torn append: the
  file is refused as corrupt. A record whose `magic` is `ZENV` and whose
  `format_version` is another version is refused with
  `UnsupportedZovaVersion`.
- How files are named, created, made durable and removed, and which envelopes a
  segment file covers, is decided by the source history (#360) and the standby
  (#363). New files follow the directory-sync rule of #302.

### Source history segments

The source keeps its history as `<main>-repl/segment-<first_k>`, where
`<first_k>` is the segment's `first_k` in 20 decimal digits with leading
zeros. A cut appends envelope `durable_k + 1` to the newest segment, or
starts a new segment for it once the newest one holds 64 MiB or more, makes
the file durable (and, for a new segment, the directory), and only then
stores the new `durable_k` in the state file. Bytes after envelope
`durable_k`, and a segment whose `first_k` is later than `durable_k`, are
left by a cut that did not finish: the next cut truncates or removes them.
Retention removes whole segments before `first_k` (see "Retention" below);
`disableReplication` removes them with the directory.

An envelope is found by walking the envelope headers of its segment. An open
handle remembers in memory where the envelope it read last lies and goes on
from there, so reading in order walks past no envelope. It checks the headers
from that place on. If anything there does not fit, it walks from the
segment's start, and the read returns what that walk finds. So a handle that
is already past a damaged header still reads the undamaged envelopes after
it; a handle that has read none of them fails with
`ReplicationFormatCorrupt`. An envelope whose `length` reaches past the end
of the segment file, or an entry that reaches past its envelope, is damaged
in the same way: the sizes are compared before anything is read or allocated
by them.
Before a cut truncates bytes after an envelope that it found this way, it
checks that whole envelope, including its `crc`.

### Retention

The source keeps history for **registered standbys** (#364), named by the
caller (1 to 64 bytes, at most 32 per history) in the state file's standby
table:

- `Database.acknowledge(name, received, applied)` records that the standby
  received every envelope through `received.k` and applied every one
  through `applied.k`. Both positions name the history
  (`ReplicationHistoryMismatch` otherwise), `applied.k <= received.k <=
  durable_k` (`InvalidArgument` otherwise), and they only advance: a lower
  value than the recorded one changes nothing. A new name is registered by
  its first acknowledgement, unless the history no longer holds envelope
  `received.k + 1` (`ReplicationHistoryUnavailable`, nothing recorded).
- `Database.exportBootstrap(dest_dir, name)` registers the name at the
  export's cut k, in the same state store as the cut. A registration is a
  retention floor (`registered_k`), not an acknowledgement: `received_k` and
  `applied_k` stay 0 until the standby acknowledges. An export that fails
  after its cut forgets the name again (best effort).
- `Database.forgetStandby(name)` removes the record.

A standby's **floor** is the larger of `registered_k` and `received_k`: it
holds every envelope through it. The history keeps every envelope after
the lowest floor of its unexpired standbys, and with none registered, the
segment that holds `durable_k` only. Retention works in whole segments: a
segment whose last envelope is at or before the lowest floor is
reclaimed, and the segment that holds `durable_k` is never reclaimed.

The retention limit (`retention_limit_bytes`, 4 GiB by default) counts the
bytes of the retained segment files. When they exceed it and an older
segment than the one that holds `durable_k` is still needed:

- `invalidate` (the default) reclaims the oldest segments until the bytes
  are within the limit or only the segment that holds `durable_k` is left,
  and marks every standby whose floor is before the new `first_k` as
  expired (`expired_k`). An expired standby's acknowledgements, and reads
  of envelopes before `first_k`, fail with `ReplicationHistoryUnavailable`;
  it must bootstrap again (an export under its name registers it anew) or
  be forgotten. The history stays valid for every other standby, and no
  invalidation is recorded.
- `retain` keeps the segments.
- `backpressure` sets `retention_full`: new write transactions on every
  handle fail with `ReplicationBackpressure` until an acknowledgement,
  `forgetStandby` or an option change brings the needed segments within the
  limit. The write gate reads the shared page's `retention_full` without a
  lock; `publish` sets it from the state after every store, and when an
  opener that is alone rebuilds the page.

Bounds, after each retention step: under `invalidate` the retained bytes
are at most the larger of the limit and the segment that holds `durable_k`
(64 MiB plus its last envelope), so they exceed the limit by at most one
segment. Under `backpressure` the gate closes at the first step over the
limit, but commits made before it closed are still cut: the retained bytes
can pass the limit by what those cuts add (at most the copy lag at that
moment, plus the segment they start). `retain` has no bound.

The retention step runs under the state lock after each cut (in the cut's
own state store), acknowledgement, `forgetStandby` and option change, and
adds no work to commits. It is crash-safe: the state that moves `first_k`,
sets `history_bytes` and `retention_full` and marks expiries is durable
before any segment file is removed. A segment before `first_k` that a crash
left is removed by the next retention step or cache load; nothing reads
before `first_k`.

### Producer lease and commit wake-up

The producer (#362, `zova.replication.Producer`) takes the cuts. One process
at a time holds the set's producer lease: an open-file-description lock on
byte 0 of `<main>-repl/producer`, a file that holds no data. The kernel
releases the lock when its descriptor closes, also when the process dies, so
the next producer to open takes the lease over. `replicationStatus` reports
`producer_running` by querying the lock without taking it.

Every handle of a replication-enabled set bumps the shared page's
`commit_seq` in SQLite's WAL hook, which runs after the whole commit has
published, and wakes waiters only when the shared `waiters` word says one
is registered. A set without replication registers no hook. The producer
waits on the low 32 bits of `commit_seq` with a process-shared futex on
Linux and a shared compare-and-wait ulock on macOS. An idle
producer also checks the history once a second without a wake-up.

The producer cuts only while there is something to cut (copy lag, archived
frames past the last cut, a prepared hold set that differs from the stored
open set, or a prepare or resolution token past `durable_k`), and at most
once per minimum cut interval: commits within it share one envelope. A
prepare wakes it like a commit (SQLite runs the commit hook after the prepare
has installed its hold), and so does a hold's release, which comes after the
resolution's commit (#411). The interval is the
producer's own option when given, else the state file's
`min_cut_interval_ms`, else 50 ms.

### Discontinuity at open and re-mint

A read-write open of a replication-enabled set checks the history before
the handle is returned (F10; best effort for changes made while no handle
had the set open):

- main's `_zova_meta` `history_id` against the state file's `history_id`;
- each streaming member's live WAL against its recorded generation, as a
  copy would (generations and seals, not salts alone).

A mismatch is recorded as an invalidation with reason 3 (discontinuity)
unless the history is invalidated already; the open still succeeds, writes
continue, and cuts and later envelopes fail with
`ReplicationHistoryDiscontinuity`. Read-only opens do not check. A
relocation (`relocateStores`) that takes a store file with another size or
modification time than the last clean close recorded for it also records reason
3, before it changes the set (#631). The
record is durable and `replicationStatus` reports it as invalidated with
reason discontinuity. If the record cannot be stored, the open fails
instead of going on with an unrecorded discontinuity.

`remintHistory` starts a new history while the handle holds the set alone;
while any other handle or a producer has the set open it returns `Busy` and
changes nothing. It also gives up a history that is still valid, recording
reason 4. Standbys of the old history, and the positions they hold, cannot
continue against the new history: its `history_id` differs and its
envelopes start at 1, so each standby must bootstrap from the new history
again.

1. it records reason 4 (manual) unless the history is invalidated already;
2. it commits a fresh `history_id` to main;
3. it stores a new state (same policy and limits, no envelope, no
   invalidation), removes the old history's segments, and starts every
   member's stream at its live WAL with a new incarnation, so the first cut
   bootstraps every member.

A crash after step 1 or 2 leaves the history invalidated (after step 2 its
id also differs from main's) until `remintHistory` runs again; a crash
after step 3 leaves an unstarted history, whose streams the next read-write
open starts.

Outstanding prepared transactions keep their holds and votes across a
re-mint (next section). Invalidation never keeps a prepare from being
resolved, and never stops writes to members it does not hold.

### Re-minting over outstanding prepares

A prepare file names each of its stores by its identity in the history
(`storeIdentity(store_id, incarnation)`). The new history gives every store a
new incarnation, so a re-mint moves each outstanding prepare's file through
the identities at incarnation 0, the ones a file has before any history
(#489). Each step is durable before the next:

0. The handle holds the set alone; holds do not prevent that, and stay.
   Every outstanding prepare without a recorded outcome must pass the checks
   its commit will run: its stores' identities (in the history or at
   incarnation 0), then its base. One that does not fails the re-mint with
   `PreparedMemberChanged`, and one whose file cannot be read with
   `CantOpen`, before anything changes. A hold whose outcome is recorded (a
   resolver that died after its outcome commit) is released, as a read-write
   open does.
1. Reason 4 (manual) is recorded, unless the history is invalidated already.
2. Under the gate and each prepare's reservations, each prepare file is
   replaced by the same file with its stores' identities at incarnation 0,
   after checking that every store is still the one it names: a temporary
   file, synced, renamed, and its directory synced. The state's incarnations
   stay until every file is at 0.
3. Main's node state gets a fresh `history_id`.
4. The new state is stored and the old history's segments removed: the
   commit point.
5. Every member's stream starts, with a new incarnation, in one synced store
   of the state file.
6. Each file at incarnation 0 takes its stores' identities in the new
   history, as an enable's step 6 does.

Only the store identities and the checksum of a file change: the id, marker
number, masks, images and base identities stay. A read-write open after a
crash at any step makes every file current: one at incarnation 0 under the
old, invalidated history goes back to that history's identities, and under
the new one takes the new identities, after starting an unstarted history.
A file at neither is never translated (`PreparedMemberChanged` on its
resolution, and a discontinuity unless the history is invalidated already),
as after an enable.

A failure inside the call (`CantOpen`, `Busy`) makes every file current in
the same way before it returns. If that fails too, the handle's next
`resolvePrepared` or `remintHistory` does it first, and fails with its error
rather than with `PreparedMemberChanged`. A cut or an export that meets a file
at incarnation 0 fails with `Busy`, so no envelope or bootstrap carries an
identity from outside the history.

### Enabling over outstanding prepares

A prepare made before the history names its stores at incarnation 0; in the
history each store has an incarnation of its own. Enabling keeps every hold
and gives the prepare files the new identities. Each step is durable before
the next:

1. The handle holds the set alone. Holds do not prevent that, and stay.
   Every outstanding prepare without a recorded outcome must pass the checks
   its commit will run: its stores' identities, then its base. One that does
   not fails the enable with `PreparedMemberChanged` before anything changes.
2. The node state's role becomes `enabling`, with the new history's id.
3. Every member is checkpointed (TRUNCATE) and protected, and
   `<main>-repl/state` is created.
4. The role becomes `enabled`. This is the commit point: an open that finds
   an earlier state rolls it back, with the prepare files as they were.
5. The read-write open that follows starts every member's stream, all in one
   write of the state file, then checks main's installation.
6. Still in that open, under the gate and the prepare's own reservations,
   each prepare file that names its stores at incarnation 0 is replaced by
   the same file with their identities in the history: a temporary file,
   synced, renamed, and its directory synced. The id, marker number, masks,
   images and base identities do not change. The handle is returned after
   the last one.

Every later read-write open repeats step 6, so a crash or a failed write there
leaves valid files of both kinds, every hold in place, and the rest for the
next open. Such an open fails, and can be repeated: with `CantOpen` if a prepare
file could not be read or written, and with `Busy` if a resolver or another
handle had the prepare's members past the busy timeout. Step 6 does not depend
on the history being valid. If the history is invalidated before its streams
start, the stores are still at incarnation 0 and the files are right as they
are.

A file with a member whose identity is neither is never translated, not even
in part. It and its hold stay, its resolution fails with
`PreparedMemberChanged`, and the open succeeds and records a discontinuity
unless the history is invalidated already. Every other prepare resolves.

Role `enabled` with the state file missing, or with a member that is not
protected, is damage done outside Zova: no step of Zova, an invalidation
included, leaves it. With a prepare outstanding Zova does not turn replication
off to repair it, since the prepare files may name the lost history. A
read-write open fails with `Busy` and a read-only one with
`CommitSetNeedsRepair`, and neither changes anything, until the missing state
file or the original member file is put back. Then every prepare resolves.

A read-only open does not translate. A cut or an export that meets a file not
translated yet fails with `Busy`, and one that meets a file of another store
records the discontinuity, so no envelope or bootstrap carries an identity
from before the history.

## Replication state file

A replication-enabled set keeps the state that decides whether WAL frames may
be reclaimed in `<main>-repl/state`, next to the main database file.
`src/cwal/repl_state.zig` implements it. Normal commits never read or write
it; copies, seals, membership steps, invalidations, cuts and retention steps
store it (#360, #361, #364).
`enableReplication` creates it, with the policy and limits it is given, as
the last step and commit point of an enable; `disableReplication` removes the
directory first. An enable never reuses a leftover directory: it removes it
while it holds the set alone (`docs/storage-compatibility.md`, "Files of a
replication-enabled set").

The file is exactly 16384 bytes: two slots of 8192 bytes. Each store writes
the slot that does not hold the current state, with the next sequence number,
and makes it durable (`fdatasync`; `F_FULLFSYNC` on macOS, falling back to
`fsync`). A load takes the valid slot with the higher `seq`, so a torn store
leaves the previous state in force.

Slot (offsets in bytes):

| Offset | Size | Field | Meaning |
|---|---|---|---|
| 0 | 8 | `magic` | `ZOVARSTA` |
| 8 | 4 | `format_version` | 1 |
| 12 | 4 | `slot_length` | 8192 |
| 16 | 8 | `seq` | store sequence number, from 1 |
| 24 | 16 | `history_id` | the set's history |
| 40 | 4 | `policy` | 0 invalidate, 1 retain, 2 backpressure |
| 44 | 4 | `min_cut_interval_ms` | the producer's minimum time between cuts, in milliseconds (#362); enabling stores the effective value, 50 by default |
| 48 | 8 | `copy_lag_limit_bytes` | the effective limit; enabling replication stores the configurable 1 GiB default unless the options give another value; 0: none |
| 56 | 8 | `retention_limit_bytes` | segment bytes retained for registered standbys (#364); enabling replication stores the 4 GiB default unless the options give another value; 0: none |
| 64 | 4 | `invalidated` | 0 or 1 |
| 68 | 4 | `reason` | 1 copy lag, 2 retention, 3 discontinuity, 4 manual (`remintHistory` gave up a valid history); 0 when not invalidated |
| 72 | 4 | `slot` | the member slot whose limit was hit, below 31 |
| 76 | 4 | reserved | 0 |
| 80 | 8 | `k` | the last valid position |
| 88 | 8 | `time` | Unix seconds, signed; the API reports it in milliseconds with one-second precision |
| 96 | 8 | `first_k` | the oldest retained envelope, at least 1 |
| 104 | 8 | `durable_k` | the last durable envelope; 0 when none |
| 112 | 8 | `history_bytes` | bytes of the retained segment files, as of the last cut or retention step (#364) |
| 120 | 4 | `retention_full` | 0 or 1: the backpressure policy refuses new writes for retention (#364) |
| 124 | 4 | reserved | 0 |
| 128 | 31 × 64 | members | one record per member slot |
| 2112 | 32 × 128 | standbys | one record per registered standby (#364); all zero when free |
| 6208 | 4 | `open_count` | prepared transactions open at cut `durable_k` (#411): 0 through 8, the hold slots |
| 6212 | 4 | reserved | 0 |
| 6216 | 8 × 16 | `open` | their ids, `open_count` of them ascending (compared as bytes), each nonzero; the rest 0 |
| 6344 | 1844 | reserved | 0 |
| 8188 | 4 | `crc` | `crc32c` of bytes 0 through 8187 |

Member record:

| Offset | Size | Field | Meaning |
|---|---|---|---|
| 0 | 4 | `status` | 0 absent, 1 bootstrapping, 2 streaming |
| 4 | 4 | `seal` | 0 none, 1 restart, 2 delete |
| 8 | 8 | `incarnation` | the member file's identity in this history |
| 16 | 8 | `generation` | the member's current Zova WAL generation |
| 24 | 4 | `frame` | the last copied frame of `generation` |
| 28 | 4 | `seal_frame` | the frame `generation` was sealed at; 0 without a seal |
| 32 | 8 | `cumulative` | frames copied in this incarnation |
| 40 | 8 | `salts` | the WAL salts of `generation` as last observed |
| 48 | 8 | `checksum` | the cumulative WAL checksum of frame `frame` (frame header bytes 16-23); 0 when unknown |
| 56 | 8 | `seal_salts` | the salts of the sealed generation; 0 without a seal |

Standby record (#364):

| Offset | Size | Field | Meaning |
|---|---|---|---|
| 0 | 4 | `name_length` | 1 through 64; 0 marks a free record, all of whose bytes are 0 |
| 4 | 4 | reserved | 0 |
| 8 | 8 | `registered_k` | the cut a bootstrap export registered the standby at; a retention floor, not a receipt; 0 when none |
| 16 | 8 | `received_k` | the acknowledged received position; 0 when none |
| 24 | 8 | `applied_k` | the acknowledged applied position, at most `received_k` |
| 32 | 8 | `expired_k` | nonzero: retention reclaimed envelopes the standby needed; the history holds nothing before it |
| 40 | 8 | `time` | Unix seconds of the last registration or acknowledgement, signed |
| 48 | 16 | reserved | 0 |
| 64 | 64 | `name` | `name_length` bytes, then zeros |

The standby table and the fields at 112-123 were reserved and zero before
#364, so a state written before it reads as a history with no registered
standby. The open set was reserved and zero before #411, so a state written
before it reads as a history with no open prepare, which it was: a
replication-enabled set refused prepares until then. The open set is stored
in the same slot as `durable_k`, so the two are always of the same cut. The
storage format stays 16 and the slot's `format_version` stays 1.

Rules:

- The slot checks follow the envelope order: `magic`, then `format_version`
  (`UnsupportedZovaVersion`), then `slot_length` and `crc`. A slot that fails
  any check is invalid; so is one with `seq` 0, an unassigned value, a nonzero
  reserved field, `first_k` 0 or later than `durable_k + 1`, an absent member
  with any nonzero field, a present member with `incarnation` 0, a
  `seal_frame` or `seal_salts` without a `seal`, a `retention_full` other
  than 0 or 1, or a standby record that is free with a nonzero byte, has a
  `name_length` over 64 or name bytes past it, repeats another record's
  name, has `applied_k > received_k`, `received_k` or `registered_k` past
  `durable_k`, or `expired_k` past `durable_k + 1`.
- WAL salts are not a generation identity (an empty WAL reads as zero
  salts); `generation` is. `salts` and `checksum` only tell whether a live
  WAL still is `generation` and still holds the copied frames. A seal whose
  `seal_salts` differ from `salts` belongs to the previous generation.
- Recovery fails closed with `ReplicationStateCorrupt` when neither slot is
  valid, when both valid slots have the same `seq`, or when the retained
  history contradicts the state: another `history_id`, a last retained
  envelope before `durable_k`, or (when the state retains envelopes) a first
  retained envelope later than `first_k`. Retained envelopes after
  `durable_k` are not a contradiction: the owner truncates them.
- Either slot in another `format_version` refuses the file with
  `UnsupportedZovaVersion`.
- Writers hold `flock(LOCK_EX)` on the state file from the load a new state
  is derived from through its store.
- A store that advances `durable_k` (and so permits WAL reclamation) first
  makes every archive file it depends on durable, then writes and syncs the
  slot.
- A failed store can leave its slot visible to other readers without being
  durable. The handle that failed never stores again; its owner reopens the
  file and loads it before the next store.
- So can a writer that dies between the write and the sync. A handle that
  loads a slot not known to be durable writes the same bytes to it again and
  syncs it before it serves an envelope, deletes a segment, lets a WAL be
  reclaimed or reports a position from it. The set's shared memory names the
  last slot known to be durable, so a load after a completed store needs no
  sync. If the write or the sync fails, the load fails.
- Creation follows #302: the directory `<main>-repl` must not exist; the file
  is created exclusively, written in full (slot 0 with `seq` 1, slot 1 zero),
  synced with `fsync`, and then the new directory and its parent directory
  are synced.

## Node state

Replication state is node-local (#402). `<main>-node`, next to the main
database file, records this node's role, the history it produces or follows,
and the store-path overrides; `src/cwal/node_state.zig` implements it.
`enableReplication`, `disableReplication`, `remintHistory`, `Standby.create`
and promotion write it; no transition writes a page of main, and
`commit_protocol` stays `cwal-2`. Every write goes to `<main>-node.new`, is
made durable, renamed over `<main>-node`, and the directory is synced; a
leftover `.new` is never read.

The file is a 160-byte header, then one record per override, then a CRC-32C
(Castagnoli) of every byte before it. Integers are little-endian.

| Offset | Size | Field | Meaning |
|---|---|---|---|
| 0 | 8 | magic | `ZOVANODE` |
| 8 | 4 | version | 1; a later version fails with `UnsupportedZovaVersion` |
| 12 | 4 | header length | 160 |
| 16 | 16 | node id | random, new for each node and each installation |
| 32 | 8 | install dev | device of main's file when the node state was written |
| 40 | 8 | install ino | inode of main's file |
| 48 | 4 | role | 0 disabled, 1 enabling, 2 enabled, 3 disabling, 4 standby, 5 promoting, 6 promoted |
| 52 | 4 | flags | bit 0 history adoption pending, bit 1 current set, bit 2 base set, bit 3 ended set |
| 56 | 4 | path adoption pending | mask of override slots whose path main's database file may not hold yet |
| 60 | 4 | override count | at most 30 |
| 64 | 16 | current | the history this node produces (enabled) or follows (standby) |
| 80 | 16 | base | main's `history_id` when `current` was minted; only while adoption is pending |
| 96 | 16 | ended history | a promotion's ended history |
| 112 | 8 | ended k | its last applied envelope |
| 120 | 8 | marker floor | a promotion's floor for CWAL's marker counter; 0 none |
| 128 | 4 | file length | the whole file, CRC included |
| 132 | 8 | install birth time | main's birth time in nanoseconds since the epoch; 0 where the file system reports none |
| 140 | 20 | reserved | zero |

Override record (84 bytes, then the name and the path):

| Offset | Size | Field | Meaning |
|---|---|---|---|
| 0 | 4 | slot | 1 to 30, ascending across records |
| 4 | 4 | kind | 1 object store, 2 vector store, 3 graph store |
| 8 | 8 | incarnation | the replication incarnation it came from |
| 16 | 2 | name length | 1 to 32 |
| 18 | 2 | path length | 1 to 1024 |
| 20 | 32 | store id | as main's binding row |
| 52 | 32 | bound set id | as main's binding row |

The path is relative to main's directory, with no `..` component. An override
applies only while main's binding row matches it in slot, kind, name, store
id and bound set id; otherwise the row's own path is used (a mismatched
override is inert). Every store path Zova opens goes through this one
resolver.

Path adoption (#406). Promotion writes an override for each store, with its
path adoption pending. Main adopts the paths in a commit of its own that never
waits, as history adoption does: the next read-write open, a producer pass, or
the end of a prepared transaction's resolution. A slot is adopted only when the
handle attached the file at the override's path; the commit rewrites the row's
path to that file's absolute path (main's directory resolved, then the
override's relative path, the string the resolver returned) only where the row
still matches the override's key. Every path routes to the same file before,
during and after adoption.

An override, with its pending bit, stays until main's database file itself
holds the adopted path (#416). The next opener lists the stores from that file,
before it reads the WAL, so an override dropped at the commit would, after a
crash, send it to the old path, and to the old source's store if that is still
there. After the commit the handle makes one attempt to checkpoint main that
waits for nobody. It drops the override only where the file holds all of main's
WAL, synced, and its row holds the path. A reader of an older snapshot, or
another handle's commit, can stop the checkpoint. Then the override stays, the
row and the override name the same file, and a later adoption opportunity tries
again without writing the row again. The pending mask in the replication status
therefore stays set until main's checkpoint, not only until the commit.

Any node-state write also removes an override whose key no row of main's
database file matches, under the same condition.

Relocation. Only a slot whose adoption is still pending (its override is kept)
routes relative to main's directory: a set moved as a whole before then keeps
its routing, and the next writer adopts the new location. After adoption the
slot has no override, and its row's absolute path routes it, as for any bound
store: a set moved after adoption needs its bindings repaired like any other
moved set.

History adoption. An enable or a re-mint names a new history as `current`
and sets the pending flag; main's `history_id` at that moment becomes `base`.
Main adopts `current` in a commit of its own that never waits: the next
read-write open, a producer pass, or the end of a prepared transaction's
resolution. A busy main, an open transaction or an outstanding prepared
transaction defers it. Until then main's id may be `current` or `base`;
any other id is a discontinuity (invalidation reason 3). The adoption commit
is the new history's first commit, so its first envelope carries it.

Installation identity. A writer whose main file no longer has the recorded
device, inode and birth time (a copy, a restore, a file replaced in place)
gets a new node id; if the node was enabled or enabling, the history is invalidated as
a discontinuity. A live foreign sidecar is refused when the CWAL set opens.

Fail-closed rules. A set whose main is protected or has `<main>-repl`, but
has no node state, fails to open with `CommitSetNeedsRepair`. A standby opens
only with role `standby` or `promoting` and a matching installation identity;
otherwise it needs a bootstrap (`ReplicationNeedsBootstrap`). Copies made by
Zova (`backup`, `copyTo`, `compactTo`) drop main's `history_id` and pending
store binds, and write no node state.

## Standby sidecar

A standby keeps, next to its main database file, the state that makes its
apply crash-safe (notes/zova-2.0-replication-design.md 4.2): the received
envelopes and the apply record. `src/replication_sidecar.zig` implements it.

```
<main>-standby/
  apply                         the apply record
  envelopes/<first_k>.seg       the envelope store: segment files of role 2
  members/<slot>-<incarnation>.zova
                                the standby's member files, except main
  prepared/<xid>                the record store: one file per open prepare
  promote                       the promotion fence, while promoting
```

Promotion renames the directory `<main>-stores` and moves the open prepares
to `<main>-prep` (see "Promotion" below).

`<first_k>` is the segment's `first_k` in decimal, zero-padded to 20 digits.
Other names in `envelopes/` are ignored.

A missing sidecar, an `apply` file without a valid slot, or an envelope store
that fails the rules below makes the standby refuse to open with
`ReplicationNeedsBootstrap`: it must be created again from a bootstrap. A slot
or segment of another `format_version` is refused with
`UnsupportedZovaVersion`.

### Apply record

`apply` is exactly 8192 bytes: two slots of 4096 bytes, written and loaded
like the replication state file's slots (the slot that does not hold the
current record, the next `seq`, `fdatasync`; the valid slot with the higher
`seq` wins).

Slot:

| Offset | Size | Field | Meaning |
|---|---|---|---|
| 0 | 8 | `magic` | `ZOVASAPP` |
| 8 | 4 | `format_version` | 1 |
| 12 | 4 | `slot_length` | 4096 |
| 16 | 8 | `seq` | write sequence number, from 1 |
| 24 | 16 | `history_id` | the history the standby follows |
| 40 | 8 | `k` | the applied cut; 0 is the start of the history |
| 48 | 8 | `cut_generation` | the `k` whose apply last changed which slots and incarnations exist; at most `k` |
| 56 | 4 | `member_count` | 1 through 31 |
| 60 | 4 | `open_count` | transactions prepared and unresolved at cut `k`, at most 8 (#416) |
| 64 | 64 | reserved | 0 |
| 128 | 31 × 48 | members | `member_count` records, ascending by slot, slot 0 first; the rest 0 |
| 1616 | 8 × 16 | `open` | `open_count` transaction ids, strictly ascending; the rest 0 |
| 1744 | 2348 | reserved | 0 |
| 4092 | 4 | `crc` | `crc32c` of bytes 0 through 4091 |

`open_count` and `open` were reserved zeros before #416, so a record written
before it has an empty open set. A bootstrap's `position` has `open_count` 0:
its open set is in `prepared`.

Member record (the member at cut `k`, as the envelope entry that brought it
there describes it):

| Offset | Size | Field |
|---|---|---|
| 0 | 4 | `slot`, at most 30 |
| 4 | 4 | `page_size`, a power of two from 512 through 65536 |
| 8 | 4 | `db_pages` |
| 12 | 4 | `frame` |
| 16 | 8 | `incarnation`, nonzero |
| 24 | 8 | `generation` |
| 32 | 8 | `cumulative` |
| 40 | 8 | reserved, 0 |

### Record store

`prepared/<xid>` (#416; the id in lowercase hex) holds the `prepared` record
of one transaction, with its images, as a file of the layout of a bootstrap's
`prepared` (see "Bootstrap directory") with exactly one record. `history_id`
is the apply record's and `k` the cut whose envelope or bootstrap carried the
record.

- **The apply record is the only authority for the open set.** A file in
  `prepared/` whose id it does not name establishes no prepare and no hold;
  opening the standby deletes it.
- Every id the apply record names must have its file, valid, of that id and
  history, and with `k` at most the applied `k`. Otherwise the standby needs
  a bootstrap (`ReplicationNeedsBootstrap`): a vote is never dropped.
- Applying an envelope follows the open set through its records: a
  `prepared` record opens an id that is not open, a `resolved` record closes
  one that is, and at most 8 are open. No entry may remove a member an open
  prepare holds. `receive` checks the same against the received envelopes
  and refuses one that does not continue them (`ReplicationFormatCorrupt`)
  before it is acknowledged.
- Each member of a `prepared` record must name the store the standby has in
  that slot: the store identity (`docs/storage-compatibility.md`) of the
  store id in the member file and the cut's incarnation, or zero for main. A
  mismatch is `ReplicationNeedsBootstrap`.
- Order of an apply: the new member files; then the files of the envelope's
  `prepared` records, each with `fsync`, then `prepared/` and
  `<main>-standby`; the page transaction; the apply record, which names the
  open set at `k`; then the files of closed ids are deleted. A file an
  interrupted attempt left is written again.

### Envelope store

- The store holds the received envelopes after the apply record's `k`, in
  order, in segment files of role 2 with the record's `history_id`.
  Consecutive segments continue each other's `k`, and the first envelope
  after the record is `k + 1`; a gap is refused.
- **Received** is the last stored envelope's `k`, or the record's `k` when the
  store holds nothing after it.
- An envelope is stored only if it is `received + 1`, names the record's
  `history_id`, and continues the cut at `received`: a delta entry needs the
  same slot, incarnation and page size at `received` and a `cumulative` that
  does not decrease; a bootstrap entry needs a slot that is new or holds
  another incarnation. A repeat of an envelope at or before `received` is
  accepted and changes nothing.
- An envelope is appended to the last segment and made durable before the
  standby reports it as received. A new segment starts when the last one
  would pass the segment size limit (64 MiB), or when it does not end at
  `received`; its header is made durable with `fsync`, then its directory,
  before anything is appended.
- Only the last segment can end in a torn append; it is truncated at open. A
  last segment with no envelope, or of at most 64 bytes with an invalid
  header, is left over from a creation a crash cut short and is deleted.
- A segment is deleted once a durable apply record covers every envelope in
  it, except the last segment. Segments that a record covers and that a
  crash left behind are deleted at open.
- An open can read bytes that a process that died, or whose sync failed,
  never made durable. Before it deletes anything, it writes the record it takes
  again, in the same slot and with the same bytes, and syncs it. For a record
  with `seq` 1 it writes the whole file, and also syncs `<main>-standby` and
  the parent directory. It does the same with the last stored envelope, if the
  record does not cover it, before it reports it as received. A sync alone is
  not enough: after a failed sync the kernel may keep the bytes as clean and
  not write them. If any of these steps fails, the open fails and deletes none
  of the files the record makes unnecessary.
- One standby handle owns the sidecar: it holds `flock(LOCK_EX)` on `apply`.
  Readers read the record without the lock.
- Creation follows #302: the directory `<main>-standby` must not exist; it and
  `envelopes/` are created, `apply` is created exclusively, written in full
  (slot 0 with `seq` 1, slot 1 zero) and synced with `fsync`, then
  `envelopes/`, `<main>-standby` and the parent directory are synced.

### Bootstrap directory

`Standby.create(path, bootstrap_dir)` creates a standby from a bootstrap
that carries its exact position:

```
<bootstrap_dir>/
  position                      the history, k and the cut
  prepared                      O_k: the transactions prepared at that cut
  <slot>.zova                   each member's file at that cut; main is 0.zova
```

`position` is exactly 4096 bytes: one slot in the apply record's layout, with
magic `ZOVABOOT` and `seq` 1. Each `<slot>.zova` is exactly `db_pages` pages
of `page_size` bytes, and its SQLite header names that page size. A missing
or invalid `position`, or a missing member, is `ReplicationNeedsBootstrap`. A
member of the wrong size or page size is `ReplicationFormatCorrupt`.

`prepared` (#414) holds a `prepared` record, as in an envelope, for every
transaction in `O_k`, ascending by `xid`. All integers are little-endian:

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 8 | magic `ZOVABPRP` |
| 8 | 4 | version, 1 |
| 12 | 4 | reserved, 0 |
| 16 | 8 | length of the whole file, CRC included |
| 24 | 16 | `history_id`, as in `position` |
| 40 | 8 | `k`, as in `position` |
| 48 | 4 | record count, at most 8 |
| 52 | 12 | reserved, 0 |
| 64 | ... | the records |
| length - 4 | 4 | CRC-32C of every byte before it |

Every record passes the envelope's record checks against the cut in
`position` (its members and page sizes). An export writes `prepared` in every
bootstrap, also with `O_k` empty (count 0), so its absence is never an empty
open set. There is no legacy path for a bootstrap without it: no released
Zova wrote a bootstrap (replication and format 16 are unreleased), and no
retained fixture contains one. `Standby.create` refuses a bootstrap with `prepared`
missing, damaged, of another version (`UnsupportedZovaVersion`) or of
another history or cut, or with a record of another store than the
bootstrap's, with `ReplicationNeedsBootstrap`, before it creates anything.

`path`, `path-wal`, `path-shm`, `path-prep` and `<path>-standby` must not exist
(`DestinationExists`). Creation then runs in this order (#302):

1. create `<path>-standby/`;
2. copy each non-main member to `members/<slot>-<incarnation>.zova` and
   `fsync` it, then sync `members/` and `<path>-standby/`;
3. write a record store file for every transaction in `O_k`, synced as an
   apply does;
4. copy main to `path` and `fsync` it, then sync the parent directory;
5. write the apply record as `Sidecar.create` does, with the bootstrap's
   cut, `k` and `cut_generation`, and the ids in `O_k`.

The apply record is the commit point. A crash or an error before it leaves a
standby that `Standby.open` refuses with `ReplicationNeedsBootstrap`, and that
`create` refuses with `DestinationExists`: delete `path` and
`<path>-standby`, then create it again.

### Bootstrap export

`Database.exportBootstrap(dest_dir, standby_name)` on a replication-enabled source writes a
bootstrap directory at a new cut of its own history and returns its position
{history_id, k}. `dest_dir` must not exist (`DestinationExists`). The export
runs in this order (#363):

1. create `dest_dir`;
2. take cut k as the producer does, under the history lock and in a read
   transaction that sees every member at one snapshot, and make envelope k
   durable; then release the history lock;
3. still in that read transaction, write each member of the cut as
   `<slot>.zova`: pages 1 to its page count at cut k, read through SQLite's
   pager at the snapshot (WAL frames included; the pending-byte page reads
   as zeros), then `fsync` it;
4. write `prepared` with a record for every transaction in `O_k`, the open
   set cut k stored, its images read from `<main>-prep/<xid>.zprep` or else
   `<xid>.zprep-retired`, and `fsync` it;
5. end the read transaction; fail with `ReplicationHistoryInvalidated` or
   `ReplicationHistoryDiscontinuity` if the history was invalidated or
   re-minted meanwhile;
6. sync `dest_dir`, write `position` with the history, k, `cut_generation`
   k and the members of envelope k's entries, `fsync` it, then sync
   `dest_dir` and its parent.

`position` is the commit point. After an error the export removes what it
wrote; a crash leaves `dest_dir` without `position`, which `Standby.create`
refuses with `ReplicationNeedsBootstrap`: delete it and export again. The
standby made from the bootstrap receives envelopes k+1 onward.

Because the history lock is released before the copy, a producer may cut
k+1, k+2, ... while the export copies. The read transaction holds a read
mark on every member until the copy ends, so no member's WAL restarts
meanwhile: the WALs grow with the commits made during the export, and a
RESTART or TRUNCATE checkpoint returns busy. Copy lag does not grow from
the export while a producer runs, which keeps copying; the copy-lag
policies apply as they do without an export. A history invalidated during
the export fails it in step 5. A re-mint needs the set alone and returns
`Busy` while the export's handle is open. On a set with replication
enabled, a bind or an unbind returns `Busy` while an export copies (each
checks under the history lock), so the cut's members stay the members. A
bind's activation is one commit that also publishes the membership change, so
an export that begins during a bind takes a cut that holds the new store,
with its first entry, or does not hold it at all.

A bound store joins the history at the first cut whose snapshot holds it
active: that cut starts its stream at the cut's header, and the cut's entry
for the slot is a bootstrap, chosen because the previous envelope has no
entry for the slot. A crash between the stored stream start and the cut's
envelope leaves the stream with no entry, and the next cut writes the
bootstrap. The bootstrap reads each page from the newest WAL frame at or
before the cut, or else from the database file; frames copied for the slot
before it are dropped. Nothing at open starts the stream.

An unbound store (#594) leaves the history at the first cut whose snapshot
holds the unbind's commit: that cut has no entry for the slot, and it ends
the slot's stream (member status absent) in the state store that sets
`durable_k`, so the stream ends exactly when an envelope without the slot
counts. The slot's archive is removed after that store; one a crash leaves is
removed at the next open. A bind into the slot returns `Busy` while the slot's
member record is not absent (read under the history lock), so a store bound
into a freed slot always starts a new stream, with a new incarnation and a
bootstrap entry, after an envelope without the slot: an unbind and a bind
into the same slot never fall into one cut.

The unbound file gets the plain layout once no handle of any set holds it,
after a TRUNCATE checkpoint of its hidden WAL. Main's `_zova_meta` key
`cwal_pending_unbind` lists it from the unbind's commit until then, as
`<slot> <path>`. Like `cwal_pending_bind`, the value is tagged with the node
that wrote it (an `n:<node id in hex> ` prefix on a set with node state), and
another node's value is inert. A writer's reconcile (a read-write open, a
bind or an unbind) finishes a listed file and deletes the key; while one is
listed, another unbind returns `Busy`, and so does a bind or a split at the
listed path. A file that is missing or cannot be read or changed stays
listed, and the open goes on without it; an unbind, bind or split that would
be refused drops the key instead if the file's folder can be read and has
neither the file nor a WAL of it, hidden or plain. An open fails with
`BoundStoreInvalid` on a malformed value. A copy of the set drops the key,
as it drops `history_id`.

A transaction in `O_k` may be resolved, and cut, while the export copies:
its sidecar is then retired, and the export reads the retired one. Before it
takes cut k the export takes an export pin under the history lock: a free
slot of the shared page's `export_pins` (8 slots), owned through an
open-file-description lock on byte `1 + slot` of `<main>-repl/producer`
(byte 0 is the producer lease), holding a floor. While any slot has a floor
whose byte a live descriptor holds, no cut deletes a retired sidecar. The
export clears its floor and closes its descriptor when it returns or fails;
a floor whose byte nobody holds is an export that died, and the next
deletion clears it. Pins are not persisted: an opener that has the set alone
clears the shared page, and with it every pin. With all 8 slots taken an
export returns `Busy`.

An export given a standby name registers it at k in the cut's own state
store, so no later cut reclaims envelope k+1 onward before the standby
reads them (see "Retention"). Without a name, the caller acknowledges k
for the new standby before a later cut starts a new segment.

### Apply and redo

`src/replication_standby.zig` applies stored envelopes in `k` order, each
atomically (feasibility B8). It reads one envelope at a time, and only those
it applies: the cost does not grow with the envelopes before them in the segment. Each
is checked again in full (length, CRC, structure, `k` and `history_id`), and
the segment's header with it. A damaged one fails the apply with
`ReplicationNeedsBootstrap`. Damage in envelopes already applied is found at
the next open, which checks every stored segment in full.

1. Each bootstrap entry is written as a new file
   `members/<slot>-<incarnation>.zova` (any earlier file of that name and its
   `-wal` and `-shm` are removed first), synced with `fsync`, then its
   directory. A slot that gets another member gets another file. Main's file
   is the standby's main path for the whole history: an entry that changes
   main's incarnation is refused with `ReplicationNeedsBootstrap`.
2. The applier's CWAL connection, in replica mode, is reopened when the
   slots or incarnations changed.
3. One declared transaction on the members with page records or a
   truncation writes every page through `temp.zova_page_apply`, then a
   truncation for each member whose `db_pages` is lower than its page
   count, and commits. Replica mode writes no commit markers.
4. The apply record is written with the envelope's `k` and cut.
5. The files of the members the envelope removed or replaced (#594) are
   deleted, with their `-wal`, `-shm` and CWAL lock files. The applier's
   open deletes every member file that no record of the map names, so a
   crash before this step converges. A reader that has such a store
   attached keeps the unlinked file until it lists its members again.

At open, CWAL recovery ignores markers in replica mode, and every stored
envelope after the record is applied again (redo). Applying an envelope
twice gives the same files, so a crash at any step, including during redo,
converges.

### Promotion

`Standby.promote` (`Applier.promote` in `src/replication_standby.zig`, #365,
#406) turns the standby into an ordinary CWAL set at the same main path. It
writes no member, main included: the promotion is recorded in the node state.
Each step is durable before the next:

1. Every received envelope is applied, and the applier holds the set alone.
   While a reader has the standby open, promotion fails with `Busy` and
   changes nothing. If `<main>-stores` exists, it fails with
   `DestinationExists`. Each transaction prepared and unresolved at the
   applied cut is checked (see "Open prepares" below).
2. The fence `<main>-standby/promote` is created and synced with its
   directory. While it exists the standby receives and applies nothing, and
   only `promote` continues. Ordinary read-only opens fail with `Busy` while
   the promotion runs, and with `CommitSetNeedsRepair` after a crash ended it.
3. The prepare file of each of those transactions is written to
   `<main>-prep/<xid>.zprep`: a temporary file, synced, then renamed, then
   `<main>-prep` and its parent directory synced.
4. The node state is written with role `promoting`: no current history, the
   ended history and its last applied envelope, the marker floor (the highest
   `_zova_cwal_marker.txn` in the members or marker number of an open
   prepare), and one override per store naming
   `<main>-stores/members/<slot>-<incarnation>.zova` relative to main's
   directory, its path adoption pending (see "Node state").
5. CWAL's marker counter is raised to the floor. Those numbers are the
   source's: a replica takes none, and an open after a clean close does not
   read them. Without the raise, the promoted set's first cross-file commits
   would get lower numbers, and a later crash recovery would take a member's
   source marker for a torn commit. A handle that recovers the set alone
   raises the counter to the floor too, so a lost shared page cannot undo it.
6. `<main>-standby` is renamed `<main>-stores`, and the parent directory is
   synced. From here on, the overrides route each store to its file, and the
   files in `<main>-prep` are the set's prepared transactions.
7. The node state's role becomes `promoted`.
8. `apply`, the fence, `envelopes/`, `prepared/` and `members/map` are
   removed from `<main>-stores`. A crash can leave them behind, and nothing reads them.

From step 1 to the end the promoting process holds the set alone
(`<main>-cwal-alive`, locked exclusively), also after it closed the standby's
files for step 6. From step 6 on, an open waits until the promotion is done,
and another `Standby.open` returns `Busy` until step 6. An open that finds an
unfinished promotion and nobody with that lock knows that it was interrupted.

`promote` returns the promoted cut: the standby's applied position, in the
history it followed, after the final apply.

On Windows a file another program keeps open makes a step fail with `Busy`;
what is left is what a crash there leaves.

A crash before step 6 leaves a standby: `Standby.open` followed by `promote`
finishes the promotion, and writes the same prepare files and node state. Before the fence, the
standby can also go on receiving and applying. A crash between steps 6 and 7
leaves role `promoting` with the standby renamed: a reader's open then fails with
`CommitSetNeedsRepair`, and a read-write open that has the set alone sets the
role `promoted`, with the prepares' holds in place. After step 7,
`Standby.open` fails with `ReplicationNeedsBootstrap` because the set is
already promoted.

Open prepares (#416). A transaction prepared and unresolved at the promoted
cut is prepared on the promoted set, under the same id, and is resolved there
as its coordinator decided. Its file is a ZPREP v1 sidecar
(`docs/storage-compatibility.md`) with the record's id, marker number, masks,
page sizes, final sizes, page images and base identities unchanged, main's
installation identity, and for each store the identity at incarnation 0, which
is that of a set that does not replicate. That identity replaces the record's
only after the record's is proven to be the slot's: it must be the identity of
the store id in main's replicated binding row at the cut's incarnation, and
the file in the slot must be of that store id. Main's identity is zero on
every node. If a check fails, `promote` fails with `ReplicationNeedsBootstrap`
before the fence, with the received envelopes applied and nothing else changed.

The apply record says what is prepared until step 6. Files in `<main>-prep`
beside `<main>-standby` establish no prepare and no hold; a promotion deletes
those the apply record does not name and writes the others again.

`promote` checks main's installation identity again, as `Standby.open` does: a
file-level copy of a standby is refused with `ReplicationNeedsBootstrap`. A
copy of a promoted set with an open prepare is refused like any other copy
with a prepared sidecar.

A promoted set does not continue the history the standby followed, and
promotion mints no new one. Main keeps the `history_id` and any pending bind's
`cwal_pending_bind` or pending unbind's `cwal_pending_unbind` value it had
(the source's, inert on this node); with role `promoted` and no current
history, the set does not replicate. `Database.enableReplication` on the promoted set
mints a new history, with main's id as its base until main adopts it. The
first read-write open adopts the store paths (see "Node state").

## Limits

- At most 31 entries per envelope (main and 30 bound stores).
- At most 16 records per envelope: a set holds at most 8 prepared
  transactions at once, so a cut opens at most 8 and closes at most 8.
- An entry with `p` page records of page size `s` occupies `56 + p * (4 + s)`
  bytes. A `prepared` record occupies 40 bytes plus, per member,
  `64 + p * (4 + s)`; a `resolved` record 24 bytes. `length` is a 64-bit field; a reader may refuse an envelope larger
  than the memory it can give one envelope, and reports that as an
  out-of-memory error, not as corruption.
