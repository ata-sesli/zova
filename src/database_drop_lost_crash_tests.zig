//! `Database.dropLostStores` (#630) ended at every step by a kill or a power
//! loss, after commits that a crash interrupted, and with its safeguards
//! turned off (mutations). Runs in the membership suite, whose build has the
//! CWAL test hooks. What the call accepts and refuses:
//! database_drop_lost_tests.zig.

const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const repl_state = if (cwal_set.available) @import("cwal/repl_state.zig") else struct {};
const node_state = if (cwal_set.available) @import("cwal/node_state.zig") else struct {};
const history_fx = @import("replication_history_tests.zig");
const source_fx = @import("replication_source_tests.zig");
const filesystem = @import("database/filesystem.zig");
const drop_tests = @import("database_drop_lost_tests.zig");
const test_child = @import("test_child.zig");
const Crash = @import("database_relocate_crash_tests.zig").Crash;
const Set = drop_tests.Set;

const Database = zova.Database;
const testing = std.testing;
const a = testing.allocator;
const images = drop_tests.images;
const objects = drop_tests.objects;

/// Child: the removal of `images`.
fn dropImages(main: [:0]const u8) !void {
    var dropped = try Database.dropLostStores(std.heap.c_allocator, main, &.{images}, .{ .confirm_data_loss = true });
    dropped.deinit(std.heap.c_allocator);
}

/// Child: one commit of main and both stores, then death.
fn commitAllAndDie(main: [:0]const u8) !void {
    var db = try Database.open(main);
    try db.begin();
    try db.exec("insert into t values (2)");
    _ = try db.putObject("late");
    try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("w", .{ .dimensions = 2, .metric = .l2 });
    try db.commit();
    test_child.exit(7);
}

fn commitThenDie(set: *Set) !void {
    var child = try test_child.spawn(commitAllAndDie, .{set.main}, .{});
    try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
}

fn deleteAny(set: *Set, name: []const u8) !void {
    set.tmp.dir.deleteFile(testing.io, name) catch |err| if (err != error.FileNotFound) return err;
}

fn loseImages(set: *Set) !void {
    try drop_tests.delete(set, "stores/images.zova");
    try deleteAny(set, "stores/images.zova-wal");
    try deleteAny(set, "stores/images.zova-shm");
}

/// Whether main still lists `images`, read by plain SQLite through its WAL.
fn listed(set: *Set) !bool {
    var db = try zova.openSqliteReadOnly(set.main);
    defer db.deinit();
    var stmt = try db.prepare("select count(*) from _zova_bound_stores where name = 'images'");
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0) == 1;
}

/// The set without `images` holds the commit of `commitAllAndDie` whole
/// (`late`) or not at all.
fn expectWhole(set: *Set, late: bool) !void {
    try drop_tests.expectLeft(set, &.{objects}, if (late) 2 else 1);
    var db = try Database.open(set.main);
    defer db.deinit();
    try testing.expectEqual(late, try db.hasObject(zova.objectId("late")));
}

/// End the removal at each CWAL event in turn. `live`: the set's last commit
/// is only in its WALs, as a crash leaves it. Every end leaves the set as it
/// was, and the same call then removes the store, or without the store.
fn sweep(crash: *Crash, live: bool, stride: usize) !void {
    var kills: usize = 0;
    var removed: usize = 0;
    var at: usize = 1;
    while (at < 2000) : (at += stride) {
        var finished = false;
        var outcomes: cwal.PowerLossOutcomes = .init(at);
        while (outcomes.next()) {
            var set = try Set.init();
            defer set.deinit();
            if (live) try commitThenDie(&set);
            try loseImages(&set);
            finished = try crash.finishesBefore(&set, at, dropImages, .{set.main});
            errdefer std.debug.print("the removal ended at event {d}\n", .{at});
            if (!finished) kills += 1;
            // Main's part of the removal can be in its WAL while the other
            // store lacks its own: recovery then takes the removal back, and
            // the open fails as before it.
            const unlisted = !try listed(&set);
            if (finished) try testing.expect(unlisted);
            if (Database.open(set.main)) |opened| {
                var db = opened;
                db.deinit();
                try testing.expect(unlisted);
                removed += @intFromBool(!finished);
            } else |_| {
                try testing.expect(!finished);
                drop_tests.drop(&set, &.{images}) catch |err| {
                    std.debug.print("the repeated call failed: {t}\n", .{err});
                    return err;
                };
            }
            try expectWhole(&set, live);
            if (finished) break;
        }
        if (finished) break;
    } else return error.TestUnexpectedResult;
    try crash.report("{d} ended removals from a {s} set, {d} of them after the commit", .{ kills, if (live) "crashed" else "closed", removed });
    try testing.expect(kills > 10 and removed > 0 and removed < kills);
}

test "a removal of a lost store killed at every CWAL event is whole or absent, and can be repeated" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |live| {
        var crash: Crash = .{};
        try sweep(&crash, live, if (live) 3 else 1);
    }
}

test "a removal of a lost store that a power loss ended is whole or absent, and can be repeated" {
    if (!cwal_set.available) return error.SkipZigTest;
    var rounds: cwal.PowerLossRounds = .init(true, "");
    while (rounds.next()) |_| for ([_]bool{ false, true }) |live| {
        var crash: Crash = .{ .seed = 7 };
        try sweep(&crash, live, 1);
    };
}

test "a removal of a lost store killed at each named step" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "drop-interrupted", "drop-committed", "drop-checkpointed" }, 0..) |point, i| {
        errdefer std.debug.print("killed at {s}\n", .{point});
        var set = try Set.init();
        defer set.deinit();
        try loseImages(&set);
        var child = try test_child.spawn(dropImages, .{set.main}, .{ .env = &.{.{ "CWAL_KILL", point }} });
        try testing.expectEqual(test_child.Result.killed, try child.wait());
        try testing.expectEqual(i == 0, try listed(&set));
        if (i == 0) try drop_tests.drop(&set, &.{images});
        try expectWhole(&set, false);
    }
}

test "a removal after a killed commit: kept if every other file has it, rolled back if one lacks it" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ true, false }) |whole| {
        var set = try Set.init();
        defer set.deinit();
        try commitThenDie(&set);
        try loseImages(&set);
        // Another part of the commit is gone too.
        if (!whole) try drop_tests.delete(&set, "objects.zova-wal");
        try drop_tests.drop(&set, &.{images});
        try expectWhole(&set, whole);
    }
}

/// Child: one commit of main and `images`.
fn commitPair(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    const vectors = try (try db.storeView(.vector, "images")).vectors();
    try db.begin();
    try db.exec("insert into t values (2)");
    try vectors.createVectorCollection("w", .{ .dimensions = 2, .metric = .l2 });
    try db.commit();
}

/// Child: the unbind of `images`.
fn unbindImages(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    try db.unbindNamedStore(.vector, "images");
}

/// Run `body` in a child that dies at `point`.
fn killedAt(set: *Set, point: []const u8, mutation: []const u8, comptime body: anytype) !void {
    var child = try test_child.spawn(body, .{set.main}, .{ .env = &.{ .{ "CWAL_MUTATE", mutation }, .{ "CWAL_KILL", point } } });
    try testing.expectEqual(test_child.Result.killed, try child.wait());
}

/// The point of a commit at which only main has it.
const only_main = "sync-m0";

/// Move the files of `images` away, or back.
fn moveImages(set: *Set, away: bool) !void {
    for ([_][]const u8{ "", "-wal" }) |suffix| {
        var buffers: [2][64]u8 = undefined;
        const here = try std.fmt.bufPrint(&buffers[0], "stores/images.zova{s}", .{suffix});
        const aside = try std.fmt.bufPrint(&buffers[1], "aside{s}", .{suffix});
        set.rename(if (away) here else aside, if (away) aside else here) catch |err| if (err != error.FileNotFound or suffix.len == 0) return err;
    }
    if (away) try deleteAny(set, "stores/images.zova-shm");
}

test "a lost store whose unbind died: removed if recovery takes the unbind back, else no longer in the set" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ only_main, "unbind-committed" }) |point| {
        errdefer std.debug.print("case unbind killed at {s}\n", .{point});
        var set = try Set.init();
        defer set.deinit();
        try killedAt(&set, point, "", unbindImages);
        try loseImages(&set);
        // Main's list, as the dead unbind left it, lacks the store.
        try testing.expect(!try listed(&set));
        const removed = drop_tests.drop(&set, &.{images});
        if (std.mem.eql(u8, point, only_main)) try removed else try testing.expectError(error.BoundStoreNotFound, removed);
        try expectWhole(&set, false);
    }
}

test "a removal that ended before its commit leaves a torn commit that an open can roll back once the store is back" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "drop-checkpoints-early,lost-checkpointed" }) |mutation| {
        errdefer std.debug.print("case mutation \"{s}\"\n", .{mutation});
        var set = try Set.init();
        defer set.deinit();
        try killedAt(&set, only_main, "", commitPair);
        try moveImages(&set, true);
        try killedAt(&set, "drop-interrupted", mutation, dropImages);
        try moveImages(&set, false);
        if (mutation.len == 0) try drop_tests.expectLeft(&set, &.{ objects, images }, 1) else try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
    }
}

/// Child: one commit of both stores, without main.
fn commitStores(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    const vectors = try (try db.storeView(.vector, "images")).vectors();
    try db.begin();
    _ = try db.putObject("both");
    try vectors.createVectorCollection("b", .{ .dimensions = 2, .metric = .l2 });
    try db.commit();
}

/// Child: a prepared transaction that holds the object store.
fn holdObjects(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    try db.beginPreparable(.{ .writes = &.{.{ .store = .{ .kind = .object, .name = "default" } }} });
    _ = try db.putObject("prepared");
    _ = try db.prepareTransaction(@splat(0x65));
}

const Torn = struct { source: bool = false, held: bool = false };

/// A commit of main and `images` that only main has, over one of both stores,
/// so that the removal must write `objects` too. The files of `images` are
/// away.
fn tornAndLost(set: *Set, torn: Torn) !void {
    if (torn.source) try replicate(set);
    try commitStores(set.main);
    if (torn.held) try holdObjects(set.main);
    try killedAt(set, only_main, "", commitPair);
    try moveImages(set, true);
}

/// The files of `images` come back after a removal that failed or died. The
/// set opens, and is as if nobody had called, or the removal is done. Whether
/// it is done.
fn doneWithStoreBack(set: *Set) !bool {
    try moveImages(set, false);
    const done = done: {
        var db = try Database.open(set.main);
        defer db.deinit();
        try testing.expect(try db.hasObject(zova.objectId("both")));
        var stores = try db.listStores(a);
        defer stores.deinit(a);
        if (stores.items.len == 1) break :done true;
        const vectors = try (try db.storeView(.vector, "images")).vectors();
        try testing.expect(try vectors.hasVectorCollection("b"));
        try testing.expect(!try vectors.hasVectorCollection("w"));
        break :done false;
    };
    // Main's half of the torn commit stays only with the removal.
    if (done) try drop_tests.expectLeft(set, &.{objects}, 2) else try drop_tests.expectLeft(set, &.{ objects, images }, 1);
    return done;
}

test "a refused removal leaves a torn commit that an open rolls back once the store is back" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |source| {
        errdefer std.debug.print("case source={}\n", .{source});
        var set = try Set.init();
        defer set.deinit();
        try tornAndLost(&set, .{ .source = source, .held = true });
        for (0..2) |_| try testing.expectError(error.Busy, drop_tests.drop(&set, &.{images}));
        try testing.expect(!try doneWithStoreBack(&set));
        if (source) try testing.expect(!try invalidated(&set));
    }
}

test "mutation lost-checkpointed: a refused removal whose close writes the torn commit is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try tornAndLost(&set, .{ .held = true });
    var child = try test_child.spawn(expectBusy, .{set.main}, .{ .env = &.{.{ "CWAL_MUTATE", "lost-checkpointed" }} });
    try testing.expectEqual(test_child.Result{ .exited = 0 }, try child.wait());
    try testing.expectError(error.CommitSetNeedsRepair, doneWithStoreBack(&set));
}

/// Child: a removal of `images` that is refused.
fn expectBusy(main: [:0]const u8) !void {
    try testing.expectError(error.Busy, dropImages(main));
}

/// Child: a removal of `images` that is refused.
fn expectRefused(main: [:0]const u8) !void {
    if (dropImages(main)) |_| return error.TestUnexpectedResult else |_| {}
}

/// Child: an open of the set, which rolls the torn commit back.
fn openOnce(main: [:0]const u8, read_only: bool) !void {
    var db = try Database.openWithOptions(main, .{ .read_only = read_only });
    db.deinit();
}

