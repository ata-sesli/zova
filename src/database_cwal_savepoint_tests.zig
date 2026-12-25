//! Savepoints on a CWAL handle (#732): each `savepoint`, `rollback to` and
//! `release` does what it does in plain SQLite, whatever names they repeat,
//! and a release that is refused never lets a later commit report success
//! for writes that are gone. Built with CWAL's test hooks (build.zig:
//! test-cwal-membership-2).

const std = @import("std");
const zova = @import("zova.zig");
const membership = @import("database_cwal_membership_tests.zig");
const sqlite = @import("sqlite.zig");
const cwal = @import("cwal/cwal.zig");
const statements = @import("database_cwal_open_statement_tests.zig");

const Database = zova.Database;
const Pair = statements.Pair;
const testing = std.testing;

/// A set (or main alone, or plain SQLite in memory) that runs the calls of
/// one sequence, and the rows they leave.
const Side = struct {
    z: ?*Database = null,
    db: *sqlite.Database,
    store: bool,
    /// Savepoints and rollbacks go through SQL text.
    text: bool = false,
    query: ?sqlite.Statement = null,

    const Op = enum { sp_a, sp_c, to_a, to_c, rel_a, rel_c };

    fn call(self: *Side, op: Op) anyerror!void {
        const name = switch (op) {
            .sp_a, .to_a, .rel_a => "a",
            .sp_c, .to_c, .rel_c => "c",
        };
        if (self.z) |z| if (!self.text or op == .rel_a or op == .rel_c) return switch (op) {
            .sp_a, .sp_c => z.savepoint(name),
            .to_a, .to_c => z.rollbackToSavepoint(name),
            .rel_a, .rel_c => z.releaseSavepoint(name),
        };
        return self.db.exec(switch (op) {
            .sp_a => "SavePoint 'A'",
            .sp_c => "savepoint c",
            .to_a => "rollback transaction to savepoint \"a\"",
            .to_c => "rollback to C",
            .rel_a => "release a",
            .rel_c => "release c",
        });
    }

    fn open(self: *Side) bool {
        return sqlite.c.sqlite3_get_autocommit(self.db.handle) == 0;
    }

    fn write(self: *Side, n: usize) !void {
        var buf: [100]u8 = undefined;
        try self.db.exec(try std.fmt.bufPrintSentinel(&buf, "insert into r values ({d}, 'x')", .{n}, 0));
        if (self.store) try self.db.exec(try std.fmt.bufPrintSentinel(&buf, "insert into vector_store.v values ({d})", .{n}, 0));
    }

    fn rows(self: *Side, db: *sqlite.Database, buf: []u8) ![]const u8 {
        var st = try db.prepare(if (self.store)
            "select ifnull((select group_concat(n) from (select n from r order by n)), '-') || '/' || ifnull((select group_concat(a) from (select a from vector_store.v order by a)), '-')"
        else
            "select ifnull(group_concat(n), '-') from (select n from r order by n)");
        defer st.deinit();
        if (try st.step() != .row) return error.TestUnexpectedResult;
        return std.fmt.bufPrint(buf, "{s}", .{st.columnText(0)});
    }

    /// Run `ops`, with a write to each file after each one, then `commit` if
    /// a transaction is open. `log` gets what each call returned.
    fn run(self: *Side, ops: []const Op, with_query: bool, log: []u8) ![]const u8 {
        var w: std.Io.Writer = .fixed(log);
        try self.db.exec("begin");
        try self.db.exec("delete from r");
        if (self.store) try self.db.exec("delete from vector_store.v");
        if (self.z) |z| try z.commit() else try self.db.exec("commit");
        for (ops, 1..) |op, n| {
            const ok = if (self.call(op)) |_| true else |_| false;
            try w.print("{s}{s} ", .{ @tagName(op), if (ok) "" else "!" });
            try self.write(n);
            if (with_query and self.query == null and self.open()) {
                self.query = try self.db.prepare("select n from r");
                _ = try self.query.?.step();
            }
            if (!self.open()) self.closeQuery();
        }
        if (self.open()) {
            const ok = if (self.z) |z| (if (z.commit()) |_| true else |_| false) else if (self.db.exec("commit")) |_| true else |_| false;
            try w.print("commit{s} ", .{if (ok) "" else "!"});
        }
        self.closeQuery();
        try w.print("open={}", .{self.open()});
        if (self.open()) try self.db.exec("rollback");
        return w.buffered();
    }

    fn closeQuery(self: *Side) void {
        if (self.query) |*q| q.deinit();
        self.query = null;
    }
};

