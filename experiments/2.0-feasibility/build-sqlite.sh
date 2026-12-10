#!/bin/sh
# Compile the vendored, unmodified SQLite once with Zova's production flags.
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
ZIG=${ZIG:-zig}  # tested with Zig 0.17.0
mkdir -p "$here/build"
[ -f "$here/build/sqlite3.o" ] && exit 0
"$ZIG" cc -O2 -std=c99 -fno-sanitize=undefined -DSQLITE_THREADSAFE=1 -DSQLITE_ENABLE_FTS5 \
  -DSQLITE_ENABLE_DBSTAT_VTAB -DSQLITE_ENABLE_RTREE -DSQLITE_ENABLE_GEOPOLY -DSQLITE_ENABLE_CARRAY \
  -DSQLITE_ENABLE_MATH_FUNCTIONS -DSQLITE_ENABLE_SNAPSHOT -DSQLITE_MAX_ATTACHED=30 \
  -c "$root/vendor/sqlite3.53.4/sqlite3.c" -o "$here/build/sqlite3.o"
