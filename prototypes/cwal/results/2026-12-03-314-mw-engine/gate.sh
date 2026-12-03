#!/usr/bin/env bash
# #314 single-writer gate: the engine before #314 (origin/main 87dcbaf,
# BASE_BIN) against the multi-writer engine (MW_BIN), the same harness
# (`gbench`, prototypes/cwal/src/main.zig at this commit) built against
# each with `zig build -Dimpl=integrated -Doptimize=ReleaseFast`.
# usage: gate.sh BASE_BIN MW_BIN TMPFS_DIR DISK_DIR [REPS]
# Writes gate-<fs>.log here: one gbench line per run, engines alternating.
set -u
D=$(cd "$(dirname "$0")" && pwd)
BASE=$1; MW=$2; TMPFS=$3; DISK=$4; REPS=${5:-5}
run() { # fs dir commits
    local fs=$1 dir=$2 commits=$3 log="$D/gate-$1.log"
    : > "$log"
    for rep in $(seq "$REPS"); do
        for n in 1 2 8 31; do
            for kind in all main; do
                # Alternate which engine runs first.
                if [ $(( (rep + n) % 2 )) -eq 0 ]; then order="base mw"; else order="mw base"; fi
                for eng in $order; do
                    bin=$BASE; [ "$eng" = mw ] && bin=$MW
                    rm -rf "$dir/g"; mkdir -p "$dir/g"
                    c=$commits; [ "$n" -eq 31 ] && [ "$kind" = all ] && c=$((commits / 4))
                    line=$("$bin" gbench "$dir/g" --files "$n" --kind "$kind" --commits "$c" --opens 50)
                    echo "engine=$eng rep=$rep $line" >> "$log"
                    echo "[$fs] rep $rep/$REPS n=$n $kind $eng: ${line#gbench }" >&2
                done
            done
        done
    done
    rm -rf "$dir/g"
}
run tmpfs "$TMPFS" 3000
run disk "$DISK" 300
