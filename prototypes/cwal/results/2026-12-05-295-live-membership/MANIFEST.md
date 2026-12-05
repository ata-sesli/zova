# #295 live membership (fix B), 2026-12-05

Evidence for `notes/cwal-live-membership.md` on branch
`work/issue-295-live-membership`: the implementation of fix B, with
step 6's key checkpoint dropped (note section 11.6).

- Source: the commit that adds this directory. Base: `origin/main` at
  `b432a9d`, merged into the branch.
- Host, toolchain and load: `environment.txt`.
- Zig 0.17.0. Test runs used `nice -n 19 eatmydata zig build <step> --summary all`.
  Under eatmydata fsync is a no-op, so these runs cover process crashes,
  not durability. The power-loss sweeps simulate durability in-process
  (`CWAL_POWERLOSS`).
- No storage-format, package, ABI or SQLite version changed. The snap
  page layout moved from 4 to 5 (note decision 4).

| File | Command | Claim it backs |
|---|---|---|
| `zig-test-cwal.out` | `zig build test-cwal` | 121 of 145 pass, 24 skipped (`test-cwal` built without hooks), 0 fail. `test-cwal-membership` (23 of 23) includes these results: <br>- crash and power-loss sweeps of bind, split and unbind: 0 violations;<br>- `no-wal-listing`: caught at 41 crash points;<br>- the live test prints `skip-pending-key: SqliteError` (caught);<br>- `undo-release-early` and `own-release-early`: caught;<br>- `no-prepare-truncate`: caught at `bind-attached` and `bind-window`.<br>The `crash at` and `refused` lines come from the mutated sweeps, where the open is expected to fail. |
| `zig-test-core-c-api.out` | `zig build test-core test-c-api --cache-dir <fresh>` | 410 of 410 pass. A fresh cache dir forces every test to run. The C ABI case "c api manages bound stores for each role" binds, unbinds and splits on a CWAL set while a read-only handle is open; the reader sees each change at its next read. |
| `model-membership.out` | `python3 prototypes/cwal/model.py --model membership` | Variant B is `ok` in `grow`, `bind`, `split`, `unbind`, `rebind` and `shrink`. Each membership mutation is caught in at least one scenario. The variant verdicts are the same as in the run before the key checkpoint was dropped. |
| `model-shrink-probe.out` | `scripts/probe_shrink.py` | `shrink` under B: W2 makes 259 windowless main-only commits. In 34 of them R is reading a cut with S attached, and 12 of those have S's frames in the cut. No invariant breaks. |
| `torture-smoke.out` | `scripts/torture.sh` | `RESULT PASS`, exit 0. Bind and unbind ran at 4 and 30 files, split at 1 file. The caller was killed at every pause point while 2 writers and a reader ran: `mixed=0 check=ok` each time. Up to 16 sampled power-loss points per call and size gave `failures=0`. Churn ran 2 seeds at 4 and 30 files: `ok`. Each reopen runs the driver's I1 to I4 check, `quick_check` on every member and `zova check --deep`. |
| `rust-nextest.out` | see below | Native source synced and checked. 156 tests run, 156 passed, 4 skipped by nextest's default filter. |
| `go-test-cwal.out` | `ZOVA_REQUIRE_CWAL=1 go test -count=1 -run TestCWAL -v .` in `bindings/go`, after `zig build c-abi` | 2 of 2 pass |
| `python-test-commit-protocol.out` | `ZOVA_REQUIRE_CWAL=1 python -m pytest -v tests/test_commit_protocol.py` in `bindings/python`, after `sync-rust-source.sh`, `check-rust-source.sh` and `maturin develop` (debug) | 8 of 8 pass |
| `js-test-commit-protocol.out` | `ZOVA_REQUIRE_CWAL=1 bun test --timeout 30000 tests/commit-protocol.test.ts` in `bindings/javascript`, after `bun run build:native:debug` | 10 of 10 pass |

In each binding, the test that commits across main and a bound store binds,
unbinds and splits on a CWAL set while a read-only handle is open. The
reader sees each change at its next read: the Rust, Go, Python and JS logs
above, and the C ABI case in `zig-test-core-c-api.out`. With
`ZOVA_REQUIRE_CWAL=1`, a build without CWAL fails these tests rather than
skipping them.

Rust run:
1. With Zig 0.17 first on `PATH`, run `bindings/rust/zova-sys/tools/sync-native-source.sh`, then `check-native-source.sh`.
2. Run `ZOVA_REQUIRE_CWAL=1 nice -n 19 eatmydata cargo nextest run --manifest-path bindings/rust/Cargo.toml --workspace`.

Not run locally: the full-size torture (more power-loss seeds, longer
churn), and the Python, Go and JavaScript suites outside their
commit-protocol tests. CI runs them.
