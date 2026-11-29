# CWAL T8 option 3 qualification

Base `1db198f` (option 3 committed as the leading experimental candidate,
option 1 as the fallback); the qualification below was committed as
`aeb99f0`. At `aeb99f0` every switch was hooks-only. The follow-up makes the
resets and the guard the CWAL writer's production behavior (still behind
`-Dexperimental-cwal`). Results are in `prototypes/cwal/results/2026-11-29-t8-guard-qual-1db198f/`
(start with `MANIFEST.md`; tables in `summary.md`; raw logs on branch `archive/cwal-evidence` at `ded32bb`). The follow-up on
`aeb99f0` (decisions, empty transactions, ext4/XFS, production path) is in
[Follow-up after aeb99f0](#follow-up-after-aeb99f0); its ext4/XFS results are
in `prototypes/cwal/results/2026-11-29-t8-guard-fs-aeb99f0/`.

## Result

| Qualification item | Status |
| --- | --- |
| Guard lifetime for read-only transactions and every exit and error path | Fixed; the empty-transaction gap is closed in the follow-up |
| Deterministic lifecycle and restart-prevention tests, with mutations | Done: 3 new tests, 8 of 8 mutations fail them |
| Metadata power-loss, `powerloss`, `ioerr`, `recchain` suites | Done, 0 CWAL failures |
| Size-cap fallback under a sustained workload | Exercised (capped 11 times); the fallback brings back option 1's waits. Follow-up: cap off by default, kept as an option |
| WAL allocation overhead on ext4 and XFS | Done in the follow-up: more extend writes, no measurable cost in throughput or latency |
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
- **Remaining gap (closed in the follow-up, see "Empty transactions: gap
  closed").** An empty `BEGIN; COMMIT` takes no lock and runs no hook, so the guard stays held until the writer's next checkpoint,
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

Mutation check (`mutate.out`, on branch `archive/cwal-evidence` at `ded32bb`): each mutation must make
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
autocheckpoint that finds a member fully copied takes the guard. (The guard
now requires the resets; the follow-up reruns its suites with the resets on
and refused.)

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

## Follow-up after aeb99f0

### Decisions applied (hooks-only)

- **Size cap off by default.** `CWAL_GUARD_MAX_PCT` now defaults to 0, no
  cap. A non-zero value keeps the earlier behavior as an optional policy.
  The measured 200% cap brought back option 1's waits without lowering the
  WAL footprint (see the size-cap table).
- **The guard depends on the resets.** The writer takes the guard only when
  `CWAL_RESET` is not `off` (`experiment.guardActive`). `CWAL_GUARD=on` with
  resets off now behaves as resets off alone. That rules out the 36–44%
  throughput loss of the stress runs.
- **Test fault `CWAL_RESET_REFUSE=1`.** Each reset of a pending restart
  counts as refused by a reader and runs no checkpoint. The unit tests and
  the guard torture use it to keep a restart pending with the resets on, as
  a busy reader would.

### Empty transactions: gap closed

An empty `BEGIN; COMMIT` (or `ROLLBACK`) takes no lock and runs no hook. The
writer now also releases the guard after any statement that leaves it in
autocommit mode:

- `Conn.exec` (`src/cwal/cwal.zig`), for callers of the CWAL connection;
- `endStatementRead` (`src/database/cwal_set.zig`), which Zova's
  `Statement.step` calls after every completed step, for statements run
  through Zova.

Releasing there is always safe: the commit, including phase two, is complete
when the statement returns, and a release that comes early only falls back
to selective admission.

### Tests, mutations and torture

Tests (`src/cwal/cwal_tests.zig`):

- **The exit-path test** has 13 cases: `empty_then_checkpoint` became
  `empty_commit` and `empty_rollback`. The guard must be released by the
  statement that ends the empty transaction.
- **TEMP-only commit, refused commit, and commit with a query still
  stepping** now commit through raw `sqlite3_exec`. With the statement-end
  release, a commit through `Conn.exec` releases the guard before the hook
  under test would. These three cases must exercise the commit hook,
  rollback hook and phase two on their own, as they do for callers that step
  SQLite directly.
- **New tests:**
  - "the guard is taken only with the resets on and has no size cap by
    default": no guard with resets off; guarded and uncapped with resets on
    (refused); capped when `guard_max_pct` is set.
  - "holding the set alone closes the writer's guard connection" (see
    Production path).
  - "the writer guards a member whose WAL reset a reader refused, and the
    window admits readers". This test has no test hooks and runs in both
    builds. A real reader holds read marks at the WAL end, so the writer's
    reset is refused. The writer guards the member, and the next commit
    appends with no restart window. Once the reader ends, the next write
    resets the WAL instead. One subtlety: a reader that begins after a full
    checkpoint reads with read mark 0, which refuses nothing; that is why
    the guard opens snapshots, which never take mark 0.
- Every guard test now runs with the resets on and refused
  (`CWAL_RESET_REFUSE`), as the guard requires.

Mutations (`prototypes/cwal/results/2026-11-29-t8-guard-followup-aeb99f0/`):

- **15 of 15 fail the tests on the final code** (`mutate.out`, on branch `archive/cwal-evidence` at `ded32bb`): the
  earlier 8, adapted to the production path, plus 7 new.
- **Stage 1, the hooks-only decisions** (`mutate-hooks-stage.out`, on the same branch): three
  earlier mutations first survived. They removed the release after a
  TEMP-only commit, after phase two, and on rollback; the statement-end
  release covered the test cases. Committing those cases through raw
  `sqlite3_exec` brought all 12 of that stage back to failing.

| New mutation | Fails |
| --- | --- |
| no statement-end release (`Conn.endStatement`) | exit paths, case `empty_commit` |
| guard taken with resets off | "taken only with the resets on" |
| cap applied by default | guard snapshot test, exit paths |
| refusal fault ignored | guard snapshot test, exit paths |
| `holdAlone` keeps the guard connection | "holding the set alone" |
| guard enabled only with test hooks | production guard test (`test-cwal`, no hooks) |
| resets enabled only with test hooks | production guard test (`test-cwal`, no hooks) |

Not covered by a unit test: the call in `endStatementRead`
(`src/database/cwal_set.zig`). The CWAL test module does not link Zova's
statement layer, and Zova's set tests have no test hooks. It is the same
`Conn.endStatement` that the `empty_commit` case tests through `Conn.exec`.

Torture with the guard (debug hooks build, `CWAL_GUARD=on
CWAL_TORTURE_AUTOCKPT=8 CWAL_RESET=pending CWAL_RESET_REFUSE=1`):

| Suite | Runs | CWAL failures |
| --- | --- | --- |
| `guardcrash`: crash at every guard event, 2, 3 and 8 files | 216 | 0 |
| `guardcrash`: power loss at every guard event, 3 seeds | 648 | 0 |
| `allevents` crash and power loss, 3 and 8 files | 4,000 | 0 |
| `recchain`, crash and power loss, 3 and 8 files | 120 | 0 |
| metadata power loss, 3 and 8 files | 1,239 | 0 |
| `ioerr`, 2, 3 and 8 files | 918 | 0 |

The `powerloss` matrix and power loss during recovery (22 minutes) were not
rerun. The torture binary is the stage-1 build. Stage 2 changes nothing on
these paths under explicit settings: it removes test-hook gating and moves
counters, and it adds the guard close in `holdAlone`, which only disabling
CWAL calls.

### WAL allocation on ext4 and XFS

Mixed workload, closed loop 40 s, warm-up 15 s, 16 readers × 50/s, on ext4
and XFS loop images (on the btrfs disk). Two rounds; the second runs in the
reverse order (`prototypes/cwal/results/2026-11-29-t8-guard-fs-aeb99f0/`).
Mean of the two rounds:

| fs | | write ops/s | write p50 / p95 / p99 ms | waiting reads | WAL extend writes per op | WAL truncate time in 40 s | mean WAL MB |
| --- | --- | --- | --- | --- | --- | --- | --- |
| ext4 | plain | 29.4 | 20.4 / 61.3 / 203.9 | 0 | 8.7 | 11.5 ms | 14.9 |
| ext4 | option 1 | 29.9 | 20.4 / 57.1 / 114.3 | 0.31% | 38.7 | 29.2 ms | 11.8 |
| ext4 | guard, no cap | 28.9 | 21.0 / 58.7 / 186.1 | 0 | 49.1 | 38.5 ms | 10.9 |
| XFS | plain | 32.9 | 18.1 / 54.5 / 140.5 | 0 | 7.6 | 11.1 ms | 15.4 |
| XFS | option 1 | 34.7 | 18.6 / 53.0 / 111.7 | 0.45% | 34.7 | 24.5 ms | 13.0 |
| XFS | guard, no cap | 32.8 | 18.4 / 59.2 / 137.9 | 0 | 48.4 | 30.9 ms | 10.9 |

- **Allocation work rises, with no cost visible in time.** Resetting WALs
  makes each regrow from zero. WAL writes that extend the file rise from
  about 8 per write op (plain) to 35–39 (option 1) and 48–49 (guard). The
  guard resets more often, because its windows admit readers instead of
  restarting in place. Truncation itself costs 25–39 ms in 40 s, under
  0.1% of the run.
- **Throughput, p50 and p95 are unchanged.** All are within 5% of plain on
  both filesystems.
- **p99 is noise at this sample size.** Each run has about 750 writes, so
  p99 is the 8th-worst write. In round 1, both CWAL modes had a higher
  steady p99 than plain. In round 2, plain on ext4 had the highest (203 ms),
  and option 1 and the guard on XFS had the lowest (74 and 81 ms against
  plain's 149). No consistent difference remains across the rounds.
- **The guard keeps the WAL smallest and removes the waits.** Mean WAL is
  0.71–0.73× plain, and no read waited, against option 1's 0.31–0.45%.
- No regression, so no optimization was attempted. One environment caveat:
  the loop images sit on btrfs, so each ext4 or XFS extension also
  allocates in btrfs.

### Production path

The resets (option 1, `pending`) and the guard (option 3) are now the CWAL
writer's behavior in every build (`src/cwal/cwal.zig`):

- **Before each write** (`Conn.autoCheckpoint`, which Zova calls before a
  statement that may write), the writer:
  1. runs the PASSIVE autocheckpoint as before;
  2. resets each fully copied WAL other than main's with a non-blocking
     TRUNCATE checkpoint;
  3. guards each member whose reset a reader refused.

  A member whose snapshot cannot be opened falls back to selective
  admission. Without readers, every reset succeeds and the guard connection
  is never opened.
- **Release points**, all now active without test hooks:
  - the writer's read-lock unlock outside phase one;
  - its own checkpoint;
  - commit with nothing written;
  - phase two and rollback;
  - VACUUM;
  - the end of a statement that leaves the writer in autocommit mode;
  - the next autocheckpoint, `holdAlone`, and close.
- **The cap is `Options.guard_max_pct`** (`u32`, 0 = no cap). Zova does not
  set it. `CWAL_GUARD_MAX_PCT` overrides it in test-hooks builds.
- **Test-hooks builds default to the production behavior.** `CWAL_RESET=off`
  or `CWAL_GUARD=off` turns it off for comparison. With `CWAL_RESET=off`,
  `CWAL_GUARD=on` takes no guard. The `replace` reset mode, `CWAL_RESET_MAIN`,
  `CWAL_PRESSURE_PCT`, `CWAL_RESET_REFUSE` and all counters and timings
  remain hooks-only, so a production build keeps no global counters.
- **Bug found and fixed: `holdAlone`.** Disabling CWAL requires holding
  `-alive` exclusively. The writer's idle guard connection holds `-alive`
  shared on its own descriptor. Once the guard connection had been opened,
  disable would have returned `Busy`. `holdAlone` now closes the guard
  connection first; the next write reopens it.
- **No change to SQLite, the storage format, versions, or the C ABI.** CWAL
  remains behind `-Dexperimental-cwal`, which the generated C and the
  bindings do not include.

### Regression gates (final code)

- `zig build test -Dexperimental-cwal`: 75/75 steps; 956 of 968 tests
  passed, 12 skipped, 0 failed; 12 min 40 s. That includes test-core (254),
  test-cwal (19 pass, 9 skip), test-cwal-hooks (28), test-c-api, and
  test-migration.
- `zig build` (default build, without CWAL): compiles.
- `zig fmt --check` on the changed Zig files and `git diff --check`: clean.
- Not run: the Rust, Python, Go, JavaScript and WASM binding suites and
  `scripts/check-release.sh`. CWAL is not in their builds.
### Checkpoint starvation: a SQLite limitation, not a CWAL cost

With long readers overlapping without a gap, no mode, plain SQLite
included, ever checkpoints a WAL to its end: every checkpoint stops at the
oldest reader's snapshot, so no WAL restarts and the WAL grows without
bound (384–444 MB in 60 s here). This is SQLite's documented checkpoint
starvation. CWAL does not cause it, and neither the resets nor the guard
can relieve it: no restart is ever pending, so neither engages. Two things
are CWAL-specific and are measured separately:

- **WAL volume per write op.** CWAL writes about 104 KB of WAL per op
  against plain's 92 KB (about 13% more, the same with or without the
  guard). That comes from CWAL's commit markers and cross-file commits.
- **Recovery after a hold.** With a gap between long readers, every CWAL
  mode reached more WAL generations than plain (60 against 54) and a lower
  mean WAL size (0.49–0.58× plain).

Applications that keep a snapshot open continuously must expect unbounded
WAL growth in any mode; CWAL adds its 13% per op on top.

## Not done

- **`powerloss` and power loss during recovery** were not rerun after the
  follow-up; they passed with the guard at `aeb99f0`.
- **Single rounds.** The cap, long-reader, stress and busy runs are single
  rounds; ext4/XFS has two.
- **Two release paths have no direct test.** Zova's `endStatementRead` and
  `holdAlone` through `disable` are not exercised at the Zova level. Their
  CWAL-level counterparts are tested.
- **Mount permission.** `o+x` on `/run/media/root` from the ext4/XFS runs
  was removed on 2026-11-29.
