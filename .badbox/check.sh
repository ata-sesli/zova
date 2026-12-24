#!/bin/sh
# check.sh              every finding in Zova's production Zig source
# check.sh --new [ref]  only what this tree adds to ref (default: the merge-base
#                       with origin/main); fails if one of them is a warning
set -eu

cd "$(dirname "$0")/.."

new=
base=
case "${1-}" in
    '') ;;
    --new)
        new=1
        base=$(git rev-parse --verify "${2:-$(git merge-base origin/main HEAD)}^{commit}")
        ;;
    *)
        echo "usage: check.sh [--new [ref]]" >&2
        exit 2
        ;;
esac

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM

# Badbox's Zig parser stops at an empty `struct {}` or `opaque {}` and then
# skips the whole file, src/database/cwal_set.zig among them. Check a copy in
# which a name stands there; no line moves.
prepare() {
    find src -type f ! -name '*.zig' -exec rm -f {} +
    find src -type f \( -name '*_tests.zig' -o -name 'zova_test_support.zig' -o -name 'object_sha256.zig' \) -exec rm -f {} +
    for file in $(find src -type f -name '*.zig'); do
        sed -E 's/(struct|opaque) \{\}/undefined/g' "$file" >"$work/line" && cat "$work/line" >"$file"
    done
}

mkdir "$work/tree"
if [ -n "$new" ]; then
    git archive "$base" src | tar -xf - -C "$work/tree"
    (
        cd "$work/tree"
        prepare
        git init -q
        git add -A
        git -c user.name=badbox -c user.email=badbox@localhost -c commit.gpgsign=false \
            -c core.hooksPath=/dev/null commit -q -m base
        rm -rf src
    )
fi
cp -R src "$work/tree/src"
cp -R .badbox "$work/tree/.badbox"

cd "$work/tree"
prepare
status=0
badbox check src ${new:+--baseline-ref HEAD} >"$work/out" 2>&1 || status=$?
sed "s|$(pwd -P)/||g" "$work/out"
[ "$status" -eq 0 ] || exit "$status"
if [ -n "$new" ] && grep -q '\[warning\] ' "$work/out"; then
    echo "New warnings: fix each one, or explain it in a badbox-ignore comment (.badbox/README.md)." >&2
    exit 1
fi
