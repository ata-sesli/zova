//! Replication prototype, E4: a standby applier on the real CWAL engine
//! (notes/zova-2.0-replication-design.md 4.2, feasibility B8). Built in the
//! prototype tree as `src/repl_standby.zig` with CWAL's test hooks, so
//! CWAL_CRASH_AT and `fault.crashAfter` can kill it inside COMMIT and
//! recovery. Not production code.
//!
//! Standby directory S:
//!   S/d<slot>.<stream>.db   member files, one per (slot, owner stream), so
//!                           an image of one owner never lands in another's
//!                           file (P-R8);
//!   S/sidecar/env/<k>.env   the envelope store ("received");
//!   S/sidecar/rec           the apply record: two 4096-byte slots written
//!                           alternately, (seq, k, slot->stream map), crc.
//! No sidecar or no valid record: "needs bootstrap" (P-R6).
//!
//! usage:
//!   zova-repl-standby init <S>
//!   zova-repl-standby run <S> <env dir> <upto k> [readers]
//!     recovery (CWAL recover in replica mode, then redo of every stored
//!     envelope after the record), then receive and apply envelopes up to
//!     <upto>, then verify every member against envelope digests.
//!
//! Environment:
//!   REPL_CRASH=<point>:<k>[:<d>]  SIGKILL at a point while handling
//!     envelope k. Points: after-receive, mid-apply, before-commit,
//!     commit (d-th CWAL event after COMMIT starts), after-commit,
//!     mid-record, after-record, redo-after (after envelope k in redo),
//!     recover (d-th CWAL event of the open's recovery; k ignored).
//!   REPL_H2=1      keep CWAL's marker rollback in recovery (H2).
//!   REPL_CKPT=n    autocheckpoint after n frames (default 16).
//!   REPL_APPLY_DELAY_US=n  pause after each live apply (reader overlap).
const std = @import("std");
const cwal = @import("cwal/cwal.zig");
const c = @import("sqlite_c");
const sys = @import("cwal_sys");

extern fn zova_apply_register(db: ?*c.sqlite3, flags: c_int) c_int;

const Sha = std.crypto.hash.sha2.Sha256;
const Crc32 = std.hash.Crc32;
const max_entries = 32;
const alloc = std.heap.c_allocator;

fn die(comptime fmt: []const u8, a: anytype) noreturn {
    std.debug.print("standby: " ++ fmt ++ "\n", a);
    std.process.exit(2);
}

/// A stable refusal (P-R6): exit code 4.
fn refuse(comptime fmt: []const u8, a: anytype) noreturn {
    std.debug.print("standby: REFUSED " ++ fmt ++ "\n", a);
    std.process.exit(4);
}

// -- Crash points ---------------------------------------------------------------

var crash_point: []const u8 = "";
var crash_k: u64 = 0;
var crash_d: u64 = 0;
var in_redo = false;

fn crashAt(point: []const u8, k: u64) void {
    if (!std.mem.eql(u8, point, crash_point)) return;
    if (!std.mem.eql(u8, point, "recover") and k != crash_k) return;
    if (std.mem.eql(u8, point, "redo-after") and !in_redo) return;
    if (std.mem.eql(u8, point, "commit") or std.mem.eql(u8, point, "recover")) {
        cwal.fault.crashAfter(crash_d);
        return;
    }
    _ = sys.kill(sys.getpid(), sys.SIGKILL);
    while (true) _ = sys.pause();
}

fn parseCrash() void {
    const v = std.mem.span(sys.getenv("REPL_CRASH") orelse return);
    var it = std.mem.splitScalar(u8, v, ':');
    crash_point = it.next() orelse return;
    crash_k = std.fmt.parseInt(u64, it.next() orelse "0", 10) catch 0;
    crash_d = std.fmt.parseInt(u64, it.next() orelse "1", 10) catch 1;
}

fn envU32(name: [*:0]const u8, default: u32) u32 {
    const v = sys.getenv(name) orelse return default;
    return std.fmt.parseInt(u32, std.mem.span(v), 10) catch default;
}

// -- Files ------------------------------------------------------------------------

