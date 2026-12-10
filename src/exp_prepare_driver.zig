//! EXPERIMENT (2.0 feasibility, stage 2): driver for local durable prepared
//! transactions on CWAL. Not part of Zova; built only by
//! `zig build exp-prepare` from the experimental branch.
//!
//! A set is DIR/main.db, DIR/m1.db, DIR/m2.db (slots 0, 1, 2). Commands:
//!   create DIR [autovacuum]      fresh set with tables t, p, c in each member
//!   scenario DIR                 semantic checks in one process (PASS/FAIL)
//!   oracle DIRX DIRY WORKLOAD    WORKLOAD committed on X, prepared+committed on Y
//!   prep DIR XID WORKLOAD [keep] prepare, print "prepared", exit (or sleep)
//!   resolve DIR XID commit|abort
//!   inspect DIR [MEMBERS]        holds, counts, write probes, integrity
//!   hold DIR MS                  keep a writer open MS ms
//!   commits DIR N MASK           N declared commits on MASK, rate and p50/p99
//!   prepperf DIR N MASK          N prepare+commit cycles on MASK, timings
//!   contend DIR SECONDS          unrelated-member throughput with/without a hold
const std = @import("std");
const c = @import("sqlite_c");
const cwal = @import("cwal/cwal.zig");
const repl_state = @import("cwal/repl_state.zig");
const repl_source = @import("cwal/repl_source.zig");
const repl_history = @import("cwal/repl_history.zig");
const format = @import("replication_format.zig");

const has_prepare = @hasDecl(cwal.Conn, "prepare");
const gpa = std.heap.c_allocator;

var out_buf: [4096]u8 = undefined;
fn say(comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.bufPrint(&out_buf, fmt ++ "\n", args) catch return;
    _ = std.c.write(1, text.ptr, text.len);
}

var path_buf: [16][1024]u8 = undefined;
var path_next: usize = 0;
fn pathZ(comptime fmt: []const u8, args: anytype) [:0]const u8 {
    const buf = &path_buf[path_next % path_buf.len];
    path_next += 1;
    return std.fmt.bufPrintSentinel(buf, fmt, args, 0) catch unreachable;
}

fn sleepMs(ms: u64) void {
    _ = std.c.nanosleep(&.{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) }, null);
}

fn now() u64 {
    return cwal.monotonicNs();
}

const Set = struct {
    list: [3][:0]const u8,
    fn of(dir: []const u8) Set {
        return .{ .list = .{ own("{s}/main.db", dir), own("{s}/m1.db", dir), own("{s}/m2.db", dir) } };
    }
    fn own(comptime fmt: []const u8, dir: []const u8) [:0]const u8 {
        return std.fmt.allocPrintSentinel(gpa, fmt, .{dir}, 0) catch @panic("oom");
    }
};

var repl_on = false;

fn open(dir: []const u8, role: cwal.Role, cache_pages: i32) !*cwal.Conn {
    const set = Set.of(dir);
    const list: [3][]const u8 = .{ set.list[0], set.list[1], set.list[2] };
    return cwal.Conn.open(&list, .{ .mode = .cwal, .role = role, .cache_pages = cache_pages, .busy_timeout_ms = 200, .prepared_outcomes = true, .replication = repl_on or std.c.getenv("PREP_REPL") != null });
}

fn rawExec(db: ?*c.sqlite3, sql: [:0]const u8) !void {
    var msg: [*c]u8 = null;
    if (c.sqlite3_exec(db, sql.ptr, null, null, &msg) != c.SQLITE_OK) {
        say("sqlite error: {s}: {s}", .{ sql, if (msg != null) std.mem.span(msg) else "?" });
        if (msg != null) c.sqlite3_free(msg);
        return error.Sqlite;
    }
}

fn int(db: ?*c.sqlite3, sql: [:0]const u8) !i64 {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) {
        say("prepare error: {s}: {s}", .{ sql, std.mem.span(c.sqlite3_errmsg(db)) });
        return error.Sqlite;
    }
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.Sqlite;
    return c.sqlite3_column_int64(stmt, 0);
}

fn createSet(dir: []const u8, autovacuum: bool) !void {
    const set = Set.of(dir);
    for (set.list) |path| {
        const z = path;
        _ = std.c.unlink(z);
        _ = std.c.unlink(pathZ("{s}-wal", .{path}));
        _ = std.c.unlink(pathZ("{s}-shm", .{path}));
        _ = std.c.unlink(pathZ("{s}-cwal-snap", .{path}));
        var db: ?*c.sqlite3 = null;
        defer _ = c.sqlite3_close(db);
        if (c.sqlite3_open_v2(z.ptr, &db, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, null) != c.SQLITE_OK) return error.Sqlite;
        if (autovacuum) try rawExec(db, "pragma auto_vacuum=full");
        try rawExec(db, "pragma journal_mode=wal; create table t(k integer primary key, v blob, n integer); create index t_n on t(n);" ++
            "create table p(id integer primary key); create table c(id integer primary key, pid integer references p(id) deferrable initially deferred);" ++
            "with recursive s(i) as (select 1 union all select i+1 from s where i<2000) insert into t select i, cast(printf('%0200d', i * 7919) as blob), i % 97 from s;" ++
            "insert into p select k from t where k <= 100;");
    }
    for (0..8) |k| _ = std.c.unlink(pathZ("{s}-cwal-prep-{d}", .{ set.list[0], k }));
    // The markers table appears at the first CWAL open.
    const conn = try open(dir, .writer, 0);
    conn.close();
}

fn schema(m: usize) []const u8 {
    return switch (m) {
        0 => "main",
        1 => "m1",
        else => "m2",
    };
}

/// Run WORKLOAD's statements on the members of `mask` inside the open
/// transaction. Deterministic: randomblob is replaced by zeroblob-derived
/// values so X and Y write identical bytes.
fn workload(conn: *cwal.Conn, name: []const u8, mask: u32) !void {
    for (0..3) |m| {
        if (mask & (@as(u32, 1) << @intCast(m)) == 0) continue;
        const s = schema(m);
        if (std.mem.eql(u8, name, "basic")) {
            try conn.exec(pathZ("insert into {s}.t select k + 100000, cast(printf('%0200d', k) as blob), k % 97 from {s}.t where k <= 200", .{ s, s }));
        } else if (std.mem.eql(u8, name, "big")) {
            // Spills (small cache), overflow pages, frees and reuse.
            try conn.exec(pathZ("insert into {s}.t select k + 200000, cast(printf('%04000d', k) as blob), k % 13 from {s}.t where k <= 1500", .{ s, s }));
            try conn.exec(pathZ("delete from {s}.t where k % 3 = 0 and k < 2000", .{s}));
            try conn.exec(pathZ("update {s}.t set v = cast(printf('%0300d', k) as blob), n = n + 1 where k % 5 = 1", .{s}));
        } else if (std.mem.eql(u8, name, "savepoint")) {
            try conn.exec(pathZ("savepoint a; insert into {s}.t select k + 300000, cast(printf('%01000d', k) as blob), 1 from {s}.t where k <= 500; rollback to a;" ++
                "insert into {s}.t select k + 400000, cast(printf('%0100d', k) as blob), 2 from {s}.t where k <= 300; savepoint b; delete from {s}.t where k < 50; release b; release a", .{ s, s, s, s, s }));
        } else if (std.mem.eql(u8, name, "fk")) {
            // Child before parent: valid only at commit (deferred).
            try conn.exec(pathZ("insert into {s}.c values (1, 5000); insert into {s}.p values (5000)", .{ s, s }));
        } else if (std.mem.eql(u8, name, "fkbad")) {
            try conn.exec(pathZ("insert into {s}.c values (2, 9999)", .{s}));
        } else if (std.mem.eql(u8, name, "shrink")) {
            try conn.exec(pathZ("delete from {s}.t where k > 100", .{s}));
        } else if (std.mem.eql(u8, name, "schema")) {
            try conn.exec(pathZ("create table {s}.extra(a, b); create index {s}.extra_a on extra(a); insert into {s}.extra values (1, 2)", .{ s, s, s }));
        } else return error.UnknownWorkload;
    }
}

