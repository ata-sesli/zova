#!/bin/sh
# E2: build the apply module's test against the wrapper TU and run it.
# Production SQLite flags plus SQLITE_DEBUG (assertions) and, for the
# comparisons only, SQLITE_ENABLE_DBPAGE_VTAB.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
zig=${ZIG:-/home/atawirtz/tools/zig-x86_64-linux-0.17.0/zig}
out=${OUT:-$HOME/.cache/zova-repl-proto-out/e2}
mkdir -p "$out/db"
"$zig" cc -O1 -g -std=c99 -fno-sanitize=undefined \
  -DSQLITE_THREADSAFE=1 -DSQLITE_ENABLE_FTS5 -DSQLITE_ENABLE_DBSTAT_VTAB -DSQLITE_ENABLE_RTREE \
  -DSQLITE_ENABLE_GEOPOLY -DSQLITE_ENABLE_CARRAY -DSQLITE_ENABLE_MATH_FUNCTIONS -DSQLITE_ENABLE_SNAPSHOT \
  -DSQLITE_MAX_ATTACHED=30 -DSQLITE_DEBUG -DSQLITE_ENABLE_DBPAGE_VTAB \
  -I"$repo/vendor/sqlite3.53.4" -I"$here/../c" \
  "$here/../c/zova_apply.c" "$here/e2_apply.c" -o "$out/e2_apply" -lm
exec "$out/e2_apply" "$out/db"
