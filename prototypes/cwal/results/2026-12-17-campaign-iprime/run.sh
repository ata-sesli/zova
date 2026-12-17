#!/usr/bin/env bash
# Command lines of the 2026-12-17 I′ campaign, in the order they ran.
# Paths are those of the campaign host; adjust B, C and RES to rerun.
set -euo pipefail
B=/home/atawirtz/workspace/zova-17d60d492ccfd32a
C=~/.cache/zova-campaign-iprime          # binaries, seed sets
RES=$B/iprime-results/prototypes/cwal/results/2026-12-17-campaign-iprime
export PATH=/home/atawirtz/tools/zig-x86_64-linux-0.17.0:$PATH

# --- builds -------------------------------------------------------------
# Branches added after the first report (approved 2026-12-17), worktrees from $B/iprime-ref:
#   work/cwal-campaign-iprime-torture  $B/iprime-torture  fb2f072 + 2204a70 (R1) + 63d2f7f (R6), torture.py only
#   work/cwal-campaign-iprime-r2       $B/iprime-r2       fb2f072 + 0a7ece4 + e7b378b (R2 hooks + torture.py)
#   work/cwal-campaign-iprime-r5       $B/iprime-r5       fb2f072 + 091b9eb (#303 bench port)
# R2 binaries:
#   (cd $B/iprime-r2/prototypes/cwal && zig build -Dimpl=integrated -Dtest-hooks=true -Doptimize=ReleaseSafe -p zig-out-integrated-hooks-ReleaseSafe)
#   (cd $B/iprime-r2/prototypes/cwal && for m in ReleaseFast ReleaseSafe; do zig build -Dimpl=integrated -Dtest-hooks=false -Doptimize=$m -p zig-out-integrated-nohooks-$m; done)
# R5 benchmark binary: built by scripts/bench-commit-modes.sh (below).
# I′ (fb2f072), detached worktree $B/iprime-ref:
#   (cd $B/iprime-ref/prototypes/cwal && IMPLS=integrated bash results/2026-12-06-p1-requalification-iprime/build.sh)
# The runs used the retained 2026-12-06 binaries (same commit, other build
# path; function-level identical, logs/N0-rebuild-compare.out), copied to
# $C/bin-retained/cwal-<hooks|nohooks>-<Mode>.
# Campaign harness (fb2f072 + harness.patch), worktree $B/iprime-harness:
#   (cd $B/iprime-harness/prototypes/cwal && zig build -Dimpl=integrated -Dtest-hooks=false -Doptimize=ReleaseFast -p zig-out-integrated-nohooks-ReleaseFast)
#   cp .../zig-out-integrated-nohooks-ReleaseFast/bin/cwal $C/cwal-harness-nohooks-ReleaseFast
# R3 harness (fb2f072 + 2dd4a6c = 8addff7), worktree $B/iprime-r3:
#   git -C $B/iprime-ref worktree add -b work/cwal-campaign-iprime-r3 $B/iprime-r3 fb2f072 && git -C $B/iprime-r3 cherry-pick 2dd4a6c
#   (cd $B/iprime-r3/prototypes/cwal && for m in Debug ReleaseSafe ReleaseFast; do zig build -Dimpl=integrated -Dtest-hooks=true -Doptimize=$m -p zig-out-integrated-hooks-$m; done)

# --- E1 disk cost (btrfs, real fsync, synchronous=FULL, no eatmydata) ----
bash $RES/scripts/envsnap.sh E1 $C $C/cwal-harness-nohooks-ReleaseFast > $RES/env/E1-environment.txt
python3 -u $RES/scripts/e1_run.py --bin $C/cwal-harness-nohooks-ReleaseFast --sets $C/sets-e1 --out $RES/raw/E1 > $RES/raw/E1/driver.log
python3 $RES/scripts/summarize.py E1 $RES/raw/E1 $RES

# --- E2 sustained workload (btrfs) --------------------------------------
bash $RES/scripts/envsnap.sh E2 $C $C/cwal-harness-nohooks-ReleaseFast > $RES/env/E2-environment.txt
bash $RES/scripts/e2_run.sh $C/cwal-harness-nohooks-ReleaseFast $C/sets-e2 $RES > $RES/raw/E2/driver.log
python3 $RES/scripts/summarize.py E2 $RES/raw/E2 $RES
(cd $RES/raw/E2 && python3 $B/iprime-ref/prototypes/cwal/t8_summary.py E2-plain-{1,2,3}.out E2-cwal-{1,2,3}.out) > $RES/E2-t8_summary.txt

# --- E3 reader scaling (tmpfs, no eatmydata) ----------------------------
bash $RES/scripts/envsnap.sh E3 /tmp $C/bin-retained/cwal-nohooks-ReleaseFast $C/bin-retained/cwal-hooks-ReleaseSafe > $RES/env/E3-environment.txt
(cd $RES/scripts && python3 -u e3_scale.py --bin $C/bin-retained/cwal-nohooks-ReleaseFast --work /tmp/cwal-e3 --csv $RES/E3.csv > $RES/raw/E3/E3-nohooks-ReleaseFast.out)
(cd $RES/scripts && python3 -u e3_scale.py --bin $C/bin-retained/cwal-hooks-ReleaseSafe --variant hooks-ReleaseSafe --reps 1 --work /tmp/cwal-e3h --csv $RES/E3-crosscheck-hooks-ReleaseSafe.csv > $RES/raw/E3/E3-hooks-ReleaseSafe.out)

