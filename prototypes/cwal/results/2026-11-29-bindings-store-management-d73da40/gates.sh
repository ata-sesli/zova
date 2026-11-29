#!/bin/bash
# Full Zig gates, then every binding against a CWAL C library.
set -u
B=$HOME/cwal-t8/bindings
Z=$HOME/tools/zig-x86_64-linux-0.17.0/zig
R=$HOME/workspace/zova
cd $R
echo "== [1/7] zig build test (default)"
( time $Z build test --summary failures ) > $B/zig-test-default-3.log 2>&1; echo "rc=$?"; grep -E 'Build Summary|^real|failed' $B/zig-test-default-3.log | head -5
echo "== [2/7] zig build test -Dexperimental-cwal"
( time $Z build test -Dexperimental-cwal --summary failures ) > $B/zig-test-cwal-3.log 2>&1; echo "rc=$?"; grep -E 'Build Summary|^real|failed' $B/zig-test-cwal-3.log | head -5
echo "== [3/7] CWAL C library"
( time $Z build c-abi -Dexperimental-cwal -Doptimize=ReleaseFast -Denable-dynamic-extensions=false -p $B/prefix ) > $B/native-build-3.log 2>&1; echo "rc=$?"
export ZOVA_LIB_DIR=$B/prefix/lib ZOVA_INCLUDE_DIR=$B/prefix/include
unset ZOVA_TEST_CLI
touch $R/bindings/rust/zova-sys/build.rs $R/bindings/python/rust/zova-sys/build.rs
echo "== [4/7] Rust on CWAL"
cd $R/bindings/rust
cargo nextest run --workspace --target-dir $B/rust-cwal-target > $B/rust-cwal-3.log 2>&1; echo "rc=$?"; grep -E 'Summary|FAIL|SKIP' $B/rust-cwal-3.log | head -10
echo "== [5/7] Go on CWAL"
cd $R/bindings/go
CGO_CFLAGS=-I$ZOVA_INCLUDE_DIR CGO_LDFLAGS="-L$ZOVA_LIB_DIR -lzova_c" go test -tags zova_external -count=1 -v ./... > $B/go-cwal-3.log 2>&1; echo "rc=$?"; grep -E '^(--- (FAIL|SKIP)|ok|FAIL)' $B/go-cwal-3.log | head -10
echo "== [6/7] Python on CWAL"
cd $R/bindings/python
CARGO_TARGET_DIR=$B/py-target uv run --isolated --with maturin --with pytest maturin develop > $B/py-build-cwal-3.log 2>&1; echo "build rc=$?"
CARGO_TARGET_DIR=$B/py-target uv run --isolated --with pytest python -m pytest -q -p no:cacheprovider -rs > $B/py-test-cwal-3.log 2>&1; echo "test rc=$?"; grep -E 'SKIPPED|FAILED|passed|failed' $B/py-test-cwal-3.log | tail -6
echo "== [7/7] JavaScript on CWAL"
cd $R/bindings/javascript
(bunx napi build --platform --target-dir $B/js-target && bun run normalize:package-names) > $B/js-build-cwal-3.log 2>&1; echo "build rc=$?"
bun test --timeout 30000 > $B/js-test-cwal-3.log 2>&1; echo "test rc=$?"; grep -E '^ *[0-9]+ (pass|fail|skip)|^\(fail\)|^\(skip\)' $B/js-test-cwal-3.log
bun test --timeout 30000 tests/journal.test.ts > $B/js-journal-cwal-3.log 2>&1; echo "journal rc=$?"; grep -E '\(pass\)|\(fail\)|\(skip\)|^ *[0-9]+ (pass|fail|skip)' $B/js-journal-cwal-3.log
echo "== done"
