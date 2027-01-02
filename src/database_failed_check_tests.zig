//! A check whether a file exists that fails, on a disk error or for lack of
//! memory, says nothing about the file (#920). Where "missing" makes Zova
//! delete or overwrite something, or take a set for another kind, the call must
//! fail and leave the files as they are. The same for the store of a dead bind
//! is in replication_crash_tests.zig, and for the names of moved stores in
//! database_relocate_crash_tests.zig. Built with CWAL's test hooks (build.zig:
//! test-cwal-membership).

const builtin = @import("builtin");
const std = @import("std");
const zova = @import("zova.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_child = @import("cwal/child.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");
const node_state = @import("cwal/node_state.zig");
const replication = @import("replication.zig");
const standby_tests = @import("replication_standby_tests.zig");
const support = @import("zova_test_support.zig");
const test_child = @import("test_child.zig");
const Files = @import("database_emptied_file_tests.zig").Files;
const Set = @import("database_moved_store_tests.zig").Set;

const Database = zova.Database;
const Dir = membership.Dir;
const testing = std.testing;
const a = testing.allocator;

/// Which checks fail: the `at`th, and with `on` every later one.
const Fails = struct {
    at: u64,
    on: bool = false,

    const once: Fails = .{ .at = 1 };
    const second: Fails = .{ .at = 2 };
    const always: Fails = .{ .at = 1, .on = true };
    const all = [_]Fails{ once, second, .{ .at = 2, .on = true }, always };

    fn arm(fails: Fails, comptime what: []const u8) void {
        cwal.fault.fail_tag = "check-" ++ what;
        cwal.fault.fail_at = fails.at;
        cwal.fault.fail_sticky = fails.on;
        cwal.fault.fail_seen = 0;
    }

    /// Whether one failed.
    fn disarm(fails: Fails) bool {
        cwal.fault.fail_tag = null;
        cwal.fault.fail_at = 0;
        cwal.fault.fail_sticky = false;
        return cwal.fault.failSeen() >= fails.at;
    }
};

/// `result` failed because a check did, and says so.
fn expectUnsure(result: anyerror!void) !void {
    try testing.expectError(error.CantOpen, result);
    const detail = zova.takeErrorDetail(error.CantOpen) orelse return error.NoDetail;
    errdefer std.debug.print("detail: {s}\n", .{detail});
    try testing.expect(support.testingDetailHas(detail, "the system did not say"));
    try testing.expect(support.testingDetailHas(detail, "nothing was changed"));
}

/// `result` with a mutation `unsure-...`, for which a failed check means
/// missing, as before #920: a failure.
fn expectCaught(result: anyerror!void) !void {
    cwal.fault.mutate = "";
    _ = Fails.always.disarm();
    if (result) |_| return error.MutationMissed else |_| {}
}

fn open(path: [:0]const u8, read_only: bool) anyerror!void {
    var db = try Database.openWithOptions(path, .{ .read_only = read_only });
    db.deinit();
}

// ---------------------------------------------------------------------------
// The state file of the replication history
// ---------------------------------------------------------------------------

/// A closed set that replicates, and its history.
const Source = struct {
    set: Set,
    history: [16]u8,
    state: []const u8,

    fn init() !Source {
        var self: Source = .{ .set = try Set.init(), .history = undefined, .state = undefined };
        errdefer self.set.deinit();
        var db = try Database.open(self.set.main);
        defer db.deinit();
        try db.enableReplication(.{ .policy = .retain });
        self.history = (try node_state.read(self.set.main)).?.current.?;
        self.state = try self.set.path("main.zova-repl/state");
        return self;
    }

    /// The set has the history it began with, and replicates.
    fn expectKept(self: *Source) !void {
        try testing.expect((try node_state.read(self.set.main)).?.role == .enabled);
        for ([_]bool{ true, false }) |read_only| {
            var db = try Database.openWithOptions(self.set.main, .{ .read_only = read_only });
            defer db.deinit();
            try testing.expect(db.replicationEnabled());
            try testing.expectEqualSlices(u8, &self.history, &(try node_state.read(self.set.main)).?.current.?);
            try expectRows(&db, 1);
        }
    }
};

fn expectRows(db: *Database, want: i64) !void {
    var stmt = try db.sqlite_db.prepare("select count(*) from t");
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    try testing.expectEqual(want, stmt.columnInt64(0));
}

fn openSource(fails: Fails, read_only: bool, store_read_only: bool) !void {
    var source = try Source.init();
    defer source.set.deinit();
    if (store_read_only) try support.testingSetReadOnly(source.set.objects, true);
    defer if (store_read_only) support.testingSetReadOnly(source.set.objects, false) catch {};
    fails.arm("state");
    const result = open(source.set.main, read_only);
    const failed = fails.disarm();
    if (failed) try expectUnsure(result) else try result;
    if (fails.at == 1) try testing.expect(failed);
    if (store_read_only) {
        try support.testingSetReadOnly(source.set.objects, false);
        // SQLite gives a new -shm the store's permissions.
        const shm = try source.set.path("objects.zova-shm");
        if (cwal.os.exists(shm)) try support.testingSetReadOnly(shm, false);
    }
    try source.expectKept();
}

test "#920 an open whose check for the replication state fails keeps the history" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (Fails.all) |fails| for ([_]bool{ false, true }) |read_only| for ([_]bool{ false, true }) |store_read_only| {
        errdefer std.debug.print("#920 {any}, reader {}, read-only store {}\n", .{ fails, read_only, store_read_only });
        try openSource(fails, read_only, store_read_only);
    };
}

