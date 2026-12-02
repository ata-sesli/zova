# Multi-writer CWAL: research findings

Status: research only. No production code or roadmap was changed for
multi-writer CWAL. This file (`prototypes/cwal-multiwriter/REPORT.md`) is the
retained copy; `README.md` beside it lists the artifacts, versions and
commands. Section 8 records two findings outside the research question: P1
(a shipped CWAL defect, since reproduced and fixed) and P2 (wrong schema
names in published 2.0 issues, corrected). Section 9 runs the same protocol
on real SQLite: separate processes, real files, kills, I/O failures and
simulated power loss.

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
- **It also holds on real SQLite.** A prototype runs the protocol on
  unmodified SQLite 3.53.4, with separate processes on real files (section
  9).
  - Clean in both correct modes under kills, I/O failures and simulated
    power loss. Every defect the model found is caught on real files too.
  - fsyncs per commit equal plain SQLite.
  - Four disjoint writers commit about 1.85x to 2.1x as fast as one writer
    at a time. That is what unrelated databases reach on the same disk.
  - It found two problems the model could not see. Both are fixed in the
    prototype (N1, N2). One limitation remains (N3).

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
  but more writers were not checked by the model (the real-SQLite prototype
  runs three writers and a reader: section 9).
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
  version flip, or a rule for the next lock holder. Not modeled. The
  real-SQLite prototype double-buffers the page and repairs an odd `seq`
  (section 9.4).
- **Writer death detection.** The model uses "I acquired `R[m]` and the page
  still has entries" as the proof of death. That needs `R[m]` held for the
  commit's whole life (C7). It also needs page entries to be cleared before
  `R[m]` is released on every normal path.
- **Deadlock.** `declared` takes reservations in slot order. `occ` only tries
  reservations and aborts on conflict. A blocking `occ` would need a
  deadlock rule. Abort-and-retry can starve a writer under contention.
- **Scale.** Two writers and four members at most in the model, as said in
  section 4. The real-SQLite prototype runs three writers and a reader on
  four members (section 9).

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

## 9. Real-SQLite prototype

Sections 2 to 6 check the protocol as a model. This section implements the
same protocol over real SQLite and real files. It runs it in separate
processes and checks what they observe under kills, I/O failures and
simulated power loss.

### 9.1 What was built

All of it is in this directory. None of it is Zova code.

- `src/mw.zig`, the engine. It runs inside each process:
  - a SQLite VFS shim named `mw`, layered over the default unix VFS;
  - the reservations, shared page, death check, fences and recovery of
    section 2;
  - fault injection, protocol pause and kill points, and the model's
    mutations.
- `src/main.zig`, the `mw` driver. It opens a set of members and runs
  transactions. Scripted mode (`exec`) is used by the directed scenarios and
  randomized mode (`work`) by stress. Each process logs every transaction's
  reads, writes and outcome, and every reader view.
- `mwtest.py`, the harness. It starts the processes, injects faults, and
  checks the logs and the recovered files. It uses the model's checks: ATOM,
  DUR, SER (no cycle in the serialization graph with real-time order), REC
  and LIVE.

SQLite is the bundled 3.53.4 amalgamation, unmodified. It is built with
`SQLITE_ENABLE_SNAPSHOT` (Zova builds with it too) and
`SQLITE_MAX_ATTACHED=31` (Zova uses 30).

A member is a plain SQLite file in WAL mode with `synchronous=FULL`. It has
a `kv` table, a `log` table and a one-row `cwal_marker` table. Every process
attaches every member to one connection.

**How the protocol maps onto SQLite.** Everything goes through public SQLite
interfaces:

