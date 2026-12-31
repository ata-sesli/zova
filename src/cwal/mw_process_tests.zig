//! Real-process scenarios for the multi-writer engine (#314): the directed
//! scenarios C1-C10 of the prototype (C10 is N2, `no-fenced-rebuild`), the
//! marker scenario, N3 and C11 (a dead commit before an unmapped wal-index
//! rebuild, `no-unmapped-rebuild`). Each runs without a mutation, where it must show
//! no violation, and with each mutation that removes the defense it targets,
//! where it must show one. Port of
//! prototypes/cwal-multiwriter/mwtest.py (DIRECTED): every handle is a
//! child process driven over pipes; hit points pause or kill it
//! (`cwal.test_delay.hit`); afterwards a fresh handle recovers the set and a
//! checker looks for atomicity (ATOM), durability (DUR) and serializability
//! (SER) violations in the transactions' log. Test builds with hooks only.
//!
//! Members are `m<i>.db` with `kv(k, v, t)` (`t`: the writer of the row's
//! current version) and `log(id, t)` (one row per transaction that wrote the
//! member). Every scenario starts after transaction 1000 wrote every member.
const std = @import("std");
const cwal = @import("cwal.zig");
const os = cwal.os;
const cwal_child = @import("child.zig");
const test_child = @import("../test_child.zig");
const c = @import("sqlite_c");

const gpa = std.testing.allocator;
const max_procs = 80;
const max_members = 4;

var last_now: u64 = 0;

/// Strictly increasing: the real-time order (`checkGraph`) needs an end
/// stamped before a begin to compare lower, and a clock that ticks in
/// microseconds can give both the same value.
fn now() u64 {
    const t = os.monotonicNs();
    var prev = @atomicLoad(u64, &last_now, .seq_cst);
    while (true) {
        const v = @max(t, prev + 1);
        prev = @cmpxchgWeak(u64, &last_now, prev, v, .seq_cst, .seq_cst) orelse return v;
    }
}

fn sleepMs(ms: u64) void {
    os.sleepNs(ms * std.time.ns_per_ms);
}

fn schema(buf: []u8, m: usize) []const u8 {
    if (m == 0) return "main";
    return std.fmt.bufPrint(buf, "m{d}", .{m}) catch unreachable;
}

fn registerOnce() void {
    if (c.sqlite3_vfs_find("cwal") == null) cwal.register();
}

// ---------------------------------------------------------------------------
// The child: one handle, one command per line, one reply line each
// ---------------------------------------------------------------------------

const Strategy = enum { declared, occ, mixed };

const Spec = struct {
    role: cwal.Role = .writer,
    /// The strategy of a `begin` without one; null: the scenario's mode.
    mode: ?Strategy = null,
    wait_ms: c_int = 3000,
    /// Extra environment: hit points (`CWAL_PAUSE`, `CWAL_KILL`) and I/O
    /// failures (`CWAL_FAIL_*`).
    env: []const [2][]const u8 = &.{},
    wait_ready: bool = true,
    /// `txn` retries an optimistic transaction until `wait_ms` has passed,
    /// not 20 times, and its reply ends with " a=<failed attempts>" (X6).
    persist: bool = false,
    /// Not a handle of the set: a connection outside the protocol to this
    /// member (`outsideMain`).
    outside: ?usize = null,
};

fn errName(err: anyerror) []const u8 {
    return switch (err) {
        error.ProtocolViolation => "Protocol",
        else => @errorName(err),
    };
}

const Child = struct {
    conn: *cwal.Conn,
    members: usize,
    mode: Strategy,
    tid: u64 = 0,
    logged: u32 = 0,
    wait_ms: u64 = 0,
    persist: bool = false,

    fn out(_: *Child, comptime fmt: []const u8, args: anytype) void {
        var buf: [512]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return;
        test_child.parent.send(line) catch {};
    }

    fn fail(ch: *Child, err: anyerror) void {
        ch.out("err {s}", .{errName(err)});
    }

    /// The integer columns of the first row of `sql`; null if it has none.
    fn row(ch: *Child, sql: [:0]const u8, cols: []i64) cwal.Error!?void {
        const conn = ch.conn;
        conn.refused = .none;
        defer conn.endStatement();
        var stmt: ?*c.sqlite3_stmt = null;
        defer _ = c.sqlite3_finalize(stmt);
        if (c.sqlite3_prepare_v2(conn.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return conn.refusalError() orelse error.Sqlite;
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return null;
        if (rc != c.SQLITE_ROW) return conn.refusalError() orelse error.Sqlite;
        for (cols, 0..) |*v, i| v.* = c.sqlite3_column_int64(stmt, @intCast(i));
    }

    fn get(ch: *Child, m: usize, k: u64) cwal.Error!i64 {
        var sb: [8]u8 = undefined;
        var buf: [128]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&buf, "select t from {s}.kv where k = {d}", .{ schema(&sb, m), k }, 0) catch unreachable;
        var v: [1]i64 = undefined;
        (try ch.row(sql, &v)) orelse return error.ProtocolViolation;
        return v[0];
    }

    fn put(ch: *Child, m: usize, k: u64) cwal.Error!void {
        var sb: [8]u8 = undefined;
        var buf: [160]u8 = undefined;
        const s = schema(&sb, m);
        try ch.conn.exec(std.fmt.bufPrintSentinel(&buf, "update {s}.kv set v = v + 1, t = {d} where k = {d}", .{ s, ch.tid, k }, 0) catch unreachable);
        if (ch.logged & (@as(u32, 1) << @intCast(m)) == 0) {
            try ch.conn.exec(std.fmt.bufPrintSentinel(&buf, "insert into {s}.log(t) values ({d})", .{ s, ch.tid }, 0) catch unreachable);
            ch.logged |= @as(u32, 1) << @intCast(m);
        }
    }

    /// One whole transaction, so that many handles can run theirs at once:
    /// begin, a `get` of key 0 on each member of `r`, a `put` of key 0 on
    /// each member of `w`, commit. Replies "ok" and each read's source in
    /// member order, or "err <stage> <Name>" and the reads before it.
    /// An optimistic transaction refused with `Busy` or `Conflict` is
    /// retried, as a pool would: with many handles writing at once, a single
    /// attempt each may all be refused (an OCC commit validates every member
    /// it did not write). A declared one waits for its reservations instead.
    /// `hold_ms`: wait that long between the reads and the writes, holding
    /// what the transaction reserved.
    fn txn(ch: *Child, tid: u64, r: u32, w: u32, strat: Strategy, hold_ms: u64) void {
        const deadline = now() + ch.wait_ms * std.time.ns_per_ms;
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            var buf: [400]u8 = undefined;
            const reply = ch.txnOnce(tid, r, w, strat, hold_ms, &buf);
            const more = if (ch.persist) now() < deadline else attempt < 20;
            const retry = strat == .occ and more and
                (std.mem.indexOf(u8, reply, " Busy") != null or std.mem.indexOf(u8, reply, " Conflict") != null);
            if (retry) {
                sleepMs(1 + (@as(u64, @intCast(os.processId())) +% attempt *% 7) % 10);
                continue;
            }
            if (ch.persist) return ch.out("{s} a={d}", .{ reply, attempt });
            return ch.out("{s}", .{reply});
        }
    }

    fn txnOnce(ch: *Child, tid: u64, r: u32, w: u32, strat: Strategy, hold_ms: u64, reply: []u8) []const u8 {
        ch.tid = tid;
        ch.logged = 0;
        var buf: [400]u8 = undefined;
        var n: usize = 0;
        const res = if (strat == .occ) ch.conn.beginOcc() else ch.conn.beginDeclared(r, w);
        res catch |err| return std.fmt.bufPrint(reply, "err begin {s}", .{errName(err)}) catch "err reply";
        for (0..ch.members) |m| {
            if (r & (@as(u32, 1) << @intCast(m)) == 0) continue;
            const t = ch.get(m, 0) catch |err| {
                ch.conn.rollbackOpen();
                return std.fmt.bufPrint(reply, "err get {s}{s}", .{ errName(err), buf[0..n] }) catch "err reply";
            };
            n += (std.fmt.bufPrint(buf[n..], " {d}", .{t}) catch unreachable).len;
        }
        if (hold_ms > 0) sleepMs(hold_ms);
        for (0..ch.members) |m| {
            if (w & (@as(u32, 1) << @intCast(m)) == 0) continue;
            ch.put(m, 0) catch |err| {
                ch.conn.rollbackOpen();
                return std.fmt.bufPrint(reply, "err put {s}{s}", .{ errName(err), buf[0..n] }) catch "err reply";
            };
        }
        ch.conn.commit() catch |err| {
            ch.conn.rollbackOpen();
            return std.fmt.bufPrint(reply, "err commit {s}{s}", .{ errName(err), buf[0..n] }) catch "err reply";
        };
        return std.fmt.bufPrint(reply, "ok{s}", .{buf[0..n]}) catch "err reply";
    }

    /// Leave free pages in member m: one transaction that adds a table of
    /// 50 pages and drops it.
    fn pad(ch: *Child, m: u64) cwal.Error!void {
        var sb: [8]u8 = undefined;
        var buf: [300]u8 = undefined;
        const s = schema(&sb, m);
        try ch.conn.beginDeclared(0, @as(u32, 1) << @intCast(m));
        errdefer ch.conn.rollbackOpen();
        try ch.conn.exec(std.fmt.bufPrintSentinel(&buf, "create table {s}.pad(x); with recursive n(i) as (select 1 union all select i + 1 from n where i < 50)" ++
            " insert into {s}.pad select randomblob(3000) from n; drop table {s}.pad", .{ s, s, s }, 0) catch unreachable);
        try ch.conn.commit();
    }

    /// Prepare and abort a transaction that writes 20 pages to each member:
    /// its frames stay in the WALs (#555).
    fn aborted(ch: *Child) cwal.Conn.PrepareError!void {
        const all = (@as(u32, 1) << @intCast(ch.members)) - 1;
        const xid: cwal.Xid = @splat(9);
        try ch.conn.beginDeclared(all, all);
        errdefer ch.conn.rollbackOpen();
        for (0..ch.members) |m| {
            var sb: [8]u8 = undefined;
            var buf: [200]u8 = undefined;
            const s = schema(&sb, m);
            try ch.conn.exec(std.fmt.bufPrintSentinel(&buf, "create table {s}.leftover(x); with recursive n(i) as (select 1 union all select i + 1 from n where i < 20)" ++
                " insert into {s}.leftover select randomblob(3000) from n", .{ s, s }, 0) catch unreachable);
        }
        try ch.conn.prepare(xid);
        if ((try ch.conn.resolveOutcome(xid, false)).outcome != .aborted) return error.ProtocolViolation;
    }

    /// `VACUUM` of member m, as `Database.vacuum` runs it (#372).
    fn vacuum(ch: *Child, m: u64) cwal.Error!void {
        var sb: [8]u8 = undefined;
        var buf: [64]u8 = undefined;
        try ch.conn.beginVacuum(true);
        defer ch.conn.endVacuum();
        try ch.conn.exec(std.fmt.bufPrintSentinel(&buf, "vacuum {s}", .{schema(&sb, m)}, 0) catch unreachable);
    }

    /// A reader's view: each member's log length and last writer.
    fn read(ch: *Child) void {
        ch.conn.beginRead(0) catch |err| return ch.fail(err);
        var buf: [256]u8 = undefined;
        var n: usize = 0;
        for (0..ch.members) |m| {
            var sb: [8]u8 = undefined;
            var qb: [200]u8 = undefined;
            const s = schema(&sb, m);
            const sql = std.fmt.bufPrintSentinel(&qb, "select count(*), coalesce((select t from {s}.log order by id desc limit 1), 0) from {s}.log", .{ s, s }, 0) catch unreachable;
            var v: [2]i64 = undefined;
            const got = ch.row(sql, &v) catch |err| {
                ch.conn.rollbackOpen();
                return ch.fail(err);
            };
            if (got == null) {
                ch.conn.rollbackOpen();
                return ch.fail(error.Sqlite);
            }
            n += (std.fmt.bufPrint(buf[n..], " {d}:{d}", .{ v[0], v[1] }) catch unreachable).len;
        }
        const intact = ch.conn.snapshotIntact();
        ch.conn.rollbackOpen();
        if (intact) ch.out("ok{s}", .{buf[0..n]}) else ch.out("err SnapshotNotIntact{s}", .{buf[0..n]});
    }

    fn command(ch: *Child, line: []const u8) void {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const cmd = it.next() orelse "";
        const word = struct {
            fn next(i: *std.mem.TokenIterator(u8, .scalar)) u64 {
                return std.fmt.parseInt(u64, i.next() orelse "0", 0) catch 0;
            }
        }.next;
        if (std.mem.eql(u8, cmd, "begin")) {
            ch.tid = word(&it);
            const r: u32 = @intCast(word(&it));
            const w: u32 = @intCast(word(&it));
            const strat: Strategy = if (it.next()) |s| (if (s[0] == 'o') .occ else .declared) else if (ch.mode == .occ) .occ else .declared;
            ch.logged = 0;
            const res = if (ch.conn.role == .reader) ch.conn.beginRead(0) else if (strat == .occ) ch.conn.beginOcc() else ch.conn.beginDeclared(r, w);
            if (res) ch.out("ok", .{}) else |err| ch.fail(err);
        } else if (std.mem.eql(u8, cmd, "txn")) {
            const tid = word(&it);
            const r: u32 = @intCast(word(&it));
            const w: u32 = @intCast(word(&it));
            ch.txn(tid, r, w, if (ch.mode == .occ) .occ else .declared, word(&it));
        } else if (std.mem.eql(u8, cmd, "get")) {
            const m = word(&it);
            if (ch.get(m, word(&it))) |t| ch.out("ok {d}", .{t}) else |err| ch.fail(err);
        } else if (std.mem.eql(u8, cmd, "put")) {
            const m = word(&it);
            if (ch.put(m, word(&it))) ch.out("ok", .{}) else |err| ch.fail(err);
        } else if (std.mem.eql(u8, cmd, "commit")) {
            if (ch.conn.commit()) ch.out("ok", .{}) else |err| {
                ch.conn.rollbackOpen();
                ch.fail(err);
            }
        } else if (std.mem.eql(u8, cmd, "rollback")) {
            ch.conn.rollbackOpen();
            ch.out("ok", .{});
        } else if (std.mem.eql(u8, cmd, "forget")) {
            // An id with no record: the lookup reads every member.
            if (ch.conn.forgetOutcome(@splat(7))) |found| ch.out("ok {}", .{found}) else |err| ch.fail(err);
        } else if (std.mem.eql(u8, cmd, "read")) {
            ch.read();
        } else if (std.mem.eql(u8, cmd, "ckpt")) {
            if (ch.conn.checkpointMember(word(&it))) |ran| ch.out("ok {s}", .{if (ran) "ran" else "skipped"}) else |err| ch.fail(err);
        } else if (std.mem.eql(u8, cmd, "top")) {
            // The newest transaction in m's log (the set starts with 1000
            // in it), on another page than `get`.
            var sb: [8]u8 = undefined;
            var qb: [64]u8 = undefined;
            const sql = std.fmt.bufPrintSentinel(&qb, "select coalesce(max(t), 0) from {s}.log where t < 1000", .{schema(&sb, word(&it))}, 0) catch unreachable;
            var v: [1]i64 = undefined;
            if (ch.row(sql, &v)) |_| ch.out("ok {d}", .{v[0]}) else |err| ch.fail(err);
        } else if (std.mem.eql(u8, cmd, "locks")) {
            // The shared-memory lock calls that reached SQLite's VFS since
            // the last `locks`: all, and those on the checkpoint lock.
            for (0..ch.members) |m| LockCount.watch(ch.conn.member_db[m].?.real);
            ch.out("ok {d} {d}", .{ LockCount.all, LockCount.ckpt });
            LockCount.all = 0;
            LockCount.ckpt = 0;
        } else if (std.mem.eql(u8, cmd, "pins")) {
            // Those on SQLite's WAL write lock.
            for (0..ch.members) |m| LockCount.watch(ch.conn.member_db[m].?.real);
            ch.out("ok {d}", .{LockCount.write});
            LockCount.write = 0;
        } else if (std.mem.eql(u8, cmd, "away")) {
            // Detach m; the next begin attaches it again, as it attaches a
            // store another handle bound.
            ch.conn.resolver = &Paths.all;
            if (ch.conn.detachMember(word(&it), .until_checkpoint)) ch.out("ok", .{}) else |err| ch.fail(err);
            ch.conn.generation +%= 1;
        } else if (std.mem.eql(u8, cmd, "queries")) {
            // Liveness queries of its begins (`settledCut`) since the last
            // `queries`.
            ch.out("ok {d}", .{ch.conn.stats.solo_queries});
            ch.conn.stats.solo_queries = 0;
        } else if (std.mem.eql(u8, cmd, "sql")) {
            var sb: [512]u8 = undefined;
            const sql = std.fmt.bufPrintSentinel(&sb, "{s}", .{line["sql ".len..]}, 0) catch unreachable;
            if (ch.conn.exec(sql)) ch.out("ok", .{}) else |err| ch.fail(err);
        } else if (std.mem.eql(u8, cmd, "pad")) {
            if (ch.pad(word(&it))) ch.out("ok", .{}) else |err| ch.fail(err);
        } else if (std.mem.eql(u8, cmd, "aborted")) {
            if (ch.aborted()) ch.out("ok", .{}) else |err| ch.out("err {t}", .{err});
        } else if (std.mem.eql(u8, cmd, "vacuum")) {
            if (ch.vacuum(word(&it))) ch.out("ok", .{}) else |err| ch.fail(err);
        } else if (std.mem.eql(u8, cmd, "freelist")) {
            var sb: [8]u8 = undefined;
            var qb: [64]u8 = undefined;
            const sql = std.fmt.bufPrintSentinel(&qb, "pragma {s}.freelist_count", .{schema(&sb, word(&it))}, 0) catch unreachable;
            var v: [1]i64 = undefined;
            if (ch.row(sql, &v)) |got| {
                if (got == null) ch.fail(error.Sqlite) else ch.out("ok {d}", .{v[0]});
            } else |err| ch.fail(err);
        } else if (std.mem.eql(u8, cmd, "close")) {
            ch.conn.close();
            ch.out("ok", .{});
            test_child.exit(0);
        } else {
            ch.out("err unknown", .{});
        }
    }
};

/// What a child needs of its scenario and `Spec`.
const Start = struct {
    dir: []const u8,
    members: usize,
    mode: Strategy,
    role: cwal.Role,
    wait_ms: c_int,
    persist: bool,
};

fn childMain(start: Start) !void {
    var paths: Paths = .{};
    paths.fill(start.dir, start.members);
    Paths.child = paths.slice();
    var ch: Child = .{
        .conn = undefined,
        .members = start.members,
        .mode = start.mode,
        .wait_ms = @intCast(start.wait_ms),
        .persist = start.persist,
    };
    ch.conn = cwal.Conn.open(paths.slice(), .{ .mode = .cwal, .role = start.role, .busy_timeout_ms = start.wait_ms }) catch |err| {
        ch.out("open-err {s}", .{errName(err)});
        test_child.exit(2);
    };
    ch.out("ready", .{});
    var line: [1024]u8 = undefined;
    var len: usize = 0;
    while (true) {
        if (std.mem.indexOfScalar(u8, line[0..len], '\n')) |nl| {
            ch.command(line[0..nl]);
            std.mem.copyForwards(u8, &line, line[nl + 1 .. len]);
            len -= nl + 1;
            continue;
        }
        const got = test_child.parent.read(line[len..]) catch break;
        len += got.len;
    }
    ch.conn.close();
}

/// Counts this process's calls of the unix VFS's xShmLock.
const LockCount = struct {
    var real: ?*const c.sqlite3_io_methods = null;
    var methods: c.sqlite3_io_methods = undefined;
    var all: u64 = 0;
    var ckpt: u64 = 0;
    var write: u64 = 0;

    fn watch(file: anytype) void {
        if (file.*.pMethods == &methods) return;
        real = file.*.pMethods;
        methods = real.?.*;
        methods.xShmLock = lock;
        file.*.pMethods = &methods;
    }

    fn lock(file: [*c]c.sqlite3_file, offset: c_int, n: c_int, flags: c_int) callconv(.c) c_int {
        all += 1;
        if (offset == 1) ckpt += 1;
        if (offset == 0) write += 1;
        return real.?.xShmLock.?(file, offset, n, flags);
    }
};

/// A connection outside the protocol to one member, in a process of its own
/// through SQLite's default VFS, as another program's would be. Each line
/// `ckpt <at> <n>` runs a passive checkpoint and replies "ok <rc> <copied>
/// <frames>", unless a signal comes first (`Outside.At`).
const Outside = struct {
    const At = enum {
        /// No signal.
        none,
        /// Killed right after the n-th page write to the database file;
        /// n = 0: right before the first.
        kill,
        /// Killed in the first page write, after 4096 bytes of it.
        kill_half,
        /// Killed right after the database file was cut to its new size.
        kill_cut,
        /// Stopped right before the first page write.
        stop,
        /// Stopped after the scan of the read marks, before SQLite records
        /// how far it will copy.
        stop_scanned,
    };
    var real: *const c.sqlite3_io_methods = undefined;
    var methods: c.sqlite3_io_methods = undefined;
    var at: At = .none;
    var left: u64 = 0;

    fn die() void {
        at = .none;
        os.crash();
    }

    /// Tell the parent, and wait until it says to go on (`Proc.proceed`).
    fn stop() void {
        at = .none;
        var line: [8]u8 = undefined;
        test_child.parent.send("stopped\n") catch os.exit(1);
        _ = test_child.parent.read(&line) catch os.exit(1);
    }

    fn write(file: [*c]c.sqlite3_file, data: ?*const anyopaque, n: c_int, offset: c.sqlite3_int64) callconv(.c) c_int {
        if (at == .stop) stop();
        if (at == .kill and left == 0) die();
        if (at == .kill_half) {
            _ = real.xWrite.?(file, data, 4096, offset);
            die();
        }
        const rc = real.xWrite.?(file, data, n, offset);
        if (at == .kill) {
            left -= 1;
            if (left == 0) die();
        }
        return rc;
    }

    fn truncate(file: [*c]c.sqlite3_file, size: c.sqlite3_int64) callconv(.c) c_int {
        const rc = real.xTruncate.?(file, size);
        if (at == .kill_cut) die();
        return rc;
    }

    fn shmLock(file: [*c]c.sqlite3_file, offset: c_int, n: c_int, flags: c_int) callconv(.c) c_int {
        // WAL_READ_LOCK(0)
        if (at == .stop_scanned and offset == 3 and n == 1 and flags == c.SQLITE_SHM_LOCK | c.SQLITE_SHM_EXCLUSIVE) stop();
        return real.xShmLock.?(file, offset, n, flags);
    }
};

fn outsideMain(dir: []const u8, m: usize) !void {
    var buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}/m{d}.db", .{ dir, m }, 0);
    var db: ?*c.sqlite3 = null;
    var file: ?*c.sqlite3_file = null;
    // SQLite checkpoints only a database it has read.
    if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE, null) != c.SQLITE_OK or
        c.sqlite3_exec(db, "select count(*) from kv", null, null, null) != c.SQLITE_OK or
        c.sqlite3_file_control(db, "main", c.SQLITE_FCNTL_FILE_POINTER, @ptrCast(&file)) != c.SQLITE_OK) return error.Sqlite;
    Outside.real = file.?.pMethods;
    Outside.methods = Outside.real.*;
    Outside.methods.xWrite = Outside.write;
    Outside.methods.xTruncate = Outside.truncate;
    Outside.methods.xShmLock = Outside.shmLock;
    file.?.pMethods = &Outside.methods;
    try test_child.parent.send("ready\n");
    var line: [64]u8 = undefined;
    while (true) {
        // As a killed program at the end: no close, so no checkpoint on
        // close.
        const got = test_child.parent.read(&line) catch return;
        var it = std.mem.tokenizeAny(u8, got, " \n");
        _ = it.next();
        Outside.at = std.meta.stringToEnum(Outside.At, it.next() orelse "") orelse return error.Command;
        Outside.left = try std.fmt.parseInt(u64, it.next() orelse "", 10);
        var frames: c_int = -1;
        var copied: c_int = -1;
        const rc = c.sqlite3_wal_checkpoint_v2(db, "main", c.SQLITE_CHECKPOINT_PASSIVE, &frames, &copied);
        Outside.at = .none;
        try test_child.parent.send(std.fmt.bufPrint(&buf, "ok {d} {d} {d}\n", .{ rc, copied, frames }) catch unreachable);
    }
}

const Paths = struct {
    buf: [max_members][300]u8 = undefined,
    list: [max_members][]const u8 = undefined,
    len: usize = 0,

    fn fill(p: *Paths, dir: []const u8, members: usize) void {
        for (0..members) |m| {
            p.list[m] = std.fmt.bufPrint(&p.buf[m], "{s}/m{d}.db", .{ dir, m }) catch unreachable;
        }
        p.len = members;
    }

    fn slice(p: *const Paths) []const []const u8 {
        return p.list[0..p.len];
    }

    /// In a child process: its set's members.
    var child: []const []const u8 = &.{};

    /// Lists them all, for `away` (`cwal.Options.resolver`).
    fn all(_: *cwal.Conn, out: *cwal.Listing) cwal.Error!void {
        for (child[1..], 1..) |path, m| {
            var sb: [8]u8 = undefined;
            try out.set(m, path, schema(&sb, m));
        }
    }
};

// ---------------------------------------------------------------------------
// The parent's side of a handle (mwtest.py `Proc`), logging transactions
// ---------------------------------------------------------------------------

