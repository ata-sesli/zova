#!/usr/bin/env bash
# T6 run (#300): the R6 reproducers, torture sections and model run on an
# integrated build with test hooks.
#  1. delaypoints DP_RUNS times without a mutation: every case passes.
#  2. delaypoints once per mutation in MUTATIONS: exactly the listed cases
#     fail, and no other case does.
#  3. the R6 torture sections (ckptrace ckptreset ckptkill ckptpoints
#     powerloss, then crash with recovery) with --files 1 2 4 and default
#     caps. ckptkill and ckptpoints run only the 1- and 2-file sets.
#  4. model.py --model protocol: the foreign-checkpoint runs with and
#     without power loss, then each protocol mutation, which must be caught.
# The R6 crash images are Zig tests in src/cwal/cwal_tests.zig: run
# `zig build test-cwal` beside this script.
#
# usage: t6-run.sh LOGDIR WORKDIR
# env:   CWAL_BIN (required; an integrated build with -Dtest-hooks=true),
#        JOBS (default: CPU count), DP_RUNS (default 20),
#        SECTION_TIMEOUT seconds per torture call (default 3600),
#        SKIP (space-separated step names to skip: dp mutations torture model).
# Exits non-zero when any step fails or a mutation is not detected.
set -u
LOGS=$1 WORK=$2
: "${CWAL_BIN:?set CWAL_BIN to the cwal binary under test}"
JOBS=${JOBS:-$(getconf _NPROCESSORS_ONLN)}
DP_RUNS=${DP_RUNS:-20}
SECTION_TIMEOUT=${SECTION_TIMEOUT:-3600}
SKIP=" ${SKIP:-} "
OPTS="--jobs $JOBS --files 1 2 4"
cd "$(dirname "$0")"
mkdir -p "$LOGS"
export CWAL_BIN
failed=0

# A mutation and the delaypoints cases it must fail, separated by '|'.
# no-repair-lock is the reproducers' mutation for "outsider stays open" and
# "truncate". With it, "outsider stays open" fails on the refusal: the
# backfill check, behind the repair lock, refuses with ProtocolViolation
# instead of Busy, and no WAL changes. Only the pair with no-backfill-check
# truncates the WALs after the outsider's checkpoint (supporting evidence).
# no-backfill-check also fails both R3 cases. no-root-check and
# no-torn-page-check are caught by Zig crash-image tests in
# src/cwal/cwal_tests.zig (zig build test-cwal).
MUTATIONS=(
  "no-repair-lock=R6: same, outsider stays open|R6: foreign ckpt attempt before truncation"
  "no-repair-lock,no-backfill-check=R6: foreign ckpt during recovery, outsider dies|R6: same, outsider stays open|R6: foreign ckpt attempt before truncation|R3: foreign checkpoint + late alone|R3: same, opener holds another set"
)

skipped() { case $SKIP in *" $1 "*) echo "== $1: skipped"; return 0;; esac; return 1; }

# torture LOG SECTIONS...: every case must pass.
torture() {
  local log=$1; shift
  local t=$SECONDS rc
  echo "== $log: torture.py --only $*"
  # perl's alarm is the timeout: macOS has no timeout(1).
  perl -e "alarm $SECTION_TIMEOUT; exec @ARGV" python3 -u torture.py --work "$WORK" $OPTS --only "$@" > "$LOGS/$log" 2>&1
  rc=$?
  rm -rf "$WORK"
  grep -h 'failures=' "$LOGS/$log" | tail -n 3
  echo "   rc=$rc $(tail -n 1 "$LOGS/$log" | cut -c1-60) $((SECONDS - t))s"
  if [ "$rc" -ne 0 ]; then failed=1; echo "   FAILED"; fi
}

# The names of a delaypoints log's failed cases, one per line, sorted.
failed_cases() { sed -n 's/^FAIL \(.*[^ ]\) *|.*/\1/p' "$1" | sort; }

echo "BIN $CWAL_BIN jobs=$JOBS dp_runs=$DP_RUNS timeout=${SECTION_TIMEOUT}s"
if ! skipped dp; then
  for i in $(seq 1 "$DP_RUNS"); do
    torture "delaypoints-run$i.log" delaypoints
  done
fi

if ! skipped mutations; then
  for m in "${MUTATIONS[@]}"; do
    mut=${m%%=*}
    want=$(tr '|' '\n' <<< "${m#*=}" | sort)
    log=delaypoints-mutated-${mut//,/+}.log
    echo "== $log: CWAL_MUTATE=$mut torture.py --only delaypoints"
    t=$SECONDS
    CWAL_MUTATE=$mut perl -e "alarm $SECTION_TIMEOUT; exec @ARGV" python3 -u torture.py --work "$WORK" $OPTS --only delaypoints > "$LOGS/$log" 2>&1
    rc=$?
    rm -rf "$WORK"
    got=$(failed_cases "$LOGS/$log")
    echo "   rc=$rc $((SECONDS - t))s; failed cases:"
    sed 's/^/     /' <<< "${got:-(none)}"
    if [ "$got" != "$want" ]; then
      failed=1
      echo "   FAILED: expected exactly these cases to fail:"
      sed 's/^/     /' <<< "$want"
    fi
  done
fi

if ! skipped torture; then
  for s in ckptrace ckptreset ckptkill ckptpoints powerloss; do
    torture "$s.log" "$s"
  done
  # `recovery` runs only inside `crash` (it needs that section's torn states).
  torture crash-recovery.log crash recovery
fi

if ! skipped model; then
  echo "== model-protocol.log: model.py --model protocol"
  t=$SECONDS
  perl -e "alarm $SECTION_TIMEOUT; exec @ARGV" python3 -u model.py --model protocol > "$LOGS/model-protocol.log" 2>&1
  rc=$?
  tail -n 3 "$LOGS/model-protocol.log"
  echo "   rc=$rc $((SECONDS - t))s"
  if [ "$rc" -ne 0 ]; then failed=1; echo "   FAILED"; fi
fi

if [ "$failed" -ne 0 ]; then echo "RESULT FAIL"; exit 1; fi
echo "RESULT PASS"
