#!/bin/bash
V=/Volumes/wipesides/codebase-memory-mcp-cache/cwal-verify2
export ZIG_GLOBAL_CACHE_DIR=/Volumes/wipesides/codebase-memory-mcp-cache/zig-global
cd $V/zova
run() { local log=$1; shift; local t=$SECONDS; echo "START $log: zig build $*"; zig build "$@" --summary all > $V/logs/$log 2>&1; echo "DONE $log rc=$? $((SECONDS-t))s | $(grep -h 'Build Summary' $V/logs/$log | tail -1)"; }
run test.log test
run test-cwalflag.log test -Dexperimental-cwal
run test-cwal-Debug.log test-cwal test-cwal-hooks -Dexperimental-cwal
run test-cwal-ReleaseSafe.log test-cwal test-cwal-hooks -Dexperimental-cwal -Doptimize=ReleaseSafe
run test-cwal-ReleaseFast.log test-cwal test-cwal-hooks -Dexperimental-cwal -Doptimize=ReleaseFast
run test-c-api.log test-c-api -Dexperimental-cwal
echo STEP1-DONE
