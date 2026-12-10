#!/bin/bash
# Stage 2 kill matrix: prepare killed at POINT (online: another process keeps the
# set open; offline: nobody does), then inspect, resolve commit, inspect.
D=./zig-out/bin/zova-exp-prepare
DIR=$1; MODE=$2; POINT=$3; MUT=${4:-}
mkdir -p $DIR; $D create $DIR >/dev/null
HP=
if [ $MODE = online ]; then $D hold $DIR 60000 > $DIR.hold.out & HP=$!; sleep 0.3; fi
CWAL_KILL=$POINT CWAL_MUTATE=$MUT $D prep $DIR 5 basic > $DIR.prep.out 2>&1; rc=$?
echo "[$MODE $POINT ${MUT:-}] prep exit=$rc $(grep -c '^prepared' $DIR.prep.out) prepared"
ls $DIR | grep -q cwal-prep- && echo "  sidecar: $(ls $DIR | grep cwal-prep-)"
$D inspect $DIR 2>&1 | sed 's/^/  after kill: /'
$D resolve $DIR 5 commit 2>&1 | sed 's/^/  /'
$D inspect $DIR 2>&1 | grep -v "^member" | sed 's/^/  after resolve: /'
[ -n "$HP" ] && kill $HP 2>/dev/null; wait 2>/dev/null
true
