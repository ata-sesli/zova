//! Each Zova-owned mutation runs as one transaction, or as one savepoint in a
//! caller transaction, and declares the members it reads and writes (#313).
//! The two-handle tests stop one handle at its busy handler, so the other
//! handle's commit lands at a known point. The CWAL tests read the footprint
//! check of the last declared commit (`cwal_set.last_declared_commit`), and
//! reach undeclared members to see the lock gate refuse them.

const Database = @import("zova.zig").Database;
const Footprint = sqlite.Footprint;
const createGraphStore = @import("zova.zig").createGraphStore;
const createObjectStore = @import("zova.zig").createObjectStore;
const createVectorStore = @import("zova.zig").createVectorStore;
const cwal_set = @import("database/cwal_set.zig");
const objectId = @import("zova.zig").objectId;
const slotBit = @import("database/footprint.zig").slotBit;
const sqlite = @import("sqlite.zig");
const std = @import("std");
const testingCount = @import("zova_test_support.zig").testingCount;
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const testingCreatePlain = @import("zova_test_support.zig").testingCreatePlain;
const testingUseWal = @import("zova_test_support.zig").testingUseWal;

/// A busy handler that reports the first time its handle waits for the
/// write lock, then holds it there until the test lets it retry.
const Gate = struct {
    waiting: std.atomic.Value(bool) = .init(false),
    open: std.atomic.Value(bool) = .init(false),

    fn install(self: *Gate, db: *Database) void {
        _ = sqlite.c.sqlite3_busy_handler(db.sqlite_db.handle, wait, self);
    }

    fn wait(context: ?*anyopaque, count: c_int) callconv(.c) c_int {
        const self: *Gate = @ptrCast(@alignCast(context.?));
        if (count > 1000) return 0;
        self.waiting.store(true, .release);
        while (!self.open.load(.acquire)) std.Thread.yield() catch {};
        return 1;
    }

    /// Wait until the gated handle is blocked on the write lock.
    fn awaitWaiting(self: *Gate, done: *const std.atomic.Value(bool)) void {
        while (!self.waiting.load(.acquire) and !done.load(.acquire)) std.Thread.yield() catch {};
    }
};

/// Run `call` on `db` in a thread, and commit `other`'s open transaction
/// once `db` waits for the write lock. Returns `call`'s error, if any.
fn commitWhileWaiting(db: *Database, other: *Database, comptime call: fn (*Database) anyerror!void) !?anyerror {
    var gate: Gate = .{};
    gate.install(db);
    const Worker = struct {
        fn run(target: *Database, failure: *?anyerror, done: *std.atomic.Value(bool)) void {
            defer done.store(true, .release);
            call(target) catch |err| {
                failure.* = err;
            };
        }
    };
    var failure: ?anyerror = null;
    var done: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ db, &failure, &done });
    gate.awaitWaiting(&done);
    const committed = other.commit();
    gate.open.store(true, .release);
    thread.join();
    _ = sqlite.c.sqlite3_busy_handler(db.sqlite_db.handle, null, null);
    try committed;
    // The call must have waited for `other`'s commit: otherwise the test
    // did not interleave the handles.
    try std.testing.expect(gate.waiting.load(.acquire));
    return failure;
}

fn storeEpoch(db: *Database, comptime kind: []const u8) !i64 {
    return testingCount(db, "select cast(value as integer) from " ++ kind ++ "_store._zova_meta where key = '" ++ kind ++ "_epoch'");
}

const shared_object = "an object both handles put";

fn putSharedObject(db: *Database) anyerror!void {
    _ = try db.putObject(shared_object);
}

test "a bound object put counts an object another handle stored while it waited" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "put-race-main.zova");
    const store_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "put-race-objects.zova");
    try createObjectStore(store_path);

    var first = try testingCreatePlain(main_path);
    defer first.deinit();
    try first.bindObjectStore(store_path);
    _ = try testingUseWal(&first);
    var second = try Database.open(main_path);
    defer second.deinit();
    const before = try storeEpoch(&first, "object");

    // The second handle stores the object first. The first handle's put
    // waits for its commit: one new object, one epoch advance.
    try second.beginImmediate();
    _ = try second.putObject(shared_object);
    try std.testing.expectEqual(@as(?anyerror, null), try commitWhileWaiting(&first, &second, putSharedObject));

    try std.testing.expect(try first.hasObject(objectId(shared_object)));
    try std.testing.expectEqual(before + 1, try storeEpoch(&first, "object"));
}

