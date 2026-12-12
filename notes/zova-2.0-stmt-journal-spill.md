# Statement-journal spill threshold (2.0 decision 2)

Study of SQLite's statement-journal spill threshold
(`SQLITE_STMTJRNL_SPILL`) for Zova 2.0. Decision 2 asked for the
current threshold to be compared against 256 KiB, 1 MiB and 4 MiB, plus
`temp_store=MEMORY`. Production defaults stay unchanged until the results
are reviewed. This study is separate from C3 (#408, #439).

## Decision (2026-12-12)

- **Zova 2.0 keeps the 64 KiB threshold.** 96 KiB helps only a narrow
  workload and does not fix batched spills. An in-memory statement journal
  grows without bound in the worst case as a global default, and it is slower
  on ordinary tracked batch inserts.
- All production defaults stay unchanged.
- There will be no new public configuration API, no VFS workaround and no
  vendored SQLite change.
- This study is kept for the final composed-system performance review.
- The 128 KiB defect is reported upstream from the stock-SQLite reproduction
  (draft below).

## Result

- **Thresholds of 128 KiB or more are unsafe in SQLite 3.53.4 with the unix
  VFS.** A statement whose journal spills fails with `SQLITE_FULL` ("database
  or disk is full"), even when the statement is valid. Stock SQLite
  reproduces this outside Zova. That rules out the 256 KiB, 1 MiB and 4 MiB
  candidates.
- **On ordinary workloads no setting makes a difference.** For untracked
  rows, tracked rows and 8 concurrent tracked processes, the journal never
  spills at 64 KiB, so no threshold or memory setting changes their latency.
- **The threshold matters only when one statement journals more than
  64 KiB.** In the wide workload (eight extra indexes, about 80 KiB per
  statement):
  - 96 KiB removes the cliff for one-row explicit transactions:
    REPLACE 236 → 141 µs.
  - No threshold that is safe in 3.53.4 helps batched transactions, because a
    spill stays in effect for the rest of the transaction.
  - Only an in-memory journal halves batched REPLACE (134 → 67 µs/row) and
    batched INSERT (61 → 26 µs/row).
- **Recommendation:** the smallest change with a substantial improvement is
  **96 KiB** (98304 bytes). It is under glibc's 128 KiB mmap threshold, so it
  adds no mmap churn, and it is well below the defect boundary. It does not fix
  batched workloads; only an in-memory statement journal does that.
  Whether to go further is a decision for review (see Options). No default has
  been changed.

## How the statement journal works (3.53.4, `vendor/sqlite3.53.4/sqlite3.c`)

- `SQLITE_STMTJRNL_SPILL` defaults to 64 KiB (line 24052). At run time it is
  set with `sqlite3_config(SQLITE_CONFIG_STMTJRNL_SPILL, n)` before SQLite
  initializes.
- The in-memory journal allocates chunks of exactly the threshold size
  (`memjrnlOpen`: `if (nSpill>0) p->nChunkSize = nSpill`). Raising the
  threshold therefore raises the size of every chunk allocation.
- `temp_store=MEMORY` sets the spill to -1 (`openSubJournal`), so the journal
  never spills and uses 1 KiB chunks.
- At each statement end an in-memory journal is truncated and its chunks
  freed, so every statement allocates again. Lane T's glibc trim churn comes
  from this.
- **Spills are sticky.** Once the journal has spilled to a temp file, it stays
  a file until the transaction ends (`releaseAllSavepoints`). Statement
  release only truncates in-memory journals. Every later statement in the
  transaction writes its journal through the file, one `pwrite` per page.

### The 128 KiB defect

- `seekAndWriteFd` masks every write length: `nBuf &= 0x1ffff` (line 43797).
  It only asserts that the length fits.
- When the in-memory journal spills, `memjrnlCreateFile` copies each chunk to
  the temp file in one write. With a threshold of 128 KiB or more, those
  writes can exceed the mask.
- A masked write comes up short. `unixWrite` treats a short write as disk
  full and returns `SQLITE_FULL`.
- `memjrnlCreateFile` restores the in-memory journal on error, so the
  statement rolls back correctly. The transaction stays open and the data is
  intact. Checked: diff = 0 against a snapshot and the row counts are right.
  But the statement itself fails.
- **Evidence:**
  - A standalone C program against the vendored `sqlite3.c`, outside Zova,
    reproduces it (WAL mode, explicit transaction, 100,000-row UPDATE):
    - spill 65536: the expected CHECK error, or success for a valid UPDATE;
    - spill 196608 and 4194304: `SQLITE_FULL` for both the failing and the
      valid UPDATE.
  - Bisection on that workload: it works at 131073 bytes and fails from
    132096 bytes. Page size (1 KiB or 16 KiB) does not change this.
  - In rollback-journal mode the same statement did not fail, because that
    statement's journal stayed small.
- **Root cause, confirmed** with a `-DSQLITE_DEBUG` build of the stock
  reproduction at a 196608-byte threshold:
  - `subjournalPage` writes a 4096-byte record at offset 192704;
  - that write crosses the threshold, so `memjrnlCreateFile` copies the
    192,704 bytes of in-memory journal with a single `unixWrite`;
  - `seekAndWriteFd` then fails `assert(nBuf==(nBuf&0x1ffff))`.

  In a release build the length is masked instead: 192704 & 0x1ffff = 61632,
  which matches the 61,632-byte `pwrite` seen in `strace`. The retry loop's
  next write is 131072 bytes, which the mask turns into 0 bytes, and
  `unixWrite` returns `SQLITE_FULL`.
- **Failure condition:** the bug triggers when the journal is larger than
  131,071 bytes at the moment it spills, which a threshold above 128 KiB
  allows. `bench/sqlite_stmtjrnl_spill_repro.c` gives:
  - success at thresholds 65536, 131072 and 131073;
  - `SQLITE_FULL` at 132096, 196608 and 1048576.
- A fix belongs upstream: split large writes, or copy chunk by chunk in
  pieces no larger than the mask.

## Upstream report (draft)

Title: Statement journal spill fails with SQLITE_FULL when
SQLITE_CONFIG_STMTJRNL_SPILL exceeds 128 KiB (unix VFS)

> **SQLite version:** 3.53.4 (source id 2026-07-24 19:02:57 bf7c7f30…9bcc),
> Linux x86-64, glibc 2.44, the amalgamation built with defaults.
>
> **Observed:** with `sqlite3_config(SQLITE_CONFIG_STMTJRNL_SPILL, N)`, a
> valid UPDATE of 100,000 rows inside an explicit transaction, in WAL mode,
> fails with SQLITE_FULL ("database or disk is full") on a file system with
> free space:
> - it succeeds for N = 65536, 131072 and 131073;
> - it fails for N = 132096, 196608 and 1048576.
>
> The statement is rolled back correctly and the transaction stays usable. In
> journal_mode=DELETE the same script succeeded at N = 196608.
>
> **Reproduction:** the attached C program
> (`./a.out test.db 196608`), built with
> `cc -O1 repro.c sqlite3.c -lm -lpthread`.
>
> **With -DSQLITE_DEBUG:** the assertion `nBuf==(nBuf&0x1ffff)` in
> `seekAndWriteFd` fails, with this call stack:
> `memjrnlCreateFile` → `sqlite3OsWrite` → `unixWrite` (amt=192704)
> ← `memjrnlWrite` (iAmt=4096, iOfst=192704) ← `subjournalPage`.
>
> **Likely cause:** `memjrnlCreateFile` writes each in-memory chunk with one
> `sqlite3OsWrite`, and the chunk size equals the spill threshold
> (`memjrnlOpen` sets `nChunkSize = nSpill`). The unix VFS masks write
> lengths to 17 bits, so a write over 131071 bytes is cut short and
> reported as SQLITE_FULL.
>
> **Suggested fix:** copy in pieces of at most 128 KiB in
> `memjrnlCreateFile`, or cap `nChunkSize`.

## Method

- **Harness:** `src/stmt_journal_benchmark.zig` (build step
  `build-stmt-journal`, ReleaseFast). One process measures one configuration
  and one workload on a fresh plain-WAL Zova database.
  `scripts/bench-stmt-journal.sh` runs every combination in its own process,
  rotating the order of configurations each pass.
  `scripts/analyze-stmt-journal.py` reports medians with ± half the range.
- **Temp-file writes:** counted by the preload shim
  `bench/stmt_journal_tmpio.c`, which counts opens and bytes written to
  `etilqs_*` files.
- **Peak SQLite memory:** `sqlite3_status64(SQLITE_STATUS_MEMORY_USED)`
  highwater.
- **Allocator settings:** each run happens twice:
  - glibc defaults;
  - `GLIBC_TUNABLES=glibc.malloc.trim_threshold=67108864`. Setting a fixed
    trim threshold also disables glibc's dynamic mmap threshold.
- **Workloads:**
  - `untracked`: a table with a UNIQUE index;
  - `tracked`: the same table plus AFTER triggers that write each key to a
    log table;
  - `wide`: tracked plus eight indexed generated columns derived from the
    rowid, so a REPLACE moves eight index entries to other pages;
  - `tracked x8`: 8 concurrent tracked processes;
  - `failed`: one UPDATE of 100,000 rows that fails a CHECK on the last row,
    followed by a rollback check.

  Each row workload measures insert, update, delete and replace:
  - 2,000 autocommit statements;
  - 2,000 explicit transactions of two statements each;
  - 20,000 batched rows in one transaction.
- **Machine and settings:**
  - Intel i7-6700HQ, 8 threads; Linux 7.2.15 (Fedora 45); glibc 2.44.
  - Databases and `SQLITE_TMPDIR` on tmpfs; no eatmydata.
  - Base: origin/main b60eaae.
  - Runs:
    - run 1: 5 passes, thresholds 64 KiB, 256 KiB, 1 MiB, 4 MiB and memory;
    - run 3: 3 passes, thresholds 64 KiB, 96 KiB, 128 KiB and memory, with
      the wide workload added.
- **tmpfs understates the cost of spills.** On a disk-backed `TMPDIR` the
  temp-file writes go through the page cache of a real file system.

## Measurements

Medians, glibc defaults unless stated otherwise. ± is half the range.

### Wide workload (run 3)

| metric | 64 KiB | 96 KiB | 128 KiB | temp_store=memory |
|---|---|---|---|---|
| txn_replace_us | 235.70 (±1.45) | 140.97 (±2.14) | 140.51 (±1.59) | 144.31 (±2.16) |
| txn_insert_us | 87.76 (±1.67) | 82.75 (±0.59) | 83.06 (±1.50) | 87.41 (±0.16) |
| txn_delete_us | 81.76 (±1.44) | 77.91 (±2.23) | 78.35 (±0.34) | 83.95 (±1.93) |
| auto_replace_us | 125.13 (±1.46) | 126.00 (±0.78) | 127.74 (±4.69) | 127.63 (±2.05) |
| batch_insert_us_row | 61.01 (±0.20) | 60.23 (±0.90) | 60.86 (±0.74) | 25.95 (±0.48) |
| batch_delete_us_row | 63.31 (±0.88) | 61.72 (±1.13) | 22.14 (±0.70) | 27.84 (±0.77) |
| batch_replace_us_row | 133.85 (±1.71) | 134.78 (±4.22) | 136.89 (±3.57) | 67.01 (±1.60) |
| batch_update_us_row | 4.46 (±0.12) | 4.45 (±0.18) | 4.40 (±0.08) | 4.83 (±0.02) |
| tmp_opens | 2155 | 109 | 6 | 0 |
| tmp_write_kb | 7,085,993 | 6,858,042 | 5,860,645 | 0 |
| sqlite_peak_kb | 2752 | 2752 | 2752 | 2752 |
| stime_ms | 5146 | 5025 | 4519 | 1532 |

What the wide-workload numbers show:

- **One-row transactions:** at 64 KiB, each REPLACE transaction opens a temp
  file (2,000 of the 2,155 opens). At 96 KiB and above it stays in memory.
- **Batches:** they still spill once per transaction at every safe threshold,
  because some statements (B-tree splits) journal more than 128 KiB. After
  that, the remaining 20,000 statements write through the file, which accounts
  for the 6–7 GB of temp writes.
- **Fixed trim threshold:** at 128 KiB, `txn_insert` rises to 134.6 µs
  against 87.0 µs at 64 KiB, with 35k minor faults against 607. A 128 KiB
  chunk plus its header is over glibc's 128 KiB mmap threshold, so with the
  dynamic threshold disabled every statement journal is mmapped and unmapped.
  96 KiB stays under the mmap threshold.

### Tracked and concurrent (run 3)

No temp writes at any setting.

| metric | 64 KiB | 96 KiB | 128 KiB | temp_store=memory |
|---|---|---|---|---|
| tracked txn_insert_us | 29.91 (±0.22) | 30.11 (±0.31) | 30.46 (±0.30) | 30.91 (±0.86) |
| tracked txn_replace_us | 34.39 (±0.54) | 34.27 (±0.30) | 34.40 (±0.25) | 34.15 (±0.64) |
| tracked batch_insert_us_row | 2.43 (±0.03) | 2.50 (±0.16) | 2.47 (±0.03) | 3.23 (±0.09) |
| tracked batch_replace_us_row | 2.46 (±0.27) | 2.37 (±0.05) | 2.44 (±0.09) | 2.40 (±0.04) |
| x8 txn_insert_us | 54.24 (±2.53) | 53.09 (±6.74) | 53.61 (±21.43) | 55.22 (±5.38) |
| x8 batch_insert_us_row | 4.62 (±0.76) | 4.65 (±1.40) | 4.66 (±3.19) | 6.21 (±0.34) |
| sqlite_peak_kb | 1753 | 1753 | 1753 | 1753 |

- `temp_store=memory` is about 0.8 µs/row slower on batched tracked inserts,
  in every pass and under both allocator settings. The cause was not
  investigated.
- With 64 KiB, 96 KiB and 128 KiB thresholds, `tracked` peak memory is the
  same.
- In run 1, the 1 MiB and 4 MiB thresholds raised peak memory to 2169 KB and
  5241 KB. Under the fixed trim threshold, thresholds of 256 KiB and above
  made batched tracked inserts 9–10 times slower (2.4 → 22–26 µs/row,
  250k–335k minor faults): this is the mmap churn described above.

### Large failed statement

| metric | 64 KiB | 96 KiB | 128 KiB | temp_store=memory |
|---|---|---|---|---|
| failed_ms | 284.90 (±4.70) | 281.80 (±1.95) | 283.10 (±3.30) | 260.60 (±5.75) |
| sqlite_peak_kb | 24071 | 24071 | 24071 | 46638 |
| tmp_write_kb | 22389 | 22389 | 22389 | 0 |
| rollback_ok | 1 | 1 | 1 | 1 |
| expected_error | 1 | 1 | 1 | 1 |

- Keeping the 22 MB journal in memory saves about 8% of the time but doubles
  peak SQLite memory. An in-memory journal grows without bound with the size
  of the statement.
- In run 1, 256 KiB, 1 MiB and 4 MiB "finished" in 2.7, 10.9 and 49 ms,
  because the statement failed early with `SQLITE_FULL`. The rollback was
  still correct. The harness now records `expected_error`.

## Options for review

| option | one-row txn cliff | batched spill | memory | risk |
|---|---|---|---|---|
| A. keep 64 KiB | stays | stays | unchanged | none |
| B. 96 KiB | fixed for 64–96 KiB journals | stays | +32 KiB per open statement journal | small; below the mmap threshold and the defect |
| C. statement journal in memory | fixed | fixed | grows with the largest statement (2× peak in the failed case) | unbounded memory for huge statements |
| D. larger threshold with a VFS write-splitting workaround | fixed up to the threshold | fixed up to the threshold | chunk = threshold per statement | needs a temp-file VFS shim; mmap churn above 128 KiB under fixed malloc tunables |

- **B** can be applied as a compile-time define or with `sqlite3_config` at
  initialization. Either way it touches every build surface:
  - `build.zig` and the generated C;
  - the Rust, Python and wasm snapshots.
- **C** would mean `temp_store=MEMORY`, or a per-connection setting of the
  statement journal only. SQLite has no such setting, so it would need a
  global `temp_store`, which decision 2 asked to avoid.

## Reproduce

```bash
ZIG=~/tools/zig-x86_64-linux-0.17.0/zig PASSES=3 SPILLS="65536 98304 131072 memory" \
  scripts/bench-stmt-journal.sh /tmp/spill-out /dev/shm/zova-spill
```

About 10 minutes on the machine above; under 100 MB of tmpfs per run.
