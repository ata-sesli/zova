//! A standby's slot-to-file map (src/replication_map.zig, #363 R2): the
//! state at an applied envelope, the torn-tail rule and the rewrite at
//! `Writer.open`.

const std = @import("std");
const testing = std.testing;
const cwal_set = @import("database/cwal_set.zig");
const sidecar_module = if (cwal_set.available) @import("replication_sidecar.zig") else struct {};
const map_module = if (cwal_set.available) @import("replication_map.zig") else struct {};
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

const map_file = "standby.zova" ++ sidecar_module.dir_suffix ++ "/" ++ map_module.members_name ++ "/" ++ map_module.file_name;

const Fixture = struct {
    tmp: testing.TmpDir,
    buffer: [256]u8 = undefined,
    main: [:0]u8 = undefined,

    /// In place: `main` points into `buffer`. Creates the sidecar
    /// directory the map lives under.
    fn init(fixture: *Fixture) !void {
        fixture.* = .{ .tmp = testing.tmpDir(.{}) };
        fixture.main = try testingDbPath(&fixture.buffer, fixture.tmp.sub_path[0..], "standby.zova");
        try fixture.tmp.dir.createDir(testing.io, "standby.zova" ++ sidecar_module.dir_suffix, .default_dir);
    }

    fn deinit(fixture: *Fixture) void {
        fixture.tmp.cleanup();
    }

    fn readMap(fixture: *Fixture) ![]u8 {
        return fixture.tmp.dir.readFileAlloc(testing.io, map_file, testing.allocator, .limited(1 << 20));
    }

    fn writeMap(fixture: *Fixture, bytes: []const u8) !void {
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = map_file, .data = bytes });
    }
};

/// An apply record at `k` whose cut has main and, per entry of `slots`,
/// that slot with incarnation `10 * slot`.
fn applied(k: u64, slots: []const u8) sidecar_module.Record {
    var record: sidecar_module.Record = .{ .history_id = @splat(1), .k = k, .cut_generation = k, .cut = .{} };
    record.cut.members[0] = .{ .slot = 0, .incarnation = 1, .generation = 1, .frame = 1, .cumulative = 1, .page_size = 512, .db_pages = 1 };
    for (slots, 1..) |slot, i| {
        record.cut.members[i] = .{ .slot = slot, .incarnation = 10 * slot, .generation = 1, .frame = 1, .cumulative = 1, .page_size = 512, .db_pages = 1 };
    }
    record.cut.len = @intCast(1 + slots.len);
    return record;
}

test "replication map: open records the apply record's cut, appends resolve by k" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const record = applied(2, &.{3});
    var writer = try map_module.Writer.open(testing.allocator, fixture.main, &record);
    defer writer.close();
    try writer.append(&.{ .{ .k = 5, .slot = 3, .present = false }, .{ .k = 5, .slot = 4, .incarnation = 41, .present = true } });
    try writer.append(&.{.{ .k = 8, .slot = 3, .incarnation = 31, .present = true }});

    var records = try map_module.load(testing.allocator, fixture.main);
    defer records.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 4), records.items.items.len);
    try testing.expectEqual(@as(?u64, null), records.stateAt(1)[3]);
    try testing.expectEqual(@as(?u64, 30), records.stateAt(2)[3]);
    try testing.expectEqual(@as(?u64, 30), records.stateAt(4)[3]);
    try testing.expectEqual(@as(?u64, null), records.stateAt(5)[3]);
    try testing.expectEqual(@as(?u64, 41), records.stateAt(5)[4]);
    try testing.expectEqual(@as(?u64, 31), records.stateAt(9)[3]);
    try testing.expectEqual(@as(?u64, null), records.stateAt(9)[0]);
    try testing.expect(records.has(8, 3, 31));
    try testing.expect(!records.has(8, 3, 30));
}

