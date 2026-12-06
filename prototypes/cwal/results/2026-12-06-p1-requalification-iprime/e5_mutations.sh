#!/usr/bin/env bash
# E5: each mutation against the torture section(s) that should catch it, on
# the I' integrated hooks ReleaseSafe binary (as the historical sweeps used
# ReleaseSafe). Detected = torture.py exits non-zero (RESULT FAIL);
# "none" and the control no-ckpt-skip must pass. Options as the historical
# sweep (results/2026-11-26-postfix-77c5b5a/scripts/postmut.sh).
# Run from prototypes/cwal of the I' tree. Writes logs/E5-<mutation>-<sections>.out
# and E5.csv (mutation,sections,expected,rc,verdict,seconds).
# usage: e5_mutations.sh BIN [PART]   PART = a | b | all (default all)
set -u
R=results/2026-12-06-p1-requalification-iprime
BIN=$1 PART=${2:-all}
W=${CWAL_WORK:-/tmp}/cwal-e5
O="--jobs 7 --powerloss-seeds 1 --survivor-trials 10 --restart-seeds 2 --files 3 8"
CSV=$R/E5.csv
[ -f "$CSV" ] || echo "mutation,sections,expected,rc,verdict,seconds" > "$CSV"
run() { # part mutation expected sections...
  local part=$1 mu=$2 exp=$3; shift 3
  [ "$PART" = all ] || [ "$PART" = "$part" ] || return 0
  local secs="$*" t=$(date +%s) log=$R/logs/E5-$mu-${*// /+}.out
  if [ "$mu" = none ]; then
    CWAL_BIN=$BIN eatmydata python3 -u torture.py --work $W --only $secs $O > "$log" 2>&1
  else
    CWAL_BIN=$BIN CWAL_MUTATE=$mu eatmydata python3 -u torture.py --work $W --only $secs $O > "$log" 2>&1
  fi
  local rc=$? v
  if [ "$exp" = pass ]; then v=$([ $rc = 0 ] && echo "pass" || echo "UNEXPECTED FAIL"); else v=$([ $rc != 0 ] && echo detected || echo "NOT DETECTED"); fi
  echo "$mu,$secs,$exp,$rc,$v,$(( $(date +%s) - t ))" >> "$CSV"
  echo "MUT $mu [$secs] expected=$exp rc=$rc $v $(( $(date +%s) - t ))s"
  rm -rf $W
}
# Part a: control, the P1 mutations, and the historical sweep.
run a none pass crash readers survivors ckptrace ckptreset closeckpt ndangle nrestart enforce delaypoints ownership solosync
run a no-rollback-discard detect solosync
run a no-rollback-discard detect readdep
run a no-rollback-broken detect solosync
run a no-rollback-broken detect readdep
run a no-markers detect crash
run a no-marker-rollback detect powerloss
run a no-cross-flag detect survivors
run a no-cross-flag detect delaypoints
run a no-gate detect readers
run a no-seq-check detect readers
run a no-snapshot-open detect readers
run a no-solo-window detect readers
# Part b.
run b no-rollback-discard detect readdepcrash
run b no-lock-gate detect closeckpt
run b no-ckpt-gate detect closeckpt
run b no-ckpt-validate detect ckptrace
run b no-ckpt-skip pass ckptrace
run b no-ckpt-reset detect ckptreset
run b no-discard-unpublished detect ndangle
run b no-late-alone detect ndangle
run b no-late-alone detect delaypoints
run b no-open-gate detect ndangle
run b no-txn-epoch detect nrestart
run b no-authorizer detect enforce
run b no-frame-guard detect enforce
run b no-backfill-check detect enforce
run b no-root-check detect delaypoints
run b no-repair-lock detect delaypoints
run b no-early-heads detect delaypoints
run b heads-process-wide detect delaypoints
run b no-ownership detect ownership
run b path-keyed-ownership detect ownership
