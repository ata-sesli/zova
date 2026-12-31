//! A read that failed, on a disk error or for lack of memory, says nothing
//! about what a file holds: recovery must not take the file for one that lacks
//! a commit (#900), nor a prepared transaction it for another store (#890).
//! And a call on a prepared transaction that failed can be repeated on the
//! same handle (#889). A full-text table reads its counters again (#863).
//! Built with CWAL's test hooks (build.zig: test-cwal-membership).

const std = @import("std");
const builtin = @import("builtin");
const zova = @import("zova.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");
const test_child = @import("test_child.zig");
const node_state = @import("cwal/node_state.zig");
const replication = @import("replication.zig");
const standby_tests = @import("replication_standby_tests.zig");
const sqlite = @import("sqlite.zig");
const c = sqlite.c;

const testing = std.testing;
const Database = zova.Database;

// ---- an allocator of SQLite's that fails
var real: c.sqlite3_mem_methods = undefined;
var installed = false;
var mem_on = false;
var mem_seen: usize = 0;
var mem_at: usize = 0;

fn refuse() bool {
    if (!mem_on) return false;
    mem_seen += 1;
    return mem_seen == mem_at;
}

fn xMalloc(n: c_int) callconv(.c) ?*anyopaque {
    return if (refuse()) null else real.xMalloc.?(n);
}

fn xRealloc(p: ?*anyopaque, n: c_int) callconv(.c) ?*anyopaque {
    return if (refuse()) null else real.xRealloc.?(p, n);
}

/// While no connection is open: SQLite takes its allocator when it starts.
pub fn install() !void {
    if (installed) return;
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_shutdown());
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_config(c.SQLITE_CONFIG_GETMALLOC, &real));
    var wrapped = real;
    wrapped.xMalloc = xMalloc;
    wrapped.xRealloc = xRealloc;
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_config(c.SQLITE_CONFIG_MALLOC, &wrapped));
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_config(c.SQLITE_CONFIG_LOOKASIDE, @as(c_int, 0), @as(c_int, 0)));
    installed = true;
}

/// SQLite's allocation number `at` from now on fails, and no other.
pub fn failAllocation(at: usize) void {
    mem_seen = 0;
    mem_at = at;
    mem_on = true;
}

/// Ends that. Returns how many allocations there were.
pub fn endFailure() usize {
    mem_on = false;
    return mem_seen;
}

/// Child: commits a row in main and in the store, and dies with the set open.
fn commitAndDie(main: [:0]const u8) !void {
    var db = try Database.open(main);
    try db.exec("begin; insert into main.t values (1); insert into vector_store.x values (1); commit");
    cwal.fault.crash();
}

fn count(db: *Database, comptime table: []const u8) !i64 {
    var stmt = try db.sqlite_db.prepare("select count(*) from " ++ table);
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

/// Not on Windows, which has no such permissions.
fn setMode(path: [:0]const u8, mode: u16) !void {
    if (builtin.os.tag == .windows) unreachable;
    if (std.c.chmod(path.ptr, mode) != 0) return error.ChmodFailed;
}

fn counts(db: *Database) ![2]i64 {
    return .{ try count(db, "main.t"), try count(db, "vector_store.x") };
}

/// A set as the death of its only handle left it, with one commit in main and
/// in the store.
const Crashed = struct {
    d: membership.Dir,
    main: [:0]const u8,
    store: [:0]const u8,
    files: std.ArrayList(File),

    const File = struct { name: []const u8, bytes: []const u8 };

    fn init(set: *Crashed) !void {
        set.* = .{ .d = .{ .tmp = testing.tmpDir(.{ .iterate = true }), .arena = .init(testing.allocator) }, .main = undefined, .store = undefined, .files = .empty };
        errdefer set.d.deinit();
        set.main = try set.d.path("main.zova");
        set.store = try set.d.path("store.zova");
        try membership.createSet(set.main, set.store);
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.exec("create table t(x); create table vector_store.x(a)");
        }
        var child = try test_child.spawn(commitAndDie, .{set.main}, .{});
        try testing.expectEqual(test_child.Result.killed, try child.wait());
        const arena = set.d.arena.allocator();
        var it = set.d.tmp.dir.iterate();
        while (try it.next(testing.io)) |entry| if (entry.kind == .file)
            try set.files.append(arena, .{ .name = try arena.dupe(u8, entry.name), .bytes = try set.d.tmp.dir.readFileAlloc(testing.io, entry.name, arena, .unlimited) });
    }

    fn deinit(set: *Crashed) void {
        set.d.deinit();
    }

    /// The files as the death left them.
    fn restore(set: *Crashed) !void {
        const dir = set.d.tmp.dir;
        var it = dir.iterate();
        while (try it.next(testing.io)) |entry| if (entry.kind == .file) try dir.deleteFile(testing.io, entry.name);
        for (set.files.items) |file| try dir.writeFile(testing.io, .{ .sub_path = file.name, .data = file.bytes });
    }
};

