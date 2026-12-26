//! A commit that died or failed half-way, and the handles that open the set or
//! refresh their stores before it is rolled back (#644,
//! notes/cwal-live-membership.md 4.9): no later write is lost or reaches
//! another table, and the mutations that must be caught. Built with CWAL's
//! test hooks (build.zig: test-cwal-membership-2).

const std = @import("std");
const zova = @import("zova.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_child = @import("cwal/child.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");
const sqlite = @import("sqlite.zig");
const test_child = @import("test_child.zig");

const chmod = @import("zova_test_support.zig").testingChmod;
const Database = zova.Database;
const gpa = std.testing.allocator;
const Dir = membership.Dir;
const createSet = membership.createSet;
const expectHealthy = membership.expectHealthy;
const expectIntact = membership.expectIntact;
const fail = membership.fail;
const openWaiting = membership.openWaiting;
const setFault = membership.setFault;
const setMutation = membership.setMutation;
const vectorsOf = membership.vectorsOf;

/// A membership change that dies, or fails, while handle `w` has the set
/// open; then perhaps an open, then writes through `w` to the stores of the
/// kind the change touches. Every write that succeeded is there after
/// everything closed and opened again, and every open succeeds.
const DeadChange = struct {
    change: Change,
    /// What opens the set between the death and `w`'s writes.
    opener: Opener,
    hooks: Hooks,

    /// `bind` and `unbind`: a vector store. `split`: main's graphs into the
    /// first graph store. `unbind_graph`: the only graph store.
    const Change = enum { bind, split, unbind, unbind_graph };
    const Opener = enum { none, reader, writer };
    const Hooks = struct {
        /// `CWAL_CRASH_AT`, or, with `tag`, `CWAL_FAIL_AT`.
        at: u64,
        tag: ?[:0]const u8 = null,
        mutate: [:0]const u8 = "",
    };
    const all_openers = [_]Opener{ .none, .reader, .writer };

    fn child(change: Change, main: [:0]const u8, extra: [:0]const u8, tag: ?[:0]const u8, at: [:0]const u8) !void {
        var db = try Database.open(main);
        defer db.deinit();
        if (tag) |t|
            cwal_child.setHooks(&.{ .{ "CWAL_FAIL_TAG", t }, .{ "CWAL_FAIL_AT", at }, .{ "CWAL_FAIL_STICKY", "1" } })
        else
            cwal_child.setHooks(&.{.{ "CWAL_CRASH_AT", at }});
        switch (change) {
            .bind => try db.bindNamedStore(.vector, "extra", extra),
            .unbind => try db.unbindNamedStore(.vector, "extra"),
            .split => _ = try db.splitNamedStore(.graph, "default", extra),
            .unbind_graph => try db.unbindNamedStore(.graph, "default"),
        }
    }

    fn setup(change: Change, main: [:0]const u8, store: [:0]const u8, extra: [:0]const u8) !void {
        try createSet(main, store);
        switch (change) {
            .bind, .unbind => try zova.createVectorStore(extra),
            .unbind_graph => try zova.createGraphStore(extra),
            .split => {},
        }
        var db = try Database.open(main);
        defer db.deinit();
        switch (change) {
            .bind => {},
            .unbind => {
                try db.bindNamedStore(.vector, "extra", extra);
                const s = try vectorsOf(&db, "extra");
                try db.begin();
                try s.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
                try s.putVector("c", "before", .{ .f32 = &.{ 1, 1 } });
                try db.putVector("v", "before", .{ .f32 = &.{ 1, 1 } });
                try db.commit();
            },
            .split, .unbind_graph => {
                if (change == .unbind_graph) try db.bindNamedStore(.graph, "default", extra);
                try db.begin();
                try db.createGraph("g");
                try db.putGraphNode(.{ .graph_name = "g", .node_id = "before", .kind = "k" });
                try db.putVector("v", "before", .{ .f32 = &.{ 1, 1 } });
                try db.commit();
            },
        }
    }

    /// The change's store is listed.
    fn bound(change: Change, db: *Database) !bool {
        const kind: zova.StoreKind = if (change == .bind or change == .unbind) .vector else .graph;
        const name = if (kind == .vector) "extra" else "default";
        _ = db.storeView(kind, name) catch |err| return if (err == error.BoundStoreNotFound) false else err;
        return true;
    }

    fn openCheck(case: DeadChange, main: [:0]const u8, opener: Opener, settled: bool) !void {
        if (opener == .none) return;
        var db = Database.openWithOptions(main, .{ .read_only = opener == .reader, .busy_timeout_ms = 5000 }) catch |err|
            return fail("{s} open: {s}", .{ @tagName(opener), @errorName(err) });
        defer db.deinit();
        try case.checkBefore(&db);
        // A reader leaves a dead commit for the next writer to settle.
        const health = if (settled or opener == .writer) expectHealthy(&db) else expectIntact(&db);
        health catch |err| return fail("{s} unhealthy: {s}", .{ @tagName(opener), @errorName(err) });
    }

    /// What the set held before the change.
    fn checkBefore(case: DeadChange, db: *Database) !void {
        const there = switch (case.change) {
            .bind => true,
            .unbind => !try bound(.unbind, db) or try (try vectorsOf(db, "extra")).hasVector("c", "before"),
            .split => try db.hasGraphNode("g", "before"),
            .unbind_graph => !try bound(.unbind_graph, db) or try db.hasGraphNode("g", "before"),
        };
        if (!there) return fail("lost what was there before", .{});
    }

    /// Null: the change finished, there was nothing left to crash.
    fn run(case: DeadChange, files: *const Files) !?bool {
        membership.violation_buf[0] = 0;
        try files.restore();
        const main = files.paths[0];
        const extra = files.paths[2];
        var wrote_extra = false;
        var wrote_graph = false;
        {
            var w = try openWaiting(main);
            defer w.deinit();
            var at_buf: [24]u8 = undefined;
            const at = try std.fmt.bufPrintSentinel(&at_buf, "{d}", .{case.hooks.at}, 0);
            var dead = try cwal_child.spawn(child, .{ case.change, main, extra, case.hooks.tag, at }, .{
                .env = &.{.{ "CWAL_MUTATE", case.hooks.mutate }},
                .stderr = if (case.hooks.tag != null) .ignore else .inherit,
            });
            switch (try cwal_child.outcome(&dead)) {
                .finished => return null,
                .failed => if (case.hooks.tag == null) return fail("the change failed", .{}),
                .killed => {},
            }
            setMutation(case.hooks.mutate);
            defer setMutation("");
            try case.openCheck(main, case.opener, false);
            // The first thing `w` does is write to the affected kind.
            if (case.change == .bind or case.change == .unbind) {
                if (vectorsOf(&w, "extra")) |s| {
                    if (case.change == .bind) try s.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
                    // The call's begin settles a dead unbind: the store of
                    // the view is then gone, and nothing is written.
                    if (s.putVector("c", "w", .{ .f32 = &.{ 3, 3 } })) {
                        wrote_extra = true;
                    } else |err| if (case.change != .unbind or err != error.BoundStoreNotFound) return err;
                } else |err| if (err != error.BoundStoreNotFound) return fail("w: {s}", .{@errorName(err)});
            } else {
                // The split's store is resolved, the call's begin rolls the
                // split back, and the call finds the store gone: it wrote
                // nothing.
                w.createGraph("new") catch |err| {
                    if (err != error.BoundStoreNotFound) return err;
                    try w.createGraph("new");
                };
                try w.putGraphNode(.{ .graph_name = "new", .node_id = "w", .kind = "k" });
                wrote_graph = true;
            }
            try w.putVector("v", "w", .{ .f32 = &.{ 3, 3 } });
            try case.checkBefore(&w);
            expectHealthy(&w) catch |err| return fail("w unhealthy: {s}", .{@errorName(err)});
            try case.openCheck(main, if (case.opener == .writer) .reader else .writer, true);
        }
        var z = try openWaiting(main);
        defer z.deinit();
        if (!try z.hasVector("v", "w")) return fail("lost a write to the default store", .{});
        if (wrote_extra and (!try bound(case.change, &z) or !try (try vectorsOf(&z, "extra")).hasVector("c", "w")))
            return fail("lost a write to extra", .{});
        if (wrote_graph and !try z.hasGraphNode("new", "w")) return fail("lost a graph write", .{});
        return true;
    }

    /// The set before the change, closed: every run starts from a copy.
    const Files = struct {
        d: *Dir,
        /// main, the default store and `extra`, null while it has no file.
        paths: [3][:0]const u8,
        bytes: [3]?[]u8 = @splat(null),

        fn init(d: *Dir, change: Change) !Files {
            var files: Files = .{ .d = d, .paths = .{ try d.path("main.zova"), try d.path("store.zova"), try d.path("extra.zova") } };
            errdefer files.deinit();
            try setup(change, files.paths[0], files.paths[1], files.paths[2]);
            try @import("zova_test_support.zig").testingNextFileTime();
            for (files.paths, &files.bytes) |path, *bytes| {
                bytes.* = d.tmp.dir.readFileAlloc(std.testing.io, std.fs.path.basename(path), gpa, .unlimited) catch |err| switch (err) {
                    error.FileNotFound => null,
                    else => return err,
                };
            }
            return files;
        }

        fn deinit(files: *Files) void {
            for (files.bytes) |bytes| if (bytes) |b| gpa.free(b);
        }

        fn restore(files: *const Files) !void {
            const io = std.testing.io;
            var it = files.d.tmp.dir.iterate();
            while (try it.next(io)) |entry| try files.d.tmp.dir.deleteFile(io, entry.name);
            for (files.paths, files.bytes) |path, bytes| {
                if (bytes) |b| try files.d.tmp.dir.writeFile(io, .{ .sub_path = std.fs.path.basename(path), .data = b });
            }
        }
    };

    /// The violations over every `at`.
    fn sweepAll(change: Change, openers: []const Opener, tag: ?[:0]const u8, mutate: [:0]const u8, quiet: bool) !usize {
        var violations: usize = 0;
        var d: Dir = .{ .tmp = std.testing.tmpDir(.{ .iterate = true }), .arena = .init(gpa) };
        defer d.deinit();
        var files = try Files.init(&d, change);
        defer files.deinit();
        for (openers) |opener| {
            var at: u64 = 1;
            while (at < 2000) : (at += 1) {
                const case: DeadChange = .{ .change = change, .opener = opener, .hooks = .{ .at = at, .tag = tag, .mutate = mutate } };
                const more = case.run(&files) catch |err| {
                    violations += 1;
                    if (!quiet) std.debug.print("#644 {s}, {s} opens, at {d}{s}: {s} {s}\n", .{ @tagName(change), @tagName(opener), at, tag orelse "", @errorName(err), std.mem.sliceTo(&membership.violation_buf, 0) });
                    if (quiet) return violations;
                    continue;
                };
                if (more == null) break;
            }
            if (at < 2) return error.PointNotReached;
            if (!quiet) std.debug.print("#644 {s}, {s} opens{s}{s}: {d} points\n", .{ @tagName(change), @tagName(opener), if (tag != null) ", failed " else "", tag orelse "", at - 1 });
        }
        return violations;
    }
};

test "#644: a bind killed at every CWAL event loses no later write of an open handle" {
    if (!cwal_set.available) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 0), try DeadChange.sweepAll(.bind, &DeadChange.all_openers, null, "", false));
}

