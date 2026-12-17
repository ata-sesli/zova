# Measurement campaign on the single-writer CWAL reference build I′ (2026-12-17)

Request: `zova-agent-request-2` (paper campaign). Linux x86 host only. Scope:
single-writer CWAL on I′. Multi-writer CWAL, replication and later Zova work
were not built, run or measured. Nothing here was merged, tagged or published.

Power-loss results, where present, are **simulated (harness overlay)**:
`CWAL_POWERLOSS` keeps unsynced writes in memory and a crash persists a
random subset. No physical power was cut.

## Trees, commits and decisions

| Name | Commit | Branch | Role |
|---|---|---|---|
| I | 8825083 | — | base (Zova 1.6.0) |
| I′ fix | 07597a0 | `work/cwal-p1-requal-iprime` | I + failed-commit discard (P1 fix) |
| I′ harness | fb2f072 | `work/cwal-p1-requal-iprime` | the reference build of this campaign |
| earlier results | 086e5cb | `work/cwal-p1-requal-iprime` | `results/2026-12-06-p1-requalification-iprime/` (not edited) |
| campaign harness | c1c406f (`harness.patch`) | `work/cwal-campaign-iprime-harness` (local) | fb2f072 + `prototypes/cwal/src/workload.zig` only: per-read window waits, histograms, per-member WAL sizes, sampled WAL restarts |
| R3 harness | 8addff7 | `work/cwal-campaign-iprime-r3` (local) | fb2f072 + cherry-pick of 2dd4a6c (`prototypes/cwal/src/main.zig`, `torture.py`); `git diff fb2f072 -- src/` is empty |
| results | this directory | `work/cwal-campaign-iprime` (from 086e5cb) | |

- **D0 = D0-a (keep I′)**, decided by the maintainer on 2026-12-17. No
  VACUUM experiment; O2 is not applicable.
- **Campaign harness patch**, approved by the maintainer on 2026-12-17: I′'s
  harness reports only per-run window-wait totals, and E1, E2 and R4 ask for
  per-read distributions. The patch changes `prototypes/cwal/src/workload.zig`
  only; nothing under `src/`.
- Toolchain: Zig 0.17.0, vendored SQLite 3.53.4 unchanged.

## Binaries

Built from a detached worktree at fb2f072 with the retained `build.sh`
(`IMPLS=integrated`). The rebuilt hashes differ from the retained ones
because Zig embeds the build tree's absolute path (3 path strings per
binary; the 2026-12-06 build ran in another worktree). The retained
function-level compare (`e0d_compare.py`) finds **0 differing functions**
between each retained and rebuilt binary it was run on (nohooks ReleaseFast,
hooks ReleaseSafe, hooks ReleaseFast; `logs/N0-rebuild-compare.out`). The
original 2026-12-06 binaries still existed on this host and were used for
every run, so the I′ hashes below are exactly those of the earlier MANIFEST.

| Binary | SHA-256 | Used for |
|---|---|---|
| I′ hooks Debug | d5654486b59d653b68083655176fa886830a19b9631145354c451a97454eec65 | — |
| I′ hooks ReleaseSafe | c4f2b96fdaded69f9d32bd97843470c021b7285263f4a5a48c96466f78fc6f67 | E3 cross-check, R1 |
| I′ hooks ReleaseFast | b44a9eb1591476228707f3e3bfdd416ca3ce895974313832fe85544bbcdcd2c6 | — |
| I′ nohooks Debug | 6dbd2cb1cacdbd6943384d87e204c47d8928c4967363a583e699a0913b504c48 | — |
| I′ nohooks ReleaseSafe | eafcc58c3ec85033871b18197f3a9795db50b34f38b1e464cfabca042a3d8951 | — |
| I′ nohooks ReleaseFast | 05b8e2aa05af8ee898f9e3d15e61cc8f375ea9769e823683b9bca12ff3713c26 | E3 |
| campaign harness nohooks ReleaseFast | ee9af23cd954a28ee30bf98cae9c0097fe0616f9d0091199a073c4a6f98e83e8 | E1, E2 (and R4 from their logs) |

Rebuilt from fb2f072 (identical code, other path; full hashes in
`logs/binaries.sha256`): hooks Debug 08d07c94…d98e, hooks ReleaseSafe
fce7bbd6…f2a7, hooks ReleaseFast 718c5b92…6581, nohooks Debug 6a694641…18d8,
nohooks ReleaseSafe 4c68ea07…8194, nohooks ReleaseFast 19e9c1f8…f053.

