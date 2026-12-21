//! The source history of a replication-enabled set (#360, RW4;
//! notes/zova-2.0-replication-design.md 4.1, notes/replication-source-history-360.md).
//!
//! Every committed WAL frame of a streaming member is copied into the
//! member's archive (`<main>-repl/archive-<slot>`) before SQLite may
//! overwrite or delete it. The replication state file (`repl_state.zig`)
//! records, per member, how far the archive goes and in which Zova WAL
//! generation (F15); the archive is synced before every state store that
//! records it (P-S1).
//!
//! Generations. WAL salts are not an identity (report 3.5): a member's
//! generation is a counter in the state, advanced when a live WAL with
//! other salts is adopted. A new generation is continuous (P-S4) only if
//! - the current one is sealed at its last copied frame and no handle saw
//!   a frame past the seal (`Shared.seen`), or
//! - the current one is empty: no frame copied or seen in it, or
//! - the live WAL is the sealed previous generation again, at or past its
//!   seal (a rebuilt wal-index drops a restart that wrote no frame yet):
//!   it is resumed.
//! Any other generation change is a discontinuity: recorded durably in the
//! state (reason `discontinuity`) before anything continues, and reported
//! as `ReplicationHistoryDiscontinuity` until a re-mint (F10).
//!
//! The gate (G1, F4, F16). SQLite restarts or truncates a WAL only after it
//! takes the read-slot range lock (4, 4) EXCLUSIVE. `gate` allows that only
//! when every frame of the live WAL is copied, and seals the generation at
//! that frame first; `closeAllows` does the same for the last close, which
//! deletes the WAL; `beforeRestart` copies before a RESTART or TRUNCATE
//! checkpoint so that the checkpoint can be refused at once, before SQLite
//! is called, instead of after its busy timeout. Every error in these
//! paths refuses, unless the history is already invalidated (report 3.3).
//!
//! Normal commits do no durable work here: `postCommit` raises the shared
//! seen watermark with one atomic operation, and stores the state only for
//! the first commit of a new generation (its adoption).

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("cwal_sys");
const c = @import("sqlite_c");
const repl_state = @import("repl_state.zig");
const cwal = @import("cwal.zig");
const repl_history = @import("repl_history.zig");

pub const max_members = repl_state.max_members;
pub const Policy = repl_state.Policy;

pub const Error = error{
    Io,
    UnsupportedZovaVersion,
    ReplicationStateCorrupt,
    ReplicationHistoryDiscontinuity,
    /// The history was invalidated for another reason than a
    /// discontinuity: no envelope follows its last valid one.
    ReplicationHistoryInvalidated,
    /// The envelope is older than the oldest retained one.
    ReplicationHistoryUnavailable,
    /// The request names another history.
    ReplicationHistoryMismatch,
    /// The envelope is not cut yet.
    ReplicationEnvelopeNotReady,
    /// A retention request out of range (#364): an acknowledgement past the
    /// last cut or with applied past received, a standby name of 0 or more
    /// than `repl_state.max_standby_name` bytes, or a new name when
    /// `repl_state.max_standbys` are registered.
    InvalidArgument,
};

/// The shared page's replication fields (`cwal.zig` `SnapPage.repl`, layout
/// 7). Volatile: an opener that is alone resets them with the page.
pub const Shared = extern struct {
    /// Commits published since the page was reset; a waiter for new history
    /// waits for it to pass the value it last saw (#362).
    commit_seq: u64,
    /// Handles waiting for `commit_seq` to change (#362).
    waiters: u32,
    reserved: u32,
    /// Per slot, the highest frame any handle has seen in the slot's
    /// current generation: `seenTag(salts) << 32 | frame`. A handle raises
    /// it only while its live salts give the same tag; adopting a
    /// generation resets it. Zero after a page reset.
    seen: [max_members]u64,
    /// Frames and bytes copied since the page was reset (diagnostics).
    copied_frames: u64,
    copied_bytes: u64,
    /// A standby (#363): the envelope its applier's last commit applied,
    /// stored in the page update that closes that commit's windows, so a
    /// handle that sees the commit's membership generation sees it too. 0
    /// after a reset; readers then take the apply record's.
    standby_applied_k: u64,
    /// Per slot, its copied position as of the last stored state:
    /// `seenTag(salts) << 32 | frame` (#361). Read without the state lock
    /// by the write gate's copy-lag check (`backpressured`).
    copied: [max_members]u64,
    /// Slots whose copy lag the write gate checks: streaming members of a
    /// history that is not invalidated.
    gated: u32,
    /// The history's `repl_state.Policy`, as of the last stored state.
    policy: u32,
    /// The copy-lag limit in bytes; 0: none.
    copy_lag_limit: u64,
    /// 1 while the backpressure policy holds new write transactions for
    /// retention (#364): `repl_state.State.retention_full` of the last
    /// stored state, rebuilt from it by `publish` when the page is reset.
    retention_full: u32,
    /// The low half of the sequence of the state slot known to be durable
    /// (#493); 0: none known (a reset page). Set under the state lock, after
    /// a slot's sync only. A handle that loads a slot of another sequence
    /// makes it durable before it relies on it (`loadDurable`). Equality,
    /// not order: a value an earlier history left in the page never covers
    /// a later slot, because every store follows a load that replaced it.
    synced_seq: u32,
    /// The history the cut announcement belongs to (#411): `history_id`
    /// of the last published state. Changes only while one handle has the
    /// set (enable, re-mint).
    cut_history: [16]u8,
    /// The highest cut number announced (#411): a cut stores its k here
    /// under the snap page lock before it takes its snapshot, and
    /// `publish` raises it to `durable_k`. A hold installed or released
    /// under the same lock is in the snapshot of every cut numbered above
    /// it, so its token names `cut_k + 1`.
    cut_k: u64,
    /// The highest token k handed out for a prepare or a resolution
    /// (#411). The producer cuts while it is above `durable_k`, even when
    /// nothing else changed: a token may name the cut after one that
    /// already contains its change (a cut that failed and was taken again
    /// under its number), and a wait on it must still end.
    want_k: u64,
    /// Bootstrap export pins (#414): per pin slot, the floor (the k of the
    /// export's cut) of the export that holds it, 0 when free. An export
    /// owns slot i while it holds the OFD lock on byte `exportPinByte(i)`
    /// of the producer lease file; a nonzero floor whose byte no
    /// description holds is a dead export's, reclaimed under the history
    /// lock. Written and read under the history lock, except an owner's
    /// own release, which zeroes the floor before it drops the byte.
    export_pins: [max_export_pins]u64,
};

/// Exports that may run at once on one history (#414).
pub const max_export_pins = 8;

/// The byte of the producer lease file (`producer_lease_name`) whose OFD
/// lock owns export pin slot `i`; byte 0 is the producer's lease.
pub fn exportPinByte(i: usize) i64 {
    return 1 + @as(i64, @intCast(i));
}

