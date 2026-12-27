# mbuild.sh: ReleaseFast binaries of #824's branch (base) and #546 (new): check, queries, cc
P=~/.cache/zova-p3; O=$P/546/m; mkdir -p $O; export PATH=/home/atawirtz/tools/zig-x86_64-linux-0.17.0:$PATH
for t in base:zova-s-batch2 new:zova-546; do n=${t%%:*}; W=~/.cache/${t#*:}; cd $W || exit 1
  for k in check:$P/824/schema_check.zig queries:$P/546/queries.zig; do id=$(date +%s%N); cp ${k#*:} bench/tmp_check_$id.zig
    sed "s#bench/commit_modes.zig#bench/tmp_check_$id.zig#" build.zig > build-do-$id.zig
    nice zig build --build-file build-do-$id.zig --cache-poison=poisoned build-commit-modes -Doptimize=ReleaseFast -j${J:-2} --prefix $O/$n-${k%%:*} --summary line 2>&1 | tail -3
    rm -f bench/tmp_check_$id.zig build-do-$id.zig; done
  id=$(date +%s%N); cp ~/.cache/zova-546/src/change_capture_benchmark.zig src/tmp_cc_$id.zig
  python3 -I - $id <<'Q'
import sys
i=sys.argv[1]; s=open('build.zig').read()
a='b.step("bench-change-capture", "Run bounded change-capture overhead measurements (#404 G2/G3)").dependOn(&change_capture_cmd.step);'
assert s.count(a)==1
s=s.replace(a,a+'\n    b.step("install-cc", "x").dependOn(&b.addInstallArtifact(change_capture_benchmark, .{}).step);').replace('src/change_capture_benchmark.zig','src/tmp_cc_%s.zig'%i)
open('build-do-%s.zig'%i,'w').write(s)
Q
  nice zig build --build-file build-do-$id.zig --cache-poison=poisoned install-cc -Doptimize=ReleaseFast -j${J:-2} --prefix $O/$n-cc --summary line 2>&1 | tail -3
  rm -f src/tmp_cc_$id.zig build-do-$id.zig
done; ls $O/*/bin