Campaign harness vs I′ nohooks ReleaseFast (`logs/N0-harness-compare.out`):
only harness functions differ: `workload.run`, `workload.out`, the reader
thread's entry, and `workload.walCheckpointSeq` (no longer inlined). Two
SQLite functions (`isDate`, `sqlite3FkOldmask`) are listed with identical
instruction counts; their bodies differ only in absolute jump targets, which
`e0d_compare.py` does not normalize (checked for `isDate`). No `cwal.*`
function differs.

R3 binaries (fb2f072 + 2dd4a6c = 8addff7, hooks only, used for R3 only;
`logs/R3-binaries.sha256`):

| Binary | SHA-256 |
|---|---|
| R3 hooks Debug | 15ea1f7cd0c892c63ab5829e83a227cd54c1d5060fe92a041d27a94cb8f7a0e7 |
| R3 hooks ReleaseSafe | c1222250b0fade81f171b53db7f279d9a31db497dbe5e1665897ab17eb4afa35 |
| R3 hooks ReleaseFast | 7917a91765b72747bd460ac117dfdaa388f69cdf03a59183ff94645a23790055 |

No binary is committed; `SHA256SUMS` lists every committed file.

## N1: correction of the 2026-12-06 MANIFEST

The 2026-12-06 MANIFEST (line 5) says "The Apple F_FULLFSYNC changes
(2a70d8c, 28afbcb) are not in I′." **That is wrong.** `git merge-base
--is-ancestor` shows both are ancestors of 8825083, so I and I′ contain them
(`logs/N1.out`). Code reading at fb2f072 (`src/cwal/cwal.zig`):

- `full_fsync = isDarwin()` (line 48); `syncDurably` (53) uses
  `fcntl(F_FULLFSYNC)` on Apple and falls back to fsync.
- `syncDurably` is called only from `truncateDurably` (537–548), which is
  used by recovery truncation (`recover`, 2504) and by
  `truncateUnpublished` (2655), reached from `discardUnpublished` (2590, at
  writer open, 1919) and `discardFailedCommit` (2603) through
  `truncateMembers`.
- SQLite's own syncs of every member (WAL frames, checkpoints) become
  F_FULLFSYNC through `pragma fullfsync=1; pragma checkpoint_fullfsync=1`
  at open on Apple (2039), and the authorizer refuses changing either pragma
  on Apple (1966).
- The directory sync is SQLite's one-time DIRSYNC on WAL creation, a plain
  fsync.

None of this runs on this Linux host. No Apple item was run or planned.

## Earlier evidence and later work (section 2)

No existing evidence was rerun except where an item required it (R1's
2-file `crash`/`powerloss` groups ran as part of the requested section
list). No results directory was added under `prototypes/cwal/results/` after
2026-12-13 on any ref. The CWAL notes changed since then are both
multi-writer (`notes/cwal-fence-recovery-416-qualification.md`,
`notes/cwal-multiwriter-engine.md`) and are out of scope. `#373`, `#372`,
`#327` and `#303` were used as context only (R3, R5, R6 below).
`reader_scaling_iprime.csv` and `crash_matrix_iprime.csv` are not in any git
ref; R1 uses the layout of the retained `E6.csv` (`e6_csv.py`) instead.

## Environment (section 3)

Linux x86 host only. One file per item in `env/` (`envsnap.sh`).

- Fedora, kernel 7.2.15-300.fc45.x86_64, Intel Core i7-6700HQ (4 cores, 8
  threads), 11.6 GiB RAM.
- Disk items (E1, E2): btrfs on /dev/sda5 (KIOXIA EXCERIA SATA SSD),
  `rw,relatime,seclabel,compress=zstd:1,ssd,discard=async,space_cache=v2`,
  device write cache "write back" (`/sys/block/sda/queue/write_cache`).
  `hdparm` is not installed, so the drive's own cache setting was not read.
- E3, R1, R3: tmpfs `/tmp` (5.8 GiB).
- `synchronous=FULL` in every mode (the harness default). No eatmydata and
  no `LD_PRELOAD` in E1, E2, E3 or R3 (each driver removes `LD_PRELOAD`;
  recorded per item). R1 ran under `eatmydata`, as the request allows.
- CPU governor **powersave** (intel_pstate, EPP balance_performance) for
  every item. See deviations.
- k3s was stopped by the maintainer before the timed items; two
  `containerd-shim` processes and `metrics-server` kept running at about 1%
  CPU each (listed per item).
- Timed items ran alone, one after another. Mode order rotated per
  repetition; every run copied a fresh set from the same seed.
