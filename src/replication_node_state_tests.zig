//! Node-local replication state (#402, X2): the `<main>-node` file, the
//! store-path resolver, transitions that write no page of main, history
//! adoption, the installation identity and the fail-closed rules.

const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const testing = std.testing;
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const cwal_set = @import("database/cwal_set.zig");
const store_routing = @import("database/store_routing.zig");
const node_state = if (cwal_set.available) @import("cwal/node_state.zig") else struct {};
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const replication_identity = @import("database/replication_identity.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const testingLinkDirectory = @import("zova_test_support.zig").testingLinkDirectory;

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
    // Full-width incarnations (#406): UINT64_MAX, and just above UINT32_MAX.
    state.putOverride(node_state.Override.init(2, .vector_store, "vec", @splat(0xaa), @splat(0xbb), std.math.maxInt(u64), "stores/vec.zova") catch unreachable);
    state.putOverride(node_state.Override.init(1, .object_store, "obj", @splat(0xcc), @splat(0xdd), @as(u64, std.math.maxInt(u32)) + 1, "obj.zova") catch unreachable);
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
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), back.findOverride(2).?.incarnation);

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

/// An override's incarnation is 64 bits wide (#406): UINT64_MAX and
/// UINT32_MAX + 1 are written at record offset 8 as eight little-endian
/// bytes and read back whole (mutation `node-incarnation-u32`).
pub fn checkFullWidthIncarnation() !void {
    const state = sampleState();
    const bytes = try encodeAlloc(&state);
    defer testing.allocator.free(bytes);
    // Records in slot order: obj (slot 1), then vec (slot 2).
    const first = node_state.header_len;
    const second = first + node_state.override_fixed_len + "obj".len + "obj.zova".len;
    try testing.expectEqual(@as(u64, std.math.maxInt(u32)) + 1, std.mem.readInt(u64, bytes[first + 8 ..][0..8], .little));
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), std.mem.readInt(u64, bytes[second + 8 ..][0..8], .little));
    const back = try node_state.decode(bytes);
    try testing.expectEqual(@as(u64, std.math.maxInt(u32)) + 1, back.findOverride(1).?.incarnation);
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), back.findOverride(2).?.incarnation);
}

test "node state: an override's incarnation keeps all 64 bits" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkFullWidthIncarnation();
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

/// Open `main` while `holder` keeps a write transaction on main: the
/// open's history adoption finds main busy and is skipped, so the open
/// succeeds with adoption still pending.
fn openWhileMainBusy(holder: *Database, main: [:0]const u8) !Database.ReplicationStatus {
    try holder.sqlite_db.beginImmediate();
    defer holder.sqlite_db.rollback() catch {};
    var db = try Database.open(main);
    defer db.deinit();
    return db.replicationStatus(testing.allocator);
}

test "adoption that finds main busy is skipped; re-mints and a disable complete meanwhile and the base stays main's id" {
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

    // Each re-mint moves only the current id; the base stays the id main
    // holds, however many re-mints come before adoption.
    var previous = first;
    for (0..3) |_| {
        try db.remintHistory();
        const busy = try openWhileMainBusy(&db, main);
        try testing.expect(busy.history_adoption_pending);
        try testing.expect(!busy.invalidated);
        try testing.expectEqualSlices(u8, &first, &busy.main_history_id.?);
        const node = (try node_state.read(main)).?;
        try testing.expectEqualSlices(u8, &first, &node.base.?);
        try testing.expect(!std.mem.eql(u8, &previous, &node.current.?));
        previous = node.current.?;
    }

    // The next open that finds main free adopts the latest history.
    db.deinit();
    db = try Database.open(main);
    const adopted = try db.replicationStatus(testing.allocator);
    try testing.expect(!adopted.history_adoption_pending);
    try testing.expect(!adopted.invalidated);
    try testing.expectEqualSlices(u8, &previous, &adopted.main_history_id.?);

    // A disable while adoption is pending completes and ends it; the next
    // enable starts a valid history.
    try db.remintHistory();
    _ = try openWhileMainBusy(&db, main);
    try db.disableReplication();
    const disabled = (try node_state.read(main)).?;
    try testing.expect(!disabled.history_adoption_pending);
    try testing.expect(disabled.base == null);
    try db.enableReplication(.{});
    const again = try db.replicationStatus(testing.allocator);
    try testing.expect(!again.invalidated);
    try testing.expect(!again.history_adoption_pending);
}

