//! Online index builds' public surface on `zova.Database` (#419): the
//! build handle's lifecycle, resume and cancel, unique refusals and their
//! violation, durable status and list, refusals before any write, and
//! error mapping. The engine's own tests are `online_index_tests.zig`.

const std = @import("std");
const zova = @import("zova.zig");
const online = @import("online_index.zig");
const c = @import("sqlite.zig").c;
const index_build_api = @import("database/index_build.zig");
const test_support = @import("zova_test_support.zig");

const testing = std.testing;
const Database = zova.Database;
const IndexBuild = Database.IndexBuild;

fn int(db: *Database, sql: [:0]const u8) !i64 {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

/// `t(id, v)` with `rows` rows, v = id % `distinct`.
fn table(db: *Database, rows: u32, distinct: u32) !void {
    try db.exec("create table t(id integer primary key, v integer)");
    var buf: [160]u8 = undefined;
    const sql = try std.fmt.bufPrintSentinel(&buf, "with recursive s(i) as (select 1 union all select i + 1 from s where i < {d}) insert into t select i, i % {d} from s", .{ rows, distinct }, 0);
    try db.exec(sql);
}

fn memory(rows: u32, distinct: u32) !Database {
    var db = try Database.createMemory();
    errdefer db.deinit();
    try table(&db, rows, distinct);
    return db;
}

fn start(db: *Database, sql: []const u8) !*IndexBuild {
    return (try db.startIndexBuild(testing.allocator, sql, .{}, null)).?;
}

fn status(db: *Database, name: []const u8) !?Database.IndexBuildStatus {
    return db.indexBuildStatus(testing.allocator, name);
}

fn expectState(db: *Database, name: []const u8, state: Database.IndexBuildState) !void {
    var st = (try status(db, name)) orelse return error.TestExpectedStatus;
    defer st.deinit(testing.allocator);
    try testing.expectEqual(state, st.state);
}

/// Step until the build's progress reaches `phase`; false if it finished
/// first.
fn stepTo(build: *IndexBuild, phase: Database.IndexBuildProgress.Phase) !bool {
    while (build.progress().phase != phase) {
        if (try build.step()) return build.progress().phase == phase;
    }
    return true;
}

fn indexCount(db: *Database, name: []const u8) !i64 {
    var stmt = try db.prepare("select count(*) from sqlite_schema where type = 'index' and name = ?1");
    defer stmt.deinit();
    try stmt.bindText(1, name);
    _ = try stmt.step();
    return stmt.columnInt64(0);
}

test "a build steps to a declared index and leaves no state" {
    var db = try memory(10_000, 97);
    defer db.deinit();
    const build = try start(&db, "create index ix on t(v)");
    defer build.deinit();
    try testing.expectEqual(Database.IndexBuildProgress.Phase.building, build.progress().phase);
    try testing.expect(!try build.step());
    const p = build.progress();
    try testing.expectEqual(@as(u64, 10_000), p.run_total);
    try testing.expect(p.run_done > 0 and p.run_done < p.run_total);
    try testing.expectEqual(@as(u64, 1), p.batches);
    try expectState(&db, "ix", .incomplete);
    try build.run();
    try testing.expectEqual(Database.IndexBuildProgress.Phase.done, build.progress().phase);
    try testing.expect(try build.step());
    try testing.expect((try status(&db, "ix")) == null);
    try testing.expectEqual(@as(i64, 1), try indexCount(&db, "ix"));
    try testing.expectEqual(@as(i64, 10_000), try int(&db, "select count(*) from t indexed by ix where v >= 0"));
    try testing.expectEqual(@as(usize, 0), (try db.listIndexBuilds(testing.allocator)).len);
}

test "IF NOT EXISTS returns no build; an existing name is IndexExists" {
    var db = try memory(10, 3);
    defer db.deinit();
    try db.exec("create index ix on t(v)");
    try testing.expect((try db.startIndexBuild(testing.allocator, "create index if not exists ix on t(id, v)", .{}, null)) == null);
    try testing.expectError(error.IndexExists, db.startIndexBuild(testing.allocator, "create index ix on t(id, v)", .{}, null));
    try testing.expectError(error.IndexExists, db.startIndexBuild(testing.allocator, "create index t on t(v)", .{}, null));
}

test "a target outside main and invalid options are refused before any write" {
    var db = try memory(10, 3);
    defer db.deinit();
    try db.exec("attach ':memory:' as other; create table other.u(a); create temp table w(a)");
    for ([_][]const u8{ "create index other.ix on u(a)", "create index ix on w(a)", "create index ix on missing(a)", "not sql" }) |sql| {
        try testing.expectError(error.InvalidArgument, db.startIndexBuild(testing.allocator, sql, .{}, null));
    }
    for ([_]Database.IndexBuildOptions{ .{ .batch_budget_us = 0 }, .{ .max_duty_percent = 0 }, .{ .max_duty_percent = 101 }, .{ .max_snapshots = 0 } }) |options| {
        try testing.expectError(error.InvalidArgument, db.startIndexBuild(testing.allocator, "create index ix on t(v)", options, null));
    }
    // Inside a caller's transaction.
    try db.begin();
    try testing.expectError(error.ObjectTransactionActive, db.startIndexBuild(testing.allocator, "create index ix on t(v)", .{}, null));
    try db.rollback();
    try testing.expectEqual(@as(i64, 0), try int(&db, "select count(*) from sqlite_schema where name = '_zova_index_builds' or name like '_zova_ct_%'"));
    try testing.expectEqual(@as(usize, 0), (try db.listIndexBuilds(testing.allocator)).len);
    try testing.expectError(error.InvalidArgument, db.resumeIndexBuild(testing.allocator, "ix", .{}));
    try testing.expectError(error.InvalidArgument, db.cancelIndexBuild(testing.allocator, "ix", .{}));
}

/// Counts the statements that write (BEGIN IMMEDIATE included) a connection
/// starts to run.
const WriteTrace = struct {
    writes: usize = 0,

    fn callback(_: c_uint, context: ?*anyopaque, stmt: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
        const self: *WriteTrace = @ptrCast(@alignCast(context.?));
        if (c.sqlite3_stmt_readonly(@ptrCast(stmt)) == 0) self.writes += 1;
        return 0;
    }
};

test "a read-only handle is refused before any write (read-only-unchecked)" {
    for ([_]zova.CreateOptions{ .{ .commit_protocol = .plain_wal }, .{} }) |options| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try test_support.testingDbPath(&path_buffer, tmp.sub_path[0..], "ro.zova");
        {
            var db = try Database.createWithOptions(path, options);
            defer db.deinit();
            try table(&db, 10, 3);
        }
        var ro = try Database.openWithOptions(path, .{ .read_only = true });
        defer ro.deinit();
        var trace: WriteTrace = .{};
        try testing.expectEqual(@as(c_int, c.SQLITE_OK), c.sqlite3_trace_v2(ro.sqlite_db.handle, c.SQLITE_TRACE_STMT, WriteTrace.callback, &trace));
        defer _ = c.sqlite3_trace_v2(ro.sqlite_db.handle, 0, null, null);
        try testing.expectError(error.ReadOnly, ro.startIndexBuild(testing.allocator, "create index ix on t(v)", .{}, null));
        try testing.expectError(error.ReadOnly, ro.resumeIndexBuild(testing.allocator, "ix", .{}));
        try testing.expectError(error.ReadOnly, ro.cancelIndexBuild(testing.allocator, "ix", .{}));
        try testing.expectEqual(@as(usize, 0), trace.writes);
        // Status reads.
        try testing.expectEqual(@as(usize, 0), (try ro.listIndexBuilds(testing.allocator)).len);

        // Without the guard SQLite refuses the first write, on plain WAL
        // with ReadOnly too: the write attempt tells the two apart.
        online.test_mutation = .read_only_unchecked;
        defer online.test_mutation = .none;
        if (ro.startIndexBuild(testing.allocator, "create index ix on t(v)", .{}, null)) |build| build.?.deinit() else |err| {
            if (options.commit_protocol == .plain_wal) try testing.expectEqual(error.ReadOnly, err);
        }
        try testing.expect(trace.writes > 0);
    }
}