fn enableAgain(fails: Fails) !void {
    var source = try Source.init();
    defer source.set.deinit();
    {
        var db = try Database.open(source.set.main);
        defer db.deinit();
        fails.arm("state");
        const result = db.enableReplication(.{});
        const failed = fails.disarm();
        if (failed) try expectUnsure(result) else try result;
        if (fails.at == 1) try testing.expect(failed);
        // One failed check leaves the handle as it was.
        if (fails.at == 1 and !fails.on) try db.exec("update t set x = 2");
    }
    try source.expectKept();
}

test "#920 an enable of a set that replicates keeps its history when the check for it fails" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (Fails.all) |fails| {
        errdefer std.debug.print("#920 {any}\n", .{fails});
        try enableAgain(fails);
    }
}

test "#920 a disable whose check fails leaves replication on, and works once repeated" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Fails{ .once, .always }) |fails| {
        errdefer std.debug.print("#920 {any}\n", .{fails});
        var source = try Source.init();
        defer source.set.deinit();
        {
            var db = try Database.open(source.set.main);
            defer db.deinit();
            fails.arm("state");
            const result = db.disableReplication();
            try testing.expect(fails.disarm());
            try expectUnsure(result);
            if (!fails.on) try db.exec("update t set x = 2");
        }
        try source.expectKept();
        var db = try Database.open(source.set.main);
        defer db.deinit();
        try db.disableReplication();
        try testing.expect(!db.replicationEnabled());
        try testing.expect(!cwal.os.exists(@ptrCast(source.state.ptr)));
    }
}

test "#920 an interrupted enable or disable is finished whatever a check says" {
    if (!cwal_set.available) return error.SkipZigTest;
    inline for (.{ .repl_enable_switch, .repl_enable_checkpoints, .repl_enable_protect_store, .repl_enable_protect_main }) |step| {
        errdefer std.debug.print("#920 {t}\n", .{@as(@TypeOf(cwal_set.test_stop.?), step)});
        var set = try Set.init();
        defer set.deinit();
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            cwal_set.test_stop = step;
            try testing.expectError(error.Interrupt, db.enableReplication(.{}));
        }
        try finished(&set);
    }
    inline for (.{ .repl_disable_role, .repl_disable_state, .repl_disable_checkpoints, .repl_disable_unprotect_store, .repl_disable_unprotect_main }) |step| {
        errdefer std.debug.print("#920 {t}\n", .{@as(@TypeOf(cwal_set.test_stop.?), step)});
        var source = try Source.init();
        defer source.set.deinit();
        {
            var db = try Database.open(source.set.main);
            defer db.deinit();
            cwal_set.test_stop = step;
            try testing.expectError(error.Interrupt, db.disableReplication());
        }
        try finished(&source.set);
    }
}

