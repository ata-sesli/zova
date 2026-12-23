# Opening and repairing a CWAL set after a store file moved

Status: **approved and implemented 2026-12-23 (#629)** in the four parts of
section 8.4: #633, #634, #636 and #637. The maintainer approved all seven
decisions in section 1 as recommended, and later that day one more Zig function,
`takeErrorDetail` (D2).

Code references are to `666fa919` (main after 2.0.0-alpha.1). Results marked
"reproduced" were run on Linux (btrfs) with small databases, through the CLI of
that commit and a Python wheel built from `75f507d5`. Nothing was run on
Windows or macOS for this note.

Related: `notes/cwal-live-membership.md` (#295), `notes/cwal-windows.md`
(#304), #310 (store-local epochs), #356 (missing stores at open), #406 (path
adoption), tracking issue #307. Separate work: #630 (a store lost for good,
section 7), #631 (an older store copy is not detected) and #632 (a file copy of
a set writes to the original's stores), both in section 2.3.

## 1. Summary and decisions

**Problem.** A CWAL set records the path of each bound store in main. When a
store file is no longer at that path, the set does not open. Every command that
could repair the binding needs an open set, so `unbind`, `bind`, `doctor`,
`backup` and `salvage` fail too. In plain WAL, `unbind` and `bind` still work.

**Recommendation.** Add one call that takes no open handle:
`Database.relocateStores(main, moves)`. It opens the set with the new paths held
in memory, lets the normal recovery and identity checks run, changes the path
column of the moved stores in one commit to main, and closes. It changes no
storage format. The path column is the only stored value it writes, as path
adoption (#406) already does.

Decisions, all approved on 2026-12-23:

| # | Decision | Approved |
|---|---|---|
| D1 | The way to repair (section 3) | Option C: a new call without a handle |
| D2 | New public surface: one Zig function, one C function with two structs, one CLI command, one function per binding (section 8) | Yes, and nothing public beyond it; numeric ABI stays 2.0.0 because 2.0.0 is not final. Added on 2026-12-23: the Zig function `takeErrorDetail`, with which the CLI prints the detail of an error. The C ABI and the bindings already give it |
| D3 | An older copy of the right store cannot always be recognized (section 4.3) | Accept it with a warning in the result; do not refuse |
| D4 | Keep a missing store's file stamp in `-cwal-snap` when an open fails, so that the warning in D3 can be avoided in the usual case (section 4.3) | Yes; same layout, but it changes what the file holds |
| D5 | Refuse the repair when recovery would roll back a commit (section 5) | Refuse |
| D6 | Refuse the repair while a prepared transaction holds main (section 5) | Refuse, and document the symbolic-link route |
| D7 | Dropping a store that is lost for good (section 7) | Separate work, before 2.0 stable (#630) |

## 2. What fails today

### 2.1 Where the open stops

The open reads the store list from main's database file and passes over a file
that does not exist (`readMembers`, `src/database/cwal_set.zig:276`). It has to:
main's file can still list a store that a later commit unbound (#356). The
missing store is then found at one of two later steps:

- **Recovery**, when it reads the commit markers. A marker that names a store
  the open does not have stops it: `refuseRecovery("marker outside its member
  set")`, `src/cwal/cwal.zig:6318`. The error is `CommitSetNeedsRepair`.
- **The check of the binding rows**, `src/zova.zig:1676`, when recovery passed.
  `ensurePathExists` (`src/database/paths.zig:110`) returns `NotZovaDatabase`
  if the directory exists and `CantOpen` if it does not.

Recovery skips the markers only after a clean close with no WAL frames and with
every member it has unchanged since then (`src/cwal/cwal.zig:6259`). So the same
missing file gives a different error after a crash, or when main was copied
rather than renamed.

`bind` and `unbind` are methods of an open database, and the CLI opens the set
first. The handle for store management is refused on a CWAL set
(`src/zova.zig:1369`).

### 2.2 Results by case

All rows are reproduced. "Every command" means open read-write and read-only,
`doctor` and `unbind`.

| Case | Result today | Where |
|---|---|---|
| Store renamed, clean close | Every command: `NotZovaDatabase`. Also `bind`, `check`, `backup`, `salvage`, `index status` | `zova.zig:1676` |
| Its directory renamed | `CantOpen` | `zova.zig:1676` |
| Store deleted | `NotZovaDatabase` | `zova.zig:1676` |
| Store renamed after a writer was killed, with or without its WAL | `CommitSetNeedsRepair`; `salvage` fails with `NotZovaDatabase` | `cwal.zig:6318` |
| Two stores renamed, one repaired | `NotZovaDatabase` until both are repaired | `zova.zig:1676` |
| Another set's store at the old path | `BoundStoreInvalid` | `bound_stores.zig:342` or `:346` |
| A new, never bound store at the old path | `CommitSetNeedsRepair`; empty `-wal` files of main and that store appear | recovery |
| A plain SQLite or other file at the old path | `BoundStoreInvalid`, with a message about the rollback journal mode; the file is not changed | `refuseCwalMemberOutOfWal`, `zova.zig:1478` |
| **Older copy at the old path, only single-file commits since** | **Opens. The newer objects are gone, without an error** | not detected |
| Older copy, a cross-file commit since, clean close | `CommitSetNeedsRepair` | recovery |
| **Older copy, a cross-file commit since, writer killed** | **Opens. Recovery rolls the committed transaction back in main too** | `cwal.zig:6325` |
| Copies at the old and a new path | Opens with the old path; `bind` of the copy: `BoundStoreExists` | none |
| Whole set renamed, absolute paths | `CantOpen` | `zova.zig:1676` |
| Whole set copied elsewhere, original deleted | `CommitSetNeedsRepair` (main's file stamp differs, so markers are read) | `cwal.zig:6318` |
| **Whole set copied, original kept** | **The copy opens and uses the original's store** (section 2.3) | not detected |
| Whole set renamed, relative store path | Opens if the process runs in the new directory | none |
| Relative store path, another current directory | `CantOpen` | `zova.zig:1676` |
| Main opened through a symbolic link, a linked directory or a relative path | Opens, also while another handle is open | none |
| Main has a second hard link | `MemberOwned` through either name | `cwal.zig:5981` |
| Symbolic link at the store's old path | Opens; `unbind` works | none |
| Store renamed while a handle has it open | That handle keeps working. SQLite keeps the WAL under the old name. A new open fails | section 2.4 |

No failed open changed a database file or an existing WAL. The failed opens do
rewrite the coordination file `-cwal-snap` (section 4.3).

### 2.3 Two findings outside this design

These are existing behavior, and this note does not fix them.

- **A file copy of a set can damage the original** (#632). The copy's main holds the
  absolute path of the original's store, so both mains use one store file.
  Reproduced: open the copy, make one commit that writes main and the store,
  close. The original then fails to open with `CommitSetNeedsRepair`. Ownership
  (`-cwal-own`) stops two mains from sharing a store only while both are open.
- **An older store copy on a replication source is not noticed** (#631). Reproduced:
  with one object committed and in envelope 2, the store was replaced by a copy
  from before that commit while the set was closed. `replication status` showed
  `invalidated: no`, the next commit went out as envelope 3, and the object was
  missing on the source. The history continues although the source no longer has
  what it sent. The standby was not inspected.
  `notes/replication-remint-360.md` calls this check best effort (F10).

### 2.4 A store renamed while it is open

Reproduced: a handle had the set open, `s.zova` was renamed to `moved.zova`, and
the handle then committed one object and closed. The commit is in `s.zova-wal`,
under the old name, and not in `moved.zova`. A repair that takes `moved.zova`
and ignores that WAL loses the commit. The repair must therefore look at the old
path's WAL (section 4.2, check 5).

## 3. What the user calls

### 3.1 Options

**A. `bind` repoints a bound store whose file is missing.** This is what 1.6.1
does in plain WAL. `bind` needs an open handle, so CWAL would need a new kind of
handle: open, but with a member missing. Every routine that expects each listed
store to be present would need a rule for it. `bind` also writes a new
`bound_set_id` into the store. This is the largest change.

**B. An open option that lists the moved stores.** The open uses the new paths
and returns a working handle. It also works while main cannot be written. But
the path in main may then not be saved yet, so "it opened" does not mean "it is
repaired". Every binding's open options get a new field. The C open request has
a fixed layout, so C needs a new open function anyway.

**C. A new call without a handle (recommended).** The call either repairs all
listed stores or reports an error. Internally it does what B does, then saves
the paths and closes. `zova_database_create_store` is an existing call of this
form.

| | A: bind | B: open option | C: new call |
|---|---|---|---|
| New kind of handle | yes | no | no |
| Result is "repaired" or "not repaired" | yes | no | yes |
| Several stores in one step | no | yes | yes |
| Works while a prepare holds main | no | yes | no (D6) |
| New C functions | 0 or 1 | 1 | 1 |

C is the smallest one with a clear result. B can be added later on the same
internals if D6 turns out to matter in practice.

### 3.2 Shape

```zig
pub const StoreMove = struct { kind: StoreKind, name: []const u8 = "default", path: [:0]const u8 };
pub fn relocateStores(path: [:0]const u8, moves: []const StoreMove, options: RelocateOptions) Error!RelocateResult
```

```sh
zova relocate-stores main.zova object-store:default=/new/objects.zova vector-store:images=/new/images.zova
```

Rules:

- All missing stores must be listed in one call. With one still missing, the
  set cannot open. The error names the first store that is missing.
- The new path is recorded as given, as `bind` does.
- The call never moves, copies or deletes a store file.
- Calling it again after it succeeded succeeds and changes nothing.

### 3.3 A better error first

Independent of the options, the failed open should say which store is missing.
Today the message is only `NotZovaDatabase`, which reads as if main were
damaged. The error code stays; the message gains the kind, name and recorded
path, through the existing `filesystem.setDetail`. The same applies to
`CommitSetNeedsRepair` at `cwal.zig:6318`, whose message now points to
`zova salvage`, which cannot open this set either.

## 4. How the repair works and proves the file

### 4.1 Mechanism

`store_routing.resolve` (`src/database/store_routing.zig:148`) already turns a
binding row into a path for every reader of the store list, and already applies
an override for stores of a promoted standby. The repair adds an override that
exists only in memory, is found by kind and name, and may hold an absolute path.
`refuseCwalMemberOutOfWal` (`src/zova.zig:1478`) reads the paths through that
resolver already, on a connection of its own that needs the override too.
Otherwise a foreign file at the old path stops the repair.

Then one commit to main sets the path, with the full-key `UPDATE` of
`pathCommit` (`src/database/cwal_set.zig:3003`), and main is checkpointed.

**Evidence that the path is enough.** I changed only that column with plain
SQLite, on closed test sets, and opened them with Zova. `check --deep` was clean
after a clean close, and after a killed writer whose store file and WAL had both
moved. With the store's WAL lost, the open refused with `CommitSetNeedsRepair`.
This shows that no other stored value depends on the path. It does not test the
override or the new checks, which do not exist yet.

### 4.2 Checks

In this order. Checks 1 to 5 run before recovery changes anything.

| # | Check | Refusal |
|---|---|---|
| 1 | The new path ends in `.zova`, exists, and has one hard link | `NotZovaPath`, `NotZovaDatabase`/`CantOpen`, `MemberOwned` |
| 2 | Main lists a store of that kind and name | `BoundStoreNotFound` |
| 3 | The file is in WAL mode (or protected, on a replicated set), and has the row's role and `store_id` | `BoundStoreInvalid` |
| 4 | It has the row's `bound_set_id` | `BoundStoreInvalid` |
| 5 | The old path holds neither the same store as another file, nor a `-wal` or `-zwal` with frames | `BoundStoreExists` for a second copy, `CommitSetNeedsRepair` for a left-behind WAL |
| 6 | No other handle has the set open (`-cwal-alive` held exclusively) | `Busy` |
| 7 | Recovery finds every commit complete, and rolls nothing back (section 5) | `CommitSetNeedsRepair` |
| 8 | `validateCwalBoundStore`, as in every open | `BoundStoreInvalid` |

- `store_id` is given to a store when it is created, and `bound_set_id` is a new
  random value for each bind. Together they exclude every foreign store, and a
  copy made before the store was last bound.
- Check 3 reads the file with `immutable=1`, so a foreign file is refused
  untouched and gets no `-wal`, `-shm` or `-cwal-*` files.
- Check 4 may have to read through the WAL: after a crash soon after `bind`, the
  `bound_set_id` can be in the store's WAL only, and the binding row in main's
  WAL only. The prototype showed that this works: the check runs inside
  recovery, on the connections that own the members, before recovery changes a
  file.
- Check 5 compares files, not names. If the old path is a symbolic link to the
  new file, it is the same file and the repair goes on.
- Check 6 is needed because a process that still has the renamed file open locks
  `<old>-cwal-own`, not `<new>-cwal-own` (section 2.4).

### 4.3 What cannot be proven: an older copy

An older copy of the right store has the same `store_id` and `bound_set_id`.
Under CWAL the store's epoch has no second copy in main to compare with (#310).
What remains:

- **Commit markers.** A commit that wrote the store and another member left its
  number in both. A copy from before it lacks the number, so check 7 refuses.
- **The file stamp.** At the last clean close, `-cwal-snap` records device,
  inode, size, mtime and ctime of each member. Reproduced: a rename changes only
  ctime; `cp -p` keeps size and mtime; `cp` keeps only the size.
- **Nothing**, if only single-file commits followed the copy and the stamp is of
  no use.

The first failed open erases the missing store's stamp (`stampMembers`,
`src/cwal/cwal.zig:6410`; reproduced). A user normally learns about the problem
from a failed open, so the stamp is usually gone when it is needed.

Approved (D3, D4):

- Keep the old stamp for a slot whose store is missing. The layout stays the
  same. A wrong stamp can only cause the markers to be read, which is safe.
- Keep no stamp for a member whose WAL still has frames after the close (a
  checkpoint that failed or was not allowed, for example for a store that a
  prepared transaction holds, frames a replication source has not copied, or a
  reader outside Zova). The file alone lacks the commits in that WAL; with a
  stamp, a file moved without its WAL was reported as proven although it had
  lost them (reproduced, then fixed). A store moved together with such a WAL is
  therefore reported as not proven.
- The result says for each store whether size and mtime match the stamp.
- If they do not, the repair still succeeds, and the result and the CLI say
  that the file could not be shown to be the newest copy.

Refusing instead would be safer, but a plain `cp` to a new disk would then need
a force option. An ordinary open accepts an older copy without any message, so a
warning is already stricter than today. The documentation must state this limit.

## 5. Unfinished work in the set

"Reproduced" here means that the state survived the move with a symbolic link or
a changed path row in place of the repair.

| State | Repair | Evidence |
|---|---|---|
| Cross-file commit complete in every WAL, not checkpointed | Allowed if the WAL moved with the file; recovery needs no rollback | Reproduced |
| Cross-file commit that recovery would roll back | **Refused** (D5) | By reading |
| Prepared transaction that wrote only stores | Allowed. Prepare files name members by slot and identity, not by path | Reproduced: listed, then committed |
| Prepared transaction that holds main | **Refused with `Busy`** (D6) | Reproduced: a write to main returns `Busy`; the symbolic-link route works |
| Prepares of another installation (a copied set) | Refused, as every read-write open is today | Reproduced |
| Replication source | Allowed. The path change is an ordinary commit of main and is sent to standbys, which ignore the path. Backpressure does not refuse it: the paths are saved while the set is held alone, where the write gate does not check the limit. Accepted 2026-12-23: the commit is small, and a set that does not open could not acknowledge or forget a standby | Symbolic link reproduced, with status and export |
| Standby | Refused with `ReplicationStandby` | See below |
| Interrupted enable, disable or promotion | The open finishes it first, as today; if it cannot, the repair stops with that error | By reading |
| Promoted set with paths not adopted yet | Allowed. The row gets the new path, and the slot's override in `-node` is dropped after the checkpoint | By reading |
| Interrupted bind or unbind | The open's reconcile finishes or undoes it. A bind that did not finish has no row, so its file cannot be relocated | By reading; needs a test with that file missing |
| Online index build | Allowed. Builds are on main's tables and store no store path | Reproduced: resumed to the end |

**Why D5 refuses.** Recovery rolls a commit back when one member lacks it. After
a move there are two possible reasons: the crash came in the middle of the
commit, or the file at the new path is an older copy. The files look the same in
both cases. In the second, the rollback destroys a committed transaction in main
(reproduced in section 2.2). The way out is to put the file, or a symbolic link
to it, at the old path and open the set once.

**Why D6 refuses.** A prepared transaction that holds main blocks other commits
to main until it is resolved, so the new path cannot be saved. The way out: put
a symbolic link at the old path, open the set, resolve the transaction, remove
the link, then relocate. This costs more on Windows, where creating a symbolic
link needs a privilege or developer mode.

**Standby.** Its store files live in `<main>-standby/members/` under names from
the replication map, not under the paths in the binding rows. Reproduced: the
whole standby directory can be moved and still opens. A single renamed member
file gives `SqliteError`, and renaming it back repairs it. There is no path to
change.

**After a promotion**, the first read-write open writes absolute paths. Before
that open the directory can be moved, after it a move breaks the set
(reproduced). The repair covers that case.

## 6. Crash safety

| Killed | On disk | Next open | Repair again |
|---|---|---|---|
| During checks 1 to 5 | At most a `-shm` or `-wal` without frames next to the new file | Fails as before | Works |
| After the set is taken, before the commit | Also `-cwal-own` and `-cwal-mgate` next to the new file | Fails as before | Works |
| During the commit to main | A part of a WAL transaction, which SQLite ignores | Fails as before | Works |
| After the commit, before the checkpoint, nothing at the old path | The new path in main's WAL | Works: `addWalListed` (`cwal.zig:6100`) adds the store from the WAL | Works, changes nothing |
| The same, with another file at the old path | Main's file lists the old path, its WAL the new one | `CommitSetNeedsRepair` (`cwal.zig:6126`), or `BoundStoreInvalid` from the WAL-mode check | Works: the override gives both lists the new path |
| After the checkpoint | The new path in main's file | Works | Works, changes nothing |

All moved stores are changed in one commit, so a crash never leaves some
repaired and others not. The table comes from reading the code. Each row needs a
kill test, and the commit and checkpoint rows need the power-loss model too.

Only main is written after recovery. The store file itself gets no commit.

## 7. A store that is lost for good

Today such a set cannot be opened at all, so main's own tables and the other
stores are out of reach too. Neither `salvage` nor `backup` opens it.

Dropping the store would:

- lose every object, vector collection or graph in it, including commits that
  were only in its WAL;
- leave rows in main and other stores that refer to that data, which Zova cannot
  find because applications hold the ids;
- break the atomicity of past commits that wrote the lost store and others.

It also needs a different mechanism: an open without a member that the markers
name, a rewrite of those markers as `unbind` does (`markersNaming`, #295), and
rules for prepares and replication streams of that store. It can delete the
reference to data that is only misplaced, so it needs an explicit confirmation.

**Decision (D7):** separate work (#630), after this repair, and before 2.0
stable. A first step could be that `salvage` reads the remaining members, which
writes nothing to the set.

## 8. Public surface

### 8.1 What would change

| Item | Change | Approval |
|---|---|---|
| Storage format, SQLite schema, `-node`, prepare and replication files | **None** | not needed |
| Stored values | The `path` column of the moved stores | D1 |
| `-cwal-snap` | Same layout; a missing store's stamp is kept, not erased | D4 |
| Error codes | **None new** | not needed |
| Error messages | Name the missing store and its path | not needed |
| Zig API | New `relocateStores` and its types; new `takeErrorDetail` | D2 |
| C ABI | New `zova_database_relocate_stores`, a request struct and a move struct. No existing struct or function changes | D2 |
| CLI | New `relocate-stores`; text errors end with the detail, if there is one | D2 |
| Rust, Python, Go, JavaScript | One new function each. Not in `zova-wasm`, which has no bound stores | D2 |

The C request holds the main path, the array of moves (member, name, path) with
its length, the busy timeout, an optional result and the optional error message.

The call should open the set as `openForExtensionInspection` does, so that a
missing extension bundle does not block the repair.

### 8.2 Windows

By reading `notes/cwal-windows.md` and `src/cwal/os_windows.zig`; not tested.

- SQLite opens files without `FILE_SHARE_DELETE`, so a store that is open cannot
  be renamed, nor can its directory. The case in section 2.4 should not occur.
- A changed drive letter moves a whole set without touching a file. Every
  absolute path then breaks at once, which is why one call takes several stores.
- Whether two paths are the same file must be decided by `fileId`, not by name:
  case, short names and junctions differ.
- The stamp comparison works with NTFS times. A move to another volume changes
  the device and the file index.
- The Windows crash tests belong to #305's harness.

### 8.3 Tests

- One test per row of the tables in sections 2.2, 5 and 6 that the repair
  touches, with a byte comparison of all files after each refusal.
- Older copies: refused when the markers show it, warned about when only the
  stamp does, and accepted with "not proven" when nothing does.
- One, two and 30 moved stores, and one missing store that was not listed.
- Mutations: skip `bound_set_id`, skip the old path's WAL, allow the rollback,
  commit the paths one by one.
- Another process with the set open, on every platform.
- CLI and C ABI tests, and one round trip per binding.

### 8.4 Split and size

Sizes are estimates from reading the code, without a prototype.

| PR | Content | Engine and API lines | Test lines |
|---|---|---|---|
| 1 | Error messages that name the missing store (3.3) | ~60 | ~100 |
| 2 | Override, checks, no-rollback rule, commit, Zig API, stamp (D4), crash tests | ~500 | ~700 |
| 3 | C ABI, header, CLI, user documentation | ~350 | ~250 |
| 4 | Rust, Python, Go, JavaScript, synchronized snapshots | ~400 | ~250 |

PR 1 is useful alone. PR 2 carries the risk. It may run at the same time as
#305, which changes tests, `build.zig` and the test hooks in `cwal.zig`, not the
engine's behavior. The power-loss tests of PR 2 need the seed fix of #628.

PR 3 replaced the known limit in `README.md` by the new command.
The published alpha.1 notes stay as they are.
