#!/usr/bin/env bash
# Resume after the #303 pause: the baseline's last step, then every step on
# the multi-writer engine. Run from prototypes/cwal; see baseline.sh and
# torture.sh for the variables.
set -u
D=$(cd "$(dirname "$0")" && pwd)
W=${CWAL_WORK:?}
SECONDS=0
CWAL_BIN=${BASE_HOOKS_BIN:?} timeout 3600 python3 torture.py --jobs "${JOBS:-8}" --work "$W/baseline-enforcement" --files 2 3 4 8 16 31 --only delaypoints ownership enforce > "$D/baseline-enforcement.out" 2>&1
echo "baseline-enforcement exit=$? ${SECONDS}s" | tee -a "$D/baseline-enforcement.out" >&2
rm -rf "${W:?}/baseline-enforcement"
CWAL_WORK=$W/mw "$D/torture.sh"