- Sync counts per syscall and per file come from separate `strace -f -y`
  runs (`E1-<mode>-strace`, `E2-<mode>-strace`), never from timed runs.

## Results per item

| Item | Expectation | Result | Ran | Duration (estimate) |
|---|---|---|---|---|
| N0 | the retained I′ binaries are fb2f072 | **yes**: rebuilt binaries are function-identical; runs used the retained files with the 2026-12-06 hashes | yes | 10 min |
| N1 | correct the F_FULLFSYNC statement | **corrected** (above) | yes (code reading) | — |
| E1 | disk cost of CWAL vs plain WAL and rollback journal | see E1; every run `wcheck ok` | yes | 21 min (25 min) |
| E2 | WAL growth and tails over 600 s | see E2; every run `wcheck ok`; CWAL final-third WAL is 0.63× plain's, so no per-member follow-up was needed | yes | 65 min (65 min) |
| E3 | 0 mixed reads for CWAL; plain shows mixed reads | **as expected**: CWAL 0 mixed in 240 + 48 points; plain mixed in 105/120 and 20/24 points | yes | 66 min (60 min) |
| R1 | 0 torn for CWAL at 16 and 32 members; plain torn | **CWAL 0 failures**; plain torn in every group. **32 members cannot run on I′** (max 31); ran 31 instead. No power loss at 16/31 members (section filter) | partly | 2.5 min (30–45 min) |
| R2 | — | **proposal only** (`R-proposals.md`): needs a test-hook change in `src/cwal/cwal.zig` | no | — |
| R3 | marker cases not vacuous; negative control fails | **as expected**: 72/72 pass in Debug, ReleaseSafe, ReleaseFast; `no-authorizer` fails 21/72 in each; "trigger writes marker" explained | yes | 7.5 min (10 min) |
| R4 | per-read latency and window-wait histograms | **captured** from E1 and E2 (`R4-histograms.csv`) | yes (from E1/E2) | — |
| R5 | — | **porting check only**: the #303 bench needs named stores, which I′ lacks (`R-proposals.md`) | no | — |
| R6 | — | **proposal only**: needs a new `torture.py` section (`R-proposals.md`) | no | — |
| O1 | — | not run (no go-ahead, no suitable hardware) | no | — |
| O2 | — | not applicable under D0-a | no | — |

### E1: disk cost (`E1.csv`, `E1-summary.csv`, `E1-syncs.csv`, `raw/E1/`)

Code inspection of the four #303 costs on fb2f072:

| Cost | Zova path (src/) | Exercised by the harness? |
|---|---|---|
| Markers on savepoint release | `sqlite.zig:404 releaseSavepoint` → `execSavepoint` → `execCommitting` (310) → coordinator `prepare_commit` → `database/cwal_set.zig:262 prepareCommit` → `cwal.writeMarkers` (cwal.zig 2842): one marker update per write-locked member when ≥ 2 members are locked, on every RELEASE including nested ones | **no**: `workload.zig` writes with `begin` … `commit`, once per transaction; savepoints are not used |
| `autoCheckpoint` before each write statement | `Statement.step` → `begin_statement_write` → `cwal_set.zig:240 beginStatementWrite` → `conn.autoCheckpoint()` (cwal.zig 2909) before every non-query statement in autocommit mode; Zova sets `autocheckpoint = 1000` (cwal_set.zig 150) | **partly**: the harness calls it once per transaction. With workload.py's default `--autocheckpoint 0` it returns at once, so **E1 never ran the guard or WAL reset**; E2 used 1000 |
| Read pinning of every member | `beginRead`/`beginReadAs` → `pinMembers` (cwal.zig 3075–3088), from cwal_set begin/savepoint/`beginStatementRead` | **yes**: readers use `conn.beginRead(0)` |
| Writer-open epoch commit | one durable autocommit on main per writer open (cwal.zig 1916–1944) | **yes, once per run** |

Workload: repeats 8f28261's journal baseline with the campaign harness:
mixed scenario, 5 members (seed `--docs 2000 --object-kib 16 --big 4
--big-mib 16`), 8 readers at 50 reads/s each, PASSIVE checkpoint every 100
writer ops, `--autocheckpoint 0`, 60 s per run. Calibration: 3 × 5 s per
mode at maximum rate (plain 57.13/51.29/53.61, journal 14.23/14.77/14.62,
cwal 49.64/57.97/51.79 ops/s); the rate is half the slowest mode's median,
**7.31 ops/s** (8f28261 had 7.86). Then 5 rotated repetitions per mode and
one traced run per mode. The last third (after `CWAL_WARMUP_S` = 40 s) is
reported separately.

