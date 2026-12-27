//! `Database.dropLostStores` (#630, notes/cwal-store-file-safety.md section
//! 4.2): what a set holds after its lost stores are removed, and what the
//! call refuses. Kills, power losses and mutations:
//! database_drop_lost_crash_tests.zig.

const std = @import("std");
const builtin = @import("builtin");
const zova = @import("zova.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const cwal_set = @import("database/cwal_set.zig");
const filesystem = @import("database/filesystem.zig");
const history_fx = @import("replication_history_tests.zig");
const testingMakePlain = @import("zova_test_support.zig").testingMakePlain;
const Snapshot = @import("database_relocate_tests.zig").Snapshot;
pub const Set = @import("database_moved_store_tests.zig").Set;

const Database = zova.Database;
const LostStore = zova.LostStore;
const testing = std.testing;
const a = testing.allocator;

pub const images: LostStore = .{ .kind = .vector, .name = "images" };
pub const objects: LostStore = .{ .kind = .object };

pub fn drop(set: *Set, stores: []const LostStore) !void {
    return dropWith(set, stores, &.{});
}

pub fn dropWith(set: *Set, stores: []const LostStore, prepared: []const zova.PreparedChoice) !void {
    var dropped = try Database.dropLostStores(a, set.main, stores, .{ .confirm_data_loss = true, .prepared = prepared });
    defer dropped.deinit(a);
    try expectDropped(set, dropped.dropped.items, stores);
}

/// `dropLostStores` with `moves`. Returns `unproven`.
pub fn dropMoving(set: *Set, stores: []const LostStore, moves: []const zova.StoreMove) !u32 {
    var dropped = try Database.dropLostStores(a, set.main, stores, .{ .confirm_data_loss = true, .moves = moves });
    defer dropped.deinit(a);
    try expectDropped(set, dropped.dropped.items, stores);
    return dropped.unproven;
}

/// The call fails with `err`, whose detail has `text`, and changes no file.
pub fn expectRefusedMoving(set: *Set, err: zova.Error, text: []const u8, stores: []const LostStore, moves: []const zova.StoreMove) !void {
    var before = try Snapshot.take(set);
    defer before.deinit();
    try testing.expectError(err, dropMoving(set, stores, moves));
    const detail = filesystem.takeDetail(err) orelse return error.TestUnexpectedResult;
    testing.expect(std.mem.indexOf(u8, detail, text) != null) catch |e| {
        std.debug.print("detail: {s}\n", .{detail});
        return e;
    };
    try before.expectSame(set);
}

fn expectDropped(set: *Set, dropped: []const zova.StoreInfo, stores: []const LostStore) !void {
    try testing.expectEqual(stores.len, dropped.len);
    for (stores) |store| {
        for (dropped) |info| {
            if (info.kind != store.kind or !std.mem.eql(u8, info.name, store.name)) continue;
            try testing.expectEqualStrings(if (store.kind == .object) set.objects else set.images, info.path);
            break;
        } else return error.TestUnexpectedResult;
    }
}

/// The call fails with `err`, whose detail has `text` (null: not checked),
/// and changes no file.
pub fn expectRefused(set: *Set, err: zova.Error, text: ?[]const u8, stores: []const LostStore) !void {
    return expectRefusedWith(set, err, if (text) |t| &.{t} else &.{}, stores, &.{});
}

/// `expectRefused` with a detail that has all of `texts`.
pub fn expectRefusedWith(set: *Set, err: zova.Error, texts: []const []const u8, stores: []const LostStore, prepared: []const zova.PreparedChoice) !void {
    var before = try Snapshot.take(set);
    defer before.deinit();
    try testing.expectError(err, dropWith(set, stores, prepared));
    if (texts.len != 0) {
        const detail = filesystem.takeDetail(err) orelse return error.TestUnexpectedResult;
        for (texts) |text| testing.expect(std.mem.indexOf(u8, detail, text) != null) catch |e| {
            std.debug.print("detail: {s}\n", .{detail});
            return e;
        };
    }
    try before.expectSame(set);
}

pub fn delete(set: *Set, name: []const u8) !void {
    try set.tmp.dir.deleteFile(testing.io, name);
}

pub fn setModified(set: *Set, name: []const u8, time: std.Io.Timestamp) !void {
    const file = try set.tmp.dir.openFile(testing.io, name, .{ .mode = .read_write });
    defer file.close(testing.io);
    try file.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = time } });
}

