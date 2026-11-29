# T8: WAL-growth fix candidates on the integrated CWAL build

Date: 2026-11-28. Base commit `6e27cd5` plus uncommitted working-tree
changes (fix C and the experiment switches below). Nothing here is
committed. Results:
`prototypes/cwal/results/2026-11-28-t8-candidates-6e27cd5/`; raw logs on
branch `archive/cwal-evidence` at `ded32bb`, same path.

The chosen candidates (selective admission plus the begin-time automatic
checkpoint) are now implemented as production code, and fix C and the
switches are removed. See "Implementation" near the end.

## Summary

- **Cause, refined.** A short checkpoint is only half of the problem. A WAL
  restarts at the writer's first frame of its next transaction for that
  member. For every member written after the one whose sync opens the
  publication window, that first frame is written inside the window. A
  reader that arrives in that window opens snapshots at the pre-window state
  and holds read marks 1..4, so the restart is refused.
  - In the original CWAL, 97 of 105 refused restarts happened inside the
    window. In 64 of those 97, a reader that began its snapshot open in that
    same window held a blocking lock.
  - Main is written first, so its restart attempt always comes before the
    window. Main is held back instead by the short checkpoint right after
    the window (fix C's target).
- **Fix C alone** makes main restart as often as in plain WAL. Its retries
  reach the WAL end every time (160/160). But the extra restart attempts on
  the later members are then refused inside the window (131 refusals, 95
  with a current-window reader), so the WAL only drops from 53 MB to 41 MB.
- **Fix A (control)** removes those refusals and brings the WAL to 35 MB, but
  read latency is far from native:

  | Reads, ms | p95 | p99 | max |
  | --- | --- | --- | --- |
  | Fix A | 95 | 424 | 1,270 |
  | Original | 13.5 | 24.9 | 770 |

  Reader CPU also rises 35% (readers poll during windows). Rejected.
- **Selective admission.** Readers wait only in windows where a written
  later member's WAL is fully checkpointed, so its restart is due. It
  removes every refusal by a current-window reader (0 in all runs) and
  leaves reads native-like: p99 26 ms, max 483 ms. Readers waited in 1.7%
  of windows.
- **Selective admission + fix C** with the harness checkpoints:
  - WAL 22.3–22.8 MB against plain's 16.0–20.1 MB (peak 1.13×) and the
    original's 50.3–53.1 MB;
  - per-member restart counts at plain's level;
  - read p99 27 ms (plain 22.3, original 24.9).

  In two shorter repeats its peak was 1.4× and 2.0× of plain. Against the
  original the WAL is consistently 37–55% smaller.
- **Autocheckpoint (item 6).** The gap is confirmed: integrated Zova disables
  SQLite's autocheckpoint on CWAL sets and nothing replaces it.
  - A begin-time automatic PASSIVE checkpoint at 1000 frames, with selective
    admission, keeps the WAL at 20.4–20.7 MB. Plain WAL with SQLite's own
    autocheckpoint at 1000 frames: 20.4–21.0 MB (1.0×). Read p99 23.9 ms
    against 22.3.
  - SQLite's own autocheckpoint on CWAL (after each commit) reaches 1.14× of
    plain with selective admission, and 1.29× and still rising without it.
- **Write latency.** No measurable write p50 overhead from any candidate.
  - In an interleaved two-round repeat, the differences against the
    original or plain-auto changed sign and stayed within ±1.1 ms. Plain
    itself drifted 7.5 ms between rounds.
  - The direct cost of fix C's retries is 0.44% of writer time: mean 16 ms,
    max 329 ms, before about 1% of transactions.
  - Write tails (p95/p99) vary 10× between runs of the same configuration
    and cannot rank candidates.
- **Read p99 cost of selective admission.** +2 to +9 ms over plain (23–30 ms
  against 20–22 ms).
- **Checkpoint completion target.** The harness checkpoint completion (share
  of runs that reach the WAL end on every member, measured right after a
  commit) stays at 41% against plain's 78% in every snapshot-admission
  variant. That checkpoint runs while the readers of the window that just
  closed still hold read marks. What the target protects, WAL restarts and
  size, is met: the retry reaches the WAL end every time before the next
  write.

## Method

- **Binary.** One binary for every candidate:
  `zig build -Doptimize=ReleaseFast -Dimpl=integrated -Dtest-hooks=true -p zig-out-int-hooks`.
  Candidates are chosen per process by environment switches in
  `cwal.experiment` (`src/cwal/cwal.zig`), which exists only in test-hook
  builds.
  - `CWAL_RETRY=begin|off|idle`: fix C's deferred checkpoint retry, run
    before the next write transaction, never, or in the writer's idle time
    (the workload calls `Conn.idleCheckpoints` halfway through its slack
    before the next op).
  - `CWAL_RETRY_MIN_FRAMES=N`: retry only WALs of at least N frames; smaller
    ones stay pending.
  - `CWAL_ADMISSION=snapshot|wait|restart`: what a reader does when it finds
    a publication window open:
    - `snapshot`: open snapshots at the pre-window state (the original);
    - `wait`: always wait (fix A);
    - `restart`: wait only when the window is restart-sensitive (selective
      admission).

    `startPublication` sets a flag in the snap page's reserved bytes before
    making the sequence odd. The flag is set when any member other than the
    one whose sync opened the window is write-locked by this commit and has
    nBackfill == mxFrame > 0. Readers that see the flag take the existing
    wait-for-window path.
  - `CWAL_AUTO_CKPT=N` with `CWAL_AUTO_AT=begin|commit`:
    - `begin`: before each write transaction, a PASSIVE checkpoint of every
      member whose WAL holds at least N frames and is not fully copied;
    - `commit`: SQLite's own autocheckpoint (`sqlite3_wal_autocheckpoint`).
    - In plain mode, SQLite's own autocheckpoint.
- **Workload.** As in steps 2, 3 and 5: mixed scenario, 30 writer ops/s,
  16 readers × 50 reads/s, 600 s, `wcheck` after each run (all `ok`).
  - Harness runs: a PASSIVE checkpoint of all five members every 100 writer
    ops (180 runs).
  - Autocheckpoint runs (`plain-auto`, `auto-*`): no harness checkpoints.
  - Runs are sequential on one machine (8 CPUs, btrfs `/home`, scratch in
    `~/cwal-t8`).
- **Instrumentation** (`read_trace`, hooks builds only):
  - restart attempts and refusals inside the publication window, and
    whether a reader that began its snapshot open in that same window
    (tracked per read lock by window sequence) held a blocking lock;
  - per retry: completion (`done == log`), duration, blocker, and whether
    the member's next restart attempt restarted the WAL;
  - windows in which readers were told to wait.
- **Write latency** is measured from each op's scheduled start, so a
  checkpoint run delays the ops queued behind it.

## Results, harness checkpoints (600 s)

WAL MB is the final third of the interval samples. Restarts count the
harness runs preceded by a WAL restart, per member.

| Run | WAL MB | Peak vs plain | Restarts m0 / m1 / m3 | Harness runs complete | Read p50/p95/p99/max ms | Reader wait s | Write p50/p95/p99 ms |
| --- | --- | --- | --- | --- | --- | --- | --- |
| plain | 16.0–20.1 | 1.00 | 139 / 175 / 177 | 140 (78%) | 0.3/12.7/22.3/295 | 0 | 19.7/1049/2517 |
| original CWAL | 50.3–53.1 | 2.64 | 75 / 130 / 147 | 77 (43%) | 0.3/13.5/24.9/770 | 50.8 | 19.1/1091/2181 |
| fix C | 30.8–41.0 | 2.04 | 144 / 140 / 144 | 76 (42%) | 0.3/13.2/24.4/419 | 59.9 | 19.1/1124/2181 |
| fix A | 32.1–35.5 | 1.77 | 106 / 170 / 171 | 106 (59%) | 0.4/95.4/424/1270 | 1464 | 18.1/898/2064 |
| selective | 35.6–40.5 | 2.01 | 72 / 134 / 171 | 73 (41%) | 0.3/13.5/26.0/483 | 68.1 | 19.7/1158/2181 |
| **selective + C** | **22.3–22.8** | **1.13** | 145 / 170 / 176 | 73 (41%) | 0.3/13.5/27.0/477 | 72.9 | 18.1/499/2382 |
| selective + C, idle retry | 23.0–24.1 | 1.20 | 135 / 168 / 177 | 73 (41%) | 0.3/13.5/25.4/553 | 73.6 | 17.6/948/2181 |
| selective + C, retry ≥ 1000 frames | 27.0–31.4 | 1.56 | 73 / 160 / 171 | 67 (37%) | 0.3/13.2/23.9/246 | 65.5 | 12.2/390/2064 |

### WAL restarts (item 1)

| Run | Attempts | Refused | ...inside the window | ...with a current-window reader | ...only current-window readers |
| --- | --- | --- | --- | --- | --- |
| plain | 849 | 21 | 0 | 0 | 0 |
| original CWAL | 745 | 105 | 97 | 64 | 56 |
| fix C | 897 | 172 | 131 | 95 | 86 |
| fix A | 805 | 29 | 21 | 0 | 0 |
| selective | 733 | 31 | 23 | 0 | 0 |
| selective + C | 897 | 64 | 26 | 0 | 0 |

- Main's attempts are never inside the window. Members 1–3 make every
  attempt inside it, member 4 about 90% of them.
- The refusals left under selective admission come from normal readers, or
  from window-start readers of earlier windows still reading, as in plain
  WAL.

### Deferred checkpoint retries (item 2)

| Run | Retries | Reached the WAL end | Next restart attempt restarted | Writer time | Mean / max ms | Deferred |
| --- | --- | --- | --- | --- | --- | --- |
| fix C | 160 | 160 | 111 (69%) | 2.23 s | 14 / 175 | – |
| selective + C | 170 | 170 | 132 (78%) | 2.66 s | 16 / 329 | – |
| selective + C, idle | 148 | 148 | 99 (67%) | 2.03 s | 14 / 173 | – |
| selective + C, ≥ 1000 frames | 64 | 58 | 43 (74%) | 2.57 s | 40 / 329 | 11,746 |

Retries by member in selective + C (count, mean duration, restarted after):

| Member | Retries | Mean | Restarted after |
| --- | --- | --- | --- |
| 0 (main) | 107 | 8 ms | 74 |
| 1 | 40 | 34 ms | 37 |
| 2 | 12 | 5 ms | 12 |
| 3 | 7 | 47 ms | 6 |
| 4 | 4 | 7 ms | 3 |

A retry that reached the WAL end and was then followed by a refused restart
lost to a reader that began between the retry and the write. In fix C
alone, that reader was mostly a current-window reader.

### Other resources

| Run | Fsyncs | CPU s (all / readers) |
| --- | --- | --- |
| plain | 58,067 | 784 / 727 |
| original | 57,756 | 772 / 717 |
| fix C | 58,171 | 760 / 705 |
| fix A | 57,970 | 1,035 / 978 |
| selective | 57,820 | 785 / 728 |
| selective + C | 58,289 | 784 / 729 |

Throughput met the offered rates in every run (30.0 write ops/s, 800 reads/s,
every reader at 30,000 ops).

- **Fsyncs.** Every run is within 1% of plain. Retries add checkpoint
  syncs, not commit syncs: the commit path is unchanged, one WAL sync per
  written member.
- **CPU.** Fix A's readers poll every 50 µs while waiting.

## Results, automatic checkpoints (600 s, no harness checkpoints)

All runs use a 1000-frame threshold.

| Run | WAL MB | Peak vs plain-auto | Restart attempts / refused / in window / current window | Read p50/p95/p99/max ms | Reader wait s | Readers told to wait (windows) | Fsyncs |
| --- | --- | --- | --- | --- | --- | --- | --- |
| plain, SQLite autocheckpoint | 20.4–21.0 | 1.00 | 458 / 53 / 0 / 0 | 0.3/13.0/22.3/276 | 0 | – | 57,125 |
| CWAL, SQLite autocheckpoint after commit | 23.1–26.6 (rising) | 1.29 | 666 / 230 / 215 / 129 | 0.3/13.5/26.5/911 | 68.2 | – | 58,484 |
| ...with selective admission | 22.2–23.3 | 1.14 | 539 / 92 / 70 / 0 | 0.3/13.8/26.0/486 | 83.5 | 458 | 57,920 |
| **CWAL, begin-time checkpoint, selective admission** | **20.4–20.7** | **0.99** | 589 / 128 / 84 / 0 | 0.3/13.5/23.9/402 | 77.0 | 495 | 57,301 |

The begin-time run ran 811 automatic checkpoints. The samples are flat over
the whole run (19.8 MB at 30 s, 20.7 MB at 570 s). The after-commit run
without selective admission was still growing at the end (26.6 MB at
570 s).

## Write latency, interleaved repeat

Two rounds, the second in reverse order, of five configurations, 300 s
each (same workload, 90 harness runs where used). Raw logs in `repeat-300s/` of that directory on branch `archive/cwal-evidence` at `ded32bb`.

| Run | Write p50 ms, round 1 / 2 | Write p95 ms, round 1 / 2 | Read p99 ms, round 1 / 2 | Read max ms, round 1 / 2 | Peak WAL MB, round 1 / 2 | Reader wait s, round 1 / 2 |
| --- | --- | --- | --- | --- | --- | --- |
| plain | 10.1 / 17.6 | 87 / 1,015 | 19.7 / 20.7 | 519 / 312 | 12.6 / 12.8 | 0 / 0 |
| original CWAL | 11.7 / 11.9 | 440 / 831 | 21.2 / 84.9 | 421 / 994 | 40.4 / 39.1 | 29.2 / 41.3 |
| selective + C | 10.9 / 12.5 | 315 / 289 | 29.1 / 24.9 | 932 / 788 | 25.1 / 18.3 | 42.9 / 30.4 |
| plain, SQLite autocheckpoint | 11.1 / 11.9 | 157 / 948 | 20.7 / 21.8 | 309 / 758 | 20.4 / 20.9 | 0 / 0 |
| begin-time auto + selective | 12.2 / 11.4 | 273 / 266 | 29.6 / 23.3 | 692 / 550 | 20.3 / 20.4 | 52.8 / 37.2 |

- **Write latency.**
  - Selective + C against the original: p50 10.9 vs 11.7 ms in round 1,
    12.5 vs 11.9 ms in round 2.
  - Begin-time auto against plain-auto: 12.2 vs 11.1, then 11.4 vs 11.9 ms.
  - The differences change sign between rounds and stay within ±1.1 ms.
    Plain alone moved 7.5 ms between its two runs.
  - No write p50 overhead is measurable at this resolution. Write p95 and
    p99 swing by 10× for the same configuration (plain: 87 and 1,015 ms)
    and cannot rank candidates.
  - The direct retry cost (1.0–1.1 s per 300 s here, 2.7 s per 600 s
    before) bounds the overhead: under 0.5% of writer time.
- **Read p99.** Selective admission costs read p99: 23.3–29.6 ms against
  plain's 19.7–21.8 ms in these runs (+2 to +9 ms). The original was
  21.2 ms in one round and 84.9 ms in the other. Read max is noisy in every
  configuration (309–994 ms).
- **WAL, harness checkpoints.** Selective + C reached a peak of 25.1 and
  18.3 MB against plain's 12.6 and 12.8 MB (2.0× and 1.4×; 1.13× in the
  600 s run). The original reached 40.4 and 39.1 MB. Against the original
  the reduction is consistent; against plain under harness checkpoints the
  ratio varies from run to run.
