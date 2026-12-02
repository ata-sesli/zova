#!/usr/bin/env bash
# P1 requalification: the torture sections that exercise failed commits,
# the writer-open discard and crash recovery, against the integrated hooks
# build, plus the mutation checks. Run from prototypes/cwal after
#   zig build -Dimpl=integrated -Dtest-hooks=true -p zig-out-int-hooks
# (Zig 0.17). Writes *.out here.
set -u
D=$(cd "$(dirname "$0")" && pwd)
W=${CWAL_WORK:-/tmp/cwal-p1}
export CWAL_BIN=zig-out-int-hooks/bin/cwal
unset CWAL_MUTATE
step() { # name timeout args...
    local name=$1 t=$2; shift 2
    echo "== $name: $*" >&2
    SECONDS=0
    timeout "$t" python3 torture.py --jobs 8 --work "$W/$name" "$@" > "$D/$name.out" 2>&1
    echo "$name exit=$? ${SECONDS}s" | tee -a "$D/$name.out" >&2
}
step solosync 900 --only solosync
CWAL_MUTATE=no-rollback-discard step mut-no-rollback-discard 900 --only solosync
CWAL_MUTATE=no-rollback-broken step mut-no-rollback-broken 900 --only solosync
step ioerr 1200 --files 2 3 8 --only ioerr
step ioerrreaders 900 --files 3 8 --only ioerrreaders
step ndangle 900 --files 3 8 --only ndangle
CWAL_MUTATE=no-discard-unpublished step mut-no-discard-unpublished 900 --files 3 8 --only ndangle
step crash 1200 --only crash recovery
step delaypoints-enforce 900 --only delaypoints enforce
