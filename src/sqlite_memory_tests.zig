//! Failed allocations and interrupts in SQLite (#837). A call runs with its
//! first, second, ... allocation failing, alone, with the one after it or with
//! every later one, in the caller's transaction and without one, on one file
//! and on a set of four. Whatever fails, the files hold each transaction as a
//! whole or none of it, and nothing of a failed call. No transaction stays
//! open that the caller believes ended, and the next write is saved. The same
//! holds for an interrupt at every point where SQLite looks for one: beside an
//! open query it lasts, and stops the call's own rollback too.
//!
//! The suite tries every 29th point of each case. `ZOVA_MEMORY_STRIDE=1` tries
//! them all, in about half an hour.
const std = @import("std");
const builtin = @import("builtin");
const cwal_set = @import("database/cwal_set.zig");
const sqlite = @import("sqlite.zig");
const test_support = @import("zova_test_support.zig");
const zova = @import("zova.zig");

const c = sqlite.c;
const Database = zova.Database;
const allocator = std.testing.allocator;

/// SQLite's allocator, with allocations that fail on demand.
pub const memory = struct {
    var real: c.sqlite3_mem_methods = undefined;
    var installed = false;
    pub var count: usize = 0;
    var from: usize = 0;
    var span: usize = 0;

    /// Before any connection opens: SQLite takes its allocator when it starts.
    pub fn install() !void {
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

    /// Allocation `at` from now on fails, and with it the ones after it,
    /// `failures` in all. 0: none.
    pub fn fail(at: usize, failures: Failures) void {
        count = 0;
        from = at;
        span = switch (failures) {
            .one => 1,
            .two => 2,
            .all => std.math.maxInt(usize),
            .interrupt => 0,
        };
    }

    fn refuse() bool {
        count += 1;
        return from != 0 and count >= from and count - from < span;
    }

    fn malloc(size: c_int) callconv(.c) ?*anyopaque {
        return if (refuse()) null else real.xMalloc.?(size);
    }

    fn realloc(old: ?*anyopaque, size: c_int) callconv(.c) ?*anyopaque {
        return if (refuse()) null else real.xRealloc.?(old, size);
    }
};

/// An interrupt of a handle at a point where SQLite looks for one.
const interrupt = struct {
    var handle: ?*c.sqlite3 = null;
    var count: usize = 0;
    var at: usize = 0;

    /// Counts the points from now on, and interrupts at `point`. 0: never.
    fn arm(db: *Database, point: usize) void {
        handle = db.sqlite_db.handle;
        count = 0;
        at = point;
        c.sqlite3_progress_handler(handle, 1, look, null);
    }

    fn disarm() void {
        c.sqlite3_progress_handler(handle, 0, null, null);
    }

    fn look(_: ?*anyopaque) callconv(.c) c_int {
        count += 1;
        if (count == at) c.sqlite3_interrupt(handle);
        return 0;
    }
};

pub const Failures = enum { one, two, all, interrupt };

/// For the other files of the suite: from now on, allocation or point of an
/// interrupt `at` fails.
pub fn startFailing(db: *Database, at: usize, failures: Failures) void {
    Sweep.arm(db, .{ .call = nothing, .around = .none, .at = at, .failures = failures });
}

/// Ends that. How many allocations or points there were.
pub fn stopFailing(failures: Failures) usize {
    const points = if (failures == .interrupt) interrupt.count else memory.count;
    Sweep.disarm();
    return points;
}

/// How often something could fail.
const Points = struct { allocations: usize, interrupts: usize };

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

/// Calls that change what is there, or keep a statement open. With
/// `calls`, the whole list.
const more_calls = [_]Call{
    .{ .name = "update", .run = struct {
        fn run(db: *Database) !void {
            try db.exec("update t set x = 'changed' where id >= 50");
        }
    }.run, .undo = struct {
        fn undo(db: *Database) !void {
            try db.exec("update t set x = 'old' where id >= 50");
        }
    }.undo },
    .{ .name = "kvPutMany over a value", .run = struct {
        fn run(db: *Database) !void {
            try db.kvPutMany("ns", &.{ .{ .key = "a", .value = "1" }, .{ .key = "old", .value = "changed" } });
        }
    }.run, .undo = struct {
        fn undo(db: *Database) !void {
            try db.kvPut("ns", "old", "value");
            try db.kvDelete("ns", "a");
        }
    }.undo },
    .{ .name = "putGraphNodes over a node", .run = struct {
        fn run(db: *Database) !void {
            try db.putGraphNodes(&.{ .{ .node_id = "a", .kind = "k" }, .{ .node_id = "x", .kind = "changed" } });
        }
    }.run, .undo = struct {
        fn undo(db: *Database) !void {
            try db.putGraphNodes(&.{.{ .node_id = "x", .kind = "k" }});
            try db.deleteGraphNodes("default", &.{"a"});
        }
    }.undo },
    .{
        .name = "a write of many pages",
        .run = struct {
            fn run(db: *Database) !void {
                // More than the page cache holds: it writes to the WAL before
                // the commit.
                try db.exec("with recursive n(i) as (values (100) union all select i + 1 from n where i < 140) insert into t(id, x) select i, zeroblob(3000) from n");
            }
        }.run,
        .undo = struct {
            fn undo(db: *Database) !void {
                try db.exec("delete from t where id >= 100");
            }
        }.undo,
    },
    returning("returning, read to its end", .done),
    returning("returning, reset", .reset),
    returning("returning, finalized", .finalize),
};

/// A write whose rows the caller reads one by one, and how it ends.
fn returning(name: []const u8, comptime end: enum { done, reset, finalize }) Call {
    return .{
        .name = name,
        .run = struct {
            fn run(db: *Database) !void {
                var write = try db.prepare("insert into t(id, x) values (2, 'two'), (3, 'three') returning id");
                const read: anyerror!void = switch (end) {
                    .done => while (write.step()) |row| {
                        if (row == .done) break;
                    } else |err| err,
                    .reset => if (write.step()) |_| write.reset() else |err| err,
                    .finalize => if (write.step()) |_| {} else |err| err,
                };
                // An error of `finalize` ends the statement too.
                const finalized = write.finalize();
                try read;
                try finalized;
            }
        }.run,
        .undo = struct {
            fn undo(db: *Database) !void {
                try db.exec("delete from t where id in (2, 3)");
            }
        }.undo,
    };
}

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
    /// The same, and any allocation from its `begin` to its commit may fail.
    commit_without_memory,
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
    /// The handle has run the call before, and keeps its statements.
    warm: bool = false,
    /// The allocation that fails, 0 for none, and how many do; or the point
    /// of the interrupt.
    at: usize = 0,
    failures: Failures = .one,
};

