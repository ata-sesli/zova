#!/usr/bin/env bash
# Command lines of the 2026-12-17 I′ campaign, in the order they ran.
# Paths are those of the campaign host; adjust B, C and RES to rerun.
set -euo pipefail
B=/home/atawirtz/workspace/zova-17d60d492ccfd32a
C=~/.cache/zova-campaign-iprime          # binaries, seed sets
RES=$B/iprime-results/prototypes/cwal/results/2026-12-17-campaign-iprime
export PATH=/home/atawirtz/tools/zig-x86_64-linux-0.17.0:$PATH

# --- builds -------------------------------------------------------------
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
