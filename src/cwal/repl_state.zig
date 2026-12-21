//! The replication state file of a replication-enabled set (format 16, #358,
//! notes/zova-2.0-replication-design.md O4 option (c)).
//!
//! `<main>-repl/state` holds the durable state that decides whether WAL
//! frames may be reclaimed: per member, the Zova generation identity and the
//! last copied position (F15); the retained history range; the policy; and
//! the invalidation record (4.4). docs/replication-format.md specifies the
//! bytes.
//!
//! Durability:
//! - The file is two fixed slots of `slot_len` bytes, preallocated when it
//!   is created. A store writes the slot that does not hold the current
//!   state, with the next sequence number and a CRC-32C, and syncs it
//!   (`fdatasync`; `F_FULLFSYNC` on Darwin). A torn write leaves the older
//!   slot valid; a load takes the newest valid slot.
//! - Creation follows #302: the directory and the file are created, the file
//!   is written in full and synced, then the new directory and its parent
//!   are synced.
//! - A store is the step that permits WAL reclamation, so every archive file
//!   it depends on is synced first (`store`'s `archives`).
//!
//! Serialization: writers hold `flock(LOCK_EX)` on the state file across
//! load, modify and store (`lock`). flock locks belong to the open file
//! description, so two handles of one process exclude each other too.
//!
//! Recovery fails closed: no valid slot, or retained history that
//! contradicts the state (`checkHistory`), is `ReplicationStateCorrupt`.
//!
//! Normal commits never call this module: only copies, seals, membership
//! steps, invalidations, cuts and the retention steps (acknowledgements,
//! `forgetStandby`, option changes) store the state (#360, #361, #364).

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("cwal_sys");
const cwal = @import("cwal.zig");

/// A crash point of the source's process-kill tests (Gate A row A1,
/// src/replication_crash_tests.zig): a CWAL fault event, which
/// `CWAL_CRASH_AT` counts, and a point `CWAL_KILL` names. Nothing without
/// CWAL's test hooks.
pub fn crashPoint(comptime name: []const u8) void {
    if (!cwal.hooks) return;
    cwal.test_delay.point(name);
    cwal.test_delay.hit(name);
}

pub const Error = error{ Io, UnsupportedZovaVersion, ReplicationStateCorrupt };

pub const magic = "ZOVARSTA";
pub const format_version: u32 = 1;
pub const slot_len = 8192;
pub const file_len = 2 * slot_len;
pub const max_members = 31;
pub const member_len = 64;
pub const header_len = 128;
pub const crc_offset = slot_len - 4;
/// Registered standbys of the history's retention (#364).
pub const max_standbys = 32;
pub const standby_len = 128;
pub const max_standby_name = 64;
pub const standbys_offset = header_len + max_members * member_len;
/// The open set O at `durable_k` (#411, decisions 7.5 point 3): the
/// prepared transactions whose holds were in state 2 in that cut's
/// snapshot. A count, 4 bytes of zero, then the xids ascending.
pub const open_offset = standbys_offset + max_standbys * standby_len;
/// O is a subset of one snapshot's holds.
pub const max_open = cwal.max_holds;
pub const open_len = 8 + max_open * 16;
comptime {
    std.debug.assert(open_offset + open_len <= crc_offset);
    // The stored cap is the engine's: a different `max_holds` changes the
    // slot layout, which this assert makes a deliberate step.
    std.debug.assert(max_open == 8);
}
pub const dir_suffix = "-repl";
pub const file_name = "state";
/// The state file while `File.create` writes it.
pub const new_file_name = "state.new";

const crc32c = std.hash.crc.@"CRC-32/ISCSI";

pub const Policy = enum(u32) { invalidate = 0, retain = 1, backpressure = 2 };
/// `manual`: `remintHistory` gave up a valid history (#360 part 3).
pub const InvalidationReason = enum(u32) { none = 0, copy_lag = 1, retention = 2, discontinuity = 3, manual = 4 };
pub const MemberStatus = enum(u32) { absent = 0, bootstrapping = 1, streaming = 2 };
pub const SealKind = enum(u32) { none = 0, restart = 1, delete = 2 };