test "#644: a split killed at every CWAL event loses no later write of an open handle" {
    if (!cwal_set.available) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 0), try DeadChange.sweepAll(.split, &DeadChange.all_openers, null, "", false));
}

test "#644: an unbind killed at every CWAL event loses no later write of an open handle" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]DeadChange.Change{ .unbind, .unbind_graph }) |change| {
        try std.testing.expectEqual(@as(usize, 0), try DeadChange.sweepAll(change, &DeadChange.all_openers, null, "", false));
    }
}

test "#644: a membership change whose commit fails loses no later write of an open handle" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]DeadChange.Change{ .bind, .split, .unbind, .unbind_graph }) |change| {
        for ([_][:0]const u8{ "write-wal", "sync-wal" }) |tag| {
            try std.testing.expectEqual(@as(usize, 0), try DeadChange.sweepAll(change, &DeadChange.all_openers, tag, "", false));
        }
    }
}

/// A cookie that names two schemas: a commit that creates tables `x` then `y`
/// dies half-way, a handle reads it outside a cut, and once it is rolled
/// back another writer creates `y` then `x`. The handle then writes to `x`.
const ReusedCookie = struct {
    how: How,
    where: Where = .main,
    mutate: [:0]const u8 = "",

    /// When the handle reads the dead commit: as it opens, as an open one
    /// attaches a store bound since, or as one that was open all along, with
    /// every store, prepares a statement.
    const How = enum { open, refresh, prepare };
    /// The file the tables are in. The commit writes it and the next one, or
    /// a store alone. A commit publishes its files in slot order, and one
    /// that published them all is kept, so only the first is ever read with
    /// a schema that is rolled back.
    const Where = enum { main, store, store_alone };

    /// A refresh reads main's schema for the list, and a store's as it
    /// attaches it.
    var pause_name: []const u8 = "refresh-resolved";

    fn pause(name: []const u8) void {
        if (!std.mem.eql(u8, name, pause_name)) return;
        cwal.test_delay.point_hook = null;
        sync();
    }

    fn sync() void {
        test_child.parent.send("r") catch @panic("send");
        var byte: [1]u8 = undefined;
        test_child.parent.receive(&byte) catch @panic("receive");
    }

    fn create(db: *Database, comptime order: [2][]const u8, where: Where) !void {
        try db.begin();
        errdefer db.rollback() catch {};
        var buffer: [256]u8 = undefined;
        const schema = if (where != .main) cwal_set.memberSchema(db.cwal_conn.?, 2) else "main";
        inline for (order) |t| try db.exec(try std.fmt.bufPrintSentinel(&buffer, "create table {s}.{s}(v)", .{ schema, t }, 0));
        switch (where) {
            .main => try db.putVector("v", "ddl", .{ .f32 = &.{ 1, 1 } }),
            .store => try db.exec(try std.fmt.bufPrintSentinel(&buffer, "create table {s}.z(v)", .{cwal_set.memberSchema(db.cwal_conn.?, 3)}, 0)),
            .store_alone => {},
        }
        try db.commit();
    }

    fn die(main: [:0]const u8, where: Where, at: [:0]const u8) !void {
        var db = try Database.open(main);
        defer db.deinit();
        cwal_child.setHooks(&.{.{ "CWAL_CRASH_AT", at }});
        try create(&db, .{ "x", "y" }, where);
    }

    fn handle(main: [:0]const u8, how: How, where: Where) !void {
        if (how == .refresh and where != .main) pause_name = "refresh-attached";
        if (how == .open) cwal.test_delay.point_hook = pause;
        var db = try openWaiting(main);
        defer db.deinit();
        if (how == .prepare) {
            sync();
            // Preparing finds no `x` in the schemas it has and loads them
            // again; that fails unless the dead commit is visible.
            var insert: ?sqlite.Statement = db.sqlite_db.prepare("insert into x values ('for-x')") catch null;
            defer if (insert) |*stmt| stmt.deinit();
            sync();
            if (insert) |*stmt| {
                if (try stmt.step() != .done) return error.TestUnexpectedResult;
                return;
            }
        }
        if (how == .refresh) {
            sync();
            cwal.test_delay.point_hook = pause;
            // The begin of this read refreshes the handle. The insert could
            // not start it: `x` is in a store that is not attached yet.
            var stmt = try db.sqlite_db.prepare("select count(*) from sqlite_schema");
            defer stmt.deinit();
            _ = try stmt.step();
        }
        if (cwal.test_delay.point_hook != null) return error.PointNotReached;
        try db.exec("insert into x values ('for-x')");
    }

    /// Null: the commit finished.
    fn run(case: ReusedCookie, at: u64) !?bool {
        var d = Dir.init();
        defer d.deinit();
        const main = try d.path("main.zova");
        const stores = [_][:0]const u8{ try d.path("extra.zova"), try d.path("last.zova") };
        try createSet(main, try d.path("store.zova"));
        for (stores) |path| try zova.createVectorStore(path);
        var w = try openWaiting(main);
        defer w.deinit();
        const env: []const [2][]const u8 = &.{.{ "CWAL_MUTATE", case.mutate }};
        var byte: [1]u8 = undefined;
        var h: ?test_child.Child = null;
        defer if (h) |*c| c.kill();
        if (case.how == .refresh) {
            h = try cwal_child.spawn(handle, .{ main, case.how, case.where }, .{ .env = env });
            try h.?.receive(&byte);
        }
        for (stores, [_][]const u8{ "extra", "last" }) |path, name| try w.bindNamedStore(.vector, name, path);
        if (case.how == .prepare) {
            h = try cwal_child.spawn(handle, .{ main, case.how, case.where }, .{ .env = env });
            try h.?.receive(&byte);
        }
        var at_buf: [24]u8 = undefined;
        var dead = try cwal_child.spawn(die, .{ main, case.where, try std.fmt.bufPrintSentinel(&at_buf, "{d}", .{at}, 0) }, .{});
        switch (try cwal_child.outcome(&dead)) {
            .finished => return null,
            .failed => return error.DdlFailed,
            .killed => {},
        }
        if (case.how == .open) h = try cwal_child.spawn(handle, .{ main, case.how, case.where }, .{ .env = env }) else try h.?.send("g");
        try h.?.receive(&byte);
        // Unless recovery kept the dead commit, and its tables. A transaction that first
        // meets the dead commit is refused: its write rolls that commit back
        // (`Conflict`), or the next begin does (`Busy`).
        var tries: usize = 0;
        while (true) : (tries += 1) {
            create(&w, .{ "y", "x" }, case.where) catch |err| {
                if (tries < 2 and (err == error.Conflict or err == error.Busy)) continue;
                if (err != error.SqliteError) return err;
                for ([_][]const u8{ "x", "y" }) |table| {
                    _ = countOf(&w, case.where, table, "for-x") catch return err;
                }
            };
            break;
        }
        try h.?.send("g");
        const ended = try cwal_child.outcome(&h.?);
        h = null;
        if (ended != .finished) return error.HandleFailed;
        if (try countOf(&w, case.where, "x", "for-x") != 1 or try countOf(&w, case.where, "y", "for-x") != 0) return error.WrongTable;
        var stmt = try w.sqlite_db.prepare("pragma integrity_check");
        defer stmt.deinit();
        if (try stmt.step() != .row or !std.mem.eql(u8, stmt.columnText(0), "ok")) return error.Corrupt;
        return true;
    }

    fn countOf(db: *Database, where: Where, table: []const u8, value: []const u8) !i64 {
        var buffer: [256]u8 = undefined;
        const schema = if (where != .main) cwal_set.memberSchema(db.cwal_conn.?, 2) else "main";
        var stmt = try db.sqlite_db.prepare(try std.fmt.bufPrintSentinel(&buffer, "select count(*) from {s}.{s} where v = '{s}'", .{ schema, table, value }, 0));
        defer stmt.deinit();
        if (try stmt.step() != .row) return error.TestUnexpectedResult;
        return stmt.columnInt64(0);
    }

    fn sweepAll(case: ReusedCookie, quiet: bool) !usize {
        var violations: usize = 0;
        var at: u64 = 1;
        while (at < 1000) : (at += 1) {
            const more = case.run(at) catch |err| {
                violations += 1;
                if (quiet) return violations;
                std.debug.print("#644 reused cookie {any}, at {d}: {s}\n", .{ case, at, @errorName(err) });
                continue;
            };
            if (more == null) break;
        }
        if (at < 2) return error.PointNotReached;
        if (!quiet) std.debug.print("#644 reused cookie, {s}{s}: {d} points\n", .{ @tagName(case.how), switch (case.where) {
            .main => "",
            .store => ", store",
            .store_alone => ", store alone",
        }, at - 1 });
        return violations;
    }
};

