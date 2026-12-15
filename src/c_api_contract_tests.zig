//! Rules that hold across the C ABI's calls (#418's M-ABI review): a
//! diagnostic describes the failure of its own call, outputs are reset on
//! failure, reserved and dependent request fields are checked, and calls
//! that need CWAL name the missing support on builds without it.

const std = @import("std");
const abi = @import("c_api_internal.zig");
const cwal_set = @import("database/cwal_set.zig");

const testing = std.testing;
const zova_database = abi.zova_database;
const status = @import("c_api/types.zig").zova_status;
const replication = @import("c_api/replication.zig");
const exec = @import("c_api/database.zig").zova_database_exec;
const backup = @import("c_api/database.zig").zova_database_backup;
const close = @import("c_api/database.zig").zova_database_close;
const lastError = @import("c_api/errors.zig").zova_database_last_error_message;

const Set = struct {
    tmp: std.testing.TmpDir,
    path: [:0]u8,
    db: ?*zova_database = null,

    fn create(protocol: u32) !Set {
        var self: Set = .{ .tmp = testing.tmpDir(.{}), .path = undefined };
        errdefer self.tmp.cleanup();
        self.path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/set.zova", .{self.tmp.sub_path[0..]}, 0);
        errdefer testing.allocator.free(self.path);
        try testing.expectEqual(status.OK, abi.zova_database_create_with_options(&.{ .path = self.path, .page_size = 0, .out_db = &self.db, .out_error_message = null, .commit_protocol = protocol }));
        try testing.expectEqual(status.OK, exec(&.{ .db = self.db, .sql = "create table t(id integer primary key, v integer)" }));
        return self;
    }

    fn deinit(self: *Set) void {
        _ = close(self.db);
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn message(self: *Set) []const u8 {
        return std.mem.span(lastError(self.db));
    }
};

const plain = @import("c_api/types.zig").ZOVA_COMMIT_PROTOCOL_PLAIN_WAL;
const cwal = @import("c_api/types.zig").ZOVA_COMMIT_PROTOCOL_CWAL;

test "a Zova refusal does not carry SQLite's text from an earlier call" {
    var set = try Set.create(plain);
    defer set.deinit();
    const refused: abi.zova_database_backup_request = .{ .db = set.db, .destination_path = "unused.zova", .flags = 1 << 31 };

    try testing.expectEqual(status.SQLITE_ERROR, exec(&.{ .db = set.db, .sql = "select bogus from t" }));
    try testing.expectEqualStrings("no such column: bogus", set.message());
    try testing.expectEqual(status.INVALID_ARGUMENT, backup(&refused));
    try testing.expectEqualStrings("InvalidArgument", set.message());

    // Nor SQLite's text for a statement that returned a row or finished.
    try testing.expectEqual(status.OK, exec(&.{ .db = set.db, .sql = "insert into t values (1, 1)" }));
    try testing.expectEqual(status.INVALID_ARGUMENT, backup(&refused));
    try testing.expectEqualStrings("InvalidArgument", set.message());
    var statement: ?*abi.zova_statement = null;
    const statements = @import("c_api/statements.zig");
    try testing.expectEqual(status.OK, statements.zova_database_prepare(&.{ .db = set.db, .sql = "select id from t", .out_statement = &statement }));
    var step: abi.zova_step_result = undefined;
    try testing.expectEqual(status.OK, statements.zova_statement_step(&.{ .statement = statement, .out_result = &step }));
    try testing.expectEqual(status.INVALID_ARGUMENT, backup(&refused));
    try testing.expectEqualStrings("InvalidArgument", set.message());
    try testing.expectEqual(status.OK, statements.zova_statement_finalize(statement));

    // SQLite's own failure still does.
    try testing.expectEqual(status.CONSTRAINT, exec(&.{ .db = set.db, .sql = "insert into t values (1, 2)" }));
    try testing.expectEqualStrings("UNIQUE constraint failed: t.id", set.message());
}

test "a call refused inside a transaction names the reason and keeps the transaction" {
    for ([_]u32{ plain, cwal }) |protocol| {
        if (protocol == cwal and !cwal_set.available) continue;
        var set = try Set.create(protocol);
        defer set.deinit();
        try testing.expectEqual(status.OK, exec(&.{ .db = set.db, .sql = "begin; insert into t values (1, 1)" }));
        var build: ?*abi.zova_index_build = null;
        const calls = [_]status{
            abi.zova_database_track_table(&.{ .db = set.db, .table = "t", .budgets = .{ .keys = 10, .bytes = 1000 } }),
            abi.zova_database_start_index_build(&.{ .db = set.db, .sql = "create index ix on t(v)", .out_build = &build }),
            @import("c_api/database.zig").zova_database_vacuum(&.{ .db = set.db }),
        };
        for (calls) |result| try testing.expectEqual(status.OBJECT_TRANSACTION_ACTIVE, result);
        try testing.expect(std.mem.indexOf(u8, set.message(), "inside an open transaction") != null);
        // A plain nested begin stays SQLite's own error.
        try testing.expectEqual(status.SQLITE_ERROR, exec(&.{ .db = set.db, .sql = "begin" }));
        try testing.expectEqualStrings("cannot start a transaction within a transaction", set.message());
        try testing.expectEqual(status.OK, exec(&.{ .db = set.db, .sql = "commit" }));
        try testing.expectEqual(status.CONSTRAINT, exec(&.{ .db = set.db, .sql = "insert into t values (1, 2)" }));
    }
}

test "outputs are reset when a call fails" {
    var set = try Set.create(plain);
    defer set.deinit();
    const stale: abi.zova_replication_position = .{ .history_id = @splat('f'), .k = 9 };
    var position = stale;
    var token: abi.zova_replication_token = .{ .bytes = @splat(0xff) };
    var revision: i64 = 9;

    // Plain WAL has no replication history.
    try testing.expect(abi.zova_database_history_position(set.db, &position) != .OK);
    try testing.expectEqual(abi.zova_replication_position{}, position);
    position = stale;
    try testing.expect(abi.zova_database_export_bootstrap(&.{ .db = set.db, .dest_dir = "unused", .out_position = &position }) != .OK);
    try testing.expectEqual(abi.zova_replication_position{}, position);
    try testing.expect(abi.zova_database_commit_token(set.db, &token) != .OK);
    try testing.expectEqual(abi.zova_replication_token{}, token);
    position = stale;
    try testing.expectEqual(status.INVALID_ARGUMENT, abi.zova_replication_token_position(&token, &position));
    try testing.expectEqual(abi.zova_replication_position{}, position);
    try testing.expectEqual(status.TRACKING_NOT_TRACKED, abi.zova_database_register_tracking_consumer(&.{ .db = set.db, .table = "t", .consumer = "c", .out_revision = &revision }));
    try testing.expectEqual(@as(i64, 0), revision);
}

test "index build options refuse reserved and ignored fields" {
    var set = try Set.create(plain);
    defer set.deinit();
    var build: ?*abi.zova_index_build = null;
    const refused = [_]abi.zova_index_build_options{
        .{ .reserved0 = 77 },
        // Without keys the default budgets apply, all of them.
        .{ .budgets = .{ .bytes = 5 } },
        .{ .budgets = .{ .retained_multiplier = 3 } },
        .{ .budgets = .{ .reclaimable_multiplier = 3 } },
    };
    for (refused) |options| {
        try testing.expectEqual(status.INVALID_ARGUMENT, abi.zova_database_start_index_build(&.{ .db = set.db, .sql = "create index ix on t(v)", .options = &options, .out_build = &build }));
        try testing.expect(build == null);
    }
    try testing.expectEqual(status.OK, abi.zova_database_start_index_build(&.{ .db = set.db, .sql = "create index ix on t(v)", .options = &.{ .budgets = .{ .keys = 100, .bytes = 100_000 } }, .out_build = &build }));
    try testing.expectEqual(status.OK, abi.zova_index_build_destroy(build));
}

/// What `zova_producer_run` returned when it started while the producer closed.
var raced: ?status = null;

fn runWhileClosing(producer: *abi.zova_producer) void {
    // Stopped, a run that is let through returns at once.
    _ = abi.zova_producer_stop(producer);
    raced = abi.zova_producer_run(&.{ .producer = producer });
}

test "a closing producer refuses a run that starts at the same moment" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.create(cwal);
    defer set.deinit();
    try testing.expectEqual(status.OK, abi.zova_database_enable_replication(&.{ .db = set.db }));
    var producer: ?*abi.zova_producer = null;
    try testing.expectEqual(status.OK, abi.zova_producer_open(&.{ .path = set.path, .out_producer = &producer }));
    replication.closing_hook = runWhileClosing;
    defer replication.closing_hook = null;
    try testing.expectEqual(status.OK, abi.zova_producer_close(producer));
    try testing.expectEqual(status.MISUSE, raced.?);
}