const Sweep = struct {
    paths: []const [:0]const u8,
    /// The closed files with nothing but the base rows.
    templates: []const []const u8,
    a: Database,
    b: Database,
    /// `a` and `b` are open.
    is_open: bool = true,
    /// What the files hold with nothing but the caller's rows, and without.
    before: []const u8 = "",
    marked: []const u8 = "",
    runs: usize = 0,
    /// Runs in which the caller's whole transaction was given up.
    dropped: usize = 0,
    /// Runs with a finding.
    found: usize = 0,

    fn open(paths: []const [:0]const u8, templates: []const []const u8) !Sweep {
        var a = try Database.open(paths[0]);
        errdefer a.deinit();
        try a.exec("pragma cache_size = 10");
        return .{ .paths = paths, .templates = templates, .a = a, .b = try Database.open(paths[0]) };
    }

    fn close(self: *Sweep) void {
        if (!self.is_open) return;
        self.is_open = false;
        self.b.deinit();
        self.a.deinit();
    }

    fn restore(self: *Sweep) !void {
        self.close();
        // Else main can keep the time that the close recorded (#631).
        if (self.paths.len > 1) try test_support.testingNextFileTime();
        for (self.paths, self.templates) |path, data| {
            // A handle that a finding left broken may not have emptied it.
            for ([_][]const u8{ "-wal", "-shm" }) |suffix| {
                var name: [std.fs.max_path_bytes]u8 = undefined;
                try unlessHeld("delete", try std.fmt.bufPrint(&name, "{s}{s}", .{ path, suffix }), "");
            }
            try unlessHeld("write", path, data);
        }
        const fresh = open(self.paths, self.templates) catch |err| {
            std.debug.print("restore: open {s}: {t}\n", .{ self.paths[0], err });
            return err;
        };
        self.a = fresh.a;
        self.b = fresh.b;
        self.is_open = true;
    }

    /// Delete the file, if there is one, or write `data` to it. Windows
    /// refuses both while anything has the file open, a scanner for example,
    /// so there it tries again, for at most ten seconds.
    fn unlessHeld(comptime step: []const u8, path: []const u8, data: []const u8) !void {
        const io = std.testing.io;
        const cwd = std.Io.Dir.cwd();
        const deadline = std.Io.Clock.awake.now(io).addDuration(.fromSeconds(10));
        var told = false;
        while (true) {
            const result: anyerror!void = if (comptime std.mem.eql(u8, step, "delete")) cwd.deleteFile(io, path) else cwd.writeFile(io, .{ .sub_path = path, .data = data });
            const err = if (result) |_| return else |err| err;
            if (err == error.FileNotFound and comptime std.mem.eql(u8, step, "delete")) return;
            if (!told) std.debug.print("restore: " ++ step ++ " {s}: {t}\n", .{ path, err });
            told = true;
            if (builtin.os.tag != .windows or std.Io.Clock.awake.now(io).nanoseconds >= deadline.nanoseconds) return err;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
    }

    /// The rows of every table, as another handle sees them: how many, and a
    /// hash of what they hold.
    fn rows(db: *Database) ![]u8 {
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(allocator);
        var schemas = try db.prepare("select name from pragma_database_list where name <> 'temp' order by name");
        defer schemas.deinit();
        while (try schemas.step() == .row) {
            var sql: [400]u8 = undefined;
            var tables = try db.prepare(try std.fmt.bufPrintSentinel(&sql, "select name from \"{s}\".sqlite_schema where type = 'table' and name not in ('later', '_zova_cwal_marker') and sql not like 'create virtual%' order by name", .{schemas.columnText(0)}, 0));
            defer tables.deinit();
            while (try tables.step() == .row) {
                var row = try db.prepare(try std.fmt.bufPrintSentinel(&sql, "select * from \"{s}\".\"{s}\"", .{ schemas.columnText(0), tables.columnText(0) }, 0));
                defer row.deinit();
                var count: usize = 0;
                var sum: u64 = 0;
                while (try row.step() == .row) {
                    count += 1;
                    var hash: std.hash.Wyhash = .init(0);
                    for (0..@intCast(c.sqlite3_column_count(row.handle))) |column| {
                        // Random for each change of a vector.
                        if (std.mem.endsWith(u8, std.mem.span(c.sqlite3_column_name(row.handle, @intCast(column))), "token")) continue;
                        const kind = c.sqlite3_column_type(row.handle, @intCast(column));
                        hash.update(&.{@intCast(kind)});
                        hash.update(row.columnBlob(@intCast(column)));
                    }
                    // In any order.
                    sum +%= hash.final();
                }
                try text.print(allocator, "{s}.{s}={d}:{x} ", .{ schemas.columnText(0), tables.columnText(0), count, sum });
            }
        }
        return text.toOwnedSlice(allocator);
    }

    /// Runs one case and returns where it may fail.
    /// The files must hold `whole` if everything succeeded; null returns it.
    fn once(self: *Sweep, case: Case, whole: ?[]const u8, out: ?*[]u8) !Points {
        self.runs += 1;
        const a = &self.a;
        if (!case.warm) {
            // The call prepares its statements again, as on its first use.
            a.idle_statements.deinit();
            a.kv_statements.deinit();
            cwal_set.releaseStatements(&a.sqlite_db);
        }
        var query: ?sqlite.Statement = null;
        defer if (query) |*q| q.deinit();
        if (case.query) {
            query = try a.prepare("select x from q");
            _ = try query.?.step();
        }
        const everything = case.around == .commit_without_memory;
        const inside = case.around != .none;
        if (everything) arm(a, case);
        // Without its transaction, the caller goes no further.
        const started: anyerror!void = if (!inside) {} else if (a.begin()) |_| a.exec("insert into t(id, x) values (1, 'one')") else |err| err;
        const stopped = std.meta.isError(started);
        if (stopped and !everything) try started;
        if (!everything) arm(a, case);
        const result: anyerror!void = if (stopped) started else case.call.run(a);
        var made: Points = .{ .allocations = memory.count, .interrupts = interrupt.count };
        if (!everything and case.around != .rollback_without_memory) disarm();
        if (case.at == 0) try result;
        const dropped = inside and c.sqlite3_get_autocommit(a.sqlite_db.handle) != 0;
        if (dropped) self.dropped += 1;
        const ended: anyerror!void = if (stopped) started else switch (case.around) {
            .none => result,
            .commit, .commit_without_memory => if (a.exec("insert into t(id, x) values (9, 'nine')")) |_| a.commit() else |err| err,
            .rollback, .rollback_without_memory => a.rollback(),
        };
        if (everything) made = .{ .allocations = memory.count, .interrupts = interrupt.count };
        disarm();
        const commits = case.around == .none or case.around == .commit or everything;
        const saved = !std.meta.isError(ended) and commits;
        // A caller answers a failed commit with a rollback.
        if (commits and case.around != .none and !saved) a.rollback() catch {};
        if (query) |*q| q.deinit();
        query = null;

        const open_after = c.sqlite3_get_autocommit(a.sqlite_db.handle) == 0;
        const next: anyerror!void = a.exec("insert into later(x) values (1)");
        const later = try test_support.testingCount(&self.b, "select count(*) from later");
        const held = try rows(&self.b);
        defer if (out == null) allocator.free(held);
        if (out) |o| o.* = held;
        const expected = if (!saved) self.before else if (std.meta.isError(result)) self.marked else whole orelse held;
        // SQLite or the call gave the caller's transaction up: the caller
        // learns it from every statement until it rolls back.
        const hidden = dropped and !stopped and (case.around == .commit or everything) and !std.meta.isError(ended);
        const rollback_failed = std.meta.isError(ended) and (case.around == .rollback or case.around == .rollback_without_memory);
        const wrong = !std.mem.eql(u8, held, expected);
        if (wrong or hidden or rollback_failed or open_after or std.meta.isError(next) or later != 1) {
            self.found += 1;
            std.debug.print("FOUND {s}{s}{s}, {t}, {t} at {d}: call {any}, end {any}{s}{s}, next write {any}{s}\n", .{
                case.call.name,                                                                if (case.query) " beside a query" else "",
                if (case.warm) " again" else "",                                               case.around,
                case.failures,                                                                 case.at,
                result,                                                                        ended,
                if (hidden) ", LOSS HIDDEN" else if (open_after) ", TRANSACTION OPEN" else "", if (wrong) ", WRONG ROWS" else "",
                next,                                                                          if (later != 1 and !std.meta.isError(next)) " NOT SAVED" else "",
            });
            if (wrong) printDifference(held, expected);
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

    fn arm(db: *Database, case: Case) void {
        interrupt.arm(db, if (case.failures == .interrupt) case.at else 0);
        memory.fail(if (case.failures == .interrupt) 0 else case.at, case.failures);
    }

    fn disarm() void {
        memory.fail(0, .one);
        interrupt.disarm();
    }

    fn printDifference(held: []const u8, expected: []const u8) void {
        var h = std.mem.tokenizeScalar(u8, held, ' ');
        var e = std.mem.tokenizeScalar(u8, expected, ' ');
        while (h.next()) |one| {
            const other = e.next() orelse "";
            if (!std.mem.eql(u8, one, other)) std.debug.print("  holds {s}, expected {s}\n", .{ one, other });
        }
    }

    fn all(self: *Sweep) !void {
        var before: []u8 = undefined;
        _ = try self.once(.{ .call = nothing, .around = .none }, null, &before);
        self.before = before;
        var marked: []u8 = undefined;
        _ = try self.once(.{ .call = nothing, .around = .commit }, null, &marked);
        self.marked = marked;
        try std.testing.expect(!std.mem.eql(u8, before, marked));
        const stride: usize = if (std.c.getenv("ZOVA_MEMORY_STRIDE")) |text| try std.fmt.parseInt(usize, std.mem.span(text), 10) else 29;
        var offset: usize = 0;
        for (calls ++ more_calls, 0..) |call, i| for ([_]bool{ false, true }) |query| for ([_]bool{ false, true }) |warm| for (std.enums.values(Around)) |around| {
            const sql = i == 0 or i >= calls.len and (std.mem.startsWith(u8, call.name, "returning") or std.mem.startsWith(u8, call.name, "update"));
            // Zova's own calls want a transaction beside an open query.
            if (query and around == .none and !sql) continue;
            // The suite runs those on one file.
            if (warm and self.paths.len > 1 and stride > 1) continue;
            const case: Case = .{ .call = call, .query = query, .around = around, .warm = warm };
            if (warm) allocator.free(try self.stores(case));
            const found = self.found;
            var result: []u8 = undefined;
            const made = try self.once(case, null, &result);
            defer allocator.free(result);
            const stored = around != .rollback and around != .rollback_without_memory;
            if (stored and std.mem.eql(u8, result, if (around == .none) before else marked)) {
                std.debug.print("{s}{s}, {t} stores nothing without a fault\n", .{ call.name, if (query) " beside a query" else "", around });
                return error.TestUnexpectedResult;
            }
            for (std.enums.values(Failures)) |failures| {
                const points = if (failures == .interrupt) made.interrupts else made.allocations;
                // Another offset each time, so that the cases share the points.
                offset += 1;
                var at = offset % stride + 1;
                while (at <= points) : (at += stride) {
                    var faulty = case;
                    faulty.at = at;
                    faulty.failures = failures;
                    _ = try self.once(faulty, result, null);
                }
            }
            std.debug.print("{s}{s}{s}, {t}: {d} allocations, {d} interrupts, {d} findings\n", .{ call.name, if (query) " beside a query" else "", if (warm) " again" else "", around, made.allocations, made.interrupts, self.found - found });
        };
        std.debug.print("{d} files: {d} runs, {d} transactions given up, {d} findings\n", .{ self.paths.len, self.runs, self.dropped, self.found });
    }

    fn stores(self: *Sweep, case: Case) ![]u8 {
        var result: []u8 = undefined;
        _ = try self.once(case, null, &result);
        return result;
    }
};

fn sweepSet(split: bool) !void {
    try memory.install();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var paths: [4][:0]const u8 = undefined;
    for (&paths, [_][]const u8{ "memory.zova", "objects.zova", "vectors.zova", "graphs.zova" }) |*path, name| {
        path.* = try test_support.testingDbPath(try arena.allocator().alloc(u8, std.fs.max_path_bytes), &tmp.sub_path, name);
    }
    {
        var db = try Database.create(paths[0]);
        defer db.deinit();
        try db.exec("create table t(id integer primary key, x); insert into t values (50, 'old'), (51, 'old'); create table q(x); insert into q values (1), (2), (3); create table later(x)");
        try db.kvPut("ns", "old", "value");
        try db.createGraph("default");
        try db.putGraphNodes(&.{ .{ .node_id = "x", .kind = "k" }, .{ .node_id = "y", .kind = "k" } });
        try db.putGraphEdge(.{ .from_node_id = "x", .edge_type = "e", .to_node_id = "x" });
        try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .cosine });
        _ = try db.putObject("old");
        if (split) {
            _ = try db.splitObjectStore(paths[1]);
            _ = try db.splitVectorStore(paths[2]);
            _ = try db.splitGraphStore(paths[3]);
        }
    }
    const files = paths[0..if (split) 4 else 1];
    var templates: [4][]const u8 = undefined;
    for (files, templates[0..files.len]) |path, *data| data.* = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, arena.allocator(), .limited(16 << 20));
    var sweep = try Sweep.open(files, templates[0..files.len]);
    defer sweep.close();
    defer allocator.free(sweep.before);
    defer allocator.free(sweep.marked);
    try sweep.all();
    try std.testing.expectEqual(0, sweep.found);
}

