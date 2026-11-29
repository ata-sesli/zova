#!/bin/bash
# Task 3 verification chain: full gate, CWAL C library, Python and JS against it.
set -u
B=$HOME/cwal-t8/bindings
Z=$HOME/tools/zig-x86_64-linux-0.17.0/zig
R=$HOME/workspace/zova
cd $R
echo "== [1/4] zig build test -Dexperimental-cwal"
( time $Z build test -Dexperimental-cwal --summary failures ) > $B/zig-build-test.log 2>&1; echo "rc=$?"; grep -E 'Build Summary|^real' $B/zig-build-test.log
echo "== [2/4] CWAL C library"
( time $Z build c-abi -Dexperimental-cwal -Doptimize=ReleaseFast -Denable-dynamic-extensions=false -p $B/prefix ) > $B/native-build-2.log 2>&1; echo "rc=$?"
export ZOVA_LIB_DIR=$B/prefix/lib ZOVA_INCLUDE_DIR=$B/prefix/include ZOVA_TEST_CLI=$B/cli/bin/zova
echo "== [3/4] Python"
cd $R/bindings/python
touch $R/bindings/rust/zova-sys/build.rs $R/bindings/python/rust/zova-sys/build.rs
CARGO_TARGET_DIR=$B/py-target uv run --isolated --with maturin --with pytest maturin develop > $B/py-build-2.log 2>&1; echo "build rc=$?"
CARGO_TARGET_DIR=$B/py-target uv run --isolated --with pytest python -m pytest -q -p no:cacheprovider -rs > $B/py-test-2.log 2>&1; echo "test rc=$?"; tail -3 $B/py-test-2.log
echo "== [4/4] JavaScript"
cd $R/bindings/javascript
(bunx napi build --platform --target-dir $B/js-target && bun run normalize:package-names) > $B/js-build-2.log 2>&1; echo "build rc=$?"
bun test --timeout 30000 > $B/js-test.log 2>&1; echo "test rc=$?"; grep -E '^ *[0-9]+ (pass|fail|skip)|^Ran|^\(fail\)' $B/js-test.log
