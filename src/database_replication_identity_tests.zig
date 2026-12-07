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

test "mint writes a fresh history id inside the caller's transaction" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    var db = try testingCreatePlain(path);
    db.deinit();

    var raw = try sqlite.Database.open(path);
    defer raw.deinit();
    try std.testing.expect(try replication_identity.read(&raw) == null);
    try raw.exec("begin");
    const first = try replication_identity.mint(&raw);
    try raw.exec("rollback");
    try std.testing.expect(try replication_identity.read(&raw) == null);

    try raw.exec("begin");
    const second = try replication_identity.mint(&raw);
    try raw.exec("commit");
    try std.testing.expect(!std.mem.eql(u8, &first, &second));
    try std.testing.expectEqualSlices(u8, &second, &(try replication_identity.read(&raw)).?);

    try raw.exec("begin");
    const third = try replication_identity.mint(&raw);
    try raw.exec("commit");
    try std.testing.expect(!std.mem.eql(u8, &second, &third));
    try std.testing.expectEqualSlices(u8, &third, &(try replication_identity.read(&raw)).?);
}

test "a cwal-2-repl set needs a well-formed history id; any history id must be well formed" {
    if (!cwal_available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "repl.zova");
    {
        var db = try Database.create(path);
        db.deinit();
    }
    // A cwal-2 set may carry a well-formed id (enable and disable order
    // their steps in #359).
    try execRaw(path, "insert into _zova_meta (key, value) values ('history_id', '00112233445566778899aabbccddeeff'); pragma wal_checkpoint(truncate)");
    {
        var db = try Database.open(path);
        db.deinit();
    }
    try execRaw(path, "update _zova_meta set value = '00112233445566778899AABBCCDDEEFF' where key = 'history_id'; pragma wal_checkpoint(truncate)");
    try std.testing.expectError(error.NotZovaDatabase, Database.open(path));
    try std.testing.expectError(error.NotZovaDatabase, Database.openWithOptions(path, .{ .read_only = true }));

    try execRaw(path, "update _zova_meta set value = 'cwal-2-repl' where key = 'commit_protocol'; delete from _zova_meta where key = 'history_id'; pragma wal_checkpoint(truncate)");
    try std.testing.expectError(error.NotZovaDatabase, Database.open(path));
    try std.testing.expectError(error.NotZovaDatabase, Database.openWithOptions(path, .{ .read_only = true }));
    // The raw probe still reports what main declares.
    try std.testing.expectEqual(zova.CommitProtocolProbe.cwal2_repl, try zova.classifyCommitProtocol(path));

    try execRaw(path, "insert into _zova_meta (key, value) values ('history_id', '0011223344556677'); pragma wal_checkpoint(truncate)");
    try std.testing.expectError(error.NotZovaDatabase, Database.open(path));

    try execRaw(path, "update _zova_meta set value = '00112233445566778899aabbccddeeff' where key = 'history_id'; pragma wal_checkpoint(truncate)");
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
