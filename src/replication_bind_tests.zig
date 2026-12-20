//! A store bound on a replication-enabled set (#575): the bind protects
//! the store's file before it joins the set (P3, #361), the first cut that
//! sees the store active starts its stream with a bootstrap entry, and a
//! standby follows it. Unbind stays refused.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const replication = @import("replication.zig");
const export_tests = @import("replication_export_tests.zig");
const prepare_fx = @import("replication_prepare_source_tests.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const max_bound_store_slot = @import("database/types.zig").max_bound_store_slot;

const Database = zova.Database;
const Set = export_tests.Set;
const open = export_tests.open;
const cut = export_tests.cut;
const write = export_tests.write;
const follow = export_tests.follow;

/// Create vector store `name` beside the set and bind it on `db`, with
/// collection `name`.
fn bindStore(db: *Database, buffer: []u8, sub_path: []const u8, name: []const u8) ![:0]const u8 {
    var file: [64]u8 = undefined;
    const path = try testingDbPath(buffer, sub_path, try std.fmt.bufPrint(&file, "{s}.zova", .{name}));
    try zova.createVectorStore(path);
    try db.bindNamedStore(.vector, name, path);
    const view = try (try db.storeView(.vector, name)).vectors();
    try view.createVectorCollection(name, .{ .dimensions = 2, .metric = .l2 });
    return path;
}

fn putVector(db: *Database, name: []const u8, round: usize) !void {
    const view = try (try db.storeView(.vector, name)).vectors();
    var key: [16]u8 = undefined;
    try view.putVector(name, try std.fmt.bufPrint(&key, "r{d}", .{round}), .{ .f32 = &.{ @floatFromInt(round), 2 } });
}

/// The standby at `path` reads vectors r0..r`rounds - 1` of store `name`,
/// and no r`rounds`.
fn expectStandbyVectors(path: [:0]const u8, name: []const u8, rounds: usize) !void {
    var reader = try Database.openWithOptions(path, .{ .read_only = true });
    defer reader.deinit();
    const view = try (try reader.storeView(.vector, name)).vectors();
    var key: [16]u8 = undefined;
    for (0..rounds) |round| try testing.expect(try view.hasVector(name, try std.fmt.bufPrint(&key, "r{d}", .{round})));
    try testing.expect(!try view.hasVector(name, try std.fmt.bufPrint(&key, "r{d}", .{rounds})));
}

test "bind on an enabled set: the store is protected, joins at the next cut and a standby follows it" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(tmp.sub_path[0..]);

    var db = try open(set.main);
    defer db.deinit();
    try write(&db, 0);
    _ = try cut(&db);
    _ = try db.exportBootstrap(set.bootstrap, null);
    try replication.Standby.create(set.standby, set.bootstrap);
    var standby = try replication.Standby.open(testing.allocator, set.standby);
    defer standby.close();

    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try bindStore(&db, &buffer, tmp.sub_path[0..], "img");
    try testing.expect(try cwal_set.isProtected(path));
    try putVector(&db, "img", 0);
    // Until a cut starts the store's stream, a token names the next cut.
    const token = try db.commitToken();
    const position = try db.historyPosition();
    try testing.expectEqual(position.k + 1, token.k);

    try testing.expectEqual(token.k, try cut(&db));
    try follow(&db, &standby);
    try expectStandbyVectors(set.standby, "img", 1);

    // From then on the store streams like any other member.
    for (1..4) |round| {
        try putVector(&db, "img", round);
        try write(&db, round);
        if (round == 2) _ = try db.checkpoint(.truncate);
    }
    _ = try cut(&db);
    try follow(&db, &standby);
    try expectStandbyVectors(set.standby, "img", 4);
    try export_tests.expectSame(&db, set.standby, 4);

    // Unbind stays refused.
    try testing.expectError(error.Misuse, db.unbindNamedStore(.vector, "img"));
}

test "a set with node state binds a store: replication enabled, then disabled" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(tmp.sub_path[0..]);
    {
        var db = try open(set.main);
        defer db.deinit();
        try db.disableReplication();
    }
    var db = try open(set.main);
    defer db.deinit();
    try testing.expect(!db.replicationEnabled());
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    _ = try bindStore(&db, &buffer, tmp.sub_path[0..], "img");
    try putVector(&db, "img", 0);
}

test "bind on an enabled set, then a re-mint before the first cut: the new history's bootstrap has the store" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(tmp.sub_path[0..]);
    var db = try open(set.main);
    defer db.deinit();
    try write(&db, 0);
    _ = try cut(&db);
    const before = try db.historyPosition();

    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try bindStore(&db, &buffer, tmp.sub_path[0..], "img");
    try putVector(&db, "img", 0);
    try db.remintHistory();
    try testing.expect(try cwal_set.isProtected(path));
    try putVector(&db, "img", 1);
    _ = try cut(&db);
    const after = try db.historyPosition();
    try testing.expect(!std.mem.eql(u8, &before.history_id, &after.history_id));

    _ = try db.exportBootstrap(set.bootstrap, null);
    try replication.Standby.create(set.standby, set.bootstrap);
    var standby = try replication.Standby.open(testing.allocator, set.standby);
    defer standby.close();
    try expectStandbyVectors(set.standby, "img", 2);
    try putVector(&db, "img", 2);
    _ = try cut(&db);
    try follow(&db, &standby);
    try expectStandbyVectors(set.standby, "img", 3);
}

