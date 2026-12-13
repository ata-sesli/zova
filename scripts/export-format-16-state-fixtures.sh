#!/usr/bin/env bash
#
# Export immutable format-16 state fixtures (M-F16): the format-16 storage
# added after the first format-16 fixtures (#358), frozen once the last
# format-16 storage addition (#412, online index build state) merged. Format
# 16 is unreleased, so the exporter is built from a named commit of the 2.0
# development series; the commit used for the retained files is recorded
# below. Fixtures are genuine outputs of that commit; never hand-edit them or
# regenerate them.
#
# The script checks out the commit into a temporary worktree and builds the
# exporter through that commit's own build graph: the exporter replaces
# src/online_index_benchmark.zig in the temporary worktree, so it can drive
# the internal online index build. It runs the exporter into a staging
# directory and checks every output of both sets. It then copies the files of
# the set named on the command line into tests/fixtures/ and appends their
# hashes to tests/fixtures/fixtures.sha256.
#
# Outputs:
#   cwal2-state-format-16.*   cwal-2 set, replication disabled: main, the
#                             default object, vector and graph stores, and
#                             the named object store `archive`; resolved
#                             prepared-transaction outcomes, change tracking
#                             and online index build state
#   wal-state-format-16.*     plain-WAL set: main and the default object,
#                             vector and graph stores; change tracking and
#                             online index build state
#
# Every member of both sets is in WAL mode through the native API; the
# exporter sets no journal mode itself.
#
# Not exported: a replication-enabled set and a set with an outstanding
# prepare. Their node state and prepare sidecars are node-local and name
# main's installation, which a copy of the files does not keep.
#
# Retained files:
#   cwal2-state-format-16.*   53c0a05 (#455, the last format-16 storage
#                             addition), exported by this script's earlier
#                             form, whose `--set-b-stores wal` option touched
#                             only the plain-WAL set
#   wal-state-format-16.*     cc67e1e (#465: every native store in WAL mode)
#
# Usage: scripts/export-format-16-state-fixtures.sh cwal2|wal [commit]
#        (commit default: HEAD)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ "${1:-}" != cwal2 ] && [ "${1:-}" != wal ]; then
  echo "usage: $0 cwal2|wal [commit]" >&2
  exit 2
fi
SET="$1"
REF="${2:-HEAD}"
FIXTURE_DIR="$ROOT/tests/fixtures"
EXPORTER_SOURCE="$ROOT/scripts/fixtures/export-format-16-state-generator.zig"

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

echo "building and running the exporter against $COMMIT ($(zig version)) ..."
cp "$EXPORTER_SOURCE" "$WORKTREE/src/online_index_benchmark.zig"
(cd "$WORKTREE" && zig build bench-online-index -Doptimize=ReleaseSafe -- "$OUTPUT_DIR")

# CWAL lock sidecars are not part of a set's storage.
find "$OUTPUT_DIR" -name '*-cwal-*' -delete
find "$OUTPUT_DIR" -name '*-shm' -delete
# Every prepare was resolved: its sidecar directory must be empty.
for dir in "$OUTPUT_DIR"/*-prep; do
  [ -d "$dir" ] || continue
  rmdir "$dir" || { echo "error: $dir holds a prepare sidecar" >&2; exit 1; }
done

python3 - "$OUTPUT_DIR" <<'PY'
import pathlib, sqlite3, sys

out = pathlib.Path(sys.argv[1])
# name: (commit_protocol, outcome rows, tracked tables, build rows)
expected = {
    "cwal2-state-format-16.zova": ("cwal-2", 2, 2, 2),
    "cwal2-state-format-16.objects.zova": (None, 0, None, None),
    "cwal2-state-format-16.vectors.zova": (None, 0, None, None),
    "cwal2-state-format-16.graphs.zova": (None, 0, None, None),
    "cwal2-state-format-16.archive.objects.zova": (None, 1, None, None),
    "wal-state-format-16.zova": (None, None, 2, 2),
    "wal-state-format-16.objects.zova": (None, None, None, None),
    "wal-state-format-16.vectors.zova": (None, None, None, None),
    "wal-state-format-16.graphs.zova": (None, None, None, None),
}
for wal in out.glob("*-wal"):
    if wal.stat().st_size != 0:
        sys.exit(f"error: {wal.name} should be empty after a clean close")
    wal.unlink()
present = sorted(p.name for p in out.iterdir())
if present != sorted(expected):
    sys.exit(f"error: unexpected outputs {present}")
def count(conn, sql):
    try:
        return conn.execute(sql).fetchone()[0]
    except sqlite3.OperationalError:
        return None
for name, (protocol, outcomes, tracked, builds) in expected.items():
    path = out / name
    header = path.read_bytes()[:20]
    if (header[18], header[19]) != (2, 2):
        sys.exit(f"error: {name} has journal header {header[18]}/{header[19]}")
    conn = sqlite3.connect(f"file:{path}?immutable=1", uri=True)
    meta = dict(conn.execute("select key, value from _zova_meta"))
    got = (
        meta.get("commit_protocol"),
        count(conn, "select count(*) from _zova_cwal_outcome"),
        count(conn, "select count(*) from _zova_ct_state"),
        count(conn, "select count(*) from _zova_index_builds where phase = 'building'"),
    )
    if conn.execute("pragma integrity_check").fetchone()[0] != "ok":
        sys.exit(f"error: {name} fails integrity_check")
    conn.close()
    if meta.get("format_version") != "16":
        sys.exit(f"error: {name} is format {meta.get('format_version')}")
    if "history_id" in meta:
        sys.exit(f"error: {name} carries a history_id")
    if got != (protocol, outcomes, tracked, builds):
        sys.exit(f"error: {name}: (commit_protocol, outcomes, tracked, builds) = {got}, expected {(protocol, outcomes, tracked, builds)}")
print("present:", " ".join(present))
PY

cd "$OUTPUT_DIR"
for file in *; do
  case "$file" in "$SET"-state-format-16.*) ;; *) rm "$file" ;; esac
done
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
