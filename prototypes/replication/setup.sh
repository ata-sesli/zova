#!/bin/sh
# Recreate the replication prototype tree: a detached worktree of 89b6aa9
# with engine/engine.patch applied, then copy the prototype sources and build
# (sync.sh). Production src/ in this checkout and vendored SQLite are not
# touched; the patch replaces the build's SQLite translation unit with
# c/zova_apply.c, which #includes the unmodified amalgamation.
#
#   TREE=~/.cache/zova-repl-proto ./setup.sh
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
TREE=${TREE:-$HOME/.cache/zova-repl-proto}
if [ ! -d "$TREE" ]; then
    git -C "$REPO" worktree add --detach "$TREE" 89b6aa9
    git -C "$TREE" apply "$HERE/engine/engine.patch"
    # Follow-up investigations (REPORT.md section 7): trace stamps, the commit
    # WAL hook, the producer and bindrace build steps, benchmark knobs.
    patch -s -p1 -d "$TREE" < "$HERE/engine/engine-followup.patch"
fi
STEPS=repl-proto "$HERE/sync.sh"
STEPS=repl-standby ZFLAGS=-Doptimize=ReleaseSafe "$HERE/sync.sh"
