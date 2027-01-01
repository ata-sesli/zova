//! The standby's sidecar (#363; notes/zova-2.0-replication-design.md 4.2,
//! feasibility B8): the envelope store and the apply record, kept in
//! `<main>-standby/` next to the standby's main file.
//! docs/replication-format.md ("Standby sidecar") specifies the bytes.
//!
//! - `<main>-standby/apply`: the apply record, two fixed slots of
//!   `record_slot_len` bytes. A write goes to the slot that does not hold the
//!   current record, with the next sequence number and a CRC-32C, and is
//!   synced. A torn write leaves the older slot valid; a load takes the
//!   newest valid slot. The record names the applied position (history_id,
//!   k), the members at cut k (slot, incarnation, Zova generation position,
//!   page size and page count) and `cut_generation`, the k whose apply last
//!   changed which slots and incarnations exist.
//! - `<main>-standby/envelopes/<first_k>.seg`: the envelope store, segment
//!   files of role 2 (`replication_format.SegmentRole.standby`) holding the
//!   received envelopes after the apply record's k, in order.
//! - `<main>-standby/prepared/<xid>`: the record store (#416), one file per
//!   transaction prepared at the applied cut, with its images. The apply
//!   record names the open ids and is their only authority: a file it does
//!   not name establishes nothing and is deleted at open.
//!
//! Durability:
//! - Creation follows #302: the directories and the record file are created,
//!   the file is written in full and synced, then the new directories and
//!   the parent are synced.
//! - A received envelope is appended and synced before `receive` returns, so
//!   the standby may acknowledge it as received. A new segment's header is
//!   synced, and then its directory, before an envelope is appended to it.
//! - A segment is deleted only after a durable apply record covers every
//!   envelope in it.
//! - A record file is synced, with its directory, before an apply record
//!   names its id, and deleted only after a durable apply record no longer
//!   does.
//! - An open can read what a process that died, or whose sync failed, never
//!   made durable. It makes the record it takes durable before it deletes
//!   anything, and the last stored envelope before it counts it as
//!   received. It writes the same bytes again and syncs them: after a
//!   failed sync the kernel may hold them as clean, and a sync alone would
//!   not write them. If that fails, the open fails.
//!
//! Recovery fails closed. A missing sidecar, no valid record slot, a gap
//! between the record and the stored envelopes, a missing or damaged record
//! file of an open id, or a damaged segment other than a torn append at the
//! very end is `ReplicationNeedsBootstrap`. A torn append at the end was
//! never acknowledged and is truncated.
//!
//! One `Sidecar` per standby: `open` takes `flock(LOCK_EX | LOCK_NB)` on the
//! record file and returns `Busy` while another handle holds it. Readers of
//! the record (`readRecord`) take no lock.

const std = @import("std");
const cwal = @import("cwal/cwal.zig");
const max_path_bytes = @import("cwal/path_limit.zig").max_path_bytes;
const os = cwal.os;
const format = @import("replication_format.zig");
const defaultIo = @import("database/paths.zig").defaultIo;

const crc32c = std.hash.crc.@"CRC-32/ISCSI";

pub const HistoryId = format.HistoryId;

pub const Error = error{
    /// `create`: the sidecar directory exists already.
    DestinationExists,
    Io,
    NoMemory,
    /// Another handle has the standby open.
    Busy,
    UnsupportedZovaVersion,
    /// The envelope's bytes are invalid, or it does not continue the
    /// standby's cut: a delta for a slot or incarnation the previous cut does
    /// not have, a page size change, a bootstrap of an unchanged
    /// incarnation, a cumulative count that goes back, or a record that does
    /// not continue the open set (`OpenSet.after`).
    ReplicationFormatCorrupt,
    /// The sidecar is missing or invalid: create the standby again from a
    /// bootstrap.
    ReplicationNeedsBootstrap,
    /// The envelope names another history.
    ReplicationHistoryMismatch,
    /// The envelope is not `received + 1` (or an earlier, repeated one).
    ReplicationEnvelopeOutOfOrder,
};

/// A crash point of the standby's process-kill tests (#363,
/// src/replication_crash_tests.zig): a CWAL fault event, which
/// `CWAL_CRASH_AT` counts, and a point `CWAL_KILL` names. Nothing without
/// CWAL's test hooks.
pub fn crashPoint(comptime name: []const u8) void {
    if (!cwal.hooks) return;
    cwal.test_delay.point(name);
    cwal.test_delay.hit(name);
}

pub const dir_suffix = "-standby";
pub const record_name = "apply";
pub const envelopes_name = "envelopes";
pub const segment_extension = ".seg";
/// `first_k` in decimal, zero-padded so names sort by k.
pub const segment_digits = 20;

pub const record_magic = "ZOVASAPP";
/// A bootstrap's `position` file: one slot of the apply record's layout
/// with this magic and `seq` 1 (`Standby.create`).
pub const bootstrap_magic = "ZOVABOOT";
pub const bootstrap_position_name = "position";
/// A bootstrap's `prepared` file (#414): its cut's open set
/// (`replication_format.encodeBootstrapPrepared`). Required.
pub const bootstrap_prepared_name = "prepared";
pub const record_version: u32 = 1;
pub const record_slot_len = 4096;
pub const record_file_len = 2 * record_slot_len;
pub const record_header_len = 128;
pub const record_member_len = 48;
/// The open ids, after room for every member record (#416).
pub const record_open_offset = record_header_len + max_members * record_member_len;
/// The record store's directory (#416).
pub const prepared_name = "prepared";
/// A cut has at most `cwal.max_holds` open prepared transactions.
pub const max_open = format.max_bootstrap_prepared;
pub const record_crc_offset = record_slot_len - 4;
pub const max_members = format.max_entries;

/// A new segment starts once the current one would pass this size. An
/// envelope larger than the limit gets a segment of its own.
pub const default_segment_limit: u64 = 64 << 20;

/// A standby position (O3): the history and the cut k.
pub const Position = struct {
    history_id: HistoryId,
    k: u64,
};

/// A member of the cut: its slot and incarnation, its Zova generation
/// position at the cut (the envelope entry's fields), its page size and its
/// page count.
pub const Member = struct {
    slot: u8,
    incarnation: u64,
    generation: u64 = 0,
    frame: u32 = 0,
    cumulative: u64 = 0,
    page_size: u32,
    db_pages: u32,

    fn ofEntry(entry: format.EntryView) Member {
        return .{
            .slot = @intCast(entry.slot),
            .incarnation = entry.incarnation,
            .generation = entry.generation,
            .frame = entry.frame,
            .cumulative = entry.cumulative,
            .page_size = entry.page_size,
            .db_pages = entry.db_pages,
        };
    }
};

/// The members of one cut, ascending by slot, main first.
pub const Cut = struct {
    len: u32 = 0,
    members: [max_members]Member = undefined,

    pub fn slice(cut: *const Cut) []const Member {
        return cut.members[0..cut.len];
    }

    pub fn find(cut: *const Cut, slot: u32) ?Member {
        for (cut.slice()) |member| if (member.slot == slot) return member;
        return null;
    }

    /// The same slots with the same incarnations.
    pub fn sameMembership(a: *const Cut, b: *const Cut) bool {
        if (a.len != b.len) return false;
        for (a.slice(), b.slice()) |x, y| if (x.slot != y.slot or x.incarnation != y.incarnation) return false;
        return true;
    }

    /// The cut's slots, one bit each, and their page sizes.
    pub fn slotsAndPageSizes(cut: *const Cut, slots: *u32, page_sizes: *[format.max_slot + 1]u32) void {
        slots.* = 0;
        page_sizes.* = @splat(0);
        for (cut.slice()) |member| {
            slots.* |= @as(u32, 1) << @intCast(member.slot);
            page_sizes[member.slot] = member.page_size;
        }
    }

    /// The cut an envelope ends at.
    pub fn ofEnvelope(view: format.EnvelopeView) Cut {
        var cut: Cut = .{};
        var entries = view.entries();
        while (entries.next()) |entry| {
            cut.members[cut.len] = Member.ofEntry(entry);
            cut.len += 1;
        }
        return cut;
    }

    fn valid(cut: *const Cut) bool {
        if (cut.len == 0 or cut.len > max_members) return false;
        var previous: ?u8 = null;
        for (cut.slice()) |member| {
            if (previous) |p| {
                if (member.slot <= p) return false;
            } else if (member.slot != 0) return false;
            previous = member.slot;
            if (member.slot > format.max_slot or member.incarnation == 0) return false;
            if (member.page_size < format.min_page_size or member.page_size > format.max_page_size or !std.math.isPowerOfTwo(member.page_size)) return false;
        }
        return true;
    }
};