/// Every sequence of up to `max` calls that starts a transaction.
fn compare(store: bool, text: bool, with_query: bool, max: usize) !void {
    var pair: Pair = undefined;
    try pair.init(store);
    defer pair.d.deinit();
    defer pair.seen.deinit(testing.allocator);
    defer pair.closeHandles();
    var plain = try sqlite.Database.open(":memory:");
    defer plain.deinit();
    try plain.exec("create table r(n, w); attach ':memory:' as vector_store; create table vector_store.v(a)");
    var ours: Side = .{ .z = &pair.a, .db = &pair.a.sqlite_db, .store = store, .text = text };
    var theirs: Side = .{ .db = &plain, .store = store };
    var ops: [8]Side.Op = undefined;
    var total: usize = 1;
    var bad: usize = 0;
    var ran: usize = 0;
    for (1..max + 1) |len| {
        total *= 6;
        for (0..total) |code| {
            var rest = code;
            for (0..len) |i| {
                ops[i] = @fromBackingInt(@intCast(rest % 6));
                rest /= 6;
            }
            // The mirror image of another one, or a first call that fails.
            if (ops[0] != .sp_a) continue;
            ran += 1;
            var logs: [2][300]u8 = undefined;
            var bufs: [3][200]u8 = undefined;
            const want = try theirs.run(ops[0..len], with_query, &logs[0]);
            const got = try ours.run(ops[0..len], with_query, &logs[1]);
            const want_rows = try theirs.rows(&plain, &bufs[0]);
            const same = std.mem.eql(u8, want, got) and
                std.mem.eql(u8, want_rows, try ours.rows(ours.db, &bufs[1])) and
                std.mem.eql(u8, want_rows, try ours.rows(&pair.b.sqlite_db, &bufs[2]));
            if (same) continue;
            bad += 1;
            if (bad <= 3) std.debug.print("set {}, text {}, query {}: want {s} {s}, got {s} {s}\n", .{ store, text, with_query, want, want_rows, got, try ours.rows(&pair.b.sqlite_db, &bufs[2]) });
        }
    }
    if (bad != 0) std.debug.print("{d} of {d} sequences differ\n", .{ bad, ran });
    try testing.expectEqual(0, bad);
}

test "#732: short savepoint sequences on a set do what plain SQLite does" {
    for ([_]bool{ false, true }) |text| for ([_]bool{ false, true }) |query| try compare(true, text, query, 5);
}

test "#732: short savepoint sequences on one file do what plain SQLite does" {
    for ([_]bool{ false, true }) |text| for ([_]bool{ false, true }) |query| try compare(false, text, query, 5);
}

// More savepoints than any list holds, and names of more than 64 bytes,
// which only SQL text can give.
test "#732: many savepoints and long names, with a rollback to one of them" {
    const long = "long_name_long_name_long_name_long_name_long_name_long_name_long_name_long_name_long_name_long_name_";
    var pair: Pair = undefined;
    try pair.init(true);
    defer pair.d.deinit();
    defer pair.seen.deinit(testing.allocator);
    defer pair.closeHandles();
    const db = &pair.a;
    const write = "insert into r values (9, 'a'); insert into vector_store.v values (9)";
    const both = "select (select count(*) from r where n = 9) || ',' || (select count(*) from vector_store.v where a = 9)";
    var want: usize = 0;
    for ([_]usize{ 1, 31, 32, 33, 40 }) |depth| for ([_]bool{ false, true }) |named_long| {
        try db.savepoint("a");
        if (named_long) try db.exec("savepoint " ++ long);
        try db.savepoint("c");
        for (0..depth) |_| try db.savepoint("a");
        try db.exec(if (named_long) "rollback to " ++ long else "rollback to c");
        try db.exec(write);
        // The outermost one: `rollback to` ended all the inner ones.
        try db.releaseSavepoint("a");
        want += 1;
        var buf: [20]u8 = undefined;
        const expected = try std.fmt.bufPrint(&buf, "{d},{d}", .{ want, want });
        try testing.expectEqualStrings(expected, try Pair.value(&pair.b, both));
        try testing.expect(sqlite.c.sqlite3_get_autocommit(db.sqlite_db.handle) != 0);
    };
}

