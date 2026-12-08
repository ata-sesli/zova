//! The standby sidecar (src/replication_sidecar.zig, #363): the apply record's
//! slots, the envelope store's receive rules, write order and recovery, and
//! the fail-closed cases.

const std = @import("std");
const testing = std.testing;
const cwal_set = @import("database/cwal_set.zig");
const format = @import("replication_format.zig");
const sidecar_module = if (cwal_set.available) @import("replication_sidecar.zig") else struct {};
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

const history = [16]u8{ 0x10, 0x21, 0x32, 0x43, 0x54, 0x65, 0x76, 0x87, 0x98, 0xa9, 0xba, 0xcb, 0xdc, 0xed, 0xfe, 0x0f };
const other_history = [16]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
const page_size = 512;

/// A cut of main (incarnation 1) and, with `store`, slot 3 (incarnation 7),
/// at the start of the history.
fn initialRecord(k: u64, store: bool) sidecar_module.Record {
    var record: sidecar_module.Record = .{ .history_id = history, .k = k, .cut_generation = k, .cut = .{} };
    record.cut.members[0] = .{ .slot = 0, .incarnation = 1, .generation = 1, .frame = 4, .cumulative = 4, .page_size = page_size, .db_pages = 4 };
    record.cut.len = 1;
    if (store) {
        record.cut.members[1] = .{ .slot = 3, .incarnation = 7, .generation = 2, .frame = 2, .cumulative = 2, .page_size = page_size, .db_pages = 2 };
        record.cut.len = 2;
    }
    return record;
}

const EntrySpec = struct {
    slot: u32 = 0,
    kind: format.EntryKind = .delta,
    incarnation: u64 = 1,
    db_pages: u32 = 4,
    cumulative: u64,
    pages: []const u32 = &.{1},
    page_size: u32 = page_size,
};

/// Envelope `k` of `history_id` with the given entries; each page image is
/// filled with the low byte of k.
fn envelope(allocator: std.mem.Allocator, history_id: format.HistoryId, k: u64, specs: []const EntrySpec) ![]u8 {
    var images: std.ArrayList([]u8) = .empty;
    defer {
        for (images.items) |image| allocator.free(image);
        images.deinit(allocator);
    }
    var page_lists: [format.max_entries][]format.Page = undefined;
    var entries: [format.max_entries]format.Entry = undefined;
    defer for (page_lists[0..specs.len]) |list| allocator.free(list);
    for (specs, 0..) |spec, i| {
        page_lists[i] = try allocator.alloc(format.Page, spec.pages.len);
        for (spec.pages, 0..) |pgno, j| {
            const image = try allocator.alloc(u8, spec.page_size);
            @memset(image, @truncate(k));
            try images.append(allocator, image);
            page_lists[i][j] = .{ .pgno = pgno, .image = image };
        }
        entries[i] = .{
            .slot = spec.slot,
            .kind = spec.kind,
            .page_size = spec.page_size,
            .db_pages = spec.db_pages,
            .incarnation = spec.incarnation,
            .generation = 1,
            .frame = @intCast(spec.cumulative),
            .cumulative = spec.cumulative,
            .pages = page_lists[i],
        };
    }
    const value: format.Envelope = .{ .history_id = history_id, .k = k, .entries = entries[0..specs.len] };
    const bytes = try allocator.alloc(u8, format.encodedLen(value));
    format.encode(value, bytes);
    return bytes;
}

/// Envelope k of the main-only history: a delta of page 1.
fn mainDelta(k: u64) ![]u8 {
    return envelope(testing.allocator, history, k, &.{.{ .cumulative = 4 + k }});
}

fn receiveMain(sidecar: *sidecar_module.Sidecar, k: u64) !bool {
    const bytes = try mainDelta(k);
    defer testing.allocator.free(bytes);
    return sidecar.receive(bytes);
}

const TestDir = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.fs.max_path_bytes]u8 = undefined,
    main: [:0]u8 = undefined,

    fn init(self: *TestDir) !void {
        self.tmp = testing.tmpDir(.{});
        self.main = try testingDbPath(&self.buffer, self.tmp.sub_path[0..], "standby.zova");
    }

    fn path(self: *const TestDir, buffer: []u8, comptime suffix: []const u8, args: anytype) ![:0]u8 {
        return std.fmt.bufPrintSentinel(buffer, "{s}-standby/" ++ suffix, .{self.main} ++ args, 0);
    }

    fn segment(self: *const TestDir, buffer: []u8, first_k: u64) ![:0]u8 {
        return self.path(buffer, "envelopes/{d:0>20}.seg", .{first_k});
    }
};

