//! A UTF-16 database when memory runs out (#912). SQLite converts each text
//! that is read, which needs memory, and gives no text without it. A call that
//! runs with its first, second, ... allocation failing, alone, with the one
//! after it or with every later one, does its work or fails with `NoMemory`:
//! no text is taken for empty. The allocator is sqlite_memory_tests.zig's
//! (build.zig: test-sqlite-memory).
//!
//! The suite tries every 7th point of an open. `ZOVA_MEMORY_STRIDE=1` tries
//! them all.

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_set = @import("database/cwal_set.zig");
const helper = @import("sqlite_memory_tests.zig");
const test_support = @import("zova_test_support.zig");

const Database = zova.Database;
const testing = std.testing;
const failures = [_]helper.Failures{ .one, .two, .all };

const Files = struct {
    tmp: testing.TmpDir,
    buffer: [2][std.fs.max_path_bytes]u8 = undefined,
    path: [:0]const u8 = undefined,

    /// A Zova database that keeps its text in UTF-16, made as an application
    /// makes one: from an SQLite file.
    fn init(self: *Files, encoding: [:0]const u8) !void {
        self.* = .{ .tmp = testing.tmpDir(.{}) };
        errdefer self.tmp.cleanup();
        const plain = try test_support.testingDbPath(&self.buffer[0], &self.tmp.sub_path, "plain.sqlite");
        self.path = try test_support.testingDbPath(&self.buffer[1], &self.tmp.sub_path, "main.zova");
        {
            var db = try sqlite.Database.open(plain);
            defer db.deinit();
            var sql: [64]u8 = undefined;
            try db.exec(try std.fmt.bufPrintSentinel(&sql, "pragma encoding = '{s}'", .{encoding}, 0));
            try db.exec("create table names(id text primary key, v) without rowid; insert into names values ('erste', 'grün'), ('zweite', ''), ('dritte', null), ('vierte', 4), ('fünfte', x'00ff')");
        }
        try zova.convertSqliteToZova(plain, self.path);
        var db = try Database.open(self.path);
        defer db.deinit();
        try testing.expectEqualStrings("'UTF-16", (try text(&db, "pragma encoding"))[0..7]);
        try db.createVectorCollection("punkte", .{ .dimensions = 2, .metric = .l2 });
        try db.putVector("punkte", "eins", .{ .f32 = &.{ 1, 2 } });
        try db.putVector("punkte", "zwei", .{ .f32 = &.{ 3, 4 } });
        try db.createGraph("wege");
        try db.putGraphNode(.{ .graph_name = "wege", .node_id = "hier", .kind = "ort" });
        try db.putGraphNode(.{ .graph_name = "wege", .node_id = "dort", .kind = "ort" });
        try db.putGraphEdge(.{ .graph_name = "wege", .from_node_id = "hier", .to_node_id = "dort", .edge_type = "nach" });
    }

    fn deinit(self: *Files) void {
        self.tmp.cleanup();
    }
};

var text_buffer: [4096]u8 = undefined;

/// How much of `text_buffer` the last `text` filled, also when it failed.
var text_len: usize = 0;

/// Every value of a query's rows, as one text.
fn text(db: *Database, sql: [:0]const u8) ![]const u8 {
    text_len = 0;
    var query = try db.prepare(sql);
    defer query.deinit();
    var out: std.Io.Writer = .fixed(&text_buffer);
    while (try query.step() == .row) for (0..@intCast(query.columnCount())) |i| {
        const column: c_int = @intCast(i);
        // The type first: a text that is missing must not look like one.
        switch (query.columnType(column)) {
            .text => try out.print("'{s}' ", .{query.columnText(column)}),
            .integer => try out.print("{d} ", .{query.columnInt64(column)}),
            .float => try out.print("{d} ", .{query.columnDouble(column)}),
            .blob => try out.print("{x} ", .{query.columnBlob(column)}),
            .null => try out.print("null ", .{}),
        }
        text_len = out.end;
    };
    return out.buffered();
}

fn stride(default: usize) usize {
    const value = std.c.getenv("ZOVA_MEMORY_STRIDE") orelse return default;
    return std.fmt.parseInt(usize, std.mem.span(value), 10) catch default;
}

/// How many opens failed.
fn opens(encoding: [:0]const u8, step: usize) !usize {
    var files: Files = undefined;
    try files.init(encoding);
    defer files.deinit();
    var failed: usize = 0;
    for (failures) |some| {
        var at: usize = 1;
        while (true) : (at += step) {
            errdefer std.debug.print("^ {s}, {t} from allocation {d}\n", .{ encoding, some, at });
            helper.memory.fail(at, some);
            const result = Database.open(files.path);
            const seen = helper.memory.count;
            helper.memory.fail(0, .one);
            if (result) |opened| {
                var db = opened;
                defer db.deinit();
                try testing.expectEqualStrings("'grün' ", try text(&db, "select v from names where id = 'erste'"));
            } else |err| {
                // `CantOpen` and `SqliteError`: the file could not be read. Every
                // other error says something about its contents.
                if (err != error.CantOpen and err != error.SqliteError) try testing.expectEqual(error.NoMemory, err);
                failed += 1;
            }
            if (seen < at) break;
        }
    }
    return failed;
}