fn rowCount(db: *Database) !i64 {
    var stmt = try db.sqlite_db.prepare("select count(*) from t");
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

/// The path column of the store in main.
pub fn expectPath(set: *Set, store: LostStore, path: []const u8) !void {
    var db = try Database.open(set.main);
    defer db.deinit();
    var info = (try db.namedStoreInfo(a, store.kind, store.name)).?;
    defer info.deinit(a);
    try testing.expectEqualStrings(path, info.path);
}

/// The set opens read-write and read-only with only the stores in `left`,
/// which hold what `Set.init` wrote, and with `rows` rows of `t`.
pub fn expectLeft(set: *Set, left: []const LostStore, rows: i64) !void {
    for ([_]bool{ false, true }) |read_only| {
        var db = try Database.openWithOptions(set.main, .{ .read_only = read_only });
        defer db.deinit();
        try testing.expectEqual(rows, try rowCount(&db));
        var stores = try db.listStores(a);
        defer stores.deinit(a);
        try testing.expectEqual(left.len, stores.items.len);
        for (left) |store| switch (store.kind) {
            .object => {
                var object = try db.getObject(a, zova.objectId("payload"));
                object.deinit(a);
            },
            .vector => try testing.expect(try (try (try db.storeView(.vector, store.name)).vectors()).hasVectorCollection("v")),
            .graph => unreachable,
        };
    }
}

test "dropLostStores removes each kind of loss, and the set works without the store" {
    if (!cwal_set.available) return error.SkipZigTest;
    const cases = [_]struct { gone: []const []const u8, lost: []const LostStore, left: []const LostStore }{
        .{ .gone = &.{"stores/images.zova"}, .lost = &.{images}, .left = &.{objects} },
        .{ .gone = &.{"stores"}, .lost = &.{images}, .left = &.{objects} },
        .{ .gone = &.{"objects.zova"}, .lost = &.{objects}, .left = &.{images} },
        .{ .gone = &.{ "objects.zova", "stores" }, .lost = &.{ images, objects }, .left = &.{} },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var set = try Set.init();
        defer set.deinit();
        for (case.gone) |name| try set.tmp.dir.deleteTree(testing.io, name);
        try testing.expect(std.meta.isError(Database.open(set.main)));
        try drop(&set, case.lost);
        try expectLeft(&set, case.left, 1);
        // The removal is done: a second call changes nothing.
        try expectRefused(&set, error.BoundStoreNotFound, "an earlier call", case.lost);
        // A commit over every file that is left, and a new store in the
        // place of the lost one.
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.begin();
            try db.exec("insert into t values (2)");
            if (case.left.len == 1 and case.left[0].kind == .object) _ = try db.putObject("more");
            try db.commit();
            if (case.lost.len == 1 and case.lost[0].kind == .vector) {
                const path = try set.path("again.zova");
                try zova.createVectorStore(path);
                try db.bindNamedStore(.vector, "images", path);
                try testing.expect(!try (try (try db.storeView(.vector, "images")).vectors()).hasVectorCollection("v"));
            }
        }
        var db = try Database.open(set.main);
        defer db.deinit();
        try testing.expectEqual(@as(i64, 2), try rowCount(&db));
    }
}

