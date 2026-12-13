//! Checkpoints over a whole database set (#258) and the commit-protocol
//! getter outside CWAL (#292).

const Database = @import("zova.zig").Database;
const createGraphStore = @import("zova.zig").createGraphStore;
const createObjectStore = @import("zova.zig").createObjectStore;
const createVectorStore = @import("zova.zig").createVectorStore;
const cwal_available = @import("database/cwal_set.zig").available;
const probeCommitProtocol = @import("zova.zig").probeCommitProtocol;
const std = @import("std");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const testingCreatePlain = @import("zova_test_support.zig").testingCreatePlain;
const testingUseRollback = @import("zova_test_support.zig").testingUseRollback;
const testingUseWal = @import("zova_test_support.zig").testingUseWal;

const Paths = struct {
    main_buffer: [std.fs.max_path_bytes]u8 = undefined,
    object_buffer: [std.fs.max_path_bytes]u8 = undefined,
    vector_buffer: [std.fs.max_path_bytes]u8 = undefined,
    graph_buffer: [std.fs.max_path_bytes]u8 = undefined,
    main: [:0]u8 = undefined,
    graph: [:0]u8 = undefined,
};

/// Create a main database with one bound store of each kind.
fn createBoundSet(paths: *Paths, sub_path: []const u8) !Database {
    paths.main = try testingDbPath(&paths.main_buffer, sub_path, "main.zova");
    const object_path = try testingDbPath(&paths.object_buffer, sub_path, "objects.zova");
    const vector_path = try testingDbPath(&paths.vector_buffer, sub_path, "vectors.zova");
    paths.graph = try testingDbPath(&paths.graph_buffer, sub_path, "graphs.zova");
    var db = try testingCreatePlain(paths.main);
    errdefer db.deinit();
    try createObjectStore(object_path);
    try createVectorStore(vector_path);
    try createGraphStore(paths.graph);
    try db.bindObjectStore(object_path);
    try db.bindVectorStore(vector_path);
    try db.bindGraphStore(paths.graph);
    // A rollback-journal set; the tests switch it to WAL themselves.
    _ = try testingUseRollback(&db);
    return db;
}

test "checkpoint reports WAL frames per member in set order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    var db = try createBoundSet(&paths, tmp.sub_path[0..]);
    defer db.deinit();

    // Not in WAL mode: every member reports zero frames.
    const rollback = try db.checkpoint(.passive);
    try std.testing.expectEqual(@as(usize, 4), rollback.members().len);
    for (rollback.members()) |entry| {
        try std.testing.expect(!entry.busy);
        try std.testing.expectEqual(@as(u64, 0), entry.wal_frames);
        try std.testing.expectEqual(@as(u64, 0), entry.checkpointed_frames);
    }

    try std.testing.expectEqual(@as(usize, 4), try testingUseWal(&db));
    try db.exec("create table records(id integer primary key, body text)");
    try db.exec("insert into records(body) values('one')");
    _ = try db.putObject("object body");
    try db.kvPut("ns", "key", "value");

    const passive = try db.checkpoint(.passive);
    try std.testing.expectEqual(.main, passive.members()[0].member);
    try std.testing.expectEqual(.object_store, passive.members()[1].member);
    try std.testing.expectEqual(.vector_store, passive.members()[2].member);
    try std.testing.expectEqual(.graph_store, passive.members()[3].member);
    const main = passive.members()[0];
    try std.testing.expect(!main.busy);
    try std.testing.expect(main.wal_frames > 0);
    try std.testing.expectEqual(main.wal_frames, main.checkpointed_frames);
    try std.testing.expect(passive.members()[1].wal_frames > 0);

    const truncated = try db.checkpoint(.truncate);
    for (truncated.members()) |entry| {
        try std.testing.expect(!entry.busy);
        try std.testing.expectEqual(@as(u64, 0), entry.wal_frames);
    }
}

test "checkpoint is refused inside a transaction and runs on a read-only handle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    var db = try createBoundSet(&paths, tmp.sub_path[0..]);
    defer db.deinit();

    try db.begin();
    try std.testing.expectError(error.ObjectTransactionActive, db.checkpoint(.passive));
    try db.rollback();

    // Open refuses a native set out of WAL mode (#292, #293).
    _ = try testingUseWal(&db);
    var reader = try Database.openWithOptions(paths.main, .{ .read_only = true });
    defer reader.deinit();
    _ = try reader.checkpoint(.passive);
}

test "a set outside CWAL reports plain WAL, and only CWAL builds switch it" {
    var memory = try Database.createWithOptions(":memory:", .{ .commit_protocol = .plain_wal });
    defer memory.deinit();
    try std.testing.expectEqual(Database.CommitProtocol.plain_wal, memory.commitProtocol());

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var paths: Paths = .{};
    var db = try createBoundSet(&paths, tmp.sub_path[0..]);
    defer db.deinit();
    try std.testing.expectEqual(Database.CommitProtocol.plain_wal, db.commitProtocol());
    try std.testing.expectEqual(Database.CommitProtocol.plain_wal, try probeCommitProtocol(paths.main));

    if (cwal_available) {
        // Already plain WAL: nothing changes.
        try db.setCommitProtocol(.plain_wal);
    } else {
        try std.testing.expectError(error.UnsupportedZovaVersion, db.setCommitProtocol(.plain_wal));
        try std.testing.expectError(error.UnsupportedZovaVersion, db.setCommitProtocol(.cwal));
    }
    try std.testing.expectEqual(Database.CommitProtocol.plain_wal, db.commitProtocol());
}