test "a failed allocation leaves no half of a call and no open transaction (#837)" {
    try sweepSet(false);
}

test "a failed allocation leaves no half of a call in a set of four files (#837)" {
    try sweepSet(true);
}

/// The calls that run statements on SQLite itself inside the caller's
/// transaction (#849).
const RawCall = enum {
    page,
    outcome,
    prepare,
    /// SQLite's R-Tree keeps a BLOB handle open, which the prepare closes
    /// with a savepoint (#887).
    prepare_rtree,

    fn prepares(call: RawCall) bool {
        return call == .prepare or call == .prepare_rtree;
    }

    fn run(call: RawCall, db: *Database) !void {
        switch (call) {
            .page => {
                var page = try db.readTrackingPage(allocator, "t", "c", null, .{});
                page.deinit();
            },
            .outcome => _ = try db.recordedPreparedOutcome(@splat(1)),
            .prepare, .prepare_rtree => _ = try db.prepareTransaction(@splat(1)),
        }
    }
};

const Place = enum { one_file, with_store, in_memory };

/// Every allocation and interrupt of `call` fails once. Returns how often
/// SQLite ended the caller's transaction for it.
fn sweepRawCall(call: RawCall, place: Place, failures: Failures) !usize {
    try memory.install();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const main = if (place == .in_memory) ":memory:" else try test_support.testingDbPath(&buffers[0], &tmp.sub_path, "raw.zova");
    var a = try Database.create(main);
    defer a.deinit();
    try a.exec("create table t(id integer primary key, x); create table p(id integer primary key, x)");
    if (call == .prepare_rtree) try a.exec("create virtual table r using rtree(id, x0, x1)");
    var heard: ?zova.NotificationSubscription = if (call == .prepare_rtree) try a.listen("ch") else null;
    defer if (heard) |*h| h.deinit();
    try a.trackTable("t", .{ .keys = 1_000_000, .bytes = 1_000_000_000 });
    _ = try a.registerTrackingConsumer("t", "c", .{});
    if (place == .with_store) _ = try a.splitObjectStore(try test_support.testingDbPath(&buffers[1], &tmp.sub_path, "store.zova"));
    var other: ?Database = if (place == .in_memory) null else try Database.open(main);
    defer if (other) |*b| b.deinit();
    const b = if (other) |*b| b else &a;

    var ended: usize = 0;
    var at: usize = 1;
    while (true) : (at += 1) {
        const table = if (at % 2 == 0) "t" else "p";
        errdefer std.debug.print("^ {t} {t} {t} at {d}, then {s}\n", .{ call, place, failures, at, table });
        var buffer: [64]u8 = undefined;
        const next = try std.fmt.bufPrintSentinel(&buffer, "insert into {s} values (9, 1)", .{table}, 0);
        if (call.prepares()) try a.beginPreparable(.{ .writes = &.{.main} }) else try a.begin();
        try a.exec("insert into t values (1, 1), (2, 1), (3, 1)");
        if (call == .prepare_rtree) try a.exec("insert into r values (1, 1, 2); select zova_notify('ch', 'x')");
        const case: Case = .{ .call = nothing, .around = .none, .at = at, .failures = failures };
        Sweep.arm(&a, case);
        const result: anyerror!void = call.run(&a);
        const points = if (failures == .interrupt) interrupt.count else memory.count;
        Sweep.disarm();
        const failed = std.meta.isError(result);
        const gone = c.sqlite3_get_autocommit(a.sqlite_db.handle) != 0;
        if (gone and failed) ended += 1;
        if (call.prepares()) {
            // It ends the transaction whatever its result: nothing is
            // refused after it, and no file stays reserved.
            try std.testing.expect(gone);
            const listed = try b.preparedTransactions(allocator);
            defer allocator.free(listed);
            if (!failed) try std.testing.expectEqual(1, listed.len);
            if (listed.len != 0) _ = try b.resolvePrepared(@splat(1), .abort);
            try b.exec("insert into p values (5, 1)");
            try a.exec(next);
            try std.testing.expectEqual(0, try test_support.testingCount(b, "select count(*) from t where id < 5"));
            _ = try b.forgetPrepared(@splat(1));
            if (heard) |*h| try std.testing.expectEqual(null, try h.tryReceive(allocator));
        } else if (gone and place == .in_memory) {
            // SQLite's rule: the next write is saved by itself.
            try a.exec(next);
            try std.testing.expectError(error.SqliteError, a.commit());
            try std.testing.expectEqual(0, try test_support.testingCount(b, "select count(*) from t where id < 5"));
        } else if (gone) {
            try std.testing.expect(failed);
            try b.exec("insert into p values (5, 1)");
            try std.testing.expectError(error.Conflict, a.exec(next));
            try std.testing.expectError(error.Conflict, call.run(&a));
            try std.testing.expectError(error.Conflict, a.commit());
            try std.testing.expectEqual(0, try test_support.testingCount(b, "select (select count(*) from t) + (select count(*) from p where id = 9)"));
            try a.rollback();
        } else {
            const end: anyerror!void = if (a.exec(next)) |_| a.commit() else |err| err;
            if (!failed) try end;
            const saved: i64 = if (std.meta.isError(end)) 0 else 4;
            try std.testing.expectEqual(saved, try test_support.testingCount(b, "select (select count(*) from t) + (select count(*) from p)"));
            // On files a commit that lost the transaction is followed by the
            // caller's rollback (#866).
            if (c.sqlite3_get_autocommit(a.sqlite_db.handle) == 0 or (std.meta.isError(end) and place != .in_memory)) try a.rollback();
        }
        // Nothing of the failure is left in the next transaction.
        try a.begin();
        try a.exec("delete from t; delete from p; insert into t values (7, 1)");
        if (!call.prepares()) try call.run(&a);
        try a.exec("delete from t");
        try a.commit();
        if (at > points) return ended;
    }
}

