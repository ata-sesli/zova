//! Public-only multi-handle behavior tests. No private implementation helpers.
//!
//! These tests pin the behavior that `docs/concurrency.md` describes: one
//! writer handle and several reader handles on the same database file, with
//! and without bound stores, in WAL and in rollback-journal mode.

const Database = @import("zova.zig").Database;
const Notification = @import("zova.zig").Notification;
const ObjectId = @import("zova.zig").ObjectId;
const createGraphStore = @import("zova.zig").createGraphStore;
const createObjectStore = @import("zova.zig").createObjectStore;
const createVectorStore = @import("zova.zig").createVectorStore;
const std = @import("std");
const testingCount = @import("zova_test_support.zig").testingCount;
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const testingCreatePlain = @import("zova_test_support.zig").testingCreatePlain;

const Journal = enum { rollback, wal };

fn now() std.Io.Timestamp {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io());
}

/// Milliseconds since `start`, to show that a call failed without waiting for
/// its busy timeout.
fn elapsedMs(start: std.Io.Timestamp) i64 {
    return @intCast(@divTrunc(start.durationTo(now()).toNanoseconds(), std.time.ns_per_ms));
}

/// Paths of one database set inside a test temporary directory.
const SetPaths = struct {
    main_buffer: [std.fs.max_path_bytes]u8 = undefined,
    object_buffer: [std.fs.max_path_bytes]u8 = undefined,
    vector_buffer: [std.fs.max_path_bytes]u8 = undefined,
    graph_buffer: [std.fs.max_path_bytes]u8 = undefined,
    main: [:0]u8 = undefined,

    fn init(self: *SetPaths, sub_path: []const u8) !void {
        self.main = try testingDbPath(&self.main_buffer, sub_path, "main.zova");
    }
};

/// Create the main database, optionally bind one external store of each kind,
/// select the journal mode for every file, and write one seed entry through
/// each subsystem.
fn createSeededSet(paths: *SetPaths, sub_path: []const u8, bound: bool, journal: Journal) !Database {
    try paths.init(sub_path);
    var writer = try testingCreatePlain(paths.main);
    errdefer writer.deinit();

    if (bound) {
        const object_path = try testingDbPath(&paths.object_buffer, sub_path, "objects.zova");
        const vector_path = try testingDbPath(&paths.vector_buffer, sub_path, "vectors.zova");
        const graph_path = try testingDbPath(&paths.graph_buffer, sub_path, "graphs.zova");
        try createObjectStore(object_path);
        try createVectorStore(vector_path);
        try createGraphStore(graph_path);
        try writer.bindObjectStore(object_path);
        try writer.bindVectorStore(vector_path);
        try writer.bindGraphStore(graph_path);
    }
    if (journal == .wal) {
        // The journal mode is stored in each file, so every member of the set
        // is switched separately.
        try writer.exec("pragma main.journal_mode=wal");
        if (bound) {
            try writer.exec("pragma object_store.journal_mode=wal");
            try writer.exec("pragma vector_store.journal_mode=wal");
            try writer.exec("pragma graph_store.journal_mode=wal");
        }
    } else {
        // A plain database is created in WAL mode (#293).
        try writer.exec("pragma main.journal_mode=delete");
        if (bound) {
            try writer.exec("pragma object_store.journal_mode=delete");
            try writer.exec("pragma vector_store.journal_mode=delete");
            try writer.exec("pragma graph_store.journal_mode=delete");
        }
    }

    try writer.exec("create table records(id integer primary key, body text not null)");
    try writer.exec("insert into records(body) values('seed')");
    _ = try writer.putObject("seed object");
    try writer.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    try writer.putVector("v", "seed", .{ .f32 = &.{ 1, 2 } });
    try writer.createGraph("g");
    try writer.putGraphNode(.{ .graph_name = "g", .node_id = "seed", .kind = "n" });
    try writer.kvPut("ns", "seed", "value");
    return writer;
}

/// Write one new entry through SQL, objects, vectors, graphs and KV.
fn writeNewEntries(writer: *Database) !ObjectId {
    try writer.exec("insert into records(body) values('new')");
    const object_id = try writer.putObject("new object");
    try writer.putVector("v", "new", .{ .f32 = &.{ 3, 4 } });
    try writer.putGraphNode(.{ .graph_name = "g", .node_id = "new", .kind = "n" });
    try writer.kvPut("ns", "new", "value");
    return object_id;
}