test "replication map: a torn or CRC-bad last record is ignored and dropped at open" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const record = applied(2, &.{3});
    {
        var writer = try map_module.Writer.open(testing.allocator, fixture.main, &record);
        defer writer.close();
        try writer.append(&.{.{ .k = 4, .slot = 5, .incarnation = 50, .present = true }});
    }
    const good = try fixture.readMap();
    defer testing.allocator.free(good);
    const full_len = good.len;

    // A torn tail: the last record cut short.
    try fixture.writeMap(good[0 .. full_len - 5]);
    {
        var records = try map_module.load(testing.allocator, fixture.main);
        defer records.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), records.items.items.len);
        try testing.expectEqual(@as(?u64, null), records.stateAt(4)[5]);
    }
    // A CRC-bad last record.
    const bad = try testing.allocator.dupe(u8, good);
    defer testing.allocator.free(bad);
    bad[full_len - 10] ^= 0xff;
    try fixture.writeMap(bad);
    {
        var records = try map_module.load(testing.allocator, fixture.main);
        defer records.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), records.items.items.len);
    }
    // The applier's open rewrites the map without it, and appends after it.
    {
        var writer = try map_module.Writer.open(testing.allocator, fixture.main, &record);
        defer writer.close();
        try testing.expectEqual(@as(usize, 1), writer.records.items.items.len);
        try writer.append(&.{.{ .k = 4, .slot = 5, .incarnation = 51, .present = true }});
    }
    const rewritten = try fixture.readMap();
    defer testing.allocator.free(rewritten);
    try testing.expectEqual(full_len, rewritten.len);
    var records = try map_module.load(testing.allocator, fixture.main);
    defer records.deinit(testing.allocator);
    try testing.expectEqual(@as(?u64, 51), records.stateAt(4)[5]);
}

test "replication map: damage before the last record fails closed" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const record = applied(2, &.{3});
    {
        var writer = try map_module.Writer.open(testing.allocator, fixture.main, &record);
        defer writer.close();
        try writer.append(&.{.{ .k = 4, .slot = 5, .incarnation = 50, .present = true }});
    }
    const good = try fixture.readMap();
    defer testing.allocator.free(good);
    // The first record (slot 3 at k 2) is damaged; the second is intact.
    const bad = try testing.allocator.dupe(u8, good);
    defer testing.allocator.free(bad);
    bad[map_module.record_len + 2] ^= 0xff;
    try fixture.writeMap(bad);
    try testing.expectError(error.ReplicationNeedsBootstrap, map_module.load(testing.allocator, fixture.main));
    try testing.expectError(error.ReplicationNeedsBootstrap, map_module.Writer.open(testing.allocator, fixture.main, &record));
    // A damaged header fails closed too.
    @memcpy(bad, good);
    bad[0] ^= 0xff;
    try fixture.writeMap(bad);
    try testing.expectError(error.ReplicationNeedsBootstrap, map_module.load(testing.allocator, fixture.main));
}

test "replication map: open drops records the apply record supersedes" {
    if (!cwal_set.available) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    {
        const record = applied(2, &.{3});
        var writer = try map_module.Writer.open(testing.allocator, fixture.main, &record);
        defer writer.close();
        try writer.append(&.{.{ .k = 4, .slot = 3, .incarnation = 31, .present = true }});
        try writer.append(&.{.{ .k = 6, .slot = 3, .present = false }});
        try writer.append(&.{.{ .k = 9, .slot = 3, .incarnation = 32, .present = true }});
    }
    // Applied up to 6 (slot 3 gone): only the later record survives, and
    // the state at 6 is the cut's.
    const record = applied(6, &.{});
    var writer = try map_module.Writer.open(testing.allocator, fixture.main, &record);
    defer writer.close();
    try testing.expectEqual(@as(usize, 1), writer.records.items.items.len);
    var records = try map_module.load(testing.allocator, fixture.main);
    defer records.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), records.items.items.len);
    try testing.expectEqual(@as(?u64, null), records.stateAt(6)[3]);
    try testing.expectEqual(@as(?u64, 32), records.stateAt(9)[3]);
}