comptime {
    std.debug.assert(@offsetOf(Shared, "standby_applied_k") == 280);
    std.debug.assert(@offsetOf(Shared, "copied") == 288);
    std.debug.assert(@offsetOf(Shared, "gated") == 536);
    std.debug.assert(@offsetOf(Shared, "policy") == 540);
    std.debug.assert(@offsetOf(Shared, "copy_lag_limit") == 544);
    std.debug.assert(@offsetOf(Shared, "retention_full") == 552);
    std.debug.assert(@offsetOf(Shared, "cut_history") == 560);
    std.debug.assert(@offsetOf(Shared, "cut_k") == 576);
    std.debug.assert(@offsetOf(Shared, "want_k") == 584);
    std.debug.assert(@offsetOf(Shared, "export_pins") == 592);
    std.debug.assert(@sizeOf(Shared) == 656);
}

/// The bytes a copy lag of `frames` frames stands for: what copying them
/// adds to the archive.
pub fn lagBytes(frames: u64, page_size: u32) u64 {
    return frames * (record_header_len + @as(u64, page_size));
}

/// Whether the history's policy is backpressure with a copy-lag limit or
/// a full retention: the write gate's cheap check before it reads the
/// live WAL.
pub fn backpressureArmed(shared: *const Shared) bool {
    return @atomicLoad(u32, &shared.policy, .seq_cst) == @backingInt(repl_state.Policy.backpressure) and
        (@atomicLoad(u64, &shared.copy_lag_limit, .seq_cst) != 0 or @atomicLoad(u32, &shared.retention_full, .seq_cst) != 0);
}

/// The backpressure policy's write gate (#361, #364): whether a write
/// transaction on slot s must fail with `ReplicationBackpressure`, because
/// the retained history is full (`retention_full`) or the committed frames
/// of `live` not yet copied reach the copy-lag limit. Lock-free: reads the
/// shared page only.
pub fn backpressured(shared: *const Shared, s: usize, live: Live) bool {
    if (!backpressureArmed(shared)) return false;
    if (@atomicLoad(u32, &shared.gated, .seq_cst) & (@as(u32, 1) << @intCast(s)) == 0) return false;
    if (@atomicLoad(u32, &shared.retention_full, .seq_cst) != 0) return true;
    const limit = @atomicLoad(u64, &shared.copy_lag_limit, .seq_cst);
    if (limit == 0) return false;
    const v = @atomicLoad(u64, &shared.copied[s], .seq_cst);
    // Another generation than the copied one: every frame of it is new.
    const frames: u32 = if (@as(u32, @intCast(v >> 32)) == seenTag(live.salts)) live.mx -| @as(u32, @truncate(v)) else live.mx;
    return lagBytes(frames, live.page_size) >= limit;
}

// ---------------------------------------------------------------------
// Commit wake-up (#362)
// ---------------------------------------------------------------------

/// The 32-bit word of `commit_seq` a futex waits on: its low half.
fn seqWord(shared: *Shared) *u32 {
    const words: *[2]u32 = @ptrCast(&shared.commit_seq);
    return &words[if (builtin.cpu.arch.endian() == .little) 0 else 1];
}

/// Raise `*p` to `v` if it is lower. A compare-and-swap loop, not
/// `@atomicRmw(.Max)`: generated C lowers that to `__atomic_fetch_max`,
/// which GCC does not have.
pub fn atomicMax(p: *u64, v: u64) void {
    var cur = @atomicLoad(u64, p, .seq_cst);
    while (cur < v) cur = @cmpxchgWeak(u64, p, cur, v, .seq_cst, .seq_cst) orelse return;
}

/// After a commit (SQLite's WAL hook): bump `commit_seq`, and wake the
/// producer only when it registered as waiting. One atomic add and one
/// load otherwise.
pub fn notifyCommit(shared: *Shared) void {
    _ = @atomicRmw(u64, &shared.commit_seq, .Add, 1, .seq_cst);
    if (@atomicLoad(u32, &shared.waiters, .seq_cst) == 0) return;
    if (@atomicRmw(u32, &shared.waiters, .Xchg, 0, .seq_cst) == 0) return;
    wakeWord(seqWord(shared));
}

pub fn commitSeq(shared: *const Shared) u64 {
    return @atomicLoad(u64, &shared.commit_seq, .seq_cst);
}

/// Sleep until `commit_seq` passes `seen`, a `notifyCommit` wakes this
/// waiter, or `timeout_ns` passes; spurious returns are possible. Without
/// a cross-process wait primitive (no CWAL target today: CWAL runs on
/// Linux and macOS) it sleeps `poll_ns` at most: bounded polling.
pub fn waitCommit(shared: *Shared, seen: u64, timeout_ns: u64, poll_ns: u64) void {
    @atomicStore(u32, &shared.waiters, 1, .seq_cst);
    if (commitSeq(shared) != seen) return;
    if (has_wait_primitive) {
        waitWord(seqWord(shared), @truncate(seen), timeout_ns);
    } else sleepNs(@min(timeout_ns, poll_ns));
}

/// Wake every waiter of `commit_seq` without a commit: a producer's stop.
/// Bumps the sequence first, so a waiter that has not slept yet does not.
pub fn wakeCommitWaiters(shared: *Shared) void {
    _ = @atomicRmw(u64, &shared.commit_seq, .Add, 1, .seq_cst);
    wakeWord(seqWord(shared));
}

/// A wait on a shared-memory word that a wake from another process ends:
/// a futex on Linux, a shared ulock on macOS.
const has_wait_primitive = builtin.os.tag == .linux or builtin.os.tag == .macos;

/// Darwin's shared compare-and-wait, as `std.Io.Threaded` uses the private
/// variant for its futex. `__ulock_wait2` (64-bit ns timeout) exists from
/// macOS 11.
const darwin_shared_ulock: std.c.UL = .{ .op = .COMPARE_AND_WAIT_SHARED, .NO_ERRNO = true };

/// Wake every waiter on `word`, in any process (Linux futex, macOS shared
/// ulock; nothing elsewhere, where waits poll).
pub fn wakeWord(word: *u32) void {
    switch (builtin.os.tag) {
        .linux => _ = std.os.linux.futex_3arg(word, .{ .cmd = .WAKE, .private = false }, std.math.maxInt(i32)),
        .macos => {
            var flags = darwin_shared_ulock;
            flags.WAKE_ALL = true;
            // NO_ERRNO: a negative errno. ENOENT means nobody waited;
            // EINTR is a spurious failure, so retry it.
            while (std.c.__ulock_wake(flags, word, 0) == -@as(c_int, @backingInt(std.c.E.INTR))) {}
        },
        else => {},
    }
}

/// Sleep while `word` holds `expected`, `timeout_ns` at most (Linux futex,
/// macOS shared ulock; a plain sleep elsewhere). Spurious returns are
/// possible.
pub fn waitWord(word: *u32, expected: u32, timeout_ns: u64) void {
    switch (builtin.os.tag) {
        .linux => {
            const ts: std.os.linux.timespec = .{ .sec = @intCast(timeout_ns / std.time.ns_per_s), .nsec = @intCast(timeout_ns % std.time.ns_per_s) };
            _ = std.os.linux.futex_4arg(word, .{ .cmd = .WAIT, .private = false }, expected, &ts);
        },
        // A zero timeout means forever to the kernel: wait 1 ns instead.
        .macos => _ = std.c.__ulock_wait2(darwin_shared_ulock, word, expected, @max(timeout_ns, 1), 0),
        else => sleepNs(timeout_ns),
    }
}

