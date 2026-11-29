#!/bin/bash
# Guard cost at 16 and 31 members (nbench): one writer (closed loop, a
# transaction over 4 random members alternating with a single-member
# autocommit, 2000-byte rows), 16 readers x 50 reads/s, autocheckpoint 200,
# 30 s per run. Two interleaved rounds (round 2 in reverse order).
# Writes nbench.out here; raw output per run in nbench/.
D=$(cd "$(dirname "$0")" && pwd)
cd /home/atawirtz/workspace/zova/prototypes/cwal
mkdir -p "$D/nbench"
specs="plain:plain: opt1:cwal:CWAL_RESET=pending guard:cwal:CWAL_RESET=pending,CWAL_GUARD=on"
rev=$(echo $specs | tr ' ' '\n' | tac | tr '\n' ' ')
for round in 1 2; do
    list=$specs
    [ $round = 2 ] && list=$rev
    for n in 16 31; do
        for spec in $list; do
            IFS=: read -r label mode envs <<<"$spec"
            w=$HOME/cwal-t8/nb
            rm -rf "$w" && mkdir -p "$w"
            f="$D/nbench/r$round-n$n-$label.log"
            echo "== r$round n=$n $label start $(date +%T)"
            env ${envs//,/ } zig-out-int-hooks/bin/cwal nbench "$w" --mode "$mode" --files "$n" --readers 16 \
                --read-rate 50 --duration-s 30 --autocheckpoint 200 >"$f" 2>&1
            echo "   rc=$? $(grep -o 'write_ops_s=[0-9.]*\|read_p99_us=[0-9]*\|peak_fds=[0-9]*\|peak_rss_mb=[0-9.]*\|acquires=[0-9]*\|members=[0-9]*\|acquire_mean_us=[0-9.]*\|admission_waits=[0-9]*' "$f" | tr '\n' ' ')"
        done
    done
done
rm -rf "$HOME/cwal-t8/nb"
echo "== all done $(date +%T)"
