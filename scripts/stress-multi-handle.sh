#!/bin/sh
# Issue #265: build and run the multi-handle stress tests and the
# reader-scaling benchmark in one bounded pass.
#
#   scripts/stress-multi-handle.sh <empty work dir> [seconds per config]
#
# Default timing: threaded stress 4 x 60 s, multi-process stress 5 x 60 s,
# benchmark 2 modes x (1 warm-up + 4 reader counts x 3 trials) x 5 s. A full
# pass took 11 min 11 s on a 4-core laptop, build included. The stress
# programs build with ReleaseSafe, so safety checks stay on; the benchmark
# builds with ReleaseFast.
set -eu
root=${1:?empty work directory required}
seconds=${2:-60}
start=$(date +%s)
mkdir -p "$root"

step() {
    printf '\n== %s (%ss elapsed)\n' "$1" "$(($(date +%s) - start))"
}

step "build"
zig build build-stress-265 -Doptimize=ReleaseSafe -p "$root/safe"
zig build build-stress-265 -Doptimize=ReleaseFast -p "$root/fast"

status=0
step "threaded stress"
rm -rf "$root/threads" && mkdir "$root/threads"
"$root/safe/bin/zova-stress-threads" "$root/threads" "$seconds" 4 || status=1

step "multi-process stress"
rm -rf "$root/processes" && mkdir "$root/processes"
python3 scripts/stress-multi-process.py "$root/safe/bin/zova-stress-process-driver" \
    "$root/processes" "$seconds" 3 || status=1

step "reader-scaling benchmark"
rm -rf "$root/bench" && mkdir "$root/bench"
"$root/fast/bin/zova_reader_scaling_265_benchmark" "$root/bench" 5 3 100 || status=1

step "done, status $status"
exit "$status"
