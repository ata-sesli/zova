#!/usr/bin/env bash
# Gate S (#370): the last step of every job, run also when the job failed.
# It checks the job's logs for #517, the forgetPrepared Busy stall report that
# a stalled prepare test prints at 20 s and 60 s (src/replicated_prepare_stall.zig:
# from "stall: process N" or "stall: set" to "stall: end of report"). It copies
# every report into 517-stall-lines.txt, adds the result to the job summary,
# and writes MANIFEST.md beside the logs.
#
#   scripts/gate-s-finish.sh LOG_DIR ROW
#
# Environment: JOB_STATUS (the job's status so far), GATE_S_GROUP, and the
# GITHUB_* and RUNNER_* variables. A stall report never fails the job: it is
# surfaced, with the lines that show it, and reported with the job's logs.
set -uo pipefail
logs="${1:?usage: gate-s-finish.sh LOG_DIR ROW}"
row="${2:?usage: gate-s-finish.sh LOG_DIR ROW}"
mkdir -p "$logs"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"

stall_lines="$logs/517-stall-lines.txt"
(
    cd "$logs" || exit 0
    # Each report, with its file and line numbers.
    awk 'FNR == 1 { inside = 0 }
         /stall: (process [0-9]+|set )/ { inside = 1 }
         inside { print FILENAME ":" FNR ": " $0 }
         /stall: end of report/ { inside = 0 }' ./*.log 2>/dev/null
) > "$stall_lines"
reports="$(grep -c -E 'stall: process [0-9]+' "$stall_lines")"
{
    echo "### #517 check: $row"
    if [ "$reports" -gt 0 ]; then
        echo "**#517 recurrence: $reports forgetPrepared Busy stall report(s).** The lines are in \`517-stall-lines.txt\` in this job's artifact:"
        echo '```'
        head -n 200 "$stall_lines"
        echo '```'
    else
        echo "No forgetPrepared Busy stall report in this job's logs."
    fi
} >> "$summary"
if [ "$reports" -gt 0 ]; then
    echo "::warning title=#517 recurrence::$reports forgetPrepared Busy stall report(s) in $row"
else
    rm -f "$stall_lines"
fi

sha256() {
    if command -v sha256sum > /dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1
}
manifest="$logs/MANIFEST.md"
{
    echo "# $row"
    echo
    echo "- Gate S group: ${GATE_S_GROUP:-unknown} (#370)"
    echo "- Commit: $(git rev-parse HEAD 2>/dev/null || echo unknown)"
    echo "- Run: ${GITHUB_SERVER_URL:-}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-} (attempt ${GITHUB_RUN_ATTEMPT:-1})"
    echo "- Runner: ${RUNNER_OS:-$(uname -s)} ${RUNNER_ARCH:-$(uname -m)}, image ${ImageOS:-unknown} ${ImageVersion:-}"
    echo "- Job status before this step: ${JOB_STATUS:-unknown}"
    echo "- #517 stall reports: $reports"
    echo
    echo "| File | Bytes | SHA-256 |"
    echo "|---|---|---|"
    for file in "$logs"/*; do
        [ -f "$file" ] && [ "$file" != "$manifest" ] || continue
        echo "| $(basename "$file") | $(wc -c < "$file" | tr -d ' ') | $(sha256 "$file") |"
    done
} > "$manifest"
cat "$manifest"
