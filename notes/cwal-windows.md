# CWAL on Windows: design note (#304)

Status: the decisions of section 12 are approved. The port is written, in the
pull requests of section 7; the last one turns CWAL on for Windows x86_64.
Written against main at `e4198b2a`; target Windows x86_64 on NTFS. Sections
4.4, 5.2, 10 and 13 were corrected after the first probe runs. The file
identity was decided after them: keep the three fields and document the
limit (5.2).

## 1. Summary

CWAL can be ported to Windows without a stored-format, ABI or API change,
and without editing the vendored SQLite. The mapping in #304 holds for most
of the engine. It fails or is incomplete in the places below. The choices
that follow from them are listed for the maintainer in section 12; no engine
work that depends on one starts before it is decided.

| # | Where #304's mapping does not hold | Proposal |
| --- | --- | --- |
| 1 | Protection renames a WAL that this handle's own SQLite has open. Windows refuses. | The CWAL VFS closes the real WAL file, renames it, and opens it again under the new name (3.2) |
| 2 | Promotion renames a directory while it holds files open inside it. Windows refuses, whatever the share mode. | Close those files first (3.3) |
| 3 | A source archive is replaced while other processes have the old one open. A plain rename refuses. | Rename with POSIX semantics (3.4) |
| 4 | The page lock file's byte ranges are locked as a run and unlocked byte by byte. `UnlockFileEx` needs the exact range. | One lock per byte (4.2) |
| 5 | An exclusive try-lock probe makes two concurrent probes see each other as a live holder, which ends in a false `ProtocolViolation`. | A shared try-lock probe (4.3) |
| 6 | After `TerminateProcess`, locks of one dead process on different files can go away at different times. One comment in the engine, and the recovery built on it, assumes they do not. | A bounded retry in two places (4.4) |
| 7 | Reading the `-shm` head with `ReadFile`: Microsoft does not guarantee that it agrees with other processes' mapped views. | Read through a short-lived mapped view (6.2) |
| 8 | "No directory sync exists; NTFS metadata journaling keeps the order." Microsoft documents consistency after a crash, not durability of an unflushed rename. | Flush the renamed file explicitly; power-loss proof stays in #305 (5.3) |
| 9 | "Same 4096-byte layout" for `-cwal-snap`: the page is 16,384 bytes since layout 3. | Outdated text, no design effect |

The three points to settle first:

1. **Rename and delete of open files:** cases 1–3 above need engine changes.
   Every other rename, delete and truncate works with the engine's own
   handles closed first or opened with `FILE_SHARE_DELETE` (section 3).
2. **Lock properties:** (a), (b), (c) and (e) map to `LockFileEx`, with (e)
   weaker: release after a kill is not immediate. (d) needs the shared
   probe (section 4).
3. **Identity:** volume serial, file index and creation time fit the stored
   fields. NTFS can give a recreated file its old creation time, so on NTFS
   the file index must tell the two apart, not the birth time. The index
  itself comes back after 65,535 reuses, a documented limit (section 5).

### How claims are marked

There is no Windows machine for this work. Section 10 has what a probe
program found on Windows CI; nothing else here was run on Windows.

- **[D]**: documented by Microsoft; the source is linked.
- **[S]**: read in SQLite's vendored source, `vendor/sqlite3.53.4/sqlite3.c`.
- **[V]**: not established by a source; to be verified on Windows CI before
  code depends on it. Section 10 collects them.

Statements about Zova itself come from reading the code at `e4198b2a`.

## 2. Mechanism by mechanism

| POSIX today | Windows | Difference that matters | Why the invariant still holds |
| --- | --- | --- | --- |
| `unix` VFS wrapped by the CWAL VFS | `win32` VFS wrapped by the same shim | Share mode without `FILE_SHARE_DELETE` [S, line 54224]; shm locks on a per-connection handle [S, `winShmLock`] | The shim calls only `sqlite3_io_methods` of the real file and assumes nothing about its handles. Section 3 covers the share mode |
| `flock` on `-cwal-gate`, `-cwal-alive`, `-cwal-own`, `-cwal-mgate`, replication `state`, standby `apply` | `LockFileEx`, one byte at 0x40000000 | Mandatory; no conversion; slower release after a kill | Section 4. The byte is past the content, so mandatory locks never block the engine's own reads and writes |
| OFD byte locks on `-cwal-lock` and the lease file `producer` | `LockFileEx` on the same byte offsets | No query; exact-range unlock | Section 4. Both files are empty, and locking past the end of a file is allowed [[D]][LockFileEx] |
| `mmap` of `-cwal-snap` | `CreateFileMappingW`, `MapViewOfFile` | Views of one file are coherent between processes [[D]][CreateFileMappingW]; new bytes of a grown file are not guaranteed to be zero [[D]][CreateFileMappingW] | Atomics on the view work as on POSIX. Growth writes explicit zeros, under the gate |
| `msync`/`fsync` of the page | `FlushViewOfFile`, then `FlushFileBuffers` | `FlushViewOfFile` alone does not wait for the disk [[D]][FlushViewOfFile] | Same order: page on disk before the step that relies on it |
| `stat` dev, ino, nlink, btime | `GetFileInformationByHandle`; creation time | Section 5 | Section 5 |
| `realpath`, path compare | `GetFinalPathNameByHandleW`, case-insensitive compare | Resolves junctions and links [[D]][GetFinalPathNameByHandleW] | Aliases still end at one identity; identity, not the name, decides. As built, SQLite on Windows resolves nothing, so the engine gives it the resolved name: a junction, a symbolic link, a short name or another letter case leads to the same set and the same side files |
| `fsync`, `F_FULLFSYNC` | `FlushFileBuffers` | Needs `GENERIC_WRITE` [[D]][FlushFileBuffers] | Same place in every sequence. The open mode of each handle that syncs gets write access |
| directory `fsync` | none documented | Section 5.3 | Section 5.3 |
| `rename`, `unlink`, `rmdir`, `ftruncate` | section 3 | Open handles block them | Section 3 |
| `pread`, `pwrite`, `lseek` | `ReadFile`, `WriteFile` with an offset in `OVERLAPPED`; `GetFileSizeEx` | They move the handle's file position | Engine I/O is positioned; the four `lseek` calls only ask for the size |
| `O_CLOEXEC` | handles are not inheritable unless asked | none | Same: a child process never gets a lock-bearing handle |
| `usleep`, `nanosleep` | `SwitchToThread` for spins; a waitable timer with `CREATE_WAITABLE_TIMER_HIGH_RESOLUTION` for timed waits | The flag needs Windows 10 1803 [[D]][CreateWaitableTimerExW] | Waits are only pacing. A longer wait costs latency, not correctness. Without the flag: an ordinary timer |
| futex wait on `commit_seq` (Linux) | bounded polling | `WaitOnAddress` works inside one process only [[D]][WaitOnAddress] | `repl_source.waitCommit` already polls on platforms without a shared wait. `WaitOnAddress` serves `Producer.stopping`, which is process-local |
| `errno` | `GetLastError`, mapped in one function | `ENOENT` is two codes (file, path); a file pending deletion gives `ERROR_ACCESS_DENIED` [[D]][DeleteFileW] | The OS layer returns a small enum: not found, exists, busy, not empty, I/O. Callers stop reading `errno` |
| `_exit` in `fault.crash` | `TerminateProcess(GetCurrentProcess(), 0xC0DE)` | Does not return for the own process [[D]][TerminateProcess] | Test builds only |

