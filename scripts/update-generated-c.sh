#!/usr/bin/env sh
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/bindings/rust/zova-sys/native/generated}"
VERSION_ZIG="$ROOT/src/version.zig"

require_command() {
    if ! command -v "$1" >/dev/null 2>&1; then
        echo "missing required command: $1" >&2
        exit 1
    fi
}

require_command zig

# Always pass an explicit target, including for the legacy host-only check.
CARGO_TARGET="${2:-}"
if [ -z "$CARGO_TARGET" ]; then
    case "$(uname -s):$(uname -m)" in
        Darwin:arm64) CARGO_TARGET=aarch64-apple-darwin ;;
        Linux:x86_64) CARGO_TARGET=x86_64-unknown-linux-gnu ;;
        Linux:aarch64) CARGO_TARGET=aarch64-unknown-linux-gnu ;;
        MINGW*:x86_64 | MSYS*:x86_64) CARGO_TARGET=x86_64-pc-windows-msvc ;;
        *) echo 'supply a supported Cargo target as argument 2' >&2; exit 1 ;;
    esac
fi
case "$CARGO_TARGET" in
    x86_64-unknown-linux-gnu) ZIG_TARGET=x86_64-linux-gnu ;;
    aarch64-unknown-linux-gnu) ZIG_TARGET=aarch64-linux-gnu ;;
    aarch64-apple-darwin) ZIG_TARGET=aarch64-macos ;;
    x86_64-pc-windows-msvc) ZIG_TARGET=x86_64-windows-msvc ;;
    # Go/cgo's Windows compiler is MinGW; native Rust packages remain MSVC.
    x86_64-pc-windows-gnu) ZIG_TARGET=x86_64-windows-gnu ;;
    *) echo "unsupported generated-C target: $CARGO_TARGET" >&2; exit 1 ;;
esac

SQLITE_VERSION="$(sed -n 's/^[[:space:]]*pub const sqlite_version[[:space:]]*=[[:space:]]*"\([^"]*\)";.*/\1/p' "$VERSION_ZIG" | head -n 1)"
if [ -z "$SQLITE_VERSION" ]; then
    echo "could not read sqlite_version from src/version.zig" >&2
    exit 1
fi
SQLITE_DIR="$ROOT/vendor/sqlite$SQLITE_VERSION"
if [ ! -d "$SQLITE_DIR" ]; then
    echo "missing SQLite vendor directory: $SQLITE_DIR" >&2
    exit 1
fi

ZIG_LIB_DIR="$(zig env | sed -n 's/^[[:space:]]*\.lib_dir[[:space:]]*=[[:space:]]*"\([^"]*\)",[[:space:]]*$/\1/p')"
if [ -z "$ZIG_LIB_DIR" ]; then
    echo "could not determine Zig lib_dir from zig env" >&2
    exit 1
fi

if [ ! -f "$ZIG_LIB_DIR/zig.h" ]; then
    echo "missing Zig generated-C support header: $ZIG_LIB_DIR/zig.h" >&2
    exit 1
fi

TMP="${TMPDIR:-/tmp}/zova-update-generated-c.$$"
cleanup() {
    rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

rm -rf "$TMP" "$OUT"
mkdir -p "$TMP" "$OUT"

BUILD_OPTIONS="$TMP/zova_build_options.zig"
printf '%s\n' 'pub const enable_dynamic_extensions = true;' >"$BUILD_OPTIONS"

# sqlite3.h declares sqlite3_preupdate_* only with the build flag, as in
# build.zig: change tracking (#404, #413) calls them.
zig translate-c -target "$ZIG_TARGET" -O ReleaseSafe -lc \
    -DSQLITE_ENABLE_PREUPDATE_HOOK \
    -I "$SQLITE_DIR" "$SQLITE_DIR/sqlite3.h" >"$TMP/sqlite_c.zig"

# CWAL's POSIX bindings and production options (no test hooks), for the
# targets CWAL is qualified on (cwalQualified in build.zig). Windows builds
# without CWAL until #304.
CWAL_OPTIONS=
set --
case "$ZIG_TARGET" in
    x86_64-linux-gnu | aarch64-linux-gnu | x86_64-macos | aarch64-macos)
        CWAL_OPTIONS="$TMP/cwal_options.zig"
        printf '%s\n' 'pub const test_hooks = false;' >"$CWAL_OPTIONS"
        zig translate-c -target "$ZIG_TARGET" -O ReleaseSafe -lc \
            "$ROOT/src/cwal/sys.h" >"$TMP/cwal_sys.zig"
        set -- --dep cwal_sys --dep cwal_options
        ;;
esac

zig build-lib \
    -target "$ZIG_TARGET" \
    -ofmt=c \
    -O ReleaseSafe \
    -I "$SQLITE_DIR" \
    -lc \
    -femit-bin="$OUT/zova_c.c" \
    --cache-dir "$TMP/zig-cache" \
    --global-cache-dir "$TMP/global-zig-cache" \
    --dep zova_build_options \
    --dep sqlite_c \
    "$@" \
    -Mroot="$ROOT/src/c_api.zig" \
    -Mzova_build_options="$BUILD_OPTIONS" \
    -Msqlite_c="$TMP/sqlite_c.zig" \
    ${CWAL_OPTIONS:+"-Mcwal_sys=$TMP/cwal_sys.zig"} \
    ${CWAL_OPTIONS:+"-Mcwal_options=$CWAL_OPTIONS"}

cp "$ZIG_LIB_DIR/zig.h" "$OUT/zig.h"
chmod u+w "$OUT/zig.h"
python3 "$ROOT/scripts/fix-generated-c-header.py" "$OUT/zig.h"
cp "$ROOT/include/zova.h" "$OUT/zova.h"
cp "$ROOT/include/zova_plugin.h" "$OUT/zova_plugin.h"
# zova_sqlite.c is the SQLite translation unit of every native build: it
# includes the unmodified sqlite3.c and adds the page module (#357).
cp "$SQLITE_DIR/sqlite3.c" "$OUT/sqlite3.c"
cp "$ROOT/src/zova_sqlite.c" "$OUT/zova_sqlite.c"
cp "$ROOT/src/zova_sqlite.h" "$OUT/zova_sqlite.h"
cp "$SQLITE_DIR/sqlite3.h" "$OUT/sqlite3.h"
cp "$SQLITE_DIR/sqlite3ext.h" "$OUT/sqlite3ext.h"

if [ "$CARGO_TARGET" = x86_64-pc-windows-msvc ]; then
    python3 "$ROOT/scripts/fix-windows-generated-c.py" "$OUT/zova_c.c"
fi

python3 "$ROOT/scripts/generated-c-metadata.py" "$ROOT" "$OUT" "$CARGO_TARGET" "$SQLITE_VERSION"

echo "generated C bundle written to $OUT"
