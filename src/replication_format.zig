//! Replication envelope and segment format, version 1 (docs/replication-format.md).
//!
//! An envelope carries one step of a source's history: for every member of
//! the set at cut k, its position and the final images of the pages that
//! changed since cut k - 1, then the prepared transactions that opened or
//! closed since cut k - 1 (records, #409). A segment file stores consecutive envelopes of one
//! history; source history segments and the standby's envelope store share
//! it (decision F11). This module only encodes and checks bytes. Files,
//! durability, and the state checks (history, next k, positions) belong to
//! the source history and the standby.

const std = @import("std");
/// Test builds: a named defect of a check, which the #409 mutation test
/// turns on (`cwal.fault.mutate`); false in every other build.
const mutated = @import("database/cwal_set.zig").mutated;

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

/// Records per envelope: a set holds at most 8 prepared transactions
/// (`cwal.max_holds`), so a cut opens at most 8 and closes at most 8.
pub const max_records = 16;
pub const xid_len = 16;
pub const Xid = [xid_len]u8;
pub const prepared_header_len = 40;
pub const member_header_len = 64;
pub const resolved_len = 24;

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

pub const RecordKind = enum(u32) {
    prepared = 1,
    resolved = 2,
};

/// The outcome a `resolved` record reports. Informational: the outcome row
/// in the pages is authoritative.
pub const Outcome = enum(u32) {
    /// The cut's pages do not tell.
    unknown = 0,
    committed = 1,
    aborted = 2,
};

/// A write member's base identity, as in ZPREP v1 (#405): the base page
/// count, page 1's freelist trunk, freelist count and schema cookie, and the
/// 128-bit hash of the base pages the images replace or remove.
pub const BaseIdentity = struct {
    pages: u32,
    trunk: u32,
    free: u32,
    cookie: u32,
    hash: [16]u8,
};

/// A write member of a prepared transaction: its slot, its store identity
/// and base identity, and its images (as in the ZPREP v1 sidecar).
pub const PreparedMember = struct {
    slot: u32,
    page_size: u32,
    /// The member's page count once the images are applied.
    ntrunc: u32,
    /// The store identity (#407): BLAKE3 of store_id and incarnation.
    store: [16]u8,
    base: BaseIdentity,
    /// Ascending by pgno, each at most `ntrunc`.
    pages: []const Page,
};

/// A prepared transaction whose hold is in the cut and was not in the cut
/// before (or, in an export, every open one).
pub const Prepared = struct {
    xid: Xid,
    /// The marker number the prepare took; resolution commits under it.
    number: u64,
    wmask: u32,
    rmask: u32,
    /// One per bit of `wmask`, ascending by slot.
    members: []const PreparedMember,
};

/// A prepared transaction whose hold was in the cut before and is not in
/// this one.
pub const Resolved = struct {
    xid: Xid,
    outcome: Outcome,
};

pub const Record = union(RecordKind) {
    prepared: Prepared,
    resolved: Resolved,
};

/// An envelope, for encoding.
pub const Envelope = struct {
    history_id: HistoryId,
    k: u64,
    /// Ascending by slot, slot 0 first.
    entries: []const Entry,
    /// Ascending by xid; each xid at most once.
    records: []const Record = &.{},
};

/// Bytes `envelope` encodes to.
pub fn encodedLen(envelope: Envelope) usize {
    var len: usize = envelope_header_len + crc_len;
    for (envelope.entries) |entry| len += entry_header_len + entry.pages.len * (4 + @as(usize, entry.page_size));
    len += recordsLen(envelope.records);
    return len;
}

fn recordLen(record: Record) usize {
    switch (record) {
        .resolved => return resolved_len,
        .prepared => |p| {
            var len: usize = prepared_header_len;
            for (p.members) |m| len += member_header_len + m.pages.len * (4 + @as(usize, m.page_size));
            return len;
        },
    }
}

/// Bytes `records` encode to, as the end of an envelope (#411: a cut
/// writes them after its entries).
pub fn recordsLen(records: []const Record) usize {
    var len: usize = 0;
    for (records) |record| len += recordLen(record);
    return len;
}

