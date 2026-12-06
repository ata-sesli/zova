# Replication prototype (Zova 2.0)

Prototype for `notes/zova-2.0-replication-design.md`, section 7: experiments
E1-E6 and models M1-M2. It is not production code and adds no public API.
Results and findings: `REPORT.md`. Retained outputs: `results/`.

Production `src/` and vendored SQLite are unchanged. The engine changes live
in a scratch worktree of `89b6aa9` and are kept here as a patch.

## Layout

| Path | What |
|---|---|
| `engine/engine.patch` | `git diff 89b6aa9 -- build.zig src` of the scratch tree: CWAL hooks (`src/cwal/cwal.zig`), the `cwal-2-repl` protocol value, the build steps `repl-proto` and `repl-standby`, and the wrapper TU replacing the build's SQLite TU. |
| `engine/engine-followup.patch` | Follow-up changes on top of `engine.patch` (incremental, `patch -p1`): monotonic trace stamps, checkpoint and inline-copy timing, the commit WAL hook that wakes the producer, the `bindrace` and producer build steps, benchmark knobs `SPIKE_US`, `COMMIT_GAP_US`, `REPL_PRODUCER_THREAD`. `engine.patch` is unchanged. |
| `engine/repl.zig` | Source side: replication state file, producer lease, cuts, copier (`copyTo`), history segments, the restart gate, last-close rule, invalidation, fault hooks for E5. |
| `c/zova_apply.c`, `c/zova_apply.h` | Approach (b): the write-only page module in a wrapper TU that `#include`s the unmodified `sqlite3.c`. |
| `src/repl_tool.zig` | `zova-repl`: `create`, `enable`, `status`, `produce`, `workload`, `e5` and other prototype commands. |
| `src/producer.zig` | The producer loop shared by `zova-repl produce` (own process) and the benchmark's producer thread: poll mode, and wake mode with a minimum cut interval (follow-up C). |
| `src/repl_standby.zig` | `zova-repl-standby`: envelope intake, apply, apply record, redo, recovery, readers and crash points for E4. |
| `e1/` | Refusal matrix: v1.6.0, `89b6aa9` and the prototype against a replication-enabled set, every open path, file hashes before and after. |
| `e2/` | Apply module test in C against the wrapper TU with `SQLITE_DEBUG`: byte replay, write set, cache coherence, error injection. |
| `e3/` | Source history under a concurrent workload with 1, 2 and 4 members, producer kills, a no-producer phase, offline replay against page hashes. |
| `e4/` | Standby crash matrix: envelope classes crossed with crash points, recovery hazards, live readers. |
| `e5/` | Retention gate and invalidation: the three policies, bypass paths (H8), crashes around the invalidation write (H12), adoption fault. |
| `e6/` | Commit cost against `89b6aa9`: baseline, disabled, enabled without a producer, enabled with a polling producer. |
| `followup/` | Follow-up investigations (`REPORT.md` section 7): `member_guard.py` (A), `bindrace.zig` and `run_bindrace.sh` (B), `run_wake.sh` and `summarize_wake.py` (C), `run_spikes.sh`, `spikes.py`, `run_fsync_check.sh` and `fsync_match.py` (D), `add_steps.py` (adds the `bindrace` step to a plain `89b6aa9` tree for B's baseline). |
| `model/m1_source.py` | M1: explicit-state model of the source with mutations. |
| `model/m2_standby.py` | M2: explicit-state model of standby apply, redo and recovery with mutations. |
| `setup.sh`, `sync.sh` | Recreate the scratch tree and build the tools. |

## Running

Zig 0.17. Outputs go to `$OUT` (default `~/.cache/zova-repl-proto-out`).

```bash
TREE=~/.cache/zova-repl-proto ./setup.sh
```

```bash
eatmydata python3 e1/run_e1.py
```

```bash
eatmydata ./e2/run.sh
```

```bash
eatmydata ./e3/run_e3.sh
```

E4 takes its envelopes from an E3 history:

```bash
python3 e4/gen_envelopes.py ~/.cache/zova-repl-proto-out/e3/m1/m.zova-repl ~/.cache/zova-repl-proto-out/e4/env-m1
```

```bash
eatmydata python3 e4/run_e4.py ~/.cache/zova-repl-proto-out/bproto/bin/zova-repl-standby ~/.cache/zova-repl-proto-out/e4/env-m1 ~/.cache/zova-repl-proto-out/e4/work
```

```bash
eatmydata python3 e5/run_e5.py ~/.cache/zova-repl-proto-out/bproto/bin/zova-repl ~/.cache/zova-repl-proto-out/e5
```

E6 is a benchmark and runs without eatmydata:

```bash
./e6/run_e6.sh 5 3
```

```bash
python3 model/m1_source.py
```

```bash
python3 model/m2_standby.py 3
```

Follow-ups (section 7 of `REPORT.md`). A needs E1's drivers; B's baseline
needs a plain `89b6aa9` tree at `~/.cache/zova-repl-base` prepared with
`followup/add_steps.py`, and the tool built in both trees with
`zig build bindrace -p ~/.cache/zova-repl-proto-out/fb/base` (base tree) and
`-p ~/.cache/zova-repl-proto-out/fb/proto` (prototype tree). C and D are
benchmarks and run without eatmydata:

```bash
eatmydata python3 followup/member_guard.py
```

```bash
./followup/run_bindrace.sh 6 base-scan base-light base-none proto-scan
```

```bash
./followup/run_wake.sh 3 3
```

```bash
./followup/run_spikes.sh 8 3
```

```bash
./followup/run_fsync_check.sh 4 3
```

`e1/run_e1.py` also needs the v1.6.0 and `89b6aa9` builds under `$OUT/b160`
and `$OUT/b89` (C library and CLI). Every run is bounded to a few minutes;
none is a torture or qualification run.
