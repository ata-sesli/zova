//! The node state file of a replication node (format 16, #402,
//! experiments/2.0-feasibility r3-decisions 7.1, 7.2 and 7.6).
//!
//! `<main>-node` holds what belongs to this installation of a set and not
//! to its replicated content: the node id, main's installation identity,
//! the replication role, the current and base history, the adoption flags,
//! the ended history of a promotion, the marker floor and the store-path
//! overrides. Replication transitions write this file, protection and the
//! `-repl` state, never main. docs/replication-format.md ("Node state")
//! specifies the bytes.
//!
//! Durability: every write is a whole new file, `<main>-node.new`, written,
//! synced, renamed over `<main>-node`, then the directory is synced. A
//! crash leaves either the old file or the new one; a leftover
//! `<main>-node.new` is never read and the next write replaces it.
//!
//! Serialization: only a writer that holds the set alone, or one that holds
//! the writer lock, writes the file (cwal_set.zig).
//!
//! Recovery fails closed: a file that does not decode is
//! `NodeStateCorrupt`, never treated as missing.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("sqlite_c");
const cwal = @import("cwal.zig");
const max_path_bytes = @import("path_limit.zig").max_path_bytes;
const os = cwal.os;
const repl_state = @import("repl_state.zig");

/// `Busy`: another handle refuses the replacement of the file, which only
/// Windows does; the old state stands.
pub const Error = error{ Io, Busy, UnsupportedZovaVersion, NodeStateCorrupt };

pub const magic = "ZOVANODE";
pub const format_version: u32 = 1;
pub const header_len = 160;
pub const override_fixed_len = 84;
pub const crc_len = 4;
/// Bound stores occupy slots 1..30 (D14), so at most 30 overrides.
pub const max_overrides = 30;
pub const max_name_len = 32;
pub const max_path_len = 1024;
pub const max_file_len = header_len + max_overrides * (override_fixed_len + max_name_len + max_path_len) + crc_len;
pub const suffix = "-node";
pub const new_suffix = "-node.new";

pub const id_len = 16;
pub const Id = [id_len]u8;

const crc32c = std.hash.crc.@"CRC-32/ISCSI";

/// The replication role of this node (7.1).
pub const Role = enum(u32) {
    disabled = 0,
    enabling = 1,
    enabled = 2,
    disabling = 3,
    standby = 4,
    promoting = 5,
    promoted = 6,
};

/// The kind of a bound store, as `_zova_bound_stores.role` names it.
pub const StoreKind = enum(u32) {
    object_store = 1,
    vector_store = 2,
    graph_store = 3,

    pub fn role(kind: StoreKind) []const u8 {
        return @tagName(kind);
    }

    pub fn fromRole(text: []const u8) ?StoreKind {
        return std.meta.stringToEnum(StoreKind, text);
    }
};

/// A routing override (7.6): the file of the store in `slot` is `path`,
/// relative to main's directory, while main's binding row matches every
/// key field. `incarnation` is the replication incarnation it came from.
pub const Override = struct {
    slot: u8,
    kind: StoreKind,
    incarnation: u64,
    store_id: [32]u8,
    bound_set_id: [32]u8,
    name_len: u8,
    name_buf: [max_name_len]u8,
    path_len: u16,
    path_buf: [max_path_len]u8,

    pub fn name(self: *const Override) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn path(self: *const Override) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    pub fn init(slot: u8, kind: StoreKind, store_name: []const u8, store_id: [32]u8, bound_set_id: [32]u8, incarnation: u64, relative_path: []const u8) error{InvalidArgument}!Override {
        if (slot < 1 or slot > max_overrides) return error.InvalidArgument;
        if (store_name.len == 0 or store_name.len > max_name_len) return error.InvalidArgument;
        if (!validPath(relative_path)) return error.InvalidArgument;
        var o: Override = .{
            .slot = slot,
            .kind = kind,
            .incarnation = incarnation,
            .store_id = store_id,
            .bound_set_id = bound_set_id,
            .name_len = @intCast(store_name.len),
            .name_buf = @splat(0),
            .path_len = @intCast(relative_path.len),
            .path_buf = @splat(0),
        };
        @memcpy(o.name_buf[0..store_name.len], store_name);
        @memcpy(o.path_buf[0..relative_path.len], relative_path);
        return o;
    }
};