/// The prepared transactions open at one cut, ascending by xid (#416).
pub const OpenSet = struct {
    len: u32 = 0,
    xids: [max_open]format.Xid = @splat(@splat(0)),
    /// The slots each one writes or reads. Not in the apply record: they
    /// come from the record files and the envelopes.
    held: [max_open]u32 = @splat(0),

    pub fn slice(open: *const OpenSet) []const format.Xid {
        return open.xids[0..open.len];
    }

    pub fn find(open: *const OpenSet, xid: *const format.Xid) ?usize {
        for (open.slice(), 0..) |*x, i| if (std.mem.eql(u8, x, xid)) return i;
        return null;
    }

    fn remove(open: *OpenSet, at: usize) void {
        for (at..open.len - 1) |i| {
            open.xids[i] = open.xids[i + 1];
            open.held[i] = open.held[i + 1];
        }
        open.len -= 1;
        open.xids[open.len] = @splat(0);
        open.held[open.len] = 0;
    }

    fn insert(open: *OpenSet, xid: *const format.Xid, held: u32) void {
        var at: usize = open.len;
        while (at > 0 and std.mem.order(u8, xid, &open.xids[at - 1]) == .lt) : (at -= 1) {
            open.xids[at] = open.xids[at - 1];
            open.held[at] = open.held[at - 1];
        }
        open.xids[at] = xid.*;
        open.held[at] = held;
        open.len += 1;
    }

    /// The open set of the records in a bootstrap's `prepared` file.
    pub fn ofBootstrap(view: format.BootstrapPreparedView) OpenSet {
        var open: OpenSet = .{};
        var it = view.records();
        while (it.next()) |record| open.insert(&record.prepared.xid, record.prepared.wmask | record.prepared.rmask);
        return open;
    }

    /// The open set after envelope `view`. `ReplicationFormatCorrupt` if
    /// the envelope does not continue this one: it prepares an open id,
    /// resolves one that is not open, opens more than `max_open`, or
    /// replaces or removes a member that a transaction still open holds.
    pub fn after(open: *const OpenSet, view: format.EnvelopeView) Error!OpenSet {
        const checked = !cwal.fault.mutated("prep-open-unchecked");
        var next = open.*;
        var it = view.records();
        while (it.next()) |record| switch (record) {
            .prepared => {},
            .resolved => |r| if (next.find(&r.xid)) |at| next.remove(at) else if (checked) return error.ReplicationFormatCorrupt,
        };
        var kept: u32 = 0;
        var entries = view.entries();
        while (entries.next()) |entry| {
            if (entry.kind == .delta) kept |= @as(u32, 1) << @intCast(entry.slot);
        }
        if (!cwal.fault.mutated("prep-held-unchecked")) {
            for (next.held[0..next.len]) |held| if (held & ~kept != 0) return error.ReplicationFormatCorrupt;
        }
        it = view.records();
        while (it.next()) |record| switch (record) {
            .resolved => {},
            .prepared => |p| {
                if (open.find(&p.xid) != null) {
                    if (checked) return error.ReplicationFormatCorrupt;
                    continue;
                }
                if (next.len == max_open) {
                    if (cwal.fault.mutated("prep-open-max")) continue;
                    return error.ReplicationFormatCorrupt;
                }
                next.insert(&p.xid, p.wmask | p.rmask);
            },
        };
        return next;
    }
};

/// The applied position, the cut at it and its open set.
pub const Record = struct {
    history_id: HistoryId,
    k: u64,
    /// The k whose apply last changed the set of (slot, incarnation) pairs;
    /// at most `k`.
    cut_generation: u64,
    cut: Cut,
    open: OpenSet = .{},
};

pub fn encodeRecordSlot(record: *const Record, seq: u64, out: *[record_slot_len]u8) void {
    encodeSlot(record_magic, record, seq, out);
}

/// A bootstrap's `position` file. Its open set is in `prepared`.
pub fn encodeBootstrapPosition(record: *const Record, out: *[record_slot_len]u8) void {
    std.debug.assert(record.open.len == 0);
    encodeSlot(bootstrap_magic, record, 1, out);
}

fn encodeSlot(magic: *const [8]u8, record: *const Record, seq: u64, out: *[record_slot_len]u8) void {
    std.debug.assert(seq != 0 and record.cut.valid() and record.cut_generation <= record.k);
    @memset(out, 0);
    @memcpy(out[0..8], magic);
    put32(out, 8, record_version);
    put32(out, 12, record_slot_len);
    put64(out, 16, seq);
    @memcpy(out[24..40], &record.history_id);
    put64(out, 40, record.k);
    put64(out, 48, record.cut_generation);
    put32(out, 56, record.cut.len);
    put32(out, 60, record.open.len);
    for (record.open.slice(), 0..) |xid, i| @memcpy(out[record_open_offset + i * format.xid_len ..][0..format.xid_len], &xid);
    for (record.cut.slice(), 0..) |member, i| {
        const off = record_header_len + i * record_member_len;
        put32(out, off, member.slot);
        put32(out, off + 4, member.page_size);
        put32(out, off + 8, member.db_pages);
        put32(out, off + 12, member.frame);
        put64(out, off + 16, member.incarnation);
        put64(out, off + 24, member.generation);
        put64(out, off + 32, member.cumulative);
    }
    put32(out, record_crc_offset, crc32c.hash(out[0..record_crc_offset]));
}

pub const DecodedRecord = struct { seq: u64, record: Record };

/// Check one record slot. A slot that is not a record of this version (torn,
/// zero, or failing its CRC or the field rules) is `ReplicationNeedsBootstrap`;
/// a record of another version is `UnsupportedZovaVersion`.
pub fn decodeRecordSlot(bytes: *const [record_slot_len]u8) Error!DecodedRecord {
    return decodeSlot(record_magic, bytes);
}

/// A bootstrap's `position` file; invalid is `ReplicationNeedsBootstrap`.
pub fn decodeBootstrapPosition(bytes: *const [record_slot_len]u8) Error!Record {
    const decoded = try decodeSlot(bootstrap_magic, bytes);
    if (decoded.record.open.len != 0 and !cwal.fault.mutated("position-open-ok")) return error.ReplicationNeedsBootstrap;
    if (decoded.seq != 1) return error.ReplicationNeedsBootstrap;
    return decoded.record;
}

