# browser.sh <worktree>: compile the browser variant as bindings/wasm/tools/build-opfs.mjs does, without Emscripten
export PATH=/home/atawirtz/tools/zig-x86_64-linux-0.17.0:$PATH
r=$1; c=$(mktemp -d); s=$(dirname "$(find "$r/vendor" "$r/deps" "$r/third_party" "$r/src" -name sqlite3.h 2>/dev/null | head -1)")
zig translate-c -target wasm32-emscripten -O ReleaseSafe -lc -I"$s" "$s/sqlite3.h" > "$c/sqlite_c.zig" || exit 1
nice zig build-lib -ofmt=c -O ReleaseSafe -target wasm32-emscripten -fsingle-threaded -I"$s" -lc -femit-bin="$c/zova_c.c" --cache-dir "$c/zc" --dep zova -Mroot="$r/bindings/wasm/native/opfs-root.zig" -I"$s" --dep zova_build_options --dep sqlite_c -Mzova="$r/src/c_api.zig" -Mzova_build_options="$r/bindings/wasm/native/build_options.zig" -Msqlite_c="$c/sqlite_c.zig"
echo "browser rc $? $(ls -s "$c/zova_c.c")"; rm -r "${c:?}"
