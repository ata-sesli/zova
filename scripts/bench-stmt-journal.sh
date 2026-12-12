#!/usr/bin/env bash
# 2.0 decision 2: SQLite statement-journal spill thresholds. Builds
# src/stmt_journal_benchmark.zig (ReleaseFast) and the temp-file counter
# bench/stmt_journal_tmpio.c, then runs every configuration and workload in
# its own process, interleaved in rotating order, under glibc's default
# malloc settings and with a fixed trim threshold. Prints medians.
#
#   scripts/bench-stmt-journal.sh OUT_DIR WORK_DIR
#
# WORK_DIR should be on tmpfs (for example /dev/shm/zova-spill); each run
# uses under 100 MB there and deletes it. Environment: PASSES (default 5),
# SPILLS (default "65536 98304 131072 memory"), CONCURRENT
# (processes in the concurrent rows, default 8), ZIG (default zig).
# Do not run under eatmydata.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:?usage: bench-stmt-journal.sh OUT_DIR WORK_DIR}"
work="${2:?usage: bench-stmt-journal.sh OUT_DIR WORK_DIR}"
passes="${PASSES:-5}"
spills=(${SPILLS:-65536 98304 131072 memory})
concurrent="${CONCURRENT:-8}"
zig="${ZIG:-zig}"
mkdir -p "$out" "$work/tmp"
results="$out/results.txt"
: > "$results"

echo "building zova_stmt_journal_benchmark (ReleaseFast)..."
(cd "$root" && "$zig" build build-stmt-journal -Doptimize=ReleaseFast -p "$out/build")
bin="$out/build/bin/zova_stmt_journal_benchmark"
cc -shared -fPIC -O2 -o "$out/stmt_journal_tmpio.so" "$root/bench/stmt_journal_tmpio.c" -ldl
preload="$out/stmt_journal_tmpio.so"

workloads=(untracked tracked wide failed)
mallocs=(default trim)
n=${#spills[@]}
total=$(( passes * n * (${#workloads[@]} + 1) * ${#mallocs[@]} ))
echo "matrix: ${n} configurations x ${#workloads[@]} workloads (+ ${concurrent}-process tracked) x 2 malloc settings x ${passes} passes = ${total} rows"
done_rows=0
started=$(date +%s)
progress() {
    done_rows=$((done_rows + 1))
    local e=$(( $(date +%s) - started ))
    printf '[%d/%d %dm%02ds] %s\n' "$done_rows" "$total" $((e / 60)) $((e % 60)) "$1"
}

one() {
    local malloc="$1" spill="$2" workload="$3" tunables=""
    [ "$malloc" = trim ] && tunables="glibc.malloc.trim_threshold=67108864"
    env LD_PRELOAD="$preload" SQLITE_TMPDIR="$work/tmp" ${tunables:+GLIBC_TUNABLES=$tunables} \
        "$bin" "$work" "spill=$spill" "workload=$workload"
}

for pass in $(seq 1 "$passes"); do
    for malloc in "${mallocs[@]}"; do
        for workload in "${workloads[@]}" concurrent; do
            for offset in $(seq 0 $((n - 1))); do
                spill="${spills[$(( (pass + offset) % n ))]}"
                if [ "$workload" = concurrent ]; then
                    pids=()
                    for i in $(seq 1 "$concurrent"); do
                        one "$malloc" "$spill" tracked > "$work/conc.$i" 2>&1 & pids+=($!)
                    done
                    for p in "${pids[@]}"; do wait "$p"; done
                    for i in $(seq 1 "$concurrent"); do
                        sed "s/^/malloc=$malloc pass=$pass concurrent=$concurrent /" "$work/conc.$i" >> "$results"
                    done
                    rm -f "$work"/conc.*
                else
                    one "$malloc" "$spill" "$workload" | sed "s/^/malloc=$malloc pass=$pass concurrent=1 /" >> "$results"
                fi
                progress "pass $pass $malloc $workload spill=$spill"
            done
        done
    done
done

python3 -I "$root/scripts/analyze-stmt-journal.py" "$results" | tee "$out/summary.md"