fn decodeSlot(magic: *const [8]u8, bytes: *const [record_slot_len]u8) Error!DecodedRecord {
    if (!std.mem.eql(u8, bytes[0..8], magic)) return error.ReplicationNeedsBootstrap;
    if (get32(bytes, 8) != record_version) return error.UnsupportedZovaVersion;
    if (get32(bytes, 12) != record_slot_len) return error.ReplicationNeedsBootstrap;
    if (crc32c.hash(bytes[0..record_crc_offset]) != get32(bytes, record_crc_offset)) return error.ReplicationNeedsBootstrap;
    const seq = get64(bytes, 16);
    var record: Record = .{ .history_id = bytes[24..40].*, .k = get64(bytes, 40), .cut_generation = get64(bytes, 48), .cut = .{} };
    const len = get32(bytes, 56);
    if (seq == 0 or len == 0 or len > max_members or record.cut_generation > record.k) return error.ReplicationNeedsBootstrap;
    if (!std.mem.allEqual(u8, bytes[64..record_header_len], 0)) return error.ReplicationNeedsBootstrap;
    if (get32(bytes, 60) > max_open and !cwal.fault.mutated("apply-open-max")) return error.ReplicationNeedsBootstrap;
    const open_len: usize = @min(get32(bytes, 60), max_open);
    var previous: format.Xid = @splat(0);
    for (0..open_len) |i| {
        const xid = bytes[record_open_offset + i * format.xid_len ..][0..format.xid_len].*;
        if (std.mem.order(u8, &previous, &xid) != .lt and !cwal.fault.mutated("apply-open-order")) return error.ReplicationNeedsBootstrap;
        record.open.xids[i] = xid;
        previous = xid;
    }
    record.open.len = @intCast(open_len);
    for (0..len) |i| {
        const off = record_header_len + i * record_member_len;
        const slot = get32(bytes, off);
        if (slot > format.max_slot or !std.mem.allEqual(u8, bytes[off + 40 .. off + record_member_len], 0)) return error.ReplicationNeedsBootstrap;
        record.cut.members[i] = .{
            .slot = @intCast(slot),
            .page_size = get32(bytes, off + 4),
            .db_pages = get32(bytes, off + 8),
            .frame = get32(bytes, off + 12),
            .incarnation = get64(bytes, off + 16),
            .generation = get64(bytes, off + 24),
            .cumulative = get64(bytes, off + 32),
        };
    }
    record.cut.len = len;
    if (!record.cut.valid()) return error.ReplicationNeedsBootstrap;
    if (!std.mem.allEqual(u8, bytes[record_header_len + len * record_member_len .. record_open_offset], 0)) return error.ReplicationNeedsBootstrap;
    if (!std.mem.allEqual(u8, bytes[record_open_offset + open_len * format.xid_len .. record_crc_offset], 0) and !cwal.fault.mutated("apply-open-rest")) return error.ReplicationNeedsBootstrap;
    return .{ .seq = seq, .record = record };
}

pub const FoundRecord = struct { index: u1, decoded: DecodedRecord };

/// The newest valid slot. Another version in either slot is refused, not
/// skipped: a newer build wrote it.
pub fn decodeRecordFile(bytes: *const [record_file_len]u8) Error!FoundRecord {
    var best: ?FoundRecord = null;
    for (0..2) |i| {
        const decoded = decodeRecordSlot(bytes[i * record_slot_len ..][0..record_slot_len]) catch |err| switch (err) {
            error.ReplicationNeedsBootstrap => continue,
            else => return err,
        };
        if (best == null or decoded.seq > best.?.decoded.seq) best = .{ .index = @intCast(i), .decoded = decoded };
    }
    return best orelse error.ReplicationNeedsBootstrap;
}

/// Check that envelope `view` continues `previous`, the cut at `view.k - 1`.
pub fn checkContinues(previous: *const Cut, view: format.EnvelopeView) Error!void {
    var entries = view.entries();
    while (entries.next()) |entry| {
        const before = previous.find(entry.slot);
        switch (entry.kind) {
            .delta => {
                const member = before orelse return error.ReplicationFormatCorrupt;
                if (member.incarnation != entry.incarnation or member.page_size != entry.page_size or entry.cumulative < member.cumulative) return error.ReplicationFormatCorrupt;
            },
            .bootstrap => if (before) |member| {
                if (member.incarnation == entry.incarnation) return error.ReplicationFormatCorrupt;
            },
        }
    }
}

/// Whether `bytes` are a standby's whole record store entry for `xid`, and
/// the slots it holds. `ReplicationNeedsBootstrap` if not.
fn checkPreparedFile(bytes: []const u8, record: *const Record, xid: *const format.Xid) Error!u32 {
    var slots: u32 = undefined;
    var page_sizes: [format.max_slot + 1]u32 = undefined;
    record.cut.slotsAndPageSizes(&slots, &page_sizes);
    const view = format.decodePreparedRecordFile(bytes, record.history_id, xid, record.k, slots, &page_sizes) catch |err| return switch (err) {
        error.UnsupportedZovaVersion => error.UnsupportedZovaVersion,
        error.ReplicationFormatCorrupt => error.ReplicationNeedsBootstrap,
    };
    return view.wmask | view.rmask;
}

/// `<dir>/prepared/<xid>`, the record file of `xid` in the sidecar
/// directory `dir`.
pub fn preparedPath(buffer: []u8, dir: []const u8, xid: *const format.Xid) Error![:0]u8 {
    return std.fmt.bufPrintSentinel(buffer, "{s}/" ++ prepared_name ++ "/{x}", .{ dir, xid }, 0) catch error.Io;
}

/// Make the record files of `records`, prepared at cut `k` of `history_id`,
/// durable in the sidecar directory `dir` (#416). No apply record may name
/// their ids yet: what an earlier, interrupted attempt left is replaced.
pub fn writePrepared(dir: [:0]const u8, history_id: HistoryId, k: u64, records: []const format.PreparedView) Error!void {
    if (records.len == 0) return;
    var dir_buffer: [max_path_bytes]u8 = undefined;
    const prepared_dir = std.fmt.bufPrintSentinel(&dir_buffer, "{s}/" ++ prepared_name, .{dir}, 0) catch return error.Io;
    cellMkdir("prepared", prepared_dir) catch |err| if (err != error.Exists) return error.Io;
    for (records) |record| {
        var buffer: [max_path_bytes]u8 = undefined;
        const path = try preparedPath(&buffer, dir, &record.xid);
        if (os.exists(path)) try cellUnlink("prepared", path);
        const fd = try cellCreate("prepared", path);
        defer os.close(fd);
        var header: [format.bootstrap_prepared_header_len]u8 = undefined;
        format.encodePreparedRecordHeader(history_id, k, record.bytes, &header);
        try cellWrite("prepared", fd, &header, 0);
        try cellWrite("prepared", fd, record.bytes, header.len);
        try cellWrite("prepared", fd, &format.preparedRecordCrc(&header, record.bytes), header.len + record.bytes.len);
        crashPoint("sidecar-prepared_written");
        // Test mutation: the record file is left unsynced (#416).
        if (!(cwal.hooks and cwal.fault.mutated("prep-record-unsynced"))) try cellSync("prepared", fd, .full);
    }
    try cellSyncDir("prepared", prepared_dir);
    // `prepared/` itself may be new.
    try cellSyncDir("prepared", dir);
    crashPoint("sidecar-prepared_durable");
}

