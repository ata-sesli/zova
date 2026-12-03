# #314 multi-writer engine: gate and torture evidence

Base: origin/main `87dcbaf`, the engine before #314. Candidate: the commit
that adds this directory. Host and filesystems: `environment.txt` (8 CPUs,
btrfs on `/home`, tmpfs on `/tmp`). Conclusions:
`notes/cwal-multiwriter-engine-qualification.md`.

## Single-writer gate

- `gate.sh BASE_BIN MW_BIN TMPFS_DIR DISK_DIR [REPS]`: `gbench` built with
  `-Dimpl=integrated -Doptimize=ReleaseFast` against each engine, engines
  alternating, 5 repetitions.
- `gate-tmpfs.log`, `gate-disk.log`: the candidate with range reservations.
- `gate-tmpfs-prerange.log`, `gate-disk-prerange.log`: the same before the
  range request (per-byte `R[s]` locks).
- `gate-disk-paired.log`: 1/main and 8/main, 10 alternating pairs.

The gate binary was built before the statement-fence and close fixes below.
Neither touches the commit path a single writer measures here (the statement
check compares one more mask; the close fix runs at close).

## Torture

Work directories on btrfs: the session tmpfs has a 4.7 GB user quota, which
broke an earlier run with `EDQUOT` (`firstrun-failures.out` is from that
run; only its `failures` section completed).

- `baseline.sh`, `rest.sh`: the engine before #314
  (`-Dimpl=integrated -Dtest-hooks=true`, this commit's harness), sections
  that failed on the candidate's first run. `baseline-*.out`.
- `torture.sh`: every section on the candidate. Only `crash.out` (crash and
  recovery, PASS) completed; `powerloss.out` was stopped by request after
  996 of 4254 runs with no failure. Long torture runs belong to CI
  (`.github/workflows/cwal-arm64.yml`), not to a local host.
- `failures-before-close-fix.out`: `ioerr solosync ioerrreaders` on the
  candidate before the close fix: one CWAL failure (8 files, `sync-wal` EIO,
  recovery refused). The fix and its directed test are in the note.
- `failures.out`: the same sections after the close and statement-fence
  fixes, 356 s: PASS, every CWAL row `failures=0` (plain rows are the
  control and fail as in the baseline).
- `solosync-fix.out`, `mut-statement-ignores-fence.out`: `solosync` with the
  statement-fence fix (PASS) and with its mutation (FAIL, caught).

| Section (baseline) | Result | Reason |
| --- | --- | --- |
| core | PASS | |
| nsections | timeout at 7200 s in `nsemcrash` | harness duration |
| concurrency | PASS | |
| checkpoints | PASS | |
| failures | PASS | |
| guards | FAIL | `guardcrash`: the build has no T8 guard events (`events=0`) |
| enforcement | FAIL | R3 delay points and "live plain write" |
