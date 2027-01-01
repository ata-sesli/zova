//! Recovery drops the commits that a file of the set lacks. It looks at all of
//! them first and changes a file only if the set opens then, so an open that is
//! refused leaves every commit where it was, and it refuses a store file that
//! is not the one Zova left (#930). Built with CWAL's test
//! hooks (build.zig: test-cwal-membership).

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");
const drop_tests = @import("database_drop_lost_tests.zig");
const test_child = @import("test_child.zig");
const testingNextFileTime = @import("zova_test_support.zig").testingNextFileTime;

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Database = zova.Database;
const Dir = membership.Dir;
const openWaiting = membership.openWaiting;
const setMutation = membership.setMutation;

// Most tests here take the store's WAL away, so that recovery has several
// commits to drop, one over the other. No crash leaves that, and an open
// refuses it (#937, `dropped-twice` turns that off). What recovery has to keep
// to while it drops them is the same for the ones that a crash does leave
// (database_drop_lost_crash_tests.zig).

/// Binds the store at `path`, commits three times over both files and dies.
/// `beside`: another handle's query stays open all the time, which keeps the
/// bind in the WAL as well.
fn bindCommitDie(main: [:0]const u8, path: [:0]const u8, beside: bool) !void {
    var db = try openWaiting(main);
    var other = try openWaiting(main);
    var query = try other.sqlite_db.prepare("select x from t");
    if (beside) try testing.expect(try query.step() == .row);
    try db.bindVectorStore(path);
    for (0..3) |_| try db.exec("begin; insert into t values (2); insert into vector_store.x values (2); commit");
    test_child.exit(7);
}

fn openOnly(main: [:0]const u8) !void {
    var db = try openWaiting(main);
    db.deinit();
}

const wrong = [_]Found{ .another_store, .bound_elsewhere, .copy_from_before, .new_store };

/// What is at the store's path when the database is opened again.
/// `bound_elsewhere`: main has a commit with the number of its newest one, so
/// recovery drops only the later ones, and the list still has the store.
const Found = enum {
    another_store,
    bound_elsewhere,
    copy_from_before,
    new_store,
    /// The store's own file as Zova left it, without its WAL.
    own_without_wal,
};