/// One member's position: the Zova generation identity (F15), not WAL salts.
pub const Member = struct {
    status: MemberStatus = .absent,
    seal: SealKind = .none,
    /// The member file's identity in this history; nonzero unless absent.
    incarnation: u64 = 0,
    /// Advanced under the gate for every new WAL generation.
    generation: u64 = 0,
    /// The last copied frame of `generation`.
    frame: u32 = 0,
    /// With `seal`: the frame the generation was sealed at.
    seal_frame: u32 = 0,
    /// Frames copied in this incarnation, through `frame`.
    cumulative: u64 = 0,
    /// The WAL salts of `generation` as last observed. Not an identity
    /// (an empty WAL reads as zero salts): they tell a live WAL that still
    /// is `generation` from one that is not.
    salts: [8]u8 = @splat(0),
    /// The cumulative WAL checksum of frame `frame` (its frame header bytes
    /// 16-23), zero when unknown: frames 1..`frame` are still the copied
    /// ones while the WAL holds it.
    checksum: [8]u8 = @splat(0),
    /// With `seal`: the salts of the sealed generation. While they differ
    /// from `salts`, the seal belongs to the previous generation, which a
    /// rebuilt wal-index may resume.
    seal_salts: [8]u8 = @splat(0),
};

pub const Invalidation = struct {
    reason: InvalidationReason,
    /// The member slot whose limit was hit.
    slot: u32,
    /// The last valid position k.
    k: u64,
    /// Unix seconds.
    time: i64,
};

/// A standby the history retains envelopes for (#364): named by the
/// caller. `registered_k` is where a bootstrap export registered it, a
/// retention floor only: it says nothing about what the standby received
/// or applied. `received_k`/`applied_k` are what the caller acknowledged;
/// 0 when nothing was.
pub const Standby = struct {
    /// 0: a free record.
    name_len: u32 = 0,
    name: [max_standby_name]u8 = @splat(0),
    registered_k: u64 = 0,
    received_k: u64 = 0,
    applied_k: u64 = 0,
    /// Nonzero: retention reclaimed envelopes this standby still needed;
    /// the history holds nothing before this k. The standby must bootstrap
    /// again (or be forgotten).
    expired_k: u64 = 0,
    /// Unix seconds of the last registration or acknowledgement.
    time: i64 = 0,

    pub fn used(self: *const Standby) bool {
        return self.name_len != 0;
    }

    pub fn nameSlice(self: *const Standby) []const u8 {
        return self.name[0..self.name_len];
    }

    /// The last envelope this standby no longer needs from the history:
    /// it holds everything up to it.
    pub fn floor(self: *const Standby) u64 {
        return @max(self.registered_k, self.received_k);
    }
};

pub const State = struct {
    history_id: [16]u8,
    policy: Policy = .invalidate,
    copy_lag_limit_bytes: u64 = 0,
    retention_limit_bytes: u64 = 0,
    /// The producer's minimum time between cuts, in milliseconds (#362).
    min_cut_interval_ms: u32 = 0,
    invalidation: ?Invalidation = null,
    /// The oldest retained envelope; `durable_k + 1` when none is retained.
    first_k: u64 = 1,
    /// The last envelope durable in the retained history (0: none yet).
    durable_k: u64 = 0,
    members: [max_members]Member = @splat(.{}),
    /// Bytes of the retained history's segment files, as of the last cut
    /// or retention step (#364).
    history_bytes: u64 = 0,
    /// The backpressure policy's retention gate (#364): the retained
    /// history is over the retention limit with segments that registered
    /// standbys still need. New write transactions fail with
    /// `ReplicationBackpressure` while it is set.
    retention_full: bool = false,
    standbys: [max_standbys]Standby = @splat(.{}),
    /// The open set at `durable_k` (#411), ascending, `open_count` used.
    open_count: u32 = 0,
    open: [max_open][16]u8 = @splat(@splat(0)),

    /// The open set's xids.
    pub fn openSet(state: *const State) []const [16]u8 {
        return state.open[0..state.open_count];
    }

    /// The record named `name`, if any.
    pub fn findStandby(state: *State, name: []const u8) ?*Standby {
        for (&state.standbys) |*sb| {
            if (sb.used() and std.mem.eql(u8, sb.nameSlice(), name)) return sb;
        }
        return null;
    }
};