/// The next read-write open finishes the transition and has replication off.
fn finished(set: *Set) !void {
    const fails: Fails = .always;
    fails.arm("state");
    var db = Database.open(set.main) catch |err| {
        _ = fails.disarm();
        return err;
    };
    defer db.deinit();
    _ = fails.disarm();
    try testing.expect(!db.replicationEnabled());
    try testing.expect(!cwal.os.exists(try set.path("main.zova-repl")));
    try expectRows(&db, 1);
}

test "#920 a set without replication does not depend on the check" {
    if (!cwal_set.available) return error.SkipZigTest;
    var source = try Source.init();
    defer source.set.deinit();
    {
        var db = try Database.open(source.set.main);
        defer db.deinit();
        try db.disableReplication();
    }
    // Not a directory: the check for the file in it fails.
    try source.set.tmp.dir.writeFile(testing.io, .{ .sub_path = "main.zova-repl", .data = "the user's" });
    for ([_]bool{ false, true }) |read_only| {
        Fails.always.arm("state");
        const result = open(source.set.main, read_only);
        try testing.expect(!Fails.always.disarm());
        try result;
    }
}

test "#920 a set whose replication state is gone is still switched off" {
    if (!cwal_set.available) return error.SkipZigTest;
    var source = try Source.init();
    defer source.set.deinit();
    try source.set.tmp.dir.deleteFile(testing.io, "main.zova-repl/state");
    // While the system does not say so, nothing changes.
    Fails.always.arm("state");
    const result = open(source.set.main, false);
    try testing.expect(Fails.always.disarm());
    try expectUnsure(result);
    try testing.expect((try node_state.read(source.set.main)).?.role == .enabled);
    var db = try Database.open(source.set.main);
    defer db.deinit();
    try testing.expect(!db.replicationEnabled());
}

test "#920 mutation unsure-state is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    cwal.fault.mutate = "unsure-state";
    try expectCaught(openSource(.always, false, false));
    cwal.fault.mutate = "unsure-state";
    try expectCaught(enableAgain(.once));
}

// ---------------------------------------------------------------------------
// A standby
// ---------------------------------------------------------------------------

const Call = enum { open, relocate, drop };

fn changeStandby(call: Call, main: [:0]const u8, dir: []const u8) anyerror!void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    switch (call) {
        .open => {
            var db = try Database.open(main);
            defer db.deinit();
            try db.exec("create table written(x)");
        },
        .relocate => _ = try Database.relocateStores(main, &.{.{ .kind = .vector, .name = "one", .path = try std.fmt.bufPrintSentinel(&buffer, "{s}/one.zova", .{dir}, 0) }}, .{}),
        .drop => {
            var result = try Database.dropLostStores(a, main, &.{.{ .kind = .vector, .name = "one" }}, .{ .confirm_data_loss = true });
            result.deinit(a);
        },
    }
}

test "#920 a standby is not opened for writing when the check for one fails" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: standby_tests.ZovaStandby = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    var before = try Files.read(fixture.tmp.dir);
    defer before.deinit();
    for (std.enums.values(Call)) |call| for ([_]Fails{ .once, .always }) |fails| {
        errdefer std.debug.print("#920 {t} {any}\n", .{ call, fails });
        fails.arm("standby");
        const result = changeStandby(call, fixture.main, fixture.dir);
        try testing.expect(fails.disarm());
        try expectUnsure(result);
        try testing.expectError(error.ReplicationStandby, changeStandby(call, fixture.main, fixture.dir));
        var after = try Files.read(fixture.tmp.dir);
        defer after.deinit();
        try before.expectSame(&after);
    };
    // A reader does not ask.
    Fails.always.arm("standby");
    const result = open(fixture.main, true);
    try testing.expect(!Fails.always.disarm());
    try result;
}

