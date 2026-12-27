//! Migration dry-run planning tests.
//!
//! `planMigration` must report the same outcome a real migration would reach
//! through its classification, destination and preflight checks, plus the
//! per-member copy sizes and extension needs, while creating and modifying
//! nothing.

const std = @import("std");
const ext = @import("extension.zig");
const sqlite = @import("sqlite.zig");
const zova = @import("zova.zig");
const version = @import("version.zig");

const fixture_dir = "tests/fixtures";

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn copyFixtureInto(destination_path: []const u8, fixture_name: []const u8) !void {
    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try std.fmt.bufPrint(&source_buffer, "{s}/{s}", .{ fixture_dir, fixture_name });
    try std.Io.Dir.cwd().copyFile(source_path, std.Io.Dir.cwd(), destination_path, io(), .{});
}

fn fileSha256(path: []const u8) ![32]u8 {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io(), path, std.testing.allocator, .limited(64 * 1024 * 1024));
    defer std.testing.allocator.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

fn fileSize(path: []const u8) !u64 {
    const stat = try std.Io.Dir.cwd().statFile(io(), path, .{});
    return stat.size;
}

fn exists(path: []const u8) bool {
    std.Io.Dir.cwd().access(io(), path, .{}) catch return false;
    return true;
}

fn entryCount(dir_path: []const u8) !usize {
    var dir = try std.Io.Dir.cwd().openDir(io(), dir_path, .{ .iterate = true });
    defer dir.close(io());
    var iterator = dir.iterate();
    var count: usize = 0;
    while (try iterator.next(io())) |_| count += 1;
    return count;
}

fn currentFormat() u32 {
    return std.fmt.parseInt(u32, version.format_version, 10) catch unreachable;
}

/// Copy a committed bound set into `set_dir` and point its bindings at the
/// copies, as the bound-set migration tests do.
fn stageBoundSet(set_dir: []const u8, comptime format: []const u8) ![:0]u8 {
    const stem = "bound-main-format-" ++ format;
    inline for (.{ "", ".objects", ".vectors", ".graphs" }) |suffix| {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "{s}/" ++ stem ++ suffix ++ ".zova", .{set_dir});
        try copyFixtureInto(path, stem ++ suffix ++ ".zova");
    }
    const main = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/" ++ stem ++ ".zova", .{set_dir}, 0);
    errdefer std.testing.allocator.free(main);
    var raw = try sqlite.Database.open(main);
    defer raw.deinit();
    inline for (.{
        .{ .role = "object_store", .suffix = "objects" },
        .{ .role = "vector_store", .suffix = "vectors" },
        .{ .role = "graph_store", .suffix = "graphs" },
    }) |entry| {
        var update = try raw.prepare("update _zova_bound_stores set path = ?1 where role = ?2");
        defer update.deinit();
        var sibling_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const sibling = try std.fmt.bufPrintSentinel(&sibling_buffer, "{s}/" ++ stem ++ ".{s}.zova", .{ set_dir, entry.suffix }, 0);
        try update.bindText(1, sibling);
        try update.bindText(2, entry.role);
        _ = try update.step();
    }
    return main;
}

