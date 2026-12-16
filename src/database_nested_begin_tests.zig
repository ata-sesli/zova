//! A begin inside an open transaction (#496): it fails as in SQLite, under
//! plain WAL and CWAL alike, and leaves the open transaction as it was: its
//! writes, its savepoints, its strategy, its footprint and its locks. The
//! same holds for every other Zova call that needs none open; those fail
//! with `ObjectTransactionActive` (#418).

const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const filesystem = @import("database/filesystem.zig");
const sqlite = @import("sqlite.zig");
const test_support = @import("zova_test_support.zig");

const testing = std.testing;
const Database = zova.Database;

const protocols = [_]Database.CommitProtocol{ .plain_wal, .cwal };
const budgets: Database.TrackingBudgets = .{ .keys = 1_000, .bytes = 1_000_000 };

/// A call that needs no transaction open.
const Call = enum {
    begin,
    begin_immediate,
    sql_begin,
    track,
    untrack,
    set_budgets,
    register,
    unregister,
    acknowledge,
    maintain,
    reset,
    status,
    index_start,
    index_resume,
    index_cancel,
    index_step,
    vacuum,
    compact,
    // On a CWAL set only.
    begin_preparable,
    resolve_prepared,
    prepared_outcome,
    forget_prepared,
    // On a set with replication only.
    commit_token,
    export_bootstrap,
    acknowledge_standby,
    forget_standby,

    /// A plain nested begin, which SQLite refuses.
    fn isBegin(self: Call) bool {
        return switch (self) {
            .begin, .begin_immediate, .sql_begin => true,
            else => false,
        };
    }

    fn runsOn(self: Call, db: *Database) bool {
        return switch (self) {
            .begin_preparable, .resolve_prepared, .prepared_outcome, .forget_prepared => db.cwal_conn != null and !db.replicationEnabled(),
            .commit_token, .export_bootstrap, .acknowledge_standby, .forget_standby => db.replicationEnabled(),
            else => true,
        };
    }

    fn run(self: Call, db: *Database, build: *Database.IndexBuild) !void {
        switch (self) {
            .begin => try db.begin(),
            .begin_immediate => try db.beginImmediate(),
            .sql_begin => try db.exec("begin"),
            .track => try db.trackTable("untracked", budgets),
            .untrack => try db.untrackTable("tracked"),
            .set_budgets => try db.setTrackingBudgets("tracked", .{ .keys = 5, .bytes = 5_000 }),
            .register => _ = try db.registerTrackingConsumer("tracked", "new", .{}),
            .unregister => try db.unregisterTrackingConsumer("tracked", "c"),
            .acknowledge => try db.acknowledgeTracking("tracked", "c", 0),
            .maintain => _ = try db.maintainTracking("tracked"),
            .reset => try db.resetTracking("tracked"),
            .status => {
                var st = try db.trackingStatus(testing.allocator, "tracked", .{});
                st.deinit(testing.allocator);
            },
            .index_start => {
                const other = try db.startIndexBuild(testing.allocator, "create index ix2 on indexed(v)", .{}, null);
                other.?.deinit();
            },
            .index_resume => {
                const other = try db.resumeIndexBuild(testing.allocator, "ix", .{});
                other.deinit();
            },
            .index_cancel => {
                const other = try db.cancelIndexBuild(testing.allocator, "ix", .{});
                other.deinit();
            },
            .index_step => _ = try build.step(),
            .vacuum => try db.vacuum(),
            .compact => try db.compactTo(unused_path, .{}),
            .begin_preparable => try db.beginPreparable(.{ .writes = &.{.main} }),
            .resolve_prepared => _ = try db.resolvePrepared(@splat(9), .commit),
            .prepared_outcome => _ = try db.preparedOutcome(@splat(9)),
            .forget_prepared => _ = try db.forgetPrepared(@splat(9)),
            .commit_token => _ = try db.commitToken(),
            .export_bootstrap => _ = try db.exportBootstrap(unused_path, null),
            .acknowledge_standby => {
                const at = try db.historyPosition();
                try db.acknowledge("s", at, at);
            },
            .forget_standby => try db.forgetStandby("s"),
        }
    }
};