/// Encode `records` into `out`, which must be `recordsLen(records)` bytes.
/// Returns the bytes written.
pub fn encodeRecords(records: []const Record, out: []u8) usize {
    var off: usize = 0;
    for (records) |record| {
        put32(out, off, @backingInt(@as(RecordKind, record)));
        switch (record) {
            .resolved => |r| {
                put32(out, off + 4, @backingInt(r.outcome));
                @memcpy(out[off + 8 ..][0..xid_len], &r.xid);
                off += resolved_len;
            },
            .prepared => |p| {
                put32(out, off + 4, @intCast(p.members.len));
                @memcpy(out[off + 8 ..][0..xid_len], &p.xid);
                put64(out, off + 24, p.number);
                put32(out, off + 32, p.wmask);
                put32(out, off + 36, p.rmask);
                off += prepared_header_len;
                for (p.members) |m| {
                    put32(out, off, m.slot);
                    put32(out, off + 4, m.page_size);
                    put32(out, off + 8, m.ntrunc);
                    put32(out, off + 12, @intCast(m.pages.len));
                    @memcpy(out[off + 16 ..][0..16], &m.store);
                    put32(out, off + 32, m.base.pages);
                    put32(out, off + 36, m.base.trunk);
                    put32(out, off + 40, m.base.free);
                    put32(out, off + 44, m.base.cookie);
                    @memcpy(out[off + 48 ..][0..16], &m.base.hash);
                    off += member_header_len;
                    for (m.pages) |pg| {
                        std.debug.assert(pg.image.len == m.page_size);
                        put32(out, off, pg.pgno);
                        @memcpy(out[off + 4 ..][0..m.page_size], pg.image);
                        off += 4 + m.page_size;
                    }
                }
            },
        }
    }
    std.debug.assert(off == out.len);
    return off;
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
    put32(out, 44, @intCast(envelope.records.len));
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
    off += encodeRecords(envelope.records, out[off .. out.len - crc_len]);
    put32(out, off, crc32c.hash(out[0..off]));
    if (std.debug.runtime_safety) _ = decode(out) catch unreachable;
}

/// A checked envelope that borrows the bytes it was decoded from.
pub const EnvelopeView = struct {
    bytes: []const u8,
    history_id: HistoryId,
    k: u64,
    entry_count: u32,
    record_count: u32,
    /// Where the records start: the end of the entries.
    records_off: usize,

    pub fn entries(view: EnvelopeView) EntryIterator {
        return .{ .bytes = view.bytes, .remaining = view.entry_count, .off = envelope_header_len };
    }

    pub fn records(view: EnvelopeView) RecordIterator {
        return .{ .bytes = view.bytes, .remaining = view.record_count, .off = view.records_off };
    }
};

pub const RecordView = union(RecordKind) {
    prepared: PreparedView,
    resolved: Resolved,
};

pub const PreparedView = struct {
    xid: Xid,
    number: u64,
    wmask: u32,
    rmask: u32,
    member_count: u32,
    /// The whole record, as encoded.
    bytes: []const u8,
    /// The member records and their images.
    member_bytes: []const u8,

    pub fn members(view: PreparedView) MemberIterator {
        return .{ .bytes = view.member_bytes };
    }
};

pub const PreparedMemberView = struct {
    slot: u32,
    page_size: u32,
    ntrunc: u32,
    store: [16]u8,
    base: BaseIdentity,
    page_count: u32,
    /// The page records: page_count times (u32 pgno, page_size bytes).
    page_bytes: []const u8,

    pub fn pages(member: PreparedMemberView) PageIterator {
        return .{ .bytes = member.page_bytes, .page_size = member.page_size };
    }
};

pub const RecordIterator = struct {
    bytes: []const u8,
    remaining: u32,
    off: usize,

    /// The next record of a decoded (already checked) envelope.
    pub fn next(it: *RecordIterator) ?RecordView {
        if (it.remaining == 0) return null;
        it.remaining -= 1;
        const at = it.off;
        const xid = it.bytes[at + 8 ..][0..xid_len].*;
        if (get32(it.bytes, at) == @backingInt(RecordKind.resolved)) {
            it.off += resolved_len;
            return .{ .resolved = .{ .xid = xid, .outcome = @fromBackingInt(get32(it.bytes, at + 4)) } };
        }
        const member_count = get32(it.bytes, at + 4);
        var end = at + prepared_header_len;
        for (0..member_count) |_| {
            end += member_header_len + @as(usize, get32(it.bytes, end + 12)) * (4 + @as(usize, get32(it.bytes, end + 4)));
        }
        it.off = end;
        return .{ .prepared = .{
            .xid = xid,
            .number = get64(it.bytes, at + 24),
            .wmask = get32(it.bytes, at + 32),
            .rmask = get32(it.bytes, at + 36),
            .member_count = member_count,
            .bytes = it.bytes[at..end],
            .member_bytes = it.bytes[at + prepared_header_len .. end],
        } };
    }
};

