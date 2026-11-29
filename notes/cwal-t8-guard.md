# CWAL T8 option 3: writer-owned protective snapshot read marks

Base `1dde91c` (options 1 and 2 committed), with the option 3 experiment
uncommitted when the runs were made. Every switch is hooks-only. Results
are in `prototypes/cwal/results/2026-11-29-t8-guard-1dde91c/`, starting
with `MANIFEST.md`. All tables are in `summary.md` there. Raw logs are on
branch `archive/cwal-evidence` at `ded32bb`, same path.

## Result

Option 3 is feasible through SQLite's public API, and it improves on
option 1 on every measured axis except file-allocation churn. It does not
exchange reader latency for WAL growth or writer overhead, so it is not
rejected. It is the new leading candidate; option 1 stays as the fallback.

Means of 2 interleaved rounds, against plain SQLite in the same rounds:

| | option 1, fixed rate | guard, fixed rate | option 1, closed loop | guard, closed loop |
| --- | --- | --- | --- | --- |
| waiting reads | 0.35% | 0 | 0.83% | 0.00% (2 waits in 4 runs) |
| steady read p99, % of plain | 111 | 96–102 | 116 | 95–96 |
| write ops/s, % of plain | 100.1 | 100.0 | 92.8 | 94.5–94.7 |
| peak WAL, × plain | 0.97 | 0.91–0.92 | 0.98 | 0.93–0.94 |
| mean WAL, × plain | 0.78 | 0.65 | 0.73 | 0.63–0.64 |
| publication windows that asked readers to wait | 15 | 0 | 21.5 | 0 |

The two guard columns are `g200` (size cap 200%) and `ginf` (no cap). No
run reached the cap (`capped=0` everywhere), so the two candidates behaved
identically and their differences are noise.

Against the targets set for option 2:

- waiting reads below 0.1%: met (0 at fixed rate; 2 waits in about
  144,000 closed-loop reads);
- steady read p99 within 10% of plain: met;
- peak WAL at most 1.25× plain: met, lower than plain and than option 1;
- write throughput at least 95% of plain: met at fixed rate; 94.5% in
  closed loop, within the round-to-round spread of plain itself (60.1 and
  62.8 ops/s) but not shown to reach 95%. Option 1 measured 92.8% in the
  same rounds.

## Feasibility

All of it uses the public API (`sqlite3_snapshot_open`, read transactions,
POSIX locks through the existing VFS). No SQLite change, no new commit
fsync.

- **Why a snapshot protects the WAL.** A snapshot opened on a non-empty WAL
  takes one of read marks 1..4, never mark 0, even when the WAL is fully
  copied into the database. `walRestartLog` needs all of marks 1..4
  exclusively, so while the snapshot is held, SQLite cannot restart that
  WAL: the next writer appends instead. That is the same condition that
  refuses option 1's reset, now held deliberately by the writer.
- **One auxiliary connection protects all members.** The guard is an
  ordinary CWAL reader connection that attaches every member. One read
  transaction (`BEGIN`), then one `sqlite3_snapshot_open` per pending
  member, holds one read mark on each. Main is never guarded, because it
  restarts before the publication window opens.
- **Why not the writer's own connection.** A snapshot can only be opened
  inside an explicit read transaction, before it reads. Autocommit writes
  have no `BEGIN`, so there is no point at which the writer's connection
  could hold one.
- **Interaction with the CWAL protocol.**
  - The guard opens its snapshot at the writer's own WAL header (the same
    header readers save), so it pins exactly the state readers will open
    snapshots at.
  - It takes the CWAL checkpoint shared lock like any reader, after the
    writer's own autocheckpoint, in the same thread.
  - `startPublication` skips selective admission for a guarded member:
    readers keep opening snapshots, because the restart that would
    invalidate them cannot happen.
  - Release points: after phase two of the commit (SQLite's
    `FCNTL_COMMIT_PHASETWO` hook runs after the WAL write, outside the shm
    mutexes, so calling into the guard connection there is safe), on
    rollback, at the start of the next autocheckpoint, and on close. The
    guard closes before the writer's database, so it is never the last
    connection and never checkpoints or deletes a WAL.
