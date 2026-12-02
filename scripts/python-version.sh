#!/usr/bin/env sh
# Prints the PEP 440 form of a Zova package version. This is the only place
# that maps package pre-release suffixes to Python ones:
#   X.Y.Z         -> X.Y.Z
#   X.Y.Z-alpha.N -> X.Y.ZaN
#   X.Y.Z-beta.N  -> X.Y.ZbN
#   X.Y.Z-rc.N    -> X.Y.ZrcN
set -eu

if [ "$#" -ne 1 ]; then
    echo "usage: scripts/python-version.sh <major.minor.patch[-alpha.N|-beta.N|-rc.N]>" >&2
    exit 2
fi

version="$1"
unsupported() {
    echo "unsupported Zova version for Python: '$version' (expected X.Y.Z, X.Y.Z-alpha.N, X.Y.Z-beta.N or X.Y.Z-rc.N)" >&2
    exit 1
}
# grep matches per line, so reject embedded newlines first.
case "$version" in
    *"
"*) unsupported ;;
esac
printf '%s\n' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-(alpha|beta|rc)\.(0|[1-9][0-9]*))?$' || unsupported

core="${version%%-*}"
case "$version" in
    *-alpha.*) echo "${core}a${version##*-alpha.}" ;;
    *-beta.*) echo "${core}b${version##*-beta.}" ;;
    *-rc.*) echo "${core}rc${version##*-rc.}" ;;
    *) echo "$version" ;;
esac