fn readFile(path: [*:0]const u8) ?[]u8 {
    const fd = sys.open(path, sys.O_RDONLY | sys.O_CLOEXEC);
    if (fd < 0) return null;
    defer _ = sys.close(fd);
    var st: sys.struct_stat = undefined;
    if (sys.fstat(fd, &st) != 0) return null;
    const n: usize = @intCast(st.st_size);
    const buf = alloc.alloc(u8, n) catch die("oom", .{});
    var got: usize = 0;
    while (got < n) {
        const r = sys.read(fd, buf[got..].ptr, n - got);
        if (r <= 0) die("read {s}", .{path});
        got += @intCast(r);
    }
    return buf;
}

fn writeAllFd(fd: c_int, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const r = sys.write(fd, bytes[off..].ptr, bytes.len - off);
        if (r <= 0) die("write failed", .{});
        off += @intCast(r);
    }
}

fn syncDir(path: [*:0]const u8) void {
    const fd = sys.open(path, sys.O_RDONLY | sys.O_CLOEXEC);
    if (fd < 0) die("open dir {s}", .{path});
    _ = sys.fsync(fd);
    _ = sys.close(fd);
}

/// Write `bytes` to `path` durably (temporary file, fsync, rename, dir fsync).
fn writeDurable(dir: [*:0]const u8, path: [*:0]const u8, bytes: []const u8) void {
    var tb: [4200]u8 = undefined;
    const tmp = std.fmt.bufPrintSentinel(&tb, "{s}.tmp", .{path}, 0) catch unreachable;
    const fd = sys.open(tmp.ptr, sys.O_RDWR | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, @as(c_uint, 0o644));
    if (fd < 0) die("create {s}", .{tmp});
    writeAllFd(fd, bytes);
    _ = sys.fsync(fd);
    _ = sys.close(fd);
    if (sys.rename(tmp.ptr, path) != 0) die("rename {s}", .{path});
    syncDir(dir);
}

// -- Envelopes ----------------------------------------------------------------------

const Entry = struct {
    slot: u32,
    stream: u32,
    kind: u32,
    psz: u32,
    dbsize: u32,
    npages: u32,
    digest: [32]u8,
    pages: []const u8, // npages x (u32 pgno, page)
};

const Env = struct {
    k: u64,
    n: u32,
    e: [max_entries]Entry,
};

fn rd32(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .little);
}

fn parseEnv(data: []const u8) ?Env {
    if (data.len < 24) return null;
    const body = data[0 .. data.len - 4];
    if (Crc32.hash(body) != rd32(data, data.len - 4)) return null;
    if (!std.mem.eql(u8, data[0..4], "ZENV") or rd32(data, 4) != 1) return null;
    var env: Env = .{ .k = std.mem.readInt(u64, data[8..16], .little), .n = rd32(data, 16), .e = undefined };
    if (env.n > max_entries) return null;
    var off: usize = 20;
    for (0..env.n) |i| {
        if (off + 56 > body.len) return null;
        var en: Entry = .{
            .slot = rd32(data, off),
            .stream = rd32(data, off + 4),
            .kind = rd32(data, off + 8),
            .psz = rd32(data, off + 12),
            .dbsize = rd32(data, off + 16),
            .npages = rd32(data, off + 20),
            .digest = data[off + 24 ..][0..32].*,
            .pages = undefined,
        };
        off += 56;
        const len = @as(usize, en.npages) * (4 + en.psz);
        if (off + len > body.len) return null;
        en.pages = data[off .. off + len];
        off += len;
        env.e[i] = en;
    }
    if (off != body.len) return null;
    return env;
}

// -- Membership and the apply record ------------------------------------------------

const Members = struct {
    n: u32 = 0,
    slot: [max_entries]u32 = undefined,
    stream: [max_entries]u32 = undefined,

    fn eql(a: *const Members, b: *const Members) bool {
        if (a.n != b.n) return false;
        for (0..a.n) |i| if (a.slot[i] != b.slot[i] or a.stream[i] != b.stream[i]) return false;
        return true;
    }

    fn of(env: *const Env) Members {
        var m: Members = .{};
        for (env.e[0..env.n]) |en| {
            m.slot[m.n] = en.slot;
            m.stream[m.n] = en.stream;
            m.n += 1;
        }
        return m;
    }
};

