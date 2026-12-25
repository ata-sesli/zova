//! Format-16 replication identity (#358): `history_id` in main's
//! `_zova_meta` and its validation.

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const replication_identity = @import("database/replication_identity.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const testingCreatePlain = @import("zova_test_support.zig").testingCreatePlain;

const Database = zova.Database;
const cwal_available = @import("database/cwal_set.zig").available;

fn execRaw(path: [:0]const u8, sql: [:0]const u8) !void {
    var raw = try sqlite.Database.open(path);
    defer raw.deinit();
    try raw.exec(sql);
}

test "a history id parses only as 32 lowercase hex characters and formats back" {
    const text = "00112233445566778899aabbccddeeff";
    const id = replication_identity.parse(text).?;
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff }, &id);
    try std.testing.expectEqualStrings(text, &replication_identity.format(&id));
    for ([_][]const u8{
        "",
        "00112233445566778899aabbccddeef",
        "00112233445566778899aabbccddeeff0",
        "00112233445566778899AABBCCDDEEFF",
        "00112233445566778899aabbccddeefg",
        "00112233-45566778899aabbccddeeff",
    }) |bad| try std.testing.expect(replication_identity.parse(bad) == null);
}

test "write stores a history id inside the caller's transaction" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    var db = try testingCreatePlain(path);
    db.deinit();

    var raw = try sqlite.Database.open(path);
    defer raw.deinit();
    try std.testing.expect(try replication_identity.read(&raw) == null);
    const first: replication_identity.HistoryId = @splat(0x11);
    const second: replication_identity.HistoryId = @splat(0x22);
    try raw.exec("begin");
    try replication_identity.write(&raw, &first);
    try raw.exec("rollback");
    try std.testing.expect(try replication_identity.read(&raw) == null);

    try raw.exec("begin");
    try replication_identity.write(&raw, &first);
    try raw.exec("commit");
    try std.testing.expectEqualSlices(u8, &first, &(try replication_identity.read(&raw)).?);
    try raw.exec("begin");
    try replication_identity.write(&raw, &second);
    try raw.exec("commit");
    try std.testing.expectEqualSlices(u8, &second, &(try replication_identity.read(&raw)).?);
}

test "any history id must be well formed; the retired cwal-2-repl protocol value is refused" {
    if (!cwal_available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "repl.zova");
    {
        var db = try Database.create(path);
        db.deinit();
    }
    // The node state decides replication (#402): a set with replication
    // off may keep a well-formed main history id.
    try execRaw(path, "insert into _zova_meta (key, value) values ('history_id', '00112233445566778899aabbccddeeff'); pragma wal_checkpoint(truncate)");
    {
        var db = try Database.open(path);
        db.deinit();
    }
    try execRaw(path, "update _zova_meta set value = '00112233445566778899AABBCCDDEEFF' where key = 'history_id'; pragma wal_checkpoint(truncate)");
    try std.testing.expectError(error.NotZovaDatabase, Database.open(path));
    try std.testing.expectError(error.NotZovaDatabase, Database.openWithOptions(path, .{ .read_only = true }));
    try execRaw(path, "update _zova_meta set value = '0011223344556677' where key = 'history_id'; pragma wal_checkpoint(truncate)");
    try std.testing.expectError(error.NotZovaDatabase, Database.open(path));

    // Unreleased format-16 builds declared `cwal-2-repl`; replication is
    // node-local now and the value is unknown (#402).
    try execRaw(path, "update _zova_meta set value = '00112233445566778899aabbccddeeff' where key = 'history_id'; update _zova_meta set value = 'cwal-2-repl' where key = 'commit_protocol'; pragma wal_checkpoint(truncate)");
    try std.testing.expectError(error.UnsupportedZovaVersion, Database.open(path));
    try std.testing.expectEqual(zova.CommitProtocolProbe.unsupported, try zova.classifyCommitProtocol(path));

    try execRaw(path, "update _zova_meta set value = 'cwal-2' where key = 'commit_protocol'; pragma wal_checkpoint(truncate)");
    var db = try Database.open(path);
    defer db.deinit();
    try std.testing.expectEqual(Database.CommitProtocol.cwal, db.commitProtocol());
}

test "a store file opened alone never carries a history id" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "store.zova");
    try zova.createVectorStore(store_path);
    const validation = @import("database/validation.zig");
    const format_version = @import("version.zig").format_version;

    var raw = try sqlite.Database.open(store_path);
    defer raw.deinit();
    try validation.validateVectorStoreDatabaseExpected(&raw, format_version);
    try raw.exec("insert into _zova_meta (key, value) values ('history_id', '00112233445566778899aabbccddeeff')");
    try std.testing.expectError(error.NotZovaDatabase, validation.validateVectorStoreDatabaseExpected(&raw, format_version));
}

test "a pending unbind's key must be well formed; one naming a missing file does not stop an open and stays" {
    if (!cwal_available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "repl.zova");
    {
        var db = try Database.create(path);
        db.deinit();
    }
    for ([_][:0]const u8{ "", "2", "2 ", "0 /x.zova", "99 /x.zova", "n:00 2 /x.zova", "n:00112233445566778899aabbccddeefg 2 /x.zova" }) |bad| {
        var sql: [256]u8 = undefined;
        try execRaw(path, try std.fmt.bufPrintSentinel(&sql, "insert or replace into _zova_meta (key, value) values ('cwal_pending_unbind', '{s}'); pragma wal_checkpoint(truncate)", .{bad}, 0));
        try std.testing.expectError(error.BoundStoreInvalid, Database.open(path));
        try std.testing.expectError(error.BoundStoreInvalid, Database.openWithOptions(path, .{ .read_only = true }));
    }
    // Without node state an untagged key is this node's. The unbind cannot be
    // finished without the file, and a folder that is missing does not show
    // that the store was deleted (#730): the open goes on and keeps the key.
    try execRaw(path, "update _zova_meta set value = '2 /nonexistent/x.zova' where key = 'cwal_pending_unbind'; pragma wal_checkpoint(truncate)");
    {
        var reader = try Database.openWithOptions(path, .{ .read_only = true });
        reader.deinit();
    }
    var db = try Database.open(path);
    defer db.deinit();
    var stmt = try db.sqlite_db.prepare("select count(*) from main._zova_meta where key = 'cwal_pending_unbind'");
    defer stmt.deinit();
    try std.testing.expect(try stmt.step() == .row);
    try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(0));
}
