//! `Database.relocateStores` (#629, notes/cwal-moved-store-file.md): the
//! repair of a set whose store files were moved, and what it refuses.
//! Kills and mutations: database_relocate_crash_tests.zig.

const std = @import("std");
const builtin = @import("builtin");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const filesystem = @import("database/filesystem.zig");
const sqlite = @import("sqlite.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const node_state = if (cwal_set.available) @import("cwal/node_state.zig") else struct {};
const history_fx = @import("replication_history_tests.zig");
const testingMakePlain = @import("zova_test_support.zig").testingMakePlain;
const testingDetailHas = @import("zova_test_support.zig").testingDetailHas;
pub const Set = @import("database_moved_store_tests.zig").Set;

const Database = zova.Database;
const StoreMove = zova.StoreMove;
const testing = std.testing;
const a = testing.allocator;

/// Every file of the set's directory with its bytes, without the
/// coordination files and wal-indexes, which an open may write.
pub const Snapshot = struct {
    files: std.StringHashMapUnmanaged([]u8) = .empty,

    pub fn take(set: *Set) !Snapshot {
        var self: Snapshot = .{};
        errdefer self.deinit();
        var dir = try set.tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
        defer dir.close(testing.io);
        var walker = try dir.walk(a);
        defer walker.deinit();
        while (try walker.next(testing.io)) |entry| {
            if (entry.kind != .file or std.mem.indexOf(u8, entry.basename, "-cwal-") != null or std.mem.endsWith(u8, entry.basename, "-shm")) continue;
            // An empty WAL is no WAL.
            const bytes = try dir.readFileAlloc(testing.io, entry.path, a, .limited(64 << 20));
            if (bytes.len == 0) {
                a.free(bytes);
                continue;
            }
            errdefer a.free(bytes);
            try self.files.put(a, try a.dupe(u8, entry.path), bytes);
        }
        return self;
    }

    pub fn deinit(self: *Snapshot) void {
        var it = self.files.iterator();
        while (it.next()) |entry| {
            a.free(entry.key_ptr.*);
            a.free(entry.value_ptr.*);
        }
        self.files.deinit(a);
    }

    pub fn expectSame(self: *const Snapshot, set: *Set) !void {
        var now = try take(set);
        defer now.deinit();
        try testing.expectEqual(self.files.count(), now.files.count());
        var it = self.files.iterator();
        while (it.next()) |entry| try testing.expectEqualSlices(u8, entry.value_ptr.*, now.files.get(entry.key_ptr.*) orelse return error.TestUnexpectedResult);
    }
};

fn relocate(set: *Set, moves: []const StoreMove) !u32 {
    return (try Database.relocateStores(set.main, moves, .{})).unproven;
}

/// The relocation is refused with `err`, whose detail has `text` (null: not
/// checked), and changes no file.
fn expectRefused(set: *Set, err: zova.Error, text: ?[]const u8, moves: []const StoreMove) !void {
    var before = try Snapshot.take(set);
    defer before.deinit();
    try testing.expectError(err, relocate(set, moves));
    if (text) |t| {
        const detail = filesystem.takeDetail(err) orelse return error.TestUnexpectedResult;
        testing.expect(testingDetailHas(detail, t)) catch |e| {
            std.debug.print("detail: {s}\n", .{detail});
            return e;
        };
    }
    try before.expectSame(set);
}

/// A copy whose modification time is its own. Windows' clock moves every
/// 15.6 ms: without the waits, the copy, the last commit before it and the
/// next one can get the same time, and an older copy then has the stamp of
/// the newest file.
fn copy(set: *Set, from: []const u8, to: []const u8) !void {
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try set.tmp.dir.copyFile(from, set.tmp.dir, to, testing.io, .{});
    try testing.io.sleep(.fromMilliseconds(20), .awake);
}

fn delete(set: *Set, name: []const u8) !void {
    try set.tmp.dir.deleteFile(testing.io, name);
}

/// Set the file's modification time to one long past.
fn makeOld(set: *Set, name: []const u8) !void {
    const file = try set.tmp.dir.openFile(testing.io, name, .{ .mode = .read_write });
    defer file.close(testing.io);
    try file.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } } });
}

/// The stamp the last close recorded for the file that has `now`.
fn recordedStamp(set: *Set, now: cwal.FileStamp) !cwal.FileStamp {
    const bytes = try set.tmp.dir.readFileAlloc(testing.io, "main.zova-cwal-snap", a, .limited(1 << 20));
    defer a.free(bytes);
    const page = try a.create(cwal.SnapPage);
    defer a.destroy(page);
    @memcpy(std.mem.asBytes(page), bytes[0..@sizeOf(cwal.SnapPage)]);
    for (page.stamps) |stamp| if (stamp.ino == now.ino) return stamp;
    return error.TestUnexpectedResult;
}

fn exec(set: *Set, sql: [:0]const u8) !void {
    var db = try Database.open(set.main);
    defer db.deinit();
    try db.exec(sql);
}