test "dropLostStores refuses what is not a lost store of the set, and changes nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    // Nothing is lost.
    try expectRefused(&set, error.BoundStoreExists, set.images, &.{images});
    try expectRefused(&set, error.BoundStoreNotFound, "graph_store", &.{.{ .kind = .graph, .name = "images" }});
    try set.rename("stores/images.zova", "images.zova");

    try expectRefused(&set, error.InvalidArgument, null, &.{});
    try expectRefused(&set, error.InvalidArgument, null, &.{ images, images });
    try expectRefused(&set, error.InvalidArgument, null, &.{.{ .kind = .vector, .name = "no name" }});
    try expectRefused(&set, error.BoundStoreNotFound, "\"other\"", &.{ images, .{ .kind = .vector, .name = "other" } });
    // Another kind: `images` is then a lost store that the call does not name.
    try expectRefused(&set, error.NotZovaDatabase, "vector_store \"images\"", &.{.{ .kind = .graph, .name = "images" }});
    try expectRefused(&set, error.BoundStoreExists, set.objects, &.{ images, objects });
    {
        var before = try Snapshot.take(&set);
        defer before.deinit();
        try testing.expectError(error.InvalidArgument, Database.dropLostStores(a, set.main, &.{images}, .{}));
        try testing.expect(std.mem.indexOf(u8, filesystem.takeDetail(error.InvalidArgument).?, "backup") != null);
        try before.expectSame(&set);
    }
    // Another file at the path: only the caller can say that it is no store.
    try set.tmp.dir.writeFile(testing.io, .{ .sub_path = "stores/images.zova", .data = "not a database" });
    try expectRefused(&set, error.BoundStoreExists, set.images, &.{images});
    try delete(&set, "stores/images.zova");

    // A second lost store that the call does not name.
    try set.rename("objects.zova", "o.zova");
    try expectRefused(&set, error.NotZovaDatabase, "object_store \"default\"", &.{images});
    try set.rename("o.zova", "objects.zova");

    // A standby, and a set that another handle has open.
    try set.tmp.dir.createDir(testing.io, "main.zova-standby", .default_dir);
    try expectRefused(&set, error.ReplicationStandby, "standby", &.{images});
    try set.tmp.dir.deleteDir(testing.io, "main.zova-standby");
    if (builtin.os.tag != .windows) {
        try set.rename("images.zova", "stores/images.zova");
        var db = try Database.open(set.main);
        defer db.deinit();
        try set.rename("stores/images.zova", "images.zova");
        try testing.expectError(error.Busy, drop(&set, &.{images}));
    }
    // No refusal kept the set from working once the file is back.
    try set.rename("images.zova", "stores/images.zova");
    try expectLeft(&set, &.{ objects, images }, 1);
}

// The ways out that docs/concurrency.md gives when another store is in the way.
test "dropLostStores beside a store that was changed, and beside one that was moved" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try delete(&set, "stores/images.zova");
    // The other store changed outside Zova: its own file must come back.
    const stamp = (try set.tmp.dir.statFile(testing.io, "objects.zova", .{})).mtime;
    try setModified(&set, "objects.zova", .fromNanoseconds(1_000_000_000));
    try expectRefused(&set, error.CommitSetNeedsRepair, set.objects, &.{images});
    try setModified(&set, "objects.zova", stamp);

    // The other store moved: a link at its recorded path is enough.
    if (builtin.os.tag != .windows) {
        try set.rename("objects.zova", "o.zova");
        try set.tmp.dir.symLink(testing.io, "o.zova", "objects.zova", .{});
        try drop(&set, &.{images});
        try delete(&set, "objects.zova");
        const moved = try set.path("o.zova");
        _ = try Database.relocateStores(set.main, &.{.{ .kind = .object, .name = "default", .path = moved }}, .{});
    } else try drop(&set, &.{images});
    try expectLeft(&set, &.{objects}, 1);
}

test "dropLostStores refuses a set without the commit protocol" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try testingMakePlain(set.main, .done);
    try set.rename("stores/images.zova", "images.zova");
    try expectRefused(&set, error.MigrationRequired, "run `zova migrate <source> <destination>`", &.{images});
}

test "a store file that comes back after dropLostStores is not the set's, and can be bound again" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try set.rename("stores/images.zova", "images.zova");
    try drop(&set, &.{images});
    try set.rename("images.zova", "stores/images.zova");
    try expectLeft(&set, &.{objects}, 1);
    var db = try Database.open(set.main);
    defer db.deinit();
    try db.bindNamedStore(.vector, "images", set.images);
    try testing.expect(try (try (try db.storeView(.vector, "images")).vectors()).hasVectorCollection("v"));
}

