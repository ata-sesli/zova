//! Every public call that can write or begin a transaction of its own, made
//! while an `insert ... returning` still runs on the handle (#685, #772). Such
//! a call can't commit before the insert ends, and SQLite's rollback of it
//! would undo the insert too: the insert's rows were gone, and its remaining
//! steps still returned them as if nothing had happened.

const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const filesystem = @import("database/filesystem.zig");
const sqlite = @import("sqlite.zig");
const test_support = @import("zova_test_support.zig");

const testing = std.testing;
const a = testing.allocator;
const Database = zova.Database;

const budgets: Database.TrackingBudgets = .{ .keys = 1_000, .bytes = 1_000_000 };
const point: zova.VectorValuesConst = .{ .f32 = &.{ 1, 2 } };
const content = "an object of this test";

const Mode = enum {
    memory,
    cwal,
    /// With a bound store of each kind; the insert writes a table in one.
    stores,
    replicated,

    fn table(self: Mode) []const u8 {
        return if (self == .stores) "vector_store.r" else "r";
    }
};

/// A database of one mode, and what the calls need in it.
const Fixture = struct {
    mode: Mode,
    tmp: testing.TmpDir,
    main: [:0]u8,
    db: Database,
    build: ?*Database.IndexBuild = null,
    writer: ?zova.ObjectWriter = null,
    reader: ?zova.ObjectSeekableReader = null,
    object: zova.ObjectId = undefined,
    edge: [1]i64 = undefined,

    /// A path in the fixture's folder; the caller frees it.
    fn path(self: *Fixture, name: []const u8) ![:0]u8 {
        return pathIn(&self.tmp, name);
    }

    fn pathIn(tmp: *testing.TmpDir, name: []const u8) ![:0]u8 {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        return a.dupeSentinel(u8, try test_support.testingDbPath(&buffer, tmp.sub_path[0..], name), 0);
    }

    fn init(mode: Mode) !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const main = try pathIn(&tmp, "main.zova");
        errdefer a.free(main);
        var db = if (mode == .memory) try Database.createMemory() else try Database.create(main);
        errdefer db.deinit();
        if (mode == .stores) inline for (.{ zova.createObjectStore, zova.createVectorStore, zova.createGraphStore }, .{ Database.bindObjectStore, Database.bindVectorStore, Database.bindGraphStore }, .{ "objects.zova", "vectors.zova", "graphs.zova" }) |create, bind, name| {
            const store = try pathIn(&tmp, name);
            defer a.free(store);
            try create(store);
            try bind(&db, store);
        };
        if (mode == .replicated) try db.enableReplication(.{});
        try db.exec("create table untracked(id integer primary key); create table tracked(id integer primary key); create table indexed(id integer primary key, v integer)");
        try db.exec("insert into indexed values (1, 1), (2, 2)");
        try db.exec("create table r(n)");
        if (mode == .stores) try db.exec("create table vector_store.r(n)");
        // Free pages for a reclaim.
        try db.exec("create table big(v); insert into big values (zeroblob(100000)); drop table big");
        try db.trackTable("tracked", budgets);
        _ = try db.registerTrackingConsumer("tracked", "c", .{});
        return .{ .mode = mode, .tmp = tmp, .main = main, .db = db };
    }

    fn deinit(self: *Fixture) void {
        self.drop();
        self.db.deinit();
        a.free(self.main);
        self.tmp.cleanup();
    }

    fn drop(self: *Fixture) void {
        if (self.build) |build| build.deinit();
        if (self.writer) |*writer| writer.deinit();
        if (self.reader) |*reader| reader.deinit();
        self.build, self.writer, self.reader = .{ null, null, null };
    }

    /// A new database in the place of this one.
    fn remake(self: *Fixture) !void {
        const new = try init(self.mode);
        self.deinit();
        self.* = new;
    }

    /// Put back what an earlier call may have removed.
    fn restore(self: *Fixture) !void {
        self.drop();
        const db = &self.db;
        const table = self.mode.table();
        var buffer: [128]u8 = undefined;
        try db.exec(try std.fmt.bufPrintSentinel(&buffer, "delete from {s}; insert into {s} values (1), (2), (3)", .{ table, table }, 0));
        self.object = try db.putObject(content);
        if (!try db.hasGraph("g")) try db.createGraph("g");
        try db.putGraphNodes(&.{ .{ .graph_name = "g", .node_id = "x", .kind = "k" }, .{ .graph_name = "g", .node_id = "y", .kind = "k" } });
        try db.putGraphEdgesKeyed(&.{edge_input}, &self.edge);
        if (!try db.hasVectorCollection("v")) try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        try db.putVector("v", "a", point);
        try db.kvPut("n", "k", "old");
        db.trackTable("tracked", budgets) catch |err| if (err != error.TrackingAlreadyTracked) return err;
        _ = try db.registerTrackingConsumer("tracked", "c", .{});
        try db.exec("drop index if exists ix");
        self.build = (try db.startIndexBuild(a, "create unique index ix on indexed(v)", .{}, null)).?;
        self.writer = try db.objectWriter(a);
        try self.writer.?.write("part of an object");
        self.reader = try db.objectSeekableReader(a, self.object);
    }
};

