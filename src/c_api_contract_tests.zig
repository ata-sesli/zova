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

test "index build options refuse ignored fields" {
    var set = try Set.create(plain);
    defer set.deinit();
    var build: ?*abi.zova_index_build = null;
    const refused = [_]abi.zova_index_build_options{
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

/// A struct that can grow, at the start of a guarded buffer.
fn Guarded(comptime T: type) type {
    return struct {
        const tail = 16;
        bytes: [@sizeOf(T) + tail]u8 align(16) = @splat(0xA5),

        fn at(self: *@This(), size: u32) *T {
            self.bytes = @splat(0xA5);
            const ptr: *T = @ptrCast(&self.bytes);
            ptr.struct_size = size;
            return ptr;
        }

        fn untouched(self: *const @This()) bool {
            return std.mem.allEqual(u8, self.bytes[4..], 0xA5);
        }

        fn tailUntouched(self: *const @This()) bool {
            return std.mem.allEqual(u8, self.bytes[@sizeOf(T)..], 0xA5);
        }
    };
}

fn refusedSizes(comptime T: type) [4]u32 {
    return .{ 0, @sizeOf(T) - 1, 4097, std.math.maxInt(u32) };
}

test "outputs with a refused struct_size are left alone" {
    var set = try Set.create(plain);
    defer set.deinit();
    try testing.expectEqual(status.OK, abi.zova_database_track_table(&.{ .db = set.db, .table = "t", .budgets = .{ .keys = 10, .bytes = 1 << 20 } }));
    var build: ?*abi.zova_index_build = null;
    try testing.expectEqual(status.OK, abi.zova_database_start_index_build(&.{ .db = set.db, .sql = "create index ix on t(v)", .out_build = &build }));
    defer _ = abi.zova_index_build_destroy(build);

    const Call = enum { replication_status, tracking_status, progress };
    inline for (.{
        .{ Call.replication_status, abi.zova_replication_status },
        .{ Call.tracking_status, abi.zova_tracking_status },
        .{ Call.progress, abi.zova_index_build_progress },
    }) |case| {
        const T = case[1];
        const run = struct {
            fn run(db: ?*zova_database, b: ?*abi.zova_index_build, out: *T) status {
                return switch (case[0]) {
                    .replication_status => abi.zova_database_replication_status(&.{ .db = db, .out_status = out }),
                    .tracking_status => abi.zova_database_tracking_status(&.{ .db = db, .table = "t", .out_status = out }),
                    .progress => abi.zova_index_build_get_progress(b, out),
                };
            }
        }.run;
        var buffer: Guarded(T) = .{};
        for (refusedSizes(T)) |size| {
            try testing.expectEqual(status.INVALID_ARGUMENT, run(set.db, build, buffer.at(size)));
            try testing.expect(buffer.untouched());
            try testing.expect(std.mem.indexOf(u8, set.message(), "struct_size of zova_") != null);
        }
        // The exact size and a later, larger struct.
        for ([_]u32{ @sizeOf(T), @sizeOf(T) + 8 }) |size| {
            const out = buffer.at(size);
            try testing.expectEqual(status.OK, run(set.db, build, out));
            try testing.expectEqual(size, out.struct_size);
            try testing.expect(buffer.tailUntouched());
            if (case[0] == .tracking_status) abi.zova_tracking_status_free(out);
            try testing.expect(buffer.tailUntouched());
        }
    }
}

test "a tracking status is safe to free whenever the caller sized or zeroed it" {
    var set = try Set.create(plain);
    defer set.deinit();
    abi.zova_tracking_status_free(null);
    var out = std.mem.zeroes(abi.zova_tracking_status);
    abi.zova_tracking_status_free(&out);

    // A refused size, then a failure after the size was accepted.
    try testing.expectEqual(status.INVALID_ARGUMENT, abi.zova_database_tracking_status(&.{ .db = set.db, .table = "t", .out_status = &out }));
    abi.zova_tracking_status_free(&out);
    out.struct_size = @sizeOf(abi.zova_tracking_status);
    try testing.expectEqual(status.TRACKING_NOT_TRACKED, abi.zova_database_tracking_status(&.{ .db = set.db, .table = "t", .out_status = &out }));
    try testing.expectEqual(abi.zova_tracking_status{}, out);
    abi.zova_tracking_status_free(&out);

    // Success: freed once, then empty. A table without consumers has a NULL
    // array.
    try testing.expectEqual(status.OK, abi.zova_database_track_table(&.{ .db = set.db, .table = "t", .budgets = .{ .keys = 10, .bytes = 1 << 20 } }));
    try testing.expectEqual(status.OK, abi.zova_database_tracking_status(&.{ .db = set.db, .table = "t", .out_status = &out }));
    try testing.expect(out.table != null and out.consumers == null and out.consumer_count == 0);
    for (0..2) |_| {
        abi.zova_tracking_status_free(&out);
        try testing.expectEqual(abi.zova_tracking_status{}, out);
    }
}

test "an empty index build list has a NULL array" {
    var set = try Set.create(plain);
    defer set.deinit();
    var list: abi.zova_index_build_list = .{};
    try testing.expectEqual(status.OK, abi.zova_database_list_index_builds(&.{ .db = set.db, .out_list = &list }));
    try testing.expectEqual(abi.zova_index_build_list{}, list);
    for (0..2) |_| abi.zova_index_build_list_free(&list);
}

test "option structs are checked before anything happens" {
    var set = try Set.create(plain);
    defer set.deinit();
    var build: ?*abi.zova_index_build = null;
    var buffer: Guarded(abi.zova_index_build_options) = .{};
    const start = struct {
        fn start(db: ?*zova_database, options: ?*const abi.zova_index_build_options, out: *?*abi.zova_index_build) status {
            return abi.zova_database_start_index_build(&.{ .db = db, .sql = "create index ix on t(v)", .options = options, .out_build = out });
        }
    }.start;
    for (refusedSizes(abi.zova_index_build_options)) |size| {
        try testing.expectEqual(status.INVALID_ARGUMENT, start(set.db, buffer.at(size), &build));
        try testing.expect(std.mem.indexOf(u8, set.message(), "struct_size of zova_index_build_options") != null);
    }
    // A later, larger struct: only zeros may follow the fields known here.
    const later = buffer.at(@sizeOf(abi.zova_index_build_options) + 8);
    @memset(buffer.bytes[4..][0 .. @sizeOf(abi.zova_index_build_options) + 4], 0);
    buffer.bytes[@sizeOf(abi.zova_index_build_options) + 7] = 1;
    try testing.expectEqual(status.INVALID_ARGUMENT, start(set.db, later, &build));
    try testing.expect(std.mem.indexOf(u8, set.message(), "zova_index_build_options sets a field") != null);
    try testing.expect(build == null);
    var list: abi.zova_index_build_list = .{};
    try testing.expectEqual(status.OK, abi.zova_database_list_index_builds(&.{ .db = set.db, .out_list = &list }));
    try testing.expectEqual(@as(usize, 0), list.len);
    buffer.bytes[@sizeOf(abi.zova_index_build_options) + 7] = 0;
    try testing.expectEqual(status.OK, start(set.db, later, &build));
    try testing.expectEqual(status.OK, abi.zova_index_build_destroy(build));
}

test "replication options: a refused struct changes nothing, NULL is the defaults" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.create(abi.ZOVA_COMMIT_PROTOCOL_CWAL);
    defer set.deinit();
    const Options = abi.zova_replication_options;
    var later: [2]Options = .{ .{ .struct_size = 2 * @sizeOf(Options) }, .{ .struct_size = 0, .policy = 1 } };
    const refused = [_]*const Options{
        &.{ .struct_size = 0 },
        &.{ .struct_size = @sizeOf(Options) - 1 },
        &.{ .struct_size = 4097 },
        &.{ .reserved0 = 1 },
        &.{ .policy = 4 },
        &later[0],
    };
    var repl: abi.zova_replication_status = .{};
    for (refused) |options| {
        try testing.expectEqual(status.INVALID_ARGUMENT, abi.zova_database_enable_replication(&.{ .db = set.db, .options = options }));
        try testing.expectEqual(status.OK, abi.zova_database_replication_status(&.{ .db = set.db, .out_status = &repl }));
        try testing.expectEqual(@as(u8, 0), repl.enabled);
    }
    try testing.expectEqual(status.OK, abi.zova_database_enable_replication(&.{ .db = set.db }));
    for (refused) |options|
        try testing.expectEqual(status.INVALID_ARGUMENT, abi.zova_database_set_replication_options(&.{ .db = set.db, .options = options }));
    later[1].policy = 0;
    for ([_]?*const Options{ null, &.{}, &later[0] }) |options|
        try testing.expectEqual(status.OK, abi.zova_database_set_replication_options(&.{ .db = set.db, .options = options }));
}

test "a refused struct_size leaves a prepared transaction in doubt" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.create(abi.ZOVA_COMMIT_PROTOCOL_CWAL);
    defer set.deinit();
    const main_member = [_]abi.zova_prepared_member{.{ .member = abi.ZOVA_PROGRESS_MEMBER_MAIN }};
    const xid: abi.zova_prepared_xid = .{ .bytes = @splat(7) };
    try testing.expectEqual(status.OK, abi.zova_database_begin_preparable(&.{ .db = set.db, .writes = &main_member, .write_count = 1 }));
    try testing.expectEqual(status.OK, exec(&.{ .db = set.db, .sql = "insert into t(v) values(1)" }));
    try testing.expectEqual(status.OK, abi.zova_database_prepare_transaction(set.db, &xid, null, null));

    var buffer: Guarded(abi.zova_prepared_resolution) = .{};
    var outcome: u32 = 99;
    for (refusedSizes(abi.zova_prepared_resolution)) |size| {
        for ([_]u32{ abi.ZOVA_PREPARED_COMMIT, abi.ZOVA_PREPARED_ABORT }) |decision| {
            try testing.expectEqual(status.INVALID_ARGUMENT, abi.zova_database_resolve_prepared(set.db, &xid, decision, buffer.at(size)));
            try testing.expect(buffer.untouched());
            try testing.expect(std.mem.indexOf(u8, set.message(), "struct_size of zova_prepared_resolution") != null);
            try testing.expectEqual(status.OK, abi.zova_database_prepared_outcome(set.db, &xid, &outcome));
            try testing.expectEqual(abi.ZOVA_PREPARED_OUTCOME_PREPARED, outcome);
        }
    }
    const later = buffer.at(@sizeOf(abi.zova_prepared_resolution) + 8);
    try testing.expectEqual(status.OK, abi.zova_database_resolve_prepared(set.db, &xid, abi.ZOVA_PREPARED_COMMIT, later));
    try testing.expectEqual(abi.ZOVA_PREPARED_OUTCOME_COMMITTED, later.outcome);
    try testing.expectEqual(@as(u8, 1), later.recorded);
    try testing.expectEqual(abi.ZOVA_PREPARED_TOKEN_NOT_REPLICATED, later.token_state);
    try testing.expectEqual(abi.zova_replication_token{}, later.token);
    try testing.expect(buffer.tailUntouched());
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
    try testing.expectEqual(unsupported, abi.zova_database_prepare_transaction(set.db, &xid, null, null));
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

test "a fresh build cannot start inside a preparable transaction" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.create(cwal);
    defer set.deinit();
    const main_member = [_]abi.zova_prepared_member{.{ .member = abi.ZOVA_PROGRESS_MEMBER_MAIN }};
    const xid: abi.zova_prepared_xid = .{ .bytes = @splat(9) };
    const request: abi.zova_database_begin_preparable_request = .{ .db = set.db, .writes = &main_member, .write_count = 1 };
    const rollback = @import("c_api/database.zig").zova_database_rollback;
    var build: ?*abi.zova_fresh_build = null;

    // Refused, also after a savepoint released inside it, and the
    // transaction is still there to prepare.
    const transactions = @import("c_api/database.zig");
    try testing.expectEqual(status.OK, abi.zova_database_begin_preparable(&request));
    try testing.expectEqual(status.OK, transactions.zova_database_savepoint(&.{ .db = set.db, .name = "inner" }));
    try testing.expectEqual(status.OK, exec(&.{ .db = set.db, .sql = "insert into t(v) values(1)" }));
    try testing.expectEqual(status.OK, transactions.zova_database_release_savepoint(&.{ .db = set.db, .name = "inner" }));
    try testing.expectEqual(status.INVALID_ARGUMENT, abi.zova_fresh_build_begin(&.{ .db = set.db, .out_build = &build }));
    try testing.expectEqual(@as(?*abi.zova_fresh_build, null), build);
    try testing.expect(std.mem.indexOf(u8, set.message(), "preparable transaction") != null);
    try testing.expectEqual(status.OK, abi.zova_database_prepare_transaction(set.db, &xid, null, null));
    try testing.expectEqual(status.OK, abi.zova_database_resolve_prepared(set.db, &xid, abi.ZOVA_PREPARED_COMMIT, null));

    // An ordinary transaction after a preparable one takes a fresh build,
    // however the preparable one ended, SQL text included.
    const Ending = enum { prepared, rolled_back, sql_rollback };
    for ([_]Ending{ .prepared, .rolled_back, .sql_rollback }) |ending| for ([_][:0]const u8{ "begin", "begin immediate", "savepoint s" }) |begin| {
        errdefer std.debug.print("after {s}, {s}\n", .{ @tagName(ending), begin });
        if (ending != .prepared) {
            try testing.expectEqual(status.OK, abi.zova_database_begin_preparable(&request));
            try testing.expectEqual(status.OK, exec(&.{ .db = set.db, .sql = "insert into t(v) values(2)" }));
        }
        switch (ending) {
            .prepared => {},
            .rolled_back => try testing.expectEqual(status.OK, rollback(&.{ .db = set.db })),
            .sql_rollback => try testing.expectEqual(status.OK, exec(&.{ .db = set.db, .sql = "rollback" })),
        }
        try testing.expectEqual(status.OK, exec(&.{ .db = set.db, .sql = begin }));
        try testing.expectEqual(status.OK, abi.zova_fresh_build_begin(&.{ .db = set.db, .out_build = &build }));
        try testing.expectEqual(status.OK, abi.zova_fresh_build_abort(build));
        abi.zova_fresh_build_destroy(build);
        build = null;
        try testing.expectEqual(status.OK, exec(&.{ .db = set.db, .sql = "rollback" }));
    };
}

