//! Several write statements that are open together, inside one transaction
//! (#841): they may end in any order, and a statement or savepoint that is
//! undone later takes no other rows with it. With random orders for #839 and
//! #841 together. On files, in a bound store and in memory. Built with CWAL's
//! test hooks (build.zig: test-cwal-membership).

const std = @import("std");
const sqlite = @import("sqlite.zig");
const zova = @import("zova.zig");
const membership = @import("database_cwal_membership_tests.zig");
const beside_write = @import("database_cwal_begin_beside_write_tests.zig");

const c = sqlite.c;
const Case = beside_write.Case;
const Place = beside_write.Place;
const autocommit = beside_write.autocommit;
const setMutation = membership.setMutation;

/// How the transaction starts, `none` in autocommit mode.
const Start = enum { none, begin, begin_immediate, savepoint };
/// What runs between the ends of the two writes.
const Between = enum { nothing, failing_insert, insert };
const After = enum { nothing, failing_insert, savepoint };

/// Whether every row is saved after two writes that were open together.
fn saved(place: Place, start: Start, first_ends_first: bool, between: Between, after: After) !bool {
    var case: Case = undefined;
    try case.init(place);
    defer case.deinit();
    const db = &case.db;
    switch (start) {
        .none => {},
        .begin => try db.begin(),
        .begin_immediate => try db.exec("begin immediate"),
        .savepoint => try db.exec("savepoint outer_one"),
    }
    var writes = [2]sqlite.Statement{ undefined, undefined };
    writes[0] = try case.open("insert into other values (20), (21) returning id");
    writes[1] = try case.open("insert into @ values (30, 1), (31, 1) returning id");
    try writes[@intFromBool(!first_ends_first)].finalize();
    switch (between) {
        .nothing => {},
        .failing_insert => try std.testing.expectError(error.Constraint, case.run("insert into @ values (60, 1), (1, 1)")),
        .insert => try case.run("insert into @ values (60, 1), (61, 1)"),
    }
    try writes[@intFromBool(first_ends_first)].finalize();
    try case.run("insert into @ values (100, 1)");
    try case.run("insert into @ values (101, 1)");
    switch (after) {
        .nothing => {},
        .failing_insert => try std.testing.expectError(error.Constraint, case.run("insert into @ values (40, 1), (1, 1)")),
        .savepoint => {
            try db.exec("savepoint s");
            try case.run("insert into @ values (50, 1)");
            try db.exec("rollback to s; release s");
        },
    }
    switch (start) {
        .none => {},
        .begin, .begin_immediate => try db.commit(),
        .savepoint => try db.exec("release outer_one"),
    }
    const rows = try case.holds(if (between == .insert) "1 30 31 60 61 100 101" else "1 30 31 100 101");
    case.table = "other";
    return try case.holds("1 2 3 20 21") and rows;
}

/// The number of combinations that lose rows, and of all.
fn lost() !struct { usize, usize } {
    var count: [2]usize = .{ 0, 0 };
    for (std.enums.values(Place)) |place| for (std.enums.values(Start)) |start| for ([_]bool{ true, false }) |first| {
        for (std.enums.values(Between)) |between| for (std.enums.values(After)) |after| {
            errdefer std.debug.print("{t}, {t}, the first write ends first {}, {t}, {t}\n", .{ place, start, first, between, after });
            count[1] += 1;
            if (try saved(place, start, first, between, after)) continue;
            count[0] += 1;
        };
    };
    return .{ count[0], count[1] };
}

test "#841: two writes that are open together keep their rows in either order of ending" {
    try std.testing.expectEqual(.{ 0, 216 }, try lost());
}

test "#841: three writes that end in any order, with one that fails beside them" {
    const orders = [6][3]u2{ .{ 0, 1, 2 }, .{ 0, 2, 1 }, .{ 1, 0, 2 }, .{ 1, 2, 0 }, .{ 2, 0, 1 }, .{ 2, 1, 0 } };
    for (std.enums.values(Place)) |place| for (orders) |order| for (0..4) |fails_at| {
        var case: Case = undefined;
        try case.init(place);
        defer case.deinit();
        errdefer std.debug.print("{t}, order {any}, a write fails after {d} ends\n", .{ place, order, fails_at });
        try case.db.begin();
        var writes: [3]sqlite.Statement = undefined;
        writes[0] = try case.open("insert into @ values (20, 1), (21, 1) returning id");
        writes[1] = try case.open("insert into other values (30), (31) returning id");
        writes[2] = try case.open("insert into @ values (40, 1), (41, 1) returning id");
        for (0..4) |ended| {
            if (ended == fails_at) try std.testing.expectError(error.Constraint, case.run("insert into @ values (60, 1), (1, 1)"));
            if (ended < 3) try writes[order[ended]].finalize();
        }
        try case.db.commit();
        try std.testing.expect(try case.holds("1 20 21 40 41"));
        case.table = "other";
        try std.testing.expect(try case.holds("1 2 3 30 31"));
    };
}

