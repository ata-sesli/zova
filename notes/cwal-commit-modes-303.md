# #303: CWAL against plain WAL

Status, 2026-12-04: the causes found in the baseline (below, measured before
#314) are fixed on top of `main` at `735ce61` (#314's multi-writer engine).
The matrix ran again with `--compare` against the baseline; see
"After the fixes". The baseline sections are kept as they were measured.

## Baseline: how it was measured

- Source: `main` at `4346e21`, plus the uncommitted harness:
  - `bench/commit_modes.zig`;
  - `bench/commit_modes_syncs.c`;
  - the `build-commit-modes` step in `build.zig`;
  - `scripts/bench-commit-modes.sh`;
  - `scripts/analyze-commit-modes-303.py`.
- Command:
  `REPS=5 SECONDS_PER_POINT=3 scripts/bench-commit-modes.sh OUT btrfs=DIR tmpfs=DIR`
  (ReleaseFast).
- Each point runs in its own process, on a fresh copy of a prepared set. Each
  rep alternates which protocol runs first.
- Matrix:
  - 27 points × 2 protocols × 5 reps;
  - recovery for 0, 3, 8 and 30 stores, 3 reps each;
  - on btrfs (`~/.cache`) and tmpfs (`/tmp`).
- Totals: 588 runs, none failed, 30 minutes (22:03–22:33).
- During the run, #314's torture runs were paused. The load averaged 1.66
  (1.28–1.94), mostly the benchmark's own reader threads.
- Host: Linux 7.2.15 x86-64, 8 threads.
- Raw output: `~/.cache/zova-303-runs/2026-12-03-baseline-4346e21/`. That folder
  holds:
  - `results.txt` and `recovery.txt`;
  - `summary.md`;
  - `run.log` and `load.log`;
  - `source.txt`.
- How the two protocols were set up:
  - Plain WAL: each member is switched with `pragma <schema>.journal_mode=wal`.
    `setCommitProtocol(.plain_wal)` doesn't switch a fresh rollback-journal
    set, until #293.
  - CWAL: `setCommitProtocol(.cwal)`.
  - Both use `synchronous=FULL`.

## D3 gates

28 checks fail. Ratios are CWAL / plain WAL, medians of 5 reps.

| Gate | Result |
|---|---|
| Commit p50 and throughput, single main and 2–4 member cross-file commits | pass on both filesystems |
| Equal fsyncs per cross-file commit | pass everywhere |
| Single-store writes | CWAL 1 fsync, plain WAL 2 (Design A); about 2× faster on btrfs |
| One-member set, commit p50 | pass: 94% btrfs, 104% tmpfs |
| One-member set, open time | **FAIL**: 454–517% btrfs, 164–165% tmpfs |
| `batch-all` at 8 and 30 stores | **FAIL**: p50 126–207%, throughput 48–83% (also tmpfs `batch-4` at 3 stores: 112% and 89%) |
| `cross-all` at 30 stores | **FAIL**: tmpfs p50 152%, throughput 65%; btrfs throughput 87%; tmpfs at 8 stores 112% and 86% |
| Read p99 with concurrent readers | **FAIL**: 142–176% (tmpfs at 2, 8 and 16 readers; btrfs at 16) |
| One long reader | **FAIL**: peak WAL 128% btrfs, 553% tmpfs; tmpfs commit p50 199%, read p99 242% |
| Recovery open (reported, not gated) | 2.5× at one member, 4.6× at 30 stores (btrfs 298 against 64 ms) |

Not covered:
- ext4 and XFS, which need root to mount;
- ARM64 and macOS, which need CI;
- `synchronous=NORMAL`, which CWAL refuses.

## Causes

The causes were found with stack samples (`eu-stack`), an `LD_PRELOAD`
syscall counter and code reading. None of these depends on the machine's
load.

### 1. Marker rows rewritten on every savepoint release: `batch-all`, `cross-all`

`Database.releaseSavepoint` goes through `execCommitting` → the coordinator's
`prepareCommit` → `Conn.writeMarkers`. Once a transaction holds write locks on
two members, every inner `RELEASE` runs one `update <schema>._zova_cwal_marker` per
touched member, not only the release or commit that ends the transaction.

- A 1,000-write `batch-all` over 31 members therefore runs tens of thousands
  of extra UPDATEs.
- A 31-member `cross-all` runs 1 + 2 + … + 31 ≈ 500 marker UPDATEs where 31
  would do.
- Profile of 30-store `batch-all` on tmpfs: 24 of 50 samples are in
  `releaseSavepoint` → `prepareCommit`. Under plain WAL that path doesn't
  exist.

The `cross-all` share is inferred from the code, not profiled separately.

Fix:
- Write markers only on the release or commit that ends the transaction. The
  coordinator already intercepts `savepoint`, so it can track the depth.
- Since #313 (PR #330), every store-view call is a savepoint, which makes this
  cost larger.

### 2. Work for every statement outside a transaction: open time

Syscalls per open, counted over 21 opens on tmpfs (writer and read-only opens
counted separately):

| Stores | CWAL writer fcntl | plain writer fcntl | CWAL read-only fcntl | plain read-only fcntl |
|---:|---:|---:|---:|---:|
| 0 | 281 | 228 | 248 | 225 |
| 3 | 1,510 | 346 | 2,056 | 340 |
| 30 | 48,553 | 2,830 | 84,010 | 2,797 |

The cost grows with the square of the store count, for two reasons:
- **Writer:** `Statement.step` calls the coordinator's `begin_statement_write`
  before every non-query statement outside a transaction (`isQuery` treats
  only `select`, `with` and `values` as queries, so pragmas count). That runs
  `Conn.autoCheckpoint`, which:
  - releases the guard;
  - checks every member's WAL;
  - takes guard snapshots on every member again.
- **Read-only handle:** every query outside a transaction runs
  `beginStatementRead` → `beginSnapshotRead` → `pinMembers`. That pins every
  member, with one `select count(*) from <schema>.sqlite_schema` each, parsed
  again every time.

Zova's open validation (`validateAttachedIdentity` → `validateAttachedAlloc` →
`validateAttachedRequiredTable`) runs a few statements per store, so the
per-member work above runs once per store.

