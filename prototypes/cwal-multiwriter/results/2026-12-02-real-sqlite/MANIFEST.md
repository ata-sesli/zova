# Real-SQLite multi-writer CWAL prototype: results of 2026-12-02

Raw output behind REPORT.md section 9.3. Source: the `src/`, `build.zig`,
`build.zig.zon` and `mwtest.py` committed with these files (base commit and
environment in `environment.txt`). Work-directory paths in the output are
replaced by `$WORK`.

| File | Command (from `prototypes/cwal-multiwriter`) | Work directory | Result |
| --- | --- | --- | --- |
| `directed.out` | `python3 -I mwtest.py --bin $OUT/bin/mw --work $WORK directed` | tmpfs | 55 of 55 runs as expected |
| `matrix.out` | `... matrix --seeds 10 --rounds 12 --txns 200` | tmpfs | `declared`, `occ` 0/10 seeds with a violation; `si` 10/10, `occ_nolock` 7/10 caught |
| `powerloss.out` | `... stress --mode M [--mutate X] --faults powerloss,powerloss-at-point --seeds 8 --rounds 6 --txns 200` for `declared`, `occ`, `occ --mutate no-markers`, `occ --mutate ne-rule` | tmpfs | correct modes 0/8; `no-markers` 2/8, `ne-rule` 8/8 caught |
| `fsyncs.out` | `... fsyncs` | tmpfs | 1.00 / 2.00 / 3.00 fsyncs per commit, equal to plain SQLite |
| `throughput.out` | `... --work <disk dir> throughput --txns 300` | btrfs, SATA SSD | see REPORT.md 9.3 |
| `independent.out` | `./bench-independent.sh $OUT/bin/mw <disk dir> 300 3` | btrfs, SATA SSD | disk ceiling without the protocol |

`independent.out` was produced by the same loop run inline; the script
packages that loop unchanged.

Exit status: `powerloss.out` came from a loop whose last run (`ne-rule`)
must fail, so the loop exited 1; every other command exited 0.

Power loss is simulated by the undo journal in `src/mw.zig` (REPORT.md
9.2), not by cutting power.
