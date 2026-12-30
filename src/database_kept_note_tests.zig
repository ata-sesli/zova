//! Zova notes the size and time of each file it leaves, and refuses a store
//! file that is another one (#631). A call that is refused, fails or dies
//! halfway leaves these notes, so that a later open still sees such a file
//! (#931). Built with CWAL's test hooks (build.zig: test-cwal-membership).

const std = @import("std");
const zova = @import("zova.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");
const drop_tests = @import("database_drop_lost_tests.zig");
const test_child = @import("test_child.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Database = zova.Database;
const setMutation = membership.setMutation;
const Set = drop_tests.Set;

/// How the last process that used the set ended.
const Ended = enum { closed, died };

/// Whether both opens refuse the set because a store's file is another one, and
/// for no other reason.
fn refused(main: [:0]const u8) !bool {
    for ([_]bool{ true, false }) |read_only| {
        var db = Database.openWithOptions(main, .{ .read_only = read_only }) catch |err| {
            try testing.expectEqual(error.CommitSetNeedsRepair, err);
            const detail = zova.takeErrorDetail(err) orelse return error.NoDetail;
            if (std.mem.indexOf(u8, detail, "was changed or replaced outside Zova") == null) return false;
            continue;
        };
        db.deinit();
        return false;
    }
    return true;
}

fn expectOpens(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    try membership.expectHealthy(&db);
}

/// Child: one more row in the store, in its file when the process ends.
fn addRow(main: [:0]const u8, ended: Ended) !void {
    var db = try Database.open(main);
    try db.exec("insert into vector_store.x values (2)");
    switch (ended) {
        .closed => db.deinit(),
        .died => _ = try db.checkpoint(.full),
    }
    test_child.exit(0);
}

/// Another database binds a copy of a store, and an older copy is where the
/// first database has it. Whether that is still refused after a relocation to
/// the other database's file was.
fn refusedRelocationKeeps(ended: Ended) !bool {
    errdefer std.debug.print("^ {t}\n", .{ended});
    var d = membership.Dir.init();
    defer d.deinit();
    const dir = d.tmp.dir;
    const main = try d.path("main.zova");
    const theirs = try d.path("theirs.zova");
    try zova.createVectorStore(try d.path("store.zova"));
    {
        var db = try Database.create(main);
        defer db.deinit();
        try db.bindVectorStore(try d.path("store.zova"));
        try db.exec("create table vector_store.x(a); insert into vector_store.x values (1)");
    }
    for ([_][]const u8{ "older.zova", "theirs.zova" }) |copy| try dir.copyFile("store.zova", dir, copy, testing.io, .{});
    {
        var db = try Database.create(try d.path("other.zova"));
        defer db.deinit();
        try db.bindVectorStore(theirs);
    }
    var child = try test_child.spawn(addRow, .{ main, ended }, .{});
    try testing.expectEqual(test_child.Result{ .exited = 0 }, try child.wait());
    try dir.rename("store.zova", dir, "own.zova", testing.io);
    dir.deleteFile(testing.io, "store.zova-wal") catch |err| if (err != error.FileNotFound) return err;
    try dir.rename("older.zova", dir, "store.zova", testing.io);

    for (0..2) |_| {
        try testing.expectError(error.MemberOwned, Database.relocateStores(main, &.{.{ .kind = .vector, .path = theirs }}, .{}));
        if (!try refused(main)) return false;
    }
    try dir.rename("own.zova", dir, "store.zova", testing.io);
    var db = try Database.open(main);
    defer db.deinit();
    try membership.expectHealthy(&db);
    var stmt = try db.prepare("select count(*) from vector_store.x");
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    try testing.expectEqual(2, stmt.columnInt64(0));
    return true;
}

test "#931: a refused relocation leaves the check for a replaced store file" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(Ended)) |ended| try testing.expect(try refusedRelocationKeeps(ended));
}

test "#931 mutation forgotten-at-claim: it does not" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("forgotten-at-claim");
    defer setMutation("");
    for (std.enums.values(Ended)) |ended| try testing.expect(!try refusedRelocationKeeps(ended));
}

/// A call that changes a set, or takes a changed file for `objects`.
const Call = enum { relocate, remove, protect, checkpoint };