/// Assert that `reader` sees either only the seed entries or the seed and new
/// entries, consistently across every subsystem.
fn expectView(reader: *Database, new_object: ObjectId, sees_new: bool) !void {
    const entries: i64 = if (sees_new) 2 else 1;
    try std.testing.expectEqual(entries, try testingCount(reader, "select count(*) from records"));
    try std.testing.expectEqual(sees_new, try reader.hasObject(new_object));
    try std.testing.expectEqual(sees_new, try reader.hasVector("v", "new"));
    try std.testing.expectEqual(sees_new, try reader.hasGraphNode("g", "new"));
    try std.testing.expectEqual(@as(u64, @intCast(entries)), try reader.kvCount("ns"));
}

test "WAL readers see the last committed state while a writer transaction is open" {
    for ([_]bool{ false, true }) |bound| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var paths: SetPaths = .{};
        var writer = try createSeededSet(&paths, tmp.sub_path[0..], bound, .wal);
        defer writer.deinit();

        var reader_a = try Database.openWithOptions(paths.main, .{ .read_only = true, .busy_timeout_ms = 1000 });
        defer reader_a.deinit();
        var reader_b = try Database.openWithOptions(paths.main, .{ .read_only = true, .busy_timeout_ms = 1000 });
        defer reader_b.deinit();

        try writer.beginImmediate();
        const new_object = try writeNewEntries(&writer);

        // Uncommitted writes are visible to the writer only. Readers are not
        // blocked and do not see them.
        try expectView(&writer, new_object, true);
        try expectView(&reader_a, new_object, false);
        try expectView(&reader_b, new_object, false);

        // A reader transaction that has read every member keeps that view
        // after the writer commits; a reader outside a transaction moves on.
        try reader_a.begin();
        try expectView(&reader_a, new_object, false);
        try writer.commit();
        try expectView(&reader_b, new_object, true);
        try expectView(&reader_a, new_object, false);
        try reader_a.rollback();
        try expectView(&reader_a, new_object, true);
    }
}

test "rollback-journal readers block the writer's commit until they finish" {
    for ([_]bool{ false, true }) |bound| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var paths: SetPaths = .{};
        var writer = try createSeededSet(&paths, tmp.sub_path[0..], bound, .rollback);
        defer writer.deinit();

        var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
        defer reader.deinit();

        try reader.begin();
        try std.testing.expectEqual(@as(i64, 1), try testingCount(&reader, "select count(*) from records"));

        // The writer can start and stage its changes beside the open reader,
        // and the reader keeps reading the committed state.
        try writer.beginImmediate();
        const new_object = try writeNewEntries(&writer);
        try expectView(&reader, new_object, false);

        // The commit needs exclusive access to the main file, which the open
        // reader transaction denies. The writer transaction stays open.
        try std.testing.expectError(error.Busy, writer.commit());
        try expectView(&writer, new_object, true);

        try reader.rollback();
        try writer.commit();
        try expectView(&reader, new_object, true);
    }
}

test "a second writer fails with Busy at once without a timeout and waits with one" {
    for ([_]Journal{ .rollback, .wal }) |journal| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var paths: SetPaths = .{};
        var first = try createSeededSet(&paths, tmp.sub_path[0..], false, journal);
        defer first.deinit();
        var second = try Database.open(paths.main);
        defer second.deinit();

        try first.beginImmediate();
        try first.kvPut("ns", "first", "value");
        try std.testing.expectError(error.Busy, second.beginImmediate());
        // The refused begin left no transaction open.
        try second.begin();
        try second.rollback();
        try std.testing.expectError(error.Busy, second.kvPut("ns", "second", "value"));

        // With a busy timeout the second writer waits for the first to
        // commit. The result is the same whichever thread runs first.
        try second.setBusyTimeout(30_000);
        const Worker = struct {
            fn run(db: *Database, failure: *?anyerror) void {
                db.beginImmediate() catch |err| {
                    failure.* = err;
                };
            }
        };
        var failure: ?anyerror = null;
        const thread = try std.Thread.spawn(.{}, Worker.run, .{ &second, &failure });
        first.commit() catch |err| {
            thread.join();
            return err;
        };
        thread.join();
        try std.testing.expectEqual(@as(?anyerror, null), failure);

        try second.kvPut("ns", "second", "value");
        try second.commit();
        try std.testing.expectEqual(@as(u64, 3), try first.kvCount("ns"));
    }
}