const Set = struct {
    d: Dir,
    main: [:0]const u8,
    store: [:0]const u8,
    /// The files that hold data, or say what the last process left.
    const files = [_][]const u8{ "m.zova", "m.zova-wal", "m.zova-shm", "m.zova-cwal-snap", "s.zova", "s.zova-wal", "s.zova-shm", "s.zova-cwal-own" };
    const Saved = [files.len]?[]u8;

    /// The set after `bindCommitDie`, with the store's own files moved away and
    /// `found` in their place.
    fn init(set: *Set, found: Found, beside: bool) !void {
        set.d = Dir.init();
        errdefer set.d.deinit();
        set.main = try set.d.path("m.zova");
        set.store = try set.d.path("s.zova");
        for ([_][2][:0]const u8{ .{ set.main, set.store }, .{ try set.d.path("other.zova"), try set.d.path("theirs.zova") } }) |pair| {
            try membership.createSet(pair[0], pair[1]);
            var db = try Database.open(pair[0]);
            defer db.deinit();
            try db.exec("create table t(x); insert into t values (1), (1); create table vector_store.x(a)");
            try db.unbindVectorStore();
        }
        const bound = try set.d.path("bound.zova");
        {
            const third = try set.d.path("third.zova");
            try membership.createSet(third, bound);
            var db = try Database.open(third);
            defer db.deinit();
            try db.exec("create table t(x); create table vector_store.x(a)");
            for (0..3) |_| try db.exec("begin; insert into t values (2); insert into vector_store.x values (2); commit");
        }
        try zova.createVectorStore(try set.d.path("new.zova"));
        const before = try set.read("s.zova");
        defer gpa.free(before.?);
        var child = try test_child.spawn(bindCommitDie, .{ set.main, set.store, beside }, .{ .env = &.{.{ "CWAL_MUTATE", cwal.fault.mutate }} });
        try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
        try set.d.tmp.dir.rename("s.zova-wal", set.d.tmp.dir, "away.zova-wal", io);
        if (found == .own_without_wal) return;
        try set.d.tmp.dir.rename("s.zova", set.d.tmp.dir, "away.zova", io);
        const bytes = switch (found) {
            .bound_elsewhere => (try set.read("bound.zova")).?,
            .copy_from_before => try gpa.dupe(u8, before.?),
            .another_store => (try set.read("theirs.zova")).?,
            .new_store => (try set.read("new.zova")).?,
            .own_without_wal => unreachable,
        };
        defer gpa.free(bytes);
        // The other file can have the size of the store's own.
        try testingNextFileTime();
        try set.d.tmp.dir.writeFile(io, .{ .sub_path = "s.zova", .data = bytes });
    }

    /// The times that show that the file is not the store's own.
    fn printTimes(set: *Set) void {
        for ([_][]const u8{ "m.zova", "away.zova", "s.zova" }) |name| {
            const stat = set.d.tmp.dir.statFile(io, name, .{}) catch continue;
            std.debug.print("{s}: {d} bytes, written {d}\n", .{ name, stat.size, stat.mtime.nanoseconds });
        }
    }

    fn deinit(set: *Set) void {
        set.d.deinit();
    }

    fn read(set: *Set, name: []const u8) !?[]u8 {
        return set.d.tmp.dir.readFileAlloc(io, name, gpa, .limited(16 << 20)) catch |err| if (err == error.FileNotFound) null else err;
    }

    fn delete(set: *Set, name: []const u8) !void {
        set.d.tmp.dir.deleteFile(io, name) catch |err| if (err != error.FileNotFound) return err;
    }

    /// The store's own file and WAL, at its path again.
    fn putBack(set: *Set) !void {
        for (files[4..7]) |name| try set.delete(name);
        inline for (.{ "", "-wal" }) |suffix| try set.d.tmp.dir.rename("away.zova" ++ suffix, set.d.tmp.dir, "s.zova" ++ suffix, io);
    }

    fn save(set: *Set) !Saved {
        var saved: Saved = undefined;
        for (files, &saved) |name, *bytes| bytes.* = try set.read(name);
        return saved;
    }

    fn restore(set: *Set, saved: *const Saved) !void {
        for (files, saved) |name, bytes| {
            if (bytes) |data| try set.d.tmp.dir.writeFile(io, .{ .sub_path = name, .data = data }) else try set.delete(name);
        }
    }

    fn free(saved: *const Saved) void {
        for (saved) |bytes| if (bytes) |data| gpa.free(data);
    }

    fn walSize(set: *Set) !usize {
        const wal = try set.read("m.zova-wal") orelse return 0;
        defer gpa.free(wal);
        return wal.len;
    }

    /// The three commits are in both files.
    fn expectAll(set: *Set) !void {
        var db = try openWaiting(set.main);
        defer db.deinit();
        try testing.expectEqual(5, try count(&db, "t"));
        try testing.expectEqual(3, try count(&db, "vector_store.x"));
        try membership.expectHealthy(&db);
    }

    /// The three commits are in neither file. The bind is in both.
    fn expectNone(set: *Set) !void {
        var db = try openWaiting(set.main);
        defer db.deinit();
        try testing.expectEqual(2, try count(&db, "t"));
        try testing.expectEqual(0, try count(&db, "vector_store.x"));
        try testing.expectEqual(1, try count(&db, "_zova_bound_stores"));
        try membership.expectHealthy(&db);
    }
};