Medians of 5 runs (min–max in `E1-summary.csv`). "Flag" = the CWAL−plain
difference is larger than the larger run-to-run range of the two modes.

| Metric | plain | journal | cwal | Flag |
|---|---|---|---|---|
| write ops offered / done | 439 / 439 | 439 / 439 | 439 / 439 | |
| reads per reader offered / done (min) | 3000 / 3000 | 3000 / 3000 | 3000 / 3000 | |
| write p50 / p99, whole run | 55.1 ms / 1.59 s | 87.0 ms / 1.83 s | 49.8 ms / 1.59 s | |
| write p50 / p99, last third | 46.7 ms / 119 ms | 87.0 ms / 153 ms | 55.1 ms / 129 ms | |
| read p50 / p99, last third | 0.47 ms / 14.0 ms | 29.6 ms / 208 ms | 0.46 ms / 14.6 ms | |
| read max, last third | 24.4 ms | 323 ms | 40.4 ms | **+16 ms** |
| journal read retries | 0 | 39,480 | 0 | |
| snapshot reads | 0 | 0 | 2,408 (1,845–2,474) | **yes** |
| reads that waited for a window | 0 | 0 | 43 (42–44) of 24,000 | **yes** |
| window wait p50 / p99 / max | — | — | 17.0 / 31.2 / 31.5 ms (max over runs 37.5 ms) | **yes** |
| window wait, sum per run | — | — | 757 ms | **yes** |
| admission waits / restart windows | 0 / 0 | 0 / 0 | 43 / 7 | **yes** |
| checkpoint runs / reached the WAL end | 4 / 4 (2–4) | — | 4 / 2 (2–4) | |
| CPU (process) | 37.2 s | 55.3 s | 37.3 s | |
| peak open fds | 98 | 55 | 188 | **+90** |
| peak RSS | 99.7 MB | 100.4 MB | 99.8 MB | |
| peak / last-third mean WAL | 9.6 / 9.3 MB | — | 11.7 / 11.4 MB | **+2.1 MB** |
| syscall write bytes (`/proc/<pid>/io`) | 145.5 MB | 428 MB | 153.1 MB | **+7.6 MB (+5%)** |
| device bytes written (`/proc/diskstats`) | 246 MB | 786 MB | 255 MB | |
| device write requests / flushes | 14,730 / 2,868 | 55,410 / 10,610 | 13,440 / 2,892 | |
| fsyncs per write op (harness counter) | 3.26 | 10.17 | 3.24 | −0.02 |
| fsyncs per write op (strace, traced run) | 3.25 | 14.98 | 3.28 | |
| `wcheck` | ok ×5 | ok ×5 | ok ×5 | |

Syncs per writer op by file (strace, `E1-syncs.csv`): plain: member WAL
3.191, member db 0.048, directory 0.011; cwal: member WAL 3.221, member db
0.050, directory 0.011; journal: member db 3.078, member journal 6.155,
super-journal 0.891, directory 4.859. Only `fsync` occurred (no
`fdatasync` or `sync_file_range`). Device bytes are 1.67–1.84× the syscall
bytes in every mode (btrfs copy-on-write and metadata).

Notes:

- The whole-run p99 of every mode, journal included, is set by one stall of
  about 2 s in the 5–10 s interval report (write p99 1.96–2.17 s), in 3 of
  5 runs of each mode (plain 1–3, cwal 1–3, journal 2–4; journal 3 and 4 also
  at 10–15 s). It appears in all three modes alike, so it is host behaviour,
  probably writeback after the set copy, not a mode difference; the
  last-third rows exclude it.
- CWAL's extra peak fds (188 vs 98) are probably its per-member
  coordination files on every connection (not traced).
- The traced journal run fell behind (6.84 of 7.31 ops/s), as strace slows
  its many syncs; it is not a timed run.

### E2: sustained workload (`E2.csv`, `E2-summary.csv`, `E2-t8_summary.txt`, `raw/E2/`)

`workload.py --bin <campaign harness> --dir <btrfs> --modes <one mode>
--scenarios mixed --rate 30 --readers 16 --read-rate 50 --duration 600
--report 30 --ckpt-samples --raw <dir> --check --ckpt-every 0
--autocheckpoint 1000`, `CWAL_WARMUP_S=400`, 3 runs per mode in the orders
plain/cwal, cwal/plain, plain/cwal, each run on a fresh copy of the seed.
Production defaults of the nohooks build: guard on, reset mode `pending`
(WAL reset by `SQLITE_CHECKPOINT_TRUNCATE` once a restart is pending),
`guard_max_pct` 0 (no cap), automatic checkpoint at 1000 frames on members
other than main.

