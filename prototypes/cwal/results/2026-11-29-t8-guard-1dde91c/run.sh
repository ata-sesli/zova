#!/bin/bash
# T8 option 3: one run per spec, sequentially, on the hooks build.
# Usage: run.sh <out dir> <label:mode:rate:ENV=V,ENV=V>...
# Each run: workload.py mixed, writer at `rate` ops/s (0: closed loop),
# 16 readers x 50 reads/s, autocheckpoint 1000, no harness checkpoints,
# DURATION s (default 300), --ckpt-samples --check.
set -u
cd /home/atawirtz/workspace/zova/prototypes/cwal
out=$1
shift
mkdir -p "$out"
for spec in "$@"; do
    IFS=: read -r label mode rate envs <<<"$spec"
    dir="$out/$label"
    mkdir -p "$dir"
    echo "== $label mode=$mode rate=$rate env=${envs:--} start $(date +%T)"
    env ${envs//,/ } ./workload.py --bin zig-out-int-hooks/bin/cwal --dir "$HOME/cwal-t8" \
        --modes "$mode" --scenarios mixed --rate "$rate" --readers 16 --read-rate 50 --duration "${DURATION:-300}" \
        --report 15 --ckpt-every 0 --autocheckpoint 1000 --ckpt-samples --raw "$dir" --check >"$dir/workload.out" 2>&1
    rc=$?
    echo "   rc=$rc end $(date +%T) $(cut -c1-11 "$dir"/*.check 2>/dev/null | head -1)"
    grep -h "^summary\|^phase\|^resources\|^tail\|^experiment\|^guard" "$dir"/mixed-*.log | grep -o "write_ops_s=[0-9.]*\|read_p99_us=[0-9]*\|read_p999_us=[0-9]*\|peak_wal_mb=[0-9.]*\|steady_read_p99_us=[0-9]*\|steady_admission_waits=[0-9]*\|steady_snapshot_waits=[0-9]*\|mean_wal_mb=[0-9.]*\|admission_waits=[0-9]*\|reset_attempts=[0-9]*\|reset_done=[0-9]*\|acquires=[0-9]*\|windows=[0-9]*\|capped=[0-9]*" | tr '\n' ' '
    echo
done
echo "== all done $(date +%T)"
