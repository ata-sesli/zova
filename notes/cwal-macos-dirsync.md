# CWAL on macOS: directory sync after file creation (#302)

Status: steps 1 and 2 of #302. No real power cut was tested; the power-loss
model in `src/cwal/cwal.zig` (`overlay`) is the evidence, run on Linux x86.

## 1. The question

When SQLite creates a journal or WAL file it marks it for a directory sync
(`isNewJrnl`, sqlite3.c 3.53.4 line 46766). At the file's first `xSync`,
`unixSync` syncs the file itself first, with `F_FULLFSYNC` when the sync is
`SQLITE_SYNC_FULL`, and only then the directory, with `full_fsync(dirfd, 0,
0)`: a plain `fsync`, whatever `PRAGMA fullfsync` says (lines 44110–44152).
On macOS a plain `fsync` hands data to the drive but does not ask the drive
to flush its volatile cache. Can a power cut then lose a new file's
directory entry, and with it an acknowledged commit, or open a torn set?

## 2. What is known and what is assumed

Known (source):

- CWAL handles on Darwin set `fullfsync=1` and `checkpoint_fullfsync=1`
  (`cwal.zig`, the handle setup; `cwal_set.syncFully` for enable), so every
  file sync SQLite makes on a CWAL set is `F_FULLFSYNC`. Only SQLite's
  directory syncs are plain.
- SQLite never syncs the directory when it deletes a WAL (sqlite3.c line
  70081, `sqlite3OsDelete(..., 0)`).
- Zova's own directory syncs (`protect.syncParent`, `repl_state.syncDir`,
  `repl_source.syncDir`, `replication_sidecar` and its users) issue
  `F_FULLFSYNC` on the directory descriptor and fall back to a plain
  `fsync` when `fcntl` fails, silently.

Documented (`fcntl(2)`, macOS): `F_FULLFSYNC` does what `fsync` does, then
asks the drive to flush all buffered data to permanent storage. The flush is
of the drive's cache, not of one file.

Assumed, not verified (no APFS source read, no power cut run):

- **A1.** A plain `fsync` of a directory makes the directory's entry changes
  reach the drive, possibly only its volatile cache.
- **A2.** A later `F_FULLFSYNC` of any file on the same volume flushes that
  cache, so the entries A1 handed to the drive become durable.

Not known: whether APFS accepts `F_FULLFSYNC` on a directory descriptor.
Zova's own directory syncs depend on it (or on the fallback plus a later
file `F_FULLFSYNC`). #302's step 3 asks for this check before any fix; it
matters for the existing code too (section 5).

## 3. The argument

Under A1 and A2 a directory entry that SQLite's plain directory sync covers
is durable at the next `F_FULLFSYNC` of any file. For a new WAL:

1. Its first sync is the header sync: at the first frame write of a fresh
   WAL, `sqlite3WalFrames` writes the header and syncs it (`syncHeader` is 1
   unless the device is `SQLITE_IOCAP_SEQUENTIAL`, lines 69238–69255 and
   71639) with `CKPT_SYNC_FLAGS`, which is `F_FULLFSYNC` under
   `checkpoint_fullfsync=1`. Then comes the plain directory fsync (A1).
2. The commit then syncs the WAL again (`synchronous=FULL`) with
   `F_FULLFSYNC` before SQLite returns: the drive cache is flushed (A2).

So no commit in a new WAL is acknowledged before its entry, and every other
entry change of that directory the plain fsync covered, is durable. A crash
between steps 1 and 2 can lose the entry, but nothing in that WAL is
acknowledged yet, and a cross-file commit whose member lost its WAL is torn
in the ordinary way: the member lacks the marker, and recovery rolls the
others back.

## 4. Every file, before and after the first acknowledged commit

"Before" is a power cut before the first commit acknowledged on the set
after the file was created; "after" is one after it. "Harmless" means the
file carries no durable state: its loss changes nothing recovery reads.

