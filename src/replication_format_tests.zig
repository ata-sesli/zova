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
        const store_pages = [_]format.Page{.{ .pgno = 1, .image = &p2 }};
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
        .{ .off = 44, .size = 4, .value = 1 }, // a record past the end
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

// Records (#409).

const xid_resolved: format.Xid = .{ 0x01, 0xaa, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x01 };
const xid_prepared: format.Xid = .{ 0x05, 0xbb, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14 };
const xid_aborted: format.Xid = .{ 0x09, 0xcc, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff };

const r1 = page(512, 21);
const r4 = page(512, 24);
const s2 = page(1024, 32);

/// A cut whose only change is its records: three members without page
/// records, a resolution, a prepare on slots 0 and 2 that read slot 5, and
/// an abort.
fn recordEnvelope(k: u64) format.Envelope {
    const Static = struct {
        const entries = [_]format.Entry{
            .{ .slot = 0, .kind = .delta, .page_size = 512, .db_pages = 4, .incarnation = 1, .generation = 4, .frame = 17, .cumulative = 120, .pages = &.{} },
            .{ .slot = 2, .kind = .delta, .page_size = 1024, .db_pages = 2, .incarnation = 3, .generation = 2, .frame = 5, .cumulative = 9, .pages = &.{} },
            .{ .slot = 5, .kind = .delta, .page_size = 512, .db_pages = 1, .incarnation = 8, .generation = 1, .frame = 0, .cumulative = 0, .pages = &.{} },
        };
        const main_images = [_]format.Page{ .{ .pgno = 1, .image = &r1 }, .{ .pgno = 4, .image = &r4 } };
        const store_images = [_]format.Page{.{ .pgno = 2, .image = &s2 }};
        const members = [_]format.PreparedMember{
            .{ .slot = 0, .page_size = 512, .ntrunc = 4, .store = @splat(0x11), .base = .{ .pages = 3, .trunk = 0, .free = 0, .cookie = 7, .hash = @splat(0x22) }, .pages = &main_images },
            .{ .slot = 2, .page_size = 1024, .ntrunc = 2, .store = @splat(0x33), .base = .{ .pages = 2, .trunk = 2, .free = 1, .cookie = 4, .hash = @splat(0x44) }, .pages = &store_images },
        };
        const records = [_]format.Record{
            .{ .resolved = .{ .xid = xid_resolved, .outcome = .committed } },
            .{ .prepared = .{ .xid = xid_prepared, .number = 41, .wmask = 0b101, .rmask = 0b100000, .members = &members } },
            .{ .resolved = .{ .xid = xid_aborted, .outcome = .aborted } },
        };
    };
    return .{ .history_id = history, .k = k, .entries = &Static.entries, .records = &Static.records };
}