test "a standby that followed a bound store promotes: the store is writable, and a new history streams it" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(tmp.sub_path[0..]);
    {
        var db = try open(set.main);
        defer db.deinit();
        try write(&db, 0);
        _ = try cut(&db);
        _ = try db.exportBootstrap(set.bootstrap, null);
        try replication.Standby.create(set.standby, set.bootstrap);
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        _ = try bindStore(&db, &buffer, tmp.sub_path[0..], "img");
        try putVector(&db, "img", 0);
        _ = try cut(&db);
        var standby = try replication.Standby.open(testing.allocator, set.standby);
        try follow(&db, &standby);
        _ = try standby.promote();
    }
    var promoted = try open(set.standby);
    defer promoted.deinit();
    try putVector(&promoted, "img", 1);
    try promoted.enableReplication(.{});
    try putVector(&promoted, "img", 2);
    _ = try cut(&promoted);

    var second_buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const bootstrap = try testingDbPath(&second_buffers[0], tmp.sub_path[0..], "bootstrap-2");
    const second = try testingDbPath(&second_buffers[1], tmp.sub_path[0..], "standby-2.zova");
    _ = try promoted.exportBootstrap(bootstrap, null);
    try replication.Standby.create(second, bootstrap);
    try expectStandbyVectors(second, "img", 3);
}

test "a bind while a prepare holds main is Busy and leaves the store's file plain; after the resolution it binds" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(tmp.sub_path[0..]);
    var db = try open(set.main);
    defer db.deinit();
    try write(&db, 0);
    const xid = prepare_fx.xidOf(7);
    try prepare_fx.prepare(&db, .main, xid, 1);

    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "img.zova");
    try zova.createVectorStore(path);
    try testing.expectError(error.Busy, db.bindNamedStore(.vector, "img", path));
    try testing.expect(!try cwal_set.isProtected(path));
    _ = try db.resolvePrepared(xid, .commit);
    try db.bindNamedStore(.vector, "img", path);
    try testing.expect(try cwal_set.isProtected(path));
}

test "an enabled set binds up to its store limit; one cut starts every new stream, and a standby follows them all" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(tmp.sub_path[0..]);
    var db = try open(set.main);
    defer db.deinit();
    try write(&db, 0);
    _ = try cut(&db);
    _ = try db.exportBootstrap(set.bootstrap, null);
    try replication.Standby.create(set.standby, set.bootstrap);
    var standby = try replication.Standby.open(testing.allocator, set.standby);
    defer standby.close();

    // `vec` holds slot 1.
    var names: [max_bound_store_slot - 1][8]u8 = undefined;
    for (&names, 0..) |*name, i| {
        const text = try std.fmt.bufPrint(name, "s{d:0>2}", .{i});
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = try bindStore(&db, &buffer, tmp.sub_path[0..], text);
        try testing.expect(try cwal_set.isProtected(path));
        try putVector(&db, text, 0);
    }
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const extra = try testingDbPath(&buffer, tmp.sub_path[0..], "extra.zova");
    try zova.createVectorStore(extra);
    try testing.expectError(error.BoundStoreLimit, db.bindNamedStore(.vector, "extra", extra));
    try testing.expect(!try cwal_set.isProtected(extra));

    _ = try cut(&db);
    try follow(&db, &standby);
    for (&names, 0..) |*name, i| try expectStandbyVectors(set.standby, try std.fmt.bufPrint(name, "s{d:0>2}", .{i}), 1);
    try export_tests.expectSame(&db, set.standby, 1);
}

test "a split on an enabled set: the new store is protected, takes main's graph, and a standby follows it" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: Set = .{};
    try set.create(tmp.sub_path[0..]);
    var db = try open(set.main);
    defer db.deinit();
    try db.createGraph("g");
    try db.putGraphNode(.{ .graph_name = "g", .node_id = "n1", .kind = "k" });
    try write(&db, 0);
    _ = try cut(&db);
    _ = try db.exportBootstrap(set.bootstrap, null);
    try replication.Standby.create(set.standby, set.bootstrap);
    var standby = try replication.Standby.open(testing.allocator, set.standby);
    defer standby.close();

    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try testingDbPath(&buffer, tmp.sub_path[0..], "graph.zova");
    _ = try db.splitNamedStore(.graph, "default", path);
    try testing.expect(try cwal_set.isProtected(path));
    try db.putGraphNode(.{ .graph_name = "g", .node_id = "n2", .kind = "k" });
    _ = try cut(&db);
    try follow(&db, &standby);
    var reader = try Database.openWithOptions(set.standby, .{ .read_only = true });
    defer reader.deinit();
    try testing.expect(try reader.hasGraphNode("g", "n1"));
    try testing.expect(try reader.hasGraphNode("g", "n2"));
    _ = try reader.storeView(.graph, "default");
}