/// What fails during a call: the operations with these tags, or SQLite's
/// allocations.
pub const Kind = union(enum) { disk: [:0]const u8, memory };

pub fn failAt(kind: Kind, at: usize) void {
    switch (kind) {
        .disk => |tags| {
            cwal.fault.fail_seen = 0;
            cwal.fault.fail_at = at;
            cwal.fault.fail_tag = tags;
        },
        .memory => {
            mem_seen = 0;
            mem_at = at;
            mem_on = true;
        },
    }
}

/// Whether the call reached the operation that was to fail.
pub fn ended(kind: Kind) bool {
    defer {
        cwal.fault.fail_tag = null;
        mem_on = false;
    }
    return switch (kind) {
        .disk => cwal.fault.fail_seen >= cwal.fault.fail_at,
        .memory => mem_seen >= mem_at,
    };
}

const any_read: Kind = .{ .disk = "read-db,read-wal" };

/// Every so many allocations one is made to fail; 1 for all of them, which
/// takes minutes.
const memory_step = 41;

/// Of the operations of the first open after such a death, fail number
/// `part`, `part + parts` and so on, one for each open.
fn sweep(failure: Kind, read_only: bool, part: usize, parts: usize) !void {
    if (!cwal_set.available) return error.SkipZigTest;
    if (failure == .memory) try install();
    var set: Crashed = undefined;
    try set.init();
    defer set.deinit();
    const main = set.main;
    const store = set.store;
    var at: usize = part;
    var lost: usize = 0;
    var failed: usize = 0;
    while (at < 100_000) : (at += parts) {
        try set.restore();
        if (read_only) try setMode(store, 0o444);
        failAt(failure, at);
        const opened = Database.open(main);
        const reached = ended(failure);
        var told: ?anyerror = null;
        if (opened) |handle| {
            var db = handle;
            db.deinit();
        } else |err| told = err;
        failed += @intFromBool(told != null);
        if (read_only) try setMode(store, 0o644);
        if (Database.open(main)) |handle| {
            var db = handle;
            defer db.deinit();
            const has = try counts(&db);
            if (has[0] != 1 or has[1] != 1) {
                std.debug.print("{t} {d}: {any}, then main {d}, store {d}\n", .{ failure, at, told, has[0], has[1] });
                lost += 1;
            }
        } else |err| {
            std.debug.print("{t} {d}: {any}, then {t}\n", .{ failure, at, told, err });
            lost += 1;
        }
        if (!reached) break;
    } else return error.SweepTooLong;
    if (lost != 0) std.debug.print("{t}, read-only {}: up to {d} in steps of {d}, {d} opens failed, {d} bad\n", .{ failure, read_only, at, parts, failed, lost });
    try testing.expectEqual(@as(usize, 0), lost);
}

test "#900 a failed read in recovery loses no commit" {
    try sweep(any_read, false, 1, 1);
}

test "#900 a failed read in recovery loses no commit: a store that may only be read" {
    // Windows has no such permission.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try sweep(any_read, true, 1, 1);
}