test "calls that need CWAL say so on a build without it" {
    if (cwal_set.available) return error.SkipZigTest;
    const unsupported = status.UNSUPPORTED_ZOVA_VERSION;
    var set = try Set.create(plain);
    defer set.deinit();
    const xid: abi.zova_prepared_xid = .{ .bytes = @splat(1) };
    const main_member = [_]abi.zova_prepared_member{.{ .member = abi.ZOVA_PROGRESS_MEMBER_MAIN }};
    var outcome: u32 = 0;
    var count: usize = 0;
    try testing.expectEqual(unsupported, abi.zova_database_begin_preparable(&.{ .db = set.db, .writes = &main_member, .write_count = 1 }));
    try testing.expectEqual(unsupported, abi.zova_database_prepare_transaction(set.db, &xid));
    try testing.expectEqual(unsupported, abi.zova_database_resolve_prepared(set.db, &xid, abi.ZOVA_PREPARED_COMMIT, null));
    try testing.expectEqual(unsupported, abi.zova_database_prepared_outcome(set.db, &xid, &outcome));
    try testing.expectEqual(unsupported, abi.zova_database_forget_prepared(set.db, &xid, null));
    try testing.expectEqual(unsupported, abi.zova_database_prepared_list(set.db, null, 0, &count));

    var position: abi.zova_replication_position = .{};
    var token: abi.zova_replication_token = .{};
    var envelope: abi.zova_buffer = undefined;
    try testing.expectEqual(unsupported, abi.zova_database_history_position(set.db, &position));
    try testing.expectEqual(unsupported, abi.zova_database_commit_token(set.db, &token));
    try testing.expectEqual(unsupported, abi.zova_database_read_envelope(&.{ .db = set.db, .history_id = @splat('0'), .k = 1, .out_buffer = &envelope }));
    try testing.expectEqual(unsupported, abi.zova_database_export_bootstrap(&.{ .db = set.db, .dest_dir = "unused", .out_position = &position }));
    try testing.expectEqual(unsupported, abi.zova_database_acknowledge_standby(&.{ .db = set.db, .standby_name = "s" }));
    try testing.expectEqual(unsupported, abi.zova_database_forget_standby(set.db, "s"));
    try testing.expectEqual(unsupported, abi.zova_database_enable_replication(&.{ .db = set.db }));
    try testing.expectEqual(unsupported, abi.zova_database_disable_replication(set.db));
    try testing.expectEqual(unsupported, abi.zova_database_remint_history(set.db));
}
