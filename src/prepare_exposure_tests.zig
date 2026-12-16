//! Prepared transactions with replication as a user reaches them (#418): a
//! build with production options prepares and resolves on a
//! replication-enabled set, and enables replication over an outstanding
//! prepare, through the Zig API and the C ABI. A standby still refuses every
//! prepare, and a re-mint and a disable stay refused over one. One binding
//! is checked in bindings/rust/zova/tests/prepared.rs.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const change_tracking = @import("change_tracking.zig");
const replication = @import("replication.zig");
const fx = @import("replication_export_tests.zig");
const c_api = @import("c_api_internal.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

const Database = zova.Database;
const Status = c_api.zova_status;
const main_scope: zova.PreparableScope = .{ .writes = &.{.main} };
const main_member = [_]c_api.zova_prepared_member{.{ .member = c_api.ZOVA_PROGRESS_MEMBER_MAIN }};

fn rows(db: *Database) !i64 {
    var stmt = try db.sqlite_db.prepare("select count(*) from t");
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

fn standbyRows(path: [:0]const u8) !i64 {
    var reader = try Database.openWithOptions(path, .{ .read_only = true });
    defer reader.deinit();
    return rows(&reader);
}

fn prepare(db: *Database, xid: zova.PreparedXid) !zova.PreparedToken {
    try db.beginPreparable(main_scope);
    try db.exec("insert into t values (7, 'p')");
    return db.prepareTransaction(xid);
}

test "exposure: the Zig API prepares and resolves on a replicated set, a standby follows and refuses prepares" {
    if (!cwal_set.available) return error.SkipZigTest;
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
    const before = try rows(&db);

    for ([_]zova.PreparedDecision{ .commit, .abort }, 0..) |decision, i| {
        const want = before + 1;
        const xid: zova.PreparedXid = @splat(@intCast(0x11 + i));
        const prepared = try prepare(&db, xid);
        try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(xid));
        try testing.expectEqual(prepared.available.k, try fx.cut(&db));
        try fx.follow(&db, &standby);
        try testing.expectEqual(before + @as(i64, @intCast(i)), try standbyRows(set.standby));
        {
            var reader = try Database.openWithOptions(set.standby, .{ .read_only = true });
            defer reader.deinit();
            try testing.expectError(error.ReplicationStandby, reader.beginPreparable(main_scope));
            try testing.expectError(error.ReplicationStandby, reader.preparedOutcome(xid));
            try testing.expectError(error.ReplicationStandby, reader.resolvePrepared(xid, decision));
        }
        // Refused over an outstanding prepare, which stays prepared.
        try testing.expectError(error.Misuse, db.remintHistory());
        try testing.expectError(error.Busy, db.disableReplication());
        try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(xid));

        const resolved = try db.resolvePrepared(xid, decision);
        try testing.expect(resolved.recorded);
        try testing.expectEqual(resolved.token.available.k, try fx.cut(&db));
        try fx.follow(&db, &standby);
        try testing.expectEqual(want, try rows(&db));
        try testing.expectEqual(want, try standbyRows(set.standby));
    }
    try db.remintHistory();
    try db.disableReplication();
}

// What an enable does to the prepare: `replicated_prepare_reenable_tests.zig`.
test "exposure: the Zig API enables replication over a prepare, which resolves in the new history" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var db = try Database.create(try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova"));
    defer db.deinit();
    try db.exec("create table t(x, y)");
    const xid: zova.PreparedXid = @splat(0x12);
    try testing.expectEqual(zova.PreparedToken.not_replicated, try prepare(&db, xid));
    try db.enableReplication(.{});
    try testing.expect((try db.replicationStatus(testing.allocator)).enabled);
    try testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(xid));
    try testing.expectEqual(@as(i64, 0), try rows(&db));
    const resolved = try db.resolvePrepared(xid, .commit);
    try testing.expectEqual(zova.PreparedOutcome.committed, resolved.outcome);
    try testing.expectEqual(resolved.token.available.k, try fx.cut(&db));
    try testing.expectEqual(@as(i64, 1), try rows(&db));
}

