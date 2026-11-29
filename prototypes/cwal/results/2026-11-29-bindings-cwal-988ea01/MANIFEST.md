# Python and JavaScript against a CWAL library, 2026-11-29

Raw logs: branch archive/cwal-evidence at ded32bb, same path.

- Purpose: run the Python and JavaScript bindings against a native library
  built with `-Dexperimental-cwal`. Until now they had run only against the
  default library, where their CWAL tests take the "unsupported" branch.
- Source: `work/cwal-prototype` at `988ea01` plus the change committed with
  this folder: the `enable` fix in `src/database/cwal_set.zig`, a Zig
  regression test, CWAL tests in both bindings, and a build note in both
  binding READMEs.
- Host: Fedora, Linux 7.2.15-300.fc45.x86_64, 8 cores, Zig 0.17.0, Bun
  1.4.4, uv with maturin and pytest.

## How the bindings were built against a CWAL library

No new tooling was needed. Both bindings link Zova through the Rust
`zova-sys` crate, whose `build.rs` already accepts `ZOVA_LIB_DIR` and
`ZOVA_INCLUDE_DIR` for a caller-built library (Python through its synced
snapshot in `bindings/python/rust/`, which `check-rust-source.sh` reports in
sync). `verify.sh` is the exact sequence:

1. `zig build c-abi -Dexperimental-cwal -Doptimize=ReleaseFast
   -Denable-dynamic-extensions=false -p <prefix>` (the feature set of the
   packaged generated C, plus CWAL);
2. Python: `maturin develop`, then `pytest`, as in the binding README, with
   `ZOVA_LIB_DIR=<prefix>/lib` and `ZOVA_INCLUDE_DIR=<prefix>/include`;
3. JavaScript: `bunx napi build --platform --target-dir <dir>`,
   `bun run normalize:package-names`, then `bun test`, with the same two
   variables.

Cargo does not notice a rebuilt `libzova_c.a` at the same path, so the
script uses separate target directories and touches both `zova-sys/build.rs`
files before rebuilding. The cross-file tests also need `ZOVA_TEST_CLI`, a
`zova` CLI, because no binding can bind a store; the CLI was built with
`zig build install -Dexperimental-cwal -Doptimize=ReleaseSafe`
(`native-build-cli.log`). `SHA256SUMS` covers the library and the CLI.

## Bug found and fixed

Enabling CWAL right after switching the set to WAL on the same handle, with
nothing read or written in between, failed with `SqliteError`
(`ZOVA_SQLITE_ERROR` in both bindings). `enable` itself finished, so the set
was in CWAL mode; the reopen inside `setCommitProtocol` failed, the handle
turned read-only, and the next open worked as a CWAL writer.

Cause: `enable` runs in `locking_mode=exclusive`. A member whose WAL is
first opened in exclusive mode, which happens when this connection has not
touched it since `journal_mode=wal`, keeps its wal-index in heap memory and
cannot return to normal locking. The old connection kept its exclusive lock
while the reopen read the schema: `pragma main.synchronous=FULL: database is
locked` (`core-before-fix-hooks.log`, core suite built with test hooks for
the message). Every existing test, in Zig and every binding, wrote a table
between the two calls, so none saw it. The existing JavaScript test "set the
commit protocol on AsyncDatabase" switches and enables directly; it failed
on the CWAL library before the fix (it accepts only success or
"unsupported").

Fix: `enable` reads `sqlite_schema` of every member before switching to
exclusive locking, so each WAL opens with a `-shm` wal-index.

## Claims and the logs that back them

| Log | Claim it backs |
|---|---|
| `core-before-fix-hooks.log` | Before the fix, the new Zig test "a set enables CWAL right after the switch to WAL, with nothing written" fails with `database is locked`; 254/255 core tests pass |
| `zig-build-test-failures.log`, `zig-build-test-cached-summary.log` | With the fix, `zig build test -Dexperimental-cwal` exits 0 in 12m31s with no failures. The run used `--summary failures`, which prints no counts; the rerun with `--summary all` was served from cache and shows 75/75 steps |
| `py-test-cwal.log` | Python against the CWAL library: 83 passed, 1 skipped (the portable plugin fixture, as on the default library) |
| `py-journal-cwal.log` | The 7 journal tests pass, including the 3 new CWAL tests |
| `js-test-cwal.log` | JavaScript against the CWAL library: 95 pass, 1 skip (the plugin-loading fixture), 0 fail |
| `js-journal-cwal.log` | The 7 journal tests pass with `ZOVA_TEST_CLI` set (51 expect calls) |
| `py-test-default.log`, `js-test-default.log` | Both suites against the default builds made on 2026-11-27 (no CWAL): Python 80 passed, 4 skipped (the 3 new CWAL tests skip with a reason); JavaScript 95 pass, 1 skip (the new CWAL tests return early, like the existing one) |

What the new binding tests check, in Python and in JavaScript:

| Check | Test |
|---|---|
| Enable | Right after the switch to WAL, nothing written (the regression) |
| Cross-file transaction | Main bound to an object store: a row and an object committed together, a row and an object rolled back together, both seen by a reader and after switching back |
| Reader handle | A read-only handle beside the writer sees the committed row, and its write fails with `ZOVA_READ_ONLY` |
| Second writer | A second read-write open fails with `ZOVA_BUSY`; switching back while a reader is open fails with `ZOVA_BUSY` |
| New status names | `ZOVA_MEMBER_OWNED` (41) for a member with a second hard link; `ZOVA_COMMIT_SET_NEEDS_REPAIR` (40) for a CWAL flag without marker tables, read-write and read-only |
| Back to `none` | Switching back, then two read-write handles side by side |

## What this run does not cover

- `ZOVA_COMMIT_SET_BROKEN` is not produced end to end; it needs a crash
  mid-commit with other handles open. Its name comes from the Rust crate's
  mapping, which the Rust and JavaScript unit tests check.
- `AsyncDatabase` is covered only by the existing enable-and-back test.
- The bindings' debug Cargo profile, not release builds; no wheel or npm
  package was built.
- Rust and Go were not rerun with the fix. Their tests write before
  enabling, so they never reached the bug.
- One host (Linux x86-64).