pub const MemberIterator = struct {
    bytes: []const u8,
    off: usize = 0,

    pub fn next(it: *MemberIterator) ?PreparedMemberView {
        if (it.off == it.bytes.len) return null;
        const b = it.bytes;
        const at = it.off;
        const page_size = get32(b, at + 4);
        const page_count = get32(b, at + 12);
        const start = at + member_header_len;
        const end = start + @as(usize, page_count) * (4 + @as(usize, page_size));
        it.off = end;
        return .{
            .slot = get32(b, at),
            .page_size = page_size,
            .ntrunc = get32(b, at + 8),
            .store = b[at + 16 ..][0..16].*,
            .base = .{
                .pages = get32(b, at + 32),
                .trunk = get32(b, at + 36),
                .free = get32(b, at + 40),
                .cookie = get32(b, at + 44),
                .hash = b[at + 48 ..][0..16].*,
            },
            .page_count = page_count,
            .page_bytes = b[start..end],
        };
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
    const record_count = get32(bytes, 44);
    if (k == 0 or entry_count == 0 or entry_count > max_entries) return error.ReplicationFormatCorrupt;
    if (record_count > max_records and !mutated("record-count-max")) return error.ReplicationFormatCorrupt;

    var off: usize = envelope_header_len;
    var previous_slot: ?u32 = null;
    // The members of the cut, and each one's page size, for the records.
    var slots: u32 = 0;
    var page_sizes: [max_slot + 1]u32 = @splat(0);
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
        slots |= @as(u32, 1) << @intCast(slot);
        page_sizes[slot] = page_size;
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
    const records_off = off;
    var previous_xid: ?Xid = null;
    for (0..record_count) |_| {
        if (body_len - off < resolved_len and !mutated("record-truncated")) return error.ReplicationFormatCorrupt;
        const kind = get32(bytes, off);
        const xid = bytes[off + 8 ..][0..xid_len].*;
        if (previous_xid) |p| {
            if (std.mem.order(u8, &p, &xid) != .lt and !mutated("record-xid-order")) return error.ReplicationFormatCorrupt;
        }
        previous_xid = xid;
        if (kind == @backingInt(RecordKind.resolved)) {
            if (get32(bytes, off + 4) > @backingInt(Outcome.aborted) and !mutated("record-outcome")) return error.ReplicationFormatCorrupt;
            off += resolved_len;
            continue;
        }
        if (kind != @backingInt(RecordKind.prepared) and !mutated("record-kind")) return error.ReplicationFormatCorrupt;
        off = try checkPrepared(bytes[0..body_len], off, slots, &page_sizes);
    }
    if (off != body_len) return error.ReplicationFormatCorrupt;
    return .{ .bytes = bytes, .history_id = bytes[16..32].*, .k = k, .entry_count = entry_count, .record_count = record_count, .records_off = records_off };
}

/// Check the `prepared` record at `off` of `body` against the cut's members
/// `slots` and their page sizes; returns where it ends.
fn checkPrepared(body: []const u8, off: usize, slots: u32, page_sizes: *const [max_slot + 1]u32) Error!usize {
    if (body.len - off < prepared_header_len and !mutated("record-prepared-truncated")) return error.ReplicationFormatCorrupt;
    const member_count = get32(body, off + 4);
    const number = get64(body, off + 24);
    const wmask = get32(body, off + 32);
    const rmask = get32(body, off + 36);
    // Every slot the transaction writes or reads is a member of the cut: a
    // held slot is not removed (#407).
    if (wmask == 0 and !mutated("record-wmask-empty")) return error.ReplicationFormatCorrupt;
    if (wmask & rmask != 0 and !mutated("record-masks-overlap")) return error.ReplicationFormatCorrupt;
    if ((wmask | rmask) & ~slots != 0 and !mutated("record-mask-not-member")) return error.ReplicationFormatCorrupt;
    if (number == 0 and !mutated("record-number-zero")) return error.ReplicationFormatCorrupt;
    if (member_count != @popCount(wmask) and !mutated("record-member-count")) return error.ReplicationFormatCorrupt;
    var at = off + prepared_header_len;
    var previous_slot: ?u32 = null;
    for (0..member_count) |_| {
        if (body.len - at < member_header_len and !mutated("record-member-truncated")) return error.ReplicationFormatCorrupt;
        const slot = get32(body, at);
        const page_size = get32(body, at + 4);
        const ntrunc = get32(body, at + 8);
        const page_count = get32(body, at + 12);
        if (slot > max_slot and !mutated("record-member-slot-max")) return error.ReplicationFormatCorrupt;
        if (wmask & (@as(u32, 1) << @intCast(slot)) == 0 and !mutated("record-member-not-written")) return error.ReplicationFormatCorrupt;
        if (previous_slot) |p| if (slot <= p and !mutated("record-member-order")) return error.ReplicationFormatCorrupt;
        previous_slot = slot;
        if (page_size != page_sizes[slot] and !mutated("record-page-size")) return error.ReplicationFormatCorrupt;
        if (ntrunc == 0 and !mutated("record-ntrunc-zero")) return error.ReplicationFormatCorrupt;
        at += member_header_len;
        const record_len = 4 + @as(usize, page_size);
        if (page_count > (body.len - at) / record_len and !mutated("record-page-count")) return error.ReplicationFormatCorrupt;
        var previous_pgno: u32 = 0;
        for (0..page_count) |_| {
            const pgno = get32(body, at);
            if (pgno <= previous_pgno and !mutated("record-pgno-order")) return error.ReplicationFormatCorrupt;
            if (pgno > ntrunc and !mutated("record-pgno-range")) return error.ReplicationFormatCorrupt;
            previous_pgno = pgno;
            at += record_len;
        }
    }
    return at;
}

/// Where the `length` field of an envelope ends.
pub const declared_len_end = 16;

/// The `length` field of a record that starts with an envelope's magic and
/// version, or null when `bytes` is too short to tell. It is not checked:
/// a segment reader uses it to look past a record that fails `decode`, the
/// standby's envelope store to read one envelope.
pub fn declaredLen(bytes: []const u8) ?u64 {
    if (bytes.len < declared_len_end) return null;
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

// -- Bootstrap open set (#414) ----------------------------------------------

/// A bootstrap's `prepared` file (#414, decisions 7.5 point 3): the open
/// set O_k of the export's cut as `prepared` records in the envelope
/// encoding, with the images of every transaction in it.
///
/// A 64-byte header: magic, version, 0, the file's length, history_id, k,
/// the record count, zeros; then the records, ascending by xid; then a
/// CRC-32C of everything before it. Every bootstrap has the file, also
/// with no record.
pub const bootstrap_prepared_magic = "ZOVABPRP";
pub const bootstrap_prepared_version: u32 = 1;
pub const bootstrap_prepared_header_len = 64;
/// O_k has at most `cwal.max_holds` transactions.
pub const max_bootstrap_prepared = 8;

/// Bytes the `prepared` file of `records` takes.
pub fn bootstrapPreparedLen(records: []const Record) usize {
    return bootstrap_prepared_header_len + recordsLen(records) + crc_len;
}

/// Encode the `prepared` file of cut `k` of `history_id` into `out`, which
/// must be `bootstrapPreparedLen(records)` bytes. `records` are `prepared`
/// records, ascending by xid.
pub fn encodeBootstrapPrepared(history_id: HistoryId, k: u64, records: []const Record, out: []u8) void {
    std.debug.assert(out.len == bootstrapPreparedLen(records) and records.len <= max_bootstrap_prepared);
    @memset(out[0..bootstrap_prepared_header_len], 0);
    @memcpy(out[0..8], bootstrap_prepared_magic);
    put32(out, 8, bootstrap_prepared_version);
    put64(out, 16, out.len);
    @memcpy(out[24..40], &history_id);
    put64(out, 40, k);
    put32(out, 48, @intCast(records.len));
    const end = bootstrap_prepared_header_len + encodeRecords(records, out[bootstrap_prepared_header_len .. out.len - crc_len]);
    put32(out, end, crc32c.hash(out[0..end]));
}

/// A checked `prepared` file that borrows its bytes.
pub const BootstrapPreparedView = struct {
    bytes: []const u8,
    count: u32,

    /// Its records, every one `prepared`.
    pub fn records(view: BootstrapPreparedView) RecordIterator {
        return .{ .bytes = view.bytes, .remaining = view.count, .off = bootstrap_prepared_header_len };
    }
};

/// Check a bootstrap's `prepared` file against its `position`: cut `k` of
/// `history_id`, whose members are `slots` (bit s for slot s) with page
/// sizes `page_sizes`. Each record is a `prepared` record that passes the
/// envelope decoder's record checks, ascending by xid; the file holds
/// exactly its records. Another version is `UnsupportedZovaVersion`;
/// anything else invalid is `ReplicationFormatCorrupt`.
pub fn decodeBootstrapPrepared(bytes: []const u8, history_id: HistoryId, k: u64, slots: u32, page_sizes: *const [max_slot + 1]u32) Error!BootstrapPreparedView {
    if ((bytes.len < bootstrap_prepared_header_len + crc_len or !std.mem.eql(u8, bytes[0..8], bootstrap_prepared_magic)) and !mutated("bootprep-magic")) return error.ReplicationFormatCorrupt;
    if (get32(bytes, 8) != bootstrap_prepared_version and !mutated("bootprep-version")) return error.UnsupportedZovaVersion;
    if (get64(bytes, 16) != bytes.len and !mutated("bootprep-length")) return error.ReplicationFormatCorrupt;
    const body_len = bytes.len - crc_len;
    if (crc32c.hash(bytes[0..body_len]) != get32(bytes, body_len) and !mutated("bootprep-crc")) return error.ReplicationFormatCorrupt;
    if ((get32(bytes, 12) != 0 or !std.mem.allEqual(u8, bytes[52..bootstrap_prepared_header_len], 0)) and !mutated("bootprep-reserved")) return error.ReplicationFormatCorrupt;
    if ((!std.mem.eql(u8, bytes[24..40], &history_id) or get64(bytes, 40) != k) and !mutated("bootprep-identity")) return error.ReplicationFormatCorrupt;
    const count = get32(bytes, 48);
    if (count > max_bootstrap_prepared and !mutated("bootprep-count-max")) return error.ReplicationFormatCorrupt;
    var off: usize = bootstrap_prepared_header_len;
    var previous_xid: ?Xid = null;
    for (0..count) |_| {
        if (body_len - off < prepared_header_len) return error.ReplicationFormatCorrupt;
        if (get32(bytes, off) != @backingInt(RecordKind.prepared) and !mutated("bootprep-kind")) return error.ReplicationFormatCorrupt;
        const xid = bytes[off + 8 ..][0..xid_len].*;
        if (previous_xid) |p| {
            if (std.mem.order(u8, &p, &xid) != .lt and !mutated("bootprep-xid-order")) return error.ReplicationFormatCorrupt;
        }
        previous_xid = xid;
        off = try checkPrepared(bytes[0..body_len], off, slots, page_sizes);
    }
    if (off != body_len and !mutated("bootprep-trailing")) return error.ReplicationFormatCorrupt;
    return .{ .bytes = bytes, .count = count };
}

// -- Standby record file (#416) ----------------------------------------------

/// The header of a standby's record file (`<main>-standby/prepared/<xid>`):
/// a bootstrap's `prepared` file with one record, of cut `k`, whose encoding
/// is `record`. The record and the CRC (`preparedRecordCrc`) follow it.
pub fn encodePreparedRecordHeader(history_id: HistoryId, k: u64, record: []const u8, out: *[bootstrap_prepared_header_len]u8) void {
    @memset(out, 0);
    @memcpy(out[0..8], bootstrap_prepared_magic);
    put32(out, 8, bootstrap_prepared_version);
    put64(out, 16, bootstrap_prepared_header_len + record.len + crc_len);
    @memcpy(out[24..40], &history_id);
    put64(out, 40, k);
    put32(out, 48, 1);
}

pub fn preparedRecordCrc(header: *const [bootstrap_prepared_header_len]u8, record: []const u8) [crc_len]u8 {
    var h = crc32c.init();
    h.update(header);
    h.update(record);
    var out: [crc_len]u8 = undefined;
    put32(&out, 0, h.final());
    return out;
}

/// Check a standby's record file: the `prepared` record of `xid` alone, of a
/// cut of `history_id` at or before `applied_k`, against the members of the
/// applied cut (a held member stays in the cut). Errors as
/// `decodeBootstrapPrepared`.
pub fn decodePreparedRecordFile(bytes: []const u8, history_id: HistoryId, xid: *const Xid, applied_k: u64, slots: u32, page_sizes: *const [max_slot + 1]u32) Error!PreparedView {
    if (bytes.len < bootstrap_prepared_header_len + crc_len) return error.ReplicationFormatCorrupt;
    const k = get64(bytes, 40);
    const view = try decodeBootstrapPrepared(bytes, history_id, k, slots, page_sizes);
    if (k > applied_k and !mutated("prep-record-k")) return error.ReplicationFormatCorrupt;
    if (view.count != 1 and !mutated("prep-record-count")) return error.ReplicationFormatCorrupt;
    var it = view.records();
    const record = (it.next() orelse return error.ReplicationFormatCorrupt).prepared;
    if (!std.mem.eql(u8, &record.xid, xid) and !mutated("prep-record-xid")) return error.ReplicationFormatCorrupt;
    return record;
}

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