/// The set opens read-write and read-only, holds what `Set.init` wrote in
/// each member and `rows` rows of `t`, and has its stores at `objects` and
/// `images`.
fn expectSet(set: *Set, objects: []const u8, images: []const u8, rows: i64) !void {
    for ([_]bool{ false, true }) |read_only| {
        var db = try Database.openWithOptions(set.main, .{ .read_only = read_only });
        defer db.deinit();
        var stmt = try db.sqlite_db.prepare("select count(*) from t");
        defer stmt.deinit();
        try testing.expect(try stmt.step() == .row);
        try testing.expectEqual(rows, stmt.columnInt64(0));
        var object = try db.getObject(a, zova.objectId("payload"));
        defer object.deinit(a);
        try testing.expectEqualStrings("payload", object.bytes);
        const view = try (try db.storeView(.vector, "images")).vectors();
        try testing.expect(try view.hasVectorCollection("v"));
        for ([_]zova.StoreKind{ .object, .vector }, [_][]const u8{ "default", "images" }, [_][]const u8{ objects, images }) |kind, name, path| {
            var info = (try db.namedStoreInfo(a, kind, name)).?;
            defer info.deinit(a);
            try testing.expectEqualStrings(path, info.path);
        }
    }
}

test "relocateStores saves the new paths of moved stores, and a second call changes nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try set.rename("stores", "new");
    try set.rename("objects.zova", "new/objects.zova");
    const moves = [_]StoreMove{
        .{ .kind = .vector, .name = "images", .path = try set.path("new/images.zova") },
        .{ .kind = .object, .path = try set.path("new/objects.zova") },
    };
    // A user meets a failed open first: it must not lose the stamps, which
    // show that both files are as the last close left them (D4).
    try set.expectMissing(error.NotZovaDatabase, "object_store \"default\"", set.objects);
    try testing.expectEqual(@as(u32, 0), try relocate(&set, &moves));
    try expectSet(&set, moves[1].path, moves[0].path, 1);
    var after = try Snapshot.take(&set);
    defer after.deinit();
    try testing.expectEqual(@as(u32, 0), try relocate(&set, &moves));
    try after.expectSame(&set);
}

test "relocateStores works with the sets an open can meet: replication, a prepared store write, commits only in the WALs" {
    if (!cwal_set.available) return error.SkipZigTest;
    { // A replication source.
        var set = try Set.init();
        defer set.deinit();
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.enableReplication(.{});
            try db.exec("insert into t values (2)");
        }
        try set.rename("stores/images.zova", "images.zova");
        const path = try set.path("images.zova");
        try testing.expectEqual(@as(u32, 0), try relocate(&set, &.{.{ .kind = .vector, .name = "images", .path = path }}));
        try expectSet(&set, set.objects, path, 2);
        var db = try Database.open(set.main);
        defer db.deinit();
        const status = try db.replicationStatus(a);
        try testing.expect(!status.invalidated);
    }
    { // A prepared transaction on the moved store.
        var set = try Set.init();
        defer set.deinit();
        const xid: zova.PreparedXid = @splat(0x29);
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.beginPreparable(.{ .writes = &.{.{ .store = .{ .kind = .vector, .name = "images" } }} });
            try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("prepared", .{ .dimensions = 2, .metric = .l2 });
            _ = try db.prepareTransaction(xid);
        }
        try set.rename("stores/images.zova", "images.zova");
        const path = try set.path("images.zova");
        _ = try relocate(&set, &.{.{ .kind = .vector, .name = "images", .path = path }});
        var db = try Database.open(set.main);
        defer db.deinit();
        try testing.expectEqual(zova.PreparedOutcome.committed, (try db.resolvePrepared(xid, .commit)).outcome);
        try testing.expect(try (try (try db.storeView(.vector, "images")).vectors()).hasVectorCollection("prepared"));
    }
    { // A crash's files: the whole set copied while a handle has it open.
        var set = try Set.init();
        defer set.deinit();
        const main = try set.path("crashed.zova");
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.begin();
            try db.exec("insert into t values (2)");
            try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("w", .{ .dimensions = 2, .metric = .l2 });
            try db.commit();
            for ([_][2][]const u8{
                .{ "main.zova", "crashed.zova" },            .{ "main.zova-wal", "crashed.zova-wal" },
                .{ "objects.zova", "o.zova" },               .{ "stores/images.zova", "i.zova" },
                .{ "stores/images.zova-wal", "i.zova-wal" },
            }) |names| try copy(&set, names[0], names[1]);
        }
        for ([_][]const u8{ "main.zova", "objects.zova", "stores/images.zova" }) |name| try delete(&set, name);
        set.main = main;
        const moves = [_]StoreMove{ .{ .kind = .object, .path = try set.path("o.zova") }, .{ .kind = .vector, .name = "images", .path = try set.path("i.zova") } };
        // No clean close: nothing shows that a file is the newest.
        try testing.expectEqual(@as(u32, 3), try relocate(&set, &moves));
        try expectSet(&set, moves[0].path, moves[1].path, 2);
        var db = try Database.open(set.main);
        defer db.deinit();
        try testing.expect(try (try (try db.storeView(.vector, "images")).vectors()).hasVectorCollection("w"));
    }
}

