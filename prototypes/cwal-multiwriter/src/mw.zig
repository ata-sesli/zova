//! Multi-writer CWAL (MW) on real SQLite: research prototype, not Zova code.
//!
//! Implements the MW protocol of REPORT.md section 2 over unmodified SQLite
//! (vendor/sqlite3.53.4): several writer processes commit to disjoint
//! members of one set at the same time, cross-file commits stay atomic
//! across crashes, readers see one consistent cut, and both isolation modes
//! (`declared`, `occ`) give strict serializability. The unsafe variants
//! (`occ_nolock`, `si`) and the model's mutations are kept to show that the
//! tests catch each defect on real files.
//!
//! Files beside member 0 (`<dir>/m0.db`):
//! - `-mw-gate`  flock: serialises opens, closes and recovery;
//! - `-mw-alive` flock: shared per handle; exclusive means alone (recovery);
//! - `-mw-lock`  OFD byte locks: 0 page lock, 1+m reservation R[m],
//!               64+w writer slot w (held for the handle's life);
//! - `-mw-page`  shared page (seqlock, double-buffered for crash safety).
//!
//! Helpers marked "from src/cwal/cwal.zig" are copied from Zova's
//! integrated single-writer CWAL, with its fault injection. The power-loss
//! model is new (`journal`): the single-writer one keeps unsynced writes in
//! process memory, which is unsound with several processes.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");

/// 30 stores plus main (D14), and 64 writable handles (D20).
pub const max_members = 31;
pub const max_writers = 64;
const marker_table = "cwal_marker";
const wal_write_lock = 0;
const wal_ckpt_lock = 1;
const wal_header_size = 32;
const wal_frame_header_size = 24;
const shm_region_size = 32768;
const native_endian = builtin.cpu.arch.endian();
const lock_page = 0;
const lock_r0 = 1;
const lock_slot0 = 64;

pub const schema_names = [_][:0]const u8{ "main", "m1", "m2", "m3", "m4", "m5", "m6", "m7", "m8", "m9", "m10", "m11", "m12", "m13", "m14", "m15", "m16", "m17", "m18", "m19", "m20", "m21", "m22", "m23", "m24", "m25", "m26", "m27", "m28", "m29", "m30" };

comptime {
    std.debug.assert(schema_names.len == max_members);
}

pub const Error = error{
    /// A reservation or SQLite lock is held by another live handle: retry.
    Busy,
    /// Optimistic validation failed (occ), or SQLite's BUSY_SNAPSHOT.
    Conflict,
    /// A member of the transaction is fenced until recovery.
    Fenced,
    /// A snapshot could not be opened at the cut (a checkpoint passed it).
    Retry,
    /// Protocol self-check: a live commit was taken for a dead one.
    Live,
    /// Recovery refused, or the set's files contradict the protocol.
    Protocol,
    /// A member's wal-index header is invalid while no live handle can be
    /// updating it: the transaction must end, the wal-index be rebuilt
    /// outside it (under R[m] EX), and the transaction begin again (N3).
    Rebuild,
    Io,
    Sqlite,
};

fn bufPrintZ(buf: []u8, comptime fmt: []const u8, args: anytype) std.fmt.BufPrintError![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, fmt, args, 0);
}

fn envU64(name: [*:0]const u8) ?u64 {
    const value = c.getenv(name);
    if (value == null) return null;
    return std.fmt.parseInt(u64, std.mem.span(value), 10) catch null;
}

fn bit(m: usize) u32 {
    return @as(u32, 1) << @intCast(m);
}

pub fn monotonicNs() u64 {
    var ts: [2]c_long = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, @ptrCast(&ts));
    return @as(u64, @intCast(ts[0])) * 1_000_000_000 + @as(u64, @intCast(ts[1]));
}

pub fn fileSize(fd: c_int) ?i64 {
    const size = c.lseek(fd, 0, c.SEEK_END);
    return if (size < 0) null else size;
}

// ---------------------------------------------------------------------------
// Fault injection (from src/cwal/cwal.zig), protocol points and mutations
// ---------------------------------------------------------------------------

pub const fault = struct {
    var events: u64 = 0;
    var crash_at: u64 = 0;
    var rng: u64 = 0x9e3779b97f4a7c15;
    pub var powerloss: bool = false;
    /// MW_MUTATE: comma-separated protocol defects (see REPORT.md section 4).
    pub var mutate: []const u8 = "";
    pub var syncs: u64 = 0;
    var fail_tag: ?[]const u8 = null;
    var fail_at: u64 = 0;
    var fail_sticky: bool = false;
    var fail_seen: u64 = 0;
    var failures: u64 = 0;
    /// The set's stop word (power loss of every process), once mapped.
    var stop: ?*u32 = null;

    pub fn init() void {
        crash_at = envU64("CWAL_CRASH_AT") orelse 0;
        powerloss = (envU64("CWAL_POWERLOSS") orelse 0) != 0;
        if (c.getenv("MW_MUTATE")) |m| mutate = std.mem.span(m);
        rng ^= (envU64("CWAL_SEED") orelse 1) *% 0x2545f4914f6cdd1d;
        if (c.getenv("CWAL_FAIL_TAG")) |tag| fail_tag = std.mem.span(tag);
        fail_at = envU64("CWAL_FAIL_AT") orelse 0;
        fail_sticky = (envU64("CWAL_FAIL_STICKY") orelse 0) != 0;
    }

    /// Tags: write-wal, write-db, sync-wal, sync-db, truncate, rollback-truncate,
    /// rollback-fsync, discard-truncate, discard-fsync, recover-truncate,
    /// recover-fsync.
    pub fn shouldFail(tag: []const u8) bool {
        const want = fail_tag orelse return false;
        var it = std.mem.splitScalar(u8, want, ',');
        while (it.next()) |w| {
            if (!std.mem.eql(u8, tag, w)) continue;
            const n = @atomicRmw(u64, &fail_seen, .Add, 1, .seq_cst) + 1;
            if (fail_at == 0 or n < fail_at or (n > fail_at and !fail_sticky)) return false;
            _ = @atomicRmw(u64, &failures, .Add, 1, .seq_cst);
            return true;
        }
        return false;
    }

    pub fn failureCount() u64 {
        return @atomicLoad(u64, &failures, .seq_cst);
    }

    pub fn mutated(name: []const u8) bool {
        var it = std.mem.tokenizeScalar(u8, mutate, ',');
        while (it.next()) |m| if (std.mem.eql(u8, m, name)) return true;
        return false;
    }

    pub fn event(tag: []const u8) void {
        _ = tag;
        const n = @atomicRmw(u64, &events, .Add, 1, .seq_cst) + 1;
        if (crash_at != 0 and n == crash_at) crash();
        checkStop();
    }

    /// Power loss of every process: the first to see the stop word applies
    /// a random subset of its unsynced writes and dies, like the others.
    pub fn checkStop() void {
        if (!powerloss) return;
        const s = stop orelse return;
        if (@atomicLoad(u32, s, .seq_cst) != 0) crash();
    }

    pub fn requestStop() void {
        if (stop) |s| @atomicStore(u32, s, 1, .seq_cst);
    }

    pub fn random() u64 {
        rng ^= rng << 13;
        rng ^= rng >> 7;
        rng ^= rng << 17;
        return rng;
    }

    /// This process's part of a power loss: it stops here. Its unsynced
    /// writes stay in the journals until `applyPowerLoss`.
    pub fn crash() noreturn {
        die();
    }

    /// A process crash: the kernel keeps every write already issued.
    pub fn kill() noreturn {
        die();
    }

    fn die() noreturn {
        _ = c.kill(c.getpid(), c.SIGKILL);
        while (true) _ = c.pause();
    }
};

/// Named protocol points. MW_PAUSE=name[:n],... pauses at the nth time the
/// process reaches `name` (default 1): it creates
/// `<MW_PAUSE_DIR>/<MW_LABEL>.<name>.reached` and waits for `...go`.
/// MW_KILL=name[:n] kills the process there (a process crash), and
/// MW_STOP=name[:n] starts a power loss of every process there.
pub const points = struct {
    const Spec = struct { name: []const u8, nth: u32, seen: u32 = 0 };
    var pauses: [16]Spec = undefined;
    var npauses: usize = 0;
    var kills: [16]Spec = undefined;
    var nkills: usize = 0;
    var stops: [16]Spec = undefined;
    var nstops: usize = 0;
    var dir: []const u8 = ".";
    pub var label: []const u8 = "p";

    fn parse(env: [*:0]const u8, out: *[16]Spec, n: *usize) void {
        const value = c.getenv(env);
        if (value == null) return;
        var it = std.mem.tokenizeScalar(u8, std.mem.span(value), ',');
        while (it.next()) |item| {
            if (n.* == out.len) break;
            var name = item;
            var nth: u32 = 1;
            if (std.mem.indexOfScalar(u8, item, ':')) |colon| {
                name = item[0..colon];
                nth = std.fmt.parseInt(u32, item[colon + 1 ..], 10) catch 1;
            }
            out[n.*] = .{ .name = name, .nth = nth };
            n.* += 1;
        }
    }

    pub fn init() void {
        parse("MW_PAUSE", &pauses, &npauses);
        parse("MW_KILL", &kills, &nkills);
        parse("MW_STOP", &stops, &nstops);
        if (c.getenv("MW_PAUSE_DIR")) |v| dir = std.mem.span(v);
        if (c.getenv("MW_LABEL")) |v| label = std.mem.span(v);
    }

    fn matches(list: []Spec, name: []const u8) bool {
        for (list) |*s| {
            if (!std.mem.eql(u8, s.name, name)) continue;
            s.seen += 1;
            if (s.seen == s.nth) return true;
        }
        return false;
    }

    pub fn hit(name: []const u8) void {
        fault.event(name);
        debugLog("point {s}", .{name});
        if (matches(stops[0..nstops], name)) {
            fault.requestStop();
            fault.crash();
        }
        if (matches(kills[0..nkills], name)) fault.kill();
        if (matches(pauses[0..npauses], name)) pause(name);
    }

    pub fn hitm(comptime prefix: []const u8, m: usize) void {
        if (npauses == 0 and nkills == 0 and nstops == 0 and !debug_on) {
            fault.event(prefix);
            return;
        }
        var buf: [64]u8 = undefined;
        hit(std.fmt.bufPrint(&buf, prefix ++ "{d}", .{m}) catch prefix);
    }

    fn pause(name: []const u8) void {
        var buf: [1200]u8 = undefined;
        const reached = bufPrintZ(&buf, "{s}/{s}.{s}.reached", .{ dir, label, name }) catch return;
        const fd = c.open(reached.ptr, c.O_WRONLY | c.O_CREAT | c.O_CLOEXEC, @as(c_uint, 0o644));
        if (fd >= 0) _ = c.close(fd);
        const go = bufPrintZ(&buf, "{s}/{s}.{s}.go", .{ dir, label, name }) catch return;
        const deadline = monotonicNs() + 120 * std.time.ns_per_s;
        while (c.access(go.ptr, c.F_OK) != 0) {
            fault.checkStop();
            if (monotonicNs() > deadline) {
                std.debug.print("pause {s}: timed out\n", .{name});
                c._exit(5);
            }
            _ = c.usleep(1000);
        }
    }
};

var debug_on = false;
var debug_fd: c_int = -1;

fn debugLog(comptime fmt: []const u8, args: anytype) void {
    if (!debug_on or debug_fd < 0) return;
    var buf: [512]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "{d} {s}: " ++ fmt ++ "\n", .{ c.getpid(), points.label } ++ args) catch return;
    _ = c.write(debug_fd, line.ptr, line.len);
}