**Busy, not Io.** Another process (antivirus, indexer, backup) can hold a
file without the share mode we need. `ERROR_SHARING_VIOLATION`,
`ERROR_LOCK_VIOLATION`, and `ERROR_ACCESS_DENIED` on a file pending deletion
become the enum's `busy`. The OS layer retries within the caller's busy
timeout and then returns `Busy`. `ERROR_ACCESS_DENIED` also means a real
permission problem, so after the timeout the OS layer checks whether the file
can be opened at all and returns `Io` if not.

## 3. Rename, delete and truncate

### 3.1 The rules

- SQLite's `win32` VFS opens the database, WAL and `-shm` with
  `FILE_SHARE_READ | FILE_SHARE_WRITE` [S, lines 54224–54226]. While such a
  handle is open, a delete or rename of the file fails with a sharing
  violation [[D]][CreateFileW].
- The engine's own handles are opened with `FILE_SHARE_DELETE` as well. That
  allows deletes. For a rename, Microsoft's driver documentation still says
  "A file cannot be renamed if it has any open handles"
  [[D]][FILE_RENAME_INFORMATION]. In practice handles with
  `FILE_SHARE_DELETE` are widely assumed to allow it, but no source I found
  states it. **This note never relies on renaming an open file.**
- With `FILE_RENAME_FLAG_POSIX_SEMANTICS` and `REPLACE_IF_EXISTS`, the
  *target* may have open handles. They keep the old content, and new opens
  get the new file: POSIX `rename` semantics [[D]][FILE_RENAME_INFORMATION].
  Needs Windows 10 1607. Whether every open target handle must have
  `FILE_SHARE_DELETE` is [V]; the design assumes it must.
- A directory cannot be renamed while any file below it is open
  [[D]][FILE_RENAME_INFORMATION], whatever its share mode
  [[D]][MS-FSA rename].
- A plain delete removes the name when the last handle closes; until then
  new opens fail with `ERROR_ACCESS_DENIED` [[D]][DeleteFileW]. A POSIX delete
  (`FILE_DISPOSITION_POSIX_SEMANTICS`) removes the name when the deleting
  handle closes, but is refused while a view of the file is mapped
  [[D]][FILE_DISPOSITION_INFORMATION_EX].
- A file cannot be truncated while a view of it is mapped
  [[D]][SetEndOfFile].

Both POSIX forms go through `SetFileInformationByHandle` with
`FileRenameInfoEx` and `FileDispositionInfoEx`. Microsoft's structure page
names the class [[D]][FILE_RENAME_INFO], but the function's own class table
does not list it. The first Windows CI probe settles that [V]; the fallback
entry point is `NtSetInformationFile` in `ntdll`.

### 3.2 Case 1: protection renames an open WAL

`protect.protect` and `protect.unprotect` rename `<f>-wal` to `<f>-zwal` and
back. Enable (step 4) and disable call them through `setProtection`
([cwal_set.zig:2449](../src/database/cwal_set.zig)) while this handle's own
SQLite connection has that WAL open. No other handle has the set open:
`-alive` is held exclusively, and a TRUNCATE checkpoint has emptied every
WAL.

**Option A (recommended): reopen inside the CWAL VFS.** SQLite's pager holds
the shim's `File`, not the `win32` file. For one member at a time:

1. close the real WAL file (`File.real`);
2. rename, with the busy retry;
3. open the real file under the new name, with the flags of the first open;
4. switch the protected flag (`cwal.setFileProtection`, as today).

Why it is safe:

- the set is held alone and the WAL has no frame, so nobody reads or writes
  it in between;
- SQLite takes no lock on the WAL handle; its locks are on the database file
  and the `-shm`, which stay open;
- a crash between the steps leaves exactly the states a crash leaves today
  (renamed or not), which the next open already repairs;
- if step 3 fails, the shim file answers every call with an I/O error, the
  transition fails, and the next open repairs it.

It needs one new pointer per member, from the connection to its WAL `File`
(today only `member_db` exists). It can be used on POSIX too, so Linux CI
runs the same path.

**Option B: add `FILE_SHARE_DELETE` through `xSetSystemCall("CreateFileW")`.**
Not recommended. It changes every SQLite open in the host process, other
processes still open without the flag, and it renames an open file, which
3.1 says no source allows.

`protectCandidate` (bind) and `finishPendingUnbind` work on a store that no
handle has open. They need only the busy retry. `unprotectCandidate` uses
option A when the connection still has the slot.

### 3.3 Case 2: promotion renames the standby directory

`Applier.promote` ([replication_standby.zig:462](../src/replication_standby.zig))
renames `<main>-standby` to `<main>-stores` in its step 6. By then it has
closed its SQLite connection, but it still has up to three files open inside
that directory: `sidecar.record_fd`, whose lock is the standby's lock,
`sidecar.tail_fd`, and the member map. Windows refuses the rename.

**Proposal:** close the three handles just before the rename.