On top of that, every writer open does 3 fsyncs, where plain WAL does none:
- At least one comes from the epoch commit in `Conn.open`
  (`update main._zova_cwal_marker set txn = <epoch> where k = 1`).
- The other two are not traced.

On btrfs these fsyncs dominate the one-member open: about 18 ms against 7 ms.

Fixes:
- Skip the epoch commit for a one-member set. `writeMarkers` never writes
  markers there, because it needs at least 2 members.
- Run `autoCheckpoint` only after the writer has committed since its last
  check.
- Run open validation inside one read transaction.

### 3. Pinning every member on each read: reader p99

A CWAL read transaction pins every member: one consistent view is what CWAL
promises. The benchmark's read touches main and s0, so under plain WAL it
reads 2 files, and under CWAL it pins 4 at 3 stores.

On tmpfs, read p50 is about 155 µs under CWAL against about 99 µs under plain
WAL. That gap applies at 2, 8 and 16 readers alike, so it is a fixed cost per
read, not contention. No read waited on `Busy` under either protocol.

The pinning itself is inherent to CWAL. Caching the per-member pin statements
would cut its CPU cost. That saving is suspected, not measured.

### 4. Long reader: the benchmark isn't symmetric

The long reader reads only main. Under plain WAL it therefore pins only main,
and the stores' WALs keep checkpointing and restarting. Under CWAL it pins
every member, so every WAL grows: 200 MB against 36 MB on tmpfs.

Next step: make the long reader read every member under both protocols, then
measure again. The tmpfs commit p50 of 199% probably follows from the larger
WALs; that's not verified.

