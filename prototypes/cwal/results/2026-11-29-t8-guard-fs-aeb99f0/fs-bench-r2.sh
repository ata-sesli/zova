#!/bin/bash
# Second round of fs-bench.sh, in reverse order (guard, option 1, plain) so
# order effects show: round 1 left the steady write p99 higher for both
# CWAL runs on few samples (about 750 writes per run).
D=$(cd "$(dirname "$0")" && pwd)
for fs in xfs ext4; do
    WORKDIR=/run/media/root/cwal$fs/cwal-t8 DURATION=40 "$D/run.sh" "$D" \
        "$fs-r2-ginf:cwal:0:CWAL_RESET=pending,CWAL_GUARD=on,CWAL_GUARD_MAX_PCT=1000000,CWAL_WARMUP_S=15" \
        "$fs-r2-opt1:cwal:0:CWAL_RESET=pending,CWAL_WARMUP_S=15" \
        "$fs-r2-plain:plain:0:CWAL_WARMUP_S=15"
done
