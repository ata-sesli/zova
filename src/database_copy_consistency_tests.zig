//! A copy of a CWAL set holds one committed state of the whole set, whatever
//! another handle commits while it is made (#655).

const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const vector_maintenance = @import("vector_maintenance.zig");
const sqlite = @import("sqlite.zig");
const test_support = @import("zova_test_support.zig");

const Database = zova.Database;

const Dir = struct {
    tmp: std.testing.TmpDir,
    buffers: [8][std.fs.max_path_bytes]u8 = undefined,

    fn path(self: *Dir, slot: usize, name: []const u8) ![:0]const u8 {
        return test_support.testingDbPath(&self.buffers[slot], self.tmp.sub_path[0..], name);
    }
};

/// Main with a table `t` and one default store of each kind, closed.
fn createSet(dir: *Dir) ![:0]const u8 {
    const main = try dir.path(0, "main.zova");
    const objects = try dir.path(1, "objects.zova");
    const vectors = try dir.path(2, "vectors.zova");
    const graphs = try dir.path(3, "graphs.zova");
    try zova.createObjectStore(objects);
    try zova.createVectorStore(vectors);
    try zova.createGraphStore(graphs);
    var db = try Database.create(main);
    defer db.deinit();
    try db.bindObjectStore(objects);
    try db.bindVectorStore(vectors);
    try db.bindGraphStore(graphs);
    try db.exec("create table t(x integer primary key)");
    try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    try db.createGraph("g");
    try db.putGraphNode(.{ .graph_name = "g", .node_id = "root", .kind = "k" });
    return main;
}

/// One commit that writes main and every store.
fn commitAll(db: *Database, i: u32) !void {
    var buffer: [64]u8 = undefined;
    try db.begin();
    errdefer db.rollback() catch {};
    try db.exec(try std.fmt.bufPrintSentinel(&buffer, "insert into t values ({d})", .{i}, 0));
    const id = try std.fmt.bufPrint(&buffer, "commit-{d}", .{i});
    _ = try db.putObject(id);
    try db.putVector("v", id, .{ .f32 = &.{ 1, 2 } });
    try db.putGraphNode(.{ .graph_name = "g", .node_id = id, .kind = "k" });
    try db.putGraphEdge(.{ .graph_name = "g", .from_node_id = "root", .edge_type = "e", .to_node_id = id });
    try db.commit();
}

/// Undoes `commitAll(db, i)`, so the next copy takes the same steps.
fn removeAll(db: *Database, i: u32) !void {
    var buffer: [64]u8 = undefined;
    try db.begin();
    errdefer db.rollback() catch {};
    try db.exec(try std.fmt.bufPrintSentinel(&buffer, "delete from t where x = {d}", .{i}, 0));
    const id = try std.fmt.bufPrint(&buffer, "commit-{d}", .{i});
    try db.deleteObject(zova.objectId(id));
    try db.deleteVector("v", id);
    try db.deleteGraphEdge(.{ .graph_name = "g", .from_node_id = "root", .edge_type = "e", .to_node_id = id });
    try db.deleteGraphNode("g", id);
    try db.commit();
}

/// Which members of `db` hold commit `i`: main, objects, vectors, graphs.
fn members(db: *Database, i: u32) ![4]bool {
    var buffer: [64]u8 = undefined;
    var row = try db.sqlite_db.prepare(try std.fmt.bufPrintSentinel(&buffer, "select 1 from t where x = {d}", .{i}, 0));
    defer row.deinit();
    const in_main = try row.step() == .row;
    const id = try std.fmt.bufPrint(&buffer, "commit-{d}", .{i});
    const node = try db.hasGraphNode("g", id);
    if (node) try std.testing.expect(try db.hasGraphEdge("g", "root", "e", id));
    return .{ in_main, try db.hasObject(zova.objectId(id)), try db.hasVector("v", id), node };
}

/// Every table of each store in the copy `db` is from the same commit: each
/// commit adds one row to each of them, and `createSet` one more node.
fn expectWholeStores(db: *Database) !void {
    const Table = struct { []const u8, i64 };
    for ([_][]const Table{
        &.{ .{ "objects", 0 }, .{ "chunks", 0 }, .{ "object_chunks", 0 } },
        &.{ .{ "graph_edges", 0 }, .{ "graph_nodes", 1 } },
    }) |tables| {
        var first: ?i64 = null;
        for (tables) |table| {
            var buffer: [64]u8 = undefined;
            const count = try readInt(db, try std.fmt.bufPrintSentinel(&buffer, "select count(*) from _zova_{s}", .{table[0]}, 0)) - table[1];
            try std.testing.expectEqual(first orelse count, count);
            first = count;
        }
    }
}