fn count(db: *Database, comptime from: []const u8) !i64 {
    var stmt = try db.sqlite_db.prepare("select count(*) from " ++ from);
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

/// `unseen`: nothing shows that the file is not the one Zova left, so recovery
/// has to look at it.
fn refusal(found: Found, unseen: bool) anyerror {
    return if (unseen and found == .bound_elsewhere) error.BoundStoreInvalid else error.CommitSetNeedsRepair;
}

/// Opens the set twice with a wrong file at the store's path. Whether an open
/// was refused; one that was changed neither main nor its WAL, and all commits
/// are there once the store's own file is back.
fn refusedKeeps(found: Found, beside: bool, unseen: bool) !bool {
    errdefer std.debug.print("^ {t}, beside a query {}\n", .{ found, beside });
    var set: Set = undefined;
    try set.init(found, beside);
    defer set.deinit();
    errdefer set.printTimes();
    const before = try set.save();
    defer Set.free(&before);
    for (0..2) |_| {
        var db = openWaiting(set.main) catch |err| {
            try testing.expectEqual(refusal(found, unseen), err);
            const detail = zova.takeErrorDetail(err) orelse if (unseen) "" else return error.NoDetail;
            errdefer std.debug.print("detail: {s}\n", .{detail});
            if (!unseen) for ([_][]const u8{ "s.zova", "was changed or replaced outside Zova" }) |part| try testing.expect(std.mem.indexOf(u8, detail, part) != null);
            continue;
        };
        db.deinit();
        return false;
    }
    const after = try set.save();
    defer Set.free(&after);
    for (0..2) |i| try testing.expectEqualSlices(u8, before[i].?, after[i] orelse return error.TestFileGone);
    try set.putBack();
    try set.expectAll();
    return true;
}

test "#930: a wrong store file after a crash is refused, and the store's own file brings every commit back" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (wrong) |found| for ([_]bool{ false, true }) |beside| try testing.expect(try refusedKeeps(found, beside, false));
}

test "#937: a store that lost its WAL, and with it three commits, is refused, and nothing is dropped" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init(.own_without_wal, true);
    defer set.deinit();
    const before = try set.walSize();
    try testing.expectError(error.CommitSetNeedsRepair, openWaiting(set.main));
    const detail = zova.takeErrorDetail(error.CommitSetNeedsRepair) orelse return error.NoDetail;
    try testing.expect(std.mem.indexOf(u8, detail, "s.zova lacks a commit") != null);
    try testing.expectEqual(before, try set.walSize());
}

test "#930: an open that recovery refuses drops no commit, although nothing shows that the file was replaced" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("live-unseen");
    defer setMutation("");
    for (wrong) |found| {
        try testing.expect(try refusedKeeps(found, false, true));
        const refused = try refusedKeeps(found, true, true);
        if (found == .new_store or found == .bound_elsewhere) try testing.expect(refused);
    }
}

test "#934 mutation dropped-bind-never-bound: an open drops a bind that was whole, and its commits" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("live-unseen,dropped-bind-never-bound,dropped-twice");
    defer setMutation("");
    try testing.expect(!try refusedKeeps(.new_store, true, true));
}

test "#930 mutation bind-unstamped: nothing shows that the file of a store was replaced after its bind" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("bind-unstamped,dropped-twice");
    defer setMutation("");
    var opened: usize = 0;
    for (wrong) |found| opened += @intFromBool(!(refusedKeeps(found, true, true) catch true));
    try testing.expect(opened != 0);
}

/// Child: a relocation, or a removal of the lost `images`, that takes an
/// `objects` which was changed.
fn takeChanged(main: [:0]const u8, objects: [:0]const u8, removal: bool) !void {
    const moves = [_]zova.StoreMove{.{ .kind = .object, .path = objects }};
    if (!removal) {
        _ = try Database.relocateStores(main, &moves, .{});
        return;
    }
    var dropped = try Database.dropLostStores(gpa, main, &.{.{ .kind = .vector, .name = "images" }}, .{ .confirm_data_loss = true, .moves = &moves });
    dropped.deinit(gpa);
}

/// Whether a file that takes the place of `objects`, after a call that saved
/// it and then died, is refused.
fn replacedAfterTaken(removal: bool) !bool {
    var set = try drop_tests.Set.init();
    defer set.deinit();
    if (removal) try drop_tests.delete(&set, "stores/images.zova");
    try drop_tests.setModified(&set, "objects.zova", .fromNanoseconds(1_000_000_000));
    var child = try test_child.spawn(takeChanged, .{ set.main, set.objects, removal }, .{ .env = &.{
        .{ "CWAL_KILL", if (removal) "drop-durable" else "relocate-committed" },
        .{ "CWAL_MUTATE", cwal.fault.mutate },
    } });
    try testing.expectEqual(.killed, try child.wait());
    try drop_tests.setModified(&set, "objects.zova", .fromNanoseconds(2_000_000_000));
    for (0..2) |_| {
        var db = openWaiting(set.main) catch |err| {
            try testing.expectEqual(error.CommitSetNeedsRepair, err);
            const detail = zova.takeErrorDetail(err) orelse return error.NoDetail;
            try testing.expect(std.mem.indexOf(u8, detail, "was changed or replaced outside Zova") != null);
            continue;
        };
        db.deinit();
        return false;
    }
    try drop_tests.setModified(&set, "objects.zova", .fromNanoseconds(1_000_000_000));
    var db = try openWaiting(set.main);
    defer db.deinit();
    try membership.expectHealthy(&db);
    return true;
}

