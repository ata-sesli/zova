#!/usr/bin/env bash
# Regenerate the counterexample traces in traces/: for each configuration
# the model expects to fail, the shortest violating path (breadth-first) in
# the first scenario that catches it (results.txt). About 6 minutes on one
# core per run, 3 runs at a time; peak memory about 2 GB per run.
#   ./traces.sh            # all
#   ./traces.sh si-iso     # one, by output name
set -u
cd "$(dirname "$0")"
mkdir -p traces
# name | mode | mutation | scenario
RUNS="
si-iso|si||iso
occ-nolock-iso|occ-nolock||iso
occ-early-release-torn4|occ|early-release|torn4
occ-no-solo-window-solo|occ|no-solo-window|solo
occ-single-newest-recovery-torn4|occ|single-newest-recovery|torn4
occ-ne-rule-torn4|occ|ne-rule|torn4
occ-no-death-check-torn4|occ|no-death-check|torn4
occ-no-death-fence-iso|occ|no-death-fence|iso
occ-no-fence-on-rollback-torn4|occ|no-fence-on-rollback|torn4
occ-no-truncate-on-failure-iso|occ|no-truncate-on-failure|iso
occ-ckpt-ignores-fence-torn4|occ|ckpt-ignores-fence|torn4
occ-no-read-intent-iso|occ|no-read-intent|iso
occ-fence-wset-only-iso|occ|fence-wset-only|iso
declared-no-read-intent-iso|declared|no-read-intent|iso
declared-fence-wset-only-iso|declared|fence-wset-only|iso
"
one() {
    IFS='|' read -r name mode mut sc <<<"$1"
    [ -n "$name" ] || return 0
    python3 -I model.py --mode "$mode" ${mut:+--mutation "$mut"} --scenario "$sc" --trace > "traces/$name.txt" 2>&1
    echo "$name: $(grep -m1 -o 'VIOLATION.*\|ok$' "traces/$name.txt")"
}
export -f one
if [ $# -gt 0 ]; then
    for n in "$@"; do one "$(grep "^$n|" <<<"$RUNS")"; done
else
    grep '|' <<<"$RUNS" | xargs -P 3 -I{} bash -c 'one "$@"' _ {}
fi
# The directed replay that shows no-solo-discard (solo3 is too large to search).
out=traces/occ-no-solo-discard-solo3-replay.txt
python3 -I model.py --mode occ --scenario solo3 --mutation no-solo-discard --replay solo-discard.trace > "$out" 2>&1
nl -w7 solo-discard.trace >> "$out"
echo "occ-no-solo-discard-solo3-replay: $(head -1 "$out")"
