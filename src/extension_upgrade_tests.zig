const std = @import("std");
const ext = @import("extension.zig");
const sqlite = @import("sqlite.zig");
const zova = @import("zova.zig");

fn install(db: *sqlite.Database, _: ext.Manifest) ext.Error!void {
    try db.exec("CREATE TABLE _zova_ext_upgrade_data(value TEXT); INSERT INTO _zova_ext_upgrade_data VALUES('retained')");
}
fn check(db: *sqlite.Database, _: ext.Manifest) ext.Error!void {
    try db.exec("SELECT value, added FROM _zova_ext_upgrade_data");
}
fn noop(_: *sqlite.Database, _: ext.Manifest) ext.Error!void {}
fn dropData(db: *sqlite.Database, _: ext.Manifest) ext.Error!void {
    try db.exec("DROP TABLE _zova_ext_upgrade_data");
}
fn upgrade(db: *sqlite.Database, _: ext.Manifest) ext.Error!void {
    try db.exec("ALTER TABLE _zova_ext_upgrade_data ADD COLUMN added INTEGER DEFAULT 7");
}
fn fail(db: *sqlite.Database, manifest: ext.Manifest) ext.Error!void {
    try upgrade(db, manifest);
    return error.OutOfMemory;
}
fn failSql(db: *sqlite.Database, manifest: ext.Manifest) ext.Error!void {
    try upgrade(db, manifest);
    try db.exec("INSERT INTO missing_table VALUES(1)");
}
fn rejectCore(_: *sqlite.Database) anyerror!void {
    return error.ExtensionInvalid;
}
fn old() ext.Extension {
    return .{ .manifest = .{ .name = "upgrade", .version = "1.0.0", .storage_prefix = "_zova_ext_upgrade_", .zova_abi_min = "2.0.0" }, .install = install, .check = noop, .drop = noop };
}
fn target() ext.Extension {
    var value = old();
    value.manifest.version = "2.0.0";
    value.check = check;
    return value;
}
fn registry(comptime hook: ext.Hook) ext.Registry {
    return comptime .{ .extensions = &.{target()}, .upgrades = &.{.{ .name = "upgrade", .from_version = "1.0.0", .to_version = "2.0.0", .hook = hook }} };
}
fn expectVersion(db: *sqlite.Database, version: []const u8) !void {
    var info = try ext.loadInfo(std.testing.allocator, db, "upgrade");
    defer info.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(version, info.version);
}

fn compatibleRegistry(comptime data_version: []const u8, comptime accepted: []const u8) ext.Registry {
    return comptime blk: {
        var item = old();
        item.manifest.version = "3.1.0";
        item.drop = dropData;
        break :blk .{ .extensions = &.{item}, .compatibilities = &.{.{ .name = "upgrade", .data_version = data_version, .accepted_data_versions = accepted }} };
    };
}

fn compatibleUpgradeRegistry(comptime hook: ext.Hook) ext.Registry {
    return comptime blk: {
        var item = target();
        item.manifest.version = "3.2.0";
        break :blk .{
            .extensions = &.{item},
            .compatibilities = &.{.{ .name = "upgrade", .data_version = "2.0.0", .accepted_data_versions = "2.0.0" }},
            .upgrades = &.{.{ .name = "upgrade", .from_version = "1.0.0", .to_version = "2.0.0", .hook = hook }},
        };
    };
}

fn compatibleSalvage(context: ext.SalvageContext, manifest: ext.Manifest) ext.Error!ext.SalvageResult {
    if (!std.mem.eql(u8, manifest.version, "3.1.0")) return error.ExtensionInvalid;
    if (context.mode == .plan) return .{ .copied_extensions = 1, .copied_private_objects = 1 };
    const destination = context.destination orelse return error.ExtensionInvalid;
    try destination.exec("CREATE TABLE _zova_ext_upgrade_data(value TEXT)");
    var read = try context.source.prepare("SELECT value FROM _zova_ext_upgrade_data");
    defer read.deinit();
    var write = try destination.prepare("INSERT INTO _zova_ext_upgrade_data VALUES(?)");
    defer write.deinit();
    while (try read.step() == .row) {
        try write.bindText(1, read.columnText(0));
        try write.expectDone();
        try write.reset();
        try write.clearBindings();
    }
    return .{ .copied_extensions = 1, .copied_private_objects = 1, .installed_in_destination = true };
}

