# Removing the plain-WAL option for native database files (#687)

Status: design, 2026-12-24. Nothing is built. Read from main at `a0670432`;
nothing was run for this note. It assumes #675 (copies are written under a
temporary name and renamed when finished), which is written but not merged.

The code without CWAL stays for the browser package and in-memory databases.
Storage format 16, the package version and the C ABI version don't change.

## 1. Decisions for the user

These are visible to users and #687 doesn't settle them.

| # | Question | Recommendation |
|---|---|---|
| D1 | Which error does opening a plain-WAL file give? | The existing `MigrationRequired` (`ZOVA_MIGRATION_REQUIRED`, 35) with a new message: "this database does not use the cross-file commit protocol; run `zova migrate <source> <destination>`". No new code. |
| D2 | Does a read-only open of such a file still work? | No, the same error. `doctor`, `info`, `format` and `salvage` still read it. A read-only exception would keep the whole plain open path and its tests alive. |
| D3 | What does `zova migrate` accept? | Every complete format-16 database without CWAL: plain WAL and browser exports, with up to 30 stores under any name. It writes a new CWAL copy and leaves the source as it is, as for 1.x. Today it refuses format 16. |
| D4 | Does restore accept them too? | Yes, to a file and to memory. **Every backup made with alpha.1 is a plain-WAL file**, also one of a CWAL database, so otherwise no alpha.1 backup could be restored directly. |
| D5 | What do `zova format` and the format probes say about them? | `migratable` instead of `current`, because an open now needs a migration. In the browser package such a file stays `current`. |
| D6 | How does a native database get into the browser package? | The browser import accepts a finished single-file CWAL copy and turns its own copy into a browser file (section 4). Otherwise the change closes this route: the only tested one uses `zova migrate --plain-wal`. |
| D7 | May a backup go to a Windows drive without NTFS, such as an exFAT USB stick? | Yes for `backupTo`, `compactTo` and restore. Writing the copy needs only plain SQLite. Opening it there fails and says why; copied to an NTFS drive it opens. Refusing would take away backups to most USB sticks. Create and migrate stay refused there. |
| D8 | May an in-memory database still bind, split or unbind store files? | No, `Misuse` with a message. No code refuses it today, and I found no Zig test and no document of it. It would be the last native way to write store files without CWAL, and the only reason to keep the plain bind and split code. |
| D9 | Does the call that reports the protocol stay (`commitProtocol()`)? | Remove it with the switch, in Zig, C and all bindings. Every file answers "CWAL" and every in-memory database doesn't. `zova info` keeps its line. Adding the call again later breaks nobody; removing it after 2.0.0 would. |
| D10 | Does `openForObjectStoreManagement` stay (Zig only, two functions)? | Remove it. It already refuses CWAL sets, and `relocateStores` does its job there. |
| D11 | What about a set whose switch or create was interrupted in alpha.1? | It counts as a plain-WAL file: D1's error, and `zova migrate` reads it. One case is finished as today: the switch to CWAL had committed and only its last checkpoint was missing. |

Two effects need no decision but belong in the release notes:

- **A moved copy with store files** needs `zova relocate-stores`. Main records
  the full path of each store. Today such a copy also fails to open, and
  `unbind` plus `bind` repairs it. A single-file copy opens anywhere.
- **Opening a copy** writes `-cwal-*` files beside it, also read-only. A folder
  the process can't write to then needs those files to exist already; on a
  read-only drive the copy opens without them.

## 2. Every place without CWAL today

### Creates and writes files