/// Acts at step `at` of a copy: a statement the copying handle starts, or a
/// progress event. The other handle's `next` commit, a cancel, or an
/// interrupted statement.
const Interloper = struct {
    action: enum { commit, cancel, interrupt } = .commit,
    db: *Database,
    writer: *Database,
    next: u32,
    at: usize,
    seen: usize = 0,
    main_events: usize = 0,
    done: bool = false,
    result: ?anyerror = null,

    /// A commit that finds the set locked runs at the next step instead.
    fn step(self: *Interloper) bool {
        defer self.seen += 1;
        if (self.done or self.seen < self.at) return false;
        if (self.action != .commit) {
            self.done = true;
            return true;
        }
        if (commitAll(self.writer, self.next)) {
            self.done = true;
        } else |err| if (err != error.Busy) {
            self.done = true;
            self.result = err;
        }
        return false;
    }

    fn traced(_: c_uint, context: ?*anyopaque, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
        const self: *Interloper = @ptrCast(@alignCast(context.?));
        if (self.action != .cancel and self.step()) sqlite.c.sqlite3_interrupt(self.db.sqlite_db.handle);
        return 0;
    }

    fn progress(context: ?*anyopaque, event: zova.Progress) zova.Error!void {
        const self: *Interloper = @ptrCast(@alignCast(context.?));
        if (event.phase == .copy and event.member == .main) self.main_events += 1;
        if (self.action != .interrupt and self.step()) return error.Interrupt;
    }

    const Copy = enum { compact, compact_unverified, backup };

    fn run(self: *Interloper, copy: Copy, out: [:0]const u8) !void {
        _ = sqlite.c.sqlite3_trace_v2(self.db.sqlite_db.handle, sqlite.c.SQLITE_TRACE_STMT, traced, self);
        defer _ = sqlite.c.sqlite3_trace_v2(self.db.sqlite_db.handle, 0, null, null);
        const callback: zova.ProgressCallback = .{ .context = self, .report = progress };
        return switch (copy) {
            .compact => self.db.compactTo(out, .{ .progress = callback }),
            .compact_unverified => self.db.compactTo(out, .{ .progress = callback, .verify = false }),
            .backup => self.db.backupTo(out, .{ .progress = callback }),
        };
    }
};

fn readInt(db: *Database, sql: [:0]const u8) !i64 {
    var stmt = try db.sqlite_db.prepare(sql);
    defer stmt.deinit();
    try std.testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

/// Copies the set once per step of the copy, with another handle's commit
/// forced at that step. Returns how many copies hold that commit in some
/// members only; every copy must open and every store in it be whole.
fn commitSweep(copy: Interloper.Copy) !usize {
    var dir: Dir = .{ .tmp = std.testing.tmpDir(.{}) };
    defer dir.tmp.cleanup();
    const main = try createSet(&dir);
    var db = try Database.open(main);
    defer db.deinit();
    var writer = try Database.open(main);
    defer writer.deinit();
    try writer.setBusyTimeout(1);
    try commitAll(&writer, 1);

    var mixed: usize = 0;
    var with: usize = 0;
    var without: usize = 0;
    var at: usize = 0;
    while (true) : (at += 1) {
        const i: u32 = @intCast(at + 2);
        var name: [32]u8 = undefined;
        const out = try dir.path(4, try std.fmt.bufPrint(&name, "copy-{d}.zova", .{at}));
        var interloper: Interloper = .{ .db = &db, .writer = &writer, .next = i, .at = at };
        interloper.run(copy, out) catch |err| {
            std.debug.print("{t}: commit at step {d}: {t}\n", .{ copy, at, err });
            return err;
        };
        if (interloper.result) |err| return err;
        if (interloper.seen <= at) break;
        if (copy != .backup) try std.testing.expectEqual(@as(usize, 2), interloper.main_events);
        if (!interloper.done) continue;
        try std.testing.expectEqual(@as([4]bool, @splat(true)), try members(&db, i));
        try removeAll(&writer, i);

        var check = try Database.openWithOptions(out, .{ .read_only = true });
        defer check.deinit();
        try std.testing.expectEqual(@as([4]bool, @splat(true)), try members(&check, 1));
        if (copy != .backup) try std.testing.expectEqual(@as(i64, 2), try readInt(&check, "pragma main.auto_vacuum"));
        try expectWholeStores(&check);
        const got = try members(&check, i);
        // An object whose chunks are missing fails here.
        if (got[1]) {
            var id: [32]u8 = undefined;
            var object = try check.getObject(std.testing.allocator, zova.objectId(try std.fmt.bufPrint(&id, "commit-{d}", .{i})));
            object.deinit(std.testing.allocator);
        }
        if (std.mem.allEqual(bool, &got, true)) {
            with += 1;
        } else if (std.mem.allEqual(bool, &got, false)) {
            without += 1;
        } else {
            mixed += 1;
        }
    }
    try std.testing.expect(with != 0 and without != 0);
    return mixed;
}

test "a copy of a CWAL set holds one state, whenever another handle commits" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Interloper.Copy{ .compact, .compact_unverified, .backup }) |copy|
        try std.testing.expectEqual(@as(usize, 0), try commitSweep(copy));
}

/// A failed copy left no file, under its final name or an unfinished one.
fn expectNoCopy(dir: *Dir) !void {
    const io = std.testing.io;
    var opened = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(try dir.path(5, "main.zova")).?, .{ .iterate = true });
    defer opened.close(io);
    var it = opened.iterate();
    while (try it.next(io)) |entry| {
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, "copy."));
    }
}