test "#841: a write that a rollback ended takes nothing from the next transaction" {
    for (std.enums.values(Place)) |place| for ([_]bool{ false, true }) |ends_late| {
        var case: Case = undefined;
        try case.init(place);
        defer case.deinit();
        errdefer std.debug.print("{t}, it ends late {}\n", .{ place, ends_late });
        try case.db.begin();
        var old = try case.open("insert into @ values (20, 1), (21, 1) returning id");
        try case.db.rollback();
        try case.db.begin();
        var write = try case.open("insert into @ values (30, 1), (31, 1) returning id");
        // SQLite may report that it was aborted.
        if (!ends_late) old.finalize() catch {};
        try case.run("insert into @ values (100, 1), (101, 1)");
        try std.testing.expectError(error.Constraint, case.run("insert into @ values (60, 1), (1, 1)"));
        try write.finalize();
        if (ends_late) old.finalize() catch {};
        try std.testing.expectError(error.Constraint, case.run("insert into @ values (60, 1), (1, 1)"));
        try case.db.commit();
        try std.testing.expect(try case.holds("1 30 31 100 101"));
    };
}

test "#841: change tracking keeps the keys of the rows that are saved" {
    for ([_]Place{ .memory, .file }) |place| for ([_]bool{ true, false }) |first| for ([_]usize{ 1, 1 << 20 }) |bytes| {
        var case: Case = undefined;
        try case.init(place);
        defer case.deinit();
        errdefer std.debug.print("{t}, the first write ends first {}, {d} bytes\n", .{ place, first, bytes });
        try case.db.trackTable("t", .{ .keys = 1_000_000, .bytes = 1_000_000_000 });
        _ = try case.db.registerTrackingConsumer("t", "reader", .{});
        case.db.tracker.?.acc.flush_bytes = bytes;
        try case.db.begin();
        var writes: [2]sqlite.Statement = undefined;
        writes[0] = try case.open("insert into t values (20, 1), (21, 1) returning id");
        writes[1] = try case.open("insert into t values (30, 1), (31, 1) returning id");
        try writes[@intFromBool(!first)].finalize();
        try case.run("insert into t values (60, 1), (61, 1)");
        try writes[@intFromBool(first)].finalize();
        try case.work(.insert);
        try case.db.commit();
        try std.testing.expect(try case.holds("1 20 21 30 31 60 61 100 101 102 103 104"));
        var page = try case.db.readTrackingPage(std.testing.allocator, "t", "reader", null, .{ .limit = 100 });
        defer page.deinit();
        try std.testing.expectEqual(@as(usize, 11), page.entries.len);
    };
}

var changed_rows: usize = 0;

/// SQLite adds a write's rows to its own count only when the write ends.
fn countRow(_: ?*anyopaque, _: c_int, _: [*c]const u8, _: [*c]const u8, _: c.sqlite3_int64) callconv(.c) void {
    changed_rows += 1;
}

/// What a write may not move once it has returned a row: the pages of main and
/// TEMP, the number of rows changed, and the open foreign key violations.
const State = struct {
    main: u64,
    temp: u64,
    changed_rows: usize,
    violations: c_int,

    fn of(db: *zova.Database) !State {
        const handle = db.sqlite_db.handle;
        var now: c_int = 0;
        var highest: c_int = 0;
        if (c.sqlite3_db_status(handle, c.SQLITE_DBSTATUS_DEFERRED_FKS, &now, &highest, 0) != c.SQLITE_OK) return error.SqliteError;
        return .{ .main = try pages(handle, "main"), .temp = try pages(handle, "temp"), .changed_rows = changed_rows, .violations = now };
    }

    fn pages(handle: *c.sqlite3, schema: [*:0]const u8) !u64 {
        var size: c.sqlite3_int64 = 0;
        const image = c.sqlite3_serialize(handle, schema, &size, 0) orelse return error.SqliteError;
        defer c.sqlite3_free(image);
        return std.hash.Wyhash.hash(0, image[0..@intCast(size)]);
    }
};

const every_table =
    \\create table log(id integer primary key, what);
    \\create temp table seen(id integer primary key, what);
    \\create table a(id integer primary key autoincrement, v unique, w);
    \\create index a_w on a(w);
    \\create trigger a_before before insert on a begin insert into log(what) values ('before'); end;
    \\create trigger a_after after insert on a begin insert into log(what) values (new.id); end;
    \\create temp trigger a_seen after insert on main.a begin insert into seen(what) values (new.id); end;
    \\create trigger a_update after update on a begin insert into log(what) values (old.id); end;
    \\create trigger a_delete after delete on a begin insert into log(what) values (old.id); end;
    \\insert into a(v, w) values (1, 1), (2, 2), (3, 3), (4, 4);
    \\create table w(k text primary key, v) without rowid;
    \\insert into w values ('a', 1), ('b', 2), ('c', 3);
    \\create table parent(id integer primary key);
    \\create table child(id integer primary key, p references parent on delete cascade deferrable initially deferred);
    \\insert into parent values (1), (2);
    \\insert into child values (1, 1), (2, 2), (3, 1);
    \\create view both as select id, v from a;
    \\create trigger both_insert instead of insert on both begin insert into a(v) values (new.v); insert into log(what) values (new.v); end;
    \\create virtual table docs using fts5(body);
    \\insert into docs(rowid, body) values (1, 'one');
    \\create virtual table boxes using rtree(id, low, high);
    \\insert into boxes values (1, 0, 1);
