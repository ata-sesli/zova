//! Node-local replication state (#402, X2): the `<main>-node` file, the
//! store-path resolver, transitions that write no page of main, history
//! adoption, the installation identity and the fail-closed rules.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const cwal_set = @import("database/cwal_set.zig");
const store_routing = @import("database/store_routing.zig");
const node_state = if (cwal_set.available) @import("cwal/node_state.zig") else struct {};
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const replication_identity = @import("database/replication_identity.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

const Database = zova.Database;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn readFile(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io(), path, testing.allocator, .unlimited);
}

fn sampleState() node_state.State {
    var state: node_state.State = .{
        .node_id = @splat(0x01),
        .install_dev = 7,
        .install_ino = 1234,
        .role = .enabled,
        .current = @splat(0x22),
        .base = @splat(0x11),
        .history_adoption_pending = true,
        .marker_floor = 9,
    };
    state.putOverride(node_state.Override.init(2, .vector_store, "vec", @splat(0xaa), @splat(0xbb), 3, "stores/vec.zova") catch unreachable);
    state.putOverride(node_state.Override.init(1, .object_store, "obj", @splat(0xcc), @splat(0xdd), 3, "obj.zova") catch unreachable);
    state.path_adoption_pending = 1 << 2;
    return state;
}

fn encodeAlloc(state: *const node_state.State) ![]u8 {
    const bytes = try testing.allocator.alloc(u8, node_state.encodedLen(state));
    node_state.encode(state, bytes);
    return bytes;
}

test "node state: encode and decode round-trip, overrides kept in slot order" {
    if (!cwal_set.available) return error.SkipZigTest;
    const state = sampleState();
    const bytes = try encodeAlloc(&state);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(node_state.magic, bytes[0..8]);
    const back = try node_state.decode(bytes);
    try testing.expectEqualSlices(u8, &state.node_id, &back.node_id);
    try testing.expectEqual(state.install_dev, back.install_dev);
    try testing.expectEqual(state.install_ino, back.install_ino);
    try testing.expectEqual(node_state.Role.enabled, back.role);
    try testing.expectEqualSlices(u8, &state.current.?, &back.current.?);
    try testing.expectEqualSlices(u8, &state.base.?, &back.base.?);
    try testing.expect(back.history_adoption_pending);
    try testing.expect(back.ended == null);
    try testing.expectEqual(@as(u64, 9), back.marker_floor);
    try testing.expectEqual(@as(u32, 1 << 2), back.path_adoption_pending);
    try testing.expectEqual(@as(u8, 2), back.override_count);
    try testing.expectEqual(@as(u8, 1), back.overrides[0].slot);
    try testing.expectEqualStrings("obj", back.overrides[0].name());
    try testing.expectEqualStrings("stores/vec.zova", back.findOverride(2).?.path());
    try testing.expectEqual(@as(u32, 3), back.findOverride(2).?.incarnation);

    var ended = state;
    ended.role = .promoted;
    ended.current = null;
    ended.base = null;
    ended.history_adoption_pending = false;
    ended.ended = .{ .history_id = @splat(0x33), .k = 41 };
    const ended_bytes = try encodeAlloc(&ended);
    defer testing.allocator.free(ended_bytes);
    const ended_back = try node_state.decode(ended_bytes);
    try testing.expect(ended_back.current == null);
    try testing.expectEqual(@as(u64, 41), ended_back.ended.?.k);
}