/// The child's exit code: the call failed, went well with one failure, or met
/// none.
const failed = 3;
const passed = 4;
const unmet = 5;

/// Child: `call`, whose `at`th step with one of `tags` fails.
fn callFailing(call: Call, main: [:0]const u8, objects: [:0]const u8, tags: []const u8, at: u32) !void {
    const moves = [_]zova.StoreMove{.{ .kind = .object, .path = objects }};
    var db: Database = undefined;
    switch (call) {
        .relocate, .remove => {},
        .protect => db = try Database.open(main),
        .checkpoint => {
            db = try Database.open(main);
            _ = try db.putObject("later");
        },
    }
    // It reads the environment, which has no failure.
    cwal_set.ensureRegistered();
    cwal.fault.fail_tag = tags;
    cwal.fault.fail_seen = 0;
    cwal.fault.fail_at = at;
    const result: anyerror!void = switch (call) {
        .relocate => if (Database.relocateStores(main, &moves, .{})) |_| {} else |err| err,
        .remove => if (Database.dropLostStores(gpa, main, &.{drop_tests.images}, .{ .confirm_data_loss = true, .moves = &moves })) |_| {} else |err| err,
        .protect => db.enableReplication(.{}),
        .checkpoint => if (db.checkpoint(.full)) |_| {} else |err| err,
    };
    if (cwal.fault.fail_seen < at) test_child.exit(unmet);
    if (result) |_| test_child.exit(passed) else |_| test_child.exit(failed);
}

/// Child: ends without a close, with every commit in the files.
fn dieCheckpointed(main: [:0]const u8) !void {
    var db = try Database.open(main);
    try db.exec("insert into t values (2)");
    _ = try db.checkpoint(.full);
    test_child.exit(0);
}

fn modified(set: *Set, name: []const u8) !std.Io.Timestamp {
    return (try set.tmp.dir.statFile(testing.io, name, .{})).mtime;
}

/// Move the files of `images` away, or back.
fn moveImages(set: *Set, away: bool) !void {
    inline for (.{ "", "-wal", "-shm" }) |suffix| {
        const names = [_][]const u8{ "stores/images.zova" ++ suffix, "away" ++ suffix };
        set.rename(names[@intFromBool(!away)], names[@intFromBool(away)]) catch |err| if (err != error.FileNotFound or suffix.len == 0) return err;
    }
}

const Seen = struct { refused: usize = 0, unseen: usize = 0 };

/// `call` fails at each of its steps with one of `tags`, in a new set each
/// time. Where it left the file of `objects` alone, another file in that place
/// must be refused afterwards: counts whether it was.
fn afterFailures(call: Call, ended: Ended, tags: []const u8) !Seen {
    var seen: Seen = .{};
    var at: u32 = 1;
    while (true) : (at += 1) {
        errdefer std.debug.print("^ {t} after {t}, failure {d} of {s}\n", .{ call, ended, at, tags });
        var set = try Set.init();
        defer set.deinit();
        if (ended == .died) {
            var child = try test_child.spawn(dieCheckpointed, .{set.main}, .{});
            try testing.expectEqual(test_child.Result{ .exited = 0 }, try child.wait());
        }
        const own = try modified(&set, "objects.zova");
        const changes = call == .relocate or call == .remove;
        if (call == .remove) try moveImages(&set, true);
        if (changes) try drop_tests.setModified(&set, "objects.zova", .fromNanoseconds(1_000_000_000));
        const before = try modified(&set, "objects.zova");
        var child = try test_child.spawn(callFailing, .{ call, set.main, set.objects, tags, at }, .{ .env = &.{.{ "CWAL_MUTATE", cwal.fault.mutate }} });
        const result = try child.wait();
        if (result == .exited and result.exited == unmet) return seen;
        if (result != .exited or (result.exited != failed and result.exited != passed)) return error.UnexpectedChildEnd;
        if (call == .remove) try moveImages(&set, false);
        if (changes) {
            // The caller's call counts, or nothing of it does.
            if (result.exited == passed) continue;
        } else {
            if (!std.meta.eql(before, try modified(&set, "objects.zova"))) continue;
            try drop_tests.setModified(&set, "objects.zova", .fromNanoseconds(1_000_000_000));
        }
        if (try refused(set.main)) {
            seen.refused += 1;
            try drop_tests.setModified(&set, "objects.zova", own);
            try expectOpens(set.main);
        } else seen.unseen += 1;
    }
}

