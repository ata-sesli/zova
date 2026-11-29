#!/bin/bash
# T7 mutation: member ownership falls back to path keys (members compared by
# resolved path, hard links accepted). Run from the repository root on a
# clean tree.
#  1. Source mutation: `zig build test-cwal -Dexperimental-cwal` (with and
#     without test hooks) must fail; src/cwal/cwal.zig is restored after.
#  2. CWAL_MUTATE=path-keyed-ownership: torture section `ownership` on the
#     integrated hooks build must fail.
set -u
D=$(cd "$(dirname "$0")" && pwd)
export PATH=$HOME/tools/zig-x86_64-linux-0.17.0:$PATH
orig=$(mktemp)
cp src/cwal/cwal.zig "$orig"
python3 - <<'PY' || { echo "did not apply"; exit 1; }
p = 'src/cwal/cwal.zig'; s = open(p).read()
a = 'const path_keyed = fault.mutated("path-keyed-ownership");'
assert s.count(a) == 1
open(p, 'w').write(s.replace(a, 'const path_keyed = true;'))
PY
timeout 600 zig build test-cwal -Dexperimental-cwal --summary all >"$D/mutate-source.log" 2>&1
rc=$?
cp "$orig" src/cwal/cwal.zig
cmp -s "$orig" src/cwal/cwal.zig && echo "restored"
rm -f "$orig"
echo "source path-keyed-ownership: rc=$rc $([ $rc != 0 ] && echo 'tests fail (killed)' || echo SURVIVED)"
grep -E "^error: '.*' failed|run test test-cwal" "$D/mutate-source.log" | sed 's/^/    /'
cd prototypes/cwal
CWAL_MUTATE=path-keyed-ownership CWAL_BIN=zig-out-int-dbg/bin/cwal python3 -u torture.py --work "$HOME/cwal-t8/t7-mut" --jobs 4 --only ownership >"$D/mutate-torture.log" 2>&1
rc=$?
echo "CWAL_MUTATE=path-keyed-ownership torture ownership: rc=$rc $([ $rc != 0 ] && grep -q 'RESULT FAIL' "$D/mutate-torture.log" && echo 'detected' || echo SURVIVED)"
grep '^FAIL' "$D/mutate-torture.log" | sed 's/^/    /'
