#!/usr/bin/env sh
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

require_command() {
    if ! command -v "$1" >/dev/null 2>&1; then
        echo "missing required command: $1" >&2
        exit 1
    fi
}

MANIFEST_VERSION="$(sed -n 's/^[[:space:]]*\.version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$ROOT/build.zig.zon" | head -n 1)"
if [ -z "$MANIFEST_VERSION" ]; then
    echo "could not read version from build.zig.zon" >&2
    exit 1
fi
RUST_WORKSPACE_VERSION="$(sed -n 's/^[[:space:]]*version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$ROOT/bindings/rust/Cargo.toml" | head -n 1)"
if [ -z "$RUST_WORKSPACE_VERSION" ]; then
    echo "could not read version from bindings/rust/Cargo.toml" >&2
    exit 1
fi
PYTHON_DISTRIBUTION_VERSION="$(sh scripts/python-version.sh "$MANIFEST_VERSION")"

TMP="${TMPDIR:-/tmp}/zova-check-release.$$"
CARGO_TARGET_REPO="$TMP/cargo-target/repo"
PY_CARGO_TARGET_REPO="$TMP/cargo-target/python-repo"
PY_WHEEL_REPO="$TMP/python-wheels/repo"
GO_CACHE_REPO="$TMP/go-cache/repo"
JS_CARGO_TARGET_REPO="$TMP/cargo-target/javascript-repo"
NPM_CACHE_REPO="$TMP/npm-cache"

cleanup() {
    rm -rf "$TMP"
}
trap cleanup EXIT INT TERM

require_command zig
require_command cargo
cargo nextest --version >/dev/null
require_command go
require_command uv
require_command bun
require_command node
require_command npm
require_command emcc
if [ "${CI:-}" != "true" ]; then
  : "${HELIUM_EXECUTABLE:?Set HELIUM_EXECUTABLE to the installed Helium binary}"
fi
if [ -n "${HELIUM_EXECUTABLE:-}" ]; then
  test -x "$HELIUM_EXECUTABLE"
fi

# Version validation reads the ignored Python Rust snapshot. Prepare and verify
# both snapshots first so a clean checkout has the same inputs as a local one.
sh bindings/rust/zova-sys/tools/sync-native-source.sh
sh bindings/rust/zova-sys/tools/check-native-source.sh
sh bindings/python/tools/sync-rust-source.sh
sh bindings/python/tools/check-rust-source.sh
sh scripts/check-versions.sh
python3 scripts/check-abi-coverage.py
zig fmt --check build.zig build.zig.zon src tests
zig build test
# The 1.x storage compatibility promise is a release gate: every retained
# fixture must probe, migrate, and reopen exactly as docs/storage-compatibility.md
# states, and no promised migration path may be missing.
zig build check-storage-compat
zig build e2e
zig build c-abi
zig build c-abi-test
sh scripts/check-generated-c.sh
zig build cli-test
zig build test -Doptimize=ReleaseSafe
zig build
zig build run
# Binding tests consume the snapshots prepared and verified during preflight.
CARGO_TARGET_DIR="$CARGO_TARGET_REPO" cargo fmt --all --manifest-path bindings/rust/Cargo.toml --check
CARGO_TARGET_DIR="$CARGO_TARGET_REPO" cargo nextest run --workspace --manifest-path bindings/rust/Cargo.toml
# Nextest does not execute doctests; preserve that part of the previous gate.
CARGO_TARGET_DIR="$CARGO_TARGET_REPO" cargo test --doc --workspace --manifest-path bindings/rust/Cargo.toml
CARGO_TARGET_DIR="$CARGO_TARGET_REPO" cargo check --examples --manifest-path bindings/rust/Cargo.toml
# zova-sys intentionally packages a generated native source snapshot that stays
# git-ignored in the repository. Sync and check it first. Release smoke may run
# before committing local changes, so package dry-runs use the current tree.
CARGO_TARGET_DIR="$CARGO_TARGET_REPO" cargo package --allow-dirty --list -p zova-sys --manifest-path bindings/rust/Cargo.toml >/dev/null
CARGO_TARGET_DIR="$CARGO_TARGET_REPO" cargo package --allow-dirty --list -p zova --manifest-path bindings/rust/Cargo.toml >/dev/null
python3 scripts/generate-rust-platforms.py
python3 -m unittest scripts/tests/test_check_rust_artifact.py
CARGO_TARGET_DIR="$CARGO_TARGET_REPO" python3 scripts/check-rust-artifact.py package "$ROOT" "$TMP/rust-artifact"
CARGO_TARGET_DIR="$CARGO_TARGET_REPO" python3 scripts/check-rust-artifact.py verify "$TMP/rust-artifact" "$TMP/rust-verified"
sh scripts/repack-darwin-c-abi.sh
(cd bindings/go && GOCACHE="$GO_CACHE_REPO" go test ./...)
(cd bindings/go && GOCACHE="$GO_CACHE_REPO" go vet ./...)
CARGO_TARGET_DIR="$PY_CARGO_TARGET_REPO" cargo fmt --manifest-path bindings/python/Cargo.toml --check
# The PyO3 crate has no Rust tests; its behavior is covered by pytest below.
CARGO_TARGET_DIR="$PY_CARGO_TARGET_REPO" cargo nextest run --no-tests=pass --manifest-path bindings/python/Cargo.toml
CARGO_TARGET_DIR="$PY_CARGO_TARGET_REPO" uv run --isolated --with maturin --with pytest --directory bindings/python maturin develop
uv run --isolated --with pytest --directory bindings/python python -m pytest
mkdir -p "$PY_WHEEL_REPO"
CARGO_TARGET_DIR="$PY_CARGO_TARGET_REPO" uv run --isolated --with maturin --directory bindings/python maturin build --out "$PY_WHEEL_REPO"
if ! find "$PY_WHEEL_REPO" -name "zova-$PYTHON_DISTRIBUTION_VERSION-cp313-abi3-*.whl" | grep -q .; then
    echo "Python release artifacts are missing a CPython 3.13 stable-ABI wheel" >&2
    exit 1
