//! The standby sidecar (src/replication_sidecar.zig, #363): the apply record's
//! slots, the envelope store's receive rules, write order and recovery, and
//! the fail-closed cases.

const std = @import("std");
const testing = std.testing;
const cwal_set = @import("database/cwal_set.zig");
const cwal = @import("cwal/cwal.zig");
const os = cwal.os;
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
    return os.exists(path);
}

fn fileLen(path: [:0]const u8) !u64 {
    const fd = os.open(path, .{}) catch -1;
    try testing.expect(fd >= 0);
    defer os.close(fd);
    const end = os.fileSize(fd) orelse -1;
    try testing.expect(end >= 0);
    return @intCast(end);
}

fn truncateTo(path: [:0]const u8, len: u64) !void {
    const fd = try os.open(path, .{ .access = .read_write });
    defer os.close(fd);
    try os.truncate(fd, len);
}

fn flipByte(path: [:0]const u8, offset: u64) !void {
    const fd = os.open(path, .{ .access = .read_write }) catch -1;
    try testing.expect(fd >= 0);
    defer os.close(fd);
    var byte: [1]u8 = undefined;
    try testing.expectEqual(@as(isize, 1), os.pread(fd, &byte, 1, offset));
    byte[0] ^= 0xff;
    try testing.expectEqual(@as(isize, 1), os.pwrite(fd, &byte, 1, offset));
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
            .gap => try os.unlink(try dir.segment(&buffer, 2)),
            .record => {
                const path = try dir.path(&buffer, "apply", .{});
                try flipByte(path, 20);
            },
        }
        try testing.expectError(error.ReplicationNeedsBootstrap, sidecar_module.Sidecar.open(testing.allocator, dir.main));
    }
}

fn readWhole(path: [:0]const u8) ![]u8 {
    const bytes = try testing.allocator.alloc(u8, @intCast(try fileLen(path)));
    errdefer testing.allocator.free(bytes);
    const fd = try os.open(path, .{});
    defer os.close(fd);
    try sidecar_module.readExact(fd, bytes, 0);
    return bytes;
}

fn writeWhole(path: [:0]const u8, bytes: []const u8) !void {
    try truncateTo(path, bytes.len);
    const fd = try os.open(path, .{ .access = .read_write });
    defer os.close(fd);
    try sidecar_module.writeAll(fd, bytes, 0);
}

/// Envelope k of the main-only history with 1 to 4 pages, so that envelopes
/// have different lengths.
fn variedDelta(k: u64) ![]u8 {
    return envelope(testing.allocator, history, k, &.{.{ .cumulative = 4 + k, .pages = ([_]u32{ 1, 2, 3, 4 })[0 .. 1 + k * 7 % 4] }});
}

/// What the standby reads to apply one envelope of `len` bytes: the
/// segment's header, the envelope's length, the envelope.
fn readCost(len: usize) u64 {
    return format.segment_header_len + format.declared_len_end + len;
}