fn fileExists(path: [:0]const u8) bool {
    return std.c.access(path.ptr, 0) == 0;
}

fn fileLen(path: [:0]const u8) !u64 {
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
    try testing.expect(fd >= 0);
    defer _ = std.c.close(fd);
    const end = std.c.lseek(fd, 0, std.c.SEEK.END);
    try testing.expect(end >= 0);
    return @intCast(end);
}

fn truncateTo(path: [:0]const u8, len: u64) !void {
    try testing.expectEqual(@as(c_int, 0), @import("cwal_sys").truncate(path.ptr, @intCast(len)));
}

fn flipByte(path: [:0]const u8, offset: u64) !void {
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDWR }, @as(c_uint, 0));
    try testing.expect(fd >= 0);
    defer _ = std.c.close(fd);
    var byte: [1]u8 = undefined;
    try testing.expectEqual(@as(isize, 1), std.c.pread(fd, &byte, 1, @intCast(offset)));
    byte[0] ^= 0xff;
    try testing.expectEqual(@as(isize, 1), std.c.pwrite(fd, &byte, 1, @intCast(offset)));
}

var events: [32]sidecar_module.Sidecar.Event = undefined;
var event_count: usize = 0;

fn traceEvent(event: sidecar_module.Sidecar.Event) void {
    events[event_count] = event;
    event_count += 1;
}

test "an apply record slot round-trips; a torn newer slot falls back to the older one" {
    if (!cwal_set.available) return error.SkipZigTest;
    const value = initialRecord(9, true);
    var file: [sidecar_module.record_file_len]u8 = @splat(0);
    sidecar_module.encodeRecordSlot(&value, 4, file[0..sidecar_module.record_slot_len]);
    var newer = value;
    newer.k = 10;
    sidecar_module.encodeRecordSlot(&newer, 5, file[sidecar_module.record_slot_len..]);
    const found = try sidecar_module.decodeRecordFile(&file);
    try testing.expectEqual(@as(u1, 1), found.index);
    try testing.expectEqual(@as(u64, 5), found.decoded.seq);
    try testing.expectEqualDeep(newer, found.decoded.record);

    // A torn write of the newer slot.
    @memset(file[sidecar_module.record_slot_len + 100 ..], 0);
    const older = try sidecar_module.decodeRecordFile(&file);
    try testing.expectEqual(@as(u1, 0), older.index);
    try testing.expectEqualDeep(value, older.decoded.record);
}

test "an apply record fails closed with no valid slot, and refuses another version" {
    if (!cwal_set.available) return error.SkipZigTest;
    var file: [sidecar_module.record_file_len]u8 = @splat(0);
    try testing.expectError(error.ReplicationNeedsBootstrap, sidecar_module.decodeRecordFile(&file));

    // A CRC-valid slot that breaks a field rule: cut_generation past k.
    var value = initialRecord(3, false);
    sidecar_module.encodeRecordSlot(&value, 1, file[0..sidecar_module.record_slot_len]);
    std.mem.writeInt(u64, file[48..56], 4, .little);
    const crc = std.hash.crc.@"CRC-32/ISCSI".hash(file[0..sidecar_module.record_crc_offset]);
    std.mem.writeInt(u32, file[sidecar_module.record_crc_offset..][0..4], crc, .little);
    try testing.expectError(error.ReplicationNeedsBootstrap, sidecar_module.decodeRecordFile(&file));

    value = initialRecord(3, false);
    sidecar_module.encodeRecordSlot(&value, 1, file[0..sidecar_module.record_slot_len]);
    std.mem.writeInt(u32, file[8..12], sidecar_module.record_version + 1, .little);
    try testing.expectError(error.UnsupportedZovaVersion, sidecar_module.decodeRecordFile(&file));
}

test "a missing sidecar needs bootstrap, creation never reuses one, and one handle holds the standby" {
    if (!cwal_set.available) return error.SkipZigTest;
    var dir: TestDir = .{ .tmp = undefined };
    try dir.init();
    defer dir.tmp.cleanup();
    try testing.expect(!sidecar_module.exists(dir.main));
    try testing.expectError(error.ReplicationNeedsBootstrap, sidecar_module.Sidecar.open(testing.allocator, dir.main));
    try testing.expectError(error.ReplicationNeedsBootstrap, sidecar_module.readRecord(dir.main));

    const initial = initialRecord(5, true);
    try sidecar_module.Sidecar.create(dir.main, &initial);
    try testing.expect(sidecar_module.exists(dir.main));
    // #302: an existing sidecar directory is never reused.
    try testing.expectError(error.DestinationExists, sidecar_module.Sidecar.create(dir.main, &initial));

    var sidecar = try sidecar_module.Sidecar.open(testing.allocator, dir.main);
    defer sidecar.close();
    try testing.expectEqualDeep(initial, sidecar.record);
    try testing.expectEqualDeep(sidecar_module.Position{ .history_id = history, .k = 5 }, sidecar.received());
    try testing.expectError(error.Busy, sidecar_module.Sidecar.open(testing.allocator, dir.main));
    // Readers read the record without the lock.
    try testing.expectEqualDeep(initial, try sidecar_module.readRecord(dir.main));
}