test "deinit leaves the build resumable; resume completes it" {
    var db = try memory(10_000, 97);
    defer db.deinit();
    {
        const build = try start(&db, "create index ix on t(v)");
        defer build.deinit();
        try testing.expect(!try build.step());
    }
    var st = (try status(&db, "ix")).?;
    defer st.deinit(testing.allocator);
    try testing.expectEqual(Database.IndexBuildState.incomplete, st.state);
    try testing.expectEqualStrings("t", st.table);
    try testing.expectEqualStrings("CREATE INDEX ix on t(v)", st.target_sql);
    try testing.expect(!st.unique);
    try testing.expectEqual(@as(i64, 1), st.batches);
    try testing.expect(std.mem.indexOf(u8, st.index_sql.?, " WHERE ") != null);

    const resumed = try db.resumeIndexBuild(testing.allocator, "ix", .{});
    defer resumed.deinit();
    try resumed.run();
    try testing.expect((try status(&db, "ix")) == null);
    try testing.expectEqual(@as(i64, 10_000), try int(&db, "select count(*) from t indexed by ix where v >= 0"));
}

test "cancel of a running build and of a leftover removes the index and its state" {
    var db = try memory(10_000, 97);
    defer db.deinit();
    {
        const build = try start(&db, "create index ix on t(v)");
        defer build.deinit();
        try testing.expect(!try build.step());
        try build.cancel();
        try testing.expectEqual(Database.IndexBuildProgress.Phase.cancelling, build.progress().phase);
        try build.run();
        try testing.expect(build.progress().cancel_entries > 0);
    }
    try testing.expectEqual(@as(i64, 0), try indexCount(&db, "ix"));
    try testing.expect((try status(&db, "ix")) == null);
    {
        const build = try start(&db, "create index ix on t(v)");
        defer build.deinit();
        try testing.expect(!try build.step());
    }
    const cancelled = try db.cancelIndexBuild(testing.allocator, "ix", .{});
    defer cancelled.deinit();
    try cancelled.run();
    try testing.expectEqual(@as(i64, 0), try indexCount(&db, "ix"));
    try testing.expect((try status(&db, "ix")) == null);
    try testing.expectEqual(@as(i64, 0), try int(&db, "select count(*) from _zova_ct_state"));
}

