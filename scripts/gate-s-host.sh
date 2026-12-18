#!/usr/bin/env bash
# Gate S (#370): print what a job's host.txt records: the commit, the runner,
# the tools, and the filesystem of every directory the job writes to.
#
#   scripts/gate-s-host.sh [DIR...]
#
# Each DIR (default: the current directory) gets its filesystem type and
# mount: `df -T` and `findmnt` on Linux, `df`, `mount` and `diskutil info` on
# macOS. A missing tool prints "missing" rather than failing the job.
set -uo pipefail
echo "commit: $(git rev-parse HEAD)"
uname -a
echo "cpus: $(getconf _NPROCESSORS_ONLN)"
[ "$(uname -s)" = Darwin ] && sw_vers
echo "zig: $(zig version 2>/dev/null || echo missing)"
echo "sqlite3: $(sqlite3 -version 2>/dev/null || echo missing)"
echo "python sqlite3: $(python3 -c 'import sqlite3; print(sqlite3.sqlite_version)' 2>/dev/null || echo missing)"
[ $# -gt 0 ] || set -- .
for dir in "$@"; do
    echo "filesystem of $dir ($(cd "$dir" && pwd -P)):"
    if [ "$(uname -s)" = Darwin ]; then
        df -h "$dir"
        device="$(df "$dir" | awk 'NR == 2 { print $1 }')"
        mount | grep -F "$device on " || true
        diskutil info "$device" | grep -E 'Device Node|Volume Name|Mount Point|File System Personality|Type \(Bundle\)|Protocol|Solid State' || true
    else
        df -T "$dir"
        findmnt -T "$dir" || true
    fi
done