/// Make `bytes` the prepare file of `xid` in `<main>-prep` (#416), durable
/// on return. One an interrupted promotion left is replaced.
pub fn writePrepareFile(main_path: []const u8, xid: *const format.Xid, bytes: []const u8) Error!void {
    var dir_buffer: [max_path_bytes]u8 = undefined;
    const dir = cwal.Conn.sidecarDir(&dir_buffer, main_path) catch return error.Io;
    cellMkdir("prep", dir) catch |err| if (err != error.Exists) return error.Io;
    if (cwal.hooks and cwal.fault.mutated("remint-tmp-in-place")) return writePrepareFileInPlace(main_path, dir, xid, bytes);
    var tmp_buffer: [max_path_bytes]u8 = undefined;
    const tmp = cwal.Conn.sidecarPath(&tmp_buffer, main_path, xid, true) catch return error.Io;
    if (os.exists(tmp)) try cellUnlink("prep", tmp);
    {
        const fd = try cellCreate("prep", tmp);
        defer os.close(fd);
        try cellWrite("prep", fd, bytes, 0);
        // Test mutation: the file is published unsynced.
        if (!(cwal.hooks and cwal.fault.mutated("promote-prep-unsynced"))) try cellSync("prep", fd, .full);
    }
    crashPoint("promote-prep-written");
    var buffer: [max_path_bytes]u8 = undefined;
    const path = cwal.Conn.sidecarPath(&buffer, main_path, xid, false) catch return error.Io;
    (if (cwal.hooks) cwal.raw_file.Cell("prep").rename(tmp, path) else os.rename(tmp, path)) catch |err| return cwal.ioOrBusy(err);
    crashPoint("promote-prep-renamed");
    try cellSyncDir("prep", dir);
    // `<main>-prep` itself may be new, also when an attempt that failed
    // before this sync made it.
    try cellSyncDir("prep", parentOf(dir));
}

/// Test mutation (#489): the file replaced in place, unsynced.
fn writePrepareFileInPlace(main_path: []const u8, dir: [:0]const u8, xid: *const format.Xid, bytes: []const u8) Error!void {
    var buffer: [max_path_bytes]u8 = undefined;
    const path = cwal.Conn.sidecarPath(&buffer, main_path, xid, false) catch return error.Io;
    if (os.exists(path)) try cellUnlink("prep", path);
    const fd = try cellCreate("prep", path);
    defer os.close(fd);
    try cellWrite("prep", fd, bytes, 0);
    try cellSyncDir("prep", dir);
}

/// Delete the prepare files in `<main>-prep` whose ids are not in `open`
/// (#416): on a standby the apply record says what is prepared, a file
/// alone does not.
pub fn removeUnlistedPrepares(main_path: []const u8, open: *const OpenSet) Error!void {
    var removed = false;
    while (true) {
        var ids: [2 * max_open]format.Xid = undefined;
        const n = cwal.Conn.liveSidecars(main_path, &ids, false) catch return error.Io;
        var progress = false;
        for (ids[0..@min(n, ids.len)]) |*xid| {
            if (open.find(xid) != null) continue;
            var buffer: [max_path_bytes]u8 = undefined;
            try cellUnlink("prep", cwal.Conn.sidecarPath(&buffer, main_path, xid, false) catch return error.Io);
            progress = true;
        }
        removed = removed or progress;
        if (!progress or n <= ids.len) break;
    }
    if (!removed) return;
    var dir_buffer: [max_path_bytes]u8 = undefined;
    try cellSyncDir("prep", cwal.Conn.sidecarDir(&dir_buffer, main_path) catch return error.Io);
}

/// `<main>-standby`, the sidecar directory of the standby whose main file is
/// `main_path`.
pub fn dirPath(buffer: []u8, main_path: []const u8) Error![:0]u8 {
    return std.fmt.bufPrintSentinel(buffer, "{s}" ++ dir_suffix, .{main_path}, 0) catch error.Io;
}

/// Whether `main_path` has a sidecar directory, valid or not.
pub fn exists(main_path: []const u8) bool {
    var buffer: [max_path_bytes]u8 = undefined;
    const dir = dirPath(&buffer, main_path) catch return false;
    return os.exists(dir);
}

/// Read the current apply record without taking the standby's lock.
pub fn readRecord(main_path: []const u8) Error!Record {
    var buffer: [max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buffer, "{s}" ++ dir_suffix ++ "/" ++ record_name, .{main_path}, 0) catch return error.Io;
    const fd = os.open(path, .{}) catch return error.ReplicationNeedsBootstrap;
    defer os.close(fd);
    var bytes: [record_file_len]u8 = undefined;
    try readExact(fd, &bytes, 0);
    return (try decodeRecordFile(&bytes)).decoded.record;
}

pub const Positions = struct { received: Position, applied: Position };

/// The standby's received and applied positions, read without its lock and
/// without recovery, for diagnostics: the applied position is the current
/// record's, the received one the last stored envelope after it in k order.
/// The scan stops at a gap, a torn append or a segment it cannot read, and
/// changes nothing. A handle may append, apply and delete segments
/// meanwhile, so the result is a snapshot: an envelope whose `receive` has
/// not returned yet may count.
pub fn readPositions(allocator: std.mem.Allocator, main_path: []const u8) Error!Positions {
    const record = try readRecord(main_path);
    var received_k = record.k;
    var dir_buffer: [max_path_bytes]u8 = undefined;
    const envelopes = std.fmt.bufPrintSentinel(&dir_buffer, "{s}" ++ dir_suffix ++ "/" ++ envelopes_name, .{main_path}, 0) catch return error.Io;
    var names: std.ArrayList(u64) = .empty;
    defer names.deinit(allocator);
    {
        const io = defaultIo();
        var dir = std.Io.Dir.cwd().openDir(io, envelopes, .{ .iterate = true }) catch return error.ReplicationNeedsBootstrap;
        defer dir.close(io);
        var iterator = dir.iterate();
        while (iterator.next(io) catch return error.Io) |entry| {
            const name = entry.name;
            if (entry.kind != .file or name.len != segment_digits + segment_extension.len or !std.mem.endsWith(u8, name, segment_extension)) continue;
            const first_k = std.fmt.parseInt(u64, name[0..segment_digits], 10) catch continue;
            names.append(allocator, first_k) catch return error.NoMemory;
        }
    }
    std.mem.sort(u64, names.items, {}, std.sort.asc(u64));
    scan: for (names.items) |first_k| {
        var path_buffer: [max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buffer, "{s}/{d:0>20}" ++ segment_extension, .{ envelopes, first_k }, 0) catch return error.Io;
        // Deleted under the scan: the record covers it now.
        const fd = os.open(path, .{}) catch continue;
        defer os.close(fd);
        const size = fileSize(fd) orelse break;
        const bytes = allocator.alloc(u8, std.math.cast(usize, size) orelse return error.NoMemory) catch return error.NoMemory;
        defer allocator.free(bytes);
        readExact(fd, bytes, 0) catch break;
        var reader = format.SegmentReader.init(bytes) catch break;
        if (reader.header.role != .standby or !std.mem.eql(u8, &reader.header.history_id, &record.history_id)) break;
        while (true) {
            const item = reader.next() catch break :scan;
            switch (item) {
                .end => break,
                .torn => break :scan,
                .envelope => |view| {
                    if (view.k <= received_k) continue;
                    if (view.k != received_k + 1) break :scan;
                    received_k = view.k;
                },
            }
        }
    }
    return .{
        .received = .{ .history_id = record.history_id, .k = received_k },
        .applied = .{ .history_id = record.history_id, .k = record.k },
    };
}

const Segment = struct {
    first_k: u64,
    /// `first_k - 1` while it holds no envelope.
    last_k: u64,
    len: u64,
};

/// Test observation (#946): what cursors read on this thread, and the
/// envelopes they passed over to find one.
pub threadlocal var test_store_reads: struct { bytes: u64 = 0, passed: u64 = 0 } = .{};

/// Where envelope `k` lies in its segment.
const Place = struct { k: u64, off: u64, len: u64 };

