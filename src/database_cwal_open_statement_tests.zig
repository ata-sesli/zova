//! Statements that overlap on one CWAL handle in autocommit mode (#657,
//! #658): a write with rows still to return (`RETURNING`) keeps its files
//! until it ends, whatever else runs on the handle, and a write beside an
//! open query is saved when the write itself ends. A write that reported
//! success is there on a fresh handle, after a reopen without the `-shm`,
//! and in a copy of the files made at any moment, as a kill would leave
//! them. Built with CWAL's test hooks (build.zig: test-cwal-membership).

const std = @import("std");
const zova = @import("zova.zig");
const membership = @import("database_cwal_membership_tests.zig");
const sqlite = @import("sqlite.zig");

const Database = zova.Database;
const Dir = membership.Dir;
const setMutation = membership.setMutation;
const fail = membership.fail;

var value_buf: [100]u8 = undefined;

/// Main holds `r(n, w)` with rows 1 to 3; the store holds `v(a)` with rows
/// 1 and 2, and is schema `vector_store`. Two handles, `a` and `b`.
pub const Pair = struct {
    d: Dir,
    main: [:0]const u8,
    store: ?[:0]const u8,
    a: Database = undefined,
    b: Database = undefined,
    open: [4]?sqlite.Statement = @splat(null),
    copies: usize = 0,
    seen: std.ArrayList(u8) = .empty,

    /// One step: a handle, what it does, and what it gets.
    pub const Step = struct { u8, []const u8, [:0]const u8, []const u8 };

    pub fn init(self: *Pair, store: bool) !void {
        self.* = .{ .d = Dir.init(), .main = undefined, .store = null };
        errdefer self.d.deinit();
        self.main = try self.d.path("main.zova");
        if (store) {
            self.store = try self.d.path("s.zova");
            try membership.createSet(self.main, self.store.?);
        } else {
            var n = try Database.create(self.main);
            n.deinit();
        }
        {
            var s = try Database.open(self.main);
            defer s.deinit();
            try s.exec("create table r(n, w); insert into r values (1, '-'), (2, '-'), (3, '-')");
            if (store) try s.sqlite_db.exec("create table vector_store.v(a); insert into vector_store.v values (1), (2)");
        }
        self.a = try Database.openWithOptions(self.main, .{ .busy_timeout_ms = 100 });
        errdefer self.a.deinit();
        self.b = try Database.openWithOptions(self.main, .{ .busy_timeout_ms = 100 });
        _ = sqlite.c.sqlite3_create_function_v2(self.a.sqlite_db.handle, "call", 1, sqlite.c.SQLITE_UTF8, self, call, null, null, null);
    }

    pub fn closeHandles(self: *Pair) void {
        for (&self.open) |*slot| if (slot.*) |*st| {
            st.deinit();
            slot.* = null;
        };
        self.a.deinit();
        self.b.deinit();
    }

    /// `call('a sql; b sql')`: the function runs each statement on the
    /// handle its first letter names, or the step a word after `!` names,
    /// and returns the first error's name.
    fn call(ctx: ?*sqlite.c.sqlite3_context, _: c_int, argv: [*c]?*sqlite.c.sqlite3_value) callconv(.c) void {
        const self: *Pair = @ptrCast(@alignCast(sqlite.c.sqlite3_user_data(ctx).?));
        var parts = std.mem.splitScalar(u8, std.mem.span(sqlite.c.sqlite3_value_text(argv[0])), ';');
        while (parts.next()) |raw| {
            const part = std.mem.trim(u8, raw, " ");
            var buf: [300]u8 = undefined;
            const sql = std.fmt.bufPrintSentinel(&buf, "{s}", .{part[2..]}, 0) catch unreachable;
            const h = if (part[0] == 'a') &self.a else &self.b;
            const step = if (sql[0] == '!') sql[1..] else "exec";
            const what: []const u8 = if (self.run(h, step, sql)) |x| x else |err| @errorName(err);
            if (std.mem.eql(u8, what, "ok")) continue;
            // An error of the other handle is part of the scene.
            if (part[0] == 'b') {
                self.seen.appendSlice(std.testing.allocator, what) catch unreachable;
                continue;
            }
            return sqlite.c.sqlite3_result_error(ctx, what.ptr, @intCast(what.len));
        }
        sqlite.c.sqlite3_result_int(ctx, 1);
    }

    fn slotOf(what: []const u8) usize {
        const last = what[what.len - 1];
        return if (std.ascii.isDigit(last)) last - '0' else 0;
    }

    pub fn value(h: *Database, sql: [:0]const u8) ![]const u8 {
        var st = try h.sqlite_db.prepare(sql);
        defer st.deinit();
        if (try st.step() != .row) return "none";
        return std.fmt.bufPrint(&value_buf, "{s}", .{st.columnText(0)});
    }

    pub fn run(self: *Pair, h: *Database, what: []const u8, sql: [:0]const u8) ![]const u8 {
        const is = struct {
            fn is(x: []const u8, y: []const u8) bool {
                return std.mem.startsWith(u8, x, y);
            }
        }.is;
        const slot = &self.open[slotOf(what)];
        if (is(what, "exec")) {
            try h.exec(sql);
        } else if (is(what, "one")) {
            return value(h, sql);
        } else if (is(what, "open")) {
            if (slot.* == null) slot.* = try h.sqlite_db.prepare(sql);
            return @tagName(try slot.*.?.step());
        } else if (is(what, "column")) {
            return std.fmt.bufPrint(&value_buf, "{s}", .{slot.*.?.columnText(0)});
        } else if (is(what, "next")) {
            return @tagName(try slot.*.?.step());
        } else if (is(what, "done")) {
            while (try slot.*.?.step() == .row) {}
        } else if (is(what, "reset")) {
            try slot.*.?.reset();
        } else if (is(what, "drop")) {
            slot.*.?.deinit();
            slot.* = null;
        } else if (is(what, "copy")) {
            return self.afterKill(sql);
        } else if (is(what, "begin")) {
            try h.begin();
        } else if (is(what, "immediate")) {
            try h.beginImmediate();
        } else if (is(what, "commit")) {
            try h.commit();
        } else if (is(what, "rollback")) {
            try h.rollback();
        } else if (is(what, "savepoint")) {
            try h.savepoint("zz");
        } else if (is(what, "release")) {
            try h.releaseSavepoint("zz");
        } else if (is(what, "vector")) {
            try h.putVector("v", "k", .{ .f32 = &.{ 1, 1 } });
        } else if (is(what, "has")) {
            return if (try h.hasVector("v", "a")) "yes" else "no";
        } else if (is(what, "kv")) {
            try h.kvPut("ns", "k", "v");
        } else if (is(what, "keys")) {
            try h.kvPutMany("ns", &.{ .{ .key = "k", .value = "v" }, .{ .key = "l", .value = "w" } });
        } else if (is(what, "delete")) {
            try h.deleteObject(@splat(7));
        } else if (is(what, "trgm")) {
            try h.installExtension("trgm");
        } else if (is(what, "stuck")) {
            return if (h.sqlite_db.conflicted()) "yes" else "no";
        } else if (is(what, "object")) {
            _ = try h.putObject("some bytes");
        } else if (is(what, "checkpoint")) {
            _ = try h.checkpoint(.passive);
        } else if (is(what, "full")) {
            _ = try h.checkpoint(.full);
        } else if (is(what, "truncate")) {
            _ = try h.checkpoint(.truncate);
        } else if (is(what, "interrupt")) {
            sqlite.c.sqlite3_interrupt(h.sqlite_db.handle);
        } else if (is(what, "lose")) {
            // Like a Zova call that fails, and an interrupt that keeps it
            // from being undone. It lasts beside an open statement.
            const owner = try h.sqlite_db.startSavepoint("zova_call");
            try h.exec("insert into r values (5, 'half')");
            sqlite.c.sqlite3_interrupt(h.sqlite_db.handle);
            h.sqlite_db.undoSavepoint("zova_call", owner);
        } else if (is(what, "abandon")) {
            h.sqlite_db.abandonTransaction(.caller);
        } else if (is(what, "auto")) {
            return if (sqlite.c.sqlite3_get_autocommit(h.sqlite_db.handle) == 0) "open" else "closed";
        } else if (is(what, "reclaim")) {
            _ = try h.reclaimSpace(.{});
        } else if (is(what, "vacuum")) {
            try h.vacuum();
        } else if (is(what, "changed")) {
            return if (try h.hasChanged()) "yes" else "no";
        } else if (is(what, "bind")) {
            const path = try self.d.path("extra.zova");
            zova.createVectorStore(path) catch {};
            try h.bindNamedStore(.vector, "extra", path);
        } else if (is(what, "unbind")) {
            try h.unbindVectorStore();
        } else if (is(what, "backup") or is(what, "compact")) {
            self.copies += 1;
            var buf: [40]u8 = undefined;
            const out = try self.d.path(try std.fmt.bufPrint(&buf, "out{d}.zova", .{self.copies}));
            const files = self.store != null;
            if (what[0] == 'b') try h.backupTo(out, .{ .store_files = files }) else try h.compactTo(out, .{ .store_files = files });
        } else return error.UnknownStep;
        return "ok";
    }

    /// The files as a kill would leave them now, without the `-shm` and the
    /// coordination files, opened anew.
    fn afterKill(self: *Pair, sql: [:0]const u8) ![]const u8 {
        self.copies += 1;
        const dir = self.d.tmp.dir;
        var name: [40]u8 = undefined;
        const sub = try std.fmt.bufPrint(&name, "kill{d}", .{self.copies});
        try dir.createDir(std.testing.io, sub, .default_dir);
        for ([_][]const u8{ "main.zova", "main.zova-wal", "s.zova", "s.zova-wal" }) |file| {
            var to: [60]u8 = undefined;
            dir.copyFile(file, dir, try std.fmt.bufPrint(&to, "{s}/{s}", .{ sub, file }), std.testing.io, .{}) catch |err| {
                if (err != error.FileNotFound) return err;
            };
        }
        var path: [60]u8 = undefined;
        const main = try self.d.path(try std.fmt.bufPrint(&path, "{s}/main.zova", .{sub}));
        // Main names its store by its path, so only a single file opens.
        std.debug.assert(self.store == null);
        var f = try Database.open(main);
        defer f.deinit();
        try membership.expectHealthy(&f);
        return value(&f, sql);
    }

    /// Everything closed: a fresh handle, and one without the `-shm`, both
    /// see `want` and pass SQLite's check.
    pub fn finish(self: *Pair, sql: [:0]const u8, want: []const u8) !void {
        {
            var f = try Database.open(self.main);
            defer f.deinit();
            try std.testing.expectEqualStrings(want, try value(&f, sql));
            try membership.expectHealthy(&f);
        }
        self.closeHandles();
        for ([_][]const u8{ "main.zova-shm", "s.zova-shm" }) |file| self.d.tmp.dir.deleteFile(std.testing.io, file) catch {};
        var f = try Database.open(self.main);
        defer f.deinit();
        try std.testing.expectEqualStrings(want, try value(&f, sql));
        try membership.expectHealthy(&f);
    }
};

pub const all_rows = "select group_concat(n || w, ' ') from (select n, w from r order by n, w)";

/// Run `steps`; null when each got what it wants and `want` is there after
/// everything, else a description.
pub fn play(store: bool, steps: []const Pair.Step, sql: [:0]const u8, want: []const u8, quiet: bool) !bool {
    var pair: Pair = undefined;
    try pair.init(store);
    defer pair.d.deinit();
    defer pair.seen.deinit(std.testing.allocator);
    var closed = false;
    defer if (!closed) pair.closeHandles();
    for (steps, 0..) |step, i| {
        const h = if (step[0] == 'a') &pair.a else &pair.b;
        const got: []const u8 = if (pair.run(h, step[1], step[2])) |x| x else |err| @errorName(err);
        if (std.mem.eql(u8, got, step[3])) continue;
        if (!quiet) std.debug.print("step {d} ({c} {s} {s}): {s}, not {s}\n", .{ i, step[0], step[1], step[2], got, step[3] });
        return false;
    }
    const end = pair.finish(sql, want);
    closed = true;
    end catch |err| {
        if (!quiet) std.debug.print("after {s} {s}: {s}\n", .{ steps[0][2], steps[1][2], @errorName(err) });
        return false;
    };
    return true;
}