test "records round-trip through encode and decode" {
    const envelope = recordEnvelope(12);
    const bytes = try encodeAlloc(envelope);
    defer testing.allocator.free(bytes);
    // Header, three entries without pages, the records, crc.
    try testing.expectEqual(@as(usize, 48 + 3 * 56 + 24 + (40 + 64 + 2 * 516 + 64 + 1028) + 24 + 4), bytes.len);

    const view = try format.decode(bytes);
    try testing.expectEqual(@as(u64, 12), view.k);
    try testing.expectEqual(@as(u32, 3), view.entry_count);
    try testing.expectEqual(@as(u32, 3), view.record_count);
    var entries = view.entries();
    while (entries.next()) |entry| try testing.expectEqual(@as(u32, 0), entry.page_count);

    var records = view.records();
    const first = records.next().?;
    try testing.expectEqualSlices(u8, &xid_resolved, &first.resolved.xid);
    try testing.expectEqual(format.Outcome.committed, first.resolved.outcome);

    const prepared = records.next().?.prepared;
    const want = envelope.records[1].prepared;
    try testing.expectEqualSlices(u8, &want.xid, &prepared.xid);
    try testing.expectEqual(want.number, prepared.number);
    try testing.expectEqual(want.wmask, prepared.wmask);
    try testing.expectEqual(want.rmask, prepared.rmask);
    try testing.expectEqual(@as(u32, 2), prepared.member_count);
    var members = prepared.members();
    for (want.members) |m| {
        const got = members.next().?;
        try testing.expectEqual(m.slot, got.slot);
        try testing.expectEqual(m.page_size, got.page_size);
        try testing.expectEqual(m.ntrunc, got.ntrunc);
        try testing.expectEqualSlices(u8, &m.store, &got.store);
        try testing.expectEqual(m.base, got.base);
        try testing.expectEqual(@as(u32, @intCast(m.pages.len)), got.page_count);
        var pages = got.pages();
        for (m.pages) |p| {
            const g = pages.next().?;
            try testing.expectEqual(p.pgno, g.pgno);
            try testing.expectEqualSlices(u8, p.image, g.image);
        }
        try testing.expect(pages.next() == null);
    }
    try testing.expect(members.next() == null);

    const last = records.next().?;
    try testing.expectEqualSlices(u8, &xid_aborted, &last.resolved.xid);
    try testing.expectEqual(format.Outcome.aborted, last.resolved.outcome);
    try testing.expect(records.next() == null);

    // Re-encoding the view gives the same bytes.
    const again = try reencode(view);
    defer testing.allocator.free(again);
    try testing.expectEqualSlices(u8, bytes, again);
}

test "an envelope without page records: records only, or nothing changed" {
    // Records only (a prepare-only cut).
    const with_records = try encodeAlloc(recordEnvelope(3));
    defer testing.allocator.free(with_records);
    _ = try format.decode(with_records);

    // No page record and no record: still an envelope of the cut.
    var none = recordEnvelope(4);
    none.records = &.{};
    const bytes = try encodeAlloc(none);
    defer testing.allocator.free(bytes);
    try testing.expectEqual(@as(usize, 48 + 3 * 56 + 4), bytes.len);
    const view = try format.decode(bytes);
    try testing.expectEqual(@as(u32, 0), view.record_count);
    var records = view.records();
    try testing.expect(records.next() == null);

    // A resolution alone.
    var resolved_only = recordEnvelope(5);
    resolved_only.records = recordEnvelope(5).records[2..];
    const r = try encodeAlloc(resolved_only);
    defer testing.allocator.free(r);
    var it = (try format.decode(r)).records();
    try testing.expectEqual(format.Outcome.aborted, it.next().?.resolved.outcome);
}

