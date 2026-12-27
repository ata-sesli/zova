# Copied, outdated and lost store files of a CWAL set (#632, #631, #630)

Status: the design as it was on 2026-12-24, before anything was built. #632 and
both parts of #631 were built since (section 3.2's second check as in
`cwal-store-file-after-kill-prototype.md`, variant S with the gap closed); #630
was not. What users see is in `docs/concurrency.md`. Code references are to
`87150b03` (main, 2026-12-24). This continues `notes/cwal-moved-store-file.md`
(#629), which reproduced the three problems on `666fa919`.

"Reproduced" means that the earlier note ran it. "By reading" means that I only
read the code. **Nothing was run for this note**, and no part of the design has a
prototype.

## 1. Summary

| | #632: a file copy uses the original's stores | #631: an older store file is not noticed | #630: a store is lost for good |
|---|---|---|---|
| Recommendation | Refuse a store whose ownership record names another main that still has it bound | Compare the file stamps after a clean close, and the shared page after a crash | First a `salvage` that passes over missing stores, then an explicit drop |
| Stored bytes in a database | none | none | none |
| Format, SQLite schema | no change | no change | no change |
| New public call | no | no | salvage: no. Drop: one Zig, one C, one CLI command, one per binding |
| New error code | no: `MemberOwned` | no: `CommitSetNeedsRepair` | no |
| Catches every case | no (section 2.3) | no (section 3.3) | not applicable |
| Engine lines, test lines (estimate) | 150, 300 | 150, 400 | salvage 100, 200. Drop 400, 600 |
| Block 2.0 stable? | **Yes** | **Yes for the first part**; the second if its prototype holds | **Yes** for salvage. Drop: planned before stable (#629, D7) |

Order: #632, #631 part 1, #630 salvage, #631 part 2, #630 drop.

## 2. #632: a file copy of a set writes to the original's stores

### 2.1 Cause

Main stores the path of each bound store, usually an absolute one. A copied main
therefore points to the original's stores. Both have the same `store_id` and
`bound_set_id`, so every identity check passes. One commit through the copy puts
its marker number into the original's store. The original's main lacks that number,
and its next open fails with `CommitSetNeedsRepair` (reproduced).

### 2.2 Recommended: use the ownership record that is already on disk

Every member has a side file `-cwal-own`. The first handle writes main's full path,
device and inode into it (`identity`, `cwal.zig:5975`) and all handles hold it
locked. **The record stays after the last handle closes**, and the next opener
overwrites it without reading it (`acquireMemberOnce`, `cwal.zig:6080`). It lies
beside the original's store, so a copied main meets the original's record.

Before it overwrites the record, the opener would read it. It refuses the store with
`MemberOwned` if all of these hold:

1. The record names another main: another path, and not the same file by device and
   inode.
2. A file exists at that path.
3. That main lists a store with the `bound_set_id` this store file has.
4. The path in that row leads to this same store file, by device and inode.

The message names the other main and says what to do: use `zova backup` for a copy,
or give the copy its own store files with `relocate-stores`, or remove the other
main if it is no longer used.

**`relocate-stores` needs a change for that.** It refuses with `BoundStoreExists`
while the old path holds another file of the same store (`checkOldPath`,
`src/database/relocate.zig`), and the original's store is such a file. It would have to
go on when the four points show that the file at the old path belongs to another main.

Points 3 and 4 keep the legitimate cases working:

| Case | Result |
|---|---|
| Main renamed or moved, nothing at the old path | Opens (point 2) |
| Store unbound, then bound to another main | Opens: `bind` writes a new `bound_set_id` (point 3) |
| Set and stores copied together, then `relocate-stores` on the copy | Opens: the copied record names the original, but the original's row leads to another file (point 4) |
| Main reached through a symbolic link or bind mount | Opens: the same file (point 1) |
| Main replaced in place, for example restored from a backup | Opens: the same path (point 1) |

The cost in an ordinary open is one read of about 100 bytes per store. The other
main is only read when the record names another one.

A relative path in the other main's row depends on the current directory of the
process. It would be resolved against the other main's directory, and the store
accepted when that does not lead to this file.

### 2.3 What it misses

- The side file was deleted, or the store was never opened after it was put there.
- The other main cannot be seen from here: another computer, container or mount.
- The other main lists the store only in its WAL. `bind` checkpoints main, so this
  needs a crash right after a bind.
- A set that a copy has already written to is not repaired. If the copy was the last
  one to open the store under alpha.1, the record names the copy. The **original** is
  then refused until the copy is removed. Today it opens, or fails with
  `CommitSetNeedsRepair`, depending on what the copy wrote.
- An abandoned original also blocks its copy. That is intended, but it is a new
  refusal for anyone who uses such a copy today.

### 2.4 The alternative: record main's identity in each store

`bind` would write main's device, inode and birth time into the store, as the node
state of a replicated set does (`checkInstallation`, `cwal_set.zig:2919`). It does
not depend on a side file. But it is a stored value, every legitimate move of main to
another disk needs a rewrite of every store, and it still has to look for the other
main to tell a move from a copy. It catches only the deleted side file in addition.
I do not recommend it.

### 2.5 Existing sets

| | Effect |
|---|---|
| alpha.1 sets | Protected at once: the record has the same content there |
| Moved sets (`relocateStores`) | Same check, on the new files. A relocation onto a store that another main still uses is refused |
| Backups | `backupTo` writes new files with their own paths; not affected |
| Standbys | Members live in the standby's own directory, and rows with other paths are not used; to be tested with a promotion |
| Prepared transactions | A copy with prepares is refused already (#407). If the new check comes first, the error changes |
| Plain WAL sets | Not covered: they have no `-cwal-own`. Two mains on one store there is outside #632 |

### 2.6 Tests

Each row of the table in 2.2, each miss in 2.3 as a documented result, a read-only
open, 1 and 30 stores, a copy opened while the original is open and after it closed,
kill tests around writing the record, Windows path spellings, and a mutation for each
of the four points.

## 3. #631: an older copy of a store at its path

### 3.1 Cause

The older file has the right identity. A commit to one store alone changes nothing in
main, by design (#310), so main cannot tell that the store lost it. After a crash,
recovery sees a commit that one member lacks. It takes it for an interrupted one and
rolls it back in main too (reproduced).

### 3.2 Recommended: two checks without stored bytes in the databases

**Part 1, after a clean close.** `-cwal-snap` holds size, modification time and
identity of every member as the last handle left it. An open compares them only to
decide whether it can skip reading the markers (`membersUnchanged`). It would also
refuse with `CommitSetNeedsRepair` when all of these hold:

- the last handle closed cleanly and left a stamp for each member;
- main has the recorded size and modification time;
- a store has another size or modification time.

Then something other than Zova changed that one file. A restore or copy of the whole
set changes main too, or keeps all times, and is not refused. Only size and
modification time count: a rename, a hard link or a change of rights is harmless.

The way out exists: `relocate-stores` with the store's present path. It opens the set
with that file, says that it cannot be shown to be the newest copy, and records a new
stamp at its close. No new call is needed. By reading, a move to the same path passes
all checks (`checkOldPath` accepts the same file); a test has to confirm it.

**Part 2, after a killed process.** The shared page also survives a kill. By reading,
it holds state from which the last committed position of a member may be derived, but
not the marker number of its last finished commit. The idea: when recovery is about to
roll back commit *n*, and the page shows that commit *n* had finished, the member that
lacks it is an older file. Recovery then refuses instead of rolling main back. If the
page only shows that *n* was still running, or shows nothing, recovery does what it
does today. This needs a prototype first, for two reasons:

- the page may need one more number per store, which changes the layout of
  `-cwal-snap` (a side file, not the storage format);
- after a power loss the page can be older or newer than the databases. A page that is
  ahead would refuse a set that is fine. The power-loss model (#567) must show that
  this cannot happen, or the check applies only when the computer was not restarted.

**Replication.** Both parts run before the source continues. For an accepted older
store on a source, the history has to be marked as interrupted, as for other changes
from outside (F10), so that no later envelope goes out as if nothing happened.

### 3.3 What it misses

- A store replaced after a power loss, or after a kill followed by a restart.
- An older copy given the recorded size and modification time.
- Main and store both replaced by copies of different ages.
- `-cwal-snap` deleted, or a store without a stamp (its WAL kept frames at the close).
- Part 1 refuses a harmless change too: the same content written again with `cp`.

### 3.4 The alternative: a stored counter

Each store counts its commits, and main keeps the last known count of every store.
This is the only way to catch a replacement after a power loss. **No option without
stored bytes can do that**, because after a power loss nothing else is known to be
newer than the files. But main would have to be written with every commit to a store,
which gives up commits that touch one file only, or would only know the count of the
last cross-file commit or clean close. In that form it adds little to part 1 and still
needs approval for a stored value. I do not recommend it for 2.0.

### 3.5 Existing sets

| | Effect |
|---|---|
| alpha.1 sets | Part 1 works at the first open if the layout stays the same; otherwise from the first clean close on |
| Moved sets | A move to another disk goes through `relocateStores`, which does its own comparison and warns. It must not be refused by part 1 |
| Backups | A backup opened for the first time has no stamps; not affected |
| Standbys | The applier writes the members; its closes must leave correct stamps. To be tested |
| Prepared transactions | A store whose WAL keeps the prepared frames gets no stamp, so part 1 does not protect it |

### 3.6 Tests

The four rows of the table in #631 with the new result. Whole-set restores with and
without kept times. A store touched, renamed, linked and copied. The way out through
`relocate-stores`. Power loss at each write of `-cwal-snap`, with the condition that a
set Zova alone has written is never refused. A replication source. A mutation for each
condition.

## 4. #630: a store that is lost for good

### 4.1 First step: salvage (recommended to ship first)

**Yes, a salvage that writes nothing to the set can ship first.** The code is mostly
there. For `CommitSetNeedsRepair`, `salvage` already reads every member through plain
SQLite, read-only, without recovery (`openRefusedCwalSetForSalvage...`,
`zova.zig:1527`), and copies what it finds into a new file. It fails here only because
it attaches every listed store.

The change:

- Take this path also when the open failed because a listed store's file is missing
  (`NotZovaDatabase` or `CantOpen` today).
- Pass over the missing stores, and keep the slots of the others.
- Name each missing store and its recorded path in the text and JSON report, and count
  the salvage as incomplete.
- Say that main and the remaining stores may disagree about the last commit that
  wrote more than one file, as the report does for a refused set today.

No API, format or error code changes. The JSON report gains fields. It does not work
for a set with replication enabled, because `salvage` does not read its protected
files (`refuseProtectedSalvage`). Such a set also cannot be opened to disable
replication, so it needs the second step or a standby.

### 4.2 Second step: drop the store

One call without a handle, in the form of `relocateStores`:

```zig
pub fn dropLostStore(path: [:0]const u8, kind: StoreKind, name: []const u8, options: DropLostStoreOptions) Error!DropLostStoreResult
```

```sh
zova drop-lost-store main.zova object-store:images --confirm-data-loss
```

1. Hold the set alone; otherwise `Busy`.
2. Refuse with `BoundStoreExists` if a file is at the recorded path. The store is
   then not lost, and `unbind` or `relocate-stores` is the right call.
3. Open without that store. Recovery treats it as absent on purpose: a commit whose
   marker names it counts as complete if every **other** member of it has the commit,
   and is rolled back on the others if one of those lacks it.
4. In one commit, delete the binding row and rewrite every marker that names the slot,
   as `unbind` does (`markersNaming`).
5. Checkpoint, close, and return what was dropped.

| State | Result |
|---|---|
| Prepared transaction that wrote the lost store | **Refused** with `Busy`. It can neither commit nor roll back whole; the user has to decide its outcome first, which needs its own rule (decision 7) |
| Prepared transaction that holds main | Refused with `Busy`, as in `relocateStores` |
| Other prepared transactions | Allowed |
| Replication source | Allowed; the history is marked as interrupted and must be minted again |
| Standby | Refused with `ReplicationStandby`: bootstrap it again |
| Several stores lost | All must be named in one call, as in `relocateStores` |
| Killed at any step | Before the commit the set is as it was. After it the store is gone. Calling again works |

What the user loses must be in the message and the documentation: all data of the
store, including commits only in its WAL; references to it elsewhere stay and Zova
cannot find them; past commits that wrote it are no longer whole.

### 4.3 The alternative: salvage only

Users salvage into a new file and give up the set. There is no new public call and no
new recovery rule. But the result is one file instead of a set, its replication history
and prepared transactions are gone, a replicated set gets no help at all, and a large
set must be copied whole because of one small store. It would be enough for 2.0 if the
drop is moved to 2.1.

### 4.4 Existing sets

alpha.1 sets work the same: the binding row and the markers have the same form. Moved
sets are ordinary sets. A backup made before the loss is better than either step, and
the messages should say so first.

### 4.5 Tests

Salvage: each kind of store missing, one of several, a missing directory, after a
crash, with prepares, with replication (refused), and all source files unchanged byte
for byte. Drop: a kill at each step and the power-loss model for the commit, every row
of the table above, a store file that comes back afterwards, and one round trip for
each binding.

## 5. Decisions for the user

1. **#632:** May an open fail with `MemberOwned` when the store file still belongs to
   another main that exists? It protects the original, and it also stops people who
   use such a copy today. `relocate-stores` would then accept a copy whose original
   still exists, which it refuses today. *Recommended: yes, before 2.0 stable.*
2. **#631 part 1:** May an open fail with `CommitSetNeedsRepair` when one store file
   was changed by something other than Zova after a clean close, with
   `relocate-stores` as the way to accept the file? *Recommended: yes, before 2.0
   stable.*
3. **#631 part 2:** May I build a prototype that keeps recovery from rolling main back
   because of an older store file after a crash? It may change the layout of the side
   file `-cwal-snap`. *Recommended: yes, the prototype only; decide after it.*
4. **#631 limit:** Is it acceptable that a store file replaced after a power loss
   stays undetected, and that the documentation says so? Catching it needs a stored
   value. *Recommended: yes.*
5. **#630 step 1:** May `salvage` read a set whose store file is missing, and report
   the store as lost? *Recommended: yes, first.*
6. **#630 step 2:** Is the drop a new public call (Zig, C, CLI and every binding) in
   2.0, or does it wait for 2.1? *Recommended: 2.0, as decided in #629, after the
   other items.*
7. **#630 and prepares:** If a prepared transaction wrote the lost store, should the
   drop refuse until someone gives an outcome for it, with no way out in 2.0 except
   salvage? *Recommended: yes.*