/// How another connection comes to hold a store's file for itself.
const Hold = enum {
    /// `locking_mode=exclusive`.
    exclusive,
    /// As the last one that closes, for its checkpoint.
    last_close,

    /// Child: hold the store at `store` for `ms`, and say so.
    fn run(how: Hold, store: [:0]const u8, ms: u32) !void {
        cwal_set.ensureRegistered();
        var db: ?*c.sqlite3 = null;
        try testing.expectEqual(c.SQLITE_OK, c.sqlite3_open_v2(store.ptr, &db, c.SQLITE_OPEN_READWRITE, "cwal"));
        if (how == .exclusive) try testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db, "pragma locking_mode=exclusive", null, null, null));
        try testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db, "select * from x", null, null, null));
        if (how == .last_close) cwal.test_delay.db_sync_delay_us = ms * 1000;
        try test_child.parent.send("held");
        if (how == .exclusive) try testing.io.sleep(.fromMilliseconds(ms), .awake);
        try testing.expectEqual(c.SQLITE_OK, c.sqlite3_close(db));
    }
};

/// The bytes of main, the store and their WALs.
fn filesOf(set: *const Crashed, a: std.mem.Allocator) ![4][]const u8 {
    var out: [4][]const u8 = undefined;
    for (&out, [_][]const u8{ "main.zova", "main.zova-wal", "store.zova", "store.zova-wal" }) |*bytes, name|
        bytes.* = set.d.tmp.dir.readFileAlloc(testing.io, name, a, .unlimited) catch |err| if (err == error.FileNotFound) "" else return err;
    return out;
}

// Recovery cannot take a store for itself that this process may only read:
// another connection may hold it at that moment.
test "#900 a store that another connection holds while recovery reads it loses no commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Windows has no such permission.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var set: Crashed = undefined;
    try set.init();
    defer set.deinit();
    const arena = set.d.arena.allocator();
    var bad: usize = 0;
    for (std.enums.values(Hold)) |how| for ([_]bool{ true, false }) |longer| {
        try set.restore();
        var child = try test_child.spawn(Hold.run, .{ how, set.store, if (longer) 60_000 else 300 }, .{});
        var running = true;
        defer if (running) child.kill();
        var buffer: [4]u8 = undefined;
        try child.receive(&buffer);
        // The last close takes the lock a moment later.
        try testing.io.sleep(.fromMilliseconds(100), .awake);
        const before = try filesOf(&set, arena);
        try setMode(set.store, 0o444);
        var told: ?anyerror = null;
        if (Database.openWithOptions(set.main, .{ .busy_timeout_ms = if (longer) 100 else 20_000 })) |handle| {
            var db = handle;
            defer db.deinit();
            if (!std.mem.eql(i64, &try counts(&db), &.{ 1, 1 })) told = error.Lost;
        } else |err| told = err;
        const after = try filesOf(&set, arena);
        if (longer) child.kill() else _ = try child.wait();
        running = false;
        // An open that made them gave them the store's permissions.
        for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
            var name: [std.Io.Dir.max_path_bytes]u8 = undefined;
            setMode(try std.fmt.bufPrintSentinel(&name, "{s}{s}", .{ set.store, suffix }, 0), 0o644) catch |err| if (suffix.len == 0) return err;
        }
        const has: anyerror![2]i64 = has: {
            var db = Database.open(set.main) catch |err| break :has err;
            defer db.deinit();
            break :has counts(&db);
        };
        var same = true;
        for (before, after) |a, b| same = same and std.mem.eql(u8, a, b);
        const right = if (has) |n| n[0] == 1 and n[1] == 1 else |_| false;
        const good = right and if (longer) told != null and told.? == error.Busy and same else told == null;
        bad += @intFromBool(!good);
        if (!good) std.debug.print("held {t}, longer {}: {any}, files unchanged {}, then {any}\n", .{ how, longer, told, same, has });
    };
    try testing.expectEqual(@as(usize, 0), bad);
}