fn pragmaFk(conn: *cwal.Conn) !void {
    try rawExec(conn.db, "pragma foreign_keys=on");
}

fn fileEq(a: [:0]const u8, b: [:0]const u8) !bool {
    const fa = std.c.open(a, .{}, @as(std.c.mode_t, 0));
    const fb = std.c.open(b, .{}, @as(std.c.mode_t, 0));
    defer _ = std.c.close(fa);
    defer _ = std.c.close(fb);
    var ba: [65536]u8 = undefined;
    var bb: [65536]u8 = undefined;
    var off: i64 = 0;
    while (true) {
        const na = std.c.pread(fa, &ba, ba.len, off);
        const nb = std.c.pread(fb, &bb, bb.len, off);
        if (na != nb) return false;
        if (na <= 0) return true;
        if (!std.mem.eql(u8, ba[0..@intCast(na)], bb[0..@intCast(nb)])) {
            for (0..@intCast(na)) |i| {
                if (ba[i] != bb[i]) {
                    say("  first difference at byte {d} (page {d}, offset {d})", .{ off + @as(i64, @intCast(i)), @divFloor(off + @as(i64, @intCast(i)), 4096) + 1, @mod(off + @as(i64, @intCast(i)), 4096) });
                    break;
                }
            }
            return false;
        }
        off += na;
    }
}

