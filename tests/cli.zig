const std = @import("std");
const builtin = @import("builtin");
const cli = @import("cli");
const zova = @import("zova");
/// False in test-cli, which skips the tests that build an extension with
/// `zig build`; test-cli-extensions runs only those (see build.zig).
const extension_builds = @import("cli_test_options").extension_builds;

/// Whether this build writes CWAL sets, as every native build does.
fn cwalBuild() !bool {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var db = try zova.Database.create(try testingDbPath(&buffer, tmp.sub_path[0..], "build.zova"));
    defer db.deinit();
    return db.cwal_conn != null;
}

test "cli extension rebuild is explicit and requires path and name" {
    var result = try runCli(&.{ "zova", "extension", "rebuild" });
    defer result.deinit();
    try std.testing.expect(result.code != 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "unknown extension action") == null);
    var help = try runCli(&.{ "zova", "--help" });
    defer help.deinit();
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "extension rebuild") != null);
}

test "cli extension upgrade is explicit and requires path and name" {
    var result = try runCli(&.{ "zova", "extension", "upgrade" });
    defer result.deinit();
    try std.testing.expect(result.code != 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "unknown extension action") == null);
    var help = try runCli(&.{ "zova", "--help" });
    defer help.deinit();
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "extension upgrade") != null);
}

test "cli version and help are successful" {
    var result = try runCli(&.{ "zova", "--version" });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, cli.package_version) != null);

    var help = try runCli(&.{ "zova", "--help" });
    defer help.deinit();
    try std.testing.expectEqual(@as(u8, 0), help.code);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "zova [--extension <bundle.zovaext> ...] <command>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "info <file.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "objects [--json] [--limit <n>] [--store <name>] <file.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "object [--json] [--limit <n>] [--store <name>] <file.zova> <object-id>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "chunks [--json] [--limit <n>] [--store <name>] <file.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "chunk [--json] [--limit <n>] [--store <name>] <file.zova> <chunk-id>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "vectors [--json] [--limit <n>] [--store <name>] <file.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "vector-collection [--json] [--limit <n>] [--store <name>] <file.zova> <name>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "tables [--json] [--limit <n>] <file.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "format [--json] <database.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "migrate [--json] [--no-verify] [--dry-run] [--progress] <source.zova> <destination.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "check [--deep] <file.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "backup [--json] [--no-verify] [--progress] [--store-files] <source.zova> <destination.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "compact [--json] [--no-verify] [--progress] [--store-files] <source.zova> <destination.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "reclaim [--json] [--max-pages <n>] <file.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "replication standby status [--json] <standby.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "replication produce [--json] [--min-cut-interval <ms>] <main.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "index build [--json] <file.zova> <create-index-sql>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "index status [--json] <file.zova> [name]") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "restore [--json] [--no-verify] [--store-files] <backup.zova> <destination.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "split (--objects | --vectors | --graphs) [--json] [--name <name>] <main.zova> <store.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "doctor [--json] [--limit <n>] <file.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "salvage --dry-run [--json] [--limit <n>] <source.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "salvage [--json] [--limit <n>] <source.zova> <destination.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "object-store create [--json] <objects.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "object-store bind [--json] [--name <name>] <main.zova> <objects.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "object-store info [--json] [--name <name>] <main.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "object-store unbind [--json] [--name <name>] <main.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "object-store rebind") == null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "vector-store create [--json] <vectors.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "vector-store bind [--json] [--name <name>] <main.zova> <vectors.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "vector-store info [--json] [--name <name>] <main.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "vector-store unbind [--json] [--name <name>] <main.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "extension list [--json] <file.zova>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "extension install [--json] <file.zova> <name>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "extension trust [--json] <bundle.zovaext>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "extension trusted [--json]") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "extension scaffold [--json] <dir> --name <name> --version <version>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "extension build [--json] <dir>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "extension pack [--json] <dir> --out <bundle.zovaext>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "extension verify [--json] [--smoke] <bundle.zovaext>") != null);
}

test "cli output redirected to a shared or appended file lands after existing content" {
    // The shell opens each target once; zova must write at the descriptor's
    // current offset, not from offset 0. Without O_APPEND (`>` shared with an
    // earlier command) a positional write overwrites on every platform; with
    // O_APPEND (`>>`) it overwrites on macOS.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = defaultIo();
    const exe_path = try absolutePathAlloc(cli.zova_exe_path);
    defer std.testing.allocator.free(exe_path);
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try absolutePathAlloc(try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]}));
    defer std.testing.allocator.free(dir);

    const script =
        \\{ printf 'first line\n'; "$1" --version; } > shared.txt
        \\printf 'first line\n' > appended.txt
        \\"$1" --version >> appended.txt
        \\{ printf 'first line\n' >&2; "$1" no-such-command; } 2> errors.txt
        \\exit 0
    ;
    var result = try runProcessForTestInCwd(&.{ "sh", "-c", script, "sh", exe_path }, null, null, dir);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.code);

    for ([_][]const u8{ "shared.txt", "appended.txt", "errors.txt" }) |name| {
        const bytes = try tmp.dir.readFileAlloc(io, name, std.testing.allocator, .limited(64 * 1024));
        defer std.testing.allocator.free(bytes);
        if (!std.mem.startsWith(u8, bytes, "first line\n") or bytes.len <= "first line\n".len) {
            std.debug.print("{s} holds:\n{s}\n", .{ name, bytes });
            return error.TestUnexpectedResult;
        }
    }
    const appended = try tmp.dir.readFileAlloc(io, "appended.txt", std.testing.allocator, .limited(64 * 1024));
    defer std.testing.allocator.free(appended);
    try std.testing.expect(std.mem.indexOf(u8, appended, cli.package_version) != null);
}

test "cli usage errors return exit code 2" {
    var unknown = try runCli(&.{ "zova", "wat" });
    defer unknown.deinit();
    try std.testing.expectEqual(@as(u8, 2), unknown.code);
    try std.testing.expect(std.mem.indexOf(u8, unknown.stderr, "unknown command") != null);

    var missing = try runCli(&.{ "zova", "info" });
    defer missing.deinit();
    try std.testing.expectEqual(@as(u8, 2), missing.code);
    try std.testing.expect(std.mem.indexOf(u8, missing.stderr, "usage") != null);
}

test "cli extension host lists checks and rejects unavailable install" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "extensions-cli.zova");

    {
        var db = try zova.Database.create(db_path);
        defer db.deinit();
    }

    var list = try runCli(&.{ "zova", "extension", "list", "--json", db_path });
    defer list.deinit();
    try std.testing.expectEqual(@as(u8, 0), list.code);
    var list_json = try parseJson(list.stdout);
    defer list_json.deinit();
    try expectJsonString(list_json.value.object, "command", "extension-list");
    try expectJsonArrayLen(list_json.value.object, "extensions", 0);

    var check = try runCli(&.{ "zova", "extension", "check", db_path });
    defer check.deinit();
    try std.testing.expectEqual(@as(u8, 0), check.code);
    try expectContains(check.stdout, "extensions: 0");

    var missing = try runCli(&.{ "zova", "extension", "install", "--json", db_path, "missing_ext" });
    defer missing.deinit();
    try std.testing.expectEqual(@as(u8, 4), missing.code);
    try expectContains(missing.stderr, "ExtensionNotFound");

    var invalid_name = try runCli(&.{ "zova", "extension", "info", db_path, "_zova_hidden" });
    defer invalid_name.deinit();
    try std.testing.expectEqual(@as(u8, 2), invalid_name.code);
    try expectContains(invalid_name.stderr, "extension name is invalid");
}

test "cli bundled trgm extension installs checks lists and drops" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "trgm-cli.zova");

    {
        var db = try zova.Database.create(db_path);
        defer db.deinit();
    }

    var install = try runCli(&.{ "zova", "extension", "install", "--json", db_path, "trgm" });
    defer install.deinit();
    try std.testing.expectEqual(@as(u8, 0), install.code);
    var install_json = try parseJson(install.stdout);
    defer install_json.deinit();
    try expectJsonString(install_json.value.object, "command", "extension-install");
    const install_extension = install_json.value.object.get("extension") orelse return error.MissingJsonField;
    try expectJsonString(install_extension.object, "name", "trgm");

    var info = try runCli(&.{ "zova", "extension", "info", "--json", db_path, "trgm" });
    defer info.deinit();
    try std.testing.expectEqual(@as(u8, 0), info.code);
    var info_json = try parseJson(info.stdout);
    defer info_json.deinit();
    const info_extension = info_json.value.object.get("extension") orelse return error.MissingJsonField;
    try expectJsonString(info_extension.object, "name", "trgm");
    try expectJsonString(info_extension.object, "storage_prefix", "_zova_ext_trgm_");

    var check = try runCli(&.{ "zova", "extension", "check", "--json", db_path, "trgm" });
    defer check.deinit();
    try std.testing.expectEqual(@as(u8, 0), check.code);

    var deep_check = try runCli(&.{ "zova", "check", "--json", "--deep", db_path });
    defer deep_check.deinit();
    try std.testing.expectEqual(@as(u8, 0), deep_check.code);
    var deep_check_json = try parseJson(deep_check.stdout);
    defer deep_check_json.deinit();
    try expectJsonObjectHasInt(deep_check_json.value.object, "checked", "extensions");

    var doctor = try runCli(&.{ "zova", "doctor", "--json", db_path });
    defer doctor.deinit();
    try std.testing.expectEqual(@as(u8, 0), doctor.code);
    try expectContains(doctor.stdout, "\"extension\"");

    var doctor_text = try runCli(&.{ "zova", "doctor", db_path });
    defer doctor_text.deinit();
    try std.testing.expectEqual(@as(u8, 0), doctor_text.code);
    try expectContains(doctor_text.stdout, "extensions_checked: 1");

    var drop = try runCli(&.{ "zova", "extension", "drop", "--json", db_path, "trgm" });
    defer drop.deinit();
    try std.testing.expectEqual(@as(u8, 0), drop.code);

    var list = try runCli(&.{ "zova", "extension", "list", "--json", db_path });
    defer list.deinit();
    try std.testing.expectEqual(@as(u8, 0), list.code);
    var list_json = try parseJson(list.stdout);
    defer list_json.deinit();
    try expectJsonArrayLen(list_json.value.object, "extensions", 0);
}

test "cli trusted dynamic extension loads only when explicitly requested" {
    if (comptime !zova.extension_dynamic.supports_dynamic_loading) return error.SkipZigTest;
    if (comptime cli.dynamic_extension_library_path.len == 0) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = defaultIo();

    try tmp.dir.createDir(io, "dyn_test.zovaext", .default_dir);
    const library_bytes = try std.Io.Dir.cwd().readFileAlloc(io, cli.dynamic_extension_library_path, std.testing.allocator, .limited(64 * 1024 * 1024));
    defer std.testing.allocator.free(library_bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "dyn_test.zovaext/libdyn_test", .data = library_bytes });
    try tmp.dir.writeFile(io, .{
        .sub_path = "dyn_test.zovaext/extension.json",
        .data =
        \\{
        \\  "name": "dyn_test",
        \\  "version": "0.1.0",
        \\  "storage_prefix": "_zova_ext_dyn_test_",
        \\  "zova_abi_min": "2.0.0",
        \\  "capabilities": "sql,dynamic-test",
        \\  "library": "libdyn_test"
        \\}
        ,
    });

    var bundle_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const bundle_path = try std.fmt.bufPrint(&bundle_buffer, ".zig-cache/tmp/{s}/dyn_test.zovaext", .{tmp.sub_path});
    var trust_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const trust_path = try std.fmt.bufPrint(&trust_buffer, ".zig-cache/tmp/{s}/trusted_extensions.json", .{tmp.sub_path});
    try setTestEnv("ZOVA_TRUST_STORE", trust_path);

    var db_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&db_buffer, tmp.sub_path[0..], "dynamic-extension.zova");
    {
        var db = try zova.Database.create(db_path);
        defer db.deinit();
    }

    var untrusted = try runCli(&.{ "zova", "--extension", bundle_path, "extension", "install", "--json", db_path, "dyn_test" });
    defer untrusted.deinit();
    try std.testing.expectEqual(@as(u8, 4), untrusted.code);
    try expectContains(untrusted.stderr, "ExtensionUntrusted");
    try expectContains(untrusted.stderr, "zova extension trust");

    var trust = try runCli(&.{ "zova", "extension", "trust", "--json", bundle_path });
    defer trust.deinit();
    try std.testing.expectEqual(@as(u8, 0), trust.code);
    var trust_json = try parseJson(trust.stdout);
    defer trust_json.deinit();
    try expectJsonString(trust_json.value.object, "command", "extension-trust");

    var trusted = try runCli(&.{ "zova", "extension", "trusted", "--json" });
    defer trusted.deinit();
    try std.testing.expectEqual(@as(u8, 0), trusted.code);
    try expectContains(trusted.stdout, "\"name\": \"dyn_test\"");

    var missing = try runCli(&.{ "zova", "extension", "install", "--json", db_path, "dyn_test" });
    defer missing.deinit();
    try std.testing.expectEqual(@as(u8, 4), missing.code);
    try expectContains(missing.stderr, "ExtensionNotFound");

    var install = try runCli(&.{ "zova", "--extension", bundle_path, "extension", "install", "--json", db_path, "dyn_test" });
    defer install.deinit();
    try std.testing.expectEqual(@as(u8, 0), install.code);

    var normal_check = try runCli(&.{ "zova", "extension", "check", "--json", db_path, "dyn_test" });
    defer normal_check.deinit();
    try std.testing.expectEqual(@as(u8, 4), normal_check.code);
    try expectContains(normal_check.stderr, "ExtensionUnavailable");

    var dynamic_check = try runCli(&.{ "zova", "--extension", bundle_path, "extension", "check", "--json", db_path, "dyn_test" });
    defer dynamic_check.deinit();
    try std.testing.expectEqual(@as(u8, 0), dynamic_check.code);

    var untrust = try runCli(&.{ "zova", "extension", "untrust", "--json", "dyn_test" });
    defer untrust.deinit();
    try std.testing.expectEqual(@as(u8, 0), untrust.code);
    try expectContains(untrust.stdout, "\"removed\": true");

    var after_untrust = try runCli(&.{ "zova", "--extension", bundle_path, "extension", "check", "--json", db_path, "dyn_test" });
    defer after_untrust.deinit();
    try std.testing.expectEqual(@as(u8, 4), after_untrust.code);
    try expectContains(after_untrust.stderr, "ExtensionUntrusted");
}

test "cli experimental extension builder scaffolds builds packs verifies and installs" {
    if (comptime !zova.extension_dynamic.supports_dynamic_loading) return error.SkipZigTest;
    if (comptime !extension_builds) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var extension_dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const extension_dir = try std.fmt.bufPrint(&extension_dir_buffer, ".zig-cache/tmp/{s}/sample_ext", .{tmp.sub_path});
    var bundle_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const bundle_path = try std.fmt.bufPrint(&bundle_buffer, ".zig-cache/tmp/{s}/sample_ext.zovaext", .{tmp.sub_path});
    var backup_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const backup_path = try testingDbPath(&backup_buffer, tmp.sub_path[0..], "builder-extension-backup.zova");
    var compact_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const compact_path = try testingDbPath(&compact_buffer, tmp.sub_path[0..], "builder-extension-compact.zova");
    var restored_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const restored_path = try testingDbPath(&restored_buffer, tmp.sub_path[0..], "builder-extension-restored.zova");
    var trust_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const trust_path = try std.fmt.bufPrint(&trust_buffer, ".zig-cache/tmp/{s}/trusted_builder_extensions.json", .{tmp.sub_path});
    try setTestEnv("ZOVA_TRUST_STORE", trust_path);

    var scaffold = try runCli(&.{ "zova", "extension", "scaffold", "--json", extension_dir, "--name", "sample_ext", "--version", "0.1.0" });
    defer scaffold.deinit();
    try std.testing.expectEqual(@as(u8, 0), scaffold.code);
    var scaffold_json = try parseJson(scaffold.stdout);
    defer scaffold_json.deinit();
    try expectJsonString(scaffold_json.value.object, "command", "extension-scaffold");
    try expectContains(scaffold.stdout, "\"experimental\": true");

    try expectFileExists(tmp.dir, "sample_ext/extension.zig");
    try expectFileExists(tmp.dir, "sample_ext/extension.json");

    var build = try runCli(&.{ "zova", "extension", "build", "--json", extension_dir });
    defer build.deinit();
    try std.testing.expectEqual(@as(u8, 0), build.code);
    var build_json = try parseJson(build.stdout);
    defer build_json.deinit();
    try expectJsonString(build_json.value.object, "command", "extension-build");

    var pack = try runCli(&.{ "zova", "extension", "pack", "--json", extension_dir, "--out", bundle_path });
    defer pack.deinit();
    try std.testing.expectEqual(@as(u8, 0), pack.code);
    var pack_json = try parseJson(pack.stdout);
    defer pack_json.deinit();
    try expectJsonString(pack_json.value.object, "command", "extension-pack");
    try expectContains(pack.stdout, "zova extension trust");

    var verify = try runCli(&.{ "zova", "extension", "verify", "--json", bundle_path });
    defer verify.deinit();
    try std.testing.expectEqual(@as(u8, 0), verify.code);
    var verify_json = try parseJson(verify.stdout);
    defer verify_json.deinit();
    try expectJsonString(verify_json.value.object, "command", "extension-verify");

    var smoke = try runCli(&.{ "zova", "extension", "verify", "--json", "--smoke", bundle_path });
    defer smoke.deinit();
    try std.testing.expectEqual(@as(u8, 0), smoke.code);

    var trusted_before = try runCli(&.{ "zova", "extension", "trusted", "--json" });
    defer trusted_before.deinit();
    try std.testing.expectEqual(@as(u8, 0), trusted_before.code);
    try std.testing.expect(std.mem.indexOf(u8, trusted_before.stdout, "sample_ext") == null);

    var trust = try runCli(&.{ "zova", "extension", "trust", "--json", bundle_path });
    defer trust.deinit();
    try std.testing.expectEqual(@as(u8, 0), trust.code);

    var db_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&db_buffer, tmp.sub_path[0..], "builder-extension.zova");
    {
        var db = try zova.Database.create(db_path);
        defer db.deinit();
    }

    var install = try runCli(&.{ "zova", "--extension", bundle_path, "extension", "install", "--json", db_path, "sample_ext" });
    defer install.deinit();
    try std.testing.expectEqual(@as(u8, 0), install.code);

    var check = try runCli(&.{ "zova", "--extension", bundle_path, "extension", "check", "--json", db_path, "sample_ext" });
    defer check.deinit();
    try std.testing.expectEqual(@as(u8, 0), check.code);

    var source_deep_without_extension = try runCli(&.{ "zova", "check", "--json", "--deep", db_path });
    defer source_deep_without_extension.deinit();
    try std.testing.expectEqual(@as(u8, 4), source_deep_without_extension.code);
    try expectContains(source_deep_without_extension.stderr, "ExtensionUnavailable");
    try std.testing.expect(std.mem.indexOf(u8, source_deep_without_extension.stderr, bundle_path) == null);
    try std.testing.expect(std.mem.indexOf(u8, source_deep_without_extension.stderr, "create table") == null);

    var source_deep = try runCli(&.{ "zova", "--extension", bundle_path, "check", "--json", "--deep", db_path });
    defer source_deep.deinit();
    try std.testing.expectEqual(@as(u8, 0), source_deep.code);

    var backup = try runCli(&.{ "zova", "--extension", bundle_path, "backup", "--json", db_path, backup_path });
    defer backup.deinit();
    try std.testing.expectEqual(@as(u8, 0), backup.code);
    var backup_json = try parseJson(backup.stdout);
    defer backup_json.deinit();
    try expectJsonString(backup_json.value.object, "command", "backup");
    try expectJsonBool(backup_json.value.object, "verified", true);

    var compact = try runCli(&.{ "zova", "--extension", bundle_path, "compact", "--json", db_path, compact_path });
    defer compact.deinit();
    try std.testing.expectEqual(@as(u8, 0), compact.code);
    var compact_json = try parseJson(compact.stdout);
    defer compact_json.deinit();
    try expectJsonString(compact_json.value.object, "command", "compact");
    try expectJsonBool(compact_json.value.object, "verified", true);

    var restore = try runCli(&.{ "zova", "--extension", bundle_path, "restore", "--json", backup_path, restored_path });
    defer restore.deinit();
    try std.testing.expectEqual(@as(u8, 0), restore.code);
    var restore_json = try parseJson(restore.stdout);
    defer restore_json.deinit();
    try expectJsonString(restore_json.value.object, "command", "restore");
    try expectJsonBool(restore_json.value.object, "verified", true);

    for ([_][:0]const u8{ backup_path, compact_path, restored_path }) |copy_path| {
        var list = try runCli(&.{ "zova", "extension", "list", "--json", copy_path });
        defer list.deinit();
        try std.testing.expectEqual(@as(u8, 0), list.code);
        try expectContains(list.stdout, "\"name\": \"sample_ext\"");

        var copy_without_extension = try runCli(&.{ "zova", "check", "--json", "--deep", copy_path });
        defer copy_without_extension.deinit();
        try std.testing.expectEqual(@as(u8, 4), copy_without_extension.code);
        try expectContains(copy_without_extension.stderr, "ExtensionUnavailable");
        try std.testing.expect(std.mem.indexOf(u8, copy_without_extension.stderr, bundle_path) == null);
        try std.testing.expect(std.mem.indexOf(u8, copy_without_extension.stderr, "create table") == null);

        var copy_with_extension = try runCli(&.{ "zova", "--extension", bundle_path, "check", "--json", "--deep", copy_path });
        defer copy_with_extension.deinit();
        try std.testing.expectEqual(@as(u8, 0), copy_with_extension.code);

        var copy_extension_check = try runCli(&.{ "zova", "--extension", bundle_path, "extension", "check", "--json", copy_path, "sample_ext" });
        defer copy_extension_check.deinit();
        try std.testing.expectEqual(@as(u8, 0), copy_extension_check.code);
    }
}

test "cli extension verify smoke runs install and check hooks" {
    if (comptime !zova.extension_dynamic.supports_dynamic_loading) return error.SkipZigTest;
    if (comptime !extension_builds) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var extension_dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const extension_dir = try std.fmt.bufPrint(&extension_dir_buffer, ".zig-cache/tmp/{s}/smoke_marker_ext", .{tmp.sub_path});
    var bundle_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const bundle_path = try std.fmt.bufPrint(&bundle_buffer, ".zig-cache/tmp/{s}/smoke_marker_ext.zovaext", .{tmp.sub_path});
    var marker_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const marker_path = try std.fmt.bufPrint(&marker_buffer, ".zig-cache/tmp/{s}/smoke-marker.txt", .{tmp.sub_path});

    var scaffold = try runCli(&.{ "zova", "extension", "scaffold", "--json", extension_dir, "--name", "smoke_marker_ext", "--version", "0.1.0" });
    defer scaffold.deinit();
    try std.testing.expectEqual(@as(u8, 0), scaffold.code);

    const source_path = try std.fs.path.join(std.testing.allocator, &.{ extension_dir, "extension.zig" });
    defer std.testing.allocator.free(source_path);
    const source = try markerExtensionSource(marker_path);
    defer std.testing.allocator.free(source);
    try std.Io.Dir.cwd().writeFile(defaultIo(), .{ .sub_path = source_path, .data = source });

    var build = try runCli(&.{ "zova", "extension", "build", "--json", extension_dir });
    defer build.deinit();
    try std.testing.expectEqual(@as(u8, 0), build.code);

    var pack = try runCli(&.{ "zova", "extension", "pack", "--json", extension_dir, "--out", bundle_path });
    defer pack.deinit();
    try std.testing.expectEqual(@as(u8, 0), pack.code);

    var verify = try runCli(&.{ "zova", "extension", "verify", "--json", bundle_path });
    defer verify.deinit();
    try std.testing.expectEqual(@as(u8, 0), verify.code);
    try expectPathMissing(marker_path);

    var smoke = try runCli(&.{ "zova", "extension", "verify", "--json", "--smoke", bundle_path });
    defer smoke.deinit();
    try expectCliCode(&smoke, 0);
    try expectFileExists(std.Io.Dir.cwd(), marker_path);
}

test "cli extension verify smoke uses os temp directory" {
    if (comptime !zova.extension_dynamic.supports_dynamic_loading) return error.SkipZigTest;
    if (comptime !extension_builds) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var extension_dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const extension_dir = try std.fmt.bufPrint(&extension_dir_buffer, ".zig-cache/tmp/{s}/smoke_temp_ext", .{tmp.sub_path});
    var bundle_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const bundle_path = try std.fmt.bufPrint(&bundle_buffer, ".zig-cache/tmp/{s}/smoke_temp_ext.zovaext", .{tmp.sub_path});
    var marker_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const marker_path = try std.fmt.bufPrint(&marker_buffer, ".zig-cache/tmp/{s}/smoke-temp-marker.txt", .{tmp.sub_path});
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const smoke_cwd = try std.fmt.bufPrint(&cwd_buffer, ".zig-cache/tmp/{s}/smoke-cwd", .{tmp.sub_path});

    const absolute_marker_path = try absolutePathAlloc(marker_path);
    defer std.testing.allocator.free(absolute_marker_path);
    const absolute_bundle_path = try absolutePathAlloc(bundle_path);
    defer std.testing.allocator.free(absolute_bundle_path);

    var scaffold = try runCli(&.{ "zova", "extension", "scaffold", "--json", extension_dir, "--name", "smoke_temp_ext", "--version", "0.1.0" });
    defer scaffold.deinit();
    try std.testing.expectEqual(@as(u8, 0), scaffold.code);

    const source_path = try std.fs.path.join(std.testing.allocator, &.{ extension_dir, "extension.zig" });
    defer std.testing.allocator.free(source_path);
    const source = try markerExtensionSourceFor("smoke_temp_ext", absolute_marker_path);
    defer std.testing.allocator.free(source);
    try std.Io.Dir.cwd().writeFile(defaultIo(), .{ .sub_path = source_path, .data = source });

    var build = try runCli(&.{ "zova", "extension", "build", "--json", extension_dir });
    defer build.deinit();
    try std.testing.expectEqual(@as(u8, 0), build.code);

    var pack = try runCli(&.{ "zova", "extension", "pack", "--json", extension_dir, "--out", bundle_path });
    defer pack.deinit();
    try std.testing.expectEqual(@as(u8, 0), pack.code);

    try std.Io.Dir.cwd().createDirPath(defaultIo(), smoke_cwd);
    var smoke = try runCliProcessInCwd(&.{ "zova", "extension", "verify", "--json", "--smoke", absolute_bundle_path }, smoke_cwd);
    defer smoke.deinit();
    try expectCliCode(&smoke, 0);

    var smoke_cache_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const smoke_cache_path = try std.fmt.bufPrint(&smoke_cache_buffer, "{s}/.zig-cache", .{smoke_cwd});
    try expectPathMissing(smoke_cache_path);
}

test "cli extension verify smoke contains hook errors in child process" {
    if (comptime !zova.extension_dynamic.supports_dynamic_loading) return error.SkipZigTest;
    if (comptime !extension_builds) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var extension_dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const extension_dir = try std.fmt.bufPrint(&extension_dir_buffer, ".zig-cache/tmp/{s}/smoke_bad_ext", .{tmp.sub_path});
    var bundle_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const bundle_path = try std.fmt.bufPrint(&bundle_buffer, ".zig-cache/tmp/{s}/smoke_bad_ext.zovaext", .{tmp.sub_path});

    var scaffold = try runCli(&.{ "zova", "extension", "scaffold", "--json", extension_dir, "--name", "smoke_bad_ext", "--version", "0.1.0" });
    defer scaffold.deinit();
    try std.testing.expectEqual(@as(u8, 0), scaffold.code);

    const source_path = try std.fs.path.join(std.testing.allocator, &.{ extension_dir, "extension.zig" });
    defer std.testing.allocator.free(source_path);
    try std.Io.Dir.cwd().writeFile(defaultIo(), .{ .sub_path = source_path, .data = failingCheckExtensionSource() });

    var build = try runCli(&.{ "zova", "extension", "build", "--json", extension_dir });
    defer build.deinit();
    try std.testing.expectEqual(@as(u8, 0), build.code);

    var pack = try runCli(&.{ "zova", "extension", "pack", "--json", extension_dir, "--out", bundle_path });
    defer pack.deinit();
    try std.testing.expectEqual(@as(u8, 0), pack.code);

    var verify = try runCli(&.{ "zova", "extension", "verify", "--json", bundle_path });
    defer verify.deinit();
    try std.testing.expectEqual(@as(u8, 0), verify.code);

    var smoke = try runCli(&.{ "zova", "extension", "verify", "--json", "--smoke", bundle_path });
    defer smoke.deinit();
    try std.testing.expectEqual(@as(u8, 4), smoke.code);
    try expectContains(smoke.stderr, "extension-verify");
    try expectContains(smoke.stderr, "extension failed");
    try expectContains(smoke.stderr, "extension smoke child failed");
    try expectContains(smoke.stderr, "child stderr");
    try expectContains(smoke.stderr, "ExtensionInvalid");
}

test "cli extension verify rejects broken bundle artifacts" {
    if (comptime !zova.extension_dynamic.supports_dynamic_loading) return error.SkipZigTest;
    if (comptime cli.dynamic_extension_library_path.len == 0) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = defaultIo();

    const library_bytes = try std.Io.Dir.cwd().readFileAlloc(io, cli.dynamic_extension_library_path, std.testing.allocator, .limited(64 * 1024 * 1024));
    defer std.testing.allocator.free(library_bytes);

    try tmp.dir.createDir(io, "missing_lib.zovaext", .default_dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "missing_lib.zovaext/extension.json",
        .data =
        \\{
        \\  "name": "dyn_test",
        \\  "version": "0.1.0",
        \\  "storage_prefix": "_zova_ext_dyn_test_",
        \\  "zova_abi_min": "2.0.0",
        \\  "capabilities": "sql,dynamic-test",
        \\  "library": "libmissing"
        \\}
        ,
    });

    try tmp.dir.createDir(io, "empty_lib.zovaext", .default_dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "empty_lib.zovaext/extension.json",
        .data =
        \\{
        \\  "name": "dyn_test",
        \\  "version": "0.1.0",
        \\  "storage_prefix": "_zova_ext_dyn_test_",
        \\  "zova_abi_min": "2.0.0",
        \\  "capabilities": "sql,dynamic-test",
        \\  "library": "libdyn_test"
        \\}
        ,
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "empty_lib.zovaext/libdyn_test", .data = "" });

    try tmp.dir.createDir(io, "missing_entrypoint.zovaext", .default_dir);
    try tmp.dir.writeFile(io, .{
        .sub_path = "missing_entrypoint.zovaext/extension.json",
        .data =
        \\{
        \\  "name": "dyn_test",
        \\  "version": "0.1.0",
        \\  "storage_prefix": "_zova_ext_dyn_test_",
        \\  "zova_abi_min": "2.0.0",
        \\  "capabilities": "sql,dynamic-test",
        \\  "library": "libdyn_test",
        \\  "entrypoint": "zova_missing_entry"
        \\}
        ,
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "missing_entrypoint.zovaext/libdyn_test", .data = library_bytes });

    var missing_lib_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const missing_lib_path = try std.fmt.bufPrint(&missing_lib_buffer, ".zig-cache/tmp/{s}/missing_lib.zovaext", .{tmp.sub_path});
    var empty_lib_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const empty_lib_path = try std.fmt.bufPrint(&empty_lib_buffer, ".zig-cache/tmp/{s}/empty_lib.zovaext", .{tmp.sub_path});
    var missing_entrypoint_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const missing_entrypoint_path = try std.fmt.bufPrint(&missing_entrypoint_buffer, ".zig-cache/tmp/{s}/missing_entrypoint.zovaext", .{tmp.sub_path});

    for ([_][]const u8{ missing_lib_path, empty_lib_path, missing_entrypoint_path }) |bundle_path| {
        var verify = try runCli(&.{ "zova", "extension", "verify", "--json", "--smoke", bundle_path });
        defer verify.deinit();
        try std.testing.expectEqual(@as(u8, 4), verify.code);
        try std.testing.expect(std.mem.indexOf(u8, verify.stderr, "ExtensionInvalid") != null or
            std.mem.indexOf(u8, verify.stderr, "ExtensionLoadFailed") != null or
            std.mem.indexOf(u8, verify.stderr, "FileNotFound") != null);
    }
}

test "cli extension pack rejects broken source artifacts and removes bundle output" {
    if (comptime !zova.extension_dynamic.supports_dynamic_loading) return error.SkipZigTest;
    if (comptime cli.dynamic_extension_library_path.len == 0) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = defaultIo();

    const library_bytes = try std.Io.Dir.cwd().readFileAlloc(io, cli.dynamic_extension_library_path, std.testing.allocator, .limited(64 * 1024 * 1024));
    defer std.testing.allocator.free(library_bytes);

    const cases = [_]struct {
        dir_name: []const u8,
        library: []const u8,
        entrypoint: ?[]const u8 = null,
        library_bytes: ?[]const u8 = null,
    }{
        .{ .dir_name = "pack_missing_lib", .library = "libmissing" },
        .{ .dir_name = "pack_empty_lib", .library = "libdyn_test", .library_bytes = "" },
        .{ .dir_name = "pack_missing_entrypoint", .library = "libdyn_test", .entrypoint = "zova_missing_entry", .library_bytes = library_bytes },
    };

    for (cases) |case| {
        try tmp.dir.createDir(io, case.dir_name, .default_dir);
        const manifest_sub_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/{s}", .{ case.dir_name, zova.extension_dynamic.bundle_manifest_file });
        defer std.testing.allocator.free(manifest_sub_path);
        const manifest = try testBuilderManifest("dyn_test", "0.1.0", "_zova_ext_dyn_test_", "sql,dynamic-test", case.library, case.entrypoint);
        defer std.testing.allocator.free(manifest);
        try tmp.dir.writeFile(io, .{ .sub_path = manifest_sub_path, .data = manifest });
        if (case.library_bytes) |bytes| {
            const library_sub_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/{s}", .{ case.dir_name, case.library });
            defer std.testing.allocator.free(library_sub_path);
            try tmp.dir.writeFile(io, .{ .sub_path = library_sub_path, .data = bytes });
        }

        var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const dir_path = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, case.dir_name });
        var bundle_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const bundle_path = try std.fmt.bufPrint(&bundle_buffer, ".zig-cache/tmp/{s}/{s}.zovaext", .{ tmp.sub_path, case.dir_name });

        var pack = try runCli(&.{ "zova", "extension", "pack", "--json", dir_path, "--out", bundle_path });
        defer pack.deinit();
        try std.testing.expectEqual(@as(u8, 4), pack.code);
        try std.testing.expect(std.mem.indexOf(u8, pack.stderr, "ExtensionInvalid") != null or
            std.mem.indexOf(u8, pack.stderr, "ExtensionLoadFailed") != null or
            std.mem.indexOf(u8, pack.stderr, "FileNotFound") != null);
        try expectPathMissing(bundle_path);
    }
}

test "cli extension build produces symbol-bearing bundle artifact" {
    if (comptime !zova.extension_dynamic.supports_dynamic_loading) return error.SkipZigTest;
    if (comptime !extension_builds) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var extension_dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const extension_dir = try std.fmt.bufPrint(&extension_dir_buffer, ".zig-cache/tmp/{s}/artifact_ext", .{tmp.sub_path});
    var bundle_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const bundle_path = try std.fmt.bufPrint(&bundle_buffer, ".zig-cache/tmp/{s}/artifact_ext.zovaext", .{tmp.sub_path});

    var scaffold = try runCli(&.{ "zova", "extension", "scaffold", "--json", extension_dir, "--name", "artifact_ext", "--version", "0.1.0" });
    defer scaffold.deinit();
    try std.testing.expectEqual(@as(u8, 0), scaffold.code);

    var build = try runCli(&.{ "zova", "extension", "build", "--json", extension_dir });
    defer build.deinit();
    try std.testing.expectEqual(@as(u8, 0), build.code);

    const library_name = try testDynamicLibraryFileName("artifact_ext");
    defer std.testing.allocator.free(library_name);
    const library_path = try std.fs.path.join(std.testing.allocator, &.{ extension_dir, library_name });
    defer std.testing.allocator.free(library_path);
    try expectArtifactHasSymbol(library_path, "zova_extension_entry");

    var pack = try runCli(&.{ "zova", "extension", "pack", "--json", extension_dir, "--out", bundle_path });
    defer pack.deinit();
    try std.testing.expectEqual(@as(u8, 0), pack.code);

    var verify = try runCli(&.{ "zova", "extension", "verify", "--json", "--smoke", bundle_path });
    defer verify.deinit();
    try std.testing.expectEqual(@as(u8, 0), verify.code);
}

test "downstream bridge object and static artifacts expose extension entrypoint" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = defaultIo();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try std.fmt.bufPrint(&source_buffer, ".zig-cache/tmp/{s}/bridge_artifact_extension.zig", .{tmp.sub_path});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = source_path, .data = simpleArtifactExtensionSource() });

    var object_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const object_path = try std.fmt.bufPrint(&object_buffer, ".zig-cache/tmp/{s}/bridge_artifact_extension.o", .{tmp.sub_path});
    var object_cache_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const object_cache = try std.fmt.bufPrint(&object_cache_buffer, ".zig-cache/tmp/{s}/object-cache", .{tmp.sub_path});
    var object_global_cache_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const object_global_cache = try std.fmt.bufPrint(&object_global_cache_buffer, ".zig-cache/tmp/{s}/object-global-cache", .{tmp.sub_path});
    var object_result = try runZigBridgeArtifactCommand("build-obj", source_path, object_path, object_cache, object_global_cache);
    defer object_result.deinit();
    try std.testing.expectEqual(@as(u8, 0), object_result.code);
    try expectArtifactHasSymbol(object_path, "zova_extension_entry");

    var archive_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const archive_path = try std.fmt.bufPrint(&archive_buffer, ".zig-cache/tmp/{s}/libbridge_artifact_extension.a", .{tmp.sub_path});
    var archive_cache_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const archive_cache = try std.fmt.bufPrint(&archive_cache_buffer, ".zig-cache/tmp/{s}/archive-cache", .{tmp.sub_path});
    var archive_global_cache_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const archive_global_cache = try std.fmt.bufPrint(&archive_global_cache_buffer, ".zig-cache/tmp/{s}/archive-global-cache", .{tmp.sub_path});
    var archive_result = try runZigBridgeArtifactCommand("build-lib-static", source_path, archive_path, archive_cache, archive_global_cache);
    defer archive_result.deinit();
    if (archive_result.code == 0) {
        try expectArtifactHasSymbol(archive_path, "zova_extension_entry");
    } else {
        try std.testing.expect(archive_result.stderr.len != 0 or archive_result.stdout.len != 0);
    }
}

test "cli extension list info and diagnostics inspect unavailable extension metadata" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "extension-unavailable.zova");
    try createUnavailableExtensionFixture(db_path);

    var list = try runCli(&.{ "zova", "extension", "list", "--json", db_path });
    defer list.deinit();
    try std.testing.expectEqual(@as(u8, 0), list.code);
    var list_json = try parseJson(list.stdout);
    defer list_json.deinit();
    try expectJsonArrayLen(list_json.value.object, "extensions", 1);

    var info = try runCli(&.{ "zova", "extension", "info", "--json", db_path, "test" });
    defer info.deinit();
    try std.testing.expectEqual(@as(u8, 0), info.code);
    var info_json = try parseJson(info.stdout);
    defer info_json.deinit();
    try expectJsonString(info_json.value.object, "command", "extension-info");
    const extension_value = info_json.value.object.get("extension") orelse return error.MissingJsonField;
    try std.testing.expectEqual(std.json.Value.object, std.meta.activeTag(extension_value));
    try expectJsonString(extension_value.object, "name", "test");

    var check_extension = try runCli(&.{ "zova", "extension", "check", "--json", db_path, "test" });
    defer check_extension.deinit();
    try std.testing.expectEqual(@as(u8, 4), check_extension.code);
    try expectContains(check_extension.stderr, "ExtensionUnavailable");

    var doctor = try runCli(&.{ "zova", "doctor", "--json", db_path });
    defer doctor.deinit();
    try std.testing.expectEqual(@as(u8, 4), doctor.code);
    var doctor_json = try parseJson(doctor.stderr);
    defer doctor_json.deinit();
    try expectJsonObjectHasInt(doctor_json.value.object, "issue_counts", "extension");
    try expectContains(doctor.stderr, "ExtensionUnavailable");

    var check = try runCli(&.{ "zova", "check", "--json", "--deep", db_path });
    defer check.deinit();
    try std.testing.expectEqual(@as(u8, 4), check.code);
    var check_json = try parseJson(check.stderr);
    defer check_json.deinit();
    try expectJsonObjectHasInt(check_json.value.object, "issue_counts", "extension");
    try expectContains(check.stderr, "ExtensionUnavailable");
}

test "cli diagnostics report unknown extension private storage" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "extension-orphan-storage.zova");

    {
        var db = try zova.Database.create(db_path);
        defer db.deinit();
    }
    {
        var raw = try zova.sqlite.Database.open(db_path);
        defer raw.deinit();
        try raw.exec("create table _zova_ext_orphan_meta (key text primary key, value text not null)");
    }

    var doctor = try runCli(&.{ "zova", "doctor", "--json", db_path });
    defer doctor.deinit();
    try std.testing.expectEqual(@as(u8, 4), doctor.code);
    try expectContains(doctor.stderr, "unknown_extension_storage");
    try expectContains(doctor.stderr, "_zova_ext_orphan_meta");
    try std.testing.expect(std.mem.indexOf(u8, doctor.stderr, "create table") == null);

    var check = try runCli(&.{ "zova", "check", "--json", "--deep", db_path });
    defer check.deinit();
    try std.testing.expectEqual(@as(u8, 4), check.code);
    try expectContains(check.stderr, "unknown_extension_storage");
}

test "cli extension diagnostics keep trgm indexed text private" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "trgm-private-diagnostics.zova");
    const sensitive_text = "secret recovery phrase midnight sunflower invoice";

    {
        var db = try zova.Database.create(db_path);
        defer db.deinit();
        try db.installExtension("trgm");
        try db.exec("select zova_trgm_create_index('docs')");
        var put = try db.prepare("select zova_trgm_put('docs', 'doc:secret', 'record', 'messages', '1', ?)");
        defer put.deinit();
        try put.bindText(1, sensitive_text);
        try std.testing.expectEqual(zova.sqlite.Step.row, try put.step());
    }
    {
        var raw = try zova.sqlite.Database.open(db_path);
        defer raw.deinit();
        try raw.exec("delete from _zova_ext_trgm_terms");
    }

    var extension_check = try runCli(&.{ "zova", "extension", "check", "--json", db_path, "trgm" });
    defer extension_check.deinit();
    try std.testing.expectEqual(@as(u8, 4), extension_check.code);
    try expectContains(extension_check.stderr, "ExtensionInvalid");
    try std.testing.expect(std.mem.indexOf(u8, extension_check.stderr, sensitive_text) == null);
    try std.testing.expect(std.mem.indexOf(u8, extension_check.stderr, "create table") == null);

    var doctor = try runCli(&.{ "zova", "doctor", "--json", "--limit", "1", db_path });
    defer doctor.deinit();
    try std.testing.expectEqual(@as(u8, 4), doctor.code);
    var doctor_json = try parseJson(doctor.stderr);
    defer doctor_json.deinit();
    try expectJsonObjectHasInt(doctor_json.value.object, "issue_counts", "extension");
    try expectContains(doctor.stderr, "trgm_check_failed");
    try expectContains(doctor.stderr, "zova extension check");
    try std.testing.expect(std.mem.indexOf(u8, doctor.stderr, sensitive_text) == null);
    try std.testing.expect(std.mem.indexOf(u8, doctor.stderr, "create table") == null);

    var bounded = try runCli(&.{ "zova", "doctor", "--json", "--limit", "0", db_path });
    defer bounded.deinit();
    try std.testing.expectEqual(@as(u8, 4), bounded.code);
    var bounded_json = try parseJson(bounded.stderr);
    defer bounded_json.deinit();
    try expectJsonArrayLen(bounded_json.value.object, "issues", 0);
    try expectJsonObjectHasInt(bounded_json.value.object, "issue_counts", "extension");

    var check = try runCli(&.{ "zova", "check", "--json", "--deep", db_path });
    defer check.deinit();
    try std.testing.expectEqual(@as(u8, 4), check.code);
    var check_json = try parseJson(check.stderr);
    defer check_json.deinit();
    try expectJsonObjectHasInt(check_json.value.object, "issue_counts", "extension");
    try expectContains(check.stderr, "trgm_check_failed");
    try std.testing.expect(std.mem.indexOf(u8, check.stderr, sensitive_text) == null);
    try std.testing.expect(std.mem.indexOf(u8, check.stderr, "create table") == null);

    // #673: nothing repairs the index until the command does.
    var refused = try runCli(&.{ "zova", "info", db_path });
    defer refused.deinit();
    try std.testing.expectEqual(@as(u8, 4), refused.code);
    var rebuild = try runCli(&.{ "zova", "extension", "rebuild", "--json", db_path, "trgm" });
    defer rebuild.deinit();
    try std.testing.expectEqual(@as(u8, 0), rebuild.code);
    try expectContains(rebuild.stdout, "extension-rebuild");
    var checked = try runCli(&.{ "zova", "check", "--json", "--deep", db_path });
    defer checked.deinit();
    try std.testing.expectEqual(@as(u8, 0), checked.code);
    var db = try zova.Database.open(db_path);
    defer db.deinit();
    var kept = try db.prepare("select document_id from zova_trgm_search where index_name = 'docs' and query = 'midnight sunflower'");
    defer kept.deinit();
    try std.testing.expectEqual(zova.sqlite.Step.row, try kept.step());
    try std.testing.expectEqualStrings("doc:secret", kept.columnText(0));
}

test "cli graph commands inspect graphs nodes neighbors and walks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "graphs.zova");

    {
        var db = try zova.Database.create(db_path);
        defer db.deinit();

        try db.createGraph("app");
        try db.putGraphNode(.{ .graph_name = "app", .node_id = "message:1", .kind = "message", .target_type = .record, .target_ref = "messages:1" });
        try db.putGraphNode(.{ .graph_name = "app", .node_id = "object:1", .kind = "attachment", .target_type = .external, .target_ref = "object:1" });
        try db.putGraphNode(.{ .graph_name = "app", .node_id = "message:2", .kind = "message", .target_type = .record, .target_ref = "messages:2" });
        try db.putGraphEdge(.{ .graph_name = "app", .from_node_id = "message:1", .edge_type = "has_attachment", .to_node_id = "object:1" });
        try db.putGraphEdge(.{ .graph_name = "app", .from_node_id = "message:1", .edge_type = "replies_to", .to_node_id = "message:2" });
    }

    var graphs = try runCli(&.{ "zova", "graphs", "--json", db_path });
    defer graphs.deinit();
    try std.testing.expectEqual(@as(u8, 0), graphs.code);
    var graphs_json = try parseJson(graphs.stdout);
    defer graphs_json.deinit();
    try expectJsonString(graphs_json.value.object, "command", "graphs");
    try expectJsonArrayLen(graphs_json.value.object, "graphs", 1);

    var graph = try runCli(&.{ "zova", "graph", db_path, "app" });
    defer graph.deinit();
    try std.testing.expectEqual(@as(u8, 0), graph.code);
    try expectContains(graph.stdout, "graph: app");
    try expectContains(graph.stdout, "nodes: 3");
    try expectContains(graph.stdout, "edges: 2");

    var node = try runCli(&.{ "zova", "graph-node", "--json", db_path, "app", "message:1" });
    defer node.deinit();
    try std.testing.expectEqual(@as(u8, 0), node.code);
    var node_json = try parseJson(node.stdout);
    defer node_json.deinit();
    try expectJsonString(node_json.value.object, "command", "graph-node");
    try expectJsonString(node_json.value.object, "node_id", "message:1");
    try expectJsonString(node_json.value.object, "kind", "message");

    var neighbors = try runCli(&.{ "zova", "graph-neighbors", "--json", "--limit", "1", db_path, "app", "message:1" });
    defer neighbors.deinit();
    try std.testing.expectEqual(@as(u8, 0), neighbors.code);
    var neighbors_json = try parseJson(neighbors.stdout);
    defer neighbors_json.deinit();
    try expectJsonString(neighbors_json.value.object, "command", "graph-neighbors");
    try expectJsonArrayLen(neighbors_json.value.object, "neighbors", 1);
    try expectJsonBool(neighbors_json.value.object, "truncated", true);

    var walk = try runCli(&.{ "zova", "graph-walk", "--json", "--max-depth", "2", db_path, "app", "message:1" });
    defer walk.deinit();
    try std.testing.expectEqual(@as(u8, 0), walk.code);
    var walk_json = try parseJson(walk.stdout);
    defer walk_json.deinit();
    try expectJsonString(walk_json.value.object, "command", "graph-walk");
    try expectJsonArrayLen(walk_json.value.object, "nodes", 3);
}

test "cli graph usage errors and diagnostics are bounded" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "graph-diagnostic.zova");

    {
        var db = try zova.Database.create(db_path);
        defer db.deinit();
        try db.createGraph("app");
        try db.putGraphNode(.{ .graph_name = "app", .node_id = "message:1", .kind = "message" });
    }

    var invalid = try runCli(&.{ "zova", "graph-neighbors", "--limit", "101", db_path, "app", "message:1" });
    defer invalid.deinit();
    try std.testing.expectEqual(@as(u8, 2), invalid.code);

    {
        var raw = try zova.sqlite.Database.open(db_path);
        defer raw.deinit();
        try raw.exec(
            \\insert into _zova_graph_edge_types(graph_key,name)
            \\select graph_key,'mentions' from _zova_graphs where name='app';
            \\insert into _zova_graph_edges (graph_key, from_node_key, edge_type_key, to_node_key, created_order)
            \\select g.graph_key, n.node_key, et.edge_type_key, 999999, 1
            \\from _zova_graphs g join _zova_graph_nodes n on n.graph_key = g.graph_key
            \\join _zova_graph_edge_types et on et.graph_key=g.graph_key and et.name='mentions'
            \\where g.name = 'app' and n.node_id = 'message:1'
        );
    }

    var doctor = try runCli(&.{ "zova", "doctor", "--json", "--limit", "1", db_path });
    defer doctor.deinit();
    try std.testing.expectEqual(@as(u8, 4), doctor.code);
    var doctor_json = try parseJson(doctor.stderr);
    defer doctor_json.deinit();
    try expectJsonString(doctor_json.value.object, "command", "doctor");
    try expectJsonObjectHasInt(doctor_json.value.object, "issue_counts", "graph");
    try expectJsonArrayLen(doctor_json.value.object, "issues", 1);
    try std.testing.expect(std.mem.indexOf(u8, doctor.stderr, "_zova_graph_edges") == null);
    try std.testing.expect(std.mem.indexOf(u8, doctor.stderr, "hidden chunk bytes") == null);

    var check = try runCli(&.{ "zova", "check", "--json", "--deep", db_path });
    defer check.deinit();
    try std.testing.expectEqual(@as(u8, 4), check.code);
    var check_json = try parseJson(check.stderr);
    defer check_json.deinit();
    try expectJsonObjectHasInt(check_json.value.object, "issue_counts", "graph");
}

test "cli object-store commands create bind inspect replace and unbind" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "object-store-main.zova");

    var store_one_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_one_path = try testingDbPath(&store_one_buffer, tmp.sub_path[0..], "object-store-one.zova");

    var store_two_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_two_path = try testingDbPath(&store_two_buffer, tmp.sub_path[0..], "object-store-two.zova");

    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
    }

    var create_one = try runCli(&.{ "zova", "object-store", "create", "--json", store_one_path });
    defer create_one.deinit();
    try std.testing.expectEqual(@as(u8, 0), create_one.code);
    var create_one_json = try parseJson(create_one.stdout);
    defer create_one_json.deinit();
    try expectJsonString(create_one_json.value.object, "command", "object-store-create");
    try expectJsonBool(create_one_json.value.object, "created", true);

    var create_two = try runCli(&.{ "zova", "object-store", "create", store_two_path });
    defer create_two.deinit();
    try std.testing.expectEqual(@as(u8, 0), create_two.code);
    try expectContains(create_two.stdout, "object-store-create: ok");

    var bind = try runCli(&.{ "zova", "object-store", "bind", "--json", main_path, store_one_path });
    defer bind.deinit();
    try std.testing.expectEqual(@as(u8, 0), bind.code);
    var bind_json = try parseJson(bind.stdout);
    defer bind_json.deinit();
    try expectJsonString(bind_json.value.object, "command", "object-store-bind");
    try expectJsonBool(bind_json.value.object, "bound", true);

    {
        var db = try zova.Database.open(main_path);
        defer db.deinit();
        _ = try db.putObject("stored in first bound store");
        try std.testing.expectEqual(@as(i64, 0), try countRawRows(&db.sqlite_db, "select count(*) from _zova_objects"));
    }

    {
        var store = try zova.sqlite.Database.open(store_one_path);
        defer store.deinit();
        try std.testing.expectEqual(@as(i64, 1), try countRawRows(&store, "select count(*) from _zova_objects"));
    }

    var info = try runCli(&.{ "zova", "object-store", "info", "--json", main_path });
    defer info.deinit();
    try std.testing.expectEqual(@as(u8, 0), info.code);
    var info_json = try parseJson(info.stdout);
    defer info_json.deinit();
    try expectJsonString(info_json.value.object, "command", "object-store-info");
    try expectJsonBool(info_json.value.object, "bound", true);
    try expectJsonString(info_json.value.object, "path", store_one_path);

    var object_rebind_exists = try runCli(&.{ "zova", "object-store", "bind", "--json", main_path, store_two_path });
    defer object_rebind_exists.deinit();
    try std.testing.expect(object_rebind_exists.code != 0);
    try expectContains(object_rebind_exists.stderr, "BoundStoreExists");
    try std.testing.expect(std.mem.indexOf(u8, object_rebind_exists.stderr, "split required") == null);
    var object_rebind_unbind = try runCli(&.{ "zova", "object-store", "unbind", "--json", main_path });
    defer object_rebind_unbind.deinit();
    try std.testing.expectEqual(@as(u8, 0), object_rebind_unbind.code);

    var replace_bind = try runCli(&.{ "zova", "object-store", "bind", "--json", main_path, store_two_path });
    defer replace_bind.deinit();
    try std.testing.expectEqual(@as(u8, 0), replace_bind.code);
    var replace_bind_json = try parseJson(replace_bind.stdout);
    defer replace_bind_json.deinit();
    try expectJsonString(replace_bind_json.value.object, "command", "object-store-bind");
    try expectJsonString(replace_bind_json.value.object, "path", store_two_path);

    {
        var db = try zova.Database.open(main_path);
        defer db.deinit();
        _ = try db.putObject("stored in second bound store");
    }

    {
        var store = try zova.sqlite.Database.open(store_two_path);
        defer store.deinit();
        try std.testing.expectEqual(@as(i64, 1), try countRawRows(&store, "select count(*) from _zova_objects"));
    }

    var unbind = try runCli(&.{ "zova", "object-store", "unbind", "--json", main_path });
    defer unbind.deinit();
    try std.testing.expectEqual(@as(u8, 0), unbind.code);
    var unbind_json = try parseJson(unbind.stdout);
    defer unbind_json.deinit();
    try expectJsonString(unbind_json.value.object, "command", "object-store-unbind");
    try expectJsonBool(unbind_json.value.object, "bound", false);

    var unbound_info = try runCli(&.{ "zova", "object-store", "info", main_path });
    defer unbound_info.deinit();
    try std.testing.expectEqual(@as(u8, 0), unbound_info.code);
    try expectContains(unbound_info.stdout, "bound: false");
}

test "cli object-store bind and unbind refuse a set whose store is missing, and replace the store once it is back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "object-store-bind-missing-main.zova");

    var old_store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const old_store_path = try testingDbPath(&old_store_buffer, tmp.sub_path[0..], "object-store-bind-old.zova");

    var new_store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const new_store_path = try testingDbPath(&new_store_buffer, tmp.sub_path[0..], "object-store-bind-new.zova");

    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try zova.createObjectStore(old_store_path);
        try db.bindObjectStore(old_store_path);
    }

    const io = std.Io.Threaded.global_single_threaded.io();
    try tmp.dir.rename("object-store-bind-old.zova", tmp.dir, "object-store-bind-away.zova", io);
    try zova.createObjectStore(new_store_path);
    const new_store_before = try fileSha256(new_store_path);

    try expectMissingStoreRefused(&.{ "zova", "object-store", "bind", "--json", main_path, new_store_path }, main_path, "object_store", "object-store-bind-old.zova");
    try expectMissingStoreRefused(&.{ "zova", "object-store", "unbind", "--json", main_path }, main_path, "object_store", "object-store-bind-old.zova");
    try std.testing.expectEqual(new_store_before, try fileSha256(new_store_path));

    try tmp.dir.rename("object-store-bind-away.zova", tmp.dir, "object-store-bind-old.zova", io);
    var rebind_exists = try runCli(&.{ "zova", "object-store", "bind", "--json", main_path, new_store_path });
    defer rebind_exists.deinit();
    try std.testing.expect(rebind_exists.code != 0);
    try expectContains(rebind_exists.stderr, "BoundStoreExists");
    try std.testing.expect(std.mem.indexOf(u8, rebind_exists.stderr, "split required") == null);
    var unbind = try runCli(&.{ "zova", "object-store", "unbind", "--json", main_path });
    defer unbind.deinit();
    try std.testing.expectEqual(@as(u8, 0), unbind.code);

    var bind = try runCli(&.{ "zova", "object-store", "bind", "--json", main_path, new_store_path });
    defer bind.deinit();
    try std.testing.expectEqual(@as(u8, 0), bind.code);

    var bind_json = try parseJson(bind.stdout);
    defer bind_json.deinit();
    try expectJsonString(bind_json.value.object, "command", "object-store-bind");
    try expectJsonString(bind_json.value.object, "path", new_store_path);

    var db = try zova.Database.open(main_path);
    defer db.deinit();
    const id = try db.putObject("stored after the new bind");
    var object = try db.getObject(std.testing.allocator, id);
    defer object.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, "stored after the new bind", object.bytes);
}

test "cli vector-store commands create bind inspect replace and unbind" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "vector-store-main.zova");

    var store_one_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_one_path = try testingDbPath(&store_one_buffer, tmp.sub_path[0..], "vector-store-one.zova");

    var store_two_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_two_path = try testingDbPath(&store_two_buffer, tmp.sub_path[0..], "vector-store-two.zova");

    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
    }

    var create_one = try runCli(&.{ "zova", "vector-store", "create", "--json", store_one_path });
    defer create_one.deinit();
    try std.testing.expectEqual(@as(u8, 0), create_one.code);
    var create_one_json = try parseJson(create_one.stdout);
    defer create_one_json.deinit();
    try expectJsonString(create_one_json.value.object, "command", "vector-store-create");
    try expectJsonBool(create_one_json.value.object, "created", true);

    var create_two = try runCli(&.{ "zova", "vector-store", "create", store_two_path });
    defer create_two.deinit();
    try std.testing.expectEqual(@as(u8, 0), create_two.code);
    try expectContains(create_two.stdout, "vector-store-create: ok");

    var bind = try runCli(&.{ "zova", "vector-store", "bind", "--json", main_path, store_one_path });
    defer bind.deinit();
    try std.testing.expectEqual(@as(u8, 0), bind.code);
    var bind_json = try parseJson(bind.stdout);
    defer bind_json.deinit();
    try expectJsonString(bind_json.value.object, "command", "vector-store-bind");
    try expectJsonBool(bind_json.value.object, "bound", true);

    {
        var db = try zova.Database.open(main_path);
        defer db.deinit();
        try db.createVectorCollection("docs", .{ .dimensions = 2, .metric = .l2 });
        try db.putVector("docs", "v1", .{ .f32 = &.{ 1.0, 2.0 } });
        try std.testing.expectEqual(@as(i64, 0), try countRawRows(&db.sqlite_db, "select count(*) from _zova_vectors"));

        var results = try db.searchVectors(std.testing.allocator, "docs", .{ .f32 = &.{ 1.0, 2.0 } }, 1);
        defer results.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), results.items.len);
        try std.testing.expectEqualStrings("v1", results.items[0].id);
    }

    {
        var store = try zova.sqlite.Database.open(store_one_path);
        defer store.deinit();
        try std.testing.expectEqual(@as(i64, 1), try countRawRows(&store, "select count(*) from _zova_vectors"));
    }

    var info = try runCli(&.{ "zova", "vector-store", "info", "--json", main_path });
    defer info.deinit();
    try std.testing.expectEqual(@as(u8, 0), info.code);
    var info_json = try parseJson(info.stdout);
    defer info_json.deinit();
    try expectJsonString(info_json.value.object, "command", "vector-store-info");
    try expectJsonBool(info_json.value.object, "bound", true);
    try expectJsonString(info_json.value.object, "path", store_one_path);

    var vector_rebind_exists = try runCli(&.{ "zova", "vector-store", "bind", "--json", main_path, store_two_path });
    defer vector_rebind_exists.deinit();
    try std.testing.expect(vector_rebind_exists.code != 0);
    try expectContains(vector_rebind_exists.stderr, "BoundStoreExists");
    try std.testing.expect(std.mem.indexOf(u8, vector_rebind_exists.stderr, "split required") == null);
    var vector_rebind_unbind = try runCli(&.{ "zova", "vector-store", "unbind", "--json", main_path });
    defer vector_rebind_unbind.deinit();
    try std.testing.expectEqual(@as(u8, 0), vector_rebind_unbind.code);

    var replace_bind = try runCli(&.{ "zova", "vector-store", "bind", "--json", main_path, store_two_path });
    defer replace_bind.deinit();
    try std.testing.expectEqual(@as(u8, 0), replace_bind.code);
    var replace_bind_json = try parseJson(replace_bind.stdout);
    defer replace_bind_json.deinit();
    try expectJsonString(replace_bind_json.value.object, "command", "vector-store-bind");
    try expectJsonString(replace_bind_json.value.object, "path", store_two_path);

    {
        var db = try zova.Database.open(main_path);
        defer db.deinit();
        try db.createVectorCollection("images", .{ .dimensions = 2, .metric = .l2 });
        try db.putVector("images", "img-1", .{ .f32 = &.{ 3.0, 4.0 } });
    }

    {
        var store = try zova.sqlite.Database.open(store_two_path);
        defer store.deinit();
        try std.testing.expectEqual(@as(i64, 1), try countRawRows(&store, "select count(*) from _zova_vectors"));
    }

    var unbind = try runCli(&.{ "zova", "vector-store", "unbind", "--json", main_path });
    defer unbind.deinit();
    try std.testing.expectEqual(@as(u8, 0), unbind.code);
    var unbind_json = try parseJson(unbind.stdout);
    defer unbind_json.deinit();
    try expectJsonString(unbind_json.value.object, "command", "vector-store-unbind");
    try expectJsonBool(unbind_json.value.object, "bound", false);

    var unbound_info = try runCli(&.{ "zova", "vector-store", "info", main_path });
    defer unbound_info.deinit();
    try std.testing.expectEqual(@as(u8, 0), unbound_info.code);
    try expectContains(unbound_info.stdout, "bound: false");
}

test "cli split moves existing object and vector storage into bound stores" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var object_main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const object_main_path = try testingDbPath(&object_main_buffer, tmp.sub_path[0..], "split-object-main.zova");

    var object_store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const object_store_path = try testingDbPath(&object_store_buffer, tmp.sub_path[0..], "split-object-store.zova");

    {
        var db = try zova.Database.create(object_main_path);
        defer db.deinit();
        try db.exec("create table documents (object_id blob not null, vector_id text not null, title text not null)");
        const object_id = try db.putObject("cli split object");
        const object_id_hex = try lowerHexAlloc(&object_id);
        defer std.testing.allocator.free(object_id_hex);
        try insertDocument(&db, object_id, "unused", "object metadata stays in main");
        try db.putObjectChunk(zova.objectChunkId("cli split loose chunk"), "cli split loose chunk");
        try db.createGraph("split_objects");
        try db.putGraphNode(.{ .graph_name = "split_objects", .node_id = "doc:object", .kind = "document", .target_type = .record, .target_namespace = "documents", .target_ref = "object metadata stays in main" });
        try db.putGraphNode(.{ .graph_name = "split_objects", .node_id = "object:primary", .kind = "object", .target_type = .object, .target_ref = object_id_hex });
        try db.putGraphEdge(.{ .graph_name = "split_objects", .from_node_id = "doc:object", .edge_type = "has_object", .to_node_id = "object:primary" });
    }

    var object_split = try runCli(&.{ "zova", "split", "--objects", "--json", object_main_path, object_store_path });
    defer object_split.deinit();
    try std.testing.expectEqual(@as(u8, 0), object_split.code);
    var object_json = try parseJson(object_split.stdout);
    defer object_json.deinit();
    const object_root = object_json.value.object;
    try expectJsonString(object_root, "command", "split");
    try expectJsonString(object_root, "role", "objects");
    try expectJsonString(object_root, "main_path", object_main_path);
    try expectJsonString(object_root, "store_path", object_store_path);
    try expectJsonBool(object_root, "created", true);
    try expectJsonBool(object_root, "bound", true);
    try expectJsonBool(object_root, "verified", true);
    try expectJsonObjectHasInt(object_root, "copied", "objects");
    try expectJsonObjectHasInt(object_root, "copied", "chunks");
    try expectJsonObjectHasInt(object_root, "copied", "manifest_rows");
    try expectJsonObjectHasInt(object_root, "cleared", "objects");

    {
        var db = try zova.Database.open(object_main_path);
        defer db.deinit();
        try std.testing.expectEqual(@as(i64, 0), try countRawRows(&db.sqlite_db, "select count(*) from _zova_objects"));
        try std.testing.expectEqual(@as(i64, 1), try countRawRows(&db.sqlite_db, "select count(*) from documents"));
        try std.testing.expect(try db.hasGraphEdge("split_objects", "doc:object", "has_object", "object:primary"));
    }
    {
        var store = try zova.sqlite.Database.open(object_store_path);
        defer store.deinit();
        try std.testing.expectEqual(@as(i64, 1), try countRawRows(&store, "select count(*) from _zova_objects"));
    }
    {
        var check = try runCli(&.{ "zova", "check", "--deep", "--json", object_main_path });
        defer check.deinit();
        try std.testing.expectEqual(@as(u8, 0), check.code);

        var doctor = try runCli(&.{ "zova", "doctor", "--json", object_main_path });
        defer doctor.deinit();
        try std.testing.expectEqual(@as(u8, 0), doctor.code);
    }

    var vector_main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const vector_main_path = try testingDbPath(&vector_main_buffer, tmp.sub_path[0..], "split-vector-main.zova");

    var vector_store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const vector_store_path = try testingDbPath(&vector_store_buffer, tmp.sub_path[0..], "split-vector-store.zova");

    {
        var db = try zova.Database.create(vector_main_path);
        defer db.deinit();
        try db.exec("create table documents (vector_id text not null, title text not null)");
        try db.exec("insert into documents (vector_id, title) values ('doc-a', 'vector metadata stays in main')");
        try db.createVectorCollection("docs", .{ .dimensions = 2, .metric = .l2 });
        try db.putVectors("docs", &.{
            .{ .id = "doc-a", .values = .{ .f32 = &.{ 1.0, 0.0 } } },
            .{ .id = "doc-b", .values = .{ .f32 = &.{ 0.0, 2.0 } } },
        });
        try db.createGraph("split_vectors");
        try db.putGraphNode(.{ .graph_name = "split_vectors", .node_id = "doc:a", .kind = "document", .target_type = .record, .target_namespace = "documents", .target_ref = "doc-a" });
        try db.putGraphNode(.{ .graph_name = "split_vectors", .node_id = "vector:doc-a", .kind = "embedding", .target_type = .vector, .target_namespace = "docs", .target_ref = "doc-a" });
        try db.putGraphEdge(.{ .graph_name = "split_vectors", .from_node_id = "doc:a", .edge_type = "embedded_as", .to_node_id = "vector:doc-a" });
    }

    var vector_split = try runCli(&.{ "zova", "split", "--vectors", "--json", vector_main_path, vector_store_path });
    defer vector_split.deinit();
    try std.testing.expectEqual(@as(u8, 0), vector_split.code);
    var vector_json = try parseJson(vector_split.stdout);
    defer vector_json.deinit();
    const vector_root = vector_json.value.object;
    try expectJsonString(vector_root, "command", "split");
    try expectJsonString(vector_root, "role", "vectors");
    try expectJsonString(vector_root, "main_path", vector_main_path);
    try expectJsonString(vector_root, "store_path", vector_store_path);
    try expectJsonBool(vector_root, "created", true);
    try expectJsonBool(vector_root, "bound", true);
    try expectJsonBool(vector_root, "verified", true);
    try expectJsonObjectHasInt(vector_root, "copied", "vector_collections");
    try expectJsonObjectHasInt(vector_root, "copied", "vectors");
    try expectJsonObjectHasInt(vector_root, "cleared", "vectors");

    {
        var db = try zova.Database.open(vector_main_path);
        defer db.deinit();
        try std.testing.expectEqual(@as(i64, 0), try countRawRows(&db.sqlite_db, "select count(*) from _zova_vectors"));
        try std.testing.expectEqual(@as(i64, 1), try countRawRows(&db.sqlite_db, "select count(*) from documents"));
        var results = try db.searchVectors(std.testing.allocator, "docs", .{ .f32 = &.{ 1.0, 0.0 } }, 1);
        defer results.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("doc-a", results.items[0].id);
        try std.testing.expect(try db.hasGraphEdge("split_vectors", "doc:a", "embedded_as", "vector:doc-a"));
    }
    {
        var check = try runCli(&.{ "zova", "check", "--deep", "--json", vector_main_path });
        defer check.deinit();
        try std.testing.expectEqual(@as(u8, 0), check.code);

        var doctor = try runCli(&.{ "zova", "doctor", "--json", vector_main_path });
        defer doctor.deinit();
        try std.testing.expectEqual(@as(u8, 0), doctor.code);
    }
}

test "cli bind rejects non-empty main storage and split usage errors are bounded" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var object_main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const object_main_path = try testingDbPath(&object_main_buffer, tmp.sub_path[0..], "bind-reject-object-main.zova");

    var object_store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const object_store_path = try testingDbPath(&object_store_buffer, tmp.sub_path[0..], "bind-reject-object-store.zova");

    {
        var db = try zova.Database.create(object_main_path);
        defer db.deinit();
        _ = try db.putObject("existing object requires split");
    }
    try zova.createObjectStore(object_store_path);

    var object_bind = try runCli(&.{ "zova", "object-store", "bind", object_main_path, object_store_path });
    defer object_bind.deinit();
    try std.testing.expectEqual(@as(u8, 3), object_bind.code);
    try expectContains(object_bind.stderr, "split --objects");

    var vector_main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const vector_main_path = try testingDbPath(&vector_main_buffer, tmp.sub_path[0..], "bind-reject-vector-main.zova");

    var vector_store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const vector_store_path = try testingDbPath(&vector_store_buffer, tmp.sub_path[0..], "bind-reject-vector-store.zova");

    {
        var db = try zova.Database.create(vector_main_path);
        defer db.deinit();
        try db.createVectorCollection("docs", .{ .dimensions = 2, .metric = .l2 });
    }
    try zova.createVectorStore(vector_store_path);

    var vector_bind = try runCli(&.{ "zova", "vector-store", "bind", vector_main_path, vector_store_path });
    defer vector_bind.deinit();
    try std.testing.expectEqual(@as(u8, 3), vector_bind.code);
    try expectContains(vector_bind.stderr, "split --vectors");

    const usage_cases = [_][]const []const u8{
        &.{ "zova", "split", object_main_path, object_store_path },
        &.{ "zova", "split", "--objects", "--vectors", object_main_path, object_store_path },
        &.{ "zova", "split", "--objects", object_main_path },
        &.{ "zova", "split", "--objects", object_main_path, object_store_path, "extra" },
        &.{ "zova", "split", "--objects", object_main_path, object_main_path },
        &.{ "zova", "split", "--wat", object_main_path, object_store_path },
    };
    for (usage_cases) |case| {
        var result = try runCli(case);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 2), result.code);
    }
}

test "cli errors keep the detail on one line of text and escape it as JSON" {
    // Windows file names hold none of these characters.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // macOS refuses a file name that is not UTF-8.
    const bad_utf8 = if (builtin.os.tag == .linux) "\xff" else "";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
    const name = "a\"b\\c\nd\x08" ++ bad_utf8 ++ ".zova";
    const store = try testingDbPath(&buffers[1], tmp.sub_path[0..], name);
    {
        try zova.createObjectStore(store);
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try db.bindObjectStore(store);
    }
    try tmp.dir.deleteFile(std.Io.Threaded.global_single_threaded.io(), name);

    var text = try runCli(&.{ "zova", "check", main_path });
    defer text.deinit();
    try expectContains(text.stderr, "a\"b\\c\\x0ad\\x08" ++ bad_utf8 ++ ".zova; if the file was moved");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text.stderr, "\n"));

    var result = try runCli(&.{ "zova", "check", "--json", main_path });
    defer result.deinit();
    try std.testing.expectEqual(text.code, result.code);
    var json = try parseJson(result.stderr);
    defer json.deinit();
    try expectJsonString(json.value.object, "error", "NotZovaDatabase");
    try expectContains(json.value.object.get("message").?.string, "a\"b\\c\nd\x08" ++ (if (bad_utf8.len > 0) "\u{fffd}" else "") ++ ".zova; if the file was moved");
}

test "cli relocate-stores opens a set again whose store files were moved" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();
    var buffers: [5][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
    const objects = try testingDbPath(&buffers[1], tmp.sub_path[0..], "objects.zova");
    const images = try testingDbPath(&buffers[2], tmp.sub_path[0..], "images.zova");
    // The name of a file may contain "=".
    const new_objects = try testingDbPath(&buffers[3], tmp.sub_path[0..], "new=objects.zova");
    const new_images = try testingDbPath(&buffers[4], tmp.sub_path[0..], "new-images.zova");
    {
        try zova.createObjectStore(objects);
        try zova.createVectorStore(images);
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try db.bindObjectStore(objects);
        try db.bindNamedStore(.vector, "images", images);
    }
    try tmp.dir.rename("objects.zova", tmp.dir, "new=objects.zova", io);
    // A copy has another modification time than the last close recorded.
    try tmp.dir.copyFile("images.zova", tmp.dir, "new-images.zova", io, .{});
    try tmp.dir.deleteFile(io, "images.zova");
    {
        const file = try tmp.dir.openFile(io, "new-images.zova", .{ .mode = .read_write });
        defer file.close(io);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(1_000_000_000) } });
    }

    const a = std.testing.allocator;
    const move_objects = try std.fmt.allocPrint(a, "object-store:default={s}", .{new_objects});
    defer a.free(move_objects);
    const move_images = try std.fmt.allocPrint(a, "vector-store:images={s}", .{new_images});
    defer a.free(move_images);

    const usage_cases = [_][]const []const u8{
        &.{ "zova", "relocate-stores" },
        &.{ "zova", "relocate-stores", main_path },
        &.{ "zova", "relocate-stores", "--wat", main_path, move_objects },
        &.{ "zova", "relocate-stores", main_path, new_objects },
        &.{ "zova", "relocate-stores", main_path, "object-store:default=" },
        &.{ "zova", "relocate-stores", main_path, "object-store=x.zova" },
        &.{ "zova", "relocate-stores", main_path, "file-store:default=x.zova" },
        &.{ "zova", "relocate-stores", main_path, "object-store:Bad-Name=x.zova" },
    };
    for (usage_cases) |case| {
        var result = try runCli(case);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 2), result.code);
    }

    // The error names the missing store and the path main has recorded.
    var check = try runCli(&.{ "zova", "check", main_path });
    defer check.deinit();
    try std.testing.expectEqual(@as(u8, 3), check.code);
    try expectContains(check.stderr, "check open failed: NotZovaDatabase: the ");
    try expectContains(check.stderr, "is not at its recorded path ");
    try expectContains(check.stderr, "`zova relocate-stores`; if it is lost, restore a backup, copy what the other files hold with `zova salvage`, or give up the store and all its data with `zova drop-lost-stores`\n");
    // An error that recorded no detail prints its name alone, not the detail
    // that a call on this thread left unread before.
    try std.testing.expectError(error.NotZovaDatabase, zova.Database.open(main_path));
    var no_file = try runCli(&.{ "zova", "check", "missing.zova" });
    defer no_file.deinit();
    try std.testing.expectEqualStrings("check open failed: NotZovaDatabase\n", no_file.stderr);
    var no_file_json = try runCli(&.{ "zova", "check", "--json", "missing.zova" });
    defer no_file_json.deinit();
    try expectContains(no_file_json.stderr, "\"NotZovaDatabase\"");
    try std.testing.expect(std.mem.indexOf(u8, no_file_json.stderr, "message") == null);
    // Reading a detail clears it, also for another error.
    try std.testing.expectError(error.NotZovaDatabase, zova.Database.open(main_path));
    try std.testing.expect(zova.takeErrorDetail(error.Busy) == null);
    try std.testing.expect(zova.takeErrorDetail(error.NotZovaDatabase) == null);

    // One of the two missing stores is not enough.
    var refused = try runCli(&.{ "zova", "relocate-stores", main_path, move_objects });
    defer refused.deinit();
    try std.testing.expectEqual(@as(u8, 3), refused.code);
    try expectContains(refused.stderr, "relocate-stores: failed: NotZovaDatabase");

    var moved = try runCli(&.{ "zova", "relocate-stores", main_path, move_objects, "--json", move_images });
    defer moved.deinit();
    try std.testing.expectEqual(@as(u8, 0), moved.code);
    var json = try parseJson(moved.stdout);
    defer json.deinit();
    try expectJsonString(json.value.object, "command", "relocate-stores");
    try expectJsonString(json.value.object, "main_path", main_path);
    const stores = json.value.object.get("stores").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), stores.len);
    try expectJsonString(stores[0].object, "kind", "object");
    try expectJsonString(stores[0].object, "name", "default");
    try expectJsonString(stores[0].object, "path", new_objects);
    try expectJsonBool(stores[0].object, "proven", true);
    try std.testing.expect(stores[0].object.get("warning") == null);
    try expectJsonString(stores[1].object, "kind", "vector");
    try expectJsonString(stores[1].object, "name", "images");
    try expectJsonBool(stores[1].object, "proven", false);
    try std.testing.expect(stores[1].object.get("warning") != null);

    var info = try runCli(&.{ "zova", "info", main_path });
    defer info.deinit();
    try std.testing.expectEqual(@as(u8, 0), info.code);
    try expectContains(info.stdout, new_objects);
    try expectContains(info.stdout, new_images);

    var again = try runCli(&.{ "zova", "relocate-stores", main_path, move_objects, move_images });
    defer again.deinit();
    try std.testing.expectEqual(@as(u8, 0), again.code);
    try expectContains(again.stdout, "relocate-stores: ok");
    try expectContains(again.stdout, "store: kind=object name=default path=");
}

test "cli drop-lost-stores removes lost stores only with a confirmation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
    const objects = try testingDbPath(&buffers[1], tmp.sub_path[0..], "objects.zova");
    const images = try testingDbPath(&buffers[2], tmp.sub_path[0..], "images.zova");
    {
        try zova.createObjectStore(objects);
        try zova.createVectorStore(images);
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try db.bindObjectStore(objects);
        try db.bindNamedStore(.vector, "images", images);
    }
    try tmp.dir.deleteFile(std.testing.io, "images.zova");

    const store = "vector-store:images";
    for ([_][]const []const u8{
        &.{ "zova", "drop-lost-stores" },
        &.{ "zova", "drop-lost-stores", main_path, "--confirm-data-loss" },
        &.{ "zova", "drop-lost-stores", "--wat", main_path, store, "--confirm-data-loss" },
        &.{ "zova", "drop-lost-stores", main_path, images, "--confirm-data-loss" },
        &.{ "zova", "drop-lost-stores", main_path, "file-store:images", "--confirm-data-loss" },
        &.{ "zova", "drop-lost-stores", main_path, "vector-store:Bad-Name", "--confirm-data-loss" },
        &.{ "zova", "drop-lost-stores", main_path, store, "--confirm-data-loss", "--confirm-data-loss" },
        &.{ "zova", "drop-lost-stores", main_path, store, "--confirm-data-loss", "--relocate" },
        &.{ "zova", "drop-lost-stores", main_path, store, "--confirm-data-loss", "--relocate", "object-store:default" },
        &.{ "zova", "drop-lost-stores", main_path, store, "--confirm-data-loss", "--commit-prepared" },
        &.{ "zova", "drop-lost-stores", main_path, store, "--confirm-data-loss", "--abort-prepared", "0707" },
    }) |case| {
        var result = try runCli(case);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 2), result.code);
    }
    var unconfirmed = try runCli(&.{ "zova", "drop-lost-stores", main_path, store });
    defer unconfirmed.deinit();
    try std.testing.expectEqual(@as(u8, 2), unconfirmed.code);
    try expectContains(unconfirmed.stderr, "--confirm-data-loss");
    try expectContains(unconfirmed.stderr, "backup");

    var there = try runCli(&.{ "zova", "drop-lost-stores", main_path, store, "object-store:default", "--confirm-data-loss" });
    defer there.deinit();
    try expectCliCode(&there, 3);
    try expectContains(there.stderr, "drop-lost-stores: failed: BoundStoreExists");
    try expectContains(there.stderr, objects);

    var dropped = try runCli(&.{ "zova", "drop-lost-stores", "--json", main_path, "--confirm-data-loss", store });
    defer dropped.deinit();
    try expectCliCode(&dropped, 0);
    var json = try parseJson(dropped.stdout);
    defer json.deinit();
    try expectJsonString(json.value.object, "command", "drop-lost-stores");
    const items = json.value.object.get("dropped").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try expectJsonString(items[0].object, "kind", "vector");
    try expectJsonString(items[0].object, "name", "images");
    try expectJsonString(items[0].object, "path", images);

    var check = try runCli(&.{ "zova", "check", "--deep", main_path });
    defer check.deinit();
    try expectCliCode(&check, 0);
    var again = try runCli(&.{ "zova", "drop-lost-stores", main_path, store, "--confirm-data-loss" });
    defer again.deinit();
    try expectCliCode(&again, 3);
    try expectContains(again.stderr, "BoundStoreNotFound");

    try tmp.dir.deleteFile(std.testing.io, "objects.zova");
    var text = try runCli(&.{ "zova", "drop-lost-stores", main_path, "object-store:default", "--confirm-data-loss" });
    defer text.deinit();
    try expectCliCode(&text, 0);
    try expectContains(text.stdout, "dropped: kind=object name=default path=");
    try expectContains(text.stdout, "warning: all data of these stores is given up");
}

test "cli drop-lost-stores refused after it rolled a commit back says so" {
    for ([_]bool{ false, true }) |json| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        const io = std.testing.io;
        var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
        const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
        const objects = try testingDbPath(&buffers[1], tmp.sub_path[0..], "objects.zova");
        const images = try testingDbPath(&buffers[2], tmp.sub_path[0..], "images.zova");
        // The files as a crash leaves them that interrupted a commit of main
        // and `objects`: only main has it. Those of `images` are lost.
        {
            try zova.createObjectStore(objects);
            try zova.createVectorStore(images);
            var db = try zova.Database.create(main_path);
            defer db.deinit();
            try db.exec("create table t(v)");
            try db.bindObjectStore(objects);
            try db.bindNamedStore(.vector, "images", images);
            _ = try db.putObject("before");
            for ([_][2][]const u8{ .{ "objects.zova", "torn-objects" }, .{ "objects.zova-wal", "torn-objects-wal" } }) |copy| try tmp.dir.copyFile(copy[0], tmp.dir, copy[1], io, .{});
            try db.begin();
            try db.exec("insert into t values(1)");
            _ = try db.putObject("torn");
            try db.commit();
            for ([_][2][]const u8{ .{ "main.zova", "torn-main" }, .{ "main.zova-wal", "torn-main-wal" } }) |copy| try tmp.dir.copyFile(copy[0], tmp.dir, copy[1], io, .{});
        }
        while (true) {
            var it = tmp.dir.iterate();
            const name = while (try it.next(io)) |entry| {
                if (entry.kind == .file and !std.mem.startsWith(u8, entry.name, "torn-")) break entry.name;
            } else break;
            try tmp.dir.deleteFile(io, name);
        }
        for ([_][2][]const u8{ .{ "torn-main", "main.zova" }, .{ "torn-main-wal", "main.zova-wal" }, .{ "torn-objects", "objects.zova" }, .{ "torn-objects-wal", "objects.zova-wal" } }) |copy| try tmp.dir.rename(copy[0], tmp.dir, copy[1], io);

        const args = [_][]const u8{ "zova", "drop-lost-stores", main_path, "vector-store:images", "--confirm-data-loss", "--abort-prepared", "11111111111111111111111111111111", "--json" };
        const rolled_back = "a commit that a crash had interrupted was rolled back, and nothing else was changed";
        for ([_]bool{ true, false }) |first| {
            var refused = try runCli(args[0 .. args.len - @intFromBool(!json)]);
            defer refused.deinit();
            errdefer std.debug.print("first={}: {s}{s}\n", .{ first, refused.stdout, refused.stderr });
            try std.testing.expect(refused.code != 0);
            const told = std.mem.indexOf(u8, refused.stdout, rolled_back) != null or std.mem.indexOf(u8, refused.stderr, rolled_back) != null;
            const claims = std.mem.indexOf(u8, refused.stdout, "nothing was changed") != null or std.mem.indexOf(u8, refused.stderr, "nothing was changed") != null;
            try std.testing.expectEqual(first, told);
            try std.testing.expectEqual(!first, claims);
        }
        var dropped = try runCli(args[0..5]);
        defer dropped.deinit();
        try expectCliCode(&dropped, 0);
        var db = try zova.Database.open(main_path);
        defer db.deinit();
        try std.testing.expect(try db.hasObject(zova.objectId("before")));
        try std.testing.expect(!try db.hasObject(zova.objectId("torn")));
    }
}

test "cli drop-lost-stores resolves prepared transactions and saves the new paths of moved stores" {
    const committed = "07070707070707070707070707070707";
    for ([_]bool{ false, true }) |json| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffers: [4][std.fs.max_path_bytes]u8 = undefined;
        const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
        const objects = try testingDbPath(&buffers[1], tmp.sub_path[0..], "objects.zova");
        const images = try testingDbPath(&buffers[2], tmp.sub_path[0..], "images.zova");
        const moved = try testingDbPath(&buffers[3], tmp.sub_path[0..], "moved.zova");
        {
            var db = try zova.Database.create(main_path);
            defer db.deinit();
            try db.exec("create table t(v)");
            try zova.createObjectStore(objects);
            try zova.createVectorStore(images);
            try db.bindNamedStore(.object, "default", objects);
            try db.bindNamedStore(.vector, "images", images);
            try db.beginPreparable(.{ .writes = &.{.main} });
            try db.exec("insert into t values(1)");
            _ = try db.prepareTransaction(@splat(7));
        }
        try tmp.dir.deleteFile(std.testing.io, "images.zova");
        try tmp.dir.rename("objects.zova", tmp.dir, "moved.zova", std.testing.io);
        const relocation = try std.fmt.allocPrint(std.testing.allocator, "object-store:default={s}", .{moved});
        defer std.testing.allocator.free(relocation);
        const args = [_][]const u8{ "zova", "drop-lost-stores", main_path, "vector-store:images", "--confirm-data-loss", "--relocate", relocation, "--commit-prepared", committed, "--json" };

        var undecided = try runCli(args[0..7]);
        defer undecided.deinit();
        try expectCliCode(&undecided, 3);
        errdefer std.debug.print("{s}\n", .{undecided.stderr});
        try expectContains(undecided.stderr, "is busy: prepared transactions are in the way");
        try expectContains(undecided.stderr, committed);

        var dropped = try runCli(args[0 .. args.len - @intFromBool(!json)]);
        defer dropped.deinit();
        try expectCliCode(&dropped, 0);
        if (json) {
            var value = try parseJson(dropped.stdout);
            defer value.deinit();
            const root = value.value.object;
            try std.testing.expectEqual(1, root.get("dropped").?.array.items.len);
            const store = root.get("stores").?.array.items[0].object;
            try expectJsonString(store, "path", moved);
            try std.testing.expect(store.get("proven").?.bool);
            const prepared = root.get("prepared").?.array.items[0].object;
            try expectJsonString(prepared, "id", committed);
            try expectJsonString(prepared, "decision", "commit");
        } else {
            try expectContains(dropped.stdout, "store: kind=object name=default path=");
            try expectContains(dropped.stdout, "proven=true");
            try expectContains(dropped.stdout, "prepared: " ++ committed ++ " decision=commit");
        }
        var db = try zova.Database.open(main_path);
        defer db.deinit();
        try std.testing.expectEqual(.committed, try db.preparedOutcome(@splat(7)));
        var count = try db.sqlite_db.prepare("select count(*) from t");
        defer count.deinit();
        _ = try count.step();
        try std.testing.expectEqual(1, count.columnInt64(0));
    }
}

test "cli graph-store commands create bind inspect repair and unbind" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "graph-store-main.zova");
    var store_one_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_one_path = try testingDbPath(&store_one_buffer, tmp.sub_path[0..], "graph-store-one.zova");
    var store_two_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_two_path = try testingDbPath(&store_two_buffer, tmp.sub_path[0..], "graph-store-two.zova");

    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
    }

    var unbound_info = try runCli(&.{ "zova", "graph-store", "info", main_path });
    defer unbound_info.deinit();
    try std.testing.expectEqual(@as(u8, 0), unbound_info.code);
    try expectContains(unbound_info.stdout, "graph-store-info: ok");
    try expectContains(unbound_info.stdout, "bound: false");

    var create_one = try runCli(&.{ "zova", "graph-store", "create", "--json", store_one_path });
    defer create_one.deinit();
    try std.testing.expectEqual(@as(u8, 0), create_one.code);
    var create_json = try parseJson(create_one.stdout);
    defer create_json.deinit();
    try expectJsonString(create_json.value.object, "command", "graph-store-create");
    try expectJsonBool(create_json.value.object, "created", true);

    var bind = try runCli(&.{ "zova", "graph-store", "bind", "--json", main_path, store_one_path });
    defer bind.deinit();
    try std.testing.expectEqual(@as(u8, 0), bind.code);
    var bind_json = try parseJson(bind.stdout);
    defer bind_json.deinit();
    try expectJsonString(bind_json.value.object, "command", "graph-store-bind");
    try expectJsonString(bind_json.value.object, "path", store_one_path);
    try expectJsonBool(bind_json.value.object, "bound", true);

    const io = std.Io.Threaded.global_single_threaded.io();
    try tmp.dir.rename("graph-store-one.zova", tmp.dir, "graph-store-away.zova", io);
    try zova.createGraphStore(store_two_path);
    try expectMissingStoreRefused(&.{ "zova", "graph-store", "bind", "--json", main_path, store_two_path }, main_path, "graph_store", "graph-store-one.zova");
    try expectMissingStoreRefused(&.{ "zova", "graph-store", "unbind", "--json", main_path }, main_path, "graph_store", "graph-store-one.zova");
    try tmp.dir.rename("graph-store-away.zova", tmp.dir, "graph-store-one.zova", io);

    var graph_rebind_exists = try runCli(&.{ "zova", "graph-store", "bind", "--json", main_path, store_two_path });
    defer graph_rebind_exists.deinit();
    try std.testing.expect(graph_rebind_exists.code != 0);
    try expectContains(graph_rebind_exists.stderr, "BoundStoreExists");
    try std.testing.expect(std.mem.indexOf(u8, graph_rebind_exists.stderr, "split required") == null);
    var graph_rebind_unbind = try runCli(&.{ "zova", "graph-store", "unbind", "--json", main_path });
    defer graph_rebind_unbind.deinit();
    try std.testing.expectEqual(@as(u8, 0), graph_rebind_unbind.code);

    var repair = try runCli(&.{ "zova", "graph-store", "bind", "--json", main_path, store_two_path });
    defer repair.deinit();
    try std.testing.expectEqual(@as(u8, 0), repair.code);
    var repair_json = try parseJson(repair.stdout);
    defer repair_json.deinit();
    try expectJsonString(repair_json.value.object, "path", store_two_path);

    var info = try runCli(&.{ "zova", "graph-store", "info", "--json", main_path });
    defer info.deinit();
    try std.testing.expectEqual(@as(u8, 0), info.code);
    var info_json = try parseJson(info.stdout);
    defer info_json.deinit();
    try expectJsonString(info_json.value.object, "command", "graph-store-info");
    try expectJsonString(info_json.value.object, "path", store_two_path);
    try expectJsonBool(info_json.value.object, "bound", true);

    var unbind = try runCli(&.{ "zova", "graph-store", "unbind", "--json", main_path });
    defer unbind.deinit();
    try std.testing.expectEqual(@as(u8, 0), unbind.code);
    var unbind_json = try parseJson(unbind.stdout);
    defer unbind_json.deinit();
    try expectJsonString(unbind_json.value.object, "command", "graph-store-unbind");
    try expectJsonBool(unbind_json.value.object, "bound", false);
}

test "cli graph-store text success output follows store contracts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "graph-store-text-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "graph-store-text.zova");
    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
    }

    var create = try runCli(&.{ "zova", "graph-store", "create", store_path });
    defer create.deinit();
    const store_line = try std.fmt.allocPrint(std.testing.allocator, "path: {s}\n", .{store_path});
    defer std.testing.allocator.free(store_line);
    const main_line = try std.fmt.allocPrint(std.testing.allocator, "main_path: {s}\n", .{main_path});
    defer std.testing.allocator.free(main_line);
    try std.testing.expectEqual(@as(u8, 0), create.code);
    try expectContains(create.stdout, "graph-store-create: ok\n");
    try expectContains(create.stdout, store_line);
    try expectContains(create.stdout, "created: true\n");
    try expectContains(create.stdout, "bound: true\n");

    var bind = try runCli(&.{ "zova", "graph-store", "bind", main_path, store_path });
    defer bind.deinit();
    try std.testing.expectEqual(@as(u8, 0), bind.code);
    try expectContains(bind.stdout, "graph-store-bind: ok\n");
    try expectContains(bind.stdout, main_line);
    try expectContains(bind.stdout, store_line);
    try expectContains(bind.stdout, "store_id: ");
    try expectContains(bind.stdout, "bound: true\n");

    var info = try runCli(&.{ "zova", "graph-store", "info", main_path });
    defer info.deinit();
    try std.testing.expectEqual(@as(u8, 0), info.code);
    try expectContains(info.stdout, "graph-store-info: ok\n");
    try expectContains(info.stdout, main_line);
    try expectContains(info.stdout, store_line);
    try expectContains(info.stdout, "store_id: ");
    try expectContains(info.stdout, "bound: true\n");

    var unbind = try runCli(&.{ "zova", "graph-store", "unbind", main_path });
    defer unbind.deinit();
    try std.testing.expectEqual(@as(u8, 0), unbind.code);
    try expectContains(unbind.stdout, "graph-store-unbind: ok\n");
    try expectContains(unbind.stdout, main_line);
    try expectContains(unbind.stdout, "bound: false\n");
}

test "cli split graphs moves graph storage and reports exact counts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "split-graph-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "split-graph-store.zova");

    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try db.createGraph("one");
        try db.createGraph("two");
        try db.putGraphNodes(&.{
            .{ .graph_name = "one", .node_id = "a", .kind = "item", .target_type = .external, .target_ref = "a" },
            .{ .graph_name = "one", .node_id = "b", .kind = "item", .target_type = .external, .target_ref = "b" },
            .{ .graph_name = "two", .node_id = "c", .kind = "item", .target_type = .external, .target_ref = "c" },
            .{ .graph_name = "two", .node_id = "d", .kind = "item", .target_type = .external, .target_ref = "d" },
        });
        try db.putGraphEdges(&.{
            .{ .graph_name = "one", .from_node_id = "a", .edge_type = "next", .to_node_id = "b" },
            .{ .graph_name = "two", .from_node_id = "c", .edge_type = "next", .to_node_id = "d" },
            .{ .graph_name = "two", .from_node_id = "d", .edge_type = "next", .to_node_id = "c" },
        });
    }

    var split = try runCli(&.{ "zova", "split", "--graphs", "--json", main_path, store_path });
    defer split.deinit();
    try std.testing.expectEqual(@as(u8, 0), split.code);
    var parsed = try parseJson(split.stdout);
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(usize, 14), root.count());
    try expectJsonString(root, "name", "default");
    try expectJsonInt(root, "cli_json_version", 1);
    try expectJsonString(root, "status", "ok");
    try expectJsonString(root, "command", "split");
    try expectJsonString(root, "role", "graphs");
    try expectJsonString(root, "main_path", main_path);
    try expectJsonString(root, "store_path", store_path);
    try expectJsonBool(root, "created", true);
    try expectJsonBool(root, "bound", true);
    try expectJsonBool(root, "verified", true);
    try std.testing.expectEqual(@as(usize, 64), root.get("store_id").?.string.len);
    try std.testing.expectEqual(@as(usize, 64), root.get("bound_set_id").?.string.len);
    const copied = root.get("copied").?.object;
    try std.testing.expectEqual(@as(usize, 3), copied.count());
    try expectJsonInt(copied, "graphs", 2);
    try expectJsonInt(copied, "nodes", 4);
    try expectJsonInt(copied, "edges", 3);
    const cleared = root.get("cleared").?.object;
    try std.testing.expectEqual(@as(usize, 3), cleared.count());
    try expectJsonInt(cleared, "graphs", 2);
    try expectJsonInt(cleared, "nodes", 4);
    try expectJsonInt(cleared, "edges", 3);

    var db = try zova.Database.open(main_path);
    defer db.deinit();
    try std.testing.expect(try db.hasGraphEdge("two", "d", "next", "c"));
    try std.testing.expectEqual(@as(i64, 0), try countRawRows(&db.sqlite_db, "select count(*) from main._zova_graphs"));
}

test "cli split graphs text output reports exact labels and counts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "split-graph-text-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "split-graph-text-store.zova");
    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try db.createGraph("graph");
        try db.putGraphNodes(&.{
            .{ .graph_name = "graph", .node_id = "a", .kind = "item", .target_type = .external, .target_ref = "a" },
            .{ .graph_name = "graph", .node_id = "b", .kind = "item", .target_type = .external, .target_ref = "b" },
        });
        try db.putGraphEdge(.{ .graph_name = "graph", .from_node_id = "a", .edge_type = "next", .to_node_id = "b" });
    }
    var split = try runCli(&.{ "zova", "split", "--graphs", main_path, store_path });
    defer split.deinit();
    const main_line = try std.fmt.allocPrint(std.testing.allocator, "main_path: {s}\n", .{main_path});
    defer std.testing.allocator.free(main_line);
    const store_line = try std.fmt.allocPrint(std.testing.allocator, "store_path: {s}\n", .{store_path});
    defer std.testing.allocator.free(store_line);
    try std.testing.expectEqual(@as(u8, 0), split.code);
    try expectContains(split.stdout, "split: ok\n");
    try expectContains(split.stdout, "role: graphs\nname: default\n");
    try expectContains(split.stdout, main_line);
    try expectContains(split.stdout, store_line);
    try expectContains(split.stdout, "copied_graphs: 1\n");
    try expectContains(split.stdout, "copied_nodes: 2\n");
    try expectContains(split.stdout, "copied_edges: 1\n");
    try expectContains(split.stdout, "cleared_graphs: 1\n");
    try expectContains(split.stdout, "cleared_nodes: 2\n");
    try expectContains(split.stdout, "cleared_edges: 1\n");
    try expectContains(split.stdout, "verified: true\n");
}

test "cli graph-store validates usage migration and store roles" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "graph-bind-main.zova");
    var graph_store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const graph_store_path = try testingDbPath(&graph_store_buffer, tmp.sub_path[0..], "graph-bind-store.zova");
    var invalid_store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const invalid_store_path = try testingDbPath(&invalid_store_buffer, tmp.sub_path[0..], "object-not-graph.zova");
    var empty_main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const empty_main_path = try testingDbPath(&empty_main_buffer, tmp.sub_path[0..], "graph-bind-empty-main.zova");

    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try db.createGraph("existing");
    }
    {
        var db = try zova.Database.create(empty_main_path);
        defer db.deinit();
    }
    try zova.createGraphStore(graph_store_path);
    try zova.createObjectStore(invalid_store_path);

    var migration = try runCli(&.{ "zova", "graph-store", "bind", main_path, graph_store_path });
    defer migration.deinit();
    try std.testing.expectEqual(@as(u8, 3), migration.code);
    try expectContains(migration.stderr, "split --graphs");

    var invalid = try runCli(&.{ "zova", "graph-store", "bind", "--json", empty_main_path, invalid_store_path });
    defer invalid.deinit();
    try std.testing.expectEqual(@as(u8, 3), invalid.code);
    var invalid_json = try parseJson(invalid.stderr);
    defer invalid_json.deinit();
    try expectJsonString(invalid_json.value.object, "command", "graph-store-bind");

    const usage_cases = [_][]const []const u8{
        &.{ "zova", "graph-store" },
        &.{ "zova", "graph-store", "bind", main_path },
        &.{ "zova", "graph-store", "info", main_path, graph_store_path },
        &.{ "zova", "split", "--graphs", "--objects", main_path, graph_store_path },
        &.{ "zova", "split", "--graphs", main_path, main_path },
    };
    for (usage_cases) |case| {
        var result = try runCli(case);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 2), result.code);
    }

    var missing = try runCli(&.{ "zova", "graph-store", "bind", empty_main_path, "missing-graph-store.zova" });
    defer missing.deinit();
    try std.testing.expectEqual(@as(u8, 3), missing.code);
}

test "cli doctor and check report healthy bound object stores" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "bound-health-main.zova");

    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "bound-health-objects.zova");

    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try zova.createObjectStore(store_path);
        try db.bindObjectStore(store_path);
        _ = try db.putObject("bound store diagnostic object");
    }

    var doctor = try runCli(&.{ "zova", "doctor", "--json", main_path });
    defer doctor.deinit();
    try std.testing.expectEqual(@as(u8, 0), doctor.code);
    var doctor_json = try parseJson(doctor.stdout);
    defer doctor_json.deinit();
    const doctor_root = doctor_json.value.object;
    try expectJsonString(doctor_root, "status", "ok");
    try expectJsonInt(doctor_root, "issue_count", 0);
    try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(doctor_root, "issue_counts", "bound_store"));
    try std.testing.expect(std.mem.indexOf(u8, doctor.stdout, "bound store diagnostic object") == null);

    var check = try runCli(&.{ "zova", "check", "--deep", "--json", main_path });
    defer check.deinit();
    try std.testing.expectEqual(@as(u8, 0), check.code);
    var check_json = try parseJson(check.stdout);
    defer check_json.deinit();
    const check_root = check_json.value.object;
    try expectJsonString(check_root, "status", "ok");
    try expectJsonInt(check_root, "issue_count", 0);
    try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(check_root, "issue_counts", "bound_store"));
    try std.testing.expect((try jsonObjectInt(check_root, "checked", "objects")) > 0);
}

test "cli salvage and vector inspection read a bound vector store" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "bound-vectors.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "bound-vectors-store.zova");
    var destination_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const destination_path = try testingDbPath(&destination_buffer, tmp.sub_path[0..], "bound-vectors-salvaged.zova");
    {
        try zova.createVectorStore(store_path);
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try db.bindVectorStore(store_path);
        try db.exec("create table t(x)");
        try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        for (0..20) |index| {
            var id_buffer: [16]u8 = undefined;
            const id = try std.fmt.bufPrint(&id_buffer, "vec-{d}", .{index});
            const value: f32 = @floatFromInt(index);
            try db.begin();
            try db.exec("insert into t values (1)");
            try db.putVector("v", id, .{ .f32 = &.{ value, 1 } });
            try db.commit();
        }
    }

    var dry_run = try runCli(&.{ "zova", "salvage", "--dry-run", "--json", main_path });
    defer dry_run.deinit();
    try expectCliCode(&dry_run, 0);
    var dry_json = try parseJson(dry_run.stdout);
    defer dry_json.deinit();
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(dry_json.value.object, "recoverable", "vector_collections"));
    try std.testing.expectEqual(@as(i64, 20), try jsonObjectInt(dry_json.value.object, "recoverable", "vectors"));

    var salvage = try runCli(&.{ "zova", "salvage", "--json", main_path, destination_path });
    defer salvage.deinit();
    try expectCliCode(&salvage, 0);
    var json = try parseJson(salvage.stdout);
    defer json.deinit();
    const root = json.value.object;
    try expectJsonString(root, "status", "ok");
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(root, "copied", "vector_collections"));
    try std.testing.expectEqual(@as(i64, 20), try jsonObjectInt(root, "copied", "vectors"));
    try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(root, "skipped", "vectors"));

    var destination = try zova.Database.open(destination_path);
    defer destination.deinit();
    var vector = try destination.getVector(std.testing.allocator, "v", "vec-7");
    defer vector.deinit(std.testing.allocator);

    var vectors = try runCli(&.{ "zova", "vectors", "--json", main_path });
    defer vectors.deinit();
    try expectCliCode(&vectors, 0);
    try expectContains(vectors.stdout, "\"v\"");
    try expectContains(vectors.stdout, "\"vector_count\": 20");

    var collection = try runCli(&.{ "zova", "vector-collection", "--json", main_path, "v" });
    defer collection.deinit();
    try expectCliCode(&collection, 0);
    try expectContains(collection.stdout, "\"vec-0\"");
}

test "cli salvage dry run and object inspection read a bound object store" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "bound-objects.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "bound-objects-store.zova");
    {
        try zova.createObjectStore(store_path);
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try db.bindObjectStore(store_path);
        _ = try db.putObject("first object");
        _ = try db.putObject("second object!");
    }

    var dry_run = try runCli(&.{ "zova", "salvage", "--dry-run", "--json", main_path });
    defer dry_run.deinit();
    try expectCliCode(&dry_run, 0);
    var json = try parseJson(dry_run.stdout);
    defer json.deinit();
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(json.value.object, "recoverable", "objects"));

    // The ids come from the store file, which holds the object tables.
    const object_id = try queryText(store_path, "select lower(hex(object_id)) from _zova_objects order by size_bytes desc limit 1");
    defer std.testing.allocator.free(object_id);
    const chunk_id = try queryText(store_path, "select lower(hex(chunk_hash)) from _zova_chunks order by hex(chunk_hash) limit 1");
    defer std.testing.allocator.free(chunk_id);

    var objects = try runCli(&.{ "zova", "objects", "--json", main_path });
    defer objects.deinit();
    try expectCliCode(&objects, 0);
    var objects_json = try parseJson(objects.stdout);
    defer objects_json.deinit();
    try expectJsonArrayLen(objects_json.value.object, "objects", 2);
    try expectContains(objects.stdout, object_id);

    var object = try runCli(&.{ "zova", "object", "--json", main_path, object_id });
    defer object.deinit();
    try expectCliCode(&object, 0);
    var object_json = try parseJson(object.stdout);
    defer object_json.deinit();
    try expectJsonString(object_json.value.object, "object_id", object_id);
    try expectJsonArrayLen(object_json.value.object, "manifest", 1);

    var chunks = try runCli(&.{ "zova", "chunks", "--json", main_path });
    defer chunks.deinit();
    try expectCliCode(&chunks, 0);
    var chunks_json = try parseJson(chunks.stdout);
    defer chunks_json.deinit();
    try expectJsonArrayLen(chunks_json.value.object, "chunks", 2);
    try expectContains(chunks.stdout, chunk_id);

    var chunk = try runCli(&.{ "zova", "chunk", "--json", main_path, chunk_id });
    defer chunk.deinit();
    try expectCliCode(&chunk, 0);
    var chunk_json = try parseJson(chunk.stdout);
    defer chunk_json.deinit();
    try expectJsonString(chunk_json.value.object, "chunk_hash", chunk_id);
    try expectJsonArrayLen(chunk_json.value.object, "references", 1);

    var stats = try runCli(&.{ "zova", "stats", "--json", main_path });
    defer stats.deinit();
    try expectCliCode(&stats, 0);
    var stats_json = try parseJson(stats.stdout);
    defer stats_json.deinit();
    try std.testing.expectEqual(@as(i64, 14), try jsonObjectInt(stats_json.value.object, "objects", "size_max"));
    try std.testing.expectEqual(@as(i64, 12), try jsonObjectInt(stats_json.value.object, "chunks", "size_min"));
    try expectJsonArrayLen(stats_json.value.object, "top_objects", 2);
    try expectJsonArrayLen(stats_json.value.object, "top_chunks", 2);
}

/// A main file bound to a vector store, with CWAL enabled and one
/// cross-file commit, closed. `error.SkipZigTest` in builds without CWAL.
fn createCwalSet(main_path: [:0]const u8, store_path: [:0]const u8) !void {
    try zova.createVectorStore(store_path);
    var db = try zova.Database.create(main_path);
    defer db.deinit();
    try db.bindVectorStore(store_path);
    try db.exec("create table t(x)");
    try db.createVectorCollection("docs", .{ .dimensions = 2, .metric = .l2 });
    try db.begin();
    try db.exec("insert into t values (1)");
    try db.putVector("docs", "a", .{ .f32 = &.{ 1, 2 } });
    try db.commit();
}

/// Run `sql` on a store file of a closed set with plain SQLite, and change
/// main's time as well, as a restore of the whole set does. An open refuses
/// a set of which only a store file was changed since its last close (#631);
/// a test of what comes after that check must get past it.
fn changeStoreFile(main_path: [:0]const u8, store_path: [:0]const u8, sql: [:0]const u8) !void {
    {
        var store = try zova.sqlite.Database.openWithFlags(store_path, .read_write);
        defer store.deinit();
        try store.exec(sql);
    }
    const io = defaultIo();
    const main = try std.Io.Dir.cwd().openFile(io, main_path, .{ .mode = .read_write });
    defer main.close(io);
    try main.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(1_000_000_000) } });
}

/// Damage that `quick_check` does not see: the index entry of the store's
/// epoch now names a row that is not there, so SQLite reports a read of the
/// epoch as Corrupt.
fn damageEpoch(main_path: [:0]const u8, store_path: [:0]const u8, key: []const u8) !void {
    const offset, const page_size = place: {
        var store = try zova.sqlite.Database.openWithFlags(store_path, .read_only);
        defer store.deinit();
        var stmt = try store.prepare("select (rootpage - 1) * page_size, page_size from sqlite_schema, pragma_page_size where name = 'sqlite_autoindex__zova_meta_1'");
        defer stmt.deinit();
        try std.testing.expectEqual(.row, try stmt.step());
        break :place .{ @as(u64, @intCast(stmt.columnInt64(0))), @as(usize, @intCast(stmt.columnInt64(1))) };
    };
    const io = defaultIo();
    {
        const file = try std.Io.Dir.cwd().openFile(io, store_path, .{ .mode = .read_write });
        defer file.close(io);
        var page: [65536]u8 = undefined;
        try std.testing.expectEqual(page_size, try file.readPositionalAll(io, page[0..page_size], offset));
        const entry = std.mem.indexOf(u8, page[0..page_size], key) orelse return error.NoIndexEntry;
        try file.writePositionalAll(io, &.{0x7e}, offset + entry + key.len);
    }
    try changeStoreFile(main_path, store_path, "select 1");
}

/// Damage in the table itself: the value of `key` is long, and the chain of
/// pages that holds it is broken.
fn breakEpochValue(main_path: [:0]const u8, store_path: [:0]const u8, key: []const u8) !void {
    {
        var store = try zova.sqlite.Database.openWithFlags(store_path, .read_write);
        defer store.deinit();
        var buffer: [128]u8 = undefined;
        try store.exec(try std.fmt.bufPrintSentinel(&buffer, "update _zova_meta set value = replace(hex(zeroblob(50000)), '0', '7') where key = '{s}'", .{key}, 0));
    }
    const io = defaultIo();
    const file = try std.Io.Dir.cwd().openFile(io, store_path, .{ .mode = .read_write });
    defer file.close(io);
    var header: [2]u8 = undefined;
    _ = try file.readPositionalAll(io, &header, 16);
    const stored = std.mem.readInt(u16, &header, .big);
    const page_size: usize = if (stored == 1) 65536 else stored;
    var page: [65536]u8 = undefined;
    var offset: u64 = 0;
    // The first bytes of such a page name the next one.
    while (try file.readPositionalAll(io, page[0..page_size], offset) == page_size) : (offset += page_size) {
        if (!std.mem.allEqual(u8, page[4..page_size], '7')) continue;
        try file.writePositionalAll(io, &.{ 0x7f, 0xff, 0xff, 0xff }, offset);
        return changeStoreFile(main_path, store_path, "select 1");
    }
    return error.NoOverflowPage;
}

/// Until file times move on: a clean close's stamp cannot see a same-size
/// write in its own clock tick, 15.6 ms on Windows (`FileStamp` in
/// src/cwal/cwal.zig), and the next open then skips the markers.
fn waitFileTick() !void {
    try std.Io.sleep(defaultIo(), .fromMilliseconds(50), .awake);
}

/// The `commit_protocol` object of a check or doctor JSON report on a CWAL
/// set whose two members both carry the last cross-file commit's marker.
fn expectCwalReport(root: std.json.ObjectMap, writer_present: bool) !void {
    const value = root.get("commit_protocol") orelse return error.MissingJsonField;
    const state = value.object;
    try expectJsonString(state, "mode", "cwal");
    try expectJsonString(state, "handle", "reader");
    try expectJsonBool(state, "writer_present", writer_present);
    try expectJsonBool(state, "window_open", false);
    try expectJsonBool(state, "broken", false);
    try expectJsonBool(state, "torn", false);
    const members = (state.get("members") orelse return error.MissingJsonField).array.items;
    try std.testing.expectEqual(@as(usize, 2), members.len);
    try expectJsonString(members[0].object, "schema", "main");
    try expectJsonString(members[1].object, "schema", "vector_store");
    const txn = members[0].object.get("marker_txn").?.integer;
    try std.testing.expect(txn > 0);
    for (members) |member| {
        try expectJsonInt(member.object, "marker_txn", txn);
        try expectJsonInt(member.object, "marker_mask", 0b11);
    }
}

test "cli doctor compares no epochs on a CWAL set" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "cwal-epoch-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "cwal-epoch-vectors.zova");
    try createCwalSet(main_path, store_path);
    {
        // Under CWAL the store keeps the epoch; main's row is not kept (#310).
        var db = try zova.Database.open(main_path);
        defer db.deinit();
        try db.putVector("docs", "b", .{ .f32 = &.{ 3, 4 } });
        var stores = try db.listStores(std.testing.allocator);
        defer stores.deinit(std.testing.allocator);
        var row = try db.prepare("select epoch from main._zova_bound_stores");
        defer row.deinit();
        try std.testing.expect(try row.step() == .row);
        try std.testing.expect(@as(u64, @intCast(row.columnInt64(0))) < stores.items[0].epoch);
    }
    {
        var doctor = try runCli(&.{ "zova", "doctor", "--json", main_path });
        defer doctor.deinit();
        try expectCliCode(&doctor, 0);
        var json = try parseJson(doctor.stdout);
        defer json.deinit();
        try expectJsonString(json.value.object, "status", "ok");
        try expectJsonInt(json.value.object, "issue_count", 0);
        try std.testing.expectEqual(@as(usize, 0), (try jsonWarnings(json.value.object)).len);
    }
}

test "cli inspects a CWAL set as a reader beside its writer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "cwal-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "cwal-vectors.zova");
    var backup_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const backup_path = try testingDbPath(&backup_buffer, tmp.sub_path[0..], "cwal-backup.zova");
    try createCwalSet(main_path, store_path);

    // The application's handle: the set's only writer.
    var writer = try zova.Database.open(main_path);
    var writer_open = true;
    defer if (writer_open) writer.deinit();
    try std.testing.expect(writer.cwal_conn != null);
    // A write on both members: the handle pins SQLite's write lock on each,
    // and every command below runs in this process beside the pins.
    try writer.begin();
    try writer.exec("insert into t values (3)");
    try writer.putVector("docs", "b", .{ .f32 = &.{ 3, 4 } });
    try writer.commit();
    for ([_][:0]const u8{ main_path, store_path }) |path| _ = try zova.probeDatabaseFormat(path);

    var info = try runCli(&.{ "zova", "info", main_path });
    defer info.deinit();
    try expectCliCode(&info, 0);

    var check = try runCli(&.{ "zova", "check", main_path });
    defer check.deinit();
    try expectCliCode(&check, 0);

    var deep = try runCli(&.{ "zova", "check", "--deep", "--json", main_path });
    defer deep.deinit();
    try expectCliCode(&deep, 0);
    var deep_json = try parseJson(deep.stdout);
    defer deep_json.deinit();
    try expectCwalReport(deep_json.value.object, true);

    var doctor = try runCli(&.{ "zova", "doctor", "--json", main_path });
    defer doctor.deinit();
    try expectCliCode(&doctor, 0);
    var doctor_json = try parseJson(doctor.stdout);
    defer doctor_json.deinit();
    try expectCwalReport(doctor_json.value.object, true);

    var doctor_text = try runCli(&.{ "zova", "doctor", main_path });
    defer doctor_text.deinit();
    try expectCliCode(&doctor_text, 0);
    try expectContains(doctor_text.stdout, "commit_protocol: cwal\n");
    try expectContains(doctor_text.stdout, "cwal_writer_present: true\n");
    try expectContains(doctor_text.stdout, "cwal_member: main slot=0 marker_txn=");

    var backup = try runCli(&.{ "zova", "backup", main_path, backup_path });
    defer backup.deinit();
    try expectCliCode(&backup, 0);

    // None of them took the writer role from the application.
    try writer.exec("insert into t values (2)");
    for ([_]zova.CheckpointMode{ .passive, .full, .restart, .truncate }) |mode| {
        const done = try writer.checkpoint(mode);
        for (done.members()) |member| try std.testing.expect(!member.busy);
    }
    writer.deinit();
    writer_open = false;

    var closed = try runCli(&.{ "zova", "doctor", "--json", main_path });
    defer closed.deinit();
    try expectCliCode(&closed, 0);
    var closed_json = try parseJson(closed.stdout);
    defer closed_json.deinit();
    try expectCwalReport(closed_json.value.object, false);
}

test "cli status commands of a CWAL set need no free writer slot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "slots.zova");
    {
        var db = try zova.Database.create(db_path);
        defer db.deinit();
        try db.exec("create table t(id integer primary key, v)");
        try db.trackTable("t", .{ .keys = 1000, .bytes = 1 << 20 });
    }
    var enable = try runCli(&.{ "zova", "replication", "enable", db_path });
    defer enable.deinit();
    try expectCliCode(&enable, 0);

    // The application holds every writer slot.
    var writers: [64]zova.Database = undefined;
    var open: usize = 0;
    defer for (writers[0..open]) |*writer| writer.deinit();
    while (open < writers.len) : (open += 1) writers[open] = try zova.Database.open(db_path);
    try std.testing.expectError(error.Busy, zova.Database.open(db_path));

    for ([_][]const []const u8{
        &.{ "zova", "replication", "status", db_path },
        &.{ "zova", "replication", "token", db_path },
        &.{ "zova", "tracking", "status", db_path },
        &.{ "zova", "tracking", "status", db_path, "t" },
        &.{ "zova", "index", "status", db_path },
    }) |args| {
        var result = try runCli(args);
        defer result.deinit();
        try expectCliCode(&result, 0);
    }
}

test "cli inspects extensions of a CWAL set as a reader beside its writer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "cwal-ext-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "cwal-ext-vectors.zova");

    // A WAL set with an installed extension the CLI cannot load, so check
    // and doctor take their extension-inspection fallback.
    try zova.createVectorStore(store_path);
    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try db.bindVectorStore(store_path);
        try db.exec("create table t(x)");
    }
    {
        var raw = try zova.sqlite.Database.open(main_path);
        defer raw.deinit();
        try raw.exec(
            \\insert into _zova_extensions
            \\  (name, version, storage_prefix, zova_abi_min, capabilities, required, installed_at_unix, manifest_json)
            \\values ('test', '0.1.0', '_zova_ext_test_', '2.0.0-alpha.5', 'sql', 1, 0, '')
        );
        try raw.exec("create table _zova_ext_test_meta (key text primary key, value text not null)");
    }

    // The application's handle, the set's only writer, opened without
    // running extension hooks.
    var writer = try zova.Database.openForExtensionUpgradeWithExtensions(main_path, .{}, zova.bundledExtensionRegistry());
    defer writer.deinit();

    var list = try runCli(&.{ "zova", "extension", "list", "--json", main_path });
    defer list.deinit();
    try expectCliCode(&list, 0);
    var list_json = try parseJson(list.stdout);
    defer list_json.deinit();
    try expectJsonArrayLen(list_json.value.object, "extensions", 1);

    var info = try runCli(&.{ "zova", "extension", "info", "--json", main_path, "test" });
    defer info.deinit();
    try expectCliCode(&info, 0);
    var info_json = try parseJson(info.stdout);
    defer info_json.deinit();
    const extension_value = info_json.value.object.get("extension") orelse return error.MissingJsonField;
    try expectJsonString(extension_value.object, "name", "test");

    var doctor = try runCli(&.{ "zova", "doctor", "--json", main_path });
    defer doctor.deinit();
    try expectCliCode(&doctor, 4);
    var doctor_json = try parseJson(doctor.stderr);
    defer doctor_json.deinit();
    try expectJsonObjectHasInt(doctor_json.value.object, "issue_counts", "extension");
    try expectContains(doctor.stderr, "ExtensionUnavailable");

    var check = try runCli(&.{ "zova", "check", "--json", "--deep", main_path });
    defer check.deinit();
    try expectCliCode(&check, 4);
    var check_json = try parseJson(check.stderr);
    defer check_json.deinit();
    try expectJsonObjectHasInt(check_json.value.object, "issue_counts", "extension");
    try expectContains(check.stderr, "ExtensionUnavailable");

    // None of them took the writer role from the application.
    try writer.exec("insert into t values (1)");
}

test "cli doctor, check, info and stats refuse a set whose members' journal modes differ and change no file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "mixed-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "mixed-objects.zova");
    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try zova.createObjectStore(store_path);
        try db.bindObjectStore(store_path);
        _ = try db.putObject("object");
    }
    // Diagnostics on a set in WAL mode leave it there.
    for ([_][]const []const u8{
        &.{ "zova", "doctor", main_path },
        &.{ "zova", "check", "--deep", main_path },
        &.{ "zova", "info", main_path },
    }) |args| {
        var result = try runCli(args);
        defer result.deinit();
        try expectCliCode(&result, 0);
        try std.testing.expect(try fileHeaderIsWal(main_path));
        try std.testing.expect(try fileHeaderIsWal(store_path));
    }

    // Every native member uses WAL (#292, #293); only a test puts one in
    // the rollback journal.
    {
        var store = try zova.sqlite.Database.open(store_path);
        defer store.deinit();
        try store.exec("pragma journal_mode=delete");
    }
    const main_before = try fileSha256(main_path);
    const store_before = try fileSha256(store_path);

    const commands = [_][]const []const u8{
        &.{ "zova", "doctor", main_path },
        &.{ "zova", "doctor", "--json", main_path },
        &.{ "zova", "check", main_path },
        &.{ "zova", "check", "--deep", main_path },
        &.{ "zova", "info", main_path },
        &.{ "zova", "stats", main_path },
    };
    for (commands) |args| {
        var result = try runCli(args);
        defer result.deinit();
        try std.testing.expect(result.code != 0);
        // The CLI names the error; the C ABI and Zig detail name the member.
        try expectContains(result.stderr, "BoundStoreInvalid");
        try std.testing.expectEqual(main_before, try fileSha256(main_path));
        try std.testing.expectEqual(store_before, try fileSha256(store_path));
    }
}

/// Copy a retained format-16 state set (M-F16) into `dir`, its store rows
/// pointed at the copies, and return main's path.
fn copyStateSet(allocator: std.mem.Allocator, dir: []const u8, stem: []const u8, suffixes: []const []const u8) ![:0]u8 {
    try std.Io.Dir.cwd().createDirPath(defaultIo(), dir);
    for (suffixes) |suffix| {
        const from = try std.fmt.allocPrintSentinel(allocator, "tests/fixtures/{s}{s}", .{ stem, suffix }, 0);
        defer allocator.free(from);
        const to = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}{s}", .{ dir, stem, suffix }, 0);
        defer allocator.free(to);
        try copyFixtureFile(from, to);
    }
    const main_path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}.zova", .{ dir, stem }, 0);
    errdefer allocator.free(main_path);
    var raw = try zova.sqlite.Database.open(main_path);
    defer raw.deinit();
    var stmt = try raw.prepare("update _zova_bound_stores set path = ?1 || '/' || path");
    defer stmt.deinit();
    try stmt.bindText(1, dir);
    _ = try stmt.step();
    return main_path;
}

test "cli check --deep and doctor pass on the format-16 state fixtures and keep their interrupted builds" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const Set = struct { stem: []const u8, suffixes: []const []const u8, plain: bool };
    const sets = [_]Set{
        .{ .stem = "wal-state-format-16", .suffixes = &.{ ".zova", ".objects.zova", ".vectors.zova", ".graphs.zova" }, .plain = true },
        .{ .stem = "cwal2-state-format-16", .suffixes = &.{ ".zova", ".objects.zova", ".vectors.zova", ".graphs.zova", ".archive.objects.zova" }, .plain = false },
    };
    const builds_sql = "select name, phase, consumed, batches from _zova_index_builds order by name";
    const builds = "user_documents_recent_idx|building|14|3;user_settings_value_idx|building|0|1";
    const indexes_sql = "select name || ' ' || sql from sqlite_master where name in ('user_documents_recent_idx', 'user_settings_value_idx') order by name";
    for (sets) |set| {
        const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path[0..], set.stem });
        defer allocator.free(dir);
        const main_path = try copyStateSet(allocator, dir, set.stem, set.suffixes);
        defer allocator.free(main_path);
        // A build without CWAL cannot read the cwal-2 set.
        if (try zova.classifyCommitProtocol(main_path) == .unsupported) continue;

        var before_raw = try zova.sqlite.Database.openWithFlags(main_path, .read_only);
        const before_builds = try queryJoined(allocator, &before_raw, builds_sql);
        defer allocator.free(before_builds);
        const before_indexes = try queryJoined(allocator, &before_raw, indexes_sql);
        defer allocator.free(before_indexes);
        before_raw.deinit();
        try std.testing.expectEqualStrings(builds, before_builds);

        // Without CWAL, doctor still reads the set, and names the conversion
        // as its one action (#687).
        var check = try runCli(&.{ "zova", "check", "--deep", main_path });
        defer check.deinit();
        try expectCliCode(&check, if (set.plain) 3 else 0);
        var doctor = try runCli(&.{ "zova", "doctor", main_path });
        defer doctor.deinit();
        try expectCliCode(&doctor, if (set.plain) 4 else 0);
        try expectContains(if (set.plain) doctor.stderr else doctor.stdout, "issue_count: 0\n");

        var after_raw = try zova.sqlite.Database.openWithFlags(main_path, .read_only);
        defer after_raw.deinit();
        const after_builds = try queryJoined(allocator, &after_raw, builds_sql);
        defer allocator.free(after_builds);
        const after_indexes = try queryJoined(allocator, &after_raw, indexes_sql);
        defer allocator.free(after_indexes);
        try std.testing.expectEqualStrings(before_builds, after_builds);
        try std.testing.expectEqualStrings(before_indexes, after_indexes);
    }
}

/// Every row of `sql`, columns joined with `|`, rows with `;`.
fn queryJoined(allocator: std.mem.Allocator, db: *zova.sqlite.Database, sql: [:0]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    while (try stmt.step() == .row) {
        if (out.items.len != 0) try out.append(allocator, ';');
        for (0..@intCast(stmt.columnCount())) |i| {
            if (i != 0) try out.append(allocator, '|');
            try out.appendSlice(allocator, stmt.columnText(@intCast(i)));
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Turn the closed CWAL set of `members`, main first, into the plain-WAL set
/// that 2.0.0-alpha.1 could create.
fn makePlain(members: []const [:0]const u8) !void {
    for (members, 0..) |path, index| {
        var raw = try zova.sqlite.Database.open(path);
        defer raw.deinit();
        try raw.exec("drop table _zova_cwal_marker; drop table _zova_cwal_outcome");
        if (index == 0) try raw.exec("delete from _zova_meta where key = 'commit_protocol'; pragma application_id = 0");
    }
}

/// Each file of the folder `dir` with its hash, one per line, by name. Leaves
/// out each `-shm` and each empty `-wal`: SQLite makes them when it opens a WAL
/// file read-only, and such a connection can't remove them. Leaves out the
/// protocol's own files, which every open of a CWAL set makes.
fn folderDigest(allocator: std.mem.Allocator, dir: []const u8) ![]u8 {
    var lines: std.ArrayList([]u8) = .empty;
    defer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }
    var folder = try std.Io.Dir.cwd().openDir(defaultIo(), dir, .{ .iterate = true });
    defer folder.close(defaultIo());
    var entries = folder.iterate();
    while (try entries.next(defaultIo())) |entry| {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        if (std.mem.endsWith(u8, entry.name, "-shm") or std.mem.indexOf(u8, entry.name, "-cwal-") != null) continue;
        if (std.mem.endsWith(u8, entry.name, "-wal") and (try folder.statFile(defaultIo(), entry.name, .{})).size == 0) continue;
        const digest = try fileSha256(try std.fmt.bufPrintSentinel(&buffer, "{s}/{s}", .{ dir, entry.name }, 0));
        try lines.append(allocator, try std.fmt.allocPrint(allocator, "{s} {x}", .{ entry.name, digest }));
    }
    std.mem.sort([]u8, lines.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return std.mem.join(allocator, "\n", lines.items);
}

/// Salvage and migrate a set whose `damaged` store has a malformed epoch, for
/// each kind of damage. `protocol` is "cwal": a 2.0 set with a named store
/// besides. The other two are format-16 sets without CWAL: "wal", and "delete"
/// out of WAL mode.
fn copySetsWithMalformedEpoch(damaged: []const u8, protocol: []const u8) !void {
    if (!try cwalBuild()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const Damage = struct { name: []const u8, sql: ?[:0]const u8 };
    const damaged_index = "index-damaged";
    const damaged_value = "value-damaged";
    const unreadable = "unreadable";
    const damages = [_]Damage{
        .{ .name = "missing", .sql = "delete from _zova_meta where key like '%_epoch'" },
        .{ .name = "text", .sql = "update _zova_meta set value = 'not-an-integer' where key like '%_epoch'" },
        .{ .name = "negative", .sql = "update _zova_meta set value = '-1' where key like '%_epoch'" },
        .{ .name = "too-large", .sql = "update _zova_meta set value = '99999999999999999999' where key like '%_epoch'" },
        .{ .name = "limit", .sql = "update _zova_meta set value = '9223372036854775807' where key like '%_epoch'" },
        .{ .name = "over-limit", .sql = "update _zova_meta set value = '9223372036854775808' where key like '%_epoch'" },
        .{ .name = "u64", .sql = "update _zova_meta set value = '18446744073709551615' where key like '%_epoch'" },
        .{ .name = damaged_index, .sql = null },
        .{ .name = damaged_value, .sql = null },
        .{ .name = unreadable, .sql = "alter table _zova_meta rename to saved_meta; create view _zova_meta as " ++
            "select key, case when key like '%_epoch' then abs(-9223372036854775807 - 1) else value end as value from saved_meta" },
    };
    const tables = .{ .{ "_zova_objects", "objects" }, .{ "_zova_vectors", "vectors" }, .{ "_zova_graph_nodes", "graphs" } };
    for (damages) |damage| {
        errdefer std.debug.print("{s} epoch in {s}, {s}\n", .{ damage.name, damaged, protocol });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/set", .{tmp.sub_path[0..]});
        defer allocator.free(dir);
        const plain = try copyStateSet(allocator, dir, "wal-state-format-16", &.{ ".zova", ".objects.zova", ".vectors.zova", ".graphs.zova" });
        defer allocator.free(plain);
        const cwal = std.mem.eql(u8, protocol, "cwal");
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const source = if (cwal) try testingDbPath(&buffer, tmp.sub_path[0..], "set/source.zova") else plain;
        if (cwal) {
            try zova.migrateDatabase(plain, source, .{});
            var db = try zova.Database.open(source);
            defer db.deinit();
            var named_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const named = try testingDbPath(&named_buffer, tmp.sub_path[0..], "set/named.zova");
            try zova.createObjectStore(named);
            try db.bindNamedStore(.object, "extra", named);
        }
        const stem = source[0 .. source.len - ".zova".len];
        var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
        if (std.mem.eql(u8, protocol, "delete")) {
            for ([_][]const u8{ "", ".objects", ".vectors", ".graphs" }) |member| {
                var raw = try zova.sqlite.Database.open(try std.fmt.bufPrintSentinel(&store_buffer, "{s}{s}.zova", .{ stem, member }, 0));
                defer raw.deinit();
                try raw.exec("pragma journal_mode = delete");
            }
        }
        // Migration names a format-16 copy's stores after their names.
        const suffix = if (cwal) ".default" else "";
        const store_path = try std.fmt.bufPrintSentinel(&store_buffer, "{s}.{s}{s}.zova", .{ stem, damaged, suffix }, 0);
        var key_buffer: [16]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buffer, "{s}_epoch", .{damaged[0 .. damaged.len - 1]});
        if (damage.sql) |sql|
            try changeStoreFile(source, store_path, sql)
        else if (damage.name.ptr == damaged_index)
            try damageEpoch(source, store_path, key)
        else
            try breakEpochValue(source, store_path, key);
        const digest = try folderDigest(allocator, dir);
        defer allocator.free(digest);
        const files = [_][32]u8{ try fileSha256(source), try fileSha256(store_path) };

        var out_buffer: [std.fs.max_path_bytes]u8 = undefined;
        for ([_][]const u8{ "salvage", "migrate" }) |command| {
            if (cwal and std.mem.eql(u8, command, "migrate")) continue;
            errdefer std.debug.print("{s}\n", .{command});
            var name_buffer: [32]u8 = undefined;
            const out = try testingDbPath(&out_buffer, tmp.sub_path[0..], try std.fmt.bufPrint(&name_buffer, "{s}.zova", .{command}));
            var result = try runCli(&.{ "zova", command, source, out });
            defer result.deinit();
            errdefer std.debug.print("{s}{s}\n", .{ result.stdout, result.stderr });
            // Migration copies pages. It builds a damaged index
            // again in the copy, and refuses other damage.
            if ((damage.name.ptr == unreadable or damage.name.ptr == damaged_value) and std.mem.eql(u8, command, "migrate")) {
                try std.testing.expect(result.code != 0);
                try expectContains(result.stderr, "zova salvage");
                try expectContains(result.stderr, std.fs.path.basename(store_path));
                try expectPathMissing(out);
                continue;
            }
            try expectCliCode(&result, 0);
            // `quick_check` does not see the damaged index entry.
            const file_damaged = damage.name.ptr == damaged_value;
            if (std.mem.eql(u8, command, "salvage")) try std.testing.expectEqual(file_damaged, std.mem.indexOf(u8, result.stdout, "store_file_check_failed") != null);
            var db = try zova.Database.open(out);
            defer db.deinit();
            var stores = try db.listStores(allocator);
            defer stores.deinit(allocator);
            // The repaired store takes the epoch the source's main
            // recorded; its other stores keep their own.
            if (std.mem.eql(u8, command, "migrate")) for (stores.items) |store| {
                var main = try zova.sqlite.Database.openWithFlags(source, .read_only);
                defer main.deinit();
                var stmt = try main.prepare("select epoch from _zova_bound_stores where slot = ?1");
                defer stmt.deinit();
                try stmt.bindInt64(1, store.slot);
                try std.testing.expectEqual(.row, try stmt.step());
                try std.testing.expectEqual(@as(u64, @intCast(stmt.columnInt64(0))), store.epoch);
            };
            inline for (tables) |table| {
                var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
                var from = try zova.sqlite.Database.openWithFlags(try std.fmt.bufPrintSentinel(&path_buffer, "{s}." ++ table[1] ++ "{s}.zova", .{ stem, suffix }, 0), .read_only);
                defer from.deinit();
                const rows = try countRawRows(&from, "select count(*) from " ++ table[0]);
                try std.testing.expect(rows > 0);
                const schema = if (stores.items.len == 0) "main" else comptime table[1][0 .. table[1].len - 1] ++ "_store";
                var sql_buffer: [128]u8 = undefined;
                try std.testing.expectEqual(rows, try countRawRows(&db.sqlite_db, try std.fmt.bufPrintSentinel(&sql_buffer, "select count(*) from {s}." ++ table[0], .{schema}, 0)));
            }
        }
        if (!cwal) {
            var doctor = try runCli(&.{ "zova", "doctor", "--json", source });
            defer doctor.deinit();
            errdefer std.debug.print("doctor {s}{s}\n", .{ doctor.stdout, doctor.stderr });
            try expectCliCode(&doctor, 4);
            // `quick_check` sees the broken chain of pages before
            // doctor reads the epoch.
            try expectContains(doctor.stderr, if (damage.name.ptr == damaged_value) std.fs.path.basename(store_path) else key);
        }
        const after = try folderDigest(allocator, dir);
        defer allocator.free(after);
        try std.testing.expectEqual(files, [_][32]u8{ try fileSha256(source), try fileSha256(store_path) });
        // An open of a CWAL set writes in the files beside it.
        if (!cwal) try std.testing.expectEqualStrings(digest, after);
    }
}

// One test for each store and protocol: as a single test they reached the 10
// minutes that a test may take on Windows CI.
test "cli salvage and migrate copy every store of a cwal set with a malformed epoch in objects (#466)" {
    try copySetsWithMalformedEpoch("objects", "cwal");
}

test "cli salvage and migrate copy every store of a wal set with a malformed epoch in objects (#466)" {
    try copySetsWithMalformedEpoch("objects", "wal");
}

test "cli salvage and migrate copy every store of a delete set with a malformed epoch in objects (#466)" {
    try copySetsWithMalformedEpoch("objects", "delete");
}

test "cli salvage and migrate copy every store of a cwal set with a malformed epoch in vectors (#466)" {
    try copySetsWithMalformedEpoch("vectors", "cwal");
}

test "cli salvage and migrate copy every store of a wal set with a malformed epoch in vectors (#466)" {
    try copySetsWithMalformedEpoch("vectors", "wal");
}

test "cli salvage and migrate copy every store of a delete set with a malformed epoch in vectors (#466)" {
    try copySetsWithMalformedEpoch("vectors", "delete");
}

test "cli salvage and migrate copy every store of a cwal set with a malformed epoch in graphs (#466)" {
    try copySetsWithMalformedEpoch("graphs", "cwal");
}

test "cli salvage and migrate copy every store of a wal set with a malformed epoch in graphs (#466)" {
    try copySetsWithMalformedEpoch("graphs", "wal");
}

test "cli salvage and migrate copy every store of a delete set with a malformed epoch in graphs (#466)" {
    try copySetsWithMalformedEpoch("graphs", "delete");
}

/// Put back an older version of one table page of a store, as a disk error
/// can: every table passes SQLite's check, and only that of the file fails.
fn makePageStale(main_path: [:0]const u8, store_path: [:0]const u8, comptime set: []const u8, table: []const u8) !void {
    const allocator = std.testing.allocator;
    const io = defaultIo();
    var versions: [2][]u8 = undefined;
    var read: usize = 0;
    defer for (versions[0..read]) |bytes| allocator.free(bytes);
    var buffer: [512]u8 = undefined;
    // The older row has no page of its own, the newer one has two.
    for ([_]usize{ 10, 9000 }) |len| {
        try changeStoreFile(main_path, store_path, try std.fmt.bufPrintSentinel(&buffer, "update {s} set " ++ set ++ " where rowid = (select min(rowid) from {s}); pragma wal_checkpoint(truncate)", .{ table, len, len, table }, 0));
        versions[read] = try std.Io.Dir.cwd().readFileAlloc(io, store_path, allocator, .unlimited);
        read += 1;
    }
    const page_size = 4096;
    var offset: usize = page_size;
    while (offset < versions[0].len) : (offset += page_size) {
        const old = versions[0][offset..][0..page_size];
        const new = versions[1][offset..][0..page_size];
        // 13: a leaf page of a table.
        if (old[0] != 13 or new[0] != 13 or std.mem.eql(u8, old, new)) continue;
        const file = try std.Io.Dir.cwd().openFile(io, store_path, .{ .mode = .read_write });
        defer file.close(io);
        try file.writePositionalAll(io, old, offset);
        return changeStoreFile(main_path, store_path, "select 1");
    }
    return error.NoChangedPage;
}

fn rawText(allocator: std.mem.Allocator, path: [:0]const u8, sql: [:0]const u8) ![:0]u8 {
    var db = try zova.sqlite.Database.openWithFlags(path, .read_only);
    defer db.deinit();
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try std.testing.expectEqual(.row, try stmt.step());
    return allocator.dupeSentinel(u8, stmt.columnText(0), 0);
}

/// Salvage a set of which one page of the `kind` store is stale: into a new
/// file, or a dry run.
fn salvageStalePage(comptime kind: usize, auto_vacuum: bool, damaged_metadata: bool, json: bool, dry_run: bool) !CliResult {
    const allocator = std.testing.allocator;
    const name = .{ "objects", "vectors", "graphs" }[kind];
    const set = .{ "data = zeroblob({d}), size_bytes = {d}, encoding = 0", "vector_id = hex(zeroblob({d} + 0 * {d}))", "payload = zeroblob({d} + 0 * {d})" }[kind];
    const table = .{ "_zova_chunks", "_zova_vectors", "_zova_graph_edges" }[kind];
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/set", .{tmp.sub_path[0..]});
    defer allocator.free(dir);
    const plain = try copyStateSet(allocator, dir, "wal-state-format-16", &.{ ".zova", ".objects.zova", ".vectors.zova", ".graphs.zova" });
    defer allocator.free(plain);
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    if (!auto_vacuum) {
        var raw = try zova.sqlite.Database.open(try testingDbPath(&store_buffer, tmp.sub_path[0..], "set/wal-state-format-16." ++ name ++ ".zova"));
        defer raw.deinit();
        try raw.exec("pragma journal_mode = delete; pragma auto_vacuum = none; vacuum; pragma journal_mode = wal");
    }
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source = try testingDbPath(&buffer, tmp.sub_path[0..], "set/source.zova");
    try zova.migrateDatabase(plain, source, .{});
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "set/source." ++ name ++ ".default.zova");
    {
        var store = try zova.sqlite.Database.openWithFlags(store_path, .read_only);
        defer store.deinit();
        try std.testing.expectEqual(@as(i64, if (auto_vacuum) 2 else 0), try countRawRows(&store, "pragma auto_vacuum"));
    }
    // An epoch that takes pages of its own must exist before the stale page.
    if (damaged_metadata) try breakEpochValue(source, store_path, name[0 .. name.len - 1] ++ "_epoch");
    if (kind == 1) {
        // The triggers of an update call functions that only Zova defines.
        const triggers = "from sqlite_schema where type = 'trigger' and name in ('_zova_vector_change_update', '_zova_vector_change_move')";
        const create = try rawText(allocator, store_path, "select group_concat(sql, ';') " ++ triggers);
        defer allocator.free(create);
        try changeStoreFile(source, store_path, "drop trigger _zova_vector_change_update; drop trigger _zova_vector_change_move");
        try makePageStale(source, store_path, set, table);
        try changeStoreFile(source, store_path, create);
    } else try makePageStale(source, store_path, set, table);
    {
        // The stale page is one that no check of a single table finds.
        var store = try zova.sqlite.Database.openWithFlags(store_path, .read_only);
        defer store.deinit();
        try std.testing.expectEqual(0, try countRawRows(&store, "select count(*) from sqlite_schema s, pragma_quick_check(s.name) c where s.type = 'table' and s.rootpage > 0 and s.name <> '_zova_meta' and c.quick_check <> 'ok'"));
        try std.testing.expect(try countRawRows(&store, "select count(*) from pragma_quick_check where quick_check <> 'ok'") > 0);
    }
    var out_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const out = try testingDbPath(&out_buffer, tmp.sub_path[0..], "out.zova");
    var args: [6][]const u8 = undefined;
    var len: usize = 0;
    for ([_]?[]const u8{ "zova", "salvage", if (json) "--json" else null, if (dry_run) "--dry-run" else null, source, if (dry_run) null else out }) |arg| {
        args[len] = arg orelse continue;
        len += 1;
    }
    var result = try runCli(args[0..len]);
    errdefer result.deinit();
    if (result.code != 0) try expectPathMissing(out);
    return result;
}

test "cli salvage never reports a store with a stale page as sound (#466)" {
    if (!try cwalBuild()) return error.SkipZigTest;
    const names = [_][]const u8{ "source.objects.default.zova", "source.vectors.default.zova", "source.graphs.default.zova" };
    inline for (0..names.len) |kind| for ([_]bool{ true, false }) |auto_vacuum| for ([_]bool{ true, false }) |json| for ([_]bool{ true, false }) |dry_run| {
        errdefer std.debug.print("{s} auto_vacuum={} json={} dry_run={}\n", .{ names[kind], auto_vacuum, json, dry_run });
        {
            // Nothing explains the failed check of the file.
            var result = try salvageStalePage(kind, auto_vacuum, false, json, dry_run);
            defer result.deinit();
            errdefer std.debug.print("{s}{s}\n", .{ result.stdout, result.stderr });
            try expectCliCode(&result, 4);
            try expectContains(result.stderr, "sqlite_quick_check");
            try expectContains(result.stderr, names[kind]);
        }
        // The damage of `_zova_meta` explains it, and hides the stale page.
        var result = try salvageStalePage(kind, auto_vacuum, true, json, dry_run);
        defer result.deinit();
        errdefer std.debug.print("{s}{s}\n", .{ result.stdout, result.stderr });
        try expectCliCode(&result, if (dry_run) 4 else 0);
        const text = if (dry_run) result.stderr else result.stdout;
        try expectContains(text, "store_file_check_failed");
        try expectContains(text, names[kind]);
        try expectContains(text, "may be incomplete or old");
        try expectContains(text, if (json) "\"recoverability\": \"partially_recoverable\"" else "recoverability: partially_recoverable\n");
    };
}

test "mutation: salvage that accepts every fault of a store's file reports a stale page as sound (#466)" {
    if (!try cwalBuild()) return error.SkipZigTest;
    cli.common.salvage_accepts_any_fault = true;
    defer cli.common.salvage_accepts_any_fault = false;
    for ([_]bool{ true, false }) |auto_vacuum| {
        var result = try salvageStalePage(2, auto_vacuum, false, false, false);
        defer result.deinit();
        errdefer std.debug.print("{s}{s}\n", .{ result.stdout, result.stderr });
        try expectCliCode(&result, 0);
        try expectContains(result.stdout, "recoverability: recoverable\n");
    }
}

test "cli reads a database without CWAL with info, format, doctor and salvage, and names its conversion everywhere else (#687)" {
    if (!try cwalBuild()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/set", .{tmp.sub_path[0..]});
    defer allocator.free(dir);
    const path = try copyStateSet(allocator, dir, "wal-state-format-16", &.{ ".zova", ".objects.zova", ".vectors.zova", ".graphs.zova" });
    defer allocator.free(path);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const other = try testingDbPath(&buffer, tmp.sub_path[0..], "other.zova");
    const reason = "this database does not use the cross-file commit protocol; run `zova migrate <source> <destination>`";
    const action = "run 'zova migrate <source> <destination>'";
    const files_before = try folderDigest(allocator, dir);
    defer allocator.free(files_before);

    for ([_][]const []const u8{ &.{ "zova", "info", path }, &.{ "zova", "format", path } }) |args| {
        var result = try runCli(args);
        defer result.deinit();
        try expectCliCode(&result, 0);
        try expectContains(result.stdout, "protocol: plain WAL (migrate required)\n");
    }
    var doctor = try runCli(&.{ "zova", "doctor", path });
    defer doctor.deinit();
    try expectCliCode(&doctor, 4);
    try expectContains(doctor.stderr, "status: needs_attention\nprotocol: plain WAL (migrate required)\n");
    try expectContains(doctor.stderr, "suggested_actions:\n  " ++ action ++ "\n");
    var doctor_json = try runCli(&.{ "zova", "doctor", "--json", path });
    defer doctor_json.deinit();
    try expectCliCode(&doctor_json, 4);
    var parsed = try parseJson(doctor_json.stderr);
    defer parsed.deinit();
    try expectJsonString(parsed.value.object, "status", "needs_attention");
    try expectJsonInt(parsed.value.object, "issue_count", 0);
    try expectContains(doctor_json.stderr, action);

    for ([_][]const []const u8{
        &.{ "zova", "check", path },
        &.{ "zova", "check", "--deep", path },
        &.{ "zova", "stats", path },
        &.{ "zova", "objects", path },
        &.{ "zova", "tables", path },
        &.{ "zova", "backup", path, other },
        &.{ "zova", "compact", path, other },
        &.{ "zova", "reclaim", path },
        &.{ "zova", "split", "--graphs", path, other },
        &.{ "zova", "object-store", "bind", path, other },
        &.{ "zova", "object-store", "unbind", path },
        &.{ "zova", "object-store", "info", path },
        &.{ "zova", "replication", "enable", path },
        &.{ "zova", "index", "build", path, "create index t_x on t(x)" },
        &.{ "zova", "extension", "install", path, "trgm" },
        &.{ "zova", "relocate-stores", path, "object-store:default=moved.zova" },
        &.{ "zova", "drop-lost-stores", path, "object-store:default", "--confirm-data-loss" },
    }) |args| {
        errdefer std.debug.print("{s} {s}\n", .{ args[1], args[2] });
        var result = try runCli(args);
        defer result.deinit();
        try expectCliCode(&result, 3);
        try expectContains(result.stderr, "MigrationRequired");
        try expectContains(result.stderr, reason);
        try expectPathMissing(other);
    }
    var json = try runCli(&.{ "zova", "stats", "--json", path });
    defer json.deinit();
    try expectCliCode(&json, 3);
    var parsed_json = try parseJson(json.stderr);
    defer parsed_json.deinit();
    try expectJsonString(parsed_json.value.object, "error", "MigrationRequired");
    try expectJsonString(parsed_json.value.object, "message", reason);

    var salvage = try runCli(&.{ "zova", "salvage", path, other });
    defer salvage.deinit();
    try expectCliCode(&salvage, 0);
    try std.testing.expect(std.mem.indexOf(u8, salvage.stderr, "MigrationRequired") == null);
    var db = try zova.Database.open(other);
    defer db.deinit();
    try std.testing.expect(db.cwal_conn != null);
    // Every store's rows came along.
    inline for (.{ .{ "_zova_objects", "objects" }, .{ "_zova_vectors", "vectors" }, .{ "_zova_graph_nodes", "graphs" } }) |table| {
        var source = try zova.sqlite.Database.openWithFlags(try testingDbPath(&buffer, tmp.sub_path[0..], "set/wal-state-format-16." ++ table[1] ++ ".zova"), .read_only);
        defer source.deinit();
        const rows = try countRawRows(&source, "select count(*) from " ++ table[0]);
        try std.testing.expect(rows > 0);
        try std.testing.expectEqual(rows, try countRawRows(&db.sqlite_db, "select count(*) from " ++ table[0]));
    }

    // No command changed a file of the set, or wrote to a WAL beside it.
    const files_after = try folderDigest(allocator, dir);
    defer allocator.free(files_after);
    try std.testing.expectEqualStrings(files_before, files_after);
}

test "cli doctor reports a CWAL set with a checkpointed torn commit and leaves it as it is" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "torn-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "torn-vectors.zova");
    try createCwalSet(main_path, store_path);
    try waitFileTick();

    // The store forgets the last cross-file commit that main records, as a
    // checkpoint outside the protocol would leave it: CWAL's open recovery
    // cannot roll that back, and refuses the set.
    try changeStoreFile(main_path, store_path, "update _zova_cwal_marker set txn = txn - 1 where k = 0");
    const main_before = try fileSha256(main_path);
    const store_before = try fileSha256(store_path);

    var doctor = try runCli(&.{ "zova", "doctor", "--json", main_path });
    defer doctor.deinit();
    try expectCliCode(&doctor, 3);
    var doctor_json = try parseJson(doctor.stderr);
    defer doctor_json.deinit();
    try expectJsonString(doctor_json.value.object, "error", "CommitSetNeedsRepair");
    try std.testing.expectEqual(main_before, try fileSha256(main_path));
    try std.testing.expectEqual(store_before, try fileSha256(store_path));
}

test "cli salvage reads a CWAL set that refuses to open and names the members at its newest marker" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "refused-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "refused-vectors.zova");
    var destination_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const destination_path = try testingDbPath(&destination_buffer, tmp.sub_path[0..], "refused-salvaged.zova");
    try createCwalSet(main_path, store_path);
    try waitFileTick();

    // A checkpointed torn commit, as in the doctor test: the open refuses.
    try changeStoreFile(main_path, store_path, "update _zova_cwal_marker set txn = txn - 1 where k = 0");
    try std.testing.expectError(error.CommitSetNeedsRepair, zova.Database.open(main_path));
    const main_before = try fileSha256(main_path);
    const store_before = try fileSha256(store_path);

    var dry_run = try runCli(&.{ "zova", "salvage", "--dry-run", "--json", main_path });
    defer dry_run.deinit();
    try expectCliCode(&dry_run, 4);
    try expectContains(dry_run.stderr, "cwal_set_needs_repair");
    try expectContains(dry_run.stderr, "newest commit marker ");
    try expectContains(dry_run.stderr, ": main; behind: vector_store (");
    // Such a set is read outside the protocol, which has no read of every
    // file at one commit (#848).
    try expectContains(dry_run.stderr, "\"one_moment\": false");
    var dry_run_text = try runCli(&.{ "zova", "salvage", "--dry-run", main_path });
    defer dry_run_text.deinit();
    try expectCliCode(&dry_run_text, 4);
    try expectContains(dry_run_text.stderr, "one_moment: false (");

    var salvage = try runCli(&.{ "zova", "salvage", "--json", main_path, destination_path });
    defer salvage.deinit();
    try expectCliCode(&salvage, 0);
    try expectContains(salvage.stdout, "cwal_set_needs_repair");
    try expectContains(salvage.stdout, "\"one_moment\": false");

    // The source is as it was, and the destination is a new single file,
    // CWAL as every new database is, with the rows and vectors each member
    // held.
    try std.testing.expectEqual(main_before, try fileSha256(main_path));
    try std.testing.expectEqual(store_before, try fileSha256(store_path));
    var salvaged = try zova.Database.open(destination_path);
    defer salvaged.deinit();
    try std.testing.expect(salvaged.cwal_conn != null);
    var rows = try salvaged.prepare("select count(*) from t");
    defer rows.deinit();
    try std.testing.expectEqual(zova.sqlite.Step.row, try rows.step());
    try std.testing.expectEqual(@as(i64, 1), rows.columnInt64(0));
    var docs = try salvaged.vectorCollectionInfo(std.testing.allocator, "docs");
    defer docs.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 1), docs.vector_count);

    var check = try runCli(&.{ "zova", "check", destination_path });
    defer check.deinit();
    try expectCliCode(&check, 0);
}

test "cli salvage copies a database whose store another database has, without that store, and names it (#716)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "taken-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "taken-vectors.zova");
    var other_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const other_path = try testingDbPath(&other_buffer, tmp.sub_path[0..], "other.zova");
    var destination_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const destination_path = try testingDbPath(&destination_buffer, tmp.sub_path[0..], "taken-salvaged.zova");
    try createCwalSet(main_path, store_path);
    {
        // Without the record of whose the store is, as after a copy of the
        // files that left it out, a bind goes ahead.
        var record_buffer: [std.fs.max_path_bytes]u8 = undefined;
        try std.Io.Dir.cwd().deleteFile(defaultIo(), try std.fmt.bufPrint(&record_buffer, "{s}-cwal-own", .{store_path}));
        var other = try zova.Database.create(other_path);
        defer other.deinit();
        try other.bindVectorStore(store_path);
    }
    try std.testing.expectError(error.MemberOwned, zova.Database.open(main_path));
    try waitFileTick();
    const main_before = try fileSha256(main_path);
    const store_before = try fileSha256(store_path);

    var dry_run = try runCli(&.{ "zova", "salvage", "--dry-run", "--json", main_path });
    defer dry_run.deinit();
    try expectCliCode(&dry_run, 4);
    try expectContains(dry_run.stderr, "store_of_another_database");
    try expectContains(dry_run.stderr, store_path);

    var salvage = try runCli(&.{ "zova", "salvage", "--json", main_path, destination_path });
    defer salvage.deinit();
    try expectCliCode(&salvage, 0);
    try expectContains(salvage.stdout, "store_of_another_database");
    try std.testing.expectEqual(main_before, try fileSha256(main_path));
    try std.testing.expectEqual(store_before, try fileSha256(store_path));

    var salvaged = try zova.Database.open(destination_path);
    defer salvaged.deinit();
    var rows = try salvaged.prepare("select count(*) from t");
    defer rows.deinit();
    try std.testing.expectEqual(zova.sqlite.Step.row, try rows.step());
    try std.testing.expectEqual(@as(i64, 1), rows.columnInt64(0));
    try std.testing.expect(!try salvaged.hasVectorCollection("docs"));
}

test "cli names the database that bound a store since, and salvage leaves out one that was put back (#923)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = defaultIo();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "first.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "store.zova");
    var moved_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const moved_path = try testingDbPath(&moved_buffer, tmp.sub_path[0..], "moved.zova");
    var other_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const other_path = try testingDbPath(&other_buffer, tmp.sub_path[0..], "second.zova");
    var destination_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const destination_path = try testingDbPath(&destination_buffer, tmp.sub_path[0..], "salvaged.zova");
    try createCwalSet(main_path, store_path);
    try tmp.dir.rename("store.zova", tmp.dir, "moved.zova", io);
    {
        var other = try zova.Database.create(other_path);
        defer other.deinit();
        try other.bindVectorStore(moved_path);
    }
    {
        var info = try runCli(&.{ "zova", "info", main_path });
        defer info.deinit();
        try std.testing.expect(info.code != 0);
        try expectContains(info.stderr, "-cwal-own");
    }
    var move_buffer: [std.fs.max_path_bytes + 32]u8 = undefined;
    const move = try std.fmt.bufPrint(&move_buffer, "vector-store:default={s}", .{moved_path});
    for (0..2) |_| {
        var relocate = try runCli(&.{ "zova", "relocate-stores", main_path, move });
        defer relocate.deinit();
        errdefer std.debug.print("{s}\n", .{relocate.stderr});
        try std.testing.expect(relocate.code != 0);
        for ([_][]const u8{ "MemberOwned", "moved.zova", "second.zova" }) |part| try expectContains(relocate.stderr, part);
    }

    // Back at the old path, where a record still names the first database.
    try tmp.dir.rename("moved.zova", tmp.dir, "store.zova", io);
    try waitFileTick();
    const main_before = try fileSha256(main_path);
    const store_before = try fileSha256(store_path);
    for ([_][]const []const u8{ &.{ "zova", "info", main_path }, &.{ "zova", "doctor", main_path } }) |args| {
        var result = try runCli(args);
        defer result.deinit();
        errdefer std.debug.print("{s}\n", .{result.stderr});
        try std.testing.expect(result.code != 0);
        for ([_][]const u8{ "CommitSetNeedsRepair", "store.zova", "changed or replaced outside Zova", "zova relocate-stores" }) |part| try expectContains(result.stderr, part);
    }
    {
        // The advice leads to the reason.
        const here = try std.fmt.bufPrint(&move_buffer, "vector-store:default={s}", .{store_path});
        var relocate = try runCli(&.{ "zova", "relocate-stores", main_path, here });
        defer relocate.deinit();
        errdefer std.debug.print("{s}\n", .{relocate.stderr});
        try std.testing.expect(relocate.code != 0);
        for ([_][]const u8{ "BoundStoreInvalid", "store.zova", "another database bound it since", "zova salvage" }) |part| try expectContains(relocate.stderr, part);
    }
    var salvage = try runCli(&.{ "zova", "salvage", "--json", main_path, destination_path });
    defer salvage.deinit();
    try expectCliCode(&salvage, 0);
    try expectContains(salvage.stdout, "store_of_another_database");
    try expectContains(salvage.stdout, "store.zova");
    try std.testing.expectEqual(main_before, try fileSha256(main_path));
    try std.testing.expectEqual(store_before, try fileSha256(store_path));
    var salvaged = try zova.Database.open(destination_path);
    defer salvaged.deinit();
    var rows = try salvaged.prepare("select count(*) from t");
    defer rows.deinit();
    try std.testing.expectEqual(zova.sqlite.Step.row, try rows.step());
    try std.testing.expectEqual(@as(i64, 1), rows.columnInt64(0));
}

test "#922 a store on a disk that answers no call: the commands say so, and salvage leaves it out" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var new_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var destination_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "main.zova");
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "disk/store.zova");
    const new_path = try testingDbPath(&new_buffer, tmp.sub_path[0..], "older.zova");
    const destination_path = try testingDbPath(&destination_buffer, tmp.sub_path[0..], "salvaged.zova");
    try tmp.dir.createDir(std.testing.io, "disk", .default_dir);
    try zova.createVectorStore(store_path);
    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try db.bindVectorStore(store_path);
        try db.exec("create table t(x)");
    }
    try tmp.dir.copyFile("disk/store.zova", tmp.dir, "older.zova", std.testing.io, .{});
    {
        var db = try zova.Database.open(main_path);
        defer db.deinit();
        try db.exec("begin; insert into t values (1); create table vector_store.y(a); commit");
    }
    // A link to itself: every call on a path through it fails.
    try tmp.dir.rename("disk", tmp.dir, "away", std.testing.io);
    try tmp.dir.symLink(std.testing.io, "disk", "disk", .{});
    var move_buffer: [std.fs.max_path_bytes + 32]u8 = undefined;
    const move = try std.fmt.bufPrint(&move_buffer, "vector-store:default={s}", .{new_path});
    for ([_][]const []const u8{
        &.{ "zova", "relocate-stores", main_path, move },
        &.{ "zova", "drop-lost-stores", main_path, "vector-store:default", "--confirm-data-loss" },
    }) |command| {
        var refused = try runCli(command);
        defer refused.deinit();
        errdefer std.debug.print("{s}\n", .{refused.stderr});
        try std.testing.expect(refused.code != 0);
        for ([_][]const u8{ "CantOpen", "the system does not say", store_path, "unmount it" }) |part| try expectContains(refused.stderr, part);
    }
    var salvage = try runCli(&.{ "zova", "salvage", "--json", main_path, destination_path });
    defer salvage.deinit();
    errdefer std.debug.print("{s}{s}\n", .{ salvage.stdout, salvage.stderr });
    try expectCliCode(&salvage, 0);
    for ([_][]const u8{ "missing_stores", "store_missing", "has no file that the system gives access to", store_path }) |part| try expectContains(salvage.stdout, part);
    var salvaged = try zova.Database.open(destination_path);
    defer salvaged.deinit();
    var rows = try salvaged.prepare("select count(*) from t");
    defer rows.deinit();
    try std.testing.expectEqual(zova.sqlite.Step.row, try rows.step());
    try std.testing.expectEqual(@as(i64, 1), rows.columnInt64(0));
}

const LostStore = struct { kind: []const u8, name: []const u8, path: []const u8 };

/// Salvage `main_path`, a set of which the files at `lost` are gone, first as
/// a dry run: both name each lost store, and leave the folder `dir` as it is.
/// Returns the graph nodes skipped because their target is lost.
fn expectSalvagedWithout(allocator: std.mem.Allocator, dir: []const u8, main_path: [:0]const u8, destination: [:0]const u8, lost: []const LostStore) !i64 {
    const files_before = try folderDigest(allocator, dir);
    defer allocator.free(files_before);
    var skipped_nodes: i64 = 0;
    for ([_]bool{ true, false }) |dry_run| {
        var json = try runCli(if (dry_run) &.{ "zova", "salvage", "--dry-run", "--json", main_path } else &.{ "zova", "salvage", "--json", main_path, destination });
        defer json.deinit();
        errdefer std.debug.print("{s}{s}\n", .{ json.stdout, json.stderr });
        try expectCliCode(&json, if (dry_run) 4 else 0);
        var parsed = try parseJson(if (dry_run) json.stderr else json.stdout);
        defer parsed.deinit();
        const root = parsed.value.object;
        try expectJsonString(root, "recoverability", "partially_recoverable");
        skipped_nodes = try jsonObjectInt(root, "skipped", "graph_nodes");
        const missing = root.get("missing_stores").?.array.items;
        try std.testing.expectEqual(lost.len, missing.len);
        var named: usize = 0;
        for (root.get("issues").?.array.items) |issue| {
            if (!std.mem.eql(u8, issue.object.get("kind").?.string, "store_missing")) continue;
            try expectContains(issue.object.get("detail").?.string, "may disagree about the last commit that wrote more than one file");
            if (std.mem.indexOf(u8, main_path, "wal-state-format-16") == null or std.mem.indexOf(u8, main_path, "cwal2") != null)
                try expectContains(issue.object.get("detail").?.string, "; newest commit marker ");
            named += 1;
        }
        try std.testing.expectEqual(lost.len, named);
        for (lost, missing) |store, item| {
            try expectJsonString(item.object, "kind", store.kind);
            try expectJsonString(item.object, "name", store.name);
            try expectJsonString(item.object, "path", store.path);
        }
    }
    var text = try runCli(&.{ "zova", "salvage", "--dry-run", main_path });
    defer text.deinit();
    try expectCliCode(&text, 4);
    for (lost) |store| {
        const line = try std.fmt.allocPrint(allocator, "\n  store={s}:{s} path=\"{s}\"\n", .{ store.kind, store.name, store.path });
        defer allocator.free(line);
        try expectContains(text.stderr, line);
    }
    const files_after = try folderDigest(allocator, dir);
    defer allocator.free(files_after);
    try std.testing.expectEqualStrings(files_before, files_after);

    var check = try runCli(&.{ "zova", "check", "--deep", destination });
    defer check.deinit();
    try expectCliCode(&check, 0);
    return skipped_nodes;
}

test "cli salvage copies a set without the stores that have no file, and names them (#630)" {
    if (!try cwalBuild()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const Store = struct { kind: []const u8, name: []const u8, suffix: []const u8, table: []const u8 };
    const objects: Store = .{ .kind = "object", .name = "default", .suffix = ".objects.zova", .table = "_zova_objects" };
    const vectors: Store = .{ .kind = "vector", .name = "default", .suffix = ".vectors.zova", .table = "_zova_vectors" };
    const graphs: Store = .{ .kind = "graph", .name = "default", .suffix = ".graphs.zova", .table = "_zova_graph_nodes" };
    const archive: Store = .{ .kind = "object", .name = "archive", .suffix = ".archive.objects.zova", .table = "_zova_objects" };
    // Of a set without CWAL and of a CWAL set, each store alone, then several.
    const Case = struct { stem: []const u8, stores: []const Store, lost: []const Store };
    const plain: []const Store = &.{ objects, vectors, graphs };
    const cwal: []const Store = &.{ objects, vectors, graphs, archive };
    for ([_]Case{
        .{ .stem = "wal-state-format-16", .stores = plain, .lost = &.{objects} },
        .{ .stem = "wal-state-format-16", .stores = plain, .lost = &.{ vectors, graphs } },
        .{ .stem = "cwal2-state-format-16", .stores = cwal, .lost = &.{objects} },
        .{ .stem = "cwal2-state-format-16", .stores = cwal, .lost = &.{vectors} },
        .{ .stem = "cwal2-state-format-16", .stores = cwal, .lost = &.{graphs} },
        .{ .stem = "cwal2-state-format-16", .stores = cwal, .lost = &.{archive} },
        .{ .stem = "cwal2-state-format-16", .stores = cwal, .lost = cwal },
    }) |case| {
        errdefer std.debug.print("{s} without {s}, {d} lost\n", .{ case.stem, case.lost[0].suffix, case.lost.len });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/set", .{tmp.sub_path[0..]});
        defer allocator.free(dir);
        var suffixes: [5][]const u8 = undefined;
        suffixes[0] = ".zova";
        for (case.stores, 1..) |store, index| suffixes[index] = store.suffix;
        const main_path = try copyStateSet(allocator, dir, case.stem, suffixes[0 .. case.stores.len + 1]);
        defer allocator.free(main_path);
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const destination = try testingDbPath(&buffer, tmp.sub_path[0..], "salvaged.zova");

        var lost: std.ArrayList(LostStore) = .empty;
        defer {
            for (lost.items) |store| allocator.free(store.path);
            lost.deinit(allocator);
        }
        for (case.lost) |store| {
            const path = try std.fmt.allocPrint(allocator, "{s}/{s}{s}", .{ dir, case.stem, store.suffix });
            errdefer allocator.free(path);
            try std.Io.Dir.cwd().deleteFile(defaultIo(), path);
            try lost.append(allocator, .{ .kind = store.kind, .name = store.name, .path = path });
        }
        const skipped_nodes = try expectSalvagedWithout(allocator, dir, main_path, destination, lost.items);

        // What the other files hold came along, and nothing else.
        var db = try zova.Database.open(destination);
        defer db.deinit();
        for ([_]Store{ objects, vectors, graphs }) |kind| {
            var expected: i64 = if (std.mem.eql(u8, kind.kind, "graph")) -skipped_nodes else 0;
            stores: for (case.stores) |store| {
                if (!std.mem.eql(u8, store.kind, kind.kind)) continue;
                for (case.lost) |gone| if (std.mem.eql(u8, gone.suffix, store.suffix)) continue :stores;
                const path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}{s}", .{ dir, case.stem, store.suffix }, 0);
                defer allocator.free(path);
                var source = try zova.sqlite.Database.openWithFlags(path, .read_only);
                defer source.deinit();
                var sql: [64]u8 = undefined;
                const rows = try countRawRows(&source, try std.fmt.bufPrintSentinel(&sql, "select count(*) from {s}", .{store.table}, 0));
                try std.testing.expect(rows > 0);
                expected += rows;
            }
            try std.testing.expectEqual(expected, try rowsOfKind(allocator, &db, kind.table));
        }
    }
}

/// The rows of `table` in main and in every bound store of `db`.
fn rowsOfKind(allocator: std.mem.Allocator, db: *zova.Database, table: []const u8) !i64 {
    var stmt = try db.prepare("select name from pragma_database_list where name <> 'temp'");
    defer stmt.deinit();
    var total: i64 = 0;
    while (try stmt.step() == .row) {
        const has = try std.fmt.allocPrintSentinel(allocator, "select count(*) from \"{s}\".sqlite_master where name = '{s}'", .{ stmt.columnText(0), table }, 0);
        defer allocator.free(has);
        if (try countRawRows(&db.sqlite_db, has) == 0) continue;
        const sql = try std.fmt.allocPrintSentinel(allocator, "select count(*) from \"{s}\".{s}", .{ stmt.columnText(0), table }, 0);
        defer allocator.free(sql);
        total += try countRawRows(&db.sqlite_db, sql);
    }
    return total;
}

test "cli salvage reads the commits in the WALs of a killed set whose store folder is gone (#630)" {
    if (!try cwalBuild()) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = defaultIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/set", .{tmp.sub_path[0..]});
    defer allocator.free(dir);
    try tmp.dir.createDirPath(io, "set/stores");
    try tmp.dir.createDir(io, "killed", .default_dir);
    var buffers: [4][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "set/main.zova");
    const vectors = try testingDbPath(&buffers[1], tmp.sub_path[0..], "set/vectors.zova");
    const objects = try testingDbPath(&buffers[2], tmp.sub_path[0..], "set/stores/objects.zova");
    const destination = try testingDbPath(&buffers[3], tmp.sub_path[0..], "salvaged.zova");
    const files = [_][]const u8{ "main.zova", "main.zova-wal", "vectors.zova", "vectors.zova-wal" };
    {
        try zova.createObjectStore(objects);
        try createCwalSet(main_path, vectors);
        var db = try zova.Database.open(main_path);
        defer db.deinit();
        try db.bindObjectStore(objects);
        try db.begin();
        try db.exec("insert into t values (2)");
        try db.putVector("docs", "b", .{ .f32 = &.{ 3, 4 } });
        _ = try db.putObject("lost");
        try db.commit();
        // The files as a kill leaves them: the commit is only in the WALs.
        for (files) |name| {
            var from: [64]u8 = undefined;
            var to: [64]u8 = undefined;
            try tmp.dir.copyFile(try std.fmt.bufPrint(&from, "set/{s}", .{name}), tmp.dir, try std.fmt.bufPrint(&to, "killed/{s}", .{name}), io, .{});
        }
    }
    try tmp.dir.deleteTree(io, "set");
    try tmp.dir.createDir(io, "set", .default_dir);
    for (files) |name| {
        var from: [64]u8 = undefined;
        var to: [64]u8 = undefined;
        try tmp.dir.copyFile(try std.fmt.bufPrint(&from, "killed/{s}", .{name}), tmp.dir, try std.fmt.bufPrint(&to, "set/{s}", .{name}), io, .{});
    }
    // The last commit's marker names the lost store.
    try std.testing.expectError(error.CommitSetNeedsRepair, zova.Database.open(main_path));
    try expectContains(zova.takeErrorDetail(error.CommitSetNeedsRepair).?, "copy what the other files hold with `zova salvage`");

    _ = try expectSalvagedWithout(allocator, dir, main_path, destination, &.{.{ .kind = "object", .name = "default", .path = objects }});
    var db = try zova.Database.open(destination);
    defer db.deinit();
    try std.testing.expectEqual(@as(i64, 2), try countRawRows(&db.sqlite_db, "select count(*) from t"));
    var docs = try db.vectorCollectionInfo(allocator, "docs");
    defer docs.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 2), docs.vector_count);
}

test "cli salvage names a store that only an unfinished unbind took off the list, and its advice brings it back (#930)" {
    if (!try cwalBuild()) return error.SkipZigTest;
    const io = defaultIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "set", .default_dir);
    try tmp.dir.createDir(io, "killed", .default_dir);
    var buffers: [4][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "set/main.zova");
    const vectors = try testingDbPath(&buffers[1], tmp.sub_path[0..], "set/vectors.zova");
    const objects = try testingDbPath(&buffers[2], tmp.sub_path[0..], "set/objects.zova");
    const destination = try testingDbPath(&buffers[3], tmp.sub_path[0..], "salvaged.zova");
    // The last one records how Zova left the other files.
    const files = [_][]const u8{ "main.zova", "main.zova-wal", "vectors.zova", "objects.zova", "main.zova-cwal-snap" };
    const files_of = struct {
        /// The copies keep their modification times.
        fn copyAll(dir: std.Io.Dir, names: []const []const u8, comptime from: []const u8, comptime to: []const u8) !void {
            for (names) |name| {
                var buffer: [2][64]u8 = undefined;
                const source = try std.fmt.bufPrint(&buffer[0], from ++ "/{s}", .{name});
                const copy = try std.fmt.bufPrint(&buffer[1], to ++ "/{s}", .{name});
                try dir.copyFile(source, dir, copy, defaultIo(), .{});
                const stat = try dir.statFile(defaultIo(), source, .{});
                try setModified(dir, copy, stat.mtime);
            }
        }

        /// Windows has no call that takes a path.
        fn setModified(dir: std.Io.Dir, name: []const u8, time: std.Io.Timestamp) !void {
            const file = try dir.openFile(defaultIo(), name, .{ .mode = .read_write });
            defer file.close(defaultIo());
            try file.setTimestamps(defaultIo(), .{ .modify_timestamp = .{ .new = time } });
        }
    };
    const copyAll = files_of.copyAll;
    try zova.createObjectStore(objects);
    try createCwalSet(main_path, vectors);
    {
        var db = try zova.Database.open(main_path);
        defer db.deinit();
        try db.bindObjectStore(objects);
        // The unbind has to write the vector store too.
        try db.begin();
        try db.exec("insert into t values (2)");
        try db.putVector("docs", "b", .{ .f32 = &.{ 3, 4 } });
        _ = try db.putObject("kept");
        try db.commit();
    }
    // The process dies while it unbinds the object store: main has the
    // commit in its WAL, and the vector store's WAL is still empty. The open
    // read keeps a checkpoint from copying the commit into the files.
    {
        var reader = try zova.Database.openWithOptions(main_path, .{ .read_only = true });
        defer reader.deinit();
        try reader.exec("begin; select count(*) from t");
        var db = try zova.Database.openWithOptions(main_path, .{ .busy_timeout_ms = 20 });
        defer db.deinit();
        try db.unbindObjectStore();
        try copyAll(tmp.dir, &files, "set", "killed");
    }
    try tmp.dir.deleteTree(io, "set");
    try tmp.dir.createDir(io, "set", .default_dir);
    try copyAll(tmp.dir, &files, "killed", "set");
    // Something else wrote the object store's file again.
    try files_of.setModified(tmp.dir, "set/objects.zova", .fromNanoseconds(1_000_000_000));
    try std.testing.expectError(error.CommitSetNeedsRepair, zova.Database.open(main_path));

    var salvage = try runCli(&.{ "zova", "salvage", "--json", main_path, destination });
    defer salvage.deinit();
    errdefer std.debug.print("{s}\n{s}\n", .{ salvage.stdout, salvage.stderr });
    try expectCliCode(&salvage, 0);
    for ([_][]const u8{ "\"store_unbind_unfinished\"", "objects.zova was left out", "zova relocate-stores <main.zova> object-store:default=" }) |part| try expectContains(salvage.stdout, part);
    {
        var db = try zova.Database.open(destination);
        defer db.deinit();
        try std.testing.expectEqual(@as(i64, 2), try countRawRows(&db.sqlite_db, "select count(*) from t"));
        try std.testing.expect(!try db.hasObject(zova.objectId("kept")));
    }
    var move: [std.fs.max_path_bytes + 32]u8 = undefined;
    var relocate = try runCli(&.{ "zova", "relocate-stores", main_path, try std.fmt.bufPrint(&move, "object-store:default={s}", .{objects}) });
    defer relocate.deinit();
    errdefer std.debug.print("{s}\n", .{relocate.stderr});
    try expectCliCode(&relocate, 0);
    var db = try zova.Database.open(main_path);
    defer db.deinit();
    try std.testing.expect(try db.hasObject(zova.objectId("kept")));
}

test "cli salvage of a set with a lost store reports its prepares, and refuses it with replication (#630)" {
    if (!try cwalBuild()) return error.SkipZigTest;
    const io = defaultIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [6][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "prep-main.zova");
    const store_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "prep-vectors.zova");
    const source_main = try testingDbPath(&buffers[2], tmp.sub_path[0..], "source-main.zova");
    const source_store = try testingDbPath(&buffers[3], tmp.sub_path[0..], "source-vectors.zova");
    const destination = try testingDbPath(&buffers[4], tmp.sub_path[0..], "salvaged.zova");
    const refused_destination = try testingDbPath(&buffers[5], tmp.sub_path[0..], "refused.zova");

    try createCwalSet(main_path, store_path);
    var xid: [16]u8 = @splat(0x7e);
    xid[0] = 5;
    const xid_hex = std.fmt.bytesToHex(xid, .lower);
    {
        var db = try zova.Database.open(main_path);
        defer db.deinit();
        const conn = db.cwal_conn.?;
        try conn.beginDeclared(1, 1);
        try conn.exec("insert into main.t values (2)");
        try conn.prepare(xid);
    }
    try tmp.dir.deleteFile(io, "prep-vectors.zova");
    const main_before = try fileSha256(main_path);
    var salvage = try runCli(&.{ "zova", "salvage", "--json", main_path, destination });
    defer salvage.deinit();
    try expectCliCode(&salvage, 0);
    try expectContains(salvage.stdout, "store_missing");
    try expectContains(salvage.stdout, "prepared_transactions_outstanding");
    try expectContains(salvage.stdout, &xid_hex);
    try expectContains(salvage.stdout, "name them to `zova drop-lost-stores`");
    try std.testing.expectEqual(main_before, try fileSha256(main_path));

    try createCwalSet(source_main, source_store);
    var enabled = try runCli(&.{ "zova", "replication", "enable", source_main });
    defer enabled.deinit();
    try expectCliCode(&enabled, 0);
    try tmp.dir.deleteFile(io, "source-vectors.zova");
    const source_before = try fileSha256(source_main);
    var refused = try runCli(&.{ "zova", "salvage", source_main, refused_destination });
    defer refused.deinit();
    try expectCliCode(&refused, 3);
    try expectContains(refused.stderr, "CommitSetNeedsRepair");
    try expectContains(refused.stderr, "replication-enabled");
    try expectPathMissing(refused_destination);
    try std.testing.expectEqual(source_before, try fileSha256(source_main));
}

test "cli reports the prepared transactions of a file-level copy, which refuses read-write opens and changes no file (#407)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var orig_dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const orig_dir = try testingDbPath(&orig_dir_buffer, tmp.sub_path[0..], "orig");
    var copy_dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const copy_dir = try testingDbPath(&copy_dir_buffer, tmp.sub_path[0..], "copy");
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "orig/main.zova");
    var copy_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const copy_path = try testingDbPath(&copy_buffer, tmp.sub_path[0..], "copy/main.zova");
    var destination_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const destination_path = try testingDbPath(&destination_buffer, tmp.sub_path[0..], "salvaged.zova");
    try tmp.dir.createDir(defaultIo(), "orig", .default_dir);

    var xid: [16]u8 = @splat(0x7e);
    xid[0] = 3;
    const xid_hex = std.fmt.bytesToHex(xid, .lower);
    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try db.exec("create table t(x)");
        try db.exec("insert into t values (1)");
        // Prepare through the CWAL connection: internal until P6 (#410).
        const conn = db.cwal_conn.?;
        try conn.beginDeclared(1, 1);
        try conn.exec("insert into main.t values (2)");
        try conn.prepare(xid);
    }
    // xcopy takes a `/` for the start of an option.
    if (builtin.os.tag == .windows) for ([_][]u8{ orig_dir, copy_dir }) |dir| std.mem.replaceScalar(u8, dir, '/', '\\');
    var copied = try runProcessForTest(if (builtin.os.tag == .windows)
        &.{ "xcopy", "/E", "/I", "/K", orig_dir, copy_dir }
    else
        &.{ "cp", "-a", orig_dir, copy_dir }, null, null);
    defer copied.deinit();
    try std.testing.expectEqual(@as(u8, 0), copied.code);

    var sidecar_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const sidecar = try std.fmt.bufPrintSentinel(&sidecar_buffer, "{s}-prep/{s}.zprep", .{ copy_path, &xid_hex }, 0);
    const main_before = try fileSha256(copy_path);
    const sidecar_before = try fileSha256(sidecar);

    // A read-write open of the copy is refused, naming the prepare, and
    // changes no file.
    try std.testing.expectError(error.CommitSetNeedsRepair, zova.Database.open(copy_path));
    try std.testing.expectEqual(main_before, try fileSha256(copy_path));
    try std.testing.expectEqual(sidecar_before, try fileSha256(sidecar));

    // A read-only open, `info` and `doctor` read the copy and report the
    // prepare; salvage reports it too, and carries none.
    {
        var reader = try zova.Database.openWithOptions(copy_path, .{ .read_only = true });
        defer reader.deinit();
    }
    var info = try runCli(&.{ "zova", "info", copy_path });
    defer info.deinit();
    try expectCliCode(&info, 0);
    try expectContains(info.stdout, "prepared: " ++ xid_hex ++ " another installation in_doubt\n");
    var doctor = try runCli(&.{ "zova", "doctor", copy_path });
    defer doctor.deinit();
    try expectContains(doctor.stdout, "prepared_transactions: 1\n");
    try expectContains(doctor.stdout, "prepared: " ++ xid_hex ++ " another installation in_doubt\n");
    var salvage = try runCli(&.{ "zova", "salvage", "--json", copy_path, destination_path });
    defer salvage.deinit();
    try expectCliCode(&salvage, 0);
    try expectContains(salvage.stdout, "prepared_transactions_outstanding");
    try expectContains(salvage.stdout, xid_hex ++ " (another installation)");
    try std.testing.expectEqual(main_before, try fileSha256(copy_path));
    try std.testing.expectEqual(sidecar_before, try fileSha256(sidecar));
    {
        var salvaged = try zova.Database.open(destination_path);
        defer salvaged.deinit();
        const listed = try zova.inspectPreparedTransactions(std.testing.allocator, destination_path);
        defer std.testing.allocator.free(listed);
        try std.testing.expectEqual(@as(usize, 0), listed.len);
        var rows = try salvaged.prepare("select count(*) from t");
        defer rows.deinit();
        try std.testing.expectEqual(zova.sqlite.Step.row, try rows.step());
        try std.testing.expectEqual(@as(i64, 1), rows.columnInt64(0));
    }

    // The original installation reports it as its own, and resolves it.
    const listed = try zova.inspectPreparedTransactions(std.testing.allocator, main_path);
    defer std.testing.allocator.free(listed);
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expect(listed[0].installed);
    var db = try zova.Database.open(main_path);
    defer db.deinit();
    try std.testing.expect((try db.cwal_conn.?.resolveOutcome(xid, true)).recorded);
    var rows = try db.prepare("select count(*) from t");
    defer rows.deinit();
    try std.testing.expectEqual(zova.sqlite.Step.row, try rows.step());
    try std.testing.expectEqual(@as(i64, 2), rows.columnInt64(0));
}

test "cli doctor and check categorize bound object store marker failures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "bound-marker-main.zova");

    var missing_store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const missing_store_path = try testingDbPath(&missing_store_buffer, tmp.sub_path[0..], "bound-marker-missing.zova");

    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try zova.createObjectStore(missing_store_path);
        try db.bindObjectStore(missing_store_path);
    }

    const io = std.Io.Threaded.global_single_threaded.io();
    try tmp.dir.deleteFile(io, "bound-marker-missing.zova");

    // Both open the whole set, so a missing store fails them as it fails an
    // open.
    try expectMissingStoreRefused(&.{ "zova", "doctor", main_path }, main_path, "object_store", "bound-marker-missing.zova");
    try expectMissingStoreRefused(&.{ "zova", "check", "--deep", "--json", main_path }, main_path, "object_store", "bound-marker-missing.zova");

    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "bound-marker-objects.zova");
    var epoch_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const epoch_path = try testingDbPath(&epoch_buffer, tmp.sub_path[0..], "bound-marker-epoch.zova");

    {
        var db = try zova.Database.create(epoch_path);
        defer db.deinit();
        try zova.createObjectStore(store_path);
        try db.bindObjectStore(store_path);
        _ = try db.putObject("bound epoch object");
    }

    try changeStoreFile(epoch_path, store_path, "update _zova_meta set value = '999' where key = 'object_epoch'");

    // The store alone keeps its epoch (#310): there is nothing to compare.
    var epoch_doctor = try runCli(&.{ "zova", "doctor", "--json", epoch_path });
    defer epoch_doctor.deinit();
    try expectCliCode(&epoch_doctor, 0);
    var epoch_doctor_json = try parseJson(epoch_doctor.stdout);
    defer epoch_doctor_json.deinit();
    const epoch_root = epoch_doctor_json.value.object;
    try expectJsonString(epoch_root, "command", "doctor");
    try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(epoch_root, "issue_counts", "bound_store"));
    try std.testing.expectEqual(@as(usize, 0), (try jsonWarnings(epoch_root)).len);
    try std.testing.expect(std.mem.indexOf(u8, epoch_doctor.stdout, "zova object-store bind") == null);
    try std.testing.expect(std.mem.indexOf(u8, epoch_doctor.stdout, "bound epoch object") == null);
}

test "cli doctor categorizes bound vector store marker failures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var missing_main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const missing_main_path = try testingDbPath(&missing_main_buffer, tmp.sub_path[0..], "bound-vector-missing-main.zova");

    var missing_store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const missing_store_path = try testingDbPath(&missing_store_buffer, tmp.sub_path[0..], "bound-vector-missing-vectors.zova");

    {
        var db = try zova.Database.create(missing_main_path);
        defer db.deinit();
        try zova.createVectorStore(missing_store_path);
        try db.bindVectorStore(missing_store_path);
    }

    const io = std.Io.Threaded.global_single_threaded.io();
    try tmp.dir.deleteFile(io, "bound-vector-missing-vectors.zova");

    try expectMissingStoreRefused(&.{ "zova", "doctor", missing_main_path }, missing_main_path, "vector_store", "bound-vector-missing-vectors.zova");

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "bound-vector-marker-main.zova");

    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "bound-vector-marker-vectors.zova");

    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try zova.createVectorStore(store_path);
        try db.bindVectorStore(store_path);
        try db.createVectorCollection("docs", .{ .dimensions = 2, .metric = .l2 });
        try db.putVector("docs", "private-vector-id", .{ .f32 = &.{ 1.0, 2.0 } });
    }

    try changeStoreFile(main_path, store_path, "update _zova_meta set value = '999' where key = 'vector_epoch'");

    // The store alone keeps its epoch (#310): there is nothing to compare.
    var doctor = try runCli(&.{ "zova", "doctor", "--json", main_path });
    defer doctor.deinit();
    try expectCliCode(&doctor, 0);
    var doctor_json = try parseJson(doctor.stdout);
    defer doctor_json.deinit();
    const root = doctor_json.value.object;
    try expectJsonString(root, "command", "doctor");
    try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(root, "issue_counts", "bound_store"));
    try std.testing.expectEqual(@as(usize, 0), (try jsonWarnings(root)).len);
    try std.testing.expect(std.mem.indexOf(u8, doctor.stdout, "private-vector-id") == null);
}

test "cli doctor validates bound graph store identity and epoch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "bound-graph-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "bound-graph-store.zova");

    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try zova.createGraphStore(store_path);
        try db.bindGraphStore(store_path);
        try db.createGraph("diagnostic");
    }

    var healthy = try runCli(&.{ "zova", "doctor", "--json", main_path });
    defer healthy.deinit();
    try std.testing.expectEqual(@as(u8, 0), healthy.code);
    var healthy_json = try parseJson(healthy.stdout);
    defer healthy_json.deinit();
    try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(healthy_json.value.object, "issue_counts", "bound_store"));

    try changeStoreFile(main_path, store_path, "update _zova_meta set value = '999' where key = 'graph_epoch'");

    // The store alone keeps its epoch (#310): there is nothing to compare.
    var mismatch = try runCli(&.{ "zova", "doctor", "--json", main_path });
    defer mismatch.deinit();
    try expectCliCode(&mismatch, 0);
    var mismatch_json = try parseJson(mismatch.stdout);
    defer mismatch_json.deinit();
    try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(mismatch_json.value.object, "issue_counts", "bound_store"));
    try std.testing.expectEqual(@as(usize, 0), (try jsonWarnings(mismatch_json.value.object)).len);
}

test "cli doctor categorizes every bound graph store marker failure" {
    // The open refuses the set.
    const cases = [_]struct { name: []const u8, sql: [:0]const u8, failure: []const u8 }{
        .{ .name = "magic", .sql = "update _zova_meta set value = 'wrong' where key = 'magic'", .failure = "NotZovaDatabase" },
        .{ .name = "format", .sql = "update _zova_meta set value = '999' where key = 'format_version'", .failure = "UnsupportedZovaVersion" },
        .{ .name = "role", .sql = "update _zova_meta set value = 'object_store' where key = 'store_role'", .failure = "NotZovaDatabase" },
        .{ .name = "store-id", .sql = "update _zova_meta set value = replace(value, substr(value, 1, 1), case substr(value, 1, 1) when '0' then '1' else '0' end) where key = 'store_id'", .failure = "BoundStoreInvalid" },
        .{ .name = "bound-set", .sql = "update _zova_meta set value = replace(value, substr(value, 1, 1), case substr(value, 1, 1) when '0' then '1' else '0' end) where key = 'bound_set_id'", .failure = "BoundStoreInvalid" },
    };

    inline for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], case.name ++ "-main.zova");
        var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], case.name ++ "-store.zova");
        {
            var db = try zova.Database.create(main_path);
            defer db.deinit();
            try zova.createGraphStore(store_path);
            try db.bindGraphStore(store_path);
        }
        try changeStoreFile(main_path, store_path, case.sql);
        const main_before = try fileSha256(main_path);
        const store_before = try fileSha256(store_path);
        var doctor = try runCli(&.{ "zova", "doctor", "--json", main_path });
        defer doctor.deinit();
        errdefer std.debug.print("case {s}: {s}\n", .{ case.name, doctor.stderr });
        try std.testing.expectEqual(@as(u8, 3), doctor.code);
        try expectContains(doctor.stderr, case.failure);
        try std.testing.expectEqual(main_before, try fileSha256(main_path));
        try std.testing.expectEqual(store_before, try fileSha256(store_path));
    }
}

test "cli doctor and check name the malformed epoch of each store, on a CWAL set and on one without CWAL (#466)" {
    // Per store: how its epoch is broken, the kind that names it and, when
    // SQLite cannot read it, the error. No SQL: a byte of a page is changed.
    const cases = [_]struct { kind: zova.StoreKind, name: []const u8, sql: ?[:0]const u8, issue: []const u8, unreadable: ?[]const u8 = null }{
        .{ .kind = .object, .name = "default", .sql = null, .issue = "object_epoch_unreadable", .unreadable = "Corrupt" },
        .{ .kind = .object, .name = "other", .sql = "delete from _zova_meta where key = 'object_epoch'", .issue = "missing_object_epoch" },
        .{ .kind = .vector, .name = "default", .sql = "update _zova_meta set value = 'not-an-integer' where key = 'vector_epoch'", .issue = "vector_epoch_invalid" },
        .{ .kind = .vector, .name = "images", .sql = "update _zova_meta set value = '-1' where key = 'vector_epoch'", .issue = "vector_epoch_invalid" },
        .{ .kind = .vector, .name = "huge", .sql = "update _zova_meta set value = '9223372036854775807' where key = 'vector_epoch'", .issue = "vector_epoch_invalid" },
        .{ .kind = .graph, .name = "default", .sql = "alter table _zova_meta rename to saved_meta; create view _zova_meta as select key, case when key = 'graph_epoch' then json_extract('invalid', '$') else value end as value from saved_meta", .issue = "graph_epoch_unreadable", .unreadable = "SqliteError" },
    };
    for ([_]bool{ false, true }) |plain| {
        if (plain and !try cwalBuild()) continue;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "epoch-main.zova");
        var path_buffers: [cases.len][std.fs.max_path_bytes]u8 = undefined;
        var paths: [cases.len + 1][:0]const u8 = undefined;
        paths[0] = main_path;
        {
            var db = try zova.Database.create(main_path);
            defer db.deinit();
            for (cases, 0..) |case, index| {
                var name_buffer: [64]u8 = undefined;
                const file = try std.fmt.bufPrint(&name_buffer, "epoch-{s}-{s}.zova", .{ @tagName(case.kind), case.name });
                const store_path = try testingDbPath(&path_buffers[index], tmp.sub_path[0..], file);
                paths[index + 1] = store_path;
                switch (case.kind) {
                    .object => try zova.createObjectStore(store_path),
                    .vector => try zova.createVectorStore(store_path),
                    .graph => try zova.createGraphStore(store_path),
                }
                try db.bindNamedStore(case.kind, case.name, store_path);
            }
        }
        if (plain) try makePlain(&paths);
        for (cases, paths[1..]) |case, store_path| {
            if (case.sql) |sql| try changeStoreFile(main_path, store_path, sql) else try damageEpoch(main_path, store_path, "object_epoch");
        }
        var before: [paths.len][32]u8 = undefined;
        for (paths, &before) |path, *digest| digest.* = try fileSha256(path);

        // Without CWAL only doctor reads the set: check refuses it (#687).
        const commands: []const []const []const u8 = if (plain)
            &.{&.{ "zova", "doctor", "--json", main_path }}
        else
            &.{ &.{ "zova", "doctor", "--json", main_path }, &.{ "zova", "check", "--deep", "--json", main_path }, &.{ "zova", "check", "--json", main_path } };
        for (commands) |args| {
            var result = try runCli(args);
            defer result.deinit();
            errdefer std.debug.print("plain={} {s}: {s}\n", .{ plain, args[1], result.stderr });
            try expectCliCode(&result, 4);
            if (args.len == 5) {
                // integrity_check finds the changed index entry itself.
                try expectContains(result.stderr, "\"kind\": \"sqlite integrity_check failed\"");
                try expectContains(result.stderr, "in the object_store \\\"default\\\" (");
                continue;
            }
            var json = try parseJson(result.stderr);
            defer json.deinit();
            const root = json.value.object;
            try std.testing.expectEqual(@as(i64, cases.len), try jsonObjectInt(root, "issue_counts", "bound_store"));
            const issues = (root.get("issues") orelse return error.MissingJsonField).array.items;
            try std.testing.expectEqual(cases.len, issues.len);
            for (cases, issues) |case, issue| {
                try expectJsonString(issue.object, "area", "bound_store");
                try expectJsonString(issue.object, "kind", case.issue);
                try expectJsonString(issue.object, "store", case.name);
            }
            if (args.len == 4 and std.mem.eql(u8, args[1], "check")) {
                try expectJsonString(root, "status", "error");
                try expectJsonString(root, "command", "check");
                try expectJsonString(root, "kind", "store_epoch");
                try expectJsonString(root, "quick_check", "ok");
                try std.testing.expect(root.get("deep_check") == null);
            }
        }
        for (paths, before) |path, digest| try std.testing.expectEqual(digest, try fileSha256(path));
        if (plain) continue;

        var text = try runCli(&.{ "zova", "check", main_path });
        defer text.deinit();
        try expectCliCode(&text, 4);
        try std.testing.expectEqualStrings("", text.stdout);
        try expectContains(text.stderr, "quick_check: ok\nstore_epochs: failed\n");
        for (cases) |case| {
            var line_buffer: [160]u8 = undefined;
            const line = try std.fmt.bufPrint(&line_buffer, "  area=bound_store kind={s} severity=error detail={s} store={s}\n", .{ case.issue, case.unreadable orelse "BoundStoreInvalid", case.name });
            try expectContains(text.stderr, line);
        }
        // The open accepts such a store, and `info` shows no epoch.
        var summary = try runCli(&.{ "zova", "info", main_path });
        defer summary.deinit();
        try expectCliCode(&summary, 0);
        {
            // A write to the damaged store, and a list with epochs, name it.
            var db = try zova.Database.open(main_path);
            defer db.deinit();
            try std.testing.expectError(error.Corrupt, db.putObject("one"));
            try expectContains(zova.takeErrorDetail(error.Corrupt) orelse return error.NoDetail, "object_store \"default\"");
            try std.testing.expectError(error.Corrupt, db.listStores(std.testing.allocator));
            try expectContains(zova.takeErrorDetail(error.Corrupt) orelse return error.NoDetail, "object_store \"default\"");
        }
        // Binding a store again gives it a new epoch. Those whose metadata
        // SQLite cannot read are left out: that is no epoch problem.
        for (cases, paths[1..]) |case, store_path| {
            errdefer std.debug.print("{s} {s}\n", .{ @tagName(case.kind), case.name });
            const group = switch (case.kind) {
                inline else => |kind| @tagName(kind) ++ "-store",
            };
            for ([_][]const []const u8{ &.{ "zova", group, "info", main_path }, &.{ "zova", group, "info", "--name", case.name, main_path } }) |args| {
                var info = try runCli(args);
                defer info.deinit();
                try expectCliCode(&info, 0);
                try expectContains(info.stdout, store_path);
            }
            if (case.unreadable != null) continue;
            var unbind = try runCli(&.{ "zova", group, "unbind", "--name", case.name, main_path });
            defer unbind.deinit();
            try expectCliCode(&unbind, 0);
            var bind = try runCli(&.{ "zova", group, "bind", "--name", case.name, main_path, store_path });
            defer bind.deinit();
            try expectCliCode(&bind, 0);
        }
        var doctor = try runCli(&.{ "zova", "doctor", "--json", main_path });
        defer doctor.deinit();
        try expectCliCode(&doctor, 4);
        var json = try parseJson(doctor.stderr);
        defer json.deinit();
        try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(json.value.object, "issue_counts", "bound_store"));
        try expectContains(doctor.stderr, "object_epoch_unreadable");
        try expectContains(doctor.stderr, "graph_epoch_unreadable");
        var check = try runCli(&.{ "zova", "check", main_path });
        defer check.deinit();
        try expectCliCode(&check, 4);
        try expectContains(check.stderr, "issue_count: 2\n");
        try expectContains(check.stderr, "kind=graph_epoch_unreadable");
    }
}

/// Another handle's work between a bind and the report of its result (#796).
const AfterBind = struct {
    var main: [:0]const u8 = undefined;
    var other: [:0]const u8 = undefined;
    var kind: zova.StoreKind = undefined;
    var replace: bool = undefined;
    var failure: ?anyerror = null;

    fn run() void {
        failure = null;
        change() catch |err| {
            failure = err;
        };
    }

    /// Unbind the store and, with `replace`, bind another by the same name.
    fn change() !void {
        var db = try zova.Database.open(main);
        defer db.deinit();
        try db.unbindNamedStore(kind, "late");
        if (replace) try db.bindNamedStore(kind, "late", other);
    }
};

test "cli bind reports the bind when another handle unbinds the store at once (#796)" {
    cli.common.report_hook = AfterBind.run;
    defer cli.common.report_hook = null;
    for ([_]zova.StoreKind{ .object, .vector, .graph }) |kind| for ([_]bool{ false, true }) |replace| {
        errdefer std.debug.print("{s}, another store bound: {}\n", .{ @tagName(kind), replace });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
        const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "late-main.zova");
        const store_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "late-store.zova");
        const other_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "late-other.zova");
        const group = switch (kind) {
            inline else => |tag| @tagName(tag) ++ "-store",
        };
        {
            var db = try zova.Database.create(main_path);
            db.deinit();
        }
        for ([_][:0]const u8{ store_path, other_path }) |path| switch (kind) {
            .object => try zova.createObjectStore(path),
            .vector => try zova.createVectorStore(path),
            .graph => try zova.createGraphStore(path),
        };
        AfterBind.main = main_path;
        AfterBind.other = other_path;
        AfterBind.kind = kind;
        AfterBind.replace = replace;
        for ([_]bool{ false, true }) |json| {
            var bind = try runCli(if (json) &.{ "zova", group, "bind", "--json", "--name", "late", main_path, store_path } else &.{ "zova", group, "bind", "--name", "late", main_path, store_path });
            defer bind.deinit();
            if (AfterBind.failure) |err| return err;
            try expectCliCode(&bind, 0);
            try std.testing.expectEqualStrings("", bind.stderr);
            try std.testing.expect(std.mem.indexOf(u8, bind.stdout, "store_id") == null);
            if (json) {
                var report = try parseJson(bind.stdout);
                defer report.deinit();
                try expectJsonString(report.value.object, "status", "ok");
                try expectJsonString(report.value.object, "path", store_path);
                try expectJsonBool(report.value.object, "bound", true);
            } else {
                var line: [std.fs.max_path_bytes + 16]u8 = undefined;
                try expectContains(bind.stdout, try std.fmt.bufPrint(&line, "\npath: {s}\nbound: true\n", .{store_path}));
            }
            var db = try zova.Database.open(main_path);
            defer db.deinit();
            if (replace) try db.unbindNamedStore(kind, "late");
        }
    };
}

test "cli bind prints the store path as given, with its store_id (#796)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const relative_dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer std.testing.allocator.free(relative_dir);
    const dir = try absolutePathAlloc(relative_dir);
    defer std.testing.allocator.free(dir);
    const absolute = try std.fs.path.join(std.testing.allocator, &.{ dir, "absolute.zova" });
    defer std.testing.allocator.free(absolute);

    var created = try runCliProcessInCwd(&.{ "zova", "object-store", "create", "plain.zova" }, dir);
    defer created.deinit();
    try expectCliCode(&created, 0);
    {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        var db = try zova.Database.create(try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova"));
        db.deinit();
    }
    for ([_][]const u8{ "plain.zova", "./dotted.zova", absolute }) |path| {
        errdefer std.debug.print("store path {s}\n", .{path});
        if (!std.mem.eql(u8, path, "plain.zova")) {
            var create = try runCliProcessInCwd(&.{ "zova", "object-store", "create", path }, dir);
            defer create.deinit();
            try expectCliCode(&create, 0);
        }
        var bind = try runCliProcessInCwd(&.{ "zova", "object-store", "bind", "--json", "main.zova", path }, dir);
        defer bind.deinit();
        try expectCliCode(&bind, 0);
        var report = try parseJson(bind.stdout);
        defer report.deinit();
        try expectJsonString(report.value.object, "path", path);
        const store_id = report.value.object.get("store_id") orelse return error.MissingJsonField;
        try std.testing.expectEqual(@as(usize, 64), store_id.string.len);
        var info = try runCliProcessInCwd(&.{ "zova", "object-store", "info", "--json", "main.zova" }, dir);
        defer info.deinit();
        var listed = try parseJson(info.stdout);
        defer listed.deinit();
        try expectJsonString(listed.value.object, "store_id", store_id.string);
        var unbind = try runCliProcessInCwd(&.{ "zova", "object-store", "unbind", "main.zova" }, dir);
        defer unbind.deinit();
        try expectCliCode(&unbind, 0);
    }
}

test "cli store creation and split name the WAL or journal that a deleted database left, and keep it (#821)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "left-main.zova");
    const store_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "left-store.zova");
    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        _ = try db.putObject("in main");
    }
    for ([_][]const u8{ "left-store.zova-wal", "left-store.zova-journal" }) |side| {
        errdefer std.debug.print("{s}\n", .{side});
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = side, .data = "commits of another database" });
        for ([_][]const []const u8{
            &.{ "zova", "object-store", "create", store_path },
            &.{ "zova", "object-store", "create", "--json", store_path },
            &.{ "zova", "vector-store", "create", store_path },
            &.{ "zova", "graph-store", "create", store_path },
            &.{ "zova", "split", "--objects", main_path, store_path },
            &.{ "zova", "split", "--objects", "--json", main_path, store_path },
        }) |args| {
            errdefer std.debug.print("{s} {s}\n", .{ args[1], args[2] });
            var refused = try runCli(args);
            defer refused.deinit();
            errdefer std.debug.print("{s}", .{refused.stderr});
            try std.testing.expect(refused.code != 0);
            try expectContains(refused.stderr, "DestinationExists");
            try expectContains(refused.stderr, side);
            try expectContains(refused.stderr, "delete it, or use another name");
            try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "left-store.zova", .{}));
        }
        const kept = try tmp.dir.readFileAlloc(std.testing.io, side, std.testing.allocator, .limited(1024));
        defer std.testing.allocator.free(kept);
        try std.testing.expectEqualStrings("commits of another database", kept);
        try tmp.dir.deleteFile(std.testing.io, side);
    }
    var split = try runCli(&.{ "zova", "split", "--objects", main_path, store_path });
    defer split.deinit();
    try std.testing.expectEqual(@as(u8, 0), split.code);
}

/// Another handle's commit between two reads of one command: an object, a
/// vector, a row and a key together, so any committed state holds as many of
/// each.
const CommitBetweenReads = struct {
    var path: [:0]const u8 = undefined;
    var commits: u8 = 0;
    /// The points between two reads that pass before the commit.
    var skip: u8 = 0;
    var failure: ?anyerror = null;

    fn arm(main: [:0]const u8) void {
        path = main;
        skip = 0;
        commits = 0;
        failure = null;
        cli.common.read_hook = run;
    }

    fn run(_: *zova.Database) void {
        if (commits != 0) return;
        if (skip != 0) {
            skip -= 1;
            return;
        }
        commits += 1;
        commit() catch |err| {
            failure = err;
        };
    }

    fn commit() !void {
        var db = try zova.Database.open(path);
        defer db.deinit();
        try add(&db, "two");
    }

    fn add(db: *zova.Database, name: []const u8) !void {
        try db.begin();
        errdefer db.rollback() catch {};
        _ = try db.putObject(name);
        try db.putVector("docs", name, .{ .f32 = &.{ 1.0, 2.0 } });
        try db.exec("insert into things(name) values ('x')");
        try db.kvPut("things", name, "x");
        try db.commit();
    }

    fn create(main: [:0]const u8, stores: ?[2][:0]const u8) !void {
        var db = try zova.Database.create(main);
        defer db.deinit();
        if (stores) |files| {
            try zova.createObjectStore(files[0]);
            try zova.createVectorStore(files[1]);
            try db.bindNamedStore(.object, "default", files[0]);
            try db.bindNamedStore(.vector, "default", files[1]);
        }
        try db.createVectorCollection("docs", .{ .dimensions = 2, .metric = .l2 });
        try db.exec("create table things(id integer primary key, name text)");
        try add(&db, "one");
    }

    /// The one commit succeeded, and the report counts `expected` objects
    /// and as many vectors.
    fn check(result: *const CliResult, expected: i64) !void {
        if (failure) |err| return err;
        try std.testing.expectEqual(@as(u8, 1), commits);
        errdefer std.debug.print("{s}{s}", .{ result.stdout, result.stderr });
        try std.testing.expectEqual(@as(u8, 0), result.code);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, result.stdout, .{});
        defer parsed.deinit();
        for ([_][2][]const u8{ .{ "objects", "count" }, .{ "vectors", "rows" } }) |name| {
            const group = parsed.value.object.get(name[0]) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(expected, (group.object.get(name[1]) orelse return error.TestUnexpectedResult).integer);
        }
    }
};

test "cli info and stats report the numbers of one moment beside a writer" {
    defer cli.common.read_hook = null;
    for ([_]bool{ false, true }) |bound| for ([_][]const u8{ "info", "stats" }) |command| {
        errdefer std.debug.print("{s}, stores bound: {}\n", .{ command, bound });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
        const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "moment.zova");
        const objects = try testingDbPath(&buffers[1], tmp.sub_path[0..], "moment-objects.zova");
        const vectors = try testingDbPath(&buffers[2], tmp.sub_path[0..], "moment-vectors.zova");
        try CommitBetweenReads.create(main_path, if (bound) .{ objects, vectors } else null);
        CommitBetweenReads.arm(main_path);
        var beside = try runCli(&.{ "zova", command, "--json", main_path });
        defer beside.deinit();
        try CommitBetweenReads.check(&beside, 1);
        // The next one sees the commit.
        var after = try runCli(&.{ "zova", command, "--json", main_path });
        defer after.deinit();
        try CommitBetweenReads.check(&after, 2);
    };
}

/// A statement of the command's own handle fails between two of its reads,
/// as with a page that cannot be read. SQLite ends the transaction then.
const ReadErrorBetweenReads = struct {
    const c = zova.sqlite.c;
    /// The points between two reads that pass before the error.
    var skip: u8 = 0;
    var dropped: bool = false;

    fn arm(points: u8) void {
        skip = points;
        dropped = false;
        cli.common.read_hook = run;
    }

    fn run(db: *zova.Database) void {
        if (dropped) return;
        if (skip != 0) {
            skip -= 1;
            return;
        }
        const handle = db.sqlite_db.handle;
        const held = c.sqlite3_get_autocommit(handle) == 0;
        if (c.sqlite3_create_function_v2(handle, "zova_test_read_error", 0, c.SQLITE_UTF8, null, fail, null, null, null) != c.SQLITE_OK) return;
        db.exec("select zova_test_read_error() from sqlite_schema") catch {};
        dropped = held and c.sqlite3_get_autocommit(handle) != 0;
    }

    fn fail(context: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
        c.sqlite3_result_error_code(context, c.SQLITE_IOERR);
    }
};

test "cli reads what is left after an error that ends its read (#848)" {
    defer cli.common.read_hook = null;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [4][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "error.zova");
    const objects = try testingDbPath(&buffers[1], tmp.sub_path[0..], "error-objects.zova");
    const vectors = try testingDbPath(&buffers[2], tmp.sub_path[0..], "error-vectors.zova");
    const copy = try testingDbPath(&buffers[3], tmp.sub_path[0..], "error-copy.zova");
    try CommitBetweenReads.create(main_path, .{ objects, vectors });
    for ([_][]const []const u8{
        &.{ "zova", "info", "--json", main_path },
        &.{ "zova", "stats", "--json", main_path },
        &.{ "zova", "doctor", "--json", main_path },
        &.{ "zova", "doctor", "--json", main_path },
        &.{ "zova", "check", "--deep", "--json", main_path },
    }, [_]u8{ 0, 0, 0, 1, 0 }) |args, points| {
        errdefer std.debug.print("^ {s}, points before the error: {d}\n", .{ args[1], points });
        cli.common.read_hook = null;
        var clean = try runCli(args);
        defer clean.deinit();
        ReadErrorBetweenReads.arm(points);
        var after = try runCli(args);
        defer after.deinit();
        try std.testing.expect(ReadErrorBetweenReads.dropped);
        try std.testing.expectEqual(clean.code, after.code);
        // The same numbers; the checks also say that they no longer belong
        // to one moment.
        const says = std.mem.eql(u8, args[1], "doctor") or std.mem.eql(u8, args[1], "check");
        try std.testing.expectEqual(says, std.mem.indexOf(u8, clean.stdout, "\"one_moment\": true") != null);
        const expected = try std.mem.replaceOwned(u8, std.testing.allocator, clean.stdout, "\"one_moment\": true", "\"one_moment\": false");
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, after.stdout);
        if (!says) continue;
        // `args` without `--json`.
        var words: [4][]const u8 = undefined;
        var len: usize = 0;
        for (args) |word| if (!std.mem.eql(u8, word, "--json")) {
            words[len] = word;
            len += 1;
        };
        ReadErrorBetweenReads.arm(points);
        var text = try runCli(words[0..len]);
        defer text.deinit();
        try expectContains(text.stdout, "one_moment: false (");
        cli.common.read_hook = null;
        var clean_text = try runCli(words[0..len]);
        defer clean_text.deinit();
        try std.testing.expect(std.mem.indexOf(u8, clean_text.stdout, "one_moment") == null);
    }
    // While the plan is made, or during the copy.
    for ([_]u8{ 0, 1, 0, 1, 2 }, [_]bool{ true, true, false, false, false }) |points, dry_run| {
        errdefer std.debug.print("^ salvage, dry run: {}, points before the error: {d}\n", .{ dry_run, points });
        tmp.dir.deleteFile(std.testing.io, "error-copy.zova") catch {};
        ReadErrorBetweenReads.arm(points);
        var result = try runCli(if (dry_run)
            &.{ "zova", "salvage", "--dry-run", "--json", main_path }
        else
            &.{ "zova", "salvage", "--json", main_path, copy });
        defer result.deinit();
        try std.testing.expect(ReadErrorBetweenReads.dropped);
        try expectSalvagedAt(&result, if (dry_run) "recoverable" else "copied", 1, false);
    }
}

/// The numbers under `group` in a salvage report, all of them `expected`.
fn expectSalvaged(result: *const CliResult, group: []const u8, expected: i64) !void {
    return expectSalvagedAt(result, group, expected, true);
}

fn expectSalvagedAt(result: *const CliResult, group: []const u8, expected: i64, one_moment: bool) !void {
    errdefer std.debug.print("{s}{s}", .{ result.stdout, result.stderr });
    try std.testing.expectEqual(@as(u8, 0), result.code);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, result.stdout, .{});
    defer parsed.deinit();
    const counts = (parsed.value.object.get(group) orelse return error.TestUnexpectedResult).object;
    for ([_][]const u8{ "user_rows", "kv_entries", "objects", "vectors" }) |name| {
        errdefer std.debug.print("{s}.{s}\n", .{ group, name });
        try std.testing.expectEqual(expected, (counts.get(name) orelse return error.TestUnexpectedResult).integer);
    }
    try std.testing.expectEqual(one_moment, (parsed.value.object.get("one_moment") orelse return error.TestUnexpectedResult).bool);
}

test "cli salvage copies a set that replicates and changes none of its files, and copies a standby (#938)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [6][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "source.zova");
    const objects = try testingDbPath(&buffers[1], tmp.sub_path[0..], "source-objects.zova");
    const vectors = try testingDbPath(&buffers[2], tmp.sub_path[0..], "source-vectors.zova");
    const standby = try testingDbPath(&buffers[3], tmp.sub_path[0..], "standby.zova");
    const bootstrap = try testingDbPath(&buffers[4], tmp.sub_path[0..], "bootstrap");
    try CommitBetweenReads.create(main_path, .{ objects, vectors });
    {
        var db = try zova.Database.open(main_path);
        defer db.deinit();
        try db.enableReplication(.{});
        try CommitBetweenReads.add(&db, "two");
        _ = try db.exportBootstrap(bootstrap, null);
    }
    try zova.replication.Standby.create(standby, bootstrap);
    for ([_][:0]const u8{ main_path, standby }, [_][]const u8{ "copy-a.zova", "copy-b.zova" }) |source, name| {
        // `runCli` checks the files, but the open of a standby can change them.
        SalvageSource.open = source.ptr == standby.ptr;
        defer SalvageSource.open = false;
        errdefer std.debug.print("{s}\n", .{source});
        var plan = try runCli(&.{ "zova", "salvage", "--dry-run", "--json", source });
        defer plan.deinit();
        try expectSalvaged(&plan, "recoverable", 2);
        var copy_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const copy = try testingDbPath(&copy_buffer, tmp.sub_path[0..], name);
        var result = try runCli(&.{ "zova", "salvage", "--json", source, copy });
        defer result.deinit();
        try expectSalvaged(&result, "copied", 2);
    }
}

test "cli salvage copies one moment beside a writer (#848)" {
    defer cli.common.read_hook = null;
    // The commit comes while the plan is made, or during the copy.
    for ([_]bool{ false, true }) |bound| for ([_]u8{ 0, 1, 2 }) |skip| for ([_]bool{ true, false }) |dry_run| {
        if (dry_run and skip == 2) continue;
        errdefer std.debug.print("stores bound: {}, dry run: {}, points before the commit: {d}\n", .{ bound, dry_run, skip });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffers: [4][std.fs.max_path_bytes]u8 = undefined;
        const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "moment.zova");
        const objects = try testingDbPath(&buffers[1], tmp.sub_path[0..], "moment-objects.zova");
        const vectors = try testingDbPath(&buffers[2], tmp.sub_path[0..], "moment-vectors.zova");
        const copy = try testingDbPath(&buffers[3], tmp.sub_path[0..], "moment-copy.zova");
        try CommitBetweenReads.create(main_path, if (bound) .{ objects, vectors } else null);
        // Salvage keeps other programs off a set that nobody has open.
        var writer = try zova.Database.open(main_path);
        defer writer.deinit();
        SalvageSource.open = true;
        defer SalvageSource.open = false;
        CommitBetweenReads.arm(main_path);
        CommitBetweenReads.skip = skip;
        var beside = try runCli(if (dry_run)
            &.{ "zova", "salvage", "--dry-run", "--json", main_path }
        else
            &.{ "zova", "salvage", "--json", main_path, copy });
        defer beside.deinit();
        if (CommitBetweenReads.failure) |err| return err;
        try std.testing.expectEqual(@as(u8, 1), CommitBetweenReads.commits);
        try expectSalvaged(&beside, "recoverable", 1);
        // The next one sees the commit.
        var after = try runCli(&.{ "zova", "salvage", "--dry-run", "--json", main_path });
        defer after.deinit();
        try expectSalvaged(&after, "recoverable", 2);
        if (dry_run) continue;
        try expectSalvaged(&beside, "copied", 1);
        var copied = try runCli(&.{ "zova", "salvage", "--dry-run", "--json", copy });
        defer copied.deinit();
        try expectSalvaged(&copied, "recoverable", 1);
    };
}

test "cli bind suggests a split only when main holds data of the store's kind (#796)" {
    defer cli.common.report_hook = null;
    for ([_]zova.StoreKind{ .object, .vector, .graph }) |kind| {
        errdefer std.debug.print("{s}\n", .{@tagName(kind)});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
        const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "advice-main.zova");
        const store_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "advice-store.zova");
        const other_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "advice-other.zova");
        const group = switch (kind) {
            inline else => |tag| @tagName(tag) ++ "-store",
        };
        for ([_][:0]const u8{ store_path, other_path }) |path| switch (kind) {
            .object => try zova.createObjectStore(path),
            .vector => try zova.createVectorStore(path),
            .graph => try zova.createGraphStore(path),
        };
        {
            var db = try zova.Database.create(main_path);
            defer db.deinit();
            try db.bindNamedStore(kind, "late", other_path);
        }
        AfterBind.main = main_path;
        AfterBind.kind = kind;
        AfterBind.replace = false;
        // The store that refused the bind goes before the command looks for
        // the cause: main holds nothing to split.
        cli.common.report_hook = AfterBind.run;
        var gone = try runCli(&.{ "zova", group, "bind", "--json", "--name", "late", main_path, store_path });
        defer gone.deinit();
        cli.common.report_hook = null;
        if (AfterBind.failure) |err| return err;
        try std.testing.expect(gone.code != 0);
        try expectContains(gone.stderr, "BoundStoreExists");
        try std.testing.expect(std.mem.indexOf(u8, gone.stderr, "split") == null);

        {
            var db = try zova.Database.open(main_path);
            defer db.deinit();
            switch (kind) {
                .object => _ = try db.putObject("held by main"),
                .vector => try db.createVectorCollection("held", .{ .dimensions = 2, .metric = .cosine }),
                .graph => try db.createGraph("held"),
            }
        }
        var held = try runCli(&.{ "zova", group, "bind", "--json", "--name", "late", main_path, store_path });
        defer held.deinit();
        try std.testing.expect(held.code != 0);
        try expectContains(held.stderr, "\"kind\": \"split required\"");
        try expectContains(held.stderr, "\"error\": \"BoundStoreExists\"");
    }
}

/// Drops the extension that the running command installed (#796).
const DropInstalled = struct {
    var path: [:0]const u8 = undefined;
    var failure: ?anyerror = null;

    fn run() void {
        failure = null;
        drop() catch |err| {
            failure = err;
        };
    }

    fn drop() !void {
        var db = try zova.Database.open(path);
        defer db.deinit();
        try db.dropExtension("trgm");
    }
};

test "cli extension install reports the install when the extension is dropped at once (#796)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "dropped.zova");
    {
        var db = try zova.Database.create(path);
        db.deinit();
    }
    DropInstalled.path = path;
    cli.common.report_hook = DropInstalled.run;
    defer cli.common.report_hook = null;

    var text = try runCli(&.{ "zova", "extension", "install", path, "trgm" });
    defer text.deinit();
    if (DropInstalled.failure) |err| return err;
    try expectCliCode(&text, 0);
    var expected: [std.fs.max_path_bytes + 64]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "extension-install: ok\npath: {s}\nname: trgm\n", .{path}), text.stdout);

    var json = try runCli(&.{ "zova", "extension", "install", "--json", path, "trgm" });
    defer json.deinit();
    if (DropInstalled.failure) |err| return err;
    try expectCliCode(&json, 0);
    var report = try parseJson(json.stdout);
    defer report.deinit();
    try expectJsonString(report.value.object, "status", "ok");
    try expectJsonString(report.value.object, "name", "trgm");
    try std.testing.expect(report.value.object.get("extension") == null);
}

/// Damages the replication state file, so that the read of the position
/// fails, and keeps its bytes (#796).
const DamageState = struct {
    var path: []const u8 = undefined;
    var saved: ?[]u8 = null;
    var failure: ?anyerror = null;

    fn run() void {
        failure = null;
        damage() catch |err| {
            failure = err;
        };
    }

    fn damage() !void {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(defaultIo(), path, std.testing.allocator, .limited(1 << 20));
        saved = bytes;
        const zeros = try std.testing.allocator.alloc(u8, bytes.len);
        defer std.testing.allocator.free(zeros);
        @memset(zeros, 0);
        try write(zeros);
    }

    fn restore() !void {
        const bytes = saved orelse return error.StateNotDamaged;
        defer {
            std.testing.allocator.free(bytes);
            saved = null;
        }
        try write(bytes);
    }

    fn write(bytes: []const u8) !void {
        const file = try std.Io.Dir.cwd().openFile(defaultIo(), path, .{ .mode = .read_write });
        defer file.close(defaultIo());
        try file.writePositionalAll(defaultIo(), bytes, 0);
    }
};

test "cli replication set, remint and produce report the change when the position cannot be read (#796)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "unread.zova");
    {
        var db = try zova.Database.create(path);
        defer db.deinit();
        try db.enableReplication(.{});
    }
    const state_path = try std.fmt.allocPrint(std.testing.allocator, "{s}-repl/state", .{path});
    defer std.testing.allocator.free(state_path);
    DamageState.path = state_path;
    defer cli.common.report_hook = null;

    for ([_]bool{ false, true }) |json| {
        const commands = [_][]const []const u8{
            if (json) &.{ "zova", "replication", "set", "--json", "--policy", "retain", path } else &.{ "zova", "replication", "set", "--policy", "retain", path },
            if (json) &.{ "zova", "replication", "remint", "--json", path } else &.{ "zova", "replication", "remint", path },
        };
        for (commands) |args| {
            errdefer std.debug.print("{s}, json: {}\n", .{ args[2], json });
            cli.common.report_hook = DamageState.run;
            var result = try runCli(args);
            defer result.deinit();
            cli.common.report_hook = null;
            if (DamageState.failure) |err| return err;
            try DamageState.restore();
            try expectUnreadPosition(&result, path, args[2], json);
        }
    }

    // `produce` runs until SIGINT, which its handler takes.
    cli.common.report_hook = DamageState.run;
    var produce: CliProduceRun = .{ .path = path };
    const thread = try std.Thread.spawn(.{}, CliProduceRun.run, .{&produce});
    var running = false;
    {
        errdefer thread.join();
        var db = try zova.Database.open(path);
        defer db.deinit();
        var attempt: usize = 0;
        while (attempt < 500 and !running) : (attempt += 1) {
            running = (try db.replicationStatus(std.testing.allocator)).producer_running;
            if (!running) try std.Io.sleep(defaultIo(), .fromMilliseconds(10), .awake);
        }
    }
    try StopSignal.raise();
    thread.join();
    cli.common.report_hook = null;
    try std.testing.expect(running);
    if (produce.err) |err| return err;
    var produced = produce.result.?;
    defer produced.deinit();
    if (DamageState.failure) |err| return err;
    try DamageState.restore();
    try expectUnreadPosition(&produced, path, "produce", true);

    // The changes were made: the policy is the one that was set.
    var status = try runCli(&.{ "zova", "replication", "status", path });
    defer status.deinit();
    try expectCliCode(&status, 0);
    try expectContains(status.stdout, "retain");
}

fn expectUnreadPosition(result: *const CliResult, path: []const u8, action: []const u8, json: bool) !void {
    try expectCliCode(result, 0);
    try std.testing.expectEqualStrings("", result.stderr);
    var expected: [std.fs.max_path_bytes + 64]u8 = undefined;
    if (!json) return std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "replication {s}: ok\npath: {s}\n", .{ action, path }), result.stdout);
    var report = try parseJson(result.stdout);
    defer report.deinit();
    try expectJsonString(report.value.object, "status", "ok");
    try expectJsonString(report.value.object, "command", try std.fmt.bufPrint(&expected, "replication {s}", .{action}));
    try expectJsonString(report.value.object, "path", path);
    try std.testing.expect(report.value.object.get("history") == null);
}

test "cli bind names the store whose epoch is on a damaged page, and binds nothing (#466)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "damaged-main.zova");
    const store_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "damaged-store.zova");
    {
        try zova.createObjectStore(store_path);
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try db.bindObjectStore(store_path);
        _ = try db.putObject("one");
        try db.unbindObjectStore();
    }
    try damageEpoch(main_path, store_path, "object_epoch");
    for ([_]bool{ false, true }) |json| {
        var bind = try runCli(if (json) &.{ "zova", "object-store", "bind", "--json", main_path, store_path } else &.{ "zova", "object-store", "bind", main_path, store_path });
        defer bind.deinit();
        errdefer std.debug.print("{s}\n", .{bind.stderr});
        try expectCliCode(&bind, 3);
        for ([_][]const u8{ "Corrupt", "damaged-store.zova", "object_epoch", "nothing was bound" }) |part| try expectContains(bind.stderr, part);
    }
    // The database works on, without the store.
    var check = try runCli(&.{ "zova", "check", "--deep", main_path });
    defer check.deinit();
    try expectCliCode(&check, 0);
    var db = try zova.Database.open(main_path);
    defer db.deinit();
    var stores = try db.listStores(std.testing.allocator);
    defer stores.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), stores.items.len);
}

test "cli check without --deep names every store with a malformed epoch, and checks nothing else of Zova's (#466)" {
    if (!try cwalBuild()) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "many-main.zova");
    // More stores than the issues doctor lists.
    const count = 12;
    var path_buffers: [count][std.fs.max_path_bytes]u8 = undefined;
    var paths: [count][:0]const u8 = undefined;
    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        for (&paths, 0..) |*path, index| {
            var file_buffer: [32]u8 = undefined;
            path.* = try testingDbPath(&path_buffers[index], tmp.sub_path[0..], try std.fmt.bufPrint(&file_buffer, "many-{d}.zova", .{index}));
            try zova.createObjectStore(path.*);
            var name_buffer: [8]u8 = undefined;
            try db.bindNamedStore(.object, try std.fmt.bufPrint(&name_buffer, "s{d}", .{index}), path.*);
        }
    }
    // The highest epoch that a write accepts, and values around the limits.
    const values = [count][]const u8{ "9223372036854775806", "9223372036854775807", "9223372036854775808", "18446744073709551615", "18446744073709551616", "", "-1", "1.5", "x", "1 ", "0x1", "nul" };
    for (paths, values) |path, value| {
        var sql_buffer: [128]u8 = undefined;
        try changeStoreFile(main_path, path, try std.fmt.bufPrintSentinel(&sql_buffer, "update _zova_meta set value = '{s}' where key = 'object_epoch'", .{value}, 0));
    }
    // Only a deep check finds this chunk, whose hash is wrong.
    try changeStoreFile(main_path, paths[0], "insert into _zova_chunks (chunk_hash, size_bytes, data) values (zeroblob(32), 3, x'010203')");
    var deep = try runCli(&.{ "zova", "check", "--deep", main_path });
    defer deep.deinit();
    try expectCliCode(&deep, 4);
    try expectContains(deep.stderr, "issue_count: 12\n");
    try expectContains(deep.stderr, "bound_store_issues: 11\n");
    try expectContains(deep.stderr, "chunk_issues: 1\n");
    // The first issue follows its heading, whatever else the report counts.
    try expectContains(deep.stderr, "check_constraints: ");
    try expectContains(deep.stderr, "\nissues:\n  area=");
    var check = try runCli(&.{ "zova", "check", "--json", main_path });
    defer check.deinit();
    errdefer std.debug.print("{s}\n", .{check.stderr});
    try expectCliCode(&check, 4);
    var json = try parseJson(check.stderr);
    defer json.deinit();
    const root = json.value.object;
    try std.testing.expect(!(root.get("issues_truncated") orelse return error.MissingJsonField).bool);
    const issues = (root.get("issues") orelse return error.MissingJsonField).array.items;
    try std.testing.expectEqual(count - 1, issues.len);
    for (issues, 1..) |issue, index| {
        var name_buffer: [8]u8 = undefined;
        try expectJsonString(issue.object, "kind", "object_epoch_invalid");
        try expectJsonString(issue.object, "store", try std.fmt.bufPrint(&name_buffer, "s{d}", .{index}));
    }
}

test "cli doctor and check name the missing bound store" {
    const roles = [_]struct { name: []const u8, absent_one: []const u8, absent_two: []const u8 }{
        .{ .name = "object", .absent_one = "vector_store", .absent_two = "graph_store" },
        .{ .name = "vector", .absent_one = "object_store", .absent_two = "graph_store" },
        .{ .name = "graph", .absent_one = "object_store", .absent_two = "vector_store" },
    };
    inline for (roles) |role| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], role.name ++ "-missing-main.zova");
        var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], role.name ++ "-missing-store.zova");
        {
            var db = try zova.Database.create(main_path);
            defer db.deinit();
            if (std.mem.eql(u8, role.name, "object")) {
                try zova.createObjectStore(store_path);
                try db.bindObjectStore(store_path);
            } else if (std.mem.eql(u8, role.name, "vector")) {
                try zova.createVectorStore(store_path);
                try db.bindVectorStore(store_path);
            } else {
                try zova.createGraphStore(store_path);
                try db.bindGraphStore(store_path);
            }
        }
        try tmp.dir.deleteFile(std.Io.Threaded.global_single_threaded.io(), role.name ++ "-missing-store.zova");
        for ([_][]const []const u8{
            &.{ "zova", "doctor", main_path },
            &.{ "zova", "check", "--deep", main_path },
        }) |args| {
            try expectMissingStoreRefused(args, main_path, role.name ++ "_store", role.name ++ "-missing-store.zova");
            var result = try runCli(args);
            defer result.deinit();
            try std.testing.expect(std.mem.indexOf(u8, result.stderr, role.absent_one) == null);
            try std.testing.expect(std.mem.indexOf(u8, result.stderr, role.absent_two) == null);
        }
    }
}

/// `args` fail because the set's store file `store_file` is missing: exit
/// code 3, a message that names the store and the file, and `main_path`
/// unchanged.
fn expectMissingStoreRefused(args: []const []const u8, main_path: [:0]const u8, role: []const u8, store_file: []const u8) !void {
    const main_before = try fileSha256(main_path);
    var result = try runCli(args);
    defer result.deinit();
    try expectCliCode(&result, 3);
    try std.testing.expectEqualStrings("", result.stdout);
    try expectContains(result.stderr, role);
    try expectContains(result.stderr, "is not at its recorded path");
    try expectContains(result.stderr, store_file);
    try std.testing.expectEqual(main_before, try fileSha256(main_path));
}

test "cli check and doctor change nothing in a replicated database whose -repl folder is away (#777)" {
    if (!try cwalBuild()) return error.SkipZigTest;
    for ([_]bool{ false, true }) |with_store| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "away.zova");
        var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "away.objects.zova");
        {
            var db = try zova.Database.create(main_path);
            defer db.deinit();
            try db.exec("create table t(x); insert into t values (1)");
            if (with_store) {
                try zova.createObjectStore(store_path);
                try db.bindObjectStore(store_path);
            }
        }
        var enabled = try runCli(&.{ "zova", "replication", "enable", main_path });
        defer enabled.deinit();
        try expectCliCode(&enabled, 0);

        const io = std.Io.Threaded.global_single_threaded.io();
        try tmp.dir.rename("away.zova-repl", tmp.dir, "elsewhere", io);
        const before = try databaseFilesSha256(tmp.dir);
        for ([_][]const []const u8{
            &.{ "zova", "check", main_path },
            &.{ "zova", "check", "--deep", main_path },
            &.{ "zova", "check", "--deep", "--json", main_path },
            &.{ "zova", "doctor", main_path },
            &.{ "zova", "doctor", "--json", main_path },
        }) |args| {
            var result = try runCli(args);
            defer result.deinit();
            try expectCliCode(&result, 3);
            try expectContains(result.stderr, "CommitSetNeedsRepair");
            try std.testing.expectEqual(before, try databaseFilesSha256(tmp.dir));
        }

        // With the folder back, the database replicates as before.
        try tmp.dir.rename("elsewhere", tmp.dir, "away.zova-repl", io);
        {
            var db = try zova.Database.open(main_path);
            defer db.deinit();
            try std.testing.expect(db.replicationEnabled());
            try db.exec("insert into t values (2)");
            if (with_store) _ = try db.putObject("after the folder came back");
        }
        var token = try runCli(&.{ "zova", "replication", "token", main_path });
        defer token.deinit();
        try expectCliCode(&token, 0);
        var healthy = try runCli(&.{ "zova", "doctor", main_path });
        defer healthy.deinit();
        try expectCliCode(&healthy, 0);
    }
}

/// The files in `dir`, less the ones a reader writes for its locks, to put
/// back as an open database had them.
const SavedFiles = struct {
    arena: std.heap.ArenaAllocator,
    files: std.ArrayList(struct { name: []const u8, data: []const u8 }) = .empty,

    fn read(dir: std.Io.Dir) !SavedFiles {
        const io = std.Io.Threaded.global_single_threaded.io();
        var saved: SavedFiles = .{ .arena = .init(std.testing.allocator) };
        errdefer saved.arena.deinit();
        const allocator = saved.arena.allocator();
        var walker = try dir.walk(allocator);
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or std.mem.endsWith(u8, entry.path, "-shm") or std.mem.indexOf(u8, entry.path, "-cwal-") != null) continue;
            const name = try allocator.dupe(u8, entry.path);
            try saved.files.append(allocator, .{ .name = name, .data = try dir.readFileAlloc(io, name, allocator, .unlimited) });
        }
        return saved;
    }

    fn restore(saved: *const SavedFiles, dir: std.Io.Dir) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        var entries = dir.iterate();
        while (try entries.next(io)) |entry| if (entry.kind == .file) try dir.deleteFile(io, entry.name);
        for (saved.files.items) |file| try dir.writeFile(io, .{ .sub_path = file.name, .data = file.data });
    }
};

test "cli commands refuse an empty file at the path of a database or store and keep its WAL (#792)" {
    if (!try cwalBuild()) return error.SkipZigTest;
    const io = std.Io.Threaded.global_single_threaded.io();
    // Windows does not let another reader copy every file of an open
    // replicating database.
    const replicated = [_]bool{ false, true };
    for (replicated[0..if (@import("builtin").os.tag == .windows) 1 else 2]) |replicating| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var buffers: [7][std.fs.max_path_bytes]u8 = undefined;
        const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
        const objects_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "objects.zova");
        const vectors_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "vectors.zova");
        const out_path = try testingDbPath(&buffers[3], tmp.sub_path[0..], "out.zova");
        const other_path = try testingDbPath(&buffers[4], tmp.sub_path[0..], "other.zova");
        const bootstrap_path = try testingDbPath(&buffers[5], tmp.sub_path[0..], "bootstrap");
        {
            var other = try zova.Database.create(other_path);
            other.deinit();
            try zova.createObjectStore(objects_path);
            try zova.createVectorStore(vectors_path);
            var db = try zova.Database.create(main_path);
            defer db.deinit();
            try db.bindObjectStore(objects_path);
            try db.bindVectorStore(vectors_path);
            if (replicating) try db.enableReplication(.{});
        }
        var saved = saved: {
            var db = try zova.Database.open(main_path);
            defer db.deinit();
            try db.begin();
            try db.exec("create table t(x); insert into t values (1)");
            _ = try db.putObject("in the WAL");
            try db.createVectorCollection("w", .{ .dimensions = 2, .metric = .l2 });
            try db.commit();
            break :saved try SavedFiles.read(tmp.dir);
        };
        defer saved.arena.deinit();
        var relocate_buffer: [std.fs.max_path_bytes + 32]u8 = undefined;
        const relocate = try std.fmt.bufPrint(&relocate_buffer, "object-store:default={s}", .{objects_path});
        const objects_wal = try testingDbPath(&buffers[6], tmp.sub_path[0..], if (replicating) "objects.zova-zwal" else "objects.zova-wal");
        const id = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        const main_commands = [_][]const []const u8{
            &.{ "zova", "info", main_path },
            &.{ "zova", "info", "--json", main_path },
            &.{ "zova", "stats", main_path },
            &.{ "zova", "objects", main_path },
            &.{ "zova", "object", main_path, id },
            &.{ "zova", "chunks", main_path },
            &.{ "zova", "chunk", main_path, id },
            &.{ "zova", "vectors", main_path },
            &.{ "zova", "vector-collection", main_path, "w" },
            &.{ "zova", "graphs", main_path },
            &.{ "zova", "graph", main_path, "g" },
            &.{ "zova", "graph-node", main_path, "g", "n" },
            &.{ "zova", "graph-neighbors", main_path, "g", "n" },
            &.{ "zova", "graph-walk", main_path, "g", "n" },
            &.{ "zova", "tables", main_path },
            &.{ "zova", "check", main_path },
            &.{ "zova", "check", "--deep", "--json", main_path },
            &.{ "zova", "doctor", main_path },
            &.{ "zova", "doctor", "--json", main_path },
            &.{ "zova", "salvage", "--dry-run", main_path },
            &.{ "zova", "salvage", "--dry-run", "--json", main_path },
            &.{ "zova", "salvage", main_path, out_path },
            &.{ "zova", "backup", main_path, out_path },
            &.{ "zova", "backup", "--store-files", main_path, out_path },
            &.{ "zova", "compact", main_path, out_path },
            &.{ "zova", "compact", "--store-files", main_path, out_path },
            &.{ "zova", "restore", main_path, out_path },
            &.{ "zova", "restore", "--store-files", main_path, out_path },
            &.{ "zova", "reclaim", main_path },
            &.{ "zova", "replication", "enable", main_path },
            &.{ "zova", "replication", "set", "--policy", "retain", main_path },
            &.{ "zova", "replication", "disable", main_path },
            &.{ "zova", "replication", "status", main_path },
            &.{ "zova", "replication", "remint", main_path },
            &.{ "zova", "replication", "token", main_path },
            &.{ "zova", "replication", "produce", main_path },
            &.{ "zova", "replication", "export", main_path, bootstrap_path },
            &.{ "zova", "replication", "ack", main_path, "s", id[0..32], "1", "1" },
            &.{ "zova", "replication", "forget", main_path, "s" },
            &.{ "zova", "replication", "standby", "status", main_path },
            &.{ "zova", "replication", "standby", "promote", main_path },
            &.{ "zova", "tracking", "status", main_path },
            &.{ "zova", "index", "build", main_path, "create index i on t(x)" },
            &.{ "zova", "index", "resume", main_path, "i" },
            &.{ "zova", "index", "cancel", main_path, "i" },
            &.{ "zova", "index", "status", main_path },
            &.{ "zova", "split", "--graphs", main_path, out_path },
            &.{ "zova", "object-store", "bind", "--name", "more", main_path, other_path },
            &.{ "zova", "object-store", "info", main_path },
            &.{ "zova", "object-store", "unbind", main_path },
            &.{ "zova", "vector-store", "info", main_path },
            &.{ "zova", "vector-store", "unbind", main_path },
            &.{ "zova", "graph-store", "info", main_path },
            &.{ "zova", "graph-store", "unbind", main_path },
            &.{ "zova", "relocate-stores", main_path, relocate },
            &.{ "zova", "format", main_path },
            &.{ "zova", "migrate", main_path, out_path },
            &.{ "zova", "migrate", "--dry-run", main_path, out_path },
            &.{ "zova", "extension", "list", main_path },
            &.{ "zova", "extension", "info", main_path, "trgm" },
            &.{ "zova", "extension", "check", main_path },
            &.{ "zova", "extension", "drop", main_path, "trgm" },
            &.{ "zova", "extension", "install", main_path, "trgm" },
            &.{ "zova", "extension", "upgrade", main_path, "trgm" },
            &.{ "zova", "extension", "rebuild", main_path, "trgm" },
        };
        const store_commands = [_][]const []const u8{
            &.{ "zova", "info", objects_path },
            &.{ "zova", "check", objects_path },
            &.{ "zova", "doctor", objects_path },
            &.{ "zova", "salvage", objects_path, out_path },
            &.{ "zova", "backup", objects_path, out_path },
            &.{ "zova", "format", objects_path },
            &.{ "zova", "migrate", objects_path, out_path },
            &.{ "zova", "object-store", "bind", other_path, objects_path },
        };
        for ([_][]const u8{ "main.zova", "objects.zova" }) |victim| {
            const is_main = std.mem.eql(u8, victim, "main.zova");
            for ([_][]const []const []const u8{ &main_commands, if (is_main) &.{} else &store_commands }) |commands| for (commands, 0..) |args, index| {
                // The library's tests run both through every open.
                const bytes: []const u8 = if (index % 2 == 0) "" else "\x00";
                try saved.restore(tmp.dir);
                try tmp.dir.writeFile(io, .{ .sub_path = victim, .data = bytes });
                const before = try databaseFilesSha256(tmp.dir);
                const store_before = try fileSha256(objects_path);
                const wal_before = try fileSha256(objects_wal);
                var result = try runCli(args);
                defer result.deinit();
                errdefer std.debug.print("{s} has {d} bytes, replicating: {}: {s} {s}\n{s}{s}\n", .{ victim, bytes.len, replicating, args[1], args[2], result.stdout, result.stderr });
                if (std.mem.eql(u8, args[2], "bind") and std.mem.eql(u8, args[args.len - 1], objects_path)) {
                    // The healthy database was open.
                    try std.testing.expectEqual(store_before, try fileSha256(objects_path));
                    try std.testing.expectEqual(wal_before, try fileSha256(objects_wal));
                } else try std.testing.expectEqual(before, try databaseFilesSha256(tmp.dir));
                if (std.mem.eql(u8, args[1], "format")) {
                    // It reads the header without SQLite, and reports what it is.
                    try expectCliCode(&result, 0);
                    continue;
                }
                try expectCliCode(&result, 3);
                // These end before they come to the empty file.
                const elsewhere = std.mem.eql(u8, args[2], "standby") or
                    (!is_main and std.mem.eql(u8, args[1], "migrate") and commands.ptr == &main_commands) or
                    (!is_main and replicating and std.mem.eql(u8, args[1], "salvage") and commands.ptr == &main_commands);
                if (elsewhere) continue;
                const text = if (std.mem.indexOf(u8, result.stderr, "is empty, but") != null) result.stderr else result.stdout;
                try expectContains(text, victim);
                try expectContains(text, "is empty, but");
                try expectContains(text, if (replicating) "-zwal belongs to the database" else "-wal belongs to the database");
            };
        }
        try saved.restore(tmp.dir);
        var db = try zova.Database.open(main_path);
        defer db.deinit();
        var rows = try db.prepare("select x from t");
        defer rows.deinit();
        try std.testing.expectEqual(zova.sqlite.Step.row, try rows.step());
        var object = try db.getObject(std.testing.allocator, zova.objectId("in the WAL"));
        object.deinit(std.testing.allocator);
        try std.testing.expect(try db.hasVectorCollection("w"));
    }
}

/// One hash over the names and contents of the files in `dir`, less the
/// ones a reader writes for its locks.
fn databaseFilesSha256(dir: std.Io.Dir) ![32]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    var sum: [32]u8 = @splat(0);
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.endsWith(u8, entry.name, "-shm") or std.mem.indexOf(u8, entry.name, "-cwal-") != null) continue;
        const data = try dir.readFileAlloc(io, entry.name, std.testing.allocator, .unlimited);
        defer std.testing.allocator.free(data);
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(entry.name);
        hash.update(&.{0});
        hash.update(data);
        // The order of the entries does not matter.
        for (&sum, hash.finalResult()) |*byte, other| byte.* ^= other;
    }
    return sum;
}

/// Damage `path` as a page write that never reached the disk does: `sql`
/// runs, then every page but the table pages gets its state after it. The
/// tables hold their old rows, and the indexes the new ones.
fn loseTableWrite(path: [:0]const u8, sql: [:0]const u8) !void {
    const io = defaultIo();
    const allocator = std.testing.allocator;
    const old = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024));
    defer allocator.free(old);
    {
        var raw = try zova.sqlite.Database.openWithFlags(path, .read_write);
        defer raw.deinit();
        try raw.exec(sql);
    }
    const new = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024));
    defer allocator.free(new);

    const page_size = 4096;
    const table_leaf = 13;
    var lost: usize = 0;
    var offset: usize = page_size;
    while (offset + page_size <= @min(old.len, new.len)) : (offset += page_size) {
        const page = old[offset..][0..page_size];
        if (page[0] != table_leaf or std.mem.eql(u8, new[offset..][0..page_size], page)) continue;
        @memcpy(new[offset..][0..page_size], page);
        lost += 1;
    }
    try std.testing.expectEqual(1, lost);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = new });
}

test "cli check --deep finds an old row in the place of a newer one, in main and in a store of each kind (#802)" {
    const Damage = struct { place: []const u8, sql: [:0]const u8, index: []const u8 };
    const cases = [_]Damage{
        .{ .place = "the main database", .sql = "update notes set id = 'c' where id = 'b'", .index = "sqlite_autoindex_notes_1" },
        .{ .place = "the object_store \"default\"", .sql = "pragma foreign_keys = off; update _zova_chunks set chunk_hash = zeroblob(32)", .index = "sqlite_autoindex__zova_chunks_1" },
        .{ .place = "the vector_store \"default\"", .sql = "update _zova_vector_collections set name = 'other'", .index = "sqlite_autoindex__zova_vector_collections_1" },
        .{ .place = "the graph_store \"default\"", .sql = "update _zova_graph_nodes set node_id = 'b'", .index = "sqlite_autoindex__zova_graph_nodes_1" },
    };
    for (cases, 0..) |case, damaged| {
        errdefer std.debug.print("damaged: {s}\n", .{case.place});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffers: [cases.len][std.fs.max_path_bytes]u8 = undefined;
        var paths: [cases.len][:0]const u8 = undefined;
        for (&buffers, &paths, [_][]const u8{ "main.zova", "objects.zova", "vectors.zova", "graphs.zova" }) |*buffer, *path, name| {
            path.* = try testingDbPath(buffer, tmp.sub_path[0..], name);
        }
        {
            try zova.createObjectStore(paths[1]);
            try zova.createVectorStore(paths[2]);
            try zova.createGraphStore(paths[3]);
            var db = try zova.Database.create(paths[0]);
            defer db.deinit();
            try db.bindObjectStore(paths[1]);
            try db.bindVectorStore(paths[2]);
            try db.bindGraphStore(paths[3]);
            try db.exec("create table notes (id text primary key, body text)");
            try db.exec("insert into notes values ('a', 'one'), ('b', 'two')");
            _ = try db.putObject("one");
            try db.createVectorCollection("docs", .{ .dimensions = 2, .metric = .l2 });
            try db.putVector("docs", "a", .{ .f32 = &.{ 1, 2 } });
            try db.createGraph("g");
            try db.putGraphNode(.{ .graph_name = "g", .node_id = "a", .kind = "n" });
        }
        {
            var healthy = try runCli(&.{ "zova", "check", "--deep", paths[0] });
            defer healthy.deinit();
            try expectCliCode(&healthy, 0);
            try expectContains(healthy.stdout, "integrity_check: ok\n");
        }
        try loseTableWrite(paths[damaged], case.sql);
        if (damaged != 0) try changeStoreFile(paths[0], paths[damaged], "select 1");

        // Each table has as many rows as each of its indexes has entries, so
        // the quick check passes the file.
        var quick = try runCli(&.{ "zova", "check", paths[0] });
        defer quick.deinit();
        try expectCliCode(&quick, 0);

        var text = try runCli(&.{ "zova", "check", "--deep", paths[0] });
        defer text.deinit();
        try expectCliCode(&text, 4);
        try std.testing.expectEqualStrings("", text.stdout);
        var json = try runCli(&.{ "zova", "check", "--deep", "--json", paths[0] });
        defer json.deinit();
        try expectCliCode(&json, 4);
        var parsed = try parseJson(json.stderr);
        defer parsed.deinit();
        const root = parsed.value.object;
        try expectJsonString(root, "status", "error");
        try expectJsonString(root, "command", "check");
        try expectJsonString(root, "kind", "sqlite integrity_check failed");
        try expectJsonString(root, "error", "CheckFailed");
        const message = (root.get("message") orelse return error.MissingJsonField).string;
        try expectContains(text.stderr, "sqlite integrity_check failed: CheckFailed");
        for ([_][]const u8{ case.place, std.fs.path.basename(paths[damaged]), "missing from index", case.index }) |part| {
            try expectContains(message, part);
            try expectContains(text.stderr, part);
        }
    }
}

/// Give the index `name` of `path` another text, without its entries.
fn rewriteIndex(path: [:0]const u8, name: []const u8, sql: []const u8) !void {
    var raw = try zova.sqlite.Database.open(path);
    defer raw.deinit();
    const version = try countRawRows(&raw, "pragma schema_version");
    try raw.exec("pragma writable_schema = 1");
    {
        var stmt = try raw.prepare("update sqlite_schema set sql = ?1 where name = ?2");
        defer stmt.deinit();
        try stmt.bindText(1, sql);
        try stmt.bindText(2, name);
        try std.testing.expectEqual(.done, try stmt.step());
    }
    var sql_buffer: [64]u8 = undefined;
    try raw.exec(try std.fmt.bufPrintSentinel(&sql_buffer, "pragma schema_version = {d}", .{version + 1}, 0));
}

/// Change an entry of the index `i` alone, through a table that shares its
/// root page.
fn rewriteIndexEntry(raw: *zova.sqlite.Database) !void {
    try raw.exec("create table entries (body text, id text, primary key (body, id)) without rowid");
    const own = try countRawRows(raw, "select rootpage from sqlite_schema where name = 'entries'");
    const shared = try countRawRows(raw, "select rootpage from sqlite_schema where name = 'i'");
    for ([_]i64{ shared, own }) |root| {
        const version = try countRawRows(raw, "pragma schema_version");
        var buffer: [256]u8 = undefined;
        try raw.exec(try std.fmt.bufPrintSentinel(&buffer, "pragma writable_schema = 1; update sqlite_schema set rootpage = {d} where name = 'entries'; pragma schema_version = {d}; pragma writable_schema = 0", .{ root, version + 1 }, 0));
        if (root == shared) try raw.exec("update entries set body = 'Changed' where id = 'row 7'");
    }
    try raw.exec("drop table entries");
}

test "cli check --deep passes an index that uses an application's function, with a warning (#802)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "application-function.zova");
    {
        var db = try zova.Database.create(path);
        defer db.deinit();
        try db.exec("create table t (id text primary key, body text); create index by_body on t (lower(body))");
        try db.exec("insert into t values ('a', 'One'), ('b', 'Two')");
        try db.exec("create table notes (id text primary key); insert into notes values ('a'), ('b')");
    }
    try rewriteIndex(path, "by_body", "CREATE INDEX by_body on t (app_only(body))");

    const detail = "the indexes of table t were not compared with its rows: in the main database (";
    var text = try runCli(&.{ "zova", "check", "--deep", path });
    defer text.deinit();
    try expectCliCode(&text, 0);
    try expectContains(text.stdout, "warnings:\n  kind=index_not_verified severity=warning detail=" ++ detail);
    try expectContains(text.stdout, "unknown function: app_only()");
    var json = try runCli(&.{ "zova", "check", "--deep", "--json", path });
    defer json.deinit();
    try expectCliCode(&json, 0);
    var parsed = try parseJson(json.stdout);
    defer parsed.deinit();
    const warnings = (parsed.value.object.get("warnings") orelse return error.MissingJsonField).array.items;
    try std.testing.expectEqual(1, warnings.len);
    try expectJsonString(warnings[0].object, "kind", "index_not_verified");
    try std.testing.expectEqual(1, try jsonObjectInt(parsed.value.object, "severity_counts", "warning"));

    // The other tables are still compared with their indexes.
    try loseTableWrite(path, "update notes set id = 'c' where id = 'b'");
    var damaged = try runCli(&.{ "zova", "check", "--deep", path });
    defer damaged.deinit();
    try expectCliCode(&damaged, 4);
    try expectContains(damaged.stderr, "missing from index sqlite_autoindex_notes_1\n");
}

test "cli check --deep says that a replaced built-in function can explain its finding (#802)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Each index holds the entries that another function or collation gives.
    const cases = [_]struct { made: [:0]const u8, now: []const u8 }{
        .{ .made = "create index i on t (upper(body))", .now = "CREATE INDEX i on t (lower(body))" },
        .{ .made = "create index i on t (body) where upper(body) = 'one'", .now = "CREATE INDEX i on t (body) where lower(body) = 'one'" },
        .{ .made = "create index i on t (upper(body), id)", .now = "CREATE INDEX i on t (lower(body), id)" },
    };
    for (cases, 0..) |case, number| {
        errdefer std.debug.print("{s}\n", .{case.now});
        var name_buffer: [32]u8 = undefined;
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try testingDbPath(&path_buffer, tmp.sub_path[0..], try std.fmt.bufPrint(&name_buffer, "replaced-{d}.zova", .{number}));
        {
            var db = try zova.Database.create(path);
            defer db.deinit();
            try db.exec("create table t (id integer primary key, body text)");
            try db.exec(case.made);
            try db.exec("insert into t (body) values ('One'), ('Two'), ('a'), ('B')");
        }
        try rewriteIndex(path, "i", case.now);
        var check = try runCli(&.{ "zova", "check", "--deep", path });
        defer check.deinit();
        try expectCliCode(&check, 4);
        try expectContains(check.stderr, "index i; if the application replaces a function or collation");

        // A lost row leaves other column values in the index, whatever the
        // function gives. A partial index cannot be read without its clause.
        if (std.mem.indexOf(u8, case.now, "where") != null) continue;
        try loseTableWrite(path, "update t set id = 9 where id = 4");
        var damaged = try runCli(&.{ "zova", "check", "--deep", path });
        defer damaged.deinit();
        try expectCliCode(&damaged, 4);
        try expectContains(damaged.stderr, "index i\n");
    }
}

test "cli check --deep passes an index in the order of an application's NOCASE, with a warning (#802)" {
    // SQLite's NOCASE expects another order than the one the index is in,
    // which is what the application's own NOCASE leaves.
    const Case = struct {
        table: [:0]const u8 = "create table t (id text primary key, body text, n)",
        made: [:0]const u8 = "create index i on t (body)",
        now: []const u8 = "CREATE INDEX i on t (body collate nocase)",
        name: []const u8 = "i",
        lost: [:0]const u8 = "update t set body = 'Changed' where id = 'row 7'",
    };
    const cases = [_]Case{
        .{},
        .{ .made = "create unique index i on t (body, n)", .now = "CREATE UNIQUE INDEX i on t (body collate nocase, n desc)", .lost = "update t set n = '7' where id = 'row 7'" },
        // A column hides the name of the rowid.
        .{ .table = "create table t (id text primary key, body text, rowid)" },
        // The table is the index of its key, and has no rowid.
        .{ .table = "create table t (id text primary key, body text, n) without rowid" },
    };
    for (cases, 0..) |case, number| {
        errdefer std.debug.print("{s}; {s}\n", .{ case.table, case.now });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var name_buffer: [32]u8 = undefined;
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try testingDbPath(&path_buffer, tmp.sub_path[0..], try std.fmt.bufPrint(&name_buffer, "nocase-{d}.zova", .{number}));
        {
            var db = try zova.Database.create(path);
            defer db.deinit();
            try db.exec(case.table);
            try db.exec(case.made);
            // More rows than the 100 findings after which SQLite stops.
            try db.exec("with recursive n(value) as (select 1 union all select value + 1 from n where value < 300) insert into t select 'row ' || value, char(65 + value % 2 * 32 + value % 26) || value, value from n");
            try db.exec("insert into t values ('null', null, null), ('blob', x'4100', 1.5)");
            try db.exec("create table z (id text primary key); insert into z values ('a'), ('b')");
        }
        try rewriteIndex(path, "i", case.now);

        var text = try runCli(&.{ "zova", "check", "--deep", path });
        defer text.deinit();
        errdefer std.debug.print("{s}{s}\n", .{ text.stdout, text.stderr });
        try expectCliCode(&text, 0);
        try expectContains(text.stdout, "warnings:\n  kind=index_not_verified severity=warning detail=index i could not be verified without the application");
        try expectContains(text.stdout, "run REINDEX in the application");
        var json = try runCli(&.{ "zova", "check", "--deep", "--json", path });
        defer json.deinit();
        try expectCliCode(&json, 0);
        var parsed = try parseJson(json.stdout);
        defer parsed.deinit();
        const warnings = (parsed.value.object.get("warnings") orelse return error.MissingJsonField).array.items;
        try std.testing.expectEqual(1, warnings.len);
        try expectJsonString(warnings[0].object, "kind", "index_not_verified");

        // Damage in a table that SQLite checks after the 100 findings.
        const healthy = try std.Io.Dir.cwd().readFileAlloc(defaultIo(), path, std.testing.allocator, .limited(64 * 1024 * 1024));
        defer std.testing.allocator.free(healthy);
        try loseTableWrite(path, "update z set id = 'c' where id = 'b'");
        var later = try runCli(&.{ "zova", "check", "--deep", path });
        defer later.deinit();
        try expectCliCode(&later, 4);
        try expectContains(later.stderr, "missing from index sqlite_autoindex_z_1\n");

        // An old row in the table itself: the index has another value.
        try std.Io.Dir.cwd().writeFile(defaultIo(), .{ .sub_path = path, .data = healthy });
        if (std.mem.indexOf(u8, case.table, "without rowid") == null) {
            // SQLite writes only to an index in the order that it expects.
            try rewriteIndex(path, "i", case.made);
            try loseTableWrite(path, case.lost);
            try rewriteIndex(path, "i", case.now);
        } else {
            var raw = try zova.sqlite.Database.open(path);
            defer raw.deinit();
            try rewriteIndexEntry(&raw);
        }
        var damaged = try runCli(&.{ "zova", "check", "--deep", path });
        defer damaged.deinit();
        try expectCliCode(&damaged, 4);
        try expectContains(damaged.stderr, "index i\n");
    }
}

test "cli check --deep keeps the doubt about a WITHOUT ROWID key in another order (#802)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "key.zova");
    {
        var db = try zova.Database.create(path);
        defer db.deinit();
        try db.exec("create table t (body text primary key) without rowid; insert into t values ('One'), ('Two'), ('a'), ('B')");
    }
    try rewriteIndex(path, "t", "CREATE TABLE t (body text collate nocase primary key) without rowid");
    var check = try runCli(&.{ "zova", "check", "--deep", path });
    defer check.deinit();
    try expectCliCode(&check, 4);
    try expectContains(check.stderr, "row not in PRIMARY KEY order for t; if the application replaces a function or collation");
}

test "cli check and doctor pass a WITHOUT ROWID key in the order of an application's NOCASE, and no other damage (#924)" {
    const Case = struct { now: [:0]const u8, damaged: ?[:0]const u8 = null, refused: bool = false, code: u8 };
    for ([_]Case{
        .{ .now = "CREATE TABLE t (body text collate nocase primary key) without rowid", .code = 0 },
        // SQLite checks some of these before `t` and the others after it.
        .{ .now = "CREATE TABLE t (body text collate nocase primary key) without rowid", .damaged = "a", .code = 4 },
        .{ .now = "CREATE TABLE t (body text collate nocase primary key) without rowid", .damaged = "c", .code = 4 },
        .{ .now = "CREATE TABLE t (body text collate nocase primary key) without rowid", .damaged = "e", .code = 4 },
        .{ .now = "CREATE TABLE t (body text collate nocase primary key) without rowid", .damaged = "other", .code = 4 },
        // `check --deep` is then refused, and checks one table after another.
        .{ .now = "CREATE TABLE t (body text collate nocase primary key) without rowid", .refused = true, .code = 0 },
        .{ .now = "CREATE TABLE t (body text collate binary primary key) without rowid", .code = 4 },
    }, 0..) |case, number| {
        errdefer std.debug.print("case {d}\n", .{number});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "order.zova");
        {
            var db = try zova.Database.create(path);
            defer db.deinit();
            try db.exec("create table t (body text collate nocase primary key) without rowid");
            if (case.code == 0 or case.damaged != null) {
                try db.exec("drop table t; create table t (body text primary key) without rowid");
            }
            // 200 findings, one for each pair; by default, SQLite stops at 100.
            try db.exec("with recursive n(i) as (select 1 union all select i + 1 from n where i < 200) insert into t select format('%03d', i) || c from n, (select 'a' as c union all select 'B')");
            if (case.refused) try db.exec("create index i on t (lower(body))");
            var sql_buffer: [64]u8 = undefined;
            if (case.damaged) |name| try db.exec(try std.fmt.bufPrintSentinel(&sql_buffer, "create table {s} (v); insert into {s} values (null)", .{ name, name }, 0));
        }
        try rewriteIndex(path, "t", case.now);
        if (case.refused) try rewriteIndex(path, "i", "CREATE INDEX i on t (app_lower(body))");
        if (case.damaged) |name| {
            var sql_buffer: [64]u8 = undefined;
            try rewriteIndex(path, name, try std.fmt.bufPrint(&sql_buffer, "CREATE TABLE {s} (v not null)", .{name}));
        }
        const commands = [_][]const []const u8{
            &.{ "zova", "check", path },
            &.{ "zova", "doctor", path },
            &.{ "zova", "check", "--deep", path },
        };
        for (commands, 0..) |command, index| {
            // The order alone keeps `check --deep` in doubt.
            const code = if (index == 2 and !case.refused) 4 else case.code;
            var result = try runCli(command);
            defer result.deinit();
            errdefer std.debug.print("{s} {s}: {s}{s}\n", .{ command[1], command[2], result.stdout, result.stderr });
            try expectCliCode(&result, code);
        }
    }
}

/// Runs once in the middle of a check.
const DuringCheck = struct {
    path: [:0]const u8 = "",
    stop: bool = false,
    calls: usize = 0,
    failed: ?anyerror = null,

    fn run(context: ?*anyopaque) callconv(.c) c_int {
        const self: *DuringCheck = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        if (self.stop) return 1;
        if (self.calls == 1) self.write() catch |err| {
            self.failed = err;
        };
        return 0;
    }

    fn write(self: *DuringCheck) !void {
        var db = try zova.Database.open(self.path);
        defer db.deinit();
        try db.begin();
        try db.exec("update t set id = id || '-new'");
        _ = try db.putObject("another object");
        try db.commit();
    }
};

test "cli check --deep reads one state while another connection commits (#802)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "beside-main.zova");
    const store_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "beside-objects.zova");
    {
        try zova.createObjectStore(store_path);
        var db = try zova.Database.create(path);
        defer db.deinit();
        try db.bindObjectStore(store_path);
        _ = try db.putObject("one");
        try db.exec("create table t (id text primary key)");
        try db.exec("with recursive n(value) as (select 1 union all select value + 1 from n where value < 2000) insert into t select 'row ' || value from n");
    }
    var db = try zova.Database.openWithOptions(path, .{ .read_only = true });
    defer db.deinit();
    try db.begin();
    defer db.rollback() catch {};
    var during: DuringCheck = .{ .path = path };
    const c = zova.sqlite.c;
    c.sqlite3_progress_handler(db.sqlite_db.handle, 1000, DuringCheck.run, &during);
    defer c.sqlite3_progress_handler(db.sqlite_db.handle, 0, null, null);
    var checker: cli.integrity.Checker = .{ .allocator = std.testing.allocator, .db = &db.sqlite_db };
    defer checker.deinit();
    try std.testing.expectEqual(null, try checker.checkSet(&db, path));
    try std.testing.expect(during.calls > 1);
    if (during.failed) |err| return err;
    try std.testing.expectEqual(0, try countRawRows(&db.sqlite_db, "select count(*) from t where id like '%-new'"));
    try std.testing.expectEqual(1, try countRawRows(&db.sqlite_db, "select count(*) from object_store._zova_objects"));

    // One that is stopped says nothing about the file.
    during.stop = true;
    const failure = (try checker.checkSet(&db, path)) orelse return error.NotStopped;
    defer std.testing.allocator.free(failure.message);
    try std.testing.expect(!failure.damage);
}

/// Makes the reads of one open SQLite file fail.
const FailingReads = struct {
    var methods: zova.sqlite.c.sqlite3_io_methods = undefined;
    var file: *zova.sqlite.c.sqlite3_file = undefined;
    var original: [*c]const zova.sqlite.c.sqlite3_io_methods = undefined;
    var left: usize = 0;

    fn read(target: [*c]zova.sqlite.c.sqlite3_file, buffer: ?*anyopaque, amount: c_int, offset: zova.sqlite.c.sqlite3_int64) callconv(.c) c_int {
        if (left == 0) return zova.sqlite.c.SQLITE_IOERR_READ;
        left -= 1;
        return original.*.xRead.?(target, buffer, amount, offset);
    }

    fn install(db: *zova.sqlite.Database, allowed: usize) !void {
        const c = zova.sqlite.c;
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_file_control(db.handle, "main", c.SQLITE_FCNTL_FILE_POINTER, @ptrCast(&file)));
        original = file.pMethods;
        methods = original.*;
        methods.xRead = read;
        file.pMethods = &methods;
        left = allowed;
    }

    fn remove() void {
        file.pMethods = original;
    }
};

test "cli check --deep does not call Busy, memory or an I/O error damage (#802)" {
    const allocator = std.testing.allocator;
    const c = zova.sqlite.c;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "plain.sqlite");
    var writer = try zova.sqlite.Database.open(path);
    defer writer.deinit();
    try writer.exec("create table t (id text primary key, body blob); with recursive n(value) as (select 1 union all select value + 1 from n where value < 400) insert into t select value, randomblob(900) from n");
    const place: cli.integrity.Place = .{ .schema = "main", .label = "the main database", .path = path };

    {
        var db = try zova.sqlite.Database.openWithFlags(path, .read_only);
        defer db.deinit();
        var checker: cli.integrity.Checker = .{ .allocator = allocator, .db = &db };
        defer checker.deinit();
        try std.testing.expectEqual(null, try checker.checkFile(place));
        try writer.exec("begin exclusive");
        defer writer.exec("rollback") catch {};
        const busy = (try checker.checkFile(place)) orelse return error.NotBusy;
        defer allocator.free(busy.message);
        try std.testing.expectEqual(error.Busy, busy.err);
        try std.testing.expect(!busy.damage);
    }
    {
        var db = try zova.sqlite.Database.openWithFlags(path, .read_only);
        defer db.deinit();
        var checker: cli.integrity.Checker = .{ .allocator = allocator, .db = &db };
        defer checker.deinit();
        const before = c.sqlite3_hard_heap_limit64(c.sqlite3_memory_used() + 60_000);
        defer _ = c.sqlite3_hard_heap_limit64(before);
        const memory = (try checker.checkFile(place)) orelse return error.EnoughMemory;
        defer allocator.free(memory.message);
        try std.testing.expect(!memory.damage);
    }
    // An error at every read of the check, which SQLite reports as an error
    // or as a finding.
    var allowed: usize = 0;
    var as_finding = false;
    while (allowed < 500) : (allowed += 7) {
        errdefer std.debug.print("reads before the error: {d}\n", .{allowed});
        var db = try zova.sqlite.Database.openWithFlags(path, .read_only);
        defer db.deinit();
        try db.exec("pragma cache_size = 1; pragma mmap_size = 0; select count(*) from sqlite_schema");
        try FailingReads.install(&db, allowed);
        defer FailingReads.remove();
        var checker: cli.integrity.Checker = .{ .allocator = allocator, .db = &db };
        defer checker.deinit();
        const failure = (try checker.checkFile(place)) orelse break;
        defer allocator.free(failure.message);
        errdefer std.debug.print("{s}\n", .{failure.message});
        try std.testing.expect(!failure.damage);
        if (std.mem.indexOf(u8, failure.message, "unable to get the page") != null) as_finding = true;
    } else return error.NeverPassed;
    try std.testing.expect(allowed > 0 and as_finding);
}

test "cli deep check includes bound graph store integrity check" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "graph-quick-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "graph-quick-store.zova");

    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try zova.createGraphStore(store_path);
        try db.bindGraphStore(store_path);
    }
    try changeStoreFile(main_path, store_path, "pragma ignore_check_constraints = on; insert into _zova_graphs (name, created_order) values ('', 1)");
    const main_before = try fileSha256(main_path);
    const store_before = try fileSha256(store_path);

    var check = try runCli(&.{ "zova", "check", "--deep", "--json", main_path });
    defer check.deinit();
    try std.testing.expectEqual(@as(u8, 4), check.code);
    // The store's own integrity_check evaluates the CHECK constraint.
    var check_json = try parseJson(check.stderr);
    defer check_json.deinit();
    try expectJsonString(check_json.value.object, "kind", "sqlite integrity_check failed");
    try expectJsonString(check_json.value.object, "error", "CheckFailed");
    try std.testing.expectEqual(main_before, try fileSha256(main_path));
    try std.testing.expectEqual(store_before, try fileSha256(store_path));
}

test "cli graph inspection reads the active bound graph store" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "graph-inspect-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "graph-inspect-store.zova");
    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try zova.createGraphStore(store_path);
        try db.bindGraphStore(store_path);
        try db.createGraph("bound");
        try db.putGraphNode(.{ .graph_name = "bound", .node_id = "node", .kind = "item" });
        try db.putGraphNode(.{ .graph_name = "bound", .node_id = "other", .kind = "item" });
        try db.putGraphEdge(.{ .graph_name = "bound", .from_node_id = "node", .edge_type = "next", .to_node_id = "other" });
        try std.testing.expectEqual(@as(i64, 0), try countRawRows(&db.sqlite_db, "select count(*) from main._zova_graphs"));
    }

    var graphs = try runCli(&.{ "zova", "graphs", "--json", main_path });
    defer graphs.deinit();
    try std.testing.expectEqual(@as(u8, 0), graphs.code);
    try expectContains(graphs.stdout, "bound");
    var graph = try runCli(&.{ "zova", "graph", "--json", main_path, "bound" });
    defer graph.deinit();
    try std.testing.expectEqual(@as(u8, 0), graph.code);
    try expectContains(graph.stdout, "\"node_count\": 2");
    var node = try runCli(&.{ "zova", "graph-node", "--json", main_path, "bound", "node" });
    defer node.deinit();
    try std.testing.expectEqual(@as(u8, 0), node.code);
    try expectContains(node.stdout, "\"node_id\": \"node\"");
    var neighbors = try runCli(&.{ "zova", "graph-neighbors", "--json", main_path, "bound", "node" });
    defer neighbors.deinit();
    try std.testing.expectEqual(@as(u8, 0), neighbors.code);
    try expectContains(neighbors.stdout, "\"node_id\": \"other\"");
    var walk = try runCli(&.{ "zova", "graph-walk", "--json", main_path, "bound", "node" });
    defer walk.deinit();
    try std.testing.expectEqual(@as(u8, 0), walk.code);
    try expectContains(walk.stdout, "\"node_id\": \"other\"");
}

test "cli doctor reports existing bound store with unreadable metadata" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "bound-unreadable-main.zova");

    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "bound-unreadable-objects.zova");

    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try zova.createObjectStore(store_path);
        try db.bindObjectStore(store_path);
    }

    const io = std.Io.Threaded.global_single_threaded.io();
    try tmp.dir.deleteFile(io, "bound-unreadable-objects.zova");
    {
        var plain = try zova.sqlite.Database.open(store_path);
        defer plain.deinit();
        try plain.exec("create table plain (id integer primary key)");
    }
    const main_before = try fileSha256(main_path);
    const store_before = try fileSha256(store_path);

    var doctor = try runCli(&.{ "zova", "doctor", "--json", main_path });
    defer doctor.deinit();
    try expectCliCode(&doctor, 3);
    var parsed = try parseJson(doctor.stderr);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonString(root, "command", "doctor");
    try expectJsonString(root, "error", "BoundStoreInvalid");
    try expectContains(root.get("message").?.string, "bound-unreadable-objects.zova uses the rollback journal mode, not WAL");
    try std.testing.expectEqual(main_before, try fileSha256(main_path));
    try std.testing.expectEqual(store_before, try fileSha256(store_path));
}

test "cli salvage, check and doctor name a damaged store and its damage" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const Kind = enum { cut, zeroed, directory, wal };
    for (std.enums.values(Kind)) |kind| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "damaged-main.zova");
        var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "damaged-objects.zova");
        var copy_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const copy_path = try testingDbPath(&copy_buffer, tmp.sub_path[0..], "damaged-copy.zova");
        {
            var db = try zova.Database.create(main_path);
            defer db.deinit();
            try db.exec("create table kept(x); insert into kept values (7)");
            try zova.createObjectStore(store_path);
            try db.bindObjectStore(store_path);
        }
        const io = std.testing.io;
        // A new main file with a later time than the close recorded: the next
        // open reads the store as after a crash.
        try std.Io.sleep(io, .fromMilliseconds(20), .awake);
        try tmp.dir.copyFile("damaged-main.zova", tmp.dir, "copy", io, .{});
        try tmp.dir.rename("copy", tmp.dir, "damaged-main.zova", io);
        const bytes = try tmp.dir.readFileAlloc(io, "damaged-objects.zova", std.testing.allocator, .limited(1 << 24));
        defer std.testing.allocator.free(bytes);
        const reason = switch (kind) {
            .cut => cut: {
                try tmp.dir.writeFile(io, .{ .sub_path = "damaged-objects.zova", .data = bytes[0..5000] });
                break :cut "is cut off: it has 5000 of ";
            },
            .zeroed => zeroed: {
                @memset(bytes[0..4096], 0);
                try tmp.dir.writeFile(io, .{ .sub_path = "damaged-objects.zova", .data = bytes });
                break :zeroed "does not begin as a database file";
            },
            .directory => directory: {
                try tmp.dir.deleteFile(io, "damaged-objects.zova");
                try tmp.dir.createDir(io, "damaged-objects.zova", .default_dir);
                break :directory "is a directory";
            },
            .wal => wal: {
                if (std.c.geteuid() == 0) continue;
                try tmp.dir.writeFile(io, .{ .sub_path = "damaged-objects.zova-wal", .data = "" });
                try tmp.dir.setFilePermissions(io, "damaged-objects.zova-wal", @fromBackingInt(@intCast(0)), .{});
                break :wal "-wal beside it cannot be read";
            },
        };
        for ([_][]const []const u8{
            &.{ "zova", "check", main_path },
            &.{ "zova", "check", "--json", main_path },
            &.{ "zova", "doctor", main_path },
            &.{ "zova", "salvage", main_path, copy_path },
            &.{ "zova", "salvage", "--json", main_path, copy_path },
        }) |args| {
            var result = try runCli(args);
            defer result.deinit();
            try expectCliCode(&result, 3);
            var parsed: ?std.json.Parsed(std.json.Value) = if (std.mem.eql(u8, args[2], "--json")) try parseJson(result.stderr) else null;
            defer if (parsed) |*json| json.deinit();
            const text = if (parsed) |json| json.value.object.get("message").?.string else result.stderr;
            for ([_][]const u8{ "the object_store \"default\" cannot be used: ", store_path, reason, "move this file away", "`zova salvage`" }) |part| try expectContains(text, part);
        }
        // As the message says.
        for ([_][2][]const u8{ .{ "damaged-objects.zova", "away" }, .{ "damaged-objects.zova-wal", "away-wal" }, .{ "damaged-objects.zova-cwal-own", "away-own" } }) |names|
            tmp.dir.rename(names[0], tmp.dir, names[1], io) catch |err| if (err != error.FileNotFound) return err;
        var salvage = try runCli(&.{ "zova", "salvage", main_path, copy_path });
        defer salvage.deinit();
        var copy = try zova.Database.open(copy_path);
        defer copy.deinit();
        try std.testing.expectEqual(@as(i64, 7), try countRawRows(&copy.sqlite_db, "select x from kept"));
    }
}

test "cli info reports bounded database summary" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "info.zova");
    try createHealthyDatabase(db_path);

    var result = try runCli(&.{ "zova", "info", db_path });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.code);
    try expectContains(result.stdout, "Zova database");
    try expectContains(result.stdout, "format_version: 16");
    try expectContains(result.stdout, "objects:");
    try expectContains(result.stdout, "chunks:");
    try expectContains(result.stdout, "loose_chunks:");
    try expectContains(result.stdout, "vector_collections:");
    try expectContains(result.stdout, "user_tables:");
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "hello object") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "7.25") == null);
}

test "cli info reports kv storage diagnostics" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "kv-info.zova");

    var db = try zova.Database.create(db_path);
    defer db.deinit();
    try db.kvPut("settings", "theme", "dark");
    try db.kvPut("settings", "retries", "\x00\x01\x02");
    try db.kvPut("cache", "k1", "v1");
    try db.kvPut("cache", "k2", "v2");
    try db.kvPut("cache", "k3", "v3");

    var result = try runCli(&.{ "zova", "info", db_path });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.code);
    try expectContains(result.stdout, "kv_entries: 5");
    try expectContains(result.stdout, "kv_logical_bytes:");
    try expectContains(result.stdout, "kv_allocated_bytes:");

    var json = try runCli(&.{ "zova", "info", "--json", db_path });
    defer json.deinit();
    try std.testing.expectEqual(@as(u8, 0), json.code);
    var parsed = try parseJson(json.stdout);
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 5), try jsonObjectInt(root, "kv", "entries"));
    _ = try jsonObjectInt(root, "kv", "logical_bytes");
    _ = try jsonObjectInt(root, "kv", "allocated_bytes");
}

test "cli backup compact and restore create usable copies" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "ops-source.zova");

    var backup_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const backup_path = try testingDbPath(&backup_buffer, tmp.sub_path[0..], "ops-backup.zova");

    var compact_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const compact_path = try testingDbPath(&compact_buffer, tmp.sub_path[0..], "ops-compact.zova");

    var restored_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const restored_path = try testingDbPath(&restored_buffer, tmp.sub_path[0..], "ops-restored.zova");

    try createHealthyDatabase(source_path);

    var backup = try runCli(&.{ "zova", "backup", source_path, backup_path });
    defer backup.deinit();
    try std.testing.expectEqual(@as(u8, 0), backup.code);
    try expectContains(backup.stdout, "backup: ok");
    try expectContains(backup.stdout, "verified: true");

    var compact = try runCli(&.{ "zova", "compact", "--json", "--no-verify", source_path, compact_path });
    defer compact.deinit();
    try std.testing.expectEqual(@as(u8, 0), compact.code);
    var compact_json = try parseJson(compact.stdout);
    defer compact_json.deinit();
    try expectJsonString(compact_json.value.object, "command", "compact");
    try expectJsonBool(compact_json.value.object, "verified", false);

    var restore = try runCli(&.{ "zova", "restore", "--json", backup_path, restored_path });
    defer restore.deinit();
    try std.testing.expectEqual(@as(u8, 0), restore.code);
    var restore_json = try parseJson(restore.stdout);
    defer restore_json.deinit();
    try expectJsonString(restore_json.value.object, "command", "restore");
    try expectJsonBool(restore_json.value.object, "verified", true);

    try expectHealthyCopy(backup_path);
    try expectHealthyCopy(compact_path);
    try expectHealthyCopy(restored_path);

    var backup_check = try runCli(&.{ "zova", "check", backup_path });
    defer backup_check.deinit();
    try std.testing.expectEqual(@as(u8, 0), backup_check.code);

    var backup_deep = try runCli(&.{ "zova", "check", "--deep", backup_path });
    defer backup_deep.deinit();
    try std.testing.expectEqual(@as(u8, 0), backup_deep.code);

    var compact_deep = try runCli(&.{ "zova", "check", "--deep", compact_path });
    defer compact_deep.deinit();
    try std.testing.expectEqual(@as(u8, 0), compact_deep.code);

    var restored_deep = try runCli(&.{ "zova", "check", "--deep", restored_path });
    defer restored_deep.deinit();
    try std.testing.expectEqual(@as(u8, 0), restored_deep.code);
}

test "cli backup compact and restore copy named stores into their own files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buffers: [6][std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "named-ops-source.zova");
    const images_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "named-ops-images.zova");
    const text_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "named-ops-text.zova");
    const backup_path = try testingDbPath(&buffers[3], tmp.sub_path[0..], "named-ops-backup.zova");
    const compact_path = try testingDbPath(&buffers[4], tmp.sub_path[0..], "named-ops-compact.zova");
    const restored_path = try testingDbPath(&buffers[5], tmp.sub_path[0..], "named-ops-restored.zova");
    try zova.createVectorStore(images_path);
    try zova.createVectorStore(text_path);
    {
        var db = try zova.Database.create(source_path);
        defer db.deinit();
        try db.bindNamedStore(.vector, "images", images_path);
        try db.bindNamedStore(.vector, "text", text_path);
        try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("i", .{ .dimensions = 2, .metric = .l2 });
        try (try (try db.storeView(.vector, "text")).vectors()).createVectorCollection("t", .{ .dimensions = 2, .metric = .l2 });
    }

    var backup = try runCli(&.{ "zova", "backup", source_path, backup_path });
    defer backup.deinit();
    try std.testing.expectEqual(@as(u8, 0), backup.code);
    var compact = try runCli(&.{ "zova", "compact", source_path, compact_path });
    defer compact.deinit();
    try std.testing.expectEqual(@as(u8, 0), compact.code);
    var restore = try runCli(&.{ "zova", "restore", backup_path, restored_path });
    defer restore.deinit();
    try std.testing.expectEqual(@as(u8, 0), restore.code);

    for ([_][:0]const u8{ backup_path, compact_path, restored_path }) |copy_path| {
        const stem = copy_path[0 .. copy_path.len - ".zova".len];
        for ([_][]const u8{ "images", "text" }) |name| {
            var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const store_path = try std.fmt.bufPrintSentinel(&store_buffer, "{s}.vectors.{s}.zova", .{ stem, name }, 0);
            try std.testing.expect(std.c.access(store_path.ptr, 0) == 0);
        }
        var deep = try runCli(&.{ "zova", "check", "--deep", copy_path });
        defer deep.deinit();
        try std.testing.expectEqual(@as(u8, 0), deep.code);

        var copy = try zova.Database.open(copy_path);
        defer copy.deinit();
        try std.testing.expect(try (try (try copy.storeView(.vector, "images")).vectors()).hasVectorCollection("i"));
        try std.testing.expect(try (try (try copy.storeView(.vector, "text")).vectors()).hasVectorCollection("t"));
    }
}

/// A stderr that runs another handle's commit once the command reports that
/// it copied main, before it copies the stores.
const CommittingStderr = struct {
    writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },
    other: *zova.Database,
    text: [4096]u8 = undefined,
    len: usize = 0,
    committed: bool = false,

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *CommittingStderr = @fieldParentPtr("writer", w);
        var written: usize = 0;
        for (data, 1..) |bytes, i| for (0..if (i == data.len) splat else 1) |_| {
            if (self.len + bytes.len > self.text.len) return error.WriteFailed;
            @memcpy(self.text[self.len..][0..bytes.len], bytes);
            self.len += bytes.len;
            written += bytes.len;
        };
        if (!self.committed and std.mem.indexOf(u8, self.text[0..self.len], "copy main 100%") != null) {
            self.committed = true;
            commit(self.other) catch return error.WriteFailed;
        }
        return written;
    }

    fn commit(db: *zova.Database) !void {
        try db.begin();
        errdefer db.rollback() catch {};
        try db.exec("insert into t values (2)");
        try db.putVector("docs", "b", .{ .f32 = &.{ 3, 4 } });
        try db.commit();
    }
};

test "cli compact beside another handle's commit copies one state of a CWAL set (#655)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "one-state.zova");
    const store_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "one-state-vectors.zova");
    const compact_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "one-state-compact.zova");
    try createBesideWriterFixture(main_path, store_path, false);

    var other = try zova.Database.open(main_path);
    defer other.deinit();
    var stderr: CommittingStderr = .{ .other = &other };
    var stdout: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer stdout.deinit();
    const code = try cli.run(std.testing.allocator, &.{ "zova", "compact", "--progress", main_path, compact_path }, &stdout.writer, &stderr.writer);
    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expect(stderr.committed);

    for ([_][:0]const u8{ main_path, compact_path }, [_]bool{ true, false }) |path, has_commit| {
        var db = try zova.Database.open(path);
        defer db.deinit();
        var stmt = try db.prepare("select count(*) from t");
        defer stmt.deinit();
        try std.testing.expectEqual(.row, try stmt.step());
        try std.testing.expectEqual(@as(i64, if (has_commit) 2 else 1), stmt.columnInt64(0));
        try std.testing.expectEqual(has_commit, try db.hasVector("docs", "b"));
        try std.testing.expect(try db.hasVector("docs", "a"));
    }
}

test "cli backup compact and restore refuse an all-default set with an application table in a store file without --store-files (#574)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buffers: [6][std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "ledger-ops-source.zova");
    const store_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "ledger-ops-graphs.zova");
    const inline_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "ledger-ops-inline.zova");
    const backup_path = try testingDbPath(&buffers[3], tmp.sub_path[0..], "ledger-ops-backup.zova");
    const compact_path = try testingDbPath(&buffers[4], tmp.sub_path[0..], "ledger-ops-compact.zova");
    const restored_path = try testingDbPath(&buffers[5], tmp.sub_path[0..], "ledger-ops-restored.zova");
    try zova.createGraphStore(store_path);
    {
        var db = try zova.Database.create(source_path);
        defer db.deinit();
        try db.bindGraphStore(store_path);
        try db.createGraph("g");
        try db.exec("create table graph_store.ledger (request integer primary key); insert into graph_store.ledger values (11)");
    }

    for ([_][]const u8{ "backup", "compact" }) |command| {
        var refused = try runCli(&.{ "zova", command, source_path, inline_path });
        defer refused.deinit();
        try std.testing.expect(refused.code != 0);
        try expectContains(refused.stderr, "Misuse");
        try expectContains(refused.stderr, "--store-files");
        try std.testing.expect(std.c.access(inline_path.ptr, 0) != 0);
    }

    var backup = try runCli(&.{ "zova", "backup", "--store-files", source_path, backup_path });
    defer backup.deinit();
    try std.testing.expectEqual(@as(u8, 0), backup.code);
    var compact = try runCli(&.{ "zova", "compact", "--json", "--store-files", source_path, compact_path });
    defer compact.deinit();
    try std.testing.expectEqual(@as(u8, 0), compact.code);
    var refused_restore = try runCli(&.{ "zova", "restore", backup_path, inline_path });
    defer refused_restore.deinit();
    try std.testing.expect(refused_restore.code != 0);
    try expectContains(refused_restore.stderr, "--store-files");
    try std.testing.expect(std.c.access(inline_path.ptr, 0) != 0);
    var restore = try runCli(&.{ "zova", "restore", "--store-files", backup_path, restored_path });
    defer restore.deinit();
    try std.testing.expectEqual(@as(u8, 0), restore.code);

    var duplicate = try runCli(&.{ "zova", "backup", "--store-files", "--store-files", source_path, inline_path });
    defer duplicate.deinit();
    try std.testing.expectEqual(@as(u8, 2), duplicate.code);
    try expectContains(duplicate.stderr, "duplicate --store-files");

    for ([_][:0]const u8{ backup_path, compact_path, restored_path }) |copy_path| {
        const stem = copy_path[0 .. copy_path.len - ".zova".len];
        var copy_store_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const copy_store_path = try std.fmt.bufPrintSentinel(&copy_store_buffer, "{s}.graphs.default.zova", .{stem}, 0);
        try std.testing.expect(std.c.access(copy_store_path.ptr, 0) == 0);
        var deep = try runCli(&.{ "zova", "check", "--deep", copy_path });
        defer deep.deinit();
        try std.testing.expectEqual(@as(u8, 0), deep.code);

        var copy = try zova.Database.open(copy_path);
        defer copy.deinit();
        try std.testing.expect(try copy.hasGraph("g"));
        var stmt = try copy.prepare("select request from graph_store.ledger");
        defer stmt.deinit();
        try std.testing.expectEqual(.row, try stmt.step());
        try std.testing.expectEqual(@as(i64, 11), stmt.columnInt64(0));
    }
}

test "cli check, backup and salvage take a store with a large table that a save left unfinished (#961)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [4][std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "shop.zova");
    const store_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "catalog.zova");
    try zova.createObjectStore(store_path);
    {
        var db = try zova.Database.create(source_path);
        defer db.deinit();
        try db.bindNamedStore(.object, "catalog", store_path);
        // products_2 has a part of its rows and one of its two indexes.
        try db.exec("create table current_tables(kind text primary key, table_name text not null);" ++
            "insert into current_tables values ('products', 'products_1');" ++
            "create table object_store_catalog.products_1(category text, name text, price int);" ++
            "create table object_store_catalog.products_2(category text, name text, price int);" ++
            "insert into object_store_catalog.products_1 values ('toys', 'kite', 5), ('books', 'atlas', 30);" ++
            "insert into object_store_catalog.products_2 values ('toys', 'kite', 6);" ++
            "create index object_store_catalog.products_1_category on products_1(category);" ++
            "create index object_store_catalog.products_1_price on products_1(price);" ++
            "create index object_store_catalog.products_2_category on products_2(category);");
    }
    const copies = [_][:0]const u8{
        try testingDbPath(&buffers[2], tmp.sub_path[0..], "backup.zova"),
        try testingDbPath(&buffers[3], tmp.sub_path[0..], "salvaged.zova"),
    };
    for (copies, [_][]const u8{ "backup", "salvage" }) |copy_path, command| {
        errdefer std.debug.print("^ {s}\n", .{command});
        var copied = try runCli(&.{ "zova", command, source_path, copy_path });
        defer copied.deinit();
        try expectCliCode(&copied, 0);
    }
    for ([_][:0]const u8{ source_path, copies[0], copies[1] }) |path| {
        errdefer std.debug.print("^ {s}\n", .{path});
        var deep = try runCli(&.{ "zova", "check", "--deep", path });
        defer deep.deinit();
        try expectCliCode(&deep, 0);
        var db = try zova.Database.open(path);
        defer db.deinit();
        var stmt = try db.prepare("select (select table_name from current_tables) = 'products_1'" ++
            " and (select count(*) from object_store_catalog.products_1) = 2" ++
            " and (select count(*) from object_store_catalog.products_2) = 1" ++
            " and (select count(*) from object_store_catalog.sqlite_schema where type = 'index' and tbl_name glob 'products_*') = 3");
        defer stmt.deinit();
        try std.testing.expectEqual(.row, try stmt.step());
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(0));
    }
}

test "cli salvage keeps and reports application tables in a store file, for an all-default and a named set (#574)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    inline for (.{ .{ "default", "vector_store" }, .{ "books", "vector_store_books" } }) |case| {
        const name = case[0];
        const schema = case[1];
        var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
        const source_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "salvage-ledger-" ++ name ++ ".zova");
        const store_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "salvage-ledger-" ++ name ++ "-vectors.zova");
        const destination_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "salvage-ledger-" ++ name ++ "-salvaged.zova");
        try zova.createVectorStore(store_path);
        {
            var db = try zova.Database.create(source_path);
            defer db.deinit();
            try db.bindNamedStore(.vector, name, store_path);
            try db.exec(
                "create table " ++ schema ++ ".ledger (id integer primary key, amount integer not null);" ++
                    "create index " ++ schema ++ ".ledger_amount on ledger (amount);" ++
                    "create view " ++ schema ++ ".ledger_total as select sum(amount) as total from ledger;" ++
                    "create trigger " ++ schema ++ ".ledger_guard before delete on ledger begin select raise(abort, 'kept'); end;" ++
                    "insert into " ++ schema ++ ".ledger (amount) values (4), (5);" ++
                    "create table " ++ schema ++ ".derived (id integer primary key, value text not null, value_len integer generated always as (length(value)) stored);" ++
                    "insert into " ++ schema ++ ".derived (value) values ('store-secret-row-value');" ++
                    // A row that refers to no row stays, and is reported.
                    "pragma foreign_keys = off;" ++
                    "create table " ++ schema ++ ".entries (ledger references ledger (id)); insert into " ++ schema ++ ".entries values (1), (99);",
            );
        }

        var dry_run = try runCli(&.{ "zova", "salvage", "--dry-run", "--json", source_path });
        defer dry_run.deinit();
        try expectCliCode(&dry_run, 0);
        var dry_json = try parseJson(dry_run.stdout);
        defer dry_json.deinit();
        const planned = dry_json.value.object.get("store_user_sql").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), planned.len);
        try expectJsonString(planned[0].object, "kind", "vector");
        try expectJsonString(planned[0].object, "name", name);
        try std.testing.expectEqual(@as(i64, 3), try jsonObjectInt(planned[0].object, "recoverable", "user_tables"));
        try std.testing.expectEqual(@as(i64, 3), try jsonObjectInt(planned[0].object, "recoverable", "user_schema_objects"));
        try std.testing.expectEqual(@as(i64, 5), try jsonObjectInt(planned[0].object, "recoverable", "user_rows"));

        var dry_text = try runCli(&.{ "zova", "salvage", "--dry-run", source_path });
        defer dry_text.deinit();
        try expectCliCode(&dry_text, 0);
        try expectContains(dry_text.stdout, "store=vector:" ++ name ++ " recoverable_user_tables=3 recoverable_user_schema_objects=3 recoverable_user_rows=5");

        var salvage = try runCli(&.{ "zova", "salvage", "--json", source_path, destination_path });
        defer salvage.deinit();
        try expectCliCode(&salvage, 0);
        try std.testing.expect(std.mem.indexOf(u8, salvage.stdout, "store-secret-row-value") == null);
        var json = try parseJson(salvage.stdout);
        defer json.deinit();
        const root = json.value.object;
        try expectJsonString(root, "status", "ok");
        try expectJsonBool(root, "destination_verified", true);
        try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(root, "copied", "user_tables"));
        const stores = root.get("store_user_sql").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), stores.len);
        try expectJsonString(stores[0].object, "name", name);
        try std.testing.expectEqual(@as(i64, 3), try jsonObjectInt(stores[0].object, "copied", "user_tables"));
        try std.testing.expectEqual(@as(i64, 3), try jsonObjectInt(stores[0].object, "copied", "user_schema_objects"));
        try std.testing.expectEqual(@as(i64, 5), try jsonObjectInt(stores[0].object, "copied", "user_rows"));
        try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(stores[0].object, "skipped", "user_tables"));
        try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(stores[0].object, "skipped", "user_schema_objects"));
        try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(stores[0].object, "skipped", "user_rows"));
        errdefer std.debug.print("{s}\n", .{salvage.stdout});
        try expectContains(salvage.stdout, "\"lost_user_sql\": [],\n  \"foreign_key_violations\": [\n    { \"type\": \"table\", \"name\": \"entries\", \"store\": \"vector:" ++ name ++ "\", \"violations\": 1 }\n  ]");

        const stem = destination_path[0 .. destination_path.len - ".zova".len];
        var copy_store_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const copy_store_path = try std.fmt.bufPrintSentinel(&copy_store_buffer, "{s}.vectors." ++ name ++ ".zova", .{stem}, 0);
        try std.testing.expect(std.c.access(copy_store_path.ptr, 0) == 0);
        var deep = try runCli(&.{ "zova", "check", "--deep", destination_path });
        defer deep.deinit();
        try std.testing.expectEqual(@as(u8, 0), deep.code);

        var copy = try zova.Database.open(destination_path);
        defer copy.deinit();
        inline for (.{
            .{ "select total from " ++ schema ++ ".ledger_total", 9 },
            .{ "select count(*) from " ++ schema ++ ".sqlite_schema where type in ('index', 'trigger') and name like 'ledger\\_%' escape '\\'", 2 },
            .{ "select count(*) from " ++ schema ++ ".derived where value_len = 22", 1 },
        }) |query| {
            var stmt = try copy.prepare(query[0]);
            defer stmt.deinit();
            try std.testing.expectEqual(.row, try stmt.step());
            try std.testing.expectEqual(@as(i64, query[1]), stmt.columnInt64(0));
        }
        try std.testing.expectError(error.Constraint, copy.exec("delete from " ++ schema ++ ".ledger"));
    }
}

test "cli --name binds, splits, lists and unbinds named stores, and --store reads each (#299)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [7][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "named-main.zova");
    const default_path = try testingDbPath(&buffers[6], tmp.sub_path[0..], "named-default.zova");
    const images_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "named-images.zova");
    const text_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "named-text.zova");
    const graphs_path = try testingDbPath(&buffers[3], tmp.sub_path[0..], "named-graphs.zova");
    const objects_path = try testingDbPath(&buffers[4], tmp.sub_path[0..], "named-objects.zova");
    const salvaged_path = try testingDbPath(&buffers[5], tmp.sub_path[0..], "named-salvaged.zova");
    var object_id: zova.ObjectId = undefined;
    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try db.createGraph("g");
        try db.putGraphNodes(&.{
            .{ .graph_name = "g", .node_id = "a", .kind = "item", .target_type = .external, .target_ref = "a" },
            .{ .graph_name = "g", .node_id = "b", .kind = "item", .target_type = .external, .target_ref = "b" },
        });
        try db.putGraphEdge(.{ .graph_name = "g", .from_node_id = "a", .edge_type = "next", .to_node_id = "b" });
        object_id = try db.putObject("named store object");
    }
    const object_hex = try lowerHexAlloc(&object_id);
    defer std.testing.allocator.free(object_hex);

    // With no store bound, `stores` is an empty list.
    var empty_info = try runCli(&.{ "zova", "vector-store", "info", "--json", main_path });
    defer empty_info.deinit();
    try expectCliCode(&empty_info, 0);
    var empty_json = try parseJson(empty_info.stdout);
    defer empty_json.deinit();
    try std.testing.expect(!empty_json.value.object.get("bound").?.bool);
    try std.testing.expectEqual(@as(usize, 0), empty_json.value.object.get("stores").?.array.items.len);

    // Two vector stores, bound by name.
    for ([_][:0]const u8{ images_path, text_path }, [_][]const u8{ "images", "text" }) |store_path, name| {
        var create = try runCli(&.{ "zova", "vector-store", "create", store_path });
        defer create.deinit();
        try expectCliCode(&create, 0);
        var bind = try runCli(&.{ "zova", "vector-store", "bind", "--json", "--name", name, main_path, store_path });
        defer bind.deinit();
        try expectCliCode(&bind, 0);
        var bind_json = try parseJson(bind.stdout);
        defer bind_json.deinit();
        try expectJsonString(bind_json.value.object, "path", store_path);
    }
    {
        var db = try zova.Database.open(main_path);
        defer db.deinit();
        try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("i", .{ .dimensions = 2, .metric = .l2 });
        try (try (try db.storeView(.vector, "text")).vectors()).createVectorCollection("t", .{ .dimensions = 2, .metric = .l2 });
    }

    // split moves main's graphs and objects into stores it names.
    var split_graphs = try runCli(&.{ "zova", "split", "--graphs", "--json", "--name", "social", main_path, graphs_path });
    defer split_graphs.deinit();
    try expectCliCode(&split_graphs, 0);
    var split_json = try parseJson(split_graphs.stdout);
    defer split_json.deinit();
    try expectJsonString(split_json.value.object, "name", "social");
    var split_objects = try runCli(&.{ "zova", "split", "--objects", "--name", "blobs", main_path, objects_path });
    defer split_objects.deinit();
    try expectCliCode(&split_objects, 0);
    try expectContains(split_objects.stdout, "role: objects\nname: blobs\n");

    // --store reads the store it names, and only that store.
    var images = try runCli(&.{ "zova", "vectors", "--json", "--store", "images", main_path });
    defer images.deinit();
    try expectCliCode(&images, 0);
    try expectContains(images.stdout, "\"i\"");
    try std.testing.expect(std.mem.indexOf(u8, images.stdout, "\"t\"") == null);
    var text_collection = try runCli(&.{ "zova", "vector-collection", "--store", "text", main_path, "t" });
    defer text_collection.deinit();
    try expectCliCode(&text_collection, 0);
    var wrong_store = try runCli(&.{ "zova", "vector-collection", "--store", "images", main_path, "t" });
    defer wrong_store.deinit();
    try expectCliCode(&wrong_store, 4);
    // Without --store a read command reads `default`, which this set lacks.
    var no_default = try runCli(&.{ "zova", "vectors", main_path });
    defer no_default.deinit();
    try expectCliCode(&no_default, 4);
    try expectContains(no_default.stderr, "vectors: not found: no vector store named default is bound\n");
    var no_default_json = try runCli(&.{ "zova", "vectors", "--json", "--store", "missing", main_path });
    defer no_default_json.deinit();
    try expectCliCode(&no_default_json, 4);
    var missing_json = try parseJson(no_default_json.stderr);
    defer missing_json.deinit();
    try expectJsonString(missing_json.value.object, "error", "BoundStoreNotFound");

    var graphs = try runCli(&.{ "zova", "graphs", "--store", "social", main_path });
    defer graphs.deinit();
    try expectCliCode(&graphs, 0);
    try expectContains(graphs.stdout, "g");
    var graph = try runCli(&.{ "zova", "graph", "--store", "social", main_path, "g" });
    defer graph.deinit();
    try expectCliCode(&graph, 0);
    var node = try runCli(&.{ "zova", "graph-node", "--store", "social", main_path, "g", "a" });
    defer node.deinit();
    try expectCliCode(&node, 0);
    var neighbors = try runCli(&.{ "zova", "graph-neighbors", "--json", "--store", "social", main_path, "g", "a" });
    defer neighbors.deinit();
    try expectCliCode(&neighbors, 0);
    try expectContains(neighbors.stdout, "\"b\"");
    var walk = try runCli(&.{ "zova", "graph-walk", "--json", "--store", "social", main_path, "g", "a" });
    defer walk.deinit();
    try expectCliCode(&walk, 0);
    try expectContains(walk.stdout, "\"b\"");
    var objects = try runCli(&.{ "zova", "objects", "--json", "--store", "blobs", main_path });
    defer objects.deinit();
    try expectCliCode(&objects, 0);
    try expectContains(objects.stdout, object_hex);
    var object = try runCli(&.{ "zova", "object", "--store", "blobs", main_path, object_hex });
    defer object.deinit();
    try expectCliCode(&object, 0);
    var chunks = try runCli(&.{ "zova", "chunks", "--store", "blobs", main_path });
    defer chunks.deinit();
    try expectCliCode(&chunks, 0);

    // info lists every bound store; <kind>-store info lists those of its kind.
    var info = try runCli(&.{ "zova", "info", "--json", main_path });
    defer info.deinit();
    try expectCliCode(&info, 0);
    var info_json = try parseJson(info.stdout);
    defer info_json.deinit();
    const bound_stores = info_json.value.object.get("bound_stores") orelse return error.MissingJsonField;
    try std.testing.expectEqual(@as(usize, 4), bound_stores.array.items.len);
    var info_text = try runCli(&.{ "zova", "info", main_path });
    defer info_text.deinit();
    try expectCliCode(&info_text, 0);
    try expectContains(info_text.stdout, "bound_store: kind=vector name=images slot=");
    try expectContains(info_text.stdout, "bound_store: kind=graph name=social slot=");
    try expectContains(info_text.stdout, "bound_store: kind=object name=blobs slot=");

    var vector_info = try runCli(&.{ "zova", "vector-store", "info", "--json", main_path });
    defer vector_info.deinit();
    try expectCliCode(&vector_info, 0);
    var vector_info_json = try parseJson(vector_info.stdout);
    defer vector_info_json.deinit();
    const vector_root = vector_info_json.value.object;
    // The top-level fields describe the `default` store, which is not bound.
    try std.testing.expect(vector_root.get("path") == null);
    try std.testing.expect(!vector_root.get("bound").?.bool);
    const vector_stores = vector_root.get("stores").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), vector_stores.len);
    try expectJsonString(vector_stores[0].object, "name", "images");
    try expectJsonString(vector_stores[1].object, "name", "text");
    try expectJsonString(vector_stores[1].object, "path", text_path);
    var named_info = try runCli(&.{ "zova", "vector-store", "info", "--json", "--name", "text", main_path });
    defer named_info.deinit();
    try expectCliCode(&named_info, 0);
    var named_info_json = try parseJson(named_info.stdout);
    defer named_info_json.deinit();
    try expectJsonString(named_info_json.value.object, "name", "text");
    try expectJsonString(named_info_json.value.object, "path", text_path);
    try std.testing.expect(named_info_json.value.object.get("bound").?.bool);
    var named_text = try runCli(&.{ "zova", "vector-store", "info", "--name", "text", main_path });
    defer named_text.deinit();
    try expectCliCode(&named_text, 0);
    try expectContains(named_text.stdout, "name: text\n");

    // A store bound without --name is `default`: the top-level fields
    // describe it, and `stores` lists it with the others.
    var create_default = try runCli(&.{ "zova", "vector-store", "create", default_path });
    defer create_default.deinit();
    try expectCliCode(&create_default, 0);
    var bind_default = try runCli(&.{ "zova", "vector-store", "bind", main_path, default_path });
    defer bind_default.deinit();
    try expectCliCode(&bind_default, 0);
    var with_default = try runCli(&.{ "zova", "vector-store", "info", "--json", main_path });
    defer with_default.deinit();
    try expectCliCode(&with_default, 0);
    var with_default_json = try parseJson(with_default.stdout);
    defer with_default_json.deinit();
    try expectJsonString(with_default_json.value.object, "path", default_path);
    try std.testing.expect(with_default_json.value.object.get("bound").?.bool);
    const all_vector_stores = with_default_json.value.object.get("stores").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), all_vector_stores.len);
    try expectJsonString(all_vector_stores[2].object, "name", "default");

    // check, doctor and salvage cover every store.
    var check = try runCli(&.{ "zova", "check", "--deep", "--json", main_path });
    defer check.deinit();
    try expectCliCode(&check, 0);
    var check_json = try parseJson(check.stdout);
    defer check_json.deinit();
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(check_json.value.object, "checked", "objects"));
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(check_json.value.object, "checked", "graphs"));
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(check_json.value.object, "checked", "graph_nodes"));
    var doctor = try runCli(&.{ "zova", "doctor", "--json", main_path });
    defer doctor.deinit();
    try expectCliCode(&doctor, 0);
    var salvage = try runCli(&.{ "zova", "salvage", "--json", main_path, salvaged_path });
    defer salvage.deinit();
    try expectCliCode(&salvage, 0);
    var salvage_json = try parseJson(salvage.stdout);
    defer salvage_json.deinit();
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(salvage_json.value.object, "copied", "vector_collections"));
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(salvage_json.value.object, "copied", "objects"));
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(salvage_json.value.object, "copied", "graphs"));

    // unbind --name drops one store and keeps the others.
    var unbind = try runCli(&.{ "zova", "vector-store", "unbind", "--name", "images", main_path });
    defer unbind.deinit();
    try expectCliCode(&unbind, 0);
    var after = try runCli(&.{ "zova", "vector-store", "info", "--json", main_path });
    defer after.deinit();
    try expectCliCode(&after, 0);
    var after_json = try parseJson(after.stdout);
    defer after_json.deinit();
    try std.testing.expectEqual(@as(usize, 2), after_json.value.object.get("stores").?.array.items.len);
}

test "cli rejects invalid, duplicate and missing store names with a usage error (#299)" {
    const Case = struct { args: []const []const u8, message: []const u8 };
    const invalid = "invalid store name: a store name is 1 to 32 characters of a-z, 0-9 and _, starting with a letter";
    const cases = [_]Case{
        .{ .args = &.{ "zova", "vectors", "--store", "Images", "main.zova" }, .message = invalid },
        .{ .args = &.{ "zova", "graph-walk", "--store", "9g", "main.zova", "g", "a" }, .message = invalid },
        .{ .args = &.{ "zova", "split", "--graphs", "--name", "a-b", "main.zova", "store.zova" }, .message = invalid },
        .{ .args = &.{ "zova", "vector-store", "bind", "--name", "abcdefghijklmnopqrstuvwxyzabcdefg", "main.zova", "store.zova" }, .message = invalid },
        .{ .args = &.{ "zova", "objects", "--store", "a", "--store", "b", "main.zova" }, .message = "duplicate --store" },
        .{ .args = &.{ "zova", "graph-store", "unbind", "--name", "a", "--name", "b", "main.zova" }, .message = "duplicate --name" },
        .{ .args = &.{ "zova", "graphs", "main.zova", "--store" }, .message = "--store requires a store name" },
        .{ .args = &.{ "zova", "object-store", "create", "--name", "a", "store.zova" }, .message = "object-store create takes no --name: bind names the store" },
        .{ .args = &.{ "zova", "tables", "--store", "a", "main.zova" }, .message = "tables takes no --store: SQL tables live in main" },
        .{ .args = &.{ "zova", "doctor", "--store", "a", "main.zova" }, .message = "doctor takes no --store: it covers every store" },
    };
    for (cases) |case| {
        var result = try runCli(case.args);
        defer result.deinit();
        try expectCliCode(&result, 2);
        try expectContains(result.stderr, case.message);
    }

    var json = try runCli(&.{ "zova", "vectors", "--json", "--store", "Images", "main.zova" });
    defer json.deinit();
    try expectCliCode(&json, 2);
    var parsed = try parseJson(json.stderr);
    defer parsed.deinit();
    try expectJsonString(parsed.value.object, "error", invalid);
}

test "cli bind past the 30 bound stores says to unbind one (#299)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "limit-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        for (1..31) |index| {
            var name_buffer: [16]u8 = undefined;
            const name = try std.fmt.bufPrint(&name_buffer, "s{d}", .{index});
            var file_buffer: [32]u8 = undefined;
            const file = try std.fmt.bufPrint(&file_buffer, "limit-{d}.zova", .{index});
            const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], file);
            try zova.createGraphStore(store_path);
            try db.bindNamedStore(.graph, name, store_path);
        }
    }
    const extra_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "limit-31.zova");
    try zova.createGraphStore(extra_path);
    const message = "every bound-store slot is taken: a database binds at most 30 stores; unbind a store first, retrying the same bind does not help";

    var text = try runCli(&.{ "zova", "graph-store", "bind", "--name", "s31", main_path, extra_path });
    defer text.deinit();
    try expectCliCode(&text, 3);
    try expectContains(text.stderr, "graph-store-bind: failed: BoundStoreLimit\n");
    try expectContains(text.stderr, message);

    var json = try runCli(&.{ "zova", "vector-store", "bind", "--json", "--name", "v", main_path, extra_path });
    defer json.deinit();
    try expectCliCode(&json, 3);
    var parsed = try parseJson(json.stderr);
    defer parsed.deinit();
    try expectJsonString(parsed.value.object, "error", "BoundStoreLimit");
    try expectJsonString(parsed.value.object, "message", message);
}

fn createDatabaseWithFreedPages(path: [:0]const u8, mib: usize) !void {
    var db = try zova.Database.create(path);
    defer db.deinit();
    var writer = try db.objectWriterWithOptions(std.testing.allocator, .{ .profile = .streaming });
    defer writer.deinit();
    var block: [64 * 1024]u8 = undefined;
    var state: u64 = 0x5a6f7661;
    for (0..mib * 16) |_| {
        for (&block) |*byte| {
            state = state *% 6364136223846793005 +% 1442695040888963407;
            byte.* = @truncate(state >> 32);
        }
        try writer.write(&block);
    }
    const id = try writer.finish();
    try db.deleteObject(id);
}

test "cli replication enables and disables replication on a CWAL set" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "replication.zova");
    {
        var db = try zova.Database.create(db_path);
        defer db.deinit();
        try db.exec("create table t(x); insert into t values (1)");
    }

    if (!try cwalBuild()) return error.SkipZigTest;

    var enabled = try runCli(&.{ "zova", "replication", "enable", "--json", "--policy", "retain", "--copy-lag-limit", "1048576", db_path });
    defer enabled.deinit();
    try std.testing.expectEqual(@as(u8, 0), enabled.code);
    var enabled_json = try parseJson(enabled.stdout);
    defer enabled_json.deinit();
    const root = enabled_json.value.object;
    try expectJsonString(root, "status", "ok");
    try expectJsonString(root, "command", "replication enable");
    try expectJsonString(root, "path", db_path);
    try std.testing.expect(root.get("replication_enabled").?.bool);

    // The set stays writable while it replicates.
    {
        var db = try zova.Database.open(db_path);
        defer db.deinit();
        try std.testing.expect(db.replicationEnabled());
        try db.exec("insert into t values (2)");
    }

    var disabled = try runCli(&.{ "zova", "replication", "disable", db_path });
    defer disabled.deinit();
    try std.testing.expectEqual(@as(u8, 0), disabled.code);
    try expectContains(disabled.stdout, "replication disable: ok");
    try expectContains(disabled.stdout, "replication: disabled");

    var check = try runCli(&.{ "zova", "check", db_path });
    defer check.deinit();
    try std.testing.expectEqual(@as(u8, 0), check.code);
}

/// A database for the #299 tests: a table, a graph, a vector and, with
/// `object`, an object in main. The vectors are in a bound store when
/// `store_path` is set.
fn createBesideWriterFixture(main_path: [:0]const u8, store_path: ?[:0]const u8, object: bool) !void {
    if (store_path) |path| try zova.createVectorStore(path);
    var db = try zova.Database.create(main_path);
    defer db.deinit();
    if (store_path) |path| try db.bindVectorStore(path);
    try db.exec("create table t(x); insert into t values (1)");
    try db.createVectorCollection("docs", .{ .dimensions = 2, .metric = .l2 });
    try db.putVector("docs", "a", .{ .f32 = &.{ 1, 2 } });
    try db.createGraph("g");
    try db.putGraphNode(.{ .graph_name = "g", .node_id = "n1", .kind = "k" });
    if (object) _ = try db.putObject("beside a writer");
}

/// An application handle with a write transaction in progress on `path`:
/// a row of `t` and a vector, neither committed.
fn beginBlockingWrite(path: [:0]const u8) !zova.Database {
    var writer = try zova.Database.open(path);
    errdefer writer.deinit();
    try writer.begin();
    try writer.exec("insert into t values (2)");
    try writer.putVector("docs", "b", .{ .f32 = &.{ 3, 4 } });
    return writer;
}

/// `text` and `json` (the same command with `--json`) both report the busy
/// message for `path` (#299).
fn expectWriterBusy(text: []const []const u8, json: []const []const u8, path: []const u8) !void {
    return expectBusyFor(text, json, path, "another handle is writing to it or holds every writer slot; retry, close it, or use a read-only command");
}

fn expectBusyFor(text: []const []const u8, json: []const []const u8, path: []const u8, reason: []const u8) !void {
    var expected_buffer: [std.fs.max_path_bytes + 160]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_buffer, "zova: {s} is busy: {s}", .{ path, reason });
    var text_result = try runCli(text);
    defer text_result.deinit();
    try expectCliCode(&text_result, 3);
    try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, text_result.stderr, "\n"));
    var json_result = try runCli(json);
    defer json_result.deinit();
    try expectCliCode(&json_result, 3);
    var parsed = try parseJson(json_result.stderr);
    defer parsed.deinit();
    try expectJsonString(parsed.value.object, "status", "error");
    try expectJsonString(parsed.value.object, "error", "busy");
    try expectJsonString(parsed.value.object, "message", expected);
}

test "cli read-only commands run beside a write transaction and show the last commit (#299)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const Case = struct { name: []const u8, store: bool };
    for ([_]Case{
        .{ .name = "set", .store = true },
        .{ .name = "one", .store = false },
    }) |case| {
        var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
        var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
        var backup_buffer: [std.fs.max_path_bytes]u8 = undefined;
        var name_buffer: [64]u8 = undefined;
        const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], try std.fmt.bufPrint(&name_buffer, "{s}-main.zova", .{case.name}));
        const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], try std.fmt.bufPrint(&name_buffer, "{s}-vectors.zova", .{case.name}));
        const backup_path = try testingDbPath(&backup_buffer, tmp.sub_path[0..], try std.fmt.bufPrint(&name_buffer, "{s}-backup.zova", .{case.name}));
        try createBesideWriterFixture(main_path, if (case.store) store_path else null, true);

        var chunks = try runCli(&.{ "zova", "chunks", "--json", main_path });
        defer chunks.deinit();
        try expectCliCode(&chunks, 0);
        var chunks_json = try parseJson(chunks.stdout);
        defer chunks_json.deinit();
        const chunk_hash = chunks_json.value.object.get("chunks").?.array.items[0].object.get("chunk_hash").?.string;
        var objects = try runCli(&.{ "zova", "objects", "--json", main_path });
        defer objects.deinit();
        var objects_json = try parseJson(objects.stdout);
        defer objects_json.deinit();
        const object_id = objects_json.value.object.get("objects").?.array.items[0].object.get("object_id").?.string;

        var writer = try beginBlockingWrite(main_path);
        defer writer.deinit();
        // A reader beside it, as an application would keep one.
        var reader = try zova.Database.openWithOptions(main_path, .{ .read_only = true });
        defer reader.deinit();

        for ([_][]const []const u8{
            &.{ "zova", "info", main_path },
            &.{ "zova", "objects", main_path },
            &.{ "zova", "object", main_path, object_id },
            &.{ "zova", "chunks", main_path },
            &.{ "zova", "chunk", main_path, chunk_hash },
            &.{ "zova", "vectors", main_path },
            &.{ "zova", "vector-collection", main_path, "docs" },
            &.{ "zova", "graphs", main_path },
            &.{ "zova", "graph", main_path, "g" },
            &.{ "zova", "graph-node", main_path, "g", "n1" },
            &.{ "zova", "graph-neighbors", main_path, "g", "n1" },
            &.{ "zova", "graph-walk", main_path, "g", "n1" },
            &.{ "zova", "tables", main_path },
            &.{ "zova", "check", main_path },
            &.{ "zova", "check", "--deep", main_path },
            &.{ "zova", "doctor", main_path },
            &.{ "zova", "format", main_path },
            &.{ "zova", "salvage", "--dry-run", main_path },
            &.{ "zova", "extension", "list", main_path },
            &.{ "zova", "extension", "check", main_path },
            &.{ "zova", "object-store", "info", main_path },
            &.{ "zova", "vector-store", "info", main_path },
            &.{ "zova", "graph-store", "info", main_path },
            &.{ "zova", "tracking", "status", main_path },
            &.{ "zova", "index", "status", main_path },
            &.{ "zova", "replication", "status", main_path },
            &.{ "zova", "backup", main_path, backup_path },
        }) |args| {
            var result = try runCli(args);
            defer result.deinit();
            expectCliCode(&result, 0) catch |err| {
                std.debug.print("{s} {s}: {s}\n", .{ case.name, args[1], result.stderr });
                return err;
            };
        }

        // The last commit, without the transaction in progress.
        var stats = try runCli(&.{ "zova", "stats", "--json", main_path });
        defer stats.deinit();
        try expectCliCode(&stats, 0);
        var stats_json = try parseJson(stats.stdout);
        defer stats_json.deinit();
        try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(stats_json.value.object, "vectors", "rows"));
        {
            var copy = try zova.Database.open(backup_path);
            defer copy.deinit();
            var count = try copy.prepare("select count(*) from t");
            defer count.deinit();
            try std.testing.expect(try count.step() == .row);
            try std.testing.expectEqual(@as(i64, 1), count.columnInt64(0));
        }

        // None of them took a lock from the application.
        try writer.commit();
    }
}

test "cli read-write commands run beside an idle writer and report Busy only when blocked (#299)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var objects_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var graphs_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var compact_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var busy_text_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var busy_json_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "main.zova");
    // A CWAL split refused once its pending key may be durable keeps its
    // new file (the engine's bind undo), so each refused split gets its own.
    const busy_text_path = try testingDbPath(&busy_text_buffer, tmp.sub_path[0..], "busy-text.zova");
    const busy_json_path = try testingDbPath(&busy_json_buffer, tmp.sub_path[0..], "busy-json.zova");
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "vectors.zova");
    const objects_path = try testingDbPath(&objects_buffer, tmp.sub_path[0..], "objects.zova");
    const graphs_path = try testingDbPath(&graphs_buffer, tmp.sub_path[0..], "graphs.zova");
    const compact_path = try testingDbPath(&compact_buffer, tmp.sub_path[0..], "compact.zova");
    try createBesideWriterFixture(main_path, store_path, false);
    try zova.createObjectStore(objects_path);

    // Blocked: a write transaction holds what each command writes.
    {
        var writer = try beginBlockingWrite(main_path);
        defer writer.deinit();
        var reader = try zova.Database.openWithOptions(main_path, .{ .read_only = true });
        defer reader.deinit();
        // `compact` writes nothing to its source, so it is not blocked (#876).
        // The copy has the last commit, without what the writer has not saved.
        for ([_][]const u8{ "--no-verify", "--json" }, [_][]const u8{ "beside-text.zova", "beside-json.zova" }) |flag, name| {
            var copy_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const copy_path = try testingDbPath(&copy_buffer, tmp.sub_path[0..], name);
            var result = try runCli(&.{ "zova", "compact", flag, main_path, copy_path });
            defer result.deinit();
            errdefer std.debug.print("compact {s}: {s}\n", .{ flag, result.stderr });
            try expectCliCode(&result, 0);
            var copy = try zova.Database.open(copy_path);
            defer copy.deinit();
            var rows = try copy.prepare("select count(*), sum(x) from t");
            defer rows.deinit();
            try std.testing.expect(try rows.step() == .row);
            try std.testing.expectEqual(@as(i64, 1), rows.columnInt64(0));
            try std.testing.expectEqual(@as(i64, 1), rows.columnInt64(1));
            try std.testing.expect(try copy.hasVector("docs", "a"));
            try std.testing.expect(!try copy.hasVector("docs", "b"));
            try std.testing.expect(try copy.hasGraphNode("g", "n1"));
        }
        try expectWriterBusy(
            &.{ "zova", "object-store", "bind", main_path, objects_path },
            &.{ "zova", "object-store", "bind", "--json", main_path, objects_path },
            main_path,
        );
        try expectWriterBusy(
            &.{ "zova", "split", "--graphs", main_path, busy_text_path },
            &.{ "zova", "split", "--graphs", "--json", main_path, busy_json_path },
            main_path,
        );
        try expectWriterBusy(
            &.{ "zova", "index", "build", main_path, "create index t_x on t(x)" },
            &.{ "zova", "index", "build", "--json", main_path, "create index t_x on t(x)" },
            main_path,
        );
        try writer.rollback();
    }

    // Released: the same commands work beside an idle writer and a reader.
    var writer = try zova.Database.open(main_path);
    defer writer.deinit();
    var reader = try zova.Database.openWithOptions(main_path, .{ .read_only = true });
    defer reader.deinit();
    for ([_][]const []const u8{
        &.{ "zova", "compact", main_path, compact_path },
        &.{ "zova", "reclaim", main_path },
        &.{ "zova", "object-store", "bind", main_path, objects_path },
        &.{ "zova", "object-store", "unbind", main_path },
        &.{ "zova", "split", "--graphs", main_path, graphs_path },
        &.{ "zova", "index", "build", main_path, "create index t_x on t(x)" },
        &.{ "zova", "extension", "install", main_path, "trgm" },
        &.{ "zova", "extension", "drop", main_path, "trgm" },
    }) |args| {
        var result = try runCli(args);
        defer result.deinit();
        expectCliCode(&result, 0) catch |err| {
            std.debug.print("{s} {s}: {s}\n", .{ args[1], args[2], result.stderr });
            return err;
        };
    }
    // The application's handle still writes, to the split's new store at
    // once (#295).
    try writer.exec("insert into t values (3)");
    try writer.putGraphNode(.{ .graph_name = "g", .node_id = "n2", .kind = "k" });
}

test "cli read-write command reports Busy when every writer slot of a CWAL set is taken (#299)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "slots.zova");
    try createBesideWriterFixture(db_path, null, false);

    var writers: [64]zova.Database = undefined;
    var open: usize = 0;
    defer for (writers[0..open]) |*writer| writer.deinit();
    while (open < writers.len) : (open += 1) writers[open] = try zova.Database.open(db_path);
    try std.testing.expectError(error.Busy, zova.Database.open(db_path));

    const reason = "every CWAL writer slot is taken: a set admits at most 64 read-write handles at once; close one, or open read-only";
    try expectBusyFor(
        &.{ "zova", "reclaim", db_path },
        &.{ "zova", "reclaim", "--json", db_path },
        db_path,
        reason,
    );
    try expectBusyFor(
        &.{ "zova", "extension", "install", db_path, "trgm" },
        &.{ "zova", "extension", "install", "--json", db_path, "trgm" },
        db_path,
        reason,
    );
    try expectBusyFor(
        &.{ "zova", "vector-store", "unbind", db_path },
        &.{ "zova", "vector-store", "unbind", "--json", db_path },
        db_path,
        reason,
    );
    // Read-only commands need no slot.
    var info = try runCli(&.{ "zova", "info", db_path });
    defer info.deinit();
    try expectCliCode(&info, 0);

    writers[open - 1].deinit();
    open -= 1;
    var reclaim = try runCli(&.{ "zova", "reclaim", db_path });
    defer reclaim.deinit();
    try expectCliCode(&reclaim, 0);
}

const CliProduceRun = struct {
    path: []const u8,
    result: ?CliResult = null,
    err: ?anyerror = null,

    fn run(self: *CliProduceRun) void {
        self.result = runCli(&.{ "zova", "replication", "produce", "--json", "--min-cut-interval", "5", self.path }) catch |err| blk: {
            self.err = err;
            break :blk null;
        };
    }
};

fn prepareInsert(db: *zova.Database, xid: zova.PreparedXid) !void {
    // The running producer may hold a lock for a moment.
    try db.setBusyTimeout(5000);
    try db.beginPreparable(.{ .writes = &.{.main} });
    try db.exec("insert into t values (3)");
    _ = try db.prepareTransaction(xid);
}

test "cli replication set, status, produce and remint (#366)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "produce.zova");
    {
        var db = try zova.Database.create(db_path);
        defer db.deinit();
        try db.exec("create table t(x); insert into t values (1)");
    }

    // A set without replication reports it and refuses the rest.
    var plain = try runCli(&.{ "zova", "replication", "status", db_path });
    defer plain.deinit();
    try std.testing.expectEqual(@as(u8, 0), plain.code);
    try expectContains(plain.stdout, "replication: disabled");
    var refused = try runCli(&.{ "zova", "replication", "set", "--policy", "retain", db_path });
    defer refused.deinit();
    try std.testing.expect(refused.code != 0);
    try expectContains(refused.stderr, "Misuse");

    var enabled = try runCli(&.{ "zova", "replication", "enable", "--min-cut-interval", "5", db_path });
    defer enabled.deinit();
    try std.testing.expectEqual(@as(u8, 0), enabled.code);
    var set = try runCli(&.{ "zova", "replication", "set", "--json", "--policy", "retain", "--min-cut-interval", "5", db_path });
    defer set.deinit();
    try std.testing.expectEqual(@as(u8, 0), set.code);
    var set_json = try parseJson(set.stdout);
    defer set_json.deinit();
    try expectJsonString(set_json.value.object, "command", "replication set");
    const start = set_json.value.object.get("history").?.object;
    const start_id = start.get("history_id").?.string;
    try std.testing.expectEqual(@as(usize, 32), start_id.len);
    try std.testing.expectEqual(@as(i64, 0), start.get("k").?.integer);

    {
        // `produce` runs until SIGINT; its handler stops the producer.
        var db = try zova.Database.open(db_path);
        defer db.deinit();
        var produce: CliProduceRun = .{ .path = db_path };
        const thread = try std.Thread.spawn(.{}, CliProduceRun.run, .{&produce});
        var cut = false;
        var attempt: usize = 0;
        while (attempt < 500 and !cut) : (attempt += 1) {
            if ((try db.replicationStatus(std.testing.allocator)).producer_running) {
                try db.exec("insert into t values (2)");
                cut = (try db.historyPosition()).k > 0;
            }
            if (!cut) try std.Io.sleep(defaultIo(), .fromMilliseconds(10), .awake);
        }
        // A prepared transaction is open in the history from its cut on.
        const xid: zova.PreparedXid = @splat(0x61);
        var prepare_err: ?anyerror = null;
        var open: u32 = 0;
        if (cut) {
            prepareInsert(&db, xid) catch |err| {
                prepare_err = err;
            };
            attempt = 0;
            while (prepare_err == null and open != 1 and attempt < 500) : (attempt += 1) {
                try std.Io.sleep(defaultIo(), .fromMilliseconds(10), .awake);
                open = (try db.replicationStatus(std.testing.allocator)).open_prepared_records;
            }
        }
        // The first cut means `run` started, after the handler was installed.
        try StopSignal.raise();
        thread.join();
        try std.testing.expect(cut);
        if (prepare_err) |err| return err;
        try std.testing.expectEqual(@as(u32, 1), open);
        if (produce.err) |err| return err;
        var produced = produce.result.?;
        defer produced.deinit();
        try std.testing.expectEqual(@as(u8, 0), produced.code);
        var produced_json = try parseJson(produced.stdout);
        defer produced_json.deinit();
        try expectJsonString(produced_json.value.object, "command", "replication produce");
        try std.testing.expect(produced_json.value.object.get("history").?.object.get("k").?.integer >= 1);

        var status = try runCli(&.{ "zova", "replication", "status", "--json", db_path });
        defer status.deinit();
        try std.testing.expectEqual(@as(u8, 0), status.code);
        var status_json = try parseJson(status.stdout);
        defer status_json.deinit();
        const root = status_json.value.object;
        try std.testing.expect(root.get("replication_enabled").?.bool);
        try std.testing.expect(!root.get("producer_running").?.bool);
        try std.testing.expect(root.get("last_k").?.integer >= 1);
        try std.testing.expect(root.get("invalidation").? == .null);
        try expectJsonString(root, "history_id", start_id);
        try expectJsonInt(root, "open_prepared_records", 1);
        try expectJsonInt(root, "retired_prepared_sidecars", 0);
        var status_text = try runCli(&.{ "zova", "replication", "status", db_path });
        defer status_text.deinit();
        try expectContains(status_text.stdout, "\nopen prepared records: 1\nretired prepared sidecars: 0\n");

        // A standby lists the ids (#605).
        const bootstrap = try std.fmt.allocPrint(std.testing.allocator, "{s}-bootstrap", .{db_path});
        defer std.testing.allocator.free(bootstrap);
        const standby_path = try std.fmt.allocPrint(std.testing.allocator, "{s}-copy", .{db_path});
        defer std.testing.allocator.free(standby_path);
        _ = try db.exportBootstrap(bootstrap, null);
        try zova.replication.Standby.create(standby_path, bootstrap);
        const hex = std.fmt.bytesToHex(xid, .lower);
        var standby_text = try runCli(&.{ "zova", "replication", "standby", "status", standby_path });
        defer standby_text.deinit();
        try std.testing.expectEqual(@as(u8, 0), standby_text.code);
        const listed = try std.fmt.allocPrint(std.testing.allocator, "\nopen prepared records: 1\nopen prepared: {s}\n", .{&hex});
        defer std.testing.allocator.free(listed);
        try expectContains(standby_text.stdout, listed);
        var standby_run = try runCli(&.{ "zova", "replication", "standby", "status", "--json", standby_path });
        defer standby_run.deinit();
        try std.testing.expectEqual(@as(u8, 0), standby_run.code);
        var standby_json = try parseJson(standby_run.stdout);
        defer standby_json.deinit();
        try expectJsonInt(standby_json.value.object, "open_prepared_records", 1);
        const xids = standby_json.value.object.get("open_prepared_xids").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), xids.len);
        try std.testing.expectEqualStrings(&hex, xids[0].string);

        _ = try db.resolvePrepared(xid, .commit);

        // Remint needs no other handle on the set.
        var busy = try runCli(&.{ "zova", "replication", "remint", db_path });
        defer busy.deinit();
        try std.testing.expect(busy.code != 0);
        try expectContains(busy.stderr, " is busy: another handle is writing to it or holds every writer slot;");
    }
    var reminted = try runCli(&.{ "zova", "replication", "remint", db_path });
    defer reminted.deinit();
    try std.testing.expectEqual(@as(u8, 0), reminted.code);
    try expectContains(reminted.stdout, "replication remint: ok");
    try std.testing.expect(std.mem.indexOf(u8, reminted.stdout, start_id) == null);
    try expectContains(reminted.stdout, " 0\n");
}

/// SIGINT in this process. Windows has no sigaction, and a console Ctrl-C
/// would reach the test runner too; its C runtime's `raise` runs the handler
/// that a Ctrl-C runs.
const StopSignal = struct {
    previous: if (builtin.os.tag == .windows) ?*const anyopaque else std.posix.Sigaction,

    const windows = struct {
        extern "c" fn signal(sig: c_int, handler: ?*const anyopaque) ?*const anyopaque;
        extern "c" fn raise(sig: c_int) c_int;
        fn ignore(_: c_int) callconv(.c) void {}
    };

    fn ignore(_: std.posix.SIG) callconv(.c) void {}

    /// Ignore SIGINT outside the command's own handler.
    fn absorb() StopSignal {
        if (builtin.os.tag == .windows) return .{ .previous = windows.signal(2, &windows.ignore) };
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = ignore },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        var self: StopSignal = undefined;
        std.posix.sigaction(.INT, &action, &self.previous);
        return self;
    }

    fn restore(self: *const StopSignal) void {
        if (builtin.os.tag == .windows) {
            _ = windows.signal(2, self.previous);
        } else std.posix.sigaction(.INT, &self.previous, null);
    }

    fn raise() !void {
        if (builtin.os.tag == .windows) {
            try std.testing.expectEqual(@as(c_int, 0), windows.raise(2));
        } else try std.posix.raise(.INT);
    }
};

const CliIndexBuildRun = struct {
    path: []const u8,
    result: ?CliResult = null,
    err: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *CliIndexBuildRun) void {
        defer self.done.store(true, .seq_cst);
        self.result = runCli(&.{ "zova", "index", "build", "--json", self.path, "create index iv on big(v)" }) catch |err| blk: {
            self.err = err;
            break :blk null;
        };
    }
};

test "cli index build, status, resume, cancel and a stop signal (#419)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "index.zova");
    {
        var db = try zova.Database.create(db_path);
        defer db.deinit();
        try db.exec(
            \\create table t(id integer primary key, v integer);
            \\with recursive s(i) as (select 1 union all select i + 1 from s where i < 5000)
            \\insert into t select i, i % 1009 from s;
            \\-- Large enough that the stop signal arrives during its build.
            \\create table big(id integer primary key, v integer);
            \\with recursive s(i) as (select 1 union all select i + 1 from s where i < 500000)
            \\insert into big select i, i % 1009 from s
        );
        // Index builds need change tracking (the Zova SQLite helpers).
        db.trackTable("t", .{ .keys = 1 << 20, .bytes = 1 << 30 }) catch |err| return if (err == error.UnsupportedZovaVersion) error.SkipZigTest else err;
        try db.untrackTable("t");
    }

    var built = try runCli(&.{ "zova", "index", "build", db_path, "create index ia on t(id, v)" });
    defer built.deinit();
    try expectCliCode(&built, 0);
    try expectContains(built.stdout, "index build: ok\n");
    var exists = try runCli(&.{ "zova", "index", "build", "--json", db_path, "create index if not exists ia on t(v)" });
    defer exists.deinit();
    try expectCliCode(&exists, 0);
    var exists_json = try parseJson(exists.stdout);
    defer exists_json.deinit();
    try std.testing.expect(!exists_json.value.object.get("built").?.bool);
    var taken = try runCli(&.{ "zova", "index", "build", db_path, "create index ia on t(v)" });
    defer taken.deinit();
    try expectContains(taken.stderr, "index build: operation failed: IndexExists");

    var refused = try runCli(&.{ "zova", "index", "build", "--json", db_path, "create unique index uv on t(v)" });
    defer refused.deinit();
    try expectCliCode(&refused, 3);
    var refused_json = try parseJson(refused.stderr);
    defer refused_json.deinit();
    try expectJsonString(refused_json.value.object, "error", "Constraint");
    const violation = refused_json.value.object.get("violation").?.object;
    try expectJsonString(violation, "at", "early");

    {
        // SIGINT stops `build` at a step boundary; the build stays resumable.
        // The command's handler is installed before the start, whose row
        // appears before its snapshot ends, so the signal arrives while the
        // command runs. Our own handler absorbs a signal that arrives after
        // the command restored it.
        const absorbed = StopSignal.absorb();
        defer absorbed.restore();

        var db = try zova.Database.open(db_path);
        defer db.deinit();
        var running: CliIndexBuildRun = .{ .path = db_path };
        const thread = try std.Thread.spawn(.{}, CliIndexBuildRun.run, .{&running});
        var started = false;
        while (!started and !running.done.load(.seq_cst)) {
            if (try db.indexBuildStatus(std.testing.allocator, "iv")) |status| {
                var owned = status;
                owned.deinit(std.testing.allocator);
                started = true;
                try StopSignal.raise();
            } else try std.Thread.yield();
        }
        thread.join();
        try std.testing.expect(started);
        if (running.err) |err| return err;
        var stopped = running.result.?;
        defer stopped.deinit();
        try expectCliCode(&stopped, 3);
        var stopped_json = try parseJson(stopped.stderr);
        defer stopped_json.deinit();
        try expectJsonString(stopped_json.value.object, "error", "Interrupted");
    }

    var status = try runCli(&.{ "zova", "index", "status", "--json", db_path });
    defer status.deinit();
    try expectCliCode(&status, 0);
    var status_json = try parseJson(status.stdout);
    defer status_json.deinit();
    const builds = status_json.value.object.get("builds").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), builds.len);
    try expectJsonString(builds[0].object, "name", "iv");
    try expectJsonString(builds[0].object, "table", "big");
    try expectJsonString(builds[0].object, "state", "incomplete");

    var one = try runCli(&.{ "zova", "index", "status", db_path, "iv" });
    defer one.deinit();
    try expectCliCode(&one, 0);
    try expectContains(one.stdout, "index: iv\n");
    var missing = try runCli(&.{ "zova", "index", "status", db_path, "nope" });
    defer missing.deinit();
    try expectContains(missing.stderr, "index status: operation failed: NotFound");

    var resumed = try runCli(&.{ "zova", "index", "resume", "--json", db_path, "iv" });
    defer resumed.deinit();
    try expectCliCode(&resumed, 0);
    var resumed_json = try parseJson(resumed.stdout);
    defer resumed_json.deinit();
    try expectJsonString(resumed_json.value.object, "command", "index resume");
    try std.testing.expect(resumed_json.value.object.get("built").?.bool);

    // Cancel a build an earlier execution left.
    {
        var db = try zova.Database.open(db_path);
        defer db.deinit();
        const build = (try db.startIndexBuild(std.testing.allocator, "create index iw on t(v, id)", .{}, null)).?;
        defer build.deinit();
        _ = try build.step();
    }
    var cancelled = try runCli(&.{ "zova", "index", "cancel", db_path, "iw" });
    defer cancelled.deinit();
    try expectCliCode(&cancelled, 0);
    try expectContains(cancelled.stdout, "index cancel: ok\n");
    var none = try runCli(&.{ "zova", "index", "status", db_path });
    defer none.deinit();
    try expectContains(none.stdout, "builds: 0\n");
    {
        var db = try zova.Database.open(db_path);
        defer db.deinit();
        var stmt = try db.prepare("select group_concat(name, ',') from (select name from sqlite_schema where type = 'index' and tbl_name in ('t', 'big') order by name)");
        defer stmt.deinit();
        _ = try stmt.step();
        try std.testing.expectEqualStrings("ia,iv", stmt.columnText(0));
    }

    const bad_args = [_][]const []const u8{
        &.{ "zova", "index" },
        &.{ "zova", "index", "list", db_path },
        &.{ "zova", "index", "build", db_path },
        &.{ "zova", "index", "resume", db_path },
        &.{ "zova", "index", "status" },
        &.{ "zova", "index", "status", "--all", db_path },
        &.{ "zova", "index", "status", db_path, "a", "b" },
    };
    for (bad_args) |args| {
        var bad = try runCli(args);
        defer bad.deinit();
        try expectCliCode(&bad, 2);
        try expectContains(bad.stderr, "index accepts build <file.zova> <create-index-sql>");
    }
}

test "cli tracking status reports tracked tables (#413)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "tracking.zova");
    {
        var db = try zova.Database.create(db_path);
        defer db.deinit();
        try db.exec("create table a(id integer primary key, v); create table b(k text primary key, v) without rowid");
    }

    var none = try runCli(&.{ "zova", "tracking", "status", "--json", db_path });
    defer none.deinit();
    try std.testing.expectEqual(@as(u8, 0), none.code);
    var none_json = try parseJson(none.stdout);
    defer none_json.deinit();
    try expectJsonString(none_json.value.object, "command", "tracking status");
    try std.testing.expectEqual(@as(usize, 0), none_json.value.object.get("tables").?.array.items.len);

    {
        var db = try zova.Database.open(db_path);
        defer db.deinit();
        db.trackTable("a", .{ .keys = 100, .bytes = 1 << 20 }) catch |err| return if (err == error.UnsupportedZovaVersion) error.SkipZigTest else err;
        try db.trackTable("b", .{ .keys = 50, .bytes = 4096, .retained_multiplier = 3 });
        _ = try db.registerTrackingConsumer("a", "sync", .{ .lag_limit = 1 });
        try db.exec("insert into a(id, v) values (1, 'x'), (2, 'y'); insert into a(id, v) values (3, 'z')");
        while (try db.maintainTracking("a")) {}
        try db.exec("insert into b(k, v) values ('k', 1)");
    }

    var all = try runCli(&.{ "zova", "tracking", "status", db_path });
    defer all.deinit();
    try std.testing.expectEqual(@as(u8, 0), all.code);
    try expectContains(all.stdout, "tracking status: ok\n");
    try expectContains(all.stdout, "tracked tables: 2\n");
    try expectContains(all.stdout, "table: a\n");
    try expectContains(all.stdout, "table: b\n");
    try expectContains(all.stdout, "budgets: 50 keys, 4096 bytes, retained x3, reclaimable x1\n");
    try expectContains(all.stdout, "    sync: revision 0, lag 2, expired lag_limit, stale no\n");

    var one = try runCli(&.{ "zova", "tracking", "status", "--json", db_path, "a" });
    defer one.deinit();
    try std.testing.expectEqual(@as(u8, 0), one.code);
    var one_json = try parseJson(one.stdout);
    defer one_json.deinit();
    const tables = one_json.value.object.get("tables").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), tables.len);
    try expectJsonString(tables[0].object, "table", "a");
    try std.testing.expectEqual(@as(i64, 2), tables[0].object.get("head").?.integer);
    const consumers = tables[0].object.get("consumers").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), consumers.len);
    try expectJsonString(consumers[0].object, "name", "sync");
    try expectJsonString(consumers[0].object, "expired", "lag_limit");

    var missing = try runCli(&.{ "zova", "tracking", "status", db_path, "nope" });
    defer missing.deinit();
    try std.testing.expect(missing.code != 0);
    try expectContains(missing.stderr, "tracking status: operation failed: TrackingNotTracked");

    {
        var db = try zova.Database.open(db_path);
        defer db.deinit();
        try db.exec("drop table b");
    }
    var dropped = try runCli(&.{ "zova", "tracking", "status", db_path });
    defer dropped.deinit();
    try std.testing.expectEqual(@as(u8, 0), dropped.code);
    try expectContains(dropped.stdout, "table: (dropped)\n");

    const bad_args = [_][]const []const u8{
        &.{ "zova", "tracking" },
        &.{ "zova", "tracking", "list", db_path },
        &.{ "zova", "tracking", "status" },
        &.{ "zova", "tracking", "status", "--pages", db_path },
        &.{ "zova", "tracking", "status", db_path, "a", "b" },
    };
    for (bad_args) |args| {
        var bad = try runCli(args);
        defer bad.deinit();
        try std.testing.expectEqual(@as(u8, 2), bad.code);
        try expectContains(bad.stderr, "tracking accepts status <file.zova> [table]");
    }
}

test "cli replication standby commands need a bootstrap and reject bad arguments" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const standby_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "standby.zova");
    var missing_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const missing = try testingDbPath(&missing_buffer, tmp.sub_path[0..], "missing-bootstrap");

    var create = try runCli(&.{ "zova", "replication", "standby", "create", "--json", standby_path, missing });
    defer create.deinit();
    if (std.mem.indexOf(u8, create.stderr, "UnsupportedZovaVersion") != null) return error.SkipZigTest;
    try std.testing.expect(create.code != 0);
    try expectContains(create.stderr, "ReplicationNeedsBootstrap");

    var status = try runCli(&.{ "zova", "replication", "standby", "status", standby_path });
    defer status.deinit();
    try std.testing.expect(status.code != 0);
    try expectContains(status.stderr, "ReplicationNeedsBootstrap");

    const bad_args = [_][]const []const u8{
        &.{ "zova", "replication" },
        &.{ "zova", "replication", "bogus", standby_path },
        &.{ "zova", "replication", "enable" },
        &.{ "zova", "replication", "enable", "--policy", "never", standby_path },
        &.{ "zova", "replication", "enable", "--copy-lag-limit", "-1", standby_path },
        &.{ "zova", "replication", "enable", "--policy", "retain", "--policy", "retain", standby_path },
        &.{ "zova", "replication", "disable", "--policy", "retain", standby_path },
        &.{ "zova", "replication", "disable", standby_path, standby_path },
        &.{ "zova", "replication", "standby" },
        &.{ "zova", "replication", "standby", "create", standby_path },
        &.{ "zova", "replication", "standby", "status", "--json", "--json", standby_path },
        &.{ "zova", "replication", "set", "--min-cut-interval", "-5", standby_path },
        &.{ "zova", "replication", "set", "--min-cut-interval", "4294967296", standby_path },
        &.{ "zova", "replication", "status", "--policy", "retain", standby_path },
        &.{ "zova", "replication", "remint" },
        &.{ "zova", "replication", "produce", "--policy", "retain", standby_path },
        &.{ "zova", "replication", "produce", "--min-cut-interval", "5", "--min-cut-interval", "5", standby_path },
        &.{ "zova", "replication", "token" },
        &.{ "zova", "replication", "token", "--policy", "retain", standby_path },
        &.{ "zova", "replication", "standby", "promote" },
        &.{ "zova", "replication", "standby", "promote", standby_path, standby_path },
        &.{ "zova", "replication", "export", standby_path },
        &.{ "zova", "replication", "export", "--standby", standby_path, standby_path },
        &.{ "zova", "replication", "export", "--standby", "a", "--standby", "b", standby_path, standby_path },
        &.{ "zova", "replication", "forget", standby_path },
        &.{ "zova", "replication", "forget", "--standby", "a", standby_path, "a" },
        &.{ "zova", "replication", "ack", standby_path, "s1", "00112233445566778899aabbccddeeff", "1" },
        &.{ "zova", "replication", "ack", standby_path, "s1", "short", "1", "1" },
        &.{ "zova", "replication", "ack", standby_path, "s1", "zz112233445566778899aabbccddeeff", "1", "1" },
        &.{ "zova", "replication", "ack", standby_path, "s1", "00112233445566778899aabbccddeeff", "-1", "1" },
        &.{ "zova", "replication", "ack", standby_path, "s1", "00112233445566778899aabbccddeeff", "1", "x" },
    };
    for (bad_args) |args| {
        var result = try runCli(args);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 2), result.code);
    }
}

test "cli replication token and standby promote (#366)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "source.zova");
    var bootstrap_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const bootstrap = try testingDbPath(&bootstrap_buffer, tmp.sub_path[0..], "bootstrap");
    var standby_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const standby_path = try testingDbPath(&standby_buffer, tmp.sub_path[0..], "standby.zova");
    {
        var db = try zova.Database.create(db_path);
        defer db.deinit();
        try db.exec("create table t(x); insert into t values (1)");
    }

    // A set without replication has no tokens.
    var refused = try runCli(&.{ "zova", "replication", "token", db_path });
    defer refused.deinit();
    try std.testing.expect(refused.code != 0);
    try expectContains(refused.stderr, "replication token: operation failed: Misuse");

    var enabled = try runCli(&.{ "zova", "replication", "enable", db_path });
    defer enabled.deinit();
    try std.testing.expectEqual(@as(u8, 0), enabled.code);
    var token = try runCli(&.{ "zova", "replication", "token", "--json", db_path });
    defer token.deinit();
    try std.testing.expectEqual(@as(u8, 0), token.code);
    var token_json = try parseJson(token.stdout);
    defer token_json.deinit();
    try expectJsonString(token_json.value.object, "command", "replication token");
    const encoded = token_json.value.object.get("token").?.string;
    try std.testing.expectEqual(@as(usize, 2 * zova.replication.Token.encoded_len), encoded.len);
    var bytes: [zova.replication.Token.encoded_len]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, encoded);
    const decoded = try zova.replication.Token.decode(&bytes);
    const history = token_json.value.object.get("history").?.object;
    // The token's open adopts the new history in main's first commit
    // (#402), not yet cut: k 1.
    try std.testing.expectEqual(@as(i64, 1), history.get("k").?.integer);
    try std.testing.expectEqual(@as(u64, 1), decoded.k);
    var text = try runCli(&.{ "zova", "replication", "token", db_path });
    defer text.deinit();
    try expectContains(text.stdout, "replication token: ok");
    try expectContains(text.stdout, encoded);

    // Export a bootstrap registered for standby s1, acknowledge and forget it.
    var exported_run = try runCli(&.{ "zova", "replication", "export", "--json", "--standby", "s1", db_path, bootstrap });
    defer exported_run.deinit();
    try std.testing.expectEqual(@as(u8, 0), exported_run.code);
    var exported_json = try parseJson(exported_run.stdout);
    defer exported_json.deinit();
    try expectJsonString(exported_json.value.object, "command", "replication export");
    const exported_history = exported_json.value.object.get("history").?.object;
    var exported: zova.replication.Position = .{ .history_id = undefined, .k = @intCast(exported_history.get("k").?.integer) };
    _ = try std.fmt.hexToBytes(&exported.history_id, exported_history.get("history_id").?.string);
    var exported_again = try runCli(&.{ "zova", "replication", "export", db_path, bootstrap });
    defer exported_again.deinit();
    try std.testing.expect(exported_again.code != 0);
    const exported_hex = std.fmt.bytesToHex(exported.history_id, .lower);
    var k_buffer: [20]u8 = undefined;
    const k_text = try std.fmt.bufPrint(&k_buffer, "{d}", .{exported.k});
    var acked = try runCli(&.{ "zova", "replication", "ack", db_path, "s1", &exported_hex, k_text, k_text });
    defer acked.deinit();
    try std.testing.expectEqual(@as(u8, 0), acked.code);
    try expectContains(acked.stdout, "replication ack: ok");
    var ahead = try runCli(&.{ "zova", "replication", "ack", "--json", db_path, "s1", &exported_hex, "99", "0" });
    defer ahead.deinit();
    try std.testing.expect(ahead.code != 0);
    try expectContains(ahead.stderr, "InvalidArgument");
    var forgotten = try runCli(&.{ "zova", "replication", "forget", "--json", db_path, "s1" });
    defer forgotten.deinit();
    try std.testing.expectEqual(@as(u8, 0), forgotten.code);
    var forgotten_json = try parseJson(forgotten.stdout);
    defer forgotten_json.deinit();
    try expectJsonString(forgotten_json.value.object, "command", "replication forget");

    // Promote a standby made from the bootstrap.
    var create = try runCli(&.{ "zova", "replication", "standby", "create", standby_path, bootstrap });
    defer create.deinit();
    try std.testing.expectEqual(@as(u8, 0), create.code);
    // The status commands on a standby: change tracking is the source's.
    for ([_][]const []const u8{ &.{ "zova", "tracking", "status", standby_path }, &.{ "zova", "tracking", "status", standby_path, "t" } }) |args| {
        var tracking = try runCli(args);
        defer tracking.deinit();
        try std.testing.expect(tracking.code != 0);
        try expectContains(tracking.stderr, "tracking status: operation failed: ReplicationStandby");
    }
    var builds = try runCli(&.{ "zova", "index", "status", standby_path });
    defer builds.deinit();
    try std.testing.expectEqual(@as(u8, 0), builds.code);
    var promoted = try runCli(&.{ "zova", "replication", "standby", "promote", "--json", standby_path });
    defer promoted.deinit();
    try std.testing.expectEqual(@as(u8, 0), promoted.code);
    var promoted_json = try parseJson(promoted.stdout);
    defer promoted_json.deinit();
    try expectJsonString(promoted_json.value.object, "command", "replication standby promote");
    const position = promoted_json.value.object.get("history").?.object;
    try std.testing.expectEqual(@as(i64, @intCast(exported.k)), position.get("k").?.integer);
    const exported_id = std.fmt.bytesToHex(exported.history_id, .lower);
    try expectJsonString(position, "history_id", &exported_id);
    // The promoted set is writable and no longer a standby.
    {
        var db = try zova.Database.open(standby_path);
        defer db.deinit();
        try db.exec("insert into t values (2)");
    }
    var again = try runCli(&.{ "zova", "replication", "standby", "promote", standby_path });
    defer again.deinit();
    try std.testing.expect(again.code != 0);
    try expectContains(again.stderr, "ReplicationNeedsBootstrap");
}

test "cli info and doctor report a replication source and a standby (#366)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "source.zova");
    var bootstrap_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const bootstrap = try testingDbPath(&bootstrap_buffer, tmp.sub_path[0..], "bootstrap");
    var standby_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const standby_path = try testingDbPath(&standby_buffer, tmp.sub_path[0..], "standby.zova");
    {
        var db = try zova.Database.create(db_path);
        defer db.deinit();
        try db.exec("create table t(x); insert into t values (1)");
    }

    // Without replication: no replication section.
    for ([_][]const u8{ "info", "doctor" }) |command| {
        var plain = try runCli(&.{ "zova", command, db_path });
        defer plain.deinit();
        try std.testing.expectEqual(@as(u8, 0), plain.code);
        try std.testing.expect(std.mem.indexOf(u8, plain.stdout, "replication") == null);
    }

    var enabled = try runCli(&.{ "zova", "replication", "enable", db_path });
    defer enabled.deinit();
    try std.testing.expectEqual(@as(u8, 0), enabled.code);
    var exported_run = try runCli(&.{ "zova", "replication", "export", "--json", db_path, bootstrap });
    defer exported_run.deinit();
    try std.testing.expectEqual(@as(u8, 0), exported_run.code);
    var exported_json = try parseJson(exported_run.stdout);
    defer exported_json.deinit();
    const exported = exported_json.value.object.get("history").?.object;
    const history_id = exported.get("history_id").?.string;
    const k = exported.get("k").?.integer;
    var create = try runCli(&.{ "zova", "replication", "standby", "create", standby_path, bootstrap });
    defer create.deinit();
    try std.testing.expectEqual(@as(u8, 0), create.code);

    for ([_][]const u8{ "info", "doctor" }) |command| {
        var source_text = try runCli(&.{ "zova", command, db_path });
        defer source_text.deinit();
        try std.testing.expectEqual(@as(u8, 0), source_text.code);
        try expectContains(source_text.stdout, "protocol: cwal-2\n");
        try expectContains(source_text.stdout, "replication_history_adoption: done\n");
        try expectContains(source_text.stdout, "replication: source\n");
        try expectContains(source_text.stdout, history_id);
        try expectContains(source_text.stdout, "replication_copy_lag_bytes: ");
        try expectContains(source_text.stdout, "replication_open_prepared_records: 0\n");
        try expectContains(source_text.stdout, "replication_invalidated: no\n");

        var source_json_run = try runCli(&.{ "zova", command, "--json", db_path });
        defer source_json_run.deinit();
        try std.testing.expectEqual(@as(u8, 0), source_json_run.code);
        var source_json = try parseJson(source_json_run.stdout);
        defer source_json.deinit();
        const source = source_json.value.object.get("replication").?.object;
        try expectJsonString(source, "role", "source");
        try expectJsonString(source, "history_id", history_id);
        try expectJsonInt(source, "last_k", k);
        try std.testing.expect(source.get("copy_lag_bytes").? == .integer);
        try expectJsonInt(source, "open_prepared_records", 0);
        try std.testing.expect(source.get("invalidation").? == .null);

        var standby_text = try runCli(&.{ "zova", command, standby_path });
        defer standby_text.deinit();
        try std.testing.expectEqual(@as(u8, 0), standby_text.code);
        try expectContains(standby_text.stdout, "replication: standby\n");
        try expectContains(standby_text.stdout, "replication_received: ");
        try expectContains(standby_text.stdout, "replication_applied: ");

        var standby_json_run = try runCli(&.{ "zova", command, "--json", standby_path });
        defer standby_json_run.deinit();
        try std.testing.expectEqual(@as(u8, 0), standby_json_run.code);
        var standby_json = try parseJson(standby_json_run.stdout);
        defer standby_json.deinit();
        const standby = standby_json.value.object.get("replication").?.object;
        try expectJsonString(standby, "role", "standby");
        for ([_][]const u8{ "received", "applied" }) |which| {
            const position = standby.get(which).?.object;
            try expectJsonString(position, "history_id", history_id);
            try expectJsonInt(position, "k", k);
        }
    }

    var status_text = try runCli(&.{ "zova", "replication", "standby", "status", standby_path });
    defer status_text.deinit();
    try std.testing.expectEqual(@as(u8, 0), status_text.code);
    try expectContains(status_text.stdout, "\nopen prepared records: 0\n");
    var status_json_run = try runCli(&.{ "zova", "replication", "standby", "status", "--json", standby_path });
    defer status_json_run.deinit();
    try std.testing.expectEqual(@as(u8, 0), status_json_run.code);
    var status_json = try parseJson(status_json_run.stdout);
    defer status_json.deinit();
    try expectJsonInt(status_json.value.object, "open_prepared_records", 0);
    try std.testing.expectEqual(@as(usize, 0), status_json.value.object.get("open_prepared_xids").?.array.items.len);
}

test "cli reclaim releases free pages in bounded steps" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "reclaim.zova");
    try createDatabaseWithFreedPages(db_path, 4);

    var bounded = try runCli(&.{ "zova", "reclaim", "--json", "--max-pages", "10", db_path });
    defer bounded.deinit();
    try std.testing.expectEqual(@as(u8, 0), bounded.code);
    var bounded_json = try parseJson(bounded.stdout);
    defer bounded_json.deinit();
    const root = bounded_json.value.object;
    try expectJsonString(root, "status", "ok");
    try expectJsonString(root, "command", "reclaim");
    try expectJsonString(root, "path", db_path);
    try expectJsonArrayLen(root, "members", 1);
    const member = root.get("members").?.array.items[0].object;
    try expectJsonString(member, "member", "main");
    try expectJsonString(member, "auto_vacuum", "incremental");
    try expectJsonInt(member, "page_size", 4096);
    try expectJsonInt(member, "pages_released", 10);
    try expectJsonInt(member, "bytes_released", 10 * 4096);
    const left = member.get("free_pages_left").?.integer;
    try std.testing.expect(left > 4 * 256 / 2);

    var all = try runCli(&.{ "zova", "reclaim", db_path });
    defer all.deinit();
    try std.testing.expectEqual(@as(u8, 0), all.code);
    try expectContains(all.stdout, "reclaim: ok");
    try expectContains(all.stdout, "member: main");
    try expectContains(all.stdout, "auto_vacuum: incremental");
    var released_buffer: [64]u8 = undefined;
    try expectContains(all.stdout, try std.fmt.bufPrint(&released_buffer, "pages_released: {d}", .{left}));
    try expectContains(all.stdout, "free_pages_left: 0");

    var check = try runCli(&.{ "zova", "check", "--deep", db_path });
    defer check.deinit();
    try std.testing.expectEqual(@as(u8, 0), check.code);
}

test "cli reclaim points none-mode files at compact and rejects bad arguments" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "reclaim-none.zova");
    {
        // Migration keeps the source's auto_vacuum mode, and 1.x files have
        // none; a commit-protocol handle refuses the VACUUM that changes it.
        try zova.migrateDatabase("tests/fixtures/format-15.zova", db_path, .{});
    }

    var none = try runCli(&.{ "zova", "reclaim", db_path });
    defer none.deinit();
    try std.testing.expectEqual(@as(u8, 0), none.code);
    try expectContains(none.stdout, "auto_vacuum: none");
    try expectContains(none.stdout, "pages_released: 0");
    try expectContains(none.stdout, "zova compact");

    const bad_args = [_][]const []const u8{
        &.{ "zova", "reclaim" },
        &.{ "zova", "reclaim", "--max-pages", db_path },
        &.{ "zova", "reclaim", "--max-pages", "-1", db_path },
        &.{ "zova", "reclaim", "--max-pages", "x", db_path },
        &.{ "zova", "reclaim", "--json", "--json", db_path },
        &.{ "zova", "reclaim", "--bogus", db_path },
        &.{ "zova", "reclaim", db_path, db_path },
    };
    for (bad_args) |args| {
        var result = try runCli(args);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 2), result.code);
    }

    var missing_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const missing_path = try testingDbPath(&missing_buffer, tmp.sub_path[0..], "missing.zova");
    var missing = try runCli(&.{ "zova", "reclaim", "--json", missing_path });
    defer missing.deinit();
    try std.testing.expect(missing.code != 0);
    try expectContains(missing.stderr, "\"command\": \"reclaim\"");
}

test "cli operational commands report usage path and verification failures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "ops-errors-source.zova");

    var backup_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const backup_path = try testingDbPath(&backup_buffer, tmp.sub_path[0..], "ops-errors-backup.zova");

    var existing_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const existing_path = try testingDbPath(&existing_buffer, tmp.sub_path[0..], "ops-errors-existing.zova");

    var invalid_source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const invalid_source_path = try testingDbPath(&invalid_source_buffer, tmp.sub_path[0..], "ops-errors-source.db");

    var corrupt_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const corrupt_path = try testingDbPath(&corrupt_buffer, tmp.sub_path[0..], "ops-errors-corrupt.zova");

    var corrupt_backup_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const corrupt_backup_path = try testingDbPath(&corrupt_backup_buffer, tmp.sub_path[0..], "ops-errors-corrupt-backup.zova");

    try createHealthyDatabase(source_path);
    try createHealthyDatabase(existing_path);
    try createCorruptObjectDatabase(corrupt_path);

    var duplicate_json = try runCli(&.{ "zova", "backup", "--json", "--json", source_path, backup_path });
    defer duplicate_json.deinit();
    try std.testing.expectEqual(@as(u8, 2), duplicate_json.code);
    try expectContains(duplicate_json.stderr, "\"status\": \"error\"");

    var missing_arg = try runCli(&.{ "zova", "compact", source_path });
    defer missing_arg.deinit();
    try std.testing.expectEqual(@as(u8, 2), missing_arg.code);

    var invalid_source = try runCli(&.{ "zova", "backup", invalid_source_path, backup_path });
    defer invalid_source.deinit();
    try std.testing.expectEqual(@as(u8, 3), invalid_source.code);

    var existing_dest = try runCli(&.{ "zova", "backup", source_path, existing_path });
    defer existing_dest.deinit();
    try std.testing.expectEqual(@as(u8, 3), existing_dest.code);
    try expectContains(existing_dest.stderr, "DestinationExists");

    var verification = try runCli(&.{ "zova", "backup", "--json", corrupt_path, corrupt_backup_path });
    defer verification.deinit();
    try std.testing.expectEqual(@as(u8, 4), verification.code);
    try expectContains(verification.stderr, "verification failed");
}

test "cli info json reports bounded database summary" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "info-json.zova");
    try createHealthyDatabase(db_path);

    var result = try runCli(&.{ "zova", "info", "--json", db_path });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.code);
    try std.testing.expectEqual(@as(usize, 0), result.stderr.len);

    var parsed = try parseJson(result.stdout);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonInt(root, "cli_json_version", 1);
    try expectJsonString(root, "package_version", cli.package_version);
    try expectJsonString(root, "sqlite_version", zova.sqlite.version());
    try expectJsonString(root, "format_version", "16");
    try expectJsonObjectHasInt(root, "files", "database_bytes");
    try expectJsonObjectHasInt(root, "sqlite", "page_count");
    try expectJsonObjectHasInt(root, "objects", "count");
    try expectJsonObjectHasInt(root, "objects", "logical_bytes");
    try expectJsonObjectHasInt(root, "chunks", "count");
    try expectJsonObjectHasInt(root, "chunks", "manifest_rows");
    try expectJsonObjectHasInt(root, "chunks", "loose_count");
    try expectJsonObjectHasInt(root, "vectors", "collections");
    try expectJsonObjectHasInt(root, "kv", "entries");
    try expectJsonObjectHasInt(root, "kv", "logical_bytes");
    try expectJsonObjectHasInt(root, "kv", "allocated_bytes");
    try expectJsonObjectHasInt(root, "tables", "user");
    try expectJsonObjectHasInt(root, "tables", "private");
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "hello object") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "streamed object") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "_zova_objects") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "7.25") == null);
}

test "cli stats reports deeper bounded database summary" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "stats.zova");
    try createHealthyDatabase(db_path);

    var result = try runCli(&.{ "zova", "stats", db_path });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.code);
    try expectContains(result.stdout, "Zova stats");
    try expectContains(result.stdout, "object_size_min:");
    try expectContains(result.stdout, "object_chunk_count_avg:");
    try expectContains(result.stdout, "chunk_size_max:");
    try expectContains(result.stdout, "loose_chunk_bytes:");
    try expectContains(result.stdout, "deduped_bytes_saved:");
    try expectContains(result.stdout, "vector_collections:");
    try expectContains(result.stdout, "top_objects:");
    try expectContains(result.stdout, "top_chunks:");
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "hello object") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "streamed object") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "hidden chunk bytes") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "7.25") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "_zova_objects") == null);
}

test "cli stats json reports deeper bounded database summary" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "stats-json.zova");
    try createHealthyDatabase(db_path);

    var result = try runCli(&.{ "zova", "stats", "--json", db_path });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.code);
    try std.testing.expectEqual(@as(usize, 0), result.stderr.len);

    var parsed = try parseJson(result.stdout);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonInt(root, "cli_json_version", 1);
    try expectJsonString(root, "status", "ok");
    try expectJsonString(root, "command", "stats");
    try expectJsonInt(root, "limit", 10);
    try expectJsonObjectHasInt(root, "objects", "count");
    try expectJsonObjectHasInt(root, "objects", "size_min");
    try expectJsonObjectHasInt(root, "objects", "chunk_count_max");
    try expectJsonObjectHasInt(root, "chunks", "loose_bytes");
    try expectJsonObjectHasInt(root, "chunks", "deduped_bytes_saved");
    try expectJsonArray(root, "vector_collections");
    try expectJsonArray(root, "top_objects");
    try expectJsonArray(root, "top_chunks");
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "hello object") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "streamed object") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "_zova_objects") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "7.25") == null);
}

test "cli stats limit bounds top lists" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "stats-limit.zova");
    try createHealthyDatabase(db_path);

    var zero = try runCli(&.{ "zova", "stats", "--json", "--limit", "0", db_path });
    defer zero.deinit();
    try std.testing.expectEqual(@as(u8, 0), zero.code);
    var zero_json = try parseJson(zero.stdout);
    defer zero_json.deinit();
    try expectJsonInt(zero_json.value.object, "limit", 0);
    try expectJsonArrayLen(zero_json.value.object, "top_objects", 0);
    try expectJsonArrayLen(zero_json.value.object, "top_chunks", 0);

    var one = try runCli(&.{ "zova", "stats", "--limit", "1", "--json", db_path });
    defer one.deinit();
    try std.testing.expectEqual(@as(u8, 0), one.code);
    var one_json = try parseJson(one.stdout);
    defer one_json.deinit();
    try expectJsonInt(one_json.value.object, "limit", 1);
    try expectJsonArrayLen(one_json.value.object, "top_objects", 1);
    try expectJsonArrayLen(one_json.value.object, "top_chunks", 1);
}

test "cli stats usage and open failures use existing exit codes" {
    const usage_cases = [_][]const []const u8{
        &.{ "zova", "stats", "--wat", "x.zova" },
        &.{ "zova", "stats", "--json", "--json", "x.zova" },
        &.{ "zova", "stats", "--limit", "1", "--limit", "2", "x.zova" },
        &.{ "zova", "stats", "--limit", "nope", "x.zova" },
        &.{ "zova", "stats", "--limit" },
        &.{ "zova", "stats", "--limit", "101", "x.zova" },
        &.{ "zova", "stats", "x.zova", "extra" },
    };

    for (usage_cases) |args| {
        var result = try runCli(args);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 2), result.code);
    }

    var missing = try runCli(&.{ "zova", "stats", "--json", "missing.zova" });
    defer missing.deinit();
    try std.testing.expectEqual(@as(u8, 3), missing.code);
    var missing_json = try parseJson(missing.stderr);
    defer missing_json.deinit();
    try expectJsonString(missing_json.value.object, "command", "stats");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const sqlite_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "plain-stats.db");
    {
        var raw = try zova.sqlite.Database.open(sqlite_path);
        defer raw.deinit();
        try raw.exec("create table plain (id integer primary key)");
    }

    var plain = try runCli(&.{ "zova", "stats", sqlite_path });
    defer plain.deinit();
    try std.testing.expectEqual(@as(u8, 3), plain.code);
}

test "cli object and chunk inspection commands report bounded summaries" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "inspect.zova");
    try createHealthyDatabase(db_path);

    const object_id = try queryText(db_path, "select lower(hex(object_id)) from _zova_objects order by hex(object_id) limit 1");
    defer std.testing.allocator.free(object_id);
    const chunk_id = try queryText(db_path, "select lower(hex(chunk_hash)) from _zova_chunks order by hex(chunk_hash) limit 1");
    defer std.testing.allocator.free(chunk_id);

    var objects_text = try runCli(&.{ "zova", "objects", db_path });
    defer objects_text.deinit();
    try std.testing.expectEqual(@as(u8, 0), objects_text.code);
    try expectContains(objects_text.stdout, "Zova objects");
    try expectContains(objects_text.stdout, object_id);
    try expectContains(objects_text.stdout, "size_bytes=");
    try expectContains(objects_text.stdout, "chunk_count=");
    try std.testing.expect(std.mem.indexOf(u8, objects_text.stdout, "hello object") == null);
    try std.testing.expect(std.mem.indexOf(u8, objects_text.stdout, "hidden chunk bytes") == null);
    try std.testing.expect(std.mem.indexOf(u8, objects_text.stdout, "_zova_objects") == null);

    var objects_json = try runCli(&.{ "zova", "objects", "--json", db_path });
    defer objects_json.deinit();
    try std.testing.expectEqual(@as(u8, 0), objects_json.code);
    var parsed_objects = try parseJson(objects_json.stdout);
    defer parsed_objects.deinit();
    const objects_root = parsed_objects.value.object;
    try expectJsonString(objects_root, "command", "objects");
    try expectJsonInt(objects_root, "limit", 10);
    try expectJsonArray(objects_root, "objects");

    var object_json = try runCli(&.{ "zova", "object", "--json", db_path, object_id });
    defer object_json.deinit();
    try std.testing.expectEqual(@as(u8, 0), object_json.code);
    var parsed_object = try parseJson(object_json.stdout);
    defer parsed_object.deinit();
    const object_root = parsed_object.value.object;
    try expectJsonString(object_root, "command", "object");
    try expectJsonString(object_root, "object_id", object_id);
    try expectJsonArray(object_root, "manifest");
    try std.testing.expect(std.mem.indexOf(u8, object_json.stdout, "hello object") == null);

    var chunks_text = try runCli(&.{ "zova", "chunks", db_path });
    defer chunks_text.deinit();
    try std.testing.expectEqual(@as(u8, 0), chunks_text.code);
    try expectContains(chunks_text.stdout, "Zova chunks");
    try expectContains(chunks_text.stdout, chunk_id);
    try expectContains(chunks_text.stdout, "reference_count=");
    try expectContains(chunks_text.stdout, "is_unreferenced=");
    try std.testing.expect(std.mem.indexOf(u8, chunks_text.stdout, "hidden chunk bytes") == null);

    var chunk_json = try runCli(&.{ "zova", "chunk", "--json", db_path, chunk_id });
    defer chunk_json.deinit();
    try std.testing.expectEqual(@as(u8, 0), chunk_json.code);
    var parsed_chunk = try parseJson(chunk_json.stdout);
    defer parsed_chunk.deinit();
    const chunk_root = parsed_chunk.value.object;
    try expectJsonString(chunk_root, "command", "chunk");
    try expectJsonString(chunk_root, "chunk_hash", chunk_id);
    try expectJsonObjectHasInt(chunk_root, "chunk", "size_bytes");
    try expectJsonArray(chunk_root, "references");
    try std.testing.expect(std.mem.indexOf(u8, chunk_json.stdout, "hidden chunk bytes") == null);
}

test "cli object and chunk inspection limits and uppercase ids work" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "inspect-limits.zova");
    try createHealthyDatabase(db_path);

    const object_id = try queryText(db_path, "select lower(hex(object_id)) from _zova_objects order by hex(object_id) limit 1");
    defer std.testing.allocator.free(object_id);
    const referenced_chunk_id = try queryText(db_path, "select lower(hex(chunk_hash)) from _zova_object_chunks order by hex(chunk_hash) limit 1");
    defer std.testing.allocator.free(referenced_chunk_id);
    const object_id_upper = try asciiUpperAlloc(object_id);
    defer std.testing.allocator.free(object_id_upper);
    const chunk_id_upper = try asciiUpperAlloc(referenced_chunk_id);
    defer std.testing.allocator.free(chunk_id_upper);

    var objects_zero = try runCli(&.{ "zova", "objects", "--json", "--limit", "0", db_path });
    defer objects_zero.deinit();
    try std.testing.expectEqual(@as(u8, 0), objects_zero.code);
    var objects_zero_json = try parseJson(objects_zero.stdout);
    defer objects_zero_json.deinit();
    try expectJsonArrayLen(objects_zero_json.value.object, "objects", 0);
    try expectJsonBool(objects_zero_json.value.object, "truncated", true);

    var object_zero = try runCli(&.{ "zova", "object", "--json", "--limit", "0", db_path, object_id_upper });
    defer object_zero.deinit();
    try std.testing.expectEqual(@as(u8, 0), object_zero.code);
    var object_zero_json = try parseJson(object_zero.stdout);
    defer object_zero_json.deinit();
    try expectJsonString(object_zero_json.value.object, "object_id", object_id);
    try expectJsonArrayLen(object_zero_json.value.object, "manifest", 0);
    try expectJsonBool(object_zero_json.value.object, "manifest_truncated", true);

    var chunks_one = try runCli(&.{ "zova", "chunks", "--limit", "1", "--json", db_path });
    defer chunks_one.deinit();
    try std.testing.expectEqual(@as(u8, 0), chunks_one.code);
    var chunks_one_json = try parseJson(chunks_one.stdout);
    defer chunks_one_json.deinit();
    try expectJsonArrayLen(chunks_one_json.value.object, "chunks", 1);
    try expectJsonBool(chunks_one_json.value.object, "truncated", true);

    var chunk_zero = try runCli(&.{ "zova", "chunk", "--json", "--limit", "0", db_path, chunk_id_upper });
    defer chunk_zero.deinit();
    try std.testing.expectEqual(@as(u8, 0), chunk_zero.code);
    var chunk_zero_json = try parseJson(chunk_zero.stdout);
    defer chunk_zero_json.deinit();
    try expectJsonString(chunk_zero_json.value.object, "chunk_hash", referenced_chunk_id);
    try expectJsonArrayLen(chunk_zero_json.value.object, "references", 0);
    try expectJsonBool(chunk_zero_json.value.object, "references_truncated", true);
}

test "cli object detail limit does not require full manifest validation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "bounded-object-detail.zova");

    var object_id: zova.ObjectId = undefined;
    {
        var db = try zova.Database.create(db_path);
        defer db.deinit();

        const bytes = try std.testing.allocator.alloc(u8, 200 * 1024);
        defer std.testing.allocator.free(bytes);
        fillDeterministic(bytes);

        object_id = try db.putObject(bytes);

        var delete_later_manifest_rows = try db.prepare("delete from _zova_object_chunks where object_id = ? and chunk_index > 0");
        defer delete_later_manifest_rows.deinit();
        try delete_later_manifest_rows.bindBlob(1, &object_id);
        try std.testing.expectEqual(zova.sqlite.Step.done, try delete_later_manifest_rows.step());
    }

    const object_id_hex = try lowerHexAlloc(&object_id);
    defer std.testing.allocator.free(object_id_hex);

    var result = try runCli(&.{ "zova", "object", "--json", "--limit", "1", db_path, object_id_hex });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.code);
    var parsed = try parseJson(result.stdout);
    defer parsed.deinit();
    try expectJsonString(parsed.value.object, "command", "object");
    try expectJsonString(parsed.value.object, "object_id", object_id_hex);
    try expectJsonArrayLen(parsed.value.object, "manifest", 1);
    try expectJsonBool(parsed.value.object, "manifest_truncated", true);
}

test "cli object and chunk inspection usage and missing ids use expected exit codes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "inspect-errors.zova");
    try createHealthyDatabase(db_path);

    const usage_cases = [_][]const []const u8{
        &.{ "zova", "objects", "--wat", db_path },
        &.{ "zova", "objects", "--json", "--json", db_path },
        &.{ "zova", "objects", "--limit", "1", "--limit", "2", db_path },
        &.{ "zova", "objects", "--limit", "abc", db_path },
        &.{ "zova", "objects", "--limit" },
        &.{ "zova", "objects", db_path, "extra" },
        &.{ "zova", "object", db_path },
        &.{ "zova", "object", db_path, "abc" },
        &.{ "zova", "object", db_path, "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz" },
        &.{ "zova", "object", db_path, missingHexId(), "extra" },
        &.{ "zova", "chunks", "--wat", db_path },
        &.{ "zova", "chunk", db_path },
        &.{ "zova", "chunk", db_path, "abc" },
        &.{ "zova", "chunk", db_path, "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz" },
    };

    for (usage_cases) |args| {
        var result = try runCli(args);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 2), result.code);
    }

    var duplicate_objects_json = try runCli(&.{ "zova", "objects", "--json", "--json", db_path });
    defer duplicate_objects_json.deinit();
    try std.testing.expectEqual(@as(u8, 2), duplicate_objects_json.code);
    var duplicate_objects_error = try parseJson(duplicate_objects_json.stderr);
    defer duplicate_objects_error.deinit();
    try expectJsonString(duplicate_objects_error.value.object, "command", "objects");

    var missing_limit_chunk_json = try runCli(&.{ "zova", "chunk", "--json", "--limit" });
    defer missing_limit_chunk_json.deinit();
    try std.testing.expectEqual(@as(u8, 2), missing_limit_chunk_json.code);
    var missing_limit_chunk_error = try parseJson(missing_limit_chunk_json.stderr);
    defer missing_limit_chunk_error.deinit();
    try expectJsonString(missing_limit_chunk_error.value.object, "command", "chunk");

    var missing_object = try runCli(&.{ "zova", "object", "--json", db_path, missingHexId() });
    defer missing_object.deinit();
    try std.testing.expectEqual(@as(u8, 4), missing_object.code);
    var missing_object_json = try parseJson(missing_object.stderr);
    defer missing_object_json.deinit();
    try expectJsonString(missing_object_json.value.object, "command", "object");

    var missing_chunk = try runCli(&.{ "zova", "chunk", db_path, missingHexId() });
    defer missing_chunk.deinit();
    try std.testing.expectEqual(@as(u8, 4), missing_chunk.code);
    try expectContains(missing_chunk.stderr, "not found");

    var missing_file = try runCli(&.{ "zova", "objects", "missing.zova" });
    defer missing_file.deinit();
    try std.testing.expectEqual(@as(u8, 3), missing_file.code);
}

test "cli vector and table inspection commands report bounded summaries" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "vectors-tables.zova");
    try createHealthyDatabase(db_path);
    {
        var db = try zova.Database.open(db_path);
        defer db.deinit();
        try db.createVectorCollection("images", .{ .dimensions = 2, .metric = .dot });
        try db.putVectors("images", &.{
            .{ .id = "image-1", .values = .{ .f32 = &.{ 1.0, 2.0 } } },
            .{ .id = "image-2", .values = .{ .f32 = &.{ 2.0, 3.0 } } },
        });
    }

    var vectors_text = try runCli(&.{ "zova", "vectors", db_path });
    defer vectors_text.deinit();
    try std.testing.expectEqual(@as(u8, 0), vectors_text.code);
    try expectContains(vectors_text.stdout, "Zova vector collections");
    try expectContains(vectors_text.stdout, "docs");
    try expectContains(vectors_text.stdout, "images");
    try expectContains(vectors_text.stdout, "dimensions=");
    try expectContains(vectors_text.stdout, "stored_bytes=");
    try std.testing.expect(std.mem.indexOf(u8, vectors_text.stdout, "7.25") == null);

    var vectors_json = try runCli(&.{ "zova", "vectors", "--json", "--limit", "1", db_path });
    defer vectors_json.deinit();
    try std.testing.expectEqual(@as(u8, 0), vectors_json.code);
    var parsed_vectors = try parseJson(vectors_json.stdout);
    defer parsed_vectors.deinit();
    try expectJsonString(parsed_vectors.value.object, "command", "vectors");
    try expectJsonArrayLen(parsed_vectors.value.object, "collections", 1);
    try expectJsonBool(parsed_vectors.value.object, "truncated", true);
    try std.testing.expect(std.mem.indexOf(u8, vectors_json.stdout, "7.25") == null);

    var collection_json = try runCli(&.{ "zova", "vector-collection", "--json", "--limit", "1", db_path, "images" });
    defer collection_json.deinit();
    try std.testing.expectEqual(@as(u8, 0), collection_json.code);
    var parsed_collection = try parseJson(collection_json.stdout);
    defer parsed_collection.deinit();
    const collection_root = parsed_collection.value.object;
    try expectJsonString(collection_root, "command", "vector-collection");
    try expectJsonString(collection_root, "name", "images");
    try expectJsonInt(collection_root, "dimensions", 2);
    try expectJsonString(collection_root, "metric", "dot");
    try expectJsonArrayLen(collection_root, "vector_ids", 1);
    try expectJsonBool(collection_root, "vector_ids_truncated", true);
    try std.testing.expect(std.mem.indexOf(u8, collection_json.stdout, "2.0") == null);

    var tables_text = try runCli(&.{ "zova", "tables", db_path });
    defer tables_text.deinit();
    try std.testing.expectEqual(@as(u8, 0), tables_text.code);
    try expectContains(tables_text.stdout, "Zova tables");
    try expectContains(tables_text.stdout, "user_tables:");
    try expectContains(tables_text.stdout, "private_tables:");
    try expectContains(tables_text.stdout, "documents");
    // The default limit is 10; on a CWAL set `_zova_cwal_marker` sorts
    // ahead of `_zova_objects` and pushes it past the limit.
    try expectContains(tables_text.stdout, "_zova_meta");
    try std.testing.expect(std.mem.indexOf(u8, tables_text.stdout, "create table") == null);
    try std.testing.expect(std.mem.indexOf(u8, tables_text.stdout, "hello.txt") == null);

    var tables_json = try runCli(&.{ "zova", "tables", "--json", "--limit", "0", db_path });
    defer tables_json.deinit();
    try std.testing.expectEqual(@as(u8, 0), tables_json.code);
    var parsed_tables = try parseJson(tables_json.stdout);
    defer parsed_tables.deinit();
    try expectJsonString(parsed_tables.value.object, "command", "tables");
    try expectJsonArrayLen(parsed_tables.value.object, "user_tables", 0);
    try expectJsonArrayLen(parsed_tables.value.object, "private_tables", 0);
    try expectJsonBool(parsed_tables.value.object, "user_tables_truncated", true);
    try expectJsonBool(parsed_tables.value.object, "private_tables_truncated", true);
}

test "cli vector and table inspection usage failures use expected exit codes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "vector-table-errors.zova");
    try createHealthyDatabase(db_path);

    const usage_cases = [_][]const []const u8{
        &.{ "zova", "vectors", "--wat", db_path },
        &.{ "zova", "vectors", "--json", "--json", db_path },
        &.{ "zova", "vector-collection", db_path },
        &.{ "zova", "vector-collection", db_path, "_zova_bad" },
        &.{ "zova", "vector-collection", db_path, "bad\xff" },
        &.{ "zova", "vector-collection", db_path, "docs", "extra" },
        &.{ "zova", "tables", "--limit", "101", db_path },
        &.{ "zova", "tables", db_path, "extra" },
    };

    for (usage_cases) |args| {
        var result = try runCli(args);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 2), result.code);
    }

    var missing_collection = try runCli(&.{ "zova", "vector-collection", "--json", db_path, "missing" });
    defer missing_collection.deinit();
    try std.testing.expectEqual(@as(u8, 4), missing_collection.code);
    var missing_json = try parseJson(missing_collection.stderr);
    defer missing_json.deinit();
    try expectJsonString(missing_json.value.object, "command", "vector-collection");
}

test "cli check succeeds for healthy databases" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "healthy.zova");
    try createHealthyDatabase(db_path);

    var quick = try runCli(&.{ "zova", "check", db_path });
    defer quick.deinit();
    try std.testing.expectEqual(@as(u8, 0), quick.code);
    try expectContains(quick.stdout, "ok");

    var deep = try runCli(&.{ "zova", "check", "--deep", db_path });
    defer deep.deinit();
    try std.testing.expectEqual(@as(u8, 0), deep.code);
    try expectContains(deep.stdout, "deep_check: ok");
    try expectContains(deep.stdout, "loose_chunks:");
}

test "cli check json succeeds for healthy databases" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "check-json.zova");
    try createHealthyDatabase(db_path);

    var quick = try runCli(&.{ "zova", "check", "--json", db_path });
    defer quick.deinit();
    try std.testing.expectEqual(@as(u8, 0), quick.code);
    var quick_json = try parseJson(quick.stdout);
    defer quick_json.deinit();
    const quick_root = quick_json.value.object;
    try expectJsonInt(quick_root, "cli_json_version", 1);
    try expectJsonString(quick_root, "status", "ok");
    try expectJsonString(quick_root, "quick_check", "ok");
    try std.testing.expect(quick_root.get("deep_check") == null);

    var deep = try runCli(&.{ "zova", "check", "--json", "--deep", db_path });
    defer deep.deinit();
    try std.testing.expectEqual(@as(u8, 0), deep.code);
    var deep_json = try parseJson(deep.stdout);
    defer deep_json.deinit();
    const deep_root = deep_json.value.object;
    try expectJsonString(deep_root, "status", "ok");
    try expectJsonString(deep_root, "deep_check", "ok");
    try expectJsonObjectHasInt(deep_root, "checked", "objects");
    try expectJsonObjectHasInt(deep_root, "checked", "chunks");
    try expectJsonObjectHasInt(deep_root, "checked", "vectors");
    try expectJsonObjectHasInt(deep_root, "checked", "loose_chunks");
    try expectJsonInt(deep_root, "issue_count", 0);
    try expectJsonObjectHasInt(deep_root, "issue_counts", "object");
    try expectJsonObjectHasInt(deep_root, "issue_counts", "chunk");
    try expectJsonObjectHasInt(deep_root, "issue_counts", "vector");
    try expectJsonArrayLen(deep_root, "issues", 0);

    var reversed = try runCli(&.{ "zova", "check", "--deep", "--json", db_path });
    defer reversed.deinit();
    try std.testing.expectEqual(@as(u8, 0), reversed.code);
    var reversed_json = try parseJson(reversed.stdout);
    defer reversed_json.deinit();
    try expectJsonString(reversed_json.value.object, "deep_check", "ok");
}

test "cli doctor reports a 1.x database the open refuses through the raw probe" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "doctor-1x.zova");
    try copyFixtureFile("tests/fixtures/format-15.zova", db_path);

    var text = try runCli(&.{ "zova", "doctor", db_path });
    defer text.deinit();
    try std.testing.expectEqual(@as(u8, 3), text.code);
    try expectContains(text.stderr, "status: needs_attention\nprotocol: 1.x (migrate required)\n");
    try expectContains(text.stderr, "error: MigrationRequired: this database was created by Zova 1.x; run `zova migrate`\n");
    try expectContains(text.stderr, "run 'zova migrate <source> <destination>'");

    var json = try runCli(&.{ "zova", "doctor", "--json", db_path });
    defer json.deinit();
    try std.testing.expectEqual(@as(u8, 3), json.code);
    var parsed = try parseJson(json.stderr);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonString(root, "status", "needs_attention");
    try expectJsonString(root, "protocol", "1.x (migrate required)");
    try expectJsonString(root, "kind", "MigrationRequired");
    try expectJsonString(root, "error", "this database was created by Zova 1.x; run `zova migrate`");

    // Other commands name the migration in their open error, read-only and
    // read-write ones, in text and in JSON (#299).
    var info = try runCli(&.{ "zova", "info", db_path });
    defer info.deinit();
    try expectContains(info.stderr, "MigrationRequired: this database was created by Zova 1.x; run `zova migrate`");
    var backup_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const backup_path = try testingDbPath(&backup_buffer, tmp.sub_path[0..], "doctor-1x-backup.zova");
    var backup = try runCli(&.{ "zova", "backup", db_path, backup_path });
    defer backup.deinit();
    try expectCliCode(&backup, 3);
    try expectContains(backup.stderr, "MigrationRequired: this database was created by Zova 1.x; run `zova migrate`");
    for ([_][]const u8{ "objects", "reclaim" }) |command| {
        var command_json = try runCli(&.{ "zova", command, "--json", db_path });
        defer command_json.deinit();
        try expectCliCode(&command_json, 3);
        var command_parsed = try parseJson(command_json.stderr);
        defer command_parsed.deinit();
        try expectJsonString(command_parsed.value.object, "error", "MigrationRequired");
        try expectJsonString(command_parsed.value.object, "message", "this database was created by Zova 1.x; run `zova migrate`");
    }
}

test "cli doctor reports healthy databases in text and json" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "doctor-healthy.zova");
    try createHealthyDatabase(db_path);
    {
        var db = try zova.Database.open(db_path);
        defer db.deinit();
        const bytes = try std.testing.allocator.alloc(u8, 1024 * 1024 + 1);
        defer std.testing.allocator.free(bytes);
        @memset(bytes, 0x5a);
        _ = try db.putObjectWithOptions(bytes, .{ .profile = .streaming });
    }

    var text = try runCli(&.{ "zova", "doctor", db_path });
    defer text.deinit();
    try std.testing.expectEqual(@as(u8, 0), text.code);
    try expectContains(text.stdout, "Zova doctor:");
    try expectContains(text.stdout, "status: ok");
    const protocol: []const u8 = if (try cwalBuild()) "cwal-2" else "plain WAL (2.0)";
    var protocol_line_buf: [64]u8 = undefined;
    try expectContains(text.stdout, try std.fmt.bufPrint(&protocol_line_buf, "protocol: {s}\n", .{protocol}));
    try expectContains(text.stdout, "quick_check: ok");
    try expectContains(text.stdout, "schema: ok");
    try expectContains(text.stdout, "objects_checked:");
    try expectContains(text.stdout, "chunks_checked:");
    try expectContains(text.stdout, "object_logical_bytes:");
    try expectContains(text.stdout, "object_physical_chunk_bytes:");
    try expectContains(text.stdout, "fastcdc_manifest_rows:");
    try expectContains(text.stdout, "fixed_1m_manifest_rows:");
    try expectContains(text.stdout, "object_deduplicated_bytes:");
    try expectContains(text.stdout, "object_corruption_issues:");
    try expectContains(text.stdout, "vectors_checked:");
    try expectContains(text.stdout, "user_tables:");
    try expectContains(text.stdout, "private_tables:");
    try expectContains(text.stdout, "suggested_actions:");
    try std.testing.expect(std.mem.indexOf(u8, text.stdout, "hello object") == null);
    try std.testing.expect(std.mem.indexOf(u8, text.stdout, "hidden chunk bytes") == null);
    try std.testing.expect(std.mem.indexOf(u8, text.stdout, "7.25") == null);

    var json = try runCli(&.{ "zova", "doctor", "--json", db_path });
    defer json.deinit();
    try std.testing.expectEqual(@as(u8, 0), json.code);
    var parsed = try parseJson(json.stdout);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonInt(root, "cli_json_version", 1);
    try expectJsonString(root, "status", "ok");
    try expectJsonString(root, "command", "doctor");
    try expectJsonString(root, "source_path", db_path);
    try expectJsonObjectHasInt(root, "checked", "objects");
    try expectJsonObjectHasInt(root, "checked", "chunks");
    try expectJsonObjectHasInt(root, "checked", "vectors");
    try expectJsonObjectHasInt(root, "object_storage", "logical_bytes");
    try expectJsonObjectHasInt(root, "object_storage", "physical_chunk_bytes");
    try expectJsonObjectHasInt(root, "object_storage", "referenced_chunk_bytes");
    try expectJsonObjectHasInt(root, "object_storage", "fastcdc_manifest_rows");
    try expectJsonObjectHasInt(root, "object_storage", "fixed_1m_manifest_rows");
    try expectJsonObjectHasInt(root, "object_storage", "fastcdc_chunk_rows");
    try expectJsonObjectHasInt(root, "object_storage", "fixed_1m_chunk_rows");
    try expectJsonObjectHasInt(root, "object_storage", "deduplicated_bytes");
    try expectJsonObjectHasInt(root, "object_storage", "corruption_issues");
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(root, "object_storage", "fixed_1m_manifest_rows"));
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(root, "object_storage", "fixed_1m_chunk_rows"));
    try expectJsonInt(root, "issue_count", 0);
    try expectJsonObjectHasInt(root, "issue_counts", "object");
    try expectJsonObjectHasInt(root, "severity_counts", "error");
    try expectJsonArrayLen(root, "issues", 0);
    try expectJsonArray(root, "suggested_actions");
    try std.testing.expect(std.mem.indexOf(u8, json.stdout, "hello object") == null);
    try std.testing.expect(std.mem.indexOf(u8, json.stdout, "hidden chunk bytes") == null);
    try std.testing.expect(std.mem.indexOf(u8, json.stdout, "7.25") == null);

    var source_check = try runCli(&.{ "zova", "check", "--deep", db_path });
    defer source_check.deinit();
    try std.testing.expectEqual(@as(u8, 0), source_check.code);
}

test "cli doctor reports corruption with bounded json issues" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "doctor-corrupt.zova");
    try createHealthyDatabase(db_path);

    {
        var raw = try zova.Database.open(db_path);
        defer raw.deinit();
        try raw.exec(
            \\update _zova_chunks
            \\set data = x'636f7272757074', size_bytes = 7
            \\where rowid = (select rowid from _zova_chunks limit 1);
            \\update _zova_vectors
            \\set "values" = x'0000c07f'
            \\where vector_id = 'doc-1';
        );
    }

    var limited = try runCli(&.{ "zova", "doctor", "--json", "--limit", "1", db_path });
    defer limited.deinit();
    try std.testing.expectEqual(@as(u8, 4), limited.code);
    var parsed = try parseJson(limited.stderr);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonString(root, "status", "needs_attention");
    try expectJsonString(root, "command", "doctor");
    try expectJsonObjectHasInt(root, "issue_counts", "chunk");
    try expectJsonObjectHasInt(root, "issue_counts", "vector");
    try expectJsonObjectHasInt(root, "severity_counts", "error");
    try expectJsonBool(root, "issues_truncated", true);
    try expectJsonArrayLen(root, "issues", 1);
    try expectJsonArray(root, "suggested_actions");
    try std.testing.expect(std.mem.indexOf(u8, limited.stderr, "zova salvage --dry-run") != null);
    try std.testing.expect(std.mem.indexOf(u8, limited.stderr, "corrupt") != null);
    try std.testing.expect(std.mem.indexOf(u8, limited.stderr, "hidden chunk bytes") == null);
    try std.testing.expect(std.mem.indexOf(u8, limited.stderr, "7.25") == null);

    var zero = try runCli(&.{ "zova", "doctor", "--json", "--limit", "0", db_path });
    defer zero.deinit();
    try std.testing.expectEqual(@as(u8, 4), zero.code);
    var zero_json = try parseJson(zero.stderr);
    defer zero_json.deinit();
    const zero_root = zero_json.value.object;
    try expectJsonBool(zero_root, "issues_truncated", true);
    try expectJsonArrayLen(zero_root, "issues", 0);
    const issue_count = zero_root.get("issue_count") orelse return error.MissingJsonField;
    try std.testing.expectEqual(std.json.Value.integer, std.meta.activeTag(issue_count));
    try std.testing.expect(issue_count.integer > 0);

    var zero_text = try runCli(&.{ "zova", "doctor", "--limit", "0", db_path });
    defer zero_text.deinit();
    try std.testing.expectEqual(@as(u8, 4), zero_text.code);
    try expectContains(zero_text.stderr, "issue_count:");
    try expectContains(zero_text.stderr, "no issue examples shown");
    try std.testing.expect(std.mem.indexOf(u8, zero_text.stderr, "issues:\n  none") == null);
}

test "cli doctor and salvage read lz4-compressed chunks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffers[0], tmp.sub_path[0..], "doctor-lz4.zova");
    const salvaged_path = try testingDbPath(&path_buffers[1], tmp.sub_path[0..], "doctor-lz4-salvaged.zova");

    const phrase = "compressed chunk line for doctor and salvage\n";
    var text: [phrase.len * 4096]u8 = undefined;
    for (0..4096) |index| @memcpy(text[index * phrase.len ..][0..phrase.len], phrase);
    var id: zova.ObjectId = undefined;
    {
        var db = try zova.Database.create(db_path);
        defer db.deinit();
        db.setObjectCompression(.lz4);
        id = try db.putObject(&text);
        var stmt = try db.prepare("select count(*) from _zova_chunks where encoding = 1");
        defer stmt.deinit();
        _ = try stmt.step();
        try std.testing.expect(stmt.columnInt64(0) > 0);
    }

    var healthy = try runCli(&.{ "zova", "doctor", db_path });
    defer healthy.deinit();
    try std.testing.expectEqual(@as(u8, 0), healthy.code);
    try expectContains(healthy.stdout, "status: ok");

    var salvage = try runCli(&.{ "zova", "salvage", "--json", db_path, salvaged_path });
    defer salvage.deinit();
    try std.testing.expectEqual(@as(u8, 0), salvage.code);
    {
        var salvaged = try zova.Database.open(salvaged_path);
        defer salvaged.deinit();
        var object = try salvaged.getObject(std.testing.allocator, id);
        defer object.deinit(std.testing.allocator);
        try std.testing.expectEqualSlices(u8, &text, object.bytes);
    }

    {
        // A block that does not decode (match offset 0).
        var raw = try zova.Database.open(db_path);
        defer raw.deinit();
        try raw.exec(
            \\update _zova_chunks
            \\set data = x'1f00' || zeroblob(5)
            \\where rowid = (select min(rowid) from _zova_chunks where encoding = 1);
        );
    }
    var corrupt = try runCli(&.{ "zova", "doctor", "--json", db_path });
    defer corrupt.deinit();
    try std.testing.expectEqual(@as(u8, 4), corrupt.code);
    var parsed = try parseJson(corrupt.stderr);
    defer parsed.deinit();
    try expectJsonString(parsed.value.object, "status", "needs_attention");
    try expectJsonObjectHasInt(parsed.value.object, "issue_counts", "chunk");
}

test "cli salvage dry-run reports healthy recoverability in text and json" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "salvage-healthy.zova");
    try createHealthyDatabase(db_path);

    var text = try runCli(&.{ "zova", "salvage", "--dry-run", db_path });
    defer text.deinit();
    try std.testing.expectEqual(@as(u8, 0), text.code);
    try expectContains(text.stdout, "Zova salvage dry-run:");
    try expectContains(text.stdout, "status: ok");
    try expectContains(text.stdout, "dry_run: true");
    try expectContains(text.stdout, "will_write_destination: false");
    try expectContains(text.stdout, "recoverability: recoverable");
    try expectContains(text.stdout, "recoverable_user_tables:");
    try expectContains(text.stdout, "skipped_objects: 0");
    try expectContains(text.stdout, "issues:\n  none");
    try std.testing.expect(std.mem.indexOf(u8, text.stdout, "hello object") == null);
    try std.testing.expect(std.mem.indexOf(u8, text.stdout, "hidden chunk bytes") == null);
    try std.testing.expect(std.mem.indexOf(u8, text.stdout, "7.25") == null);

    var json = try runCli(&.{ "zova", "salvage", "--dry-run", "--json", db_path });
    defer json.deinit();
    try std.testing.expectEqual(@as(u8, 0), json.code);
    var parsed = try parseJson(json.stdout);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonInt(root, "cli_json_version", 1);
    try expectJsonString(root, "status", "ok");
    try expectJsonString(root, "command", "salvage");
    try expectJsonBool(root, "dry_run", true);
    try expectJsonBool(root, "will_write_destination", false);
    try expectJsonString(root, "source_path", db_path);
    try expectJsonString(root, "recoverability", "recoverable");
    try expectJsonObjectHasInt(root, "recoverable", "user_tables");
    try expectJsonObjectHasInt(root, "recoverable", "objects");
    try expectJsonObjectHasInt(root, "recoverable", "chunks");
    try expectJsonObjectHasInt(root, "recoverable", "vector_collections");
    try expectJsonObjectHasInt(root, "recoverable", "vectors");
    try expectJsonObjectHasInt(root, "skipped", "objects");
    try expectJsonInt(root, "issue_count", 0);
    try expectJsonArrayLen(root, "issues", 0);
    try expectJsonArray(root, "suggested_actions");
    try std.testing.expect(std.mem.indexOf(u8, json.stdout, "hello object") == null);
    try std.testing.expect(std.mem.indexOf(u8, json.stdout, "hidden chunk bytes") == null);
    try std.testing.expect(std.mem.indexOf(u8, json.stdout, "7.25") == null);

    var source_check = try runCli(&.{ "zova", "check", "--deep", db_path });
    defer source_check.deinit();
    try std.testing.expectEqual(@as(u8, 0), source_check.code);
}

test "cli salvage dry-run reports corrupt recoverability with bounded issues" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "salvage-corrupt.zova");
    try createHealthyDatabase(db_path);

    {
        var raw = try zova.Database.open(db_path);
        defer raw.deinit();
        try raw.exec(
            \\update _zova_chunks
            \\set data = x'636f7272757074', size_bytes = 7
            \\where rowid = (select rowid from _zova_chunks limit 1);
            \\update _zova_vectors
            \\set "values" = x'0000c07f'
            \\where vector_id = 'doc-1';
        );
    }

    var limited = try runCli(&.{ "zova", "salvage", "--dry-run", "--json", "--limit", "1", db_path });
    defer limited.deinit();
    try std.testing.expectEqual(@as(u8, 4), limited.code);
    var parsed = try parseJson(limited.stderr);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonString(root, "status", "needs_attention");
    try expectJsonString(root, "command", "salvage");
    try expectJsonBool(root, "dry_run", true);
    try expectJsonBool(root, "will_write_destination", false);
    try expectJsonString(root, "recoverability", "partially_recoverable");
    try expectJsonObjectHasInt(root, "issue_counts", "chunk");
    try expectJsonObjectHasInt(root, "issue_counts", "vector");
    try expectJsonObjectHasInt(root, "skipped", "chunks");
    try expectJsonObjectHasInt(root, "skipped", "vectors");
    try expectJsonBool(root, "issues_truncated", true);
    try expectJsonArrayLen(root, "issues", 1);
    try expectJsonArray(root, "suggested_actions");
    try std.testing.expect(std.mem.indexOf(u8, limited.stderr, "corrupt") != null);
    try std.testing.expect(std.mem.indexOf(u8, limited.stderr, "hidden chunk bytes") == null);
    try std.testing.expect(std.mem.indexOf(u8, limited.stderr, "7.25") == null);

    var zero = try runCli(&.{ "zova", "salvage", "--dry-run", "--json", "--limit", "0", db_path });
    defer zero.deinit();
    try std.testing.expectEqual(@as(u8, 4), zero.code);
    var zero_json = try parseJson(zero.stderr);
    defer zero_json.deinit();
    const zero_root = zero_json.value.object;
    try expectJsonBool(zero_root, "issues_truncated", true);
    try expectJsonArrayLen(zero_root, "issues", 0);
    const issue_count = zero_root.get("issue_count") orelse return error.MissingJsonField;
    try std.testing.expectEqual(std.json.Value.integer, std.meta.activeTag(issue_count));
    try std.testing.expect(issue_count.integer > 0);
}

test "cli salvage dry-run counts missing chunks as skipped" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "salvage-missing-chunks.zova");
    try createHealthyDatabase(db_path);

    {
        var raw = try zova.sqlite.Database.open(db_path);
        defer raw.deinit();
        try raw.exec("delete from _zova_chunks");
    }

    var result = try runCli(&.{ "zova", "salvage", "--dry-run", "--json", "--limit", "0", db_path });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 4), result.code);
    var parsed = try parseJson(result.stderr);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonString(root, "command", "salvage");
    try expectJsonString(root, "status", "needs_attention");
    try std.testing.expect(try jsonObjectInt(root, "issue_counts", "chunk") > 0);
    try std.testing.expect(try jsonObjectInt(root, "skipped", "chunks") > 0);
    try expectJsonArrayLen(root, "issues", 0);
    try expectJsonBool(root, "issues_truncated", true);
}

test "cli salvage recovers trgm extension storage without leaking indexed text" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "salvage-trgm-source.zova");
    const sensitive_text = "private indexed phrase pineapple midnight";
    {
        var db = try zova.Database.create(source_path);
        defer db.deinit();
        try db.installExtension("trgm");
        try db.exec("select zova_trgm_create_index('docs')");
        var put = try db.prepare("select zova_trgm_put('docs', 'doc:secret', 'record', 'notes', '1', ?)");
        defer put.deinit();
        try put.bindText(1, sensitive_text);
        try std.testing.expectEqual(zova.sqlite.Step.row, try put.step());
    }

    var dry_run = try runCli(&.{ "zova", "salvage", "--dry-run", "--json", source_path });
    defer dry_run.deinit();
    try std.testing.expectEqual(@as(u8, 0), dry_run.code);
    var dry_json = try parseJson(dry_run.stdout);
    defer dry_json.deinit();
    const dry_root = dry_json.value.object;
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(dry_root, "recoverable", "extensions"));
    try std.testing.expect((try jsonObjectInt(dry_root, "recoverable", "extension_private_objects")) > 0);
    try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(dry_root, "skipped", "extensions"));
    try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(dry_root, "skipped", "extension_private_objects"));
    try std.testing.expect(std.mem.indexOf(u8, dry_run.stdout, sensitive_text) == null);
    try std.testing.expect(std.mem.indexOf(u8, dry_run.stdout, "create table") == null);

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try testingDbPath(&dest_buffer, tmp.sub_path[0..], "salvage-trgm-destination.zova");
    var salvage = try runCli(&.{ "zova", "salvage", "--json", source_path, dest_path });
    defer salvage.deinit();
    try std.testing.expectEqual(@as(u8, 0), salvage.code);
    var salvage_json = try parseJson(salvage.stdout);
    defer salvage_json.deinit();
    const root = salvage_json.value.object;
    try expectJsonBool(root, "destination_verified", true);
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(root, "copied", "extensions"));
    try std.testing.expect((try jsonObjectInt(root, "copied", "extension_private_objects")) > 0);
    try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(root, "skipped", "extensions"));
    try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(root, "skipped", "extension_private_objects"));
    try std.testing.expect(std.mem.indexOf(u8, salvage.stdout, sensitive_text) == null);
    try std.testing.expect(std.mem.indexOf(u8, salvage.stdout, "create table") == null);

    var extension_list = try runCli(&.{ "zova", "extension", "list", "--json", dest_path });
    defer extension_list.deinit();
    try std.testing.expectEqual(@as(u8, 0), extension_list.code);
    var list_json = try parseJson(extension_list.stdout);
    defer list_json.deinit();
    const extensions = list_json.value.object.get("extensions") orelse return error.MissingJsonField;
    try std.testing.expectEqual(std.json.Value.array, std.meta.activeTag(extensions));
    try std.testing.expectEqual(@as(usize, 1), extensions.array.items.len);
    try expectJsonString(extensions.array.items[0].object, "name", "trgm");

    var deep = try runCli(&.{ "zova", "check", "--deep", dest_path });
    defer deep.deinit();
    try std.testing.expectEqual(@as(u8, 0), deep.code);
}

test "cli salvage names the trigram documents that it leaves out (#708)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "left-out-source.zova");
    {
        var db = try zova.Database.create(source_path);
        defer db.deinit();
        try db.installExtension("trgm");
        try db.exec("select zova_trgm_create_index('docs')");
        try db.exec("select zova_trgm_put('docs', 'doc:1', 'record', null, '1', 'attachment upload failed')");
        try db.exec("select zova_trgm_put('docs', 'doc:2', 'record', null, '2', 'attachment upload done')");
        try db.exec("select zova_trgm_put('docs', 'doc:3', 'record', null, '3', 'receipt')");
    }
    {
        var raw = try zova.sqlite.Database.open(source_path);
        defer raw.deinit();
        try raw.exec("delete from _zova_ext_trgm_postings where document_id in ('doc:1', 'doc:2') and term like '%a%'");
    }

    var dry_run = try runCli(&.{ "zova", "salvage", "--dry-run", "--json", source_path });
    defer dry_run.deinit();
    try std.testing.expectEqual(@as(u8, 4), dry_run.code);
    var dry_json = try parseJson(dry_run.stderr);
    defer dry_json.deinit();
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(dry_json.value.object, "recoverable", "extension_documents"));
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(dry_json.value.object, "skipped", "extension_documents"));
    var dry_text = try runCli(&.{ "zova", "salvage", "--dry-run", source_path });
    defer dry_text.deinit();
    try std.testing.expect(std.mem.indexOf(u8, dry_text.stderr, "\nskipped_extension_documents: 2\n") != null);

    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var salvage = try runCli(&.{ "zova", "salvage", "--json", source_path, try testingDbPath(&buffer, tmp.sub_path[0..], "left-out-json.zova") });
    defer salvage.deinit();
    try std.testing.expectEqual(@as(u8, 0), salvage.code);
    var json = try parseJson(salvage.stdout);
    defer json.deinit();
    const root = json.value.object;
    try expectJsonBool(root, "destination_verified", true);
    try expectJsonString(root, "recoverability", "partially_recoverable");
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(root, "copied", "extension_documents"));
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(root, "skipped", "extension_documents"));
    try std.testing.expect(std.mem.indexOf(u8, salvage.stdout, "\"trgm_documents_left_out\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, salvage.stdout, "again: doc:1 (index docs) doc:2 (index docs)\"") != null);

    // At most `--limit` names.
    var text = try runCli(&.{ "zova", "salvage", "--limit", "1", source_path, try testingDbPath(&buffer, tmp.sub_path[0..], "left-out-text.zova") });
    defer text.deinit();
    try std.testing.expectEqual(@as(u8, 0), text.code);
    try std.testing.expect(std.mem.indexOf(u8, text.stdout, "\ncopied_extension_documents: 1\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text.stdout, "\nskipped_extension_documents: 2\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text.stdout, "doc:2") == null);
}

test "cli salvage skips unavailable extension storage through inspection fallback" {
    try expectUnavailableExtensionSalvage(false);
}

test "cli salvage skips unavailable extension storage of a database without CWAL (#687)" {
    if (!try cwalBuild()) return error.SkipZigTest;
    try expectUnavailableExtensionSalvage(true);
}

fn expectUnavailableExtensionSalvage(plain: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "salvage-unavailable-extension-source.zova");
    try createUnavailableExtensionFixture(source_path);
    {
        var raw = try zova.sqlite.Database.open(source_path);
        defer raw.deinit();
        try raw.exec("create table notes (id integer primary key, body text); insert into notes (body) values ('keep me')");
    }
    if (plain) try makePlain(&.{source_path});
    const source_before = try fileSha256(source_path);

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try testingDbPath(&dest_buffer, tmp.sub_path[0..], "salvage-unavailable-extension-destination.zova");
    var salvage = try runCli(&.{ "zova", "salvage", "--json", source_path, dest_path });
    defer salvage.deinit();
    try expectCliCode(&salvage, 0);
    try std.testing.expectEqual(source_before, try fileSha256(source_path));
    var parsed = try parseJson(salvage.stdout);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonBool(root, "destination_verified", true);
    try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(root, "copied", "extensions"));
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(root, "skipped", "extensions"));
    try std.testing.expect((try jsonObjectInt(root, "skipped", "extension_private_objects")) > 0);

    var extension_list = try runCli(&.{ "zova", "extension", "list", "--json", dest_path });
    defer extension_list.deinit();
    try std.testing.expectEqual(@as(u8, 0), extension_list.code);
    var list_json = try parseJson(extension_list.stdout);
    defer list_json.deinit();
    try expectJsonArrayLen(list_json.value.object, "extensions", 0);

    var raw_dest = try zova.sqlite.Database.open(dest_path);
    defer raw_dest.deinit();
    try std.testing.expectEqual(@as(i64, 1), try countRawRows(&raw_dest, "select count(*) from notes"));
    try std.testing.expectEqual(@as(i64, 0), try countRawRows(&raw_dest, "select count(*) from sqlite_master where name like '_zova_ext_test_%'"));
}

test "cli salvage copies healthy database into verified destination" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "salvage-source.zova");
    try createHealthyDatabase(source_path);
    try addRichUserSqlFixture(source_path);
    {
        var source = try zova.Database.open(source_path);
        defer source.deinit();
        try source.createGraph("app");
        try source.putGraphNode(.{ .graph_name = "app", .node_id = "message:1", .kind = "message", .target_type = .record, .target_ref = "notes:1" });
        try source.putGraphNode(.{ .graph_name = "app", .node_id = "attachment:1", .kind = "attachment", .target_type = .external, .target_ref = "attachment:1" });
        try source.putGraphEdge(.{ .graph_name = "app", .from_node_id = "message:1", .edge_type = "has_attachment", .to_node_id = "attachment:1" });
    }

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try testingDbPath(&dest_buffer, tmp.sub_path[0..], "salvage-destination.zova");

    var result = try runCli(&.{ "zova", "salvage", "--json", source_path, dest_path });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.code);
    var parsed = try parseJson(result.stdout);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonString(root, "status", "ok");
    try expectJsonString(root, "command", "salvage");
    try expectJsonBool(root, "dry_run", false);
    try expectJsonBool(root, "will_write_destination", true);
    try expectJsonString(root, "source_path", source_path);
    try expectJsonString(root, "destination_path", dest_path);
    try expectJsonBool(root, "destination_verified", true);
    try expectJsonObjectHasInt(root, "copied", "user_tables");
    try std.testing.expect((try jsonObjectInt(root, "copied", "user_schema_objects")) > 0);
    try std.testing.expect((try jsonObjectInt(root, "copied", "user_rows")) > 0);
    try expectJsonObjectHasInt(root, "copied", "objects");
    try expectJsonObjectHasInt(root, "copied", "vectors");
    try std.testing.expect((try jsonObjectInt(root, "copied", "graphs")) > 0);
    try std.testing.expect((try jsonObjectInt(root, "copied", "graph_nodes")) > 0);
    try std.testing.expect((try jsonObjectInt(root, "copied", "graph_edges")) > 0);
    try expectJsonObjectHasInt(root, "skipped", "objects");
    try expectJsonObjectHasInt(root, "skipped", "user_schema_objects");
    try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(root, "skipped", "user_rows"));
    try expectJsonArrayLen(root, "issues", 0);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "hello object") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "hidden chunk bytes") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "secret blob value") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "7.25") == null);

    var deep = try runCli(&.{ "zova", "check", "--deep", dest_path });
    defer deep.deinit();
    try std.testing.expectEqual(@as(u8, 0), deep.code);
    try expectHealthyCopy(dest_path);
    try expectRichUserSqlFixture(dest_path);
    {
        var destination = try zova.Database.open(dest_path);
        defer destination.deinit();
        try std.testing.expect(try destination.hasGraph("app"));
        try std.testing.expect(try destination.hasGraphEdge("app", "message:1", "has_attachment", "attachment:1"));
    }
}

test "cli salvage copies data held in bound stores" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffers: [5][std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&path_buffers[0], tmp.sub_path[0..], "salvage-bound-source.zova");
    const object_store_path = try testingDbPath(&path_buffers[1], tmp.sub_path[0..], "salvage-bound-objects.zova");
    const vector_store_path = try testingDbPath(&path_buffers[2], tmp.sub_path[0..], "salvage-bound-vectors.zova");
    const graph_store_path = try testingDbPath(&path_buffers[3], tmp.sub_path[0..], "salvage-bound-graphs.zova");
    const dest_path = try testingDbPath(&path_buffers[4], tmp.sub_path[0..], "salvage-bound-destination.zova");
    try zova.createObjectStore(object_store_path);
    try zova.createVectorStore(vector_store_path);
    try zova.createGraphStore(graph_store_path);
    const object_id = blk: {
        var source = try zova.Database.create(source_path);
        defer source.deinit();
        try source.bindObjectStore(object_store_path);
        try source.bindVectorStore(vector_store_path);
        try source.bindGraphStore(graph_store_path);
        const id = try source.putObject("bound object bytes");
        try source.putObjectChunk(zova.objectChunkId("loose bound chunk"), "loose bound chunk");
        try source.createVectorCollection("docs", .{ .dimensions = 2, .metric = .l2 });
        try source.putVector("docs", "a", .{ .f32 = &.{ 1, 2 } });
        try source.createGraph("app");
        try source.putGraphNode(.{ .graph_name = "app", .node_id = "doc:a", .kind = "doc", .target_type = .vector, .target_namespace = "docs", .target_ref = "a" });
        try source.putGraphNode(.{ .graph_name = "app", .node_id = "note:1", .kind = "note", .target_type = .external, .target_ref = "note:1" });
        try source.putGraphEdge(.{ .graph_name = "app", .from_node_id = "note:1", .edge_type = "about", .to_node_id = "doc:a" });
        break :blk id;
    };

    var result = try runCli(&.{ "zova", "salvage", "--json", source_path, dest_path });
    defer result.deinit();
    try expectCliCode(&result, 0);
    var parsed = try parseJson(result.stdout);
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(root, "copied", "objects"));
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(root, "copied", "vectors"));
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(root, "copied", "graph_nodes"));
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(root, "copied", "graph_edges"));

    var destination = try zova.Database.open(dest_path);
    defer destination.deinit();
    try std.testing.expect(try destination.hasObject(object_id));
    try std.testing.expect(try destination.hasObjectChunk(zova.objectChunkId("loose bound chunk")));
    try std.testing.expect(try destination.hasVector("docs", "a"));
    try std.testing.expect(try destination.hasGraphEdge("app", "note:1", "about", "doc:a"));
}

/// Files of a set whose stores all have names other than `default`.
const NamedStoreSet = struct {
    buffers: [6][std.fs.max_path_bytes]u8 = undefined,
    source: [:0]u8 = undefined,
    /// Object stores `docs` and `media`, vector stores `images` and
    /// `text`, graph store `kg`.
    stores: [5][:0]u8 = undefined,
    media_object: zova.ObjectId = undefined,

    const kinds = [_]zova.StoreKind{ .object, .object, .vector, .vector, .graph };
    const names = [_][]const u8{ "docs", "media", "images", "text", "kg" };

    /// One object in each object store and a loose chunk in `media`, one
    /// vector in each vector store, and in `kg` two nodes, pointing at the
    /// `media` object and the `text` vector, joined by an edge.
    fn create(self: *NamedStoreSet, dir: []const u8, stem: []const u8) !void {
        var name_buffer: [64]u8 = undefined;
        self.source = try testingDbPath(&self.buffers[0], dir, try std.fmt.bufPrint(&name_buffer, "{s}.zova", .{stem}));
        for (kinds, names, &self.stores, 1..) |kind, name, *path, index| {
            path.* = try testingDbPath(&self.buffers[index], dir, try std.fmt.bufPrint(&name_buffer, "{s}-{s}.zova", .{ stem, name }));
            switch (kind) {
                .object => try zova.createObjectStore(path.*),
                .vector => try zova.createVectorStore(path.*),
                .graph => try zova.createGraphStore(path.*),
            }
        }
        var db = try zova.Database.create(self.source);
        defer db.deinit();
        for (kinds, names, self.stores) |kind, name, path| try db.bindNamedStore(kind, name, path);

        const docs = try (try db.storeView(.object, "docs")).objects();
        const media = try (try db.storeView(.object, "media")).objects();
        _ = try docs.putObject("docs object bytes");
        self.media_object = try media.putObject("media object bytes");
        try media.putObjectChunk(zova.objectChunkId("media loose chunk"), "media loose chunk");

        const images = try (try db.storeView(.vector, "images")).vectors();
        const text = try (try db.storeView(.vector, "text")).vectors();
        try images.createVectorCollection("pics", .{ .dimensions = 2, .metric = .l2 });
        try images.putVector("pics", "p1", .{ .f32 = &.{ 1, 2 } });
        try text.createVectorCollection("words", .{ .dimensions = 2, .metric = .l2 });
        try text.putVector("words", "w1", .{ .f32 = &.{ 3, 4 } });

        const kg = try (try db.storeView(.graph, "kg")).graphs();
        try kg.createGraph("app");
        const media_hex = std.fmt.bytesToHex(self.media_object, .lower);
        try kg.putGraphNode(.{ .graph_name = "app", .node_id = "media:1", .kind = "media", .target_type = .object, .target_ref = &media_hex });
        try kg.putGraphNode(.{ .graph_name = "app", .node_id = "word:1", .kind = "word", .target_type = .vector, .target_namespace = "words", .target_ref = "w1" });
        try kg.putGraphEdge(.{ .graph_name = "app", .from_node_id = "word:1", .edge_type = "about", .to_node_id = "media:1" });
    }
};

test "cli check and doctor cover thirty bound stores" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [31][std.fs.max_path_bytes]u8 = undefined;
    var name_buffers: [30][8]u8 = undefined;
    var file_buffer: [32]u8 = undefined;
    const kinds = [_]zova.StoreKind{ .object, .vector, .graph };
    const source = try testingDbPath(&buffers[0], tmp.sub_path[0..], "thirty.zova");
    {
        var db = try zova.Database.create(source);
        defer db.deinit();
        // Ten stores of each kind, each holding one object, vector or graph.
        for (0..30) |i| {
            const name = try std.fmt.bufPrint(&name_buffers[i], "s{d}", .{i});
            const path = try testingDbPath(&buffers[i + 1], tmp.sub_path[0..], try std.fmt.bufPrint(&file_buffer, "thirty-{s}.zova", .{name}));
            switch (kinds[i % 3]) {
                .object => try zova.createObjectStore(path),
                .vector => try zova.createVectorStore(path),
                .graph => try zova.createGraphStore(path),
            }
            try db.bindNamedStore(kinds[i % 3], name, path);
            const view = try db.storeView(kinds[i % 3], name);
            switch (kinds[i % 3]) {
                .object => _ = try (try view.objects()).putObject(name),
                .vector => {
                    const vectors = try view.vectors();
                    try vectors.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
                    try vectors.putVector("c", name, .{ .f32 = &.{ 1, 2 } });
                },
                .graph => try (try view.graphs()).createGraph(name),
            }
        }
    }

    var check = try runCli(&.{ "zova", "check", "--json", "--deep", source });
    defer check.deinit();
    try expectCliCode(&check, 0);
    var check_json = try parseJson(check.stdout);
    defer check_json.deinit();
    try std.testing.expectEqual(@as(i64, 10), try jsonObjectInt(check_json.value.object, "checked", "objects"));
    try std.testing.expectEqual(@as(i64, 10), try jsonObjectInt(check_json.value.object, "checked", "vectors"));
    try std.testing.expectEqual(@as(i64, 10), try jsonObjectInt(check_json.value.object, "checked", "graphs"));

    var doctor = try runCli(&.{ "zova", "doctor", "--json", source });
    defer doctor.deinit();
    try expectCliCode(&doctor, 0);
}

test "cli check, doctor, info, stats and salvage cover every named store" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: NamedStoreSet = .{};
    try set.create(tmp.sub_path[0..], "named-diag");

    var check = try runCli(&.{ "zova", "check", "--json", "--deep", set.source });
    defer check.deinit();
    try expectCliCode(&check, 0);
    var check_json = try parseJson(check.stdout);
    defer check_json.deinit();
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(check_json.value.object, "checked", "objects"));
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(check_json.value.object, "checked", "loose_chunks"));
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(check_json.value.object, "checked", "vectors"));
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(check_json.value.object, "checked", "graphs"));
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(check_json.value.object, "checked", "graph_nodes"));
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(check_json.value.object, "checked", "graph_edges"));

    var doctor = try runCli(&.{ "zova", "doctor", "--json", set.source });
    defer doctor.deinit();
    try expectCliCode(&doctor, 0);

    var info = try runCli(&.{ "zova", "info", "--json", set.source });
    defer info.deinit();
    try expectCliCode(&info, 0);
    var info_json = try parseJson(info.stdout);
    defer info_json.deinit();
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(info_json.value.object, "objects", "count"));
    try std.testing.expectEqual(@as(i64, 3), try jsonObjectInt(info_json.value.object, "chunks", "count"));
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(info_json.value.object, "chunks", "loose_count"));
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(info_json.value.object, "vectors", "collections"));
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(info_json.value.object, "vectors", "rows"));

    var stats = try runCli(&.{ "zova", "stats", "--json", set.source });
    defer stats.deinit();
    try expectCliCode(&stats, 0);
    var stats_json = try parseJson(stats.stdout);
    defer stats_json.deinit();
    const collections = stats_json.value.object.get("vector_collections").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), collections.len);
    try expectJsonString(collections[0].object, "store", "images");
    try expectJsonString(collections[0].object, "name", "pics");
    try expectJsonString(collections[1].object, "store", "text");
    try expectJsonString(collections[1].object, "name", "words");
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(stats_json.value.object, "objects", "count"));

    var destination_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const destination_path = try testingDbPath(&destination_buffer, tmp.sub_path[0..], "named-diag-salvaged.zova");
    var salvage = try runCli(&.{ "zova", "salvage", "--json", set.source, destination_path });
    defer salvage.deinit();
    try expectCliCode(&salvage, 0);
    var salvage_json = try parseJson(salvage.stdout);
    defer salvage_json.deinit();
    const root = salvage_json.value.object;
    try expectJsonBool(root, "destination_verified", true);
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(root, "copied", "objects"));
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(root, "copied", "loose_chunks"));
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(root, "copied", "vectors"));
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(root, "copied", "graph_nodes"));
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(root, "copied", "graph_edges"));

    // Each store is salvaged into its own file, bound under its name.
    const stem = destination_path[0 .. destination_path.len - ".zova".len];
    for ([_][]const u8{ "objects.docs", "objects.media", "vectors.images", "vectors.text", "graphs.kg" }) |suffix| {
        var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const store_path = try std.fmt.bufPrintSentinel(&store_buffer, "{s}.{s}.zova", .{ stem, suffix }, 0);
        try std.testing.expect(std.c.access(store_path.ptr, 0) == 0);
    }
    var destination = try zova.Database.open(destination_path);
    defer destination.deinit();
    const media = try (try destination.storeView(.object, "media")).objects();
    try std.testing.expect(try media.hasObject(set.media_object));
    try std.testing.expect(try media.hasObjectChunk(zova.objectChunkId("media loose chunk")));
    try std.testing.expect(!try (try (try destination.storeView(.object, "docs")).objects()).hasObject(set.media_object));
    try std.testing.expect(try (try (try destination.storeView(.vector, "images")).vectors()).hasVector("pics", "p1"));
    try std.testing.expect(try (try (try destination.storeView(.vector, "text")).vectors()).hasVector("words", "w1"));
    try std.testing.expect(try (try (try destination.storeView(.graph, "kg")).graphs()).hasGraphEdge("app", "word:1", "about", "media:1"));
}

test "cli check, doctor and salvage find damage in a named store and name it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: NamedStoreSet = .{};
    try set.create(tmp.sub_path[0..], "named-damage");
    try changeStoreFile(set.source, set.stores[1], "delete from _zova_chunks");

    var check = try runCli(&.{ "zova", "check", "--json", "--deep", set.source });
    defer check.deinit();
    try expectCliCode(&check, 4);
    var check_json = try parseJson(check.stderr);
    defer check_json.deinit();
    var media_issues: usize = 0;
    for (check_json.value.object.get("issues").?.array.items) |issue| {
        const store = issue.object.get("store") orelse continue;
        if (std.mem.eql(u8, store.string, "media")) media_issues += 1;
        try std.testing.expect(!std.mem.eql(u8, store.string, "docs"));
    }
    try std.testing.expect(media_issues != 0);

    var doctor = try runCli(&.{ "zova", "doctor", set.source });
    defer doctor.deinit();
    try std.testing.expect(doctor.code != 0);
    try expectContains(doctor.stderr, "store=media");

    var destination_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const destination_path = try testingDbPath(&destination_buffer, tmp.sub_path[0..], "named-damage-salvaged.zova");
    var salvage = try runCli(&.{ "zova", "salvage", "--json", set.source, destination_path });
    defer salvage.deinit();
    try expectCliCode(&salvage, 0);
    var salvage_json = try parseJson(salvage.stdout);
    defer salvage_json.deinit();
    const root = salvage_json.value.object;
    try expectJsonBool(root, "destination_verified", true);
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(root, "copied", "objects"));
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(root, "copied", "vectors"));
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(root, "copied", "graph_nodes"));

    var destination = try zova.Database.open(destination_path);
    defer destination.deinit();
    try std.testing.expect(!try (try (try destination.storeView(.object, "media")).objects()).hasObject(set.media_object));
}

test "cli salvage copies what is readable from a set whose store file is damaged and was changed after the last close (#631)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: NamedStoreSet = .{};
    try set.create(tmp.sub_path[0..], "changed-damage");
    {
        var media = try zova.sqlite.Database.openWithFlags(set.stores[1], .read_write);
        defer media.deinit();
        try media.exec("delete from _zova_chunks");
    }
    // Only the store has another time now, so no command opens the set.
    {
        const io = defaultIo();
        const media = try std.Io.Dir.cwd().openFile(io, set.stores[1], .{ .mode = .read_write });
        defer media.close(io);
        try media.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(1_000_000_000) } });
    }
    const main_before = try fileSha256(set.source);
    const media_before = try fileSha256(set.stores[1]);

    for ([_][]const []const u8{
        &.{ "zova", "check", "--json", "--deep", set.source },
        &.{ "zova", "doctor", "--json", set.source },
    }) |args| {
        var refused = try runCli(args);
        defer refused.deinit();
        try expectCliCode(&refused, 3);
        try expectContains(refused.stderr, "CommitSetNeedsRepair");
    }

    var destination_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const destination_path = try testingDbPath(&destination_buffer, tmp.sub_path[0..], "changed-damage-salvaged.zova");
    var salvage = try runCli(&.{ "zova", "salvage", "--json", set.source, destination_path });
    defer salvage.deinit();
    try expectCliCode(&salvage, 0);
    var salvage_json = try parseJson(salvage.stdout);
    defer salvage_json.deinit();
    const root = salvage_json.value.object;
    try expectJsonBool(root, "destination_verified", true);
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(root, "copied", "objects"));
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(root, "copied", "vectors"));
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(root, "copied", "graph_nodes"));

    // The source is as it was, and the copy opens without the damaged object.
    try std.testing.expectEqual(main_before, try fileSha256(set.source));
    try std.testing.expectEqual(media_before, try fileSha256(set.stores[1]));
    var destination = try zova.Database.open(destination_path);
    defer destination.deinit();
    try std.testing.expect(!try (try (try destination.storeView(.object, "media")).objects()).hasObject(set.media_object));
}

test "cli salvage copies valid graph data and skips invalid graph targets" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "salvage-graph-source.zova");
    try createHealthyDatabase(source_path);

    {
        var source = try zova.Database.open(source_path);
        defer source.deinit();
        try source.createGraph("app");
        try source.putGraphNode(.{ .graph_name = "app", .node_id = "message:1", .kind = "message", .target_type = .record, .target_ref = "notes:1" });
        try source.putGraphNode(.{ .graph_name = "app", .node_id = "object:missing", .kind = "attachment", .target_type = .object, .target_ref = "0000000000000000000000000000000000000000000000000000000000000000" });
        try source.putGraphEdge(.{ .graph_name = "app", .from_node_id = "message:1", .edge_type = "has_attachment", .to_node_id = "object:missing" });
    }

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try testingDbPath(&dest_buffer, tmp.sub_path[0..], "salvage-graph-destination.zova");

    var result = try runCli(&.{ "zova", "salvage", "--json", source_path, dest_path });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.code);
    var parsed = try parseJson(result.stdout);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonString(root, "status", "ok");
    try expectJsonBool(root, "destination_verified", true);
    try std.testing.expect((try jsonObjectInt(root, "issue_counts", "graph")) > 0);
    try std.testing.expect((try jsonObjectInt(root, "copied", "graphs")) > 0);
    try std.testing.expect((try jsonObjectInt(root, "copied", "graph_nodes")) > 0);

    var deep = try runCli(&.{ "zova", "check", "--deep", dest_path });
    defer deep.deinit();
    try std.testing.expectEqual(@as(u8, 0), deep.code);

    var destination = try zova.Database.open(dest_path);
    defer destination.deinit();
    try std.testing.expect(try destination.hasGraph("app"));
    try std.testing.expect(try destination.hasGraphNode("app", "message:1"));
    try std.testing.expect(!try destination.hasGraphNode("app", "object:missing"));
    try std.testing.expect(!try destination.hasGraphEdge("app", "message:1", "has_attachment", "object:missing"));
}

test "cli check and doctor take a loose chunk of the streaming profile (#718)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "large-chunk.zova");
    const large = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(large);
    var random = std.Random.DefaultPrng.init(718);
    random.random().bytes(large);
    {
        var db = try zova.Database.create(path);
        defer db.deinit();
        try db.putObjectChunkWithOptions(zova.objectChunkId(large), large, .{ .profile = .streaming });
    }
    for ([_][]const []const u8{ &.{ "zova", "check", "--deep", path }, &.{ "zova", "doctor", path } }) |args| {
        var checked = try runCli(args);
        defer checked.deinit();
        try expectCliCode(&checked, 0);
    }
}

test "cli salvage names what it could not copy without printing values (#712)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "salvage-row-skip-source.zova");
    try createHealthyDatabase(source_path);

    {
        var db = try zova.Database.open(source_path);
        defer db.deinit();
        try db.exec(
            \\create table codes(k text unique, v);
            \\insert into codes values ('a', 'kept'), ('A', 'secret-row-value'), ('b', 'kept');
            \\create table loose(k);
            \\insert into loose values (1), (1);
            \\create index loose_k on loose(k);
            \\pragma foreign_keys = off;
            \\create table parents(id integer primary key);
            \\create table children(p references parents(id));
            \\insert into children values (1), (2), (null);
            \\create table badges(owner references owners(name));
            \\create table owners(name);
            \\insert into badges values ('nobody');
        );
    }
    {
        // What only another program can have written: a collation that makes
        // two unique keys equal, equal keys in a unique index, and a virtual
        // table whose module the CLI does not have.
        var raw = try zova.sqlite.Database.open(source_path);
        defer raw.deinit();
        const version = try countRawRows(&raw, "pragma schema_version");
        try raw.exec(
            \\pragma writable_schema = 1;
            \\update sqlite_schema set sql = 'CREATE TABLE codes(k text collate nocase unique on conflict replace, v)' where name = 'codes';
            \\insert into sqlite_schema values ('table', 'app "only', 'app "only', 0, 'CREATE VIRTUAL TABLE "app ""only" using app_module(x)');
            \\update sqlite_schema set sql = 'CREATE UNIQUE INDEX loose_k on loose(k)' where name = 'loose_k';
            \\pragma writable_schema = 0;
        );
        var sql_buffer: [64]u8 = undefined;
        try raw.exec(try std.fmt.bufPrintSentinel(&sql_buffer, "pragma schema_version = {d}", .{version + 1}, 0));
    }

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try testingDbPath(&dest_buffer, tmp.sub_path[0..], "salvage-row-skip-destination.zova");

    var result = try runCli(&.{ "zova", "salvage", "--json", source_path, dest_path });
    defer result.deinit();
    errdefer std.debug.print("{s}{s}\n", .{ result.stdout, result.stderr });
    try expectCliCode(&result, 0);
    var parsed = try parseJson(result.stdout);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonString(root, "status", "ok");
    try expectJsonBool(root, "destination_verified", true);
    try expectJsonString(root, "recoverability", "partially_recoverable");
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(root, "skipped", "user_tables"));
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(root, "skipped", "user_rows"));
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(root, "skipped", "user_schema_objects"));
    try expectContains(result.stdout,
        \\  "lost_user_sql": [
        \\    { "type": "table", "name": "codes", "store": null, "rows": 1 },
        \\    { "type": "table", "name": "app \"only", "store": null, "rows": null },
        \\    { "type": "index", "name": "loose_k", "store": null, "rows": null }
        \\  ],
        \\  "foreign_key_violations": [
        \\    { "type": "table", "name": "badges", "store": null, "violations": null },
        \\    { "type": "table", "name": "children", "store": null, "violations": 2 }
        \\  ],
        \\  "unfinished_indexes": [],
    );
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "secret-row-value") == null);

    var copy = try zova.Database.open(dest_path);
    defer copy.deinit();
    var kept = try copy.prepare("select (select group_concat(rowid) from codes), (select count(*) from loose), (select count(*) from children)");
    defer kept.deinit();
    try std.testing.expectEqual(zova.sqlite.Step.row, try kept.step());
    try std.testing.expectEqualStrings("1,3", kept.columnText(0));
    try std.testing.expectEqual(@as(i64, 2), kept.columnInt64(1));
    try std.testing.expectEqual(@as(i64, 3), kept.columnInt64(2));
}

test "cli salvage refuses a damaged FTS5 or R-Tree table, whose index it would copy (#712)" {
    const Case = struct { damage: [:0]const u8, healthy: bool = false };
    for ([_]Case{
        .{ .damage = "delete from found_data where id = (select max(id) from found_data)" },
        .{ .damage = "delete from found_docsize where id = 4" },
        .{ .damage = "delete from found_content where id = 4" },
        .{ .damage = "delete from bare_data where id = (select max(id) from bare_data)" },
        .{ .damage = "delete from linked_data where id = (select max(id) from linked_data)" },
        .{ .damage = "update boxes_node set data = zeroblob(length(data)) where nodeno = (select max(nodeno) from boxes_node)" },
        .{ .damage = "delete from boxes_rowid where rowid = 5" },
        // An index of another table's text may be older than the text.
        .{ .damage = "delete from texts where id = 4", .healthy = true },
    }) |case| {
        errdefer std.debug.print("#712: {s}\n", .{case.damage});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
        const source_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "source.zova");
        const dest_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "copy.zova");
        {
            var db = try zova.Database.create(source_path);
            defer db.deinit();
            try db.exec(
                \\create virtual table found using fts5(body);
                \\create virtual table bare using fts5(body, content = '');
                \\create table texts(id integer primary key, body);
                \\create virtual table linked using fts5(body, content = 'texts', content_rowid = 'id');
                \\create virtual table boxes using rtree(id, x0, x1);
                \\with recursive n(i) as (select 1 union all select i + 1 from n where i < 400)
                \\insert into texts select i, printf('word%d x%d y%d', i, i * 7, i * 11) from n;
                \\insert into found(rowid, body) select id, body from texts;
                \\insert into bare(rowid, body) select id, body from texts;
                \\insert into linked(rowid, body) select id, body from texts;
                \\insert into boxes select id, id, id + 1 from texts;
            );
        }
        {
            var raw = try zova.sqlite.Database.open(source_path);
            defer raw.deinit();
            try raw.exec(case.damage);
        }
        var result = try runCli(&.{ "zova", "salvage", source_path, dest_path });
        defer result.deinit();
        errdefer std.debug.print("{s}{s}\n", .{ result.stdout, result.stderr });
        if (case.healthy) {
            try expectCliCode(&result, 0);
            try expectContains(result.stdout, "\nrecoverability: recoverable\n");
            continue;
        }
        try expectCliCode(&result, 4);
        try expectContains(result.stderr, "sqlite_quick_check");
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, dest_path, .{}));
    }
}

test "cli salvage rejects invalid destinations without overwrite" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "salvage-policy-source.zova");
    try createHealthyDatabase(source_path);

    var existing_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const existing_path = try testingDbPath(&existing_buffer, tmp.sub_path[0..], "salvage-existing.zova");
    try createHealthyDatabase(existing_path);

    var existing = try runCli(&.{ "zova", "salvage", source_path, existing_path });
    defer existing.deinit();
    try std.testing.expectEqual(@as(u8, 4), existing.code);
    try expectContains(existing.stderr, "salvage failed");

    var invalid_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const invalid_path = try testingDbPath(&invalid_buffer, tmp.sub_path[0..], "salvage-destination.db");
    var invalid = try runCli(&.{ "zova", "salvage", source_path, invalid_path });
    defer invalid.deinit();
    try std.testing.expectEqual(@as(u8, 2), invalid.code);
    try expectContains(invalid.stderr, "destination");
}

test "cli salvage skips corrupt objects and preserves readable sql and vectors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "salvage-corrupt-source.zova");
    try createHealthyDatabase(source_path);
    try addRichUserSqlFixture(source_path);

    {
        var raw = try zova.sqlite.Database.open(source_path);
        defer raw.deinit();
        try raw.exec("delete from _zova_chunks");
    }

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try testingDbPath(&dest_buffer, tmp.sub_path[0..], "salvage-corrupt-destination.zova");

    var result = try runCli(&.{ "zova", "salvage", "--json", "--limit", "1", source_path, dest_path });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.code);
    var parsed = try parseJson(result.stdout);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonString(root, "status", "ok");
    try expectJsonString(root, "recoverability", "partially_recoverable");
    try expectJsonBool(root, "destination_verified", true);
    try std.testing.expect(try jsonObjectInt(root, "skipped", "objects") > 0);
    try std.testing.expect(try jsonObjectInt(root, "skipped", "chunks") > 0);
    try expectJsonBool(root, "issues_truncated", true);
    try expectJsonArrayLen(root, "issues", 1);

    var deep = try runCli(&.{ "zova", "check", "--deep", dest_path });
    defer deep.deinit();
    try std.testing.expectEqual(@as(u8, 0), deep.code);
    try expectRichUserSqlFixture(dest_path);

    var dest = try zova.Database.open(dest_path);
    defer dest.deinit();
    var results = try dest.searchVectors(std.testing.allocator, "docs", .{ .f32 = &.{ 7.25, 8.5 } }, 1);
    defer results.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), results.items.len);
    try std.testing.expectEqualStrings("doc-1", results.items[0].id);
}

test "cli salvage skips object hash mismatches and verifies destination" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "salvage-object-hash-source.zova");
    try createHealthyDatabase(source_path);

    {
        var raw = try zova.sqlite.Database.open(source_path);
        defer raw.deinit();
        const original_id = zova.objectId("hello object");
        const wrong_id = zova.objectId("not hello object");

        var update_object = try raw.prepare("update _zova_objects set object_id = ? where object_id = ?");
        defer update_object.deinit();
        try update_object.bindBlob(1, &wrong_id);
        try update_object.bindBlob(2, &original_id);
        try std.testing.expectEqual(zova.sqlite.Step.done, try update_object.step());

        var update_manifest = try raw.prepare("update _zova_object_chunks set object_id = ? where object_id = ?");
        defer update_manifest.deinit();
        try update_manifest.bindBlob(1, &wrong_id);
        try update_manifest.bindBlob(2, &original_id);
        try std.testing.expectEqual(zova.sqlite.Step.done, try update_manifest.step());
    }

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try testingDbPath(&dest_buffer, tmp.sub_path[0..], "salvage-object-hash-destination.zova");

    var result = try runCli(&.{ "zova", "salvage", "--json", source_path, dest_path });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.code);
    var parsed = try parseJson(result.stdout);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonString(root, "status", "ok");
    try expectJsonString(root, "recoverability", "partially_recoverable");
    try expectJsonBool(root, "destination_verified", true);
    try std.testing.expect((try jsonObjectInt(root, "issue_counts", "object")) > 0);
    try std.testing.expect((try jsonObjectInt(root, "skipped", "objects")) > 0);

    var deep = try runCli(&.{ "zova", "check", "--deep", dest_path });
    defer deep.deinit();
    try std.testing.expectEqual(@as(u8, 0), deep.code);
}

test "cli salvage skips corrupt loose chunks and keeps valid data" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "salvage-loose-source.zova");
    try createHealthyDatabase(source_path);

    {
        var raw = try zova.sqlite.Database.open(source_path);
        defer raw.deinit();
        const loose_hash = zova.objectChunkId("hidden chunk bytes");
        var corrupt_loose = try raw.prepare("update _zova_chunks set data = x'626164', size_bytes = 3 where chunk_hash = ?");
        defer corrupt_loose.deinit();
        try corrupt_loose.bindBlob(1, &loose_hash);
        try std.testing.expectEqual(zova.sqlite.Step.done, try corrupt_loose.step());
    }

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try testingDbPath(&dest_buffer, tmp.sub_path[0..], "salvage-loose-destination.zova");

    var result = try runCli(&.{ "zova", "salvage", "--json", source_path, dest_path });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.code);
    var parsed = try parseJson(result.stdout);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonString(root, "status", "ok");
    try expectJsonBool(root, "destination_verified", true);
    try std.testing.expect((try jsonObjectInt(root, "issue_counts", "chunk")) > 0);
    try std.testing.expect((try jsonObjectInt(root, "skipped", "chunks")) > 0);

    var deep = try runCli(&.{ "zova", "check", "--deep", dest_path });
    defer deep.deinit();
    try std.testing.expectEqual(@as(u8, 0), deep.code);

    var source_deep = try runCli(&.{ "zova", "check", "--deep", source_path });
    defer source_deep.deinit();
    try std.testing.expectEqual(@as(u8, 4), source_deep.code);

    var dest = try zova.Database.open(dest_path);
    defer dest.deinit();
    try std.testing.expectError(error.ObjectChunkNotFound, dest.getObjectChunk(std.testing.allocator, zova.objectChunkId("hidden chunk bytes")));
    var object = try dest.getObject(std.testing.allocator, zova.objectId("hello object"));
    defer object.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("hello object", object.bytes);
}

test "cli salvage skips cosine zero stored vectors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "salvage-cosine-source.zova");
    try createHealthyDatabase(source_path);

    {
        var db = try zova.Database.open(source_path);
        defer db.deinit();
        try db.createVectorCollection("cosines", .{ .dimensions = 2, .metric = .cosine });
        try db.putVector("cosines", "valid", .{ .f32 = &.{ 1.0, 0.0 } });
    }
    {
        var raw = try zova.Database.open(source_path);
        defer raw.deinit();
        try raw.exec("insert into _zova_vectors (collection_key, vector_id, \"values\", norm_squared) values ((select collection_key from _zova_vector_collections where name='cosines'), 'zero', x'0000000000000000', 0)");
    }

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try testingDbPath(&dest_buffer, tmp.sub_path[0..], "salvage-cosine-destination.zova");

    var result = try runCli(&.{ "zova", "salvage", "--json", source_path, dest_path });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.code);
    var parsed = try parseJson(result.stdout);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonString(root, "status", "ok");
    try expectJsonBool(root, "destination_verified", true);
    try std.testing.expect((try jsonObjectInt(root, "issue_counts", "vector")) > 0);
    try std.testing.expect((try jsonObjectInt(root, "skipped", "vectors")) > 0);

    var dest = try zova.Database.open(dest_path);
    defer dest.deinit();
    try std.testing.expect(try dest.hasVector("cosines", "valid"));
    try std.testing.expect(!try dest.hasVector("cosines", "zero"));
    var results = try dest.searchVectors(std.testing.allocator, "cosines", .{ .f32 = &.{ 1.0, 0.0 } }, 5);
    defer results.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), results.items.len);
    try std.testing.expectEqualStrings("valid", results.items[0].id);
}

test "cli check reports healthy converted database" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var sqlite_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const sqlite_path = try testingDbPath(&sqlite_path_buffer, tmp.sub_path[0..], "source.db");
    {
        var raw = try zova.sqlite.Database.open(sqlite_path);
        defer raw.deinit();
        try raw.exec(
            \\create table notes (id integer primary key, body text not null);
            \\insert into notes (body) values ('kept as sql');
        );
    }

    var zova_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const zova_path = try testingDbPath(&zova_path_buffer, tmp.sub_path[0..], "converted.zova");
    try zova.convertSqliteToZova(sqlite_path, zova_path);

    {
        var db = try zova.Database.open(zova_path);
        defer db.deinit();
        _ = try db.putObject("converted object");
        try db.createVectorCollection("converted", .{ .dimensions = 2, .metric = .l2 });
        try db.putVector("converted", "note-1", .{ .f32 = &.{ 3.0, 4.0 } });
    }

    var info = try runCli(&.{ "zova", "info", zova_path });
    defer info.deinit();
    try std.testing.expectEqual(@as(u8, 0), info.code);
    try expectContains(info.stdout, "user_tables: 1");

    var check = try runCli(&.{ "zova", "check", "--deep", zova_path });
    defer check.deinit();
    try std.testing.expectEqual(@as(u8, 0), check.code);
    try expectContains(check.stdout, "deep_check: ok");

    var stats = try runCli(&.{ "zova", "stats", "--json", zova_path });
    defer stats.deinit();
    try std.testing.expectEqual(@as(u8, 0), stats.code);
    var stats_json = try parseJson(stats.stdout);
    defer stats_json.deinit();
    const stats_root = stats_json.value.object;
    try expectJsonObjectHasInt(stats_root, "tables", "user");
    try expectJsonObjectHasInt(stats_root, "objects", "count");
    try expectJsonObjectHasInt(stats_root, "vectors", "rows");
}

test "cli open failures return exit code 3" {
    var result = try runCli(&.{ "zova", "info", "missing.zova" });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 3), result.code);
    try expectContains(result.stderr, "open failed");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const sqlite_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "plain.db");
    {
        var raw = try zova.sqlite.Database.open(sqlite_path);
        defer raw.deinit();
        try raw.exec("create table plain (id integer primary key)");
    }

    var non_zova = try runCli(&.{ "zova", "info", sqlite_path });
    defer non_zova.deinit();
    try std.testing.expectEqual(@as(u8, 3), non_zova.code);
    try expectContains(non_zova.stderr, "open failed");

    var missing_doctor = try runCli(&.{ "zova", "doctor", "missing.zova" });
    defer missing_doctor.deinit();
    try std.testing.expectEqual(@as(u8, 3), missing_doctor.code);
    try expectContains(missing_doctor.stderr, "open failed");

    var non_zova_doctor = try runCli(&.{ "zova", "doctor", "--json", sqlite_path });
    defer non_zova_doctor.deinit();
    try std.testing.expectEqual(@as(u8, 3), non_zova_doctor.code);
    var doctor_json = try parseJson(non_zova_doctor.stderr);
    defer doctor_json.deinit();
    try expectJsonString(doctor_json.value.object, "command", "doctor");
    try std.testing.expect(doctor_json.value.object.get("issue_count") == null);

    var missing_salvage = try runCli(&.{ "zova", "salvage", "--dry-run", "missing.zova" });
    defer missing_salvage.deinit();
    try std.testing.expectEqual(@as(u8, 3), missing_salvage.code);
    try expectContains(missing_salvage.stderr, "open failed");

    var non_zova_salvage = try runCli(&.{ "zova", "salvage", "--dry-run", "--json", sqlite_path });
    defer non_zova_salvage.deinit();
    try std.testing.expectEqual(@as(u8, 3), non_zova_salvage.code);
    var salvage_json = try parseJson(non_zova_salvage.stderr);
    defer salvage_json.deinit();
    try expectJsonString(salvage_json.value.object, "command", "salvage");

    var text_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const text_path = try testingDbPath(&text_path_buffer, tmp.sub_path[0..], "not-sqlite.zova");
    const io = std.Io.Threaded.global_single_threaded.io();
    try tmp.dir.writeFile(io, .{ .sub_path = "not-sqlite.zova", .data = "not sqlite" });
    var non_sqlite_doctor = try runCli(&.{ "zova", "doctor", "--json", text_path });
    defer non_sqlite_doctor.deinit();
    try std.testing.expectEqual(@as(u8, 3), non_sqlite_doctor.code);
    var non_sqlite_doctor_json = try parseJson(non_sqlite_doctor.stderr);
    defer non_sqlite_doctor_json.deinit();
    try expectJsonString(non_sqlite_doctor_json.value.object, "command", "doctor");
    try std.testing.expect(non_sqlite_doctor_json.value.object.get("issue_count") == null);

    var non_sqlite_salvage = try runCli(&.{ "zova", "salvage", "--dry-run", "--json", text_path });
    defer non_sqlite_salvage.deinit();
    try std.testing.expectEqual(@as(u8, 3), non_sqlite_salvage.code);
    var non_sqlite_salvage_json = try parseJson(non_sqlite_salvage.stderr);
    defer non_sqlite_salvage_json.deinit();
    try expectJsonString(non_sqlite_salvage_json.value.object, "command", "salvage");
    try std.testing.expect(non_sqlite_salvage_json.value.object.get("issue_count") == null);
}

test "cli json mode preserves open and corruption exit codes" {
    var missing = try runCli(&.{ "zova", "info", "--json", "missing.zova" });
    defer missing.deinit();
    try std.testing.expectEqual(@as(u8, 3), missing.code);
    var missing_json = try parseJson(missing.stderr);
    defer missing_json.deinit();
    const missing_root = missing_json.value.object;
    try expectJsonInt(missing_root, "cli_json_version", 1);
    try expectJsonString(missing_root, "status", "error");
    try expectJsonString(missing_root, "command", "info");
    try std.testing.expect(missing_root.get("error") != null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "json-corrupt.zova");
    try createHealthyDatabase(db_path);

    {
        var db = try zova.Database.open(db_path);
        defer db.deinit();
        try db.exec("pragma foreign_keys = off");
        try db.exec("delete from _zova_chunks");
    }

    var corrupt = try runCli(&.{ "zova", "check", "--json", "--deep", db_path });
    defer corrupt.deinit();
    try std.testing.expectEqual(@as(u8, 4), corrupt.code);
    var corrupt_json = try parseJson(corrupt.stderr);
    defer corrupt_json.deinit();
    const corrupt_root = corrupt_json.value.object;
    try expectJsonInt(corrupt_root, "cli_json_version", 1);
    try expectJsonString(corrupt_root, "status", "error");
    try expectJsonString(corrupt_root, "command", "check");
    try expectJsonObjectHasInt(corrupt_root, "issue_counts", "object");
    try expectJsonArray(corrupt_root, "issues");
}

test "cli json flag usage errors return exit code 2" {
    var unknown_info = try runCli(&.{ "zova", "info", "--wat", "x.zova" });
    defer unknown_info.deinit();
    try std.testing.expectEqual(@as(u8, 2), unknown_info.code);

    var duplicate_info = try runCli(&.{ "zova", "info", "--json", "--json", "x.zova" });
    defer duplicate_info.deinit();
    try std.testing.expectEqual(@as(u8, 2), duplicate_info.code);

    var duplicate_check = try runCli(&.{ "zova", "check", "--json", "--json", "x.zova" });
    defer duplicate_check.deinit();
    try std.testing.expectEqual(@as(u8, 2), duplicate_check.code);

    var extra = try runCli(&.{ "zova", "check", "--json", "x.zova", "extra" });
    defer extra.deinit();
    try std.testing.expectEqual(@as(u8, 2), extra.code);

    const doctor_usage_cases = [_][]const []const u8{
        &.{ "zova", "doctor", "--json", "--json", "x.zova" },
        &.{ "zova", "doctor", "--limit", "--json", "x.zova" },
        &.{ "zova", "doctor", "--limit", "101", "x.zova" },
        &.{ "zova", "doctor", "--wat", "x.zova" },
        &.{ "zova", "doctor", "x.zova", "extra" },
        &.{ "zova", "doctor" },
    };
    for (doctor_usage_cases) |args| {
        var doctor_usage = try runCli(args);
        defer doctor_usage.deinit();
        try std.testing.expectEqual(@as(u8, 2), doctor_usage.code);
    }

    const salvage_usage_cases = [_][]const []const u8{
        &.{ "zova", "salvage", "x.zova" },
        &.{ "zova", "salvage", "--dry-run", "--dry-run", "x.zova" },
        &.{ "zova", "salvage", "--dry-run", "--json", "--json", "x.zova" },
        &.{ "zova", "salvage", "--dry-run", "--limit", "--json", "x.zova" },
        &.{ "zova", "salvage", "--dry-run", "--limit", "101", "x.zova" },
        &.{ "zova", "salvage", "--dry-run", "--wat", "x.zova" },
        &.{ "zova", "salvage", "--dry-run", "x.zova", "dest.zova" },
        &.{ "zova", "salvage", "--dry-run" },
    };
    for (salvage_usage_cases) |args| {
        var salvage_usage = try runCli(args);
        defer salvage_usage.deinit();
        try std.testing.expectEqual(@as(u8, 2), salvage_usage.code);
    }
}

test "cli deep check reports object corruption with exit code 4" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "corrupt.zova");
    try createHealthyDatabase(db_path);

    {
        var db = try zova.Database.open(db_path);
        defer db.deinit();
        try db.exec("pragma foreign_keys = off");
        try db.exec("delete from _zova_chunks");
    }

    var result = try runCli(&.{ "zova", "check", "--deep", db_path });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 4), result.code);
    try expectContains(result.stderr, "deep_check: failed");
    try expectContains(result.stderr, "issue_count:");
    try expectContains(result.stderr, "object_issues:");
}

test "cli deep check reports multiple structured issue categories" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "multiple-issues.zova");
    try createHealthyDatabase(db_path);

    {
        var raw = try zova.Database.open(db_path);
        defer raw.deinit();
        try raw.exec(
            \\update _zova_chunks
            \\set data = x'636f7272757074', size_bytes = 7
            \\where rowid = (select rowid from _zova_chunks limit 1);
            \\update _zova_vectors
            \\set "values" = x'0000c07f'
            \\where vector_id = 'doc-1';
        );
    }

    var result = try runCli(&.{ "zova", "check", "--json", "--deep", db_path });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 4), result.code);
    var parsed = try parseJson(result.stderr);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonString(root, "command", "check");
    try expectJsonString(root, "status", "error");
    try expectJsonObjectHasInt(root, "issue_counts", "chunk");
    try expectJsonObjectHasInt(root, "issue_counts", "vector");
    try expectJsonArray(root, "issues");
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "corrupt") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "doc-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "hidden chunk bytes") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stderr, "7.25") == null);
}

test "cli check fails invalid metadata and missing private schema" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var invalid_meta_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const invalid_meta_path = try testingDbPath(&invalid_meta_buffer, tmp.sub_path[0..], "invalid-meta.zova");
    try createHealthyDatabase(invalid_meta_path);
    {
        var raw = try zova.sqlite.Database.open(invalid_meta_path);
        defer raw.deinit();
        try raw.exec("update _zova_meta set value = 'wrong' where key = 'magic'");
    }

    var invalid_meta = try runCli(&.{ "zova", "check", invalid_meta_path });
    defer invalid_meta.deinit();
    try std.testing.expectEqual(@as(u8, 3), invalid_meta.code);
    try expectContains(invalid_meta.stderr, "open failed");

    var invalid_meta_doctor = try runCli(&.{ "zova", "doctor", "--json", invalid_meta_path });
    defer invalid_meta_doctor.deinit();
    try std.testing.expectEqual(@as(u8, 3), invalid_meta_doctor.code);
    var invalid_meta_doctor_json = try parseJson(invalid_meta_doctor.stderr);
    defer invalid_meta_doctor_json.deinit();
    try expectJsonString(invalid_meta_doctor_json.value.object, "command", "doctor");
    try std.testing.expect(invalid_meta_doctor_json.value.object.get("issue_count") == null);

    var invalid_meta_salvage = try runCli(&.{ "zova", "salvage", "--dry-run", "--json", invalid_meta_path });
    defer invalid_meta_salvage.deinit();
    try std.testing.expectEqual(@as(u8, 3), invalid_meta_salvage.code);
    var invalid_meta_salvage_json = try parseJson(invalid_meta_salvage.stderr);
    defer invalid_meta_salvage_json.deinit();
    try expectJsonString(invalid_meta_salvage_json.value.object, "command", "salvage");
    try std.testing.expect(invalid_meta_salvage_json.value.object.get("issue_count") == null);

    var unsupported_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const unsupported_path = try testingDbPath(&unsupported_buffer, tmp.sub_path[0..], "unsupported-format.zova");
    try createHealthyDatabase(unsupported_path);
    {
        var raw = try zova.sqlite.Database.open(unsupported_path);
        defer raw.deinit();
        try raw.exec("update _zova_meta set value = '999' where key = 'format_version'");
    }

    var unsupported_doctor = try runCli(&.{ "zova", "doctor", "--json", unsupported_path });
    defer unsupported_doctor.deinit();
    try std.testing.expectEqual(@as(u8, 3), unsupported_doctor.code);
    var unsupported_doctor_json = try parseJson(unsupported_doctor.stderr);
    defer unsupported_doctor_json.deinit();
    try expectJsonString(unsupported_doctor_json.value.object, "command", "doctor");
    try std.testing.expect(unsupported_doctor_json.value.object.get("issue_count") == null);

    var unsupported_salvage = try runCli(&.{ "zova", "salvage", "--dry-run", "--json", unsupported_path });
    defer unsupported_salvage.deinit();
    try std.testing.expectEqual(@as(u8, 3), unsupported_salvage.code);
    var unsupported_salvage_json = try parseJson(unsupported_salvage.stderr);
    defer unsupported_salvage_json.deinit();
    try expectJsonString(unsupported_salvage_json.value.object, "command", "salvage");
    try std.testing.expect(unsupported_salvage_json.value.object.get("issue_count") == null);

    var missing_schema_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const missing_schema_path = try testingDbPath(&missing_schema_buffer, tmp.sub_path[0..], "missing-schema.zova");
    try createHealthyDatabase(missing_schema_path);
    {
        var raw = try zova.sqlite.Database.open(missing_schema_path);
        defer raw.deinit();
        try raw.exec("drop table _zova_chunks");
    }

    var missing_schema = try runCli(&.{ "zova", "check", missing_schema_path });
    defer missing_schema.deinit();
    try std.testing.expectEqual(@as(u8, 3), missing_schema.code);
    try expectContains(missing_schema.stderr, "open failed");

    var missing_schema_doctor = try runCli(&.{ "zova", "doctor", "--json", missing_schema_path });
    defer missing_schema_doctor.deinit();
    try std.testing.expectEqual(@as(u8, 3), missing_schema_doctor.code);
    var missing_schema_doctor_json = try parseJson(missing_schema_doctor.stderr);
    defer missing_schema_doctor_json.deinit();
    try expectJsonString(missing_schema_doctor_json.value.object, "command", "doctor");
    try std.testing.expect(missing_schema_doctor_json.value.object.get("issue_count") == null);

    var missing_schema_salvage = try runCli(&.{ "zova", "salvage", "--dry-run", "--json", missing_schema_path });
    defer missing_schema_salvage.deinit();
    try std.testing.expectEqual(@as(u8, 3), missing_schema_salvage.code);
    var missing_schema_salvage_json = try parseJson(missing_schema_salvage.stderr);
    defer missing_schema_salvage_json.deinit();
    try expectJsonString(missing_schema_salvage_json.value.object, "command", "salvage");
    try std.testing.expect(missing_schema_salvage_json.value.object.get("issue_count") == null);
}

test "cli deep check reports full object hash mismatch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "wrong-object-id.zova");
    {
        var db = try zova.Database.create(db_path);
        defer db.deinit();
        _ = try db.putObject("hello object");
    }

    {
        var raw = try zova.sqlite.Database.open(db_path);
        defer raw.deinit();
        const wrong_id = zova.objectId("not hello object");
        var update_object = try raw.prepare("update _zova_objects set object_id = ?");
        defer update_object.deinit();
        try update_object.bindBlob(1, &wrong_id);
        try std.testing.expectEqual(zova.sqlite.Step.done, try update_object.step());

        var update_manifest = try raw.prepare("update _zova_object_chunks set object_id = ?");
        defer update_manifest.deinit();
        try update_manifest.bindBlob(1, &wrong_id);
        try std.testing.expectEqual(zova.sqlite.Step.done, try update_manifest.step());
    }

    var result = try runCli(&.{ "zova", "check", "--deep", db_path });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 4), result.code);
    try expectContains(result.stderr, "object corruption");
}

test "cli deep check reports vector corruption" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "bad-vector.zova");
    try createHealthyDatabase(db_path);

    {
        var raw = try zova.Database.open(db_path);
        defer raw.deinit();
        try raw.exec("update _zova_vectors set \"values\" = x'0000803f' where vector_id = 'doc-1'");
    }

    var result = try runCli(&.{ "zova", "check", "--deep", db_path });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 4), result.code);
    try expectContains(result.stderr, "vector corruption");
}

test "cli deep check covers writer-created object and sql-introduced corruption" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "writer-and-corruption.zova");
    try createHealthyDatabase(db_path);

    var healthy = try runCli(&.{ "zova", "check", "--deep", db_path });
    defer healthy.deinit();
    try std.testing.expectEqual(@as(u8, 0), healthy.code);
    try expectContains(healthy.stdout, "objects_checked: 2");
    try expectContains(healthy.stdout, "vectors_checked: 1");
    try expectContains(healthy.stdout, "loose_chunks: 1");

    {
        var raw = try zova.sqlite.Database.open(db_path);
        defer raw.deinit();
        try raw.exec("update _zova_chunks set data = x'636f7272757074', size_bytes = 7 where rowid = (select rowid from _zova_chunks limit 1)");
    }

    var corrupt = try runCli(&.{ "zova", "check", "--deep", db_path });
    defer corrupt.deinit();
    try std.testing.expectEqual(@as(u8, 4), corrupt.code);
    try expectContains(corrupt.stderr, "object corruption");
}

/// Every command that reads a database a user may hand Zova after damage.
/// `@db` stands for the database path. Each command must report an error or a
/// result for any file: never crash, hang or leak.
const damaged_database_commands = [_][]const []const u8{
    &.{ "info", "@db" },
    &.{ "stats", "--json", "@db" },
    &.{ "objects", "--json", "@db" },
    &.{ "chunks", "--json", "@db" },
    &.{ "vectors", "--json", "@db" },
    &.{ "vector-collection", "--json", "@db", "docs" },
    &.{ "tables", "--json", "@db" },
    &.{ "graphs", "--json", "@db" },
    &.{ "graph-walk", "--json", "@db", "app", "message:1" },
    &.{ "format", "--json", "@db" },
    &.{ "extension", "check", "--json", "@db" },
    &.{ "check", "--deep", "@db" },
    &.{ "check", "--json", "--deep", "@db" },
    &.{ "doctor", "--json", "@db" },
    &.{ "salvage", "--dry-run", "--json", "@db" },
};

/// A small database with every store populated: user rows, raw and
/// LZ4-compressed objects, a loose chunk, vectors and a graph.
fn createDamageTemplate(path: [:0]const u8) !void {
    try createHealthyDatabase(path);
    var db = try zova.Database.open(path);
    defer db.deinit();
    db.setObjectCompression(.lz4);
    _ = try db.putObject("compressible compressible compressible compressible compressible");
    try db.createGraph("app");
    try db.putGraphNode(.{ .graph_name = "app", .node_id = "message:1", .kind = "message", .target_type = .record, .target_ref = "messages:1" });
    try db.putGraphNode(.{ .graph_name = "app", .node_id = "message:2", .kind = "message", .target_type = .record, .target_ref = "messages:2" });
    try db.putGraphEdge(.{ .graph_name = "app", .from_node_id = "message:1", .edge_type = "replies_to", .to_node_id = "message:2" });
}

/// Run every damaged-database command on `db_path`, then a real salvage into
/// `salvage_path`. An exit code and a returned error (which `main` prints as
/// "unexpected error") are both reports; a panic or a leak fails the test.
fn runDamagedDatabaseCommands(db_path: []const u8, salvage_path: []const u8) void {
    for (damaged_database_commands) |command| {
        var args: [8][]const u8 = undefined;
        args[0] = "zova";
        for (command, args[1..][0..command.len]) |arg, *slot| {
            slot.* = if (std.mem.eql(u8, arg, "@db")) db_path else arg;
        }
        var result = runCli(args[0 .. command.len + 1]) catch continue;
        result.deinit();
    }
    var salvage = runCli(&.{ "zova", "salvage", "--json", db_path, salvage_path }) catch return;
    salvage.deinit();
}

const ByteDamage = union(enum) {
    truncate: usize,
    fill: struct { start: usize, len: usize, byte: u8 },
    stride_xor: usize,
};

const byte_damages = [_]ByteDamage{
    .{ .truncate = 0 },
    .{ .truncate = 50 },
    .{ .truncate = 100 },
    .{ .truncate = 4096 },
    .{ .truncate = 3 * 4096 + 17 },
    // SQLite header: magic string, page size, page count and schema cookie.
    .{ .fill = .{ .start = 0, .len = 16, .byte = 0 } },
    .{ .fill = .{ .start = 16, .len = 2, .byte = 0x03 } },
    .{ .fill = .{ .start = 28, .len = 4, .byte = 0xff } },
    .{ .fill = .{ .start = 40, .len = 4, .byte = 0x7f } },
    // The schema table and later b-tree pages.
    .{ .fill = .{ .start = 100, .len = 4096 - 100, .byte = 0 } },
    .{ .fill = .{ .start = 4096, .len = 4096, .byte = 0xff } },
    .{ .fill = .{ .start = 2 * 4096 + 8, .len = 64, .byte = 0x41 } },
    .{ .stride_xor = 997 },
    .{ .stride_xor = 61 },
};

/// Private-row damage written with CHECK and foreign-key constraints off, the
/// way a buggy tool or bit rot could leave a database.
const row_damages = [_][:0]const u8{
    "update _zova_chunks set encoding = 1, data = x'ff00ff00ff' where rowid = (select min(rowid) from _zova_chunks)",
    "update _zova_chunks set encoding = 1, data = substr(data, 1, length(data) / 2) where encoding = 1",
    "update _zova_chunks set encoding = 7",
    "update _zova_chunks set size_bytes = -1",
    "update _zova_chunks set size_bytes = 2000000000",
    "update _zova_chunks set data = x''",
    "update _zova_chunks set data = 'text, not a blob'",
    "update _zova_chunks set chunk_hash = x'00' where rowid = (select min(rowid) from _zova_chunks)",
    "delete from _zova_chunks",
    "update _zova_object_chunks set offset = offset + 3",
    "update _zova_object_chunks set chunk_index = chunk_index + 5",
    "update _zova_object_chunks set size_bytes = 0",
    "update _zova_object_chunks set size_bytes = 9223372036854775807",
    "update _zova_object_chunks set chunk_hash = zeroblob(32)",
    "insert into _zova_object_chunks select object_id, chunk_index + 1, chunk_hash, offset, size_bytes from _zova_object_chunks where rowid = (select min(rowid) from _zova_object_chunks)",
    "update _zova_objects set size_bytes = size_bytes + 1, chunk_count = 99",
    "update _zova_objects set size_bytes = -5, chunk_count = -1",
    "update _zova_objects set chunker = 'unknown'",
    "update _zova_objects set object_id = x'0102' where rowid = (select min(rowid) from _zova_objects)",
    "update _zova_vectors set \"values\" = x'01'",
    "update _zova_vectors set \"values\" = x'0000c07f0000c07f'",
    "update _zova_vectors set norm_squared = -1",
    "update _zova_vectors set collection_key = 999",
    "update _zova_vector_collections set dimensions = 0",
    "update _zova_vector_collections set dimensions = 100000, metric = 'bogus', element_type = 'f64'",
    "update _zova_graph_edges set from_node_key = 12345",
    "update _zova_graph_edges set payload = randomblob(64)",
    "update _zova_graph_nodes set target_type = 'bogus', node_id = '' where node_key = (select min(node_key) from _zova_graph_nodes)",
    "delete from _zova_graph_edge_types",
    "update _zova_meta set value = 'not-a-number' where key = 'format_version'",
    "update _zova_meta set value = '999' where key = 'format_version'",
    "update _zova_meta set value = '1' where key = 'format_version'",
    "update _zova_meta set value = '' where key = 'format_version'",
    "delete from _zova_meta where key = 'magic'",
    "drop table _zova_chunks",
    "drop table _zova_object_chunks",
    "drop table _zova_meta",
    "drop table _zova_vectors",
    "drop table _zova_graph_edges",
    "create table _zova_rogue (x)",
    "pragma user_version = 77",
};

fn testNonce(ctx: ?*zova.sqlite.c.sqlite3_context, _: c_int, _: [*c]?*zova.sqlite.c.sqlite3_value) callconv(.c) void {
    zova.sqlite.c.sqlite3_result_zeroblob(ctx, 16);
}

test "cli inspection, doctor and salvage report damaged databases without crashing" {
    // A CWAL database, and one without CWAL, whose read-only handle does not
    // load CHECK constraints, so doctor's quick_check passes rows that break
    // them and its own checks read the values (#299).
    try checkDamagedDatabases(false);
    if (try cwalBuild()) try checkDamagedDatabases(true);
}

test "cli doctor reports a negative stored size instead of crashing (#299)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "negative-size.zova");
    if (!try cwalBuild()) return error.SkipZigTest;
    try createHealthyDatabase(path);
    // Without CWAL, a read-only handle does not load the CHECK constraint
    // that refuses a negative size, so quick_check passes the row.
    try makePlain(&.{path});
    {
        var db = try zova.sqlite.Database.open(path);
        defer db.deinit();
        try db.exec("pragma ignore_check_constraints = on");
        try db.exec("update _zova_chunks set size_bytes = -1");
        try db.exec("update _zova_objects set size_bytes = -5");
    }

    var doctor = try runCli(&.{ "zova", "doctor", "--json", path });
    defer doctor.deinit();
    try expectCliCode(&doctor, 4);
    var doctor_json = try parseJson(doctor.stderr);
    defer doctor_json.deinit();
    // Doctor's summary reads the sizes first and reports them.
    try expectJsonString(doctor_json.value.object, "status", "needs_attention");
    try expectJsonString(doctor_json.value.object, "kind", "ObjectCorrupt");
}

fn jsonIssueKindCount(root: std.json.ObjectMap, kind: []const u8) usize {
    const issues = (root.get("issues") orelse return 0).array.items;
    var count: usize = 0;
    for (issues) |issue| {
        if (std.mem.eql(u8, issue.object.get("kind").?.string, kind)) count += 1;
    }
    return count;
}

fn checkDamagedDatabases(plain: bool) !void {
    const allocator = std.testing.allocator;
    const io = defaultIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var template_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const template_path = try testingDbPath(&template_buffer, tmp.sub_path[0..], "template.zova");
    try createDamageTemplate(template_path);
    if (plain) try makePlain(&.{template_path});
    const template = try tmp.dir.readFileAlloc(io, "template.zova", allocator, .limited(64 * 1024 * 1024));
    defer allocator.free(template);
    // The byte damages assume the template spans several 4 KiB pages.
    try std.testing.expect(template.len > 4 * 4096);

    var name_buffer: [64]u8 = undefined;
    var path_buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    for (byte_damages, 0..) |damage, index| {
        const bytes = try allocator.dupe(u8, template);
        defer allocator.free(bytes);
        const damaged = switch (damage) {
            .truncate => |len| bytes[0..len],
            .fill => |fill| blk: {
                @memset(bytes[fill.start..][0..fill.len], fill.byte);
                break :blk bytes;
            },
            .stride_xor => |stride| blk: {
                var offset: usize = stride;
                while (offset < bytes.len) : (offset += stride) bytes[offset] ^= 0x5a;
                break :blk bytes;
            },
        };
        const name = try std.fmt.bufPrint(&name_buffer, "bytes-{d}.zova", .{index});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = damaged });
        const db_path = try testingDbPath(&path_buffers[0], tmp.sub_path[0..], name);
        const salvage_name = try std.fmt.bufPrint(&name_buffer, "bytes-{d}-salvaged.zova", .{index});
        const salvage_path = try testingDbPath(&path_buffers[1], tmp.sub_path[0..], salvage_name);
        runDamagedDatabaseCommands(db_path, salvage_path);
    }

    for (row_damages, 0..) |sql, index| {
        const name = try std.fmt.bufPrint(&name_buffer, "rows-{d}.zova", .{index});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = template });
        const db_path = try testingDbPath(&path_buffers[0], tmp.sub_path[0..], name);
        {
            var opened: ?zova.Database = if (plain) null else try zova.Database.open(db_path);
            defer if (opened) |*db| db.deinit();
            var raw: ?zova.sqlite.Database = if (plain) try zova.sqlite.Database.open(db_path) else null;
            defer if (raw) |*db| db.deinit();
            // The vector triggers call it.
            if (raw) |*db| try std.testing.expectEqual(zova.sqlite.c.SQLITE_OK, zova.sqlite.c.sqlite3_create_function_v2(db.handle, "_zova_vector_nonce", 0, zova.sqlite.c.SQLITE_UTF8 | zova.sqlite.c.SQLITE_INNOCUOUS, null, testNonce, null, null, null));
            const db = if (plain) &raw.? else &opened.?.sqlite_db;
            try db.exec("pragma ignore_check_constraints = on");
            try db.exec("pragma foreign_keys = off");
            db.exec(sql) catch |err| {
                std.debug.print("row damage {d} ({s}) could not be applied\n", .{ index, sql });
                return err;
            };
        }
        const salvage_name = try std.fmt.bufPrint(&name_buffer, "rows-{d}-salvaged.zova", .{index});
        const salvage_path = try testingDbPath(&path_buffers[1], tmp.sub_path[0..], salvage_name);
        runDamagedDatabaseCommands(db_path, salvage_path);
    }
}

const DamageFuzzContext = struct {
    template: []const u8,
    dir: std.Io.Dir,
    sub_path: []const u8,
};

test "fuzz: cli inspection, doctor and salvage survive arbitrary database bytes" {
    const allocator = std.testing.allocator;
    const io = defaultIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var template_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const template_path = try testingDbPath(&template_buffer, tmp.sub_path[0..], "template.zova");
    try createDamageTemplate(template_path);
    const template = try tmp.dir.readFileAlloc(io, "template.zova", allocator, .limited(64 * 1024 * 1024));
    defer allocator.free(template);

    const context: DamageFuzzContext = .{ .template = template, .dir = tmp.dir, .sub_path = tmp.sub_path[0..] };
    try std.testing.fuzz(&context, fuzzDamagedDatabase, .{});
}

/// Overwrite, flip or truncate bytes of the template database, then run every
/// damaged-database command on the result.
fn fuzzDamagedDatabase(context: *const DamageFuzzContext, smith: *std.testing.Smith) anyerror!void {
    const allocator = std.testing.allocator;
    const io = defaultIo();
    const bytes = try allocator.dupe(u8, context.template);
    defer allocator.free(bytes);

    var len = bytes.len;
    const edits = smith.valueRangeAtMost(u8, 0, 16);
    for (0..edits) |_| {
        const offset = smith.index(bytes.len);
        bytes[offset] = smith.value(u8);
    }
    if (smith.boolWeighted(7, 1)) len = smith.index(bytes.len + 1);

    try context.dir.createDirPath(io, "fuzz");
    defer context.dir.deleteTree(io, "fuzz") catch {};
    try context.dir.writeFile(io, .{ .sub_path = "fuzz/damaged.zova", .data = bytes[0..len] });
    var path_buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffers[0], context.sub_path, "fuzz/damaged.zova");
    const salvage_path = try testingDbPath(&path_buffers[1], context.sub_path, "fuzz/salvaged.zova");
    runDamagedDatabaseCommands(db_path, salvage_path);
}

const CliResult = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: *CliResult) void {
        std.testing.allocator.free(self.stdout);
        std.testing.allocator.free(self.stderr);
    }
};

const ProcessResult = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: *ProcessResult) void {
        std.testing.allocator.free(self.stdout);
        std.testing.allocator.free(self.stderr);
    }
};

/// The files in the directory of the database that `zova salvage` reads: it
/// changes none and adds none but the destination (#938).
const SalvageSource = struct {
    /// The test has the source open, so it can change.
    var open: bool = false;

    dir: []const u8,
    /// Without `.zova`: its stores have names of their own.
    destination: ?[]const u8,
    files: std.StringArrayHashMapUnmanaged(u64) = .empty,

    /// Null for every other command, and for a source that is not there.
    fn look(args: []const []const u8) !?SalvageSource {
        if (open or args.len < 3 or !std.mem.eql(u8, args[1], "salvage")) return null;
        var paths: [2]?[]const u8 = .{ null, null };
        var count: usize = 0;
        for (args[2..]) |arg| if (std.mem.endsWith(u8, arg, ".zova") and count < 2) {
            paths[count] = arg;
            count += 1;
        };
        const source = paths[0] orelse return null;
        std.Io.Dir.cwd().access(std.testing.io, source, .{}) catch return null;
        var self: SalvageSource = .{
            .dir = std.fs.path.dirname(source) orelse ".",
            .destination = if (paths[1]) |path| std.fs.path.stem(path) else null,
        };
        errdefer self.deinit();
        try self.read(&self.files);
        return self;
    }

    fn read(self: *const SalvageSource, files: *std.StringArrayHashMapUnmanaged(u64)) !void {
        const allocator = std.testing.allocator;
        var dir = try std.Io.Dir.cwd().openDir(std.testing.io, self.dir, .{ .iterate = true });
        defer dir.close(std.testing.io);
        var walker = try dir.walk(allocator);
        defer walker.deinit();
        while (try walker.next(std.testing.io)) |entry| {
            if (entry.kind != .file) continue;
            if (self.destination) |name| if (std.mem.startsWith(u8, entry.path, name)) continue;
            var hash: u64 = 0;
            if (dir.readFileAlloc(std.testing.io, entry.path, allocator, .limited(64 << 20))) |bytes| {
                defer allocator.free(bytes);
                hash = std.hash.Wyhash.hash(0, bytes);
            } else |err| if (err != error.AccessDenied) return err;
            const name = try allocator.dupe(u8, entry.path);
            errdefer allocator.free(name);
            try files.put(allocator, name, hash);
        }
    }

    fn expectUnchanged(self: *const SalvageSource) !void {
        var now: SalvageSource = .{ .dir = self.dir, .destination = self.destination };
        defer now.deinit();
        try now.read(&now.files);
        for (now.files.keys(), now.files.values()) |name, hash| {
            errdefer std.debug.print("salvage changed or added {s}\n", .{name});
            const before = self.files.get(name) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(before, hash);
        }
        try std.testing.expectEqual(self.files.count(), now.files.count());
    }

    fn deinit(self: *SalvageSource) void {
        for (self.files.keys()) |name| std.testing.allocator.free(name);
        self.files.deinit(std.testing.allocator);
    }
};

fn runCli(args: []const []const u8) !CliResult {
    var stdout_buffer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer stdout_buffer.deinit();
    var stderr_buffer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer stderr_buffer.deinit();

    var before = try SalvageSource.look(args);
    defer if (before) |*files| files.deinit();
    const code = try cli.run(std.testing.allocator, args, &stdout_buffer.writer, &stderr_buffer.writer);
    if (before) |*files| {
        errdefer std.debug.print("{s}", .{stderr_buffer.written()});
        try files.expectUnchanged();
    }
    return .{
        .code = code,
        .stdout = try std.testing.allocator.dupe(u8, stdout_buffer.written()),
        .stderr = try std.testing.allocator.dupe(u8, stderr_buffer.written()),
    };
}

fn runCliProcessInCwd(args: []const []const u8, cwd: []const u8) !CliResult {
    if (args.len == 0) return error.InvalidArguments;

    const allocator = std.testing.allocator;
    const exe_path = try absolutePathAlloc(cli.zova_exe_path);
    defer allocator.free(exe_path);

    const argv = try allocator.alloc([]const u8, args.len);
    defer allocator.free(argv);
    argv[0] = exe_path;
    @memcpy(argv[1..], args[1..]);

    var result = try runProcessForTestInCwd(argv, null, null, cwd);
    errdefer result.deinit();
    return .{
        .code = result.code,
        .stdout = result.stdout,
        .stderr = result.stderr,
    };
}

fn expectCliCode(result: *const CliResult, expected: u8) !void {
    if (result.code != expected) {
        std.debug.print(
            \\expected CLI exit code {d}, found {d}
            \\stdout:
            \\{s}
            \\stderr:
            \\{s}
            \\
        , .{ expected, result.code, result.stdout, result.stderr });
    }
    try std.testing.expectEqual(expected, result.code);
}

test "cli format reports text and json for all compatibility states" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = defaultIo();

    // current (fresh format 16)
    var current_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const current_path = try testingDbPath(&current_buffer, tmp.sub_path[0..], "format-current.zova");
    try createHealthyDatabase(current_path);

    // migratable (format 9 fixture copy)
    var migratable_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const migratable_path = try testingDbPath(&migratable_buffer, tmp.sub_path[0..], "format-migratable.zova");
    try copyFixtureFile("tests/fixtures/format-9.zova", migratable_path);

    // unsupported_future (17) and unsupported_legacy (8) via synthetic
    var future_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const future_path = try testingDbPath(&future_buffer, tmp.sub_path[0..], "format-future.zova");
    try createSyntheticFormatDatabase(future_path, "17");

    var legacy_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const legacy_path = try testingDbPath(&legacy_buffer, tmp.sub_path[0..], "format-legacy.zova");
    try createSyntheticFormatDatabase(legacy_path, "8");

    // invalid (plain text)
    var invalid_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const invalid_path = try testingDbPath(&invalid_buffer, tmp.sub_path[0..], "format-invalid.zova");
    try tmp.dir.writeFile(io, .{ .sub_path = "format-invalid.zova", .data = "not sqlite" });

    // migratable (format 16 without CWAL, #687)
    var plain_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const plain_path = try testingDbPath(&plain_buffer, tmp.sub_path[0..], "format-plain.zova");
    const cwal = try cwalBuild();
    try createHealthyDatabase(plain_path);
    if (cwal) try makePlain(&.{plain_path});
    const default_protocol: []const u8 = if (cwal) "cwal-2" else "plain WAL (2.0)";

    const cases = [_]struct {
        path: [:0]const u8,
        expected_compat: []const u8,
        expected_source_format: ?i64,
        expected_action: []const u8,
        expected_protocol: ?[]const u8,
    }{
        .{ .path = current_path, .expected_compat = "current", .expected_source_format = 16, .expected_action = "none", .expected_protocol = default_protocol },
        .{ .path = plain_path, .expected_compat = if (cwal) "migratable" else "current", .expected_source_format = 16, .expected_action = if (cwal) "run 'zova migrate <source> <destination>'" else "none", .expected_protocol = if (cwal) "plain WAL (migrate required)" else "plain WAL (2.0)" },
        .{ .path = migratable_path, .expected_compat = "migratable", .expected_source_format = 9, .expected_action = "run 'zova migrate <source> <destination>'", .expected_protocol = "1.x (migrate required)" },
        .{ .path = future_path, .expected_compat = "unsupported_future", .expected_source_format = 17, .expected_action = "upgrade Zova", .expected_protocol = "unsupported" },
        .{ .path = legacy_path, .expected_compat = "unsupported_legacy", .expected_source_format = 8, .expected_action = "unsupported", .expected_protocol = "unsupported" },
        .{ .path = invalid_path, .expected_compat = "invalid", .expected_source_format = null, .expected_action = "unsupported", .expected_protocol = null },
    };

    for (cases) |case| {
        // JSON golden
        var json = try runCli(&.{ "zova", "format", "--json", case.path });
        defer json.deinit();
        try std.testing.expectEqual(@as(u8, 0), json.code);
        var parsed = try parseJson(json.stdout);
        defer parsed.deinit();
        const root = parsed.value.object;
        try expectJsonInt(root, "cli_json_version", 1);
        try expectJsonString(root, "command", "format");
        try expectJsonString(root, "status", "ok");
        try expectJsonString(root, "source_path", case.path);
        if (case.expected_source_format) |expected| {
            try expectJsonInt(root, "source_format", expected);
        } else {
            const val = root.get("source_format") orelse return error.MissingJsonField;
            try std.testing.expectEqual(std.json.Value.null, std.meta.activeTag(val));
        }
        try expectJsonInt(root, "current_format", 16);
        try expectJsonInt(root, "minimum_migratable_format", 9);
        try expectJsonString(root, "compatibility", case.expected_compat);
        try expectJsonString(root, "recommended_action", case.expected_action);
        if (case.expected_protocol) |expected| {
            try expectJsonString(root, "protocol", expected);
        } else {
            const val = root.get("protocol") orelse return error.MissingJsonField;
            try std.testing.expectEqual(std.json.Value.null, std.meta.activeTag(val));
        }
        try std.testing.expect(std.mem.indexOf(u8, json.stdout, "_zova_") == null);
        try std.testing.expect(std.mem.indexOf(u8, json.stdout, "select") == null);

        // Text golden
        var text = try runCli(&.{ "zova", "format", case.path });
        defer text.deinit();
        try std.testing.expectEqual(@as(u8, 0), text.code);
        try expectContains(text.stdout, "source:");
        try expectContains(text.stdout, "current_format: 16");
        try expectContains(text.stdout, "minimum_migratable_format: 9");
        try expectContains(text.stdout, case.expected_compat);
        try expectContains(text.stdout, case.expected_action);
        if (case.expected_source_format) |expected| {
            var expected_line_buf: [64]u8 = undefined;
            const expected_line = try std.fmt.bufPrint(&expected_line_buf, "source_format: {d}", .{expected});
            try expectContains(text.stdout, expected_line);
        } else {
            try expectContains(text.stdout, "source_format: null");
        }
        var protocol_line_buf: [64]u8 = undefined;
        try expectContains(text.stdout, try std.fmt.bufPrint(&protocol_line_buf, "protocol: {s}\n", .{case.expected_protocol orelse "null"}));
        try std.testing.expect(std.mem.indexOf(u8, text.stdout, "_zova_") == null);
    }
}

test "cli format argument errors are bounded" {
    const cases = [_]struct {
        args: []const []const u8,
        expect_json: bool,
    }{
        .{ .args = &.{ "zova", "format" }, .expect_json = false },
        .{ .args = &.{ "zova", "format", "--json", "a.zova", "extra" }, .expect_json = true },
        .{ .args = &.{ "zova", "format", "--json", "--json", "a.zova" }, .expect_json = true },
        .{ .args = &.{ "zova", "format", "--wat", "a.zova" }, .expect_json = false },
        .{ .args = &.{ "zova", "format", "--json", "--wat", "a.zova" }, .expect_json = true },
    };
    for (cases) |case| {
        var result = try runCli(case.args);
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, 2), result.code);
        if (case.expect_json) {
            try std.testing.expect(result.stderr.len > 0);
            var parsed = try parseJson(result.stderr);
            defer parsed.deinit();
            try expectJsonString(parsed.value.object, "command", "format");
            try expectJsonString(parsed.value.object, "status", "error");
        } else {
            try expectContains(result.stderr, "usage error");
        }
    }
}

test "cli migrate migrates format-9 to current preserves source and verifies" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "migrate-source.zova");
    try copyFixtureFile("tests/fixtures/format-9.zova", source_path);
    const before_hash = try fileSha256(source_path);

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try testingDbPath(&dest_buffer, tmp.sub_path[0..], "migrate-dest.zova");

    // JSON migrate
    var json = try runCli(&.{ "zova", "migrate", "--json", source_path, dest_path });
    defer json.deinit();
    try std.testing.expectEqual(@as(u8, 0), json.code);
    var parsed = try parseJson(json.stdout);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonInt(root, "cli_json_version", 1);
    try expectJsonString(root, "command", "migrate");
    try expectJsonString(root, "status", "ok");
    try expectJsonString(root, "source_path", source_path);
    try expectJsonString(root, "destination_path", dest_path);
    try expectJsonInt(root, "source_format", 9);
    try expectJsonInt(root, "destination_format", 16);
    try expectJsonBool(root, "verified", true);
    try expectJsonString(root, "commit_protocol", if (try cwalBuild()) "cwal" else "plain_wal");
    const bound = root.get("bound_stores") orelse return error.MissingJsonField;
    try std.testing.expectEqual(std.json.Value.object, std.meta.activeTag(bound));
    // single file fixture has no bound stores
    const objects_val = bound.object.get("objects") orelse return error.MissingJsonField;
    try std.testing.expectEqual(std.json.Value.null, std.meta.activeTag(objects_val));
    try std.testing.expect(std.mem.indexOf(u8, json.stdout, "_zova_") == null);
    try std.testing.expect(std.mem.indexOf(u8, json.stdout, "select") == null);

    // source preserved
    const after_hash = try fileSha256(source_path);
    try std.testing.expectEqualSlices(u8, &before_hash, &after_hash);

    // dest is current and healthy
    var format = try runCli(&.{ "zova", "format", "--json", dest_path });
    defer format.deinit();
    try std.testing.expectEqual(@as(u8, 0), format.code);
    var format_json = try parseJson(format.stdout);
    defer format_json.deinit();
    try expectJsonString(format_json.value.object, "compatibility", "current");
    try expectJsonInt(format_json.value.object, "source_format", 16);

    var check = try runCli(&.{ "zova", "check", "--json", "--deep", dest_path });
    defer check.deinit();
    try std.testing.expectEqual(@as(u8, 0), check.code);
    var doctor = try runCli(&.{ "zova", "doctor", "--json", dest_path });
    defer doctor.deinit();
    try std.testing.expectEqual(@as(u8, 0), doctor.code);

    // text mode also works and is source-preserving for second dest
    var dest2_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest2_path = try testingDbPath(&dest2_buffer, tmp.sub_path[0..], "migrate-dest2.zova");
    var text = try runCli(&.{ "zova", "migrate", source_path, dest2_path });
    defer text.deinit();
    try std.testing.expectEqual(@as(u8, 0), text.code);
    try expectContains(text.stdout, "migrate: ok");
    try expectContains(text.stdout, "source_format: 9");
    try expectContains(text.stdout, "destination_format: 16");
    try expectContains(text.stdout, "verified: true");
    try std.testing.expect(std.mem.indexOf(u8, text.stdout, "_zova_") == null);
}

test "cli migrate --dry-run plans a bound set and creates nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var set_dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const set_dir = try std.fmt.bufPrint(&set_dir_buffer, ".zig-cache/tmp/{s}/dry-run", .{tmp.sub_path});
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try std.fmt.bufPrintSentinel(&main_buffer, "{s}/main.zova", .{set_dir}, 0);
    var objects_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const objects_path = try std.fmt.bufPrintSentinel(&objects_buffer, "{s}/main.objects.zova", .{set_dir}, 0);
    var vectors_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const vectors_path = try std.fmt.bufPrintSentinel(&vectors_buffer, "{s}/main.vectors.zova", .{set_dir}, 0);
    var graphs_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const graphs_path = try std.fmt.bufPrintSentinel(&graphs_buffer, "{s}/main.graphs.zova", .{set_dir}, 0);
    try setupMigrateBoundSet(&tmp, set_dir, main_path, objects_path, vectors_path, graphs_path);
    const main_hash = try fileSha256(main_path);

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try std.fmt.bufPrintSentinel(&dest_buffer, "{s}/dest.zova", .{set_dir}, 0);
    var vectors_dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const vectors_dest = try std.fmt.bufPrintSentinel(&vectors_dest_buffer, "{s}/dest.vectors.zova", .{set_dir}, 0);

    var json = try runCli(&.{ "zova", "migrate", "--dry-run", "--json", main_path, dest_path });
    defer json.deinit();
    try std.testing.expectEqual(@as(u8, 0), json.code);
    var parsed = try parseJson(json.stdout);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonInt(root, "cli_json_version", 1);
    try expectJsonString(root, "command", "migrate");
    try expectJsonString(root, "status", "ok");
    try expectJsonBool(root, "dry_run", true);
    try expectJsonInt(root, "source_format", 9);
    try expectJsonInt(root, "destination_format", 16);
    try expectJsonString(root, "compatibility", "migratable");
    try expectJsonBool(root, "verify", true);
    try expectJsonString(root, "preflight", "passed");
    try std.testing.expectEqual(std.json.Value.null, std.meta.activeTag(root.get("failure") orelse return error.MissingJsonField));
    try std.testing.expectEqual(std.json.Value.null, std.meta.activeTag(root.get("failure_message") orelse return error.MissingJsonField));
    try expectJsonArrayLen(root, "members", 4);
    const members = root.get("members").?.array.items;
    try expectJsonString(members[0].object, "role", "main");
    try expectJsonString(members[0].object, "destination_path", dest_path);
    try expectJsonBool(members[0].object, "destination_exists", false);
    try expectJsonString(members[2].object, "role", "vectors");
    try expectJsonString(members[2].object, "source_path", vectors_path);
    try expectJsonString(members[2].object, "destination_path", vectors_dest);
    var total: i64 = 0;
    for (members) |member| {
        const page_size = member.object.get("page_size").?.integer;
        const page_count = member.object.get("page_count").?.integer;
        const freelist_count = member.object.get("freelist_count").?.integer;
        try expectJsonInt(member.object, "copy_bytes", page_size * page_count);
        try expectJsonInt(member.object, "free_bytes", page_size * freelist_count);
        total += page_size * page_count;
    }
    try expectJsonInt(root, "copy_bytes", total);
    try std.testing.expectEqual(std.json.Value.integer, std.meta.activeTag(root.get("destination_free_bytes") orelse return error.MissingJsonField));
    try expectJsonBool(root, "recovery_directory_exists", false);
    try expectJsonArray(root, "extensions");

    var text = try runCli(&.{ "zova", "migrate", "--dry-run", main_path, dest_path });
    defer text.deinit();
    try std.testing.expectEqual(@as(u8, 0), text.code);
    try expectContains(text.stdout, "migrate --dry-run: ok");
    try expectContains(text.stdout, "source_format: 9");
    try expectContains(text.stdout, "preflight: passed");
    try expectContains(text.stdout, vectors_dest);
    try std.testing.expect(std.mem.indexOf(u8, text.stdout, "_zova_") == null);

    // Nothing was created and the source is unchanged.
    try expectPathMissing(dest_path);
    try expectPathMissing(vectors_dest);
    const after_hash = try fileSha256(main_path);
    try std.testing.expectEqualSlices(u8, &main_hash, &after_hash);

    // An existing sibling destination fails the dry run like the migration.
    try copyFixtureFile("tests/fixtures/format-9.zova", vectors_dest);
    var existing = try runCli(&.{ "zova", "migrate", "--dry-run", "--json", main_path, dest_path });
    defer existing.deinit();
    try std.testing.expectEqual(@as(u8, 3), existing.code);
    var existing_json = try parseJson(existing.stdout);
    defer existing_json.deinit();
    try expectJsonString(existing_json.value.object, "status", "would_fail");
    try expectJsonString(existing_json.value.object, "failure", "DestinationExists");
    try expectJsonBool(existing_json.value.object.get("members").?.array.items[2].object, "destination_exists", true);
    var real = try runCli(&.{ "zova", "migrate", "--json", main_path, dest_path });
    defer real.deinit();
    try std.testing.expectEqual(@as(u8, 3), real.code);
    try expectPathMissing(dest_path);

    var existing_text = try runCli(&.{ "zova", "migrate", "--dry-run", main_path, dest_path });
    defer existing_text.deinit();
    try std.testing.expectEqual(@as(u8, 3), existing_text.code);
    try expectContains(existing_text.stdout, "migrate --dry-run: would fail: DestinationExists");
}

test "cli migrate and its dry run name an index that Zova cannot create again (#807)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source = try testingDbPath(&source_buffer, tmp.sub_path[0..], "old.zova");
    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest = try testingDbPath(&dest_buffer, tmp.sub_path[0..], "new.zova");
    try copyFixtureFile("tests/fixtures/format-10.zova", source);
    {
        var raw = try zova.sqlite.Database.open(source);
        defer raw.deinit();
        try std.testing.expectEqual(zova.sqlite.c.SQLITE_OK, zova.sqlite.c.sqlite3_create_collation_v2(raw.handle, "app_order", zova.sqlite.c.SQLITE_UTF8, null, sameOrder, null));
        try raw.exec("create index app_ix on _zova_objects (chunker collate app_order)");
    }
    const hash = try fileSha256(source);
    const parts = [_][]const u8{ source, "app_ix", "_zova_objects", "app_order", "Drop the index, migrate, then create it" };
    for ([_][]const []const u8{ &.{}, &.{"--no-verify"} }) |options| for ([_]bool{ true, false }) |dry_run| for ([_]bool{ true, false }) |json| {
        errdefer std.debug.print("options {d}, dry run {}, json {}\n", .{ options.len, dry_run, json });
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(std.testing.allocator);
        try args.appendSlice(std.testing.allocator, &.{ "zova", "migrate" });
        try args.appendSlice(std.testing.allocator, options);
        if (dry_run) try args.append(std.testing.allocator, "--dry-run");
        if (json) try args.append(std.testing.allocator, "--json");
        try args.appendSlice(std.testing.allocator, &.{ source, dest });
        var result = try runCli(args.items);
        defer result.deinit();
        try expectCliCode(&result, 3);
        const output = if (dry_run) result.stdout else result.stderr;
        for (parts) |part| try expectContains(output, part);
        if (json) {
            var parsed = try parseJson(output);
            defer parsed.deinit();
            try expectJsonString(parsed.value.object, if (dry_run) "failure" else "error", "SqliteError");
            try std.testing.expect(parsed.value.object.get(if (dry_run) "failure_message" else "message").? == .string);
        }
        try expectPathMissing(dest);
        try std.testing.expectEqualSlices(u8, &hash, &try fileSha256(source));
    };
}

fn sameOrder(_: ?*anyopaque, _: c_int, _: ?*const anyopaque, _: c_int, _: ?*const anyopaque) callconv(.c) c_int {
    return 0;
}

test "cli migrate --dry-run reports unsupported sources and extension needs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var current_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const current_path = try testingDbPath(&current_buffer, tmp.sub_path[0..], "dry-current.zova");
    try createHealthyDatabase(current_path);
    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try testingDbPath(&dest_buffer, tmp.sub_path[0..], "dry-dest.zova");
    var current = try runCli(&.{ "zova", "migrate", "--dry-run", "--json", current_path, dest_path });
    defer current.deinit();
    try std.testing.expectEqual(@as(u8, 3), current.code);
    var current_json = try parseJson(current.stdout);
    defer current_json.deinit();
    try expectJsonString(current_json.value.object, "failure", "NoMigrationPath");
    try expectJsonString(current_json.value.object, "preflight", "skipped");
    try expectJsonString(current_json.value.object, "compatibility", "current");
    try expectPathMissing(dest_path);

    // A source that does not exist is an open error, like the migration.
    var missing_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const missing_path = try testingDbPath(&missing_buffer, tmp.sub_path[0..], "dry-missing.zova");
    var missing = try runCli(&.{ "zova", "migrate", "--dry-run", "--json", missing_path, dest_path });
    defer missing.deinit();
    try std.testing.expectEqual(@as(u8, 3), missing.code);
    var missing_json = try parseJson(missing.stderr);
    defer missing_json.deinit();
    try expectJsonString(missing_json.value.object, "status", "error");

    // A format-9 source with an extension Zova does not bundle needs one.
    var ext_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const ext_path = try testingDbPath(&ext_buffer, tmp.sub_path[0..], "dry-ext.zova");
    try copyFixtureFile("tests/fixtures/format-9.zova", ext_path);
    {
        var raw = try zova.sqlite.Database.open(ext_path);
        defer raw.deinit();
        try raw.exec(
            \\insert into _zova_extensions
            \\  (name, version, storage_prefix, zova_abi_min, capabilities, required, installed_at_unix, manifest_json)
            \\values ('dryrun', '0.1.0', '_zova_ext_dryrun_', '2.0.0-alpha.5', 'sql', 1, 0, '')
        );
        try raw.exec("create table _zova_ext_dryrun_meta (key text primary key, value text not null)");
    }
    var ext = try runCli(&.{ "zova", "migrate", "--dry-run", "--json", ext_path, dest_path });
    defer ext.deinit();
    try std.testing.expectEqual(@as(u8, 3), ext.code);
    var ext_json = try parseJson(ext.stdout);
    defer ext_json.deinit();
    try expectJsonString(ext_json.value.object, "failure", "ExtensionUnavailable");
    var found = false;
    for (ext_json.value.object.get("extensions").?.array.items) |item| {
        const name = item.object.get("name").?.string;
        if (!std.mem.eql(u8, name, "dryrun")) continue;
        found = true;
        try expectJsonBool(item.object, "bundled", false);
        try expectJsonBool(item.object, "available", false);
        try expectJsonString(item.object, "error", "ExtensionUnavailable");
    }
    try std.testing.expect(found);

    // Without verification no extension code is loaded, so the plan passes.
    var noverify = try runCli(&.{ "zova", "migrate", "--dry-run", "--no-verify", ext_path, dest_path });
    defer noverify.deinit();
    try std.testing.expectEqual(@as(u8, 0), noverify.code);
    try expectContains(noverify.stdout, "dryrun");
    try expectContains(noverify.stdout, "needs bundle");
    try expectPathMissing(dest_path);

    var duplicate = try runCli(&.{ "zova", "migrate", "--dry-run", "--dry-run", ext_path, dest_path });
    defer duplicate.deinit();
    try std.testing.expectEqual(@as(u8, 2), duplicate.code);
}

test "cli migrate argument and destination errors are bounded" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "migrate-arg-source.zova");
    try copyFixtureFile("tests/fixtures/format-9.zova", source_path);

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try testingDbPath(&dest_buffer, tmp.sub_path[0..], "migrate-arg-dest.zova");

    // create existing dest
    try createHealthyDatabase(dest_path);

    const cases = [_]struct {
        args: []const []const u8,
        expect_json: bool,
        expected_code: u8,
    }{
        .{ .args = &.{ "zova", "migrate" }, .expect_json = false, .expected_code = 2 },
        .{ .args = &.{ "zova", "migrate", source_path }, .expect_json = false, .expected_code = 2 },
        .{ .args = &.{ "zova", "migrate", "--json", "--json", source_path, dest_path }, .expect_json = true, .expected_code = 2 },
        .{ .args = &.{ "zova", "migrate", "--no-verify", "--no-verify", source_path, dest_path }, .expect_json = false, .expected_code = 2 },
        .{ .args = &.{ "zova", "migrate", "--wat", source_path, dest_path }, .expect_json = false, .expected_code = 2 },
        .{ .args = &.{ "zova", "migrate", "--plain-wal", source_path, dest_path }, .expect_json = false, .expected_code = 2 },
        .{ .args = &.{ "zova", "migrate", source_path, source_path }, .expect_json = false, .expected_code = 2 },
        .{ .args = &.{ "zova", "migrate", source_path, dest_path, "extra" }, .expect_json = false, .expected_code = 2 },
    };
    for (cases) |case| {
        var result = try runCli(case.args);
        defer result.deinit();
        try std.testing.expectEqual(case.expected_code, result.code);
        if (case.expect_json) {
            var parsed = try parseJson(result.stderr);
            defer parsed.deinit();
            try expectJsonString(parsed.value.object, "command", "migrate");
            try expectJsonString(parsed.value.object, "status", "error");
        } else {
            try expectContains(result.stderr, "usage error");
        }
        // ensure no destination was created for usage errors (first dest remains but no extra file)
        try std.testing.expect(std.mem.indexOf(u8, result.stdout, "_zova_") == null);
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, "_zova_") == null);
    }

    // existing destination must fail and not overwrite
    var existing_hash = try fileSha256(dest_path);
    var existing = try runCli(&.{ "zova", "migrate", "--json", source_path, dest_path });
    defer existing.deinit();
    try std.testing.expectEqual(@as(u8, 3), existing.code);
    var existing_json = try parseJson(existing.stderr);
    defer existing_json.deinit();
    try expectJsonString(existing_json.value.object, "command", "migrate");
    try std.testing.expect(existing_json.value.object.get("error") != null);
    const after_hash = try fileSha256(dest_path);
    try std.testing.expectEqualSlices(u8, &existing_hash, &after_hash);

    // missing parent directory
    var missing_parent_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const missing_parent_path = try std.fmt.bufPrintSentinel(&missing_parent_buffer, ".zig-cache/tmp/{s}/no_such_dir/dest.zova", .{tmp.sub_path}, 0);
    var missing_parent = try runCli(&.{ "zova", "migrate", source_path, missing_parent_path });
    defer missing_parent.deinit();
    try std.testing.expectEqual(@as(u8, 3), missing_parent.code);
}

test "cli migrate explains why it refuses a Zova 2 source" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "zova2-source.zova");
    try createHealthyDatabase(source_path);
    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try testingDbPath(&dest_buffer, tmp.sub_path[0..], "zova2-dest.zova");

    var json = try runCli(&.{ "zova", "migrate", "--json", source_path, dest_path });
    defer json.deinit();
    try std.testing.expectEqual(@as(u8, 3), json.code);
    var parsed = try parseJson(json.stderr);
    defer parsed.deinit();
    try expectJsonString(parsed.value.object, "error", "NoMigrationPath");
    try expectJsonString(parsed.value.object, "message", zova.MigrationRefusal.zova2.message());

    var text = try runCli(&.{ "zova", "migrate", source_path, dest_path });
    defer text.deinit();
    try std.testing.expectEqual(@as(u8, 3), text.code);
    try expectContains(text.stderr, "NoMigrationPath: already a Zova 2 database");
    try expectPathMissing(dest_path);
}

test "cli migrate and its dry run convert a plain-WAL set with named stores (#687)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/set", .{tmp.sub_path[0..]});
    defer allocator.free(dir);
    const source = try copyStateSet(allocator, dir, "alpha1-named-format-16", &.{ ".zova", ".objects.zova", ".archive.objects.zova", ".images.vectors.zova" });
    defer allocator.free(source);
    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest = try testingDbPath(&dest_buffer, tmp.sub_path[0..], "converted.zova");

    var dry = try runCli(&.{ "zova", "migrate", "--dry-run", "--json", source, dest });
    defer dry.deinit();
    try expectCliCode(&dry, 0);
    var dry_json = try parseJson(dry.stdout);
    defer dry_json.deinit();
    try expectJsonString(dry_json.value.object, "status", "ok");
    try expectJsonString(dry_json.value.object, "preflight", "passed");
    try std.testing.expect(dry_json.value.object.get("recovery_directory").? == .null);
    try expectContains(dry.stdout, "converted.objects.archive.zova");
    try expectContains(dry.stdout, "converted.vectors.images.zova");
    try expectPathMissing(dest);

    var text = try runCli(&.{ "zova", "migrate", source, dest });
    defer text.deinit();
    try expectCliCode(&text, 0);
    try expectContains(text.stdout, "commit_protocol: cwal");
    var check = try runCli(&.{ "zova", "check", "--deep", dest });
    defer check.deinit();
    try expectCliCode(&check, 0);
}

test "cli migrate handles unsupported formats and no-verify" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // current format source -> NoMigrationPath
    var current_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const current_path = try testingDbPath(&current_buffer, tmp.sub_path[0..], "migrate-current.zova");
    try createHealthyDatabase(current_path);
    var current_dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const current_dest = try testingDbPath(&current_dest_buffer, tmp.sub_path[0..], "migrate-current-dest.zova");
    var current = try runCli(&.{ "zova", "migrate", "--json", current_path, current_dest });
    defer current.deinit();
    try std.testing.expectEqual(@as(u8, 3), current.code);
    var current_json = try parseJson(current.stderr);
    defer current_json.deinit();
    try expectJsonString(current_json.value.object, "command", "migrate");
    try std.testing.expect(current_json.value.object.get("error") != null);
    try expectPathMissing(current_dest);

    // legacy (8) and future (17)
    var legacy_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const legacy_path = try testingDbPath(&legacy_buffer, tmp.sub_path[0..], "migrate-legacy.zova");
    try createSyntheticFormatDatabase(legacy_path, "8");
    var legacy_dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const legacy_dest = try testingDbPath(&legacy_dest_buffer, tmp.sub_path[0..], "migrate-legacy-dest.zova");
    var legacy = try runCli(&.{ "zova", "migrate", "--json", legacy_path, legacy_dest });
    defer legacy.deinit();
    try std.testing.expectEqual(@as(u8, 3), legacy.code);
    var legacy_json = try parseJson(legacy.stderr);
    defer legacy_json.deinit();
    try expectJsonString(legacy_json.value.object, "command", "migrate");
    try expectPathMissing(legacy_dest);

    var future_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const future_path = try testingDbPath(&future_buffer, tmp.sub_path[0..], "migrate-future.zova");
    try createSyntheticFormatDatabase(future_path, "17");
    var future_dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const future_dest = try testingDbPath(&future_dest_buffer, tmp.sub_path[0..], "migrate-future-dest.zova");
    var future = try runCli(&.{ "zova", "migrate", "--json", future_path, future_dest });
    defer future.deinit();
    try std.testing.expectEqual(@as(u8, 3), future.code);
    try expectPathMissing(future_dest);

    // --no-verify still migrates
    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "migrate-noverify-source.zova");
    try copyFixtureFile("tests/fixtures/format-9.zova", source_path);
    var noverify_dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const noverify_dest = try testingDbPath(&noverify_dest_buffer, tmp.sub_path[0..], "migrate-noverify-dest.zova");
    var noverify = try runCli(&.{ "zova", "migrate", "--json", "--no-verify", source_path, noverify_dest });
    defer noverify.deinit();
    try std.testing.expectEqual(@as(u8, 0), noverify.code);
    var noverify_json = try parseJson(noverify.stdout);
    defer noverify_json.deinit();
    try expectJsonBool(noverify_json.value.object, "verified", false);
    try expectJsonInt(noverify_json.value.object, "source_format", 9);
    try expectJsonInt(noverify_json.value.object, "destination_format", 16);
    // no-verify destination still passes deep check (separate)
    var check = try runCli(&.{ "zova", "check", "--deep", noverify_dest });
    defer check.deinit();
    try std.testing.expectEqual(@as(u8, 0), check.code);
}

/// Parse every stderr line as a progress event and return how many there were.
/// Checks the event shape, that `done` never exceeds `total`, and that the
/// last event of `last_phase` is complete.
fn expectProgressEvents(stderr: []const u8, command: []const u8, phases: []const []const u8, last_phase: []const u8) !usize {
    var count: usize = 0;
    var seen: [4]bool = @splat(false);
    var last_done: i64 = -1;
    var last_total: i64 = -1;
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var event = try parseJson(line);
        defer event.deinit();
        const object = event.value.object;
        try expectJsonInt(object, "cli_json_version", 1);
        try expectJsonString(object, "event", "progress");
        try expectJsonString(object, "command", command);
        const phase = object.get("phase").?.string;
        const done = object.get("done").?.integer;
        const total = object.get("total").?.integer;
        try std.testing.expect(done <= total);
        try std.testing.expect(object.get("member") != null);
        const slot = object.get("slot").?.integer;
        if (object.get("member").? != .string or std.mem.eql(u8, object.get("member").?.string, "main")) try std.testing.expectEqual(@as(i64, 0), slot);
        for (phases, 0..) |want, index| {
            if (std.mem.eql(u8, want, phase)) seen[index] = true;
        }
        if (std.mem.eql(u8, phase, last_phase)) {
            last_done = done;
            last_total = total;
        }
        count += 1;
    }
    for (phases, 0..) |_, index| try std.testing.expect(seen[index]);
    try std.testing.expectEqual(last_total, last_done);
    return count;
}

test "cli migrate --json --progress writes progress events to stderr" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "progress-source.zova");
    try copyFixtureFile("tests/fixtures/format-9.zova", source_path);
    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try testingDbPath(&dest_buffer, tmp.sub_path[0..], "progress-dest.zova");
    var quiet_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const quiet_path = try testingDbPath(&quiet_buffer, tmp.sub_path[0..], "progress-quiet.zova");

    var result = try runCli(&.{ "zova", "migrate", "--json", "--progress", source_path, dest_path });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.code);
    // The final result object is unchanged and alone on stdout.
    var final = try parseJson(result.stdout);
    defer final.deinit();
    try expectJsonString(final.value.object, "status", "ok");
    try std.testing.expect(final.value.object.get("event") == null);
    _ = try expectProgressEvents(result.stderr, "migrate", &.{ "copy", "migrate", "verify", "publish" }, "publish");

    // Without --progress, a non-terminal stderr stays empty.
    var quiet = try runCli(&.{ "zova", "migrate", "--json", source_path, quiet_path });
    defer quiet.deinit();
    try std.testing.expectEqual(@as(u8, 0), quiet.code);
    try std.testing.expectEqual(@as(usize, 0), quiet.stderr.len);
}

test "cli backup and compact report progress on request" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "progress-ops.zova");
    try createHealthyDatabase(source_path);
    var backup_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const backup_path = try testingDbPath(&backup_buffer, tmp.sub_path[0..], "progress-backup.zova");
    var compact_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const compact_path = try testingDbPath(&compact_buffer, tmp.sub_path[0..], "progress-compact.zova");
    var quiet_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const quiet_path = try testingDbPath(&quiet_buffer, tmp.sub_path[0..], "progress-quiet.zova");
    var restored_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const restored_path = try testingDbPath(&restored_buffer, tmp.sub_path[0..], "progress-restored.zova");

    // Text lines on a non-terminal stderr; stdout keeps the usual result.
    var backup = try runCli(&.{ "zova", "backup", "--progress", source_path, backup_path });
    defer backup.deinit();
    try std.testing.expectEqual(@as(u8, 0), backup.code);
    try expectContains(backup.stdout, "backup: ok");
    try expectContains(backup.stderr, "backup: copy main 100% (");
    try expectContains(backup.stderr, " pages)\n");
    try expectContains(backup.stderr, "backup: verify 100% (");
    try std.testing.expect(std.mem.indexOf(u8, backup.stderr, "\r") == null);

    var compact = try runCli(&.{ "zova", "compact", "--json", "--progress", source_path, compact_path });
    defer compact.deinit();
    try std.testing.expectEqual(@as(u8, 0), compact.code);
    var compact_json = try parseJson(compact.stdout);
    defer compact_json.deinit();
    try expectJsonString(compact_json.value.object, "command", "compact");
    _ = try expectProgressEvents(compact.stderr, "compact", &.{ "copy", "verify" }, "verify");

    var quiet = try runCli(&.{ "zova", "backup", source_path, quiet_path });
    defer quiet.deinit();
    try std.testing.expectEqual(@as(u8, 0), quiet.code);
    try std.testing.expectEqual(@as(usize, 0), quiet.stderr.len);

    // Restore has no progress reporting.
    var restore = try runCli(&.{ "zova", "restore", "--progress", backup_path, restored_path });
    defer restore.deinit();
    try std.testing.expectEqual(@as(u8, 2), restore.code);
    try expectPathMissing(restored_path);

    var duplicate = try runCli(&.{ "zova", "backup", "--progress", "--progress", source_path, restored_path });
    defer duplicate.deinit();
    try std.testing.expectEqual(@as(u8, 2), duplicate.code);
    try expectContains(duplicate.stderr, "duplicate --progress");
}

test "cli migrate reports derived bound stores accurately" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Build a bound set in tmp like migration parity tests do
    var set_dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const set_dir = try std.fmt.bufPrint(&set_dir_buffer, ".zig-cache/tmp/{s}/migrate-bound", .{tmp.sub_path});

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try std.fmt.bufPrintSentinel(&main_buffer, "{s}/main.zova", .{set_dir}, 0);
    var objects_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const objects_path = try std.fmt.bufPrintSentinel(&objects_buffer, "{s}/main.objects.zova", .{set_dir}, 0);
    var vectors_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const vectors_path = try std.fmt.bufPrintSentinel(&vectors_buffer, "{s}/main.vectors.zova", .{set_dir}, 0);
    var graphs_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const graphs_path = try std.fmt.bufPrintSentinel(&graphs_buffer, "{s}/main.graphs.zova", .{set_dir}, 0);

    try setupMigrateBoundSet(&tmp, set_dir, main_path, objects_path, vectors_path, graphs_path);

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try std.fmt.bufPrintSentinel(&dest_buffer, "{s}/dest.zova", .{set_dir}, 0);

    var result = try runCli(&.{ "zova", "migrate", "--json", main_path, dest_path });
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.code);
    var parsed = try parseJson(result.stdout);
    defer parsed.deinit();
    const root = parsed.value.object;
    try expectJsonInt(root, "source_format", 9);
    try expectJsonInt(root, "destination_format", 16);
    const bound = root.get("bound_stores") orelse return error.MissingJsonField;
    try std.testing.expectEqual(std.json.Value.object, std.meta.activeTag(bound));

    const expected_objects = try std.fmt.allocPrint(std.testing.allocator, "{s}.objects.zova", .{dest_path[0 .. dest_path.len - ".zova".len]});
    defer std.testing.allocator.free(expected_objects);
    const expected_vectors = try std.fmt.allocPrint(std.testing.allocator, "{s}.vectors.zova", .{dest_path[0 .. dest_path.len - ".zova".len]});
    defer std.testing.allocator.free(expected_vectors);
    const expected_graphs = try std.fmt.allocPrint(std.testing.allocator, "{s}.graphs.zova", .{dest_path[0 .. dest_path.len - ".zova".len]});
    defer std.testing.allocator.free(expected_graphs);

    try expectJsonString(bound.object, "objects", expected_objects);
    try expectJsonString(bound.object, "vectors", expected_vectors);
    try expectJsonString(bound.object, "graphs", expected_graphs);

    // files actually exist and no private names leaked
    try expectFileExists(std.Io.Dir.cwd(), expected_objects);
    try expectFileExists(std.Io.Dir.cwd(), expected_vectors);
    try expectFileExists(std.Io.Dir.cwd(), expected_graphs);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "_zova_bound_stores") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "select") == null);

    // dest is healthy
    var check = try runCli(&.{ "zova", "check", "--deep", "--json", dest_path });
    defer check.deinit();
    try std.testing.expectEqual(@as(u8, 0), check.code);
}

test "cli migrate busy source is rejected without publication" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "migrate-busy-source.zova");
    try copyFixtureFile("tests/fixtures/format-9.zova", source_path);
    const before_hash = try fileSha256(source_path);

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try testingDbPath(&dest_buffer, tmp.sub_path[0..], "migrate-busy-dest.zova");

    // Hold a write lock on the source
    var lock = try zova.sqlite.Database.open(source_path);
    defer lock.deinit();
    try lock.exec("begin immediate");

    var json = try runCli(&.{ "zova", "migrate", "--json", source_path, dest_path });
    defer json.deinit();
    try std.testing.expectEqual(@as(u8, 3), json.code);
    var parsed = try parseJson(json.stderr);
    defer parsed.deinit();
    try expectJsonString(parsed.value.object, "command", "migrate");
    try expectJsonString(parsed.value.object, "status", "error");
    const err_val = parsed.value.object.get("error") orelse return error.MissingJsonField;
    const err_str = switch (err_val) {
        .string => |s| s,
        else => return error.MissingJsonField,
    };
    try std.testing.expect(std.mem.eql(u8, err_str, "Busy") or std.mem.eql(u8, err_str, "Locked"));
    try expectPathMissing(dest_path);
    const after_hash = try fileSha256(source_path);
    try std.testing.expectEqualSlices(u8, &before_hash, &after_hash);

    // text mode also reports busy without leaking private names
    var text_dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const text_dest_path = try testingDbPath(&text_dest_buffer, tmp.sub_path[0..], "migrate-busy-dest-text.zova");
    var text = try runCli(&.{ "zova", "migrate", source_path, text_dest_path });
    defer text.deinit();
    try std.testing.expectEqual(@as(u8, 3), text.code);
    try std.testing.expect(std.mem.indexOf(u8, text.stderr, "Busy") != null or std.mem.indexOf(u8, text.stderr, "Locked") != null);
    try std.testing.expect(std.mem.indexOf(u8, text.stderr, "_zova_") == null);
    try expectPathMissing(text_dest_path);
}

test "cli migrate verification failure is reported without publication" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&source_buffer, tmp.sub_path[0..], "migrate-verify-source.zova");
    try copyFixtureFile("tests/fixtures/format-9.zova", source_path);
    const before_hash = try fileSha256(source_path);

    // Corrupt a chunk relation in the migratable source so staged copy fails verification
    {
        var raw = try zova.sqlite.Database.open(source_path);
        defer raw.deinit();
        // Corrupt first chunk's data but keep size_bytes, so hash mismatch -> verification fails
        try raw.exec("update _zova_chunks set data = randomblob(size_bytes) where rowid = (select rowid from _zova_chunks limit 1)");
    }
    // Ensure probe still sees migratable
    {
        const info = try zova.probeDatabaseFormat(source_path);
        try std.testing.expectEqual(@as(u32, 9), info.format_version);
        try std.testing.expectEqual(zova.FormatCompatibility.migratable, info.compatibility);
    }

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try testingDbPath(&dest_buffer, tmp.sub_path[0..], "migrate-verify-dest.zova");

    var json = try runCli(&.{ "zova", "migrate", "--json", source_path, dest_path });
    defer json.deinit();
    try std.testing.expectEqual(@as(u8, 4), json.code);
    var parsed = try parseJson(json.stderr);
    defer parsed.deinit();
    try expectJsonString(parsed.value.object, "command", "migrate");
    try expectJsonString(parsed.value.object, "status", "error");
    // kind is "verification failed" for verification errors
    const kind_val = parsed.value.object.get("kind") orelse return error.MissingJsonField;
    try std.testing.expect(std.mem.indexOf(u8, kind_val.string, "verification") != null);
    try std.testing.expect(std.mem.indexOf(u8, json.stderr, "_zova_") == null);
    try std.testing.expect(std.mem.indexOf(u8, json.stderr, "select") == null);
    try expectPathMissing(dest_path);
    // source preserved
    const after_hash = try fileSha256(source_path);
    // hash should differ from before due to corruption, but not further changed by failed migrate
    // re-hash after migrate should equal hash after corruption (i.e., stable)
    const corrupted_hash = after_hash;
    var second_json = try runCli(&.{ "zova", "migrate", "--json", source_path, dest_path });
    defer second_json.deinit();
    try std.testing.expectEqual(@as(u8, 4), second_json.code);
    const after_second_hash = try fileSha256(source_path);
    try std.testing.expectEqualSlices(u8, &corrupted_hash, &after_second_hash);
    try expectPathMissing(dest_path);

    // --no-verify would still publish (but we don't test that it bypasses verification here to avoid masking)
    _ = before_hash;
}

fn copyFixtureFile(fixture_path: []const u8, dest_path: [:0]const u8) !void {
    try std.Io.Dir.cwd().copyFile(fixture_path, std.Io.Dir.cwd(), dest_path, defaultIo(), .{});
}

/// The SQLite header of the database at `path` says WAL mode.
fn fileHeaderIsWal(path: [:0]const u8) !bool {
    const io = defaultIo();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, std.testing.allocator, .limited(64 * 1024 * 1024));
    defer std.testing.allocator.free(bytes);
    return bytes[18] == 2 and bytes[19] == 2;
}

fn fileSha256(path: [:0]const u8) ![32]u8 {
    const io = defaultIo();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, std.testing.allocator, .limited(64 * 1024 * 1024));
    defer std.testing.allocator.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

fn createSyntheticFormatDatabase(path: [:0]const u8, version_text: []const u8) !void {
    try createHealthyDatabase(path);
    var raw = try zova.sqlite.Database.open(path);
    defer raw.deinit();
    var stmt = try raw.prepare("update _zova_meta set value = ? where key = 'format_version'");
    defer stmt.deinit();
    try stmt.bindText(1, version_text);
    _ = try stmt.step();
}

fn setupMigrateBoundSet(
    tmp: *std.testing.TmpDir,
    set_dir: []const u8,
    main_path: [:0]const u8,
    objects_path: [:0]const u8,
    vectors_path: [:0]const u8,
    graphs_path: [:0]const u8,
) !void {
    const io = defaultIo();
    try std.Io.Dir.cwd().createDirPath(io, set_dir);
    try copyFixtureFile("tests/fixtures/bound-main-format-9.zova", main_path);
    try copyFixtureFile("tests/fixtures/bound-main-format-9.objects.zova", objects_path);
    try copyFixtureFile("tests/fixtures/bound-main-format-9.vectors.zova", vectors_path);
    try copyFixtureFile("tests/fixtures/bound-main-format-9.graphs.zova", graphs_path);
    var raw = try zova.sqlite.Database.open(main_path);
    defer raw.deinit();
    const updates = [_]struct { role: []const u8, path: [:0]const u8 }{
        .{ .role = "object_store", .path = objects_path },
        .{ .role = "vector_store", .path = vectors_path },
        .{ .role = "graph_store", .path = graphs_path },
    };
    for (updates) |entry| {
        var stmt = try raw.prepare("update _zova_bound_stores set path = ?1 where role = ?2");
        defer stmt.deinit();
        try stmt.bindText(1, entry.path);
        try stmt.bindText(2, entry.role);
        _ = try stmt.step();
        try stmt.reset();
    }
    _ = tmp;
}

fn createHealthyDatabase(path: [:0]const u8) !void {
    var db = try zova.Database.create(path);
    defer db.deinit();

    try db.exec(
        \\create table documents (
        \\  id integer primary key,
        \\  object_id blob not null,
        \\  vector_id text not null,
        \\  title text not null
        \\)
    );

    const id = try db.putObject("hello object");
    try insertDocument(&db, id, "doc-1", "hello.txt");
    try db.createVectorCollection("docs", .{ .dimensions = 2, .metric = .l2 });
    try db.putVector("docs", "doc-1", .{ .f32 = &.{ 7.25, 8.5 } });
    try db.putObjectChunk(zova.objectChunkId("hidden chunk bytes"), "hidden chunk bytes");

    var writer = try db.objectWriter(std.testing.allocator);
    defer writer.deinit();
    try writer.write("streamed ");
    try writer.write("object");
    _ = try writer.finish();
}

fn createCorruptObjectDatabase(path: [:0]const u8) !void {
    {
        var db = try zova.Database.create(path);
        defer db.deinit();
        _ = try db.putObject("corrupt me");
    }

    var raw = try zova.sqlite.Database.open(path);
    defer raw.deinit();
    try raw.exec("update _zova_chunks set data = zeroblob(size_bytes) where chunk_hash = (select chunk_hash from _zova_chunks limit 1)");
}

fn addRichUserSqlFixture(path: [:0]const u8) !void {
    var db = try zova.Database.open(path);
    defer db.deinit();

    try db.exec(
        \\create table attachments (
        \\  id integer primary key,
        \\  label text not null,
        \\  payload blob not null
        \\);
        \\create table attachment_audit (
        \\  attachment_id integer not null,
        \\  label text not null
        \\);
        \\create index attachments_label_idx on attachments(label);
        \\create view attachment_labels as
        \\  select id, label from attachments;
        \\create trigger attachments_ai after insert on attachments
        \\begin
        \\  insert into attachment_audit (attachment_id, label) values (new.id, new.label);
        \\end;
    );

    var insert = try db.prepare("insert into attachments (label, payload) values (?, ?)");
    defer insert.deinit();
    try insert.bindText(1, "invoice");
    try insert.bindBlob(2, "secret blob value");
    try std.testing.expectEqual(zova.sqlite.Step.done, try insert.step());
}

fn expectRichUserSqlFixture(path: [:0]const u8) !void {
    var db = try zova.Database.open(path);
    defer db.deinit();

    try std.testing.expectEqual(@as(i64, 1), try countRows(&db, "select count(*) from attachments"));
    try std.testing.expectEqual(@as(i64, 1), try countRows(&db, "select count(*) from attachment_audit"));
    try std.testing.expectEqual(@as(i64, 1), try countRows(&db, "select count(*) from attachment_labels where label = 'invoice'"));

    var payload = try db.prepare("select payload from attachments where label = 'invoice'");
    defer payload.deinit();
    try std.testing.expectEqual(zova.sqlite.Step.row, try payload.step());
    try std.testing.expectEqualStrings("secret blob value", payload.columnBlob(0));

    try db.exec("insert into attachments (label, payload) values ('receipt', x'010203')");
    try std.testing.expectEqual(@as(i64, 2), try countRows(&db, "select count(*) from attachment_audit"));
}

fn expectHealthyCopy(path: [:0]const u8) !void {
    var db = try zova.Database.open(path);
    defer db.deinit();

    try std.testing.expectEqual(@as(i64, 1), try countRows(&db, "select count(*) from documents"));

    var object_row = try db.prepare("select object_id from documents order by id limit 1");
    defer object_row.deinit();
    try std.testing.expectEqual(zova.sqlite.Step.row, try object_row.step());
    const object_blob = object_row.columnBlob(0);
    try std.testing.expectEqual(@as(usize, 32), object_blob.len);
    var object_id: zova.ObjectId = undefined;
    @memcpy(object_id[0..], object_blob);

    var object = try db.getObject(std.testing.allocator, object_id);
    defer object.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("hello object", object.bytes);

    var results = try db.searchVectors(std.testing.allocator, "docs", .{ .f32 = &.{ 7.25, 8.5 } }, 1);
    defer results.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), results.items.len);
    try std.testing.expectEqualStrings("doc-1", results.items[0].id);

    var loose = try db.getObjectChunk(std.testing.allocator, zova.objectChunkId("hidden chunk bytes"));
    defer loose.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("hidden chunk bytes", loose.bytes);
}

fn insertDocument(db: *zova.Database, object_id: zova.ObjectId, vector_id: []const u8, title: []const u8) !void {
    var insert = try db.prepare("insert into documents (object_id, vector_id, title) values (?, ?, ?)");
    defer insert.deinit();
    try insert.bindBlob(1, &object_id);
    try insert.bindText(2, vector_id);
    try insert.bindText(3, title);
    try std.testing.expectEqual(zova.sqlite.Step.done, try insert.step());
}

fn countRows(db: *zova.Database, sql: [:0]const u8) !i64 {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();

    try std.testing.expectEqual(zova.sqlite.Step.row, try stmt.step());
    return stmt.columnInt64(0);
}

fn countRawRows(db: *zova.sqlite.Database, sql: [:0]const u8) !i64 {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();

    try std.testing.expectEqual(zova.sqlite.Step.row, try stmt.step());
    return stmt.columnInt64(0);
}

fn createUnavailableExtensionFixture(db_path: [:0]const u8) !void {
    {
        var db = try zova.Database.create(db_path);
        defer db.deinit();
    }
    var raw = try zova.sqlite.Database.open(db_path);
    defer raw.deinit();
    try raw.exec(
        \\insert into _zova_extensions
        \\  (name, version, storage_prefix, zova_abi_min, capabilities, required, installed_at_unix, manifest_json)
        \\values ('test', '0.1.0', '_zova_ext_test_', '2.0.0-alpha.5', 'sql', 1, 0, '')
    );
    try raw.exec("create table _zova_ext_test_meta (key text primary key, value text not null)");
}

fn testingDbPath(buffer: []u8, sub_path: []const u8, name: []const u8) ![:0]u8 {
    return try std.fmt.bufPrintSentinel(buffer, ".zig-cache/tmp/{s}/{s}", .{ sub_path, name }, 0);
}

extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
// The Windows C runtime has no setenv; _putenv_s updates the environment that
// its getenv, used by the CLI, reads.
extern fn _putenv_s(name: [*:0]const u8, value: [*:0]const u8) c_int;

fn setTestEnv(name: []const u8, value: []const u8) !void {
    const allocator = std.testing.allocator;
    const name_z = try allocator.dupeSentinel(u8, name, 0);
    defer allocator.free(name_z);
    const value_z = try allocator.dupeSentinel(u8, value, 0);
    defer allocator.free(value_z);
    const result = if (builtin.os.tag == .windows)
        _putenv_s(name_z.ptr, value_z.ptr)
    else
        setenv(name_z.ptr, value_z.ptr, 1);
    if (result != 0) return error.SetEnvFailed;
}

fn defaultIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, haystack, needle) != null);
}

fn expectFileExists(dir: std.Io.Dir, sub_path: []const u8) !void {
    const io = defaultIo();
    var file = try dir.openFile(io, sub_path, .{});
    file.close(io);
}

fn expectPathMissing(path: []const u8) !void {
    const io = defaultIo();
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    file.close(io);
    return error.UnexpectedFile;
}

fn expectArtifactHasSymbol(path: []const u8, symbol: []const u8) !void {
    try expectArtifactNonEmpty(path);

    var result = try runSymbolTool(path);
    defer result.deinit();
    try std.testing.expectEqual(@as(u8, 0), result.code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, symbol) != null or
        std.mem.indexOf(u8, result.stderr, symbol) != null);
}

fn expectArtifactNonEmpty(path: []const u8) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(defaultIo(), path, std.testing.allocator, .limited(256 * 1024 * 1024));
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(bytes.len > 0);
}

fn runSymbolTool(path: []const u8) !ProcessResult {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const argv = [_][]const u8{ "nm", path };
    return runProcessForTest(&argv, null, null);
}

fn runZigBridgeArtifactCommand(
    comptime mode: []const u8,
    source_path: []const u8,
    output_path: []const u8,
    cache_path: []const u8,
    global_cache_path: []const u8,
) !ProcessResult {
    const allocator = std.testing.allocator;
    const emit_arg = try std.fmt.allocPrint(allocator, "-femit-bin={s}", .{output_path});
    defer allocator.free(emit_arg);
    const root_arg = try std.fmt.allocPrint(allocator, "-Mroot={s}", .{source_path});
    defer allocator.free(root_arg);
    const zova_root_path = try std.fs.path.join(allocator, &.{ cli.source_root, "src/root.zig" });
    defer allocator.free(zova_root_path);
    const zova_arg = try std.fmt.allocPrint(allocator, "-Mzova={s}", .{zova_root_path});
    defer allocator.free(zova_arg);
    const sqlite_vendor_dir = try std.fmt.allocPrint(allocator, "sqlite{s}", .{zova.version.sqlite_version});
    defer allocator.free(sqlite_vendor_dir);
    const sqlite_include_path = try std.fs.path.join(allocator, &.{ cli.source_root, "vendor", sqlite_vendor_dir });
    defer allocator.free(sqlite_include_path);
    const zova_build_options_path = try std.fs.path.join(allocator, &.{ cache_path, "zova_build_options.zig" });
    defer allocator.free(zova_build_options_path);
    try std.Io.Dir.cwd().createDirPath(defaultIo(), cache_path);
    try std.Io.Dir.cwd().writeFile(defaultIo(), .{
        .sub_path = zova_build_options_path,
        .data = "pub const enable_dynamic_extensions = true;\n",
    });
    const zova_build_options_arg = try std.fmt.allocPrint(allocator, "-Mzova_build_options={s}", .{zova_build_options_path});
    defer allocator.free(zova_build_options_arg);

    const command = comptime if (std.mem.eql(u8, mode, "build-obj"))
        "build-obj"
    else if (std.mem.eql(u8, mode, "build-lib-static"))
        "build-lib"
    else
        @compileError("unsupported bridge artifact command");

    if (comptime std.mem.eql(u8, mode, "build-lib-static")) {
        const argv = [_][]const u8{
            cli.zig_exe,
            command,
            "-static",
            "-fPIC",
            "-lc",
            emit_arg,
            "--cache-dir",
            cache_path,
            "--global-cache-dir",
            global_cache_path,
            "--name",
            "bridge_artifact_extension",
            "--dep",
            "zova",
            root_arg,
            "-I",
            sqlite_include_path,
            "--dep",
            "zova_build_options",
            zova_arg,
            zova_build_options_arg,
        };
        return runProcessForTest(&argv, cache_path, global_cache_path);
    }

    const argv = [_][]const u8{
        cli.zig_exe,
        command,
        "-fPIC",
        "-lc",
        emit_arg,
        "--cache-dir",
        cache_path,
        "--global-cache-dir",
        global_cache_path,
        "--name",
        "bridge_artifact_extension",
        "--dep",
        "zova",
        root_arg,
        "-I",
        sqlite_include_path,
        "--dep",
        "zova_build_options",
        zova_arg,
        zova_build_options_arg,
    };
    return runProcessForTest(&argv, cache_path, global_cache_path);
}

fn runProcessForTest(argv: []const []const u8, cache_path: ?[]const u8, global_cache_path: ?[]const u8) !ProcessResult {
    return runProcessForTestInCwd(argv, cache_path, global_cache_path, null);
}

fn runProcessForTestInCwd(argv: []const []const u8, cache_path: ?[]const u8, global_cache_path: ?[]const u8, cwd: ?[]const u8) !ProcessResult {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try copyTestEnv(&env, "PATH");
    if (env.get("PATH") == null) try env.put("PATH", "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin");
    try copyTestEnv(&env, "HOME");
    try copyTestEnv(&env, "TMPDIR");
    try copyTestEnv(&env, "TMP");
    try copyTestEnv(&env, "TEMP");
    try copyTestEnv(&env, "DYLD_LIBRARY_PATH");
    try copyTestEnv(&env, "LD_LIBRARY_PATH");
    try copyTestEnv(&env, "ZIG_GLOBAL_CACHE_DIR");
    if (global_cache_path) |path| {
        try env.put("ZIG_GLOBAL_CACHE_DIR", path);
        try env.put("HOME", path);
    }
    if (cache_path) |path| try env.put("TMPDIR", path);

    const child_cwd: std.process.Child.Cwd = if (cwd) |path| .{ .path = path } else .inherit;
    const result = try std.process.run(std.testing.allocator, threaded.io(), .{
        .argv = argv,
        .cwd = child_cwd,
        .environ_map = &env,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    return .{
        .code = switch (result.term) {
            .exited => |value| @intCast(@min(value, 255)),
            else => 255,
        },
        .stdout = result.stdout,
        .stderr = result.stderr,
    };
}

fn copyTestEnv(env: *std.process.Environ.Map, name: [:0]const u8) !void {
    const value = std.c.getenv(name.ptr) orelse return;
    try env.put(name, std.mem.span(value));
}

fn absolutePathAlloc(path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return try std.testing.allocator.dupe(u8, path);
    const cwd = try std.process.currentPathAlloc(defaultIo(), std.testing.allocator);
    defer std.testing.allocator.free(cwd);
    return try std.fs.path.join(std.testing.allocator, &.{ cwd, path });
}

fn missingHexId() []const u8 {
    return "0000000000000000000000000000000000000000000000000000000000000000";
}

fn queryText(path: [:0]const u8, sql: [:0]const u8) ![]u8 {
    var db = try zova.sqlite.Database.open(path);
    defer db.deinit();

    var stmt = try db.prepare(sql);
    defer stmt.deinit();

    return switch (try stmt.step()) {
        .row => try std.testing.allocator.dupe(u8, stmt.columnText(0)),
        .done => error.NoRows,
    };
}

fn asciiUpperAlloc(value: []const u8) ![]u8 {
    const out = try std.testing.allocator.dupe(u8, value);
    for (out) |*byte| byte.* = std.ascii.toUpper(byte.*);
    return out;
}

fn lowerHexAlloc(bytes: []const u8) ![]u8 {
    const digits = "0123456789abcdef";
    const out = try std.testing.allocator.alloc(u8, bytes.len * 2);
    for (bytes, 0..) |byte, index| {
        out[index * 2] = digits[@intCast(byte >> 4)];
        out[index * 2 + 1] = digits[@intCast(byte & 0x0f)];
    }
    return out;
}

fn fillDeterministic(bytes: []u8) void {
    for (bytes, 0..) |*byte, index| {
        byte.* = @intCast((index * 31 + index / 7 + 11) % 256);
    }
}

fn markerExtensionSource(marker_path: []const u8) ![]u8 {
    return markerExtensionSourceFor("smoke_marker_ext", marker_path);
}

fn markerExtensionSourceFor(extension_name: []const u8, marker_path: []const u8) ![]u8 {
    return std.fmt.allocPrint(std.testing.allocator,
        \\const std = @import("std");
        \\const zova = @import("zova");
        \\
        \\const HookError = error{{ ExtensionInvalid }};
        \\
        \\const manifest = zova.ExtensionManifest{{
        \\    .name = "{s}",
        \\    .version = "0.1.0",
        \\    .storage_prefix = "_zova_ext_{s}_",
        \\    .zova_abi_min = "2.0.0",
        \\    .capabilities = "experimental-builder",
        \\    .required = true,
        \\}};
        \\
        \\const extension = zova.Extension{{
        \\    .manifest = manifest,
        \\    .install = install,
        \\    .check = check,
        \\    .drop = drop,
        \\}};
        \\
        \\pub export fn zova_extension_entry() callconv(.c) *const zova.Extension {{
        \\    return &extension;
        \\}}
        \\
        \\fn install(_: *zova.sqlite.Database, _: zova.ExtensionManifest) HookError!void {{
        \\    const file = std.c.fopen("{f}", "wb") orelse return error.ExtensionInvalid;
        \\    defer _ = std.c.fclose(file);
        \\    if (std.c.fwrite("installed", 1, "installed".len, file) != "installed".len) return error.ExtensionInvalid;
        \\}}
        \\
        \\fn check(_: *zova.sqlite.Database, _: zova.ExtensionManifest) HookError!void {{
        \\    if (std.c.access("{f}", std.c.F_OK) != 0) return error.ExtensionInvalid;
        \\}}
        \\
        \\fn drop(_: *zova.sqlite.Database, _: zova.ExtensionManifest) HookError!void {{
        \\}}
        \\
    , .{ extension_name, extension_name, std.zig.fmtString(marker_path), std.zig.fmtString(marker_path) });
}

fn testBuilderManifest(
    name: []const u8,
    version: []const u8,
    storage_prefix: []const u8,
    capabilities: []const u8,
    library: []const u8,
    entrypoint: ?[]const u8,
) ![]u8 {
    var abi_buffer: [32]u8 = undefined;
    const abi_minimum = try std.fmt.bufPrint(&abi_buffer, "{d}.{d}.{d}", .{
        zova.version.abi_version_major,
        zova.version.abi_version_minor,
        zova.version.abi_version_patch,
    });
    if (entrypoint) |value| {
        return std.fmt.allocPrint(std.testing.allocator,
            \\{{
            \\  "name": "{s}",
            \\  "version": "{s}",
            \\  "storage_prefix": "{s}",
            \\  "zova_abi_min": "{s}",
            \\  "capabilities": "{s}",
            \\  "library": "{s}",
            \\  "entrypoint": "{s}"
            \\}}
            \\
        , .{ name, version, storage_prefix, abi_minimum, capabilities, library, value });
    }

    return std.fmt.allocPrint(std.testing.allocator,
        \\{{
        \\  "name": "{s}",
        \\  "version": "{s}",
        \\  "storage_prefix": "{s}",
        \\  "zova_abi_min": "{s}",
        \\  "capabilities": "{s}",
        \\  "library": "{s}"
        \\}}
        \\
    , .{ name, version, storage_prefix, abi_minimum, capabilities, library });
}

fn testDynamicLibraryFileName(name: []const u8) ![]u8 {
    return switch (builtin.os.tag) {
        .windows => try std.fmt.allocPrint(std.testing.allocator, "{s}.dll", .{name}),
        .macos, .ios, .tvos, .watchos, .visionos => try std.fmt.allocPrint(std.testing.allocator, "lib{s}.dylib", .{name}),
        else => try std.fmt.allocPrint(std.testing.allocator, "lib{s}.so", .{name}),
    };
}

fn simpleArtifactExtensionSource() []const u8 {
    return
    \\const zova = @import("zova");
    \\
    \\const HookError = error{ ExtensionInvalid };
    \\
    \\const manifest = zova.ExtensionManifest{
    \\    .name = "bridge_artifact",
    \\    .version = "0.1.0",
    \\    .storage_prefix = "_zova_ext_bridge_artifact_",
    \\    .zova_abi_min = "2.0.0",
    \\    .capabilities = "artifact-test",
    \\    .required = true,
    \\};
    \\
    \\const extension = zova.Extension{
    \\    .manifest = manifest,
    \\    .install = install,
    \\    .check = check,
    \\    .drop = drop,
    \\};
    \\
    \\pub export fn zova_extension_entry() callconv(.c) *const zova.Extension {
    \\    return &extension;
    \\}
    \\
    \\fn install(_: *zova.sqlite.Database, _: zova.ExtensionManifest) HookError!void {
    \\}
    \\
    \\fn check(_: *zova.sqlite.Database, _: zova.ExtensionManifest) HookError!void {
    \\}
    \\
    \\fn drop(_: *zova.sqlite.Database, _: zova.ExtensionManifest) HookError!void {
    \\}
    \\
    ;
}

fn failingCheckExtensionSource() []const u8 {
    return
    \\const zova = @import("zova");
    \\
    \\const HookError = error{ ExtensionInvalid };
    \\
    \\const manifest = zova.ExtensionManifest{
    \\    .name = "smoke_bad_ext",
    \\    .version = "0.1.0",
    \\    .storage_prefix = "_zova_ext_smoke_bad_ext_",
    \\    .zova_abi_min = "2.0.0",
    \\    .capabilities = "experimental-builder",
    \\    .required = true,
    \\};
    \\
    \\const extension = zova.Extension{
    \\    .manifest = manifest,
    \\    .install = install,
    \\    .check = check,
    \\    .drop = drop,
    \\};
    \\
    \\pub export fn zova_extension_entry() callconv(.c) *const zova.Extension {
    \\    return &extension;
    \\}
    \\
    \\fn install(_: *zova.sqlite.Database, _: zova.ExtensionManifest) HookError!void {
    \\}
    \\
    \\fn check(_: *zova.sqlite.Database, _: zova.ExtensionManifest) HookError!void {
    \\    return error.ExtensionInvalid;
    \\}
    \\
    \\fn drop(_: *zova.sqlite.Database, _: zova.ExtensionManifest) HookError!void {
    \\}
    \\
    ;
}

fn parseJson(bytes: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
}

fn expectJsonInt(object: std.json.ObjectMap, key: []const u8, expected: i64) !void {
    const value = object.get(key) orelse return error.MissingJsonField;
    try std.testing.expectEqual(std.json.Value.integer, std.meta.activeTag(value));
    try std.testing.expectEqual(expected, value.integer);
}

fn expectJsonString(object: std.json.ObjectMap, key: []const u8, expected: []const u8) !void {
    const value = object.get(key) orelse return error.MissingJsonField;
    try std.testing.expectEqual(std.json.Value.string, std.meta.activeTag(value));
    try std.testing.expectEqualStrings(expected, value.string);
}

fn expectJsonObjectHasInt(object: std.json.ObjectMap, object_key: []const u8, key: []const u8) !void {
    _ = try jsonObjectInt(object, object_key, key);
}

fn jsonObjectInt(object: std.json.ObjectMap, object_key: []const u8, key: []const u8) !i64 {
    const value = object.get(object_key) orelse return error.MissingJsonField;
    try std.testing.expectEqual(std.json.Value.object, std.meta.activeTag(value));
    const child = value.object.get(key) orelse return error.MissingJsonField;
    try std.testing.expectEqual(std.json.Value.integer, std.meta.activeTag(child));
    return child.integer;
}

fn expectJsonArray(object: std.json.ObjectMap, key: []const u8) !void {
    const value = object.get(key) orelse return error.MissingJsonField;
    try std.testing.expectEqual(std.json.Value.array, std.meta.activeTag(value));
}

fn expectJsonArrayLen(object: std.json.ObjectMap, key: []const u8, expected: usize) !void {
    const value = object.get(key) orelse return error.MissingJsonField;
    try std.testing.expectEqual(std.json.Value.array, std.meta.activeTag(value));
    try std.testing.expectEqual(expected, value.array.items.len);
}

fn expectJsonBool(object: std.json.ObjectMap, key: []const u8, expected: bool) !void {
    const value = object.get(key) orelse return error.MissingJsonField;
    try std.testing.expectEqual(std.json.Value.bool, std.meta.activeTag(value));
    try std.testing.expectEqual(expected, value.bool);
}

test "cli salvage of a set with node state writes a destination without one (#402)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "node.zova");
    try createHealthyDatabase(db_path);
    if (!try cwalBuild()) return error.SkipZigTest;
    {
        // An enable and a disable leave the node state, role disabled.
        var db = try zova.Database.open(db_path);
        defer db.deinit();
        try db.enableReplication(.{});
        try db.disableReplication();
    }
    var node_buffer: [std.fs.max_path_bytes]u8 = undefined;
    try expectFileExists(std.Io.Dir.cwd(), try std.fmt.bufPrint(&node_buffer, "{s}-node", .{db_path}));

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try testingDbPath(&dest_buffer, tmp.sub_path[0..], "node-dest.zova");
    var result = try runCli(&.{ "zova", "salvage", "--json", db_path, dest_path });
    defer result.deinit();
    try expectCliCode(&result, 0);
    var dest_node_buffer: [std.fs.max_path_bytes]u8 = undefined;
    try expectPathMissing(try std.fmt.bufPrint(&dest_node_buffer, "{s}-node", .{dest_path}));
    var dest = try zova.Database.open(dest_path);
    defer dest.deinit();
    try std.testing.expect(!dest.replicationEnabled());
}

test "cli info, doctor, format and migrate report a replication-enabled set as cwal-2" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "repl.zova");
    try createHealthyDatabase(db_path);
    // Only a CWAL build can make the set.
    if (!try cwalBuild()) return error.SkipZigTest;
    {
        var db = try zova.Database.open(db_path);
        defer db.deinit();
        try db.enableReplication(.{});
    }
    // Every file is protected (#359): the CLI reads it through Zova.
    try std.testing.expect(try zova.isReplicationProtected(db_path));

    var info = try runCli(&.{ "zova", "info", db_path });
    defer info.deinit();
    try std.testing.expectEqual(@as(u8, 0), info.code);
    try expectContains(info.stdout, "commit_protocol: cwal\nprotocol: cwal-2\n");
    var info_json = try runCli(&.{ "zova", "info", "--json", db_path });
    defer info_json.deinit();
    try std.testing.expectEqual(@as(u8, 0), info_json.code);
    var parsed_info = try parseJson(info_json.stdout);
    defer parsed_info.deinit();
    try expectJsonString(parsed_info.value.object, "commit_protocol", "cwal");
    try expectJsonString(parsed_info.value.object, "protocol", "cwal-2");

    for ([_][]const u8{ "doctor", "format" }) |command| {
        var text = try runCli(&.{ "zova", command, db_path });
        defer text.deinit();
        try std.testing.expectEqual(@as(u8, 0), text.code);
        try expectContains(text.stdout, "protocol: cwal-2\n");
        var json = try runCli(&.{ "zova", command, "--json", db_path });
        defer json.deinit();
        try std.testing.expectEqual(@as(u8, 0), json.code);
        var parsed = try parseJson(json.stdout);
        defer parsed.deinit();
        try expectJsonString(parsed.value.object, "protocol", "cwal-2");
    }

    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dest_path = try testingDbPath(&dest_buffer, tmp.sub_path[0..], "repl-dest.zova");
    var migrate = try runCli(&.{ "zova", "migrate", db_path, dest_path });
    defer migrate.deinit();
    try std.testing.expectEqual(@as(u8, 3), migrate.code);
    try expectContains(migrate.stderr, "NoMigrationPath: already a Zova 2 database");
    try expectPathMissing(dest_path);
}

test "cli info reports the commit protocol and WAL bytes, and no journal fields" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "protocol-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "protocol-graphs.zova");

    {
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try zova.createGraphStore(store_path);
        try db.bindGraphStore(store_path);
    }

    var info = try runCli(&.{ "zova", "info", main_path });
    defer info.deinit();
    try std.testing.expectEqual(@as(u8, 0), info.code);
    try expectContains(info.stdout, if (try cwalBuild()) "commit_protocol: cwal\n" else "commit_protocol: plain_wal\n");
    try expectContains(info.stdout, "wal_bytes: ");
    try std.testing.expect(std.mem.indexOf(u8, info.stdout, "journal") == null);

    var info_json = try runCli(&.{ "zova", "info", "--json", main_path });
    defer info_json.deinit();
    try std.testing.expectEqual(@as(u8, 0), info_json.code);
    var parsed_info = try parseJson(info_json.stdout);
    defer parsed_info.deinit();
    try expectJsonString(parsed_info.value.object, "commit_protocol", if (try cwalBuild()) "cwal" else "plain_wal");
    const files = (parsed_info.value.object.get("files") orelse return error.MissingJsonField).object;
    try std.testing.expect(files.get("wal_bytes") != null);
    try std.testing.expect(std.mem.indexOf(u8, info_json.stdout, "journal") == null);

    var stats = try runCli(&.{ "zova", "stats", "--json", main_path });
    defer stats.deinit();
    try std.testing.expectEqual(@as(u8, 0), stats.code);
    try std.testing.expect(std.mem.indexOf(u8, stats.stdout, "journal") == null);

    var doctor_json = try runCli(&.{ "zova", "doctor", "--json", main_path });
    defer doctor_json.deinit();
    try std.testing.expectEqual(@as(u8, 0), doctor_json.code);
    try std.testing.expect(std.mem.indexOf(u8, doctor_json.stdout, "journal_mode") == null);
}

/// The `warnings` array of a doctor or check JSON report.
fn jsonWarnings(root: std.json.ObjectMap) ![]std.json.Value {
    const value = root.get("warnings") orelse return error.MissingJsonField;
    return value.array.items;
}

fn expectExtraction(sql: []const u8, expected: []const []const u8, verifiable: bool) !void {
    var extraction = try cli.check_constraints.extract(std.testing.allocator, sql);
    defer extraction.deinit(std.testing.allocator);
    try std.testing.expectEqual(verifiable, extraction.verifiable());
    if (!verifiable) return;
    try std.testing.expectEqual(expected.len, extraction.checks.len);
    for (expected, extraction.checks) |label, check| try std.testing.expectEqualStrings(label, check.label());
}

test "check --deep reads CHECK constraints from CREATE TABLE text, and counts every CHECK keyword (#526)" {
    try expectExtraction("CREATE TABLE t(x)", &.{}, true);
    try expectExtraction("CREATE TABLE t(x integer CHECK (x > 0), y)", &.{"x > 0"}, true);
    try expectExtraction("create table t(x, y, constraint pos check(x > 0), check (y in (1, (2), 3)))", &.{ "pos", "y in (1, (2), 3)" }, true);
    try expectExtraction("CREATE TABLE t(x CONSTRAINT \"a b\" CHECK (x <> 'check (') CONSTRAINT [c] CHECK(x))", &.{ "\"a b\"", "[c]" }, true);
    // CHECK inside strings, quoted identifiers and comments is not a keyword.
    try expectExtraction(
        \\CREATE TABLE "check"(a DEFAULT 'check (a)', "check" `check` [check], -- check (a)
        \\ b /* check (b) */ CHECK (b > ')' -- )
        \\ ))
    , &.{"b > ')' -- )"}, true);
    // ALTER TABLE ADD COLUMN appends its constraint to the stored text.
    try expectExtraction("CREATE TABLE t(x, w CHECK (w IS NULL OR w > 10))", &.{"w IS NULL OR w > 10"}, true);
    // A CHECK keyword not taken as a constraint, or text that ends inside
    // a token, leaves the table not verified.
    try expectExtraction("CREATE TABLE t(x CHECK x > 0)", &.{}, false);
    try expectExtraction("CREATE TABLE t(x CHECK (x > (0)", &.{}, false);
    try expectExtraction("CREATE TABLE t(x CHECK (CHECK (x)))", &.{}, false);
    try expectExtraction("CREATE TABLE t(x CHECK ())", &.{}, false);
    try expectExtraction("CREATE TABLE t(x CHECK (x <> 'open))", &.{}, false);
    try expectExtraction("CREATE TABLE t(x CHECK (x > 0), \"y)", &.{}, false);
}

/// Main, a `default` vector store and a vector store named `images`, each
/// with a table that has CHECK constraints. With `violations`, rows break
/// them.
fn createCheckViolationSet(main_path: [:0]const u8, store_path: [:0]const u8, named_path: [:0]const u8, violations: bool) !void {
    try zova.createVectorStore(store_path);
    try zova.createVectorStore(named_path);
    var db = try zova.Database.create(main_path);
    defer db.deinit();
    try db.bindVectorStore(store_path);
    try db.bindNamedStore(.vector, "images", named_path);
    try db.exec(
        \\create table t(
        \\  x integer check (x > 0), -- check (x)
        \\  y text constraint short check (length(y) < 5),
        \\  z default 'check (' check (z <> ')' -- a comment
        \\  )
        \\)
    );
    try db.exec("alter table t add column w check (w is null or w > 10)");
    try db.exec("create table vector_store.s(v check (v <> 'bad'))");
    try db.exec("create table vector_store_images.u(n check (n >= 0))");
    try db.exec("create table ok(a check (a > 0))");
    try db.exec("insert into ok values (1)");
    if (!violations) return;
    try db.exec("pragma ignore_check_constraints = on");
    try db.exec("insert into t (x, y, z) values (-1, 'a', 'a'), (2, 'too long', ')'), (3, 'b', 'b')");
    try db.exec("insert into t (x, y, z, w) values (4, 'c', 'c', 5), (-5, 'd', 'd', null)");
    try db.exec("insert into vector_store.s values ('good'), ('bad')");
    try db.exec("insert into vector_store_images.u values (1), (2), (-3)");
    try db.exec("pragma ignore_check_constraints = off");
}

fn expectCheckConstraintIssues(issues: []const std.json.Value) !void {
    const expected = [_]struct { store: ?[]const u8, detail: []const u8 }{
        .{ .store = null, .detail = "table t: CHECK constraint x > 0 fails for 2 row(s); rowids: 1, 5" },
        .{ .store = null, .detail = "table t: CHECK constraint short fails for 1 row(s); rowids: 2" },
        .{ .store = null, .detail = "table t: CHECK constraint z <> ')' -- a comment fails for 1 row(s); rowids: 2" },
        .{ .store = null, .detail = "table t: CHECK constraint w is null or w > 10 fails for 1 row(s); rowids: 4" },
        .{ .store = "default", .detail = "table s: CHECK constraint v <> 'bad' fails for 1 row(s); rowids: 2" },
        .{ .store = "images", .detail = "table u: CHECK constraint n >= 0 fails for 1 row(s); rowids: 3" },
    };
    var found: usize = 0;
    for (issues) |issue| {
        const object = issue.object;
        if (!std.mem.eql(u8, object.get("kind").?.string, "check_constraint")) continue;
        try std.testing.expect(found < expected.len);
        try expectJsonString(object, "area", "sqlite");
        try expectJsonString(object, "detail", expected[found].detail);
        if (expected[found].store) |store| try expectJsonString(object, "store", store) else try std.testing.expect(object.get("store") == null);
        found += 1;
    }
    try std.testing.expectEqual(expected.len, found);
}

fn expectCheckConstraintViolations(main_path: [:0]const u8) !void {
    var doctor = try runCli(&.{ "zova", "doctor", "--json", "--limit", "20", main_path });
    defer doctor.deinit();
    try expectCliCode(&doctor, 4);
    var doctor_json = try parseJson(doctor.stderr);
    defer doctor_json.deinit();
    try expectJsonString(doctor_json.value.object, "status", "needs_attention");
    try expectJsonInt(doctor_json.value.object, "issue_count", 6);
    try expectCheckConstraintIssues(doctor_json.value.object.get("issues").?.array.items);
    try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(doctor_json.value.object, "check_constraints", "not_verified"));
    // t's four, s's one, u's one, ok's one, and the private tables' own.
    try std.testing.expect(try jsonObjectInt(doctor_json.value.object, "check_constraints", "verified") > 7);

    var text = try runCli(&.{ "zova", "doctor", "--limit", "20", main_path });
    defer text.deinit();
    try expectCliCode(&text, 4);
    try expectContains(text.stderr, " not verified\n");
    try expectContains(text.stderr, "area=sqlite kind=check_constraint severity=error detail=table s: CHECK constraint v <> 'bad' fails for 1 row(s); rowids: 2 store=default\n");
    try expectContains(text.stderr, "area=sqlite kind=check_constraint severity=error detail=table u: CHECK constraint n >= 0 fails for 1 row(s); rowids: 3 store=images\n");
}

test "cli doctor reports CHECK violations in main, the default store and a named store of a set without CWAL (#526)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "check-plain-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "check-plain-vectors.zova");
    var named_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const named_path = try testingDbPath(&named_buffer, tmp.sub_path[0..], "check-plain-images.zova");
    try createCheckViolationSet(main_path, store_path, named_path, true);
    if (!try cwalBuild()) return error.SkipZigTest;
    try makePlain(&.{ main_path, store_path, named_path });
    try expectCheckConstraintViolations(main_path);
}

test "cli check --deep and doctor verify CHECK constraints in main, the default store and a named store on CWAL (#526)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "check-cwal-main.zova");
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "check-cwal-vectors.zova");
    var named_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const named_path = try testingDbPath(&named_buffer, tmp.sub_path[0..], "check-cwal-images.zova");
    try createCheckViolationSet(main_path, store_path, named_path, false);
    {
        var check = try runCli(&.{ "zova", "check", "--deep", "--json", main_path });
        defer check.deinit();
        try expectCliCode(&check, 0);
        var json = try parseJson(check.stdout);
        defer json.deinit();
        try expectJsonString(json.value.object, "deep_check", "ok");
        try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(json.value.object, "check_constraints", "not_verified"));
        try std.testing.expect(try jsonObjectInt(json.value.object, "check_constraints", "verified") > 7);
    }
    {
        var db = try zova.Database.open(main_path);
        defer db.deinit();
        try db.exec("pragma ignore_check_constraints = on");
        try db.exec("insert into t (x, y, z) values (-1, 'a', 'a')");
        try db.exec("insert into vector_store.s values ('bad')");
    }
    // A CWAL set's read-only handle is a query-only SQLite connection, which
    // loads CHECK constraints, so SQLite's own check finds the rows first.
    for ([_][]const u8{ "check", "doctor" }) |command| {
        const args: []const []const u8 = if (std.mem.eql(u8, command, "check")) &.{ "zova", "check", "--deep", main_path } else &.{ "zova", "doctor", main_path };
        var result = try runCli(args);
        defer result.deinit();
        try expectCliCode(&result, 4);
        try expectContains(result.stderr, if (args.len == 4) "sqlite integrity_check failed" else "sqlite quick_check failed");
    }
}

test "cli check --deep and doctor fail on a CHECK constraint they cannot evaluate, never ok (#526)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&path_buffer, tmp.sub_path[0..], "check-unverified.zova");
    {
        var db = try zova.Database.create(path);
        defer db.deinit();
        try db.exec("create table t(x check (x > 0), y check (y < 0))");
        try db.exec("insert into t values (1, -1)");
    }
    {
        // A function the CLI does not have, as an application-defined
        // function would be.
        var raw = try zova.sqlite.Database.open(path);
        defer raw.deinit();
        const version = try countRawRows(&raw, "pragma schema_version");
        try raw.exec("pragma writable_schema = 1");
        try raw.exec("update sqlite_schema set sql = 'CREATE TABLE t(x check (x > 0), y check (app_only(y)))' where name = 't'");
        try raw.exec("pragma writable_schema = 0");
        var sql_buffer: [64]u8 = undefined;
        try raw.exec(try std.fmt.bufPrintSentinel(&sql_buffer, "pragma schema_version = {d}", .{version + 1}, 0));
    }

    const before = try fileSha256(path);

    // SQLite's check evaluates the CHECK constraints itself, so it fails on the
    // function before the deep check's own pass can name the constraint.
    var check = try runCli(&.{ "zova", "check", "--deep", path });
    defer check.deinit();
    try expectCliCode(&check, 4);
    try std.testing.expectEqualStrings("", check.stdout);
    try expectContains(check.stderr, "sqlite integrity_check failed: SqliteError");

    var check_json = try runCli(&.{ "zova", "check", "--deep", "--json", path });
    defer check_json.deinit();
    try expectCliCode(&check_json, 4);
    var parsed_check = try parseJson(check_json.stderr);
    defer parsed_check.deinit();
    try expectJsonString(parsed_check.value.object, "status", "error");
    try expectJsonString(parsed_check.value.object, "kind", "sqlite integrity_check failed");
    try expectJsonString(parsed_check.value.object, "error", "SqliteError");

    var doctor = try runCli(&.{ "zova", "doctor", path });
    defer doctor.deinit();
    try expectCliCode(&doctor, 4);
    try expectContains(doctor.stderr, "status: needs_attention");
    try expectContains(doctor.stderr, "sqlite quick_check failed: SqliteError");
    try std.testing.expectEqual(before, try fileSha256(path));

    // Without CWAL the read-only connection loads no CHECK constraint, and
    // doctor's own pass names it.
    if (!try cwalBuild()) return;
    try makePlain(&.{path});
    var plain_doctor = try runCli(&.{ "zova", "doctor", "--json", path });
    defer plain_doctor.deinit();
    try expectCliCode(&plain_doctor, 4);
    var parsed_doctor = try parseJson(plain_doctor.stderr);
    defer parsed_doctor.deinit();
    try expectJsonString(parsed_doctor.value.object, "status", "needs_attention");
    try expectJsonInt(parsed_doctor.value.object, "issue_count", 0);
    try std.testing.expectEqual(@as(i64, 1), try jsonObjectInt(parsed_doctor.value.object, "check_constraints", "not_verified"));
    var named = false;
    for (try jsonWarnings(parsed_doctor.value.object)) |warning| {
        if (!std.mem.eql(u8, warning.object.get("kind").?.string, "check_constraint_not_verified")) continue;
        try expectContains(warning.object.get("detail").?.string, "table t: CHECK constraint app_only(y) was not verified: no such function: app_only");
        named = true;
    }
    try std.testing.expect(named);
}

/// The logical content of one database for #712's comparison: every row of
/// every table, with rowids and the graph keys that an application can keep.
/// A new private table, or a new column of one, fails the test until it is
/// compared below or named as not compared.
const Content = struct {
    db: *zova.Database,
    out: std.Io.Writer.Allocating,

    /// Private tables with rows that salvage leaves out on purpose, or that
    /// hold a database's own identity and protocol.
    const not_compared = [_][]const u8{
        "_zova_meta",           "_zova_bound_stores",   "_zova_cwal_marker", "_zova_cwal_outcome",
        "_zova_index_builds",   "_zova_extensions",     "_zova_ct_state",    "_zova_ct_consumers",
        "_zova_ct_log_1",       "_zova_ct_rev_1",       "_zova_ct_log_2",    "_zova_ct_rev_2",
        "_zova_vector_changes", "_zova_vector_sources",
    };
    const compared = [_][2][]const u8{
        .{ "_zova_kv", "select namespace, key, value from {s}_zova_kv" },
        .{ "_zova_objects", "select object_id, size_bytes, chunk_count, chunker from {s}_zova_objects" },
        .{ "_zova_chunks", "select chunk_hash, size_bytes from {s}_zova_chunks" },
        .{ "_zova_object_chunks", "select object_id, chunk_index, chunk_hash, offset, size_bytes from {s}_zova_object_chunks" },
        .{ "_zova_vector_collections", "select name, dimensions, metric, element_type from {s}_zova_vector_collections" },
        .{ "_zova_vectors", "select c.name, v.vector_id, v.\"values\", v.norm_squared from {s}_zova_vectors v join {s}_zova_vector_collections c using (collection_key)" },
        .{ "_zova_graphs", "select graph_key, name, created_order from {s}_zova_graphs" },
        .{ "_zova_graph_nodes", "select node_key, graph_key, node_id, kind, target_type, target_namespace, target_ref, created_order from {s}_zova_graph_nodes" },
        .{ "_zova_graph_edge_types", "select g.name, t.name from {s}_zova_graph_edge_types t join {s}_zova_graphs g using (graph_key)" },
        .{ "_zova_graph_edges", "select e.edge_key, e.graph_key, e.from_node_key, y.name, e.to_node_key, e.payload, e.created_order from {s}_zova_graph_edges e join {s}_zova_graph_edge_types y using (edge_type_key)" },
    };

    /// Columns of a compared table that a copy may change: keys that no
    /// public API gives out, and how a chunk's bytes are stored (objects are
    /// read back below).
    const not_compared_columns = [_][]const u8{
        "_zova_chunks.data",                       "_zova_chunks.encoding",
        "_zova_vector_collections.collection_key", "_zova_graph_edge_types.graph_key",
        "_zova_vectors.vector_key",                "_zova_vectors.collection_key",
        "_zova_graph_edge_types.edge_type_key",
    };

    fn expectAllColumns(self: *Content, prefix: []const u8, table: []const u8, sql: []const u8) !void {
        var columns = try self.db.prepare("select name from pragma_table_xinfo(?1, ?2)");
        defer columns.deinit();
        try columns.bindText(1, table);
        try columns.bindText(2, if (prefix.len == 0) "main" else prefix[0 .. prefix.len - 1]);
        next: while (try columns.step() == .row) {
            const column = columns.columnText(0);
            var words = std.mem.tokenizeAny(u8, sql, " .,()\"");
            while (words.next()) |word| if (std.mem.eql(u8, word, column)) continue :next;
            for (not_compared_columns) |entry| {
                if (entry.len == table.len + 1 + column.len and std.mem.startsWith(u8, entry, table) and std.mem.endsWith(u8, entry, column)) continue :next;
            }
            std.debug.print("#712: {s}.{s} is not compared\n", .{ table, column });
            return error.TestUnexpectedResult;
        }
    }

    fn rows(self: *Content, label: []const u8, sql: []const u8) !void {
        const text = try std.testing.allocator.dupeSentinel(u8, sql, 0);
        defer std.testing.allocator.free(text);
        var stmt = try self.db.prepare(text);
        defer stmt.deinit();
        var lines: std.ArrayList([]u8) = .empty;
        defer {
            for (lines.items) |line| std.testing.allocator.free(line);
            lines.deinit(std.testing.allocator);
        }
        while (try stmt.step() == .row) {
            var line: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer line.deinit();
            for (0..@intCast(stmt.columnCount())) |index| {
                const column: c_int = @intCast(index);
                switch (stmt.columnType(column)) {
                    .integer => try line.writer.print("|{d}", .{stmt.columnInt64(column)}),
                    .float => try line.writer.print("|{d}f", .{stmt.columnDouble(column)}),
                    .text => try line.writer.print("|'{s}'", .{stmt.columnText(column)}),
                    .blob => try line.writer.print("|x'{x}'", .{stmt.columnBlob(column)}),
                    .null => try line.writer.writeAll("|null"),
                }
            }
            const owned = try line.toOwnedSlice();
            errdefer std.testing.allocator.free(owned);
            try lines.append(std.testing.allocator, owned);
        }
        std.mem.sort([]u8, lines.items, {}, struct {
            fn lessThan(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        for (lines.items) |line| try self.out.writer.print("{s} {s}\n", .{ label, line });
    }

    fn schema(self: *Content, prefix: []const u8) !void {
        const a = std.testing.allocator;
        const objects = try std.mem.concat(a, u8, &.{ "select type, name, tbl_name, sql from ", prefix, "sqlite_schema where name not like '\\_zova\\_%' escape '\\' and name not like 'sqlite\\_%' escape '\\' and name != 'tracked_v'" });
        defer a.free(objects);
        try self.rows(prefix, objects);
        const version = try std.mem.concat(a, u8, &.{ "pragma ", prefix, "user_version" });
        defer a.free(version);
        try self.rows(version, version);
        const list = try std.mem.concat(a, u8, &.{ "select name from ", prefix, "sqlite_schema where type = 'table' and name not like 'sqlite\\_stat_' escape '\\' order by name" });
        defer a.free(list);
        const text = try a.dupeSentinel(u8, list, 0);
        defer a.free(text);
        var tables = try self.db.prepare(text);
        defer tables.deinit();
        next: while (try tables.step() == .row) {
            const name = try a.dupe(u8, tables.columnText(0));
            defer a.free(name);
            const label = try std.mem.concat(a, u8, &.{ prefix, name });
            defer a.free(label);
            for (compared) |entry| if (std.mem.eql(u8, name, entry[0])) {
                const sql = try std.mem.replaceOwned(u8, a, entry[1], "{s}", prefix);
                defer a.free(sql);
                try self.expectAllColumns(prefix, name, sql);
                try self.rows(label, sql);
                continue :next;
            };
            for (not_compared) |skipped| if (std.mem.eql(u8, name, skipped)) continue :next;
            const filter = if (std.mem.eql(u8, name, "sqlite_sequence")) " where name not like '\\_zova\\_%' escape '\\'" else "";
            const quoted = try std.mem.replaceOwned(u8, a, name, "\"", "\"\"");
            defer a.free(quoted);
            if (std.mem.startsWith(u8, name, "_zova_") and !std.mem.startsWith(u8, name, "_zova_ct_acc_") and !std.mem.startsWith(u8, name, "_zova_ext_")) {
                std.debug.print("#712: {s} is not compared\n", .{name});
                return error.TestUnexpectedResult;
            }
            // A table with a primary key and no rowid refuses the rowid.
            const probe_sql = try std.mem.concatWithSentinel(a, u8, &.{ "select rowid from ", prefix, "\"", quoted, "\"" }, 0);
            defer a.free(probe_sql);
            // Nor is the rowid of an extension's private rows anyone's.
            const rowid = if (std.mem.startsWith(u8, name, "_zova_ext_")) "" else if (self.db.prepare(probe_sql)) |found| rowid: {
                var probe = found;
                probe.deinit();
                break :rowid "rowid, ";
            } else |_| "";
            const sql = try std.mem.concat(a, u8, &.{ "select ", rowid, "* from ", prefix, "\"", quoted, "\"", filter });
            defer a.free(sql);
            if (std.mem.startsWith(u8, name, "_zova_ct_acc_")) continue;
            try self.rows(label, sql);
        }
    }

    fn read(db: *zova.Database, prefixes: []const []const u8) ![]u8 {
        var self: Content = .{ .db = db, .out = .init(std.testing.allocator) };
        defer self.out.deinit();
        for (prefixes) |prefix| try self.schema(prefix);
        return self.out.toOwnedSlice();
    }
};

/// Print and refuse the lines that only one of the two sorted texts has.
fn expectSameLines(expected: []const u8, actual: []const u8) !void {
    if (std.mem.eql(u8, expected, actual)) return;
    for ([_][3][]const u8{ .{ "missing", expected, actual }, .{ "added", actual, expected } }) |side| {
        var lines = std.mem.splitScalar(u8, side[1], '\n');
        while (lines.next()) |line| {
            var others = std.mem.splitScalar(u8, side[2], '\n');
            while (others.next()) |other| {
                if (std.mem.eql(u8, line, other)) break;
            } else std.debug.print("{s}: {s}\n", .{ side[0], line[0..@min(line.len, 200)] });
        }
    }
    return error.TestExpectedEqual;
}

test "cli salvage of a healthy database copies everything that the report does not name (#712)" {
    // One file, and sets with the stores that calls without a store use and
    // with others.
    for ([_]?[]const u8{ null, "default", "books" }) |store_name| {
        const set = store_name != null;
        const named = set and !std.mem.eql(u8, store_name.?, "default");
        errdefer std.debug.print("#712: stores named {?s}\n", .{store_name});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffers: [5][std.fs.max_path_bytes]u8 = undefined;
        const source_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "everything.zova");
        const destination_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "everything-salvaged.zova");
        const prefixes: []const []const u8 = if (named)
            &.{ "", "object_store_books.", "vector_store_books.", "graph_store_books." }
        else if (set) &.{ "", "object_store.", "vector_store.", "graph_store." } else &.{""};

        var source = try zova.Database.createWithOptions(source_path, .{ .page_size = 8192 });
        defer source.deinit();
        const a = std.testing.allocator;
        if (set) {
            _ = try source.splitNamedStore(.object, store_name.?, try testingDbPath(&buffers[2], tmp.sub_path[0..], "o.zova"));
            _ = try source.splitNamedStore(.vector, store_name.?, try testingDbPath(&buffers[3], tmp.sub_path[0..], "v.zova"));
            _ = try source.splitNamedStore(.graph, store_name.?, try testingDbPath(&buffers[4], tmp.sub_path[0..], "g.zova"));
        }
        var objects_buffer: [zova.max_bound_store_slot]zova.ObjectStoreView = undefined;
        const objects = source.kindViews(zova.ObjectStoreView, &objects_buffer)[0];
        var vectors_buffer: [zova.max_bound_store_slot]zova.VectorStoreView = undefined;
        const vectors = source.kindViews(zova.VectorStoreView, &vectors_buffer)[0];
        var graphs_buffer: [zova.max_bound_store_slot]zova.GraphStoreView = undefined;
        const graphs = source.kindViews(zova.GraphStoreView, &graphs_buffer)[0];
        _ = try objects.putObject("");
        const small = try objects.putObject("small object bytes");
        const big = try a.alloc(u8, 3 * 1024 * 1024 + 5);
        defer a.free(big);
        var random: std.Random.DefaultPrng = .init(712);
        random.random().bytes(big);
        _ = try objects.putObject(big[0 .. 1024 * 1024]);
        // An object stored in 1 MiB chunks, and a node that points at one.
        var writer = try objects.objectWriterWithOptions(a, .{ .profile = .streaming });
        defer writer.deinit();
        try writer.write(big);
        _ = try writer.finish();
        const chunk = std.fmt.bytesToHex(zova.objectChunkId(big[0 .. 1024 * 1024]), .lower);
        try objects.putObjectChunk(zova.objectChunkId("loose chunk"), "loose chunk");
        const large_chunk = try std.testing.allocator.alloc(u8, 1024 * 1024);
        defer std.testing.allocator.free(large_chunk);
        // Another seed than for `big`, whose first chunk this would be.
        var chunk_random = std.Random.DefaultPrng.init(718);
        chunk_random.random().bytes(large_chunk);
        try objects.putObjectChunkWithOptions(zova.objectChunkId(large_chunk), large_chunk, .{ .profile = .streaming });
        source.setObjectCompression(.lz4);
        _ = try objects.putObject(&@as([4000]u8, @splat('z')));

        for ([_]zova.VectorMetric{ .cosine, .l2, .dot }, [_]zova.VectorElementType{ .f32, .f16, .i8 }, [_][]const u8{ "words", "pics", "codes" }) |metric, element, name| {
            try vectors.createVectorCollection(name, .{ .dimensions = 2, .metric = metric, .element_type = element });
        }
        try vectors.createVectorCollection("empty", .{ .dimensions = 3, .metric = .l2 });
        try vectors.putVector("words", "w1", .{ .f32 = &.{ 1, 2 } });
        try vectors.putVector("words", "w'2", .{ .f32 = &.{ 0.1, -3 } });
        try vectors.putVector("pics", "p1", .{ .f16 = &.{ 1, 2 } });
        try vectors.putVector("codes", "c1", .{ .i8 = &.{ -128, 127 } });

        try graphs.createGraph("app");
        try graphs.createGraph("empty");
        const small_hex = std.fmt.bytesToHex(small, .lower);
        try graphs.putGraphNode(.{ .graph_name = "app", .node_id = "z:first", .kind = "note" });
        try graphs.putGraphNode(.{ .graph_name = "app", .node_id = "file", .kind = "file", .target_type = .object, .target_ref = &small_hex });
        try graphs.putGraphNode(.{ .graph_name = "app", .node_id = "chunk", .kind = "file", .target_type = .object_chunk, .target_ref = &chunk });
        try graphs.putGraphNode(.{ .graph_name = "app", .node_id = "word", .kind = "word", .target_type = .vector, .target_namespace = "words", .target_ref = "w1" });
        try graphs.putGraphNode(.{ .graph_name = "app", .node_id = "row", .kind = "row", .target_type = .record, .target_namespace = "plain", .target_ref = "1" });
        var edge_keys: [2]i64 = undefined;
        try graphs.putGraphEdgesKeyed(&.{
            .{ .graph_name = "app", .from_node_id = "z:first", .edge_type = "about", .to_node_id = "file" },
            .{ .graph_name = "app", .from_node_id = "word", .edge_type = "about", .to_node_id = "z:first" },
        }, &edge_keys);
        try graphs.replaceGraphEdgePayloads("app", &.{.{ .edge_key = edge_keys[1], .payload = "weight=\x00\x01" }});

        try source.installExtension("trgm");
        try source.exec("select zova_trgm_create_index('docs')");
        try source.exec("select zova_trgm_create_index('empty')");
        try source.exec("select zova_trgm_put('docs', 'd1', 'record', null, '1', 'attachment upload failed')");
        try source.exec("select zova_trgm_put('docs', 'd2', 'record', null, '2', '')");
        // A put looks for its target in the default store only.
        if (!named) try source.exec("select zova_trgm_put('docs', 'd3', 'vector', 'words', 'w1', 'a target in a store')");

        try source.kvPut("settings", "k", "value");
        try source.kvPut("settings", "a\x00b", "");
        try source.kvPut("other", "k", "\xff\x00\x01");

        // What an application creates, in main and in each store file.
        for (prefixes, 0..) |prefix, index| {
            const template =
                \\create table @.plain(a, b text, c blob, d real);
                \\insert into @.plain values (1, 'text', x'00ff', 1.5), (null, '', x'', -0.25), (9223372036854775807, 'a' || char(0) || 'b', null, 1e300);
                \\create table @.counted(id integer primary key autoincrement, v text not null check (length(v) > 0));
                \\insert into @.counted(v) values ('one'), ('two'), ('three');
                \\delete from @.counted where id = 3;
                \\create table @.emptied(id integer primary key autoincrement);
                \\insert into @.emptied values (77);
                \\delete from @.emptied;
                \\create table @."keyed ""table"""(k text collate nocase, n int, primary key (k, n)) strict, without rowid;
                \\insert into @."keyed ""table""" values ('K', 2), ('k', 1);
                \\create index @.plain_a on plain(a);
                \\create unique index @.counted_v on counted(lower(v)) where id > 0;
                \\create view @.totals as select count(*) as n from counted;
                \\create table @.computed(a, twice as (a * 2) stored, b, plus as (a + 1));
                \\insert into @.computed(rowid, a, b) values (7, 1, 'x'), (9, 2, 'y');
                \\create table @.a_child(id integer primary key, parent references z_parent(id), next references a_child(id));
                \\create table @.z_parent(id integer primary key);
                \\insert into @.z_parent values (5);
                \\insert into @.a_child values (2, 5, null), (1, 5, 2);
                \\create table @.shadowed(rowid text, _rowid_ int);
                \\insert into @.shadowed(oid, rowid, _rowid_) values (30, 'thirty', 1);
                \\create table @.replacing(k unique on conflict replace, v not null on conflict ignore);
                \\insert into @.replacing values (1, 'a'), (2, 'b');
                \\create virtual table @.found using fts5(body);
                \\insert into @.found(rowid, body) values (7, 'alpha beta'), (9, 'gamma');
                \\create virtual table @.over using fts5(b, content=computed);
                \\insert into @.over(over) values ('rebuild');
                \\create virtual table @.indexed using fts5(body, content='');
                \\insert into @.indexed(rowid, body) values (7, 'alpha beta'), (9, 'gamma');
                \\create virtual table @.words using fts5vocab(found, row);
                \\create virtual table @.boxes using rtree(id, x0, x1, +note);
                \\insert into @.boxes values (3, 1, 2, 'n'), (5, 4, 6, 'm');
                \\create trigger @.keep before delete on counted when old.id = 1 begin select raise(abort, 'kept'); end;
            ;
            const name = if (prefix.len == 0) "main" else prefix[0 .. prefix.len - 1];
            const text = try std.mem.replaceOwned(u8, std.testing.allocator, template, "@", name);
            defer std.testing.allocator.free(text);
            const sql = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}\npragma {s}.user_version = {d};\nanalyze {s};", .{ text, name, 41 + index, name }, 0);
            defer std.testing.allocator.free(sql);
            try source.exec(sql);
        }
        {
            try source.exec("create table tracked(id integer primary key, v integer)");
            try source.trackTable("tracked", .{ .keys = 1000, .bytes = 1_000_000 });
            _ = try source.registerTrackingConsumer("tracked", "reader", .{});
            try source.exec("insert into tracked values (1, 1), (2, 4)");
            const build = (try source.startIndexBuild(a, "create index tracked_v on tracked(v)", .{}, null)).?;
            build.deinit();
            try source.enableReplication(.{});
        }

        const before = try Content.read(&source, prefixes);
        defer a.free(before);
        const left_out = "\"left_out\": [\"replication\", \"change_tracking\", \"unfinished_index_builds\", \"planner_statistics\"]";
        var dry_run = try runCli(&.{ "zova", "salvage", "--dry-run", "--json", source_path });
        defer dry_run.deinit();
        try expectCliCode(&dry_run, 0);
        try expectContains(dry_run.stdout, left_out);
        var planned = try parseJson(dry_run.stdout);
        defer planned.deinit();
        try expectJsonString(planned.value.object, "recoverability", "recoverable");
        try std.testing.expectEqual(@as(i64, 3), try jsonObjectInt(planned.value.object, "recoverable", "kv_entries"));
        try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(planned.value.object, "skipped", "kv_entries"));
        var dry_text = try runCli(&.{ "zova", "salvage", "--dry-run", source_path });
        defer dry_text.deinit();
        try expectContains(dry_text.stdout, "\nrecoverable_kv_entries: 3\n");
        try expectContains(dry_text.stdout, "\nskipped_kv_entries: 0\n");
        try expectContains(dry_text.stdout, "\nleft_out:\n  replication: ");
        var salvage = try runCli(&.{ "zova", "salvage", source_path, destination_path });
        defer salvage.deinit();
        errdefer std.debug.print("{s}\n", .{salvage.stdout});
        try expectCliCode(&salvage, 0);
        try expectContains(salvage.stdout, "\nrecoverability: recoverable\n");
        try expectContains(salvage.stdout, "\ncopied_kv_entries: 3\n");
        try expectContains(salvage.stdout, "\n  unfinished_index_builds: ");
        if (set) try expectContains(salvage.stdout, " skipped_user_rows=0 user_version=43\n");
        var destination = try zova.Database.open(destination_path);
        defer destination.deinit();
        const after = try Content.read(&destination, prefixes);
        defer a.free(after);
        try expectSameLines(before, after);
        var page_size = try destination.prepare("pragma page_size");
        defer page_size.deinit();
        try std.testing.expectEqual(zova.sqlite.Step.row, try page_size.step());
        try std.testing.expectEqual(@as(i64, 8192), page_size.columnInt64(0));
        // The copied full-text and R-Tree indexes are used, not only read.
        for (prefixes) |prefix| {
            const name = if (prefix.len == 0) "main" else prefix[0 .. prefix.len - 1];
            inline for (.{
                .{ "select rowid from {s}.found where found match 'gamma'", 9 },
                .{ "select rowid from {s}.over where over match 'y'", 9 },
                .{ "select rowid from {s}.indexed where indexed match 'gamma'", 9 },
                .{ "select id from {s}.boxes where x0 > 3", 5 },
            }) |entry| {
                const sql = try std.fmt.allocPrintSentinel(a, entry[0], .{name}, 0);
                defer a.free(sql);
                var stmt = try destination.prepare(sql);
                defer stmt.deinit();
                try std.testing.expectEqual(zova.sqlite.Step.row, try stmt.step());
                try std.testing.expectEqual(@as(i64, entry[1]), stmt.columnInt64(0));
            }
        }
        try expectContains(salvage.stdout, "\nlost_user_sql:\n  none\nforeign_key_violations:\n  none\nunfinished_indexes:\n  index=\"tracked_v\" sql=\"CREATE INDEX ");
    }
}

test "cli salvage keeps the trigram documents whose target is gone or in a named store (#708)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "targets.zova");
    const destination_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "targets-salvaged.zova");
    {
        var db = try zova.Database.create(source_path);
        defer db.deinit();
        try db.installExtension("trgm");
        try db.exec("select zova_trgm_create_index('docs')");
        try db.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
        try db.putVector("c", "stays", .{ .f32 = &.{ 1, 2 } });
        try db.putVector("c", "goes", .{ .f32 = &.{ 3, 4 } });
        try db.exec("select zova_trgm_put('docs', 'named', 'vector', 'c', 'stays', 'attachment upload failed')");
        try db.exec("select zova_trgm_put('docs', 'gone', 'vector', 'c', 'goes', 'receipt')");
        try db.deleteVector("c", "goes");
        _ = try db.splitNamedStore(.vector, "archive", try testingDbPath(&buffers[2], tmp.sub_path[0..], "archive.zova"));
    }

    var salvage = try runCli(&.{ "zova", "salvage", "--json", source_path, destination_path });
    defer salvage.deinit();
    errdefer std.debug.print("{s}\n", .{salvage.stdout});
    try expectCliCode(&salvage, 0);
    var json = try parseJson(salvage.stdout);
    defer json.deinit();
    try expectJsonString(json.value.object, "recoverability", "recoverable");
    try std.testing.expectEqual(@as(i64, 2), try jsonObjectInt(json.value.object, "copied", "extension_documents"));
    try std.testing.expectEqual(@as(i64, 0), try jsonObjectInt(json.value.object, "skipped", "extension_documents"));

    var copy = try zova.Database.open(destination_path);
    defer copy.deinit();
    try copy.checkExtension("trgm");
    var found = try copy.prepare("select group_concat(document_id, ' ') from (select document_id from _zova_ext_trgm_documents order by document_id)");
    defer found.deinit();
    try std.testing.expectEqual(zova.sqlite.Step.row, try found.step());
    try std.testing.expectEqualStrings("gone named", found.columnText(0));
}

test "cli salvage copies the edge payloads of a named graph store (#712)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
    const source_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "payloads.zova");
    const destination_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "payloads-salvaged.zova");
    const large = try std.testing.allocator.alloc(u8, 3 * 1024 * 1024);
    defer std.testing.allocator.free(large);
    var random: std.Random.DefaultPrng = .init(712);
    random.random().bytes(large);
    const types = [_][]const u8{ "empty", "small", "large" };
    const payloads = [_][]const u8{ "", "a\x00b", large };
    {
        var db = try zova.Database.create(source_path);
        defer db.deinit();
        try db.createGraph("g");
        for ([_][]const u8{ "a", "b" }) |id| try db.putGraphNode(.{ .graph_name = "g", .node_id = id, .kind = "note" });
        for (types, payloads) |edge_type, payload| {
            var key: [1]i64 = undefined;
            try db.putGraphEdgesKeyed(&.{.{ .graph_name = "g", .from_node_id = "a", .edge_type = edge_type, .to_node_id = "b" }}, &key);
            try db.replaceGraphEdgePayloads("g", &.{.{ .edge_key = key[0], .payload = payload }});
        }
        _ = try db.splitNamedStore(.graph, "archive", try testingDbPath(&buffers[2], tmp.sub_path[0..], "archive.zova"));
    }
    var salvage = try runCli(&.{ "zova", "salvage", source_path, destination_path });
    defer salvage.deinit();
    try expectCliCode(&salvage, 0);
    try expectContains(salvage.stdout, "\nrecoverability: recoverable\n");
    try expectContains(salvage.stdout, "\ncopied_graph_edges: 3\n");
    try expectContains(salvage.stdout, "\nskipped_graph_edges: 0\n");

    var copy = try zova.Database.open(destination_path);
    defer copy.deinit();
    var found = try copy.prepare("select t.name, e.payload from graph_store_archive._zova_graph_edges e join graph_store_archive._zova_graph_edge_types t using (graph_key, edge_type_key) order by e.created_order");
    defer found.deinit();
    for (types, payloads) |edge_type, payload| {
        try std.testing.expectEqual(zova.sqlite.Step.row, try found.step());
        try std.testing.expectEqualStrings(edge_type, found.columnText(0));
        try std.testing.expect(std.mem.eql(u8, payload, found.columnBlob(1)));
    }
}

test "cli salvage names an encoding that it does not keep (#712)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
    const sqlite_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "wide.db");
    const source_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "wide.zova");
    const destination_path = try testingDbPath(&buffers[2], tmp.sub_path[0..], "wide-salvaged.zova");
    {
        var raw = try zova.sqlite.Database.open(sqlite_path);
        defer raw.deinit();
        try raw.exec("pragma encoding = 'UTF-16le'; create table t(a); insert into t values ('gr\u{fc}n \u{1f600}')");
    }
    try zova.convertSqliteToZova(sqlite_path, source_path);
    var salvage = try runCli(&.{ "zova", "salvage", source_path, destination_path });
    defer salvage.deinit();
    try expectCliCode(&salvage, 0);
    try expectContains(salvage.stdout, "\nrecoverability: recoverable\n");
    try expectContains(salvage.stdout, "\nleft_out:\n  encoding: the text encoding; the salvaged database uses UTF-8\n");
    var copy = try zova.Database.open(destination_path);
    defer copy.deinit();
    var row = try copy.prepare("select a from t");
    defer row.deinit();
    try std.testing.expectEqual(zova.sqlite.Step.row, try row.step());
    try std.testing.expectEqualStrings("gr\u{fc}n \u{1f600}", row.columnText(0));
}
