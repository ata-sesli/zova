#!/usr/bin/env bash
# E6: commit cost with replication disabled and enabled, against 89b6aa9
# (design note 7, E6). Uses bench/commit_modes.zig (ReleaseFast) from both
# trees, same filesystem, no eatmydata. Variants, interleaved per rep:
#   base      89b6aa9
#   disabled  prototype tree, a plain cwal-2 set (no hook runs: conn.repl null)
#   enabled   prototype tree, cwal-2-repl, no producer (policy retain: writer
#             restarts are refused, so the WAL grows: the real cost of an
#             enabled set nobody copies)
#   polling   enabled, with `zova-repl produce` polling every POLL_US
# Variants 5 and 6 of the plan (same-process and cross-process wake-up) are
# not implemented by the prototype and are not measured here.
#
# The benchmark binds stores by relative path, so the tool runs inside the
# set's directory.
#
# VARIANTS selects a subset; RESULTS names the results file.
#
# usage: run_e6.sh [reps] [seconds]
set -euo pipefail
reps=${1:-5}
seconds=${2:-3}
POLL_US=${POLL_US:-1000}
ZIG=${ZIG:-/home/atawirtz/tools/zig-x86_64-linux-0.17.0/zig}
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../../.." && pwd)
TREE=${TREE:-$HOME/.cache/zova-repl-proto}
BASE=${BASE:-$HOME/.cache/zova-repl-base}
O=${OUT:-$HOME/.cache/zova-repl-proto-out}/e6
mkdir -p "$O"

if [ ! -f "$BASE/build.zig" ]; then
    echo "extracting 89b6aa9 into $BASE"
    mkdir -p "$BASE"
    git -C "$REPO" archive 89b6aa9 | tar -x -C "$BASE"
fi
echo "building the baseline benchmark (ReleaseFast)..."
(cd "$BASE" && "$ZIG" build build-commit-modes -Doptimize=ReleaseFast -p "$O/bbase" --cache-dir "$O/cache-base")
echo "building the prototype benchmark and tool (ReleaseFast)..."
(cd "$TREE" && "$ZIG" build build-commit-modes repl-proto -Doptimize=ReleaseFast -p "$O/bproto" --cache-dir "$O/cache-proto")
bin_base=$(ls "$O"/bbase/bin/*commit_modes*)
bin_proto=$(ls "$O"/bproto/bin/*commit_modes*)
repl="$O/bproto/bin/zova-repl"
work="$O/work"
rm -rf "${work:?}"
mkdir -p "$work"
results=${RESULTS:-$O/results.txt}
: > "$results"

points=("stores=2 shape=single-main" "stores=2 shape=cross-2")
read -r -a variants <<< "${VARIANTS:-base disabled enabled polling}"
total=$((reps * ${#points[@]} * ${#variants[@]}))
n=0
mkdir -p "$work/tpl-base" "$work/tpl-proto"
"$bin_base" prepare "$work/tpl-base" protocol=cwal stores=2 >/dev/null
"$bin_proto" prepare "$work/tpl-proto" protocol=cwal stores=2 >/dev/null

for rep in $(seq 1 "$reps"); do
    for point in "${points[@]}"; do
        for v in "${variants[@]}"; do
            n=$((n + 1))
            dir="$work/run-$rep-${point// /_}-$v"
            if [ "$v" = base ]; then cp -a "$work/tpl-base" "$dir"; bin=$bin_base; else cp -a "$work/tpl-proto" "$dir"; bin=$bin_proto; fi
            if [ "$v" = enabled ] || [ "$v" = polling ]; then (cd "$dir" && "$repl" enable main.zova retain 0 >/dev/null); fi
            ppid=""
            if [ "$v" = polling ]; then
                (cd "$dir" && exec "$repl" produce main.zova "$POLL_US" 0) > "$dir.producer" 2>&1 &
                ppid=$!
            fi
            line=$("$bin" point "$dir" protocol=cwal $point seconds="$seconds" 2>"$dir.err") || line="FAILED $(tail -1 "$dir.err")"
            extra=""
            if [ -n "$ppid" ]; then
                read -r ut st < <(awk '{print $14, $15}' "/proc/$ppid/stat")
                kill "$ppid" 2>/dev/null || true
                wait "$ppid" 2>/dev/null || true
                tck=$(getconf CLK_TCK)
                cuts=$(wc -l < "$dir/main.zova-repl/cuts.log" 2>/dev/null || echo 0)
                extra=" producer_cpu_s=$(awk -v u="$ut" -v s="$st" -v t="$tck" 'BEGIN{printf "%.2f", (u+s)/t}') cuts=$cuts"
            fi
            if [ "$v" = enabled ] || [ "$v" = polling ]; then
                extra="$extra wal_bytes=$(stat -c %s "$dir/main.zova-wal" 2>/dev/null || echo 0)"
            fi
            echo "rep=$rep variant=$v $point $line$extra" >> "$results"
            echo "[$n/$total] rep $rep $point $v"
            rm -rf "${dir:?}"
        done
    done
done
python3 "$HERE/summarize_e6.py" "$results"