test "dropLostStores and prepared transactions: refused where one is in the way, otherwise it stays resolvable" {
    if (!cwal_set.available) return error.SkipZigTest;
    const xid: zova.PreparedXid = @splat(0x63);
    const Case = struct { writes: []const zova.PreparedMember, reads: []const zova.PreparedMember = &.{}, single: bool = false, refused: ?[]const u8 };
    const store_images: zova.PreparedMember = .{ .store = .{ .kind = .vector, .name = "images" } };
    const store_objects: zova.PreparedMember = .{ .store = .{ .kind = .object, .name = "default" } };
    for ([_]Case{
        .{ .writes = &.{store_images}, .refused = "wrote a lost store" },
        .{ .writes = &.{ store_images, store_objects }, .refused = "wrote a lost store" },
        .{ .writes = &.{.main}, .refused = "holds main" },
        // The newest marker of `objects` names the lost store.
        .{ .writes = &.{store_objects}, .refused = "the removal must write" },
        .{ .writes = &.{store_objects}, .single = true, .refused = null },
        .{ .writes = &.{store_objects}, .reads = &.{store_images}, .single = true, .refused = null },
    }, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var set = try Set.init();
        defer set.deinit();
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            // A commit of main and `objects` alone: its marker does not name
            // the lost store any more.
            if (case.single) {
                try db.begin();
                try db.exec("insert into t values (2)");
                _ = try db.putObject("single");
                try db.commit();
            }
            try db.beginPreparable(.{ .writes = case.writes, .reads = case.reads });
            for (case.writes) |member| switch (member) {
                .main => try db.exec("insert into t values (3)"),
                .store => |s| if (s.kind == .object) {
                    _ = try db.putObject("prepared");
                } else try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("prepared", .{ .dimensions = 2, .metric = .l2 }),
            };
            _ = try db.prepareTransaction(xid);
        }
        try delete(&set, "stores/images.zova");
        if (case.refused) |text| {
            try expectRefused(&set, error.Busy, text, &.{images});
            continue;
        }
        try drop(&set, &.{images});
        var db = try Database.open(set.main);
        defer db.deinit();
        // A store bound now does not get the slot that the transaction holds.
        const path = try set.path("again.zova");
        try zova.createVectorStore(path);
        try db.bindNamedStore(.vector, "images", path);
        if (case.reads.len != 0) {
            var info = (try db.namedStoreInfo(a, .vector, "images")).?;
            defer info.deinit(a);
            try testing.expect(info.slot != 2);
        }
        try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("new", .{ .dimensions = 2, .metric = .l2 });
        try testing.expectEqual(zova.PreparedOutcome.committed, (try db.resolvePrepared(xid, .commit)).outcome);
        var object = try db.getObject(a, zova.objectId("prepared"));
        object.deinit(a);
    }
}

test "a prepared transaction that only read a lost store: no new store gets its slot, before or after it is resolved" {
    if (!cwal_set.available) return error.SkipZigTest;
    const xid: zova.PreparedXid = @splat(0x64);
    const End = enum { commit, abort, open };
    for (std.enums.values(End)) |end| for ([_]bool{ false, true }) |reopened| for ([_]bool{ false, true }) |moved| {
        errdefer std.debug.print("case {t} reopened={} moved={}\n", .{ end, reopened, moved });
        var set = try Set.init();
        defer set.deinit();
        const other = try set.path("other.zova");
        const other_store: LostStore = .{ .kind = .vector, .name = "other" };
        {
            try zova.createVectorStore(other);
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.bindNamedStore(.vector, "other", other);
            try (try (try db.storeView(.vector, "other")).vectors()).createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
            // The marker of `objects` does not name the lost store any more.
            try db.begin();
            try db.exec("insert into t values (2)");
            _ = try db.putObject("single");
            try db.commit();
            try db.beginPreparable(.{
                .writes = &.{.{ .store = .{ .kind = .object, .name = "default" } }},
                .reads = &.{ .{ .store = .{ .kind = .vector, .name = "images" } }, .{ .store = .{ .kind = .vector, .name = "other" } } },
            });
            _ = try db.putObject("prepared");
            _ = try db.prepareTransaction(xid);
        }
        try delete(&set, "stores/images.zova");
        if (moved) {
            // The call also relocates a store that the transaction read.
            try set.rename("other.zova", "other-moved.zova");
            const path = try set.path("other-moved.zova");
            _ = try dropMoving(&set, &.{images}, &.{.{ .kind = .vector, .name = "other", .path = path }});
            try expectPath(&set, other_store, path);
        } else try drop(&set, &.{images});

        const path = try set.path("again.zova");
        try zova.createVectorStore(path);
        var db = try Database.open(set.main);
        defer db.deinit();
        const resolve: ?zova.PreparedDecision = switch (end) {
            .commit => .commit,
            .abort => .abort,
            .open => null,
        };
        try db.bindNamedStore(.vector, "images", path);
        const slot = slot: {
            var info = (try db.namedStoreInfo(a, .vector, "images")).?;
            defer info.deinit(a);
            break :slot info.slot;
        };
        try testing.expect(slot != 2);
        if (reopened) {
            db.deinit();
            db = try Database.open(set.main);
        }
        // The transaction does not hold the new store.
        try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("new", .{ .dimensions = 2, .metric = .l2 });
        {
            const outstanding = try db.preparedTransactions(a);
            defer a.free(outstanding);
            try testing.expectEqual(1, outstanding.len);
        }
        if (resolve) |decision| {
            _ = try db.resolvePrepared(xid, decision);
            try testing.expectEqual(decision == .commit, try db.hasObject(zova.objectId("prepared")));
            // The slot is free again.
            const next = try set.path("next.zova");
            try zova.createVectorStore(next);
            try db.bindNamedStore(.vector, "next", next);
            var info = (try db.namedStoreInfo(a, .vector, "next")).?;
            defer info.deinit(a);
            try testing.expectEqual(2, info.slot);
        } else try testing.expect(!try db.hasObject(zova.objectId("prepared")));
        const vectors = try (try db.storeView(.vector, "images")).vectors();
        try testing.expect(try vectors.hasVectorCollection("new") and !try vectors.hasVectorCollection("v"));
    };
}

