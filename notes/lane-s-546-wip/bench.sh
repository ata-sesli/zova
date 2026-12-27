#!/bin/bash
# bench.sh <worktree> <outdir>: build the measurement, ReleaseFast
export PATH=/home/atawirtz/tools/zig-x86_64-linux-0.17.0:$PATH
cd "${1:?}" || exit 1; out=${2:?}; id=$(date +%s%N)
cp /home/atawirtz/.cache/zova-p3/824/schema_check.zig bench/tmp_check_$id.zig
sed "s#bench/commit_modes.zig#bench/tmp_check_$id.zig#" build.zig > build-do-$id.zig
nice -n 5 zig build --build-file build-do-$id.zig --cache-poison=poisoned build-commit-modes -Doptimize=ReleaseFast -j2 --prefix "$out" --summary line 2>&1 | tail -20; rc=${PIPESTATUS[0]}
rm -f bench/tmp_check_$id.zig build-do-$id.zig; ls "$out/bin"; echo "rc $rc"
