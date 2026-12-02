# Multi-writer CWAL: research findings

Status: research only. No production code or roadmap was changed for
multi-writer CWAL. This file (`prototypes/cwal-multiwriter/REPORT.md`) is the
retained copy; `README.md` beside it lists the artifacts, versions and
commands. Section 8 records two findings outside the research question: P1
(a shipped CWAL defect, since reproduced and fixed) and P2 (wrong schema
names in published 2.0 issues, corrected).

## Question

Can CWAL let several writers commit at the same time on disjoint sets of
members, with:

- unmodified SQLite;
- cross-file crash atomicity;
- globally consistent reader snapshots;
- serializable transactions, if feasible;
- parallel fsyncs on disjoint members;
- no extra commit fsyncs, if feasible?

## Short answer

Yes, as a protocol, but not for today's Zova writes.

- **The protocol works.** A model of the protocol below passes every check
  for two writers, a reader, writer kills, process crashes and power loss:
  atomicity, strict serializability, durability and recovery. It holds for
  both isolation modes that keep reads stable:
  - declared read/write sets with two-phase member locks;
  - optimistic validation plus a shared reservation on each read-only member
    from the commit hook until the window closes.
- **Validation alone is not enough.** Snapshot isolation (no read
  validation) allows write skew. Validation without the shared reservation
  allows a read-only anomaly. The model finds both.
- **Today no two Zova writes are disjoint.** Every bound object, vector or
  graph write also writes main (the epoch bump), and every batch takes
  `BEGIN IMMEDIATE`, which write-locks every attached member. Multi-writer
  CWAL needs both of those changed first (see "Prerequisites").