/// Power-loss model (CWAL_POWERLOSS). Writes go straight to the file, as
/// into the page cache every process shares. Before each write or
/// truncation, its pre-image is appended to `<path>-mw-undo` under an
/// exclusive flock on that journal, and a successful fsync of the file by
/// any process empties the journal (fsync writes back every process's
/// dirty pages). A power loss of the set sets the stop word: every process
/// dies at its next file operation, and once all are dead the harness runs
/// `applyPowerLoss`, which rolls each journal back newest first, keeping,
/// losing or tearing (in 512-byte sectors) every unsynced write.
///
/// (The shipped single-writer model kept each process's unsynced writes in
/// its own memory. With several processes that is unsound: SQLite advances
/// nBackfill after a partial checkpoint without syncing the database, so
/// other processes read, and later fsync, pages it never saw.)
const journal = struct {
    const kind_write: u32 = 1;
    const kind_truncate: u32 = 2;
    const Rec = extern struct { kind: u32, pad: u32 = 0, offset: i64, len: u64, old_size: i64 };
    const JEntry = struct { path: [:0]u8, jfd: c_int, fd: c_int, ino: u64 };
    var entries: std.ArrayList(JEntry) = .empty;
    const allocator = std.heap.c_allocator;

    fn inode(fd: c_int) u64 {
        var st: c.struct_stat = undefined;
        if (c.fstat(fd, &st) != 0) return 0;
        return st.st_ino;
    }

    fn pathInode(path: [:0]const u8) u64 {
        var st: c.struct_stat = undefined;
        if (c.stat(path.ptr, &st) != 0) return 0;
        return st.st_ino;
    }

    fn closeEntry(e: *JEntry) void {
        _ = c.close(e.jfd);
        _ = c.close(e.fd);
        allocator.free(e.path);
    }

    /// The journal for `path`, locked. (Reopened if the file was replaced.)
    fn begin(path: []const u8) *JEntry {
        var i: usize = 0;
        while (i < entries.items.len) : (i += 1) {
            const e = &entries.items[i];
            if (!std.mem.eql(u8, e.path, path)) continue;
            if (pathInode(e.path) == e.ino) {
                _ = flockTry(e.jfd, c.LOCK_EX);
                return e;
            }
            closeEntry(e);
            _ = entries.swapRemove(i);
            break;
        }
        const owned = allocator.dupeSentinel(u8, path, 0) catch @panic("oom");
        var buf: [4096]u8 = undefined;
        const jpath = bufPrintZ(&buf, "{s}-mw-undo", .{path}) catch @panic("path");
        const jfd = c.open(jpath.ptr, c.O_RDWR | c.O_CREAT | c.O_APPEND | c.O_CLOEXEC, @as(c_uint, 0o644));
        const fd = c.open(owned.ptr, c.O_RDWR | c.O_CLOEXEC);
        if (jfd < 0 or fd < 0) @panic("power-loss journal open");
        entries.append(allocator, .{ .path = owned, .jfd = jfd, .fd = fd, .ino = inode(fd) }) catch @panic("oom");
        const e = &entries.items[entries.items.len - 1];
        _ = flockTry(e.jfd, c.LOCK_EX);
        return e;
    }

    fn end(e: *JEntry) void {
        _ = flockTry(e.jfd, c.LOCK_UN);
    }

    /// Append the pre-image of writing `len` bytes at `offset` (or of
    /// truncating to `offset`) in one write, so a kill never splits it.
    fn record(e: *JEntry, kind: u32, offset: i64, len: usize) void {
        const old = fileSize(e.fd) orelse 0;
        const pre: usize = switch (kind) {
            kind_write => @intCast(@max(0, @min(@as(i64, @intCast(len)), old - offset))),
            else => @intCast(@max(0, old - offset)),
        };
        if (kind == kind_truncate and pre == 0) return;
        const rec: Rec = .{ .kind = kind, .offset = offset, .len = if (kind == kind_write) len else pre, .old_size = old };
        const buf = allocator.alloc(u8, @sizeOf(Rec) + pre) catch @panic("oom");
        defer allocator.free(buf);
        @memcpy(buf[0..@sizeOf(Rec)], std.mem.asBytes(&rec));
        if (pre != 0 and c.pread(e.fd, buf[@sizeOf(Rec)..].ptr, pre, offset) != pre) @panic("power-loss journal pre-image");
        if (c.write(e.jfd, buf.ptr, buf.len) != buf.len) @panic("power-loss journal append");
    }

    fn synced(e: *JEntry) void {
        _ = c.ftruncate(e.jfd, 0);
    }

    /// A deleted file's unsynced writes go with it.
    fn forget(path: [:0]const u8) void {
        var i: usize = 0;
        while (i < entries.items.len) {
            if (std.mem.eql(u8, entries.items[i].path, path)) {
                closeEntry(&entries.items[i]);
                _ = entries.swapRemove(i);
            } else i += 1;
        }
        var buf: [4096]u8 = undefined;
        const jpath = bufPrintZ(&buf, "{s}-mw-undo", .{path}) catch return;
        _ = c.unlink(jpath.ptr);
    }
};