// Without the fix, runs of 88 and more allocations in a row lose the commit.
test "#900 low memory in recovery loses no commit" {
    try sweep(.memory, false, 1, memory_step);
}

/// The first open after such a death, while the store may only be read and its
/// file is no database: only `cut` bytes of it are there, or the first page's
/// header is overwritten. It fails and changes no file, and once the store's
/// bytes are back the commit is there.
fn openDamaged(set: *Crashed, cut: ?usize) !void {
    const arena = set.d.arena.allocator();
    try set.restore();
    const whole = (try filesOf(set, arena))[2];
    const damaged = try arena.dupe(u8, whole);
    if (cut == null) @memset(damaged[0..16], 0xa5);
    try set.d.tmp.dir.writeFile(testing.io, .{ .sub_path = "store.zova", .data = damaged[0 .. cut orelse damaged.len] });
    const before = try filesOf(set, arena);
    try setMode(set.store, 0o444);
    const opened = Database.open(set.main);
    try setMode(set.store, 0o644);
    var told: ?anyerror = null;
    if (opened) |handle| {
        var db = handle;
        db.deinit();
    } else |err| told = err;
    var changed = false;
    for (before, try filesOf(set, arena)) |a, b| changed = changed or !std.mem.eql(u8, a, b);
    try set.d.tmp.dir.writeFile(testing.io, .{ .sub_path = "store.zova", .data = whole });
    var db = try Database.open(set.main);
    defer db.deinit();
    if (!std.mem.eql(i64, &try counts(&db), &.{ 1, 1 })) return error.CommitLost;
    try testing.expect(!changed);
    try testing.expectEqual(@as(?anyerror, error.SqliteError), told);
}

test "#915 a store that is no database, and may only be read, loses no commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Windows has no such permission.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var set: Crashed = undefined;
    try set.init();
    defer set.deinit();
    // The files are written anew, so main's time changes too, and the check
    // for a store that was changed alone says nothing.
    for ([_]?usize{ null, 19, 20 }) |cut| {
        errdefer std.debug.print("#915 cut to {?d} bytes\n", .{cut});
        try openDamaged(&set, cut);
        // Without the other rule, that a refused open drops no commit (#930).
        cwal.fault.mutate = "not-a-database-no-marker,cut-each-pass";
        defer cwal.fault.mutate = "";
        try testing.expectError(error.CommitLost, openDamaged(&set, cut));
    }
}

// ---- calls on a prepared transaction
const vectors: zova.PreparedMember = .{ .store = .{ .kind = .vector, .name = zova.default_store_name } };

fn xidOf(byte: u8) zova.PreparedXid {
    return @splat(byte);
}

fn prepare(db: *Database, xid: zova.PreparedXid, members: []const zova.PreparedMember) !void {
    try db.beginPreparable(.{ .writes = members });
    for (members) |member| try db.exec(if (member == .main) "insert into main.t values (1)" else "insert into vector_store.x values (1)");
    _ = try db.prepareTransaction(xid);
}