test "#930: a store that a relocation or a removal took is not replaced unseen after a crash" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    for ([_]bool{ false, true }) |removal| {
        errdefer std.debug.print("^ removal {}\n", .{removal});
        try testing.expect(try replacedAfterTaken(removal));
    }
}

test "#930 mutation live-accepted-unstamped: it is" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("live-accepted-unstamped");
    defer setMutation("");
    for ([_]bool{ false, true }) |removal| try testing.expect(!try replacedAfterTaken(removal));
}

test "#930 mutation cut-each-pass: a refused open has dropped commits" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("live-unseen,cut-each-pass,dropped-twice");
    defer setMutation("");
    for (wrong) |found| {
        var set: Set = undefined;
        try set.init(found, false);
        defer set.deinit();
        const before = try set.walSize();
        try testing.expectError(refusal(found, true), openWaiting(set.main));
        try testing.expect(try set.walSize() < before);
    }
}

test "#930 mutation cut-before-check: an open that finds another store has dropped commits" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("live-unseen,cut-before-check,dropped-twice");
    defer setMutation("");
    for ([_]Found{ .new_store, .bound_elsewhere }) |found| {
        var set: Set = undefined;
        try set.init(found, true);
        defer set.deinit();
        const before = try set.walSize();
        try testing.expectError(refusal(found, true), openWaiting(set.main));
        try testing.expect(try set.walSize() < before);
    }
}

/// Every read that can fail while recovery looks for the commits to drop.
/// The store lost its WAL, and with it the three commits, which this open drops
/// from main too.
const reads = "open-db,open-wal,read-db,read-wal,scan-wal,member-status";

/// Whether each open with a failed read left main's WAL whole, or cut as an
/// open without a failure does it.
fn failedReadsKeep() !bool {
    var set: Set = undefined;
    try set.init(.own_without_wal, true);
    defer set.deinit();
    const before = try set.save();
    defer Set.free(&before);
    const wal = before[1].?;
    var kept: usize = 0;
    var cut: ?usize = null;
    var at: usize = 1;
    while (true) : (at += 1) {
        errdefer std.debug.print("^ read {d}\n", .{at});
        cwal.fault.fail_seen = 0;
        cwal.fault.fail_at = at;
        cwal.fault.fail_tag = reads;
        const opened = openWaiting(set.main);
        cwal.fault.fail_tag = null;
        cwal.fault.fail_at = 0;
        const seen = cwal.fault.fail_seen;
        if (opened) |found| {
            var db = found;
            db.deinit();
            if (at > seen) break;
        } else |_| {
            const now = try set.read("m.zova-wal");
            defer if (now) |bytes| gpa.free(bytes);
            const same = std.mem.findDiff(u8, wal, now orelse "") orelse wal.len;
            if (same == wal.len) {
                kept += 1;
            } else if (same >= 32) {
                // The frames that are still there. A later step of the open
                // can have written others after them.
                const frames = (same - 32) / (24 + 4096);
                if (cut != null and cut.? != frames) return false;
                cut = frames;
            }
        }
        try set.expectNone();
        try set.restore(&before);
    }
    try set.expectNone();
    try testing.expect(kept > 50 and cut != null);
    return true;
}

test "#930: a read that fails while recovery looks drops no commit" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("dropped-twice");
    defer setMutation("");
    try testing.expect(try failedReadsKeep());
}

test "#930 mutation cut-each-pass: a failed read has dropped some of the commits" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("cut-each-pass,dropped-twice");
    defer setMutation("");
    try testing.expect(!try failedReadsKeep());
}

