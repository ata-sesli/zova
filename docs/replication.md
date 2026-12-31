# Replication

Replication keeps one or more read-only copies of a Zova database, called
**standbys**, up to date with the database that is written to, called the
**source**. The source records every commit in a **history**: a numbered
series of **envelopes**, each an opaque byte string. A standby receives the
envelopes in order and applies them, so its contents follow the source's.

Replication is part of the 2.0 pre-releases as an **alpha surface**: names
and shapes may still change until 2.0.0-beta.1 freezes them (see
[API stability](../API_STABILITY.md)). It works only on a CWAL set. Every
native build offers it, and the browser package does not include it. Windows
has [limits of its own](concurrency.md#cwal-on-windows).

## What Zova does and does not do

Zova provides the local pieces: recording the history on the source, reading
envelopes from it, making and updating a standby, and turning a standby into
a writable database. It does **not** provide:

- **Transport.** Your program carries envelopes from the source to each
  standby: over a network, through a queue, by copying files, or any other
  way. Zova never opens a connection.
- **Orchestration.** Nothing starts producers, ships envelopes or applies
  them on a schedule; your program decides when.
- **Failover and fencing.** Zova does not detect that a source is gone, does
  not choose which standby takes over, and does not stop an old source from
  accepting writes. Promoting a standby is an explicit call, and making sure
  the old source no longer writes is your responsibility.

## Overview

On the source:

1. **Enable** replication on a CWAL set. This starts a history with a new
   history id.
2. Run a **producer**. It cuts new commits into envelopes, numbered
   1, 2, 3, ... within the history.
3. **Export a bootstrap** for each new standby: a copy of the set at some
   envelope number k.
4. **Read envelopes** after k and ship them to the standby.
5. Let the source know what each standby has received and applied, with an
   **acknowledgement**, so it knows which envelopes it can delete.

On each standby:

1. **Create** the standby from the bootstrap.
2. **Receive** each envelope (this makes it durable on the standby), then
   **apply** received envelopes.
3. Read it at any time through ordinary read-only handles.
4. If the source is lost, **promote** the standby into an ordinary writable
   set.

The examples below use the CLI. Each command has a C ABI function and a Zig
method, listed in [API names](#api-names); every native binding wraps the
same calls with its usual naming.

## Enabling and disabling

```bash
zova replication enable main.zova
zova replication enable --policy backpressure --retention-limit 8589934592 main.zova
zova replication disable main.zova
```

`enable` needs a database on files (an in-memory database returns
`ZOVA_MISUSE`) and a handle that has the set alone: no other handle, no
producer, outside a transaction. It checkpoints every member, protects every member file
(see [Member-file protection](#member-file-protection)), creates the
replication state and opens the set again. Enabling an enabled set does
nothing.

`disable` discards the history, removes the protection and returns the set to
ordinary CWAL, with the same preconditions. Existing standbys cannot follow
the set after that. If another process died in the middle of binding a store,
`disable` first undoes that bind, which returns the store file to the ordinary
layout. If another program has the store file open, or it cannot be written,
`disable` returns `ZOVA_BUSY` with a message that names the file, and
replication stays enabled.

A bind or a split on a replication-enabled set fails with
`ZOVA_COMMIT_SET_NEEDS_REPAIR`, and changes nothing, when a deleted database
left a `-zwal` file with commits at the store's name. Move that file away, or
delete it if you do not need its commits.

An enable or a disable that a crash or a power loss interrupts is finished or
rolled back by the next read-write open that has the set alone. One state
from earlier 2.0 pre-releases is not: a power loss inside their disable could
leave a member's header plain beside a `-zwal` file that still holds frames.
Every open refuses it with `ZOVA_COMMIT_SET_NEEDS_REPAIR`, naming the file;
copy out what the files hold with `zova salvage`.

Removing a store whose file is lost
([details](concurrency.md#removing-a-lost-store)) interrupts the history of a
source: the set opens and accepts writes, but the producer and envelope reads fail
with `ZOVA_REPLICATION_HISTORY_DISCONTINUITY` until you remint.

A standby whose store file is missing opens neither for its own handle nor
read-only: both fail with `ZOVA_NOT_ZOVA_DATABASE`, or `ZOVA_CANTOPEN` if the
file's directory is missing too, and name the file. An apply that meets one
fails the same way. Put the file back together with every `-zwal` and `-wal`
file that was beside it, without overwriting one that is already there. If the
file is lost, create the standby again from a new export.

A deleted replicating database can leave its `-zwal` file behind. If one with
commits is at the name of a file of the set, `enable` fails with
`ZOVA_COMMIT_SET_NEEDS_REPAIR`, names the file and changes nothing: the set
stays in use without replication. Move the file away, or delete it if you do
not need its commits, and enable again.

While replication is enabled, the set stays in CWAL mode. It can bind new
stores, also by a split, and unbind them. A bind or an unbind returns
`ZOVA_BUSY` while a bootstrap export is copying; try it again after the
export. The new store's file is protected from the bind on, like every
member's. The store joins the history at the next cut: that envelope holds a
bootstrap entry for it, with every page, including what the store received
before that cut. Standbys that follow the history add the store when they
apply the envelope and need no new export. A transaction that was prepared on
the store before that cut is in the envelope too, and resolves as usual. Binding one of the set's files to
another database is refused with `ZOVA_BOUND_STORE_INVALID`.

An unbound store leaves the history at the next cut: that envelope has no entry
for it, and a standby that applies the envelope deletes the store's file. A
standby reader that still has the store open keeps reading it until it lists
its members again. On the source, the unbound file becomes a plain store again,
as after an unbind without replication, once no handle of any set still holds
it; until then it keeps its protected layout, and the next read-write open,
bind or unbind finishes it. A store file that is missing, damaged or read-only
by then does not keep the database from opening: every later read-write open
tries again. Only after a crash in the middle of the unbind can a damaged file
still stop the open, as any member's can; move it away then. An unbind returns
`ZOVA_BUSY` while a prepared transaction holds the store, and while an earlier
unbind's file is not plain yet; the message names that file. So does a bind or
a split at that file's path. If you do not need the unbound store any more,
delete its file and the `-zwal` file beside it; the next unbind then goes
ahead. The store counts as deleted only if its folder can be read and has
neither the file nor its `-zwal` or `-wal` file. A bind takes the lowest free slot; into the slot of a store unbound
since the last cut, it returns `ZOVA_BUSY` until the next cut, so unbinding a
store and binding another in its place needs a cut between them.

**A store at the top of a removable drive.** While the drive is not mounted,
its mount point is an empty folder, so such a store looks deleted. If an
unbind of it was interrupted, connect the drive and open the database once
before you unbind, bind or split anything else. If another unbind went ahead
without the drive, the database does not finish the first one any more, and
the store keeps its protected layout when the drive comes back. If its
`-zwal` file has no commits, bind the store to the same database again, and
unbind it. If it has commits, that bind fails with `ZOVA_BOUND_STORE_INVALID`
and names both files, and no command of this version, `zova salvage`
included, can read the store: keep the store file and its `-zwal` file.
Opening the store by itself fails with `NotZovaDatabase` in both cases. A
store in a folder on the drive is not affected, because that folder is
missing while the drive is away.

`zova replication set` changes the policy and limits of an enabled set; every
handle applies them from its next write or checkpoint. `zova replication
status` reports the history id, the last envelope number, the copy lag, the
retained bytes, whether a producer is running and whether the history is
invalidated. `zova info` and `zova doctor` include the same section.

## Running the producer

```bash
zova replication produce main.zova
```

The producer opens the set with a handle of its own and takes the set's
producer lease; a second live producer returns `ZOVA_BUSY`, and the lease of a
producer that died is taken over. It runs until stopped (`SIGINT` or
`SIGTERM` for the CLI, on Windows Ctrl-C or Ctrl-Break, `zova_producer_stop` from any thread in the C ABI), and
stops by itself with `ZOVA_REPLICATION_HISTORY_INVALIDATED` or
`ZOVA_REPLICATION_HISTORY_DISCONTINUITY` when the history ends.

Commits made within the **minimum cut interval** (`--min-cut-interval`,
50 ms by default) share one envelope. A shorter interval makes envelopes
appear sooner and makes more of them.

**A shorter interval can make confirmations slower instead of faster.** A
standby receives, acknowledges and applies each envelope with disk syncs of its
own, however few commits the envelope holds. If the producer makes envelopes
faster than the standby can apply them, the standby falls further and further
behind, and waiting there for a commit takes longer and longer. In one
measurement (#420), with source and standby on the same disk, the standby
applied about 25 envelopes per second. With about 35 commits per second on the
source, a 10 ms interval overloaded it, and a prepare that waits for the
standby took more than five times as long as with 50 ms. With no other commits,
10 ms was only about 10% faster than 50 ms.

Before you shorten the interval, measure with your own disks and load. Under
that load, the applied position that `zova replication standby status` prints
must stay close to the last envelope number that `zova replication status`
prints on the source.

The producer keeps the set open, so `enable`, `disable` and `remint` wait for
it to close.

## Creating a standby

On the source, export a bootstrap into a directory that does not exist yet:

```bash
zova replication export --standby replica-1 main.zova /srv/bootstrap/replica-1
```

The export copies the live set while other handles keep committing, and
reports the envelope number k it corresponds to. With `--standby`, it also
registers that name for retention at k, so the source keeps every envelope
after k until the standby acknowledges or is forgotten. Without it, register
the standby with an acknowledgement before the source starts a new 64 MiB
segment, or the envelopes it needs may be deleted.

Move the bootstrap directory to the standby's machine, then:

```bash
zova replication standby create /srv/replica/main.zova /srv/bootstrap/replica-1
```

The standby path, its `-wal` and `-shm`, and `<path>-standby` must not exist.
If an export or create is interrupted by a crash, or fails after it began,
delete what it left and run it again: `create` refuses an incomplete
bootstrap with `ZOVA_REPLICATION_NEEDS_BOOTSTRAP`.

## Shipping and applying envelopes

The CLI has no receive or apply command, because transport belongs to your
program. Through the API:

- On the source, `zova_database_read_envelope` returns envelope k of a
  history. `ZOVA_REPLICATION_ENVELOPE_NOT_READY` means it is not cut yet; try
  again later. `zova_database_history_position` returns the history id and the
  last envelope number.
- On the standby, open one `zova_standby` handle (a second one returns
  `ZOVA_BUSY`). `zova_standby_receive` makes one envelope durable. Envelopes
  must arrive in order: a gap returns
  `ZOVA_REPLICATION_ENVELOPE_OUT_OF_ORDER`, and a repeat of one already
  received changes nothing. `zova_standby_apply` applies received envelopes
  in order, each atomically.

Receiving and applying are separate so that a standby can confirm durability
quickly and apply later. After any other error from receive or apply, close
the handle and open the standby again; opening runs recovery.

Ordinary handles open a standby's path read-only and see the last applied
envelope. A read-write open returns `ZOVA_REPLICATION_STANDBY`. On such a
read-only handle:

| Calls | Result |
|---|---|
| Queries, gets, scans and searches; index build status | Read the last applied envelope |
| Every change-tracking call, and every prepared-transaction call | `ZOVA_REPLICATION_STANDBY` |
| Any other call that writes, an online index build, enabling or re-minting replication | `ZOVA_READ_ONLY` |

## Positions and acknowledgements

A **position** is a history id (32 lowercase hexadecimal characters) plus an
envelope number k; k is 0 at the start of a history. A standby has two:
**received** and **applied**. `zova replication standby status` prints both,
and so do `zova info` and `zova doctor` on a standby.

Report a standby's positions to the source:

```bash
zova replication ack main.zova replica-1 <history-id> <received-k> <applied-k>
```

The source keeps every envelope after the lowest received position (or export
registration) of its registered standbys, up to the retention limit.
Positions only move forward. Up to 32 standby names can be registered.
`zova replication forget main.zova replica-1` stops keeping envelopes for a
standby that is gone.

## Commit tokens and waiting

A **commit token** lets a reader wait until a standby has caught up with a
write it knows about. Take one on the source after the write commits:

```bash
zova replication token main.zova
```

The token is 64 opaque bytes. It names an envelope that contains every commit
finished on the set before it was taken, on any handle. It is portable: store
it or send it to another process or machine. Taking one adds no work to
commits. The call itself takes the history's lock and reads its 16 KiB state
file, which it decodes again only when the file changed since the handle's
last read: about 30 to 50 µs on a desktop SSD, so a token after every commit
of a fast writer is a measurable share of its CPU. Right after an enable, a
token already names envelope 1: the enable's reopen adopts the new history in
main, and that adoption is the history's first commit. A token also covers
every prepare and resolution finished before it (docs/concurrency.md, "With
replication"). Taking one fails with `ZOVA_BUSY` in the rare case that another
process stopped in the middle of a commit: ask again.

A bind does not make a token wait or fail. From a bind until the next cut, a
token names that next cut (the last envelope number plus one): the bind's
commit leaves main with frames not yet cut, and that cut starts the new
store's stream, so it holds the store and every commit before the token.

On the standby, `zova_standby_wait` waits until the received or applied
position reaches the token, or until a timeout. Any thread can wait while
another thread receives and applies on the same handle.
`zova_replication_token_position` decodes a token, so a process without a
standby handle can compare it with positions it reads.

## Limits and policies

Two limits protect the source's disk:

- **Copy lag** (`--copy-lag-limit`, 1 GiB by default): committed WAL bytes the
  producer has not copied into the history yet. It grows when no producer
  runs or the producer falls behind.
- **Retention** (`--retention-limit`, 4 GiB by default): history bytes kept
  for registered standbys. Envelopes are deleted in whole 64 MiB segments, so
  the history can exceed the limit by about one segment.

The **policy** decides what happens at a limit:

| Policy | At the copy-lag limit | At the retention limit |
|---|---|---|
| `invalidate` (default) | The history is invalidated; writes continue. Every standby must be created again. | Standbys that still need the oldest segments expire (`ZOVA_REPLICATION_HISTORY_UNAVAILABLE` for them); the history stays valid. |
| `retain` | The WAL keeps growing. | Every segment a standby needs is kept. |
| `backpressure` | New write transactions fail with `ZOVA_REPLICATION_BACKPRESSURE` until the producer catches up. | New write transactions fail with `ZOVA_REPLICATION_BACKPRESSURE` until an acknowledgement or forget frees space. |

`retain` has no bound on disk use. `backpressure` turns a stalled producer or
standby into failed writes on the source.

## When a history ends

A history is **invalidated** by the copy-lag limit under `invalidate`, by a
change made to a member outside Zova (a **discontinuity**, see below), or by
`zova replication remint`. The status reports the reason, the last valid
envelope number and the time. Writes on the source continue, but the
producer and envelope reads fail, and no standby can continue.

`zova replication remint main.zova` starts a new history with a new id; it
needs the set alone. Every standby must then be created again from a new
bootstrap. Outstanding prepared transactions keep their holds and votes
across a remint, and resolve in the new history; their members stay held. A
prepare whose members no longer match fails the remint with
`ZOVA_PREPARED_MEMBER_CHANGED` before anything changes: abort it or repair the
set first. While a query is still open that was open when the same handle
prepared, the remint fails with `ZOVA_BUSY`: end the query and repeat it.
Resolving prepares does not need a valid history. Disabling
replication is refused while one is outstanding (`ZOVA_BUSY`). A standby of the
old history can still be promoted, and it holds the same prepares; running it
while the re-minted source keeps them is two primaries, which your
coordinator must fence (see "Failover and fencing" above).

## Promoting a standby

```bash
zova replication standby promote /srv/replica/main.zova
```

Promotion turns the standby into an ordinary writable CWAL set and reports the
last applied position of the old history. The promoted set does **not**
replicate: enable replication on it to start a new history, then create its
standbys from new bootstraps. Promotion writes none of the set's database
files; the first read-write open records the stores' new paths in main.
Promotion returns `ZOVA_BUSY`, changing nothing, while a reader has the
standby open. After a crash or another error (on Windows also `ZOVA_BUSY`
because another program has one of the standby's files open), open the standby
and promote again; if opening returns `ZOVA_REPLICATION_NEEDS_BOOTSTRAP`, the
set is already promoted. While a promotion runs, another handle that opens the
standby to apply or to promote it gets `ZOVA_BUSY`, and a read-only open returns
`ZOVA_BUSY` or waits until the promotion is done. After an interrupted one it returns
`ZOVA_COMMIT_SET_NEEDS_REPAIR`, and its message says how to finish the
promotion: promote the standby again, or, if the set is already promoted, open
it read-write once with no other handle open.

A transaction prepared on the source and unresolved at the promoted position
is prepared on the promoted set too, under the same id. It holds its members
there until it is resolved as its coordinator decided. Before a promotion,
`zova replication standby status` lists the ids open at the **applied**
position. Promotion applies every received envelope first, which can add or
remove ids. The list does not show that every vote reached the standby:
compare its received position with the prepares' tokens
([With replication](concurrency.md#with-replication)).

Until that first read-write open, the promoted set can be moved as a whole
directory. After it, the stores' paths in main are absolute, as for any bound
store.

Promotion does not stop the old source. Before you promote, make sure the old
source no longer accepts writes; otherwise both sets accept writes and their
contents diverge.

## Member-file protection

While replication is enabled, every file of the set (main and each bound
store) is kept in a protected layout, so that programs other than Zova cannot
open it and change it without the history noticing:

- Two header bytes are changed on disk, so the `sqlite3` shell, Python's
  `sqlite3` module and Zova builds without replication refuse the file as not
  a database, for reads and writes alike.
- Each file's WAL is named `<file>-zwal` instead of `<file>-wal`.

To copy a replication-enabled set as files, close every handle first and copy
every file, including each `-zwal` file, the node state file `<main>-node`,
and the `<main>-repl/` and `<main>-prep/` directories. Without `<main>-prep/`
the copy silently loses its outstanding prepared transactions; with it, a
read-write open of the copy is refused while any is outstanding
([Copies of a set with prepared transactions](concurrency.md#copies-of-a-set-with-prepared-transactions-fail-closed)).
`zova backup` and `zova compact` write an ordinary CWAL set with no history.
[Storage compatibility](storage-compatibility.md) describes the layout and the
enable and disable steps in detail.

## Unsupported cases

- **Foreign SQLite tools.** Opening a member file with anything but a Zova
  build with replication is refused by design. Do not remove the protection
  by hand.
- **Writes from outside Zova while no handle is open.** Replacing or editing a
  member file, or its WAL, while the set is closed is not supported. In most
  cases an open refuses a store file that was changed or replaced
  ([details](concurrency.md#a-store-file-that-was-replaced)); accepting the
  file with `zova relocate-stores` records a discontinuity. Otherwise the next
  read-write open checks on a best-effort basis: when it finds a
  mismatch it records a discontinuity, the open succeeds and writes continue,
  but the producer and envelope reads fail with
  `ZOVA_REPLICATION_HISTORY_DISCONTINUITY` until you remint. Because the check
  is best effort, it may not catch every such change. In particular, if a
  member's `-zwal` file still holds commits the history has not copied when
  the last handle closes or the process crashes, and that file is deleted or
  replaced before the next open, the open does not notice: those commits are
  missing from the history and the standbys, and no error is reported.
- **Restoring an old file copy** over a replication-enabled set is a write from
  outside Zova. Remint afterwards and recreate the standbys.

## Costs

Measured costs are not available yet. Commit throughput and latency with
replication enabled, envelope latency, and producer CPU use are measured in
Gate S row S5 (#370), which also confirms or changes the 50 ms default
minimum cut interval. This section will give those numbers.

The costs that follow from the design are:

- **Disk:** the history keeps envelopes up to the retention limit (4 GiB by
  default, plus about one 64 MiB segment), and the WAL can hold up to the
  copy-lag limit (1 GiB by default) not yet copied. Each database file of the
  set also has an archive of its copied pages in `<main>-repl/`. A cut empties
  an archive only once it holds more than 64 MiB, so an archive takes up to
  about 64 MiB after a cut, and more while no cut runs.
- **Latency to standbys:** a commit reaches an envelope after up to the
  minimum cut interval, plus the producer's copy, plus your transport.
- **Source restrictions:** enable, disable and remint need the set alone;
  enable and disable also need every file and directory of the set to be
  writable, and otherwise fail with `ReadOnly`, name the file and change
  nothing; the
  set cannot leave CWAL while replication is enabled; a bind or an unbind
  returns busy while a bootstrap export copies, and a bind into the slot of a
  store unbound since the last cut returns busy until the next cut.

## API names

In C, pass `zova_replication_options` by pointer (NULL selects every default)
and set `struct_size` in it and in `zova_replication_status`.

| Operation | C ABI | Zig | CLI (`zova replication ...`) |
|---|---|---|---|
| Enable | `zova_database_enable_replication` | `Database.enableReplication` | `enable` |
| Disable | `zova_database_disable_replication` | `Database.disableReplication` | `disable` |
| Change policy and limits | `zova_database_set_replication_options` | `Database.setReplicationOptions` | `set` |
| Status | `zova_database_replication_status` | `Database.replicationStatus` | `status` |
| New history | `zova_database_remint_history` | `Database.remintHistory` | `remint` |
| Last position | `zova_database_history_position` | `Database.historyPosition` | — |
| Read an envelope | `zova_database_read_envelope` | `Database.readEnvelope` | — |
| Export a bootstrap | `zova_database_export_bootstrap` | `Database.exportBootstrap` | `export` |
| Acknowledge | `zova_database_acknowledge_standby` | `Database.acknowledge` | `ack` |
| Forget a standby | `zova_database_forget_standby` | `Database.forgetStandby` | `forget` |
| Commit token | `zova_database_commit_token` | `Database.commitToken` | `token` |
| Decode a token | `zova_replication_token_position` | `replication.Token.decode` | — |
| Producer | `zova_producer_open`, `_run`, `_stop`, `_close` | `replication.Producer` | `produce` |
| Create a standby | `zova_standby_create` | `replication.Standby.create` | `standby create` |
| Open or close a standby | `zova_standby_open`, `zova_standby_close` | `replication.Standby.open`, `.close` | — |
| Receive, apply | `zova_standby_receive`, `zova_standby_apply` | `Standby.receive`, `Standby.apply` | — |
| Standby positions | `zova_standby_positions` | `Standby.positions` | `standby status` |
| Count of open prepared transactions | `zova_standby_open_prepared_records` | `Standby.openPreparedRecords` | `standby status` |
| Ids of open prepared transactions | `zova_standby_open_prepared_xids` | `Standby.openPreparedXids` | `standby status` |
| Wait for a token | `zova_standby_wait` | `Standby.wait` | — |
| Promote | `zova_standby_promote` | `Standby.promote` | `standby promote` |

The comments in `include/zova.h` give every call's preconditions and
statuses. [Replication envelope and segment format](replication-format.md)
specifies the bytes Zova writes; callers do not need it.
