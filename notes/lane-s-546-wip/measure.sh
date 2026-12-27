#!/bin/bash
# measure.sh <binary> <root dir> <label> [rounds]
for n in 1 2 30; do d=$(mktemp -d "${2:?}/zs824.XXXX"); "$1" "$d" $n $4 2>&1 | sed "s/^/$3 /"; rm -r "${d:?}"; done
