//! A Zova call that fails on a CWAL handle leaves the handle as it was: no
//! transaction is open that the caller would have to roll back (#738), and
//! what the call declared does not bind what comes after it (#739). Built
//! with CWAL's test hooks (build.zig: test-cwal-membership).

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_set = @import("database/cwal_set.zig");
const statements = @import("database_cwal_open_statement_tests.zig");
const membership = @import("database_cwal_membership_tests.zig");
const Pair = statements.Pair;
const Step = Pair.Step;
const testing = std.testing;
const c = sqlite.c;
const ok = "ok";

const rows = "select group_concat(n || w, ' ') from (select n, w from r order by n, w)";

/// `a` has a query open that a transaction left behind, and `b` holds main
/// with a write. The query makes a call use a savepoint, which starts the
/// call's own transaction.
const beside_query = [_]Step{
    .{ 'a', "begin", "", ok },
    .{ 'a', "open", "select n from r", "row" },
    .{ 'a', "commit", "", ok },
    .{ 'b', "immediate", "", ok },
    .{ 'b', "exec", "insert into r values (9, 'b')", ok },
};

fn expectPlay(steps: []const Step, want: []const u8) !void {
    if (!try statements.play(true, steps, rows, want, false)) return error.TestUnexpectedResult;
}

test "#738: a call that fails with Conflict in its own transaction leaves the handle usable" {
    if (!cwal_set.available) return error.SkipZigTest;
    inline for (.{ "kv", "keys", "vector", "object", "trgm" }) |what| {
        errdefer std.debug.print("^ {s}\n", .{what});
        try expectPlay(&(beside_query ++ [_]Step{
            .{ 'a', what, "", "Conflict" },
            .{ 'a', "stuck", "", "no" },
            .{ 'b', "commit", "", ok },
            .{ 'a', "drop", "", ok },
            .{ 'a', "exec", "insert into r values (7, 'a')", ok },
            .{ 'a', "one", "select count(*) from r", "5" },
            .{ 'a', "savepoint", "", ok },
            .{ 'a', "release", "", ok },
            .{ 'a', "begin", "", ok },
            .{ 'a', "commit", "", ok },
            .{ 'a', what, "", ok },
        }), "1- 2- 3- 7a 9b");
        // The extension calls open a savepoint without a query too.
        try expectPlay(&(beside_query[3..5].* ++ [_]Step{
            .{ 'a', what, "", if (std.mem.eql(u8, what, "trgm")) "Conflict" else "Busy" },
            .{ 'a', "stuck", "", "no" },
            .{ 'b', "commit", "", ok },
            .{ 'a', what, "", ok },
        }), "1- 2- 3- 9b");
    }
}

test "#738: a call that fails with Conflict in the caller's transaction still blocks the handle until a rollback" {
    if (!cwal_set.available) return error.SkipZigTest;
    const holds = beside_query[3..5].*;
    inline for (.{ "kv", "keys", "vector", "object", "trgm" }) |what| {
        inline for (.{ "begin", "savepoint" }) |start| inline for (.{ false, true }) |query| {
            errdefer std.debug.print("^ {s} after {s}, query {}\n", .{ what, start, query });
            try expectPlay(&((if (query) beside_query[0..3].* else [_]Step{}) ++ [_]Step{
                .{ 'a', start, "", ok },
            } ++ holds ++ [_]Step{
                .{ 'a', what, "", "Conflict" },
                .{ 'a', "stuck", "", "yes" },
                .{ 'b', "commit", "", ok },
                .{ 'a', "exec", "insert into r values (7, 'a')", "Conflict" },
                .{ 'a', "commit", "", "Conflict" },
                .{ 'a', what, "", "Conflict" },
                .{ 'a', "rollback", "", ok },
            } ++ (if (query) [_]Step{.{ 'a', "drop", "", ok }} else [_]Step{}) ++ [_]Step{
                .{ 'a', "exec", "insert into r values (8, 'a')", ok },
            }), "1- 2- 3- 8a 9b");
        };
    }
}

test "#739: what a failed call declared does not bind the next statements" {
    if (!cwal_set.available) return error.SkipZigTest;
    const in_store = "insert into vector_store.v values (9)";
    try expectPlay(&.{
        .{ 'a', "delete", "", "ObjectNotFound" },
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", in_store, ok },
        .{ 'a', "drop", "", ok },
        .{ 'b', "one", "select count(*) from vector_store.v", "3" },
    }, "1- 2- 3-");
    // No transaction is open: this panicked in Debug.
    try expectPlay(&.{
        .{ 'a', "delete", "", "ObjectNotFound" },
        .{ 'a', "one", "select count(*) from vector_store.v", "2" },
        .{ 'a', "commit", "", "SqliteError" },
    }, "1- 2- 3-");
    // In SQL text, and for a transaction that the caller rolls back.
    try expectPlay(&.{
        .{ 'a', "immediate", "", ok },
        .{ 'a', "exec", "insert into r values (7, 'a'); rollback", ok },
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", in_store, ok },
        .{ 'a', "drop", "", ok },
    }, "1- 2- 3-");
}

