# Zova storage compatibility

This document is the normative storage compatibility contract for `.zova` files.
It states what Zova promises about them across releases, what it
deliberately does not promise, and how a database moves from one storage format
to the next.

Migration behavior itself lives in the code. This document describes the
contract that `scripts/check-release.sh` enforces through
`zig build check-storage-compat`.

## Four independent versions

Zova reports four unrelated version numbers. Changing one never implies a change
in another.

| Version | Meaning | Declared in | Current |
| --- | --- | --- | --- |
| Package version | Zova release identity across every distribution channel | `src/version.zig` `package_version` | `2.0.0-alpha.4` |
| C ABI version | Compatibility of the exported C ABI and generated C | `src/version.zig` `abi_version_*` | `2.0.0-alpha.4` (`2.0.0` numeric components) |
| SQLite version | The vendored SQLite amalgamation, and separately SQLite's own file format | `src/version.zig` `sqlite_version` | `3.53.4` |
| Zova storage format | The layout of a `.zova` database, recorded in `_zova_meta.format_version` | `src/version.zig` `format_version` | `16` |

A SQLite upgrade does not change the Zova storage format and never requires a
Zova migration. A package or ABI release does not by itself change the storage
format either. Only `format_version` describes what a `.zova` file contains.

## The 1.x promise

- Every Zova 1.x release can migrate databases created by every earlier 1.x
  release.
- Format 9 is the only pre-1.0 format guaranteed a migration into 1.0.
  Databases created by released Zova 0.26.1 use format 9.
- Migration follows registered adjacent steps. The first RC therefore migrates
  format 9 through 9 → 10 → 11 and format 10 through 10 → 11.
- Formats older than 9 are unsupported legacy. They are rejected, not migrated.
- Downgrades are unsupported. No release migrates a database backward, and no
  release promises to open a format newer than itself.
- `_zova_meta.format_version` remains the sole authoritative Zova format value.

## What 2.0 opens and migrates

