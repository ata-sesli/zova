//! Tests of the replication envelope and segment format against
//! docs/replication-format.md.

const std = @import("std");
const format = @import("replication_format.zig");

const testing = std.testing;

const history: format.HistoryId = .{ 0x10, 0x32, 0x54, 0x76, 0x98, 0xba, 0xdc, 0xfe, 1, 2, 3, 4, 5, 6, 7, 8 };

fn page(comptime size: usize, fill: u8) [size]u8 {
    @setEvalBranchQuota(10_000);
    var bytes: [size]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = fill +% @as(u8, @truncate(i));
    return bytes;
}

const p1 = page(512, 1);
const p2 = page(512, 2);
const p3 = page(512, 3);
const q1 = page(1024, 7);
const q4 = page(1024, 9);

/// Main as a delta with a truncation and two pages, slot 3 bootstrapped.
fn sampleEnvelope(k: u64) format.Envelope {
    const Static = struct {
        const main_pages = [_]format.Page{ .{ .pgno = 1, .image = &p1 }, .{ .pgno = 3, .image = &p3 } };
        const store_pages = [_]format.Page{ .{ .pgno = 1, .image = &p2 } };
        const tail_pages = [_]format.Page{ .{ .pgno = 1, .image = &q1 }, .{ .pgno = 4, .image = &q4 } };
        const entries = [_]format.Entry{
            .{ .slot = 0, .kind = .delta, .page_size = 512, .db_pages = 3, .incarnation = 1, .generation = 4, .frame = 17, .cumulative = 120, .pages = &main_pages },
            .{ .slot = 3, .kind = .bootstrap, .page_size = 512, .db_pages = 1, .incarnation = 9, .generation = 1, .frame = 0, .cumulative = 0, .pages = &store_pages },
            .{ .slot = 30, .kind = .delta, .page_size = 1024, .db_pages = 6, .incarnation = 2, .generation = 7, .frame = 3, .cumulative = 55, .pages = &tail_pages },
        };
    };
    return .{ .history_id = history, .k = k, .entries = &Static.entries };
}

fn encodeAlloc(envelope: format.Envelope) ![]u8 {
    const bytes = try testing.allocator.alloc(u8, format.encodedLen(envelope));
    format.encode(envelope, bytes);
    return bytes;
}

/// Recompute the trailing crc after a test edits the bytes, so the check
/// under test is the one that fails.
fn reseal(bytes: []u8) void {
    const crc = std.hash.crc.@"CRC-32/ISCSI".hash(bytes[0 .. bytes.len - 4]);
    std.mem.writeInt(u32, bytes[bytes.len - 4 ..][0..4], crc, .little);
}

test "crc32c is CRC-32C (Castagnoli)" {
    try testing.expectEqual(@as(u32, 0xE3069283), std.hash.crc.@"CRC-32/ISCSI".hash("123456789"));
}

