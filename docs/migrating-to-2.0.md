# Migrating from Zova 1.x to 2.0

This guide is for applications that use Zova 1.5 or 1.6. It lists what to do
with existing databases and what to change in code. The release notes of
[2.0.0-alpha.1](../.github/release-notes/v2.0.0-alpha.1.md),
[2.0.0-alpha.2](../.github/release-notes/v2.0.0-alpha.2.md),
[2.0.0-alpha.3](../.github/release-notes/v2.0.0-alpha.3.md) and
[2.0.0-alpha.4](../.github/release-notes/v2.0.0-alpha.4.md) list the new features.

2.0 is in pre-release. Its API, ABI and storage format can still change before
2.0.0, so keep your 1.x databases and backups.

## In short

1. Rebuild against 2.0: C code, extensions and plugins too. The Go module path
   now ends in `/v2`.
2. Migrate every database with `zova migrate`. 2.0 does not open 1.x files, and
   1.x does not open 2.0 files.
3. Remove journal-mode and commit-protocol calls.
4. Handle the new `Conflict` error around transactions that write, or use
   immediate transactions.
5. Finish or reset a query before you call a Zova write on the same handle.

## Migrate your databases

Opening a 1.x database with 2.0 fails with `ZOVA_MIGRATION_REQUIRED` and changes
no file. Migration makes a new database and never changes the old one:

```sh
zova format app.zova
zova migrate --dry-run app.zova app-2.zova
zova migrate app.zova app-2.zova
```

1. **Close every program that uses the database.** Do not write to it until the
   migration has finished. Do not move or rename its files: the main file stores
   the paths of its bound stores, and a store that is not found fails with
   `ZOVA_BOUND_STORE_NOT_FOUND`. If the database is in WAL mode, you need write
   permission for its files, because the migration locks them; otherwise it
   fails with `ZOVA_READ_ONLY`.
2. **Look at the dry run.** It lists the files that will be written, the space
   they need, and extensions whose code you must pass with `--extension`. It also
   names an index of yours on one of Zova's own tables that Zova cannot build
   again: drop that index, migrate, then create it again.
3. **Migrate.** Bound stores are copied too, each to a new file beside the
   destination: `app-2.objects.zova`, `app-2.vectors.zova`, `app-2.graphs.zova`.
   They keep working without a name in your code, because they become the stores
   named `default`. A damaged file is refused with `ZOVA_CORRUPT`, and the
   message names it: restore that file from a backup first.
4. **Point the application at the new file,** and keep the old files until you
   are satisfied. There is no way back from a 2.0 file to 1.x.

