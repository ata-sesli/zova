#!/bin/bash
# T7 torture on the integrated debug hooks build (prototypes/cwal:
# zig build -Dimpl=integrated -Dtest-hooks=true -p zig-out-int-dbg).
# Sections ownership (T3 plus the T7 hard-link and bind-mount cases),
# delaypoints, readers, nreaders, crash and powerloss, with the options of
# prototypes/cwal/t1-native.sh. Writes torture.out here.
set -u
D=$(cd "$(dirname "$0")" && pwd)
cd "$D/../.."
sha256sum zig-out-int-dbg/bin/cwal
CWAL_BIN=zig-out-int-dbg/bin/cwal python3 -u torture.py --work "$HOME/cwal-t8/t7-torture" \
    --jobs 4 --powerloss-seeds 1 --ncap 300 --allcap 400 --survivor-trials 5 --restart-seeds 1 --io-positions 4 --files 2 3 8 \
    --only ownership delaypoints readers nreaders crash powerloss
