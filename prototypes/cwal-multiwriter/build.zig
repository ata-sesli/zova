const std = @import("std");

// Multi-writer CWAL research prototype. Not part of Zova's build.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sqlite_dir = b.path("../../vendor/sqlite3.53.4");

    const c_headers = b.addTranslateC(.{
        .root_source_file = b.path("src/csys.h"),
        .target = target,
        .optimize = optimize,
    });
    c_headers.addIncludePath(sqlite_dir);
    const c_module = c_headers.createModule();

    const mw_module = b.createModule(.{ .root_source_file = b.path("src/mw.zig"), .target = target, .optimize = optimize });
    mw_module.addImport("c", c_module);

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addImport("c", c_module);
    module.addImport("mw", mw_module);
    // The bundled SQLite, unmodified. SQLITE_ENABLE_SNAPSHOT for snapshot
    // reads (as in prototypes/cwal).
    module.addCSourceFile(.{
        .file = b.path("../../vendor/sqlite3.53.4/sqlite3.c"),
        .flags = &.{ "-std=c99", "-fno-sanitize=undefined", "-DSQLITE_THREADSAFE=1", "-DSQLITE_ENABLE_SNAPSHOT", "-DSQLITE_MAX_ATTACHED=31" },
    });
    const exe = b.addExecutable(.{ .name = "mw", .root_module = module });
    b.installArtifact(exe);
}