/// The files of `images` come back while a removal is stopped at `point`, and
/// another handle opens the set. It would take the torn commit for a whole
/// one, so it must wait for the removal's end.
fn openBesideRemoval(point: [:0]const u8, read_only: bool, mutation: [:0]const u8) !void {
    errdefer std.debug.print("case {s} read_only={}\n", .{ point, read_only });
    var set = try Set.init();
    defer set.deinit();
    try tornAndLost(&set, .{ .held = true });
    var dir_buffer: [128]u8 = undefined;
    const dir = try std.fmt.bufPrintSentinel(&dir_buffer, ".zig-cache/tmp/{s}", .{set.tmp.sub_path[0..]}, 0);
    var removal = try test_child.spawn(expectRefused, .{set.main}, .{ .env = &.{ .{ "CWAL_PAUSE", point }, .{ "CWAL_PAUSE_DIR", dir }, .{ "CWAL_LABEL", "r" }, .{ "CWAL_MUTATE", mutation } } });
    defer removal.kill();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    try removal.reaches(try std.fmt.bufPrint(&path_buffer, "{s}/r.{s}.reached", .{ dir, point }));
    try moveImages(&set, false);
    var other = try test_child.spawn(openOnce, .{ set.main, read_only }, .{});
    defer other.kill();
    // The mutations' runs need it to end in this time.
    for (0..if (mutation.len == 0) 1_000 else 60_000) |_| {
        if (!other.running()) return error.OpenedBesideRemoval;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    var name_buffer: [64]u8 = undefined;
    const go = try std.fmt.bufPrint(&name_buffer, "r.{s}.go", .{point});
    (try set.tmp.dir.createFile(testing.io, go, .{})).close(testing.io);
    try testing.expectEqual(test_child.Result{ .exited = 0 }, try removal.wait());
    try testing.expectEqual(test_child.Result{ .exited = 0 }, try other.wait());
    try moveImages(&set, true);
    try testing.expect(!try doneWithStoreBack(&set));
}

test "no other handle opens the set while a removal has it, nor before a refused one has closed" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][:0]const u8{ "drop-opened", "lost-closing" }) |point| for ([_]bool{ true, false }) |read_only| try openBesideRemoval(point, read_only, "");
}

test "mutations lost-shared and lost-released-early: another handle that opens the set too early is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ true, false }) |read_only| {
        try testing.expectError(error.OpenedBesideRemoval, openBesideRemoval("drop-opened", read_only, "lost-shared"));
        try testing.expectError(error.OpenedBesideRemoval, openBesideRemoval("lost-closing", read_only, "lost-released-early"));
    }
}

const Relocated = enum { torn_store, other_store, wrong_file, no_file };

/// Child: a call that a torn commit, or the missing store, refuses: a
/// relocation, or without `path` a plain open.
fn expectNotRelocated(main: [:0]const u8, kind: zova.StoreKind, name: []const u8, path: ?[:0]const u8) !void {
    const to = path orelse {
        if (Database.open(main)) |_| return error.TestUnexpectedResult else |_| return;
    };
    if (Database.relocateStores(main, &.{.{ .kind = kind, .name = name, .path = to }}, .{})) |_| return error.TestUnexpectedResult else |_| {}
}

test "a refused relocation or open leaves a torn commit that an open rolls back once the store is back" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |source| for ([_]?Relocated{ null, .torn_store, .other_store, .wrong_file, .no_file }) |case| {
        errdefer std.debug.print("case {?t} source={}\n", .{ case, source });
        var at: usize = 1;
        var kills: usize = 0;
        // Every end of the call by a kill, then the call itself.
        while (at < 2000) : (at += 1) {
            errdefer std.debug.print("killed at event {d}\n", .{at});
            var set = try Set.init();
            defer set.deinit();
            try tornAndLost(&set, .{ .source = source });
            const other = case == .other_store;
            const path: ?[:0]const u8 = if (case) |c| switch (c) {
                .torn_store => path: {
                    try set.rename("aside", "moved.zova");
                    set.rename("aside-wal", "moved.zova-wal") catch |err| if (err != error.FileNotFound) return err;
                    break :path try set.path("moved.zova");
                },
                .other_store => path: {
                    try set.rename("objects.zova", "o.zova");
                    set.rename("objects.zova-wal", "o.zova-wal") catch |err| if (err != error.FileNotFound) return err;
                    break :path try set.path("o.zova");
                },
                .wrong_file => set.objects,
                .no_file => try set.path("none.zova"),
            } else null;
            var crash: Crash = .{ .files = true };
            const finished = try crash.finishesBefore(&set, at, expectNotRelocated, .{ set.main, if (other) .object else .vector, if (other) objects.name else images.name, path });
            if (case == .torn_store) {
                try set.rename("moved.zova", "aside");
                set.rename("moved.zova-wal", "aside-wal") catch |err| if (err != error.FileNotFound) return err;
            }
            if (other) {
                try set.rename("o.zova", "objects.zova");
                set.rename("o.zova-wal", "objects.zova-wal") catch |err| if (err != error.FileNotFound) return err;
            }
            try testing.expect(!try doneWithStoreBack(&set));
            if (source) try testing.expect(!try invalidated(&set));
            if (finished) break;
            kills += 1;
        } else return error.TestUnexpectedResult;
        std.debug.print("relocation {?t} source={}: {d} ended calls\n", .{ case, source, kills });
    };
}

/// Child: the removal of `images`, one step of which fails. Exits with 9 if
/// no step was left to fail.
fn dropFailing(main: [:0]const u8) !void {
    dropImages(main) catch {};
    if (cwal.fault.failureCount() == 0) test_child.exit(9);
}

const fail_tags = [_][]const u8{ "write-wal", "write-db", "write-other", "sync-wal", "sync-db", "sync-other", "truncate", "write-marker" };

/// Every removal with one failing step. Returns how many failed or were done.
fn failSweep(torn: Torn, sticky: bool) ![2]usize {
    var ends: [2]usize = @splat(0);
    for (fail_tags) |tag| for ([_][]const u8{ "eio", "full" }) |kind| {
        if (std.mem.eql(u8, kind, "full") and !std.mem.startsWith(u8, tag, "write-")) continue;
        var at: usize = 1;
        while (at < 200) : (at += 1) {
            errdefer std.debug.print("case {s} {s} {d}, sticky={}\n", .{ tag, kind, at, sticky });
            var buffer: [16]u8 = undefined;
            var set = try Set.init();
            defer set.deinit();
            try tornAndLost(&set, torn);
            var child = try test_child.spawn(dropFailing, .{set.main}, .{ .env = &.{
                .{ "CWAL_FAIL_TAG", tag },
                .{ "CWAL_FAIL_AT", try std.fmt.bufPrint(&buffer, "{d}", .{at}) },
                .{ "CWAL_FAIL_KIND", kind },
                .{ "CWAL_FAIL_STICKY", if (sticky) "1" else "0" },
            } });
            const result = try child.wait();
            ends[@intFromBool(try doneWithStoreBack(&set))] += 1;
            if (std.meta.eql(result, .{ .exited = 9 })) break;
            try testing.expectEqual(test_child.Result{ .exited = 0 }, result);
        } else return error.TestUnexpectedResult;
    };
    return ends;
}

test "a removal with a failing write or sync is done, or leaves the set as it was with the store back" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |source| for ([_]bool{ false, true }) |sticky| {
        const ends = try failSweep(.{ .source = source }, sticky);
        std.debug.print("ended removals, source={} sticky={}: {d} as before, {d} done\n", .{ source, sticky, ends[0], ends[1] });
        try testing.expect(ends[0] > 0 and ends[1] > 0);
    };
}

test "a removal that fails leaves the proof that the lost store's file was changed" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try tornAndLost(&set, .{});
    var child = try test_child.spawn(dropFailing, .{set.main}, .{ .env = &.{ .{ "CWAL_FAIL_TAG", "write-wal" }, .{ "CWAL_FAIL_AT", "1" }, .{ "CWAL_FAIL_KIND", "eio" } } });
    try testing.expectEqual(test_child.Result{ .exited = 0 }, try child.wait());
    try moveImages(&set, false);
    const own = (try set.tmp.dir.statFile(testing.io, "stores/images.zova", .{})).mtime;
    try drop_tests.setModified(&set, "stores/images.zova", changed_time);
    try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
    try drop_tests.setModified(&set, "stores/images.zova", own);
    try moveImages(&set, true);
    try testing.expect(!try doneWithStoreBack(&set));
}

/// End the removal at each CWAL event in turn, with the store back after it.
fn backSweep(crash: *Crash, torn: Torn) !void {
    var ends: [2]usize = @splat(0);
    var at: usize = 1;
    while (at < 2000) : (at += 1) {
        errdefer std.debug.print("the removal ended at event {d}\n", .{at});
        var set = try Set.init();
        defer set.deinit();
        try tornAndLost(&set, torn);
        const finished = try crash.finishesBefore(&set, at, dropImages, .{set.main});
        const done = try doneWithStoreBack(&set);
        if (finished) {
            try testing.expect(done);
            break;
        }
        ends[@intFromBool(done)] += 1;
    } else return error.TestUnexpectedResult;
    try crash.report("source={}: {d} ended removals as before with the store back, {d} done", .{ torn.source, ends[0], ends[1] });
    try testing.expect(ends[0] > 10 and ends[1] > 0);
}

test "a removal killed at every event that changes a file is done, or leaves the set as it was with the store back" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |source| {
        var crash: Crash = .{ .files = true };
        try backSweep(&crash, .{ .source = source });
    }
}

test "a removal that a power loss ended is done, or leaves the set as it was with the store back" {
    if (!cwal_set.available) return error.SkipZigTest;
    var rounds: cwal.PowerLossRounds = .init(true, "");
    while (rounds.next()) |_| for ([_]bool{ false, true }) |source| {
        var crash: Crash = .{ .seed = 53 };
        try backSweep(&crash, .{ .source = source });
    };
}

/// Child: opens the set and closes it.
fn openOnly(main: [:0]const u8) !void {
    var db = try Database.open(main);
    db.deinit();
}

test "a removal killed half written: every end of the open that takes it back, with or without the store" {
    if (!cwal_set.available) return error.SkipZigTest;
    // `away`: that open runs before the store is back, and is refused as one
    // without the removal is.
    for ([_]bool{ false, true }) |away| {
        var crash: Crash = .{ .files = true };
        var at: usize = 1;
        while (at < 2000) : (at += 1) {
            errdefer std.debug.print("case away={}, the open ended at event {d}\n", .{ away, at });
            var set = try Set.init();
            defer set.deinit();
            try tornAndLost(&set, .{});
            try killedAt(&set, only_main, "", dropImages);
            if (away) {
                try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
                try testing.expect(!try doneWithStoreBack(&set));
                break;
            }
            try moveImages(&set, false);
            const finished = try crash.finishesBefore(&set, at, openOnly, .{set.main});
            try drop_tests.expectLeft(&set, &.{ objects, images }, 1);
            if (finished) break;
        } else return error.TestUnexpectedResult;
        try testing.expect(away or at > 10);
    }
}

test "a removal repeated after one or more killed half written removes the store" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (1..3) |dead| for ([_]bool{ false, true }) |back| {
        errdefer std.debug.print("case {d} dead removals, back={}\n", .{ dead, back });
        var set = try Set.init();
        defer set.deinit();
        try tornAndLost(&set, .{});
        for (0..dead) |_| try killedAt(&set, only_main, "", dropImages);
        if (back) {
            try testing.expect(!try doneWithStoreBack(&set));
            continue;
        }
        try dropImages(set.main);
        try testing.expect(try doneWithStoreBack(&set));
    };
}

/// Child: the removal of `objects`.
fn dropObjects(main: [:0]const u8) !void {
    var dropped = try Database.dropLostStores(std.heap.c_allocator, main, &.{objects}, .{ .confirm_data_loss = true });
    dropped.deinit(std.heap.c_allocator);
}

test "removals in a row: a dead one is taken back, a finished one before it stays" {
    if (!cwal_set.available) return error.SkipZigTest;
    const fresh: zova.LostStore = .{ .kind = .vector, .name = "fresh" };
    var set = try Set.init();
    defer set.deinit();
    const path = try set.path("fresh.zova");
    try zova.createVectorStore(path);
    try bindFresh(set.main, path);
    try commitFresh(set.main);
    try dropFinishedThenTorn(&set);
    try set.rename("aside-objects", "objects.zova");
    set.rename("aside-objects-wal", "objects.zova-wal") catch |err| if (err != error.FileNotFound) return err;
    try drop_tests.expectLeft(&set, &.{ objects, fresh }, 2);
}

