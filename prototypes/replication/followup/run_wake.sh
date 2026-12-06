#!/usr/bin/env bash
# Follow-up C: E6 wake-up variants 5 and 6, with coalescing (a minimum
# interval between cut starts), against the same baseline as E6.
# bench/commit_modes.zig, ReleaseFast, protocol=cwal stores=2, no eatmydata,
# variants interleaved per repetition:
#   base             89b6aa9 (E6's baseline binary)
#   disabled         prototype, cwal-2 set
#   enabled          cwal-2-repl, no producer; the commit WAL hook is on
#   enabled-nohook   same, REPL_NOWAKE=1 (no WAL hook): the hook's own cost
#   v4-poll-<i>      producer process polling every <i>
#   v5-wake-<m>      producer thread in the writer process, woken by the
#                    commit hook (futex), at least <m> between cut starts
#   v6-wake-<m>      same, producer in its own process (shared futex)
# A second pass paces the writer (COMMIT_GAP_US) to a low commit rate, where
# the wake-up decides envelope latency and idle producer CPU.
#
# usage: run_wake.sh [reps] [seconds]
set -euo pipefail
reps=${1:-3}; seconds=${2:-3}
HERE=$(cd "$(dirname "$0")" && pwd)
ZIG=${ZIG:-/home/atawirtz/tools/zig-x86_64-linux-0.17.0/zig}
TREE=${TREE:-$HOME/.cache/zova-repl-proto}
OUT=${OUT:-$HOME/.cache/zova-repl-proto-out}
O=$OUT/fc
bin_base=$(ls "$OUT"/e6/bbase/bin/*commit_modes*)
echo "building the prototype benchmark and tool (ReleaseFast)..."
(cd "$TREE" && "$ZIG" build build-commit-modes repl-proto -Doptimize=ReleaseFast -p "$O/bproto" --cache-dir "$O/cache")
bin_proto=$(ls "$O"/bproto/bin/*commit_modes*)
repl="$O/bproto/bin/zova-repl"
work="$O/work"; rm -rf "${work:?}"; mkdir -p "$work/tpl-base" "$work/tpl-proto"
"$bin_base" prepare "$work/tpl-base" protocol=cwal stores=2 >/dev/null
"$bin_proto" prepare "$work/tpl-proto" protocol=cwal stores=2 >/dev/null
results=$O/results.txt; : > "$results"

# name : producer process args ("" = none) : bench environment
spec() {
    case $1 in
        base|disabled|enabled) echo ":" ;;
        enabled-nohook) echo ":REPL_NOWAKE=1" ;;
        v4-poll-1ms) echo "1000 0:" ;;
        v4-poll-10ms) echo "10000 0:" ;;
        v5-wake-0) echo ":REPL_PRODUCER_THREAD=wake=0" ;;
        v5-wake-10ms) echo ":REPL_PRODUCER_THREAD=wake=10000" ;;
        v5-wake-50ms) echo ":REPL_PRODUCER_THREAD=wake=50000" ;;
        v6-wake-0) echo "0 0 wake=0:" ;;
        v6-wake-10ms) echo "0 0 wake=10000:" ;;
        v6-wake-50ms) echo "0 0 wake=50000:" ;;
    esac
}
full="base disabled enabled enabled-nohook v4-poll-1ms v4-poll-10ms v5-wake-0 v5-wake-10ms v5-wake-50ms v6-wake-0 v6-wake-10ms v6-wake-50ms"
low="enabled v4-poll-1ms v4-poll-10ms v5-wake-0 v6-wake-0 v6-wake-10ms v6-wake-50ms"
runs=()
for rep in $(seq 1 "$reps"); do
    for shape in single-main cross-2; do for v in $full; do runs+=("$rep full $shape $v"); done; done
    for v in $low; do runs+=("$rep gap20ms single-main $v"); done
done
n=0
for r in "${runs[@]}"; do
    read -r rep pass shape v <<< "$r"
    n=$((n + 1))
    s=$(spec "$v"); pargs=${s%%:*}; envs=${s#*:}
    dir="$work/run-$n"
    if [ "$v" = base ]; then cp -a "$work/tpl-base" "$dir"; bin=$bin_base; else cp -a "$work/tpl-proto" "$dir"; bin=$bin_proto; fi
    [ "$v" != base ] && [ "$v" != disabled ] && (cd "$dir" && "$repl" enable main.zova retain 0 >/dev/null)
    gap=""; [ "$pass" = gap20ms ] && gap="COMMIT_GAP_US=20000"
    ppid=""
    if [ -n "$pargs" ]; then
        # shellcheck disable=SC2086
        (cd "$dir" && exec "$repl" produce main.zova $pargs) > "$dir.producer" 2>&1 &
        ppid=$!
    fi
    # shellcheck disable=SC2086
    line=$(env $envs $gap "$bin" point "$dir" protocol=cwal stores=2 shape="$shape" seconds="$seconds" 2>"$dir.err") || line="FAILED $(tail -1 "$dir.err")"
    if [ -n "$ppid" ]; then kill -TERM "$ppid" 2>/dev/null || true; wait "$ppid" 2>/dev/null || true; fi
    prod=$(grep -h "^producer" "$dir.err" "$dir.producer" 2>/dev/null | tail -1 | sed 's/^producer[^:]*: //' || true)
    echo "rep=$rep pass=$pass shape=$shape variant=$v $(echo "$line" | grep -o 'commits_per_s=[0-9.]* commit_p50_us=[0-9.]* commit_p99_us=[0-9.]*\|FAILED.*') cpu_writer_s=$(echo "$line" | grep -o 'cpu_s=[0-9.]*' | cut -d= -f2) $prod" >> "$results"
    echo "[$n/${#runs[@]}] rep $rep $pass $shape $v"
    rm -rf "${dir:?}"
done
python3 "$HERE/summarize_wake.py" "$results"