;

/// Each returns at least two rows.
const returning = [_][:0]const u8{
    "insert into a(v, w) values (10, 1), (11, 2), (12, 3) returning id",
    "insert into a(v, w) select v + 100, w from a returning id, (select count(*) from log)",
    "insert into a(v, w) values (1, 7), (20, 8), (2, 9) on conflict(v) do update set w = excluded.w returning id",
    "insert into a(v, w) values (1, 7), (20, 8), (21, 9) on conflict do nothing returning id",
    "replace into a(v, w) values (1, 7), (2, 8), (30, 9) returning id",
    "update a set v = v + 100, w = 0 returning id, v",
    "update a set id = id + 100 where w > 1 returning id",
    "update a set w = w.v from w where a.w = w.v returning a.id",
    "update or replace a set v = 5 where id < 4 returning id",
    "delete from a where id < 4 returning v",
    "delete from a returning v",
    "insert into w values ('d', 1), ('e', 2) returning k",
    "update w set k = k || 'x' returning k",
    "delete from w returning v",
    "insert into child values (10, 77), (11, 78), (12, 1) returning id",
    "update child set p = 99 returning id",
    "delete from parent returning id",
    "insert into both(v) values (40), (41) returning v",
    "insert into seen(what) values (1), (2) returning id",
    "insert into docs(rowid, body) values (10, 'ten'), (11, 'eleven') returning rowid",
    "insert into boxes values (10, 0, 1), (11, 2, 3) returning id",
    "insert into t values (10, 1), (11, 1) returning id",
    "update t set id = id + 50 returning id",
};

// All of #841 rests on this: a write that has returned a row has nothing left
// to undo. If a new SQLite version changes it, this fails.
test "#841: a write has made all its changes when it returns its first row" {
    for ([_]Place{ .memory, .file }) |place| {
        var case: Case = undefined;
        try case.init(place);
        defer case.deinit();
        const db = &case.db;
        try db.exec("pragma foreign_keys = on");
        try db.exec(every_table);
        try case.run("insert into t values (2, 1)");
        try db.trackTable("t", .{ .keys = 1_000_000, .bytes = 1_000_000_000 });
        _ = try db.registerTrackingConsumer("t", "reader", .{});
        _ = c.sqlite3_update_hook(db.sqlite_db.handle, countRow, null);
        for (returning) |sql| for ([_]bool{ false, true }) |another_first| {
            errdefer std.debug.print("{t}, another write starts first {}: {s}\n", .{ place, another_first, sql });
            try db.begin();
            const before = try State.of(db);
            var write = try db.prepare(sql);
            try std.testing.expectEqual(.row, try write.step());
            // The write's savepoint closes, and virtual tables hear of it.
            if (another_first) try db.exec("update other set id = id where 0");
            const after = try State.of(db);
            try std.testing.expect(!std.meta.eql(before, after));
            var rows: usize = 1;
            while (try write.step() == .row) : (rows += 1) try std.testing.expectEqual(after, try State.of(db));
            try write.finalize();
            try std.testing.expect(rows >= 2);
            try std.testing.expectEqual(after, try State.of(db));
            try db.rollback();
        };
    }
}

test "#841: a write that is refused is refused before its first row" {
    var case: Case = undefined;
    try case.init(.file);
    defer case.deinit();
    const db = &case.db;
    try db.exec("pragma foreign_keys = on; create table strict_child(id integer primary key, p references other)");
    try db.exec("create table checked(id integer primary key, v check(v < 5)); create trigger no after insert on checked when new.v = 4 begin select raise(abort, 'no'); end");
    try db.begin();
    for ([_][:0]const u8{
        "insert into strict_child values (1, 1), (2, 2), (3, 99) returning id",
        "insert into checked values (1, 1), (2, 9) returning id",
        "insert into checked values (1, 1), (2, 4) returning id",
        "insert into checked values (1, 1), (1, 1) returning id",
    }) |sql| {
        errdefer std.debug.print("{s}\n", .{sql});
        var write = try db.prepare(sql);
        try std.testing.expectError(error.Constraint, write.step());
        write.finalize() catch {};
    }
    try db.commit();
}