// ---------------------------------------------------------------------
// Routing end to end: each path that maps a bound store to a file, with
// a matching override and with a mismatched one (r3-decisions 7.6). X2
// writes no override, so these node states are written by hand.
// ---------------------------------------------------------------------

const RoutedSet = struct {
    buffers: [4][std.fs.max_path_bytes]u8 = undefined,
    dir: [:0]const u8 = undefined,
    main: [:0]const u8 = undefined,
    store: [:0]const u8 = undefined,
    moved: [:0]const u8 = undefined,

    /// `<sub>/main.zova`, a CWAL set bound to the vector store `images`
    /// at `<sub>/store.zova`, closed. A named store, so that `backupTo` and
    /// `compactTo` copy it into a file of its own.
    fn init(self: *RoutedSet, tmp: *std.testing.TmpDir, sub: []const u8) !void {
        self.dir = try testingDbPath(&self.buffers[0], tmp.sub_path[0..], sub);
        try std.Io.Dir.cwd().createDirPath(io(), self.dir);
        try self.paths();
        try zova.createVectorStore(self.store);
        var db = try Database.create(self.main);
        defer db.deinit();
        try testing.expectEqual(Database.CommitProtocol.cwal, db.commitProtocol());
        try db.bindNamedStore(.vector, "images", self.store);
        try db.exec("create table t(x); insert into t values (1)");
    }

    /// The paths under `dir`, after `dir` has moved.
    fn paths(self: *RoutedSet) !void {
        self.main = try std.fmt.bufPrintSentinel(&self.buffers[1], "{s}/main.zova", .{self.dir}, 0);
        self.store = try std.fmt.bufPrintSentinel(&self.buffers[2], "{s}/store.zova", .{self.dir}, 0);
        self.moved = try std.fmt.bufPrintSentinel(&self.buffers[3], "{s}/moved/store.zova", .{self.dir}, 0);
    }

    /// Move the store's file, and any file beside it named after it, to
    /// `moved/` (same file system: the same inodes).
    fn moveStore(self: *const RoutedSet) !void {
        var moved_dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
        try std.Io.Dir.cwd().createDirPath(io(), try std.fmt.bufPrint(&moved_dir_buffer, "{s}/moved", .{self.dir}));
        var dir = try std.Io.Dir.cwd().openDir(io(), self.dir, .{ .iterate = true });
        defer dir.close(io());
        var names: [8][64]u8 = undefined;
        var lens: [8]usize = undefined;
        var count: usize = 0;
        var iterator = dir.iterate();
        while (try iterator.next(io())) |entry| {
            if (entry.kind != .file or !std.mem.startsWith(u8, entry.name, "store.zova")) continue;
            @memcpy(names[count][0..entry.name.len], entry.name);
            lens[count] = entry.name.len;
            count += 1;
        }
        try testing.expect(count >= 1);
        for (names[0..count], lens[0..count]) |*name, len| {
            var to: [80]u8 = undefined;
            try std.Io.Dir.rename(dir, name[0..len], dir, try std.fmt.bufPrint(&to, "moved/{s}", .{name[0..len]}), io());
        }
    }

    /// Write a node state for the set whose override for the vector store
    /// names `moved/store.zova`; `matching` false gives it another store id.
    fn forgeOverride(self: *const RoutedSet, matching: bool) !void {
        try self.forge(.{ .matching = matching });
    }

    /// `moveStore` while a handle holds the store open. Windows moves no
    /// open file: there it copies the store, and the handle keeps the file
    /// at the old path, which no override and no adoption names. A copy has
    /// no wal-index, which a renamed store keeps: the reader returned, for
    /// the caller to close, has built it and keeps it.
    fn moveOpenStore(self: *const RoutedSet) !?Database {
        if (!windows) {
            try self.moveStore();
            return null;
        }
        const cwd = std.Io.Dir.cwd();
        const moved_dir = std.fs.path.dirname(self.moved).?;
        // It can be a junction, which `createDirPath` refuses.
        cwd.access(io(), moved_dir, .{}) catch try cwd.createDirPath(io(), moved_dir);
        for ([_][]const u8{ "", "-wal" }) |suffix| {
            var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
            const from = try std.fmt.bufPrint(&buffers[0], "{s}{s}", .{ self.store, suffix });
            const bytes = cwd.readFileAlloc(io(), from, testing.allocator, .limited(64 << 20)) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            defer testing.allocator.free(bytes);
            try cwd.writeFile(io(), .{ .sub_path = try std.fmt.bufPrint(&buffers[1], "{s}{s}", .{ self.moved, suffix }), .data = bytes });
        }
        return try Database.openWithOptions(self.main, .{ .read_only = true });
    }

    const Forge = struct {
        matching: bool = true,
        /// The override's path, relative to the set's directory.
        path: []const u8 = "moved/store.zova",
        /// Path adoption pending, as a promotion leaves it (#406).
        pending: bool = false,
    };

    /// Write a node state for the set with an override for the vector store
    /// as `options` says.
    fn forge(self: *const RoutedSet, options: Forge) !void {
        const matching = options.matching;
        var store_id: [32]u8 = undefined;
        var bound_set_id: [32]u8 = undefined;
        var slot: u8 = undefined;
        {
            var db = try Database.open(self.main);
            defer db.deinit();
            var stores = try db.listStores(testing.allocator);
            defer stores.deinit(testing.allocator);
            try testing.expectEqual(@as(usize, 1), stores.items.len);
            _ = try std.fmt.hexToBytes(&store_id, stores.items[0].store_id);
            _ = try std.fmt.hexToBytes(&bound_set_id, stores.items[0].bound_set_id);
            slot = stores.items[0].slot;
        }
        if (!matching) store_id[0] ^= 0xff;
        const id = cwal.fileId(self.main.ptr).?;
        var node: node_state.State = (try node_state.read(self.main)) orelse .{
            .node_id = node_state.newNodeId(),
            .install_dev = id.dev,
            .install_ino = id.ino,
            .install_btime = id.btime,
        };
        node.putOverride(try node_state.Override.init(slot, .vector_store, "images", store_id, bound_set_id, 1, options.path));
        if (options.pending) node.path_adoption_pending |= @as(u32, 1) << @intCast(slot);
        try node_state.write(self.main, &node);
    }
};

