#!/usr/bin/env bash
# Follow-up torture with the guard: resets on but refused by the test fault
# (the guard is now taken only with the resets on). Run from prototypes/cwal
# with the debug hooks build zig-out-int-dbg. Writes torture-*.out here.
set -u
D=$(cd "$(dirname "$0")" && pwd)
export CWAL_BIN=zig-out-int-dbg/bin/cwal CWAL_GUARD=on CWAL_TORTURE_AUTOCKPT=8 CWAL_RESET=pending CWAL_RESET_REFUSE=1
# A: crash and power loss at every guard event (2, 3, 8 files), all-event
# crash and power loss with recovery chains (3, 8 files), then the metadata
# power-loss matrix.
timeout 1500 python3 torture.py --jobs 8 --work ~/cwal-t8/torture --files 2 3 8 --allcap 1000 \
  --only guardcrash allevents recchain > "$D/torture-guard-allevents.out" 2>&1
echo "A exit=$?" >> "$D/torture-guard-allevents.out"
# B: injected I/O errors for 2, 3 and 8 files.
timeout 600 python3 torture.py --jobs 8 --work ~/cwal-t8/torture --files 2 3 8 \
  --only ioerr > "$D/torture-ioerr.out" 2>&1
echo "B exit=$?" >> "$D/torture-ioerr.out"
