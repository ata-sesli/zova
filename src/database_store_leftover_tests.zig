//! What a dead process leaves beside a store file: a WAL without a frame
//! (#886), and the record of the database that has the store, `-cwal-own`
//! (#894), also when a power loss took that record (#917). Built with CWAL's test hooks (build.zig: test-cwal-membership).

const std = @import("std");
const zova = @import("zova.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal_child = if (cwal_set.available) @import("cwal/child.zig") else struct {};
const membership = @import("database_cwal_membership_tests.zig");
const Database = zova.Database;
const testing = std.testing;
const Dir = membership.Dir;

fn open(main: [:0]const u8) !Database {
    return Database.openWithOptions(main, .{ .busy_timeout_ms = 300 });
}

fn count(db: *Database, sql: [:0]const u8) !i64 {
    var stmt = try db.sqlite_db.prepare(sql);
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

fn setMutation(name: []const u8) void {
    cwal.fault.mutate = name;
}

/// The bytes of `<path><suffix>`; none if there is no such file.
fn read(d: *Dir, path: []const u8, suffix: []const u8) ![]const u8 {
    const a = d.arena.allocator();
    const name = try std.fmt.allocPrint(a, "{s}{s}", .{ path, suffix });
    return std.Io.Dir.cwd().readFileAlloc(testing.io, name, a, .limited(1 << 24)) catch |err| if (err == error.FileNotFound) "" else err;
}

fn write(d: *Dir, path: []const u8, suffix: []const u8, bytes: []const u8) !void {
    const name = try std.fmt.allocPrint(d.arena.allocator(), "{s}{s}", .{ path, suffix });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = name, .data = bytes });
}

// ---------------------------------------------------------------------------
// A commit to one store died before or after its first frame (#886)
// ---------------------------------------------------------------------------

/// The first half of a WAL header.
const header = "\x37\x7f\x06\x82\x00\x2d\xe2\x18\x00\x00\x10\x00\x00\x00\x00\x00";

/// Who meets the dead commit first.
const Finder = enum {
    /// A handle that had the store open before the commit.
    live,
    /// One that opens beside such a handle.
    beside,
    /// One that opens the set alone.
    alone,
};

/// A transaction that reads main and writes the store alone.
fn storeInsert(main: [:0]const u8) !void {
    var db = try open(main);
    defer db.deinit();
    try db.begin();
    _ = try count(&db, "select count(*) from main.sqlite_schema");
    try db.exec("insert into vector_store.x values (2)");
    try db.commit();
}

/// A process dies at the `at`th step of a commit to the store, whose WAL was
/// empty. The next write is to `next`: one to main meets the dead commit
/// through the member it read. Whether the commit ended before that.
fn deadInsert(at: u64, header_bytes: usize, finder: Finder, next: enum { main, store }) !bool {
    errdefer std.debug.print("#886 step {d}, {d} bytes of the header, {t}, then {t}\n", .{ at, header_bytes, finder, next });
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    const store = try d.path("store.zova");
    try membership.createSet(main, store);
    {
        var db = try open(main);
        defer db.deinit();
        try db.exec("create table vector_store.x(a); insert into vector_store.x values (1)");
    }
    try testing.expectEqual(0, (try read(&d, store, "-wal")).len);

    var keeper: ?Database = if (finder == .alone) null else try open(main);
    defer if (keeper) |*db| db.deinit();
    if (keeper) |*db| try testing.expectEqual(1, try count(db, "select count(*) from vector_store.x"));

    var buffer: [24]u8 = undefined;
    var child = try cwal_child.spawn(storeInsert, .{main}, .{ .env = &.{
        .{ "CWAL_CRASH_TAG", "write-wal,sync,phase-two" },
        .{ "CWAL_CRASH_AT", try std.fmt.bufPrint(&buffer, "{d}", .{at}) },
        .{ "CWAL_MUTATE", cwal.fault.mutate },
    } });
    const outcome = try cwal_child.outcome(&child);
    try testing.expect(outcome != .failed);
    if (header_bytes > 0) {
        try testing.expectEqual(0, (try read(&d, store, "-wal")).len);
        try write(&d, store, "-wal", header[0..header_bytes]);
    }

    var own: ?Database = if (finder == .live) null else try open(main);
    defer if (own) |*db| db.deinit();
    const db = if (own) |*opened| opened else &keeper.?;
    if (next == .main) try db.exec("create table main.first(a)");
    const rows = try count(db, "select count(*) from vector_store.x");
    // It is there or not; nobody was told, unless the process ended.
    try testing.expect(rows == 2 or rows == 1 and outcome == .killed);
    try db.exec("insert into vector_store.x values (3)");
    try db.exec("begin; insert into vector_store.x values (4); create table main.after(a); commit");
    if (keeper) |*first| try testing.expectEqual(rows + 2, try count(first, "select count(*) from vector_store.x"));
    try membership.expectHealthy(db);
    return outcome == .finished;
}

