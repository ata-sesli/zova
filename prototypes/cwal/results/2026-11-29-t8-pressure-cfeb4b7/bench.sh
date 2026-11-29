#!/bin/bash
# Interleaved rounds: round 1 forward, round 2 reverse; fixed-rate 75 s
# (30 writer ops/s, warm-up 30 s), closed loop 45 s (warm-up 15 s).
D=$(cd "$(dirname "$0")" && pwd)
cd "$D"
DURATION=75 ./run.sh "$D" $(cat specs-r1f.txt)
DURATION=45 ./run.sh "$D" $(cat specs-r1c.txt)
DURATION=75 ./run.sh "$D" $(cat specs-r2f.txt)
DURATION=45 ./run.sh "$D" $(cat specs-r2c.txt)