/// Two writes on a table of their own kind, open together, with one that fails.
fn virtualTables(case: *Case, first_ends_first: bool, flush_bytes: usize) !void {
    const db = &case.db;
    try db.exec("create virtual table docs using fts5(body); create virtual table boxes using rtree(id, low, high)");
    try db.trackTable("t", .{ .keys = 1_000_000, .bytes = 1_000_000_000 });
    _ = try db.registerTrackingConsumer("t", "reader", .{});
    db.tracker.?.acc.flush_bytes = flush_bytes;
    const kinds = [3][5][:0]const u8{
        .{
            "insert into docs(rowid, body) values (10, 'word'), (11, 'word') returning rowid",
            "insert into docs(rowid, body) values (20, 'word'), (21, 'word') returning rowid",
            "insert into docs(rowid, body) values (30, 'word'), (10, 'word')",
            "insert into docs(rowid, body) values (40, 'word'), (41, 'word')",
            "select count(*) from docs where docs match 'word'",
        },
        .{
            "insert into boxes values (10, 0, 1), (11, 0, 1) returning id",
            "insert into boxes values (20, 0, 1), (21, 0, 1) returning id",
            "insert into boxes values (30, 0, 1), (10, 0, 1)",
            "insert into boxes values (40, 0, 1), (41, 0, 1)",
            "select count(*) from boxes where low < 1 and rtreecheck('boxes') = 'ok'",
        },
        .{
            "insert into t values (10, 1), (11, 1) returning id",
            "insert into t values (20, 1), (21, 1) returning id",
            "insert into t values (30, 1), (10, 1)",
            "insert into t values (40, 1), (41, 1)",
            "select count(*) from t where id > 1",
        },
    };
    try db.begin();
    // The six writes are open together: each kind joins the transaction
    // before, between and after the others.
    var writes: [6]sqlite.Statement = undefined;
    for (&writes, 0..) |*write, i| write.* = try case.open(kinds[i % 3][i / 3]);
    for (0..writes.len) |i| {
        try writes[if (first_ends_first) i else writes.len - 1 - i].finalize();
        for (kinds) |kind| try std.testing.expectError(error.Constraint, db.exec(kind[2]));
        if (i == 2) for (kinds) |kind| try db.exec(kind[3]);
    }
    try db.exec("savepoint s; insert into docs(rowid, body) values (50, 'word'); insert into t values (50, 1)");
    try db.exec("rollback to s; release s");
    try db.commit();
    for (kinds) |kind| {
        var count = try case.open(kind[4]);
        defer count.finalize() catch {};
        try std.testing.expectEqual(@as(i64, 6), count.columnInt64(0));
    }
    // Compares the index with the rows.
    try db.exec("insert into docs(docs) values ('integrity-check')");
    var page = try db.readTrackingPage(std.testing.allocator, "t", "reader", null, .{ .limit = 100 });
    defer page.deinit();
    try std.testing.expectEqual(@as(usize, 6), page.entries.len);
}

test "#841: full-text, R-Tree and tracked tables follow the savepoints that close early" {
    for ([_]Place{ .memory, .file }) |place| for ([_]bool{ true, false }) |first| for ([_]usize{ 1, 48, 1 << 20 }) |flush_bytes| {
        errdefer std.debug.print("{t}, the first write ends first {}, keys written at {d} bytes\n", .{ place, first, flush_bytes });
        var case: Case = undefined;
        try case.init(place);
        defer case.deinit();
        try virtualTables(&case, first, flush_bytes);
    };
}

const BesideFirst = enum { nothing, query, write };

/// `arm(id)`, called by the last trigger of each new row: when the write has
/// buffered its last key, so that only closing its savepoint writes the keys
/// to the log, and fails.
const Arm = struct {
    var db: ?*zova.Database = null;

    fn call(ctx: ?*c.sqlite3_context, _: c_int, values: [*c]?*c.sqlite3_value) callconv(.c) void {
        const id = c.sqlite3_value_int64(values[0]);
        if (id == 21) {
            db.?.tracker.?.acc.flush_bytes = 1;
            db.?.tracker.?.acc.fail_next_flush = true;
        }
        c.sqlite3_result_int64(ctx, id);
    }
};

/// Whether a write whose savepoint does not close at its first row leaves
/// nothing behind, and only a caller's transaction needs a rollback.
fn firstRowFails(place: Place, inside: bool, beside: BesideFirst) !bool {
    var case: Case = undefined;
    try case.init(place);
    defer case.deinit();
    const db = &case.db;
    Arm.db = db;
    defer Arm.db = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_create_function_v2(db.sqlite_db.handle, "arm", 1, c.SQLITE_UTF8 | c.SQLITE_INNOCUOUS, null, Arm.call, null, null, null));
    // Before the tracker's triggers, so it runs after them.
    try db.exec("create trigger last after insert on t begin select arm(new.id); end");
    try db.trackTable("t", .{ .keys = 1_000_000, .bytes = 1_000_000_000 });
    _ = try db.registerTrackingConsumer("t", "reader", .{});
    if (inside) {
        try db.begin();
        try case.run("insert into t values (10, 1)");
    }
    var other: ?sqlite.Statement = switch (beside) {
        .nothing => null,
        .query => try case.open("select id from other"),
        .write => try case.open("insert into other values (30), (31) returning id"),
    };
    var write = try db.prepare("insert into t values (20, 1), (21, 1) returning id");
    if (write.step()) |_| return error.TestUnexpectedResult else |err| try std.testing.expect(err != error.Conflict);
    try std.testing.expect(!db.tracker.?.acc.fail_next_flush);
    write.finalize() catch {};
    var gone = autocommit(db);
    if (inside and place != .memory) gone = gone and if (case.run("insert into other values (32)")) false else |err| err == error.Conflict;
    if (other) |*statement| {
        const next = statement.step();
        if (beside == .write) gone = gone and if (next) |_| false else |err| err == @as(anyerror, if (place == .memory) error.SqliteError else error.Conflict);
        statement.finalize() catch {};
    }
    if (inside) db.rollback() catch {};
    gone = gone and try case.holds("1");
    try case.run("insert into t values (40, 1)");
    gone = gone and try case.holds("1 40");
    case.table = "other";
    return gone and try case.holds("1 2 3");
}