test "a bound graph write that fails inside a caller transaction leaves no part of it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "graph-scope-main.zova");
    const store_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "graph-scope-store.zova");
    try createGraphStore(store_path);

    var db = try testingCreatePlain(main_path);
    defer db.deinit();
    try db.bindGraphStore(store_path);
    try db.createGraph("g");
    try db.exec("create table caller_work (value text not null)");
    // The node is written, then the epoch update fails.
    try db.exec(
        "create temp trigger reject_graph_epoch before update of epoch " ++
            "on main._zova_bound_stores begin select raise(abort, 'epoch update failed'); end",
    );

    try db.begin();
    try db.exec("insert into caller_work values ('earlier work')");
    try std.testing.expectError(error.Constraint, db.putGraphNode(.{ .graph_name = "g", .node_id = "a", .kind = "n" }));
    try std.testing.expect(!(try db.hasGraphNode("g", "a")));
    try std.testing.expectEqual(@as(i64, 1), try testingCount(&db, "select count(*) from caller_work"));
    try db.commit();
    try std.testing.expect(!(try db.hasGraphNode("g", "a")));
}

fn putTwoValueVector(db: *Database) anyerror!void {
    try db.putVector("c", "x", .{ .f32 = &.{ 1, 2 } });
}

test "an unbound vector put checks the collection another handle replaced while it waited" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffer, tmp.sub_path[0..], "vector-race-main.zova");

    var first = try testingCreatePlain(main_path);
    defer first.deinit();
    _ = try testingUseWal(&first);
    try first.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
    var second = try Database.open(main_path);
    defer second.deinit();

    // The second handle replaces the collection with a three-value one,
    // which takes the same key. The first handle's two-value put waits for
    // that commit, so it must check the vector against the new collection.
    try second.beginImmediate();
    try second.deleteVectorCollection("c");
    try second.createVectorCollection("c", .{ .dimensions = 3, .metric = .l2 });
    try std.testing.expectEqual(@as(?anyerror, error.VectorDimensionMismatch), try commitWhileWaiting(&first, &second, putTwoValueVector));

    try std.testing.expect(!(try second.hasVector("c", "x")));
}

/// `count` bytes that FastCDC cuts into several distinct chunks.
fn streamBytes(buffer: []u8, seed: u64) []u8 {
    var prng: std.Random.DefaultPrng = .init(seed);
    prng.random().bytes(buffer);
    return buffer;
}

test "an object writer advances its store's epoch once, at finish" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&buffers[0], tmp.sub_path[0..], "writer-epoch-main.zova");
    const store_path = try testingDbPath(&buffers[1], tmp.sub_path[0..], "writer-epoch-objects.zova");
    try createObjectStore(store_path);
    var db = try testingCreatePlain(main_path);
    defer db.deinit();
    try db.bindObjectStore(store_path);

    // More than the test build's commit threshold, so `write` commits chunks.
    const bytes = try std.testing.allocator.alloc(u8, 3 * 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    _ = streamBytes(bytes, 313);
    const start = try storeEpoch(&db, "object");

    // Streamed chunk commits belong to an object not yet stored: no advance.
    var cancelled = try db.objectWriter(std.testing.allocator);
    defer cancelled.deinit();
    try cancelled.write(bytes);
    try std.testing.expect(try testingCount(&db, "select count(*) from object_store._zova_chunks") > 0);
    try std.testing.expectEqual(start, try storeEpoch(&db, "object"));
    // Cancel removes those chunks again: no advance.
    try cancelled.cancel();
    try std.testing.expectEqual(@as(i64, 0), try testingCount(&db, "select count(*) from object_store._zova_chunks"));
    try std.testing.expectEqual(start, try storeEpoch(&db, "object"));

    // An unfinished writer that is deinitialized cancels the same way.
    {
        var dropped = try db.objectWriter(std.testing.allocator);
        defer dropped.deinit();
        try dropped.write(bytes);
    }
    try std.testing.expectEqual(start, try storeEpoch(&db, "object"));

    // Finish publishes the object: one advance, however many chunk commits.
    var finished = try db.objectWriter(std.testing.allocator);
    defer finished.deinit();
    try finished.write(bytes);
    const id = try finished.finish();
    try std.testing.expect(try db.hasObject(id));
    try std.testing.expectEqual(start + 1, try storeEpoch(&db, "object"));

    // Finishing an object that already exists is still one write of the store.
    var again = try db.objectWriter(std.testing.allocator);
    defer again.deinit();
    try again.write(bytes);
    try std.testing.expectEqual(id, try again.finish());
    try std.testing.expectEqual(start + 2, try storeEpoch(&db, "object"));
}

