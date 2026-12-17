#!/usr/bin/env bash
# Issue #303: CWAL against plain WAL through zova.Database, on one or more
# filesystems. Builds bench/commit_modes.zig (ReleaseFast), runs every point
# of the matrix in its own process, then prints the D3 gate summary.
#
#   scripts/bench-commit-modes.sh OUT_DIR LABEL=WORK_DIR [LABEL=WORK_DIR ...]
#
# Each WORK_DIR is an existing directory on the filesystem LABEL names
# (for example btrfs=/home/me/bench tmpfs=/tmp/bench); points create and
# delete their sets under it. Each set is prepared once per protocol and store
# count (template-<protocol>-<stores>), and each point runs on a copy. Results go to OUT_DIR/results.txt (one line per
# point, prefixed with fs= and rep=) and OUT_DIR/summary.md.
#
# Environment: REPS (default 5), SECONDS_PER_POINT (default 3), ONLY
# (commit|readers|recovery, default all three), ZIG (default zig).
# On Linux the fsync counter bench/commit_modes_syncs.c is preloaded unless
# PRELOAD=0.
#
# I' port (2026-12-17 campaign, R5): I' binds at most one store per kind, so
# the store counts are 0, 1 and 3 (the #303 matrix also ran 8 and 30), and
# recovery runs for 0 and 3 stores. The build needs -Dexperimental-cwal. The
# reader points add a long reader that reads only main (long_reader=main,
# the #303 baseline's reader) beside the one that reads every member.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:?usage: bench-commit-modes.sh OUT_DIR LABEL=WORK_DIR ...}"
shift
[ "$#" -ge 1 ] || { echo "at least one LABEL=WORK_DIR is required" >&2; exit 2; }
reps="${REPS:-5}"
seconds="${SECONDS_PER_POINT:-3}"
only="${ONLY:-commit readers recovery}"
zig="${ZIG:-zig}"
mkdir -p "$out"
results="$out/results.txt"
recovery="$out/recovery.txt"
: > "$results"
: > "$recovery"

echo "building zova_commit_modes_benchmark (ReleaseFast)..."
(cd "$root" && "$zig" build build-commit-modes -Dexperimental-cwal=true -Doptimize=ReleaseFast -p "$out/build")
bin="$out/build/bin/zova_commit_modes_benchmark"
preload=""
if [ "$(uname -s)" = Linux ] && [ "${PRELOAD:-1}" != 0 ]; then
    cc -shared -fPIC -O2 -o "$out/commit_modes_syncs.so" "$root/bench/commit_modes_syncs.c" -ldl
    preload="$out/commit_modes_syncs.so"
fi

shapes_for() {
    case "$1" in
        0) echo "single-main batch-1" ;;
        1) echo "single-main single-store cross-2 batch-2" ;;
        3) echo "single-main single-store cross-2 cross-4 batch-4" ;;
        *) echo "single-main single-store cross-2 cross-4 cross-all batch-all" ;;
    esac
}

points=()
case " $only " in *" commit "*)
    for stores in 0 1 3; do
        for shape in $(shapes_for "$stores"); do points+=("stores=$stores shape=$shape"); done
    done ;;
esac
case " $only " in *" readers "*)
    for readers in 2 8 16; do points+=("stores=3 shape=cross-all readers=$readers read_rate=200"); done
    points+=("stores=3 shape=cross-all readers=2 read_rate=200 long_reader=1")
    points+=("stores=3 shape=cross-all readers=2 read_rate=200 long_reader=main") ;;
esac
recovery_sets=()
case " $only " in *" recovery "*) recovery_sets=(0 3) ;; esac