test "a transaction that has read fails its write with Busy at once while another handle writes" {
    for ([_]Journal{ .rollback, .wal }) |journal| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var paths: SetPaths = .{};
        var writer = try createSeededSet(&paths, tmp.sub_path[0..], false, journal);
        defer writer.deinit();
        var other = try Database.openWithOptions(paths.main, .{ .busy_timeout_ms = 30_000 });
        defer other.deinit();

        try other.begin();
        try std.testing.expectEqual(@as(i64, 1), try testingCount(&other, "select count(*) from records"));
        try writer.beginImmediate();
        try writer.kvPut("ns", "writer", "value");

        // SQLite does not run the busy handler for a transaction that already
        // holds a read on the file, because waiting could deadlock with the
        // writer. The busy timeout is not used.
        const start = now();
        try std.testing.expectError(error.Busy, other.kvPut("ns", "other", "value"));
        try std.testing.expectError(error.Busy, other.exec("insert into records(body) values('other')"));
        try std.testing.expect(elapsedMs(start) < 10_000);

        // The transaction stays open on its view. Rolling it back lets the
        // writer commit, and the work runs again.
        try std.testing.expectEqual(@as(i64, 1), try testingCount(&other, "select count(*) from records"));
        try other.rollback();
        try writer.commit();
        try other.kvPut("ns", "other", "value");
        try std.testing.expectEqual(@as(u64, 3), try writer.kvCount("ns"));
    }
}

test "a WAL write from a stale view fails with BusySnapshot at once and keeps the transaction open" {
    for ([_]bool{ false, true }) |bound| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var paths: SetPaths = .{};
        var writer = try createSeededSet(&paths, tmp.sub_path[0..], bound, .wal);
        defer writer.deinit();
        var stale = try Database.openWithOptions(paths.main, .{ .busy_timeout_ms = 30_000 });
        defer stale.deinit();

        // `stale` reads every member, then the writer commits.
        try writer.beginImmediate();
        const new_object = try writeNewEntries(&writer);
        try stale.begin();
        try expectView(&stale, new_object, false);
        try writer.commit();

        // Every write from the old view fails at once, through SQL and through
        // the subsystem calls, with or without bound stores.
        const start = now();
        try std.testing.expectError(error.BusySnapshot, stale.kvPut("ns", "stale", "value"));
        try std.testing.expectError(error.BusySnapshot, stale.exec("insert into records(body) values('stale')"));
        try std.testing.expectError(error.BusySnapshot, stale.putObject("stale object"));
        try std.testing.expectError(error.BusySnapshot, stale.putVector("v", "stale", .{ .f32 = &.{ 5, 6 } }));
        try std.testing.expectError(error.BusySnapshot, stale.putGraphNode(.{ .graph_name = "g", .node_id = "stale", .kind = "n" }));
        try std.testing.expect(elapsedMs(start) < 10_000);

        // The transaction is still open and keeps its old view. Rolling back
        // and running the work again sees the commit and succeeds.
        try expectView(&stale, new_object, false);
        try stale.rollback();
        try stale.begin();
        try expectView(&stale, new_object, true);
        try stale.kvPut("ns", "stale", "value");
        try stale.commit();
        try std.testing.expectEqual(@as(u64, 3), try writer.kvCount("ns"));
    }
}

test "rollback-journal mode reports a reader's write against a newer commit as Busy, not BusySnapshot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: SetPaths = .{};
    var writer = try createSeededSet(&paths, tmp.sub_path[0..], false, .rollback);
    defer writer.deinit();
    var other = try Database.open(paths.main);
    defer other.deinit();

    // In rollback-journal mode a commit waits for readers, so a transaction
    // cannot read, see another handle commit, and then write. The writer's
    // commit is refused while `other` holds its read.
    try other.begin();
    try std.testing.expectEqual(@as(i64, 1), try testingCount(&other, "select count(*) from records"));
    try writer.beginImmediate();
    try writer.kvPut("ns", "writer", "value");
    try std.testing.expectError(error.Busy, writer.commit());
    try std.testing.expectError(error.Busy, other.kvPut("ns", "other", "value"));
    try other.rollback();
    try writer.commit();
}

test "bound-store WAL readers pin each file when they first read it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: SetPaths = .{};
    var writer = try createSeededSet(&paths, tmp.sub_path[0..], true, .wal);
    defer writer.deinit();

    var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
    defer reader.deinit();

    // The reader transaction reads only the main file before the writer
    // commits one transaction that changes the main file and every store.
    try reader.begin();
    try std.testing.expectEqual(@as(i64, 1), try testingCount(&reader, "select count(*) from records"));

    try writer.beginImmediate();
    const new_object = try writeNewEntries(&writer);
    try writer.commit();

    // The main file stays at the view taken before the commit, while each
    // store is first read after it: one reader transaction sees the two
    // halves of the writer's transaction at different points in time.
    try std.testing.expectEqual(@as(i64, 1), try testingCount(&reader, "select count(*) from records"));
    try std.testing.expectEqual(@as(u64, 1), try reader.kvCount("ns"));
    try std.testing.expect(try reader.hasObject(new_object));
    try std.testing.expect(try reader.hasVector("v", "new"));
    try std.testing.expect(try reader.hasGraphNode("g", "new"));
    try reader.rollback();
    try expectView(&reader, new_object, true);
}