pub const Sidecar = struct {
    allocator: std.mem.Allocator,
    /// `<main>-standby`.
    dir: [:0]u8,
    record_fd: c_int,
    record: Record,
    record_index: u1,
    record_seq: u64,
    /// Segments in k order. Only the last one is appended to.
    segments: std.ArrayList(Segment) = .empty,
    /// fd of the last segment, opened for appends; -1 until needed.
    tail_fd: c_int = -1,
    /// Every envelope up to here is durable in the store (or applied).
    received_k: u64,
    /// The cut at `received_k`.
    received_cut: Cut,
    /// The open set at `received_k`.
    received_open: OpenSet,
    /// The envelope a cursor read last, or at open the last one stored that
    /// the record covers; `k` 0: none. The next apply starts there instead of
    /// reading the segment up to it (#946).
    last_read: Place = .{ .k = 0, .off = 0, .len = 0 },
    segment_limit: u64 = default_segment_limit,
    /// Set by a failed write: the bytes it wrote may be visible without being
    /// durable. Every later write is refused; the caller closes this handle
    /// and opens the standby again, which recovers.
    poisoned: bool = false,
    /// Test observation of the write order.
    trace: ?*const fn (Event) void = null,
    /// Test fault injection: the write fails with `Io` right after this
    /// event, which leaves the files as a crash there would.
    fail_after: ?Event = null,

    pub const Event = enum {
        segment_created,
        segment_dir_synced,
        envelope_written,
        envelope_synced,
        record_written,
        record_synced,
        segment_deleted,
    };

    /// Create the sidecar of the standby whose main file is `main_path`,
    /// with `initial` as its apply record. The sidecar directory must not
    /// exist yet. Follows #302.
    pub fn create(main_path: []const u8, initial: *const Record) Error!void {
        try createDir(main_path);
        try createRecord(main_path, initial);
    }

    /// The first half of `create`: the sidecar directory, which must not
    /// exist yet (`DestinationExists`). Until `createRecord` the standby
    /// needs a bootstrap, so a caller can put files in it first.
    pub fn createDir(main_path: []const u8) Error!void {
        var dir_buffer: [max_path_bytes]u8 = undefined;
        const dir = try dirPath(&dir_buffer, main_path);
        cellMkdir("record", dir) catch |err| return if (err == error.Exists) error.DestinationExists else error.Io;
    }

    /// The second half of `create`: `envelopes/` and the apply record, then
    /// the directories down to the parent's.
    pub fn createRecord(main_path: []const u8, initial: *const Record) Error!void {
        var dir_buffer: [max_path_bytes]u8 = undefined;
        const dir = try dirPath(&dir_buffer, main_path);
        var envelopes_buffer: [max_path_bytes]u8 = undefined;
        const envelopes_dir = std.fmt.bufPrintSentinel(&envelopes_buffer, "{s}/" ++ envelopes_name, .{dir}, 0) catch return error.Io;
        cellMkdir("record", envelopes_dir) catch return error.Io;
        var path_buffer: [max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buffer, "{s}/" ++ record_name, .{dir}, 0) catch return error.Io;
        const fd = try cellCreate("record", path);
        defer os.close(fd);
        var bytes: [record_file_len]u8 = @splat(0);
        encodeRecordSlot(initial, 1, bytes[0..record_slot_len]);
        try cellWrite("record", fd, &bytes, 0);
        crashPoint("sidecar-record_created");
        // A new file: fsync, not fdatasync, so its size reaches the disk.
        try cellSync("record", fd, .full);
        try cellSyncDir("record", envelopes_dir);
        try cellSyncDir("record", dir);
        try cellSyncDir("record", parentOf(dir));
    }

    /// Open the sidecar and recover it: load the newest valid record, check
    /// the stored envelopes after it, truncate a torn append at the end and
    /// delete segments the record covers. What it relies on is durable
    /// first (see the module comment).
    pub fn open(allocator: std.mem.Allocator, main_path: []const u8) Error!Sidecar {
        var dir_buffer: [max_path_bytes]u8 = undefined;
        const dir = allocator.dupeSentinel(u8, try dirPath(&dir_buffer, main_path), 0) catch return error.NoMemory;
        errdefer allocator.free(dir);
        var path_buffer: [max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buffer, "{s}/" ++ record_name, .{dir}, 0) catch return error.Io;
        const fd = os.open(path, .{ .access = .read_write }) catch return error.ReplicationNeedsBootstrap;
        errdefer os.close(fd);
        os.lockFile(fd, .exclusive, .no_wait) catch |err| return if (err == error.Busy) error.Busy else error.Io;
        var bytes: [record_file_len]u8 = undefined;
        try readExact(fd, &bytes, 0);
        const found = try decodeRecordFile(&bytes);
        var sidecar: Sidecar = .{
            .allocator = allocator,
            .dir = dir,
            .record_fd = fd,
            .record = found.decoded.record,
            .record_index = found.index,
            .record_seq = found.decoded.seq,
            .received_k = found.decoded.record.k,
            .received_cut = found.decoded.record.cut,
            .received_open = .{},
        };
        errdefer sidecar.segments.deinit(allocator);
        try sidecar.loadPrepared();
        sidecar.received_open = sidecar.record.open;
        // Before `recoverStore` and `sweepPrepared` delete what the record
        // makes unnecessary.
        try sidecar.syncRecord(&bytes);
        try sidecar.recoverStore();
        try sidecar.sweepPrepared();
        return sidecar;
    }

    /// Open-time: make the record durable. `bytes` is the record file.
    fn syncRecord(self: *Sidecar, bytes: *const [record_file_len]u8) Error!void {
        // The first record's creation may have ended before it synced the
        // file and the directories: the whole file then, and they, are made
        // durable. A later record was written by a handle whose open did.
        const first = self.record_seq == 1;
        const at = if (first) 0 else @as(usize, self.record_index) * record_slot_len;
        const len: usize = if (first) record_file_len else record_slot_len;
        // Test mutations: the record is not written again, or not synced.
        if (!(cwal.hooks and cwal.fault.mutated("open-record-not-rewritten"))) try cellWrite("record", self.record_fd, bytes[at..][0..len], at);
        if (!(cwal.hooks and cwal.fault.mutated("open-record-unsynced"))) try cellSync("record", self.record_fd, .full);
        if (!first or (cwal.hooks and cwal.fault.mutated("open-dirs-unsynced"))) return;
        try cellSyncDir("record", self.dir);
        var buffer: [max_path_bytes]u8 = undefined;
        try cellSyncDir("record", parentOf(std.fmt.bufPrintSentinel(&buffer, "{s}", .{self.dir}, 0) catch return error.Io));
    }

    pub fn close(self: *Sidecar) void {
        if (self.tail_fd >= 0) os.close(self.tail_fd);
        os.close(self.record_fd);
        self.segments.deinit(self.allocator);
        self.allocator.free(self.dir);
        self.* = undefined;
    }

    pub fn received(self: *const Sidecar) Position {
        return .{ .history_id = self.record.history_id, .k = self.received_k };
    }

    /// Make envelope `bytes` durable in the store. True if it was stored;
    /// false for a repeat of an envelope already received (no change).
    pub fn receive(self: *Sidecar, bytes: []const u8) Error!bool {
        const view = try format.decode(bytes);
        if (!std.mem.eql(u8, &view.history_id, &self.record.history_id)) return error.ReplicationHistoryMismatch;
        if (view.k <= self.received_k) return false;
        if (view.k != self.received_k + 1) return error.ReplicationEnvelopeOutOfOrder;
        try checkContinues(&self.received_cut, view);
        const open_after = try self.received_open.after(view);
        if (self.poisoned) return error.Io;
        errdefer self.poisoned = true;

        const needs_segment = if (self.segments.items.len == 0) true else blk: {
            const tail = self.segments.items[self.segments.items.len - 1];
            if (tail.last_k + 1 != view.k) break :blk true;
            break :blk tail.last_k >= tail.first_k and tail.len + bytes.len > self.segment_limit;
        };
        if (needs_segment) try self.startSegment(view.k);
        const tail = &self.segments.items[self.segments.items.len - 1];
        if (self.tail_fd < 0) self.tail_fd = try self.openSegment(tail.first_k, .{ .access = .read_write });
        try cellWrite("store", self.tail_fd, bytes, tail.len);
        try self.reached(.envelope_written);
        // Test mutation: an envelope is received unsynced (#369 A2).
        if (!(cwal.hooks and cwal.fault.mutated("store-unsynced-receive"))) try cellSync("store", self.tail_fd, .data);
        try self.reached(.envelope_synced);
        tail.len += bytes.len;
        tail.last_k = view.k;
        self.received_k = view.k;
        self.received_cut = Cut.ofEnvelope(view);
        self.received_open = open_after;
        return true;
    }

    /// Store `record` as the apply record, then delete the record files of
    /// the ids it closes and the segments it covers. `record.k` must be
    /// received, and not behind the current record.
    pub fn writeRecord(self: *Sidecar, record: *const Record) Error!void {
        std.debug.assert(record.k >= self.record.k and record.k <= self.received_k);
        std.debug.assert(std.mem.eql(u8, &record.history_id, &self.record.history_id));
        if (self.poisoned) return error.Io;
        errdefer self.poisoned = true;
        const next: u1 = self.record_index ^ 1;
        var bytes: [record_slot_len]u8 = undefined;
        encodeRecordSlot(record, self.record_seq + 1, &bytes);
        try cellWrite("record", self.record_fd, &bytes, @as(u64, next) * record_slot_len);
        try self.reached(.record_written);
        // Test mutation: the record is left unsynced (#369 A2).
        if (!(cwal.hooks and cwal.fault.mutated("record-unsynced"))) try cellSync("record", self.record_fd, .data);
        try self.reached(.record_synced);
        self.record_index = next;
        self.record_seq += 1;
        const closed = self.record.open;
        self.record = record.*;
        for (closed.slice()) |*xid| if (record.open.find(xid) == null) try self.deletePrepared(xid);
        try self.prune();
    }

    /// Delete `xid`'s record file; a missing one is fine. Its id is in no
    /// durable apply record an open could take.
    fn deletePrepared(self: *Sidecar, xid: *const format.Xid) Error!void {
        var buffer: [max_path_bytes]u8 = undefined;
        const path = try preparedPath(&buffer, self.dir, xid);
        if (!os.exists(path)) return;
        try cellUnlink("prepared", path);
        crashPoint("sidecar-prepared_deleted");
    }

    /// Open-time check of the record store: every id the record names has
    /// its whole record file. Fills in `record.open.held`.
    fn loadPrepared(self: *Sidecar) Error!void {
        for (self.record.open.xids[0..self.record.open.len], self.record.open.held[0..self.record.open.len]) |*xid, *held| {
            // Test mutation: an open id without its record.
            if (cwal.fault.mutated("prep-record-missing-ok")) continue;
            const bytes = try self.readPrepared(xid);
            defer self.allocator.free(bytes);
            held.* = try checkPreparedFile(bytes, &self.record, xid);
        }
    }

    /// The record file of the open `xid`; the caller frees it. A missing
    /// one is `ReplicationNeedsBootstrap`.
    pub fn readPrepared(self: *const Sidecar, xid: *const format.Xid) Error![]u8 {
        var buffer: [max_path_bytes]u8 = undefined;
        const fd = os.open(try preparedPath(&buffer, self.dir, xid), .{}) catch |err| return if (err == error.NotFound) error.ReplicationNeedsBootstrap else error.Io;
        defer os.close(fd);
        const size = fileSize(fd) orelse return error.Io;
        const bytes = self.allocator.alloc(u8, std.math.cast(usize, size) orelse return error.NoMemory) catch return error.NoMemory;
        errdefer self.allocator.free(bytes);
        try readExact(fd, bytes, 0);
        return bytes;
    }

    /// Delete the record files the record does not name: written by an
    /// apply a crash stopped before its record, or closed by the record
    /// and not deleted yet. Neither is a prepared vote.
    fn sweepPrepared(self: *Sidecar) Error!void {
        const io = defaultIo();
        var buffer: [max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buffer, "{s}/" ++ prepared_name, .{self.dir}, 0) catch return error.Io;
        // Created with the first record.
        if (!os.exists(path) or cwal.fault.mutated("prep-sweep-skipped")) return;
        var stale: std.ArrayList(format.Xid) = .empty;
        defer stale.deinit(self.allocator);
        {
            var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return error.Io;
            defer dir.close(io);
            var iterator = dir.iterate();
            while (iterator.next(io) catch return error.Io) |entry| {
                // Other names are not the store's.
                var xid: format.Xid = undefined;
                if (entry.name.len != 2 * xid.len) continue;
                _ = std.fmt.hexToBytes(&xid, entry.name) catch continue;
                if (self.record.open.find(&xid) == null) stale.append(self.allocator, xid) catch return error.NoMemory;
            }
        }
        for (stale.items) |*xid| try self.deletePrepared(xid);
    }

    /// Read the envelopes after `after_k` in order (for apply and redo).
    pub fn envelopes(self: *Sidecar, after_k: u64) Cursor {
        return .{ .sidecar = self, .next_k = after_k + 1 };
    }

    pub const Cursor = struct {
        sidecar: *Sidecar,
        next_k: u64,
        /// As long as the longest envelope read so far.
        buffer: []u8 = &.{},

        pub fn deinit(cursor: *Cursor) void {
            cursor.sidecar.allocator.free(cursor.buffer);
            cursor.* = undefined;
        }

        /// The next stored envelope, or null after `received`. The view
        /// borrows the cursor's buffer until the next call. Reads and checks
        /// this envelope only (#946). The store was checked at open and only
        /// grows: a segment without the envelope was changed behind the
        /// standby's back.
        pub fn next(cursor: *Cursor) Error!?format.EnvelopeView {
            const sidecar = cursor.sidecar;
            const k = cursor.next_k;
            if (k > sidecar.received_k) return null;
            const segment = for (sidecar.segments.items) |s| {
                if (s.first_k <= k and k <= s.last_k) break s;
            } else return error.ReplicationNeedsBootstrap;
            // Closed again before the envelope is applied: the record written
            // then can delete the segment.
            const fd = try sidecar.openSegment(segment.first_k, .{});
            defer os.close(fd);
            try sidecar.checkSegmentHeader(fd, segment.first_k);
            const place = try sidecar.find(fd, segment, k);
            if (place.len > cursor.buffer.len) {
                sidecar.allocator.free(cursor.buffer);
                cursor.buffer = &.{};
                cursor.buffer = sidecar.allocator.alloc(u8, std.math.cast(usize, place.len) orelse return error.NoMemory) catch return error.NoMemory;
            }
            const bytes = cursor.buffer[0..@intCast(place.len)];
            try readStored(fd, bytes, place.off);
            const view = format.decode(bytes) catch |err| switch (err) {
                error.UnsupportedZovaVersion => return err,
                error.ReplicationFormatCorrupt => return error.ReplicationNeedsBootstrap,
            };
            if (view.k != k or !std.mem.eql(u8, &view.history_id, &sidecar.record.history_id)) return error.ReplicationNeedsBootstrap;
            sidecar.last_read = place;
            cursor.next_k += 1;
            return view;
        }
    };

    /// Read `bytes` of an open segment for a cursor.
    fn readStored(fd: c_int, bytes: []u8, off: u64) Error!void {
        readExact(fd, bytes, off) catch return error.ReplicationNeedsBootstrap;
        if (cwal.hooks) test_store_reads.bytes += bytes.len;
    }

    /// Check the header of segment `first_k`, open as `fd`.
    fn checkSegmentHeader(self: *const Sidecar, fd: c_int, first_k: u64) Error!void {
        var bytes: [format.segment_header_len]u8 = undefined;
        try readStored(fd, &bytes, 0);
        const header = format.SegmentHeader.decode(&bytes) catch return error.ReplicationNeedsBootstrap;
        if (!self.ownSegment(&header, first_k)) return error.ReplicationNeedsBootstrap;
    }

    /// Whether `header` is that of this standby's segment `first_k`.
    fn ownSegment(self: *const Sidecar, header: *const format.SegmentHeader, first_k: u64) bool {
        return header.role == .standby and header.first_k == first_k and std.mem.eql(u8, &header.history_id, &self.record.history_id);
    }

    /// Where envelope `k` lies in `segment`, open as `fd`: from the envelope
    /// read last if that is this one or an earlier one of the segment, else
    /// from the segment's start. An apply, a redo and a promotion go on where
    /// the last one ended and pass over no envelope. Reads declared lengths
    /// only, and nothing past `segment.len`: what a failed receive left there
    /// is not stored.
    fn find(self: *const Sidecar, fd: c_int, segment: Segment, k: u64) Error!Place {
        var at: Place = .{ .k = segment.first_k, .off = format.segment_header_len, .len = 0 };
        const last = self.last_read;
        // Test mutations (#946): the place is not moved on for the next
        // envelope, it is moved on although this envelope is read again, or
        // it is used in another segment.
        const kept = cwal.hooks and cwal.fault.mutated("apply-place-kept");
        const past = cwal.hooks and cwal.fault.mutated("apply-place-past");
        const other = cwal.hooks and last.k != 0 and cwal.fault.mutated("apply-place-other-segment");
        if (last.k == k) {
            at = last;
            if (past) at.off += last.len;
        } else if (last.k < k and (last.k >= segment.first_k or other)) {
            at = .{ .k = last.k + 1, .off = if (kept) last.off else last.off + last.len, .len = 0 };
        }
        while (true) {
            var start: [format.declared_len_end]u8 = undefined;
            if (at.off > segment.len or segment.len - at.off < format.min_envelope_len) return error.ReplicationNeedsBootstrap;
            try readStored(fd, &start, at.off);
            at.len = format.declaredLen(&start) orelse return error.ReplicationNeedsBootstrap;
            if (at.len < format.min_envelope_len or at.len > segment.len - at.off) return error.ReplicationNeedsBootstrap;
            if (at.k >= k) return .{ .k = k, .off = at.off, .len = at.len };
            if (cwal.hooks) test_store_reads.passed += 1;
            at = .{ .k = at.k + 1, .off = at.off + at.len, .len = 0 };
        }
    }

    fn reached(self: *Sidecar, event: Event) Error!void {
        switch (event) {
            inline else => |e| crashPoint("sidecar-" ++ @tagName(e)),
        }
        if (self.trace) |t| t(event);
        if (self.fail_after == event) return error.Io;
    }

    fn segmentPath(self: *const Sidecar, buffer: []u8, first_k: u64) Error![:0]u8 {
        return std.fmt.bufPrintSentinel(buffer, "{s}/" ++ envelopes_name ++ "/{d:0>20}" ++ segment_extension, .{ self.dir, first_k }, 0) catch error.Io;
    }

    fn envelopesDir(self: *const Sidecar, buffer: []u8) Error![:0]u8 {
        return std.fmt.bufPrintSentinel(buffer, "{s}/" ++ envelopes_name, .{self.dir}, 0) catch error.Io;
    }

    fn openSegment(self: *const Sidecar, first_k: u64, flags: os.OpenFlags) Error!c_int {
        var buffer: [max_path_bytes]u8 = undefined;
        return os.open(try self.segmentPath(&buffer, first_k), flags) catch error.Io;
    }

    /// Create segment `first_k` with its header, synced with its directory
    /// before anything is appended.
    fn startSegment(self: *Sidecar, first_k: u64) Error!void {
        self.segments.ensureUnusedCapacity(self.allocator, 1) catch return error.NoMemory;
        if (self.tail_fd >= 0) os.close(self.tail_fd);
        self.tail_fd = -1;
        var buffer: [max_path_bytes]u8 = undefined;
        const path = try self.segmentPath(&buffer, first_k);
        const fd = try cellCreate("store", path);
        self.tail_fd = fd;
        var header: [format.segment_header_len]u8 = undefined;
        (format.SegmentHeader{ .role = .standby, .history_id = self.record.history_id, .first_k = first_k }).encode(&header);
        try cellWrite("store", fd, &header, 0);
        try cellSync("store", fd, .full);
        try self.reached(.segment_created);
        var dir_buffer: [max_path_bytes]u8 = undefined;
        try cellSyncDir("store", try self.envelopesDir(&dir_buffer));
        try self.reached(.segment_dir_synced);
        self.segments.appendAssumeCapacity(.{ .first_k = first_k, .last_k = first_k - 1, .len = format.segment_header_len });
    }

    /// Delete the segments the record covers. The last segment stays while
    /// it can take the next envelope.
    fn prune(self: *Sidecar) Error!void {
        var removed: usize = 0;
        for (self.segments.items, 0..) |segment, i| {
            if (segment.last_k > self.record.k) break;
            if (i == self.segments.items.len - 1) break;
            var buffer: [max_path_bytes]u8 = undefined;
            try cellUnlink("store", try self.segmentPath(&buffer, segment.first_k));
            try self.reached(.segment_deleted);
            removed += 1;
        }
        if (removed != 0) {
            const items = self.segments.items;
            std.mem.copyForwards(Segment, items[0 .. items.len - removed], items[removed..]);
            self.segments.items.len -= removed;
        }
    }

    /// Open-time check of the envelope store (see the module comment).
    fn recoverStore(self: *Sidecar) Error!void {
        var names: std.ArrayList(u64) = .empty;
        defer names.deinit(self.allocator);
        try self.listSegments(&names);
        std.mem.sort(u64, names.items, {}, std.sort.asc(u64));

        for (names.items, 0..) |first_k, index| {
            const last = index == names.items.len - 1;
            const fd = try self.openSegment(first_k, .{ .access = .read_write });
            defer os.close(fd);
            const size = fileSize(fd) orelse return error.Io;
            const bytes = self.allocator.alloc(u8, std.math.cast(usize, size) orelse return error.NoMemory) catch return error.NoMemory;
            defer self.allocator.free(bytes);
            try readExact(fd, bytes, 0);
            var reader = format.SegmentReader.init(bytes) catch |err| switch (err) {
                error.UnsupportedZovaVersion => return err,
                error.ReplicationFormatCorrupt => {
                    // A segment whose creation a crash cut short holds no
                    // envelope: its header is synced before any append.
                    if (last and size <= format.segment_header_len) {
                        var buffer: [max_path_bytes]u8 = undefined;
                        try cellUnlink("store", try self.segmentPath(&buffer, first_k));
                        continue;
                    }
                    return error.ReplicationNeedsBootstrap;
                },
            };
            if (!self.ownSegment(&reader.header, first_k)) return error.ReplicationNeedsBootstrap;
            if (self.segments.items.len != 0) {
                const previous = self.segments.items[self.segments.items.len - 1];
                if (first_k != previous.last_k + 1) return error.ReplicationNeedsBootstrap;
            }
            var segment: Segment = .{ .first_k = first_k, .last_k = first_k - 1, .len = format.segment_header_len };
            var tail: []const u8 = &.{};
            while (true) {
                const item = reader.next() catch |err| switch (err) {
                    error.UnsupportedZovaVersion => return err,
                    error.ReplicationFormatCorrupt => return error.ReplicationNeedsBootstrap,
                };
                switch (item) {
                    .end => break,
                    .torn => |offset| {
                        // Only an append to the last segment can be torn; it
                        // was never acknowledged.
                        if (!last) return error.ReplicationNeedsBootstrap;
                        try cellTruncate("store", fd, offset);
                        if (!(cwal.hooks and cwal.fault.mutated("store-unsynced-repair"))) try cellSync("store", fd, .full);
                        break;
                    },
                    .envelope => |view| {
                        segment.last_k = view.k;
                        segment.len = reader.off;
                        tail = view.bytes;
                        if (view.k <= self.record.k) {
                            // Test mutation (#946): the next apply does not
                            // know where its envelope is.
                            if (!(cwal.hooks and cwal.fault.mutated("apply-place-not-loaded"))) self.last_read = .{ .k = view.k, .off = segment.len - view.bytes.len, .len = view.bytes.len };
                            continue;
                        }
                        if (view.k != self.received_k + 1) return error.ReplicationNeedsBootstrap;
                        checkContinues(&self.received_cut, view) catch return error.ReplicationNeedsBootstrap;
                        self.received_k = view.k;
                        self.received_open = self.received_open.after(view) catch return error.ReplicationNeedsBootstrap;
                        self.received_cut = Cut.ofEnvelope(view);
                    },
                }
            }
            // An empty last segment (a crash right after its creation) is
            // deleted: the next receive starts the segment it needs.
            if (last and segment.last_k < segment.first_k) {
                var buffer: [max_path_bytes]u8 = undefined;
                try cellUnlink("store", try self.segmentPath(&buffer, first_k));
                continue;
            }
            // Only the last append can be unsynced: a handle whose write or
            // sync failed appends nothing more, and a record covers only
            // durable envelopes.
            if (last and segment.last_k > self.record.k) {
                // Test mutations: the envelope is not written again, or not
                // synced.
                if (!(cwal.hooks and cwal.fault.mutated("open-tail-not-rewritten"))) try cellWrite("store", fd, tail, segment.len - tail.len);
                if (!(cwal.hooks and cwal.fault.mutated("open-tail-unsynced"))) try cellSync("store", fd, .full);
            }
            self.segments.append(self.allocator, segment) catch return error.NoMemory;
        }
        // Segments the record covers are left over from a crash between the
        // record and the deletion.
        if (!self.poisoned) try self.prune();
    }

    fn listSegments(self: *Sidecar, names: *std.ArrayList(u64)) Error!void {
        const io = defaultIo();
        var buffer: [max_path_bytes]u8 = undefined;
        const path = try self.envelopesDir(&buffer);
        var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return error.ReplicationNeedsBootstrap;
        defer dir.close(io);
        var iterator = dir.iterate();
        while (true) {
            const entry = (iterator.next(io) catch return error.Io) orelse break;
            const name = entry.name;
            // Other names (an editor's or the OS's files) are not the store's.
            if (name.len != segment_digits + segment_extension.len or !std.mem.endsWith(u8, name, segment_extension)) continue;
            const first_k = std.fmt.parseInt(u64, name[0..segment_digits], 10) catch continue;
            if (entry.kind != .file or first_k == 0) return error.ReplicationNeedsBootstrap;
            names.append(self.allocator, first_k) catch return error.NoMemory;
        }
    }
};

