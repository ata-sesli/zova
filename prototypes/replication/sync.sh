#!/bin/sh
# Copy the prototype sources into the prototype tree and build the tool.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
TREE=${TREE:-$HOME/.cache/zova-repl-proto}
OUT=${OUT:-$HOME/.cache/zova-repl-proto-out}
ZIG=${ZIG:-/home/atawirtz/tools/zig-x86_64-linux-0.17.0/zig}
cp "$HERE/engine/repl.zig" "$TREE/src/cwal/repl.zig"
mkdir -p "$TREE/proto" && cp "$HERE/engine/repl.zig" "$TREE/proto/repl_mod.zig"
mkdir -p "$TREE/proto"
cp "$HERE/c/zova_apply.c" "$HERE/c/zova_apply.h" "$HERE/src/repl_tool.zig" "$HERE/src/producer.zig" "$TREE/proto/"
cp "$HERE/followup/bindrace.zig" "$TREE/proto/"
# E4's standby imports cwal/cwal.zig, so it lives in the tree's src/.
cp "$HERE/src/repl_standby.zig" "$TREE/src/repl_standby.zig"
cd "$TREE"
"$ZIG" build ${STEPS:-repl-proto} --prefix "$OUT/bproto" --cache-dir "$OUT/cacheproto" ${ZFLAGS:-}