fn sleepNs(ns: u64) void {
    var ts: std.c.timespec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    while (std.c.nanosleep(&ts, &ts) != 0) {
        if (std.c._errno().* != @backingInt(std.c.E.INTR)) return;
    }
}

/// A member's live WAL, from its wal-index header.
pub const Live = struct {
    salts: [8]u8,
    /// mxFrame: the last committed frame.
    mx: u32,
    /// 0 when the header does not name one yet.
    page_size: u32,
};

/// Reads a member's WAL file, through SQLite's file object for it. False on
/// any error, including a short read.
pub const WalReader = struct {
    ctx: *anyopaque,
    read: *const fn (ctx: *anyopaque, buf: []u8, offset: u64) bool,
};

/// The producer's lease file in `<main>-repl` (#362): a producer holds an
/// OFD lock on its byte 0. The file holds no data.
pub const producer_lease_name = "producer";

pub const archive_magic = "ZOVAHARC";
pub const archive_version: u32 = 1;
pub const archive_header_len = 64;
pub const record_header_len = 24;
const wal_header_len = 32;
const wal_frame_header_len = 24;

const crc32c = std.hash.crc.@"CRC-32/ISCSI";

/// The tag of a generation's salts in `Shared.seen`: 0 for all-zero salts
/// (an empty WAL, whose mxFrame is 0), never 0 otherwise.
pub fn seenTag(salts: [8]u8) u32 {
    const a = std.mem.readInt(u32, salts[0..4], .little);
    const b = std.mem.readInt(u32, salts[4..8], .little);
    const t = a ^ std.math.rotl(u32, b, 16);
    if (t == 0 and (a | b) != 0) return 1;
    return t;
}