fn skipSalvage(context: ext.SalvageContext, _: ext.Manifest) ext.Error!ext.SalvageResult {
    if (context.mode == .plan) {
        try context.source.exec("INSERT INTO _zova_ext_upgrade_data VALUES('provisional')");
    } else {
        try context.destination.?.exec("CREATE TABLE _zova_ext_upgrade_partial(value INTEGER)");
    }
    return .{ .skipped_extensions = 1, .skipped_private_objects = 1 };
}

test "extension_upgrade salvage planning and skipped recovery do not mutate source or destination" {
    var source = try sqlite.Database.open(":memory:");
    defer source.deinit();
    var destination = try sqlite.Database.open(":memory:");
    defer destination.deinit();
    try source.exec(ext.extensions_schema_sql);
    try destination.exec(ext.extensions_schema_sql);
    var item = old();
    item.salvage = skipSalvage;
    const registry_with_hook = ext.Registry.init(&.{item});
    try ext.install(&source, registry_with_hook, "upgrade", null);
    _ = try ext.salvageInstalled(std.testing.allocator, &source, null, registry_with_hook, .plan);
    var read = try source.prepare("SELECT count(*) FROM _zova_ext_upgrade_data");
    defer read.deinit();
    try std.testing.expect(try read.step() == .row);
    try std.testing.expectEqual(@as(i64, 1), read.columnInt64(0));
    try read.reset();
    try destination.exec("BEGIN; CREATE TABLE earlier(value INTEGER)");
    _ = try ext.salvageInstalled(std.testing.allocator, &source, &destination, registry_with_hook, .copy);
    try std.testing.expectError(error.SqliteError, destination.exec("SELECT * FROM _zova_ext_upgrade_partial"));
    try destination.exec("INSERT INTO earlier VALUES(42); COMMIT");
}

/// Begins a transaction, which it cannot, and uses savepoints of its own.
fn nestingSalvage(context: ext.SalvageContext, _: ext.Manifest) ext.Error!ext.SalvageResult {
    const source = context.source;
    if (source.begin()) |_| return error.ExtensionInvalid else |_| {}
    if (source.exec("BEGIN")) |_| return error.ExtensionInvalid else |_| {}
    try source.exec("SAVEPOINT hook; INSERT INTO _zova_ext_upgrade_data VALUES('undone'); ROLLBACK TO hook; RELEASE hook");
    const owner = try source.startSavepoint("hook");
    try source.exec("INSERT INTO _zova_ext_upgrade_data VALUES('provisional')");
    source.undoSavepoint("hook", owner);
    try source.exec("INSERT INTO _zova_ext_upgrade_data VALUES('provisional')");
    return .{ .copied_extensions = 1, .copied_private_objects = 1 };
}

test "extension_upgrade salvage hooks see the same source with and without a transaction around them (#848)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buffer, ".zig-cache/tmp/{s}/nesting.zova", .{tmp.sub_path}, 0);
    var item = old();
    item.salvage = nestingSalvage;
    const with_hook = ext.Registry.init(&.{item});
    for ([_][:0]const u8{ path, ":memory:" }) |place| {
        errdefer std.debug.print("^ {s}\n", .{place});
        var file: ?zova.Database = if (place.ptr == path.ptr) try zova.Database.create(place) else null;
        defer if (file) |*db| db.deinit();
        var memory: ?sqlite.Database = if (file == null) try sqlite.Database.open(place) else null;
        defer if (memory) |*db| db.deinit();
        const source = if (file) |*db| &db.sqlite_db else &memory.?;
        if (file == null) try source.exec(ext.extensions_schema_sql);
        try ext.install(source, with_hook, "upgrade", null);
        for ([_]bool{ false, true }) |inside| {
            errdefer std.debug.print("^ inside a transaction: {}\n", .{inside});
            if (inside) {
                try source.begin();
                try source.exec("INSERT INTO _zova_ext_upgrade_data VALUES('earlier')");
            }
            const result = try ext.salvageInstalled(std.testing.allocator, source, null, with_hook, .plan);
            try std.testing.expectEqual(@as(u64, 1), result.copied_extensions);
            // The transaction around it is still open, with its own write
            // and without the hook's.
            try std.testing.expectEqual(!inside, sqlite.c.sqlite3_get_autocommit(source.handle) != 0);
            {
                var count = try source.prepare("SELECT count(*) FROM _zova_ext_upgrade_data");
                defer count.deinit();
                try std.testing.expect(try count.step() == .row);
                try std.testing.expectEqual(@as(i64, if (inside) 2 else 1), count.columnInt64(0));
            }
            if (inside) try source.rollback();
        }
    }
}