test "#886 a commit to one store that dies at any step, the store's WAL empty before: the set goes on" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Finder{ .live, .beside, .alone }) |finder| {
        inline for (.{ .main, .store }) |next| {
            try testing.expect(!try deadInsert(1, 16, finder, next));
            var at: u64 = 1;
            while (!try deadInsert(at, 0, finder, next)) at += 1;
            // Before the header, before the frames and before the last step.
            try testing.expect(at > 3 and at < 40);
        }
    }
}

test "#886 mutation unwritten-wal-refused is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    setMutation("unwritten-wal-refused");
    defer setMutation("");
    if (deadInsert(1, 0, .live, .main)) |_| return error.MutationNotCaught else |_| {}
}

/// The dead commit left frames, and the WAL cannot be opened when they are to
/// be cut off.
fn unopenedWal() !void {
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    const store = try d.path("store.zova");
    try membership.createSet(main, store);
    {
        var db = try open(main);
        defer db.deinit();
        try db.exec("create table vector_store.x(a); insert into vector_store.x values (1)");
    }
    var db = try open(main);
    defer db.deinit();
    try testing.expectEqual(1, try count(&db, "select count(*) from vector_store.x"));
    var child = try cwal_child.spawn(storeInsert, .{main}, .{ .env = &.{ .{ "CWAL_KILL", "sync-m1" }, .{ "CWAL_MUTATE", cwal.fault.mutate } } });
    try testing.expectEqual(.killed, try cwal_child.outcome(&child));
    const left = try read(&d, store, "-wal");
    try testing.expect(left.len > 32);
    {
        cwal.fault.fail_seen = 0;
        cwal.fault.fail_at = 1;
        cwal.fault.fail_sticky = true;
        cwal.fault.fail_tag = "rollback-open-wal";
        defer {
            cwal.fault.fail_tag = null;
            cwal.fault.fail_sticky = false;
        }
        for (0..2) |_| {
            if (db.exec("create table main.first(a)")) |_| return error.NotRefused else |_| {}
        }
        try testing.expect(cwal.fault.fail_seen >= 2);
    }
    try testing.expect(std.mem.eql(u8, left, try read(&d, store, "-wal")));
    try db.exec("create table main.first(a)");
    try db.exec("insert into vector_store.x values (3)");
    try testing.expectEqual(2, try count(&db, "select count(*) from vector_store.x"));
    try membership.expectHealthy(&db);
}

test "#886 recovery cannot open the store's WAL: an error that changes nothing, and the next write recovers" {
    if (!cwal_set.available) return error.SkipZigTest;
    try unopenedWal();
}

test "#886 mutation unopened-wal-missing is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    setMutation("unopened-wal-missing");
    defer setMutation("");
    if (unopenedWal()) |_| return error.MutationNotCaught else |_| {}
}

// ---------------------------------------------------------------------------
// A store's record (#894)
// ---------------------------------------------------------------------------

/// The last component of the path in the first record of `text`, null if it
/// does not begin with a whole record.
fn recorded(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    if (!std.mem.eql(u8, lines.first(), "cwal-2")) return null;
    const path = lines.next() orelse return null;
    const id = lines.next() orelse return null;
    // The newline after it.
    if (lines.next() == null) return null;
    const colon = std.mem.indexOfScalar(u8, id, ':') orelse return null;
    _ = std.fmt.parseUnsigned(u64, id[0..colon], 10) catch return null;
    _ = std.fmt.parseUnsigned(u64, id[colon + 1 ..], 10) catch return null;
    return std.fs.path.basename(path);
}