test "hasChanged reports commits by this handle, other handles, and every member of a set" {
    for ([_]Journal{ .wal, .rollback }) |journal| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var paths: SetPaths = .{};
        var writer = try createSeededSet(&paths, tmp.sub_path[0..], true, journal);
        defer writer.deinit();
        var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
        defer reader.deinit();

        // The first call reports a change; asking again without a commit
        // does not.
        try std.testing.expect(try reader.hasChanged());
        try std.testing.expect(!try reader.hasChanged());
        try std.testing.expect(try writer.hasChanged());
        try std.testing.expect(!try writer.hasChanged());

        // A commit to main, by this handle and seen from another handle.
        try writer.exec("insert into records(body) values('changed')");
        try std.testing.expect(try writer.hasChanged());
        try std.testing.expect(!try writer.hasChanged());
        try std.testing.expect(try reader.hasChanged());
        try std.testing.expect(!try reader.hasChanged());

        // A commit that writes only a bound store.
        _ = try writer.putObject("bound store change");
        try std.testing.expect(try reader.hasChanged());
        try std.testing.expect(!try reader.hasChanged());

        // A rolled-back transaction changes nothing, and reading does not
        // count as a change.
        try writer.begin();
        try writer.exec("insert into records(body) values('rolled back')");
        try writer.rollback();
        _ = try testingCount(&reader, "select count(*) from records");
        try std.testing.expect(!try reader.hasChanged());
    }
}

test "notifications are delivered only on the handle that published them" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: SetPaths = .{};
    var writer = try createSeededSet(&paths, tmp.sub_path[0..], false, .wal);
    defer writer.deinit();
    var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
    defer reader.deinit();

    var writer_sub = try writer.listen("records");
    defer writer_sub.deinit();
    var reader_sub = try reader.listen("records");
    defer reader_sub.deinit();

    try writer.beginImmediate();
    try writer.exec("insert into records(body) values('announced')");
    try writer.notify("records", "inserted");
    try writer.commit();

    {
        var note = (try writer_sub.tryReceive(std.testing.allocator)).?;
        defer note.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("inserted", note.payload);
    }
    // The reader handle sees the committed row but receives no notification.
    try std.testing.expectEqual(@as(i64, 2), try testingCount(&reader, "select count(*) from records"));
    try std.testing.expectEqual(@as(?Notification, null), try reader_sub.tryReceive(std.testing.allocator));
}

/// Create graph `h` with nodes a and b and one edge a -> b of `edge_type`.
fn createTypedGraph(db: *Database, edge_type: []const u8) !void {
    try db.createGraph("h");
    try db.putGraphNode(.{ .graph_name = "h", .node_id = "a", .kind = "n" });
    try db.putGraphNode(.{ .graph_name = "h", .node_id = "b", .kind = "n" });
    try db.putGraphEdge(.{ .graph_name = "h", .from_node_id = "a", .edge_type = edge_type, .to_node_id = "b" });
}

test "graph reads see edge types another handle recreated under reused keys" {
    for ([_]Journal{ .rollback, .wal }) |journal| for ([_]bool{ false, true }) |bound| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var paths: SetPaths = .{};
        var writer = try createSeededSet(&paths, tmp.sub_path[0..], bound, journal);
        defer writer.deinit();
        try createTypedGraph(&writer, "calls");
        var reader = try Database.open(paths.main);
        defer reader.deinit();

        // The reader learns the edge types of graph h.
        {
            var list = try reader.graphNeighbors(std.testing.allocator, .{ .graph_name = "h", .node_id = "a", .edge_type = "calls" });
            defer list.deinit(std.testing.allocator);
            try std.testing.expectEqual(@as(usize, 1), list.items.len);
            try std.testing.expectEqualStrings("calls", list.items[0].edge_type);
        }

        // Another handle recreates h. Deleting it removes its edge types, so
        // the new type can take the old type's key.
        try writer.deleteGraph("h");
        try createTypedGraph(&writer, "imports");

        {
            var list = try reader.graphNeighbors(std.testing.allocator, .{ .graph_name = "h", .node_id = "a" });
            defer list.deinit(std.testing.allocator);
            try std.testing.expectEqual(@as(usize, 1), list.items.len);
            try std.testing.expectEqualStrings("imports", list.items[0].edge_type);
        }
        {
            var list = try reader.graphNeighbors(std.testing.allocator, .{ .graph_name = "h", .node_id = "a", .edge_type = "calls" });
            defer list.deinit(std.testing.allocator);
            try std.testing.expectEqual(@as(usize, 0), list.items.len);
        }
        {
            var walk = try reader.graphWalk(std.testing.allocator, .{ .graph_name = "h", .start_node_id = "a" });
            defer walk.deinit(std.testing.allocator);
            try std.testing.expectEqual(@as(usize, 2), walk.items.len);
            try std.testing.expectEqualStrings("imports", walk.items[1].edge_type.?);
        }
    };
}