const Record = struct { seq: u64, k: u64, mem: Members };

var root: [:0]const u8 = undefined;

fn pathZ(buf: []u8, comptime fmt: []const u8, a: anytype) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, fmt, a, 0) catch unreachable;
}

fn readRecord() ?Record {
    var pb: [4200]u8 = undefined;
    const data = readFile(pathZ(&pb, "{s}/sidecar/rec", .{root}).ptr) orelse return null;
    defer alloc.free(data);
    var best: ?Record = null;
    for (0..2) |s| {
        if (data.len < (s + 1) * 4096) continue;
        const b = data[s * 4096 ..][0..4096];
        if (!std.mem.eql(u8, b[0..4], "ZREC")) continue;
        if (Crc32.hash(b[0..4092]) != rd32(b, 4092)) continue;
        var r: Record = .{ .seq = std.mem.readInt(u64, b[8..16], .little), .k = std.mem.readInt(u64, b[16..24], .little), .mem = .{} };
        r.mem.n = rd32(b, 24);
        if (r.mem.n > max_entries) continue;
        for (0..r.mem.n) |i| {
            r.mem.slot[i] = rd32(b, 28 + 8 * i);
            r.mem.stream[i] = rd32(b, 32 + 8 * i);
        }
        if (best == null or r.seq > best.?.seq) best = r;
    }
    return best;
}

fn writeRecord(cur: *Record, k: u64, mem: *const Members) void {
    var b: [4096]u8 = @splat(0);
    const seq = cur.seq + 1;
    @memcpy(b[0..4], "ZREC");
    std.mem.writeInt(u64, b[8..16], seq, .little);
    std.mem.writeInt(u64, b[16..24], k, .little);
    std.mem.writeInt(u32, b[24..28], mem.n, .little);
    for (0..mem.n) |i| {
        std.mem.writeInt(u32, b[28 + 8 * i ..][0..4], mem.slot[i], .little);
        std.mem.writeInt(u32, b[32 + 8 * i ..][0..4], mem.stream[i], .little);
    }
    std.mem.writeInt(u32, b[4092..4096], Crc32.hash(b[0..4092]), .little);
    var pb: [4200]u8 = undefined;
    const fd = sys.open(pathZ(&pb, "{s}/sidecar/rec", .{root}).ptr, sys.O_RDWR | sys.O_CLOEXEC);
    if (fd < 0) die("open rec", .{});
    defer _ = sys.close(fd);
    const off: i64 = @intCast((seq % 2) * 4096);
    if (std.mem.eql(u8, crash_point, "mid-record") and k == crash_k) {
        // A torn record write: half the slot reaches the file.
        _ = sys.pwrite(fd, &b, 2048, off);
        _ = sys.fsync(fd);
        crashAt("mid-record", k);
    }
    if (sys.pwrite(fd, &b, 4096, off) != 4096) die("write rec", .{});
    _ = sys.fsync(fd);
    cur.* = .{ .seq = seq, .k = k, .mem = mem.* };
}

// -- The standby set ------------------------------------------------------------------

const Set = struct {
    conn: ?*cwal.Conn = null,
    mem: Members = .{},
    path_bufs: [max_entries][4200]u8 = undefined,
    paths: [max_entries][]const u8 = undefined,
    slots: [max_entries]u8 = undefined,

    fn open(self: *Set, mem: *const Members, role: cwal.Role) cwal.Error!void {
        self.mem = mem.*;
        for (0..mem.n) |i| {
            self.paths[i] = pathZ(&self.path_bufs[i], "{s}/d{d}.{d}.db", .{ root, mem.slot[i], mem.stream[i] });
            self.slots[i] = @intCast(mem.slot[i]);
        }
        const conn = try cwal.Conn.open(self.paths[0..mem.n], .{
            .mode = .cwal,
            .role = role,
            .slots = self.slots[0..mem.n],
            .require_markers = true,
            .autocheckpoint = if (role == .writer) envU32("REPL_CKPT", 16) else 0,
            .replica = true,
            .replica_marker_recovery = envU32("REPL_H2", 0) != 0,
        });
        self.conn = conn;
        if (role == .writer) {
            if (zova_apply_register(conn.db, 1) != c.SQLITE_OK) die("zova_apply_register", .{});
            try conn.exec("create virtual table temp.zova_apply_t using zova_apply_t");
        }
    }

    fn close(self: *Set) void {
        if (self.conn) |conn| conn.close();
        self.conn = null;
    }
};