const edge_input: zova.GraphEdgeInput = .{ .graph_name = "g", .from_node_id = "x", .edge_type = "e", .to_node_id = "y" };

fn free(result: anytype) !void {
    var value = result;
    value.deinit(a);
}

/// The calls, each by its name.
const calls = struct {
    pub fn begin(f: *Fixture) !void {
        try f.db.begin();
    }
    pub fn beginImmediate(f: *Fixture) !void {
        try f.db.beginImmediate();
    }
    pub fn beginFreshBuild(f: *Fixture) !void {
        try f.db.beginFreshBuild();
    }
    pub fn beginPreparable(f: *Fixture) !void {
        try f.db.beginPreparable(.{ .writes = &.{.main} });
    }
    pub fn savepoint(f: *Fixture) !void {
        try f.db.savepoint("s");
        try f.db.releaseSavepoint("s");
    }
    pub fn withSavepoint(f: *Fixture) !void {
        const callback = struct {
            fn run(db: *Database) zova.Error!void {
                try db.exec("insert into untracked select coalesce(max(id), 0) + 1 from untracked");
            }
        };
        try f.db.withSavepoint("s", &f.db, callback.run);
    }
    pub fn withSavepointFailing(f: *Fixture) !void {
        const callback = struct {
            fn run(_: *Database) zova.Error!void {
                return error.Misuse;
            }
        };
        try f.db.withSavepoint("s", &f.db, callback.run);
    }
    pub fn exec(f: *Fixture) !void {
        try f.db.exec("insert into untracked select coalesce(max(id), 0) + 1 from untracked");
    }
    pub fn execDdl(f: *Fixture) !void {
        try f.db.exec("create table if not exists more(x)");
    }
    pub fn vacuum(f: *Fixture) !void {
        try f.db.vacuum();
    }
    pub fn reclaimSpace(f: *Fixture) !void {
        _ = try f.db.reclaimSpace(.{});
    }
    pub fn checkpoint(f: *Fixture) !void {
        _ = try f.db.checkpoint(.truncate);
    }
    pub fn backupTo(f: *Fixture) !void {
        const to = try f.path("backup.zova");
        defer a.free(to);
        try f.db.backupTo(to, .{});
    }
    pub fn compactTo(f: *Fixture) !void {
        const to = try f.path("compact.zova");
        defer a.free(to);
        try f.db.compactTo(to, .{});
    }
    pub fn hasChanged(f: *Fixture) !void {
        _ = try f.db.hasChanged();
    }
    pub fn notify(f: *Fixture) !void {
        try f.db.notify("channel", "message");
    }

    // History and prepared transactions.
    pub fn cwalState(f: *Fixture) !void {
        _ = try f.db.cwalState();
    }
    pub fn enableReplication(f: *Fixture) !void {
        try f.db.enableReplication(.{});
    }
    pub fn disableReplication(f: *Fixture) !void {
        try f.db.disableReplication();
    }
    pub fn remintHistory(f: *Fixture) !void {
        try f.db.remintHistory();
    }
    pub fn setReplicationOptions(f: *Fixture) !void {
        try f.db.setReplicationOptions(.{});
    }
    pub fn replicationStatus(f: *Fixture) !void {
        var arena: std.heap.ArenaAllocator = .init(a);
        defer arena.deinit();
        _ = try f.db.replicationStatus(arena.allocator());
    }
    pub fn historyPosition(f: *Fixture) !void {
        _ = try f.db.historyPosition();
    }
    pub fn commitToken(f: *Fixture) !void {
        _ = try f.db.commitToken();
    }
    pub fn exportBootstrap(f: *Fixture) !void {
        const to = try f.path("export");
        defer a.free(to);
        _ = try f.db.exportBootstrap(to, null);
    }
    pub fn acknowledge(f: *Fixture) !void {
        const at = try f.db.historyPosition();
        try f.db.acknowledge("s", at, at);
    }
    pub fn forgetStandby(f: *Fixture) !void {
        try f.db.forgetStandby("s");
    }
    pub fn prepareTransaction(f: *Fixture) !void {
        _ = try f.db.prepareTransaction(@splat(9));
    }
    pub fn resolvePrepared(f: *Fixture) !void {
        _ = try f.db.resolvePrepared(@splat(9), .commit);
    }
    pub fn preparedOutcome(f: *Fixture) !void {
        _ = try f.db.preparedOutcome(@splat(9));
    }
    pub fn recordedPreparedOutcome(f: *Fixture) !void {
        _ = try f.db.recordedPreparedOutcome(@splat(9));
    }
    pub fn forgetPrepared(f: *Fixture) !void {
        _ = try f.db.forgetPrepared(@splat(9));
    }
    pub fn preparedTransactions(f: *Fixture) !void {
        a.free(try f.db.preparedTransactions(a));
    }

    // Change tracking and index builds.
    pub fn trackTable(f: *Fixture) !void {
        try f.db.trackTable("untracked", budgets);
    }
    pub fn untrackTable(f: *Fixture) !void {
        try f.db.untrackTable("tracked");
    }
    pub fn setTrackingBudgets(f: *Fixture) !void {
        try f.db.setTrackingBudgets("tracked", .{ .keys = 5, .bytes = 5_000 });
    }
    pub fn registerTrackingConsumer(f: *Fixture) !void {
        _ = try f.db.registerTrackingConsumer("tracked", "new", .{});
    }
    pub fn unregisterTrackingConsumer(f: *Fixture) !void {
        try f.db.unregisterTrackingConsumer("tracked", "c");
    }
    pub fn trackingConsumerExpiry(f: *Fixture) !void {
        _ = try f.db.trackingConsumerExpiry("tracked", "c");
    }
    pub fn readTrackingPage(f: *Fixture) !void {
        var page = try f.db.readTrackingPage(a, "tracked", "c", null, .{});
        page.deinit();
    }
    pub fn acknowledgeTracking(f: *Fixture) !void {
        try f.db.acknowledgeTracking("tracked", "c", 0);
    }
    pub fn maintainTracking(f: *Fixture) !void {
        _ = try f.db.maintainTracking("tracked");
    }
    pub fn resetTracking(f: *Fixture) !void {
        try f.db.resetTracking("tracked");
    }
    pub fn trackingStatus(f: *Fixture) !void {
        try free(try f.db.trackingStatus(a, "tracked", .{ .physical_pages = true }));
    }
    pub fn startIndexBuild(f: *Fixture) !void {
        (try f.db.startIndexBuild(a, "create index ix2 on indexed(v)", .{}, null)).?.deinit();
    }
    pub fn resumeIndexBuild(f: *Fixture) !void {
        (try f.db.resumeIndexBuild(a, "ix", .{})).deinit();
    }
    pub fn cancelIndexBuild(f: *Fixture) !void {
        (try f.db.cancelIndexBuild(a, "ix", .{})).deinit();
    }
    pub fn indexBuildStatus(f: *Fixture) !void {
        if (try f.db.indexBuildStatus(a, "ix")) |status| try free(status);
    }
    pub fn listIndexBuilds(f: *Fixture) !void {
        const list = try f.db.listIndexBuilds(a);
        defer a.free(list);
        for (list) |*status| status.deinit(a);
    }
    pub fn indexBuildStep(f: *Fixture) !void {
        _ = try f.build.?.step();
    }
    pub fn indexBuildRun(f: *Fixture) !void {
        try f.build.?.run();
    }
    pub fn indexBuildCancel(f: *Fixture) !void {
        try f.build.?.cancel();
    }

    // Extensions.
    pub fn installExtension(f: *Fixture) !void {
        try f.db.installExtension("trgm");
    }
    pub fn upgradeExtension(f: *Fixture) !void {
        try f.db.upgradeExtension("trgm");
    }
    pub fn rebuildExtension(f: *Fixture) !void {
        try f.db.rebuildExtension("trgm");
    }
    pub fn checkExtension(f: *Fixture) !void {
        try f.db.checkExtension("trgm");
    }
    pub fn dropExtension(f: *Fixture) !void {
        try f.db.dropExtension("trgm");
    }

    // Stores.
    pub fn bindNamedStore(f: *Fixture) !void {
        const store = try f.path("other.zova");
        defer a.free(store);
        zova.createVectorStore(store) catch |err| if (err != error.CantOpen and err != error.AlreadyExists) return err;
        try f.db.bindNamedStore(.vector, "other", store);
    }
    pub fn splitGraphStore(f: *Fixture) !void {
        const store = try f.path("split-graphs.zova");
        defer a.free(store);
        _ = try f.db.splitGraphStore(store);
    }
    pub fn splitObjectStore(f: *Fixture) !void {
        const store = try f.path("split-objects.zova");
        defer a.free(store);
        _ = try f.db.splitObjectStore(store);
    }
    pub fn splitVectorStore(f: *Fixture) !void {
        const store = try f.path("split-vectors.zova");
        defer a.free(store);
        _ = try f.db.splitVectorStore(store);
    }
    pub fn unbindGraphStore(f: *Fixture) !void {
        try f.db.unbindGraphStore();
    }
    pub fn unbindObjectStore(f: *Fixture) !void {
        try f.db.unbindObjectStore();
    }
    pub fn unbindVectorStore(f: *Fixture) !void {
        try f.db.unbindVectorStore();
    }
    pub fn boundVectorStore(f: *Fixture) !void {
        if (try f.db.boundVectorStore(a)) |info| try free(info);
    }
    pub fn listStores(f: *Fixture) !void {
        try free(try f.db.listStores(a));
    }

    // Graphs.
    pub fn createGraph(f: *Fixture) !void {
        try f.db.createGraph("new");
        try f.db.deleteGraph("new");
    }
    pub fn deleteGraph(f: *Fixture) !void {
        try f.db.deleteGraph("g");
    }
    pub fn graphInfo(f: *Fixture) !void {
        try free(try f.db.graphInfo(a, "g"));
    }
    pub fn listGraphs(f: *Fixture) !void {
        try free(try f.db.listGraphs(a));
    }
    pub fn putGraphNode(f: *Fixture) !void {
        try f.db.putGraphNode(.{ .graph_name = "g", .node_id = "z", .kind = "k" });
    }
    pub fn putGraphNodes(f: *Fixture) !void {
        try f.db.putGraphNodes(&.{.{ .graph_name = "g", .node_id = "z", .kind = "k" }});
    }
    pub fn putGraphNodesKeyed(f: *Fixture) !void {
        var keys: [1]i64 = undefined;
        try f.db.putGraphNodesKeyed(&.{.{ .graph_name = "g", .node_id = "z", .kind = "k" }}, &keys);
    }
    pub fn putGraphNodesFailing(f: *Fixture) !void {
        try f.db.putGraphNodes(&.{ .{ .graph_name = "g", .node_id = "z", .kind = "k" }, .{ .graph_name = "none", .node_id = "z", .kind = "k" } });
    }
    pub fn buildFreshGraphKeyed(f: *Fixture) !void {
        var nodes: [2]i64 = undefined;
        var edges: [1]i64 = undefined;
        try f.db.buildFreshGraphKeyed("fresh", &.{ .{ .node_id = "x", .kind = "k" }, .{ .node_id = "y", .kind = "k" } }, &.{.{ .from_node_ordinal = 0, .edge_type = "e", .to_node_ordinal = 1 }}, &nodes, &edges);
    }
    pub fn buildFreshGraphPreparedKeyed(f: *Fixture) !void {
        var nodes: [2]i64 = undefined;
        var edges: [1]i64 = undefined;
        try f.db.buildFreshGraphPreparedKeyed("fresh2", &.{ .{ .node_id = "x", .kind = "k" }, .{ .node_id = "y", .kind = "k" } }, &.{.{ .from_node_ordinal = 0, .edge_type = "e", .to_node_ordinal = 1 }}, &nodes, &edges);
    }
    pub fn getGraphNode(f: *Fixture) !void {
        try free(try f.db.getGraphNode(a, "g", "x"));
    }
    pub fn deleteGraphNode(f: *Fixture) !void {
        try f.db.deleteGraphNode("g", "x");
    }
    pub fn deleteGraphNodes(f: *Fixture) !void {
        try f.db.deleteGraphNodes("g", &.{ "x", "y" });
    }
    pub fn putGraphEdge(f: *Fixture) !void {
        try f.db.putGraphEdge(edge_input);
    }
    pub fn putGraphEdges(f: *Fixture) !void {
        try f.db.putGraphEdges(&.{edge_input});
    }
    pub fn putGraphEdgesKeyed(f: *Fixture) !void {
        var keys: [1]i64 = undefined;
        try f.db.putGraphEdgesKeyed(&.{edge_input}, &keys);
    }
    pub fn replaceGraphEdgePayloads(f: *Fixture) !void {
        try f.db.replaceGraphEdgePayloads("g", &.{.{ .edge_key = f.edge[0], .payload = "new" }});
    }
    pub fn graphEdgePayloadsGetMany(f: *Fixture) !void {
        try free(try f.db.graphEdgePayloadsGetMany(a, "g", &f.edge));
    }
    pub fn deleteGraphEdge(f: *Fixture) !void {
        try f.db.deleteGraphEdge(edge_input);
    }
    pub fn deleteGraphEdges(f: *Fixture) !void {
        try f.db.deleteGraphEdges(&.{edge_input});
    }
    pub fn graphNeighbors(f: *Fixture) !void {
        try free(try f.db.graphNeighbors(a, .{ .graph_name = "g", .node_id = "x" }));
    }
    pub fn graphScan(f: *Fixture) !void {
        try free(try f.db.graphScan(a, .{ .graph_name = "g", .node_limit = 5, .edge_limit = 5 }));
    }
    pub fn graphWalk(f: *Fixture) !void {
        try free(try f.db.graphWalk(a, .{ .graph_name = "g", .start_node_id = "x" }));
    }

    // Vectors.
    pub fn createVectorCollection(f: *Fixture) !void {
        try f.db.createVectorCollection("new", .{ .dimensions = 2, .metric = .l2 });
        try f.db.deleteVectorCollection("new");
    }
    pub fn deleteVectorCollection(f: *Fixture) !void {
        try f.db.deleteVectorCollection("v");
    }
    pub fn listVectorCollections(f: *Fixture) !void {
        try free(try f.db.listVectorCollections(a));
    }
    pub fn putVector(f: *Fixture) !void {
        try f.db.putVector("v", "b", point);
    }
    pub fn putVectors(f: *Fixture) !void {
        try f.db.putVectors("v", &.{ .{ .id = "b", .values = point }, .{ .id = "c", .values = point } });
    }
    pub fn getVector(f: *Fixture) !void {
        try free(try f.db.getVector(a, "v", "a"));
    }
    pub fn deleteVector(f: *Fixture) !void {
        try f.db.deleteVector("v", "a");
    }
    pub fn deleteVectors(f: *Fixture) !void {
        try f.db.deleteVectors("v", &.{ "a", "none" });
    }
    pub fn searchVectors(f: *Fixture) !void {
        try free(try f.db.searchVectors(a, "v", point, 3));
    }
    pub fn searchVectorsIn(f: *Fixture) !void {
        try free(try f.db.searchVectorsIn(a, "v", point, &.{"a"}, 3));
    }
    pub fn searchVectorsById(f: *Fixture) !void {
        try free(try f.db.searchVectorsById(a, "v", "a", 3));
    }

    // Objects.
    pub fn putObject(f: *Fixture) !void {
        _ = try f.db.putObject("another object");
    }
    pub fn getObject(f: *Fixture) !void {
        try free(try f.db.getObject(a, f.object));
    }
    pub fn readObjectRange(f: *Fixture) !void {
        var buffer: [8]u8 = undefined;
        _ = try f.db.readObjectRange(f.object, 1, &buffer);
    }
    pub fn objectManifest(f: *Fixture) !void {
        try free(try f.db.objectManifest(a, f.object));
    }
    pub fn deleteObject(f: *Fixture) !void {
        try f.db.deleteObject(f.object);
    }
    pub fn putObjectChunk(f: *Fixture) !void {
        try f.db.putObjectChunk(zova.objectChunkId("chunk"), "chunk");
    }
    pub fn assembleObjectFromChunks(f: *Fixture) !void {
        const id = zova.objectChunkId("chunk");
        try f.db.putObjectChunk(id, "chunk");
        try f.db.assembleObjectFromChunks(zova.objectId("chunk"), 5, &.{.{ .index = 0, .hash = id, .offset = 0, .size_bytes = 5 }});
    }
    pub fn deleteObjectChunk(f: *Fixture) !void {
        _ = try f.db.deleteObjectChunk(zova.objectChunkId("none"));
    }
    pub fn getObjectChunk(f: *Fixture) !void {
        try free(try f.db.getObjectChunk(a, zova.objectChunkId(content)));
    }
    pub fn objectWriter(f: *Fixture) !void {
        var writer = try f.db.objectWriter(a);
        defer writer.deinit();
        try writer.write("written beside the insert");
        _ = try writer.finish();
    }
    pub fn objectWriterFinish(f: *Fixture) !void {
        _ = try f.writer.?.finish();
    }
    pub fn objectWriterCancel(f: *Fixture) !void {
        try f.writer.?.cancel();
    }
    pub fn objectReader(f: *Fixture) !void {
        var reader = try f.db.objectReader(f.object);
        defer reader.deinit();
        var buffer: [64]u8 = undefined;
        _ = try reader.read(&buffer);
    }
    pub fn objectSeekableReader(f: *Fixture) !void {
        var reader = try f.db.objectSeekableReader(a, f.object);
        reader.deinit();
    }
    pub fn objectSeekableReaderRead(f: *Fixture) !void {
        var buffer: [64]u8 = undefined;
        _ = try f.reader.?.read(&buffer);
    }

    // Key-value entries.
    pub fn kvGet(f: *Fixture) !void {
        try free(try f.db.kvGet(a, "n", "k"));
    }
    pub fn kvPut(f: *Fixture) !void {
        try f.db.kvPut("n", "k", "new");
    }
    pub fn kvPutMany(f: *Fixture) !void {
        try f.db.kvPutMany("n", &.{ .{ .key = "k", .value = "new" }, .{ .key = "l", .value = "new" } });
    }
    pub fn kvDelete(f: *Fixture) !void {
        try f.db.kvDelete("n", "k");
    }
    pub fn kvDeleteMany(f: *Fixture) !void {
        try f.db.kvDeleteMany("n", &.{ "k", "l" });
    }
    pub fn kvClearNamespace(f: *Fixture) !void {
        try f.db.kvClearNamespace("n");
    }
    pub fn kvScan(f: *Fixture) !void {
        try free(try f.db.kvScan(a, "n", .{ .limit = 5 }));
    }
    pub fn kvPutIfAbsent(f: *Fixture) !void {
        _ = try f.db.kvPutIfAbsent("n", "absent", "new");
    }
    pub fn kvCompareAndPut(f: *Fixture) !void {
        _ = try f.db.kvCompareAndPut("n", "k", "old", "new");
    }
    pub fn kvCompareAndDelete(f: *Fixture) !void {
        _ = try f.db.kvCompareAndDelete("n", "k", "old");
    }
};