/// Remove `images`, then lose `objects` with a commit that only main has, and
/// kill the removal of `objects` half written.
fn dropFinishedThenTorn(set: *Set) !void {
    try moveImages(set, true);
    try dropImages(set.main);
    try commitObjectsFresh(set.main);
    try killedAt(set, only_main, "", commitObjects);
    try set.rename("objects.zova", "aside-objects");
    set.rename("objects.zova-wal", "aside-objects-wal") catch |err| if (err != error.FileNotFound) return err;
    try deleteAny(set, "objects.zova-shm");
    try killedAt(set, only_main, "", dropObjects);
}

/// Child: one commit of `objects` and `fresh`, without main.
fn commitObjectsFresh(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    const vectors = try (try db.storeView(.vector, "fresh")).vectors();
    try db.begin();
    _ = try db.putObject("both");
    try vectors.createVectorCollection("b", .{ .dimensions = 2, .metric = .l2 });
    try db.commit();
}

/// Child: one commit of main and `objects`.
fn commitObjects(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    try db.begin();
    try db.exec("insert into t values (9)");
    _ = try db.putObject("torn");
    try db.commit();
}

test "a dead removal beside a prepared transaction of a store that it leaves alone" {
    if (!cwal_set.available) return error.SkipZigTest;
    const fresh: zova.LostStore = .{ .kind = .vector, .name = "fresh" };
    const xid: zova.PreparedXid = @splat(0x66);
    var set = try Set.init();
    defer set.deinit();
    const path = try set.path("fresh.zova");
    try zova.createVectorStore(path);
    try bindFresh(set.main, path);
    try commitFresh(set.main);
    try commitStores(set.main);
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.beginPreparable(.{ .writes = &.{.{ .store = .{ .kind = .vector, .name = "fresh" } }} });
        try (try (try db.storeView(.vector, "fresh")).vectors()).createVectorCollection("prepared", .{ .dimensions = 2, .metric = .l2 });
        _ = try db.prepareTransaction(xid);
    }
    try killedAt(&set, only_main, "", commitPair);
    try moveImages(&set, true);
    try killedAt(&set, only_main, "", dropImages);
    try moveImages(&set, false);
    try drop_tests.expectLeft(&set, &.{ objects, images, fresh }, 2);
    var db = try Database.open(set.main);
    defer db.deinit();
    try testing.expectEqual(zova.PreparedOutcome.committed, (try db.resolvePrepared(xid, .commit)).outcome);
    try testing.expect(try (try (try db.storeView(.vector, "fresh")).vectors()).hasVectorCollection("prepared"));
}

/// Three deaths. A commit of main, `objects` and `images` that `images`
/// lacks; the removal of `images`, away then, that `fresh` lacks; and the
/// call that finds this, an open with `images` back or the removal again.
const Three = struct {
    source: bool = false,
    again: enum { open, removal } = .open,

    /// Child: one commit of `images` and `fresh`, which gives `fresh` a marker
    /// that names `images`.
    fn commitStoresTwo(main: [:0]const u8) !void {
        var db = try Database.open(main);
        defer db.deinit();
        try db.begin();
        for ([_][]const u8{ "images", "fresh" }) |name| try (try (try db.storeView(.vector, name)).vectors()).createVectorCollection("one", .{ .dimensions = 2, .metric = .l2 });
        try db.commit();
    }

    /// Child: the commit that dies.
    fn commit(main: [:0]const u8) !void {
        var db = try Database.open(main);
        defer db.deinit();
        try db.begin();
        try db.exec("insert into t values (3)");
        _ = try db.putObject("late");
        try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("w", .{ .dimensions = 2, .metric = .l2 });
        try db.commit();
    }

    /// The set after the first death, with `images` away.
    fn makeFirst(three: Three, set: *Set) !void {
        const path = try set.path("fresh.zova");
        try zova.createVectorStore(path);
        try bindFresh(set.main, path);
        try commitFresh(set.main);
        try commitStoresTwo(set.main);
        if (three.source) try replicate(set);
        try killedAt(set, "sync-m1", "", commit);
        try moveImages(set, true);
    }

    /// `images` is back. Either every file has neither the commit nor the
    /// removal, or the removal is done and every other file has the commit.
    /// Whether it is done.
    fn check(set: *Set) !bool {
        try moveImages(set, false);
        const fresh: zova.LostStore = .{ .kind = .vector, .name = "fresh" };
        const done = done: {
            var db = try Database.open(set.main);
            defer db.deinit();
            var stores = try db.listStores(a);
            defer stores.deinit(a);
            const done = stores.items.len == 2;
            try testing.expectEqual(done, try db.hasObject(zova.objectId("late")));
            try testing.expect(try (try (try db.storeView(.vector, "fresh")).vectors()).hasVectorCollection("one"));
            if (!done) {
                const vectors = try (try db.storeView(.vector, "images")).vectors();
                try testing.expect(try vectors.hasVectorCollection("one") and !try vectors.hasVectorCollection("w"));
            }
            break :done done;
        };
        if (done) try drop_tests.expectLeft(set, &.{ objects, fresh }, 3) else try drop_tests.expectLeft(set, &.{ objects, images, fresh }, 2);
        return done;
    }

    /// End the third call at each CWAL event in turn.
    fn sweep(three: Three, crash: *Crash) !void {
        var ends: [2]usize = @splat(0);
        var at: usize = 1;
        while (at < 2000) : (at += 1) {
            errdefer std.debug.print("case source={} {t}: the third call ended at event {d}\n", .{ three.source, three.again, at });
            var set = try Set.init();
            defer set.deinit();
            try three.makeFirst(&set);
            try killedAt(&set, "sync-m1", "", dropImages);
            const finished = switch (three.again) {
                .open => finished: {
                    try moveImages(&set, false);
                    defer moveImages(&set, true) catch {};
                    break :finished try crash.finishesBefore(&set, at, openOnly, .{set.main});
                },
                .removal => try crash.finishesBefore(&set, at, dropImages, .{set.main}),
            };
            const done = try check(&set);
            if (finished) {
                try testing.expectEqual(three.again == .removal, done);
                break;
            }
            ends[@intFromBool(done)] += 1;
        } else return error.TestUnexpectedResult;
        try crash.report("three deaths, source={} {t}: {d} ended calls without the removal, {d} with it", .{ three.source, three.again, ends[0], ends[1] });
        try testing.expect(ends[0] > 10 and (ends[1] > 0) == (three.again == .removal));
    }
};

test "a commit, a removal and the call after it, each killed: whole or absent" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Three{ .{}, .{ .source = true }, .{ .again = .removal }, .{ .again = .removal, .source = true } }) |three| {
        var crash: Crash = .{ .files = true };
        try three.sweep(&crash);
    }
}

test "mutation recovered-under-main-only: recoveries that die between two of their cuts are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    // A pass that drops only the removal leaves the commit to the next open.
    for ([_][]const u8{ "", "recovered-under-main-only,dropped-same-pass" }) |mutation| {
        var set = try Set.init();
        defer set.deinit();
        try (Three{}).makeFirst(&set);
        try killedAt(&set, "sync-m1", "", dropImages);
        try moveImages(&set, false);
        // Each cuts main and dies before it cuts `objects`: the first takes
        // the removal from main, the second the commit under it. `objects`
        // then has both, and main neither. Without `dropped-same-pass`, they
        // cut the removal from both files first.
        for (0..2) |_| {
            var child = try test_child.spawn(openOnly, .{set.main}, .{ .env = &.{ .{ "CWAL_CRASH_TAG", "recover-truncate" }, .{ "CWAL_CRASH_AT", "2" }, .{ "CWAL_MUTATE", "dropped-same-pass" } } });
            try testing.expectEqual(test_child.Result.killed, try child.wait());
        }
        const caught = caught: {
            var child = try test_child.spawn(openOnly, .{set.main}, .{ .env = &.{.{ "CWAL_MUTATE", mutation }} });
            // It leaves half of the commit, or refuses the set for it.
            if (!std.meta.eql(try child.wait(), .{ .exited = 0 })) break :caught true;
            try moveImages(&set, true);
            break :caught if (Three.check(&set)) |done| done else |_| true;
        };
        try testing.expectEqual(mutation.len != 0, caught);
    }
}

/// The number of the newest commit that the file `path` has, read by plain
/// SQLite through its WAL.
fn markerOf(path: [:0]const u8) !i64 {
    var db = try zova.openSqliteReadOnly(path);
    defer db.deinit();
    var stmt = try db.prepare("select txn from _zova_cwal_marker where k = 0");
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

test "#937: a dead removal that main lost does not prove that the commit under it was finished" {
    if (!cwal_set.available) return error.SkipZigTest;
    // The mutations take the removal, which recovery drops too, as the proof.
    // The first one only does so in the pass that drops the removal.
    for ([_][]const u8{ "", "dropped-proves,dropped-same-pass", "removal-proves" }) |mutation| {
        errdefer std.debug.print("mutation \"{s}\"\n", .{mutation});
        var set = try Set.init();
        defer set.deinit();
        try (Three{}).makeFirst(&set);
        const commit = try markerOf(set.main);
        try testing.expectEqual(commit, try markerOf(set.objects));
        const wal = try set.path("main.zova-wal");
        const before = (try std.Io.Dir.cwd().statFile(testing.io, wal, .{})).size;
        try killedAt(&set, "sync-m1", "", dropImages);
        // Power loss: `objects` keeps the removal, main loses it.
        {
            const file = try std.Io.Dir.cwd().openFile(testing.io, wal, .{ .mode = .read_write });
            defer file.close(testing.io);
            try file.setLength(testing.io, before);
        }
        std.Io.Dir.cwd().deleteFile(testing.io, try set.path("main.zova-shm")) catch {};
        try testing.expectEqual(commit, try markerOf(set.main));
        try testing.expect(try markerOf(set.objects) > commit);
        try moveImages(&set, false);
        var child = try test_child.spawn(openOnly, .{set.main}, .{ .env = &.{.{ "CWAL_MUTATE", mutation }} });
        const opened = std.meta.eql(try child.wait(), .{ .exited = 0 });
        try testing.expectEqual(mutation.len == 0, opened);
        if (!opened) continue;
        try moveImages(&set, true);
        try testing.expect(!try Three.check(&set));
    }
}

/// A bind of `fresh`, or its unbind on a set with replication, that died
/// while another process had the set open. That process then died in a commit
/// of main and both stores, which `images` lacks.
const DeadChange = enum {
    bind,
    unbind,

    fn sibling(main: [:0]const u8, comptime name: []const u8) ![:0]const u8 {
        // The child that asks ends soon.
        return std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s}." ++ name, .{main}, 0);
    }

    fn mark(path: [:0]const u8) !void {
        const file = try std.Io.Dir.cwd().createFile(testing.io, path, .{});
        file.close(testing.io);
    }

    fn waitFor(path: [:0]const u8) !void {
        for (0..30_000) |_| {
            if (cwal.os.exists(path)) return;
            cwal.os.sleepUs(1000);
        }
        return error.TestUnexpectedResult;
    }

    /// Child: opens the set before the bind or unbind, and commits after it.
    fn commitAfter(main: [:0]const u8) !void {
        var db = try Database.open(main);
        defer db.deinit();
        try mark(try sibling(main, "open"));
        try waitFor(try sibling(main, "go"));
        try db.begin();
        try db.exec("insert into t values (3)");
        _ = try db.putObject("late");
        try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("w", .{ .dimensions = 2, .metric = .l2 });
        try db.commit();
    }

    fn unbindFresh(main: [:0]const u8) !void {
        var db = try Database.open(main);
        defer db.deinit();
        try db.unbindNamedStore(.vector, "fresh");
    }

    fn make(change: DeadChange, set: *Set) !void {
        const path = try set.path("fresh.zova");
        try zova.createVectorStore(path);
        if (change == .unbind) {
            try bindFresh(set.main, path);
            try replicate(set);
        }
        var writer = try test_child.spawn(commitAfter, .{set.main}, .{ .env = &.{.{ "CWAL_KILL", "sync-m1" }} });
        try waitFor(try sibling(set.main, "open"));
        var other = switch (change) {
            .bind => try test_child.spawn(bindFresh, .{ set.main, path }, .{ .env = &.{.{ "CWAL_KILL", "bind-attached" }} }),
            .unbind => try test_child.spawn(unbindFresh, .{set.main}, .{ .env = &.{.{ "CWAL_KILL", "unbind-committed" }} }),
        };
        try testing.expectEqual(test_child.Result.killed, try other.wait());
        try mark(try sibling(set.main, "go"));
        try testing.expectEqual(test_child.Result.killed, try writer.wait());
    }

    /// The bind or unbind is finished: another database can bind `fresh`.
    fn expectFree(set: *Set) !void {
        var other = try Database.create(try set.path("other.zova"));
        defer other.deinit();
        try other.bindNamedStore(.vector, "fresh", try set.path("fresh.zova"));
    }
};

