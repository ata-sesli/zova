#!/bin/bash
# Production check: one run per spec, sequentially, on the hooks build.
# Usage: run.sh <out dir> <label:mode:ckpt_every:autocheckpoint>...
# Each run: workload.py mixed, 30 writer ops/s, 16 readers x 50 reads/s,
# DURATION s (default 300), --ckpt-samples --check.
set -u
cd /home/atawirtz/workspace/zova/prototypes/cwal
out=$1
shift
mkdir -p "$out"
for spec in "$@"; do
    IFS=: read -r label mode every auto <<<"$spec"
    dir="$out/$label"
    mkdir -p "$dir"
    echo "== $label mode=$mode ckpt_every=$every autocheckpoint=$auto start $(date +%T)"
    ./workload.py --bin zig-out-int-hooks/bin/cwal --dir "$HOME/cwal-t8" \
        --modes "$mode" --scenarios mixed --rate 30 --readers 16 --read-rate 50 --duration "${DURATION:-300}" \
        --report 30 --ckpt-every "$every" --autocheckpoint "$auto" --ckpt-samples --raw "$dir" --check >"$dir/workload.out" 2>&1
    rc=$?
    echo "   rc=$rc end $(date +%T) $(cut -c1-11 "$dir"/*.check 2>/dev/null | head -1)"
    grep -h "^summary\|^resources" "$dir"/mixed-*.log | grep -o "write_p50_us=[0-9]*\|read_p99_us=[0-9]*\|peak_wal_mb=[0-9.]*\|auto_checkpoints=[0-9]*\|restart_windows=[0-9]*" | tr '\n' ' '
    echo
done
echo "== all done $(date +%T)"
