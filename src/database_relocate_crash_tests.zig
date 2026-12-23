//! `Database.relocateStores` (#629) killed at every step, against another
//! process, and with each of its checks turned off (mutations). Runs in the
//! membership suite, whose build has the CWAL test hooks. What the call
//! accepts and refuses: database_relocate_tests.zig.

const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const relocate_tests = @import("database_relocate_tests.zig");
const sqlite = @import("sqlite.zig");
const test_child = @import("test_child.zig");
const Set = @import("database_moved_store_tests.zig").Set;

const Database = zova.Database;
const StoreMove = zova.StoreMove;
const testing = std.testing;
const a = testing.allocator;

const moved_names = [_][2][]const u8{ .{ "objects.zova", "o.zova" }, .{ "stores/images.zova", "i.zova" } };

fn movesOf(set: *Set) ![2]StoreMove {
    return .{ .{ .kind = .object, .path = try set.path("o.zova") }, .{ .kind = .vector, .name = "images", .path = try set.path("i.zova") } };
}

fn copy(set: *Set, from: []const u8, to: []const u8) !void {
    try set.tmp.dir.copyFile(from, set.tmp.dir, to, testing.io, .{});
}

fn delete(set: *Set, name: []const u8) !void {
    set.tmp.dir.deleteFile(testing.io, name) catch |err| if (err != error.FileNotFound) return err;
}

/// Child: the relocation of both stores.
fn relocateBoth(main: [:0]const u8, objects: [:0]const u8, images: [:0]const u8) !void {
    _ = try Database.relocateStores(main, &.{ .{ .kind = .object, .path = objects }, .{ .kind = .vector, .name = "images", .path = images } }, .{});
}

/// Child: a commit of main and `images`.
fn commitBoth(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    try commitPair(&db);
}

fn commitPair(db: *Database) !void {
    try db.begin();
    try db.exec("insert into t values (2)");
    try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("w", .{ .dimensions = 2, .metric = .l2 });
    try db.commit();
}

/// How many of the two recorded paths are the new ones, and whether the
/// commit of `commitPair` is there; an error if a member lacks what the
/// other has, or what `Set.init` wrote.
const State = struct { new: usize = 0, committed: bool };

fn stateOf(set: *Set, moves: *const [2]StoreMove) !State {
    var db = try Database.open(set.main);
    defer db.deinit();
    var object = try db.getObject(a, zova.objectId("payload"));
    object.deinit(a);
    const view = try (try db.storeView(.vector, "images")).vectors();
    try testing.expect(try view.hasVectorCollection("v"));
    var stmt = try db.sqlite_db.prepare("select count(*) from t");
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    var state: State = .{ .committed = stmt.columnInt64(0) == 2 };
    try testing.expectEqual(state.committed, try view.hasVectorCollection("w"));
    for (moves) |move| {
        var info = (try db.namedStoreInfo(a, move.kind, move.name)).?;
        defer info.deinit(a);
        if (std.mem.eql(u8, info.path, move.path)) state.new += 1;
    }
    return state;
}

/// How many of `moves` main's rows have, read by plain SQLite through main's
/// WAL: an ordinary open can be refused in between.
fn savedPaths(set: *Set, moves: *const [2]StoreMove) !usize {
    var db = try zova.openSqliteReadOnly(set.main);
    defer db.deinit();
    var stmt = try db.prepare("select count(*) from _zova_bound_stores where path = ?1");
    defer stmt.deinit();
    var n: usize = 0;
    for (moves) |move| {
        try stmt.reset();
        try stmt.bindText(1, move.path);
        try testing.expect(try stmt.step() == .row);
        n += @intCast(stmt.columnInt64(0));
    }
    return n;
}

