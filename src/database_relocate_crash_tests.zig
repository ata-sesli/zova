//! `Database.relocateStores` (#629) killed at every step, against another
//! process, and with each of its checks turned off (mutations). Runs in the
//! membership suite, whose build has the CWAL test hooks. What the call
//! accepts and refuses: database_relocate_tests.zig.

const std = @import("std");
const builtin = @import("builtin");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const relocate_tests = @import("database_relocate_tests.zig");
const filesystem = @import("database/filesystem.zig");
const copyWithTime = @import("database_store_file_safety_tests.zig").copyWithTime;
const sqlite = @import("sqlite.zig");
const test_child = @import("test_child.zig");
const cwal_child = if (cwal_set.available) @import("cwal/child.zig") else struct {};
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

/// Ends children at their CWAL events: with a kill, or with `seed` by a power
/// loss, which keeps, drops or tears each write that is not synced yet. The
/// sweeps with a seed run once per `cwal.PowerLossRounds` round.
pub const Crash = struct {
    seed: ?u64 = null,
    mutation: []const u8 = "",
    /// Kill only at the events of a power-loss sweep (`tags`): between two of
    /// them the files are the same, and the next open makes the shared memory
    /// again. For sweeps of several deaths, whose every kill takes a second.
    files: bool = false,
    /// What the power losses must have undone at least once: a call that only
    /// rolls a commit back writes nothing before it has cut the WALs.
    loss: enum { unsynced_writes, undone_truncates } = .unsynced_writes,
    /// How many power losses came while a write (`loss`) was not synced.
    unsynced: usize = 0,

    /// The events of a power-loss sweep: all but the locks and barriers of
    /// the shared memory, two thirds of the events, which leave the files as
    /// they are.
    const tags = "open-alive,open-create,lock,recover-begin,recover-truncate,recover-fsync,recover-reset-shm,rollback-truncate,rollback-fsync,discard-truncate,discard-fsync,fence-begin,fence-truncate,fence-fsync,prep-sidecar-fsync,prep-sidecar-durable,reset-held,ckpt-reset,ckpt-pre-inc,ckpt-locked,ckpt-pre-dec,ckpt-post-dec,commit-hook,phase-two,write-wal,write-db,write-other,sync,sync-done,truncate,delete";
    /// What the last power loss did, in the set's directory.
    const log_name = "power-loss.log";

    /// Run `body` in a child until its event `event`. Whether it finished
    /// before.
    pub fn finishesBefore(self: *Crash, set: *Set, event: usize, comptime body: anytype, args: std.meta.ArgsTuple(@TypeOf(body))) !bool {
        var buffers: [2][24]u8 = undefined;
        var env: [6][2][]const u8 = undefined;
        env[0] = .{ "CWAL_CRASH_AT", try std.fmt.bufPrint(&buffers[0], "{d}", .{event}) };
        env[1] = .{ "CWAL_MUTATE", self.mutation };
        if (self.seed) |seed| {
            env[2] = .{ "CWAL_POWERLOSS", "1" };
            env[3] = .{ "CWAL_SEED", try std.fmt.bufPrint(&buffers[1], "{d}", .{seed + event}) };
            env[4] = .{ "CWAL_CRASH_TAG", tags };
            env[5] = .{ "CWAL_PL_LOG", try set.path(log_name) };
        } else env[2] = .{ "CWAL_CRASH_TAG", tags };
        var child = try cwal_child.spawn(body, args, .{ .env = env[0..if (self.seed != null) 6 else if (self.files) 3 else 2] });
        switch (try cwal_child.outcome(&child)) {
            .finished => return true,
            .failed => return error.TestUnexpectedResult,
            .killed => {},
        }
        if (self.seed != null) {
            const line = try readLog(set);
            defer a.free(line);
            var none: [32]u8 = undefined;
            if (std.mem.indexOf(u8, line, try std.fmt.bufPrint(&none, "{t}=0 ", .{self.loss})) == null) self.unsynced += 1;
        }
        return false;
    }

    fn readLog(set: *Set) ![]u8 {
        return set.tmp.dir.readFileAlloc(testing.io, log_name, a, .limited(4096));
    }

    /// Print a sweep's result. A power-loss sweep must have lost writes.
    pub fn report(self: *const Crash, comptime format: []const u8, args: anytype) !void {
        if (self.seed) |seed| {
            std.debug.print("power loss, seed {d}, round {d}, {d} with {t}: ", .{ seed, cwal.PowerLossRounds.round, self.unsynced, self.loss });
        } else std.debug.print("kill: ", .{});
        std.debug.print(format ++ "\n", args);
        if (self.seed != null) try testing.expect(self.unsynced > 0);
    }
};

/// Kill a relocation of both stores at each CWAL event in turn. `live`: the
/// set's last commit is only in its WALs, as a crash leaves it. Returns how
/// many kills left one path saved without the other; every kill must leave a
/// set that the same call then repairs.
fn killSweep(crash: *Crash, live: bool, stride: usize) !struct { kills: usize, split: usize, saved: usize } {
    var kills: usize = 0;
    var split: usize = 0;
    var saved: usize = 0;
    var at: usize = 1;
    while (at < 2000) : (at += stride) {
        var finished = false;
        // Every outcome of a small power loss (`cwal.PowerLossOutcomes`).
        var outcomes: cwal.PowerLossOutcomes = .init(at);
        while (outcomes.next()) {
            // The second round reads the recorded paths before the repair.
            for ([_]bool{ false, true }) |read_paths| {
                var set = try Set.init();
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
                finished = try crash.finishesBefore(&set, at, relocateBoth, .{ set.main, moves[0].path, moves[1].path });
                if (!finished) kills += 1;
                if (read_paths) {
                    const new = try savedPaths(&set, &moves);
                    if (new == 1) {
                        split += 1;
                        if (crash.mutation.len != 0) return .{ .kills = kills, .split = split, .saved = saved };
                    }
                    if (finished) try testing.expectEqual(@as(usize, 2), new) else if (new == 2) saved += 1;
                }
                _ = Database.relocateStores(set.main, &moves, .{}) catch |err| {
                    std.debug.print("relocation ended at event {d}: the repeated call failed: {t}\n", .{ at, err });
                    return err;
                };
                const state = try stateOf(&set, &moves);
                try testing.expectEqual(State{ .new = 2, .committed = live }, state);
            }
            if (finished) break;
        }
        if (finished) break;
    } else return error.TestUnexpectedResult;
    return .{ .kills = kills, .split = split, .saved = saved };
}

fn commitAndDie(main: [:0]const u8) !void {
    var db = try Database.open(main);
    try commitPair(&db);
    test_child.exit(7);
}

/// The store's WAL, under the name it has with replication enabled or not.
fn moveWal(set: *Set, names: [2][]const u8) !void {
    var buffers: [2][64]u8 = undefined;
    for ([_][]const u8{ "-wal", cwal_set.hidden_wal_suffix }) |suffix| {
        if (set.rename(try std.fmt.bufPrint(&buffers[0], "{s}{s}", .{ names[0], suffix }), try std.fmt.bufPrint(&buffers[1], "{s}{s}", .{ names[1], suffix }))) |_| return else |err| if (err != error.FileNotFound) return err;
    }
    return error.FileNotFound;
}

test "a relocation killed at every CWAL event saves all paths or none, and the same call repairs the set" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |live| {
        try expectWholeRelocations(live, if (live) 3 else 1, null);
    }
}

fn expectWholeRelocations(live: bool, stride: usize, seed: ?u64) !void {
    var crash: Crash = .{ .seed = seed };
    const swept = try killSweep(&crash, live, stride);
    try crash.report("{d} relocations of a {s} set, {d} read before the repair, {d} of them with both paths saved", .{ swept.kills, if (live) "crashed" else "closed", swept.kills / 2, swept.saved });
    try testing.expect(swept.kills > 10 and swept.saved > 0 and swept.saved < swept.kills / 2);
    try testing.expectEqual(@as(usize, 0), swept.split);
}

test "a relocation that a power loss ended saves all paths or none, and the same call repairs the set" {
    if (!cwal_set.available) return error.SkipZigTest;
    var rounds: cwal.PowerLossRounds = .init(true, "");
    while (rounds.next()) |_| {
        for ([_]bool{ false, true }) |live| try expectWholeRelocations(live, 1, 7);
    }
}

test "mutation relocate-one-by-one: a kill between two saved paths is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    var crash: Crash = .{ .mutation = "relocate-one-by-one" };
    try testing.expect((try killSweep(&crash, false, 1)).split > 0);
}

test "a relocation killed at each named step is finished by the same call" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "relocate-committed", "relocate-checkpointed" }) |point| {
        var set = try Set.init();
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
    try commitSweep(1, null);
}

test "a set whose commit a power loss ended, then moved: the relocation keeps the commit whole or refuses and changes nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    var rounds: cwal.PowerLossRounds = .init(true, "");
    while (rounds.next()) |_| try commitSweep(1, 7);
}

