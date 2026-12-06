#!/usr/bin/env bash
# Follow-up D, second step: do the slow commits line up with slow fsyncs, in
# both variants? Runs E6 variant 2 (disabled) and 3 (enabled, no producer)
# under `strace -f --seccomp-bpf -T -e trace=fsync,fdatasync` (only those
# syscalls stop the process) with the bench's SPIKE_US lines, then
# fsync_match.py pairs each slow commit with the fsyncs that ended inside it.
# Uses the ReleaseFast build from run_spikes.sh.
#
# usage: run_fsync_check.sh [reps] [seconds]
set -euo pipefail
reps=${1:-4}; seconds=${2:-3}
HERE=$(cd "$(dirname "$0")" && pwd)
O=${OUT:-$HOME/.cache/zova-repl-proto-out}/fd
bench=$(ls "$O"/bproto/bin/*commit_modes*); repl="$O/bproto/bin/zova-repl"
work="$O/fsync"; rm -rf "${work:?}"; mkdir -p "$work/tpl"
"$bench" prepare "$work/tpl" protocol=cwal stores=2 >/dev/null
for rep in $(seq 1 "$reps"); do
    for v in disabled enabled; do
        dir="$work/run-$rep-$v"; cp -a "$work/tpl" "$dir"
        [ "$v" = enabled ] && (cd "$dir" && "$repl" enable main.zova retain 0 >/dev/null)
        SPIKE_US=${SPIKE_US:-20000} strace -f --seccomp-bpf -T -ttt -e trace=fsync,fdatasync -o "$dir.strace" \
            "$bench" point "$dir" protocol=cwal stores=2 shape=single-main seconds="$seconds" 2>"$dir.spikes" | grep -o 'commits_per_s=[0-9.]* commit_p50_us=[0-9.]* commit_p99_us=[0-9.]*' | sed "s/^/rep=$rep variant=$v /"
        rm -rf "${dir:?}"
    done
done
python3 "$HERE/fsync_match.py" "$work"
