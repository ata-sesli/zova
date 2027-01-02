const std = @import("std");

const sqlite_production_c_flags = &.{
    "-std=c99",
    // Keep the static C ABI library consumable by external linkers such as
    // cgo without requiring Zig/Clang sanitizer runtimes.
    "-fno-sanitize=undefined",
    // Keep SQLite's mutex support enabled for normal embedded use.
    "-DSQLITE_THREADSAFE=1",
    // Promise FTS5 as part of Zova's vendored SQLite build, without adding a
    // Zova-specific search API.
    "-DSQLITE_ENABLE_FTS5",
    "-DSQLITE_ENABLE_DBSTAT_VTAB",
    "-DSQLITE_ENABLE_RTREE",
    "-DSQLITE_ENABLE_GEOPOLY",
    "-DSQLITE_ENABLE_CARRAY",
    "-DSQLITE_ENABLE_MATH_FUNCTIONS",
    // sqlite3_snapshot_* for the cross-file commit protocol (CWAL).
    // Adds API only; set on every native build so generated C does not fork.
    "-DSQLITE_ENABLE_SNAPSHOT",
    // sqlite3_preupdate_* for change tracking (2.0, #400). Unused until a
    // table is tracked; set on every native build so generated C does not
    // fork.
    "-DSQLITE_ENABLE_PREUPDATE_HOOK",
    // Up to 30 attached stores, so a set can hold 31 files. 30 is the largest
    // value that keeps SQLite's attached-database mask a single 32-bit word.
    "-DSQLITE_MAX_ATTACHED=30",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sqlite_invariants = b.option(bool, "sqlite-invariants", "Enable SQLite invariant assertions (not for benchmarks)") orelse false;
    const sqlite_diagnostics = (b.option(bool, "sqlite-diagnostics", "Enable private SQLite query diagnostics (not for benchmarks)") orelse false) or sqlite_invariants;
    const diagnostic_flags: []const []const u8 = if (sqlite_diagnostics) &.{
        "-DSQLITE_ENABLE_STMT_SCANSTATUS",
        "-DSQLITE_ENABLE_BYTECODE_VTAB",
        "-DSQLITE_ENABLE_STMTVTAB",
        "-DSQLITE_ENABLE_EXPLAIN_COMMENTS",
        "-DSQLITE_ENABLE_API_ARMOR",
        "-DSQLITE_EXTRA_AUTOEXT=sqliteDiagnosticsConfigure",
    } else &.{};
    const sqlite_c_flags = std.mem.concat(b.allocator, []const u8, &.{
        sqlite_production_c_flags,
        diagnostic_flags,
        if (sqlite_invariants) &.{"-DSQLITE_DEBUG"} else &.{},
    }) catch @panic("out of memory");
    // CI runs these suites in a job of their own (.github/workflows/ci.yml).
    const crash_suites = b.option(bool, "crash-suites", "Include test-cwal-membership, test-replication-crash and test-online-index-crash in test and the other steps that run them (default true)") orelse true;
    const package_version = packageVersion(b);
    // Gate S S1 (#370): every power-loss sweep of the hooked suites runs
    // once per seed round; this build runs the rounds of one shard.
    const powerloss: PowerLossSweep = .init(
        b.option(u32, "powerloss-seeds", "Power-loss seed rounds per event in the hooked crash sweeps (default 1)") orelse 1,
        b.option([]const u8, "powerloss-shard", "Run shard i of n of the power-loss seed rounds, as i/n (default 1/1)") orelse "1/1",
        b.option(u32, "powerloss-exhaustive", "Also run every outcome of each power loss with at most N unsynced writes, N <= 6 (default 0: off)") orelse 0,
        b.option(PowerLossSweep.Scale, "powerloss-scale", "Fixtures of the crash sweeps: small, or large (8 members, multi-page commits, segment roll-over) (default small)") orelse .small,
    );
    const enable_dynamic_extensions = b.option(bool, "enable-dynamic-extensions", "Enable dynamic .zovaext loading") orelse true;
    // Portable C/C++ plugin fixtures load on every native dynamic-loading
    // platform, including Windows. The Zig-native fixture resolves host SQLite
    // symbols at load time, which is only meaningful on ELF/Mach-O hosts.
    const supports_dynamic_extension_fixture = enable_dynamic_extensions;
    const supports_native_dynamic_extension_fixture = supports_dynamic_extension_fixture and target.result.os.tag != .windows;

    const zova_build_options = b.addOptions();
    zova_build_options.addOption(bool, "enable_dynamic_extensions", enable_dynamic_extensions);
    // CWAL is compiled into every build for a qualified target: every module
    // that compiles the Zova sources gets CWAL's POSIX bindings (none on
    // Windows) and its production options (no test hooks); see
    // addZovaBuildOptions. src/database/cwal_set.zig rejects every other
    // target at compile time.
    if (cwalQualified(target.result)) {
        const cwal_options = b.addOptions();
        cwal_options.addOption(bool, "test_hooks", false);
        PowerLossSweep.default.add(cwal_options);
        cwal_modules = .{
            .sys = if (target.result.os.tag == .windows) null else b.addTranslateC(.{
                .root_source_file = b.path("src/cwal/sys.h"),
                .target = target,
                .optimize = optimize,
            }).createModule(),
            .options = cwal_options,
        };
    }

    const sqlite_c = b.addTranslateC(.{
        .root_source_file = b.path("vendor/sqlite3.55.0/sqlite3.h"),
        .target = target,
        .optimize = optimize,
    });
    // sqlite3.h declares sqlite3_preupdate_* only with the build flag (#400);
    // change capture (src/change_capture.zig, #404) calls them.
    sqlite_c.defineCMacro("SQLITE_ENABLE_PREUPDATE_HOOK", null);
    _ = sqlite_c.addModule("sqlite_c");

    const sqlite_module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // Zova's SQLite translation unit: the unmodified sqlite3.c plus the
    // replication page module (src/zova_sqlite.c, #357).
    sqlite_module.addIncludePath(b.path("vendor/sqlite3.55.0"));
    sqlite_module.addCSourceFile(.{
        .file = b.path("src/zova_sqlite.c"),
        .flags = sqlite_c_flags,
    });
    if (sqlite_diagnostics) addSqliteDiagnostics(sqlite_module, b);
    const sqlite_lib = b.addLibrary(.{
        .name = "zova_sqlite",
        .linkage = .static,
        .root_module = sqlite_module,
    });

    const zova_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    addZovaBuildOptions(zova_module, zova_build_options);
    addSqlite(zova_module, b, sqlite_lib);

    const zova_dynamic_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    addZovaBuildOptions(zova_dynamic_module, zova_build_options);
    zova_dynamic_module.addImport("sqlite_c", b.modules.get("sqlite_c").?);
    zova_dynamic_module.addIncludePath(b.path("vendor/sqlite3.55.0"));

    const cli_module = b.createModule(.{
        .root_source_file = b.path("src/cli.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli_module.addImport("zova", zova_module);
    const cli_options = b.addOptions();
    const zova_exe_filename = std.zig.binNameAlloc(b.allocator, .{
        .root_name = "zova",
        .cpu_arch = target.result.cpu.arch,
        .os_tag = target.result.os.tag,
        .ofmt = target.result.ofmt,
        .abi = target.result.abi,
        .output_mode = .Exe,
    }) catch @panic("out of memory");
    const zova_exe_path: std.Build.LazyPath = .{ .relative = .{ .base = .install_bin, .sub_path = zova_exe_filename } };
    cli_options.addOption([]const u8, "package_version", package_version);
    cli_options.addOptionPathUntracked("source_root", b.path("."));
    cli_options.addOption([]const u8, "zig_exe", b.graph.zig_exe);
    cli_options.addOptionPathUntracked("zova_exe_path", zova_exe_path);
    cli_module.addOptions("cli_options", cli_options);

    var dynamic_extension_fixture: ?*std.Build.Step.Compile = null;
    const package_fixtures = b.step("plugin-package-fixtures", "Install portable C/C++ fixtures and C/Zig author examples");
    const plugin_fixture_options = b.addOptions();
    for ([_][]const u8{ "c", "cpp", "upgrade", "services_c", "services_cpp", "compatibility_c", "compatibility_cpp", "compatibility_upgrade", "recovery_c", "recovery_cpp" }) |language| {
        const option_name = b.fmt("plugin_{s}_fixture", .{language});
        if (supports_dynamic_extension_fixture) {
            const fixture = b.addLibrary(.{
                .name = b.fmt("plugin_{s}_fixture", .{language}),
                .linkage = .dynamic,
                .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
            });
            fixture.root_module.addIncludePath(b.path("include"));
            fixture.root_module.addCSourceFile(.{
                .file = b.path(if (std.mem.endsWith(u8, language, "cpp")) "tests/plugin_fixture.cpp" else "tests/plugin_fixture.c"),
                .flags = if (std.mem.eql(u8, language, "recovery_cpp")) &.{ "-std=c++17", "-DZOVA_RECOVERY_FIXTURE" } else if (std.mem.eql(u8, language, "recovery_c")) &.{ "-std=c11", "-DZOVA_RECOVERY_FIXTURE" } else if (std.mem.eql(u8, language, "compatibility_cpp")) &.{ "-std=c++17", "-DZOVA_COMPATIBILITY_FIXTURE" } else if (std.mem.eql(u8, language, "compatibility_c")) &.{ "-std=c11", "-DZOVA_COMPATIBILITY_FIXTURE" } else if (std.mem.eql(u8, language, "compatibility_upgrade")) &.{ "-std=c11", "-DZOVA_COMPATIBILITY_FIXTURE", "-DZOVA_UPGRADE_FIXTURE" } else if (std.mem.eql(u8, language, "services_cpp")) &.{ "-std=c++17", "-DZOVA_SERVICES_FIXTURE" } else if (std.mem.eql(u8, language, "services_c")) &.{ "-std=c11", "-DZOVA_SERVICES_FIXTURE" } else if (std.mem.eql(u8, language, "cpp")) &.{"-std=c++17"} else if (std.mem.eql(u8, language, "upgrade")) &.{ "-std=c11", "-DZOVA_UPGRADE_FIXTURE" } else &.{"-std=c11"},
            });
            plugin_fixture_options.addOptionPath(option_name, fixture.getEmittedBin());
            if (std.mem.eql(u8, language, "recovery_c")) package_fixtures.dependOn(&b.addInstallArtifact(fixture, .{}).step);
        } else {
            plugin_fixture_options.addOption([]const u8, option_name, "");
        }
    }
    if (supports_dynamic_extension_fixture) {
        const dependency = b.addLibrary(.{
            .name = "plugin_package_dependency",
            .linkage = .dynamic,
            .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .link_libcpp = true }),
        });
        dependency.root_module.addIncludePath(b.path("include"));
        dependency.root_module.addCSourceFile(.{ .file = b.path("tests/plugin_package_dependency.cpp"), .flags = &.{"-std=c++17"} });
        if (target.result.os.tag == .macos) dependency.install_name = "@rpath/libplugin_package_dependency.dylib";
        const fixture = b.addLibrary(.{
            .name = "plugin_package_cpp",
            .linkage = .dynamic,
            .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
        });
        fixture.root_module.addIncludePath(b.path("include"));
        fixture.root_module.addCSourceFile(.{ .file = b.path("tests/plugin_fixture.cpp"), .flags = &.{ "-std=c++17", "-DZOVA_RECOVERY_FIXTURE", "-DZOVA_PACKAGE_DEPENDENCY" } });
        if (target.result.os.tag == .windows) {
            fixture.root_module.linkLibrary(dependency);
        } else {
            // linkLibrary adds a build-tree rpath on these platforms. Link the
            // shared object directly so only the bundle-relative path is used.
            fixture.root_module.addObjectFile(dependency.getEmittedBin());
        }
        // Installed fixtures must resolve only their packaged dependency, not
        // Zig's build-cache path (which would conceal missing-package failures).
        fixture.each_lib_rpath = false;
        if (target.result.os.tag == .macos) fixture.root_module.addRPathSpecial("@loader_path") else if (target.result.os.tag == .linux) fixture.root_module.addRPathSpecial("$ORIGIN");
        package_fixtures.dependOn(&b.addInstallArtifact(dependency, .{}).step);
        package_fixtures.dependOn(&b.addInstallArtifact(fixture, .{}).step);
        const incompatible = b.addLibrary(.{
            .name = "plugin_package_incompatible",
            .linkage = .dynamic,
            .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
        });
        incompatible.root_module.addIncludePath(b.path("include"));
        incompatible.root_module.addCSourceFile(.{ .file = b.path("tests/plugin_fixture.c"), .flags = &.{ "-std=c11", "-DZOVA_RECOVERY_FIXTURE", "-DZOVA_PACKAGE_INCOMPATIBLE" } });
        package_fixtures.dependOn(&b.addInstallArtifact(incompatible, .{}).step);
    }
    if (supports_dynamic_extension_fixture) {
        const author_module = b.createModule(.{ .root_source_file = b.path("src/extension_plugin_api.zig"), .target = target, .optimize = optimize });
        const fixture_module = b.createModule(.{ .root_source_file = b.path("examples/plugin_query.zig"), .target = target, .optimize = optimize, .link_libc = true });
        fixture_module.addImport("zova_plugin", author_module);
        const fixture = b.addLibrary(.{ .name = "plugin_zig_fixture", .linkage = .dynamic, .root_module = fixture_module });
        plugin_fixture_options.addOptionPath("plugin_zig_fixture", fixture.getEmittedBin());
        package_fixtures.dependOn(&b.addInstallArtifact(fixture, .{}).step);
        const c_author = b.addLibrary(.{
            .name = "plugin_author_c",
            .linkage = .dynamic,
            .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
        });
        c_author.root_module.addIncludePath(b.path("include"));
        c_author.root_module.addCSourceFile(.{ .file = b.path("examples/plugin_query.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
        package_fixtures.dependOn(&b.addInstallArtifact(c_author, .{}).step);
    } else {
        plugin_fixture_options.addOption([]const u8, "plugin_zig_fixture", "");
    }
    if (supports_dynamic_extension_fixture and target.result.os.tag == .windows) {
        // A dependency DLL with an unqualified import name plus a dedicated
        // plugin fixture that imports it. Tests exercise that LoadLibraryExW
        // resolves the dependency from the bundle directory (never from the
        // process current directory) with the restricted search flags. Only
        // this fixture is dependency-aware; ordinary fixtures stay unchanged.
        const dependency = b.addLibrary(.{
            .name = "plugin_dependency_fixture",
            .linkage = .dynamic,
            .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
        });
        dependency.root_module.addIncludePath(b.path("include"));
        dependency.root_module.addCSourceFile(.{
            .file = b.path("tests/plugin_dependency_fixture.c"),
            .flags = &.{"-std=c11"},
        });

        // A same-named DLL whose marker fails, for the process-current-directory
        // conflict case: if the restricted search ever picked it, the plugin
        // hooks would refuse to run and the test would fail.
        const rogue_dependency = b.addLibrary(.{
            .name = "plugin_rogue_dependency_fixture",
            .linkage = .dynamic,
            .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
        });
        rogue_dependency.root_module.addIncludePath(b.path("include"));
        rogue_dependency.root_module.addCSourceFile(.{
            .file = b.path("tests/plugin_dependency_fixture.c"),
            .flags = &.{ "-std=c11", "-DZOVA_ROGUE_DEPENDENCY_FIXTURE" },
        });

        const fixture = b.addLibrary(.{
            .name = "plugin_with_dependency_fixture",
            .linkage = .dynamic,
            .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
        });
        fixture.root_module.addIncludePath(b.path("include"));
        fixture.root_module.addCSourceFile(.{
            .file = b.path("tests/plugin_with_dependency_fixture.c"),
            .flags = &.{"-std=c11"},
        });
        fixture.root_module.linkLibrary(dependency);
        plugin_fixture_options.addOptionPath("plugin_dependency_fixture", dependency.getEmittedBin());
        plugin_fixture_options.addOptionPath("plugin_rogue_dependency_fixture", rogue_dependency.getEmittedBin());
        plugin_fixture_options.addOptionPath("plugin_with_dependency_fixture", fixture.getEmittedBin());
    } else {
        plugin_fixture_options.addOption([]const u8, "plugin_dependency_fixture", "");
        plugin_fixture_options.addOption([]const u8, "plugin_rogue_dependency_fixture", "");
        plugin_fixture_options.addOption([]const u8, "plugin_with_dependency_fixture", "");
    }
    if (supports_native_dynamic_extension_fixture) {
        const fixture = b.addLibrary(.{
            .name = "zova_dyn_test",
            .linkage = .dynamic,
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/dynamic_extension_fixture.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        fixture.root_module.addImport("zova", zova_dynamic_module);
        fixture.linker_allow_shlib_undefined = true;
        fixture.root_module.link_libc = true;
        dynamic_extension_fixture = fixture;
        cli_options.addOptionPath("dynamic_extension_library_path", fixture.getEmittedBin());
    } else {
        cli_options.addOption([]const u8, "dynamic_extension_library_path", "");
    }

    const exe = b.addExecutable(.{
        .name = "zova",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.addImport("cli", cli_module);
    exe.rdynamic = true;

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addArg("--version");

    const run_step = b.step("run", "Run Zova");
    run_step.dependOn(&run_cmd.step);

    const storage_benchmark = b.addExecutable(.{
        .name = "zova_storage_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/storage_format.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    storage_benchmark.root_module.addImport("zova", zova_module);
    const storage_benchmark_cmd = b.addRunArtifact(storage_benchmark);
    _ = storage_benchmark_cmd.addOutputFileArg("storage-format-benchmark.zova");
    storage_benchmark_cmd.has_side_effects = true;
    storage_benchmark_cmd.addPassthruArgs();
    const storage_benchmark_step = b.step("bench-storage", "Run deterministic graph/vector storage benchmark");
    storage_benchmark_step.dependOn(&storage_benchmark_cmd.step);

    const resolution_scope_100_benchmark = b.addExecutable(.{
        .name = "zova_resolution_scope_100_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/resolution_scope_100.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    resolution_scope_100_benchmark.root_module.addImport("zova", zova_module);
    resolution_scope_100_benchmark.root_module.addIncludePath(b.path("vendor/sqlite3.55.0"));
    resolution_scope_100_benchmark.root_module.linkLibrary(sqlite_lib);
    const install_resolution_scope_100 = b.addInstallArtifact(resolution_scope_100_benchmark, .{});
    b.step("build-resolution-scope-100", "Build bounded issue-100 scope audit benchmark").dependOn(&install_resolution_scope_100.step);

    const object_benchmark = b.addExecutable(.{
        .name = "zova_object_storage_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/object_storage.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const object_benchmark_module = b.createModule(.{
        .root_source_file = b.path("src/object.zig"),
        .target = target,
        .optimize = optimize,
    });
    object_benchmark.root_module.addImport("object_impl", object_benchmark_module);
    object_benchmark_module.addImport("sqlite_c", b.modules.get("sqlite_c").?);
    object_benchmark.root_module.addImport("version_impl", b.createModule(.{
        .root_source_file = b.path("src/version.zig"),
        .target = target,
        .optimize = optimize,
    }));
    object_benchmark.root_module.addIncludePath(b.path("vendor/sqlite3.55.0"));
    object_benchmark.root_module.linkLibrary(sqlite_lib);
    const object_benchmark_cmd = b.addRunArtifact(object_benchmark);
    object_benchmark_cmd.addPassthruArgs();
    const object_benchmark_step = b.step("bench-objects", "Run FastCDC object storage benchmark");
    object_benchmark_step.dependOn(&object_benchmark_cmd.step);

    const ingestion_benchmark = b.addExecutable(.{
        .name = "zova_object_ingestion_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/object_ingestion.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    ingestion_benchmark.root_module.addImport("object_impl", object_benchmark.root_module.import_table.get("object_impl").?);
    ingestion_benchmark.root_module.addIncludePath(b.path("vendor/sqlite3.55.0"));
    ingestion_benchmark.root_module.linkLibrary(sqlite_lib);
    const install_ingestion = b.addInstallArtifact(ingestion_benchmark, .{});
    b.step("build-object-ingestion", "Build bounded object ingestion benchmark").dependOn(&install_ingestion.step);

    const ingestion_93_benchmark = b.addExecutable(.{
        .name = "zova_object_ingestion_93_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/object_ingestion_93.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    ingestion_93_benchmark.root_module.addImport("object_impl", object_benchmark.root_module.import_table.get("object_impl").?);
    ingestion_93_benchmark.root_module.addIncludePath(b.path("vendor/sqlite3.55.0"));
    ingestion_93_benchmark.root_module.linkLibrary(sqlite_lib);
    const install_ingestion_93 = b.addInstallArtifact(ingestion_93_benchmark, .{});
    b.step("build-object-ingestion-93", "Build bounded issue-93 object ingestion benchmark").dependOn(&install_ingestion_93.step);

    const object_writer_196_benchmark = b.addExecutable(.{
        .name = "zova_object_writer_196_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/object_writer_196.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    object_writer_196_benchmark.root_module.addImport("object_impl", object_benchmark.root_module.import_table.get("object_impl").?);
    object_writer_196_benchmark.root_module.addIncludePath(b.path("vendor/sqlite3.55.0"));
    object_writer_196_benchmark.root_module.linkLibrary(sqlite_lib);
    const install_object_writer_196 = b.addInstallArtifact(object_writer_196_benchmark, .{});
    b.step("build-object-writer-196", "Build bounded issue-196 object writer ingest benchmark").dependOn(&install_object_writer_196.step);

    const object_compression_227_benchmark = b.addExecutable(.{
        .name = "zova_object_compression_227_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/object_compression_227.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    object_compression_227_benchmark.root_module.addImport("object_impl", object_benchmark.root_module.import_table.get("object_impl").?);
    object_compression_227_benchmark.root_module.addIncludePath(b.path("vendor/sqlite3.55.0"));
    object_compression_227_benchmark.root_module.linkLibrary(sqlite_lib);
    const install_object_compression_227 = b.addInstallArtifact(object_compression_227_benchmark, .{});
    b.step("build-object-compression-227", "Build bounded issue-227 object compression ingest and read benchmark").dependOn(&install_object_compression_227.step);

    const object_delete_195_benchmark = b.addExecutable(.{
        .name = "zova_object_delete_195_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/object_delete_195.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    object_delete_195_benchmark.root_module.addImport("object_impl", object_benchmark.root_module.import_table.get("object_impl").?);
    object_delete_195_benchmark.root_module.addIncludePath(b.path("vendor/sqlite3.55.0"));
    object_delete_195_benchmark.root_module.linkLibrary(sqlite_lib);
    const install_object_delete_195 = b.addInstallArtifact(object_delete_195_benchmark, .{});
    b.step("build-object-delete-195", "Build bounded issue-195/197 object delete and reclaim benchmark").dependOn(&install_object_delete_195.step);

    const object_seekable_reader_193_benchmark = b.addExecutable(.{
        .name = "zova_object_seekable_reader_193_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/object_seekable_reader_193.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    object_seekable_reader_193_benchmark.root_module.addImport("object_impl", object_benchmark.root_module.import_table.get("object_impl").?);
    object_seekable_reader_193_benchmark.root_module.addIncludePath(b.path("vendor/sqlite3.55.0"));
    object_seekable_reader_193_benchmark.root_module.linkLibrary(sqlite_lib);
    const install_object_seekable_reader_193 = b.addInstallArtifact(object_seekable_reader_193_benchmark, .{});
    b.step("build-object-seekable-reader-193", "Build bounded issue-193 seekable object reader benchmark").dependOn(&install_object_seekable_reader_193.step);

    const vector_norms_94_benchmark = b.addExecutable(.{
        .name = "zova_vector_norms_94_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/vector_norms_94.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    vector_norms_94_benchmark.root_module.addImport("zova", zova_module);
    const install_vector_norms_94 = b.addInstallArtifact(vector_norms_94_benchmark, .{});
    b.step("build-vector-norms-94", "Build bounded issue-94 vector put-many benchmark").dependOn(&install_vector_norms_94.step);

    const verify_memory_194_benchmark = b.addExecutable(.{
        .name = "zova_verify_memory_194_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/verify_memory_194.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    verify_memory_194_benchmark.root_module.addImport("zova", zova_module);
    const install_verify_memory_194 = b.addInstallArtifact(verify_memory_194_benchmark, .{});
    b.step("build-verify-memory-194", "Build bounded issue-194 copy-verification peak-memory probe").dependOn(&install_verify_memory_194.step);

    const graph_index_ddl_95_benchmark = b.addExecutable(.{
        .name = "zova_graph_index_ddl_95_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/graph_index_ddl_95.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    graph_index_ddl_95_benchmark.root_module.addImport("zova", zova_module);
    graph_index_ddl_95_benchmark.root_module.addIncludePath(b.path("vendor/sqlite3.55.0"));
    graph_index_ddl_95_benchmark.root_module.linkLibrary(sqlite_lib);
    const install_graph_index_ddl_95 = b.addInstallArtifact(graph_index_ddl_95_benchmark, .{});
    b.step("build-graph-index-ddl-95", "Build bounded issue-95 graph batch index benchmark").dependOn(&install_graph_index_ddl_95.step);

    const graph_walk_scratch_99_benchmark = b.addExecutable(.{
        .name = "zova_graph_walk_scratch_99_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/graph_walk_scratch_99.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    graph_walk_scratch_99_benchmark.root_module.addImport("zova", zova_module);
    graph_walk_scratch_99_benchmark.root_module.addIncludePath(b.path("vendor/sqlite3.55.0"));
    graph_walk_scratch_99_benchmark.root_module.linkLibrary(sqlite_lib);
    const install_graph_walk_scratch_99 = b.addInstallArtifact(graph_walk_scratch_99_benchmark, .{});
    b.step("build-graph-walk-scratch-99", "Build bounded issue-99 graph walk scratch benchmark").dependOn(&install_graph_walk_scratch_99.step);

    const statement_reuse_98_benchmark = b.addExecutable(.{
        .name = "zova_statement_reuse_98_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/statement_reuse_98.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    statement_reuse_98_benchmark.root_module.addImport("zova", zova_module);
    statement_reuse_98_benchmark.root_module.addIncludePath(b.path("vendor/sqlite3.55.0"));
    statement_reuse_98_benchmark.root_module.linkLibrary(sqlite_lib);
    const install_statement_reuse_98 = b.addInstallArtifact(statement_reuse_98_benchmark, .{});
    b.step("build-statement-reuse-98", "Build bounded issue-98 statement reuse benchmark").dependOn(&install_statement_reuse_98.step);

    const kv_benchmark = b.addExecutable(.{
        .name = "zova_kv_calls_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/kv_calls.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    kv_benchmark.root_module.addImport("zova", zova_module);
    const install_kv_benchmark = b.addInstallArtifact(kv_benchmark, .{});
    b.step("build-kv-calls", "Build bounded single-call KV benchmark").dependOn(&install_kv_benchmark.step);

    const read_scope_benchmark = b.addExecutable(.{
        .name = "zova_read_scope_259_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/read_scope_259.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    read_scope_benchmark.root_module.addImport("zova", zova_module);
    const install_read_scope_benchmark = b.addInstallArtifact(read_scope_benchmark, .{});
    b.step("build-read-scope-259", "Build bounded issue-259 read-scope benchmark").dependOn(&install_read_scope_benchmark.step);

    // Issue #303: commit cost. scripts/bench-commit-modes.sh runs it.
    const commit_modes_benchmark = b.addExecutable(.{
        .name = "zova_commit_modes_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/commit_modes.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    commit_modes_benchmark.root_module.addImport("zova", zova_module);
    const install_commit_modes = b.addInstallArtifact(commit_modes_benchmark, .{});
    b.step("build-commit-modes", "Build the issue-303 commit cost benchmark").dependOn(&install_commit_modes.step);

    // Issue #265: multi-handle stress programs and the reader-scaling
    // benchmark. scripts/stress-multi-handle.sh builds and runs all three.
    const stress_step = b.step("build-stress-265", "Build the issue-265 multi-handle stress programs and reader-scaling benchmark");
    inline for (.{
        .{ "zova-stress-threads", "tests/stress_threads.zig" },
        .{ "zova-stress-process-driver", "tests/stress_process_driver.zig" },
        .{ "zova_reader_scaling_265_benchmark", "bench/reader_scaling_265.zig" },
    }) |program| {
        const stress_exe = b.addExecutable(.{
            .name = program[0],
            .root_module = b.createModule(.{
                .root_source_file = b.path(program[1]),
                .target = target,
                .optimize = optimize,
            }),
        });
        stress_exe.root_module.addImport("zova", zova_module);
        stress_step.dependOn(&b.addInstallArtifact(stress_exe, .{}).step);
    }

    const float_benchmark = b.addExecutable(.{
        .name = "zova_float_search_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/float_search.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    float_benchmark.root_module.addImport("zova", zova_module);
    const install_float_benchmark = b.addInstallArtifact(float_benchmark, .{});
    b.step("build-float-search", "Build bounded floating-point search benchmark").dependOn(&install_float_benchmark.step);

    const walk_benchmark = b.addExecutable(.{
        .name = "zova_walk_keys_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/walk_keys.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const walk_module = b.createModule(.{
        .root_source_file = b.path("src/zova.zig"),
        .target = target,
        .optimize = optimize,
    });
    addZovaBuildOptions(walk_module, zova_build_options);
    addSqlite(walk_module, b, sqlite_lib);
    walk_benchmark.root_module.addImport("zova", walk_module);
    const install_walk_benchmark = b.addInstallArtifact(walk_benchmark, .{});
    b.step("build-walk-keys", "Build bounded traversal benchmark").dependOn(&install_walk_benchmark.step);

    const keyed_reads_benchmark = b.addExecutable(.{
        .name = "zova_keyed_reads_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/keyed_reads.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    keyed_reads_benchmark.root_module.addImport("zova", zova_module);
    keyed_reads_benchmark.root_module.addImport("resource_c", b.addTranslateC(.{
        .root_source_file = b.path("bench/resource_headers.h"),
        .target = target,
        .optimize = optimize,
    }).createModule());
    const install_keyed_reads = b.addInstallArtifact(keyed_reads_benchmark, .{});
    b.step("build-keyed-reads", "Build bounded keyed-read experiment").dependOn(&install_keyed_reads.step);

    const graph_keyed_benchmark = b.addExecutable(.{
        .name = "zova_graph_keyed_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/graph_keyed.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    graph_keyed_benchmark.root_module.addImport("zova", zova_module);
    const graph_keyed_benchmark_cmd = b.addRunArtifact(graph_keyed_benchmark);
    graph_keyed_benchmark_cmd.addPassthruArgs();
    const graph_keyed_benchmark_step = b.step("bench-graph-keyed", "Compare current and opaque-key graph batches");
    graph_keyed_benchmark_step.dependOn(&graph_keyed_benchmark_cmd.step);

    const graph_keyed_lookup_benchmark = b.addExecutable(.{
        .name = "zova_graph_keyed_lookup_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/graph_keyed_lookup.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    graph_keyed_lookup_benchmark.root_module.addImport("zova", zova_module);
    const graph_keyed_lookup_benchmark_cmd = b.addRunArtifact(graph_keyed_lookup_benchmark);
    graph_keyed_lookup_benchmark_cmd.addPassthruArgs();
    const graph_keyed_lookup_benchmark_step = b.step("bench-graph-keyed-lookup", "Benchmark small keyed graph puts into a large graph");
    graph_keyed_lookup_benchmark_step.dependOn(&graph_keyed_lookup_benchmark_cmd.step);

    const graph_fresh_benchmark = b.addExecutable(.{
        .name = "zova_graph_fresh_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/graph_fresh.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    graph_fresh_benchmark.root_module.addImport("zova", zova_module);
    const graph_fresh_benchmark_cmd = b.addRunArtifact(graph_fresh_benchmark);
    graph_fresh_benchmark_cmd.addPassthruArgs();
    const graph_fresh_benchmark_step = b.step("bench-graph-fresh", "Compare incremental and fresh graph publication at Deno scale");
    graph_fresh_benchmark_step.dependOn(&graph_fresh_benchmark_cmd.step);

    const graph_borrowed_bindings_benchmark = b.addExecutable(.{
        .name = "zova_graph_borrowed_bindings_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/graph_borrowed_bindings.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    graph_borrowed_bindings_benchmark.root_module.addImport("zova", zova_module);
    const install_graph_borrowed_bindings = b.addInstallArtifact(graph_borrowed_bindings_benchmark, .{});
    b.step("build-graph-borrowed-bindings", "Build borrowed graph-binding benchmark").dependOn(&install_graph_borrowed_bindings.step);

    const notifications_benchmark = b.addExecutable(.{
        .name = "zova_notifications_benchmark",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/notifications.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    notifications_benchmark.root_module.addImport("zova", zova_module);
    const install_notifications_benchmark = b.addInstallArtifact(notifications_benchmark, .{});
    b.step("build-notifications", "Build notification benchmark without running it").dependOn(&install_notifications_benchmark.step);
    const notifications_benchmark_cmd = b.addRunArtifact(notifications_benchmark);
    notifications_benchmark_cmd.addPassthruArgs();
    const notifications_benchmark_step = b.step("bench-notifications", "Run deterministic transaction-aware notification throughput benchmark");
    notifications_benchmark_step.dependOn(&notifications_benchmark_cmd.step);

    const ablation_api_module = b.createModule(.{
        .root_source_file = b.path("src/c_api_internal.zig"),
        .target = target,
        .optimize = optimize,
    });
    addZovaBuildOptions(ablation_api_module, zova_build_options);
    addSqlite(ablation_api_module, b, sqlite_lib);
    const fresh_ablation_benchmark = b.addExecutable(.{
        .name = "zova_fresh_build_ablation",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/fresh_build_ablation.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    fresh_ablation_benchmark.root_module.addImport("zova_c", ablation_api_module);
    const fresh_ablation_cmd = b.addRunArtifact(fresh_ablation_benchmark);
    fresh_ablation_cmd.addPassthruArgs();
    const fresh_ablation_step = b.step("bench-fresh-ablation", "Run cumulative graph, metadata, FTS, and vector fresh-build ablations");
    fresh_ablation_step.dependOn(&fresh_ablation_cmd.step);

    const maintenance_benchmark = b.addExecutable(.{
        .name = "zova_vector_maintenance_benchmark",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/vector_maintenance_benchmark.zig"), .target = target, .optimize = optimize }),
    });
    addZovaBuildOptions(maintenance_benchmark.root_module, zova_build_options);
    addSqlite(maintenance_benchmark.root_module, b, sqlite_lib);
    const maintenance_cmd = b.addRunArtifact(maintenance_benchmark);
    maintenance_cmd.addPassthruArgs();
    b.step("bench-vector-maintenance", "Run bounded transactional vector-journal and reconciliation measurements").dependOn(&maintenance_cmd.step);

    const change_capture_benchmark = b.addExecutable(.{
        .name = "zova_change_capture_benchmark",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/change_capture_benchmark.zig"), .target = target, .optimize = optimize }),
    });
    addZovaBuildOptions(change_capture_benchmark.root_module, zova_build_options);
    addSqlite(change_capture_benchmark.root_module, b, sqlite_lib);
    const change_capture_cmd = b.addRunArtifact(change_capture_benchmark);
    change_capture_cmd.addPassthruArgs();
    b.step("bench-change-capture", "Run bounded change-capture overhead measurements (#404 G2/G3)").dependOn(&change_capture_cmd.step);

    const online_index_benchmark = b.addExecutable(.{
        .name = "zova_online_index_benchmark",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/online_index_benchmark.zig"), .target = target, .optimize = optimize }),
    });
    addZovaBuildOptions(online_index_benchmark.root_module, zova_build_options);
    addSqlite(online_index_benchmark.root_module, b, sqlite_lib);
    const online_index_cmd = b.addRunArtifact(online_index_benchmark);
    online_index_cmd.addPassthruArgs();
    b.step("bench-online-index", "Run bounded online index build measurements (#412 G4)").dependOn(&online_index_cmd.step);

    const replicated_prepare_benchmark = b.addExecutable(.{
        .name = "zova_replicated_prepare_benchmark",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/replicated_prepare_benchmark.zig"), .target = target, .optimize = optimize }),
    });
    addZovaBuildOptions(replicated_prepare_benchmark.root_module, zova_build_options);
    addSqlite(replicated_prepare_benchmark.root_module, b, sqlite_lib);
    const replicated_prepare_cmd = b.addRunArtifact(replicated_prepare_benchmark);
    replicated_prepare_cmd.addPassthruArgs();
    b.step("bench-replicated-prepare", "Run bounded G10 measurements of prepares on a replication source (#411, #418)").dependOn(&replicated_prepare_cmd.step);

    // 2.0 decision 2: statement-journal spill thresholds.
    // scripts/bench-stmt-journal.sh runs it.
    const stmt_journal_benchmark = b.addExecutable(.{
        .name = "zova_stmt_journal_benchmark",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/stmt_journal_benchmark.zig"), .target = target, .optimize = optimize }),
    });
    addZovaBuildOptions(stmt_journal_benchmark.root_module, zova_build_options);
    addSqlite(stmt_journal_benchmark.root_module, b, sqlite_lib);
    const install_stmt_journal = b.addInstallArtifact(stmt_journal_benchmark, .{});
    b.step("build-stmt-journal", "Build the statement-journal spill benchmark (2.0 decision 2)").dependOn(&install_stmt_journal.step);

    const storage_compat_check = b.addExecutable(.{
        .name = "zova_storage_compat_check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/storage_compat_check.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    addZovaBuildOptions(storage_compat_check.root_module, zova_build_options);
    addSqlite(storage_compat_check.root_module, b, sqlite_lib);
    const storage_compat_check_cmd = b.addRunArtifact(storage_compat_check);
    const storage_compat_check_step = b.step("check-storage-compat", "Verify the storage compatibility policy against the retained fixtures");
    storage_compat_check_step.dependOn(&storage_compat_check_cmd.step);

    const test_step = b.step("test", "Run all tests");
    const capabilities = b.addExecutable(.{
        .name = "sqlite-capabilities",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    addSqlite(capabilities.root_module, b, sqlite_lib);
    capabilities.root_module.addCSourceFile(.{ .file = b.path("tests/sqlite_capabilities.c"), .flags = &.{"-std=c99"} });
    const capabilities_run = b.addRunArtifact(capabilities);
    b.step("test-sqlite-capabilities", "Verify bundled SQLite modules").dependOn(&capabilities_run.step);
    test_step.dependOn(&capabilities_run.step);
    const diagnostics = b.addExecutable(.{
        .name = "sqlite-diagnostics",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    addSqlite(diagnostics.root_module, b, sqlite_lib);
    diagnostics.root_module.addCSourceFile(.{
        .file = b.path("tests/sqlite_diagnostics.c"),
        .flags = if (sqlite_invariants) &.{ "-std=c99", "-DZOVA_SQLITE_DIAGNOSTICS", "-DZOVA_SQLITE_INVARIANTS" } else if (sqlite_diagnostics) &.{ "-std=c99", "-DZOVA_SQLITE_DIAGNOSTICS" } else &.{"-std=c99"},
    });
    const diagnostics_run = b.addRunArtifact(diagnostics);
    b.step("test-sqlite-diagnostics", "Verify SQLite diagnostics or their production exclusion").dependOn(&diagnostics_run.step);
    test_step.dependOn(&diagnostics_run.step);
    const page_apply = b.addExecutable(.{
        .name = "sqlite-page-apply",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    addSqlite(page_apply.root_module, b, sqlite_lib);
    page_apply.root_module.addIncludePath(b.path("src"));
    page_apply.root_module.addCSourceFile(.{
        .file = b.path("tests/sqlite_page_apply.c"),
        .flags = if (sqlite_invariants) &.{ "-std=c99", "-DZOVA_SQLITE_INVARIANTS" } else &.{"-std=c99"},
    });
    const page_apply_run = b.addRunArtifact(page_apply);
    const page_apply_step = b.step("test-sqlite-page-apply", "Qualify the SQLite translation unit's page module (#357) and rollback (#837)");
    page_apply_step.dependOn(&page_apply_run.step);
    test_step.dependOn(&page_apply_run.step);
    const sqlite_rollback = b.addExecutable(.{
        .name = "sqlite-rollback",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    addSqlite(sqlite_rollback.root_module, b, sqlite_lib);
    sqlite_rollback.root_module.addIncludePath(b.path("src"));
    sqlite_rollback.root_module.addCSourceFile(.{ .file = b.path("tests/sqlite_rollback.c"), .flags = &.{"-std=c99"} });
    const sqlite_rollback_run = b.addRunArtifact(sqlite_rollback);
    b.step("test-sqlite-rollback", "Compare the SQLite translation unit's rollback with ROLLBACK (#837)").dependOn(&sqlite_rollback_run.step);
    page_apply_step.dependOn(&sqlite_rollback_run.step);
    test_step.dependOn(&sqlite_rollback_run.step);
    const resolution_scope_100_test_step = addZigTestSuite(
        b,
        "test-resolution-scope-100",
        "Run issue-100 scope audit tests",
        "src/test_resolution_scope_100_root.zig",
        &.{ "resolution_scope_100_tests", "resolution_scope_100.test." },
        target,
        optimize,
        zova_build_options,
        plugin_fixture_options,
        sqlite_lib,
    );
    const core_test_step = addZigTestSuite(
        b,
        "test-core",
        "Run core database and public API tests",
        "src/root.zig",
        &.{},
        target,
        optimize,
        zova_build_options,
        plugin_fixture_options,
        sqlite_lib,
    );
    const object_test_step = addZigTestSuite(
        b,
        "test-objects",
        "Run object storage tests",
        "src/test_objects_root.zig",
        &.{ "object_tests", "object.test.", "object_sha256", "object_lz4" },
        target,
        optimize,
        zova_build_options,
        plugin_fixture_options,
        sqlite_lib,
    );
    const vector_test_step = addZigTestSuite(
        b,
        "test-vectors",
        "Run vector storage and SQL tests",
        "src/test_vectors_root.zig",
        &.{ "vector_tests", "vector_sql_tests", "vector_maintenance_tests", "vector.test." },
        target,
        optimize,
        zova_build_options,
        plugin_fixture_options,
        sqlite_lib,
    );
    const graph_test_step = addZigTestSuite(
        b,
        "test-graphs",
        "Run graph storage and SQL tests",
        "src/test_graphs_root.zig",
        &.{ "graph_tests", "graph_sql_tests", "graph.test." },
        target,
        optimize,
        zova_build_options,
        plugin_fixture_options,
        sqlite_lib,
    );
    const sqlite_memory_test_step = addZigTestSuite(
        b,
        "test-sqlite-memory",
        "Run every kind of write with failing SQLite allocations (#837)",
        "src/test_sqlite_memory_root.zig",
        &.{ "sqlite_memory_tests", "sqlite_memory_open_writes_tests", "sqlite_memory_release_tests", "sqlite_memory_fulltext_tests", "sqlite_memory_utf16_tests" },
        target,
        optimize,
        zova_build_options,
        plugin_fixture_options,
        sqlite_lib,
    );
    test_step.dependOn(sqlite_memory_test_step);
    const kv_test_step = addZigTestSuite(
        b,
        "test-kv",
        "Run key-value storage tests",
        "src/test_kv_root.zig",
        &.{ "kv_tests", "kv.test." },
        target,
        optimize,
        zova_build_options,
        plugin_fixture_options,
        sqlite_lib,
    );
    const change_capture_test_step = addZigTestSuite(
        b,
        "test-change-capture",
        "Run change-capture and change-tracking tests",
        "src/test_change_capture_root.zig",
        &.{ "change_capture_tests", "change_capture.test.", "change_tracking_tests", "change_tracking.test.", "change_tracking_prepare_tests", "change_tracking_acc_tests", "change_tracking_acc.test.", "change_tracking_api_tests" },
        target,
        optimize,
        zova_build_options,
        plugin_fixture_options,
        sqlite_lib,
    );
    const online_index_test_step = addZigTestSuite(
        b,
        "test-online-index",
        "Run online index build tests",
        "src/test_online_index_root.zig",
        &.{ "online_index_tests", "online_index_api_tests" },
        target,
        optimize,
        zova_build_options,
        plugin_fixture_options,
        sqlite_lib,
    );
    const replication_test_step = addZigTestSuite(
        b,
        "test-replication",
        "Run replication format, identity, state file, source history, cuts, sidecar, standby, token, retention, export and protection tests",
        "src/test_replication_root.zig",
        &.{ "replication_format_tests", "database_replication_identity_tests", "replication_state_tests", "replication_source_tests", "replication_history_tests", "replication_producer_tests", "replication_sidecar_tests", "replication_map_tests", "replication_standby_tests", "replication_token_tests", "replication_prepare_source_tests", "replication_prepare_token_tests", "prepare_exposure_tests", "replication_retention_tests", "replication_export_tests", "replication_bind_tests", "replication_unbind_tests", "replication_export_prepared_tests", "replication_record_store_tests", "replication_promote_prepares_tests", "database_replication_protection_tests", "replication_node_state_tests", "replication_wal_growth_tests" },
        target,
        optimize,
        zova_build_options,
        plugin_fixture_options,
        sqlite_lib,
    );
    const statement_cache_test_step = addZigTestSuite(
        b,
        "test-statement-cache",
        "Run bounded read-statement cache tests",
        "src/test_statement_cache_root.zig",
        &.{ "statement_cache_tests", "statement_cache.test." },
        target,
        optimize,
        zova_build_options,
        plugin_fixture_options,
        sqlite_lib,
    );
    const graph_walk_scratch_test_step = addZigTestSuite(
        b,
        "test-graph-walk-scratch",
        "Run bounded graph walk scratch tests",
        "src/test_graph_walk_scratch_root.zig",
        &.{ "graph_walk_scratch_tests", "graph_walk_scratch.test." },
        target,
        optimize,
        zova_build_options,
        plugin_fixture_options,
        sqlite_lib,
    );
    const extension_test_step = addZigTestSuite(
        b,
        "test-extensions",
        "Run extension and trigram tests",
        "src/test_extensions_root.zig",
        &.{ "extension test suite", "extension_dynamic", "extension_plugin", "extension_upgrade", "trgm_tests" },
        target,
        optimize,
        zova_build_options,
        plugin_fixture_options,
        sqlite_lib,
    );
    const plugin_test_module = b.createModule(.{
        .root_source_file = b.path("src/extension_plugin_tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    addZovaBuildOptions(plugin_test_module, zova_build_options);
    plugin_test_module.addOptions("plugin_fixture_options", plugin_fixture_options);
    addSqlite(plugin_test_module, b, sqlite_lib);
    const plugin_tests = b.addTest(.{ .name = "plugin-abi", .root_module = plugin_test_module, .filters = &.{"extension_plugin"} });
    extension_test_step.dependOn(&b.addRunArtifact(plugin_tests).step);
    const migration_test_step = addZigTestSuite(
        b,
        "test-migration",
        "Run storage-format migration tests",
        "src/test_migration_root.zig",
        &.{ "migration_red_tests", "migration_tests", "migration_parity_tests", "migration_plan_tests", "progress_tests", "migration_cwal_tests", "format_16_state_fixture_tests", "migration_damaged_source_tests", "migration_app_schema_tests" },
        target,
        optimize,
        zova_build_options,
        plugin_fixture_options,
        sqlite_lib,
    );
    const c_api_test_step = addZigTestSuite(
        b,
        "test-c-api",
        "Run Zig C API tests",
        "src/c_api.zig",
        // The C API imports the whole core, whose tests test-core already runs.
        &.{"c_api"},
        target,
        optimize,
        zova_build_options,
        plugin_fixture_options,
        sqlite_lib,
    );

    const crash_module = b.createModule(.{
        .root_source_file = b.path("src/migration_crash_driver.zig"),
        .target = target,
        .optimize = optimize,
    });
    addZovaBuildOptions(crash_module, zova_build_options);
    addSqlite(crash_module, b, sqlite_lib);
    const crash_driver = b.addExecutable(.{ .name = "migration-crash-driver", .root_module = crash_module });
    const crash_tests = b.addSystemCommand(&.{ if (@import("builtin").os.tag == .windows) "python" else "python3", "scripts/test-migration-recovery.py" });
    crash_tests.addArtifactArg(crash_driver);
    migration_test_step.dependOn(&crash_tests.step);

    inline for (.{
        resolution_scope_100_test_step,
        core_test_step,
        object_test_step,
        vector_test_step,
        graph_test_step,
        kv_test_step,
        change_capture_test_step,
        online_index_test_step,
        replication_test_step,
        statement_cache_test_step,
        graph_walk_scratch_test_step,
        extension_test_step,
        migration_test_step,
        c_api_test_step,
    }) |suite_step| test_step.dependOn(suite_step);

    // CWAL tests run once without and once with the test hooks compiled in.
    const cwal_test_step = b.step("test-cwal", "Run CWAL tests");
    // The same tests in parts, which CI runs in Windows jobs of their own.
    const cwal_part_steps = [_]*std.Build.Step{
        b.step("test-cwal-1", "Run part 1 of 3 of test-cwal, without the live-membership tests"),
        b.step("test-cwal-2", "Run part 2 of 3 of test-cwal, without the live-membership tests"),
        b.step("test-cwal-3", "Run part 3 of 3 of test-cwal, without the live-membership tests"),
    };
    if (cwal_modules) |cwal| {
        for ([_]bool{ false, true }) |test_hooks| {
            const cwal_options = b.addOptions();
            cwal_options.addOption(bool, "test_hooks", test_hooks);
            powerloss.add(cwal_options);
            const module = createZigTestModule(b, "src/test_cwal_root.zig", target, optimize, zova_build_options, plugin_fixture_options, sqlite_lib);
            if (cwal.sys) |sys| module.addImport("cwal_sys", sys);
            module.addOptions("cwal_options", cwal_options);
            const name = if (test_hooks) "test-cwal-hooks" else "test-cwal";
            // With the hooks one process needs up to 17 minutes for all of
            // them, so they run in their parts, beside each other.
            if (!test_hooks) cwal_test_step.dependOn(&b.addRunArtifact(addSpawningTest(b, .{ .name = name, .root_module = module })).step);
            for (cwal_part_steps, 0..) |part_step, part| {
                const part_tests = addSpawningTest(b, .{
                    .name = b.fmt("{s}-{d}", .{ name, part + 1 }),
                    .root_module = module,
                    .filters = cwalTestPart(b, part),
                });
                const run = if (test_hooks) addHookedRun(b, part_tests) else b.addRunArtifact(part_tests);
                part_step.dependOn(&run.step);
                if (test_hooks) cwal_test_step.dependOn(&run.step);
            }
        }
        // Live membership (#295): the Zova sources with CWAL's test hooks
        // compiled in, so a child process can be killed at a membership step
        // (CWAL_KILL) or run a mutation (CWAL_MUTATE).
        const hooked_options = b.addOptions();
        hooked_options.addOption(bool, "test_hooks", true);
        powerloss.add(hooked_options);
        const membership_module = b.createModule(.{
            .root_source_file = b.path("src/test_cwal_membership_root.zig"),
            .target = target,
            .optimize = optimize,
        });
        membership_module.addOptions("zova_build_options", zova_build_options);
        if (cwal.sys) |sys| membership_module.addImport("cwal_sys", sys);
        membership_module.addOptions("cwal_options", hooked_options);
        membership_module.addOptions("plugin_fixture_options", plugin_fixture_options);
        addSqlite(membership_module, b, sqlite_lib);
        const membership_step = b.step("test-cwal-membership", "Run CWAL live-membership tests (#295) with test hooks");
        // Parts, one per CI job on Windows, where the whole suite could reach
        // a job's 60 minutes (#644).
        for ([_][]const []const u8{
            &.{ "database_cwal_membership_tests", "database_relocate_crash_tests" },
            &.{ "database_drop_lost_crash_tests", "database_copy_crash_tests", "database_failed_check_tests", "database_shared_sync_tests" },
            // What runs beside other statements, in four parts: this and the
            // next two, and part 8.
            &.{ "database_cwal_dead_commit_tests", "database_cwal_lost_writes_tests" },
            &.{ "database_kept_read_tests", "database_cwal_refused_writes_tests", "database_cwal_open_statement_tests", "database_cwal_open_statement_faults_tests" },
            &.{ "database_cwal_joined_write_tests", "database_cwal_failed_call_tests", "database_cwal_failed_cleanup_tests", "database_notifications_tests", "database_outdated_schema_tests", "database_read_set_tests", "database_schema_rule_tests", "database_cwal_savepoint_tests", "database_cwal_temp_write_tests", "database_emptied_file_tests", "database_convert_source_tests", "database_decided_hold_tests", "database_prepared_schema_tests", "database_prepare_open_query_tests", "database_cwal_rebound_store_tests", "database_moved_outcome_tests", "database_recovery_cut_tests", "database_kept_note_tests", "database_saving_a_large_table_tests" },
            // Its own part: they replace SQLite's allocator.
            &.{ "database_open_statement_random_tests", "database_failed_read_tests", "database_failed_bind_tests", "database_lost_part_tests" },
            // Its own part: it syncs millions of times.
            &.{"database_store_file_safety_tests"},
            // The other half of part 4, which reached the 60 minutes on
            // Windows as one part.
            &.{ "database_failed_raw_call_tests", "database_store_leftover_tests", "database_damaged_store_tests", "database_lost_commit_tests", "database_read_only_files_tests", "database_open_wait_tests", "database_cwal_open_writes_tests", "database_cwal_begin_beside_write_tests", "database_undone_commit_tests", "database_prepare_temp_tests", "database_failed_commit_fence_tests", "database_cwal_fair_writers_tests" },
        }, 1..) |filters, part| {
            const tests = addSpawningTest(b, .{
                .name = b.fmt("test-cwal-membership-{d}", .{part}),
                .root_module = membership_module,
                .filters = filters,
            });
            const run = addHookedRun(b, tests);
            // Parts 6 and 7 sync so often that a CI runner spends most of their
            // time on it, and what they check doesn't need it: they kill a
            // process, or make a power loss themselves. In memory where there
            // is a place for it.
            if ((part == 6 or part == 7) and b.graph.host.result.os.tag == .linux) run.setCwd(.{ .cwd_relative = "/dev/shm" });
            b.step(b.fmt("test-cwal-membership-{d}", .{part}), b.fmt("Run part {d} of test-cwal-membership", .{part})).dependOn(&run.step);
            membership_step.dependOn(&run.step);
        }
        if (crash_suites) cwal_test_step.dependOn(membership_step);

        // Replication process kills (#363, #359): the same hooked sources,
        // so a forked standby or transition can be killed at every event
        // (CWAL_CRASH_AT) or at a named point (CWAL_KILL).
        const repl_crash_module = b.createModule(.{
            .root_source_file = b.path("src/test_replication_crash_root.zig"),
            .target = target,
            .optimize = optimize,
        });
        repl_crash_module.addOptions("zova_build_options", zova_build_options);
        if (cwal.sys) |sys| repl_crash_module.addImport("cwal_sys", sys);
        repl_crash_module.addOptions("cwal_options", hooked_options);
        repl_crash_module.addOptions("plugin_fixture_options", plugin_fixture_options);
        addSqlite(repl_crash_module, b, sqlite_lib);
        const repl_crash_step = b.step("test-replication-crash", "Run replication standby and transition process-kill tests (#363, #359) with test hooks");
        if (crash_suites) replication_test_step.dependOn(repl_crash_step);
        // In parts, so that they run beside each other here and CI can
        // spread them over its jobs. One process runs its tests in turn.
        for (0..replication_crash_parts) |part| {
            const part_tests = addSpawningTest(b, .{
                .name = b.fmt("test-replication-crash-{d}", .{part + 1}),
                .root_module = repl_crash_module,
                .filters = replicationCrashPart(b, part),
            });
            const part_step = b.step(b.fmt("test-replication-crash-{d}", .{part + 1}), b.fmt("Run part {d} of {d} of test-replication-crash", .{ part + 1, replication_crash_parts }));
            const run = addHookedRun(b, part_tests);
            part_step.dependOn(&run.step);
            repl_crash_step.dependOn(&run.step);
        }

        // Prepared transactions on a replication-enabled set (#416), with
        // the test hooks.
        const replicated_prepare_module = b.createModule(.{
            .root_source_file = b.path("src/test_replicated_prepare_root.zig"),
            .target = target,
            .optimize = optimize,
            // A stalled retry prints where its error came from (#517).
            .error_tracing = true,
        });
        replicated_prepare_module.addOptions("zova_build_options", zova_build_options);
        if (cwal.sys) |sys| replicated_prepare_module.addImport("cwal_sys", sys);
        replicated_prepare_module.addOptions("cwal_options", hooked_options);
        replicated_prepare_module.addOptions("plugin_fixture_options", plugin_fixture_options);
        addSqlite(replicated_prepare_module, b, sqlite_lib);
        const replicated_prepare_tests = addSpawningTest(b, .{
            .name = "test-replicated-prepare",
            .root_module = replicated_prepare_module,
            .filters = &.{
                "replicated_prepare_base_tests",
                "replicated_prepare_reenable_tests",
                "replicated_prepare_new_store_tests",
                "replicated_prepare_process_tests",
                "replicated_prepare_remint_tests",
                // The standby tests and one source test that need the hooks.
                "replication_standby_tests promotion suite",
                "promotion: another handle is Busy",
                "#811 a standby's store file",
                "#811 an error after a missing store file",
                "replication_prepare_source_tests kills suite",
                "kills: between release and cut",
            },
        });
        const replicated_prepare_step = b.step("test-replicated-prepare", "Run prepared transactions on replication-enabled sets (#416) with test hooks");
        replicated_prepare_step.dependOn(&addHookedRun(b, replicated_prepare_tests).step);
        replication_test_step.dependOn(replicated_prepare_step);

        // Online index process kills (#417): the same hooked sources, so a
        // child process is killed at a named point (CWAL_KILL=oi-<name>).
        const oi_crash_module = b.createModule(.{
            .root_source_file = b.path("src/test_online_index_crash_root.zig"),
            .target = target,
            .optimize = optimize,
        });
        oi_crash_module.addOptions("zova_build_options", zova_build_options);
        if (cwal.sys) |sys| oi_crash_module.addImport("cwal_sys", sys);
        oi_crash_module.addOptions("cwal_options", hooked_options);
        oi_crash_module.addOptions("plugin_fixture_options", plugin_fixture_options);
        addSqlite(oi_crash_module, b, sqlite_lib);
        const oi_crash_tests = addSpawningTest(b, .{
            .name = "test-online-index-crash",
            .root_module = oi_crash_module,
            .filters = &.{"online_index_crash_tests"},
        });
        const oi_crash_step = b.step("test-online-index-crash", "Run online index build process-kill tests (#417) with test hooks");
        oi_crash_step.dependOn(&addHookedRun(b, oi_crash_tests).step);
        if (crash_suites) online_index_test_step.dependOn(oi_crash_step);

        // The process driver of prototypes/cwal/torture.py's membership
        // sections, with the same test hooks.
        const driver_module = b.createModule(.{
            .root_source_file = b.path("src/test_cwal_membership_driver.zig"),
            .target = target,
            .optimize = optimize,
        });
        driver_module.addOptions("zova_build_options", zova_build_options);
        if (cwal.sys) |sys| driver_module.addImport("cwal_sys", sys);
        driver_module.addOptions("cwal_options", hooked_options);
        driver_module.addOptions("plugin_fixture_options", plugin_fixture_options);
        addSqlite(driver_module, b, sqlite_lib);
        const driver = b.addExecutable(.{ .name = "zova-cwal-membership", .root_module = driver_module });
        const driver_step = b.step("cwal-membership-driver", "Build the CWAL membership torture driver (#295) with test hooks");
        driver_step.dependOn(&b.addInstallArtifact(driver, .{}).step);
    }
    test_step.dependOn(cwal_test_step);

    const e2e_module = b.createModule(.{
        .root_source_file = b.path("tests/e2e.zig"),
        .target = target,
        .optimize = optimize,
    });
    e2e_module.addImport("zova", zova_module);
    e2e_module.addImport("cli", cli_module);

    const e2e_tests = b.addTest(.{
        .root_module = e2e_module,
    });

    const e2e_cmd = b.addRunArtifact(e2e_tests);
    const e2e_step = b.step("e2e", "Run end-to-end tests");
    e2e_step.dependOn(&e2e_cmd.step);

    // The CLI tests that build a scaffolded extension with `zig build` take
    // most of the suite's time, so test-cli skips them and
    // test-cli-extensions runs only them. cli-test and test run both.
    const cli_extension_build_tests: []const []const u8 = &.{
        "cli experimental extension builder",
        "cli extension verify smoke",
        "cli extension build produces",
    };
    const cli_test_step = b.step("cli-test", "Run all CLI tests");
    const test_cli_step = b.step("test-cli", "Run CLI tests except the ones that build extensions");
    const test_cli_extensions_step = b.step("test-cli-extensions", "Run the CLI tests that build extensions");
    var cli_tests_module: *std.Build.Module = undefined;
    for ([_]bool{ false, true }) |extension_builds| {
        const cli_test_options = b.addOptions();
        cli_test_options.addOption(bool, "extension_builds", extension_builds);
        const module = b.createModule(.{
            .root_source_file = b.path("tests/cli.zig"),
            .target = target,
            .optimize = optimize,
        });
        module.addImport("zova", zova_module);
        module.addImport("cli", cli_module);
        module.addOptions("cli_test_options", cli_test_options);
        if (!extension_builds) cli_tests_module = module;

        // Keep the default name "test": the CLI's extension smoke check
        // recognises the test executable by it (cli/extensions.zig).
        const cli_tests = b.addTest(.{
            .root_module = module,
            .filters = if (extension_builds) cli_extension_build_tests else &.{},
        });
        cli_tests.rdynamic = true;
        const cli_tests_cmd = b.addRunArtifact(cli_tests);
        cli_tests_cmd.step.dependOn(b.getInstallStep());
        cli_test_step.dependOn(&cli_tests_cmd.step);
        (if (extension_builds) test_cli_extensions_step else test_cli_step).dependOn(&cli_tests_cmd.step);
    }
    test_step.dependOn(cli_test_step);

    // Fuzz targets are the tests named "fuzz: ..." beside code that reads
    // untrusted bytes. Their suites above already replay each corpus once;
    // `zig build fuzz --fuzz=<runs>` searches for new inputs (not on Windows).
    const fuzz_step = b.step("fuzz", "Run the fuzz targets; add --fuzz[=runs] to search for new inputs");
    for ([_][2][]const u8{
        .{ "fuzz-objects", "src/test_objects_root.zig" },
        .{ "fuzz-vectors", "src/test_vectors_root.zig" },
        .{ "fuzz-extensions", "src/test_extensions_root.zig" },
        .{ "fuzz-replication", "src/test_replication_root.zig" },
    }) |suite| {
        const fuzz_tests = b.addTest(.{
            .name = suite[0],
            .root_module = createZigTestModule(b, suite[1], target, optimize, zova_build_options, plugin_fixture_options, sqlite_lib),
            // The suite roots import each file inside a "... suite" test, so
            // those wrappers must pass the filter for the fuzz tests to exist.
            .filters = &.{ "fuzz:", " suite" },
            // The self-hosted backend emits no coverage PCs for the fuzzer.
            .use_llvm = true,
        });
        fuzz_step.dependOn(&b.addRunArtifact(fuzz_tests).step);
    }
    const cli_fuzz_tests = b.addTest(.{ .name = "fuzz-cli", .root_module = cli_tests_module, .filters = &.{"fuzz:"}, .use_llvm = true });
    cli_fuzz_tests.rdynamic = true;
    fuzz_step.dependOn(&b.addRunArtifact(cli_fuzz_tests).step);

    const c_abi_lib = b.addLibrary(.{
        .name = "zova_c",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    // System C linkers do not inject Zig's runtime into these native archives.
    // Retain the real stack-probing implementation inside the distribution.
    c_abi_lib.bundle_compiler_rt = target.result.os.tag == .linux or target.result.os.tag == .macos;
    c_abi_lib.installHeader(b.path("include/zova.h"), "zova.h");
    c_abi_lib.installHeader(b.path("include/zova_plugin.h"), "zova_plugin.h");
    addZovaBuildOptions(c_abi_lib.root_module, zova_build_options);
    addEmbeddedSqlite(c_abi_lib.root_module, b, sqlite_c_flags);
    if (sqlite_diagnostics) addSqliteDiagnostics(c_abi_lib.root_module, b);

    const install_c_abi_lib = b.addInstallArtifact(c_abi_lib, .{});

    const c_abi_step = b.step("c-abi", "Build the Zova C ABI static library");
    c_abi_step.dependOn(&install_c_abi_lib.step);

    const c_smoke_module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    c_smoke_module.addIncludePath(b.path("include"));
    c_smoke_module.addIncludePath(b.path("vendor/sqlite3.55.0"));
    c_smoke_module.addCSourceFile(.{
        .file = b.path("tests/c_abi_smoke.c"),
        .flags = &.{"-std=c99"},
    });
    c_smoke_module.linkSystemLibrary("pthread", .{});
    c_smoke_module.linkLibrary(c_abi_lib);

    const c_notifications_benchmark_module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    c_notifications_benchmark_module.addIncludePath(b.path("include"));
    c_notifications_benchmark_module.addCSourceFile(.{
        .file = b.path("bench/notifications_c.c"),
        .flags = &.{"-std=c99"},
    });
    c_notifications_benchmark_module.linkSystemLibrary("pthread", .{});
    c_notifications_benchmark_module.linkLibrary(c_abi_lib);
    const c_notifications_benchmark = b.addExecutable(.{
        .name = "zova_c_notifications_benchmark",
        .root_module = c_notifications_benchmark_module,
    });
    const c_notifications_benchmark_cmd = b.addRunArtifact(c_notifications_benchmark);
    c_notifications_benchmark_cmd.addPassthruArgs();
    const c_notifications_benchmark_step = b.step("bench-notifications-c", "Run C ABI transaction-aware notification throughput benchmark");
    c_notifications_benchmark_step.dependOn(&c_notifications_benchmark_cmd.step);

    const c_smoke = b.addExecutable(.{
        .name = "zova_c_abi_smoke",
        .root_module = c_smoke_module,
    });
    if (supports_native_dynamic_extension_fixture) c_smoke.rdynamic = true;
    const c_smoke_cmd = b.addRunArtifact(c_smoke);
    const c_abi_smoke_db_path = c_smoke_cmd.addOutputFileArg("c-abi-smoke.zova");
    c_smoke_cmd.has_side_effects = true;
    if (dynamic_extension_fixture) |fixture| {
        c_smoke_cmd.addArtifactArg(fixture);
        _ = c_smoke_cmd.addOutputDirectoryArg("c-abi-dyn-test.zovaext");
        _ = c_smoke_cmd.addOutputFileArg("c-abi-trusted-extensions.json");
    }

    const cli_info_c_abi_db_cmd = b.addRunArtifact(exe);
    cli_info_c_abi_db_cmd.step.dependOn(&c_smoke_cmd.step);
    cli_info_c_abi_db_cmd.addArg("info");
    cli_info_c_abi_db_cmd.addFileArg(c_abi_smoke_db_path);

    const cli_check_c_abi_db_cmd = b.addRunArtifact(exe);
    cli_check_c_abi_db_cmd.step.dependOn(&c_smoke_cmd.step);
    cli_check_c_abi_db_cmd.addArg("check");
    cli_check_c_abi_db_cmd.addArg("--deep");
    cli_check_c_abi_db_cmd.addFileArg(c_abi_smoke_db_path);

    const cxx_header_module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libcpp = true,
    });
    cxx_header_module.addIncludePath(b.path("include"));
    cxx_header_module.addCSourceFile(.{
        .file = b.path("tests/c_abi_header_smoke.cpp"),
        .flags = &.{"-std=c++17"},
    });
    cxx_header_module.linkLibrary(c_abi_lib);

    const cxx_header_smoke = b.addExecutable(.{
        .name = "zova_c_abi_header_smoke",
        .root_module = cxx_header_module,
    });
    const cxx_header_cmd = b.addRunArtifact(cxx_header_smoke);

    const c_abi_symbols_cmd = b.addSystemCommand(&.{
        "sh",
        "tests/check_c_abi_symbols.sh",
    });
    c_abi_symbols_cmd.addArtifactArg(c_abi_lib);

    const c_abi_test_step = b.step("c-abi-test", "Run the C ABI smoke test");
    c_abi_test_step.dependOn(&c_smoke_cmd.step);

    const c_example_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    c_example_module.addIncludePath(b.path("include"));
    c_example_module.addCSourceFile(.{ .file = b.path("examples/saving_a_large_table.c"), .flags = &.{ "-std=c99", "-Wall", "-Wextra", "-Werror" } });
    c_example_module.linkLibrary(c_abi_lib);
    const c_example_cmd = b.addRunArtifact(b.addExecutable(.{ .name = "saving_a_large_table", .root_module = c_example_module }));
    _ = c_example_cmd.addOutputFileArg("shop.zova");
    _ = c_example_cmd.addOutputFileArg("catalog.zova");
    c_example_cmd.expectStdOutMatch("products_3: product 1");
    c_abi_test_step.dependOn(&c_example_cmd.step);
    c_abi_test_step.dependOn(&cli_info_c_abi_db_cmd.step);
    c_abi_test_step.dependOn(&cli_check_c_abi_db_cmd.step);
    c_abi_test_step.dependOn(&cxx_header_cmd.step);
    c_abi_test_step.dependOn(&c_abi_symbols_cmd.step);
}

fn addZigTestSuite(
    b: *std.Build,
    name: []const u8,
    description: []const u8,
    root_source: []const u8,
    filters: []const []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    zova_build_options: *std.Build.Step.Options,
    plugin_fixture_options: *std.Build.Step.Options,
    sqlite_lib: *std.Build.Step.Compile,
) *std.Build.Step {
    const suite_step = b.step(name, description);
    const tests = addSpawningTest(b, .{
        .name = name,
        .root_module = createZigTestModule(b, root_source, target, optimize, zova_build_options, plugin_fixture_options, sqlite_lib),
        .filters = filters,
    });
    const test_cmd = b.addRunArtifact(tests);
    suite_step.dependOn(&test_cmd.step);
    return suite_step;
}

/// A test program whose tests can start it again as their child process
/// (src/test_child.zig).
fn addSpawningTest(b: *std.Build, options: std.Build.TestOptions) *std.Build.Step.Compile {
    // The runner sees the imports of the module it runs.
    options.root_module.addAnonymousImport("standard_test_runner", .{
        .root_source_file = .{ .relative = .{ .base = .zig_lib, .sub_path = "compiler/test_runner.zig" } },
    });
    var spawning = options;
    spawning.test_runner = .{ .path = b.path("src/test_child_runner.zig"), .mode = .server };
    return b.addTest(spawning);
}

/// CWAL's POSIX bindings (none on Windows) and production options, set when
/// CWAL is compiled in.
const CwalModules = struct { sys: ?*std.Build.Module, options: *std.Build.Step.Options };
var cwal_modules: ?CwalModules = null;

/// The targets CWAL is qualified on. Keep in step with `qualified` in
/// src/database/cwal_set.zig and with scripts/update-generated-c.sh.
fn cwalQualified(target: std.Target) bool {
    return switch (target.os.tag) {
        .linux, .macos => switch (target.cpu.arch) {
            .x86_64, .aarch64 => true,
            else => false,
        },
        .windows => target.cpu.arch == .x86_64,
        else => false,
    };
}

/// Zova's build options, plus CWAL's imports on a qualified target, for a
/// module that compiles the Zova sources.
fn addZovaBuildOptions(module: *std.Build.Module, zova_build_options: *std.Build.Step.Options) void {
    module.addOptions("zova_build_options", zova_build_options);
    if (cwal_modules) |cwal| {
        if (cwal.sys) |sys| module.addImport("cwal_sys", sys);
        module.addOptions("cwal_options", cwal.options);
    }
}

fn createZigTestModule(
    b: *std.Build,
    root_source: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    zova_build_options: *std.Build.Step.Options,
    plugin_fixture_options: *std.Build.Step.Options,
    sqlite_lib: *std.Build.Step.Compile,
) *std.Build.Module {
    const root_module = b.createModule(.{
        .root_source_file = b.path(root_source),
        .target = target,
        .optimize = optimize,
    });
    addZovaBuildOptions(root_module, zova_build_options);
    root_module.addOptions("plugin_fixture_options", plugin_fixture_options);
    addSqlite(root_module, b, sqlite_lib);
    return root_module;
}

fn addSqlite(
    module: *std.Build.Module,
    b: *std.Build,
    sqlite_lib: *std.Build.Step.Compile,
) void {
    module.addIncludePath(b.path("vendor/sqlite3.55.0"));
    if (module.root_source_file != null) module.addImport("sqlite_c", b.modules.get("sqlite_c").?);
    module.linkLibrary(sqlite_lib);
}

fn addSqliteDiagnostics(module: *std.Build.Module, b: *std.Build) void {
    module.addIncludePath(b.path("vendor/sqlite3.55.0"));
    module.addCSourceFile(.{ .file = b.path("src/sqlite_diagnostics.c"), .flags = &.{"-std=c99"} });
}

fn addEmbeddedSqlite(module: *std.Build.Module, b: *std.Build, sqlite_c_flags: []const []const u8) void {
    module.addImport("sqlite_c", b.modules.get("sqlite_c").?);
    module.addIncludePath(b.path("vendor/sqlite3.55.0"));
    module.addCSourceFile(.{
        .file = b.path("src/zova_sqlite.c"),
        .flags = sqlite_c_flags,
    });
    module.link_libc = true;
}

fn packageVersion(_: *std.Build) []const u8 {
    return @import("src/version.zig").package_version;
}

/// `-Dpowerloss-seeds=N -Dpowerloss-shard=i/n`: the power-loss sweeps of
/// the hooked suites run seed rounds 0 to N-1, and this build runs the
/// rounds r with r mod n = i-1 (`cwal.PowerLossRounds`). N must be a
/// multiple of n, so that every shard runs every sweep at least once.
/// `-Dpowerloss-exhaustive=N` (S1 step 7): each power loss with at most N
/// unsynced writes also runs once per outcome, 4^N at most, which the
/// shards share (`cwal.PowerLossOutcomes`).
/// `-Dpowerloss-scale=large` (S1 step 5): the sweeps' fixtures grow to 8
/// members and multi-page commits (`cwal.PowerLossRounds.large`).
const PowerLossSweep = struct {
    seeds: u32,
    shard: u32,
    shards: u32,
    exhaustive: u32,
    scale: Scale,

    const Scale = enum { small, large };

    const default: PowerLossSweep = .{ .seeds = 1, .shard = 0, .shards = 1, .exhaustive = 0, .scale = .small };

    fn init(seeds: u32, shard: []const u8, exhaustive: u32, scale: Scale) PowerLossSweep {
        const slash = std.mem.indexOfScalar(u8, shard, '/') orelse std.debug.panic("-Dpowerloss-shard={s}: expected i/n", .{shard});
        const i = std.fmt.parseInt(u32, shard[0..slash], 10) catch std.debug.panic("-Dpowerloss-shard={s}: expected i/n", .{shard});
        const n = std.fmt.parseInt(u32, shard[slash + 1 ..], 10) catch std.debug.panic("-Dpowerloss-shard={s}: expected i/n", .{shard});
        if (n == 0 or i == 0 or i > n) std.debug.panic("-Dpowerloss-shard={s}: expected 1 <= i <= n", .{shard});
        if (seeds == 0 or seeds % n != 0) std.debug.panic("-Dpowerloss-seeds={d} is not a multiple of the {d} shards", .{ seeds, n });
        if (exhaustive > 6) std.debug.panic("-Dpowerloss-exhaustive={d}: at most 6", .{exhaustive});
        return .{ .seeds = seeds, .shard = i - 1, .shards = n, .exhaustive = exhaustive, .scale = scale };
    }

    fn add(sweep: PowerLossSweep, options: *std.Build.Step.Options) void {
        options.addOption(u32, "powerloss_seeds", sweep.seeds);
        options.addOption(u32, "powerloss_shard", sweep.shard);
        options.addOption(u32, "powerloss_shards", sweep.shards);
        options.addOption(u32, "powerloss_exhaustive", sweep.exhaustive);
        options.addOption(bool, "powerloss_large", sweep.scale == .large);
    }
};

/// The run of a test built with CWAL's test hooks. With CWAL_COVER_DIR set
/// when the build is configured (scripts/crash-tag-coverage.py), it runs
/// even when an earlier run passed, so that every hooked test leaves its
/// coverage records (Gate S S1, #370).
fn addHookedRun(b: *std.Build, tests: *std.Build.Step.Compile) *std.Build.Step.Run {
    const run = b.addRunArtifact(tests);
    if (b.graph.environ_map.get("CWAL_COVER_DIR") != null) run.has_side_effects = true;
    return run;
}

/// The filters of part `part` of test-cwal (#304): the multi-writer process
/// tests, cwal_tests with its power-loss sweeps, or every other file that
/// src/test_cwal_root.zig names. The whole suite takes about 30 minutes on a
/// Windows runner, where a test's child is a new process.
fn cwalTestPart(b: *std.Build, part: usize) []const []const u8 {
    const own = [_][]const u8{ "mw_process_tests", "cwal_tests" };
    if (part < own.len) return b.allocator.dupe([]const u8, own[part..][0..1]) catch @panic("OOM");
    var filters: std.ArrayList([]const u8) = .empty;
    var imports = std.mem.splitSequence(u8, @embedFile("src/test_cwal_root.zig"), "@import(\"cwal/");
    _ = imports.next();
    while (imports.next()) |rest| {
        const name = std.mem.cutScalar(u8, rest, '.').?[0];
        for (own) |other| {
            if (std.mem.eql(u8, name, other)) break;
        } else filters.append(b.allocator, name) catch @panic("OOM");
    }
    return filters.items;
}

/// The parts of test-replication-crash: the whole suite takes about 80 minutes
/// of a Debug run, too long for one CI job (#370). On Windows each part has a
/// job of its own (#305); elsewhere two run beside each other.
const replication_crash_parts = 7;

/// The parts that also take the tests without a pin.
const replication_crash_shared_parts = 5;

/// Tests of test-replication-crash that run in a given part (1 to
/// `replication_crash_parts`) whatever their name, so that no part takes much
/// longer than the others: 11 to 15 minutes each (local Debug times per test,
/// two parts beside each other). "a recovery killed…" are two halves of what was
/// one test of 11 minutes: it took up to 29 on Windows, so each half is a part
/// of its own. The other one would make part 5 the longest, and part 2 is the
/// shortest without it. A Windows job takes one to three times as long, with
/// its build. When a part gets much longer than
/// that, pin a heavy test elsewhere or add a part: its job must end well
/// before the 60-minute limit, so that `--test-timeout` can name a test that
/// hangs.
const replication_crash_pinned = [_]struct { name: []const u8, part: usize }{
    .{ .name = "#594 unbind on an enabled set: a kill or power loss at each step of the unbind, the stream's end and the bind after it, and ENOSPC or EIO at each write, keep every returned step; the standby follows", .part = 2 },
    .{ .name = "a recovery killed at every event converges", .part = 6 },
    .{ .name = "a recovery killed twice in a row converges", .part = 7 },
};

/// The filters of part `part` (from 0) of test-replication-crash: the tests
/// in `replication_crash_pinned` in their part, and every other test by a
/// checksum of its name, so that a new test needs no entry anywhere and moves
/// no other test to another part. By its place in the file, two new tests near
/// the top once moved 136 others, and one part took twice as long (#305). Each
/// test is in exactly one part: a filter matches every test whose name
/// contains it, so the build fails if one test's filter is part of another
/// test's name, or if a pinned test is gone, listed twice or given no part.
fn replicationCrashPart(b: *std.Build, part: usize) []const []const u8 {
    const source = @embedFile("src/replication_crash_tests.zig");
    var names: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "test ")) continue;
        const name = std.mem.cutSuffix(u8, std.mem.trimEnd(u8, line, "\r"), "\" {") orelse @panic("a test of replication_crash_tests.zig has no name on its first line");
        const start = std.mem.cutPrefix(u8, name, "test \"") orelse @panic("a test of replication_crash_tests.zig has no name on its first line");
        names.append(b.allocator, start) catch @panic("OOM");
    }
    for (names.items, 0..) |name, i| {
        for (names.items, 0..) |other, j| {
            if (i != j and std.mem.indexOf(u8, other, name) != null) std.debug.panic("replication_crash_tests.zig: test \"{s}\" would also run test \"{s}\"", .{ name, other });
        }
    }
    for (replication_crash_pinned, 0..) |pin, i| {
        if (pin.part < 1 or pin.part > replication_crash_parts) std.debug.panic("replication_crash_pinned: test \"{s}\" has no part {d}", .{ pin.name, pin.part });
        for (replication_crash_pinned[0..i]) |earlier| {
            if (std.mem.eql(u8, pin.name, earlier.name)) std.debug.panic("replication_crash_pinned: test \"{s}\" is listed twice", .{pin.name});
        }
        for (names.items) |name| {
            if (std.mem.eql(u8, name, pin.name)) break;
        } else std.debug.panic("replication_crash_pinned: no test \"{s}\" in replication_crash_tests.zig", .{pin.name});
    }
    var filters: std.ArrayList([]const u8) = .empty;
    // The root's test, which brings in the file.
    filters.append(b.allocator, "replication_crash_tests suite") catch @panic("OOM");
    for (names.items) |name| {
        const pinned: ?usize = for (replication_crash_pinned) |pin| {
            if (std.mem.eql(u8, name, pin.name)) break pin.part - 1;
        } else null;
        const in_part = if (pinned) |pinned_part| pinned_part == part else std.hash.Crc32.hash(name) % replication_crash_shared_parts == part;
        if (in_part) filters.append(b.allocator, b.fmt("replication_crash_tests.test.{s}", .{name})) catch @panic("OOM");
    }
    return filters.items;
}