const CwalPaths = struct {
    buffers: [3][std.fs.max_path_bytes]u8 = undefined,
    main: [:0]const u8 = undefined,
    vectors: [:0]const u8 = undefined,
    graphs: [:0]const u8 = undefined,

    /// A main file bound to a vector and a graph store, in CWAL mode, closed.
    fn create(self: *CwalPaths, tmp: *std.testing.TmpDir) !void {
        self.main = try testingDbPath(&self.buffers[0], tmp.sub_path[0..], "cwal-main.zova");
        self.vectors = try testingDbPath(&self.buffers[1], tmp.sub_path[0..], "cwal-vectors.zova");
        self.graphs = try testingDbPath(&self.buffers[2], tmp.sub_path[0..], "cwal-graphs.zova");
        try createVectorStore(self.vectors);
        try createGraphStore(self.graphs);
        {
            var db = try testingCreatePlain(self.main);
            defer db.deinit();
            try db.bindVectorStore(self.vectors);
            try db.bindGraphStore(self.graphs);
            _ = try testingUseWal(&db);
            try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
            try db.createGraph("g");
        }
        var db = try Database.open(self.main);
        defer db.deinit();
        try db.setCommitProtocol(.cwal);
    }
};

fn storeSlot(db: *Database, kind: @import("zova.zig").StoreKind) !u8 {
    return (try db.storeView(kind, "default")).slot;
}

/// The last declared commit declared `declared`, stayed inside it, and wrote
/// exactly its write members.
fn expectDeclaredCommit(declared: Footprint) !void {
    const commit = cwal_set.last_declared_commit orelse return error.TestExpectedDeclaredCommit;
    cwal_set.last_declared_commit = null;
    try std.testing.expectEqual(declared, commit.declared);
    try std.testing.expectEqual(Footprint{}, declared.excess(commit.touched.read, commit.touched.write));
    try std.testing.expectEqual(declared.write, commit.touched.write);
}

test "under CWAL each data call declares the one member it routes to" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: CwalPaths = .{};
    try paths.create(&tmp);

    // A new handle: open read the binding rows, so no call reads them again.
    var db = try Database.open(paths.main);
    defer db.deinit();
    const vectors = try storeSlot(&db, .vector);
    const graphs = try storeSlot(&db, .graph);
    cwal_set.last_declared_commit = null;

    try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
    try expectDeclaredCommit(.member(vectors));
    try db.putVectors("v", &.{.{ .id = "b", .values = .{ .f32 = &.{ 3, 4 } } }});
    try expectDeclaredCommit(.member(vectors));
    var vector = try db.getVector(std.testing.allocator, "v", "a");
    vector.deinit(std.testing.allocator);
    try expectDeclaredCommit(.readOf(vectors));

    try db.putGraphNode(.{ .graph_name = "g", .node_id = "a", .kind = "n" });
    try expectDeclaredCommit(.member(graphs));
    try db.putGraphNodes(&.{.{ .graph_name = "g", .node_id = "b", .kind = "n" }});
    try expectDeclaredCommit(.member(graphs));

    // No object store is bound, so objects go to main; so does KV.
    _ = try db.putObject("an object in main");
    try expectDeclaredCommit(.main);
    try db.kvPutMany("ns", &.{ .{ .key = "a", .value = "1" }, .{ .key = "b", .value = "2" } });
    try expectDeclaredCommit(.main);
    const values = try db.kvGetMany(std.testing.allocator, "ns", &.{ "a", "b" });
    defer {
        for (values) |*value| value.deinit(std.testing.allocator);
        std.testing.allocator.free(values);
    }
    try expectDeclaredCommit(.readOf(0));

    // A Zova call inside a caller transaction joins it and declares nothing.
    try db.begin();
    try db.putVector("v", "c", .{ .f32 = &.{ 5, 6 } });
    try db.commit();
    try std.testing.expectEqual(null, cwal_set.last_declared_commit);
}

