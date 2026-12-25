#!/usr/bin/env bash
#
# Export the format-16 files without CWAL that Zova 2.0.0-alpha.1 wrote
# (#687), with the unmodified `v2.0.0-alpha.1` tag. `zova migrate` and restore
# read them; nothing later writes such files. Fixtures are never regenerated.
#
# Outputs, in tests/fixtures/ with their hashes in fixtures.sha256:
#   alpha1-named-format-16.*    plain-WAL set: main, the default object store,
#                               the object store `archive` with a table of the
#                               application, and the vector store `images`
#   alpha1-backup-format-16     `Database.backupTo` of a CWAL database, which
#                               alpha.1 wrote in plain WAL mode
#
# Usage: scripts/export-format-16-alpha1-fixtures.sh

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIXTURE_DIR="$ROOT/tests/fixtures"
STAGE="$(mktemp -d)"
WORKTREE="$STAGE/worktree"
OUTPUT_DIR="$STAGE/output"
cleanup() {
  git -C "$ROOT" worktree remove --force "$WORKTREE" >/dev/null 2>&1 || true
  rm -rf "$STAGE"
}
trap cleanup EXIT
mkdir -p "$OUTPUT_DIR"

git -C "$ROOT" worktree add --detach "$WORKTREE" 'v2.0.0-alpha.1^{commit}' >/dev/null
cp "$ROOT/scripts/fixtures/export-format-16-alpha1-generator.zig" "$WORKTREE/src/online_index_benchmark.zig"
(cd "$WORKTREE" && zig build bench-online-index -Doptimize=ReleaseSafe -- "$OUTPUT_DIR")

cd "$OUTPUT_DIR"
rm -f source.zova* ./*-shm ./*-cwal-*
python3 - <<'PY'
import pathlib, sqlite3, sys

stores = ["", ".objects", ".archive.objects", ".images.vectors"]
expected = sorted([f"alpha1-named-format-16{s}.zova" for s in stores] + ["alpha1-backup-format-16.zova"])
for wal in pathlib.Path(".").glob("*-wal"):
    if wal.stat().st_size != 0:
        sys.exit(f"error: {wal} should be empty after a clean close")
    wal.unlink()
present = sorted(p.name for p in pathlib.Path(".").iterdir())
if present != expected:
    sys.exit(f"error: unexpected outputs {present}")
for name in expected:
    header = pathlib.Path(name).read_bytes()[:20]
    if (header[18], header[19]) != (2, 2):
        sys.exit(f"error: {name} is not in WAL mode")
    db = sqlite3.connect(f"file:{name}?immutable=1", uri=True)
    meta = dict(db.execute("select key, value from _zova_meta"))
    if meta.get("format_version") != "16" or "commit_protocol" in meta:
        sys.exit(f"error: {name} is not a format-16 file without CWAL: {meta}")
    if db.execute("pragma application_id").fetchone()[0] != 0:
        sys.exit(f"error: {name} has an application_id")
    if db.execute("pragma integrity_check").fetchone()[0] != "ok":
        sys.exit(f"error: {name} fails integrity_check")
    db.close()
PY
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
ls -l
