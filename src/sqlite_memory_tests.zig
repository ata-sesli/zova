//! Failed allocations in SQLite (#837). Every call that writes runs with its
//! first, second, ... allocation failing, alone or with every later one, in
//! the caller's transaction and without one. Whatever fails, the files hold
//! each transaction as a whole or none of it, and nothing of a failed call.
//! No transaction stays open that the caller believes ended, and the next
//! write is saved.
const std = @import("std");
const sqlite = @import("sqlite.zig");
const test_support = @import("zova_test_support.zig");
const zova = @import("zova.zig");

const c = sqlite.c;
const Database = zova.Database;
const allocator = std.testing.allocator;

/// SQLite's allocator, with allocations that fail on demand.
const memory = struct {
    var real: c.sqlite3_mem_methods = undefined;
    var installed = false;
    var count: usize = 0;
    var from: usize = 0;
    var every = false;

    /// Before any connection opens: SQLite takes its allocator when it starts.
    fn install() !void {
        if (installed) return;
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_shutdown());
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_config(c.SQLITE_CONFIG_GETMALLOC, &real));
        var methods = real;
        methods.xMalloc = malloc;
        methods.xRealloc = realloc;
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_config(c.SQLITE_CONFIG_MALLOC, &methods));
        // Small allocations fail too: none comes from a connection's own pool.
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_config(c.SQLITE_CONFIG_LOOKASIDE, @as(c_int, 0), @as(c_int, 0)));
        installed = true;
    }

    /// Allocation `at` from now on fails, and with `later` each one after it.
    /// 0: none.
    fn fail(at: usize, later: bool) void {
        count = 0;
        from = at;
        every = later;
    }

    fn refuse() bool {
        count += 1;
        return from != 0 and (count == from or (every and count > from));
    }

    fn malloc(size: c_int) callconv(.c) ?*anyopaque {
        return if (refuse()) null else real.xMalloc.?(size);
    }

    fn realloc(old: ?*anyopaque, size: c_int) callconv(.c) ?*anyopaque {
        return if (refuse()) null else real.xRealloc.?(old, size);
    }
};

const Call = struct {
    name: []const u8,
    run: *const fn (*Database) anyerror!void,
    /// Removes what `run` stored.
    undo: *const fn (*Database) anyerror!void,
};

const calls = [_]Call{
    .{ .name = "exec", .run = struct {
        fn run(db: *Database) !void {
            try db.exec("insert into t(id, x) values (2, 'two'), (3, 'three')");
        }
    }.run, .undo = struct {
        fn undo(db: *Database) !void {
            try db.exec("delete from t where id in (2, 3)");
        }
    }.undo },
    .{ .name = "kvPut", .run = struct {
        fn run(db: *Database) !void {
            try db.kvPut("ns", "key", "value");
        }
    }.run, .undo = struct {
        fn undo(db: *Database) !void {
            try db.kvDelete("ns", "key");
        }
    }.undo },
    .{ .name = "kvPutMany", .run = struct {
        fn run(db: *Database) !void {
            try db.kvPutMany("ns", &.{ .{ .key = "a", .value = "1" }, .{ .key = "b", .value = "2" } });
        }
    }.run, .undo = struct {
        fn undo(db: *Database) !void {
            try db.kvDeleteMany("ns", &.{ "a", "b" });
        }
    }.undo },
    .{ .name = "putObject", .run = struct {
        fn run(db: *Database) !void {
            _ = try db.putObject("new");
        }
    }.run, .undo = struct {
        fn undo(db: *Database) !void {
            try db.deleteObject(zova.objectId("new"));
        }
    }.undo },
    .{ .name = "putGraphNodes", .run = struct {
        fn run(db: *Database) !void {
            try db.putGraphNodes(&.{ .{ .node_id = "a", .kind = "k" }, .{ .node_id = "b", .kind = "k" } });
        }
    }.run, .undo = struct {
        fn undo(db: *Database) !void {
            try db.deleteGraphNodes("default", &.{ "a", "b" });
        }
    }.undo },
    .{ .name = "putGraphEdges", .run = struct {
        fn run(db: *Database) !void {
            try db.putGraphEdges(&edges);
        }
    }.run, .undo = struct {
        fn undo(db: *Database) !void {
            try db.deleteGraphEdges(&edges);
        }
    }.undo },
    .{ .name = "putVectors", .run = struct {
        fn run(db: *Database) !void {
            try db.putVectors("v", &.{ .{ .id = "a", .values = .{ .f32 = &.{ 1, 2 } } }, .{ .id = "b", .values = .{ .f32 = &.{ 3, 4 } } } });
        }
    }.run, .undo = struct {
        fn undo(db: *Database) !void {
            try db.deleteVectors("v", &.{ "a", "b" });
        }
    }.undo },
};