/// `first` binds the store and dies, its key left in its main; its record is
/// longer than, as long as, or shorter than the one of `second`, which binds
/// the store next.
const Taking = struct {
    d: Dir,
    first: [:0]const u8,
    second: [:0]const u8,
    store: [:0]const u8,

    const names = [_][2][]const u8{
        .{ "a.zova", "b.zova" },
        .{ "a.zova", "b-with-a-longer-name.zova" },
        .{ "aa.zova", "b.zova" },
        // The rest of the first record still has its last line.
        .{ "a-with-a-name-that-is-longer-by-more-than-one-line.zova", "b.zova" },
    };

    fn init(pair: [2][]const u8) !Taking {
        var d = Dir.init();
        errdefer d.deinit();
        const t: Taking = .{ .first = try d.path(pair[0]), .second = try d.path(pair[1]), .store = try d.path("store.zova"), .d = d };
        for ([_][:0]const u8{ t.first, t.second }) |path| {
            var db = try Database.create(path);
            db.deinit();
        }
        try zova.createVectorStore(t.store);
        try testing.expectEqual(.killed, try bindIn(t.first, t.store, &.{.{ "CWAL_KILL", "bind-pending" }}));
        return t;
    }

    fn deinit(t: *Taking) void {
        t.d.deinit();
    }

    fn record(t: *Taking) ![]const u8 {
        return read(&t.d, t.store, "-cwal-own");
    }

    fn expectRecord(t: *Taking, main: []const u8) !void {
        try testing.expectEqualStrings(std.fs.path.basename(main), recorded(try t.record()) orelse return error.NoRecord);
    }

    /// The first database opens without the store, and the second has it, or
    /// can bind it.
    fn goesOn(t: *Taking) !void {
        const before = try t.record();
        const taken = std.mem.eql(u8, recorded(before) orelse "", std.fs.path.basename(t.second));
        for (0..2) |_| {
            var db = try open(t.first);
            defer db.deinit();
            try testing.expectError(error.BoundStoreNotFound, db.storeView(.vector, "img"));
        }
        // Another database's record stays as it is.
        if (taken) try testing.expectEqualStrings(before, try t.record());
        {
            var db = try open(t.second);
            defer db.deinit();
            if (db.storeView(.vector, "img")) |_| {} else |_| try db.bindNamedStore(.vector, "img", t.store);
            try (try (try db.storeView(.vector, "img")).vectors()).createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        }
        const last = try t.record();
        try t.expectRecord(t.second);
        try testing.expectEqual(@as(usize, 3), std.mem.count(u8, last, "\n"));
        {
            var db = try open(t.first);
            defer db.deinit();
            try testing.expectError(error.BoundStoreNotFound, db.storeView(.vector, "img"));
        }
        try testing.expectEqualStrings(last, try t.record());
        var db = try open(t.second);
        defer db.deinit();
        try testing.expect(try (try (try db.storeView(.vector, "img")).vectors()).hasVectorCollection("v"));
    }
};

fn bindStore(main: [:0]const u8, store: [:0]const u8) !void {
    var db = try open(main);
    defer db.deinit();
    try db.bindNamedStore(.vector, "img", store);
}

fn bindIn(main: [:0]const u8, store: [:0]const u8, env: []const [2][]const u8) !cwal_child.Outcome {
    var child = try cwal_child.spawn(bindStore, .{ main, store }, .{ .env = env });
    return cwal_child.outcome(&child);
}

/// The second database's bind dies as it writes the store's record: before
/// that, after the bytes, and after the end of a longer record is cut off.
/// (An open writes main's record first.)
fn killedRecord(pair: [2][]const u8) !void {
    for ([_][]const u8{ "owner-write:2", "owner-written:2", "owner-cut" }, 0..) |point, step| {
        errdefer std.debug.print("#894 {s}, then {s}, killed at {s}\n", .{ pair[0], pair[1], point });
        if (step == 2 and pair[0].len <= pair[1].len) continue;
        var t = try Taking.init(pair);
        defer t.deinit();
        try t.expectRecord(t.first);
        try testing.expectEqual(.killed, try bindIn(t.second, t.store, &.{ .{ "CWAL_KILL", point }, .{ "CWAL_MUTATE", cwal.fault.mutate } }));
        try t.expectRecord(if (step == 0) t.first else t.second);
        try t.goesOn();
    }
}

test "#894 a store's record is written over a longer, equal or shorter one: a kill at each step leaves one of the two" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (Taking.names) |pair| try killedRecord(pair);
}

test "#894 a store's record: a power loss at each step, both databases open" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (Taking.names) |pair| for ([_][]const u8{ "owner-written:2", "owner-cut", "bind-recorded", "bind-pending" }) |point| for (1..5) |seed| {
        if (std.mem.eql(u8, point, "owner-cut") and pair[0].len <= pair[1].len) continue;
        errdefer std.debug.print("#894 {s}, then {s}, power loss at {s}, seed {d}\n", .{ pair[0], pair[1], point, seed });
        var t = try Taking.init(pair);
        defer t.deinit();
        var buffer: [24]u8 = undefined;
        try testing.expectEqual(.killed, try bindIn(t.second, t.store, &.{
            .{ "CWAL_KILL", point },
            .{ "CWAL_POWERLOSS", "1" },
            .{ "CWAL_SEED", try std.fmt.bufPrint(&buffer, "{d}", .{seed}) },
        }));
        // Synced once the bind goes on.
        if (std.mem.startsWith(u8, point, "bind")) try t.expectRecord(t.second);
        try t.goesOn();
    };
}