test "#732: savepoints of SQL text and of the API share one list" {
    var pair: Pair = undefined;
    try pair.init(true);
    defer pair.d.deinit();
    defer pair.seen.deinit(testing.allocator);
    defer pair.closeHandles();
    const db = &pair.a;
    const write = "insert into r values (9, 'a'); insert into vector_store.v values (9)";
    // Each ends with `a` alone, the savepoint that started the transaction.
    for ([_][]const []const u8{
        &.{ "a", "a", "release a" },
        &.{ "a", "savepoint a", "a", "release a", "release a" },
        &.{ "savepoint A", "a", "release \"a\"" },
        &.{ "a", "c", "a", "rollback to c", "release c" },
        &.{ "a", "a", "a", "rollback to a", "release a", "release a" },
    }, 1..) |steps, n| {
        for (steps) |step| {
            var buf: [40]u8 = undefined;
            if (step.len == 1) try db.savepoint(step) else try db.exec(try std.fmt.bufPrintSentinel(&buf, "{s}", .{step}, 0));
        }
        try db.exec(write);
        try testing.expectEqual(0, sqlite.c.sqlite3_get_autocommit(db.sqlite_db.handle));
        try db.releaseSavepoint("a");
        var buf: [20]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "{d}", .{2 * n}), try Pair.value(&pair.b, "select (select count(*) from r where n = 9) + (select count(*) from vector_store.v where a = 9)"));
    }
}

fn refuse(_: *anyopaque) c_int {
    return 1;
}

/// What refuses the release of the outermost savepoint after it wrote.
const Refusal = enum { veto, no_markers, conflict, foreign_key, open_write };