test "#940: a killed removal over a dead bind or unbind and a dead commit: the set opens once the store is back" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]DeadChange{ .bind, .unbind }) |change| for ([_][]const u8{ "drop-interrupted", only_main }) |point| for ([_][]const u8{ "", "lost-reconciled" }) |mutation| {
        // Finishing the unbind there would wait for its store in vain, and
        // then write nothing.
        if (change == .unbind and mutation.len != 0) continue;
        errdefer std.debug.print("dead {t}, removal killed at {s}, mutation \"{s}\"\n", .{ change, point, mutation });
        var set = try Set.init();
        defer set.deinit();
        try change.make(&set);
        try moveImages(&set, true);
        try killedAt(&set, point, mutation, dropImages);
        try moveImages(&set, false);
        if (mutation.len != 0) {
            try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
            continue;
        }
        try drop_tests.expectLeft(&set, &.{ objects, images }, 1);
        var db = try Database.open(set.main);
        defer db.deinit();
        try testing.expect(!try db.hasObject(zova.objectId("late")));
        try DeadChange.expectFree(&set);
    };
}

test "#940: a removal over a dead bind or unbind that ends leaves it to the next open" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]DeadChange{ .bind, .unbind }) |change| {
        errdefer std.debug.print("dead {t}\n", .{change});
        var set = try Set.init();
        defer set.deinit();
        try change.make(&set);
        try moveImages(&set, true);
        try dropImages(set.main);
        try drop_tests.expectLeft(&set, &.{objects}, 2);
        var db = try Database.open(set.main);
        defer db.deinit();
        try testing.expect(try db.hasObject(zova.objectId("late")));
        try DeadChange.expectFree(&set);
    }
}

test "a killed commit, then a removal that a power loss ends: whole or absent, also where a store keeps the removal and main loses it" {
    if (!cwal_set.available) return error.SkipZigTest;
    var rounds: cwal.PowerLossRounds = .init(true, "");
    while (rounds.next()) |_| for ([_]bool{ false, true }) |source| {
        var crash: Crash = .{ .seed = 97 };
        const three: Three = .{ .source = source };
        var ends: [2]usize = @splat(0);
        var store_only: usize = 0;
        var at: usize = 1;
        while (at < 2000) : (at += 1) {
            errdefer std.debug.print("case source={}: the removal ended at event {d}\n", .{ source, at });
            var set = try Set.init();
            defer set.deinit();
            try three.makeFirst(&set);
            // SQLite alone does not read the WAL of a source's file.
            const before = if (source) 0 else try markerOf(set.objects);
            const finished = try crash.finishesBefore(&set, at, dropImages, .{set.main});
            if (!source and !finished) {
                if (try markerOf(set.objects) > before and try markerOf(set.main) <= before) store_only += 1;
            }
            const done = try Three.check(&set);
            if (finished) {
                try testing.expect(done);
                break;
            }
            ends[@intFromBool(done)] += 1;
        } else return error.TestUnexpectedResult;
        try crash.report("killed commit under a removal, source={}: {d} ended as before, {d} done; a store kept what main lost: {d}", .{ source, ends[0], ends[1], store_only });
        try testing.expect(ends[0] > 10 and ends[1] > 0);
    };
}

test "mutation recovered-once: half of a commit under a dead removal is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try tornAndLost(&set, .{});
    try killedAt(&set, only_main, "", dropImages);
    try moveImages(&set, false);
    var child = try test_child.spawn(openOnly, .{set.main}, .{ .env = &.{.{ "CWAL_MUTATE", "recovered-once" }} });
    try testing.expectEqual(test_child.Result{ .exited = 0 }, try child.wait());
    try testing.expectError(error.TestExpectedEqual, drop_tests.expectLeft(&set, &.{ objects, images }, 1));
}

/// A commit that every store but the lost one has, under a removal of it that
/// only main and the first store have. `more`: a third store that stays, with
/// a part of that commit, or held by a prepared transaction.
const Under = struct {
    more: enum { none, part, held } = .none,
    source: bool = false,

    const xid: zova.PreparedXid = @splat(0x67);

    /// Child: that commit.
    fn commit(main: [:0]const u8, part: bool) !void {
        var db = try Database.open(main);
        defer db.deinit();
        try db.begin();
        _ = try db.putObject("late");
        for ([_][]const u8{ "images", "more", "fresh" }) |name| {
            if (!part and std.mem.eql(u8, name, "more")) continue;
            try (try (try db.storeView(.vector, name)).vectors()).createVectorCollection("w", .{ .dimensions = 2, .metric = .l2 });
        }
        try db.commit();
    }

    /// Child: the removal of `fresh`.
    fn drop(main: [:0]const u8) !void {
        var dropped = try Database.dropLostStores(std.heap.c_allocator, main, &.{.{ .kind = .vector, .name = "fresh" }}, .{ .confirm_data_loss = true });
        dropped.deinit(std.heap.c_allocator);
    }

    fn move(set: *Set, away: bool) !void {
        for ([_][]const u8{ "", "-wal" }) |suffix| {
            var buffers: [2][64]u8 = undefined;
            const here = try std.fmt.bufPrint(&buffers[0], "fresh.zova{s}", .{suffix});
            const aside = try std.fmt.bufPrint(&buffers[1], "aside{s}", .{suffix});
            set.rename(if (away) here else aside, if (away) aside else here) catch |err| if (err != error.FileNotFound or suffix.len == 0) return err;
        }
        if (away) try deleteAny(set, "fresh.zova-shm");
    }

    fn make(under: Under, set: *Set) !void {
        if (under.more != .none) {
            const path = try set.path("more.zova");
            try zova.createVectorStore(path);
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.bindNamedStore(.vector, "more", path);
            try (try (try db.storeView(.vector, "more")).vectors()).createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        }
        const path = try set.path("fresh.zova");
        try zova.createVectorStore(path);
        try bindFresh(set.main, path);
        try commitFresh(set.main);
        if (under.source) try replicate(set);
        if (under.more == .held) {
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.beginPreparable(.{ .writes = &.{.{ .store = .{ .kind = .vector, .name = "more" } }} });
            try (try (try db.storeView(.vector, "more")).vectors()).createVectorCollection("prepared", .{ .dimensions = 2, .metric = .l2 });
            _ = try db.prepareTransaction(xid);
        }
        // Every store has it but the last one.
        const part = under.more == .part;
        var child = try test_child.spawn(commit, .{ set.main, part }, .{ .env = &.{.{ "CWAL_KILL", if (part) "sync-m3" else "sync-m2" }} });
        try testing.expectEqual(test_child.Result.killed, try child.wait());
        try move(set, true);
        try killedAt(set, "sync-m1", "", Under.drop);
    }

    /// `fresh` is back. The removal is done, and every other store has the
    /// commit under it; or it is not, and no store has it.
    fn check(under: Under, set: *Set) !bool {
        try move(set, false);
        const more: zova.LostStore = .{ .kind = .vector, .name = "more" };
        const fresh: zova.LostStore = .{ .kind = .vector, .name = "fresh" };
        const done = !try freshListed(set);
        const all = [_]zova.LostStore{ objects, images, more, fresh };
        const no_more = [_]zova.LostStore{ objects, images, fresh };
        const left: []const zova.LostStore = if (under.more == .none) &no_more else &all;
        try drop_tests.expectLeft(set, left[0 .. left.len - @intFromBool(done)], 2);
        var db = try Database.open(set.main);
        defer db.deinit();
        try testing.expectEqual(done, try db.hasObject(zova.objectId("late")));
        for (left[1 .. left.len - @intFromBool(done)]) |store| {
            const has = try (try (try db.storeView(.vector, store.name)).vectors()).hasVectorCollection("w");
            const whole = done and (under.more == .part or !std.mem.eql(u8, store.name, "more"));
            testing.expectEqual(whole, has) catch |err| {
                std.debug.print("done={}, store {s}\n", .{ done, store.name });
                return err;
            };
        }
        if (under.more == .held) {
            try testing.expectEqual(zova.PreparedOutcome.committed, (try db.resolvePrepared(xid, .commit)).outcome);
            try testing.expect(try (try (try db.storeView(.vector, "more")).vectors()).hasVectorCollection("prepared"));
        }
        return done;
    }

    fn freshListed(set: *Set) !bool {
        var db = try Database.open(set.main);
        defer db.deinit();
        var stores = try db.listStores(a);
        defer stores.deinit(a);
        for (stores.items) |store| if (std.mem.eql(u8, store.name, "fresh")) return true;
        return false;
    }
};

const unders = [_]Under{ .{}, .{ .more = .part, .source = true }, .{ .more = .held } };

/// End at each CWAL event in turn the call that finds an `Under`: the removal
/// again, or an open once the store is back. The cases take turns, so
/// that each event is ended in one of them.
fn sweepUnders(crash: *Crash, comptime again: enum { removal, open }) !void {
    var ends: [2]usize = @splat(0);
    var left: std.StaticBitSet(unders.len) = .full;
    var at: usize = 1;
    while (left.count() != 0 and at < 2000) : (at += 1) for (unders, 0..) |under, i| {
        if (!left.isSet(i) or at % unders.len != i) continue;
        errdefer std.debug.print("case more={t} source={} {t}: the call ended at event {d}\n", .{ under.more, under.source, again, at });
        var set = try Set.init();
        defer set.deinit();
        try under.make(&set);
        if (again == .open) try Under.move(&set, false);
        const finished = try crash.finishesBefore(&set, at, if (again == .open) openOnly else Under.drop, .{set.main});
        if (again == .open) try Under.move(&set, true);
        const done = try under.check(&set);
        if (finished) {
            try testing.expectEqual(again == .removal, done);
            left.unset(i);
        } else ends[@intFromBool(done)] += 1;
    };
    try testing.expectEqual(0, left.count());
    try crash.report("{t} over a dead removal, to event {d}: {d} ended calls without the removal, {d} with it", .{ again, at - 1, ends[0], ends[1] });
    try testing.expect(ends[0] > 10 and (ends[1] > 0) == (again == .removal));
}

/// Move the files of a store beside main away, or back.
fn moveFiles(set: *Set, comptime name: []const u8, away: bool) !void {
    for ([_][]const u8{ "", "-wal" }) |suffix| {
        var buffers: [2][64]u8 = undefined;
        const here = try std.fmt.bufPrint(&buffers[0], "{s}.zova{s}", .{ name, suffix });
        const aside = try std.fmt.bufPrint(&buffers[1], "{s}.aside{s}", .{ name, suffix });
        set.rename(if (away) here else aside, if (away) aside else here) catch |err| if (err != error.FileNotFound or suffix.len == 0) return err;
    }
    if (away) try deleteAny(set, name ++ ".zova-shm");
}

