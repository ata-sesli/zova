//! What only reads a database changes none of its files, also after a crash and
//! as the last to close it (#938). Built with CWAL's test hooks (build.zig:
//! test-cwal-membership).

const std = @import("std");
const builtin = @import("builtin");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const lost_commit = @import("database_lost_commit_tests.zig");
const membership = @import("database_cwal_membership_tests.zig");
const test_child = @import("test_child.zig");
const cwal = @import("cwal/cwal.zig");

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

// ---------------------------------------------------------------------------
// Salvage: `zova.UnchangedSource`
// ---------------------------------------------------------------------------

/// Every file below the set's directory with its bytes.
const Snapshot = struct {
    files: std.StringArrayHashMapUnmanaged([]u8) = .empty,

    fn take(set: *Set) !Snapshot {
        var snapshot: Snapshot = .{};
        errdefer snapshot.deinit();
        var dir = try set.d.tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
        defer dir.close(testing.io);
        var walker = try dir.walk(testing.allocator);
        defer walker.deinit();
        while (try walker.next(testing.io)) |entry| {
            if (entry.kind != .file) continue;
            const name = try testing.allocator.dupe(u8, entry.path);
            errdefer testing.allocator.free(name);
            // As Zova writes the names in its own directories.
            std.mem.replaceScalar(u8, name, std.fs.path.sep, '/');
            const bytes = try dir.readFileAlloc(testing.io, name, testing.allocator, .limited(16 << 20));
            errdefer testing.allocator.free(bytes);
            try snapshot.files.put(testing.allocator, name, bytes);
        }
        return snapshot;
    }

    fn deinit(snapshot: *Snapshot) void {
        for (snapshot.files.keys(), snapshot.files.values()) |name, bytes| {
            testing.allocator.free(name);
            testing.allocator.free(bytes);
        }
        snapshot.files.deinit(testing.allocator);
    }

    fn expectNow(snapshot: *const Snapshot, set: *Set) !void {
        var now = try take(set);
        defer now.deinit();
        for (now.files.keys(), now.files.values()) |name, bytes| {
            errdefer std.debug.print("{s}\n", .{name});
            try testing.expect(std.mem.eql(u8, bytes, snapshot.files.get(name) orelse return error.TestUnexpectedResult));
        }
        try testing.expectEqual(snapshot.files.count(), now.files.count());
    }
};

/// A set open as `zova salvage` opens it.
const Salvage = struct {
    unchanged: zova.UnchangedSource,
    db: Database,
    refused: bool,

    fn open(salvage: *Salvage, set: *Set) !void {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var copies = std.testing.tmpDir(.{});
        defer copies.cleanup();
        const dir = buffer[0..try copies.dir.realPathFile(testing.io, ".", &buffer)];
        const new = try std.fmt.allocPrint(testing.allocator, "{s}-copies", .{dir});
        defer testing.allocator.free(new);
        salvage.unchanged = .{};
        errdefer salvage.unchanged.end();
        try salvage.unchanged.begin(set.main, new);
        // No other program has the set open.
        try testing.expect(salvage.unchanged.files != null);
        salvage.refused = false;
        salvage.db = Database.openWithOptions(set.main, .{ .read_only = true }) catch |err| blk: {
            errdefer std.debug.print("{t}: {s}\n", .{ err, zova.takeErrorDetail(err) orelse "" });
            salvage.refused = true;
            break :blk try Database.openRefusedCwalSetForSalvageWithExtensions(set.main, .{});
        };
        errdefer salvage.db.deinit();
        try testing.expect(try salvage.unchanged.opened());
    }

    fn close(salvage: *Salvage) void {
        salvage.db.deinit();
        salvage.unchanged.end();
    }
};

/// Another program opens the set, and reads it.
fn openElsewhere(main: [:0]const u8, wait_ms: [:0]const u8) !void {
    const wait = try std.fmt.parseInt(u32, wait_ms, 10);
    cwal.test_delay.least_wait_ms = wait;
    for ([_]bool{ true, false }) |read_only| {
        var db = Database.openWithOptions(main, .{ .read_only = read_only, .busy_timeout_ms = wait }) catch |err| test_child.exit(if (err == error.Busy) 1 else 2);
        db.deinit();
    }
    test_child.exit(0);
}