const names = @typeInfo(calls).@"struct".decl_names;

/// Calls that change the set, or the handle's connection: the next one gets a
/// new database.
fn remakes(name: []const u8) bool {
    for ([_][]const u8{ "enableReplication", "disableReplication", "remint", "split", "unbind", "bindNamed" }) |start| {
        if (std.mem.startsWith(u8, name, start)) return true;
    }
    return false;
}

const Result = struct {
    called: ?anyerror = null,
    /// Its error detail names the running write.
    explained: bool = false,
    insert: ?anyerror = null,
    /// The call left a transaction open.
    open: bool = false,
    /// The insert's rows on the handle and on another one.
    here: i64 = 0,
    there: i64 = 0,
};

/// Run `name` between the first and the second row of an insert of 3 rows.
fn callBeside(f: *Fixture, comptime name: []const u8) !Result {
    var result: Result = .{};
    var buffer: [128]u8 = undefined;
    const table = f.mode.table();
    {
        var insert = try f.db.prepare(try std.fmt.bufPrintSentinel(&buffer, "insert into {s} select n + 10 from {s} returning n", .{ table, table }, 0));
        defer insert.deinit();
        try testing.expectEqual(sqlite.Step.row, try insert.step());
        filesystem.clearDetail();
        @field(calls, name)(f) catch |err| {
            result.called = err;
            if (filesystem.takeDetail(err)) |detail| result.explained = std.mem.indexOf(u8, detail, "a write is still running") != null;
        };
        while (insert.step()) |step| {
            if (step == .done) break;
        } else |err| result.insert = err;
    }
    result.open = sqlite.c.sqlite3_get_autocommit(f.db.sqlite_db.handle) == 0;
    if (result.open) try f.db.commit();
    const count = try std.fmt.bufPrintSentinel(&buffer, "select count(*) from {s} where n > 10", .{table}, 0);
    result.here = try test_support.testingCount(&f.db, count);
    result.there = result.here;
    if (f.mode != .memory) {
        var other = try Database.openWithOptions(f.main, .{ .read_only = true });
        defer other.deinit();
        result.there = try test_support.testingCount(&other, count);
    }
    return result;
}

