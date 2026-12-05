#!/usr/bin/env bash
# #295 membership torture sections (bind, unbind, split, churn), as run for
# this folder. Run from the repository root after
#   zig build && zig build cwal-membership-driver
#   (cd prototypes/cwal && zig build -Dimpl=integrated -Dtest-hooks=true)
# with Zig 0.17. Set sizes: bind 4 and 30 files, unbind 4 and 30 files,
# split 1 file; every pause point killed once; up to 15 sampled power-loss
# points per call and size; churn 2 rounds on 4 and 30 files. Each reopen
# runs the driver's I1-I4 check, quick_check on every member, and
# `zova check --deep`.
set -u
D=$(cd "$(dirname "$0")/.." && pwd)
W=${CWAL_WORK:-/tmp/cwal-295}
nice -n 19 eatmydata python3 prototypes/cwal/torture.py --work "$W" --jobs "${JOBS:-8}" \
    --only bind unbind split churn --membership-plcap 15 --powerloss-seeds 1 --churn-rounds 2 \
    > "$D/torture-smoke.out" 2>&1
echo "exit=$?" | tee -a "$D/torture-smoke.out"