# --- R4 histograms (from the E1 and E2 logs) ----------------------------
python3 $RES/scripts/r4_hist.py $RES/R4-histograms.csv $RES/raw/E1 $RES/raw/E2

# --- N1 (code reading) --------------------------------------------------
# git merge-base --is-ancestor <2a70d8c|28afbcb> 8825083; git grep at fb2f072 -> logs/N1.out

# --- R1 atomicity at 16 and 32 (31) members; tmpfs, eatmydata; simulated power loss
E6=$RES/../2026-12-06-p1-requalification-iprime/e6_csv.py
bash $RES/scripts/envsnap.sh R1 /tmp $C/bin-retained/cwal-hooks-ReleaseSafe > $RES/env/R1-environment.txt
# run 1 (aborted at --files 32: I′ allows 2..31 members)
(cd $B/iprime-ref/prototypes/cwal && CWAL_BIN=$C/bin-retained/cwal-hooks-ReleaseSafe eatmydata python3 -u torture.py --work /tmp/cwal-r1 --only nfiles crash powerloss --files 16 32 --ncap 300 --powerloss-seeds 1 --jobs 8 > $RES/raw/R1/R1-hooks-ReleaseSafe-1.out 2>&1) || true
# run 2
(cd $B/iprime-ref/prototypes/cwal && CWAL_BIN=$C/bin-retained/cwal-hooks-ReleaseSafe eatmydata python3 -u torture.py --work /tmp/cwal-r1b --only nfiles --files 31 --ncap 300 --powerloss-seeds 1 --jobs 8 > $RES/raw/R1/R1-hooks-ReleaseSafe-files31-2.out 2>&1)
python3 $E6 Iprime $RES/raw/R1/R1-hooks-ReleaseSafe-1.out:ReleaseSafe $RES/raw/R1/R1-hooks-ReleaseSafe-files31-2.out:ReleaseSafe > $RES/R1.csv

# --- R3 marker-table enforcement (8addff7 hooks binaries, tmpfs) --------
R3=$B/iprime-r3/prototypes/cwal
bash $RES/scripts/envsnap.sh R3 /tmp $R3/zig-out-integrated-hooks-{Debug,ReleaseSafe,ReleaseFast}/bin/cwal > $RES/env/R3-environment.txt
for m in Debug ReleaseSafe ReleaseFast; do
  (cd $R3 && CWAL_BIN=$R3/zig-out-integrated-hooks-$m/bin/cwal python3 -u torture.py --work /tmp/cwal-r3-$m --only enforce > $RES/raw/R3/R3-enforce-$m-1.out 2>&1)
done
for m in Debug ReleaseSafe ReleaseFast; do   # negative control
  (cd $R3 && CWAL_MUTATE=no-authorizer CWAL_BIN=$R3/zig-out-integrated-hooks-$m/bin/cwal python3 -u torture.py --work /tmp/cwal-r3n-$m --only enforce > $RES/raw/R3/R3-enforce-$m-no-authorizer-1.out 2>&1) || true
done
(cd $RES && { python3 $E6 R3-8addff7 raw/R3/R3-enforce-Debug-1.out:Debug raw/R3/R3-enforce-ReleaseSafe-1.out:ReleaseSafe raw/R3/R3-enforce-ReleaseFast-1.out:ReleaseFast
  python3 $E6 R3-8addff7-no-authorizer raw/R3/R3-enforce-Debug-no-authorizer-1.out:Debug raw/R3/R3-enforce-ReleaseSafe-no-authorizer-1.out:ReleaseSafe raw/R3/R3-enforce-ReleaseFast-no-authorizer-1.out:ReleaseFast | tail -n +2; } > R3.csv)

# --- R1 run 3: power loss and recovery crash at 16 and 31 members (torture.py 2204a70)
(cd $B/iprime-torture/prototypes/cwal && CWAL_BIN=$C/bin-retained/cwal-hooks-ReleaseSafe eatmydata python3 -u torture.py --work /tmp/cwal-r1c --only nfiles --files 16 31 --ncap 300 --powerloss-seeds 1 --jobs 8 > $RES/raw/R1/R1-hooks-ReleaseSafe-pl16-31-3.out 2>&1)
python3 $E6 Iprime $RES/raw/R1/R1-hooks-ReleaseSafe-1.out:ReleaseSafe $RES/raw/R1/R1-hooks-ReleaseSafe-files31-2.out:ReleaseSafe $RES/raw/R1/R1-hooks-ReleaseSafe-pl16-31-3.out:ReleaseSafe > $RES/R1.csv