test "#841 and #924: a virtual table that fails at the first row of a write takes everything with it" {
    for ([_]bool{ false, true }) |mutated| for ([_]Place{ .memory, .file }) |place| for ([_]bool{ false, true }) |inside| for ([_]BesideFirst{ .nothing, .query, .write }) |beside| {
        // Alone outside a transaction it has no savepoint.
        if (!inside and beside == .nothing) continue;
        setMutation(if (mutated) "open-write-fails-alone" else "");
        defer setMutation("");
        errdefer std.debug.print("{t}, inside a transaction {}, beside {t}, mutated {}\n", .{ place, inside, beside, mutated });
        // Without a transaction, SQLite undoes the only open write by itself.
        // On files, an open query has one.
        const alone = place == .memory and !inside and beside == .query;
        const gone = try firstRowFails(place, inside, beside);
        try std.testing.expectEqual(!mutated or alone, gone);
    };
}

const Rows = std.StaticBitSet(512);

/// Random calls against one database, and the rows that must be there.
const Random = struct {
    case: Case,
    second: ?zova.Database,
    random: std.Random,
    writes: [5]sqlite.Statement = undefined,
    open: usize = 0,
    query: ?sqlite.Statement = null,
    rows: Rows = .empty,
    before: Rows = .empty,
    savepoint: ?Rows = null,
    /// No write was open when the transaction began.
    whole: bool = false,
    next: u32 = 2,
    log: [4096]u8 = undefined,
    logged: usize = 0,

    fn note(self: *Random, comptime format: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(self.log[self.logged..], format ++ "\n", args) catch return;
        self.logged += text.len;
    }

    fn ids(self: *Random, count: u32) u32 {
        defer self.next += count;
        return self.next;
    }

    fn sql(self: *Random, buffer: *[160]u8, comptime format: []const u8, args: anytype) ![:0]const u8 {
        var text: [160]u8 = undefined;
        return self.case.sql(try std.fmt.bufPrint(&text, format, args), buffer);
    }

    /// Whether the call did its work. It may also be refused as busy, and
    /// has changed nothing then.
    fn did(result: anyerror!void) !bool {
        result catch |err| return if (err == error.Busy) false else err;
        return true;
    }

    fn insert(self: *Random, count: u32) !void {
        const first = self.ids(count);
        for (first..first + count) |id| self.rows.set(id);
    }

    fn step(self: *Random) !void {
        const db = &self.case.db;
        var buffer: [160]u8 = undefined;
        const in_transaction = !autocommit(db);
        switch (self.random.uintLessThan(u32, 13)) {
            0, 1 => if (!in_transaction) {
                const how = self.random.uintLessThan(u32, 3);
                const ok = try did(switch (how) {
                    0 => db.begin(),
                    1 => db.beginImmediate(),
                    else => db.exec("select 1; begin"),
                });
                self.note("begin {d}: {}", .{ how, ok });
                if (!ok) return;
                self.whole = self.open == 0;
                self.before = self.rows;
            },
            2, 3, 4 => if (self.open < self.writes.len) {
                const fails = self.random.uintLessThan(u32, 5) == 0;
                const id = self.next;
                var write = try db.prepare(try self.sql(&buffer, "insert into @ values ({d}, 1), ({d}, 1), ({d}, 1) returning id", .{ id, id + 1, if (fails) 1 else id + 2 }));
                if (write.step()) |result| {
                    try std.testing.expect(result == .row and !fails);
                    self.note("write {d} opens", .{id});
                    self.writes[self.open] = write;
                    self.open += 1;
                    try self.insert(3);
                } else |err| {
                    self.note("write {d} fails: {t}", .{ id, err });
                    write.finalize() catch {};
                    if (err != error.Busy and !(fails and err == error.Constraint)) return err;
                    self.next += 3;
                }
            },
            5, 6, 7 => if (self.open > 0) {
                const i = self.random.uintLessThan(usize, self.open);
                const steps = self.random.uintLessThan(u32, 4);
                self.note("open write {d} ends after {d} steps", .{ i, steps });
                var write = self.writes[i];
                self.open -= 1;
                self.writes[i] = self.writes[self.open];
                for (0..steps) |_| if ((write.step() catch |err| {
                    write.finalize() catch {};
                    return err;
                }) == .done) break;
                try write.finalize();
            },
            8 => {
                const id = self.ids(2);
                const more = self.random.boolean();
                const result = db.exec(try if (more)
                    self.sql(&buffer, "insert into @ values ({d}, 1); insert into @ values ({d}, 1), (1, 1)", .{ id, id + 1 })
                else
                    self.sql(&buffer, "insert into @ values ({d}, 1), (1, 1)", .{id}));
                self.note("failing insert {d}, after another {}: {any}", .{ id, more, result });
                if (result) return error.TestUnexpectedResult else |err| switch (err) {
                    error.Constraint => if (more) self.rows.set(id),
                    error.Busy => {},
                    else => return err,
                }
            },
            9 => {
                const id = self.next;
                const ok = try did(db.exec(try self.sql(&buffer, "insert into @ values ({d}, 1); insert into @ values ({d}, 1)", .{ id, id + 1 })));
                self.note("two inserts {d}: {}", .{ id, ok });
                if (ok) try self.insert(2) else self.next += 2;
            },
            10 => if (in_transaction) {
                if (self.savepoint) |rows| {
                    const ok = try did(db.exec("rollback to s"));
                    self.note("rollback to s: {}", .{ok});
                    if (ok) self.rows = rows;
                } else if (self.open == 0) {
                    self.note("savepoint s", .{});
                    try db.exec("savepoint s");
                    self.savepoint = self.rows;
                }
            },
            11 => if (in_transaction and self.open == 0) {
                const keep = !self.whole or self.random.uintLessThan(u32, 3) > 0;
                self.note("transaction ends, commit {}", .{keep});
                if (keep) try db.commit() else {
                    try db.rollback();
                    self.rows = self.before;
                }
                self.savepoint = null;
            },
            else => if (self.query) |*query| {
                self.note("query ends", .{});
                try query.finalize();
                self.query = null;
            } else {
                const how: beside_write.Beside = if (in_transaction or self.open > 0) .query else .query_of_ended_transaction;
                self.note("{t} opens", .{how});
                self.query = try self.case.openBeside(how);
            },
        }
    }

    fn check(self: *Random, db: *zova.Database) !void {
        var buffer: [160]u8 = undefined;
        var statement = try db.prepare(try self.sql(&buffer, "select id from @", .{}));
        defer statement.finalize() catch {};
        var found: Rows = .empty;
        while (try statement.step() == .row) found.set(@intCast(statement.columnInt64(0)));
        if (found.eql(self.rows)) return;
        var i: usize = 0;
        while (i < Rows.bit_length) : (i += 1) {
            if (found.isSet(i) != self.rows.isSet(i)) std.debug.print("row {d}: there {}\n", .{ i, found.isSet(i) });
        }
        return error.TestUnexpectedResult;
    }

    /// 40 calls, then everything ends and the rows go.
    fn sequence(self: *Random) !void {
        self.logged = 0;
        errdefer std.debug.print("{s}", .{self.log[0..self.logged]});
        for (0..40) |_| {
            try self.step();
            try self.check(&self.case.db);
        }
        while (self.open > 0) {
            self.open -= 1;
            try self.writes[self.open].finalize();
        }
        if (self.query) |*query| try query.finalize();
        self.query = null;
        if (!autocommit(&self.case.db)) try self.case.db.commit();
        self.savepoint = null;
        try self.check(&self.case.db);
        if (self.second) |*second| try self.check(second);
        try self.case.run("delete from @ where id > 1");
        self.rows = .empty;
        self.rows.set(1);
        self.next = 2;
    }
};