fn isAny(name: []const u8, comptime list: []const []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, name, item)) return true;
    return false;
}

/// Refused with a detail that says why. Without a commit protocol, tracking
/// calls and index build steps would have begun beside the insert; CWAL
/// refuses their begin itself.
fn isRefused(mode: Mode, name: []const u8) bool {
    if (isAny(name, &.{ "reclaimSpace", "backupTo", "compactTo" })) return true;
    if (mode != .memory) return false;
    return isAny(name, &.{
        "trackTable",       "untrackTable",     "setTrackingBudgets", "registerTrackingConsumer", "unregisterTrackingConsumer",
        "readTrackingPage", "maintainTracking", "resetTracking",      "acknowledgeTracking",      "trackingStatus",
        "indexBuildStatus", "listIndexBuilds",  "indexBuildStep",     "indexBuildRun",
    });
}

test "a call beside a running insert never undoes it silently" {
    for (std.enums.values(Mode)) |mode| {
        if (!cwal_set.available and mode != .memory) continue;
        var f = try Fixture.init(mode);
        defer f.deinit();
        inline for (names) |name| {
            errdefer std.debug.print("{t}: {s}\n", .{ mode, name });
            try f.restore();
            const result = try callBeside(&f, name);
            errdefer std.debug.print("{any}\n", .{result});
            // The rows are there, or the insert said that they are not.
            const rows: i64 = if (result.insert == null) 3 else 0;
            try testing.expectEqual(rows, result.here);
            try testing.expectEqual(rows, result.there);
            // Only a begin leaves a transaction open.
            try testing.expectEqual(result.called == null and std.mem.startsWith(u8, name, "begin"), result.open);
            if (isRefused(mode, name)) {
                try testing.expectEqual(@as(?anyerror, error.Busy), result.called);
                try testing.expect(result.explained);
            }
            // The caller ends this session with a commit of its own, as with
            // `beginImmediate`, so nothing is lost without a commit protocol.
            if (mode == .memory and std.mem.eql(u8, name, "beginFreshBuild")) try testing.expectEqual(@as(?anyerror, null), result.called);
            if (remakes(name)) {
                f.deinit();
                f = try Fixture.init(mode);
            }
        }
    }
}