test "a compact copy cancelled or failed at any step leaves no file and no read" {
    if (!cwal_set.available) return error.SkipZigTest;
    var dir: Dir = .{ .tmp = std.testing.tmpDir(.{}) };
    defer dir.tmp.cleanup();
    const main = try createSet(&dir);
    var db = try Database.open(main);
    defer db.deinit();
    var writer = try Database.open(main);
    defer writer.deinit();
    try commitAll(&writer, 1);
    const out = try dir.path(4, "copy.zova");

    // `main_changes`: another handle's commit while main is vacuumed, so the
    // copy takes main a second time.
    for ([_]bool{ false, true }) |main_changes| {
        const Commit = struct {
            var other: *Database = undefined;
            var number: u32 = 2;
            fn onVacuum(_: c_uint, context: ?*anyopaque, _: ?*anyopaque, sql: ?*anyopaque) callconv(.c) c_int {
                const text: [*:0]const u8 = @ptrCast(sql.?);
                if (std.mem.startsWith(u8, std.mem.span(text), "vacuum into")) commitAll(other, number) catch @panic("commit");
                return Interloper.traced(0, context, null, null);
            }
        };
        Commit.other = &writer;
        for ([_]@FieldType(Interloper, "action"){ .cancel, .interrupt }) |action| {
            var failed: usize = 0;
            var at: usize = 0;
            while (true) : (at += 1) {
                var interloper: Interloper = .{ .action = action, .db = &db, .writer = &writer, .next = 0, .at = at };
                _ = sqlite.c.sqlite3_trace_v2(db.sqlite_db.handle, sqlite.c.SQLITE_TRACE_STMT, if (main_changes) Commit.onVacuum else Interloper.traced, &interloper);
                const result = db.compactTo(out, .{ .progress = .{ .context = &interloper, .report = Interloper.progress } });
                _ = sqlite.c.sqlite3_trace_v2(db.sqlite_db.handle, 0, null, null);
                if (try db.hasObject(zova.objectId("commit-2"))) try removeAll(&writer, 2);
                try std.testing.expect(sqlite.c.sqlite3_get_autocommit(db.sqlite_db.handle) != 0);
                try std.testing.expectEqual(sqlite.c.SQLITE_TXN_NONE, sqlite.c.sqlite3_txn_state(db.sqlite_db.handle, null));
                if (result) {
                    try std.Io.Dir.cwd().deleteFile(std.testing.io, out);
                    if (!interloper.done) break;
                } else |err| {
                    if (action == .cancel) try std.testing.expectEqual(error.Interrupt, err);
                    failed += 1;
                    try expectNoCopy(&dir);
                }
            }
            try std.testing.expect(failed != 0);
        }
    }
    try commitAll(&db, 3);
}

fn half(context: ?*sqlite.c.sqlite3_context, _: c_int, args: [*c]?*sqlite.c.sqlite3_value) callconv(.c) void {
    sqlite.c.sqlite3_result_int64(context, @divTrunc(sqlite.c.sqlite3_value_int64(args[0]), 2));
}

test "a compact copy keeps an index on a registered SQL function while main does not change" {
    if (!cwal_set.available) return error.SkipZigTest;
    var dir: Dir = .{ .tmp = std.testing.tmpDir(.{}) };
    defer dir.tmp.cleanup();
    const main = try createSet(&dir);
    var db = try Database.open(main);
    defer db.deinit();
    var writer = try Database.open(main);
    defer writer.deinit();
    for ([_]*Database{ &db, &writer }) |handle|
        try std.testing.expectEqual(sqlite.c.SQLITE_OK, sqlite.c.sqlite3_create_function_v2(handle.sqlite_db.handle, "half", 1, sqlite.c.SQLITE_UTF8 | sqlite.c.SQLITE_DETERMINISTIC, null, half, null, null, null));
    try commitAll(&db, 1);
    try db.exec("create index t_half on t(half(x))");

    // The second copy of main is compacted on a connection of its own, which
    // does not have the function: the copy fails, and leaves nothing.
    const out = try dir.path(4, "copy.zova");
    var interloper: Interloper = .{ .db = &db, .writer = &writer, .next = 2, .at = 0 };
    while (true) : (interloper = .{ .db = &db, .writer = &writer, .next = interloper.next + 1, .at = interloper.at + 1 }) {
        interloper.run(.compact, out) catch |err| {
            try std.testing.expectEqual(error.SqliteError, err);
            break;
        };
        try std.testing.expect(interloper.done);
        try removeAll(&writer, interloper.next);
        try std.Io.Dir.cwd().deleteFile(std.testing.io, out);
    }
    try expectNoCopy(&dir);

    try db.compactTo(out, .{});
    var copy = try sqlite.Database.openWithFlags(out, .read_only);
    defer copy.deinit();
    var index = try copy.prepare("select count(*) from sqlite_schema where name = 't_half'");
    defer index.deinit();
    try std.testing.expect(try index.step() == .row);
    try std.testing.expectEqual(@as(i64, 1), index.columnInt64(0));
}

fn copyWith(db: *Database, dir: *Dir, copy: Interloper.Copy, files: bool) !void {
    const path = try dir.path(5, "copy.zova");
    return switch (copy) {
        .backup => db.backupTo(path, .{ .store_files = files }),
        .compact => db.compactTo(path, .{ .store_files = files }),
        .compact_unverified => db.compactTo(path, .{ .store_files = files, .verify = false }),
    };
}