const text = "zova_trgm_put('docs', 'd1', 'record', 'messages', '1', 'some text')";

/// The statement fails with `SQLITE_INTERRUPT`, and nothing else does.
fn interrupt(context: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
    c.sqlite3_result_error_code(context, c.SQLITE_INTERRUPT);
}

/// Hides an error of a trigram function, and fails for a reason of its own.
fn hidesTrigram(context: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
    _ = c.sqlite3_exec(c.sqlite3_context_db_handle(context), "select " ++ text, null, null, null);
    c.sqlite3_result_error(context, "of its own", -1);
}

fn trigramErrors() !usize {
    const Cause = enum { other_write, prepared, outdated_view, interrupt };
    var wrong: usize = 0;
    inline for (.{
        text,
        "zova_trgm_delete('docs', 'd0')",
        "zova_trgm_create_index('more')",
        "zova_trgm_drop_index('docs')",
    }, 0..) |function, i| for (std.enums.values(Cause)) |cause| for ([_]bool{ false, true }) |in_write| {
        // A write of its own meets the other handle before its function runs.
        if (in_write and cause != .interrupt) continue;
        const want: anyerror = switch (cause) {
            // It writes after it read, so it can't wait for the lock (#738).
            .other_write => error.Conflict,
            // That one can still be aborted: only the write is refused.
            .prepared => error.Busy,
            .outdated_view => error.Conflict,
            .interrupt => error.Interrupt,
        };
        var d = membership.Dir.init();
        defer d.deinit();
        const main = try d.path("main.zova");
        var a = try zova.Database.create(main);
        defer a.deinit();
        try a.installExtension("trgm");
        try a.exec("select zova_trgm_create_index('docs'); select zova_trgm_put('docs', 'd0', 'record', 'messages', '0', 'older text'); create table t(x)");
        try a.sqlite_db.setBusyTimeout(20);
        var b = try zova.Database.open(main);
        defer b.deinit();
        switch (cause) {
            .prepared => {
                try b.beginPreparable(.{ .writes = &.{.main} });
                try b.exec("insert into t values (9)");
                _ = try b.prepareTransaction(@splat(0x87));
            },
            .other_write => {
                try b.beginImmediate();
                try b.exec("insert into t values (9)");
            },
            .outdated_view => {
                try a.begin();
                try a.exec("select * from t");
                try b.exec("insert into t values (9)");
            },
            .interrupt => {
                try testing.expectEqual(c.SQLITE_OK, c.sqlite3_create_function_v2(a.sqlite_db.handle, "stop", 0, c.SQLITE_UTF8, null, interrupt, null, null, null));
                try a.sqlite_db.exec("create temp trigger s1 after insert on main._zova_ext_trgm_documents begin select stop(); end; " ++
                    "create temp trigger s2 after delete on main._zova_ext_trgm_documents begin select stop(); end; " ++
                    "create temp trigger s3 after insert on main._zova_ext_trgm_indexes begin select stop(); end");
            },
        }
        const result: anyerror!void = a.exec(if (in_write) "insert into t values (" ++ function ++ ")" else "select " ++ function);
        try testing.expect(std.meta.isError(result));
        result catch |err| if (err != want) {
            wrong += 1;
            if (cwal.fault.mutate.len == 0) std.debug.print("function {d}, {t}, in a write {}: {t}\n", .{ i, cause, in_write, err });
        };
        switch (cause) {
            .other_write => try b.commit(),
            .prepared => _ = try a.resolvePrepared(@splat(0x87), .abort),
            .outdated_view => {
                try testing.expectError(error.Conflict, a.exec("select * from t"));
                try a.rollback();
            },
            .interrupt => try a.sqlite_db.exec("drop trigger s1; drop trigger s2; drop trigger s3"),
        }
        // Nothing of it is left, and the call works now.
        var entries = try a.sqlite_db.prepare("select (select count(*) from _zova_ext_trgm_documents) * 10 + (select count(*) from _zova_ext_trgm_indexes)");
        defer entries.deinit();
        try testing.expect(try entries.step() == .row);
        try testing.expectEqual(@as(i64, 11), entries.columnInt64(0));
        try entries.reset();
        try a.exec("select " ++ function);
    };
    return wrong;
}