/// The steps of replication's durable files, with CWAL's test hooks for
/// them in test builds (cwal.zig `raw_file.Cell`, #369 A2): a fault event
/// and an injectable failure at each, and the power-loss model. Cells: the
/// apply record (`record`), the envelope store (`store`), the prepare files
/// (`prepared`, `prep`), and (#370) the bootstrap export (`export`), the
/// slot-to-file map (`map`), a standby's creation (`standby`), its member
/// files (`member`), the promotion's fence (`fence`), and the promotion's
/// rename of the sidecar directory and its directory syncs (`promote`).
pub fn cellCreate(comptime cell: []const u8, path: [:0]const u8) Error!c_int {
    return cellCreateNew(cell, path) catch error.Io;
}

/// As `cellCreate`; `Exists` when there is a file already.
pub fn cellCreateNew(comptime cell: []const u8, path: [:0]const u8) os.Error!c_int {
    if (cwal.hooks and !cwal.raw_file.Cell(cell).creating()) return error.Io;
    const fd = try os.open(path, .{ .access = .read_write, .create = true, .exclusive = true });
    if (cwal.hooks) cwal.raw_file.Cell(cell).created(fd);
    return fd;
}

pub fn cellWrite(comptime cell: []const u8, fd: c_int, bytes: []const u8, offset: u64) Error!void {
    if (cwal.hooks) switch (cwal.raw_file.Cell(cell).write(fd, bytes, offset)) {
        .failed => return error.Io,
        .held => return,
        .write => {},
    };
    try writeAll(fd, bytes, offset);
}

