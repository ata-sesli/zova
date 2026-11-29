#!/bin/bash
# Guard acquisition stress at 16 and 31 members: as nbench.sh, but with
# CWAL_RESET=off, so every autocheckpoint that finds a member fully copied
# leaves its restart pending, and the guard takes every such member (all but
# main) in one acquisition. Guard off (roff) against on (rguard), one round.
D=$(cd "$(dirname "$0")" && pwd)
cd /home/atawirtz/workspace/zova/prototypes/cwal
mkdir -p "$D/nbench"
for n in 16 31; do
    for spec in roff:CWAL_RESET=off rguard:CWAL_RESET=off,CWAL_GUARD=on,CWAL_GUARD_MAX_PCT=1000000; do
        IFS=: read -r label envs <<<"$spec"
        w=$HOME/cwal-t8/nb
        rm -rf "$w" && mkdir -p "$w"
        f="$D/nbench/r1-n$n-$label.log"
        echo "== n=$n $label start $(date +%T)"
        env ${envs//,/ } zig-out-int-hooks/bin/cwal nbench "$w" --mode cwal --files "$n" --readers 16 \
            --read-rate 50 --duration-s 30 --autocheckpoint 200 >"$f" 2>&1
        echo "   rc=$? $(grep -o 'write_ops_s=[0-9.]*\|read_p99_us=[0-9]*\|peak_fds=[0-9]*\|peak_rss_mb=[0-9.]*\|acquires=[0-9]*\|members=[0-9]*\|acquire_mean_us=[0-9.]*\|acquire_max_us=[0-9]*\|admission_waits=[0-9]*\|windows=[0-9]*' "$f" | tr '\n' ' ')"
    done
done
rm -rf "$HOME/cwal-t8/nb"
echo "== all done $(date +%T)"