| Protocol step | Real mechanism |
|---|---|
| Lock only the write set (prerequisite 2) | `BEGIN` (deferred). SQLite asks for a member's WAL write lock only when the transaction first writes that member. The VFS intercepts that `xShmLock` call and grants it only under `R[m]` exclusive (`gateWrite`). |
| `R[m]`, page lock, writer slots | OFD byte locks on `<m0>-mw-lock`. They are released by the kernel when a process dies, which the death check relies on (`F_OFD_GETLK`). |
| Shared page | `<m0>-mw-page`, `mmap`ed. Updates use a seqlock and a double buffer (see 9.4). |
| Snapshot at the cut | The reader copies the headers (from `hdr[m]` if the window is open), then `sqlite3_snapshot_open` on each member before its first read. It retries if a checkpoint passed the cut. |
| Commit hook | `sqlite3_commit_hook`: validate, open windows, record read intent. |
| Window close after the last member publishes | The first `SQLITE_FCNTL_COMMIT_PHASETWO` on a member's database file. SQLite sends it only after every member's WAL commit has been written and synced. |
| Failed commit | `sqlite3_rollback_hook` after the hook ran: fence if some member already published, otherwise durably truncate the unpublished frames. |
| Markers | For two or more written members, the driver takes `n` from the page counter after the transaction's writes, and then sets `cwal_marker` to `(n, write mask)` in each written member before `COMMIT`. |
| Checkpoint | `PRAGMA <m>.wal_checkpoint(PASSIVE)` by an idle writer under `R[m]` exclusive. The VFS refuses SQLite's checkpoint lock everywhere else, so SQLite's automatic checkpoint never runs. |
| Recovery | Run under exclusive `-mw-alive` and the gate by the first handle alone. It reads each member's last marker, applies the `<` rule, and durably truncates each torn member's WAL at the start of its last commit. It refuses if those frames were already checkpointed. Then it deletes the `-shm` files. |
| Single-process exclusivity | The VFS refuses an `EXCLUSIVE` lock on a member's database file. |

**Prerequisites, applied locally.** Section 7 lists four prerequisites. The
prototype applies them as follows:

1. No per-write epoch on main. Members are independent files, and main
   (member 0) is written only by transactions that include it.
2. Only the write set is locked, as in the table above.
3. The read and write sets come from the caller (`declared`) or from what
   the transaction touched (`occ`).
4. Per-member reservations replace the single writer lock, and recovery uses
   the all-markers rule.

### 9.2 How it is tested

- **Directed scenarios** (`mwtest.py directed`). Each counterexample of
  section 5 is replayed with real processes. Pause points (`MW_PAUSE`) and
  kill points (`MW_KILL`) fix the interleaving, and `CWAL_FAIL_*` fails the
  chosen sync or truncation. Each scenario runs in both correct modes, which
  must pass, and with its mutation, which must be caught. Two scenarios are
  new: `markers` (a cross commit torn by a kill needs markers) and C10
  (below).
- **Randomized stress** (`stress`, `matrix`). Each round runs 3 writers and
  1 reader for 200 random transactions on 4 members. Transactions read and
  write random members, and idle writers checkpoint. Each round has one fault:
  - none;
  - kill one process at a random time;
  - kill all processes;
  - power loss;
  - power loss at a protocol point;
  - a failed sync;
  - a failed sync and a failed truncation;
  - a kill at a protocol point.

  The next round reopens the same files, so it starts with recovery.
- **Power loss** is simulated, not real. Every database and WAL write goes to
  the file at once. Its pre-image goes first to a per-file undo journal
  (`<file>-mw-undo`), which every process shares under `flock`. A successful
  fsync of the file by any process empties that file's journal. After every
  process of the round has died, `mw plapply` replays each journal in
  reverse. Each unsynced write is kept, lost, torn to a prefix, or lost
  sector by sector (512 bytes). An unsynced truncation is undone with
  probability one half. File creation and deletion count as durable.
- **fsyncs** (`fsyncs`). Counts real fsyncs per commit for 1, 2 and 3
  written members, against plain SQLite in the same VFS with the same rows.
- **Throughput** (`throughput`). Measures disjoint writers on a real disk.

### 9.3 Results

All runs below use the final source. The correctness runs use tmpfs; the
throughput run uses btrfs on a SATA SSD. Raw output, commands and
environment: `results/2026-12-02-real-sqlite/`.