/// Encode `state` as a slot with sequence number `seq`.
pub fn encodeSlot(state: *const State, seq: u64, out: *[slot_len]u8) void {
    @memset(out, 0);
    @memcpy(out[0..8], magic);
    put32(out, 8, format_version);
    put32(out, 12, slot_len);
    put64(out, 16, seq);
    @memcpy(out[24..40], &state.history_id);
    put32(out, 40, @backingInt(state.policy));
    put32(out, 44, state.min_cut_interval_ms);
    put64(out, 48, state.copy_lag_limit_bytes);
    put64(out, 56, state.retention_limit_bytes);
    if (state.invalidation) |inval| {
        put32(out, 64, 1);
        put32(out, 68, @backingInt(inval.reason));
        put32(out, 72, inval.slot);
        put64(out, 80, inval.k);
        put64(out, 88, @bitCast(inval.time));
    }
    put64(out, 96, state.first_k);
    put64(out, 104, state.durable_k);
    put64(out, 112, state.history_bytes);
    put32(out, 120, @intFromBool(state.retention_full));
    for (state.members, 0..) |member, index| {
        const off = header_len + index * member_len;
        put32(out, off, @backingInt(member.status));
        put32(out, off + 4, @backingInt(member.seal));
        put64(out, off + 8, member.incarnation);
        put64(out, off + 16, member.generation);
        put32(out, off + 24, member.frame);
        put32(out, off + 28, member.seal_frame);
        put64(out, off + 32, member.cumulative);
        @memcpy(out[off + 40 ..][0..8], &member.salts);
        @memcpy(out[off + 48 ..][0..8], &member.checksum);
        @memcpy(out[off + 56 ..][0..8], &member.seal_salts);
    }
    for (state.standbys, 0..) |sb, index| {
        if (!sb.used()) continue;
        const off = standbys_offset + index * standby_len;
        put32(out, off, sb.name_len);
        put64(out, off + 8, sb.registered_k);
        put64(out, off + 16, sb.received_k);
        put64(out, off + 24, sb.applied_k);
        put64(out, off + 32, sb.expired_k);
        put64(out, off + 40, @bitCast(sb.time));
        @memcpy(out[off + 64 ..][0..max_standby_name], &sb.name);
    }
    put32(out, open_offset, state.open_count);
    for (state.openSet(), 0..) |xid, i| @memcpy(out[open_offset + 8 + i * 16 ..][0..16], &xid);
    put32(out, crc_offset, crc32c.hash(out[0..crc_offset]));
    if (std.debug.runtime_safety) {
        const decoded = decodeSlot(out) catch unreachable;
        std.debug.assert(decoded.seq == seq);
    }
}

pub const Decoded = struct { seq: u64, state: State };
pub const Found = struct { index: u1, decoded: Decoded };