fn expectPlay(store: bool, steps: []const Pair.Step, sql: [:0]const u8, want: []const u8) !void {
    if (!try play(store, steps, sql, want, false)) return error.TestUnexpectedResult;
}

/// What runs on `a` between two rows of its open write.
const Between = struct { what: []const u8, sql: [:0]const u8 = "", got: []const u8 = "ok", rows: []const u8 = "" };

const betweens = [_]Between{
    .{ .what = "one", .sql = "select count(*) from r", .got = "6" },
    .{ .what = "one", .sql = "select call('a select 1 from r')", .got = "1" },
    .{ .what = "one", .sql = "pragma user_version", .got = "0" },
    .{ .what = "exec", .sql = "pragma table_info(r)" },
    .{ .what = "exec", .sql = "insert into r values (9, 'i')", .rows = " 9i" },
    .{ .what = "one", .sql = "insert into r values (9, 'i') returning n", .got = "9", .rows = " 9i" },
    .{ .what = "one", .sql = "select call('a insert into r values (9, ''i'')')", .got = "1", .rows = " 9i" },
    .{ .what = "exec", .sql = "insert into r values (9)", .got = "SqliteError" },
    .{ .what = "exec", .sql = "savepoint x", .got = "Busy" },
    .{ .what = "exec", .sql = "commit", .got = "SqliteError" },
    .{ .what = "exec", .sql = "rollback", .got = "SqliteError" },
    .{ .what = "savepoint", .got = "Busy" },
    .{ .what = "vector", .got = "Busy" },
    .{ .what = "object", .got = "Busy" },
    .{ .what = "checkpoint", .got = "ObjectTransactionActive" },
    .{ .what = "bind", .got = "ObjectTransactionActive" },
    .{ .what = "unbind", .got = "ObjectTransactionActive" },
    .{ .what = "exec", .sql = "vacuum", .got = "SqliteError" },
    .{ .what = "vacuum", .got = "Busy" },
    .{ .what = "backup", .got = "Busy" },
    .{ .what = "compact", .got = "Busy" },
    .{ .what = "reclaim", .got = "Busy" },
    .{ .what = "changed", .got = "yes" },
    .{ .what = "exec", .sql = ";commit", .got = "SqliteError" },
    .{ .what = "exec", .sql = "\xef\xbb\xbf/* x */ end", .got = "SqliteError" },
    // Zova's calls from a SQL function: the function returns their error.
    .{ .what = "one", .sql = "select call('a !vector')", .got = "SqliteError" },
    .{ .what = "one", .sql = "select call('a !bind')", .got = "SqliteError" },
    .{ .what = "one", .sql = "select call('a !unbind')", .got = "SqliteError" },
};

const returning = "insert into r select n + 10, 'a' from r returning n";

fn between(store: bool, x: Between, end: []const u8, quiet: bool) !bool {
    if (!store and std.mem.indexOf(u8, x.what, "unbind") != null) return true;
    var buf: [100]u8 = undefined;
    const want = try std.fmt.bufPrint(&buf, "1- 2- 3-{s} 11a 12a 13a 20b", .{x.rows});
    return play(store, &.{
        .{ 'a', "open", returning, "row" },
        .{ 'a', x.what, x.sql, x.got },
        // `a` still holds main.
        .{ 'b', "exec", "insert into r values (19, 'b')", "Busy" },
        .{ 'a', end, "", "ok" },
        .{ 'b', "exec", "insert into r values (20, 'b')", "ok" },
    }, all_rows, want, quiet);
}

test "#657: a write with rows left keeps its files and is saved, whatever runs in between" {
    for ([_]bool{ false, true }) |store| for (betweens) |x| for ([_][]const u8{ "done", "reset", "drop" }) |end| {
        if (!try between(store, x, end, false)) {
            std.debug.print("^ store {}, between: {s} {s}, end: {s}\n", .{ store, x.what, x.sql, end });
            return error.TestUnexpectedResult;
        }
    };
}

const Case = struct {
    name: []const u8,
    /// Main alone, main with its store, or both.
    where: enum { file, set, both } = .both,
    steps: []const Pair.Step,
    /// The rows of `r`, `w` after `n`, in order.
    want: []const u8,
};

const ok = "ok";
const both_files = "select n from r union all select 100 + count(*) from vector_store.v union all select 200 + count(*) from r";

