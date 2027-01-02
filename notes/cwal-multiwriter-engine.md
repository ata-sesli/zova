# Multi-writer CWAL engine (#314)

Status: design for review, written before the port. It ports the protocol of
`prototypes/cwal-multiwriter/` (research commit `6a745e1`, REPORT.md sections
9 and 10) into `src/cwal/cwal.zig` and `src/database/cwal_set.zig`. cwal-2
(#291, `notes/cwal-2-design.md`) stays the protocol value: there is no
cwal-3 and no second engine. With one writer, this engine is the
single-writer engine.

Decisions D17-D20 (#307) and the prototype's protocol are not revisited
here. This note fixes only what the prototype left open: the files, the
page, the lock mapping per platform, and online fence recovery.

## Sidecars

Next to main, after this change:

| File | Lock | Purpose |
| --- | --- | --- |
| `-cwal-gate` | flock EX | open/close gate (unchanged) |
| `-cwal-alive` | flock SH while open, EX to run recovery alone | (unchanged) |
| `-cwal-snap` | none (mmap) | the shared page, layout 3 (below) |
| `-cwal-lock` | OFD byte locks | page lock, reservations, writer slots (new) |

Per member, `-cwal-own` and `-cwal-mgate` stay as #291 defines them.

`-cwal-writer` (the single-writer flock) and `-cwal-live` (the writer's
liveness for readers) are removed:

- writer presence and liveness are the writer-slot locks in `-cwal-lock`;
- readers need no writer liveness. A dead writer's window stays open with
  its saved header, so readers keep reading the state before that commit
  until a writer's death check finishes, discards or fences it.

Old builds create the removed files; a 2.0 build ignores them if present.
Alphas may change the sidecar list (#291), so no cleanup is needed.

### `-cwal-lock` byte map

One-byte OFD locks:

| Byte | Lock | Mode |
| --- | --- | --- |
| 0 | page lock | EX, held only for a page update |
| 1 + s, s = 0..30 | `R[s]`, the reservation on slot s | SH or EX |
| 64 + w, w = 0..63 | writer slot w | EX for the life of a writable handle |
| 256 + 64 s + p, p = 0..63 | place p in the row of those who wait for `R[s]` (#952) | EX while waiting |

Slots are #291's persistent slots, so `R[s]` follows a store for its time in
the set. A writable open claims the first free writer slot whose page entry
is inactive (an active entry is a dead writer's commit, left for a death
check). The 65th writable open returns `Busy` with the message
`CWAL allows at most 64 writable handles per set`.

## Shared page (`-cwal-snap`, 16384 bytes, layout 3)

The multi-writer page merges into `-cwal-snap`. The old page has 2544 free
bytes; two copies of the per-slot state need about 9.6 KB, so the file grows
to 16384 bytes and `snap_layout` becomes 3. An opener that is not alone and
finds another layout returns `ProtocolViolation`, as in #291. Layout 2's
`cross`, `broken` and `restart_due` have no meaning in this protocol and are
dropped.

Fixed header (not double-buffered):

| Offset | Field | Meaning |
| --- | --- | --- |
| 0 | `seq: u64` | seqlock: odd while a page update is in progress |
| 8 | `cur: u64` | which `data` copy is current (bit 0) |
| 16 | `ctr: u64` | commit-marker numbers, taken with fetch-add |
| 24 | `ckpt: u64` | checkpointer counter (`ckptLockShared`, unchanged) |
| 32 | `generation: u64` | membership changes (#295, unchanged) |
| 40 | `present: u32` | the set's slot mask (unchanged) |
| 44 | `layout: u32` | 3 |
| 48 | reserved | |
| 64 | `data: [2]Data` | |

`Data` (one copy):

| Field | Size | Meaning |
| --- | --- | --- |
| `win: u32` | 4 | slots with an open publication window |
| `fence: u32` | 4 | slots in a fenced commit's footprint |
| `ver: [31]u64` | 248 | per slot, bumped when a commit on it ends |
| `hdr: [31][48]u8` | 1488 | per slot, the wal-index header saved when its window opened |
| `commit: [64]Entry` | 2048 | per writer slot, its commit in flight |
| `fenced: [31]Entry` | 992 | fenced commits, indexed by their lowest write slot |

`Entry` is `{active, wmask, rmask: u32, _pad: u32, tid, num: u64}` (32 bytes):
the write mask, the read intent (read-only members whose `R` the owner holds
until its windows close) and the marker number (0 for a single-member
commit).

Fenced write sets are disjoint: a fenced slot admits no writer and no
reservation until it is recovered. So at most 31 fenced commits exist and
the lowest write slot identifies each one.

Page protocol (prototype `pageLock`/`pageBegin`/`pageCommit`/`readPage`):

- An update takes the page lock, makes `seq` odd, copies the current `data`
  into the other copy, edits it, flips `cur`, and makes `seq` even.
- A holder that dies mid-update leaves `seq` odd and `cur` naming the old,
  complete copy. The next page-lock holder only makes `seq` even again.
- Readers copy the current `data` without the lock and retry while `seq` is
  odd or changed. A reader that sees `seq` stay odd tries the page lock
  every 1000 spins and repairs `seq` if the lock is free.
- Offsets are asserted at compile time.

An opener that is alone (recovery) resets `data` to zeros, sets
`ctr = max(ctr, newest marker on any member)`, `present`, `generation = 0`
and `layout = 3`.

## Lock mapping per platform

The protocol needs five lock properties (#314):

- (a) a lock belongs to the open file description, not the process;
- (b) shared and exclusive modes;
- (c) a non-blocking try;
- (d) a way to tell that a holder is gone without disturbing a live holder;
- (e) release when the holder dies, and on close.

| Platform | Mapping | Status |
| --- | --- | --- |
| Linux | OFD byte locks: `F_OFD_SETLK`, `F_OFD_SETLKW`, `F_OFD_GETLK` for (d) | qualified by `src/cwal/lock_tests.zig` |
| macOS | the same OFD calls; the SDK headers define them (`F_OFD_SETLK` = 90, `F_OFD_GETLK` = 92) | **not established** until macOS CI runs `lock_tests.zig` |
| Windows | `LockFileEx` per handle | #304 |

Notes:

- (a) is the reason classic POSIX `fcntl` locks cannot be used: they belong
  to the process, so two handles in one process would share a reservation,
  and closing any descriptor of the file would drop every lock.
- `flock` is not assumed to be equivalent to OFD locks. If macOS CI shows
  OFD locks missing or different, the fallback is `flock` on one file per
  lock byte (`-cwal-lock-<n>`), with a try-lock for (d). It is adopted only
  after `lock_tests.zig` passes against it, and the directed scenarios rerun
  on it.
- The lock-property tests are in the `test-cwal` suite, so `zig build test`
  runs them on every CI platform where CWAL is qualified (Linux and macOS,
  x86_64 and aarch64).

## Engine

The engine follows the prototype; only the integration points are listed.

### Windows

- A window opens in the commit hook: under the page lock the hook saves
  each write member's live wal-index header in `hdr[s]`, sets `win`, and
  writes its `commit[w]` entry with the write mask, read intent and marker
  number.
- It closes at the first `SQLITE_FCNTL_COMMIT_PHASETWO`: `ver[s]++` and
  `win` cleared for each write member, the entry cleared.
- `startPublication` (window at the first commit sync) and the
  `restart_due`/admission machinery are removed.

### Readers

A read takes a cut: under one unchanged `seq`, each member's saved header if
its window is open, its live header otherwise.

- If the window's commit restarted the member's WAL (salts differ), the cut
  is synthetic: `mxFrame = 0` with the live salts, which is the database
  file alone.
- With no window open on any member, the read pins normally and rechecks
  `seq`; otherwise it opens a snapshot at the cut on each member. The
  `ckptLockShared` optimisation stays, with one limit (#416): the counter
  does not show a checkpoint by a connection outside the protocol. Such a
  checkpoint copies at most up to the head it read, so the open also checks
  that the member's head is the cut's. Already past it before the open (a
  published window, dead or live, or a commit since the cut): the open takes
  SQLite's checkpoint lock, two lock calls for that member, and waits for a
  checkpoint that runs. Past it when the open ends: retried, the next time
  with the checkpoint lock on every member, so steady commits cannot keep a
  read from opening. A read with no window open makes no snapshot open, so
  it is unchanged. Tests: mw S1-S5.
- A commit that writes a single member is durable once published, even if its
  writer dies before it closes the window, and the death check finishes it. A
  cut must not stay before it until some writer takes `R` (#416). So when a
  cut finds a window whose live header has published and whose entry writes
  that member alone, it asks whether anyone holds `R[m]` (`settledCut`):
  - Held: the writer lives. The cut stays before the commit. No wait.
  - Free, and `seq` is still the cut's: the entry is the one the cut saw, and
    a live writer holds `R[m]` until after it clears its entry, so this one is
    dead. The read tries `R[m]` SH once, the death check finishes the commit,
    and the cut is taken again. If another handle got `R[m]` first, the cut
    stays: that handle finishes it.
  - Free, and `seq` moved: the entry may be a new commit's. Only a new cut is
    taken, and `R[m]` is left alone.
  - A prepare's entry, a fenced member and a standby's handle are left out:
    their dead commits are rolled back, not finished.

  Every other read makes no system call for this. `F_OFD_GETLK` is checked by
  `lock_tests.zig` on Linux and macOS. Tests: mw R1-R3.

Readers never wait for a window. The T8 guard and WAL resets (T8 options 1
and 3) existed only to keep restart windows from making readers wait.
Synthetic cuts remove that wait, so they are removed with their tests.
WAL size is then plain SQLite's: PASSIVE checkpoints, and a restart at the
next write after a full backfill.

### Writers

- **Reservations:** `R[s]` EX on each write member before SQLite's WAL
  write lock (VFS gate). Declared transactions take `R` on their footprint in
  slot order at begin; OCC transactions take `R[s]` EX at the first write
  and validate the member against the cut (`cut_win`, `win`, `ver`, live
  header). A declared footprint of one kind (all EX or all SH) over
  consecutive slots, such as a Zova writer's whole set, is first tried as
  one non-blocking range request, which takes all of it or none and so
  cannot deadlock. If the request is refused, the engine takes the members
  one at a time in slot order, waiting as usual. Release unlocks a run of
  consecutive slots with one request. A per-byte request costs about 1.6 µs
  on Linux tmpfs, which is 99 µs per transaction for 31 members.
- **Markers:** a commit with two or more write members takes
  `n = ctr.fetchAdd(1) + 1` in `prepareCommit` and writes `(n, wmask)` into
  each write member's marker row. The writer epoch (main marker row 1) is
  no longer used.
- **Death check** after every `R` acquisition, under the page lock: an
  active entry that names the member belongs to a writer that no longer
  holds `R`.
  - A live slot owner is a protocol violation (`ProtocolViolation`).
  - A dead single-member commit is finished if it published (`ver++`), or
    discarded with a durable truncation; a failed truncation fences it.
  - A dead multi-member commit is fenced: its entry moves to `fenced[]`,
    its footprint's bits are set in `fence`, and its windows stay open.
- **Rollback hook:** fence if any write member published; otherwise
  durably truncate each write member's unpublished frames (P1's
  `discardFailedCommit`, generalised), and fence if that fails.
- **VFS gates:**
  - SQLite's WAL write lock only under `R[s]` EX;
  - SQLite's exclusive checkpoint lock only for an idle handle that holds
    `R[s]` EX for a checkpoint;
  - no `EXCLUSIVE` lock on a member's database file;
  - a commit frame written outside a commit is refused.
- **N2:** outside a transaction, a fenced member's wal-index rebuild is
  allowed under a temporary `R[s]` EX. The rebuild writes no file and the
  fence keeps writers and checkpointers off the member.
  - A writer that dies between its two wal-index header copies leaves a
    rebuild that takes the dead commit's frames as committed and sets
    SQLite's `nBackfillAttempted` to the last of them. Every cut uses the
    older header the window saved, and SQLite refuses a snapshot older than
    `nBackfillAttempted`, so reads were `Busy` until a write recovered the
    fence (#416).
  - The read whose snapshot open fails lowers the value to the saved end
    (`healFailedOpen`, `lowerAttempted`), under a non-blocking `R[s]` EX and
    SQLite's checkpoint lock. Any handle may, a read-only one included, so a
    value left by a rebuilder that died, or by an older build, is lowered
    too. The fence stays for the next writer. Fence recovery lowers it as
    well: later commits reuse the frame numbers.
  - Both go through one check (`undoAttempted`). A connection outside the
    protocol may have copied the dead commit's frames with a passive
    checkpoint, finished or killed. Then the read stays `Busy` and fence
    recovery refuses the set before it truncates the WAL:
    - `nBackfill` is past the saved end (the checkpoint finished);
    - a page of that commit with no earlier frame is in the database file
      (`tornPageCheckpointed`), or the file was cut to the commit's size
      (`keptPagesCut`).

    SQLite raises `nBackfillAttempted` before its first copy, so at or below
    the saved end nothing is compared. Copies of pages with an earlier frame
    are harmless once every reader uses that frame: `nBackfill` goes back to
    0, since SQLite skips the frames up to it.
  - A checkpoint killed within a page larger than 4096 bytes leaves its
    first part alone, which is neither version, so the first 4096 bytes
    decide. Recovery of a closed set does this too, unless the wal-index it
    found shows that no checkpoint started (`noneAttemptedPast`). A database
    read that fails is an error, never "not copied": recovery then changes
    nothing.
  - Fence recovery holds SQLite's checkpoint lock from that check until the
    header is back. A checkpoint reads the header only under that lock, so
    none can copy the commit's frames in between. A read past its cut takes
    the lock as well and waits for that one member; so recovery does not
    hold it while it waits for older readers, and checks again after.
  - SQLite's rebuild raises `nBackfillAttempted` although nothing was
    copied. Before it releases its locks, the engine puts the value back
    (`rebuilt`), if the first header copy from before the rebuild shows that
    the value belongs to this index: it is the window's saved header, or the
    empty one of the dead commit's own WAL restart. Not for a single-member
    commit: the raised value makes the next read finish it.
  - A rebuild writes the header before `nBackfillAttempted`. One that dies in
    between, over an index made anew, leaves a 0 that says nothing. An index
    can be made anew while the set is open: opens hold the gate until every
    member is mapped, but a handle that attaches a store late
    (`attachMember`, also from `recoverFence`) maps its index outside it. A
    checkpoint from outside can then set the read marks, and the value, so
    neither shows this. The header does: a rebuild writes change counter 0,
    each commit raises it, and no commit of the set follows the dead one on
    its member (one from outside is in "Writes from outside" below).
    While the first header copy has counter 0 and counts the dead frames, or
    is not valid, the value is not known (`attemptedKnown`): recovery, in a
    live set and a closed one, compares every frame the header counts, and a
    snapshot at the saved header does not open until a check passed. The
    check is recorded by setting the counter to 1 (`vouchRebuilt`).
  - An unchanged rewrite can look like a copy: recovery then refuses a set
    that has no damage. In a live set it needs a torn header, a reader that
    died between SQLite's rebuild and that step, and a commit whose lowest
    page without an earlier frame is unchanged; or an index made anew, as
    above, and such a commit. Recovery of a set with no live handle always
    compares, so there any header will do (`takenForCopy` in the tests;
    counts in cwal-fence-recovery-416-qualification.md).
- **N3:** a transaction that holds `R[s]` SH and finds the member's
  wal-index needing a rebuild is refused with `SQLITE_BUSY_RECOVERY`; the
  engine rebuilds outside the transaction and restarts the begin, at most 8
  times.
- **Checkpoints:** an idle handle, writer or reader, runs a PASSIVE
  checkpoint of a member under a non-blocking `R[s]` EX, skipping a fenced
  member. Before a write, `autoCheckpoint` copies and empties a WAL of 32 MiB
  (8192 frames, fewer for pages above 4 KiB) in one TRUNCATE. Up to alpha.5 it
  copied at 1000 frames and emptied at 4000; the larger limit writes less
  (#953).
- **A transaction that could not be undone (#837).** An interrupt or a failed
  allocation stops the `ROLLBACK` statement. `zova_rollback` (`zova_sqlite.c`)
  does what the statement's step would do, and only a running statement of the
  same connection stops it. Then the rollback is owed: `Statement.step` does it
  when that statement returns, and nothing else runs before it
  (`sqlite.rollBackAll`). Four guards hold even if a transaction stayed open:
  - `settleInRead` keeps the reservations while SQLite's transaction is open.
  - The commit hook refuses a commit of a member that is not reserved, with
    `Conflict`.
  - `failedCommit` truncates no WAL of a member that is not reserved.
  - SQLite restarts a WAL before a transaction's first frame if every frame is
    checkpointed and no read mark is in use, on its own wal-index header, which
    may be older than another handle's commit. `ioShmLock` refuses that without
    `R[s]`, except to a handle alone with the set. To SQLite this is a reader in
    the way, so it appends. `checkpointMember` takes `R[s]` before it restarts
    or truncates a WAL.
- **A read that nothing needs (#871).** SQLite ends a rolled back
  transaction's read only if no other reader is left. A module's blob handle
  can be one, as the R-Tree's is after a write, and it closes too late. The read
  stayed open with no statement running, and the next query joined that old
  snapshot; on a set with stores its snapshots did not match, and every
  statement got `Conflict`. After each rollback and each failed statement or
  blob handle, `sqlite.endKeptRead` calls `zova_end_reads` (`zova_sqlite.c`),
  which ends the read if no statement runs and no transaction is open.
  The R-Tree can also open a new handle after the rollback, if a read error
  caused it, and go on. SQLite then reports no error, but the write is found
  lost (`Running.lostPart`), and `zova_end_reads` closes that handle first.

**A WAL emptied under a transaction (#955).** A transaction that begins with
the WAL fully copied reads the database file alone, with read mark 0. A
checkpoint may then empty the WAL before the transaction's first write, or a
write that is rolled back may start it again. The wal-index header is no longer
the one the transaction took, and SQLite would refuse the write although nobody
has committed. So once the write lock is held, `takeEmptiedWal` compares the
two headers. If only the last frame, the salts and the header's checksum
differ, and the WAL has no committed frame, the live header becomes the
handle's own. After another commit the write still ends in `Conflict`.

### Strategies

The engine provides the transaction strategies as primitives
(`Conn.beginDeclared(read_mask, write_mask)`, `Conn.beginOcc()` and the
statement-level `Conn.beginWriteStatement`). #315 selects between them in
`cwal_set.begin`, once per transaction:

- a Zova call whose footprint is complete and writes: declared on exactly
  its footprint (`read | write`, `write`);
- a Zova call whose footprint only reads: the coordinated read snapshot;
- `beginImmediate` and SQL `BEGIN IMMEDIATE`: declared EX on every present
  member, never `Conflict`;
- `begin`, SQL `BEGIN` and a `SAVEPOINT` outside a transaction: OCC;
- a SQL statement outside a transaction that writes: statement-level OCC
  (`stmt_occ`), whose read set is exactly the members the statement read
  (`read_touched`).

The strategy is fixed at begin; a Zova call or savepoint inside a
transaction keeps the transaction's strategy.

`Conflict` is produced in `cwal.zig` by the OCC first write
(`firstWrite`, `statementOccWrite`) and by the commit check (`commitHook`),
reported to SQLite through `refusalCode` (`SQLITE_BUSY_SNAPSHOT`, or
`SQLITE_LOCKED` for a statement so that SQLite does not retry it), and
mapped to `error.Conflict` in `sqlite.zig` (`connectionError`). `cwal_set`
makes it sticky until the rollback (`onConflict`, `conflicted`): every later
statement, Zova call, savepoint and commit returns `Conflict`, the
transaction's notifications are discarded, and any rollback succeeds. A
statement-level OCC that times out on its first member returns `Busy`, not
`Conflict`, because it holds nothing to roll back.

**Membership generation (#315).** A handle's member set and routing are for
the page's membership `generation` it last saw (`Conn.generation`, set at
open). Only a membership change (#295) changes the page's, in a page
update.
- Every begin compares the two: a read or OCC begin at its cut
  (`takeCut`), a declared begin under its reservations, and a statement's
  OCC at its versions (`takeVersions`). When they differ, the begin ends
  with `error.Stale`, refreshes the handle (`refreshMembership`) and
  restarts before any statement runs. The restart counts toward the limit
  of 8. Until #295, the refresh only adopts the new generation; #295 adds
  attaching and detaching members there.
- An OCC commit, transaction or statement, is refused with `Conflict` when
  the page's generation is no longer the handle's (`commitHook`, under the
  page lock, so no membership change can come between the check and the
  window). A declared transaction needs no commit check: #295's membership
  changes wait for the reservations of the members they remove.
- Mutations `occ-no-generation-check` and `no-generation-restart`, caught
  by the two #315 tests in `src/cwal/cwal_tests.zig`. Until #295 the tests
  change the generation with `Conn.testingBumpGeneration`.

**OCC read set (#546).** The engine opens every member's snapshot at begin,
because SQLite starts a member's read transaction on its own at first
access and the engine cannot place it at the cut from inside the VFS. So the
WAL locks do not show what a caller's transaction read. `Conn.txn_read` does:

- With `SQLITE_USE_FCNTL_TRACE` (set in `src/zova_sqlite.c`) SQLite sends
  `SQLITE_FCNTL_TRACE` to the file of each database a statement names, each
  time one starts; `ioFileControl` adds the member. `Blob.open` and a backup
  start no such statement and call `Conn.readsSchema`.
- `beginOcc` empties the set after it opened the snapshots, unless a statement
  is still open, or SQLite was built without the option
  (`Conn.traces_statements`): then every member counts, as before #546.
- The commit validates and takes `R[s]` SH on `txn_read & present & ~wmask`.
- Test builds record the members from which a page was read (`Conn.paged`), and
  fail a commit that does not count one of them.

**Schema rule (#546).** SQLite answers "no such table", a `PRAGMA` with no row
and the choice between two tables of one name from the schemas it has in
memory, and names no database. So a transaction that commits without counting
every member (*partial*, `partial_flag`) depends on every schema:

- `Data.schema_gen` (shared page, layout 12) is raised by the page update that
  keeps a commit marked `schema_flag`: `closeWindows`, `deathCheck` and
  `recoverFence`, through `countSchema`. The commit hook marks a commit that
  changed the schema cookie of a member it wrote, compared with the cookie in
  page 1 when SQLite got the write lock (`base_cookie`). Such a commit never
  takes the solo path.
- Every start takes `schema_gen` with its versions (`cut_schema`); a partial
  commit fails with `Conflict` if it moved.
- The two commits never overlap. A partial commit fails with `Conflict` beside
  an entry or fence marked `schema_flag`. A schema change that did not reserve
  every member waits for entries marked `partial_flag` (`awaitPartials`), then
  `Busy`. A transaction from `begin` that changes a schema counts every member,
  and its reservations keep it apart from every partial commit.
- With writers in several members there is nearly always a partial commit under
  way, so a schema change could wait in vain. Once one that it waited for has
  ended and another is there, it sets `SnapPage.schema_wait`, a time 100 ms
  ahead, and renews it while it waits. Until that time a partial commit fails
  with `Conflict` before it starts, as it would after the change. The waiter
  clears its mark when its own entry is on the page or when it gives up; that of
  a dead one runs out.
- The other way round, schema changes without a pause would refuse every
  transaction from `begin` beside them. A transaction refused for a schema sets
  `SnapPage.schema_refused`. The end of the next schema change clears that and
  sets `schema_rest`, 50 ms ahead; until then the one after it waits in its
  commit hook, at most for half of the busy timeout that is left, and then
  goes on (`restForOthers`): it may still have to wait for a commit. A transaction that takes longer than the rest can still
  fail each time.
- Both decide only who goes first: no commit's correctness depends on them.
- What a dead handle left is settled by whoever meets it (`settleDead`),
  because perhaps nobody else ever needs its members. A fence of a partial
  commit can still be completed, so the schema change gives up
  (`Refusal.peer_fence`), recovers it outside its transaction and runs again;
  a declared or prepared commit returns `Busy`, and the next begin recovers it.
- A dead `begin` transaction no longer names every member, so a single write may
  first meet its fence in its own commit hook, over a member that it only read.
  It runs again then. One with `RETURNING` cannot once the caller has its rows,
  so its read members are checked at its first row (`undoUnfinishedRead`).
  If the other handle dies after that row, the write fails with
  `CommitSetBroken`.
- A statement that runs again calls its functions again. `zova_notify` in a
  write outside a transaction is therefore held (`notify.Hub.held`) until the
  outermost write on the connection is saved.
- What joins an open write is part of its transaction (#828): `joinRead` and
  `reserveAll` compare `schema_gen` too, and `joinImmediate` takes the present
  versions of the members that nothing has read once it holds every
  reservation.

### Contention (REPORT.md section 5)

Section 5 requires that OCC writers keep making progress beside a stream of
declared writers on the same member. The mechanism is a bounded wait for the
first `R[s]` EX of an OCC transaction or statement (`acquireFirst`): a
non-blocking attempt, then randomized exponential backoff within the busy
timeout. The pause starts at 20 µs shifted left by the number of recent
conflicts on that member (at most 6, so at most 1.28 ms), is drawn from
`[d/2, d]`, and doubles up to 4 ms. A transaction that does not get the
member before its deadline fails with `Conflict` (`Busy` for a statement).

A pending-exclusive flag on the shared page, which made new declared
reservations of a member yield to a waiting OCC writer, was implemented and
measured, then removed. On the X6 scenario of `mw_process_tests.zig` (two
declared workers, 40 transactions each, reading member 0 and writing member 1
or 2 with a 10 ms hold, beside two OCC workers with 20 transactions each
writing member 0, real processes), the mean number of failed attempts per
OCC commit was:

| Variant | Mean failed attempts per commit |
| --- | --- |
| backoff only (kept) | 0.10-0.28 |
| backoff and pending-exclusive flag | 1.45-1.63 |
| no first wait (`occ-no-first-wait` mutation) | 7.4-10 |

With three declared workers at 20 ms holds, the flag gave 2.05-2.2 and
backoff alone 0.18-0.23 (the mutation 22-25). The flag starves no one, but it
makes declared writers queue behind OCC writers whose validation then fails
on the members those declared writers changed meanwhile, so it costs more
attempts than it saves. The shared page layout is unchanged.

The X6 test fails when any OCC worker exhausts its deadline or the mean
exceeds `x6_mean_failed_bound` (3.0), and catches the `occ-no-first-wait`
mutation.

### Turns (#952)

Waiting by trying again has no order: one that has just slept 100 ms meets
others that ask at once. On a slow disk, where somebody holds `R[s]` nearly all
the time, single writes waited for 5 to 7 s while hundreds of later ones passed
them. `Queue` in `src/cwal/cwal.zig` puts an order into the waits of
`acquireR`, `acquireFirst`, `reserveAll` and SQLite's busy handler (our VFS's
`xSleep`):

- Who has waited 5 ms takes the place behind the last taken one, an OS lock on a
  byte of `-cwal-lock`, and moves forward one place at a time: it takes the
  next before it lets go of its own. Only the first place asks for `R[s]`. While
  a place is taken, a newcomer does not ask; after 5 ms it takes a place too.
- Before 5 ms there is no order on purpose. Each turn costs a short sleep
  between two commits, which is nothing beside a disk's sync and a lot where a
  commit takes 20 us.
- A handle has at most one place, and only while it waits. A row's members wait
  for the holder of `R[s]` and for nobody else, so it adds no deadlock.
  Whoever must not wait (a later reservation, a checkpoint, fence recovery)
  neither looks at the row nor joins it.
- The system frees the places of a dead process. A stopped one keeps its place.
  So a waiter that saw `R[s]` free five times, 20 ms apart, without moving
  leaves the row and ignores it for 5 s.
- The row never makes a write fail: the last try before the busy timeout ends
  asks for `R[s]` in any case, and a handle without a busy timeout always does.
- It is only an order of asking. What is safe depends on `R[s]` as before.
- Nothing is written. An uncontended commit costs one query of the row, at most
  every 200 us.

An optimistic transaction that waited while another one committed to a member it
uses still fails its validation (`Conflict`). Behind the others, its next run
would be too old again each time: one commit in X6 above then needs 17 to 19
attempts. So, until one commits, its handle's next runs wait beside the row
(`Queue.again`, `Queue.beside`): they ask for `R[s]` whatever the row says, at
least once a millisecond, as its first place does. In X6 one commit then needs
3 to 5 attempts (1 or 2 without the row). After the commit the handle waits in
the row again, so it passes the others only for that one commit.

`src/database_cwal_fair_writers_tests.zig` has the tests, with the mutations
`no-queue`, `queue-stuck`, `queue-place-kept` and `queue-again`.

### Recovery when alone

All markers, newest first, with the `<` rule: commit `n` is torn if a member
of its mask has a newest marker below `n`. A torn commit is dropped from the
members whose newest commit it is. The existing refusal stands if a torn
commit's frames were checkpointed. The opener then unlinks each member's
`-shm` and resets the page.

## Online fence recovery

A fence must not outlive the commit that caused it while other handles stay
open (#314 section 4).

### State

A fenced commit is fully described by the page:

- `fenced[lowest write slot]` holds its write mask, read intent and marker
  number;
- for each write slot, `win` is still set and `hdr[s]` is the header saved
  when its window opened.

Neither is cleared until recovery finishes, so a crash at any step leaves
the record in place.

### Trigger

Recovery runs in the handle that needs a fenced member:

- a declared begin that gets `Fenced` from `acquireR`;
- an OCC write or a commit refused with `Fenced` (on the rollback, as N3
  rebuilds do);
- a checkpoint that finds the member fenced.

The handle drops every reservation it holds, recovers, and restarts the
begin. The restart counts toward the limit of 8. No caller action, reopen or
close of other handles is needed.

### Steps

1. Take `R[s]` EX on every member of the footprint (write mask and read
   intent) in slot order, waiting up to the busy timeout. On timeout the
   begin fails with `Busy`; the record stays for the next attempt.
2. Under the page lock, re-read the record. If it is gone, another handle
   finished it: release and restart.
3. Refuse (`ProtocolViolation`, nothing changed) if a connection outside the
   protocol worked on a write member after the commit ("Writes from outside"
   below), unless the commit is complete without it.
   Else decide, with the all-markers rule applied to this commit:
   - **complete** if every write member's live wal-index header is past its
     saved header (`publishedSince`). SQLite publishes a member only after
     syncing its WAL (synchronous FULL), so every member then holds marker
     `n` durably, and open-time recovery would keep the commit;
   - **torn** otherwise. Some member lacks the commit, so open-time
     recovery would drop it from the others.
4. Complete: in one page update, clear the write members' `win`, bump their
   `ver`, clear the footprint's `fence` bits and the record.
5. Torn: for each write member, under SQLite's WAL write lock:
   - under SQLite's checkpoint lock, held until the WAL is cut, refuse
     (`ProtocolViolation`) if a checkpoint from outside the protocol may
     have copied the commit's frames (`undoAttempted`, N2 above);
   - wait for readers past the saved header's end;
   - if the live header differs from the saved one, write the saved header
     (or the synthetic one: live salts, mxFrame 0, the saved `nPage`, new
     checksum) into both wal-index header copies, copy 1 first, with a
     barrier between, as `walIndexWriteHdr` does;
   - wait again for readers past that end: one that read the old header may
     have taken its read mark since the first look (mw F6);
   - durably truncate the WAL to the saved header's end (or to its own
     32-byte header if the commit restarted the WAL).

   The header goes back before the WAL is cut (#305). Up to 2.0.0-alpha.1 it
   was the other way round, and a recovery that died in between left a header
   that counted frames the WAL no longer had: every new open failed with a
   disk I/O error until an open writer recovered or every handle closed. Not
   covered: a connection that reads the commit's frames under a read mark at
   or below the saved end, which SQLite takes when it cannot raise one. It
   looks like a reader of the older state, and its next read of a cut frame
   fails. A read at a cut is never one.

   Then, in one page update, clear `win`, the footprint's `fence` bits and
   the record. `ver` is unchanged: the members are as they were before the
   commit.
6. Release the reservations.

### Why it is safe

- **Readers.** While the window is open every reader reads at the saved
  header, so no reader has seen the fenced commit on any member. A torn
  drop truncates only frames past the saved header, so existing snapshots
  stay valid. A complete finish only makes the commit visible to new
  reads. Writers whose cut predates the finish conflict on `ver` or get
  `BusySnapshot`.
- **Atomicity.** Readers see the commit on all members or on none: the
  windows close in one page update, after every member is either published
  (complete) or rolled back (torn).
- **Crash during recovery.** Every step is idempotent: writing the saved
  header, truncating to the saved end, and deciding again. A header that is
  already back is not written again, but the WAL is still cut. A commit that
  restarted the WAL left none of the saved frames, so its WAL is cut to the
  32-byte header, not to 0 bytes. SQLite empties a WAL to 0 bytes or deletes
  it, so the header alone proves that the set cut it, and the next recovery
  does the same steps again (mw E1). `discardUnpublished` cuts it the same
  way: a failed commit can die after that and before its window closes (mw
  E2). If that commit failed before it wrote its WAL header, though, the file
  is still the WAL from before it: it is left as it is, the commit is fenced,
  and recovery puts the saved header back. So the set never leaves a WAL with
  the saved header's salts that ends before the saved end, nor does SQLite.
  Such a file was cut or damaged and lost committed frames: recovery refuses
  it and changes nothing (mw E3). A WAL without a header, where the saved
  state has frames, was emptied from outside, and recovery refuses it, also if
  nothing of the dead commit was copied; once every handle is closed, the next
  open recovers (mw E3). Without saved frames the WAL was empty before;
  recovery then relies on the marker in the database file, and refuses a
  commit without a number on a store that may have been unmapped. Truncation
  can only turn "complete" into "torn", never the reverse, and only step 5
  truncates. A recovering handle that dies releases its `R` locks with its
  file description, and the next handle that needs the member runs the
  steps again from the record.
- **Crash or power loss before the record is cleared.** Open-time recovery
  uses the markers on disk. Each torn-drop truncation removes marker `n`
  from a member, so a partial drop is still torn under the `<` rule and the
  rest is dropped. A complete decision truncates nothing, and every member
  holds marker `n`, so open-time recovery keeps it.
- **SQLite's wal-index.** Lowering mxFrame is the same as SQLite's own
  rollback of a header: `walIndexAppend` clears stale hash entries past
  mxFrame before reusing them, and readers look only up to their mxFrame.
- **Checkpoints.** The set's handles never checkpoint a fenced member. A
  connection outside the protocol may; the step-5 check finds what it
  copied, or refuses when it cannot tell (#416).

### Writes from outside

A commit of a connection outside the protocol on top of a dead commit would
be deleted with it (#416).

- **Pin.** A handle takes SQLite's WAL write lock SHARED through the unix VFS
  on each member as it maps it (`pinMapped`: at open, and when it attaches a
  store late) and holds it until it unmaps the member. So no such write, and
  no FULL, RESTART or TRUNCATE checkpoint, succeeds on a member that a live
  handle has mapped, even if that handle never writes. Cost: one `fcntl` per
  member for the first handle of a process, and one when its last handle
  unmaps it; none per transaction (mw P4). A late attach returns `Busy` if
  such a connection holds the lock past the timeout.
- **What it leaves.** A store that no live handle has mapped: one that was
  attached late, so never main. Each such write member is checked at fence
  recovery, with the pin held, and by a handle that maps it (`outsideWork`).
  A dead cross-file commit is one SQLite transaction, so its WAL has at most
  one commit frame past the saved end, and that commit writes marker `n`:
  - more than one commit (`follows`), or one without marker `n`
    (`replaced`: the dead commit's frames were never published, so SQLite
    wrote over them): another connection committed;
  - the file ends before the saved end (`cut`): it is damaged, and frames from
    before the commit are gone;
  - no frame counted, and marker `n` in the database file (`copied`): another
    connection checkpointed the dead commit and emptied the WAL. Counting
    commits alone misses this one, and takes the single commit of `replaced`
    for the dead one, published.
- **Why an ordinary kill is never taken for outside work.** `writeMarkers`
  writes `n` and the member mask into every write member before the COMMIT,
  and the commit hook, which opens the windows, refuses a cross-file commit
  without them. So a writer that died before its markers has no window and no
  valid commit in the WAL; one that died later left a commit with `n`, or none
  yet. A prepare's frames carry a wrong salt and never count as a commit, so
  its `n` reaches a WAL only through a resolver, which commits the prepare's
  own marker page and records `n` too. The page is read from the frame
  (`markerPage`): main's table has a second row, `k = 1`.
- **Result.** Recovery changes nothing and refuses. A member with `replaced`
  does not count as published. A read does not open a snapshot at the saved
  header, since the dead commit's pages may be in the database file.
- **Closed set.** Recovery of a closed set refuses too, if the first commit
  that writes marker `n` is not the last commit in the WAL. If another
  connection wrote over the unpublished frames, the marker of that member is
  below `n`, so the dead commit is dropped from the others and the other
  connection's commit stays.
- A single-member commit has no marker number, so a lone commit is taken as
  its own. Replication-enabled files refuse a plain SQLite connection.

### Bound

Step 1 is bounded by the busy timeout. Steps 2-6 do no waiting except
SQLite's WAL write lock, which no other handle can hold without `R[s]` EX.

## Tests

- `src/cwal/lock_tests.zig`: properties (a)-(e) with real processes.
- The prototype's directed scenarios C1-C10, N2 and N3 as Zig tests with
  forked processes, each run with its mutation, which the test must catch.
- Fence recovery with up to 64 writable handles open, and a variant that
  kills the recovering handle mid-recovery.
- The existing torture suite (`prototypes/cwal/torture.sh`) against the
  integrated build.
- The single-writer performance gate against the #303 baseline.