test "#930: after a death between two cuts, the next open makes the others" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("dropped-twice");
    defer setMutation("");
    var set: Set = undefined;
    try set.init(.own_without_wal, true);
    defer set.deinit();
    const before = try set.save();
    defer Set.free(&before);
    for ([_][]const u8{ "recover-truncate", "recover-fsync", "recover-reset-shm" }) |tag| {
        for (1..20) |at| {
            errdefer std.debug.print("^ {s} {d}\n", .{ tag, at });
            var number: [8]u8 = undefined;
            var child = try test_child.spawn(openOnly, .{set.main}, .{ .env = &.{ .{ "CWAL_MUTATE", cwal.fault.mutate }, .{ "CWAL_CRASH_TAG", tag }, .{ "CWAL_CRASH_AT", try std.fmt.bufPrint(&number, "{d}", .{at}) } } });
            const lived = switch (try child.wait()) {
                .exited => |code| code == 0,
                else => false,
            };
            try set.expectNone();
            try set.restore(&before);
            if (!lived) continue;
            // Three commits to cut.
            if (!std.mem.eql(u8, tag, "recover-reset-shm")) try testing.expectEqual(4, at);
            break;
        } else return error.TestUnexpectedResult;
    }
}

var outside_main: ?[:0]const u8 = null;

/// Another program commits on main between two passes of the recovery.
fn commitOutside(name: []const u8) void {
    if (!std.mem.eql(u8, name, "recover-again")) return;
    const main = outside_main orelse return;
    outside_main = null;
    var raw = sqlite.Database.open(main) catch |err| return std.debug.print("outside: {t}\n", .{err});
    defer raw.deinit();
    _ = sqlite.c.sqlite3_db_config(raw.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
    raw.exec("insert into t values (9)") catch |err| std.debug.print("outside: {t}\n", .{err});
}

fn outsideWriteKept() !bool {
    var set: Set = undefined;
    try set.init(.own_without_wal, true);
    defer set.deinit();
    const before = try set.walSize();
    outside_main = set.main;
    cwal.test_delay.point_hook = commitOutside;
    defer cwal.test_delay.point_hook = null;
    var db = openWaiting(set.main) catch |err| {
        try testing.expectEqual(error.Busy, err);
        try testing.expect(outside_main == null);
        try testing.expect(try set.walSize() > before);
        return true;
    };
    defer db.deinit();
    try testing.expect(outside_main == null);
    return false;
}

test "#930: a commit that another program makes while recovery looks is not dropped" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("dropped-twice");
    defer setMutation("");
    try testing.expect(try outsideWriteKept());
}

test "#930 mutation cut-unchecked: it is dropped" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("cut-unchecked,dropped-twice");
    defer setMutation("");
    try testing.expect(!try outsideWriteKept());
}

/// What happens to the files of a set between two passes of its recovery.
var between: ?struct { set: *Set, act: *const fn (*Set) anyerror!void } = null;

fn actBetween(name: []const u8) void {
    if (!std.mem.eql(u8, name, "recover-again")) return;
    const b = between orelse return;
    b.act(b.set) catch |err| return std.debug.print("between: {t}\n", .{err});
    between = null;
}

/// Opens a set after a death while `act` runs, and expects that the commits
/// are dropped.
fn openWhile(act: *const fn (*Set) anyerror!void) !void {
    var set: Set = undefined;
    try set.init(.own_without_wal, true);
    defer set.deinit();
    between = .{ .set = &set, .act = act };
    defer between = null;
    cwal.test_delay.point_hook = actBetween;
    defer cwal.test_delay.point_hook = null;
    var db = openWaiting(set.main) catch |err| {
        try testing.expect(between == null);
        return err;
    };
    db.deinit();
    try testing.expect(between == null);
    try set.expectNone();
}

/// Sets the owner that the files have, as SQLite does as root at each open of
/// a WAL. That moves only their change time.
fn setOwner(set: *Set) !void {
    for ([_][]const u8{ "m.zova", "m.zova-wal", "s.zova", "s.zova-wal" }) |name| {
        const path = try set.d.path(name);
        const before = cwal.os.fileStamp(path) orelse continue;
        for (0..1000) |_| {
            try testing.expectEqual(0, std.c.fchownat(std.c.AT.FDCWD, path, std.c.geteuid(), std.math.maxInt(std.c.gid_t), 0));
            const now = cwal.os.fileStamp(path).?;
            try testing.expectEqual(before.mtime_sec, now.mtime_sec);
            try testing.expectEqual(before.mtime_nsec, now.mtime_nsec);
            if (before.ctime_sec != now.ctime_sec or before.ctime_nsec != now.ctime_nsec) break;
            cwal.os.sleepUs(1000);
        } else return error.TestUnexpectedResult;
    }
}

