#!/usr/bin/env bash
#
# Export immutable format-15 fixtures for the 2.0 migrate tests (#297) using
# the released Zova v1.6.0 build with -Dexperimental-cwal. Fixtures are genuine
# outputs of released code; never hand-edit them or regenerate them.
#
# The script checks out the release tag into a temporary worktree and builds
# the exporter through that tag's own build graph, which is the only place the
# CWAL modules are wired up: the exporter replaces the source of the tag's
# bounded `build-kv-calls` program in the temporary worktree. It runs the
# exporter into a staging directory, checks every output, copies the results
# into tests/fixtures/ and appends their hashes to tests/fixtures/fixtures.sha256.
#
# Outputs:
#   format-15-wal.zova           single file, plain WAL, closed cleanly
#   bound-wal-format-15.*        plain-WAL main with object, vector, graph stores
#   cwal1-one.zova               clean one-member cwal-1 set
#   cwal1-clean.*                clean cwal-1 set: main, object and vector store
#   cwal1-torn.*                 cwal-1 set with a torn cross commit in its WALs
#
# Usage: scripts/export-format-15-cwal-fixtures.sh

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TAG="v1.6.0"
FIXTURE_DIR="$ROOT/tests/fixtures"
EXPORTER_SOURCE="$ROOT/scripts/fixtures/export-format-15-cwal-generator.zig"

for tool in zig python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "error: $tool is required" >&2; exit 1; }
done

STAGE="$(mktemp -d)"
WORKTREE="$STAGE/worktree"
OUTPUT_DIR="$STAGE/output"
cleanup() {
  git -C "$ROOT" worktree remove --force "$WORKTREE" >/dev/null 2>&1 || true
  rm -rf "$STAGE"
}
trap cleanup EXIT
mkdir -p "$OUTPUT_DIR"

git -C "$ROOT" worktree add --detach "$WORKTREE" "$TAG" >/dev/null

echo "building exporter against $TAG with -Dexperimental-cwal ($(zig version)) ..."
cp "$EXPORTER_SOURCE" "$WORKTREE/bench/kv_calls.zig"
(cd "$WORKTREE" && zig build build-kv-calls -Dexperimental-cwal -Doptimize=ReleaseSafe)

echo "exporting format-15 fixtures ..."
"$WORKTREE/zig-out/bin/zova_kv_calls_benchmark" "$OUTPUT_DIR"
rm -rf "$OUTPUT_DIR/torn-live"
# CWAL lock sidecars are not part of a set's storage.
find "$OUTPUT_DIR" -name '*-cwal-*' -delete
find "$OUTPUT_DIR" -name '*-shm' -delete

python3 - "$OUTPUT_DIR" <<'PY'
import pathlib, sqlite3, sys

out = pathlib.Path(sys.argv[1])
expected = {
    "format-15-wal.zova": (None, False),
    "bound-wal-format-15.zova": (None, False),
    "bound-wal-format-15.objects.zova": (None, False),
    "bound-wal-format-15.vectors.zova": (None, False),
    "bound-wal-format-15.graphs.zova": (None, False),
    "cwal1-one.zova": ("cwal-1", False),
    "cwal1-clean.zova": ("cwal-1", False),
    "cwal1-clean.objects.zova": (None, False),
    "cwal1-clean.vectors.zova": (None, False),
    "cwal1-torn.zova": ("cwal-1", True),
    "cwal1-torn.objects.zova": (None, True),
    "cwal1-torn.vectors.zova": (None, None),
}
present = sorted(p.name for p in out.iterdir())
for name, (protocol, wal_frames) in expected.items():
    path = out / name
    header = path.read_bytes()[:20]
    if header[18] != 2 or header[19] != 2:
        sys.exit(f"error: {name} is not in WAL mode")
    wal = out / (name + "-wal")
    size = wal.stat().st_size if wal.exists() else 0
    if wal_frames is True and size == 0:
        sys.exit(f"error: {name} should carry WAL frames")
    if wal_frames is False and size != 0:
        sys.exit(f"error: {name} should have an empty WAL, has {size} bytes")
    if size:
        continue  # read with frames only through Zova; plain SQLite would checkpoint
    conn = sqlite3.connect(f"file:{path}?immutable=1", uri=True)
    if name.count(".") == 1:
        meta = dict(conn.execute("select key, value from _zova_meta"))
        if meta.get("format_version") != "15":
            sys.exit(f"error: {name} is format {meta.get('format_version')}")
        if meta.get("commit_protocol") != protocol:
            sys.exit(f"error: {name} commit_protocol {meta.get('commit_protocol')!r}")
    conn.close()
print("present:", " ".join(present))
PY

cd "$OUTPUT_DIR"
for file in *; do
  if [ -e "$FIXTURE_DIR/$file" ]; then
    echo "error: $FIXTURE_DIR/$file already exists; fixtures are never regenerated" >&2
    exit 1
  fi
done
for file in *; do
  cp "$file" "$FIXTURE_DIR/$file"
  sha256sum "$file" >> "$FIXTURE_DIR/fixtures.sha256"
done
echo "exported $(ls | wc -l) files into $FIXTURE_DIR"