test "#920 mutation unsure-standby writes to a standby" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: standby_tests.ZovaStandby = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    cwal.fault.mutate = "unsure-standby";
    defer cwal.fault.mutate = "";
    Fails.once.arm("standby");
    const result = changeStandby(.open, fixture.main, fixture.dir);
    try testing.expect(Fails.once.disarm());
    if (result) |_| {} else |err| try testing.expect(err != error.CantOpen and err != error.ReplicationStandby);
}

// ---------------------------------------------------------------------------
// A store that is not in WAL mode
// ---------------------------------------------------------------------------

/// Put the closed store at `path` in the rollback journal, as no Zova does.
fn leaveWal(path: [:0]const u8) !void {
    var raw = try @import("sqlite.zig").Database.open(path);
    defer raw.deinit();
    try raw.exec("pragma journal_mode=delete");
}

/// What an open asks about a listed store: whether it is there, what its
/// header says if the system did not answer that, and once more whether it is
/// there, for the list of members.
const asked = [_][]const u8{ "journal", "journal,check-journal-header", "journal,check-listed" };

/// Open a set with a store out of WAL mode while questions about its stores
/// fail. The second one can be about the other store. Without the `record` of
/// the files, nothing else notices the change.
fn openOutOfWal(images: bool, read_only: bool, fails: Fails, comptime what: []const u8, record: bool) !void {
    var set = try Set.init();
    defer set.deinit();
    try leaveWal(if (images) set.images else set.objects);
    if (!record) try set.tmp.dir.deleteFile(testing.io, "main.zova-cwal-snap");
    var before = try Files.read(set.tmp.dir);
    defer before.deinit();
    fails.arm(what);
    const result = open(set.main, read_only);
    _ = fails.disarm();
    var after = try Files.read(set.tmp.dir);
    defer after.deinit();
    try before.expectSame(&after);
    try testing.expectError(error.BoundStoreInvalid, result);
    try testing.expectError(error.BoundStoreInvalid, open(set.main, read_only));
}

test "#920 a store out of WAL mode is not switched when the check for it fails" {
    if (!cwal_set.available) return error.SkipZigTest;
    inline for (asked) |what| for ([_]bool{ false, true }) |record| for ([_]bool{ false, true }) |images| for ([_]bool{ false, true }) |read_only| for (Fails.all) |fails| {
        errdefer std.debug.print("#920 {s}, record {}, images {}, read-only {}, {any}\n", .{ what, record, images, read_only, fails });
        try openOutOfWal(images, read_only, fails, what, record);
    };
}

test "#920 a set whose stores are in WAL mode opens when that check never works" {
    if (!cwal_set.available) return error.SkipZigTest;
    inline for (asked[0..2]) |what| for ([_]bool{ false, true }) |read_only| {
        errdefer std.debug.print("#920 {s}, read-only {}\n", .{ what, read_only });
        var set = try Set.init();
        defer set.deinit();
        Fails.always.arm(what);
        const result = open(set.main, read_only);
        try testing.expect(Fails.always.disarm());
        try result;
    };
}

/// A read-only open of the standby at `main` shows its stores' vectors.
fn readStandby(main: [:0]const u8) !void {
    var db = try Database.openWithOptions(main, .{ .read_only = true });
    defer db.deinit();
    for ([_][]const u8{ "one", "two" }) |name| {
        const vectors = try (try db.storeView(.vector, name)).vectors();
        try testing.expect(try vectors.hasVector(name, "a"));
    }
}

/// The system does not say what is at `path`, now or later: a link that leads
/// to itself, for want of a dead disk.
fn cutOff(dir: std.Io.Dir, name: []const u8) !void {
    try dir.deleteFile(testing.io, name);
    try dir.symLink(testing.io, std.fs.path.basename(name), name, .{});
    try testing.expectError(error.SymLinkLoop, dir.access(testing.io, name, .{}));
}

