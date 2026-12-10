#!/bin/bash
# Usage: rwin.sh DIR commit|abort open|cut|both
# Process A prepares and pauses inside its window (prep-before-rollback);
# process B opens (and/or cuts) the replication-enabled set meanwhile.
D=$1; HOW=$2; WHAT=$3; BIN=zig-out/bin/zova-exp-prepare
rm -rf $D; mkdir -p $D/pause
CWAL_PAUSE=prep-before-rollback CWAL_PAUSE_DIR=$D/pause CWAL_LABEL=a $BIN replprep $D $HOW > $D/a.log 2>&1 &
A=$!
for i in $(seq 1 600); do [ -e $D/pause/a.prep-before-rollback.reached ] && break; sleep 0.05; done
[ -e $D/pause/a.prep-before-rollback.reached ] || { echo "A never reached the pause"; cat $D/a.log; exit 1; }
echo "--- B while A is paused inside its prepare window"
case $WHAT in open|both) timeout 20 $BIN replopen $D 2>&1 ;; esac
case $WHAT in cut|both) CWAL_MUTATE=no-window-cut timeout 20 $BIN replcut $D 2>&1 ;; esac
touch $D/pause/a.prep-before-rollback.go
wait $A; echo "A exit $?"
echo "--- A"; cat $D/a.log