test "a unique build refused at its start reports the duplicate key to the caller (early-violation-dropped)" {
    var db = try memory(100, 50);
    defer db.deinit();
    for ([_]online.Mutation{ .none, .early_violation_dropped }) |mutation| {
        online.test_mutation = mutation;
        defer online.test_mutation = .none;
        var violation: ?Database.IndexBuildViolation = null;
        try testing.expectError(error.Constraint, db.startIndexBuild(testing.allocator, "create unique index ux on t(v)", .{}, &violation));
        if (mutation == .early_violation_dropped) {
            try testing.expect(violation == null);
            continue;
        }
        var v = violation.?;
        defer v.deinit(testing.allocator);
        try testing.expectEqual(online.Violation.At.early, v.at);
        try testing.expectEqual(@as(usize, 1), v.key.len);
        try testing.expectEqualStrings("0", v.key[0]);
    }
    // Nothing is left; without an out-parameter the key is freed.
    try testing.expectError(error.Constraint, db.startIndexBuild(testing.allocator, "create unique index ux on t(v)", .{}, null));
    try testing.expectEqual(@as(i64, 0), try indexCount(&db, "ux"));
    try testing.expect((try status(&db, "ux")) == null);
}

test "a unique build refused later keeps its violation readable after the cleanup" {
    var db = try memory(10_000, 10_000);
    defer db.deinit();
    const build = try start(&db, "create unique index ux on t(v)");
    defer build.deinit();
    try testing.expect(build.violation() == null);
    try testing.expect(!try build.step());
    // A duplicate the first snapshot did not see.
    try db.exec("update t set v = 5 where id = 1");
    const refused = refused: {
        while (true) {
            _ = build.step() catch |err| break :refused err;
        }
    };
    try testing.expectEqual(error.Constraint, refused);
    const v = build.violation().?;
    try testing.expect(v.at != .early);
    try testing.expectEqualStrings("5", v.key[0]);
    try testing.expectEqual(@as(i64, 0), try indexCount(&db, "ux"));
    try testing.expect((try status(&db, "ux")) == null);
    try testing.expectError(error.Constraint, build.step());
}

test "a dropped index stops the build with IndexChanged" {
    var db = try memory(10_000, 97);
    defer db.deinit();
    const build = try start(&db, "create index ix on t(v)");
    defer build.deinit();
    try testing.expect(!try build.step());
    try db.exec("drop index ix");
    try testing.expectError(error.IndexChanged, build.step());
    try expectState(&db, "ix", .index_missing);
    try testing.expectError(error.IndexChanged, db.resumeIndexBuild(testing.allocator, "ix", .{}));
    const cancelled = try db.cancelIndexBuild(testing.allocator, "ix", .{});
    defer cancelled.deinit();
    try cancelled.run();
    try testing.expect((try status(&db, "ix")) == null);
}