test "#872: a trigram function that fails with Busy, Conflict or Interrupt says so" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectEqual(0, try trigramErrors());
}

var steps_left: usize = 0;

fn stopHere(_: ?*anyopaque) callconv(.c) c_int {
    steps_left -|= 1;
    return @intFromBool(steps_left == 0);
}

test "#872: an interrupted trigram search says so" {
    var a = try zova.Database.createMemory();
    defer a.deinit();
    try a.installExtension("trgm");
    try a.exec("select zova_trgm_create_index('docs'); select zova_trgm_put('docs', 'd0', 'record', 'messages', '0', 'older text')");
    const search = "select count(*) from zova_trgm_search where index_name = 'docs' and query = 'older'";
    var at: usize = 1;
    while (true) : (at += 1) {
        errdefer std.debug.print("^ stopped at {d}\n", .{at});
        steps_left = at;
        c.sqlite3_progress_handler(a.sqlite_db.handle, 1, stopHere, null);
        const result: anyerror!void = a.exec(search);
        c.sqlite3_progress_handler(a.sqlite_db.handle, 0, null, null);
        if (steps_left != 0) break try result;
        try testing.expectError(error.Interrupt, result);
    }
    try testing.expect(at > 50);
}

/// Reads by Zova's vector and graph functions and tables (#905).
const readers = [_][:0]const u8{
    "select zova_vector_distance('v', 'a', x'0000803f00000040')",
    "select zova_vector_distance_by_id('v', 'a', 'b')",
    "select count(*) from zova_vector_search where collection = 'v' and source_vector_id = 'a' and top_k = 2",
    "select count(*) from zova_vector_search where collection = 'v' and query_vector = x'0000803f00000040' and top_k = 2",
    "select count(*) from zova_graph_neighbors where graph_name = 'default' and source_node_id = 'x'",
    "select count(*) from zova_graph_walk where graph_name = 'default' and start_node_id = 'x' and max_depth = 2",
};

fn fillForReaders(db: *zova.Database) !void {
    try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    try db.putVectors("v", &.{ .{ .id = "a", .values = .{ .f32 = &.{ 1, 2 } } }, .{ .id = "b", .values = .{ .f32 = &.{ 3, 4 } } } });
    try db.createGraph("default");
    try db.putGraphNodes(&.{ .{ .node_id = "x", .kind = "k" }, .{ .node_id = "y", .kind = "k" } });
    try db.putGraphEdges(&.{.{ .from_node_id = "x", .edge_type = "e", .to_node_id = "y" }});
}

/// Stops the running statement once, and not the one that called it.
fn stopOnce(_: ?*anyopaque) callconv(.c) c_int {
    if (steps_left == 0) return 0;
    steps_left -= 1;
    return @intFromBool(steps_left == 0);
}

/// Interrupts each reader at every step. Returns how many of them hid it.
fn interruptedReaders() !usize {
    var a = try zova.Database.createMemory();
    defer a.deinit();
    try fillForReaders(&a);
    var hidden: usize = 0;
    for (readers) |sql| {
        var wrong: usize = 0;
        var at: usize = 1;
        while (true) : (at += 1) {
            errdefer std.debug.print("^ {s} stopped at {d}\n", .{ sql, at });
            steps_left = at;
            c.sqlite3_progress_handler(a.sqlite_db.handle, 1, stopOnce, null);
            const result: anyerror!void = a.exec(sql);
            c.sqlite3_progress_handler(a.sqlite_db.handle, 0, null, null);
            if (steps_left != 0) break try result;
            try testing.expect(std.meta.isError(result));
            result catch |err| if (err != error.Interrupt) {
                wrong += 1;
                if (cwal.fault.mutate.len == 0) std.debug.print("{s} stopped at {d}: {t}, {s}\n", .{ sql, at, err, a.sqlite_db.errorMessage() });
            };
        }
        try testing.expect(at > 20);
        hidden += @intFromBool(wrong != 0);
    }
    return hidden;
}

test "#905: an interrupted vector or graph function says so" {
    try testing.expectEqual(0, try interruptedReaders());
}

test "#905: a vector or graph function in a lost transaction says Conflict" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = membership.Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    var a = try zova.Database.create(main);
    defer a.deinit();
    try fillForReaders(&a);
    try a.exec("create table t(x)");
    var b = try zova.Database.open(main);
    defer b.deinit();
    try a.begin();
    try a.exec("select * from t");
    try b.exec("insert into t values (1)");
    try testing.expectError(error.Conflict, a.exec("insert into t values (2)"));
    for (readers) |sql| {
        errdefer std.debug.print("^ {s}\n", .{sql});
        try testing.expectError(error.Conflict, a.exec(sql));
    }
    try a.rollback();
    for (readers) |sql| try a.exec(sql);
}

