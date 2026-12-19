//! A replication standby's slot-to-file map (#363, R2):
//! `<main>-standby/members/map`.
//!
//! A standby's member in slot `s` with incarnation `i` is the file
//! `<main>-standby/members/<s>-<i>.zova` (`memberPath`). The map says which
//! file each slot has at each applied envelope: record `(k, slot,
//! incarnation, present)` means that from envelope `k` on, `slot` is that
//! incarnation's file (or no member, when not `present`). A handle that
//! reads the standby resolves slot `s` at applied envelope `K` to the
//! record with the greatest `k <= K` (the later one in the file on a tie);
//! no record means no member. Main (slot 0) is the standby's main path and
//! has no records.
//!
//! The file is a 32-byte header (`magic`, `version`) followed by 32-byte
//! records, each with a CRC-32C of its first 28 bytes. The applier appends
//! a membership envelope's records and syncs them before the COMMIT that
//! makes the envelope visible, so a reader that sees the commit's
//! applied `k` finds them. A torn or CRC-bad record is ignored only when it
//! is the last one (an append a crash interrupted); any other damage fails
//! closed (`ReplicationNeedsBootstrap`).
//!
//! `Writer.open` (the applier's open, under the standby's lock) rewrites
//! the file without the records the apply record supersedes and without a
//! torn tail, through a new file renamed over the old one, so a reader
//! never sees a partial rewrite.

const std = @import("std");
const sys = @import("cwal_sys");
const cwal = @import("cwal/cwal.zig");
const sidecar_module = @import("replication_sidecar.zig");

const Error = sidecar_module.Error;
const Cut = sidecar_module.Cut;
const libc = sidecar_module.libc;
const crc32c = std.hash.crc.@"CRC-32/ISCSI";

pub const members_name = "members";
pub const file_name = "map";
pub const magic = "ZOVASMAP";
pub const version: u32 = 1;
pub const record_len = 32;
pub const max_members = sidecar_module.max_members;

/// The path of the member in `slot` with `incarnation`.
pub fn memberPath(buffer: []u8, main_path: []const u8, slot: u32, incarnation: u64) Error![:0]u8 {
    if (slot == 0) return std.fmt.bufPrintSentinel(buffer, "{s}", .{main_path}, 0) catch error.Io;
    return std.fmt.bufPrintSentinel(buffer, "{s}" ++ sidecar_module.dir_suffix ++ "/" ++ members_name ++ "/{d}-{d}.zova", .{ main_path, slot, incarnation }, 0) catch error.Io;
}

pub fn membersDir(buffer: []u8, main_path: []const u8) Error![:0]u8 {
    return std.fmt.bufPrintSentinel(buffer, "{s}" ++ sidecar_module.dir_suffix ++ "/" ++ members_name, .{main_path}, 0) catch error.Io;
}

fn mapPath(buffer: []u8, main_path: []const u8, suffix: []const u8) Error![:0]u8 {
    return std.fmt.bufPrintSentinel(buffer, "{s}" ++ sidecar_module.dir_suffix ++ "/" ++ members_name ++ "/" ++ file_name ++ "{s}", .{ main_path, suffix }, 0) catch error.Io;
}

pub const Record = struct {
    k: u64,
    slot: u32,
    /// Meaningful only when `present`.
    incarnation: u64 = 0,
    present: bool,

    fn encode(record: Record, out: *[record_len]u8) void {
        out.* = @splat(0);
        std.mem.writeInt(u64, out[0..8], record.k, .little);
        std.mem.writeInt(u64, out[8..16], record.incarnation, .little);
        std.mem.writeInt(u32, out[16..20], record.slot, .little);
        std.mem.writeInt(u32, out[20..24], @intFromBool(record.present), .little);
        std.mem.writeInt(u32, out[28..32], crc32c.hash(out[0..28]), .little);
    }

    /// Null when its CRC or its fields are invalid.
    fn decode(bytes: *const [record_len]u8) ?Record {
        if (crc32c.hash(bytes[0..28]) != std.mem.readInt(u32, bytes[28..32], .little)) return null;
        const slot = std.mem.readInt(u32, bytes[16..20], .little);
        const flags = std.mem.readInt(u32, bytes[20..24], .little);
        if (slot == 0 or slot >= max_members or flags > 1 or std.mem.readInt(u32, bytes[24..28], .little) != 0) return null;
        return .{
            .k = std.mem.readInt(u64, bytes[0..8], .little),
            .incarnation = std.mem.readInt(u64, bytes[8..16], .little),
            .slot = slot,
            .present = flags == 1,
        };
    }
};

fn encodeHeader(out: *[record_len]u8) void {
    out.* = @splat(0);
    @memcpy(out[0..8], magic);
    std.mem.writeInt(u32, out[8..12], version, .little);
    std.mem.writeInt(u32, out[28..32], crc32c.hash(out[0..28]), .little);
}