/// Kill a relocation of both stores at each CWAL event in turn. `live`: the
/// set's last commit is only in its WALs, as a crash leaves it. Returns how
/// many kills left one path saved without the other; every kill must leave a
/// set that the same call then repairs.
fn killSweep(live: bool, mutation: []const u8, stride: usize) !struct { kills: usize, split: usize } {
    var kills: usize = 0;
    var split: usize = 0;
    var at: usize = 1;
    while (at < 2000) : (at += stride) {
        var finished = false;
        // The second round reads the recorded paths before the repair.
        for ([_]bool{ false, true }) |read_paths| {
            var set = try Set.init(.cwal);
            defer set.deinit();
            if (live) {
                var child = try test_child.spawn(commitAndDie, .{set.main}, .{});
                try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
            }
            for (moved_names) |names| {
                try set.rename(names[0], names[1]);
                if (live) moveWal(&set, names) catch |err| if (err != error.FileNotFound) return err;
            }
            const moves = try movesOf(&set);
            var at_buffer: [24]u8 = undefined;
            var child = try test_child.spawn(relocateBoth, .{ set.main, moves[0].path, moves[1].path }, .{ .env = &.{
                .{ "CWAL_CRASH_AT", try std.fmt.bufPrint(&at_buffer, "{d}", .{at}) },
                .{ "CWAL_MUTATE", mutation },
            } });
            const result = try child.wait();
            if (result != .killed) {
                try testing.expectEqual(test_child.Result{ .exited = 0 }, result);
                finished = true;
            } else kills += 1;
            if (read_paths) {
                const new = try savedPaths(&set, &moves);
                if (new == 1) {
                    split += 1;
                    if (mutation.len != 0) return .{ .kills = kills, .split = split };
                }
                if (finished) try testing.expectEqual(@as(usize, 2), new);
            }
            _ = Database.relocateStores(set.main, &moves, .{}) catch |err| {
                std.debug.print("relocation killed at event {d}: the repeated call failed: {t}\n", .{ at, err });
                return err;
            };
            const state = try stateOf(&set, &moves);
            try testing.expectEqual(State{ .new = 2, .committed = live }, state);
        }
        if (finished) break;
    } else return error.TestUnexpectedResult;
    return .{ .kills = kills, .split = split };
}

fn commitAndDie(main: [:0]const u8) !void {
    var db = try Database.open(main);
    try commitPair(&db);
    test_child.exit(7);
}

fn moveWal(set: *Set, names: [2][]const u8) !void {
    var buffers: [2][64]u8 = undefined;
    try set.rename(try std.fmt.bufPrint(&buffers[0], "{s}-wal", .{names[0]}), try std.fmt.bufPrint(&buffers[1], "{s}-wal", .{names[1]}));
}

test "a relocation killed at every CWAL event saves all paths or none, and the same call repairs the set" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |live| {
        const swept = try killSweep(live, "", if (live) 3 else 1);
        std.debug.print("relocation ({s}): {d} kills\n", .{ if (live) "crashed set" else "closed set", swept.kills });
        try testing.expect(swept.kills > 10);
        try testing.expectEqual(@as(usize, 0), swept.split);
    }
}

test "mutation relocate-one-by-one: a kill between two saved paths is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expect((try killSweep(false, "relocate-one-by-one", 1)).split > 0);
}

test "a relocation killed at each named step is finished by the same call" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "relocate-committed", "relocate-checkpointed" }) |point| {
        var set = try Set.init(.cwal);
        defer set.deinit();
        for (moved_names) |names| try set.rename(names[0], names[1]);
        const moves = try movesOf(&set);
        var child = try test_child.spawn(relocateBoth, .{ set.main, moves[0].path, moves[1].path }, .{ .env = &.{.{ "CWAL_KILL", point }} });
        try testing.expectEqual(test_child.Result.killed, try child.wait());
        // The paths are saved: an ordinary open works at once.
        try testing.expectEqual(State{ .new = 2, .committed = false }, try stateOf(&set, &moves));
        _ = try Database.relocateStores(set.main, &moves, .{});
        try testing.expectEqual(State{ .new = 2, .committed = false }, try stateOf(&set, &moves));
    }
}

test "a set whose commit was killed, then moved: the relocation keeps the commit whole or refuses and changes nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    var refused: usize = 0;
    var relocated: usize = 0;
    var at: usize = 1;
    while (at < 2000) : (at += 1) {
        var set = try Set.init(.cwal);
        defer set.deinit();
        var at_buffer: [24]u8 = undefined;
        var child = try test_child.spawn(commitBoth, .{set.main}, .{ .env = &.{.{ "CWAL_CRASH_AT", try std.fmt.bufPrint(&at_buffer, "{d}", .{at}) }} });
        const result = try child.wait();
        for (moved_names) |names| {
            try set.rename(names[0], names[1]);
            moveWal(&set, names) catch |err| if (err != error.FileNotFound) return err;
        }
        const moves = try movesOf(&set);
        if (Database.relocateStores(set.main, &moves, .{})) |_| {
            relocated += 1;
            try testing.expectEqual(@as(usize, 2), (try stateOf(&set, &moves)).new);
        } else |err| {
            try testing.expectEqual(error.CommitSetNeedsRepair, err);
            refused += 1;
            // The way out: the files back at their paths, then an open.
            for (moved_names) |names| {
                try set.rename(names[1], names[0]);
                moveWal(&set, .{ names[1], names[0] }) catch |e| if (e != error.FileNotFound) return e;
            }
            try testing.expectEqual(State{ .new = 0, .committed = false }, try stateOf(&set, &moves));
        }
        if (result != .killed) {
            try testing.expectEqual(test_child.Result{ .exited = 0 }, result);
            break;
        }
    } else return error.TestUnexpectedResult;
    std.debug.print("killed commits: {d} relocated, {d} refused\n", .{ relocated, refused });
    try testing.expect(refused > 0 and relocated > 0);
}