- **WAL, automatic checkpoints.** Begin-time auto + selective matched
  plain-auto in both rounds (20.3 vs 20.4 MB, 20.4 vs 20.9 MB), as in the
  600 s run.

## Item 5: moving retries off the writer's critical path

- **Cost of retries on the writer path.** 0.37–0.44% of writer time in all
  begin-time variants, spread over about 1% of transactions. The worst
  single retry was 329 ms (member 1, a large copy). It delays the next op
  and the ops queued behind it.
- **Retries add little copying.** A retry copies frames the next checkpoint
  would copy anyway, so total fsyncs stay within 1% of plain. Its cost
  shows as copying moved earlier, not added.
- **Idle-time retry.** Same WAL outcome (23–24 MB) and the same total cost
  (2.0 s). Its latency benefit was not distinguishable from run-to-run
  drift.
- **A truly off-path retry is not available in Zova's design.**
  - A checkpoint must run on the writer handle, outside a window
    (`checkpointAllowed`). A second connection cannot checkpoint a CWAL
    set.
  - A background thread in the writer's process would have to hold the
    writer connection. A write arriving during a retry waits for it anyway,
    so the saving is limited to retries that finish within the writer's
    idle gap.
  - Zova has no idle callback: an application can call
    `Database.checkpoint` in its own idle time today.