test "#894 a store's record: each step fails, the bind reports it and can be repeated" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (Taking.names) |pair| for ([_][]const u8{ "own-file-write", "own-file-sync", "own-file-truncate" }) |tag| for (1..4) |at| {
        errdefer std.debug.print("#894 {s}, then {s}, {s} {d} fails\n", .{ pair[0], pair[1], tag, at });
        var t = try Taking.init(pair);
        defer t.deinit();
        {
            var db = try open(t.second);
            defer db.deinit();
            cwal.fault.fail_seen = 0;
            cwal.fault.fail_at = at;
            cwal.fault.fail_tag = tag;
            defer cwal.fault.fail_tag = null;
            const bound = if (db.bindNamedStore(.vector, "img", t.store)) |_| true else |_| false;
            try testing.expectEqual(cwal.fault.fail_seen < at, bound);
            const longer = pair[0].len > pair[1].len;
            if (at == 1) try testing.expectEqual(std.mem.eql(u8, tag, "own-file-truncate") and !longer, bound);
            if (recorded(try t.record()) == null) return error.NoRecord;
        }
        try t.goesOn();
    };
}

test "#894 mutations owner-cut-first and owner-last-record are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer setMutation("");
    for ([_][]const u8{ "owner-cut-first", "owner-last-record" }) |mutation| {
        setMutation(mutation);
        if (killedRecord(Taking.names[3])) |_| {
            std.debug.print("{s} not caught\n", .{mutation});
            return error.MutationNotCaught;
        } else |_| {}
    }
}

/// How the store's record is as the open begins that recovery refuses.
const Unrecorded = enum {
    /// There is none.
    none,
    /// It names the database by the path it had before it was moved.
    moved,
    /// There is none, and a dead bind's key lists the store.
    key,
};

/// Recovery refuses the set because of another store. The record of `store`
/// stays as it was.
fn refusedOpen(how: Unrecorded) !void {
    errdefer std.debug.print("#894 refused open, {t}\n", .{how});
    var d = Dir.init();
    defer d.deinit();
    var main = try d.path("main.zova");
    const damaged = try d.path("damaged.zova");
    const store = try d.path("store.zova");
    {
        var db = try Database.create(main);
        db.deinit();
    }
    try zova.createObjectStore(damaged);
    try zova.createVectorStore(store);
    {
        var db = try open(main);
        defer db.deinit();
        try db.bindObjectStore(damaged);
        if (how != .key) try db.bindNamedStore(.vector, "img", store);
        try db.exec("begin; create table object_store.x(a); create table main.x(a); commit");
    }
    if (how == .key) try testing.expectEqual(.killed, try bindIn(main, store, &.{.{ "CWAL_KILL", "bind-pending" }}));
    if (how == .moved) {
        const moved = try d.path("moved.zova");
        for ([_][]const u8{ "", "-wal", "-shm", "-cwal-own", "-cwal-mgate", "-cwal-gate", "-cwal-alive", "-cwal-lock", "-cwal-snap" }) |suffix| {
            const a = d.arena.allocator();
            std.Io.Dir.cwd().rename(try std.fmt.allocPrint(a, "{s}{s}", .{ main, suffix }), .cwd(), try std.fmt.allocPrint(a, "{s}{s}", .{ moved, suffix }), testing.io) catch |err| if (err != error.FileNotFound) return err;
        }
        main = moved;
    } else try write(&d, store, "-cwal-own", "");
    // As a store that lost its WAL before its first commit was copied.
    try @import("zova_test_support.zig").testingNextFileTime();
    {
        var db = try @import("sqlite.zig").Database.openWithFlags(damaged, .read_write);
        defer db.deinit();
        try db.exec("update _zova_cwal_marker set txn = 0 where k = 0");
    }
    const before = try read(&d, store, "-cwal-own");
    for (0..2) |_| {
        cwal_child.setHooks(&.{.{ "CWAL_MUTATE", if (std.mem.eql(u8, cwal.fault.mutate, "")) "changed-unseen,live-unseen" else "changed-unseen,live-unseen,unrecorded-store-claimed" }});
        defer cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "" }});
        if (open(main)) |opened| {
            var db = opened;
            db.deinit();
            return error.NotRefused;
        } else |err| if (err != error.CommitSetNeedsRepair) return err;
        try testing.expectEqualStrings(before, try read(&d, store, "-cwal-own"));
    }
}