The C ABI (`zova_database_migrate`) and every binding have the same operation;
[Storage compatibility](storage-compatibility.md#migrating-formats-9-through-15-to-format-16)
shows each one, with progress and cancellation.

| Your 1.x database | What to do |
| --- | --- |
| WAL or rollback-journal mode, with or without bound stores | Migrate it as above |
| Written by 0.26.1 up to 1.6.1 (formats 9 to 15) | Migrate it in one step; no release in between is needed |
| Older than format 9 | Not supported by any 1.x or 2.0 release |
| Experimental CWAL set of 1.6.0 (built with `-Dexperimental-cwal`) | Open it once with that 1.6.0 build and close it cleanly, then migrate. Otherwise a set with unfinished work fails with `ZOVA_NO_MIGRATION_PATH` |
| A bound store's file is lost, and there is no backup | Unbind it with the 1.6.1 CLI, for example `zova object-store unbind app.zova`, then migrate. What the store held is gone, and `zova check --deep` still reports graph nodes that point to it. `zova drop-lost-stores` of 2.0 works only on a database that is migrated already |
| Browser (OPFS) database | Migrate it in the browser with `Database.migratePersistent`; see the [browser package](../bindings/wasm/README.md) |

On Windows the new database must be on NTFS; see
[CWAL on Windows](concurrency.md#cwal-on-windows).

## Several writers, and `Conflict`

A new or migrated native database commits with Zova's cross-file commit protocol
(CWAL). A transaction over the main file and its bound stores is then atomic,
also across a crash. In 1.x in WAL mode it was not.

Up to 64 read-write handles can write to one database, in any number of
processes. What `begin` does has changed:

| | 1.x | 2.0 |
| --- | --- | --- |
| `begin` | SQLite's deferred transaction | Optimistic: waits for nothing at the start. Can fail with `Conflict` if another handle has meanwhile committed to a file that the transaction used, or changed a table in any file |
| `begin` on a pool's writer | Immediate | Optimistic, the same |
| `beginImmediate` | Takes the write lock | Reserves every file of the set, and waits for writers that hold one |
| A SQL write outside a transaction | Takes the write lock | Optimistic for that statement. After a `Conflict` it has done nothing; run it again |
| A Zova write outside a transaction | Takes the write lock | Reserves only the files it writes, and waits for writers that hold one |

After a `Conflict` (`ZOVA_CONFLICT`, `error.Conflict`, `Status::Conflict`,
`StatusConflict`) nothing of the transaction is saved. Roll it back and run
**all of it** again, reads included. Zova never does that for you.
[An example](concurrency.md#running-a-transaction-again) is in the concurrency
guide.

If you prefer to change little, replace `begin` with `beginImmediate` in
transactions that write. They wait for other writers, as they did in 1.x, and no
other handle can commit until they end. Set a busy timeout, and finish older
queries on the handle first: a query left open from before another handle's
commit makes `beginImmediate` fail with `Conflict` too.

With one handle for all writes, as the 1.x documentation recommended, no other
handle commits in between and an ordinary transaction does not meet a `Conflict`.

## Other changes in behavior

- **A query that is still running.** Outside a transaction, a Zova write call or a
  savepoint fails with `ZOVA_MISUSE` while a query on the same handle has rows
  left. Read the rows to the end, or reset or finalize the statement, first.
- **Busy timeout.** A handle opened with a busy timeout of 0 waits up to 10
  seconds for a lock. In 1.x it failed at once.
- **Binding a store twice.** Binding a kind and name that are already bound fails
  with `ZOVA_BOUND_STORE_EXISTS`. 1.x replaced the binding. Unbind first.
- **Store file names.** Bind refuses a store file whose name does not end in
  `.zova`, with `ZOVA_NOT_ZOVA_PATH`. Rename the file first.
- **Store names.** A store can now have a name, and C store requests end with a
  `name` field. A request that was set to zero, or calls without a name, mean the
  store `default`. See [Named bound stores](named-stores.md).
- **Moving store files.** Unbind a store before you move its file. If it was
  moved already, `zova relocate-stores` saves the new path. If it is lost, see
  [Removing a lost store](concurrency.md#removing-a-lost-store).
- **Replacing one file of a database.** Restoring or replacing only the main file
  or only one store file, outside Zova, is not supported. An open refuses [some
  cases](concurrency.md#a-store-file-that-was-replaced). In the others it can
  discard the newest commit from the other files as if it had been interrupted.
  Copy a database only as a whole, with `zova backup` or the
  backup API.
- **A store's epoch** now comes from the store's own counter. It still grows by
  one for each change or batch.
- **Other SQLite connections.** While Zova has a database open, do not open its
  files with another SQLite library in the same process, such as Python's
  `sqlite3`. `application_id` and `journal_mode` cannot be changed.
- **Network filesystems** are refused with `ZOVA_UNSUPPORTED_FILESYSTEM`, for the
  main file and for every bound store.
- **Read-only directories.** A read-write open there gives a read-only handle when
  the needed files exist; `isReadOnly` reports it.
- **Calls refused inside a transaction,** such as vacuum and compact, all return
  `ZOVA_OBJECT_TRANSACTION_ACTIVE` and keep the transaction.
- **Intel Macs** are not supported.

## Changes per language

- **C.** The ABI is 2.0.0. Request and result structs changed size, so recompile
  against the new `zova.h`; do not mix a 1.x header with a 2.0 library.
- **Extensions and plugins.** Rebuild them. 2.0 refuses code that declares a 1.x
  ABI minimum.
- **Go.** Import `github.com/ata-sesli/zova/bindings/go/v2`.
- **JavaScript.** The browser package has neither CWAL nor bound stores; its
  databases keep their own journal mode.

## Databases without CWAL

Every native database on files uses CWAL; there is no option to create one without
it. 2.0.0-alpha.1 had such an option ("plain WAL"), and its backups and compact
copies, like the files that the browser package exports, do not use CWAL either.
Opening one of these files fails with `ZOVA_MIGRATION_REQUIRED` and changes no file.
`zova migrate` copies it to a new CWAL database, as it does a 1.x one, and `zova
restore` does the same for a backup. See
[Databases without CWAL](storage-compatibility.md#databases-without-cwal).

## Removed and renamed symbols

There are no deprecated aliases: code that uses a removed symbol no longer
compiles or links. All of these belong to the journal-mode and commit-protocol APIs.
Every native 2.0 database on files uses WAL mode and CWAL, and there is nothing to
choose.

### Zig (`zova` package)

| Removed or changed | Replacement |
| --- | --- |
| `JournalMode` (`delete`, `truncate`, `persist`, `memory`, `wal`, `off`) | none |
| `JournalModeMember` | none |
| `JournalModeReport` (with `members()` and `uniform()`) | none |
| `Database.setJournalMode`, `Database.journalModes` | none |
| `CreateOptions.journal_mode` | none |
| `CheckpointedMember.journal_mode` | none |
| `Database.CommitProtocol`, `Database.setCommitProtocol`, `Database.commitProtocol` | none |
| `probeCommitProtocol` | `classifyCommitProtocol`, which also names 1.x databases |
| `Database.openForObjectStoreManagement`, `openForObjectStoreManagementWithExtensions` | `Database.open`; `Database.relocateStores` when a store file was moved |

### C ABI (`include/zova.h`)

| Removed or changed | Replacement |
| --- | --- |
| `zova_journal_mode` and `ZOVA_JOURNAL_MODE_DELETE`, `_TRUNCATE`, `_PERSIST`, `_MEMORY`, `_WAL`, `_OFF` | none |
| `ZOVA_JOURNAL_MAX_MEMBERS` | `ZOVA_CHECKPOINT_MAX_MEMBERS`, now 31 |
| `zova_journal_mode_member` | none |
| `zova_journal_mode_report` | none |
| `zova_database_set_journal_mode_request`, `zova_database_set_journal_mode` | none |
| `zova_database_journal_modes_request`, `zova_database_journal_modes` | none |
| `zova_checkpointed_member.journal_mode` | none; see `include/zova.h` for the 2.0 struct |
| `zova_commit_protocol` and `ZOVA_COMMIT_PROTOCOL_NONE`, `_CWAL` | none |
| `zova_database_set_commit_protocol_request`, `zova_database_set_commit_protocol` | none |

### Rust (`zova`, `zova-sys`)

| Removed or changed | Replacement |
| --- | --- |
| `zova::JournalMode` | none |
| `zova::JournalModeMember` | none |
| `set_journal_mode` and `journal_modes` of `Database` and `SharedDatabase` | none |
| `CheckpointedMember::journal_mode` | none |
| `CommitProtocol`, and `set_commit_protocol` of `Database` and `SharedDatabase` | none |
| `zova_sys`: every C symbol in the C ABI table above | as above |

### Python (`zova`)

| Removed or changed | Replacement |
| --- | --- |
| `zova.JournalModeMember` | none |
| `Database.set_journal_mode`, `Database.journal_modes` | none |
| `CheckpointedMember.journal_mode` | none |
| `Database.set_commit_protocol` | none |

### Go (`zova`)

| Removed or changed | Replacement |
| --- | --- |
| `JournalMode` and `JournalModeDelete`, `JournalModeTruncate`, `JournalModePersist`, `JournalModeMemory`, `JournalModeWAL`, `JournalModeOff` | none |
| `JournalModeMember` | none |
| `(*DB).SetJournalMode`, `(*DB).JournalModes` | none |
| `CheckpointedMember.JournalMode` | none |
| `CommitProtocol`, `CommitProtocolNone`, `CommitProtocolCWAL`, `(*DB).SetCommitProtocol` | none |

### JavaScript and TypeScript (`zova-js`)

| Removed or changed | Replacement |
| --- | --- |
| `JournalModeName`, `JournalModeMember` types | none |
| `setJournalMode` and `journalModes` of `Database` and `AsyncDatabase` | none |
| `CheckpointedMember.journalMode` | none |
| `CommitProtocolName`, and `setCommitProtocol` of `Database` and `AsyncDatabase` | none |

### CLI (`zova info`, `zova stats`, `zova doctor`)

| Removed or changed | Replacement |
| --- | --- |
| text `journal_modes: main=... ...` and `journal_modes_uniform: ...` (info, doctor) | info: `commit_protocol: cwal` or `commit_protocol: plain_wal` |
| JSON `"journal_modes": {"uniform": ..., "members": [...]}` (info, doctor) | info: `"commit_protocol": "cwal"` or `"plain_wal"` |
| text `journal_bytes` and JSON `files.journal_bytes` (info, stats) | none; `wal_bytes` stays |
| `wal_bound_set` warning (text and JSON, doctor) | none; `commit_protocol: plain_wal` in `zova info` marks a file that must be migrated |