- **Pressure-aware retries** (only WALs of at least 1000 frames) are worse.
  Main's WAL rarely reaches 1000 frames, so main stops restarting (73
  against 145). The WAL grows to 27–31 MB with the same total retry time:
  the copying is deferred, not avoided.

## Item 6: autocheckpoint in integrated Zova

### Verified

- `Conn.openSqlite` (`src/cwal/cwal.zig`) calls
  `sqlite3_wal_autocheckpoint(db, 0)` for every connection. It is the only
  autocheckpoint call in the CWAL path, inherited from the prototype.
  - Zova's plain sets keep SQLite's default of 1000.
  - CWAL sets are checkpointed only by `Database.checkpoint` /
    `journal.checkpoint` and by the TRUNCATE checkpoints of enable and
    disable.
- Probe through Zova's public API (3,000 autocommit inserts of 3,000 bytes):
  - plain WAL set: main WAL steady at about 1,003 frames (4.1 MB);
  - CWAL set: main WAL grew linearly to 12,169 frames (50.1 MB), with no
    checkpoint.

### When SQLite's own autocheckpoint would run on CWAL

SQLite's autocheckpoint runs from `sqlite3_step` after a statement
completes in autocommit mode (`doWalCallbacks`). It runs for each database
the commit wrote whose WAL is at least N frames (`sqlite3WalDefaultHook`
calls `sqlite3_wal_checkpoint`, PASSIVE). CWAL closes the window in phase
two (`SQLITE_FCNTL_COMMIT_PHASETWO`), before that point, so the checkpoint
passes the existing gate. Measured: it works, but it runs while the
window's readers still hold read marks. It reaches only 1.14× of plain even
with selective admission.