test "#894 an open that recovery refuses leaves the record of every store as it was" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Unrecorded{ .none, .moved, .key }) |how| try refusedOpen(how);
}

test "#894 mutation unrecorded-store-claimed: a refused open leaves its record" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Unrecorded{ .none, .moved, .key }) |how| {
        setMutation("unrecorded-store-claimed");
        defer setMutation("");
        try testing.expectError(error.TestExpectedEqual, refusedOpen(how));
    }
}

/// An open that holds the set alone is about to recover it, and its store has
/// no record. What another open does then.
const Beside = struct {
    var other: [:0]const u8 = undefined;
    var same: bool = undefined;
    var thread: ?std.Thread = null;
    var result: ?anyerror = null;

    fn opens() void {
        result = if (Database.openWithOptions(other, .{ .busy_timeout_ms = 50 })) |opened| blk: {
            var db = opened;
            db.deinit();
            break :blk null;
        } else |err| err;
    }

    fn onPoint(name: []const u8) void {
        // The open holds the store, whose record is still to be written.
        if (!std.mem.eql(u8, name, "recover-begin")) return;
        cwal.test_delay.point_hook = null;
        if (!same) return opens();
        thread = std.Thread.spawn(.{}, opens, .{}) catch @panic("no thread");
        // Longer than its busy timeout.
        cwal.os.sleepUs(400 * std.time.us_per_ms);
    }

    fn run(same_database: bool) !?anyerror {
        var d = Dir.init();
        defer d.deinit();
        const main = try d.path("main.zova");
        const store = try d.path("store.zova");
        try membership.createSet(main, store);
        const copy = try d.path("copy.zova");
        try write(&d, copy, "", try read(&d, main, ""));
        try write(&d, store, "-cwal-own", "");
        other = if (same_database) main else copy;
        same = same_database;
        thread = null;
        result = error.NotReached;
        cwal.test_delay.point_hook = onPoint;
        defer cwal.test_delay.point_hook = null;
        {
            var db = try open(main);
            defer db.deinit();
            if (thread) |t| t.join();
        }
        try testing.expectEqualStrings("main.zova", recorded(try read(&d, store, "-cwal-own")) orelse return error.NoRecord);
        return result;
    }
};

test "#894 an open recovers a store without a record: another database gets Busy, and the same one waits" {
    if (!cwal_set.available) return error.SkipZigTest;
    if (try Beside.run(false)) |err| try testing.expectEqual(error.Busy, err) else return error.NotRefused;
    if (try Beside.run(true)) |err| return err;
}

test "#894 mutation own-recovery-busy: an open of the same database fails" {
    if (!cwal_set.available) return error.SkipZigTest;
    setMutation("own-recovery-busy");
    defer setMutation("");
    if (try Beside.run(true)) |err| try testing.expectEqual(error.Busy, err) else return error.MutationNotCaught;
}

// ---------------------------------------------------------------------------
// A store whose record is lost (#917)
// ---------------------------------------------------------------------------

/// How the first database still names the store that the second one took.
const Named = enum {
    /// Its unbind is committed, but its database file has the row.
    unbound,
    /// Its bind died and left the key.
    key,
    /// It lists the store: it was away while the second one bound it.
    listed,
};

fn unbindStore(main: [:0]const u8) !void {
    var db = try open(main);
    defer db.deinit();
    try db.unbindNamedStore(.vector, "img");
}

/// Bind the store and write to both files. `CWAL_KILL` ends it at a step of
/// the bind, or once the write is acknowledged.
fn bindAndWrite(main: [:0]const u8, store: [:0]const u8) !void {
    var db = try open(main);
    defer db.deinit();
    try db.bindNamedStore(.vector, "img", store);
    try (try (try db.storeView(.vector, "img")).vectors()).createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    try db.exec("insert into main.x values (2)");
    cwal.test_delay.hit("second-written");
}

