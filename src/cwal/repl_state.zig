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
//! steps and invalidations store the state (#360, #361).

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
pub const dir_suffix = "-repl";
pub const file_name = "state";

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
    if (!std.mem.allEqual(u8, bytes[112..header_len], 0)) return error.ReplicationStateCorrupt;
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
    if (!std.mem.allEqual(u8, bytes[header_len + max_members * member_len .. crc_offset], 0)) return error.ReplicationStateCorrupt;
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
    /// Test observation of `store`'s sync order.
    trace: ?*const fn (Event) void = null,
    /// Test fault injection: `store` fails with `Io` right after this event.
    fail_after: ?Event = null,
    /// Test builds: the file's path, for CWAL's fault model (`writeSlot`).
    path: if (cwal.hooks) ?[:0]u8 else void = if (cwal.hooks) null else {},

    pub const Event = enum { archive_synced, state_written, state_synced };

    /// Create `<main>-repl/state` with `initial` as its first state. The
    /// directory must not exist yet. Follows #302: create, write in full,
    /// sync the file, then sync the new directory and its parent.
    pub fn create(main_path: []const u8, initial: *const State) Error!void {
        var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}" ++ dir_suffix, .{main_path}, 0) catch return error.Io;
        if (std.c.mkdir(dir.ptr, 0o755) != 0) return error.Io;
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/" ++ file_name, .{dir}, 0) catch return error.Io;
        const fd = libc.open(path.ptr, sys.O_RDWR | sys.O_CREAT | sys.O_EXCL | sys.O_CLOEXEC, 0o644);
        if (fd < 0) return error.Io;
        defer _ = sys.close(fd);
        var bytes: [file_len]u8 = @splat(0);
        encodeSlot(initial, 1, bytes[0..slot_len]);
        try writeAll(fd, &bytes, 0);
        // A new file: fsync, not fdatasync, so its size reaches the disk.
        if (syncDurably(fd, .full) != 0) return error.Io;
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

    /// Read the current state. Fails closed (`decodeFile`).
    pub fn load(self: *File) Error!State {
        var bytes: [file_len]u8 = undefined;
        try readAll(self.fd, &bytes, 0);
        const found = try decodeFile(&bytes);
        self.current = found.index;
        self.seq = found.decoded.seq;
        self.loaded = self.locked;
        return found.decoded.state;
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
        for (archives) |archive| {
            if (syncDurably(archive, .data) != 0) return error.Io;
            try self.reached(.archive_synced);
        }
        const next: u1 = self.current ^ 1;
        var bytes: [slot_len]u8 = undefined;
        encodeSlot(state, self.seq + 1, &bytes);
        crashPoint("repl-state-write");
        try self.writeSlot(&bytes, @as(u64, next) * slot_len);
        try self.reached(.state_written);
        try self.syncSlot();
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

    /// Write a slot. Test builds: `CWAL_FAIL_TAG=repl-state-write` fails it
    /// after a torn prefix, and the power-loss model holds it until the
    /// sync (#361 A2).
    fn writeSlot(self: *File, bytes: []const u8, offset: u64) Error!void {
        if (cwal.hooks) if (self.path) |p| {
            if (cwal.fault.shouldFail("repl-state-write")) {
                cwal.raw_file.writeFailed(p, offset, bytes);
                return error.Io;
            }
            if (cwal.raw_file.held(p, offset, bytes)) return;
        };
        try writeAll(self.fd, bytes, offset);
    }

    /// Sync the written slot. Test builds: `CWAL_FAIL_TAG=repl-state-sync`
    /// fails it, and the power-loss model counts the slot durable only
    /// after it.
    fn syncSlot(self: *File) Error!void {
        if (cwal.hooks) if (self.path) |p| {
            if (cwal.fault.shouldFail("repl-state-sync")) {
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

fn syncDurably(fd: c_int, kind: enum { data, full }) c_int {
    if (full_fsync) {
        if (sys.fcntl(fd, sys.F_FULLFSYNC, @as(c_int, 0)) == 0) return 0;
        return sys.fsync(fd);
    } else return switch (kind) {
        .data => std.c.fdatasync(fd),
        .full => sys.fsync(fd),
    };
}

fn syncDir(path: [:0]const u8) Error!void {
    const fd = libc.open(path.ptr, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
    if (fd < 0) return error.Io;
    defer _ = sys.close(fd);
    if (syncDurably(fd, .full) != 0) return error.Io;
}

/// `path`'s parent directory, NUL-terminated in place of the last separator,
/// or "." for a bare name.
fn parentOf(path: [:0]u8) [:0]const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return ".";
    if (slash == 0) return "/";
    path[slash] = 0;
    return path[0..slash :0];
}

fn writeAll(fd: c_int, bytes: []const u8, offset: u64) Error!void {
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
const libc = struct {
    fn open(path: [*:0]const u8, flags: c_int, mode: c_uint) c_int {
        return std.c.open(path, @bitCast(@as(@Int(.unsigned, @bitSizeOf(std.c.O)), @intCast(flags))), mode);
    }

    fn pread(fd: c_int, buf: [*]u8, len: usize, offset: u64) isize {
        return std.c.pread(fd, buf, len, @intCast(offset));
    }

    fn pwrite(fd: c_int, buf: [*]const u8, len: usize, offset: u64) isize {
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