test "under CWAL a declared call after a rolled-back schema change reads only its member" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: CwalPaths = .{};
    try paths.create(&tmp);
    var db = try Database.open(paths.main);
    defer db.deinit();
    const vectors = try storeSlot(&db, .vector);

    // Rolling back a schema change resets every schema, so the next prepare
    // loads them again.
    try db.begin();
    try db.exec("create table main.dropped_again (x)");
    try db.rollback();
    cwal_set.last_declared_commit = null;
    try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
    try expectDeclaredCommit(.member(vectors));
}

test "under CWAL the graph edge-type cache reads only the graph's member" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: CwalPaths = .{};
    try paths.create(&tmp);
    var db = try Database.open(paths.main);
    defer db.deinit();
    const graphs = try storeSlot(&db, .graph);

    try db.putGraphNodes(&.{ .{ .graph_name = "g", .node_id = "a", .kind = "n" }, .{ .graph_name = "g", .node_id = "b", .kind = "n" } });
    // A new edge type fills the cache, then a cached one checks the store's
    // data version before it trusts the cache.
    cwal_set.last_declared_commit = null;
    try db.putGraphEdge(.{ .graph_name = "g", .from_node_id = "a", .edge_type = "knows", .to_node_id = "b" });
    try expectDeclaredCommit(.member(graphs));
    try db.putGraphEdge(.{ .graph_name = "g", .from_node_id = "b", .edge_type = "knows", .to_node_id = "a" });
    try expectDeclaredCommit(.member(graphs));
}

test "under CWAL hasChanged and notifications leave declared calls to their member" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: CwalPaths = .{};
    try paths.create(&tmp);
    var db = try Database.open(paths.main);
    defer db.deinit();
    const vectors = try storeSlot(&db, .vector);

    // `hasChanged` reads each member's data version in its own statement,
    // outside the transaction of any Zova call.
    _ = try db.hasChanged();
    cwal_set.last_declared_commit = null;
    try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
    try expectDeclaredCommit(.member(vectors));
    _ = try db.hasChanged();

    // Notifications are delivered in process and read no member.
    var subscription = try db.listen("changes");
    defer subscription.deinit();
    try db.putVector("v", "b", .{ .f32 = &.{ 3, 4 } });
    try expectDeclaredCommit(.member(vectors));
}

test "under CWAL calls route by the binding list read at open, and a bind routes from its commit on" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: CwalPaths = .{};
    try paths.create(&tmp);
    var extra_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const extra_path = try testingDbPath(&extra_buffer, tmp.sub_path[0..], "cwal-extra.zova");
    try createVectorStore(extra_path);
    var later_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const later_path = try testingDbPath(&later_buffer, tmp.sub_path[0..], "cwal-later.zova");
    try createVectorStore(later_path);
    {
        // Membership changes only outside CWAL.
        var setup = try Database.open(paths.main);
        defer setup.deinit();
        try setup.setCommitProtocol(.plain_wal);
        try setup.bindNamedStore(.vector, "extra", extra_path);
        try (try (try setup.storeView(.vector, "extra")).vectors()).createVectorCollection("w", .{ .dimensions = 2, .metric = .l2 });
        try setup.setCommitProtocol(.cwal);
    }
    var db = try Database.open(paths.main);
    defer db.deinit();
    const vectors = try storeSlot(&db, .vector);
    const extra = try (try db.storeView(.vector, "extra")).vectors();
    try std.testing.expect(extra.slot != vectors);

    // Each call routes through the handle's own binding list, with its
    // generation, and reads no binding row.
    cwal_set.last_declared_commit = null;
    try extra.putVector("w", "a", .{ .f32 = &.{ 1, 2 } });
    try expectDeclaredCommit(.member(extra.slot));
    try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
    try expectDeclaredCommit(.member(vectors));

    // A bind on a CWAL handle activates the store in one commit over main
    // and the new slot (#295); calls route to it from then on.
    try db.bindNamedStore(.vector, "later", later_path);
    const later = try (try db.storeView(.vector, "later")).vectors();
    try std.testing.expect(later.slot != vectors and later.slot != extra.slot);
    try later.createVectorCollection("l", .{ .dimensions = 2, .metric = .l2 });
    try later.putVector("l", "a", .{ .f32 = &.{ 5, 6 } });
    try expectDeclaredCommit(.member(later.slot));
    try extra.putVector("w", "b", .{ .f32 = &.{ 3, 4 } });
    try expectDeclaredCommit(.member(extra.slot));
}