test "#644: a handle that opens, attaches a store or prepares beside a dead schema change writes to the right table" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]ReusedCookie.How{ .open, .refresh, .prepare }) |how| {
        for ([_]ReusedCookie.Where{ .main, .store, .store_alone }) |where| {
            try std.testing.expectEqual(@as(usize, 0), try (ReusedCookie{ .how = how, .where = where }).sweepAll(false));
        }
    }
}

test "#644: a long write transaction on main does not make a writer's open wait" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    try createSet(main, try d.path("store.zova"));
    var a = try openWaiting(main);
    defer a.deinit();
    try a.exec("create table t(v)");
    try a.beginImmediate();
    try a.exec("insert into t values (1)");
    var b = try Database.openWithOptions(main, .{ .busy_timeout_ms = 100 });
    b.deinit();
    try a.commit();
}

/// A commit on main and a store that stops in its window, its reservations
/// held.
const LiveWindow = struct {
    fn pause(name: []const u8) void {
        if (!std.mem.eql(u8, name, "phase2")) return;
        cwal.test_delay.point_hook = null;
        ReusedCookie.sync();
    }

    fn child(main: [:0]const u8) !void {
        var db = try openWaiting(main);
        defer db.deinit();
        try db.begin();
        try db.exec("insert into t values ('window')");
        try db.putVector("v", "window", .{ .f32 = &.{ 1, 1 } });
        cwal.test_delay.point_hook = pause;
        try db.commit();
        if (cwal.test_delay.point_hook != null) return error.PointNotReached;
    }

    /// Handles that open in the window, whose writer then dies or goes on:
    /// both open, and then see its commit as a whole or not at all (recovery
    /// keeps a dead one that is complete), and the new writer's writes stay.
    fn run(dies: bool) !void {
        var d = Dir.init();
        defer d.deinit();
        const main = try d.path("main.zova");
        try createSet(main, try d.path("store.zova"));
        {
            var db = try openWaiting(main);
            defer db.deinit();
            try db.exec("create table t(v)");
        }
        var byte: [1]u8 = undefined;
        var c = try cwal_child.spawn(child, .{main}, .{});
        var running = true;
        defer if (running) c.kill();
        try c.receive(&byte);
        var kept = false;
        {
            var w = try Database.openWithOptions(main, .{ .busy_timeout_ms = 200 });
            defer w.deinit();
            var r = try Database.openWithOptions(main, .{ .busy_timeout_ms = 200, .read_only = true });
            defer r.deinit();
            for ([_]*Database{ &w, &r }) |db| {
                try std.testing.expect(try db.hasVector("v", "a"));
                try std.testing.expect(!try db.hasVector("v", "window"));
            }
            running = false;
            if (dies) c.kill() else {
                try c.send("g");
                if (try cwal_child.outcome(&c) != .finished) return error.WindowFailed;
            }
            try w.putVector("v", "w", .{ .f32 = &.{ 2, 2 } });
            kept = try w.hasVector("v", "window");
            if (!dies) try std.testing.expect(kept);
            for ([_]*Database{ &w, &r }) |db| {
                try std.testing.expectEqual(kept, try db.hasVector("v", "window"));
                try std.testing.expect(try db.hasVector("v", "w"));
                try expectHealthy(db);
            }
        }
        var z = try openWaiting(main);
        defer z.deinit();
        try std.testing.expect(try z.hasVector("v", "w"));
        try std.testing.expectEqual(kept, try z.hasVector("v", "window"));
        var stmt = try z.sqlite_db.prepare("select count(*) from t");
        defer stmt.deinit();
        try std.testing.expect(try stmt.step() == .row);
        try std.testing.expectEqual(@as(i64, @intFromBool(kept)), stmt.columnInt64(0));
        try expectHealthy(&z);
    }
};

