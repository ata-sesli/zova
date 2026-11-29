#!/bin/bash
# T8 option 3 qualification: one workload run per spec, sequentially, on the hooks build.
# Usage: run.sh <out dir> <label:mode:rate:ENV=V,ENV=V>...
# Each run: workload.py mixed in WORKDIR (default ~/cwal-t8, btrfs), writer at
# `rate` ops/s (0: closed loop), 16 readers x 50 reads/s, autocheckpoint 1000,
# no harness checkpoints, DURATION s (default 60), --ckpt-samples --check,
# plus EXTRA workload.py arguments (for example --long-readers 2 --hold-ms 5000).
set -u
cd /home/atawirtz/workspace/zova/prototypes/cwal
out=$1
shift
mkdir -p "$out"
for spec in "$@"; do
    IFS=: read -r label mode rate envs <<<"$spec"
    dir="$out/$label"
    mkdir -p "$dir"
    echo "== $label mode=$mode rate=$rate env=${envs:--} extra=${EXTRA:--} start $(date +%T)"
    env ${envs//,/ } ./workload.py --bin zig-out-int-hooks/bin/cwal --dir "${WORKDIR:-$HOME/cwal-t8}" \
        --modes "$mode" --scenarios mixed --rate "$rate" --readers 16 --read-rate 50 --duration "${DURATION:-60}" \
        --report 15 --ckpt-every 0 --autocheckpoint 1000 --ckpt-samples --raw "$dir" --check ${EXTRA:-} >"$dir/workload.out" 2>&1
    rc=$?
    echo "   rc=$rc end $(date +%T) $(cut -c1-11 "$dir"/*.check 2>/dev/null | head -1)"
    grep -h "^summary\|^phase\|^resources\|^tail\|^experiment\|^guard\|^long" "$dir"/mixed-*.log | grep -o "write_ops_s=[0-9.]*\|read_p99_us=[0-9]*\|peak_wal_mb=[0-9.]*\|steady_read_p99_us=[0-9]*\|steady_admission_waits=[0-9]*\|steady_snapshot_waits=[0-9]*\|mean_wal_mb=[0-9.]*\|reset_done=[0-9]*\|wal_truncates=[0-9]*\|acquires=[0-9]*\|capped=[0-9]*\|windows=[0-9]*\|holds=[0-9]*" | tr '\n' ' '
    echo
done
echo "== all done $(date +%T)"