/// A call after the dead removal of an `Under`. Recovery rolls that back, but
/// not if it refuses the call itself (#930), and a relocation rolls nothing
/// back.
const Refused = enum {
    /// Another lost store: `fresh` is lost as well.
    unnamed,
    /// A store that the set does not have.
    unlisted,
    /// A decision for a transaction that the set does not know.
    undecidable,
    /// `more` is lost as well, and a prepared transaction wrote it.
    in_the_way,
    /// `fresh` came back changed.
    relocation,
    open,

    fn rollsBack(self: Refused) bool {
        return self == .undecidable or self == .in_the_way;
    }

    fn run(self: Refused, set: *Set) !void {
        const fresh: zova.LostStore = .{ .kind = .vector, .name = "fresh" };
        const more: zova.LostStore = .{ .kind = .vector, .name = "more" };
        const ghost: zova.LostStore = .{ .kind = .vector, .name = "ghost" };
        switch (self) {
            .unnamed => try drop_tests.drop(set, &.{objects}),
            .unlisted => try drop_tests.drop(set, &.{ghost}),
            .undecidable => try drop_tests.dropWith(set, &.{fresh}, &.{.{ .xid = @splat(0x11), .decision = .abort }}),
            .in_the_way => try drop_tests.drop(set, &.{ fresh, more }),
            .relocation => _ = try Database.relocateStores(set.main, &.{presentObjects(set)}, .{}),
            .open => {
                var db = try Database.open(set.main);
                db.deinit();
            },
        }
    }

    fn expect(self: Refused, mutation: []const u8) !void {
        errdefer std.debug.print("case {t}, mutation \"{s}\"\n", .{ self, mutation });
        const under: Under = .{ .more = if (self == .in_the_way) .held else .none };
        var set = try Set.init();
        defer set.deinit();
        try under.make(&set);
        const present = self == .relocation or self == .open or self == .unlisted;
        const changed = present and self != .unlisted;
        if (self == .unnamed) try moveFiles(&set, "objects", true);
        if (self == .in_the_way) try moveFiles(&set, "more", true);
        if (present) try Under.move(&set, false);
        const before = if (changed) (try set.tmp.dir.statFile(testing.io, "fresh.zova", .{})).mtime else undefined;
        if (changed) try drop_tests.setModified(&set, "fresh.zova", changed_time);
        const err: zova.Error = switch (self) {
            .unnamed => error.NotZovaDatabase,
            .unlisted => error.BoundStoreNotFound,
            .undecidable => error.InvalidArgument,
            .in_the_way => error.Busy,
            .relocation, .open => error.CommitSetNeedsRepair,
        };
        {
            mutate(mutation);
            defer mutate("");
            try testing.expectError(err, self.run(&set));
        }
        {
            const detail = filesystem.takeDetail(err) orelse return error.TestUnexpectedResult;
            errdefer std.debug.print("detail: {s}\n", .{detail});
            const told = std.mem.indexOf(u8, detail, "a commit that a crash had interrupted was rolled back, and nothing else was changed") != null;
            try testing.expectEqual(mutation.len == 0 and self.rollsBack(), told);
            try testing.expectEqual(!told, std.mem.indexOf(u8, detail, "nothing was changed") != null);
        }
        // The next refusal has nothing left to roll back.
        if (self.rollsBack()) {
            try testing.expectError(err, self.run(&set));
            const detail = filesystem.takeDetail(err) orelse return error.TestUnexpectedResult;
            errdefer std.debug.print("second detail: {s}\n", .{detail});
            try testing.expect(std.mem.indexOf(u8, detail, "nothing was changed") != null);
        }
        if (changed) try drop_tests.setModified(&set, "fresh.zova", before);
        if (self == .unnamed) try moveFiles(&set, "objects", false);
        if (self == .in_the_way) try moveFiles(&set, "more", false);
        if (present) try Under.move(&set, true);
        try testing.expect(!try under.check(&set));
    }
};

test "a call that is refused after it rolled a dead removal back says so" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Refused)) |refused| try refused.expect("");
}

test "mutation rollback-untold: a refusal that claims that nothing was changed is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Refused{ .undecidable, .in_the_way }) |refused| try refused.expect("rollback-untold");
}

test "a commit under a dead removal: whole or absent when the removal is killed again at any event that changes a file" {
    if (!cwal_set.available) return error.SkipZigTest;
    var crash: Crash = .{ .files = true };
    try sweepUnders(&crash, .removal);
}

test "a commit under a dead removal: whole or absent when the next open is killed at any event that changes a file" {
    if (!cwal_set.available) return error.SkipZigTest;
    var crash: Crash = .{ .files = true };
    try sweepUnders(&crash, .open);
}

test "a commit under a dead removal: whole or absent when a power loss ends the next call" {
    if (!cwal_set.available) return error.SkipZigTest;
    var rounds: cwal.PowerLossRounds = .init(true, "");
    while (rounds.next()) |_| inline for (.{ .removal, .open }) |again| {
        var crash: Crash = .{ .seed = 97, .loss = if (again == .open) .undone_truncates else .unsynced_writes };
        try sweepUnders(&crash, again);
    };
}

/// What follows the commit that the older copy of `images` lacks.
const After = enum { close, death };

/// Child: a commit of main, `images` and `objects`, and death unless `close`.
fn commitOver(main: [:0]const u8, after: After) !void {
    var db = try Database.open(main);
    defer db.deinit();
    try db.begin();
    try db.exec("insert into t values (2)");
    _ = try db.putObject("late");
    try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("w", .{ .dimensions = 2, .metric = .l2 });
    try db.commit();
    if (after != .close) test_child.exit(7);
}

/// Child: one commit of `images` and the graph store, so that an unbind of
/// `images` must write the graph store too.
fn commitGraph(main: [:0]const u8, path: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    try db.bindNamedStore(.graph, "links", path);
    const vectors = try (try db.storeView(.vector, "images")).vectors();
    const graphs = try (try db.storeView(.graph, "links")).graphs();
    try db.begin();
    try graphs.createGraph("g");
    try vectors.createVectorCollection("b", .{ .dimensions = 2, .metric = .l2 });
    try db.commit();
}

/// `images` is an older copy, without the commit of `commitOver`, when an
/// unbind of it dies half written. Opens the set twice; unless `known`,
/// nothing says how the last process left the files.
fn unbindOlder(set: *Set, after: After, known: bool) !void {
    const path = try set.path("fresh.zova");
    try zova.createVectorStore(path);
    try bindFresh(set.main, path);
    try commitFresh(set.main);
    const links = try set.path("links.zova");
    try zova.createGraphStore(links);
    try commitGraph(set.main, links);
    // Only its time shows that the copy is another file than the one before
    // the commit, and than the one after it (#631).
    try @import("zova_test_support.zig").testingNextFileTime();
    try set.tmp.dir.copyFile("stores/images.zova", set.tmp.dir, "older.zova", testing.io, .{});
    try @import("zova_test_support.zig").testingNextFileTime();
    var child = try test_child.spawn(commitOver, .{ set.main, after }, .{});
    try testing.expectEqual(test_child.Result{ .exited = if (after == .close) 0 else 7 }, try child.wait());
    try killedAt(set, only_main, "", unbindImages);
    try set.rename("older.zova", "stores/images.zova");
    try deleteAny(set, "stores/images.zova-wal");
    try deleteAny(set, "stores/images.zova-shm");
    if (!known) try drop_tests.delete(set, "main.zova-cwal-snap");
    for (0..2) |_| {
        child = try test_child.spawn(expectNoHalf, .{set.main}, .{});
        switch (try child.wait()) {
            .exited => |code| switch (code) {
                0 => {},
                8 => return error.CommitSetNeedsRepair,
                9 => return error.HalfCommit,
                else => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
    }
}

/// Child: no store has a part of the commit of `commitOver`.
fn expectNoHalf(main: [:0]const u8) !void {
    var db = Database.open(main) catch |err| switch (err) {
        error.CommitSetNeedsRepair => test_child.exit(8),
        else => return err,
    };
    const late = try db.hasObject(zova.objectId("late"));
    var stmt = try db.sqlite_db.prepare("select count(*) from t where rowid > 2");
    try testing.expect(try stmt.step() == .row);
    const main_has = stmt.columnInt64(0) != 0;
    stmt.deinit();
    db.deinit();
    if (late or main_has) test_child.exit(9);
}

test "a dead unbind of an older copy of a store: the commit that the copy lacks is dropped whole, or the set refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(After)) |after| for ([_]bool{ true, false }) |known| {
        errdefer std.debug.print("case after={t} known={}\n", .{ after, known });
        var set = try Set.init();
        defer set.deinit();
        const opened = unbindOlder(&set, after, known);
        // Refused if `-cwal-snap` shows that the store's file was replaced
        // (#631): the copy lacks a finished commit. Without that, the commit is
        // dropped, but only while it is every file's newest and in its WAL.
        if (after == .death and !known) try opened else try testing.expectError(error.CommitSetNeedsRepair, opened);
    };
}

/// Child: the removal of both stores.
fn dropBoth(main: [:0]const u8) !void {
    var dropped = try Database.dropLostStores(std.heap.c_allocator, main, &.{ objects, images }, .{ .confirm_data_loss = true });
    dropped.deinit(std.heap.c_allocator);
}

test "mutation drop-main-unmarked: main, left alone, that still names the lost stores is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "drop-main-unmarked" }) |mutation| {
        var set = try Set.init();
        defer set.deinit();
        try commitThenDie(&set);
        try loseImages(&set);
        for ([_][]const u8{ "objects.zova", "objects.zova-wal", "objects.zova-shm" }) |name| try deleteAny(&set, name);
        try killedAt(&set, "drop-committed", mutation, dropBoth);
        if (mutation.len == 0) try drop_tests.expectLeft(&set, &.{}, 2) else try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
    }
}

/// Child: bind the store at `path` as `fresh`.
fn bindFresh(main: [:0]const u8, path: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    try db.bindNamedStore(.vector, "fresh", path);
}

/// Child: one commit of main and `fresh`.
fn commitFresh(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    const vectors = try (try db.storeView(.vector, "fresh")).vectors();
    try db.begin();
    try db.exec("insert into t values (2)");
    try vectors.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    try db.commit();
}

test "a new store in the slot of a removed one: bound, written and killed as any other, also with the lost file back" {
    if (!cwal_set.available) return error.SkipZigTest;
    const fresh: zova.LostStore = .{ .kind = .vector, .name = "fresh" };
    for ([_]bool{ false, true }) |back| {
        errdefer std.debug.print("case lost file back={}\n", .{back});
        var set = try Set.init();
        defer set.deinit();
        try commitThenDie(&set);
        try moveImages(&set, true);
        try drop_tests.drop(&set, &.{images});
        if (back) try moveImages(&set, false);
        const path = try set.path("fresh.zova");
        try zova.createVectorStore(path);
        // A bind that dies half written, then one that ends.
        {
            var child = try test_child.spawn(bindFresh, .{ set.main, path }, .{ .env = &.{.{ "CWAL_KILL", only_main }} });
            try testing.expectEqual(test_child.Result.killed, try child.wait());
        }
        try expectWhole(&set, true);
        try bindFresh(set.main, path);
        // A commit that only main has, then a whole one.
        try killedAt(&set, only_main, "", commitFresh);
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            try testing.expect(!try (try (try db.storeView(.vector, "fresh")).vectors()).hasVectorCollection("v"));
        }
        try commitFresh(set.main);
        try drop_tests.expectLeft(&set, &.{ objects, fresh }, 3);
    }
}

fn replicate(set: *Set) !void {
    var db = try Database.open(set.main);
    defer db.deinit();
    try db.enableReplication(.{});
}

fn invalidated(set: *Set) !bool {
    var db = try history_fx.open(set.main);
    defer db.deinit();
    return (try db.replicationStatus(a)).invalidated;
}

test "mutation drop-history-late: a removal that a kill leaves with a history that goes on is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "drop-history-late" }) |mutation| {
        var set = try Set.init();
        defer set.deinit();
        try replicate(&set);
        try loseImages(&set);
        try killedAt(&set, "drop-committed", mutation, dropImages);
        try testing.expect(!try listed(&set));
        try testing.expectEqual(mutation.len == 0, try invalidated(&set));
    }
}

test "a power loss never leaves a source without its lost store and with a history that goes on" {
    if (!cwal_set.available) return error.SkipZigTest;
    var rounds: cwal.PowerLossRounds = .init(true, "");
    while (rounds.next()) |_| {
        var crash: Crash = .{ .seed = 31 };
        var removed: usize = 0;
        var at: usize = 1;
        while (at < 2000) : (at += 1) {
            var set = try Set.init();
            defer set.deinit();
            errdefer std.debug.print("the removal ended at event {d}\n", .{at});
            try replicate(&set);
            try loseImages(&set);
            const finished = try crash.finishesBefore(&set, at, dropImages, .{set.main});
            if (Database.open(set.main)) |opened| {
                var db = opened;
                db.deinit();
                removed += 1;
            } else |_| {
                try testing.expect(!finished);
                try drop_tests.drop(&set, &.{images});
            }
            try testing.expect(try invalidated(&set));
            if (finished) break;
        } else return error.TestUnexpectedResult;
        try crash.report("{d} ended removals from a source, {d} of them after the commit", .{ at - 1, removed - 1 });
        try testing.expect(removed > 1);
    }
}

test "mutation drop-keeps-markers: a set that opens no more after a crash is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "drop-keeps-markers" }) |mutation| {
        var set = try Set.init();
        defer set.deinit();
        try loseImages(&set);
        var child = try test_child.spawn(dropImages, .{set.main}, .{ .env = &.{ .{ "CWAL_MUTATE", mutation }, .{ "CWAL_KILL", "drop-checkpointed" } } });
        try testing.expectEqual(test_child.Result.killed, try child.wait());
        if (mutation.len == 0) try expectWhole(&set, false) else try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
    }
}

test "mutation lost-clean-lost: a refused removal that takes away the proof of which files are unchanged is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer mutate("");
    for ([_]bool{ false, true }) |lost| {
        errdefer std.debug.print("case lost={}\n", .{lost});
        mutate(if (lost) "lost-clean-lost" else "");
        for ([_]bool{ false, true }) |prepared| try testing.expectEqual(@intFromBool(lost), try drop_tests.unprovenAfterRefusal(prepared));
    }
    // A refusal does not clear the clean-close flag either while a changed
    // store is not accepted (#631). So that proof goes only without both.
    for ([_][]const u8{ "", "changed-flag-early", "lost-clean-lost", "changed-flag-early,lost-clean-lost" }) |mutation| {
        errdefer std.debug.print("case changed store, mutation \"{s}\"\n", .{mutation});
        mutate(mutation);
        try testing.expectEqual(std.mem.indexOfScalar(u8, mutation, ',') == null, try drop_tests.refusedWithChangedStore());
    }
}