test "node state: damage, a later version and inconsistent fields are refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    const state = sampleState();
    const bytes = try encodeAlloc(&state);
    defer testing.allocator.free(bytes);
    const copy = try testing.allocator.dupe(u8, bytes);
    defer testing.allocator.free(copy);

    // Any flipped byte fails the checksum.
    for ([_]usize{ 0, 16, 48, 64, 140, node_state.header_len + 5, bytes.len - 1 }) |at| {
        @memcpy(copy, bytes);
        copy[at] ^= 0x40;
        try testing.expectError(error.NodeStateCorrupt, node_state.decode(copy));
    }
    // Truncated or empty.
    try testing.expectError(error.NodeStateCorrupt, node_state.decode(bytes[0 .. bytes.len - 1]));
    try testing.expectError(error.NodeStateCorrupt, node_state.decode(bytes[0..0]));

    // A later version (checksum fixed up) belongs to a later build.
    const crc32c = std.hash.crc.@"CRC-32/ISCSI";
    const reseal = struct {
        fn f(b: []u8) void {
            std.mem.writeInt(u32, b[b.len - 4 ..][0..4], crc32c.hash(b[0 .. b.len - 4]), .little);
        }
    }.f;
    @memcpy(copy, bytes);
    std.mem.writeInt(u32, copy[8..12], node_state.format_version + 1, .little);
    reseal(copy);
    try testing.expectError(error.UnsupportedZovaVersion, node_state.decode(copy));
    // An unknown role.
    @memcpy(copy, bytes);
    std.mem.writeInt(u32, copy[48..52], 99, .little);
    reseal(copy);
    try testing.expectError(error.NodeStateCorrupt, node_state.decode(copy));
    // A path adoption pending for a slot without an override.
    @memcpy(copy, bytes);
    std.mem.writeInt(u32, copy[56..60], 1 << 5, .little);
    reseal(copy);
    try testing.expectError(error.NodeStateCorrupt, node_state.decode(copy));

    // A base without a pending adoption.
    var no_pending = state;
    no_pending.history_adoption_pending = false;
    const no_pending_bytes = try encodeAlloc(&no_pending);
    defer testing.allocator.free(no_pending_bytes);
    try testing.expectError(error.NodeStateCorrupt, node_state.decode(no_pending_bytes));
}

test "node state: an override holds only a relative path without .. and a valid slot and name" {
    if (!cwal_set.available) return error.SkipZigTest;
    const O = node_state.Override;
    try testing.expectError(error.InvalidArgument, O.init(1, .object_store, "o", @splat(0), @splat(0), 0, "/abs/o.zova"));
    try testing.expectError(error.InvalidArgument, O.init(1, .object_store, "o", @splat(0), @splat(0), 0, "../o.zova"));
    try testing.expectError(error.InvalidArgument, O.init(1, .object_store, "o", @splat(0), @splat(0), 0, "a/../../o.zova"));
    try testing.expectError(error.InvalidArgument, O.init(1, .object_store, "o", @splat(0), @splat(0), 0, ""));
    try testing.expectError(error.InvalidArgument, O.init(0, .object_store, "o", @splat(0), @splat(0), 0, "o.zova"));
    try testing.expectError(error.InvalidArgument, O.init(node_state.max_overrides + 1, .object_store, "o", @splat(0), @splat(0), 0, "o.zova"));
    try testing.expectError(error.InvalidArgument, O.init(1, .object_store, "", @splat(0), @splat(0), 0, "o.zova"));
    _ = try O.init(1, .object_store, "o", @splat(0), @splat(0), 0, "sub/o..zova");
}

test "node state: write replaces the file atomically and read returns null without one" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    try testing.expect(try node_state.read(main) == null);
    var state = sampleState();
    try node_state.write(main, &state);
    state.role = .disabling;
    try node_state.write(main, &state);
    const back = (try node_state.read(main)).?;
    try testing.expectEqual(node_state.Role.disabling, back.role);
    var new_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const new_path = try node_state.pathOf(&new_buffer, main, true);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io(), new_path, .{}));
    // A damaged file reads as damaged, never as absent.
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try node_state.pathOf(&path_buffer, main, false);
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = path, .data = "ZOVANODE" });
    try testing.expectError(error.NodeStateCorrupt, node_state.read(main));
}

// ---------------------------------------------------------------------
// The resolver: one routing per path, every override field must match.
// ---------------------------------------------------------------------

fn hexOf(comptime digit: u8) *const [64]u8 {
    const text: [64]u8 = @splat(digit);
    return &text;
}

const hex_aa = hexOf('a');
const hex_bb = hexOf('b');

fn row(slot: u8, role: []const u8, name: []const u8, store_id: []const u8, bound_set_id: []const u8) store_routing.Row {
    return .{ .slot = slot, .role = role, .name = name, .store_id = store_id, .bound_set_id = bound_set_id, .path = "/elsewhere/row.zova" };
}

