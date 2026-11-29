# Bound-store management in every binding, and CWAL across files, 2026-11-29

Raw logs: branch archive/cwal-evidence at ded32bb, same path.

- Purpose: verify the bound-store management calls in the Rust, Python,
  JavaScript and Go bindings, and rerun each binding's CWAL tests against a
  `-Dexperimental-cwal` library with the bound store created and bound
  through those calls instead of the `zova` CLI (`ZOVA_TEST_CLI`).
- Source: `work/cwal-prototype` at `d73da40` (the C ABI calls from `dfdde2b`,
  version 1.6.0) plus the two commits made with this folder: the bindings,
  then the CWAL test changes.
- Host: Fedora, Linux 7.2.15-300.fc45.x86_64, 8 cores, Zig 0.17.0, Bun,
  uv with maturin and pytest, Go with cgo, cargo-nextest.
- Libraries (`SHA256SUMS`): `default-prefix` is
  `zig build c-abi -Doptimize=ReleaseFast -Denable-dynamic-extensions=false`;
  `prefix` is the same with `-Dexperimental-cwal`. Both install the same
  `zova.h`.

The scripts are copied as run; they write logs named `<name>-3.log`, saved
here without the `-3`.

## Claims and the logs that back them

| Log | Claim it backs |
|---|---|
| `sync-gen.log` | `tools/sync-rust-source.sh` regenerated the linux-x64 native C and the Python snapshot; `check-rust-source.sh` passed; `check-generated-c.sh` passed (symbol comparison, generated-C smoke, GCC probe) |
| `step3-bindings.log`, `py-test.log`, `js-test.log`, `js-typecheck.log` | Against the default library: Python 82 passed, 4 skipped (3 CWAL tests skip as unsupported, 1 plugin fixture); JavaScript 97 pass, 1 skip, 0 fail; `bun run typecheck` passes; the WASM parity check accepts the new names (193 checked) |
| `zig-test-default.log`, `zig-test-cwal.log`, `gates.log` | `zig build test` exits 0 without CWAL (11m00s) and with `-Dexperimental-cwal` (10m13s). `--summary failures` prints no counts |
| `rust-cwal.log` | Rust workspace against the CWAL library: 134 passed, 4 skipped (ignored tests that predate this change); `cwal_commits_a_transaction_across_main_and_a_bound_store` passes |
| `go-cwal.log` | Go against the CWAL library: `ok`; `TestCWALCommitsATransactionAcrossMainAndABoundStore` passes; the 3 skips are the extension fixtures |
| `py-test-cwal.log` | Python against the CWAL library: 85 passed, 1 skipped (the plugin fixture); no CWAL test skips |
| `js-test-cwal.log`, `js-journal-cwal.log` | JavaScript against the CWAL library: 97 pass, 1 skip (the plugin-bundle fixture), 0 fail; the 7 journal tests pass without `ZOVA_TEST_CLI` |

`js-test.log` (default library) ran while `tests/journal.test.ts` was still
the CLI version, so its one skip is the old CLI-gated test. The edited
`journal.test.ts` and `bound-stores.test.ts` were then rerun on the default
library (9 pass, 0 fail; not logged), and the whole suite on the CWAL
library is in `js-test-cwal.log`.

## What the cross-file CWAL test checks, in all four bindings

| Check | How |
|---|---|
| Set-up through the new calls | `create_store("object", …)` and `bind_store` on a fresh main; enabling WAL reports members `main`, `object_store` |
| Enable | `set_commit_protocol("cwal")` on that set |
| Second writer | A second read-write open fails with `ZOVA_BUSY` |
| Management under CWAL | `bound_store` reports the store's path; `unbind_store` fails with `ZOVA_MISUSE` (the set's protocol must be `none`) |
| Cross-file transaction | A row and an object committed together, a row and an object rolled back together |
| Reader handle | A read-only handle sees the committed row and object and not the rolled-back object |
| Back to `none` | Switching back; the row and object are still there (Python, Rust), or a second read-write handle opens (Go) |

The status names `ZOVA_MEMBER_OWNED` and `ZOVA_COMMIT_SET_NEEDS_REPAIR` are
checked by the existing Python and JavaScript CWAL tests (unchanged here) and
by the Rust and Go status-name tests.

## What this run does not cover

- One host (Linux x86-64), debug Cargo profile; no wheel or npm package.
- `AsyncDatabase` in JavaScript has no store-management calls.
- `zova-sys` built from the platform generated C (no `ZOVA_LIB_DIR`) was
  compiled by `check-generated-c.sh` but the bindings' suites ran only
  against the two caller-built libraries above.