/// The first database names the store as `named` says. The second one binds it
/// and dies at `at`, and then the store's record is `left`. Each opens, twice:
/// the second one with all it was told is saved, the first one without the
/// store, or not at all if it lists it.
fn lostRecord(named: Named, at: []const u8, left: []const u8, second_first: bool) !void {
    errdefer std.debug.print("#917 {t}, second dies at {s}, record of {d} bytes, second opens first {}\n", .{ named, at, left.len, second_first });
    var d = Dir.init();
    defer d.deinit();
    const first = try d.path("first.zova");
    const second = try d.path("second.zova");
    const store = try d.path("store.zova");
    for ([_][:0]const u8{ first, second }) |path| {
        var db = try Database.create(path);
        defer db.deinit();
        try db.exec("create table main.x(a); insert into main.x values (1)");
    }
    try zova.createVectorStore(store);
    if (named != .key) try bindStore(first, store);
    var child = switch (named) {
        .unbound => try cwal_child.spawn(unbindStore, .{first}, .{ .env = &.{.{ "CWAL_KILL", "unbind-committed" }} }),
        .key => try cwal_child.spawn(bindStore, .{ first, store }, .{ .env = &.{.{ "CWAL_KILL", "bind-pending" }} }),
        .listed => null,
    };
    if (child) |*c| try testing.expectEqual(.killed, try cwal_child.outcome(c));
    const cwd = std.Io.Dir.cwd();
    const away = try d.path("away.zova");
    if (named == .listed) try cwd.rename(first, cwd, away, testing.io);
    var taking = try cwal_child.spawn(bindAndWrite, .{ second, store }, .{ .env = &.{.{ "CWAL_KILL", at }} });
    try testing.expectEqual(.killed, try cwal_child.outcome(&taking));
    if (named == .listed) try cwd.rename(away, cwd, first, testing.io);
    try write(&d, store, "-cwal-own", left);

    const written = std.mem.eql(u8, at, "second-written");
    for (0..4) |turn| {
        if (second_first == (turn % 2 == 0)) {
            var db = try open(second);
            defer db.deinit();
            try testing.expectEqual(@as(i64, if (written) 2 else 1), try count(&db, "select count(*) from main.x"));
            if (db.storeView(.vector, "img")) |view| {
                try testing.expectEqual(written, try (try view.vectors()).hasVectorCollection("v"));
            } else |err| {
                try testing.expectEqual(error.BoundStoreNotFound, err);
                try testing.expect(!written and !std.mem.eql(u8, at, "bind-committed"));
            }
            try membership.expectHealthy(&db);
        } else if (named == .listed) {
            try testing.expectError(error.MemberOwned, open(first));
        } else {
            var db = try open(first);
            defer db.deinit();
            try testing.expectEqual(1, try count(&db, "select count(*) from main.x"));
            try testing.expectError(error.BoundStoreNotFound, db.storeView(.vector, "img"));
            try membership.expectHealthy(&db);
        }
    }
    // The second database goes on with the store, or can bind it again.
    var db = try open(second);
    defer db.deinit();
    if (db.storeView(.vector, "img")) |_| {} else |_| try db.bindNamedStore(.vector, "img", store);
    try (try (try db.storeView(.vector, "img")).vectors()).createVectorCollection("after", .{ .dimensions = 2, .metric = .l2 });
}

test "#917 a store without a record, which another database bound since, stays that database's" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Named{ .unbound, .key, .listed }) |named| for ([_][]const u8{ "bind-attached", "bind-committed", "second-written" }) |at| {
        // If a database lists a store and another one's bind of it died,
        // nothing without the record shows whose it is.
        if (named == .listed and std.mem.eql(u8, at, "bind-attached")) continue;
        for ([_][]const u8{ "", "cwal-2\n/tmp/fir", "\x00\x00\x00\x00\x00\x00\x00\x00" }, 0..) |left, i| for ([_]bool{ false, true }) |second_first| {
            if (i > 0 and !std.mem.eql(u8, at, "second-written")) continue;
            try lostRecord(named, at, left, second_first);
        };
    };
}

