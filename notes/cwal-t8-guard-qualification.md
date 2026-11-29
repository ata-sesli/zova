# CWAL T8 option 3 qualification

Base `1db198f` (option 3 committed as the leading experimental candidate,
option 1 as the fallback). The changes in this report are uncommitted, and
every switch is hooks-only, so production behavior is unchanged. Raw results
are in `prototypes/cwal/results/2026-11-29-t8-guard-qual-1db198f/` (start
with `MANIFEST.md`; tables in `summary.md`).

## Result

| Qualification item | Status |
| --- | --- |
| Guard lifetime for read-only transactions and every exit and error path | Fixed, with one documented gap (empty transactions) |
| Deterministic lifecycle and restart-prevention tests, with mutations | Done: 3 new tests, 8 of 8 mutations fail them |
| Metadata power-loss, `powerloss`, `ioerr`, `recchain` suites | Done, 0 CWAL failures |
| Size-cap fallback under a sustained workload | Exercised (capped 11 times); the fallback brings back option 1's waits |
| WAL allocation overhead on ext4 and XFS | **Not run**: loop images not mounted (script ready) |
| Guard overhead, RSS, fds at 16 and 31 members | Done |
| Checkpoint progress under long-lived readers and sustained writes | Done; no worse than plain or option 1 |

No test exposed a regression in the candidate configuration
(`CWAL_RESET=pending CWAL_GUARD=on`). One configuration that is not the
candidate, the guard with resets disabled, loses 36–44% of writer throughput.
That shows the guard must not run without option 1's reset. Details below.

## Guard lifetime

### Problem

The guard was released after commit phase two, on rollback, at the next
autocheckpoint and on close. SQLite runs no commit hook for a transaction
that does not write, and none for COMMIT or RELEASE of a read-only
transaction or for a read-only autocommit statement. A guard taken before
such a transaction was held until the writer's next write. In that time,
other handles' TRUNCATE and RESTART checkpoints of the member were refused.

### Fix (`src/cwal/cwal.zig`, hooks-only)

- **Primary release point.** Every writer transaction, read-only or not,
  ends its read of each member by releasing its shared WAL read lock (one of
  `WAL_READ_LOCK(0..4)`). The VFS `ioShmLock` now releases the guard when
  the writer's connection drops such a lock.
- **Excluded case.** `walRestartLog` also drops and retakes the read lock,
  inside commit phase one with the WAL write lock held. Those unlocks are
  excluded (`!in_commit and !write_locked[member]`), because releasing there
  would reopen the restart the guard exists to prevent.
- **Secondary release points:**
  - the writer's own checkpoint (it would otherwise be refused by its own
    guard's marks);
  - the commit hook for a commit that wrote nothing (TEMP-only writes);
  - the end of VACUUM.
- **Existing release points kept:** after phase two, on rollback, before
  the next autocheckpoint, and on close.
- **Later release only costs waits.** A transaction committed while one of
  its queries is still stepping keeps its read lock past the commit, so only
  phase two releases the guard. A read that SQLite retries as it begins can
  release the guard early. Releasing early is safe: the member falls back to
  selective admission.
- **Remaining gap.** An empty `BEGIN; COMMIT` takes no lock and runs no
  hook, so the guard stays held until the writer's next checkpoint,
  autocheckpoint or close. A test documents this. The guard then pins a WAL
  that is already fully copied and has no new frames. In Zova, every write
  path calls `autoCheckpoint` first (`src/database/cwal_set.zig`
  `beginStatementWrite`), which releases it.

### Tests (`src/cwal/cwal_tests.zig`)

- **"the writer's guard is released on every transaction exit and error
  path"** (12 cases):
  - write commit;
  - write commit with a query still stepping;
  - read-only COMMIT, ROLLBACK, autocommit SELECT, RELEASE;
  - failed autocommit write;
  - failed write followed by ROLLBACK;
  - a commit refused by the CWAL protocol;
  - TEMP-only commit;
  - the writer's own checkpoint;
  - an empty transaction followed by a checkpoint.

  Each case asserts that the guard is closed, the member is unguarded,
  exactly one release happened, and the integrity check passes.
- **"the guard refuses other handles' WAL restarts until it is released"**:
  another handle's TRUNCATE checkpoint returns BUSY while the guard is held,
  and succeeds after the next commit.
- **"a writer's death releases its guard's read marks"**: a forked writer
  takes the guard and exits without closing. TRUNCATE from the parent is
  BUSY before the exit and OK after it.

Mutation check (`mutate.out`): each mutation must make
`zig build test-cwal -Dexperimental-cwal` fail.