/// Whether `a` and `b` name the same file (one may be absolute).
fn expectSameFile(a: []const u8, b: []const u8) !void {
    var a_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var b_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const a_len = try std.Io.Dir.cwd().realPathFile(io(), a, &a_buffer);
    const b_len = try std.Io.Dir.cwd().realPathFile(io(), b, &b_buffer);
    try testing.expectEqualStrings(a_buffer[0..a_len], b_buffer[0..b_len]);
}

/// The store `images` that `db` has bound is the file `expected`: as its
/// binding resolves, as the store list has it and as SQLite attached it.
fn expectStoreAt(db: *Database, expected: []const u8) !void {
    var info = (try db.namedStoreInfo(testing.allocator, .vector, "images")).?;
    defer info.deinit(testing.allocator);
    try expectSameFile(expected, info.path);
    var stores = try db.listStores(testing.allocator);
    defer stores.deinit(testing.allocator);
    try expectSameFile(expected, stores.items[0].path);
    const schema = info.schema();
    const attached = sqlite.c.sqlite3_db_filename(db.sqlite_db.handle, schema.sqliteName());
    if (attached != null and std.mem.span(attached).len != 0) try expectSameFile(expected, std.mem.span(attached));
}

/// Every path that maps the bound store to a file finds it at `expected`:
/// open and attach, a read-only open, the inspection open (`inspect`,
/// `doctor`), the salvage open, maintenance, and the store copies of
/// `backupTo` and `compactTo`.
fn expectEveryPathAt(set: *const RoutedSet, tmp: *std.testing.TmpDir, expected: []const u8) !void {
    const registry = zova.bundledExtensionRegistry();
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try expectStoreAt(&db, expected);
        _ = try db.checkpoint(.passive);
        _ = try db.reclaimSpace(.{});
        try db.vacuum();
        try expectStoreAt(&db, expected);

        var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
        const backup = try testingDbPath(&buffers[0], tmp.sub_path[0..], "copies/backup.zova");
        const compact = try testingDbPath(&buffers[1], tmp.sub_path[0..], "copies/compact.zova");
        try std.Io.Dir.cwd().deleteTree(io(), std.fs.path.dirname(backup).?);
        try std.Io.Dir.cwd().createDirPath(io(), std.fs.path.dirname(backup).?);
        try db.backupTo(backup, .{});
        try db.compactTo(compact, .{});
        for ([_][:0]const u8{ backup, compact }) |copy| {
            try testing.expect(try node_state.read(copy) == null);
            var copied = try Database.open(copy);
            defer copied.deinit();
            var info = (try copied.namedStoreInfo(testing.allocator, .vector, "images")).?;
            defer info.deinit(testing.allocator);
            try testing.expect(std.mem.startsWith(u8, info.path, std.fs.path.dirname(backup).?));
        }
    }
    {
        var db = try Database.openWithOptions(set.main, .{ .read_only = true });
        defer db.deinit();
        try expectStoreAt(&db, expected);
    }
    {
        var db = try Database.openForExtensionInspectionWithExtensions(set.main, .{}, registry);
        defer db.deinit();
        try expectStoreAt(&db, expected);
    }
    {
        var db = try Database.openRefusedCwalSetForSalvageWithExtensions(set.main, registry);
        defer db.deinit();
        try expectStoreAt(&db, expected);
    }
}