fn schemaOf(buf: []u8, slot: u32) [:0]const u8 {
    if (slot == 0) return pathZ(buf, "main", .{});
    return pathZ(buf, "m{d}", .{slot});
}

fn queryInt(db: ?*c.sqlite3, sql: [:0]const u8) i64 {
    var st: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql.ptr, -1, &st, null) != c.SQLITE_OK) die("prepare {s}: {s}", .{ sql, c.sqlite3_errmsg(db) });
    defer _ = c.sqlite3_finalize(st);
    if (c.sqlite3_step(st) != c.SQLITE_ROW) die("step {s}: {s}", .{ sql, c.sqlite3_errmsg(db) });
    return c.sqlite3_column_int64(st, 0);
}

/// The masked digest of one member at the open read transaction (P-R7:
/// page 1 bytes 24-27 and 92-99 excluded), and its page count.
fn memberDigest(db: ?*c.sqlite3, slot: u32, out: *[32]u8) u32 {
    var sb: [32]u8 = undefined;
    var qb: [128]u8 = undefined;
    const sql = pathZ(&qb, "select pgno, data from sqlite_dbpage('{s}') order by pgno", .{schemaOf(&sb, slot)});
    var st: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql.ptr, -1, &st, null) != c.SQLITE_OK) die("prepare dbpage: {s}", .{c.sqlite3_errmsg(db)});
    defer _ = c.sqlite3_finalize(st);
    var h = Sha.init(.{});
    var n: u32 = 0;
    while (c.sqlite3_step(st) == c.SQLITE_ROW) {
        const len: usize = @intCast(c.sqlite3_column_bytes(st, 1));
        const p: [*]const u8 = @ptrCast(c.sqlite3_column_blob(st, 1));
        if (c.sqlite3_column_int64(st, 0) == 1) {
            var page: [65536]u8 = undefined;
            @memcpy(page[0..len], p[0..len]);
            @memset(page[24..28], 0);
            @memset(page[92..100], 0);
            h.update(page[0..len]);
        } else h.update(p[0..len]);
        n += 1;
    }
    h.final(out);
    return n;
}

// -- Apply ------------------------------------------------------------------------------

var set: Set = .{};
var rec: Record = undefined;
var stats: struct { applied: u64 = 0, redone: u64 = 0, pages: u64 = 0, truncs: u64 = 0, boots: u64 = 0, reopen: u64 = 0 } = .{};

fn envPath(buf: []u8, k: u64) [:0]const u8 {
    return pathZ(buf, "{s}/sidecar/env/{d:0>8}.env", .{ root, k });
}

/// Write a bootstrap image into its (slot, stream) file, which no open set
/// lists: the applier opens the set with it only after this.
fn bootstrap(en: *const Entry) void {
    var pb: [4200]u8 = undefined;
    const path = pathZ(&pb, "{s}/d{d}.{d}.db", .{ root, en.slot, en.stream });
    // A crash after an earlier attempt can leave this file's WAL: drop it.
    var wb: [4300]u8 = undefined;
    _ = sys.unlink(pathZ(&wb, "{s}-wal", .{path}).ptr);
    _ = sys.unlink(pathZ(&wb, "{s}-shm", .{path}).ptr);
    const fd = sys.open(path.ptr, sys.O_RDWR | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, @as(c_uint, 0o644));
    if (fd < 0) die("create {s}", .{path});
    defer _ = sys.close(fd);
    var off: usize = 0;
    for (0..en.npages) |_| {
        const pgno = rd32(en.pages, off);
        const page = en.pages[off + 4 .. off + 4 + en.psz];
        if (sys.pwrite(fd, page.ptr, en.psz, @as(i64, pgno - 1) * en.psz) != en.psz) die("bootstrap write", .{});
        off += 4 + en.psz;
    }
    _ = sys.fsync(fd);
    stats.boots += 1;
}