/// Per slot, the incarnation of its file at some applied envelope, null
/// for no member. Slot 0 (main) is always null.
pub const State = [max_members]?u64;

/// The records of a map, in file order.
pub const Records = struct {
    items: std.ArrayList(Record) = .empty,

    pub fn deinit(records: *Records, allocator: std.mem.Allocator) void {
        records.items.deinit(allocator);
    }

    /// The slots' files at applied envelope `k`.
    pub fn stateAt(records: *const Records, k: u64) State {
        var state: State = @splat(null);
        var best: [max_members]?u64 = @splat(null);
        for (records.items.items) |r| {
            if (r.k > k) continue;
            if (best[r.slot]) |b| if (r.k < b) continue;
            best[r.slot] = r.k;
            state[r.slot] = if (r.present) r.incarnation else null;
        }
        return state;
    }

    /// Whether a record of envelope `k` names `slot`'s `incarnation`.
    pub fn has(records: *const Records, k: u64, slot: u32, incarnation: u64) bool {
        for (records.items.items) |r| {
            if (r.k == k and r.slot == slot and r.present and r.incarnation == incarnation) return true;
        }
        return false;
    }
};

/// The state `cut` lists.
pub fn stateOf(cut: *const Cut) State {
    var state: State = @splat(null);
    for (cut.slice()) |member| {
        if (member.slot != 0) state[member.slot] = member.incarnation;
    }
    return state;
}

/// What `decode` found: the valid records and whether the file needs a
/// rewrite (a torn or bad last record).
const Decoded = struct { records: Records, torn: bool };

fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error!Decoded {
    if (bytes.len < record_len) return error.ReplicationNeedsBootstrap;
    const header = bytes[0..record_len];
    if (!std.mem.eql(u8, header[0..8], magic) or crc32c.hash(header[0..28]) != std.mem.readInt(u32, header[28..32], .little)) return error.ReplicationNeedsBootstrap;
    if (std.mem.readInt(u32, header[8..12], .little) != version) return error.UnsupportedZovaVersion;
    var records: Records = .{};
    errdefer records.deinit(allocator);
    const body = bytes[record_len..];
    const full = body.len / record_len;
    var torn = body.len % record_len != 0;
    for (0..full) |i| {
        const record = Record.decode(body[i * record_len ..][0..record_len]) orelse {
            // Only the last record may be damaged: an interrupted append.
            if (i + 1 == full and !torn) {
                torn = true;
                break;
            }
            return error.ReplicationNeedsBootstrap;
        };
        records.items.append(allocator, record) catch return error.NoMemory;
    }
    return .{ .records = records, .torn = torn };
}

/// Read the map of the standby whose main file is `main_path`; a missing
/// map has no records.
pub fn load(allocator: std.mem.Allocator, main_path: []const u8) Error!Records {
    const decoded = try loadDecoded(allocator, main_path) orelse return .{};
    return decoded.records;
}

fn loadDecoded(allocator: std.mem.Allocator, main_path: []const u8) Error!?Decoded {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try mapPath(&buffer, main_path, "");
    const fd = libc.open(path.ptr, sys.O_RDONLY | sys.O_CLOEXEC, 0);
    if (fd < 0) return if (std.c._errno().* == sys.ENOENT) null else error.Io;
    defer _ = sys.close(fd);
    const disk = sidecar_module.fileSize(fd) orelse return error.Io;
    // In a test build, with this process's unsynced writes (`view`).
    const len = if (cwal.hooks) cwal.raw_file.seenSize(path, disk) else disk;
    const bytes = allocator.alloc(u8, @intCast(len)) catch return error.NoMemory;
    defer allocator.free(bytes);
    @memset(bytes[@intCast(disk)..], 0);
    try sidecar_module.readExact(fd, bytes[0..@intCast(disk)], 0);
    if (cwal.hooks) cwal.raw_file.view(path, 0, bytes);
    return try decode(allocator, bytes);
}

