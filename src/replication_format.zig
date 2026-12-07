//! Replication envelope and segment format, version 1 (docs/replication-format.md).
//!
//! An envelope carries one step of a source's history: for every member of
//! the set at cut k, its position and the final images of the pages that
//! changed since cut k - 1. A segment file stores consecutive envelopes of one
//! history; source history segments and the standby's envelope store share
//! it (decision F11). This module only encodes and checks bytes. Files,
//! durability, and the state checks (history, next k, positions) belong to
//! the source history and the standby.

const std = @import("std");

const crc32c = std.hash.crc.@"CRC-32/ISCSI";

/// The format version this build writes and the only one it reads.
pub const format_version: u32 = 1;

pub const Error = error{
    /// Another format version: written by a build this one cannot read.
    UnsupportedZovaVersion,
    /// Bytes that are not a valid envelope or segment header of this version.
    ReplicationFormatCorrupt,
};

pub const history_id_len = 16;
pub const HistoryId = [history_id_len]u8;

/// Main and 30 bound stores (`max_bound_store_slot`).
pub const max_entries = 31;
pub const max_slot = 30;
pub const min_page_size = 512;
pub const max_page_size = 65536;

pub const envelope_magic = "ZENV";
pub const envelope_header_len = 48;
pub const entry_header_len = 56;
pub const crc_len = 4;
pub const min_envelope_len = envelope_header_len + crc_len;

pub const segment_magic = "ZOVAHSEG";
pub const segment_header_len = 64;

pub const EntryKind = enum(u32) {
    /// Same incarnation as at cut k - 1: the changed pages only.
    delta = 1,
    /// A new slot or a new incarnation: every page 1..db_pages.
    bootstrap = 2,
};

pub const SegmentRole = enum(u32) {
    source = 1,
    standby = 2,
};

/// One page record: page number and its final image (page_size bytes).
pub const Page = struct {
    pgno: u32,
    image: []const u8,
};

/// A member's part of an envelope, for encoding.
pub const Entry = struct {
    slot: u32,
    kind: EntryKind,
    page_size: u32,
    db_pages: u32,
    incarnation: u64,
    generation: u64,
    frame: u32,
    cumulative: u64,
    /// Ascending by pgno.
    pages: []const Page,
};

/// An envelope, for encoding.
pub const Envelope = struct {
    history_id: HistoryId,
    k: u64,
    /// Ascending by slot, slot 0 first.
    entries: []const Entry,
};

/// Bytes `envelope` encodes to.
pub fn encodedLen(envelope: Envelope) usize {
    var len: usize = envelope_header_len + crc_len;
    for (envelope.entries) |entry| len += entry_header_len + entry.pages.len * (4 + @as(usize, entry.page_size));
    return len;
}

/// Encode `envelope` into `out`, which must be `encodedLen(envelope)` bytes.
/// The envelope must pass the checks of `decode`; a debug build asserts it.
pub fn encode(envelope: Envelope, out: []u8) void {
    std.debug.assert(out.len == encodedLen(envelope));
    @memcpy(out[0..4], envelope_magic);
    put32(out, 4, format_version);
    put64(out, 8, out.len);
    @memcpy(out[16..32], &envelope.history_id);
    put64(out, 32, envelope.k);
    put32(out, 40, @intCast(envelope.entries.len));
    put32(out, 44, 0);
    var off: usize = envelope_header_len;
    for (envelope.entries) |entry| {
        put32(out, off, entry.slot);
        put32(out, off + 4, @backingInt(entry.kind));
        put32(out, off + 8, entry.page_size);
        put32(out, off + 12, entry.db_pages);
        put64(out, off + 16, entry.incarnation);
        put64(out, off + 24, entry.generation);
        put32(out, off + 32, entry.frame);
        put32(out, off + 36, 0);
        put64(out, off + 40, entry.cumulative);
        put32(out, off + 48, @intCast(entry.pages.len));
        put32(out, off + 52, 0);
        off += entry_header_len;
        for (entry.pages) |page| {
            std.debug.assert(page.image.len == entry.page_size);
            put32(out, off, page.pgno);
            @memcpy(out[off + 4 ..][0..entry.page_size], page.image);
            off += 4 + entry.page_size;
        }
    }
    put32(out, off, crc32c.hash(out[0..off]));
    if (std.debug.runtime_safety) _ = decode(out) catch unreachable;
}

/// A checked envelope that borrows the bytes it was decoded from.
pub const EnvelopeView = struct {
    bytes: []const u8,
    history_id: HistoryId,
    k: u64,
    entry_count: u32,

    pub fn entries(view: EnvelopeView) EntryIterator {
        return .{ .bytes = view.bytes, .remaining = view.entry_count, .off = envelope_header_len };
    }
};