/// Roll back the unsynced writes of every file in `dir` as a power loss
/// would. Run only once every process of the set is dead. Returns the
/// number of writes rolled back in whole or in part.
pub fn applyPowerLoss(dir: [:0]const u8, seed: u64) usize {
    var rng: u64 = 0x9e3779b97f4a7c15 ^ (seed *% 0x2545f4914f6cdd1d);
    const rand = struct {
        fn next(s: *u64) u64 {
            s.* ^= s.* << 13;
            s.* ^= s.* >> 7;
            s.* ^= s.* << 17;
            return s.*;
        }
    }.next;
    const allocator = std.heap.c_allocator;
    var lost: usize = 0;
    const dp = c.opendir(dir.ptr) orelse return 0;
    defer _ = c.closedir(dp);
    var names: std.ArrayList([:0]u8) = .empty;
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    while (c.readdir(dp)) |ent| {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&ent.*.d_name)));
        if (!std.mem.endsWith(u8, name, "-mw-undo")) continue;
        names.append(allocator, allocator.dupeSentinel(u8, name, 0) catch @panic("oom")) catch @panic("oom");
    }
    std.mem.sort([:0]u8, names.items, {}, struct {
        fn lt(_: void, a: [:0]u8, b: [:0]u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    for (names.items) |name| {
        var pbuf: [4096]u8 = undefined;
        const jpath = bufPrintZ(&pbuf, "{s}/{s}", .{ dir, name }) catch continue;
        var tbuf: [4096]u8 = undefined;
        const target = bufPrintZ(&tbuf, "{s}/{s}", .{ dir, name[0 .. name.len - "-mw-undo".len] }) catch continue;
        defer _ = c.unlink(jpath.ptr);
        const jfd = c.open(jpath.ptr, c.O_RDONLY | c.O_CLOEXEC);
        if (jfd < 0) continue;
        const size: usize = @intCast(fileSize(jfd) orelse 0);
        const data = allocator.alloc(u8, size) catch @panic("oom");
        defer allocator.free(data);
        const got = c.pread(jfd, data.ptr, size, 0);
        _ = c.close(jfd);
        if (got != size or size == 0) continue;
        const fd = c.open(target.ptr, c.O_RDWR | c.O_CLOEXEC);
        if (fd < 0) continue;
        defer _ = c.close(fd);
        // Record offsets, oldest first.
        var offs: std.ArrayList(usize) = .empty;
        defer offs.deinit(allocator);
        var at: usize = 0;
        while (at + @sizeOf(journal.Rec) <= size) {
            const rec = std.mem.bytesToValue(journal.Rec, data[at..][0..@sizeOf(journal.Rec)]);
            const pre: usize = if (rec.kind == journal.kind_write) @intCast(@max(0, @min(@as(i64, @intCast(rec.len)), rec.old_size - rec.offset))) else @intCast(rec.len);
            if (at + @sizeOf(journal.Rec) + pre > size) break;
            offs.append(allocator, at) catch @panic("oom");
            at += @sizeOf(journal.Rec) + pre;
        }
        var k = offs.items.len;
        while (k > 0) {
            k -= 1;
            const base = offs.items[k];
            const rec = std.mem.bytesToValue(journal.Rec, data[base..][0..@sizeOf(journal.Rec)]);
            const pre_bytes = data[base + @sizeOf(journal.Rec) ..];
            if (rec.kind == journal.kind_truncate) {
                if (rand(&rng) % 2 == 0) {
                    _ = c.pwrite(fd, pre_bytes.ptr, @intCast(rec.len), rec.offset);
                    lost += 1;
                }
                continue;
            }
            const len: usize = @intCast(rec.len);
            const sectors = (len + 511) / 512;
            const choice = rand(&rng) % 4;
            if (choice == 0) continue; // the write reached the disk
            const torn_keep = if (choice == 2) rand(&rng) % (sectors + 1) else 0;
            var undone_all = true;
            var s: usize = 0;
            while (s < sectors) : (s += 1) {
                const undo = switch (choice) {
                    1 => true,
                    2 => s >= torn_keep,
                    else => rand(&rng) % 2 == 0,
                };
                if (!undo) {
                    undone_all = false;
                    continue;
                }
                const lo = s * 512;
                const hi = @min(len, lo + 512);
                const abs_lo = rec.offset + @as(i64, @intCast(lo));
                const abs_hi = rec.offset + @as(i64, @intCast(hi));
                // Bytes inside the old file get their old contents back;
                // bytes past its end become zeros (size kept) or go (below).
                const in_old = @max(abs_lo, @min(abs_hi, rec.old_size));
                if (in_old > abs_lo) _ = c.pwrite(fd, pre_bytes[lo..].ptr, @intCast(in_old - abs_lo), abs_lo);
                if (abs_hi > in_old) {
                    var zeros: [512]u8 = @splat(0);
                    _ = c.pwrite(fd, &zeros, @intCast(abs_hi - in_old), in_old);
                }
            }
            if (undone_all and rec.offset + @as(i64, @intCast(len)) > rec.old_size) {
                if ((fileSize(fd) orelse 0) > rec.old_size) _ = c.ftruncate(fd, rec.old_size);
            }
            lost += 1;
        }
        _ = c.fsync(fd);
    }
    return lost;
}

fn truncateDurably(fd: c_int, path: [:0]const u8, size: i64, comptime tag: []const u8) Error!void {
    fault.event(tag ++ "-truncate");
    if (fault.shouldFail(tag ++ "-truncate")) return error.Io;
    const e: ?*journal.JEntry = if (fault.powerloss) journal.begin(path) else null;
    defer if (e) |x| journal.end(x);
    if (e) |x| journal.record(x, journal.kind_truncate, size, 0);
    if (c.ftruncate(fd, size) != 0) return error.Io;
    fault.event(tag ++ "-fsync");
    if (fault.shouldFail(tag ++ "-fsync")) return error.Io;
    if (c.fsync(fd) != 0) return error.Io;
    if (e) |x| journal.synced(x);
}

// ---------------------------------------------------------------------------
// Shared page
// ---------------------------------------------------------------------------

/// A commit in flight, owned by writer slot w: its write members (each with
/// an open window) and, as read-intent entries, its read-only members.
/// Present from the commit hook until the windows close (or the commit is
/// fenced or discarded); the owner holds R on every member meanwhile, so an
/// acquirer of R that finds an entry knows the owner died.
pub const Entry = extern struct {
    active: u32 = 0,
    wmask: u32 = 0,
    rmask: u32 = 0,
    _pad: u32 = 0,
    tid: u64 = 0,
    num: u64 = 0,
};

pub const Data = extern struct {
    /// Members with an open publication window (saved header in `hdr`).
    win: u32,
    /// Members of a dead or failed commit's footprint: no writer until
    /// recovery.
    fence: u32,
    /// Bumped when a commit on the member ends (window closes).
    ver: [max_members]u64,
    hdr: [max_members][48]u8,
    commit: [max_writers]Entry,
};

/// The page is updated only under the page lock: `seq` turns odd, the next
/// version is written into the other buffer, `cur` flips, `seq` turns even.
/// A holder that dies mid-update leaves `seq` odd and `cur` at the old,
/// complete version; the next holder only makes `seq` even again.
pub const Page = extern struct {
    seq: u64,
    cur: u64,
    /// Marker numbers (taken with a fetch-add).
    ctr: u64,
    /// Power-loss request for every process of the set (harness).
    stop: u32,
    _pad: u32,
    data: [2]Data,
};
const page_size = 8192;

comptime {
    std.debug.assert(@sizeOf(Page) <= page_size);
}

// ---------------------------------------------------------------------------
// VFS (from src/cwal/cwal.zig, with the MW gates)
// ---------------------------------------------------------------------------

const Kind = enum(u8) { main_db, wal, other };

const File = extern struct {
    base: c.sqlite3_file,
    real: [*c]c.sqlite3_file,
    path: [*c]const u8,
    kind: Kind,
    member: u8,
    conn_id: u32,
    shm0: ?*anyopaque,
};

var unix_vfs: [*c]c.sqlite3_vfs = null;
var mw_vfs: c.sqlite3_vfs = undefined;
var registered = false;

pub fn register() void {
    if (registered) return;
    registered = true;
    fault.init();
    points.init();
    debug_on = (envU64("MW_DEBUG") orelse 0) != 0;
    unix_vfs = c.sqlite3_vfs_find("unix");
    std.debug.assert(unix_vfs != null);
    mw_vfs = unix_vfs.*;
    mw_vfs.iVersion = 2;
    mw_vfs.pNext = null;
    mw_vfs.zName = "mw";
    mw_vfs.szOsFile = @intCast(@sizeOf(File) + @as(usize, @intCast(unix_vfs.*.szOsFile)));
    mw_vfs.xOpen = &vfsOpen;
    mw_vfs.xDelete = &vfsDelete;
    _ = c.sqlite3_vfs_register(&mw_vfs, 0);
}

var registry: [64]?*Handle = @splat(null);

fn connFor(f: *File) ?*Handle {
    if (f.conn_id == 0 or f.conn_id >= registry.len) return null;
    return registry[f.conn_id];
}

fn asFile(p: [*c]c.sqlite3_file) *File {
    return @ptrCast(@alignCast(p));
}

fn realMethods(f: *File) *const c.sqlite3_io_methods {
    return f.real.*.pMethods;
}

fn pathSlice(f: *File) []const u8 {
    return std.mem.span(f.path);
}

fn vfsOpen(vfs: [*c]c.sqlite3_vfs, name: c.sqlite3_filename, file: [*c]c.sqlite3_file, flags: c_int, out_flags: [*c]c_int) callconv(.c) c_int {
    _ = vfs;
    const f = asFile(file);
    f.base.pMethods = null;
    f.real = @ptrCast(@alignCast(@as([*]u8, @ptrCast(f)) + @sizeOf(File)));
    f.path = name;
    f.kind = if (flags & c.SQLITE_OPEN_MAIN_DB != 0) .main_db else if (flags & c.SQLITE_OPEN_WAL != 0) .wal else .other;
    f.member = 0;
    f.conn_id = 0;
    f.shm0 = null;
    if (name != null and f.kind != .other) {
        if (c.sqlite3_uri_parameter(name, "cwal")) |id| f.conn_id = std.fmt.parseInt(u32, std.mem.span(id), 10) catch 0;
        if (c.sqlite3_uri_parameter(name, "cwm")) |m| f.member = std.fmt.parseInt(u8, std.mem.span(m), 10) catch 0;
    }
    const rc = unix_vfs.*.xOpen.?(unix_vfs, name, f.real, flags, out_flags);
    if (rc != c.SQLITE_OK) {
        if (f.real.*.pMethods != null) _ = f.real.*.pMethods.*.xClose.?(f.real);
        return rc;
    }
    f.base.pMethods = &io_methods;
    if (f.kind == .main_db) {
        if (connFor(f)) |h| h.member_db[f.member] = f;
    }
    return rc;
}

fn vfsDelete(vfs: [*c]c.sqlite3_vfs, name: [*c]const u8, sync_dir: c_int) callconv(.c) c_int {
    _ = vfs;
    fault.event("delete");
    if (fault.powerloss) journal.forget(std.mem.span(name));
    return unix_vfs.*.xDelete.?(unix_vfs, name, sync_dir);
}

const io_methods = c.sqlite3_io_methods{
    // Version 2: no xFetch, so every read passes through the power-loss model.
    .iVersion = 2,
    .xClose = &ioClose,
    .xRead = &ioRead,
    .xWrite = &ioWrite,
    .xTruncate = &ioTruncate,
    .xSync = &ioSync,
    .xFileSize = &ioFileSize,
    .xLock = &ioLock,
    .xUnlock = &ioUnlock,
    .xCheckReservedLock = &ioCheckReservedLock,
    .xFileControl = &ioFileControl,
    .xSectorSize = &ioSectorSize,
    .xDeviceCharacteristics = &ioDeviceCharacteristics,
    .xShmMap = &ioShmMap,
    .xShmLock = &ioShmLock,
    .xShmBarrier = &ioShmBarrier,
    .xShmUnmap = &ioShmUnmap,
};

fn ioClose(file: [*c]c.sqlite3_file) callconv(.c) c_int {
    const f = asFile(file);
    if (f.kind == .main_db) {
        if (connFor(f)) |h| {
            if (h.member_db[f.member] == f) h.member_db[f.member] = null;
        }
    }
    return realMethods(f).xClose.?(f.real);
}

fn ioRead(file: [*c]c.sqlite3_file, buffer: ?*anyopaque, amount: c_int, offset: c.sqlite3_int64) callconv(.c) c_int {
    const f = asFile(file);
    fault.checkStop();
    return realMethods(f).xRead.?(f.real, buffer, amount, offset);
}

/// Database and WAL files are durable; temporary files need no journal.
fn journaled(f: *File) bool {
    return fault.powerloss and f.kind != .other and f.path != null;
}

/// Write through the power-loss journal (see `journal`).
fn journaledWrite(f: *File, bytes: []const u8, offset: i64) c_int {
    if (!journaled(f)) return realMethods(f).xWrite.?(f.real, bytes.ptr, @intCast(bytes.len), offset);
    const e = journal.begin(pathSlice(f));
    defer journal.end(e);
    journal.record(e, journal.kind_write, offset, bytes.len);
    return realMethods(f).xWrite.?(f.real, bytes.ptr, @intCast(bytes.len), offset);
}

fn ioWrite(file: [*c]c.sqlite3_file, buffer: ?*const anyopaque, amount: c_int, offset: c.sqlite3_int64) callconv(.c) c_int {
    const f = asFile(file);
    const tag = switch (f.kind) {
        .main_db => "write-db",
        .wal => "write-wal",
        .other => "write-other",
    };
    fault.event(tag);
    const bytes = @as([*]const u8, @ptrCast(buffer.?))[0..@intCast(amount)];
    if (f.kind == .wal) {
        if (connFor(f)) |h| {
            if (!h.observeWalWrite(f.member, bytes)) return c.SQLITE_IOERR_WRITE;
        }
    }
    if (fault.shouldFail(tag)) {
        const sectors = (bytes.len + 511) / 512;
        const keep = @min(bytes.len, (fault.random() % (sectors + 1)) * 512);
        if (keep != 0) _ = journaledWrite(f, bytes[0..keep], offset);
        return c.SQLITE_IOERR_WRITE;
    }
    return journaledWrite(f, bytes, offset);
}

fn ioTruncate(file: [*c]c.sqlite3_file, size: c.sqlite3_int64) callconv(.c) c_int {
    const f = asFile(file);
    fault.event("truncate");
    if (fault.shouldFail("truncate")) return c.SQLITE_IOERR_TRUNCATE;
    if (!journaled(f)) return realMethods(f).xTruncate.?(f.real, size);
    const e = journal.begin(pathSlice(f));
    defer journal.end(e);
    journal.record(e, journal.kind_truncate, size, 0);
    return realMethods(f).xTruncate.?(f.real, size);
}

fn ioSync(file: [*c]c.sqlite3_file, flags: c_int) callconv(.c) c_int {
    const f = asFile(file);
    fault.event("sync");
    const h = connFor(f);
    if (fault.shouldFail(switch (f.kind) {
        .main_db => "sync-db",
        .wal => "sync-wal",
        .other => "sync-other",
    })) return c.SQLITE_IOERR_FSYNC;
    _ = @atomicRmw(u64, &fault.syncs, .Add, 1, .seq_cst);
    if (h) |hh| hh.stats.syncs += 1;
    // The fsync and the journal reset are one step for other processes.
    const e: ?*journal.JEntry = if (journaled(f)) journal.begin(pathSlice(f)) else null;
    const rc = realMethods(f).xSync.?(f.real, flags);
    if (e) |x| {
        if (rc == c.SQLITE_OK) journal.synced(x);
        journal.end(x);
    }
    if (rc == c.SQLITE_OK and f.kind == .wal) {
        if (h) |hh| {
            // With synchronous=FULL SQLite syncs a member's WAL after its
            // commit frame and before publishing it. (A new WAL's header
            // is synced separately, before the frames.)
            if (hh.in_commit and hh.commit_frame & bit(f.member) != 0) {
                hh.commit_frame &= ~bit(f.member);
                points.hitm("sync-m", f.member);
            }
        }
    }
    return rc;
}

fn ioFileSize(file: [*c]c.sqlite3_file, out: [*c]c.sqlite3_int64) callconv(.c) c_int {
    const f = asFile(file);
    return realMethods(f).xFileSize.?(f.real, out);
}

fn ioLock(file: [*c]c.sqlite3_file, level: c_int) callconv(.c) c_int {
    const f = asFile(file);
    fault.event("lock");
    // An EXCLUSIVE database lock in WAL mode means a checkpoint on close
    // or leaving WAL mode: neither is part of the protocol.
    if (level == c.SQLITE_LOCK_EXCLUSIVE and f.kind == .main_db and connFor(f) != null) return c.SQLITE_BUSY;
    return realMethods(f).xLock.?(f.real, level);
}

fn ioUnlock(file: [*c]c.sqlite3_file, level: c_int) callconv(.c) c_int {
    const f = asFile(file);
    return realMethods(f).xUnlock.?(f.real, level);
}

fn ioCheckReservedLock(file: [*c]c.sqlite3_file, out: [*c]c_int) callconv(.c) c_int {
    const f = asFile(file);
    return realMethods(f).xCheckReservedLock.?(f.real, out);
}

fn ioFileControl(file: [*c]c.sqlite3_file, op: c_int, arg: ?*anyopaque) callconv(.c) c_int {
    const f = asFile(file);
    const rc = realMethods(f).xFileControl.?(f.real, op, arg);
    if (op == c.SQLITE_FCNTL_COMMIT_PHASETWO and f.kind == .main_db) {
        if (connFor(f)) |h| h.phaseTwo();
    }
    return rc;
}

fn ioSectorSize(file: [*c]c.sqlite3_file) callconv(.c) c_int {
    const f = asFile(file);
    return realMethods(f).xSectorSize.?(f.real);
}

fn ioDeviceCharacteristics(file: [*c]c.sqlite3_file) callconv(.c) c_int {
    const f = asFile(file);
    return realMethods(f).xDeviceCharacteristics.?(f.real);
}

fn ioShmMap(file: [*c]c.sqlite3_file, pg: c_int, size: c_int, extend: c_int, out: [*c]?*volatile anyopaque) callconv(.c) c_int {
    const f = asFile(file);
    const rc = realMethods(f).xShmMap.?(f.real, pg, size, extend, out);
    if (rc == c.SQLITE_OK and pg == 0 and out.* != null) f.shm0 = @volatileCast(out.*);
    return rc;
}

fn ioShmLock(file: [*c]c.sqlite3_file, offset: c_int, n: c_int, flags: c_int) callconv(.c) c_int {
    const f = asFile(file);
    fault.event("shm-lock");
    const h = connFor(f) orelse return realMethods(f).xShmLock.?(f.real, offset, n, flags);
    const m = f.member;
    const write_ex = offset == wal_write_lock and n == 1 and flags == c.SQLITE_SHM_LOCK | c.SQLITE_SHM_EXCLUSIVE;
    // SQLite's WAL write lock on m needs R[m] EX.
    // A rebuild refused under R[m] SH (N3) returns a BUSY code other than
    // SQLITE_BUSY: walIndexReadHdr passes it up at once instead of
    // retrying for about 10 s and failing with SQLITE_PROTOCOL.
    if (write_ex and !h.gateWrite(m)) return if (h.refused == .rebuild) c.SQLITE_BUSY_RECOVERY else c.SQLITE_BUSY;
    // A checkpoint (exclusive checkpoint lock) only from `checkpoint(m)`.
    if (offset == wal_ckpt_lock and n == 1 and flags == c.SQLITE_SHM_LOCK | c.SQLITE_SHM_EXCLUSIVE) {
        if (h.ckpt_member == null or h.ckpt_member.? != m) return c.SQLITE_BUSY;
    }
    const rc = realMethods(f).xShmLock.?(f.real, offset, n, flags);
    if (write_ex and rc != c.SQLITE_OK) h.writeLockFailed(m);
    if (write_ex and rc == c.SQLITE_OK) {
        h.write_locked |= bit(m);
        if (h.in_txn and h.temp_r & bit(m) == 0) h.written |= bit(m);
    }
    if (offset == wal_write_lock and n == 1 and flags == c.SQLITE_SHM_UNLOCK | c.SQLITE_SHM_EXCLUSIVE) h.writeUnlocked(m);
    return rc;
}

fn ioShmBarrier(file: [*c]c.sqlite3_file) callconv(.c) void {
    const f = asFile(file);
    fault.event("shm-barrier");
    // In a commit, the only barrier on a member after its frames are
    // written (and synced) is walIndexWriteHdr's, between the two header
    // copies. (A WAL restart's header write comes before any frame.)
    if (connFor(f)) |h| {
        const m = f.member;
        if (h.in_commit and h.frame_seen & bit(m) != 0 and h.write_locked & bit(m) != 0) points.hitm("hdr-m", m);
    }
    realMethods(f).xShmBarrier.?(f.real);
}

fn ioShmUnmap(file: [*c]c.sqlite3_file, delete_flag: c_int) callconv(.c) c_int {
    const f = asFile(file);
    return realMethods(f).xShmUnmap.?(f.real, delete_flag);
}

// ---------------------------------------------------------------------------
// WAL files and commit markers (from src/cwal/cwal.zig)
// ---------------------------------------------------------------------------

fn walChecksum(big: bool, bytes: []const u8, s: *[2]u32) void {
    const endian: std.builtin.Endian = if (big) .big else .little;
    var i: usize = 0;
    while (i < bytes.len) : (i += 8) {
        s[0] +%= std.mem.readInt(u32, bytes[i..][0..4], endian) +% s[1];
        s[1] +%= std.mem.readInt(u32, bytes[i + 4 ..][0..4], endian) +% s[0];
    }
}

const LastCommit = struct { start: i64, end: i64 = 0, writes_page: bool, page_frame: i64 = 0 };

/// The last commit in the WAL behind `fd`, as SQLite's WAL recovery would
/// accept it, and whether it writes database page `page`.
fn walLastCommit(fd: c_int, pg: u32) ?LastCommit {
    var header: [wal_header_size]u8 = undefined;
    if (c.pread(fd, &header, header.len, 0) != header.len) return null;
    const magic = std.mem.readInt(u32, header[0..4], .big);
    if (magic & 0xffff_fffe != 0x377f_0682) return null;
    const big = magic & 1 != 0;
    const psize = std.mem.readInt(u32, header[8..12], .big);
    if (psize < 512 or psize > 65536 or psize & (psize - 1) != 0) return null;
    var s: [2]u32 = .{ 0, 0 };
    walChecksum(big, header[0..24], &s);
    if (s[0] != std.mem.readInt(u32, header[24..28], .big) or s[1] != std.mem.readInt(u32, header[28..32], .big)) return null;
    const frame_size: usize = wal_frame_header_size + psize;
    const frame = std.heap.c_allocator.alloc(u8, frame_size) catch return null;
    defer std.heap.c_allocator.free(frame);
    var last: ?i64 = null;
    var prev: i64 = wal_header_size;
    var group_writes = false;
    var last_writes = false;
    var group_frame: i64 = 0;
    var last_frame: i64 = 0;
    var offset: i64 = wal_header_size;
    while (true) : (offset += @intCast(frame_size)) {
        if (c.pread(fd, frame.ptr, frame_size, offset) != frame_size) break;
        if (!std.mem.eql(u8, frame[8..16], header[16..24])) break;
        if (std.mem.readInt(u32, frame[0..4], .big) == 0) break;
        walChecksum(big, frame[0..8], &s);
        walChecksum(big, frame[wal_frame_header_size..], &s);
        if (s[0] != std.mem.readInt(u32, frame[16..20], .big) or s[1] != std.mem.readInt(u32, frame[20..24], .big)) break;
        if (std.mem.readInt(u32, frame[0..4], .big) == pg) {
            group_writes = true;
            group_frame = offset;
        }
        if (std.mem.readInt(u32, frame[4..8], .big) != 0) {
            if (last) |end| prev = end;
            last = offset + @as(i64, @intCast(frame_size));
            last_writes = group_writes;
            last_frame = group_frame;
            group_writes = false;
        }
    }
    return if (last) |end| .{ .start = prev, .end = end, .writes_page = last_writes, .page_frame = last_frame } else null;
}

const Marker = struct { txn: u64 = 0, mask: u32 = 0, root: u32 = 0 };

fn fullPath(p: []const u8) Error![:0]u8 {
    const vfs = c.sqlite3_vfs_find("unix") orelse return error.Io;
    var in: [1100]u8 = undefined;
    const z = bufPrintZ(&in, "{s}", .{p}) catch return error.Io;
    var out: [1024]u8 = @splat(0);
    if (vfs.*.xFullPathname.?(vfs, z.ptr, out.len, &out) & 0xff != c.SQLITE_OK) return error.Io;
    return std.heap.c_allocator.dupeSentinel(u8, std.mem.sliceTo(&out, 0), 0) catch error.Io;
}

const ShmHead = [136]u8;

fn readShmHead(path: [:0]const u8) ?ShmHead {
    var buf: [1100]u8 = undefined;
    const shm_path = bufPrintZ(&buf, "{s}-shm", .{path}) catch return null;
    const fd = c.open(shm_path.ptr, c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var shm: ShmHead = undefined;
    if (c.pread(fd, &shm, shm.len, 0) != shm.len) return null;
    return shm;
}

fn backfilledPast(head: ?ShmHead, wal_fd: c_int, keep: i64) bool {
    const shm = head orelse return false;
    if (!std.mem.eql(u8, shm[0..48], shm[48..96]) or shm[12] == 0) return false;
    var header: [wal_header_size]u8 = undefined;
    if (c.pread(wal_fd, &header, header.len, 0) != header.len) return false;
    if (std.mem.readInt(u32, shm[32..36], .big) == std.mem.readInt(u32, header[16..20], .big) +% 1) return true;
    if (!std.mem.eql(u8, shm[32..40], header[16..24])) return false;
    const frame_size: i64 = wal_frame_header_size + @as(i64, std.mem.readInt(u32, header[8..12], .big));
    const kept_frames = @divTrunc(keep - wal_header_size, frame_size);
    return std.mem.readInt(u32, shm[96..100], native_endian) > kept_frames;
}

/// The message of the last SQLite failure reported as error.Sqlite.
pub var last_sqlite: [256]u8 = undefined;
pub var last_sqlite_len: usize = 0;

fn sqliteErr(db: ?*c.sqlite3, what: []const u8) Error {
    const msg: []const u8 = if (db) |d| std.mem.span(c.sqlite3_errmsg(d)) else "no connection";
    const ext: c_int = if (db) |d| c.sqlite3_extended_errcode(d) else 0;
    const text = std.fmt.bufPrint(&last_sqlite, "{s}: {s} ({d})", .{ what, msg, ext }) catch last_sqlite[0..0];
    last_sqlite_len = text.len;
    return error.Sqlite;
}

fn readMarker(path: [:0]const u8) Error!Marker {
    var db: ?*c.sqlite3 = null;
    defer if (db) |d| {
        _ = c.sqlite3_close(d);
    };
    if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE, "mw") != c.SQLITE_OK) return sqliteErr(db, "marker open");
    _ = c.sqlite3_db_config(db, c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
    return markerOf(db);
}

fn lockForRepair(path: [:0]const u8) Error!*c.sqlite3 {
    var db: ?*c.sqlite3 = null;
    errdefer if (db) |d| {
        _ = c.sqlite3_close(d);
    };
    if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE, "mw") != c.SQLITE_OK) return sqliteErr(db, "repair open");
    _ = c.sqlite3_db_config(db, c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
    _ = c.sqlite3_busy_timeout(db, 1000);
    if (c.sqlite3_exec(db, "pragma locking_mode=exclusive", null, null, null) != c.SQLITE_OK) return sqliteErr(db, "repair lock");
    return switch (c.sqlite3_exec(db, "select count(*) from sqlite_schema", null, null, null) & 0xff) {
        c.SQLITE_OK => db.?,
        c.SQLITE_BUSY => error.Protocol,
        else => sqliteErr(db, "repair read"),
    };
}

fn readDatabase(db: ?*c.sqlite3, path: [:0]const u8, buf: []u8, at: i64) Error!bool {
    if (db) |d| {
        var file: ?*c.sqlite3_file = null;
        if (c.sqlite3_file_control(d, "main", c.SQLITE_FCNTL_FILE_POINTER, @ptrCast(&file)) != c.SQLITE_OK or file == null) return error.Io;
        return file.?.pMethods.*.xRead.?(file, buf.ptr, @intCast(buf.len), at) == c.SQLITE_OK;
    }
    const fd = c.open(path.ptr, c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return error.Io;
    defer _ = c.close(fd);
    return c.pread(fd, buf.ptr, buf.len, at) == buf.len;
}

fn pageCheckpointed(db: ?*c.sqlite3, path: [:0]const u8, wal_fd: c_int, pg: u32, frame: i64) Error!bool {
    var header: [wal_header_size]u8 = undefined;
    if (c.pread(wal_fd, &header, header.len, 0) != header.len) return error.Io;
    const psize: usize = std.mem.readInt(u32, header[8..12], .big);
    const buf = std.heap.c_allocator.alloc(u8, 2 * psize) catch return error.Io;
    defer std.heap.c_allocator.free(buf);
    if (c.pread(wal_fd, buf.ptr, psize, frame + wal_frame_header_size) != psize) return error.Io;
    const at: i64 = @as(i64, pg - 1) * @as(i64, @intCast(psize));
    if (!try readDatabase(db, path, buf[psize..], at)) return false;
    return std.mem.eql(u8, buf[0..psize], buf[psize..]);
}

fn tornPageCheckpointed(db: ?*c.sqlite3, path: [:0]const u8, wal_fd: c_int, start: i64, end: i64) Error!bool {
    const allocator = std.heap.c_allocator;
    var header: [wal_header_size]u8 = undefined;
    if (c.pread(wal_fd, &header, header.len, 0) != header.len) return error.Io;
    const psize: usize = std.mem.readInt(u32, header[8..12], .big);
    const frame_size: i64 = wal_frame_header_size + @as(i64, @intCast(psize));
    var earlier: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer earlier.deinit(allocator);
    var kept_pages: u32 = 0;
    var fh: [wal_frame_header_size]u8 = undefined;
    var offset: i64 = wal_header_size;
    while (offset < start) : (offset += frame_size) {
        if (c.pread(wal_fd, &fh, fh.len, offset) != fh.len) return error.Io;
        earlier.put(allocator, std.mem.readInt(u32, fh[0..4], .big), {}) catch return error.Io;
        const commit_pages = std.mem.readInt(u32, fh[4..8], .big);
        if (commit_pages != 0) kept_pages = commit_pages;
    }
    var torn: std.AutoHashMapUnmanaged(u32, i64) = .empty;
    defer torn.deinit(allocator);
    offset = start;
    while (offset < end) : (offset += frame_size) {
        if (c.pread(wal_fd, &fh, fh.len, offset) != fh.len) return error.Io;
        const pg = std.mem.readInt(u32, fh[0..4], .big);
        if (!earlier.contains(pg)) torn.put(allocator, pg, offset) catch return error.Io;
    }
    if (torn.count() == 0) return false;
    if (kept_pages == 0) {
        var db_header: [100]u8 = undefined;
        if (try readDatabase(db, path, &db_header, 0)) kept_pages = std.mem.readInt(u32, db_header[28..32], .big);
    }
    const buf = allocator.alloc(u8, 2 * psize) catch return error.Io;
    defer allocator.free(buf);
    var it = torn.iterator();
    while (it.next()) |entry| {
        const pg = entry.key_ptr.*;
        if (kept_pages != 0 and pg > kept_pages) continue;
        if (c.pread(wal_fd, buf.ptr, psize, entry.value_ptr.* + wal_frame_header_size) != psize) return error.Io;
        const at: i64 = @as(i64, pg - 1) * @as(i64, @intCast(psize));
        if (try readDatabase(db, path, buf[psize..], at) and std.mem.eql(u8, buf[0..psize], buf[psize..])) return true;
    }
    return false;
}

fn markerOf(db: ?*c.sqlite3) Error!Marker {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, "select txn, mask, (select rootpage from sqlite_schema where name = '" ++ marker_table ++ "') from " ++ marker_table ++ " where k = 0", -1, &stmt, null) != c.SQLITE_OK) return .{};
    defer _ = c.sqlite3_finalize(stmt);
    return switch (c.sqlite3_step(stmt)) {
        c.SQLITE_ROW => .{ .txn = @intCast(c.sqlite3_column_int64(stmt, 0)), .mask = @intCast(c.sqlite3_column_int64(stmt, 1)), .root = @intCast(c.sqlite3_column_int64(stmt, 2)) },
        c.SQLITE_DONE => .{},
        else => sqliteErr(db, "marker read"),
    };
}