test "#920 a standby opens while the paths of its source's stores cannot be checked" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: standby_tests.ZovaStandby = undefined;
    try fixture.init(true);
    defer fixture.deinit();
    for ([_]Fails{ .once, .second, .always }) |fails| {
        errdefer std.debug.print("#920 {any}\n", .{fails});
        fails.arm("journal");
        const result = readStandby(fixture.main);
        try testing.expect(fails.disarm());
        try result;
    }
    // Nor does it matter what the source's file is like then.
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    try leaveWal(try std.fmt.bufPrintSentinel(&buffer, "{s}/one.zova", .{fixture.dir}, 0));
    Fails.always.arm("journal");
    const result = readStandby(fixture.main);
    try testing.expect(Fails.always.disarm());
    try result;
    if (@import("builtin").os.tag == .windows) return;
    for ([_][]const u8{ "one.zova", "two.zova" }) |name| {
        try cutOff(fixture.tmp.dir, name);
        try readStandby(fixture.main);
    }
}

test "#920 an ordinary set does not open while the system does not say what is at a store's path" {
    if (!cwal_set.available or @import("builtin").os.tag == .windows) return error.SkipZigTest;
    for ([_][]const u8{ "objects.zova", "stores/images.zova" }) |name| {
        var set = try Set.init();
        defer set.deinit();
        try cutOff(set.tmp.dir, name);
        for ([_]bool{ true, false }) |read_only| {
            errdefer std.debug.print("#920 {s}, read-only {}\n", .{ name, read_only });
            try testing.expectError(error.CantOpen, open(set.main, read_only));
        }
    }
}

test "#920 mutation unsure-journal is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    cwal.fault.mutate = "unsure-journal";
    try expectCaught(openOutOfWal(false, false, .always, "journal", true));
    // Without the header, only the list of members is left to notice it.
    cwal.fault.mutate = "journal-header-unread";
    try expectCaught(openOutOfWal(false, false, .always, "journal,check-listed", false));
    cwal.fault.mutate = "journal-unchecked-forgotten";
    try expectCaught(openOutOfWal(false, false, .always, "journal,check-journal-header", false));
}

// ---------------------------------------------------------------------------
// A new standby beside a deleted database's files
// ---------------------------------------------------------------------------

/// Create a standby beside `left`, which an old database left, while the
/// check for that name fails.
fn createBeside(left: []const u8, at: u64, on: bool) !void {
    var fixture: standby_tests.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const name = try std.fmt.bufPrint(&buffer, "created.zova{s}", .{left});
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "an old database's" });
    const main = try std.fmt.allocPrintSentinel(a, "{s}/created.zova", .{fixture.dir}, 0);
    defer a.free(main);
    var before = try Files.read(fixture.tmp.dir);
    defer before.deinit();
    const fails: Fails = .{ .at = at, .on = on };
    fails.arm("new-standby");
    const result = replication.Standby.create(main, fixture.bootstrap);
    try testing.expect(fails.disarm());
    // The replication calls' error for a failed read.
    try testing.expectError(error.SqliteError, result);
    try testing.expectError(error.DestinationExists, replication.Standby.create(main, fixture.bootstrap));
    var after = try Files.read(fixture.tmp.dir);
    defer after.deinit();
    try before.expectSame(&after);
}

const left_names = [_][]const u8{ "", "-wal", "-shm", "-prep" };

test "#920 a standby is not created beside a deleted database's files when the check for them fails" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (left_names, 1..) |left, at| for ([_]bool{ false, true }) |on| {
        errdefer std.debug.print("#920 created.zova{s}, every later check fails: {}\n", .{ left, on });
        try createBeside(left, at, on);
    };
}

test "#920 mutation unsure-new-standby is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (left_names[1..], 2..) |left, at| {
        cwal.fault.mutate = "unsure-new-standby";
        try expectCaught(createBeside(left, at, false));
    }
}

// ---------------------------------------------------------------------------
// An emptied file (#792)
// ---------------------------------------------------------------------------

/// Child: commit to main and both stores, then die with the set open.
fn commitAndDie(main: [:0]const u8) !void {
    var db = try Database.open(main);
    const images = try (try db.storeView(.vector, "images")).vectors();
    try db.begin();
    try db.exec("insert into t values (2)");
    _ = try db.putObject("in the WAL");
    try images.createVectorCollection("w", .{ .dimensions = 2, .metric = .l2 });
    try db.commit();
    test_child.exit(0);
}

