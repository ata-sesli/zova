# #555: no durable WAL cut when a prepared transaction is put aside

The design as approved on 2026-12-28, with what building it changed (see
"Built" below). Read on main ebcd5d8c (2.0.0-alpha.3). Statements marked "by
reading" come from the code, not from a run.

## Built

As designed, with three additions:

- **Two checks took the frames for commits.** They now look for a commit in the
  WAL (`holdsCommits`): the check of a store that was changed outside Zova, and
  the one of a store that comes back after an interrupted unbind. The second one
  empties the WAL before it gives the store the plain layout, which renames only
  an empty WAL.
- **A header that SQLite rebuilt over the frames** has mxFrame 0 and the salts
  of the saved one, but other fields. A reader that then took the saved header
  as its cut failed a debug assertion of SQLite (`readLock>0`). The same could
  happen before, after a kill between the two header copies of a prepare that
  restarted the WAL. `takeCut` now takes the live header there too.
- **An old torn commit under a dead prepare** (T1 in the table below) can come
  back whole, with or without the cut: the recovery meets it after the prepare
  wrote its first frames again, and refuses it as a commit from outside. After
  every handle died, the next open takes it. It is never there in part.

## Summary

- A prepared transaction writes its pages into each store's WAL, copies them
  into its own file (the sidecar), and then puts the WALs back to their state
  from before. That last step cuts each WAL durably. After a checkpoint the cut
  removes the whole WAL file's contents and costs about 490 µs.
- **Proposal: a prepare does not cut the WAL,** unless it wrote more than 16 MiB
  into it. It only publishes the old end again, as it does today just before
  the cut. The next write overwrites the leftover frames.