test "#930 mutation relocate-unlisted-unsaid: a missing store hides that the set has no such store" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try set.rename("stores/images.zova", "images.zova");
    cwal.fault.mutate = "relocate-unlisted-unsaid";
    defer cwal.fault.mutate = "";
    try expectRefused(&set, error.CommitSetNeedsRepair, null, &.{.{ .kind = .vector, .name = "other", .path = try set.path("images.zova") }});
}

test "relocateStores refuses a file that is not the bound store, and changes nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try set.rename("stores/images.zova", "images.zova");
    const new = try set.path("images.zova");
    const images: StoreMove = .{ .kind = .vector, .name = "images", .path = new };

    try expectRefused(&set, error.InvalidArgument, null, &.{});
    try expectRefused(&set, error.InvalidArgument, "names the vector_store \"images\" twice", &.{ images, images });
    try expectRefused(&set, error.InvalidArgument, "for the vector_store \"images\" and for the object_store \"default\"", &.{ images, .{ .kind = .object, .path = new } });
    try expectRefused(&set, error.NotZovaPath, null, &.{.{ .kind = .vector, .name = "images", .path = try set.path("images.db") }});
    try expectRefused(&set, error.NotZovaDatabase, null, &.{.{ .kind = .vector, .name = "images", .path = try set.path("none.zova") }});
    try expectRefused(&set, error.CantOpen, null, &.{.{ .kind = .vector, .name = "images", .path = try set.path("none/images.zova") }});
    try expectRefused(&set, error.BoundStoreNotFound, "\"other\"", &.{ images, .{ .kind = .vector, .name = "other", .path = try set.path("objects.zova") } });
    // Nor does a store that is missing too, and that the call does not name,
    // hide that the set has no such store.
    try expectRefused(&set, error.BoundStoreNotFound, "lists no vector_store \"other\"", &.{.{ .kind = .vector, .name = "other", .path = new }});

    const foreign = try set.path("foreign.zova");
    try zova.createVectorStore(foreign);
    try expectRefused(&set, error.BoundStoreInvalid, foreign, &.{.{ .kind = .vector, .name = "images", .path = foreign }});
    // Refused before the set is opened: no file is made beside it.
    for ([_][]const u8{ "foreign.zova-cwal-own", "foreign.zova-wal", "foreign.zova-shm" }) |name| {
        try testing.expectError(error.FileNotFound, set.tmp.dir.access(testing.io, name, .{}));
    }
    // The other bound store, and main.
    try expectRefused(&set, error.BoundStoreInvalid, null, &.{.{ .kind = .vector, .name = "images", .path = set.objects }});
    try expectRefused(&set, error.BoundStoreInvalid, null, &.{.{ .kind = .vector, .name = "images", .path = set.main }});
    try set.tmp.dir.writeFile(testing.io, .{ .sub_path = "text.zova", .data = "not a database" });
    try testing.expect(std.meta.isError(relocate(&set, &.{.{ .kind = .vector, .name = "images", .path = try set.path("text.zova") }})));

    if (builtin.os.tag != .windows) {
        try set.tmp.dir.hardLink("images.zova", set.tmp.dir, "link.zova", testing.io, .{});
        try expectRefused(&set, error.MemberOwned, new, &.{images});
        try delete(&set, "link.zova");
    }

    // Another copy, or commits, at the old path.
    try copy(&set, "images.zova", "stores/images.zova");
    try expectRefused(&set, error.BoundStoreExists, set.images, &.{images});
    try delete(&set, "stores/images.zova");
    try set.tmp.dir.writeFile(testing.io, .{ .sub_path = "stores/images.zova-wal", .data = &@as([4096]u8, @splat(1)) });
    try expectRefused(&set, error.CommitSetNeedsRepair, "images.zova-wal", &.{images});
    try delete(&set, "stores/images.zova-wal");

    // A second missing store that is not listed.
    try set.rename("objects.zova", "o.zova");
    try expectRefused(&set, error.NotZovaDatabase, "object_store \"default\"", &.{images});
    try set.rename("o.zova", "objects.zova");

    // The refusals lost no stamp, and another store at the old path is no
    // obstacle.
    try set.rename("foreign.zova", "stores/images.zova");
    try testing.expectEqual(@as(u32, 0), try relocate(&set, &.{images}));
    try expectSet(&set, set.objects, new, 1);
}

test "relocateStores accepts a symbolic link to the new file at the old path" {
    if (!cwal_set.available or builtin.os.tag == .windows) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try set.rename("stores/images.zova", "images.zova");
    try set.tmp.dir.symLink(testing.io, "../images.zova", "stores/images.zova", .{});
    const path = try set.path("images.zova");
    try testing.expectEqual(@as(u32, 0), try relocate(&set, &.{.{ .kind = .vector, .name = "images", .path = path }}));
    try delete(&set, "stores/images.zova");
    try expectSet(&set, set.objects, path, 1);
}

