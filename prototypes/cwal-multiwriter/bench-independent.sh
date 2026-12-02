#!/usr/bin/env bash
# Disk ceiling for `mwtest.py throughput`: N unrelated one-file SQLite
# databases, each committed to by its own `mw plain` process (no protocol),
# started together. Prints total commits per second per run.
#
#   ./bench-independent.sh BIN WORKDIR [TXNS] [REPS]
#
# BIN is the built `mw`; WORKDIR must be on the disk being measured (not
# tmpfs) and is deleted afterwards.
set -euo pipefail
bin=$1
work=$2
txns=${3:-300}
reps=${4:-3}
for n in 1 2 4; do
    for rep in $(seq 1 "$reps"); do
        rm -rf "$work"
        for i in $(seq 1 "$n"); do
            mkdir -p "$work/d$i"
            "$bin" seed "$work/d$i" --members 1 --keys 2 > /dev/null
        done
        t0=$(date +%s.%N)
        for i in $(seq 1 "$n"); do
            "$bin" plain "$work/d$i" --members 1 --txns "$txns" --wmask 1 > "$work/out$i" &
        done
        wait
        t1=$(date +%s.%N)
        rate=$(python3 -I -c "print(round($n * $txns / ($t1 - $t0)))")
        echo "independent=$n rep=$rep commits/s=$rate $(cat "$work/out1")"
    done
done
rm -rf "$work"