/// A matching override routes every path to the store's new file. Also
/// run by the #402 mutation test (`route-no-override`).
pub fn checkMatchingOverride() !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: RoutedSet = .{};
    try set.init(&tmp, "set");
    try set.forgeOverride(true);
    try set.moveStore();
    try expectEveryPathAt(&set, &tmp, set.moved);
}

test "routing: a matching override routes every path to the store's new file" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkMatchingOverride();
}

/// A mismatched override is inert on every path. Also run by the #402
/// mutation test (`route-any-store`).
pub fn checkMismatchedOverride() !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: RoutedSet = .{};
    try set.init(&tmp, "set");
    try set.forgeOverride(false);
    // A file at the override's path that is no store: using it would fail.
    try std.Io.Dir.cwd().createDirPath(io(), std.fs.path.dirname(set.moved).?);
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = set.moved, .data = "not a store" });
    try expectEveryPathAt(&set, &tmp, set.store);
}

test "routing: a relocation wins over the override of a promoted set and drops it, also when a crash left it behind" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: RoutedSet = .{};
    try set.init(&tmp, "set");
    try set.forgeOverride(true);
    try set.moveStore();
    try expectEveryPathAt(&set, &tmp, set.moved);
    // The file the override names moves; main's row still has `set.store`.
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const again = try std.fmt.bufPrintSentinel(&buffer, "{s}/again.zova", .{set.dir}, 0);
    const cwd = std.Io.Dir.cwd();
    try std.Io.Dir.rename(cwd, set.moved, cwd, again, io());
    const moves = [_]zova.StoreMove{.{ .kind = .vector, .name = "images", .path = again }};
    for ([_]bool{ false, true }) |left_behind| {
        // As after a kill between the commit and the drop: main's row has
        // the new path, the override the old one.
        if (left_behind) try set.forgeOverride(true);
        _ = try Database.relocateStores(set.main, &moves, .{});
        const node = (try node_state.read(set.main)).?;
        for (node.overrides[0..node.override_count]) |*o| try testing.expect(!std.mem.eql(u8, o.name(), "images"));
        try expectEveryPathAt(&set, &tmp, again);
    }
}

test "routing: a mismatched override is inert on every path; main's row names the file" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkMismatchedOverride();
}