test "receive stores envelopes in order: a repeat changes nothing, a gap or another history is refused" {
    if (!cwal_set.available) return error.SkipZigTest;
    var dir: TestDir = .{ .tmp = undefined };
    try dir.init();
    defer dir.tmp.cleanup();
    const initial = initialRecord(0, false);
    try sidecar_module.Sidecar.create(dir.main, &initial);
    {
        var sidecar = try sidecar_module.Sidecar.open(testing.allocator, dir.main);
        defer sidecar.close();
        sidecar.trace = traceEvent;
        event_count = 0;
        try testing.expect(try receiveMain(&sidecar, 1));
        try testing.expectEqualSlices(sidecar_module.Sidecar.Event, &.{ .segment_created, .segment_dir_synced, .envelope_written, .envelope_synced }, events[0..event_count]);
        event_count = 0;
        try testing.expect(try receiveMain(&sidecar, 2));
        try testing.expectEqualSlices(sidecar_module.Sidecar.Event, &.{ .envelope_written, .envelope_synced }, events[0..event_count]);
        try testing.expect(!try receiveMain(&sidecar, 1));
        try testing.expect(!try receiveMain(&sidecar, 2));
        try testing.expectError(error.ReplicationEnvelopeOutOfOrder, receiveMain(&sidecar, 4));
        const foreign = try envelope(testing.allocator, other_history, 3, &.{.{ .cumulative = 7 }});
        defer testing.allocator.free(foreign);
        try testing.expectError(error.ReplicationHistoryMismatch, sidecar.receive(foreign));
        try testing.expectError(error.ReplicationFormatCorrupt, sidecar.receive("not an envelope at all"));
        try testing.expectEqual(@as(u64, 2), sidecar.received().k);
        try testing.expect(!sidecar.poisoned);
    }
    // Received survives a reopen, and the store reads back in order.
    var sidecar = try sidecar_module.Sidecar.open(testing.allocator, dir.main);
    defer sidecar.close();
    try testing.expectEqual(@as(u64, 2), sidecar.received().k);
    try testing.expect(try receiveMain(&sidecar, 3));
    var cursor = sidecar.envelopes(0);
    defer cursor.deinit();
    for (1..4) |k| {
        const view = (try cursor.next()).?;
        try testing.expectEqual(@as(u64, k), view.k);
    }
    try testing.expect(try cursor.next() == null);
}

test "receive refuses an envelope that does not continue the received cut" {
    if (!cwal_set.available) return error.SkipZigTest;
    var dir: TestDir = .{ .tmp = undefined };
    try dir.init();
    defer dir.tmp.cleanup();
    const initial = initialRecord(0, true);
    try sidecar_module.Sidecar.create(dir.main, &initial);
    var sidecar = try sidecar_module.Sidecar.open(testing.allocator, dir.main);
    defer sidecar.close();
    const a = testing.allocator;
    const cases = [_][]const EntrySpec{
        // A delta for a slot the cut does not have.
        &.{ .{ .cumulative = 5 }, .{ .slot = 4, .incarnation = 9, .db_pages = 1, .cumulative = 1 } },
        // A delta of another incarnation.
        &.{ .{ .cumulative = 5 }, .{ .slot = 3, .incarnation = 8, .db_pages = 2, .cumulative = 3 } },
        // A page size change.
        &.{.{ .cumulative = 5, .page_size = 1024 }},
        // A cumulative count that goes back.
        &.{.{ .cumulative = 3 }},
        // A bootstrap of the incarnation the slot already holds.
        &.{ .{ .cumulative = 5 }, .{ .slot = 3, .kind = .bootstrap, .incarnation = 7, .db_pages = 2, .cumulative = 3, .pages = &.{ 1, 2 } } },
    };
    for (cases) |specs| {
        const bytes = try envelope(a, history, 1, specs);
        defer a.free(bytes);
        try testing.expectError(error.ReplicationFormatCorrupt, sidecar.receive(bytes));
    }
    try testing.expectEqual(@as(u64, 0), sidecar.received().k);

    // Unbinding slot 3 and binding slot 4, and a new incarnation in slot 3.
    const unbind = try envelope(a, history, 1, &.{ .{ .cumulative = 5 }, .{ .slot = 4, .kind = .bootstrap, .incarnation = 9, .db_pages = 2, .cumulative = 1, .pages = &.{ 1, 2 } } });
    defer a.free(unbind);
    try testing.expect(try sidecar.receive(unbind));
    const reuse = try envelope(a, history, 2, &.{ .{ .cumulative = 6 }, .{ .slot = 3, .kind = .bootstrap, .incarnation = 10, .db_pages = 1, .cumulative = 1 }, .{ .slot = 4, .incarnation = 9, .db_pages = 2, .cumulative = 1, .pages = &.{} } });
    defer a.free(reuse);
    try testing.expect(try sidecar.receive(reuse));
    try testing.expectEqual(@as(u32, 3), sidecar.received_cut.len);
    try testing.expectEqual(@as(u64, 10), sidecar.received_cut.find(3).?.incarnation);
}