fn commitSweep(stride: usize, seed: ?u64) !void {
    var crash: Crash = .{ .seed = seed };
    var refused: usize = 0;
    var relocated: usize = 0;
    var at: usize = 1;
    events: while (at < 2000) : (at += stride) {
        var outcomes: cwal.PowerLossOutcomes = .init(at);
        while (outcomes.next()) {
            var set = try Set.init();
            defer set.deinit();
            const finished = try crash.finishesBefore(&set, at, commitBoth, .{set.main});
            for (moved_names) |names| {
                try set.rename(names[0], names[1]);
                moveWal(&set, names) catch |err| if (err != error.FileNotFound) return err;
            }
            const moves = try movesOf(&set);
            if (Database.relocateStores(set.main, &moves, .{})) |_| {
                relocated += 1;
                const state = try stateOf(&set, &moves);
                try testing.expectEqual(@as(usize, 2), state.new);
                if (finished) try testing.expect(state.committed);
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
            if (finished) break :events;
        }
    } else return error.TestUnexpectedResult;
    try crash.report("{d} sets relocated after a commit, {d} refused", .{ relocated, refused });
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
    try bindSweep(7, null);
}

test "a power loss ended a bind or an unbind and its store file moved: the relocation repairs the set, or refuses and changes nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    var rounds: cwal.PowerLossRounds = .init(true, "");
    while (rounds.next()) |_| try bindSweep(1, 7);
}

fn bindSweep(stride: usize, seed: ?u64) !void {
    for ([_]bool{ true, false }) |bind| {
        var crash: Crash = .{ .seed = seed };
        var not_bound: usize = 0;
        var bound: usize = 0;
        var refused: usize = 0;
        var at: usize = 1;
        events: while (at < 4000) : (at += stride) {
            var outcomes: cwal.PowerLossOutcomes = .init(at);
            while (outcomes.next()) {
                var set = try Set.init();
                defer set.deinit();
                const old = try set.path("e.zova");
                const new = try set.path("extra.zova");
                try zova.createVectorStore(old);
                if (!bind) try bindExtra(set.main, old, true);
                const finished = try crash.finishesBefore(&set, at, bindExtra, .{ set.main, old, bind });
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
                        std.debug.print("{s} ended at event {d}: {t}\n", .{ if (bind) "bind" else "unbind", at, err });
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
                if (finished) break :events;
            }
        } else return error.TestUnexpectedResult;
        try crash.report("{s}: {d} bound, {d} not bound, {d} refused", .{ if (bind) "binds" else "unbinds", bound, not_bound, refused });
        try testing.expect(bound > 0 and not_bound > 0);
        // A bind whose commit reached main and not the store.
        if (bind) try testing.expect(refused > 0);
    }
}

test "a relocation killed before its checkpoint, with another file at the old path: an ordinary open refuses and the same call repairs the set" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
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

test "#820 a relocation killed before its checkpoint, with the stores put back: the open names both paths, and either way out works" {
    if (!cwal_set.available) return error.SkipZigTest;
    // `both`: the store was copied back with its time. `replaced`: another file is at the
    // old one, which an open refuses as a changed store (#631).
    for ([_]enum { relocate, move, both, replaced }{ .relocate, .move, .both, .replaced }) |way| {
        errdefer std.debug.print("#820 way: {t}\n", .{way});
        var set = try Set.init();
        defer set.deinit();
        for (moved_names) |names| try set.rename(names[0], names[1]);
        if (way == .replaced) try zova.createObjectStore(set.objects);
        const moves = try movesOf(&set);
        var child = try test_child.spawn(relocateBoth, .{ set.main, moves[0].path, moves[1].path }, .{ .env = &.{.{ "CWAL_KILL", "relocate-committed" }} });
        try testing.expectEqual(test_child.Result.killed, try child.wait());
        switch (way) {
            .relocate, .move => for (moved_names) |names| try putBack(&set, .{ names[1], names[0] }),
            .both => for (moved_names) |names| try copyWithTime(&set, names[1], names[0]),
            .replaced => {
                try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
                const detail = filesystem.takeDetail(error.CommitSetNeedsRepair) orelse return error.TestUnexpectedResult;
                try testing.expect(std.mem.indexOf(u8, detail, "was changed or replaced") != null);
                try testing.expect(std.mem.indexOf(u8, detail, std.fs.path.basename(set.objects)) != null);
            },
        }

        if (way != .replaced) {
            cwal.fault.mutate = "relisted-unnamed";
            defer cwal.fault.mutate = "";
            try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
            try testing.expect(filesystem.takeDetail(error.CommitSetNeedsRepair) == null);
        }
        if (way != .replaced) for ([_]bool{ false, true }) |read_only| {
            try testing.expectError(error.CommitSetNeedsRepair, Database.openWithOptions(set.main, .{ .read_only = read_only }));
            try expectRelisted("object_store \"default\"", set.objects, moves[0].path, way != .both);
        };
        const back = [_]StoreMove{ .{ .kind = .object, .path = set.objects }, .{ .kind = .vector, .name = "images", .path = set.images } };
        switch (way) {
            .relocate => {
                // One store alone does not do: the message names the other.
                try testing.expectError(error.CommitSetNeedsRepair, Database.relocateStores(set.main, back[0..1], .{}));
                try expectRelisted("vector_store \"images\"", set.images, moves[1].path, true);
                _ = try Database.relocateStores(set.main, &back, .{});
            },
            .move => for (moved_names) |names| try putBack(&set, names),
            .both, .replaced => _ = try Database.relocateStores(set.main, &moves, .{}),
        }
        try testing.expectEqual(State{ .new = if (way == .relocate) 0 else 2, .committed = false }, try stateOf(&set, &moves));
    }
}

test "#820 the stores of a replicating set, moved as the messages say, keep a commit that only their WALs have" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]enum { missing, relocate, move }{ .missing, .relocate, .move }) |way| {
        var set = try Set.init();
        defer set.deinit();
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.enableReplication(.{});
        }
        var writer = try test_child.spawn(commitStoreAndDie, .{set.main}, .{});
        try testing.expectEqual(test_child.Result{ .exited = 7 }, try writer.wait());
        // Moved without its WAL, the store would lose the commit.
        try set.tmp.dir.access(testing.io, "stores/images.zova" ++ cwal_set.hidden_wal_suffix, .{});
        for (moved_names) |names| try putBack(&set, names);
        const moves = try movesOf(&set);
        // Main's WAL still has a commit that needs the store.
        try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
        try expectBothWals(filesystem.takeDetail(error.CommitSetNeedsRepair));
        if (way == .missing) {
            for (moved_names) |names| try putBack(&set, .{ names[1], names[0] });
            try expectAlone(&set, 0, &moves);
            continue;
        }

        var child = try test_child.spawn(relocateBoth, .{ set.main, moves[0].path, moves[1].path }, .{ .env = &.{.{ "CWAL_KILL", "relocate-committed" }} });
        try testing.expectEqual(test_child.Result.killed, try child.wait());
        for (moved_names) |names| try putBack(&set, .{ names[1], names[0] });
        try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
        try expectRelisted("object_store \"default\"", set.objects, moves[0].path, true);
        switch (way) {
            .missing => unreachable,
            .relocate => _ = try Database.relocateStores(set.main, &.{ .{ .kind = .object, .path = set.objects }, .{ .kind = .vector, .name = "images", .path = set.images } }, .{}),
            .move => for (moved_names) |names| try putBack(&set, names),
        }
        try expectAlone(&set, if (way == .relocate) 0 else 2, &moves);
    }
}

/// The commit of `commitStoreAndDie` is there.
fn expectAlone(set: *Set, new: usize, moves: *const [2]StoreMove) !void {
    try testing.expectEqual(State{ .new = new, .committed = false }, try stateOf(set, moves));
    var db = try Database.open(set.main);
    defer db.deinit();
    try testing.expect(try (try (try db.storeView(.vector, "images")).vectors()).hasVectorCollection("alone"));
}

/// A message that tells to move a file names its WAL as every set names it.
fn expectBothWals(detail: ?[]const u8) !void {
    const text = detail orelse return error.TestUnexpectedResult;
    errdefer std.debug.print("detail: {s}\n", .{text});
    try testing.expect(std.mem.indexOf(u8, text, "together with every -wal, -zwal and -cwal-own file beside it, without overwriting one") != null);
}

fn putBack(set: *Set, names: [2][]const u8) !void {
    try set.rename(names[0], names[1]);
    moveWal(set, names) catch |err| if (err != error.FileNotFound) return err;
}