/// A power loss during a checkpoint left the page with the store's binding
/// damaged, and the store without a record. The database that has the store
/// does not take it for another one's: `in_wal`, the WAL still has the page and
/// the set opens; otherwise the open says that the file is damaged, changes
/// nothing, and the set opens once the file is whole again.
fn damagedBinding(in_wal: bool) !void {
    errdefer std.debug.print("#917 the binding's page is damaged, in the WAL {}\n", .{in_wal});
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    const store = try d.path("store.zova");
    {
        var db = try Database.create(main);
        defer db.deinit();
    }
    try zova.createVectorStore(store);
    const root: usize = blk: {
        var db = try @import("sqlite.zig").Database.openWithFlags(store, .read_only);
        defer db.deinit();
        var stmt = try db.prepare("select rootpage from sqlite_schema where name = '_zova_meta'");
        defer stmt.deinit();
        try testing.expect(try stmt.step() == .row);
        break :blk @intCast(stmt.columnInt64(0));
    };
    // The activation writes the binding, and nothing checkpoints it.
    if (in_wal) try testing.expectEqual(.killed, try bindIn(main, store, &.{.{ "CWAL_KILL", "bind-committed" }})) else try bindStore(main, store);
    const whole = try read(&d, store, "");
    const page_size = std.mem.readInt(u16, whole[16..18], .big);
    const torn = try d.arena.allocator().dupe(u8, whole);
    @memset(torn[(root - 1) * page_size ..][0..page_size], 0xff);
    try write(&d, store, "", torn);
    try write(&d, store, "-cwal-own", "");
    if (!in_wal) {
        cwal_child.setHooks(&.{.{ "CWAL_MUTATE", if (cwal.fault.mutate.len == 0) "changed-unseen,live-unseen" else "changed-unseen,live-unseen,unread-binding-refused" }});
        defer cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "" }});
        for (0..2) |_| try testing.expectError(error.Corrupt, open(main));
        try testing.expect(std.mem.eql(u8, torn, try read(&d, store, "")));
        try write(&d, store, "", whole);
    }
    cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "changed-unseen,live-unseen" }});
    defer cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "" }});
    for (0..2) |_| {
        var db = try open(main);
        defer db.deinit();
        _ = try db.storeView(.vector, "img");
        try membership.expectHealthy(&db);
    }
    try testing.expectEqualStrings("main.zova", recorded(try read(&d, store, "-cwal-own")) orelse return error.NoRecord);
}

/// The store loses its record while a handle has the set open, so that a
/// second one recovers nothing. It opens the store by its binding; `replaced`:
/// the file there is one that another database bound, which it leaves alone.
fn lostBeside(replaced: bool) !void {
    errdefer std.debug.print("#917 beside an open handle, {s}\n", .{if (replaced) "another store" else "the same store"});
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    const store = try d.path("store.zova");
    const other = try d.path("other.zova");
    for ([_][:0]const u8{ main, other }, [_][:0]const u8{ store, try d.path("second.zova") }) |path, own| {
        var db = try Database.create(path);
        defer db.deinit();
        try zova.createVectorStore(own);
        try bindStore(path, own);
    }
    var first = try open(main);
    defer first.deinit();
    try d.tmp.dir.deleteFile(testing.io, "store.zova-cwal-own");
    if (replaced) {
        for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
            const name = try std.fmt.allocPrint(d.arena.allocator(), "store.zova{s}", .{suffix});
            d.tmp.dir.deleteFile(testing.io, name) catch |err| if (err != error.FileNotFound) return err;
        }
        try write(&d, store, "", try read(&d, try d.path("second.zova"), ""));
        const before = try read(&d, store, "");
        for ([_]bool{ true, false }) |read_only| {
            try expectNamed(error.MemberOwned, Database.openWithOptions(main, .{ .read_only = read_only }), &.{ "store.zova", "zova salvage" });
        }
        try testing.expectEqualSlices(u8, before, try read(&d, store, ""));
        try testing.expectEqual(null, recorded(try read(&d, store, "-cwal-own")));
        return;
    }
    for ([_]bool{ true, false }) |read_only| {
        var db = try Database.openWithOptions(main, .{ .read_only = read_only });
        defer db.deinit();
        _ = try db.storeView(.vector, "img");
        try membership.expectHealthy(&db);
        try testing.expectEqualStrings("main.zova", recorded(try read(&d, store, "-cwal-own")) orelse return error.NoRecord);
    }
}

test "#917 a store that loses its record while the set is open opens by its binding" {
    // Windows deletes no file that another handle has open; there
    // `RoutedSet.moveOpenStore` makes such a store.
    if (!cwal_set.available or @import("builtin").os.tag == .windows) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replaced| try lostBeside(replaced);
}

test "#917 mutation unnamed-refused is caught" {
    if (!cwal_set.available or @import("builtin").os.tag == .windows) return error.SkipZigTest;
    defer setMutation("");
    setMutation("unnamed-refused");
    try testing.expectError(error.MemberOwned, lostBeside(false));
}

test "#917 a store without a record whose binding cannot be read is not another database's" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ true, false }) |in_wal| try damagedBinding(in_wal);
}

test "#917 mutations unrecorded-row-taken, unrecorded-key-taken and unread-binding-refused are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer setMutation("");
    setMutation("unread-binding-refused");
    try testing.expectError(error.TestUnexpectedError, damagedBinding(false));
    for ([_][]const u8{ "unrecorded-row-taken", "unrecorded-key-taken" }, [_]Named{ .listed, .key }) |mutation, named| {
        setMutation(mutation);
        if (lostRecord(named, "second-written", "", false)) |_| {
            std.debug.print("{s} not caught\n", .{mutation});
            return error.MutationNotCaught;
        } else |_| {}
    }
}

