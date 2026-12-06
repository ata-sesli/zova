#!/usr/bin/env bash
# Follow-up D: where do the enabled-mode p99 spikes of E6 come from?
# Same benchmark and set as E6 variant 3 (enabled, policy retain, no
# producer), ReleaseFast, no eatmydata, with:
#   SPIKE_US   the benchmark prints every commit slower than this
#   REPL_TRACE the engine logs gate, close, copylive and ckpt events with
#              CLOCK_MONOTONIC stamps into <main>-repl/trace.log
# Then spikes.py matches each slow commit with the events inside it.
# Disabled runs (no hook, no trace) give the comparison spike counts.
#
# usage: run_spikes.sh [reps] [seconds]
set -euo pipefail
reps=${1:-8}
seconds=${2:-3}
ZIG=${ZIG:-/home/atawirtz/tools/zig-x86_64-linux-0.17.0/zig}
HERE=$(cd "$(dirname "$0")" && pwd)
TREE=${TREE:-$HOME/.cache/zova-repl-proto}
O=${OUT:-$HOME/.cache/zova-repl-proto-out}/fd
mkdir -p "$O"
"$HERE/../sync.sh" >/dev/null 2>&1 || true   # copies engine/repl.zig into the tree
echo "building the prototype benchmark and tool (ReleaseFast)..."
(cd "$TREE" && "$ZIG" build build-commit-modes repl-proto -Doptimize=ReleaseFast -p "$O/bproto" --cache-dir "$O/cache")
bench=$(ls "$O"/bproto/bin/*commit_modes*)
repl="$O/bproto/bin/zova-repl"
work="$O/work"; rm -rf "${work:?}"; mkdir -p "$work/tpl"
"$bench" prepare "$work/tpl" protocol=cwal stores=2 >/dev/null
: > "$O/results.txt"
total=$((reps * 4)); n=0
for rep in $(seq 1 "$reps"); do
    for shape in single-main cross-2; do
        for v in disabled enabled; do
            n=$((n + 1))
            dir="$work/run-$rep-$shape-$v"
            cp -a "$work/tpl" "$dir"
            [ "$v" = enabled ] && (cd "$dir" && "$repl" enable main.zova retain 0 >/dev/null)
            line=$(REPL_TRACE=1 SPIKE_US=${SPIKE_US:-20000} "$bench" point "$dir" protocol=cwal stores=2 shape=$shape seconds="$seconds" 2>"$dir.spikes")
            echo "rep=$rep variant=$v shape=$shape spikes=$(grep -c '^spike' "$dir.spikes") $(echo "$line" | grep -o 'commits_per_s=[0-9.]* commit_p50_us=[0-9.]* commit_p99_us=[0-9.]*')" | tee -a "$O/results.txt"
            [ "$v" = enabled ] && cp "$dir/main.zova-repl/trace.log" "$dir.trace" 2>/dev/null || true
            echo "[$n/$total]"
            rm -rf "${dir:?}"
        done
    done
done
python3 "$HERE/spikes.py" "$work"