/// Another program writes one byte of main's WAL, which keeps its size.
fn writeInPlace(set: *Set) !void {
    const path = try set.d.path("m.zova-wal");
    const before = cwal.os.fileStamp(path).?;
    for (0..1000) |_| {
        {
            const file = try set.d.tmp.dir.openFile(io, "m.zova-wal", .{ .mode = .read_write });
            defer file.close(io);
            var byte: [1]u8 = undefined;
            try testing.expectEqual(1, try file.readPositionalAll(io, &byte, 100));
            try file.writePositionalAll(io, &byte, 100);
        }
        const now = cwal.os.fileStamp(path).?;
        try testing.expectEqual(before.size, now.size);
        if (before.mtime_sec != now.mtime_sec or before.mtime_nsec != now.mtime_nsec) return;
        cwal.os.sleepUs(1000);
    }
    return error.TestUnexpectedResult;
}

// SQLite sets no owner on Windows.
const has_owner = cwal_set.available and cwal.hooks and @import("builtin").os.tag != .windows;

test "#945: recovery drops a commit although the change time of the files moves" {
    if (!has_owner) return error.SkipZigTest;
    setMutation("dropped-twice");
    defer setMutation("");
    try openWhile(setOwner);
}

test "#945 mutation cut-by-ctime: it takes that for another program" {
    if (!has_owner) return error.SkipZigTest;
    setMutation("cut-by-ctime,dropped-twice");
    defer setMutation("");
    try testing.expectError(error.Busy, openWhile(setOwner));
}

test "#945: a write of another program that keeps the size of the WAL is found" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("dropped-twice");
    defer setMutation("");
    try testing.expectError(error.Busy, openWhile(writeInPlace));
}

test "#945 mutation cut-by-size: it is not" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("cut-by-size,dropped-twice");
    defer setMutation("");
    try openWhile(writeInPlace);
}

const both = "begin; insert into t values (2); insert into vector_store.x values (2); insert into vector_store_images.x values (2); commit";

/// Commits three times over main and both of its stores, and dies.
fn commitBothDie(main: [:0]const u8) !void {
    var db = try openWaiting(main);
    for (0..3) |_| try db.exec(both);
    test_child.exit(7);
}

/// A set of main and two stores, closed after `commits` over all three files.
fn createPair(main: [:0]const u8, store: [:0]const u8, images: [:0]const u8, commits: usize) !void {
    try membership.createSet(main, store);
    try zova.createVectorStore(images);
    var db = try Database.open(main);
    defer db.deinit();
    try db.bindNamedStore(.vector, "images", images);
    try db.exec("create table t(x); create table vector_store.x(a); create table vector_store_images.x(a)");
    for (0..commits) |_| try db.exec(both);
}

/// 0 if there is no such file.
fn fileSize(d: *Dir, name: []const u8) !u64 {
    const stat = d.tmp.dir.statFile(io, name, .{}) catch |err| return if (err == error.FileNotFound) 0 else err;
    return stat.size;
}