fn hiddenError() !void {
    var a = try zova.Database.createMemory();
    defer a.deinit();
    try a.installExtension("trgm");
    try a.exec("select zova_trgm_create_index('docs')");
    const handle = a.sqlite_db.handle;
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_create_function_v2(handle, "f", 0, c.SQLITE_UTF8, null, hidesTrigram, null, null, null));
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_create_function_v2(handle, "stop", 0, c.SQLITE_UTF8, null, interrupt, null, null, null));
    try a.sqlite_db.exec("create temp trigger s1 after insert on main._zova_ext_trgm_documents begin select stop(); end");
    try testing.expectError(error.SqliteError, a.exec("select f()"));
    try testing.expectEqualStrings("of its own", a.sqlite_db.errorMessage());
}

test "#872: an error that a program's function hides is not the error of the statement" {
    try hiddenError();
}

fn blobInLostTransaction() !void {
    for ([_]bool{ false, true }) |query_open| for ([_]bool{ false, true }) |blob_open| {
        errdefer std.debug.print("^ a query open {}, a blob open {}\n", .{ query_open, blob_open });
        var d = membership.Dir.init();
        defer d.deinit();
        const main = try d.path("main.zova");
        var a = try zova.Database.create(main);
        defer a.deinit();
        try a.exec("create table t(id integer primary key, x blob); insert into t values (1, x'01'), (2, x'02')");
        var b = try zova.Database.open(main);
        defer b.deinit();
        try a.begin();
        try a.exec("select * from t");
        var query = try a.sqlite_db.prepare("select id from t");
        defer query.deinit();
        if (query_open) try testing.expect(try query.step() == .row);
        var before = if (blob_open) try sqlite.Blob.open(&a.sqlite_db, "main", "t", "x", 1) else null;
        defer if (before) |*blob| blob.deinit();
        try b.exec("update t set x = x'ff'");
        try testing.expectError(error.Conflict, a.exec("insert into t values (3, x'03')"));
        try testing.expectError(error.Conflict, a.exec("select * from t"));
        if (sqlite.Blob.open(&a.sqlite_db, "main", "t", "x", 1)) |opened| {
            var blob = opened;
            blob.deinit();
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.Conflict, err);
        // One that is open goes on as an open query does, on its older view.
        var byte: [1]u8 = undefined;
        if (before) |*blob| {
            try blob.read(&byte, 0);
            try testing.expectEqual(1, byte[0]);
            try blob.reopen(2);
            try blob.read(&byte, 0);
            try testing.expectEqual(2, byte[0]);
            blob.deinit();
        }
        try a.rollback();
        try query.reset();
        var after = try sqlite.Blob.open(&a.sqlite_db, "main", "t", "x", 1);
        defer after.deinit();
        try after.read(&byte, 0);
        try testing.expectEqual(0xff, byte[0]);
    };
}

test "#873: a blob is not opened in a lost transaction" {
    if (!cwal_set.available) return error.SkipZigTest;
    try blobInLostTransaction();
}

const Beside = enum { nothing, query, temp_query, left_query, write, write_and_query, prepared, own_prepared };

fn number(db: *zova.Database, sql: [:0]const u8) !i64 {
    var row = try db.sqlite_db.prepare(sql);
    defer row.deinit();
    try testing.expect(try row.step() == .row);
    return row.columnInt64(0);
}

