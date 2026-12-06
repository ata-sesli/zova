"""Add the follow-up build steps (bindrace) to a scratch tree's build.zig.
Idempotent. usage: add_steps.py <tree>"""
import sys, pathlib
tree = pathlib.Path(sys.argv[1])
p = tree / "build.zig"
s = p.read_text()
anchor = "    const install_commit_modes = b.addInstallArtifact(commit_modes_benchmark, .{});\n"
step = '''    {
        // Replication follow-up B (prototypes/replication/followup).
        const bindrace = b.addExecutable(.{ .name = "zova-bindrace", .root_module = b.createModule(.{ .root_source_file = b.path("proto/bindrace.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
        bindrace.root_module.addImport("zova", zova_module);
        b.step("bindrace", "Replication follow-up: bind race tool").dependOn(&b.addInstallArtifact(bindrace, .{}).step);
    }
'''
if "zova-bindrace" not in s:
    assert anchor in s, "anchor missing"
    s = s.replace(anchor, anchor + step, 1)
    p.write_text(s)
(tree / "proto").mkdir(exist_ok=True)
src = pathlib.Path(__file__).parent / "bindrace.zig"
(tree / "proto" / "bindrace.zig").write_text(src.read_text())
print("ok", tree)
