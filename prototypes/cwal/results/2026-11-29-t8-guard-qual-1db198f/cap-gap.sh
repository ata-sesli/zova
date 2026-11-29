#!/bin/bash
# Size cap and checkpoint progress with an intermittent long-lived reader:
# closed loop 60 s (warm-up 15 s), 16 readers x 50/s plus 1 long reader that
# holds each snapshot 3 s and pauses 2 s. After each hold the WAL can be
# copied in full and restarted, unless a short reader refuses the reset,
# with the WAL then well past the guard's cap. One round.
D=$(cd "$(dirname "$0")" && pwd)
EXTRA="--long-readers 1 --hold-ms 3000 --gap-ms 2000" DURATION=60 "$D/run.sh" "$D" \
    "gap-plain:plain:0:CWAL_WARMUP_S=15" \
    "gap-opt1:cwal:0:CWAL_RESET=pending,CWAL_WARMUP_S=15" \
    "gap-g200:cwal:0:CWAL_RESET=pending,CWAL_GUARD=on,CWAL_GUARD_MAX_PCT=200,CWAL_WARMUP_S=15" \
    "gap-ginf:cwal:0:CWAL_RESET=pending,CWAL_GUARD=on,CWAL_GUARD_MAX_PCT=1000000,CWAL_WARMUP_S=15"