const Proc = struct {
    sc: *Scenario,
    label: []const u8,
    child: test_child.Child,
    buf: [4096]u8 = undefined,
    len: usize = 0,
    line: [4096]u8 = undefined,
    tid: u64 = 0,
    active: bool = false,
    committing: bool = false,
    pending_tb: u64 = 0,
    saved: [256]u8 = undefined,
    txn_r: u32 = 0,
    txn_w: u32 = 0,

    fn send(p: *Proc, comptime fmt: []const u8, args: anytype) void {
        var b: [256]u8 = undefined;
        const s = std.fmt.bufPrint(&b, fmt ++ "\n", args) catch unreachable;
        p.child.send(s) catch {};
    }

    /// Let an outside checkpoint that stopped (`stopCheckpoint`) go on.
    fn proceed(p: *Proc) void {
        p.send("go", .{});
    }

    /// Fill `buf` until it holds a line or `timeout_ms` passes.
    fn fill(p: *Proc, timeout_ms: u64) bool {
        const deadline = now() + timeout_ms * std.time.ns_per_ms;
        while (std.mem.indexOfScalar(u8, p.buf[0..p.len], '\n') == null) {
            if (p.len == p.buf.len) return false;
            const left = (deadline -| now()) / std.time.ns_per_ms;
            const got = (p.child.poll(p.buf[p.len..], left) catch return false) orelse return false;
            p.len += got.len;
        }
        return true;
    }

    /// The next reply line, or null after `timeout_ms` (or if the process
    /// died). Valid until the next reply.
    fn reply(p: *Proc, timeout_ms: u64) ?[]const u8 {
        if (!p.fill(timeout_ms)) return null;
        const nl = std.mem.indexOfScalar(u8, p.buf[0..p.len], '\n').?;
        @memcpy(p.line[0..nl], p.buf[0..nl]);
        std.mem.copyForwards(u8, &p.buf, p.buf[nl + 1 .. p.len]);
        p.len -= nl + 1;
        return p.line[0..nl];
    }

    fn call(p: *Proc, comptime fmt: []const u8, args: anytype) ?[]const u8 {
        p.send(fmt, args);
        return p.reply(15_000);
    }

    fn begin(p: *Proc, tid: u64, r: u32, w: u32, strat: ?u8) ?[]const u8 {
        p.beginAsync(tid, r, w, strat);
        return p.beginDone(15_000);
    }

    fn beginAsync(p: *Proc, tid: u64, r: u32, w: u32, strat: ?u8) void {
        p.tid = tid;
        p.pending_tb = now();
        if (strat) |s| p.send("begin {d} {d} {d} {c}", .{ tid, r, w, s }) else p.send("begin {d} {d} {d}", .{ tid, r, w });
    }

    /// Whether a `beginAsync` is still waiting after 300 ms.
    fn beginWaits(p: *Proc) bool {
        return !p.fill(300);
    }

    fn beginDone(p: *Proc, timeout_ms: u64) ?[]const u8 {
        const res = p.reply(timeout_ms);
        p.active = isOk(res);
        if (p.active) p.sc.logBegin(p.tid, p.pending_tb);
        return res;
    }

    fn abort(p: *Proc) void {
        if (p.active) _ = p.call("rollback", .{});
        p.active = false;
    }

    /// End the transaction a statement failed in, keeping that failure's
    /// reply (the rollback's own reply reuses `line`).
    fn failed(p: *Proc, res: ?[]const u8) ?[]const u8 {
        const r = res orelse {
            p.abort();
            return null;
        };
        const n = @min(r.len, p.saved.len);
        @memcpy(p.saved[0..n], r[0..n]);
        p.abort();
        return p.saved[0..n];
    }

    fn get(p: *Proc, m: usize, k: u64) ?[]const u8 {
        if (!p.active) return "inactive";
        const res = p.call("get {d} {d}", .{ m, k });
        if (res != null and std.mem.startsWith(u8, res.?, "ok ")) {
            const src = std.fmt.parseInt(u64, res.?[3..], 10) catch 0;
            p.sc.logRead(p.tid, m, k, src);
            return res;
        }
        return p.failed(res);
    }

    fn put(p: *Proc, m: usize, k: u64) ?[]const u8 {
        if (!p.active) return "inactive";
        const res = p.call("put {d} {d}", .{ m, k });
        if (isOk(res)) {
            p.sc.logWrite(p.tid, m, k);
            return res;
        }
        return p.failed(res);
    }

    fn commitAsync(p: *Proc) void {
        p.committing = p.active;
        p.active = false;
        if (p.committing) p.send("commit", .{});
    }

    fn commitDone(p: *Proc, timeout_ms: u64) ?[]const u8 {
        if (!p.committing) return "inactive";
        const res = p.reply(timeout_ms) orelse return null;
        p.sc.logEnd(p.tid, isOk(res));
        return res;
    }

    fn commit(p: *Proc, timeout_ms: u64) ?[]const u8 {
        p.commitAsync();
        return p.commitDone(timeout_ms);
    }

    /// Start a whole transaction in the child (`Child.txn`).
    fn txnAsync(p: *Proc, tid: u64, r: u32, w: u32) void {
        p.txnHoldAsync(tid, r, w, 0);
    }

    /// `txnAsync`, holding its reservations `hold_ms` between its reads and
    /// its writes.
    fn txnHoldAsync(p: *Proc, tid: u64, r: u32, w: u32, hold_ms: u64) void {
        p.tid = tid;
        p.txn_r = r;
        p.txn_w = w;
        p.pending_tb = now();
        p.send("txn {d} {d} {d} {d}", .{ tid, r, w, hold_ms });
    }

    /// The reply of `txnAsync`, logged: nothing if it failed before its
    /// commit (it wrote nothing); an unacknowledged transaction if its
    /// commit failed or no reply came.
    fn txnDone(p: *Proc, timeout_ms: u64) ?[]const u8 {
        const res = p.reply(timeout_ms);
        var rest: []const u8 = "";
        if (res) |r| {
            if (std.mem.eql(u8, r, "ok") or std.mem.startsWith(u8, r, "ok ")) {
                rest = r[2..];
            } else if (std.mem.startsWith(u8, r, "err commit ")) {
                const tail = r["err commit ".len..];
                rest = tail[(std.mem.indexOfScalar(u8, tail, ' ') orelse tail.len)..];
            } else return res;
        }
        p.sc.logBegin(p.tid, p.pending_tb);
        var it = std.mem.tokenizeScalar(u8, rest, ' ');
        for (0..p.sc.members) |m| {
            if (p.txn_r & (@as(u32, 1) << @intCast(m)) == 0) continue;
            const src = std.fmt.parseInt(u64, it.next() orelse break, 10) catch break;
            p.sc.logRead(p.tid, m, 0, src);
        }
        for (0..p.sc.members) |m| {
            if (p.txn_w & (@as(u32, 1) << @intCast(m)) != 0) p.sc.logWrite(p.tid, m, 0);
        }
        if (res != null) p.sc.logEnd(p.tid, isOk(res));
        return res;
    }

    fn read(p: *Proc) ?[]const u8 {
        p.readAsync();
        return p.readDone();
    }

    fn readAsync(p: *Proc) void {
        p.pending_tb = now();
        p.send("read", .{});
    }

    fn readDone(p: *Proc) ?[]const u8 {
        const res = p.reply(15_000);
        if (res != null and std.mem.startsWith(u8, res.?, "ok")) p.sc.logView(p.pending_tb, now(), res.?[2..]);
        return res;
    }

    fn pointPath(p: *Proc, buf: []u8, point: []const u8, comptime ext: []const u8) [:0]const u8 {
        return std.fmt.bufPrintSentinel(buf, "{s}/{s}.{s}." ++ ext, .{ p.sc.dir, p.label, point }, 0) catch unreachable;
    }

    /// Whether the process reached pause point `point` within 15 s. A reply
    /// line means its pending command finished without pausing there, so
    /// stop waiting; the line stays buffered for the caller's `*Done`.
    fn reached(p: *Proc, point: []const u8) bool {
        var buf: [400]u8 = undefined;
        const path = p.pointPath(&buf, point, "reached");
        const deadline = now() + 15 * std.time.ns_per_s;
        while (true) {
            const fd = os.open(path.ptr, .{}) catch -1;
            if (fd >= 0) {
                os.close(fd);
                return true;
            }
            if (now() > deadline or !p.child.running()) return false;
            if (p.fill(2)) return false;
        }
    }

    fn go(p: *Proc, point: []const u8) void {
        var buf: [400]u8 = undefined;
        const fd = os.open(p.pointPath(&buf, point, "go").ptr, .{ .access = .write, .create = true }) catch -1;
        if (fd >= 0) os.close(fd);
    }

    fn kill(p: *Proc) void {
        p.child.kill();
    }
};

fn isOk(res: ?[]const u8) bool {
    const r = res orelse return false;
    return std.mem.eql(u8, r, "ok") or std.mem.startsWith(u8, r, "ok ");
}

fn eq(res: ?[]const u8, want: []const u8) bool {
    return res != null and std.mem.eql(u8, res.?, want);
}

/// A reply that stays valid after the next one; "none" for no reply.
const Kept = struct {
    buf: [64]u8 = undefined,

    fn of(k: *Kept, res: ?[]const u8) []const u8 {
        const r = res orelse "none";
        const n = @min(r.len, k.buf.len);
        @memcpy(k.buf[0..n], r[0..n]);
        return k.buf[0..n];
    }
};

// ---------------------------------------------------------------------------
// Scenario, log and checker (mwtest.py `Scenario` and `check`)
// ---------------------------------------------------------------------------

const Read = struct { m: usize, k: u64, src: u64 };
const Write = struct { m: usize, k: u64 };

const TxnLog = struct {
    tid: u64,
    begin: u64,
    end: ?u64 = null,
    ok: bool = false,
    reads: std.ArrayList(Read) = .empty,
    writes: std.ArrayList(Write) = .empty,

    fn wmask(t: *const TxnLog) u32 {
        var mask: u32 = 0;
        for (t.writes.items) |w| mask |= @as(u32, 1) << @intCast(w.m);
        return mask;
    }

    fn wrote(t: *const TxnLog, m: usize, k: u64) bool {
        for (t.writes.items) |w| if (w.m == m and w.k == k) return true;
        return false;
    }
};

const ViewLog = struct {
    tb: u64,
    te: u64,
    cnt: [max_members]u64 = @splat(0),
    last: [max_members]u64 = @splat(0),
};

const Scenario = struct {
    tmp: std.testing.TmpDir,
    dir_buf: [256]u8 = undefined,
    dir: [:0]const u8 = "",
    mutate_buf: [64]u8 = undefined,
    mutate: [:0]const u8 = "",
    members: usize,
    mode: Strategy,
    procs: [max_procs]Proc = undefined,
    nprocs: usize = 0,
    txns: std.ArrayList(TxnLog) = .empty,
    views: std.ArrayList(ViewLog) = .empty,
    notes: std.ArrayList(u8) = .empty,
    violations: std.ArrayList([]u8) = .empty,
    /// Recovery must refuse the set (`checkRefused`).
    refused: bool = false,

    fn create(members: usize, mode: Strategy, mutate: []const u8) !*Scenario {
        registerOnce();
        const sc = try gpa.create(Scenario);
        sc.* = .{ .tmp = std.testing.tmpDir(.{}), .members = members, .mode = mode };
        sc.dir = try std.fmt.bufPrintSentinel(&sc.dir_buf, ".zig-cache/tmp/{s}", .{&sc.tmp.sub_path}, 0);
        sc.mutate = try std.fmt.bufPrintSentinel(&sc.mutate_buf, "{s}", .{mutate}, 0);
        errdefer sc.destroy();
        try sc.seed();
        // Transaction 1000 writes every member.
        const w = try sc.proc("init", .{ .mode = .declared });
        _ = w.begin(1000, 0, (@as(u32, 1) << @intCast(members)) - 1, null);
        for (0..members) |m| _ = w.put(m, 1);
        if (!isOk(w.commit(15_000)) or !isOk(w.call("close", .{}))) return error.WarmUpFailed;
        w.kill();
        return sc;
    }

    fn destroy(sc: *Scenario) void {
        for (sc.procs[0..sc.nprocs]) |*p| p.kill();
        for (sc.txns.items) |*t| {
            t.reads.deinit(gpa);
            t.writes.deinit(gpa);
        }
        sc.txns.deinit(gpa);
        sc.views.deinit(gpa);
        sc.notes.deinit(gpa);
        for (sc.violations.items) |v| gpa.free(v);
        sc.violations.deinit(gpa);
        if (os.getenv("MW_KEEP") != null) std.debug.print("kept {s}\n", .{sc.dir}) else sc.tmp.cleanup();
        gpa.destroy(sc);
    }

    fn seed(sc: *Scenario) !void {
        for (0..sc.members) |m| {
            var buf: [300]u8 = undefined;
            const path = try std.fmt.bufPrintSentinel(&buf, "{s}/m{d}.db", .{ sc.dir, m }, 0);
            var db: ?*c.sqlite3 = null;
            defer _ = c.sqlite3_close(db);
            if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, null) != c.SQLITE_OK) return error.Sqlite;
            if (c.sqlite3_exec(db, "pragma journal_mode=wal; create table kv(k integer primary key, v integer not null, t integer not null);" ++
                " create table log(id integer primary key, t integer not null); insert into kv values (0, 0, 0), (1, 0, 0)", null, null, null) != c.SQLITE_OK)
                return error.Sqlite;
        }
    }

    fn proc(sc: *Scenario, label: [:0]const u8, spec: Spec) !*Proc {
        if (sc.nprocs == max_procs) return error.TooManyProcs;
        const io = std.testing.io;
        var buf: [300]u8 = undefined;
        const stderr = try std.Io.Dir.cwd().createFile(io, try std.fmt.bufPrint(&buf, "{s}/stderr-{d}.txt", .{ sc.dir, sc.nprocs }), .{});
        defer stderr.close(io);
        const child = if (spec.outside) |m| try test_child.spawn(outsideMain, .{ sc.dir, m }, .{ .stderr = .{ .file = stderr } }) else child: {
            var env: std.ArrayList([2][]const u8) = .empty;
            defer env.deinit(gpa);
            try env.appendSlice(gpa, &.{ .{ "CWAL_LABEL", label }, .{ "CWAL_PAUSE_DIR", sc.dir } });
            if (sc.mutate.len > 0) try env.append(gpa, .{ "CWAL_MUTATE", sc.mutate });
            try env.appendSlice(gpa, spec.env);
            break :child try cwal_child.spawn(childMain, .{.{
                .dir = sc.dir,
                .members = sc.members,
                .mode = spec.mode orelse sc.mode,
                .role = spec.role,
                .wait_ms = spec.wait_ms,
                .persist = spec.persist,
            }}, .{ .env = env.items, .stderr = .{ .file = stderr } });
        };
        const p = &sc.procs[sc.nprocs];
        p.* = .{ .sc = sc, .label = label, .child = child };
        sc.nprocs += 1;
        if (spec.wait_ready) {
            const first = p.reply(30_000);
            if (first == null or !std.mem.eql(u8, first.?, "ready")) {
                std.debug.print("{s}: {s}\n", .{ label, first orelse "(no reply)" });
                return error.ProcNotReady;
            }
        }
        return p;
    }

    fn note(sc: *Scenario, comptime fmt: []const u8, args: anytype) void {
        sc.notes.print(gpa, fmt ++ "\n", args) catch {};
    }

    fn violation(sc: *Scenario, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.allocPrint(gpa, fmt, args) catch return;
        sc.violations.append(gpa, s) catch gpa.free(s);
    }

    fn txn(sc: *Scenario, tid: u64) ?*TxnLog {
        for (sc.txns.items) |*t| if (t.tid == tid) return t;
        return null;
    }

    fn logBegin(sc: *Scenario, tid: u64, tb: u64) void {
        sc.txns.append(gpa, .{ .tid = tid, .begin = tb }) catch {};
    }

    fn logRead(sc: *Scenario, tid: u64, m: usize, k: u64, src: u64) void {
        const t = sc.txn(tid) orelse return;
        t.reads.append(gpa, .{ .m = m, .k = k, .src = src }) catch {};
    }

    fn logWrite(sc: *Scenario, tid: u64, m: usize, k: u64) void {
        const t = sc.txn(tid) orelse return;
        t.writes.append(gpa, .{ .m = m, .k = k }) catch {};
    }

    fn logEnd(sc: *Scenario, tid: u64, ok: bool) void {
        const t = sc.txn(tid) orelse return;
        t.end = now();
        t.ok = ok;
    }

    /// `text`: " cnt:last" per member.
    fn logView(sc: *Scenario, tb: u64, te: u64, text: []const u8) void {
        var v: ViewLog = .{ .tb = tb, .te = te };
        var it = std.mem.tokenizeScalar(u8, text, ' ');
        var m: usize = 0;
        while (it.next()) |pair| : (m += 1) {
            if (m == max_members) break;
            const colon = std.mem.indexOfScalar(u8, pair, ':') orelse continue;
            v.cnt[m] = std.fmt.parseInt(u64, pair[0..colon], 10) catch 0;
            v.last[m] = std.fmt.parseInt(u64, pair[colon + 1 ..], 10) catch 0;
        }
        sc.views.append(gpa, v) catch {};
    }

    /// Kill every process, recover the set with a fresh handle and check
    /// the log against the members' final state. The mutation applies to
    /// that recovery too.
    fn finish(sc: *Scenario) !void {
        for (sc.procs[0..sc.nprocs]) |*p| p.kill();
        // The engine reports a live writer that named a member without its
        // reservation on stderr ("LIVE"): a protocol violation.
        for (sc.procs[0..sc.nprocs], 0..) |*p, i| sc.scanStderr(i, p.label);
        if (sc.refused) return sc.checkRefused();
        var logs: [max_members]std.ArrayList(u64) = @splat(.empty);
        defer for (&logs) |*l| l.deinit(gpa);
        try sc.dump(&logs);
        try sc.check(logs[0..sc.members]);
    }

    /// A refused set: opening it is refused too, and every member still has
    /// every transaction that was acknowledged. As in `directedOutside`, the
    /// open leaves out the check that comes before what the scenario is about.
    fn checkRefused(sc: *Scenario) !void {
        const saved = cwal.fault.mutate;
        cwal.fault.mutate = "live-unseen";
        defer cwal.fault.mutate = saved;
        var paths: Paths = .{};
        paths.fill(sc.dir, sc.members);
        if (cwal.Conn.open(paths.slice(), .{ .mode = .cwal, .role = .reader })) |conn| {
            conn.close();
            sc.violation("REC a refused set opened", .{});
        } else |err| if (err != error.ProtocolViolation) sc.violation("REC open-err {s}", .{@errorName(err)});
        for (0..sc.members) |m| {
            var buf: [300]u8 = undefined;
            const path = try std.fmt.bufPrintSentinel(&buf, "{s}/m{d}.db", .{ sc.dir, m }, 0);
            var db: ?*c.sqlite3 = null;
            defer _ = c.sqlite3_close(db);
            if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE, null) != c.SQLITE_OK) return error.Sqlite;
            for (sc.txns.items) |*t| {
                if (!t.ok or t.wmask() & (@as(u32, 1) << @intCast(m)) == 0) continue;
                var qb: [80]u8 = undefined;
                const q = try std.fmt.bufPrintSentinel(&qb, "select 1 from log where t = {d}", .{t.tid}, 0);
                var stmt: ?*c.sqlite3_stmt = null;
                defer _ = c.sqlite3_finalize(stmt);
                if (c.sqlite3_prepare_v2(db, q.ptr, -1, &stmt, null) != c.SQLITE_OK or c.sqlite3_step(stmt) != c.SQLITE_ROW)
                    sc.violation("DUR t{d} acknowledged but not on m{d} after the refusal", .{ t.tid, m });
            }
        }
    }

    fn scanStderr(sc: *Scenario, i: usize, label: []const u8) void {
        var buf: [300]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/stderr-{d}.txt", .{ sc.dir, i }) catch return;
        var text: [16384]u8 = undefined;
        const got = std.Io.Dir.cwd().readFile(std.testing.io, path, &text) catch return;
        var it = std.mem.tokenizeScalar(u8, got, '\n');
        while (it.next()) |line| {
            if (std.mem.indexOf(u8, line, "LIVE") != null) sc.violation("LIVE {s}: {s}", .{ label, line });
        }
    }

    fn dump(sc: *Scenario, logs: *[max_members]std.ArrayList(u64)) !void {
        const saved = cwal.fault.mutate;
        cwal.fault.mutate = sc.mutate;
        defer cwal.fault.mutate = saved;
        var paths: Paths = .{};
        paths.fill(sc.dir, sc.members);
        const conn = cwal.Conn.open(paths.slice(), .{ .mode = .cwal, .role = .reader }) catch |err| {
            sc.violation("REC open-err {s}", .{@errorName(err)});
            return;
        };
        defer conn.close();
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            if (conn.beginRead(0)) break else |err| {
                if (attempt > 100) {
                    sc.violation("REC dump begin {s}", .{@errorName(err)});
                    return;
                }
            }
        }
        defer conn.rollbackOpen();
        for (0..sc.members) |m| {
            var sb: [8]u8 = undefined;
            var buf: [160]u8 = undefined;
            const s = schema(&sb, m);
            var stmt: ?*c.sqlite3_stmt = null;
            const ic = try std.fmt.bufPrintSentinel(&buf, "pragma {s}.integrity_check", .{s}, 0);
            if (c.sqlite3_prepare_v2(conn.db, ic.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
            while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
                const text = std.mem.span(c.sqlite3_column_text(stmt, 0));
                if (!std.mem.eql(u8, text, "ok")) sc.violation("INTEGRITY m{d} {s}", .{ m, text });
            }
            _ = c.sqlite3_finalize(stmt);
            const q = try std.fmt.bufPrintSentinel(&buf, "select t from {s}.log order by id", .{s}, 0);
            stmt = null;
            if (c.sqlite3_prepare_v2(conn.db, q.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
            defer _ = c.sqlite3_finalize(stmt);
            while (true) {
                const rc = c.sqlite3_step(stmt);
                if (rc == c.SQLITE_DONE) break;
                if (rc != c.SQLITE_ROW) {
                    sc.violation("REC dump m{d}: {s}", .{ m, c.sqlite3_errmsg(conn.db) });
                    break;
                }
                try logs[m].append(gpa, @intCast(c.sqlite3_column_int64(stmt, 0)));
            }
        }
    }

    fn check(sc: *Scenario, logs: []std.ArrayList(u64)) !void {
        // Committed transactions and the members they are on.
        var committed: std.ArrayList(struct { tid: u64, mask: u32 }) = .empty;
        defer committed.deinit(gpa);
        for (logs, 0..) |l, m| {
            for (l.items, 0..) |t, i| {
                if (std.mem.indexOfScalar(u64, l.items[0..i], t) != null) sc.violation("ATOM t{d} twice on m{d}", .{ t, m });
                const bit = @as(u32, 1) << @intCast(m);
                for (committed.items) |*e| {
                    if (e.tid == t) {
                        e.mask |= bit;
                        break;
                    }
                } else try committed.append(gpa, .{ .tid = t, .mask = bit });
            }
        }
        const Lookup = struct {
            fn mask(list: anytype, tid: u64) ?u32 {
                for (list) |e| if (e.tid == tid) return e.mask;
                return null;
            }
        };
        for (committed.items) |e| {
            const t = sc.txn(e.tid) orelse {
                sc.violation("ATOM t{d} committed without a log", .{e.tid});
                continue;
            };
            if (e.mask != t.wmask()) sc.violation("ATOM t{d} on {x} but wrote {x}", .{ e.tid, e.mask, t.wmask() });
        }
        for (sc.txns.items) |*t| {
            const on = Lookup.mask(committed.items, t.tid);
            if (t.ok and on == null and t.writes.items.len > 0) sc.violation("DUR t{d} acknowledged but lost", .{t.tid});
            if (on == null) continue;
            for (t.reads.items) |r| {
                if (r.src != 0 and r.src != t.tid and Lookup.mask(committed.items, r.src) == null)
                    sc.violation("SER t{d} read m{d}.{d} from uncommitted t{d}", .{ t.tid, r.m, r.k, r.src });
            }
        }
        // Reader views: a prefix of each member's final log, and every
        // transaction seen on all of its members or none.
        for (sc.views.items, 0..) |v, i| {
            var seen: std.ArrayList(struct { tid: u64, mask: u32 }) = .empty;
            defer seen.deinit(gpa);
            for (logs, 0..) |l, m| {
                const n = v.cnt[m];
                if (n > l.items.len or (n > 0 and l.items[n - 1] != v.last[m]) or (n == 0 and v.last[m] != 0)) {
                    sc.violation("DUR view#{d} saw m{d}={d}:{d}, final log has {d}", .{ i, m, n, v.last[m], l.items.len });
                    continue;
                }
                for (l.items[0..n]) |t| {
                    const bit = @as(u32, 1) << @intCast(m);
                    for (seen.items) |*e| {
                        if (e.tid == t) {
                            e.mask |= bit;
                            break;
                        }
                    } else try seen.append(gpa, .{ .tid = t, .mask = bit });
                }
            }
            for (seen.items) |e| {
                const all = Lookup.mask(committed.items, e.tid) orelse continue;
                if (all != e.mask) sc.violation("ATOM view#{d} saw t{d} on {x} of {x}", .{ i, e.tid, e.mask, all });
            }
        }
        try sc.checkGraph(logs, committed.items.len, committed.items);
    }

    /// The serialization graph: log order per member, read-from and
    /// anti-dependency edges, reader views and real-time order. A cycle is a
    /// SER violation.
    fn checkGraph(sc: *Scenario, logs: []std.ArrayList(u64), nc: usize, committed: anytype) !void {
        const nv = sc.views.items.len;
        // Nodes: committed transactions, views, then end events.
        const Time = struct { tb: u64, te: ?u64, node: u32 };
        var timed: std.ArrayList(Time) = .empty;
        defer timed.deinit(gpa);
        for (committed, 0..) |e, i| {
            const t = sc.txn(e.tid) orelse continue;
            try timed.append(gpa, .{ .tb = t.begin, .te = if (t.ok) t.end else null, .node = @intCast(i) });
        }
        for (sc.views.items, 0..) |v, i| try timed.append(gpa, .{ .tb = v.tb, .te = v.te, .node = @intCast(nc + i) });
        var ends: std.ArrayList(struct { te: u64, node: u32 }) = .empty;
        defer ends.deinit(gpa);
        for (timed.items) |t| if (t.te) |te| try ends.append(gpa, .{ .te = te, .node = t.node });
        std.mem.sort(@TypeOf(ends.items[0]), ends.items, {}, struct {
            fn lt(_: void, a: @TypeOf(ends.items[0]), b: @TypeOf(ends.items[0])) bool {
                return a.te < b.te;
            }
        }.lt);
        const n = nc + nv + ends.items.len;
        var edges: std.ArrayList([2]u32) = .empty;
        defer edges.deinit(gpa);
        const Idx = struct {
            fn of(list: anytype, tid: u64) ?u32 {
                for (list, 0..) |e, i| if (e.tid == tid) return @intCast(i);
                return null;
            }
        };
        for (logs) |l| {
            for (1..@max(l.items.len, 1)) |i| {
                const a = Idx.of(committed, l.items[i - 1]).?;
                const b = Idx.of(committed, l.items[i]).?;
                if (a != b) try edges.append(gpa, .{ a, b });
            }
        }
        var writers: std.ArrayList(u64) = .empty;
        defer writers.deinit(gpa);
        for (committed, 0..) |e, ti| {
            const t = sc.txn(e.tid) orelse continue;
            for (t.reads.items) |r| {
                if (r.src == t.tid) continue;
                writers.clearRetainingCapacity();
                for (logs[r.m].items) |w| {
                    const wt = sc.txn(w) orelse continue;
                    if (!wt.wrote(r.m, r.k)) continue;
                    if (writers.items.len == 0 or writers.items[writers.items.len - 1] != w) try writers.append(gpa, w);
                }
                var next: []const u64 = writers.items;
                if (r.src != 0) {
                    const s = Idx.of(committed, r.src) orelse continue;
                    if (s != ti) try edges.append(gpa, .{ s, @intCast(ti) });
                    const at = std.mem.indexOfScalar(u64, writers.items, r.src) orelse {
                        sc.violation("SER t{d} read m{d}.{d} from t{d}, which did not write it", .{ t.tid, r.m, r.k, r.src });
                        continue;
                    };
                    next = writers.items[at + 1 ..];
                }
                for (next) |x| {
                    if (x == t.tid) continue;
                    try edges.append(gpa, .{ @intCast(ti), Idx.of(committed, x).? });
                    break;
                }
            }
        }
        for (sc.views.items, 0..) |v, i| {
            const node: u32 = @intCast(nc + i);
            for (logs, 0..) |l, m| {
                const cnt = v.cnt[m];
                if (cnt > l.items.len) continue;
                if (cnt > 0) try edges.append(gpa, .{ Idx.of(committed, l.items[cnt - 1]).?, node });
                if (cnt < l.items.len) try edges.append(gpa, .{ node, Idx.of(committed, l.items[cnt]).? });
            }
        }
        // Real time: whatever ended before another began precedes it.
        for (ends.items, 0..) |e, j| {
            const end: u32 = @intCast(nc + nv + j);
            try edges.append(gpa, .{ e.node, end });
            if (j > 0) try edges.append(gpa, .{ end - 1, end });
        }
        for (timed.items) |t| {
            var j: usize = 0;
            while (j < ends.items.len and ends.items[j].te < t.tb) j += 1;
            if (j > 0) try edges.append(gpa, .{ @intCast(nc + nv + j - 1), t.node });
        }
        // Kahn's algorithm.
        const indeg = try gpa.alloc(u32, n);
        defer gpa.free(indeg);
        @memset(indeg, 0);
        for (edges.items) |e| indeg[e[1]] += 1;
        var queue: std.ArrayList(u32) = .empty;
        defer queue.deinit(gpa);
        for (indeg, 0..) |d, i| if (d == 0) try queue.append(gpa, @intCast(i));
        var done: usize = 0;
        while (queue.pop()) |x| {
            done += 1;
            for (edges.items) |e| {
                if (e[0] != x) continue;
                indeg[e[1]] -= 1;
                if (indeg[e[1]] == 0) try queue.append(gpa, e[1]);
            }
        }
        if (done == n) return;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        for (indeg, 0..) |d, i| {
            if (d == 0) continue;
            if (i < nc) try text.print(gpa, " t{d}", .{committed[i].tid}) else if (i < nc + nv) try text.print(gpa, " view#{d}", .{i - nc});
        }
        sc.violation("SER cycle among{s}", .{text.items});
    }
};

// ---------------------------------------------------------------------------
// Scenarios (mwtest.py, same names)
// ---------------------------------------------------------------------------

/// Write skew: t1 r[0] w[1] and t2 r[1] w[0], overlapping.
fn c1(s: *Scenario) !void {
    const a = try s.proc("a", .{});
    const b = try s.proc("b", .{});
    _ = a.begin(1, 1, 2, null);
    _ = a.get(0, 0);
    _ = a.put(1, 0);
    if (s.mode == .declared) {
        b.beginAsync(2, 2, 1, null);
        s.note("t1 commit: {?s}", .{a.commit(15_000)});
        s.note("t2 begin: {?s}", .{b.beginDone(15_000)});
    } else {
        s.note("t2 begin: {?s}", .{b.begin(2, 2, 1, null)});
    }
    _ = b.get(1, 0);
    s.note("t2 put m0: {?s}", .{b.put(0, 0)});
    if (s.mode != .declared) s.note("t1 commit: {?s}", .{a.commit(15_000)});
    s.note("t2 commit: {?s}", .{b.commit(15_000)});
}

/// Read-only anomaly: t1 r[1] w[0] in flight; t2 w[1,2] commits; a reader
/// sees t2 only.
fn c2(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_PAUSE", "hook" }} });
    const b = try s.proc("b", .{});
    const r = try s.proc("r", .{ .role = .reader });
    _ = a.begin(1, 2, 1, null);
    _ = a.get(1, 0);
    _ = a.put(0, 0);
    a.commitAsync();
    s.note("t1 at hook: {}", .{a.reached("hook")});
    s.note("t2 begin: {?s}", .{b.begin(2, 0, 6, null)});
    s.note("t2 put m1: {?s}", .{b.put(1, 0)});
    _ = b.put(2, 0);
    s.note("t2 commit: {?s}", .{b.commit(15_000)});
    s.note("reader: {?s}", .{r.read()});
    a.go("hook");
    s.note("t1 commit: {?s}", .{a.commitDone(15_000)});
}

fn walSize(s: *Scenario, m: usize) i64 {
    var buf: [300]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "{s}/m{d}.db-wal", .{ s.dir, m }, 0) catch return -1;
    const fd = os.open(path.ptr, .{}) catch -1;
    if (fd < 0) return -1;
    defer os.close(fd);
    return os.fileSize(fd) orelse -1;
}