test "under CWAL a declared transaction that reads an undeclared member gets Misuse naming it" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: CwalPaths = .{};
    try paths.create(&tmp);
    var db = try Database.open(paths.main);
    defer db.deinit();
    const vectors = try storeSlot(&db, .vector);
    var failure: sqlite.Failure = .{};
    db.sqlite_db.recordFailures(&failure);

    try db.exec("create table main.t (x)");
    try db.sqlite_db.beginDeclared(.member(vectors));
    try std.testing.expectError(error.Misuse, db.exec("insert into main.t values (1)"));
    try std.testing.expectEqualStrings(
        "member \"main\" (slot 0) is outside the footprint this transaction declared",
        failure.message(error.Misuse).?,
    );
    // The refusal fails the statement only: the transaction stays usable
    // inside its footprint, and nothing reached main.
    try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
    try db.sqlite_db.rollback();
    try std.testing.expectEqual(@as(i64, 0), try testingCount(&db, "select count(*) from main.t"));
    // Outside a declared transaction, main is open to every statement.
    try db.exec("insert into main.t values (1)");
}

test "under CWAL a savepoint released inside a declared transaction keeps its footprint" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: CwalPaths = .{};
    try paths.create(&tmp);
    var db = try Database.open(paths.main);
    defer db.deinit();
    const vectors = try storeSlot(&db, .vector);

    try db.exec("create table main.t (x)");
    try db.sqlite_db.beginDeclared(.member(vectors));
    try db.savepoint("inner");
    try db.releaseSavepoint("inner");
    // A read of main here would hold nothing: another handle could write
    // what it read before this transaction commits.
    try std.testing.expectError(error.Misuse, testingCount(&db, "select count(*) from main.t"));
    try std.testing.expectError(error.Misuse, db.exec("insert into main.t values (1)"));
    try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
    try db.commit();
    try std.testing.expectEqual(@as(i64, 0), try testingCount(&db, "select count(*) from main.t"));
}

test "under CWAL a declared transaction that writes a member it declared only to read gets Misuse" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: CwalPaths = .{};
    try paths.create(&tmp);
    var db = try Database.open(paths.main);
    defer db.deinit();
    const vectors = try storeSlot(&db, .vector);
    var failure: sqlite.Failure = .{};
    db.sqlite_db.recordFailures(&failure);

    try db.exec("create table main.t (x)");
    try db.sqlite_db.beginDeclared(.{ .read = slotBit(0), .write = slotBit(vectors) });
    try std.testing.expectEqual(@as(i64, 0), try testingCount(&db, "select count(*) from main.t"));
    try std.testing.expectError(error.Misuse, db.exec("insert into main.t values (1)"));
    try std.testing.expectEqualStrings(
        "member \"main\" (slot 0) is outside the footprint this transaction declared",
        failure.message(error.Misuse).?,
    );
    try db.sqlite_db.rollback();

    // A store member is named by its schema.
    failure = .{};
    try db.sqlite_db.beginDeclared(.main);
    try std.testing.expectError(error.Misuse, testingCount(&db, "select count(*) from vector_store._zova_meta"));
    var expected: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        try std.fmt.bufPrint(&expected, "member \"vector_store\" (slot {d}) is outside the footprint this transaction declared", .{vectors}),
        failure.message(error.Misuse).?,
    );
    try db.sqlite_db.rollback();
}
