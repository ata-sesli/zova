# macOS verification of integrated CWAL at 96405a6, 2026-11-27

Raw logs: branch archive/cwal-evidence at ded32bb, same path.

- Purpose: native macOS check of the integrated CWAL work (`src/cwal`,
  `src/database/cwal_set.zig`, phase 5 maintenance and CLI inspection, and the
  Darwin `F_FULLFSYNC` changes `2a70d8c` and `28afbcb`). This run tests the
  engine and CLI, not the prototype binary; it is kept here beside the other
  macOS runs.
- Source: `96405a6` on `work/cwal-prototype`, unmodified, checked out as a
  detached worktree on the external disk so that `std.testing.tmpDir` scratch
  (`.zig-cache/tmp` under the build root) stayed off the internal disk. This
  branch (`work/cwal-macos-t1`) does not contain that commit's source.
- Host: Apple M1, macOS 15.7.8, see `HOST.txt`. All builds, caches and scratch
  on APFS on an external USB solid-state disk. Heavy jobs ran one at a time.
- Linux reference: `notes/cwal-integration-260.md` gives no pass counts for
  these steps, so there is no Linux column.

## Results

| Log | Claim it backs |
|---|---|
| `logs/test.log` | `zig build test`: 66/66 steps, 876/906 tests passed, 30 skipped |
| `logs/test-cwalflag.log` | `zig build test -Dexperimental-cwal`: 75/75 steps, 933/936 passed, 3 skipped (all in `test-extensions`); `test-core` 253/253 |
| `logs/test-cwal-Debug.log`, `-ReleaseSafe.log`, `-ReleaseFast.log` | `zig build test-cwal test-cwal-hooks -Dexperimental-cwal`: 15/15 per variant in each mode, 0 skipped. The Debug log shows cached steps only, because both variants had just run inside `test-cwalflag.log` |
| `logs/test-c-api.log` | `zig build test-c-api -Dexperimental-cwal`: 64/64, 0 skipped |
| `logs/rust-check-before.log`, `rust-sync.log`, `rust-check-after.log` | The fresh worktree had no git-ignored native snapshot (check exit 1, not drift); after `sync-native-source.sh` the check passed with no output |
| `logs/rust-nextest.log` | `cargo nextest run` in `bindings/rust`: 129 run, 129 passed, 4 skipped |
| `logs/go-test.log` | `go test ./...` in `bindings/go`: ok. 71 passed, 3 skipped, counted from a `-v` run that was not kept |
| `logs/cli-closed.log` | Closed CWAL set: `info`, `check`, `check --deep`, `doctor`, `salvage --dry-run`, `salvage`, `backup`, `compact`, `reclaim` and `check` of the three outputs all `[exit 0]`. The top of this file is damaged, see the note below |
| `logs/cli/cwal-*.txt`, `logs/cli/plain-*.txt` | Per-command output on the CWAL set and on an equal plain WAL set |
| `logs/output-markers.log` | `salvage`, `backup` and `compact` outputs: `application_id` 0, no `_zova_cwal_marker` table, no `commit_protocol` key. The source main has `0x5A435731`, the table and the key |
| `logs/hold.log`, `logs/cli/held-*.txt` | With a writer held open in a second process: `info`, `check`, `check --deep`, `doctor`, `doctor --json`, `backup` exit 0 as readers (`cwal_handle: reader`, `cwal_writer_present: true`); `reclaim` and `compact` fail with `open failed: Busy` (exit 3). The writer committed afterwards and exited 0 |
| `logs/sync-commit.log` | Between the `commit-begin` and `commit-end` marks: 2 `F_FULLFSYNC` (one per member WAL), 0 `fsync` |
| `logs/sync-enable.log` | Between the `enable-begin` and `enable-end` marks: 15 `F_FULLFSYNC` (main WAL 9, main 2, store WAL 3, store 1) and 3 plain `fsync`, all on the containing directory (shown by its name, `enable`) |

The Darwin tests are `a CWAL set syncs with F_FULLFSYNC on Apple platforms`
(`src/cwal/cwal_tests.zig`, in `test-cwal` and `test-cwal-hooks`) and
`enabling syncs with F_FULLFSYNC on Apple platforms`
(`src/database_cwal_set_tests.zig`, in `test-core`). Both ran: those steps
report 0 skipped with the flag.

## How the CLI and sync steps were driven

The CLI cannot enable CWAL, write across members or hold a writer open, so
`scripts/driver.zig` did that through the Zig API. It was placed in the
external worktree as `src/kv_tests_verify_tmp.zig`, imported from a replaced
`src/test_kv_root.zig`, built with `zig build test-kv -Dexperimental-cwal
-Doptimize=ReleaseSafe`, and the resulting test binary was run with
`VERIFY_MODE` and `VERIFY_DIR`. Neither file was ever in the repository. The
CLI was built ReleaseSafe with `-Dexperimental-cwal`.

Sync calls were counted in that unmodified test binary with
`scripts/interpose.c` (`cc -dynamiclib`, loaded with `DYLD_INSERT_LIBRARIES`),
which reports every `fsync` and every `fcntl` `F_FULLFSYNC` or
`F_BARRIERFSYNC` with the file's base name.

`binaries/SHA256SUMS` covers the driver test binary and the interposer. The
`zova` CLI binary was not hashed before the worktree was removed.

## Notes

- `logs/cli-closed.log` was written with `zova ... >> log`. On macOS the CLI
  writes redirected output at offset 0 instead of appending
  (ata-sesli/zova#272), so command output overwrote the start of the file.
  The `$ zova ...` and `[exit N]` lines written by the shell survive from
  `salvage --dry-run` onwards; the exit codes of `info`, `check`,
  `check --deep` and `doctor` are not in this file and were read from the
  terminal (all 0). The intact outputs are in `logs/cli/`, written with `>`.
- `logs/output-markers.log` was produced on 2026-11-29 by reading the retained
  output files with `sqlite3` (`immutable=1`); it repeats a check made during
  the run whose output was not saved.
- `scripts/driver.zig` was restored from the session record after the
  worktree was removed; it is the text that was written to the worktree.

## Findings

- Confirmed: the only plain `fsync` left in CWAL mode is SQLite's directory
  sync after creating a file, `full_fsync(dirfd, 0, 0)` in `unixSync`
  (`vendor/sqlite3.53.4/sqlite3.c`), which ignores `PRAGMA fullfsync`. Seen 3
  times in one enable and twice at a CWAL open that creates WAL files. Whether
  this can lose a new `-wal` directory entry after a power cut was not tested.
- Confirmed, not CWAL: ata-sesli/zova#272 (append redirection).
- Suspected, not CWAL: ata-sesli/zova#273. `salvage` of a main bound to a
  vector store reports `copied_vector_collections: 1`, `copied_vectors: 0`
  with no issue, on the CWAL and the plain set alike
  (`logs/cli/cwal-salvage.txt`, `logs/cli/plain-salvage.txt`).

## What this run does not cover

- JavaScript, Python and WASM bindings. Rust and Go were built from the
  default native source, without `-Dexperimental-cwal`.
- `extension list` and `extension info` beside a live writer.
- The internal APFS disk, and what any disk keeps after a real power cut.
- One host, one run of each step.