/// A standby's envelope store under a sequence of steps, and what each read
/// must return and cost (#946).
const ReadModel = struct {
    dir: TestDir,
    sidecar: sidecar_module.Sidecar,
    received: u64 = 0,
    applied: u64 = 0,
    limit: u64,
    is_open: bool = false,

    fn init(model: *ReadModel, limit: u64) !void {
        model.* = .{ .dir = .{ .tmp = undefined }, .sidecar = undefined, .limit = limit };
        try model.dir.init();
        errdefer model.dir.tmp.cleanup();
        const initial = initialRecord(0, false);
        try sidecar_module.Sidecar.create(model.dir.main, &initial);
        try model.open();
    }

    fn deinit(model: *ReadModel) void {
        if (model.is_open) model.sidecar.close();
        model.dir.tmp.cleanup();
    }

    fn open(model: *ReadModel) !void {
        model.sidecar = try sidecar_module.Sidecar.open(testing.allocator, model.dir.main);
        model.sidecar.segment_limit = model.limit;
        model.is_open = true;
    }

    fn reopen(model: *ReadModel) !void {
        model.sidecar.close();
        model.is_open = false;
        try model.open();
        try testing.expectEqual(model.received, model.sidecar.received().k);
        try testing.expectEqual(model.applied, model.sidecar.record.k);
    }

    fn receive(model: *ReadModel) !void {
        const bytes = try variedDelta(model.received + 1);
        defer testing.allocator.free(bytes);
        try testing.expect(try model.sidecar.receive(bytes));
        model.received += 1;
    }

    /// Read up to `max` envelopes after the applied one as an apply does, the
    /// record after each. With `failed` the last one's apply fails.
    fn apply(model: *ReadModel, max: usize, failed: bool) !void {
        var cursor = model.sidecar.envelopes(model.applied);
        defer cursor.deinit();
        for (0..max) |i| {
            const before = sidecar_module.test_store_reads;
            const view = (try cursor.next()) orelse {
                try testing.expectEqual(model.received, model.applied);
                return;
            };
            const want = try variedDelta(model.applied + 1);
            defer testing.allocator.free(want);
            try testing.expectEqualSlices(u8, want, view.bytes);
            if (cwal.hooks) {
                try testing.expectEqual(readCost(want.len), sidecar_module.test_store_reads.bytes - before.bytes);
                try testing.expectEqual(before.passed, sidecar_module.test_store_reads.passed);
            }
            if (failed and i == max - 1) return;
            model.applied += 1;
            var record = initialRecord(model.applied, false);
            record.cut_generation = 0;
            try model.sidecar.writeRecord(&record);
        }
    }

    /// An append that a crash cut short, found by the next open.
    fn tornAppend(model: *ReadModel) !void {
        if (model.sidecar.segments.items.len == 0) return;
        const tail = model.sidecar.segments.items[model.sidecar.segments.items.len - 1];
        const bytes = try variedDelta(model.received + 1);
        defer testing.allocator.free(bytes);
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const fd = try os.open(try model.dir.segment(&buffer, tail.first_k), .{ .access = .read_write });
        {
            defer os.close(fd);
            try sidecar_module.writeAll(fd, bytes[0 .. bytes.len - 1], tail.len);
        }
        try model.reopen();
    }
};

/// Steps in a random order, over segments of one, few or many envelopes.
fn randomReads(seed: u64, step: *usize) !void {
    var random_state: std.Random.DefaultPrng = .init(seed);
    const random = random_state.random();
    var model: ReadModel = undefined;
    // An envelope has 624 to 2172 bytes.
    try model.init(([_]u64{ 1, 3000, 9000, 1 << 20 })[seed % 4]);
    defer model.deinit();
    while (step.* < 150) : (step.* += 1) switch (random.uintLessThan(u8, 16)) {
        0...6 => try model.receive(),
        7...10 => try model.apply(1, false),
        11 => try model.apply(random.intRangeAtMost(usize, 1, 5), true),
        12 => try model.apply(random.intRangeAtMost(usize, 2, 9), false),
        13 => try model.apply(1, true),
        14 => try model.reopen(),
        else => try model.tornAppend(),
    };
}

test "#946 an apply reads the envelopes it applies and no others, in any order of receives, applies, failures and opens" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (0..24) |seed| {
        var step: usize = 0;
        errdefer std.debug.print("#946 seed {d}, step {d}\n", .{ seed, step });
        try randomReads(seed, &step);
    }
}