The standby's lock is then released a moment before the directory moves. That
is safe, because the two durable steps before it already decide the outcome:
the fence file `<main>-standby/promote`, and node state `promoting`.

- Another `Applier.open` in that moment finds the fence and can only finish
  the same promotion. Its open files make our rename fail with `busy`; we
  retry within the busy timeout, then return `Busy`.
- If it finishes first, our rename finds no source. If node state then says
  `promoting` or `promoted` for our cut and `<main>-stores` exists, we
  continue with the idempotent last steps and return the same position.
- A reader cannot come in: node state `promoting` refuses it.
- A crash there is the documented crash before step 6: the standby is fenced
  and `promote` is run again.

### 3.4 Case 3: replacing a source archive

`Source.createArchive` ([repl_source.zig:1075](../src/cwal/repl_source.zig))
writes `archive-<s>.new`, syncs it and renames it over `archive-<s>`. Its own
descriptor stays open across the rename, and other processes cache the old
archive open (`archiveFd`) until they notice a new durable cut.

**Proposal:** open archives with `FILE_SHARE_DELETE`, close our own handle
before the rename, use the POSIX-semantics rename, open the final name again.
The old handles keep the old content, as on POSIX.

**Fallback** if CI shows the POSIX rename is not usable: a handle closes its
cached archives when it releases the history lock. Only the lock holder then
has one open. That costs one open per member and history-lock hold, and no
stored change.

### 3.5 Every rename

| Operation | Handles open today | On Windows |
| --- | --- | --- |
| WAL protect/unprotect in enable and disable | own SQLite connection | 3.2 |
| WAL protect in bind, unprotect in unbind recovery | none | plain rename, busy retry |
| `<main>-standby` → `<main>-stores` | own record, tail, map | 3.3 |
| `archive-<s>.new` → `archive-<s>` | own source handle; other processes' target handles | 3.4 |
| `-node.new` → `-node` (`node_state.write`) | own source handle; readers open the target briefly | close first; POSIX rename |
| `state.new` → `state` (`repl_state.File.create`) | own source handle; no target | close first |
| `map.new` → map (`replication_map.rewrite`) | none | POSIX rename |
| `<xid>.zprep.tmp` → `.zprep` (`writeSidecar`) | none | plain rename |
| `.zprep` → `.zprep-retired` (`dropSidecar`) | **a cut in another process may be reading the source** | a reader opens it, reads it whole and closes it, so a busy retry is enough. If the timeout still ends, the call returns `Busy`. The outcome is already durable, so the hold is released by the next resolve or by `sweepResolved` at a writer's open, as after a crash there |
| standby prepare files, tmp → final (`writePrepareFile`) | none | plain rename |

"Busy retry" means: `os_windows.rename` and `unlink` repeat a call that
another handle refuses for at most one second, and then return `Busy`, which
the engine passes on instead of `Io`. The time does not depend on the busy
timeout, since a connection without one must not fail because a scanner had
the file open for a moment.

An enable of replication that ends this way after its first step undoes what
it did, so `Busy` still means that nothing changed. A disable cannot: its
history is already gone. It returns `Busy`, its handle stays read-only, and
the next read-write open finishes it, as after a crash.

### 3.6 Every delete

| Operation | Who may have the file open | On Windows |
| --- | --- | --- |
| `protect.removeStateDir`: state, archives, segments, lease, then `rmdir` | nobody: the set is held alone, own source is closed first | POSIX delete, so the directory is empty at `rmdir`. A foreign handle: busy retry. Today "not empty" means `ProtocolViolation`; after a delete that was still pending it must mean `Busy` |
| `repl_history.removeReclaimed`: old segments | readers of other processes | best effort already; stays for the next pass |
| `endArchive`, `removeEndedArchives` | other processes' cached archives | best effort already; POSIX delete |
| `deleteRetired`, `removeRetired`, `sweepRetired` | nobody under the history lock | best effort already |
| `takeBackSidecar` | nobody | must succeed; busy retry, then the existing "not rolled back" path (fence) |
| `node_state.remove` | called only by tests today | POSIX delete |
| `removeDeparted`: files of a store that left the standby | **readers that still have the store attached through SQLite handles** | the delete fails, the files stay until `removeUnmapped` at the next applier open. Already best effort; the cost is disk space, and one second for the apply: the first refused file ends the attempt. This is the one visible difference from Linux |
| `writeMemberFile`: leftovers of an interrupted bootstrap | nobody expected | `Io` becomes `Busy` on a sharing violation |
| `deletePrepared`, `prune`, `sweepPrepared`, `removeUnlistedPrepares`, `removeSidecarFiles`, export `removeFiles` | nobody, or the own process | close own handles first; busy retry |
| SQLite's own WAL and `-shm` delete at the last close | SQLite closes its handle first | `winDelete` retries by itself [S, line 54377] |

`-cwal-deleted`, named in #304, exists only in the test power-loss model
(`overlay` in `cwal.zig`), not in the engine. Migration publication already
runs on Windows (`CreateHardLinkW`) and does not change.

### 3.7 Every truncate

| Operation | On Windows |
| --- | --- |
| WAL: TRUNCATE checkpoint, `rollBackMember`, `discardUnpublished` | the WAL is never mapped. No difference |
| Database file | never mapped: the shim offers no `xFetch`. No difference |
| `-shm`: `resetShm`, and SQLite's own truncate by the first opener (`winLockSharedMemory`) | fails if any view is still mapped. A process that is being torn down can still have one, and SQLite then returns an I/O error, not busy. The shim repeats that open for at most one second: SQLite keeps its handles after the failure, so the same `xShmMap` call can be made again |
| `-cwal-own` | content written under its own lock; never mapped |
| `-cwal-snap` | only grown, under the gate, before it is mapped. Fill with zeros by writing |

## 4. Locks

### 4.1 The five properties