fn applyEnv(env: *const Env) void {
    const k = env.k;
    const mem = Members.of(env);
    var reopened = false;
    if (mem.n == 0 or mem.slot[0] != 0) die("envelope {d}: main missing", .{k});
    for (env.e[0..env.n]) |*en| if (en.kind == 1) bootstrap(en);
    if (set.conn == null or !set.mem.eql(&mem)) {
        pauseReaders();
        set.close();
        set.open(&mem, .writer) catch |err| refuse("open at envelope {d}: {s}", .{ k, @errorName(err) });
        stats.reopen += 1;
        reopened = true;
    }
    const conn = set.conn.?;
    const db = conn.db;
    var total: u64 = 0;
    for (env.e[0..env.n]) |en| if (en.kind == 0) {
        total += en.npages;
    };
    var trunc: [max_entries]u32 = @splat(0);
    for (env.e[0..env.n], 0..) |en, i| if (en.kind == 0) {
        var sb: [32]u8 = undefined;
        var qb: [64]u8 = undefined;
        const pc = queryInt(db, pathZ(&qb, "pragma {s}.page_count", .{schemaOf(&sb, en.slot)}));
        if (en.dbsize < pc) trunc[i] = en.dbsize + 1;
    };
    var any_trunc = false;
    for (trunc) |t| any_trunc = any_trunc or t != 0;
    if (total != 0 or any_trunc) {
        conn.exec("begin") catch |err| refuse("begin {d}: {s}", .{ k, @errorName(err) });
        var st: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(db, "insert into temp.zova_apply_t(schema, pgno, data) values (?1, ?2, ?3)", -1, &st, null) != c.SQLITE_OK)
            die("prepare apply: {s}", .{c.sqlite3_errmsg(db)});
        var done: u64 = 0;
        for (env.e[0..env.n], 0..) |en, i| {
            if (en.kind != 0) continue;
            var sb: [32]u8 = undefined;
            const schema = schemaOf(&sb, en.slot);
            var off: usize = 0;
            for (0..en.npages) |_| {
                _ = c.sqlite3_bind_text(st, 1, schema.ptr, -1, c.SQLITE_STATIC);
                _ = c.sqlite3_bind_int64(st, 2, rd32(en.pages, off));
                _ = c.sqlite3_bind_blob(st, 3, en.pages[off + 4 ..].ptr, @intCast(en.psz), c.SQLITE_STATIC);
                if (c.sqlite3_step(st) != c.SQLITE_DONE) die("apply {d} slot {d}: {s}", .{ k, en.slot, c.sqlite3_errmsg(db) });
                _ = c.sqlite3_reset(st);
                off += 4 + en.psz;
                done += 1;
                if (done == total / 2 + 1) crashAt("mid-apply", k);
            }
            stats.pages += en.npages;
            if (trunc[i] != 0) {
                _ = c.sqlite3_bind_text(st, 1, schema.ptr, -1, c.SQLITE_STATIC);
                _ = c.sqlite3_bind_int64(st, 2, trunc[i]);
                _ = c.sqlite3_bind_null(st, 3);
                if (c.sqlite3_step(st) != c.SQLITE_DONE) die("truncate {d} slot {d}: {s}", .{ k, en.slot, c.sqlite3_errmsg(db) });
                _ = c.sqlite3_reset(st);
                stats.truncs += 1;
            }
        }
        _ = c.sqlite3_finalize(st);
        crashAt("before-commit", k);
        crashAt("commit", k);
        conn.commit() catch |err| refuse("commit {d}: {s}", .{ k, @errorName(err) });
        crashAt("after-commit", k);
    }
    writeRecord(&rec, k, &mem);
    crashAt("after-record", k);
    publish(k);
    // Readers see a new membership only with the apply that brings it.
    if (reopened) resumeReaders(&mem);
    if (!in_redo) {
        const delay = envU32("REPL_APPLY_DELAY_US", 0);
        if (delay != 0) _ = sys.usleep(delay);
    }
    if (in_redo) stats.redone += 1 else stats.applied += 1;
    crashAt("redo-after", k);
}