test "an open without memory never calls a UTF-16 database damaged (#912)" {
    try helper.memory.install();
    for ([_][:0]const u8{ "UTF-16le", "UTF-16be" }) |encoding| try testing.expect(try opens(encoding, stride(23)) != 0);
}

const queries = [_][:0]const u8{
    "select id, v from names",
    "select id || '-' || coalesce(v, '') from names order by v desc",
    "select 'fest', id from names",
    "select zova_vector_distance_by_id('punkte', 'eins', 'zwei')",
    "select vector_id, distance from zova_vector_search where collection = 'punkte' and source_vector_id = 'eins' and top_k = 2",
    "select * from zova_graph_neighbors where graph_name = 'wege' and source_node_id = 'hier'",
    "select * from zova_graph_walk where graph_name = 'wege' and start_node_id = 'hier' and max_depth = 2",
    "select zova_trgm_similarity('wörter', 'wörte')",
    "explain query plan select * from names where id = 'erste'",
    "pragma table_info(names)",
};

/// How often one of `queries` failed.
fn reads(files: *Files) !usize {
    var failed: usize = 0;
    for (queries) |sql| for (failures) |some| {
        var at: usize = 1;
        while (true) : (at += if (some == .one) 1 else 3) {
            errdefer std.debug.print("^ {s}, {t} from allocation {d}\n", .{ sql, some, at });
            var db = try Database.open(files.path);
            defer db.deinit();
            var expected: [4096]u8 = undefined;
            const right = try text(&db, sql);
            @memcpy(expected[0..right.len], right);
            const len = right.len;
            helper.startFailing(&db, at, some);
            const result = text(&db, sql);
            const points = helper.stopFailing(some);
            if (result) |got| {
                try testing.expectEqualStrings(expected[0..len], got);
            } else |err| {
                // Zova's own functions fail with a message.
                if (err != error.SqliteError or std.mem.indexOf(u8, sql, "zova_") == null) try testing.expectEqual(error.NoMemory, err);
                // The rows before it are right.
                try testing.expectEqualStrings(expected[0..@min(text_len, len)], text_buffer[0..text_len]);
                failed += 1;
            }
            // And the handle goes on.
            try testing.expectEqualStrings(expected[0..len], try text(&db, sql));
            if (points < at) break;
        }
    };
    return failed;
}

test "a query without memory returns no empty text from a UTF-16 database (#912)" {
    try helper.memory.install();
    var files: Files = undefined;
    try files.init("UTF-16le");
    defer files.deinit();
    {
        var db = try Database.open(files.path);
        defer db.deinit();
        try db.installExtension("trgm");
    }
    try testing.expect(try reads(&files) != 0);
}

const writes = [_][:0]const u8{
    "insert into names values ('neu', 'süß'), ('noch', 'eins') returning id, v",
    "update names set v = v || id where id < 'f' returning v",
    "delete from names where v is not null returning id",
};

/// One write, outside a transaction and in one that already holds a row.
fn writing(files: *Files) !usize {
    var failed: usize = 0;
    for (writes) |sql| for ([_]bool{ false, true }) |inside| for (failures) |some| {
        var at: usize = 1;
        while (true) : (at += 1) {
            errdefer std.debug.print("^ {s}, in a transaction {}, {t} from allocation {d}\n", .{ sql, inside, some, at });
            var db = try Database.open(files.path);
            defer db.deinit();
            const all = "select id, v from names order by id";
            var before: [4096]u8 = undefined;
            const rows = try text(&db, all);
            @memcpy(before[0..rows.len], rows);
            const len = rows.len;
            try db.begin();
            if (inside) {
                try db.exec("insert into names values ('davor', 1)");
            } else try db.rollback();
            helper.startFailing(&db, at, some);
            const result = text(&db, sql);
            const points = helper.stopFailing(some);
            if (result) |got| {
                try testing.expect(std.mem.indexOf(u8, got, "''") == null or std.mem.startsWith(u8, sql, "update"));
                if (inside) try db.rollback();
            } else |err| {
                try testing.expectEqual(error.NoMemory, err);
                try testing.expect(std.mem.indexOf(u8, text_buffer[0..text_len], "''") == null or std.mem.startsWith(u8, sql, "update"));
                failed += 1;
                // The write is undone alone, or everything is gone and says so.
                if (inside) if (db.commit()) |_| {
                    try db.exec("delete from names where id = 'davor'");
                } else |_| try db.rollback();
                try testing.expectEqualStrings(before[0..len], try text(&db, all));
            }
            try db.exec("delete from names; insert into names values ('erste', 'grün'), ('zweite', ''), ('dritte', null), ('vierte', 4), ('fünfte', x'00ff')");
            if (points < at) break;
        }
    };
    return failed;
}

test "a write without memory that returns UTF-16 text saves all its rows or none (#912)" {
    try helper.memory.install();
    var files: Files = undefined;
    try files.init("UTF-16be");
    defer files.deinit();
    try testing.expect(try writing(&files) != 0);
}