/// The last refusal names the store and both its paths. `free`: there is no
/// file at the path `new`, so the store can be moved there.
fn expectRelisted(store: []const u8, old: []const u8, new: []const u8, free: bool) !void {
    const detail = filesystem.takeDetail(error.CommitSetNeedsRepair) orelse return error.TestUnexpectedResult;
    errdefer std.debug.print("detail: {s}\n", .{detail});
    for ([_][]const u8{ store, std.fs.path.basename(old), std.fs.path.basename(new), "zova relocate-stores", "nothing was changed" }) |part| {
        try testing.expect(std.mem.indexOf(u8, detail, part) != null);
    }
    try testing.expectEqual(free, std.mem.indexOf(u8, detail, "is the store's newest one and not an older copy, move it to the saved path") != null);
    if (free) try expectBothWals(detail);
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
    var set = try Set.init();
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
    var set = try Set.init();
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
    var set = try Set.init();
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
    var set = try Set.init();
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

test "#555 a WAL whose commit is damaged or cut short, left at the old name, is refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |short| {
        errdefer std.debug.print("short {}\n", .{short});
        var set = try Set.init();
        defer set.deinit();
        var child = try test_child.spawn(commitStoreAndDie, .{set.main}, .{});
        try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
        try set.rename("stores/images.zova", "old.zova");
        const bytes = try set.tmp.dir.readFileAlloc(testing.io, "stores/images.zova-wal", a, .limited(1 << 20));
        defer a.free(bytes);
        const first = 32 + 24;
        bytes[first + 100] ^= 1;
        try set.tmp.dir.writeFile(testing.io, .{ .sub_path = "stores/images.zova-wal", .data = if (short) bytes[0 .. first + 50] else bytes });
        try testing.expectError(error.CommitSetNeedsRepair, relocateOld(&set, ""));
        _ = try relocateOld(&set, "damaged-frame-ignored");
    }
}

fn commitStoreAndDie(main: [:0]const u8) !void {
    var db = try Database.open(main);
    try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("alone", .{ .dimensions = 2, .metric = .l2 });
    test_child.exit(7);
}

/// A set whose stores take over each other's names (#827): `images` and
/// `default` of `Set`, and a second object store `more`.
const Renamed = struct {
    set: Set,
    moves: [3]StoreMove = undefined,
    count: usize,
    names: []const [2][]const u8,

    const stores = [_]struct { zova.StoreKind, []const u8 }{ .{ .object, "default" }, .{ .vector, "images" }, .{ .object, "more" } };
    /// Per store, its old and its new name.
    const chain = [_][2][]const u8{ .{ "objects.zova", "stores/images.zova" }, .{ "stores/images.zova", "i.zova" } };
    const long_chain = chain[0..1] ++ [_][2][]const u8{ .{ "stores/images.zova", "more.zova" }, .{ "more.zova", "m.zova" } };
    const swap = [_][2][]const u8{ .{ "objects.zova", "stores/images.zova" }, .{ "stores/images.zova", "objects.zova" } };
    const circle = chain[0..1] ++ [_][2][]const u8{ .{ "stores/images.zova", "more.zova" }, .{ "more.zova", "objects.zova" } };
    /// Two stores of one kind; the third is named, but stays.
    const twins = [_][2][]const u8{ .{ "objects.zova", "more.zova" }, .{ "stores/images.zova", "stores/images.zova" }, .{ "more.zova", "objects.zova" } };
    const all = [_][]const [2][]const u8{ &chain, long_chain, &swap, circle, &twins };
    const suffixes = [_][]const u8{ "", "-wal", cwal_set.hidden_wal_suffix };

    /// The process that used the set died after `commits` commits of each
    /// store.
    fn init(names: []const [2][]const u8, replicated: bool, commits: usize) !Renamed {
        var self: Renamed = .{ .set = try Set.init(), .count = names.len, .names = names };
        errdefer self.set.deinit();
        const more = try self.set.path("more.zova");
        try zova.createObjectStore(more);
        {
            var db = try Database.open(self.set.main);
            defer db.deinit();
            try db.bindNamedStore(.object, "more", more);
            if (replicated) try db.enableReplication(.{});
        }
        for (names, self.moves[0..names.len], stores[0..names.len]) |name, *move, store| {
            move.* = .{ .kind = store[0], .name = store[1], .path = try self.set.path(name[1]) };
        }
        try self.die(commits);
        return self;
    }

    fn die(self: *Renamed, commits: usize) !void {
        var child = try test_child.spawn(commitEachAndDie, .{ self.set.main, commits }, .{});
        try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
    }

    /// Rename what `suffix` names of every store, as the user does: all of
    /// them at once.
    fn rename(self: *Renamed, suffix: []const u8, back: bool) !void {
        var buffers: [2][512]u8 = undefined;
        for ([_]bool{ true, false }) |away| for (self.names, 0..) |name, i| {
            const own = try std.fmt.bufPrint(&buffers[0], "{s}{s}", .{ name[if (away == back) 1 else 0], suffix });
            const between = try std.fmt.bufPrint(&buffers[1], "between{d}{s}", .{ i, suffix });
            self.set.rename(if (away) own else between, if (away) between else own) catch |err| if (err != error.FileNotFound) return err;
        };
    }

    fn renameAll(self: *Renamed, back: bool) !void {
        for (suffixes) |suffix| try self.rename(suffix, back);
    }

    fn relocate(self: *Renamed, mutation: []const u8) !void {
        cwal.fault.mutate = mutation;
        defer cwal.fault.mutate = "";
        _ = try Database.relocateStores(self.set.main, self.moves[0..self.count], .{});
    }

    /// What the message says when nothing shows whose WAL it is.
    fn wayOut(self: *Renamed) !void {
        try self.renameAll(true);
        {
            var db = try Database.open(self.set.main);
            db.deinit();
        }
        try self.renameAll(false);
        try self.relocate("");
    }

    /// Refused with `text` in the message, and no file changed.
    fn expectRefused(self: *Renamed, text: []const u8) !void {
        var before = try relocate_tests.Snapshot.take(&self.set);
        defer before.deinit();
        try testing.expectError(error.CommitSetNeedsRepair, self.relocate(""));
        const detail = filesystem.takeDetail(error.CommitSetNeedsRepair) orelse return error.TestUnexpectedResult;
        testing.expect(std.mem.indexOf(u8, detail, text) != null) catch |err| {
            std.debug.print("detail: {s}\n", .{detail});
            return err;
        };
        try before.expectSame(&self.set);
    }

    /// Each store is at its new path and has its own `commits` commits.
    fn expectWhole(self: *Renamed, commits: usize) !void {
        var db = try Database.open(self.set.main);
        defer db.deinit();
        for (self.moves[0..self.count]) |move| {
            var info = (try db.namedStoreInfo(a, move.kind, move.name)).?;
            defer info.deinit(a);
            try testing.expectEqualStrings(move.path, info.path);
        }
        const view = try (try db.storeView(.vector, "images")).vectors();
        try testing.expect(try view.hasVectorCollection("v"));
        for (0..commits) |i| {
            var buffer: [16]u8 = undefined;
            const name = try std.fmt.bufPrint(&buffer, "c{d}", .{i});
            try testing.expect(try view.hasVectorCollection(name));
            var object = try db.getObject(a, zova.objectId(name));
            object.deinit(a);
            var other = try (try (try db.storeView(.object, "more")).objects()).getObject(a, zova.objectId(name));
            other.deinit(a);
        }
        var check = try db.sqlite_db.prepare("pragma integrity_check");
        defer check.deinit();
        try testing.expect(try check.step() == .row);
        try testing.expectEqualStrings("ok", check.columnText(0));
    }
};

fn commitEachAndDie(main: [:0]const u8, commits: usize) !void {
    var db = try Database.open(main);
    const view = try (try db.storeView(.vector, "images")).vectors();
    const more = try (try db.storeView(.object, "more")).objects();
    for (0..commits) |i| {
        var buffer: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&buffer, "c{d}", .{i});
        if (try view.hasVectorCollection(name)) continue;
        try view.createVectorCollection(name, .{ .dimensions = 2, .metric = .l2 });
        _ = try db.putObject(name);
        _ = try more.putObject(name);
    }
    test_child.exit(7);
}

test "#827 a relocation accepts stores that took over each other's names, each with its WAL" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (Renamed.all, 0..) |names, n| for ([_]bool{ false, true }) |replicated| for ([_]usize{ 2, 3 }) |commits| {
        errdefer std.debug.print("arrangement {d}, replicated {}, {d} commits\n", .{ n, replicated, commits });
        var renamed = try Renamed.init(names, replicated, commits);
        defer renamed.set.deinit();
        try renamed.renameAll(false);
        // An open that fails first does not take the proof away.
        if (Database.open(renamed.set.main)) |db| {
            var opened = db;
            opened.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
        try renamed.relocate("");
        try renamed.expectWhole(commits);
    };
}

test "#827 a WAL that stayed beside another store's file is refused, and moving it helps" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (Renamed.all, 0..) |names, n| for ([_]bool{ false, true }) |replicated| {
        errdefer std.debug.print("arrangement {d}, replicated {}\n", .{ n, replicated });
        var renamed = try Renamed.init(names, replicated, 2);
        defer renamed.set.deinit();
        // The store files alone.
        try renamed.rename("", false);
        try renamed.expectRefused("holds commits of the ");
        for (Renamed.suffixes[1..]) |suffix| try renamed.rename(suffix, false);
        try renamed.relocate("");
        try renamed.expectWhole(2);
    };
}

/// Child: every store's WAL has nothing but the frames of a prepare that was
/// aborted.
fn abortPrepareAndDie(main: [:0]const u8) !void {
    var db = try Database.open(main);
    // The first one of a handle makes the marker tables ready, in a commit.
    try abortPrepare(&db, "first", 0x54);
    _ = try db.checkpoint(.truncate);
    try abortPrepare(&db, "undecided", 0x55);
    test_child.exit(7);
}