test "planMigration reports a single-file plan and creates nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source = try std.fmt.bufPrintSentinel(&source_buffer, "{s}/plan-source.zova", .{dir}, 0);
    try copyFixtureInto(source, "format-9.zova");
    const source_before = try fileSha256(source);
    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const destination = try std.fmt.bufPrintSentinel(&dest_buffer, "{s}/plan-destination.zova", .{dir}, 0);

    var plan = try zova.planMigration(std.testing.allocator, source, destination, .{}, zova.bundledExtensionRegistry());
    defer plan.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u32, 9), plan.source_format);
    try std.testing.expectEqual(currentFormat(), plan.target_format);
    try std.testing.expectEqual(zova.FormatCompatibility.migratable, plan.compatibility);
    try std.testing.expect(plan.verify);
    try std.testing.expectEqual(@as(?zova.Error, null), plan.failure);
    try std.testing.expectEqual(zova.MigrationPreflight.passed, plan.preflight);

    try std.testing.expectEqual(@as(usize, 1), plan.members.len);
    const main = plan.members[0];
    try std.testing.expectEqualStrings("main", main.role);
    try std.testing.expectEqualStrings(source, main.source_path);
    try std.testing.expectEqualStrings(destination, main.destination_path);
    try std.testing.expect(!main.destination_exists);
    const sizes = main.sizes.?;
    try std.testing.expect(sizes.page_size > 0);
    try std.testing.expectEqual(try fileSize(source), sizes.copyBytes());
    try std.testing.expectEqual(sizes.freelist_count * sizes.page_size, sizes.freeBytes());
    try std.testing.expectEqual(try fileSize(source), plan.copyBytes());

    var recovery_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const recovery = try std.fmt.bufPrint(&recovery_buffer, "{s}.migration-recovery", .{destination});
    try std.testing.expectEqualStrings(recovery, plan.recovery_directory);
    try std.testing.expect(!plan.recovery_directory_exists);

    // The format-9 fixture carries the bundled trigram extension.
    try std.testing.expectEqual(@as(usize, 1), plan.extensions.len);
    try std.testing.expectEqualStrings("trgm", plan.extensions[0].name);
    try std.testing.expect(plan.extensions[0].bundled);
    try std.testing.expectEqual(@as(?zova.Error, null), plan.extensions[0].availability);

    // Nothing was created and the source is byte-identical.
    try std.testing.expectEqual(@as(usize, 1), try entryCount(dir));
    try std.testing.expectEqualSlices(u8, &source_before, &(try fileSha256(source)));
}

test "planMigration plans every bound store and flags existing destinations like migrateDatabase" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const source = try stageBoundSet(dir, "11");
    defer std.testing.allocator.free(source);
    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const destination = try std.fmt.bufPrintSentinel(&dest_buffer, "{s}/migrated.zova", .{dir}, 0);

    {
        var plan = try zova.planMigration(std.testing.allocator, source, destination, .{}, zova.bundledExtensionRegistry());
        defer plan.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(u32, 11), plan.source_format);
        try std.testing.expectEqual(@as(?zova.Error, null), plan.failure);
        try std.testing.expectEqual(zova.MigrationPreflight.passed, plan.preflight);
        try std.testing.expectEqual(@as(usize, 4), plan.members.len);
        var total: u64 = 0;
        inline for (.{ "main", "objects", "vectors", "graphs" }, 0..) |role, index| {
            const member = plan.members[index];
            try std.testing.expectEqualStrings(role, member.role);
            try std.testing.expect(!member.destination_exists);
            try std.testing.expectEqual(try fileSize(member.source_path), member.sizes.?.copyBytes());
            total += member.sizes.?.copyBytes();
        }
        try std.testing.expectEqualStrings(destination, plan.members[0].destination_path);
        var sibling_buffer: [std.fs.max_path_bytes]u8 = undefined;
        try std.testing.expectEqualStrings(
            try std.fmt.bufPrint(&sibling_buffer, "{s}/migrated.vectors.zova", .{dir}),
            plan.members[2].destination_path,
        );
        try std.testing.expectEqual(total, plan.copyBytes());
    }
    try std.testing.expectEqual(@as(usize, 4), try entryCount(dir));

    // An existing sibling destination fails the plan exactly as it fails a
    // real migration.
    var sibling_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const sibling = try std.fmt.bufPrint(&sibling_buffer, "{s}/migrated.vectors.zova", .{dir});
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = sibling, .data = "occupied" });
    {
        var plan = try zova.planMigration(std.testing.allocator, source, destination, .{}, zova.bundledExtensionRegistry());
        defer plan.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(?zova.Error, error.DestinationExists), plan.failure);
        try std.testing.expect(plan.members[2].destination_exists);
        try std.testing.expect(!plan.members[0].destination_exists);
    }
    try std.testing.expectError(error.DestinationExists, zova.migrateDatabase(source, destination, .{}));
    try std.Io.Dir.cwd().deleteFile(io(), sibling);

    // So does a leftover recovery directory.
    var recovery_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const recovery = try std.fmt.bufPrint(&recovery_buffer, "{s}.migration-recovery", .{destination});
    try std.Io.Dir.cwd().createDir(io(), recovery, .default_dir);
    {
        var plan = try zova.planMigration(std.testing.allocator, source, destination, .{}, zova.bundledExtensionRegistry());
        defer plan.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(?zova.Error, error.DestinationExists), plan.failure);
        try std.testing.expect(plan.recovery_directory_exists);
    }
    try std.testing.expectError(error.DestinationExists, zova.migrateDatabase(source, destination, .{}));
}