test "extension_upgrade compatible salvage preserves source data version and code manifest" {
    var source = try sqlite.Database.open(":memory:");
    defer source.deinit();
    var destination = try sqlite.Database.open(":memory:");
    defer destination.deinit();
    try source.exec(ext.extensions_schema_sql);
    try destination.exec(ext.extensions_schema_sql);
    try ext.install(&source, ext.Registry.init(&.{old()}), "upgrade", null);
    var item = old();
    item.manifest.version = "3.1.0";
    item.salvage = compatibleSalvage;
    const compatible: ext.Registry = .{
        .extensions = &.{item},
        .compatibilities = &.{.{ .name = "upgrade", .data_version = "2.0.0", .accepted_data_versions = "1.0.0,2.0.0" }},
    };
    const planned = try ext.salvageInstalled(std.testing.allocator, &source, null, compatible, .plan);
    try std.testing.expectEqual(@as(u64, 1), planned.copied_extensions);
    const copied = try ext.salvageInstalled(std.testing.allocator, &source, &destination, compatible, .copy);
    try std.testing.expectEqual(@as(u64, 1), copied.copied_extensions);
    try expectVersion(&destination, "1.0.0");
    try ext.check(&destination, compatible, "upgrade");
}

test "extension_upgrade compatibility accepts code-only changes without metadata mutation" {
    var db = try sqlite.Database.open(":memory:");
    defer db.deinit();
    try db.exec(ext.extensions_schema_sql);
    try ext.install(&db, ext.Registry.init(&.{old()}), "upgrade", null);
    try db.exec("CREATE TRIGGER no_metadata_update BEFORE UPDATE ON _zova_extensions BEGIN SELECT RAISE(ABORT, 'no implicit upgrade'); END");
    try ext.check(&db, compatibleRegistry("1.0.0", "1.0.0"), "upgrade");
    try ext.registerSqlForInstalled(&db, compatibleRegistry("1.0.0", "1.0.0"));
    try expectVersion(&db, "1.0.0");
    try std.testing.expectError(error.ExtensionIncompatible, ext.check(&db, compatibleRegistry("2.0.0", "2.0.0"), "upgrade"));
    try ext.drop(&db, compatibleRegistry("1.0.0", "1.0.0"), "upgrade", null);
}

test "extension_upgrade compatibility installs target data version independently of code" {
    var db = try sqlite.Database.open(":memory:");
    defer db.deinit();
    try db.exec(ext.extensions_schema_sql);
    try ext.install(&db, compatibleRegistry("1.0.0", "1.0.0,2.0.0"), "upgrade", null);
    try expectVersion(&db, "1.0.0");
    try std.testing.expectError(error.ExtensionInvalid, compatibleRegistry("1.0.0", "2.0.0").validate());
    try std.testing.expectError(error.ExtensionInvalid, compatibleRegistry("1.0.0", "1.0.0,").validate());
}