**Directed: every scenario passes in both correct modes, and every mutation
is caught.**

| Scenario | Defect run | How it was caught |
|---|---|---|
| C1 write skew | `si` | SER cycle t2 → t1 → t2 |
| C2 read-only anomaly | `occ_nolock` | SER cycle through the reader's view |
| C3 failed sync | `no-truncate-on-failure` | SER cycle (the failed commit came back) |
| C3 read set not fenced | `fence-wset-only` | SER cycle through the reader's view |
| C3 dead writer's read set | `no-read-intent` | SER cycle through the reader's view |
| C3 dead solo commit | `no-solo-discard` | SER cycle through the reader's view |
| C4 two torn commits | `single-newest-recovery` | ATOM: t1 on m0 only |
| C5 `!=` recovery rule | `ne-rule` | ATOM: t1 on m0 only |
| C6 death without fence | `no-death-fence`, `no-death-check` | REC: torn commit already checkpointed; DUR |
| C6 failure without fence | `no-fence-on-rollback`, `ckpt-ignores-fence` | REC: torn commit already checkpointed; DUR |
| C7 early release | `early-release` | LIVE: a live commit's `R[m]` was free |
| C8 no solo window | `no-solo-window` | SER cycle through the reader's view |
| `markers` | `no-markers` | ATOM: t1 on m0 only |
| C10 fenced wal-index rebuild | `no-fenced-rebuild` | REC: the new process cannot open (`SQLITE_PROTOCOL`) |

55 runs: each scenario clean in `declared` and `occ`, and each defect caught
in both modes where it applies (`si`, `occ_nolock` and `no-death-check` are
single runs; `markers` runs its mutation in `occ`). About 25 seconds, 20 of
them in the two C10 mutation runs, which wait for SQLite to give up.

**Randomized stress:** `matrix --seeds 10 --rounds 12 --txns 200`. Each seed
has 12 rounds, each with a random fault.

| Mode | Seeds with a violation | Expected | Time |
|---|---|---|---|
| `declared` | 0 of 10 | clean | 227 s |
| `occ` | 0 of 10 | clean | 219 s |
| `si` | 10 of 10 | caught | 235 s |
| `occ_nolock` | 7 of 10 | caught | 228 s |

An earlier 6-seed matrix, run before the N2 fix (9.4), failed seed 3 in
both `declared` and `occ`: a process could not open the set. That was its
only correct-mode failure.

**Power loss:** `stress --faults powerloss,powerloss-at-point --seeds 8
--rounds 6 --txns 200`, for each run below. Every round ends in a power cut. 28 of the 48 cuts per configuration come
at a protocol point (in the hook, between members' syncs, at phase two,
inside the page lock, and so on), and the rest at a random time.

| Run | Seeds with a violation | Commits in the final state (cross-member) | Unsynced writes lost or torn | Torn commits dropped by recovery |
|---|---|---|---|---|
| `declared` | 0 of 8 | 12,700 (3,564) | 49 | 2 |
| `occ` | 0 of 8 | 14,302 (2,926) | 20 | 2 |
| `occ`, `no-markers` | 2 of 8 (ATOM) | | | |
| `occ`, `ne-rule` | 8 of 8 (REC, DUR) | | | |

Few writes are lost, because with `synchronous=FULL` every commit syncs
its WAL before it returns. Only the in-flight commit and checkpoint writes
are exposed. Random power loss did not catch `single-newest-recovery` or
`no-solo-discard`; their directed scenarios (C4, C3) do.

**fsyncs per commit**, from 50 commits each:

| Members written | Plain SQLite | `declared` | `occ` |
|---|---|---|---|
| 1 | 1.00 | 1.00 | 1.00 |
| 2 | 2.00 | 2.00 | 2.00 |
| 3 | 3.00 | 3.00 | 3.00 |

Plain SQLite is the same driver with no protocol (`mw plain`): one
connection through the same VFS, `synchronous=FULL`, and the same rows,
marker rows included. The protocol's reservations, page and hooks add no
fsync. Members still sync one after another within one commit (F3).

