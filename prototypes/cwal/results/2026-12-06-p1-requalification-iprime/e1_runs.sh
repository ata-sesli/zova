#!/usr/bin/env bash
# E1: the deterministic reproducer, 10 runs per variant, on I+h and I'.
# Writes logs/E1-<build>-<variant>.out and E1.csv
# (build,variant,run,exit,result). Run from prototypes/cwal of the I' tree.
# usage: e1_runs.sh IH_BIN IPRIME_BIN
set -u
R=results/2026-12-06-p1-requalification-iprime
IH=$1 IP=$2
CSV=$R/E1.csv
echo "build,variant,run,exit,result" > "$CSV"
run_variant() { # build bin variant args...
  local build=$1 bin=$2 variant=$3; shift 3
  local log=$R/logs/E1-$build-$variant.out
  : > "$log"
  for i in $(seq 1 10); do
    local extra=()
    [ "$variant" = powerloss ] && extra=(--seed "$i")
    echo "== run $i: repro_solo_sync_failure.py --bin $bin $* ${extra[*]}" >> "$log"
    eatmydata python3 repro_solo_sync_failure.py --bin "$bin" --work "${CWAL_WORK:-/tmp}" "$@" "${extra[@]}" >> "$log" 2>&1
    local rc=$?
    local res
    case $rc in 0) res=consistent;; 1) res=REPRODUCED;; *) res=unexpected;; esac
    echo "exit=$rc" >> "$log"
    echo "$build,$variant,$i,$rc,$res" >> "$CSV"
    echo "  $build $variant run $i: $res"
  done
}
for b in Ih Iprime; do
  bin=$IH; [ $b = Iprime ] && bin=$IP
  run_variant $b "$bin" default
  run_variant $b "$bin" powerloss --end powerloss
  run_variant $b "$bin" sticky --sticky
  run_variant $b "$bin" control-fail-at-3 --fail-at 3
done
run_variant Iprime "$IP" mutate-no-rollback-discard --mutate no-rollback-discard