/// Commits bound-store writes on its own handle, `pause_ms` apart, until stopped.
/// Every commit advances main's binding epochs and each store's epoch.
const BoundWriter = struct {
    db: *Database,
    pause_ms: i64,
    stop: std.atomic.Value(bool) = .init(false),
    commits: std.atomic.Value(u32) = .init(0),
    finished: std.atomic.Value(bool) = .init(false),
    /// Read only after `finished` is set.
    failure: ?anyerror = null,

    fn run(self: *BoundWriter) void {
        defer self.finished.store(true, .release);
        var buffer: [32]u8 = undefined;
        var index: u32 = 0;
        while (!self.stop.load(.acquire)) : (index += 1) {
            const key = std.fmt.bufPrint(&buffer, "w{d}", .{index}) catch unreachable;
            self.commitOne(key) catch |err| {
                self.failure = err;
                return;
            };
            _ = self.commits.fetchAdd(1, .release);
            if (self.pause_ms != 0) std.Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(self.pause_ms), .clock = .awake }, std.Io.Threaded.global_single_threaded.io()) catch {};
        }
    }

    fn commitOne(self: *BoundWriter, key: []const u8) !void {
        try self.db.beginImmediate();
        errdefer self.db.rollback() catch {};
        _ = try self.db.putObject(key);
        try self.db.putVector("v", key, .{ .f32 = &.{ 3, 4 } });
        try self.db.putGraphNode(.{ .graph_name = "g", .node_id = key, .kind = "n" });
        try self.db.commit();
    }
};

test "a bound set opens while another handle commits bound-store writes" {
    for ([_]Journal{ .wal, .rollback }) |journal| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var paths: SetPaths = .{};
        var writer_db = try createSeededSet(&paths, tmp.sub_path[0..], true, journal);
        defer writer_db.deinit();
        // The writer waits for the opening handle's short read transactions.
        try writer_db.exec("pragma busy_timeout=5000");

        // A rollback-journal writer that commits back to back keeps a new reader
        // from taking its lock (`Busy`); that limit is not tested here.
        var writer: BoundWriter = .{ .db = &writer_db, .pause_ms = if (journal == .wal) 0 else 20 };
        const thread = try std.Thread.spawn(.{}, BoundWriter.run, .{&writer});
        defer thread.join();
        defer writer.stop.store(true, .release);
        while (writer.commits.load(.acquire) == 0 and !writer.finished.load(.acquire)) std.Thread.yield() catch {};

        // Open reads main's binding row and each store's epoch. A commit
        // between those reads must not make the set look mismatched.
        // Opens continue until the writer has committed twice during them, so
        // the overlap does not depend on how fast an open is.
        const commits_before = writer.commits.load(.acquire);
        const min_opens: usize = if (journal == .wal) 100 else 10;
        var opens: usize = 0;
        while (opens < min_opens or writer.commits.load(.acquire) - commits_before < 2) : (opens += 1) {
            if (writer.finished.load(.acquire)) break;
            var reader = Database.openWithOptions(paths.main, .{ .read_only = true, .busy_timeout_ms = 5000 }) catch |err| {
                std.debug.print("{s} set: open {d} failed: {s}\n", .{ @tagName(journal), opens, @errorName(err) });
                return err;
            };
            defer reader.deinit();
            if (!try reader.hasGraphNode("g", "seed")) {
                std.debug.print("{s} set: open {d} did not see the seed node\n", .{ @tagName(journal), opens });
                return error.TestUnexpectedResult;
            }
        }
        writer.stop.store(true, .release);
        while (!writer.finished.load(.acquire)) std.Thread.yield() catch {};
        if (writer.failure) |err| {
            std.debug.print("{s} set: writer failed after {d} opens: {s}\n", .{ @tagName(journal), opens, @errorName(err) });
            return err;
        }
    }
}