pub const EntryView = struct {
    slot: u32,
    kind: EntryKind,
    page_size: u32,
    db_pages: u32,
    incarnation: u64,
    generation: u64,
    frame: u32,
    cumulative: u64,
    page_count: u32,
    /// The page records: page_count times (u32 pgno, page_size bytes).
    page_bytes: []const u8,

    pub fn pages(entry: EntryView) PageIterator {
        return .{ .bytes = entry.page_bytes, .page_size = entry.page_size };
    }
};

pub const EntryIterator = struct {
    bytes: []const u8,
    remaining: u32,
    off: usize,

    /// The next entry of a decoded (already checked) envelope.
    pub fn next(it: *EntryIterator) ?EntryView {
        if (it.remaining == 0) return null;
        it.remaining -= 1;
        const entry = readEntry(it.bytes, it.off);
        it.off += entry_header_len + entry.page_bytes.len;
        return entry;
    }
};

pub const PageIterator = struct {
    bytes: []const u8,
    page_size: u32,
    off: usize = 0,

    pub fn next(it: *PageIterator) ?Page {
        if (it.off == it.bytes.len) return null;
        const page: Page = .{ .pgno = get32(it.bytes, it.off), .image = it.bytes[it.off + 4 ..][0..it.page_size] };
        it.off += 4 + it.page_size;
        return page;
    }
};

/// Check `bytes` as one whole envelope (docs/replication-format.md,
/// "Envelope checks") and return a view of it.
pub fn decode(bytes: []const u8) Error!EnvelopeView {
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..4], envelope_magic)) return error.ReplicationFormatCorrupt;
    if (get32(bytes, 4) != format_version) return error.UnsupportedZovaVersion;
    if (bytes.len < min_envelope_len or get64(bytes, 8) != bytes.len) return error.ReplicationFormatCorrupt;
    const body_len = bytes.len - crc_len;
    if (crc32c.hash(bytes[0..body_len]) != get32(bytes, body_len)) return error.ReplicationFormatCorrupt;
    const k = get64(bytes, 32);
    const entry_count = get32(bytes, 40);
    if (k == 0 or entry_count == 0 or entry_count > max_entries or get32(bytes, 44) != 0) return error.ReplicationFormatCorrupt;

    var off: usize = envelope_header_len;
    var previous_slot: ?u32 = null;
    for (0..entry_count) |_| {
        if (body_len - off < entry_header_len) return error.ReplicationFormatCorrupt;
        const slot = get32(bytes, off);
        const kind = get32(bytes, off + 4);
        const page_size = get32(bytes, off + 8);
        const db_pages = get32(bytes, off + 12);
        const page_count = get32(bytes, off + 48);
        if (slot > max_slot) return error.ReplicationFormatCorrupt;
        if (previous_slot) |p| {
            if (slot <= p) return error.ReplicationFormatCorrupt;
        } else if (slot != 0) return error.ReplicationFormatCorrupt;
        previous_slot = slot;
        if (kind != @backingInt(EntryKind.delta) and kind != @backingInt(EntryKind.bootstrap)) return error.ReplicationFormatCorrupt;
        if (page_size < min_page_size or page_size > max_page_size or !std.math.isPowerOfTwo(page_size)) return error.ReplicationFormatCorrupt;
        if (get64(bytes, off + 16) == 0) return error.ReplicationFormatCorrupt;
        if (get32(bytes, off + 36) != 0 or get32(bytes, off + 52) != 0) return error.ReplicationFormatCorrupt;
        if (kind == @backingInt(EntryKind.bootstrap) and page_count != db_pages) return error.ReplicationFormatCorrupt;
        off += entry_header_len;
        const record_len = 4 + @as(usize, page_size);
        if (page_count > (body_len - off) / record_len) return error.ReplicationFormatCorrupt;
        var previous_pgno: u32 = 0;
        for (0..page_count) |_| {
            const pgno = get32(bytes, off);
            if (pgno <= previous_pgno or pgno > db_pages) return error.ReplicationFormatCorrupt;
            previous_pgno = pgno;
            off += record_len;
        }
    }
    if (off != body_len) return error.ReplicationFormatCorrupt;
    return .{ .bytes = bytes, .history_id = bytes[16..32].*, .k = k, .entry_count = entry_count };
}

/// The `length` field of a record that starts with an envelope's magic and
/// version, or null when `bytes` is too short to tell. It is not checked:
/// a segment reader uses it to look past a record that fails `decode`.
pub fn declaredLen(bytes: []const u8) ?u64 {
    if (bytes.len < 16) return null;
    return get64(bytes, 8);
}

fn readEntry(bytes: []const u8, off: usize) EntryView {
    const page_size = get32(bytes, off + 8);
    const page_count = get32(bytes, off + 48);
    const start = off + entry_header_len;
    return .{
        .slot = get32(bytes, off),
        .kind = @fromBackingInt(@intCast(get32(bytes, off + 4))),
        .page_size = page_size,
        .db_pages = get32(bytes, off + 12),
        .incarnation = get64(bytes, off + 16),
        .generation = get64(bytes, off + 24),
        .frame = get32(bytes, off + 32),
        .cumulative = get64(bytes, off + 40),
        .page_count = page_count,
        .page_bytes = bytes[start .. start + @as(usize, page_count) * (4 + @as(usize, page_size))],
    };
}

