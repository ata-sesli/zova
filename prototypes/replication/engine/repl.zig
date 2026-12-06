//! Replication prototype, source side (notes/zova-2.0-replication-design.md
//! 4.1, 4.4). Copied into src/cwal/ of the prototype tree by setup.sh; not
//! production code.
//!
//! Layout, in `<main>-repl/`:
//!   state       one mmapped `State`, shared by every process of the set;
//!   slot<s>.log per-slot frame log: `Rec` records, a page after each frame;
//!   (the producer adds cuts.log and boot images, see prototypes/replication/src).
//!
//! Positions: per slot a stream (a member identity), a cumulative frame
//! count c within it, and WAL generations (salts) inside the stream. A
//! generation ends with a seal that the gate or the last close writes while
//! SQLite cannot append to it; the copier accepts a new generation only
//! after a matching seal (P-S4), else it invalidates.
const std = @import("std");
const sys = @import("cwal_sys");

pub const max_slots = 32;

// E5 fault hooks (prototype only): REPL_FAULT=adopt-io fails a generation
// adoption with Io; REPL_CRASH_INVAL=before|unsynced|after kills the
// process around the invalidation write.
fn e5Fault(name: []const u8) bool {
    const v = sys.getenv("REPL_FAULT") orelse return false;
    return std.mem.eql(u8, std.mem.span(v), name);
}

fn e5Crash(at: []const u8) void {
    const v = sys.getenv("REPL_CRASH_INVAL") orelse return;
    if (!std.mem.eql(u8, std.mem.span(v), at)) return;
    _ = sys.kill(sys.getpid(), sys.SIGKILL);
}
pub const magic: u64 = 0x5A5245504C310001;

pub const Policy = enum(u32) { invalidate = 0, retain = 1, backpressure = 2 };
pub const Reason = enum(u32) { none = 0, copy_lag = 1, discontinuity = 2, retention = 3, manual = 4 };
pub const SealKind = enum(u32) { none = 0, restart = 1, delete = 2 };

pub const SlotState = extern struct {
    active: u32,
    stream: u32,
    salts: [8]u8,
    copied_mx: u32,
    seal_kind: u32,
    gen_start_c: u64,
    /// Frames in the log for this stream.
    c: u64,
    seal_salts: [8]u8,
    seal_mx: u32,
    /// The highest mx any hook saw under `salts` (gate, close, writer,
    /// copier): frames known to exist in the current generation.
    seen_mx: u32,
    seal_c: u64,
    /// The last abandoned empty generation and its position, so a cut
    /// taken in it (mx 0) still resolves.
    empty_salts: [8]u8,
    empty_c: u64,
    /// Whether empty_salts holds an abandoned generation. Not a zero-salt
    /// sentinel: an empty WAL file reads as an all-zero header, a real
    /// generation identity (E3 m3).
    has_empty: u32,
    /// The cumulative WAL checksum of frame copied_mx (frame header bytes
    /// 16..24): proves frames 1..copied_mx are still the copied ones.
    last_cksum: [8]u8,
    dev: u64,
    ino: u64,
    /// The log's length at the last durable state: a crash between an
    /// append and the state update leaves bytes past it, cut off before the
    /// next append.
    log_len: u64,
};

pub const State = extern struct {
    magic: u64,
    invalid: u32,
    reason: u32,
    inval_slot: u32,
    policy: u32,
    inval_c: u64,
    inval_time: i64,
    limit_frames: u32,
    backpressure_hits: u32,
    gate_refusals: u64,
    gate_allows: u64,
    seals: u64,
    inline_copies: u64,
    close_refusals: u64,
    slots: [max_slots]SlotState,
    /// Follow-up C (wake-up): bumped by every commit's WAL hook.
    commit_seq: u32 = 0,
    /// Follow-up C: 1 while a producer sleeps on `commit_seq`. The first
    /// commit after that clears it and pays the one futex wake.
    waiters: u32 = 0,
    /// Follow-up C: futex wakes issued by writers.
    wakes: u64 = 0,
    /// Follow-up C: CLOCK_MONOTONIC us of the first commit no cut has
    /// taken yet (0: none). The producer swaps it to 0 when it starts a cut,
    /// so (cut end - this) is the oldest commit's envelope latency.
    first_uncut_us: u64 = 0,
};