test "segments rotate at the limit, and a durable apply record deletes the segments it covers" {
    if (!cwal_set.available) return error.SkipZigTest;
    var dir: TestDir = .{ .tmp = undefined };
    try dir.init();
    defer dir.tmp.cleanup();
    const initial = initialRecord(0, false);
    try sidecar_module.Sidecar.create(dir.main, &initial);
    var sidecar = try sidecar_module.Sidecar.open(testing.allocator, dir.main);
    defer sidecar.close();
    // Two envelopes per segment.
    const one = try mainDelta(1);
    sidecar.segment_limit = format.segment_header_len + 2 * one.len;
    testing.allocator.free(one);
    for (1..7) |k| try testing.expect(try receiveMain(&sidecar, k));
    try testing.expectEqual(@as(usize, 3), sidecar.segments.items.len);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    for ([_]u64{ 1, 3, 5 }) |first_k| try testing.expect(fileExists(try dir.segment(&buffer, first_k)));

    var applied = initialRecord(4, false);
    applied.cut_generation = 0;
    sidecar.trace = traceEvent;
    event_count = 0;
    try sidecar.writeRecord(&applied);
    try testing.expectEqualSlices(sidecar_module.Sidecar.Event, &.{ .record_written, .record_synced, .segment_deleted, .segment_deleted }, events[0..event_count]);
    try testing.expect(!fileExists(try dir.segment(&buffer, 1)));
    try testing.expect(!fileExists(try dir.segment(&buffer, 3)));
    try testing.expectEqual(@as(u64, 4), (try sidecar_module.readRecord(dir.main)).k);

    // Redo reads what the record does not cover.
    var cursor = sidecar.envelopes(4);
    defer cursor.deinit();
    try testing.expectEqual(@as(u64, 5), (try cursor.next()).?.k);
    try testing.expectEqual(@as(u64, 6), (try cursor.next()).?.k);
    try testing.expect(try cursor.next() == null);
    // The last segment stays, even once covered, and takes the next envelope.
    applied.k = 6;
    try sidecar.writeRecord(&applied);
    try testing.expectEqual(@as(usize, 1), sidecar.segments.items.len);
    try testing.expect(try receiveMain(&sidecar, 7));
}

test "a torn append at the end is truncated at open; it was never acknowledged" {
    if (!cwal_set.available) return error.SkipZigTest;
    var dir: TestDir = .{ .tmp = undefined };
    try dir.init();
    defer dir.tmp.cleanup();
    const initial = initialRecord(0, false);
    try sidecar_module.Sidecar.create(dir.main, &initial);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const segment = try dir.segment(&buffer, 1);
    var full_len: u64 = 0;
    {
        var sidecar = try sidecar_module.Sidecar.open(testing.allocator, dir.main);
        defer sidecar.close();
        try testing.expect(try receiveMain(&sidecar, 1));
        full_len = try fileLen(segment);
        try testing.expect(try receiveMain(&sidecar, 2));
    }
    try truncateTo(segment, full_len + 100);
    {
        var sidecar = try sidecar_module.Sidecar.open(testing.allocator, dir.main);
        defer sidecar.close();
        try testing.expectEqual(@as(u64, 1), sidecar.received().k);
        try testing.expectEqual(full_len, try fileLen(segment));
        try testing.expect(try receiveMain(&sidecar, 2));
    }
    var sidecar = try sidecar_module.Sidecar.open(testing.allocator, dir.main);
    defer sidecar.close();
    try testing.expectEqual(@as(u64, 2), sidecar.received().k);
}