/// A hash of every table in every file, without the outer write's `r`.
fn tables(db: *Database) !u64 {
    var hash: std.hash.Wyhash = .init(0);
    var schemas = try db.prepare("select name from pragma_database_list where name <> 'temp' order by name");
    defer schemas.finalize() catch {};
    var buffer: [300]u8 = undefined;
    while (try schemas.step() == .row) {
        const schema = schemas.columnText(0);
        var list = try db.sqlite_db.prepare(try std.fmt.bufPrintSentinel(&buffer, "select name, sql from \"{s}\".sqlite_schema where type in ('table', 'index') and name <> 'r' order by name", .{schema}, 0));
        defer list.finalize() catch {};
        while (try list.step() == .row) {
            const text = list.columnText(1);
            hash.update(list.columnText(0));
            hash.update(text);
            if (!std.ascii.startsWithIgnoreCase(text, "create table")) continue;
            var rows = try db.sqlite_db.prepare(try std.fmt.bufPrintSentinel(&buffer, "select * from \"{s}\".\"{s}\"", .{ schema, list.columnText(0) }, 0));
            defer rows.finalize() catch {};
            while (try rows.step() == .row) {
                for (0..@intCast(rows.columnCount())) |i| {
                    hash.update(&.{@backingInt(rows.columnType(@intCast(i)))});
                    hash.update(rows.columnBlob(@intCast(i)));
                }
            }
        }
    }
    return hash.final();
}