fn mutate(name: []const u8) void {
    cwal.fault.mutate = name;
}

test "mutation drop-history-goes-on: a history that hides the loss is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "drop-history-goes-on" }) |mutation| {
        var set = try Set.init();
        defer set.deinit();
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.enableReplication(.{});
        }
        try loseImages(&set);
        {
            mutate(mutation);
            defer mutate("");
            try drop_tests.drop(&set, &.{images});
        }
        var db = try history_fx.open(set.main);
        defer db.deinit();
        try testing.expectEqual(mutation.len == 0, (try db.replicationStatus(a)).invalidated);
    }
}

test "mutation bind-held-slot: a new store in a slot that a prepared transaction holds is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "bind-held-slot" }) |mutation| {
        var set = try Set.init();
        defer set.deinit();
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            // The newest marker of `objects` no longer names `images`.
            try db.begin();
            try db.exec("insert into t values (2)");
            _ = try db.putObject("late");
            try db.commit();
            try db.beginPreparable(.{
                .writes = &.{.{ .store = .{ .kind = .object, .name = "default" } }},
                .reads = &.{.{ .store = .{ .kind = .vector, .name = "images" } }},
            });
            _ = try db.putObject("prepared");
            _ = try db.prepareTransaction(@splat(0x64));
        }
        try loseImages(&set);
        try drop_tests.drop(&set, &.{images});
        const path = try set.path("again.zova");
        try zova.createVectorStore(path);
        mutate(mutation);
        defer mutate("");
        var db = try Database.open(set.main);
        defer db.deinit();
        const bound = db.bindNamedStore(.vector, "images", path);
        if (mutation.len == 0) try bound else try testing.expectError(error.Busy, bound);
    }
}

/// Child: the outcome of the prepared transaction of `Pair`.
fn resolvePair(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    _ = try db.resolvePrepared(pair.xid, .commit);
}

/// A prepared transaction of both stores.
const pair: drop_tests.Prepared = .{ .objects = true, .images = true };

/// Child: the removal of `images`, with the prepared transaction committed.
fn dropPair(main: [:0]const u8) !void {
    var dropped = try Database.dropLostStores(std.heap.c_allocator, main, &.{images}, .{ .confirm_data_loss = true, .prepared = &.{.{ .xid = pair.xid, .decision = .commit }} });
    dropped.deinit(std.heap.c_allocator);
}

test "a refused removal from a source leaves its history and a prepared transaction of the lost store" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "drop-translates" }) |mutation| {
        errdefer std.debug.print("case mutation \"{s}\"\n", .{mutation});
        var set = try Set.init();
        defer set.deinit();
        try replicate(&set);
        try pair.make(set.main);
        try moveImages(&set, true);
        {
            mutate(mutation);
            defer mutate("");
            try testing.expectError(error.Busy, drop_tests.drop(&set, &.{images}));
        }
        try moveImages(&set, false);
        try testing.expectEqual(mutation.len != 0, try invalidated(&set));
        var db = try Database.open(set.main);
        defer db.deinit();
        try testing.expect((try db.resolvePrepared(pair.xid, .commit)).recorded);
        try pair.expectApplied(&db, true, false);
    }
}

test "a refused removal that accepts a changed store leaves the history of a source" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "lost-accepted-early" }) |mutation| {
        errdefer std.debug.print("case mutation \"{s}\"\n", .{mutation});
        var set = try Set.init();
        defer set.deinit();
        try replicate(&set);
        try pair.make(set.main);
        try moveImages(&set, true);
        const before = (try set.tmp.dir.statFile(testing.io, "objects.zova", .{})).mtime;
        try drop_tests.setModified(&set, "objects.zova", changed_time);
        {
            mutate(mutation);
            defer mutate("");
            try testing.expectError(error.Busy, drop_tests.dropMoving(&set, &.{images}, &.{presentObjects(&set)}));
        }
        // The change still shows.
        try testing.expectError(error.CommitSetNeedsRepair, drop_tests.drop(&set, &.{images}));
        try drop_tests.setModified(&set, "objects.zova", before);
        try moveImages(&set, false);
        try testing.expectEqual(mutation.len != 0, try invalidated(&set));
    }
}

test "a removal repeated after it ended between its two saves is done, and interrupts the history once" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Killed after the interruption and before the changed file is accepted,
    // or after both; or the first save after the interruption fails.
    const End = enum { interrupted, accepted, failed };
    for (std.enums.values(End)) |end| for ([_]bool{ false, true }) |earlier| {
        errdefer std.debug.print("case {t}, invalidated before={}\n", .{ end, earlier });
        var set = try Set.init();
        defer set.deinit();
        try replicate(&set);
        try loseImages(&set);
        try drop_tests.setModified(&set, "objects.zova", changed_time);
        if (earlier) try setInvalidation(&set, .manual);
        switch (end) {
            .interrupted => try killedAt(&set, "changed-accepted", "", dropAndAccept),
            .accepted => try killedAt(&set, "drop-interrupted", "", dropAndAccept),
            .failed => {
                var child = try test_child.spawn(dropAndFailToAccept, .{set.main}, .{ .env = &.{ .{ "CWAL_FAIL_TAG", "accept-changed" }, .{ "CWAL_FAIL_AT", "1" } } });
                try testing.expectEqual(test_child.Result{ .exited = 0 }, try child.wait());
            },
        }
        var state = try source_fx.loadState(set.main);
        const reason: @TypeOf(state.invalidation.?.reason) = if (earlier) .manual else .discontinuity;
        try testing.expectEqual(reason, state.invalidation.?.reason);
        // A second interruption would show: it has a time of its own.
        try setInvalidation(&set, reason);
        state = try source_fx.loadState(set.main);
        _ = try drop_tests.dropMoving(&set, &.{images}, &.{presentObjects(&set)});
        try testing.expectEqual(state.invalidation, (try source_fx.loadState(set.main)).invalidation);
        try drop_tests.expectLeft(&set, &.{objects}, 1);
    };
}

/// The closed source's history ended long ago, for `reason`.
fn setInvalidation(set: *Set, reason: repl_state.InvalidationReason) !void {
    var file = try repl_state.File.open(set.main);
    defer file.close();
    _ = try file.lock(true);
    defer file.unlock();
    var state = try file.load();
    state.invalidation = .{ .reason = reason, .slot = 2, .k = state.durable_k, .time = 1 };
    try file.store(&state, &.{});
}

/// Child: `dropAndAccept` that fails once the history is interrupted.
fn dropAndFailToAccept(main: [:0]const u8) !void {
    try testing.expectError(error.CantOpen, dropAndAccept(main));
}

const changed_time: std.Io.Timestamp = .fromNanoseconds(1_000_000_000);

/// The changed `objects` at its recorded path.
fn presentObjects(set: *Set) zova.StoreMove {
    return .{ .kind = .object, .path = set.objects };
}

/// Child: the removal of `images`, which accepts `objects` where it is.
fn dropAndAccept(main: [:0]const u8) !void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buffer, "{s}/objects.zova", .{std.fs.path.dirname(main).?}, 0);
    var dropped = try Database.dropLostStores(std.heap.c_allocator, main, &.{images}, .{ .confirm_data_loss = true, .moves = &.{.{ .kind = .object, .path = path }} });
    dropped.deinit(std.heap.c_allocator);
}

test "a removal that accepts a changed store, killed: refused again until right before its commit, then accepted" {
    if (!cwal_set.available) return error.SkipZigTest;
    const Case = struct { point: []const u8, mutation: []const u8 = "", removed: bool = true, refused: bool = false };
    for ([_]Case{
        .{ .point = "drop-opened", .removed = false, .refused = true },
        .{ .point = "drop-interrupted", .removed = false },
        .{ .point = "drop-durable" },
        // The commit is in the store's WAL.
        .{ .point = "drop-durable", .mutation = "drop-accepts-late", .refused = true },
        .{ .point = "drop-committed" },
        .{ .point = "drop-checkpointed" },
    }) |case| {
        errdefer std.debug.print("case {s}, mutation \"{s}\"\n", .{ case.point, case.mutation });
        var set = try Set.init();
        defer set.deinit();
        try loseImages(&set);
        try drop_tests.setModified(&set, "objects.zova", changed_time);
        try killedAt(&set, case.point, case.mutation, dropAndAccept);
        const present = [_]zova.StoreMove{presentObjects(&set)};
        if (case.removed and case.refused) {
            try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
            try testing.expectError(error.CommitSetNeedsRepair, Database.relocateStores(set.main, &present, .{}));
            continue;
        }
        if (case.refused) {
            try testing.expectError(error.CommitSetNeedsRepair, drop_tests.drop(&set, &.{images}));
            _ = try drop_tests.dropMoving(&set, &.{images}, &present);
        } else if (!case.removed) try drop_tests.drop(&set, &.{images});
        try drop_tests.expectLeft(&set, &.{objects}, 1);
    }
}

test "a lost store that comes back as another copy: refused until the removal, ignored after it" {
    if (!cwal_set.available) return error.SkipZigTest;
    const Case = struct { point: []const u8, mutation: []const u8 = "", refused: bool };
    for ([_]Case{
        .{ .point = "drop-opened", .refused = true },
        .{ .point = "drop-interrupted", .refused = true },
        // The commit is in main and not in the other store.
        .{ .point = only_main, .refused = true },
        .{ .point = only_main, .mutation = "live-departed-early", .refused = false },
        .{ .point = "drop-durable", .refused = false },
        .{ .point = "drop-committed", .refused = false },
        .{ .point = "drop-committed", .mutation = "live-departed-kept", .refused = true },
        .{ .point = "drop-checkpointed", .refused = false },
    }) |case| {
        errdefer std.debug.print("case {s}, mutation \"{s}\"\n", .{ case.point, case.mutation });
        var set = try Set.init();
        defer set.deinit();
        try set.rename("stores/images.zova", "aside.zova");
        try killedAt(&set, case.point, case.mutation, dropImages);
        try drop_tests.setModified(&set, "aside.zova", changed_time);
        try set.rename("aside.zova", "stores/images.zova");
        if (!case.refused and std.mem.eql(u8, case.point, only_main)) {
            // Back in the set, unchecked.
            var db = try Database.open(set.main);
            defer db.deinit();
            _ = try db.storeView(.vector, "images");
            continue;
        }
        if (case.refused) {
            try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
            try set.rename("stores/images.zova", "aside.zova");
            if (std.mem.eql(u8, case.point, "drop-opened") or std.mem.eql(u8, case.point, "drop-interrupted") or std.mem.eql(u8, case.point, only_main)) try drop_tests.drop(&set, &.{images});
        }
        try drop_tests.expectLeft(&set, &.{objects}, 1);
    }
}

test "a removal that dies does not take away a vote whose outcome the lost store lacks" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "lost-swept-early" }) |mutation| for ([_][]const u8{ "drop-opened", "drop-interrupted" }) |point| {
        errdefer std.debug.print("case mutation \"{s}\" {s}\n", .{ mutation, point });
        var set = try Set.init();
        defer set.deinit();
        try pair.make(set.main);
        // The commit is in `objects`, and not in `images`.
        try killedAt(&set, "sync-m1", "", resolvePair);
        try moveImages(&set, true);
        try killedAt(&set, point, mutation, dropPair);
        try moveImages(&set, false);
        var db = try Database.open(set.main);
        defer db.deinit();
        // An open takes the half of the commit back, so only the file can
        // still say that there was a vote.
        try pair.expectApplied(&db, false, false);
        try testing.expectEqual(if (mutation.len == 0) zova.PreparedOutcome.prepared else .unknown, try db.preparedOutcome(pair.xid));
        if (mutation.len != 0) continue;
        try testing.expect((try db.resolvePrepared(pair.xid, .commit)).recorded);
        try pair.expectApplied(&db, true, false);
    };
}

test "a hold that a dead removal left is released by the next resolution, which reads the outcome in main" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "prep-no-sweep", "prep-no-sweep,resolve-main-unread" }) |mutation| for ([_]zova.PreparedDecision{ .commit, .abort }) |asked| {
        errdefer std.debug.print("case mutation \"{s}\" {t}\n", .{ mutation, asked });
        var set = try Set.init();
        defer set.deinit();
        try pair.make(set.main);
        try loseImages(&set);
        try killedAt(&set, "drop-committed", "", dropPair);
        mutate(mutation);
        defer mutate("");
        var db = try Database.open(set.main);
        defer db.deinit();
        const open = try db.preparedTransactions(a);
        defer a.free(open);
        try testing.expectEqual(1, open.len);
        const resolution = db.resolvePrepared(pair.xid, asked);
        if (std.mem.eql(u8, mutation, "prep-no-sweep")) {
            try testing.expectEqual(zova.PreparedResolution{ .outcome = .committed, .recorded = false, .token = (try resolution).token }, try resolution);
            try pair.expectApplied(&db, true, true);
            try pair.expectSettled(&db, .commit);
        } else if (resolution) |r| try testing.expect(r.recorded) else |_| {}
    };
}