| File | Created by | Directory sync | Entry lost before the first ack | Entry lost after it |
| --- | --- | --- | --- | --- |
| `<main>` | `Database.create`: `createFile` outside SQLite, then a plain SQLite connection | its first rollback journal's and WAL's directory syncs (plain); enable's commits are `F_FULLFSYNC` (`syncFully`) before `create` returns | `create` has not returned: no database, or a partial file, as on Linux | cannot happen (A1, A2) |
| `<m>-wal`, `<store>-wal` | SQLite, at a member's first WAL open, and again at an open after a close deleted it | SQLite's, at the header sync (plain) | the member's unacknowledged frames are gone; a cross-file commit in flight is torn and rolled back | cannot happen: the commit's `F_FULLFSYNC` follows the directory fsync (section 3) |
| `<m>-wal` under its hidden name (`protect.zig`, P3) | Zova's rename | `protect.syncParent` (`F_FULLFSYNC` on the directory, fallback `fsync`) | see section 5 | see section 5 |
| `-shm` | SQLite | none | harmless: rebuilt from the WAL by the next lone open | harmless |
| `-cwal-gate`, `-cwal-alive`, `-cwal-lock`, `-cwal-snap` | `openSideFile`, `O_CREAT`, at every open | none of their own; covered by a later WAL directory sync in the same directory | harmless: locks (`flock`, OFD byte locks) and a seqlock page reset at a lone open; recreated at the next open | harmless |
| `-cwal-mgate`, `-cwal-own` (per member) | `acquireMember`, at every open | none | harmless: `-own` holds the set id, written unsynced; after a power cut no handle holds it, so the next open takes it and writes the id again | harmless |
| `-cwal-debug` | test builds only (`CWAL_DEBUG`) | none | diagnostics only | diagnostics only |
| `<m>-prep/`, `<xid>.zprep` (prepares, #401) | Zova: `mkdir`, temp file, `F_FULLFSYNC`, rename | `protect.syncParent` after the mkdir and after the rename, before the prepare returns | see section 5 | see section 5 |
| replication state, archives, segments, standby record and store, node state (`<m>-repl*`) | Zova (`repl_state`, `repl_source`, `node_state`, `replication_*`) | Zova's `syncDir` (`F_FULLFSYNC`, fallback `fsync`) | see section 5 | see section 5 |
| store file from `createStore` (`createObjectStore`, `createVectorStore`, `createGraphStore`) | `createFile` outside SQLite, then a plain SQLite connection without `fullfsync` | its rollback journal's and WAL's directory syncs (plain) | `createStore` is not a commit: the file may be missing; its content is synced with plain `fsync` only, so it may be torn too (section 6) | the bind's activation commit syncs the store's new WAL with `F_FULLFSYNC` after its directory fsync: durable (A1, A2) |
| store file from a split (#295 step 5, `bindStoreCwal`) | as `createStore`, inside the split | as `createStore`; then the store's new WAL's directory sync during the activation commit | the split has not returned; recovery must keep or drop the activation consistently (modelled, section 7) | as `createStore` |
| a bind's files (no store file is created) | the store's `-wal`, `-shm`, `-cwal-own`, `-cwal-mgate` | as above | as above | as above |

The files #302 lists as `-cwal-writer` and `-cwal-live` no longer exist:
#314 moved the writer and live locks into `-cwal-lock` byte locks, and its
lock mapping added no per-slot files (the per-slot `-cwal-lock-<n>` file in
`notes/cwal-multiwriter-engine.md` was not implemented).

## 5. Zova's own directory syncs

The prepare sidecars, the hidden-WAL rename and the replication files are
made durable by Zova's own directory sync, not SQLite's. If APFS accepts
`F_FULLFSYNC` on a directory, that sync flushes the drive cache and the
entry is durable on return. If it does not, the fallback is a plain `fsync`
and the entry is durable only at the next `F_FULLFSYNC` of any file (A1,
A2): whether one comes before the step is acknowledged depends on the path.

`darwin-fallback` models the refusal: those directory syncs only hand
their entries to the drive's cache, which the next `F_FULLFSYNC` of a file
flushes. The membership driver's `prep-writer` (section 7) drives these
paths; section 8 has the result. `cwal_tests.zig` has a macOS-only test,
"macOS: F_FULLFSYNC on a directory (informative, #302)", that prints the
return value and errno and asserts nothing. CI runs the Zig suite on macOS
only on pushes to main, so its first result comes from main's CI.

## 6. A store file is not durable when `createStore` returns

Separate from directory entries: `createStore`'s SQLite connection does not
set `fullfsync`, so on macOS the new store's content and entry are only in
the drive's cache when `createStore` returns. A power cut then can leave
the store missing or torn. Nothing acknowledged depends on it yet: the
first commit that does is the bind's activation, which flushes the cache
first (A2). A torn store file would be refused by the bind's checks, or
fail with a SQLite error; it would not be bound. This is the same on Linux
for the entry (no directory sync of its own), not for the content.

## 7. The model (step 2)

`CWAL_PL_DIRSYNC` (with `CWAL_POWERLOSS=1`) selects what a directory sync
makes durable:

- `durable` (default, Linux): a directory sync makes the directory's entry
  changes durable.
- `darwin`: SQLite's directory sync only marks the directory's pending
  entry changes as handed to the drive's cache; the next successful sync of
  any file (every file sync the model sees is `F_FULLFSYNC` on Darwin)
  makes the handed changes durable. Zova's own directory syncs flush the
  cache and make their directory durable (`F_FULLFSYNC` accepted).
- `darwin-fallback`: as `darwin`, but Zova's own directory syncs only hand
  their changes to the cache too (`F_FULLFSYNC` refused, `fsync` used).
- `never`: the negative control. SQLite's directory sync never makes
  anything durable.

At a crash, a new entry that is not durable is removed with probability
1/3, a deletion that is not durable is undone with probability 1/2, and
Zova's raw directory changes keep a random prefix per directory, as before.
The log (`CWAL_PL_LOG`) counts `handed_lost`: changes a crash lost although
a plain directory fsync had handed them to the drive.

The split's store file is created by `createStore`'s own SQLite
connection, outside the CWAL VFS. With SQLite's defaults
(`synchronous=FULL`, a rollback journal, directory sync on; Zova's build
overrides none of them) that connection creates a journal at its first
write and syncs the store's directory once, plainly, before it returns. The
model now records the store file as a new entry covered by one SQLite
directory sync (`raw_file.createdBySqlite`, called through
`cwal_set.createdOutside`, test builds only): durable under `durable`,
handed to the cache under `darwin`, never durable under `never`. Without
that sync the model dropped the store file under `durable` too, after the
split's activation commit had reached main's WAL, and recovery then refused
the set (`CommitSetNeedsRepair`, "marker outside its member set"): a state
Linux cannot reach, because the directory sync it left out is real.

Not modelled: the rest of what the plain SQLite connections of
`Database.create` and `createStore` do (their writes count as durable);
several volumes (all files are on one device, so one cache flush covers
them all); prepares, replication and the hidden-WAL steps.

`torture.py --only dirsync` runs, for each mode, on Zova itself (the
membership driver, `zig build cwal-membership-driver`):

- a writer on a new, closed set (main and 2 stores; main and 7 stores),
  whose open creates every WAL again, crashed with power loss at every CWAL
  event of 6 cross-file commits (3 seeds, sampled to `--dircap`), then
  reopened and checked: I1–I4 of #295, every acknowledged commit present,
  and `zova check --deep`;
- a split under power loss at sampled events (`--membership-plcap`), then
  the same check.
- `prep-writer` on a new set (main, 3 store files, 2 bound): 4 commits
  through prepared transactions over main and `s1`, with replication
  enabled after the first and disabled after the third, so the prepares'
  sidecars, the replication state, `-node` and the WAL protection renames
  are created and removed; crashed with power loss at sampled events, then
  checked as above plus: every acknowledged prepare still prepared or
  committed, and the replication state a finished transition left.

`darwin` and `darwin-fallback` must have no failure and a nonzero
`handed_lost`; `never` must fail in the writer matrix. The N-file
matrices of the `allevents` section would cover more paths, but their
binary (`prototypes/cwal`, `-Dimpl=integrated`) no longer builds on main:
`src/cwal/repl_history.zig` imports `../replication_format.zig`, outside the
module root. The section is therefore run with `CWAL_BIN=true`, which only
`main()`'s unconditional seed step uses.

## 8. Results

`CWAL_BIN=true eatmydata python3 prototypes/cwal/torture.py --only dirsync
--jobs 12` on Linux x86-64 (btrfs), branch `work/issue-302-macos-dirsync`
from `ba825e6`, membership driver ReleaseSafe: `RESULT PASS` in 6 minutes.
Every run reopened the set and checked I1–I4, every acknowledged commit,
and `zova check --deep`.

| Mode | Case | Runs | Acked | Failures | `handed_lost` |
|---|---|---:|---:|---:|---:|
| darwin | writer, main + 2 stores (599 events) | 1500 | 2219 | 0 | 15 |
| darwin | writer, main + 7 stores (1200 events) | 1500 | 1921 | 0 | 26 |
| darwin | split (320 events, stride 2) | 480 | | 0 | 34 |
| darwin-fallback | writer, main + 2 stores | 1500 | 2219 | 0 | 15 |
| darwin-fallback | writer, main + 7 stores | 1500 | 1921 | 0 | 26 |
| darwin-fallback | split | 480 | | 0 | 34 |
| never (control) | writer, main + 2 stores | 1500 | 2219 | 485 | 0 |
| never (control) | writer, main + 7 stores | 1500 | 1921 | 521 | 0 |
| never (control) | split | 480 | | 66 | 0 |

The control's failures are acknowledged commits missing after reopen
(writer) and sets refused as `CommitSetNeedsRepair` (61) or by a SQLite
error (4) after a split, plus one other violation. So the case can
fail, and under the `darwin` modes it does not: entries a plain directory
fsync only handed to the drive were lost 15–34 times per case, and every
such loss came before anything depended on them, because each
acknowledgement (and the split's activation) is preceded by an
`F_FULLFSYNC` that flushes the cache (A2).

A `durable` (Linux) run of the split, 3 seeds at stride 4 (240 runs), also
passed after the split's store file was made droppable in the model
(section 7).

### Zova's own directory syncs (prep-writer)

`prep-writer`, power loss at every one of its 1349 events, seed 1 (a local
probe through `dirsync_prep`, not yet the section's default run):

| Mode | Runs | Acked | Failures | `handed_lost` |
|---|---:|---:|---:|---:|
| durable (Linux) | 1349 | 4377 | 2 | 0 |
| darwin | 1349 | 4377 | 2 | 6 |
| darwin-fallback | 1349 | 4377 | 2 | 58 |

`darwin-fallback` lost 58 entries that Zova's own directory syncs had only
handed to the cache, and failed nowhere `durable` did not. The two failures
are the same in every mode (events 1041 and 1053) and are not macOS ones:

- Component: Zova (CWAL replication disable, `protect.unprotect`).
- Bug: power lost during `disableReplication`, after its TRUNCATE
  checkpoints, leaves a set that every open refuses with
  `CommitSetNeedsRepair`.
- Cause: the checkpoints truncate the hidden WALs (`-zwal`) without a sync,
  so a power cut can undo the truncation and the checkpointed frames come
  back. The next open rolls the disable back (`finishReplicationTransition`
  → `rollBackReplication` → `setProtection` → `protect.unprotect`), and
  `requireNoFrames` refuses a hidden WAL with frames (`ProtocolViolation`,
  mapped to `CommitSetNeedsRepair`). Trace: `protect.zig:177`,
  `cwal_set.zig:2135`, `cwal_set.zig:2975`/`2978`.
- Impact: no acknowledged commit lost and no torn set opened, but the set
  needs repair after a power cut in that window, on any platform. The
  existing A2 sweep of a disable does not reach it: its set's WALs are
  already empty when the disable checkpoints.
- Fix: #527, after this report: `unprotect` syncs the hidden WAL before
  it writes the plain header, so a cut there leaves a protected header that
  names the WAL with the frames, and the next open checkpoints it again.
  Until then `torture.py` counted this refusal as `known_527` (expected);
  the #527 fix removed the marker, and prep-writer counts it as a failure
  again.
- Evidence: reproduced from the failing runs with a Debug driver's error
  return trace; same events under `durable`, `darwin` and
  `darwin-fallback`.

Conclusion for step 3 of #302: under A1 and A2 the model passes, so no
code change is needed for the files SQLite and the CWAL VFS create. Not
covered, and still open:

- no real power cut was tested; this is a model on Linux;
- A1 and A2 are assumptions about APFS and the drive, not measured;
- whether APFS accepts `F_FULLFSYNC` on a directory fd (section 5); the
  model shows the outcome does not depend on it for the prepares,
  replication state and WAL renames `prep-writer` reaches;
- `createStore`'s connection syncs without `fullfsync` (section 6).
