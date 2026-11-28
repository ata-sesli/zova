#!/bin/bash
# WAL allocation overhead on ext4 and XFS (loop images on the btrfs disk):
# plain, option 1 and option 2 (150%), closed loop 40 s, warm-up 15 s, one round.
D=$(cd "$(dirname "$0")" && pwd)
cd "$D"
for fs in ext4 xfs; do
    WORKDIR=/run/media/root/cwal$fs/cwal-t8 DURATION=40 ./run-fs.sh "$D" \
        "$fs-plain:plain:0:CWAL_WARMUP_S=15" \
        "$fs-opt1:cwal:0:CWAL_RESET=pending,CWAL_WARMUP_S=15" \
        "$fs-p150:cwal:0:CWAL_RESET=pending,CWAL_PRESSURE_PCT=150,CWAL_WARMUP_S=15"
done