test "#946 each wrong place for the next envelope is found" {
    if (!cwal_set.available or !cwal.hooks) return error.SkipZigTest;
    defer cwal.fault.mutate = "";
    for ([_][]const u8{ "apply-place-kept", "apply-place-past", "apply-place-other-segment", "apply-place-not-loaded" }) |name| {
        cwal.fault.mutate = name;
        for (0..24) |seed| {
            var step: usize = 0;
            randomReads(seed, &step) catch break;
        } else {
            std.debug.print("{s}: not found\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
}

test "#946 an envelope changed behind the standby's back needs bootstrap, and is not handed out" {
    if (!cwal_set.available) return error.SkipZigTest;
    const Change = enum { page, length, longer, magic, k, other_history, cut_short, header_history, header_first_k };
    // Three envelopes; the second is the next to apply, or the last is.
    for (std.enums.values(Change)) |change| for ([_]u64{ 2, 3 }) |next| {
        var dir: TestDir = .{ .tmp = undefined };
        try dir.init();
        defer dir.tmp.cleanup();
        const initial = initialRecord(0, false);
        try sidecar_module.Sidecar.create(dir.main, &initial);
        var sidecar = try sidecar_module.Sidecar.open(testing.allocator, dir.main);
        defer sidecar.close();
        for (1..4) |k| try testing.expect(try receiveMain(&sidecar, k));
        const one = try mainDelta(1);
        defer testing.allocator.free(one);
        {
            var cursor = sidecar.envelopes(0);
            defer cursor.deinit();
            for (1..next) |k| try testing.expectEqual(k, (try cursor.next()).?.k);
        }
        const at = format.segment_header_len + (next - 1) * one.len;
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const segment = try dir.segment(&buffer, 1);
        const stored = try readWhole(segment);
        defer testing.allocator.free(stored);
        switch (change) {
            .page => try flipByte(segment, at + one.len - 20),
            .length => try flipByte(segment, at + 8),
            .longer => try flipByte(segment, at + 15),
            .magic => try flipByte(segment, at),
            // Valid envelopes of the same length in its place.
            .k, .other_history => {
                const other = try envelope(testing.allocator, if (change == .k) history else other_history, if (change == .k) 7 else next, &.{.{ .cumulative = 4 + next }});
                defer testing.allocator.free(other);
                try testing.expectEqual(one.len, other.len);
                const fd = try os.open(segment, .{ .access = .read_write });
                defer os.close(fd);
                try sidecar_module.writeAll(fd, other, at);
            },
            .cut_short => try truncateTo(segment, at + one.len - 1),
            .header_history, .header_first_k => {
                const fd = try os.open(segment, .{ .access = .read_write });
                defer os.close(fd);
                var header: [format.segment_header_len]u8 = undefined;
                (format.SegmentHeader{ .role = .standby, .history_id = if (change == .header_history) other_history else history, .first_k = if (change == .header_first_k) 2 else 1 }).encode(&header);
                try sidecar_module.writeAll(fd, &header, 0);
            },
        }
        // Also when it is tried again, by this cursor or another one.
        for (0..2) |_| {
            var cursor = sidecar.envelopes(next - 1);
            defer cursor.deinit();
            for (0..2) |_| try testing.expectError(error.ReplicationNeedsBootstrap, cursor.next());
        }
        // With the file as it was, each envelope is there again.
        const changed = try readWhole(segment);
        defer testing.allocator.free(changed);
        try writeWhole(segment, stored);
        {
            var cursor = sidecar.envelopes(next - 1);
            defer cursor.deinit();
            for (next..4) |k| try testing.expectEqual(k, (try cursor.next()).?.k);
            try testing.expect(try cursor.next() == null);
        }
        try writeWhole(segment, changed);
        // The next open refuses it too, or where no envelope can be found
        // after it, takes it for a torn append.
        sidecar.close();
        if (sidecar_module.Sidecar.open(testing.allocator, dir.main)) |opened| {
            sidecar = opened;
            try testing.expect(next == 3 or change == .length or change == .longer or change == .cut_short);
            try testing.expectEqual(next - 1, sidecar.received().k);
        } else |err| {
            try testing.expectEqual(error.ReplicationNeedsBootstrap, err);
            // `defer` closes it.
            try os.unlink(segment);
            sidecar = try sidecar_module.Sidecar.open(testing.allocator, dir.main);
        }
    };
}