test "a damaged or missing prepare file is named, with no advice to salvage" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.create(cwal);
    defer set.deinit();
    const main_member = [_]abi.zova_prepared_member{.{ .member = abi.ZOVA_PROGRESS_MEMBER_MAIN }};
    const xid: abi.zova_prepared_xid = .{ .bytes = @splat(0x5a) };
    try testing.expectEqual(status.OK, abi.zova_database_begin_preparable(&.{ .db = set.db, .writes = &main_member, .write_count = 1 }));
    try testing.expectEqual(status.OK, exec(&.{ .db = set.db, .sql = "insert into t(v) values(1)" }));
    try testing.expectEqual(status.OK, abi.zova_database_prepare_transaction(set.db, &xid, null, null));

    const name = std.fmt.bytesToHex(xid.bytes, .lower) ++ ".zprep";
    const file = try std.fmt.allocPrint(testing.allocator, "{s}-prep/{s}", .{ set.path, name });
    defer testing.allocator.free(file);
    const aside = try std.fmt.allocPrint(testing.allocator, "{s}.aside", .{set.path});
    defer testing.allocator.free(aside);
    const io = testing.io;
    const cwd = std.Io.Dir.cwd();
    const Named = struct {
        fn expect(text: []const u8, path: []const u8, problem: []const u8) !void {
            var buffer: [4096]u8 = undefined;
            const message = buffer[0..text.len];
            // The full path has Windows separators there; `path` has `/`.
            @memcpy(message, text);
            if (@import("builtin").os.tag == .windows) std.mem.replaceScalar(u8, message, '\\', '/');
            errdefer std.debug.print("{s}\n", .{message});
            for ([_][]const u8{ path, problem, "restore the file", "do not salvage" }) |part|
                try testing.expect(std.mem.indexOf(u8, message, part) != null);
            try testing.expect(std.mem.indexOf(u8, message, "run zova salvage") == null);
        }
    };
    const decisions = [_]u32{ abi.ZOVA_PREPARED_COMMIT, abi.ZOVA_PREPARED_ABORT };

    try cwd.rename(file, cwd, aside, io);
    for (decisions) |decision| {
        try testing.expectEqual(status.COMMIT_SET_NEEDS_REPAIR, abi.zova_database_resolve_prepared(set.db, &xid, decision, null));
        try Named.expect(set.message(), file, "is missing");
    }
    try cwd.rename(aside, cwd, file, io);

    try flipByte(file, 300);
    for (decisions) |decision| {
        try testing.expectEqual(status.COMMIT_SET_NEEDS_REPAIR, abi.zova_database_resolve_prepared(set.db, &xid, decision, null));
        try Named.expect(set.message(), file, "is damaged");
    }
    // Both kinds of open refuse it too.
    try testing.expectEqual(status.OK, close(set.db));
    set.db = null;
    for ([_]u32{ 0, @import("c_api/types.zig").ZOVA_OPEN_READ_ONLY }) |flags| {
        var message: abi.zova_message = .{ .data = null, .len = 0 };
        defer abi.zova_message_free(&message);
        try testing.expectEqual(status.COMMIT_SET_NEEDS_REPAIR, abi.zova_database_open_with_options(&.{ .path = set.path, .flags = flags, .busy_timeout_ms = 0, .out_db = &set.db, .out_error_message = &message }));
        try Named.expect(message.data.?[0..message.len], file, "is damaged");
    }

    // With the file restored, the transaction resolves.
    try flipByte(file, 300);
    try testing.expectEqual(status.OK, abi.zova_database_open(&.{ .path = set.path, .out_db = &set.db, .out_error_message = null }));
    try testing.expectEqual(status.OK, abi.zova_database_resolve_prepared(set.db, &xid, abi.ZOVA_PREPARED_COMMIT, null));
}