| Place | Today | After |
|---|---|---|
| `Database.create*` on a file | Default CWAL, `.plain_wal` on request. Builds at the final name, then switches to CWAL, so a crash can leave a plain-WAL file there | No option. Built under a temporary name, switched, then renamed, as #675 does for copies |
| `convertSqliteToZova` | Always plain WAL, built at the final name | CWAL, temporary name, rename |
| `backupTo`, `compactTo`, CLI `backup` and `compact` | Plain WAL | CWAL (section 3) |
| `restoreBackup*` | Opens the source read-only, then `backupTo`: plain WAL | CWAL; also reads sources without CWAL (D4) |
| `migrate*` | CWAL, plain on request | CWAL only |
| `salvage` | Plain WAL when the output needs store files | CWAL. The reason for plain WAL is gone since a live CWAL set can bind |
| Bootstrap export, standby | CWAL already | Unchanged |
| `createObjectStore`, `createVectorStore`, `createGraphStore` | A WAL file that belongs to no database until it is bound | Unchanged |
| `createMemory*`, `restoreBackupToMemory*` | SQLite without CWAL | Unchanged, except D8 |
| Browser create, backup, migrate, convert | Rollback journal | Unchanged |

### Opens

| Place | Plain-WAL file today | After |
|---|---|---|
| `open`, read-write or read-only | Opens | D1's error; writes nothing |
| `open` on a read-only drive | Opens with `immutable=1` | CWAL databases open as today; plain WAL gets D1's error |
| Pool | One writer | D1's error through `open`; the one-writer branch goes |
| `openForExtensionUpgrade*` | Opens | D1's error; the browser build keeps it |
| `openForExtensionInspection*` | Opens read-only | Still opens. `doctor` and `salvage` use it |
| `openForObjectStoreManagement*` | The only files it is for | Removed (D10). The CLI's store commands and `doctor` use the ordinary open |
| `openForLogicalInspection` | Opens, any format | Unchanged; the migration tests read old files with it |
| `openRefusedCwalSetForSalvage*` | Not for plain files | Unchanged |
| Source reads of `migrate` and `restore` | Refused by `migrate`; restore opens it | A new internal read-only open, not public |
| Verification of a finished copy | Opens the copy as plain WAL | The same internal open, before the copy is switched to CWAL, as `migrate` does |
| `relocateStores` | `Misuse` | D1's error |
| `beginPreparable`, `enableReplication` | `Misuse` | Unreachable on a file; stays for in-memory databases |

`doctor`, `info`, `check`, `inspect` and `format` name the state: "plain WAL
(migrate required)" instead of "plain WAL (2.0)". `doctor` names the command.
The `wal_bound_set` warning goes, since such a set no longer opens.

### Switches

`setCommitProtocol` goes in both directions, with the code that clears CWAL
(`cwal_set.disable`) and copies store epochs into main. `cwal_set.enable` stays
internal and runs only on files that nobody else can have open.

## 3. How a copy becomes a CWAL database

1. Write main and the store files under their temporary names, as #675 does.
2. Remove what belongs to the original: `commit_protocol`, markers, outcomes of
   prepared transactions, the history id and keys of unfinished binds. This is
   today's code.
3. Put every file in WAL mode and verify the copy (`verify`).
4. Run `cwal_set.enable` on the temporary files with plain SQLite. It writes the
   key, zeroed markers and SQLite's `application_id`, and leaves every WAL
   empty. It writes no `-cwal-*` file and nothing about this computer.
5. Sync, then rename the stores first and main last.

`migrate` already does steps 3 to 5 this way (`enableStagedCwal`), so the parts
are in use. That function handles only the three `default` stores; it has to
take the copy's own list, up to 31 files.

**Moving the copy.** Nothing in it names the computer or folder it was made on,
apart from the paths of store files. The first open creates the coordination
files at the place where the copy then is.

**Crash safety.** Before main is renamed, nothing exists at main's final name,
so a stopped copy can't be mistaken for a finished one. No separate recovery is
needed for step 4, because a file that is half switched has only a temporary
name. #675's test that kills the process at each step gets the steps of
`enable`.

**Cost.** Step 4 adds a few synced commits and checkpoints per file. I haven't
measured it. The copy PR reports it for 1 and 31 files.

**To test first:** a copy written to a name where an earlier database left
`-cwal-*` files behind must not take over anything from them.