/// Decode one slot. A slot that does not start with `magic` (never written,
/// or torn before its header) or fails its CRC is `ReplicationStateCorrupt`;
/// another version is `UnsupportedZovaVersion`, checked before anything
/// after the version.
pub fn decodeSlot(bytes: *const [slot_len]u8) Error!Decoded {
    if (!std.mem.eql(u8, bytes[0..8], magic)) return error.ReplicationStateCorrupt;
    if (get32(bytes, 8) != format_version) return error.UnsupportedZovaVersion;
    if (get32(bytes, 12) != slot_len) return error.ReplicationStateCorrupt;
    if (crc32c.hash(bytes[0..crc_offset]) != get32(bytes, crc_offset)) return error.ReplicationStateCorrupt;
    const seq = get64(bytes, 16);
    if (seq == 0) return error.ReplicationStateCorrupt;
    var state: State = .{ .history_id = bytes[24..40].* };
    state.policy = enumFrom(Policy, get32(bytes, 40)) orelse return error.ReplicationStateCorrupt;
    state.min_cut_interval_ms = get32(bytes, 44);
    state.copy_lag_limit_bytes = get64(bytes, 48);
    state.retention_limit_bytes = get64(bytes, 56);
    switch (get32(bytes, 64)) {
        0 => if (!std.mem.allEqual(u8, bytes[68..96], 0)) return error.ReplicationStateCorrupt,
        1 => {
            const reason = enumFrom(InvalidationReason, get32(bytes, 68)) orelse return error.ReplicationStateCorrupt;
            if (reason == .none) return error.ReplicationStateCorrupt;
            const slot = get32(bytes, 72);
            if (slot >= max_members) return error.ReplicationStateCorrupt;
            state.invalidation = .{ .reason = reason, .slot = slot, .k = get64(bytes, 80), .time = @bitCast(get64(bytes, 88)) };
        },
        else => return error.ReplicationStateCorrupt,
    }
    if (get32(bytes, 76) != 0) return error.ReplicationStateCorrupt;
    state.first_k = get64(bytes, 96);
    state.durable_k = get64(bytes, 104);
    if (state.first_k == 0 or state.durable_k + 1 < state.first_k) return error.ReplicationStateCorrupt;
    state.history_bytes = get64(bytes, 112);
    state.retention_full = switch (get32(bytes, 120)) {
        0 => false,
        1 => true,
        else => return error.ReplicationStateCorrupt,
    };
    if (get32(bytes, 124) != 0) return error.ReplicationStateCorrupt;
    for (&state.members, 0..) |*member, index| {
        const off = header_len + index * member_len;
        member.* = .{
            .status = enumFrom(MemberStatus, get32(bytes, off)) orelse return error.ReplicationStateCorrupt,
            .seal = enumFrom(SealKind, get32(bytes, off + 4)) orelse return error.ReplicationStateCorrupt,
            .incarnation = get64(bytes, off + 8),
            .generation = get64(bytes, off + 16),
            .frame = get32(bytes, off + 24),
            .seal_frame = get32(bytes, off + 28),
            .cumulative = get64(bytes, off + 32),
            .salts = bytes[off + 40 ..][0..8].*,
            .checksum = bytes[off + 48 ..][0..8].*,
            .seal_salts = bytes[off + 56 ..][0..8].*,
        };
        if (member.status == .absent) {
            if (!std.mem.allEqual(u8, bytes[off .. off + member_len], 0)) return error.ReplicationStateCorrupt;
        } else if (member.incarnation == 0) return error.ReplicationStateCorrupt;
        if (member.seal == .none and (member.seal_frame != 0 or !std.mem.allEqual(u8, &member.seal_salts, 0))) return error.ReplicationStateCorrupt;
    }
    for (&state.standbys, 0..) |*sb, index| {
        const off = standbys_offset + index * standby_len;
        const record = bytes[off .. off + standby_len];
        const name_len = get32(bytes, off);
        if (name_len == 0) {
            if (!std.mem.allEqual(u8, record, 0)) return error.ReplicationStateCorrupt;
            continue;
        }
        if (name_len > max_standby_name) return error.ReplicationStateCorrupt;
        sb.* = .{
            .name_len = name_len,
            .name = bytes[off + 64 ..][0..max_standby_name].*,
            .registered_k = get64(bytes, off + 8),
            .received_k = get64(bytes, off + 16),
            .applied_k = get64(bytes, off + 24),
            .expired_k = get64(bytes, off + 32),
            .time = @bitCast(get64(bytes, off + 40)),
        };
        if (get32(bytes, off + 4) != 0 or !std.mem.allEqual(u8, record[48..64], 0)) return error.ReplicationStateCorrupt;
        if (!std.mem.allEqual(u8, sb.name[name_len..], 0)) return error.ReplicationStateCorrupt;
        if (sb.applied_k > sb.received_k or sb.received_k > state.durable_k or sb.registered_k > state.durable_k) return error.ReplicationStateCorrupt;
        if (sb.expired_k > state.durable_k + 1) return error.ReplicationStateCorrupt;
        for (state.standbys[0..index]) |other| {
            if (other.used() and std.mem.eql(u8, other.nameSlice(), sb.nameSlice())) return error.ReplicationStateCorrupt;
        }
    }
    const count = get32(bytes, open_offset);
    if (count > max_open or get32(bytes, open_offset + 4) != 0) return error.ReplicationStateCorrupt;
    state.open_count = count;
    for (0..count) |i| {
        const xid = bytes[open_offset + 8 + i * 16 ..][0..16].*;
        state.open[i] = xid;
        if (cwal.hooks and cwal.fault.mutated("open-set-decode-lax")) continue;
        // No all-zero id; ascending, so no duplicate.
        if (std.mem.allEqual(u8, &xid, 0)) return error.ReplicationStateCorrupt;
        if (i > 0 and std.mem.order(u8, &state.open[i - 1], &xid) != .lt) return error.ReplicationStateCorrupt;
    }
    if (!std.mem.allEqual(u8, bytes[open_offset + 8 + count * 16 .. crc_offset], 0)) return error.ReplicationStateCorrupt;
    return .{ .seq = seq, .state = state };
}