test "resolver: a matching override routes the store under main's directory; any mismatch is inert" {
    if (!cwal_set.available) return error.SkipZigTest;
    var state = sampleState();
    var main_path = "/data/main.zova".*;
    var main_dir = "/data".*;
    var routing: store_routing.Routing = .{ .main_path = &main_path, .main_dir = &main_dir, .node = &state };
    var buffer: [std.fs.max_path_bytes]u8 = undefined;

    // Store ids compare as bytes, in either hexadecimal case.
    try testing.expectEqualStrings("/data/stores/vec.zova", try store_routing.resolve(&routing, row(2, "vector_store", "vec", hex_aa, hex_bb), &buffer));
    try testing.expectEqualStrings("/data/stores/vec.zova", try store_routing.resolve(&routing, row(2, "vector_store", "vec", hexOf('A'), hex_bb), &buffer));

    for ([_]store_routing.Row{
        row(3, "vector_store", "vec", hex_aa, hex_bb), // no override in the slot
        row(2, "graph_store", "vec", hex_aa, hex_bb), // another kind
        row(2, "vector_store", "vec2", hex_aa, hex_bb), // another name
        row(2, "vector_store", "vec", hexOf('c'), hex_bb), // another store
        row(2, "vector_store", "vec", hex_aa, hexOf('d')), // another binding
        row(2, "vector_store", "vec", hex_aa[0..62], hex_bb), // malformed id
    }) |r| {
        try testing.expectEqualStrings(r.path, try store_routing.resolve(&routing, r, &buffer));
        try testing.expect(store_routing.matching(&routing, r) == null);
    }

    // Without node state every row is its own path.
    routing.node = null;
    const r = row(2, "vector_store", "vec", hex_aa, hex_bb);
    try testing.expectEqualStrings(r.path, try store_routing.resolve(&routing, r, &buffer));
}

// ---------------------------------------------------------------------
// Transitions, adoption, installation identity and fail-closed rules.
// ---------------------------------------------------------------------

fn createSet(path: [:0]const u8) !void {
    var db = try Database.create(path);
    defer db.deinit();
    try db.exec("create table t(x); insert into t values (1)");
}

test "enable and re-mint write no page of main; main adopts the history in a commit of its own" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    try createSet(main);

    var db = try Database.open(main);
    defer db.deinit();
    const before = try readFile(main);
    defer testing.allocator.free(before);
    try db.enableReplication(.{});
    {
        const after = try readFile(main);
        defer testing.allocator.free(after);
        try testing.expectEqual(before.len, after.len);
        // Only the protection bytes 18/19 change (P3).
        try testing.expectEqualSlices(u8, before[0..18], after[0..18]);
        try testing.expectEqualSlices(u8, before[20..], after[20..]);
    }
    const node = (try node_state.read(main)).?;
    try testing.expectEqual(node_state.Role.enabled, node.role);
    // The reopen adopted the history: main's id is the node's.
    const status = try db.replicationStatus(testing.allocator);
    try testing.expect(status.enabled);
    try testing.expect(!status.history_adoption_pending);
    try testing.expectEqualSlices(u8, &node.current.?, &status.main_history_id.?);
    try testing.expectEqualSlices(u8, &node.current.?, &status.history_id);
    try testing.expectEqual(@as(u32, 0), status.path_adoption_pending);

    // A re-mint names a new history in the node state only; main keeps
    // the old id, accepted as `base`, until it adopts the new one.
    const main_before = try readFile(main);
    defer testing.allocator.free(main_before);
    try db.remintHistory();
    {
        const main_after = try readFile(main);
        defer testing.allocator.free(main_after);
        try testing.expectEqualSlices(u8, main_before, main_after);
    }
    const reminted = try db.replicationStatus(testing.allocator);
    try testing.expect(reminted.history_adoption_pending);
    try testing.expect(!std.mem.eql(u8, &status.history_id, &reminted.history_id));
    try testing.expectEqualSlices(u8, &status.history_id, &reminted.main_history_id.?);
    const pending = (try node_state.read(main)).?;
    try testing.expectEqualSlices(u8, &status.history_id, &pending.base.?);

    // The next open adopts it, and the set stays valid.
    db.deinit();
    db = try Database.open(main);
    const adopted = try db.replicationStatus(testing.allocator);
    try testing.expect(!adopted.history_adoption_pending);
    try testing.expect(!adopted.invalidated);
    try testing.expectEqualSlices(u8, &reminted.history_id, &adopted.main_history_id.?);
    try testing.expect((try node_state.read(main)).?.base == null);
}