/// t1 r[0] w[1] fails its sync; t2 r[1] w[0] commits; process crash. The
/// WAL starts empty, so SQLite's first WAL sync is the new WAL header's;
/// the second is t1's commit frame.
fn c3FailedSync(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{ .{ "CWAL_FAIL_TAG", "sync-wal" }, .{ "CWAL_FAIL_AT", "2" } } });
    const b = try s.proc("b", .{});
    s.note("m1 wal before: {d}", .{walSize(s, 1)});
    _ = a.begin(1, 1, 2, null);
    _ = a.get(0, 0);
    _ = a.put(1, 0);
    s.note("t1 commit: {?s}", .{a.commit(15_000)});
    s.note("m1 wal after: {d}", .{walSize(s, 1)});
    _ = b.begin(2, 2, 1, null);
    _ = b.get(1, 0);
    _ = b.put(0, 0);
    s.note("t2 commit: {?s}", .{b.commit(15_000)});
}

/// The only handle, which opened alone, commits t1 w[0,1]: m0 publishes and
/// m1's commit sync fails, so t1 is fenced. The handle then closes. Its
/// close must not checkpoint: the torn t1 would reach m0's database file,
/// where recovery cannot roll it back. With empty WALs the syncs are m0's
/// header, m0's commit, m1's header, m1's commit.
fn c3FencedClose(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{ .{ "CWAL_FAIL_TAG", "sync-wal" }, .{ "CWAL_FAIL_AT", "4" } } });
    _ = a.begin(1, 0, 3, null);
    _ = a.put(0, 0);
    _ = a.put(1, 0);
    s.note("t1 commit: {?s}", .{a.commit(15_000)});
    s.note("close: {?s}", .{a.call("close", .{})});
    s.note("m0 wal after close: {d}", .{walSize(s, 0)});
}

/// t1 r[1] w[0] fails its sync and its truncation; t2 w[1,2] commits; a
/// reader sees t2.
fn c3FenceReadSet(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{ .{ "CWAL_FAIL_TAG", "sync-wal,rollback-truncate" }, .{ "CWAL_FAIL_AT", "2" }, .{ "CWAL_FAIL_STICKY", "1" } } });
    const b = try s.proc("b", .{});
    const r = try s.proc("r", .{ .role = .reader });
    // In mixed mode t1 is optimistic and t2 declared: an optimistic t2
    // would refuse to commit on m1 (still in t1's read set) for reasons
    // other than the fence the mutation removes.
    _ = a.begin(1, 2, 1, if (s.mode == .mixed) 'o' else null);
    _ = a.get(1, 0);
    _ = a.put(0, 0);
    s.note("t1 commit: {?s}", .{a.commit(15_000)});
    s.note("t2 begin: {?s}", .{b.begin(2, 0, 6, null)});
    s.note("t2 put m1: {?s}", .{b.put(1, 0)});
    _ = b.put(2, 0);
    s.note("t2 commit: {?s}", .{b.commit(15_000)});
    s.note("reader: {?s}", .{r.read()});
}

/// t1 r[1] w[0] is killed after syncing m0; t2 w[1,2] commits; a reader sees
/// t2.
fn c3ReadIntent(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", "sync-m0" }} });
    const b = try s.proc("b", .{});
    const r = try s.proc("r", .{ .role = .reader });
    _ = a.begin(1, 2, 1, if (s.mode == .mixed) 'o' else null);
    _ = a.get(1, 0);
    _ = a.put(0, 0);
    s.note("t1 commit: {?s}", .{a.commit(3000)});
    a.kill();
    s.note("t2 begin: {?s}", .{b.begin(2, 0, 6, null)});
    s.note("t2 put m1: {?s}", .{b.put(1, 0)});
    _ = b.put(2, 0);
    s.note("t2 commit: {?s}", .{b.commit(15_000)});
    s.note("reader: {?s}", .{r.read()});
}

/// t1 r[0] w[1] killed after syncing m1; a checkpointer clears it; t3 w[0];
/// a reader sees t3.
fn c3SoloDiscard(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", "sync-m1" }} });
    const b = try s.proc("b", .{});
    const r = try s.proc("r", .{ .role = .reader });
    _ = a.begin(1, 1, 2, null);
    _ = a.get(0, 0);
    _ = a.put(1, 0);
    s.note("t1 commit: {?s}", .{a.commit(3000)});
    a.kill();
    s.note("ckpt m1: {?s}", .{b.call("ckpt 1", .{})});
    _ = b.begin(3, 0, 1, null);
    _ = b.put(0, 0);
    s.note("t3 commit: {?s}", .{b.commit(15_000)});
    s.note("reader: {?s}", .{r.read()});
}

/// t1 w[1] is killed after syncing m1. A new writer holds the dead writer's
/// slot byte, before it finds the slot taken, while another handle's death
/// check finds t1: the check must not take t1 for a live writer (#304).
fn d1SlotClaim(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", "sync-m1" }} });
    const b = try s.proc("b", .{});
    _ = a.begin(1, 0, 2, null);
    _ = a.put(1, 0);
    s.note("t1 commit: {?s}", .{a.commit(3000)});
    a.kill();
    const n = try s.proc("n", .{ .env = &.{.{ "CWAL_PAUSE", "slot-locked" }}, .wait_ready = false });
    if (!n.reached("slot-locked")) s.violation("HARNESS n did not reach slot-locked", .{});
    b.send("ckpt 1", .{});
    s.note("ckpt m1 waits: {}", .{!b.fill(200)});
    n.go("slot-locked");
    const ckpt = b.reply(15_000);
    if (!isOk(ckpt)) s.violation("SLOT ckpt m1: {?s}", .{ckpt});
    s.note("n opens: {?s}", .{n.reply(15_000)});
    s.note("t2 begin: {?s}", .{n.begin(2, 0, 2, null)});
    const put = n.put(1, 0);
    const done = n.commit(15_000);
    if (!isOk(put) or !isOk(done)) s.violation("SLOT t2: put {?s}, commit {?s}", .{ put, done });
}

/// t1 w[0,1] and t2 w[2,3] are both killed after their first member synced.
fn c4(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_PAUSE", "sync-m0" }} });
    const b = try s.proc("b", .{ .env = &.{.{ "CWAL_PAUSE", "sync-m2" }} });
    _ = a.begin(1, 0, 3, null);
    _ = a.put(0, 0);
    _ = a.put(1, 0);
    _ = b.begin(2, 0, 12, null);
    _ = b.put(2, 0);
    _ = b.put(3, 0);
    a.commitAsync();
    b.commitAsync();
    const pa = a.reached("sync-m0");
    const pb = b.reached("sync-m2");
    s.note("paused: {} {}", .{ pa, pb });
    if (!pa) s.note("t1 commit: {?s}", .{a.commitDone(100)});
    if (!pb) s.note("t2 commit: {?s}", .{b.commitDone(100)});
    a.kill();
    b.kill();
}

/// t1 w[0,1] completes; t2 w[0,1] is killed after syncing m0.
fn c5(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_PAUSE", "sync-m0:2" }} });
    _ = a.begin(1, 0, 3, null);
    _ = a.put(0, 0);
    _ = a.put(1, 0);
    s.note("t1 commit: {?s}", .{a.commit(15_000)});
    _ = a.begin(2, 0, 3, null);
    _ = a.put(0, 0);
    _ = a.put(1, 0);
    a.commitAsync();
    s.note("paused: {}", .{a.reached("sync-m0")});
    a.kill();
}

/// t1 w[0,1] killed after publishing m0; a checkpointer takes R[m0].
fn c6Death(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", "write-m1" }} });
    const b = try s.proc("b", .{});
    _ = a.begin(1, 0, 3, null);
    _ = a.put(0, 0);
    _ = a.put(1, 0);
    s.note("t1 commit: {?s}", .{a.commit(3000)});
    a.kill();
    s.note("ckpt m0: {?s}", .{b.call("ckpt 0", .{})});
}

/// t1 w[0,1] publishes m0 and fails writing m1; then m0 is checkpointed.
fn c6Rollback(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{ .{ "CWAL_FAIL_TAG", "write-wal" }, .{ "CWAL_FAIL_AT", c6_fail_at } } });
    const b = try s.proc("b", .{});
    _ = a.begin(1, 0, 3, null);
    _ = a.put(0, 0);
    _ = a.put(1, 0);
    s.note("t1 commit: {?s}", .{a.commit(15_000)});
    s.note("wal m0 {d} m1 {d}", .{ walSize(s, 0), walSize(s, 1) });
    s.note("ckpt m0: {?s}", .{b.call("ckpt 0", .{})});
}

/// The WAL write of t1's commit that fails in `c6Rollback`: the first one
/// on m1. Every scenario starts with empty WALs (the warm-up's last close
/// checkpoints them), so m0's commit is its WAL header (1) and three frames
/// of two writes each (frame header, page): 2-7.
const c6_fail_at = "8";

/// t1 w[0,1] pauses after SQLite released m0's write lock; t2 w[0] begins.
fn c7(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_PAUSE", "wunlock-m0" }} });
    const b = try s.proc("b", .{ .wait_ms = 500 });
    _ = a.begin(1, 0, 3, null);
    _ = a.put(0, 0);
    _ = a.put(1, 0);
    a.commitAsync();
    s.note("paused: {}", .{a.reached("wunlock-m0")});
    if (s.mode == .declared) {
        s.note("t2 begin: {?s}", .{b.begin(2, 0, 1, null)});
    } else {
        _ = b.begin(2, 0, 1, null);
        s.note("t2 put m0: {?s}", .{b.put(0, 0)});
    }
    s.note("t2 commit: {?s}", .{b.commit(15_000)});
    a.go("wunlock-m0");
    s.note("t1 commit: {?s}", .{a.commitDone(15_000)});
}

/// A reader pins m0 (no window is open, so it reads without a cut); t1 w[0]
/// commits; then t2 w[1] commits; the reader pins m1.
fn c8(s: *Scenario) !void {
    const r = try s.proc("r", .{ .role = .reader, .env = &.{.{ "CWAL_PAUSE", "pin-m0" }} });
    const a = try s.proc("a", .{});
    const b = try s.proc("b", .{});
    r.readAsync();
    s.note("paused: {}", .{r.reached("pin-m0")});
    _ = a.begin(1, 0, 1, null);
    _ = a.put(0, 0);
    s.note("t1 commit: {?s}", .{a.commit(15_000)});
    _ = b.begin(2, 0, 2, null);
    _ = b.put(1, 0);
    s.note("t2 commit: {?s}", .{b.commit(15_000)});
    r.go("pin-m0");
    s.note("reader: {?s}", .{r.readDone()});
}

/// t1 w[0,1] is killed after publishing m0 (recovery needs markers).
fn c9NoMarkers(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", "write-m1" }} });
    _ = a.begin(1, 0, 3, null);
    _ = a.put(0, 0);
    _ = a.put(1, 0);
    s.note("t1 commit: {?s}", .{a.commit(3000)});
}

/// C10 (N2): t1 w[0,1] dies at phase two (published on both, windows still
/// open) while b has its writer slot but has not opened SQLite yet. b must
/// rebuild the fenced members' wal-indexes, then recover.
fn c10FencedRebuild(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", "phase2" }} });
    const b = try s.proc("b", .{ .env = &.{.{ "CWAL_PAUSE", "open-sqlite" }}, .wait_ready = false });
    s.note("b paused in open: {}", .{b.reached("open-sqlite")});
    _ = a.begin(1, 0, 3, null);
    _ = a.put(0, 0);
    _ = a.put(1, 0);
    s.note("t1 commit: {?s}", .{a.commit(3000)});
    a.kill();
    b.go("open-sqlite");
    const first = b.reply(30_000);
    s.note("b: {?s}", .{first});
    if (!eq(first, "ready")) s.violation("REC b could not open: {?s}", .{first});
}

/// C11: t1 w[0] dies at its WAL sync, so m0 holds its unpublished frames
/// and its commit entry stays active. Reader b opens while h still holds
/// the set, then pauses before SQLite opens; h dies. b is now alone:
/// SQLite empties every -shm and asks for the write lock to rebuild the
/// wal-index. The dead commit's death check runs before that rebuild with
/// no wal-index mapped; it must let the rebuild go on, so b opens and
/// reads.
fn c11DeadCommitUnmapped(s: *Scenario) !void {
    const h = try s.proc("h", .{ .role = .reader });
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", "sync-m0" }} });
    _ = a.begin(1, 0, 1, null);
    _ = a.put(0, 0);
    s.note("t1 commit: {?s}", .{a.commit(3000)});
    a.kill();
    const b = try s.proc("b", .{ .role = .reader, .env = &.{.{ "CWAL_PAUSE", "open-sqlite" }}, .wait_ready = false });
    s.note("b paused in open: {}", .{b.reached("open-sqlite")});
    h.kill();
    b.go("open-sqlite");
    const first = b.reply(30_000);
    s.note("b: {?s}", .{first});
    if (!eq(first, "ready")) return s.violation("REC b could not open: {?s}", .{first});
    const view = b.read();
    s.note("b read: {?s}", .{view});
    if (!isOk(view)) s.violation("REC b could not read: {?s}", .{view});
}

/// SQLite maps a -shm in parts of this size.
const shm_region = 32768;

/// The first `len` bytes of member `m`'s -shm, mapped as SQLite maps it:
/// Windows refuses a plain read or write of a byte another process locks.
const Shm = struct {
    map: os.Mapping,
    len: usize,

    fn open(s: *Scenario, m: usize, len: usize) !Shm {
        var buf: [300]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&buf, "{s}/m{d}.db-shm", .{ s.dir, m }, 0);
        const fd = os.open(path, .{ .access = .read_write }) catch return error.OpenFailed;
        defer os.close(fd);
        if ((os.fileSize(fd) orelse 0) < len) return error.ReadFailed;
        return .{ .map = os.mapShared(fd, len) orelse return error.OpenFailed, .len = len };
    }

    fn close(shm: Shm) void {
        os.unmap(shm.map, shm.len);
    }

    fn bytes(shm: Shm) []volatile u8 {
        return @as([*]volatile u8, @ptrCast(shm.map))[0..shm.len];
    }

    fn read(s: *Scenario, m: usize, comptime len: usize) ![len]u8 {
        const shm: Shm = try .open(s, m, len);
        defer shm.close();
        var out: [len]u8 = undefined;
        @memcpy(&out, shm.bytes());
        return out;
    }
};

fn shmHeader(s: *Scenario, m: usize, out: *[96]u8) !void {
    out.* = try Shm.read(s, m, 96);
}

fn zeroHeader(s: *Scenario, m: usize) !void {
    const shm: Shm = try .open(s, m, 96);
    defer shm.close();
    @memset(shm.bytes(), 0);
}

/// N3: declared r={m1} w={m0}: begin, read m1, write m0, commit.
fn n3Declared(s: *Scenario, d: *Proc, tid: u64) bool {
    const b = isOk(d.begin(tid, 2, 1, 'd'));
    const g = isOk(d.get(1, 0));
    _ = d.put(0, 0);
    const cm = d.commit(15_000);
    s.note("D begin={} get m1={} commit={?s}", .{ b, g, cm });
    return b and g and isOk(cm);
}

/// N3a1: every handle with the members' -shm open is gone; a new handle's
/// declared transaction reads m1 (SQLite rebuilds the wal-index at open).
fn n3a1(s: *Scenario) !void {
    const a = try s.proc("a", .{});
    _ = a.begin(1, 0, 2, 'o');
    _ = a.put(1, 0);
    s.note("A commit: {?s}", .{a.commit(15_000)});
    a.kill();
    const d = try s.proc("d", .{});
    if (!n3Declared(s, d, 2)) s.violation("N3 declared transaction refused", .{});
}

/// N3a2: m1's wal-index header is uninitialised (zeroed) under a live, idle
/// handle: a declared transaction, an occ one and a reader read m1.
fn n3a2(s: *Scenario) !void {
    const a = try s.proc("a", .{});
    _ = a.begin(1, 0, 2, 'o');
    _ = a.put(1, 0);
    s.note("A commit: {?s}", .{a.commit(15_000)});
    a.kill();
    const d = try s.proc("d", .{});
    const r = try s.proc("r", .{ .role = .reader });
    try zeroHeader(s, 1);
    const ok = n3Declared(s, d, 2);
    try zeroHeader(s, 1);
    const b = isOk(d.begin(3, 0, 2, 'o'));
    const g = isOk(d.get(1, 0));
    _ = d.put(1, 0);
    const cm = isOk(d.commit(15_000));
    try zeroHeader(s, 1);
    const rv = r.read();
    s.note("O begin={} get={} commit={} reader: {?s}", .{ b, g, cm, rv });
    if (!ok) s.violation("N3 declared transaction refused", .{});
    if (!(b and g and cm and isOk(rv))) s.violation("N3 occ transaction or reader refused", .{});
}

/// N3b: a writer (strategy `killed`) dies between the two wal-index header
/// copies of its solo commit on m1; a declared transaction reads m1.
fn n3b(s: *Scenario, killed: u8) !void {
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", "hdr-m1" }} });
    const d = try s.proc("d", .{});
    _ = a.begin(1, 0, 2, killed);
    _ = a.put(1, 0);
    s.note("A commit: {?s}", .{a.commit(3000)});
    a.kill();
    var h: [96]u8 = undefined;
    try shmHeader(s, 1, &h);
    const torn = !std.mem.eql(u8, h[0..48], h[48..96]);
    s.note("m1 header torn: {}", .{torn});
    if (!torn) s.violation("HARNESS m1's header is not torn", .{});
    if (!n3Declared(s, d, 2)) s.violation("N3 declared transaction refused", .{});
}

fn n3bOcc(s: *Scenario) !void {
    return n3b(s, 'o');
}

fn n3bDeclared(s: *Scenario) !void {
    return n3b(s, 'd');
}

/// N3c (#565): an optimistic transaction B reads m1, then writer A's commit
/// on m1 stops between its two wal-index header copies, holding R[m1] EX,
/// and B writes m1. The header looks torn, but only a dead writer's is.
/// `resumes`: A goes on after 100 ms; B's write waits for it and is refused
/// as `Conflict` (m1 changed since B read it). `stays`: A stays stopped
/// past B's busy timeout; B's write is refused as `Busy`. `dies`: A is
/// killed there; B's write must not wait for the busy timeout. A plain
/// SQLite error is never right: callers retry only `Busy` and `Conflict`.
fn tornLive(comptime case: enum { resumes, stays, dies }) fn (*Scenario) anyerror!void {
    return struct {
        fn run(s: *Scenario) anyerror!void {
            const a = try s.proc("a", .{ .env = &.{.{ if (case == .dies) "CWAL_KILL" else "CWAL_PAUSE", "hdr-m1" }} });
            const b = try s.proc("b", .{ .wait_ms = switch (case) {
                .resumes => 5000,
                .stays => 200,
                .dies => 10_000,
            } });
            _ = b.begin(2, 2, 2, 'o');
            const g = View.of(b.get(1, 0));
            _ = a.begin(1, 0, 2, 'o');
            _ = a.put(1, 0);
            a.commitAsync();
            if (case == .dies) {
                s.note("A commit: {?s}", .{a.commitDone(15_000)});
                a.kill();
            } else if (!a.reached("hdr-m1")) {
                return s.violation("HARNESS A did not stop between its header copies", .{});
            }
            const start = now();
            b.send("put 1 0", .{});
            if (case == .resumes) {
                sleepMs(100);
                a.go("hdr-m1");
            }
            const got = b.reply(15_000);
            const ms = (now() - start) / std.time.ns_per_ms;
            const reply = View.of(got);
            const res: ?[]const u8 = if (got != null) reply.slice() else null;
            b.active = false;
            _ = b.call("rollback", .{});
            if (case == .stays) a.go("hdr-m1");
            if (case != .dies) s.note("A commit: {?s}", .{a.commitDone(15_000)});
            s.note("B get m1 {s}; put m1 after {d} ms: {?s}", .{ g.slice(), ms, res });
            switch (case) {
                .resumes => if (!eq(res, "err Conflict")) s.violation("N3c B's write during A's header copies: {?s}, want Conflict", .{res}),
                .stays => if (!eq(res, "err Busy")) s.violation("N3c B's write past its busy timeout: {?s}, want Busy", .{res}),
                .dies => {
                    if (!(isOk(res) or eq(res, "err Conflict") or eq(res, "err Busy"))) s.violation("N3c B's write after A died: {?s}", .{res});
                    if (ms > 5000) s.violation("N3c B's write waited {d} ms for a dead writer", .{ms});
                },
            }
        }
    }.run;
}

// ---------------------------------------------------------------------------
// H: reads of a member whose wal-index was rebuilt past a torn commit (#416)
// ---------------------------------------------------------------------------

/// The last view every member had before the torn commit, as `read` replies.
const View = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    fn of(res: ?[]const u8) View {
        var v: View = .{};
        const text = res orelse return v;
        v.len = @min(text.len, v.buf.len);
        @memcpy(v.buf[0..v.len], text[0..v.len]);
        return v;
    }

    fn slice(v: *const View) []const u8 {
        return v.buf[0..v.len];
    }
};

/// A reader or writer handle's `read` must see exactly `want`.
fn expectView(s: *Scenario, p: *Proc, comptime when: []const u8, want: *const View) void {
    const got = p.read();
    s.note("{s} reads " ++ when ++ ": {?s}", .{ p.label, got });
    if (!eq(got, want.slice())) s.violation("HEAL {s} " ++ when ++ ": {?s}, want {s}", .{ p.label, got, want.slice() });
}

fn expectBusy(s: *Scenario, p: *Proc, comptime when: []const u8) void {
    const got = p.read();
    s.note("{s} reads " ++ when ++ ": {?s}", .{ p.label, got });
    if (!eq(got, "err Busy")) s.violation("HEAL {s} " ++ when ++ ": {?s}, want Busy", .{ p.label, got });
}

fn expectForget(s: *Scenario, p: *Proc, comptime when: []const u8) void {
    const got = p.call("forget", .{});
    s.note("{s} forgets " ++ when ++ ": {?s}", .{ p.label, got });
    if (!eq(got, "ok false")) s.violation("HEAL {s} forget " ++ when ++ ": {?s}", .{ p.label, got });
}

/// m1's wal-index: mxFrame of its first header copy, nBackfill and
/// nBackfillAttempted.
const WalIndex = struct {
    mx: u32,
    backfill: u32,
    attempted: u32,

    fn of(s: *Scenario, comptime when: []const u8) !WalIndex {
        const h = try Shm.read(s, 1, 132);
        const native = @import("builtin").cpu.arch.endian();
        const w: WalIndex = .{
            .mx = std.mem.readInt(u32, h[16..20], native),
            .backfill = std.mem.readInt(u32, h[96..100], native),
            .attempted = std.mem.readInt(u32, h[128..132], native),
        };
        s.note("m1 " ++ when ++ ": mxFrame={d} nBackfill={d} nBackfillAttempted={d}", .{ w.mx, w.backfill, w.attempted });
        return w;
    }
};

/// A handle that leaves a rebuilt nBackfillAttempted as it is, as every
/// build before the fix did.
const unhealed: []const [2][]const u8 = &.{.{ "CWAL_MUTATE", "no-attempted-heal,rebuild-forgets" }};

/// t1, declared on `w`, dies between m1's two header copies. Before it, if
/// `earlier`, m1's WAL holds a commit of its own; otherwise it is empty.
/// Returns what every read must see until the fence is recovered.
fn tearHeader(s: *Scenario, d: *Proc, earlier: bool, w: u32) !View {
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", "hdr-m1" }} });
    if (earlier) {
        _ = d.begin(20, 0, 2, 'd');
        _ = d.put(1, 0);
        s.note("t20 commit: {?s}", .{d.commit(15_000)});
    }
    const before = View.of(d.read());
    _ = a.begin(1, 0, w, 'd');
    for (0..s.members) |m| if (w & (@as(u32, 1) << @intCast(m)) != 0) {
        _ = a.put(m, 0);
    };
    s.note("t1 commit: {?s}", .{a.commit(3000)});
    a.kill();
    var h: [96]u8 = undefined;
    try shmHeader(s, 1, &h);
    if (std.mem.eql(u8, h[0..48], h[48..96])) s.violation("HARNESS m1's header is not torn", .{});
    return before;
}

/// H1: after the torn commit, reads and a forget work on every handle, with
/// no write to recover the fence. `reader_first`: a read-only handle runs
/// SQLite's rebuild, with only read-only handles reading until then.
fn healCase(comptime earlier: bool, comptime reader_first: bool) fn (*Scenario) anyerror!void {
    return struct {
        fn run(s: *Scenario) anyerror!void {
            const d = try s.proc("d", .{ .wait_ms = 1000 });
            const r = try s.proc("r", .{ .role = .reader, .wait_ms = 1000 });
            const q = try s.proc("q", .{ .role = .reader, .wait_ms = 1000 });
            const before = try tearHeader(s, d, earlier, 7);
            if (reader_first) {
                expectView(s, r, "first", &before);
                expectView(s, q, "second", &before);
                expectView(s, d, "after the readers", &before);
                expectForget(s, d, "after the readers");
            } else {
                expectForget(s, d, "first");
                expectView(s, d, "after its forget", &before);
                expectView(s, r, "after the writer", &before);
            }
            const w = try WalIndex.of(s, "healed");
            if (w.attempted >= w.mx) s.violation("HEAL nBackfillAttempted={d} still covers the torn commit", .{w.attempted});
            // The checkpoint recovers the fence, then runs.
            const ck = d.call("ckpt 1", .{});
            s.note("d checkpoints m1: {?s}", .{ck});
            if (!eq(ck, "ok ran")) s.violation("HEAL checkpoint after the heal: {?s}", .{ck});
            expectView(s, r, "after the checkpoint", &before);
            _ = d.begin(2, 0, 7, 'd');
            for (0..3) |m| _ = d.put(m, 0);
            const cm = d.commit(15_000);
            s.note("t2 commit: {?s}", .{cm});
            if (!isOk(cm)) s.violation("HEAL t2 commit: {?s}", .{cm});
            const after = View.of(q.read());
            s.note("q reads after t2: {s}", .{after.slice()});
            if (!isOk(after.slice()) or std.mem.eql(u8, after.slice(), before.slice())) s.violation("HEAL q after t2: {s}", .{after.slice()});
            expectView(s, d, "after t2", &after);
        }
    }.run;
}