/// A destination that no refused call creates.
const unused_path = ".zig-cache/tmp/nested-begin-unused.zova";

/// How the caller's transaction starts.
const Start = enum {
    begin,
    begin_immediate,
    savepoint,

    fn run(self: Start, db: *Database) !void {
        switch (self) {
            .begin => try db.begin(),
            .begin_immediate => try db.beginImmediate(),
            .savepoint => try db.savepoint("outer"),
        }
    }

    fn commit(self: Start, db: *Database) !void {
        switch (self) {
            .begin, .begin_immediate => try db.commit(),
            .savepoint => try db.releaseSavepoint("outer"),
        }
    }
};

fn inTransaction(db: *Database) bool {
    return sqlite.c.sqlite3_get_autocommit(db.sqlite_db.handle) == 0;
}

/// What a CWAL handle records about its open transaction.
const Open = struct {
    strategy: []const u8 = "",
    read: u32 = 0,
    write: u32 = 0,
    footprint: ?sqlite.Footprint = null,

    fn of(db: *Database) Open {
        if (comptime cwal_set.available) {
            const conn = db.cwal_conn orelse return .{};
            return .{
                .strategy = @tagName(conn.txn),
                .read = conn.decl_r,
                .write = conn.decl_w,
                .footprint = if (conn.declared) |d| .{ .read = d.read, .write = d.write } else null,
            };
        }
        return .{};
    }
};

fn expectCallRefused(db: *Database, call: Call, result: anyerror!void) !void {
    if (call.isBegin()) return expectRefused(db, result);
    try testing.expectError(error.ObjectTransactionActive, result);
    try testing.expect(inTransaction(db));
    const detail = filesystem.takeDetail(error.ObjectTransactionActive) orelse return error.TestExpectedDetail;
    try testing.expect(std.mem.indexOf(u8, detail, "inside an open transaction") != null);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, unused_path, .{}));
}

fn expectRefused(db: *Database, result: anyerror!void) !void {
    try testing.expectError(error.SqliteError, result);
    try testing.expect(inTransaction(db));
    try testing.expect(std.mem.indexOf(u8, db.sqlite_db.errorMessage(), "within a transaction") != null);
}

fn createTables(path: [:0]const u8, protocol: Database.CommitProtocol) !Database {
    var db = try Database.createWithOptions(path, .{ .commit_protocol = protocol });
    errdefer db.deinit();
    try db.exec("create table t(x integer primary key)");
    try db.exec("create table untracked(id integer primary key)");
    try db.exec("create table tracked(id integer primary key)");
    try db.exec("create table indexed(id integer primary key, v integer)");
    try db.exec("insert into indexed values (1, 1), (2, 2)");
    try db.trackTable("tracked", budgets);
    _ = try db.registerTrackingConsumer("tracked", "c", .{});
    return db;
}