/// Where the one page of the index of `_zova_meta` is, and its size.
fn metaIndexPage(store_path: [:0]const u8) !struct { u64, usize } {
    var store = try sqlite.Database.openWithFlags(store_path, .read_only);
    defer store.deinit();
    var stmt = try store.prepare("select (rootpage - 1) * page_size, page_size from sqlite_schema, pragma_page_size where name = 'sqlite_autoindex__zova_meta_1'");
    defer stmt.deinit();
    try std.testing.expectEqual(.row, try stmt.step());
    return .{ @intCast(stmt.columnInt64(0)), @intCast(stmt.columnInt64(1)) };
}

/// The index lost the entry of the store's epoch. Unlike what `damageEpoch`
/// does, `quick_check` finds this.
fn loseEpochEntry(store_path: [:0]const u8, kind: []const u8) !void {
    const offset, const page_size = try metaIndexPage(store_path);
    const cwd = std.Io.Dir.cwd();
    const good = try cwd.readFileAlloc(io(), store_path, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(good);
    {
        var store = try sqlite.Database.openWithFlags(store_path, .read_write);
        defer store.deinit();
        var sql: [96]u8 = undefined;
        try store.exec(try std.fmt.bufPrintSentinel(&sql, "delete from _zova_meta where key = '{s}_epoch'", .{kind}, 0));
    }
    {
        const file = try cwd.openFile(io(), store_path, .{});
        defer file.close(io());
        try std.testing.expectEqual(page_size, try file.readPositionalAll(io(), good[@intCast(offset)..][0..page_size], offset));
    }
    try cwd.writeFile(io(), .{ .sub_path = store_path, .data = good });
    var store = try sqlite.Database.openWithFlags(store_path, .read_only);
    defer store.deinit();
    var check = try store.prepare("pragma quick_check");
    defer check.deinit();
    try std.testing.expectEqual(.row, try check.step());
    try std.testing.expect(std.mem.indexOf(u8, check.columnText(0), "wrong # of entries in index") != null);
}

/// The index entry of the store's epoch now names a row that is not there, so
/// SQLite reports a read of the epoch as Corrupt.
fn damageEpoch(store_path: [:0]const u8, kind: []const u8) !void {
    const offset, const page_size = try metaIndexPage(store_path);
    const file = try std.Io.Dir.cwd().openFile(io(), store_path, .{ .mode = .read_write });
    defer file.close(io());
    var page: [65536]u8 = undefined;
    try std.testing.expectEqual(page_size, try file.readPositionalAll(io(), page[0..page_size], offset));
    var buffer: [16]u8 = undefined;
    const key = try std.fmt.bufPrint(&buffer, "{s}_epoch", .{kind});
    const entry = std.mem.indexOf(u8, page[0..page_size], key) orelse return error.NoIndexEntry;
    try file.writePositionalAll(io(), &.{0x7e}, offset + entry + key.len);
}

/// Damage in the table itself: the value of `key` is long, and the chain of
/// pages that holds it is broken.
fn breakEpochValue(store_path: [:0]const u8, comptime key: []const u8) !void {
    {
        var store = try sqlite.Database.openWithFlags(store_path, .read_write);
        defer store.deinit();
        try store.exec("update _zova_meta set value = replace(hex(zeroblob(50000)), '0', '7') where key = '" ++ key ++ "'");
    }
    const file = try std.Io.Dir.cwd().openFile(io(), store_path, .{ .mode = .read_write });
    defer file.close(io());
    var header: [2]u8 = undefined;
    _ = try file.readPositionalAll(io(), &header, 16);
    const stored = std.mem.readInt(u16, &header, .big);
    const page_size: usize = if (stored == 1) 65536 else stored;
    var page: [65536]u8 = undefined;
    var offset: u64 = 0;
    // The first bytes of such a page name the next one.
    while (try file.readPositionalAll(io(), page[0..page_size], offset) == page_size) : (offset += page_size) {
        if (!std.mem.allEqual(u8, page[4..page_size], '7')) continue;
        return file.writePositionalAll(io(), &.{ 0x7f, 0xff, 0xff, 0xff }, offset);
    }
    return error.NoOverflowPage;
}

test "a store whose epoch cannot be repaired in the copy stops the migration, and names no command that refuses too (#466)" {
    const Case = struct { stale: bool, err: zova.Error, text: []const u8 };
    for ([_]Case{
        .{ .stale = true, .err = error.BoundStoreInvalid, .text = "stale store" },
        .{ .stale = false, .err = error.Corrupt, .text = "from a backup" },
    }) |case| {
        errdefer std.debug.print("stale {}\n", .{case.stale});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
        const source = try stageBoundSet(dir, "15");
        defer std.testing.allocator.free(source);
        var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const store_path = try std.fmt.bufPrintSentinel(&store_buffer, "{s}.vectors.zova", .{source[0 .. source.len - ".zova".len]}, 0);
        if (case.stale) {
            {
                var store = try sqlite.Database.open(store_path);
                defer store.deinit();
                try store.exec("update _zova_meta set value = value + 1 where key = 'vector_epoch'");
            }
            try damageEpoch(store_path, "vector");
        } else try breakEpochValue(store_path, "vector_epoch");
        const before = try fileSha256(store_path);
        var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const destination = try std.fmt.bufPrintSentinel(&dest_buffer, "{s}/migrated.zova", .{dir}, 0);
        try std.testing.expectError(case.err, zova.migrateDatabase(source, destination, .{}));
        const detail = zova.takeErrorDetail(case.err) orelse return error.NoDetail;
        try std.testing.expect(std.mem.indexOf(u8, detail, case.text) != null);
        try std.testing.expect(std.mem.indexOf(u8, detail, std.fs.path.basename(store_path)) != null);
        try std.testing.expect(std.mem.indexOf(u8, detail, "salvage") == null);
        try std.testing.expectEqual(before, try fileSha256(store_path));
        try std.testing.expectEqual(@as(usize, 4), try entryCount(dir));
    }
}

test "a read of _zova_meta that failed for another reason is no damage (#466)" {
    const readMetDamage = @import("database/metadata.zig").readMetDamage;
    var db = try sqlite.Database.open(":memory:");
    defer db.deinit();
    for ([_]anyerror{ error.NoMemory, error.Busy, error.Locked, error.Interrupt, error.CantOpen }) |err| try std.testing.expect(!readMetDamage(&db, err));
    try std.testing.expect(readMetDamage(&db, error.Corrupt));
    for ([_]c_int{ sqlite.c.SQLITE_IOERR, sqlite.c.SQLITE_IOERR | (1 << 8), sqlite.c.SQLITE_FULL, sqlite.c.SQLITE_ERROR }) |code| {
        _ = sqlite.c.sqlite3_set_errmsg(db.handle, code, null);
        try std.testing.expectEqual(code == sqlite.c.SQLITE_ERROR, readMetDamage(&db, error.SqliteError));
    }
}

// One store whose own epoch is damaged used to stop the whole migration.
test "a store with a malformed epoch migrates with the epoch its database recorded (#466)" {
    const kinds = [_][]const u8{ "object", "vector", "graph" };
    const suffixes = [_][]const u8{ "objects", "vectors", "graphs" };
    const damaged_index = "";
    const lost_index_entry = "lost";
    const damages = [_][]const u8{
        damaged_index,
        // The check for a damaged source (#799) refuses this one before the
        // repair.
        lost_index_entry,
        "update _zova_meta set value = '9223372036854775807' where key = '{s}_epoch'",
        "update _zova_meta set value = '18446744073709551615' where key = '{s}_epoch'",
        "delete from _zova_meta where key = '{s}_epoch'",
        "update _zova_meta set value = 'not-an-integer' where key = '{s}_epoch'",
        "update _zova_meta set value = '-1' where key = '{s}_epoch'",
        "update _zova_meta set value = '' where key = '{s}_epoch'",
        "update _zova_meta set value = '9223372036854775808' where key = '{s}_epoch'",
    };
    inline for (.{ "10", "15" }) |format| {
        for (kinds, suffixes) |kind, suffix| {
            inline for (damages) |damage| {
                errdefer std.debug.print("format {s}, {s}: {s}\n", .{ format, kind, damage });
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
                const dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
                const source = try stageBoundSet(dir, format);
                defer std.testing.allocator.free(source);
                var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
                const store_path = try std.fmt.bufPrintSentinel(&store_buffer, "{s}.{s}.zova", .{ source[0 .. source.len - ".zova".len], suffix }, 0);
                var sql_buffer: [256]u8 = undefined;
                if (damage.len == 0) {
                    try damageEpoch(store_path, kind);
                } else if (comptime std.mem.eql(u8, damage, lost_index_entry)) {
                    try loseEpochEntry(store_path, kind);
                } else {
                    var store = try sqlite.Database.open(store_path);
                    defer store.deinit();
                    try store.exec(try std.fmt.bufPrintSentinel(&sql_buffer, damage, .{kind}, 0));
                }
                const recorded = recorded: {
                    var main = try sqlite.Database.openWithFlags(source, .read_only);
                    defer main.deinit();
                    var row = try main.prepare(try std.fmt.bufPrintSentinel(&sql_buffer, "select {s}_epoch from _zova_bound_stores where role = '{s}_store'", .{ kind, kind }, 0));
                    defer row.deinit();
                    try std.testing.expectEqual(.row, try row.step());
                    break :recorded row.columnInt64(0);
                };
                try std.testing.expect(recorded > 0);
                const before = try fileSha256(store_path);

                var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
                const destination = try std.fmt.bufPrintSentinel(&dest_buffer, "{s}/migrated.zova", .{dir}, 0);
                {
                    var plan = try zova.planMigration(std.testing.allocator, source, destination, .{}, zova.bundledExtensionRegistry());
                    defer plan.deinit(std.testing.allocator);
                    try std.testing.expectEqual(@as(?zova.Error, null), plan.failure);
                }
                try zova.migrateDatabase(source, destination, .{});
                try std.testing.expectEqual(before, try fileSha256(store_path));

                var db = try zova.Database.open(destination);
                defer db.deinit();
                var stores = try db.listStores(std.testing.allocator);
                defer stores.deinit(std.testing.allocator);
                try std.testing.expectEqual(@as(usize, 3), stores.items.len);
                for (stores.items) |store| {
                    if (std.mem.eql(u8, @tagName(store.kind), kind)) try std.testing.expectEqual(@as(u64, @intCast(recorded)), store.epoch);
                }
                // The store takes writes again, which a malformed epoch refuses.
                _ = try db.putObject("after the migration");
                try db.createVectorCollection("after", .{ .dimensions = 1, .metric = .l2 });
                try db.createGraph("after");
            }
        }
    }
}

test "the repair of a store's epoch fires no trigger of the application (#813)" {
    // The repair updates a malformed epoch and inserts a missing one.
    for ([_][:0]const u8{
        "update _zova_meta set value = 'not-an-integer' where key = 'vector_epoch'",
        "delete from _zova_meta where key = 'vector_epoch'",
    }) |damage| {
        for ([_][:0]const u8{ "insert into app_log values (new.key)", "select raise(abort, 'refused by the application')" }) |action| {
            errdefer std.debug.print("{s}: {s}\n", .{ damage, action });
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
            const source = try stageBoundSet(dir, "15");
            defer std.testing.allocator.free(source);
            var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const store_path = try std.fmt.bufPrintSentinel(&store_buffer, "{s}.vectors.zova", .{source[0 .. source.len - ".zova".len]}, 0);
            {
                var store = try sqlite.Database.open(store_path);
                defer store.deinit();
                try store.exec(damage);
                try store.exec("create table app_log (key)");
                for ([_][]const u8{ "insert", "update" }) |event| {
                    var sql_buffer: [256]u8 = undefined;
                    try store.exec(try std.fmt.bufPrintSentinel(&sql_buffer, "create trigger app_{s} before {s} on _zova_meta when new.key = 'vector_epoch' begin {s}; end", .{ event, event, action }, 0));
                }
            }
            var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const destination = try std.fmt.bufPrintSentinel(&dest_buffer, "{s}/migrated.zova", .{dir}, 0);
            try zova.migrateDatabase(source, destination, .{});

            var db = try zova.Database.open(destination);
            defer db.deinit();
            var rows = try db.sqlite_db.prepare("select (select count(*) from vector_store.app_log), (select count(*) from vector_store.sqlite_schema where name glob 'app_*'), (select value > 0 from vector_store._zova_meta where key = 'vector_epoch')");
            defer rows.deinit();
            try std.testing.expectEqual(.row, try rows.step());
            try std.testing.expectEqual(@as(i64, 0), rows.columnInt64(0));
            // The table and both triggers are still there.
            try std.testing.expectEqual(@as(i64, 3), rows.columnInt64(1));
            try std.testing.expectEqual(@as(i64, 1), rows.columnInt64(2));
        }
    }
}

test "a store whose epoch differs from the recorded one still stops the migration" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const source = try stageBoundSet(dir, "15");
    defer std.testing.allocator.free(source);
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try std.fmt.bufPrintSentinel(&store_buffer, "{s}.graphs.zova", .{source[0 .. source.len - ".zova".len]}, 0);
    {
        var store = try sqlite.Database.open(store_path);
        defer store.deinit();
        try store.exec("update _zova_meta set value = value + 1 where key = 'graph_epoch'");
    }
    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const destination = try std.fmt.bufPrintSentinel(&dest_buffer, "{s}/migrated.zova", .{dir}, 0);
    try std.testing.expectError(error.BoundStoreInvalid, zova.migrateDatabase(source, destination, .{}));
    try std.testing.expectEqual(@as(usize, 4), try entryCount(dir));
}