// wal-index header fields (native byte order): szPage u16 @14, mxFrame u32
// @16, salts @32..40 (the WAL header's bytes 16..24).
fn hdrMx(h: *const [48]u8) u32 {
    return std.mem.readInt(u32, h[16..20], native_endian);
}

fn hdrSaltsEqual(a: *const [48]u8, b: *const [48]u8) bool {
    return std.mem.eql(u8, a[32..40], b[32..40]);
}

/// Whether a commit has published on a member since its window saved
/// `saved`. A WAL restart (at the commit's first frame) rewrites the live
/// header with mxFrame 0 and new salts before anything is published.
fn publishedSince(live: *const [48]u8, saved: *const [48]u8) bool {
    const mx = hdrMx(live);
    if (mx == 0) return false;
    return !hdrSaltsEqual(live, saved) or mx > hdrMx(saved);
}

// ---------------------------------------------------------------------------
// OFD and flock locks
// ---------------------------------------------------------------------------

fn ofd(fd: c_int, cmd: c_int, kind: c_int, start: i64) bool {
    var fl = std.mem.zeroes(c.struct_flock);
    fl.l_type = @intCast(kind);
    fl.l_whence = c.SEEK_SET;
    fl.l_start = start;
    fl.l_len = 1;
    while (true) {
        if (c.fcntl(fd, cmd, &fl) == 0) return true;
        if (std.c._errno().* == c.EINTR) continue;
        return false;
    }
}

