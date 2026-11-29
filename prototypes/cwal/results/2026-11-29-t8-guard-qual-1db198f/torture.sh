#!/usr/bin/env bash
# T8 option 3 qualification: the torture suites not yet run with the guard.
# Run from prototypes/cwal. Writes torture-*.out here.
set -u
D=$(cd "$(dirname "$0")" && pwd)
export CWAL_BIN=zig-out-int-dbg/bin/cwal CWAL_GUARD=on CWAL_TORTURE_AUTOCKPT=8
# A: all-event crash and power loss with recovery chains, then the metadata
# power-loss matrix. Resets off, so every autocheckpoint with a fully copied
# member takes the guard.
CWAL_RESET=off timeout 1500 python3 torture.py --jobs 8 --work ~/cwal-t8/torture --files 3 8 --allcap 1000 \
  --only allevents recchain > "$D/torture-allevents.out" 2>&1
echo "A exit=$?" >> "$D/torture-allevents.out"
# B: single-file power loss at every writer event, and injected I/O errors
# for 2, 3 and 8 files.
CWAL_RESET=off timeout 1200 python3 torture.py --jobs 8 --work ~/cwal-t8/torture --files 2 3 8 \
  --only powerloss ioerr > "$D/torture-powerloss-ioerr.out" 2>&1
echo "B exit=$?" >> "$D/torture-powerloss-ioerr.out"
# C (after B's timeout): ioerr alone, then the cwal half of powerloss with
# its recovery step (powerloss-cwal.py).
CWAL_RESET=off timeout 600 python3 torture.py --jobs 8 --work ~/cwal-t8/torture --files 2 3 8 \
  --only ioerr > "$D/torture-ioerr.out" 2>&1
echo "C exit=$?" >> "$D/torture-ioerr.out"
CWAL_RESET=off timeout 1800 python3 "$D/powerloss-cwal.py" ~/cwal-t8/torture > "$D/torture-powerloss-cwal.out" 2>&1
echo "D exit=$?" >> "$D/torture-powerloss-cwal.out"