test "dropLostStores ends the history of a replication source, which can be minted again" {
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
        try db.exec("insert into t values (2)");
        try testing.expectEqual(@as(u64, 1), try history_fx.cut(&db));
    }
    try delete(&set, "stores/images.zova");
    try drop(&set, &.{images});
    try expectLeft(&set, &.{objects}, 2);
    var db = try history_fx.open(set.main);
    defer db.deinit();
    const status = try db.replicationStatus(a);
    try testing.expect(status.invalidated);
    try testing.expectError(error.ReplicationHistoryDiscontinuity, history_fx.cut(&db));
    _ = try db.remintHistory();
    try db.exec("insert into t values (3)");
    _ = try db.putObject("after");
    try testing.expect(try history_fx.cut(&db) > 0);
    try testing.expect(!(try db.replicationStatus(a)).invalidated);
}

/// One prepared transaction: which members it writes and reads. It writes a
/// row 9 and a new table into main, the object "prepared", and the vector
/// collection "prepared".
pub const Prepared = struct {
    xid: zova.PreparedXid = @splat(0x71),
    main: bool = false,
    objects: bool = false,
    images: bool = false,
    reads: []const zova.PreparedMember = &.{},

    const store_images: zova.PreparedMember = .{ .store = .{ .kind = .vector, .name = "images" } };
    const store_objects: zova.PreparedMember = .{ .store = .{ .kind = .object, .name = "default" } };

    pub fn make(self: Prepared, main: [:0]const u8) !void {
        var db = try Database.open(main);
        defer db.deinit();
        var writes: [3]zova.PreparedMember = undefined;
        var n: usize = 0;
        for ([_]bool{ self.main, self.objects, self.images }, [_]zova.PreparedMember{ .main, store_objects, store_images }) |has, member| if (has) {
            writes[n] = member;
            n += 1;
        };
        try db.beginPreparable(.{ .writes = writes[0..n], .reads = self.reads });
        if (self.main) {
            try db.exec("insert into t values (9)");
            try db.exec("create table p(y); insert into p values (1)");
        }
        if (self.objects) _ = try db.putObject("prepared");
        if (self.images) try (try (try db.storeView(.vector, "images")).vectors()).createVectorCollection("prepared", .{ .dimensions = 2, .metric = .l2 });
        _ = try db.prepareTransaction(self.xid);
    }

    fn choice(self: Prepared, decision: zova.PreparedDecision) zova.PreparedChoice {
        return .{ .xid = self.xid, .decision = decision };
    }

    /// The files have what the transaction wrote, or nothing of it.
    /// `lost`: `images` is not in the set.
    pub fn expectApplied(self: Prepared, db: *Database, applied: bool, lost: bool) !void {
        if (self.main) {
            var stmt = try db.sqlite_db.prepare("select (select count(*) from t where x = 9) + (select count(*) from sqlite_schema where name = 'p')");
            defer stmt.deinit();
            try testing.expect(try stmt.step() == .row);
            try testing.expectEqual(@as(i64, if (applied) 2 else 0), stmt.columnInt64(0));
        }
        if (self.objects) try testing.expectEqual(applied, try db.hasObject(zova.objectId("prepared")));
        if (self.images and !lost) try testing.expectEqual(applied, try (try (try db.storeView(.vector, "images")).vectors()).hasVectorCollection("prepared"));
    }

    /// The outcome is recorded, once, in main, and nothing is held.
    pub fn expectSettled(self: Prepared, db: *Database, decision: zova.PreparedDecision) !void {
        const outcome: zova.PreparedOutcome = if (decision == .commit) .committed else .aborted;
        const open = try db.preparedTransactions(a);
        defer a.free(open);
        try testing.expectEqual(0, open.len);
        try testing.expectEqual(outcome, try db.preparedOutcome(self.xid));
        for ([_]zova.PreparedDecision{ .commit, .abort }) |asked| {
            const again = try db.resolvePrepared(self.xid, asked);
            try testing.expectEqual(outcome, again.outcome);
            try testing.expect(!again.recorded);
        }
        var stmt = try db.sqlite_db.prepare("select count(*) from main._zova_cwal_outcome where xid = ?1");
        defer stmt.deinit();
        try stmt.bindBlob(1, &self.xid);
        try testing.expect(try stmt.step() == .row);
        try testing.expectEqual(1, stmt.columnInt64(0));
    }
};