### Proposed policy

1. **Trigger.** Before the writer's next write, run a PASSIVE checkpoint of
   each member whose WAL holds at least N frames (default 1000, SQLite's
   default) and is not fully copied (nBackfill < mxFrame). A member stopped
   short is then checkpointed again before every write until it reaches
   the end. This subsumes fix C's retry.
2. **Hook points.**
   - The writer's `begin` and `savepoint` in `src/database/cwal_set.zig`,
     where fix C runs today.
   - Also the writer's single-statement autocommit writes, which bypass
     `begin`. `beginStatementRead` is already called before the first step
     of every autocommit statement and returns at once on the writer; the
     check fits there.
   - The fix C hook alone misses that path. The earlier probe's 3,000
     autocommit inserts would never have been checkpointed by it.
3. **Admission.** Selective admission is required; without it the
   later-member restarts are refused in the window, as shown above.
4. **Invariants kept:**
   - checkpoints only on the writer, outside transactions and windows
     (`checkpointAllowed` is unchanged);
   - PASSIVE never waits for readers;
   - no commit fsync is added;
   - snapshots stay consistent, because readers either open snapshots as
     today or take the existing, torture-tested wait path;
   - cross-file atomicity (markers, recovery) is untouched;
   - no SQLite change.
5. **Configuration.** As in plain mode: the same threshold, set by
   `wal_autocheckpoint` or a Zova option, 0 to disable. `Database.checkpoint`
   is unchanged.

