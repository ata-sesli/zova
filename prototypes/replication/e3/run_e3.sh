#!/bin/sh
# E3: source history under a concurrent workload (design note 7, E3).
# Per config (initial stores 0, 1, 3 -> 1, 2, 4 members): a producer runs
# with page hashes while the workload commits; the producer is killed (-9)
# and restarted; one phase runs with no producer (the last close must keep
# uncopied WALs); then a final cut and the offline replay (verify_e3.py).
set -u
OUT=${OUT:-$HOME/.cache/zova-repl-proto-out}
R=$OUT/bproto/bin/zova-repl
HERE=$(cd "$(dirname "$0")" && pwd)
OPS=${OPS:-1200}
rc=0
for stores in 0 1 3; do
  T=$OUT/e3/m$stores
  rm -rf "${T:?}"; mkdir -p "$T"; cd "$T" || exit 1
  echo "== E3 config: $stores initial stores, $OPS ops per phase"
  $R create "$T/m.zova" $stores && $R enable "$T/m.zova" || { echo setup failed; rc=1; continue; }
  $R produce "$T/m.zova" 300 0 hash > "$T/producer1.log" 2>&1 & P=$!
  $R workload "$T/m.zova" $((stores + 10)) $OPS > "$T/wA.log" 2>&1; tail -1 "$T/wA.log"; grep -c "error" "$T/wA.log"
  kill -9 $P; wait $P 2>/dev/null
  echo "phase B: no producer"
  $R workload "$T/m.zova" $((stores + 20)) $((OPS / 2)) > "$T/wB.log" 2>&1; tail -1 "$T/wB.log"; grep -c "error" "$T/wB.log"
  $R status "$T/m.zova" 2>&1 | head -1
  $R produce "$T/m.zova" 300 0 hash > "$T/producer2.log" 2>&1 & P=$!
  $R workload "$T/m.zova" $((stores + 30)) $OPS > "$T/wC.log" 2>&1; tail -1 "$T/wC.log"; grep -c "error" "$T/wC.log"
  kill -9 $P; wait $P 2>/dev/null
  $R produce "$T/m.zova" 0 1 hash 2>&1 | tail -1
  $R status "$T/m.zova" 2>&1
  python3 "$HERE/verify_e3.py" "$T/m.zova-repl" || rc=1
done
exit $rc
