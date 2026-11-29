#!/bin/bash
# T8 candidate comparison: one 600 s run per line, sequentially, on the
# hooks build. Usage: t8-candidates.sh <out dir> <spec>...
# spec: label:mode:ckpt_every[:ENV=V,ENV=V...]
set -u
cd /home/atawirtz/workspace/zova/prototypes/cwal
out=$1
shift
mkdir -p "$out"
for spec in "$@"; do
    IFS=: read -r label mode every envs <<<"$spec"
    dir="$out/$label"
    mkdir -p "$dir"
    envargs=()
    if [ -n "$envs" ]; then IFS=, read -ra envargs <<<"$envs"; fi
    echo "== $label mode=$mode ckpt_every=$every env=${envs:-none} start $(date +%T)"
    env "${envargs[@]}" ./workload.py --bin zig-out-int-hooks/bin/cwal --dir "$HOME/cwal-t8" \
        --modes "$mode" --scenarios mixed --rate 30 --readers 16 --read-rate 50 --duration "${DURATION:-600}" \
        --report 30 --ckpt-every "$every" --ckpt-samples --raw "$dir" --check >"$dir/workload.out" 2>&1
    rc=$?
    echo "   rc=$rc end $(date +%T) $(cut -c1-11 "$dir"/*.check 2>/dev/null | head -1)"
    grep -h "^summary\|^health" "$dir"/mixed-*.log | grep -o "write_p50_us=[0-9]*\|read_p99_us=[0-9]*\|ckpt_complete=[0-9]*" | tr '\n' ' '
    echo
done
echo "== all done $(date +%T)"
