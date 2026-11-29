#!/bin/bash
# Size cap and checkpoint progress under long-lived readers and sustained
# write pressure: closed loop 60 s (warm-up 15 s), 16 readers x 50/s plus 2
# long readers that each hold every snapshot 5 s, back to back. One round.
D=$(cd "$(dirname "$0")" && pwd)
EXTRA="--long-readers 2 --hold-ms 5000" DURATION=60 "$D/run.sh" "$D" \
    "long-plain:plain:0:CWAL_WARMUP_S=15" \
    "long-opt1:cwal:0:CWAL_RESET=pending,CWAL_WARMUP_S=15" \
    "long-g200:cwal:0:CWAL_RESET=pending,CWAL_GUARD=on,CWAL_GUARD_MAX_PCT=200,CWAL_WARMUP_S=15" \
    "long-ginf:cwal:0:CWAL_RESET=pending,CWAL_GUARD=on,CWAL_GUARD_MAX_PCT=1000000,CWAL_WARMUP_S=15"