**Throughput.** Each writer commits only to its own member: one row per
transaction, so every commit waits for one WAL fsync. `global` is the same
workload with every writer reserving every member, so the whole set has one
writer at a time.

Each writer runs 300 commits. The table shows the median of 3 runs, in
total commits per second (the 3 runs in brackets). Every run had 1.00 fsync
per commit and no busy retries.

| Writers | `global` (one writer at a time) | `declared` | `occ` | Independent databases |
|---|---|---|---|---|
| 1 | 195 [192, 195, 199] | 201 [195, 201, 205] | 181 [174, 181, 202] | 193 [173, 193, 200] |
| 2 | 195 [189, 195, 206] | 230 [230, 230, 251] | 226 [220, 226, 228] | 221 [211, 221, 221] |
| 4 | 203 [202, 203, 207] | 370 [326, 370, 398] | 377 [357, 377, 393] | 300 [259, 300, 346] |

- `global` stays at one writer's rate, as a set-wide writer lock would.
- Disjoint writers scale with the number of writers: 1.85x at 4 writers in
  `declared`, 2.1x in `occ`.
- "Independent databases" is the ceiling of this disk without the
  protocol. Each process runs `mw plain --members 1 --txns 300` on its own
  unrelated one-file database, seeded with `mw seed`;
  `bench-independent.sh` starts them together, as `throughput` does. MW's disjoint writers match or
  exceed it, so the protocol does not serialize their fsyncs. The limit is the device and the file system.
- Variance is high on this SATA SSD, so these runs show the scaling shape,
  not exact rates. A faster device (NVMe), or a file system that handles
  parallel fsyncs better, was not tested.
- Wall time includes process start and open. The working directory was
  `notes/mw-bench-tmp`, deleted afterwards.

### 9.4 Findings from the prototype

#### N1. The single-writer power-loss model is unsound with several processes

Status: **test model replaced**. It is not a protocol defect.

- Component: CWAL fault injection (`src/cwal/cwal.zig`, copied into the
  prototype first).
- Bug: under that power-loss model, correct runs reported lost acknowledged
  commits, torn cross commits and SQLite integrity errors.
- Cause: the model keeps each process's unsynced writes in that process's
  memory and drops them at the crash. That works for one process, not for
  several:
  - One process's checkpoint can copy frames another process wrote into the
    database file.
  - A checkpoint syncs the database file only when it copies every frame.
    In `walCheckpoint` (`sqlite3.c:69846`), the database truncate and sync
    run only when `mxSafeFrame` reaches `mxFrame`. A partial checkpoint
    writes database pages and advances `nBackfill` with no database sync.
  - The checkpoint's unsynced database writes then live in the
    checkpointing process's private overlay, and other processes cannot
    see them. Dropping that overlay at the crash produces states that real
    power loss cannot.
- Impact: test evidence only; no SQLite or protocol behavior changes. Not
  checked: whether shipped CWAL's own fault tests can run into this. That
  needs a checkpoint in one process of frames another process wrote, under
  that power-loss model.
- Fix: the shared undo journal of 9.2. Writes reach the file, so every
  process sees them; only unsynced pre-images are kept for the power cut.
- Evidence: the stress failures went away with the journal. Correct modes
  are clean (9.3), and `no-markers` and `ne-rule` are still caught under
  power loss.

#### N2. A fenced member whose `-shm` is gone cannot be opened

Status: **fixed in the prototype**. Directed scenario C10.