/// Recovery (feasibility B8): exclusive open with CWAL recover in replica
/// mode, then redo of every stored envelope after the record.
fn recoverAndRedo() u64 {
    rec = readRecord() orelse refuse("no valid apply record: needs bootstrap", .{});
    if (rec.mem.n != 0) {
        crashAt("recover", 0);
        set.open(&rec.mem, .writer) catch |err| refuse("recovery open: {s} (last recovery {s})", .{ @errorName(err), cwal.last_recovery });
        if (std.mem.eql(u8, crash_point, "recover")) crash_point = "";
    }
    in_redo = true;
    defer in_redo = false;
    var k = rec.k + 1;
    while (true) : (k += 1) {
        var pb: [4200]u8 = undefined;
        const data = readFile(envPath(&pb, k).ptr) orelse break;
        defer alloc.free(data);
        const env = parseEnv(data) orelse refuse("stored envelope {d} is corrupt", .{k});
        if (env.k != k) refuse("stored envelope {d} names k={d}", .{ k, env.k });
        applyEnv(&env);
    }
    // Nothing stored past k - 1: received == applied.
    return k - 1;
}

// -- Readers ------------------------------------------------------------------------------

const Expect = struct { mem: Members, digest: [max_entries][32]u8 };
var expect: std.ArrayList(Expect) = .empty; // index k - 1
var pause = std.atomic.Value(u32).init(0);
var active = std.atomic.Value(u32).init(0);
var stop = std.atomic.Value(u32).init(0);
var published = std.atomic.Value(u64).init(0);
var cur_mem: Members = .{};
var mem_lock: std.atomic.Value(u32) = .init(0);
var reader_stats: [8]struct { reads: u64 = 0, ok: u64 = 0, non_cut: u64 = 0, backward: u64 = 0, outside: u64 = 0, skipped: u64 = 0, begin_fail: u64 = 0 } = @splat(.{});

fn publish(k: u64) void {
    published.store(k, .seq_cst);
}

fn pauseReaders() void {
    pause.store(1, .seq_cst);
    while (active.load(.seq_cst) != 0) _ = sys.usleep(200);
}

fn resumeReaders(mem: *const Members) void {
    while (mem_lock.cmpxchgWeak(0, 1, .seq_cst, .seq_cst) != null) {}
    cur_mem = mem.*;
    mem_lock.store(0, .seq_cst);
    pause.store(0, .seq_cst);
}