/// Open the set at `main`, or the file `victim` alone, with SQLite.
fn openEmptied(main: [:0]const u8, victim: [:0]const u8, alone: bool) anyerror!void {
    if (!alone) return open(main, false);
    var db = try @import("database/filesystem.zig").openExisting(victim, .read_write);
    defer db.deinit();
    try db.exec("pragma user_version");
}

/// The file in place of main, or of a store, is empty, and one check fails:
/// the first, then the second, until none does.
fn emptied(store: bool, alone: bool, on: bool) !usize {
    var set = try Set.init();
    defer set.deinit();
    var child = try cwal_child.spawn(commitAndDie, .{set.main}, .{});
    try testing.expect(try cwal_child.outcome(&child) == .finished);
    const victim = if (store) set.objects else set.main;
    const name = if (store) "objects.zova" else "main.zova";
    try testing.expect((try set.tmp.dir.statFile(testing.io, if (store) "objects.zova-wal" else "main.zova-wal", .{})).size > 0);
    var whole = try Files.read(set.tmp.dir);
    defer whole.deinit();
    try set.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "" });
    var before = try Files.read(set.tmp.dir);
    defer before.deinit();
    var at: u64 = 1;
    while (true) : (at += 1) {
        errdefer std.debug.print("#920 emptied {s}, alone {}, check {d}, later ones too: {}\n", .{ name, alone, at, on });
        const fails: Fails = .{ .at = at, .on = on };
        fails.arm("emptied");
        const result = openEmptied(set.main, victim, alone);
        const failed = fails.disarm();
        try testing.expect(std.meta.isError(result));
        var after = try Files.read(set.tmp.dir);
        defer after.deinit();
        for (whole.names.keys(), whole.names.values()) |file, bytes| {
            if (!std.mem.endsWith(u8, file, "-wal")) continue;
            const now = after.names.get(file) orelse return error.WalDeleted;
            try testing.expect(std.mem.eql(u8, bytes, now));
        }
        try before.restore(set.tmp.dir);
        if (!failed) break;
        try testing.expectError(error.CantOpen, result);
        _ = zova.takeErrorDetail(error.CantOpen);
    }
    // The commits are there once the file is back.
    try support.testingNextFileTime();
    try whole.restore(set.tmp.dir);
    var db = try Database.open(set.main);
    defer db.deinit();
    try expectRows(&db, 2);
    var object = try db.getObject(a, zova.objectId("in the WAL"));
    object.deinit(a);
    return at - 1;
}

test "#920 an empty file in place of a database or store keeps its WAL when a check fails" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |store| for ([_]bool{ false, true }) |alone| for ([_]bool{ false, true }) |on| {
        try testing.expect(try emptied(store, alone, on) >= 2);
    };
}

test "#920 mutation unsure-emptied is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    cwal.fault.mutate = "unsure-emptied";
    try expectCaught(if (emptied(true, true, false)) |_| {} else |err| err);
}

// ---------------------------------------------------------------------------
// A store on a disk that answers no call (#922)
// ---------------------------------------------------------------------------

