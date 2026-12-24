# Zova 2.0 replication Gate S: qualification plan (#370)

Status: **approved 2026-12-18** with decisions D1–D7 (section 11, also
recorded on #370). Work follows the order in section 10.1. Long runs are
dispatched by lane C.

Written 2026-12-18 against main at 6f929df. Sources:
- #370 (body, the 2026-12-10 and 2026-12-13 comments);
- #369 (Gate A rows and the three passing runs);
- section 11.2 of `notes/zova-2.0-replication-design.md`;
- #301 (T4), #302, #303, #304;
- `src/replication_crash_tests.zig` and the other crash suites;
- `tests/models/replication/` (#441, #443);
- `.github/workflows/ci.yml`, `cwal-arm64.yml` and `replication-gate-a.yml`.

## 1. Ground rules

- **No correctness requirement is waived to reach beta or stable** (#370). A row
  that cannot pass moves the milestone.
- **Long runs go to CI.** A run expected to take more than about 30 minutes goes
  to CI, never to a local machine. Local runs use eatmydata (benchmarks don't)
  and stay under 30 minutes.
- **The new workflow is manual.** Gate S runs in a new
  `.github/workflows/replication-gate-s.yml` that only `workflow_dispatch`
  starts, as Gate A's does. The maintainer starts each run.
  - Gate A's workflow stays unchanged, so its evidence stays reproducible.
  - Each job uploads its logs and a `MANIFEST.md` as the row's retained result.
- **Runners.** The repository is public, so GitHub-hosted runners cost nothing.
  The real limits are:
  - 6 hours per job;
  - roughly 20 concurrent jobs, of which 5 can be macOS.

  The budget in section 10 counts runner-hours, because those occupy the queue
  that ordinary CI also uses.
- **Platforms** (S3, section 5):
  - Linux x86-64 (`ubuntu-latest`) and Linux ARM64 (`ubuntu-24.04-arm`);
  - macOS ARM64 (`macos-latest`);
  - one non-btrfs Linux filesystem: the runners' ext4 (D3);
  - Windows x86-64 before stable only.

  Intel macOS was dropped in #426, so the 2026-12-10 comment's
  "macOS x86_64" is out of date. The comment is otherwise unchanged.
- **Lanes.** Lane S owns the engine, the harnesses and the models. Lane T owns
  the bindings, the CLI, the docs and the workflow files. Section 10.2 lists what
  each lane can do in parallel.

## 2. Summary

| Row | Covered on main | Main gap | Lane | Runner-hours per full run |
|---|---|---|---|---|
| S1 | A2 sweeps: every event, one power-loss seed per event, small fixtures | More seeds per event, larger fixtures, power loss during recovery everywhere, and the durable writes that only have kill sweeps | S, T (workflow) | ≈ 16 |
| S2 | M1 and M2 at A6 bounds; `--s2` and `--k 4` exist, but nobody has run them | M1 at `--s2` is infeasible as written (4.2); retention, acknowledgement and promotion are not modelled | S | ≈ 95 (D2: option A) |
| S3 | Gate A on Linux x86-64 and ARM64 (ext4 runners); CI crash suites on macOS on pushes to main | Gate A rows on macOS ARM64; filesystem not recorded | T (workflow), S (fixes) | ≈ 4 |
| S4 | Nothing: #301 T4 is unimplemented | A replication soak harness and its runs | S, T (report) | ≈ 39 (D4) |
| S5 | A8 (disabled overhead), G10 prepare guards | An enabled-mode benchmark, envelope latency, producer CPU, measured against the approved criteria (section 7) | S, T (report) | ≈ 3 |
| S6 | Kill sweeps and mutations for tokens, retention, promotion, adoption, re-mint | Power loss for these paths (through S1), A3 coverage of tokens and acknowledgements, a P-R5 test (definition (a), D6) | S | included in S1 and A3 |
| PL (2026-12-10) | Power loss for enable and disable, the source state slot, the record store, and prepare files during promotion and enable | Power loss at every event of prepare, resolve and forget; node-state writes; the `-repl` state's cut path | S | included in S1 |
| SC (2026-12-10) | Membership to 30 stores (functional); `commit_modes` with `stores=30` | Replication, crashes and power loss at 31 members; large prepared images; many holds; a large change-tracking backlog | S | ≈ 4 |

## 3. S1: comprehensive power-loss and ENOSPC qualification

**Accept (literal):** "Exhaustive or randomized crash-ordering sweeps over every
durable write, without A2's bounds, on CI. Same properties as A2 over the full
space."

### 3.1 On main

The power-loss model is `overlay.powerLoss` in `src/cwal/cwal.zig`. At a crash
it treats each unsynced write in one of four ways, chosen by the seed:
- the write is dropped;
- the write is kept;
- the first n sectors are kept;
- a random subset of sectors is kept.

Separately, a file created without a directory sync can lose its entry, and an
unsynced deletion or truncation can come back.

These sweeps already run in `test-replication-crash`, through CI's
`Zig crash suites 1/2` and Gate A's `suite` job:

| Durable writes | Test | Seeds per event |
|---|---|---|
| Enable and disable, including P3 | `A2: power loss at every event of an enable and a disable…`, `A2: ENOSPC or EIO at each write or sync…` | 1 (`seed + at`) |
| WAL rename in protect and unprotect | `A2: power lost at a WAL's rename…` and its mutation | 8 (`wal_rename_seeds`) |
| Disable with frames (#527) | `A2: power lost at each file sync of a disable whose WALs held frames…` and its mutation | 8 |
| State-file creation | `A2: an enable interrupted inside the state file's creation…` | 24 (`create_seeds`) |
| Invalidation | `A2: power loss at every event of an invalidation…`, `A2: ENOSPC or EIO at each state write…` | 1 |
| Archives, cut log, retention segments, apply record, envelope store | `A2 archives`, `A2 segments`, `A2 apply record`, `A2 envelope store`, `A2 mutations` | 1 (`sweepCellPowerLoss`); 16 seed sets for mutations |
| Record store (#416) | `#416 record store: power loss, ENOSPC or EIO at each record store operation…`, `…power lost during or after a recovery…`, `…power lost after the first open of an interrupted creation…` | 1, and 8 for the recovery cases |
| Promotion's prepare files | `#416 promotion: power loss at each step from the first prepare file on…` | 1 |
| Source state slot (#493) | `#493 source state: power lost after a handle relied on an unsynced state slot…` | 16 seed sets |
| Enable over prepares | `power loss at each step of an enable over prepares…` (`src/replicated_prepare_reenable_tests.zig`) | 1 |
| Prepare directory sync | `prepare: a dead prepare's sidecar is a vote only once its directory is synced`, `prepare: a prepare in a directory another process left unsynced survives a power loss (8 cases)` | per case |
| Membership | `a bind, a split and an unbind crashed with power loss keep I3 and atomicity`; `torture.py` sections `churn`, `dirsync` (#302), `powerloss`, `nfiles`, `allevents` | `torture.py --powerloss-seeds` (default 3; `t1_native.py` uses 1) |
| CWAL core with several writers | `mw V1`, `mw C3 failed sync` and the torn-commit cases in `src/cwal/mw_process_tests.zig` | per case |

**What "A2's bounds" are, concretely:**
1. Seeds per event are compile-time constants: mostly 1, at most 24. There is no
   knob for raising them.
2. Fixtures are small: 2 to 3 members, a few commits, and pages far smaller than
   the 64 MiB segment size.
3. Power loss *during* a recovery is swept only for the record store.
4. Several durable writes have kill sweeps but no power-loss or ENOSPC sweep
   (3.2).

### 3.2 Durable writes with kill sweeps only

This list comes from reading the test names and the tags they use. Step 1 in
3.3 replaces it with a generated list.

| Durable write | Kill coverage on main |
|---|---|
| Node-state writes (X2, #402): promotion, path adoption, enable and re-mint adoption | `a promotion killed at every event…`, `path adoption killed…` (5 tests), `#402 mutations` |
| Export and bootstrap files (#414) | `an export killed at every event…`, `#414 kills` |
| Retention records: acknowledgements, forgets, expiries | `retention killed at every event…`, `…at each named step` |
| The `-repl` state's cut path (R2, #411): the open set | `#411 recovery: a process killed at every point of a cut…` |
| Prepared sidecars (P1, #401): prepare, resolve, outcome, forget at every event | `prepare: a resolver killed at any point…`, `…killed in its phase two…`, `…an open releases the holds…` |
| Re-mint | `a re-mint stopped after either commit…` (named steps only, no every-event sweep) |
| Standby creation outside the record store | `a standby creation killed at every event…` |

### 3.3 Proposed work

1. **Coverage table (lane S, about 1 day).**
   - Write a script, `scripts/crash-tag-coverage.py`, that lists every
     durable-write tag the engine emits: `raw_file` operations, fault events
     and `CWAL_CRASH_TAG` names in `src/`.
   - For each tag it lists the tests that sweep it with a kill, with power loss,
     and with ENOSPC/EIO.
   - The output is committed as a table in this note.
   - S1 is complete only when every tag has a power-loss sweep and an
     ENOSPC/EIO sweep, or a written reason why it cannot fail that way (for
     example, a file only read).
   - Written reasons for durable writes that get no test hook (decision 1,
     2026-12-18; the coverage table's unmodeled-write list names them):
     - Best-effort cleanups. Each runs after the state that makes its files
       dead is durable, and whatever of them a crash or power loss brings
       back is never read:
       - `replication_export.zig` `removeFiles`: after a failed export. A
         directory without `position` is not a bootstrap, and
         `Standby.create` refuses it (`ReplicationNeedsBootstrap`).
       - `replication_standby.zig` `removeSidecarFiles` and `removeFlatDir`:
         step 8 of a promotion, in `<main>-stores`, after node state
         `promoted` is durable. Nothing reads these files any more.
     - Lock and coordination files:
       - `cwal.zig` `acquireMember` writes the owner's id into `<member>-own`.
         The id is read only by an opener that finds the file's lock held,
         so only while its writer is alive. After a crash or power loss no
         process holds the lock, and the next owner writes the id again.
       - `cwal.zig` `openCoordination` sizes `<main>-snap`, the shared page
         live processes map, with `ftruncate` when it is shorter than a page.
         A power loss that loses the size leaves a short file: the next open
         sizes it again and reads zeros, whose layout is not the current one,
         so its clean-close flag does not count and `recoverAlone` runs a
         full recovery. (The page's own contents are written through the
         mapping, not by a system call, and are outside this list. The
         power-loss model has covered them since #567: each 4 KiB page is
         left as the mapping has it or as an older version writeback may
         have stored, see `snap_model` in `cwal.zig`.)
   - Online index builds (decision 2, 2026-12-18): a written reason for
     power loss, and one ENOSPC/EIO test.
     - `src/online_index.zig` makes no file system call. Every durable step
       of a build, a cancellation or a refusal is one SQLite transaction on
       main, ended by `db.commit()`. The transaction holds the build row,
       the index statement (which stores the coverage), the index entries,
       the build consumer and the tracking. The build writes nothing
       outside those transactions.
     - A power loss therefore keeps or loses whole commits. Every state it
       can leave is a state the kill matrix reaches
       (`online index: a build, cancellation or refusal killed at every
       point…`, on plain WAL and on CWAL). The matrix has kill points on both
       sides of each commit: `oi-batch-commit` and `oi-batch` around a
       batch, `oi-cancel-commit`/`oi-cancel-drop` and `oi-cancel-batch`
       around a cancellation batch, and further points at the declaration
       and the cleanup. After each kill it checks `integrity_check`, then
       resumes or cancels the build to the offline oracle.
     - Whether a commit survives a power loss whole is the commit
       protocol's property, and it is tested there. On CWAL, the CWAL rows
       of 3.1 test it. On plain WAL, SQLite provides it at its default
       `synchronous=FULL`, which Zova does not lower. Plain-WAL files use
       SQLite's default VFS, which has no hooks, so no Zova sweep can drop
       or tear their writes.
     - ENOSPC and EIO: `online index: ENOSPC or EIO at each WAL write and
       sync of a batch or a cancellation commit…`
       (`src/online_index_crash_tests.zig`, CWAL only for the same reason)
       makes each WAL write, and then the WAL sync, fail in turn. It does
       this for a build's third batch and for a cancellation's first
       batch. After each failure it steps the same build again, or reopens
       the database and resumes or cancels the row, and then runs the kill
       matrix's end checks. Its mutation, `commit-failure-ignored` (a batch
       that goes on as if its failed commit had committed), is caught.
   - Failure-only VFS sites with no durable write (group D, 2026-12-19):
     `cwal.zig` `vfsOpen` (`fault.shouldFail("open-db")`/`"open-wal"`)
     and `readThrough` (`"read-db"`/`"read-wal"`).
     - The injected failure fails a database or WAL file's open before the
       real open runs (`SQLITE_CANTOPEN`), or fails a read from one
       (`SQLITE_IOERR_READ`).
     - Neither site writes to any file. A failure there leaves every file as
       the last durable step left it, and SQLite returns the error to its
       caller. Kill and power loss do not apply (n/a in the table).
     - The open's only durable effect, creating the file, is a separate
       site (`open-create`), swept with kills and power loss. A read has no
       durable effect at all.
     - An EIO test for these four tags is optional, and lane C chose to
       skip it.
2. **Seed knob (lane S).**
   - A build option, `-Dpowerloss-seeds=N` (default 1, which keeps CI
     unchanged), multiplies every power-loss sweep's seeds per event.
   - `CWAL_SEED` stays `seed + at`, so seed i of event at is reproducible.
   - With `-Dpowerloss-shard=i/n`, job i of n runs every n-th seed, so the
     sweep spreads over jobs.
   - This also covers the existing constants (8, 16, 24): the knob multiplies
     them too.
3. **New sweeps (lane S)** for the rows of 3.2, each with a mutation that
   removes the sync it relies on, following `A2 mutations`:
   - node-state writes;
   - export and bootstrap files;
   - retention records;
   - the open-set path of a cut;
   - prepare, resolve and forget at every event (not only the directory sync);
   - re-mint at every event.
4. **Power loss during recovery (lane S).** Generalize the record store's "power
   lost during or after a recovery" pattern: a second crash with power loss at
   every event of the recovery that the first crash leaves. This applies to:
   - CWAL recovery under replication;
   - standby redo;
   - promotion repair;
   - prepare release.
5. **Larger fixtures (lane S).** Add a scale mode to the sweep scenarios
   (`-Dpowerloss-scale=large`):
   - 8 members;
   - commits spanning more than one 4 KiB page per member;
   - the history's `segment_limit` (`src/replication_sidecar.zig`, 64 MiB by
     default) lowered in the fixture so that segment roll-over happens inside
     the sweep.

   With the four tear modes, multi-sector writes are where torn writes show.
6. **Randomized combinations (lane S).** One more randomized mode: ENOSPC at a
   random operation, then power loss at a later event of the retry, seeded.
   A2 sweeps each fault alone.
7. **Exhaustive where it is small.** For events with at most 6 unsynced writes,
   enumerate all 4^n outcomes instead of sampling (`-Dpowerloss-exhaustive`).
   Above 6, sample. The log states which events were exhaustive.

**Workflow (lane T):** job `S1` in `replication-gate-s.yml`:
- matrix: `{ubuntu-latest, ubuntu-24.04-arm} × ReleaseSafe × shard 1..8`;
- each shard runs `zig build test-replication-crash test-cwal-membership test-replicated-prepare -Dpowerloss-seeds=16 -Dpowerloss-shard=i/8`, plus the prepare and `mw` power-loss tests;
- one Debug job per architecture at `-Dpowerloss-seeds=2`, because Debug
  catches what ReleaseSafe doesn't (safety checks in more paths);
- the `torture.py` sections `powerloss`, `nfiles`, `dirsync`, `churn` and
  `allevents` at `--powerloss-seeds 16`, one job per architecture.

**Run time (estimate).**
- Gate A's `suite` job takes 23 to 57 minutes per mode and architecture.
  Power-loss and ENOSPC sweeps are a part of that; locally the 7 protect and
  unprotect sweeps take 2 minutes in Debug.
- I estimate 16 seeds per event at about 3 to 4 hours of sweep time per
  architecture in ReleaseSafe, so 8 shards of about 30 minutes each.
- **Step 2 calibrates this before the full run:** one run at `-Dpowerloss-seeds=2`,
  then extrapolation, reported to the maintainer.

**Order:** step 1, step 2, then steps 3 to 7 in any order, then the S1 run.
S6 (section 8) and the PL rows (section 3.4) ride on the same run.

### 3.4 Added power-loss matrices (2026-12-10 comment)

| Matrix | On main | Added by S1 |
|---|---|---|
| CWAL | `torture.py` power-loss sections; `mw` torn-commit tests; enable and disable | More seeds and fixtures (steps 2, 5); power loss during recovery (step 4) |
| Prepared sidecars (P1, #401) | Directory-sync power loss; promotion and enable over prepares | Power loss and ENOSPC at every event of prepare, resolve, outcome and forget (step 3) |
| Node state (X2, #402) | Kills and mutations only | Power loss and ENOSPC at every node-state write (step 3) |
| `-repl` state (R2, #411) | State slot (#493), segments and cut log | The open-set path of a cut, retention records (step 3) |

## 4. S2: extended model checks

**Accept (literal):** at least 3 members and more commits for M1, K ≥ 4 for M2,
plus retention limits, acknowledgement positions and promotion. No violation,
and every mutation caught.

### 4.1 On main

- **M1:** `tests/models/replication/m1_source.py`.
  - A6 bounds: 2 members, 3 commits.
  - Gate A's A6 job takes 5 to 6 minutes.
  - The largest A6 case, `none +io`, takes 346 s and reaches 5.0M states.
  - `--s2` sets 3 members and 5 commits.
- **M2:** `m2_standby.py`.
  - A6 bound: K = 3, 200 histories, 1.07M states, 22 s.
  - `--k 4` is the S2 bound.
- **CI:** the repository checks job runs `--quick` and `--k 2`.
- **Not modelled** (README): retention limits, acknowledgement positions,
  promotion and multi-writer CWAL.

### 4.2 Size of the S2 bounds (short local probes, 2026-12-18)

These are local probes to size the jobs, not evidence. Each ran case `none`
alone on the development machine: CPython 3, one core, capped at 8 minutes
and 3.5 GB.

| Model | Bound | States | Time | Peak memory | Result |
|---|---|---|---|---|---|
| M2 | K = 4 | 14.7M (1,125 histories) | 224 s | 46 MB | finished, ok |
| M1 | 2 members, 2 commits | 35k | 3 s | 24 MB | finished, ok |
| M1 | 2 members, 3 commits (A6) | 856k | 60 s | not measured | Gate A A6 |
| M1 | 3 members, 2 commits | 357k | 42 s | 82 MB | finished, ok |
| M1 | 3 members, 3 commits | > 5.0M seen | 480 s cap | 1.27 GB | not finished |
| M1 | 2 members, 4 commits | > 7.5M seen | 480 s cap | 1.40 GB | not finished |

**Growth.** One more commit multiplies M1's states by about 24 (35k to 856k).
A third member multiplies them by about 10 (35k to 357k). The search keeps
about 250 bytes per seen state: a 128-bit digest in a Python set, plus the
encoded states in the BFS queue. It expands about 9,000 states per second.

**Extrapolation** (fault-free `none`, assuming the growth factors stay
constant; the real numbers may be a few times higher):

| M1 bound | States | CPython time | Memory as written | Memory, compact visited set (16 B per state) |
|---|---|---|---|---|
| 3 members, 3 commits | ≈ 9M | ≈ 15–20 min | ≈ 2.2 GB | ≈ 0.2 GB |
| 3 members, 4 commits | ≈ 200M | ≈ 6–8 h | ≈ 50 GB | ≈ 3–5 GB |
| 3 members, 5 commits (`--s2` as written) | ≈ 5,000M | ≈ 1 week | ≈ 1.2 TB | ≈ 80–120 GB |

**I/O-fault cases** are larger. At A6 bounds `none +io` has 5.8× the states
of `none` (4.97M vs 856k); the `h10` cases have about half of `none`'s.

**Conclusions:**
- **M2 at K = 4 fits easily:** `none` takes 4 minutes; each mutation stops at
  its first violation, so its time is at most `none`'s. The whole of M2 at
  K = 4 is at most about 35 minutes in one job.
- **M1 at `--s2` (3 members, 5 commits) is not feasible** on a GitHub-hosted
  runner (4 vCPU and 16 GB on `ubuntu-latest`), in any implementation that
  keeps the visited set in memory.
- **M1 at 3 members and 4 commits is feasible** only with a compact visited
  set and a disk-backed queue, and needs more than one 6-hour job in CPython.
- **M1 at 3 members and 3 commits** fits as written for `none`. For
  `none +io` (≈ 50M states, ≈ 12 GB as written) it needs the compact
  visited set.

The S2 text asks for "≥ 3 members and more commits" than A6. A6 used 3
commits, so 3 members and 4 commits is the smallest bound that meets it
literally. `--s2`'s 5 commits is more than the text asks.

**D2 (approved): option A.** M1 runs at 3 members and 4 commits for every
case, the I/O-fault cases included, and `--s2` becomes 4 commits. Cases whose
A6 definition sets fewer commits (`none, copy-lag limit 2`, `none +2io`,
`h10 +reader`, and the mutation cases that set commits) keep their own commit
count, at 3 members.

### 4.3 Proposed work

1. **A faster explorer for M1 and M2 (lane S).** This changes only the search
   loop (`explore` in `m1_source.py`, 30 lines); the model's rules are
   untouched:
   - the visited set becomes a fixed open-addressing table of 128-bit digests
     in one `bytearray` (16 B per state, sized from `--max-states`);
   - BFS levels are written to and read from files, so the queue lives on disk;
   - `--progress` already exists; the jobs use it;
   - optionally the jobs run under PyPy (`actions/setup-python` offers it). A
     measured speed-up decides whether it is used.

   Check: the same state counts as the current explorer at A6 bounds, for
   every case. This is the parity test, and it runs in the existing CI models
   job.
2. **Splitting a case across jobs (lane S), if needed.** `--split i/n` explores
   only the subtrees whose first action's index is ≡ i mod n. It is sound:
   every path starts with one first action. States that two subtrees share are
   explored twice, which wastes time but loses nothing. This is used only if
   one case does not fit a 6-hour job.
3. **M1 and M2 at the S2 bounds**: M1 at 3 members and 4 commits (D2), one job
   per case, split where step 2 needs it; M2 at `--k 4`, one job.
4. **New model M3: retention and acknowledgements (lane S).** It follows the
   retention code in `src/replication_sidecar.zig` and `Database.acknowledge`
   and `forgetStandby` in `src/zova.zig`:
   - up to 3 registered standbys acknowledging (received, applied) positions;
   - the 32-name limit, reduced to 3;
   - the retention limit in segments;
   - expiry of laggards, crash-safe;
   - no-standby retention: the segment holding the last cut;
   - export registration;
   - a crash at every step.

   Checks:
   - no envelope that a registered, unexpired standby still needs is deleted;
   - positions never move back;
   - an expiry is durable before any segment it frees is deleted;
   - `HistoryMismatch` for an acknowledgement of another history.

   One mutation per rule. Bounds are chosen so that `none` finishes within
   1 hour on a runner, and the chosen bounds and state counts are recorded.
5. **Promotion in M2 (lane S).** A `promote` action follows
   `src/replication_standby.zig`'s promotion and the node state:
   - promotion mints a new history;
   - the old history's last applied position is returned;
   - open prepares are carried;
   - path adoption keeps invariant P.

   It can crash at every step and be repeated. Checks:
   - the promoted set equals the cut of the last applied k;
   - no prepare is lost or duplicated;
   - no file of the old source is routed.

   One mutation per rule, for example "promote before redo" and "adopt before
   the commit". It runs at K = 4, or K = 3 if K = 4 with promotion exceeds
   1 hour; that bound is recorded and goes to the maintainer.
6. **Multi-writer:** out of S2's literal text, so not added. A3 covers it with
   processes.

**Workflow (lane T):** job `S2` in `replication-gate-s.yml`:
- a matrix over model × case (× split) on `ubuntu-latest`;
- `timeout-minutes: 350`;
- each job uploads its state count, time and peak memory.

**Run time (estimate, with steps 1 and 2):**
- M1 at 3 members and 4 commits:
  - fault-free and `h10` cases: about 6 to 8 CPU-hours each, which is 2 jobs
    each;
  - I/O-fault cases at the same bound: about 35 to 50 CPU-hours each, which is
    8 to 10 jobs each (D2: option A).
- The 7 mutation cases stop at their first violation (minutes).
- M2: 35 minutes. M3 and promotion: about 1 hour each.

A case that does not finish within its budget goes to the maintainer with its
growth curve. I do not lower a bound myself.

## 5. S3: platforms and filesystems

**Accept (literal):** A1 to A8 pass on every supported platform and on at least
one non-btrfs Linux filesystem.

### 5.1 Platform list

The list is taken from `qualified` in `src/database/cwal_set.zig` (Linux and
macOS, x86_64 and aarch64), minus Intel macOS, which #426 removed:

| Platform | Runner | When |
|---|---|---|
| Linux x86-64 | `ubuntu-latest` | before beta |
| Linux ARM64 | `ubuntu-24.04-arm` | before beta |
| macOS ARM64 (APFS) | `macos-latest` | before beta |
| Windows x86-64 (NTFS) | `windows-latest` | before stable, after #304 and #305 |
| macOS x86-64 | none | out of date in the 2026-12-10 comment: not supported since #426 |

### 5.2 Filesystems

- **ext4 is already non-btrfs.** GitHub's Ubuntu runners put the workspace on
  ext4, so every Gate A run is already on a non-btrfs filesystem. Gate A's
  `host.txt` doesn't record it: the S3 jobs add `df -T .` and `findmnt -T .`
  to `host.txt`, so the evidence shows the filesystem.
- **No XFS** (D3): ext4 is the qualified non-btrfs Linux filesystem.
- **btrfs** is the development machine's filesystem: covered by local runs,
  never by CI.

### 5.3 Proposed work (lane T, with lane S for any failure)

A job group `S3` in `replication-gate-s.yml` runs Gate A's jobs, unchanged in
content, on more platforms.

**macOS ARM64:**
- `suite` (A1–A4, A7) in Debug and ReleaseSafe;
- `sqlite-invariants` (A5);
- `disabled-overhead` (A8).
- A4 needs the v1.6.0 macOS CLI (`zova-v1.6.0-macos-arm64-cli.tar.gz`, which
  exists) and a `sqlite3` CLI (the system one).
- A6 is platform-independent and runs once, in S2.

**Also:** record the filesystem in every job's `host.txt`.

**Run time:** macOS jobs run about 1.5× Linux. Main's CI on 6f929df took
50 minutes for `Zig crash suites 1` on macOS, against 34 on x86-64. So:
- `suite` on macOS: about 60 to 90 minutes per mode;
- A5: about 30 minutes;
- A8: about 10 minutes.

**Windows (before stable):** the same job group with `windows-latest`, once
#304 lands and #305 has its harness adaptation (`TerminateProcess` exit codes).
Not planned in detail here.

## 6. S4: endurance

**Accept (literal):** "Long soak runs with producer, writer and standby kills,
membership churn, VACUUM, retention limits and promotion, extending #301's T4
harness. No property violation; bounded resource growth."

### 6.1 On main

#301 T4 is open and unimplemented.

**Harness pieces that exist:**
- `prototypes/cwal/torture.py` with the membership driver
  (`src/test_cwal_membership_driver.zig`):
  - process kills, `churn`, power loss;
  - `prep-writer`, which enables and disables replication between prepares;
  - `check`, which verifies I1 to I4.
- `src/replicated_prepare_process_tests.zig`: every role as its own process,
  killed throughout: a source writer taking a coordinator's commands, the
  producer, a shipper, and the real applier behind a socket. It also runs
  promotion and re-enable.

**Not in either:**
- a time-bounded soak;
- resource sampling;
- VACUUM;
- retention limits reached on purpose;
- repeated promotion cycles.

### 6.2 Proposed work

**Harness (lane S).** Extend the membership driver and add a `soak` section to
`torture.py`. #301 asks for no new harness; T4 itself (counters, long reader,
plain soak) is #301's work and stays there.

1. **New driver commands:**
   - `producer DIR MS`: runs `replication.Producer` until killed;
   - `ship SRC STAGE`: copies new envelopes to a staging directory, as
     `replicated_prepare_process_tests`' shipper does;
   - `apply STANDBY STAGE`: a `replication.Standby` receive-and-apply loop that
     acknowledges positions back to the source;
   - `promote STANDBY`;
   - `vacuum DIR`;
   - `limits DIR COPYLAG RETENTION`: sets small limits through the options
     API.
2. **The `soak` section** runs:
   - writers (`writer`, 1 and 4 processes);
   - one producer;
   - one shipper;
   - one or two standbys;
   - churn (bind and unbind every 5 minutes, as #301 asks);
   - VACUUM every 10 minutes;
   - a promotion cycle every 20 minutes. The standby is promoted, replication
     is enabled on it, a new standby is bootstrapped from its export, and the
     old source becomes the next standby by bootstrap. This is the A → B → C
     chain of `promotion A to B to C`.
3. **Kills:** every 30 to 90 seconds (seeded), SIGKILL one random role among
   writer, producer, shipper and applier, and restart it.
4. **Limits:**
   - copy-lag and retention limits low enough to be reached every few minutes
     (for example 64 MiB and 256 MiB);
   - one standby paused on purpose, so it expires and is re-bootstrapped.
5. **Checks**, every 5 minutes and at the end:
   - a reader process on each standby sees only cuts and never steps back
     (P-R1, P-R2);
   - after a quiesce, the source history replays to the source files (A3's
     check);
   - `zova check --deep` on source and standbys;
   - every acknowledged write (`ack <key>`) is present after the end;
   - every promotion keeps the prepares it carried.
6. **Sampling** every 10 seconds, written as CSV:
   - per member: WAL bytes;
   - history bytes;
   - envelope-store bytes;
   - RSS and open file descriptors of each long-lived process;
   - producer CPU time;
   - checkpoint completion.
7. **Bounded growth** follows #301's pass rule: each metric levels off, and the
   least-squares slope over the last third is within noise; the slopes are
   recorded.
8. **Progress** printed every minute. Expected run time and disk use are stated
   before launch.

**Configurations:**
- (a) main + 3 stores with 1 writer;
- (b) the same with 4 writers;
- (c) main + 30 stores with 1 writer.

**Report (lane T):** `scripts/soak-report.py` turns the CSV into slopes and a
`MANIFEST.md`.

**Runs:**
1. Calibration (lane S): 1 hour of (a) on `ubuntu-latest`. This is a CI run,
   not local: it exceeds 30 minutes.
2. Final: each configuration for 5.5 hours (D4), within the 6-hour job
   limit, on x86-64 and ARM64.
3. One macOS run of (a).

**Workflow (lane T):** job group `S4` in `replication-gate-s.yml`, with inputs
for configuration and minutes.

**Run time:** 5.5 hours × 3 configurations × 2 architectures = 33 runner-hours,
plus 5.5 hours on macOS. The 1-hour calibration first.

## 7. S5: performance acceptance criteria (approved, D5)

The maintainer approved these criteria on 2026-12-18 (D5). Existing approved
limits are never relaxed:
- **P-S6, disabled overhead within noise:** A8's method, `scripts/gate-a-a8.sh`
  against `e12d6f3`.
- **G10**, the six p50 ratio guards in `bench/replicated_prepare_418.md`:
  - prepare and resolution with replication on/off ≤ 1.15×;
  - confirmed prepare at 1 ms ≤ 1.50×;
  - confirmed resolution at 1 ms ≤ 2.50×;
  - both at 50 ms ≤ 1.25×.

### 7.1 Metrics and thresholds

All are measured with the method in 7.2. "Enabled" means replication enabled
with the producer running; "disabled" means the same set with replication
disabled.

| # | Metric | Shapes | Proposed threshold |
|---|---|---|---|
| P1 | Commit throughput, closed loop, enabled ÷ disabled | `single-main`, `cross-4` (main + 3 stores), `batch-4` (1,000 rows); `synchronous=FULL` and `NORMAL` | ≥ 0.90 |
| P2 | Commit latency p50, enabled ÷ disabled | as P1 | ≤ 1.15; p99 reported, not gated |
| P3 | Envelope latency: commit return → envelope available to the shipper (the cut), at the default interval | `single-main`, `cross-4`, at 10%, 50% and 90% of the closed-loop rate | p50 ≤ interval + 10 ms; p99 ≤ 2 × interval + 50 ms |
| P4 | End-to-end latency: commit return → standby applied (in-memory transport, as G10) | as P3 | reported, not gated (it includes the standby's fsyncs) |
| P5 | Producer CPU at idle, set open, no commits, 60 s | main + 3 stores | ≤ 1% of one core |
| P6 | Producer CPU under load, at the closed-loop rate of P1 | as P1 | ≤ 15% of one core |
| P7 | Copy-lag stability: WAL bytes not yet copied, under the closed-loop writer for 10 minutes | `cross-4` | bounded; never reaches the 1 GiB default copy-lag limit (no `ReplicationBackpressure` at the default limits) |

**The default minimum cut interval** (provisionally 50 ms, F6):
- Measure P3, P5 and P6 at 10, 25, 50 and 100 ms.
- 50 ms stays if it meets P3 and P6 and no shorter interval improves P3's p50
  by more than half while keeping P6.
- Otherwise the data goes to the maintainer with a proposed value.
- The interval is never changed without the maintainer's approval.

### 7.2 Method

**Harness (lane S):** extend `bench/commit_modes.zig`:
- `point` gets `replication=enabled|disabled` and `cut_interval_ms=N`;
- `enabled` starts the producer in a separate process (its own rusage gives
  P5 and P6);
- envelope latency is the time from a commit's return to the producer's
  announcement of the cut that contains it. The producer logs `(k, cut time)`;
  commits are matched by their token position.
- P4 reuses `src/replicated_prepare_benchmark.zig`'s in-memory transport.
- `scripts/bench-commit-modes.sh` gets the matching `ONLY=replication` matrix.

**Hardware:** `ubuntu-latest` (x86-64) and `ubuntu-24.04-arm`; for reference
only, `macos-latest` and the development machine (btrfs, not gated).

**Filesystem:** the runners' ext4 only, on x86-64 and ARM64 (D5). No XFS loop
mount.

**Noise:** shared runners are noisy.
- Each comparison interleaves enabled and disabled points, as A8 does.
- At least 10 repetitions; the median of the per-repetition medians is gated
  and the spread is reported.
- A gate that fails on one runner is rerun once on a fresh runner. Two
  failures fail the gate.

**Report (lane T):** `scripts/analyze-commit-modes-303.py` gets the S5
summary, and the results go to `bench/` with a `MANIFEST.md`.

**Run time:** about 1.5 hours per architecture, so about 3 runner-hours.

## 8. S6: P-R5 and the parts not prototyped

**Accept (literal):** "Their properties hold under A1–A3 and S1."

| Part | A1 (kills) on main | A2/S1 (power loss) | A3 (writer processes) |
|---|---|---|---|
| Exact position reads (P-R5) | `readers in other processes see only cuts and never step back while the applier is killed` checks P-R1 and P-R2 from data, not a position read with a snapshot; `readPositions` reads the sidecar's positions, not tied to a read | none | none |
| Commit tokens | `#418 mutations`, `replication_token_tests.zig`, `replication_prepare_token_tests.zig` | through S1 step 3, the cut path | none: A3 takes no tokens |
| Acknowledgements | `retention killed at every event: acknowledgements, forgets and expiries are durable…` | S1 step 3, retention records | none |
| Retention for unacknowledged standbys | the retention kill tests; `no registered standby: the history keeps only the segment that holds the last cut` | `A2 segments` (retention cell) | none |
| Promotion and path rewriting | promotion and path adoption kill tests (8), `#406 mutations`, `#416 promotion: killed at every event…` | `#416 promotion: power loss…` (prepare files only); node state through S1 step 3 | none |
| Discontinuity detection, re-mint (F10) | `replication_history_tests.zig` (discontinuity at open, re-mint refused with prepares, re-mint stopped after either commit) | re-mint through S1 step 3 | none |

### Proposed work (lane S)

1. **A3 with tokens and acknowledgements.** Extend
   `A3: writer processes and a producer process…` (`src/replication_history_tests.zig`):
   - each writer process takes a token after each commit;
   - a standby process applies and acknowledges;
   - check that every token's position covers its commit (P-S3 for tokens);
   - check that `Standby.wait` on a token returns only when applied ≥ the
     token's k;
   - check that acknowledgements never move back.
2. **A3 with promotion.** After the writers stop, promote the standby and check
   the promoted set against the last applied cut.
3. **Re-mint at every event:** a kill sweep (A1) as well as S1's power-loss
   sweep.
4. **P-R5** needs a testable definition, because no API returns a position
   together with a read snapshot. D6 approved option (a), with no API change:
   - (a) P-R5 holds as "a read transaction started after `Standby.wait`
     returned for position k sees every commit that k's token covers, and
     `Standby.positions` read inside a read transaction equals the cut that
     transaction reads". The test is a reader process doing that, under A1
     kills and S1.
   - (b), an API that returns the applied position of a read snapshot, was
     not chosen.

**Run time:** inside the S1 run and the A3 tests; no separate budget.

## 9. Scale (2026-12-10 comment)

| Item | On main | Proposed work (lane S) | Accept |
|---|---|---|---|
| 30 stores | `a set grows from main alone to 30 stores with a reader open…`; `commit_modes` `stores=30` | Enable and disable, export, standby creation, promotion and an A3 run on main + 30 stores; enable/disable and promotion kill sweeps at 31 members, events sampled every n-th; S4 configuration (c) | A1 and A2 properties at 31 members |
| Large prepared images | none above a few pages | A prepare whose image per member is large (D7: 256 MiB on one member, 31 × 8 MiB across all), then export, standby import, promotion and resolution, with kills and power loss at sampled events | Holds and votes survive; outcome exact; disk use reported |
| Many concurrent holds | functional prepare tests | Every member of a 31-member set held by an open prepare at once, under enable, export, promotion and A3 writer load; then 10,000 prepare and resolve cycles. The engine's limit on holds per member is to be confirmed by reading `src/cwal/prepare.zig` before the test is written. | No lost or duplicated hold; Busy as documented (#438) |
| Change-tracking backlog under backpressure (C3, #408) | `backpressure refuses tracked writes only above a hard limit…`, `a backpressure refusal undoes the refused statement only…`, `backpressure reaches the caller as TrackingBackpressure…` | A consumer that stops until the backlog reaches the hard limit (D7: 1 GiB), with replication enabled, then a crash and power loss at sampled events, then catch-up | Refusals only above the limit; no tracked change lost; backlog drains; replication unaffected |

**Workflow (lane T):** job `SC` in `replication-gate-s.yml`, on
`ubuntu-latest` and `ubuntu-24.04-arm`, ReleaseSafe. About 1 hour each, so
about 4 runner-hours with the Debug pass. The disk need, up to about 15 GiB, is
stated in the job, and the runner has room.

## 10. Order, parallel work and CI budget

### 10.1 Order

0. #536 and main's SQLite invariants job green. If either fails, that is fixed
   first.
1. **In parallel:**
   - lane T: `replication-gate-s.yml` with the S3 group (Gate A's jobs on macOS
     ARM64) and the filesystem in `host.txt`;
   - lane S: S1 step 1 (coverage table) and step 2 (seed knob), then S2
     step 1 (faster explorer, with its parity test at A6 bounds). One PR per
     step.
2. **First CI run:** S3 on macOS. Early evidence: it needs no new harness.
3. **Lane S:** S1 steps 3 to 7, S6 items 1 to 3, scale tests. Meanwhile lane T
   writes the S1, S2 and SC jobs and `scripts/soak-report.py`.
4. **Lane S:** S2 model work (M3, promotion in M2). Meanwhile, the S1
   calibration run (`-Dpowerloss-seeds=2`), then the full S1 run.
5. **Lane S:** S4 harness, then the 1-hour calibration run, then the final
   soak runs.
6. **S5** (criteria approved, D5): lane S extends `commit_modes`, lane T the
   report, then the runs.
7. **Final:** one complete Gate S run on a single main commit, every row. That
   run is the evidence for beta. Rows S3-Windows and the release-candidate
   rerun follow before stable.

### 10.2 Parallel lanes

| Lane S (engine, harnesses, models) | Lane T (bindings, CLI, docs, workflows) |
|---|---|
| S1 steps 1–7, new sweeps and mutations | `replication-gate-s.yml`: groups S1, S2, S3, S4, S5, SC with shards and inputs |
| S2: M1/M2 at S2 bounds, M3, promotion in M2 | S3: macOS job (v1.6.0 macOS CLI, system `sqlite3`), `host.txt` filesystem |
| S4: driver commands, `torture.py soak` | `scripts/soak-report.py`, S5 summary in `analyze-commit-modes-303.py` |
| S5: `commit_modes` enabled mode, producer process, envelope latency | Docs: the measured S5 numbers in `docs/replication.md`, once approved |
| S6: A3 with tokens, acknowledgements, promotion; re-mint sweep | CLI: `zova check --deep` in the soak checks is used as is |
| Scale tests | Bindings: no Gate S row needs binding work before beta; the freeze is #366's |

Conflicts: lane S works in `src/` (outside `src/cli/`), `tests/models/`,
`prototypes/cwal/` and `bench/`. Lane T works in `.github/workflows/`,
`scripts/` and `docs/`. Those sets don't overlap.

### 10.3 CI budget (estimates)

| Row | Jobs per full run | Runner-hours per full run | Runs planned | Total |
|---|---|---|---|---|
| S1 | 2 arch × 8 shards × ~0.5 h + 2 Debug × ~1 h + 2 torture × ~1 h | ≈ 12–16 | calibration (≈ 2) + 1 full + 1 in the final run | ≈ 34 |
| S2 | M1: 15 cases, the large ones split over 2–10 jobs; M2, M3, promotion: one job each | ≈ 95 (D2: option A) | 1 + final | ≈ 190 |
| S3 | macOS: suite × 2 modes (~1.5 h), A5 (0.5 h), A8 (0.2 h) | ≈ 4 | 1 + final | ≈ 8 |
| S4 | 3 configs × 2 arch × 5.5 h + macOS 5.5 h | ≈ 39 | calibration (1) + 1 final | ≈ 40 |
| S5 | 2 arch × 1.5 h, ext4 | ≈ 3 | 1 (+1 if a gate fails once) | ≈ 3–6 |
| SC | 2 arch × (1 h + Debug 1 h) | ≈ 4 | 1 + final | ≈ 8 |
| **Total** | | | | **≈ 285 runner-hours**, of which macOS ≈ 14 |

**Scheduling:**
- Every run is a manual dispatch started by the maintainer, never on push.
- The S1, S2 and SC groups run on weekdays outside ordinary CI peaks.
- S4's 5.5-hour jobs run one configuration at a time, so ordinary PR CI keeps
  runners: 2 at a time (x86-64 and ARM64).
- macOS jobs run at most 2 at a time, because the 5-job macOS concurrency is
  shared with PR CI.
- The final Gate S run is about 160 runner-hours (S2 at option A is about 95
  of them) over roughly two to three days of wall time.
- Lane C dispatches every long run; lane S states the run and its estimated
  runner-hours first.

**#517:** every Gate S job on ARM64 is checked for the `forgetPrepared` Busy
stall reports (at 20 s and 60 s). A recurrence goes to lane C at once, with the
log, and isn't investigated in Gate S.

## 11. Decisions (approved 2026-12-18)

The maintainer approved the plan with these decisions, recorded on #370:

- **D1 (S1):** 16 seeds per event, all four tear modes, plus exhaustive
  enumeration for events with at most 6 unsynced writes, after the coverage
  table shows every durable write swept.
- **D2 (S2):** option A. M1 at 3 members and 4 commits for every case, the
  I/O-fault cases included. `--s2` becomes 4 commits.
- **D3 (S3):** ext4 only (the runners' filesystem); no XFS.
- **D4 (S4):** 5.5 hours per configuration on x86-64 and ARM64, plus one macOS
  run.
- **D5 (S5):** P1–P7 and the cut-interval rule approved. Measured on ext4 on
  x86-64 and ARM64; no XFS loop mount. G10 and P-S6 (A8's limit) unchanged.
- **D6 (S6):** P-R5 definition (a), no API change.
- **D7 (scale):** the proposed sizes: 256 MiB prepared image on one member,
  31 × 8 MiB across all members, every member held at once plus 10,000
  prepare and resolve cycles, a 1 GiB change-tracking backlog.
