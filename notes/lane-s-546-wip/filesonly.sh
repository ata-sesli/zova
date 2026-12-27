#!/bin/bash
# filesonly.sh <worktree> <outdir> <file without .zig...>: one program with every test of these files, for steal.py
export PATH=/home/atawirtz/tools/zig-x86_64-linux-0.17.0:$PATH
cd "${1:?}" || exit 1; out=${2:?}; shift 2; mkdir -p "$out"; id=$(date +%s%N); b=build-do-$id.zig; r=src/tmproot_do_$id.zig
python3 - "$b" "$r" "$@" <<'P' || exit 1
import sys,re,json
b,r,*f=sys.argv[1:]
s=open('build.zig').read()
s,k=re.subn(r'&\.\{ "database_cwal_membership_tests"[^}]*\}',lambda m:'&.{ %s }'%', '.join(map(json.dumps,f)),s); assert k==1
o='            const run = addHookedRun(b, tests);\n            b.step(b.fmt("test-cwal-membership-{d}"'
assert s.count(o)==1
s=s.replace(o,'            b.step(b.fmt("one-{d}", .{part}), "x").dependOn(&b.addInstallArtifact(tests, .{}).step);\n'+o)
s=s.replace('src/test_cwal_membership_root.zig',r)
open(r,'w').write('test "%s suite" {\n%s}\n'%(' '.join(f),''.join(' _ = @import("%s.zig");\n'%x for x in f)))
open(b,'w').write(s)
P
nice -n ${NI:-10} zig build --build-file $b --cache-poison=poisoned one-1 ${O--Dsqlite-invariants=true -Doptimize=ReleaseSafe} -j${J:-2} --prefix "$out" --summary line 2>&1 | grep -v "^$" | tail -20; rc=${PIPESTATUS[0]}
rm -f "$b" "$r"; ls "$out/bin"; echo "rc $rc"
