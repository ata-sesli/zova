#!/bin/bash
# Each guard mutation (mutate.py) must make the CWAL tests fail. Run from the
# repository root on a clean src/cwal/cwal.zig; restores it after each.
# Writes mutate.out here.
set -u
D=$(cd "$(dirname "$0")" && pwd)
. ~/tools/zova-wasm-env.sh >/dev/null 2>&1
orig=$(mktemp)
cp src/cwal/cwal.zig "$orig"
for m in no-unlock-release no-restart-filter no-ckpt-release no-temp-release no-phase-two-release no-rollback-release no-snapshot no-guard-skip no-statement-release guard-without-reset cap-by-default refuse-ignored no-hold-close guard-hooks-only reset-hooks-only; do
    python3 "$D/mutate.py" "$m" || { echo "$m: did not apply"; continue; }
    timeout 600 zig build test-cwal -Dexperimental-cwal --summary none >"$D/mutate-$m.log" 2>&1
    rc=$?
    cp "$orig" src/cwal/cwal.zig
    echo "$m: rc=$rc $([ $rc != 0 ] && echo 'tests fail (killed)' || echo 'SURVIVED') $(grep -o 'expected [^,]*, found [^ ]*\|panic: [^/]*' "$D/mutate-$m.log" | head -1)"
done
cmp "$orig" src/cwal/cwal.zig && echo "restored"
rm -f "$orig"