/// Another database's store replaced one of two stores, with the number of a
/// commit under the newest two. Whether the refused open left the WALs of main
/// and of the other store whole. Both stores' own files bring everything back.
fn otherStoreKeeps() !bool {
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("m.zova");
    try createPair(main, try d.path("s.zova"), try d.path("i.zova"), 0);
    try createPair(try d.path("m2.zova"), try d.path("s2.zova"), try d.path("i2.zova"), 1);
    var child = try test_child.spawn(commitBothDie, .{main}, .{ .env = &.{.{ "CWAL_MUTATE", cwal.fault.mutate }} });
    try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
    inline for (.{ "", "-wal" }) |suffix| try d.tmp.dir.rename("i.zova" ++ suffix, d.tmp.dir, "away.zova" ++ suffix, io);
    try d.tmp.dir.copyFile("i2.zova", d.tmp.dir, "i.zova", io, .{});

    const wals = [_][]const u8{ "m.zova-wal", "s.zova-wal" };
    var before: [2]u64 = undefined;
    for (wals, &before) |name, *size| size.* = try fileSize(&d, name);
    try testing.expectError(error.BoundStoreInvalid, openWaiting(main));
    var cut: usize = 0;
    for (wals, before) |name, size| cut += @intFromBool(try fileSize(&d, name) < size);
    // Not one of them alone.
    if (cut != 0) {
        try testing.expectEqual(wals.len, cut);
        return false;
    }
    for ([_][]const u8{ "i.zova", "i.zova-wal", "i.zova-shm" }) |name| d.tmp.dir.deleteFile(io, name) catch |err| if (err != error.FileNotFound) return err;
    inline for (.{ "", "-wal" }) |suffix| try d.tmp.dir.rename("away.zova" ++ suffix, d.tmp.dir, "i.zova" ++ suffix, io);
    var db = try openWaiting(main);
    defer db.deinit();
    inline for (.{ "t", "vector_store.x", "vector_store_images.x" }) |table| try testing.expectEqual(3, try count(&db, table));
    try membership.expectHealthy(&db);
    return true;
}

test "#930: an open that finds another store drops no commit from main or from the other store" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    // Nothing shows that the file was replaced: recovery has to see it.
    setMutation("live-unseen");
    defer setMutation("");
    try testing.expect(try otherStoreKeeps());
}

test "#930 mutation cut-before-check: it has dropped commits from both" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("live-unseen,cut-before-check,dropped-twice");
    defer setMutation("");
    try testing.expect(!try otherStoreKeeps());
}

/// Child: a bind, commits in both files, and an unbind that dies before its
/// commit (`CWAL_KILL`).
fn unbindDies(main: [:0]const u8, path: [:0]const u8) !void {
    var db = try openWaiting(main);
    try db.bindVectorStore(path);
    for (0..3) |_| try db.exec("begin; insert into t values (2); insert into vector_store.x values (2); commit");
    try db.unbindVectorStore();
}

/// Whether an open refuses an older copy that replaced the store after an
/// unbind died, and loses nothing.
fn unbindDeathKeeps(point: []const u8) !bool {
    errdefer std.debug.print("^ {s}\n", .{point});
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("m.zova");
    const store = try d.path("s.zova");
    try membership.createSet(main, store);
    {
        var db = try Database.open(main);
        defer db.deinit();
        try db.exec("create table t(x); insert into t values (1), (1); create table vector_store.x(a)");
        try db.unbindVectorStore();
    }
    try d.tmp.dir.copyFile("s.zova", d.tmp.dir, "older.zova", io, .{});
    var child = try test_child.spawn(unbindDies, .{ main, store }, .{ .env = &.{ .{ "CWAL_MUTATE", cwal.fault.mutate }, .{ "CWAL_KILL", point } } });
    try testing.expectEqual(test_child.Result.killed, try child.wait());
    inline for (.{ "", "-wal" }) |suffix| try d.tmp.dir.rename("s.zova" ++ suffix, d.tmp.dir, "away.zova" ++ suffix, io);
    try d.tmp.dir.rename("older.zova", d.tmp.dir, "s.zova", io);
    for (0..2) |_| {
        var db = openWaiting(main) catch |err| {
            try testing.expectEqual(error.CommitSetNeedsRepair, err);
            const detail = zova.takeErrorDetail(err) orelse return false;
            if (std.mem.indexOf(u8, detail, "was changed or replaced outside Zova") == null) return false;
            continue;
        };
        db.deinit();
        return false;
    }
    for ([_][]const u8{ "s.zova", "s.zova-wal", "s.zova-shm" }) |name| d.tmp.dir.deleteFile(io, name) catch |err| if (err != error.FileNotFound) return err;
    inline for (.{ "", "-wal" }) |suffix| try d.tmp.dir.rename("away.zova" ++ suffix, d.tmp.dir, "s.zova" ++ suffix, io);
    var db = try openWaiting(main);
    defer db.deinit();
    try testing.expectEqual(5, try count(&db, "t"));
    try testing.expectEqual(3, try count(&db, "vector_store.x"));
    try membership.expectHealthy(&db);
    return true;
}