## Item 4: selective admission, cost and limits

- **Cost.**
  - Windows flagged: 308–495 of about 18,000 (1.7–2.7%).
  - Reads that waited: 3,654–6,469 of 480,000 (0.8–1.3%).
  - Total reader wait: +17 to +33 s over the original's 51 s, in 600 s with
    16 readers.
  - Read p99 +1 to +2 ms over the original. Read max is lower in every
    selective run (402–553 ms against 770 ms), because the reads that used
    to fail a snapshot open after an in-window restart (3,021
    `snapshot_waits` in the original) now wait at once instead of first
    opening snapshots.
- **Where it waits.** Only in windows where a later written member's
  restart is due: the first write to that member after its WAL was fully
  checkpointed. Clearing the flag once those restarts are attempted would
  not shorten waits much: after a successful restart, a snapshot open at
  the pre-window header fails (salt changed) and the reader waits anyway.
- **Conservative case.** A member whose frames spilled earlier in the
  transaction and whose restart was refused still counts as due. Readers
  then wait in a window where no restart will happen. That costs latency,
  never correctness.
- **Torture** (Debug hooks build, `readers`, `ckptrace`, `nreaders` 2–16
  files; raw output `torture-admission-*.out` on branch `archive/cwal-evidence` at `ded32bb`):
  - `CWAL_ADMISSION=restart`: RESULT PASS; 0 mixed reads and 0 checkpoint
    violations in every CWAL row.
  - `CWAL_ADMISSION=wait`: 0 mixed, 0 violations, every check ok. The
    RESULT FAIL comes from `ckptrace`'s requirement that a snapshot open
    race a checkpoint at least once (`torture.py:1832`); `wait` never opens
    snapshots.