test "a main history id the node state does not name is a discontinuity" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    try createSet(main);
    {
        var db = try Database.open(main);
        defer db.deinit();
        try db.enableReplication(.{});
        const foreign: replication_identity.HistoryId = @splat(0x5a);
        try db.sqlite_db.beginImmediate();
        try replication_identity.write(&db.sqlite_db, &foreign);
        try db.sqlite_db.commit();
    }
    var db = try Database.open(main);
    defer db.deinit();
    const status = try db.replicationStatus(testing.allocator);
    try testing.expect(status.invalidated);
    try testing.expectEqual(Database.ReplicationInvalidationReason.discontinuity, status.invalidation_reason);
}

/// A re-mint after adoption committed main's id but left the node state
/// pending (its gate was busy, or the process died between the two) takes
/// main's id as the base, so the next open finds invariant H. Also run by
/// the #402 mutation test (`mint-keeps-base`).
pub fn checkRemintAfterAdoptedId() !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    try createSet(main);
    var db = try Database.open(main);
    defer db.deinit();
    try db.enableReplication(.{});
    try db.remintHistory();
    const pending = (try node_state.read(main)).?;
    try testing.expect(pending.history_adoption_pending);
    try db.sqlite_db.beginImmediate();
    try replication_identity.write(&db.sqlite_db, &pending.current.?);
    try db.sqlite_db.commit();
    try db.remintHistory();
    const node = (try node_state.read(main)).?;
    try testing.expect(node.history_adoption_pending);
    try testing.expectEqualSlices(u8, &pending.current.?, &node.base.?);
    db.deinit();
    db = try Database.open(main);
    const status = try db.replicationStatus(testing.allocator);
    try testing.expect(!status.invalidated);
    try testing.expect(!status.history_adoption_pending);
}

test "a re-mint after adoption committed main's id but left the node state pending keeps invariant H" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkRemintAfterAdoptedId();
}

test "a stale main id while adoption is pending is a discontinuity at open, before a re-mint can take it as the base" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    try createSet(main);
    // Main holds an id that is neither the base nor the current one (a
    // stale main restored in place), while adoption is pending.
    const stale: replication_identity.HistoryId = @splat(0x5a);
    {
        var db = try Database.open(main);
        defer db.deinit();
        try db.enableReplication(.{});
        try db.remintHistory();
        const node = (try node_state.read(main)).?;
        try testing.expect(node.history_adoption_pending);
        try testing.expect(!std.mem.eql(u8, &stale, &node.base.?));
        try db.sqlite_db.beginImmediate();
        try replication_identity.write(&db.sqlite_db, &stale);
        try db.sqlite_db.commit();
    }
    // A writer's open, which every re-mint needs, records it first.
    var db = try Database.open(main);
    defer db.deinit();
    var status = try db.replicationStatus(testing.allocator);
    try testing.expect(status.invalidated);
    try testing.expectEqual(Database.ReplicationInvalidationReason.discontinuity, status.invalidation_reason);
    // The re-mint that recovers starts a new history from what main holds.
    try db.remintHistory();
    db.deinit();
    db = try Database.open(main);
    status = try db.replicationStatus(testing.allocator);
    try testing.expect(!status.invalidated);
    try testing.expect(!status.history_adoption_pending);
}