| Property (#314) | `LockFileEx` | Status |
| --- | --- | --- |
| (a) belongs to the open handle | A second handle of the same process cannot access a region the first locked [[D]][LockFileEx] | documented; test program on CI |
| (b) shared and exclusive | yes. One trap: on **one** handle a shared lock may overlap an exclusive one, and then two unlocks are needed [[D]][LockFileEx] | the OS layer never stacks (4.2) |
| (c) non-blocking try | `LOCKFILE_FAIL_IMMEDIATELY` [[D]][LockFileEx] | documented; test program on CI |
| (d) detect a dead holder | no query exists | shared probe (4.3) |
| (e) released on death and close | `CloseHandle` releases before it returns [[D]][UnlockFileEx]. After process death the system releases, but "the time it takes … depends upon available system resources" [[D]][LockFileEx] | weaker than POSIX (4.4) |

A blocking wait is `LockFileEx` without the fail flag on a synchronous
handle [[D]][LockFileEx]. Each connection has its own handles, so a waiting
thread blocks only itself. Order among waiters is not documented; the
protocol does not assume an order on POSIX either.

### 4.2 No conversion, exact unlock

- **Conversion.** `flock` converts by unlocking first, and the engine already
  assumes that (`acquireMember`, `aloneAfterMapping`, `close`). The Windows
  `lock()` does the same: unlock what this handle holds, then lock. On
  failure the old lock is gone, as with `flock`.
- **OFD conversions.** `F_OFD_SETLK` can convert atomically. I found no caller
  that upgrades a held `R[m]` from shared to exclusive: the gate refuses it,
  and `reserve`, `recoverFence` and `settledCut` start with none held. The OS
  layer asserts that a byte is not already held by the handle, on every
  platform, so Linux CI would find a missed case.
- **Ranges.** `UnlockFileEx` needs exactly the range that was locked
  [[D]][UnlockFileEx]. `reserveRun` locks a run and later code unlocks single
  bytes; `releaseAll` unlocks a run over bytes locked one at a time. On
  Windows `tryLockRange` locks byte by byte and undoes its own on the first
  failure. It never waits, so it cannot deadlock. It is not atomic: two
  handles that try overlapping runs can both fail where POSIX lets one
  through. Both already treat that as a conflict and retry. Cost: at most 31
  calls instead of one.
- The OS layer keeps a small table of what each handle holds. It is needed
  for the conversion, the assert and the probe.

### 4.3 The death probe

`ofd.heldElsewhere` answers "does another handle hold this byte" with
`F_OFD_GETLK`, which takes nothing. Windows has no such call. Its callers:

| Caller | Byte | How live owners hold it |
| --- | --- | --- |
| `slotAlive` (death check), `writerPresent` | writer slot | exclusive |
| `replProducerRunning` | producer lease | exclusive |
| `exportPinned` | export pin | exclusive |
| `settledCut` | `R[m]` | a live writer: exclusive. Shared holders are readers of the member and do not count |

**Proposal: a shared, non-blocking try-lock, released at once.** The byte
counts as held if the try fails.

- **It cannot disturb a live holder.** The holder's lock is not touched; the
  try fails.
- **It cannot miss a live owner.** Every owner above holds the byte
  exclusively, which excludes a shared lock.
- **Two probes do not see each other**, since both are shared. With an
  exclusive probe they would: handles A and B check the same dead writer, B's
  probe fails against A's, and B's death check reports a live writer without
  its reservation, a false `ProtocolViolation`. That is why the probe must
  not be exclusive.
- **What it can disturb is a new claimant** that tries to take the byte
  exclusively during the few microseconds of the probe. `claimWriterSlot`
  then takes the next slot; a new producer or a writer that does not wait
  would see a spurious `Busy`. The OS layer therefore repeats a failed
  exclusive try on these bytes a few times before it reports the conflict.
  Safety does not depend on it: a claimant that failed has nothing.
- **The handle's own lock** is answered from the table in 4.2, because a
  shared try over the handle's own exclusive lock would succeed.

A one-byte `WriteFile` probe would take no lock at all, but its behaviour on
an empty file and its error code are not documented, and it is not #304's
mapping. Not recommended.

### 4.4 Locks that outlive their process

After `TerminateProcess` the locks of the dead process go away some time
later, and nothing documents the order between its handles, or between the
bytes of one handle. A lock that stays *longer* is safe everywhere: the
holder looks alive a little longer, and waits, tries and cuts behave as with
a live holder. Two places draw a conclusion from *one* lock being free while
*another* is held:

1. **`deathCheck`.** The checker got `R[m]`, so it expects the slot byte of
   the writer named there to be free, and otherwise reports
   `ProtocolViolation` for a "live writer without its reservation". If a dead
   writer's `R[m]` is released first, that report is false. **Fix:** repeat
   the probe for a bounded time (1 s) before reporting. The checker must
   release the page lock between two tries, then take it again and read the
   entries anew: the byte can also be held by an open that waits for that
   lock (section 13), and it cannot give the byte back before it has it.
2. **`-alive` and the wal-index.** `openCoordination` relies on: if another
   handle still holds `-alive` after our SQLite has mapped every member, that
   handle had the wal-indexes mapped all along, so our open did not rebuild
   one. If a dead process's `-shm` lock goes first and its `-alive` lock
   later, SQLite sees no other user, truncates the wal-index and rebuilds it
   from the WAL, including frames that were never published, while `-alive`
   says a holder is still there. Recovery is then skipped. **This invariant
   does not hold on Windows as the code is written.** **Fix:** the shim
   already sees a rebuild (`rebuildStarts`). Every live handle has main's
   wal-index mapped, so if an open that is not alone found that index empty,
   the holder of `-alive` is a dead process. The open waits within the busy
   timeout until it can take `-alive` exclusively, closes SQLite and
   recovers, as the late-alone path already did; `Busy` if the lock stays.
   Closing is safe: it runs no checkpoint, so no unpublished frame reaches a
   database file.

   Only main's index decides. The first version of this note said "a
   wal-index", but a live handle can have a *store* not attached yet (a bind
   in another handle), and an open would then wait for a handle that is
   alive. `pinMapped` already checks what happened to a store while no live
   handle had it mapped (#416); it leaves out main because of this
   invariant.

Point 2 was reproduced on Linux with a lock that a test keeps: a handle died
in a commit, another program then committed to main, and the next open ran no
recovery, so its first commit failed with `ProtocolViolation`. Whether a
dying process can leave that state on POSIX by itself (it closes its
descriptors one after another) is not known. The fix is platform-neutral.

`-cwal-own` can also outlive its process: a set opened under another main
path then gets `MemberOwned`. On Windows that check is repeated for at most
one second.

### 4.5 Mandatory locks

A lock blocks `ReadFile` and `WriteFile` of other handles in its range; an
exclusive lock blocks reads too [[D]][LockFileEx]. Mapped views ignore byte
locks [[D]][Locking byte ranges]. The engine's lock bytes are at 0x40000000
in files with content, and in files that are empty otherwise. Only `-shm`
mixes the two (6.2).

## 5. Identity and durable replace

### 5.1 Fields

| Stored field (u64 each) | POSIX | Windows |
| --- | --- | --- |
| device | `st_dev` | volume serial number (32 bits) |
| inode | `st_ino` | file index (64 bits) |
| birth time | nanoseconds since 1970 | creation time (100 ns units since 1601), converted |

They fit the prepare file header, the node state and the clean-close stamps
as they are. **No stored-format change.** `nNumberOfLinks` replaces
`st_nlink`, so a second hard link is refused as today.

The file index is unique on the volume while the file exists and does not
change on NTFS until the file is deleted
[[D]][BY_HANDLE_FILE_INFORMATION]. On ReFS the 64-bit index is not unique,
and on FAT it can change [[D]][BY_HANDLE_FILE_INFORMATION], which breaks alias
safety: see 6.4.

### 5.2 Birth time on NTFS

Prepared transactions compare device, inode and birth time to recognise the
installation they belong to. On ext4 the birth time does the work, because a
new file can get the inode that was just freed.

NTFS has "tunneling": a file deleted and recreated, or renamed away and
recreated, under the same name within about 15 seconds gets the **old
creation time** back [[D]][Tunneling], [[D]][MS-FSA tunnel cache].

| Case | File index | Creation time | Recognised as another file |
| --- | --- | --- | --- |
| Copied to a new name | new | new | yes |
| Deleted and recreated under the same name, within 15 s | new | **old** | only by the index |
| Same, later | new | new | yes |
| Restored by a tool that sets the creation time | new | old | only by the index |
| Content copied over the existing file | same | same | no. Same as `cp` over a file on POSIX |
| Volume cloned as a whole | same | same | no. Same as on POSIX |

So within those 15 seconds the index has to differ for a recreated file.
Microsoft's page only says that ids "are not guaranteed to be unique over
time" [[D]][BY_HANDLE_FILE_INFORMATION], and the probe shows that they are
not. A mismatch always fails closed: the prepare is refused, not applied to
a wrong file.

**Measured** (Windows Server 2022 and 2025; two runs of 200,000 rounds each,
for a file deleted and recreated, and for one replaced by a rename):

- The upper 16 bits of the index count the reuses of a file record, and they
  wrap. In three of the four delete-and-recreate series the first file's
  index came back after exactly 65,535 rounds. Every series had repeats.
- No file had the index of the file it directly replaced.
- No index repeated *together with* its creation time, in the four series of
  the second run; the first run's count could miss some. The second run had
  31,296 to 68,930 repeated indexes per series.
- Tunneling did not keep one creation time for that long. The fastest series
  took 7.6 s for 200,000 rounds, half of the documented 15 s, and the
  creation time still changed in 511 of them. Every time an index came back
  in it, the creation time had changed in between.

**Not measured:** why tunneling loses the old time that early, so an
unbroken chain of 65,535 rounds is unlikely but not excluded; other volumes
and other Windows versions; and a tool that sets the creation time itself,
for which only the index tells the files apart.

**What a repeat of both could do.** The identity is main's only.

- *Prepared transactions.* A sidecar would be taken for one of this
  installation. Before a commit resolution applies anything, it also checks
  every write member (`checkStores`, `checkBase`): the store identity, which
  is zero for main and so says nothing about it, and the base identity
  (#405), main included: page count, header fields and a hash of the pages
  the images rest on. A wrong file has to match those too. The base identity
  is documented as no detector of every write. An abort applies no images
  and checks only the store identity of its lowest write member.
- *Node state.* `sameInstallation` has no second check of that kind. On a
  replication-enabled set, a writer's open also compares main's history id
  with the node's (`checkHistoryIdentity`), which catches a different
  database but not an older copy with the same history. A standby's open
  (`checkNode`) relies on the identity alone.

**Decided (2026-12-22): keep and document.** Volume serial, file index and
creation time stay the identity on Windows, with no new stored field. The
limit: a file that has both the index and the creation time of an earlier
file on the same volume is taken for that file. For a file deleted and
recreated, the index has to come back, which the probe saw after 65,535
reuses of a file record, while the creation time is still the old one, which
it never saw. A tool that
sets the creation time can bring back the second value by itself. The user
documentation gets this limit when CWAL ships on Windows (PR 8).

The probe keeps two hard checks: a recreated file never has the index of the
file it directly replaced, and no index repeats together with its creation
time. If either fails, the decision has to be made again.

**Clean-close stamps** also hold size, modification and change time. Windows
updates the last write time fully only when all writing handles are closed
[[D]][File times]. The stamps are read after the last handle closed SQLite on
every member, so that holds. The change time comes from
`FILE_BASIC_INFO.ChangeTime`. A wrong stamp in the safe direction costs one
marker read at the next open; a stamp that misses a later write would be
wrong. In the probe, a same-size write by another program moved both times
in 100 of 100 rounds on both systems when it came 50 ms after the stamp. The
system clock ticks every 15.6 ms there. Without the pause, 75 of 100 such
writes left both times unchanged on Server 2022, and none did on Server
2025. That is the limit `FileStamp` documents, "a same-size write within one
tick goes unseen", with a coarser tick than Linux has.

**Checkpoint stamps** (`LiveStamp`, #631) hold size and modification time, read
right after the database file was flushed, while the writer still has it open.
Microsoft only promises the last write time after all writing handles are
closed, so a time that moved at the close, or at the death of the process, would
make a later open refuse a healthy set. In the probe it did not move in either
case (question 9), so the stamp is read once, after the flush.

### 5.3 Atomic replace and the missing directory sync

On POSIX every state change is: write `new`, `fsync`, `rename`, `fsync` the
directory. What Windows documents:

- NTFS replays its log after a crash, so its metadata is consistent
  [[D]][NTFS overview]. A rename is there or not there, never half done.
- "File system metadata is always cached. Therefore, to store any metadata
  changes to disk, the file must either be flushed or be opened with
  `FILE_FLAG_WRITE_THROUGH`" [[D]][File caching].
- Nothing found says that `FlushFileBuffers` on a directory handle works, or
  that unflushed renames become durable in order.

So #304's reason ("NTFS metadata journaling") supports atomicity, not
durability. An acknowledged step whose rename is lost in a power cut would
be reported as done and then be undone.

**Rule.** `os_windows.rename` does steps 2 and 3 in one call, on the handle
it renames through, so every rename of the engine follows it and callers stay
the same on every platform:

1. write and `FlushFileBuffers` on `new`, close it;
2. rename (POSIX semantics where the target can be open);
3. `FlushFileBuffers` on the renamed file, close.

Step 3 follows the documented rule that metadata is stored by flushing *the
file*. That this covers the file's new directory entry is [V]: a power cut
cannot be tested on hosted CI, so the proof belongs to #305's NTFS
power-loss work. `syncDir` additionally calls `FlushFileBuffers` on a
directory handle, which the CI probe showed to succeed. For WAL and
database files SQLite's `winSync` does the flush; it never syncs a directory
on Windows, and plain WAL on Windows already relies on that.

A new directory (`<main>-prep`, `<main>-repl`) has the same question: does
flushing a file inside it also store the directory's own entry? Also [V],
also #305.

**Deletes** have no file left to flush. What happens if a power cut brings a
deleted file back:

| Delete | If the file comes back |
| --- | --- |
| `.zprep` of a failed prepare (`takeBackSidecar`) | an id that already read as `unknown` is a prepare again. **Must not happen** |
| `.zprep` of a resolved prepare, without replication (`dropSidecar`) | `sweepResolved` releases it at the next writer open, from the recorded outcome. After `forgetOutcome` deleted that record it would be an open prepare again. **Must not happen** |
| old segments, retired prepare files, ended archives | deleted again later; harmless |
| `<main>-repl` in disable | the next enable removes what an earlier transition left; harmless |

**Proposal for the first two:** rename the file back to its temporary name
`.zprep.tmp`, flush it as in step 3, then delete it. Every scan already
treats `.zprep.tmp` as the leftover of an unfinished prepare and never as a
prepare, and the scan that rebuilds the holds deletes it (`scanSidecars`). So
a file that comes back is harmless, and no new on-disk state appears. With
replication `dropSidecar` renames to `.zprep-retired`, which the same flush
covers.

## 6. Other differences

### 6.1 `win32` shm layout

Read and written through SQLite only, except the head. Lock bytes are
120–127, and the "in use" lock (DMS) is byte 128 [S, line 52814].

### 6.2 Reading the `-shm` head

`readShmHead` ([cwal.zig:3098](../src/cwal/cwal.zig)) reads bytes 0–135 before
recovery and decides from them whether a checkpoint copied frames. #304 says:
read 0..120 and 128..136, never 120..127. Two problems:

- byte 128 is the DMS lock byte. While a first opener holds it exclusively,
  a read that covers it fails;
- "A mapped view of a file is not guaranteed to be coherent with a file that
  is being accessed by the `ReadFile` or `WriteFile` function"
  [[D]][CreateFileMappingW]. The other processes write the head through
  views, and recovery would trust possibly old bytes.

**Proposal:** map the first page read-only, copy the bytes, unmap. Views of
one file are coherent [[D]][CreateFileMappingW], and byte locks do not apply to
them. The cost: while the view exists, a first opener's truncate fails. All
engine openers are serialised by the gate, so only an outside SQLite could
meet it, for microseconds.

### 6.3 Paths

- `protect.zig` and `cwal.zig` look up the VFS named `unix`; on Windows it is
  `win32`.
- `parentOf` and `syncParent` split at `/`; Windows needs `\` as well.
- The documented limit is 260 characters [[D]][MAX_PATH]. The longest names
  Zova adds are inside `<main>-standby/members/` and `<main>-prep/`. A path
  that is too long must fail when the set is created or the feature is
  enabled, not halfway. Decision 10.

As built (`filesystem.requireCwal`): the longest name is
`<main>-standby/members/<slot>-<incarnation>.zova-cwal-mgate`, 56 characters,
so the full path of a CWAL set's main file can have at most 203 characters,
and that of a store 248 (it adds only `-cwal-mgate`). The same limit holds for
every CWAL set, replicated or not, so enabling replication later cannot fail
on it. A longer path is `CantOpen` with a detail that names the limit, at
create, migration to CWAL, a switch to CWAL, bind, split, open, and creating
or opening a standby. Plain WAL sets are not checked.

### 6.4 `src/database/filesystem.zig`

On Windows every path is reported as local and writable. CWAL needs:

- network paths refused (`GetDriveTypeW`, UNC paths), as on POSIX;
- read-only volumes and directories detected;
- the file system name (`GetVolumeInformationW`). Proposal: refuse CWAL with
  `UnsupportedFilesystem` on anything but NTFS, because file ids on FAT,
  exFAT and ReFS cannot carry alias safety (5.1). Plain WAL stays available
  there. Decision 9.

As built, each question goes to a handle of the directory, so a junction, a
mapped drive or a `subst` drive counts as what it leads to:

- network: the final path of the handle starts with `\\?\UNC\`. Not
  `GetDriveTypeW`, which only sees the drive letter it is given;
- read-only volume: `FILE_READ_ONLY_VOLUME`;
- a directory or file this process may not write: an open that asks for the
  right to add a file (or write data) is denied. The read-only attribute of a
  directory means nothing on Windows;
- the file system name: `GetVolumeInformationByHandleW`. `requireCwal`
  refuses at the same places as the path limit.

The network, read-only volume and read-only directory rules hold for plain WAL
too, as on Linux and macOS.

## 7. The split into PRs

Each PR lands on its own, with Linux, macOS and ARM64 green and no weakened
test.

| PR | Content | Behaviour change |
| --- | --- | --- |
| 1 | `src/cwal/os_posix.zig`; every OS call of the listed modules goes through it; error enum instead of `errno`; held-lock table and the no-upgrade assert | none on Linux and macOS |
| 2 | Test children as spawned processes instead of `fork`, on Linux and macOS (section 8) | tests only |
| 3 | `os_windows.zig`, and a probe program on Windows CI: the five lock properties, POSIX rename and delete, file index reuse, tunneling, directory flush, view coherence, lock release after `TerminateProcess` | none; Windows still refuses CWAL |
| 4 | The platform-neutral engine changes: WAL reopen (3.2), promotion order (3.3), archive close (3.4), probe retry and the rebuilt-index retry (4.4), delete of a prepare file under its temporary name (5.3) | same results on Linux, tested there first |
| 5 | Commit protocol on Windows: VFS, identity, snapshot page, sidecars; `test-cwal` on Windows CI | test builds only |
| 6 | Replication on Windows: node state, source, standby, promotion, export; `test-replication` | test builds only |
| 7 | `filesystem.zig`, and #304's Windows cases (junction, hard link, sharing violation, kill) | Windows detection |
| 8 | Allowlist and `qualified`; generated C; packages; binding jobs with `ZOVA_REQUIRE_CWAL=1`; docs | Windows gets CWAL |

PR 3 comes before any engine work on Windows because its probes can still
change sections 3–5. PRs 1 and 2 do not depend on each other. Parts of 7 and
8 are in the areas another lane owns (CI workflow, scripts, CLI, docs).

## 8. Moving the tests off `fork`

At `e4198b2a`, 222 tests start a process with `fork`, directly or through a
helper (counted by script over the test sources):

| Suite | Tests that fork | Issue |
| --- | --- | --- |
| `mw_process_tests` | 65 | #304 |
| other `src/cwal/*_tests` | 35 | #304 |
| replicated prepare, history, source, producer, standby, export | 15 | #304 |
| `database_commit_protocol`, `database_filesystem` | 2 | #304 |
| `database_cwal_membership`, `online_index_crash`, `replication_crash` | 105 | #305 (crash suites) |

So #304 moves **117** tests.

- The child is the test program itself, started again (`src/test_child.zig`),
  not a helper executable: a test runner of our own
  (`src/test_child_runner.zig`) sees the child's arguments and runs the named
  body before it looks at any test. So a body stays next to its test and is
  built with the same options, and nothing keeps a second list of roles.
- A child shares no memory with its parent. Its arguments travel as JSON;
  fault points and mutations travel as environment variables
  (`src/cwal/child.zig` passes on those the parent has set).
- Parent and child synchronise over the child's stdin and stdout. The
  power-loss outcome counters, `MAP_SHARED | MAP_ANONYMOUS` before, are a
  small file.
- A kill is `TerminateProcess` and then a wait for the process handle.
- It replaces `fork` on every platform. Then Linux runs what Windows runs,
  and a difference points at the engine, not the harness.
- Test names and assertions stay the same.
- One of the 117 keeps `fork`: the test in `database_filesystem_tests.zig`
  mounts a tmpfs in a namespace of its own (`unshare`), which only Linux has.
- The crash suites (#305) keep `fork`, and so do three helpers that only they
  call: `checkExportKill`, `checkOpenSetRecovery` and `checkOpenSetPowerLoss`.
- Eight tests of `test-replicated-prepare` (kills, power loss and mutations
  of an enable and a re-mint) use the crash suite's forked jobs. They are not
  among the 117 or the 105. They are skipped on Windows and belong to #305.
- `replicated_prepare_process_tests.zig` keeps its Unix sockets: Windows has
  them too, through `ws2_32`.

## 9. Effort

This estimate is for the coding agent doing the work, not a person.

| Basis | Value |
| --- | --- |
| Lines with a direct OS call in the 13 modules | about 520, of which `cwal.zig` 295 |
| Size of the test files with tests to move | about 17,600 lines, 117 tests |
| Windows CI job today, without CWAL tests | 24 minutes |
| Linux and macOS Zig jobs, with them | 43 and 76 minutes |

- **Writing:** roughly 10,000 changed lines, most of them in PRs 1 and 2.
  With reading, reasoning and local debugging that is 2 to 4 hours of agent
  time.
- **CI rounds dominate.** Windows behaviour can only be seen on CI; a local
  cross-compile finds compile errors only. A round that includes the CWAL
  tests will take about 45 to 75 minutes. I expect 20 to 40 rounds over PRs 3
  to 8. **That count is a guess**: nothing comparable has been done in this
  repository. It gives 15 to 50 hours.
- **Total: about 1 to 2.5 days** of continuous work, plus the maintainer's
  review of eight PRs. A smaller Windows-only job for PRs 3 to 6 would shorten
  each round.

The largest risk is not size but section 10: a probe that fails there changes
the design.

## 10. Verified on Windows CI

`tests/windows_cwal_probe.c` asks these questions on Windows Server 2022
(10.0.20348) and 2025 (10.0.26100), both on NTFS. The answers below are from
its first two runs, on 2026-12-22, that of question 9 from run 51959559316 on
2026-12-26. They are the same on both systems unless noted.

| # | Question | Answer |
| --- | --- | --- |
| 1 | `FileRenameInfoEx` and `FileDispositionInfoEx` work through `SetFileInformationByHandle` | Yes |
| 2 | POSIX rename replaces a target open with `FILE_SHARE_DELETE` | Yes, also when another process has it open. The old handle keeps the old file. A target open without that share mode is refused with a sharing violation (32) |
| 3 | A recreated file never has the index of the file it replaced, and no index repeats together with its creation time | Yes. The index alone does repeat, after 65,535 reuses; that limit is accepted (5.2) |
| 4 | The five lock properties | Yes, and the shared death probe of 4.3 works. `lock_tests.zig` itself runs with `os_windows.zig` |
| 5 | How long, and in which order, locks survive `TerminateProcess` | At most 1.2 ms in 800 kills, median of the last one 0.23 to 0.36 ms. They often went at different times, but never `R[m]` before the writer slot or the `-shm` lock before `-alive`. Nothing documents that order, so both retries of 4.4 stay: 1 s for the death check, the busy timeout for the open |
| 6 | `FlushFileBuffers` on a directory handle succeeds | Yes, on a handle opened for writing; access denied (5) on a read-only one |
| 7 | SQLite's first-opener truncate fails while a dying process has a view, and a retry succeeds | Yes: refused (1224) in all 800 kills right after the `-shm` lock went, and it succeeded once the process had ended |
| 8 | The change time moves when another program writes a member | Yes, but not within one clock tick (5.2) |
| 9 | Size and last write time, read right after `FlushFileBuffers`, stay the same when the writer closes the file or is terminated | Yes (5.2) |

Also seen: renaming a directory with an open file inside is refused (access
denied, 5), as 3.3 assumes. A 50 µs wait on a high-resolution timer takes
about 550 µs, which bounds how finely a retry loop can poll.

Hosted CI cannot test power loss. Durability of renames and deletes (5.3)
stays open until #305.

## 11. What changes the scope of alpha.1

- NTFS repeats a file index after 65,535 reuses. The identity keeps its
  fields and the limit is documented (5.2), so no stored format changes.
- The port is larger than the mapping in #304 suggests: three rename cases
  need engine changes, two recovery checks need a retry, and 117 tests move
  off `fork`.
- CWAL would require Windows 10 1607 (decision 3).
- One visible difference from Linux remains: files of a store that left a
  standby stay on disk while a reader has them open (3.6).
- #305 has to cover rename and delete durability on NTFS explicitly.

## 12. Decisions for the maintainer

| # | Decision | Recommendation |
| --- | --- | --- |
| 1 | How protection renames an open WAL (3.2) | Option A: reopen inside the CWAL VFS, on every platform |
| 2 | Release the standby lock just before promotion's directory rename (3.3) | Yes |
| 3 | Require Windows 10 1607 for POSIX rename and delete (3.1) | Yes, with the archive fallback if the probe fails |
| 4 | Death probe: shared try-lock instead of an exclusive one (4.3) | Shared |
| 5 | Reopen when an opener that is not alone saw its own open rebuild a wal-index; bounded wait before "live writer" is reported (4.4) | Yes, on every platform |
| 6 | Read the `-shm` head through a mapped view instead of `ReadFile` (6.2). This replaces a line of #304's mapping | Yes |
| 7 | Durability of renames and deletes (5.3): flush the renamed file, delete a prepare file under its temporary name, and leave the power-loss proof to #305 | Yes. The alpha's "not qualified" statement must name it |
| 8 | Wake the replication producer by polling, or by a named event across processes (2) | Polling for the alpha: the code path exists |
| 9 | Refuse CWAL on file systems other than NTFS (6.4) | Refuse |
| 10 | Paths over 260 characters (6.3) | Document the limit and refuse early; no `\\?\` paths in the alpha |
| 11 | Spawned test children on every platform, not only Windows (8) | Every platform |

## 13. Found on the way

Suspected from reading, then reproduced on Linux by the test "mw D1" and
fixed before the port:

- **Component:** CWAL engine, `claimWriterSlot` and `deathCheck`, all
  platforms.
- **Bug:** a death check can report `ProtocolViolation` for a writer that is
  dead.
- **Cause:** `claimWriterSlot` locks a slot byte first and only then looks
  whether the slot's page entry is still active. While it holds the byte of a
  dead writer's slot, a concurrent `deathCheck` sees the byte as held and
  takes the dead writer for a live one.
- **Impact:** a spurious error for one operation when a writer opens just as
  another handle finds a dead commit.
- **Fix:** the bounded retry of 4.4 point 1. A retry that kept the page lock
  could not succeed: the open holds the slot byte *while it waits for the
  page lock*, which the checker holds. So `deathCheck` releases the page
  lock between two tries and reads the entries again.

[LockFileEx]: https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-lockfileex
[UnlockFileEx]: https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-unlockfileex
[Locking byte ranges]: https://learn.microsoft.com/en-us/windows/win32/fileio/locking-and-unlocking-byte-ranges-in-files
[CreateFileMappingW]: https://learn.microsoft.com/en-us/windows/win32/api/memoryapi/nf-memoryapi-createfilemappingw
[FlushViewOfFile]: https://learn.microsoft.com/en-us/windows/win32/api/memoryapi/nf-memoryapi-flushviewoffile
[SetEndOfFile]: https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-setendoffile
[WaitOnAddress]: https://learn.microsoft.com/en-us/windows/win32/api/synchapi/nf-synchapi-waitonaddress
[CreateWaitableTimerExW]: https://learn.microsoft.com/en-us/windows/win32/api/synchapi/nf-synchapi-createwaitabletimerexw
[TerminateProcess]: https://learn.microsoft.com/en-us/windows/win32/api/processthreadsapi/nf-processthreadsapi-terminateprocess
[CreateFileW]: https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-createfilew
[DeleteFileW]: https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-deletefilew
[FILE_RENAME_INFO]: https://learn.microsoft.com/en-us/windows/win32/api/winbase/ns-winbase-file_rename_info
[FILE_RENAME_INFORMATION]: https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/ntifs/ns-ntifs-_file_rename_information
[MS-FSA rename]: https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-fsa/87f86c9b-6c2a-4803-84b7-131a74a434fa
[FILE_DISPOSITION_INFORMATION_EX]: https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/ntddk/ns-ntddk-_file_disposition_information_ex
[BY_HANDLE_FILE_INFORMATION]: https://learn.microsoft.com/en-us/windows/win32/api/fileapi/ns-fileapi-by_handle_file_information
[File times]: https://learn.microsoft.com/en-us/windows/win32/sysinfo/file-times
[Tunneling]: https://devblogs.microsoft.com/oldnewthing/20050715-14/?p=34923
[MS-FSA tunnel cache]: https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-fsa/69f1cc34-20d8-4889-8108-e871065cf9f9
[MAX_PATH]: https://learn.microsoft.com/en-us/windows/win32/fileio/naming-a-file
[FlushFileBuffers]: https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-flushfilebuffers
[File caching]: https://learn.microsoft.com/en-us/windows/win32/fileio/file-caching
[NTFS overview]: https://learn.microsoft.com/en-us/windows-server/storage/file-server/ntfs-overview
[GetFinalPathNameByHandleW]: https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-getfinalpathnamebyhandlew