# --- R2 fault after the WAL sync, BUSY at commit (0a7ece4 hooks ReleaseSafe, tmpfs, eatmydata; ran while R1 run 3 ran)
R2=$B/iprime-r2/prototypes/cwal
bash $RES/scripts/envsnap.sh R2 /tmp $R2/zig-out-integrated-hooks-ReleaseSafe/bin/cwal > $RES/env/R2-environment.txt   # taken after the runs
for sec in r2script r2readdep r2crash; do
  (cd $R2 && CWAL_BIN=$R2/zig-out-integrated-hooks-ReleaseSafe/bin/cwal eatmydata python3 -u torture.py --work /tmp/cwal-r2-$sec --only $sec --jobs 4 > $RES/raw/R2/R2-$sec-hooks-ReleaseSafe-1.out 2>&1)
done
E0D=$RES/../2026-12-06-p1-requalification-iprime/e0d_compare.py
for m in ReleaseFast ReleaseSafe; do python3 $E0D $C/bin-retained/cwal-nohooks-$m $R2/zig-out-integrated-nohooks-$m/bin/cwal; done   # -> logs/R2-e0d-compare.out (at 0a7ece4 and at e7b378b)
(cd $RES && python3 scripts/kv_csv.py R2.csv "R2 hooks ReleaseSafe 0a7b37a6 (fb2f072 + 0a7ece4)" R2SCRIPT,R2READDEP,R2CRASH files,fault,order,end,seed,point,readers,recovery_crash,runs,injected,acked,failed_commits,failed_present_after_recovery,with_failed_txn,crashed_at_point,rec_crashed,broken,torn,observations,reader_errs,failures raw/R2/R2-r2script-hooks-ReleaseSafe-1.out raw/R2/R2-r2readdep-hooks-ReleaseSafe-1.out raw/R2/R2-r2crash-hooks-ReleaseSafe-1.out && sed -i '1s/,files,/,members,/' R2.csv)

# --- R6 unchanged-page rewrites (I′ hooks ReleaseSafe, torture.py 63d2f7f, tmpfs, eatmydata)
bash $RES/scripts/envsnap.sh R6 /tmp $C/bin-retained/cwal-hooks-ReleaseSafe > $RES/env/R6-environment.txt
for v in "" no-marker-rollback; do   # second pass = negative control
  (cd $B/iprime-torture/prototypes/cwal && CWAL_MUTATE=$v CWAL_BIN=$C/bin-retained/cwal-hooks-ReleaseSafe eatmydata python3 -u torture.py --work /tmp/cwal-r6${v:+-$v} --only samepage --files 2 3 --ncap 300 --powerloss-seeds 3 --jobs 4 > $RES/raw/R6/R6-hooks-ReleaseSafe${v:+-$v}-1.out 2>&1) || true
done
COLS=files,variant,fault,events,runs,crashed,refusals,refusals_torn_page,confirmed_valid,reader_torn,failures
(cd $RES && python3 scripts/kv_csv.py R6.csv "I′ hooks ReleaseSafe c4f2b96f" SAMEPAGE $COLS raw/R6/R6-hooks-ReleaseSafe-1.out \
  && python3 scripts/kv_csv.py R6-negative-control.csv "I′ hooks ReleaseSafe c4f2b96f, CWAL_MUTATE=no-marker-rollback" SAMEPAGE $COLS raw/R6/R6-hooks-ReleaseSafe-no-marker-rollback-1.out \
  && sed -i '1s/^build,log,section,files,/build,log,section,members,/' R6.csv R6-negative-control.csv)

# --- R5 #303 commit-cost matrix through zova.Database (091b9eb; btrfs and tmpfs; no eatmydata, no LD_PRELOAD)
R5=$B/iprime-r5; OUT=$C/r5-timed
bash $RES/scripts/envsnap.sh R5-btrfs $C/r5-work-btrfs > $RES/env/R5-btrfs-environment.txt
bash $RES/scripts/envsnap.sh R5-tmpfs /tmp/r5-work > $RES/env/R5-tmpfs-environment.txt
(cd $R5 && PRELOAD=0 REPS=5 SECONDS_PER_POINT=3 ZIG=/home/atawirtz/tools/zig-x86_64-linux-0.17.0/zig scripts/bench-commit-modes.sh $OUT btrfs=$C/r5-work-btrfs tmpfs=/tmp/r5-work > $OUT/run.log 2>&1)
# (load average sampled every 10 s into $OUT/load.log while it ran)
# separate traced runs for sync and open syscall counts (never the timed runs)
python3 -u $RES/scripts/r5_traced.py $OUT/build/bin/zova_commit_modes_benchmark btrfs=$C/r5t-btrfs tmpfs=/tmp/r5t-tmpfs > $OUT/R5-traced.csv 2> $OUT/R5-traced.log
cp $OUT/results.txt $OUT/recovery.txt $OUT/summary.md $OUT/run.log $OUT/load.log $OUT/R5-traced.log $RES/raw/R5/
(cd $RES && python3 scripts/r5_csv.py R5.csv "R5 091b9eb ReleaseFast (bench 76affa3e)" raw/R5/results.txt raw/R5/recovery.txt)
# R5-syncs.csv = $OUT/R5-traced.csv with a first column build="R5 091b9eb ReleaseFast (bench 76affa3e)"