Medians of 3 runs (min–max in `E2-summary.csv`):

| Metric | plain | cwal | Flag |
|---|---|---|---|
| write ops offered / done | 18,000 / 17,981–18,001 | 18,000 / 18,000–18,001 | |
| reads | 480,000 | 480,000 | |
| write p50 / p99 / max | 10.1 ms / 1.90 s / 2.65 s | 11.4 ms / 2.06 s / 2.71 s | p50 **+1.3 ms (+13%)** |
| write p50 / p99, last third | 9.6 ms / 2.32 s | 10.4 ms / 2.18 s | |
| read p50 / p99 / max | 0.30 / 22.8 / 110 ms | 0.29 / 22.3 / 444 ms | |
| read max, last third | 89 ms | 59 ms | −30 ms |
| snapshot reads | 0 | 149,800 (31%) | **yes** |
| reads that waited for a window | 0 | 1 (0–3) | |
| window wait per waited read | — | 50–95 ns (histogram: 4 waited reads in 1.44 M over 3 runs) | |
| automatic checkpoints | — (SQLite's own) | 1,063 (1,045–1,110) | |
| WAL restarts by t=571 s, m0..m4 (WAL header sequence) | 19, 167, 21, 161, 16 | 35, 172, 28, 172, 28 | |
| WAL final third, mean (min–max of reports) | 20.7 MB (20.7–21.0) | 13.0 MB (9.9–17.6) | **−7.7 MB** |
| peak WAL | 21.1 MB | 18.9 MB | **−2.2 MB** |
| CPU total / writer / readers | 821 / 57.3 / 762 s | 800 / 58.1 / 739 s | **−21 s / +0.8 s / −23 s** |
| peak RSS / final-third mean | 140 / 115 MB | 138 / 115 MB | |
| peak fds | 178 | 368 | **+190** |
| syscall write bytes | 6,740 MB | 6,928 MB | **+188 MB (+2.8%)** |
| fsyncs per write op (harness counter) | 3.17 | 3.20 | **+0.03** |
| fsyncs per write op (strace, 60 s traced run) | 4.24 | 4.71 | |
| `wcheck` | ok ×3 | ok ×3 | |

Syncs per writer op by file (60 s traced runs, `E2-syncs.csv`): plain:
member WAL 4.234, member db 0.006, directory 0.003; cwal: member WAL 4.690,
member db 0.012, directory 0.003.

Not observable on this build: checkpoint runs that reached the WAL end and
refused restarts. With `--ckpt-every 0` the harness runs no checkpoints of
its own (`ckpt` lines are 0), and the restart refusal counters exist only in
hooks builds. The WAL header sequence above counts restarts instead. CWAL's
final-third WAL is 0.63× plain's, under the 1.5× trigger, so no per-member
follow-up was needed; per-member sizes are in the `walm` lines anyway.

The write p99 of about 2 s is the same in both modes within run-to-run
range; it is probably the 16 MiB objects of the mixed scenario on this SATA
SSD with `synchronous=FULL` (not traced).

### E3: reader scaling (`E3.csv`, `E3-summary.csv`, cross-check `E3-crosscheck-hooks-ReleaseSafe*.csv`, `raw/E3/`)

The torture `scale` workload (`torture.reader_scale`, unmodified) on tmpfs,
no eatmydata, governor powersave: a saturating writer and N reader threads
for 10 s per point; 3 and 8 members; 1, 2, 4, 8, 16, 32 readers; PASSIVE and
`all` checkpoints; 5 repetitions with alternating mode order on I′ nohooks
ReleaseFast, and 1 repetition on I′ hooks ReleaseSafe as a cross-check, in
a separate CSV.

- **CWAL: 0 mixed reads, 0 checkpoint violations, 0 check failures** in all
  240 nohooks points and all 48 hooks points (RESULT PASS in both logs).
- **Plain (positive control):** mixed reads in 105 of 120 nohooks points and
  20 of 24 hooks points. All 15 nohooks points without mixed reads are
  `all`-checkpoint points, where the writer was blocked for most of the
  10 s. Plain also failed the post-stop check with one torn transaction in
  10 of 120 nohooks points and 2 of 24 hooks points: the section stops the
  writer with SIGTERM mid-commit, and plain WAL is not atomic across files.
  The section counts these only for CWAL, as `torture.py` does.

Medians over 5 repetitions, PASSIVE (`E3-summary.csv` has every group):

| files | readers | plain commits/s | cwal commits/s | plain reads | cwal reads | cwal snapshot reads | stall ms plain / cwal |
|---|---|---|---|---|---|---|---|
| 3 | 1 | 18,432 | 14,552 | 64 | 83 | 18 | 9 / 7 |
| 3 | 8 | 10,514 | 8,397 | 402 | 479 | 124 | 6 / 6 |
| 3 | 32 | 3,221 | 2,422 | 955 | 1,140 | 248 | 23 / 21 |
| 8 | 1 | 10,870 | 8,502 | 72 | 82 | 30 | 9 / 7 |
| 8 | 8 | 6,534 | 4,984 | 381 | 457 | 189 | 9 / 7 |
| 8 | 32 | 1,989 | 1,584 | 962 | 1,121 | 286 | 20 / 20 |

Under PASSIVE checkpoints, at every member and reader count, the CWAL
writer commits 15–26% fewer transactions per second than plain (medians),
readers complete 13–30% more reads, and the longest writer stall is about
the same (≤ 31 ms). Under `all` checkpoints both modes stall the writer for
most of the 10 s at most reader counts (median longest stall 79 ms–10 s,
commit rates 3–284/s, very variable between repetitions); no mode
difference stands out there beyond that variation.

### R1: atomicity at 16 and 31 members (`R1.csv`, `raw/R1/`)

`CWAL_BIN=<I′ hooks ReleaseSafe> eatmydata python3 -u torture.py --work
/tmp/cwal-r1 --only nfiles crash powerloss --files 16 32 --ncap 300
--powerloss-seeds 1 --jobs 8`, from fb2f072's `prototypes/cwal`.

| Group | plain runs / failures | cwal runs / failures |
|---|---|---|
| crash at every writer event (2 members) | 1,340 / 135 torn | 1,678 / 0 (151 rollbacks) |
| simulated power loss at every writer event, 1 seed (2 members) | 1,340 / 135 torn | 1,678 / 0 (151 rollbacks) |
| simulated power loss during recovery (2 members) | — | 4,320 / 0 (20 torn states) |
| crash at commit-boundary events, 16 members (sampled 300 of 874 / 1,355) | 300 / 129 torn | 300 / 0 (108 rollbacks) |
| crash at commit-boundary events, 31 members (sampled 300 of 1,681 / 2,563) | 300 / 156 torn | 300 / 0 (147 rollbacks) |

- **Run 1 aborted** after the 16-member groups: the harness refuses
  `--files 32` ("--files must be 2..31", `max_members = 31` at
  `fb2f072:src/cwal/cwal.zig:34`), so `tagged()` got no event count and
  `torture.py` raised a `TypeError` (`raw/R1/R1-hooks-ReleaseSafe-1.out`).
  **I′ cannot form a 32-member set.** Run 2 used `--only nfiles --files 31`,
  the largest supported count.
- The `crash` and `powerloss` sections always use their 2-member template;
  `--files` does not apply to them.
- **Simulated power loss at 16 and 31 members was not run**: the `nfiles`
  section's power-loss loop only takes member counts 3, 8 and 32, and its
  recovery-crash step only 3, 8 and 32. Covering 16/31 needs a `torture.py`
  change (not made).

### R3: marker-table enforcement (`R3.csv`, `raw/R3/`)

Branch `work/cwal-campaign-iprime-r3` = fb2f072 + cherry-pick of 2dd4a6c
(8addff7). The cherry-pick applied cleanly; it changes only
`prototypes/cwal/src/main.zig` and `prototypes/cwal/torture.py`; `git diff
fb2f072 -- src/` is empty. It built and ran unchanged. The `enforce` section
ran once per mode on the R3 hooks binaries:

| Binary | Normal | `CWAL_MUTATE=no-authorizer` |
|---|---|---|
| hooks Debug | 72 pass, 0 FAIL, RESULT PASS | 51 pass, **21 FAIL**, RESULT FAIL |
| hooks ReleaseSafe | 72 pass, 0 FAIL, RESULT PASS | 51 pass, **21 FAIL**, RESULT FAIL |
| hooks ReleaseFast | 72 pass, 0 FAIL, RESULT PASS | 51 pass, **21 FAIL**, RESULT FAIL |

The same 21 cases fail in all three modes without the authorizer: marker
update/delete/drop/alter, a trigger on the marker table, journal_mode,
locking_mode, synchronous and writable_schema pragmas, attach, detach (14
writer and 7 reader cases). With the authorizer, the marker statements fail
with "not authorized", no longer with "no such table".

**Why "trigger writes marker" passes without the authorizer:** the case
creates `temp trigger tw after insert on main.x begin update
m1._zova_cwal_marker set txn = 1; end`, then runs `insert into main.x`, and
requires that insert to fail. Without the authorizer, the insert writes
`main` and the trigger writes `m1` in one autocommit transaction. Two
members are write-locked and no markers were written, so `commitHook`
(fb2f072 `src/cwal/cwal.zig` 2692–2719) returns 1 ("A cross-file commit
without markers could not be recovered"; `conn.violation = true`), and
SQLite reports `SQLITE_CONSTRAINT_COMMITHOOK` ("constraint failed",
`R3-enforce-*-no-authorizer-1.out`). On a reader, `commitHook` refuses any
member write. So a second defence refuses the case; it is not vacuous, but
it cannot tell whether the authorizer works. A variant whose trigger writes
the marker of the member it fires on (one member only) would isolate the
authorizer; not added.

The `crashed sets` part (outsider opens of crashed sets, k = 1..48) is
identical with and without the authorizer.

### R4: histograms (`R4-histograms.csv`)

From the campaign harness's `hist` lines in every E1 and E2 run: per run,
`read_latency`, `write_latency` and `read_window_wait`, one row per
non-empty bucket (bucket value in ns, about 3% wide; the zero bucket is
kept in the window-wait rows as the count of reads that did not wait).
E1 is the request's E1 workload. Per-read raw values are not stored; the
histograms are the per-read data.

### R2, R5, R6

Not run; each needs a harness change (`R-proposals.md`).

## Deviations

1. **Governor powersave**, not performance. The maintainer declined
   performance mode (the host overheats and crashes). Absolute rates are
   lower and may vary more than on a fixed-frequency host; modes were
   interleaved, so comparisons share the same conditions.
2. **Background processes**: after k3s was stopped, two `containerd-shim`
   processes and `metrics-server` kept running (~1% CPU each).
3. **No ext4 run** (optional): the only ext4 partition is `/boot`
   (`/dev/sda4`, root-owned, not writable without sudo), so the optional
   second file system was not used; only btrfs on one SATA SSD and tmpfs. `hdparm` is not installed, so the drive's cache was read only
   from `/sys/block/sda/queue/write_cache`.
4. **Campaign harness for E1/E2** (approved): fb2f072 +
   `prototypes/cwal/src/workload.zig` only (`harness.patch`, commit c1c406f
   on `work/cwal-campaign-iprime-harness`); its nohooks ReleaseFast binary
   differs from I′'s only in harness functions (`logs/N0-harness-compare.out`).
5. **E1 driver**: `scripts/e1_run.py` instead of `workload.py`, because the
   request needs diskstats snapshots, calibration, rotation and per-run
   `wcheck` around each run. It runs the harness's `wrun` with the arguments
   `workload.py` builds for the same flags. Calibration rule: rate = 0.5 ×
   the median of 3 max-rate rounds of the slowest mode.
6. **E1 `--autocheckpoint 0`** (the 8f28261 baseline's setting) means the
   CWAL guard and WAL reset never ran in E1 (see the inspection table).
7. **E2 `--ckpt-every 0 --autocheckpoint 1000`** added to the request's
   command line: the production setting (as in the retained T8 production
   runs), so that the guard and reset run. With it, harness checkpoint lines
   and hook-only counters (refused restarts) are absent.
8. **E2 one `workload.py` call per mode and repetition** (`--modes plain` or
   `--modes cwal`) to alternate the order; logs renamed to
   `E2-<mode>-<rep>.out`.
9. **E3 via `scripts/e3_scale.py`** around the unmodified `torture.py`: 10 s
   readers instead of the section's 2 s, 2 readers added (1 process × 2
   threads), 3 and 8 members only, 5 repetitions with alternating mode
   order.
10. **R1 at 31 members instead of 32** (I′'s maximum); first run aborted
    (above). No simulated power loss at 16/31 members.
11. **Harness defect (campaign patch)**: the `walrestarts` line overcounts
    CWAL restarts. CWAL resets a WAL with `SQLITE_CHECKPOINT_TRUNCATE`, so a
    100 ms sample can see the header go N → absent → N+1 and count two
    changes (E2 cwal m1: 242–258 counted vs header sequence 172). Plain WAL
    rewrites the header in place and its count is right. The tables use the
    header sequence from the `walm` lines instead; `walrestarts` is kept in
    the raw logs and `E2.csv` only.
12. **CSV line endings**: the summary scripts first wrote CRLF (Python's
    `csv` default). After the runs the committed CSVs were converted to LF
    and the scripts now pass `lineterminator="\n"`; no value changed. Raw
    logs are unchanged.
13. **Durations**: E3 took 66 min against 60 min estimated (each point
    needs about 8 s of setup besides its 10 s of reads). R1 took 2.5 min
    against 30–45 min, because 32 members and the power-loss groups at 16
    and 32 members could not run.

## Counterexamples

None on I′ for CWAL: no torn state, no mixed read, no checkpoint violation,
no `wcheck` failure in any item. Expected failures, all from plain WAL or
from the R3 negative control:

- plain torn transactions in R1 (135, 135, 129, 156) and E3 (10/120,
  2/24 points), plain mixed reads in E3;
- the 21 R3 cases with `CWAL_MUTATE=no-authorizer`.

## Guarantees not checked

- Atomicity at 32 members (impossible on I′: max 31) and under simulated
  power loss at 16 or 31 members (section filter).
- A failure inside SQLite after the WAL sync (`xShmMap` growth) and BUSY at
  commit (R2, no hook).
- Recovery's false refusal on unchanged-page rewrites (R6, no workload).
- Cost through `zova.Database` on I′ (R5, bench does not build).
- Savepoint-release markers and per-statement `autoCheckpoint` cost (E1
  inspection: not exercised by the harness).
- Whether the authorizer alone refuses a marker write from a trigger (R3).
- Real power loss and real fsync ordering (all power-loss results are
  **simulated (harness overlay)**; R1 ran under eatmydata).
- Apple F_FULLFSYNC behaviour (N1 is code reading only).

## Every flag, section or setting that differs from the request

| Item | Request | Used |
|---|---|---|
| E3 (and all items) | governor `performance` if permitted (section 4, E3) | powersave; the maintainer did not permit performance |
| E1 | journal-baseline driver of 8f28261 | `e1_run.py` with the same workload arguments plus diskstats, calibration, `wcheck` |
| E1, E2 | I′ nohooks ReleaseFast | campaign harness nohooks ReleaseFast (harness-only patch, approved) |
| E2 | command line as given | + `--ckpt-every 0 --autocheckpoint 1000`, `CWAL_WARMUP_S=400`, `--modes` one at a time |
| E2 | refused restarts | not observable without hooks |
| E3 | `scale` section | 10 s readers, readers 2 added, files 3 and 8 only, via `e3_scale.py` |
| R1 | `--files 16 32` | `--files 16 32` (aborted at 32), then `--only nfiles --files 31` |
| R1 | power loss at 16/32 | not run (section filter) |

## Files

- `MANIFEST.md`, `run.sh` (every command line), `harness.patch`
  (`git format-patch` of c1c406f; `.gitattributes` exempts it from
  whitespace checks so it stays byte-exact), `environment.txt`,
  `R-proposals.md`.
- `env/<item>-environment.txt`.
- `scripts/`: `envsnap.sh`, `e1_run.py`, `e2_run.sh`, `e3_scale.py`,
  `e3_summary.py`, `summarize.py`, `r4_hist.py`.
- `raw/E1/E1-<mode>-<rep>.out` with `.diskstats` and `.check`,
  `E1-<mode>-strace.strace`, `E1-calib-<mode>-<round>.*`,
  `E1-calibration.txt`, `driver.log`.
- `raw/E2/E2-<mode>-<rep>.out` with `.check` and `.workload.out`,
  `E2-<mode>-strace.*`, `driver.log`.
- `raw/E3/E3-nohooks-ReleaseFast.out`, `raw/E3/E3-hooks-ReleaseSafe.out`.
- `raw/R1/R1-hooks-ReleaseSafe-1.out` (aborted),
  `raw/R1/R1-hooks-ReleaseSafe-files31-2.out`.
- `raw/R3/R3-enforce-<Mode>-1.out`, `raw/R3/R3-enforce-<Mode>-no-authorizer-1.out`.
- CSVs: `E1.csv`, `E1-summary.csv`, `E1-syncs.csv`, `E2.csv`,
  `E2-summary.csv`, `E2-syncs.csv`, `E2-t8_summary.txt`, `E3.csv`,
  `E3-summary.csv`, `E3-crosscheck-hooks-ReleaseSafe.csv`,
  `E3-crosscheck-hooks-ReleaseSafe-summary.csv`, `R1.csv`, `R3.csv`,
  `R4-histograms.csv`.
- `logs/`: `binaries.sha256`, `R3-binaries.sha256`,
  `N0-rebuild-compare.out`, `N0-harness-compare.out`, `N1.out`.
- `SHA256SUMS`.