fn integrity(conn: *cwal.Conn) ![]const u8 {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(conn.db, "pragma integrity_check", -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.Sqlite;
    const text = std.mem.span(c.sqlite3_column_text(stmt, 0));
    return if (std.mem.eql(u8, text, "ok")) "ok" else "BAD";
}

/// A logical digest of every member: per table, count and a hash of the
/// ordered rows.
fn digest(conn: *cwal.Conn) !u64 {
    return digestDb(conn.db);
}

fn digestDb(db: ?*c.sqlite3) !u64 {
    const conn = struct { db: ?*c.sqlite3 }{ .db = db };
    var h = std.hash.Wyhash.init(0);
    for (0..3) |m| {
        const s = schema(m);
        for ([_][]const u8{ "t", "p", "c" }) |tbl| {
            var stmt: ?*c.sqlite3_stmt = null;
            const sql = pathZ("select * from {s}.{s} order by 1", .{ s, tbl });
            if (c.sqlite3_prepare_v2(conn.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
            defer _ = c.sqlite3_finalize(stmt);
            while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
                for (0..@intCast(c.sqlite3_column_count(stmt))) |col| {
                    const ci: c_int = @intCast(col);
                    const n: usize = @intCast(c.sqlite3_column_bytes(stmt, ci));
                    const p = c.sqlite3_column_blob(stmt, ci);
                    if (p != null) h.update(@as([*]const u8, @ptrCast(p))[0..n]);
                    h.update(&[_]u8{@intCast(c.sqlite3_column_type(stmt, ci))});
                }
            }
        }
        var stmt: ?*c.sqlite3_stmt = null;
        const sql = pathZ("select count(*) from {s}.sqlite_schema", .{s});
        if (c.sqlite3_prepare_v2(conn.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_step(stmt);
        h.update(std.mem.asBytes(&c.sqlite3_column_int64(stmt, 0)));
    }
    return h.final();
}

fn checkpointAll(conn: *cwal.Conn) !void {
    for (0..3) |m| _ = try conn.checkpointMemberMode(m, c.SQLITE_CHECKPOINT_TRUNCATE);
}

var fails: usize = 0;
fn check(ok: bool, comptime what: []const u8, args: anytype) void {
    if (!ok) fails += 1;
    if (ok) say("PASS " ++ what, args) else say("FAIL " ++ what, args);
}

fn oracle(dx: []const u8, dy: []const u8, wl: []const u8) !void {
    if (!has_prepare) return error.NoPrepare;
    const autovacuum = std.mem.eql(u8, wl, "shrink");
    try createSet(dx, autovacuum);
    try createSet(dy, autovacuum);
    const mask: u32 = 0b011;
    const small_cache: i32 = if (std.mem.eql(u8, wl, "big")) 20 else 0;
    // X: an ordinary commit.
    {
        const x = try open(dx, .writer, small_cache);
        defer x.close();
        try pragmaFk(x);
        try x.beginDeclared(0, mask);
        try workload(x, wl, mask);
        try x.commit();
        try checkpointAll(x);
    }
    // Y: prepared, then committed from another handle.
    var pages_before: [3]i64 = undefined;
    var t_prep: u64 = 0;
    var timing: cwal.PrepTiming = .{};
    {
        const y = try open(dy, .writer, small_cache);
        defer y.close();
        try pragmaFk(y);
        for (0..3) |m| pages_before[m] = try int(y.db, pathZ("pragma {s}.page_count", .{schema(m)}));
        try y.beginDeclared(0, mask);
        try workload(y, wl, mask);
        const t0 = now();
        try y.prepare(42);
        t_prep = now() - t0;
        timing = y.prep_timing;
        // The preparing connection itself sees the state before.
        var same = true;
        for (0..3) |m| {
            if (try int(y.db, pathZ("pragma {s}.page_count", .{schema(m)})) != pages_before[m]) same = false;
        }
        check(same, "oracle {s}: preparing connection sees the old page counts after prepare", .{wl});
    }
    {
        const r = try open(dy, .writer, 0);
        defer r.close();
        var rt: cwal.Conn.ResolveTiming = .{};
        const did = try r.resolvePrepared(42, true, &rt);
        check(did and rt.applied, "oracle {s}: resolved from a second handle (apply {d} us, release {d} us)", .{ wl, rt.apply_ns / 1000, rt.release_ns / 1000 });
        try checkpointAll(r);
    }
    say("  prepare {d} us: capture {d} us, sidecar {d} us ({d} bytes, {d} pages, {d} frames read), rollback {d} us, install {d} us", .{ t_prep / 1000, timing.capture_ns / 1000, timing.sidecar_ns / 1000, timing.sidecar_bytes, timing.pages, timing.frames_read, timing.rollback_ns / 1000, timing.install_ns / 1000 });
    const x = try open(dx, .reader, 0);
    defer x.close();
    const y = try open(dy, .reader, 0);
    defer y.close();
    try x.beginRead(0b111);
    try y.beginRead(0b111);
    const dgx = try digest(x);
    const dgy = try digest(y);
    const ix = try integrity(x);
    const iy = try integrity(y);
    x.rollbackOpen();
    y.rollbackOpen();
    check(dgx == dgy, "oracle {s}: logical contents equal ({x} vs {x})", .{ wl, dgx, dgy });
    check(std.mem.eql(u8, ix, "ok") and std.mem.eql(u8, iy, "ok"), "oracle {s}: integrity {s}/{s}", .{ wl, ix, iy });
    for (Set.of(dx).list, Set.of(dy).list, 0..) |a, b, m| {
        const eq = try fileEq(a, b);
        check(eq, "oracle {s}: member {d} file byte-identical after TRUNCATE checkpoint", .{ wl, m });
    }
}

fn count(conn: *cwal.Conn, m: usize) !i64 {
    return int(conn.db, pathZ("select count(*) from {s}.t", .{schema(m)}));
}

fn scenario(dir: []const u8) !void {
    if (!has_prepare) return error.NoPrepare;
    try createSet(dir, false);
    const a = try open(dir, .writer, 0);
    defer a.close();
    const b = try open(dir, .writer, 0);
    defer b.close();
    const rd = try open(dir, .reader, 0);
    defer rd.close();
    const base0 = try count(rd, 0);
    const base1 = try count(rd, 1);

    // An OCC transaction that read every member before the prepare.
    try b.beginOcc();
    _ = try count(b, 0);

    try a.beginDeclared(0b100, 0b011);
    try workload(a, "basic", 0b011);
    _ = try count(a, 2);
    try a.prepare(7);
    check(true, "prepare 7 on members 0,1 (read member 2)", .{});
    check(try count(rd, 0) == base0 and try count(rd, 1) == base1, "reader sees neither member's prepared rows", .{});
    check(try count(a, 0) == base0, "the preparing handle sees the old state", .{});
    const holds = a.holdsNow();
    var found = false;
    for (holds) |h| {
        if (h.state == 2 and h.xid == 7 and h.wmask == 0b011 and h.rmask == 0b100) found = true;
    }
    check(found, "hold installed: wmask 011, rmask 100", .{});

    // The OCC transaction that began before: writing a held member fails,
    // and its later write to an unheld, unread member is still refused
    // only if validation says so.
    const occ_write = b.exec("insert into main.t values (900001, x'00', 0)");
    check(if (occ_write) |_| false else |e| e == error.Busy or e == error.Conflict, "OCC write to held member 0 refused ({any})", .{occ_write});
    b.rollbackOpen();

    // Conflicting writes refused, unrelated member writable, reads fine.
    const t0 = now();
    const r1 = b.beginDeclared(0, 0b001);
    const refuse_us = (now() - t0) / 1000;
    check(if (r1) |_| false else |e| e == error.Busy, "declared write on held member 0 refused ({any}, {d} us)", .{ r1, refuse_us });
    if (r1) |_| b.rollbackOpen() else |_| {}
    const r2 = b.beginDeclared(0, 0b100);
    check(if (r2) |_| false else |e| e == error.Busy, "declared write on read-held member 2 refused ({any})", .{r2});
    if (r2) |_| b.rollbackOpen() else |_| {}
    const r3 = b.exec("insert into m1.t values (900002, x'00', 0)");
    check(if (r3) |_| false else |_| true, "statement write on held member 1 refused ({any})", .{r3});
    try b.beginRead(0b111);
    check(try count(b, 0) == base0, "reader transaction on held members works", .{});
    b.rollbackOpen();
    try b.beginOcc();
    _ = try count(b, 2);
    b.rollbackOpen();

    // A second prepare overlapping only in read members.
    try b.beginDeclared(0b100, 0b000);
    b.rollbackOpen();

    // Checkpoints of held members run.
    const ck = try a.checkpointMemberMode(0, c.SQLITE_CHECKPOINT_TRUNCATE);
    check(ck.ran, "TRUNCATE checkpoint of held member 0 ran", .{});
    const ck1 = try a.checkpointMemberMode(1, c.SQLITE_CHECKPOINT_PASSIVE);
    check(ck1.ran, "PASSIVE checkpoint of held member 1 ran", .{});

    // Resolve from the other handle; again (idempotent).
    try a.exec("select 1");
    const did = try b.resolvePrepared(7, true, null);
    check(did, "commit resolved from another handle", .{});
    const again = try b.resolvePrepared(7, true, null);
    check(!again, "a second commit of 7 is a no-op", .{});
    const abort_after = try a.resolvePrepared(7, false, null);
    check(!abort_after, "an abort after the commit is a no-op", .{});
    check(try count(rd, 0) == base0 + 200 and try count(rd, 1) == base1 + 200, "reader sees both members' rows after the commit", .{});
    check(try count(a, 0) == base0 + 200, "the preparing handle sees the commit", .{});
    try b.beginDeclared(0, 0b101);
    try b.exec("insert into main.t values (900003, x'00', 0)");
    try b.exec("insert into m2.t values (900003, x'00', 0)");
    try b.commit();
    check(true, "members writable after resolution", .{});
    try rd.beginRead(0b111);
    check(std.mem.eql(u8, try integrity(rd), "ok"), "integrity ok", .{});
    rd.rollbackOpen();

    // Abort path.
    try a.beginDeclared(0, 0b010);
    try a.exec("insert into m1.t select k + 600000, cast(printf('%0200d', k) as blob), 3 from m1.t where k <= 300");
    try a.prepare(8);
    const n1 = try count(rd, 1);
    check(try b.resolvePrepared(8, false, null), "abort of 8 resolved", .{});
    check(try count(rd, 1) == n1, "aborted rows never appear", .{});
    try b.beginDeclared(0, 0b010);
    try b.exec("insert into m1.t values (900004, x'00', 0)");
    try b.commit();
    check(true, "member 1 writable after abort", .{});

    // Deferred FK violation: the prepare fails like a commit, no hold.
    try pragmaFk(a);
    try a.beginDeclared(0, 0b001);
    try workload(a, "fkbad", 0b001);
    const bad = a.prepare(9);
    check(if (bad) |_| false else |_| true, "prepare of a deferred-FK violation refused ({any})", .{bad});
    a.rollbackOpen();
    check(a.findHold(9) == null, "no hold for the refused prepare", .{});
    // Overlapping read holds: two prepares reading member 2.
    try a.beginDeclared(0b100, 0b001);
    try a.exec("insert into main.t values (900010, x'00', 0)");
    _ = try count(a, 2);
    try a.prepare(10);
    try b.beginDeclared(0b100, 0b010);
    try b.exec("insert into m1.t values (900011, x'00', 0)");
    _ = try count(b, 2);
    try b.prepare(11);
    check(true, "two prepares share read member 2", .{});
    check(try a.resolvePrepared(10, true, null) and try a.resolvePrepared(11, true, null), "both commit", .{});
    try rd.beginRead(0b111);
    check(std.mem.eql(u8, try integrity(rd), "ok"), "integrity ok at the end", .{});
    rd.rollbackOpen();
    say("scenario: {d} failures; refusals counted {d}", .{ fails, a.stats.prep_refusals + b.stats.prep_refusals });
}

fn prepCmd(dir: []const u8, xid: u64, wl: []const u8, keep_ms: u64) !void {
    const a = try open(dir, .writer, 0);
    defer a.close();
    const mask: u32 = if (std.c.getenv("PREP_MASK")) |m| try std.fmt.parseInt(u32, std.mem.span(m), 2) else 0b011;
    try a.beginDeclared(0, mask);
    try workload(a, wl, mask);
    try a.prepare(xid);
    say("prepared {d}", .{xid});
    if (keep_ms > 0) sleepMs(keep_ms);
}

fn resolveCmd(dir: []const u8, xid: u64, do_commit: bool) !void {
    const a = try open(dir, .writer, 0);
    defer a.close();
    const r = try a.resolveOutcome(xid, do_commit, null);
    say("resolve {d} {s}: outcome={s} recorded={}", .{ xid, if (do_commit) "commit" else "abort", @tagName(r.outcome), r.recorded });
}

fn forgetCmd(dir: []const u8, xid: u64) !void {
    const a = try open(dir, .writer, 0);
    defer a.close();
    const did = try a.forgetOutcome(xid);
    say("forget {d}: {}", .{ xid, did });
}

fn outcomeCmd(dir: []const u8, xid: u64) !void {
    const a = try open(dir, .writer, 0);
    defer a.close();
    say("outcome {d}: {s} held={}", .{ xid, @tagName(try a.lookupOutcome(xid)), a.findHold(xid) != null });
}

fn expectRes(r: cwal.Conn.Resolution, o: cwal.Conn.Outcome, rec: bool, comptime what: []const u8) void {
    check(r.outcome == o and r.recorded == rec, what ++ " (got {s} recorded={})", .{ @tagName(r.outcome), r.recorded });
}

/// Round 2: recorded outcomes, idempotent retries, conflicting decisions,
/// the abort guard, forgetting and xid reuse.
fn copyFile(from: [:0]const u8, to: [:0]const u8) !void {
    const fa = std.c.open(from, .{}, @as(std.c.mode_t, 0));
    if (fa < 0) return error.Io;
    defer _ = std.c.close(fa);
    const fb = std.c.open(to, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    if (fb < 0) return error.Io;
    defer _ = std.c.close(fb);
    var buf: [65536]u8 = undefined;
    var off: i64 = 0;
    while (true) {
        const n = std.c.pread(fa, &buf, buf.len, off);
        if (n <= 0) break;
        _ = std.c.pwrite(fb, &buf, @intCast(n), off);
        off += n;
    }
}

/// Replay envelopes 1..durable_k onto the origin copies `<member>.origin`.
/// Returns per member the page records written.
fn replayHistory(conn: *cwal.Conn, set: Set) ![3]u64 {
    const r = conn.repl.?;
    _ = try r.lock(true);
    const last = r.state.durable_k;
    const hid = r.state.history_id;
    r.unlock();
    var n: [3]u64 = @splat(0);
    var fds: [3]c_int = undefined;
    for (0..3) |m| {
        fds[m] = std.c.open(pathZ("{s}.origin", .{set.list[m]}), .{ .ACCMODE = .RDWR }, @as(std.c.mode_t, 0));
        if (fds[m] < 0) return error.Io;
    }
    defer for (fds) |fd| {
        _ = std.c.close(fd);
    };
    // Control: skip the first slot-0 page of the last envelope that has one.
    var drop_k: u64 = 0;
    if (std.c.getenv("REPLAY_DROP") != null) {
        var j: u64 = 1;
        while (j <= last) : (j += 1) {
            const bytes = try repl_history.readEnvelope(r, gpa, hid, j);
            defer gpa.free(bytes);
            var it = (try format.decode(bytes)).entries();
            while (it.next()) |e| if (e.slot == 0 and e.page_count != 0) {
                drop_k = j;
            };
        }
    }
    var dropped = false;
    var k: u64 = 1;
    while (k <= last) : (k += 1) {
        const bytes = try repl_history.readEnvelope(r, gpa, hid, k);
        defer gpa.free(bytes);
        const view = try format.decode(bytes);
        var entries = view.entries();
        while (entries.next()) |e| {
            const fd = fds[e.slot];
            var pages = e.pages();
            while (pages.next()) |pg| {
                if (k == drop_k and !dropped and e.slot == 0) {
                    dropped = true;
                    continue;
                }
                _ = std.c.pwrite(fd, pg.image.ptr, pg.image.len, @as(i64, pg.pgno - 1) * e.page_size);
                n[e.slot] += 1;
            }
            _ = std.c.ftruncate(fd, @as(i64, e.db_pages) * e.page_size);
        }
    }
    return n;
}

fn replCutCmd(dir: []const u8) !void {
    repl_on = true;
    const b = try open(dir, .writer, 0);
    defer b.close();
    const k = try b.replCut();
    showSeen(b, "second handle after its cut");
    say("  second handle cut k={d}", .{k});
}

/// Open a replication-enabled writer handle (its open reconciles every
/// stream from the live wal-index headers), show the streams, close.
fn replOpen(dir: []const u8) !void {
    repl_on = true;
    const b = try open(dir, .writer, 0);
    defer b.close();
    showSeen(b, "second handle after open");
}

fn seenOf(conn: *cwal.Conn, m: usize) struct { seen: u32, copied: u32 } {
    const r = conn.repl.?;
    const v = @atomicLoad(u64, &r.shared.seen[m], .seq_cst);
    _ = r.lock(true) catch {};
    defer r.unlock();
    return .{ .seen = @truncate(v), .copied = r.member(m).frame };
}

fn showSeen(conn: *cwal.Conn, comptime what: []const u8) void {
    var line: [256]u8 = undefined;
    var w: usize = 0;
    for (0..3) |m| {
        const x = seenOf(conn, m);
        const live = if (conn.member_db[m]) |f| cwal.walMx(f) else 0;
        const out: []const u8 = std.fmt.bufPrint(line[w..], " m{d}: seen={d} copied={d} live={d};", .{ m, x.seen, x.copied, live }) catch "";
        w += out.len;
    }
    const st = conn.replStatus() catch null;
    say("  [{s}]{s} copy_lag={d} B", .{ what, line[0..w], if (st) |s0| s0.copy_lag_bytes else 0 });
}

/// Round 2 (X1): a prepare on a replication-enabled set. Do the
/// prepare's frames (later rolled back) reach the archive, `seen`, or the
/// gate? The archive replayed onto the origin copies must equal the set.
fn replprep(dir: []const u8, how: []const u8) !void {
    try createSet(dir, false);
    const set = Set.of(dir);
    for (set.list) |p| try copyFile(p, pathZ("{s}.origin", .{p}));
    const lag_limit: u64 = if (std.c.getenv("REPL_LAG_LIMIT")) |v| std.fmt.parseInt(u64, std.mem.span(v), 10) catch 0 else 0;
    try repl_state.File.create(set.list[0], &.{ .history_id = @splat(7), .copy_lag_limit_bytes = lag_limit });
    repl_on = true;
    const a = try open(dir, .writer, 0);
    var closed = false;
    defer if (!closed) a.close();
    for (0..3) |m| check(seenOf(a, m).copied == 0, "stream {d} starts at frame 0 (origin = database file)", .{m});
    try a.beginDeclared(0, 0b111);
    for (0..3) |m| try a.exec(pathZ("insert into {s}.t values (500001, x'01', 1)", .{schema(m)}));
    try a.commit();
    _ = try a.replCut();
    showSeen(a, "after commit + cut");
    try a.beginDeclared(0, 0b011);
    try workload(a, "big", 0b011);
    try a.prepare(40);
    showSeen(a, "after prepare (hidden commit rolled back)");
    const k = try a.replCut();
    showSeen(a, "after cut");
    say("  cut k={d}", .{k});
    const ck = try a.checkpointMemberMode(0, c.SQLITE_CHECKPOINT_TRUNCATE);
    say("  TRUNCATE checkpoint of member 0 while prepared: ran={}", .{ck.ran});
    const r = try a.resolveOutcome(40, std.mem.eql(u8, how, "commit"), null);
    say("  resolve {s}: {s}", .{ how, @tagName(r.outcome) });
    showSeen(a, "after resolve");
    // Different pages afterwards, so a stale prepared image would show.
    try a.beginDeclared(0, 0b011);
    for (0..2) |m| try a.exec(pathZ("update {s}.t set v = x'02', n = n + 1000 where k % 11 = 0", .{schema(m)}));
    try a.commit();
    _ = try a.replCut();
    showSeen(a, "after a later commit + cut");
    var ran: [3]bool = undefined;
    for (0..3) |m| ran[m] = (try a.checkpointMemberMode(m, c.SQLITE_CHECKPOINT_TRUNCATE)).ran;
    say("  TRUNCATE checkpoints at the end: {any}", .{ran});
    const st = (try a.replStatus()).?;
    check(st.invalidation == null, "history not invalidated ({any})", .{st.invalidation});
    if (st.invalidation != null) return;
    _ = try a.replCut();
    try a.beginRead(0b111);
    const live_digest = try digest(a);
    a.rollbackOpen();
    const recs = try replayHistory(a, set);
    a.close();
    closed = true;
    var db: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(db);
    if (c.sqlite3_open_v2(pathZ("{s}.origin", .{set.list[0]}), &db, c.SQLITE_OPEN_READWRITE, null) != c.SQLITE_OK) return error.Sqlite;
    try rawExec(db, pathZ("attach '{s}.origin' as m1; attach '{s}.origin' as m2", .{ set.list[1], set.list[2] }));
    const replay_digest = try digestDb(db);
    var ic: ?*c.sqlite3_stmt = null;
    _ = c.sqlite3_prepare_v2(db, "pragma integrity_check", -1, &ic, null);
    _ = c.sqlite3_step(ic);
    const ok = std.mem.eql(u8, std.mem.span(c.sqlite3_column_text(ic, 0)), "ok");
    _ = c.sqlite3_finalize(ic);
    say("  envelope page records replayed per member: {any}", .{recs});
    const want: i64 = if (std.mem.eql(u8, how, "commit")) 1 else 2;
    const got = int(db, "select coalesce((select outcome from main._zova_cwal_outcome where xid = 40), 0)") catch -1;
    check(got == want, "the outcome row replicated: replica says {d}, expected {d}", .{ got, want });
    check(ok, "replayed origin + archives: integrity ok", .{});
    check(replay_digest == live_digest, "replayed archives equal the live set ({x} vs {x})", .{ replay_digest, live_digest });
    say("replprep {s}: {d} failures", .{ how, fails });
}

fn digestMember(conn: *cwal.Conn, m: usize) !u64 {
    var h = std.hash.Wyhash.init(0);
    const s = schema(m);
    for ([_][]const u8{ "t", "p", "c" }) |tbl| {
        var stmt: ?*c.sqlite3_stmt = null;
        const sql = pathZ("select * from {s}.{s} order by 1", .{ s, tbl });
        if (c.sqlite3_prepare_v2(conn.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
        defer _ = c.sqlite3_finalize(stmt);
        while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
            for (0..@intCast(c.sqlite3_column_count(stmt))) |col| {
                const ci: c_int = @intCast(col);
                const n: usize = @intCast(c.sqlite3_column_bytes(stmt, ci));
                const ptr = c.sqlite3_column_blob(stmt, ci);
                if (ptr != null) h.update(@as([*]const u8, @ptrCast(ptr))[0..n]);
            }
        }
    }
    return h.final();
}

/// Round 2 (X2): promotion before hold reconstruction. S prepares xid 60
/// on W = PREP_MASK and is copied to T (files at a checkpointed state +
/// the sidecar: a standby's files at the cut that carries the prepare
/// record, plus the record). On T a "promotion commit" writes member P
/// (`PROMO_MEMBER`) while no hold exists yet; then T rebuilds the hold
/// from the sidecar and resolves COMMIT. S resolves COMMIT too. The W
/// members must agree and T must keep its promotion write.
fn promosim(dir: []const u8, p_member: usize) !void {
    const w: u32 = if (std.c.getenv("PREP_MASK")) |m| try std.fmt.parseInt(u32, std.mem.span(m), 2) else 0b011;
    const sdir = Set.own("{s}/S", dir);
    const tdir = Set.own("{s}/T", dir);
    _ = std.c.mkdir(sdir, 0o755);
    _ = std.c.mkdir(tdir, 0o755);
    try createSet(sdir, false);
    const ss = Set.of(sdir);
    const ts = Set.of(tdir);
    {
        const a = try open(sdir, .writer, 0);
        defer a.close();
        try a.beginDeclared(0, w);
        try workload(a, "big", w);
        try a.prepare(60);
        for (0..3) |m| _ = try a.checkpointMemberMode(m, c.SQLITE_CHECKPOINT_TRUNCATE);
    }
    var hold_idx: ?usize = null;
    for (0..8) |i| {
        if (std.c.access(pathZ("{s}-cwal-prep-{d}", .{ ss.list[0], i }), 0) == 0) hold_idx = i;
    }
    const hi = hold_idx orelse return error.NoSidecar;
    for (0..3) |m| try copyFile(ss.list[m], ts.list[m]);
    const side_t = try std.fmt.allocPrintSentinel(gpa, "{s}-cwal-prep-{d}", .{ ts.list[0], hi }, 0);
    const aside = Set.own("{s}/sidecar.aside", dir);
    try copyFile(pathZ("{s}-cwal-prep-{d}", .{ ss.list[0], hi }), aside);
    // T: promotion's commit, before any hold exists on T.
    var promo_digest: u64 = 0;
    {
        const t = try open(tdir, .writer, 0);
        defer t.close();
        const sp = schema(p_member);
        try t.beginDeclared(0, @as(u32, 1) << @intCast(p_member));
        // Like rewriting stored paths: longer rows (page splits, a new page).
        try t.exec(pathZ("update {s}.t set v = cast(printf('%0600d', k) as blob) where k between 1001 and 1060", .{sp}));
        try t.exec(pathZ("insert into {s}.p values (900001), (900002)", .{sp}));
        // PROMO_ALLOC: the promotion grows a table untouched by the
        // prepare, so both allocate pages at the end of the file.
        if (std.c.getenv("PROMO_ALLOC") != null) try t.exec(pathZ("insert into {s}.c select k + 800000, null from {s}.t where k <= 1500", .{ sp, sp }));
        try t.commit();
        try t.beginRead(0b111);
        promo_digest = try digestMember(t, p_member);
        t.rollbackOpen();
    }
    try copyFile(aside, side_t);
    // T: the first open rebuilds the hold; resolve COMMIT.
    var t_dig: [3]u64 = undefined;
    var t_ok: []const u8 = "";
    var t_rows: i64 = 0;
    {
        const t = try open(tdir, .writer, 0);
        defer t.close();
        check(t.findHold(60) != null, "T rebuilt the hold from the sidecar", .{});
        const r = try t.resolveOutcome(60, true, null);
        say("  T resolve: {s} recorded={}", .{ @tagName(r.outcome), r.recorded });
        try t.beginRead(0b111);
        for (0..3) |m| t_dig[m] = try digestMember(t, m);
        t_ok = try integrity(t);
        t_rows = try int(t.db, pathZ("select count(*) from {s}.p where id >= 900001", .{schema(p_member)}));
        say("  T member {d}: rows {d}, prepared rows (k>200000) {d}, promotion-updated rows {d}", .{ p_member, try int(t.db, pathZ("select count(*) from {s}.t", .{schema(p_member)})), try int(t.db, pathZ("select count(*) from {s}.t where k > 200000", .{schema(p_member)})), try int(t.db, pathZ("select count(*) from {s}.t where length(v) = 600", .{schema(p_member)})) });
        t.rollbackOpen();
    }
    var s_dig: [3]u64 = undefined;
    {
        const a = try open(sdir, .writer, 0);
        defer a.close();
        _ = try a.resolveOutcome(60, true, null);
        try a.beginRead(0b111);
        for (0..3) |m| s_dig[m] = try digestMember(a, m);
        say("  S member {d}: rows {d}, prepared rows (k>200000) {d}", .{ p_member, try int(a.db, pathZ("select count(*) from {s}.t", .{schema(p_member)})), try int(a.db, pathZ("select count(*) from {s}.t where k > 200000", .{schema(p_member)})) });
        a.rollbackOpen();
    }
    say("  W={b:0>3} promotion writes member {d}", .{ w, p_member });
    check(std.mem.eql(u8, t_ok, "ok"), "T integrity after resolution: {s}", .{t_ok});
    for (0..3) |m| {
        if (w & (@as(u32, 1) << @intCast(m)) == 0) continue;
        if (m == p_member) continue;
        check(t_dig[m] == s_dig[m], "W member {d}: T equals S after COMMIT", .{m});
    }
    check(t_rows == 2, "T keeps the promotion write (rows {d}/2)", .{t_rows});
    if (w & (@as(u32, 1) << @intCast(p_member)) == 0) {
        check(t_dig[p_member] == promo_digest, "member {d} on T is exactly its promotion state", .{p_member});
    }
    say("promosim: {d} failures", .{fails});
}

fn outcomes(dir: []const u8) !void {
    try createSet(dir, false);
    const a = try open(dir, .writer, 0);
    defer a.close();
    const b = try open(dir, .writer, 0);
    defer b.close();
    const base0 = try count(a, 0);

    try a.beginDeclared(0, 0b011);
    try workload(a, "basic", 0b011);
    try a.prepare(20);
    expectRes(try b.resolveOutcome(20, true, null), .committed, true, "commit 20 recorded");
    expectRes(try b.resolveOutcome(20, true, null), .committed, false, "retry commit 20: committed, nothing done");
    expectRes(try a.resolveOutcome(20, false, null), .committed, false, "abort after commit 20: conflict reported as committed");
    check(try count(a, 0) == base0 + 200, "20's rows stay", .{});

    try a.beginDeclared(0, 0b011);
    try a.exec("insert into main.t select k + 700000, x'00', 0 from main.t where k <= 50");
    try a.exec("insert into m1.t select k + 700000, x'00', 0 from m1.t where k <= 50");
    try a.prepare(21);
    expectRes(try b.resolveOutcome(21, false, null), .aborted, true, "abort 21 recorded");
    expectRes(try b.resolveOutcome(21, false, null), .aborted, false, "retry abort 21");
    expectRes(try a.resolveOutcome(21, true, null), .aborted, false, "commit after abort 21: conflict reported as aborted");
    check(try count(a, 0) == base0 + 200, "21's rows never appear", .{});

    // Duplicate xids.
    try a.beginDeclared(0, 0b001);
    try a.exec("insert into main.t values (800001, x'00', 0)");
    const dup = a.prepare(20);
    check(if (dup) |_| false else |e| e == error.ProtocolViolation, "prepare of recorded xid 20 on the same lowest member refused ({any})", .{dup});
    check(a.findHold(20) == null and try count(a, 0) == base0 + 200, "refused duplicate left no hold and no rows", .{});
    try a.beginDeclared(0, 0b100);
    try a.exec("insert into m2.t values (800002, x'00', 0)");
    const dup2 = a.prepare(20);
    say("  (info) prepare of recorded xid 20 on another lowest member (2): {any}", .{dup2});
    if (dup2) |_| {
        expectRes(try a.resolveOutcome(20, false, null), .aborted, true, "the second 20 resolves on its own record");
        const lo = try a.lookupOutcome(20);
        say("  (info) lookup of xid 20 now: {s} (two records, first member wins)", .{@tagName(lo)});
    } else |_| {}
    try a.beginDeclared(0, 0b001);
    try a.exec("insert into main.t values (800003, x'00', 0)");
    try a.prepare(22);
    const dup3 = b.prepare(22);
    check(if (dup3) |_| false else |e| e == error.ProtocolViolation, "prepare of a held xid outside a transaction refused ({any})", .{dup3});
    try b.beginDeclared(0, 0b010);
    try b.exec("insert into m1.t values (800004, x'00', 0)");
    const dup4 = b.prepare(22);
    check(if (dup4) |_| false else |e| e == error.ProtocolViolation, "prepare of held xid 22 on another member refused ({any})", .{dup4});
    const fh = a.forgetOutcome(22);
    check(if (fh) |_| false else |e| e == error.Busy, "forget of a held xid refused ({any})", .{fh});
    expectRes(try a.resolveOutcome(22, true, null), .committed, true, "commit 22");

    // Forget and reuse.
    check(try a.forgetOutcome(21), "forget 21", .{});
    check(try a.lookupOutcome(21) == .unknown, "21 unknown after forget", .{});
    expectRes(try a.resolveOutcome(21, true, null), .unknown, false, "commit of forgotten 21: unknown");
    check(!try a.forgetOutcome(21), "second forget of 21: nothing", .{});
    try a.beginDeclared(0, 0b001);
    try a.exec("insert into main.t values (800005, x'00', 0)");
    try a.prepare(21);
    expectRes(try a.resolveOutcome(21, true, null), .committed, true, "reused xid 21 commits");
    expectRes(try a.resolveOutcome(99, true, null), .unknown, false, "never-prepared xid 99: unknown");

    // Read holds: 30 writes member 0 and read member 2.
    try a.beginDeclared(0b100, 0b001);
    _ = try count(a, 2);
    try a.exec("insert into main.t values (800010, x'00', 0)");
    try a.prepare(30);
    const w2 = b.beginDeclared(0, 0b100);
    check(if (w2) |_| false else |e| e == error.Busy, "declared write to read-held member 2 refused ({any})", .{w2});
    const raw2 = b.exec("insert into m2.t values (800011, x'00', 0)");
    check(if (raw2) |_| false else |e| e == error.Busy or e == error.Conflict, "autocommit write to read-held member 2 refused ({any})", .{raw2});
    // 31 reads member 0 (written by 30, still invisible) and writes member 1.
    // Round 3: refused while 30 write-holds member 0 (see `cycle`); retried
    // after 30 commits, 31 reads 30's row.
    try b.beginDeclared(0b001, 0b010);
    _ = try count(b, 0);
    try b.exec("insert into m1.t values (800012, x'00', 0)");
    const p31 = b.prepare(31);
    check(if (p31) |_| false else |e| e == error.Busy, "31 over a read of write-held member 0 refused ({any})", .{p31});
    if (p31) |_| {} else |_| b.rollbackOpen();
    expectRes(try a.resolveOutcome(30, true, null), .committed, true, "commit 30");
    try b.beginDeclared(0b001, 0b010);
    const seen0 = try count(b, 0);
    try b.exec("insert into m1.t values (800012, x'00', 0)");
    try b.prepare(31);
    check(seen0 == try count(a, 0), "31's retry read member 0 with 30's row", .{});
    const w0 = b.beginDeclared(0, 0b001);
    check(if (w0) |_| false else |e| e == error.Busy, "other writers of member 0 still refused while 31 read-holds it ({any})", .{w0});
    if (b.beginDeclared(0, 0b100)) |_| {
        b.rollbackOpen();
        check(true, "member 2 writable once 30 is resolved", .{});
    } else |e| check(false, "member 2 writable once 30 is resolved ({any})", .{e});
    expectRes(try b.resolveOutcome(31, true, null), .committed, true, "commit 31");
    try a.beginRead(0b111);
    check(std.mem.eql(u8, try integrity(a), "ok"), "integrity ok", .{});
    a.rollbackOpen();
    say("outcomes: {d} failures", .{fails});
}

fn valAt(conn: *cwal.Conn, s: []const u8) !i64 {
    return int(conn.db, pathZ("select n from {s}.t where k = 1", .{s}));
}

/// Round 3: the schedule B→A→C→B. X is m1.t[1].n, Y is m2.t[1].n, both 0.
/// A prepares X=1; B reads X and prepares Y=1; A commits; C reads X and Y
/// at one cut; B commits. All succeeding with B reading X=0 and C seeing
/// X=1, Y=0 is a serialization cycle.
fn cycle(dir: []const u8) !void {
    try createSet(dir, false);
    const a = try open(dir, .writer, 0);
    defer a.close();
    const b = try open(dir, .writer, 0);
    defer b.close();
    const cr = try open(dir, .reader, 0);
    defer cr.close();
    try a.beginDeclared(0, 0b110);
    try a.exec("update m1.t set n = 0 where k = 1; update m2.t set n = 0 where k = 1");
    try a.commit();

    try a.beginDeclared(0, 0b010);
    try a.exec("update m1.t set n = 1 where k = 1");
    try a.prepare(71);
    try b.beginDeclared(0b010, 0b100);
    const bx = try valAt(b, "m1");
    try b.exec("update m2.t set n = 1 where k = 1");
    const bp = b.prepare(72);
    say("  B read X={d}; B prepare: {any}", .{ bx, bp });
    const b_ok = if (bp) |_| true else |_| false;
    if (!b_ok) b.rollbackOpen();
    const ra = try a.resolveOutcome(71, true, null);
    say("  A resolve commit: {s} recorded={}", .{ @tagName(ra.outcome), ra.recorded });
    try cr.beginRead(0b110);
    const cx = try valAt(cr, "m1");
    const cy = try valAt(cr, "m2");
    cr.rollbackOpen();
    say("  C read X={d} Y={d}", .{ cx, cy });
    var b_committed = false;
    if (b_ok) {
        const rb = try b.resolveOutcome(72, true, null);
        b_committed = rb.outcome == .committed;
        say("  B resolve commit: {s} recorded={}", .{ @tagName(rb.outcome), rb.recorded });
    }
    const cyc = bx == 0 and b_committed and cx == 1 and cy == 0;
    say("cycle B->A->C->B: {s}", .{if (cyc) "ALLOWED" else "prevented"});
    if (cyc) fails += 1;
    if (bp) |_| {} else |e| check(e == error.Busy, "B's prepare over a read of write-held X refused with Busy ({any})", .{e});

    // B again, after A's resolution: reads X=1 and prepares.
    if (!b_ok) {
        try b.beginDeclared(0b010, 0b100);
        check(try valAt(b, "m1") == 1, "B's retry reads X=1", .{});
        try b.exec("update m2.t set n = 1 where k = 1");
        try b.prepare(72);
        expectRes(try b.resolveOutcome(72, true, null), .committed, true, "B's retry commits");
    }

    // Unrelated and read-only overlap keep their concurrency.
    try a.beginDeclared(0b001, 0b010);
    _ = try count(a, 0);
    try a.exec("update m1.t set n = 2 where k = 1");
    try a.prepare(73);
    try b.beginDeclared(0b001, 0b100);
    _ = try count(b, 0);
    try b.exec("update m2.t set n = 2 where k = 1");
    const shared = b.prepare(74);
    check(if (shared) |_| true else |_| false, "a prepare sharing only read member 0 with a held prepare succeeds ({any})", .{shared});
    const d = try open(dir, .writer, 0);
    defer d.close();
    const wr = d.beginDeclared(0, 0b001);
    check(if (wr) |_| false else |e| e == error.Busy, "write to read-held member 0 refused ({any})", .{wr});
    if (wr) |_| d.rollbackOpen() else |_| {}
    try d.beginRead(0b111);
    check(try valAt(d, "m1") == 1 and try valAt(d, "m2") == 1, "a reader sees the committed state, not the held one", .{});
    d.rollbackOpen();
    expectRes(try a.resolveOutcome(73, true, null), .committed, true, "73 commits");
    if (shared) |_| {
        expectRes(try b.resolveOutcome(74, true, null), .committed, true, "74 commits");
    } else |_| {}
    try a.beginRead(0b111);
    check(std.mem.eql(u8, try integrity(a), "ok"), "integrity ok", .{});
    a.rollbackOpen();
    say("cycle: {d} failures", .{fails});
}

fn inspect(dir: []const u8) !void {
    const a = try open(dir, .writer, 0);
    defer a.close();
    if (comptime has_prepare) {
        for (a.holdsNow(), 0..) |h, i| {
            if (h.state != 0) say("hold {d}: state {d} xid {d} w {b} r {b} num {d}", .{ i, h.state, h.xid, h.wmask, h.rmask, h.num });
        }
    }
    try a.beginRead(0b111);
    say("counts {d} {d} {d} integrity {s}", .{ try count(a, 0), try count(a, 1), try count(a, 2), try integrity(a) });
    var markers: [3]i64 = undefined;
    for (0..3) |m| markers[m] = int(a.db, pathZ("select coalesce(max(txn), 0) from {s}._zova_cwal_marker", .{schema(m)})) catch -1;
    a.rollbackOpen();
    say("markers {d} {d} {d} ctr {d}", .{ markers[0], markers[1], markers[2], @atomicLoad(u64, &a.snap.?.ctr, .seq_cst) });
    for (0..3) |m| {
        const mask = @as(u32, 1) << @intCast(m);
        if (a.beginDeclared(0, mask)) |_| {
            a.rollbackOpen();
            say("member {d} writable", .{m});
        } else |e| say("member {d} write: {any}", .{ m, e });
    }
    say("stats fence_recoveries={d} dropped={d} completed={d} fenced_dead={d} finished_dead={d}", .{ a.stats.fence_recoveries, a.stats.fence_dropped, a.stats.fence_completed, a.stats.fenced_dead, a.stats.finished_dead });
}

fn holdCmd(dir: []const u8, ms: u64) !void {
    const a = try open(dir, .writer, 0);
    defer a.close();
    say("holding", .{});
    sleepMs(ms);
}

fn pct(xs: []u64, p: f64) u64 {
    std.mem.sort(u64, xs, {}, std.sort.asc(u64));
    return xs[@min(xs.len - 1, @as(usize, @intFromFloat(@as(f64, @floatFromInt(xs.len)) * p)))];
}

fn commits(dir: []const u8, n: usize, mask: u32) !void {
    if (std.c.getenv("NOCREATE") == null) try createSet(dir, false);
    const a = try open(dir, .writer, 0);
    defer a.close();
    const lat = try gpa.alloc(u64, n);
    defer gpa.free(lat);
    const t0 = now();
    for (0..n) |i| {
        const s = now();
        try a.beginDeclared(0, mask);
        for (0..3) |m| {
            if (mask & (@as(u32, 1) << @intCast(m)) != 0) try a.exec(pathZ("insert into {s}.t values ({d}, x'0102', 1)", .{ schema(m), 1_000_000 + i }));
        }
        try a.commit();
        lat[i] = now() - s;
    }
    const total = now() - t0;
    say("commits mask={b} n={d} rate={d}/s p50={d} us p99={d} us", .{ mask, n, n * 1_000_000_000 / total, pct(lat, 0.5) / 1000, pct(lat, 0.99) / 1000 });
}

fn prepperf(dir: []const u8, n: usize, mask: u32, rows: usize) !void {
    if (!has_prepare) return error.NoPrepare;
    try createSet(dir, false);
    const a = try open(dir, .writer, 0);
    defer a.close();
    const lp = try gpa.alloc(u64, n);
    const lr = try gpa.alloc(u64, n);
    const lc = try gpa.alloc(u64, n);
    defer gpa.free(lp);
    defer gpa.free(lr);
    defer gpa.free(lc);
    var bytes: u64 = 0;
    for (0..n) |i| {
        // The same work committed directly, for comparison.
        try a.beginDeclared(0, mask);
        for (0..3) |m| {
            if (mask & (@as(u32, 1) << @intCast(m)) != 0) try a.exec(pathZ("insert into {s}.t select k + {d}, randomblob(100), 1 from {s}.t where k <= {d}", .{ schema(m), 10_000_000 + i * 10_000, schema(m), rows }));
        }
        var s = now();
        try a.commit();
        lc[i] = now() - s;
        try a.beginDeclared(0, mask);
        for (0..3) |m| {
            if (mask & (@as(u32, 1) << @intCast(m)) != 0) try a.exec(pathZ("insert into {s}.t select k + {d}, randomblob(100), 1 from {s}.t where k <= {d}", .{ schema(m), 50_000_000 + i * 10_000, schema(m), rows }));
        }
        a.prep_timing = .{};
        s = now();
        try a.prepare(1000 + i);
        lp[i] = now() - s;
        bytes += a.prep_timing.sidecar_bytes;
        s = now();
        _ = try a.resolvePrepared(1000 + i, std.c.getenv("PERF_ABORT") == null, null);
        lr[i] = now() - s;
    }
    say("prepperf mask={b} rows/member={d} n={d}: commit p50={d} us; prepare p50={d} p99={d} us; resolve p50={d} p99={d} us; sidecar avg {d} bytes", .{ mask, rows, n, pct(lc, 0.5) / 1000, pct(lp, 0.5) / 1000, pct(lp, 0.99) / 1000, pct(lr, 0.5) / 1000, pct(lr, 0.99) / 1000, bytes / n });
}

const Contender = struct {
    dir: []const u8,
    base: usize = 5_000_000,
    stop: std.atomic.Value(bool) = .init(false),
    ops: usize = 0,
    fn run(self: *Contender) void {
        const b = open(self.dir, .writer, 0) catch return;
        defer b.close();
        var i: usize = 0;
        while (!self.stop.load(.acquire)) : (i += 1) {
            b.beginDeclared(0, 0b100) catch continue;
            b.exec(pathZ("insert into m2.t values ({d}, x'01', 1)", .{self.base + i})) catch {
                b.rollbackOpen();
                continue;
            };
            b.commit() catch continue;
            self.ops += 1;
        }
    }
};

fn contend(dir: []const u8, seconds: u64) !void {
    if (!has_prepare) return error.NoPrepare;
    try createSet(dir, false);
    for ([_]bool{ false, true }) |held| {
        const a = try open(dir, .writer, 0);
        defer a.close();
        if (held) {
            try a.beginDeclared(0, 0b011);
            try workload(a, "basic", 0b011);
            try a.prepare(77);
        }
        var ct: Contender = .{ .dir = dir, .base = if (held) 50_000_000 else 5_000_000 };
        const th = try std.Thread.spawn(.{}, Contender.run, .{&ct});
        // Meanwhile: refused writes to the held member, timed.
        var refused: usize = 0;
        var refuse_ns: u64 = 0;
        const end = now() + seconds * std.time.ns_per_s;
        while (now() < end) {
            const s = now();
            if (a.beginDeclared(0, 0b001)) |_| {
                a.rollbackOpen();
            } else |_| {
                refused += 1;
                refuse_ns += now() - s;
            }
            sleepMs(5);
        }
        ct.stop.store(true, .release);
        th.join();
        say("contend held={}: unrelated member 2 commits/s={d}; member-0 write attempts refused={d} (avg {d} us)", .{ held, ct.ops / seconds, refused, if (refused > 0) refuse_ns / refused / 1000 else 0 });
        if (held) {
            _ = try a.resolvePrepared(77, false, null);
            _ = try a.forgetOutcome(77);
        }
    }
}

pub fn main(init: std.process.Init.Minimal) !u8 {
    cwal.register();
    const args = try init.args.toSlice(gpa);
    if (args.len < 3) return error.Usage;
    const argv = args[1..];
    const argc = argv.len;
    const cmd = argv[0];
    const dir = argv[1];
    run(cmd, dir, argv, argc) catch |err| {
        say("error {s} {s}", .{ cmd, @errorName(err) });
        return 1;
    };
    return if (fails != 0) 1 else 0;
}

fn run(cmd: []const u8, dir: []const u8, argv: []const [:0]const u8, argc: usize) !void {
    if (std.mem.eql(u8, cmd, "create")) return createSet(dir, argc > 2);
    if (std.mem.eql(u8, cmd, "commits")) return commits(dir, try std.fmt.parseInt(usize, argv[2], 10), try std.fmt.parseInt(u32, argv[3], 2));
    if (std.mem.eql(u8, cmd, "inspect")) return inspect(dir);
    if (std.mem.eql(u8, cmd, "hold")) return holdCmd(dir, try std.fmt.parseInt(u64, argv[2], 10));
    if (comptime has_prepare) {
        if (std.mem.eql(u8, cmd, "scenario")) return scenario(dir);
        if (std.mem.eql(u8, cmd, "oracle")) return oracle(dir, argv[2], argv[3]);
        if (std.mem.eql(u8, cmd, "prep")) return prepCmd(dir, try std.fmt.parseInt(u64, argv[2], 10), argv[3], if (argc > 4) try std.fmt.parseInt(u64, argv[4], 10) else 0);
        if (std.mem.eql(u8, cmd, "outcomes")) return outcomes(dir);
        if (std.mem.eql(u8, cmd, "cycle")) return cycle(dir);
        if (std.mem.eql(u8, cmd, "replprep")) return replprep(dir, argv[2]);
        if (std.mem.eql(u8, cmd, "replopen")) return replOpen(dir);
        if (std.mem.eql(u8, cmd, "replcut")) return replCutCmd(dir);
        if (std.mem.eql(u8, cmd, "promosim")) return promosim(dir, try std.fmt.parseInt(usize, argv[2], 10));
        if (std.mem.eql(u8, cmd, "forget")) return forgetCmd(dir, try std.fmt.parseInt(u64, argv[2], 10));
        if (std.mem.eql(u8, cmd, "outcome")) return outcomeCmd(dir, try std.fmt.parseInt(u64, argv[2], 10));
        if (std.mem.eql(u8, cmd, "resolve")) return resolveCmd(dir, try std.fmt.parseInt(u64, argv[2], 10), std.mem.eql(u8, argv[3], "commit"));
        if (std.mem.eql(u8, cmd, "prepperf")) return prepperf(dir, try std.fmt.parseInt(usize, argv[2], 10), try std.fmt.parseInt(u32, argv[3], 2), try std.fmt.parseInt(usize, argv[4], 10));
        if (std.mem.eql(u8, cmd, "contend")) return contend(dir, try std.fmt.parseInt(u64, argv[2], 10));
    }
    return error.Usage;
}
