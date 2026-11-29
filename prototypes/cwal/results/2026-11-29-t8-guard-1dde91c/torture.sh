#!/usr/bin/env bash
# T8 option 3 crash torture. Run from prototypes/cwal. Writes torture-guard-*.out here.
set -u
D=$(cd "$(dirname "$0")" && pwd)
export CWAL_BIN=zig-out-int-dbg/bin/cwal CWAL_GUARD=on CWAL_TORTURE_AUTOCKPT=8
# nfiles ran first (torture-guard-nfiles.out, same settings) before a pause.
# A: no reset, so every autocheckpoint with a fully copied member takes the guard.
CWAL_RESET=off timeout 900 python3 torture.py --jobs 8 --work ~/cwal-t8/torture --files 2 3 8 --allcap 1000 \
  --only guardcrash allevents ckptpoints > "$D/torture-guard-noreset.out" 2>&1
echo "A exit=$?" >> "$D/torture-guard-noreset.out"
# B: option 1 reset first, guard on refusal (readers hold marks).
CWAL_RESET=pending timeout 600 python3 torture.py --jobs 8 --work ~/cwal-t8/torture --files 2 3 8 \
  --only readers nreaders nrestart ckptpoints > "$D/torture-guard-pending.out" 2>&1
echo "B exit=$?" >> "$D/torture-guard-pending.out"