fn rows(db: *Database, member: zova.PreparedMember) !i64 {
    var stmt = try db.sqlite_db.prepare(if (member == .main) "select count(*) from main.t" else "select count(*) from vector_store.x");
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

const Found = struct {
    /// How many operations were made to fail, and how many calls did.
    points: usize = 0,
    failed: usize = 0,
    /// What the repeated call returned, if it failed.
    repeat: ?anyerror = null,
    /// A call answered that a member was changed.
    changed: bool = false,
};

fn stepOf(kind: Kind) usize {
    return if (kind == .memory) 7 else 1;
}

fn newSet(d: *membership.Dir) ![:0]const u8 {
    const main = try d.path("main.zova");
    try membership.createSet(main, try d.path("store.zova"));
    var db = try Database.open(main);
    defer db.deinit();
    try db.exec("create table main.t(x); create table vector_store.x(a)");
    return main;
}

/// Fail each such operation in turn while a handle that has resolved nothing
/// yet resolves a prepared transaction; then repeat the call on it, and
/// prepare and resolve another one.
fn sweepResolve(kind: Kind, members: []const zova.PreparedMember, decision: zova.PreparedDecision) !Found {
    if (kind == .memory) try install();
    var found: Found = .{};
    var d = membership.Dir.init();
    defer d.deinit();
    const main = try newSet(&d);
    var expected: i64 = 0;
    var at: usize = 1;
    while (at < 20_000) : (at += stepOf(kind)) {
        const first = xidOf(1);
        {
            var db = try Database.open(main);
            defer db.deinit();
            try prepare(&db, first, members);
        }
        var db = try Database.open(main);
        defer db.deinit();
        failAt(kind, at);
        const told: ?anyerror = if (db.resolvePrepared(first, decision)) |_| null else |err| err;
        const reached = ended(kind);
        errdefer std.debug.print("{any} at {d}, {t}: {any}\n", .{ kind, at, decision, told });
        if (told) |err| {
            found.failed += 1;
            if (err == error.PreparedMemberChanged) found.changed = true;
        }
        const again = db.resolvePrepared(first, decision) catch |err| {
            found.repeat = err;
            return found;
        };
        try testing.expectEqual(if (decision == .commit) zova.PreparedOutcome.committed else .aborted, again.outcome);
        try testing.expect(try db.forgetPrepared(first));
        try prepare(&db, xidOf(2), members);
        _ = try db.resolvePrepared(xidOf(2), .commit);
        try testing.expect(try db.forgetPrepared(xidOf(2)));
        expected += if (decision == .commit) 2 else 1;
        for (members) |member| try testing.expectEqual(expected, try rows(&db, member));
        if (!reached) break;
        found.points += 1;
    } else return error.SweepTooLong;
    return found;
}

const scopes = [_][]const zova.PreparedMember{ &.{.main}, &.{vectors}, &.{ .main, vectors } };

test "#889 a prepared transaction whose resolution failed on a disk error can be resolved on the same handle" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (scopes) |members| for ([_]zova.PreparedDecision{ .commit, .abort }) |decision| for ([_][:0]const u8{ "write-wal", "sync-wal" }) |tag| {
        const found = try sweepResolve(.{ .disk = tag }, members, decision);
        errdefer std.debug.print("#889 {d} files, {t}, {s}: {d} points, {d} calls failed, repeat {any}\n", .{ members.len, decision, tag, found.points, found.failed, found.repeat });
        try testing.expectEqual(@as(?anyerror, null), found.repeat);
        try testing.expect(found.failed > 0);
    };
}

fn unreadIdentity(kind: Kind) !void {
    if (!cwal_set.available) return error.SkipZigTest;
    var failed: usize = 0;
    for (scopes) |members| for ([_]zova.PreparedDecision{ .commit, .abort }) |decision| {
        const found = try sweepResolve(kind, members, decision);
        errdefer std.debug.print("#890 {t}, {d} files, {t}: {d} points, {d} calls failed, changed {}, repeat {any}\n", .{ kind, members.len, decision, found.points, found.failed, found.changed, found.repeat });
        try testing.expect(!found.changed);
        try testing.expectEqual(@as(?anyerror, null), found.repeat);
        failed += found.failed;
    };
    try testing.expect(failed > 0);
}

test "#890 a read error while resolving is not reported as a changed member" {
    try unreadIdentity(any_read);
}

test "#890 low memory while resolving is not reported as a changed member" {
    try unreadIdentity(.memory);
}

