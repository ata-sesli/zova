#!/usr/bin/env bash
# #314 qualification: every torture.py section against the multi-writer
# engine, integrated hooks build. Run from prototypes/cwal after
#   zig build -Dimpl=integrated -Dtest-hooks=true -p zig-out-int-hooks
# (Zig 0.17). Writes *.out here; work files under $CWAL_WORK. This run put
# them on disk (btrfs): the session tmpfs has a 4.7 GB user quota.
set -u
D=$(cd "$(dirname "$0")" && pwd)
W=${CWAL_WORK:-/tmp/cwal-314}
export CWAL_BIN=zig-out-int-hooks/bin/cwal
unset CWAL_MUTATE
# torture.py defaults to 2 3 4 8 16 32 files; a set has at most 31 members
# (#291), so 31 replaces 32 (sections that pick 32 from the list then skip it).
F="--files 2 3 4 8 16 31"
step() { # name timeout args...
    local name=$1 t=$2; shift 2
    echo "== $name: $*" >&2
    SECONDS=0
    timeout "$t" python3 torture.py --jobs "${JOBS:-8}" --work "$W/$name" "$@" > "$D/$name.out" 2>&1
    echo "$name exit=$? ${SECONDS}s" | tee -a "$D/$name.out" >&2
    rm -rf "${W:?}/$name"
}
step crash 1800 $F --only crash recovery
step powerloss 1800 $F --only powerloss
step core 3600 $F --only readers survivors ckptrace ckptreset closeckpt
step nfiles 7200 --files 2 4 8 31 --only nfiles
step nsections 7200 $F --only nrestart ndangle nreaders nsem nsemcrash
step concurrency 3600 $F --only scale writers longsnap
step checkpoints 3600 $F --only ckptpoints ckptkill
step failures 3600 $F --only ioerr solosync ioerrreaders
step guards 3600 $F --only permissions guardcrash allevents recchain readerkill
step enforcement 3600 $F --only delaypoints ownership enforce