/// The first sequence that goes wrong, or null.
fn wrongSequence(place: Place, count: usize) !?usize {
    var prng = std.Random.DefaultPrng.init(841);
    var random: Random = .{ .case = undefined, .second = null, .random = prng.random() };
    try random.case.init(place);
    defer random.case.deinit();
    if (place != .memory) random.second = try zova.Database.open(try random.case.dir.path("main.zova"));
    defer if (random.second) |*second| second.deinit();
    random.rows.set(1);
    for (0..count) |i| random.sequence() catch |err| {
        std.debug.print("{t}, sequence {d}: {t}\n", .{ place, i, err });
        for (random.writes[0..random.open]) |*write| write.finalize() catch {};
        if (random.query) |*query| query.finalize() catch {};
        return i;
    };
    return null;
}

test "#839 and #841: random orders leave exactly the rows that were written and not undone" {
    try std.testing.expectEqual(null, try wrongSequence(.memory, 1500));
    try std.testing.expectEqual(null, try wrongSequence(.file, 500));
    try std.testing.expectEqual(null, try wrongSequence(.store, 500));
}

/// How an open write fails after its first row.
const Late = enum { step, reset, finalize };
/// What else is open or has run when it does.
const Around = enum {
    nothing,
    write_ended,
    write_open,
    /// It was open at the `begin`, alone or with another write.
    begun_after,
    begun_after_two,
    begun_after_immediate,
};