- **Writer death.** The read marks are POSIX locks owned by the writer's
  process, so the kernel releases them when it dies. The guard never
  writes, so a crash while it is held leaves nothing to recover.

## Design

Hooks-only switches, with `CWAL_RESET=pending` (option 1):

1. At the start of a write, `autoCheckpoint` releases any guard still held,
   runs the PASSIVE checkpoint and the non-blocking reset as in option 1.
2. Then, for each member other than main whose restart is still pending
   (the reset was refused by a reader's mark), it guards the member unless
   the member's WAL holds at least `CWAL_GUARD_MAX_PCT` (default 200) of
   the autocheckpoint size. Above the cap, the window uses selective
   admission as before, which restarts the WAL; this bounds WAL growth.
3. The guard connection is opened on first use and kept for the writer's
   lifetime.

**Unit test.** "experiment: the writer's guard snapshot refuses a pending
restart, admits readers and is released after the commit":

- with the guard on, a commit after a fully copied WAL takes one guard on
  one member;
- the next cross-file commit opens no restart window, counts one guarded
  window, releases the guard, and the member's WAL grows instead of
  restarting;
- with the guard off, the same sequence opens one restart window;
- the integrity check passes.

Mutation checks, both fail the test as they should:

- not skipping guarded members in `startPublication`: "expected 0, found 1";
- treating the snapshot open as successful without calling it.

## Benchmark

Settings: mixed scenario, 16 readers × 50 reads/s, autocheckpoint 1000
frames, no harness checkpoints, btrfs. Two interleaved rounds (round 2 in
reverse order), fixed rate (30 writer ops/s, 75 s, warm-up 30 s) and closed
loop (45 s, warm-up 15 s). About 17 minutes in total.

### What the guard costs

| | option 1 | guard (g200 and ginf) |
| --- | --- | --- |
| guard acquisitions per run | – | 30–54 |
| acquisition mean / max | – | 46–100 µs / 1.0–3.5 ms (max includes the one-time connection open, 1–5 ms) |
| release mean | – | 11–15 µs |
| fsyncs per write op | 3.17–3.21 | 3.19–3.23 |
| writer CPU, fixed rate | 8.55–8.84 s | 8.88–9.42 s |
| peak RSS | 125–130 MB | 122–137 MB |
| peak file descriptors (whole process) | 348 | 368 |
| WAL extend writes, fixed / closed | 83.6k / 92.8k | 110.5k / 130k |
| WAL truncations, fixed / closed | 42 / 47 | 55.5 / 65 |
| resets done/attempted, fixed | 37/62 | 50/87–94 |
| autocheckpoints, fixed / closed | 71.5 / 122 | 92.5–101 / 146–158 |
| WAL generations, fixed / closed | 55 / 65 | 54.5 / 65 |

- **Acquisition overhead** is 46–100 µs per write that needs a guard,
  against write p50 of 10–30 ms. The first acquisition also opens the guard
  connection (1–5 ms, once per writer).
- **No added commit fsyncs.** The guard adds no sync. The extra 0.01–0.02
  fsyncs per write op come from the 13–18 extra successful resets per run
  (TRUNCATE checkpoints), not from commits.
- **Writer CPU** is about 5% higher at fixed rate (0.4 s over 75 s). The
  guard itself accounts for about 2 ms of that; the rest follows the extra
  resets and autocheckpoints. Closed-loop writer CPU is within noise.
- **Checkpoint progress is not harmed.** WAL generations are the same, mean
  WAL is lower, and more resets succeed. Without restart windows, a WAL that
  was guarded grows by one transaction and is truncated by the next
  successful reset instead of being restarted in place.
- **File descriptors:** the guard connection adds 20 descriptors to the
  harness process (one connection over every member). RSS is unchanged
  within noise.
- **Allocation churn is the one cost that rises:** about 1.3–1.4× option 1's
  WAL extend writes and truncations on btrfs, because guarded members are
  later truncated by resets instead of restarted in place. Option 2's
  measurements put a truncation at about 1 ms on ext4 and XFS, so 55–65
  truncations per run cost well under 0.2% of the run. Not re-measured on
  ext4 or XFS for option 3.

### Warm-up

The fixed-rate warm-up p99 is higher for the guard candidates (83–208 ms)
than for option 1 (42–55 ms), and every excess is in the first 15 s
interval. The 1-second probe (`probe-warmup.txt`) shows the slow reads are
in the first 1–2 seconds of every run, option 1 included (272–545 ms):
process startup, before the first guard window. After that, per-second read
p99 is 11–29 ms for both, mostly 12–17 ms. With 16 readers, those 1–2 seconds are enough to
set a 15 s interval's p99, so the warm-up columns compare startup noise,
not the guard. Steady-state figures are the comparison to use. Machine-wide
stalls of 1.5–2 s (seen in option 2) also remain in the whole-run maxima.

## Correctness

- Unit tests: `zig build test-cwal -Dexperimental-cwal`, test-cwal 18 pass
  / 4 skip, test-cwal-hooks 22 pass.
- Crash torture (debug hooks build, `CWAL_GUARD=on`,
  `CWAL_TORTURE_AUTOCKPT=8`):
  - **New `guardcrash` suite**, resets off so every autocheckpoint guards:
    crash and power loss (3 seeds) at every one of the four guard events,
    uncapped, for 2, 3 and 8 files. 176 events, 704 runs, 0 failures. No
    run needed recovery, as expected for a connection that never writes.
  - `nfiles` (commit-boundary crashes, resets off): 0 failures for 2, 3 and
    8 files, and 2,552 recovery crashes with 0 failures.
  - `allevents` (every event of any kind, sampled 1000): 3 and 8 files,
    crash and power loss, 4,000 runs, 0 failures.
  - `ckptpoints` with resets off and with resets on: 0 violations.
  - `readers`, `nreaders`, `nrestart` with option 1's reset first: `RESULT
    PASS`, 0 mixed reads. The `broken` counts in `nrestart` (reads cut off
    while a killed writer recovers) are in the same range as options 1
    and 2.
- Not run with the guard: the metadata power-loss matrix (the 900 s timeout
  stopped it; it does not target guard events), `powerloss`, `ioerr` and
  `recchain`.

## Limitations

- **Read-only transactions.** SQLite runs no commit hook for a transaction
  that never writes, so a guard taken at the start of a transaction that
  ends up read-only is held until the next write or close. In between,
  other connections' TRUNCATE or RESTART checkpoints of that member are
  refused, and PASSIVE checkpoints cannot pass the guard's mark. The
  benchmark writer always writes. A production version should release the
  guard when the transaction ends without writing, or take it only once the
  first write is known.
- **One reader connection per writer.** The guard costs a connection's
  descriptors and page cache. It could be opened with the writer instead of
  lazily, which moves the 1–5 ms open out of the first write.
- **Cap untested under pressure.** The size cap never triggered, so the path
  that falls back to selective admission above it is covered by unit tests
  only.
- **Filesystems.** ext4 and XFS were not re-measured; the extra WAL
  extensions and truncations are the cost to check there.

## Conclusion and next step

Option 3 removes reader waits (0 against 0.35–0.83%), brings steady read
p99 to plain's level, lowers peak and mean WAL, and costs 46–100 µs per
guarded write with no added commit fsync. Keep it as the leading candidate,
option 1 as the fallback.

Before production, in order:

1. Release the guard for transactions that end without writing.
2. Re-measure allocation churn on ext4 and XFS.
3. Run the remaining torture suites (metadata power loss, `powerloss`,
   `ioerr`, `recchain`) with the guard on.
4. Exercise the cap with a reader that holds a snapshot long enough to push
   a member past it.