fn readerMain(id: usize) void {
    var rs: Set = .{};
    var last: u64 = 0;
    var st = &reader_stats[id];
    while (stop.load(.seq_cst) == 0) {
        if (pause.load(.seq_cst) != 0) {
            if (rs.conn != null) {
                rs.close();
                _ = active.fetchSub(1, .seq_cst);
            }
            _ = sys.usleep(500);
            continue;
        }
        if (rs.conn == null) {
            if (cur_mem.n == 0) {
                _ = sys.usleep(500);
                continue;
            }
            _ = active.fetchAdd(1, .seq_cst);
            if (pause.load(.seq_cst) != 0) {
                _ = active.fetchSub(1, .seq_cst);
                continue;
            }
            while (mem_lock.cmpxchgWeak(0, 1, .seq_cst, .seq_cst) != null) {}
            const mem = cur_mem;
            mem_lock.store(0, .seq_cst);
            rs.open(&mem, .reader) catch |err| {
                std.debug.print("reader {d}: open {s}\n", .{ id, @errorName(err) });
                _ = active.fetchSub(1, .seq_cst);
                _ = sys.usleep(1000);
                continue;
            };
        }
        const conn = rs.conn.?;
        const k1 = published.load(.seq_cst);
        conn.beginRead(0) catch |err| {
            st.begin_fail += 1;
            if (st.begin_fail <= 3) std.debug.print("reader {d}: beginRead {s}\n", .{ id, @errorName(err) });
            _ = sys.usleep(100);
            continue;
        };
        var got: [max_entries][32]u8 = undefined;
        for (0..rs.mem.n) |i| _ = memberDigest(conn.db, rs.mem.slot[i], &got[i]);
        conn.exec("commit") catch {};
        const k2 = published.load(.seq_cst);
        st.reads += 1;
        // P-R1: the state is some cut with this membership; P-R2: never
        // behind an earlier read; P-R5 (approximate, publication follows
        // the record): the cut is within [k1, k2 + 1].
        var found: ?u64 = null;
        var kk: u64 = expect.items.len;
        while (kk >= 1) : (kk -= 1) {
            const e = &expect.items[kk - 1];
            if (!e.mem.eql(&rs.mem)) continue;
            var all = true;
            for (0..rs.mem.n) |i| all = all and std.mem.eql(u8, &e.digest[i], &got[i]);
            if (all) {
                found = kk;
                if (kk <= k2 + 1) break;
            }
        }
        if (found) |f| {
            if (f < last) st.backward += 1 else if (f < k1 or f > k2 + 1) st.outside += 1 else st.ok += 1;
            last = @max(last, f);
        } else if (k1 == 0) {
            st.skipped += 1;
        } else {
            st.non_cut += 1;
            std.debug.print("reader {d}: NON-CUT state (published {d}..{d})\n", .{ id, k1, k2 });
            var q: u64 = if (k1 > 2) k1 - 2 else 1;
            while (q <= @min(k2 + 2, expect.items.len)) : (q += 1) {
                const e = &expect.items[q - 1];
                std.debug.print("  k={d} same_members={}", .{ q, e.mem.eql(&rs.mem) });
                for (0..rs.mem.n) |i| {
                    var match = false;
                    for (0..e.mem.n) |j| {
                        if (e.mem.slot[j] == rs.mem.slot[i] and e.mem.stream[j] == rs.mem.stream[i])
                            match = std.mem.eql(u8, &e.digest[j], &got[i]);
                    }
                    std.debug.print(" s{d}.{d}={}", .{ rs.mem.slot[i], rs.mem.stream[i], match });
                }
                std.debug.print("\n", .{});
            }
        }
    }
    if (rs.conn != null) {
        rs.close();
        _ = active.fetchSub(1, .seq_cst);
    }
}

fn loadExpect(env_dir: []const u8) void {
    var k: u64 = 1;
    while (true) : (k += 1) {
        var pb: [4200]u8 = undefined;
        const data = readFile(pathZ(&pb, "{s}/{d:0>8}.env", .{ env_dir, k }).ptr) orelse break;
        defer alloc.free(data);
        const env = parseEnv(data) orelse die("envelope {d} corrupt in the source", .{k});
        var e: Expect = .{ .mem = Members.of(&env), .digest = undefined };
        for (env.e[0..env.n], 0..) |en, i| e.digest[i] = en.digest;
        expect.append(alloc, e) catch die("oom", .{});
    }
}

// -- Commands --------------------------------------------------------------------------------

