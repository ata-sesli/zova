#!/bin/bash
# Rollback-journal baseline: plain WAL vs rollback journal (DELETE, super-journal)
# vs CWAL, mixed scenario, 30 s per run, 3 repetitions, btrfs.
# Build: worktree of 8825083, prototypes/cwal:
#   zig build -j4 -Doptimize=ReleaseFast -Dimpl=integrated -p zig-out-int   (Zig 0.17.0)
# Rep 1 calibrates the writer rate (half the slowest mode's max at 8 readers);
# reps 2 and 3 reuse it. Mode order rotates between reps.
set -euo pipefail
WT=$HOME/.cache/zova-wt-8825083/prototypes/cwal
OUT=$(cd "$(dirname "$0")" && pwd)
SETS=$HOME/.cache/zova-journal-baseline/sets     # btrfs (/home)
COMMON=(--bin "$WT/zig-out-int/bin/cwal" --dir "$SETS" --scenarios mixed
        --readers 8 --read-rate 50 --duration 30 --report 5 --check)
cd "$WT"
echo "== rep 1 (calibrates)"
./workload.py "${COMMON[@]}" --modes plain,journal,cwal --raw "$OUT/raw/rep1" | tee "$OUT/raw/driver-rep1.log"
RATE=$(sed -n 's/^== mixed: writer \([0-9.]*\) ops\/s.*/\1/p' "$OUT/raw/driver-rep1.log")
echo "rate=$RATE"
echo "== rep 2"
./workload.py "${COMMON[@]}" --rate "$RATE" --modes journal,cwal,plain --raw "$OUT/raw/rep2" | tee "$OUT/raw/driver-rep2.log"
echo "== rep 3"
./workload.py "${COMMON[@]}" --rate "$RATE" --modes cwal,plain,journal --raw "$OUT/raw/rep3" | tee "$OUT/raw/driver-rep3.log"
echo "ALL DONE"