/// The rows after an open write runs out of memory: none of its own, and
/// nothing at all of the transaction it is in. False if any is there. Outside
/// one, the write reports its own error and what follows is saved.
fn undone(place: Place, late: Late, around: Around, inside: bool) !bool {
    var case: Case = undefined;
    try case.init(place);
    defer case.deinit();
    const db = &case.db;
    const begun_after = switch (around) {
        .nothing, .write_ended, .write_open => false,
        else => true,
    };
    if (inside) {
        try db.begin();
        try case.run("insert into @ values (10, 1)");
    }
    var write = try case.open("insert into @ values (20, 1), (21, 1) returning id, randomblob((id - 19) * 100000)");
    var other: ?sqlite.Statement = switch (around) {
        .write_open, .begun_after_two => try case.open("insert into @ values (30, 1), (31, 1) returning id"),
        else => null,
    };
    switch (around) {
        .nothing, .write_open => {},
        .write_ended => try case.run("insert into @ values (30, 1), (31, 1)"),
        .begun_after, .begun_after_two => try db.begin(),
        .begun_after_immediate => try db.exec("begin immediate"),
    }
    if (begun_after) try case.run("insert into @ values (11, 1)");
    // Enough to undo a write alone, not for a value of 100,000 bytes.
    _ = c.sqlite3_hard_heap_limit64(c.sqlite3_memory_used() + 60_000);
    if (late != .step) _ = c.sqlite3_column_text(write.handle, 1);
    const failed: anyerror!void = switch (late) {
        .step => if (write.step()) |_| {} else |err| err,
        .reset => write.reset(),
        .finalize => write.finalize(),
    };
    noMemoryLimit();
    try std.testing.expectError(error.NoMemory, failed);
    if (late != .finalize) try write.finalize();

    const lost_error: anyerror = if (place == .memory) error.SqliteError else error.Conflict;
    const transaction = inside or begun_after;
    var honest = true;
    if (transaction) {
        const next: anyerror!void = case.run("insert into @ values (40, 1)");
        if (place != .memory) honest = if (next) false else |err| err == error.Conflict;
        if (other) |*statement| {
            honest = honest and if (statement.step()) |_| false else |err| err == lost_error;
            statement.finalize() catch {};
            other = null;
        }
        honest = honest and if (db.commit()) false else |err| err == lost_error;
        db.rollback() catch {};
        // In memory the later write ran by itself, as in SQLite.
        const rows = try case.holds(if (place == .memory) "1 40" else "1");
        try case.run("insert into @ values (50, 1)");
        return honest and rows;
    }
    try case.run("insert into @ values (40, 1)");
    if (other) |*statement| honest = if (statement.finalize()) false else |err| err == lost_error;
    return try case.holds("1 40") and honest;
}

/// The number of cases that keep a row of a failed write, and of all.
fn halfSaved() !struct { usize, usize } {
    var count: [2]usize = .{ 0, 0 };
    for (std.enums.values(Place)) |place| for (std.enums.values(Late)) |late| for (std.enums.values(Around)) |around| for ([_]bool{ false, true }) |inside| {
        if (inside and @backingInt(around) >= @backingInt(Around.begun_after)) continue;
        errdefer std.debug.print("{t}, fails in {t}, {t}, inside a transaction {}\n", .{ place, late, around, inside });
        count[1] += 1;
        if (try undone(place, late, around, inside)) continue;
        count[0] += 1;
    };
    return .{ count[0], count[1] };
}

test "#841 and #924: an open write that runs out of memory takes everything with it" {
    try std.testing.expectEqual(.{ 0, 81 }, try halfSaved());
}

test "#841: the test sees rows of a write that failed" {
    setMutation("open-write-fails-alone");
    defer setMutation("");
    // All but the last one open outside a transaction, with which SQLite undoes
    // the others itself.
    try std.testing.expectEqual(.{ 63, 81 }, try halfSaved());
}

test "#841: the test sees an open write that hides its loss" {
    setMutation("open-write-loss-unnoticed");
    defer setMutation("");
    const result = try halfSaved();
    try std.testing.expect(result[0] != 0);
}

/// Whether a write that is open while another one fails says that its rows are
/// gone, and what was written since is saved.
fn lossTold(place: Place, inside: bool, close_early: bool, write_after: bool) !bool {
    var case: Case = undefined;
    try case.init(place);
    defer case.deinit();
    const db = &case.db;
    if (inside) try db.begin();
    var write = try case.open("insert into @ values (30, 1), (31, 1) returning id");
    // One row: SQLite cannot undo it alone.
    var failing = try db.prepare("insert into other values (90 + 0 * length(randomblob(100000)))");
    _ = c.sqlite3_hard_heap_limit64(1);
    const failed = failing.step();
    noMemoryLimit();
    try std.testing.expectError(error.NoMemory, failed);
    try failing.finalize();
    if (write_after and !inside) try case.run("insert into @ values (40, 1)");
    var end: anyerror!void = {};
    if (!close_early) while (write.step()) |step| {
        if (step == .done) break;
    } else |err| {
        end = err;
    };
    write.finalize() catch |err| {
        end = err;
    };
    db.rollback() catch {};
    if (!try case.holds(if (write_after and !inside) "1 40" else "1")) return false;
    // The next transaction is not a part of it.
    try db.begin();
    try case.run("insert into @ values (50, 1)");
    try db.commit();
    return if (end) false else |err| err == @as(anyerror, if (place == .memory) error.SqliteError else error.Conflict);
}