test "a main file replaced in place gets a new node id and invalidates the history" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    try createSet(main);
    {
        var db = try Database.open(main);
        defer db.deinit();
        try db.enableReplication(.{});
    }
    const before = (try node_state.read(main)).?;
    // A restore that writes the same bytes into a new file (new inode).
    const bytes = try readFile(main);
    defer testing.allocator.free(bytes);
    try std.Io.Dir.cwd().deleteFile(io(), main);
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = main, .data = bytes });
    // A file system that reuses the inode number and reports no birth time
    // (fuse2fs, some network file systems) cannot tell the new file apart.
    const now = cwal.fileId(main.ptr).?;
    if (now.dev == before.install_dev and now.ino == before.install_ino and now.btime == 0) return error.SkipZigTest;

    var db = try Database.open(main);
    defer db.deinit();
    const after = (try node_state.read(main)).?;
    try testing.expect(!std.mem.eql(u8, &before.node_id, &after.node_id));
    try testing.expect(!node_state.sameInstallation(&before, now));
    try testing.expect(node_state.sameInstallation(&after, now));
    const status = try db.replicationStatus(testing.allocator);
    try testing.expect(status.invalidated);
    try testing.expectEqual(Database.ReplicationInvalidationReason.discontinuity, status.invalidation_reason);
}

test "a main file created again with the same inode number is told apart by its birth time" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    try createSet(main);
    {
        var db = try Database.open(main);
        defer db.deinit();
        try db.enableReplication(.{});
    }
    // ext4 gives a file created in place of main main's inode number at
    // once; only the birth time differs. Recorded here as a node state
    // whose birth time is not main's.
    var node = (try node_state.read(main)).?;
    if (node.install_btime == 0) return error.SkipZigTest;
    try testing.expectEqual(cwal.fileId(main.ptr).?.btime, node.install_btime);
    node.install_btime +%= 1;
    try node_state.write(main, &node);

    var db = try Database.open(main);
    defer db.deinit();
    const after = (try node_state.read(main)).?;
    try testing.expect(!std.mem.eql(u8, &node.node_id, &after.node_id));
    try testing.expectEqual(cwal.fileId(main.ptr).?.btime, after.install_btime);
    const status = try db.replicationStatus(testing.allocator);
    try testing.expect(status.invalidated);
    try testing.expectEqual(Database.ReplicationInvalidationReason.discontinuity, status.invalidation_reason);
}

test "a protected set without node state fails closed" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    try createSet(main);
    {
        var db = try Database.open(main);
        defer db.deinit();
        try db.enableReplication(.{});
    }
    try node_state.remove(main);
    try testing.expectError(error.CommitSetNeedsRepair, Database.open(main));
    try testing.expectError(error.CommitSetNeedsRepair, Database.openWithOptions(main, .{ .read_only = true }));
}

test "disable ends at role disabled and leaves main's history id for the next enable to replace" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main = try testingDbPath(&buffer, tmp.sub_path[0..], "main.zova");
    try createSet(main);
    var db = try Database.open(main);
    defer db.deinit();
    try db.enableReplication(.{});
    const first = (try db.replicationStatus(testing.allocator)).history_id;
    try db.disableReplication();
    const disabled = (try node_state.read(main)).?;
    try testing.expectEqual(node_state.Role.disabled, disabled.role);
    try testing.expect(disabled.current == null);
    try testing.expect(!(try db.replicationStatus(testing.allocator)).enabled);
    try db.enableReplication(.{});
    const second = try db.replicationStatus(testing.allocator);
    try testing.expect(!std.mem.eql(u8, &first, &second.history_id));
    try testing.expect(!second.invalidated);
}

test "a backup and a compacted copy carry no history id and no node state" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
    const main = try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
    const backup = try testingDbPath(&buffers[1], tmp.sub_path[0..], "backup.zova");
    const compact = try testingDbPath(&buffers[2], tmp.sub_path[0..], "compact.zova");
    try createSet(main);
    {
        var db = try Database.open(main);
        defer db.deinit();
        try db.enableReplication(.{});
        try testing.expect((try db.replicationStatus(testing.allocator)).main_history_id != null);
        try db.backupTo(backup, .{});
        try db.compactTo(compact, .{});
    }
    for ([_][:0]const u8{ backup, compact }) |copy| {
        try testing.expect(try node_state.read(copy) == null);
        var db = try Database.open(copy);
        defer db.deinit();
        try testing.expect(!db.replicationEnabled());
        try testing.expect(try replication_identity.read(&db.sqlite_db) == null);
    }
}