/// The newest valid slot of a whole file. Fails closed: no valid slot is
/// `ReplicationStateCorrupt`, and either slot in another version is
/// `UnsupportedZovaVersion` (a newer build wrote it).
pub fn decodeFile(bytes: *const [file_len]u8) Error!Found {
    var best: ?Found = null;
    for ([_]u1{ 0, 1 }) |index| {
        const slot: *const [slot_len]u8 = bytes[@as(usize, index) * slot_len ..][0..slot_len];
        const decoded = decodeSlot(slot) catch |err| switch (err) {
            error.ReplicationStateCorrupt => continue,
            else => return err,
        };
        if (best) |b| {
            if (b.decoded.seq == decoded.seq) return error.ReplicationStateCorrupt;
            if (b.decoded.seq > decoded.seq) continue;
        }
        best = .{ .index = index, .decoded = decoded };
    }
    return best orelse error.ReplicationStateCorrupt;
}

/// What the retained history holds, as its owner (#360, #363) reads it from
/// its segment files (docs/replication-format.md).
pub const Retained = struct {
    history_id: [16]u8,
    /// The first retained envelope.
    first_k: u64,
    /// The last valid envelope; `first_k - 1` when none is retained.
    last_k: u64,
};

/// Check the recovered state against the retained history, failing closed
/// on a contradiction:
/// - another history id;
/// - history the state records as durable but the archive no longer holds
///   (`last_k < durable_k`), or that it records as retained but the archive
///   pruned (`first_k` later than the state's).
/// Envelopes past `durable_k` are not a contradiction: a crash between the
/// archive's sync and the state store leaves them, the state never let the
/// WAL frames go, and the owner truncates them back to `durable_k`.
pub fn checkHistory(state: *const State, retained: Retained) Error!void {
    if (!std.mem.eql(u8, &state.history_id, &retained.history_id)) return error.ReplicationStateCorrupt;
    if (retained.last_k < state.durable_k) return error.ReplicationStateCorrupt;
    if (state.durable_k >= state.first_k and retained.first_k > state.first_k) return error.ReplicationStateCorrupt;
}