pub fn cellSync(comptime cell: []const u8, fd: c_int, kind: SyncKind) Error!void {
    if (cwal.hooks and !cwal.raw_file.Cell(cell).syncing(fd)) return error.Io;
    os.sync(fd, kind) catch return error.Io;
    if (cwal.hooks) cwal.raw_file.Cell(cell).synced(fd);
}

fn cellTruncate(comptime cell: []const u8, fd: c_int, size: u64) Error!void {
    if (cwal.hooks and !cwal.raw_file.Cell(cell).truncating(fd, size)) return error.Io;
    os.truncate(fd, size) catch return error.Io;
}

pub fn cellUnlink(comptime cell: []const u8, path: [:0]const u8) Error!void {
    (if (cwal.hooks) cwal.raw_file.Cell(cell).unlink(path) else os.unlink(path)) catch |err| return cwal.ioOrBusy(err);
}

/// `rename(2)` within one directory.
pub fn cellRename(comptime cell: []const u8, from: [:0]const u8, to: [:0]const u8) Error!void {
    (if (cwal.hooks) cwal.raw_file.Cell(cell).rename(from, to) else os.rename(from, to)) catch |err| return cwal.ioOrBusy(err);
}

pub fn cellMkdir(comptime cell: []const u8, path: [:0]const u8) os.Error!void {
    return if (cwal.hooks) cwal.raw_file.Cell(cell).mkdir(path) else os.mkdir(path);
}