test "a call that needs no transaction open leaves the caller's intact" {
    for ([_]struct { Database.CommitProtocol, bool }{ .{ .plain_wal, false }, .{ .cwal, false }, .{ .cwal, true } }) |set| {
        const protocol, const replicated = set;
        if (protocol == .cwal and !cwal_set.available) continue;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try test_support.testingDbPath(&buffer, tmp.sub_path[0..], "nested.zova");
        var db = try createTables(path, protocol);
        defer db.deinit();
        if (replicated) try db.enableReplication(.{});
        var other = try Database.open(path);
        defer other.deinit();
        try other.setBusyTimeout(1);

        for (std.enums.values(Start)) |start| for (std.enums.values(Call)) |call| {
            if (!call.runsOn(&db)) continue;
            errdefer std.debug.print("{s}, replicated {}: {s} inside {s}\n", .{ @tagName(protocol), replicated, @tagName(call), @tagName(start) });
            try db.exec("delete from t");
            const build = (try db.startIndexBuild(testing.allocator, "create index ix on indexed(v)", .{}, null)).?;
            defer build.deinit();

            try start.run(&db);
            try db.exec("insert into t values (1)");
            try db.savepoint("inner");
            try db.exec("insert into t values (2)");
            const before: Open = .of(&db);

            try expectCallRefused(&db, call, call.run(&db, build));
            try testing.expectEqualDeep(before, Open.of(&db));
            // The transaction still holds main against another writer.
            try testing.expectError(error.Busy, other.beginImmediate());

            try testing.expectEqual(@as(i64, 2), try test_support.testingCount(&db, "select count(*) from t"));
            try db.rollbackToSavepoint("inner");
            try db.exec("insert into t values (3)");
            try db.releaseSavepoint("inner");
            try testing.expect(inTransaction(&db));
            try start.commit(&db);
            try testing.expect(!inTransaction(&db));
            try testing.expectEqual(@as(i64, 4), try test_support.testingCount(&other, "select sum(x) from t"));

            // Nothing the refused call would have written is there, and the
            // same build goes on once the transaction has ended.
            var st = try db.trackingStatus(testing.allocator, "tracked", .{});
            defer st.deinit(testing.allocator);
            try testing.expectEqual(@as(usize, 1), st.consumers.len);
            try testing.expectEqual(budgets.keys, st.budgets.keys);
            try testing.expectError(error.TrackingNotTracked, db.untrackTable("untracked"));
            try build.run();
            try db.exec("drop index ix");
        };
    }
}

test "a refused begin keeps the footprint of a declared transaction" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const path = try test_support.testingDbPath(&buffers[0], tmp.sub_path[0..], "declared.zova");
    const vectors = try test_support.testingDbPath(&buffers[1], tmp.sub_path[0..], "vectors.zova");
    try zova.createVectorStore(vectors);
    var db = try Database.createWithOptions(path, .{ .commit_protocol = .cwal });
    defer db.deinit();
    try db.bindVectorStore(vectors);
    try db.exec("create table t(x integer primary key)");
    try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    const slot = (try db.storeView(.vector, "default")).slot;
    var other = try Database.open(path);
    defer other.deinit();
    try other.setBusyTimeout(1);

    try db.sqlite_db.beginDeclared(.member(0));
    try db.exec("insert into main.t values (1)");
    const before: Open = .of(&db);
    try testing.expectEqualStrings("declared", before.strategy);
    try expectRefused(&db, db.sqlite_db.beginDeclared(.member(slot)));
    try expectRefused(&db, db.sqlite_db.beginImmediate());
    try testing.expectEqualDeep(before, Open.of(&db));

    // Main stays held, and the vector store stays free.
    try testing.expectError(error.Busy, other.sqlite_db.beginDeclared(.member(0)));
    try other.sqlite_db.beginDeclared(.member(slot));
    try other.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
    try other.sqlite_db.commit();
    try db.sqlite_db.commit();
    try testing.expectEqual(@as(i64, 1), try test_support.testingCount(&other, "select count(*) from t"));

    // The handle still knows its open savepoints: releasing one inside the
    // transaction is not taken for the commit, which writes the markers.
    const marker = "select txn from main._zova_cwal_marker where k = 0";
    try db.begin();
    try db.exec("insert into t values (2)");
    try db.putVector("v", "b", .{ .f32 = &.{ 3, 4 } });
    try db.savepoint("s");
    const unwritten = try test_support.testingCount(&db, marker);
    try expectRefused(&db, db.begin());
    try db.releaseSavepoint("s");
    try testing.expectEqual(unwritten, try test_support.testingCount(&db, marker));
    try db.commit();
    try testing.expect(try test_support.testingCount(&db, marker) != unwritten);
}

