# Change tracking

Change tracking records which rows of a table changed, so that other programs,
called **consumers**, can find out what to copy, index or invalidate without
scanning the table. A tracked table keeps a **log**: one entry per changed
key, at the **revision** of the key's latest change. Each committed
transaction that writes the table gets the table's next revision. A consumer
reads the log in **pages** after the revision it last **acknowledged**.

Change tracking is part of the 2.0 pre-releases as an **alpha surface**:
names and shapes may still change until 2.0.0-beta.1 freezes them (see
[API stability](../API_STABILITY.md)). Every native build offers it, on plain
WAL and on CWAL sets. The browser package does not include it.

## What it records

- Tables of `main` only, with a rowid or a PRIMARY KEY of up to 8 columns.
  Zova's own tables (`_zova_*`), including the vector history, cannot be
  tracked.
- Keys, not values. The log holds the key and the revision of its latest
  change. A page reads the current row for each key when it is read (see
  [Snapshots](#snapshots)).
- Committed changes only. A rolled-back transaction or savepoint leaves no
  trace, and its revision is used again.

## Tracking a table

Call `trackTable(table, budgets)` with the table's current name. Calls that
name a table resolve the name when they run. A renamed table keeps its
history, and the calls then use the new name.

```c
zova_database_tracking_budgets_request request = {
    .db = db,
    .table = "orders",
    .budgets = { .keys = 100000, .bytes = 64 << 20 },
};
zova_status status = zova_database_track_table(&request);
```

From then on, every write to the table records its keys. This includes
writes from other `zova` handles and other processes, even handles opened
before the table was tracked. A handle loads the list of tracked tables when
it opens. It reloads the list the first time it writes a table it did not know
was tracked. Writes to untracked tables never check the list.

**A plain SQLite connection** (the `sqlite3` shell or any other SQLite
library) cannot write a tracked table: its write fails with
`no such function`. Write tracked tables through Zova, or untrack them
first. Such connections can still read them and rename tables or columns.

`untrackTable(table)` removes the log, its history and its consumers. Tracking
the table again starts a new, empty history.

Every tracking call except reading a page and asking for a consumer's expiry
runs a transaction of its own. Inside an open transaction these calls fail with
`ZOVA_OBJECT_TRANSACTION_ACTIVE` and change nothing; the open transaction stays
as it was. While a write outside a transaction still runs on the same handle,
such as an `insert` whose `returning` rows are not all read, every tracking call
but a consumer's expiry fails with `ZOVA_BUSY`: read the rows or reset the
statement first.

## Consumers

`registerTrackingConsumer(table, consumer, options)` registers a consumer
name (1 to 255 bytes, not starting with `_zova_`, which is reserved for
Zova's own consumers) at the table's head. It returns that revision: the
consumer reads the changes after it. Registering an existing consumer again
does four things: it moves the consumer to the head, replaces its options,
clears its expiry, and invalidates its earlier cursors (see
[Cursors](#cursors)). `unregisterTrackingConsumer` removes the consumer.

Options:

- `lag_limit`: the consumer expires when the head is more than this many
  revisions past its acknowledged revision.
- `lease_ms`: the consumer expires when its last acknowledgement (or its
  registration) is older than this many milliseconds by the wall clock.

0 means no limit. A consumer that falls behind the retained history also
expires (see [Budgets](#budgets-and-backpressure)). An expired consumer's reads
fail with `ZOVA_TRACKING_EXPIRED`. `trackingConsumerExpiry` and the status
report why it expired: `key_budget`, `byte_budget`, `lag_limit` or `lease`. To
start again, copy the table afresh and register the consumer again.

## Reading pages

`readTrackingPage(table, consumer, cursor, {limit, keys_only})` returns up to
`limit` entries (default 1000), in order of revision and then key. Each entry
holds:

- `revision`: the revision of the key's latest change;
- `key`: the rowid, or the PRIMARY KEY values in order;
- the row: **present** with the row's values in the page's column order,
  **deleted** when no row has that key, or **not read** for a keys-only page.

The page also carries:

- `cursor`: opaque bytes that resume after this page;
- `ack_revision`: the revision to acknowledge once this page is applied;
- `head`: the table's latest revision when the page was read;
- `reached_head`: true when nothing follows the page.

Read with no cursor to start after the consumer's acknowledged revision. To
continue, pass each page's cursor to the next read, until `reached_head`.

### Net change

The log keeps each key once, at its latest change. Some consequences:

- A key changed in several transactions appears once, at the last one.
- A key that changes again after a consumer read it moves to the new revision.
  The consumer reads it again.
- A row inserted and then deleted before the consumer reads it appears once,
  as deleted. A consumer that never saw the row can ignore the deletion.
- The entry shows the row as it is when the page is read, not as it was at
  the revision. Two changes to a row show up as one, with the final values.

So a consumer that applies every page until `reached_head` ends up with the
table's current contents for every key it read. It never misses a key changed
after its acknowledged revision. It does not see intermediate values.

### Snapshots

Each page is read in one snapshot: the log entries and the rows they name are
consistent with each other. Inside an open transaction the page uses that
transaction's snapshot. Otherwise it runs in a read transaction of its own.
Two pages read outside a transaction may come from different snapshots. A
change committed between them appears in a later page, at its new revision.
To read several pages from one snapshot, read them inside one transaction.

A page read inside a transaction that changed tracked rows first writes those
changes to the log, so it can fail as a write does. After a disk error or a
full disk, or when it is interrupted, the failure can end the whole
transaction: every later call on the handle then fails with `Conflict` until
you roll back
([concurrency.md](concurrency.md#several-writers-on-a-cwal-set)).

### Safe acknowledgement

`acknowledgeTracking(table, consumer, revision)` records that the consumer
applied every change through `revision`. Acknowledge a page's
`ack_revision`, and only after applying that page and every earlier one.

A page can end in the middle of a revision. Its last revision may then have
more keys in the next page. `ack_revision` stops before that revision, so it
never acknowledges a change the consumer has not received. At the head it is
the head. A revision above the head fails with `ZOVA_INVALID_ARGUMENT`.

After a crash, read again without a cursor. The read starts after the last
acknowledged revision, so some entries may come again. Applying an entry
twice must be harmless, which it is for "copy the current row" or "delete the
key".

### Cursors

A cursor belongs to one tracking of the table, one history (incarnation) and
one registration of its consumer. A read with a cursor fails with
`ZOVA_TRACKING_INCARNATION_CHANGED` after any of these:

- the table was untracked and tracked again;
- the history was reset (`resetTracking`);
- the consumer was registered again, or unregistered and registered.

Start again without a cursor after any of these. Cursors are not tied to a
handle or process, so another handle can resume a cursor.

## Budgets and backpressure

Each tracked table has two budgets for its retained history: `keys` (log
entries) and `bytes` (their logical size). When the retained history exceeds
a budget, Zova drops the oldest revisions and expires the consumers that
still need them (`key_budget` or `byte_budget`). Each transaction drops a
bounded amount. Writers do this work as they commit, and acknowledgements and
`maintainTracking` continue it. Dropped log rows are deleted later, also a
bounded amount at a time.

Two hard limits protect the database when that work falls behind:

- retained history above `retained_multiplier` times a budget (default 2);
- dropped rows awaiting deletion above `reclaimable_multiplier` times a
  budget (default 1).

A write that finds the table past either limit, after a bounded cleanup,
fails with `ZOVA_TRACKING_BACKPRESSURE`. The check looks at the history the
write finds, not the history it adds: one large transaction can take the
table past a limit by its own size, and the writes after it fail until the
cleanup catches up. Only the failing
statement is undone; an explicit transaction stays open. Acknowledge, call
`maintainTracking(table)` until it returns false, or raise the budgets with
`setTrackingBudgets`, then retry. In SQL, the error is
`RAISE(ABORT, 'TrackingBackpressure')`, and Zova reports it with this status
from `exec` and from a stepped statement alike.

`maintainTracking` runs one bounded transaction. It expires consumers past
their lag limit or lease, enforces the budgets and deletes dropped rows. It
returns true while work remains. Call it from time to time when consumers
acknowledge rarely. Acknowledgements run the same work.

## Wall-clock jumps

Leases use the wall clock, in milliseconds, when an acknowledgement or
maintenance runs. Zova does not correct clock jumps:

- **A clock moved backward** delays lease expiry by the size of the jump.
- **A clock moved forward** can expire a consumer whose lease has not really
  run out.

Budgets and hard limits do not depend on time. They work the same way
whatever the clock does, so a stalled consumer whose lease never expires
still cannot make the history grow past the hard limits (plus at most one
transaction). Use leases to
remove consumers that are gone. Do not rely on them to protect the
database.

## Lifecycle

- **Rename** of the table or its columns: tracking follows the table.
- **Drop**, or a rebuild that drops the table: the history becomes
  **orphaned**. Reads fail with `ZOVA_TRACKING_ORPHANED`, unless the consumer
  has already expired, which reports `ZOVA_TRACKING_EXPIRED` first. The status
  reports no table name. Only `untrackTable`, called with the name the table
  had, removes the history. A new table with that name is not tracked.
- **Vacuum**: a table without a primary key is logged by row number
  (`rowid`), and SQLite's `VACUUM` gives its rows new numbers unless the table
  has an index. A consumer would then take a logged key for another row. So
  `vacuum`, and `VACUUM` run as SQL through Zova, fail with `ZOVA_MISUSE` and
  change nothing while a tracked table has neither a primary key nor an
  index. The message names the table. To go on, give the table a primary key
  or an index, stop tracking it, or use a compact copy, which keeps the row
  numbers, as `VACUUM INTO` does. This includes a table that only an online
  index build tracks: wait for the build to end. Zova cannot stop a `VACUUM`
  that another SQLite program runs on the file. Do not run one there while
  such a table is tracked. If it happened, call `resetTracking`, register the
  consumers again, and let each of them read the whole table once.
- **Reset** (`resetTracking`): drops the history and starts a new incarnation
  at the current head. Consumers stay registered but are marked stale. Their
  reads fail with `ZOVA_TRACKING_INCARNATION_CHANGED`, with or without a
  cursor, until they are registered again.
- **Backup and restore** copy the history with the database. `zova salvage`
  does not copy it, so a salvaged database has no tracking; the report names
  `change_tracking` under `left_out`.
- **Replication**: a standby applies the source's history with its pages.
  Every tracking call on one fails with `ZOVA_REPLICATION_STANDBY`: read the
  history on the source.
- **Online index builds** ([online-index.md](online-index.md)) use
  change tracking: a build tracks an untracked table itself for its
  duration and stops tracking it at the end, unless another build of the
  table still needs it or someone else registered a consumer meanwhile. On a
  tracked table it only adds its consumer, `_zova_index_build:<index>`.
  Zova 2.0 builds online indexes on tables in main only, as it tracks only
  main's tables: a build of a table in a bound store or an attached
  database, or of an index named in another schema, is refused with
  `InvalidArgument` and writes nothing (no build row, consumer, tracking or
  index). Other members' tables are issue #476, after 2.0.
  While a build runs:
  - every connection that writes the table needs a tracker, that is a Zova
    2.0 handle, as for any tracked table;
  - the table's writes pay the tracking cost;
  - `trackingStatus` reports the table as tracked, with the build's
    consumer;
  - `untrackTable` or `resetTracking` on the table fails the build at its
    next batch. The partial index stays valid and maintained; dropping it
    lets a later build of that name start again.

  Each batch is a short write transaction between the writers'. The build
  waits for the write lock by trying every 100 µs, up to the connection's
  busy timeout, instead of SQLite's default waits of up to 100 ms. Writers
  that hold the write lock without pause, one transaction straight after
  another, can still starve a build: its batch then fails as busy when the
  timeout expires. The partial index stays valid, and the build can try the
  batch again.

  While writers write the table, the build pauses between batches so that
  it holds the write lock at most half of the time (`max_duty_percent`,
  default 50): after a batch that read writers' changes, the next batch
  waits as long as that batch held the lock and its ack took. The ack's time
  counts in full, with its own wait for the write lock, so under load the
  build holds the lock for less than that share. The pause comes
  before the next batch's transaction, with no lock held, so waiting
  writers take the lock. Without writers there is no pause. A timeout or a
  stopped build during a pause leaves the build as between any two
  batches.

  Each batch aims to hold the write lock for at most its budget
  (`batch_budget_us`, default 40 ms) and sizes the next batch from the
  last one's time, commit included. Zova qualifies the build against
  limits measured with its benchmark on 1M-row tables: its longest lock
  hold, the commit's fsync included, at most 100 ms as the median over
  passes, without writers and with one writer at 25, 50 and 75% of its
  saturated rate. That is a qualification threshold, not a runtime
  guarantee: a slow fsync, a large row or a loaded machine can make
  a single hold longer.

## Status

`trackingStatus(table, physical_pages)` reads, in one transaction:

- the table's current name (none when orphaned), its tracking id and
  incarnation;
- the head and the floor (the oldest revision a consumer may still read);
- retained and reclaimable rows and bytes, and the budgets;
- whether enforcement is behind, and whether one revision alone is over a
  budget;
- how many writes this handle refused with backpressure;
- each consumer's acknowledged revision, lag, expiry and stale flag.

`physical_pages` also counts the pages of the log by walking them, so ask for
it only when you need it. From the command line:

```bash
zova tracking status orders.zova
```

```bash
zova tracking status --json orders.zova orders
```

## Statuses

| Status | Value | Meaning |
| --- | --- | --- |
| `ZOVA_TRACKING_BACKPRESSURE` | 113 | A write passed a hard limit; the statement was undone. |
| `ZOVA_TRACKING_EXPIRED` | 114 | The consumer expired; register it again. |
| `ZOVA_TRACKING_INCARNATION_CHANGED` | 115 | The cursor, or a stale consumer, is from an earlier tracking, history or registration; register again or read without the cursor. |
| `ZOVA_TRACKING_NOT_TRACKED` | 116 | The table is not tracked. |
| `ZOVA_TRACKING_ALREADY_TRACKED` | 117 | The table is already tracked. |
| `ZOVA_TRACKING_CONSUMER_NOT_FOUND` | 118 | No consumer has that name. |
| `ZOVA_TRACKING_ORPHANED` | 119 | The table was dropped; untrack it. |

## API names

| C ABI | Zig | Rust | Python | JavaScript | Go |
| --- | --- | --- | --- | --- | --- |
| `zova_database_track_table` | `trackTable` | `track_table` | `track_table` | `trackTable` | `TrackTable` |
| `zova_database_untrack_table` | `untrackTable` | `untrack_table` | `untrack_table` | `untrackTable` | `UntrackTable` |
| `zova_database_set_tracking_budgets` | `setTrackingBudgets` | `set_tracking_budgets` | `set_tracking_budgets` | `setTrackingBudgets` | `SetTrackingBudgets` |
| `zova_database_register_tracking_consumer` | `registerTrackingConsumer` | `register_tracking_consumer` | `register_tracking_consumer` | `registerTrackingConsumer` | `RegisterTrackingConsumer` |
| `zova_database_unregister_tracking_consumer` | `unregisterTrackingConsumer` | `unregister_tracking_consumer` | `unregister_tracking_consumer` | `unregisterTrackingConsumer` | `UnregisterTrackingConsumer` |
| `zova_database_tracking_consumer_expiry` | `trackingConsumerExpiry` | `tracking_consumer_expiry` | `tracking_consumer_expiry` | `trackingConsumerExpiry` | `TrackingConsumerExpiry` |
| `zova_database_read_tracking_page` | `readTrackingPage` | `read_tracking_page` | `read_tracking_page` | `readTrackingPage` | `ReadTrackingPage` |
| `zova_database_acknowledge_tracking` | `acknowledgeTracking` | `acknowledge_tracking` | `acknowledge_tracking` | `acknowledgeTracking` | `AcknowledgeTracking` |
| `zova_database_maintain_tracking` | `maintainTracking` | `maintain_tracking` | `maintain_tracking` | `maintainTracking` | `MaintainTracking` |
| `zova_database_reset_tracking` | `resetTracking` | `reset_tracking` | `reset_tracking` | `resetTracking` | `ResetTracking` |
| `zova_database_tracking_status` | `trackingStatus` | `tracking_status` | `tracking_status` | `trackingStatus` | `TrackingStatus` |

In JavaScript, `AsyncDatabase` offers every call on the worker thread pool.
In Rust, `SharedDatabase` offers them too. C pages and statuses are owned and
freed with `zova_tracking_page_free` and `zova_tracking_status_free`. Set
`zova_tracking_status.struct_size` before the call; `consumers` is an array of
pointers, NULL without consumers, and everything the status points to goes
with its one free.
