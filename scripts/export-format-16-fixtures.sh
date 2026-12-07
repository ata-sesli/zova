#!/usr/bin/env bash
#
# Export immutable format-16 fixtures (#358): a cwal-2 set with replication
# disabled. Format 16 is unreleased, so the exporter is built from a named
# commit of the 2.0 development series instead of a release tag; the commit
# used for the retained files is recorded below. Fixtures are genuine outputs
# of that commit; never hand-edit them or regenerate them.
#
# The script checks out the commit into a temporary worktree and builds the
# exporter through that commit's own build graph: the exporter replaces the
# source of the bounded `build-kv-calls` program in the temporary worktree. It
# runs the exporter into a staging directory, checks every output, copies the
# results into tests/fixtures/ and appends their hashes to
# tests/fixtures/fixtures.sha256.
#
# Outputs:
#   cwal2-one-format-16.zova     clean one-member cwal-2 set
#   cwal2-format-16.*            clean cwal-2 set: main, object, vector and
#                                graph store
#
# A replication-enabled (cwal-2-repl) fixture is not exported yet: enabling
# replication (#359) does not exist in this commit.
#
# Retained files: exported from commit 27bd70161f6ecc2ce0a50b374d66897312d8b1f0
# (#358) with Zig 0.17.0 on x86_64 Linux.
#
# Usage: scripts/export-format-16-fixtures.sh [commit]   (default: HEAD)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REF="${1:-HEAD}"
FIXTURE_DIR="$ROOT/tests/fixtures"
EXPORTER_SOURCE="$ROOT/scripts/fixtures/export-format-16-generator.zig"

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

COMMIT="$(git -C "$ROOT" rev-parse --verify "$REF^{commit}")"
git -C "$ROOT" worktree add --detach "$WORKTREE" "$COMMIT" >/dev/null

echo "building exporter against $COMMIT ($(zig version)) ..."
cp "$EXPORTER_SOURCE" "$WORKTREE/bench/kv_calls.zig"
(cd "$WORKTREE" && zig build build-kv-calls -Doptimize=ReleaseSafe)

echo "exporting format-16 fixtures ..."
"$WORKTREE/zig-out/bin/zova_kv_calls_benchmark" "$OUTPUT_DIR"
# CWAL lock sidecars are not part of a set's storage.
find "$OUTPUT_DIR" -name '*-cwal-*' -delete
find "$OUTPUT_DIR" -name '*-shm' -delete

python3 - "$OUTPUT_DIR" <<'PY'
import pathlib, sqlite3, sys

out = pathlib.Path(sys.argv[1])
expected = {
    "cwal2-one-format-16.zova": "cwal-2",
    "cwal2-format-16.zova": "cwal-2",
    "cwal2-format-16.objects.zova": None,
    "cwal2-format-16.vectors.zova": None,
    "cwal2-format-16.graphs.zova": None,
}
for wal in out.glob("*-wal"):
    if wal.stat().st_size != 0:
        sys.exit(f"error: {wal.name} should be empty after a clean close")
    wal.unlink()
present = sorted(p.name for p in out.iterdir())
if present != sorted(expected):
    sys.exit(f"error: unexpected outputs {present}")
for name, protocol in expected.items():
    path = out / name
    header = path.read_bytes()[:20]
    if header[18] != 2 or header[19] != 2:
        sys.exit(f"error: {name} is not in WAL mode")
    conn = sqlite3.connect(f"file:{path}?immutable=1", uri=True)
    meta = dict(conn.execute("select key, value from _zova_meta"))
    conn.close()
    if meta.get("format_version") != "16":
        sys.exit(f"error: {name} is format {meta.get('format_version')}")
    if meta.get("commit_protocol") != protocol:
        sys.exit(f"error: {name} commit_protocol {meta.get('commit_protocol')!r}")
    if "history_id" in meta:
        sys.exit(f"error: {name} carries a history_id")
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
echo "exported $(ls | wc -l) files from $COMMIT into $FIXTURE_DIR"