pub const RecKind = enum(u32) { frame = 1, generation = 2, stream = 3 };
pub const Rec = extern struct {
    kind: u32,
    pgno: u32,
    dbsize: u32,
    f: u32,
    salts: [8]u8,
    c: u64,
};

pub const Error = error{ Io, Invalid, Discontinuity };

var trace_fd: c_int = -2;

/// CLOCK_MONOTONIC in microseconds (follow-ups C and D).
pub fn monoUs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000 + @as(u64, @intCast(ts.nsec)) / 1000;
}

pub const Source = struct {
    dir: [:0]u8,
    state_fd: c_int,
    st: *State,
    log_fd: [max_slots]c_int = @splat(-1),

    /// Null when the set has no history directory (replication not started).
    pub fn open(main_path: []const u8) ?*Source {
        const a = std.heap.c_allocator;
        const dir = std.fmt.allocPrintSentinel(a, "{s}-repl", .{main_path}, 0) catch return null;
        const sp = std.fmt.allocPrintSentinel(a, "{s}/state", .{dir}, 0) catch return null;
        defer a.free(sp);
        const fd = sys.open(sp.ptr, sys.O_RDWR | sys.O_CLOEXEC);
        if (fd < 0) {
            a.free(dir);
            return null;
        }
        const p = sys.mmap(null, @sizeOf(State), sys.PROT_READ | sys.PROT_WRITE, sys.MAP_SHARED, fd, 0);
        if (p == sys.MAP_FAILED) {
            _ = sys.close(fd);
            a.free(dir);
            return null;
        }
        const src = a.create(Source) catch return null;
        src.* = .{ .dir = dir, .state_fd = fd, .st = @ptrCast(@alignCast(p)) };
        return src;
    }

    pub fn close(src: *Source) void {
        for (&src.log_fd) |*fd| if (fd.* >= 0) {
            _ = sys.close(fd.*);
            fd.* = -1;
        };
        _ = sys.munmap(@ptrCast(src.st), @sizeOf(State));
        _ = sys.close(src.state_fd);
        std.heap.c_allocator.free(src.dir);
        std.heap.c_allocator.destroy(src);
    }

    /// Create the directory and an empty state (the prototype's enable step).
    pub fn create(main_path: []const u8, policy: Policy, limit_frames: u32) Error!void {
        const a = std.heap.c_allocator;
        const dir = std.fmt.allocPrintSentinel(a, "{s}-repl", .{main_path}, 0) catch return error.Io;
        defer a.free(dir);
        _ = sys.mkdir(dir.ptr, 0o755);
        const sp = std.fmt.allocPrintSentinel(a, "{s}/state", .{dir}, 0) catch return error.Io;
        defer a.free(sp);
        const fd = sys.open(sp.ptr, sys.O_RDWR | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, @as(c_uint, 0o644));
        if (fd < 0) return error.Io;
        defer _ = sys.close(fd);
        var st: State = std.mem.zeroes(State);
        st.magic = magic;
        st.policy = @intFromEnum(policy);
        st.limit_frames = limit_frames;
        const bytes = std.mem.asBytes(&st);
        if (sys.write(fd, bytes.ptr, bytes.len) != bytes.len) return error.Io;
        if (sys.fsync(fd) != 0) return error.Io;
        const dfd = sys.open(dir.ptr, sys.O_RDONLY | sys.O_DIRECTORY);
        if (dfd >= 0) {
            _ = sys.fsync(dfd);
            _ = sys.close(dfd);
        }
    }

    pub fn slot(src: *Source, s: usize) *SlotState {
        return &src.st.slots[s];
    }

    pub fn fileId(path: [*:0]const u8) ?[2]u64 {
        var st: sys.struct_stat = undefined;
        if (sys.stat(path, &st) != 0) return null;
        return .{ @intCast(st.st_dev), @intCast(st.st_ino) };
    }

    /// Whether the member at `path` is slot s's stream: a slot reused by
    /// another member (unbind, bind) has no stream until the producer
    /// bootstraps it, so its frames are not needed (its image covers them).
    pub fn streamOf(src: *Source, s: usize, path: [*:0]const u8) bool {
        const sl = src.slot(s);
        const id = fileId(path) orelse return true;
        return sl.dev == id[0] and sl.ino == id[1];
    }

    fn logFd(src: *Source, s: usize) Error!c_int {
        if (src.log_fd[s] >= 0) return src.log_fd[s];
        var buf: [4096]u8 = undefined;
        const p = std.fmt.bufPrintSentinel(&buf, "{s}/slot{d}.log", .{ src.dir, s }, 0) catch return error.Io;
        const fd = sys.open(p.ptr, sys.O_RDWR | sys.O_CREAT | sys.O_APPEND | sys.O_CLOEXEC, @as(c_uint, 0o644));
        if (fd < 0) return error.Io;
        src.log_fd[s] = fd;
        return fd;
    }

    /// The per-slot lock: the copier, the gate, the close and the producer's
    /// activation take it. Non-blocking for the gate (SQLite holds locks).
    pub fn lockSlot(src: *Source, s: usize, block: bool) bool {
        const fd = src.logFd(s) catch return false;
        return sys.flock(fd, sys.LOCK_EX | (if (block) 0 else sys.LOCK_NB)) == 0;
    }

    pub fn unlockSlot(src: *Source, s: usize) void {
        if (src.log_fd[s] >= 0) _ = sys.flock(src.log_fd[s], sys.LOCK_UN);
    }

    pub fn persist(src: *Source) Error!void {
        if (sys.msync(@ptrCast(src.st), @sizeOf(State), sys.MS_SYNC) != 0) return error.Io;
    }

    /// Follow-up C: a commit's wake-up (from the post-commit WAL hook).
    /// Without a registered waiter this is one atomic add and one load: no
    /// syscall. The state is a MAP_SHARED file mapping, so a non-private
    /// futex wakes a producer in this process or another one.
    pub fn notifyCommit(src: *Source) void {
        _ = @atomicRmw(u32, &src.st.commit_seq, .Add, 1, .seq_cst);
        if (@atomicLoad(u64, &src.st.first_uncut_us, .seq_cst) == 0) _ = @cmpxchgStrong(u64, &src.st.first_uncut_us, 0, monoUs(), .seq_cst, .seq_cst);
        if (@atomicLoad(u32, &src.st.waiters, .seq_cst) == 0) return;
        if (@atomicRmw(u32, &src.st.waiters, .Xchg, 0, .seq_cst) == 0) return;
        _ = std.os.linux.futex_3arg(&src.st.commit_seq, .{ .cmd = .WAKE, .private = false }, std.math.maxInt(i32));
        _ = @atomicRmw(u64, &src.st.wakes, .Add, 1, .seq_cst);
    }

    /// Follow-up C: take (and clear) the oldest uncut commit's time.
    pub fn takeFirstUncut(src: *Source) u64 {
        return @atomicRmw(u64, &src.st.first_uncut_us, .Xchg, 0, .seq_cst);
    }

    /// Follow-up C: the current commit sequence number.
    pub fn commitSeq(src: *Source) u32 {
        return @atomicLoad(u32, &src.st.commit_seq, .seq_cst);
    }

    /// Follow-up C: sleep until a commit after `seen`, or `timeout_us`.
    pub fn waitCommit(src: *Source, seen: u32, timeout_us: u64) void {
        @atomicStore(u32, &src.st.waiters, 1, .seq_cst);
        if (@atomicLoad(u32, &src.st.commit_seq, .seq_cst) != seen) {
            @atomicStore(u32, &src.st.waiters, 0, .seq_cst);
            return;
        }
        const ts: std.os.linux.timespec = .{ .sec = @intCast(timeout_us / 1_000_000), .nsec = @intCast((timeout_us % 1_000_000) * 1000) };
        _ = std.os.linux.futex_4arg(&src.st.commit_seq, .{ .cmd = .WAIT, .private = false }, seen, &ts);
    }

    pub fn isInvalid(src: *Source) bool {
        return @atomicLoad(u32, &src.st.invalid, .seq_cst) != 0;
    }

    /// Prototype diagnostics (REPL_TRACE=1): one line per gate, close and
    /// generation decision, appended to `<main>-repl/trace.log`.
    pub fn trace(src: *Source, comptime fmt: []const u8, args: anytype) void {
        if (trace_fd == -2) {
            trace_fd = -1;
            if (sys.getenv("REPL_TRACE") != null) {
                var buf: [4096]u8 = undefined;
                const p = std.fmt.bufPrintSentinel(&buf, "{s}/trace.log", .{src.dir}, 0) catch return;
                trace_fd = sys.open(p.ptr, sys.O_WRONLY | sys.O_CREAT | sys.O_APPEND | sys.O_CLOEXEC, @as(c_uint, 0o644));
            }
        }
        if (trace_fd < 0) return;
        var line: [600]u8 = undefined;
        // Follow-up D: a CLOCK_MONOTONIC microsecond stamp, the clock the
        // benchmark's spike lines use.
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC, &ts);
        const us = @as(u64, @intCast(ts.sec)) * 1_000_000 + @as(u64, @intCast(ts.nsec)) / 1000;
        const l = std.fmt.bufPrint(&line, "{d} {d} " ++ fmt ++ "\n", .{ us, std.c.getpid() } ++ args) catch return;
        _ = sys.write(trace_fd, l.ptr, l.len);
    }

    /// Record the invalidation durably. Callers release the gate only after
    /// this returns (P-S1).
    /// Prototype diagnostics: why a discontinuity was declared.
    fn diag(src: *Source, tag: []const u8, s: usize, salts: [8]u8, mx: u32) void {
        if (src.isInvalid()) return;
        const sl = src.slot(s);
        std.debug.print("repl: discontinuity {s} pid={d} slot={d} live={x}@{d} slot={x}@{d} seal={d}:{x}@{d}\n", .{
            tag, std.c.getpid(), s, salts, mx, sl.salts, sl.copied_mx, sl.seal_kind, sl.seal_salts, sl.seal_mx,
        });
    }

    pub fn invalidate(src: *Source, reason: Reason, s: usize) Error!void {
        if (src.isInvalid()) return;
        e5Crash("before");
        src.st.reason = @intFromEnum(reason);
        src.st.inval_slot = @intCast(s);
        src.st.inval_c = src.st.slots[s].c;
        src.st.inval_time = sys.time(null);
        @atomicStore(u32, &src.st.invalid, 1, .seq_cst);
        e5Crash("unsynced");
        try src.persist();
        e5Crash("after");
    }

    /// Cut the log back to its durable length before appending.
    fn rewind(src: *Source, s: usize) Error!c_int {
        const fd = try src.logFd(s);
        if (sys.ftruncate(fd, @intCast(src.slot(s).log_len)) != 0) return error.Io;
        return fd;
    }

    fn durable(src: *Source, s: usize, fd: c_int) Error!void {
        if (sys.fsync(fd) != 0) return error.Io;
        const end = sys.lseek(fd, 0, sys.SEEK_END);
        if (end < 0) return error.Io;
        src.slot(s).log_len = @intCast(end);
    }

    fn appendRec(fd: c_int, rec: Rec, page: ?[]const u8) Error!void {
        const r = std.mem.asBytes(&rec);
        if (sys.write(fd, r.ptr, r.len) != r.len) return error.Io;
        if (page) |pg| if (sys.write(fd, pg.ptr, pg.len) != pg.len) return error.Io;
    }

    /// Start a stream (a new member identity or a re-bootstrap), at the
    /// given WAL generation and frame. Caller holds the slot lock.
    pub fn startStream(src: *Source, s: usize, stream: u32, salts: [8]u8, mx: u32, dev: u64, ino: u64) Error!void {
        const fd = try src.rewind(s);
        // c = f within the first generation, so the stream starts at c = mx.
        try appendRec(fd, .{ .kind = @intFromEnum(RecKind.stream), .pgno = stream, .dbsize = 0, .f = mx, .salts = salts, .c = mx }, null);
        try src.durable(s, fd);
        const sl = src.slot(s);
        sl.stream = stream;
        sl.salts = salts;
        sl.copied_mx = mx;
        sl.last_cksum = @splat(0);
        sl.seen_mx = mx;
        sl.empty_salts = @splat(0);
        sl.empty_c = 0;
        sl.has_empty = 0;
        sl.gen_start_c = 0;
        sl.c = mx;
        sl.seal_kind = 0;
        sl.dev = dev;
        sl.ino = ino;
        @atomicStore(u32, &sl.active, 1, .seq_cst);
        try src.persist();
    }

    /// Mark slot s as being bootstrapped (the gate refuses restarts until
    /// `startStream`). Caller holds the slot lock.
    pub fn beginStream(src: *Source, s: usize, dev: u64, ino: u64) Error!void {
        src.slot(s).dev = dev;
        src.slot(s).ino = ino;
        @atomicStore(u32, &src.slot(s).active, 2, .seq_cst);
        try src.persist();
    }

    /// End a stream (the member left the set).
    pub fn endStream(src: *Source, s: usize) Error!void {
        @atomicStore(u32, &src.slot(s).active, 0, .seq_cst);
        try src.persist();
    }

    /// The c position of (salts, mx) in slot s's stream, or null if neither
    /// the current nor the sealed generation has these salts.
    pub fn positionOf(src: *Source, s: usize, salts: [8]u8, mx: u32) ?u64 {
        const sl = src.slot(s);
        if (std.mem.eql(u8, &sl.salts, &salts)) return sl.gen_start_c + mx;
        if (sl.seal_kind != 0 and std.mem.eql(u8, &sl.seal_salts, &salts) and mx <= sl.seal_mx) return sl.seal_c - (sl.seal_mx - mx);
        if (mx == 0 and sl.has_empty != 0 and std.mem.eql(u8, &sl.empty_salts, &salts)) return sl.empty_c;
        return null;
    }

    /// Copy slot s's committed frames up to (salts, mx) from `wal_path`.
    /// Caller holds the slot lock. Frames at or below mx of the current
    /// generation cannot be overwritten meanwhile: a restart needs the gate,
    /// which needs this lock.
    pub fn copyTo(src: *Source, s: usize, wal_path: [*:0]const u8, salts: [8]u8, mx: u32, page_size: u32) Error!void {
        const sl = src.slot(s);
        if (sl.active != 1) return;
        if (src.isInvalid()) return error.Invalid;
        // A cut taken before a restart the gate allowed, or in an abandoned
        // empty generation: already copied.
        if (!std.mem.eql(u8, &sl.salts, &salts) and sl.seal_kind != 0 and
            std.mem.eql(u8, &sl.seal_salts, &salts) and mx <= sl.seal_mx) return;
        // An empty WAL file always reads as zero salts, so (salts, 0) alone
        // does not name a generation (E5 retain, E3 m3). A cut that sees an
        // empty WAL holds WAL_READ_LOCK(0) until its positions are resolved,
        // which keeps the next generation from being backfilled, restarted
        // and sealed meanwhile: if the current generation is sealed at what
        // was copied, the empty WAL came after it (a new generation), else
        // it is the abandoned empty one.
        const sealed_now = sl.seal_kind != 0 and std.mem.eql(u8, &sl.seal_salts, &sl.salts) and sl.seal_mx == sl.copied_mx;
        if (!std.mem.eql(u8, &sl.salts, &salts) and mx == 0 and sl.has_empty != 0 and !sealed_now and std.mem.eql(u8, &sl.empty_salts, &salts)) return;
        // Same salts, fewer frames than copied: a cut older than an inline
        // copy (the gate or a checkpoint copied past it), or a WAL that lost
        // committed frames. The checksum chain tells them apart.
        if (std.mem.eql(u8, &sl.salts, &salts) and mx < sl.copied_mx) {
            if (src.chainIntact(s, wal_path, page_size)) return;
            src.diag("shrink", s, salts, mx);
            try src.invalidate(.discontinuity, s);
            return error.Discontinuity;
        }
        if (!std.mem.eql(u8, &sl.salts, &salts)) {
            // A new generation. SQLite's salt chain is not a usable
            // continuity proof (E3): an empty WAL file gives a zero header,
            // CWAL recovery rebuilds -shm from the WAL file (dropping a
            // restart header that had no frames yet), and the first frame
            // written into an empty WAL file gets random salts. What matters
            // is that no frame of the current generation is lost, so a new
            // generation is accepted when
            //   - the current one is sealed at exactly what was copied (the
            //     gate or the last close saw nothing beyond it), or
            //   - the current one is empty: nothing copied and no hook ever
            //     saw a frame in it (this includes the stream origin), or
            //   - the live generation is the sealed one, resumed after a
            //     -shm rebuild (its frames up to the seal are the copied
            //     ones; the WAL file still holds them).
            const sealed = sl.seal_kind != 0 and std.mem.eql(u8, &sl.seal_salts, &sl.salts) and sl.seal_mx == sl.copied_mx;
            const empty = sl.copied_mx == 0 and @atomicLoad(u32, &sl.seen_mx, .seq_cst) == 0;
            const resumed = empty and sl.seal_kind != 0 and std.mem.eql(u8, &sl.seal_salts, &salts) and mx > sl.seal_mx;
            src.trace("newgen s={d} from={x}@{d} seen={d} to={x}@{d} sealed={} empty={} resumed={}", .{ s, sl.salts, sl.copied_mx, sl.seen_mx, salts, mx, sealed, empty, resumed });
            if (!sealed and !empty) {
                src.diag("newgen", s, salts, mx);
                try src.invalidate(.discontinuity, s);
                return error.Discontinuity;
            }
            if (e5Fault("adopt-io")) return error.Io;
            const fd = try src.rewind(s);
            const at_c = sl.gen_start_c + sl.copied_mx;
            // Base frame: 0 for a new generation; the seal for a resumed one.
            const base: u32 = if (resumed) sl.seal_mx else 0;
            try appendRec(fd, .{ .kind = @intFromEnum(RecKind.generation), .pgno = 0, .dbsize = 0, .f = base, .salts = salts, .c = at_c }, null);
            try src.durable(s, fd);
            if (empty and !resumed) {
                sl.empty_salts = sl.salts;
                sl.empty_c = at_c;
                sl.has_empty = 1;
            }
            if (!resumed and !empty) {
                // Sealed: the seal stays resolvable for cuts taken before it.
                sl.seal_c = at_c;
            }
            if (resumed) sl.seal_kind = 0;
            sl.gen_start_c = at_c - base;
            sl.salts = salts;
            sl.copied_mx = base;
            sl.last_cksum = @splat(0);
            @atomicStore(u32, &sl.seen_mx, base, .seq_cst);
            // The sealed generation stays resolvable for cuts taken before
            // the restart (positionOf).
            try src.persist();
        } else if (sl.seal_kind != 0 and std.mem.eql(u8, &sl.seal_salts, &salts) and mx > sl.seal_mx) {
            // Frames were appended after the seal: the generation did not
            // end there (a close that could not checkpoint, a refused
            // restart), so the seal no longer holds.
            sl.seal_kind = 0;
        }
        if (mx <= sl.copied_mx) return;
        // The frames already copied must still be the WAL's first ones.
        if (!src.chainIntact(s, wal_path, page_size)) {
            src.diag("chain", s, salts, mx);
            try src.invalidate(.discontinuity, s);
            return error.Discontinuity;
        }
        const wfd = sys.open(wal_path, sys.O_RDONLY | sys.O_CLOEXEC);
        if (wfd < 0) return error.Io;
        defer _ = sys.close(wfd);
        var last_ck: [8]u8 = undefined;
        const fd = try src.rewind(s);
        const frame = 24 + page_size;
        var buf = std.heap.c_allocator.alloc(u8, frame) catch return error.Io;
        defer std.heap.c_allocator.free(buf);
        var f = sl.copied_mx + 1;
        while (f <= mx) : (f += 1) {
            const off: i64 = 32 + @as(i64, f - 1) * frame;
            if (sys.pread(wfd, buf.ptr, frame, off) != frame) return error.Io;
            if (!std.mem.eql(u8, buf[8..16], &salts)) {
                src.diag("framesalt", s, salts, mx);
                try src.invalidate(.discontinuity, s);
                return error.Discontinuity;
            }
            try appendRec(fd, .{
                .kind = @intFromEnum(RecKind.frame),
                .pgno = std.mem.readInt(u32, buf[0..4], .big),
                .dbsize = std.mem.readInt(u32, buf[4..8], .big),
                .f = f,
                .salts = salts,
                .c = sl.gen_start_c + f,
            }, buf[24..]);
            @memcpy(&last_ck, buf[16..24]);
        }
        try src.durable(s, fd);
        // Durable before the gate can see it.
        observe(sl, salts, mx);
        sl.last_cksum = last_ck;
        sl.copied_mx = mx;
        sl.c = sl.gen_start_c + mx;
        try src.persist();
    }

    fn seal(src: *Source, s: usize, kind: SealKind, salts: [8]u8, mx: u32) void {
        const sl = src.slot(s);
        sl.seal_salts = salts;
        sl.seal_mx = mx;
        sl.seal_c = sl.gen_start_c + mx;
        sl.seal_kind = @intFromEnum(kind);
        src.st.seals += 1;
        src.persist() catch {};
    }

    /// Frame copied_mx of slot s's generation is still in the WAL file with
    /// the recorded salts and cumulative checksum (so are frames before it).
    fn chainIntact(src: *Source, s: usize, wal_path: [*:0]const u8, page_size: u32) bool {
        const sl = src.slot(s);
        // Unknown checksum (a stream or a resumed generation starting past
        // frame 0): nothing to compare until the next copy records one.
        if (sl.copied_mx == 0 or page_size == 0 or wal_path[0] == 0 or std.mem.allEqual(u8, &sl.last_cksum, 0)) return true;
        const wfd = sys.open(wal_path, sys.O_RDONLY | sys.O_CLOEXEC);
        if (wfd < 0) return false;
        defer _ = sys.close(wfd);
        var h: [24]u8 = undefined;
        const off: i64 = 32 + @as(i64, sl.copied_mx - 1) * (24 + @as(i64, page_size));
        if (sys.pread(wfd, &h, 24, off) != 24) return false;
        return std.mem.eql(u8, h[8..16], &sl.salts) and std.mem.eql(u8, h[16..24], &sl.last_cksum);
    }

    /// Record that frames up to mx exist in the slot's current generation.
    fn observe(sl: *SlotState, salts: [8]u8, mx: u32) void {
        if (std.mem.eql(u8, &sl.salts, &salts)) _ = @atomicRmw(u32, &sl.seen_mx, .Max, mx, .seq_cst);
    }

    /// The G1 gate: may SQLite take the read-slot range lock (4, 4) EX on
    /// slot s, which restarts or truncates its WAL? `salts`/`mx` are the
    /// live wal-index header's. Allowed when every frame is copied (the
    /// generation is sealed first), the WAL is empty, the slot has no
    /// stream, or the history is invalid; under `invalidate` at the limit,
    /// the invalidation is made durable first.
    pub fn gate(src: *Source, s: usize, path: [*:0]const u8, salts: [8]u8, mx: u32) bool {
        const sl = src.slot(s);
        const old_salts = sl.salts;
        const old_mx = sl.copied_mx;
        const ok = src.gateInner(s, path, salts, mx);
        src.trace("gate s={d} path={s} live={x}@{d} slot_before={x}@{d} slot_after={x}@{d} seal={d}:{x}@{d} active={d} stream_ok={} -> {}", .{
            s, path, salts, mx, old_salts, old_mx, sl.salts, sl.copied_mx, sl.seal_kind, sl.seal_salts, sl.seal_mx, sl.active, src.streamOf(s, path), ok,
        });
        return ok;
    }

    fn gateInner(src: *Source, s: usize, path: [*:0]const u8, salts: [8]u8, mx: u32) bool {
        const sl = src.slot(s);
        const active = @atomicLoad(u32, &sl.active, .seq_cst);
        if (active == 0 or src.isInvalid() or !src.streamOf(s, path)) return true;
        // A stream being bootstrapped: no restart until it has a position.
        if (active == 2) {
            src.st.gate_refusals += 1;
            return false;
        }
        if (!src.lockSlot(s, false)) {
            src.st.gate_refusals += 1;
            return false;
        }
        defer src.unlockSlot(s);
        if (!std.mem.eql(u8, &sl.salts, &salts)) {
            // A generation the copier has not seen: adopt it (copyTo's
            // rules), so its frames count as uncopied below. A failed
            // adoption releases the gate only if the history is already
            // invalidated (Discontinuity recorded it); any other error
            // refuses (fail closed, E5 adopt-io).
            src.copyTo(s, "", salts, 0, 0) catch return src.isInvalid();
        }
        observe(sl, salts, mx);
        if (std.mem.eql(u8, &sl.salts, &salts) and mx == sl.copied_mx) {
            src.seal(s, .restart, salts, mx);
            src.st.gate_allows += 1;
            return true;
        }
        const lag = if (std.mem.eql(u8, &sl.salts, &salts)) mx -| sl.copied_mx else mx;
        if (src.st.policy == @intFromEnum(Policy.invalidate) and src.st.limit_frames != 0 and lag >= src.st.limit_frames) {
            src.invalidate(.copy_lag, s) catch return false;
            return true;
        }
        src.st.gate_refusals += 1;
        return false;
    }

    /// The last close checkpoints and deletes the WAL: allowed only when
    /// every frame is copied, and the generation is sealed for deletion.
    pub fn closeAllows(src: *Source, s: usize, path: [*:0]const u8, salts: [8]u8, mx: u32) bool {
        const sl = src.slot(s);
        const old_salts = sl.salts;
        const old_mx = sl.copied_mx;
        const ok = src.closeAllowsInner(s, path, salts, mx);
        src.trace("close s={d} live={x}@{d} slot_before={x}@{d} slot_after={x}@{d} -> {}", .{ s, salts, mx, old_salts, old_mx, sl.salts, sl.copied_mx, ok });
        return ok;
    }

    fn closeAllowsInner(src: *Source, s: usize, path: [*:0]const u8, salts: [8]u8, mx: u32) bool {
        const sl = src.slot(s);
        const active = @atomicLoad(u32, &sl.active, .seq_cst);
        if (active == 0 or src.isInvalid() or !src.streamOf(s, path)) return true;
        if (active == 2 or !src.lockSlot(s, true)) {
            src.st.close_refusals += 1;
            return false;
        }
        defer src.unlockSlot(s);
        if (!std.mem.eql(u8, &sl.salts, &salts)) src.copyTo(s, "", salts, 0, 0) catch return src.isInvalid();
        observe(sl, salts, mx);
        if (std.mem.eql(u8, &sl.salts, &salts) and mx == sl.copied_mx) {
            src.seal(s, .delete, salts, mx);
            return true;
        }
        src.st.close_refusals += 1;
        return false;
    }

    /// Backpressure: a new write transaction on slot s fails while its
    /// uncopied frames are at the limit.
    pub fn writeBlocked(src: *Source, s: usize, path: [*:0]const u8, salts: [8]u8, mx: u32) bool {
        const sl = src.slot(s);
        // The first WAL after a stream origin is adopted by the next writer
        // that sees it, so a later ungated deletion of it is a detectable
        // discontinuity (no seal) rather than a silent origin adoption.
        if (!std.mem.eql(u8, &sl.salts, &salts) and
            @atomicLoad(u32, &sl.active, .seq_cst) == 1 and !src.isInvalid() and src.streamOf(s, path) and src.lockSlot(s, false))
        {
            defer src.unlockSlot(s);
            src.copyTo(s, "", salts, 0, 0) catch {};
        }
        observe(sl, salts, mx);
        if (src.st.policy != @intFromEnum(Policy.backpressure) or src.st.limit_frames == 0) return false;
        if (@atomicLoad(u32, &sl.active, .seq_cst) != 1 or src.isInvalid() or !src.streamOf(s, path)) return false;
        // A generation the copier has not adopted yet: all of it is uncopied
        // (the old one was sealed at what was copied).
        const lag = if (std.mem.eql(u8, &sl.salts, &salts)) mx -| sl.copied_mx else mx;
        if (lag < src.st.limit_frames) return false;
        src.st.backpressure_hits += 1;
        return true;
    }
};