test "extension_upgrade compatibility keeps data metadata and caller work atomic" {
    var db = try sqlite.Database.open(":memory:");
    defer db.deinit();
    try db.exec(ext.extensions_schema_sql);
    try ext.install(&db, ext.Registry.init(&.{old()}), "upgrade", null);
    const next = compatibleUpgradeRegistry(upgrade);
    try db.exec("BEGIN; CREATE TABLE earlier(id INTEGER); INSERT INTO earlier VALUES(42)");
    try std.testing.expectError(error.OutOfMemory, ext.upgrade(std.testing.allocator, &db, compatibleUpgradeRegistry(fail), "upgrade", null));
    try expectVersion(&db, "1.0.0");
    try std.testing.expectError(error.SqliteError, db.exec("SELECT added FROM _zova_ext_upgrade_data"));
    try std.testing.expectError(error.ExtensionInvalid, ext.upgrade(std.testing.allocator, &db, next, "upgrade", rejectCore));
    try expectVersion(&db, "1.0.0");
    try db.exec("CREATE TRIGGER block_upgrade BEFORE UPDATE ON _zova_extensions BEGIN SELECT RAISE(ABORT, 'injected'); END");
    try std.testing.expectError(error.Constraint, ext.upgrade(std.testing.allocator, &db, next, "upgrade", null));
    try expectVersion(&db, "1.0.0");
    try db.exec("DROP TRIGGER block_upgrade; COMMIT; BEGIN");
    try ext.upgrade(std.testing.allocator, &db, next, "upgrade", null);
    try expectVersion(&db, "2.0.0");
    try ext.check(&db, next, "upgrade");
    try db.exec("ROLLBACK; SELECT id FROM earlier");
    try expectVersion(&db, "1.0.0");
    try std.testing.expectError(error.SqliteError, db.exec("SELECT added FROM _zova_ext_upgrade_data"));
    try ext.upgrade(std.testing.allocator, &db, next, "upgrade", null);
    try expectVersion(&db, "2.0.0");
    // Older code can be selected only if it explicitly accepts this data.
    try ext.check(&db, compatibleRegistry("1.0.0", "1.0.0,2.0.0"), "upgrade");
    try std.testing.expectError(error.ExtensionIncompatible, ext.upgrade(std.testing.allocator, &db, compatibleRegistry("1.0.0", "1.0.0,2.0.0"), "upgrade", null));
    try std.testing.expectError(error.ExtensionIncompatible, ext.check(&db, ext.Registry.init(&.{old()}), "upgrade"));
}

test "extension_upgrade compatible code survives backup restore and read-only reopen" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(allocator, ".zig-cache/tmp/{s}/compatible.zova", .{tmp.sub_path}, 0);
    defer allocator.free(path);
    const backup = try std.fmt.allocPrintSentinel(allocator, ".zig-cache/tmp/{s}/backup.zova", .{tmp.sub_path}, 0);
    defer allocator.free(backup);
    const restored = try std.fmt.allocPrintSentinel(allocator, ".zig-cache/tmp/{s}/restored.zova", .{tmp.sub_path}, 0);
    defer allocator.free(restored);
    {
        var db = try zova.Database.createWithExtensions(path, ext.Registry.init(&.{old()}));
        defer db.deinit();
        try db.installExtension("upgrade");
    }
    const compatible = compatibleRegistry("1.0.0", "1.0.0");
    {
        var db = try zova.Database.openWithExtensions(path, compatible);
        defer db.deinit();
        try expectVersion(&db.sqlite_db, "1.0.0");
        try db.backupTo(backup, .{});
    }
    try zova.restoreBackupWithExtensions(backup, restored, .{}, compatible);
    var db = try zova.Database.openWithOptionsAndExtensions(restored, .{ .read_only = true }, compatible);
    defer db.deinit();
    try db.checkExtension("upgrade");
    try expectVersion(&db.sqlite_db, "1.0.0");
    try std.testing.expectError(error.ExtensionIncompatible, zova.Database.openWithExtensions(restored, compatibleRegistry("2.0.0", "2.0.0")));
}

test "extension_upgrade preserves data and supports caller rollback" {
    var db = try sqlite.Database.open(":memory:");
    defer db.deinit();
    try db.exec(ext.extensions_schema_sql);
    try ext.install(&db, ext.Registry.init(&.{old()}), "upgrade", null);
    try std.testing.expectError(error.ExtensionIncompatible, ext.check(&db, registry(upgrade), "upgrade"));
    try db.exec("BEGIN; CREATE TABLE earlier(id INTEGER)");
    try ext.upgrade(std.testing.allocator, &db, registry(upgrade), "upgrade", null);
    try expectVersion(&db, "2.0.0");
    try ext.check(&db, registry(upgrade), "upgrade");
    var stmt = try db.prepare("SELECT value, added FROM _zova_ext_upgrade_data");
    defer stmt.deinit();
    try std.testing.expect(try stmt.step() == .row);
    try std.testing.expectEqualStrings("retained", stmt.columnText(0));
    try std.testing.expectEqual(@as(i64, 7), stmt.columnInt64(1));
    try stmt.reset();
    try db.exec("ROLLBACK");
    try expectVersion(&db, "1.0.0");
    try ext.upgrade(std.testing.allocator, &db, registry(upgrade), "upgrade", null);
    try expectVersion(&db, "2.0.0");
}