## 4. Format-16 files without CWAL

**Recognising them.** The open already reads the flag in main's header before
it opens the file. Without the flag and with format 16 the open stops with D1's
error. This adds no work to the open of a CWAL database.

**Converting them.** `migrate` takes write locks on main and every store, so no
other program changes them meanwhile. It then runs the copy of section 3 with
store files, which keeps store names, slots and application tables inside store
files. A crash that hit the old set in the middle of a transaction over several
files can't be repaired; `verify` reports what doctor reports today. As with
1.x, a source on a read-only drive must first be copied to a writable one.

**Browser exports.** A file from `export()` or `exportStream()` has format 16, a
rollback journal and no `commit_protocol`. A native open **already refuses it**
today (`BoundStoreInvalid`, journal mode). With D3, `zova migrate export.zova
app.zova` converts it, and D1's message says so. That is better than now.

**Native file to browser.** The browser build refuses a CWAL file
(`UnsupportedZovaVersion`). The browser package's own tests make their files
with `zova migrate --plain-wal` followed by `pragma journal_mode=delete`. After
this change there are two ways:

- **a. The browser import converts (recommended).** For a file with the CWAL
  flag, no store rows and no prepared transactions or replication history, the
  import removes the flag, the key and the marker tables, and sets the rollback
  journal, all in its own copy before it verifies it. No new function. Limits
  such as "no bound stores" stay.
- **b. A native export call or CLI flag** that writes a browser file. That is a
  new public option that writes native files without CWAL, which #687 wants to
  end.

To check before building a: whether the browser's SQLite can read a file whose
header says WAL (bytes 18 and 19), since it has no shared memory there. If not,
the import must change those two bytes first, which is safe only when the file
has no separate WAL file. A finished copy has none.

"The browser package's tests pass unchanged" can't hold to the letter: that one
setup step in `playwright-browser.mjs` uses the removed flag. With a, it becomes
a plain `zova migrate`; the assertions stay the same.

## 5. What leaves the public API

| Surface | Removed |
|---|---|
| Zig | `CreateOptions.commit_protocol`, `MigrateOptions.commit_protocol`, `Database.CommitProtocol`, `setCommitProtocol`, `commitProtocol` (D9), `probeCommitProtocol`, `openForObjectStoreManagement*` (D10). `classifyCommitProtocol` stays for the CLI, with its label changed |
| C | `ZOVA_MIGRATE_PLAIN_WAL`, `enum zova_commit_protocol`, `zova_database_set_commit_protocol` with its request, `zova_database_commit_protocol` (D9), and the last field of `zova_database_create_options_request` |
| CLI | `migrate --plain-wal` |
| Rust | `CommitProtocol`, the field in `CreateOptions` and `MigrateOptions`, both methods on `Database` and `SharedDatabase` |
| Python | `commit_protocol=` on `create` and `migrate_database`, `set_commit_protocol`, the `commit_protocol` property |
| Go | `CommitProtocol` with its constants, the two option fields, `CommitProtocol()`, `SetCommitProtocol()` |
| Node | `commitProtocol` on create and migrate, `commitProtocol()` and `setCommitProtocol()`, sync and async, `CommitProtocolName` |
| Browser | Nothing; two rows of its parity table |

**Does a check ask for a new ABI version? No.** `check-versions.sh` compares
version strings, and `check-abi-coverage.py` compares the bindings with the
header. Neither compares the header with an earlier one. `API_STABILITY.md`
allows ABI changes before 2.0.0.

The change does break programs built against alpha.1's C header, and the
unchanged version number doesn't tell them:

- A program that uses one of the two removed functions no longer links or loads.
- `migrate` with the old flag gets `ZOVA_INVALID_ARGUMENT`.
- `create_with_options` with the old field set to plain WAL gets a CWAL
  database without an error. The field is the last one, so nothing else in the
  request shifts.