const edges = [_]zova.GraphEdgeInput{
    .{ .from_node_id = "x", .edge_type = "e", .to_node_id = "y" },
    .{ .from_node_id = "y", .edge_type = "e", .to_node_id = "x" },
};

const nothing: Call = .{ .name = "nothing", .run = struct {
    fn run(_: *Database) !void {}
}.run, .undo = struct {
    fn undo(_: *Database) !void {}
}.undo };

/// The transaction around the call.
const Around = enum {
    /// None: the call's own.
    none,
    /// The caller's: a row, the call, another row, and its commit.
    commit,
    /// The caller's, which ends with a rollback.
    rollback,
    /// The rollback's allocations fail too, if every later one does.
    rollback_without_memory,
};

const Case = struct {
    call: Call,
    /// A query of the same handle that stays open.
    query: bool = false,
    around: Around,
    /// The allocation that fails, 0 for none, and whether each later one does.
    at: usize = 0,
    later: bool = false,
};

const Sweep = struct {
    path: [:0]const u8,
    /// The closed database file with nothing but the base rows.
    template: []const u8,
    a: Database,
    b: Database,
    /// What the files hold with nothing but the caller's rows, and without.
    before: []const u8 = "",
    marked: []const u8 = "",
    runs: usize = 0,
    /// Runs with a finding.
    found: usize = 0,

    fn open(path: [:0]const u8, template: []const u8) !Sweep {
        var a = try Database.open(path);
        errdefer a.deinit();
        return .{ .path = path, .template = template, .a = a, .b = try Database.open(path) };
    }

    fn close(self: *Sweep) void {
        self.b.deinit();
        self.a.deinit();
    }

    fn restore(self: *Sweep) !void {
        self.close();
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = self.path, .data = self.template });
        const fresh = try open(self.path, self.template);
        self.a = fresh.a;
        self.b = fresh.b;
    }

    /// The row count of every table, as another handle sees it.
    fn rows(db: *Database) ![]u8 {
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(allocator);
        var tables = try db.prepare("select name from sqlite_schema where type = 'table' and name <> 'later' and sql not like 'create virtual%' order by name");
        defer tables.deinit();
        while (try tables.step() == .row) {
            var sql: [300]u8 = undefined;
            const name = tables.columnText(0);
            const count = try test_support.testingCount(db, try std.fmt.bufPrintSentinel(&sql, "select count(*) from \"{s}\"", .{name}, 0));
            try text.print(allocator, "{s}={d} ", .{ name, count });
        }
        return text.toOwnedSlice(allocator);
    }

    /// Runs one case and returns how many allocations its call made. The
    /// files must hold `whole` if everything succeeded; null returns it.
    fn once(self: *Sweep, case: Case, whole: ?[]const u8, out: ?*[]u8) !usize {
        self.runs += 1;
        const a = &self.a;
        // The call prepares its statements again, as on its first use.
        a.idle_statements.deinit();
        a.kv_statements.deinit();
        var query: ?sqlite.Statement = null;
        defer if (query) |*q| q.deinit();
        if (case.query) {
            query = try a.prepare("select x from q");
            _ = try query.?.step();
        }
        const inside = case.around != .none;
        if (inside) {
            try a.begin();
            try a.exec("insert into t(id, x) values (1, 'one')");
        }
        memory.fail(case.at, case.later);
        const result: anyerror!void = case.call.run(a);
        const made = memory.count;
        if (case.around != .rollback_without_memory) memory.fail(0, false);
        if (case.at == 0) try result;
        const ended: anyerror!void = switch (case.around) {
            .none => result,
            .commit => if (a.exec("insert into t(id, x) values (9, 'nine')")) |_| a.commit() else |err| err,
            .rollback, .rollback_without_memory => a.rollback(),
        };
        memory.fail(0, false);
        const saved = !std.meta.isError(ended) and (case.around == .none or case.around == .commit);
        // A caller answers a failed commit with a rollback.
        if (case.around == .commit and !saved) a.rollback() catch {};
        if (query) |*q| q.deinit();
        query = null;

        const open_after = c.sqlite3_get_autocommit(a.sqlite_db.handle) == 0;
        const next: anyerror!void = a.exec("insert into later(x) values (1)");
        const later = try test_support.testingCount(&self.b, "select count(*) from later");
        const held = try rows(&self.b);
        defer if (out == null) allocator.free(held);
        if (out) |o| o.* = held;
        const expected = if (!saved) self.before else if (std.meta.isError(result)) self.marked else whole orelse held;
        const rollback_failed = std.meta.isError(ended) and (case.around == .rollback or case.around == .rollback_without_memory);
        const wrong = !std.mem.eql(u8, held, expected);
        if (wrong or rollback_failed or open_after or std.meta.isError(next) or later != 1) {
            self.found += 1;
            std.debug.print("FOUND {s}{s}, {t}, allocation {d}{s}: call {any}, end {any}{s}{s}, next write {any}{s}\n", .{
                case.call.name,                                                   if (case.query) " beside a query" else "",
                case.around,                                                      case.at,
                if (case.later) " and later" else "",                             result,
                ended,                                                            if (open_after) ", TRANSACTION OPEN" else "",
                if (wrong) ", WRONG ROWS" else "",                                next,
                if (later != 1 and !std.meta.isError(next)) " NOT SAVED" else "",
            });
            if (wrong) std.debug.print("  holds    {s}\n  expected {s}\n", .{ held, expected });
            // The handle may be unusable and the rows half a call.
            try self.restore();
            return made;
        }
        try self.a.exec("delete from later; delete from t where id in (1, 9)");
        if (saved and !std.meta.isError(result)) try case.call.undo(&self.a);
        if (self.before.len != 0) {
            const clean = try rows(&self.b);
            defer allocator.free(clean);
            // The vectors' change log keeps what `undo` did.
            if (!std.mem.eql(u8, self.before, clean)) try self.restore();
        }
        return made;
    }
};