test "a copy beside an unfinished RETURNING write is refused and the write keeps its rows (#662)" {
    for ([_]bool{ false, true }) |stores| {
        var dir: Dir = .{ .tmp = std.testing.tmpDir(.{}) };
        defer dir.tmp.cleanup();
        var db = if (stores)
            try Database.open(try createSet(&dir))
        else
            try Database.create(try dir.path(0, "main.zova"));
        defer db.deinit();
        try db.exec("create table r(n integer primary key, id)");
        try db.exec("create temp table own(n integer primary key, id)");

        var count: i64 = 0;
        for ([_]Interloper.Copy{ .backup, .compact }) |copy| for ([_]bool{ false, true }) |files| {
            for ([_][:0]const u8{
                "insert into r(id) values ('a'), ('b') returning n",
                // A copy that began and rolled back a transaction of its own
                // undid a write to a TEMP table as well.
                "insert into own(id) values ('a'), ('b') returning n",
            }) |sql| {
                var write = try db.prepare(sql);
                defer write.deinit();
                try std.testing.expectEqual(.row, try write.step());
                try std.testing.expectError(error.Busy, copyWith(&db, &dir, copy, files));
                try expectNoCopy(&dir);
                try std.testing.expectEqual(.row, try write.step());
                try std.testing.expectEqual(.done, try write.step());
            }
            count += 2;
            try std.testing.expectEqual(count, try readInt(&db, "select count(*) from r"));
            try std.testing.expectEqual(count, try readInt(&db, "select count(*) from own"));
        };
        // The rows are committed, and nothing of the refused calls stays open.
        try copyWith(&db, &dir, .backup, false);
        var copied = try Database.open(try dir.path(5, "copy.zova"));
        defer copied.deinit();
        try std.testing.expectEqual(count, try readInt(&copied, "select count(*) from r"));
    }
}

test "a copy is refused beside a write that a rollback left open, and holds what the original has once it is closed (#662)" {
    for ([_]Interloper.Copy{ .backup, .compact }) |copy| for ([_]bool{ false, true }) |files| {
        var dir: Dir = .{ .tmp = std.testing.tmpDir(.{}) };
        defer dir.tmp.cleanup();
        const main = try createSet(&dir);
        var db = try Database.open(main);
        defer db.deinit();
        try db.begin();
        {
            var write = try db.prepare("insert into t values (1), (2) returning x");
            defer write.deinit();
            try std.testing.expectEqual(.row, try write.step());
            try db.rollback();
            // SQLite commits this one only when `write` ends too.
            try db.exec("insert into graph_store._zova_graph_nodes(graph_key, node_id, kind, target_type, created_order) select graph_key, 'late', 'k', 'none', 100 from graph_store._zova_graphs");
            try std.testing.expectError(error.Busy, copyWith(&db, &dir, copy, files));
            try expectNoCopy(&dir);
        }
        try copyWith(&db, &dir, copy, files);
        // Whether the late row is saved is for #657 and #658: the copy
        // must hold what another handle finds in the original.
        var original = try Database.open(main);
        defer original.deinit();
        var copied = try Database.open(try dir.path(5, "copy.zova"));
        defer copied.deinit();
        try std.testing.expectEqual(@as(i64, 0), try readInt(&original, "select count(*) from t"));
        try std.testing.expectEqual(@as(i64, 0), try readInt(&copied, "select count(*) from t"));
        const kept = try original.hasGraphNode("g", "late");
        try std.testing.expectEqual(kept, try copied.hasGraphNode("g", "late"));
    };
}

test "a copy inside a transaction holds no uncommitted change, and one that only read still copies (#665)" {
    var dir: Dir = .{ .tmp = std.testing.tmpDir(.{}) };
    defer dir.tmp.cleanup();
    var db = try Database.open(try createSet(&dir));
    defer db.deinit();
    try db.exec("create temp table own(x)");
    try commitAll(&db, 1);

    for ([_]enum { main, object, vector, graph }{ .main, .object, .vector, .graph }) |member|
        for ([_]Interloper.Copy{ .backup, .compact }) |copy| for ([_]bool{ false, true }) |files| {
            try db.begin();
            switch (member) {
                .main => try db.exec("insert into t values (2)"),
                .object => _ = try db.putObject("commit-2"),
                .vector => try db.putVector("v", "commit-2", .{ .f32 = &.{ 1, 2 } }),
                .graph => {
                    try db.putGraphNode(.{ .graph_name = "g", .node_id = "commit-2", .kind = "k" });
                    try db.putGraphEdge(.{ .graph_name = "g", .from_node_id = "root", .edge_type = "e", .to_node_id = "commit-2" });
                },
            }
            // A single-file compaction runs in no transaction at all.
            const refusal: anyerror = if (copy == .compact and !files) error.ObjectTransactionActive else error.Busy;
            try std.testing.expectError(refusal, copyWith(&db, &dir, copy, files));
            try expectNoCopy(&dir);
            // The transaction is still open with its write.
            try std.testing.expect(std.mem.indexOfScalar(bool, &try members(&db, 2), true) != null);
            try db.rollback();
        };

    for ([_]bool{ false, true }) |files| {
        try db.begin();
        defer db.rollback() catch {};
        _ = try members(&db, 1);
        // A TEMP table is in no file of the set.
        try db.exec("insert into own values (1)");
        try copyWith(&db, &dir, .backup, files);
        {
            var copied = try Database.open(try dir.path(5, "copy.zova"));
            defer copied.deinit();
            try std.testing.expectEqual([4]bool{ true, true, true, true }, try members(&copied, 1));
            try std.testing.expectEqual([4]bool{ false, false, false, false }, try members(&copied, 2));
        }
        // Windows does not delete a file that is open.
        try std.Io.Dir.cwd().deleteFile(std.testing.io, try dir.path(5, "copy.zova"));
    }
}

