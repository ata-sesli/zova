#!/usr/bin/env bash
# E6: the historical reduced matrix (options of results/2026-11-26-postfix-77c5b5a,
# scripts/postfix.sh) on the I' integrated hooks binaries, every torture
# section that exists at 8825083, split in two parts per build so that each
# local run stays under 30 minutes. solosync, readdep and readdepcrash are
# E1-E3. Run from prototypes/cwal. Writes logs/E6-<Mode>-<part>.out.
# usage: e6_matrix.sh MODE PART   (MODE Debug|ReleaseSafe|ReleaseFast, PART a|b|g)
set -u
R=results/2026-12-06-p1-requalification-iprime
mode=$1 part=$2
O="--jobs 8 --powerloss-seeds 1 --ncap 300 --allcap 400 --survivor-trials 5 --restart-seeds 1 --io-positions 4 --files 2 3 8"
A="crash recovery powerloss readers survivors ckptrace ckptreset closeckpt nfiles nrestart ndangle nreaders nsem nsemcrash"
B="scale writers longsnap ckptpoints ckptkill ioerr ioerrreaders permissions allevents recchain readerkill delaypoints ownership enforce"
# Part g: guardcrash needs the T8 guard environment (as in
# results/2026-11-29-t8-guard-followup-aeb99f0/torture.sh); without it no
# guard event occurs and the section fails on `not total`.
secs=$A; [ "$part" = b ] && secs=$B
if [ "$part" = g ]; then secs=guardcrash; export CWAL_GUARD=on CWAL_TORTURE_AUTOCKPT=8 CWAL_RESET=pending CWAL_RESET_REFUSE=1; fi
t=$(date +%s)
CWAL_BIN=$PWD/zig-out-integrated-hooks-$mode/bin/cwal eatmydata python3 -u torture.py --work "${CWAL_WORK:-/tmp}/cwal-e6-$mode-$part" --only $secs $O > $R/logs/E6-$mode-$part.out 2>&1
rc=$?
echo "E6 $mode $part rc=$rc $(grep -h '^RESULT' $R/logs/E6-$mode-$part.out) $(( $(date +%s) - t ))s"