test "routing: a damaged node state fails closed on open and on salvage, never falling back to main's paths" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: RoutedSet = .{};
    try set.init(&tmp, "set");
    try set.forgeOverride(true);
    var node_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const node_path = try std.fmt.bufPrint(&node_buffer, "{s}-node", .{set.main});
    const bytes = try readFile(node_path);
    defer testing.allocator.free(bytes);
    bytes[40] ^= 0x01;
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = node_path, .data = bytes });
    try testing.expectError(error.CommitSetNeedsRepair, Database.open(set.main));
    try testing.expectError(error.CommitSetNeedsRepair, Database.openRefusedCwalSetForSalvageWithExtensions(set.main, zova.bundledExtensionRegistry()));
}

test "relocation: a set whose directory is renamed keeps its node id, its history and its overrides" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: RoutedSet = .{};
    try set.init(&tmp, "set");
    var history: replication_identity.HistoryId = undefined;
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try db.enableReplication(.{});
        history = (try db.replicationStatus(testing.allocator)).history_id;
    }
    try set.forgeOverride(true);
    try set.moveStore();
    const before = (try node_state.read(set.main)).?;

    var renamed_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const renamed = try testingDbPath(&renamed_buffer, tmp.sub_path[0..], "renamed");
    try std.Io.Dir.rename(std.Io.Dir.cwd(), set.dir, std.Io.Dir.cwd(), renamed, io());
    set.dir = renamed;
    try set.paths();

    var db = try Database.open(set.main);
    defer db.deinit();
    const after = (try node_state.read(set.main)).?;
    try testing.expectEqualSlices(u8, &before.node_id, &after.node_id);
    const status = try db.replicationStatus(testing.allocator);
    try testing.expect(status.enabled);
    try testing.expect(!status.invalidated);
    try testing.expectEqualSlices(u8, &history, &status.history_id);
    try expectStoreAt(&db, set.moved);
}

test "repair: an interrupted enable or disable refuses a reader and is finished by a writer that has the set alone" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]node_state.Role{ .enabling, .disabling }) |role| {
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
        var node = (try node_state.read(main)).?;
        node.role = role;
        try node_state.write(main, &node);

        try testing.expectError(error.CommitSetNeedsRepair, Database.openWithOptions(main, .{ .read_only = true }));
        {
            var db = try Database.open(main);
            defer db.deinit();
            try testing.expect(!db.replicationEnabled());
        }
        try testing.expectEqual(node_state.Role.disabled, (try node_state.read(main)).?.role);
        var reader = try Database.openWithOptions(main, .{ .read_only = true });
        reader.deinit();
    }
}

// ---------------------------------------------------------------------
// Path adoption and stale-override removal (#406, r3-decisions 7.6). The
// node states are a promotion's: an override per store with its path
// adoption pending.
// ---------------------------------------------------------------------

/// Main's binding row path for the vector store `images`.
fn rowPath(main: [:0]const u8, buffer: []u8) ![]const u8 {
    var db = try sqlite.Database.open(main);
    defer db.deinit();
    var stmt = try db.prepare("select path from main._zova_bound_stores where name = 'images'");
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return std.fmt.bufPrint(buffer, "{s}", .{stmt.columnText(0)});
}

/// `<realpath of dir>/<relative>`: the string path adoption writes.
fn adoptedPath(buffer: []u8, dir: []const u8, relative: []const u8) ![]const u8 {
    var real: [std.fs.max_path_bytes]u8 = undefined;
    const len = try std.Io.Dir.cwd().realPathFile(io(), dir, &real);
    return std.fmt.bufPrint(buffer, "{s}/{s}", .{ real[0..len], relative });
}

fn pendingSlots(main: [:0]const u8) !u32 {
    return (try node_state.read(main)).?.path_adoption_pending;
}

fn overrideCount(main: [:0]const u8) !u8 {
    return (try node_state.read(main)).?.override_count;
}

/// Invariant P: a pending override routes every path to the store's file;
/// a writer's open adopts it (main's row then names the file, in the
/// string the resolver gave) and drops the override; every path still
/// routes to the same file.
pub fn checkPathAdoption() !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: RoutedSet = .{};
    try set.init(&tmp, "set");
    try set.forge(.{ .pending = true });
    try set.moveStore();
    {
        var reader = try Database.openWithOptions(set.main, .{ .read_only = true });
        defer reader.deinit();
        try expectStoreAt(&reader, set.moved);
    }
    try testing.expect(try pendingSlots(set.main) != 0);
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try expectStoreAt(&db, set.moved);
    }
    try testing.expectEqual(@as(u32, 0), try pendingSlots(set.main));
    try testing.expectEqual(@as(u8, 0), try overrideCount(set.main));
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings(try adoptedPath(&buffers[0], set.dir, "moved/store.zova"), try rowPath(set.main, &buffers[1]));
    try expectEveryPathAt(&set, &tmp, set.moved);
}

