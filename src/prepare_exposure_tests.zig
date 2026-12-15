//! Negative exposure (#416): a build with production options refuses to
//! prepare on a replication-enabled set and on a standby, and to enable
//! replication over an outstanding prepare, through the Zig API and the C
//! ABI. build.zig's `test-prepare-exposure` runs it with every environment
//! name the bypass or a test hook could have had. One binding is checked in
//! bindings/rust/zova/tests/prepared.rs.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const replication = @import("replication.zig");
const fx = @import("replication_export_tests.zig");
const c_api = @import("c_api_internal.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

const Database = zova.Database;
const Status = c_api.zova_status;
const main_scope: zova.PreparableScope = .{ .writes = &.{.main} };
const main_member = [_]c_api.zova_prepared_member{.{ .member = c_api.ZOVA_PROGRESS_MEMBER_MAIN }};

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

/// The environment is the one build.zig sets, and the build is a
/// production one.
fn expectCandidates() !void {
    try testing.expectEqualStrings("prep-replicated-ok", std.mem.span(getenv("CWAL_MUTATE").?));
    for ([_][*:0]const u8{ "REPLICATED_PREPARES_BYPASS", "CWAL_REPLICATED_PREPARES_BYPASS", "ZOVA_REPLICATED_PREPARES_BYPASS" }) |name| {
        try testing.expectEqualStrings("1", std.mem.span(getenv(name).?));
    }
    try testing.expect(cwal_set.refusesReplicatedPrepares());
}

test "exposure: the Zig API refuses prepares on a replicated set and a standby, and an enable over one" {
    if (!cwal_set.available) return error.SkipZigTest;
    try expectCandidates();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: fx.Set = .{};
    try set.create(tmp.sub_path[0..]);
    var db = try fx.open(set.main);
    defer db.deinit();
    try testing.expectError(error.PrepareReplicated, db.beginPreparable(main_scope));
    // The second check, for a transaction begun as preparable.
    try db.begin();
    try db.exec("insert into t values (1, 'x')");
    db.preparable = true;
    try testing.expectError(error.PrepareReplicated, db.prepareTransaction(@splat(0x21)));
    try testing.expectEqual(zova.PreparedOutcome.unknown, try db.preparedOutcome(@splat(0x21)));

    _ = try db.exportBootstrap(set.bootstrap, null);
    try replication.Standby.create(set.standby, set.bootstrap);
    var reader = try Database.openWithOptions(set.standby, .{ .read_only = true });
    defer reader.deinit();
    try testing.expectError(error.ReplicationStandby, reader.beginPreparable(main_scope));

    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var other = try Database.create(try testingDbPath(&buffer, tmp.sub_path[0..], "other.zova"));
    defer other.deinit();
    try other.exec("create table t(x)");
    const xid: zova.PreparedXid = @splat(0x22);
    try other.beginPreparable(main_scope);
    try other.exec("insert into t values (1)");
    _ = try other.prepareTransaction(xid);
    try testing.expectError(error.Misuse, other.enableReplication(.{}));
    _ = try other.resolvePrepared(xid, .abort);
    try other.enableReplication(.{});
}

test "exposure: the C ABI refuses prepares on a replicated set and a standby, and an enable over one" {
    if (!cwal_set.available) return error.SkipZigTest;
    try expectCandidates();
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

    var db: ?*c_api.zova_database = null;
    try testing.expectEqual(Status.OK, open(&.{ .path = set.main, .flags = 0, .busy_timeout_ms = 0, .out_db = &db, .out_error_message = null }));
    defer _ = close(db);
    try testing.expectEqual(Status.PREPARE_REPLICATED, c_api.zova_database_begin_preparable(&.{ .db = db, .writes = &main_member, .write_count = 1 }));

    var standby: ?*c_api.zova_database = null;
    try testing.expectEqual(Status.OK, open(&.{ .path = set.standby, .flags = 1, .busy_timeout_ms = 0, .out_db = &standby, .out_error_message = null }));
    defer _ = close(standby);
    try testing.expectEqual(Status.REPLICATION_STANDBY, c_api.zova_database_begin_preparable(&.{ .db = standby, .writes = &main_member, .write_count = 1 }));

    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var other: ?*c_api.zova_database = null;
    try testing.expectEqual(Status.OK, c_api.zova_database_create_with_options(&.{ .path = try testingDbPath(&buffer, tmp.sub_path[0..], "other.zova"), .page_size = 0, .out_db = &other, .out_error_message = null, .commit_protocol = c_api.ZOVA_COMMIT_PROTOCOL_CWAL }));
    defer _ = close(other);
    const xid: c_api.zova_prepared_xid = .{ .bytes = @splat(0x23) };
    try testing.expectEqual(Status.OK, exec(&.{ .db = other, .sql = "create table t(x)" }));
    try testing.expectEqual(Status.OK, c_api.zova_database_begin_preparable(&.{ .db = other, .writes = &main_member, .write_count = 1 }));
    try testing.expectEqual(Status.OK, exec(&.{ .db = other, .sql = "insert into t values (1)" }));
    try testing.expectEqual(Status.OK, c_api.zova_database_prepare_transaction(other, &xid, null, null));
    try testing.expectEqual(Status.MISUSE, c_api.zova_database_enable_replication(&.{ .db = other }));
    try testing.expectEqual(Status.OK, c_api.zova_database_resolve_prepared(other, &xid, c_api.ZOVA_PREPARED_ABORT, null));
    try testing.expectEqual(Status.OK, c_api.zova_database_enable_replication(&.{ .db = other }));
}