test "a failed allocation leaves no half of a call and no open transaction (#837)" {
    try memory.install();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try test_support.testingDbPath(&buffer, &tmp.sub_path, "memory.zova");
    {
        var db = try Database.create(path);
        defer db.deinit();
        try db.exec("create table t(id integer primary key, x); create table q(x); insert into q values (1), (2), (3); create table later(x)");
        try db.kvPut("ns", "old", "value");
        try db.createGraph("default");
        try db.putGraphNodes(&.{ .{ .node_id = "x", .kind = "k" }, .{ .node_id = "y", .kind = "k" } });
        try db.putGraphEdge(.{ .from_node_id = "x", .edge_type = "e", .to_node_id = "x" });
        try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .cosine });
        _ = try db.putObject("old");
    }
    const template = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(16 << 20));
    defer allocator.free(template);
    var sweep = try Sweep.open(path, template);
    defer sweep.close();
    var before: []u8 = undefined;
    _ = try sweep.once(.{ .call = nothing, .around = .none }, null, &before);
    defer allocator.free(before);
    sweep.before = before;
    var marked: []u8 = undefined;
    _ = try sweep.once(.{ .call = nothing, .around = .commit }, null, &marked);
    defer allocator.free(marked);
    sweep.marked = marked;
    try std.testing.expect(!std.mem.eql(u8, before, marked));
    for (calls) |call| for ([_]bool{ false, true }) |query| for (std.enums.values(Around)) |around| {
        // Zova's own calls want a transaction beside an open query.
        if (query and around == .none and call.run != calls[0].run) continue;
        const found = sweep.found;
        var whole: []u8 = undefined;
        const made = try sweep.once(.{ .call = call, .query = query, .around = around }, null, &whole);
        defer allocator.free(whole);
        const stored = around == .none or around == .commit;
        if (stored and std.mem.eql(u8, whole, if (around == .none) before else marked)) {
            std.debug.print("{s}{s}, {t} stores nothing without a fault\n", .{ call.name, if (query) " beside a query" else "", around });
            return error.TestUnexpectedResult;
        }
        for (1..made + 1) |at| for ([_]bool{ false, true }) |later| {
            _ = try sweep.once(.{ .call = call, .query = query, .around = around, .at = at, .later = later }, whole, null);
        };
        std.debug.print("{s}{s}, {t}: {d} allocations, {d} findings\n", .{ call.name, if (query) " beside a query" else "", around, made, sweep.found - found });
    };
    std.debug.print("{d} runs, {d} findings\n", .{ sweep.runs, sweep.found });
    try std.testing.expectEqual(0, sweep.found);
}