/// Runs `act` on another handle as soon as the check before a `VACUUM` has
/// run, or as a `VACUUM INTO` starts.
const VacuumRace = struct {
    other: *Database,
    act: *const fn (other: *Database) anyerror!void,
    runs: usize = 0,
    result: ?anyerror = null,

    fn install(self: *VacuumRace, db: *Database) void {
        _ = sqlite.c.sqlite3_trace_v2(db.sqlite_db.handle, sqlite.c.SQLITE_TRACE_STMT | sqlite.c.SQLITE_TRACE_PROFILE, traced, self);
    }

    fn traced(event: c_uint, context: ?*anyopaque, statement: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
        const self: *VacuumRace = @ptrCast(@alignCast(context.?));
        const sql = std.mem.span(sqlite.c.sqlite3_sql(@ptrCast(statement.?)) orelse return 0);
        const checked = event == sqlite.c.SQLITE_TRACE_PROFILE and std.mem.startsWith(u8, sql, "select t.tbl_name");
        const copying = event == sqlite.c.SQLITE_TRACE_STMT and std.mem.startsWith(u8, sql, "vacuum into");
        if ((!checked and !copying) or self.runs != 0) return 0;
        self.runs += 1;
        self.act(self.other) catch |err| {
            self.result = err;
        };
        return 0;
    }
};

const tracking_budgets: Database.TrackingBudgets = .{ .keys = 1000, .bytes = 1 << 20 };

/// `rows` has neither a primary key nor an index, and rows 2 and 3 only.
fn createRows(db: *Database) !void {
    try db.exec("create table rows(v)");
    try db.exec("insert into rows values ('a'), ('b'), ('c')");
    try db.exec("delete from rows where v = 'a'");
}

fn trackRows(db: *Database) !void {
    try db.trackTable("rows", tracking_budgets);
}

fn dropRowsIndex(db: *Database) !void {
    try db.exec("drop index rows_v");
}

fn insertOther(db: *Database) !void {
    try db.exec("insert into t values (77)");
}

test "vacuum sees a table tracked, or an index dropped, between its check and its lock (#667)" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]enum { track, drop_index, insert }{ .track, .drop_index, .insert }) |change| {
        var dir: Dir = .{ .tmp = std.testing.tmpDir(.{}) };
        defer dir.tmp.cleanup();
        const main = try createSet(&dir);
        var db = try Database.open(main);
        defer db.deinit();
        var other = try Database.open(main);
        defer other.deinit();
        try createRows(&db);
        if (change == .drop_index) {
            try db.exec("create index rows_v on rows(v)");
            try trackRows(&db);
        }

        var race: VacuumRace = .{ .other = &other, .act = switch (change) {
            .track => trackRows,
            .drop_index => dropRowsIndex,
            .insert => insertOther,
        } };
        race.install(&db);
        const result = db.vacuum();
        _ = sqlite.c.sqlite3_trace_v2(db.sqlite_db.handle, 0, null, null);
        try std.testing.expectEqual(@as(usize, 1), race.runs);
        if (race.result) |err| return err;
        if (change == .insert) {
            // A commit that changes no schema only makes it check again.
            try result;
            try std.testing.expectEqual(@as(i64, 1), try readInt(&db, "select count(*) from t where x = 77"));
        } else {
            try std.testing.expectError(error.Misuse, result);
            try std.testing.expectEqual(@as(i64, 2), try readInt(&db, "select min(rowid) from rows"));
        }
        // The handle still commits, and so does the other one.
        try commitAll(&db, 1);
        try commitAll(&other, 2);
    }
}