test "a refused begin on a reader keeps its snapshot" {
    for (protocols) |protocol| {
        if (protocol == .cwal and !cwal_set.available) continue;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try test_support.testingDbPath(&buffer, tmp.sub_path[0..], "reader.zova");
        var writer = try createTables(path, protocol);
        defer writer.deinit();
        var reader = try Database.openWithOptions(path, .{ .read_only = true });
        defer reader.deinit();

        for ([_]Start{ .begin, .savepoint }) |start| for ([_]Call{ .begin, .begin_immediate, .sql_begin, .status }) |call| {
            errdefer std.debug.print("{s}: {s} inside {s}\n", .{ @tagName(protocol), @tagName(call), @tagName(start) });
            try writer.exec("delete from t");
            try start.run(&reader);
            try testing.expectEqual(@as(i64, 0), try test_support.testingCount(&reader, "select count(*) from t"));
            const refused = call.run(&reader, undefined);
            if (protocol == .cwal and call == .begin_immediate)
                try testing.expectError(error.ReadOnly, refused)
            else
                try expectCallRefused(&reader, call, refused);
            try writer.exec("insert into t values (1)");
            try testing.expectEqual(@as(i64, 0), try test_support.testingCount(&reader, "select count(*) from t"));
            try start.commit(&reader);
            try testing.expectEqual(@as(i64, 1), try test_support.testingCount(&reader, "select count(*) from t"));
        };
    }
}

test "a begin adopts a running query's read, and a second one is refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try test_support.testingDbPath(&buffer, tmp.sub_path[0..], "adopt.zova");
    var db = try createTables(path, .cwal);
    defer db.deinit();
    {
        var query = try db.prepare("select v from indexed order by id");
        defer query.deinit();
        try testing.expectEqual(sqlite.Step.row, try query.step());
        try testing.expectError(error.Misuse, db.beginImmediate());
        try db.begin();
        try db.exec("insert into t values (1)");
        try expectRefused(&db, db.begin());
        try testing.expectEqual(sqlite.Step.row, try query.step());
        try testing.expectEqual(@as(i64, 2), query.columnInt64(0));
    }
    try db.commit();
    try testing.expectEqual(@as(i64, 1), try test_support.testingCount(&db, "select count(*) from t"));
}

test "a transaction can still be prepared after a refused begin" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try test_support.testingDbPath(&buffer, tmp.sub_path[0..], "prepare.zova");
    var db = try createTables(path, .cwal);
    defer db.deinit();

    const xid: zova.PreparedXid = @splat(7);
    try db.beginPreparable(.{ .writes = &.{.main} });
    try db.exec("insert into t values (1)");
    try expectRefused(&db, db.begin());
    try expectRefused(&db, db.beginImmediate());
    try expectRefused(&db, db.beginFreshBuild());
    _ = try db.prepareTransaction(xid);
    _ = try db.resolvePrepared(xid, .commit);
    try testing.expectEqual(@as(i64, 1), try test_support.testingCount(&db, "select count(*) from t"));
}