test "#644: an open beside a commit that is still in progress succeeds, whether its writer then dies or goes on" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ true, false }) |dies| try LiveWindow.run(dies);
    setMutation("open-waits-or-fails");
    defer setMutation("");
    try std.testing.expectError(error.Busy, LiveWindow.run(false));
}

test "#644: a read-write open of a main file this process cannot write reads the list without a header" {
    // The other builds have the open itself (database_filesystem_tests.zig).
    if (!cwal_set.available or @import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    var db = try Database.create(main);
    db.deinit();
    try chmod(main, 0o444);
    defer chmod(main, 0o644) catch {};
    setMutation("list-full-cut");
    defer setMutation("");
    try std.testing.expectError(error.CommitSetNeedsRepair, Database.open(main));
    setMutation("");
    db = try Database.open(main);
    defer db.deinit();
    try std.testing.expect(db.isReadOnly());
}

var settled_writer: ?*Database = null;

fn changeSchemaAtSettled(name: []const u8) void {
    if (!std.mem.eql(u8, name, "schemas-settled")) return;
    cwal.test_delay.point_hook = null;
    settled_writer.?.exec("drop table x; create table y(v); create table x(v)") catch |err| {
        membership.hook_failed = err;
    };
}

test "#644: a schema change between the schemas' discard and the next begin is seen" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    try createSet(main, try d.path("store.zova"));
    var w = try openWaiting(main);
    defer w.deinit();
    try w.exec("create table x(v)");
    var h = try openWaiting(main);
    defer h.deinit();
    // As a statement of its own, and in a declared transaction. Any other
    // one reloads the schemas in its own snapshot.
    for ([_]bool{ false, true }) |declared| {
        try h.exec("select count(*) from x");
        h.cwal_conn.?.schemas_raw = true;
        settled_writer = &w;
        membership.hook_failed = null;
        cwal.test_delay.point_hook = changeSchemaAtSettled;
        defer cwal.test_delay.point_hook = null;
        if (declared) try h.beginImmediate();
        try h.exec("insert into x values ('for-x')");
        if (declared) try h.commit();
        if (membership.hook_failed) |err| return err;
        try std.testing.expect(cwal.test_delay.point_hook == null);
        try std.testing.expectEqual(@as(i64, 1), try ReusedCookie.countOf(&w, .main, "x", "for-x"));
        try std.testing.expectEqual(@as(i64, 0), try ReusedCookie.countOf(&w, .main, "y", "for-x"));
        try w.exec("drop table y");
    }
}

/// The page's state for slot `bit` is changed, as an earlier version's open
/// left it after it read a list outside a cut.
fn changeSlot(db: *Database, change: cwal.Conn.MemberChange) !void {
    const conn = db.cwal_conn.?;
    try cwal_set.lockGate(conn);
    defer cwal_set.unlockGate(conn);
    conn.changeMembers(change);
}

test "#644: a listed store whose slot is still pending, or missing, is not lost" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][:0]const u8{ "", "route-by-page", "reader-reconciles", "row-no-slot-ok", "reconcile-no-slot-repair" }) |mutation| {
        const err: ?anyerror = if (slotStates(mutation)) |_| null else |e| e;
        setMutation("");
        if (mutation.len == 0) {
            if (err) |e| return e;
        } else {
            std.debug.print("#644 mutation {s}: {s}\n", .{ mutation, if (err) |e| @errorName(e) else "not caught" });
            try std.testing.expect(err != null);
        }
    }
}

fn slotStates(mutation: [:0]const u8) !void {
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    const extra = try d.path("extra.zova");
    try createSet(main, try d.path("store.zova"));
    try zova.createGraphStore(extra);
    var w = try openWaiting(main);
    defer w.deinit();
    try w.bindNamedStore(.graph, "default", extra);
    try w.createGraph("g");
    const slot: u32 = @as(u32, 1) << @intCast((try w.storeView(.graph, "default")).slot);
    setMutation(mutation);

    // Row, slot pending: a new reader, an open reader and an open writer
    // use the store; the readers leave the slot as it is.
    try changeSlot(&w, .{ .remove = slot });
    try changeSlot(&w, .{ .grow = slot });
    {
        const page = w.cwal_conn.?.pageMembers();
        try std.testing.expect(page.pending & slot != 0);
        var r = try Database.openWithOptions(main, .{ .read_only = true });
        defer r.deinit();
        try std.testing.expect(try r.hasGraph("g"));
        try std.testing.expectEqual(page, w.cwal_conn.?.pageMembers());
        try w.putGraphNode(.{ .graph_name = "g", .node_id = "pending", .kind = "k" });
        try std.testing.expect(try r.hasGraphNode("g", "pending"));
        try std.testing.expectEqual(page, w.cwal_conn.?.pageMembers());
    }
    // A writer's open activates it.
    {
        var other = try openWaiting(main);
        defer other.deinit();
        try std.testing.expect(other.cwal_conn.?.pageMembers().pending & slot == 0);
        try std.testing.expect(try other.hasGraphNode("g", "pending"));
    }

    // Row, no slot: an open handle must not take main's own tables for the
    // store's. A writer's open adds the slot again.
    try changeSlot(&w, .{ .remove = slot });
    if (w.createGraph("main")) |_| return error.FellBackToMain else |_| {}
    if (w.createGraph("main")) |_| return error.FellBackToMain else |_| {}
    {
        var other = try openWaiting(main);
        defer other.deinit();
        try std.testing.expect(try other.hasGraphNode("g", "pending"));
        try expectHealthy(&other);
    }
    try std.testing.expect(try w.hasGraphNode("g", "pending"));
    try w.putGraphNode(.{ .graph_name = "g", .node_id = "after", .kind = "k" });
    try expectHealthy(&w);
}

// A slot repair writes the page, not main, so a prepared transaction that
// holds main does not stop it (#755).
test "#755: an open repairs a store's slot while a prepared transaction holds main" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |pending| {
        errdefer std.debug.print("#755 slot repair, slot pending={}\n", .{pending});
        var d = Dir.init();
        defer d.deinit();
        const main = try d.path("main.zova");
        const extra = try d.path("extra.zova");
        try createSet(main, try d.path("store.zova"));
        try zova.createGraphStore(extra);
        const xid: zova.PreparedXid = @splat(7);
        var w = try openWaiting(main);
        defer w.deinit();
        try w.exec("create table p(x)");
        try w.bindNamedStore(.graph, "default", extra);
        try w.createGraph("g");
        const slot: u32 = @as(u32, 1) << @intCast((try w.storeView(.graph, "default")).slot);
        try w.beginPreparable(.{ .writes = &.{.main} });
        try w.exec("insert into p values (1)");
        _ = try w.prepareTransaction(xid);
        try changeSlot(&w, .{ .remove = slot });
        if (pending) try changeSlot(&w, .{ .grow = slot });
        {
            var other = try openWaiting(main);
            defer other.deinit();
            const page = other.cwal_conn.?.pageMembers();
            try std.testing.expect(page.present & slot != 0 and page.pending & slot == 0);
            try other.putGraphNode(.{ .graph_name = "g", .node_id = "n", .kind = "k" });
            try std.testing.expectError(error.Busy, other.exec("insert into p values (2)"));
            _ = try other.resolvePrepared(xid, .commit);
            try expectHealthy(&other);
        }
        try std.testing.expect(try w.hasGraphNode("g", "n"));
        try expectHealthy(&w);
    }
}