/// H2: a single-member commit, which the death check finishes instead of
/// fencing: the first read finds it published.
fn healSolo(s: *Scenario) !void {
    const d = try s.proc("d", .{ .wait_ms = 1000 });
    const r = try s.proc("r", .{ .role = .reader, .wait_ms = 1000 });
    const before = try tearHeader(s, d, true, 2);
    const first = View.of(r.read());
    s.note("r reads first: {s}", .{first.slice()});
    if (!isOk(first.slice()) or std.mem.eql(u8, first.slice(), before.slice())) s.violation("HEAL r first: {s}", .{first.slice()});
    expectView(s, d, "after the reader", &first);
    expectForget(s, d, "after the reader");
}

/// H3: the handle that rebuilt the wal-index leaves its value: it dies just
/// before it lowers it (`dies`), or it is a build that never did. Later
/// handles, a read-only one first, lower it.
fn healLeft(comptime dies: bool) fn (*Scenario) anyerror!void {
    return struct {
        fn run(s: *Scenario) anyerror!void {
            const d = try s.proc("d", .{ .wait_ms = 1000 });
            const r = try s.proc("r", .{ .role = .reader, .wait_ms = 300, .env = if (dies) &.{ .{ "CWAL_KILL", "attempted-m1" }, .{ "CWAL_MUTATE", "rebuild-forgets" } } else unhealed });
            const q = try s.proc("q", .{ .role = .reader, .wait_ms = 1000 });
            const before = try tearHeader(s, d, true, 7);
            if (dies) {
                const got = r.read();
                s.note("r reads and dies: {?s}", .{got});
                if (got != null) s.violation("HEAL r did not reach attempted-m1: {?s}", .{got});
                r.kill();
            } else expectBusy(s, r, "without the fix");
            const w = try WalIndex.of(s, "left by r");
            if (w.attempted != w.mx or w.backfill != 0) s.violation("HARNESS r did not leave a rebuilt value", .{});
            expectView(s, q, "after r", &before);
            expectView(s, d, "after q", &before);
            expectForget(s, d, "after q");
        }
    }.run;
}

/// H4: reads while another handle recovers the fence, paused before it puts
/// m1's header back and again with m0 and m1 put back, and one read
/// transaction (q's) open from before the recovery until after the next
/// commit: each sees the old cut on every member until that commit, and
/// then the new one on every member. A read that starts at the first pause
/// waits until m1's header is back: recovery holds SQLite's checkpoint
/// lock, which a read past its cut takes.
fn healAcrossRecovery(s: *Scenario) !void {
    const d = try s.proc("d", .{ .wait_ms = 10_000 });
    const r = try s.proc("r", .{ .role = .reader, .wait_ms = 10_000 });
    const q = try s.proc("q", .{ .role = .reader, .wait_ms = 1000 });
    const w = try s.proc("w", .{ .env = &.{.{ "CWAL_PAUSE", "fence-publish-m1,fence-member-m1" }} });
    const before = try tearHeader(s, d, true, 7);
    expectView(s, r, "before the recovery", &before);
    const held = q.begin(30, 0, 0, null);
    const m0_before = View.of(q.get(0, 0));
    s.note("q begin: {?s}, get m0: {s}", .{ held, m0_before.slice() });
    if (!isOk(held) or !isOk(m0_before.slice())) s.violation("HEAL q could not begin", .{});
    w.beginAsync(2, 0, 7, 'd');
    inline for (.{ "fence-publish-m1", "fence-member-m1" }) |point| {
        if (!w.reached(point)) s.violation("HARNESS w did not reach " ++ point, .{});
        if (comptime std.mem.eql(u8, point, "fence-publish-m1")) {
            r.readAsync();
            d.readAsync();
            if (!r.beginWaits() or !d.beginWaits()) s.violation("HEAL a read did not wait at " ++ point, .{});
            w.go(point);
            for ([_]*Proc{ r, d }) |p| {
                const got = p.readDone();
                s.note("{s} read across " ++ point ++ ": {?s}", .{ p.label, got });
                if (!eq(got, before.slice())) s.violation("HEAL {s} across " ++ point ++ ": {?s}", .{ p.label, got });
            }
            continue;
        }
        expectView(s, r, "at " ++ point, &before);
        expectView(s, d, "at " ++ point, &before);
        w.go(point);
    }
    s.note("w begin: {?s}", .{w.beginDone(15_000)});
    expectView(s, r, "after the recovery", &before);
    for (0..3) |m| _ = w.put(m, 0);
    const cm = w.commit(15_000);
    s.note("t2 commit: {?s}", .{cm});
    if (!isOk(cm)) s.violation("HEAL t2 commit: {?s}", .{cm});
    const after = View.of(r.read());
    s.note("r reads after t2: {s}", .{after.slice()});
    if (!isOk(after.slice()) or std.mem.eql(u8, after.slice(), before.slice())) s.violation("HEAL r after t2: {s}", .{after.slice()});
    expectView(s, d, "after t2", &after);
    // q's transaction is still at the old cut on every member.
    const want = [_]u64{ 0, 20, 0 };
    for (want, 0..) |t, m| {
        var buf: [32]u8 = undefined;
        const got = q.get(m, 0);
        s.note("q get m{d} after t2: {?s}", .{ m, got });
        if (!eq(got, std.fmt.bufPrint(&buf, "ok {d}", .{t}) catch unreachable)) s.violation("HEAL q's old cut on m{d}: {?s}", .{ m, got });
    }
    q.abort();
    expectView(s, q, "after its transaction", &after);
}

/// H8 (#554): r takes its cut while t1's window is open, then t1's writer
/// dies between m1's two header copies before r opens its snapshots. m1's
/// header is past the cut, so the open takes SQLite's checkpoint lock, and
/// SQLite's wal-index recovery inside that open needs the same byte
/// exclusively: it cannot run there. The read must not wait out SQLite's
/// retries (about 10 s, then SQLITE_PROTOCOL) for it, nor its own busy
/// handler's (r's busy timeout, 1 s): the open ends at once and the
/// rebuild runs outside it. Mutation open-rebuilds-inside keeps the
/// rebuild inside the open.
fn tornAtOpen(s: *Scenario) !void {
    const d = try s.proc("d", .{ .wait_ms = 1000 });
    const r = try s.proc("r", .{ .role = .reader, .wait_ms = 1000, .env = &.{.{ "CWAL_PAUSE", "snap" }} });
    const a = try s.proc("a", .{ .env = &.{ .{ "CWAL_PAUSE", "write-m1" }, .{ "CWAL_KILL", "hdr-m1" } } });
    _ = d.begin(20, 0, 2, 'd');
    _ = d.put(1, 0);
    s.note("t20 commit: {?s}", .{d.commit(15_000)});
    const before = View.of(d.read());
    _ = a.begin(1, 0, 3, 'd');
    _ = a.put(0, 0);
    _ = a.put(1, 0);
    a.commitAsync();
    if (!a.reached("write-m1")) s.violation("HARNESS t1 did not reach write-m1", .{});
    r.beginAsync(50, 0, 0, null);
    if (!r.reached("snap")) s.violation("HARNESS r did not reach snap", .{});
    a.go("write-m1");
    s.note("t1 commit: {?s}", .{a.commitDone(3000)});
    a.kill();
    var h: [96]u8 = undefined;
    try shmHeader(s, 1, &h);
    if (std.mem.eql(u8, h[0..48], h[48..96])) s.violation("HARNESS m1's header is not torn", .{});
    const t0 = now();
    r.go("snap");
    const res = r.beginDone(15_000);
    const ms = (now() - t0) / std.time.ns_per_ms;
    s.note("r begin after {d} ms: {?s}", .{ ms, res });
    if (!isOk(res)) s.violation("TORN r begin: {?s}", .{res});
    if (ms > 500) s.violation("TORN r's snapshot open waited {d} ms for the wal-index", .{ms});
    r.abort();
    expectView(s, r, "after its begin", &before);
    expectView(s, d, "after the reader", &before);
}

/// H7: recovery waits for a connection outside the protocol that reads the
/// dead commit. It must not hold SQLite's checkpoint lock meanwhile: a read
/// of the set needs it, and succeeds.
fn readDuringWait(s: *Scenario) !void {
    const d = try s.proc("d", .{ .wait_ms = 1500 });
    const q = try s.proc("q", .{ .role = .reader, .wait_ms = 300 });
    const before = try deadCommit(s, d, .intact);
    // No process starts and no file of m1 is opened here until it closes.
    var buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}/m1.db", .{s.dir}, 0);
    var db: ?*c.sqlite3 = null;
    {
        defer _ = c.sqlite3_close(db);
        if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE, null) != c.SQLITE_OK or
            c.sqlite3_exec(db, "begin; select count(*) from kv", null, null, null) != c.SQLITE_OK) return error.Sqlite;
        d.beginAsync(9, 2, 1, 'd');
        if (!d.beginWaits()) s.violation("HARNESS d did not wait for the outside reader", .{});
        expectView(s, q, "while recovery waits", &before);
        const res = d.beginDone(15_000);
        s.note("d begin: {?s}", .{res});
        d.abort();
        if (!eq(res, "err Busy")) s.violation("HEAL d recovered under a reader: {?s}", .{res});
        if (c.sqlite3_exec(db, "rollback", null, null, null) != c.SQLITE_OK) return error.Sqlite;
    }
    try expectRecovery(s, d, .recovers, &before, null);
}

/// F6 (#305): recovery has looked for readers past the saved end and found
/// none, and has not put m1's header back yet: a connection outside the
/// protocol starts to read the dead commit. Recovery must not cut the WAL
/// under it.
fn lateReader(s: *Scenario) !void {
    const d = try s.proc("d", .{ .wait_ms = 1000 });
    const w = try s.proc("w", .{ .wait_ms = 1500, .env = &.{.{ "CWAL_PAUSE", "fence-publish-m1" }} });
    const before = try deadCommit(s, d, .intact);
    const size = walSize(s, 1);
    var buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}/m1.db", .{s.dir}, 0);
    var db: ?*c.sqlite3 = null;
    {
        defer _ = c.sqlite3_close(db);
        w.beginAsync(9, 2, 1, 'd');
        if (!w.reached("fence-publish-m1")) s.violation("HARNESS w did not reach the header", .{});
        if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE, null) != c.SQLITE_OK or
            c.sqlite3_exec(db, "begin; select count(*) from sqlite_schema", null, null, null) != c.SQLITE_OK) return error.Sqlite;
        w.go("fence-publish-m1");
        const res = w.beginDone(15_000);
        s.note("w begin: {?s}, m1's WAL: {d} -> {d} bytes", .{ res, size, walSize(s, 1) });
        w.abort();
        if (!eq(res, "err Busy")) s.violation("LATE w recovered under a reader: {?s}", .{res});
        if (walSize(s, 1) != size) s.violation("LATE m1's WAL was cut under a reader", .{});
        const rc = c.sqlite3_exec(db, "select count(*) from kv; rollback", null, null, null);
        s.note("the reader's next read: {d}", .{rc});
        if (rc != c.SQLITE_OK) s.violation("LATE the reader's next read: {d}", .{rc});
    }
    try expectRecovery(s, d, .recovers, &before, null);
}

/// H9: the recovery cuts a dead commit's frames from the WALs, unlike those
/// of a prepare (#555): they end in a valid commit. If not, m0's part of the
/// commit comes back after a crash of every process (`Scenario.finish`), since
/// a later commit over the other two members makes the dead one look whole.
fn deadCommitCut(s: *Scenario) !void {
    const d = try s.proc("d", .{ .wait_ms = 1000 });
    const before = try tearHeader(s, d, true, 7);
    _ = d.begin(2, 0, 6, 'd');
    _ = d.put(1, 0);
    _ = d.put(2, 0);
    const cm = d.commit(15_000);
    s.note("t2 commit: {?s}", .{cm});
    if (!isOk(cm)) s.violation("HARNESS t2 commit: {?s}", .{cm});
    s.note("before: {s}, after: {?s}", .{ before.slice(), d.read() });
}

/// H5: fence recovery lowers the value too. The commits after it reuse the
/// torn commit's frame numbers, so a cut inside the next commit's window on
/// m1 would be refused while that window is open. With `leftovers`, frames of an
/// aborted prepare follow the torn commit's (#555).
fn healRollback(comptime leftovers: bool) fn (*Scenario) anyerror!void {
    return struct {
        fn run(s: *Scenario) anyerror!void {
            const d = try s.proc("d", .{ .wait_ms = 1000 });
            const r = try s.proc("r", .{ .role = .reader, .wait_ms = 300, .env = unhealed });
            const q = try s.proc("q", .{ .role = .reader, .wait_ms = 1000 });
            const w = try s.proc("w", .{ .env = &.{.{ "CWAL_PAUSE", "phase2" }} });
            if (leftovers) {
                const res = d.call("aborted", .{});
                if (!isOk(res)) s.violation("HARNESS no aborted prepare: {?s}", .{res});
            }
            const before = try tearHeader(s, d, true, 7);
            expectBusy(s, r, "without the fix");
            // The recovery, by a begin.
            const b = d.begin(2, 0, 2, 'd');
            s.note("d begin: {?s}", .{b});
            if (!isOk(b)) s.violation("HEAL d could not recover: {?s}", .{b});
            d.abort();
            const left = try WalIndex.of(s, "recovered");
            if (left.attempted > left.mx) s.violation("HEAL recovery left nBackfillAttempted={d} past mxFrame={d}", .{ left.attempted, left.mx });
            _ = w.begin(3, 0, 3, 'd');
            _ = w.put(0, 0);
            _ = w.put(1, 0);
            w.commitAsync();
            if (!w.reached("phase2")) s.violation("HARNESS w did not reach phase2", .{});
            expectView(s, q, "in w's window", &before);
            w.go("phase2");
            s.note("t3 commit: {?s}", .{w.commitDone(15_000)});
        }
    }.run;
}

/// H6: a connection outside the protocol checkpointed the torn commit into
/// m1's database file after the rebuild. Its value must stay, finished
/// (nBackfill advanced) or killed before that (nBackfill put back to 0
/// here): a read at the saved header would find the torn commit's pages in
/// the database file. With the file as it was, the next read succeeds.
fn healOutsideCheckpoint(s: *Scenario) !void {
    const d = try s.proc("d", .{ .wait_ms = 300 });
    const r = try s.proc("r", .{ .role = .reader, .wait_ms = 300, .env = unhealed });
    const q = try s.proc("q", .{ .role = .reader, .wait_ms = 300 });
    const before = try tearHeader(s, d, false, 7);
    expectBusy(s, r, "without the fix");
    const rebuilt = try WalIndex.of(s, "rebuilt");
    var buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}/m1.db", .{s.dir}, 0);
    const file = os.open(path.ptr, .{ .access = .read_write }) catch -1;
    if (file < 0) return error.OpenFailed;
    defer os.close(file);
    const image = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(image);
    const size = os.pread(file, image.ptr, image.len, 0);
    if (size <= 0 or size == image.len) return error.ReadFailed;
    {
        var db: ?*c.sqlite3 = null;
        defer _ = c.sqlite3_close(db);
        if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE, null) != c.SQLITE_OK) return error.Sqlite;
        // SQLite checkpoints only a database it has read.
        if (c.sqlite3_exec(db, "select count(*) from kv", null, null, null) != c.SQLITE_OK) return error.Sqlite;
        var frames: c_int = -1;
        var copied: c_int = -1;
        const rc = c.sqlite3_wal_checkpoint_v2(db, "main", c.SQLITE_CHECKPOINT_PASSIVE, &frames, &copied);
        s.note("outside checkpoint: rc={d} {d}/{d}", .{ rc, copied, frames });
    }
    const done = try WalIndex.of(s, "checkpointed from outside");
    if (done.backfill != rebuilt.mx) s.violation("HARNESS the outside checkpoint did not finish", .{});
    expectBusy(s, q, "after the finished checkpoint");
    expectBusy(s, d, "after the finished checkpoint");
    {
        const shm: Shm = try .open(s, 1, 100);
        defer shm.close();
        @memset(shm.bytes()[96..100], 0);
    }
    expectBusy(s, q, "after the killed checkpoint");
    expectBusy(s, d, "after the killed checkpoint");
    if (os.pwrite(file, image.ptr, @intCast(size), 0) != size) return error.WriteFailed;
    os.truncate(file, @intCast(size)) catch return error.WriteFailed;
    expectView(s, q, "without the copies", &before);
    expectView(s, d, "without the copies", &before);
}

/// Run a passive checkpoint of m1 from outside until `at` kills it.
fn killCheckpoint(s: *Scenario, at: Outside.At, pages: u64) !void {
    const o = try s.proc("o", .{ .outside = 1 });
    const res = o.call("ckpt {s} {d}", .{ @tagName(at), pages });
    s.note("outside checkpoint, {s} {d}: {?s}", .{ @tagName(at), pages, res });
    if (res != null) s.violation("HARNESS the outside checkpoint was not killed: {s}", .{res.?});
    o.kill();
}

/// Start one that `at` stops, and wait until it has.
fn stopCheckpoint(s: *Scenario, at: Outside.At) !*Proc {
    const o = try s.proc("o", .{ .outside = 1 });
    o.send("ckpt {s} 0", .{@tagName(at)});
    if (!eq(o.reply(15_000), "stopped")) s.violation("HARNESS the outside checkpoint did not stop", .{});
    s.note("outside checkpoint: {s}", .{@tagName(at)});
    return o;
}

const Header = enum { torn, intact, backfilled };

/// What recovery must do.
const Outcome = enum { recovers, refuses };

/// A writer's begin recovers the fence, or refuses and leaves m1's files as
/// they are. `row`: what m1's row 0 holds after a recovery.
fn expectRecovery(s: *Scenario, d: *Proc, want: Outcome, before: *const View, row: ?u64) !void {
    const files = try m1Files(s);
    const res = d.begin(9, 2, 1, 'd');
    s.note("d begin: {?s}", .{res});
    d.abort();
    _ = try WalIndex.of(s, "after d's begin");
    switch (want) {
        .recovers => {
            if (!isOk(res)) s.violation("KILL recovery: {?s}", .{res});
            if (row) |t| {
                _ = d.begin(60, 0, 0, null);
                const got = d.get(1, 0);
                d.abort();
                var buf: [32]u8 = undefined;
                if (!eq(got, std.fmt.bufPrint(&buf, "ok {d}", .{t}) catch unreachable)) s.violation("KILL m1's row: {?s}, want {d}", .{ got, t });
            }
            expectView(s, d, "after the recovery", before);
        },
        .refuses => {
            if (!eq(res, "err Protocol")) s.violation("KILL recovery did not refuse: {?s}", .{res});
            if (try m1Files(s) != files) s.violation("KILL the refusal changed m1's files", .{});
            const got = d.read();
            s.note("d reads after the refusal: {?s}", .{got});
            if (got != null and std.mem.startsWith(u8, got.?, "ok") and !eq(got, before.slice())) s.violation("KILL d reads {s}, want {s}", .{ got.?, before.slice() });
            s.refused = true;
        },
    }
}

/// A hash of m1's database file and WAL.
fn m1Files(s: *Scenario) !u64 {
    var h: std.hash.Wyhash = .init(0);
    inline for (.{ "", "-wal" }) |suffix| {
        var buf: [300]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&buf, "{s}/m1.db" ++ suffix, .{s.dir}, 0);
        const fd = os.open(path.ptr, .{}) catch -1;
        if (fd < 0) return error.OpenFailed;
        defer os.close(fd);
        var block: [4096]u8 = undefined;
        var at: usize = 0;
        while (true) : (at += block.len) {
            const n = os.pread(fd, &block, block.len, at);
            if (n < 0) return error.ReadFailed;
            if (n == 0) break;
            h.update(block[0..@intCast(n)]);
        }
        h.update("|");
    }
    return h.final();
}

/// K1: a commit dies after m1 published (`intact`) or between m1's header
/// copies (`torn`), and a passive checkpoint from outside dies copying it.
/// `backfilled`: m1's earlier frames were checkpointed and a reader kept
/// the WAL from restarting, so pages 2 and 3 have an earlier frame, which
/// recovery goes back to.
fn killedCheckpoint(comptime header: Header, comptime pages: u64) fn (*Scenario) anyerror!void {
    return struct {
        fn run(s: *Scenario) anyerror!void {
            const d = try s.proc("d", .{ .wait_ms = 1000 });
            const before = try deadCommit(s, d, header);
            try killCheckpoint(s, .kill, pages);
            const w = try WalIndex.of(s, "after the checkpoint died");
            if (w.attempted != w.mx or w.backfill == w.mx) s.violation("HARNESS the checkpoint did not die copying", .{});
            try expectRecovery(s, d, if (pages == 0 or (header == .backfilled and pages < 3)) .recovers else .refuses, &before, if (header == .backfilled) 20 else 0);
        }
    }.run;
}

fn deadCommit(s: *Scenario, d: *Proc, header: Header) !View {
    const r = try s.proc("r", .{ .role = .reader, .wait_ms = 1000 });
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", if (header == .torn) "hdr-m1" else "write-m2" }} });
    if (header == .backfilled) {
        _ = d.begin(20, 0, 2, 'd');
        _ = d.put(1, 0);
        s.note("t20 commit: {?s}", .{d.commit(15_000)});
        s.note("r begin: {?s}, get m1: {?s}", .{ r.begin(50, 0, 0, null), r.get(1, 0) });
        s.note("m1 checkpoint: {?s}", .{d.call("ckpt 1", .{})});
    }
    const before = View.of(d.read());
    _ = a.begin(1, 0, 7, 'd');
    for (0..3) |m| _ = a.put(m, 0);
    s.note("t1 commit: {?s}", .{a.commit(3000)});
    a.kill();
    r.abort();
    expectView(s, r, "after the commit died", &before);
    _ = try WalIndex.of(s, "after the commit died");
    return before;
}

/// K6: as K1 with a torn header, and then the wal-index is made anew, as
/// SQLite makes it when no process has it open (all zeros; here under the
/// handles, which never happens to a member that one has open). The rebuild
/// then finds nBackfillAttempted 0 although pages were copied.
fn remadeIndex(s: *Scenario) !void {
    const d = try s.proc("d", .{ .wait_ms = 1000 });
    const r = try s.proc("r", .{ .role = .reader, .wait_ms = 300 });
    const before = try deadCommit(s, d, .torn);
    try killCheckpoint(s, .kill, 1);
    {
        const shm: Shm = try .open(s, 1, shm_region);
        defer shm.close();
        @memset(shm.bytes(), 0);
    }
    const got = r.read();
    s.note("r reads: {?s}", .{got});
    if (!eq(got, "err Busy")) s.violation("KILL r reads {?s}, want Busy", .{got});
    _ = try WalIndex.of(s, "rebuilt from zeros");
    try expectRecovery(s, d, .refuses, &before, null);
}

/// How far a rebuild of an index made anew got before it died (K9), and
/// what happened to the index since.
const Unfinished = enum {
    /// The second header copy is written, the first is still zeros.
    one_copy,
    /// Both are; nBackfillAttempted and the read marks are still 0.
    header,
    /// Then another checkpoint from outside set the read marks, and died
    /// before it set nBackfillAttempted.
    marked,
    /// Or a reader at the cut held it back, and it set nBackfillAttempted
    /// to the saved end.
    limited,
};

/// K9: make m1's wal-index anew as in K6, but with a rebuild that died
/// before it set nBackfillAttempted. SQLite calls nothing in between, so
/// this writes the state over a finished rebuild. `end`: the saved end.
fn leaveUnfinished(s: *Scenario, state: Unfinished, end: u32) !void {
    const shm: Shm = try .open(s, 1, shm_region);
    defer shm.close();
    @memset(shm.bytes(), 0);
    const o = try s.proc("o", .{ .role = .reader, .wait_ms = 300, .env = unhealed });
    s.note("o reads: {?s}", .{o.read()});
    o.kill();
    var head: [136]u8 = undefined;
    @memcpy(&head, shm.bytes()[0..head.len]);
    const native = @import("builtin").cpu.arch.endian();
    if (!std.mem.eql(u8, head[0..48], head[48..96]) or std.mem.readInt(u32, head[8..12], native) != 0) s.violation("HARNESS not a rebuilt header", .{});
    @memset(head[96..120], 0);
    @memset(head[128..136], 0);
    if (state == .one_copy) @memset(head[0..48], 0);
    if (state == .marked or state == .limited) {
        head[104..108].* = head[16..20].*;
        @memset(head[108..120], 0xff);
    }
    if (state == .limited) {
        std.mem.writeInt(u32, head[104..108], end, native);
        std.mem.writeInt(u32, head[96..100], end, native);
        std.mem.writeInt(u32, head[128..132], end, native);
    }
    @memcpy(shm.bytes()[0..head.len], &head);
    s.note("a rebuild died: {s}", .{@tagName(state)});
}

/// K9: the value says that nothing was copied although `pages` were.
fn unfinishedRebuild(comptime state: Unfinished, comptime pages: u64) fn (*Scenario) anyerror!void {
    return struct {
        fn run(s: *Scenario) anyerror!void {
            const d = try s.proc("d", .{ .wait_ms = 500 });
            const q = try s.proc("q", .{ .role = .reader, .wait_ms = 300 });
            const before = try deadCommit(s, d, if (state == .limited) .backfilled else .intact);
            const end = if (state == .limited) (try WalIndex.of(s, "before the checkpoint")).attempted else 0;
            if ((state == .limited) != (end != 0)) s.violation("HARNESS saved end {d}", .{end});
            if (pages != 0) try killCheckpoint(s, .kill, pages);
            try leaveUnfinished(s, state, end);
            const want: Outcome = if (pages == 0) .recovers else .refuses;
            // Not with one copy: a read would rebuild, and finish.
            if (state != .one_copy) {
                if (want == .refuses) expectBusy(s, q, "over the unfinished rebuild") else {
                    expectView(s, q, "over the unfinished rebuild", &before);
                    expectView(s, q, "again", &before);
                }
            }
            try expectRecovery(s, d, want, &before, if (state == .limited) 20 else 0);
        }
    }.run;
}

/// After SQLite alone changed m1: main has another time too, as in a set that
/// was restored whole, or the open refuses m1 (#631).
fn touchMain(s: *Scenario) !void {
    var buf: [300]u8 = undefined;
    const io = std.testing.io;
    const file = try std.Io.Dir.cwd().openFile(io, try std.fmt.bufPrint(&buf, "{s}/m0.db", .{s.dir}), .{ .mode = .read_write });
    defer file.close(io);
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 * std.time.ns_per_s } } });
}

/// K7: pages of 8 KiB, and the checkpoint dies within the first one it
/// writes: a kernel ends a killed process's write between two pages of its
/// cache. Half the page is the dead commit's, and no earlier frame has it.
/// With `closed`, every handle dies too and the next open recovers. With
/// `unfinished`, that happens after a rebuild died (K9).
fn halfPage(comptime then: enum { open, closed, unfinished }) fn (*Scenario) anyerror!void {
    return struct {
        fn run(s: *Scenario) anyerror!void {
            {
                var buf: [300]u8 = undefined;
                const path = try std.fmt.bufPrintSentinel(&buf, "{s}/m1.db", .{s.dir}, 0);
                var db: ?*c.sqlite3 = null;
                defer _ = c.sqlite3_close(db);
                if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE, null) != c.SQLITE_OK or
                    c.sqlite3_exec(db, "pragma journal_mode=delete; pragma page_size=8192; vacuum; pragma journal_mode=wal", null, null, null) != c.SQLITE_OK) return error.Sqlite;
            }
            try touchMain(s);
            const d = try s.proc("d", .{ .wait_ms = 500 });
            const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", "write-m2" }} });
            const before = View.of(d.read());
            _ = a.begin(1, 0, 7, 'd');
            _ = a.put(0, 0);
            // The log's page alone: its first half has a new row count and
            // a pointer to the row, its second half the row.
            s.note("t1 on m1: {?s}", .{a.call("sql insert into m1.log(t) values (1)", .{})});
            _ = a.put(2, 0);
            s.note("t1 commit: {?s}", .{a.commit(3000)});
            a.kill();
            try killCheckpoint(s, .kill_half, 1);
            const w = try WalIndex.of(s, "after the checkpoint died");
            if (w.attempted != w.mx or w.backfill != 0) s.violation("HARNESS the checkpoint did not die copying", .{});
            if (then == .open) return expectRecovery(s, d, .refuses, &before, null);
            if (then == .unfinished) try leaveUnfinished(s, .marked, 0);
            d.kill();
            const n = try s.proc("n", .{ .wait_ms = 500, .wait_ready = false });
            const open = n.reply(15_000);
            s.note("n opens: {?s}", .{open});
            if (eq(open, "ready")) s.violation("KILL the open recovered a half-copied page; m1's log: {?s}", .{n.call("top 1", .{})});
            s.refused = true;
        }
    }.run;
}