fs_count=$#
total=$(( (${#points[@]} * 2 * reps + ${#recovery_sets[@]} * 2 * 3) * fs_count ))
estimate=$(( (${#points[@]} * 2 * reps * (seconds + 4) + ${#recovery_sets[@]} * 2 * 3 * 5) * fs_count / 60 ))
echo "matrix: ${#points[@]} points x 2 protocols x $reps reps, ${#recovery_sets[@]} recovery sets x 2 x 3, on $fs_count filesystem(s)"
echo "runs: $total, estimated ${estimate} min; each run uses under 200 MB of its WORK_DIR and deletes it"

done_runs=0
started=$(date +%s)
progress() {
    done_runs=$((done_runs + 1))
    local elapsed=$(( $(date +%s) - started ))
    printf '[%d/%d %dm%02ds] %s\n' "$done_runs" "$total" $((elapsed / 60)) $((elapsed % 60)) "$1"
}

# One prepared (created and seeded) set per filesystem, protocol and store
# count; every point and crash run works on a fresh copy of it.
copy_cmd=(cp -R)
[ "$(uname -s)" = Linux ] && copy_cmd=(cp -R --reflink=auto)
template() {
    local work="$1" protocol="$2" stores="$3" dir="$1/template-$2-$3"
    if [ ! -e "$dir/main.zova" ]; then
        rm -rf "${dir:?}"
        mkdir -p "$dir"
        "$bin" prepare "$dir" protocol="$protocol" stores="$stores" >&2
    fi
    echo "$dir"
}

fresh_copy() {
    local work="$1" protocol="$2" stores="$3" kind="$4" tpl dir
    tpl="$(template "$work" "$protocol" "$stores")"
    dir="$(mktemp -d "$work/$kind.XXXXXX")"
    "${copy_cmd[@]}" "$tpl/." "$dir/"
    echo "$dir"
}

run_point() {
    local fs="$1" work="$2" rep="$3" protocol="$4" point="$5" dir line stores
    stores="$(sed -n 's/.*stores=\([0-9]*\).*/\1/p' <<<"$point")"
    dir="$(fresh_copy "$work" "$protocol" "$stores" point)"
    # shellcheck disable=SC2086
    if line="$(env ${preload:+LD_PRELOAD="$preload"} "$bin" point "$dir" protocol="$protocol" $point seconds="$seconds" 2>"$dir.err")"; then
        echo "fs=$fs rep=$rep $line" >> "$results"
    else
        echo "fs=$fs rep=$rep protocol=$protocol $point FAILED: $(tail -1 "$dir.err")" | tee -a "$results" >&2
    fi
    rm -rf "$dir" "$dir.err"
    progress "$fs rep $rep $protocol $point"
}

run_recovery() {
    local fs="$1" work="$2" rep="$3" protocol="$4" stores="$5" dir pid line
    dir="$(fresh_copy "$work" "$protocol" "$stores" crash)"
    "$bin" crash "$dir" protocol="$protocol" stores="$stores" > "$dir.out" 2>&1 &
    pid=$!
    for _ in $(seq 1 600); do grep -q ready "$dir.out" 2>/dev/null && break; sleep 0.1; done
    sleep 1
    kill -9 "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    if line="$("$bin" recover "$dir" 2>&1)"; then
        echo "fs=$fs rep=$rep protocol=$protocol stores=$stores $line" >> "$recovery"
    else
        echo "fs=$fs rep=$rep protocol=$protocol stores=$stores FAILED: $line" | tee -a "$recovery" >&2
    fi
    rm -rf "$dir" "$dir.out"
    progress "$fs rep $rep $protocol recovery stores=$stores"
}

for spec in "$@"; do
    fs="${spec%%=*}"
    work="${spec#*=}"
    [ -d "$work" ] || { echo "not a directory: $work" >&2; exit 2; }
    for rep in $(seq 1 "$reps"); do
        # Alternate which protocol runs first, so drift does not favour one.
        if [ $((rep % 2)) -eq 1 ]; then order="cwal plain"; else order="plain cwal"; fi
        for point in "${points[@]}"; do
            for protocol in $order; do run_point "$fs" "$work" "$rep" "$protocol" "$point"; done
        done
    done
    for rep in 1 2 3; do
        for stores in "${recovery_sets[@]}"; do
            for protocol in cwal plain; do run_recovery "$fs" "$work" "$rep" "$protocol" "$stores"; done
        done
    done
    rm -rf "${work:?}"/template-*
done

python3 "$root/scripts/analyze-commit-modes-303.py" "$results" "$recovery" | tee "$out/summary.md"