pub const SegmentHeader = struct {
    role: SegmentRole,
    history_id: HistoryId,
    first_k: u64,

    pub fn encode(header: SegmentHeader, out: *[segment_header_len]u8) void {
        std.debug.assert(header.first_k != 0);
        @memset(out, 0);
        @memcpy(out[0..8], segment_magic);
        put32(out, 8, format_version);
        put32(out, 12, segment_header_len);
        put32(out, 16, @backingInt(header.role));
        @memcpy(out[24..40], &header.history_id);
        put64(out, 40, header.first_k);
        put32(out, 60, crc32c.hash(out[0..60]));
    }

    /// Check a segment file's first bytes (docs/replication-format.md,
    /// "Segment file").
    pub fn decode(bytes: []const u8) Error!SegmentHeader {
        if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..8], segment_magic)) return error.ReplicationFormatCorrupt;
        if (get32(bytes, 8) != format_version) return error.UnsupportedZovaVersion;
        if (bytes.len < segment_header_len or get32(bytes, 12) != segment_header_len) return error.ReplicationFormatCorrupt;
        if (crc32c.hash(bytes[0..60]) != get32(bytes, 60)) return error.ReplicationFormatCorrupt;
        const role = get32(bytes, 16);
        if (role != @backingInt(SegmentRole.source) and role != @backingInt(SegmentRole.standby)) return error.ReplicationFormatCorrupt;
        if (get32(bytes, 20) != 0 or !std.mem.allEqual(u8, bytes[48..60], 0)) return error.ReplicationFormatCorrupt;
        const first_k = get64(bytes, 40);
        if (first_k == 0) return error.ReplicationFormatCorrupt;
        return .{ .role = @fromBackingInt(@intCast(role)), .history_id = bytes[24..40].*, .first_k = first_k };
    }
};

/// Reads the envelopes of a segment file's bytes in order.
pub const SegmentReader = struct {
    header: SegmentHeader,
    bytes: []const u8,
    off: usize = segment_header_len,
    next_k: u64,

    pub fn init(bytes: []const u8) Error!SegmentReader {
        const header = try SegmentHeader.decode(bytes);
        return .{ .header = header, .bytes = bytes, .next_k = header.first_k };
    }

    pub const Item = union(enum) {
        envelope: EnvelopeView,
        /// No more bytes.
        end,
        /// The bytes from `offset` on are an incomplete append: the owner
        /// truncates the file to `offset` before it appends again.
        torn: usize,
    };

    /// The next envelope, the end, or a torn tail. An invalid envelope that
    /// a valid one with the following k follows is corruption, not a torn
    /// append.
    pub fn next(reader: *SegmentReader) Error!Item {
        if (reader.off == reader.bytes.len) return .end;
        const rest = reader.bytes[reader.off..];
        if (reader.record(rest)) |view| {
            reader.off += view.bytes.len;
            reader.next_k += 1;
            return .{ .envelope = view };
        } else |err| switch (err) {
            error.UnsupportedZovaVersion => return err,
            error.ReplicationFormatCorrupt => {
                if (declaredLen(rest)) |len| {
                    if (len >= min_envelope_len and len < rest.len) {
                        var after = reader.*;
                        after.next_k += 1;
                        if (after.record(rest[@intCast(len)..])) |_| return error.ReplicationFormatCorrupt else |_| {}
                    }
                }
                return .{ .torn = reader.off };
            },
        }
    }

    /// Decode the envelope at the start of `rest`: its declared length, then
    /// the envelope checks, then the expected k and history.
    fn record(reader: *const SegmentReader, rest: []const u8) Error!EnvelopeView {
        if (rest.len >= 8 and std.mem.eql(u8, rest[0..4], envelope_magic) and get32(rest, 4) != format_version) return error.UnsupportedZovaVersion;
        const len = declaredLen(rest) orelse return error.ReplicationFormatCorrupt;
        if (len < min_envelope_len or len > rest.len) return error.ReplicationFormatCorrupt;
        const view = try decode(rest[0..@intCast(len)]);
        if (view.k != reader.next_k or !std.mem.eql(u8, &view.history_id, &reader.header.history_id)) return error.ReplicationFormatCorrupt;
        return view;
    }
};

fn get32(bytes: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, bytes[off..][0..4], .little);
}

fn get64(bytes: []const u8, off: usize) u64 {
    return std.mem.readInt(u64, bytes[off..][0..8], .little);
}

fn put32(bytes: []u8, off: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[off..][0..4], value, .little);
}

fn put64(bytes: []u8, off: usize, value: u64) void {
    std.mem.writeInt(u64, bytes[off..][0..8], value, .little);
}