/// Whether another open file description holds a lock on `byte`.
fn ofdHeld(fd: c_int, byte: i64) bool {
    var fl = std.mem.zeroes(c.struct_flock);
    fl.l_type = c.F_WRLCK;
    fl.l_whence = c.SEEK_SET;
    fl.l_start = byte;
    fl.l_len = 1;
    if (c.fcntl(fd, c.F_OFD_GETLK, &fl) != 0) return true;
    return fl.l_type != c.F_UNLCK;
}

fn flockTry(fd: c_int, op: c_int) bool {
    while (true) {
        if (c.flock(fd, op) == 0) return true;
        if (std.c._errno().* == c.EINTR) continue;
        return false;
    }
}

// ---------------------------------------------------------------------------
// Handles
// ---------------------------------------------------------------------------

pub const Mode = enum { declared, occ, occ_nolock, si };
pub const Role = enum { writer, reader };

pub const Refusal = enum { none, busy, conflict, fenced, live, protocol, rebuild };

pub const Stats = struct {
    syncs: u64 = 0,
    commits: u64 = 0,
    cross_commits: u64 = 0,
    seq_retries: u64 = 0,
    snapshot_retries: u64 = 0,
    finished_dead: u64 = 0,
    discarded_dead: u64 = 0,
    fenced_dead: u64 = 0,
    fenced_failed: u64 = 0,
    truncated_failed: u64 = 0,
    gate_refusals: u64 = 0,
    rebuild_restarts: u64 = 0,
};

pub const Options = struct {
    dir: []const u8,
    members: usize,
    role: Role,
    mode: Mode = .declared,
    /// Milliseconds a declared writer waits for a reservation.
    wait_ms: u64 = 10_000,
};

/// Recovery outcome of the last open that ran it (for the harness).
pub var last_recovery: [512]u8 = @splat(0);
pub var last_recovery_len: usize = 0;