/// A path an override may hold: relative, without a NUL, no `..` component.
pub fn validPath(p: []const u8) bool {
    if (p.len == 0 or p.len > max_path_len) return false;
    if (std.mem.indexOfScalar(u8, os.separators, p[0]) != null) return false;
    if (std.mem.indexOfScalar(u8, p, 0) != null) return false;
    // A drive, or a stream of a file.
    if (builtin.os.tag == .windows and std.mem.indexOfScalar(u8, p, ':') != null) return false;
    var it = std.mem.splitAny(u8, p, os.separators);
    while (it.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

/// Whether main's file, by device, inode and birth time, is still the one
/// `state` was written for. A copy, a restore or a file created in place
/// of main is another installation.
pub fn sameInstallation(state: *const State, id: cwal.FileId) bool {
    const btime_same = state.install_btime == id.btime or cwal.fault.mutated("install-no-btime");
    return state.install_dev == id.dev and state.install_ino == id.ino and btime_same;
}

/// The ended history and last applied position of a promotion.
pub const Ended = struct { history_id: Id, k: u64 };

pub const State = struct {
    node_id: Id,
    install_dev: u64,
    install_ino: u64,
    /// Main's birth time (`cwal.FileId.btime`), 0 if not reported: an
    /// inode number can be reused by a file created in place of main.
    install_btime: u64 = 0,
    role: Role = .disabled,
    /// The history this node produces (enabled) or follows (standby).
    current: ?Id = null,
    /// Main's `history_id` when `current` was minted; meaningful only while
    /// `history_adoption_pending`. Null there means main had none.
    base: ?Id = null,
    history_adoption_pending: bool = false,
    /// Per slot: an override whose path main's row does not hold yet.
    path_adoption_pending: u32 = 0,
    ended: ?Ended = null,
    marker_floor: u64 = 0,
    override_count: u8 = 0,
    overrides: [max_overrides]Override = undefined,

    pub fn overrideSlice(self: *const State) []const Override {
        return self.overrides[0..self.override_count];
    }

    pub fn findOverride(self: *const State, slot: u8) ?*const Override {
        for (self.overrideSlice()) |*o| if (o.slot == slot) return o;
        return null;
    }

    /// Insert or replace the override of `o.slot`, keeping slots ascending.
    pub fn putOverride(self: *State, o: Override) void {
        var i: usize = 0;
        while (i < self.override_count and self.overrides[i].slot < o.slot) i += 1;
        if (i < self.override_count and self.overrides[i].slot == o.slot) {
            self.overrides[i] = o;
            return;
        }
        std.debug.assert(self.override_count < max_overrides);
        var j: usize = self.override_count;
        while (j > i) : (j -= 1) self.overrides[j] = self.overrides[j - 1];
        self.overrides[i] = o;
        self.override_count += 1;
    }

    /// Drop the override of `slot` and its pending path adoption.
    pub fn dropOverride(self: *State, slot: u8) void {
        var i: usize = 0;
        while (i < self.override_count) : (i += 1) {
            if (self.overrides[i].slot != slot) continue;
            var j = i;
            while (j + 1 < self.override_count) : (j += 1) self.overrides[j] = self.overrides[j + 1];
            self.override_count -= 1;
            break;
        }
        self.path_adoption_pending &= ~(@as(u32, 1) << @intCast(slot));
    }
};

/// A fresh node id.
pub fn newNodeId() Id {
    var id: Id = undefined;
    c.sqlite3_randomness(id.len, &id);
    return id;
}

const flag_history_pending: u32 = 1 << 0;
const flag_current: u32 = 1 << 1;
const flag_base: u32 = 1 << 2;
const flag_ended: u32 = 1 << 3;
const known_flags = flag_history_pending | flag_current | flag_base | flag_ended;

/// The encoded length of `state`.
pub fn encodedLen(state: *const State) usize {
    var n: usize = header_len + crc_len;
    for (state.overrideSlice()) |*o| n += override_fixed_len + o.name_len + o.path_len;
    return n;
}

/// Whether `a` and `b` are the same state, or both none.
pub fn same(a: ?*const State, b: ?*const State) bool {
    if (a == null or b == null) return a == null and b == null;
    const len = encodedLen(a.?);
    if (len != encodedLen(b.?)) return false;
    var buffers: [2][max_file_len]u8 = undefined;
    encode(a.?, buffers[0][0..len]);
    encode(b.?, buffers[1][0..len]);
    return std.mem.eql(u8, buffers[0][0..len], buffers[1][0..len]);
}

/// Encode `state` into `out`, which holds `encodedLen(state)` bytes.
pub fn encode(state: *const State, out: []u8) void {
    std.debug.assert(out.len == encodedLen(state));
    @memset(out[0..header_len], 0);
    @memcpy(out[0..8], magic);
    put32(out, 8, format_version);
    put32(out, 12, header_len);
    @memcpy(out[16..32], &state.node_id);
    put64(out, 32, state.install_dev);
    put64(out, 40, state.install_ino);
    put32(out, 48, @backingInt(state.role));
    var flags: u32 = 0;
    if (state.history_adoption_pending) flags |= flag_history_pending;
    if (state.current) |id| {
        flags |= flag_current;
        @memcpy(out[64..80], &id);
    }
    if (state.base) |id| {
        flags |= flag_base;
        @memcpy(out[80..96], &id);
    }
    if (state.ended) |e| {
        flags |= flag_ended;
        @memcpy(out[96..112], &e.history_id);
        put64(out, 112, e.k);
    }
    put32(out, 52, flags);
    put32(out, 56, state.path_adoption_pending);
    put32(out, 60, state.override_count);
    put64(out, 120, state.marker_floor);
    put32(out, 128, @intCast(out.len));
    put64(out, 132, state.install_btime);
    var off: usize = header_len;
    for (state.overrideSlice()) |*o| {
        const rec = out[off..][0..override_fixed_len];
        @memset(rec, 0);
        put32(rec, 0, o.slot);
        put32(rec, 4, @backingInt(o.kind));
        // Mutation `node-incarnation-u32`: the record's former 4-byte width.
        put64(rec, 8, if (cwal.fault.mutated("node-incarnation-u32")) @as(u32, @truncate(o.incarnation)) else o.incarnation);
        std.mem.writeInt(u16, rec[16..18], o.name_len, .little);
        std.mem.writeInt(u16, rec[18..20], o.path_len, .little);
        @memcpy(rec[20..52], &o.store_id);
        @memcpy(rec[52..84], &o.bound_set_id);
        off += override_fixed_len;
        @memcpy(out[off..][0..o.name_len], o.name());
        off += o.name_len;
        @memcpy(out[off..][0..o.path_len], o.path());
        off += o.path_len;
    }
    put32(out, off, crc32c.hash(out[0..off]));
}

/// Decode and check a whole node state file.
pub fn decode(bytes: []const u8) Error!State {
    if (bytes.len < header_len + crc_len or bytes.len > max_file_len) return error.NodeStateCorrupt;
    if (!std.mem.eql(u8, bytes[0..8], magic)) return error.NodeStateCorrupt;
    const crc_off = bytes.len - crc_len;
    if (get32(bytes, crc_off) != crc32c.hash(bytes[0..crc_off])) return error.NodeStateCorrupt;
    // A later version of the file belongs to a later build.
    if (get32(bytes, 8) != format_version) return error.UnsupportedZovaVersion;
    if (get32(bytes, 12) != header_len) return error.NodeStateCorrupt;
    if (get32(bytes, 128) != bytes.len) return error.NodeStateCorrupt;
    if (!allZero(bytes[140..header_len])) return error.NodeStateCorrupt;
    var state: State = .{
        .node_id = bytes[16..32].*,
        .install_dev = get64(bytes, 32),
        .install_ino = get64(bytes, 40),
        .install_btime = get64(bytes, 132),
        .role = std.enums.fromInt(Role, get32(bytes, 48)) orelse return error.NodeStateCorrupt,
    };
    const flags = get32(bytes, 52);
    if (flags & ~known_flags != 0) return error.NodeStateCorrupt;
    state.history_adoption_pending = flags & flag_history_pending != 0;
    if (flags & flag_current != 0) state.current = bytes[64..80].* else if (!allZero(bytes[64..80])) return error.NodeStateCorrupt;
    if (flags & flag_base != 0) state.base = bytes[80..96].* else if (!allZero(bytes[80..96])) return error.NodeStateCorrupt;
    if (flags & flag_ended != 0) {
        state.ended = .{ .history_id = bytes[96..112].*, .k = get64(bytes, 112) };
    } else if (!allZero(bytes[96..120])) return error.NodeStateCorrupt;
    // A base is meaningful only while adoption is pending, and adoption
    // needs a history to adopt.
    if (state.base != null and !state.history_adoption_pending) return error.NodeStateCorrupt;
    if (state.history_adoption_pending and state.current == null) return error.NodeStateCorrupt;
    state.path_adoption_pending = get32(bytes, 56);
    state.marker_floor = get64(bytes, 120);
    const count = get32(bytes, 60);
    if (count > max_overrides) return error.NodeStateCorrupt;
    var off: usize = header_len;
    var mask: u32 = 0;
    var previous: u32 = 0;
    for (0..count) |i| {
        if (off + override_fixed_len > crc_off) return error.NodeStateCorrupt;
        const rec = bytes[off..][0..override_fixed_len];
        const slot = get32(rec, 0);
        if (slot < 1 or slot > max_overrides or slot <= previous) return error.NodeStateCorrupt;
        previous = slot;
        const kind = std.enums.fromInt(StoreKind, get32(rec, 4)) orelse return error.NodeStateCorrupt;
        const name_len = std.mem.readInt(u16, rec[16..18], .little);
        const path_len = std.mem.readInt(u16, rec[18..20], .little);
        off += override_fixed_len;
        if (off + @as(usize, name_len) + path_len > crc_off) return error.NodeStateCorrupt;
        const store_name = bytes[off..][0..name_len];
        const p = bytes[off + name_len ..][0..path_len];
        off += @as(usize, name_len) + path_len;
        state.overrides[i] = Override.init(@intCast(slot), kind, store_name, rec[20..52].*, rec[52..84].*, get64(rec, 8), p) catch return error.NodeStateCorrupt;
        mask |= @as(u32, 1) << @intCast(slot);
    }
    if (off != crc_off) return error.NodeStateCorrupt;
    state.override_count = @intCast(count);
    if (state.path_adoption_pending & ~mask != 0) return error.NodeStateCorrupt;
    return state;
}

fn allZero(bytes: []const u8) bool {
    for (bytes) |b| if (b != 0) return false;
    return true;
}

/// `<main>-node` (or, with `new`, `<main>-node.new`).
pub fn pathOf(buffer: []u8, main_path: []const u8, new: bool) Error![:0]u8 {
    return std.fmt.bufPrintSentinel(buffer, "{s}{s}", .{ main_path, if (new) new_suffix else suffix }, 0) catch error.Io;
}

/// The node state of the set whose main file is `main_path`; null when the
/// file does not exist.
pub fn read(main_path: []const u8) Error!?State {
    var buffer: [max_path_bytes]u8 = undefined;
    const p = try pathOf(&buffer, main_path, false);
    const fd = os.open(p, .{}) catch |err| return if (err == error.NotFound) null else error.Io;
    defer os.close(fd);
    var bytes: [max_file_len + 1]u8 = undefined;
    var len: usize = 0;
    while (len < bytes.len) {
        const n = os.pread(fd, bytes[len..].ptr, bytes.len - len, len);
        if (n < 0) return error.Io;
        if (n == 0) break;
        len += @intCast(n);
    }
    if (cwal.hooks) {
        // Under the power-loss model: this process's unsynced writes too.
        const seen: usize = @intCast(@min(cwal.raw_file.seenSize(p, len), bytes.len));
        @memset(bytes[len..seen], 0);
        len = seen;
        cwal.raw_file.view(p, 0, bytes[0..len]);
    }
    return try decode(bytes[0..len]);
}

/// Replace the node state of the set whose main file is `main_path` with
/// `state`: write `<main>-node.new`, sync it, rename it over `<main>-node`,
/// sync the directory.
pub fn write(main_path: []const u8, state: *const State) Error!void {
    var bytes: [max_file_len]u8 = undefined;
    const encoded = bytes[0..encodedLen(state)];
    encode(state, encoded);
    var new_buffer: [max_path_bytes]u8 = undefined;
    const new = try pathOf(&new_buffer, main_path, true);
    var final_buffer: [max_path_bytes]u8 = undefined;
    const final = try pathOf(&final_buffer, main_path, false);
    // A leftover from a crashed write is never read.
    os.unlink(new) catch {};
    if (cwal.hooks and cwal.raw_file.failStep("raw-file-create")) return error.Io;
    const fd = os.open(new, .{ .access = .read_write, .create = true, .exclusive = true }) catch return error.Io;
    defer os.close(fd);
    if (cwal.hooks) cwal.raw_file.created(new);
    var held = false;
    if (cwal.hooks) {
        if (cwal.raw_file.failStep("raw-file-write")) {
            cwal.raw_file.writeFailed(new, 0, encoded);
            return error.Io;
        }
        held = cwal.raw_file.held(new, 0, encoded);
    }
    if (!held) repl_state.writeAll(fd, encoded, 0) catch return error.Io;
    // Test mutation: the new state is renamed in unsynced.
    if (!(cwal.hooks and cwal.fault.mutated("node-state-unsynced"))) {
        if (cwal.hooks) {
            if (cwal.raw_file.failStep("raw-file-sync")) {
                cwal.raw_file.syncFailed(new);
                return error.Io;
            }
            cwal.raw_file.syncing(new);
        }
        os.sync(fd, .full) catch return error.Io;
        if (cwal.hooks) cwal.raw_file.synced(new);
    }
    crashPoint("node-state-written");
    (if (cwal.hooks) cwal.raw_file.rename(new, final) else os.rename(new, final)) catch |err| return cwal.ioOrBusy(err);
    crashPoint("node-state-renamed");
    repl_state.syncDir(repl_state.parentOf(final)) catch return error.Io;
}

/// Remove `<main>-node` and a leftover `<main>-node.new`, then sync the
/// directory. Nothing if neither exists.
pub fn remove(main_path: []const u8) Error!void {
    var buffer: [max_path_bytes]u8 = undefined;
    os.unlink(try pathOf(&buffer, main_path, true)) catch {};
    const p = try pathOf(&buffer, main_path, false);
    os.unlink(p) catch |err| return if (err == error.NotFound) {} else error.Io;
    repl_state.syncDir(repl_state.parentOf(p)) catch return error.Io;
}

/// A crash point of the process-kill tests, as `repl_state.crashPoint`.
pub fn crashPoint(comptime name: []const u8) void {
    repl_state.crashPoint(name);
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