- **Fsyncs.** Writers on disjoint members sync in parallel. Within one
  transaction SQLite still syncs its members one after another, as today. The
  success path adds no fsync. Only failure paths (a failed commit, a dead
  writer's unpublished solo commit) add one, to truncate the WAL durably.

## 1. Established facts

### F1. Every bound store write also writes main

Component: Zova.

- `incrementBoundEpoch` (`src/database/bound_stores.zig:277-295`) runs
  `update _zova_bound_stores set <kind>_epoch = <kind>_epoch + 1` on main, then
  mirrors the value into the store's `_zova_meta`.
- Object, vector and graph writes call it inside their batch (`src/zova.zig`:
  objects around 255 and 2655-2832, vectors 2361-2496, graphs 1575-1852).
- `beginBatchMutation` (`src/zova.zig:3002-3010`) starts with
  `beginImmediate()`, which locks every attached database
  (`sqlite3BeginTransaction`, `sqlite3.c:131787`, emits `OP_Transaction` for
  each attached db unless the transaction is `DEFERRED`).
- Nothing else on the data path writes main:
  - `_zova_meta` in main changes only at create, migrate and CWAL enable;
  - vector maintenance triggers (`src/vector_maintenance.zig:32-66`) live in
    the vector store;
  - notifications write no tables;
  - trigram and extensions write only on explicit calls or install;
  - `vector_sql` and `graph_sql` are read-only eponymous virtual tables;
  - scratch tables are `TEMP`.
- KV always lives in main.

Consequence: under CWAL every bound write is a cross commit on main + store,
and every write transaction locks every member. Two writers never touch
disjoint member sets today.

Evidence: code reading (the lines above, re-checked for this note).

### F2. SQLite can write-lock only some attached members

Component: SQLite 3.53.4 (bundled), tested through Python's `sqlite3` linked
against 3.53.4.

- `BEGIN IMMEDIATE` (and `EXCLUSIVE`) write-locks main and every attached
  member.
- `BEGIN DEFERRED` followed by writes to members `a` and `b` write-locks only
  `a` and `b`; a second connection can write `c` at the same time.
- `UPDATE x.t SET x = x WHERE 0` takes member `x`'s WAL write lock without
  changing any data. A writer can use it to lock its declared write set up
  front, in slot order.
- Reading member `b`, letting another connection commit to `b`, then writing
  `b` fails with `SQLITE_BUSY_SNAPSHOT` ("database is locked"). The busy
  handler does not wait in that case.
- Reading member `c`, letting another connection commit to `c`, then writing
  only `a` commits fine. SQLite does not validate read-only members, which is
  what makes write skew possible across members.
- A write to a member that the transaction has not read yet waits in the busy
  handler for that member's write lock (measured 0.33 s wait, then success).

Evidence: experiments. `sqlite_locks.py` in this directory checks each
claim above; rerun on 2026-12-02 with Python 3.15.0 and SQLite 3.53.4, all six
pass. (The first scripts lived in a session scratchpad that was later
cleared; `sqlite_locks.py` replaces them.)

### F3. SQLite releases a member's write lock before CWAL closes the window

Component: SQLite and CWAL.

- `vdbeCommit` (`sqlite3.c:90793`) runs phase one for every member in turn:
  each member writes its frames, syncs its WAL, and publishes in its
  wal-index before the next member starts. So one transaction's member syncs
  are sequential.
- `pager_end_transaction` (`sqlite3.c:61783-61803`) calls
  `sqlite3WalEndWriteTransaction`, which drops that member's WAL write lock,
  **before** it sends `SQLITE_FCNTL_COMMIT_PHASETWO`. CWAL closes its
  publication window from that file control (`src/cwal/cwal.zig:1217-1224`,
  `commitPhaseTwo` at 2717).
- So between a member's lock release and the window close, another writer
  could take that member's write lock and commit while the first commit's
  window is still open.

Shipped CWAL is safe because `-cwal-writer` allows one writer. With several
writers, CWAL needs its own per-member reservation `R[m]`, taken before
SQLite's write lock and released only after the window closes. A CWAL-owned
fcntl byte lock can do that: SQLite never touches it, so it can stay held
until the transaction is durable and published. The model's `early-release`
mutation (release `R[m]` when SQLite does) shows what goes wrong without it.

Evidence: code reading of the SQLite lines above and of `cwal.zig`; model
mutation (see section 4).

## 2. The protocol (MW)

Terms:
- **Member**: main or a store file. **Write set**: members the transaction
  writes. **Read set**: members it reads.
- **Window**: per member, a flag that hides the member's newest commit from
  new readers, who use the header saved when the window opened.

Shared page (one, in shared memory), per member:
- `win[m]`: window open;
- `hdr[m]`: the wal-index header saved when the window opened;
- `ver[m]`: incremented when a window on `m` closes;
- `owner[m]`: the commit whose window is open on `m` (writer, transaction,
  write set, read and write set);
- `rown[m]`: read-intent entries of commits that read `m` without writing it;
- `fence`: members that no writer may commit to until recovery;
- `seq`: a seqlock counter. Page updates are serialised by a page lock.

Reservations: `R[m]`, a CWAL-owned shared/exclusive lock per member, separate
from SQLite's locks.

**Write transaction.**
1. Take reservations (by mode, below). Every acquisition runs the death check.
2. Take the snapshot, as a reader does.
3. Commit hook, under the page lock:
   - validate (by mode);
   - take a marker number from a global counter if the write set has two or
     more members (marker rows are written in the transaction, as today);
   - for each write member: open its window, save its header, set `owner`;
   - for each read-only member: add a read-intent entry;
   - `seq += 2`.
4. SQLite phase one, member by member: write frames, sync, publish.
5. After the last member's phase two: under the page lock, close each window,
   increment `ver[m]`, clear `owner` and read-intent entries, `seq += 2`.
6. Release every `R[m]`.

**Isolation modes.**
- `declared`: the caller declares read and write sets. Take `R[m]` shared for
  read members and exclusive for write members, in slot order, before the
  snapshot. This is strict two-phase locking at member granularity.
- `occ` (optimistic): no reservations before the snapshot.
  - At the first write to `m`, try `R[m]` exclusive. Abort if it is busy or
    `m` changed since the snapshot (`ver`, open window, frames).
  - At the commit hook, for every read-only member: abort if `ver` changed,
    a window is open, the member is fenced, or it has an owner; otherwise
    try `R[m]` shared (abort if busy) and hold it until the window closes.
  - An aborted transaction retries.

**Readers.** Copy the cut member by member (`hdr[m]` if its window is open,
the live header otherwise) and recheck `seq`; on change, retry. Then open
snapshots on each member; if a checkpoint passed the cut, retry.

**Death and failure.**
- A writer that acquires `R[m]` and finds `owner[m]` set, or (exclusive only)
  read-intent entries on `m`, knows those writers are gone: a live one would
  still hold `R[m]`.
  - A dead **solo** commit whose one member already published: finish it
    (close the window, `ver += 1`).
  - A dead solo commit that did not publish: discard its frames (durable WAL
    truncation) and clear its entries.
  - Anything else (a cross commit, or a commit found through a read-intent
    entry): fence its **whole footprint**, read and write members, and abort.
- A commit whose sync fails:
  - if any member already published: fence the footprint;
  - otherwise durably truncate its unpublished frames, clear its entries, and
    report the failure; if that truncation's own fsync fails, fence the
    footprint.
- Checkpoints skip members that are fenced or have an owner.
- Fences last until recovery (every handle closed).

**Recovery** (when every handle is gone):
- For every marker number on the members, newest first: the commit is torn if
  a member of its mask has an older last marker. Drop it from the members
  that hold it.
- Refuse if a torn commit was already checkpointed (cannot happen in the
  correct protocol; the model checks this).

The marker rule is `<`, not `!=`. A member whose last marker is newer than `n`
holds a later commit, which could only commit there after `n` was complete,
because a dead or failed commit fences its members.

## 3. Model

`prototypes/cwal-multiwriter/model.py`: breadth-first search over every
interleaving.

- Two writer handles, one reader handle.
- One writer kill, one crash of every handle, power loss (any unsynced WAL
  suffix lost).
- Writer reopen, idle-writer checkpoints, sync failure, and failure of the
  truncation after a sync failure.
- Transaction shapes are (read-only members, write members) pairs.

Checks after every transition:
- **ATOM**: a reader or a recovered state sees each transaction on all of its
  write members or none.
- **SER**: one serial order explains every committed transaction's reads,
  every member's frame order, every reader observation and every recovered
  state (each a prefix of the order), and respects real time.
- **DUR**: a transaction whose window closed survives a crash or power loss.
- **REC**: recovery is never refused.
- **LIVE**: a running commit is never taken for a dead one.

Scenarios (each sized to finish in about two minutes):

| Scenario | Members | Shapes | Transactions | Reads |
|---|---|---|---|---|
| `iso` | 3 | r[0]w[1], r[1]w[0], w[1,2] | 2 | 2 |
| `fault` | 3 | w[0,1], w[1,2], w[2] | 2 | 1 |
| `torn4` | 4 | w[0,1], w[2,3] | 2 | 1 |
| `solo` | 3 | w[0], w[1], w[2] | 2 | 1 |

- `torn4` lets two disjoint cross commits run and tear at the same crash.
- `solo3` (r[0]w[1], w[1], w[0]; 3 transactions; no power loss) exceeds the
  4M-state limit. One directed trace in it (`solo-discard.trace`) is replayed
  instead, for the one mutation the exhaustive scenarios cannot reach.

Run: `python3 prototypes/cwal-multiwriter/model.py` (every scenario, every
mode, every mutation), or for one run
`--mode occ --scenario iso --mutation no-read-intent --trace`.
`traces.sh` regenerates the counterexample traces in `traces/`.

## 4. Results

Full output: `prototypes/cwal-multiwriter/results.txt` (72 exhaustive runs
plus 2 replays, 4 at a time, about 25 minutes on 8 cores; Python 3).

**Correct modes: no violation.**

| Mode | `iso` | `fault` | `torn4` | `solo` |
|---|---|---|---|---|
| `declared` | 2,548,124 states | 1,521,415 | 1,601,917 | 917,131 |
| `occ` | 2,775,190 | 1,646,525 | 1,675,497 | 955,171 |

Plus the `solo-discard.trace` replay in `solo3`: no violation for `occ`.

**Unsafe modes and mutations: each one is caught.**

| Run | Removes | Caught in | Check |
|---|---|---|---|
| `si` | read validation | `iso` | SER (write skew) |
| `occ-nolock` | shared reservations on read-only members | `iso` | SER |
| `early-release` | holding `R[m]` until the window closes | all four | LIVE |
| `no-solo-window` | window and `seq` bumps for solo commits | `iso`, `solo` | SER |
| `single-newest-recovery` | checking every marker number | `torn4` | ATOM |
| `ne-rule` | the `<` recovery rule (uses `!=`) | `iso`, `fault`, `torn4` | ATOM |
| `no-death-check` | the death check | `iso`, `fault`, `torn4` | SER, REC |
| `no-death-fence` | fencing a dead commit | `iso`, `fault`, `torn4` | SER, REC |
| `no-fence-on-rollback` | fencing a failed, partly published commit | `iso`, `fault`, `torn4` | REC |
| `no-truncate-on-failure` | truncating a failed commit's frames | `iso`, `fault` | SER, ATOM |
| `no-solo-discard` | discarding a dead solo commit's frames | `solo3` replay | SER |
| `ckpt-ignores-fence` | the checkpoint fence check | `iso`, `fault`, `torn4` | REC |
| `no-read-intent` (occ and declared) | read-intent entries | `iso` | SER |
| `fence-wset-only` (occ and declared) | fencing read members | `iso` | SER |

Limits of this evidence:
- Small bounds: two writers, at most 3 transactions, one kill, one crash,
  three or four members. The writer protocol has no two-writer assumption,
  but more writers were not checked.
- `no-solo-discard` is shown by one directed trace, not an exhaustive search.
- The page lock is modeled as atomic. A writer dying while it holds the page
  lock is not modeled (see section 6).
- The model is not the implementation: it checks the protocol design only.

## 5. Counterexamples

Each counterexample below was found by the model. The protocol in section 2
includes the fix for each one. The full traces are in `traces/`
(regenerated by `traces.sh`).

### C1. Write skew under snapshot isolation (`si`)

Two transactions each read the member the other writes. SQLite does not
validate read-only members (F2), so both commit.

```
t1 r[0] w[1]: snapshot, R[m1] EX, hook, write m1
t2 r[1] w[0]: snapshot, R[m0] EX, hook, write m0
kill all, recover            -> both kept; t1 missed t2 and t2 missed t1
```

Fix: validate read members (`occ`) or lock them (`declared`).

### C2. Read-only anomaly with validation alone (`occ-nolock`)

Validation at the commit hook is not enough: a read member can change after
validation, while the reader's commit is still in flight.

```
t1 r[1] w[0]: snapshot, R[m0] EX, hook (m1 validated), write m0
t2 w[1,2]:    commits and closes
reader:       sees m0=[] m1=[2] m2=[2]   (t2 without t1)
kill all, recover -> t1 kept: t1 must precede t2 (it read m1 before t2),
                     but the reader saw t2 without t1
```

Fix: hold `R[m]` shared on each read-only member from the hook until the
window closes.

### C3. A crash brings back a commit that never finished

This is the mechanism behind most counterexamples. SQLite WAL recovery
accepts every frame sequence that ends in a commit frame with a valid
checksum. It doesn't know if the commit was synced, published or reported as
failed. A process crash keeps unsynced frames (the page cache survives). So
any commit whose frames reached a WAL can reappear at recovery, after later
commits that depended on its absence.

Variants:
- **Failed sync** (`no-truncate-on-failure`): t1 r[0] w[1] fails its sync and
  is reported as failed; t2 r[1] w[0] commits; a crash keeps both. Fix:
  durably truncate a failed commit's unpublished frames, or fence its
  footprint if that fails.
- **Failed sync, read set not fenced** (`fence-wset-only`): t1 r[1] w[0] fails
  its sync and its truncation; only m0 is fenced; t2 w[1,2] commits; a reader
  sees t2; a crash brings back t1, which read m1 before t2. Fix: fence the
  whole footprint, read members included.
- **Dead writer with a read set** (`no-read-intent`): t1 r[1] w[0] writes m0
  and is killed; its shared reservation on m1 dies with it; t2 w[1,2]
  commits; a crash brings back t1. Fix: the read-intent entry in `rown[m1]`
  outlives the writer, and an exclusive acquirer of m1 fences t1's footprint.
- **Dead solo commit** (`no-solo-discard`, replay): t1 r[0] w[1] writes m1 and
  is killed; t2 takes `R[m1]`, clears t1's entries without discarding its
  frames, and aborts; t3 commits on m0; a reader sees t3; a crash brings back
  t1, which read m0 before t3. Fix: discard the dead solo commit's frames
  durably.

### C4. Recovery checks only the newest marker (`single-newest-recovery`)

Shipped recovery assumes only the newest marker can be torn, because one
writer finishes each commit before starting the next. With several writers,
two disjoint cross commits can tear at the same crash:

```
t1 w[0,1]: hook, write m0          t2 w[2,3]: hook, write m2
kill all, recover -> t2 (newest) dropped, t1 kept on m0 only
```

Fix: check every marker number, newest first.

### C5. The `!=` recovery rule drops complete commits (`ne-rule`)

```
t1 w[0,1]: complete on m0 and m1
t2 w[0,1]: writes m0, crash
recover with "!=": t2 torn (m1 lacks 2), dropped from m0; then t1 is
                   torn because m0's last marker was 2, not 1
```

Fix: a member lacks commit n only when its last marker is **older** than n.
This is safe because a dead or failed commit's members are fenced, so nothing
commits after a torn commit on its members.

### C6. Death and failure without fencing

- `no-death-check`, `no-death-fence`: a dead cross commit's window is cleared
  and its members are reused; a later checkpoint copies its half into the
  database file, and recovery must refuse.
- `no-fence-on-rollback`: a commit that published m0 and then failed its sync
  on m1 is not fenced; m0 is checkpointed; recovery must refuse.
- `ckpt-ignores-fence`: the same, through a checkpoint of a fenced member.

### C7. Early release of the reservation (`early-release`)

SQLite drops a member's WAL write lock before CWAL sees phase two (F3). If
`R[m]` is released at that point too, the next writer takes `R[m]` while the
commit is still running, and the death check takes the running commit for a
dead one: it fences or finishes it. Without the death check, the second
writer would commit on m during the first commit's open window.

### C8. No window on solo commits (`no-solo-window`)

Readers copy member headers one by one.

```
reader copies m0 (empty)
t1 w[0]: publishes, closes
t2 w[1]: begins after t1 closed, publishes
reader copies m1, m2 -> sees t2 but not t1, though t1 finished first
```

Fix: solo commits open a window and move `seq` too, as shipped CWAL already
does (`startPublication`, `src/cwal/cwal.zig:2672`).

## 6. What is not solved, or not modeled

- **Fences last until recovery.** A fenced member refuses writers until
  every handle closes. A dead or failed commit can block its members (read
  members included) for a long time. Ending a fence without a full close
  would need a live recovery step. It is not designed here.
- **Fsyncs.**
  - Success path: no extra fsync. Markers are rows in the same commit, as
    today. Reservations and the page are locks and shared memory.
  - Failure paths: truncating a failed commit's frames, or a dead solo
    commit's frames, costs one fsync per member.
  - Parallelism: writers on disjoint members sync in parallel. One
    transaction's members still sync one after another (F3). Deferring those
    syncs to sync them in parallel inside the window may be possible, but was
    not studied.
- **Reader retries.** Every window open and close moves the global `seq`, so
  with several writers readers retry more often. Per-member counters could
  reduce that. They were not modeled.
- **The page lock.** The model treats each page update as atomic. A writer
  dying while it holds the page lock could leave the page half updated
  (`seq` odd). The real design needs a crash-safe page update, for example a
  version flip, or a rule for the next lock holder. Not modeled.
- **Writer death detection.** The model uses "I acquired `R[m]` and the page
  still has entries" as the proof of death. That needs `R[m]` held for the
  commit's whole life (C7). It also needs page entries to be cleared before
  `R[m]` is released on every normal path.
- **Deadlock.** `declared` takes reservations in slot order. `occ` only tries
  reservations and aborts on conflict. A blocking `occ` would need a
  deadlock rule. Abort-and-retry can starve a writer under contention.
- **Scale.** Two writers and four members at most, as said in section 4.

## 7. Prerequisites in Zova

Multi-writer CWAL gives nothing until the writes become disjoint (F1).

1. **Stop writing main on every store write.** Move the per-write epoch out
   of main, for example into the store only, or bump it only on bind, unbind
   and migrate. Under CWAL, cross-file atomicity already gives what the
   epoch check guards against in plain WAL. This changes the validation and
   repair paths that read the epoch, so it needs its own design.
2. **Lock only the write set.** Replace `BEGIN IMMEDIATE` in
   `beginBatchMutation` with `BEGIN DEFERRED`, then take `R[m]` and SQLite's
   write lock on each write member in slot order (F2: a no-op
   `UPDATE <schema>._zova_cwal_marker ... WHERE 0`).
3. **Know the read and write sets.** Each object, vector, graph and KV call
   knows its store. Raw SQL transactions don't. They would need `declared`
   sets, `occ`, or the whole set (today's behavior).
4. **Replace the single-writer lock** (`-cwal-writer`) with per-member
   reservations, and the recovery step with the all-markers rule.

## 8. Findings outside the research question

### P1. A failed solo commit in shipped CWAL comes back after a crash

Status: **confirmed and fixed** (2026-12-02, uncommitted at the time of
writing; see `prototypes/cwal/results/2026-12-02-p1-solo-discard/`).

- Component: Zova (CWAL, single writer; `src/cwal/cwal.zig`).
- Bug: a commit that writes one member and fails its WAL sync returns an
  error, but its frames stay in that member's WAL past the published end
  (`mxFrame`). If later commits write only other members and the process
  then crashes or loses power, SQLite's WAL recovery accepts those frames,
  behind commits that read their absence.
- Reproduction (`prototypes/cwal/repro_solo_sync_failure.py`, integrated
  hooks build): two members, `main.a` and `m1.b`, both 0; the application
  keeps `a + b <= 1`.
  - t1 reads `a = 0` and sets `b = 1`. Its commit-frame fsync on `s1.db-wal`
    fails (EIO, injected at the 4th WAL sync): `err`.
  - t2 reads `b = 0` and sets `a = 1`: `ok`. The writer now reads `1,0`.
  - SIGKILL, then reopen alone (recovery): `1,1`. Five runs out of five.
  - Control: failing the 3rd sync (t1's WAL header, before any frame is
    written) ends at `1,0`.
- Guarantee violated, not only an uncertain outcome: a failed commit may
  come back only where it serializes. t1 after t2 needs t1 to have read
  `a = 1`; t1 before t2 needs t2 to have read `b = 1`. Neither holds, so no
  serial order gives `a = 1, b = 1`, and no reader ever saw that state. This
  breaks the promise in `docs/concurrency.md` that one read transaction sees
  every member at one commit, across a crash. With a sticky disk failure
  (every later sync fails too) t1 and t2 both fail and both come back:
  the same state.
- Why plain SQLite differs: the next transaction on the same file writes from
  the published end and overwrites the frames. In a set, the next commits
  need not write that member.
- Cause: `rollbackHook` handled only cross commits (it marks the set broken).
  The writer-open discard (`discardUnpublished`) drops such frames, but only
  when a writer opens, not while the failing writer keeps committing.
- Fix (`src/cwal/cwal.zig`): for a failed single-member commit that wrote its
  commit frame, `rollbackHook` calls `discardFailedCommit`. Under each
  member's WAL write lock it truncates the WAL to its published end and
  fsyncs it (`truncateMembers`, shared with the open-time discard; fault tags
  `rollback-truncate`, `rollback-fsync`). If the truncation or its fsync
  fails, the set is marked broken: no later commit can depend on the failed
  commit's absence, and the failed commit may still come back after a crash
  as an uncertain outcome with nothing after it.
- Evidence:
  - torture section `solosync` (`prototypes/cwal/torture.py`): every failing
    WAL write and sync position of t1 and t2, three layouts (2 and 3
    members), crash, clean exit and power loss (16 seeds), plus a failed
    truncation or truncation fsync (one-shot, and sticky). Before the fix:
    5 of 24 groups fail (crash only; the first harness version). After:
    0 failures.
  - mutation `no-rollback-discard` (no truncation): 22 failing groups, all
    `a=1 b=1`, under crash and power loss.
  - mutation `no-rollback-broken` (a failed truncation is ignored): caught
    when the truncation fails (crash, power loss) and when only its fsync
    fails and power is lost (the cut bytes come back).
- Why earlier checks missed it: the torture `ioerr` oracle accepts a failed
  commit as present or absent, and its workload has no read on one member
  that decides a write on another. The single-writer model
  (`prototypes/cwal/model.py`) has sync failures but no reads in its
  transactions, so it cannot tell a serializable from a non-serializable
  revival. This model's `no-truncate-on-failure` counterexample (C3) is the
  same defect in the multi-writer protocol.

### P2. Published issues name the wrong store schemas

Status: **corrected** in #291, #295, #306 and #309 (2026-12-02).

- Component: Zova 2.0 issues.
- Bug: #291, #295, #306 and #309 named the default store schemas `objects`,
  `vectors`, `graphs`.
- Cause: the real names are `object_store`, `vector_store`, `graph_store`
  (`src/database/types.zig:91-95`, `StoreKind.schemaName` in
  `src/database/bound_stores.zig:39-45`; `vector_sql` and `graph_sql` use
  them, and `docs/storage-compatibility.md` lists them).
- Impact: an implementation that followed the issues would rename the
  attached schemas and break existing raw SQL.
- Fix: default stores keep their 1.x schema names; a named store becomes
  `<kind>_store_<name>` (for example `vector_store_images`), replacing the
  accepted `<kind>_<name>` form whose `<kind>` was the wrong plural (confirmed by the maintainer on 2026-12-02). #291,
  #295, #306 and #309 are edited. #299 (CLI command names) and #303
  (workload scenario names) use `objects`/`vectors` as names of other things
  and are correct.
- Evidence: code reading; issue bodies re-read after the edit.
