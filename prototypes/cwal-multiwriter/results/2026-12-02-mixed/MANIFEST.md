# Multi-writer CWAL prototype: mixed strategies, N3 and 2.0 sizes, 2026-12-02

Raw output behind REPORT.md section 10 (issue #312, MW-1). Source: the
`src/`, `build.zig`, `build.zig.zon`, `mwtest.py` and `model.py` committed
with these files (base commit and environment in `environment.txt`). One
pinned `ReleaseSafe` build of `mw` ran every real-SQLite command; `$BIN` is
that binary and `$WORK` the tmpfs work directory, both replaced in the
output. `T` below stands for `python3 -I mwtest.py --bin $BIN --work $WORK`.

| File | Command (from `prototypes/cwal-multiwriter`) | Work directory | Result |
| --- | --- | --- | --- |
| `directed.out` | `T directed` | tmpfs | 75 of 75 runs as expected |
| `x6.out` | `T directed --only X6 --verbose` | tmpfs | X6 passes; abort counts for 10.5 |
| `mixed-matrix.out` | `T stress --mode mixed --seeds 10 --rounds 12 --txns 200 --writers 3 --members 4` | tmpfs | 0 of 10 seeds with a violation |
| `matrix.out` | `T matrix --seeds 10 --rounds 12 --txns 200` | tmpfs | `declared`, `occ` 0/10; `si` 10/10, `occ_nolock` 4/10 caught |
| `powerloss.out` | `T stress --mode mixed [--mutate X] --faults powerloss,powerloss-at-point --seeds 8 --rounds 6 --txns 200`, for no mutation, `no-markers` and `ne-rule` | tmpfs | mixed 0/8; `no-markers` 3/8, `ne-rule` 8/8 caught |
| `members31.out` | `T stress --mode mixed --members 31 --writers 4 --seeds 5 --rounds 6 --txns 200` | tmpfs | 0 of 5 |
| `handles64.out` | `T stress --mode mixed --writers 8 --idle 56 --members M --seeds 5 --rounds 6 --txns 200`, M = 4 (first 5 lines), then 31 | tmpfs | 0 of 5 each |
| `slots.out` | `T slots --members 4`, then `--members 31` | tmpfs | 64 handles open; the 65th gets `Busy` |
| `fsyncs.out` | `T fsyncs` | tmpfs | 1.00 / 2.00 / 3.00, equal to plain SQLite |
| `model-mixed.txt` | `python3 -u model.py --only-mixed --jobs 2` | none | 56 runs; clean in `mixed` and `mixed-r`, 6 mutations caught; 18.6 min |
| `model-regression.txt` | `python3 -I model.py --mode M --scenario S` for four single-strategy runs | none | state counts equal `results.txt` |

Exit status: the `powerloss.out` mutation runs must fail, so they exited 1;
every other command exited 0. The commands ran one after another from a
script, with the model run in parallel.

Power loss is simulated by the undo journal in `src/mw.zig` (REPORT.md
9.2), not by cutting power.