test "relocateStores refuses a plain WAL set, a standby, an open set and a prepared transaction on main" {
    if (!cwal_set.available) return error.SkipZigTest;
    {
        var set = try Set.init();
        defer set.deinit();
        try testingMakePlain(set.main, .done);
        try set.rename("stores/images.zova", "images.zova");
        try expectRefused(&set, error.MigrationRequired, "run `zova migrate <source> <destination>`", &.{.{ .kind = .vector, .name = "images", .path = try set.path("images.zova") }});
    }
    var set = try Set.init();
    defer set.deinit();
    const new = try set.path("images.zova");
    const moves = [_]StoreMove{.{ .kind = .vector, .name = "images", .path = new }};
    // The close of a handle whose file was renamed records no stamps.
    const unproven: u32 = if (builtin.os.tag == .windows) 0 else 1;
    {
        // Compared while no handle is open: a handle that wrote nothing
        // changes no file at its close either.
        var before = try Snapshot.take(&set);
        defer before.deinit();
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            try testing.expectError(error.Busy, relocate(&set, &.{.{ .kind = .object, .path = set.objects }}));
            if (builtin.os.tag != .windows) {
                // This handle still has the renamed file open.
                try set.rename("stores/images.zova", "images.zova");
                try testing.expectError(error.Busy, relocate(&set, &moves));
            }
        }
        if (builtin.os.tag != .windows) try set.rename("images.zova", "stores/images.zova");
        try before.expectSame(&set);
        try set.rename("stores/images.zova", "images.zova");
    }
    try set.tmp.dir.createDir(testing.io, "main.zova-standby", .default_dir);
    try expectRefused(&set, error.ReplicationStandby, "standby", &moves);
    try set.tmp.dir.deleteDir(testing.io, "main.zova-standby");
    try testing.expectEqual(unproven, try relocate(&set, &moves));

    const xid: zova.PreparedXid = @splat(0x62);
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.beginPreparable(.{ .writes = &.{.main} });
        try db.exec("insert into t values (2)");
        _ = try db.prepareTransaction(xid);
    }
    try set.rename("images.zova", "again.zova");
    const again = [_]StoreMove{.{ .kind = .vector, .name = "images", .path = try set.path("again.zova") }};
    try expectRefused(&set, error.Busy, "prepared transaction", &again);
    // The way out the message gives.
    if (builtin.os.tag == .windows) return;
    try set.tmp.dir.symLink(testing.io, "again.zova", "images.zova", .{});
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        _ = try db.resolvePrepared(xid, .commit);
    }
    try delete(&set, "images.zova");
    try testing.expectEqual(@as(u32, 0), try relocate(&set, &again));
    try expectSet(&set, set.objects, again[0].path, 2);
}

test "relocateStores and an older copy: refused where the markers or the last bind show it, reported as unproven where only the stamp does" {
    if (!cwal_set.available) return error.SkipZigTest;
    { // A commit of main and the store followed the copy.
        var set = try Set.init();
        defer set.deinit();
        try copy(&set, "stores/images.zova", "old.zova");
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.begin();
            try db.exec("insert into t values (2)");
            try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("w", .{ .dimensions = 2, .metric = .l2 });
            try db.commit();
        }
        try set.rename("stores/images.zova", "newest.zova");
        try expectRefused(&set, error.CommitSetNeedsRepair, "older copy", &.{.{ .kind = .vector, .name = "images", .path = try set.path("old.zova") }});
        const newest = try set.path("newest.zova");
        try testing.expectEqual(@as(u32, 0), try relocate(&set, &.{.{ .kind = .vector, .name = "images", .path = newest }}));
        try expectSet(&set, set.objects, newest, 2);
    }
    { // Only a commit of the store alone followed it.
        var set = try Set.init();
        defer set.deinit();
        // One old time for both: the last commit moves the store's, however
        // long a clock tick is. A stamp that missed the commit would match.
        // Main's too, or the open refuses the store alone as changed (#631).
        try makeOld(&set, "main.zova");
        try makeOld(&set, "stores/images.zova");
        try copy(&set, "stores/images.zova", "old.zova");
        try makeOld(&set, "old.zova");
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("w", .{ .dimensions = 2, .metric = .l2 });
        }
        const old: StoreMove = .{ .kind = .vector, .name = "images", .path = try set.path("old.zova") };
        const older = cwal.os.fileStamp((try set.path("old.zova")).ptr).?;
        const newest = cwal.os.fileStamp(set.images.ptr).?;
        // The size cannot tell them apart.
        try testing.expectEqual(newest.size, older.size);
        const recorded = try recordedStamp(&set, newest);
        errdefer std.debug.print("older copy: {any}\nnewest file: {any}\nrecorded at the last close: {any}\n", .{ older, newest, recorded });
        try delete(&set, "stores/images.zova");
        try testing.expectEqual(@as(u32, 2), try relocate(&set, &.{ .{ .kind = .object, .path = set.objects }, old }));
        try expectSet(&set, set.objects, old.path, 1);
    }
    { // The store was bound again since.
        var set = try Set.init();
        defer set.deinit();
        try copy(&set, "stores/images.zova", "old.zova");
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.unbindNamedStore(.vector, "images");
            try db.bindNamedStore(.vector, "images", set.images);
        }
        try set.rename("stores/images.zova", "newest.zova");
        try expectRefused(&set, error.BoundStoreInvalid, "last bound", &.{.{ .kind = .vector, .name = "images", .path = try set.path("old.zova") }});
        try testing.expectEqual(@as(u32, 0), try relocate(&set, &.{.{ .kind = .vector, .name = "images", .path = try set.path("newest.zova") }}));
    }
}