/// The main file is written too: it then takes the record of the outcome,
/// which is a commit.
fn abortPrepare(db: *Database, name: []const u8, id: u8) !void {
    try db.beginPreparable(.{ .writes = &.{
        .main,
        .{ .store = .{ .kind = .vector, .name = "images" } },
        .{ .store = .{ .kind = .object, .name = "default" } },
        .{ .store = .{ .kind = .object, .name = "more" } },
    } });
    try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection(name, .{ .dimensions = 2, .metric = .l2 });
    _ = try db.putObject(name);
    _ = try (try (try db.storeView(.object, "more")).objects()).putObject(name);
    try db.exec("create table undecided(x)");
    const xid: [16]u8 = @splat(id);
    _ = try db.prepareTransaction(xid);
    if ((try db.resolvePrepared(xid, .abort)).outcome != .aborted) return error.TestUnexpectedResult;
}

test "#555 a WAL that has only the frames of an aborted prepare stays behind, or beside another store's file" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (Renamed.all, 0..) |names, n| for ([_]bool{ false, true }) |replicated| {
        errdefer std.debug.print("arrangement {d}, replicated {}\n", .{ n, replicated });
        var renamed = try Renamed.init(names, replicated, 2);
        defer renamed.set.deinit();
        var child = try test_child.spawn(abortPrepareAndDie, .{renamed.set.main}, .{});
        try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
        const wal = try std.fmt.allocPrint(a, "objects.zova{s}", .{walSuffix(replicated)});
        defer a.free(wal);
        try testing.expect((try renamed.set.tmp.dir.statFile(testing.io, wal, .{})).size > cwal.wal_header_size);
        // The store files alone.
        try renamed.rename("", false);
        try testing.expectError(error.CommitSetNeedsRepair, renamed.relocate("leftovers-as-commits"));
        try renamed.relocate("");
        try renamed.expectWhole(2);
        var db = try Database.open(renamed.set.main);
        defer db.deinit();
        try testing.expect(!try db.hasObject(zova.objectId("undecided")));
        try testing.expect(!try (try (try db.storeView(.vector, "images")).vectors()).hasVectorCollection("undecided"));
        _ = try db.putObject("after");
        _ = try db.checkpoint(.truncate);
    };
}

/// Child: a prepared write to `images`, which a death leaves undecided.
fn prepareAndDie(main: [:0]const u8, commits: usize) !void {
    var db = try Database.open(main);
    for (0..commits) |_| _ = try db.putObject("before");
    try db.beginPreparable(.{ .writes = &.{.{ .store = .{ .kind = .vector, .name = "images" } }} });
    try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("prepared", .{ .dimensions = 2, .metric = .l2 });
    _ = try db.prepareTransaction(@splat(0x27));
    test_child.exit(7);
}

test "#827 a store with a prepared write takes over another store's name, and the write can still be committed" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]usize{ 0, 1 }) |commits| for ([_]bool{ false, true }) |replicated| {
        errdefer std.debug.print("{d} commits, replicated {}\n", .{ commits, replicated });
        var renamed = try Renamed.init(&Renamed.swap, replicated, commits);
        defer renamed.set.deinit();
        var child = try test_child.spawn(prepareAndDie, .{ renamed.set.main, commits }, .{});
        try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
        try renamed.renameAll(false);
        try renamed.relocate("");
        {
            var db = try Database.open(renamed.set.main);
            defer db.deinit();
            try testing.expectEqual(zova.PreparedOutcome.committed, (try db.resolvePrepared(@splat(0x27), .commit)).outcome);
            try testing.expect(try (try (try db.storeView(.vector, "images")).vectors()).hasVectorCollection("prepared"));
        }
        try renamed.expectWhole(commits);
    };
}

test "#827 a lost store is removed while two others have swapped their names" {
    if (!cwal_set.available) return error.SkipZigTest;
    var renamed = try Renamed.init(&Renamed.swap, false, 2);
    defer renamed.set.deinit();
    try renamed.renameAll(false);
    try delete(&renamed.set, "more.zova");
    try delete(&renamed.set, "more.zova-wal");
    const lost = [_]zova.LostStore{.{ .kind = .object, .name = "more" }};
    const options: zova.DropLostStoresOptions = .{ .confirm_data_loss = true, .moves = renamed.moves[0..2] };
    try renamed.rename("-wal", true);
    try testing.expectError(error.CommitSetNeedsRepair, Database.dropLostStores(a, renamed.set.main, &lost, options));
    try renamed.rename("-wal", false);
    var dropped = try Database.dropLostStores(a, renamed.set.main, &lost, options);
    dropped.deinit(a);
    var db = try Database.open(renamed.set.main);
    defer db.deinit();
    try testing.expect(try (try (try db.storeView(.vector, "images")).vectors()).hasVectorCollection("c1"));
    var object = try db.getObject(a, zova.objectId("c1"));
    object.deinit(a);
}

test "#827 nothing shows whose WAL has the taken name: refused, and the way out in the message works" {
    if (!cwal_set.available) return error.SkipZigTest;
    const Unknown = enum { first_commit, died_again, no_snap };
    for ([_][]const [2][]const u8{ &Renamed.swap, &Renamed.chain }, 0..) |names, n| for ([_]bool{ false, true }) |replicated| for (std.enums.values(Unknown)) |unknown| {
        errdefer std.debug.print("arrangement {d}, replicated {}, {t}\n", .{ n, replicated, unknown });
        const commits: usize = if (unknown == .first_commit) 1 else 2;
        var renamed = try Renamed.init(names, replicated, commits);
        defer renamed.set.deinit();
        switch (unknown) {
            // The commit that began a store's WAL is its last one.
            .first_commit => {},
            // A process opened the set again, and died without a commit.
            .died_again => try renamed.die(0),
            .no_snap => try delete(&renamed.set, "main.zova-cwal-snap"),
        }
        try renamed.renameAll(false);
        try renamed.expectRefused("nothing shows whose commits");
        try renamed.wayOut();
        try renamed.expectWhole(commits);
    };
}

test "#827 nothing shows whose WAL has the taken name, with an undecided prepared write: the way out resolves it" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| {
        errdefer std.debug.print("replicated {}\n", .{replicated});
        var renamed = try Renamed.init(&Renamed.swap, replicated, 1);
        defer renamed.set.deinit();
        var child = try test_child.spawn(prepareAndDie, .{ renamed.set.main, 1 }, .{});
        try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
        try renamed.die(0);
        try renamed.renameAll(false);
        try renamed.expectRefused("resolve every prepared transaction that is still undecided");
        try renamed.renameAll(true);
        {
            var db = try Database.open(renamed.set.main);
            defer db.deinit();
            try testing.expectEqual(zova.PreparedOutcome.committed, (try db.resolvePrepared(@splat(0x27), .commit)).outcome);
        }
        try renamed.renameAll(false);
        try renamed.relocate("");
        try renamed.expectWhole(1);
        var db = try Database.open(renamed.set.main);
        defer db.deinit();
        try testing.expect(try (try (try db.storeView(.vector, "images")).vectors()).hasVectorCollection("prepared"));
    }
}

test "#827 nothing shows whose WAL has the taken name, with a lost store: the way out removes it first" {
    if (!cwal_set.available) return error.SkipZigTest;
    var renamed = try Renamed.init(&Renamed.swap, false, 1);
    defer renamed.set.deinit();
    try renamed.renameAll(false);
    try delete(&renamed.set, "more.zova");
    try delete(&renamed.set, "more.zova-wal");
    const lost = [_]zova.LostStore{.{ .kind = .object, .name = "more" }};
    const moves = renamed.moves[0..2];
    try testing.expectError(error.CommitSetNeedsRepair, Database.dropLostStores(a, renamed.set.main, &lost, .{ .confirm_data_loss = true, .moves = moves }));
    const detail = filesystem.takeDetail(error.CommitSetNeedsRepair) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, detail, "remove the lost stores without naming new paths") != null);
    try renamed.renameAll(true);
    var dropped = try Database.dropLostStores(a, renamed.set.main, &lost, .{ .confirm_data_loss = true });
    dropped.deinit(a);
    try renamed.renameAll(false);
    _ = try Database.relocateStores(renamed.set.main, moves, .{});
    var db = try Database.open(renamed.set.main);
    defer db.deinit();
    try testing.expect(try (try (try db.storeView(.vector, "images")).vectors()).hasVectorCollection("c0"));
    var object = try db.getObject(a, zova.objectId("c0"));
    object.deinit(a);
}

test "#827 a store that took a moved store's name must be named too" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| {
        var renamed = try Renamed.init(&Renamed.chain, replicated, 2);
        defer renamed.set.deinit();
        try renamed.renameAll(false);
        var before = try relocate_tests.Snapshot.take(&renamed.set);
        defer before.deinit();
        try testing.expectError(error.CommitSetNeedsRepair, Database.relocateStores(renamed.set.main, renamed.moves[1..2], .{}));
        const detail = filesystem.takeDetail(error.CommitSetNeedsRepair) orelse return error.TestUnexpectedResult;
        try testing.expect(std.mem.indexOf(u8, detail, "name the object_store \"default\" with its present path") != null);
        try before.expectSame(&renamed.set);
        try renamed.relocate("");
        try renamed.expectWhole(2);
    }
}