test "planMigration runs the same source and bound-store preflight as migrateDatabase" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const source = try stageBoundSet(dir, "10");
    defer std.testing.allocator.free(source);
    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const destination = try std.fmt.bufPrintSentinel(&dest_buffer, "{s}/migrated.zova", .{dir}, 0);

    // A binding whose recorded store identity no longer matches the store.
    {
        var raw = try sqlite.Database.open(source);
        defer raw.deinit();
        try raw.exec("update _zova_bound_stores set store_id = printf('%064d', 0) where role = 'graph_store'");
    }
    {
        var plan = try zova.planMigration(std.testing.allocator, source, destination, .{}, zova.bundledExtensionRegistry());
        defer plan.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(?zova.Error, error.BoundStoreInvalid), plan.failure);
        try std.testing.expectEqual(zova.MigrationPreflight.failed, plan.preflight);
        try std.testing.expectEqual(@as(usize, 4), plan.members.len);
    }
    try std.testing.expectError(error.BoundStoreInvalid, zova.migrateDatabase(source, destination, .{}));
    try std.testing.expectEqual(@as(usize, 4), try entryCount(dir));

    // A current-format source has no migration path; preflight is skipped.
    var current_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const current = try std.fmt.bufPrintSentinel(&current_buffer, "{s}/current.zova", .{dir}, 0);
    {
        var db = try zova.Database.create(current);
        db.deinit();
    }
    var plan = try zova.planMigration(std.testing.allocator, current, destination, .{}, zova.bundledExtensionRegistry());
    defer plan.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?zova.Error, error.NoMigrationPath), plan.failure);
    try std.testing.expectEqual(zova.FormatCompatibility.current, plan.compatibility);
    try std.testing.expectEqual(zova.MigrationPreflight.skipped, plan.preflight);
}