/// What makes the last close leave frames in the WAL of `images`.
pub const KeptWal = enum { prepared_store, replication_source, other_reader };

/// Commit the collection "w" to `images` alone, close the set with that
/// commit in the store's WAL only, and move the store's file, with the WAL
/// or without it. The new path.
pub fn moveWithKeptWal(set: *Set, cause: KeptWal, with_wal: bool) ![:0]const u8 {
    var reader: ?sqlite.Database = null;
    defer if (reader) |*r| r.deinit();
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        if (cause == .replication_source) try db.enableReplication(.{});
        if (cause == .other_reader) {
            reader = try sqlite.Database.open(set.images);
            try reader.?.exec("pragma query_only = 1; begin; select count(*) from sqlite_schema");
        }
        try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("w", .{ .dimensions = 2, .metric = .l2 });
        if (cause == .prepared_store) {
            try db.beginPreparable(.{ .writes = &.{.{ .store = .{ .kind = .vector, .name = "images" } }} });
            try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("prepared", .{ .dimensions = 2, .metric = .l2 });
            _ = try db.prepareTransaction(@splat(0x31));
        }
        // As a replication source closes while it cannot copy its frames
        // (`cwal.Conn.replCloseRule`).
        if (cause != .other_reader) _ = sqlite.c.sqlite3_db_config(db.sqlite_db.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
    }
    const suffix = if (cause == .replication_source) cwal_set.hidden_wal_suffix else "-wal";
    const wal = if (cause == .replication_source) "stores/images.zova" ++ cwal_set.hidden_wal_suffix else "stores/images.zova-wal";
    try testing.expect((try set.tmp.dir.statFile(testing.io, wal, .{})).size > 32);
    try set.rename("stores/images.zova", "images.zova");
    var buffer: [32]u8 = undefined;
    if (with_wal) try set.rename(wal, try std.fmt.bufPrint(&buffer, "images.zova{s}", .{suffix})) else try delete(set, wal);
    return set.path("images.zova");
}

test "a store file moved without the WAL that held its last commit is reported as unproven" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (std.enums.values(KeptWal)) |cause| for ([_]bool{ true, false }) |with_wal| {
        // Windows renames no file that a connection has open.
        if (cause == .other_reader and builtin.os.tag == .windows) continue;
        var set = try Set.init();
        defer set.deinit();
        const moves = [_]StoreMove{.{ .kind = .vector, .name = "images", .path = try moveWithKeptWal(&set, cause, with_wal) }};
        errdefer std.debug.print("{t}, {s} its WAL\n", .{ cause, if (with_wal) "with" else "without" });
        try testing.expectEqual(@as(u32, 1), try relocate(&set, &moves));
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            try testing.expectEqual(with_wal, try (try (try db.storeView(.vector, "images")).vectors()).hasVectorCollection("w"));
        }
        // The close emptied the WAL, so the file holds every commit again.
        try set.rename("images.zova", "again.zova");
        try testing.expectEqual(@as(u32, 0), try relocate(&set, &.{.{ .kind = .vector, .name = "images", .path = try set.path("again.zova") }}));
    };
}

test "relocateStores refuses a store file that is not in WAL mode" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try set.rename("stores/images.zova", "images.zova");
    const new = try set.path("images.zova");
    const moves = [_]StoreMove{.{ .kind = .vector, .name = "images", .path = new }};
    for ([_][:0]const u8{ "pragma journal_mode = delete", "pragma journal_mode = wal" }, [_]bool{ true, false }) |sql, refused| {
        {
            var file = try sqlite.Database.open(new);
            defer file.deinit();
            try file.exec(sql);
        }
        if (refused) try expectRefused(&set, error.BoundStoreInvalid, "not WAL", &moves) else _ = try relocate(&set, &moves);
    }
    try expectSet(&set, set.objects, new, 1);
}