fi
rm -rf bindings/python/target bindings/python/.venv bindings/python/.pytest_cache bindings/python/dist
find bindings/python -type d -name '__pycache__' -prune -exec rm -rf {} +
find bindings/python \( -name '*.so' -o -name '*.pyd' -o -name '*.dylib' -o -name '*.dll' -o -name '*.whl' \) -delete

(cd bindings/javascript && bun install --frozen-lockfile)
CARGO_TARGET_DIR="$JS_CARGO_TARGET_REPO" cargo fmt --manifest-path bindings/javascript/Cargo.toml --check
CARGO_TARGET_DIR="$JS_CARGO_TARGET_REPO" cargo nextest run --manifest-path bindings/javascript/Cargo.toml
(cd bindings/javascript && bun run build)
(cd bindings/javascript && bun run typecheck)
(cd bindings/javascript && bun run test)
node bindings/javascript/tests/runtime-smoke.mjs
node bindings/javascript/tests/runtime-smoke.cjs
bun bindings/javascript/tests/runtime-smoke.mjs
(cd bindings/javascript && npm_config_cache="$NPM_CACHE_REPO" npm pack --dry-run --ignore-scripts >/dev/null)
# Real installed artifacts, protected bundle dependencies, and both external
# reference algorithms. Two build jobs; benchmarks remain explicitly opt-in.
CARGO_TARGET_DIR="$CARGO_TARGET_REPO" python3 scripts/check-extension-release.py "$TMP/extensions"
sh scripts/build-release-artifacts.sh "$MANIFEST_VERSION" "release-smoke" "$TMP/native-artifacts"
ZOVA_TEST_PLUGIN_PACKAGES="$TMP/extensions/packages" \
    sh scripts/check-native-c-abi.sh "$TMP/native-artifacts/zova-v$MANIFEST_VERSION-release-smoke-c-abi.tar.gz" --go
ZOVA_PACKAGE_RELEASE_DRY_RUN=1 sh scripts/package-release.sh "$MANIFEST_VERSION" "$TMP/source-release"
rm -rf bindings/javascript/target bindings/javascript/dist bindings/javascript/npm
find bindings/javascript -maxdepth 1 -name '*.node' -delete

# The browser artifact has its own SDK and must pass as an installed tarball.
(cd bindings/wasm && bun install --frozen-lockfile)
(cd bindings/wasm && bun run test)
sh bindings/wasm/tools/build-package.sh "$TMP/wasm"
npm_config_cache="$NPM_CACHE_REPO" sh bindings/wasm/tools/check-browser-package.sh "$TMP/wasm"

echo "release check ok: $MANIFEST_VERSION"