/// The open state file of one handle.
pub const File = struct {
    fd: c_int,
    /// The slot holding the state of the last `load`, and its sequence.
    current: u1 = 0,
    seq: u64 = 0,
    locked: bool = false,
    loaded: bool = false,
    /// Set by a failed `store`: the slot it wrote may be visible to other
    /// handles (in the page cache) without being durable, and after a failed
    /// sync the kernel may have dropped the error. This handle refuses every
    /// further store; the caller closes it and opens and loads a new one.
    poisoned: bool = false,
    /// Test builds: the next store skips its sync (the `remint-in-before-sync`
    /// mutation, #489).
    unsynced_once: bool = false,
    /// Test observation of `store`'s sync order.
    trace: ?*const fn (Event) void = null,
    /// Test fault injection: `store` fails with `Io` right after this event.
    fail_after: ?Event = null,
    /// Test fault injection: `store` fails with `Io` before it writes the
    /// slot (after any archive sync), so the stored state is not durable.
    fail_before_write: bool = false,
    /// Test builds: the file's path, for CWAL's fault model (`writeSlot`).
    path: if (cwal.hooks) ?[:0]u8 else void = if (cwal.hooks) null else {},
    /// The bytes the last decoding `load` read, and what they decode to
    /// (#601): a `load` that reads the same bytes again returns that state
    /// without decoding them. A `store` drops it.
    decoded_bytes: [file_len]u8 = undefined,
    decoded_state: State = undefined,
    decoded: bool = false,

    pub const Event = enum { archive_synced, state_written, state_synced };

    /// Create `<main>-repl/state` with `initial` as its first state. The
    /// directory must not exist yet. Follows #302: the file is written in
    /// full and synced as `state.new`, then renamed to `state`, then the new
    /// directory and its parent are synced. `state` is the commit point of
    /// an enable (cwal_set.zig `replicationLayout`), so it never exists
    /// without its whole first state (#369 A2); a `-repl` without it is an
    /// interrupted enable.
    pub fn create(main_path: []const u8, initial: *const State) Error!void {
        var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}" ++ dir_suffix, .{main_path}, 0) catch return error.Io;
        // Test builds: each step is a fault event with an injectable
        // failure, and the power-loss model holds the write until the
        // file's sync and each new entry until its directory's sync
        // (cwal.zig `raw_file`, #369 A2).
        if (cwal.hooks) {
            if (cwal.raw_file.mkdir(dir) != 0) return error.Io;
        } else if (std.c.mkdir(dir.ptr, 0o755) != 0) return error.Io;
        crashPoint("repl-state-dir-created");
        var final_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const final = std.fmt.bufPrintSentinel(&final_buf, "{s}/" ++ file_name, .{dir}, 0) catch return error.Io;
        // Test mutation: create the file in place, as before #369 A2.
        const in_place = cwal.hooks and cwal.fault.mutated("repl-state-in-place-create");
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = if (in_place) final else std.fmt.bufPrintSentinel(&path_buf, "{s}/" ++ new_file_name, .{dir}, 0) catch return error.Io;
        if (cwal.hooks and cwal.raw_file.failStep("raw-file-create")) return error.Io;
        const fd = libc.open(path.ptr, sys.O_RDWR | sys.O_CREAT | sys.O_EXCL | sys.O_CLOEXEC, 0o644);
        if (fd < 0) return error.Io;
        defer _ = sys.close(fd);
        if (cwal.hooks) cwal.raw_file.created(path);
        crashPoint("repl-state-file-created");
        var bytes: [file_len]u8 = @splat(0);
        encodeSlot(initial, 1, bytes[0..slot_len]);
        var held = false;
        if (cwal.hooks) {
            if (cwal.raw_file.failStep("raw-file-write")) {
                cwal.raw_file.writeFailed(path, 0, &bytes);
                return error.Io;
            }
            held = cwal.raw_file.held(path, 0, &bytes);
        }
        if (!held) try writeAll(fd, &bytes, 0);
        crashPoint("repl-state-file-written");
        if (cwal.hooks) {
            if (cwal.raw_file.failStep("raw-file-sync")) {
                cwal.raw_file.syncFailed(path);
                return error.Io;
            }
            cwal.raw_file.syncing(path);
        }
        // A new file: fsync, not fdatasync, so its size reaches the disk.
        if (syncDurably(fd, .full) != 0) return error.Io;
        if (cwal.hooks) cwal.raw_file.synced(path);
        if (!in_place) {
            const rc = if (cwal.hooks) cwal.raw_file.rename(path, final) else sys.rename(path.ptr, final.ptr);
            if (rc != 0) return error.Io;
        }
        try syncDir(dir);
        try syncDir(parentOf(dir));
    }

    pub fn open(main_path: []const u8) Error!File {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "{s}" ++ dir_suffix ++ "/" ++ file_name, .{main_path}, 0) catch return error.Io;
        const fd = libc.open(path.ptr, sys.O_RDWR | sys.O_CLOEXEC, 0);
        if (fd < 0) return error.Io;
        var file: File = .{ .fd = fd };
        if (cwal.hooks) file.path = std.heap.c_allocator.dupeSentinel(u8, path, 0) catch null;
        return file;
    }

    pub fn close(self: *File) void {
        if (self.locked) self.unlock();
        _ = sys.close(self.fd);
        self.fd = -1;
        if (cwal.hooks) if (self.path) |p| {
            std.heap.c_allocator.free(p);
            self.path = null;
        };
    }

    /// Take the state lock. `block = false` for a caller that must not wait
    /// while SQLite holds its locks (the gate): false if another holder has
    /// it.
    pub fn lock(self: *File, block: bool) Error!bool {
        std.debug.assert(!self.locked);
        while (sys.flock(self.fd, sys.LOCK_EX | if (block) @as(c_int, 0) else sys.LOCK_NB) != 0) {
            const errno = std.c._errno().*;
            if (errno == sys.EINTR) continue;
            if (!block and errno == sys.EWOULDBLOCK) return false;
            return error.Io;
        }
        self.locked = true;
        self.loaded = false;
        return true;
    }

    pub fn unlock(self: *File) void {
        std.debug.assert(self.locked);
        _ = sys.flock(self.fd, sys.LOCK_UN);
        self.locked = false;
        self.loaded = false;
    }

    /// Read the current state. Fails closed (`decodeFile`). Bytes equal to
    /// those of the last decoding load decode to the same state, slot and
    /// sequence, so they are not decoded again (#601: a commit token loads
    /// the state on every call, and most calls find it unchanged).
    pub fn load(self: *File) Error!State {
        var bytes: [file_len]u8 = undefined;
        try self.readSlots(&bytes, 0);
        // Test mutation: the last decoded state, whatever the bytes.
        const stale = cwal.hooks and cwal.fault.mutated("repl-state-stale-decode");
        if (self.decoded and (stale or std.mem.eql(u8, &bytes, &self.decoded_bytes))) {
            self.loaded = self.locked;
            return self.decoded_state;
        }
        self.decoded = false;
        const found = try decodeFile(&bytes);
        self.current = found.index;
        self.seq = found.decoded.seq;
        self.loaded = self.locked;
        self.decoded_bytes = bytes;
        self.decoded_state = found.decoded.state;
        self.decoded = true;
        return found.decoded.state;
    }

    /// Make the slot of the last `load` durable. It may be one a failed store
    /// left or whose writer died before its sync: visible, but a power loss
    /// can bring the older slot back (#493). The slot is written again before
    /// the sync, because after a failed sync the kernel may hold its pages as
    /// clean. The bytes do not change, so a torn write leaves what was there.
    /// Needs the lock, held since the `load`. A failure poisons this handle.
    pub fn settle(self: *File) Error!void {
        std.debug.assert(self.locked and self.loaded);
        if (self.poisoned) return error.Io;
        errdefer self.poisoned = true;
        const offset = @as(u64, self.current) * slot_len;
        var bytes: [slot_len]u8 = undefined;
        try self.readSlots(&bytes, offset);
        if (!(cwal.hooks and cwal.fault.mutated("repl-state-not-rewritten"))) try self.writeSlot(&bytes, offset, "repl-state-rewrite");
        crashPoint("repl-state_rewritten");
        if (!(cwal.hooks and cwal.fault.mutated("repl-state-not-resynced"))) try self.syncSlot("repl-state-resync");
    }

    /// Store `state` as the next state. Needs the lock, held since the
    /// `load` this state was derived from. Every fd in `archives` (history
    /// the new state records as durable) is synced first: a state that
    /// permits WAL reclamation never reaches the disk before its archive.
    /// Any failure poisons this handle (`poisoned`).
    pub fn store(self: *File, state: *const State, archives: []const c_int) Error!void {
        std.debug.assert(self.locked and self.loaded);
        if (self.poisoned) return error.Io;
        errdefer self.poisoned = true;
        self.decoded = false;
        for (archives) |archive| {
            // Test builds: the archive cell's hooks (#369 A2). The
            // mutation stores the state over unsynced records.
            if (!(cwal.hooks and cwal.fault.mutated("archive-unsynced-store"))) {
                if (cwal.hooks and !cwal.raw_file.Cell("archive").syncing(archive)) return error.Io;
                if (syncDurably(archive, .data) != 0) return error.Io;
                if (cwal.hooks) cwal.raw_file.Cell("archive").synced(archive);
            }
            try self.reached(.archive_synced);
        }
        const next: u1 = self.current ^ 1;
        var bytes: [slot_len]u8 = undefined;
        encodeSlot(state, self.seq + 1, &bytes);
        crashPoint("repl-state-write");
        if (self.fail_before_write) return error.Io;
        try self.writeSlot(&bytes, @as(u64, next) * slot_len, "repl-state-write");
        try self.reached(.state_written);
        // Test builds: the store ends here, as if its writer had died.
        if (cwal.hooks and cwal.fault.shouldFail("repl-state-unsynced")) return error.Io;
        if (cwal.hooks and self.unsynced_once) self.unsynced_once = false else try self.syncSlot("repl-state-sync");
        try self.reached(.state_synced);
        self.current = next;
        self.seq += 1;
    }

    fn reached(self: *File, event: Event) Error!void {
        switch (event) {
            inline else => |e| crashPoint("repl-" ++ @tagName(e)),
        }
        if (self.trace) |t| t(event);
        if (self.fail_after == event) return error.Io;
    }

    /// Read from the file, as every handle sees it.
    fn readSlots(self: *File, bytes: []u8, offset: u64) Error!void {
        try readAll(self.fd, bytes, offset);
        if (cwal.hooks) if (self.path) |p| cwal.raw_file.view(p, offset, bytes);
    }

    /// Write a slot. Test builds: `CWAL_FAIL_TAG=<tag>` fails it after a
    /// torn prefix, and the power-loss model holds it until the
    /// sync (#361 A2).
    fn writeSlot(self: *File, bytes: []const u8, offset: u64, tag: []const u8) Error!void {
        if (cwal.hooks) if (self.path) |p| {
            if (cwal.fault.shouldFail(tag)) {
                cwal.raw_file.writeFailed(p, offset, bytes);
                return error.Io;
            }
            if (cwal.raw_file.held(p, offset, bytes)) return;
        };
        try writeAll(self.fd, bytes, offset);
    }

    /// Sync the written slot. Test builds: `CWAL_FAIL_TAG=<tag>` fails it, and the power-loss model counts the slot durable only
    /// after it.
    fn syncSlot(self: *File, tag: []const u8) Error!void {
        if (cwal.hooks) if (self.path) |p| {
            if (cwal.fault.shouldFail(tag)) {
                cwal.raw_file.syncFailed(p);
                return error.Io;
            }
            cwal.raw_file.syncing(p);
        };
        if (syncDurably(self.fd, .data) != 0) return error.Io;
        if (cwal.hooks) if (self.path) |p| cwal.raw_file.synced(p);
    }
};

