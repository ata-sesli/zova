#!/usr/bin/env bash
# Build every binary variant of the CWAL harness in one tree (run from
# prototypes/cwal). Output: zig-out-<impl>-<hooks|nohooks>-<Mode>/bin/cwal.
# ZIG defaults to Zig 0.17.0 (Zig 0.16 fails on @backingInt in this tree).
set -eu
ZIG=${ZIG:-/home/atawirtz/tools/zig-x86_64-linux-0.17.0/zig}
IMPLS=${IMPLS:-integrated prototype}
for impl in $IMPLS; do
  for hooks in true false; do
    [ "$impl" = prototype ] && [ "$hooks" = false ] && continue  # the prototype always has hooks; the option applies to integrated only
    for mode in Debug ReleaseSafe ReleaseFast; do
      h=$([ "$hooks" = true ] && echo hooks || echo nohooks)
      out=zig-out-$impl-$h-$mode
      echo "build $out" >&2
      "$ZIG" build -Dimpl=$impl -Dtest-hooks=$hooks -Doptimize=$mode -p "$out"
    done
  done
done