test "#827 a WAL at the old and at the new name: the message says which one the store used last" {
    if (!cwal_set.available) return error.SkipZigTest;
    const Own = enum { new, old, unknown };
    for ([_]bool{ false, true }) |replicated| for (std.enums.values(Own)) |own| {
        errdefer std.debug.print("{t}, replicated {}\n", .{ own, replicated });
        var renamed = try Renamed.init(&.{.{ "objects.zova", "o.zova" }}, replicated, 2);
        defer renamed.set.deinit();
        try renamed.renameAll(false);
        const wal = if (replicated) cwal_set.hidden_wal_suffix else "-wal";
        var buffers: [2][64]u8 = undefined;
        const new = try std.fmt.bufPrint(&buffers[0], "o.zova{s}", .{wal});
        const old = try std.fmt.bufPrint(&buffers[1], "objects.zova{s}", .{wal});
        if (own == .old) try renamed.set.rename(new, old);
        try renamed.set.tmp.dir.writeFile(testing.io, .{ .sub_path = if (own == .old) new else old, .data = &@as([4096]u8, @splat(1)) });
        if (own == .unknown) try delete(&renamed.set, "main.zova-cwal-snap");
        try renamed.expectRefused(switch (own) {
            .new => "used the second one last",
            .old => "used the first one last",
            .unknown => "nothing shows which of them",
        });
        if (own == .old) {
            try renamed.set.rename(new, "elsewhere");
            try renamed.set.rename(old, new);
        } else try renamed.set.rename(old, "elsewhere");
        try renamed.relocate("");
        try renamed.expectWhole(2);
    };
}

/// Rows of plain SQL tables in the stores (#827): unlike the writes of
/// `commitEachAndDie`, a WAL with these alone does not have the page that
/// names its store.
const Rows = struct {
    const rows = 3;
    /// The two object stores go to names that no store had.
    const free = [_][2][]const u8{ .{ "objects.zova", "o.zova" }, .{ "stores/images.zova", "stores/images.zova" }, .{ "more.zova", "m.zova" } };
    /// `default` takes the name of `more`.
    const taken = [_][2][]const u8{ .{ "objects.zova", "more.zova" }, .{ "stores/images.zova", "stores/images.zova" }, .{ "more.zova", "m.zova" } };

    /// A set whose process died after its own commits of `rows` rows to each
    /// store, and nothing else in the WALs.
    fn init(names: []const [2][]const u8, replicated: bool) !Renamed {
        var renamed = try Renamed.init(names, replicated, 1);
        errdefer renamed.set.deinit();
        {
            var db = try Database.open(renamed.set.main);
            defer db.deinit();
            for (0..3) |i| try exec(&db, i, "create table {s}.u(x)", 0);
        }
        try insert(&renamed);
        return renamed;
    }

    fn insert(renamed: *Renamed) !void {
        var child = try test_child.spawn(insertAndDie, .{renamed.set.main}, .{});
        try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
    }

    fn insertAndDie(main: [:0]const u8) !void {
        var db = try Database.open(main);
        for (0..rows) |n| for (0..3) |i| try exec(&db, i, "insert into {s}.u values ({d})", 10 * i + n);
        test_child.exit(7);
    }

    fn exec(db: *Database, store: usize, comptime sql: []const u8, value: usize) !void {
        var schema_buffer: [64]u8 = undefined;
        const schema = try schemaOf(db, store, &schema_buffer);
        var buffer: [128]u8 = undefined;
        try db.exec(if (comptime std.mem.indexOf(u8, sql, "{d}") != null) try std.fmt.bufPrintSentinel(&buffer, sql, .{ schema, value }, 0) else try std.fmt.bufPrintSentinel(&buffer, sql, .{schema}, 0));
    }

    /// The name that SQL has for a store of `Renamed.stores`.
    fn schemaOf(db: *Database, store: usize, buffer: *[64]u8) ![]const u8 {
        var info = (try db.namedStoreInfo(a, Renamed.stores[store][0], Renamed.stores[store][1])).?;
        defer info.deinit(a);
        var query = try db.sqlite_db.prepare("select name from pragma_database_list where file = ?1");
        defer query.deinit();
        var real: [std.fs.max_path_bytes]u8 = undefined;
        try query.bindText(1, real[0..try std.Io.Dir.cwd().realPathFile(testing.io, info.path, &real)]);
        try testing.expect(try query.step() == .row);
        const name = query.columnText(0);
        @memcpy(buffer[0..name.len], name);
        return buffer[0..name.len];
    }

    /// Every store has its own rows, and no other.
    fn whole(renamed: *Renamed) !bool {
        var db = try Database.open(renamed.set.main);
        defer db.deinit();
        for (0..3) |i| {
            var schema_buffer: [64]u8 = undefined;
            var buffer: [128]u8 = undefined;
            var query = try db.sqlite_db.prepare(try std.fmt.bufPrintSentinel(&buffer, "select count(*), total(x) from {s}.u", .{try schemaOf(&db, i, &schema_buffer)}, 0));
            defer query.deinit();
            try testing.expect(try query.step() == .row);
            if (query.columnInt64(0) != rows or query.columnInt64(1) != 30 * i + 3) return false;
        }
        return true;
    }

    /// Exchange two files beside the stores.
    fn exchange(renamed: *Renamed, comptime one: []const u8, comptime other: []const u8, suffix: []const u8) !void {
        var buffers: [2][64]u8 = undefined;
        const x = try std.fmt.bufPrint(&buffers[0], one ++ "{s}", .{suffix});
        const y = try std.fmt.bufPrint(&buffers[1], other ++ "{s}", .{suffix});
        try renamed.set.rename(x, "between");
        try renamed.set.rename(y, x);
        try renamed.set.rename("between", y);
    }
};

fn walSuffix(replicated: bool) []const u8 {
    return if (replicated) cwal_set.hidden_wal_suffix else "-wal";
}

test "#827 the WAL of another store is refused at a name that no store had, and the message says where it belongs" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| for ([_]bool{ false, true }) |taken| {
        errdefer std.debug.print("replicated {}, taken {}\n", .{ replicated, taken });
        var renamed = try Rows.init(if (taken) &Rows.taken else &Rows.free, replicated);
        defer renamed.set.deinit();
        try renamed.renameAll(false);
        const suffix = walSuffix(replicated);
        if (taken) try Rows.exchange(&renamed, "more.zova", "m.zova", suffix) else try Rows.exchange(&renamed, "o.zova", "m.zova", suffix);
        try renamed.expectRefused("holds commits of the object_store \"more\" and belongs at ");
        try renamed.expectRefused("holds commits of the object_store \"default\" and belongs at ");
        if (taken) try Rows.exchange(&renamed, "more.zova", "m.zova", suffix) else try Rows.exchange(&renamed, "o.zova", "m.zova", suffix);
        try renamed.relocate("");
        try testing.expect(try Rows.whole(&renamed));
    };
}

test "#827 a WAL left at the old name of another store is not called needless" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| {
        errdefer std.debug.print("replicated {}\n", .{replicated});
        var renamed = try Rows.init(&Rows.free, replicated);
        defer renamed.set.deinit();
        try renamed.renameAll(false);
        const suffix = walSuffix(replicated);
        var buffers: [2][64]u8 = undefined;
        const right = try std.fmt.bufPrint(&buffers[0], "m.zova{s}", .{suffix});
        const wrong = try std.fmt.bufPrint(&buffers[1], "objects.zova{s}", .{suffix});
        try renamed.set.rename(right, wrong);
        var text: [96]u8 = undefined;
        try renamed.expectRefused(try std.fmt.bufPrint(&text, "m.zova{s}. Put each at its place", .{suffix}));
        // Something else is at its place: the message must not let it go.
        try renamed.set.tmp.dir.writeFile(testing.io, .{ .sub_path = right, .data = &@as([4096]u8, @splat(1)) });
        try renamed.expectRefused("nothing shows whose they are: keep that file");
        try renamed.set.rename(right, "kept");
        try renamed.set.rename(wrong, right);
        try renamed.relocate("");
        try testing.expect(try Rows.whole(&renamed));
    }
}

test "#827 a store's own WAL under the suffix that its file does not use is refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| for ([_][]const u8{ "more.zova", "m.zova" }) |name| {
        errdefer std.debug.print("replicated {}, {s}\n", .{ replicated, name });
        var renamed = try Rows.init(&Rows.taken, replicated);
        defer renamed.set.deinit();
        try renamed.renameAll(false);
        var buffers: [2][64]u8 = undefined;
        const right = try std.fmt.bufPrint(&buffers[0], "{s}{s}", .{ name, walSuffix(replicated) });
        const wrong = try std.fmt.bufPrint(&buffers[1], "{s}{s}", .{ name, walSuffix(!replicated) });
        try renamed.set.rename(right, wrong);
        var text: [96]u8 = undefined;
        try renamed.expectRefused(try std.fmt.bufPrint(&text, "{s}. Put each at its place", .{right}));
        try renamed.set.rename(wrong, right);
        try renamed.relocate("");
        try testing.expect(try Rows.whole(&renamed));
    };
}