test "a compact copy keeps the row numbers a consumer reads by (#667)" {
    for ([_]bool{ false, true }) |store_files| for ([_]bool{ false, true }) |main_changes| {
        var dir: Dir = .{ .tmp = std.testing.tmpDir(.{}) };
        defer dir.tmp.cleanup();
        const main = try createSet(&dir);
        const out = try dir.path(4, "copy.zova");
        {
            var db = try Database.open(main);
            defer db.deinit();
            var other = try Database.open(main);
            defer other.deinit();
            try commitAll(&db, 1);
            try createRows(&db);
            try trackRows(&db);
            _ = try db.registerTrackingConsumer("rows", "c", .{});
            try db.exec("update rows set v = 'C' where v = 'c'");

            // Main is copied a second time when it changes meanwhile.
            var race: VacuumRace = .{ .other = &other, .act = insertOther };
            if (main_changes) race.install(&db);
            try db.compactTo(out, .{ .store_files = store_files });
            _ = sqlite.c.sqlite3_trace_v2(db.sqlite_db.handle, 0, null, null);
            if (race.result) |err| return err;
        }
        var copy = try Database.open(out);
        defer copy.deinit();
        try std.testing.expectEqual(@as(i64, 2), try readInt(&copy, "select min(rowid) from rows"));
        var page = try copy.readTrackingPage(std.testing.allocator, "rows", "c", null, .{});
        defer page.deinit();
        try std.testing.expectEqual(@as(usize, 1), page.entries.len);
        try std.testing.expectEqual(@as(i64, 3), page.entries[0].key[0].integer);
        try std.testing.expectEqualStrings("C", page.entries[0].row.present[0].text);
        try std.testing.expectEqual([4]bool{ true, true, true, true }, try members(&copy, 1));
        // Only the finished files are left.
        var opened = try std.Io.Dir.cwd().openDir(std.testing.io, std.fs.path.dirname(out).?, .{ .iterate = true });
        defer opened.close(std.testing.io);
        var it = opened.iterate();
        while (try it.next(std.testing.io)) |entry| try std.testing.expect(std.mem.indexOf(u8, entry.name, ".unfinished") == null);
    };
}

/// The rows of `app_log` in `schema`.
fn logRows(db: *sqlite.Database, schema: []const u8) !i64 {
    var buffer: [128]u8 = undefined;
    var stmt = try db.prepare(try std.fmt.bufPrintSentinel(&buffer, "select count(*) from \"{s}\".app_log", .{schema}, 0));
    defer stmt.deinit();
    try std.testing.expectEqual(.row, try stmt.step());
    return stmt.columnInt64(0);
}

/// Give every file of the set triggers of the application for each write to
/// one of Zova's tables. `app_log` gets a row when one fires.
fn addTriggers(db: *sqlite.Database, schema: []const u8) !void {
    const allocator = std.testing.allocator;
    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(allocator);
    try sql.print(allocator, "create table \"{s}\".app_log (what);", .{schema});
    {
        var buffer: [256]u8 = undefined;
        var tables = try db.prepare(try std.fmt.bufPrintSentinel(&buffer, "select name from \"{s}\".sqlite_schema where type = 'table' and name glob '_zova_*' and name not glob '_zova_cwal_*' and sql not like 'create virtual%'", .{schema}, 0));
        defer tables.deinit();
        while (try tables.step() == .row) for ([_][]const u8{ "insert", "update", "delete" }) |event| {
            const table = tables.columnText(0);
            try sql.print(allocator, "create trigger \"{s}\".\"{s} {s}\" after {s} on {s} begin insert into app_log values ('{s} {s}'); end;", .{ schema, event, table, event, table, event, table });
        };
    }
    try sql.append(allocator, 0);
    errdefer std.debug.print("{s}\n", .{db.errorMessage()});
    try db.exec(sql.items[0 .. sql.items.len - 1 :0]);
}

test "no trigger of the application fires in a copy (#807)" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |stores| for ([_]Interloper.Copy{ .backup, .compact }) |copy| {
        errdefer std.debug.print("stores {}, {t}\n", .{ stores, copy });
        var dir: Dir = .{ .tmp = std.testing.tmpDir(.{}) };
        defer dir.tmp.cleanup();
        const main = if (stores) try createSet(&dir) else blk: {
            var db = try Database.create(try dir.path(0, "main.zova"));
            db.deinit();
            break :blk try dir.path(0, "main.zova");
        };
        var db = try Database.open(main);
        defer db.deinit();
        const schemas: []const []const u8 = if (stores) &.{ "main", "object_store", "vector_store", "graph_store" } else &.{"main"};
        for (schemas) |schema| try addTriggers(&db.sqlite_db, schema);
        // The rows that a write on the open set gave the log stay in the copy.
        _ = try db.putObject("an object");
        var before: [4]i64 = undefined;
        for (schemas, before[0..schemas.len]) |schema, *n| n.* = try logRows(&db.sqlite_db, schema);
        try std.testing.expect(before[if (stores) 1 else 0] != 0);
        try copyWith(&db, &dir, copy, stores);
        const names = [_][]const u8{ "copy.zova", "copy.objects.default.zova", "copy.vectors.default.zova", "copy.graphs.default.zova" };
        for (names[0..schemas.len], before[0..schemas.len]) |name, n| {
            errdefer std.debug.print("file {s}\n", .{name});
            var file = try sqlite.Database.open(try dir.path(6, name));
            defer file.deinit();
            try std.testing.expectEqual(n, try logRows(&file, "main"));
        }
        var opened = try Database.open(try dir.path(5, "copy.zova"));
        defer opened.deinit();
        try std.testing.expect(try opened.hasObject(zova.objectId("an object")));
    };
}

/// How a one-file copy of a set is made.
const Fold = enum { backup, compact, memory };

