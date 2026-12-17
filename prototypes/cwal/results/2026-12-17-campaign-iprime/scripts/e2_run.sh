#!/bin/bash
# E2 (sustained workload): plain WAL vs CWAL, 600 s, 3 runs per mode in
# alternating order, on btrfs, with the campaign harness binary (I' + the
# workload.zig-only patch). The request's command plus the production
# checkpoint settings: --ckpt-every 0 --autocheckpoint 1000 (Zova CWAL sets
# use autocheckpoint 1000; with the default 0 the writer's autoCheckpoint,
# WAL reset and guard never run). CWAL_WARMUP_S=400 makes the `phase`,
# `steady` and `wait` steady figures cover the final third. No CWAL_GUARD /
# CWAL_RESET (they do not exist without test hooks). Then one strace run
# (60 s, not timed) per mode.
# usage: e2_run.sh BIN SETS RESULTS_DIR
set -u
BIN=$1 SETS=$2 RES=$3
WP=/home/atawirtz/workspace/zova-17d60d492ccfd32a/iprime-ref/prototypes/cwal/workload.py
OUT=$RES/raw/E2
mkdir -p "$OUT" "$SETS"
unset LD_PRELOAD
COMMON=(--bin "$BIN" --dir "$SETS" --scenarios mixed --rate 30 --readers 16 --read-rate 50
        --duration 600 --report 30 --ckpt-every 0 --autocheckpoint 1000 --ckpt-samples --check)
orders=("plain cwal" "cwal plain" "plain cwal")
for rep in 1 2 3; do
  for mode in ${orders[$((rep-1))]}; do
    echo "$(date +%T) == E2 rep $rep mode $mode start"
    rawd=$OUT/rep$rep-$mode
    CWAL_WARMUP_S=400 python3 -u "$WP" "${COMMON[@]}" --modes "$mode" --raw "$rawd" > "$OUT/E2-$mode-$rep.workload.out" 2>&1
    rc=$?
    mv "$rawd/mixed-$mode-r16.log" "$OUT/E2-$mode-$rep.out"
    mv "$rawd/mixed-$mode-r16.check" "$OUT/E2-$mode-$rep.check"
    rmdir "$rawd"
    echo "$(date +%T) == E2 rep $rep mode $mode rc=$rc $(head -c 60 "$OUT/E2-$mode-$rep.check") $(grep -o 'peak_wal_mb=[0-9.]*' "$OUT/E2-$mode-$rep.out")"
  done
done
echo "$(date +%T) == traced runs (60 s, not timed)"
for mode in plain cwal; do
  d=$SETS/trace-$mode
  rm -rf "$d"; cp -a "$SETS/seed-wal" "$d"
  strace -f -y -qq -e trace=fsync,fdatasync,sync_file_range -o "$OUT/E2-$mode-strace.strace" \
    "$BIN" wrun "$d" --mode $mode --scenario mixed --rate 30 --readers 16 --read-rate 50 --duration-s 60 --report-s 30 \
    --ckpt-every 0 --autocheckpoint 1000 --long-readers 0 --hold-ms 1000 --gap-ms 0 > "$OUT/E2-$mode-strace.out" 2>&1
  echo "rc=$?" >> "$OUT/E2-$mode-strace.out"
  "$BIN" wcheck "$d" --mode $mode > "$OUT/E2-$mode-strace.check" 2>&1
  echo "$(date +%T) == traced $mode $(tail -1 "$OUT/E2-$mode-strace.check" | head -c 60)"
  rm -rf "$d"
done
echo "$(date +%T) E2 DONE"
