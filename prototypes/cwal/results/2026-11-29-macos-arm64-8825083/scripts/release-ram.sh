#!/bin/bash
# Release modes: ordering sections, 4 ckptrace runs and the mutation, with the
# work directory on a 2 GiB APFS RAM disk.
V=/Volumes/wipesides/codebase-memory-mcp-cache/cwal-verify2
OPTS="--jobs 6 --powerloss-seeds 1 --ncap 300 --allcap 400 --survivor-trials 5 --restart-seeds 1 --io-positions 4 --files 2 3 8"
dev=$(hdiutil attach -nomount ram://4194304 | awk '{print $1}')
diskutil erasevolume APFS cwalram $dev
mount | grep cwalram
cd $V/zova/prototypes/cwal
W=/Volumes/cwalram/w
run() { # mode log sections...
  local m=$1 log=$2; shift 2; local t=$SECONDS
  python3 -u torture.py --work $W $OPTS --only "$@" > $V/logs/t1-$m/$log 2>&1; local rc=$?
  rm -rf $W
  echo "$m $log rc=$rc $(tail -n 1 $V/logs/t1-$m/$log | cut -c1-60) $((SECONDS-t))s"
  grep -h 'ckpt_violations' $V/logs/t1-$m/$log | grep '^cwal:' | tail -n 1 | sed -E "s/.*('ckpt_races': [0-9]+).*('ckpt_violations': [0-9]+).*/    \1 \2/"
}
for m in ReleaseSafe ReleaseFast; do
  mkdir -p $V/logs/t1-$m
  export CWAL_BIN=$V/bin-$m/bin/cwal
  echo "=== $m start $(date +%H:%M:%S) $CWAL_BIN"
  run $m ordering.log ownership readers ckptreset closeckpt nreaders
  for i in 1 2 3 4; do run $m ckptrace-run$i.log ckptrace; done
  CWAL_MUTATE=no-ckpt-validate run $m ckptrace-mutated-no-ckpt-validate.log ckptrace
done
hdiutil detach /Volumes/cwalram
echo RELEASE-DONE