/// Darwin's fsync does not flush the drive cache; F_FULLFSYNC does, with
/// fsync as the fallback for a filesystem without it (as `cwal.zig`).
const full_fsync = builtin.os.tag.isDarwin();

pub fn syncDurably(fd: c_int, kind: enum { data, full }) c_int {
    if (full_fsync) {
        if (sys.fcntl(fd, sys.F_FULLFSYNC, @as(c_int, 0)) == 0) return 0;
        return sys.fsync(fd);
    } else return switch (kind) {
        .data => std.c.fdatasync(fd),
        .full => sys.fsync(fd),
    };
}

pub fn syncDir(path: [:0]const u8) Error!void {
    const fd = libc.open(path.ptr, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
    if (fd < 0) return error.Io;
    defer _ = sys.close(fd);
    if (cwal.hooks and cwal.raw_file.failStep("raw-dir-sync")) return error.Io;
    if (syncDurably(fd, .full) != 0) return error.Io;
    if (cwal.hooks) cwal.raw_file.dirSynced(path);
}

/// `path`'s parent directory, NUL-terminated in place of the last separator,
/// or "." for a bare name.
pub fn parentOf(path: [:0]u8) [:0]const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return ".";
    if (slash == 0) return "/";
    path[slash] = 0;
    return path[0..slash :0];
}

