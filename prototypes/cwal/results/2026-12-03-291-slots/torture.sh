#!/usr/bin/env bash
# #291 qualification: persistent slots, main-based identity and cwal-2,
# against the integrated hooks build. Run from prototypes/cwal after
#   zig build -Dimpl=integrated -Dtest-hooks=true -p zig-out-int-hooks
# (Zig 0.17). Writes *.out here.
set -u
D=$(cd "$(dirname "$0")" && pwd)
W=${CWAL_WORK:-/tmp/cwal-291}
export CWAL_BIN=zig-out-int-hooks/bin/cwal
unset CWAL_MUTATE
step() { # name timeout args...
    local name=$1 t=$2; shift 2
    echo "== $name: $*" >&2
    SECONDS=0
    timeout "$t" python3 torture.py --jobs 8 --work "$W/$name" "$@" > "$D/$name.out" 2>&1
    echo "$name exit=$? ${SECONDS}s" | tee -a "$D/$name.out" >&2
    rm -rf "${W:?}/$name"
}
step crash 1800 --only crash recovery
step powerloss 1800 --only powerloss
# ownership ran separately after torture.py was updated to the cwal-2 identity rule:
#   python3 torture.py --jobs 8 --work $W/ownership2 --only ownership
# ownership-old-rule.out is this script's run with the old expectations.
step nfiles 7200 --files 2 4 8 31 --only nfiles