The release notes must say that C programs have to be rebuilt.

## 6. Errors and tests

About 110 tests in 45 files mention plain WAL. That is a text count, not a
review of each.

- **Go:** switching both ways and each stopped step of it, the plain create and
  migrate options in C, the CLI and the bindings, plain-WAL epochs, journal mode
  of plain sets, "a pool on plain WAL keeps one writer", store management while
  a store file is missing, and "CWAL needs NTFS; plain WAL does not".
- **Move to CWAL:** tests that use plain WAL only for convenience, for example in
  graph, vector maintenance, trgm, extension plugins, statement cache,
  resolution scope and progress. This can be done first, without a product
  change. A test that then fails is a finding.
- **Change what they expect:** copies ("as a plain set" becomes a CWAL set),
  `migrate refuses a format-16 source`, the protocol probe.
- **Stay:** in-memory tests, the browser package's tests, 1.x migration, and the
  refusals of unknown protocols and damaged sets.
- **New:** the open error, conversion and restore of plain-WAL files with
  `default` and named stores, a browser export, and both directions between
  native and browser. The fixture set `wal-state-format-16.*` is a retained
  plain-WAL set with three stores. A set with named stores and an alpha.1
  backup still have to be made with the published alpha.1 and retained.

These errors lose their plain-WAL cases: `BoundStoreInvalid` for a store epoch
apart from main and for mixed journal modes, `Misuse` of `relocateStores`, and
the pool's `InvalidArgument` for a second writer. No code is removed from the
enums.

The generator of `wal-state-format-16.*` can't run after the removal. The
fixtures stay; the script gets a note that names the commit it needs.

## 7. Pull requests

Each one is usable without the next. The times are my own, for writing plus
local builds and focused tests, and are guesses. CI, reviews and the wait for a
quiet PC are extra.

| # | Content | Needs | Time |
|---|---|---|---|
| 1 | Tests that use plain WAL only for convenience move to CWAL | – | 25–35 min |
| 2 | Copies, restore and convert write CWAL databases (section 3) | #675 merged, D7 | 30–40 min |
| 3 | Create and convert build under a temporary name; salvage writes CWAL | 2 | 15–25 min |
| 4 | `migrate` and restore accept format 16 without CWAL, new fixtures | 2, D3, D4 | 30–40 min |
| 5 | Browser import accepts a CWAL copy | 2, D6 | 20–30 min |
| 6 | Open error, removal from Zig, C, CLI and bindings, docs, header, generated files | 3, 4, 5, the measurement, D1, D2, D5, D8–D11 | 45–60 min |
| 7 | Dead code: plain bind and split, `disable`, epoch copies, pool branch, benchmark mode | 6 | 25–35 min |

PR 2 must not ship in a release without PR 5, or native copies can't get into the
browser at all. PR 6 is large because the header, the bindings and the docs have
to change together. `docs/`, `README.md`, `API_STABILITY.md`, `include/zova.h`
and the migration guide change there.

## 8. The measurement before PR 6

`scripts/bench-commit-modes.sh` (#303) already measures CWAL against plain WAL.
It now takes `STORES`, so it can run the single-file commits alone: one
autocommit write, and one transaction with many writes.

    STORES=0 ONLY=commit REPS=9 SECONDS_PER_POINT=5 \
      scripts/bench-commit-modes.sh OUT_DIR btrfs=DIR tmpfs=DIR

- By the script's own estimate it takes 5.4 minutes per filesystem, plus the
  build at the start. Building `build-commit-modes` before the quiet time avoids
  that.
- btrfs with real syncs decides; tmpfs shows the added CPU work. No `eatmydata`.
- The last result (2026-12-03) for a one-file commit was 94% of plain WAL on
  btrfs and 104% on tmpfs (p50). The commit path has changed since.
- It should run on main after PR 648, which changes the commit path again.
- The script needs plain WAL, so PR 7 removes that mode. Later comparisons need
  the commit before PR 6.