fn expectElsewhere(set: *Set, expected: u8) !void {
    var child = try test_child.spawn(openElsewhere, .{ set.main, "50" }, .{});
    try testing.expectEqual(test_child.Result{ .exited = expected }, try child.wait());
}

/// Salvage's open changes no file, holds every other program off, and reads
/// what the usual open reads.
fn expectUnchanged(set: *Set, masks: []const u8, files: usize) !void {
    var before = try Snapshot.take(set);
    defer before.deinit();
    for ([_]bool{ false, true }) |elsewhere| {
        var salvage: Salvage = undefined;
        try salvage.open(set);
        {
            defer salvage.close();
            try testing.expect(!salvage.refused);
            try lost_commit.expectIn(&salvage.db, masks, files);
            if (elsewhere) try expectElsewhere(set, 1);
            try lost_commit.expectIn(&salvage.db, masks, files);
        }
        // The other program may have made the lock files that it needs.
        if (elsewhere) try expectDataFiles(&before, set) else try before.expectNow(set);
    }
}

fn expectDataFiles(before: *const Snapshot, set: *Set) !void {
    for (before.files.keys(), before.files.values()) |name, bytes| {
        errdefer std.debug.print("{s}\n", .{name});
        const now = (try set.read(name)) orelse return error.TestUnexpectedResult;
        defer testing.allocator.free(now);
        try testing.expect(std.mem.eql(u8, bytes, now));
    }
}

test "#938: salvage changes no file of a set after a crash" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| {
        errdefer std.debug.print("replicated {}\n", .{replicated});
        var set: Set = undefined;
        try set.init(&commits, replicated);
        defer set.deinit();
        try expectUnchanged(&set, &commits, all);
        try expectElsewhere(&set, 0);
        try set.expectCommits(&commits);
        // Closed cleanly.
        try expectUnchanged(&set, &commits, all);
    }
}

test "#938: salvage leaves an interrupted commit where it is, and does not read it" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| {
        errdefer std.debug.print("replicated {}\n", .{replicated});
        var set: Set = undefined;
        try set.init(&commits, replicated);
        defer set.deinit();
        testing.allocator.free(try set.damage(2, .cut));
        try expectUnchanged(&set, commits[0 .. commits.len - 1], all);
        // The next usual open takes it back.
        var before = try Snapshot.take(&set);
        defer before.deinit();
        try set.expectCommits(commits[0 .. commits.len - 1]);
        try testing.expect(std.meta.isError(before.expectNow(&set)));
    }
}

test "#938: salvage changes no file of a set without the files that Zova keeps beside it" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init(&commits, false);
    defer set.deinit();
    for (names) |name| for ([_][]const u8{ "-shm", "-cwal-own", "-cwal-mgate", "-cwal-gate", "-cwal-alive", "-cwal-lock", "-cwal-snap" }) |suffix| {
        var buf: [64]u8 = undefined;
        set.d.tmp.dir.deleteFile(testing.io, try std.fmt.bufPrint(&buf, "{s}{s}", .{ name, suffix })) catch |err| if (err != error.FileNotFound) return err;
    };
    try expectUnchanged(&set, &commits, all);
    try set.expectCommits(&commits);
}