/// A set whose store was at `disk/s.zova`. Its file is now at `new/s.zova`, or
/// an older copy is, and every call on a path under `disk` fails, as on a disk
/// that failed but is still mounted.
const Silent = struct {
    d: Dir,
    main: [:0]const u8,
    old: [:0]const u8,
    new: [:0]const u8,

    const End = enum { closed, died };
    const Copy = enum {
        /// The store's own files, moved.
        moved,
        /// An older copy, from before the last commits.
        older,
        /// The store's file as the last checkpoint left it. The commits after
        /// that are in the WAL on the silent disk.
        checkpointed,
    };

    fn init(end: End, copy: Copy, replicated: bool) !Silent {
        var self: Silent = .{ .d = Dir.init(), .main = undefined, .old = undefined, .new = undefined };
        errdefer self.d.deinit();
        const dir = self.d.tmp.dir;
        for ([_][]const u8{ "disk", "new", "older" }) |name| try dir.createDir(testing.io, name, .default_dir);
        self.main = try self.d.path("m.zova");
        self.old = try self.d.path("disk/s.zova");
        self.new = try self.d.path("new/s.zova");
        try membership.createSet(self.main, self.old);
        {
            var db = try Database.open(self.main);
            defer db.deinit();
            if (replicated) try db.enableReplication(.{});
            try db.exec("create table t(x); create table vector_store.x(a)");
        }
        try dir.copyFile("disk/s.zova", dir, "older/s.zova", testing.io, .{});
        var child = try test_child.spawn(writeAndEnd, .{ self.main, end }, .{});
        try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());
        switch (copy) {
            .older => try dir.rename("older/s.zova", dir, "new/s.zova", testing.io),
            .checkpointed => try dir.rename("disk/s.zova", dir, "new/s.zova", testing.io),
            .moved => for ([_][]const u8{ "", "-wal", "-zwal", "-cwal-own" }) |suffix| {
                var buffers: [2][32]u8 = undefined;
                const from = try std.fmt.bufPrint(&buffers[0], "disk/s.zova{s}", .{suffix});
                const to = try std.fmt.bufPrint(&buffers[1], "new/s.zova{s}", .{suffix});
                dir.rename(from, dir, to, testing.io) catch |err| if (err != error.FileNotFound) return err;
            },
        }
        // A link to itself: every call on a path through it fails.
        try dir.rename("disk", dir, "away", testing.io);
        try dir.symLink(testing.io, "disk", "disk", .{});
        return self;
    }

    fn writeAndEnd(main: [:0]const u8, end: End) !void {
        var db = try Database.open(main);
        // One file in each commit: main does not show that a copy lacks one.
        try db.exec("insert into t values (1); insert into vector_store.x values (1)");
        if (end == .closed) db.deinit() else {
            _ = try db.checkpoint(.full);
            try db.exec("insert into t values (2); insert into vector_store.x values (2)");
        }
        test_child.exit(7);
    }

    fn deinit(self: *Silent) void {
        self.d.deinit();
    }

    fn unmount(self: *Silent) !void {
        try self.d.tmp.dir.deleteFile(testing.io, "disk");
    }

    fn relocate(self: *Silent) anyerror!void {
        _ = try Database.relocateStores(self.main, &.{.{ .kind = .vector, .name = zova.default_store_name, .path = self.new }}, .{});
    }

    fn drop(self: *Silent) anyerror!void {
        var dropped = try Database.dropLostStores(a, self.main, &.{.{ .kind = .vector, .name = zova.default_store_name }}, .{ .confirm_data_loss = true });
        dropped.deinit(a);
    }

    /// The call was refused since the disk does not answer, and says so.
    fn expectRefused(self: *Silent, result: anyerror!void) !void {
        try testing.expectError(error.CantOpen, result);
        const detail = zova.takeErrorDetail(error.CantOpen) orelse return error.NoDetail;
        errdefer std.debug.print("detail: {s}\n", .{detail});
        for ([_][]const u8{ "the system does not say", self.old, "nothing was changed", "unmount it" }) |part| try testing.expect(support.testingDetailHas(detail, part));
    }

    fn expectRows(self: *Silent, rows: i64) !void {
        var db = try Database.open(self.main);
        defer db.deinit();
        try testing.expectEqual(rows, try count(&db, "main.t"));
        try testing.expectEqual(rows, try count(&db, "vector_store.x"));
        try membership.expectHealthy(&db);
    }

    fn count(db: *Database, comptime from: []const u8) !i64 {
        var stmt = try db.prepare("select count(*) from " ++ from);
        defer stmt.deinit();
        try testing.expectEqual(@import("sqlite.zig").Step.row, try stmt.step());
        return stmt.columnInt64(0);
    }
};

/// Whether an older copy of the store was taken in place of what the silent
/// disk may have.
fn silentTakes(end: Silent.End, copy: Silent.Copy, replicated: bool) !bool {
    errdefer std.debug.print("^ {t}, {t}, replicated {}\n", .{ end, copy, replicated });
    var set = try Silent.init(end, copy, replicated);
    defer set.deinit();
    for (0..2) |_| {
        const result = set.relocate();
        if (result) |_| return true else |_| {}
        try set.expectRefused(result);
    }
    return false;
}