- That is safe because no recovery can accept those frames: a prepare's commit
  frame reaches the disk with a deliberately wrong salt (#401). Kills between
  the sidecar and the rollback already leave exactly such a WAL, and recovery
  already handles it.
- Every other rollback keeps its durable cut. A commit that failed or died has a
  valid commit frame, so the cut is what removes it. A prepare that died is cut
  too, because its commit frame may be missing (see below).
- No file format, ABI, version or error code changes.

## What happens today

`preparePhaseTwo` in `src/cwal/cwal.zig`, for each store the transaction wrote:

1. `COMMIT` wrote the frames. `writeThrough` flipped a byte of salt-1 in the
   commit frame. SQLite synced the WAL.
2. The frames are read back and written to the sidecar, which is synced and
   renamed, and its directory is synced.
3. `rollBackMember` waits for readers past the old end, publishes the old
   wal-index header, looks at the readers again, and calls `truncateDurably`:
   a truncation plus a full file sync.
4. One update of the shared page installs the hold and closes the windows.

If a checkpoint had copied the whole WAL before, the first write of the
transaction restarted the WAL. The old end is then "no frame", and step 3 cuts
the file to its 32-byte header.

| Medians from #547, /dev/shm, µs | normal prepare | prepare after a checkpoint |
|---|---|---|
| `prepare` in total | 231 to 427 | 737 to 907 |
| the cut (`truncateDurably`) | 11 to 18 | 496 to 503 |

On a real filesystem the cut also costs one full sync per written store in
**every** prepare, not only after a checkpoint. Nobody has measured that part.

## Why the cut exists, and why a prepare does not need it

The cut has two purposes.

**1. It removes commits that must not come back.** A dead or failed commit
leaves frames that end in a valid commit frame. If the shared memory file is
lost, SQLite's WAL recovery would accept them. So they have to go, durably.

For a prepare this cannot happen. SQLite's recovery and our own readers of WAL
files (`walTail`, `walLastCommit`) stop at the first frame whose salts differ
from the WAL header's. All frames of the prepare before its commit frame have
a database size of 0, so none of them ends a commit, and the commit frame has
the wrong salt.

**2. A WAL cut to its header proves who cut it.** SQLite empties a WAL to 0
bytes or deletes it. So a file of 32 bytes tells a recovery that runs again
after a death that the set made the cut. A shorter one was emptied from
outside and is refused.

Without the cut there is nothing to prove. A repeated rollback finds the
restarted WAL's header, whose salts differ from the saved header's, and the
published "no frame" header, and takes the same branch as today
(`got == file_hdr.len`, `empty`). A WAL emptied from outside still has no
header and is still refused. The rule gets simpler for prepares: the set never
shortens the file, so a short file always means someone else.

### The leftover frames and the next write

After the rollback the next writer starts at the same frame number with the
same salts and overwrites the leftovers. If its commit is shorter, some old
frames follow it. They cannot be taken for a continuation:

- Each frame's checksum continues from the frame before. The new commit frame
  differs from the old frame at its place (its database size is not 0, or it
  has the right salt), so the next old frame no longer fits.
- Even where the new frames are identical up to some point, as when the
  resolution writes the prepare's own pages, the old run ends at the frame
  with the wrong salt.
- After a power loss, a mix of new and old blocks validates only where the
  bytes are the same as the new ones.

**This needs the prepare's own commit frame.** A prepare that died before it
wrote that frame is the exception, found by the verification session:

1. A commit T1 is cut off by a power loss. The header of its first frame is
   lost, its later frames and its commit frame survive. After the restart T1 is
   absent.
2. The same change is retried as a prepare, from another handle. It writes
   byte-identical first frames, and dies before its commit frame.
3. If the recovery leaves those frames and `-shm` is then lost, SQLite joins
   them to T1's old frames. T1 appears after everyone saw it as absent.

T1 was never acknowledged, so no acknowledged commit is lost, and the case is
very rare. It was reproduced on the engine with a constructed WAL. With a cut in
`recoverFence` it does not happen, so that cut stays. It costs nothing in normal
operation.

SQLite relies on the same rule. A transaction that spilled pages into the WAL
and then rolled back leaves its frames there, with the current salts, and the
next writer overwrites them (`sqlite3WalUndo`). Zova does not cut in that case
either. So a WAL file that is longer than its published end is already normal.

## The change

`rollBackMember` gets one more argument: whether the frames may stay. If so, it
skips `cutRolledBack`, unless the leftover frames exceed the size at
which an automatic checkpoint empties a WAL (`auto_truncate_factor` times the
autocheckpoint size: 4000 frames, 16 MiB at the defaults). Both states are
valid for a later recovery, so it need not know which one was chosen. Only
`preparePhaseTwo` passes it, after the prepare has written its commit frames.
`recoverFence` always cuts, also for a prepare that died or failed in phase two.

All else stays: the order of the steps, the wait for readers, the check that
nothing was checkpointed, the lowered `nBackfillAttempted`, and the refusals.
`discardUnpublished`, `failedCommit`, and the recovery of a closed set do not
change.

**Two checks must stop judging by the file's size.** They take a WAL above 32
bytes for one that holds commits, and would refuse a store after a crash that
left only frames of a prepare:

- binding a store again after an interrupted unbind that was given up, in a set
  with replication (`claimedOrphan`, `repairOrphan`);
- relocating a store that was changed outside Zova (`relocate.zig:236`).

Both will look for a valid commit instead (`walLastCommit` already does this,
with SQLite's own rules). With a real commit in the WAL they refuse as today.

As built, the check that no WAL stays at a store's old path, or beside another
store's file (#827), looks for a commit in the same way. A file there that is
no WAL at all, or one with a damaged or shortened frame where a commit could
have been, still counts as one with commits. One case cannot be told apart: a WAL
whose first frame is damaged in its salt looks like such leftovers and is
accepted, reported as unproven. A plain open drops its commits as well.

### Alternatives

| Alternative | Why not |
|---|---|
| Skip the cut only after a restarted WAL | Two rules instead of one, and the sync in every normal prepare stays. It is the fallback if you want the smallest step. |
| Cut without the sync | The 490 µs on /dev/shm are the truncation itself. |
| Cut later, at the next checkpoint or close | Nothing needs the cut, and a later one needs its own crash rules. |
| Skip the cut for dead or failed commits too | Their commit frames are valid. It would need another durable mark that they do not count. They are rare, so there is nothing to gain. |

## What a caller notices

- **Speed.** Example: an application prepares transactions in a loop. About
  one in a hundred follows a checkpoint and takes about 0.5 ms longer than the
  others. That extra time should go.
- **Size of the `-wal` file.** After such a prepare the file keeps its size
  instead of shrinking. The leftovers add at most 16 MiB at the defaults,
  because a larger prepare is still cut. Without that limit one large prepare
  could leave a large file for a long time: automatic checkpoints count the
  published frames, not the bytes of the file. A TRUNCATE checkpoint and the last close still empty or remove it.
- **Contents of the `-wal` file.** The pages of a transaction that was aborted
  stay readable in the raw file until later writes overwrite them. Today they
  are cut off at the prepare. No query can see them. The pages of an ordinary
  transaction that spilled and rolled back stay in the same way today.
- **Fewer failures.** A failed truncation or sync at this step makes the
  prepare fail today. That failure can no longer happen.
- **A reader outside Zova, in a rare case.** The documentation allows another
  SQLite connection, such as the `sqlite3` shell, to read a store while the set
  is open. If it starts to read in the short time in which the prepare's frames
  are published, it sees rows that are not decided yet, today as well. Normally
  the rollback then waits for it. But if all four read marks of the WAL were
  taken, or the connection cannot write the `-shm` file, the rollback cannot
  recognise it. Today its reads then fail, because the frames are gone. Without
  the cut it goes on reading the undecided rows, and once the next write
  overwrites the frames, it can read **mixed rows without an error**. I found no
  reliable way to recognise such a reader.
- **Zova itself reads this way in two places.** An open database is safe: it
  reads at a cut that the window protects. But salvage opens each file plainly,
  also beside another process that has the set open. And a bind that checks
  whether another database already lists the store opens that database's main
  file plainly (`listsStoreIn`). It reads only the list of stores, for a moment,
  and a prepare does not change that list. Both have the same rare case.
- Nothing else: same results, same errors, same `Busy` cases.

## What is stored

No change of any file format. The WAL can hold frames that no reader accepts
where it was cut before. Alpha.3 and the new version can open each other's
files: alpha.3 already handles a WAL in this state, because a kill between its
sidecar and its rollback leaves the same one.

## Crash cases

"Held" means that the transaction is prepared and waits for its resolution.
"Gone" means that it never prepared.

| Death or power loss | State left | Result |
|---|---|---|
| before the sidecar is durable | frames in the WAL, header published or not | gone, with a cut by the recovery, as today |
| after the sidecar, before the rollback | all frames in the WAL | held; the same as today |
| between the two copies of the header | copies differ | the recovery writes the header again, as today |
| after the header, before the windows close | old end published, frames behind it | the recovery repeats the rollback and cuts, then held |
| after the windows closed | the same | held, the normal state |
| during that recovery, any number of times | the same | repeatable: the header is written only if it differs |
| after a power loss that tore a commit T1, then a prepare with the same first frames that dies before its commit frame | T1's old frames behind the prepare's | T1 is absent, or refused and then there whole, as with a cut |
| after the hold, all handles gone, `-shm` lost | frames in the WAL | SQLite counts no frame of the prepare; the hold comes back from the sidecar |
| during the resolution's commit | a mix of the resolution's and the prepare's frames | valid only if every byte is the resolution's; else torn, and rolled back with a cut as today |
| during a later ordinary commit, before its commit frame | new frames, then old ones | no commit there; as an interrupted commit today |
| a plain SQLite connection writes over the frames while the set is closed | its commit in the WAL | found by the hold's check of the base pages, as today |

Power loss after a restart of the WAL: SQLite syncs the new WAL header before
the first frame. The database file was synced by the checkpoint before. So the
store is in its state from before the prepare with the new header, and with the
old one too, whatever part of the frames reached the disk.

Other code that looks at the size of a WAL file has to be tested with the
longer file. By reading, it stays correct, apart from the two checks above:

- `keepsWalFrames`, `hasFrames` and `requireNoFrames` treat a file above 32
  bytes as "may hold a commit". Every other caller empties the WAL first (TRUNCATE
  checkpoint) or treats it as the slower, careful case. SQLite's TRUNCATE
  checkpoint has no shortcut for a WAL without a valid frame.
- `tornFramesCopied` and `undoAttempted` bound their frames by the published
  numbers, not by the file's end.

**Zova's readers and checkpointers:** nothing changes. They use only frames up
to their snapshot's end, and a checkpoint copies only published ones. For
readers outside Zova see above.
**Replication:** the source copies published frames only, and a standby
receives the open transactions from the sidecars.

## Tests

Test first: each of these runs before the change, and those about the missing
cut must fail then.

1. **The point of the change.** Checkpoint, prepare, and then: the WAL file
   keeps its size, no truncation and no WAL sync happens in the rollback
   (counted through the fault hooks), and commit and abort give the right rows.
2. **Kill sweep.** The five existing kill points of a prepare plus
   `fence-publish`, `fence-header` and `fence-published`, each with: WAL
   restarted or not; another handle open or not; the next step being a commit,
   an abort, or a plain write to another store. The restarted WAL is new here:
   by reading, the existing cases never checkpoint before.
3. **Death in the recovery.** The recovering handle dies at each of its points,
   and once more in the second recovery. A dead prepare's recovery cuts the WAL.
   The case of T1 above: a WAL with the first frame's header zeroed, then the
   same change as a prepare from another handle, killed before each of its WAL
   writes, then `-shm` lost: T1 stays absent.
4. **Power loss at every write and sync** (`CWAL_POWERLOSS`) of: prepare,
   resolution, and one shorter ordinary commit after an abort, with a restarted
   WAL. After each: right rows, `integrity_check`, right outcome.
5. **Leftover frames.** After an abort, commits of one frame up to more frames
   than the prepare had; after each, lose `-shm` and compare the rows.
   The same with a second, shorter prepare in place of the commits, with a
   prepare that spilled pages before its commit, and with a crash and an open
   right after the leftovers.
6. **Paths that look at the WAL's size.** After an abort that left frames:
   close and open, unbind, relocate, compact, backup, enable and disable
   replication, dropping lost stores, salvage, bind of the store by another
   database. The two checks named above each with leftovers only (accepted) and
   with a real commit (refused).
7. **From outside.** The WAL emptied or shortened beside a dead prepare is
   still refused, and nothing is changed. A plain connection commits over the
   leftovers while the set is closed: its rows are right, and the open reacts
   as today.
8. **Readers.** Zova readers of every kind start at each step of the prepare,
   with all four read marks taken, and read on after the next write has
   overwritten the frames: never a row of the prepare. A plain connection that
   can raise its mark makes the rollback wait, as today. A bind's check of
   another database that prepares at that moment gives the right answer.
9. **A large prepare,** just below and just above the limit: file size after
   it, and after the next checkpoints.

### Mutations

One for each rule the change relies on; each must be caught by a named test.

| Mutation | Breaks |
|---|---|
| `prep-valid-commit-frame` (exists) | the wrong salt; needs a new catch in test 4, where today's cut hides it after the rollback |
| `prep-cut-kept` | the prepare cuts as before (test 1) |
| `prep-large-uncut` | the size limit is ignored (test 9) |
| `leftovers-as-commits` | the two checks judge by the size again (test 6) |
| `dead-commit-uncut` | an ordinary dead commit is not cut either (existing recovery sweeps) |
| `fence-prep-uncut` | the recovery of a dead prepare leaves its frames (test 3) |
| `emptied-wal-trusted` (exists) | an emptied WAL beside a dead prepare is accepted (test 7) |
| `no-attempted-rollback` (exists) | the number of frames a checkpoint tried is not lowered; its existing test, repeated with leftover frames |

After that, a full run of the crash suites that contain prepares, the SQLite
invariants build, and the model of the verification session with "a prepare
leaves its frames" as a new step.

## Measuring the gain

- `bench-change-capture`, `mw 5`, ReleaseFast: baseline and candidate as two
  binaries from the same tree, alternating pass by pass, with the PC quiet and
  without eatmydata.
- Rows: `prepared` and `prepared4`, tracked and untracked: p50, p99, p99
  without checkpoint operations, checkpoint operations per 2000. Compared with
  the rows of #547 (untracked 539 / 839, tracked 757 / 1310 µs).
- Twice: on /dev/shm and on btrfs with real syncs.
- **Expected on /dev/shm, not measured:** p99 of tracked `prepared4` from about
  1310 to 1000 to 1050 µs, and p50 lower by at most the 11 to 18 µs per store.
  I make no prediction for btrfs.
- **To keep it:** p99 of `prepared4` tracked at least 150 µs lower on /dev/shm,
  no other row of the C3 baselines worse beyond its spread, and the G10 limits
  unchanged.
- Also reported: time of the first commit after such a prepare, since it now
  overwrites blocks instead of getting new ones.

## Decisions for the user

1. **May a prepared transaction leave its frames in the WAL instead of cutting
   them off?** This changes a rule of crash recovery, but no file format.
   Recommendation: yes.
2. **For every prepare up to 16 MiB, or only for one that follows a
   checkpoint?** Recommendation: every prepare up to that size. On a real disk
   this also saves one full sync per store in each ordinary prepare.
3. **Is it all right that the pages of an aborted prepared transaction stay in
   the raw `-wal` file until they are overwritten?** Ordinary transactions that
   roll back after a spill already do this. Recommendation: yes, with one
   sentence in the documentation.
4. **Do you accept the rare case of the outside reader?** Another SQLite program
   that starts reading during a prepare, while all read marks are taken or
   without write access to the `-shm` file, could read mixed rows without an
   error; today it gets an error. Open Zova databases are not affected, but salvaging a
   set while another process uses it is, and in theory a bind's look into another
   database. If you do not accept it, #555 should not be built in this form. Recommendation: accept
   it and document it, because a program that reads a set from outside already
   sees undecided rows at that moment. This is a real weakening, so it is your
   decision.