- Component: prototype protocol (the section 2 rule "fences last until
  recovery").
- Bug: a process that opened while a dead commit's members were fenced got
  `SQLITE_PROTOCOL` after about 10 seconds, and could not open the set.
- Cause: when no process has a member's `-shm` open, SQLite rebuilds the
  wal-index on first access, and the rebuild takes the WAL write lock. The
  VFS granted that lock only under `R[m]` exclusive, and `R[m]` refuses a
  fenced member. SQLite retried until it gave up.
- Impact: the protocol's own fence blocked the recovery it waits for. Every
  other process had exited, so the new process was the one that should
  recover.
- Fix: outside a transaction, take `R[m]` exclusive for the rebuild even
  when `m` is fenced. The rebuild only reads the WAL and writes `-shm`. The
  fence still keeps every writer and checkpointer off `m`, and the dead
  commit's windows stay open.
- Evidence: matrix seed 3 failed this way in `declared` and `occ` before the
  fix. C10 reproduces it; with the fix it passes, and the mutation
  `no-fenced-rebuild` brings the failure back.

#### N3. A wal-index rebuild under a shared reservation is refused

Status: **fixed in the prototype** (section 10.3).

- Component: prototype protocol.
- Bug: a transaction holding `R[m]` shared that needs a wal-index rebuild of
  `m` fails with `SQLITE_PROTOCOL`, after SQLite's retries.
- Cause: the rebuild needs `R[m]` exclusive, and the transaction itself
  holds `R[m]` shared. This happens for a `declared` read member, or an
  `occ` read-only member from the commit hook onward. Upgrading the lock
  could deadlock with another holder.
- Impact: one transaction fails, and the caller retries it. It needs a lost
  wal-index, which happens only when every handle that had `m`'s `-shm`
  open has died. No such failure appeared in the stress runs.
- Fix: let a reader-only rebuild run under the page lock instead of
  `R[m]`, or retry the transaction after the rebuild. Not designed.
- Evidence: code reading only at the time of section 9. Section 10.3
  reproduces it with the `no-rebuild-restart` mutation and tests the fix.

The page crash-safety item of section 6 is handled. The shared page is
double-buffered. A holder that dies inside `pageLock` leaves `seq` odd, and
the next holder repairs it from the other buffer. The `page` kill point
tests this in the stress matrix.

### 9.5 Against the six objectives

| Objective | Evidence on real SQLite |
|---|---|
| Unmodified SQLite | The vendored 3.53.4 is unmodified. The engine uses only the VFS, hooks, `sqlite3_snapshot_open`, `SQLITE_FCNTL_COMMIT_PHASETWO` and pragmas. |
| Cross-file crash atomicity | ATOM is clean under kills, kills at protocol points, failed syncs and power loss. `no-markers`, `single-newest-recovery` and `ne-rule` are caught. |
| Consistent reader snapshots | Readers are checked in the serialization graph (SER) and for partial views (ATOM). The C2 and C8 defects are caught. |
| Strict serializability | SER is clean for `declared` and `occ`. `si` (write skew) and `occ_nolock` (read-only anomaly) are caught by both directed and randomized runs. |
| Concurrent durability for disjoint writers | With 4 disjoint writers, 1.85x (`declared`) to 2.1x (`occ`) the single-writer rate. That matches unrelated databases on the same disk, which sets the limit (9.3). |
| No extra success-path fsyncs | fsyncs per commit equal plain SQLite for 1, 2 and 3 written members (9.3). Extra fsyncs occur only on failure paths (truncating a failed or dead commit's frames). |

### 9.6 Limits of this evidence

- Power loss is simulated at the level of `write`, `ftruncate` and `fsync`.
  The model does not cover file system metadata, directory entries, a disk
  that reorders or lies about flushes, or a real power cut.
- The checks use what processes logged before they died. A transaction
  killed before it logged its writes is checked through the final state
  only.
- Linux only (OFD locks, `flock`, `mmap`), one host, tmpfs for correctness.
  Memory-mapped I/O (`mmap_size`) is off, as in SQLite's default.
- Randomized stress covers what its seeds reach. Two mutations,
  `single-newest-recovery` and `no-solo-discard`, were caught only by their
  directed scenarios.
- No Zova code path is exercised. There are no stores, epochs, objects or
  vectors, and Zova's batch, statement-cache and transaction APIs are not
  used.
- Busy handling: writers retry `Busy` and `Conflict` after a short random
  sleep. Fairness and starvation were not measured.

## 10. Mixed strategies, wal-index rebuild (N3) and the 2.0 sizes

Issue #312 (MW-1). D18 chooses the strategy for each transaction: declared
locking when its whole read and write footprint is known at begin, OCC
otherwise. Section 9 ran each strategy alone: every process, and so every
writer in a run, used one mode. This section runs both strategies side by
side in one set. It also fixes N3 (9.4) and raises the prototype to the 2.0
sizes: 31 members (30 stores plus main) and 64 writable handles (D20).

**Outcome: go for D18's automatic mixed selection.** Every run in 10.4
passes, and every mutation is caught. This qualifies the protocol in the
prototype, not Zova: production qualification is #316.

### 10.1 What changed

All in `src/mw.zig`, `src/main.zig`, `mwtest.py` and `model.py`. No Zova
code, no vendored SQLite and no generated source changed.

- **Strategy per transaction.** `beginAs(tid, r, w, strategy)` fixes the
  strategy at begin; `begin` uses the handle's default. The hook, the
  footprint gate and the fence checks read the transaction's strategy
  instead of the handle's. `work --mode mixed` chooses declared or OCC at
  random for each transaction and logs it with the transaction.
- **Sizes.** `max_members` is 31 and `max_writers` 64. The shared page holds
  two copies of 3,792 bytes of data, 7,616 bytes in all, within its 8,192
  bytes. Member masks stay 32-bit; writer slots are lock bytes and page
  entries, not a mask.
- **N3 fix** (10.3).
- **Mutations.** Four new ones, each of which must be caught:
  - `declared-no-read-reservation`: a declared transaction skips `R[m]`
    shared on the members it only reads;
  - `occ-no-read-validation`: OCC skips validating its read-only members at
    the hook, but still takes `R[m]` shared;
  - `no-footprint-gate`: a declared transaction may write a member outside
    its declared write set;
  - `no-rebuild-restart`: begin does not rebuild and restart (N3 as in
    section 9).
- **Model.** `--mode mixed` gives writer 0 the declared strategy and writer
  1 OCC; `mixed-r` swaps them. A free choice for each transaction exceeds
  the model's state limit of 4 million states. `--only-mixed` runs the
  mixed jobs.

### 10.2 Why mixing should be safe, and what the tests aim at

Both strategies use the same reservations `R[m]`, version counters, windows
and markers. Declared takes `R[m]` shared and exclusive in slot order before
its snapshot, and waits. OCC try-locks exclusive at its first write and
validates and takes shared at the hook, never waiting while it holds a
reservation. Each committed transaction holds its whole footprint at one
point, and its reads equal the state at that point, so conflicting
transactions are ordered by those points. Only declared transactions wait,
always in slot order, so there is no deadlock.

The directed cases X1-X6 test the boundaries of that argument:

| Case | Interleaving | Defect run | How the defect was caught |
|---|---|---|---|
| X1 | Declared writes `x` while OCC reads `x` | `occ-no-read-validation` | SER cycle t1 → t2 → t1 |
| X2a | OCC writes `x` while declared reads `x` | `declared-no-read-reservation` | SER cycle through the reader's view |
| X2b | Declared waits for `R[x]` shared behind OCC's exclusive | | |
| X3a, X3b | Write-write conflict on `x`, declared first and OCC first | | |
| X3c | OCC takes `R[x]` after a declared commit that followed OCC's snapshot | | |
| X4a | Declared waits behind an OCC holder that is killed | | |
| X4b | OCC is killed at its hook while declared reads its member | | |
| X5 | Declared touches an undeclared member: refused | `no-footprint-gate` | SER cycle through the reader's view |
| X6 | OCC writes `x` while two declared workers hold `R[x]` shared for 10 ms each | | |

### 10.3 N3: wal-index rebuild under a shared reservation

Section 9.4 left N3 open: a transaction holding `R[m]` shared that needs a
wal-index rebuild of `m` failed with `SQLITE_PROTOCOL` after SQLite's
retries (about 10 s). The fix:

- Only a holder of `R[m]` exclusive updates the wal-index header. So an
  invalid header is definitive when the transaction holds `R[m]`, or when
  `R[m]` exclusive can be taken at once. The engine checks the header as
  SQLite does (both copies equal, initialised, checksum valid).
- A declared begin opens its snapshot on every footprint member before it
  returns.
- When a member needs a rebuild under a held shared reservation, the VFS
  refuses SQLite's write lock with `SQLITE_BUSY_RECOVERY`. SQLite returns
  that at once instead of retrying. The transaction fails with `Rebuild`.
- Begin then releases every reservation, rebuilds the member outside any
  transaction under `R[m]` exclusive (the N2 path), and starts again, at
  most 8 times. A rollback of an OCC transaction that hit the refusal also
  rebuilds before returning, so the caller's retry starts clean.

Tests:
- **(a), every handle with the `-shm` open died.** A handle that is
  already open cannot see this case: it maps every member's `-shm` and holds
  SQLite's DMS lock. It is tested two ways. N3a1: a new handle opens after
  all others were killed and reads `m` in a declared transaction. N3a2: the
  wal-index header is zeroed under a live idle handle, and then a declared
  transaction, an OCC transaction and a reader each read `m`.
- **(b), a writer killed between the two header copies.** The new kill
  point `hdr-m{m}` fires in SQLite's `walIndexWriteHdr` barrier, between
  copy 1 and copy 0. In N3b a writer (OCC in one run, declared in the
  other) is killed there during a solo commit on `m`. The test checks that
  the header is torn, then that a declared transaction reads `m`, sees the
  killed writer's commit, and commits.
- `no-rebuild-restart` brings the section-9 failure back in N3a2 and N3b
  (both strategies).

The restart path also ran in the randomized runs: 3 restarts in the mixed
matrix, in the three seeds that had a kill at `hdr-m0`.

### 10.4 Results

The correctness runs use tmpfs. One pinned `ReleaseSafe` binary ran
everything (hash in `environment.txt`). Raw output, commands and
environment: `results/2026-12-02-mixed/`.

| Run | Result | Pass rule |
|---|---|---|
| Directed: C1-C10 in declared and OCC, X1-X6, N3 (a) and (b), each with its mutation | 75 of 75 as expected, 27 s | each expected outcome; each mutation caught |
| Mixed matrix: 3 writers and 1 reader, 4 members, all fault kinds, 10 seeds × 12 rounds × 200 transactions | 0 of 10 seeds with a violation | 0 |
| Single-strategy matrix on the new layout (`declared`, `occ`, `si`, `occ_nolock`) | `declared`, `occ` 0 of 10; `si` caught 10 of 10, `occ_nolock` 4 of 10 | correct modes clean; unsafe ones caught |
| Mixed power loss, 8 seeds × 6 rounds | 0 of 8; `no-markers` caught 3 of 8 (ATOM), `ne-rule` 8 of 8 (REC, DUR) | 0; mutations caught |
| 31 members, mixed, 4 writers, 5 seeds × 6 rounds | 0 of 5 | 0 |
| 64 writable handles (8 active, 56 idle), 4 members, 5 seeds × 6 rounds | 0 of 5 | 0 |
| The same with 31 members | 0 of 5 | 0 |
| `slots`: 64 writable handles, then a 65th | 64 open; the 65th gets `Busy` (4 and 31 members) | refused |
| Model, mixed and mixed-r, iso, fault, torn4, solo | clean; each of 6 mutations caught | clean; caught |
| fsyncs per commit, 1, 2, 3 written members | 1.00 / 2.00 / 3.00, equal to plain SQLite | unchanged |

The matrix faults over its 120 rounds: 17 kill-all, 15 kill at a protocol
point, 13 kill-one, 14 none, 15 power loss, 13 power loss at a protocol
point, 15 failed sync with a failed truncation, and 18 failed syncs.

**Randomized totals** (all seeds of each run). Commits are those in the
final state; worker commits are those each worker reported, by strategy.
Aborts count every failed attempt, which the worker retries.

| Run | Commits (cross-member) | Reader views | Worker commits declared / OCC | Aborts declared / OCC | Killed processes |
|---|---|---|---|---|---|
| Mixed matrix | 49,074 (11,135) | 95,648 | 30,403 / 14,043 | 27,837 / 44,318 | 135 |
| Mixed power loss | 12,777 (3,158) | 32,158 | 6,255 / 2,345 | 0 / 3,924 | 144 |
| 31 members | 17,790 (5,390) | 6,168 | 9,362 / 7,047 | 6,017 / 8,377 | 38 |
| 64 handles, 4 members | 28,089 (6,786) | 20,267 | 19,143 / 4,361 | 12,293 / 27,158 | 106 |
| 64 handles, 31 members | 34,402 (9,948) | 4,041 | 18,657 / 11,400 | 8,894 / 16,238 | 73 |

**Model** (`model-mixed.txt`, 56 runs, 18.6 minutes at 2 jobs). The clean
mixed runs explore 2,663,931 (iso), 1,584,992 (fault), 1,639,113 (torn4)
and 936,475 (solo) states in either assignment. The mutations are caught as:

| Mutation | Check that catches it | Scenarios |
|---|---|---|
| `occ-no-read-validation` | SER: write skew between the declared and the OCC writer | iso |
| `declared-no-read-reservation` | LIVE: the declared writer's read-intent entry exists without `R[m]` shared, so another writer takes a live commit for a dead one | iso |
| `no-read-intent` | SER | iso |
| `early-release` | LIVE | all four |
| `ne-rule` | ATOM | iso, fault, torn4 |
| `no-death-fence` | SER, REC | iso, fault, torn4 |

`no-footprint-gate` and `no-rebuild-restart` have no model counterpart: a
model transaction touches only its declared members, and the model has no
wal-index. The real-SQLite runs above catch both. The single-strategy model
runs reproduce section 3's state counts exactly (`model-regression.txt`).

**Throughput** was not rerun: the strategy choice adds no work on the commit
path, and fsyncs per commit are unchanged.

### 10.5 Observations for the implementation

These are not failures, but #314 and #315 should account for them.

- **OCC loses to declared under contention.** In the mixed matrix, each
  strategy ran about half the transactions, but declared committed 30,403
  and OCC 14,043. In X6, OCC needed 4,496 aborted attempts (4,494 `Busy`) to
  make 40 commits while two declared workers held `R[x]` shared for 10 ms
  each. OCC never waits, so a long-running declared reader can starve it.
  #315's retry policy needs backoff, and possibly a switch to the declared
  strategy after repeated conflicts when the footprint is known by then.
- **Fences outlive idle handles.** A fence lasts until recovery, and
  recovery runs only when the first handle opens the set. With 56 idle
  handles open, a fence from a dead or failed commit stays in place until
  every handle has closed. Workers stop after 200 consecutive `Fenced`
  aborts: 32 such exits in each 64-handle run. #314 needs a way to recover
  a fenced member while other handles stay open, or must document that a
  fence holds until all handles close.
- **N3's restart is bounded.** Begin gives up after 8 rebuild restarts and
  returns `Rebuild`. No run came close; Zova's mapping of that status
  belongs to #315's status work.

### 10.6 Limits of this evidence

Section 9.6 applies unchanged: simulated power loss, Linux only (OFD locks,
`flock`), one host, tmpfs, and no Zova code path. In addition:

- The model fixes one strategy for each writer, in both assignments, and
  does not let one writer change strategy between transactions. The
  real-SQLite runs do.
- The 64-handle runs keep 56 handles idle: open, holding a writer slot, but
  not running transactions. Activity with more than 8 concurrent writers
  was not tested.
- In the model, `declared-no-read-reservation` is caught by the LIVE check,
  not by an anomaly; the real-SQLite run X2a catches it as an SER cycle.