test "a failed write poisons the handle; reopening recovers each crash point of receive and record" {
    if (!cwal_set.available) return error.SkipZigTest;
    const Case = struct { event: sidecar_module.Sidecar.Event, received: u64, record_k: u64 };
    const cases = [_]Case{
        // The new segment holds no envelope: deleted at open.
        .{ .event = .segment_created, .received = 0, .record_k = 0 },
        .{ .event = .segment_dir_synced, .received = 0, .record_k = 0 },
        // Written in full but not reported: stored, which is allowed.
        .{ .event = .envelope_written, .received = 1, .record_k = 0 },
        .{ .event = .envelope_synced, .received = 1, .record_k = 0 },
    };
    for (cases) |case| {
        var dir: TestDir = .{ .tmp = undefined };
        try dir.init();
        defer dir.tmp.cleanup();
        const initial = initialRecord(0, false);
        try sidecar_module.Sidecar.create(dir.main, &initial);
        {
            var sidecar = try sidecar_module.Sidecar.open(testing.allocator, dir.main);
            defer sidecar.close();
            sidecar.fail_after = case.event;
            try testing.expectError(error.Io, receiveMain(&sidecar, 1));
            try testing.expect(sidecar.poisoned);
            sidecar.fail_after = null;
            try testing.expectError(error.Io, receiveMain(&sidecar, 1));
        }
        var sidecar = try sidecar_module.Sidecar.open(testing.allocator, dir.main);
        defer sidecar.close();
        try testing.expectEqual(case.received, sidecar.received().k);
        try testing.expectEqual(case.record_k, sidecar.record.k);
        try testing.expect(try receiveMain(&sidecar, case.received + 1));
    }

    // The record is durable, the covered segments are not deleted yet.
    var dir: TestDir = .{ .tmp = undefined };
    try dir.init();
    defer dir.tmp.cleanup();
    const initial = initialRecord(0, false);
    try sidecar_module.Sidecar.create(dir.main, &initial);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    {
        var sidecar = try sidecar_module.Sidecar.open(testing.allocator, dir.main);
        defer sidecar.close();
        sidecar.segment_limit = 1;
        for (1..4) |k| try testing.expect(try receiveMain(&sidecar, k));
        var applied = initialRecord(2, false);
        applied.cut_generation = 0;
        sidecar.fail_after = .record_synced;
        try testing.expectError(error.Io, sidecar.writeRecord(&applied));
    }
    try testing.expect(fileExists(try dir.segment(&buffer, 1)));
    var sidecar = try sidecar_module.Sidecar.open(testing.allocator, dir.main);
    defer sidecar.close();
    try testing.expectEqual(@as(u64, 2), sidecar.record.k);
    try testing.expectEqual(@as(u64, 3), sidecar.received().k);
    try testing.expect(!fileExists(try dir.segment(&buffer, 1)));
    try testing.expect(!fileExists(try dir.segment(&buffer, 2)));
    try testing.expect(fileExists(try dir.segment(&buffer, 3)));
}

test "damage other than a torn tail, or a gap after the record, needs bootstrap" {
    if (!cwal_set.available) return error.SkipZigTest;
    const Damage = enum { middle_envelope, segment_header, gap, record };
    for (std.enums.values(Damage)) |damage| {
        var dir: TestDir = .{ .tmp = undefined };
        try dir.init();
        defer dir.tmp.cleanup();
        const initial = initialRecord(0, false);
        try sidecar_module.Sidecar.create(dir.main, &initial);
        {
            var sidecar = try sidecar_module.Sidecar.open(testing.allocator, dir.main);
            defer sidecar.close();
            sidecar.segment_limit = 1;
            for (1..4) |k| try testing.expect(try receiveMain(&sidecar, k));
        }
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        switch (damage) {
            // Envelope 2's segment is not the last: not a torn append.
            .middle_envelope => try flipByte(try dir.segment(&buffer, 2), format.segment_header_len + 60),
            .segment_header => try flipByte(try dir.segment(&buffer, 2), 30),
            .gap => try testing.expectEqual(@as(c_int, 0), std.c.unlink((try dir.segment(&buffer, 2)).ptr)),
            .record => {
                const path = try dir.path(&buffer, "apply", .{});
                try flipByte(path, 20);
            },
        }
        try testing.expectError(error.ReplicationNeedsBootstrap, sidecar_module.Sidecar.open(testing.allocator, dir.main));
    }
}