test "#922 a store leaves a disk that answers no call, if its file is what the last clean close left" {
    if (!cwal_set.available or builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| {
        errdefer std.debug.print("^ replicated {}\n", .{replicated});
        {
            var set = try Silent.init(.closed, .moved, replicated);
            defer set.deinit();
            try set.relocate();
            try set.expectRows(1);
        }
        // Nothing shows that the disk has no newer commits.
        try testing.expect(!try silentTakes(.died, .moved, replicated));
        try testing.expect(!try silentTakes(.died, .checkpointed, replicated));
        try testing.expect(!try silentTakes(.died, .older, replicated));
        try testing.expect(!try silentTakes(.closed, .older, replicated));
        // What the message says helps.
        var set = try Silent.init(.died, .moved, replicated);
        defer set.deinit();
        try set.expectRefused(set.relocate());
        try set.unmount();
        try set.relocate();
        try set.expectRows(2);
    }
}

test "#922 mutations unsure-old-path and complete-by-live take a store that lacks commits" {
    if (!cwal_set.available or builtin.os.tag == .windows) return error.SkipZigTest;
    defer cwal.fault.mutate = "";
    cwal.fault.mutate = "complete-by-live";
    try testing.expect(try silentTakes(.died, .checkpointed, false));
    cwal.fault.mutate = "unsure-old-path";
    try testing.expect(try unreadOldFileTaken(.always));
}

/// The store's own file is at its old path, and an older copy at the new one.
/// Whether a relocation takes that copy when checks of the old path fail.
fn unreadOldFileTaken(fails: Fails) !bool {
    var set = try Silent.init(.closed, .older, false);
    defer set.deinit();
    try set.unmount();
    try set.d.tmp.dir.rename("away", set.d.tmp.dir, "disk", testing.io);
    fails.arm("old-path");
    const result = set.relocate();
    _ = fails.disarm();
    if (result) |_| return true else |err| if (err != error.BoundStoreExists) try testing.expectEqual(error.CantOpen, err);
    try set.expectRows(1);
    return false;
}

test "#922 an old store file that cannot be checked is not taken for missing" {
    if (!cwal_set.available or builtin.os.tag == .windows) return error.SkipZigTest;
    for (Fails.all) |fails| try testing.expect(!try unreadOldFileTaken(fails));
}

test "#922 a store on a disk that answers no call is not dropped as lost" {
    if (!cwal_set.available or builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_]bool{ false, true }) |replicated| for ([_]Silent.End{ .closed, .died }) |end| {
        errdefer std.debug.print("^ {t}, replicated {}\n", .{ end, replicated });
        var set = try Silent.init(end, .moved, replicated);
        defer set.deinit();
        try set.expectRefused(set.drop());
        cwal.fault.mutate = "unknown-as-absent";
        defer cwal.fault.mutate = "";
        if (set.expectRefused(set.drop())) |_| return error.MutationMissed else |_| {}
        cwal.fault.mutate = "";
    };
    var set = try Silent.init(.closed, .moved, false);
    defer set.deinit();
    try set.unmount();
    try set.drop();
    var db = try Database.open(set.main);
    defer db.deinit();
    try testing.expectEqual(1, try Silent.count(&db, "main.t"));
}

test "#922 salvage leaves a store out whose disk answers no call" {
    if (!cwal_set.available or builtin.os.tag == .windows) return error.SkipZigTest;
    for ([_]Silent.End{ .closed, .died }) |end| {
        var set = try Silent.init(end, .moved, false);
        defer set.deinit();
        var db = try Database.openRefusedCwalSetForSalvageWithExtensions(set.main, zova.bundledExtensionRegistry());
        defer db.deinit();
        var stores = try db.listStores(a);
        defer stores.deinit(a);
        try testing.expectEqual(0, stores.items.len);
        try testing.expectEqual(@as(i64, if (end == .closed) 1 else 2), try Silent.count(&db, "main.t"));
    }
}
