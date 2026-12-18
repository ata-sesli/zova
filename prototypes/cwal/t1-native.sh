#!/usr/bin/env bash
# T1 native run: the torture sections that exercise the checkpoint counter's
# memory ordering (readers, ckptrace, ckptreset, closeckpt, nreaders) plus the
# crash, recovery and power-loss sections, then repeated ckptrace runs and one
# with CWAL_MUTATE=no-ckpt-validate,ckpt-past-cut, which must fail. The
# integrated build's head check (ckpt-past-cut, #416) covers what the counter
# check (no-ckpt-validate) does, so only the pair is caught there (the comment
# at the counter check in src/cwal/cwal.zig); the prototype has no head check
# and ignores the second name. The options match the Apple Silicon run in
# results/2026-11-27-macos-arm64-0f418a0/.
#
# usage: t1-native.sh LOGDIR WORKDIR
# env:   CWAL_BIN (required; an integrated build needs -Dtest-hooks=true),
#        JOBS (default: CPU count), CKPTRACE_RUNS (default 4),
#        SECTION_TIMEOUT seconds per torture call (default 1800).
# Exits non-zero when any section fails or the mutation is not detected.
set -u
LOGS=$1 WORK=$2
: "${CWAL_BIN:?set CWAL_BIN to the cwal binary under test}"
JOBS=${JOBS:-$(getconf _NPROCESSORS_ONLN)}
CKPTRACE_RUNS=${CKPTRACE_RUNS:-4}
SECTION_TIMEOUT=${SECTION_TIMEOUT:-1800}
OPTS="--jobs $JOBS --powerloss-seeds 1 --ncap 300 --allcap 400 --survivor-trials 5 --restart-seeds 1 --io-positions 4 --files 2 3 8"
cd "$(dirname "$0")"
mkdir -p "$LOGS"
export CWAL_BIN
failed=0

# torture LOG EXPECT SECTIONS...: EXPECT is pass or fail.
torture() {
  local log=$1 expect=$2; shift 2
  local t=$SECONDS rc
  echo "== $log: torture.py --only $* (expect $expect)"
  # perl's alarm is the timeout: macOS has no timeout(1).
  perl -e "alarm $SECTION_TIMEOUT; exec @ARGV" python3 -u torture.py --work "$WORK" $OPTS --only "$@" > "$LOGS/$log" 2>&1
  rc=$?
  rm -rf "$WORK"
  grep -h 'ckpt_violations\|failures=' "$LOGS/$log" | tail -n 3
  echo "   rc=$rc $(tail -n 1 "$LOGS/$log" | cut -c1-60) $((SECONDS - t))s"
  if [ "$expect" = pass ] && [ "$rc" -ne 0 ]; then failed=1; echo "   FAILED"; fi
  if [ "$expect" = fail ] && { [ "$rc" -eq 0 ] || ! grep -q 'RESULT FAIL' "$LOGS/$log"; }; then
    failed=1; echo "   FAILED: the mutation was not detected"
  fi
}

echo "BIN $CWAL_BIN jobs=$JOBS ckptrace_runs=$CKPTRACE_RUNS timeout=${SECTION_TIMEOUT}s"
for s in ownership delaypoints readers ckptrace ckptreset closeckpt nreaders powerloss; do
  torture "$s.log" pass "$s"
done
# `recovery` runs only inside `crash` (it needs that section's torn states).
torture crash-recovery.log pass crash recovery
for i in $(seq 2 "$CKPTRACE_RUNS"); do
  torture "ckptrace-run$i.log" pass ckptrace
done
export CWAL_MUTATE=no-ckpt-validate,ckpt-past-cut
torture ckptrace-mutated-no-ckpt-validate.log fail ckptrace
unset CWAL_MUTATE

if [ "$failed" -ne 0 ]; then echo "RESULT FAIL"; exit 1; fi
echo "RESULT PASS"
