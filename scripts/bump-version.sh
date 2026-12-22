#!/usr/bin/env sh
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION_ZIG="$ROOT/src/version.zig"

usage() {
    echo "usage: scripts/bump-version.sh <major.minor.patch[-alpha.N|-beta.N|-rc.N]>" >&2
    exit 2
}

[ "$#" -eq 1 ] || usage
new_version="$1"
# python-version.sh validates the whole version, including the pre-release.
python_version="$(sh "$ROOT/scripts/python-version.sh" "$new_version")" || usage
core_version="${new_version%%-*}"
major="${core_version%%.*}"
rest="${core_version#*.}"
minor="${rest%%.*}"
patch="${rest#*.}"

old_version="$(sed -n 's/^[[:space:]]*pub const package_version[[:space:]]*=[[:space:]]*"\([^"]*\)";.*/\1/p' "$VERSION_ZIG" | head -n 1)"
[ -n "$old_version" ] || {
    echo "could not read package_version from src/version.zig" >&2
    exit 1
}

replace_literal() {
    file="$1"
    old_value="$2"
    new_value="$3"
    [ -f "$file" ] || return 0
    old_re="$(printf '%s' "$old_value" | sed 's/[.[\*^$()+?{}|]/\\&/g')"
    tmp="${file}.tmp.$$"
    cp -p "$file" "$tmp"
    sed "s/$old_re/$new_value/g" "$file" >"$tmp"
    mv "$tmp" "$file"
}

replace_all() {
    replace_literal "$1" "$old_version" "$new_version"
}

replace_line() {
    file="$1"
    pattern="$2"
    replacement="$3"
    [ -f "$file" ] || return 0
    tmp="${file}.tmp.$$"
    cp -p "$file" "$tmp"
    sed "s/$pattern/$replacement/" "$file" >"$tmp"
    mv "$tmp" "$file"
}

replace_all "$VERSION_ZIG"
replace_line "$VERSION_ZIG" 'pub const abi_version_major: u32 = [0-9][0-9]*;' "pub const abi_version_major: u32 = $major;"
replace_line "$VERSION_ZIG" 'pub const abi_version_minor: u32 = [0-9][0-9]*;' "pub const abi_version_minor: u32 = $minor;"
replace_line "$VERSION_ZIG" 'pub const abi_version_patch: u32 = [0-9][0-9]*;' "pub const abi_version_patch: u32 = $patch;"

for file in \
    "$ROOT/build.zig.zon" \
    "$ROOT/README.md" \
    "$ROOT/API_STABILITY.md" \
    "$ROOT/docs/extensions.md" \
    "$ROOT/docs/extension-authoring.md" \
    "$ROOT/docs/storage-compatibility.md" \
    "$ROOT/include/zova.h" \
    "$ROOT/examples/zig_bridge/bridge.zig" \
    "$ROOT/scripts/package-release.sh" \
    "$ROOT/scripts/build-release-artifacts.sh" \
    "$ROOT/tests/cli.zig" \
    "$ROOT/bindings/rust/Cargo.toml" \
    "$ROOT/bindings/rust/Cargo.lock" \
    "$ROOT/bindings/rust/README.md" \
    "$ROOT/bindings/rust/zova/README.md" \
    "$ROOT/bindings/rust/zova/Cargo.toml" \
    "$ROOT/bindings/rust/zova-sys/Cargo.toml" \
    "$ROOT/bindings/rust/zova-sys/README.md" \
    "$ROOT/bindings/rust/zova-sys/tests/abi.rs" \
    "$ROOT/bindings/go/README.md" \
    "$ROOT/bindings/go/zova_test.go" \
    "$ROOT/bindings/python/Cargo.toml" \
    "$ROOT/bindings/python/Cargo.lock" \
    "$ROOT/bindings/python/README.md" \
    "$ROOT/bindings/python/rust/zova/Cargo.toml" \
    "$ROOT/bindings/python/rust/zova-sys/Cargo.toml" \
    "$ROOT/bindings/python/rust/zova-sys/tests/abi.rs" \
    "$ROOT/bindings/rust/zova-sys/native/build.zig.zon" \
    "$ROOT/bindings/rust/zova-sys/native/include/zova.h" \
    "$ROOT/bindings/rust/zova-sys/native/src/version.zig" \
    "$ROOT/bindings/rust/zova-sys/native/tests/cli.zig" \
    "$ROOT/bindings/rust/zova-sys/native/src/c_api_internal.zig" \
    "$ROOT/bindings/python/rust/zova-sys/native/build.zig.zon" \
    "$ROOT/bindings/python/rust/zova-sys/native/include/zova.h" \
    "$ROOT/bindings/python/rust/zova-sys/native/src/version.zig" \
    "$ROOT/bindings/python/rust/zova-sys/native/tests/cli.zig" \
    "$ROOT/bindings/python/rust/zova-sys/native/src/c_api_internal.zig" \
    "$ROOT/bindings/javascript/Cargo.toml" \
    "$ROOT/bindings/javascript/Cargo.lock" \
    "$ROOT/bindings/javascript/package.json" \
    "$ROOT/bindings/javascript/bun.lock" \
    "$ROOT/bindings/javascript/index.js" \
    "$ROOT/bindings/javascript/README.md" \
    "$ROOT/bindings/javascript/tests/package-names.test.ts" \
    "$ROOT/bindings/javascript/tests/load.test.ts" \
    "$ROOT/bindings/javascript/tests/runtime-smoke.mjs" \
    "$ROOT/bindings/javascript/tests/runtime-smoke.cjs" \
    "$ROOT/bindings/wasm/package.json" \
    "$ROOT/bindings/wasm/bun.lock" \
    "$ROOT/bindings/wasm/src/index.ts" \
    "$ROOT/bindings/wasm/api/index.d.ts" \
    "$ROOT/bindings/wasm/README.md"
do
    replace_all "$file"
done

# Extension manifests deliberately use numeric major.minor.patch ABI minima,
# even when the package release itself is a prerelease.
replace_line "$ROOT/examples/zig_bridge/bridge.zig" '\.zova_abi_min = "[^"]*"' ".zova_abi_min = \"$core_version\""
replace_line "$ROOT/tests/cli.zig" '\.zova_abi_min = "[^"]*"' ".zova_abi_min = \"$core_version\""
# Bundled and fixture extensions declare the major's X.0.0 minimum: only an
# X.0.0 registry minimum accepts a stored older-major one, so databases that
# an earlier major installed keep opening.
replace_line "$ROOT/src/trgm.zig" '\.zova_abi_min = "[^"]*"' ".zova_abi_min = \"$major.0.0\""
replace_line "$ROOT/examples/plugin_query.zig" '\.zova_abi_min = "[^"]*"' ".zova_abi_min = \"$major.0.0\""

# The reference extensions require the release they are built against.
for file in \
    "$ROOT/examples/networkit-pagerank/CMakeLists.txt" \
    "$ROOT/examples/networkit-pagerank/pagerank.cpp" \
    "$ROOT/examples/usearch-hnsw/CMakeLists.txt" \
    "$ROOT/examples/usearch-hnsw/usearch.cpp"
do
    replace_literal "$file" "${old_version%%-*}" "$core_version"
done

old_python_version="$(sh "$ROOT/scripts/python-version.sh" "$old_version")"

for file in \
    "$ROOT/bindings/python/pyproject.toml" \
    "$ROOT/bindings/python/python/zova/__init__.py" \
    "$ROOT/bindings/python/tests/test_lifecycle.py"
do
    replace_literal "$file" "$old_python_version" "$python_version"
done

for file in \
    "$ROOT/bindings/rust/zova-sys/tests/abi.rs" \
    "$ROOT/bindings/python/rust/zova-sys/tests/abi.rs"
do
    replace_line "$file" 'zova_abi_version_major(), [0-9][0-9]*' "zova_abi_version_major(), $major"
    replace_line "$file" 'zova_abi_version_minor(), [0-9][0-9]*' "zova_abi_version_minor(), $minor"
    replace_line "$file" 'zova_abi_version_patch(), [0-9][0-9]*' "zova_abi_version_patch(), $patch"
done

replace_line "$ROOT/bindings/go/zova_test.go" 'major != [0-9][0-9]* || minor != [0-9][0-9]* || patch != [0-9][0-9]*' "major != $major || minor != $minor || patch != $patch"

echo "bumped Zova version: $old_version -> $new_version"
echo "run: sh scripts/check-versions.sh"
echo "then sync generated/native mirrors if needed"