test "#930: an unbind that dies before its commit leaves the check for a replaced store file" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    for ([_][]const u8{ "live-leaving", "unbind-window" }) |point| try testing.expect(try unbindDeathKeeps(point));
}

test "#930 mutation live-departed-early: it does not" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("live-departed-early");
    defer setMutation("");
    try testing.expect(!try unbindDeathKeeps("unbind-window"));
}

/// Child: an unbind of the default store that dies at its test point `at`.
fn unbindOneOfTwo(main: [:0]const u8, at: usize) !void {
    var db = try openWaiting(main);
    for (0..2) |_| try db.exec(both);
    Points.left = at;
    cwal.test_delay.point_hook = Points.pass;
    try db.unbindVectorStore();
    cwal.test_delay.point_hook = null;
    test_child.exit(8);
}

const Points = struct {
    var left: usize = 0;

    fn pass(_: []const u8) void {
        left -|= 1;
        if (left == 0) test_child.exit(7);
    }
};

fn hasStore(main: [:0]const u8, name: []const u8) !bool {
    var db = try openWaiting(main);
    defer db.deinit();
    try membership.expectHealthy(&db);
    var list = try db.listStores(gpa);
    defer list.deinit(gpa);
    for (list.items) |store| if (std.mem.eql(u8, store.name, name)) return true;
    return false;
}

/// An unbind dies at any test point, and the file of another store is away. A
/// relocation that names the unbound store must not say for certain that the
/// set has none if the set still has it. Returns how often it still had it.
fn unsureOfUnbind() !usize {
    var kept: usize = 0;
    var at: usize = 1;
    while (at < 400) : (at += 1) {
        errdefer std.debug.print("^ the unbind died at point {d}\n", .{at});
        var d = Dir.init();
        defer d.deinit();
        const main = try d.path("m.zova");
        const store = try d.path("s.zova");
        try createPair(main, store, try d.path("i.zova"), 0);
        var child = try test_child.spawn(unbindOneOfTwo, .{ main, at }, .{ .env = &.{.{ "CWAL_MUTATE", cwal.fault.mutate }} });
        const result = try child.wait();
        try testing.expect(result == .exited and (result.exited == 7 or result.exited == 8));
        inline for (.{ "", "-wal" }) |suffix| d.tmp.dir.rename("i.zova" ++ suffix, d.tmp.dir, "away.zova" ++ suffix, io) catch |err| if (suffix.len == 0 or err != error.FileNotFound) return err;
        const said = if (Database.relocateStores(main, &.{.{ .kind = .vector, .path = store }}, .{})) |_| return error.NothingMissing else |err| said: {
            if (err != error.BoundStoreNotFound) break :said null;
            const detail = zova.takeErrorDetail(err) orelse return error.NoDetail;
            const unsure = std.mem.indexOf(u8, detail, "cannot tell whether a crash interrupted its removal: the vector_store \"images\" is missing at ") != null and
                std.mem.indexOf(u8, detail, "keep the file of \"default\"") != null;
            if (!unsure and std.mem.indexOf(u8, detail, "the set has no vector_store \"default\"") == null) return error.OtherDetail;
            break :said unsure;
        };
        inline for (.{ "", "-wal" }) |suffix| d.tmp.dir.rename("away.zova" ++ suffix, d.tmp.dir, "i.zova" ++ suffix, io) catch |err| if (suffix.len == 0 or err != error.FileNotFound) return err;
        if (said) |unsure| if (try hasStore(main, "default")) {
            if (!unsure) return error.SaidForCertain;
            kept += 1;
        };
        if (result.exited == 8) return kept;
    }
    return error.SweepTooLong;
}

test "#930: a relocation that cannot tell whether an unbind finished says so" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    try testing.expect(try unsureOfUnbind() != 0);
}

test "#930 mutation relocate-unlisted-certain: it says that the set has no such store" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("relocate-unlisted-certain");
    defer setMutation("");
    try testing.expectError(error.SaidForCertain, unsureOfUnbind());
}