fn flipByte(path: []const u8, offset: u64) !void {
    const io = testing.io;
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    var byte: [1]u8 = undefined;
    _ = try file.readPositionalAll(io, &byte, offset);
    byte[0] ^= 1;
    try file.writePositionalAll(io, &byte, offset);
}

test "a call refused at the handle lock names its own reason" {
    const types = @import("c_api/types.zig");
    const member = types.ZOVA_PROGRESS_MEMBER_VECTOR_STORE;
    var set = try Set.create(plain);
    defer set.deinit();
    const store_path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/vectors.zova", .{set.tmp.sub_path[0..]}, 0);
    defer testing.allocator.free(store_path);
    try testing.expectEqual(status.OK, abi.zova_database_create_store(&.{ .member = member, .path = store_path, .out_error_message = null }));
    try testing.expectEqual(status.OK, abi.zova_database_bind_store(&.{ .db = set.db, .member = member, .path = store_path, .name = "images" }));
    var view: ?*zova_database = null;
    try testing.expectEqual(status.OK, abi.zova_database_store_view(set.db, member, "images", &view));
    defer abi.zova_database_store_view_free(view);
    const graph_create = @import("c_api/graphs.zig").zova_graph_create;
    const Stale = struct {
        fn leave(db: ?*zova_database) !void {
            try testing.expect(exec(&.{ .db = db, .sql = "select * from no_such_table" }) != .OK);
        }
    };

    // Calls the view does not accept: another kind's, and main's.
    const View = enum { graph, sql, fresh_build };
    for ([_]View{ .graph, .sql, .fresh_build }) |call| {
        var refused: ?*abi.zova_fresh_build = null;
        try Stale.leave(set.db);
        try testing.expectEqual(status.MISUSE, switch (call) {
            .graph => graph_create(&.{ .db = view, .name = "g" }),
            .sql => exec(&.{ .db = view, .sql = "select 1" }),
            .fresh_build => abi.zova_fresh_build_begin(&.{ .db = view, .out_build = &refused }),
        });
        try testing.expectEqual(@as(?*abi.zova_fresh_build, null), refused);
        for ([_]?*zova_database{ set.db, view }) |db|
            try testing.expect(std.mem.indexOf(u8, std.mem.span(lastError(db)), "store view") != null);
    }

    // Nor can a view be closed, or released to its handle's pool.
    try Stale.leave(set.db);
    try testing.expectEqual(status.MISUSE, close(view));
    try testing.expect(std.mem.indexOf(u8, set.message(), "store view") != null);
    {
        const pools = @import("c_api/pool.zig");
        var pool: ?*types.zova_pool = null;
        var request = std.mem.zeroes(types.zova_pool_open_request);
        request.path = set.path;
        request.reader_count = 1;
        request.out_pool = &pool;
        try testing.expectEqual(status.OK, pools.zova_pool_open(&request));
        defer _ = pools.zova_pool_close(pool);
        var reader: ?*zova_database = null;
        try testing.expectEqual(status.OK, pools.zova_pool_acquire_reader(&.{ .pool = pool, .timeout_ms = 0, .out_db = &reader }));
        var pooled: ?*zova_database = null;
        try testing.expectEqual(status.OK, abi.zova_database_store_view(reader, member, "images", &pooled));
        defer abi.zova_database_store_view_free(pooled);
        try Stale.leave(reader);
        try testing.expectEqual(status.MISUSE, pools.zova_pool_release(&.{ .pool = pool, .db = pooled }));
        try testing.expect(std.mem.indexOf(u8, std.mem.span(lastError(reader)), "store view") != null);
        try testing.expectEqual(status.OK, pools.zova_pool_release(&.{ .pool = pool, .db = reader }));

        // A view outlives its handle, whether a database or a pool closed it.
        var other: ?*zova_database = null;
        try testing.expectEqual(status.OK, abi.zova_database_open(&.{ .path = set.path, .out_db = &other, .out_error_message = null }));
        var detached: ?*zova_database = null;
        try testing.expectEqual(status.OK, abi.zova_database_store_view(other, member, "images", &detached));
        defer abi.zova_database_store_view_free(detached);
        try testing.expectEqual(status.MISUSE, pools.zova_pool_release(&.{ .pool = pool, .db = detached }));
        try testing.expectEqual(status.OK, close(other));
        try testing.expectEqual(status.BOUND_STORE_NOT_FOUND, close(detached));
        try testing.expectEqual(status.BOUND_STORE_NOT_FOUND, pools.zova_pool_release(&.{ .pool = pool, .db = detached }));
        try testing.expectEqual(status.OK, pools.zova_pool_close(pool));
        pool = null;
        try testing.expectEqual(status.BOUND_STORE_NOT_FOUND, close(pooled));
    }

    // Ordinary calls while a fresh build is active, through the handle and
    // through a view of the right kind. The message is readable meanwhile.
    var build: ?*abi.zova_fresh_build = null;
    var exists: u8 = 0;
    try testing.expectEqual(status.OK, abi.zova_fresh_build_begin(&.{ .db = set.db, .out_build = &build }));
    defer abi.zova_fresh_build_destroy(build);
    const vector_exists = @import("c_api/vectors.zig").zova_vector_exists;
    try testing.expectEqualStrings("", set.message());
    try testing.expectEqual(status.INVALID_ARGUMENT, exec(&.{ .db = set.db, .sql = "select 1" }));
    try testing.expect(std.mem.indexOf(u8, set.message(), "fresh build") != null);
    try testing.expectEqual(status.MISUSE, vector_exists(&.{ .db = view, .collection_name = "c", .vector_id = "v", .out_exists = &exists }));
    try testing.expect(std.mem.indexOf(u8, set.message(), "fresh build") != null);
    try testing.expectEqual(status.OK, abi.zova_fresh_build_abort(build));
    try testing.expectEqual(status.OK, exec(&.{ .db = set.db, .sql = "select 1" }));
    try testing.expectEqualStrings("", set.message());
}