test "an envelope round-trips through encode and decode" {
    const envelope = sampleEnvelope(5);
    const bytes = try encodeAlloc(envelope);
    defer testing.allocator.free(bytes);

    try testing.expectEqual(@as(usize, 48 + 56 + 2 * 516 + 56 + 516 + 56 + 2 * 1028 + 4), bytes.len);
    try testing.expectEqualStrings("ZENV", bytes[0..4]);
    try testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, bytes[4..8], .little));

    const view = try format.decode(bytes);
    try testing.expectEqualSlices(u8, &history, &view.history_id);
    try testing.expectEqual(@as(u64, 5), view.k);
    try testing.expectEqual(@as(u32, 3), view.entry_count);

    var entries = view.entries();
    for (envelope.entries) |want| {
        const got = entries.next().?;
        try testing.expectEqual(want.slot, got.slot);
        try testing.expectEqual(want.kind, got.kind);
        try testing.expectEqual(want.page_size, got.page_size);
        try testing.expectEqual(want.db_pages, got.db_pages);
        try testing.expectEqual(want.incarnation, got.incarnation);
        try testing.expectEqual(want.generation, got.generation);
        try testing.expectEqual(want.frame, got.frame);
        try testing.expectEqual(want.cumulative, got.cumulative);
        try testing.expectEqual(@as(u32, @intCast(want.pages.len)), got.page_count);
        var pages = got.pages();
        for (want.pages) |want_page| {
            const got_page = pages.next().?;
            try testing.expectEqual(want_page.pgno, got_page.pgno);
            try testing.expectEqualSlices(u8, want_page.image, got_page.image);
        }
        try testing.expect(pages.next() == null);
    }
    try testing.expect(entries.next() == null);

    // Re-encoding the decoded view gives the same bytes.
    var copy_entries: [3]format.Entry = undefined;
    var copy_pages: [8]format.Page = undefined;
    var used: usize = 0;
    var it = view.entries();
    var i: usize = 0;
    while (it.next()) |entry| : (i += 1) {
        const start = used;
        var pages = entry.pages();
        while (pages.next()) |p| : (used += 1) copy_pages[used] = p;
        copy_entries[i] = .{ .slot = entry.slot, .kind = entry.kind, .page_size = entry.page_size, .db_pages = entry.db_pages, .incarnation = entry.incarnation, .generation = entry.generation, .frame = entry.frame, .cumulative = entry.cumulative, .pages = copy_pages[start..used] };
    }
    const again = try encodeAlloc(.{ .history_id = view.history_id, .k = view.k, .entries = &copy_entries });
    defer testing.allocator.free(again);
    try testing.expectEqualSlices(u8, bytes, again);
}

test "a delta entry without page records round-trips" {
    const entries = [_]format.Entry{.{ .slot = 0, .kind = .delta, .page_size = 65536, .db_pages = 0, .incarnation = 1, .generation = 1, .frame = 0, .cumulative = 0, .pages = &.{} }};
    const bytes = try encodeAlloc(.{ .history_id = history, .k = 1, .entries = &entries });
    defer testing.allocator.free(bytes);
    try testing.expectEqual(@as(usize, format.envelope_header_len + format.entry_header_len + 4), bytes.len);
    const view = try format.decode(bytes);
    var it = view.entries();
    try testing.expectEqual(@as(u32, 0), it.next().?.page_count);
}

test "an envelope of another format version is refused before anything else is read" {
    const bytes = try encodeAlloc(sampleEnvelope(5));
    defer testing.allocator.free(bytes);
    for ([_]u32{ 0, 2, 0xFFFFFFFF }) |version| {
        std.mem.writeInt(u32, bytes[4..8], version, .little);
        // Version 2 may have any length and checksum: those are not read.
        try testing.expectError(error.UnsupportedZovaVersion, format.decode(bytes));
        try testing.expectError(error.UnsupportedZovaVersion, format.decode(bytes[0..8]));
    }
}

test "a segment header of another format version is refused" {
    var header: [format.segment_header_len]u8 = undefined;
    (format.SegmentHeader{ .role = .standby, .history_id = history, .first_k = 9 }).encode(&header);
    const decoded = try format.SegmentHeader.decode(&header);
    try testing.expectEqual(format.SegmentRole.standby, decoded.role);
    try testing.expectEqualSlices(u8, &history, &decoded.history_id);
    try testing.expectEqual(@as(u64, 9), decoded.first_k);

    std.mem.writeInt(u32, header[8..12], 2, .little);
    try testing.expectError(error.UnsupportedZovaVersion, format.SegmentHeader.decode(&header));
    try testing.expectError(error.UnsupportedZovaVersion, format.SegmentHeader.decode(header[0..12]));
}