/// K8: recovery cannot read the database file to compare it with the dead
/// commit. It has not shown that nothing was copied, so it changes nothing
/// and fails; a later one refuses the set.
fn unreadable(s: *Scenario) !void {
    const d = try s.proc("d", .{ .wait_ms = 500, .env = &.{ .{ "CWAL_FAIL_TAG", "compare-read" }, .{ "CWAL_FAIL_AT", "1" }, .{ "CWAL_FAIL_STICKY", "1" } } });
    const e = try s.proc("e", .{ .wait_ms = 500 });
    const before = try deadCommit(s, d, .intact);
    try killCheckpoint(s, .kill, 1);
    const files = try m1Files(s);
    const res = d.begin(9, 2, 1, 'd');
    s.note("d begin: {?s}", .{res});
    d.abort();
    if (!eq(res, "err Io")) s.violation("KILL recovery without a comparison: {?s}", .{res});
    if (try m1Files(s) != files) s.violation("KILL the failed recovery changed m1's files", .{});
    try expectRecovery(s, e, .refuses, &before, null);
}

/// K2: the outside checkpoint is alive, about to write its first page. A
/// recovery that ran now would truncate the WAL, and the page would still
/// reach the database file: it waits, and then sees the copies.
fn liveCheckpoint(s: *Scenario) !void {
    const d = try s.proc("d", .{ .wait_ms = 300 });
    const before = try deadCommit(s, d, .intact);
    const o = try stopCheckpoint(s, .stop);
    const res = d.begin(9, 2, 1, 'd');
    s.note("d begin during the checkpoint: {?s}", .{res});
    d.abort();
    if (!eq(res, "err Busy")) s.violation("KILL recovery ran beside a checkpoint: {?s}", .{res});
    o.proceed();
    s.note("outside checkpoint: {?s}", .{o.reply(15_000)});
    try expectRecovery(s, d, .refuses, &before, null);
}

/// K2, stopped earlier: the checkpoint has read t1's head and scanned the
/// read marks, and has not recorded how far it will copy. A recovery that
/// ran now would put m1's head back under it. A read that then opens there
/// finds its cut unchanged, yet the checkpoint copies past it, what t9 wrote
/// where t1 was. `snapshot`: the read opens a snapshot, as it does beside
/// t3's window on m0 and m2; otherwise it pins m1 normally. m1 is padded, so
/// the WAL has frames before t1, on other pages.
fn scannedCheckpoint(comptime snapshot: bool) fn (*Scenario) anyerror!void {
    return struct {
        fn run(s: *Scenario) anyerror!void {
            const d = try s.proc("d", .{ .wait_ms = 300 });
            s.note("pad m1: {?s}", .{d.call("pad 1", .{})});
            const b = try s.proc("b", .{ .env = &.{.{ "CWAL_PAUSE", "write-m2" }} });
            const r = try s.proc("q", .{ .role = .reader });
            const before = try deadCommit(s, d, .intact);
            const o = try stopCheckpoint(s, .stop_scanned);
            const start = try WalIndex.of(s, "before the recovery");
            var kept: Kept = .{};
            const res = kept.of(d.begin(8, 2, 1, 'd'));
            s.note("d begin during the checkpoint: {s}", .{res});
            d.abort();
            if (isOk(res)) {
                s.violation("KILL recovery ran beside a checkpoint", .{});
                if (snapshot) {
                    _ = b.begin(3, 0, 5, 'd');
                    _ = b.put(0, 0);
                    _ = b.put(2, 0);
                    b.commitAsync();
                    if (!b.reached("write-m2")) s.violation("HARNESS t3 did not reach write-m2", .{});
                }
                s.note("r begin: {?s}", .{r.begin(50, 0, 0, null)});
                var k: Kept = .{};
                const row = k.of(r.get(1, 1));
                _ = d.begin(9, 0, 2, 'd');
                _ = d.put(1, 0);
                s.note("t9 commit: {?s}", .{d.commit(15_000)});
                continueCheckpoint(s, o);
                const log = r.call("top 1", .{});
                s.note("r at the restored header: row {s}, then log {?s}", .{ row, log });
                if (!eq(log, "ok 0")) s.violation("KILL m1 moved under r: log {?s}", .{log});
                r.abort();
                if (snapshot) {
                    b.go("write-m2");
                    s.note("t3 commit: {?s}", .{b.commitDone(15_000)});
                }
                return;
            }
            if (!eq(res, "err Busy")) s.violation("KILL d begin: {s}", .{res});
            const w = try WalIndex.of(s, "after d's begin");
            if (w.mx != start.mx) s.violation("KILL the head moved under the checkpoint", .{});
            continueCheckpoint(s, o);
            try expectRecovery(s, d, .refuses, &before, null);
        }
    }.run;
}

/// K3: the dead commit shrank m1, and the checkpoint died right after it
/// cut the database file. Every page it copied has an earlier frame. The
/// page it cut off, half of a kept row, has none.
fn cutFile(s: *Scenario) !void {
    {
        var buf: [300]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&buf, "{s}/m1.db", .{s.dir}, 0);
        var db: ?*c.sqlite3 = null;
        defer _ = c.sqlite3_close(db);
        if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE, null) != c.SQLITE_OK or
            c.sqlite3_exec(db, "pragma auto_vacuum=incremental; vacuum", null, null, null) != c.SQLITE_OK) return error.Sqlite;
    }
    try touchMain(s);
    const d = try s.proc("d", .{ .wait_ms = 1000 });
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", "write-m2:3" }} });
    const sql = struct {
        fn run(p: *Proc, comptime text: []const u8) void {
            const res = p.call("sql " ++ text, .{});
            if (!isOk(res)) p.sc.violation("HARNESS {s}: {?s}", .{ text, res });
        }
    }.run;
    _ = a.begin(20, 0, 7, 'd');
    for (0..3) |m| _ = a.put(m, 0);
    sql(a, "create table m1.big(id integer primary key, x)");
    sql(a, "insert into m1.big values (1, randomblob(6000))");
    s.note("t20 commit: {?s}", .{a.commit(15_000)});
    s.note("m1 checkpoint: {?s}", .{d.call("ckpt 1", .{})});
    _ = a.begin(30, 0, 7, 'd');
    for (0..3) |m| _ = a.put(m, 0);
    sql(a, "insert into m1.big values (2, randomblob(6000))");
    sql(a, "delete from m1.big where id = 2");
    s.note("t30 commit: {?s}", .{a.commit(15_000)});
    const before = View.of(d.read());
    _ = a.begin(1, 0, 7, 'd');
    for (0..3) |m| _ = a.put(m, 0);
    sql(a, "delete from m1.big where id = 1");
    sql(a, "pragma m1.incremental_vacuum");
    s.note("t1 commit: {?s}", .{a.commit(3000)});
    a.kill();
    _ = try WalIndex.of(s, "after the commit died");
    try killCheckpoint(s, .kill_cut, 0);
    const w = try WalIndex.of(s, "after the checkpoint died");
    if (w.attempted != w.mx or w.backfill != 0) s.violation("HARNESS the checkpoint did not die copying", .{});
    try expectRecovery(s, d, .refuses, &before, null);
}

/// What a killed commit wrote to m1 besides its marker.
const Rewrite = enum {
    /// Two changed pages.
    changed,
    /// One page, unchanged.
    only_page,
    /// The lowest page unchanged, a higher one changed.
    first_page,
    /// The lowest page changed, a higher one unchanged.
    later_page,
};

/// Who read the set between the death and the writer's begin.
const Before = enum {
    nobody,
    reader,
    /// A handle without the repair (#416), as earlier builds.
    old_reader,
    /// A reader killed after SQLite's rebuild, before its repair.
    killed_reader,
    /// A connection outside the protocol.
    outside_reader,
    /// Every process died: the next open recovers the set alone.
    all_dead,
};

/// Rewrites a page with the bytes it has: a row added and deleted again
/// with secure_delete on, once before to settle the page's layout.
fn rewriteSame(p: *Proc, comptime table: enum { kv, log }) void {
    const add = switch (table) {
        .kv => "insert into m1.kv(k, v, t) values (99, 9, 9)",
        .log => "insert into m1.log(id, t) values (99, 9)",
    };
    const del = switch (table) {
        .kv => "delete from m1.kv where k = 99",
        .log => "delete from m1.log where id = 99",
    };
    if (!isOk(p.call("sql " ++ add, .{})) or !isOk(p.call("sql " ++ del, .{}))) p.sc.violation("HARNESS the rewrite failed", .{});
}

/// Whether m1's newest WAL frame of `page` among the first `last` has the
/// bytes of the page before it: its newest frame up to `base`, or the
/// database file's. Null without a frame past `base`.
fn unchanged(s: *Scenario, page: u32, base: u32, last: u32) !?bool {
    var buf: [2][300]u8 = undefined;
    const db = os.open((try std.fmt.bufPrintSentinel(&buf[0], "{s}/m1.db", .{s.dir}, 0)).ptr, .{}) catch -1;
    defer os.close(db);
    const wal = os.open((try std.fmt.bufPrintSentinel(&buf[1], "{s}/m1.db-wal", .{s.dir}, 0)).ptr, .{}) catch -1;
    defer os.close(wal);
    const size = 4096;
    var old: [size]u8 = undefined;
    var new: [size]u8 = undefined;
    if (os.pread(db, &old, size, (page - 1) * size) != size) return error.ReadFailed;
    var found = false;
    for (0..last) |i| {
        const at: i64 = 32 + @as(i64, @intCast(i)) * (24 + size);
        var fh: [24]u8 = undefined;
        if (os.pread(wal, &fh, 24, at) != 24) return error.ReadFailed;
        if (std.mem.readInt(u32, fh[0..4], .big) != page) continue;
        if (os.pread(wal, if (i < base) &old else &new, size, at + 24) != size) return error.ReadFailed;
        if (i >= base) found = true;
    }
    return if (found) std.mem.eql(u8, &old, &new) else null;
}

/// Whether recovery takes an ordinary killed commit for a copied one (K5):
/// the lowest page that it wrote and that has no earlier frame is
/// unchanged, so the database file equals the WAL without a copy. Alone,
/// recovery always compares. In a live set it compares only if a rebuild
/// of a torn header raised nBackfillAttempted.
fn takenForCopy(torn: bool, rewrite: Rewrite, between: Before, earlier: bool) bool {
    if (earlier or (rewrite != .only_page and rewrite != .first_page)) return false;
    return between == .all_dead or (torn and (between == .old_reader or between == .killed_reader));
}

/// K5: an ordinary killed commit, no checkpoint from outside. A writer's
/// begin, or the next open, must recover it, except where `takenForCopy`.
fn killedAlone(comptime torn: bool, comptime rewrite: Rewrite, comptime between: Before, comptime earlier: bool) fn (*Scenario) anyerror!void {
    return struct {
        fn run(s: *Scenario) anyerror!void {
            const d = try s.proc("d", .{ .wait_ms = 500 });
            const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", if (torn) "hdr-m1:2" else "write-m2" }} });
            _ = a.call("sql pragma m1.secure_delete=on", .{});
            _ = a.begin(20, 0, 2, 'd');
            _ = a.put(1, 0);
            rewriteSame(a, .kv);
            rewriteSame(a, .log);
            s.note("t20 commit: {?s}", .{a.commit(15_000)});
            if (!earlier) s.note("m1 checkpoint: {?s}", .{d.call("ckpt 1", .{})});
            const before = View.of(d.read());
            _ = a.begin(1, 0, 7, 'd');
            _ = a.put(0, 0);
            switch (rewrite) {
                .changed => _ = a.put(1, 0),
                .only_page => rewriteSame(a, .kv),
                .first_page => {
                    rewriteSame(a, .kv);
                    _ = a.call("sql insert into m1.log(t) values (1)", .{});
                },
                .later_page => {
                    _ = a.call("sql update m1.kv set t = 1 where k = 0", .{});
                    rewriteSame(a, .log);
                },
            }
            _ = a.put(2, 0);
            s.note("t1 commit: {?s}", .{a.commit(3000)});
            a.kill();
            // Copy 1, which SQLite writes first, has the dead commit's end.
            _ = try WalIndex.of(s, "after the commit died");
            var h: [96]u8 = undefined;
            try shmHeader(s, 1, &h);
            const native = @import("builtin").cpu.arch.endian();
            const base: u32 = if (earlier) std.mem.readInt(u32, h[16..20], native) else 0;
            const last = std.mem.readInt(u32, h[64..68], native);
            if (torn == std.mem.eql(u8, h[0..48], h[48..96])) s.violation("HARNESS m1's header: torn is {}", .{!torn});
            if (torn) {
                const kv = try unchanged(s, 2, base, last);
                const log = try unchanged(s, 3, base, last);
                s.note("kv page unchanged {?}, log page unchanged {?}", .{ kv, log });
                const want: [2]?bool = switch (rewrite) {
                    .changed => .{ false, false },
                    .only_page => .{ true, null },
                    .first_page => .{ true, false },
                    .later_page => .{ false, true },
                };
                if (kv != want[0] or log != want[1]) s.violation("HARNESS the pages are not as wanted", .{});
            }
            if (torn and last <= base) s.violation("HARNESS not the commit's header: {d} <= {d}", .{ last, base });
            switch (between) {
                .nobody => {},
                .reader, .old_reader => {
                    const r = try s.proc("r", .{ .role = .reader, .wait_ms = 300, .env = if (between == .old_reader) unhealed else &.{} });
                    s.note("r reads: {?s}", .{r.read()});
                },
                .killed_reader => {
                    const r = try s.proc("r", .{ .role = .reader, .wait_ms = 300, .wait_ready = false, .env = &.{.{ "CWAL_KILL", "attempted-m1,rebuild-kept-m1" }} });
                    s.note("r reads: {?s}", .{r.read()});
                    r.kill();
                },
                .outside_reader => {
                    const o = try s.proc("o", .{ .outside = 1, .wait_ready = false });
                    s.note("outside read: {?s}", .{o.reply(15_000)});
                    o.kill();
                },
                .all_dead => {
                    d.kill();
                    const n = try s.proc("n", .{ .wait_ms = 500, .wait_ready = false });
                    const open = n.reply(15_000);
                    s.note("n opens: {?s}", .{open});
                    if (takenForCopy(torn, rewrite, between, earlier)) {
                        if (eq(open, "ready")) s.violation("KILL the open recovered: {?s}", .{open});
                        s.refused = true;
                    } else if (!eq(open, "ready")) {
                        s.violation("KILL open refused: {?s}", .{open});
                    } else expectView(s, n, "after the recovery", &before);
                    return;
                },
            }
            const w = try WalIndex.of(s, "before d's begin");
            s.note("base {d} last {d}", .{ base, last });
            if (torn and (between == .old_reader or between == .killed_reader) and w.attempted != last) s.violation("HARNESS no rebuild raised the value", .{});
            try expectRecovery(s, d, if (takenForCopy(torn, rewrite, between, earlier)) .refuses else .recovers, &before, null);
        }
    }.run;
}

// ---------------------------------------------------------------------------
// S: snapshot opens beside a checkpoint from outside the protocol (#416)
// ---------------------------------------------------------------------------

fn continueCheckpoint(s: *Scenario, o: *Proc) void {
    o.proceed();
    const res = o.reply(15_000);
    s.note("outside checkpoint: {?s}", .{res});
    if (res == null or !std.mem.startsWith(u8, res.?, "ok 0 ")) s.violation("HARNESS the outside checkpoint failed: {?s}", .{res});
}

/// t1 wrote m0 and m1, so r must find both with it or both without it.
fn sameRead(s: *Scenario, r: *Proc) void {
    var k0: Kept = .{};
    const m0 = k0.of(r.get(0, 0));
    const m1 = r.get(1, 0);
    s.note("r sees m0 {s}, m1 {?s}", .{ m0, m1 });
    if (!isOk(m0) or !eq(m1, m0)) s.violation("OPEN mixed read: m0 {s}, m1 {?s}", .{ m0, m1 });
}

/// S1: t1 is dead after m1 published. A read at its saved header must not
/// open while a checkpoint that is about to copy t1 has not said so.
fn openDead(s: *Scenario) !void {
    const r = try s.proc("r", .{ .role = .reader, .wait_ms = 300 });
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", "write-m2" }} });
    _ = a.begin(1, 0, 7, 'd');
    for (0..3) |m| _ = a.put(m, 0);
    s.note("t1 commit: {?s}", .{a.commit(3000)});
    a.kill();
    const o = try stopCheckpoint(s, .stop_scanned);
    var kept: Kept = .{};
    const b = kept.of(r.begin(50, 0, 0, null));
    s.note("r begin: {s}", .{b});
    continueCheckpoint(s, o);
    if (isOk(b)) {
        sameRead(s, r);
    } else if (!eq(b, "err Busy")) s.violation("OPEN r begin: {s}", .{b});
    r.abort();
    // The checkpoint finished over a dead commit: recovery refuses.
    s.refused = true;
}

/// S2: the cut is taken in t1's window, and t1 is finished when the read
/// opens it. The read waits for the checkpoint, as for one of the set's.
/// The padding fills the WAL first: a commit in an empty WAL changes its
/// salts, so SQLite refuses the cut anyway. It leaves t1's pages alone: one
/// with a frame before the cut is never read from the database file.
fn openFinished(s: *Scenario) !void {
    const r = try s.proc("r", .{ .role = .reader, .env = &.{.{ "CWAL_PAUSE", "snap" }} });
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_PAUSE", "write-m2" }} });
    const b = try s.proc("b", .{});
    for (0..3) |m| s.note("pad m{d}: {?s}", .{ m, b.call("pad {d}", .{m}) });
    _ = a.begin(1, 0, 7, 'd');
    for (0..3) |m| _ = a.put(m, 0);
    a.commitAsync();
    if (!a.reached("write-m2")) s.violation("HARNESS t1 did not reach write-m2", .{});
    r.beginAsync(50, 0, 0, null);
    if (!r.reached("snap")) s.violation("HARNESS r did not reach snap", .{});
    a.go("write-m2");
    s.note("t1 commit: {?s}", .{a.commitDone(15_000)});
    const o = try stopCheckpoint(s, .stop_scanned);
    r.go("snap");
    s.note("r waits: {}", .{r.beginWaits()});
    continueCheckpoint(s, o);
    const res = r.beginDone(15_000);
    s.note("r begin: {?s}", .{res});
    if (!isOk(res)) s.violation("OPEN r begin: {?s}", .{res});
    sameRead(s, r);
    r.abort();
}

/// S3: m1 has no window in the cut (t1's is on m0 and m2). t2 commits on m1
/// after the read found m1 at its cut and before the read sets its mark.
/// Padded as in S2. The read opens again with the checkpoint lock on every
/// member, so a steady writer cannot keep it from opening; here it waits
/// for the checkpoint.
fn openOvertaken(s: *Scenario) !void {
    const b = try s.proc("b", .{});
    const r = try s.proc("r", .{ .role = .reader, .env = &.{.{ "CWAL_PAUSE", "open-skip-m1" }} });
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_PAUSE", "write-m2" }} });
    s.note("pad m1: {?s}", .{b.call("pad 1", .{})});
    _ = a.begin(1, 0, 5, 'd');
    _ = a.put(0, 0);
    _ = a.put(2, 0);
    a.commitAsync();
    if (!a.reached("write-m2")) s.violation("HARNESS t1 did not reach write-m2", .{});
    r.beginAsync(50, 0, 0, null);
    if (!r.reached("open-skip-m1")) s.violation("HARNESS r did not reach open-skip-m1", .{});
    _ = b.begin(2, 0, 2, 'd');
    _ = b.put(1, 0);
    s.note("t2 commit: {?s}", .{b.commit(15_000)});
    const o = try stopCheckpoint(s, .stop_scanned);
    r.go("open-skip-m1");
    const waits = r.beginWaits();
    if (waits) continueCheckpoint(s, o) else s.violation("OPEN r opened again without the checkpoint lock", .{});
    const res = r.beginDone(15_000);
    s.note("r begin: {?s}", .{res});
    if (!isOk(res)) s.violation("OPEN r begin: {?s}", .{res});
    var kept: Kept = .{};
    const row = kept.of(r.get(1, 0));
    if (!waits) continueCheckpoint(s, o);
    const log = r.call("top 1", .{});
    s.note("r sees on m1: row {s}, then log {?s}", .{ row, log });
    if (!isOk(row) or !eq(log, row)) s.violation("OPEN m1 moved under r: row {s}, log {?s}", .{ row, log });
    r.abort();
    a.go("write-m2");
    s.note("t1 commit: {?s}", .{a.commitDone(15_000)});
}

/// S4: while a live commit's window is open, its writer's own read mark
/// keeps a checkpoint from copying the commit, also one that restarted the
/// WAL. `earlier` frames of m1 before it.
fn liveWindow(comptime earlier: enum { none, kept, restarted }) fn (*Scenario) anyerror!void {
    return struct {
        fn run(s: *Scenario) !void {
            const d = try s.proc("d", .{});
            const r = try s.proc("r", .{ .role = .reader });
            const a = try s.proc("a", .{ .env = &.{.{ "CWAL_PAUSE", "write-m2" }} });
            if (earlier != .none) {
                _ = d.begin(9, 0, 2, 'd');
                _ = d.put(1, 0);
                s.note("t9 commit: {?s}", .{d.commit(15_000)});
            }
            const base = try WalIndex.of(s, "before t1");
            if (earlier == .restarted) s.note("m1 checkpoint: {?s}", .{d.call("ckpt 1", .{})});
            const before = View.of(r.read());
            _ = a.begin(1, 0, 7, 'd');
            for (0..3) |m| _ = a.put(m, 0);
            a.commitAsync();
            if (!a.reached("write-m2")) s.violation("HARNESS t1 did not reach write-m2", .{});
            const o = try s.proc("o", .{ .outside = 1 });
            s.note("outside checkpoint: {?s}", .{o.call("ckpt none", .{})});
            const w = try WalIndex.of(s, "in t1's window");
            const end = if (earlier == .restarted) 0 else base.mx;
            if (w.mx <= end) s.violation("HARNESS t1 did not publish on m1", .{});
            if (w.backfill > end or w.attempted > end) s.violation("OPEN the checkpoint went past {d}: {d} {d}", .{ end, w.backfill, w.attempted });
            expectView(s, r, "in t1's window", &before);
            a.go("write-m2");
            s.note("t1 commit: {?s}", .{a.commitDone(15_000)});
        }
    }.run;
}

/// S5: the lock calls of a read. Without an open window, or with one whose
/// commit has not published, none is on the checkpoint lock. A member whose
/// commit has published costs two (lock and unlock).
fn openLocks(s: *Scenario) !void {
    const r = try s.proc("r", .{ .role = .reader });
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_PAUSE", "write-m0,write-m2,phase2" }} });
    const t = struct {
        fn count(sc: *Scenario, p: *Proc, what: []const u8, want: []const u8) void {
            _ = p.begin(50, 0, 0, null);
            p.abort();
            _ = p.call("locks", .{});
            const b = p.begin(50, 0, 0, null);
            if (!isOk(b)) sc.violation("OPEN r begin: {?s}", .{b});
            const got = p.call("locks", .{}) orelse "none";
            sc.note("locks of r's begin, {s}: {s} (all, checkpoint)", .{ what, got });
            if (!std.mem.endsWith(u8, got, want)) sc.violation("OPEN locks, {s}: {s}, want{s} on the checkpoint lock", .{ what, got, want });
            p.abort();
        }
    }.count;
    t(s, r, "no window", " 0");
    _ = a.begin(1, 0, 7, 'd');
    for (0..3) |m| _ = a.put(m, 0);
    a.commitAsync();
    if (!a.reached("write-m0")) s.violation("HARNESS t1 did not reach write-m0", .{});
    t(s, r, "nothing published", " 0");
    a.go("write-m0");
    if (!a.reached("write-m2")) s.violation("HARNESS t1 did not reach write-m2", .{});
    t(s, r, "m0 and m1 published", " 4");
    a.go("write-m2");
    if (!a.reached("phase2")) s.violation("HARNESS t1 did not reach phase2", .{});
    t(s, r, "all published", " 6");
    a.go("phase2");
    s.note("t1 commit: {?s}", .{a.commitDone(15_000)});
    t(s, r, "after the commit", " 0");
}

// ---------------------------------------------------------------------------
// P: writes from outside the protocol after a commit died (#416)
// ---------------------------------------------------------------------------

/// What a connection outside the protocol does to m1, in this process.
const Work = enum {
    /// Reads, and leaves the WAL as it is.
    read,
    /// Creates `outside` with one row, 7, and leaves the WAL as it is.
    write,
    /// The same, then VACUUM, which writes every page of m1.
    vacuum,
    /// Reads, and closes as m1's last connection, which checkpoints.
    close,
    /// Reads, and truncates the WAL after a checkpoint.
    truncate,
    /// Reads, and runs a passive checkpoint.
    checkpoint,
};

/// Do it; SQLite's result code.
fn workOutside(s: *Scenario, work: Work) !c_int {
    var db: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(db);
    return workOutsideOn(s, work, &db);
}

/// The same on a connection that the caller closes.
fn workOutsideOn(s: *Scenario, work: Work, out: *?*c.sqlite3) !c_int {
    var buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}/m1.db", .{s.dir}, 0);
    var db: ?*c.sqlite3 = null;
    defer out.* = db;
    if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE, null) != c.SQLITE_OK) return error.Sqlite;
    if (work != .close) _ = c.sqlite3_db_config(db, c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
    const rc = c.sqlite3_exec(db, switch (work) {
        .write => "begin immediate; create table outside(x); insert into outside values (7); commit",
        .vacuum => "create table outside(x); insert into outside values (7); vacuum",
        .read, .close => "select count(*) from log",
        .truncate => "select count(*) from log; pragma wal_checkpoint(truncate)",
        .checkpoint => "select count(*) from log; pragma wal_checkpoint(passive)",
    }, null, null, null);
    s.note("outside {s}: rc={d}", .{ @tagName(work), rc });
    return rc;
}

/// Whether m1 has the outside connection's row.
fn hasOutsideRow(s: *Scenario) !bool {
    var buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}/m1.db", .{s.dir}, 0);
    var db: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(db);
    if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE, null) != c.SQLITE_OK) return error.Sqlite;
    _ = c.sqlite3_db_config(db, c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
    var stmt: ?*c.sqlite3_stmt = null;
    defer _ = c.sqlite3_finalize(stmt);
    return c.sqlite3_prepare_v2(db, "select 1 from outside where x = 7", -1, &stmt, null) == c.SQLITE_OK and c.sqlite3_step(stmt) == c.SQLITE_ROW;
}

/// P1: the first handle, which rebuilt the wal-indexes, dies committing, and
/// the handle that stays never wrote: `survivor` is a writer, a reader, or
/// a writer that attached m1 late. m1 is closed to outside writes all the
/// same, and the next writer recovers the set.
fn outsideWriteRefused(comptime survivor: enum { writer, reader, late }) fn (*Scenario) anyerror!void {
    return struct {
        fn run(s: *Scenario) anyerror!void {
            const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", "write-m2" }} });
            const d = try s.proc("d", .{ .role = if (survivor == .reader) .reader else .writer, .wait_ms = 500 });
            if (survivor == .late) s.note("d detaches m1: {?s}", .{d.call("away 1", .{})});
            const before = View.of(d.read());
            _ = a.begin(1, 0, 7, 'd');
            for (0..3) |m| _ = a.put(m, 0);
            s.note("t1 commit: {?s}", .{a.commit(3000)});
            a.kill();
            const rc = try workOutside(s, .write);
            if (rc != c.SQLITE_BUSY) s.violation("PIN an outside write returned {d}, want SQLITE_BUSY", .{rc});
            expectView(s, d, "after the outside write", &before);
            const w = if (survivor == .reader) try s.proc("w", .{ .wait_ms = 500 }) else d;
            const res = w.begin(5, 0, 2, 'd');
            s.note("begin on m1: {?s}", .{res});
            if (!isOk(res)) s.violation("PIN recovery: {?s}", .{res});
            w.abort();
            expectView(s, d, "after the recovery", &before);
            if (rc == c.SQLITE_OK and !try hasOutsideRow(s)) s.violation("PIN recovery deleted an outside write that succeeded", .{});
        }
    }.run;
}