| Mutation | Result |
| --- | --- |
| no release at the read-lock unlock | fails: exit paths, case `read_commit` |
| no restart filter (release inside phase one) | fails: guard snapshot test, restart window opened (expected 0, found 1) |
| no release at the writer's own checkpoint | fails: exit paths, case `writer_checkpoint` |
| no release after a commit that wrote nothing (TEMP-only) | fails: exit paths, case `temp_commit` |
| no release after phase two | fails: exit paths, case `write_commit_open_query` |
| no release on rollback | fails: exit paths, case `refused_commit` |
| snapshot not opened | fails: guard snapshot test, restart prevention and writer death |
| guarded member not skipped in `startPublication` | fails: guard snapshot test (expected 0, found 1) |

Other test runs:

- unmutated baseline: test-cwal 18 pass / 7 skip, test-cwal-hooks 25 pass;
- `zig build test-core -Dexperimental-cwal`: passed (5 min 53 s).

## Torture (debug hooks build, guard on)

Settings: `CWAL_GUARD=on CWAL_TORTURE_AUTOCKPT=8 CWAL_RESET=off`, so every
autocheckpoint that finds a member fully copied takes the guard.

| Suite | Runs | CWAL failures |
| --- | --- | --- |
| `allevents` crash, 3 and 8 files | 2,000 | 0 |
| `allevents` power loss, 3 and 8 files | 2,000 | 0 |
| `recchain` (5 crashes per chain), crash and power loss, 3 and 8 files | 120 | 0 |
| metadata power loss, 3 and 8 files | 1,173 | 0 |
| `powerloss` at every writer event, 3 seeds | 5,424 | 0 |
| power loss during recovery | 12,960 | 0 |
| `ioerr`: ENOSPC, EIO, failed fsync, one-shot and sticky, 2, 3 and 8 files | 918 | 0 |

The plain controls fail as expected:

- `powerloss`: 405 torn pairs;
- `ioerr`: torn transactions in 10 of 13 cases.

Only plain SQLite's multi-file commits tear in these suites.

Timeouts:

- The first `powerloss`/`ioerr` run hit its 1200 s timeout during power loss
  in recovery, after both power-loss matrices had finished.
- The rest ran separately: `ioerr` alone, and the CWAL half of `powerloss`,
  unchanged, through `powerloss-cwal.py`.

## Size cap under a sustained workload

Mixed workload, closed loop 60 s, 16 readers × 50/s, plus one long reader
that holds each snapshot 3 s and pauses 2 s (`cap-gap.sh`, one round). After
each hold the WAL holds about 3 s of writes, well past the cap of 200% of the
autocheckpoint size. The next reset is often refused by a short reader.

| | plain | option 1 | guard, cap 200% | guard, no cap |
| --- | --- | --- | --- | --- |
| write ops/s, % of plain | 100 | 96.3 | 96.4 | 93.1 |
| waiting reads | 0 | 0.27% | 0.27% | 0 |
| guard acquires / capped | – | – | 25 / 11 | 47 / 0 |
| peak WAL, × plain | 1.00 | 0.99 | 1.01 | 0.94 |
| mean WAL, × plain | 1.00 | 0.58 | 0.58 | 0.49 |
| WAL generations | 54 | 60 | 60 | 60 |

- **The fallback works as designed.** Above the cap, the member gets
  selective admission and restarts in its window, as under option 1.
- **What the cap costs.** Its waits (0.27%) are option 1's. With the cap in
  force, the guard is no better than option 1 in the windows that matter
  most, those right after a long reader.
- **What the cap bounds here: nothing.** Uncapped, peak and mean WAL were
  lower, not higher. A guarded member's WAL grows by one transaction, and
  the next successful reset truncates it.
- **Decision for you.** These are single runs; write ops/s differences of 3%
  are within run-to-run noise. They suggest the 200% cap is too low for
  this workload. What the cap really guards against is resets refused many
  times in a row, which the busy-reader test below exercises; there the cap
  was never reached. Whether to raise the cap or keep it as a safety bound
  is your decision. I have not changed it.

## Checkpoint progress under long-lived readers and sustained writes

- **Continuous long readers.** Two long readers each held every snapshot
  5 s, back to back, staggered (`cap.sh`), so an old snapshot is open at
  every moment.
  - No mode ever copies a WAL in full: plain, option 1 and the guard all had
    0 resets attempted, 0 WAL generations, and WAL growth to 384–444 MB in
    60 s.
  - That is SQLite's checkpoint starvation, the same in every mode. The
    guard never engaged (0 acquisitions), because no restart was ever
    pending.
  - Per write op, CWAL accumulates about 104 KB of WAL against plain's
    92 KB. That is about 13% more, the same in option 1, so it is a cost of
    CWAL's commits, not of the guard.
- **Intermittent long reader** (the table above):
  - every CWAL mode reached 60 WAL generations against plain's 54;
  - mean WAL is 0.49–0.58× plain.

  Checkpoints resume after each hold, and the guard does not delay them.

## Guard cost at 16 and 31 members