// ---------------------------------------------------------------------------
// Another database bound a store that was moved without its record (#923)
// ---------------------------------------------------------------------------

/// Where the first database's store is after the second one bound it: at the
/// new path, or put back at the old one, there with or without the records.
const After = enum { moved, back, back_with_record, back_without_record, unbound };

/// The first database is refused with `err`, whatever opens it, and the message
/// has each of `parts`.
fn expectNamed(err: anyerror, got: anytype, parts: []const []const u8) !void {
    if (got) |_| return error.NotRefused else |e| try testing.expectEqual(err, e);
    const detail = zova.takeErrorDetail(err) orelse return error.NoDetail;
    errdefer std.debug.print("detail: {s}\n", .{detail});
    for (parts) |part| try testing.expect(std.mem.indexOf(u8, detail, part) != null);
}

fn boundByAnother(after: After) !void {
    errdefer std.debug.print("#923 {t}\n", .{after});
    var d = Dir.init();
    defer d.deinit();
    const first = try d.path("first.zova");
    const second = try d.path("second.zova");
    const old = try d.path("store.zova");
    const new = try d.path("moved.zova");
    for ([_][:0]const u8{ first, second }) |path| {
        var db = try Database.create(path);
        defer db.deinit();
        try db.exec("create table main.x(a); insert into main.x values (1)");
    }
    try zova.createVectorStore(old);
    try bindStore(first, old);
    try d.tmp.dir.rename("store.zova", d.tmp.dir, "moved.zova", testing.io);
    try bindStore(second, new);
    const move = [_]zova.StoreMove{.{ .kind = .vector, .name = "img", .path = new }};
    if (after == .moved) {
        // Twice: a refused call takes nothing from the second database.
        for (0..2) |_| try expectNamed(error.MemberOwned, Database.relocateStores(first, &move, .{}), &.{ "moved.zova", "second.zova", "zova salvage" });
    } else if (after == .unbound) {
        {
            var db = try open(second);
            defer db.deinit();
            try db.unbindNamedStore(.vector, "img");
        }
        // The record and the binding still show that bind.
        try expectNamed(error.MemberOwned, Database.relocateStores(first, &move, .{}), &.{ "moved.zova", "was bound to another database", "second.zova", "zova salvage" });
    } else {
        try d.tmp.dir.rename("moved.zova", d.tmp.dir, "store.zova", testing.io);
        if (after == .back_with_record) try d.tmp.dir.rename("moved.zova-cwal-own", d.tmp.dir, "store.zova-cwal-own", testing.io);
        if (after == .back_without_record) try d.tmp.dir.deleteFile(testing.io, "store.zova-cwal-own");
        const err: anyerror = if (after == .back) error.CommitSetNeedsRepair else error.MemberOwned;
        const parts: []const []const u8 = switch (after) {
            .back => &.{ "store.zova", "was changed or replaced outside Zova", "zova relocate-stores" },
            .back_with_record => &.{ "store.zova", "second.zova", "zova salvage" },
            else => &.{ "store.zova", "zova salvage" },
        };
        for ([_]bool{ true, false, false }) |read_only| try expectNamed(err, Database.openWithOptions(first, .{ .read_only = read_only }), parts);
        // A name that the database does not have stays the reason (#930).
        const never = [_]zova.StoreMove{.{ .kind = .vector, .name = "never", .path = old }};
        try expectNamed(error.BoundStoreNotFound, Database.relocateStores(first, &never, .{}), &.{"never"});
        // The advice leads to the reason.
        const here = [_]zova.StoreMove{.{ .kind = .vector, .name = "img", .path = old }};
        if (after == .back) try expectNamed(error.BoundStoreInvalid, Database.relocateStores(first, &here, .{}), &.{ "store.zova", "img", "before it was last bound", "another database", "zova salvage", "zova drop-lost-stores" });
    }
}

test "#923 the first database says that another one bound its moved store, and which" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(After)) |after| try boundByAnother(after);
}

test "#923 mutations relocated-recorded-early and relocate-other-unnamed are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer setMutation("");
    for ([_][]const u8{ "relocated-recorded-early", "relocate-other-unnamed" }) |mutation| {
        setMutation(mutation);
        if (boundByAnother(.moved)) |_| {
            std.debug.print("{s} not caught\n", .{mutation});
            return error.MutationNotCaught;
        } else |_| {}
    }
}