/// P2: no live handle has m1 mapped (d and r attach it late) when the commit
/// dies, so an outside connection can do `work` on it. `kill`: before m2
/// published ("write-m2"), or before m1 did, its frames never published
/// ("write-m1"; m2 is then no part of the commit, so m1 published would
/// complete it). Recovery refuses and changes nothing, and reads that can
/// show the dead commit are refused. `closed`: what the next open of the
/// closed set does. `filled`: m1's WAL has a commit before that, so the
/// saved header differs from the one SQLite rebuilds from an emptied WAL.
fn outsideUnmapped(comptime kill: [:0]const u8, comptime work: Work, comptime closed: Outcome, comptime filled: bool) fn (*Scenario) anyerror!void {
    const whole = std.mem.eql(u8, kill, "write-m2");
    return struct {
        fn run(s: *Scenario) anyerror!void {
            const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", kill }} });
            const d = try s.proc("d", .{ .wait_ms = 500 });
            const r = try s.proc("r", .{ .role = .reader, .wait_ms = 300 });
            if (filled) try fillWal(s, d, false);
            const before = View.of(d.read());
            for ([_]*Proc{ d, r }) |p| s.note("{s} detaches m1: {?s}", .{ p.label, p.call("away 1", .{}) });
            _ = a.begin(1, 0, if (whole) 7 else 3, 'd');
            for (0..if (whole) 3 else 2) |m| _ = a.put(m, 0);
            s.note("t1 commit: {?s}", .{a.commit(3000)});
            a.kill();
            const rc = try workOutside(s, work);
            if (rc != c.SQLITE_OK) s.violation("HARNESS the outside work returned {d}", .{rc});
            const wrote = work == .write or work == .vacuum;
            expectBusy(s, r, "after the outside work");
            const res = d.begin(5, 0, 2, 'd');
            s.note("d begin on m1: {?s}", .{res});
            if (!eq(res, "err Protocol")) s.violation("PIN recovery did not refuse: {?s}", .{res});
            d.abort();
            const got = d.read();
            s.note("d reads after the refusal: {?s}", .{got});
            if (got != null and std.mem.startsWith(u8, got.?, "ok") and !eq(got, before.slice())) s.violation("PIN d reads {s}, want {s}", .{ got.?, before.slice() });
            if (wrote and !try hasOutsideRow(s)) s.violation("PIN an outside write that succeeded is gone", .{});
            d.kill();
            r.kill();
            try outsideClosed(s, &before, closed, wrote);
        }
    }.run;
}

/// P5: no live handle has m1 mapped (d and r attach it late) when a commit
/// that writes m1 alone dies, published ("phase2") or before its first frame
/// reached the WAL ("write-m1"). It has no marker number, so outside `work`
/// is not told apart from it, and need not be: a published commit is
/// finished, and an outside commit on it or in its place is kept.
/// `stays`: the outside connection stays open, so that the late attach finds
/// the wal-index as it was, and a read's cut meets the window (`settledCut`).
/// Otherwise the attach rebuilds it, and the rebuild's death check is first.
fn soloUnmapped(comptime kill: [:0]const u8, comptime work: Work, comptime stays: bool) fn (*Scenario) anyerror!void {
    const durable = std.mem.eql(u8, kill, "phase2");
    return struct {
        fn run(s: *Scenario) anyerror!void {
            const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", kill }} });
            const d = try s.proc("d", .{ .wait_ms = 500 });
            const r = try s.proc("r", .{ .role = .reader, .wait_ms = 300 });
            try fillWal(s, d, false);
            for ([_]*Proc{ d, r }) |p| s.note("{s} detaches m1: {?s}", .{ p.label, p.call("away 1", .{}) });
            _ = a.begin(1, 0, 2, 'd');
            _ = a.put(1, 0);
            s.note("t1 commit: {?s}", .{a.commit(3000)});
            var outside: ?*c.sqlite3 = null;
            defer _ = c.sqlite3_close(outside);
            a.kill();
            if (stays) _ = try workOutsideOn(s, .read, &outside);
            const rc = try workOutside(s, work);
            if (rc != c.SQLITE_OK) s.violation("HARNESS the outside work returned {d}", .{rc});
            _ = r.begin(50, 0, 0, null);
            const got = r.get(1, 0);
            s.note("r sees m1: {?s}", .{got});
            if (!eq(got, if (durable) "ok 1" else "ok 2")) s.violation("SOLO r sees m1: {?s}", .{got});
            r.abort();
            const seen = View.of(r.read());
            // A process forked later must not inherit it; r has the
            // wal-index mapped now.
            _ = c.sqlite3_close(outside);
            outside = null;
            if (work == .write and !try hasOutsideRow(s)) s.violation("SOLO the outside write is gone", .{});
            try recoveredAll(s, d, &seen);
            if (work == .write and !try hasOutsideRow(s)) s.violation("SOLO the outside write is gone after the next commit", .{});
        }
    }.run;
}

/// The next open of the closed set, after `outsideUnmapped` or P3.
fn outsideClosed(s: *Scenario, before: *const View, want: Outcome, wrote: bool) !void {
    const n = try s.proc("n", .{ .wait_ms = 500, .wait_ready = false });
    const open = n.reply(15_000);
    s.note("n opens: {?s}", .{open});
    if (want == .recovers) {
        if (!eq(open, "ready")) s.violation("PIN the open: {?s}", .{open});
        expectView(s, n, "after the open", before);
    } else {
        if (!eq(open, "open-err Protocol")) s.violation("PIN the open did not refuse: {?s}", .{open});
        s.refused = true;
    }
    n.kill();
    if (wrote and !try hasOutsideRow(s)) s.violation("PIN the open deleted an outside write that succeeded", .{});
}

/// P3: every handle dies with the commit, then an outside connection does
/// `work` on m1 before the set opens again.
fn outsideAfterAll(comptime work: Work) fn (*Scenario) anyerror!void {
    return struct {
        fn run(s: *Scenario) anyerror!void {
            const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", "write-m2" }} });
            const before = View.of(a.read());
            _ = a.begin(1, 0, 7, 'd');
            for (0..3) |m| _ = a.put(m, 0);
            s.note("t1 commit: {?s}", .{a.commit(3000)});
            a.kill();
            const rc = try workOutside(s, work);
            if (rc != c.SQLITE_OK) s.violation("HARNESS the outside work returned {d}", .{rc});
            try outsideClosed(s, &before, .refuses, work == .write or work == .vacuum);
        }
    }.run;
}

/// R6 (#528): every handle dies with a commit on m0 and m1 but not m2, so
/// the next open recovers alone and rolls the commit back. While it is
/// paused at recover-truncate (every member checked, none truncated), an
/// outside connection tries to checkpoint m1. Recovery's EXCLUSIVE lock on
/// m1 must keep it out: a checkpoint that got in would copy the dead commit
/// into m1.db after the checks that look for one, and the truncation would
/// leave it there. Before #528 recovery dropped that lock when it read a
/// member's header with a descriptor of its own (`raw-db-file`).
fn outsideDuringRecovery(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", "write-m2" }} });
    const before = View.of(a.read());
    _ = a.begin(1, 0, 7, 'd');
    for (0..3) |m| _ = a.put(m, 0);
    s.note("t1 commit: {?s}", .{a.commit(3000)});
    a.kill();
    const n = try s.proc("n", .{ .wait_ms = 500, .wait_ready = false, .env = &.{.{ "CWAL_PAUSE", "recover-truncate" }} });
    defer n.kill();
    if (!n.reached("recover-truncate")) {
        s.violation("HARNESS n did not pause at recover-truncate: {?s}", .{n.reply(1000)});
        return;
    }
    const rc = try workOutside(s, .checkpoint);
    if (rc == c.SQLITE_OK) s.violation("R6 an outside checkpoint ran while recovery held m1", .{});
    n.go("recover-truncate");
    const open = n.reply(15_000);
    s.note("n opens: {?s}", .{open});
    if (!eq(open, "ready")) {
        s.violation("R6 the open: {?s}", .{open});
        return;
    }
    expectView(s, n, "after the recovery", &before);
}

/// P4: once a handle is open, its transactions make no call on SQLite's WAL
/// write lock: the pin was taken as it opened.
fn pinLocks(s: *Scenario) !void {
    const first = try s.proc("f", .{});
    const a = try s.proc("a", .{});
    for ([_]*Proc{ first, a }, 0..) |p, n| {
        _ = p.call("pins", .{});
        for (1..4) |i| {
            _ = p.begin(10 * n + i, 0, 7, 'd');
            for (0..3) |m| _ = p.put(m, 0);
            s.note("t{d} commit: {?s}", .{ 10 * n + i, p.commit(15_000) });
        }
        const got = p.call("pins", .{});
        s.note("{s}: calls on the write lock: {?s}", .{ p.label, got });
        if (!eq(got, "ok 0")) s.violation("PIN {s} called the write lock: {?s}, want none", .{ p.label, got });
        p.kill();
    }
}

// ---------------------------------------------------------------------------
// R: reads beside a commit that writes a single member (#416)
// ---------------------------------------------------------------------------

/// t1 alone writes m1 and is killed once it is durable and published, with
/// its window open: the next begin sees it, whichever kind it is. `first`:
/// a read-only handle's read, a writer's read, or an optimistic transaction,
/// whose own write and commit then work.
fn deadSoloCommit(comptime first: enum { reader, writer, occ }) fn (*Scenario) anyerror!void {
    return struct {
        fn run(s: *Scenario) anyerror!void {
            const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", "phase2" }} });
            const b = try s.proc("b", .{});
            const r = try s.proc("r", .{ .role = .reader });
            const before = View.of(r.read());
            _ = a.begin(1, 0, 2, 'd');
            _ = a.put(1, 0);
            s.note("t1 commit: {?s}", .{a.commit(3000)});
            a.kill();
            if (first == .occ) {
                s.note("t2 begin: {?s}", .{b.begin(2, 0, 0, 'o')});
                const got = b.get(1, 0);
                if (!eq(got, "ok 1")) s.violation("SOLO t2 does not see t1: {?s}", .{got});
                const put = b.put(1, 0);
                const done = b.commit(15_000);
                if (!isOk(put) or !isOk(done)) s.violation("SOLO t2: put {?s}, commit {?s}", .{ put, done });
            }
            const seen = View.of(if (first == .writer) b.read() else r.read());
            s.note("first read: {s}", .{seen.slice()});
            if (!isOk(seen.slice()) or std.mem.eql(u8, seen.slice(), before.slice())) s.violation("SOLO a read does not see t1: {s}", .{seen.slice()});
            expectView(s, r, "again", &seen);
            expectView(s, b, "again", &seen);
            const q = b.call("queries", .{});
            _ = b.read();
            const more = b.call("queries", .{});
            s.note("queries of b: {?s}, then {?s}", .{ q, more });
            if (!eq(more, "ok 0")) s.violation("SOLO a query after t1 was finished: {?s}", .{more});
        }
    }.run;
}

/// A live t1 that alone writes m1: a read keeps the state before it, waits
/// for nothing, and asks once whether t1's writer is alive, only after t1
/// published. A commit that writes several members costs no query.
fn liveSoloCommit(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_PAUSE", "write-m1,phase2" }} });
    const x = try s.proc("x", .{ .env = &.{.{ "CWAL_PAUSE", "phase2" }} });
    const r = try s.proc("r", .{ .role = .reader });
    const before = View.of(r.read());
    const t = struct {
        fn old(sc: *Scenario, p: *Proc, comptime when: []const u8, want: *const View, queries: []const u8) void {
            _ = p.call("queries", .{});
            p.beginAsync(50, 0, 0, null);
            if (p.beginWaits()) sc.violation("SOLO a read waits, {s}", .{when});
            _ = p.beginDone(15_000);
            p.abort();
            const n = p.call("queries", .{});
            if (!eq(n, queries)) sc.violation("SOLO queries, {s}: {?s}, want {s}", .{ when, n, queries });
            expectView(sc, p, when, want);
        }
    }.old;
    t(s, r, "no window", &before, "ok 0");
    _ = a.begin(1, 0, 2, 'd');
    _ = a.put(1, 0);
    a.commitAsync();
    if (!a.reached("write-m1")) s.violation("HARNESS t1 did not reach write-m1", .{});
    t(s, r, "t1 not published", &before, "ok 0");
    a.go("write-m1");
    if (!a.reached("phase2")) s.violation("HARNESS t1 did not reach phase2", .{});
    t(s, r, "t1 published", &before, "ok 1");
    a.go("phase2");
    const done = a.commitDone(15_000);
    if (!isOk(done)) s.violation("SOLO t1 commit: {?s}", .{done});
    const after = View.of(r.read());
    if (std.mem.eql(u8, after.slice(), before.slice())) s.violation("SOLO a read after t1 does not see it", .{});
    _ = x.begin(2, 0, 5, 'd');
    _ = x.put(0, 0);
    _ = x.put(2, 0);
    x.commitAsync();
    if (!x.reached("phase2")) s.violation("HARNESS t2 did not reach phase2", .{});
    t(s, r, "t2 on two members published", &after, "ok 0");
    x.go("phase2");
    s.note("t2 commit: {?s}", .{x.commitDone(15_000)});
}

/// t1 alone on m0 is live, t2 alone on m2 is dead, both published: a read
/// sees t2 and not t1.
fn liveAndDeadSolo(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_PAUSE", "phase2" }} });
    const k = try s.proc("k", .{ .env = &.{.{ "CWAL_KILL", "phase2" }} });
    const r = try s.proc("r", .{ .role = .reader });
    _ = a.begin(1, 0, 1, 'd');
    _ = a.put(0, 0);
    a.commitAsync();
    if (!a.reached("phase2")) s.violation("HARNESS t1 did not reach phase2", .{});
    _ = k.begin(2, 0, 4, 'd');
    _ = k.put(2, 0);
    s.note("t2 commit: {?s}", .{k.commit(3000)});
    k.kill();
    _ = r.begin(50, 0, 0, null);
    var kept: Kept = .{};
    const m0 = kept.of(r.get(0, 0));
    const m2 = r.get(2, 0);
    if (!eq(m0, "ok 0") or !eq(m2, "ok 2")) s.violation("SOLO r sees m0 {s}, m2 {?s}", .{ m0, m2 });
    r.abort();
    a.go("phase2");
    s.note("t1 commit: {?s}", .{a.commitDone(15_000)});
}

/// t1's window closes between a read's cut and its query, which then finds
/// R[m1] free. The page has changed, so the read takes a new cut and never
/// R[m1]: a writer's next transaction on m1 is not disturbed.
fn soloClosedBeforeQuery(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_PAUSE", "phase2" }} });
    const b = try s.proc("b", .{ .wait_ms = 300 });
    const r = try s.proc("r", .{ .role = .reader, .env = &.{.{ "CWAL_PAUSE", "solo-cut-m1,rsh-m1" }} });
    _ = a.begin(1, 0, 2, 'd');
    _ = a.put(1, 0);
    a.commitAsync();
    if (!a.reached("phase2")) s.violation("HARNESS t1 did not reach phase2", .{});
    r.beginAsync(50, 0, 0, null);
    if (!r.reached("solo-cut-m1")) s.violation("HARNESS r did not reach solo-cut-m1", .{});
    a.go("phase2");
    s.note("t1 commit: {?s}", .{a.commitDone(15_000)});
    r.go("solo-cut-m1");
    const took = r.beginWaits();
    s.note("t2 begin: {?s}", .{b.begin(2, 0, 2, null)});
    const put = b.put(1, 0);
    const done = b.commit(15_000);
    if (!isOk(put) or !isOk(done)) s.violation("SOLO a read disturbed t2: put {?s}, commit {?s}", .{ put, done });
    if (took) r.go("rsh-m1");
    s.note("r begin: {?s}", .{r.beginDone(15_000)});
    const got = r.get(1, 0);
    if (!took and !eq(got, "ok 1")) s.violation("SOLO r sees {?s}, not t1", .{got});
    r.abort();
}

// ---------------------------------------------------------------------------
// E: fence recovery of a WAL it emptied before (#416)
// ---------------------------------------------------------------------------

/// Commit t2 on m1 from `d`, so m1's WAL holds a commit. `restart`: and
/// checkpoint it, so that the next commit restarts the WAL.
fn fillWal(s: *Scenario, d: *Proc, restart: bool) !void {
    _ = d.begin(2, 0, 2, 'd');
    _ = d.put(1, 0);
    s.note("t2 commit: {?s}", .{d.commit(15_000)});
    if (restart) s.note("m1 checkpoint: {?s}", .{d.call("ckpt 1", .{})});
    const w = try WalIndex.of(s, "before t1");
    if (w.mx == 0 or (restart and w.backfill != w.mx)) s.violation("HARNESS m1's WAL is not as wanted", .{});
}

/// d, with the fence recovered, sees `before` on every member, commits on
/// all of them, and a new handle sees that commit.
fn recoveredAll(s: *Scenario, d: *Proc, before: *const View) !void {
    const res = d.begin(5, 0, 7, 'd');
    s.note("d begin: {?s}", .{res});
    if (!isOk(res)) s.violation("EMPTY the last recovery: {?s}", .{res});
    d.abort();
    expectView(s, d, "after the recovery", before);
    _ = d.begin(6, 0, 7, 'd');
    for (0..3) |m| _ = d.put(m, 0);
    const done = d.commit(15_000);
    s.note("t6 commit: {?s}", .{done});
    if (!isOk(done)) s.violation("EMPTY the next write: {?s}", .{done});
    const after = d.read();
    s.note("d reads: {?s}", .{after});
    if (!isOk(after) or eq(after, before.slice())) s.violation("EMPTY d after its write: {?s}", .{after});
    const n = try s.proc("n", .{ .wait_ms = 500 });
    const fresh = n.read();
    s.note("n reads: {?s}", .{fresh});
    if (fresh == null or after == null or !std.mem.eql(u8, fresh.?, after.?)) s.violation("EMPTY a new handle reads {?s}, want {?s}", .{ fresh, after });
}

/// E1: t1, whose commit restarted m1's WAL, dies at `kill`. `deaths`: each
/// recoverer in turn dies at its point. Every state between is read as the
/// cut before t1, and the last recovery leaves it on every member. A read
/// makes SQLite rebuild a wal-index whose header copies differ: without
/// `reads` the next recoverer finds them as they were left. t1 killed at
/// "hdr-m1" leaves them so too: a read of u, which does not repair what it
/// rebuilt, raises nBackfillAttempted, and recovery has to lower it.
fn recoveredAgain(comptime kill: [:0]const u8, comptime deaths: []const [:0]const u8, comptime reads: bool) fn (*Scenario) anyerror!void {
    return struct {
        fn run(s: *Scenario) anyerror!void {
            const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", kill }} });
            const rebuilt = comptime std.mem.eql(u8, kill, "hdr-m1");
            const d = try s.proc("d", .{ .wait_ms = 1000 });
            const u = if (rebuilt) try s.proc("u", .{ .wait_ms = 300, .env = unhealed }) else d;
            var w: [deaths.len]*Proc = undefined;
            const labels = [_][:0]const u8{ "w", "x", "y" };
            inline for (deaths, 0..) |point, i| w[i] = try s.proc(labels[i], .{ .env = &.{.{ "CWAL_KILL", point }} });
            try fillWal(s, d, true);
            const before = View.of(d.read());
            _ = a.begin(1, 0, 7, 'd');
            for (0..3) |m| _ = a.put(m, 0);
            s.note("t1 commit: {?s}", .{a.commit(3000)});
            a.kill();
            if (rebuilt) s.note("u reads: {?s}", .{u.read()});
            const left = try WalIndex.of(s, "after t1 died");
            if (rebuilt and left.attempted == 0) s.violation("HARNESS the wal-index was not rebuilt", .{});
            for (w, deaths) |p, point| {
                const res = p.begin(4, 0, 2, 'd');
                s.note("{s} begin, to die at {s}: {?s}", .{ p.label, point, res });
                if (res != null) s.violation("HARNESS {s} did not die at {s}: {?s}", .{ p.label, point, res });
                p.kill();
                s.note("m1's WAL: {d} bytes", .{walSize(s, 1)});
                _ = try WalIndex.of(s, "after that death");
                if (reads) expectView(s, d, "between the recoveries", &before);
            }
            try recoveredAll(s, d, &before);
        }
    }.run;
}

/// E1: recovery dies after it emptied m1's WAL, while no live handle has m1
/// mapped. d maps it next, and SQLite makes a new wal-index from the emptied
/// WAL: nothing in its header comes from the window's saved one or from the
/// WAL's, so a read's cut must be that header itself (`takeCut`). d reads
/// the cut before t1, and recovery leaves it on every member.
fn emptiedUnmapped(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", "write-m2" }} });
    const d = try s.proc("d", .{ .wait_ms = 1000 });
    const w = try s.proc("w", .{ .env = &.{.{ "CWAL_KILL", "fence-truncated-m1" }} });
    try fillWal(s, d, true);
    const before = View.of(d.read());
    s.note("d detaches m1: {?s}", .{d.call("away 1", .{})});
    _ = a.begin(1, 0, 7, 'd');
    for (0..3) |m| _ = a.put(m, 0);
    s.note("t1 commit: {?s}", .{a.commit(3000)});
    a.kill();
    const res = w.begin(4, 0, 2, 'd');
    s.note("w begin, to die at fence-truncated-m1: {?s}", .{res});
    w.kill();
    if (res != null or walSize(s, 1) != 32) s.violation("HARNESS w did not die with m1's WAL emptied: {?s}, {d} bytes", .{ res, walSize(s, 1) });
    expectView(s, d, "with a new wal-index", &before);
    // Recovery's own header has the WAL's salts, a rebuilt one has none.
    var h: [96]u8 = undefined;
    try shmHeader(s, 1, &h);
    const index = try WalIndex.of(s, "after that read");
    if (h[12] != 1 or index.mx != 0 or !std.mem.allEqual(u8, h[32..40], 0)) s.violation("HARNESS m1's wal-index was not rebuilt from the emptied WAL", .{});
    try recoveredAll(s, d, &before);
}

/// E2: t1's first WAL sync fails, and it dies once its rollback has emptied
/// m1's WAL, which t1 had restarted.
fn discardDied(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{
        .{ "CWAL_FAIL_TAG", "sync-wal" },        .{ "CWAL_FAIL_AT", "1" },
        .{ "CWAL_CRASH_TAG", "rollback-fsync" }, .{ "CWAL_CRASH_AT", "1" },
    } });
    const d = try s.proc("d", .{ .wait_ms = 1000 });
    try fillWal(s, d, true);
    const before = View.of(d.read());
    _ = a.begin(1, 0, 6, 'd');
    _ = a.put(1, 0);
    _ = a.put(2, 0);
    const res = a.commit(3000);
    s.note("t1 commit: {?s}", .{res});
    if (res != null) s.violation("HARNESS t1 did not die: {?s}", .{res});
    a.kill();
    s.note("m1's WAL: {d} bytes", .{walSize(s, 1)});
    _ = try WalIndex.of(s, "after t1 died");
    try recoveredAll(s, d, &before);
}

/// The first bytes of m1's WAL.
fn walStart(s: *Scenario) ![32]u8 {
    var buf: [300]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}/m1.db-wal", .{s.dir}, 0);
    const fd = os.open(path.ptr, .{}) catch -1;
    if (fd < 0) return error.OpenFailed;
    defer os.close(fd);
    var h: [32]u8 = undefined;
    if (os.pread(fd, &h, h.len, 0) != h.len) return error.ReadFailed;
    return h;
}

/// E2: t1 restarts m1's WAL in the wal-index, and the write of the new WAL
/// header fails. Its rollback finishes the restart (#874), and t1 dies there:
/// the WAL has the new header and no frame, and nothing is lost.
fn headerFailed(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{
        .{ "CWAL_FAIL_TAG", "write-wal" },       .{ "CWAL_FAIL_AT", "1" },  .{ "CWAL_SEED", "1" },
        .{ "CWAL_CRASH_TAG", "rollback-fsync" }, .{ "CWAL_CRASH_AT", "1" },
    } });
    const d = try s.proc("d", .{ .wait_ms = 1000 });
    try fillWal(s, d, true);
    const before = View.of(d.read());
    const old = try walStart(s);
    _ = a.begin(1, 0, 6, 'd');
    _ = a.put(1, 0);
    _ = a.put(2, 0);
    s.note("t1 commit: {?s}", .{a.commit(3000)});
    a.kill();
    s.note("m1's WAL: {d} bytes", .{walSize(s, 1)});
    if (walSize(s, 1) != 32 or std.mem.eql(u8, &old, &try walStart(s))) s.violation("RESTART the restart of m1's WAL was not finished", .{});
    _ = try WalIndex.of(s, "after t1");
    try recoveredAll(s, d, &before);
}

/// E2: as `headerFailed`, but the rollback can't write that header either. It
/// leaves the old WAL whole and fences t1, and recovery puts m1 back as it
/// was. `discard-old-wal` cuts the WAL to the old header, and t1 dies there:
/// then it cannot be told from a WAL that lost commits (E3).
fn restartFailed(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{
        .{ "CWAL_FAIL_TAG", "write-wal,rollback-restart" }, .{ "CWAL_FAIL_AT", "1" },  .{ "CWAL_FAIL_STICKY", "1" }, .{ "CWAL_SEED", "1" },
        .{ "CWAL_CRASH_TAG", "rollback-fsync" },            .{ "CWAL_CRASH_AT", "1" },
    } });
    const d = try s.proc("d", .{ .wait_ms = 1000 });
    try fillWal(s, d, true);
    const before = View.of(d.read());
    const old = try walStart(s);
    const size = walSize(s, 1);
    _ = a.begin(1, 0, 6, 'd');
    _ = a.put(1, 0);
    _ = a.put(2, 0);
    s.note("t1 commit: {?s}", .{a.commit(3000)});
    a.kill();
    s.note("m1's WAL: {d} bytes, then {d}", .{ size, walSize(s, 1) });
    if (!std.mem.eql(u8, &old, &try walStart(s))) s.violation("HARNESS t1 wrote its WAL header", .{});
    _ = try WalIndex.of(s, "after t1");
    if (walSize(s, 1) != size) s.violation("EMPTY the old WAL was cut", .{});
    const res = d.begin(4, 0, 2, 'd');
    d.abort();
    const index = try WalIndex.of(s, "after the recovery");
    if (!isOk(res) or index.mx == 0 or walSize(s, 1) != size) s.violation("EMPTY m1 is not back as it was: {?s}", .{res});
    try recoveredAll(s, d, &before);
}

/// E3: the WAL of member `m` loses frames from before t1, which died before
/// it published m: the file is cut by hand, to its header or one frame.
/// Recovery refuses and changes nothing, so it works once they are back.
fn cutByHand(comptime m: usize, comptime keep: enum { header, one_frame }) fn (*Scenario) anyerror!void {
    const name = std.fmt.comptimePrint("m{d}", .{m});
    return struct {
        fn openFile(s: *Scenario, comptime suffix: []const u8) !c_int {
            var buf: [300]u8 = undefined;
            const path = try std.fmt.bufPrintSentinel(&buf, "{s}/" ++ name ++ ".db" ++ suffix, .{s.dir}, 0);
            const fd = os.open(path.ptr, .{ .access = .read_write }) catch -1;
            return if (fd < 0) error.OpenFailed else fd;
        }

        fn index(s: *Scenario) ![136]u8 {
            return Shm.read(s, m, 136);
        }

        fn run(s: *Scenario) anyerror!void {
            const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", "write-" ++ name }} });
            const d = try s.proc("d", .{ .wait_ms = 500 });
            _ = d.begin(2, 0, 1 << m, 'd');
            _ = d.put(m, 0);
            s.note("t2 commit: {?s}", .{d.commit(15_000)});
            const before = View.of(d.read());
            _ = a.begin(1, 0, 4 | 1 << m, 'd');
            _ = a.put(m, 0);
            _ = a.put(2, 0);
            s.note("t1 commit: {?s}", .{a.commit(3000)});
            a.kill();
            const wal = try openFile(s, "-wal");
            defer os.close(wal);
            const whole = try gpa.alloc(u8, @intCast(walSize(s, m)));
            defer gpa.free(whole);
            if (os.pread(wal, whole.ptr, whole.len, 0) != whole.len) return error.ReadFailed;
            // Page size: bytes 8-11 of the WAL header.
            const size: i64 = if (keep == .header) 32 else 32 + 24 + @as(i64, std.mem.readInt(u32, whole[8..12], .big));
            s.note(name ++ "'s WAL: {d} bytes, cut to {d}", .{ whole.len, size });
            os.truncate(wal, @intCast(size)) catch return error.WriteFailed;
            const old = try index(s);
            const res = d.begin(5, 0, 1 << m, 'd');
            s.note("d begin on " ++ name ++ ": {?s}", .{res});
            if (!eq(res, "err Protocol")) s.violation("EMPTY recovery did not refuse: {?s}", .{res});
            d.abort();
            if (walSize(s, m) != size or !std.mem.eql(u8, &old, &try index(s))) s.violation("EMPTY the refusal changed " ++ name, .{});
            if (os.pwrite(wal, whole.ptr, whole.len, 0) != whole.len) return error.WriteFailed;
            try recoveredAll(s, d, &before);
        }
    }.run;
}