test "#644: discarding schemas keeps the caller's writable_schema and its virtual tables, and happens once" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    try createSet(main, try d.path("store.zova"));
    var db = try openWaiting(main);
    defer db.deinit();
    const conn = db.cwal_conn.?;
    const handle = db.sqlite_db.handle;
    const c = sqlite.c;
    // An open or a refresh beside no unfinished commit reloads nothing.
    try std.testing.expect(!conn.schemas_raw);
    try std.testing.expectEqual(@as(u64, 0), conn.stats.schema_settles);
    {
        const extra = try d.path("extra.zova");
        try zova.createVectorStore(extra);
        var other = try openWaiting(main);
        defer other.deinit();
        try other.bindNamedStore(.vector, "extra", extra);
        const attaches = conn.stats.attaches;
        try std.testing.expect(!try db.hasVector("v", "none"));
        try std.testing.expectEqual(attaches + 1, conn.stats.attaches);
        for ([_]*Database{ &db, &other }) |h| {
            try std.testing.expect(!h.cwal_conn.?.schemas_raw);
            try std.testing.expectEqual(@as(u64, 0), h.cwal_conn.?.stats.schema_settles);
        }
    }
    try db.exec("create virtual table f using fts5(body)");
    try db.exec("insert into f values ('one')");
    const settles = conn.stats.schema_settles;
    for (0..5) |_| try db.exec("insert into f values ('steady')");
    try std.testing.expectEqual(settles, conn.stats.schema_settles);
    for ([_]c_int{ 1, 0 }) |want| {
        _ = c.sqlite3_db_config(handle, c.SQLITE_DBCONFIG_WRITABLE_SCHEMA, want, @as(?*c_int, null));
        var stmt = try db.sqlite_db.prepare("select count(*) from f where f match 'one'");
        defer stmt.deinit();
        conn.schemas_raw = true;
        const before = conn.stats.schema_settles;
        try std.testing.expect(try stmt.step() == .row);
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(0));
        try std.testing.expectEqual(before + 1, conn.stats.schema_settles);
        try std.testing.expect(!conn.schemas_raw);
        var now: c_int = -1;
        _ = c.sqlite3_db_config(handle, c.SQLITE_DBCONFIG_WRITABLE_SCHEMA, @as(c_int, -1), &now);
        try std.testing.expectEqual(want, now);
    }
    // A write in autocommit mode, new or kept, reloads them once and keeps
    // its bindings; so does `VACUUM`.
    var insert = try db.sqlite_db.prepare("insert into f values (?1)");
    defer insert.deinit();
    try insert.bindText(1, "bound");
    conn.schemas_raw = true;
    const once = conn.stats.schema_settles;
    for (0..3) |_| {
        try std.testing.expect(try insert.step() == .done);
        try insert.reset();
        try db.exec("insert into f values ('new')");
    }
    try std.testing.expectEqual(once + 1, conn.stats.schema_settles);
    try std.testing.expect(!conn.schemas_raw);
    {
        var bound = try db.sqlite_db.prepare("select count(*) from f where f match 'bound'");
        defer bound.deinit();
        try std.testing.expect(try bound.step() == .row);
        try std.testing.expectEqual(@as(i64, 3), bound.columnInt64(0));
    }
    conn.schemas_raw = true;
    try db.vacuum();
    try std.testing.expect(!conn.schemas_raw);
    try std.testing.expectEqual(once + 2, conn.stats.schema_settles);
    conn.schemas_raw = true;
    try cwal_set.beginVacuum(conn, true);
    cwal_set.endVacuum(conn);
    try std.testing.expect(!conn.schemas_raw);
    // Zova's vector tables, while another statement has begun and not ended.
    conn.schemas_raw = true;
    try db.begin();
    try db.putVector("v", "k", .{ .f32 = &.{ 1, 1 } });
    try db.exec("insert into f values ('two')");
    try db.commit();
    try std.testing.expect(try db.hasVector("v", "k"));
    try expectHealthy(&db);
}

test "#644 mutations: each part of the fix is needed" {
    if (!cwal_set.available) return error.SkipZigTest;
    // The list read outside a cut: a store bound by a dead commit is used.
    var caught = try DeadChange.sweepAll(.bind, &.{.none}, null, "list-raw", true);
    std.debug.print("#644 mutation list-raw: {d}\n", .{caught});
    try std.testing.expect(caught != 0);
    // A writer's open reads the list while a dead bind is unresolved: one
    // that is kept has only its pending key in it, and its slot is removed.
    caught = try DeadChange.sweepAll(.bind, &.{.writer}, null, "reconcile-unresolved", true);
    std.debug.print("#644 mutation reconcile-unresolved: {d}\n", .{caught});
    try std.testing.expect(caught != 0);
    // Schemas read outside a cut, in a store. In main it shows nothing: the
    // list's read of main at a cut meets another cookie, so SQLite loads
    // main's schema again by itself.
    caught = try (ReusedCookie{ .how = .open, .where = .store, .mutate = "schema-no-discard" }).sweepAll(true);
    std.debug.print("#644 mutation schema-no-discard: {d}\n", .{caught});
    try std.testing.expect(caught != 0);
    // A handle open all along reads no list, so in main it shows too.
    caught = try (ReusedCookie{ .how = .prepare, .mutate = "schema-no-discard" }).sweepAll(true);
    std.debug.print("#644 mutation schema-no-discard, prepare: {d}\n", .{caught});
    try std.testing.expect(caught != 0);
    caught = try (ReusedCookie{ .how = .refresh, .where = .store, .mutate = "attach-no-discard" }).sweepAll(true);
    std.debug.print("#644 mutation attach-no-discard: {d}\n", .{caught});
    try std.testing.expect(caught != 0);
}

const Start = enum { query, optimistic, declared, autocommit };

/// Start a transaction as `how` does, and end it.
fn startOnce(db: *Database, how: Start) !void {
    switch (how) {
        .query => try db.exec("select count(*) from t"),
        .optimistic => {
            try db.begin();
            try db.rollback();
        },
        .declared => {
            try db.beginImmediate();
            try db.rollback();
        },
        .autocommit => try db.exec("insert into t values ('h')"),
    }
}