test "a call that runs its own statements leaves no half of a transaction without memory (#849)" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]RawCall{ .page, .prepare, .prepare_rtree }) |call| {
        var ended: usize = 0;
        for (std.enums.values(Place)) |place| {
            // An in-memory database has no prepared transactions.
            if (call.prepares() and place == .in_memory) continue;
            for (std.enums.values(Failures)) |failures| {
                ended += try sweepRawCall(call, place, failures);
            }
        }
        try std.testing.expect(ended != 0);
    }
    for (std.enums.values(Place)) |place| for (std.enums.values(Failures)) |failures| {
        _ = try sweepRawCall(.outcome, place, failures);
    };
}

test "a tracking status without memory or interrupted frees everything once (#867)" {
    if (!cwal_set.available) return error.SkipZigTest;
    try memory.install();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    for ([_][:0]const u8{ ":memory:", try test_support.testingDbPath(&buffer, &tmp.sub_path, "status.zova") }) |path| {
        var db = try Database.create(path);
        defer db.deinit();
        try db.exec("create table t(id integer primary key, x)");
        try db.trackTable("t", .{ .keys = 1_000_000, .bytes = 1_000_000_000 });
        _ = try db.registerTrackingConsumer("t", "a", .{});
        _ = try db.registerTrackingConsumer("t", "b", .{});
        try db.exec("insert into t values (1, 1), (2, 1)");
        // This one reports memory that is freed twice or not at all.
        const own = db.tracker.?.allocator;
        defer db.tracker.?.allocator = own;
        db.tracker.?.allocator = allocator;
        for (std.enums.values(Failures)) |failures| {
            var failed: usize = 0;
            var at: usize = 1;
            while (true) : (at += 1) {
                errdefer std.debug.print("^ {s} {t} at {d}\n", .{ path, failures, at });
                Sweep.arm(&db, .{ .call = nothing, .around = .none, .at = at, .failures = failures });
                const result = db.trackingStatus(allocator, "t", .{ .physical_pages = true });
                const points = if (failures == .interrupt) interrupt.count else memory.count;
                Sweep.disarm();
                if (result) |st| {
                    var status = st;
                    status.deinit(allocator);
                } else |_| failed += 1;
                var status = try db.trackingStatus(allocator, "t", .{ .physical_pages = true });
                defer status.deinit(allocator);
                try std.testing.expectEqualStrings("t", status.name.?);
                try std.testing.expectEqual(2, status.consumers.len);
                if (at > points) break;
            }
            try std.testing.expect(failed != 0);
        }
    }
}