test "path adoption: a writer's open rewrites main's row to the override's file and drops the override; every path routes to the same file before and after" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkPathAdoption();
}

/// Path adoption never waits: with main busy, a writer's open returns at
/// once (not after its busy timeout), the override and its pending flag
/// stay, and the store still routes to its file; the next open adopts.
pub fn checkBusyPathAdoption() !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: RoutedSet = .{};
    try set.init(&tmp, "set");
    var holder = try Database.open(set.main);
    defer holder.deinit();
    try set.forge(.{ .pending = true });
    var keeper = try set.moveOpenStore();
    defer if (keeper) |*k| k.deinit();
    {
        try holder.sqlite_db.beginImmediate();
        defer holder.sqlite_db.rollback() catch {};
        const start = std.Io.Clock.awake.now(io());
        var db = try Database.openWithOptions(set.main, .{ .busy_timeout_ms = 4000 });
        defer db.deinit();
        const elapsed = @divTrunc(start.durationTo(std.Io.Clock.awake.now(io())).toNanoseconds(), std.time.ns_per_ms);
        if (elapsed >= 2000) {
            std.debug.print("an open with main busy took {d} ms\n", .{elapsed});
            return error.AdoptionWaited;
        }
        try expectStoreAt(&db, set.moved);
        try testing.expectEqual(@as(u8, 1), try overrideCount(set.main));
        try testing.expect(try pendingSlots(set.main) != 0);
        var reader = try Database.openWithOptions(set.main, .{ .read_only = true });
        defer reader.deinit();
        try expectStoreAt(&reader, set.moved);
    }
    var db = try Database.open(set.main);
    defer db.deinit();
    try testing.expectEqual(@as(u8, 0), try overrideCount(set.main));
    try expectStoreAt(&db, set.moved);
}

test "path adoption: a busy main defers it without waiting; the override keeps routing until a later open adopts it" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkBusyPathAdoption();
}

/// Identity: a handle adopts a slot only where the file at the override's
/// path is the one it attached. A different store put there since the
/// open is not written into main's row.
pub fn checkPathIdentity() !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: RoutedSet = .{};
    try set.init(&tmp, "set");
    var holder = try Database.open(set.main);
    defer holder.deinit();
    try set.forge(.{ .pending = true });
    const moved_dir = std.fs.path.dirname(set.moved).?;
    var aside_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const aside = try std.fmt.bufPrint(&aside_buffer, "{s}/aside", .{set.dir});
    // Windows renames no directory with an open file in it: there `moved`
    // is a junction to `aside` from the start.
    if (windows) {
        try std.Io.Dir.cwd().createDirPath(io(), aside);
        var full: [2][std.fs.max_path_bytes]u8 = undefined;
        const root = full[0][0..try std.Io.Dir.cwd().realPathFile(io(), set.dir, &full[0])];
        const target = try std.fmt.bufPrint(&full[1], "{s}\\aside", .{root});
        var link: [std.fs.max_path_bytes]u8 = undefined;
        try testingLinkDirectory(target, try std.fmt.bufPrint(&link, "{s}\\moved", .{root}));
    }
    var keeper = try set.moveOpenStore();
    defer if (keeper) |*k| k.deinit();
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const original = try rowPath(set.main, &buffers[0]);
    var db = blk: {
        try holder.sqlite_db.beginImmediate();
        defer holder.sqlite_db.rollback() catch {};
        break :blk try Database.open(set.main);
    };
    defer db.deinit();
    try testing.expect(try pendingSlots(set.main) != 0);
    // Another store takes the override's path; `db` keeps the old file.
    if (windows)
        try std.Io.Dir.cwd().deleteDir(io(), moved_dir)
    else
        try std.Io.Dir.rename(std.Io.Dir.cwd(), moved_dir, std.Io.Dir.cwd(), aside, io());
    try std.Io.Dir.cwd().createDirPath(io(), moved_dir);
    try zova.createVectorStore(set.moved);
    try cwal_set.adoptPaths(db.cwal_conn.?, &db.sqlite_db);
    try testing.expectEqualStrings(original, try rowPath(set.main, &buffers[1]));
    try testing.expect(try pendingSlots(set.main) != 0);
}