test "#644: a reload of the schemas that fails ends its begin, and the next one reloads them" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    try createSet(main, try d.path("store.zova"));
    var w = try openWaiting(main);
    defer w.deinit();
    try w.exec("create table t(v)");
    var h = try openWaiting(main);
    defer h.deinit();
    const conn = h.cwal_conn.?;
    for (std.enums.values(Start)) |how| {
        var failed: usize = 0;
        for ([_][:0]const u8{ "read-wal", "read-db" }) |tag| {
            var at: usize = 1;
            while (true) : (at += 1) {
                // New commits, so that the handle's cached pages are stale.
                try w.exec("insert into t values ('w')");
                try w.putVector("v", "k", .{ .f32 = &.{ 1, 1 } });
                try startOnce(&h, .query);
                try w.exec("insert into t values ('w')");
                try w.putVector("v", "k", .{ .f32 = &.{ 2, 2 } });
                conn.schemas_raw = true;
                const settles = conn.stats.schema_settles;
                var buffer: [24]u8 = undefined;
                cwal.fault.fail_seen = 0;
                setFault(tag, try std.fmt.bufPrintSentinel(&buffer, "{d}", .{at}, 0));
                const ended = startOnce(&h, how);
                const seen = cwal.fault.fail_seen;
                setFault("", "");
                if (seen < at) {
                    try ended;
                    break;
                }
                if (ended) |_| {} else |_| if (conn.stats.schema_settles == settles) {
                    failed += 1;
                    try std.testing.expect(conn.schemas_raw);
                }
                // No transaction and no reservation is left.
                try std.testing.expect(sqlite.c.sqlite3_get_autocommit(h.sqlite_db.handle) != 0);
                try std.testing.expect(conn.txn == .none);
                try std.testing.expectEqual(@as(u32, 0), conn.r_ex | conn.r_sh);
                try startOnce(&h, how);
                try std.testing.expect(!conn.schemas_raw);
                try std.testing.expect(conn.stats.schema_settles > settles);
            }
        }
        std.debug.print("#644 reload fails, {s}: {d}\n", .{ @tagName(how), failed });
        try std.testing.expect(failed != 0);
    }
    try expectHealthy(&h);
}

/// An open beside `w` whose read or open of a WAL or database file fails
/// once, at the `at`th: how it ended, and how many reads it tried again.
/// Null: it made fewer.
fn openFailingOnce(main: [:0]const u8, tag: [:0]const u8, at: usize) !?struct { ok: bool, retries: u64 } {
    var buffer: [24]u8 = undefined;
    cwal.fault.fail_seen = 0;
    setFault(tag, try std.fmt.bufPrintSentinel(&buffer, "{d}", .{at}, 0));
    defer setFault("", "");
    var db = Database.openWithOptions(main, .{ .read_only = true, .busy_timeout_ms = 1000 }) catch {
        return .{ .ok = false, .retries = 0 };
    };
    defer db.deinit();
    if (cwal.fault.fail_seen < at) return null;
    return .{ .ok = true, .retries = db.cwal_conn.?.stats.raw_retries };
}

test "#644: a read outside a cut that fails once is tried again" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    try createSet(main, try d.path("store.zova"));
    var w = try openWaiting(main);
    defer w.deinit();
    try w.putVector("v", "k", .{ .f32 = &.{ 1, 1 } });
    try w.exec("create table t(v)");
    var failed: [2]usize = @splat(0);
    for ([_][:0]const u8{ "", "raw-no-retry" }, &failed) |mutation, *n| {
        setMutation(mutation);
        defer setMutation("");
        var retried: usize = 0;
        for ([_][:0]const u8{ "read-wal", "read-db" }) |tag| {
            var at: usize = 1;
            while (try openFailingOnce(main, tag, at)) |end| : (at += 1) {
                if (!end.ok) n.* += 1;
                if (end.retries != 0) retried += 1;
            }
            std.debug.print("#644 {s} {s}: {d} reads, {d} opens failed, {d} retried\n", .{ mutation, tag, at - 1, n.*, retried });
        }
        try std.testing.expectEqual(mutation.len == 0, retried != 0);
    }
    try std.testing.expect(failed[0] < failed[1]);
    try expectHealthy(&w);
}

// -- PRAGMAs (#653) -----------------------------------------------------------

/// Every PRAGMA with a read of its own, on what `writePragmaState` changes.
const content_pragma_sql = [_][:0]const u8{
    "pragma user_version",           "pragma main.user_version",    "pragma main.application_id",
    "pragma main.schema_version",    "pragma main.page_count",      "pragma main.freelist_count",
    "pragma table_info(y)",          "pragma main.table_info(z)",   "pragma table_xinfo('z')",
    "pragma main.table_list",        "pragma index_list(b)",        "pragma index_list(z)",
    "pragma index_info(zi)",         "pragma index_xinfo(bi)",      "pragma foreign_key_list(z)",
    "pragma main.foreign_key_check", "pragma main.integrity_check", "pragma main.quick_check",
};

fn pragmaState(db: *Database) !void {
    try db.exec("pragma main.user_version=3; create table b(v primary key); create table z(v references b(v)); create index zi on z(v)");
}

/// The commit that dies: it changes a store and what every PRAGMA above
/// returns, except the checks and `application_id`, which a handle cannot
/// set (#713).
fn writePragmaState(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    try db.begin();
    try db.exec("pragma main.user_version=7; create table y(v); drop table z; " ++
        "create index bi on b(v); insert into b values(zeroblob(20000)), (1)");
    try db.putVector("v", "dead", .{ .f32 = &.{ 1, 1 } });
    try db.commit();
}

/// Every row of `sql`, as text.
fn rowsText(out: *std.ArrayList(u8), stmt: *sqlite.Statement) ![]const u8 {
    out.clearRetainingCapacity();
    try stmt.reset();
    while (try stmt.step() == .row) {
        for (0..@intCast(sqlite.c.sqlite3_column_count(stmt.handle))) |i| {
            try out.appendSlice(gpa, stmt.columnText(@intCast(i)));
            try out.append(gpa, '|');
        }
        try out.append(gpa, '\n');
    }
    return out.items;
}

/// No transaction, no reservation, and no file still read.
fn expectNothingOpen(db: *Database) !void {
    const conn = db.cwal_conn.?;
    try std.testing.expect(sqlite.c.sqlite3_get_autocommit(db.sqlite_db.handle) != 0);
    try std.testing.expectEqual(sqlite.c.SQLITE_TXN_NONE, sqlite.c.sqlite3_txn_state(db.sqlite_db.handle, null));
    try std.testing.expect(conn.txn == .none);
    try std.testing.expectEqual(@as(u32, 0), conn.r_ex | conn.r_sh);
    try std.testing.expect(!sqlite.inStatementRead(db.sqlite_db.handle));
}

const Statements = [content_pragma_sql.len]sqlite.Statement;

fn prepareAll(db: *Database) !Statements {
    var statements: Statements = undefined;
    var n: usize = 0;
    errdefer for (statements[0..n]) |*s| s.deinit();
    while (n < statements.len) : (n += 1) statements[n] = try db.sqlite_db.prepare(content_pragma_sql[n]);
    return statements;
}