### 5. Plain WAL slows down as stores are added (not a CWAL gate)

Under plain WAL, a single commit to main goes from 19 µs alone to 278 µs at
30 stores on tmpfs. CWAL stays at 20–24 µs.

The cause: SQLite's `BEGIN IMMEDIATE` starts a write transaction on every
attached database (`sqlite3BeginTransaction` loops over `db->nDb`,
`vendor/sqlite3.53.4/sqlite3.c`). The #307 instruction excludes plain-WAL work,
so this stays as it is.

## Analyzer fix

The fsync gate compared rounded averages: CWAL averaged 31.50 per commit and
plain WAL 31.42, which rounded to 32 and 31 and failed. A commit's own fsyncs
are whole numbers and checkpoints add a fraction, so the gate now compares the
whole parts. That removes one false failure (29 → 28).

## Fixes (on `735ce61`, after #314)

Each fix follows a cause above. Profiles are `gdb` stack samples and the
`LD_PRELOAD` syscall counter, on tmpfs, against #314's engine.

1. **Markers only at the commit that ends a transaction** (cause 1).
   `Coordinator.prepare_commit` now receives the released savepoint's name.
   `cwal_set` records the savepoints that came through `savepoint` and
   writes markers only for a `COMMIT`, or for the `RELEASE` of the outermost
   savepoint when it started the transaction. Names compare ignoring ASCII
   case, as SQLite does; a savepoint it could not record (SQL text, more
   than 32 deep, a long name) makes every release write markers, as before.
   Test: "only the commit that ends a transaction writes markers, not a
   release inside it (#303)".
2. **Open** (cause 2).
   - `openCwal` validates the set inside one read transaction, so each
     validation statement no longer starts and ends its own read of every
     member. 30-store open: 84K fcntl calls down to 2.1K.
   - A lone opener skips reading every member's marker when the last handle
     closed rather than died, no member's WAL holds a frame, and every member
     file has the stamp (device, inode, size, mtime, ctime) that the last
     closer recorded. The shared page gains a `clean` flag (offset 48) and
     one stamp per slot after `data`; layout 3 → 4. A torn commit needs a
     death, which leaves the flag clear, or a write outside the protocol: if
     not yet checkpointed it leaves WAL frames, and if checkpointed it changes
     the member's stamp. The page's counter still covers marker numbers.
     The stamp cannot see a same-size write within one tick of a file
     system's timestamp granularity. Builds with layout 3 and 4 refuse each
     other's open set, as for any layout change. Test: "a lone open reads the
     markers unless the last handle closed cleanly and no member changed
     since (#303)"; the CLI tests for a checkpointed torn commit
     (`zova doctor`, `zova salvage`) cover the same case end to end.
   - The baseline's epoch fsyncs at writer open were not examined again on
     #314's engine; the open gate below is measured with them.
3. **Statements parsed on every begin, read and commit** (causes 2 and 3).
   - `cwal_set.loadSchemas` keeps its statement and steps it. A reset of
     any schema also clears the temp schema, which expires it, so the step
     prepares it again and loads every schema as before.
   - `Conn.pinMembers` and `Conn.writeMarkers` keep one statement per member
     (`stepCached`); the marker update binds its values.
   - A pin is `select 1 from <schema>.sqlite_schema limit 0`: its schema
     check starts the member's read. The old `count(*)` also scanned the
     schema table, rereading its pages after every commit.
   - The kept statements are finalized before the connection closes and in
     `setCommitProtocol`, which refuses to run with a statement open.
4. **Long reader** (cause 4). The benchmark's long reader now reads every
   member, under both protocols.

What is left, with cause:
- **Single small commits on tmpfs:** CWAL single-main is about 31 µs against
  19 µs. Each commit takes and releases the writer's reservation and opens and
  closes its window on the shared page, under OFD locks: 6 fcntl calls on top
  of SQLite's 6. Cutting them means replacing the page lock (for example
  with a robust shared-memory mutex), a crash-safety design change outside
  #303. With a real fsync these 12 µs are a small part of a commit.
- **Reads:** each CWAL read takes a cut from the shared page and pins every
  member. With 8 readers p99 is at parity; with one long reader and large
  WALs, read p50 and p99 stay above plain WAL also when both read every
  member (1 store: p50 115–124%), so this is per-read protocol work.

## After the fixes

- Source: `main` at `735ce61` plus this change. Command:
  `REPS=3 SECONDS_PER_POINT=3 scripts/bench-commit-modes.sh OUT btrfs=DIR tmpfs=DIR`
  (ReleaseFast). 372 runs, none failed, 19 minutes.
- Load average 2.5–3.2: other sessions ran Zig test suites during the run
  (the baseline ran at about 1.7). Plain WAL on btrfs was 23–50% slower than
  in the baseline for the same points, and on tmpfs within 0–11%, so btrfs
  numbers compare only within this run (CWAL against plain WAL), not with
  the baseline.
- Raw output: `~/.cache/zova-303-runs/2026-12-04-fixes-735ce61/`
  (`results.txt`, `recovery.txt`, `summary.md`, `compare.md`, `run.log`).

24 checks fail, against 28 in the baseline. By baseline cause:

| Baseline failure | Now (CWAL / plain WAL, median of 3) |
|---|---|
| `batch-all` at 8 and 30 stores | pass: p50 76–89%, throughput 116–124% |
| `cross-all` at 8 and 30 stores | pass: p50 75–100% |
| One-member open | tmpfs pass (109%); btrfs **FAIL** 181% |
| Open at 3–30 stores | 92–131%, about parity (was up to 1235% on #314's engine before the fixes) |
| Read p99, concurrent readers | tmpfs 2 and 8 readers pass (100%, 88%); tmpfs 16 readers 116%; btrfs 2 and 16 pass, 8 readers 149% (CWAL commit p50 spread up to 99 ms in that point) |
| Long reader | peak WAL pass (113% tmpfs, 115% btrfs), commit p50 pass (101–103%); tmpfs read p99 **FAIL** 129% |

The other failures:
- **Single small commits, tmpfs** (`single-main` 0 and 1 stores: p50 160% and
  112%; `batch-1`: 111%): the per-commit protocol locks (see "What is left").
  #314's engine added them: CWAL `single-main` was 20 µs in the baseline,
  36 µs on `735ce61` before these fixes, 32 µs now. On btrfs the same points
  pass (103%).
- **Peak WAL** (8 points, 127–253%): in every failing point the WAL never
  shrank (`wal_peak_kb == wal_end_kb`), so in a 3-second point it grows
  with the number of commits run, and CWAL now runs more of them (for
  example 15 against 12 commits in tmpfs `batch-all` at 30 stores, 127
  against 11 in btrfs `cross-4` at 30 stores). Divided by commits
  (warmup commits not counted, so this is approximate), CWAL is 61–130% of
  plain WAL in these points: within the 125% gate except btrfs `cross-all`
  at 30 stores (130%). The gate as measured favors the slower protocol; it
  needs longer points or a per-commit measure, which this change does not
  alter.
- **btrfs noise:** `cross-2` at 30 stores (p50 169%) has CWAL 7.5–13.2 ms
  against plain 7.4–13.0 ms, two modes on both sides; `cross-2`/`cross-4`
  throughput at 1 and 3 stores (79%, 88%) with p50 passing; `batch-1` at 0
  stores (spreads overlap).
- **btrfs one-member open (181%)**: not traced on #314's engine; the
  baseline found writer-open fsyncs (epoch commit) there.

Recovery open (reported, not gated): CWAL 2.0× plain WAL at one member on
both filesystems; at 30 stores 4.7× on btrfs (224 against 48 ms) and 1.8× on
tmpfs. A recovery open reads every member's marker by design.