test "#938: salvage changes no file of a set that no open accepts" {
    if (!cwal_set.available) return error.SkipZigTest;
    // The last but one commit of the file is lost too. In the second case only
    // the older commits in the other WALs show it.
    for ([_]struct { []const u8, usize }{ .{ &commits, 2 }, .{ &.{ all, all, 7 }, 3 } }) |case| {
        const masks, const file = case;
        errdefer std.debug.print("without the WAL of {s}\n", .{names[file]});
        var set: Set = undefined;
        try set.init(masks, false);
        defer set.deinit();
        testing.allocator.free(try set.damage(file, .deleted));
        var before = try Snapshot.take(&set);
        defer before.deinit();
        var salvage: Salvage = undefined;
        try salvage.open(&set);
        {
            defer salvage.close();
            try testing.expect(salvage.refused);
            try lost_commit.expectIn(&salvage.db, masks, all & ~(@as(usize, 1) << @intCast(file)));
            try expectElsewhere(&set, 1);
            try before.expectNow(&set);
        }
        try expectDataFiles(&before, &set);
    }
}

test "#938: salvage changes no file of a set that lacks a store" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init(&commits, false);
    defer set.deinit();
    try set.d.tmp.dir.deleteFile(testing.io, names[1]);
    var before = try Snapshot.take(&set);
    defer before.deinit();
    var salvage: Salvage = undefined;
    try salvage.open(&set);
    defer salvage.close();
    try testing.expect(salvage.refused);
    try lost_commit.expectIn(&salvage.db, &commits, all & ~@as(usize, 2));
    try before.expectNow(&set);
}

test "#938: salvage opens a set that another program has open the usual way" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init(&commits, false);
    defer set.deinit();
    var db = try membership.openWaiting(set.main);
    defer db.deinit();
    var unchanged: zova.UnchangedSource = .{};
    defer unchanged.end();
    const copies = try set.d.path("copies");
    // At once: it does not wait for a program that stays.
    const began = cwal.os.monotonicNs();
    try unchanged.begin(set.main, copies);
    try testing.expect(cwal.os.monotonicNs() - began < 5 * std.time.ns_per_s);
    try testing.expectEqual(null, unchanged.files);
    try testing.expectError(error.FileNotFound, set.d.tmp.dir.access(testing.io, "copies", .{}));
}

test "#938: salvage gives up on a set of which another program has one store open" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init(&commits, false);
    defer set.deinit();
    var store = try @import("sqlite.zig").Database.openWithFlags(try set.d.path(names[1]), .read_only);
    defer store.deinit();
    try store.exec("begin; select * from x");
    var before = try Snapshot.take(&set);
    defer before.deinit();
    var unchanged: zova.UnchangedSource = .{};
    defer unchanged.end();
    const began = cwal.os.monotonicNs();
    try unchanged.begin(set.main, try set.d.path("copies"));
    if (Database.openWithOptions(set.main, .{ .read_only = true })) |opened| {
        var db = opened;
        db.deinit();
        return error.TestUnexpectedResult;
    } else |_| {}
    try testing.expect(cwal.os.monotonicNs() - began < 5 * std.time.ns_per_s);
    try testing.expect(!try unchanged.opened());
    unchanged.end();
    try before.expectNow(&set);
}

/// Dies with one transaction prepared.
fn prepareDie(main: [:0]const u8, _: [:0]const u8) !void {
    var db = try membership.openWaiting(main);
    try db.beginPreparable(.{ .writes = &.{.main} });
    try db.exec("insert into main.x values (100)");
    _ = try db.prepareTransaction(@splat(9));
    test_child.exit(7);
}

test "#938: salvage changes no file of a set with a prepared transaction" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| {
        errdefer std.debug.print("replicated {}\n", .{replicated});
        var set: Set = undefined;
        try set.init(&commits, replicated);
        defer set.deinit();
        var child = try test_child.spawn(prepareDie, .{ set.main, "" }, .{});
        try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
        try expectUnchanged(&set, &commits, all);
        var db = try membership.openWaiting(set.main);
        defer db.deinit();
        const prepared = try db.preparedTransactions(testing.allocator);
        defer testing.allocator.free(prepared);
        try testing.expectEqual(1, prepared.len);
    }
}