pub const Handle = struct {
    id: u32,
    role: Role,
    mode: Mode,
    wait_ms: u64,
    nmembers: usize,
    paths: [max_members][:0]u8 = undefined,
    db: ?*c.sqlite3 = null,
    member_db: [max_members]?*File = @splat(null),
    gate_fd: c_int = -1,
    alive_fd: c_int = -1,
    lock_fd: c_int = -1,
    page_fd: c_int = -1,
    page: *Page = undefined,
    slot: ?u8 = null,
    shm_heads: [max_members]?ShmHead = @splat(null),

    // Reservations held: EX, SH, and EX taken only for SQLite's own
    // wal-index recovery outside a transaction.
    r_ex: u32 = 0,
    r_sh: u32 = 0,
    temp_r: u32 = 0,

    // Members whose wal-index must be rebuilt outside a transaction (N3).
    rebuild: u32 = 0,

    // Transaction state.
    in_txn: bool = false,
    /// The transaction's strategy, chosen at begin (D18).
    txn_mode: Mode = .declared,
    tid: u64 = 0,
    decl_r: u32 = 0,
    decl_w: u32 = 0,
    cut: [max_members][48]u8 = undefined,
    cut_win: u32 = 0,
    cut_ver: [max_members]u64 = @splat(0),
    accessed: u32 = 0,
    written: u32 = 0,
    write_locked: u32 = 0,
    marker_num: u64 = 0,
    in_commit: bool = false,
    hook_w: u32 = 0,
    hook_ro: u32 = 0,
    frame_seen: u32 = 0,
    commit_frame: u32 = 0,
    any_commit_frame: bool = false,
    refused: Refusal = .none,
    ckpt_member: ?u8 = null,
    stats: Stats = .{},
    recovered: bool = false,

    pub fn open(opts: Options) Error!*Handle {
        register();
        const h = std.heap.c_allocator.create(Handle) catch return error.Io;
        errdefer std.heap.c_allocator.destroy(h);
        h.* = .{ .id = 0, .role = opts.role, .mode = opts.mode, .wait_ms = opts.wait_ms, .nmembers = opts.members };
        if (opts.members == 0 or opts.members > max_members) return error.Protocol;
        for (1..registry.len) |i| {
            if (registry[i] == null) {
                h.id = @intCast(i);
                break;
            }
        }
        if (h.id == 0) return error.Io;
        for (0..opts.members) |m| {
            var buf: [1100]u8 = undefined;
            const p = std.fmt.bufPrint(&buf, "{s}/m{d}.db", .{ opts.dir, m }) catch return error.Io;
            h.paths[m] = try fullPath(p);
        }
        if (debug_on and debug_fd < 0) {
            var buf: [1100]u8 = undefined;
            const p = bufPrintZ(&buf, "{s}-mw-debug", .{h.paths[0]}) catch return error.Io;
            debug_fd = c.open(p.ptr, c.O_WRONLY | c.O_CREAT | c.O_APPEND | c.O_CLOEXEC, @as(c_uint, 0o644));
        }
        registry[h.id] = h;
        errdefer registry[h.id] = null;
        try h.openCoordination();
        errdefer h.closeFiles();
        defer _ = c.flock(h.gate_fd, c.LOCK_UN);
        points.hit("open-sqlite");
        try h.openSqlite();
        // A handle that held -alive may have died while this one mapped the
        // wal-indexes, so SQLite may have rebuilt one from a WAL that ends
        // in a dead commit's frames. If this handle is alone now, recover.
        if (!h.recovered and flockTry(h.alive_fd, c.LOCK_EX | c.LOCK_NB)) {
            debugLog("alone after mapping: recover", .{});
            h.closeSqlite();
            try h.recover();
            h.resetPage();
            try h.openSqlite();
        }
        if (!flockTry(h.alive_fd, c.LOCK_SH)) return error.Io;
        return h;
    }

    fn openLockFile(h: *Handle, comptime suffix: []const u8) Error!c_int {
        var buf: [1100]u8 = undefined;
        const p = bufPrintZ(&buf, "{s}-mw-" ++ suffix, .{h.paths[0]}) catch return error.Io;
        const fd = c.open(p.ptr, c.O_RDWR | c.O_CREAT | c.O_CLOEXEC, @as(c_uint, 0o644));
        if (fd < 0) return error.Io;
        return fd;
    }

    fn openCoordination(h: *Handle) Error!void {
        h.gate_fd = try h.openLockFile("gate");
        if (!flockTry(h.gate_fd, c.LOCK_EX)) return error.Io;
        h.alive_fd = try h.openLockFile("alive");
        h.lock_fd = try h.openLockFile("lock");
        h.page_fd = try h.openLockFile("page");
        const size = fileSize(h.page_fd) orelse return error.Io;
        if (size < page_size and c.ftruncate(h.page_fd, page_size) != 0) return error.Io;
        const mapped = c.mmap(null, page_size, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, h.page_fd, 0);
        if (mapped == null or @intFromPtr(mapped) == std.math.maxInt(usize)) return error.Io;
        h.page = @ptrCast(@alignCast(mapped));
        fault.stop = &h.page.stop;
        if (flockTry(h.alive_fd, c.LOCK_EX | c.LOCK_NB)) {
            // Alone: a power loss requested earlier has happened.
            @atomicStore(u32, &h.page.stop, 0, .seq_cst);
            for (0..h.nmembers) |m| h.shm_heads[m] = readShmHead(h.paths[m]);
            try h.recover();
            h.resetPage();
            h.recovered = true;
        }
        // flock conversion is not atomic; the gate keeps others out.
        if (!flockTry(h.alive_fd, c.LOCK_SH)) return error.Io;
        if (h.role == .writer) try h.claimSlot();
    }

    fn claimSlot(h: *Handle) Error!void {
        for (0..max_writers) |w| {
            if (!ofd(h.lock_fd, c.F_OFD_SETLK, c.F_WRLCK, lock_slot0 + @as(i64, @intCast(w)))) continue;
            h.pageLock();
            const active = h.view().commit[w].active != 0;
            h.pageUnlock();
            if (active) {
                // A dead writer's entry: left for a death check.
                _ = ofd(h.lock_fd, c.F_OFD_SETLK, c.F_UNLCK, lock_slot0 + @as(i64, @intCast(w)));
                continue;
            }
            h.slot = @intCast(w);
            return;
        }
        return error.Busy;
    }

    fn openSqlite(h: *Handle) Error!void {
        var uri_buf: [1200]u8 = undefined;
        const main_uri = bufPrintZ(&uri_buf, "file:{s}?cwal={d}&cwm=0", .{ h.paths[0], h.id }) catch return error.Io;
        var db: ?*c.sqlite3 = null;
        if (c.sqlite3_open_v2(main_uri.ptr, &db, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_URI, "mw") != c.SQLITE_OK) {
            const err = sqliteErr(db, "open");
            if (db) |d| _ = c.sqlite3_close(d);
            return err;
        }
        h.db = db;
        _ = c.sqlite3_db_config(db, c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
        _ = c.sqlite3_busy_handler(db, &busyHandler, h);
        _ = c.sqlite3_wal_autocheckpoint(db, 0);
        for (1..h.nmembers) |i| {
            var sql_buf: [1300]u8 = undefined;
            const sql = bufPrintZ(&sql_buf, "attach 'file:{s}?cwal={d}&cwm={d}' as {s}", .{ h.paths[i], h.id, i, schema_names[i] }) catch return error.Io;
            try h.exec(sql);
        }
        for (0..h.nmembers) |i| {
            var sql_buf: [128]u8 = undefined;
            try h.exec(bufPrintZ(&sql_buf, "pragma {s}.synchronous=full", .{schema_names[i]}) catch return error.Io);
            var stmt: ?*c.sqlite3_stmt = null;
            const q = bufPrintZ(&sql_buf, "pragma {s}.journal_mode", .{schema_names[i]}) catch return error.Io;
            if (c.sqlite3_prepare_v2(db, q.ptr, -1, &stmt, null) != c.SQLITE_OK) return sqliteErr(db, "journal_mode");
            defer _ = c.sqlite3_finalize(stmt);
            if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return sqliteErr(db, "journal_mode");
            if (!std.mem.eql(u8, std.mem.span(c.sqlite3_column_text(stmt, 0)), "wal")) return error.Protocol;
        }
        // Map every member's wal-index.
        for (0..h.nmembers) |i| {
            var sql_buf: [96]u8 = undefined;
            try h.exec(bufPrintZ(&sql_buf, "select count(*) from {s}.sqlite_schema", .{schema_names[i]}) catch return error.Io);
            if (h.member_db[i] == null) return error.Protocol;
        }
        _ = c.sqlite3_commit_hook(db, &commitHook, h);
        _ = c.sqlite3_rollback_hook(db, &rollbackHook, h);
    }

    fn closeSqlite(h: *Handle) void {
        if (h.db) |d| _ = c.sqlite3_close(d);
        h.db = null;
    }

    fn closeFiles(h: *Handle) void {
        inline for (.{ "gate_fd", "alive_fd", "lock_fd" }) |field| {
            if (@field(h, field) >= 0) _ = c.close(@field(h, field));
            @field(h, field) = -1;
        }
        if (h.page_fd >= 0) {
            _ = c.munmap(@ptrCast(h.page), page_size);
            _ = c.close(h.page_fd);
            h.page_fd = -1;
            fault.stop = null;
        }
    }

    pub fn close(h: *Handle) void {
        if (h.in_txn) h.rollback();
        _ = flockTry(h.gate_fd, c.LOCK_EX);
        h.closeSqlite();
        registry[h.id] = null;
        // Closing the lock file releases its OFD locks (slot, reservations).
        h.closeFiles();
        std.heap.c_allocator.destroy(h);
    }

    // -- SQL helpers --------------------------------------------------------

    pub fn exec(h: *Handle, sql: [:0]const u8) Error!void {
        const rc = c.sqlite3_exec(h.db, sql.ptr, null, null, null);
        if (rc != c.SQLITE_OK) {
            const err = h.mapError(rc);
            if (err == error.Sqlite) {
                const more = std.fmt.bufPrint(last_sqlite[last_sqlite_len..], " in \"{s}\"", .{sql}) catch "";
                last_sqlite_len += more.len;
            }
            return err;
        }
    }

    /// The protocol error behind a failed SQLite call.
    pub fn mapError(h: *Handle, rc: c_int) Error {
        if (h.refused != .none) {
            const r = h.refused;
            return switch (r) {
                .busy => error.Busy,
                .conflict => error.Conflict,
                .fenced => error.Fenced,
                .live => error.Live,
                .protocol => error.Protocol,
                .rebuild => error.Rebuild,
                .none => unreachable,
            };
        }
        const ext = c.sqlite3_extended_errcode(h.db);
        if (ext == c.SQLITE_BUSY_SNAPSHOT) return error.Conflict;
        if (ext == c.SQLITE_ERROR_SNAPSHOT) return error.Retry;
        return switch (rc & 0xff) {
            c.SQLITE_BUSY, c.SQLITE_LOCKED => error.Busy,
            c.SQLITE_IOERR, c.SQLITE_FULL, c.SQLITE_CORRUPT, c.SQLITE_CANTOPEN => error.Io,
            else => sqliteErr(h.db, "statement"),
        };
    }

    fn busyHandler(arg: ?*anyopaque, count: c_int) callconv(.c) c_int {
        const h: *Handle = @ptrCast(@alignCast(arg.?));
        if (h.refused != .none) return 0;
        fault.checkStop();
        if (count > 25_000) return 0;
        _ = c.usleep(200);
        return 1;
    }

    // -- Page -----------------------------------------------------------------

    fn pageLock(h: *Handle) void {
        while (!ofd(h.lock_fd, c.F_OFD_SETLKW, c.F_WRLCK, lock_page)) {
            fault.checkStop();
            _ = c.usleep(100);
        }
        const p = h.page;
        // A holder died mid-update: its version never became current.
        if (@atomicLoad(u64, &p.seq, .seq_cst) & 1 != 0) _ = @atomicRmw(u64, &p.seq, .Add, 1, .seq_cst);
    }

    fn pageUnlock(h: *Handle) void {
        _ = ofd(h.lock_fd, c.F_OFD_SETLK, c.F_UNLCK, lock_page);
    }

    /// The current version, under the page lock.
    fn view(h: *Handle) *Data {
        return &h.page.data[@atomicLoad(u64, &h.page.cur, .seq_cst) & 1];
    }

    /// Start an update under the page lock: returns the next version,
    /// initialised from the current one.
    fn pageBegin(h: *Handle) *Data {
        const p = h.page;
        _ = @atomicRmw(u64, &p.seq, .Add, 1, .seq_cst);
        const cur = @atomicLoad(u64, &p.cur, .seq_cst) & 1;
        p.data[cur ^ 1] = p.data[cur];
        return &p.data[cur ^ 1];
    }

    /// Publish the next version. `quiet` (mutation no-solo-window only)
    /// leaves `seq` as readers last saw it.
    fn pageCommit(h: *Handle, quiet: bool) void {
        const p = h.page;
        points.hit("page");
        const cur = @atomicLoad(u64, &p.cur, .seq_cst) & 1;
        @atomicStore(u64, &p.cur, cur ^ 1, .seq_cst);
        if (quiet) {
            _ = @atomicRmw(u64, &p.seq, .Sub, 1, .seq_cst);
        } else {
            _ = @atomicRmw(u64, &p.seq, .Add, 1, .seq_cst);
        }
    }

    /// Lock-free copy of the current version; returns its (even) seq.
    fn readPage(h: *Handle, out: *Data) u64 {
        const p = h.page;
        var spins: u32 = 0;
        while (true) {
            fault.checkStop();
            const s1 = @atomicLoad(u64, &p.seq, .seq_cst);
            if (s1 & 1 != 0) {
                spins += 1;
                if (spins % 1000 == 0 and ofd(h.lock_fd, c.F_OFD_SETLK, c.F_WRLCK, lock_page)) {
                    if (@atomicLoad(u64, &p.seq, .seq_cst) == s1) _ = @atomicRmw(u64, &p.seq, .Add, 1, .seq_cst);
                    h.pageUnlock();
                }
                _ = c.usleep(20);
                continue;
            }
            const cur = @atomicLoad(u64, &p.cur, .seq_cst) & 1;
            const src: *volatile Data = &p.data[cur];
            out.* = src.*;
            if (@atomicRmw(u64, &p.seq, .Add, 0, .seq_cst) == s1) return s1;
            h.stats.seq_retries += 1;
        }
    }

    fn resetPage(h: *Handle) void {
        const p = h.page;
        const seq = @atomicLoad(u64, &p.seq, .seq_cst);
        p.data = std.mem.zeroes([2]Data);
        @atomicStore(u64, &p.cur, 0, .seq_cst);
        @atomicStore(u32, &p.stop, 0, .seq_cst);
        @atomicStore(u64, &p.seq, (seq | 1) + 1, .seq_cst);
    }

    // -- wal-index headers ----------------------------------------------------

    /// Whether a wal-index header is one SQLite accepts (walIndexTryHdr):
    /// both copies equal, initialised, and its checksum valid.
    fn hdrValid(a: *const [48]u8, b: *const [48]u8) bool {
        if (!std.mem.eql(u8, a, b) or a[12] != 1) return false;
        var s: [2]u32 = .{ 0, 0 };
        walChecksum(native_endian == .big, a[0..40], &s);
        return s[0] == std.mem.readInt(u32, a[40..44], native_endian) and s[1] == std.mem.readInt(u32, a[44..48], native_endian);
    }

    /// Read both copies (copy 0 first: SQLite writes copy 1, then copy 0).
    fn readHeader(f: *File, out: *[48]u8) ?bool {
        const shm: [*]volatile u8 = @ptrCast(f.shm0 orelse return null);
        var second: [48]u8 = undefined;
        for (out, 0..) |*b, i| b.* = shm[i];
        realMethods(f).xShmBarrier.?(f.real);
        for (&second, 0..) |*b, i| b.* = shm[48 + i];
        return hdrValid(out, &second);
    }

    /// Whether member m's live wal-index header is valid now.
    fn shmHeaderValid(h: *Handle, m: usize) bool {
        const f = h.member_db[m] orelse return false;
        var hdr: [48]u8 = undefined;
        return readHeader(f, &hdr) orelse false;
    }

    /// A member's live wal-index header. Only a holder of R[m] EX updates
    /// it, so an invalid header is definitive when the caller holds R[m]
    /// (`held`) or can take R[m] EX now: its writer died between the two
    /// copies, or the wal-index is uninitialised. That needs a rebuild
    /// (error.Rebuild, N3). Otherwise a live writer is publishing: wait.
    fn liveHeader(h: *Handle, m: usize, out: *[48]u8, held: bool) Error!void {
        const f = h.member_db[m] orelse return error.Protocol;
        var tries: u32 = 0;
        while (true) : (tries += 1) {
            if (readHeader(f, out) orelse return error.Protocol) return;
            if (held) return h.needRebuild(m);
            if (tries % 256 == 255 and h.tryR(m, true)) {
                const valid = readHeader(f, out) orelse false;
                _ = ofd(h.lock_fd, c.F_OFD_SETLK, c.F_UNLCK, rByte(m));
                if (!valid) return h.needRebuild(m);
                return;
            }
            if (tries > 100_000) return error.Protocol;
            _ = c.usleep(10);
        }
    }

    fn needRebuild(h: *Handle, m: usize) Error {
        debugLog("m{d}: wal-index needs a rebuild", .{m});
        h.rebuild |= bit(m);
        return error.Rebuild;
    }

    /// Rebuild the wal-index of each member in `mask`, outside a
    /// transaction: a read of the member makes SQLite run its recovery,
    /// which gateWrite grants under R[m] EX.
    fn rebuildMembers(h: *Handle, mask: u32) Error!void {
        for (0..h.nmembers) |m| {
            if (mask & bit(m) == 0) continue;
            var buf: [96]u8 = undefined;
            h.exec(bufPrintZ(&buf, "select count(*) from {s}.sqlite_schema", .{schema_names[m]}) catch return error.Io) catch |err| {
                debugLog("rebuild m{d} failed: {s}", .{ m, @errorName(err) });
                return error.Busy;
            };
            h.rebuild &= ~bit(m);
            points.hitm("rebuilt-m", m);
        }
    }

    // -- Reservations ---------------------------------------------------------

    fn rByte(m: usize) i64 {
        return lock_r0 + @as(i64, @intCast(m));
    }

    fn tryR(h: *Handle, m: usize, ex: bool) bool {
        return ofd(h.lock_fd, c.F_OFD_SETLK, if (ex) c.F_WRLCK else c.F_RDLCK, rByte(m));
    }

    fn dropR(h: *Handle, m: usize) void {
        _ = ofd(h.lock_fd, c.F_OFD_SETLK, c.F_UNLCK, rByte(m));
        h.r_ex &= ~bit(m);
        h.r_sh &= ~bit(m);
        h.temp_r &= ~bit(m);
    }

    fn releaseAll(h: *Handle) void {
        for (0..h.nmembers) |m| {
            if ((h.r_ex | h.r_sh) & bit(m) != 0) h.dropR(m);
        }
    }

    /// Take R[m] (waiting up to `wait_ms` if `wait`), then run the death
    /// check. On error R[m] is not held.
    fn acquireR(h: *Handle, m: usize, ex: bool, wait: bool) Error!void {
        const deadline = monotonicNs() + h.wait_ms * std.time.ns_per_ms;
        while (!h.tryR(m, ex)) {
            if (!wait or monotonicNs() > deadline) return error.Busy;
            fault.checkStop();
            _ = c.usleep(100);
        }
        h.pageLock();
        h.deathCheck(m, ex) catch |err| {
            h.pageUnlock();
            _ = ofd(h.lock_fd, c.F_OFD_SETLK, c.F_UNLCK, rByte(m));
            return err;
        };
        h.pageUnlock();
        if (ex) h.r_ex |= bit(m) else h.r_sh |= bit(m);
        if (ex) points.hitm("rex-m", m) else points.hitm("rsh-m", m);
    }

    fn slotAlive(h: *Handle, w: usize) bool {
        if (h.slot != null and h.slot.? == w) return true;
        return ofdHeld(h.lock_fd, lock_slot0 + @as(i64, @intCast(w)));
    }

    /// Called holding R[m] and the page lock. An entry that names m as a
    /// write member, or (for EX) as a read member, belongs to a writer that
    /// no longer holds R[m]: it died, or failed and could not undo.
    fn deathCheck(h: *Handle, m: usize, ex: bool) Error!void {
        const cur = h.view();
        var dead: [max_writers]usize = undefined;
        var ndead: usize = 0;
        for (cur.commit, 0..) |e, w| {
            if (e.active == 0) continue;
            if (e.wmask & bit(m) != 0 or (ex and e.rmask & bit(m) != 0)) {
                dead[ndead] = w;
                ndead += 1;
            }
        }
        for (dead[0..ndead]) |w| {
            if (h.slotAlive(w)) {
                std.debug.print("LIVE: t{d} (slot {d}) is alive but R[m{d}] was free\n", .{ cur.commit[w].tid, w, m });
                debugLog("LIVE violation t{d} m{d}", .{ cur.commit[w].tid, m });
                return error.Live;
            }
        }
        for (dead[0..ndead]) |w| {
            const e = h.view().commit[w];
            debugLog("dead commit t{d} wmask={x} rmask={x} found on m{d}", .{ e.tid, e.wmask, e.rmask, m });
            const solo = @popCount(e.wmask) == 1 and e.wmask & bit(m) != 0;
            if (fault.mutated("no-death-check") or (fault.mutated("no-death-fence"))) {
                const d = h.pageBegin();
                d.win &= ~e.wmask;
                d.commit[w] = .{};
                h.pageCommit(false);
                continue;
            }
            if (solo) {
                var live: [48]u8 = undefined;
                try h.liveHeader(m, &live, true);
                if (publishedSince(&live, &h.view().hdr[m])) {
                    // Published on its one member: finish it.
                    const d = h.pageBegin();
                    d.win &= ~bit(m);
                    d.ver[m] += 1;
                    d.commit[w] = .{};
                    h.pageCommit(false);
                    h.stats.finished_dead += 1;
                } else {
                    // Not published: discard its frames durably, so a crash
                    // cannot bring it back after commits that read around it.
                    if (!fault.mutated("no-solo-discard")) {
                        h.discardUnpublished(m, "discard") catch {
                            const d = h.pageBegin();
                            d.fence |= e.wmask | e.rmask;
                            d.commit[w] = .{};
                            h.pageCommit(false);
                            return error.Fenced;
                        };
                    }
                    const d = h.pageBegin();
                    d.win &= ~bit(m);
                    d.commit[w] = .{};
                    h.pageCommit(false);
                    h.stats.discarded_dead += 1;
                }
                continue;
            }
            const d = h.pageBegin();
            d.fence |= if (fault.mutated("fence-wset-only")) e.wmask else e.wmask | e.rmask;
            d.commit[w] = .{};
            h.pageCommit(false);
            h.stats.fenced_dead += 1;
            return error.Fenced;
        }
        if (h.view().fence & bit(m) != 0) return error.Fenced;
    }

    /// Durably truncate member m's WAL to its published end, under SQLite's
    /// WAL write lock (taken directly; the caller holds R[m]).
    fn discardUnpublished(h: *Handle, m: usize, comptime tag: []const u8) Error!void {
        const f = h.member_db[m] orelse return error.Protocol;
        const deadline = monotonicNs() + 2_000_000_000;
        while (realMethods(f).xShmLock.?(f.real, wal_write_lock, 1, c.SQLITE_SHM_LOCK | c.SQLITE_SHM_EXCLUSIVE) != c.SQLITE_OK) {
            if (monotonicNs() > deadline) return error.Busy;
            _ = c.usleep(100);
        }
        defer _ = realMethods(f).xShmLock.?(f.real, wal_write_lock, 1, c.SQLITE_SHM_UNLOCK | c.SQLITE_SHM_EXCLUSIVE);
        var hdr: [48]u8 = undefined;
        try h.liveHeader(m, &hdr, true);
        var buf: [1100]u8 = undefined;
        const wal = bufPrintZ(&buf, "{s}-wal", .{h.paths[m]}) catch return error.Io;
        const fd = c.open(wal.ptr, c.O_RDWR | c.O_CLOEXEC);
        if (fd < 0) return;
        defer _ = c.close(fd);
        const mx = hdrMx(&hdr);
        var keep: i64 = 0;
        if (mx != 0) {
            const sz: u32 = std.mem.readInt(u16, hdr[14..16], native_endian);
            const psize = (sz & 0xfe00) + ((sz & 1) << 16);
            var file_hdr: [wal_header_size]u8 = undefined;
            if (c.pread(fd, &file_hdr, file_hdr.len, 0) != file_hdr.len or !std.mem.eql(u8, file_hdr[16..24], hdr[32..40])) return error.Protocol;
            keep = wal_header_size + @as(i64, mx) * (wal_frame_header_size + psize);
        }
        const size = fileSize(fd) orelse return error.Io;
        debugLog(tag ++ " m{d} mx={d} size={d} keep={d}", .{ m, mx, size, keep });
        if (size <= keep) return;
        try truncateDurably(fd, wal, keep, tag);
    }

    // -- VFS gate ---------------------------------------------------------------

    /// SQLite asks for member m's WAL write lock.
    fn gateWrite(h: *Handle, m: u8) bool {
        if (h.r_ex & bit(m) != 0) return true;
        // With an invalid header, SQLite asks for the lock to rebuild the
        // wal-index, not to write (a write after an invalid header ends in
        // SQLITE_BUSY_SNAPSHOT, before any frame).
        const rebuild = !h.shmHeaderValid(m);
        if (h.role == .writer and h.in_txn and !rebuild) {
            if (h.txn_mode == .declared and !fault.mutated("no-footprint-gate")) {
                // Writing an undeclared member.
                h.stats.gate_refusals += 1;
                h.refused = .protocol;
                return false;
            }
            return h.firstWrite(m);
        }
        // A wal-index rebuild (SQLite's own recovery). A transaction that
        // holds R[m] SH cannot upgrade it without risking a deadlock: it
        // ends and rebuilds outside (N3).
        if (h.r_sh & bit(m) != 0) {
            if (h.in_txn) {
                h.refused = .rebuild;
                h.rebuild |= bit(m);
            }
            return false;
        }
        h.acquireR(m, true, false) catch |err| switch (err) {
            // A fenced member stays readable, and its wal-index may need
            // rebuilding (every process that had its -shm open is gone).
            // The rebuild writes no file; the fence keeps every writer and
            // checkpointer off m, and its windows stay open, so readers
            // still see m as it was before the dead commit.
            // error.Rebuild: the death check itself needs the header; the
            // dead commit is handled at the next acquisition, after the
            // rebuild (its window stays open meanwhile).
            error.Fenced, error.Rebuild => {
                if (err == error.Fenced and fault.mutated("no-fenced-rebuild")) return false;
                if (!h.tryR(m, true)) return false;
                h.r_ex |= bit(m);
            },
            else => return false,
        };
        h.temp_r |= bit(m);
        return true;
    }

    /// occ, occ_nolock, si: R[m] EX at the first write to m, which must be
    /// unchanged since the transaction's cut.
    fn firstWrite(h: *Handle, m: u8) bool {
        h.acquireR(m, true, false) catch |err| {
            h.refused = switch (err) {
                error.Fenced => .fenced,
                error.Live => .live,
                error.Busy => .busy,
                error.Rebuild => .rebuild,
                else => .protocol,
            };
            return false;
        };
        var live: [48]u8 = undefined;
        h.pageLock();
        const cur = h.view();
        const changed = h.cut_win & bit(m) != 0 or cur.win & bit(m) != 0 or cur.ver[m] != h.cut_ver[m] or
            (h.liveHeader(m, &live, true) catch |err| return h.refuseWrite(m, if (err == error.Rebuild) .rebuild else .protocol)) == {} and
                (hdrMx(&live) != hdrMx(&h.cut[m]) or !hdrSaltsEqual(&live, &h.cut[m]));
        h.pageUnlock();
        if (changed) return h.refuseWrite(m, .conflict);
        return true;
    }

    fn refuseWrite(h: *Handle, m: u8, why: Refusal) bool {
        h.dropR(m);
        h.refused = why;
        return false;
    }

    fn writeLockFailed(h: *Handle, m: u8) void {
        if (h.temp_r & bit(m) != 0) h.dropR(m);
    }

    fn writeUnlocked(h: *Handle, m: u8) void {
        h.write_locked &= ~bit(m);
        if (h.temp_r & bit(m) != 0) {
            h.dropR(m);
            return;
        }
        if (h.in_commit) {
            // C7: drop R[m] together with SQLite's write lock, before the
            // window closes.
            if (fault.mutated("early-release") and h.r_ex & bit(m) != 0) h.dropR(m);
            points.hitm("wunlock-m", m);
        }
    }

    fn observeWalWrite(h: *Handle, m: u8, bytes: []const u8) bool {
        if (bytes.len != wal_frame_header_size or std.mem.readInt(u32, bytes[4..8], .big) == 0) {
            if (h.in_commit and h.frame_seen & bit(m) == 0) {
                h.frame_seen |= bit(m);
                points.hitm("write-m", m);
            }
            return true;
        }
        if (!h.in_commit) {
            debugLog("refused commit frame outside a commit (m{d})", .{m});
            return fault.mutated("no-frame-guard");
        }
        if (h.frame_seen & bit(m) == 0) {
            h.frame_seen |= bit(m);
            points.hitm("write-m", m);
        }
        h.any_commit_frame = true;
        h.commit_frame |= bit(m);
        return true;
    }

    // -- Transactions ------------------------------------------------------------

    /// Copy the cut: each member's saved header if its window is open, its
    /// live header otherwise, all under one unchanged `seq`.
    fn takeCut(h: *Handle) Error!void {
        var d: Data = undefined;
        while (true) {
            const s1 = h.readPage(&d);
            h.cut_win = d.win;
            for (0..h.nmembers) |m| {
                h.cut_ver[m] = d.ver[m];
                if (d.win & bit(m) != 0 and !fault.mutated("no-window-cut")) {
                    h.cut[m] = d.hdr[m];
                    var live: [48]u8 = undefined;
                    try h.liveHeader(m, &live, (h.r_ex | h.r_sh) & bit(m) != 0);
                    if (!hdrSaltsEqual(&live, &d.hdr[m])) {
                        // The window's commit restarted the WAL (only after a
                        // full checkpoint): the saved state is the database
                        // file alone.
                        std.mem.writeInt(u32, h.cut[m][16..20], 0, native_endian);
                        @memcpy(h.cut[m][32..40], live[32..40]);
                        debugLog("cut m{d}: synthetic (window mx={d}, live mx={d})", .{ m, hdrMx(&d.hdr[m]), hdrMx(&live) });
                    }
                } else {
                    try h.liveHeader(m, &h.cut[m], (h.r_ex | h.r_sh) & bit(m) != 0);
                }
                points.hitm("cut-m", m);
            }
            if (@atomicRmw(u64, &h.page.seq, .Add, 0, .seq_cst) == s1) return;
            h.stats.seq_retries += 1;
        }
    }

    fn resetTxn(h: *Handle) void {
        h.in_txn = false;
        h.txn_mode = h.mode;
        h.accessed = 0;
        h.written = 0;
        h.decl_r = 0;
        h.decl_w = 0;
        h.marker_num = 0;
        h.in_commit = false;
        h.hook_w = 0;
        h.hook_ro = 0;
        h.frame_seen = 0;
        h.commit_frame = 0;
        h.any_commit_frame = false;
        h.refused = .none;
    }

    /// Begin a transaction with the handle's strategy.
    pub fn begin(h: *Handle, tid: u64, rmask: u32, wmask: u32) Error!void {
        return h.beginAs(tid, rmask, wmask, h.mode);
    }

    /// Begin a transaction with strategy `mode`, fixed until it ends (D18:
    /// chosen per transaction). A declared writer passes its read and write
    /// members, takes their reservations in slot order, and opens its
    /// snapshot on each before returning. A member whose wal-index needs a
    /// rebuild ends the attempt: release everything, rebuild outside a
    /// transaction, and begin again (N3). No caller statement has run yet.
    pub fn beginAs(h: *Handle, tid: u64, rmask: u32, wmask: u32, mode: Mode) Error!void {
        var restarts: u32 = 0;
        while (true) : (restarts += 1) {
            h.beginOnce(tid, rmask, wmask, mode) catch |err| {
                if (err != error.Rebuild or fault.mutated("no-rebuild-restart") or restarts >= 8) return err;
                h.stats.rebuild_restarts += 1;
                try h.rebuildMembers(h.rebuild);
                continue;
            };
            return;
        }
    }

    fn beginOnce(h: *Handle, tid: u64, rmask: u32, wmask: u32, mode: Mode) Error!void {
        h.resetTxn();
        h.tid = tid;
        h.txn_mode = mode;
        errdefer {
            if (c.sqlite3_get_autocommit(h.db) == 0) _ = c.sqlite3_exec(h.db, "rollback", null, null, null);
            h.releaseAll();
            h.resetTxn();
        }
        const declared = h.role == .writer and mode == .declared;
        if (declared) {
            h.decl_r = rmask & ~wmask;
            h.decl_w = wmask;
            for (0..h.nmembers) |m| {
                const want = (rmask | wmask) & bit(m) != 0;
                if (!want) continue;
                const ex = wmask & bit(m) != 0;
                if (!ex and fault.mutated("declared-no-read-reservation")) continue;
                try h.acquireR(m, ex, true);
            }
        }
        try h.takeCut();
        points.hit("snap");
        try h.exec("begin");
        h.in_txn = true;
        if (declared) {
            for (0..h.nmembers) |m| {
                if ((rmask | wmask) & bit(m) != 0) try h.touch(m);
            }
        }
    }

    /// Before the first statement that touches member m: open its snapshot
    /// at the cut. error.Retry: a checkpoint passed the cut (roll back and
    /// begin again). error.Rebuild: m's wal-index must be rebuilt first
    /// (roll back; `rollback` rebuilds it).
    pub fn touch(h: *Handle, m: usize) Error!void {
        if (h.accessed & bit(m) != 0) return;
        if (h.txn_mode == .declared and h.role == .writer and (h.decl_r | h.decl_w) & bit(m) == 0 and
            !fault.mutated("no-footprint-gate")) return error.Protocol;
        var snap: c.sqlite3_snapshot = .{ .hidden = h.cut[m] };
        const rc = c.sqlite3_snapshot_open(h.db, schema_names[m].ptr, &snap);
        if (rc != c.SQLITE_OK) {
            debugLog("snapshot_open m{d} rc={d}", .{ m, rc });
            if (h.refused == .rebuild) return error.Rebuild;
            h.stats.snapshot_retries += 1;
            return error.Retry;
        }
        h.accessed |= bit(m);
    }

    pub fn rollback(h: *Handle) void {
        if (c.sqlite3_get_autocommit(h.db) == 0) _ = c.sqlite3_exec(h.db, "rollback", null, null, null);
        h.releaseAll();
        h.resetTxn();
        if (h.rebuild != 0 and !fault.mutated("no-rebuild-restart")) h.rebuildMembers(h.rebuild) catch {};
    }

    /// Commit. Two or more write members: write the marker (number and
    /// member set) in each first.
    pub fn commit(h: *Handle) Error!void {
        defer h.resetTxn();
        defer h.releaseAll();
        const wmask = h.written;
        if (@popCount(wmask) >= 2 and !fault.mutated("no-markers")) {
            const n = @atomicRmw(u64, &h.page.ctr, .Add, 1, .seq_cst) + 1;
            for (0..h.nmembers) |m| {
                if (wmask & bit(m) == 0) continue;
                var buf: [160]u8 = undefined;
                h.exec(bufPrintZ(&buf, "update {s}." ++ marker_table ++ " set txn = {d}, mask = {d} where k = 0", .{ schema_names[m], n, wmask }) catch return error.Io) catch |err| {
                    h.rollback();
                    return err;
                };
            }
            if (h.written != wmask) {
                h.rollback();
                return error.Protocol;
            }
            h.marker_num = n;
        }
        const rc = c.sqlite3_exec(h.db, "commit", null, null, null);
        if (rc != c.SQLITE_OK) {
            const err = h.mapError(rc);
            if (c.sqlite3_get_autocommit(h.db) == 0) _ = c.sqlite3_exec(h.db, "rollback", null, null, null);
            return err;
        }
        if (h.in_commit) {
            // No member wrote (an empty write transaction): nothing to close.
            h.closeWindows(false);
        }
        h.stats.commits += 1;
        if (@popCount(wmask) >= 2) h.stats.cross_commits += 1;
        points.hit("released");
    }

    fn commitHook(arg: ?*anyopaque) callconv(.c) c_int {
        const h: *Handle = @ptrCast(@alignCast(arg.?));
        const w = h.written;
        if (h.role != .writer) return @intFromBool(w != 0);
        if (w == 0) return 0;
        points.hit("hook-begin");
        const ro = switch (h.txn_mode) {
            .declared => h.decl_r & ~w,
            else => h.accessed & ~w,
        };
        h.pageLock();
        var cur = h.view();
        const validate = (h.txn_mode == .occ and !fault.mutated("occ-no-read-validation")) or h.txn_mode == .occ_nolock;
        if (validate) {
            for (0..h.nmembers) |m| {
                if (ro & bit(m) == 0) continue;
                var owned = false;
                for (cur.commit) |e| {
                    if (e.active != 0 and e.wmask & bit(m) != 0) owned = true;
                }
                if (h.cut_win & bit(m) != 0 or cur.ver[m] != h.cut_ver[m] or cur.win & bit(m) != 0 or cur.fence & bit(m) != 0 or owned) {
                    h.pageUnlock();
                    h.refused = .conflict;
                    debugLog("t{d} hook: read m{d} changed", .{ h.tid, m });
                    return 1;
                }
            }
            if (h.txn_mode == .occ) {
                // Hold R[m] SH on read-only members until the window closes.
                for (0..h.nmembers) |m| {
                    if (ro & bit(m) == 0) continue;
                    if (!h.tryR(m, false)) {
                        h.pageUnlock();
                        h.refused = .busy;
                        return 1;
                    }
                    h.r_sh |= bit(m);
                }
            }
        } else if (h.txn_mode == .si and cur.fence & ro != 0) {
            h.pageUnlock();
            h.refused = .fenced;
            return 1;
        }
        if (cur.fence & w != 0) {
            h.pageUnlock();
            h.refused = .fenced;
            return 1;
        }
        if (@popCount(w) >= 2 and h.marker_num == 0 and !fault.mutated("no-markers")) {
            h.pageUnlock();
            h.refused = .protocol;
            return 1;
        }
        const solo_quiet = @popCount(w) == 1 and fault.mutated("no-solo-window");
        const d = h.pageBegin();
        for (0..h.nmembers) |m| {
            if (w & bit(m) == 0 or solo_quiet) continue;
            d.win |= bit(m);
            h.liveHeader(m, &d.hdr[m], true) catch {};
        }
        const read_intent = (h.txn_mode == .declared or h.txn_mode == .occ) and !fault.mutated("no-read-intent");
        d.commit[h.slot.?] = .{ .active = 1, .wmask = w, .rmask = if (read_intent) ro else 0, .tid = h.tid, .num = h.marker_num };
        h.pageCommit(solo_quiet);
        h.pageUnlock();
        cur = undefined;
        h.in_commit = true;
        h.hook_w = w;
        h.hook_ro = ro;
        debugLog("t{d} hook w={x} ro={x} num={d}", .{ h.tid, w, ro, h.marker_num });
        points.hit("hook");
        return 0;
    }

    /// The first FCNTL_COMMIT_PHASETWO of a commit: every member has
    /// published. Close the windows.
    fn phaseTwo(h: *Handle) void {
        if (!h.in_commit) return;
        points.hit("phase2");
        h.closeWindows(true);
        points.hit("closed");
    }

    fn closeWindows(h: *Handle, bump: bool) void {
        const w = h.hook_w;
        const quiet = @popCount(w) == 1 and fault.mutated("no-solo-window");
        h.pageLock();
        const d = h.pageBegin();
        for (0..h.nmembers) |m| {
            if (w & bit(m) == 0) continue;
            if (bump) d.ver[m] += 1;
            d.win &= ~bit(m);
        }
        d.commit[h.slot.?] = .{};
        h.pageCommit(quiet);
        h.pageUnlock();
        h.in_commit = false;
        debugLog("t{d} closed", .{h.tid});
    }

    fn rollbackHook(arg: ?*anyopaque) callconv(.c) void {
        const h: *Handle = @ptrCast(@alignCast(arg.?));
        if (!h.in_commit) return;
        h.in_commit = false;
        const w = h.hook_w;
        const foot = if (fault.mutated("fence-wset-only")) w else w | h.hook_ro;
        h.pageLock();
        defer h.pageUnlock();
        var published = false;
        for (0..h.nmembers) |m| {
            if (w & bit(m) == 0) continue;
            var live: [48]u8 = undefined;
            h.liveHeader(m, &live, true) catch {
                published = true;
                continue;
            };
            if (publishedSince(&live, &h.view().hdr[m])) published = true;
        }
        debugLog("t{d} commit failed published={}", .{ h.tid, published });
        if (published and !fault.mutated("no-fence-on-rollback")) {
            // Published members cannot be taken back while others may read
            // them: fence the footprint, keep the windows open.
            const d = h.pageBegin();
            d.fence |= foot;
            d.commit[h.slot.?] = .{};
            h.pageCommit(false);
            h.stats.fenced_failed += 1;
            return;
        }
        var failed = false;
        if (!fault.mutated("no-truncate-on-failure")) {
            for (0..h.nmembers) |m| {
                if (w & bit(m) == 0) continue;
                h.discardUnpublished(m, "rollback") catch {
                    failed = true;
                };
            }
        }
        const d = h.pageBegin();
        if (failed) {
            d.fence |= foot;
            h.stats.fenced_failed += 1;
        } else {
            d.win &= ~w;
            h.stats.truncated_failed += 1;
        }
        d.commit[h.slot.?] = .{};
        h.pageCommit(false);
    }

    // -- Checkpoints ------------------------------------------------------------

    /// PASSIVE checkpoint of member m by an idle writer, under R[m] EX.
    /// Skips a fenced member or one with a commit in flight. Returns whether
    /// it ran.
    pub fn checkpoint(h: *Handle, m: usize) Error!bool {
        if (h.in_txn) return error.Protocol;
        var ran = false;
        h.acquireR(m, true, false) catch |err| switch (err) {
            error.Busy => return false,
            error.Fenced => if (!fault.mutated("ckpt-ignores-fence")) return false else {
                if (!h.tryR(m, true)) return false;
                h.r_ex |= bit(m);
            },
            else => return err,
        };
        defer h.dropR(m);
        points.hitm("ckpt-m", m);
        h.ckpt_member = @intCast(m);
        defer h.ckpt_member = null;
        var buf: [96]u8 = undefined;
        const sql = bufPrintZ(&buf, "pragma {s}.wal_checkpoint(passive)", .{schema_names[m]}) catch return error.Io;
        h.exec(sql) catch |err| switch (err) {
            error.Busy => return false,
            else => return err,
        };
        ran = true;
        return ran;
    }

    // -- Recovery ---------------------------------------------------------------

    /// Run alone (holding -mw-alive EX and the gate). For every marker number
    /// on the members, newest first: commit n is torn if a member of its
    /// mask has an older last marker; then drop it from the members whose
    /// last commit it is. A dead or failed commit's members are fenced, so
    /// nothing committed after a torn commit on its members.
    fn recover(h: *Handle) Error!void {
        points.hit("recover-begin");
        var markers: [max_members]Marker = @splat(.{});
        var max_txn: u64 = 0;
        for (0..h.nmembers) |i| {
            markers[i] = try readMarker(h.paths[i]);
            max_txn = @max(max_txn, markers[i].txn);
        }
        var log_buf: [512]u8 = undefined;
        var log_len: usize = 0;
        var keep: [max_members]i64 = @splat(-1);
        var fds: [max_members]c_int = @splat(-1);
        defer for (fds) |fd| {
            if (fd >= 0) _ = c.close(fd);
        };
        var locks: [max_members]?*c.sqlite3 = @splat(null);
        defer for (locks) |l| {
            if (l) |d| _ = c.sqlite3_close(d);
        };
        var done: u32 = 0;
        var newest_only = fault.mutated("single-newest-recovery");
        while (true) {
            // The newest number not yet handled.
            var n: u64 = 0;
            for (0..h.nmembers) |i| {
                if (done & bit(i) == 0 and markers[i].txn > n) n = markers[i].txn;
            }
            if (n == 0) break;
            var holders: u32 = 0;
            var mask: u32 = 0;
            for (0..h.nmembers) |i| {
                if (markers[i].txn != n) continue;
                if (holders != 0 and markers[i].mask != mask) return h.refuseRecovery("markers disagree", n);
                mask = markers[i].mask;
                holders |= bit(i);
            }
            done |= holders;
            if (mask & holders != holders or mask >> @intCast(h.nmembers) != 0) return h.refuseRecovery("marker outside its mask", n);
            var torn = false;
            for (0..h.nmembers) |i| {
                if (mask & bit(i) == 0) continue;
                const lacks = if (fault.mutated("ne-rule")) markers[i].txn != n else markers[i].txn < n;
                if (lacks) torn = true;
            }
            if (torn) {
                log_len += (std.fmt.bufPrint(log_buf[log_len..], " drop={d}:{x}", .{ n, holders }) catch log_buf[log_len..log_len]).len;
                for (0..h.nmembers) |i| {
                    if (holders & bit(i) == 0) continue;
                    locks[i] = lockForRepair(h.paths[i]) catch |err| {
                        _ = h.refuseRecovery("cannot lock member", n) catch {};
                        return err;
                    };
                    var buf: [1100]u8 = undefined;
                    const wal = bufPrintZ(&buf, "{s}-wal", .{h.paths[i]}) catch return error.Io;
                    fds[i] = c.open(wal.ptr, c.O_RDWR | c.O_CLOEXEC);
                    if (fds[i] < 0) return h.refuseRecovery("no WAL", n);
                    const last = walLastCommit(fds[i], markers[i].root) orelse return h.refuseRecovery("no commit in WAL", n);
                    if (!last.writes_page or
                        backfilledPast(h.shm_heads[i], fds[i], last.start) or
                        backfilledPast(readShmHead(h.paths[i]), fds[i], last.start) or
                        try pageCheckpointed(locks[i], h.paths[i], fds[i], markers[i].root, last.page_frame) or
                        try tornPageCheckpointed(locks[i], h.paths[i], fds[i], last.start, last.end))
                    {
                        return h.refuseRecovery("torn commit already checkpointed", n);
                    }
                    keep[i] = last.start;
                }
            }
            if (newest_only) {
                newest_only = false;
                break;
            }
        }
        points.hit("recover-truncate");
        for (0..h.nmembers) |i| {
            if (fds[i] < 0) continue;
            var buf: [1100]u8 = undefined;
            const wal = bufPrintZ(&buf, "{s}-wal", .{h.paths[i]}) catch return error.Io;
            try truncateDurably(fds[i], wal, keep[i], "recover");
        }
        for (&locks) |*l| {
            if (l.*) |d| _ = c.sqlite3_close(d);
            l.* = null;
        }
        for (0..h.nmembers) |i| {
            var buf: [1100]u8 = undefined;
            const shm = bufPrintZ(&buf, "{s}-shm", .{h.paths[i]}) catch return error.Io;
            _ = c.unlink(shm.ptr);
        }
        const p = h.page;
        @atomicStore(u64, &p.ctr, @max(@atomicLoad(u64, &p.ctr, .seq_cst), max_txn), .seq_cst);
        const line = std.fmt.bufPrint(&last_recovery, "ok{s}", .{log_buf[0..log_len]}) catch "ok";
        last_recovery_len = line.len;
        debugLog("recover {s}", .{line});
    }

    fn refuseRecovery(h: *Handle, why: []const u8, n: u64) Error {
        _ = h;
        const line = std.fmt.bufPrint(&last_recovery, "refused n={d}: {s}", .{ n, why }) catch "refused";
        last_recovery_len = line.len;
        std.debug.print("REC: recovery refused at marker {d}: {s}\n", .{ n, why });
        debugLog("recovery refused n={d}: {s}", .{ n, why });
        return error.Protocol;
    }
};