pub fn writeAll(fd: c_int, bytes: []const u8, offset: u64) Error!void {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = libc.pwrite(fd, bytes[done..].ptr, bytes.len - done, offset + done);
        if (n < 0) {
            if (std.c._errno().* == sys.EINTR) continue;
            return error.Io;
        }
        if (n == 0) return error.Io;
        done += @intCast(n);
    }
}

fn readAll(fd: c_int, bytes: []u8, offset: u64) Error!void {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = libc.pread(fd, bytes[done..].ptr, bytes.len - done, offset + done);
        if (n < 0) {
            if (std.c._errno().* == sys.EINTR) continue;
            return error.Io;
        }
        // A short file was not created by `create`: fail closed.
        if (n == 0) return error.ReplicationStateCorrupt;
        done += @intCast(n);
    }
}

/// The libc functions that Zig's std declares as well go through `std.c`,
/// as in `cwal.zig`: generated C must not declare one function twice.
pub const libc = struct {
    pub fn open(path: [*:0]const u8, flags: c_int, mode: c_uint) c_int {
        return std.c.open(path, @bitCast(@as(@Int(.unsigned, @bitSizeOf(std.c.O)), @intCast(flags))), mode);
    }

    pub fn pread(fd: c_int, buf: [*]u8, len: usize, offset: u64) isize {
        return std.c.pread(fd, buf, len, @intCast(offset));
    }

    pub fn pwrite(fd: c_int, buf: [*]const u8, len: usize, offset: u64) isize {
        return std.c.pwrite(fd, buf, len, @intCast(offset));
    }
};

fn enumFrom(comptime T: type, value: u32) ?T {
    return std.enums.fromInt(T, value);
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