/// Dies with commits 5 to 7: 5 in a segment, 6 in the archives, 7 in the WALs.
fn replicateDie(main: [:0]const u8, _: [:0]const u8) !void {
    var db = try membership.openWaiting(main);
    try db.acknowledge("standby", .{ .history_id = (try db.historyPosition()).history_id, .k = 0 }, .{ .history_id = (try db.historyPosition()).history_id, .k = 0 });
    for (5..8) |value| {
        var buf: [250]u8 = undefined;
        try db.exec(try std.fmt.bufPrintSentinel(&buf, "begin; insert into main.x values ({0d}); insert into vector_store.x values ({0d}); insert into vector_store_b.x values ({0d}); insert into vector_store_c.x values ({0d}); commit", .{value}, 0));
        if (value == 5) _ = try cwal_set.replicationCut(db.cwal_conn.?);
        if (value == 6) _ = try db.checkpoint(.truncate);
    }
    test_child.exit(7);
}

test "#938: salvage reads what a set keeps for its standbys, and changes none of it" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init(&commits, true);
    defer set.deinit();
    var child = try test_child.spawn(replicateDie, .{ set.main, "" }, .{});
    try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
    {
        // An append that a crash stopped.
        var dir = try set.d.tmp.dir.openDir(testing.io, names[0] ++ "-repl", .{ .iterate = true });
        defer dir.close(testing.io);
        var segments: usize = 0;
        var archives: usize = 0;
        var entries = dir.iterate();
        while (try entries.next(testing.io)) |entry| {
            if (std.mem.startsWith(u8, entry.name, "archive-")) archives += 1;
            if (!std.mem.startsWith(u8, entry.name, "segment-")) continue;
            segments += 1;
            var file = try dir.openFile(testing.io, entry.name, .{ .mode = .read_write });
            defer file.close(testing.io);
            try file.writePositionalAll(testing.io, "torn", (try file.stat(testing.io)).size);
        }
        try testing.expect(segments > 0 and archives > 0);
    }
    try expectUnchanged(&set, &(commits ++ [_]u8{ all, all, all }), all);
    var before = try Snapshot.take(&set);
    defer before.deinit();
    var statuses: [2]Database.ReplicationStatus = undefined;
    {
        var salvage: Salvage = undefined;
        try salvage.open(&set);
        defer salvage.close();
        statuses[0] = try salvage.db.replicationStatus(testing.allocator);
    }
    try before.expectNow(&set);
    var db = try Database.openWithOptions(set.main, .{ .read_only = true });
    defer db.deinit();
    statuses[1] = try db.replicationStatus(testing.allocator);
    try testing.expect(statuses[0].enabled and statuses[0].retained_bytes > 0 and statuses[0].copy_lag_bytes > 0);
    try testing.expectEqual(statuses[1], statuses[0]);
}

test "#938: salvage reads its own copy of a segment or an archive that it changed" {
    if (!cwal_set.available) return error.SkipZigTest;
    const os = cwal.os;
    var set: Set = undefined;
    try set.init(&commits, true);
    defer set.deinit();
    var child = try test_child.spawn(replicateDie, .{ set.main, "" }, .{});
    try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
    var before = try Snapshot.take(&set);
    defer before.deinit();
    {
        var salvage: Salvage = undefined;
        try salvage.open(&set);
        defer salvage.close();
        const sizeOf = struct {
            fn sizeOf(path: [:0]const u8, flags: os.OpenFlags) !i64 {
                const fd = try os.open(path, flags);
                defer os.close(fd);
                return os.fileSize(fd).?;
            }
        }.sizeOf;
        var found: usize = 0;
        for (before.files.keys(), before.files.values()) |name, bytes| {
            if (std.mem.indexOf(u8, name, "segment-") == null and std.mem.indexOf(u8, name, "archive-") == null) continue;
            errdefer std.debug.print("{s}\n", .{name});
            found += 1;
            const path = try set.d.path(name);
            const moved = try set.d.path(try std.fmt.allocPrint(set.d.arena.allocator(), "{s}-repl/segment-{d:0>20}", .{ names[0], 1000 + found }));
            const size: i64 = @intCast(bytes.len);
            try testing.expectEqual(size, try sizeOf(path, .{}));
            // Renamed, and another file in its place.
            try os.rename(path, moved);
            try testing.expectEqual(size, try sizeOf(moved, .{}));
            try testing.expectError(error.NotFound, sizeOf(path, .{}));
            try testing.expectEqual(0, try sizeOf(path, .{ .access = .read_write, .create = true }));
            try testing.expectEqual(0, try sizeOf(path, .{}));
            // Cut to nothing.
            try testing.expectEqual(0, try sizeOf(moved, .{ .access = .read_write, .truncate = true }));
            try testing.expectEqual(0, try sizeOf(moved, .{}));
        }
        try testing.expect(found > 4);
    }
    try before.expectNow(&set);
}