test "#653: a PRAGMA never returns what a dead commit wrote" {
    if (!cwal_set.available) return error.SkipZigTest;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var wrong: usize = 0;
    var rolled_back: usize = 0;
    var at: usize = 1;
    while (at < 2000) : (at += 1) {
        var d = Dir.init();
        defer d.deinit();
        const main = try d.path("main.zova");
        try createSet(main, try d.path("store.zova"));
        {
            var db = try Database.open(main);
            defer db.deinit();
            try pragmaState(&db);
        }
        var r = try Database.openWithOptions(main, .{ .read_only = true, .busy_timeout_ms = 5000 });
        defer r.deinit();
        var w = try openWaiting(main);
        defer w.deinit();
        var o = try openWaiting(main);
        defer o.deinit();
        // What each returns before the commit, read by statements that also
        // run after it.
        var want: [content_pragma_sql.len][]u8 = @splat(&.{});
        defer for (want) |text| gpa.free(text);
        var kept_r = try prepareAll(&r);
        defer for (&kept_r) |*s| s.deinit();
        var kept_w = try prepareAll(&w);
        defer for (&kept_w) |*s| s.deinit();
        for (&kept_r, &kept_w, &want, content_pragma_sql) |*of_r, *of_w, *text, sql| {
            text.* = try gpa.dupe(u8, try rowsText(&out, of_r));
            try std.testing.expectEqualStrings(text.*, try rowsText(&out, of_w));
            if (std.mem.find(u8, sql, "(y)") == null and std.mem.find(u8, sql, "bi)") == null and std.mem.find(u8, sql, "foreign_key_check") == null)
                try std.testing.expect(text.len != 0);
        }

        var buffer: [24]u8 = undefined;
        const n = try std.fmt.bufPrintSentinel(&buffer, "{d}", .{at}, 0);
        var child = try cwal_child.spawn(writePragmaState, .{main}, .{ .env = &.{.{ "CWAL_CRASH_AT", n }} });
        switch (try cwal_child.outcome(&child)) {
            .finished => break,
            .failed => return error.TestUnexpectedResult,
            .killed => {},
        }
        // A handle that opens beside the dead commit, and prepares before it
        // has read at a cut.
        var late = try Database.openWithOptions(main, .{ .read_only = true, .busy_timeout_ms = 5000 });
        defer late.deinit();
        var got: [6][content_pragma_sql.len][]u8 = @splat(@splat(&.{}));
        defer for (got) |of_handle| for (of_handle) |text| gpa.free(text);
        var new_late = try prepareAll(&late);
        defer for (&new_late) |*s| s.deinit();
        var new_r = try prepareAll(&r);
        defer for (&new_r) |*s| s.deinit();
        var new_w = try prepareAll(&w);
        defer for (&new_w) |*s| s.deinit();
        for ([_]*Database{ &late, &r, &r, &w, &w }, [_]*Statements{ &new_late, &kept_r, &new_r, &kept_w, &new_w }, got[0..5]) |db, statements, *of_handle| {
            for (statements, of_handle) |*stmt, *text| text.* = try gpa.dupe(u8, try rowsText(&out, stmt));
            try expectNothingOpen(db);
        }
        // A write settles the commit, kept or rolled back, perhaps after its
        // statement has read the dead commit's schema.
        o.exec("insert into b select v from b where 0") catch {};
        var new_o = try prepareAll(&o);
        defer for (&new_o) |*s| s.deinit();
        for (&new_o, &got[5]) |*stmt, *text| text.* = try gpa.dupe(u8, try rowsText(&out, stmt));
        try expectNothingOpen(&o);
        if (try oneInteger(&o, "select user_version from pragma_user_version") != 3) continue;
        rolled_back += 1;
        for (got) |of_handle| for (of_handle, want, content_pragma_sql) |text, expected, sql| {
            if (std.mem.eql(u8, text, expected)) continue;
            wrong += 1;
            if (wrong <= 10) std.debug.print("#653 at {d}, {s}: {s} not {s}\n", .{ at, sql, text, expected });
        };
    }
    std.debug.print("#653: {d} points, {d} rolled back, {d} wrong\n", .{ at - 1, rolled_back, wrong });
    try std.testing.expect(rolled_back != 0 and at < 2000);
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

fn oneInteger(db: *Database, sql: [:0]const u8) !i64 {
    var stmt = try db.sqlite_db.prepare(sql);
    defer stmt.deinit();
    try std.testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

/// A set, `h` and another writer.
const Pair = struct {
    d: Dir,
    h: Database,
    other: Database,

    fn init(pair: *Pair, options: zova.OpenOptions) !void {
        pair.d = Dir.init();
        errdefer pair.d.deinit();
        const main = try pair.d.path("main.zova");
        try createSet(main, try pair.d.path("store.zova"));
        pair.other = try openWaiting(main);
        errdefer pair.other.deinit();
        try pragmaState(&pair.other);
        try pair.other.exec("create table t(v)");
        pair.h = try Database.openWithOptions(main, options);
    }

    fn deinit(pair: *Pair) void {
        pair.h.deinit();
        pair.other.deinit();
        pair.d.deinit();
    }
};

const vector: zova.VectorValuesConst = .{ .f32 = &.{ 1, 1 } };

test "#653: what a handle may do while a PRAGMA's rows are open" {
    if (!cwal_set.available) return error.SkipZigTest;
    var pair: Pair = undefined;
    try pair.init(.{ .busy_timeout_ms = 1000 });
    defer pair.deinit();
    const h = &pair.h;
    for ([_][:0]const u8{ "pragma main.table_list", "pragma main.user_version" }) |sql| {
        var stmt = try h.sqlite_db.prepare(sql);
        defer stmt.deinit();
        try std.testing.expect(try stmt.step() == .row);
        try std.testing.expect(sqlite.c.sqlite3_get_autocommit(h.sqlite_db.handle) != 0);
        try std.testing.expect(!sqlite.inStatementRead(h.sqlite_db.handle));
        try h.exec("begin");
        try h.exec("insert into t values (1)");
        try h.exec("commit");
        try h.begin();
        try h.exec("insert into t values (1)");
        try h.commit();
        try h.beginImmediate();
        try h.putVector("v", "in", vector);
        try h.commit();
        try h.putVector("v", "own", vector);
        try h.exec("insert into t values (1)");
        while (try stmt.step() == .row) {}
        try expectNothingOpen(h);
    }
    try expectHealthy(h);
}

test "#653: a PRAGMA beside an open write or query" {
    if (!cwal_set.available) return error.SkipZigTest;
    var pair: Pair = undefined;
    try pair.init(.{ .busy_timeout_ms = 1000 });
    defer pair.deinit();
    try pair.other.setBusyTimeout(0);
    const h = &pair.h;
    for ([_][:0]const u8{ "insert into t values (1), (2) returning v", "select v from t union all select 1 union all select 2" }, 0..) |sql, i| {
        for ([_]bool{ false, true }) |pragma_ends_first| {
            var open = try h.sqlite_db.prepare(sql);
            defer open.deinit();
            try std.testing.expect(try open.step() == .row);
            // Beside the query: it keeps main until the last statement ends.
            if (i == 1) try h.exec("insert into t values (3)");
            var stmt = try h.sqlite_db.prepare("pragma main.table_list");
            defer stmt.deinit();
            try std.testing.expect(try stmt.step() == .row);
            try std.testing.expectError(error.Busy, pair.other.exec("insert into t values (9)"));
            for ([_]*sqlite.Statement{ if (pragma_ends_first) &stmt else &open, if (pragma_ends_first) &open else &stmt }) |s| {
                while (try s.step() == .row) {}
            }
            try expectNothingOpen(h);
            try pair.other.exec("insert into t values (4)");
        }
    }
    try std.testing.expectEqual(@as(i64, 4 + 2 + 4), try oneInteger(&pair.other, "select count(*) from t"));
    try expectHealthy(h);
}

test "#653: another handle's commit to a store while a PRAGMA's rows are open" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |read_only| {
        var pair: Pair = undefined;
        try pair.init(.{ .busy_timeout_ms = 1000, .read_only = read_only });
        defer pair.deinit();
        const h = &pair.h;
        for ([_][:0]const u8{ "pragma main.table_list", "pragma main.user_version" }, [_][:0]const u8{ "a1", "b1" }, [_][:0]const u8{ "a2", "b2" }) |sql, first, second| {
            var stmt = try h.sqlite_db.prepare(sql);
            defer stmt.deinit();
            for ([_]bool{ false, true }, [_][:0]const u8{ first, second }) |reset, id| {
                try std.testing.expect(try stmt.step() == .row);
                try pair.other.putVector("v", id, vector);
                // The handle reads every member where the PRAGMA does. As
                // beside a query left open (#679), nothing may start on that
                // older view that could write.
                try std.testing.expect(!try h.hasVector("v", id));
                if (read_only) {
                    try h.begin();
                    try std.testing.expect(!try h.hasVector("v", id));
                    try h.rollback();
                } else {
                    try std.testing.expectError(error.Conflict, h.begin());
                    try std.testing.expectError(error.Conflict, h.beginImmediate());
                    try std.testing.expectError(error.Conflict, h.exec("savepoint s"));
                    try std.testing.expectError(error.Conflict, h.putVector("v", "own", vector));
                    try std.testing.expectError(error.Conflict, h.exec("insert into t values (1)"));
                    try std.testing.expectError(error.Conflict, h.backupTo(try pair.d.path("b.zova"), .{}));
                    try std.testing.expect(sqlite.c.sqlite3_get_autocommit(h.sqlite_db.handle) != 0);
                    try std.testing.expect(!try h.hasVector("v", id));
                }
                if (reset) try stmt.reset() else while (try stmt.step() == .row) {}
                try expectNothingOpen(h);
                try std.testing.expect(try h.hasVector("v", id));
                if (!read_only) try h.putVector("v", "own", vector);
                try stmt.reset();
            }
        }
        // A PRAGMA with no read of its own holds no store.
        if (read_only) continue;
        var list = try h.sqlite_db.prepare("pragma database_list");
        defer list.deinit();
        try std.testing.expect(try list.step() == .row);
        try pair.other.putVector("v", "c", vector);
        try std.testing.expect(try h.hasVector("v", "c"));
        try h.putVector("v", "own", vector);
    }
}

/// Another commit lands while the read's members are pinned.
fn bumpSequence(name: []const u8) void {
    if (!std.mem.startsWith(u8, name, "pin-m")) return;
    _ = @atomicRmw(u64, &bumped.?.snap.?.seq, .Add, 2, .seq_cst);
}
var bumped: ?*cwal.Conn = null;

test "#653: a PRAGMA that fails, is busy or has no row leaves nothing open" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |read_only| {
        var pair: Pair = undefined;
        try pair.init(.{ .busy_timeout_ms = 0, .read_only = read_only });
        defer pair.deinit();
        const h = &pair.h;
        for ([_][:0]const u8{ "pragma table_info(missing)", "pragma main.foreign_key_check", "pragma index_info(missing)" }) |sql| {
            var stmt = try h.sqlite_db.prepare(sql);
            defer stmt.deinit();
            try std.testing.expect(try stmt.step() == .done);
            try expectNothingOpen(h);
        }

        // Busy before the statement runs.
        {
            var stmt = try h.sqlite_db.prepare("pragma main.user_version");
            defer stmt.deinit();
            bumped = h.cwal_conn.?;
            cwal.test_delay.point_hook = bumpSequence;
            defer cwal.test_delay.point_hook = null;
            const wait_ms = bumped.?.wait_ms;
            bumped.?.wait_ms = 0;
            const busy = stmt.step();
            bumped.?.wait_ms = wait_ms;
            cwal.test_delay.point_hook = null;
            try std.testing.expectError(error.Busy, busy);
            try expectNothingOpen(h);
            try std.testing.expect(try stmt.step() == .row);
            try std.testing.expectEqual(@as(i64, 3), stmt.columnInt64(0));
        }

        // Every read of a file fails once: in the begin, and in the
        // statement's own first step.
        var failed: [2]usize = @splat(0);
        for ([_][:0]const u8{ "pragma main.user_version", "pragma main.foreign_key_check", "pragma main.table_list" }) |sql| {
            for ([_][:0]const u8{ "read-wal", "read-db" }) |tag| {
                var at: usize = 1;
                while (true) : (at += 1) {
                    // New commits, so that the handle's cached pages are stale.
                    try pair.other.exec("insert into t values ('w')");
                    try pair.other.putVector("v", "k", vector);
                    var stmt = try h.sqlite_db.prepare(sql);
                    defer stmt.deinit();
                    var buffer: [24]u8 = undefined;
                    cwal.fault.fail_seen = 0;
                    setFault(tag, try std.fmt.bufPrintSentinel(&buffer, "{d}", .{at}, 0));
                    const ended = while (true) {
                        const step = stmt.step() catch |err| break @as(anyerror!void, err);
                        if (step == .done) break {};
                    };
                    const seen = cwal.fault.fail_seen;
                    setFault("", "");
                    if (ended) |_| {} else |_| failed[@intFromBool(at > 1)] += 1;
                    try expectNothingOpen(h);
                    if (seen < at) {
                        try ended;
                        break;
                    }
                    stmt.reset() catch {};
                    _ = try stmt.step();
                    try stmt.reset();
                    try expectNothingOpen(h);
                }
            }
        }
        std.debug.print("#653 failed reads: {d} at the begin, {d} later\n", .{ failed[0], failed[1] });
        try std.testing.expect(failed[0] != 0 and failed[1] != 0);
        if (!read_only) try h.putVector("v", "own", vector);
        try expectIntact(h);
    }
}

