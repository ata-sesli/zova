//! What only reads a database changes none of its files, also after a crash and
//! as the last to close it (#938). Built with CWAL's test hooks (build.zig:
//! test-cwal-membership).

const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const lost_commit = @import("database_lost_commit_tests.zig");
const membership = @import("database_cwal_membership_tests.zig");

const testing = std.testing;
const Database = zova.Database;
const Set = lost_commit.Set;
const all = lost_commit.all;
const names = lost_commit.names;

const commits = [_]u8{ all, 6, 9, all };

/// Every database file and WAL.
fn expectSame(before: anytype, after: @TypeOf(before)) !void {
    for (before, after, 0..) |x, y, i| {
        errdefer std.debug.print("{s}{s}\n", .{ names[i / 2], if (i % 2 == 0) "" else ", its WAL" });
        try testing.expectEqual(x == null, y == null);
        if (x) |bytes| try testing.expect(std.mem.eql(u8, bytes, y.?));
    }
}

/// Opens read-only, reads every commit and closes last.
fn readAndClose(set: *Set) !void {
    var db = try Database.openWithOptions(set.main, .{ .read_only = true });
    defer db.deinit();
    try lost_commit.expectIn(&db, &commits, all);
}

test "#938: a read-only handle that closes last leaves every file as it was" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| {
        errdefer std.debug.print("replicated {}\n", .{replicated});
        var set: Set = undefined;
        try set.init(&commits, replicated);
        defer set.deinit();
        const before = try set.readAll();
        defer lost_commit.freeAll(before);
        // After the crash, and after a reader closed.
        for (0..2) |_| {
            try readAndClose(&set);
            const after = try set.readAll();
            defer lost_commit.freeAll(after);
            try expectSame(before, after);
        }
        // The next writer copies the WALs when it closes last.
        try set.expectCommits(&commits);
        if (!replicated) for (0..names.len) |file| {
            var buf: [32]u8 = undefined;
            const wal = try set.read(try set.walName(&buf, file)) orelse continue;
            defer testing.allocator.free(wal);
            try testing.expectEqual(0, wal.len);
        };
        try readAndClose(&set);
    }
}

/// The files in the set's directory, but for `-cwal-` ones.
fn fileCount(set: *Set) !usize {
    var dir = try set.d.tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer dir.close(testing.io);
    var files = dir.iterate();
    var count: usize = 0;
    while (try files.next(testing.io)) |file| {
        if (std.mem.indexOf(u8, file.name, "-cwal-") == null) count += 1;
    }
    return count;
}

test "#938: no WAL is left beside a database that was closed cleanly, nor beside a copy" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init(&commits, false);
    defer set.deinit();
    try set.expectCommits(&commits);
    try testing.expectEqual(names.len, try fileCount(&set));
    try readAndClose(&set);
    try testing.expectEqual(names.len, try fileCount(&set));
    var db = try membership.openWaiting(set.main);
    defer db.deinit();
    const open = try fileCount(&set);
    try db.backupTo(try set.d.path("copy.zova"), .{});
    try testing.expectEqual(open + names.len, try fileCount(&set));
    try db.compactTo(try set.d.path("compact.zova"), .{});
    try testing.expectEqual(open + 2 * names.len, try fileCount(&set));
}

test "#938: a store file that is replaced after a read-only handle closed last is refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init(&commits, false);
    defer set.deinit();
    const older = (try set.read(names[2])).?;
    defer testing.allocator.free(older);
    try readAndClose(&set);
    try @import("zova_test_support.zig").testingNextFileTime();
    try set.d.tmp.dir.writeFile(testing.io, .{ .sub_path = names[2], .data = older });
    try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
    const detail = zova.takeErrorDetail(error.CommitSetNeedsRepair) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, detail, "b.zova was changed or replaced outside Zova") != null);
}

test "#938 mutation reader-checkpoints: a read-only handle changes the files when it closes last" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init(&commits, false);
    defer set.deinit();
    const before = try set.readAll();
    defer lost_commit.freeAll(before);
    membership.setMutation("reader-checkpoints");
    defer membership.setMutation("");
    try readAndClose(&set);
    const after = try set.readAll();
    defer lost_commit.freeAll(after);
    try testing.expect(std.meta.isError(expectSame(before, after)));
}