const settled_cases = [_]Prepared{
    .{ .images = true },
    .{ .objects = true, .images = true },
    .{ .main = true },
    .{ .main = true, .images = true },
    .{ .main = true, .objects = true },
    .{ .main = true, .objects = true, .images = true },
    // The newest marker of `objects` names the lost store.
    .{ .objects = true },
};

test "dropLostStores carries out the decisions for prepared transactions in its own commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |source| for (settled_cases, 0..) |prepared, i| for ([_]zova.PreparedDecision{ .commit, .abort }) |decision| {
        errdefer std.debug.print("case {d} {t} source={}\n", .{ i, decision, source });
        var set = try Set.init();
        defer set.deinit();
        // Prepared before the history: its file has the identities of a set
        // that does not replicate until an open translates it.
        if (i % 2 == 0) try prepared.make(set.main);
        if (source) {
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.enableReplication(.{});
        }
        if (i % 2 != 0) try prepared.make(set.main);
        try delete(&set, "stores/images.zova");
        // The open of a source counts its streams on in the state file.
        if (source) try testing.expectError(error.Busy, drop(&set, &.{images})) else try expectRefusedWith(&set, error.Busy, &.{&std.fmt.bytesToHex(prepared.xid, .lower)}, &.{images}, &.{});
        try dropWith(&set, &.{images}, &.{prepared.choice(decision)});

        try expectLeft(&set, &.{objects}, if (prepared.main and decision == .commit) 2 else 1);
        var db = try Database.open(set.main);
        defer db.deinit();
        try prepared.expectApplied(&db, decision == .commit, true);
        try prepared.expectSettled(&db, decision);
        // Nothing is held, and the outcome can be forgotten for good.
        try db.begin();
        try db.exec("insert into t values (4)");
        _ = try db.putObject("after");
        try db.commit();
        try testing.expect(try db.forgetPrepared(prepared.xid));
        try testing.expectEqual(zova.PreparedOutcome.unknown, try db.preparedOutcome(prepared.xid));
        try testing.expect(!try db.forgetPrepared(prepared.xid));
    };
}

test "dropLostStores and several prepared transactions: names each one in its way, and resolves them together" {
    if (!cwal_set.available) return error.SkipZigTest;
    const first: Prepared = .{ .main = true };
    const second: Prepared = .{ .xid = @splat(0x72), .objects = true, .images = true };
    const other: zova.PreparedXid = @splat(0x73);
    const hex = [_][32]u8{ std.fmt.bytesToHex(first.xid, .lower), std.fmt.bytesToHex(second.xid, .lower), std.fmt.bytesToHex(other, .lower) };
    var set = try Set.init();
    defer set.deinit();
    try first.make(set.main);
    try second.make(set.main);
    try delete(&set, "stores/images.zova");
    try expectRefusedWith(&set, error.Busy, &.{ &hex[0], "holds main", &hex[1], "wrote a lost store" }, &.{images}, &.{});
    try expectRefusedWith(&set, error.Busy, &.{&hex[1]}, &.{images}, &.{first.choice(.commit)});
    try expectRefusedWith(&set, error.Busy, &.{&hex[0]}, &.{images}, &.{second.choice(.commit)});
    const both = [_]zova.PreparedChoice{ first.choice(.commit), second.choice(.commit) };
    // An id that the set does not know, one named twice, and none.
    try expectRefusedWith(&set, error.InvalidArgument, &.{&hex[2]}, &.{images}, &.{ both[0], both[1], .{ .xid = other, .decision = .abort } });
    try expectRefusedWith(&set, error.InvalidArgument, &.{&hex[0]}, &.{images}, &.{ both[0], both[1], first.choice(.abort) });
    const none: zova.PreparedXid = @splat(0);
    try expectRefusedWith(&set, error.InvalidArgument, &.{}, &.{images}, &.{ both[0], both[1], .{ .xid = none, .decision = .abort } });

    try dropWith(&set, &.{images}, &both);
    var db = try Database.open(set.main);
    defer db.deinit();
    for ([_]Prepared{ first, second }) |prepared| {
        try prepared.expectApplied(&db, true, true);
        try prepared.expectSettled(&db, .commit);
    }
}

