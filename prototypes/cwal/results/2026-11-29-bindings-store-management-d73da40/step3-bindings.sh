#!/bin/bash
# Step 3: Python and JS bindings against the default (non-CWAL) C library.
set -u
B=$HOME/cwal-t8/bindings
R=$HOME/workspace/zova
export ZOVA_LIB_DIR=$B/default-prefix/lib ZOVA_INCLUDE_DIR=$B/default-prefix/include
echo "== [1/3] Python"
cd $R/bindings/python
touch $R/bindings/rust/zova-sys/build.rs $R/bindings/python/rust/zova-sys/build.rs
CARGO_TARGET_DIR=$B/py-target uv run --isolated --with maturin --with pytest maturin develop > $B/py-build-3.log 2>&1; echo "build rc=$?"
CARGO_TARGET_DIR=$B/py-target uv run --isolated --with pytest python -m pytest -q -p no:cacheprovider -rs > $B/py-test-3.log 2>&1; echo "test rc=$?"; tail -3 $B/py-test-3.log
echo "== [2/3] JavaScript"
cd $R/bindings/javascript
(bunx napi build --platform --target-dir $B/js-target && bun run normalize:package-names) > $B/js-build-3.log 2>&1; echo "build rc=$?"
bun test --timeout 30000 > $B/js-test-3.log 2>&1; echo "test rc=$?"; grep -E '^ *[0-9]+ (pass|fail|skip)|^Ran|^\(fail\)' $B/js-test-3.log
bun run typecheck > $B/js-typecheck-3.log 2>&1; echo "typecheck rc=$?"; tail -3 $B/js-typecheck-3.log
echo "== [3/3] WASM parity"
cd $R/bindings/wasm
bun tools/check-api.mjs 2>&1 | tail -5; echo "check-api rc=${PIPESTATUS[0]}"
echo "== done"