/// Child: bind the store file `path` as `extra`, or unbind it.
fn bindExtra(main: [:0]const u8, path: [:0]const u8, bind: bool) !void {
    var db = try Database.open(main);
    defer db.deinit();
    if (bind) try db.bindNamedStore(.vector, "extra", path) else try db.unbindNamedStore(.vector, "extra");
}

test "a bind or an unbind was killed and its store file moved: the relocation repairs the set, or refuses and changes nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ true, false }) |bind| {
        var not_bound: usize = 0;
        var bound: usize = 0;
        var refused: usize = 0;
        var at: usize = 1;
        while (at < 4000) : (at += 7) {
            var set = try Set.init(.cwal);
            defer set.deinit();
            const old = try set.path("e.zova");
            const new = try set.path("extra.zova");
            try zova.createVectorStore(old);
            if (!bind) try bindExtra(set.main, old, true);
            var at_buffer: [24]u8 = undefined;
            var child = try test_child.spawn(bindExtra, .{ set.main, old, bind }, .{ .env = &.{.{ "CWAL_CRASH_AT", try std.fmt.bufPrint(&at_buffer, "{d}", .{at}) }} });
            const result = try child.wait();
            const names = [2][]const u8{ "e.zova", "extra.zova" };
            try set.rename(names[0], names[1]);
            moveWal(&set, names) catch |err| if (err != error.FileNotFound) return err;
            const moves = [_]StoreMove{.{ .kind = .vector, .name = "extra", .path = new }};
            if (Database.relocateStores(set.main, &moves, .{})) |_| {
                bound += 1;
            } else |err| switch (err) {
                // Nothing to repair: the set opens without the file.
                error.BoundStoreNotFound => not_bound += 1,
                error.CommitSetNeedsRepair => {
                    refused += 1;
                    try set.rename(names[1], names[0]);
                    moveWal(&set, .{ names[1], names[0] }) catch |e| if (e != error.FileNotFound) return e;
                },
                else => {
                    std.debug.print("{s} killed at event {d}: {t}\n", .{ if (bind) "bind" else "unbind", at, err });
                    return err;
                },
            }
            {
                var db = try Database.open(set.main);
                defer db.deinit();
                var object = try db.getObject(a, zova.objectId("payload"));
                object.deinit(a);
                if (try db.namedStoreInfo(a, .vector, "extra")) |found| {
                    var info = found;
                    defer info.deinit(a);
                    _ = try (try (try db.storeView(.vector, "extra")).vectors()).hasVectorCollection("v");
                }
            }
            if (result != .killed) {
                try testing.expectEqual(test_child.Result{ .exited = 0 }, result);
                break;
            }
        } else return error.TestUnexpectedResult;
        std.debug.print("killed {s}: {d} bound, {d} not bound, {d} refused\n", .{ if (bind) "binds" else "unbinds", bound, not_bound, refused });
        try testing.expect(bound > 0 and not_bound > 0);
        // A bind whose commit reached main and not the store.
        if (bind) try testing.expect(refused > 0);
    }
}

test "a relocation killed before its checkpoint, with another file at the old path: an ordinary open refuses and the same call repairs the set" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init(.cwal);
    defer set.deinit();
    for (moved_names) |names| try set.rename(names[0], names[1]);
    try zova.createVectorStore(set.images);
    const moves = try movesOf(&set);
    var child = try test_child.spawn(relocateBoth, .{ set.main, moves[0].path, moves[1].path }, .{ .env = &.{.{ "CWAL_KILL", "relocate-committed" }} });
    try testing.expectEqual(test_child.Result.killed, try child.wait());
    try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
    _ = try Database.relocateStores(set.main, &moves, .{});
    try testing.expectEqual(State{ .new = 2, .committed = false }, try stateOf(&set, &moves));
}

/// Child: have the set open until told to end.
fn holdOpen(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    try test_child.parent.send("o");
    var byte: [1]u8 = undefined;
    try test_child.parent.receive(&byte);
}

test "a relocation is Busy while another process has the set open" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init(.cwal);
    defer set.deinit();
    var child = try test_child.spawn(holdOpen, .{set.main}, .{});
    defer child.kill();
    var byte: [1]u8 = undefined;
    try child.receive(&byte);
    // Copies: Windows does not rename a file that is open.
    for (moved_names) |names| try copy(&set, names[0], names[1]);
    const moves = try movesOf(&set);
    try testing.expectError(error.Busy, Database.relocateStores(set.main, &moves, .{}));
    try child.send("e");
    try child.finish();
    for (moved_names) |names| {
        try delete(&set, names[1]);
        try set.rename(names[0], names[1]);
    }
    _ = try Database.relocateStores(set.main, &moves, .{});
    try testing.expectEqual(State{ .new = 2, .committed = false }, try stateOf(&set, &moves));
}