test "durable status tells incomplete, awaiting validation, declared, interrupted cancellation, missing and changed indexes apart (status-ignores-coverage)" {
    var db = try memory(10_000, 10_000);
    defer db.deinit();
    // Incomplete, then validating: a unique build stopped after its last
    // batch.
    {
        const build = try start(&db, "create unique index ux on t(v)");
        defer build.deinit();
        try testing.expect(!try build.step());
        try expectState(&db, "ux", .incomplete);
        try testing.expect(try stepTo(build, .validating));
    }
    try expectState(&db, "ux", .awaiting_validation);
    {
        online.test_mutation = .status_ignores_coverage;
        defer online.test_mutation = .none;
        try expectState(&db, "ux", .incomplete);
    }
    {
        const build = try db.resumeIndexBuild(testing.allocator, "ux", .{});
        defer build.deinit();
        try build.run();
    }
    try testing.expect((try status(&db, "ux")) == null);
    // Declared: what a process exit between the final transaction and the
    // cleanup leaves (the same step runs both): the target declared, the
    // row `finishing`. Written here by hand; resume removes it.
    try db.exec(
        \\insert into _zova_index_builds(name, table_name, tracking_id, owns_tracking, phase, target_sql, consumed, batches)
        \\select 'ux', 't', 0, 0, 'finishing', sql, 0, 3 from sqlite_schema where name = 'ux'
    );
    try expectState(&db, "ux", .declared);
    {
        const build = try db.resumeIndexBuild(testing.allocator, "ux", .{});
        defer build.deinit();
        try testing.expectEqual(Database.IndexBuildProgress.Phase.finishing, build.progress().phase);
        try build.run();
    }
    try testing.expect((try status(&db, "ux")) == null);
    try testing.expectEqual(@as(i64, 1), try indexCount(&db, "ux"));

    // Cancelling: stopped after the cancellation's first transaction.
    {
        const build = try start(&db, "create index ix on t(v)");
        defer build.deinit();
        try testing.expect(!try build.step());
        try build.cancel();
        try testing.expect(!try build.step());
    }
    try expectState(&db, "ix", .cancel_interrupted);
    {
        const build = try db.cancelIndexBuild(testing.allocator, "ix", .{});
        defer build.deinit();
        try build.run();
    }

    // Missing and changed: the index dropped, then replaced.
    {
        const build = try start(&db, "create index ix on t(v)");
        defer build.deinit();
        try testing.expect(!try build.step());
    }
    try db.exec("drop index ix");
    try expectState(&db, "ix", .index_missing);
    try db.exec("create index ix on t(id, v)");
    try expectState(&db, "ix", .index_changed);
    try testing.expectError(error.IndexChanged, db.resumeIndexBuild(testing.allocator, "ix", .{}));

    // List, by name.
    {
        const build = try start(&db, "create index aa on t(v)");
        build.deinit();
    }
    const list = try db.listIndexBuilds(testing.allocator);
    defer {
        for (list) |*st| st.deinit(testing.allocator);
        testing.allocator.free(list);
    }
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqualStrings("aa", list[0].name);
    try testing.expectEqual(Database.IndexBuildState.incomplete, list[0].state);
    try testing.expectEqualStrings("ix", list[1].name);
    try testing.expectEqual(Database.IndexBuildState.index_changed, list[1].state);
}

test "status and list are read from another handle" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try test_support.testingDbPath(&path_buffer, tmp.sub_path[0..], "two.zova");
    var a = try Database.create(path);
    defer a.deinit();
    try table(&a, 10_000, 97);
    const build = try start(&a, "create index ix on t(v)");
    defer build.deinit();
    try testing.expect(!try build.step());
    var b = try Database.openWithOptions(path, .{ .read_only = true });
    defer b.deinit();
    try expectState(&a, "ix", .incomplete);
    try expectState(&b, "ix", .incomplete);
    try testing.expect(b.isReadOnly());
    try testing.expectError(error.ReadOnly, b.exec("insert into t values (0, 0)"));
    try build.run();
    try testing.expect((try status(&b, "ix")) == null);
}

test "engine errors map to their public names" {
    try testing.expectEqual(error.IndexChanged, index_build_api.mapError(error.IndexChanged));
    try testing.expectEqual(error.IndexBuildExpired, index_build_api.mapError(error.Expired));
    try testing.expectEqual(error.IndexExists, index_build_api.mapError(error.AlreadyExists));
    try testing.expectEqual(error.Constraint, index_build_api.mapError(error.Constraint));
    try testing.expectEqual(error.InvalidArgument, index_build_api.mapError(error.InvalidArgument));
    try testing.expectEqual(error.TrackingBackpressure, index_build_api.mapError(error.TrackingBackpressure));
}