test "a write to an R-Tree table without memory or interrupted keeps no read (#871)" {
    if (!cwal_set.available) return error.SkipZigTest;
    try memory.install();
    // The last one always fails, with a key that is there twice, and SQLite
    // keeps a read then.
    const writes = [_][:0]const u8{ "insert into r values (4, 0, 1), (5, 0, 1)", "insert into r select x + 10, x, x + 1 from t", "insert into r values (6, 0, 1), (6, 0, 1)" };
    const in_a_row = writes[0] ++ ";" ++ writes[1] ++ ";" ++ writes[2];
    // Few commits, which take most of the time on some disks: another handle
    // saves in every eighth round, and outside a transaction each write is
    // swept alone, so that none is saved before it.
    for (writes ++ .{in_a_row}, 0..) |write, i| for (std.enums.values(Failures)) |failures| {
        const transaction = i == writes.len;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try test_support.testingDbPath(&buffer, &tmp.sub_path, "rtree.zova");
        var a = try Database.create(path);
        defer a.deinit();
        try a.exec("create table t(x); insert into t values (1), (2), (3); create virtual table r using rtree(id, lo, hi)");
        var b = try Database.open(path);
        defer b.deinit();
        var failed: usize = 0;
        var at: usize = 1;
        while (true) : (at += 1) {
            errdefer std.debug.print("^ {s}, {t} at {d}\n", .{ write, failures, at });
            if (transaction) try a.begin();
            Sweep.arm(&a, .{ .call = nothing, .around = .none, .at = at, .failures = failures });
            const result = a.exec(write);
            const points = if (failures == .interrupt) interrupt.count else memory.count;
            Sweep.disarm();
            if (result) |_| {} else |err| failed += @intFromBool(err != error.Constraint);
            const handle = a.sqlite_db.handle;
            if (c.sqlite3_get_autocommit(handle) != 0) try std.testing.expectEqual(c.SQLITE_TXN_NONE, c.sqlite3_txn_state(handle, null));
            if (transaction) try a.rollback();
            try std.testing.expectEqual(c.SQLITE_TXN_NONE, c.sqlite3_txn_state(handle, null));
            // The next query sees what another handle saved since.
            if (at % 8 == 0) try b.exec("update t set x = x + 1");
            try std.testing.expectEqual(try test_support.testingCount(&b, "select max(x) from t"), try test_support.testingCount(&a, "select max(x) from t"));
            if (try test_support.testingCount(&a, "select count(*) from r") != 0) try a.exec("delete from r");
            if (at > points) break;
        }
        try std.testing.expect(failed != 0);
    };
}