- Zova 2.0 opens storage format 16 only.
- It migrates the databases that 1.x releases wrote (formats 9 through 15), and
  format-16 databases without CWAL, which 2.0.0-alpha.1 and the browser package
  wrote. An experimental CWAL set of 1.6.0 must be clean first
  ([details](#commit-protocol-of-the-migrated-set)).
- No 1.x release opens a format-16 database, and there is no way back: keep the
  original until the migrated copy is proven.
- The 2.0 pre-releases may still change the storage format before 2.0.0.

## Opening a database never migrates

Migration is always explicit. `Database.open` reports the situation and refuses
rather than transforming anything:

| Format | Classification | Open result | C ABI status |
| --- | --- | --- | --- |
| Current format | `current` | opens | `ZOVA_OK` |
| From the earliest migratable format through the current one minus one | `migratable` | `MigrationRequired`, no mutation | `ZOVA_MIGRATION_REQUIRED` (`35`) |
| Older than the earliest migratable format | `unsupported_legacy` | `UnsupportedLegacyFormat`, no mutation | `ZOVA_UNSUPPORTED_LEGACY_FORMAT` (`37`) |
| Newer than this release | `unsupported_future` | `UnsupportedFutureFormat`, no mutation | `ZOVA_UNSUPPORTED_FUTURE_FORMAT` (`36`) |

Every one of these results leaves the file byte-identical, its `-wal` file
included: a refusing open neither checkpoints a WAL nor switches the journal
mode. No open path writes, attaches bound stores, or repairs a schema. Every
Zova 1.x database is `migratable`; its `MigrationRequired` carries the message
"this database was created by Zova 1.x; run `zova migrate`", in the C ABI's
error message and the CLI's open errors. Read-only opens follow the same
rules.

Since 2.0, the commit protocol recorded in `_zova_meta.commit_protocol`
decides how a current-format database opens:

| Format and `commit_protocol` | Open result | `zova format` / `zova doctor` / `zova info` `protocol` |
| --- | --- | --- |
| 16, `cwal-2` | opens as a CWAL set | `cwal-2` |
| 16, absent | `MigrationRequired`; the browser package opens it | `plain WAL (migrate required)` |
| 16, any other value | `UnsupportedZovaVersion` | `unsupported` |
| 15, `cwal-1` (Zova 1.6.0 experimental CWAL) | `MigrationRequired` | `cwal-1 (migrate required)` |
| 9 through 15, otherwise | `MigrationRequired` | `1.x (migrate required)` |

The history segments and standby envelopes of a replication-enabled set have
their own versioned format, specified in
[Replication envelope and segment format](replication-format.md).
[Replication](replication.md) explains how to use replication.

### Files of a replication-enabled set

Every file of a replication-enabled set, main and each bound store, is in a
protected layout (member-file protection P3) so that no opener outside Zova
can read or write it:

- Bytes 18 and 19 of the file's header (SQLite's write and read format
  versions) hold `3` on disk instead of `2`. SQLite refuses such a file as
  not a database before it writes anything, so the `sqlite3` CLI, Python's
  `sqlite3` module and Zova builds without replication refuse it, for reads,
  read-only URIs and writes alike. Zova's CWAL VFS reads the bytes back as
  `2` and stores them as `3`; WAL frames keep the true value `2`.
- Each file's WAL is named `<file>-zwal` instead of `<file>-wal`, so an
  opener outside Zova never finds the WAL or replays frames into the file.
  The `-shm` and CWAL sidecar files keep their names.
- A file copy of a replication-enabled set (taken with the set closed) must
  include every `-zwal` file, the node state file `<main>-node`, and the
  `<main>-repl/` and `<main>-prep/` directories. A copy without
  `<main>-prep/` silently loses its outstanding prepared transactions.
  `backupTo` and `compactTo` write an ordinary CWAL set with no history.
- A bootstrap directory (`exportBootstrap`) holds `position`, `prepared`
  (#414: the transactions prepared at its cut, also when there are none)
  and the member files; `Standby.create` refuses one without `prepared`.
  Its layout is in [Replication envelope and segment format](replication-format.md#bootstrap-directory).
  No file of the set changes: the export pins live only in the shared
  page and in locks on `<main>-repl/producer`.
- A standby's apply record names the transactions prepared at its applied cut
  in bytes that were reserved zeros, and `<main>-standby/prepared/<xid>` holds
  each one's images (#416; `docs/replication-format.md`, "Record store"). A
  build without #416 refuses a standby with one open. Promotion writes them
  as ZPREP v1 sidecars in `<main>-prep`.

Zova detects the layout once when it opens a file, from the raw header bytes.
A set without replication keeps SQLite's own layout.

`enableReplication` runs on a CWAL writer with the set alone. If a deleted
database left a `-zwal` file with commits at the name of a file of the set, it
fails with `CommitSetNeedsRepair` and changes nothing. If the process cannot
write a file or directory of the set, it fails with `ReadOnly` and changes
nothing. Otherwise it goes on in this order:

1. Remove any leftover `<main>-repl/` directory.
2. Write the node state `<main>-node` with role `enabling` and a new history
   id as `current` (main's own id, if any, becomes `base`, history adoption
   pending).
3. Checkpoint every member with `TRUNCATE`; if a checkpoint cannot complete,
   the enable is rolled back and fails.
4. Protect each store, then main: rename a WAL to `-zwal`, sync the
   directory, write `3` into bytes 18/19 and sync the file.
5. Create the replication state file `<main>-repl/state`.
6. Write the node state with role `enabled`: the commit point of the enable.

No step writes a page of main: `commit_protocol` stays `cwal-2`. Main adopts
the new `history_id` later, in a commit of its own that never waits; until
then the node state accepts main's id if it is `current` or `base`.

A bind or a split on a replication-enabled set makes the same check for the
store's file before it creates or writes anything.

`enableReplication` first undoes a bind that died (its store is listed only by
the pending key), or fails with `Busy` and leaves replication off.

`disableReplication` does the same (the store is then protected as well), or
fails with `Busy` and leaves replication on. Then it writes role `disabling`,
removes `<main>-repl/` (the history ends there), checkpoints every member,
removes the protection of each store and then main (sync the `-zwal` file, write `2` into bytes 18/19 and
sync the file, rename `-zwal` to `-wal`, sync the directory), and writes
role `disabled`. The `-zwal` file is synced before the header because the
checkpoint truncated it without a sync. Earlier 2.0 pre-releases wrote the
header first: a power loss there could leave a plain header beside a
`-zwal` file whose checkpointed frames came back, which every open refuses
with `CommitSetNeedsRepair`.

A set whose main is protected or has `<main>-repl` but has no node state
(a copy made without Zova, or a lost `<main>-node`) fails with
`CommitSetNeedsRepair`. An open that finds any other combination (a role,
protection or state file out of step) treats it as an enable or disable a crash stopped. A
read-only open fails with `CommitSetNeedsRepair`; the next read-write open
that has the set alone rolls it back to a set without replication, history
discarded, before it opens. A read-write open while another handle has the
set returns `Busy`. Binding any file of a replication-enabled set to another
database is refused with `BoundStoreInvalid` before anything is written. An
enabled set can bind new stores, protected from the bind on, and unbind
them, and it stays in CWAL mode until replication is disabled. An unbound
store's file gets the plain layout again once no handle holds it; until then
main's `_zova_meta` key `cwal_pending_unbind` lists it, and a writer's next
reconcile finishes it (docs/replication-format.md). An open fails with
`BoundStoreInvalid` on a malformed value of that key. The key is part of
format 16 and needs no migration.

A new native database is format 16 and a one-member `cwal-2` set; an in-memory
database has no commit protocol. A backup, compact copy, restored file or
converted SQLite file is a `cwal-2` set too. The browser package has no CWAL:
it creates format-16 databases without the key and refuses formats 9 through 15
with `MigrationRequired`.

### Databases without CWAL

A format-16 file without the `commit_protocol` key was written by
2.0.0-alpha.1, as a plain-WAL database or as any backup or compact copy, or it
was exported by the browser package. Native builds do not open one, read-only
opens included. The open fails with `MigrationRequired`
(`ZOVA_MIGRATION_REQUIRED`, `35`), and the message is "this database does not
use the cross-file commit protocol; run `zova migrate <source>
<destination>`". It changes no file.

- `zova migrate` writes a CWAL copy of the whole set
  ([details](#commit-protocol-of-the-migrated-set)).
- `zova restore` reads such a file as a backup and writes a CWAL copy.
- `zova info`, `zova format` and `zova doctor` report it as
  `plain WAL (migrate required)`, and `zova salvage` reads it.
- Format probes report it as `migratable`, in native builds.
- A 2.0.0-alpha.1 create or switch to CWAL that was interrupted leaves such a
  file, unless the switch had committed: then the next read-write open
  finishes it.

Probing is separate from opening and is always safe: `zova format` and
`probeDatabaseFormat` open a read-only raw SQLite connection (through Zova's
CWAL VFS for a file of a replication-enabled set), read only the
identity metadata required for classification, and never write. `zova format`
and `zova doctor` report the `protocol` row above from the same kind of raw
probe, so a database that open refuses still reports what it is.

## Migrating formats 9 through 15 to format 16

A migration runs offline, writes only to a new destination, and leaves the source
untouched. Probe first, then migrate.

### CLI

```sh
zova format app.zova
zova migrate --dry-run app.zova app-format-16.zova
zova migrate app.zova app-format-16.zova
```

`zova format` prints the source format, the current format, the earliest
migratable format, the compatibility class, and the recommended action. Add
`--json` for machine-readable output. `zova migrate` accepts `--json`,
`--no-verify`, `--dry-run` and `--progress`; verification is on by default and reopens the migrated destination set through the full open path.
The result reports the destination's `commit_protocol`.

#### Damaged sources

Before the first format step, migration runs SQLite's `quick_check` on the copy
of main and of every store. A damaged file ends the migration with `Corrupt`
(`ZOVA_CORRUPT`, exit code `4`). The message names the source file and the first
finding. The source is unchanged and no destination is left. Restore the file
from a backup and migrate again: `zova salvage` does not read formats 9 to 15.

The check comes first because a step can hide the damage. The step from format
10 to 11 copies the rows of the object tables into new tables and drops the old
ones with their indexes. When a table lacks a row that its index still has,
because a page write never reached the disk, those indexes are the only sign of
the loss. Up to 2.0.0-alpha.2, such a migration succeeded without the row.

`--no-verify` (`ZOVA_MIGRATE_NO_VERIFY`, and the same option in every binding)
skips the verification of the finished copy. It skips the check before the steps
only for a file in which no step builds a table again from its rows:

| File | Checked with `--no-verify` | Table that is built again |
| --- | --- | --- |
| Format 9 or 10, main or store | Yes | The object tables, by the step to format 11 |
| Format 11 to 15, a main that has bound stores | Yes | The list of its stores, by the step to format 16 |
| Format 11 to 15, a store, or a main that never had one | No | None |

Without the check, damage in such a file is copied as it is. `zova check --deep`
of the new database finds it; `zova check` without `--deep` finds a missing row,
but not an older row in place of a newer one.

SQLite cannot check a whole file without the application if a virtual table uses
the application's own tokenizer, or a `NOT NULL` generated column its own function.
The migration of such a file ends with `SqliteError`. Use `--no-verify` for it: the
tables that a step builds again are still checked, the rest is copied as it is. The
application's own collations need nothing, except in an index on a table that a
step builds again (see [below](#your-own-schema-on-zovas-tables)). Rows without
a parent in the application's own foreign keys need nothing either. They are
copied as they are.

`quick_check` reads the whole file and counts the entries of each index, but it
does not compare them with the rows. Migration therefore also runs
`integrity_check` on each table that a step builds again, which does. Any other
table in which an older row took the place of a newer one is copied as it is,
with its indexes; `zova check --deep` still finds that in the new database.

No check can find damage that leaves the file consistent: an old table page
together with its old index pages, or an old value in a column that no index
holds.

#### Your own schema on Zova's tables

A migration changes no view, trigger, index or foreign key of the application.
This also holds for those that name one of Zova's tables that a step builds
again: the object tables of formats 9 and 10 (`_zova_objects`, `_zova_chunks`,
`_zova_object_chunks`) and the list of stores of formats 9 to 15
(`_zova_bound_stores`). Triggers and indexes on those tables are created again
from their own text, after the rows are written. No trigger of the application
fires during the migration, on any of Zova's tables.

Up to 2.0.0-alpha.2, a migration dropped every trigger and index of the
application on those tables. A view, trigger or foreign key that named one of
them could make the migration fail, or name a missing table afterwards.
Triggers on `_zova_meta` fired for Zova's own writes. A later migration does not
repair a file that such a release has migrated: drop those objects there and
create them again.

These cases need a change by the application:

- An index, on a table that a step builds again, that sorts by the application's
  own collation or calls its own function. Zova cannot build it. The migration
  is refused with `SqliteError` (`ZOVA_SQLITE_ERROR`) before anything is copied,
  also with `--no-verify`, and the dry run reports it. The message names the
  file, the index and the table. Drop the index, migrate, then create it in the
  new database.
- An index on the `object_epoch`, `vector_epoch` or `graph_epoch` column of
  `_zova_bound_stores`. Format 16 does not have these columns, so the migration
  is refused in the same way. So is an index with a name in double quotes that
  is a column in only one of the two formats, such as `"object_epoch"` or
  `"slot"`: SQLite reads the double-quoted name of a missing column as text, so
  the index would hold something else. The same holds for `"encoding"` in an
  index on `_zova_chunks`, a column that format 14 added. Zova looks only for the
  name in double quotes, so it also refuses an index that has it in a comment.
- An index, table or view named `_zova_object_chunks_chunk_hash_idx`. Format 13
  has an index of Zova's with this name. The migration of formats 9 to 12 is
  refused in the same way: drop yours, migrate, then create it under another
  name. In formats 11 and 12, a file with such an index is no valid Zova
  database, and the error is `NotZovaDatabase`.
- A view or trigger that reads a column that format 16 does not have. It is
  copied as it is, and SQLite reports the missing column when it is used, unless
  the name is in double quotes: then SQLite reads it as text. For a trigger on
  `_zova_bound_stores` that is the next write to the list, such as a bind, which
  then fails: drop the trigger first. The other way round, `"slot"` or
  `"encoding"` in double quotes was a text and is the column afterwards.

Zova's tables are private, and a later format can change them again. Prefer
Zova's calls over SQL that names them.

#### Progress

On a terminal, `zova migrate`, `zova backup` and `zova compact` show one
progress line on stderr. `--progress` writes the same lines when stderr is not a
terminal. With `--json --progress`, stderr carries one JSON object per line:

```json
{"cli_json_version":1,"event":"progress","command":"migrate","phase":"copy","member":"main","slot":0,"done":1024,"total":4113}
```

The final result object on stdout is unchanged and has no `event` field.
`slot` is the bound store's slot, as `Database.listStores` and
`zova_database_list_stores` report it, which tells apart several stores of one
kind; it is 0 for `main` and the whole-set phases. Text lines show it as
`slot N`. A migrated store reports the slot the migrated set gives it.
Output is throttled to whole-percent changes. Progress is reported by phase:

| Phase | Member | Unit |
| --- | --- | --- |
| `copy` | `main`, `object_store`, `vector_store`, `graph_store` | SQLite pages of the source member |
| `migrate` | as for `copy` | format migration steps |
| `verify` | `null` (whole set) | stored objects, chunks, vectors and KV entries |
| `publish` | `null` (whole set) | member files, bound stores first |

Migration and backup copy each member in batches of 1024 pages. `compact` runs
`VACUUM INTO` as a single statement, so its main copy reports only its start
and end, also when it has to copy main twice; so do the bound stores that
backup and compact inline. A set with a
store not named `default` is copied as a set, one file per store: `compact`
then copies each member in batches like backup and compacts each copy
afterwards. Verification
counts every item the same, so one large object advances it by one.

In Zig, set `progress` on `MigrateOptions`, `BackupOptions` or `CompactOptions`
to a `ProgressCallback`. Returning an error from the callback (conventionally
`error.Interrupt`) cancels the operation through the same cleanup as any other
failure at that point: a cancelled migration leaves the source set unchanged
and creates no destination files, and a cancelled backup or compaction removes
its destination. The last migration event follows the commit of the
destination set, so an error returned from it is ignored.

The C ABI adds `zova_database_backup_with_progress`,
`zova_database_compact_with_progress` and `zova_database_migrate_with_progress`.
Their request structs carry a `zova_progress_fn` callback and its `user_data`;
the migrate request also carries the extension fields of
`zova_database_migrate_with_extensions`. A non-zero return from the callback
cancels the operation, which then fails with `ZOVA_INTERRUPTED`. The C layer
forwards the first event of each phase and member, whole-percent changes and
the event that completes the group, so verification does not call back once
per item. A null callback behaves like the existing functions, which are
unchanged.

The bindings wrap the same functions:

| Binding | Backup and compact | Migrate | Cancel |
| --- | --- | --- | --- |
| Rust | `backup_to_with_progress`, `compact_to_with_progress` on `Database` and `SharedDatabase` | `migrate_database_with_progress` | return `ControlFlow::Break(())`; a panic cancels and resumes after the call |
| Go | `BackupToWithProgress`, `CompactToWithProgress` | `MigrateDatabaseWithProgress` | return an error, which the returned error wraps; a panic resumes after the call |
| Python | `progress=` on `backup_to`, `compact_to` | `progress=` on `migrate_database` | raise; the exception is re-raised after the call |
| JavaScript | `{ progress, signal }` on `AsyncDatabase.backupTo`, `compactTo` | `{ progress, signal }` on `AsyncDatabase.migrateDatabase` | abort the `AbortSignal`, or throw from the callback |

In JavaScript the callback runs on the event loop after the native work has
reported the event, so cancellation takes effect at the next event; every event
is delivered before the promise settles.

#### Dry run

`zova migrate --dry-run <source> <destination>` creates and modifies nothing.
It runs the same classification, destination and source/bound-store preflight
checks as a real migration, using the same code, and reports:

- every file the migration would write (the main database and each bound store
  as `<destination stem>.<objects|vectors|graphs>.zova`, with the store's name
  before `.zova` for a format-16 source), whether each destination or the
  `<destination>.migration-recovery` directory already exists. A format-16
  source uses no such directory: `recovery_directory` is `null` with `--json`,
  and an empty string in Zig;
- each member's SQLite `page_size`, `page_count` and `freelist_count`, the bytes
  the copy writes (`page_count × page_size`), and the free space on the
  destination filesystem (`unknown` on platforms other than macOS and 64-bit
  Linux);
- every installed extension, whether Zova bundles it or it needs a `.zovaext`
  bundle passed with `--extension`, and whether the supplied bundles satisfy
  it.

The dry run exits `0` when the migration would pass these checks. Otherwise it
exits with the code the migration would return for the same failure (`3` for
format, destination, bound-store and extension failures), naming the first failing
check as `failure` (an error name such as `DestinationExists`,
`BoundStoreInvalid` or `ExtensionUnavailable`, or `InsufficientSpace` when the
copied pages exceed the free space). If Zova can say more, such as which index
stands in the way, it follows as `reason:`, and with `--json` as
`failure_message`, which is otherwise `null`. With `--json` the report is one
object on stdout with `"dry_run": true` and `"status"` set to `"ok"` or
`"would_fail"`.

Migration copies every page, free pages included, so free pages are carried
into the destination as is. When the report shows a large `free_bytes`,
`zova compact` before migrating produces a smaller copy. Format steps can add a
little more on top of `copy_bytes`, so treat it as a lower bound. The dry run
does not lock the source, copy data, check it for damage, or run post-migration
verification; a migration can still fail on a write error, on a damaged source
or on verification of the migrated data.

In Zig, `zova.planMigration(allocator, source, destination, options, registry)`
returns the same plan as a `MigrationPlan`, with `failure` set to the error
`migrateDatabaseWithExtensions` would return from those checks. Right after the
call, `zova.takeErrorDetail(failure)` returns the text, if there is one.

### Commit protocol of the migrated set

A migration writes the destination set with the cross-file commit protocol
(CWAL, `commit_protocol = 'cwal-2'`), every member in WAL mode.

On Windows the destination needs NTFS and a path within the limits of
[CWAL on Windows](concurrency.md#cwal-on-windows). The
browser package keeps its own journal mode. Verification runs
on the staged set before CWAL is enabled, and enabling it creates no lock
files: the first open of the destination creates them. In the destination
each binding row's `epoch` is the store's own `<kind>_epoch`, which the set
reads instead of the row.

Every 1.x format-9 to format-15 file is a source, whatever its journal mode:

- a rollback-journal (DELETE) or plain-WAL set migrates as before. Migration
  reads it through read-only connections while it holds SQLite's write lock on
  main and every store. A write that runs elsewhere, to any of them, gives
  `Busy`. A set with a rollback journal can be read-only for this process:
  migration then holds SQLite's shared lock, which keeps every commit out as
  well. A file in WAL mode that this process cannot write gives `ReadOnly`,
  with a message that names the file, because no lock that this process could
  take would keep a commit out. Copy the set to a place where you can write it
  while no program has it open, or migrate it as a user who can write it.
- a Zova 1.6.0 CWAL set (`commit_protocol = 'cwal-1'`, made by a build with
  `-Dexperimental-cwal`) migrates only when it is clean: no member has a
  non-empty `-wal` file. Migration takes the 1.6.0 writer lock
  (`<main>-cwal-writer`) for the cleanliness check and the copy, so a 1.6.0
  writer still holding the set gives `Busy`. It reads every member through
  SQLite's `immutable=1` mode, never writing a source file. The lock file is
  created beside the source if it is missing. Where this process cannot create
  it, the set still migrates, and gives `Busy` if a 1.6.0 writer created the
  file during the copy. The `cwal-1` key, marker tables
  and `application_id` are removed in the copy before the format-16 step.
- a `cwal-1` set with unrecovered transactions (a member with a non-empty
  `-wal`) is refused with `NoMigrationPath` (`ZOVA_NO_MIGRATION_PATH`, `38`)
  and nothing is written. Open it once with the Zova 1.6.0 build that created
  it, close it cleanly, then migrate.

A Zova 2 (format 16) database without CWAL is a source too: a plain-WAL set or a backup that 2.0.0-alpha.1 wrote, or a
database file exported by the browser package.

- It can have up to 30 stores under any name. The destination has each one in
  a file of its own, `<destination stem>.<objects|vectors|graphs>.<name>.zova`,
  with every table that was in the store file.
- Migration takes SQLite's write lock on main and every store while it copies.
  A write that runs elsewhere gives `Busy`. The source must be writable, and
  its files keep their bytes. A file of it that this process cannot write gives
  `ReadOnly`, since its lock cannot be taken.
- A set whose switch to CWAL committed but was interrupted right after gives
  `CommitSetNeedsRepair`: open it once for writing, which finishes the switch.
- There is no recovery directory. A migration that is interrupted leaves files
  whose names end in `.unfinished`, which can be deleted, and possibly finished
  store files, but no destination main file; delete those before you repeat it.

A CWAL set of format 16 is refused with `NoMigrationPath`: it needs no
migration. One of a newer format is refused with `UnsupportedFutureFormat`. For
both `NoMigrationPath` refusals the C ABI error message, the bindings' error
message and the CLI say which case it is and what to do. In Zig,
`zova.migrationRefusal(source)` returns the `MigrationRefusal` (`zova2` or
`unrecovered_cwal`, each with a `message()`) after `NoMigrationPath`, or null
for any other failure.

### C ABI

```c
#include <zova.h>

zova_message message = {0};
zova_database_format_info info = {0};
zova_database_probe_format_request probe = {
    .path = "app.zova",
    .out_info = &info,
    .out_error_message = &message,
};
zova_status status = zova_database_probe_format(&probe);
/* info.compatibility == ZOVA_FORMAT_MIGRATABLE, info.format_version == 9 */

zova_database_migrate_request migrate = {
    .source_path = "app.zova",
    .destination_path = "app-format-16.zova",
    .flags = 0, /* ZOVA_MIGRATE_NO_VERIFY skips destination verification */
    .out_error_message = &message,
};
status = zova_database_migrate(&migrate);
```

A source with no registered path to the current format returns
`ZOVA_NO_MIGRATION_PATH` (`38`).

Migration verifies the destination with every installed extension. If the
source has a non-bundled extension installed, `zova_database_migrate` cannot
load its code and returns `ZOVA_EXTENSION_UNAVAILABLE` without publishing a
destination. Use `zova_database_migrate_with_extensions` (Zova 1.3.0 and newer),
which takes the same source, destination and flags plus trusted `.zovaext`
bundle paths and plugin descriptors linked into the host process:

```c
const char *bundles[] = { "networkit.zovaext" };
zova_database_migrate_extensions_request migrate = {
    .source_path = "app.zova",
    .destination_path = "app-format-16.zova",
    .extension_bundle_paths = bundles,
    .extension_bundle_count = 1,
    .out_error_message = &message,
};
status = zova_database_migrate_with_extensions(&migrate);
```

### Rust

```rust
use zova::{migrate_database, probe_format, MigrateOptions};

let info = probe_format("app.zova")?;
assert_eq!(info.compatibility, zova::FormatCompatibility::Migratable);
migrate_database("app.zova", "app-format-16.zova", MigrateOptions::default())?;
```

### Python

```python
import zova

info = zova.probe_format("app.zova")
assert info.compatibility is zova.FormatCompatibility.MIGRATABLE
zova.migrate_database("app.zova", "app-format-16.zova")  # verify=True by default
```

### Go

```go
info, err := zova.ProbeFormat("app.zova")
if info.Compatibility != zova.FormatMigratable {
    return fmt.Errorf("unexpected compatibility: %v", info.Compatibility)
}
if err := zova.MigrateDatabase("app.zova", "app-format-16.zova"); err != nil {
    return err
}
```

The zero-value `zova.MigrateOptions` verifies the migrated destination; set
`NoVerify: true` to skip it.

### JavaScript / TypeScript

```ts
import { migrateDatabase, probeFormat } from "zova-js";

const info = probeFormat("app.zova");
if (info.compatibility !== "migratable") throw new Error("cannot migrate");
migrateDatabase("app.zova", "app-format-16.zova"); // verify defaults to true
```

`asyncProbeFormat` and `asyncMigrateDatabase` are the promise-returning variants.

### Extensions in the bindings

From 1.4.0, the bindings can also migrate a database with a
non-bundled extension installed. Each migrate call takes the same trusted
bundle paths and trust store as that binding's open call and routes them to
`zova_database_migrate_with_extensions`. Empty options behave exactly like a
plain migration, and a bundle that fails loading or trust checks fails the
migration without publishing anything. Plugin descriptors linked into the host
process remain a C ABI feature.

| Binding | Call |
| --- | --- |
| Rust | `migrate_database_with_extensions(source, destination, MigrateOptions, &ExtensionOptions)` |
| Go | `MigrateDatabaseWithExtensions(source, destination, MigrateOptions, ExtensionOptions)` |
| Python | `migrate_database(source, destination, *, verify=True, extension_bundles=None, trust_store_path=None)` |
| JavaScript | `migrateDatabase(source, destination, verify, extensions)` and `AsyncDatabase.migrateDatabase(source, destination, verify, extensions)` |

## Operational rules

These rules follow from the implementation and are worth planning around before
running a migration.

- **The destination must not exist.** Neither the destination main database nor
  its bound-store siblings may already exist; a migration reserves each of them
  before copying anything. Pre-existing files are never deleted by cleanup.
- **Bound stores migrate as one logical set.** A database with bound object,
  vector, and graph stores produces destination siblings named
  `<destination-stem>.objects.zova`, `<destination-stem>.vectors.zova`, and
  `<destination-stem>.graphs.zova` in the same directory as the destination.
- **Staging needs room.** Each member is copied into
  `<destination>.migration-recovery/` and transformed there. Reservation and
  publication use hard links on the destination filesystem; retained links are
  ownership witnesses, not additional data copies. The filesystem must support
  hard links (for example APFS, ext4, or NTFS). Unsupported filesystems fail
  without publishing a destination. Budget free space roughly equal to the size
  of the whole source set. The recovery directory is removed after success.
- **The source is locked while staging runs.** Migration takes a write lock on
  main before planning the bound set, so no writer can unbind or rebind a
  store mid-flight, and on every store before it reads one, so no commit over
  several files is copied in part. Concurrent writers receive `Busy`/`Locked`
  rather than causing a torn snapshot.
- **Publication is ordered.** Bound stores are published first and the main
  database last, as the commit marker. A published main database can therefore
  never be missing or half-migrated stores.
- **Interruption recovery.** A terminated process can leave empty destination
  reservations, published bound stores, and the recovery directory. Stop all
  migration processes and other users of these destination paths first. Keep
  the recovery directory and destination together, and run the following from
  the matching Zova source checkout/package (Python 3, standard library only):

  ```sh
  python3 scripts/recover-migration.py /path/to/destination.zova
  ```

  On Windows use `python` if `python3` is unavailable. The script checks the
  entire set before removal. It compares device/inode identity with retained
  hard links, rejects symlinks and unexpected contents, and refuses to delete
  replaced/unrelated destinations. Before main publication it removes only
  owned output, after which the original migration command can be retried.
  After main publication it keeps the completed output and removes only
  witnesses. Never hand-publish a staged file or delete files by wildcard.
  Do not open the published main until migration/recovery cleanup completes:
  its retained hard link is an ownership witness, not another database to use.
  If recovery refuses, preserve the files and investigate; do not force-delete
  the destinations. An interruption before the ownership marker is written
  can leave an empty recovery directory; after confirming no migration is
  running, an empty directory can be removed with `rmdir`. This procedure
  covers process termination, not a guarantee against filesystem/power failure.
  It does not identify leftovers from older versions without ownership witnesses.
- **Extensions.** Every adjacent migration step leaves extension-owned tables
  unchanged. Normal open-time extension compatibility validation applies to the
  migrated destination, exactly as it does when opening any database.

## Free-page reclamation (format 13)

Format 13 adds the private index `_zova_object_chunks_chunk_hash_idx` on
`_zova_object_chunks(chunk_hash)` to every main database and object store.
Chunk deletion checks whether any manifest row still references a chunk, and
SQLite's foreign-key check on `_zova_chunks` asks the same question; without
the index both scan every manifest row. Open validates the index's exact
definition, so a format-13 file that lacks it, or a format-11 or format-12 file
that has it, is rejected as not a valid Zova database.

SQLite's `auto_vacuum` mode is fixed when a file's first table is created and is
not part of the storage format: both `none` and `incremental` are valid from
format 13 onward. Zova does not vacuum automatically; files in incremental mode keep
deleted pages on the freelist until an explicit reclaim releases them.

| Operation | Resulting `auto_vacuum` |
| --- | --- |
| `Database.create` (file or `:memory:`), `createObjectStore`, `createVectorStore`, `createGraphStore`, and `split*` stores | `incremental` |
| `compactTo` / `zova compact` (each member) | `incremental` |
| `migrateDatabase` / `zova migrate` | unchanged from the source |
| `backupTo` / `zova backup`, `restoreFrom` / `zova restore` | unchanged from the source |
| `convertSqliteToZova` | unchanged from the user file |

A file whose mode is `none`, including every database migrated from an earlier
format, becomes incremental by running `zova compact` and using the compacted
copy.

`zova reclaim [--json] [--max-pages <n>] <file.zova>` releases free pages in
place from the main database and every bound store whose mode is
`incremental`. Each step is its own short write transaction of at most 1024
pages, so readers and other writers are blocked only between steps; with
`--max-pages`, the command stops after releasing that many pages in total. The
report lists, per member, `auto_vacuum`, `page_size`, `pages_released`,
`bytes_released` and `free_pages_left`, and points `none` members at
`zova compact`. In Zig, `Database.reclaimSpace(.{ .max_pages, .step_pages })`
returns the same per-member counts in a `ReclaimResult`; it fails with
`ObjectTransactionActive` inside an open transaction, and with `Busy` while a
write outside one still runs on the handle. The C ABI exposes it as
`zova_database_reclaim`, and the bindings as `reclaim_space` (Rust and Python),
`ReclaimSpace` (Go), and `reclaimSpace` (JavaScript `Database` and
`AsyncDatabase`). Reclaim does not change any logical data.

## Per-chunk compression (format 14)

Format 14 adds an `encoding` column to `_zova_chunks` in every main database
and object store. It records how each chunk's `data` is stored:

| `encoding` | Stored `data` |
| --- | --- |
| `0` | the raw chunk bytes; `length(data) = size_bytes` |
| `1` | one LZ4 block that decodes to the chunk bytes; `length(data) < size_bytes` |

`chunk_hash` remains the SHA-256 of the uncompressed chunk bytes and
`size_bytes` their length, so object IDs, chunk hashes, manifests and
deduplication do not depend on whether a chunk is compressed. Every read path
decodes a chunk before checking its hash, and a block that fails to decode or
decodes to bytes with a different hash is reported as object corruption.

Compression is off by default. It is a per-handle setting that is not stored
in the database: after `Database.setObjectCompression(.lz4)` (C:
`zova_object_set_compression`), each new chunk that handle writes is stored
LZ4-encoded only when the block is smaller than the chunk; otherwise it is
stored raw. Chunks that already exist are never re-encoded, and a handle with
compression off still reads compressed chunks.

The 13 → 14 step adds the column with default `0` and replaces the stored
`_zova_chunks` definition with the format-14 text, using SQLite's
`writable_schema` procedure for constraint changes that every existing row
already satisfies. It does not rewrite chunk rows, so every migrated chunk
stays raw. Open validates the exact `_zova_chunks` definition, so a format-14
file without the column, or a format-13 file with it, is rejected as not a
valid Zova database.

## Journal mode of a bound set

The storage format records no journal-mode policy: each member of a bound set
keeps its journal mode in its file header, as SQLite stores it. Since 2.0,
every member of a native set uses WAL and the cross-file commit protocol
below. Zova creates the main database and every
store in WAL mode, a bind or split puts the store in WAL mode before it
records the binding, and a backup or compaction leaves every member of its
copy in WAL mode. So does converting a SQLite file.

The rollback journal is not a supported native configuration. An open
refuses a native database or set with any member out of WAL mode, a single
file included, with `BoundStoreInvalid` and a message that names the member
and its journal mode. It changes no file and never converts a member.
Read-only opens and the diagnostics (`zova doctor`, `zova check`,
`zova info`) refuse such a set the same way; an open from read-only media,
which reads every member with SQLite's `immutable=1`, and salvage are not
checked. No supported native build writes such a set: recreate it,
for example by migrating its 1.x original or restoring a backup made by a
supported build. The browser package keeps its own journal mode, and none of
this applies there.

`backupTo` and `zova backup` copy a set at one point in time: one read covers
main and every bound store.

Zova 1.x created bound stores in rollback-journal mode, which kept a
multi-file commit atomic, and did not refuse WAL on a set with bound stores. A
1.x set in any mix of journal modes is still a migration source (see above),
and migration writes every member of the new set in WAL mode.

## Cross-file commit markers (format 15)

Format 15 reserves the on-disk markers of an experimental cross-file commit
protocol (CWAL) for bound sets in WAL mode. The protocol is optional within
format 15 and off unless a set enables it. A set that enables it records it in
three places:

| Marker | Where | Value |
| --- | --- | --- |
| `_zova_meta` key `commit_protocol` | main | `cwal-1` |
| `_zova_cwal_marker` table | every member (main and each bound store) | `create table _zova_cwal_marker(k integer primary key, txn integer not null, mask integer not null)` |
| SQLite `application_id` header field | main | `0x5A435731` (ASCII `ZCW1`) |

Enabling sets `commit_protocol` before it creates any marker table, and
disabling drops every marker table before it clears the key, so a marker table
never exists without the key. Open validation enforces that rule:

- `commit_protocol` is absent or exactly `cwal-1`;
- a `_zova_cwal_marker` table must have exactly the definition above, and in
  main or an attached store it requires main's `commit_protocol` key;
- `commit_protocol` without marker tables is valid; it is an interrupted enable
  or disable.

A `commit_protocol` value other than `cwal-1` names a commit protocol this
release does not know, such as a later protocol version, and is refused with
`UnsupportedZovaVersion` (`ZOVA_UNSUPPORTED_ZOVA_VERSION`, `32`). Any other
combination is rejected as not a valid Zova database.

A plain open of a CWAL set could checkpoint a partly written cross-file commit
into a member's database file. Zova therefore reads main's `application_id`
from the raw file header before SQLite opens it, and again through SQLite
after opening, because a just-committed value can still be only in the WAL.
Builds without CWAL (the browser package, and every 1.x package) have no CWAL
open path, so open, logical inspection and migration refuse a file with the CWAL
`application_id` with `UnsupportedZovaVersion` (`ZOVA_UNSUPPORTED_ZOVA_VERSION`,
`32`), and the refused connection does not checkpoint. The browser package's
`importPersistent` is the one exception: it accepts a finished CWAL copy in a
single file, and removes the `application_id`, the `commit_protocol` key and
the marker tables from its own copy before it opens it. Native builds
open such a set through the protocol. Releases that predate format 15 classify a CWAL set as
`unsupported_future` and refuse it as well.

The 14 → 15 step changes only `_zova_meta.format_version`. A migrated set
starts without any CWAL marker.

## Named bound stores and persistent slots (format 16)

Format 16 lets a database bind several stores of each kind, up to 30 in any
mix of kinds, and gives every store a persistent cross-file commit (CWAL)
member slot. It changes only main's `_zova_bound_stores` table:

```sql
create table _zova_bound_stores (
  role text not null check (role in ('object_store', 'vector_store', 'graph_store')),
  name text not null check (length(name) between 1 and 32 and name not glob '*[^a-z0-9_]*' and substr(name, 1, 1) glob '[a-z]'),
  slot integer not null unique check (slot between 1 and 30),
  path text not null,
  store_id text not null check (length(store_id) = 64),
  bound_set_id text not null check (length(bound_set_id) = 64),
  epoch integer not null check (epoch >= 0),
  created_at_unix integer not null,
  primary key (role, name)
)
```

- `name` is the store's name within its kind: 1 to 32 lowercase ASCII
  letters, digits and `_`, starting with a letter. `default` is the name used
  when a caller gives none.
- `slot` is the store's member slot, unique across all kinds. Main is slot 0
  and has no row. A bind takes the lowest free slot, and a slot becomes free
  only once an unbind has removed the store's row. On a replication-enabled
  set, a bind into the slot of a store unbound since the last cut returns
  `Busy` until the next cut ends that store's stream. The limit is
  `SQLITE_MAX_ATTACHED = 30`, with which every Zova build compiles SQLite, since
  main is not attached. A bind when all 30 slots are taken fails with
  `BoundStoreLimit` (`ZOVA_BOUND_STORE_LIMIT`, `64`) and leaves the store file
  untouched.
- `epoch` replaces format 15's three per-kind columns. A CWAL set neither
  writes nor reads the column: the store's own `<kind>_epoch` alone is the
  epoch (#310). Only a set without CWAL, as 2.0.0-alpha.1 could write, mirrors
  the store's value there. So `zova doctor` reports `<kind>_epoch_mismatch`
  only for such a set.
- A store's own epoch must be a whole number from 0 to 9223372036854775806.
  `zova check`, with or without `--deep`, and `zova doctor` name the store whose
  epoch is missing (`missing_<kind>_epoch`), cannot be read
  (`<kind>_epoch_unreadable`) or is something else (`<kind>_epoch_invalid`), and
  exit with code 4. An open accepts such a store, and it can still be read, but
  every write to it fails. So does a call that returns
  its epoch, such as `listStores`, unless the epoch is only too large. The error
  names the store. To repair a missing or invalid epoch, unbind the store and
  bind it again: that sets the epoch to 0 and keeps the store's data. Do not do
  so for an epoch that cannot be read: the bind can fail with `Corrupt`, and
  then the store stays out of the set. Use `zova salvage`.
  `zova check` and `zova doctor` run SQLite's `quick_check` first, and
  `zova check --deep` its `integrity_check`. When that fails, the file has
  damage that SQLite notices without reading the epoch, and the command names
  the file and stops there.
  A backup or compact into one file has no store epoch; with `--store-files`
  the copy keeps a malformed one, and one that cannot be read either stays so in
  the copy or makes the command fail.
  `zova salvage` copies a store whose epoch is malformed or cannot be read, and
  gives every store a new one. It copies nothing out of `_zova_meta`, so it
  accepts any damage in that table that leaves the store's identity readable.
  When SQLite's check of the store's whole file fails for that damage, the copy
  may lack data or hold old data: a page that a disk error replaced by an older
  version of itself looks sound, only that check can notice it, and it fails
  already. Salvage then reports `store_file_check_failed` with the store's
  file, also in a dry run, and calls the set partially recoverable. Every other
  failed check of a store's file, and every one of main's, stops salvage. A
  stale page that leaves the file's structure whole is not noticed by any check.
  A store whose identity cannot be read is not recognized as a store, and every
  command refuses the set. A salvage of a set that Zova refuses to open cannot
  read all its files at one commit, and reports `one_moment: false`.

The 15 → 16 step rebuilds the table inside the step's transaction. Each
format-15 row becomes the `default` store of its role, slots follow the kind
order over the roles present (objects, vectors, graphs: 1, 2, 3 when all three
are bound), and `epoch` takes the row's own kind column, which migration
preflight has already checked against the store. A store whose own epoch is
missing, not a whole number from 0 to 9223372036854775806, or cannot be read
takes the row's value in the migrated copy, and the source stays as it is. A
valid epoch that differs from the row's still stops the migration with
`BoundStoreInvalid`. For an epoch that cannot be read, the copy gets a new index
of `_zova_meta`, and SQLite checks the table. If the epoch can be read then, it
counts as any other. If the damage is in the table itself, the migration stops
with `Corrupt`, names the store, and writes nothing. No other command copies a
1.x set in that state: restore the store from a backup.
Store files otherwise change only in their `format_version`. A file without
bound stores changes only in `_zova_meta.format_version`.

`zova migrate` treats the epochs of a format-16 set without CWAL in the same way,
with one difference: in WAL mode the files of such a set do not commit together,
so the epochs are not compared, and a store keeps its own valid value. Damage in
the table itself stops it too, and `zova salvage` copies the set.

Zova 1.x releases classify format 16 as `unsupported_future` and refuse it
with `UnsupportedFutureFormat`.

### Commit protocol `cwal-2`

A format-16 set with CWAL records `commit_protocol = 'cwal-2'`. It
keeps format 15's marker table definition and `application_id` (`0x5A435731`),
so builds without a CWAL open path still refuse the file before SQLite opens
it. What changes is the meaning of a marker row's `mask`: bit `s` is the
member in slot `s` (main is bit 0, each store the `slot` of its
`_zova_bound_stores` row), not the member's position in a list of bound kinds.
Open validation accepts `commit_protocol` absent or exactly `cwal-2`, and a
native open then refuses a database without it (see
[Databases without CWAL](#databases-without-cwal)).

- A `cwal-1` set, made by a Zova 1.6.0 build with `-Dexperimental-cwal`, is
  refused with `MigrationRequired` (`ZOVA_MIGRATION_REQUIRED`, `35`) before
  any of its files is written. `zova migrate` copies a clean one forward; see
  "Commit protocol of the migrated set".
- Zova 1.6.0 builds read `cwal-2` as an unknown protocol and refuse it with
  `UnsupportedZovaVersion`. A 1.6.0 experimental CWAL build is not supported
  against a 2.0 set.

#### Prepared-transaction outcomes and sidecars

A `cwal-2` set can prepare a transaction under a coordinator's 128-bit id and
commit or abort it later (an alpha 2.0 interface, #410; see
[Prepared transactions](concurrency.md#prepared-transactions)). Format 16
records that state in two places:

| Marker | Where | Value |
| --- | --- | --- |
| `_zova_cwal_outcome` table | every member, created with its marker table | `create table _zova_cwal_outcome(xid blob primary key, outcome integer not null) without rowid` |
| `<main>-prep/<xid>.zprep` | next to main, one file per outstanding prepare | ZPREP v1 sidecar (below) |
| `<main>-prep/<xid>.zprep-retired` | next to main, replication-enabled sets only | a resolved prepare's ZPREP v1 sidecar, renamed (#411) |

- An outcome row records a resolved id: `outcome` is `1` (committed) or `2`
  (aborted). A prepare inserts its committed row on its lowest write member
  as part of the prepared images, so a commit records it atomically; an
  abort inserts its aborted row on the same member. Ids are never reused,
  even after a row is deleted ("forgotten").
- An unbind copies the store's rows into main's table, in the commit that takes
  the store out of the list; a row that main has stays. A bind deletes the rows
  that the store brings, before the store joins the set. So an id can have more
  than one row, in a set that alpha.4 or earlier bound a store to as well. While
  the id is held, the row in the lowest member that the transaction writes
  decides, or main's; without a hold, the row in the lowest member. A forget
  deletes them all in one commit.
- The outcome table follows the marker table's rules: it requires main's
  `commit_protocol` key, must have exactly the definition above, and is
  dropped with the marker tables when CWAL is disabled. A member without it
  is valid (sets written before it existed, including the retained format-16
  fixtures); such a member cannot take part in a prepare.
- A sidecar exists from the moment a prepare is durable until its outcome is
  recorded. `<xid>` is the id as 32 lowercase hexadecimal digits. A file
  ending in `.zprep.tmp` is a prepare that failed before its commit point and
  is removed by the next opener that has the set alone. A copy of a set taken
  with the set closed must include `<main>-prep/`.
- Only a sidecar that does not exist counts as absent (#416). One that cannot
  be read now (no descriptor, no memory, an I/O error) fails the call with
  `CantOpen` and changes nothing; repeat the call. One that is damaged fails
  it with `CommitSetNeedsRepair`, a read-write open of the closed set
  included. In both cases the hold stays. So it does when the sidecar of a
  held, unresolved prepare is removed by something other than Zova: while the
  set stays open the id reads as `prepared` and its resolution fails with
  `CommitSetNeedsRepair`. Once every handle has closed, nothing is left to
  show that the prepare existed.
- A sidecar is removed, and its directory synced, before its hold goes. A
  resolution does this after its outcome is durable, so a `CantOpen` from it
  can also follow a recorded outcome. A
  failed prepare that cannot remove its sidecar keeps its hold, and recovery
  then decides by the file: prepared if it is there, else never prepared.
- On a replication-enabled set a resolution renames the sidecar to
  `<xid>.zprep-retired` instead of removing it, after its outcome commit and
  before it releases the hold, so that a cut whose snapshot still holds the
  prepare can read its images (`docs/replication-format.md`). It is deleted
  once the history's durable open set no longer has the id and no hold has
  it and no live bootstrap export pins retired sidecars (#414), by the cut that stores that
  open set or by a writer's open; enabling, re-minting and disabling
  replication delete all of them. It is never a live sidecar: a read-write
  open, the installation check and the outstanding-prepare refusals ignore
  it.
- `zova info` and `zova doctor` report `prepared_retired_sidecars`
  (`retiredPreparedSidecars`): the ids with a `.zprep.tmp` or a
  `.zprep-retired` file, each id once even if it has both, never counting a
  live sidecar. The count is diagnostic only; deletion follows the rules
  above, never the count.
- A sidecar belongs to the installation of main it was prepared on: the
  device number, inode number and birth time in its header (the birth time
  tells a file created in place of main from main where the file system
  reuses inode numbers, as ext4 does). A file-level copy, a restore, or a
  move across file systems gives main a new identity; a rename within one
  file system does not. While a live sidecar names another installation, a
  read-write open is refused with `CommitSetNeedsRepair`, whose detail names
  the ids, before it reads or changes any file, so two copies never act as
  the same prepared participant. Nothing is discarded. A read-only open
  succeeds and holds nothing; `zova info` and `zova doctor` list the
  outstanding ids and the installation each belongs to, and salvage reports
  them and carries none into its output. Only the original installation can
  resolve them. A copy without live sidecars opens as a set of its own.
- A writer's open releases every hold whose outcome is already recorded (a
  resolver that died between its outcome commit and its release), removing
  the sidecar first.
- A membership change cannot remove a slot a prepared transaction writes or
  reads, nor detach one it writes (`Busy`) until the prepare is resolved.
- Replication cannot be disabled while a prepared transaction is outstanding
  (`Busy`). A replication history re-mint keeps every prepare (#489).

A ZPREP v1 sidecar is little endian and immutable once renamed into place,
with one exception: enabling replication (#416) and re-minting its history
(#489) replace the store identities, and so the checksum, of an outstanding
prepare's sidecar, with the same layout and an atomic replacement
(`docs/replication-format.md`, "Enabling over outstanding prepares" and
"Re-minting over outstanding prepares"):

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 8 | magic `ZOVAPREP` |
| 8 | 4 | version, `1` |
| 12 | 4 | header size, `96` |
| 16 | 16 | prepared-transaction id |
| 32 | 8 | marker transaction number |
| 40 | 4 | write-member mask (bit `s` = slot `s`) |
| 44 | 4 | read-member mask |
| 48 | 4 | number of member records (one per write member) |
| 52 | 4 | flags, `0` |
| 56 | 8 | main's device number when prepared |
| 64 | 8 | main's inode number when prepared |
| 72 | 8 | main's birth time when prepared, in nanoseconds since the epoch; `0` where the file system reports none |
| 80 | 16 | reserved, zero |

Then one 64-byte record per write member in ascending slot order: slot (4),
page size (4), the member's page count after the transaction (4), image count
(4), store identity (16), base page count (4), base freelist trunk (4), base
freelist count (4), base schema cookie (4) and base hash (16).

The store identity names the store a write member was at the prepare. It is
the first 16 bytes of BLAKE3 in key-derivation mode (`derive_key`) with the
context string `zova ZPREP v1 store identity`, over 40 bytes: the store's
32-byte store ID (the binary value of the 64 hexadecimal digits in its
`_zova_meta` `store_id`), then the member's replication incarnation as an
unsigned 64-bit little-endian integer (`0` on a set without replication).
Main (slot 0) records all zeros, the sentinel for "no store identity"; main
is covered by the installation identity instead. A sidecar written by a
generic CWAL caller that supplies no store IDs records the sentinel for
every member. In a Zova set every bound store must supply its store ID: a
prepare that writes a store whose ID is missing or invalid, or whose digest
is all zeros, is refused (`Misuse`) before anything is held. These digests
are permanent test vectors:

| Store ID (32 bytes) | Incarnation | Store identity |
| --- | --- | --- |
| all `00` | `0` | `59b3b2d497dfec4c14ac0cc7fceb39f1` |
| `00 01 02 … 1f` | `1` | `166a7f4bde1e8434e7bade42cc0c06ba` |
| all `ff` | `0x0123456789abcdef` | `f3e97fb0cb20bde459617faa93cfcb45` |

A resolution checks the store identity of each member it writes before it
writes anything: a commit, every write member; an abort, the lowest write
member, which records its outcome. Another store at the slot, another
incarnation of the same store, or a store ID that can no longer be read
refuses the resolution with `PreparedMemberChanged`
(`ZOVA_PREPARED_MEMBER_CHANGED`, `111`); nothing is applied, and
the sidecar, the hold and any earlier record stay, so a retry once the
original store is back resolves it. A replication promotion writes each
outstanding prepare's sidecar with the store identities of the promoted set,
after it has verified the source's (#416; `docs/replication-format.md`,
"Promotion"). Enabling replication replaces identities at incarnation 0 with
those in the new history, after it has verified them. A history re-mint
replaces them with those at incarnation 0 and then with those in the new
history, after it has verified them (#489). Store identities are never
regenerated from whichever store occupies a slot.

The base identity describes
the member as the prepare found it, as logical page content (a checkpoint
or the protection of a replication-enabled set does not change it): its page
count, the freelist trunk, freelist count and schema cookie from page 1
(header offsets 32, 36 and 40), and the first 16 bytes of a BLAKE3 hash. The
hash covers every page the images replace or the final size removes, in
ascending page order: first the bytes of each page, then each page's number
(4, little endian) in the same order. In page 1, bytes 24-27 (file change
counter) and 92-99 (version-valid-for and SQLite version number) are hashed
as zeros: a standby's copy may differ from its source in exactly these 12
bytes (`docs/replication-format.md`), so a promoted standby computes the same
hash as the source. Every other byte of page 1, and every byte of every other
page, is hashed as it is. Pages past the base page count, and
SQLite's pending-byte page, are not hashed. These digests are permanent test
vectors (4096-byte pages):

| Pages hashed | Base hash |
| --- | --- |
| none | `af1349b9f5f9a1a6a0404dea36dcc949` |
| page 1 with byte `i` = `i mod 251`, then page 7 with every byte `5a` | `c7186b86f5b9292435770a0cc4782948` |

A sidecar records the hash its prepare computed, and its resolution
recomputes it, so both must use this layout. Format 16 is unreleased; two
earlier development layouts differ: one hashed each page's number before its
bytes, and the next hashed page 1 with its 12 counter bytes (until #416).

Upgrade restriction for development builds: resolve every outstanding
prepare before replacing a build that predates this layout. A sidecar left
by such a build fails a commit resolution's base check
(`PreparedMemberChanged`); the commit applies nothing and keeps the sidecar
and the hold, so the transaction stays prepared. Zova never turns that
failure into an abort, and an encoding change is never a reason to reverse
a coordinator's durable decision: if the coordinator decided to commit,
commit the transaction with the build that prepared it. Abort the
transaction only if the coordinator decided to abort; an abort applies
nothing and does not check the base, so it succeeds on either build.

A commit
resolution checks that every write member still has this identity before it
applies anything; on a mismatch it applies nothing, keeps the sidecar and
fails with `PreparedMemberChanged` as well.
Each record is
followed by its images, each a page number (4) and the page's bytes, in
ascending page order. The file ends with a CRC-32C (Castagnoli) of every
byte before it. An opener that finds a sidecar it cannot read refuses the
set.

### Change tracking objects (format 16, internal)

[Change tracking](change-tracking.md) (#408) keeps a net-change log per tracked
table in private objects of main. The public calls that track a table create
them; the objects themselves are not a public interface. They are part of
format 16, not a format change, and open validation checks them:

- `_zova_ct_state` and `_zova_ct_consumers` must both be absent or both have
  their exact definitions. `_zova_ct_state.id` (an `AUTOINCREMENT` key, so an
  id is never reused) is the table's tracking identity; the object names use
  it, not the table name.
- For every `_zova_ct_state` row `<id>`: the log `_zova_ct_log_<id>`, its
  index `_zova_ct_log_<id>_rev`, the summary table `_zova_ct_rev_<id>` and the
  triggers `_zova_ct_<id>_li`, `_lu`, `_ld` and `_e` must exist.
- No other `_zova_ct_*` table or index, or trigger named `_zova_ct_<digits>*`,
  may exist; every consumer row must name a registered id; counters must be
  non-negative, the floor at most the head revision, and no enforcement may
  be left half done.

A database failing any rule is refused with `NotZovaDatabase`: a tracking
object is never dropped or recreated on open.

Lifecycle:

- Renaming a tracked table keeps its id and history; capture follows the
  table through its capture triggers (`_zova_ct_<id>_*` on the table), which
  SQLite moves with it. Dropping or adding a non-key column keeps tracking.
- Dropping a tracked table drops its capture triggers with it. The registry
  row, log and consumers stay, as an orphan: status reports no table, and
  reads and registration fail with `Orphaned` until the orphan is untracked,
  which removes every object of the id. A new table of the same name is
  another table: it is untracked until tracked, under a new id. Rebuilding a
  table (create, copy, drop, rename) therefore orphans its history.
- Resetting a table's history starts a new incarnation: every consumer must
  register again.
- Backups and file copies carry the objects; the copy keeps tracking.
  `zova salvage` does not copy them, so salvaged tables come out untracked,
  without history; its report names that under `left_out`.
- Migration from formats 9 through 15 never meets them (they did not exist).
- A connection must attach a tracker before writing a tracked table. Without
  one the capture triggers refuse the write (their functions are missing or
  refuse), so writes are never accepted unlogged.

### Online index build state (format 16, internal)

An [online index build](online-index.md) (#412) keeps its durable state in one private table
of main, created by the first build. It is part of format 16, not a format
change. Builds are for tables in main only: a table in a bound store or an
attached database is refused with `InvalidArgument` before anything is
written (#476 tracks other members' tables, after 2.0).

```sql
create table _zova_index_builds(
  name text not null collate nocase primary key,
  table_name text not null,
  tracking_id integer not null,
  owns_tracking integer not null check (owns_tracking in (0, 1)),
  phase text not null check (phase in ('building', 'finishing')),
  target_sql text not null,
  consumed integer not null check (consumed >= 0),
  batches integer not null check (batches >= 0)
) without rowid, strict
```

One row per build, written by its start transaction and updated by every
batch's write transaction: the index and its table, the table's tracking id
(`_zova_ct_state.id`) and whether the build owns that tracking (it tracked
the table itself), the phase (`finishing` from the last batch until the
build's consumer and owned tracking are removed, after which the row is
deleted; also from a cancellation's first transaction until its cleanup),
the target `CREATE INDEX` statement, the last log revision consumed and the
batch count.

While a build runs, its index exists as an ordinary partial index whose
`WHERE` clause is the build's coverage: every SQLite connection maintains
it and the query planner can use it like any partial index. A build that
fails or is interrupted leaves its row and that valid partial index;
dropping the index lets a later build of the same name replace the row.
A cancellation deletes the index's entries from the top a batch per write
transaction, lowering the coverage in the same transaction, so its index is
a valid partial index at every commit too; its row is in `finishing` with
an index statement that is not the target.

Open validation: `_zova_index_builds` must be absent or have exactly the
definition above, and no other `_zova_ib_` object may exist in main (the
start transaction's stub table never outlives it). A row need not name an
existing index. A database failing either rule is refused with
`NotZovaDatabase`.

## Copying a bound set

`backupTo`, `compactTo` and `restoreBackup` (`zova backup`, `zova compact`,
`zova restore`) copy a set with a store not named `default` as a set: main
into the destination and each store into its own new file beside it,
`<stem>.<objects|vectors|graphs>.<name>.zova`, bound to the copied main. A set
whose stores are all named `default` is copied into one file: each store's
object, vector and graph storage goes into the destination's main, and the copy
has no bound stores. `restoreBackupToMemory` always copies that way.

On native builds a copy is a CWAL set of its own, also when its source is an
in-memory database, and so is the file
`convertSqliteToZova` writes. It takes over no commit marker, prepared
transaction or replication history from its source. CWAL uses SQLite's
`application_id` of the main file, so a value the application stored there is
replaced in the copy.

- **Moving a copy.** A copy without store files opens at any place. The main
  file of a copy with store files records their full paths, so after a move
  run `zova relocate-stores`. If the copy was never opened before the move, the
  command warns that nothing shows the file is the newest copy of the store:
  only closing an open set records that.
- **Opening a copy** writes the `-cwal-*` coordination files beside it, also
  read-only. On a read-only medium it opens without them; in a read-only
  directory they must exist already.
- **Where a copy may be written.** Writing a copy needs no CWAL support from
  the file system, so on Windows a backup, compact copy or restored file can go
  to a drive that is not NTFS, such as an exFAT USB stick. Opening it there
  fails with `ZOVA_UNSUPPORTED_FILESYSTEM`; copied to an NTFS drive it opens.

A restore also reads a [database without CWAL](#databases-without-cwal). The
restored file is a CWAL set.

Other handles can commit while a set is copied. The copy holds one committed
state of every member.

A backup or compaction returns `Busy`, and writes no file, while a write outside
a transaction still runs on the same handle, such as an `insert` whose
`returning` rows are not all read. Read the rows or reset the statement first.
A backup inside a transaction returns `Busy` as well when that transaction has
uncommitted changes in any file of the set; one that only read does not stop it.
Neither a prepared transaction nor another handle's write stops a backup or a
compaction.

A single-file compaction holds the read it copies the stores in until they are
all copied, so the write-ahead logs cannot be reset meanwhile and can grow when
other handles write. `VACUUM INTO` reads main before that read starts. When
another handle commits to main in between, the compaction copies main a second
time, page by page, and compacts that copy into another new file. That takes
longer, and for a while needs disk space beside the destination for a full copy
of main and the compacted one; so does every compaction into store files, and
one that starts while the handle itself has a query open, as `VACUUM INTO`
cannot run then. The copy then holds what that query reads. The
second pass of a single-file compaction runs on a connection of its own: it
fails with `SqliteError` when an index of main uses an SQL function the
application registered, and then the compaction leaves no file. A commit that
only writes to stores causes no second pass.

The single-file copy holds only Zova's own storage of each store. Since 2.0.0
it refuses a set with a table, index, view or trigger in a store file that Zova
does not own (a name that starts with neither `_zova_` nor `sqlite_`), such as
a table an application created there: it fails with `Misuse` (`ZOVA_MISUSE`,
`16`) and a message that names the store and the object, before it writes any
file. Earlier releases dropped such a table from the copy without a report.

No trigger of the application fires while a copy is made, also not for a
restore into memory. The copy keeps the triggers, and they fire for its later
writes. Up to 2.0.0-alpha.2, the application's triggers on Zova's tables in the
main file fired while a single-file copy wrote the stores into it: one that
logs added rows to the copy, and one that aborts made the copy fail with
`Constraint`.

The store-files option copies an all-`default` set as a set, so each store
file keeps every table in it. It is off by default; a set without bound stores
copies the same either way. `restoreBackupToMemory` holds every store inline
and fails with `InvalidArgument` when it is set.

| API | Option |
| --- | --- |
| Zig | `store_files` on `BackupOptions`, `CompactOptions`, `RestoreOptions` |
| C ABI | `ZOVA_BACKUP_STORE_FILES`, `ZOVA_COMPACT_STORE_FILES`, `ZOVA_RESTORE_STORE_FILES` in `flags` |
| CLI | `--store-files` on `zova backup`, `zova compact`, `zova restore` |
| Rust | `store_files` on `BackupOptions`, `CompactOptions`, `RestoreOptions` |
| Go | `StoreFiles` on `BackupOptions`, `CompactOptions`, `RestoreOptions` |
| Python | `store_files=True` on `backup_to`, `compact_to`, `restore_backup` |
| JavaScript | trailing `storeFiles` argument of `backupTo`, `compactTo`, `restoreBackup` |

The flags are new bits in the existing `flags` fields, so no request struct
changes. A library without them refuses the bits with `ZOVA_INVALID_ARGUMENT`.
The browser package copies inline and does not take the option.

A migration copies each store file whole, so it keeps such a table. Since
2.0.0 `zova salvage` keeps it too: it copies the tables, readable rows,
indexes, views and triggers an application created in each store file into the
salvaged store of the same kind and name, writes a set whose store files hold
any as a set even when every store is named `default`, and counts them per
store in its report (`store_user_sql`), with rows it could not copy as
skipped. Earlier releases' salvage dropped them. They also dropped every
key-value entry, the payloads of graph edges, `PRAGMA user_version` and the
`AUTOINCREMENT` counters without a word in the report; those are now copied, in
main and in each store file. They skipped every row of a table with a generated
column and rows that refer to a later one, gave new rowids to tables without an
`INTEGER PRIMARY KEY` and new keys to graph nodes and edges, and could leave an
FTS5 table without its index.

### Names a deleted database used

A database that was deleted without its companion files can leave commits, or
the state of its replication, at its name. `backupTo`, `compactTo` and
`restoreBackup` fail with `DestinationExists` (`ZOVA_DESTINATION_EXISTS`) before
they write anything when one of these is there:

- a non-empty `-wal` or `-journal` at the name of any new file,
- a `-zwal` with commits, the WAL of a replicating database, at the name of any
  new file,
- a `-prep/` directory with a prepared transaction that was neither committed
  nor rolled back (`<id>.zprep`), at the name of the new main file,
- a `-cwal-own` at the name of a new store file, when it names another database
  than the copy's as the one the deleted store belonged to, or
- a `-node` file, a `-repl/` directory or a `-standby/` directory at the name of
  the new main file. A replicating database leaves the first two, also when it
  was closed cleanly, and a standby leaves the third. A copy beside them would
  not open, or not read-only.

`convertSqliteToZova` writes no store file. It fails in the same way for a
`-wal`, a `-journal`, a `-zwal`, a `-prep/` directory and the files of the last
item. The message names the file or directory, and Zova never changes or deletes
it. Delete it if you no longer need what it holds, or use another name.

A `-wal` or `-journal` is worth a look first. If the database was only moved or
renamed, its last commits may be in no other file than that `-wal`, and a
`-journal` undoes a transaction that a crash left half written. Move the file
back beside its database, under the database's name, and open that.

`zova migrate` of formats 9 through 15 fails in the same way, and its dry run
reports the failure. Earlier releases did not look: the first open could then
replay the left `-wal` into the migrated file, whose contents were those of the
deleted database.

A `-prep/` directory that is empty or holds only finished prepares, and a
`-zwal` file that is empty or has only its 32-byte header, are not refused. A
`-zwal` file with commits always is, also when the deleted database file already
held them: without that file Zova cannot tell. A `-prep/` directory that Zova
cannot read fails with `CantOpen`.

`Database.create` fails with `DestinationExists`, too, but only beside:

- a non-empty `-wal` or `-journal`,
- unresolved prepared transactions,
- a `-standby/` directory,
- a `-repl/` directory, with or without its `-node` file, or
- a `-node` file together with a `-zwal` with commits, which a replicating
  database leaves when it is killed.

It writes nothing then, and the message names what is there. The new database
would not open beside most of these, and its first open would delete a `-repl/`
directory that has its `-node` file, with the archived history in it.
(2.0.0-alpha.1 did that, or failed with other errors and left the new file
behind.) Beside a `-zwal` with commits but no
`-node` it succeeds, but `enableReplication` on that database fails with
`CommitSetNeedsRepair` and changes nothing until the leftover file is moved
away or deleted. So does a bind of a store at such a name into a
replication-enabled set. In 2.0.0-alpha.1 the failed call leaves a database that no
open accepts; it opens again once the leftover file is moved away.

Creating a store file (`createObjectStore`, `createVectorStore`,
`createGraphStore` and a split) fails with `DestinationExists` beside a
non-empty `-wal` or `-journal` only, before anything is written.

Through 2.0.0-alpha.3, `create`, creating a store file and
`convertSqliteToZova` deleted a left `-wal` or `-journal` without a word. A
program that deletes only the `.zova` file after a crash and then creates it
again now has to delete the `-wal` and `-journal`, too.

## What a migration preserves

A migration preserves the logical database. User SQLite schema and rows are
copied unchanged, and Zova preserves public identities, values, ordering,
payloads, opaque keys, extension records, store IDs, bound-set IDs, and epochs.
The intended private differences are the key-value schema introduced by format
10, the canonical object schemas required by format 11, source-local vector
identity/history tables and tracking triggers introduced by format 12, the
`_zova_object_chunks(chunk_hash)` index introduced by format 13, the
`_zova_chunks.encoding` column introduced by format 14 (every migrated chunk is
raw, `encoding = 0`), the rebuilt `_zova_bound_stores` table of format 16, and
the format
metadata itself, which is updated last inside each atomic adjacent step. Public objects,
chunks, manifests, and their ordering remain unchanged.

## Retained fixtures and the release check

`tests/fixtures/` holds the retained fixture set, and
`tests/fixtures/fixtures.sha256` pins every one of them. The format-9 fixtures are
genuine exports of the released Zova 0.26.1 build, regenerated by
`scripts/export-format-9-fixtures.sh`; they are never hand-edited and never
produced by editing metadata in a newer database. The format-12 fixtures were
produced by the CLI built from the unmodified `v1.3.0` tag, the format-13
fixtures by the CLI built from the unmodified `v1.4.0` tag, the format-14
fixtures by the CLI built from the unmodified `v1.5.0` tag, and the format-15
fixtures by the CLI built from the unmodified `v2.0.0-alpha.1` tag. The
format-15 WAL and CWAL fixtures (`format-15-wal`, `bound-wal-format-15.*`,
`cwal1-one`, `cwal1-clean.*` and the torn `cwal1-torn.*` set with its `-wal`
files) were written by the unmodified `v1.6.0` tag built with
`-Dexperimental-cwal`, through `scripts/export-format-15-cwal-fixtures.sh`.
The format-16 fixtures (`cwal2-one-format-16` and the `cwal2-format-16.*`
set, cwal-2 with replication disabled) were written by 2.0 development commit
`27bd701`, through `scripts/export-format-16-fixtures.sh`, because format 16
is not released yet. A replication-enabled fixture is not retained yet: its
node state is node-local and refers to the file's installation identity.
The format-16 state fixtures were written through
`scripts/export-format-16-state-fixtures.sh` by 2.0 development commits:
`cwal2-state-format-16.*` by `53c0a05`, after the last format-16 storage
addition (online index build state), and `wal-state-format-16.*` by
`cc67e1e`, which puts every store of a plain-WAL set in WAL mode. They hold
the format-16 storage the earlier format-16 fixtures predate:
`cwal2-state-format-16.*` is a cwal-2 set with a named object store
(`archive`, slot 4) and the recorded outcomes of three resolved prepared
transactions; `wal-state-format-16.*` is a plain-WAL set. Every member of
both sets is in WAL mode. Both hold a tracked table with an acknowledged consumer, a
completed online index, and two interrupted online builds with their
`building` rows and partial indexes. No set with an outstanding prepare is
retained: a prepare's sidecar is node-local, as replication node state is.
After these fixtures, a format-16 storage change needs explicit
authorization.
`alpha1-named-format-16.*` and `alpha1-backup-format-16` were written by the
unmodified `v2.0.0-alpha.1` tag, through
`scripts/export-format-16-alpha1-fixtures.sh`: a plain-WAL set with the named
stores `archive` (an object store with a table of an application) and `images`
(a vector store), and a backup, which that release wrote in plain WAL mode.

`zig build check-storage-compat` is a release gate. It runs in
`scripts/check-release.sh` and in CI, and it verifies that:

- every pinned fixture is byte-identical to its recorded hash;
- every fixture classifies exactly as this document requires, with the expected
  classification derived from `format_version` and `minimum_migratable_format`
  rather than from a hardcoded list;
- a complete chain of adjacent migration steps exists from every promised format
  up to the current format;
- every promised format migrates to the current format and reopens, with its
  source left byte-identical;
- every retained current-format set opens as it is, and one without CWAL
  migrates to a CWAL set, with its source left byte-identical; and
- every migratable main database is covered by the migration matrix.

The check derives expectations from the declared policy, so removing a
registered migration step, lowering the earliest migratable format without
retaining fixtures, or adding a migratable fixture without migration evidence
each fails the release. Correctness, atomicity, source preservation, and binding
parity remain hard gates; the timing and size figures the check reports are
diagnostic and cannot weaken them.

## Appendix: recorded adjacent format-9 to format-10 step

The first adjacent step was recorded from `tests/fixtures/format-9.zova`, a
genuine export of the released Zova 0.26.1 build, with verification enabled:

```sh
zova format app.zova
zova migrate app.zova app-format-10.zova
```

`zova format` reported `source_format: 9`, `current_format: 10`,
`minimum_migratable_format: 9`, `compatibility: migratable`, and recommended
`zova migrate <source> <destination>`.

| | Source `app.zova` | Destination `app-format-10.zova` |
| --- | --- | --- |
| SHA-256 | `6d7371d9c9d45c07c568989c738f83ec9fae7470ab3c73523bdf6ab71387bc11` | `6a3d3fd36d5719b82fd302d8b9d5b7c6e410efef8311ff3a9c1d18007af8a29b` |
| Size | 544,768 bytes | 548,864 bytes |
| `format_version` | 9 | 10 |
| User tables | 2 | 2 |
| Objects | 3 | 3 |
| Object chunks | 34 | 34 |
| Vectors | 6 | 6 |
| Graph nodes | 4 | 4 |
| Graph edges | 3 | 3 |
| Extension records | 1 | 1 |
| `_zova_kv` | absent | present, 0 rows |
| `pragma integrity_check` | ok | ok |

Elapsed wall time was 0.15 s and verification passed: the CLI reported
`verified: true`, and the migrated destination reopens through the full open
path. The source hash is identical before and after, and the only structural
difference is the private key-value schema format 10 introduces.

This recorded adjacent step is evidence, not a gate. Current migrations continue
through formats 10, 11, 12, 13, 14 and 15 to format 16. The gates are the correctness, atomicity,
source-preservation, and binding-parity assertions in
`zig build check-storage-compat`, which recompute hashes, sizes, and counts on
every run against every retained fixture.