test "relocateStores refuses a replication source whose hidden WAL was left at the old path" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    const moves = [_]StoreMove{.{ .kind = .vector, .name = "images", .path = try moveWithKeptWal(&set, .replication_source, true) }};
    const new_wal = "images.zova" ++ cwal_set.hidden_wal_suffix;
    const old_wal = "stores/images.zova" ++ cwal_set.hidden_wal_suffix;
    try set.rename(new_wal, old_wal);
    try expectRefused(&set, error.CommitSetNeedsRepair, old_wal, &moves);
    // The way out the message gives keeps the commit in that WAL.
    try set.rename(old_wal, new_wal);
    _ = try relocate(&set, &moves);
    var db = try Database.open(set.main);
    defer db.deinit();
    try testing.expect(try (try (try db.storeView(.vector, "images")).vectors()).hasVectorCollection("w"));
}

test "relocateStores refuses a copied set with prepared transactions of the original" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    const xid: zova.PreparedXid = @splat(0x47);
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.beginPreparable(.{ .writes = &.{.{ .store = .{ .kind = .vector, .name = "images" } }} });
        try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("prepared", .{ .dimensions = 2, .metric = .l2 });
        _ = try db.prepareTransaction(xid);
    }
    try set.rename("stores/images.zova", "images.zova");
    const moves = [_]StoreMove{.{ .kind = .vector, .name = "images", .path = try set.path("images.zova") }};
    // Main's copy is another file, so another installation.
    try set.rename("main.zova", "original.zova");
    try copy(&set, "original.zova", "main.zova");
    try expectRefused(&set, error.CommitSetNeedsRepair, "another installation", &moves);
    // The original installation is repaired and resolves it.
    try delete(&set, "main.zova");
    try set.rename("original.zova", "main.zova");
    _ = try relocate(&set, &moves);
    var db = try Database.open(set.main);
    defer db.deinit();
    try testing.expectEqual(zova.PreparedOutcome.committed, (try db.resolvePrepared(xid, .commit)).outcome);
}

// `save` holds the set alone, and such a write does not ask the backpressure
// gate (`cwal.Conn.aloneWrite`), so `relocateStores` never fails with
// `ReplicationBackpressure`. A set that does not open could not acknowledge
// or forget a standby either.
test "relocateStores repairs a replication source whose history is at its limit under backpressure" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.enableReplication(.{});
    }
    {
        var db = try history_fx.open(set.main);
        defer db.deinit();
        const id = (try db.historyPosition()).history_id;
        db.cwal_conn.?.repl.?.rotate_bytes = 1;
        for (1..4) |k| {
            try db.exec("insert into t values (randomblob(4000))");
            try testing.expectEqual(@as(u64, k), try history_fx.cut(&db));
            if (k == 1) try db.acknowledge("standby", .{ .history_id = id, .k = 1 }, .{ .history_id = id, .k = 1 });
        }
        try db.setReplicationOptions(.{ .policy = .backpressure, .retention_limit_bytes = 1 });
        try testing.expectError(error.ReplicationBackpressure, db.exec("insert into t values (2)"));
    }
    try set.rename("stores/images.zova", "images.zova");
    const moves = [_]StoreMove{.{ .kind = .vector, .name = "images", .path = try set.path("images.zova") }};
    try testing.expectEqual(@as(u32, 0), try relocate(&set, &moves));
    try expectSet(&set, set.objects, moves[0].path, 4);
    var db = try history_fx.open(set.main);
    defer db.deinit();
    // The limit still holds for every other write.
    try testing.expectError(error.ReplicationBackpressure, db.exec("insert into t values (2)"));
    try testing.expect(!(try db.replicationStatus(a)).invalidated);
    try db.forgetStandby("standby");
    // The next envelope has the commit of the new path.
    try testing.expectEqual(@as(u64, 4), try history_fx.cut(&db));
    const envelope = try db.readEnvelope(a, (try db.historyPosition()).history_id, 4);
    defer a.free(envelope);
    try testing.expect(std.mem.indexOf(u8, envelope, moves[0].path) != null);
    try testing.expect(!(try db.replicationStatus(a)).invalidated);
}

fn setRole(set: *Set, role: node_state.Role) !void {
    var node = (try node_state.read(set.main)) orelse return error.TestUnexpectedResult;
    node.role = role;
    try node_state.write(set.main, &node);
}

fn expectRole(set: *Set, role: node_state.Role) !void {
    try testing.expectEqual(role, (try node_state.read(set.main)).?.role);
}