fn walCount(dir: []const u8) !usize {
    var copies = try std.Io.Dir.cwd().openDir(testing.io, dir, .{ .iterate = true });
    defer copies.close(testing.io);
    var count: usize = 0;
    var entries = copies.iterate();
    while (try entries.next(testing.io)) |entry| count += @intFromBool(std.mem.endsWith(u8, entry.name, "wal"));
    return count;
}

test "#938: salvage copies each file once" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| {
        errdefer std.debug.print("replicated {}\n", .{replicated});
        var set: Set = undefined;
        try set.init(&commits, replicated);
        defer set.deinit();
        var salvage: Salvage = undefined;
        try salvage.open(&set);
        defer salvage.close();
        try testing.expectEqual(names.len, try walCount(salvage.unchanged.files.?.dir));
    }
}

// On Windows the delete of a file that is open waits for more than a second.
test "#938: a second connection of salvage leaves the WAL that the first one has open" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| {
        errdefer std.debug.print("replicated {}\n", .{replicated});
        var set: Set = undefined;
        try set.init(&commits, replicated);
        defer set.deinit();
        // Closed cleanly: no WAL has a commit.
        try set.expectCommits(&commits);
        var salvage: Salvage = undefined;
        try salvage.open(&set);
        defer salvage.close();
        try lost_commit.expectIn(&salvage.db, &commits, all);
        const copies = salvage.unchanged.files.?.dir;
        try testing.expectEqual(names.len, try walCount(copies));
        for (names) |name| {
            errdefer std.debug.print("{s}\n", .{name});
            var second = try zova.openSqliteReadOnly(try set.d.path(name));
            try second.exec("select * from x");
            second.deinit();
            try testing.expectEqual(names.len, try walCount(copies));
        }
        try lost_commit.expectIn(&salvage.db, &commits, all);
    }
}

test "#938: salvage says where it cannot copy to, and changes nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init(&commits, false);
    defer set.deinit();
    var before = try Snapshot.take(&set);
    defer before.deinit();
    const copies = try set.d.path("missing/copies");
    var unchanged: zova.UnchangedSource = .{};
    defer unchanged.end();
    try testing.expectError(error.CantOpen, unchanged.begin(set.main, copies));
    const detail = zova.takeErrorDetail(error.CantOpen) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, detail, copies) != null);
    try before.expectNow(&set);
}

test "#938: salvage of a set in a folder that is named like one of Zova's own" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "201-repl", "201-prep" }) |folder| for ([_]bool{ false, true }) |replicated| {
        errdefer std.debug.print("{s}, replicated {}\n", .{ folder, replicated });
        var set: Set = undefined;
        try set.initIn(try .in(folder), &commits, replicated);
        defer set.deinit();
        var child = try test_child.spawn(prepareDie, .{ set.main, "" }, .{});
        try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
        // And something else in the set's own folder.
        try set.d.tmp.dir.createDirPath(testing.io, names[0] ++ "-prep/notes");
        try set.d.tmp.dir.writeFile(testing.io, .{ .sub_path = names[0] ++ "-prep/notes/a.txt", .data = "a" });
        try expectUnchanged(&set, &commits, all);
    };
}

