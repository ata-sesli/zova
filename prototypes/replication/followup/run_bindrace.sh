#!/usr/bin/env bash
# Follow-up B: the E3 bind `Corrupt` (REPORT 3.10) without replication.
# Each trial: a fresh CWAL set with no stores, then the E3 workload (seed 10,
# 1200 ops, as in the original reproduction) while an optional second process
# reads. Variants (name = build-reader):
#   <build>-scan   read-only handle reading every page (quick_check) every 300 us
#   <build>-light  read-only handle reading sqlite_schema only, every 300 us
#   <build>-none   no second process
# build: base (89b6aa9) or proto (prototype tree, replication disabled: cwal-2)
# Local tests run under eatmydata (project rule).
#
# usage: run_bindrace.sh <trials> <variant>...
# Needs $OUT/fb/{base,proto}/bin/zova-bindrace: `zig build bindrace -p $OUT/fb/<build>`
# in ~/.cache/zova-repl-base (after followup/add_steps.py) and in the prototype tree.
set -uo pipefail
trials=$1; shift
O=${OUT:-$HOME/.cache/zova-repl-proto-out}/fb
for v in "$@"; do
    build=${v%%-*}; mode=${v#*-}
    bin=$O/$build/bin/zova-bindrace
    fails=0
    for t in $(seq 1 "$trials"); do
        T=$O/runs/$v/t$t
        rm -rf "${T:?}"; mkdir -p "$T"
        "$bin" create "$T/m.zova" 0 >/dev/null 2>&1 || { echo "$v t$t: create failed"; continue; }
        P=""
        if [ "$mode" != none ]; then
            arg=""; [ "$mode" = scan ] && arg=scan
            "$bin" reader "$T/m.zova" 300 100000 $arg > "$T/r.log" 2>&1 & P=$!
        fi
        start=$(date +%s)
        eatmydata "$bin" workload "$T/m.zova" 10 1200 > "$T/w.log" 2>&1
        if [ -n "$P" ]; then kill "$P" 2>/dev/null; wait "$P" 2>/dev/null; fi
        b=$(grep -c "^bind s" "$T/w.log")
        [ "$b" -gt 0 ] && fails=$((fails + 1))
        echo "$v t$t: $(($(date +%s) - start)) s, bind failures=$b $(grep '^bind s' "$T/w.log" | tr '\n' ' ')$(tail -1 "$T/w.log" | grep -o 'errors=[0-9]*')"
    done
    echo "== $v: $fails of $trials trials with a failed bind"
done