/// Main with a default store of each kind and all that Zova keeps in tables:
/// a vector history that a retirement has cut, tracked rows, a trigram index,
/// an online index build that is not finished, and keys. Open.
fn createFullSet(dir: *Dir) !Database {
    var db = try Database.open(try createSet(dir));
    errdefer db.deinit();
    for (1..4) |i| try commitAll(&db, @intCast(i));
    try db.createVectorCollection("empty", .{ .dimensions = 2, .metric = .cosine });
    try db.createVectorCollection("long", .{ .dimensions = 1, .metric = .l2 });
    try db.begin();
    for (0..vector_maintenance.retained_changes + vector_maintenance.retirement_block + 9) |i| {
        try db.putVector("long", if (i % 3 == 0) "a" else "b", .{ .f32 = &.{@floatFromInt(i)} });
    }
    try db.deleteVector("long", "a");
    try db.commit();
    try db.installExtension("trgm");
    for ([_][:0]const u8{ "select zova_trgm_create_index('docs')", "select zova_trgm_put('docs', 'one', 'record', 'm', '1', 'a trigram index')" }) |sql| {
        var stmt = try db.sqlite_db.prepare(sql);
        defer stmt.deinit();
        while (try stmt.step() == .row) {}
    }
    try createRows(&db);
    try trackRows(&db);
    _ = try db.registerTrackingConsumer("rows", "c", .{});
    try db.exec("update rows set v = 'C' where v = 'c'");
    try db.exec("create table built(v)");
    try db.exec("insert into built values (1), (2)");
    var build = (try db.startIndexBuild(std.testing.allocator, "create index built_v on built(v)", .{}, null)).?;
    build.deinit();
    try db.exec("insert into built values (3)");
    try db.kvPut("space", "key", "value");
    return db;
}

/// Triggers of the application in main for each write to a table of Zova's.
/// Each logs to `app_log`, or aborts.
fn addMainTriggers(db: *Database, aborts: bool) !void {
    try addTriggers(&db.sqlite_db, "main");
    if (!aborts) return;
    const allocator = std.testing.allocator;
    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(allocator);
    {
        var names = try db.sqlite_db.prepare("select name, tbl_name from main.sqlite_schema where type = 'trigger' and sql like '%into app_log%'");
        defer names.deinit();
        while (try names.step() == .row) {
            const name = names.columnText(0);
            const event = name[0..std.mem.indexOfScalar(u8, name, ' ').?];
            try sql.print(allocator, "drop trigger \"{s}\"; create trigger \"{s}\" before {s} on {s} begin select raise(abort, 'refused by the application'); end;", .{ name, name, event, names.columnText(1) });
        }
    }
    try sql.append(allocator, 0);
    try db.sqlite_db.exec(sql.items[0 .. sql.items.len - 1 :0]);
}

/// A hash over the rows of `sql`, and their number.
fn digest(db: *sqlite.Database, sql: [:0]const u8) !struct { u64, usize } {
    errdefer std.debug.print("{s}: {s}\n", .{ sql, db.errorMessage() });
    var hash: std.hash.Wyhash = .init(0);
    var count: usize = 0;
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    while (try stmt.step() == .row) : (count += 1) {
        hash.update(stmt.columnText(0));
        hash.update("\n");
    }
    return .{ hash.final(), count };
}

/// `sql` gives the same rows in `copy` as in the source, where `{s}` is
/// `schema`. Returns their number.
fn expectSameRows(source: *Database, copy: *Database, schema: []const u8, comptime sql: []const u8) !usize {
    var buffers: [2][1024]u8 = undefined;
    const want = try digest(&source.sqlite_db, try std.fmt.bufPrintSentinel(&buffers[0], sql, .{ .s = schema }, 0));
    const got = try digest(&copy.sqlite_db, try std.fmt.bufPrintSentinel(&buffers[1], sql, .{ .s = "main" }, 0));
    errdefer std.debug.print("{s}\n", .{buffers[0][0..std.mem.indexOfScalar(u8, &buffers[0], 0).?]});
    try std.testing.expectEqual(want, got);
    return want[1];
}

/// Every table of Zova's that matches `glob` in `schema` holds the same rows
/// in main of `copy`.
fn expectSameTables(source: *Database, copy: *Database, schema: []const u8, glob: []const u8) !void {
    const allocator = std.testing.allocator;
    var buffer: [1024]u8 = undefined;
    var tables = try source.sqlite_db.prepare(try std.fmt.bufPrintSentinel(&buffer,
        \\select t.name, (select group_concat('quote("' || name || '")', ' || ''|'' || ') from pragma_table_info(t.name, '{s}'))
        \\from "{s}".sqlite_schema t where t.type = 'table' and t.name glob '{s}'
        \\and t.name not in ('_zova_meta', '_zova_bound_stores') and t.name not glob '_zova_cwal_*' and t.sql not like 'create virtual%'
    , .{ schema, schema, glob }, 0));
    defer tables.deinit();
    var checked: usize = 0;
    while (try tables.step() == .row) : (checked += 1) {
        const name = tables.columnText(0);
        const want_sql = try std.fmt.allocPrintSentinel(allocator, "select {s} from \"{s}\".\"{s}\" order by 1", .{ tables.columnText(1), schema, name }, 0);
        defer allocator.free(want_sql);
        const got_sql = try std.fmt.allocPrintSentinel(allocator, "select {s} from main.\"{s}\" order by 1", .{ tables.columnText(1), name }, 0);
        defer allocator.free(got_sql);
        errdefer std.debug.print("table {s}.{s}\n", .{ schema, name });
        try std.testing.expectEqual(try digest(&source.sqlite_db, want_sql), try digest(&copy.sqlite_db, got_sql));
    }
    try std.testing.expect(checked != 0);
}