test "relocateStores finishes an interrupted enable, disable or promotion, and stops where it cannot" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]node_state.Role{ .enabling, .disabling, .promoting }) |role| {
        errdefer std.debug.print("role {t}\n", .{role});
        var set = try Set.init();
        defer set.deinit();
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.enableReplication(.{});
            // A promoted standby has replication off.
            if (role == .promoting) try db.disableReplication();
        }
        try setRole(&set, role);
        try set.rename("stores/images.zova", "images.zova");
        const path = try set.path("images.zova");
        const moves = [_]StoreMove{.{ .kind = .vector, .name = "images", .path = path }};
        if (role == .promoting) {
            // The new node state cannot be written: a directory has its
            // temporary name.
            try set.tmp.dir.createDirPath(testing.io, "main.zova-node.new/kept");
            try expectRefused(&set, error.CantOpen, null, &moves);
            try expectRole(&set, .promoting);
            try set.tmp.dir.deleteTree(testing.io, "main.zova-node.new");
        }
        _ = try relocate(&set, &moves);
        try expectRole(&set, if (role == .promoting) .promoted else .disabled);
        try expectSet(&set, set.objects, path, 1);
    }
    // A disable that a power loss interrupted in a pre-release build: the
    // moved store has a plain header beside a hidden WAL with frames.
    var set = try Set.init();
    defer set.deinit();
    const new = try moveWithKeptWal(&set, .replication_source, true);
    const wal = "images.zova" ++ cwal_set.hidden_wal_suffix;
    try set.rename(wal, "kept");
    try set.rename("images.zova", "stores/images.zova");
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        cwal_set.test_stop = .repl_disable_unprotect_main;
        try testing.expectError(error.Interrupt, db.disableReplication());
    }
    try set.rename("stores/images.zova", "images.zova");
    try set.rename("kept", wal);
    const moves = [_]StoreMove{.{ .kind = .vector, .name = "images", .path = new }};
    try expectRefused(&set, error.CommitSetNeedsRepair, "plain header", &moves);
    try expectRole(&set, .disabling);
    try delete(&set, wal);
    _ = try relocate(&set, &moves);
    try expectRole(&set, .disabled);
    try expectSet(&set, set.objects, new, 1);
}

test "relocateStores keeps an online index build, which resumes to its end" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.exec("create table indexed(id integer primary key, v integer); with recursive s(i) as (select 1 union all select i + 1 from s where i < 10000) insert into indexed select i, i % 97 from s");
        const build = (try db.startIndexBuild(a, "create index ix on indexed(v)", .{}, null)).?;
        defer build.deinit();
        try testing.expect(!try build.step());
    }
    try set.rename("stores/images.zova", "images.zova");
    const path = try set.path("images.zova");
    try testing.expectEqual(@as(u32, 0), try relocate(&set, &.{.{ .kind = .vector, .name = "images", .path = path }}));
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        var status = (try db.indexBuildStatus(a, "ix")) orelse return error.TestUnexpectedResult;
        defer status.deinit(a);
        try testing.expectEqual(Database.IndexBuildState.incomplete, status.state);
        const build = try db.resumeIndexBuild(a, "ix", .{});
        defer build.deinit();
        try build.run();
        try testing.expect(try db.indexBuildStatus(a, "ix") == null);
        var stmt = try db.sqlite_db.prepare("select count(*) from indexed indexed by ix where v >= 0");
        defer stmt.deinit();
        try testing.expect(try stmt.step() == .row);
        try testing.expectEqual(@as(i64, 10000), stmt.columnInt64(0));
    }
    try expectSet(&set, set.objects, path, 1);
}

test "relocateStores repairs a cleanly closed set that was moved as a whole, main included" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    // Every file is moved, those beside main too, first one by one and then
    // by a rename of their directory, which changes no file's times.
    try set.tmp.dir.createDir(testing.io, "one", .default_dir);
    var names: std.ArrayList([]const u8) = .empty;
    {
        var dir = try set.tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
        defer dir.close(testing.io);
        var it = dir.iterate();
        while (try it.next(testing.io)) |entry| {
            if (!std.mem.eql(u8, entry.name, "one")) try names.append(set.arena.allocator(), try set.arena.allocator().dupe(u8, entry.name));
        }
    }
    for (names.items) |name| try set.rename(name, try std.fmt.allocPrint(set.arena.allocator(), "one/{s}", .{name}));
    for ([_][]const u8{ "one", "two" }) |dir| {
        const old_objects = set.objects;
        if (std.mem.eql(u8, dir, "two")) try set.rename("one", dir);
        set.main = try set.path(try std.fmt.allocPrint(set.arena.allocator(), "{s}/main.zova", .{dir}));
        set.objects = try set.path(try std.fmt.allocPrint(set.arena.allocator(), "{s}/objects.zova", .{dir}));
        set.images = try set.path(try std.fmt.allocPrint(set.arena.allocator(), "{s}/stores/images.zova", .{dir}));
        if (std.mem.eql(u8, dir, "two")) try set.expectMissing(error.CantOpen, "object_store \"default\"", old_objects);
        try testing.expectEqual(@as(u32, 0), try relocate(&set, &.{
            .{ .kind = .object, .path = set.objects },
            .{ .kind = .vector, .name = "images", .path = set.images },
        }));
        try expectSet(&set, set.objects, set.images, 1);
    }
}