/// Setting the hard limit lowers the soft one too, which would then keep the
/// page cache of every later test empty.
fn noMemoryLimit() void {
    _ = c.sqlite3_hard_heap_limit64(0);
    _ = c.sqlite3_soft_heap_limit64(0);
}

fn hiddenLosses() !usize {
    var count: usize = 0;
    for (std.enums.values(Place)) |place| for (0..8) |bits| {
        errdefer std.debug.print("{t}, {b:0>3}\n", .{ place, bits });
        if (!try lossTold(place, bits & 1 != 0, bits & 2 != 0, bits & 4 != 0)) count += 1;
    };
    return count;
}

test "#841: a write whose rows another failure rolled back does not end well" {
    try std.testing.expectEqual(0, try hiddenLosses());
    setMutation("open-write-loss-unnoticed");
    defer setMutation("");
    try std.testing.expect(try hiddenLosses() >= 8);
}

test "#841: a lost write takes nothing from the transaction that follows" {
    for (std.enums.values(Place)) |place| for ([_][]const u8{ "insert", "insert or rollback", "insert or fail" }) |verb| for ([_]bool{ false, true }) |stepped| {
        errdefer std.debug.print("{t}, {s}, stepped {}\n", .{ place, verb, stepped });
        var case: Case = undefined;
        try case.init(place);
        defer case.deinit();
        const db = &case.db;
        try db.begin();
        var text: [80]u8 = undefined;
        var write = try case.open(try std.fmt.bufPrint(&text, "{s} into @ values (30, 1), (31, 1) returning id", .{verb}));
        var failing = try db.prepare("insert into other values (90 + 0 * length(randomblob(100000)))");
        _ = c.sqlite3_hard_heap_limit64(1);
        const failed = failing.step();
        noMemoryLimit();
        try std.testing.expectError(error.NoMemory, failed);
        try failing.finalize();
        db.rollback() catch {};
        try db.begin();
        try case.run("insert into @ values (40, 1)");
        if (stepped) if (write.step()) |_| return error.TestUnexpectedResult else |_| {};
        write.finalize() catch {};
        try std.testing.expect(!autocommit(db));
        try case.run("insert into @ values (41, 1)");
        try db.commit();
        try std.testing.expect(try case.holds("1 40 41"));
    };
}

test "#924: a schema change that an open statement stands in the way of is refused, and nothing is lost" {
    const insert = "insert into @ values (20, 1), (21, 1) returning id";
    const query = "select id from @ where id < 100";
    const Change = struct { sql: []const u8, beside: []const u8, refused: bool };
    for (std.enums.values(Place)) |place| for ([_]bool{ false, true }) |inside| for ([_]Change{
        .{ .sql = "alter table @ add column s", .beside = insert, .refused = true },
        .{ .sql = "alter table @ add column s", .beside = query, .refused = false },
        .{ .sql = "alter table other add column s", .beside = insert, .refused = false },
        .{ .sql = "alter table @ drop column r", .beside = insert, .refused = true },
        .{ .sql = "alter table @ drop column r", .beside = query, .refused = true },
        .{ .sql = "alter table @ rename column r to s", .beside = insert, .refused = false },
        .{ .sql = "drop table other", .beside = insert, .refused = true },
        .{ .sql = "drop table other", .beside = query, .refused = true },
        .{ .sql = "create index made on other(id)", .beside = insert, .refused = false },
        .{ .sql = "create table made(x)", .beside = insert, .refused = false },
    }) |change| {
        errdefer std.debug.print("{t}, inside a transaction {}, {s}, beside {s}\n", .{ place, inside, change.sql, change.beside });
        var case: Case = undefined;
        try case.init(place);
        defer case.deinit();
        const db = &case.db;
        if (inside) try db.begin();
        try case.run("insert into @ values (10, 1)");
        var open = try case.open(change.beside);
        if (change.refused) try std.testing.expectError(error.Locked, case.run(change.sql)) else try case.run(change.sql);
        // The open statement and the transaction go on.
        try std.testing.expectEqual(.row, try open.step());
        try std.testing.expectEqual(.done, try open.step());
        try open.finalize();
        try std.testing.expectEqual(!inside, autocommit(db));
        if (inside) try db.commit();
        try std.testing.expect(try case.holds(if (change.beside.ptr == insert.ptr) "1 10 20 21" else "1 10"));
        // Once the statement has ended, the change works.
        if (change.refused) try case.run(change.sql);
    };
}