/// `more` was used at `r.zova` through a symbolic link at its recorded path.
/// Then its file alone went to `m.zova`, and `default` to `r.zova` (`taken`)
/// or to `o.zova`.
fn leaveBehindLink(replicated: bool, taken: bool) !Renamed {
    var renamed = try Rows.init(&Rows.free, replicated);
    errdefer renamed.set.deinit();
    const suffix = walSuffix(replicated);
    var buffers: [2][64]u8 = undefined;
    try renamed.set.rename("more.zova", "r.zova");
    try renamed.set.rename(try std.fmt.bufPrint(&buffers[0], "more.zova{s}", .{suffix}), try std.fmt.bufPrint(&buffers[1], "r.zova{s}", .{suffix}));
    try renamed.set.tmp.dir.symLink(testing.io, "r.zova", "more.zova", .{});
    {
        var db = try Database.open(renamed.set.main);
        defer db.deinit();
        for (0..3) |i| try Rows.exec(&db, i, "delete from {s}.u", 0);
    }
    try Rows.insert(&renamed);
    try renamed.set.rename("r.zova", "m.zova");
    const to = if (taken) "r.zova" else "o.zova";
    try renamed.set.rename("objects.zova", to);
    try renamed.set.rename(try std.fmt.bufPrint(&buffers[0], "objects.zova{s}", .{suffix}), if (taken) "default-wal" else try std.fmt.bufPrint(&buffers[1], "o.zova{s}", .{suffix}));
    renamed.moves[0].path = try renamed.set.path(to);
    return renamed;
}

test "#827 a WAL beside the file that a recorded symbolic link leads to is seen" {
    if (!cwal_set.available or builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| for ([_]bool{ false, true }) |taken| {
        errdefer std.debug.print("replicated {}, taken {}\n", .{ replicated, taken });
        var renamed = try leaveBehindLink(replicated, taken);
        defer renamed.set.deinit();
        try renamed.expectRefused(if (taken) "holds commits of the object_store \"more\" and belongs at " else "holds commits that may be missing from the object_store \"more\"");
        const suffix = walSuffix(replicated);
        var buffers: [2][64]u8 = undefined;
        const left = try std.fmt.bufPrint(&buffers[0], "r.zova{s}", .{suffix});
        try renamed.set.rename(left, try std.fmt.bufPrint(&buffers[1], "m.zova{s}", .{suffix}));
        if (taken) try renamed.set.rename("default-wal", left);
        try renamed.relocate("");
        try testing.expect(try Rows.whole(&renamed));
    };
}

test "#827 the message names the place of every misplaced WAL" {
    if (!cwal_set.available) return error.SkipZigTest;
    var renamed = try Renamed.init(Renamed.circle, false, 2);
    defer renamed.set.deinit();
    try renamed.rename("", false);
    for ([_][]const u8{ "3 WAL files are not", "object_store \"default\" and belongs at ", "vector_store \"images\" and belongs at ", "object_store \"more\" and belongs at " }) |text| try renamed.expectRefused(text);
}

test "#827 long paths: the message still names a misplaced WAL and its store" {
    // Windows allows no path that long.
    if (!cwal_set.available or builtin.os.tag == .windows) return error.SkipZigTest;
    const deep = @as([200]u8, @splat('d')) ++ "/" ++ @as([200]u8, @splat('e'));
    const names = [_][2][]const u8{ .{ "objects.zova", deep ++ "/o.zova" }, .{ "stores/images.zova", "stores/images.zova" }, .{ "more.zova", deep ++ "/m.zova" } };
    var renamed = try Renamed.init(&names, false, 2);
    defer renamed.set.deinit();
    try renamed.set.tmp.dir.createDirPath(testing.io, deep);
    try renamed.rename("", false);
    try renamed.set.rename("objects.zova-wal", deep ++ "/m.zova-wal");
    try renamed.set.rename("more.zova-wal", deep ++ "/o.zova-wal");
    for ([_][]const u8{ "2 WAL files are not", "o.zova-wal holds commits of the object_store \"more\"" }) |text| try renamed.expectRefused(text);
}

test "#827 a store has the recorded path of one that the call does not name" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| for ([_]bool{ true, false }) |snapshot| {
        errdefer std.debug.print("replicated {}, snapshot {}\n", .{ replicated, snapshot });
        const names = [_][2][]const u8{ .{ "objects.zova", "more.zova" }, .{ "stores/images.zova", "stores/images.zova" }, .{ "more.zova", "m.zova" } };
        var renamed = try Renamed.init(&names, replicated, 2);
        defer renamed.set.deinit();
        try renamed.renameAll(false);
        if (!snapshot) try renamed.set.tmp.dir.deleteFile(testing.io, "main.zova-cwal-snap");
        renamed.count = 2;
        try renamed.expectRefused("and this call does not name the object_store \"more\"; nothing was changed. Name it with its present path");
        renamed.count = 3;
        if (!snapshot) continue;
        try renamed.relocate("");
        try renamed.expectWhole(2);
    };
}

test "#827 nothing shows whose WAL is at a name that no store had: the file is not blamed, or the result says so" {
    if (!cwal_set.available) return error.SkipZigTest;
    {
        // The WALs name their stores: refused.
        var renamed = try Renamed.init(&Rows.free, false, 2);
        defer renamed.set.deinit();
        try delete(&renamed.set, "main.zova-cwal-snap");
        try renamed.renameAll(false);
        try Rows.exchange(&renamed, "o.zova", "m.zova", "-wal");
        try testing.expectError(error.BoundStoreInvalid, renamed.relocate(""));
        const detail = filesystem.takeDetail(error.BoundStoreInvalid) orelse return error.TestUnexpectedResult;
        try testing.expect(std.mem.indexOf(u8, detail, "o.zova is the file of the object_store \"default\", but ") != null);
        try Rows.exchange(&renamed, "o.zova", "m.zova", "-wal");
        try renamed.relocate("");
        try renamed.expectWhole(2);
    }
    // They do not: README.md says that the result has them as unproven.
    var renamed = try Rows.init(&Rows.free, false);
    defer renamed.set.deinit();
    try delete(&renamed.set, "main.zova-cwal-snap");
    try renamed.renameAll(false);
    try Rows.exchange(&renamed, "o.zova", "m.zova", "-wal");
    const result = try Database.relocateStores(renamed.set.main, renamed.moves[0..3], .{});
    try testing.expectEqual(@as(u32, 0b101), result.unproven & 0b101);
}

test "mutations relocate-taken-refused and relocate-taken-wal: right names are refused, and an unknown WAL is replayed" {
    if (!cwal_set.available) return error.SkipZigTest;
    {
        var renamed = try Renamed.init(&Renamed.chain, false, 2);
        defer renamed.set.deinit();
        try renamed.renameAll(false);
        try testing.expectError(error.CommitSetNeedsRepair, renamed.relocate("relocate-taken-refused"));
        try renamed.relocate("");
        try renamed.expectWhole(2);
    }
    var renamed = try Renamed.init(&Renamed.twins, false, 1);
    defer renamed.set.deinit();
    try renamed.rename("", false);
    if (renamed.relocate("relocate-taken-wal")) |_| {} else |err| try testing.expect(err != error.CommitSetNeedsRepair);
    if (renamed.expectWhole(1)) |_| return error.TestUnexpectedResult else |_| {}
}

/// Stores took each other's names while their WALs stayed behind. Relocate
/// while checks of recorded paths fail: the `at`th, and with `sticky` all after
/// it. Whether one failed.
fn relocateUnsure(renamed: *Renamed, at: u64, sticky: bool) !bool {
    var before = try relocate_tests.Snapshot.take(&renamed.set);
    defer before.deinit();
    const fault = &cwal.fault;
    fault.fail_tag = "check-old-path";
    fault.fail_at = at;
    fault.fail_sticky = sticky;
    fault.fail_seen = 0;
    defer {
        fault.fail_tag = null;
        fault.fail_at = 0;
        fault.fail_sticky = false;
    }
    // The checks that see the wrong WAL refuse in their own words, and so does
    // the one that gets no answer about a recorded path (#922).
    if (renamed.relocate("")) |_| return error.NotRefused else |err| switch (err) {
        error.CommitSetNeedsRepair, error.BoundStoreInvalid, error.CantOpen => {},
        else => return err,
    }
    try before.expectSame(&renamed.set);
    return fault.failSeen() >= at;
}