fn unreadPrepare(kind: Kind) !void {
    if (!cwal_set.available) return error.SkipZigTest;
    if (kind == .memory) try install();
    var d = membership.Dir.init();
    defer d.deinit();
    const main = try newSet(&d);
    const xid = xidOf(3);
    var failed: usize = 0;
    var at: usize = 1;
    while (at < 20_000) : (at += stepOf(kind)) {
        var told: ?anyerror = null;
        const reached = blk: {
            var db = try Database.open(main);
            defer db.deinit();
            try db.beginPreparable(.{ .writes = &.{vectors} });
            try db.exec("insert into vector_store.x values (1)");
            failAt(kind, at);
            if (db.prepareTransaction(xid)) |_| {} else |err| told = err;
            break :blk ended(kind);
        };
        errdefer std.debug.print("{any} at {d}: {any}\n", .{ kind, at, told });
        failed += @intFromBool(told != null);
        try testing.expect(told == null or told.? != error.Misuse);
        var db = try Database.open(main);
        defer db.deinit();
        const outcome = (try db.resolvePrepared(xid, .abort)).outcome;
        // Without an error it was prepared.
        try testing.expect(outcome == .aborted or told != null and outcome == .unknown);
        if (outcome == .aborted) try testing.expect(try db.forgetPrepared(xid));
        if (!reached) break;
    } else return error.SweepTooLong;
    try testing.expect(failed > 0);
}

test "#890 a read error while preparing is not reported as misuse" {
    try unreadPrepare(any_read);
}

test "#890 low memory while preparing is not reported as misuse" {
    try unreadPrepare(.memory);
}

/// What fails while a promotion reads the members' markers: from the point
/// where it starts to until the one after it.
var marker_failure: Kind = undefined;
var marker_at: usize = 0;
var marker_reached = false;

fn failMarkers(name: []const u8) void {
    if (std.mem.eql(u8, name, "promote-markers")) failAt(marker_failure, marker_at);
    if (std.mem.eql(u8, name, "promote-fence")) marker_reached = ended(marker_failure);
}

/// Promote a standby whose main alone has the source's newest marker, and fail
/// read or allocation number `at` of those that read the markers. True if there
/// were as many. The promoted set starts from that marker, whether the first
/// call succeeded or the one after an error.
fn promoteUnread(kind: Kind, at: usize) !bool {
    var fixture: standby_tests.ZovaStandby = undefined;
    try fixture.init(true);
    defer fixture.deinit();
    // The other member with this marker is no longer in the set.
    try fixture.source.unbind("two");
    const newest = blk: {
        var db = try Database.open(fixture.source.main);
        defer db.deinit();
        const main = try standby_tests.markerTxn(&db, "main");
        try testing.expect(main > try standby_tests.markerTxn(&db, "one"));
        break :blk main;
    };
    const bytes = try fixture.source.cut();
    defer testing.allocator.free(bytes);
    var handle = try replication.Standby.open(testing.allocator, fixture.main);
    {
        errdefer handle.close();
        try handle.receive(bytes);
    }
    marker_failure = kind;
    marker_at = at;
    marker_reached = false;
    cwal.test_delay.point_hook = failMarkers;
    defer cwal.test_delay.point_hook = null;
    const promoted = handle.promote();
    cwal.test_delay.point_hook = null;
    if (!marker_reached) marker_reached = ended(kind);
    if (promoted) |_| {} else |err| {
        testing.expect(marker_reached and (err == error.SqliteError or err == error.NoMemory)) catch |failed| {
            std.debug.print("{t} {d}: {t}\n", .{ kind, at, err });
            return failed;
        };
        var again = try replication.Standby.open(testing.allocator, fixture.main);
        _ = try again.promote();
    }
    const node = (try node_state.read(fixture.main)).?;
    if (node.marker_floor != newest) {
        std.debug.print("{t} {d}: floor {d}, marker {d}\n", .{ kind, at, node.marker_floor, newest });
        return error.MarkerLost;
    }
    return marker_reached;
}

fn promoteUnreadAll(kind: Kind) !void {
    if (!cwal_set.available) return error.SkipZigTest;
    if (kind == .memory) try install();
    var at: usize = 1;
    while (try promoteUnread(kind, at)) at += if (kind == .memory) 3 else 1;
    // Something was made to fail.
    try testing.expect(at > 1);
}

test "#914 a promotion that cannot read a member's marker does not start from an older one" {
    try promoteUnreadAll(.memory);
}

