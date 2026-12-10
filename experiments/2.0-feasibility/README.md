# Zova 2.0 feasibility evidence (research branch)

This tree is the evidence for the Zova 2.0 roadmap: change tracking, online
index builds and prepared transactions, plus the replication records they
need. It lives on the branch `exp/2.0-feasibility` and is **never merged
into `main`**. The production work is tracked in the 2.0 issues under
#307.

- Baseline: `main` at b318906.
- Code here is experimental. It is not reviewed production code, and it is
  not a starting point for the implementation issues.
- The vendored SQLite is unmodified. Builds with the preupdate hook compile
  the same source with `-DSQLITE_ENABLE_PREUPDATE_HOOK`.
- The reports were copied from maintainer-local notes. Their "nothing is
  committed" lines describe the state when they were written.

## Reports (`reports/`)

| Round | File | Content |
|---|---|---|
| 1 | `zova-2.0-feasibility-report.md` | round 1 consolidated report |
| 1 | `zova-2.0-feasibility-stage1.md` | online index construction (I-B) |
| 1 | `zova-2.0-feasibility-stage2.md` | local durable prepared transactions |
| 1 | `zova-2.0-feasibility-stage3.md` | replicated prepared transactions and promotion (analysis only) |
| 1 | `zova-2.0-feasibility-stage4.md` | transactional key-level change tracking |
| 2 | `zova-2.0-feasibility-r2-report.md` | round 2 consolidated report |
| 2 | `zova-2.0-feasibility-r2-tracking.md` | change tracking: preupdate capture, consumers, retention |
| 2 | `zova-2.0-feasibility-r2-index.md` | online index build, generalized |
| 2 | `zova-2.0-feasibility-r2-prepare.md` | prepared transactions: outcomes, kill matrices |
| 2 | `zova-2.0-feasibility-r2-replication.md` | X1 window, records, promotion simulation |
| 3 | `zova-2.0-feasibility-r3-decisions.md` | isolation cycle, attach limit, node state, base identity, records; decisions D-1 to D-5 and the frozen clarifications (section 7) |
| final | `zova-2.0-implementation-roadmap.md` | approved roadmap: contracts, issues, merge order, acceptance, gates |

Evidence labels in the reports: [D] demonstrated here, [S] established from
source, [R] reasoning, [H] untested hypothesis.

## Code and harnesses

| Path | Round | Purpose |
|---|---|---|
| `src/cwal/cwal.zig` (diff against b318906) | 1-3 | experimental prepare, hold, resolve and outcome paths; the read-hold check (round 3); the `replLive` fix for X1 (round 2); kill, pause and mutation hooks |
| `src/exp_prepare_driver.zig`, `build.zig` step `exp-prepare` | 1-3 | prepared-transaction driver: `create`, `hold`, `prep`, `resolve`, `outcome`, `inspect`, `replprep`, `replopen`, `replcut`, `promosim`, `cycle` |
| `build-sqlite.sh` | 1-2 | builds the unmodified vendored SQLite into `build/` |
| `stage1/ib.c` | 1 | online index build by widening a partial index |
| `stage4/ct.c` | 1 | trigger-based key-level change tracking |
| `stage2-scripts/` | 1 | prepare kill matrix (`kill.sh`), resolve kill matrix (`rkill.sh`), single case (`one.sh`), with logs |
| `round2/nc.c` | 2 | preupdate-hook net-change capture against the trigger oracle |
| `round2/cons.c` | 2 | consumers, retention and expiry |
| `round2/ixg.c` | 2 | generalized online index build, including uniqueness |
| `round2/scripts/rkill2.sh` | 2 | resolution kill matrix with retries |
| `round2/scripts/rwin*.sh` | 2 | X1: an open or cut inside another process's prepare window (`rwin-raw.sh` is the negative control) |
| `round3/scripts/attach-limit-bench.c` | 3 | cost of `SQLITE_MAX_ATTACHED` 30 vs 31 |

## Negative controls

Mutation names are given by `CWAL_MUTATE=<name>` or the driver arguments.
Each one is expected to reproduce the defect its guard prevents.

| Control | Shows | Log |
|---|---|---|
| `prep-read-held-ok` | without the read-hold rule the `cycle` scenario commits a non-serializable history (ALLOWED) | `round3/logs/cycle.log` |
| `repl-live-raw` (`rwin-raw.sh`) | without the X1 fix, a copy path raises `seen` for unpublished frames | `round2/logs/replication.log`, `round2/logs/rwin-raw-processA.log` |
| stage 2 mutations (`kill.sh` 4th argument) | the guards of the prepare and resolve paths | `stage2-scripts/neg.log`, `stage2-scripts/outoforder.log` |
| `no-window-cut` (process B) | a cut that reads window members from the live header fails closed (`ReplicationHistoryDiscontinuity`) | `round2/logs/replication.log` |
| `REPLAY_DROP` | a replay that skips a page is detected (integrity and digest) | `round2/logs/replication.log` |
| `promosim` with main in the write set | a promotion write before the hold rebuild loses rows or corrupts main; this motivated P4 and X3 | `round2/logs/replication.log` |

## Logs and benchmark summaries

- `stage2-scripts/*.log`: stage 2 kill matrices and the `perf-*` summaries
  (unused, prepared, contended).
- `round2/logs/`:
  - `oracle.log`, `probes.log`, `perf.log`, `perf2.log`, `consumer.log`:
    tracking;
  - `ixg.log`, `ixg-unique.log`: index builds;
  - `rkill2*.log`, `r2-outcome-perf.log`: outcomes;
  - `replication.log`, `rwin-*-processA.log`, `suites-replLive.log`:
    replication.
- `round3/logs/`: `cycle.log` and `attach-limit-bench.log`.
- Stage 4 per-case and performance logs were scratch files and were not
  retained. Their results are summarized in the stage 4 report.
- Paths in the logs written as `$SCRATCH` stood for a per-run scratch
  directory.

## Reproducing

The commands below were reconstructed for this README. The exact command
lines of the C prototypes were not recorded.

```sh
# Zig driver (CWAL test hooks enabled)
zig build exp-prepare -Doptimize=ReleaseSafe
experiments/2.0-feasibility/stage2-scripts/kill.sh /tmp/k online <point>
experiments/2.0-feasibility/round2/scripts/rwin.sh /tmp/w commit open
./zig-out/bin/zova-exp-prepare cycle /tmp/c            # add CWAL_MUTATE=prep-read-held-ok for the control

# C prototypes
experiments/2.0-feasibility/build-sqlite.sh
zig cc -O2 -I vendor/sqlite3.53.4 experiments/2.0-feasibility/stage1/ib.c \
  experiments/2.0-feasibility/build/sqlite3.o -o experiments/2.0-feasibility/build/ib
```

Run the scripts from the repository root. `round2/nc.c` is built twice:
against `build/sqlite3.o`, and against a second object compiled with
`-DSQLITE_ENABLE_PREUPDATE_HOOK` (`build/sqlite3-pre.o`, binary `nc-pre`).
The other prototypes use `build/sqlite3.o`.
The attach benchmark compiles the vendored amalgamation twice, with
`SQLITE_MAX_ATTACHED` 30 and 31.

Generated binaries, object files and databases go to `build/`, which this
tree ignores.