test "#938: other users cannot read the copies" {
    if (!cwal_set.available or builtin.os.tag == .windows) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init(&commits, false);
    defer set.deinit();
    var salvage: Salvage = undefined;
    try salvage.open(&set);
    defer salvage.close();
    const stat = try std.Io.Dir.cwd().statFile(testing.io, salvage.unchanged.files.?.dir, .{});
    try testing.expectEqual(0o700, stat.permissions.toMode() & 0o777);
}

/// No file can get longer than `most`, as on a full disk.
fn copyWithoutSpace(main: [:0]const u8, copies: [:0]const u8, most: u32) !void {
    if (builtin.os.tag == .windows) unreachable;
    const c = std.c;
    const action: c.Sigaction = .{ .handler = .{ .handler = c.SIG.IGN }, .mask = std.mem.zeroes(c.sigset_t), .flags = 0 };
    _ = c.sigaction(.XFSZ, &action, null);
    try std.posix.setrlimit(.FSIZE, .{ .cur = most, .max = most });
    var unchanged: zova.UnchangedSource = .{};
    unchanged.begin(main, copies) catch |err| test_child.exit(if (err == error.CantOpen) 9 else 2);
    test_child.exit(3);
}

test "#938: salvage without space for the copies says so, changes nothing and leaves none of them" {
    if (!cwal_set.available or builtin.os.tag == .windows) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init(&commits, false);
    defer set.deinit();
    var before = try Snapshot.take(&set);
    defer before.deinit();
    // Nothing of the first copy fits, or a part.
    for ([_]u32{ 0, 5000 }) |most| {
        errdefer std.debug.print("{d} bytes\n", .{most});
        var child = try test_child.spawn(copyWithoutSpace, .{ set.main, try set.d.path("copies"), most }, .{});
        try testing.expectEqual(test_child.Result{ .exited = 9 }, try child.wait());
        try testing.expectError(error.FileNotFound, set.d.tmp.dir.access(testing.io, "copies", .{}));
        try before.expectNow(&set);
    }
}

fn copiesOf(set: *Set, name: []const u8) ![:0]const u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buffer[0..try set.d.tmp.dir.realPathFile(testing.io, ".", &buffer)];
    return std.fs.path.joinZ(set.d.arena.allocator(), &.{ dir, name });
}

/// `zova salvage` in another program, and what it does after `UnchangedSource`
/// gave up. Ends with 0, or 3 if the set stayed busy.
fn salvageElsewhere(main: [:0]const u8, copies: [:0]const u8, mutation: [:0]const u8, least_wait_ms: u32) !void {
    if (least_wait_ms != 0) cwal.test_delay.least_wait_ms = least_wait_ms;
    if (mutation.len != 0) membership.setMutation(mutation);
    var unchanged: zova.UnchangedSource = .{};
    unchanged.begin(main, copies) catch |err| test_child.exit(if (err == error.Busy) 3 else 2);
    while (true) {
        const opened = Database.openWithOptions(main, .{ .read_only = true });
        if (unchanged.opened() catch |err| test_child.exit(if (err == error.Busy) 3 else 2)) {
            var db = try opened;
            try lost_commit.expectIn(&db, commits[0 .. commits.len - 1], all);
            db.deinit();
            break;
        }
        if (opened) |database| {
            var db = database;
            db.deinit();
        } else |_| {}
        unchanged.end();
    }
    unchanged.end();
    test_child.exit(0);
}

/// Salvage with a relative name for the copies. The current directory is
/// another one when they are deleted. The set's stores have relative names
/// too, so it stays the same until the set is closed.
fn salvageThenMove(main: [:0]const u8, copies: [:0]const u8, elsewhere: [:0]const u8) !void {
    var unchanged: zova.UnchangedSource = .{};
    try unchanged.begin(main, copies);
    try testing.expect(unchanged.files != null);
    var db = try Database.openWithOptions(main, .{ .read_only = true });
    try testing.expect(try unchanged.opened());
    try testing.expectEqual(names.len, try walCount(copies));
    try lost_commit.expectIn(&db, commits[0 .. commits.len - 1], all);
    db.deinit();
    try std.process.setCurrentPath(testing.io, elsewhere);
    unchanged.end();
    test_child.exit(7);
}