/// `mutation`: the rule that the case shows, if any.
const Case = struct { call: Call, ended: Ended, tags: []const u8, mutation: [:0]const u8 };

const cases = [_]Case{
    .{ .call = .relocate, .ended = .closed, .tags = "sync-snap", .mutation = "accepted-flag-cleared" },
    .{ .call = .relocate, .ended = .died, .tags = "sync-snap", .mutation = "accepted-flag-cleared" },
    .{ .call = .relocate, .ended = .died, .tags = "sync-snap", .mutation = "live-lost-unsynced" },
    .{ .call = .remove, .ended = .died, .tags = "sync-snap", .mutation = "live-lost-unsynced,live-not-back" },
    .{ .call = .remove, .ended = .died, .tags = "write-wal,sync-wal", .mutation = "live-not-back" },
    .{ .call = .protect, .ended = .closed, .tags = "raw-file-sync", .mutation = "live-not-back" },
    // The end of the checkpoint notes the unchanged file again.
    .{ .call = .checkpoint, .ended = .closed, .tags = "sync-snap", .mutation = "" },
};

test "#931: a call that fails leaves the check for a replaced store file" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    for (cases) |case| {
        const seen = try afterFailures(case.call, case.ended, case.tags);
        errdefer std.debug.print("^ {t} after {t}, {s}: {any}\n", .{ case.call, case.ended, case.tags, seen });
        try testing.expectEqual(0, seen.unseen);
        try testing.expect(seen.refused != 0);
    }
}

test "#931 mutations accepted-flag-cleared, live-not-back and live-lost-unsynced: it does not" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    defer setMutation("");
    for (cases) |case| {
        if (case.mutation.len == 0) continue;
        setMutation(case.mutation);
        const seen = try afterFailures(case.call, case.ended, case.tags);
        errdefer std.debug.print("^ {t} after {t}, {s}: {any}\n", .{ case.call, case.ended, case.tags, seen });
        try testing.expect(seen.unseen != 0);
    }
}

/// Child: a removal that takes `moved` for `objects`.
fn removeMoving(main: [:0]const u8, moved: [:0]const u8) !void {
    var dropped = try Database.dropLostStores(gpa, main, &.{drop_tests.images}, .{ .confirm_data_loss = true, .moves = &.{.{ .kind = .object, .path = moved }} });
    dropped.deinit(gpa);
}

/// Whether a file that gets the old path of a store is refused, after a removal
/// that takes the store's file at a new path died right before its commit, and
/// the lost store is back.
fn deathBeforeRemovalKeeps() !bool {
    var set = try Set.init();
    defer set.deinit();
    const own = try modified(&set, "objects.zova");
    try set.tmp.dir.copyFile("objects.zova", set.tmp.dir, "moved.zova", testing.io, .{});
    try drop_tests.setModified(&set, "moved.zova", .fromNanoseconds(2_000_000_000));
    try set.rename("objects.zova", "old.zova");
    try moveImages(&set, true);
    const moved = try set.path("moved.zova");
    var child = try test_child.spawn(removeMoving, .{ set.main, moved }, .{ .env = &.{ .{ "CWAL_KILL", "drop-interrupted" }, .{ "CWAL_MUTATE", cwal.fault.mutate } } });
    try testing.expectEqual(.killed, try child.wait());
    try moveImages(&set, false);
    try set.rename("old.zova", "objects.zova");
    try drop_tests.setModified(&set, "objects.zova", .fromNanoseconds(1_000_000_000));
    if (!try refused(set.main)) return false;
    // The caller names the file to use, as the refusal says.
    try drop_tests.setModified(&set, "objects.zova", own);
    _ = try Database.relocateStores(set.main, &.{.{ .kind = .object, .path = set.objects }}, .{});
    try expectOpens(set.main);
    return true;
}

test "#931: a removal that dies before its commit leaves the check for a replaced store file" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    try testing.expect(try deathBeforeRemovalKeeps());
}

test "#931 mutation drop-stamps-late: it does not" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    setMutation("drop-stamps-late");
    defer setMutation("");
    try testing.expect(!try deathBeforeRemovalKeeps());
}