test "dropLostStores resolves a listed transaction that is not in its way too" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]zova.PreparedDecision{ .commit, .abort }) |decision| {
        var set = try Set.init();
        defer set.deinit();
        {
            var db = try Database.open(set.main);
            defer db.deinit();
            try db.begin();
            try db.exec("insert into t values (2)");
            _ = try db.putObject("single");
            try db.commit();
        }
        const prepared: Prepared = .{ .objects = true, .reads = &.{Prepared.store_images} };
        try prepared.make(set.main);
        try delete(&set, "stores/images.zova");
        try dropWith(&set, &.{images}, &.{prepared.choice(decision)});
        var db = try Database.open(set.main);
        defer db.deinit();
        try prepared.expectApplied(&db, decision == .commit, true);
        try prepared.expectSettled(&db, decision);
    }
}

test "outcomes that dropLostStores recorded stay after a backup, a split and an unbind" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    const prepared: Prepared = .{ .objects = true, .images = true };
    try prepared.make(set.main);
    try delete(&set, "stores/images.zova");
    try dropWith(&set, &.{images}, &.{prepared.choice(.commit)});
    var db = try Database.open(set.main);
    defer db.deinit();
    const copy = try set.path("copy.zova");
    try db.backupTo(copy, .{});
    try db.unbindNamedStore(.object, "default");
    try prepared.expectSettled(&db, .commit);
    const vectors = try set.path("vectors.zova");
    _ = try db.splitVectorStore(vectors);
    try prepared.expectSettled(&db, .commit);
    // A backup is a new set, without the outcomes of any prepared
    // transaction.
    var backup = try Database.open(copy);
    defer backup.deinit();
    try prepared.expectApplied(&backup, true, true);
    try testing.expectEqual(zova.PreparedOutcome.unknown, try backup.preparedOutcome(prepared.xid));
}

test "dropLostStores with moved stores: one commit removes the lost ones and saves the new paths" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]struct { lost: LostStore, file: []const u8, moved: LostStore, from: []const u8 }{
        .{ .lost = objects, .file = "objects.zova", .moved = images, .from = "stores/images.zova" },
        .{ .lost = images, .file = "stores/images.zova", .moved = objects, .from = "objects.zova" },
    }) |case| for ([_]bool{ true, false }) |proven| {
        errdefer std.debug.print("case {s} lost, proven {}\n", .{ case.file, proven });
        var set = try Set.init();
        defer set.deinit();
        try delete(&set, case.file);
        try set.rename(case.from, "moved.zova");
        if (!proven) try setModified(&set, "moved.zova", .fromNanoseconds(1_000_000_000));
        const path = try set.path("moved.zova");
        // Without its new path, the moved store is in the way.
        try expectRefused(&set, error.NotZovaDatabase, "name its new path in the same call", &.{case.lost});
        const moves = [_]zova.StoreMove{.{ .kind = case.moved.kind, .name = if (case.moved.kind == .object) "default" else case.moved.name, .path = path }};
        try testing.expectEqual(@intFromBool(!proven), try dropMoving(&set, &.{case.lost}, &moves));
        try expectLeft(&set, &.{case.moved}, 1);
        try expectPath(&set, case.moved, path);
        // A second call names a store that is gone.
        try testing.expectError(error.BoundStoreNotFound, dropMoving(&set, &.{case.lost}, &moves));
        try testing.expectEqual(0, (try Database.relocateStores(set.main, &moves, .{})).unproven);
    };
}

test "dropLostStores accepts a store that was changed outside Zova, if the call names its present path" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try delete(&set, "stores/images.zova");
    try setModified(&set, "objects.zova", .fromNanoseconds(1_000_000_000));
    try expectRefused(&set, error.CommitSetNeedsRepair, "name it with its present path in the same call", &.{images});
    const present = [_]zova.StoreMove{.{ .kind = .object, .path = set.objects }};
    try testing.expectEqual(1, try dropMoving(&set, &.{images}, &present));
    try expectLeft(&set, &.{objects}, 1);
}