test "extension_upgrade failed hook leaves earlier caller work and metadata intact" {
    var db = try sqlite.Database.open(":memory:");
    defer db.deinit();
    try db.exec(ext.extensions_schema_sql);
    try ext.install(&db, ext.Registry.init(&.{old()}), "upgrade", null);
    try db.exec("BEGIN; CREATE TABLE earlier(id INTEGER)");
    try std.testing.expectError(error.OutOfMemory, ext.upgrade(std.testing.allocator, &db, registry(fail), "upgrade", null));
    try expectVersion(&db, "1.0.0");
    try std.testing.expectError(error.SqliteError, db.exec("SELECT added FROM _zova_ext_upgrade_data"));
    try db.exec("INSERT INTO earlier VALUES(1); COMMIT");
}

fn allocationUpgrade(allocator: std.mem.Allocator) !void {
    var db = try sqlite.Database.open(":memory:");
    defer db.deinit();
    try db.exec(ext.extensions_schema_sql);
    try ext.install(&db, ext.Registry.init(&.{old()}), "upgrade", null);
    ext.upgrade(allocator, &db, registry(upgrade), "upgrade", null) catch |err| {
        try expectVersion(&db, "1.0.0");
        try std.testing.expectError(error.SqliteError, db.exec("SELECT added FROM _zova_ext_upgrade_data"));
        return err;
    };
    try expectVersion(&db, "2.0.0");
}

fn allocationCompatibleUpgrade(allocator: std.mem.Allocator) !void {
    var db = try sqlite.Database.open(":memory:");
    defer db.deinit();
    try db.exec(ext.extensions_schema_sql);
    try ext.install(&db, ext.Registry.init(&.{old()}), "upgrade", null);
    try db.exec("BEGIN; CREATE TABLE earlier(id INTEGER)");
    ext.upgrade(allocator, &db, compatibleUpgradeRegistry(upgrade), "upgrade", null) catch |err| {
        try expectVersion(&db, "1.0.0");
        try std.testing.expectError(error.SqliteError, db.exec("SELECT added FROM _zova_ext_upgrade_data"));
        try db.exec("INSERT INTO earlier VALUES(1); COMMIT");
        return err;
    };
    try expectVersion(&db, "2.0.0");
    try db.exec("ROLLBACK");
    try expectVersion(&db, "1.0.0");
}

test "extension_upgrade allocation failures roll back and release all allocations" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationUpgrade, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationCompatibleUpgrade, .{});
}

test "extension_upgrade SQL validation and metadata-write faults are atomic" {
    var db = try sqlite.Database.open(":memory:");
    defer db.deinit();
    try db.exec(ext.extensions_schema_sql);
    try ext.install(&db, ext.Registry.init(&.{old()}), "upgrade", null);
    try std.testing.expectError(error.SqliteError, ext.upgrade(std.testing.allocator, &db, registry(failSql), "upgrade", null));
    try expectVersion(&db, "1.0.0");
    try std.testing.expectError(error.ExtensionInvalid, ext.upgrade(std.testing.allocator, &db, registry(upgrade), "upgrade", rejectCore));
    try expectVersion(&db, "1.0.0");
    // A target check failure also rolls back the attempted schema changes.
    try std.testing.expectError(error.SqliteError, ext.upgrade(std.testing.allocator, &db, registry(noop), "upgrade", null));
    try db.exec("CREATE TRIGGER block_upgrade BEFORE UPDATE ON _zova_extensions BEGIN SELECT RAISE(ABORT, 'injected'); END");
    try std.testing.expectError(error.Constraint, ext.upgrade(std.testing.allocator, &db, registry(upgrade), "upgrade", null));
    try expectVersion(&db, "1.0.0");
    try std.testing.expectError(error.SqliteError, db.exec("SELECT added FROM _zova_ext_upgrade_data"));
}