pub const Source = struct {
    /// `<main>-repl`, NUL-terminated.
    dir: [:0]u8,
    file: repl_state.File,
    /// The state while `depth > 0`: loaded by the outermost `lock`.
    state: repl_state.State = undefined,
    depth: u32 = 0,
    /// Test builds: per slot, the incarnation of the last stream a cut of
    /// this handle ended (#594), for mutation `reuse-same-incarnation`.
    ended: [max_members]u64 = @splat(0),
    shared: *Shared,
    archives: [max_members]c_int = @splat(-1),
    /// Test fault injection: the next copy fails with `Io` before it
    /// stores its state.
    fail_copy: bool = false,
    /// Test mutation (A6): the invalidate policy releases the gate at its
    /// limit without recording the invalidation.
    skip_invalidation_record: bool = false,
    /// Test mutation (M1 finding 1): an empty generation's seal overwrites
    /// the previous generation's.
    overwrite_empty_seal: bool = false,
    /// Segments and the last envelope's entries (#360 part 2).
    history: repl_history.Cache = .{},
    /// A segment takes no further envelope once it reaches this size
    /// (tests lower it).
    rotate_bytes: u64 = repl_history.default_rotate_bytes,
    /// `durable_k` when the archive descriptors were opened: a cut replaces
    /// the archives, so a handle that sees `durable_k` change drops them.
    archives_k: u64 = 0,

    /// Open the history of the set whose main database is `main_path`.
    /// The state must load (fails closed).
    /// Null when the set has no `-repl` directory: the history has not
    /// been started (enabling creates the directory and the state file),
    /// so there is nothing to retain. A directory without a readable state
    /// fails closed.
    pub fn open(main_path: []const u8, shared: *Shared) Error!?*Source {
        const a = std.heap.c_allocator;
        const dir = std.fmt.allocPrintSentinel(a, "{s}" ++ repl_state.dir_suffix, .{main_path}, 0) catch return error.Io;
        errdefer a.free(dir);
        const probe = libc.open(dir.ptr, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
        if (probe < 0) {
            if (std.c._errno().* != @backingInt(std.c.E.NOENT)) return error.Io;
            a.free(dir);
            return null;
        }
        _ = sys.close(probe);
        // A directory without the state file is an enable interrupted
        // before its commit point (`repl_state.File.create`): no source.
        // The set's layout is interrupted, so a reader is refused and a
        // writer rolls the transition back (cwal_set.zig, #369 A2).
        var file = repl_state.File.open(main_path) catch |err| {
            if (std.c._errno().* != @backingInt(std.c.E.NOENT)) return err;
            // Test mutation: fail the open, as before #369 A2.
            if (cwal.hooks and cwal.fault.mutated("repl-source-needs-state")) return err;
            a.free(dir);
            return null;
        };
        errdefer file.close();
        _ = try file.lock(true);
        const state = loadDurable(&file, shared);
        const loaded = state catch |err| {
            file.unlock();
            return err;
        };
        const src = a.create(Source) catch {
            file.unlock();
            return error.Io;
        };
        src.* = .{ .dir = dir, .file = file, .shared = shared, .state = loaded, .archives_k = loaded.durable_k, .depth = 1 };
        src.removeEndedArchives();
        src.depth = 0;
        src.file.unlock();
        src.publish();
        return src;
    }

    pub fn close(src: *Source) void {
        src.closeArchives();
        src.history.close();
        src.file.close();
        std.heap.c_allocator.free(src.dir);
        std.heap.c_allocator.destroy(src);
    }

    /// Take the state lock and load the state. Nests: only the outermost
    /// call locks and loads. `block = false` (the gate, the post-commit
    /// observation) returns false while another handle holds it.
    pub fn lock(src: *Source, block: bool) Error!bool {
        if (src.depth > 0) {
            // After a failed store `state` is neither the stored nor the
            // durable state, so nothing more may rely on it in this hold.
            if (src.file.poisoned and !(cwal.hooks and cwal.fault.mutated("repl-nested-poisoned-ok"))) return error.Io;
            src.depth += 1;
            return true;
        }
        if (src.file.poisoned) try src.reopen();
        if (!try src.file.lock(block)) return false;
        src.state = loadDurable(&src.file, src.shared) catch |err| {
            src.file.unlock();
            return err;
        };
        src.depth = 1;
        if (src.state.durable_k != src.archives_k) {
            src.closeArchives();
            src.archives_k = src.state.durable_k;
        }
        return true;
    }

    /// Load the state and make its slot durable unless the page says it is
    /// (`Shared.synced_seq`), so that nothing is shipped, deleted,
    /// reclaimed or reported on the strength of a state a power loss can
    /// take back (#493). Locked. Costs a sync only after a page reset, a
    /// failed store, or a writer's death between its sync and its publish.
    fn loadDurable(file: *repl_state.File, shared: *Shared) Error!repl_state.State {
        const state = try file.load();
        if (cwal.hooks and cwal.fault.mutated("repl-state-unsettled")) return state;
        const known = @atomicLoad(u32, &shared.synced_seq, .seq_cst);
        if (known == 0 or known != @as(u32, @truncate(file.seq))) {
            try file.settle();
            @atomicStore(u32, &shared.synced_seq, @truncate(file.seq), .seq_cst);
        }
        return state;
    }

    fn closeArchives(src: *Source) void {
        for (&src.archives) |*fd| if (fd.* >= 0) {
            _ = sys.close(fd.*);
            fd.* = -1;
        };
    }

    pub fn unlock(src: *Source) void {
        std.debug.assert(src.depth > 0);
        src.depth -= 1;
        if (src.depth == 0) src.file.unlock();
    }

    /// A failed store poisoned the file handle: open a new one.
    fn reopen(src: *Source) Error!void {
        const main_len = src.dir.len - repl_state.dir_suffix.len;
        const file = try repl_state.File.open(src.dir[0..main_len]);
        src.file.close();
        src.file = file;
    }

    pub fn store(src: *Source, archive: ?c_int) Error!void {
        return src.storeArchives(if (archive) |fd| &.{fd} else &.{});
    }

    /// Sync the archives `fds`, then store the state.
    fn storeArchives(src: *Source, fds: []const c_int) Error!void {
        // Test mutation: the slot counts as durable before its sync.
        if (cwal.hooks and cwal.fault.mutated("repl-synced-early")) @atomicStore(u32, &src.shared.synced_seq, @truncate(src.file.seq + 1), .seq_cst);
        try src.file.store(&src.state, fds);
        @atomicStore(u32, &src.shared.synced_seq, @truncate(src.file.seq), .seq_cst);
        src.publish();
    }

    /// Publish the state's copied positions, policy and limit to the shared
    /// page, for the write gate (`backpressured`). After each store, and at
    /// open (an opener that is alone resets the page).
    pub fn publish(src: *Source) void {
        const sh = src.shared;
        var gated: u32 = 0;
        for (src.state.members, 0..) |m, s| {
            const v: u64 = if (m.status == .streaming) @as(u64, seenTag(m.salts)) << 32 | m.frame else 0;
            @atomicStore(u64, &sh.copied[s], v, .seq_cst);
            if (m.status == .streaming and src.state.invalidation == null) gated |= @as(u32, 1) << @intCast(s);
        }
        @atomicStore(u32, &sh.policy, @backingInt(src.state.policy), .seq_cst);
        @atomicStore(u64, &sh.copy_lag_limit, src.state.copy_lag_limit_bytes, .seq_cst);
        @atomicStore(u32, &sh.retention_full, @intFromBool(src.state.retention_full and src.state.invalidation == null), .seq_cst);
        @atomicStore(u32, &sh.gated, gated, .seq_cst);
        // The cut announcement (#411). Another history replaces it: only a
        // handle that has the set alone starts one, so no prepare or cut
        // races this. Otherwise `cut_k` only rises.
        if (!std.mem.eql(u8, &sh.cut_history, &src.state.history_id)) {
            sh.cut_history = src.state.history_id;
            @atomicStore(u64, &sh.cut_k, src.state.durable_k, .seq_cst);
            @atomicStore(u64, &sh.want_k, src.state.durable_k, .seq_cst);
        } else atomicMax(&sh.cut_k, src.state.durable_k);
    }

    /// Whether a cut is owed for a token (#411): a prepare's or a
    /// resolution's token names a cut past `durable_k`.
    pub fn tokenOwed(src: *const Source) bool {
        return @atomicLoad(u64, &src.shared.want_k, .seq_cst) > src.state.durable_k;
    }

    /// Replace the policy and limits (`setReplicationOptions`), durably.
    pub fn setOptions(src: *Source, policy: repl_state.Policy, copy_lag_limit_bytes: u64, retention_limit_bytes: u64, min_cut_interval_ms: u32) Error!void {
        _ = try src.lock(true);
        defer src.unlock();
        const before = src.state;
        src.state.policy = policy;
        src.state.copy_lag_limit_bytes = copy_lag_limit_bytes;
        src.state.retention_limit_bytes = retention_limit_bytes;
        src.state.min_cut_interval_ms = min_cut_interval_ms;
        // A new policy or retention limit applies at once (#364).
        try repl_history.retainAfterOptions(src, &before);
        if (std.meta.eql(src.state, before)) try src.store(null);
    }

    pub const Status = struct {
        history_id: [16]u8,
        /// The last envelope durable in the retained history.
        last_k: u64,
        /// Every member's committed frames not yet copied, in archive bytes.
        copy_lag_bytes: u64,
        /// The archives' record bytes.
        retained_bytes: u64,
        /// Prepared transactions open at `last_k` (#418).
        open_count: u32,
        invalidation: ?repl_state.Invalidation,
        /// The producer's minimum time between cuts (#362).
        min_cut_interval_ms: u32,
    };

    /// The history's status; `lives[s]`: slot s's live WAL, null when
    /// unknown (its lag counts as 0).
    pub fn status(src: *Source, lives: *const [max_members]?Live) Error!Status {
        _ = try src.lock(true);
        defer src.unlock();
        var out: Status = .{
            .history_id = src.state.history_id,
            .last_k = src.state.durable_k,
            .copy_lag_bytes = 0,
            .retained_bytes = 0,
            .open_count = @intCast(src.state.openSet().len),
            .invalidation = src.state.invalidation,
            .min_cut_interval_ms = src.state.min_cut_interval_ms,
        };
        for (src.state.members, 0..) |m, s| {
            if (m.status != .streaming) continue;
            if (lives[s]) |live| out.copy_lag_bytes += src.copyLag(s, live);
            const page_size = try src.archivePageSize(s);
            out.retained_bytes += (m.cumulative - try src.archiveBase(s)) * (record_header_len + @as(u64, page_size));
        }
        return out;
    }

    /// Slot s's committed frames not yet copied, in archive bytes. Locked.
    pub fn copyLag(src: *Source, s: usize, live: Live) u64 {
        const m = &src.state.members[s];
        if (m.status != .streaming) return 0;
        const page_size = src.archivePageSize(s) catch live.page_size;
        const frames: u32 = if (std.mem.eql(u8, &live.salts, &m.salts))
            @max(live.mx, src.seenFrame(s)) -| m.frame
        else
            live.mx;
        return lagBytes(frames, page_size);
    }

    /// The invalidate policy at its limit (#361): the copy of slot s lags
    /// by the limit or more, so give the history up rather than keep the
    /// WAL. The record is durable before the caller lets SQLite overwrite
    /// the first uncopied frame; false (keep refusing) if it is not.
    fn giveUp(src: *Source, s: usize, live: Live) bool {
        if (src.state.policy != .invalidate or src.state.copy_lag_limit_bytes == 0) return false;
        if (src.copyLag(s, live) < src.state.copy_lag_limit_bytes) return false;
        if (src.skip_invalidation_record) return true;
        src.state.invalidation = .{
            .reason = .copy_lag,
            .slot = @intCast(s),
            .k = src.state.durable_k,
            .time = unixSeconds(),
        };
        repl_state.crashPoint("repl-invalidate");
        src.store(null) catch {
            src.state.invalidation = null;
            return false;
        };
        return true;
    }

    /// The state as of the last load (the current one while locked).
    pub fn member(src: *Source, s: usize) *repl_state.Member {
        return &src.state.members[s];
    }

    /// Whether the history is invalidated (any reason), as of the last load.
    pub fn invalidated(src: *const Source) bool {
        return src.state.invalidation != null;
    }

    /// `ReplicationHistoryDiscontinuity` if the history recorded one, as of
    /// the last load.
    pub fn check(src: *const Source) Error!void {
        if (src.state.invalidation) |inval| {
            if (inval.reason == .discontinuity) return error.ReplicationHistoryDiscontinuity;
        }
    }

    /// Record an invalidation of the history durably, at slot s. Locked.
    /// An invalidation recorded already stays.
    pub fn invalidate(src: *Source, reason: repl_state.InvalidationReason, s: usize) Error!void {
        std.debug.assert(src.depth > 0);
        if (src.state.invalidation != null) return;
        src.state.invalidation = .{
            .reason = reason,
            .slot = @intCast(s),
            .k = src.state.durable_k,
            .time = unixSeconds(),
        };
        const saved = src.file.fail_after;
        defer src.file.fail_after = saved;
        if (fail_invalidation_store) src.file.fail_after = .state_written;
        // Test mutation: the invalidation counts as durable without its sync.
        if (cwal.hooks and cwal.fault.mutated("invalidate-unsynced")) src.file.unsynced_once = true;
        repl_state.crashPoint("repl-invalidate");
        try src.store(null);
    }

    /// Test fault injection for every handle of the process: the store of
    /// an invalidation record fails after its write (`File.fail_after`), as
    /// one made inside an open, which a test cannot reach through a
    /// handle, would.
    pub var fail_invalidation_store: bool = false;

    /// Replace the history with a new one named `history_id` (re-mint,
    /// F10): no envelope, no stream, no invalidation; the policy and limits
    /// stay. Locked; the caller holds the set alone and starts the streams
    /// next (`unstarted`). The old history's archives and segments are no
    /// longer referenced: a new stream replaces its archive, and a load
    /// removes segments past `durable_k`.
    pub fn restart(src: *Source, history_id: [16]u8) Error!void {
        std.debug.assert(src.depth > 0);
        const old = src.state;
        src.state = .{
            .history_id = history_id,
            .policy = old.policy,
            .copy_lag_limit_bytes = old.copy_lag_limit_bytes,
            .retention_limit_bytes = old.retention_limit_bytes,
            .min_cut_interval_ms = old.min_cut_interval_ms,
        };
        src.store(null) catch |err| {
            src.state = old;
            return err;
        };
        src.closeArchives();
        src.history.close();
        src.archives_k = 0;
        for (&src.shared.seen) |*v| @atomicStore(u64, v, 0, .seq_cst);
    }

    /// At a writer's open: bring each streaming member's state to its live
    /// WAL, so that a change made while no handle had the set open is
    /// reported now rather than at the next copy (F10; best effort).
    /// `lives[s]`/`wals[s]`: slot s's live WAL and a reader of it, null when
    /// unknown. A discontinuity is recorded, not returned.
    pub fn checkOpen(src: *Source, lives: *const [max_members]?Live, wals: *const [max_members]?WalReader) Error!void {
        _ = try src.lock(true);
        defer src.unlock();
        for (lives, 0..) |live, s| {
            const l = live orelse continue;
            src.reconcile(s, l, wals[s]) catch |err| {
                if (err != error.ReplicationHistoryDiscontinuity) return err;
                return;
            };
        }
    }

    // -----------------------------------------------------------------
    // Streams
    // -----------------------------------------------------------------

    /// The history was enabled but never started: not invalidated, no
    /// envelope yet, and no member has a stream. Only then may an open
    /// start the streams (finishing an interrupted enable). In the middle
    /// of a history only a cut starts one, for a store bound since the
    /// last cut (#575, `extendable`).
    pub fn unstarted(src: *Source) Error!bool {
        _ = try src.lock(true);
        defer src.unlock();
        if (src.state.invalidation != null or src.state.durable_k != 0 or src.state.first_k != 1) return false;
        for (src.state.members) |m| if (m.status != .absent) return false;
        return true;
    }

    /// Whether a cut may start the stream of a store bound since the last
    /// cut (#575): the history is not invalidated and some member streams.
    /// Locked.
    pub fn extendable(src: *const Source) bool {
        if (src.state.invalidation != null) return false;
        for (src.state.members) |m| if (m.status != .absent) return true;
        return false;
    }

    /// Where slot s's stream starts: its live WAL position.
    pub const Start = struct { live: Live, page_size: u32 };

    /// Start the stream of every slot in `starts` at its live WAL position:
    /// a new incarnation in generation 1, nothing copied, with a new empty
    /// archive. Frames up to `live.mx` are history's origin (the first cut
    /// bootstraps the member from its pages, #360 part 2). Used by enable
    /// (#359) and re-mint. One state store starts them all: a history with
    /// some streams started is not `unstarted`, so a crash between two
    /// stores would leave the rest without one for good (#416).
    pub fn startMembers(src: *Source, starts: *const [max_members]?Start) Error!void {
        for (starts) |start| if (start) |st| {
            if (st.page_size < 512 or st.page_size > 65536 or !std.math.isPowerOfTwo(st.page_size)) return error.Io;
        };
        _ = try src.lock(true);
        defer src.unlock();
        var fds: [max_members]c_int = undefined;
        var n: usize = 0;
        for (starts, 0..) |start, s| {
            const st = start orelse continue;
            var incarnation: u64 = 0;
            while (incarnation == 0) c.sqlite3_randomness(@sizeOf(u64), &incarnation);
            // Test mutation (#594): a store bound into a slot whose stream
            // ended takes the ended stream's incarnation.
            if (cwal.hooks and cwal.fault.mutated("reuse-same-incarnation") and src.ended[s] != 0) incarnation = src.ended[s];
            fds[n] = try src.createArchive(s, incarnation, st.page_size, 0);
            n += 1;
            src.state.members[s] = .{
                .status = .streaming,
                .incarnation = incarnation,
                .generation = 1,
                .frame = st.live.mx,
                .cumulative = 0,
                .salts = st.live.salts,
            };
            if (cwal.hooks and cwal.fault.mutated("repl-start-each")) try src.store(fds[n - 1]);
        }
        if (n == 0) return;
        // Test mutation (#489): the new incarnations count as durable before
        // their sync, so a re-mint translates into them early.
        if (cwal.hooks and cwal.fault.mutated("remint-in-before-sync")) src.file.unsynced_once = true;
        try src.storeArchives(fds[0..n]);
        for (starts, 0..) |start, s| {
            const st = start orelse continue;
            @atomicStore(u64, &src.shared.seen[s], @as(u64, seenTag(st.live.salts)) << 32 | st.live.mx, .seq_cst);
        }
    }

    /// Remove slot s's archive once its stream ended (#594): the store
    /// of a cut that omits the slot made every record of it part of a
    /// durable envelope. Locked; best effort (`open` removes one a crash
    /// left).
    pub fn endArchive(src: *Source, s: usize) void {
        std.debug.assert(src.depth > 0);
        if (src.archives[s] >= 0) _ = sys.close(src.archives[s]);
        src.archives[s] = -1;
        @atomicStore(u64, &src.shared.seen[s], 0, .seq_cst);
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = src.archivePath(s, &buf) catch return;
        if (cellUnlink("archive", path)) cellSyncDir("archive", src.dir) catch {};
    }

    /// Under the state lock: remove the archive of each slot with no
    /// stream, which a crash left after the cut that ended it (#594). A
    /// stream starts (`startMembers`) under the same lock, so none is
    /// being created.
    fn removeEndedArchives(src: *Source) void {
        var removed = false;
        for (src.state.members, 0..) |m, s| {
            if (m.status != .absent) continue;
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = src.archivePath(s, &buf) catch continue;
            if (sys.access(path.ptr, sys.F_OK) != 0) continue;
            removed = cellUnlink("archive", path) or removed;
        }
        if (removed) cellSyncDir("archive", src.dir) catch {};
    }

    // -----------------------------------------------------------------
    // Generations
    // -----------------------------------------------------------------

    /// The frame `Shared.seen` holds for the current generation of slot s,
    /// or `frame` when it holds another generation's (after a page reset).
    fn seenFrame(src: *Source, s: usize) u32 {
        const m = &src.state.members[s];
        const v = @atomicLoad(u64, &src.shared.seen[s], .seq_cst);
        if (@as(u32, @intCast(v >> 32)) != seenTag(m.salts)) return m.frame;
        return @max(@as(u32, @truncate(v)), m.frame);
    }

    /// Raise `Shared.seen` for slot s to `mx` in the generation with
    /// `salts`; false if the page holds another generation.
    fn raiseSeen(src: *Source, s: usize, salts: [8]u8, mx: u32) bool {
        const tag = seenTag(salts);
        var cur = @atomicLoad(u64, &src.shared.seen[s], .seq_cst);
        while (true) {
            if (@as(u32, @intCast(cur >> 32)) != tag) return false;
            if (@as(u32, @truncate(cur)) >= mx) return true;
            cur = @cmpxchgWeak(u64, &src.shared.seen[s], cur, @as(u64, tag) << 32 | mx, .seq_cst, .seq_cst) orelse return true;
        }
    }

    /// Reset `Shared.seen` for slot s to the current generation at `frame`
    /// (adoption, or a page that holds another generation).
    fn resetSeen(src: *Source, s: usize, at: u32) void {
        const m = &src.state.members[s];
        @atomicStore(u64, &src.shared.seen[s], @as(u64, seenTag(m.salts)) << 32 | at, .seq_cst);
    }

    /// Bring slot s's state to its live WAL. Locked. Adopts a new
    /// generation (stored durably), clears a seal that frames were appended
    /// past, and records a discontinuity. `wal`, when given, checks that a
    /// live WAL with fewer frames than copied still holds them.
    fn reconcile(src: *Source, s: usize, live: Live, wal: ?WalReader) Error!void {
        std.debug.assert(src.depth > 0);
        const m = &src.state.members[s];
        if (m.status != .streaming or src.state.invalidation != null) return;
        if (std.mem.eql(u8, &live.salts, &m.salts)) {
            if (@as(u32, @intCast(@atomicLoad(u64, &src.shared.seen[s], .seq_cst) >> 32)) != seenTag(m.salts)) src.resetSeen(s, m.frame);
            _ = src.raiseSeen(s, live.salts, live.mx);
            if (live.mx < m.frame) {
                // Fewer committed frames than copied: the WAL lost frames,
                // unless the copied ones are all still in it.
                if (wal == null or !src.chainIntact(s, wal.?)) return src.discontinuity(s);
            }
            if (m.seal != .none and std.mem.eql(u8, &m.seal_salts, &m.salts) and live.mx > m.seal_frame) {
                // Frames after the seal: the generation did not end there.
                m.seal = .none;
                m.seal_frame = 0;
                m.seal_salts = @splat(0);
            }
            return;
        }
        const seen = src.seenFrame(s);
        const sealed = m.seal != .none and std.mem.eql(u8, &m.seal_salts, &m.salts) and m.seal_frame == m.frame and seen <= m.frame;
        const empty = m.frame == 0 and seen == 0;
        const resumed = empty and m.seal != .none and !std.mem.eql(u8, &m.seal_salts, &m.salts) and
            std.mem.eql(u8, &m.seal_salts, &live.salts) and live.mx >= m.seal_frame;
        if (!sealed and !empty) {
            // Test mutation (#370 step 4): the new generation is adopted,
            // durably, before the discontinuity is recorded.
            if (cwal.hooks and cwal.fault.mutated("discontinuity-adopt-first")) {
                m.generation += 1;
                m.salts = live.salts;
                m.checksum = @splat(0);
                m.frame = 0;
                try src.store(null);
            }
            return src.discontinuity(s);
        }
        m.generation += 1;
        m.salts = live.salts;
        m.checksum = @splat(0);
        if (resumed) {
            // The sealed generation again: its frames up to the seal are
            // the copied ones, and the empty generation in between ends.
            m.frame = m.seal_frame;
            m.seal = .none;
            m.seal_frame = 0;
            m.seal_salts = @splat(0);
        } else m.frame = 0;
        try src.store(null);
        src.resetSeen(s, m.frame);
        _ = src.raiseSeen(s, live.salts, live.mx);
    }

    /// Record a discontinuity of slot s durably, then report it.
    fn discontinuity(src: *Source, s: usize) Error {
        try src.invalidate(.discontinuity, s);
        return error.ReplicationHistoryDiscontinuity;
    }

    /// Frame `frame` of slot s's generation is still in the WAL file, with
    /// the generation's salts and the recorded cumulative checksum, so the
    /// frames before it are the copied ones too. True when nothing is
    /// recorded to compare against.
    fn chainIntact(src: *Source, s: usize, wal: WalReader) bool {
        const m = &src.state.members[s];
        if (m.frame == 0 or std.mem.allEqual(u8, &m.checksum, 0)) return true;
        const page_size = src.archivePageSize(s) catch return false;
        var h: [wal_frame_header_len]u8 = undefined;
        if (!wal.read(wal.ctx, &h, frameOffset(m.frame, page_size))) return false;
        return std.mem.eql(u8, h[8..16], &m.salts) and std.mem.eql(u8, h[16..24], &m.checksum);
    }

    // -----------------------------------------------------------------
    // Copy
    // -----------------------------------------------------------------

    /// Copy slot s's committed frames up to `live.mx` into its archive and
    /// store the new position. Locked by the caller. Nothing to do for a
    /// member that is not streaming or an invalidated history.
    pub fn copy(src: *Source, s: usize, live: Live, wal: WalReader) Error!void {
        std.debug.assert(src.depth > 0);
        try src.reconcile(s, live, wal);
        const m = &src.state.members[s];
        if (m.status != .streaming or src.state.invalidation != null) return;
        if (live.mx <= m.frame) return;
        const page_size = try src.archivePageSize(s);
        if (live.page_size != 0 and live.page_size != page_size) return src.discontinuity(s);
        if (!src.chainIntact(s, wal)) return src.discontinuity(s);
        const fd = try src.archiveFd(s);
        const base = try src.archiveBase(s);
        const rec_len = record_header_len + @as(u64, page_size);
        var end = archive_header_len + (m.cumulative - base) * rec_len;
        // Cut a torn tail (records written after the last stored state).
        try cellTruncate("archive", fd, end);
        const frame_len = wal_frame_header_len + @as(usize, page_size);
        const buf = std.heap.c_allocator.alloc(u8, frame_len) catch return error.Io;
        defer std.heap.c_allocator.free(buf);
        const rec = std.heap.c_allocator.alloc(u8, @intCast(rec_len)) catch return error.Io;
        defer std.heap.c_allocator.free(rec);
        var checksum: [8]u8 = m.checksum;
        var f = m.frame + 1;
        while (f <= live.mx) : (f += 1) {
            if (!wal.read(wal.ctx, buf[0..frame_len], frameOffset(f, page_size))) return error.Io;
            // A committed frame of this generation carries its salts.
            if (!std.mem.eql(u8, buf[8..16], &live.salts)) return src.discontinuity(s);
            std.mem.writeInt(u64, rec[0..8], m.generation, .little);
            std.mem.writeInt(u32, rec[8..12], f, .little);
            @memcpy(rec[12..16], &bigToLittle(buf[0..4].*));
            @memcpy(rec[16..20], &bigToLittle(buf[4..8].*));
            @memcpy(rec[record_header_len..], buf[wal_frame_header_len..frame_len]);
            var crc = crc32c.init();
            crc.update(rec[0..20]);
            crc.update(rec[record_header_len..]);
            std.mem.writeInt(u32, rec[20..24], crc.final(), .little);
            try cellWrite("archive", fd, rec, end);
            end += rec_len;
            checksum = buf[16..24].*;
        }
        repl_state.crashPoint("repl-copy-appended");
        if (src.fail_copy) {
            src.fail_copy = false;
            return error.Io;
        }
        const copied = live.mx - m.frame;
        m.cumulative += copied;
        m.frame = live.mx;
        m.checksum = checksum;
        try src.store(fd);
        _ = src.raiseSeen(s, live.salts, live.mx);
        _ = @atomicRmw(u64, &src.shared.copied_frames, .Add, copied, .seq_cst);
        _ = @atomicRmw(u64, &src.shared.copied_bytes, .Add, copied * rec_len, .seq_cst);
    }

    // -----------------------------------------------------------------
    // Gate
    // -----------------------------------------------------------------

    /// The G1 gate: may SQLite take the read-slot range lock (4, 4)
    /// EXCLUSIVE on slot s, which restarts or truncates its WAL? Allowed,
    /// after a durable seal, only when every frame of the live WAL is
    /// copied; also for a member without a stream and for an invalidated
    /// history. Any error refuses (fail closed), except a discontinuity,
    /// which is recorded durably first.
    pub fn gate(src: *Source, s: usize, live: Live) bool {
        const locked = src.lock(false) catch return false;
        if (!locked) return false;
        defer src.unlock();
        return src.sealIfCopied(s, live, .restart, null);
    }

    /// The last close checkpoints and deletes every WAL without the gate's
    /// lock. Copy first; true (after a durable seal) only if every frame
    /// is copied. False keeps the WAL (`NO_CKPT_ON_CLOSE`).
    pub fn closeAllows(src: *Source, s: usize, live: Live, wal: WalReader) bool {
        const locked = src.lock(true) catch return false;
        if (!locked) return false;
        defer src.unlock();
        return src.sealIfCopied(s, live, .delete, wal);
    }

    /// Before a RESTART or TRUNCATE checkpoint of slot s: take the state
    /// lock, copy every committed frame and seal. True: the checkpoint may
    /// run, and the lock stays held until `afterRestart` (the gate inside
    /// the checkpoint nests). False: refuse the checkpoint now (F16).
    pub fn beforeRestart(src: *Source, s: usize, live: Live, wal: WalReader) bool {
        const locked = src.lock(true) catch return false;
        if (!locked) return false;
        if (src.sealIfCopied(s, live, .restart, wal)) return true;
        src.unlock();
        return false;
    }

    pub fn afterRestart(src: *Source) void {
        src.unlock();
    }

    fn sealIfCopied(src: *Source, s: usize, live: Live, kind: repl_state.SealKind, wal: ?WalReader) bool {
        if (src.state.invalidation != null) return true;
        const m = &src.state.members[s];
        switch (m.status) {
            .absent => return true,
            .bootstrapping => return false,
            .streaming => {},
        }
        if (wal) |w| {
            src.copy(s, live, w) catch |err| {
                if (err == error.ReplicationHistoryDiscontinuity) return true;
                return src.giveUp(s, live);
            };
        } else {
            src.reconcile(s, live, null) catch |err| {
                if (err == error.ReplicationHistoryDiscontinuity) return true;
                return src.giveUp(s, live);
            };
        }
        if (src.state.invalidation != null) return true;
        if (!std.mem.eql(u8, &live.salts, &m.salts) or live.mx != m.frame or src.seenFrame(s) > m.frame) return src.giveUp(s, live);
        // An empty generation (a restarted header whose first frame write
        // failed) keeps the previous generation's seal: the WAL file still
        // holds that generation, and a wal-index rebuilt from it returns
        // there, where `reconcile` resumes from the seal. Overwriting it
        // would make that return adopt a new generation from frame 0 and
        // copy the sealed frames again (#360, M1 finding 1). Nothing is
        // left to copy, so the gate needs no new seal.
        if (m.frame == 0 and src.seenFrame(s) == 0 and m.seal != .none and
            !std.mem.eql(u8, &m.seal_salts, &m.salts) and !src.overwrite_empty_seal) return true;
        if (m.seal == kind and std.mem.eql(u8, &m.seal_salts, &m.salts) and m.seal_frame == m.frame) return true;
        m.seal = kind;
        m.seal_frame = m.frame;
        m.seal_salts = m.salts;
        src.store(null) catch return false;
        return true;
    }

    // -----------------------------------------------------------------
    // Post-commit observation
    // -----------------------------------------------------------------

    /// After a commit on slot s: record that frames up to `live.mx` exist in
    /// its generation. One atomic operation while the shared page holds
    /// this generation; otherwise the generation is adopted (one durable
    /// store per generation). Errors are not the commit's: they leave the
    /// adoption to the next gate or copy.
    pub fn postCommit(src: *Source, s: usize, live: Live) void {
        if (src.raiseSeen(s, live.salts, live.mx)) return;
        const locked = src.lock(false) catch return;
        if (!locked) return;
        defer src.unlock();
        src.reconcile(s, live, null) catch {};
    }

    // -----------------------------------------------------------------
    // Archives
    // -----------------------------------------------------------------

    fn archivePath(src: *Source, s: usize, buf: []u8) Error![:0]u8 {
        return std.fmt.bufPrintSentinel(buf, "{s}/archive-{d}", .{ src.dir, s }, 0) catch error.Io;
    }

    /// Create slot s's archive, replacing any old one: written and synced
    /// under a temporary name, renamed, and the directory synced (#302).
    pub fn createArchive(src: *Source, s: usize, incarnation: u64, page_size: u32, base: u64) Error!c_int {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try src.archivePath(s, &path_buf);
        var tmp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const tmp = std.fmt.bufPrintSentinel(&tmp_buf, "{s}.new", .{path}, 0) catch return error.Io;
        if (src.archives[s] >= 0) _ = sys.close(src.archives[s]);
        src.archives[s] = -1;
        const fd = try cellCreate("archive", tmp, sys.O_TRUNC);
        errdefer _ = sys.close(fd);
        var h: [archive_header_len]u8 = @splat(0);
        @memcpy(h[0..8], archive_magic);
        std.mem.writeInt(u32, h[8..12], archive_version, .little);
        std.mem.writeInt(u32, h[12..16], archive_header_len, .little);
        std.mem.writeInt(u32, h[16..20], @intCast(s), .little);
        std.mem.writeInt(u32, h[20..24], page_size, .little);
        std.mem.writeInt(u64, h[24..32], incarnation, .little);
        @memcpy(h[32..48], &src.state.history_id);
        std.mem.writeInt(u64, h[48..56], base, .little);
        std.mem.writeInt(u32, h[60..64], crc32c.hash(h[0..60]), .little);
        try cellWrite("archive", fd, &h, 0);
        try cellSync("archive", fd);
        try cellRename("archive", tmp, path);
        try cellSyncDir("archive", src.dir);
        src.archives[s] = fd;
        return fd;
    }

    pub fn archiveFd(src: *Source, s: usize) Error!c_int {
        if (src.archives[s] >= 0) return src.archives[s];
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try src.archivePath(s, &path_buf);
        const fd = libc.open(path.ptr, sys.O_RDWR | sys.O_CLOEXEC, 0);
        if (fd < 0) return error.Io;
        src.archives[s] = fd;
        return fd;
    }

    /// Slot s's archive header, checked against the member's incarnation
    /// and the history (fails closed).
    fn archiveHeader(src: *Source, s: usize) Error![archive_header_len]u8 {
        const fd = try src.archiveFd(s);
        var h: [archive_header_len]u8 = undefined;
        try readAll(fd, &h, 0);
        if (!std.mem.eql(u8, h[0..8], archive_magic)) return error.ReplicationStateCorrupt;
        if (std.mem.readInt(u32, h[8..12], .little) != archive_version) return error.UnsupportedZovaVersion;
        if (std.mem.readInt(u32, h[60..64], .little) != crc32c.hash(h[0..60])) return error.ReplicationStateCorrupt;
        if (std.mem.readInt(u32, h[12..16], .little) != archive_header_len or
            std.mem.readInt(u32, h[16..20], .little) != s or
            std.mem.readInt(u64, h[24..32], .little) != src.state.members[s].incarnation or
            !std.mem.eql(u8, h[32..48], &src.state.history_id)) return error.ReplicationStateCorrupt;
        return h;
    }

    pub fn archivePageSize(src: *Source, s: usize) Error!u32 {
        const h = try src.archiveHeader(s);
        return std.mem.readInt(u32, h[20..24], .little);
    }

    pub fn archiveBase(src: *Source, s: usize) Error!u64 {
        const h = try src.archiveHeader(s);
        const base = std.mem.readInt(u64, h[48..56], .little);
        if (base > src.state.members[s].cumulative) return error.ReplicationStateCorrupt;
        return base;
    }
};

/// The byte offset of WAL frame `f` (from 1).
pub fn frameOffset(f: u32, page_size: u32) u64 {
    return wal_header_len + @as(u64, f - 1) * (wal_frame_header_len + @as(u64, page_size));
}

fn bigToLittle(b: [4]u8) [4]u8 {
    var out: [4]u8 = undefined;
    std.mem.writeInt(u32, &out, std.mem.readInt(u32, &b, .big), .little);
    return out;
}

/// Darwin's fsync does not flush the drive cache; F_FULLFSYNC does, with
/// fsync as the fallback (as `cwal.zig` and `repl_state.zig`).
const full_fsync = builtin.os.tag.isDarwin();

pub fn syncDurably(fd: c_int) c_int {
    if (full_fsync) {
        if (sys.fcntl(fd, sys.F_FULLFSYNC, @as(c_int, 0)) == 0) return 0;
    }
    return sys.fsync(fd);
}

pub fn syncDir(path: [:0]const u8) Error!void {
    const fd = libc.open(path.ptr, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
    if (fd < 0) return error.Io;
    defer _ = sys.close(fd);
    if (syncDurably(fd) != 0) return error.Io;
}

/// The steps of one of replication's raw durable files (`cell`: archive,
/// segment), with CWAL's test hooks for it (cwal.zig `raw_file.Cell`, #369
/// A2) in test builds: a fault event and an injectable failure at each, and
/// the power-loss model.
pub fn cellCreate(comptime cell: []const u8, path: [:0]const u8, flags: c_int) error{Io}!c_int {
    if (cwal.hooks and !cwal.raw_file.Cell(cell).creating()) return error.Io;
    const fd = libc.open(path.ptr, sys.O_RDWR | sys.O_CREAT | sys.O_CLOEXEC | flags, 0o644);
    if (fd < 0) return error.Io;
    if (cwal.hooks) cwal.raw_file.Cell(cell).created(fd);
    return fd;
}

pub fn cellWrite(comptime cell: []const u8, fd: c_int, bytes: []const u8, offset: u64) error{Io}!void {
    if (cwal.hooks) switch (cwal.raw_file.Cell(cell).write(fd, bytes, offset)) {
        .failed => return error.Io,
        .held => return,
        .write => {},
    };
    writeAll(fd, bytes, offset) catch return error.Io;
}

pub fn cellSync(comptime cell: []const u8, fd: c_int) error{Io}!void {
    if (cwal.hooks and !cwal.raw_file.Cell(cell).syncing(fd)) return error.Io;
    if (syncDurably(fd) != 0) return error.Io;
    if (cwal.hooks) cwal.raw_file.Cell(cell).synced(fd);
}

pub fn cellTruncate(comptime cell: []const u8, fd: c_int, size: u64) error{Io}!void {
    if (cwal.hooks and !cwal.raw_file.Cell(cell).truncating(fd, size)) return error.Io;
    if (sys.ftruncate(fd, @intCast(size)) != 0) return error.Io;
}

pub fn cellRename(comptime cell: []const u8, from: [:0]const u8, to: [:0]const u8) error{Io}!void {
    const rc = if (cwal.hooks) cwal.raw_file.Cell(cell).rename(from, to) else sys.rename(from.ptr, to.ptr);
    if (rc != 0) return error.Io;
}

/// `unlink(2)`; false when it fails.
pub fn cellUnlink(comptime cell: []const u8, path: [:0]const u8) bool {
    return (if (cwal.hooks) cwal.raw_file.Cell(cell).unlink(path) else std.c.unlink(path.ptr)) == 0;
}

pub fn cellSyncDir(comptime cell: []const u8, path: [:0]const u8) error{Io}!void {
    const fd = libc.open(path.ptr, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
    if (fd < 0) return error.Io;
    defer _ = sys.close(fd);
    if (cwal.hooks and !cwal.raw_file.Cell(cell).dirSyncing()) return error.Io;
    if (syncDurably(fd) != 0) return error.Io;
    if (cwal.hooks) cwal.raw_file.Cell(cell).dirSynced(path);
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

pub fn readAll(fd: c_int, bytes: []u8, offset: u64) Error!void {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = libc.pread(fd, bytes[done..].ptr, bytes.len - done, offset + done);
        if (n < 0) {
            if (std.c._errno().* == sys.EINTR) continue;
            return error.Io;
        }
        if (n == 0) return error.ReplicationStateCorrupt;
        done += @intCast(n);
    }
}

pub fn openFile(path: [*:0]const u8, flags: c_int, mode: c_uint) c_int {
    return libc.open(path, flags, mode);
}

/// The libc functions that Zig's std declares as well go through `std.c`
/// (generated C must not declare one function twice).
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

pub fn unixSeconds() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &ts) != 0) return 0;
    return @intCast(ts.sec);
}