test "a refused dropLostStores leaves the proof that a moved file is the newest copy" {
    if (!cwal_set.available) return error.SkipZigTest;
    // Refused by recovery, and after it.
    for ([_]bool{ false, true, true }, [_][]const u8{ "", "", "lost-clean-lost" }) |prepared, mutation| {
        errdefer std.debug.print("case prepared {}, mutation \"{s}\"\n", .{ prepared, mutation });
        var set = try Set.init();
        defer set.deinit();
        if (prepared) try (Prepared{ .images = true }).make(set.main);
        try delete(&set, "stores/images.zova");
        try set.rename("objects.zova", "moved.zova");
        const moves = [_]zova.StoreMove{.{ .kind = .object, .path = try set.path("moved.zova") }};
        {
            cwal.fault.mutate = mutation;
            defer cwal.fault.mutate = "";
            if (prepared) try testing.expectError(error.Busy, dropMoving(&set, &.{images}, &moves)) else try testing.expectError(error.NotZovaDatabase, drop(&set, &.{images}));
        }
        var dropped = try Database.dropLostStores(a, set.main, &.{images}, .{
            .confirm_data_loss = true,
            .prepared = if (prepared) &.{(Prepared{}).choice(.abort)} else &.{},
            .moves = &moves,
        });
        defer dropped.deinit(a);
        try testing.expectEqual(@intFromBool(mutation.len != 0), dropped.unproven);
    }
}

test "a refused dropLostStores leaves the proof that a store was changed" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "lost-clean-lost" }) |mutation| {
        errdefer std.debug.print("case mutation \"{s}\"\n", .{mutation});
        var set = try Set.init();
        defer set.deinit();
        try (Prepared{ .images = true }).make(set.main);
        try set.rename("stores/images.zova", "aside.zova");
        try setModified(&set, "objects.zova", .fromNanoseconds(1_000_000_000));
        {
            cwal.fault.mutate = mutation;
            defer cwal.fault.mutate = "";
            try testing.expectError(error.Busy, dropMoving(&set, &.{images}, &.{.{ .kind = .object, .path = set.objects }}));
        }
        try set.rename("aside.zova", "stores/images.zova");
        if (mutation.len == 0) {
            try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
            continue;
        }
        var db = try Database.open(set.main);
        db.deinit();
    }
}

test "dropLostStores refuses a moved store as relocateStores does, and changes nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    try delete(&set, "stores/images.zova");
    const other = try set.path("other.zova");
    try zova.createObjectStore(other);
    try expectRefusedMoving(&set, error.InvalidArgument, "named as lost and with a new path", &.{images}, &.{.{ .kind = .vector, .name = "images", .path = other }});
    try expectRefusedMoving(&set, error.BoundStoreInvalid, "is not the file of", &.{images}, &.{.{ .kind = .object, .path = other }});
    try expectRefusedMoving(&set, error.BoundStoreNotFound, "the set has no", &.{images}, &.{.{ .kind = .object, .name = "none", .path = other }});
    // Both files are there: the newer one is not known.
    try set.tmp.dir.copyFile("objects.zova", set.tmp.dir, "copy.zova", testing.io, .{});
    try expectRefusedMoving(&set, error.BoundStoreExists, "keep the newer file", &.{images}, &.{.{ .kind = .object, .path = try set.path("copy.zova") }});
    try delete(&set, "copy.zova");
    try drop(&set, &.{images});
    try expectLeft(&set, &.{objects}, 1);
}

test "dropLostStores commits a prepared transaction that wrote a moved store" {
    if (!cwal_set.available) return error.SkipZigTest;
    var set = try Set.init();
    defer set.deinit();
    const prepared: Prepared = .{ .main = true, .objects = true, .images = true };
    try prepared.make(set.main);
    try delete(&set, "stores/images.zova");
    try set.rename("objects.zova", "moved.zova");
    const path = try set.path("moved.zova");
    var dropped = try Database.dropLostStores(a, set.main, &.{images}, .{
        .confirm_data_loss = true,
        .prepared = &.{prepared.choice(.commit)},
        .moves = &.{.{ .kind = .object, .path = path }},
    });
    dropped.deinit(a);
    try expectPath(&set, .{ .kind = .object, .name = "default" }, path);
    var db = try Database.open(set.main);
    defer db.deinit();
    try prepared.expectApplied(&db, true, true);
    try prepared.expectSettled(&db, .commit);
}