/// A notification is sent as it was given, or not at all.
fn notes(files: *Files) !usize {
    var failed: usize = 0;
    for (failures) |some| {
        var at: usize = 1;
        while (true) : (at += 1) {
            errdefer std.debug.print("^ {t} from allocation {d}\n", .{ some, at });
            var db = try Database.open(files.path);
            defer db.deinit();
            var subscription = try db.listen("neuigkeit");
            defer subscription.deinit();
            helper.startFailing(&db, at, some);
            const result = db.exec("select zova_notify('neuigkeit', 'grüße')");
            const points = helper.stopFailing(some);
            if (result) |_| {
                var note = (try subscription.tryReceive(testing.allocator)).?;
                defer note.deinit(testing.allocator);
                try testing.expectEqualStrings("neuigkeit", note.channel);
                try testing.expectEqualStrings("grüße", note.payload);
            } else |err| {
                try testing.expectEqual(error.NoMemory, err);
                try testing.expectEqual(null, try subscription.tryReceive(testing.allocator));
                failed += 1;
            }
            if (points < at) break;
        }
    }
    return failed;
}

test "a notification from UTF-16 text is never empty for want of memory (#912)" {
    try helper.memory.install();
    var files: Files = undefined;
    try files.init("UTF-16le");
    defer files.deinit();
    try testing.expect(try notes(&files) != 0);
}

const old_key = "schlüssel";
const new_key = "schloß";

/// Change tracking keeps the keys of a write, or the write saves nothing.
fn tracked(files: *Files) !usize {
    {
        var db = try Database.open(files.path);
        defer db.deinit();
        try db.exec("create table t(id text primary key not null, v); insert into t values ('" ++ old_key ++ "', 1)");
        try db.trackTable("t", .{ .keys = 1_000_000, .bytes = 1_000_000_000 });
        _ = try db.registerTrackingConsumer("t", "c", .{});
    }
    var failed: usize = 0;
    for (failures) |some| {
        var at: usize = 1;
        while (true) : (at += if (some == .one) 3 else 11) {
            errdefer std.debug.print("^ {t} from allocation {d}\n", .{ some, at });
            var db = try Database.open(files.path);
            defer db.deinit();
            helper.startFailing(&db, at, some);
            const result = db.exec("insert into t values ('" ++ new_key ++ "', 2); delete from t where id = '" ++ old_key ++ "'");
            const points = helper.stopFailing(some);
            if (result) |_| {} else |err| {
                // `SqliteError` and `Constraint`: tracking stops a write or its
                // commit without a reason.
                if (err != error.SqliteError and err != error.Constraint) try testing.expectEqual(error.NoMemory, err);
                failed += 1;
            }
            // Which rows changed, and what tracking says.
            const is_new = std.mem.startsWith(u8, try text(&db, "select count(*) from t where id = '" ++ new_key ++ "'"), "1");
            const is_old = std.mem.startsWith(u8, try text(&db, "select count(*) from t where id = '" ++ old_key ++ "'"), "1");
            {
                var page = try db.readTrackingPage(testing.allocator, "t", "c", null, .{});
                defer page.deinit();
                try testing.expectEqual(@as(usize, @intFromBool(is_new)) + @intFromBool(!is_old), page.entries.len);
                for (page.entries) |entry| {
                    const key = entry.key[0].text;
                    try testing.expect((is_new and std.mem.eql(u8, key, new_key)) or (!is_old and std.mem.eql(u8, key, old_key)));
                }
            }
            try db.exec("delete from t; insert into t values ('" ++ old_key ++ "', 1)");
            var page = try db.readTrackingPage(testing.allocator, "t", "c", null, .{});
            defer page.deinit();
            try db.acknowledgeTracking("t", "c", page.ack_revision);
            if (points < at) break;
        }
    }
    return failed;
}

test "tracking a UTF-16 table keeps the right keys or fails (#912)" {
    try helper.memory.install();
    var files: Files = undefined;
    try files.init("UTF-16le");
    defer files.deinit();
    try testing.expect(try tracked(&files) != 0);
}

test "a refused split names the encoding of a UTF-16 database (#912)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var files: Files = undefined;
    try files.init("UTF-16le");
    defer files.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store = try test_support.testingDbPath(&buffer, &files.tmp.sub_path, "store.zova");
    var db = try Database.open(files.path);
    defer db.deinit();
    try testing.expectError(error.SqliteError, db.splitVectorStore(store));
    try testing.expect(std.mem.indexOf(u8, zova.takeErrorDetail(error.SqliteError).?, "UTF-16le") != null);
    try testing.expect(try db.hasVector("punkte", "eins"));
}

test "the tests of #912 notice an empty text" {
    if (!cwal.hooks) return error.SkipZigTest;
    try helper.memory.install();
    var files: Files = undefined;
    try files.init("UTF-16le");
    defer files.deinit();
    cwal.fault.mutate = "row-text-unready";
    defer cwal.fault.mutate = "";
    if (reads(&files)) |_| return error.NotNoticed else |_| {}
}