test "exposure: a refused enable or disable leaves the handle writing its tracked tables" {
    if (!cwal_set.available or !change_tracking.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    var db = try Database.create(path);
    defer db.deinit();
    try db.exec("create table tracked(id integer primary key, v)");
    try db.trackTable("tracked", .{ .keys = 1000, .bytes = 1 << 20 });
    for ([_]bool{ true, false }) |enable| {
        {
            var other = try fx.open(path);
            defer other.deinit();
            try testing.expectError(error.Busy, if (enable) db.enableReplication(.{}) else db.disableReplication());
        }
        try db.exec("insert into tracked(v) values (1)");
        if (enable) try db.enableReplication(.{}) else try db.disableReplication();
        try db.exec("insert into tracked(v) values (1)");
    }
}

test "exposure: the C ABI prepares and resolves on a replicated set and enables over a prepare; a standby refuses" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    {
        var db = try fx.open(set.main);
        defer db.deinit();
        _ = try db.exportBootstrap(set.bootstrap, null);
    }
    try replication.Standby.create(set.standby, set.bootstrap);
    const open = c_api.zova_database_open_with_options;
    const close = @import("c_api/database.zig").zova_database_close;
    const exec = @import("c_api/database.zig").zova_database_exec;
    var resolution: c_api.zova_prepared_resolution = .{};
    var outcome: u32 = undefined;
    var token: c_api.zova_replication_token = .{};
    var state: u32 = undefined;
    var covered: c_api.zova_replication_position = .{};
    var source: c_api.zova_replication_position = .{};

    var db: ?*c_api.zova_database = null;
    try testing.expectEqual(Status.OK, open(&.{ .path = set.main, .flags = 0, .busy_timeout_ms = 0, .out_db = &db, .out_error_message = null }));
    defer _ = close(db);
    const first: c_api.zova_prepared_xid = .{ .bytes = @splat(0x23) };
    try testing.expectEqual(Status.OK, c_api.zova_database_begin_preparable(&.{ .db = db, .writes = &main_member, .write_count = 1 }));
    try testing.expectEqual(Status.OK, exec(&.{ .db = db, .sql = "insert into t values (7, 'p')" }));
    try testing.expectEqual(Status.OK, c_api.zova_database_prepare_transaction(db, &first, &token, &state));
    try testing.expectEqual(c_api.ZOVA_PREPARED_TOKEN_AVAILABLE, state);
    try testing.expectEqual(Status.OK, c_api.zova_replication_token_position(&token, &covered));
    try testing.expectEqual(Status.OK, c_api.zova_database_history_position(db, &source));
    try testing.expectEqualStrings(&source.history_id, &covered.history_id);
    try testing.expectEqual(Status.OK, c_api.zova_database_resolve_prepared(db, &first, c_api.ZOVA_PREPARED_COMMIT, &resolution));
    try testing.expectEqual(c_api.ZOVA_PREPARED_OUTCOME_COMMITTED, resolution.outcome);
    try testing.expectEqual(c_api.ZOVA_PREPARED_TOKEN_AVAILABLE, resolution.token_state);

    var standby: ?*c_api.zova_database = null;
    try testing.expectEqual(Status.OK, open(&.{ .path = set.standby, .flags = 1, .busy_timeout_ms = 0, .out_db = &standby, .out_error_message = null }));
    defer _ = close(standby);
    try testing.expectEqual(Status.REPLICATION_STANDBY, c_api.zova_database_begin_preparable(&.{ .db = standby, .writes = &main_member, .write_count = 1 }));

    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var other: ?*c_api.zova_database = null;
    try testing.expectEqual(Status.OK, c_api.zova_database_create_with_options(&.{ .path = try testingDbPath(&buffer, tmp.sub_path[0..], "other.zova"), .page_size = 0, .out_db = &other, .out_error_message = null, .commit_protocol = c_api.ZOVA_COMMIT_PROTOCOL_CWAL }));
    defer _ = close(other);
    const xid: c_api.zova_prepared_xid = .{ .bytes = @splat(0x24) };
    try testing.expectEqual(Status.OK, exec(&.{ .db = other, .sql = "create table t(x)" }));
    try testing.expectEqual(Status.OK, c_api.zova_database_begin_preparable(&.{ .db = other, .writes = &main_member, .write_count = 1 }));
    try testing.expectEqual(Status.OK, exec(&.{ .db = other, .sql = "insert into t values (1)" }));
    try testing.expectEqual(Status.OK, c_api.zova_database_prepare_transaction(other, &xid, &token, &state));
    try testing.expectEqual(c_api.ZOVA_PREPARED_TOKEN_NOT_REPLICATED, state);
    try testing.expectEqual(c_api.zova_replication_token{}, token);
    try testing.expectEqual(Status.OK, c_api.zova_database_enable_replication(&.{ .db = other }));
    try testing.expectEqual(Status.OK, c_api.zova_database_prepared_outcome(other, &xid, &outcome));
    try testing.expectEqual(c_api.ZOVA_PREPARED_OUTCOME_PREPARED, outcome);
    try testing.expectEqual(Status.OK, c_api.zova_database_resolve_prepared(other, &xid, c_api.ZOVA_PREPARED_ABORT, &resolution));
    try testing.expectEqual(c_api.ZOVA_PREPARED_OUTCOME_ABORTED, resolution.outcome);
    try testing.expectEqual(c_api.ZOVA_PREPARED_TOKEN_AVAILABLE, resolution.token_state);
}