const query_cases = [_]Case{
    .{
        .name = "a write beside a query is saved when it ends, and the query keeps its view",
        .steps = &.{
            .{ 'a', "open", "select n from r union all select 200 + count(*) from r", "row" },
            .{ 'a', "exec", "insert into r values (9, 'a')", ok },
            .{ 'b', "one", "select count(*) from r", "4" },
            // The query's handle keeps the file it wrote.
            .{ 'b', "one", "pragma wal_checkpoint", "1" },
            .{ 'b', "exec", "create table other(x)", "Busy" },
            .{ 'a', "next", "", "row" },
            .{ 'a', "next", "", "row" },
            // As in SQLite, a query sees its own connection's writes.
            .{ 'a', "next", "", "row" },
            .{ 'a', "column", "", "9" },
            .{ 'a', "next", "", "row" },
            .{ 'a', "column", "", "204" },
            .{ 'a', "one", "select count(*) from r", "4" },
            .{ 'a', "done", "", ok },
        },
        .want = "1- 2- 3- 9a",
    },
    .{ .name = "a kill after the write keeps it", .where = .file, .steps = &.{
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "copy", "select count(*) from r where n = 9", "1" },
        .{ 'a', "exec", "insert into r values (10, 'a') returning n", ok },
        .{ 'a', "copy", "select count(*) from r where n = 10", "1" },
        .{ 'a', "done", "", ok },
    }, .want = "1- 2- 3- 9a 10a" },
    .{
        .name = "another handle's commit after the write loses neither",
        .where = .set,
        .steps = &.{
            .{ 'a', "open", both_files, "row" },
            .{ 'a', "exec", "insert into r values (9, 'a')", ok },
            .{ 'b', "exec", "insert into vector_store.v values (3)", ok },
            .{ 'a', "next", "", "row" },
            .{ 'a', "next", "", "row" },
            .{ 'a', "next", "", "row" },
            .{ 'a', "next", "", "row" },
            // Not the other handle's: the view is the one it started with.
            .{ 'a', "column", "", "102" },
            .{ 'a', "next", "", "row" },
            .{ 'a', "column", "", "204" },
            .{ 'a', "next", "", "done" },
            .{ 'b', "one", "select count(*) from vector_store.v", "3" },
        },
        .want = "1- 2- 3- 9a",
    },
    .{ .name = "a write after another handle's commit to a file the query read is refused", .where = .set, .steps = &.{
        .{ 'a', "open", both_files, "row" },
        .{ 'a', "exec", "insert into r values (8, 'a')", ok },
        .{ 'b', "exec", "insert into vector_store.v values (3)", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", "Conflict" },
        .{ 'a', "exec", "insert into r values (9, 'a')", "Conflict" },
        .{ 'a', "one", "select count(*) from r", "4" },
        .{ 'a', "done", "", ok },
        .{ 'a', "exec", "insert into r values (10, 'a')", ok },
    }, .want = "1- 2- 3- 8a 10a" },
    .{ .name = "a loop's writes keep their file until the query ends", .steps = &.{
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", "update r set w = 'x' where n = 1", ok },
        .{ 'b', "exec", "insert into r values (19, 'b')", "Busy" },
        .{ 'a', "next", "", "row" },
        .{ 'a', "exec", "update r set w = 'x' where n = 2", ok },
        .{ 'b', "one", "select count(*) from r where w = 'x'", "2" },
        .{ 'a', "next", "", "row" },
        .{ 'a', "exec", "update r set w = 'x' where n = 3", ok },
        .{ 'a', "next", "", "done" },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    }, .want = "1x 2x 3x 20b" },
    .{ .name = "two queries: the last one to end lets the files go", .where = .set, .steps = &.{
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "open1", both_files, "row" },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "next", "", "row" },
        .{ 'a', "exec", "insert into vector_store.v values (3)", ok },
        .{ 'a', "done", "", ok },
        .{ 'b', "exec", "insert into r values (19, 'b')", "Busy" },
        .{ 'b', "exec", "insert into vector_store.v values (4)", "Busy" },
        .{ 'a', "exec", "insert into r values (10, 'a')", ok },
        .{ 'a', "reset1", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
        .{ 'b', "one", "select count(*) from vector_store.v", "3" },
    }, .want = "1- 2- 3- 9a 10a 20b" },
    .{ .name = "two queries and an open write", .steps = &.{
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "open1", "select w from r", "row" },
        .{ 'a', "open2", returning, "row" },
        .{ 'a', "next", "", "row" },
        .{ 'a', "done1", "", ok },
        .{ 'b', "one", "select count(*) from r", "3" },
        .{ 'a', "done2", "", ok },
        .{ 'b', "one", "select count(*) from r", "6" },
        .{ 'b', "exec", "insert into r values (19, 'b')", "Busy" },
        .{ 'a', "drop", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    }, .want = "1- 2- 3- 11a 12a 13a 20b" },
    .{ .name = "a checkpoint before, and the WAL starts again under the query", .steps = &.{
        .{ 'b', "checkpoint", "", ok },
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "next", "", "row" },
        .{ 'a', "exec", "insert into r values (10, 'a')", ok },
        .{ 'b', "one", "select count(*) from r", "5" },
        .{ 'a', "next", "", "row" },
        .{ 'a', "column", "", "3" },
        .{ 'a', "done", "", ok },
        .{ 'b', "checkpoint", "", ok },
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", "insert into r values (11, 'a')", ok },
        .{ 'a', "done", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    }, .want = "1- 2- 3- 9a 10a 11a 20b" },
    .{
        .name = "two handles that each hold a file and want the other's",
        .where = .set,
        .steps = &.{
            .{ 'b', "open1", "select a from vector_store.v", "row" },
            .{ 'b', "exec", "insert into vector_store.v values (3)", ok },
            .{ 'a', "open", "select n from r", "row" },
            // A query's read covers every file, so its writes need them all.
            .{ 'a', "exec", "insert into r values (9, 'a')", "Busy" },
            .{ 'a', "exec", "insert into vector_store.v values (4)", "Conflict" },
            .{ 'b', "exec", "insert into r values (19, 'b')", ok },
            .{ 'a', "done", "", ok },
            .{ 'b', "done1", "", ok },
            .{ 'a', "exec", "insert into r values (9, 'a')", ok },
            .{ 'a', "exec", "insert into vector_store.v values (4)", ok },
            .{ 'b', "exec", "insert into r values (20, 'b')", ok },
            .{ 'b', "one", "select count(*) from vector_store.v", "4" },
        },
        .want = "1- 2- 3- 9a 19b 20b",
    },
    .{
        .name = "two handles with open writes that want each other's file",
        .where = .set,
        .steps = &.{
            .{ 'a', "open", returning, "row" },
            .{ 'b', "open1", "insert into vector_store.v values (3), (4) returning a", "row" },
            .{ 'a', "exec", "insert into vector_store.v values (5)", "Conflict" },
            .{ 'b', "exec", "insert into r values (19, 'b')", "Conflict" },
            // Each has read the file that the other holds.
            .{ 'a', "done", "", "Busy" },
            .{ 'b', "done1", "", ok },
            .{ 'b', "exec", "insert into r values (20, 'b')", ok },
            .{ 'a', "one", "select count(*) from vector_store.v", "4" },
            .{ 'a', "drop", "", ok },
        },
        .want = "1- 2- 3- 20b",
    },
    // SQLite takes the write lock of every file before it refuses this (#861).
    .{ .name = "a refused begin immediate beside a query keeps no file", .steps = &.{
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", "begin immediate", "SqliteError" },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
        .{ 'a', "exec", "begin exclusive", "SqliteError" },
        .{ 'b', "exec", "insert into r values (21, 'b')", ok },
        .{ 'a', "done", "", ok },
    }, .want = "1- 2- 3- 20b 21b" },
    .{ .name = "a savepoint after a refused begin immediate", .steps = &.{
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", "begin immediate", "SqliteError" },
        .{ 'a', "exec", "savepoint x", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "exec", "release x", ok },
        .{ 'a', "done", "", ok },
    }, .want = "1- 2- 3- 9a" },
    .{ .name = "a function's begin immediate in a query keeps no file", .steps = &.{
        .{ 'a', "open1", "select n from r", "row" },
        .{ 'a', "open2", "select call('a begin immediate') from r", "SqliteError" },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
        .{ 'a', "done1", "", ok },
    }, .want = "1- 2- 3- 20b" },
    .{
        .name = "a refused begin immediate inside a transaction keeps no file",
        .steps = &.{
            .{ 'a', "begin", "", ok },
            .{ 'a', "one", "select count(*) from r", "3" },
            .{ 'a', "exec", "begin immediate", "SqliteError" },
            .{ 'b', "exec", "insert into r values (20, 'b')", ok },
            .{ 'a', "exec", "; /* x */ BEGIN exclusive transaction", "SqliteError" },
            .{ 'b', "exec", "insert into r values (21, 'b')", ok },
            // The transaction goes on.
            .{ 'a', "one", "select count(*) from r", "3" },
            .{ 'a', "commit", "", ok },
        },
        .want = "1- 2- 3- 20b 21b",
    },
    .{ .name = "a refused begin immediate inside a savepoint, beside another handle's write", .steps = &.{
        .{ 'b', "immediate", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
        .{ 'a', "exec", "savepoint x", ok },
        .{ 'a', "exec", "begin immediate", "SqliteError" },
        .{ 'a', "one", "select count(*) from r", "3" },
        .{ 'a', "exec", "release x", ok },
        .{ 'b', "commit", "", ok },
    }, .want = "1- 2- 3- 20b" },
    .{ .name = "a refused begin immediate after a write keeps the write", .steps = &.{
        .{ 'a', "begin", "", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "exec", "begin immediate", "SqliteError" },
        .{ 'a', "exec", "insert into r values (10, 'a')", ok },
        .{ 'a', "commit", "", ok },
    }, .want = "1- 2- 3- 9a 10a" },
    .{ .name = "begin immediate waits for a query's files, then gives up", .steps = &.{
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'b', "immediate", "", "Busy" },
        .{ 'b', "exec", "begin immediate", "Busy" },
        .{ 'a', "done", "", ok },
        .{ 'b', "immediate", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
        .{ 'b', "commit", "", ok },
    }, .want = "1- 2- 3- 9a 20b" },
    .{ .name = "a query that fails lets its files go", .steps = &.{
        .{ 'a', "open", "select case n when 3 then abs(-9223372036854775807 - 1) else n end from r", "row" },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "next", "", "row" },
        .{ 'b', "exec", "insert into r values (19, 'b')", "Busy" },
        .{ 'a', "next", "", "SqliteError" },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
        .{ 'a', "drop", "", ok },
        .{ 'a', "exec", "insert into r values (10, 'a')", ok },
    }, .want = "1- 2- 3- 9a 10a 20b" },
    .{ .name = "a query stopped early", .steps = &.{
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "reset", "", ok },
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", "insert into r values (10, 'a')", ok },
        .{ 'a', "drop", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    }, .want = "1- 2- 3- 9a 10a 20b" },
    .{ .name = "a statement that fails keeps what SQLite keeps of it", .steps = &.{
        .{ 'a', "exec", "create unique index u on r(n)", ok },
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "exec", "insert into r values (10, 'a'), (1, 'a')", "Constraint" },
        .{ 'a', "exec", "insert or fail into r values (11, 'a'), (1, 'a'), (12, 'a')", "Constraint" },
        .{ 'b', "one", "select count(*) from r", "5" },
        .{ 'a', "exec", "insert into r values (13, 'a')", ok },
        .{ 'a', "done", "", ok },
    }, .want = "1- 2- 3- 9a 11a 13a" },
    .{ .name = "a write that breaks a deferred foreign key is refused, the ones before it stay", .steps = &.{
        .{ 'a', "exec", "pragma foreign_keys = on", ok },
        .{ 'a', "exec", "create table child(p references parent deferrable initially deferred)", ok },
        .{ 'a', "exec", "create table parent(p primary key)", ok },
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "exec", "insert into child values (1)", "Constraint" },
        .{ 'a', "exec", "insert into r values (10, 'a')", ok },
        .{ 'a', "one", "select count(*) from child", "0" },
        .{ 'a', "done", "", ok },
        .{ 'a', "open1", "insert into child values (1), (2) returning 1", "row" },
        .{ 'a', "reset1", "", "Constraint" },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    }, .want = "1- 2- 3- 9a 10a 20b" },
    .{ .name = "a function that writes inside a query's step", .steps = &.{
        .{ 'a', "open", "select call('a insert into r values (9, ''f''); b insert into r values (19, ''b''); a insert into r values (10, ''f'')')", "row" },
        .{ 'b', "one", "select count(*) from r", "5" },
        .{ 'a', "column", "", "1" },
        .{ 'a', "done", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    }, .want = "1- 2- 3- 9f 10f 20b" },
    .{ .name = "a function that writes, once per row", .steps = &.{
        .{ 'a', "open", "select call('a insert into r values (9, ''f'')') from r limit 2", "row" },
        .{ 'b', "one", "select count(*) from r", "4" },
        .{ 'a', "next", "", "row" },
        .{ 'b', "one", "select count(*) from r", "5" },
        .{ 'a', "drop", "", ok },
    }, .want = "1- 2- 3- 9f 9f" },
    .{ .name = "a function's write after another handle's commit is refused by the query's step", .where = .set, .steps = &.{
        .{ 'a', "open", "select call('b insert into vector_store.v values (3); a insert into r values (9, ''f'')'), count(*) from vector_store.v", "Conflict" },
        .{ 'a', "one", "select count(*) from r", "3" },
        .{ 'b', "one", "select count(*) from vector_store.v", "3" },
    }, .want = "1- 2- 3-" },
    .{ .name = "a function's write before another handle's commit", .where = .set, .steps = &.{
        .{ 'a', "open", "select call('a insert into r values (9, ''f'')'), count(*) from vector_store.v", "row" },
        .{ 'b', "exec", "insert into vector_store.v values (3)", ok },
        .{ 'a', "done", "", ok },
    }, .want = "1- 2- 3- 9f" },
    .{ .name = "commit and rollback text without a transaction", .steps = &.{
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "exec", "commit", "SqliteError" },
        .{ 'a', "exec", "rollback", "SqliteError" },
        .{ 'a', "next", "", "row" },
        .{ 'a', "done", "", ok },
    }, .want = "1- 2- 3- 9a" },
    .{ .name = "a refused write keeps no file from others", .steps = &.{
        .{ 'a', "open", "select n from r", "row" },
        .{ 'b', "exec", "insert into r values (19, 'b')", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", "Conflict" },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", "Conflict" },
        .{ 'b', "exec", "insert into r values (21, 'b')", ok },
        .{ 'a', "done", "", ok },
        .{ 'a', "exec", "insert into r values (10, 'a')", ok },
    }, .want = "1- 2- 3- 10a 19b 20b 21b" },
    .{ .name = "begin, and rollback, undo only what came after", .steps = &.{
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "begin", "", ok },
        .{ 'a', "exec", "insert into r values (10, 'a')", ok },
        .{ 'b', "one", "select count(*) from r", "4" },
        .{ 'a', "rollback", "", ok },
        .{ 'a', "drop", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    }, .want = "1- 2- 3- 9a 20b" },
    .{ .name = "begin text takes the query's read over", .steps = &.{
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "exec", "begin", ok },
        .{ 'a', "exec", "insert into r values (10, 'a')", ok },
        .{ 'a', "done", "", ok },
        .{ 'b', "one", "select count(*) from r", "4" },
        .{ 'a', "exec", "commit", ok },
    }, .want = "1- 2- 3- 9a 10a" },
    .{ .name = "savepoint text beside a query starts a transaction", .steps = &.{
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "exec", "savepoint x", ok },
        .{ 'a', "exec", "insert into r values (10, 'a')", ok },
        .{ 'a', "next", "", "row" },
        .{ 'b', "one", "select count(*) from r", "4" },
        .{ 'a', "exec", "release x", ok },
        .{ 'b', "one", "select count(*) from r", "5" },
        .{ 'a', "done", "", ok },
    }, .want = "1- 2- 3- 9a 10a" },
    .{ .name = "savepoint text beside a query, rolled back", .steps = &.{
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", "savepoint x", ok },
        .{ 'a', "exec", "insert into r values (10, 'a')", ok },
        .{ 'a', "exec", "rollback to x", ok },
        .{ 'a', "exec", "insert into r values (11, 'a')", ok },
        .{ 'a', "done", "", ok },
        .{ 'a', "exec", "release x", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    }, .want = "1- 2- 3- 11a 20b" },
    .{ .name = "Zova's write calls stay refused beside a query", .where = .set, .steps = &.{
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "vector", "", "Misuse" },
        .{ 'a', "object", "", "Misuse" },
        .{ 'a', "savepoint", "", "Misuse" },
        .{ 'a', "done", "", ok },
    }, .want = "1- 2- 3- 9a" },
    .{ .name = "an open write beside a query that ends first", .steps = &.{
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "open1", returning, "row" },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "done", "", ok },
        .{ 'b', "exec", "insert into r values (19, 'b')", "Busy" },
        .{ 'a', "one", "select count(*) from r", "7" },
        .{ 'a', "done1", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    }, .want = "1- 2- 3- 9a 11a 12a 13a 20b" },
    .{ .name = "an open write beside a query that ends last", .steps = &.{
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "open1", returning, "row" },
        .{ 'a', "done1", "", ok },
        .{ 'b', "one", "select count(*) from r", "6" },
        .{ 'a', "done", "", ok },
    }, .want = "1- 2- 3- 11a 12a 13a" },
    .{ .name = "an open write beside a query, and another handle's commit", .where = .set, .steps = &.{
        .{ 'a', "open", both_files, "row" },
        .{ 'a', "open1", returning, "row" },
        .{ 'b', "exec", "insert into vector_store.v values (3)", ok },
        .{ 'a', "done1", "", "Conflict" },
        .{ 'a', "done", "", ok },
    }, .want = "1- 2- 3-" },
    .{ .name = "TEMP tables beside a query", .where = .set, .steps = &.{
        .{ 'a', "exec", "create temp table t(x)", ok },
        .{ 'a', "open", both_files, "row" },
        .{ 'a', "exec", "insert into t values (1)", ok },
        .{ 'b', "exec", "insert into vector_store.v values (3)", ok },
        .{ 'a', "exec", "insert into t values (2)", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
        .{ 'a', "exec", "insert into t values (3)", ok },
        .{ 'a', "done", "", ok },
        .{ 'a', "one", "select count(*) from t", "3" },
    }, .want = "1- 2- 3- 20b" },
    .{ .name = "a schema change beside a query", .steps = &.{
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', "exec", "create table t(x)", ok },
        .{ 'a', "exec", "insert into t values (1)", ok },
        .{ 'a', "next", "", "row" },
        .{ 'a', "done", "", ok },
        .{ 'b', "one", "select count(*) from t", "1" },
    }, .want = "1- 2- 3-" },
    // The WAL is fully copied, and emptied before the write (#955).
    .{ .name = "a WAL emptied under a transaction", .steps = &.{
        .{ 'a', "exec", "insert into r values (4, 'a')", ok },
        .{ 'b', "checkpoint", "", ok },
        .{ 'a', "begin", "", ok },
        .{ 'b', "truncate", "", ok },
        .{ 'a', "exec", "insert into r select 100 + count(*), 'a' from r", ok },
        .{ 'a', "commit", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    }, .want = "1- 2- 3- 4a 20b 104a" },
    .{ .name = "a WAL emptied under an open query", .steps = &.{
        .{ 'a', "exec", "insert into r values (4, 'a')", ok },
        .{ 'b', "checkpoint", "", ok },
        .{ 'a', "open", "select n from r", "row" },
        .{ 'b', "truncate", "", ok },
        .{ 'a', "exec", "insert into r select 100 + count(*), 'a' from r", ok },
        .{ 'a', "done", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    }, .want = "1- 2- 3- 4a 20b 104a" },
    .{ .name = "a commit under a transaction that began with the WAL copied", .steps = &.{
        .{ 'a', "exec", "insert into r values (4, 'a')", ok },
        .{ 'b', "checkpoint", "", ok },
        .{ 'a', "begin", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
        .{ 'b', "truncate", "", ok },
        .{ 'a', "exec", "insert into r select 100 + count(*), 'a' from r", "Conflict" },
        .{ 'a', "rollback", "", ok },
    }, .want = "1- 2- 3- 4a 20b" },
    .{ .name = "a commit under an open query that began with the WAL copied", .steps = &.{
        .{ 'a', "exec", "insert into r values (4, 'a')", ok },
        .{ 'b', "checkpoint", "", ok },
        .{ 'a', "open", "select n from r", "row" },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
        .{ 'b', "truncate", "", ok },
        .{ 'a', "exec", "insert into r select 100 + count(*), 'a' from r", "Conflict" },
        .{ 'a', "done", "", ok },
    }, .want = "1- 2- 3- 4a 20b" },
};

const write_cases = [_]Case{
    .{ .name = "begin joins an open write", .steps = &.{
        .{ 'a', "open", returning, "row" },
        .{ 'a', "begin", "", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'b', "exec", "insert into r values (19, 'b')", "Busy" },
        .{ 'a', "done", "", ok },
        .{ 'b', "one", "select count(*) from r", "3" },
        .{ 'a', "commit", "", ok },
    }, .want = "1- 2- 3- 9a 11a 12a 13a" },
    .{ .name = "begin text joins an open write, rollback undoes both", .steps = &.{
        .{ 'a', "open", returning, "row" },
        .{ 'a', "exec", "begin", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "done", "", ok },
        .{ 'a', "exec", "rollback", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    }, .want = "1- 2- 3- 20b" },
    .{ .name = "begin immediate joins an open write", .steps = &.{
        .{ 'a', "open", returning, "row" },
        .{ 'a', "immediate", "", ok },
        .{ 'a', "done", "", ok },
        .{ 'b', "exec", "insert into r values (19, 'b')", "Busy" },
        .{ 'a', "commit", "", ok },
    }, .want = "1- 2- 3- 11a 12a 13a" },
    .{ .name = "begin immediate that must wait too long leaves the write as it was", .where = .set, .steps = &.{
        .{ 'b', "begin", "", ok },
        .{ 'b', "exec", "insert into vector_store.v values (3)", ok },
        .{ 'a', "open", returning, "row" },
        .{ 'a', "exec", "begin immediate", "Busy" },
        .{ 'a', "immediate", "", "Busy" },
        .{ 'a', "done", "", ok },
        .{ 'b', "rollback", "", ok },
    }, .want = "1- 2- 3- 11a 12a 13a" },
    .{ .name = "a write whose data another handle changed is refused at its end", .where = .set, .steps = &.{
        .{ 'a', "open", "insert into r select a + 10, 'a' from vector_store.v returning n", "row" },
        .{ 'b', "exec", "insert into vector_store.v values (3)", ok },
        .{ 'a', "one", "pragma user_version", "0" },
        .{ 'a', "done", "", "Conflict" },
    }, .want = "1- 2- 3-" },
    .{ .name = "the same, ended by a reset", .where = .set, .steps = &.{
        .{ 'a', "open", "insert into r select a + 10, 'a' from vector_store.v returning n", "row" },
        .{ 'b', "exec", "insert into vector_store.v values (3)", ok },
        .{ 'a', "one", "pragma user_version", "0" },
        .{ 'a', "reset", "", "Conflict" },
    }, .want = "1- 2- 3-" },
    .{ .name = "two open writes end in either order", .steps = &.{
        .{ 'a', "open", returning, "row" },
        .{ 'a', "open1", "insert into r values (9, 'i'), (10, 'i') returning n", "row" },
        .{ 'a', "done", "", ok },
        .{ 'b', "exec", "insert into r values (19, 'b')", "Busy" },
        .{ 'a', "done1", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    }, .want = "1- 2- 3- 9i 10i 11a 12a 13a 20b" },
    .{ .name = "an open write inside the caller's transaction is the caller's", .steps = &.{
        .{ 'a', "begin", "", ok },
        .{ 'a', "open", returning, "row" },
        .{ 'a', "one", "select count(*) from r", "6" },
        .{ 'a', "done", "", ok },
        .{ 'b', "one", "select count(*) from r", "3" },
        .{ 'a', "commit", "", ok },
    }, .want = "1- 2- 3- 11a 12a 13a" },
    .{ .name = "a write that SQLite starts again after another handle's schema change", .steps = &.{
        .{ 'b', "exec", "create table other(x)", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'b', "exec", "create table other2(x)", ok },
        .{ 'a', "open", returning, "row" },
        .{ 'a', "done", "", ok },
    }, .want = "1- 2- 3- 9a 11a 12a 13a 19a" },
    .{ .name = "a function's write inside a write is refused", .steps = &.{
        .{ 'a', "exec", "insert into r select call('a insert into r values (9, ''f'')'), 'a'", "SqliteError" },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    }, .want = "1- 2- 3- 20b" },
};

/// A rollback while a write is open (`RETURNING`): SQLite commits nothing
/// before that write has ended, so later writes are saved with its end.
const rollback_cases = [_]Case{
    .{ .name = "rollback: a write after it is saved when the open write ends", .steps = &.{
        .{ 'a', "begin", "", ok },
        .{ 'a', "open", returning, "row" },
        .{ 'a', "rollback", "", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'b', "exec", "insert into r values (19, 'b')", "Busy" },
        .{ 'a', "done", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    }, .want = "1- 2- 3- 9a 20b" },
    .{ .name = "the same with ROLLBACK as SQL text, and a reset", .steps = &.{
        .{ 'a', "exec", "begin", ok },
        .{ 'a', "open", returning, "row" },
        .{ 'a', "exec", "rollback", ok },
        .{ 'b', "exec", "insert into r values (19, 'b')", "Busy" },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "reset", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    }, .want = "1- 2- 3- 9a 20b" },
    .{ .name = "the same, the write opened before begin", .steps = &.{
        .{ 'a', "open", returning, "row" },
        .{ 'a', "begin", "", ok },
        .{ 'a', "rollback", "", ok },
        .{ 'b', "exec", "insert into r values (19, 'b')", "Busy" },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "done", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    }, .want = "1- 2- 3- 9a 20b" },
    .{ .name = "the same after begin immediate", .steps = &.{
        .{ 'a', "immediate", "", ok },
        .{ 'a', "open", returning, "row" },
        .{ 'a', "rollback", "", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "done", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    }, .want = "1- 2- 3- 9a 20b" },
    .{ .name = "rollback: a query that starts after the write and ends first", .steps = &.{
        .{ 'a', "begin", "", ok },
        .{ 'a', "open", returning, "row" },
        .{ 'a', "rollback", "", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "open1", "select n from r", "row" },
        .{ 'a', "done1", "", ok },
        .{ 'a', "done", "", ok },
    }, .want = "1- 2- 3- 9a" },
    .{ .name = "rollback: a query that ends last", .steps = &.{
        .{ 'a', "begin", "", ok },
        .{ 'a', "open", returning, "row" },
        .{ 'a', "rollback", "", ok },
        .{ 'a', "open1", "select n from r", "row" },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "done", "", ok },
        .{ 'b', "one", "select count(*) from r", "4" },
        .{ 'a', "done1", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    }, .want = "1- 2- 3- 9a 20b" },
    .{ .name = "rollback: nothing written after it, a query open all along", .steps = &.{
        .{ 'a', "open1", "select n from r", "row" },
        .{ 'a', "open", returning, "row" },
        .{ 'a', "begin", "", ok },
        .{ 'a', "rollback", "", ok },
        .{ 'a', "done", "", ok },
        .{ 'a', "done1", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    }, .want = "1- 2- 3- 20b" },
    .{ .name = "rollback: the next transaction is committed", .steps = &.{
        .{ 'a', "begin", "", ok },
        .{ 'a', "open", returning, "row" },
        .{ 'a', "rollback", "", ok },
        .{ 'a', "begin", "", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "done", "", ok },
        .{ 'a', "commit", "", ok },
    }, .want = "1- 2- 3- 9a" },
    .{ .name = "rollback: twice, with a write between", .steps = &.{
        .{ 'a', "begin", "", ok },
        .{ 'a', "open", returning, "row" },
        .{ 'a', "rollback", "", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "begin", "", ok },
        .{ 'a', "rollback", "", ok },
        .{ 'a', "exec", "insert into r values (10, 'a')", ok },
        .{ 'a', "done", "", ok },
    }, .want = "1- 2- 3- 10a" },
    .{ .name = "rollback: a write after it that SQLite rolls back is reported at the end", .steps = &.{
        .{ 'a', "exec", "create unique index u on r(n)", ok },
        .{ 'a', "begin", "", ok },
        .{ 'a', "open", returning, "row" },
        .{ 'a', "rollback", "", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "exec", "insert or rollback into r values (1, 'x')", "Constraint" },
        .{ 'a', "done", "", "Conflict" },
        .{ 'a', "exec", "insert into r values (10, 'a')", ok },
    }, .want = "1- 2- 3- 10a" },
    .{ .name = "rollback to a savepoint in a transaction", .steps = &.{
        .{ 'a', "begin", "", ok },
        .{ 'a', "savepoint", "", ok },
        .{ 'a', "open", returning, "row" },
        .{ 'a', "exec", "rollback to zz", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "done", "", ok },
        .{ 'a', "commit", "", ok },
    }, .want = "1- 2- 3- 9a" },
    .{ .name = "rollback to the savepoint that started the transaction", .steps = &.{
        .{ 'a', "savepoint", "", ok },
        .{ 'a', "open", returning, "row" },
        .{ 'a', "exec", "rollback to zz", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "done", "", ok },
        .{ 'a', "release", "", ok },
    }, .want = "1- 2- 3- 9a" },
    .{
        .name = "a Conflict ends the transaction of an open write",
        .where = .set,
        .steps = &.{
            .{ 'a', "begin", "", ok },
            .{ 'a', "open", returning, "row" },
            .{ 'b', "exec", "insert into vector_store.v values (3)", ok },
            .{ 'a', "exec", "insert into vector_store.v values (4)", "Conflict" },
            .{ 'a', "exec", "insert into r values (8, 'a')", "Conflict" },
            .{ 'a', "rollback", "", ok },
            // SQLite still reads the store as it was, while the write is open.
            .{ 'a', "exec", "insert into r values (9, 'a')", ok },
            .{ 'a', "done", "", "Conflict" },
            .{ 'a', "exec", "insert into r values (10, 'a')", ok },
            .{ 'b', "exec", "insert into r values (20, 'b')", ok },
        },
        .want = "1- 2- 3- 10a 20b",
    },
    .{
        .name = "the same, the write opened before begin, and ROLLBACK as SQL text",
        .where = .set,
        .steps = &.{
            .{ 'a', "open", returning, "row" },
            .{ 'a', "begin", "", ok },
            .{ 'a', "one", "select count(*) from vector_store.v", "2" },
            .{ 'b', "exec", "insert into vector_store.v values (3)", ok },
            .{ 'a', "exec", "insert into vector_store.v values (4)", "Conflict" },
            .{ 'a', "exec", "insert into r values (8, 'a')", "Conflict" },
            .{ 'a', "one", "select count(*) from r", "Conflict" },
            .{ 'a', "exec", "rollback", ok },
            // SQLite still reads the store as it was, while the write is open.
            .{ 'a', "exec", "insert into r values (9, 'a')", ok },
            .{ 'a', "done", "", "Conflict" },
            .{ 'a', "exec", "insert into r values (10, 'a')", ok },
            .{ 'b', "exec", "insert into r values (20, 'b')", ok },
        },
        .want = "1- 2- 3- 10a 20b",
    },
    .{ .name = "rollback: the older view of an open query is never committed", .where = .set, .steps = &.{
        .{ 'a', "open", both_files, "row" },
        .{ 'a', "open1", returning, "row" },
        .{ 'a', "begin", "", ok },
        .{ 'b', "exec", "insert into vector_store.v values (3)", ok },
        .{ 'a', "rollback", "", ok },
        .{ 'a', "begin", "", ok },
        .{ 'a', "drop1", "", ok },
        .{ 'a', "open2", "insert into r select count(*) + 20, 'a' from vector_store.v returning n", "row" },
        .{ 'a', "done2", "", ok },
        .{ 'a', "commit", "", "Conflict" },
    }, .want = "1- 2- 3-" },
    .{ .name = "rollback: a write opened beside a query of an ended transaction", .where = .set, .steps = &.{
        .{ 'a', "begin", "", ok },
        .{ 'a', "open1", both_files, "row" },
        .{ 'a', "commit", "", ok },
        .{ 'a', "open", returning, "row" },
        .{ 'b', "exec", "insert into vector_store.v values (3)", ok },
        .{ 'a', "begin", "", ok },
        .{ 'a', "rollback", "", ok },
        .{ 'a', "exec", "insert into r select 100 + count(*), 'a' from vector_store.v", ok },
        .{ 'a', "done", "", "Conflict" },
        .{ 'a', "done1", "", ok },
    }, .want = "1- 2- 3-" },
    .{ .name = "rollback: begin first, then the query and the write; rollback, begin", .where = .set, .steps = &.{
        .{ 'a', "begin", "", ok },
        .{ 'a', "open1", both_files, "row" },
        .{ 'a', "open", returning, "row" },
        other_commit,
        .{ 'a', "rollback", "", ok },
        .{ 'a', "begin", "", ok },
        .{ 'a', "done", "", ok },
        .{ 'a', "exec", "insert into r select 100 + count(*), 'a' from vector_store.v", ok },
        .{ 'a', "commit", "", "Conflict" },
        .{ 'a', "done1", "", ok },
    }, .want = "1- 2- 3-" },
};

fn runCases(cases: []const Case) !void {
    var failed: usize = 0;
    for (cases) |case| for ([_]bool{ false, true }) |store| {
        if (store and case.where == .file or !store and case.where == .set) continue;
        if (try play(store, case.steps, all_rows, case.want, false)) continue;
        std.debug.print("^ {s} ({s})\n", .{ case.name, if (store) "set" else "file" });
        failed += 1;
    };
    try std.testing.expectEqual(0, failed);
}

test "#658: a write beside an open query is saved when it ends, or fails then" {
    try runCases(&query_cases);
}

test "#657: a write after a rollback beside an open write is saved, or its loss is reported" {
    try runCases(&rollback_cases);
    defer setMutation("");
    setMutation("rollback-ends-write");
    try std.testing.expect(!try play(false, rollback_cases[0].steps, all_rows, rollback_cases[0].want, true));
    const last = rollback_cases[rollback_cases.len - 1];
    try std.testing.expect(!try play(true, last.steps, all_rows, last.want, true));
}

/// A query left open by an ended transaction: SQLite goes on reading every
/// member as that transaction did (#679).
const old_query = "select r.n from r, vector_store.v";
const store_count = "select count(*) from vector_store.v";
const both_counts = "select (select count(*) from r) || ' ' || (select count(*) from vector_store.v)";
const copy_store = "insert into r select 100 + count(*), 'a' from vector_store.v";
const other_commit = Pair.Step{ 'b', "exec", "insert into vector_store.v values (3)", ok };
const left_open = [_]Pair.Step{
    .{ 'a', "begin", "", ok },
    .{ 'a', "open1", old_query, "row" },
    .{ 'a', "commit", "", ok },
};
const again = [_]Pair.Step{
    .{ 'a', "done1", "", ok },
    .{ 'a', "exec", copy_store, ok },
};

const old_view_cases = [_]Case{
    .{ .name = "begin", .where = .set, .steps = &(left_open ++ .{
        other_commit,
        .{ 'a', "begin", "", "Conflict" },
        .{ 'a', "begin", "", "Conflict" },
    } ++ again), .want = "1- 2- 3- 103a" },
    .{ .name = "BEGIN as SQL text", .where = .set, .steps = &(left_open ++ .{
        other_commit,
        .{ 'a', "exec", "begin", "Conflict" },
    } ++ again), .want = "1- 2- 3- 103a" },
    .{ .name = "beginImmediate", .where = .set, .steps = &(left_open ++ .{
        other_commit,
        .{ 'a', "immediate", "", "Conflict" },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
    } ++ again), .want = "1- 2- 3- 20b 103a" },
    .{ .name = "a savepoint", .where = .set, .steps = &(left_open ++ .{
        other_commit,
        .{ 'a', "savepoint", "", "Conflict" },
    } ++ again), .want = "1- 2- 3- 103a" },
    .{ .name = "one INSERT ... SELECT", .where = .set, .steps = &(left_open ++ .{
        other_commit,
        .{ 'a', "exec", copy_store, "Conflict" },
    } ++ again), .want = "1- 2- 3- 103a" },
    .{ .name = "one INSERT ... SELECT, the other commit while it runs", .where = .set, .steps = &(left_open ++ .{
        .{ 'a', "open", copy_store ++ " returning n", "row" },
        other_commit,
        .{ 'a', "done", "", "Conflict" },
    } ++ again), .want = "1- 2- 3- 103a" },
    .{ .name = "a write beside a second query", .where = .set, .steps = &(left_open ++ .{
        other_commit,
        .{ 'a', "open2", store_count, "row" },
        .{ 'a', "exec", copy_store, "Conflict" },
        .{ 'a', "done2", "", ok },
    } ++ again), .want = "1- 2- 3- 103a" },
    // A query outside a transaction runs on the older view, and a `begin`
    // beside it would take that view over (#893).
    .{
        .name = "begin beside a second query",
        .where = .set,
        .steps = &(left_open ++ .{
            other_commit,
            .{ 'a', "open2", store_count, "row" },
            .{ 'a', "begin", "", "Conflict" },
            .{ 'a', "exec", "begin", "Conflict" },
            .{ 'a', "done2", "", ok },
            // Nothing has started.
            .{ 'a', "auto", "", "closed" },
        } ++ again),
        .want = "1- 2- 3- 103a",
    },
    .{ .name = "BEGIN as SQL text beside a second query", .where = .set, .steps = &(left_open ++ .{
        other_commit,
        .{ 'a', "open2", store_count, "row" },
        .{ 'a', "exec", "begin", "Conflict" },
        .{ 'a', "done2", "", ok },
    } ++ again), .want = "1- 2- 3- 103a" },
    .{ .name = "SAVEPOINT as SQL text beside a second query", .where = .set, .steps = &(left_open ++ .{
        other_commit,
        .{ 'a', "open2", store_count, "row" },
        .{ 'a', "exec", "savepoint x", "Conflict" },
        .{ 'a', "exec", "release x", "SqliteError" },
        .{ 'a', "done2", "", ok },
    } ++ again), .want = "1- 2- 3- 103a" },
    .{ .name = "BEGIN beside a write to TEMP that reads the files", .where = .set, .steps = &(.{
        Pair.Step{ 'a', "exec", "create temp table seen(x)", ok },
    } ++ left_open ++ .{
        other_commit,
        .{ 'a', "open2", "insert into temp.seen select a from vector_store.v returning x", "row" },
        .{ 'a', "exec", "begin", "Conflict" },
        .{ 'a', "done2", "", ok },
        .{ 'a', "one", "select count(*) from temp.seen", "2" },
    } ++ again), .want = "1- 2- 3- 103a" },
    .{ .name = "a query, while an older one has read only one of the files", .where = .set, .steps = &.{
        .{ 'a', "open", returning, "row" },
        .{ 'a', "open1", "select n from r", "row" },
        .{ 'a', "done", "", ok },
        .{ 'b', "begin", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
        other_commit,
        .{ 'b', "commit", "", ok },
        .{ 'a', "one", both_counts, "Conflict" },
        .{ 'a', "done1", "", ok },
        .{ 'a', "one", both_counts, "7 3" },
    }, .want = "1- 2- 3- 11a 12a 13a 20b" },
    .{ .name = "a query, while an older one has read both files", .where = .set, .steps = &.{
        .{ 'a', "open", returning, "row" },
        .{ 'a', "open1", "select n from r", "row" },
        .{ 'a', "done", "", ok },
        .{ 'a', "one", both_counts, "6 2" },
        other_commit,
        .{ 'a', "one", both_counts, "6 2" },
        .{ 'a', "exec", copy_store, "Conflict" },
        .{ 'a', "done1", "", ok },
        .{ 'a', "one", both_counts, "6 3" },
    }, .want = "1- 2- 3- 11a 12a 13a" },
    .{
        .name = "after a rollback",
        .where = .set,
        .steps = &(.{
            Pair.Step{ 'a', "begin", "", ok },
            Pair.Step{ 'a', "open1", old_query, "row" },
            Pair.Step{ 'a', "rollback", "", ok },
            other_commit,
            Pair.Step{ 'a', "exec", copy_store, "Conflict" },
            Pair.Step{ 'a', "begin", "", "Conflict" },
            // Nothing has started, and what writes nothing still runs.
            Pair.Step{ 'a', "rollback", "", "SqliteError" },
            Pair.Step{ 'a', "commit", "", "SqliteError" },
            Pair.Step{ 'a', "exec", "rollback", "SqliteError" },
            Pair.Step{ 'a', "exec", "release s", "SqliteError" },
            Pair.Step{ 'a', "one", "pragma main.user_version", "0" },
            Pair.Step{ 'a', "exec", copy_store, "Conflict" },
        } ++ again),
        .want = "1- 2- 3- 103a",
    },
    .{
        .name = "a function that writes inside a statement that only reads",
        .where = .set,
        .steps = &(.{
            Pair.Step{ 'a', "exec", "pragma ignore_check_constraints = on; create temp table chk(x check(call('a insert into r select 100 + count(*), ''a'' from vector_store.v'))); insert into chk values (1); pragma ignore_check_constraints = off", ok },
        } ++ left_open ++ .{
            other_commit,
            // Its integrity check calls the function in its own read, like a query (#653).
            Pair.Step{ 'a', "one", "pragma temp.integrity_check", "Conflict" },
            Pair.Step{ 'a', "one", "pragma temp.quick_check", "Conflict" },
            Pair.Step{ 'a', "one", "select call('a insert into r select 100 + count(*), ''a'' from vector_store.v')", "Conflict" },
            Pair.Step{ 'a', "one", "select count(*) from r where n > 100", "0" },
        } ++ again),
        .want = "1- 2- 3- 103a",
    },
    .{ .name = "a query, a rollback, then a write that reads the store", .where = .set, .steps = &.{
        .{ 'a', "open1", old_query, "row" },
        .{ 'a', "begin", "", ok },
        .{ 'a', "rollback", "", ok },
        .{ 'a', "open", copy_store ++ " returning n", "row" },
        other_commit,
        .{ 'a', "done", "", "Conflict" },
        .{ 'a', "done1", "", ok },
        .{ 'a', "exec", copy_store, ok },
    }, .want = "1- 2- 3- 103a" },
};

/// What only this handle committed since is not somebody else's.
const own_view_cases = [_]Case{
    .{ .name = "one transaction for each row", .where = .set, .steps = &(left_open ++ .{
        .{ 'a', "begin", "", ok },
        .{ 'a', "exec", "insert into vector_store.v values (3)", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "commit", "", ok },
        .{ 'a', "next1", "", "row" },
        .{ 'a', "begin", "", ok },
        .{ 'a', "exec", copy_store, ok },
        .{ 'a', "commit", "", ok },
        .{ 'a', "immediate", "", ok },
        .{ 'a', "exec", "insert into vector_store.v values (4)", ok },
        .{ 'a', "commit", "", ok },
        .{ 'a', "exec", "delete from vector_store.v where a = 4", ok },
        .{ 'a', "exec", "insert into r select 200 + count(*), 'a' from vector_store.v", ok },
        .{ 'a', "savepoint", "", ok },
        .{ 'a', "exec", "insert into r values (10, 'a')", ok },
        .{ 'a', "release", "", ok },
        .{ 'a', "done1", "", ok },
    }), .want = "1- 2- 3- 9a 10a 103a 203a" },
    .{ .name = "one file", .steps = &.{
        .{ 'a', "begin", "", ok },
        .{ 'a', "open1", "select n from r", "row" },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "commit", "", ok },
        .{ 'a', "exec", "insert into r values (10, 'a')", ok },
        .{ 'a', "begin", "", ok },
        .{ 'a', "exec", "insert into r values (11, 'a')", ok },
        .{ 'a', "commit", "", ok },
        .{ 'a', "done1", "", ok },
    }, .want = "1- 2- 3- 9a 10a 11a" },
    .{ .name = "somebody else's commit before the query", .where = .set, .steps = &(.{other_commit} ++ left_open ++ .{
        .{ 'a', "begin", "", ok },
        .{ 'a', "exec", copy_store, ok },
        .{ 'a', "commit", "", ok },
        .{ 'a', "done1", "", ok },
    }), .want = "1- 2- 3- 103a" },
    // The second query's view is current when it starts (#893).
    .{ .name = "begin beside a second query", .where = .set, .steps = &(left_open ++ .{
        .{ 'a', "open2", store_count, "row" },
        .{ 'a', "begin", "", ok },
        .{ 'a', "exec", copy_store, ok },
        .{ 'a', "commit", "", ok },
        .{ 'a', "done2", "", ok },
        .{ 'a', "done1", "", ok },
    }), .want = "1- 2- 3- 102a" },
    // Its transaction starts, as one before the other commit would.
    .{ .name = "a second query from before the other commit", .where = .set, .steps = &(left_open ++ .{
        .{ 'a', "open2", store_count, "row" },
        other_commit,
        .{ 'a', "begin", "", ok },
        .{ 'a', "exec", copy_store, ok },
        .{ 'a', "commit", "", "Conflict" },
        .{ 'a', "rollback", "", ok },
        .{ 'a', "done2", "", ok },
    } ++ again), .want = "1- 2- 3- 103a" },
    .{ .name = "a rollback and a failed write change nothing", .where = .set, .steps = &(left_open ++ .{
        .{ 'a', "begin", "", ok },
        .{ 'a', "exec", "insert into vector_store.v values (3)", ok },
        .{ 'a', "rollback", "", ok },
        .{ 'a', "exec", copy_store, ok },
        .{ 'a', "done1", "", ok },
    }), .want = "1- 2- 3- 102a" },
};

test "#679: a transaction or a write over an older view than Zova checks fails with Conflict" {
    try runCases(&old_view_cases);
    try runCases(&own_view_cases);
    defer setMutation("");
    setMutation("held-view-unchecked");
    for (old_view_cases) |case| {
        if (!try play(true, case.steps, all_rows, case.want, true)) continue;
        std.debug.print("not caught: {s}\n", .{case.name});
        return error.NotCaught;
    }
}

// A query left open over a prepare went on reading the prepared rows after
// another handle aborted them. Since #887 no query is open over a prepare.
test "#679: nothing is based on an aborted prepare that an open query still reads" {
    var pair: Pair = undefined;
    try pair.init(false);
    defer pair.d.deinit();
    defer pair.seen.deinit(std.testing.allocator);
    var closed = false;
    defer if (!closed) pair.closeHandles();
    const xid: zova.PreparedXid = @splat(5);
    const copy = "insert into r select 100 + count(*), 'a' from r";
    try pair.a.beginPreparable(.{ .writes = &.{.main} });
    _ = try pair.run(&pair.a, "open1", "select n from r");
    try pair.a.exec("insert into r values (7, 'a')");
    try std.testing.expectError(error.ObjectTransactionActive, pair.a.prepareTransaction(xid));
    _ = try pair.run(&pair.a, "done1", "");
    _ = try pair.a.prepareTransaction(xid);
    try std.testing.expect((try pair.b.resolvePrepared(xid, .abort)).recorded);
    try pair.a.exec(copy);
    closed = true;
    try pair.finish(all_rows, "1- 2- 3- 103a");
}

test "#893 #861: the tests see an outdated read taken over, and a begin immediate refused too late" {
    defer setMutation("");
    var seen = [2]usize{ 0, 0 };
    setMutation("old-read-adopted");
    for (old_view_cases) |case| {
        if (std.mem.indexOf(u8, case.name, "eside a") == null or std.mem.startsWith(u8, case.name, "a write")) continue;
        try std.testing.expect(!try play(true, case.steps, all_rows, case.want, true));
        seen[0] += 1;
    }
    setMutation("begin-immediate-refused-late");
    for (query_cases) |case| {
        if (std.mem.indexOf(u8, case.name, "begin immediate") == null or std.mem.indexOf(u8, case.name, "keeps no file") == null) continue;
        if (try play(true, case.steps, all_rows, case.want, true)) {
            std.debug.print("not caught: {s}\n", .{case.name});
            return error.NotCaught;
        }
        seen[1] += 1;
    }
    try std.testing.expectEqual([2]usize{ 4, 3 }, seen);
}

test "#658: the files written beside two queries stay reserved until the second one ends" {
    defer setMutation("");
    setMutation("first-query-ends-read");
    const case = for (query_cases) |case| {
        if (std.mem.startsWith(u8, case.name, "two queries: ")) break case;
    } else unreachable;
    try std.testing.expect(!try play(true, case.steps, all_rows, case.want, true));
}

test "#658: maintenance calls beside an open query lose nothing and take nothing over" {
    const Call = struct { what: []const u8, file: []const u8 = "SqliteError", set: []const u8 = "SqliteError" };
    const calls = [_]Call{
        .{ .what = "vacuum" },
        .{ .what = "backup", .file = ok, .set = ok },
        .{ .what = "compact", .file = ok, .set = ok },
        .{ .what = "reclaim", .file = "ObjectTransactionActive", .set = "ObjectTransactionActive" },
        .{ .what = "checkpoint", .file = "ObjectTransactionActive", .set = "ObjectTransactionActive" },
        .{ .what = "changed", .file = "yes", .set = "yes" },
    };
    for ([_]bool{ false, true }) |store| for (calls) |call| for ([_]bool{ false, true }) |wrote| {
        const got = if (store) call.set else call.file;
        errdefer std.debug.print("^ store {}, {s}, after a write {}\n", .{ store, call.what, wrote });
        try expectPlay(store, &.{
            .{ 'a', "open", "select n from r", "row" },
            .{ 'a', "exec", if (wrote) "insert into r values (9, 'a')" else "select 1", ok },
            .{ 'a', call.what, "", got },
            .{ 'a', "next", "", "row" },
            .{ 'a', "column", "", "2" },
            .{ 'a', "exec", "insert into r values (10, 'a')", ok },
            .{ 'b', "exec", "insert into r values (19, 'b')", "Busy" },
            .{ 'a', "done", "", ok },
            .{ 'b', "exec", "insert into r values (20, 'b')", ok },
            .{ 'a', "exec", "insert into r values (11, 'a')", ok },
        }, all_rows, if (wrote) "1- 2- 3- 9a 10a 11a 20b" else "1- 2- 3- 10a 11a 20b");
    };
}

test "#658: a handle that closes beside its open query lets its files go" {
    var pair: Pair = undefined;
    try pair.init(false);
    defer pair.d.deinit();
    defer pair.seen.deinit(std.testing.allocator);
    defer pair.closeHandles();
    {
        var h = try Database.open(pair.main);
        var st = try h.sqlite_db.prepare("select n from r");
        _ = try st.step();
        try h.exec("insert into r values (9, 'h')");
        try std.testing.expectError(error.Busy, pair.b.exec("insert into r values (19, 'b')"));
        st.deinit();
        h.deinit();
    }
    try pair.b.exec("insert into r values (20, 'b')");
    try std.testing.expectEqualStrings("1- 2- 3- 9h 20b", try Pair.value(&pair.b, all_rows));
}

// A caller of `sqlite_db` can open a blob for writing. SQLite runs it as a
// statement that writes, and ends it without the protocol.
test "#657: a write statement that raw SQLite calls end is forgotten" {
    const c = sqlite.c;
    var p: Pair = undefined;
    try p.init(true);
    defer p.d.deinit();
    defer p.closeHandles();
    const db = p.a.sqlite_db.handle;
    try p.a.begin();
    var blob: ?*c.sqlite3_blob = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_blob_open(db, "main", "r", "w", 1, 1, &blob));
    try p.a.rollback();
    // The blob is still open, and SQLite commits this when it is closed.
    try p.a.exec("insert into r values (9, 'i')");
    try std.testing.expectError(error.Busy, p.b.exec("insert into r values (19, 'b')"));
    const conn = p.a.cwal_conn.?;
    try std.testing.expect(conn.openWriter() != null);
    var fails: ?*c.sqlite3_stmt = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(db, "insert into r select 20, 'x' union all select abs(-9223372036854775807 - 1), 'x'", -1, &fails, null));
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_blob_close(blob));
    // No protocol call since: a rollback must not look at the blob's
    // statement.
    try std.testing.expect(c.sqlite3_step(fails) != c.SQLITE_DONE);
    _ = c.sqlite3_finalize(fails);
    // The handle keeps its files until its next call.
    try std.testing.expectEqualStrings("1- 2- 3- 9i", try Pair.value(&p.a, all_rows));
    try std.testing.expectEqual(null, conn.openWriter());
    try p.b.exec("insert into r values (19, 'b')");
    try p.a.begin();
    try std.testing.expectEqualStrings("5", try Pair.value(&p.a, "select count(*) from r"));
    try p.a.exec("insert into r values (10, 'i')");
    try p.a.commit();
    try p.b.exec("insert into r values (20, 'b')");
    try std.testing.expectEqualStrings("7", try Pair.value(&p.a, "select count(*) from r"));
}

test "#658: a write is saved, and the query keeps its view, when its read cannot go on" {
    defer setMutation("");
    // Zova's own read cannot begin again after the write's commit.
    setMutation("read-not-reopened");
    try expectPlay(true, &.{
        .{ 'a', "open", both_files, "row" },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'b', "exec", "insert into r values (20, 'b'); insert into vector_store.v values (3)", ok },
        .{ 'a', "next", "", "row" },
        .{ 'a', "next", "", "row" },
        .{ 'a', "next", "", "row" },
        .{ 'a', "next", "", "row" },
        .{ 'a', "column", "", "102" },
        .{ 'a', "next", "", "row" },
        .{ 'a', "column", "", "204" },
        .{ 'a', "next", "", "done" },
        .{ 'a', "exec", "insert into r values (10, 'a')", ok },
    }, all_rows, "1- 2- 3- 9a 10a 20b");
}

test "#666: ending a write early returns the error of its commit, once" {
    for ([_][]const u8{ "reset", "finalize", "step", "deinit" }) |end| {
        errdefer std.debug.print("^ {s}\n", .{end});
        var d = Dir.init();
        defer d.deinit();
        var db = try Database.create(try d.path("main.zova"));
        defer db.deinit();
        try db.exec("pragma foreign_keys = on; create table p(a primary key); create table c(a references p deferrable initially deferred)");
        for ([_]struct { [:0]const u8, []const u8 }{
            .{ "insert into c values (1), (2) returning a", "0" },
            .{ "insert into c values (null), (null) returning a", "2" },
        }) |case| {
            const refused = case[1][0] == '0';
            var st = try db.sqlite_db.prepare(case[0]);
            try std.testing.expectEqual(.row, try st.step());
            var got: sqlite.Error!void = {};
            if (end[0] == 'r') got = st.reset();
            if (end[0] == 's') {
                _ = try st.step();
                got = if (st.step()) |_| {} else |err| err;
            }
            if (end[0] == 'f') got = st.finalize() else if (end[0] == 'd') st.deinit() else try st.finalize();
            if (end[0] != 'd') try if (refused) std.testing.expectError(error.Constraint, got) else got;
            try std.testing.expectEqualStrings(case[1], try Pair.value(&db, "select count(*) from c"));
        }
        try db.exec("insert into p values (1); insert into c values (1)");
    }
}

test "#658: a read-only handle's transactions beside an open query" {
    var pair: Pair = undefined;
    try pair.init(true);
    defer pair.d.deinit();
    defer pair.seen.deinit(std.testing.allocator);
    defer pair.closeHandles();
    var reader = try Database.openWithOptions(pair.main, .{ .read_only = true });
    defer reader.deinit();
    var st = try reader.sqlite_db.prepare(both_files);
    defer st.deinit();
    _ = try st.step();
    try pair.b.exec("insert into vector_store.v values (3); insert into r values (20, 'b')");
    try std.testing.expectError(error.ReadOnly, reader.exec("insert into r values (9, 'a')"));
    try reader.exec("savepoint x");
    try std.testing.expectEqualStrings("3", try Pair.value(&reader, "select count(*) from r"));
    try reader.exec("release x");
    try reader.exec("begin");
    var rows: usize = 1;
    while (try st.step() == .row) rows += 1;
    try std.testing.expectEqual(5, rows);
    try reader.exec("commit");
    try std.testing.expectEqualStrings("4", try Pair.value(&reader, "select count(*) from r"));
}

test "#657: a transaction or another write beside an open write" {
    try runCases(&write_cases);
}

/// `a` ends the read of its open query with `ends`. The query then ends in
/// the middle of a later transaction, which `a` rolls back.
fn queryEndsLater(ends: []const u8, sql: [:0]const u8, begin: []const u8, query_end: []const u8, quiet: bool) !bool {
    return play(true, &.{
        .{ 'a', "open", "select n from r", "row" },
        .{ 'a', ends, sql, ok },
        .{ 'a', "open2", returning, "row" },
        .{ 'a', begin, "begin", ok },
        .{ 'a', "done2", "", ok },
        .{ 'a', "exec", "insert into vector_store.v values (9)", ok },
        .{ 'a', query_end, "", ok },
        .{ 'b', "one", "select count(*) from r", "3" },
        .{ 'a', "rollback", "", ok },
        .{ 'b', "one", "select count(*) from vector_store.v", "2" },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
    }, all_rows, "1- 2- 3- 9a", quiet);
}

test "#657: the end of an old query commits nothing of the caller's transaction" {
    defer setMutation("");
    for ([_][2][:0]const u8{ .{ "rollback", "" }, .{ "exec", "rollback" }, .{ "exec", "commit" } }) |ends| for ([_][]const u8{ "exec", "begin", "immediate" }) |begin| for ([_][]const u8{ "done", "reset", "drop" }) |query_end| {
        errdefer std.debug.print("^ {s} {s}, {s}, {s}\n", .{ ends[0], ends[1], begin, query_end });
        // Either check is enough by itself.
        for ([_][:0]const u8{ "", "ended-read-kept", "ended-read-commits" }) |mutation| {
            setMutation(mutation);
            try std.testing.expect(try queryEndsLater(ends[0], ends[1], begin, query_end, false));
        }
        setMutation("ended-read-kept,ended-read-commits");
        try std.testing.expect(!try queryEndsLater(ends[0], ends[1], begin, query_end, true));
    };
}

test "#657: beginImmediate beside an open write never ends in Conflict" {
    defer setMutation("");
    const steps = [_]Pair.Step{
        .{ 'a', "open", "insert into r select 10 + count(*), 'a' from vector_store.v returning n", "row" },
        .{ 'b', "exec", "insert into vector_store.v values (3)", ok },
        // Refused, and `a` holds the store from here on.
        .{ 'a', "exec", "insert into vector_store.v values (4)", "Conflict" },
        .{ 'a', "immediate", "", "Conflict" },
        .{ 'a', "done", "", "Conflict" },
        .{ 'a', "immediate", "", ok },
        .{ 'a', "exec", "insert into vector_store.v values (4)", ok },
        .{ 'a', "commit", "", ok },
    };
    try expectPlay(true, &steps, all_rows, "1- 2- 3-");
    setMutation("join-skips-reserved");
    try std.testing.expect(!try play(true, &steps, all_rows, "1- 2- 3-", true));
}

test "#680: a Conflict beside an open query is the statement's own" {
    for ([_][]const u8{ "done", "reset", "drop" }) |end| for ([_]bool{ false, true }) |store| {
        errdefer std.debug.print("^ {s} {}\n", .{ end, store });
        try expectPlay(store, &.{
            .{ 'a', "open", "select n from r", "row" },
            .{ 'b', "exec", "insert into r values (8, 'b')", ok },
            .{ 'a', "exec", "insert into r values (9, 'a')", "Conflict" },
            .{ 'a', "exec", "insert into r values (9, 'a')", "Conflict" },
            .{ 'a', "one", "select count(*) from r", "3" },
            .{ 'a', "rollback", "", "SqliteError" },
            .{ 'a', "next", "", "row" },
            .{ 'a', end, "", ok },
            .{ 'a', "exec", "insert into r values (9, 'a')", ok },
            .{ 'a', "begin", "", ok },
            .{ 'a', "commit", "", ok },
        }, all_rows, "1- 2- 3- 8b 9a");
    };
}

/// `a`'s open write has read main and the store when `b` commits to the
/// store and then to a file the write has not read. What a statement on
/// `a` that reads that file next gets.
fn thirdFile(buf: []u8) ![]const u8 {
    var pair: Pair = undefined;
    try pair.init(true);
    defer pair.d.deinit();
    defer pair.seen.deinit(std.testing.allocator);
    defer pair.closeHandles();
    _ = try pair.run(&pair.a, "bind", "");
    var name_buf: [200]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "{s}", .{try Pair.value(&pair.a, "select name from pragma_database_list where file like '%extra.zova'")});
    var sql: [500]u8 = undefined;
    try pair.a.exec(try std.fmt.bufPrintSentinel(&sql, "create table \"{s}\".x(a)", .{name}, 0));
    try pair.b.exec("select 1 from r");
    var count: [300]u8 = undefined;
    const read = try std.fmt.bufPrintSentinel(&count, "select count(*) from \"{s}\".x", .{name}, 0);
    _ = try pair.run(&pair.a, "open", "insert into r select a + 10, 'a' from vector_store.v returning n");
    try pair.b.exec(try std.fmt.bufPrintSentinel(&sql, "insert into vector_store.v values (3); insert into \"{s}\".x values (3)", .{name}, 0));
    const got: []const u8 = if (Pair.value(&pair.a, read)) |x| x else |err| @errorName(err);
    try std.testing.expectError(error.Conflict, pair.run(&pair.a, "done", ""));
    try std.testing.expectEqualStrings("3", try Pair.value(&pair.a, "select count(*) from r"));
    try std.testing.expectEqualStrings("1", try Pair.value(&pair.a, read));
    return std.fmt.bufPrint(buf, "{s}", .{got});
}

test "#657: a query beside an open write never sees a commit without the ones before it" {
    defer setMutation("");
    var buf: [100]u8 = undefined;
    try std.testing.expectEqualStrings("Conflict", try thirdFile(&buf));
    setMutation("joined-read-unchecked");
    try std.testing.expectEqualStrings("1", try thirdFile(&buf));
}

test "#658: zova_trgm_put in a query saves each row before it is handed out" {
    var pair: Pair = undefined;
    try pair.init(false);
    defer pair.d.deinit();
    defer pair.seen.deinit(std.testing.allocator);
    try pair.a.installExtension("trgm");
    try pair.a.exec("select zova_trgm_create_index('docs')");
    const put = "select zova_trgm_put('docs', 'doc:' || n, 'record', 'messages', cast(n as text), 'text ' || w) from r";
    const count = "select count(*) from _zova_ext_trgm_documents";
    _ = try pair.run(&pair.a, "open", put);
    try std.testing.expectEqualStrings("1", try Pair.value(&pair.b, count));
    _ = try pair.run(&pair.a, "next", "");
    try std.testing.expectEqualStrings("2", try Pair.value(&pair.b, count));
    try std.testing.expectError(error.Busy, pair.b.exec("insert into r values (19, 'b')"));
    _ = try pair.run(&pair.a, "drop", "");
    try pair.b.exec("insert into r values (20, 'b')");
    // Inside a transaction, all of them are the transaction's.
    try pair.a.begin();
    try pair.a.exec(put);
    try pair.a.rollback();
    try pair.finish(count, "2");
}

/// A write of `rows` pages on `a`, too large for its cache of `cache`
/// pages (0: SQLite's own size), whose spilled pages are in the WAL while
/// `x` runs and `b` tries to write.
fn spill(rows: []const u8, cache: []const u8, x: Between, quiet: bool) !bool {
    var sql: [200]u8 = undefined;
    const write = try std.fmt.bufPrintSentinel(&sql, "insert into big with recursive c(i) as (values (1) union all select i + 1 from c where i < {s}) select i, zeroblob(3000) from c returning a", .{rows}, 0);
    var size: [40]u8 = undefined;
    var buf: [40]u8 = undefined;
    const inner: usize = if (x.rows.len != 0) 1 else 0;
    return play(false, &.{
        .{ 'a', "exec", "create table big(a, b)", ok },
        .{ 'a', "exec", if (cache[0] == '0') "select 1" else try std.fmt.bufPrintSentinel(&size, "pragma cache_size = {s}", .{cache}, 0), ok },
        .{ 'a', "open", write, "row" },
        .{ 'a', x.what, x.sql, x.got },
        .{ 'b', "exec", "insert into r values (19, 'b')", "Busy" },
        .{ 'b', "exec", "insert into r values (19, 'b')", "Busy" },
        .{ 'a', "done", "", ok },
        .{ 'b', "exec", "insert into r values (20, 'b')", ok },
        .{ 'b', "exec", "insert into r values (21, 'b')", ok },
    }, "select (select count(*) from big) || ' ' || (select count(*) from r)", try std.fmt.bufPrint(&buf, "{s} {d}", .{ rows, 5 + inner }), quiet);
}

const spill_betweens = [_]Between{
    .{ .what = "exec", .sql = "pragma main.user_version" },
    .{ .what = "exec", .sql = "insert into r values (9, 'i')", .rows = "9i" },
    .{ .what = "one", .sql = "select call('a select 1 from r')", .got = "1" },
    .{ .what = "one", .sql = "insert into r values (9, 'i') returning n", .got = "9", .rows = "9i" },
};

test "#658: after a failed commit of a function's writes, the query starts again and does not go on" {
    var pair: Pair = undefined;
    try pair.init(true);
    defer pair.d.deinit();
    defer pair.seen.deinit(std.testing.allocator);
    try pair.a.installExtension("trgm");
    try pair.a.exec("select zova_trgm_create_index('docs')");
    const put = "select zova_trgm_put('docs', 'doc:' || n, 'record', 'messages', cast(n as text), 'text ' || w), n from r";
    const count = "select count(*) from _zova_ext_trgm_documents";
    _ = try pair.run(&pair.a, "open", put);
    try std.testing.expectEqualStrings("1", try Pair.value(&pair.b, count));
    try pair.b.exec("insert into vector_store.v values (3)");
    // The error replaces the second row, and nothing of it is saved.
    try std.testing.expectError(error.Conflict, pair.run(&pair.a, "next", ""));
    try std.testing.expectEqualStrings("1", try Pair.value(&pair.b, count));
    try pair.b.exec("insert into r values (20, 'b')");
    // As after any error, the next step runs the query from its start.
    try std.testing.expectEqualStrings("row", try pair.run(&pair.a, "next", ""));
    try std.testing.expectEqual(1, pair.open[0].?.columnInt64(1));
    _ = try pair.run(&pair.a, "done", "");
    try pair.finish(count, "4");
}

test "#657: an open write's spilled pages are never mixed with another handle's commits" {
    for (spill_betweens) |x| {
        try std.testing.expect(try spill("400", "5", x, false));
        try std.testing.expect(try spill("1000", "0", x, false));
    }
}

/// Another handle commits while the open write has lost its files, by the
/// mutation: the guard on the WAL refuses the write's next page.
fn unowned() !bool {
    var pair: Pair = undefined;
    try pair.init(false);
    defer pair.d.deinit();
    defer pair.seen.deinit(std.testing.allocator);
    var closed = false;
    defer if (!closed) pair.closeHandles();
    try pair.a.exec("create table big(a, b)");
    try pair.a.exec("pragma cache_size = 5");
    _ = try pair.run(&pair.a, "open", "insert into big with recursive c(i) as (values (1) union all select i + 1 from c where i < 400) select i, zeroblob(3000) from c returning a");
    try pair.a.exec("pragma main.user_version");
    // More frames than the write has spilled: SQLite's own checks refuse to
    // undo a frame whose page the other handle's index no longer names.
    try pair.b.exec("insert into r values (20, zeroblob(4000000))");
    const end = pair.run(&pair.a, "done", "");
    pair.b.exec("insert into r values (21, 'b')") catch return false;
    const kept = pair.finish("select (select count(*) from big) || ' ' || (select count(*) from r)", "0 5");
    closed = true;
    kept catch return false;
    return if (end) |_| false else |_| true;
}

test "#657: the last checks: no page of a file another handle may write" {
    defer setMutation("");
    setMutation("open-write-released");
    try std.testing.expect(try unowned());
    // The commit has a guard of its own.
    setMutation("open-write-released,no-owner-guard");
    try std.testing.expect(try unowned());
    setMutation("open-write-released,no-owner-guard,unreserved-commits,unreserved-truncated,unreserved-restart");
    try std.testing.expect(!try unowned());
}

const refused_cases = [_]struct { name: []const u8, store: bool = false, steps: []const Pair.Step, want: []const u8 }{
    .{ .name = "a write after a refused one", .steps = &.{
        .{ 'b', "immediate", "", ok },
        .{ 'a', "open", "insert into r values (8, 'a')", "Busy" },
        .{ 'b', "commit", "", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "copy", "select count(*) from r where n = 9", "1" },
    }, .want = "1- 2- 3- 9a" },
    .{ .name = "a transaction after a refused write", .steps = &.{
        .{ 'b', "immediate", "", ok },
        .{ 'a', "open", "insert into r values (8, 'a')", "Busy" },
        .{ 'b', "commit", "", ok },
        .{ 'a', "exec", "begin", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "exec", "commit", ok },
    }, .want = "1- 2- 3- 9a" },
    .{ .name = "a write to the other file after a Conflict and a rollback", .store = true, .steps = &.{
        .{ 'a', "begin", "", ok },
        .{ 'b', "exec", "insert into r values (7, 'b')", ok },
        .{ 'a', "open", "insert into r values (8, 'a')", "Conflict" },
        .{ 'a', "rollback", "", ok },
        .{ 'a', "exec", "insert into vector_store.v values (9)", ok },
        .{ 'b', "one", "select count(*) from vector_store.v where a = 9", "1" },
    }, .want = "1- 2- 3- 7b" },
    .{ .name = "a write after a Conflict and a rollback", .steps = &.{
        .{ 'a', "begin", "", ok },
        .{ 'b', "exec", "insert into r values (7, 'b')", ok },
        .{ 'a', "open", "insert into r values (8, 'a')", "Conflict" },
        .{ 'a', "rollback", "", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
    }, .want = "1- 2- 3- 7b 9a" },
    .{ .name = "a refused write with rows to return", .steps = &.{
        .{ 'b', "immediate", "", ok },
        .{ 'a', "open", "insert into r values (8, 'a'), (9, 'a') returning n", "Busy" },
        .{ 'b', "commit", "", ok },
        .{ 'a', "exec", "insert into r values (7, 'a')", ok },
        .{ 'a', "next", "", "row" },
        .{ 'a', "column", "", "8" },
        .{ 'a', "next", "", "row" },
        .{ 'a', "column", "", "9" },
        .{ 'a', "next", "", "done" },
    }, .want = "1- 2- 3- 7a 8a 9a" },
    .{ .name = "a write refused inside another statement's function", .steps = &.{
        .{ 'b', "immediate", "", ok },
        .{ 'a', "open", "insert into r values (8, 'a')", "Busy" },
        .{ 'a', "one", "select call('a !next')", "SqliteError" },
        .{ 'b', "commit", "", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
    }, .want = "1- 2- 3- 9a" },
    .{ .name = "Zova's own write calls", .steps = &.{
        .{ 'b', "immediate", "", ok },
        .{ 'a', "object", "", "Busy" },
        .{ 'b', "commit", "", ok },
        .{ 'a', "exec", "insert into r values (9, 'a')", ok },
        .{ 'a', "object", "", ok },
    }, .want = "1- 2- 3- 9a" },
};

test "#688: a write after a refused statement is saved, whether or not that one was reset" {
    for (refused_cases) |case| for ([_][]const u8{ "", "reset", "drop" }) |end| {
        errdefer std.debug.print("^ {s} {s}\n", .{ case.name, end });
        const opened = for (case.steps) |step| {
            if (std.mem.eql(u8, step[1], "open")) break true;
        } else false;
        if (end.len != 0 and !opened) continue;
        var steps: [12]Pair.Step = undefined;
        @memcpy(steps[0..case.steps.len], case.steps);
        steps[case.steps.len] = .{ 'a', end, "", ok };
        try expectPlay(case.store, steps[0 .. case.steps.len + @intFromBool(end.len != 0)], all_rows, case.want);
    };
}

test "#688: a refused statement keeps its bindings and its error, and runs again from its start" {
    for ([_][]const u8{ "step", "reset", "finalize" }) |end| {
        errdefer std.debug.print("^ {s}\n", .{end});
        var pair: Pair = undefined;
        try pair.init(false);
        defer pair.d.deinit();
        defer pair.seen.deinit(std.testing.allocator);
        var st = try pair.a.prepare("insert into r values (?, ?)");
        try st.bindInt64(1, 8);
        try st.bindText(2, "a");
        try pair.b.beginImmediate();
        const db = &pair.a.sqlite_db;
        for (0..2) |_| {
            try std.testing.expectError(error.Busy, st.step());
            // SQLite's own report of the refusal is still there.
            try std.testing.expectEqualStrings("database is locked", db.errorMessage());
            try std.testing.expectEqual(sqlite.c.SQLITE_BUSY, sqlite.c.sqlite3_extended_errcode(db.handle));
            try std.testing.expectEqual(0, sqlite.c.sqlite3_stmt_busy(st.handle));
        }
        try pair.b.commit();
        if (std.mem.eql(u8, end, "finalize")) {
            try st.finalize();
        } else {
            if (std.mem.eql(u8, end, "reset")) try st.reset();
            try std.testing.expectEqual(.done, try st.step());
            st.deinit();
        }
        try pair.finish(all_rows, if (std.mem.eql(u8, end, "finalize")) "1- 2- 3-" else "1- 2- 3- 8a");
    }
}

test "#688: the reset repeats the error of a write whose commit was refused, not that of one that never started" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buffer, ".zig-cache/tmp/{s}/refused.db", .{tmp.sub_path[0..]}, 0);
    var a = try sqlite.Database.open(path);
    defer a.deinit();
    try a.exec("pragma journal_mode = delete; create table r(n); insert into r values (1), (2)");
    var b = try sqlite.Database.open(path);
    defer b.deinit();
    var write = try a.prepare("insert into r values (3)");
    defer write.deinit();
    {
        // A reader lets the write run, but not commit.
        var read = try b.prepare("select n from r");
        defer read.deinit();
        try std.testing.expectEqual(.row, try read.step());
        try std.testing.expectError(error.Busy, write.step());
        try std.testing.expectError(error.Busy, write.reset());
    }
    try b.exec("begin immediate");
    try std.testing.expectError(error.Busy, write.step());
    try write.reset();
    try b.exec("commit");
    try std.testing.expectEqual(.done, try write.step());
}

test "#688: a prepared COMMIT that fails on a foreign key leaves its transaction open" {
    for ([_]enum { step, reset, rollback, finalize }{ .step, .reset, .rollback, .finalize }) |end| {
        errdefer std.debug.print("^ {s}\n", .{@tagName(end)});
        var pair: Pair = undefined;
        try pair.init(false);
        defer pair.d.deinit();
        defer pair.seen.deinit(std.testing.allocator);
        try pair.a.exec("pragma foreign_keys = on; create table p(k primary key); create table f(k references p deferrable initially deferred)");
        try pair.a.exec("begin; insert into f values (1); insert into r values (9, 'a')");
        var st = try pair.a.prepare("commit");
        try std.testing.expectError(error.Constraint, st.step());
        try std.testing.expectEqualStrings("FOREIGN KEY constraint failed", pair.a.sqlite_db.errorMessage());
        try std.testing.expectEqual(0, sqlite.c.sqlite3_stmt_busy(st.handle));
        // Only the step reports it.
        if (end == .reset) try st.reset();
        if (end == .finalize) try st.finalize();
        try std.testing.expectEqual(0, sqlite.c.sqlite3_get_autocommit(pair.a.sqlite_db.handle));
        try std.testing.expectEqualStrings("3", try Pair.value(&pair.b, "select count(*) from r"));
        if (end == .rollback) {
            try pair.a.exec("rollback");
        } else {
            try pair.a.exec("insert into p values (1)");
            if (end == .finalize) try pair.a.exec("commit") else try std.testing.expectEqual(.done, try st.step());
        }
        if (end != .finalize) st.deinit();
        // The next write is saved on its own.
        try pair.a.exec("insert into r values (10, 'a')");
        try pair.finish(all_rows, if (end == .rollback) "1- 2- 3- 10a" else "1- 2- 3- 9a 10a");
    }
}

test "#688: a query that fails after some rows says so until it is stepped again" {
    var pair: Pair = undefined;
    try pair.init(false);
    defer pair.d.deinit();
    defer pair.seen.deinit(std.testing.allocator);
    defer pair.closeHandles();
    var failure: sqlite.Failure = .{};
    pair.a.sqlite_db.recordFailures(&failure);
    var st = try pair.a.prepare("select abs(case n when 2 then -9223372036854775807 - 1 else n end) from r");
    defer st.deinit();
    try std.testing.expectEqual(.row, try st.step());
    try std.testing.expectError(error.SqliteError, st.step());
    try std.testing.expectEqualStrings("integer overflow", failure.buffer[0..failure.len]);
    // SQLite ended it itself, so its error is not cleared for it.
    try std.testing.expectError(error.SqliteError, st.reset());
    try std.testing.expectEqual(.row, try st.step());
    try std.testing.expectEqual(1, st.columnInt64(0));
}
