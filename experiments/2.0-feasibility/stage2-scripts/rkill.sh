#!/bin/bash
# Resolution killed at POINT, then retried.
D=./zig-out/bin/zova-exp-prepare
DIR=$1; MODE=$2; POINT=$3; HOW=${4:-commit}
mkdir -p $DIR; $D create $DIR >/dev/null
HP=
if [ $MODE = online ]; then $D hold $DIR 60000 > $DIR.hold.out & HP=$!; sleep 0.3; fi
$D prep $DIR 5 basic >/dev/null
CWAL_KILL=$POINT $D resolve $DIR 5 $HOW > /dev/null 2>&1; rc=$?
echo "[$MODE resolve-$HOW killed at $POINT] exit=$rc sidecar=$(ls $DIR | grep -c 'cwal-prep-[0-9]$')"
$D inspect $DIR 2>&1 | grep -v "^stats" | sed 's/^/  after kill: /'
$D resolve $DIR 5 $HOW 2>&1 | sed 's/^/  retry: /'
$D inspect $DIR 2>&1 | grep -v "^stats\|^member" | sed 's/^/  final: /'
[ -n "$HP" ] && kill $HP 2>/dev/null; wait 2>/dev/null
true
