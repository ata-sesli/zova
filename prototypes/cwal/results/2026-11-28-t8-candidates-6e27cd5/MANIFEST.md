# T8: fix candidates against the original CWAL (hooks build)

Raw logs: branch archive/cwal-evidence at ded32bb, same path.

- **Base commit** `6e27cd5`, plus uncommitted changes (`source.patch`,
  `environment.txt`):
  - fix C;
  - hooks-only `cwal.experiment` switches;
  - `read_trace` instrumentation of retries and in-window restarts.
- **Binary** for every run:
  `zig build -Doptimize=ReleaseFast -Dimpl=integrated -Dtest-hooks=true -p zig-out-int-hooks`.
- **Driver**: `run.sh <out> label:mode:ckpt_every:ENV=V,...`. Each run:
  - `workload.py`, mixed scenario, 30 writer ops/s, 16 readers × 50 reads/s;
  - 600 s (`repeat-300s/`: 300 s, `DURATION=300`);
  - `--ckpt-samples --check`.
- **Files per run directory:** `workload.out`, `mixed-<mode>-r16.log` (raw
  `wrun` output: `interval`, `ckpt`, `restarts`, `retries`, `experiment`,
  `windows`, `summary` lines), `.check` (`wcheck`, all `ok`).
- `torture-admission-{wait,restart}.out`: `torture.py --only readers
  ckptrace nreaders --files 2 3 4 8 16` on the Debug hooks build with
  `CWAL_ADMISSION` set.
- **Tables:** `../../t8_summary.py --table label=<log> ...`.
- **Report:** `notes/cwal-t8-candidates.md`.

| Run directory | Mode | Harness ckpt every | Environment |
| --- | --- | --- | --- |
| plain | plain | 100 | – |
| orig | cwal | 100 | `CWAL_RETRY=off` |
| fixc | cwal | 100 | `CWAL_RETRY=begin` |
| fixa | cwal | 100 | `CWAL_RETRY=off CWAL_ADMISSION=wait` |
| selective | cwal | 100 | `CWAL_RETRY=off CWAL_ADMISSION=restart` |
| selective-c | cwal | 100 | `CWAL_RETRY=begin CWAL_ADMISSION=restart` |
| selective-c-idle | cwal | 100 | `CWAL_RETRY=idle CWAL_ADMISSION=restart` |
| selective-c-min1000 | cwal | 100 | `CWAL_RETRY=begin CWAL_RETRY_MIN_FRAMES=1000 CWAL_ADMISSION=restart` |
| plain-auto | plain | 0 | `CWAL_AUTO_CKPT=1000` (SQLite autocheckpoint) |
| auto-commit | cwal | 0 | `CWAL_AUTO_CKPT=1000 CWAL_AUTO_AT=commit CWAL_RETRY=off` |
| auto-commit-selective | cwal | 0 | as auto-commit plus `CWAL_ADMISSION=restart` |
| auto-begin-selective | cwal | 0 | `CWAL_AUTO_CKPT=1000 CWAL_AUTO_AT=begin CWAL_RETRY=off CWAL_ADMISSION=restart` |
| repeat-300s/r{1,2}-* | | | plain, orig, sc (= selective-c), plain-auto, abs (= auto-begin-selective); round 2 in reverse order |