/// Child: the outcome of the prepared transaction of `swapped`.
fn resolveAndDie(main: [:0]const u8) !void {
    var db = try Database.open(main);
    _ = try db.resolvePrepared(pair.xid, .commit);
    unreachable;
}

test "a transaction that only the lost store records as committed: named as such, and never applied again" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "drop-applies-again" }) |mutation| {
        errdefer std.debug.print("case mutation \"{s}\"\n", .{mutation});
        var set = try Set.init();
        defer set.deinit();
        try pair.make(set.main);
        // The lowest store has the record.
        try killedAt(&set, "resolve-before-unlink", "", resolveAndDie);
        for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
            var buffer: [32]u8 = undefined;
            try deleteAny(&set, try std.fmt.bufPrint(&buffer, "objects.zova{s}", .{suffix}));
        }
        mutate(mutation);
        defer mutate("");
        const commit = drop_tests.dropWith(&set, &.{objects}, &.{.{ .xid = pair.xid, .decision = .commit }});
        if (mutation.len != 0) {
            try testing.expectError(error.PreparedMemberChanged, commit);
            continue;
        }
        try commit;
        var db = try Database.open(set.main);
        defer db.deinit();
        try testing.expect(try (try (try db.storeView(.vector, "images")).vectors()).hasVectorCollection("prepared"));
        try pair.expectSettled(&db, .commit);
    }
}

test "a transaction that is committed in the other files cannot be aborted by a removal" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try pair.make(set.main);
    try killedAt(&set, "resolve-before-unlink", "", resolveAndDie);
    for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
        var buffer: [32]u8 = undefined;
        try deleteAny(&set, try std.fmt.bufPrint(&buffer, "objects.zova{s}", .{suffix}));
    }
    try testing.expectError(error.Busy, drop_tests.drop(&set, &.{objects}));
    try testing.expect(std.mem.indexOf(u8, filesystem.takeDetail(error.Busy).?, "already committed in the other files") != null);
    try testing.expectError(error.InvalidArgument, drop_tests.dropWith(&set, &.{objects}, &.{.{ .xid = pair.xid, .decision = .abort }}));
    try testing.expect(std.mem.indexOf(u8, filesystem.takeDetail(error.InvalidArgument).?, "already committed") != null);
    try drop_tests.dropWith(&set, &.{objects}, &.{.{ .xid = pair.xid, .decision = .commit }});
}

/// A set of main and four stores, with prepared transactions, that loses
/// stores. A store's number is its slot; main is 0.
const Listed = struct {
    prepared: []const Txn,
    lost: []const usize,
    source: bool = false,
    /// Stores that are moved, whose new paths the call names.
    moved: []const usize = &.{},

    /// `writes`: the members that it wrote, as a mask.
    const Txn = struct { writes: u32, commit: bool };
    const stores = [_]zova.LostStore{ objects, images, .{ .kind = .vector, .name = "s3" }, .{ .kind = .vector, .name = "s4" } };
    const files = [_][]const u8{ "objects.zova", "stores/images.zova", "s3.zova", "s4.zova" };

    fn xidOf(i: usize) zova.PreparedXid {
        return @splat(@intCast(0x81 + i));
    }

    fn nameOf(buffer: *[8]u8, i: usize) []const u8 {
        return std.fmt.bufPrint(buffer, "p{d}", .{i}) catch unreachable;
    }

    /// Child: the prepared transactions. The set is not closed, so that its
    /// last commits stay in the WALs.
    fn prepare(main: [:0]const u8, case: usize) !void {
        var db = try Database.open(main);
        for (listeds[case].prepared, 0..) |txn, i| {
            var members: [stores.len + 1]zova.PreparedMember = undefined;
            var n: usize = 0;
            if (txn.writes & 1 != 0) {
                members[0] = .main;
                n = 1;
            }
            for (stores, 1..) |store, slot| if ((txn.writes >> @intCast(slot)) & 1 != 0) {
                members[n] = .{ .store = .{ .kind = store.kind, .name = if (store.kind == .object) "default" else store.name } };
                n += 1;
            };
            try db.beginPreparable(.{ .writes = members[0..n] });
            try write(&db, txn.writes, i);
            _ = try db.prepareTransaction(xidOf(i));
        }
        test_child.exit(7);
    }

    fn write(db: *Database, members: u32, i: usize) !void {
        var buffer: [8]u8 = undefined;
        const name = nameOf(&buffer, i);
        if (members & 1 != 0) {
            var sql: [80]u8 = undefined;
            try db.exec(try std.fmt.bufPrintSentinel(&sql, "create table {s}(y); insert into {s} values (1)", .{ name, name }, 0));
        }
        for (stores, 1..) |store, slot| {
            if ((members >> @intCast(slot)) & 1 == 0) continue;
            if (store.kind == .object) _ = try db.putObject(name) else try (try (try db.storeView(.vector, store.name)).vectors()).createVectorCollection(name, .{ .dimensions = 2, .metric = .l2 });
        }
    }

    /// The members outside `without` that have what `write` wrote.
    fn has(db: *Database, without: u32, i: usize) !u32 {
        var buffer: [8]u8 = undefined;
        const name = nameOf(&buffer, i);
        var mask: u32 = 0;
        {
            var stmt = try db.sqlite_db.prepare("select count(*) from sqlite_schema where name = ?1");
            defer stmt.deinit();
            try stmt.bindText(1, name);
            try testing.expect(try stmt.step() == .row);
            if (stmt.columnInt64(0) != 0) mask |= 1;
        }
        for (stores, 1..) |store, slot| {
            const bit = @as(u32, 1) << @intCast(slot);
            if (without & bit != 0) continue;
            const there = if (store.kind == .object) try db.hasObject(zova.objectId(name)) else try (try (try db.storeView(.vector, store.name)).vectors()).hasVectorCollection(name);
            if (there) mask |= bit;
        }
        return mask;
    }

    /// Child: the removal with every decision.
    fn drop(main: [:0]const u8, case: usize) !void {
        const listed_case = listeds[case];
        var lost: [stores.len]zova.LostStore = undefined;
        for (listed_case.lost, 0..) |slot, i| lost[i] = stores[slot - 1];
        var choices: [4]zova.PreparedChoice = undefined;
        for (listed_case.prepared, 0..) |txn, i| choices[i] = .{ .xid = xidOf(i), .decision = if (txn.commit) .commit else .abort };
        var moves: [stores.len]zova.StoreMove = undefined;
        var paths: [stores.len][std.fs.max_path_bytes]u8 = undefined;
        for (listed_case.moved, 0..) |slot, i| moves[i] = .{
            .kind = stores[slot - 1].kind,
            .name = if (stores[slot - 1].kind == .object) "default" else stores[slot - 1].name,
            .path = try std.fmt.bufPrintSentinel(&paths[i], "{s}/m{d}.zova", .{ std.fs.path.dirname(main).?, slot }, 0),
        };
        var dropped = try Database.dropLostStores(std.heap.c_allocator, main, lost[0..listed_case.lost.len], .{ .confirm_data_loss = true, .prepared = choices[0..listed_case.prepared.len], .moves = moves[0..listed_case.moved.len] });
        dropped.deinit(std.heap.c_allocator);
    }

    fn move(self: Listed, set: *Set, away: bool) !void {
        for (self.lost) |slot| {
            for ([_][]const u8{ "", "-wal" }) |suffix| {
                var buffers: [2][64]u8 = undefined;
                const here = try std.fmt.bufPrint(&buffers[0], "{s}{s}", .{ files[slot - 1], suffix });
                const aside = try std.fmt.bufPrint(&buffers[1], "aside{d}{s}", .{ slot, suffix });
                set.rename(if (away) here else aside, if (away) aside else here) catch |err| if (err != error.FileNotFound or suffix.len == 0) return err;
            }
            var buffer: [64]u8 = undefined;
            if (away) try deleteAny(set, try std.fmt.bufPrint(&buffer, "{s}-shm", .{files[slot - 1]}));
        }
        for (self.moved) |slot| for ([_][]const u8{ "", "-wal", cwal_set.hidden_wal_suffix }) |suffix| {
            var buffers: [2][64]u8 = undefined;
            const here = try std.fmt.bufPrint(&buffers[0], "{s}{s}", .{ files[slot - 1], suffix });
            const there = try std.fmt.bufPrint(&buffers[1], "m{d}.zova{s}", .{ slot, suffix });
            set.rename(if (away) here else there, if (away) there else here) catch |err| if (err != error.FileNotFound or suffix.len == 0) return err;
        };
    }

    fn make(self: Listed, set: *Set, case: usize) !void {
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            for (stores[2..], files[2..]) |store, file| {
                const path = try set.path(file);
                try zova.createVectorStore(path);
                try db.bindNamedStore(.vector, store.name, path);
            }
            // A commit of every member, which each marker then names.
            try db.begin();
            try write(&db, 0x1f, 9);
            try db.commit();
            if (self.source) try db.enableReplication(.{});
        }
        var child = try test_child.spawn(prepare, .{ set.main, case }, .{});
        try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
        try self.move(set, true);
    }

    fn gone(self: Listed) u32 {
        var mask: u32 = 0;
        for (self.lost) |slot| mask |= @as(u32, 1) << @intCast(slot);
        return mask;
    }

    /// The set without the lost stores: read-only, then read-write.
    fn expectDone(self: Listed, set: *Set) !void {
        for ([_]bool{ true, false }) |read_only| {
            var db = try Database.openWithOptions(set.main, .{ .read_only = read_only });
            defer db.deinit();
            var left = try db.listStores(a);
            defer left.deinit(a);
            try testing.expectEqual(stores.len - self.lost.len, left.items.len);
            try testing.expectEqual(0x1f & ~self.gone(), try has(&db, self.gone(), 9));
            for (self.prepared, 0..) |txn, i| {
                try testing.expectEqual(if (txn.commit) txn.writes & ~self.gone() else 0, try has(&db, self.gone(), i));
                try testing.expectEqual(if (txn.commit) zova.PreparedOutcome.committed else .aborted, try db.preparedOutcome(xidOf(i)));
            }
            if (read_only) continue;
            const open = try db.preparedTransactions(a);
            defer a.free(open);
            try testing.expectEqual(0, open.len);
            try db.begin();
            try write(&db, 0x1f & ~self.gone(), 8);
            try db.commit();
        }
        if (self.source) try testing.expect(try invalidated(set));
    }

    /// The set as before the call, with the stores back.
    fn expectBefore(self: Listed, set: *Set) !void {
        var db = try Database.open(set.main);
        defer db.deinit();
        const open = try db.preparedTransactions(a);
        defer a.free(open);
        try testing.expectEqual(self.prepared.len, open.len);
        for (self.prepared, 0..) |txn, i| {
            try testing.expectEqual(0, try has(&db, 0, i));
            const resolution = try db.resolvePrepared(xidOf(i), if (txn.commit) .commit else .abort);
            try testing.expect(resolution.recorded);
            try testing.expectEqual(if (txn.commit) txn.writes else 0, try has(&db, 0, i));
        }
        try testing.expectEqual(0x1f, try has(&db, 0, 9));
    }
};

const listeds = [_]Listed{
    .{ .prepared = &.{.{ .writes = 1, .commit = true }}, .lost = &.{2} },
    .{ .prepared = &.{.{ .writes = 0b01110, .commit = true }}, .lost = &.{ 2, 4 }, .source = true },
    .{ .prepared = &.{ .{ .writes = 0b00111, .commit = true }, .{ .writes = 0b01000, .commit = false } }, .lost = &.{2} },
    .{ .prepared = &.{ .{ .writes = 0b01010, .commit = false }, .{ .writes = 1, .commit = true } }, .lost = &.{ 1, 2 }, .source = true },
    .{ .prepared = &.{.{ .writes = 0b01010, .commit = true }}, .lost = &.{1} },
    .{ .prepared = &.{.{ .writes = 0b01100, .commit = true }}, .lost = &.{2}, .moved = &.{ 1, 3 } },
    .{ .prepared = &.{}, .lost = &.{ 1, 3 }, .source = true, .moved = &.{4} },
};

