#!/bin/bash
# WAL allocation overhead on ext4 and XFS (loop images on the btrfs disk,
# mounted by ~/cwal-t8/fsimg/mount.sh): plain, option 1 and the guard
# without a size cap (the new default), closed loop 40 s, warm-up 15 s,
# one round, as option 2's fs-bench.sh.
D=$(cd "$(dirname "$0")" && pwd)
for fs in ext4 xfs; do
    WORKDIR=/run/media/root/cwal$fs/cwal-t8 DURATION=40 "$D/run.sh" "$D" \
        "$fs-plain:plain:0:CWAL_WARMUP_S=15" \
        "$fs-opt1:cwal:0:CWAL_RESET=pending,CWAL_WARMUP_S=15" \
        "$fs-ginf:cwal:0:CWAL_RESET=pending,CWAL_GUARD=on,CWAL_GUARD_MAX_PCT=1000000,CWAL_WARMUP_S=15"
done