test "#920 swapped stores whose WALs stayed behind are refused whatever a check of a recorded path says" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Only rows in the WALs, which then do not say whose they are. Without
    // the record of the salts nothing else does either.
    for ([_][]const [2][]const u8{ &Renamed.twins, &Rows.taken }) |names| for ([_]bool{ false, true }) |replicated| for ([_]bool{ false, true }) |record| {
        errdefer std.debug.print("rows to {s}, replicated: {}, record: {}\n", .{ names[2][1], replicated, record });
        var renamed = try Rows.init(names, replicated);
        defer renamed.set.deinit();
        if (!record) try delete(&renamed.set, "main.zova-cwal-snap");
        try renamed.rename("", false);
        for ([_]bool{ false, true }) |sticky| {
            var at: u64 = 1;
            while (try relocateUnsure(&renamed, at, sticky)) at += 1;
            // With the record, the WALs are refused before these checks.
            try testing.expect(at > 1 or record);
        }
        // The names as they were bring everything back.
        try renamed.rename("", true);
        try testing.expect(try Rows.whole(&renamed));
    };
    for (Renamed.all, 0..) |names, n| for ([_]bool{ false, true }) |replicated| {
        errdefer std.debug.print("arrangement {d}, replicated: {}\n", .{ n, replicated });
        var renamed = try Renamed.init(names, replicated, 1);
        defer renamed.set.deinit();
        try renamed.rename("", false);
        for ([_]bool{ false, true }) |sticky| {
            var at: u64 = 1;
            while (try relocateUnsure(&renamed, at, sticky)) at += 1;
        }
        try renamed.rename("", true);
        {
            var db = try Database.open(renamed.set.main);
            db.deinit();
        }
        try renamed.renameAll(false);
        try renamed.relocate("");
        try renamed.expectWhole(1);
    };
}

/// Two stores moved to other names, whose old ones can then not be checked.
const away_names = [_][2][]const u8{ .{ "objects.zova", "o.zova" }, .{ "stores/images.zova", "i.zova" } };

test "#920 stores are moved off paths that can never be checked again, as from a dead disk" {
    if (!cwal_set.available) return error.SkipZigTest;
    const fault = &cwal.fault;
    defer {
        fault.fail_tag = null;
        fault.fail_at = 0;
        fault.fail_sticky = false;
    }
    for ([_]bool{ false, true }) |replicated| for ([_]bool{ false, true }) |lost| {
        errdefer std.debug.print("replicated: {}, a third store is lost: {}\n", .{ replicated, lost });
        var renamed = try Renamed.init(&away_names, replicated, 2);
        defer renamed.set.deinit();
        try renamed.renameAll(false);
        if (lost) for (Renamed.suffixes) |suffix| {
            var buffer: [32]u8 = undefined;
            delete(&renamed.set, try std.fmt.bufPrint(&buffer, "more.zova{s}", .{suffix})) catch |err| if (err != error.FileNotFound) return err;
        };
        fault.fail_tag = "check-old-path";
        fault.fail_at = 1;
        fault.fail_sticky = true;
        fault.fail_seen = 0;
        if (lost) {
            var dropped = try Database.dropLostStores(a, renamed.set.main, &.{.{ .kind = .object, .name = "more" }}, .{ .confirm_data_loss = true, .moves = renamed.moves[0..renamed.count] });
            dropped.deinit(a);
        } else try renamed.relocate("");
        try testing.expect(fault.failSeen() > 0);
        if (!lost) {
            try renamed.expectWhole(2);
            continue;
        }
        var db = try Database.open(renamed.set.main);
        defer db.deinit();
        for ([_][]const u8{ "c0", "c1" }) |name| {
            try testing.expect(try (try (try db.storeView(.vector, "images")).vectors()).hasVectorCollection(name));
            var object = try db.getObject(a, zova.objectId(name));
            object.deinit(a);
        }
    };
}

test "mutations relocate-wal-owners and relocate-linked-wal: a store does not have its own rows" {
    if (!cwal_set.available) return error.SkipZigTest;
    {
        var renamed = try Rows.init(&Rows.free, false);
        defer renamed.set.deinit();
        try renamed.renameAll(false);
        try Rows.exchange(&renamed, "o.zova", "m.zova", "-wal");
        try renamed.relocate("relocate-wal-owners");
        try testing.expect(!try Rows.whole(&renamed));
    }
    if (builtin.os.tag == .windows) return;
    var renamed = try leaveBehindLink(false, false);
    defer renamed.set.deinit();
    try renamed.relocate("relocate-linked-wal");
    try testing.expect(!try Rows.whole(&renamed));
}

test "#827 a relocation of swapped stores killed at any event is finished by the same call or by the way out" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| {
        var event: usize = 1;
        var refused: usize = 0;
        // The sweeps above cover each step of a relocation.
        while (true) : (event += if (replicated) 5 else 2) {
            errdefer std.debug.print("event {d}, replicated {}\n", .{ event, replicated });
            var renamed = try Renamed.init(&Renamed.swap, replicated, 2);
            defer renamed.set.deinit();
            try renamed.renameAll(false);
            var crash: Crash = .{ .files = true };
            const done = try crash.finishesBefore(&renamed.set, event, relocateBoth, .{ renamed.set.main, renamed.moves[0].path, renamed.moves[1].path });
            renamed.relocate("") catch |err| {
                // It opened the set, so nothing shows whose WALs these are,
                // but did not save the new paths.
                if (err != error.CommitSetNeedsRepair or done) return err;
                try renamed.expectRefused("nothing shows whose commits");
                refused += 1;
                try renamed.wayOut();
            };
            try renamed.expectWhole(2);
            if (done) break;
        }
        std.debug.print("replicated {}: finished before event {d}, {d} needed the way out\n", .{ replicated, event, refused });
        try testing.expect(event > 5);
    }
}

test "mutation missing-stamp-erased: a failed open makes the newest file look unproven" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "missing-stamp-erased" }) |mutation| {
        var set = try Set.init();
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
        var set = try Set.init();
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
        var set = try Set.init();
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

/// Relocate a store of a cleanly closed set. The first call cannot read the
/// status of a file the `at`th time; how many files the second one could not
/// prove, or null if there were fewer reads.
fn relocateUnread(at: usize, mutation: []const u8) !?u32 {
    var set = try Set.init();
    defer set.deinit();
    try set.rename("stores/images.zova", "old.zova");
    cwal.fault.fail_seen = 0;
    cwal.fault.fail_at = at;
    cwal.fault.fail_tag = "member-status";
    const first = relocateOld(&set, mutation);
    cwal.fault.fail_tag = null;
    if (cwal.fault.fail_seen < at) {
        try testing.expectEqual(@as(u32, 0), try first);
        return null;
    }
    try testing.expectError(error.CantOpen, first);
    return try relocateOld(&set, "");
}

test "#919 a relocation that could not read a file's status leaves the files proven" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "settle-clean-lost" }) |mutation| {
        var unproven: u32 = 0;
        var at: usize = 1;
        while (try relocateUnread(at, mutation)) |n| : (at += 1) unproven += n;
        std.debug.print("#919 {d} reads of a status, {d} files unproven\n", .{ at - 1, unproven });
        try testing.expect(at > 6);
        try testing.expectEqual(mutation.len == 0, unproven == 0);
    }
}

/// Child: a commit of `images` alone, and the last close of the set.
fn commitImages(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("w", .{ .dimensions = 2, .metric = .l2 });
}

/// End `commitImages` at each CWAL event in turn, move the store's file
/// without its WAL, and relocate it. Returns how many of the files reported
/// as proven lack a commit that the store had with its WAL.
fn provenSweep(stride: usize, seed: ?u64, mutation: []const u8) !usize {
    var crash: Crash = .{ .seed = seed, .mutation = mutation };
    var proven: usize = 0;
    var unproven: usize = 0;
    var lost: usize = 0;
    var wrong: usize = 0;
    var at: usize = 1;
    events: while (at < 2000) : (at += stride) {
        var outcomes: cwal.PowerLossOutcomes = .init(at);
        while (outcomes.next()) {
            var set = try Set.init();
            defer set.deinit();
            const finished = try crash.finishesBefore(&set, at, commitImages, .{set.main});
            // What the store holds with its WAL, read from a copy.
            try copy(&set, "stores/images.zova", "peek.zova");
            copy(&set, "stores/images.zova-wal", "peek.zova-wal") catch |err| if (err != error.FileNotFound) return err;
            const newest = blk: {
                var db = try sqlite.Database.open(try set.path("peek.zova"));
                defer db.deinit();
                var stmt = try db.prepare("select count(*) from _zova_vector_collections where name = 'w'");
                defer stmt.deinit();
                try testing.expect(try stmt.step() == .row);
                break :blk stmt.columnInt64(0) == 1;
            };
            try set.rename("stores/images.zova", "old.zova");
            try delete(&set, "stores/images.zova-wal");
            const is_proven = try relocateOld(&set, "") == 0;
            if (is_proven) proven += 1 else unproven += 1;
            var db = try Database.open(set.main);
            defer db.deinit();
            if (try (try (try db.storeView(.vector, "images")).vectors()).hasVectorCollection("w") != newest) {
                lost += 1;
                if (is_proven) wrong += 1;
            }
            if (finished) {
                try testing.expect(newest and is_proven);
                break :events;
            }
        }
    } else return error.TestUnexpectedResult;
    try crash.report("files moved without the WAL {s}: {d} proven, {d} not; {d} lost the commit, {d} of them proven", .{ mutation, proven, unproven, lost, wrong });
    // Some moved files lacked the commit, and each was reported.
    if (mutation.len == 0) try testing.expect(lost > 0);
    return wrong;
}