/// E3: no live handle has m1 mapped, and an outside connection empties its
/// WAL, which had a commit before t1. `numbered`: t1 is a commit on two
/// members that died before it published m1; nothing of it was copied, but
/// the WAL was not emptied by the set. Otherwise t1 is on m1 alone, failed,
/// and could not be discarded: it has no marker number, and the outside
/// connection copied it. Recovery refuses both.
fn emptiedOutside(comptime numbered: bool, comptime work: Work) fn (*Scenario) anyerror!void {
    return struct {
        fn run(s: *Scenario) anyerror!void {
            const a = try s.proc("a", .{ .env = if (numbered) &.{.{ "CWAL_KILL", "write-m1" }} else &.{
                .{ "CWAL_FAIL_TAG", "sync-wal,rollback-truncate" }, .{ "CWAL_FAIL_AT", "1" }, .{ "CWAL_FAIL_STICKY", "1" },
            } });
            const d = try s.proc("d", .{ .wait_ms = 500 });
            try fillWal(s, d, false);
            const before = View.of(d.read());
            s.note("d detaches m1: {?s}", .{d.call("away 1", .{})});
            _ = a.begin(1, 0, if (numbered) 3 else 2, 'd');
            if (numbered) _ = a.put(0, 0);
            _ = a.put(1, 0);
            s.note("t1 commit: {?s}", .{a.commit(3000)});
            a.kill();
            const rc = try workOutside(s, work);
            if (rc != c.SQLITE_OK) s.violation("HARNESS the outside work returned {d}", .{rc});
            s.note("m1's WAL: {d} bytes", .{walSize(s, 1)});
            const res = d.begin(5, 0, 2, 'd');
            s.note("d begin on m1: {?s}", .{res});
            if (!eq(res, "err Protocol")) s.violation("EMPTY recovery did not refuse: {?s}", .{res});
            d.kill();
            if (numbered) try outsideClosed(s, &before, .recovers, false);
        }
    }.run;
}

// ---------------------------------------------------------------------------
// X6: OCC progress under declared contention (#315 section 5)
// ---------------------------------------------------------------------------

/// The most failed attempts per OCC commit X6 may need on average. Correct
/// runs need 0.10 to 0.28 on Linux x86-64 (#312's prototype, which never
/// waited: 112). `occ-no-first-wait` now averages about 3 to 4, and 2.98 on
/// one CI runner, so the earlier bound of 3.0 let it through; the worst
/// single commit separates the two far better.
const x6_mean_failed_bound: f64 = 1.5;

/// The most failed attempts any one OCC commit in X6 may need. Correct runs
/// need at most 8; `occ-no-first-wait`'s worst commit needs 57 to 79.
const x6_worst_failed_bound: u64 = 25;

fn x6Next(p: *Proc, worker: usize, n: u64) void {
    const tid = 10_000 * (worker + 1) + n;
    if (worker < 2) {
        // Declared: read m0, write m1 or m2, holding R[m0] SH for 10 ms.
        p.txnHoldAsync(tid, 1, if (n % 2 == 0) 2 else 4, 10);
    } else {
        p.txnHoldAsync(tid, 0, 1, 0);
    }
}

/// X6 (#312): two declared workers each run 40 transactions that read m0
/// and write m1 or m2, holding R[m0] SH for 10 ms each; two OCC workers each
/// write m0 20 times and retry a refused attempt as a caller would, within
/// the busy timeout. Every transaction must commit, with the OCC workers'
/// failed attempts per commit under `x6_mean_failed_bound`.
fn x6(s: *Scenario) !void {
    const labels = [_][:0]const u8{ "d0", "d1", "o0", "o1" };
    var procs: [4]*Proc = undefined;
    for (&procs, labels, 0..) |*p, label, i| p.* = try s.proc(label, .{ .mode = if (i < 2) .declared else .occ, .wait_ms = 10_000, .persist = true });
    const total = [4]u64{ 40, 40, 20, 20 };
    var done: [4]u64 = @splat(0);
    var failed_attempts: u64 = 0;
    var worst: u64 = 0;
    var refused: u64 = 0;
    const start = now();
    var last = start;
    for (procs, 0..) |p, i| x6Next(p, i, 0);
    var active: usize = procs.len;
    while (active > 0) {
        if (now() - last > 30 * std.time.ns_per_s) return s.violation("X6 no reply within 30 s", .{});
        for (procs, 0..) |p, i| {
            if (done[i] == total[i] or !p.fill(1)) continue;
            last = now();
            const res = p.txnDone(15_000) orelse return s.violation("X6 {s} gave no reply", .{p.label});
            const attempts = if (std.mem.indexOf(u8, res, " a=")) |at| std.fmt.parseInt(u64, res[at + 3 ..], 10) catch 0 else 0;
            if (!isOk(res)) {
                refused += 1;
                s.note("{s} t{d}: {s}", .{ p.label, p.tid, res });
            }
            if (i >= 2) {
                failed_attempts += attempts;
                worst = @max(worst, attempts);
            }
            done[i] += 1;
            if (done[i] == total[i]) active -= 1 else x6Next(p, i, done[i]);
        }
    }
    const mean = @as(f64, @floatFromInt(failed_attempts)) / 40.0;
    s.note("X6 {d} ms: occ failed attempts {d} for 40 commits (mean {d:.2}, worst {d}), refused {d}", .{ (now() - start) / std.time.ns_per_ms, failed_attempts, mean, worst, refused });
    if (os.getenv("MW_X6") != null) std.debug.print("\nX6 [{s}]: occ failed attempts {d} for 40 commits (mean {d:.2}, worst {d}), refused {d}, {d} ms\n", .{ s.mutate, failed_attempts, mean, worst, refused, (now() - start) / std.time.ns_per_ms });
    if (refused > 0) s.violation("X6 {d} transactions did not commit within the busy timeout", .{refused});
    if (mean > x6_mean_failed_bound) s.violation("X6 occ needed {d:.2} failed attempts per commit, bound {d:.2}", .{ mean, x6_mean_failed_bound });
    if (worst > x6_worst_failed_bound) s.violation("X6 an occ commit needed {d} failed attempts, bound {d}", .{ worst, x6_worst_failed_bound });
}

// ---------------------------------------------------------------------------
// Online fence recovery under load (#314 section 4)
// ---------------------------------------------------------------------------

const crowd_writers = 62;
const crowd_readers = 6;

fn crowdLabels(comptime prefix: []const u8, comptime n: usize) [n][:0]const u8 {
    @setEvalBranchQuota(100_000);
    var out: [n][:0]const u8 = undefined;
    for (&out, 0..) |*l, i| l.* = std.fmt.comptimePrint("{s}{d}", .{ prefix, i });
    return out;
}

const writer_labels = crowdLabels("w", crowd_writers);
const reader_labels = crowdLabels("q", crowd_readers);

/// t1 w[0,1] dies at `a_kill`, leaving a commit for the fence: torn at
/// `write-m1` (m0 published, m1 not), complete at `phase2` (both published,
/// windows open). A reader `h` begins before anyone notices. If `x_kill` is
/// set, a declared writer `x` finds the dead commit first, fences it and is
/// killed at that recovery hit point. Then `crowd_writers` writers (with
/// `a` and `x`, 64 writer handles were open) run one transaction each at
/// once, every one on a footprint member, while `crowd_readers` readers
/// read: each that needs a fenced member recovers or waits for the one that
/// does. `h` then reads again from its snapshot.
fn fenceCrowd(s: *Scenario, a_kill: [:0]const u8, x_kill: ?[:0]const u8) !void {
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", a_kill }} });
    const x: ?*Proc = if (x_kill) |k| try s.proc("x", .{ .env = &.{.{ "CWAL_KILL", k }} }) else null;
    const h = try s.proc("h", .{ .role = .reader });
    var writers: [crowd_writers]*Proc = undefined;
    for (&writers, writer_labels) |*w, label| w.* = try s.proc(label, .{ .wait_ms = 60_000 });
    var readers: [crowd_readers]*Proc = undefined;
    for (&readers, reader_labels) |*r, label| r.* = try s.proc(label, .{ .role = .reader });

    _ = a.begin(1, 0, 3, 'd');
    _ = a.put(0, 0);
    _ = a.put(1, 0);
    s.note("t1 commit: {?s}", .{a.commit(3000)});
    a.kill();

    s.note("h begin: {?s}", .{h.begin(2, 0, 0, null)});
    s.note("h get m0: {?s}", .{h.get(0, 0)});

    if (x) |p| {
        s.note("x begin: {?s}", .{p.begin(3, 0, 3, 'd')});
        p.kill();
    }

    for (writers, 0..) |w, i| {
        const r: u32, const wm: u32 = switch (i % 3) {
            0 => .{ 0, 3 },
            1 => .{ 1, 4 },
            else => .{ 4, 2 },
        };
        w.txnAsync(10 + i, r, wm);
    }
    for (readers) |r| r.readAsync();
    var committed: usize = 0;
    var refused: [8]struct { name: []const u8 = "", n: usize = 0 } = @splat(.{});
    for (writers) |w| {
        const res = w.txnDone(120_000) orelse "(no reply)";
        if (isOk(res)) {
            committed += 1;
            continue;
        }
        for (&refused) |*e| {
            if (e.n == 0) {
                e.name = res[0..@min(res.len, 40)];
                e.n = 1;
                break;
            }
            if (std.mem.startsWith(u8, res, e.name)) {
                e.n += 1;
                break;
            }
        }
        // A declared writer waits up to 60 s for each member: it must not
        // be refused.
        if (s.mode == .declared) s.violation("PROGRESS t{d} refused: {s}", .{ w.tid, res });
    }
    s.note("crowd: {d}/{d} committed", .{ committed, crowd_writers });
    for (refused) |e| if (e.n != 0) s.note("  {d}x {s}", .{ e.n, e.name });
    if (committed == 0) s.violation("PROGRESS no crowd writer committed", .{});
    for (readers) |r| {
        const res = r.readDone();
        if (!isOk(res)) s.note("{s} read: {?s}", .{ r.label, res });
    }

    // `h` keeps its snapshot (or is told BusySnapshot).
    s.note("h get m1: {?s}", .{h.get(1, 0)});
    s.note("h get m0: {?s}", .{h.get(0, 0)});
    s.note("h end: {?s}", .{h.commit(15_000)});

    // Recovery completed t1 (it published both members) or dropped it.
    // m0's log: the warm-up, t1 if kept, and every third crowd writer.
    if (s.mode == .declared and committed == crowd_writers) {
        const view = readers[0].read() orelse "";
        const want_t1 = std.mem.eql(u8, a_kill, "phase2");
        var buf: [16]u8 = undefined;
        const want = std.fmt.bufPrint(&buf, "ok {d}:", .{1 + @as(usize, @intFromBool(want_t1)) + (crowd_writers + 2) / 3}) catch unreachable;
        s.note("final view: {s}", .{view});
        if (!std.mem.startsWith(u8, view, want)) s.violation("FENCE t1 {s}, but m0's log is {s}", .{ if (want_t1) "complete" else "torn", view });
    }
}

fn fenceCase(comptime a_kill: [:0]const u8, comptime x_kill: ?[:0]const u8) fn (*Scenario) anyerror!void {
    return struct {
        fn run(s: *Scenario) anyerror!void {
            return fenceCrowd(s, a_kill, x_kill);
        }
    }.run;
}

/// #485: t1 w[0,1], the first commit into m0's empty WAL (new salts), is
/// killed after publishing m0. A reader takes its cut while t1's window is
/// open (m0: the window's header, sealed with the new salts and mxFrame 0)
/// and pauses before opening its snapshots; w's begin recovers the fence
/// and rolls m0 back to an empty WAL. The reader's snapshot must then be
/// the live header itself: SQLite opens a snapshot that differs from an
/// empty WAL's header with read lock 0, which its assertions
/// (SQLITE_DEBUG) forbid, so with a different header the reader aborts.
fn fenceEmptyWal(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", "write-m1" }} });
    const q = try s.proc("q", .{ .role = .reader, .env = &.{.{ "CWAL_PAUSE", "snap" }} });
    const w = try s.proc("w", .{});

    _ = a.begin(1, 0, 3, 'd');
    _ = a.put(0, 0);
    _ = a.put(1, 0);
    s.note("t1 commit: {?s}", .{a.commit(3000)});
    a.kill();

    q.readAsync();
    const paused = q.reached("snap");
    s.note("q paused: {}", .{paused});
    if (!paused) s.violation("HARNESS the reader did not pause at its snapshot open", .{});

    const begun = w.begin(2, 0, 1, 'd');
    s.note("w begin: {?s}", .{begun});
    if (!isOk(begun)) s.violation("FENCE w's begin did not recover m0: {?s}", .{begun});
    s.note("w rollback: {?s}", .{w.call("rollback", .{})});

    q.go("snap");
    const view = q.readDone();
    s.note("q read: {?s}", .{view});
    // t1 is dropped: each member's log holds the warm-up alone.
    if (view == null or !std.mem.eql(u8, view.?, "ok 1:1000 1:1000")) s.violation("FENCE the reader's snapshot across the recovery: {?s}", .{view});
}

/// Whether the bundled SQLite has its assertions (`-Dsqlite-invariants`).
fn sqliteAsserts() bool {
    return c.sqlite3_compileoption_used("DEBUG") != 0;
}

// One-member sets (#294): a commit skips both page updates.

/// t1 w[0] pauses at phase two: published, and nothing on the page names
/// it. A reader sees t1: with no window it pins the live header, where a
/// window would have made it pin the header saved before t1.
fn o1PhaseTwoReader(s: *Scenario) !void {
    const a = try s.proc("a", .{ .env = &.{.{ "CWAL_PAUSE", "phase2" }} });
    const r = try s.proc("r", .{ .role = .reader });
    _ = a.begin(1, 0, 1, null);
    _ = a.put(0, 0);
    a.commitAsync();
    s.note("t1 at phase two: {}", .{a.reached("phase2")});
    s.note("reader: {?s}", .{r.read()});
    const n = s.views.items.len;
    if (n == 0 or s.views.items[n - 1].last[0] != 1) s.violation("WINDOW a reader did not see t1, published on the only member", .{});
    a.go("phase2");
    s.note("t1 commit: {?s}", .{a.commitDone(15_000)});
}

/// t1 w[0] is killed at `point`; t2 reads and writes m0 and commits; a
/// reader reads. Killed once its commit frame is synced but not published
/// (sync-m0), t1 leaves no commit entry, and t2's frames overwrite its
/// own, as in plain WAL; killed after publishing (phase2), it stays.
fn o2Kill(comptime point: [:0]const u8) fn (*Scenario) anyerror!void {
    return struct {
        fn run(s: *Scenario) anyerror!void {
            const a = try s.proc("a", .{ .env = &.{.{ "CWAL_KILL", point }} });
            const b = try s.proc("b", .{});
            const r = try s.proc("r", .{ .role = .reader });
            _ = a.begin(1, 0, 1, null);
            _ = a.put(0, 0);
            s.note("t1 commit: {?s}", .{a.commit(3000)});
            a.kill();
            s.note("t2 begin: {?s}", .{b.begin(2, 0, 1, null)});
            s.note("t2 get: {?s}", .{b.get(0, 0)});
            s.note("t2 put: {?s}", .{b.put(0, 0)});
            s.note("t2 commit: {?s}", .{b.commit(15_000)});
            s.note("reader: {?s}", .{r.read()});
        }
    }.run;
}

/// t1 w[0]'s commit sync fails (`tags`: also its truncation, which fences
/// m0); t2 reads and writes m0 and commits (its begin recovers a fence); a
/// reader reads. With an empty WAL the first WAL sync is the new header's.
fn o3FailedSync(comptime tags: [:0]const u8) fn (*Scenario) anyerror!void {
    return struct {
        fn run(s: *Scenario) anyerror!void {
            const a = try s.proc("a", .{ .env = &.{ .{ "CWAL_FAIL_TAG", tags }, .{ "CWAL_FAIL_AT", "2" }, .{ "CWAL_FAIL_STICKY", "1" } } });
            const b = try s.proc("b", .{});
            const r = try s.proc("r", .{ .role = .reader });
            _ = a.begin(1, 0, 1, null);
            _ = a.put(0, 0);
            s.note("t1 commit: {?s}", .{a.commit(15_000)});
            s.note("t2 begin: {?s}", .{b.begin(2, 0, 1, null)});
            s.note("t2 get: {?s}", .{b.get(0, 0)});
            s.note("t2 put: {?s}", .{b.put(0, 0)});
            s.note("t2 commit: {?s}", .{b.commit(15_000)});
            s.note("reader: {?s}", .{r.read()});
        }
    }.run;
}

/// #372: a `VACUUM` of the last member whose commit fails at the
/// `fail_at`th WAL sync (`tags`: also its truncation, which fences the
/// member) must be absent after a later commit on m0 (none in a
/// one-member crash run) and a crash. The
/// member has free pages before it, so a `VACUUM` that came back shows as
/// another free-page count. The pad's close deletes the WALs, so the
/// `VACUUM`'s first WAL sync is the new header's and its second its commit
/// frame's. `kill`: the later commit is the same process's, killed at its
/// m0 sync (`CWAL_KILL`, with `CWAL_POWERLOSS` a power loss: a single
/// writer process), and only the one sync fails; otherwise every later one
/// fails too, another process commits and then both are killed.
fn vacuumFailed(comptime tags: [:0]const u8, comptime fail_at: [:0]const u8, comptime kill: ?[:0]const u8, comptime seed: [:0]const u8) fn (*Scenario) anyerror!void {
    return struct {
        fn run(s: *Scenario) anyerror!void {
            const vm = s.members - 1;
            const p = try s.proc("pad", .{});
            s.note("pad: {?s}", .{p.call("pad {d}", .{vm})});
            _ = p.call("close", .{});
            p.kill();
            const fail_env = .{ .{ "CWAL_FAIL_TAG", tags }, .{ "CWAL_FAIL_AT", fail_at }, .{ "CWAL_FAIL_STICKY", if (kill == null) "1" else "0" } };
            const a = try s.proc("a", .{ .env = if (kill) |point| &(fail_env ++ .{ .{ "CWAL_KILL", point }, .{ "CWAL_POWERLOSS", "1" }, .{ "CWAL_SEED", seed } }) else &fail_env });
            var before_buf: [64]u8 = undefined;
            const before_reply = a.call("freelist {d}", .{vm}) orelse "";
            const before = before_buf[0..@min(before_reply.len, before_buf.len)];
            @memcpy(before, before_reply[0..before.len]);
            const free = if (std.mem.startsWith(u8, before, "ok ")) std.fmt.parseInt(u64, before[3..], 10) catch 0 else 0;
            s.note("m{d} free pages before: {d}", .{ vm, free });
            if (free == 0) s.violation("HARNESS m{d} has no free page before the VACUUM", .{vm});
            const res = a.call("vacuum {d}", .{vm});
            const vacuum_ok = isOk(res);
            s.note("vacuum: {?s}", .{res});
            // A later commit on the VACUUM's own member would overwrite its
            // frames: a one-member crash run has none.
            if (kill != null or s.members > 1) {
                const w = if (kill == null) try s.proc("b", .{}) else a;
                _ = w.begin(2, 0, 1, null);
                _ = w.put(0, 0);
                const t2 = w.commit(15_000);
                s.note("t2 commit: {?s}", .{t2});
                if (kill != null and t2 != null) s.violation("HARNESS the power-loss run was not killed", .{});
                w.kill();
            }
            a.kill();
            const r = try s.proc("after", .{});
            const after = r.call("freelist {d}", .{vm}) orelse "";
            s.note("m{d} free pages after the crash: {s}", .{ vm, after });
            if (vacuum_ok) s.violation("HARNESS the VACUUM did not fail", .{}) else if (!std.mem.eql(u8, after, before))
                s.violation("VACUUM a failed VACUUM of m{d} came back: free pages {s} -> {s}", .{ vm, before, after });
            r.kill();
        }
    }.run;
}

// ---------------------------------------------------------------------------
// Runs
// ---------------------------------------------------------------------------

const Run = struct { mode: Strategy, mutate: []const u8 = "" };

/// Run `body` without a mutation in each of `modes` (no violation allowed)
/// and once per entry of `defects` (a violation required).
fn directed(comptime title: []const u8, members: usize, body: fn (*Scenario) anyerror!void, modes: []const Strategy, defects: []const Run) !void {
    return directedWith("", title, members, body, modes, defects);
}

/// `directed` for a set of which only processes that died and a connection
/// outside the protocol used a member. The set would not open: a store's file
/// that something else wrote after a death is refused (#631, and the test
/// "#631 limits" of `database_store_file_safety_tests.zig`). What these
/// scenarios are about comes after that check, which they leave out.
fn directedOutside(comptime title: []const u8, members: usize, body: fn (*Scenario) anyerror!void, modes: []const Strategy, defects: []const Run) !void {
    return directedWith("live-unseen", title, members, body, modes, defects);
}

/// `directed` with the mutations `always` in every run.
fn directedWith(comptime always: []const u8, comptime title: []const u8, members: usize, body: fn (*Scenario) anyerror!void, modes: []const Strategy, defects: []const Run) !void {
    if (!cwal.hooks) return error.SkipZigTest;
    // Debugging aids: MW_ONLY=<title substring> runs only matching
    // scenarios; MW_KEEP=1 keeps each run's directory; MW_VERBOSE=1 prints
    // every run's events.
    if (os.getenv("MW_ONLY")) |only| {
        if (std.mem.indexOf(u8, title, std.mem.span(only)) == null) return error.SkipZigTest;
    }
    var failed: usize = 0;
    var runs: [8]Run = undefined;
    var n: usize = 0;
    for (modes) |m| {
        runs[n] = .{ .mode = m };
        n += 1;
    }
    for (defects) |d| {
        runs[n] = d;
        n += 1;
    }
    for (runs[0..n]) |run| {
        var buf: [64]u8 = undefined;
        const comma = if (always.len > 0 and run.mutate.len > 0) "," else "";
        const s = try Scenario.create(members, run.mode, try std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ always, comma, run.mutate }));
        defer s.destroy();
        try body(s);
        try s.finish();
        const mutated = run.mutate.len > 0;
        var harness = false;
        for (s.violations.items) |v| harness = harness or std.mem.startsWith(u8, v, "HARNESS");
        const pass = !harness and (if (mutated) s.violations.items.len > 0 else s.violations.items.len == 0);
        if (pass and os.getenv("MW_VERBOSE") != null) std.debug.print("\n{s} [{s} {s}]: ok, {d} violations\n{s}", .{ title, @tagName(run.mode), if (mutated) run.mutate else "none", s.violations.items.len, s.notes.items });
        if (pass) continue;
        failed += 1;
        std.debug.print("\n{s} [{s} {s}]: {s}\n", .{ title, @tagName(run.mode), if (mutated) run.mutate else "none", if (mutated) "mutation not caught" else "violations" });
        for (s.violations.items) |v| std.debug.print("  {s}\n", .{v});
        std.debug.print("  events:\n{s}", .{s.notes.items});
    }
    if (failed > 0) return error.ScenarioFailed;
}

const both: []const Strategy = &.{ .declared, .occ };
const mixed: []const Strategy = &.{.mixed};
const all_modes: []const Strategy = &.{ .declared, .occ, .mixed };

test "mw C1 write skew" {
    try directed("C1 write skew", 2, c1, both, &.{.{ .mode = .occ, .mutate = "occ-no-read-validation" }});
}

test "mw C2 read-only anomaly" {
    try directed("C2 read-only anomaly", 3, c2, both, &.{.{ .mode = .occ, .mutate = "occ-no-read-validation" }});
}

test "mw C3 failed sync" {
    try directed("C3 failed sync", 2, c3FailedSync, both, &.{
        .{ .mode = .occ, .mutate = "no-truncate-on-failure" },
        .{ .mode = .declared, .mutate = "no-truncate-on-failure" },
    });
}

test "mw C3 fenced commit, then the last close" {
    // A close undoes a failed commit of its own handle first (#892): without
    // the mutation of that rule, the other one would change nothing.
    try directed("C3 fenced close", 2, c3FencedClose, both, &.{
        .{ .mode = .declared, .mutate = "failed-commit-closed,close-ignores-fence" },
    });
}

test "mw C3 read set not fenced" {
    try directed("C3 read set not fenced", 3, c3FenceReadSet, all_modes, &.{
        .{ .mode = .mixed, .mutate = "fence-wset-only" },
        .{ .mode = .declared, .mutate = "fence-wset-only" },
    });
}

test "mw C3 dead writer read set" {
    try directed("C3 dead writer read set", 3, c3ReadIntent, all_modes, &.{
        .{ .mode = .mixed, .mutate = "no-read-intent" },
        .{ .mode = .declared, .mutate = "no-read-intent" },
    });
}

test "mw C3 dead solo commit" {
    try directed("C3 dead solo commit", 2, c3SoloDiscard, both, &.{
        .{ .mode = .occ, .mutate = "no-solo-discard" },
        .{ .mode = .declared, .mutate = "no-solo-discard" },
    });
}

test "mw D1 a death check beside a writer that claims the dead writer's slot (#304)" {
    try directed("D1 slot claim", 2, d1SlotClaim, both, &.{.{ .mode = .declared, .mutate = "no-slot-recheck" }});
}

test "mw C4 two torn commits" {
    // Declared only: two OCC writers on disjoint members refuse each other
    // at commit (each validates every member it did not write), so they
    // cannot both reach their first member's sync. See the OCC read set in
    // notes/cwal-multiwriter-engine.md.
    try directed("C4 two torn commits", 4, c4, both, &.{
        .{ .mode = .declared, .mutate = "single-newest-recovery" },
    });
}

test "mw C5 recovery rule" {
    // Without `dropped-same-pass`, the pass ends before it uses the wrong rule
    // on the older commit, and the next one finds that commit in both members.
    try directed("C5 != recovery rule", 2, c5, both, &.{
        .{ .mode = .occ, .mutate = "ne-rule,dropped-same-pass" },
        .{ .mode = .declared, .mutate = "ne-rule,dropped-same-pass" },
    });
}

test "mw C6 death without fence" {
    try directed("C6 death without fence", 2, c6Death, both, &.{
        .{ .mode = .occ, .mutate = "no-death-fence" },
        .{ .mode = .occ, .mutate = "no-death-check" },
        .{ .mode = .declared, .mutate = "no-death-fence" },
    });
}

test "mw C6 failure without fence" {
    try directed("C6 failure without fence", 2, c6Rollback, both, &.{
        .{ .mode = .occ, .mutate = "no-fence-on-rollback" },
        .{ .mode = .occ, .mutate = "ckpt-ignores-fence" },
        .{ .mode = .declared, .mutate = "no-fence-on-rollback" },
    });
}

test "mw C7 early release" {
    try directed("C7 early release", 2, c7, both, &.{
        .{ .mode = .occ, .mutate = "early-release" },
        .{ .mode = .declared, .mutate = "early-release" },
    });
}

test "mw C8 no solo window" {
    try directed("C8 no solo window", 2, c8, both, &.{
        .{ .mode = .occ, .mutate = "no-solo-window" },
        .{ .mode = .declared, .mutate = "no-solo-window" },
        // An optimistic transaction validates m1 as read-only, so its
        // commit never skips the page, mutated or not.
        .{ .mode = .declared, .mutate = "solo-skip-any" },
    });
}

