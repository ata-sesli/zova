//! Prepared transactions on replication-enabled sets through the public API
//! (#416), in the only build with the bypass of the refusals that R5 (#418)
//! lifts (`cwal.replicatedPreparesOption`). prepare_exposure_tests.zig
//! checks the builds without it.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const replication = @import("replication.zig");
const fx = @import("replication_export_tests.zig");

const Database = zova.Database;
const main_scope: zova.PreparableScope = .{ .writes = &.{.main} };

fn rows(db: *Database) !i64 {
    var stmt = try db.sqlite_db.prepare("select count(*) from t");
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

fn prepare(db: *Database, xid: zova.PreparedXid) !void {
    try db.beginPreparable(main_scope);
    try db.exec("insert into t values (7, 'p')");
    try db.prepareTransaction(xid);
}

test "bypass: a replication-enabled set prepares and commits, and a standby follows; a standby still refuses" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expect(!cwal_set.refusesReplicatedPrepares());
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    var db = try fx.open(set.main);
    defer db.deinit();
    _ = try db.exportBootstrap(set.bootstrap, null);
    try replication.Standby.create(set.standby, set.bootstrap);
    var standby = try replication.Standby.open(testing.allocator, set.standby);
    defer standby.close();

    const xid: zova.PreparedXid = @splat(0x11);
    try prepare(&db, xid);
    _ = try fx.cut(&db);
    try fx.follow(&db, &standby);
    {
        var reader = try Database.openWithOptions(set.standby, .{ .read_only = true });
        defer reader.deinit();
        try testing.expectEqual(@as(i64, 0), try rows(&reader));
        try testing.expectError(error.ReplicationStandby, reader.beginPreparable(main_scope));
        try testing.expectError(error.ReplicationStandby, reader.preparedOutcome(xid));
    }
    try testing.expectEqual(zova.PreparedOutcome.committed, (try db.resolvePrepared(xid, .commit)).outcome);
    _ = try fx.cut(&db);
    try fx.follow(&db, &standby);
    var reader = try Database.openWithOptions(set.standby, .{ .read_only = true });
    defer reader.deinit();
    try testing.expectEqual(@as(i64, 1), try rows(&reader));
}

// The bypass lifts the refusal (`Misuse`), but not yet the transition's need
// to reserve every member, which the prepare's hold denies: enabling over an
// outstanding prepare is engine work of its own (#416).
test "bypass: an enable over a prepare passes the refusal, is Busy on the hold and changes nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try @import("zova_test_support.zig").testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    var db = try Database.create(path);
    defer db.deinit();
    try db.exec("create table t(x, y)");
    const xid: zova.PreparedXid = @splat(0x12);
    try prepare(&db, xid);
    try testing.expectError(error.Busy, db.enableReplication(.{}));
    try testing.expect(!cwal_set.replicationEnabled(db.cwal_conn.?));
    try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(xid));
    try testing.expectEqual(@as(i64, 0), try rows(&db));
    try testing.expectEqual(zova.PreparedOutcome.committed, (try db.resolvePrepared(xid, .commit)).outcome);
    try testing.expectEqual(@as(i64, 1), try rows(&db));
    try db.enableReplication(.{});
    try testing.expect(cwal_set.replicationEnabled(db.cwal_conn.?));
}