test "#938: salvage with a relative name for the copies" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init(&commits, false);
    defer set.deinit();
    // The usual open takes the last commit back.
    testing.allocator.free(try set.damage(2, .cut));
    try set.d.tmp.dir.createDirPath(testing.io, "elsewhere");
    var before = try Snapshot.take(&set);
    defer before.deinit();
    const copies = try set.d.path("copies");
    try testing.expect(!std.fs.path.isAbsolute(copies));
    var child = try test_child.spawn(salvageThenMove, .{ set.main, copies, try copiesOf(&set, "elsewhere") }, .{});
    try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
    try testing.expectError(error.FileNotFound, set.d.tmp.dir.access(testing.io, "copies", .{}));
    try before.expectNow(&set);
}

/// An absolute name of `len` bytes for the copies, in a folder that exists.
fn longCopies(set: *Set, len: usize) ![:0]const u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try set.d.tmp.dir.realPathFile(testing.io, ".", &buffer)];
    const rest = len - base.len - 2;
    const fill: [255]u8 = @splat('x');
    const folder = fill[0 .. rest / 2];
    try set.d.tmp.dir.createDirPath(testing.io, folder);
    const copies = try std.fmt.allocPrintSentinel(set.d.arena.allocator(), "{s}/{s}/{s}", .{ base, folder, fill[0 .. rest - folder.len] }, 0);
    try testing.expectEqual(len, copies.len);
    return copies;
}

test "#938: salvage refuses a name for the copies that is too long" {
    // Windows itself refuses a directory name of 248 characters or more, and
    // SQLite has no buffer of a fixed size for the name there.
    if (!cwal_set.available or builtin.os.tag == .windows) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init(&commits, false);
    defer set.deinit();
    // The usual open takes the last commit back.
    testing.allocator.free(try set.damage(2, .cut));
    var before = try Snapshot.take(&set);
    defer before.deinit();
    // SQLite's limit is 512 bytes, for the longest name in the directory.
    const longest = 512 - "/30-journal".len;
    // The first one is too long for SQLite's buffer.
    for ([_]usize{ 520, longest + 1 }) |len| {
        errdefer std.debug.print("{d} bytes\n", .{len});
        const copies = try longCopies(&set, len);
        var unchanged: zova.UnchangedSource = .{};
        defer unchanged.end();
        if (unchanged.begin(set.main, copies)) |_| {
            var db = try Database.openWithOptions(set.main, .{ .read_only = true });
            db.deinit();
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.CantOpen, err);
        try testing.expect(std.mem.indexOf(u8, zova.takeErrorDetail(error.CantOpen).?, copies) != null);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, copies, .{}));
        try before.expectNow(&set);
    }
    const copies = try longCopies(&set, longest);
    {
        var unchanged: zova.UnchangedSource = .{};
        defer unchanged.end();
        try unchanged.begin(set.main, copies);
        var db = try Database.openWithOptions(set.main, .{ .read_only = true });
        defer db.deinit();
        try testing.expect(try unchanged.opened());
        try testing.expectEqual(names.len, try walCount(copies));
        try lost_commit.expectIn(&db, commits[0 .. commits.len - 1], all);
    }
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, copies, .{}));
    try before.expectNow(&set);
}

/// Without the files that say who has the set open.
fn removeLockFiles(set: *Set) !void {
    for ([_][]const u8{ "-cwal-gate", "-cwal-alive", "-cwal-lock", "-cwal-snap" }) |suffix| {
        var buf: [64]u8 = undefined;
        set.d.tmp.dir.deleteFile(testing.io, try std.fmt.bufPrint(&buf, "{s}{s}", .{ names[0], suffix })) catch |err| if (err != error.FileNotFound) return err;
    }
}