`nbench`: writer in closed loop, alternating a transaction over 4 random
members with a single-member autocommit (2000-byte rows), 16 readers,
autocheckpoint 200 frames, 30 s per run.

### Readers at 50/s (two interleaved rounds)

| members | | write ops/s | read p99 ms | waits | guard acquires | peak fds | peak RSS MB |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 16 | plain | 105.4 | 0.89 | 0 | – | 564 | 49.8 |
| 16 | option 1 | 97.7 | 0.85 | 0.5 | – | 920 | 48.9 |
| 16 | guard | 95.8 | 0.80 | 1.0 | 4 | 973 | 50.0 |
| 31 | plain | 85.6 | 1.36 | 0 | – | 1089 | 68.8 |
| 31 | option 1 | 88.2 | 1.71 | 8.5 | – | 1700 | 69.8 |
| 31 | guard | 99.6 | 1.20 | 2.0 | 8 | 1798 | 74.3 |

### Readers back to back, candidate configuration (one round)

About 80% of resets are refused here.

| members | | write ops/s | read p99 ms | admission / snapshot waits | guard acquires | capped |
| --- | --- | --- | --- | --- | --- | --- |
| 16 | option 1 | 77.5 | 3.90 | 304 / 3 | – | – |
| 16 | guard 200% | 74.9 | 3.31 | 0 / 2 | 200 | 0 |
| 16 | guard, no cap | 78.8 | 3.31 | 0 / 2 | 202 | 0 |
| 31 | option 1 | 67.0 | 4.78 | 96 / 85 | – | – |
| 31 | guard 200% | 71.0 | 4.78 | 0 / 45 | 168 | 0 |
| 31 | guard, no cap | 64.6 | 4.65 | 0 / 50 | 142 | 0 |

### Measured costs

- **Acquisition.**
  - About 20 µs per guarded member: 22 µs at 16 members and 20 µs at 31,
    from the stress runs, where each acquisition guards 13 and 22 members on
    average.
  - The first acquisition also opens the guard connection: 3.4–13.2 ms at
    16 members, 6.5–22.9 ms at 31, once per writer.
  - Release: about 7 µs per member.
  - In the candidate configuration an acquisition usually guards one member
    (`members` ≈ `acquires`).
- **File descriptors.** The guard connection adds 53 descriptors at 16
  members and 98 at 31, about 3.2 per member. Option 1 against plain is a
  much larger difference (356 and 611), from CWAL's own connections.
- **RSS.** −4.0 to +4.5 MB against option 1 across runs, within
  run-to-run spread.
- **Writer throughput.** No consistent difference from option 1 at either
  member count. Plain's own two rounds at 31 members differ by 20%
  (95.4 and 75.8 ops/s).

### Stress: the guard without option 1's reset

With `CWAL_RESET=off`, every fully copied member is guarded at every
autocheckpoint, and no WAL is ever truncated.

| members | | write ops/s | read p99 ms | admission waits | guard acquires / members | peak WAL MB |
| --- | --- | --- | --- | --- | --- | --- |
| 16 | resets off | 78.0 | 12.98 | 498 | – | 12.8 |
| 16 | resets off + guard | 43.5 | 1.10 | 0 | 945 / 12,658 | 34.5 |
| 31 | resets off | 74.9 | 14.03 | 436 | – | 24.6 |
| 31 | resets off + guard | 47.9 | 1.75 | 0 | 761 / 16,374 | 39.4 |

- **Throughput falls by 36–44%.** The acquisition time itself (about 0.3 s
  in 30 s) does not explain it. In this configuration, every commit to a
  guarded member appends to its WAL (extending the file) instead of
  restarting it in place. Nothing ever truncates those WALs.
- **The candidate does not reach this state.** In the busy-reader runs,
  where 80% of resets are refused, the next autocheckpoint's reset still
  succeeds often enough (53–71 resets per run). Throughput stayed at
  option 1's level.
- **What this means for production.** The guard depends on option 1's
  reset to bound WAL growth. A production version must not enable it
  without the reset. The cap bounds the remaining case, resets refused
  without end.
- **Evidence status.** The append-cost explanation is inferred from the WAL
  sizes and from earlier extend and truncate counts. It was not measured in
  isolation.

## Not done

- **WAL allocation overhead on ext4 and XFS.** The loop images were not
  mounted (`~/cwal-t8/fsimg/mount.sh`, then `chmod o+x /run/media/root`).
  `fs-bench.sh` is ready: plain, option 1 and the guard, 40 s closed loop
  per filesystem, about 7 minutes.
- **Empty transactions.** The guard stays held after `BEGIN; COMMIT` with no
  reads, until the next checkpoint or write. This is documented and tested,
  not fixed. Zova's write paths release it.
- **Single rounds.** The cap, long-reader, stress and busy runs are single
  rounds.