## Item 7: against the original CWAL

| | Original CWAL | Selective + C (harness) | Begin-time auto + selective |
| --- | --- | --- | --- |
| WAL vs plain (peak), 600 s run | 2.64× | 1.13× | 0.99× (vs plain-auto) |
| ...300 s repeats | 3.2×, 3.1× | 2.0×, 1.4× | 1.00×, 0.98× |
| Restarts m0 / m1 / m3 vs plain | 54% / 74% / 83% | 104% / 97% / 99% | – |
| Read p99 / max (ms) | 24.9 / 770 | 27.0 / 477 | 23.9 / 402 |
| Reader wait total (s) | 50.8 | 72.9 | 77.0 |
| Fsyncs vs plain | −0.5% | +0.4% | +0.3% (vs plain-auto) |
| Commit fsyncs per write | unchanged | unchanged | unchanged |

## Implementation (uncommitted)

Selective admission and the begin-time automatic checkpoint are now
production code; fix C and the hooks-only `cwal.experiment` switches are
removed. Results: `prototypes/cwal/results/2026-11-28-t8-production-6e27cd5/`;
raw logs on branch `archive/cwal-evidence` at `ded32bb`, same path.

### Changes

- **Selective admission, always on** (`src/cwal/cwal.zig`).
  - `SnapPage.restart_due` takes 4 of the 40 reserved bytes; offsets are
    unchanged.
  - `startPublication(sync_member)` sets it before making the sequence odd.
    It is set when a write-locked member other than the one whose sync opens
    the window has a fully copied, non-empty WAL.
  - `beginSnapshotRead` sees an odd sequence with the flag set and waits for
    the window to end (`waitWindowEnd`, shared with the existing
    snapshot-open fallback) instead of opening snapshots.
  - Such a window always writes two members, so it is a cross-file window.
    A reader whose writer dies in it already got `Broken` from
    `markersReadable`; that behavior is unchanged.
  - Counters: `Stats.admission_waits` (reader) and `Stats.restart_windows`
    (writer).
- **Automatic checkpoint** (`cwal.Options.autocheckpoint`, default 0, and
  `Conn.autoCheckpoint`).
  - On the CWAL writer, outside a transaction, it runs a PASSIVE checkpoint
    of each member whose WAL holds at least that many frames and is not
    fully copied. Counter: `Stats.auto_checkpoints`.
  - SQLite's own autocheckpoint stays off in CWAL mode. In plain mode the
    option sets it, so the harness's plain baseline uses it.