test "a file reported as proven lacks no commit, after a kill or a power loss at any event" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectEqual(@as(usize, 0), try provenSweep(3, null, ""));
    var rounds: cwal.PowerLossRounds = .init(true, "");
    while (rounds.next()) |_| try testing.expectEqual(@as(usize, 0), try provenSweep(1, 7, ""));
}

test "mutation snap-clean-unsynced: after a power loss, a file without its last commit looks proven" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expect(try provenSweep(1, 7, "snap-clean-unsynced") > 0);
}

/// What power losses with `seed` did to a relocation, one line per event: how
/// many paths were saved, and what the model kept or lost.
fn powerLossLog(seed: u64) ![]u8 {
    var log: std.ArrayList(u8) = .empty;
    errdefer log.deinit(a);
    var crash: Crash = .{ .seed = seed };
    var at: usize = 1;
    while (at < 2000) : (at += 1) {
        var set = try Set.init();
        defer set.deinit();
        for (moved_names) |names| try set.rename(names[0], names[1]);
        const moves = try movesOf(&set);
        if (try crash.finishesBefore(&set, at, relocateBoth, .{ set.main, moves[0].path, moves[1].path })) return log.toOwnedSlice(a);
        const line = try Crash.readLog(&set);
        defer a.free(line);
        try log.print(a, "event {d}: {d} saved, {s}", .{ at, try savedPaths(&set, &moves), line });
    }
    return error.TestUnexpectedResult;
}

test "the seed of a power loss picks its outcome" {
    if (!cwal_set.available) return error.SkipZigTest;
    const first = try powerLossLog(1);
    defer a.free(first);
    const again = try powerLossLog(1);
    defer a.free(again);
    try testing.expectEqualStrings(first, again);
    for ([_]u64{ 2, 3 }) |seed| {
        const other = try powerLossLog(seed);
        defer a.free(other);
        var differ: usize = 0;
        var lines = std.mem.splitScalar(u8, first, '\n');
        var others = std.mem.splitScalar(u8, other, '\n');
        while (lines.next()) |line| differ += @intFromBool(!std.mem.eql(u8, line, others.next() orelse ""));
        std.debug.print("power loss of a relocation: seeds 1 and {d} differ at {d} of {d} events\n", .{ seed, differ, std.mem.count(u8, first, "\n") });
        try testing.expect(differ > 0);
    }
}

test "a store that only main's WAL lists is named too when its file is missing" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    const later = try set.path("stores/later.zova");
    const own = try set.path("stores/later.zova-cwal-own");
    try zova.createGraphStore(later);
    // Its read keeps the bind in main's WAL, and so does its handle later.
    var other = try Database.openWithOptions(set.main, .{ .read_only = true });
    defer other.deinit();
    try startRead(&other);
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.bindNamedStore(.graph, "later", later);
    }
    try other.rollback();
    try set.rename("stores/later.zova", "stores/moved.zova");
    try set.tmp.dir.deleteFile(testing.io, "stores/later.zova-cwal-own");
    {
        cwal.fault.mutate = "missing-store-attached";
        defer cwal.fault.mutate = "";
        try testing.expectError(error.SqliteError, Database.open(set.main));
        try testing.expect(cwal.os.exists(own));
        try set.tmp.dir.deleteFile(testing.io, "stores/later.zova-cwal-own");
    }
    try set.expectMissing(error.NotZovaDatabase, "graph_store \"later\"", later);
    // So does a handle that was open before the bind.
    try testing.expectError(error.CantOpen, other.begin());
    try testing.expect(std.mem.indexOf(u8, other.sqlite_db.errorMessage(), "the graph_store \"later\" is not at its recorded path") != null);
    // Nothing is made for a store that is not there.
    try testing.expect(!cwal.os.exists(own));

    try set.rename("stores/moved.zova", "stores/later.zova");
    try other.begin();
    try other.rollback();
    var db = try Database.open(set.main);
    defer db.deinit();
    _ = try db.storeView(.graph, "later");
}

/// How the set is open, or was closed, when a store's file goes away (#811).
const Beside = enum { bound_it, checkpointed, reopened, reader, nobody };

test "#811 a missing store file is named whoever has the set open" {
    // Windows does not rename a file that a handle has open.
    if (!cwal_set.available or !cwal.hooks or @import("builtin").os.tag == .windows) return error.SkipZigTest;
    for (std.enums.values(Beside)) |beside| {
        errdefer std.debug.print("#811 beside: {s}\n", .{@tagName(beside)});
        var set = try Set.init();
        defer set.deinit();
        const later = try set.path("stores/later.zova");
        try zova.createGraphStore(later);
        var other: ?Database = try Database.open(set.main);
        defer if (other) |*db| db.deinit();
        try other.?.bindNamedStore(.graph, "later", later);
        switch (beside) {
            .bound_it => {},
            .checkpointed => _ = try other.?.checkpoint(.truncate),
            .reopened, .reader, .nobody => {
                other.?.deinit();
                other = null;
                if (beside != .nobody) other = try Database.openWithOptions(set.main, .{ .read_only = beside == .reader });
            },
        }
        try set.rename("stores/later.zova", "stores/moved.zova");
        const before = try listStores(&set);
        if (beside != .nobody) {
            cwal.fault.mutate = "missing-store-attached";
            defer cwal.fault.mutate = "";
            try testing.expectError(error.SqliteError, Database.open(set.main));
        }
        try set.expectMissing(error.NotZovaDatabase, "graph_store \"later\"", later);
        try testing.expectEqualStrings(before, try listStores(&set));
        try set.rename("stores/moved.zova", "stores/later.zova");
        for ([_]bool{ true, false }) |read_only| {
            var db = try Database.openWithOptions(set.main, .{ .read_only = read_only });
            defer db.deinit();
            _ = try db.storeView(.graph, "later");
        }
    }
}

/// The names in `stores/`, sorted.
fn listStores(set: *Set) ![]const u8 {
    const arena = set.arena.allocator();
    var dir = try set.tmp.dir.openDir(testing.io, "stores", .{ .iterate = true });
    defer dir.close(testing.io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(testing.io)) |entry| try names.append(arena, try arena.dupe(u8, entry.name));
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return std.mem.join(arena, "\n", names.items);
}

test "#811 the only process died after a commit: the missing store is named, and the set needs its file" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    const run = struct {
        fn run(main: [:0]const u8) !void {
            var db = try Database.open(main);
            try commitPair(&db);
            test_child.exit(0);
        }
    }.run;
    var child = try cwal_child.spawn(run, .{set.main}, .{});
    try testing.expectEqual(.finished, try cwal_child.outcome(&child));
    try set.rename("stores/images.zova", "stores/moved.zova");
    try set.expectMissing(error.CommitSetNeedsRepair, "vector_store \"images\"", set.images);
    try set.rename("stores/moved.zova", "stores/images.zova");
    try set.expectOpens();
}

/// Moves the store away between the open's check and SQLite's open.
const LateMove = struct {
    var set: *Set = undefined;
    var moved = false;

    fn hit(name: []const u8) void {
        if (moved or !std.mem.eql(u8, name, "attach-checked")) return;
        moved = true;
        set.rename("stores/later.zova", "stores/moved.zova") catch @panic("rename");
    }
};

test "#811 a store file that goes away after the check is named too" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    const later = try set.path("stores/later.zova");
    try zova.createGraphStore(later);
    var other = try Database.open(set.main);
    defer other.deinit();
    try startRead(&other);
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.bindNamedStore(.graph, "later", later);
    }
    try other.rollback();
    LateMove.set = &set;
    LateMove.moved = false;
    cwal.test_delay.point_hook = LateMove.hit;
    defer cwal.test_delay.point_hook = null;
    try testing.expectError(error.CantOpen, other.begin());
    try testing.expect(LateMove.moved);
    try testing.expect(std.mem.indexOf(u8, other.sqlite_db.errorMessage(), "the graph_store \"later\" is not at its recorded path") != null);
    // SQLite made no empty file in its place.
    try testing.expect(!cwal.os.exists(later));
    try set.rename("stores/moved.zova", "stores/later.zova");
    try other.begin();
    try other.rollback();
}

fn startRead(db: *Database) !void {
    try db.begin();
    var stmt = try db.prepare("select count(*) from t");
    defer stmt.deinit();
    _ = try stmt.step();
}

test "a dead bind whose store file is gone does not keep the set from opening beside another handle" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    const later = try set.path("stores/later.zova");
    try zova.createGraphStore(later);
    var other = try Database.openWithOptions(set.main, .{ .read_only = true });
    defer other.deinit();
    var child = try cwal_child.spawn(bindLater, .{ set.main, later }, .{ .env = &.{.{ "CWAL_KILL", "bind-attached" }} });
    try testing.expectEqual(.killed, try cwal_child.outcome(&child));
    try set.tmp.dir.deleteFile(testing.io, "stores/later.zova");
    {
        var reader = try Database.openWithOptions(set.main, .{ .read_only = true });
        defer reader.deinit();
    }
    try set.expectOpens();
    try other.begin();
    try other.rollback();
}

fn bindLater(main: [:0]const u8, later: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    try db.bindNamedStore(.graph, "later", later);
}