test "#914 a disk error while a promotion reads the markers does not make it start from an older one" {
    try promoteUnreadAll(any_read);
}

test "#914 mutation unread-newest-none: the marker that could not be read is lost" {
    cwal.fault.mutate = "unread-newest-none";
    defer cwal.fault.mutate = "";
    try testing.expectError(error.MarkerLost, promoteUnreadAll(.memory));
}

// ---- a full-text table whose first read fails

/// Whether an insert into a full-text table that fails at read `at` lets the
/// next insert on the handle save a right index. Null after the last read.
fn countersAfter(tag: []const u8, documents: bool, at: usize) !?bool {
    var dir = membership.Dir.init();
    defer dir.deinit();
    const main = try dir.path("main.zova");
    var other = try Database.create(main);
    defer other.deinit();
    try other.exec("create virtual table ft using fts5(x)");
    if (documents) try other.exec("with recursive n(i) as (values(100) union all select i + 1 from n where i < 299) insert into ft(rowid, x) select i, 'a b' || i from n");
    if (std.mem.eql(u8, tag, "read-db")) {
        // The last handle that closes moves everything into the file.
        other.deinit();
        other = try Database.open(main);
    }
    var db = try Database.open(main);
    defer db.deinit();
    cwal.fault.fail_seen = 0;
    cwal.fault.fail_at = at;
    cwal.fault.fail_tag = tag;
    const failed = db.exec("insert into ft(rowid, x) values (9, 'a')");
    cwal.fault.fail_tag = null;
    cwal.fault.fail_at = 0;
    if (cwal.fault.fail_seen < at) return null;
    if (failed) |_| {} else |err| {
        try testing.expectEqual(error.SqliteError, err);
        try db.exec("insert into ft(rowid, x) values (20, 'b')");
    }
    var check = try other.prepare("pragma integrity_check");
    defer check.deinit();
    try testing.expect(try check.step() == .row);
    return std.mem.eql(u8, check.columnText(0), "ok");
}

test "#863 a full-text table counts right after a failed read" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "read-db", "read-wal" }) |tag| for ([_]bool{ false, true }) |documents| {
        var at: usize = 1;
        while (try countersAfter(tag, documents, at)) |right| : (at += 1) {
            errdefer std.debug.print("^ {s} {d}, documents {}\n", .{ tag, at, documents });
            try testing.expect(right);
        }
        // Something was made to fail.
        try testing.expect(at > 1);
    };
}

// ---- a schema change that failed while a statement is open (#924)

/// What is open when the schema change fails.
const Beside = enum {
    query,
    query_in_transaction,
    returning,
    returning_in_transaction,

    fn inTransaction(self: Beside) bool {
        return self == .query_in_transaction or self == .returning_in_transaction;
    }

    fn sql(self: Beside) [:0]const u8 {
        return switch (self) {
            .query, .query_in_transaction => "select x from p order by x",
            .returning, .returning_in_transaction => "insert into p values (8), (9) returning x",
        };
    }
};

const Where = enum { memory, file, stores };

fn newBeside(dir: *membership.Dir, where: Where) !Database {
    var db = switch (where) {
        .memory => try Database.create(":memory:"),
        .file => try Database.create(try dir.path("main.zova")),
        .stores => try Database.open(try newSet(dir)),
    };
    errdefer db.deinit();
    try db.exec("create table a(id integer primary key, r); insert into a values (1, 1), (2, 1)");
    try db.exec("create table p(x); insert into p values (1), (2)");
    return db;
}

/// Reads, writes and changes the schema on `db`, beside the open statement.
fn everythingWorks(db: *Database, way: Beside) !void {
    try testing.expectEqual(2, try count(db, "a"));
    try testing.expectError(error.SqliteError, db.exec("select undone from a"));
    // Two columns: the undone change is not in the way.
    try db.exec("insert into a values (3, 1)");
    try db.exec("create table later(y); insert into later values (1)");
    try testing.expectEqual(1, try count(db, "later"));
    // A transaction cannot commit beside an open write.
    if (way == .query) try db.begin();
    try db.exec("insert into a values (4, 1)");
    if (way == .query) try db.commit();
    try testing.expectEqual(4, try count(db, "a"));
}