/// End the removal at each CWAL event in turn; the cases take turns. After
/// each end the set is as before with the stores back, or the call made
/// again removes them, or they are removed.
fn sweepListed(crash: *Crash) !void {
    var ends: [2]usize = @splat(0);
    var left: std.StaticBitSet(listeds.len) = .full;
    var at: usize = 1;
    while (left.count() != 0 and at < 3000) : (at += 1) for (listeds, 0..) |case, i| {
        if (!left.isSet(i) or at % listeds.len != i) continue;
        errdefer std.debug.print("case {d}: the removal ended at event {d}\n", .{ i, at });
        var set = try Set.init();
        defer set.deinit();
        try case.make(&set, i);
        const finished = try crash.finishesBefore(&set, at, Listed.drop, .{ set.main, i });
        const done = if (Database.openWithOptions(set.main, .{ .read_only = true })) |opened| done: {
            var db = opened;
            db.deinit();
            break :done true;
        } else |_| false;
        if (finished) {
            try testing.expect(done);
            left.unset(i);
        } else ends[@intFromBool(done)] += 1;
        if (!done) {
            if (at / listeds.len % 2 == 0) {
                try case.move(&set, false);
                try case.expectBefore(&set);
                continue;
            }
            try Listed.drop(set.main, i);
        }
        try case.expectDone(&set);
    };
    try testing.expectEqual(0, left.count());
    try crash.report("removals with prepared transactions, to event {d}: {d} ended before the commit, {d} after it", .{ at - 1, ends[0], ends[1] });
    try testing.expect(ends[0] > 10 and ends[1] > 0);
}

test "a removal that resolves prepared transactions, killed at any event that changes a file: all of it or nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    var crash: Crash = .{ .files = true };
    try sweepListed(&crash);
}

test "mutation relisted-refused-early: a dead removal that keeps a store that was put back out of its set is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    cwal.fault.mutate = "relisted-refused-early";
    defer cwal.fault.mutate = "";
    var crash: Crash = .{ .files = true };
    try testing.expectError(error.CommitSetNeedsRepair, sweepListed(&crash));
}

test "a removal that resolves prepared transactions and that a power loss ends: all of it or nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    var rounds: cwal.PowerLossRounds = .init(true, "");
    while (rounds.next()) |_| {
        var crash: Crash = .{ .seed = 211 };
        try sweepListed(&crash);
    }
}

/// Child: one commit of main and the stores in `mask`, where slot 3 is `s3`.
fn commitOf(main: [:0]const u8, mask: u32) !void {
    var db = try Database.open(main);
    defer db.deinit();
    try db.begin();
    try db.exec("insert into t values (2)");
    for ([_][]const u8{ "images", "s3" }, 2..) |name, slot| if (mask >> @intCast(slot) & 1 != 0)
        try (try (try db.storeView(.vector, name)).vectors()).createVectorCollection("w", .{ .dimensions = 2, .metric = .l2 });
    try db.commit();
}

/// A set with a third store `s3`, in which a commit of main and the stores in
/// `mask` died at `point`; `objects` is lost, and `images` is at moved.zova.
fn tornAndMoved(set: *Set, mask: u32, point: []const u8) !zova.StoreMove {
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        const path = try set.path("s3.zova");
        try zova.createVectorStore(path);
        try db.bindNamedStore(.vector, "s3", path);
    }
    var child = try test_child.spawn(commitOf, .{ set.main, mask }, .{ .env = &.{.{ "CWAL_KILL", point }} });
    try testing.expectEqual(test_child.Result.killed, try child.wait());
    for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
        var buffer: [32]u8 = undefined;
        try deleteAny(set, try std.fmt.bufPrint(&buffer, "objects.zova{s}", .{suffix}));
    }
    try moveTo(set, true);
    return .{ .kind = .vector, .name = "images", .path = try set.path("moved.zova") };
}

fn moveTo(set: *Set, away: bool) !void {
    for ([_][]const u8{ "", "-wal" }) |suffix| {
        var buffers: [2][64]u8 = undefined;
        const here = try std.fmt.bufPrint(&buffers[0], "stores/images.zova{s}", .{suffix});
        const there = try std.fmt.bufPrint(&buffers[1], "moved.zova{s}", .{suffix});
        set.rename(if (away) here else there, if (away) there else here) catch |err| if (err != error.FileNotFound or suffix.len == 0) return err;
    }
}

const s3: zova.LostStore = .{ .kind = .vector, .name = "s3" };

fn expectNoW(set: *Set) !void {
    var db = try Database.open(set.main);
    defer db.deinit();
    for ([_][]const u8{ "images", "s3" }) |name| try testing.expect(!try (try (try db.storeView(.vector, name)).vectors()).hasVectorCollection("w"));
    var stmt = try db.sqlite_db.prepare("select count(*) from t");
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    try testing.expectEqual(1, stmt.columnInt64(0));
}

test "a torn commit that a moved store does not lack is rolled back by a removal that names its new path" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Main has the commit, and s3 lacks it; `images` has it too, or is no
    // member of it.
    for ([_]u32{ 0b1100, 0b1000 }, [_][]const u8{ "sync-m2", only_main }) |mask, point| {
        errdefer std.debug.print("case {s}\n", .{point});
        var set = try Set.init();
        defer set.deinit();
        const move = try tornAndMoved(&set, mask, point);
        try testing.expectEqual(1, try drop_tests.dropMoving(&set, &.{objects}, &.{move}));
        try drop_tests.expectPath(&set, images, move.path);
        try expectNoW(&set);
    }
}

/// Child: the removal of `objects`, with `images` at moved.zova.
fn dropAndMove(main: [:0]const u8) !void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buffer, "{s}/moved.zova", .{std.fs.path.dirname(main).?}, 0);
    var dropped = try Database.dropLostStores(std.heap.c_allocator, main, &.{objects}, .{ .confirm_data_loss = true, .moves = &.{.{ .kind = .vector, .name = "images", .path = path }} });
    dropped.deinit(std.heap.c_allocator);
}

test "a removal that died with the new path of a moved store in main alone can be repeated" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "moved-always" }) |mutation| {
        errdefer std.debug.print("case mutation \"{s}\"\n", .{mutation});
        var set = try Set.init();
        defer set.deinit();
        {
            // The newest commit of every file is one, so that the removal
            // writes `images` too.
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.begin();
            try db.exec("insert into t values (2)");
            _ = try db.putObject("w");
            try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("w", .{ .dimensions = 2, .metric = .l2 });
            try db.commit();
        }
        for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
            var buffer: [32]u8 = undefined;
            try deleteAny(&set, try std.fmt.bufPrint(&buffer, "objects.zova{s}", .{suffix}));
        }
        try moveTo(&set, true);
        try killedAt(&set, only_main, "", dropAndMove);
        mutate(mutation);
        defer mutate("");
        const path = try set.path("moved.zova");
        const again = drop_tests.dropMoving(&set, &.{objects}, &.{.{ .kind = .vector, .name = "images", .path = path }});
        if (mutation.len != 0) {
            try testing.expectError(error.CommitSetNeedsRepair, again);
            continue;
        }
        _ = try again;
        try drop_tests.expectPath(&set, images, path);
        try drop_tests.expectLeft(&set, &.{images}, 2);
    }
}

/// Make `set` a promoted one that finds `images` through an override, at
/// images-at.zova, and main's row still at its former path.
fn overrideImages(set: *Set) !void {
    var node: node_state.State = undefined;
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.enableReplication(.{});
        try db.disableReplication();
        node = (try node_state.read(set.main)).?;
        var stmt = try db.sqlite_db.prepare("select slot, unhex(store_id), unhex(bound_set_id) from _zova_bound_stores where name = 'images'");
        defer stmt.deinit();
        try testing.expect(try stmt.step() == .row);
        const slot: u5 = @intCast(stmt.columnInt64(0));
        node.putOverride(try node_state.Override.init(slot, .vector_store, "images", stmt.columnBlob(1)[0..32].*, stmt.columnBlob(2)[0..32].*, 0, "images-at.zova"));
        node.path_adoption_pending = @as(u32, 1) << slot;
        node.role = .promoted;
    }
    try node_state.write(set.main, &node);
    try set.rename("stores/images.zova", "images-at.zova");
}

test "a removal from a promoted set that dies before the set forgets a moved store's former path" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "drop-committed", "drop-checkpointed", "relocate-override-dropped" }) |point| {
        errdefer std.debug.print("case {s}\n", .{point});
        var set = try Set.init();
        defer set.deinit();
        try overrideImages(&set);
        try drop_tests.delete(&set, "objects.zova");
        try set.rename("images-at.zova", "moved.zova");
        if (point.len == 0) try dropAndMove(set.main) else try killedAt(&set, point, "", dropAndMove);
        const path = try set.path("moved.zova");
        if (std.mem.startsWith(u8, point, "drop-")) {
            try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
            const detail = filesystem.takeDetail(error.CommitSetNeedsRepair) orelse return error.TestUnexpectedResult;
            errdefer std.debug.print("detail: {s}\n", .{detail});
            try testing.expect(std.mem.indexOf(u8, detail, "images-at.zova") != null and std.mem.indexOf(u8, detail, "relocate-stores") != null);
            // The same call again names the way to finish as well.
            const move: zova.StoreMove = .{ .kind = .vector, .name = "images", .path = path };
            try testing.expectError(error.BoundStoreNotFound, drop_tests.dropMoving(&set, &.{objects}, &.{move}));
            const again = filesystem.takeDetail(error.BoundStoreNotFound) orelse return error.TestUnexpectedResult;
            errdefer std.debug.print("detail of the second call: {s}\n", .{again});
            try testing.expect(std.mem.indexOf(u8, again, "zova relocate-stores") != null);
            _ = try Database.relocateStores(set.main, &.{.{ .kind = .vector, .name = "images", .path = path }}, .{});
        }
        try drop_tests.expectPath(&set, images, path);
        try drop_tests.expectLeft(&set, &.{images}, 1);
        try testing.expectEqual(0, (try node_state.read(set.main)).?.override_count);
    }
}

test "a torn commit that a moved store lacks: refused without a stamp that shows the file as the last close left it" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "relocate-rolls-back" }) |mutation| {
        errdefer std.debug.print("case mutation \"{s}\"\n", .{mutation});
        var set = try Set.init();
        defer set.deinit();
        const move = try tornAndMoved(&set, 0b0100, only_main);
        if (mutation.len != 0) {
            mutate(mutation);
            defer mutate("");
            try testing.expectEqual(1, try drop_tests.dropMoving(&set, &.{objects}, &.{move}));
            continue;
        }
        try testing.expectError(error.CommitSetNeedsRepair, drop_tests.dropMoving(&set, &.{objects}, &.{move}));
        try testing.expect(std.mem.indexOf(u8, filesystem.takeDetail(error.CommitSetNeedsRepair).?, "without naming new paths") != null);
        // What the message says.
        try moveTo(&set, false);
        try drop_tests.drop(&set, &.{objects});
        try expectNoW(&set);
        try moveTo(&set, true);
        _ = try Database.relocateStores(set.main, &.{move}, .{});
        try drop_tests.expectPath(&set, images, move.path);
        try expectNoW(&set);
    }
}

test "a torn commit that a moved store lacks: rolled back if the file is as the last close left it" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ true, false }) |same| {
        errdefer std.debug.print("case same {}\n", .{same});
        var set = try Set.init();
        defer set.deinit();
        try killedAt(&set, only_main, "", commitPair);
        // Main with the torn commit, put back after a clean close.
        for ([_][2][]const u8{ .{ "main.zova", "kept" }, .{ "main.zova-wal", "kept-wal" } }) |names| try set.tmp.dir.copyFile(names[0], set.tmp.dir, names[1], testing.io, .{});
        {
            var db = try Database.open(set.main);
            db.deinit();
        }
        for ([_][2][]const u8{ .{ "kept", "main.zova" }, .{ "kept-wal", "main.zova-wal" } }) |names| try set.rename(names[0], names[1]);
        for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
            var buffer: [32]u8 = undefined;
            try deleteAny(&set, try std.fmt.bufPrint(&buffer, "objects.zova{s}", .{suffix}));
        }
        try moveTo(&set, true);
        if (!same) {
            const file = try set.tmp.dir.openFile(testing.io, "moved.zova", .{ .mode = .read_write });
            defer file.close(testing.io);
            try file.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(1_000_000_000) } });
        }
        const result = drop_tests.dropMoving(&set, &.{objects}, &.{.{ .kind = .vector, .name = "images", .path = try set.path("moved.zova") }});
        if (!same) {
            try testing.expectError(error.CommitSetNeedsRepair, result);
            continue;
        }
        try testing.expectEqual(0, try result);
        try drop_tests.expectLeft(&set, &.{images}, 1);
    }
}