test "a prepare takes only the transaction beginPreparable started" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try test_support.testingDbPath(&buffer, tmp.sub_path[0..], "stale.zova");
    var db = try createTables(path, .cwal);
    defer db.deinit();
    const xid: zova.PreparedXid = @splat(8);
    const insert = "insert into t select coalesce(max(rowid), 0) + 1 from t";
    const main_write: zova.PreparableScope = .{ .writes = &.{.main} };

    // SQL text ended the preparable transaction and began another: refused,
    // and that one is kept.
    var rows: i64 = 0;
    for ([_][:0]const u8{ "rollback", "commit" }) |ending| for ([_][:0]const u8{ "begin immediate", "begin", "savepoint s" }) |begin| {
        errdefer std.debug.print("{s}, {s}\n", .{ ending, begin });
        try db.beginPreparable(main_write);
        try db.exec(insert);
        try db.exec(ending);
        if (std.mem.eql(u8, ending, "commit")) rows += 1;
        try db.exec(begin);
        try db.exec(insert);
        try testing.expectError(error.Misuse, db.prepareTransaction(xid));
        try testing.expect(sqlite.c.sqlite3_get_autocommit(db.sqlite_db.handle) == 0);
        try db.exec("commit");
        rows += 1;
        try testing.expectEqual(rows, try test_support.testingCount(&db, "select count(*) from t"));
        try testing.expectEqual(zova.PreparedOutcome.unknown, try db.preparedOutcome(xid));
    };

    // With no transaction open, or one that only a running query holds.
    try db.beginPreparable(main_write);
    try db.exec("rollback");
    try testing.expectError(error.Misuse, db.prepareTransaction(xid));
    {
        try db.beginPreparable(main_write);
        try db.exec("rollback");
        var query = try db.prepare("select v from indexed order by id");
        defer query.deinit();
        try testing.expectEqual(sqlite.Step.row, try query.step());
        try testing.expectError(error.Misuse, db.prepareTransaction(xid));
        try testing.expectEqual(sqlite.Step.row, try query.step());
    }

    // SQLite rolled the transaction back: nothing is open to prepare.
    try db.exec("create table u(v integer primary key); insert into u values (1)");
    try db.beginPreparable(main_write);
    try db.exec(insert);
    try testing.expectError(error.Constraint, db.exec("insert or rollback into u values (1)"));
    try testing.expectError(error.Misuse, db.prepareTransaction(xid));
    // A conflict rolled it back: the prepare reports it and ends it.
    try db.beginPreparable(main_write);
    try db.exec(insert);
    const coordinator = db.sqlite_db.coordinator().?;
    coordinator.conflict(coordinator.context, true);
    try testing.expectError(error.Conflict, db.prepareTransaction(xid));
    try testing.expectEqual(rows, try test_support.testingCount(&db, "select count(*) from t"));

    // A conflict in a later transaction is not the preparable one's.
    try db.beginPreparable(main_write);
    try db.exec("rollback");
    try db.exec("begin");
    coordinator.conflict(coordinator.context, true);
    try testing.expectError(error.Misuse, db.prepareTransaction(xid));
    try testing.expectError(error.Conflict, db.exec(insert));
    try db.rollback();

    // A savepoint released inside the transaction leaves it preparable.
    try db.beginPreparable(main_write);
    try db.savepoint("inner");
    try db.exec(insert);
    try db.releaseSavepoint("inner");
    try testing.expect(db.preparableOpen());
    try db.exec("savepoint inner; " ++ insert ++ "; release inner");
    _ = try db.prepareTransaction(xid);
    try testing.expect((try db.resolvePrepared(xid, .commit)).recorded);
    try testing.expectEqual(rows + 2, try test_support.testingCount(&db, "select count(*) from t"));
}

// A query that runs in autocommit mode is not an open transaction, although
// on a CWAL set SQLite's autocommit flag is off while it runs. A call that
// writes then returns `Misuse` there: it cannot begin inside the query's read.
test "a query running in autocommit mode is not reported as a transaction" {
    for (protocols) |protocol| {
        if (protocol == .cwal and !cwal_set.available) continue;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try test_support.testingDbPath(&buffer, tmp.sub_path[0..], "query.zova");
        var db = try createTables(path, protocol);
        defer db.deinit();
        // UNIQUE: the first step does not end the build. SQLite refuses the
        // last one, which drops a temp table, while a query runs.
        const build = (try db.startIndexBuild(testing.allocator, "create unique index ix on indexed(v)", .{}, null)).?;
        defer build.deinit();
        for ([_]Call{ .set_budgets, .status, .index_step }) |call| {
            errdefer std.debug.print("{s}: {s}\n", .{ @tagName(protocol), @tagName(call) });
            var query = try db.prepare("select v from indexed order by id");
            defer query.deinit();
            try testing.expectEqual(sqlite.Step.row, try query.step());
            if (protocol == .cwal and call != .status) {
                try testing.expectError(error.Misuse, call.run(&db, build));
            } else try call.run(&db, build);
        }
    }
}