fn compactBeside(beside: Beside, stores: bool, full: bool) !void {
    var d = membership.Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    if (stores) try membership.createSet(main, try d.path("store.zova")) else {
        var made = try zova.Database.create(main);
        made.deinit();
    }
    var a = try zova.Database.openWithOptions(main, .{ .busy_timeout_ms = 20 });
    defer a.deinit();
    try a.exec("create table t(x); insert into t values (1), (2), (3)");
    try a.sqlite_db.exec("create temp table own(x); insert into own values (1), (2)");
    if (full) try a.exec("pragma main.auto_vacuum = full");
    if (stores) try a.putVector("v", "kept", .{ .f32 = &.{ 1, 2 } });
    var b = try zova.Database.openWithOptions(main, .{ .busy_timeout_ms = 20 });
    defer b.deinit();
    const version = try number(&b, "pragma main.data_version");

    var query = try a.sqlite_db.prepare(if (beside == .temp_query) "select x from own" else "select x from t");
    defer query.deinit();
    switch (beside) {
        .query, .temp_query, .write_and_query => try testing.expect(try query.step() == .row),
        .left_query => {
            try a.begin();
            try testing.expect(try query.step() == .row);
            try a.commit();
        },
        else => {},
    }
    switch (beside) {
        .write, .write_and_query => {
            try b.beginImmediate();
            try b.exec("insert into t values (100)");
        },
        .prepared, .own_prepared => {
            const by = if (beside == .prepared) &b else &a;
            try by.beginPreparable(.{ .writes = &.{.main} });
            try by.exec("insert into t values (100)");
            _ = try by.prepareTransaction(@splat(0x87));
        },
        else => {},
    }
    const copy = try d.path("copy.zova");
    try a.compactTo(copy, .{});
    {
        var copied = try zova.Database.open(copy);
        defer copied.deinit();
        try membership.expectHealthy(&copied);
        try testing.expectEqual(@as(i64, 6), try number(&copied, "select sum(x) from t"));
        try testing.expectEqual(@as(i64, 2), try number(&copied, "pragma main.auto_vacuum"));
        if (stores) try testing.expect(try copied.hasVector("v", "kept"));
    }
    // The query goes on, and the copy wrote nothing to main.
    if (c.sqlite3_stmt_busy(query.handle) != 0) {
        try testing.expect(try query.step() == .row);
        try testing.expectEqual(@as(i64, 2), query.columnInt64(0));
    }
    try query.reset();
    switch (beside) {
        .write, .write_and_query => try b.rollback(),
        .prepared, .own_prepared => _ = try a.resolvePrepared(@splat(0x87), .abort),
        else => try testing.expectEqual(version, try number(&b, "pragma main.data_version")),
    }
    try testing.expectEqual(@as(i64, if (full) 1 else 2), try number(&b, "pragma main.auto_vacuum"));
    try a.exec("insert into t values (4)");
    try testing.expectEqual(@as(i64, 10), try number(&b, "select sum(x) from t"));
}

fn compactEverywhere() !usize {
    var wrong: usize = 0;
    for (std.enums.values(Beside)) |beside| for ([_]bool{ false, true }) |stores| for ([_]bool{ false, true }) |full| {
        compactBeside(beside, stores, full) catch |err| {
            wrong += 1;
            if (cwal.fault.mutate.len == 0) std.debug.print("{t}, stores {}, auto_vacuum full {}: {t}\n", .{ beside, stores, full, err });
        };
    };
    return wrong;
}

test "#876: compactTo into one file needs no lock of main, and works beside a query of its handle" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectEqual(0, try compactEverywhere());
}

test "#876: a read-only handle still compacts into no single file, beside a query too" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = membership.Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    var db = try zova.Database.create(main);
    defer db.deinit();
    try db.exec("create table t(x); insert into t values (1), (2)");
    var reader = try zova.Database.openWithOptions(main, .{ .read_only = true });
    defer reader.deinit();
    var query = try reader.sqlite_db.prepare("select x from t");
    defer query.deinit();
    for (0..2) |_| {
        try testing.expectError(error.ReadOnly, reader.compactTo(try d.path("copy.zova"), .{}));
        try testing.expect(try query.step() == .row);
    }
}

test "#876: an in-memory database compacts beside a query of its own" {
    var d = membership.Dir.init();
    defer d.deinit();
    var a = try zova.Database.createMemory();
    defer a.deinit();
    try a.exec("create table t(x); insert into t values (1), (2), (3)");
    var query = try a.sqlite_db.prepare("select x from t");
    defer query.deinit();
    try testing.expect(try query.step() == .row);
    const copy = try d.path("copy.zova");
    try a.compactTo(copy, .{});
    try testing.expect(try query.step() == .row);
    var copied = try zova.Database.open(copy);
    defer copied.deinit();
    try testing.expectEqual(@as(i64, 6), try number(&copied, "select sum(x) from t"));
}

test "#872 #873 #876 #905: the tests see each check switched off" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer cwal.fault.mutate = "";
    cwal.fault.mutate = "function-error-dropped";
    try testing.expectEqual(20, try trigramErrors());
    try testing.expectEqual(readers.len, try interruptedReaders());
    cwal.fault.mutate = "hidden-function-error-told";
    try testing.expectError(error.TestUnexpectedError, hiddenError());
    cwal.fault.mutate = "blob-in-lost-transaction";
    try testing.expectError(error.TestUnexpectedResult, blobInLostTransaction());
    cwal.fault.mutate = "compact-locks-main";
    try testing.expectEqual(32, try compactEverywhere());
    cwal.fault.mutate = "compact-vacuums-beside-query";
    try testing.expectEqual(16, try compactEverywhere());
}