fn installPlanTest(db: *sqlite.Database, _: ext.Manifest) ext.Error!void {
    try db.exec("CREATE TABLE _zova_ext_plan_test_data(value INTEGER)");
}
fn checkPlanTest(db: *sqlite.Database, _: ext.Manifest) ext.Error!void {
    try db.exec("SELECT value FROM _zova_ext_plan_test_data");
}
fn noopPlanTest(_: *sqlite.Database, _: ext.Manifest) ext.Error!void {}

const plan_test_extensions = [_]ext.Extension{.{
    .manifest = .{ .name = "plan_test", .version = "1.0.0", .storage_prefix = "_zova_ext_plan_test_", .zova_abi_min = "2.0.0" },
    .install = installPlanTest,
    .check = checkPlanTest,
    .drop = noopPlanTest,
}};

test "planMigration reports installed extensions that need code for verification" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source = try std.fmt.bufPrintSentinel(&source_buffer, "{s}/ext-source.zova", .{dir}, 0);
    try copyFixtureInto(source, "format-11.zova");
    const plan_test_registry = ext.Registry.init(&plan_test_extensions);
    {
        // Install into the genuine format-11 file the way a 1.1.0 host would have.
        var raw = try sqlite.Database.open(source);
        defer raw.deinit();
        try ext.install(&raw, plan_test_registry, "plan_test", null);
    }
    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const destination = try std.fmt.bufPrintSentinel(&dest_buffer, "{s}/ext-destination.zova", .{dir}, 0);

    {
        var plan = try zova.planMigration(std.testing.allocator, source, destination, .{}, zova.bundledExtensionRegistry());
        defer plan.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(?zova.Error, error.ExtensionUnavailable), plan.failure);
        try std.testing.expectEqual(zova.MigrationPreflight.passed, plan.preflight);
        var found = false;
        for (plan.extensions) |item| {
            if (!std.mem.eql(u8, item.name, "plan_test")) continue;
            found = true;
            try std.testing.expect(!item.bundled);
            try std.testing.expectEqualStrings("1.0.0", item.version);
            try std.testing.expectEqual(@as(?zova.Error, error.ExtensionUnavailable), item.availability);
        }
        try std.testing.expect(found);
    }
    try std.testing.expectError(error.ExtensionUnavailable, zova.migrateDatabase(source, destination, .{}));

    // Without verification the real migration never loads extension code.
    {
        var plan = try zova.planMigration(std.testing.allocator, source, destination, .{ .verify = false }, zova.bundledExtensionRegistry());
        defer plan.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(?zova.Error, null), plan.failure);
    }

    // Supplying the extension's code satisfies the plan.
    var owned = try zova.DynamicExtensionOwnedRegistry.init(std.testing.allocator, &.{ zova.bundledExtensionRegistry(), plan_test_registry });
    defer owned.deinit();
    var plan = try zova.planMigration(std.testing.allocator, source, destination, .{}, owned.registry());
    defer plan.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?zova.Error, null), plan.failure);
    for (plan.extensions) |item| try std.testing.expectEqual(@as(?zova.Error, null), item.availability);
    try std.testing.expectEqual(@as(usize, 1), try entryCount(dir));
}

fn planBoundSetForAllocationFailure(allocator: std.mem.Allocator, source: [:0]const u8, destination: [:0]const u8) !void {
    var plan = try zova.planMigration(allocator, source, destination, .{}, zova.bundledExtensionRegistry());
    plan.deinit(allocator);
}

test "planMigration releases everything on every allocation failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const source = try stageBoundSet(dir, "11");
    defer std.testing.allocator.free(source);
    var dest_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const destination = try std.fmt.bufPrintSentinel(&dest_buffer, "{s}/migrated.zova", .{dir}, 0);

    try std.testing.checkAllAllocationFailures(std.testing.allocator, planBoundSetForAllocationFailure, .{ source, destination });
    try std.testing.expectEqual(@as(usize, 4), try entryCount(dir));
}