/// The applier's map: the records in memory and the file to append to.
pub const Writer = struct {
    allocator: std.mem.Allocator,
    records: Records,
    fd: c_int,
    /// Where the next record goes.
    len: u64,

    /// Open the map of a standby whose apply record is `applied`, creating
    /// the members directory and the map if needed (#302). The rewrite
    /// keeps, per slot, the record in force at `applied.k` and every later
    /// one (stored envelopes after the record wrote them before a crash);
    /// it drops a torn last record. If the state at `applied.k` is not
    /// `applied.cut`'s (a standby created before it had a map), records of
    /// `applied.k` are added.
    pub fn open(allocator: std.mem.Allocator, main_path: []const u8, applied: *const sidecar_module.Record) Error!Writer {
        var dir_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = try membersDir(&dir_buffer, main_path);
        if (sidecar_module.cellMkdir("map", dir) == 0) {
            // #302: a new directory reaches the disk with its parent.
            try sidecar_module.cellSyncDir("map", dir);
            var parent_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            try sidecar_module.cellSyncDir("map", try sidecar_module.dirPath(&parent_buffer, main_path));
        } else if (std.c._errno().* != sys.EEXIST) return error.Io;

        const found = try loadDecoded(allocator, main_path);
        var old: Records = if (found) |f| f.records else .{};
        defer old.deinit(allocator);
        var kept: Records = .{};
        errdefer kept.deinit(allocator);
        // The record in force at `applied.k` per slot, then the later ones.
        var in_force: [max_members]?usize = @splat(null);
        for (old.items.items, 0..) |r, i| {
            if (r.k > applied.k) continue;
            if (in_force[r.slot]) |j| if (r.k < old.items.items[j].k) continue;
            in_force[r.slot] = i;
        }
        for (in_force) |index| {
            const i = index orelse continue;
            if (old.items.items[i].present) kept.items.append(allocator, old.items.items[i]) catch return error.NoMemory;
        }
        const want = stateOf(&applied.cut);
        const have = kept.stateAt(applied.k);
        for (1..max_members) |slot| {
            if (want[slot] == have[slot]) continue;
            kept.items.append(allocator, .{ .k = applied.k, .slot = @intCast(slot), .incarnation = want[slot] orelse 0, .present = want[slot] != null }) catch return error.NoMemory;
        }
        for (old.items.items) |r| {
            if (r.k > applied.k) kept.items.append(allocator, r) catch return error.NoMemory;
        }

        const same = found != null and !found.?.torn and sameRecords(kept.items.items, old.items.items);
        if (!same) try rewrite(main_path, dir, kept.items.items);
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const fd = libc.open((try mapPath(&path_buffer, main_path, "")).ptr, sys.O_RDWR | sys.O_CLOEXEC, 0);
        if (fd < 0) return error.Io;
        return .{ .allocator = allocator, .records = kept, .fd = fd, .len = record_len * (1 + kept.items.items.len) };
    }

    pub fn close(writer: *Writer) void {
        _ = sys.close(writer.fd);
        writer.records.deinit(writer.allocator);
        writer.* = undefined;
    }

    /// Append `records` and sync them. A failed append leaves at most a
    /// torn last record, which the next append overwrites.
    pub fn append(writer: *Writer, records: []const Record) Error!void {
        if (records.len == 0) return;
        var bytes: [max_members * record_len]u8 = undefined;
        for (records, 0..) |r, i| r.encode(bytes[i * record_len ..][0..record_len]);
        try sidecar_module.cellWrite("map", writer.fd, bytes[0 .. records.len * record_len], writer.len);
        sidecar_module.crashPoint("map-written");
        try sidecar_module.cellSync("map", writer.fd, .data);
        sidecar_module.crashPoint("map-synced");
        writer.records.items.appendSlice(writer.allocator, records) catch return error.NoMemory;
        writer.len += records.len * record_len;
    }
};

fn sameRecords(a: []const Record, b: []const Record) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.k != y.k or x.slot != y.slot or x.incarnation != y.incarnation or x.present != y.present) return false;
    }
    return true;
}

/// Write `records` as a new map next to the old one, sync it, rename it
/// over the old one and sync the directory (#302).
fn rewrite(main_path: []const u8, dir: [:0]const u8, records: []const Record) Error!void {
    var tmp_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp = try mapPath(&tmp_buffer, main_path, ".new");
    // What an interrupted rewrite left.
    if (sys.access(tmp.ptr, sys.F_OK) == 0) try sidecar_module.cellUnlink("map", tmp);
    const fd = try sidecar_module.cellCreate("map", tmp);
    {
        defer _ = sys.close(fd);
        var header: [record_len]u8 = undefined;
        encodeHeader(&header);
        try sidecar_module.cellWrite("map", fd, &header, 0);
        for (records, 0..) |r, i| {
            var bytes: [record_len]u8 = undefined;
            r.encode(&bytes);
            try sidecar_module.cellWrite("map", fd, &bytes, record_len * (1 + i));
        }
        // A new file: fsync, not fdatasync, so its size reaches the disk.
        if (!(cwal.hooks and cwal.fault.mutated("map-unsynced-rewrite"))) try sidecar_module.cellSync("map", fd, .full);
    }
    sidecar_module.crashPoint("map-rewritten");
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try sidecar_module.cellRename("map", tmp, try mapPath(&path_buffer, main_path, ""));
    sidecar_module.crashPoint("map-renamed");
    try sidecar_module.cellSyncDir("map", dir);
}
