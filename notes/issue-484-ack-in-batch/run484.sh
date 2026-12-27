#!/bin/bash
# run484.sh: the #484 window. 8 gate runs, base (main) against ackin (the
# ack in the batch's transaction). Hard stop at 15 minutes.
D=~/.cache/zova-lane-t-scratch/g484; O=$D/q484
[ -z "$LD_PRELOAD" ] || { echo "LD_PRELOAD is set"; exit 1; }
[ "$(stat -f -c %T $D)" = btrfs ] || exit 1
[ -e $O ] && { echo "$O exists"; exit 1; }
mkdir -p $O; cd $D || exit 1; SECONDS=0
for r in 1:unique:base 1:unique:ackin 1:composite:ackin 1:composite:base 2:unique:ackin 2:unique:base 2:composite:base 2:composite:ackin; do
  IFS=: read n s v <<<"$r"; t=$SECONDS; [ $t -lt 900 ] || { echo "15 minutes are over"; exit 1; }
  timeout $((900 - t)) ./$v $O/db 400000 1 40 $s gate 50 trace > $O/$n-$s-$v.txt 2>&1; e=$?
  echo "$(date +%T) $r: exit $e, $((SECONDS - t)) s, load $(cut -d' ' -f1-3 /proc/loadavg)"
  grep "^  $s pass" $O/$n-$s-$v.txt >/dev/null || { tail -3 $O/$n-$s-$v.txt; exit 1; }
done
echo "took $SECONDS s"