test "path adoption: a file put at the override's path after the open is not adopted" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkPathIdentity();
}

/// A pending override whose row no longer matches (a rebind gave the slot
/// another store id) is not adopted: the update matches the whole key, so
/// main's row keeps its path, and the stale override is removed. Its path
/// names the row's own file, so the identity check passes and only the key
/// keeps the row as it is.
pub fn checkStalePendingOverride() !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: RoutedSet = .{};
    try set.init(&tmp, "set");
    try set.forge(.{ .matching = false, .pending = true, .path = "./store.zova" });
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const original = try rowPath(set.main, &buffers[0]);
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try expectStoreAt(&db, set.store);
    }
    try testing.expectEqualStrings(original, try rowPath(set.main, &buffers[1]));
    try testing.expectEqual(@as(u8, 0), try overrideCount(set.main));
}

test "path adoption: a pending override whose row was rebound leaves the row as it is and is removed" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkStalePendingOverride();
}

/// Stale-override removal at any node-state write: an enable drops an
/// override whose row no longer matches, and keeps a matching one.
pub fn checkPrune() !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]bool{ false, true }) |matching| {
        var set: RoutedSet = .{};
        try set.init(&tmp, if (matching) "matching" else "stale");
        try set.forge(.{ .matching = matching });
        if (matching) try set.moveStore();
        var db = try Database.open(set.main);
        defer db.deinit();
        try testing.expectEqual(@as(u8, 1), try overrideCount(set.main));
        try db.enableReplication(.{});
        try testing.expectEqual(@as(u8, if (matching) 1 else 0), try overrideCount(set.main));
        try expectStoreAt(&db, if (matching) set.moved else set.store);
    }
}

test "stale overrides: a node-state write removes an override whose row changed and keeps a matching one" {
    if (!cwal_set.available) return error.SkipZigTest;
    try checkPrune();
}

test "relocation: pending overrides route from the moved directory and a writer adopts the new location; an adopted slot routes by main's absolute path, as any bound store" {
    if (!cwal_set.available) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: RoutedSet = .{};
    try set.init(&tmp, "set");
    try set.forge(.{ .pending = true });
    try set.moveStore();

    // Pending: the override is relative to main's directory, so a rename of
    // the directory keeps the routing.
    var renamed_buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    const renamed = try testingDbPath(&renamed_buffers[0], tmp.sub_path[0..], "renamed");
    try std.Io.Dir.rename(std.Io.Dir.cwd(), set.dir, std.Io.Dir.cwd(), renamed, io());
    set.dir = renamed;
    try set.paths();
    {
        var reader = try Database.openWithOptions(set.main, .{ .read_only = true });
        defer reader.deinit();
        try expectStoreAt(&reader, set.moved);
    }
    // A writer's open adopts the location the set has now.
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try expectStoreAt(&db, set.moved);
    }
    try testing.expectEqual(@as(u8, 0), try overrideCount(set.main));
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings(try adoptedPath(&buffers[0], set.dir, "moved/store.zova"), try rowPath(set.main, &buffers[1]));

    // Adopted: no override is left, and main's row holds an absolute path.
    // Moving the directory again leaves the row naming the old location,
    // as for any bound store today: the open fails, and no override routes.
    const again = try testingDbPath(&renamed_buffers[1], tmp.sub_path[0..], "again");
    try std.Io.Dir.rename(std.Io.Dir.cwd(), set.dir, std.Io.Dir.cwd(), again, io());
    set.dir = again;
    try set.paths();
    try testing.expectEqual(@as(u8, 0), try overrideCount(set.main));
    try testing.expectError(error.CantOpen, Database.open(set.main));
}