- **Hook point.** `sqlite.Coordinator.begin_statement_write` is new.
  - `Statement.step` calls it before the first step of any statement in
    autocommit mode that is not a query (`isQuery` statements still go to
    `begin_statement_read`).
  - Zova's `begin`, savepoints and single-statement autocommit writes all
    step a statement there, so this one hook covers every write path.
  - `cwal_set.beginStatementWrite` calls `autoCheckpoint` on the writer.
  - Zova CWAL sets open with `autocheckpoint = 1000`, SQLite's default and
    what Zova plain sets get.
  - `Conn.autocommit` (the harness API) calls it too.
- **Tests.**
  - `src/cwal/cwal_tests.zig`:
    - the threshold checkpoint (none below it, none inside a transaction,
      none when already fully copied, then a WAL restart on the next
      commit);
    - no checkpoint without an autocheckpoint size;
    - `restart_windows` counts only windows in which a later member's
      restart is due.
  - `src/database_cwal_set_tests.zig`: 1,500 autocommit inserts through
    Zova keep main's WAL under 1,500 frames. It failed before the change.
- **Harness.**
  - `workload.py --autocheckpoint N` (wrun `--autocheckpoint`).
  - The summary line reports `admission_waits`, `restart_windows` and
    `auto_checkpoints`.
  - The torture reader output reports `admission_waits`.
  - The retry and experiment lines are gone; `t8_summary.py` still reads
    the older logs.
- **Not covered by a unit test.** That a reader actually waits in a flagged
  window; torture and the benchmark show it (`admission_waits` > 0 and no
  current-window refusals).

### Torture

Debug hooks build; suites `readers`, `survivors`, `ckptrace`, `nreaders`,
`longsnap`, `readerkill` and `ioerrreaders`, 2–16 files.

- RESULT PASS.
- Every CWAL row: 0 mixed reads, 0 checkpoint violations, checks ok.
- Readers took the new wait path in every CWAL row (`admission_waits`
  16–304).
- FAIL lines are the plain-mode control rows (torn transactions, pair-id
  prefix), as expected without the protocol.
- `survivors` CWAL: 42 `broken` reads after the writer was killed,
  `restart_broken` 0, 0 check failures. There is no earlier `survivors`
  run to compare the 42 with.

### Benchmark

300 s, two interleaved rounds, no harness checkpoints, automatic checkpoint
at 1000 frames: SQLite's in plain mode, `autoCheckpoint` in CWAL mode.

| Run | Peak WAL MB | Write p50/p95/p99 ms | Read p50/p95/p99/max ms | Admission waits | Restart windows | Auto ckpts | Fsyncs |
| --- | --- | --- | --- | --- | --- | --- | --- |
| r1 plain | 20.5 | 10.9 / 780 / 1795 | 0.3 / 9.8 / 19.7 / 413 | – | – | – | 28,563 |
| r1 CWAL | 20.4 | 14.3 / 1258 / 2718 | 0.3 / 11.4 / 29.6 / 780 | 3,145 | 238 | 363 | 28,498 |
| r2 CWAL | 20.6 | 12.2 / 1124 / 2517 | 0.3 / 10.9 / 24.9 / 585 | 3,172 | 233 | 318 | 28,465 |
| r2 plain | 20.4 | 12.2 / 831 / 2248 | 0.3 / 9.8 / 19.1 / 278 | – | – | – | 28,546 |

- WAL footprint 1.00× of plain, as in the experiment (`repeat-300s/*-abs`:
  20.3 and 20.4 MB).
- In-window restart refusals: 41–45 of about 240 attempts per run, none by
  a reader that began in the current window.
- Fsyncs are within 0.3% of plain.
- Read p99 is +5 to +10 ms over plain (the experiment: +2 to +9 ms).
- Write p50 is equal in round 2 and +3.4 ms in round 1. Write tails vary
  more between runs of the same mode than between modes: plain's p95 was
  157–948 ms across the earlier repeats.

## Not done or not verified

- Write latency is resolved only to about ±1 ms at p50. Tails were not
  resolvable on this machine.
- Only one workload shape, at one rate, on one machine and filesystem.
- The implementation is not committed.
- The full torture suite (63 minutes) was not run, only the reader-focused
  suites listed under Implementation.