fn verify(env_dir: []const u8, k: u64) u8 {
    if (k == 0) return 0;
    var pb: [4200]u8 = undefined;
    const data = readFile(pathZ(&pb, "{s}/{d:0>8}.env", .{ env_dir, k }).ptr) orelse die("verify: no source envelope {d}", .{k});
    defer alloc.free(data);
    const env = parseEnv(data) orelse die("verify: source envelope {d} corrupt", .{k});
    var ex: Expect = .{ .mem = Members.of(&env), .digest = undefined };
    for (env.e[0..env.n], 0..) |en, i| ex.digest[i] = en.digest;
    const e = &ex;
    if (!e.mem.eql(&set.mem)) {
        std.debug.print("verify: membership at {d} differs from the open set\n", .{k});
        return 1;
    }
    const conn = set.conn.?;
    conn.beginRead(0) catch |err| die("verify read: {s}", .{@errorName(err)});
    var bad: u32 = 0;
    for (0..set.mem.n) |i| {
        var d: [32]u8 = undefined;
        _ = memberDigest(conn.db, set.mem.slot[i], &d);
        if (!std.mem.eql(u8, &d, &e.digest[i])) {
            std.debug.print("verify: k={d} slot {d} stream {d}: digest differs\n", .{ k, set.mem.slot[i], set.mem.stream[i] });
            bad += 1;
        }
    }
    conn.exec("commit") catch {};
    var ib: [16]u8 = undefined;
    _ = &ib;
    var st: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(conn.db, "pragma integrity_check", -1, &st, null) != c.SQLITE_OK) die("integrity prepare", .{});
    defer _ = c.sqlite3_finalize(st);
    var ok = false;
    if (c.sqlite3_step(st) == c.SQLITE_ROW) ok = std.mem.eql(u8, std.mem.span(c.sqlite3_column_text(st, 0)), "ok");
    if (!ok) {
        std.debug.print("verify: integrity_check failed\n", .{});
        bad += 1;
    }
    return if (bad == 0) 0 else 1;
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) die("usage: zova-repl-standby init|run <S> ...", .{});
    cwal.register();
    root = args[2];
    parseCrash();
    var pb: [4200]u8 = undefined;
    if (std.mem.eql(u8, args[1], "init")) {
        _ = sys.mkdir(root.ptr, 0o755);
        _ = sys.mkdir(pathZ(&pb, "{s}/sidecar", .{root}).ptr, 0o755);
        _ = sys.mkdir(pathZ(&pb, "{s}/sidecar/env", .{root}).ptr, 0o755);
        const fd = sys.open(pathZ(&pb, "{s}/sidecar/rec", .{root}).ptr, sys.O_RDWR | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, @as(c_uint, 0o644));
        _ = sys.ftruncate(fd, 8192);
        _ = sys.close(fd);
        var r: Record = .{ .seq = 0, .k = 0, .mem = .{} };
        writeRecord(&r, 0, &Members{});
        syncDir(pathZ(&pb, "{s}/sidecar", .{root}).ptr);
        return 0;
    }
    if (!std.mem.eql(u8, args[1], "run") or args.len < 5) die("usage: run <S> <env dir> <upto> [readers]", .{});
    const env_dir = args[3];
    const upto = try std.fmt.parseInt(u64, args[4], 10);
    const nreaders: usize = if (args.len > 5) try std.fmt.parseInt(usize, args[5], 10) else 0;
    if (nreaders != 0) loadExpect(env_dir);
    const received0 = recoverAndRedo();
    const recovered = rec.k;
    std.debug.print("standby: recovered applied={d} received={d} recovery={s} redone={d}\n", .{ recovered, received0, cwal.last_recovery, stats.redone });
    publish(rec.k);
    resumeReaders(&set.mem);
    var threads: [8]std.Thread = undefined;
    for (0..nreaders) |i| threads[i] = try std.Thread.spawn(.{}, readerMain, .{i});
    var k = rec.k + 1;
    while (k <= upto) : (k += 1) {
        const src = readFile(pathZ(&pb, "{s}/{d:0>8}.env", .{ env_dir, k }).ptr) orelse break;
        defer alloc.free(src);
        const env = parseEnv(src) orelse refuse("received envelope {d} is corrupt", .{k});
        if (env.k != k) refuse("received envelope {d} names k={d} (gap)", .{ k, env.k });
        // Receive: durable in the envelope store before any apply (I).
        var eb: [4200]u8 = undefined;
        writeDurable(pathZ(&eb, "{s}/sidecar/env", .{root}).ptr, envPath(&pb, k).ptr, src);
        crashAt("after-receive", k);
        applyEnv(&env);
    }
    stop.store(1, .seq_cst);
    for (0..nreaders) |i| threads[i].join();
    const rc = verify(env_dir, rec.k);
    std.debug.print("standby: applied={d} boots={d} pages={d} truncs={d} reopen={d} redone={d} verify={s}\n", .{
        rec.k, stats.boots, stats.pages, stats.truncs, stats.reopen, stats.redone, if (rc == 0) "ok" else "FAILED",
    });
    for (0..nreaders) |i| {
        const r = reader_stats[i];
        std.debug.print("reader {d}: reads={d} ok={d} non_cut={d} backward={d} outside={d} skipped={d} begin_fail={d}\n", .{ i, r.reads, r.ok, r.non_cut, r.backward, r.outside, r.skipped, r.begin_fail });
    }
    set.close();
    return rc;
}