/// Interrupts the handle in `context` as its next `commit` starts.
fn interruptCommit(_: c_uint, context: ?*anyopaque, _: ?*anyopaque, sql: ?*anyopaque) callconv(.c) c_int {
    const text: [*:0]const u8 = @ptrCast(sql.?);
    if (std.mem.eql(u8, std.mem.span(text), "commit")) sqlite.c.sqlite3_interrupt(@ptrCast(@alignCast(context.?)));
    return 0;
}

test "#653: an interrupt at a PRAGMA's first row leaves nothing open" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |read_only| {
        var pair: Pair = undefined;
        try pair.init(.{ .busy_timeout_ms = 0, .read_only = read_only });
        defer pair.deinit();
        const h = &pair.h;
        // The PRAGMA ends by a reset, or by the step that the interrupt stops.
        for ([_]bool{ false, true }) |steps| for ([_][:0]const u8{ "pragma main.user_version", "pragma main.table_list" }) |sql| {
            var stmt = try h.sqlite_db.prepare(sql);
            defer stmt.deinit();
            _ = sqlite.c.sqlite3_trace_v2(h.sqlite_db.handle, sqlite.c.SQLITE_TRACE_STMT, interruptCommit, h.sqlite_db.handle);
            const first = stmt.step();
            _ = sqlite.c.sqlite3_trace_v2(h.sqlite_db.handle, 0, null, null);
            try std.testing.expectEqual(sqlite.Step.row, try first);
            if (steps) try std.testing.expectError(error.Interrupt, stmt.step()) else try stmt.reset();
            try expectNothingOpen(h);
            try h.exec("begin; commit");
            // The interrupt is over, too.
            try std.testing.expect(try stmt.step() == .row);
            try stmt.reset();
            try expectNothingOpen(h);
        };
        if (!read_only) try h.putVector("v", "own", vector);
        try expectIntact(h);
    }
}

test "#653: a PRAGMA that sets a value is a write as before" {
    if (!cwal_set.available) return error.SkipZigTest;
    var pair: Pair = undefined;
    try pair.init(.{ .busy_timeout_ms = 1000 });
    defer pair.deinit();
    for ([_][:0]const u8{ "pragma user_version = 5", "pragma main.user_version(6)" }, [_]i64{ 5, 6 }) |sql, value| {
        try pair.h.exec(sql);
        try expectNothingOpen(&pair.h);
        try std.testing.expectEqual(value, try oneInteger(&pair.other, "pragma user_version"));
    }
    try pair.h.begin();
    try pair.h.exec("pragma user_version = 7");
    try std.testing.expectEqual(@as(i64, 7), try oneInteger(&pair.h, "pragma user_version"));
    try pair.h.rollback();
    try std.testing.expectEqual(@as(i64, 6), try oneInteger(&pair.h, "pragma user_version"));
}