test "a relocation that recovery failed leaves the files proven" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try set.rename("stores/images.zova", "images.zova");
    const moves = [_]StoreMove{.{ .kind = .vector, .name = "images", .path = try set.path("images.zova") }};
    {
        // A connection outside Zova keeps recovery from owning the store.
        var reader = try sqlite.Database.open(set.objects);
        defer reader.deinit();
        try reader.exec("begin; select count(*) from sqlite_schema");
        try testing.expectError(error.Busy, relocate(&set, &moves));
    }
    try testing.expectEqual(@as(u32, 0), try relocate(&set, &moves));
}

test "a relocation that could not save its paths leaves an unproven file unproven" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    const xid: zova.PreparedXid = @splat(0x13);
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.beginPreparable(.{ .writes = &.{.main} });
        try db.exec("insert into t values (2)");
        _ = try db.prepareTransaction(xid);
    }
    try copy(&set, "stores/images.zova", "copy.zova");
    try set.rename("stores/images.zova", "original.zova");
    const moves = [_]StoreMove{.{ .kind = .vector, .name = "images", .path = try set.path("copy.zova") }};
    try expectRefused(&set, error.Busy, "prepared transaction", &moves);
    // The original comes back for the resolution.
    try set.rename("original.zova", "stores/images.zova");
    try set.rename("copy.zova", "kept.zova");
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        _ = try db.resolvePrepared(xid, .abort);
    }
    try delete(&set, "stores/images.zova");
    try set.rename("kept.zova", "copy.zova");
    try testing.expectEqual(@as(u32, 1), try relocate(&set, &moves));
}

test "relocateStores moves all 30 stores of a full set in one call" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    var moves: [30]StoreMove = undefined;
    moves[0] = .{ .kind = .object, .path = try set.path("new/objects.zova") };
    moves[1] = .{ .kind = .vector, .name = "images", .path = try set.path("new/images.zova") };
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        for (moves[2..], 2..) |*move, i| {
            const name = try std.fmt.allocPrint(set.arena.allocator(), "s{d}", .{i});
            const file = try std.fmt.allocPrint(set.arena.allocator(), "stores/{s}.zova", .{name});
            const path = try set.path(file);
            try zova.createVectorStore(path);
            try db.bindNamedStore(.vector, name, path);
            move.* = .{ .kind = .vector, .name = name, .path = try set.path(try std.fmt.allocPrint(set.arena.allocator(), "new/{s}.zova", .{name})) };
        }
    }
    try set.rename("stores", "new");
    try set.rename("objects.zova", "new/objects.zova");
    try expectRefused(&set, error.CantOpen, "\"s29\"", moves[0..29]);
    try testing.expectEqual(@as(u32, 0), try relocate(&set, &moves));
    try expectSet(&set, moves[0].path, moves[1].path, 1);
}

test "relocateStores and dropLostStores name the file whose full path is too long for SQLite" {
    // Windows allows no path that long.
    if (!cwal_set.available or builtin.os.tag == .windows) return error.SkipZigTest;
    const limit = @as(usize, @intCast(sqlite.c.sqlite3_vfs_find(null).*.mxPathname)) - 8;
    for ([_]bool{ false, true }) |main| for ([_]usize{ limit, limit + 1, limit + 7, limit + 8, limit + 200 }) |bytes| {
        errdefer std.debug.print("main {}, {d} bytes\n", .{ main, bytes });
        var set = try Set.init();
        defer set.deinit();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const base = try set.tmp.dir.realPathFile(testing.io, ".", &buffer);
        // A name takes at most 255 bytes.
        const name = try set.arena.allocator().alloc(u8, bytes - base - 1);
        @memset(name, 'd');
        var at: usize = 200;
        while (at + 10 < name.len) : (at += 200) name[at] = '/';
        @memcpy(name[name.len - 7 ..], "/x.zova");
        try set.tmp.dir.createDirPath(testing.io, name[0 .. name.len - 7]);
        try set.rename(if (main) "main.zova" else "stores/images.zova", name);
        const file = try set.path(name);
        if (main) set.main = file;
        const moves = [_]StoreMove{.{ .kind = .vector, .name = "images", .path = if (main) set.images else file }};
        if (bytes == limit) {
            _ = try relocate(&set, &moves);
            var db = try Database.open(set.main);
            db.deinit();
            continue;
        }
        // Up to 7 bytes too long, SQLite opens a store, but not its WAL.
        const err: zova.Error = if (!main and bytes < limit + 8) error.BoundStoreInvalid else error.CantOpen;
        var text: [160]u8 = undefined;
        const expected = try std.fmt.bufPrint(&text, "the full path of the {s} has {d} bytes, and SQLite takes at most {d}; nothing was changed", .{ if (main) "main file" else "vector_store \"images\"", bytes, limit });
        try expectRefused(&set, err, expected, &moves);
        try delete(&set, "objects.zova");
        try testing.expectError(err, Database.dropLostStores(a, set.main, &.{.{ .kind = .object, .name = "default" }}, .{ .confirm_data_loss = true, .moves = &moves }));
        try testing.expect(std.mem.indexOf(u8, filesystem.takeDetail(err) orelse return error.TestUnexpectedResult, expected) != null);
    };
}