const inside = struct {
    var fixture: *Fixture = undefined;
    var call: *const fn (*Fixture) anyerror!void = undefined;
    var called: ?anyerror = null;

    fn run(context: ?*sqlite.c.sqlite3_context, _: c_int, _: [*c]?*sqlite.c.sqlite3_value) callconv(.c) void {
        called = if (call(fixture)) |_| null else |err| err;
        sqlite.c.sqlite3_result_int(context, 1);
    }
};

/// The names in the fixture's folder, in any order.
fn files(f: *Fixture) !u64 {
    var dir = try f.tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer dir.close(testing.io);
    var hash: u64 = 0;
    var it = dir.iterate();
    while (try it.next(testing.io)) |entry| hash +%= std.hash.Wyhash.hash(0, entry.name);
    return hash;
}

fn callsInAFunction(mode: Mode) !void {
    if (!cwal_set.available and mode != .memory) return error.SkipZigTest;
    var wrong: usize = 0;
    var all: usize = 0;
    var f = try Fixture.init(mode);
    defer f.deinit();
    // A database is used again as long as the calls change nothing in it: a
    // new one takes longer than the call.
    inline for (names) |name| {
        errdefer std.debug.print("{t}: {s}\n", .{ mode, name });
        // Whether the call writes: made alone.
        try f.restore();
        var before = try tables(&f.db);
        var there = try files(&f);
        const alone = @field(calls, name)(&f);
        const begins = sqlite.c.sqlite3_get_autocommit(f.db.sqlite_db.handle) == 0;
        if (begins) try f.db.rollback();
        const differs = try tables(&f.db) != before;
        const writes = begins or !std.meta.isError(alone) and differs;
        if (begins or differs or remakes(name) or try files(&f) != there) try f.remake();

        for ([_]bool{ false, true }) |transaction| {
            errdefer std.debug.print("in a transaction {}\n", .{transaction});
            try f.restore();
            there = try files(&f);
            inside.fixture = &f;
            inside.call = @field(calls, name);
            if (sqlite.c.sqlite3_create_function_v2(f.db.sqlite_db.handle, "inside", 0, sqlite.c.SQLITE_UTF8, null, inside.run, null, null, null) != sqlite.c.SQLITE_OK) return error.SqliteError;
            before = try tables(&f.db);
            if (transaction) try f.db.begin();
            var buffer: [100]u8 = undefined;
            const outer: anyerror!void = f.db.exec(try std.fmt.bufPrintSentinel(&buffer, "insert into {s} values (20), (20 + inside())", .{mode.table()}, 0));
            all += 1;
            const open = sqlite.c.sqlite3_get_autocommit(f.db.sqlite_db.handle) == 0;
            const committed: anyerror!void = if (open) f.db.commit() else {};
            const rows = try test_support.testingCount(&f.db, try std.fmt.bufPrintSentinel(&buffer, "select count(*) from {s} where n >= 20", .{mode.table()}, 0));
            const changed = try tables(&f.db) != before;
            const right = !changed and open == transaction and rows == 2 and !std.meta.isError(outer) and !std.meta.isError(committed) and (!writes or std.meta.eql(inside.called, @as(?anyerror, error.Misuse)) or
                // These refuse every transaction, before they look further.
                (transaction and std.meta.eql(inside.called, @as(?anyerror, error.ObjectTransactionActive))));
            if (!right) wrong += 1;
            if (!right) std.debug.print("{t}, in a transaction {}, {s}: {any}; writes {}, changed something {}, the outer write {any} with {d} of 2 rows, left a transaction {}\n", .{ mode, transaction, name, inside.called, writes, changed, outer, rows, open });
            if (!right or remakes(name) or try files(&f) != there) try f.remake();
        }
    }
    std.debug.print("{t}: {d} of {d} are wrong\n", .{ mode, wrong, all });
    try testing.expectEqual(0, wrong);
}

test "a call in a function of a running write only reads, or fails and changes nothing: in memory" {
    try callsInAFunction(.memory);
}

test "a call in a function of a running write only reads, or fails and changes nothing: one file" {
    try callsInAFunction(.cwal);
}

test "a call in a function of a running write only reads, or fails and changes nothing: with stores" {
    try callsInAFunction(.stores);
}

test "a call in a function of a running write only reads, or fails and changes nothing: with replication" {
    try callsInAFunction(.replicated);
}

test "tracking and reclaim calls run beside an open query in memory" {
    var f = try Fixture.init(.memory);
    defer f.deinit();
    inline for (.{ "registerTrackingConsumer", "acknowledgeTracking", "maintainTracking", "readTrackingPage", "trackingStatus", "indexBuildStatus", "reclaimSpace" }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        try f.restore();
        var query = try f.db.prepare("select n from r order by n");
        defer query.deinit();
        try testing.expectEqual(sqlite.Step.row, try query.step());
        try @field(calls, name)(&f);
        try testing.expectEqual(sqlite.Step.row, try query.step());
    }
}
