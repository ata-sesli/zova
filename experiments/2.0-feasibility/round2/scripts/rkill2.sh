#!/bin/bash
# Round 2: resolution killed at POINT, outcome inspected, then retried with RETRY (same|opposite).
D=./zig-out/bin/zova-exp-prepare
DIR=$1; MODE=$2; HOW=$3; POINT=$4; RETRY=$5
rm -rf $DIR; mkdir -p $DIR; $D create $DIR >/dev/null
HP=
if [ $MODE = online ]; then $D hold $DIR 60000 > /dev/null & HP=$!; sleep 0.3; fi
$D prep $DIR 5 basic >/dev/null
CWAL_KILL=$POINT $D resolve $DIR 5 $HOW > /dev/null 2>&1; rc=$?
after=$($D outcome $DIR 5 | sed 's/outcome 5: //')
if [ $RETRY = same ]; then R=$HOW; else [ $HOW = commit ] && R=abort || R=commit; fi
retry=$($D resolve $DIR 5 $R | sed 's/resolve 5 //')
ins=$($D inspect $DIR)
counts=$(echo "$ins" | grep '^counts' | sed 's/counts //')
holds=$(echo "$ins" | grep -c '^hold ')
busy=$(echo "$ins" | grep -c 'Busy')
side=$(ls $DIR | grep -c 'cwal-prep-[0-9]')
final=$($D outcome $DIR 5 | sed 's/outcome 5: //; s/ held=.*//')
[ -n "$HP" ] && kill $HP 2>/dev/null; wait 2>/dev/null
# Verdict: an outcome visible before the retry is final; a retry that recorded fixes its own
# decision; the retry reports the final outcome; rows match it; nothing held.
a=${after%% *}
ro=$(echo "$retry" | sed 's/.*outcome=\([a-z]*\).*/\1/'); rr=$(echo "$retry" | sed 's/.*recorded=//')
exp=$final
rows=$([ "$final" = committed ] && echo "2200 2200 2000" || echo "2000 2000 2000")
ok=OK
if [ $a = committed ] || [ $a = aborted ]; then [ "$final" = $a ] || ok=BAD; fi
if [ "$rr" = true ]; then [ "$final" = $([ $R = commit ] && echo committed || echo aborted) ] || ok=BAD; fi
[ "$ro" = "$final" ] || ok=BAD
case "$final" in committed|aborted) ;; *) ok=BAD;; esac
[[ "$counts" == "$rows integrity ok" ]] || ok=BAD
[ $holds = 0 ] && [ $busy = 0 ] && [ $side = 0 ] || ok=BAD
echo "$ok $MODE $HOW@$POINT exit=$rc after=[$after] retry-$R=[$retry] final=$final counts=[$counts] holds=$holds busy=$busy sidecars=$side"