test "segment header checks: magic, length, crc, role, reserved, first k" {
    var good: [format.segment_header_len]u8 = undefined;
    (format.SegmentHeader{ .role = .source, .history_id = history, .first_k = 1 }).encode(&good);
    try testing.expectError(error.ReplicationFormatCorrupt, format.SegmentHeader.decode(good[0..63]));

    const Edit = struct { off: usize, value: u8 };
    for ([_]Edit{
        .{ .off = 0, .value = 'X' }, // magic
        .{ .off = 12, .value = 65 }, // header_length
        .{ .off = 16, .value = 3 }, // role
        .{ .off = 20, .value = 1 }, // reserved
        .{ .off = 50, .value = 1 }, // reserved
        .{ .off = 30, .value = 0xAA }, // history id: only the crc catches it
    }) |edit| {
        var bytes = good;
        bytes[edit.off] = edit.value;
        if (edit.off != 30 and edit.off != 0) std.mem.writeInt(u32, bytes[60..64], std.hash.crc.@"CRC-32/ISCSI".hash(bytes[0..60]), .little);
        try testing.expectError(error.ReplicationFormatCorrupt, format.SegmentHeader.decode(&bytes));
    }
    var zero_k = good;
    std.mem.writeInt(u64, zero_k[40..48], 0, .little);
    std.mem.writeInt(u32, zero_k[60..64], std.hash.crc.@"CRC-32/ISCSI".hash(zero_k[0..60]), .little);
    try testing.expectError(error.ReplicationFormatCorrupt, format.SegmentHeader.decode(&zero_k));
}

test "envelope checks refuse each malformed field" {
    const good = try encodeAlloc(sampleEnvelope(5));
    defer testing.allocator.free(good);
    const bytes = try testing.allocator.dupe(u8, good);
    defer testing.allocator.free(bytes);

    // Field edits, resealed so the field check is what fails. Offsets: the
    // first entry starts at 48, its first page record at 104, the second
    // entry at 48 + 56 + 2 * 516 = 1136.
    const Edit = struct { off: usize, size: u8, value: u64 };
    const e2 = 48 + 56 + 2 * 516;
    for ([_]Edit{
        .{ .off = 32, .size = 8, .value = 0 }, // k = 0
        .{ .off = 40, .size = 4, .value = 0 }, // no entry
        .{ .off = 40, .size = 4, .value = 32 }, // too many entries
        .{ .off = 44, .size = 4, .value = 1 }, // reserved
        .{ .off = 48, .size = 4, .value = 1 }, // first slot is not main
        .{ .off = 52, .size = 4, .value = 0 }, // kind 0
        .{ .off = 52, .size = 4, .value = 3 }, // kind 3
        .{ .off = 56, .size = 4, .value = 513 }, // page size not a power of two
        .{ .off = 56, .size = 4, .value = 256 }, // page size too small
        .{ .off = 60, .size = 4, .value = 2 }, // pgno 3 past db_pages
        .{ .off = 64, .size = 8, .value = 0 }, // incarnation 0
        .{ .off = 84, .size = 4, .value = 1 }, // reserved
        .{ .off = 100, .size = 4, .value = 1 }, // reserved
        .{ .off = 104, .size = 4, .value = 0 }, // pgno 0
        .{ .off = 104 + 516, .size = 4, .value = 1 }, // pgno not ascending
        .{ .off = e2, .size = 4, .value = 0 }, // slot repeats
        .{ .off = e2, .size = 4, .value = 31 }, // slot past 30
        .{ .off = e2 + 12, .size = 4, .value = 2 }, // bootstrap without every page
        .{ .off = 96, .size = 4, .value = 3 }, // page count past the entries' end
    }) |edit| {
        @memcpy(bytes, good);
        switch (edit.size) {
            4 => std.mem.writeInt(u32, bytes[edit.off..][0..4], @intCast(edit.value), .little),
            8 => std.mem.writeInt(u64, bytes[edit.off..][0..8], edit.value, .little),
            else => unreachable,
        }
        reseal(bytes);
        testing.expectError(error.ReplicationFormatCorrupt, format.decode(bytes)) catch |err| {
            std.debug.print("edit at {d} = {d} was accepted\n", .{ edit.off, edit.value });
            return err;
        };
    }

    // Magic, length and crc.
    @memcpy(bytes, good);
    bytes[0] = 'z';
    try testing.expectError(error.ReplicationFormatCorrupt, format.decode(bytes));
    try testing.expectError(error.ReplicationFormatCorrupt, format.decode(good[0..7]));
    try testing.expectError(error.ReplicationFormatCorrupt, format.decode(good[0 .. good.len - 1]));
    @memcpy(bytes, good);
    bytes[200] ^= 1;
    try testing.expectError(error.ReplicationFormatCorrupt, format.decode(bytes));
    @memcpy(bytes, good);
    std.mem.writeInt(u64, bytes[8..16], good.len + 1, .little);
    reseal(bytes);
    try testing.expectError(error.ReplicationFormatCorrupt, format.decode(bytes));
}