pub fn cellSyncDir(comptime cell: []const u8, path: [:0]const u8) Error!void {
    const fd = os.openDir(path) catch return error.Io;
    defer os.close(fd);
    if (cwal.hooks and !cwal.raw_file.Cell(cell).dirSyncing()) return error.Io;
    os.sync(fd, .full) catch return error.Io;
    if (cwal.hooks) cwal.raw_file.Cell(cell).dirSynced(path);
}

pub const SyncKind = os.SyncKind;

/// `path`'s parent directory, NUL-terminated in place of the last separator,
/// or "." for a bare name.
pub fn parentOf(path: [:0]u8) [:0]const u8 {
    const slash = os.lastSeparator(path) orelse return ".";
    if (slash == 0) return "/";
    path[slash] = 0;
    return path[0..slash :0];
}

pub fn fileSize(fd: c_int) ?u64 {
    return @intCast(os.fileSize(fd) orelse return null);
}

pub fn writeAll(fd: c_int, bytes: []const u8, offset: u64) Error!void {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = os.pwrite(fd, bytes[done..].ptr, bytes.len - done, offset + done);
        if (n < 0) return error.Io;
        if (n == 0) return error.Io;
        done += @intCast(n);
    }
}

/// Read exactly `bytes.len` bytes. A short file was not written by this
/// module: `ReplicationNeedsBootstrap`.
pub fn readExact(fd: c_int, bytes: []u8, offset: u64) Error!void {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = os.pread(fd, bytes[done..].ptr, bytes.len - done, offset + done);
        if (n < 0) return error.Io;
        if (n == 0) return error.ReplicationNeedsBootstrap;
        done += @intCast(n);
    }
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
