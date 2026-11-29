#!/bin/bash
# Candidate configuration with readers back to back (16 readers, no rate
# limit), so resets are refused often: option 1 (bopt1) against the guard
# with its default 200% cap (bg200) and uncapped (bginf), at 16 and 31
# members, 30 s, one round. Otherwise as nbench.sh.
D=$(cd "$(dirname "$0")" && pwd)
cd /home/atawirtz/workspace/zova/prototypes/cwal
mkdir -p "$D/nbench"
for n in 16 31; do
    for spec in bopt1:CWAL_RESET=pending bg200:CWAL_RESET=pending,CWAL_GUARD=on bginf:CWAL_RESET=pending,CWAL_GUARD=on,CWAL_GUARD_MAX_PCT=1000000; do
        IFS=: read -r label envs <<<"$spec"
        w=$HOME/cwal-t8/nb
        rm -rf "$w" && mkdir -p "$w"
        f="$D/nbench/r1-n$n-$label.log"
        echo "== n=$n $label start $(date +%T)"
        env ${envs//,/ } zig-out-int-hooks/bin/cwal nbench "$w" --mode cwal --files "$n" --readers 16 \
            --read-rate 0 --duration-s 30 --autocheckpoint 200 >"$f" 2>&1
        echo "   rc=$? $(grep -o 'write_ops_s=[0-9.]*\|write_p50_us=[0-9]*\|read_p99_us=[0-9]*\|peak_wal_mb=[0-9.]*\|acquires=[0-9]*\|members=[0-9]*\|capped=[0-9]*\|acquire_mean_us=[0-9.]*\|admission_waits=[0-9]*\|windows=[0-9]*\|reset_done=[0-9]*\|reset_attempts=[0-9]*' "$f" | tr '\n' ' ')"
    done
done
rm -rf "$HOME/cwal-t8/nb"
echo "== all done $(date +%T)"