fn vectorRevision(db: *Database, name: []const u8) !i64 {
    var buffer: [256]u8 = undefined;
    return readInt(db, try std.fmt.bufPrintSentinel(&buffer, "select revision from _zova_vector_sources join _zova_vector_collections using (collection_key) where name = '{s}'", .{name}, 0));
}

test "folding the stores into main fires no trigger, and the copy holds all that Zova's own would write (#813)" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Fold{ .backup, .compact, .memory }) |fold| for ([_]bool{ false, true }) |aborts| {
        errdefer std.debug.print("{t}, aborting triggers {}\n", .{ fold, aborts });
        var dir: Dir = .{ .tmp = std.testing.tmpDir(.{}) };
        defer dir.tmp.cleanup();
        var db = try createFullSet(&dir);
        defer db.deinit();
        try addMainTriggers(&db, aborts);
        const target = try dir.path(5, "copy.zova");
        switch (fold) {
            .backup => try db.backupTo(target, .{}),
            .compact => try db.compactTo(target, .{}),
            .memory => {},
        }
        var copy = if (fold == .memory) try zova.restoreBackupToMemory(try dir.path(0, "main.zova"), .{}) else try Database.open(target);
        defer copy.deinit();

        try std.testing.expectEqual(@as(i64, 0), try readInt(&copy, "select count(*) from app_log"));
        try expectSameTables(&db, &copy, "main", "_zova_kv*");
        try expectSameTables(&db, &copy, "main", "_zova_ct_*");
        try expectSameTables(&db, &copy, "main", "_zova_ext*");
        try expectSameTables(&db, &copy, "main", "_zova_index*");
        try expectSameTables(&db, &copy, "object_store", "_zova_*object*");
        try expectSameTables(&db, &copy, "object_store", "_zova_chunks");
        try expectSameTables(&db, &copy, "graph_store", "_zova_graph*");
        // A copy gives vector collections keys of its own.
        const by_name = " from {[s]s}._zova_vector_collections c join {[s]s}.";
        try std.testing.expectEqual(@as(usize, 3), try expectSameRows(&db, &copy, "vector_store", "select name || dimensions || metric || element_type from {[s]s}._zova_vector_collections order by 1"));
        try std.testing.expectEqual(@as(usize, 4), try expectSameRows(&db, &copy, "vector_store", "select name || '|' || vector_id || '|' || hex(\"values\")" ++ by_name ++ "_zova_vectors using (collection_key) order by 1"));
        try std.testing.expectEqual(@as(usize, 3), try expectSameRows(&db, &copy, "vector_store", "select name || '|' || hex(incarnation) || revision || '|' || hex(token) || floor || '|' || hex(floor_token)" ++ by_name ++ "_zova_vector_sources using (collection_key) order by 1"));
        try std.testing.expect(try expectSameRows(&db, &copy, "vector_store", "select name || '|' || revision || '|' || hex(token) || vector_id" ++ by_name ++ "_zova_vector_changes using (collection_key) order by 1") > vector_maintenance.retained_changes);
        try expectSameRowsOf(&db, &copy, "select type || name || tbl_name || sql from main.sqlite_schema where type = 'trigger' order by 1");

        // The triggers fire again for the caller, the application's and Zova's.
        if (aborts) {
            try std.testing.expectError(error.Constraint, copy.putObject("later"));
            continue;
        }
        _ = try copy.putObject("later");
        try std.testing.expect(try readInt(&copy, "select count(*) from app_log where what like '%_zova_objects'") != 0);
        const revision = try vectorRevision(&copy, "v");
        try copy.putVector("v", "later", .{ .f32 = &.{ 1, 2 } });
        try std.testing.expectEqual(revision + 1, try vectorRevision(&copy, "v"));
    };
}

fn expectSameRowsOf(source: *Database, copy: *Database, sql: [:0]const u8) !void {
    try std.testing.expectEqual(try digest(&source.sqlite_db, sql), try digest(&copy.sqlite_db, sql));
}

test "only the vector history has triggers of Zova's on a table that folding writes (#813)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var dir: Dir = .{ .tmp = std.testing.tmpDir(.{}) };
    defer dir.tmp.cleanup();
    var db = try createFullSet(&dir);
    defer db.deinit();
    // `rows` and `built` show that tracking and an index build have triggers.
    try std.testing.expectEqual(@as(i64, 2), try readInt(&db, "select count(distinct tbl_name) from main.sqlite_schema where type = 'trigger' and tbl_name in ('rows', 'built')"));
    const folded = " from main.sqlite_schema where type = 'trigger' and tbl_name glob '_zova_*' and tbl_name not glob '_zova_ct_*'";
    try std.testing.expectEqual(@as(i64, vector_maintenance.triggers.len), try readInt(&db, "select count(*)" ++ folded));
    inline for (vector_maintenance.triggers) |trigger| {
        try std.testing.expectEqual(@as(i64, 1), try readInt(&db, "select count(*)" ++ folded ++ " and name = '" ++ trigger.name ++ "'"));
    }
}