/// After a refused release, either the writes are still there and it can be
/// tried again, or nothing reports success before a rollback.
fn refused(store: bool, how: Refusal, next: []const u8) !void {
    var pair: Pair = undefined;
    try pair.init(store);
    defer pair.d.deinit();
    defer pair.seen.deinit(testing.allocator);
    defer pair.closeHandles();
    const a = &pair.a;
    const h = a.sqlite_db.handle;
    errdefer std.debug.print("^ set {}, {s}, then {s}\n", .{ store, @tagName(how), next });
    try pair.b.exec("create table parent(id integer primary key); create table child(p references parent(id) deferrable initially deferred)");
    try a.exec("pragma foreign_keys = on");
    // Main is only read, so another handle can commit to it.
    const reads_main = store and how == .veto and std.mem.eql(u8, next, "rollback to");
    try a.savepoint("zz");
    if (reads_main) _ = try Pair.value(a, "select count(*) from r") else try a.exec("insert into r values (9, 'a')");
    if (store) try a.exec("insert into vector_store.v values (9)");
    var write: ?sqlite.Statement = null;
    defer if (write) |*w| w.deinit();
    switch (how) {
        .veto, .no_markers => {},
        .conflict => {
            // The transaction read main before the other handle's commit.
            try testing.expect(store);
            try a.rollback();
            try a.savepoint("zz");
            _ = try Pair.value(a, "select count(*) from r");
            try a.exec("insert into vector_store.v values (9)");
            try pair.b.exec("insert into r values (7, 'b')");
        },
        .foreign_key => try a.exec("insert into child values (5)"),
        .open_write => {
            write = try a.sqlite_db.prepare("insert into r values (8, 'a'), (8, 'a') returning n");
            _ = try write.?.step();
        },
    }
    const keeps = how == .foreign_key or how == .open_write;
    const conn = a.cwal_conn.?;
    const hooks: cwal.TrackingHooks = .{ .ctx = &pair, .commit = refuse, .rollback = ignore };
    if (how == .veto) conn.setTrackingHooks(&hooks);
    if (how == .no_markers) membership.setMutation("commit-unmarked");
    defer membership.setMutation("");
    if (a.releaseSavepoint("zz")) |_| return error.TestUnexpectedResult else |err| {
        try testing.expect((err == error.Conflict) == (how == .conflict));
        try testing.expect((err == error.Misuse) == (how == .no_markers));
    }
    membership.setMutation("");
    conn.setTrackingHooks(null);
    if (write) |*w| {
        w.deinit();
        write = null;
    }
    if (keeps) {
        // Still open, with its writes.
        try testing.expectEqual(0, sqlite.c.sqlite3_get_autocommit(h));
        try testing.expectEqualStrings("1", try Pair.value(a, "select count(*) from r where n = 9"));
        if (how == .foreign_key) try a.exec("insert into parent values (5)");
        if (std.mem.eql(u8, next, "commit")) try a.commit() else if (std.mem.startsWith(u8, next, "release") or std.mem.startsWith(u8, next, "rollback to")) try a.releaseSavepoint("zz") else return a.rollback();
        return testing.expectEqualStrings("1", try Pair.value(&pair.b, "select count(*) from r where n = 9"));
    }
    // Its writes are gone. A caller that does not look at the error above
    // goes on: whatever it does, it is told.
    if (std.mem.eql(u8, next, "write")) {
        const wrote = if (a.exec("insert into r values (10, 'a')")) |_| true else |_| false;
        try testing.expect(wrote == (how != .conflict));
    }
    if (std.mem.eql(u8, next, "rollback to")) {
        // The caller takes back all it wrote, and goes on. Another handle's
        // commit in between is neither lost nor read by half.
        if (reads_main) {
            try pair.b.exec("insert into r values (7, 'b')");
            try a.rollbackToSavepoint("zz");
            const n = try std.fmt.parseInt(i64, try Pair.value(a, "select count(*) from r"), 10);
            const saved = if (a.exec("insert into vector_store.v values (11)")) |_| if (a.releaseSavepoint("zz")) |_| true else |err| blk: {
                try testing.expectEqual(error.Conflict, err);
                break :blk false;
            } else |err| blk: {
                try testing.expectEqual(error.Conflict, err);
                break :blk false;
            };
            // What it read was current when it was saved.
            if (saved) try testing.expectEqual(4, n) else try a.rollback();
            try testing.expectEqualStrings(if (saved) "0,1,1" else "0,1,0", try Pair.value(&pair.b, "select (select count(*) from r where n = 9) || ',' || (select count(*) from r where n = 7) || ',' || (select count(*) from vector_store.v where a = 11)"));
            return;
        }
        if (a.rollbackToSavepoint("zz")) |_| {
            try testing.expect(how != .conflict);
            try a.exec("insert into r values (11, 'a')");
            if (store) try a.exec("insert into vector_store.v values (11)");
            try a.releaseSavepoint("zz");
            return testing.expectEqualStrings("0,1", try Pair.value(&pair.b, "select (select count(*) from r where n = 9) || ',' || (select count(*) from r where n = 11)"));
        } else |err| try testing.expect(err == error.Conflict and how == .conflict);
    }
    for (0..2) |_| {
        try expectFails(a.commit());
        try expectFails(a.releaseSavepoint("zz"));
        for ([_][:0]const u8{ "commit", "/* */ end transaction", "\xef\xbb\xbfcommit", "release zz", "release savepoint 'ZZ'" }) |sql| try expectFails(a.exec(sql));
        if (a.savepoint("in")) |_| try expectFails(a.releaseSavepoint("in")) else |_| {}
    }
    try a.rollback();
    try testing.expect(sqlite.c.sqlite3_get_autocommit(h) != 0);
    try testing.expectEqualStrings("0", try Pair.value(&pair.b, "select count(*) from r where n in (9, 10)"));
    // The handle works again, each way.
    try a.savepoint("zz");
    try a.exec("insert into r values (12, 'a')");
    if (store) try a.exec("insert into vector_store.v values (12)");
    try a.releaseSavepoint("zz");
    try a.begin();
    try a.exec("insert into r values (12, 'a')");
    if (store) try a.exec("insert into vector_store.v values (12)");
    try a.commit();
    try testing.expectEqualStrings("2", try Pair.value(&pair.b, "select count(*) from r where n = 12"));
}

fn ignore(_: *anyopaque) void {}

fn expectFails(result: anyerror!void) !void {
    if (result) |_| return error.ReportedSuccessForLostWrites else |_| {}
}

test "#732: after a refused release the writes are there, or nothing succeeds before a rollback" {
    var bad: usize = 0;
    for ([_]bool{ false, true }) |store| for (std.enums.values(Refusal)) |how| for ([_][]const u8{ "commit", "write", "rollback to", "rollback" }) |next| {
        // With one file, SQL text needs no markers, and no other member can
        // change.
        if (!store and (how == .no_markers or how == .conflict)) continue;
        refused(store, how, next) catch |err| {
            std.debug.print("  {s}\n", .{@errorName(err)});
            bad += 1;
        };
    };
    try testing.expectEqual(0, bad);
}