/// The open statement goes on, and everything that was written is saved.
fn endBeside(db: *Database, open: *sqlite.Statement, way: Beside, more: usize) !void {
    var left: usize = 0;
    while (try open.step() == .row) left += 1;
    try testing.expectEqual(more, left);
    if (way.inTransaction()) try db.commit();
    try testing.expectEqual(4, try count(db, "a"));
    try testing.expectEqual(1, try count(db, "later"));
    try db.exec("drop table later; drop table a");
}

test "#924 a refused schema change beside an open statement leaves the handle usable" {
    const refused = [_][:0]const u8{
        "alter table a add column undone check (undone > 5) default 1",
        "create virtual table undone using fts5(x, y = z)",
        "create virtual table undone using rtree(x)",
        "create unique index undone on a(r)",
        "create table undone as select abs(-9223372036854775807 - r) as x from a",
        "create table t9(x); create table a(x)",
    };
    for (std.enums.values(Where)) |where| for (std.enums.values(Beside)) |way| for (refused, 0..) |sql, i| {
        if (where == .stores and !cwal_set.available) continue;
        errdefer std.debug.print("^ {t} {t} {s}\n", .{ where, way, sql });
        var dir = membership.Dir.init();
        defer dir.deinit();
        var db = try newBeside(&dir, where);
        defer db.deinit();
        if (way.inTransaction()) try db.begin();
        var open = try db.prepare(way.sql());
        defer open.deinit();
        try testing.expect(try open.step() == .row);
        // More than once: each leaves tables behind that a statement may use.
        for (0..if (i == refused.len - 1) 1 else 3) |_| try testing.expect(std.meta.isError(db.exec(sql)));
        try everythingWorks(&db, way);
        try endBeside(&db, &open, way, 1);
    };
}

test "#924 a schema change that is rolled back, then a failed read of the schema, beside an open statement" {
    try install();
    const undone = [_][:0]const u8{
        "savepoint s; create table undone(x); rollback to s; release s",
        "savepoint s; create index undone on a(r); rollback to s; release s",
        "savepoint s; alter table a add column undone; rollback to s; release s",
    };
    var failures: usize = 0;
    for ([_]Where{ .memory, .file }) |where| for (std.enums.values(Beside)) |way| for (undone) |sql| {
        if (where == .file and !cwal_set.available) continue;
        var dir = membership.Dir.init();
        defer dir.deinit();
        var db = try newBeside(&dir, where);
        defer db.deinit();
        var at: usize = 1;
        while (true) : (at += 1) {
            var part: []const u8 = "start";
            errdefer std.debug.print("^ {t} {t} {s} {d}: {s}: {s}\n", .{ where, way, sql, at, part, db.errorMessage() });
            if (way.inTransaction()) try db.begin();
            var open = try db.prepare(way.sql());
            defer open.deinit();
            try testing.expect(try open.step() == .row);
            db.exec(sql) catch {};
            mem_seen = 0;
            mem_at = at;
            mem_on = true;
            part = "count";
            const failed = count(&db, "a");
            mem_on = false;
            const reached = mem_seen >= at;
            if (failed) |_| {} else |_| {
                failures += 1;
                // Low memory may roll the transaction back. Never damage.
                if (count(&db, "a")) |n| {
                    try testing.expectEqual(2, n);
                } else |err| try testing.expectEqual(error.Conflict, err);
            }
            open.reset() catch {};
            part = "rollback";
            // In memory nothing remembers that low memory ended it.
            if (way.inTransaction()) db.rollback() catch |err| if (where != .memory) return err;
            part = "count after it";
            try testing.expectEqual(2, try count(&db, "a"));
            if (!reached) break;
        }
    };
    try testing.expect(failures > 0);
}