/// Path adoption killed after its main commit, before its node-state write
/// (`kill` runs a writer's open in a child, killed at `point`): main's row
/// and the override name the same file, every path routes to it
/// (invariant P), and the next writer's node-state write removes the
/// override.
pub fn checkAdoptionKilled(kill: anytype) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var set: RoutedSet = .{};
    try set.init(&tmp, "set");
    try set.forge(.{ .pending = true });
    try set.moveStore();
    try kill(set.main, "path-adopt-committed");
    var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings(try adoptedPath(&buffers[0], set.dir, "moved/store.zova"), try rowPath(set.main, &buffers[1]));
    try testing.expectEqual(@as(u8, 1), try overrideCount(set.main));
    {
        var reader = try Database.openWithOptions(set.main, .{ .read_only = true });
        defer reader.deinit();
        try expectStoreAt(&reader, set.moved);
    }
    {
        var db = try Database.open(set.main);
        defer db.deinit();
        try expectStoreAt(&db, set.moved);
    }
    try testing.expectEqual(@as(u8, 0), try overrideCount(set.main));
    try expectEveryPathAt(&set, &tmp, set.moved);
}

// ---------------------------------------------------------------------
// Decoder fuzzing (#406: the override record's width changed).
// ---------------------------------------------------------------------

const fuzz_corpus = @import("fuzz_corpus.zig");

/// A decoded node state encodes back to the same bytes; anything else is
/// refused.
fn expectCanonicalNode(bytes: []const u8) !void {
    const state = node_state.decode(bytes) catch |err| switch (err) {
        error.NodeStateCorrupt, error.UnsupportedZovaVersion => return,
        error.Io, error.Busy => return err,
    };
    const again = try encodeAlloc(&state);
    defer testing.allocator.free(again);
    try testing.expectEqualSlices(u8, bytes, again);
}

fn resealNode(bytes: []u8) void {
    const crc32c = std.hash.crc.@"CRC-32/ISCSI";
    std.mem.writeInt(u32, bytes[bytes.len - 4 ..][0..4], crc32c.hash(bytes[0 .. bytes.len - 4]), .little);
}

test "fuzz: node-state decoder rejects arbitrary bytes or accepts them canonically" {
    if (comptime !cwal_set.available) return error.SkipZigTest;
    try std.testing.fuzz({}, fuzzNodeDecode, .{ .corpus = comptime &.{
        fuzz_corpus.slice("ZOVANODE\x01\x00\x00\x00\xa0\x00\x00\x00"),
        fuzz_corpus.slice("ZOVANODE\x02\x00\x00\x00"),
        fuzz_corpus.slice("not a node state"),
    } });
}

fn fuzzNodeDecode(_: void, smith: *std.testing.Smith) anyerror!void {
    var input: [4096]u8 = undefined;
    const len = smith.slice(&input);
    try expectCanonicalNode(input[0..len]);
}

test "fuzz: node-state decoder on edits of a valid node state with full-width overrides" {
    if (comptime !cwal_set.available) return error.SkipZigTest;
    try std.testing.fuzz({}, fuzzNodeEdits, .{
        .corpus = comptime &.{
            // No edit: the valid node state.
            fuzz_corpus.int(0) ++ fuzz_corpus.int(0) ++ fuzz_corpus.int(0),
            // The first override's incarnation, resealed.
            fuzz_corpus.int(1) ++ fuzz_corpus.int(node_state.header_len + 12) ++ fuzz_corpus.int(1) ++ fuzz_corpus.int(1) ++ fuzz_corpus.int(0),
        },
    });
}

fn fuzzNodeEdits(_: void, smith: *std.testing.Smith) anyerror!void {
    const state = sampleState();
    const good = try encodeAlloc(&state);
    defer testing.allocator.free(good);
    const edits = smith.valueRangeAtMost(u8, 0, 8);
    for (0..edits) |_| {
        const at = smith.index(good.len - 4);
        good[at] = smith.value(u8);
    }
    // Most edits are resealed, so the field checks see them, not the crc.
    if (smith.valueRangeAtMost(u8, 0, 3) != 0) resealNode(good);
    const keep = good.len - smith.valueRangeAtMost(u16, 0, @intCast(@min(good.len, 300)));
    try expectCanonicalNode(good[0..keep]);
}