test "mw O1 one member: a reader sees a commit at phase two (#294)" {
    try directed("O1 one-member reader at phase two", 1, o1PhaseTwoReader, all_modes, &.{});
}

test "mw O2 one member: a dead commit is overwritten or kept (#294)" {
    try directed("O2 one-member death before publication", 1, o2Kill("sync-m0"), all_modes, &.{});
    try directed("O2 one-member death after publication", 1, o2Kill("phase2"), all_modes, &.{});
}

test "mw O3 one member: a failed commit is truncated or fenced (#294)" {
    try directed("O3 one-member failed sync", 1, o3FailedSync("sync-wal"), all_modes, &.{});
    try directed("O3 one-member failed sync and truncation", 1, o3FailedSync("sync-wal,rollback-truncate"), all_modes, &.{});
}

test "mw V1 a failed VACUUM is absent after a crash or power loss (#372)" {
    // The second WAL sync is the VACUUM's commit frame's: without the
    // discard of its frames the VACUUM comes back after a crash. After a
    // power loss its unsynced frames are usually lost anyway, so those
    // rows check only that it is absent, under several seeds.
    const no_truncate: []const Run = &.{.{ .mode = .declared, .mutate = "no-truncate-on-failure" }};
    const declared: []const Strategy = &.{.declared};
    try directed("V1 VACUUM, header sync failed", 2, vacuumFailed("sync-wal", "1", null, ""), declared, &.{});
    try directed("V1 VACUUM, commit sync failed", 2, vacuumFailed("sync-wal", "2", null, ""), declared, no_truncate);
    try directed("V1 VACUUM, commit sync and truncation failed", 2, vacuumFailed("sync-wal,rollback-truncate", "2", null, ""), declared, &.{});
    try directed("V1 one-member VACUUM, commit sync failed", 1, vacuumFailed("sync-wal", "2", null, ""), declared, no_truncate);
    inline for (.{ "1", "2", "3" }) |seed| {
        try directed("V1 VACUUM, commit sync failed, power loss", 2, vacuumFailed("sync-wal", "2", "sync-m0", seed), declared, &.{});
        try directed("V1 one-member VACUUM, commit sync failed, power loss", 1, vacuumFailed("sync-wal", "2", "sync-m0", seed), declared, &.{});
    }
}

test "mw C9 markers" {
    try directed("C9 markers", 2, c9NoMarkers, both, &.{.{ .mode = .occ, .mutate = "no-markers" }});
}

test "mw C11 dead commit before an unmapped wal-index rebuild" {
    try directed("C11 dead commit unmapped rebuild", 2, c11DeadCommitUnmapped, both, &.{
        .{ .mode = .occ, .mutate = "no-unmapped-rebuild" },
        .{ .mode = .declared, .mutate = "no-unmapped-rebuild" },
    });
}

test "mw C10 (N2) fenced wal-index rebuild" {
    try directed("C10 fenced wal-index rebuild", 2, c10FencedRebuild, both, &.{
        .{ .mode = .occ, .mutate = "no-fenced-rebuild" },
        .{ .mode = .declared, .mutate = "no-fenced-rebuild" },
    });
}

test "mw F1 fence recovery of a torn commit, 64 writer handles" {
    try directed("F1 fence recovery (torn)", 3, fenceCase("write-m1", null), both, &.{.{ .mode = .declared, .mutate = "no-fence-recovery" }});
}

test "mw F2 fence recovery of a complete commit, 64 writer handles" {
    try directed("F2 fence recovery (complete)", 3, fenceCase("phase2", null), both, &.{.{ .mode = .declared, .mutate = "no-fence-recovery" }});
}

test "mw F3 the recovering handle dies, torn commit" {
    try directed("F3 recoverer dies at fence-begin (torn)", 3, fenceCase("write-m1", "fence-begin"), both, &.{});
    try directed("F3 recoverer dies at fence-reserved (torn)", 3, fenceCase("write-m1", "fence-reserved"), both, &.{});
    try directed("F3 recoverer dies at fence-published-m0 (torn)", 3, fenceCase("write-m1", "fence-published-m0"), both, &.{});
    try directed("F3 recoverer dies at fence-truncated-m0 (torn)", 3, fenceCase("write-m1", "fence-truncated-m0"), both, &.{});
    try directed("F3 recoverer dies at fence-member-m0 (torn)", 3, fenceCase("write-m1", "fence-member-m0"), both, &.{});
    try directed("F3 recoverer dies at fence-truncated-m1 (torn)", 3, fenceCase("write-m1", "fence-truncated-m1"), both, &.{});
}

test "mw F5 a reader's cut across fence recovery to an empty WAL (#485)" {
    // The defect shows only as SQLite's assertion: the mutation is caught
    // where the bundled SQLite has its assertions compiled in.
    const defects: []const Run = if (sqliteAsserts()) &.{.{ .mode = .declared, .mutate = "fence-empty-bump" }} else &.{};
    try directed("F5 reader cut across fence recovery to an empty WAL", 2, fenceEmptyWal, &.{.declared}, defects);
}

test "mw F4 the recovering handle dies, complete commit" {
    try directed("F4 recoverer dies at fence-begin (complete)", 3, fenceCase("phase2", "fence-begin"), both, &.{});
    try directed("F4 recoverer dies at fence-reserved (complete)", 3, fenceCase("phase2", "fence-reserved"), both, &.{});
}

test "mw N3a1 rebuild at open" {
    try directed("N3a1 rebuild at open", 2, n3a1, mixed, &.{});
}

test "mw N3a2 uninitialised header" {
    try directed("N3a2 uninitialised header", 2, n3a2, mixed, &.{.{ .mode = .mixed, .mutate = "no-rebuild-restart" }});
}

test "mw N3b torn header, occ writer dies" {
    try directed("N3b torn header (occ dies)", 2, n3bOcc, mixed, &.{.{ .mode = .mixed, .mutate = "no-rebuild-restart" }});
}

test "mw N3b torn header, declared writer dies" {
    try directed("N3b torn header (decl dies)", 2, n3bDeclared, mixed, &.{.{ .mode = .mixed, .mutate = "no-rebuild-restart" }});
}

test "mw H1 reads after a commit died between two header copies (#416)" {
    const defects: []const Run = &.{.{ .mode = .declared, .mutate = "no-attempted-heal,rebuild-forgets" }};
    try directed("H1 reader rebuilds", 3, healCase(true, true), &.{.declared}, defects);
    try directed("H1 writer rebuilds", 3, healCase(true, false), &.{.declared}, defects);
    try directed("H1 reader rebuilds, empty WAL", 3, healCase(false, true), &.{.declared}, defects);
    try directed("H1 writer rebuilds, empty WAL", 3, healCase(false, false), &.{.declared}, defects);
}

test "mw H2 reads after a single-member commit died between two header copies (#416)" {
    // A read finishes such a commit before it opens a snapshot
    // (`settledCut`), so neither older protection is needed for it any
    // more. Each still works if that one fails.
    try directed("H2 solo commit", 3, healSolo, &.{.declared}, &.{ .{ .mode = .declared, .mutate = "no-attempted-heal,solo-cut-unsettled" }, .{ .mode = .declared, .mutate = "rebuild-keeps-solo,solo-cut-unsettled" } });
}

test "mw H3 a rebuilt nBackfillAttempted left by another handle (#416)" {
    try directed("H3 the rebuilder dies", 3, healLeft(true), &.{.declared}, &.{});
    // Only `healFailedOpen` can lower it here: the rebuild is over, and the
    // commit has three members, so no cut finishes it.
    try directed("H3 the rebuilder never lowers it", 3, healLeft(false), &.{.declared}, &.{.{ .mode = .declared, .mutate = "no-attempted-heal" }});
}

test "mw H4 reads across fence recovery after a healed rebuild (#416)" {
    try directed("H4 reads across recovery", 3, healAcrossRecovery, &.{.declared}, &.{.{ .mode = .declared, .mutate = "no-attempted-heal,rebuild-forgets" }});
}

test "mw H7 reads while fence recovery waits for an outside reader (#416)" {
    try directed("H7 waiting recovery", 3, readDuringWait, &.{.declared}, &.{.{ .mode = .declared, .mutate = "fence-ckpt-held" }});
}

test "mw F6 a reader that starts while recovery puts a header back (#305)" {
    try directed("F6 late reader", 3, lateReader, &.{.declared}, &.{.{ .mode = .declared, .mutate = "rollback-one-look" }});
}

test "mw N3c a live writer's header between its copies is not torn (#565)" {
    try directed("N3c live writer resumes", 2, tornLive(.resumes), &.{.occ}, &.{.{ .mode = .occ, .mutate = "gate-torn-at-once" }});
    try directed("N3c live writer stays", 2, tornLive(.stays), &.{.occ}, &.{.{ .mode = .occ, .mutate = "gate-rebuild-no-refusal" }});
    try directed("N3c writer dies", 2, tornLive(.dies), &.{.occ}, &.{});
}

test "mw H8 a snapshot open finds a header torn after its cut (#554)" {
    try directed("H8 torn at open", 3, tornAtOpen, &.{.declared}, &.{.{ .mode = .declared, .mutate = "open-rebuilds-inside" }});
}

test "mw H5 fence recovery lowers a rebuilt nBackfillAttempted (#416)" {
    try directed("H5 recovery", 3, healRollback(false), &.{.declared}, &.{.{ .mode = .declared, .mutate = "no-attempted-rollback" }});
    try directed("H5 recovery, frames of a prepare", 3, healRollback(true), &.{.declared}, &.{.{ .mode = .declared, .mutate = "no-attempted-rollback" }});
}

test "mw H9 fence recovery cuts a dead commit from the WALs (#555)" {
    try directed("H9 dead commit", 3, deadCommitCut, &.{.declared}, &.{.{ .mode = .declared, .mutate = "dead-commit-uncut" }});
}

test "mw H6 an outside checkpoint of the torn commit keeps its value (#416)" {
    try directedOutside("H6 outside checkpoint", 3, healOutsideCheckpoint, &.{.declared}, &.{.{ .mode = .declared, .mutate = "attempted-unchecked" }});
}

test "mw K1 an outside checkpoint of a dead commit is killed (#416)" {
    inline for (.{ Header.torn, .intact, .backfilled }) |h| inline for (.{ 0, 1, 2, 3 }) |n| {
        try directedOutside(std.fmt.comptimePrint("K1 {s} header, {d} pages", .{ @tagName(h), n }), 3, killedCheckpoint(h, n), &.{.declared}, if (n == 0)
            &.{}
        else if (h == .backfilled and n < 3)
            &.{.{ .mode = .declared, .mutate = "fence-keep-backfill" }}
        else
            &.{.{ .mode = .declared, .mutate = "attempted-unchecked" }});
    };
}

test "mw K2 fence recovery beside a live checkpoint from outside (#416)" {
    try directed("K2 live checkpoint", 3, liveCheckpoint, &.{.declared}, &.{.{ .mode = .declared, .mutate = "fence-no-ckpt-lock" }});
    try directedOutside("K2 scanned checkpoint", 3, scannedCheckpoint(false), &.{.declared}, &.{.{ .mode = .declared, .mutate = "fence-no-ckpt-lock" }});
    try directedOutside("K2 scanned checkpoint, snapshot read", 3, scannedCheckpoint(true), &.{.declared}, &.{.{ .mode = .declared, .mutate = "fence-no-ckpt-lock" }});
}

test "mw K6 a wal-index made anew over a copied dead commit (#416)" {
    try directed("K6 remade index", 3, remadeIndex, &.{.declared}, &.{.{ .mode = .declared, .mutate = "rebuild-any-index" }});
}

test "mw K9 a rebuild of a wal-index made anew is killed over a dead commit (#416)" {
    const recovery: []const Run = &.{.{ .mode = .declared, .mutate = "unfinished-rebuild-trusted" }};
    const either: []const Run = &.{ .{ .mode = .declared, .mutate = "unfinished-rebuild-trusted" }, .{ .mode = .declared, .mutate = "unfinished-rebuild-read" } };
    try directed("K9 one header copy", 3, unfinishedRebuild(.one_copy, 1), &.{.declared}, recovery);
    try directed("K9 header only", 3, unfinishedRebuild(.header, 1), &.{.declared}, either);
    try directed("K9 read marks set", 3, unfinishedRebuild(.marked, 1), &.{.declared}, either);
    try directedOutside("K9 half a page, closed set", 3, halfPage(.unfinished), &.{.declared}, recovery);
    try directed("K9 limited checkpoint", 3, unfinishedRebuild(.limited, 3), &.{.declared}, either);
    try directed("K9 header only, nothing copied", 3, unfinishedRebuild(.header, 0), &.{.declared}, &.{.{ .mode = .declared, .mutate = "rebuild-no-vouch" }});
    try directed("K9 limited checkpoint, nothing copied", 3, unfinishedRebuild(.limited, 0), &.{.declared}, &.{});
}

test "mw K3 an outside checkpoint of a dead commit cut the file (#416)" {
    try directed("K3 cut file", 3, cutFile, &.{.declared}, &.{.{ .mode = .declared, .mutate = "no-cut-check" }});
}

test "mw K7 an outside checkpoint of a dead commit is killed within a page (#416)" {
    try directed("K7 half a page", 3, halfPage(.open), &.{.declared}, &.{.{ .mode = .declared, .mutate = "whole-page-only" }});
    try directedOutside("K7 half a page, closed set", 3, halfPage(.closed), &.{.declared}, &.{.{ .mode = .declared, .mutate = "whole-page-only" }});
}

test "mw K8 recovery cannot read the database file (#416)" {
    try directed("K8 failed read", 3, unreadable, &.{.declared}, &.{.{ .mode = .declared, .mutate = "read-error-differs" }});
}

test "mw K5 recovery of ordinary kills that rewrite pages unchanged (#416)" {
    @setEvalBranchQuota(10_000);
    // MW_K5=<mutations, or none>: every process runs with them, and the
    // test prints how many kills recovery refused instead of checking each
    // (notes/cwal-fence-recovery-416-qualification.md).
    const measured = os.getenv("MW_K5");
    var refused: std.EnumArray(Before, u32) = .initFill(0);
    inline for (.{ false, true }) |torn| inline for (std.enums.values(Rewrite)) |w| inline for (std.enums.values(Before)) |b| inline for (.{ false, true }) |e| {
        const title = "K5 " ++ (if (torn) "torn " else "intact ") ++ @tagName(w) ++ ", " ++ @tagName(b) ++ (if (e) ", earlier frames" else "");
        if (measured) |mutate| {
            if (!cwal.hooks) return error.SkipZigTest;
            const set = std.mem.span(mutate);
            const s = try Scenario.create(3, .declared, if (std.mem.eql(u8, set, "none")) "" else set);
            defer s.destroy();
            try killedAlone(torn, w, b, e)(s);
            const tag = if (b == .all_dead) "n opens: " else "d begin: ";
            const at = std.mem.indexOf(u8, s.notes.items, tag) orelse return error.ScenarioFailed;
            const ok = if (b == .all_dead) "ready" else "ok";
            if (!std.mem.startsWith(u8, s.notes.items[at + tag.len ..], ok)) {
                refused.getPtr(b).* += 1;
                std.debug.print("{s}: refused\n", .{title});
            }
        } else try directed(title, 3, killedAlone(torn, w, b, e), &.{.declared}, &.{});
    };
    if (measured != null) for (std.enums.values(Before)) |b| std.debug.print("K5 {s}: {d} of 16 refused\n", .{ @tagName(b), refused.get(b) });
}

test "mw S1 a read of a dead commit's window beside an outside checkpoint (#416)" {
    try directed("S1 dead window", 3, openDead, &.{.declared}, &.{.{ .mode = .declared, .mutate = "ckpt-past-cut" }});
}

test "mw S2 a read opens a finished commit's window beside an outside checkpoint (#416)" {
    try directedOutside("S2 finished window", 3, openFinished, &.{.declared}, &.{.{ .mode = .declared, .mutate = "ckpt-past-cut" }});
}

test "mw S3 a commit overtakes a read's open beside an outside checkpoint (#416)" {
    try directedOutside("S3 overtaken open", 3, openOvertaken, &.{.declared}, &.{
        .{ .mode = .declared, .mutate = "ckpt-past-cut-late" },
        .{ .mode = .declared, .mutate = "ckpt-race-skips" },
    });
}

test "mw S4 an outside checkpoint does not copy a live commit (#416)" {
    try directed("S4 live window", 3, liveWindow(.none), &.{.declared}, &.{});
    try directed("S4 live window, earlier frames", 3, liveWindow(.kept), &.{.declared}, &.{});
    try directed("S4 live window, restarted WAL", 3, liveWindow(.restarted), &.{.declared}, &.{});
}

test "mw S5 checkpoint locks of a read (#416)" {
    try directed("S5 locks", 3, openLocks, &.{.declared}, &.{.{ .mode = .declared, .mutate = "ckpt-past-cut" }});
}

test "mw P1 an outside write after a death, the survivor never wrote (#416)" {
    const defects: []const Run = &.{ .{ .mode = .declared, .mutate = "no-map-pin" }, .{ .mode = .declared, .mutate = "no-map-pin,foreign-fence-ok" } };
    try directed("P1 a writer stays", 3, outsideWriteRefused(.writer), &.{.declared}, defects);
    try directed("P1 a reader stays", 3, outsideWriteRefused(.reader), &.{.declared}, defects);
    try directed("P1 a late attach stays", 3, outsideWriteRefused(.late), &.{.declared}, defects);
}

test "mw P2 outside work on a store no live handle has mapped (#416)" {
    const fence: []const Run = &.{.{ .mode = .declared, .mutate = "foreign-fence-ok" }};
    const either: []const Run = &.{ .{ .mode = .declared, .mutate = "foreign-fence-ok" }, .{ .mode = .declared, .mutate = "foreign-read-ok" } };
    // `rollBackMember` refuses that emptied WAL as well.
    const filled: []const Run = &.{ .{ .mode = .declared, .mutate = "foreign-fence-ok,emptied-wal-trusted" }, .{ .mode = .declared, .mutate = "foreign-read-ok" } };
    try directed("P2 a write over a published part", 3, outsideUnmapped("write-m2", .write, .refuses, false), &.{.declared}, fence);
    try directed("P2 a write over an unpublished part", 3, outsideUnmapped("write-m1", .write, .recovers, false), &.{.declared}, fence);
    try directed("P2 a VACUUM over a published part", 3, outsideUnmapped("write-m2", .vacuum, .refuses, false), &.{.declared}, fence);
    try directed("P2 a close that checkpoints", 3, outsideUnmapped("write-m2", .close, .refuses, false), &.{.declared}, either);
    try directed("P2 a checkpoint that truncates", 3, outsideUnmapped("write-m2", .truncate, .refuses, false), &.{.declared}, either);
    try directed("P2 a close that checkpoints, a filled WAL", 3, outsideUnmapped("write-m2", .close, .refuses, true), &.{.declared}, filled);
    try directed("P2 a checkpoint that truncates, a filled WAL", 3, outsideUnmapped("write-m2", .truncate, .refuses, true), &.{.declared}, filled);
}

test "mw P3 outside work on a closed set with a torn commit (#416)" {
    try directed("P3 a write", 3, outsideAfterAll(.write), &.{.declared}, &.{.{ .mode = .declared, .mutate = "foreign-closed-ok,no-backfill-check,dropped-twice" }});
    // Recovery looks again after it dropped a commit (#630), and would refuse
    // what the VACUUM left at once.
    try directed("P3 a VACUUM", 3, outsideAfterAll(.vacuum), &.{.declared}, &.{.{ .mode = .declared, .mutate = "foreign-closed-ok,recovered-once" }});
}

test "mw R6 an outside checkpoint during recovery's truncation is kept out (#528)" {
    // On Windows the mutation drops no lock: closing a file leaves those of
    // other handles. Recovery takes the locks again for the pass that cuts, so
    // the mistake shows only when each pass cuts what it found (#930).
    const mutations: []const Run = if (@import("builtin").os.tag == .windows) &.{} else &.{.{ .mode = .declared, .mutate = "raw-db-file,cut-each-pass" }};
    try directed("R6 outside checkpoint at recover-truncate", 3, outsideDuringRecovery, &.{.declared}, mutations);
}

test "mw P4 a transaction makes no call on SQLite's write lock (#416)" {
    try directed("P4 write lock calls", 3, pinLocks, &.{.declared}, &.{.{ .mode = .declared, .mutate = "no-map-pin" }});
}

test "mw R1 a dead single-member commit is seen by the next begin (#416)" {
    const defects = &.{Run{ .mode = .declared, .mutate = "solo-cut-unsettled" }};
    try directed("R1 a reader reads first", 3, deadSoloCommit(.reader), &.{.declared}, defects);
    try directed("R1 a writer reads first", 3, deadSoloCommit(.writer), &.{.declared}, defects);
    try directed("R1 an optimistic transaction first", 3, deadSoloCommit(.occ), &.{.declared}, defects);
}

test "mw R2 reads beside a live single-member commit (#416)" {
    try directed("R2 live", 3, liveSoloCommit, &.{.declared}, &.{});
    try directed("R2 live and dead", 3, liveAndDeadSolo, &.{.declared}, &.{.{ .mode = .declared, .mutate = "solo-cut-unsettled" }});
}

test "mw R3 a single-member commit ends before a read asks for its writer (#416)" {
    try directed("R3 closed", 3, soloClosedBeforeQuery, both, &.{
        .{ .mode = .declared, .mutate = "solo-cut-no-recheck" },
        .{ .mode = .occ, .mutate = "solo-cut-no-recheck" },
    });
}

test "mw P5 outside work after a dead commit on an unmapped store alone (#416)" {
    // The outside connection rebuilt the wal-index, so without `settledCut`
    // the snapshot fails to open, and what follows that finishes t1 too.
    const unsettled: []const Run = &.{.{ .mode = .declared, .mutate = "solo-cut-unsettled,no-attempted-heal" }};
    inline for (.{ .read, .write, .truncate }) |work| {
        const name = "P5 a " ++ @tagName(@as(Work, work));
        try directedOutside(name, 3, soloUnmapped("phase2", work, false), &.{.declared}, &.{});
        // After the truncation the live header shows t1 (`takeCut`).
        try directedOutside(name ++ ", the connection stays", 3, soloUnmapped("phase2", work, true), &.{.declared}, if (work == .truncate) &.{} else unsettled);
    }
    try directedOutside("P5 a close", 3, soloUnmapped("phase2", .close, false), &.{.declared}, &.{});
    try directedOutside("P5 a write in place of t1", 3, soloUnmapped("write-m1", .write, false), &.{.declared}, &.{});
    try directedOutside("P5 a write in place of t1, the connection stays", 3, soloUnmapped("write-m1", .write, true), &.{.declared}, &.{});
}

test "mw E1 recovery dies after it emptied a restarted WAL, and again (#416)" {
    const forgets: []const Run = &.{.{ .mode = .declared, .mutate = "emptied-wal-unknown" }};
    // t1 published m1, or died before that with its frames written.
    inline for (.{ .{ "published", "write-m2" }, .{ "unpublished", "sync-m1" } }) |dead| {
        const published = comptime std.mem.eql(u8, dead[0], "published");
        const name = "E1 " ++ dead[0] ++ ", deaths at ";
        try directed(name ++ "fence-truncated-m1", 3, recoveredAgain(dead[1], &.{"fence-truncated-m1"}, true), both, forgets);
        // A third death at each step of the second recovery. The header is
        // already the one wanted, so that recovery does not write it.
        inline for (.{ "fence-reserved", "fence-publish-m1", "fence-truncated-m1", "fence-member-m1" }) |third|
            try directed(name ++ "fence-truncated-m1, " ++ third, 3, recoveredAgain(dead[1], &.{ "fence-truncated-m1", third }, true), &.{.declared}, &.{});
        if (!published) continue;
        // The header is back and the WAL still whole.
        try directed(name ++ "fence-published-m1", 3, recoveredAgain(dead[1], &.{"fence-published-m1"}, true), both, &.{});
        inline for (.{ "fence-reserved", "fence-truncated-m1", "fence-member-m1" }) |third|
            try directed(name ++ "fence-published-m1, " ++ third, 3, recoveredAgain(dead[1], &.{ "fence-published-m1", third }, true), &.{.declared}, &.{});
        // The second recovery finds the two header copies different, or the
        // wal-index SQLite rebuilt from the whole WAL, with t1's frames.
        try directed(name ++ "fence-header-m1, reads", 3, recoveredAgain(dead[1], &.{"fence-header-m1"}, true), both, &.{});
        inline for (.{ "fence-reserved", "fence-truncated-m1", "fence-header-m1", "fence-member-m1" }) |third|
            try directed(name ++ "fence-header-m1, " ++ third, 3, recoveredAgain(dead[1], &.{ "fence-header-m1", third }, false), &.{.declared}, &.{});
        inline for (.{ "fence-reserved", "fence-header-m1", "fence-published-m1", "fence-truncated-m1", "fence-member-m1" }) |third|
            try directed(name ++ "fence-header-m1, reads, " ++ third, 3, recoveredAgain(dead[1], &.{ "fence-header-m1", third }, true), &.{.declared}, &.{});
        try directed(name ++ "fence-member-m1, fence-member-m1", 3, recoveredAgain(dead[1], &.{ "fence-member-m1", "fence-member-m1" }, true), &.{.declared}, &.{});
    }
}

test "mw E1 a wal-index made anew from a WAL that recovery emptied (#416)" {
    // SQLite's assertions refuse a snapshot that differs from an empty WAL's
    // header; without them it reads the same.
    const edited: []const Run = if (sqliteAsserts()) &.{.{ .mode = .declared, .mutate = "empty-cut-edited" }} else &.{};
    try directed("E1 emptied WAL, m1 mapped anew", 3, emptiedUnmapped, both, edited);
}

test "mw E1 recovery of a restarted WAL dies as it lowers nBackfillAttempted (#416)" {
    inline for (.{ .{ "attempted-m1", "attempted-m1" }, .{ "attempted-m1", "fence-truncated-m1" }, .{ "fence-publish-m1", "attempted-m1" } }) |deaths|
        try directed("E1 rebuilt, deaths at " ++ deaths[0] ++ ", " ++ deaths[1], 3, recoveredAgain("hdr-m1", &.{ deaths[0], deaths[1] }, false), &.{.declared}, &.{});
}

test "mw E2 a failed commit dies after it emptied a restarted WAL (#416)" {
    try directed("E2 death in the rollback of a failed commit", 3, discardDied, both, &.{.{ .mode = .declared, .mutate = "emptied-wal-unknown" }});
    try directed("E2 the WAL header of a restart fails", 3, headerFailed, both, &.{.{ .mode = .declared, .mutate = "restart-unfinished" }});
    try directed("E2 the restart can't be finished", 3, restartFailed, both, &.{.{ .mode = .declared, .mutate = "restart-unfinished,discard-old-wal" }});
}

test "mw E3 a WAL emptied from outside is not taken for one the set emptied (#416)" {
    const trusted: []const Run = &.{.{ .mode = .declared, .mutate = "emptied-wal-trusted" }};
    try directedOutside("E3 a close, an unpublished part", 3, emptiedOutside(true, .close), &.{.declared}, trusted);
    try directedOutside("E3 a truncation, an unpublished part", 3, emptiedOutside(true, .truncate), &.{.declared}, trusted);
    try directedOutside("E3 a close, a failed commit on one member", 3, emptiedOutside(false, .close), &.{.declared}, trusted);
    try directedOutside("E3 a truncation, a failed commit on one member", 3, emptiedOutside(false, .truncate), &.{.declared}, trusted);
    const short: []const Run = &.{.{ .mode = .declared, .mutate = "short-wal-emptied" }};
    inline for (.{ 0, 1 }) |m| {
        const name = std.fmt.comptimePrint("E3 m{d} cut by hand to ", .{m});
        try directedOutside(name ++ "its header", 3, cutByHand(m, .header), &.{.declared}, short);
        try directedOutside(name ++ "one frame", 3, cutByHand(m, .one_frame), &.{.declared}, short);
    }
}

test "mw X6 occ progress under declared contention" {
    try directed("X6 occ progress", 3, x6, mixed, &.{.{ .mode = .mixed, .mutate = "occ-no-first-wait" }});
}