test "extension_upgrade rejects undeclared paths and downgrades" {
    var db = try sqlite.Database.open(":memory:");
    defer db.deinit();
    try db.exec(ext.extensions_schema_sql);
    try ext.install(&db, ext.Registry.init(&.{old()}), "upgrade", null);
    try std.testing.expectError(error.ExtensionUnavailable, ext.upgrade(std.testing.allocator, &db, .{}, "upgrade", null));
    try std.testing.expectError(error.ExtensionIncompatible, ext.upgrade(std.testing.allocator, &db, ext.Registry.init(&.{target()}), "upgrade", null));
    try ext.upgrade(std.testing.allocator, &db, registry(upgrade), "upgrade", null);
    try std.testing.expectError(error.ExtensionIncompatible, ext.upgrade(std.testing.allocator, &db, registry(upgrade), "upgrade", null));
    const down: ext.Registry = .{ .extensions = &.{old()}, .upgrades = &.{.{ .name = "upgrade", .from_version = "2.0.0", .to_version = "1.0.0", .hook = noop }} };
    try std.testing.expectError(error.ExtensionIncompatible, ext.upgrade(std.testing.allocator, &db, down, "upgrade", null));
    try expectVersion(&db, "2.0.0");
}

test "extension_upgrade validates source ABI and preserves legacy ABI compatibility" {
    var db = try sqlite.Database.open(":memory:");
    defer db.deinit();
    try db.exec(ext.extensions_schema_sql);
    try ext.install(&db, ext.Registry.init(&.{old()}), "upgrade", null);
    try db.exec("UPDATE _zova_extensions SET zova_abi_min='99.0.0'");
    try std.testing.expectError(error.ExtensionIncompatible, ext.upgrade(std.testing.allocator, &db, registry(upgrade), "upgrade", null));
    try expectVersion(&db, "1.0.0");
    try db.exec("UPDATE _zova_extensions SET zova_abi_min='0.26.0'");
    try ext.upgrade(std.testing.allocator, &db, registry(upgrade), "upgrade", null);
    try expectVersion(&db, "2.0.0");
}

test "extension_upgrade explicit maintenance open backup restore and reopen" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(allocator, ".zig-cache/tmp/{s}/app.zova", .{tmp.sub_path}, 0);
    defer allocator.free(path);
    const backup = try std.fmt.allocPrintSentinel(allocator, ".zig-cache/tmp/{s}/backup.zova", .{tmp.sub_path}, 0);
    defer allocator.free(backup);
    const restored = try std.fmt.allocPrintSentinel(allocator, ".zig-cache/tmp/{s}/restored.zova", .{tmp.sub_path}, 0);
    defer allocator.free(restored);
    {
        var db = try zova.Database.createWithExtensions(path, ext.Registry.init(&.{old()}));
        defer db.deinit();
        try db.installExtension("upgrade");
    }
    try std.testing.expectError(error.ExtensionIncompatible, zova.Database.openWithExtensions(path, registry(upgrade)));
    {
        var db = try zova.Database.openForExtensionUpgradeWithExtensions(path, .{}, registry(upgrade));
        defer db.deinit();
        try db.upgradeExtension("upgrade");
    }
    {
        var db = try zova.Database.openWithExtensions(path, registry(upgrade));
        defer db.deinit();
        try db.backupTo(backup, .{});
    }
    try zova.restoreBackupWithExtensions(backup, restored, .{}, registry(upgrade));
    var db = try zova.Database.openWithExtensions(restored, registry(upgrade));
    defer db.deinit();
    try expectVersion(&db.sqlite_db, "2.0.0");
    try db.checkExtension("upgrade");
    const skipped = try ext.salvageInstalled(allocator, &db.sqlite_db, null, ext.Registry.init(&.{old()}), .plan);
    try std.testing.expectEqual(@as(u64, 1), skipped.skipped_extensions);
}
