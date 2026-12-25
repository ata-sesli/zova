const std = @import("std");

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

    // `-Dimpl=integrated` builds the same commands against Zova's integrated
    // CWAL (`src/cwal/cwal.zig`) instead of this prototype's, so the
    // workloads can compare the two; `-Dtest-hooks` turns on its fault and
    // delay hooks (the prototype always has them).
    const Impl = enum { prototype, integrated };
    const impl = b.option(Impl, "impl", "CWAL implementation: prototype (default) or integrated") orelse .prototype;
    const test_hooks = b.option(bool, "test-hooks", "Integrated CWAL: enable test hooks") orelse false;
    const c_module = c_headers.createModule();
    const cwal_module = switch (impl) {
        .prototype => b.createModule(.{ .root_source_file = b.path("src/cwal.zig"), .target = target, .optimize = optimize }),
        .integrated => b.createModule(.{ .root_source_file = b.path("../../src/cwal_prototype_root.zig"), .target = target, .optimize = optimize }),
    };
    cwal_module.addImport("c", c_module);
    if (impl == .integrated) {
        // One translation of csys.h (sqlite3.h and the POSIX headers) under
        // the names the integrated module imports, so SQLite types are the
        // same in both modules.
        cwal_module.addImport("sqlite_c", c_module);
        cwal_module.addImport("cwal_sys", c_module);
        const cwal_options = b.addOptions();
        cwal_options.addOption(bool, "test_hooks", test_hooks);
        cwal_module.addOptions("cwal_options", cwal_options);
    }

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    module.addImport("c", c_module);
    module.addImport("cwal", cwal_module);
    // The bundled SQLite, unmodified, with Zova's production threading flag.
    // SQLITE_ENABLE_SNAPSHOT is not in Zova's build; snapshot reads need it.
    // SQLITE_MAX_ATTACHED=31 lets a set reach 32 files. The integrated CWAL
    // needs Zova's helpers, so it compiles the file that includes SQLite.
    module.addIncludePath(sqlite_dir);
    module.addCSourceFile(.{
        .file = switch (impl) {
            .prototype => b.path("../../vendor/sqlite3.53.4/sqlite3.c"),
            .integrated => b.path("../../src/zova_sqlite.c"),
        },
        .flags = &.{ "-std=c99", "-fno-sanitize=undefined", "-DSQLITE_THREADSAFE=1", "-DSQLITE_ENABLE_SNAPSHOT", "-DSQLITE_MAX_ATTACHED=31" },
    });
    const exe = b.addExecutable(.{ .name = "cwal", .root_module = module });
    b.installArtifact(exe);
}