test "#938: a second salvage waits for the first, and changes nothing either" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][:0]const u8{ "", "salvage-gives-up" }) |mutation| for ([_]bool{ false, true }) |bare| {
        errdefer std.debug.print("mutation \"{s}\", without lock files {}\n", .{ mutation, bare });
        var set: Set = undefined;
        try set.init(&commits, false);
        defer set.deinit();
        // The usual open takes the last commit back.
        testing.allocator.free(try set.damage(2, .cut));
        if (bare) try removeLockFiles(&set);
        var before = try Snapshot.take(&set);
        defer before.deinit();
        var salvage: Salvage = undefined;
        try salvage.open(&set);
        var closed = false;
        defer if (!closed) salvage.close();
        var second = try test_child.spawn(salvageElsewhere, .{ set.main, try copiesOf(&set, "copies"), mutation, 0 }, .{});
        try testing.expect(!try second.endsWithin(700));
        closed = true;
        salvage.close();
        try testing.expectEqual(test_child.Result{ .exited = 0 }, try second.wait());
        if (mutation.len == 0) try before.expectNow(&set) else try testing.expect(std.meta.isError(expectDataFiles(&before, &set)));
    };
}

test "#938: salvages that start together change nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |bare| {
        errdefer std.debug.print("without lock files {}\n", .{bare});
        var set: Set = undefined;
        try set.init(&commits, false);
        defer set.deinit();
        testing.allocator.free(try set.damage(2, .cut));
        if (bare) try removeLockFiles(&set);
        var before = try Snapshot.take(&set);
        defer before.deinit();
        for (0..25) |round| {
            errdefer std.debug.print("round {d}\n", .{round});
            var children: [3]test_child.Child = undefined;
            for (&children, [_][]const u8{ "copies1", "copies2", "copies3" }) |*child, copies| child.* = try test_child.spawn(salvageElsewhere, .{ set.main, try copiesOf(&set, copies), "", 0 }, .{});
            var ends: [3]test_child.Result = undefined;
            for (&children, &ends) |*child, *end| end.* = try child.wait();
            for (ends) |end| try testing.expectEqual(test_child.Result{ .exited = 0 }, end);
            try before.expectNow(&set);
        }
    }
}

test "#938: salvage ends as busy if another one does not end" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |bare| {
        errdefer std.debug.print("without lock files {}\n", .{bare});
        var set: Set = undefined;
        try set.init(&commits, false);
        defer set.deinit();
        testing.allocator.free(try set.damage(2, .cut));
        if (bare) try removeLockFiles(&set);
        var before = try Snapshot.take(&set);
        defer before.deinit();
        var salvage: Salvage = undefined;
        try salvage.open(&set);
        defer salvage.close();
        var second = try test_child.spawn(salvageElsewhere, .{ set.main, try copiesOf(&set, "copies"), "", 300 }, .{});
        try testing.expectEqual(test_child.Result{ .exited = 3 }, try second.wait());
        try before.expectNow(&set);
    }
}

test "#938 mutation salvage-in-place: salvage takes the interrupted commit out of the files" {
    if (!cwal_set.available) return error.SkipZigTest;
    if (!cwal.hooks) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init(&commits, false);
    defer set.deinit();
    testing.allocator.free(try set.damage(2, .cut));
    var before = try Snapshot.take(&set);
    defer before.deinit();
    membership.setMutation("salvage-in-place");
    defer membership.setMutation("");
    var unchanged: zova.UnchangedSource = .{};
    defer unchanged.end();
    try unchanged.begin(set.main, try set.d.path("copies"));
    var db = try Database.openWithOptions(set.main, .{ .read_only = true });
    db.deinit();
    try testing.expect(std.meta.isError(expectDataFiles(&before, &set)));
}

test "#938 mutation salvage-unlocked: another program changes the set that salvage reads" {
    if (!cwal_set.available) return error.SkipZigTest;
    if (!cwal.hooks) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init(&commits, false);
    defer set.deinit();
    membership.setMutation("salvage-unlocked");
    defer membership.setMutation("");
    var salvage: Salvage = undefined;
    try salvage.open(&set);
    defer salvage.close();
    try expectElsewhere(&set, 0);
}