/// Run `images` of `set` at the copy `old.zova` through a relocation under
/// `mutation`.
fn relocateOld(set: *Set, mutation: []const u8) !u32 {
    cwal.fault.mutate = mutation;
    defer cwal.fault.mutate = "";
    return (try Database.relocateStores(set.main, &.{.{ .kind = .vector, .name = "images", .path = try set.path("old.zova") }}, .{})).unproven;
}

test "mutation relocate-rolls-back: an older copy loses a commit of main" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init(.cwal);
    defer set.deinit();
    try copy(&set, "stores/images.zova", "old.zova");
    // The commit is in the WALs only: a clean close checkpoints main, and
    // recovery rolls back no checkpointed commit.
    var child = try test_child.spawn(commitAndDie, .{set.main}, .{});
    try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
    try delete(&set, "stores/images.zova");
    try delete(&set, "stores/images.zova-wal");
    try testing.expectError(error.CommitSetNeedsRepair, relocateOld(&set, ""));
    _ = try relocateOld(&set, "relocate-rolls-back");
    var moves = try movesOf(&set);
    try testing.expect(!(try stateOf(&set, &moves)).committed);
}

test "mutation relocate-any-bind: a copy from before the last bind is accepted" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init(.cwal);
    defer set.deinit();
    try copy(&set, "stores/images.zova", "old.zova");
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.unbindNamedStore(.vector, "images");
        try db.bindNamedStore(.vector, "images", set.images);
    }
    try delete(&set, "stores/images.zova");
    try testing.expectError(error.BoundStoreInvalid, relocateOld(&set, ""));
    if (relocateOld(&set, "relocate-any-bind")) |_| {} else |err| try testing.expect(err != error.BoundStoreInvalid);
}

test "mutation relocate-ignores-old-wal: commits left behind in the old WAL are lost" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init(.cwal);
    defer set.deinit();
    var child = try test_child.spawn(commitStoreAndDie, .{set.main}, .{});
    try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
    // The file moved without its WAL.
    try set.rename("stores/images.zova", "old.zova");
    try testing.expectError(error.CommitSetNeedsRepair, relocateOld(&set, ""));
    _ = try relocateOld(&set, "relocate-ignores-old-wal");
    var db = try Database.open(set.main);
    defer db.deinit();
    try testing.expect(!try (try (try db.storeView(.vector, "images")).vectors()).hasVectorCollection("alone"));
}

fn commitStoreAndDie(main: [:0]const u8) !void {
    var db = try Database.open(main);
    try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("alone", .{ .dimensions = 2, .metric = .l2 });
    test_child.exit(7);
}

test "mutation missing-stamp-erased: a failed open makes the newest file look unproven" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "missing-stamp-erased" }) |mutation| {
        var set = try Set.init(.cwal);
        defer set.deinit();
        try set.rename("stores/images.zova", "old.zova");
        {
            cwal.fault.mutate = mutation;
            defer cwal.fault.mutate = "";
            try testing.expectError(error.NotZovaDatabase, Database.open(set.main));
        }
        try testing.expectEqual(@as(u32, if (mutation.len == 0) 0 else 1), try relocateOld(&set, ""));
    }
}

test "mutation kept-wal-stamped: a file moved without its WAL looks proven" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "kept-wal-stamped" }) |mutation| {
        var set = try Set.init(.cwal);
        defer set.deinit();
        const path = blk: {
            cwal.fault.mutate = mutation;
            defer cwal.fault.mutate = "";
            break :blk try relocate_tests.moveWithKeptWal(&set, .prepared_store, false);
        };
        const result = try Database.relocateStores(set.main, &.{.{ .kind = .vector, .name = "images", .path = path }}, .{});
        try testing.expectEqual(@as(u32, if (mutation.len == 0) 1 else 0), result.unproven);
    }
}

test "mutation relocate-clean-lost: a relocation that recovery failed makes the newest file look unproven" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "relocate-clean-lost" }) |mutation| {
        var set = try Set.init(.cwal);
        defer set.deinit();
        try set.rename("stores/images.zova", "old.zova");
        {
            // A connection outside Zova keeps recovery from owning a member.
            var reader = try sqlite.Database.open(set.objects);
            defer reader.deinit();
            try reader.exec("begin; select count(*) from sqlite_schema");
            try testing.expectError(error.Busy, relocateOld(&set, mutation));
        }
        try testing.expectEqual(@as(u32, if (mutation.len == 0) 0 else 1), try relocateOld(&set, ""));
    }
}
