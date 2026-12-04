#!/usr/bin/env bash
# The torture steps that failed on the multi-writer engine, run against the
# engine before #314 (origin/main 87dcbaf, integrated hooks build, with this
# commit's harness main.zig/workload.zig), to tell new regressions from
# harness expectations the integrated build never met. Run from
# prototypes/cwal with BASE_HOOKS_BIN set. Writes baseline-*.out here.
set -u
D=$(cd "$(dirname "$0")" && pwd)
W=${CWAL_WORK:-/tmp/cwal-314-base}
export CWAL_BIN=${BASE_HOOKS_BIN:?}
unset CWAL_MUTATE
F="--files 2 3 4 8 16 31"
step() { # name timeout args...
    local name=baseline-$1 t=$2; shift 2
    echo "== $name: $*" >&2
    SECONDS=0
    timeout "$t" python3 torture.py --jobs "${JOBS:-8}" --work "$W/$name" "$@" > "$D/$name.out" 2>&1
    echo "$name exit=$? ${SECONDS}s" | tee -a "$D/$name.out" >&2
    rm -rf "${W:?}/$name"
}
step core 3600 $F --only readers survivors ckptrace ckptreset closeckpt
step nsections 7200 $F --only nrestart ndangle nreaders nsem nsemcrash
step concurrency 3600 $F --only scale writers longsnap
step checkpoints 3600 $F --only ckptpoints ckptkill
step failures 3600 $F --only ioerr solosync ioerrreaders
step guards 3600 $F --only permissions guardcrash allevents recchain readerkill
step enforcement 3600 $F --only delaypoints ownership enforce