test "record checks refuse each malformed field" {
    const good = try encodeAlloc(recordEnvelope(5));
    defer testing.allocator.free(good);
    const bytes = try testing.allocator.dupe(u8, good);
    defer testing.allocator.free(bytes);

    // Offsets: records start after the header and three entries without
    // pages (48 + 3 * 56 = 216). The resolution is 24 bytes, so the
    // prepared record starts at 240, its first member at 280 with pages at
    // 344, its second member at 344 + 2 * 516 = 1376 with its page at 1440,
    // and the last resolution at 1440 + 1028 = 2468.
    const Edit = struct { off: usize, size: u8, value: u64 };
    const rec = 216;
    const prep = 240;
    const m0 = 280;
    const m1 = 1376;
    for ([_]Edit{
        .{ .off = 44, .size = 4, .value = 17 }, // too many records
        .{ .off = 44, .size = 4, .value = 2 }, // bytes after the last record
        .{ .off = 44, .size = 4, .value = 4 }, // a record past the end
        .{ .off = rec, .size = 4, .value = 0 }, // kind 0
        .{ .off = rec, .size = 4, .value = 3 }, // kind 3
        .{ .off = rec + 4, .size = 4, .value = 3 }, // outcome 3
        .{ .off = rec + 8, .size = 4, .value = 0x09 }, // xid not ascending (09.. > 05 bb..)
        .{ .off = 2468 + 8, .size = 4, .value = 0x05 }, // xid repeats
        .{ .off = prep + 4, .size = 4, .value = 1 }, // member count is not |wmask|
        .{ .off = prep + 24, .size = 8, .value = 0 }, // marker number 0
        .{ .off = prep + 32, .size = 4, .value = 0 }, // no write member
        .{ .off = prep + 32, .size = 4, .value = 0b11 }, // writes slot 1, not a member of the cut
        .{ .off = prep + 32, .size = 4, .value = 0b100101 }, // writes and reads slot 5
        .{ .off = prep + 36, .size = 4, .value = 0b10 }, // reads slot 1, not a member of the cut
        .{ .off = prep + 36, .size = 4, .value = 0b100001 }, // reads a slot it writes
        .{ .off = prep + 36, .size = 4, .value = 1 << 31 }, // reads slot 31
        .{ .off = m0, .size = 4, .value = 2 }, // member slots not ascending
        .{ .off = m0, .size = 4, .value = 31 }, // member slot past 30
        .{ .off = m1, .size = 4, .value = 5 }, // a member the transaction does not write
        .{ .off = m0 + 4, .size = 4, .value = 1024 }, // page size is not the entry's
        .{ .off = m0 + 8, .size = 4, .value = 0 }, // final size 0
        .{ .off = m0 + 8, .size = 4, .value = 3 }, // image of page 4 past the final size
        .{ .off = m0 + 12, .size = 4, .value = 3 }, // page count past the record's end
        .{ .off = m0 + 64, .size = 4, .value = 0 }, // pgno 0
        .{ .off = m0 + 64 + 516, .size = 4, .value = 1 }, // pgno not ascending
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

    // Base and store identities are data: any value is accepted.
    @memcpy(bytes, good);
    @memset(bytes[m0 + 16 .. m0 + 64], 0xff);
    reseal(bytes);
    _ = try format.decode(bytes);
}

// Mutations of the record checks (#409).

/// Each check that envelope v1's records added to `decode` has a named
/// mutation that turns it off (`record-*` in replication_format.zig). Each
/// case is an envelope that this check alone refuses. With the mutation on,
/// `decode` accepts it, or, where the check bounds a read, reads out of
/// bounds and panics. The #409 mutation test (replication_crash_tests.zig)
/// runs each case in a child with its mutation on.
pub const MutationCase = struct { mutation: []const u8, build: *const fn () anyerror![]u8 };

const Patch = struct { off: usize, size: u8, value: u64 };

/// `envelope` encoded, with `cut_len` bytes at `cut_off` removed, `extra`
/// appended to the body, `patches` written, then its length and crc fixed.
fn patched(envelope: format.Envelope, patches: []const Patch, cut_off: usize, cut_len: usize, extra: []const u8) ![]u8 {
    const good = try encodeAlloc(envelope);
    defer testing.allocator.free(good);
    const body = good[0 .. good.len - 4];
    const len = good.len - cut_len + extra.len;
    const out = try testing.allocator.alloc(u8, len);
    @memcpy(out[0..cut_off], body[0..cut_off]);
    const rest = body[cut_off + cut_len ..];
    @memcpy(out[cut_off..][0..rest.len], rest);
    @memcpy(out[cut_off + rest.len ..][0..extra.len], extra);
    std.mem.writeInt(u64, out[8..16], len, .little);
    for (patches) |edit| switch (edit.size) {
        4 => std.mem.writeInt(u32, out[edit.off..][0..4], @intCast(edit.value), .little),
        8 => std.mem.writeInt(u64, out[edit.off..][0..8], edit.value, .little),
        else => unreachable,
    };
    reseal(out);
    return out;
}

/// Offsets in `recordEnvelope`: the resolution at 216, the prepared record
/// at 240 (member count 244, number 264, wmask 272, rmask 276), its first
/// member at 280 (slot, page size 284, final size 288) with its first page
/// at 344, and the last resolution at 2468.
fn editOfRecords(comptime patches: []const Patch) fn () anyerror![]u8 {
    return struct {
        fn build() anyerror![]u8 {
            return patched(recordEnvelope(5), patches, 0, 0, &.{});
        }
    }.build;
}

/// One prepared record, writing slot 0 with one member and no page. The
/// record is at 216 (member count 220, wmask 248), its member at 256
/// (final size 264), and the body ends at 320.
fn onePageless() format.Envelope {
    const Static = struct {
        const members = [_]format.PreparedMember{
            .{ .slot = 0, .page_size = 512, .ntrunc = 4, .store = @splat(0x11), .base = .{ .pages = 3, .trunk = 0, .free = 0, .cookie = 7, .hash = @splat(0x22) }, .pages = &.{} },
        };
        const records = [_]format.Record{.{ .prepared = .{ .xid = xid_prepared, .number = 41, .wmask = 0b1, .rmask = 0, .members = &members } }};
    };
    return .{ .history_id = history, .k = 5, .entries = recordEnvelope(5).entries, .records = &Static.records };
}

fn editOfPageless(comptime patches: []const Patch, comptime cut_off: usize, comptime cut_len: usize) fn () anyerror![]u8 {
    return struct {
        fn build() anyerror![]u8 {
            return patched(onePageless(), patches, cut_off, cut_len, &.{});
        }
    }.build;
}

/// One prepared record writing slots 0 and 5, both 512-byte pages: the
/// record at 216 (wmask 248), member 0 at 256 with two pages, member 5 at
/// 1352 (page count 1364) with one page; the body ends at 1932. Slot 5's
/// entry has its page size at 168.
fn twoSmallPages() format.Envelope {
    const Static = struct {
        const main_images = [_]format.Page{ .{ .pgno = 1, .image = &r1 }, .{ .pgno = 4, .image = &r4 } };
        const store_images = [_]format.Page{.{ .pgno = 1, .image = &r1 }};
        const members = [_]format.PreparedMember{
            .{ .slot = 0, .page_size = 512, .ntrunc = 4, .store = @splat(0x11), .base = .{ .pages = 3, .trunk = 0, .free = 0, .cookie = 7, .hash = @splat(0x22) }, .pages = &main_images },
            .{ .slot = 5, .page_size = 512, .ntrunc = 1, .store = @splat(0x55), .base = .{ .pages = 1, .trunk = 0, .free = 0, .cookie = 1, .hash = @splat(0x66) }, .pages = &store_images },
        };
        const records = [_]format.Record{.{ .prepared = .{ .xid = xid_prepared, .number = 41, .wmask = 0b100001, .rmask = 0, .members = &members } }};
    };
    return .{ .history_id = history, .k = 5, .entries = recordEnvelope(5).entries, .records = &Static.records };
}

fn editOfTwo(comptime patches: []const Patch) fn () anyerror![]u8 {
    return struct {
        fn build() anyerror![]u8 {
            return patched(twoSmallPages(), patches, 0, 0, &.{});
        }
    }.build;
}

/// Sixteen resolutions, the most an envelope carries, and a seventeenth
/// appended after them.
fn seventeenRecords() anyerror![]u8 {
    const Static = struct {
        const records = blk: {
            var all: [format.max_records]format.Record = undefined;
            for (&all, 0..) |*r, i| r.* = .{ .resolved = .{ .xid = .{@as(u8, i + 1)} ++ @as([15]u8, @splat(0)), .outcome = .committed } };
            break :blk all;
        };
    };
    const envelope: format.Envelope = .{ .history_id = history, .k = 5, .entries = recordEnvelope(5).entries, .records = &Static.records };
    var extra: [format.resolved_len]u8 = @splat(0);
    std.mem.writeInt(u32, extra[0..4], 2, .little);
    extra[8] = 0x20;
    return patched(envelope, &.{.{ .off = 44, .size = 4, .value = format.max_records + 1 }}, 0, 0, &extra);
}

pub const mutation_cases = [_]MutationCase{
    .{ .mutation = "record-count-max", .build = seventeenRecords },
    .{ .mutation = "record-truncated", .build = editOfRecords(&.{.{ .off = 44, .size = 4, .value = 4 }}) },
    .{ .mutation = "record-xid-order", .build = editOfRecords(&.{.{ .off = 2476, .size = 4, .value = 0x05 }}) },
    .{ .mutation = "record-outcome", .build = editOfRecords(&.{.{ .off = 220, .size = 4, .value = 3 }}) },
    .{ .mutation = "record-kind", .build = editOfRecords(&.{.{ .off = 240, .size = 4, .value = 3 }}) },
    .{ .mutation = "record-prepared-truncated", .build = editOfRecords(&.{.{ .off = 2468, .size = 4, .value = 1 }}) },
    .{ .mutation = "record-wmask-empty", .build = editOfPageless(&.{ .{ .off = 248, .size = 4, .value = 0 }, .{ .off = 220, .size = 4, .value = 0 } }, 256, 64) },
    .{ .mutation = "record-masks-overlap", .build = editOfRecords(&.{.{ .off = 276, .size = 4, .value = 0b100001 }}) },
    .{ .mutation = "record-mask-not-member", .build = editOfRecords(&.{.{ .off = 276, .size = 4, .value = 0b10 }}) },
    .{ .mutation = "record-number-zero", .build = editOfRecords(&.{.{ .off = 264, .size = 8, .value = 0 }}) },
    .{ .mutation = "record-member-count", .build = editOfRecords(&.{ .{ .off = 272, .size = 4, .value = 0b100101 }, .{ .off = 276, .size = 4, .value = 0 } }) },
    .{ .mutation = "record-member-truncated", .build = editOfPageless(&.{ .{ .off = 248, .size = 4, .value = 0b101 }, .{ .off = 220, .size = 4, .value = 2 } }, 0, 0) },
    .{ .mutation = "record-member-slot-max", .build = editOfRecords(&.{.{ .off = 280, .size = 4, .value = 32 }}) },
    .{ .mutation = "record-member-not-written", .build = editOfTwo(&.{.{ .off = 248, .size = 4, .value = 0b101 }}) },
    .{ .mutation = "record-member-order", .build = editOfTwo(&.{.{ .off = 256, .size = 4, .value = 5 }}) },
    .{ .mutation = "record-page-size", .build = editOfTwo(&.{.{ .off = 168, .size = 4, .value = 1024 }}) },
    .{ .mutation = "record-ntrunc-zero", .build = editOfPageless(&.{.{ .off = 264, .size = 4, .value = 0 }}, 0, 0) },
    .{ .mutation = "record-page-count", .build = editOfTwo(&.{.{ .off = 1364, .size = 4, .value = 2 }}) },
    .{ .mutation = "record-pgno-order", .build = editOfRecords(&.{.{ .off = 344, .size = 4, .value = 0 }}) },
    .{ .mutation = "record-pgno-range", .build = editOfRecords(&.{.{ .off = 288, .size = 4, .value = 3 }}) },
};

test "each record check's mutation case is refused, and its envelope is valid without the edit" {
    for ([_]format.Envelope{ onePageless(), twoSmallPages() }) |envelope| {
        const bytes = try encodeAlloc(envelope);
        defer testing.allocator.free(bytes);
        _ = try format.decode(bytes);
    }
    for (mutation_cases) |case| {
        const bytes = try case.build();
        defer testing.allocator.free(bytes);
        testing.expectError(error.ReplicationFormatCorrupt, format.decode(bytes)) catch |err| {
            std.debug.print("case {s} was accepted\n", .{case.mutation});
            return err;
        };
    }
}

/// Encode the envelope `view` describes, from its fields alone.
fn reencode(view: format.EnvelopeView) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var entries: std.ArrayList(format.Entry) = .empty;
    var it = view.entries();
    while (it.next()) |e| {
        var pages: std.ArrayList(format.Page) = .empty;
        var pit = e.pages();
        while (pit.next()) |p| try pages.append(a, p);
        try entries.append(a, .{ .slot = e.slot, .kind = e.kind, .page_size = e.page_size, .db_pages = e.db_pages, .incarnation = e.incarnation, .generation = e.generation, .frame = e.frame, .cumulative = e.cumulative, .pages = pages.items });
    }
    var records: std.ArrayList(format.Record) = .empty;
    var rit = view.records();
    while (rit.next()) |r| switch (r) {
        .resolved => |resolved| try records.append(a, .{ .resolved = resolved }),
        .prepared => |p| {
            var members: std.ArrayList(format.PreparedMember) = .empty;
            var mit = p.members();
            while (mit.next()) |m| {
                var pages: std.ArrayList(format.Page) = .empty;
                var pit = m.pages();
                while (pit.next()) |pg| try pages.append(a, pg);
                try members.append(a, .{ .slot = m.slot, .page_size = m.page_size, .ntrunc = m.ntrunc, .store = m.store, .base = m.base, .pages = pages.items });
            }
            try testing.expectEqual(p.member_count, @as(u32, @intCast(members.items.len)));
            try records.append(a, .{ .prepared = .{ .xid = p.xid, .number = p.number, .wmask = p.wmask, .rmask = p.rmask, .members = members.items } });
        },
    };
    const envelope: format.Envelope = .{ .history_id = view.history_id, .k = view.k, .entries = entries.items, .records = records.items };
    return encodeAlloc(envelope);
}

/// A decoded envelope encodes back to the same bytes.
fn expectCanonical(bytes: []const u8) !void {
    const view = format.decode(bytes) catch |err| switch (err) {
        error.ReplicationFormatCorrupt, error.UnsupportedZovaVersion => return,
    };
    const again = try reencode(view);
    defer testing.allocator.free(again);
    try testing.expectEqualSlices(u8, bytes, again);
}

const fuzz_corpus = @import("fuzz_corpus.zig");

test "fuzz: envelope decoder rejects arbitrary bytes or accepts them canonically" {
    try std.testing.fuzz({}, fuzzDecode, .{ .corpus = comptime &.{
        fuzz_corpus.slice("ZENV\x01\x00\x00\x00\x34\x00\x00\x00\x00\x00\x00\x00"),
        fuzz_corpus.slice("ZENV\x02\x00\x00\x00"),
        fuzz_corpus.slice("not an envelope"),
    } });
}

fn fuzzDecode(_: void, smith: *std.testing.Smith) anyerror!void {
    var input: [4096]u8 = undefined;
    const len = smith.slice(&input);
    try expectCanonical(input[0..len]);
}

test "fuzz: envelope decoder on edits of a valid envelope with records" {
    try std.testing.fuzz({}, fuzzEdits, .{
        .corpus = comptime &.{
            // No edit: the valid envelope.
            fuzz_corpus.int(0) ++ fuzz_corpus.int(0) ++ fuzz_corpus.int(0),
            // The member count of the prepared record, resealed.
            fuzz_corpus.int(1) ++ fuzz_corpus.int(244) ++ fuzz_corpus.int(3) ++ fuzz_corpus.int(1) ++ fuzz_corpus.int(0),
            // An outcome, resealed, and the record count.
            fuzz_corpus.int(2) ++ fuzz_corpus.int(220) ++ fuzz_corpus.int(2) ++ fuzz_corpus.int(44) ++ fuzz_corpus.int(1) ++ fuzz_corpus.int(1) ++ fuzz_corpus.int(0),
        },
    });
}

fn fuzzEdits(_: void, smith: *std.testing.Smith) anyerror!void {
    const good = try encodeAlloc(recordEnvelope(7));
    defer testing.allocator.free(good);
    const edits = smith.valueRangeAtMost(u8, 0, 8);
    for (0..edits) |_| {
        const at = smith.index(good.len - 4);
        good[at] = smith.value(u8);
    }
    // Most edits are resealed, so the field checks see them, not the crc.
    if (smith.valueRangeAtMost(u8, 0, 3) != 0) reseal(good);
    const keep = good.len - smith.valueRangeAtMost(u16, 0, @intCast(@min(good.len, 600)));
    try expectCanonical(good[0..keep]);
}