test "a segment reader returns envelopes in order, then the end" {
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(testing.allocator);
    var header: [format.segment_header_len]u8 = undefined;
    (format.SegmentHeader{ .role = .source, .history_id = history, .first_k = 5 }).encode(&header);
    try file.appendSlice(testing.allocator, &header);
    for (5..8) |k| {
        const bytes = try encodeAlloc(sampleEnvelope(k));
        defer testing.allocator.free(bytes);
        try file.appendSlice(testing.allocator, bytes);
    }

    var reader = try format.SegmentReader.init(file.items);
    for (5..8) |k| try testing.expectEqual(@as(u64, k), (try reader.next()).envelope.k);
    try testing.expect((try reader.next()) == .end);

    // Every prefix that cuts the last envelope is a torn tail at its start.
    const last_start = file.items.len - format.encodedLen(sampleEnvelope(7));
    for ([_]usize{ 1, 7, 8, 15, 16, 100, format.encodedLen(sampleEnvelope(7)) - 1 }) |keep| {
        var torn = try format.SegmentReader.init(file.items[0 .. last_start + keep]);
        _ = try torn.next();
        _ = try torn.next();
        try testing.expectEqual(format.SegmentReader.Item{ .torn = last_start }, try torn.next());
    }
}

test "a segment reader refuses a wrong k, a foreign history, and a corrupt middle envelope" {
    var header: [format.segment_header_len]u8 = undefined;
    (format.SegmentHeader{ .role = .standby, .history_id = history, .first_k = 1 }).encode(&header);
    const e1 = try encodeAlloc(sampleEnvelope(1));
    defer testing.allocator.free(e1);
    const e2 = try encodeAlloc(sampleEnvelope(2));
    defer testing.allocator.free(e2);
    const e3 = try encodeAlloc(sampleEnvelope(3));
    defer testing.allocator.free(e3);

    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(testing.allocator);

    // k 1 then k 3: the second record has the wrong k, nothing follows it,
    // so it is a tail the owner truncates.
    try file.appendSlice(testing.allocator, &header);
    try file.appendSlice(testing.allocator, e1);
    try file.appendSlice(testing.allocator, e3);
    var gap = try format.SegmentReader.init(file.items);
    _ = try gap.next();
    try testing.expectEqual(format.SegmentReader.Item{ .torn = header.len + e1.len }, try gap.next());

    // A corrupt envelope 2 followed by a valid envelope 3: corruption.
    file.clearRetainingCapacity();
    try file.appendSlice(testing.allocator, &header);
    try file.appendSlice(testing.allocator, e1);
    const bad = try file.addManyAsSlice(testing.allocator, e2.len);
    @memcpy(bad, e2);
    bad[300] ^= 0x40;
    try file.appendSlice(testing.allocator, e3);
    var middle = try format.SegmentReader.init(file.items);
    _ = try middle.next();
    try testing.expectError(error.ReplicationFormatCorrupt, middle.next());

    // An envelope of another history.
    var other = sampleEnvelope(1);
    other.history_id[0] ^= 1;
    const foreign = try encodeAlloc(other);
    defer testing.allocator.free(foreign);
    file.clearRetainingCapacity();
    try file.appendSlice(testing.allocator, &header);
    try file.appendSlice(testing.allocator, foreign);
    var foreign_reader = try format.SegmentReader.init(file.items);
    try testing.expectEqual(format.SegmentReader.Item{ .torn = header.len }, try foreign_reader.next());

    // An envelope of another version inside a segment is refused, not a tail.
    file.clearRetainingCapacity();
    try file.appendSlice(testing.allocator, &header);
    const newer = try file.addManyAsSlice(testing.allocator, e1.len);
    @memcpy(newer, e1);
    std.mem.writeInt(u32, newer[4..8], 2, .little);
    var newer_reader = try format.SegmentReader.init(file.items);
    try testing.expectError(error.UnsupportedZovaVersion, newer_reader.next());
}
