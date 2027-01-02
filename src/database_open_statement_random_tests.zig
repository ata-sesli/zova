//! Random sequences of calls beside open statements, against a reference that
//! says which rows must exist and which calls must have reported an error
//! (#839, #841, #844, #866 and others). A sequence has 4 to 18 calls: writes and
//! queries that are left open and end in any order, transactions, savepoints,
//! prepared transactions, writes by SQL functions and triggers, FTS5, R-Tree and
//! trigram tables, Zova's own calls, a second handle, and failures (memory,
//! interrupts, I/O errors, a full disk). After each call the test compares what
//! this handle and another one see, the notifications and the change tracking.
//!
//! Each part has a fixed place, mix of calls and first seed, so the suite runs
//! the same sequences every time. A failure is repeated on a new database, made
//! as short as possible and printed with its seed.
//!
//! `ZOVA_RANDOM_SECONDS=600` runs each part that long, with new sequences from
//! `ZOVA_RANDOM_SEED` on: before a release, about two hours for all parts,
//! or run each part in a process of its own.
//! `ZOVA_RANDOM_PART=3` runs one part. `ZOVA_RANDOM_ONE=611003138` with a part
//! runs and prints one sequence.
const std = @import("std");
const cwal = @import("cwal/cwal.zig");
const membership = @import("database_cwal_membership_tests.zig");
const sqlite = @import("sqlite.zig");
const zova = @import("zova.zig");

const Database = zova.Database;
const c = sqlite.c;
const gpa = std.testing.allocator;

/// Open bugs that the reference allows or leaves out. Whoever fixes one sets it
/// to false here.
const known = struct {
    /// An open write ends with ok though its rows were rolled back (#866).
    const open_write = false;
    /// A commit that fails loses the transaction, and the next write is saved (#866).
    const failed_commit = false;
    /// A backup holds rows of an undecided prepared transaction (#868).
    const backup = false;
    /// FTS5, R-Tree and blobs keep the handle's read open (#854).
    const module_read = false;
    /// `or fail` says Constraint though its commit was refused (#860).
    const or_fail = false;
    /// `begin immediate` beside an open query with bound stores (#861).
    const begin_immediate = false;
    /// A function ends the transaction of the write that calls it (#859).
    const function_ends = false;
    /// A begin or a blob call that lost everything delivers messages of lost rows.
    const lost_messages = false;
    /// A savepoint in a function of a query says ok, and is gone with the query's step (#878).
    const query_savepoint = false;
    /// A read stays open after SQLite's own rollback (#871).
    const read_left = false;
    /// A write beside open queries gives its file up too early (#875).
    const gives_up = true;
};
/// Rules of the open statement design that the engine doesn't have yet.
const design = struct {
    /// In a write, a function's writes and transaction control get Misuse.
    const refuses = true;
    /// A function of a write runs a query that fails: the write must end.
    const function_reads = true;
};

// ---------------------------------------------------------------- injected failures
var real: c.sqlite3_mem_methods = undefined;
var mem_on = false;
var mem_seen: usize = 0;
var mem_at: usize = 0;
var mem_all = false;
fn refuse() bool {
    if (!mem_on) return false;
    mem_seen += 1;
    return mem_seen == mem_at or (mem_all and mem_seen > mem_at);
}
fn xMalloc(n: c_int) callconv(.c) ?*anyopaque {
    return if (refuse()) null else real.xMalloc.?(n);
}
fn xRealloc(p: ?*anyopaque, n: c_int) callconv(.c) ?*anyopaque {
    return if (refuse()) null else real.xRealloc.?(p, n);
}
/// While `keep_freed`, freed memory is not used again until `releaseKept`.
var keep_freed = false;
var kept_memory: std.ArrayList(*anyopaque) = .empty;
fn xFree(p: ?*anyopaque) callconv(.c) void {
    const x = p orelse return;
    if (keep_freed) {
        if (kept_memory.append(gpa, x)) |_| return else |_| {}
    }
    real.xFree.?(x);
}
fn releaseKept() void {
    keep_freed = false;
    for (kept_memory.items) |x| real.xFree.?(x);
    kept_memory.clearAndFree(gpa);
}
/// Before any connection opens: SQLite takes its allocator when it starts.
fn install() !void {
    if (installed) return;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_shutdown());
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_config(c.SQLITE_CONFIG_GETMALLOC, &real));
    var wrapped = real;
    wrapped.xMalloc = xMalloc;
    wrapped.xRealloc = xRealloc;
    wrapped.xFree = xFree;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_config(c.SQLITE_CONFIG_MALLOC, &wrapped));
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_config(c.SQLITE_CONFIG_LOOKASIDE, @as(c_int, 0), @as(c_int, 0)));
    installed = true;
}
var installed = false;
var ops_seen: usize = 0;
var ops_at: usize = 0;
fn onProgress(h: ?*anyopaque) callconv(.c) c_int {
    ops_seen += 1;
    if (ops_seen == ops_at) c.sqlite3_interrupt(@ptrCast(h));
    return 0;
}
pub const Fault = enum(u8) { none, mem1, memall, intr, io, iosticky, full };
pub fn arm(kind: Fault, h: *c.sqlite3, at: usize) void {
    switch (kind) {
        .none => {},
        .mem1, .memall => {
            mem_seen = 0;
            mem_at = at;
            mem_all = kind == .memall;
            mem_on = true;
        },
        .intr => {
            ops_seen = 0;
            ops_at = at;
            c.sqlite3_progress_handler(h, 1, onProgress, h);
        },
        .io, .iosticky, .full => {
            cwal.fault.fail_seen = 0;
            cwal.fault.fail_at = at;
            cwal.fault.fail_sticky = kind == .iosticky;
            cwal.fault.fail_full = kind == .full;
            cwal.fault.fail_tag = if (kind == .full) "write-wal" else "write-wal,read-db,read-wal";
        },
    }
}
/// Whether the failure happened.
pub fn disarm(kind: Fault, h: *c.sqlite3) bool {
    switch (kind) {
        .none => return false,
        .mem1, .memall => {
            mem_on = false;
            return mem_seen >= mem_at;
        },
        .intr => {
            c.sqlite3_progress_handler(h, 0, null, null);
            return ops_seen >= ops_at;
        },
        .io, .iosticky, .full => {
            cwal.fault.fail_tag = null;
            const hit = cwal.fault.fail_seen >= cwal.fault.fail_at;
            cwal.fault.fail_at = 0;
            cwal.fault.fail_sticky = false;
            cwal.fault.fail_full = false;
            return hit;
        },
    }
}

// ---------------------------------------------------------------- the reference
const N = 160;
const Set = std.bit_set.StaticBitSet(N);
const Place = enum { memory, file, stores };
const T = enum(u8) { t, u, c, v, g, ft, rt, tm, kv, node, vec, note, tg, vft, vrt, trg };
fn isFts(t: T) bool {
    return t == .ft or t == .tg or t == .vft;
}
fn isRt(t: T) bool {
    return t == .rt or t == .vrt;
}
/// Rows and counters.
const Snap = struct {
    rows: Set = .empty,
    ctr: [2]i32 = .{ 0, 0 },
    fn add(s: *Snap, r: Set) void {
        s.rows.setUnion(r);
    }
    fn sub(s: *Snap, r: Set) void {
        s.rows = s.rows.differenceWith(r);
    }
};
/// What the reference knows of an open write: its rows are pending; the caller undid them; or they are lost and it has to say so.
const W = enum(u8) { none, live, undone, lost };
const slots_n = 4;
/// One state the handle may be in. An error leaves a few, what is seen later removes the others.
const Cand = struct {
    cur: Snap = .{},
    com: Snap = .{},
    prep: ?Snap = null,
    txn: bool = false,
    /// The transaction was given up: Conflict until the rollback.
    lost: bool = false,
    starter: bool = false,
    /// A refused release took the writes: calls go on, but no commit succeeds.
    gone: bool = false,
    n: u8 = 0,
    name: [5]u8 = @splat(0),
    save: [5]Snap = @splat(.{}),
    w: [slots_n]W = @splat(.none),

    /// Outside a transaction, something waits for the end of a write that is still open.
    fn waits(k: *const Cand) bool {
        return k.has(.live) or (!k.txn and !std.meta.eql(k.cur, k.com));
    }
    fn has(k: *const Cand, w: W) bool {
        return std.mem.indexOfScalar(W, &k.w, w) != null;
    }
    fn closed(k: *Cand) void {
        k.txn = false;
        k.starter = false;
        k.gone = false;
        k.lost = false;
        k.n = 0;
        k.name = @splat(0);
        k.save = @splat(.{});
    }
    /// Everything not saved is gone, and the open writes have to report it.
    fn dropAll(k: Cand) Cand {
        var o = k;
        o.cur = k.com;
        const pending = !k.txn and !std.meta.eql(k.cur, k.com);
        for (&o.w) |*w| if (w.* == .live or (w.* == .undone and pending)) {
            w.* = .lost;
        };
        if (k.txn and place != .memory) o.lost = true else if (k.txn) o.closed();
        return o;
    }
    fn find(k: *const Cand, name: u8) ?u8 {
        var i = k.n;
        while (i > 0) : (i -= 1) if (k.name[i - 1] == name) return i - 1;
        return null;
    }
};
var place: Place = .memory;
var cands: std.ArrayList(Cand) = .empty;
var next: std.ArrayList(Cand) = .empty;
fn emit(k: Cand) void {
    for (next.items) |x| if (std.meta.eql(x, k)) return;
    next.append(gpa, k) catch unreachable;
}
/// Outside a transaction, a write is saved when the last open write has ended.
fn settle(k: Cand) void {
    if (k.txn or k.has(.live)) return emit(k);
    if (k.has(.undone) or k.has(.lost)) emit(k);
    if (k.cur.rows.intersectWith(fk_bad).count() != 0) return; // it cannot be saved
    var o = k;
    o.com = k.cur;
    emit(o);
}

const Slot = struct {
    kind: enum { none, write, query, fquery, blob } = .none,
    st: ?sqlite.Statement = null,
    blob: ?sqlite.Blob = null,
    ids: Set = .empty,
    ctr: [2]i32 = .{ 0, 0 },
    fails: Fails = .no,
    /// It has started and has not ended.
    on: bool = false,
};

// ---------------------------------------------------------------- one run
const Op = struct { k: u8, a: u8, b: u8, d: u8, f: Fault, at: u16 };
const K = enum(u8) { ins, ret, bad, orx, fnins, fnsel, fnopen, inc, incret, q, fq, blob, prag, step, reset, fin, begin, begimm, commit, rollback, sp, rel, rto, kv, node, vec, note, sel, b_ins, b_inc, b_beg, b_commit, b_rb, b_ddl, b_ckpt, a_ckpt, a_ddl, prepb, resolve, backup, fkbad, fnend, trg, fnread };
const weights = [_]struct { K, u8 }{ .{ .ins, 14 }, .{ .ret, 14 }, .{ .bad, 7 }, .{ .orx, 4 }, .{ .fnins, 4 }, .{ .fnsel, 3 }, .{ .fnopen, 4 }, .{ .inc, 3 }, .{ .incret, 3 }, .{ .q, 7 }, .{ .fq, 3 }, .{ .blob, 2 }, .{ .prag, 2 }, .{ .step, 9 }, .{ .reset, 3 }, .{ .fin, 12 }, .{ .begin, 9 }, .{ .begimm, 3 }, .{ .commit, 7 }, .{ .rollback, 4 }, .{ .sp, 7 }, .{ .rel, 4 }, .{ .rto, 5 }, .{ .kv, 3 }, .{ .node, 2 }, .{ .vec, 2 }, .{ .note, 3 }, .{ .sel, 7 }, .{ .b_ins, 5 }, .{ .b_inc, 3 }, .{ .b_beg, 2 }, .{ .b_commit, 2 }, .{ .b_rb, 1 }, .{ .b_ddl, 1 }, .{ .b_ckpt, 2 }, .{ .a_ckpt, 1 }, .{ .a_ddl, 1 }, .{ .prepb, 3 }, .{ .resolve, 2 }, .{ .backup, 1 }, .{ .fkbad, 2 }, .{ .fnend, 5 }, .{ .trg, 3 }, .{ .fnread, 3 } };

var trace: std.ArrayList(u8) = .empty;
fn note(comptime f: []const u8, a: anytype) void {
    trace.print(gpa, f, a) catch {};
}
const Env = struct {
    dir: membership.Dir,
    a: Database,
    b: ?Database,
    r: ?Database, // sees what others see
    sub: zova.NotificationSubscription,
    look_a: [:0]const u8,
    look_r: [:0]const u8,
    base: i64,
    backups: usize,
};
var env: Env = undefined;
var slots: [slots_n]Slot = undefined;
var used: usize = 0; // ids of this sequence
var tab: [N]T = undefined;
var got: [N]u8 = undefined;
var weak: Set = .empty; // a notification of these may arrive without a row
var may_lose: Set = .empty;
var bad_commit = false; // known: a refused commit spoils the commit of an open write to two files
var call_sp = false; // a savepoint of Zova's own call is in the transaction that SQL text began
var raw = false; // SQL text began the transaction: SQL cannot notify in it
var fk_bad: Set = .empty;
var b_acts = false;
var b_txn = false;
var b_row: i64 = 1 << 40;
var b_have: [2]i64 = .{ 0, 0 }; // count, sum
var b_pend: [2]i64 = .{ 0, 0 };
var b_ctr: [2]i32 = .{ 0, 0 };
var b_pctr: [2]i32 = .{ 0, 0 };
var stale = false;
var preparable = false;
var armed = false;
var intr = false;
var seq_no: u64 = 0;
var fail_what: ?[]const u8 = null;
var fail_note: [160]u8 = undefined;
var xid_n: u64 = 0;
var xid: zova.PreparedXid = undefined;
var held = false; // a prepared transaction holds members

fn fails(what: []const u8) void {
    if (fail_what == null) fail_what = what;
}
fn hard(e: anyerror) bool {
    return switch (e) {
        error.NoMemory, error.SqliteError, error.Interrupt, error.OutOfMemory => true,
        else => false,
    };
}
fn nm(e: ?anyerror) []const u8 {
    const x = e orelse return "ok";
    if (x != error.SqliteError and x != error.Misuse) return @errorName(x);
    return std.fmt.bufPrint(&msg, "{t} ({s})", .{ x, c.sqlite3_errmsg(env.a.sqlite_db.handle) }) catch "SqliteError";
}
var msg: [320]u8 = undefined;
fn newId(t: T) usize {
    const id = used;
    used += 1;
    if (used >= N - 1) used = N - 1;
    tab[id] = t;
    if (raw) may_lose.set(id);
    return id;
}
fn one(id: usize) Set {
    var s: Set = .empty;
    s.set(id);
    return s;
}
const tables_m = [_]T{ .t, .u, .c, .ft, .rt, .tm, .t, .tg };
const tables_s = [_]T{ .t, .u, .c, .ft, .rt, .tm, .v, .g, .v, .g, .vft, .vrt, .tg };
var outer_temp = false;
var inner_conflict = false;
/// This handle wrote the file beside a query of no transaction that is still open: no other handle can write it until then (#658).
var kept: [2]bool = .{ false, false };
var read_ended = false; // COMMIT or ROLLBACK ended the read of the open query

fn openQuery() bool {
    for (slots) |s| if (s.kind == .query and s.on and std.mem.indexOf(u8, std.mem.span(c.sqlite3_sql(s.st.?.handle)), "pragma") == null) return true;
    return false;
}
var told = false; // some call has said Conflict since the last quiet moment
var outer_write = false;
var was_hurt = false; // an injected failure hit since the last quiet moment: a query then keeps the lock until it ends
var broken = false; // bug 7: a rollback inside a running write to a table with a trigger
fn pick(x: u8) T {
    const t = pickAny(x);
    return if (isRt(t) and known.module_read and place != .memory and !begun()) .t else t; // #854
}
fn pickAny(x: u8) T {
    return if (place == .stores) tables_s[x % tables_s.len] else tables_m[x % tables_m.len];
}
fn sqlName(t: T) []const u8 {
    return switch (t) {
        .v => "vector_store.v",
        .g => "graph_store.g",
        .tm => "temp.tm",
        .vft => "vector_store.vft",
        .vrt => "vector_store.vrt",
        else => @tagName(t),
    };
}
var silent: Set = .empty; // the trigger does not fire for these
/// The trigger fires for 1. SQL cannot notify in a transaction that SQL text began.
fn rOf(id: usize) u8 {
    if (!raw and id % 4 != 3) return 1;
    silent.set(id);
    return 2;
}
/// `(…)` for one row with this id.
fn tuple(buf: []u8, t: T, id: usize) []const u8 {
    const x = env.base + @as(i64, @intCast(id));
    return (switch (t) {
        .ft, .tg, .vft => std.fmt.bufPrint(buf, "({d},'word{d}')", .{ x, id }),
        .rt, .vrt => std.fmt.bufPrint(buf, "({d},1,2)", .{x}),
        else => std.fmt.bufPrint(buf, "({d},{d})", .{ x, rOf(id) }),
    }) catch unreachable;
}
fn cols(t: T) []const u8 {
    return switch (t) {
        .ft => "ft(rowid,x)",
        .tg => "tg(rowid,x)",
        .vft => "vector_store.vft(rowid,x)",
        else => sqlName(t),
    };
}
fn key(t: T) []const u8 {
    return if (isFts(t)) "rowid" else "id";
}

// ---------------------------------------------------------------- functions called by SQL
const Log = struct { rows: Set = .empty, open: ?usize = null, failed: usize = 0 };
var log: Log = .{};
var want_slot: ?usize = null;
/// A function's statement ended the transaction that the running write is in.
fn lostInside() void {
    if (outer_write and known.function_ends and c.sqlite3_txn_state(env.a.sqlite_db.handle, null) != c.SQLITE_TXN_WRITE) broken = true;
}
fn insFn(ctx: ?*c.sqlite3_context, _: c_int, argv: [*c]?*c.sqlite3_value) callconv(.c) void {
    const picked = pick(@intCast(c.sqlite3_value_int(argv[0])));
    const t: T = picked;
    if (used + 2 >= N) return c.sqlite3_result_int(ctx, 0);
    const id = newId(t);
    var b1: [60]u8 = undefined;
    var buf: [160]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, "insert into {s} values {s}", .{ cols(t), tuple(&b1, t, id) }, 0) catch unreachable;
    defer lostInside();
    if (env.a.exec(text)) |_| {
        if (design.refuses and outer_write) return fails("a function's write in a write is not refused");
        log.rows.set(id);
        note(" [fn {t} {d} ok]", .{ t, id });
    } else |e| {
        weak.set(id);
        if (design.refuses and outer_write) {
            if (e != error.Misuse and !(armed and hard(e))) fails("a function's write in a write fails with another error");
            note(" [fn {t} {d} refused]", .{ t, id });
            return c.sqlite3_result_int(ctx, if (raw) 2 else 1);
        }
        log.failed += 1;
        note(" [fn {t} {d} {t}]", .{ t, id, e });
        inner_conflict = e == error.Conflict;
    }
    c.sqlite3_result_int(ctx, if (raw) 2 else 1);
}
var read_err: ?anyerror = null;
/// zread(pass the error on): a query that has to read pages
fn readFn(ctx: ?*c.sqlite3_context, _: c_int, argv: [*c]?*c.sqlite3_value) callconv(.c) void {
    const flags = c.sqlite3_value_int(argv[0]);
    if (readOnce(ctx, flags) and flags & 2 != 0) _ = readOnce(ctx, flags); // once more
}
/// Whether it failed and the function goes on.
fn readOnce(ctx: ?*c.sqlite3_context, flags: c_int) bool {
    c.sqlite3_result_int(ctx, if (raw) 2 else 1);
    const e: ?anyerror = blk: {
        var q = env.a.prepare("select count(*), sum(length(x)) from bl, t") catch |x| break :blk x;
        defer q.finalize() catch {};
        _ = q.step() catch |x| break :blk x;
        break :blk null;
    };
    if (e) |x| {
        read_err = x;
        note(" [fn read {t}]", .{x});
        if (flags & 1 != 0) {
            c.sqlite3_result_error_code(ctx, c.SQLITE_IOERR);
            return false;
        }
        return true;
    }
    return false;
}
var outer_now: enum { none, query, write } = .none;
var end_ran = false;
var end_began = false;
var end_err: ?anyerror = null;
const ends_n = [_][:0]const u8{ "commit", "rollback", "begin", "savepoint s0", "release s0", "rollback to s0", "begin immediate" };
/// zend(which, by call, pass the error on)
fn endFn(ctx: ?*c.sqlite3_context, _: c_int, argv: [*c]?*c.sqlite3_value) callconv(.c) void {
    const which: usize = @intCast(c.sqlite3_value_int(argv[0]));
    const a = &env.a;
    c.sqlite3_result_int(ctx, 2);
    if (end_ran) return;
    end_err = errOf(if (c.sqlite3_value_int(argv[1]) == 0) a.exec(ends_n[which]) else switch (which) {
        0 => a.commit(),
        1 => a.rollback(),
        2 => a.begin(),
        3 => a.savepoint("s0"),
        4 => a.releaseSavepoint("s0"),
        5 => a.rollbackToSavepoint("s0"),
        else => a.beginImmediate(),
    });
    if (which == 3 and end_err == null and c.sqlite3_value_int(argv[1]) != 0 and raw) call_sp = true;
    end_ran = true;
    note(" [fn {s}: {s}]", .{ ends_n[which], nm(end_err) });
    if (design.refuses and outer_write) {
        if (end_err == null) fails("a function's transaction control in a write is not refused") else if (end_err.? != error.Misuse and !(armed and hard(end_err.?))) fails("a function's transaction control in a write fails with another error");
    }
    if (end_err != null and c.sqlite3_value_int(argv[2]) != 0) c.sqlite3_result_error_code(ctx, c.SQLITE_CONSTRAINT);
}
fn openFn(ctx: ?*c.sqlite3_context, _: c_int, argv: [*c]?*c.sqlite3_value) callconv(.c) void {
    c.sqlite3_result_int(ctx, if (raw) 2 else 1);
    const i = want_slot orelse return;
    defer lostInside();
    if (slots[i].kind != .none or used + 3 >= N) return;
    const t = pick(@intCast(c.sqlite3_value_int(argv[0])));
    openWrite(i, if (isFts(t)) .u else t, 2) catch |e| {
        if (design.refuses and outer_write) {
            if (e != error.Misuse and !(armed and hard(e))) fails("a function's open write in a write fails with another error");
        }
        note(" [fn open {t}]", .{e});
        inner_conflict = e == error.Conflict;
        weak.setUnion(slots[i].ids);
        if (slots[i].st) |*st| st.finalize() catch {};
        slots[i] = .{};
        return;
    };
    if (design.refuses and outer_write) return fails("a function's open write in a write is not refused");
    log.rows.setUnion(slots[i].ids);
    log.open = i;
    note(" [fn opens {d}]", .{i});
}
fn failFn(ctx: ?*c.sqlite3_context, _: c_int, argv: [*c]?*c.sqlite3_value) callconv(.c) void {
    switch (c.sqlite3_value_int(argv[0])) {
        0 => c.sqlite3_result_error_code(ctx, c.SQLITE_CONSTRAINT),
        1 => c.sqlite3_result_error_nomem(ctx),
        2 => c.sqlite3_result_error_code(ctx, c.SQLITE_IOERR),
        3 => c.sqlite3_result_error_code(ctx, c.SQLITE_FULL),
        else => {
            c.sqlite3_interrupt(env.a.sqlite_db.handle);
            c.sqlite3_result_int(ctx, 1);
        },
    }
}
/// Prepares and steps a RETURNING write once. On an error the slot keeps the statement if `slots[i].st` is set.
fn openWrite(i: usize, t: T, n: usize) !void {
    var buf: [400]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    w.print("insert into {s} values ", .{cols(t)}) catch unreachable;
    var ids: Set = .empty;
    for (0..n) |j| {
        const id = newId(t);
        ids.set(id);
        var b1: [60]u8 = undefined;
        w.print("{s}{s}", .{ if (j == 0) "" else ",", tuple(&b1, t, id) }) catch unreachable;
    }
    w.print(" returning {s}\x00", .{key(t)}) catch unreachable;
    slots[i] = .{ .kind = .write, .ids = ids };
    slots[i].st = try env.a.prepare(buf[0 .. w.end - 1 :0]);
    _ = slots[i].st.?.step() catch |e| return e;
    slots[i].on = true;
}

// ---------------------------------------------------------------- effects
const Fails = enum { no, abort, rollback, fail };
const Eff = struct {
    rows: Set = .empty,
    ctr: [2]i32 = .{ 0, 0 },
    fails: Fails = .no,
    /// The slot that this call opens.
    slot: ?usize = null,
    busy: bool = false,
    any: bool = false,
    /// It only reads, so it may go on in a transaction that was given up.
    reads: bool = false,
    /// A Zova call: refused beside an open query of no transaction.
    call: bool = false,
};
fn allowed(k: *const Cand, e: anyerror, f: Eff) bool {
    if (f.any) return true;
    if ((intr or was_hurt) and hard(e)) return true;
    if (armed and hard(e)) return true;
    if (k.lost) return e == error.Conflict;
    return switch (e) {
        error.Misuse => f.call and !k.txn and anyOpen(),
        error.Locked => anyOpen(),
        error.Conflict => (b_acts or held or was_hurt) and place != .memory,
        error.Busy => f.busy or b_txn or held or (was_hurt and anyOpen()),
        error.Constraint => f.fails != .no,
        else => false,
    };
}
fn begun() bool {
    return cands.items[0].txn;
}
fn anyWrite() bool {
    if (outer_now == .write) return true;
    for (slots) |s| if (s.kind == .write and s.on) return true;
    return false;
}
fn anyOpen() bool {
    if (outer_now != .none) return true;
    for (slots) |s| if (s.kind != .none and s.on) return true;
    return false;
}
/// A write that ran as one call.
fn applyWrite(e: ?anyerror, f: Eff) void {
    for (cands.items) |k| {
        if (e) |x| {
            if (!allowed(&k, x, f)) continue;
            if (x == error.Constraint and f.fails == .rollback) {
                var o = k;
                o.cur = k.com;
                for (&o.w) |*w| if (w.* == .live) {
                    w.* = .undone;
                };
                if (log.open) |i| o.w[i] = .undone;
                o.closed();
                emit(o);
                continue;
            }
            var bare = k;
            if (log.open) |i| bare.w[i] = .undone;
            if (k.lost) {
                emit(bare);
                continue;
            }
            if (x == error.Constraint and f.fails == .fail) bare.cur.add(f.rows);
            var with = k;
            with.cur.add(log.rows);
            if (log.open) |i| with.w[i] = .live;
            const all = blk: {
                var o = bare;
                if (log.open) |i| o.w[i] = .live;
                break :blk o.dropAll();
            };
            if (x == error.Conflict and k.txn) {
                emit(all);
                var said = all;
                for (&said.w) |*w| if (w.* == .lost) {
                    w.* = .undone;
                };
                emit(said);
                continue;
            }
            if (x == error.Constraint and f.fails == .fail and !k.txn and (was_hurt or armed) and anyOpen()) { // #860: the kept rows are not saved, and only the constraint is told
                emit(k);
            }
            if (k.txn) emit(bare) else settle(bare);
            if (log.rows.count() != 0) settle(with);
            if (hard(x) and log.rows.count() > 1) { // each finished write of the function counts by itself
                var some = bare;
                var it = log.rows.iterator(.{});
                while (it.next()) |id| {
                    some.cur.rows.set(id);
                    settle(some);
                }
            }
            if (hard(x) or log.open != null or log.failed != 0 or (x == error.Conflict and k.has(.live))) emit(all);
            if (end_began) { // the function's begin is undone with the statement, or stays
                var z = bare;
                z.closed();
                settle(z);
                z = bare.dropAll();
                emit(z);
                z.closed();
                emit(z);
                z.txn = true;
                z.lost = true;
                emit(z);
            }
        } else {
            if (f.fails != .no) continue;
            if (k.lost) {
                if (f.reads and log.rows.count() == 0) emit(k);
                continue;
            }
            var o = k;
            o.cur.add(f.rows);
            o.cur.add(log.rows);
            for (&o.cur.ctr, f.ctr) |*x, y| x.* += y;
            if (log.open) |i| o.w[i] = .live;
            if (f.slot) |i| o.w[i] = .live;
            if (f.reads and log.rows.count() == 0) emit(o) else settle(o);
            if (log.failed != 0 and armed) emit(o.dropAll());
            if (log.failed != 0 and armed and !k.txn) { // the failure took the open writes, and what the function wrote later is saved alone
                const lost_all = k.dropAll();
                var it = log.rows.iterator(.{});
                while (it.next()) |from| {
                    var z = lost_all;
                    var it2 = log.rows.iterator(.{});
                    while (it2.next()) |id| if (id >= from) z.cur.rows.set(id);
                    settle(z);
                }
            }
        }
    }
}
var end_step = false; // the end is a step, not a reset or finalize: only a step has to report the loss
/// An open write ends: its last step, its reset or its finalize.
fn applyEnd(i: usize, e: ?anyerror) void {
    const s = &slots[i];
    for (cands.items) |k| {
        var o = k;
        o.w[i] = .none;
        switch (k.w[i]) {
            .none => emit(k),
            .live => if (e) |x| {
                const f: Eff = .{ .fails = if (!k.txn and fk_bad.count() != 0) .abort else .no };
                if (x == error.Misuse and bad_commit and !k.txn) {
                    emit(o.dropAll());
                    continue;
                }
                if (!allowed(&k, x, f)) continue;
                var alone = o;
                alone.cur.sub(s.ids);
                for (&alone.cur.ctr, s.ctr) |*p, q| p.* -= q;
                for (&alone.save) |*v| v.sub(s.ids);
                if (!(x == error.Conflict and k.txn)) settle(alone);
                if (hard(x) or x == error.Conflict or !k.txn) emit(o.dropAll());
            } else settle(o),
            .undone => if (e != null and !k.txn) {
                settle(o);
                if (k.has(.live) or !std.meta.eql(k.cur, k.com)) emit(o.dropAll());
            } else {
                settle(o);
                if (e) |x| if (hard(x)) emit(o.dropAll()); // an interrupt or a lack of memory takes the transaction too
            },
            .lost => if (e != null or (told and (!k.lost or !end_step)) or (known.open_write and was_hurt)) {
                settle(o);
                if (!k.txn and !std.meta.eql(k.cur, k.com)) emit(o.dropAll());
            },
        }
    }
}
fn bothEmpty(k: *const Cand) bool {
    return k.cur.rows.intersectWith(fk_bad).count() == 0;
}
fn commitTo(k: Cand) Cand {
    var o = k;
    o.com = k.cur;
    o.closed();
    for (&o.w) |*w| if (w.* == .live) {
        w.* = .undone;
    };
    return o;
}
fn applyCommit(e: ?anyerror) void {
    if (e != null and anyWrite()) bad_commit = true;
    for (cands.items) |k| {
        const f: Eff = .{ .any = !k.txn, .busy = anyWrite(), .fails = if (bothEmpty(&k)) .no else .abort };
        if (e) |x| {
            if (!k.gone and !allowed(&k, x, f)) continue;
            if (!(x == error.Conflict and k.txn and !k.lost)) emit(k);
            if (k.txn and !k.lost and (hard(x) or x == error.Conflict or x == error.Busy)) emit(k.dropAll());
            if (!k.txn and hard(x) and armed and k.waits()) emit(k.dropAll()); // the open writes go, a later write is saved alone
            if (k.txn and !k.lost and (if (place == .memory) hard(x) or was_hurt else known.failed_commit and (hard(x) or was_hurt or x == error.Busy or x == error.Conflict))) { // a COMMIT that fails can end the transaction (documented)
                var o = k.dropAll();
                o.closed();
                emit(o);
            }
        } else if (k.txn and !k.lost and !k.gone and bothEmpty(&k)) emit(commitTo(k)) else if (!k.txn and anyOpen()) emit(k);
    }
}
fn applyBegin(e: ?anyerror, imm: bool, by_sql: bool) void {
    applyBeginOf(e, if (imm) .begimm else .begin, by_sql);
}
fn applyBeginOf(e: ?anyerror, k: K, by_sql: bool) void {
    for (cands.items) |x| if (e) |y| {
        const odd = !x.txn and anyOpen() and by_sql and y == error.SqliteError and (k == .begimm or (outer_now != .none and place != .memory));
        if (x.txn or odd or allowed(&x, y, .{ .call = true, .fails = if (fk_bad.count() != 0) .abort else .no, .busy = anyOpen() and k != .begin, .any = k == .prepb and anyOpen() })) {
            emit(x);
            if (hard(y) and (if (x.txn) armed else x.waits())) emit(x.dropAll());
        }
    } else if (!x.txn and !x.lost) {
        var o = x;
        o.txn = true;
        emit(o);
    };
}
fn applyRollback(e: ?anyerror) void {
    for (cands.items) |k| if (e) |x| {
        const hurt = (armed or intr) and hard(x);
        if (!k.txn or hurt) emit(k);
        if (k.txn and hurt) {
            var o = k.dropAll();
            emit(o);
            o.closed();
            emit(o);
            if (place == .memory) { // the rollback was done after all, and an open write need not report it
                for (&o.w) |*w| if (w.* == .lost) {
                    w.* = .undone;
                };
                emit(o);
            }
        }
    } else {
        var o = k;
        o.cur = k.com;
        o.closed();
        for (&o.w) |*w| if (w.* == .live) {
            w.* = .undone;
        };
        emit(o);
    };
}
fn applySavepoint(which: K, name: u8, e: ?anyerror) void {
    for (cands.items) |k| {
        const at = k.find(name);
        const ends = which == .rel and at != null and at.? == 0 and k.starter;
        const f: Eff = .{ .any = which != .sp and at == null, .busy = anyWrite(), .call = true, .fails = if (ends and !bothEmpty(&k)) .abort else .no };
        if (e) |x| {
            if (!(k.gone and which == .rel) and !allowed(&k, x, f)) continue;
            if (!(x == error.Conflict and k.txn and !k.lost)) emit(k);
            if (!k.lost and (hard(x) or x == error.Conflict or x == error.Busy)) if (k.txn or k.waits()) emit(k.dropAll());
            if (ends and !k.lost) {
                var z = k.dropAll();
                if (z.txn) {
                    z.lost = false;
                    z.gone = true;
                    emit(z);
                }
                if (k.txn and (if (place == .memory) hard(x) or was_hurt else known.failed_commit and (hard(x) or was_hurt or x == error.Busy or x == error.Conflict))) { // like a COMMIT that fails: it can end the transaction
                    var o = k.dropAll();
                    o.closed();
                    emit(o);
                }
            }
            continue;
        }
        var o = k;
        switch (which) {
            .sp => {
                if (k.lost or k.n == 5) continue;
                if (!k.txn) {
                    o.txn = true;
                    o.starter = true;
                }
                o.name[k.n] = name;
                o.save[k.n] = k.cur;
                o.n += 1;
            },
            .rel => {
                const i = at orelse continue;
                if (k.lost or k.gone) continue;
                if (ends) {
                    if (bothEmpty(&k)) emit(commitTo(k));
                    continue;
                }
                for (i..k.n) |j| {
                    o.name[j] = 0;
                    o.save[j] = .{};
                }
                o.n = i;
            },
            else => {
                const i = at orelse continue;
                if (k.lost and !(i == 0 and k.starter)) continue;
                o.lost = false;
                if (i == 0 and k.starter) o.gone = false;
                o.cur = k.save[i];
                for (i + 1..k.n) |j| {
                    o.name[j] = 0;
                    o.save[j] = .{};
                }
                o.n = i + 1;
                for (&o.w, 0..) |*w, j| if (w.* == .live and !slots[j].ids.subsetOf(o.cur.rows)) {
                    w.* = .undone;
                };
            },
        }
        emit(o);
    }
}
/// Rows of the prepared transaction become everybody's.
fn applyResolve(commits: bool) void {
    for (cands.items) |k| {
        var o = k;
        if (commits) if (k.prep) |p| {
            for ([_]*Snap{ &o.cur, &o.com }) |s| {
                s.add(p.rows);
                for (&s.ctr, p.ctr) |*x, y| x.* += y;
            }
            for (o.save[0..o.n]) |*s| s.add(p.rows);
        };
        o.prep = null;
        emit(o);
    }
}
var inner_swap = false;
fn swap(what: []const u8) void {
    if (was_hurt or armed) { // a failure can take the open writes with it, and they say so at their end
        const n = next.items.len;
        for (0..n) |i| if (!next.items[i].txn and next.items[i].has(.live)) {
            const x = next.items[i].dropAll();
            next.append(gpa, x) catch unreachable;
        };
    }
    if (place == .memory and !broken and !inner_swap) { // SQLite says itself whether a transaction is open
        const open = !autocommit();
        var n: usize = 0;
        for (next.items) |x| if (x.txn == open) {
            next.items[n] = x;
            n += 1;
        };
        next.shrinkRetainingCapacity(n);
    }
    if (next.items.len == 0) {
        fails(what);
        return;
    }
    if (next.items.len > 400) next.shrinkRetainingCapacity(400);
    std.mem.swap(std.ArrayList(Cand), &cands, &next);
    next.clearRetainingCapacity();
}

// ---------------------------------------------------------------- looking
const Seen = struct { rows: Set = .empty, wrong: bool = false, b: [2]i64 = .{ 0, 0 }, ctr: [2]i32 = .{ 0, 0 } };
fn look(db: *Database, text: [:0]const u8) !Seen {
    var s: Seen = .{};
    var st = try db.prepare(text);
    defer st.deinit();
    try st.bindInt64(1, env.base);
    while (try st.step() == .row) {
        const t = st.columnInt64(0);
        const id = st.columnInt64(1);
        if (t == 99) {
            s.b = .{ id, st.columnInt64(2) };
        } else if (t >= 97) {
            s.ctr[@intCast(t - 97)] = @intCast(id);
        } else {
            const l = id - env.base;
            if (l < 0 or l >= N) {
                s.wrong = true;
                continue;
            }
            if (s.rows.isSet(@intCast(l)) or @backingInt(tab[@intCast(l)]) != t) s.wrong = true;
            s.rows.set(@intCast(l));
        }
    }
    return s;
}
fn mask(with_temp: bool) Set {
    var m: Set = .empty;
    for (0..used) |i| if (tab[i] != .note and (with_temp or tab[i] != .tm)) m.set(i);
    return m;
}
fn why(comptime f: []const u8, seen: Set) void {
    if (fail_what != null) return;
    note("  !! {s}: sees", .{f});
    var it = seen.iterator(.{});
    while (it.next()) |i| note(" {d}", .{i});
    note("\n", .{});
    for (cands.items[0..@min(4, cands.items.len)]) |k| {
        note("     expected saved", .{});
        var a = k.com.rows.iterator(.{});
        while (a.next()) |i| note(" {d}", .{i});
        note(" | own view", .{});
        var b = k.cur.rows.iterator(.{});
        while (b.next()) |i| note(" {d}", .{i});
        note(" | counters {any} {any} txn {} lost {} writes {any}\n", .{ k.com.ctr, k.cur.ctr, k.txn, k.lost, k.w });
    }
}
fn checkOthers() void {
    const r = if (env.r) |*x| x else return;
    const s = look(r, env.look_r) catch |e| {
        note("  other handle's query: {t}\n", .{e});
        if (e == error.Busy and (armed or b_txn)) return;
        return fails("another handle cannot read");
    };
    if (s.wrong) return fails("another handle sees a foreign or doubled row");
    if (s.b[0] != b_have[0] or s.b[1] != b_have[1]) return fails("another handle's committed rows are gone or doubled");
    const m = mask(false);
    for (cands.items) |k| {
        if (!s.rows.eql(k.com.rows.intersectWith(m))) continue;
        if (s.ctr[0] != k.com.ctr[0] + b_ctr[0]) continue;
        if (place == .stores and s.ctr[1] != k.com.ctr[1] + b_ctr[1]) continue;
        emit(k);
    }
    if (next.items.len == 0) {
        why("others", s.rows);
        note("     counters seen {any}, of the other handle {any}\n", .{ s.ctr, b_ctr });
    }
    swap("saved rows differ");
}
/// #871: the R-Tree module can leave a read open. The next statement ends it.
fn endLeftRead() void {
    const h = env.a.sqlite_db.handle;
    var it = c.sqlite3_next_stmt(h, null);
    while (it != null) : (it = c.sqlite3_next_stmt(h, it)) if (c.sqlite3_stmt_busy(it) != 0) return;
    for (slots) |x| if (x.kind == .blob) return;
    if (c.sqlite3_get_autocommit(h) == 0 or c.sqlite3_txn_state(h, null) == c.SQLITE_TXN_NONE) return;
    note("      (#871: a read is open although nothing runs)\n", .{});
    if (!known.read_left) return fails("a read is open although nothing runs");
    seen871 += 1;
    _ = c.sqlite3_exec(h, "select count(*) from sqlite_schema", null, null, null);
}
fn checkOwn() void {
    endLeftRead();
    if (fail_what != null) return;
    const h = env.a.sqlite_db.handle;
    _ = h;
    const s = look(&env.a, env.look_a) catch |e| {
        note("  own query: {t}\n", .{e});
        for (cands.items) |k| if (allowed(&k, e, .{})) {
            if (e == error.Conflict and k.txn and !k.lost) emit(k.dropAll()) else {
                emit(k);
                if (hard(e) and (k.txn or k.has(.live))) emit(k.dropAll());
            }
        };
        return swap("the handle's own query fails");
    };
    if (s.wrong) return fails("the handle sees a foreign or doubled row");
    const m = mask(true);
    for (cands.items) |k| {
        if (k.lost) continue;
        if (!stale and !s.rows.eql(k.cur.rows.intersectWith(m))) continue;
        if (!stale and !b_acts and (s.ctr[0] != k.cur.ctr[0] + b_ctr[0] or (place == .stores and s.ctr[1] != k.cur.ctr[1] + b_ctr[1]))) continue;
        emit(k);
    }
    if (next.items.len == 0) {
        why("own query", s.rows);
        note("     counters seen {any}, of the other handle {any}\n", .{ s.ctr, b_ctr });
    }
    swap("own rows differ");
}
fn drain() void {
    while (env.sub.tryReceive(gpa) catch null) |x| {
        var g = x;
        defer g.deinit(gpa);
        const v = std.fmt.parseInt(i64, g.payload, 10) catch continue;
        if (v - env.base < 0 or v - env.base >= N) continue;
        const id: usize = @intCast(v - env.base);
        got[id] += 1;
        if (got[id] > 1 and !weak.isSet(id)) {
            note("  !! notified twice: {d}\n", .{id});
            fails("a notification arrives twice");
        }
        if (weak.isSet(id) or place == .memory and tab[id] != .note) continue;
        for (cands.items) |k| {
            if (k.com.rows.isSet(id)) break;
        } else {
            note("  !! notified, not saved: {d}\n", .{id});
            if (call_hurt and known.lost_messages) {
                seen_msgs += 1;
                continue;
            }
            fails("a notification arrives for a row that is not saved");
        }
    }
}

// ---------------------------------------------------------------- calls
var tbuf: [900]u8 = undefined;
fn txt(comptime fmt: []const u8, args: anytype) [:0]const u8 {
    return std.fmt.bufPrintSentinel(&tbuf, fmt, args, 0) catch unreachable;
}
fn errOf(r: anytype) ?anyerror {
    return if (r) |_| null else |e| e;
}
fn exec(text: [:0]const u8) ?anyerror {
    note(" {s}", .{text});
    return errOf(env.a.exec(text));
}
fn rowsText(t: T, n: usize, ids: *Set, w: *std.Io.Writer) void {
    for (0..n) |j| {
        const id = newId(t);
        ids.set(id);
        var b1: [60]u8 = undefined;
        w.print("{s}{s}", .{ if (j == 0) "" else ",", tuple(&b1, t, id) }) catch unreachable;
    }
}
fn quiet() bool { // nothing of A is open
    for (cands.items) |k| if (k.txn or k.lost) return false;
    return !anyOpen();
}
fn endSlot(i: usize, how: K) void {
    const s = &slots[i];
    if (s.kind == .blob) {
        const e = if (s.blob) |*x| errOf(x.close()) else null;
        note("  close blob {d}: {s}\n", .{ i, nm(e) });
        s.* = .{};
        return;
    }
    var e: ?anyerror = null;
    if (how == .reset) e = errOf(s.st.?.reset());
    note("  {t} {d} ({t}{s})", .{ how, i, s.kind, if (s.on) "" else ", not running" });
    if (how == .reset) note(" {s},", .{nm(e)});
    const e2 = errOf(s.st.?.finalize());
    note(" {s}\n", .{nm(e2)});
    if (how != .reset) e = e2 else if (e2 != null) note("  finalize after reset {s}\n", .{nm(e2)});
    armed = armed and disarmNow();
    if (s.kind == .write and s.on) {
        if (e != null) weak.setUnion(s.ids);
        applyEnd(i, e);
        s.* = .{};
        swap("an open write ends with a wrong result");
    } else s.* = .{};
}
var now_kind: Fault = .none;
var now_at: usize = 0;
fn disarmNow() bool {
    const k = now_kind;
    now_kind = .none;
    const hit = disarm(k, env.a.sqlite_db.handle);
    if (hit) note("  ({t} at {d})", .{ k, now_at });
    if (hit) hit_now = k;
    if (hit and (k == .io or k == .iosticky)) io_hit = true;
    if (hit and k != .none) hurt_hit = true;
    if (hit and k == .intr) intr = true;
    if (hit) was_hurt = true;
    // A statement that is prepared again inside its step leaves the engine's mark for no memory: the next call fails too. Known, nothing is lost.
    if (hit and (k == .mem1 or k == .memall) and c.sqlite3_errcode(env.a.sqlite_db.handle) & 0xff == c.SQLITE_NOMEM) _ = c.sqlite3_exec(env.a.sqlite_db.handle, "", null, null, null);
    return hit;
}
fn slotOf(x: u8, open: bool) ?usize {
    for (0..slots_n) |j| {
        const i = (x + j) % slots_n;
        if ((slots[i].kind == .none) != open) return i;
    }
    return null;
}
fn run(op: Op) void {
    const a = &env.a;
    const h = a.sqlite_db.handle;
    const k: K = @fromBackingInt(@intCast(op.k));
    if (used + 12 >= N) return;
    if (k == .orx and op.d % 4 == 1 and anyOpen() and (op.f != .none or (place == .stores and b_acts)) and known.or_fail) return; // #860: its rows are lost and it says Constraint
    if (quiet() and !b_txn) {
        was_hurt = false;
        b_acts = false;
        stale = false;
    }
    if (!anyOpen() and quiet()) intr = false;
    if (!anyWrite()) bad_commit = false;
    if (raw) {
        raw = false;
        for (cands.items) |x| raw = raw or x.txn;
    }
    if (!raw) call_sp = false;
    log = .{};
    want_slot = null;
    armed = false;
    note("  {t}", .{k});
    switch (k) {
        .step, .reset, .fin => if (slotOf(op.a, true) == null) return note(" -\n", .{}),
        .ret, .incret, .q, .fq, .blob => if (slotOf(op.a, false) == null) return note(" -\n", .{}),
        .b_ins, .b_inc, .b_beg, .b_commit, .b_rb, .b_ddl, .b_ckpt => if (env.b == null) return note(" -\n", .{}),
        .prepb, .resolve => if (place == .memory) return note(" -\n", .{}),
        else => {},
    }
    switch (k) {
        .b_ins, .b_inc, .b_beg, .b_commit, .b_rb, .b_ddl, .b_ckpt, .resolve, .backup, .sel => {},
        else => if (op.f != .none) {
            now_kind = op.f;
            now_at = op.at;
            armed = true;
            arm(op.f, h, op.at);
        },
    }
    defer {
        _ = disarmNow();
        armed = false;
    }
    switch (k) {
        .ins, .bad, .orx, .fkbad => {
            var t = pick(op.a);
            if (k == .fkbad) t = .c;
            if (k == .bad or k == .orx) if (isRt(t) or isFts(t)) {
                t = .t;
            };
            const n: usize = if (k == .fkbad) 1 else 1 + op.b % 3;
            var text: [600]u8 = undefined;
            var w = std.Io.Writer.fixed(&text);
            var ids: Set = .empty;
            const orx = if (k == .orx) ([_][]const u8{ "or rollback ", "or fail ", "or ignore ", "or rollback " })[op.d % 4] else "";
            w.print("insert {s}into {s} values ", .{ orx, cols(t) }) catch unreachable;
            rowsText(t, n, &ids, &w);
            var eff: Eff = .{ .rows = ids };
            if (k == .bad or k == .orx) w.print(",(1,1)", .{}) catch unreachable;
            if (k == .bad) eff.fails = .abort;
            if (k == .orx) eff.fails = switch (op.d % 4) {
                1 => .fail,
                2 => .no,
                else => .rollback,
            };
            if (k == .orx and op.d % 4 == 1) may_lose.setUnion(ids);
            if (k == .fkbad) {
                w.end = 0;
                w.print("insert into c values ({d},999)", .{env.base + @as(i64, @intCast(ids.findFirstSet().?))}) catch unreachable;
                fk_bad.setUnion(ids);
                if (!begun() or cands.items.len > 1) eff.fails = .no;
                eff.any = false;
            }
            w.writeByte(0) catch unreachable;
            const sql = text[0 .. w.end - 1 :0];
            var e: ?anyerror = null;
            const free = slotOf(op.d, false);
            if (op.d >= 128 and free != null and k != .fkbad) {
                // Stepped by hand; a statement that fails may stay as it is.
                const i = free.?;
                note(" {s} (slot {d})", .{ sql, i });
                if (a.prepare(sql)) |x| {
                    var st = x;
                    e = errOf(st.step());
                    if (e != null) slots[i] = .{ .kind = .write, .st = st, .ids = ids, .fails = eff.fails } else {
                        e = errOf(st.finalize());
                    }
                } else |x| e = x;
            } else e = exec(sql);
            armed = armed and disarmNow();
            note(": {s}\n", .{nm(e)});
            if (e != null) weak.setUnion(ids);
            if (k == .fkbad and e != null and e.? == error.Constraint) {
                for (cands.items) |x| if (!x.txn) emit(x);
                return swap("a failed insert");
            }
            if (k == .fkbad and e == null) {
                for (cands.items) |x| {
                    if (x.lost or (!x.txn and !x.has(.live) and !x.has(.undone) and !x.has(.lost))) continue;
                    var o = x;
                    o.cur.add(ids);
                    emit(o);
                }
                return swap("a foreign key violation is saved");
            }
            applyWrite(e, eff);
            swap("a write");
        },
        .ret, .incret => {
            const i = slotOf(op.a, false).?;
            const t = if (isFts(pick(op.b))) T.t else pick(op.b);
            var e: ?anyerror = null;
            var eff: Eff = .{ .slot = i };
            if (k == .ret) {
                e = errOf(openWrite(i, t, 2 + op.d % 3));
                eff.rows = slots[i].ids;
                note(" slot {d}: {t} {?d}..", .{ i, t, slots[i].ids.findFirstSet() });
            } else {
                const m: usize = if (place == .stores) op.b % 2 else 0;
                slots[i] = .{ .kind = .write };
                slots[i].ctr[m] = 1;
                const sql: [:0]const u8 = if (m == 0) "update main.ctr set n=n+1 returning n" else "update vector_store.ctr2 set n=n+1 returning n";
                note(" slot {d}: {s}", .{ i, sql });
                if (a.prepare(sql)) |x| {
                    slots[i].st = x;
                    e = errOf(slots[i].st.?.step());
                    slots[i].on = e == null;
                } else |x| e = x;
                eff.ctr = slots[i].ctr;
            }
            armed = armed and disarmNow();
            note(": {s}\n", .{nm(e)});
            if (e != null) {
                weak.setUnion(slots[i].ids);
                if (slots[i].st == null) slots[i] = .{} else if (op.d & 64 == 0) {
                    note("    finalized: {s}\n", .{nm(errOf(slots[i].st.?.finalize()))});
                    slots[i] = .{};
                }
            }
            applyWrite(e, eff);
            swap("a write with RETURNING");
        },
        .inc => {
            const m: usize = if (place == .stores) op.b % 2 else 0;
            const e = exec(if (m == 0) "update main.ctr set n=n+1" else "update vector_store.ctr2 set n=n+1");
            armed = armed and disarmNow();
            note(": {s}\n", .{nm(e)});
            var eff: Eff = .{};
            eff.ctr[m] = 1;
            applyWrite(e, eff);
            swap("a counter");
            if (e == null and !begun() and place != .memory and openQuery() and !was_hurt and !read_ended) kept[m] = true;
        },
        .fnins, .fnopen, .fnsel => {
            const t = pick(op.b);
            var ids: Set = .empty;
            var text: [600]u8 = undefined;
            var w = std.Io.Writer.fixed(&text);
            const inner = txt("{s}({d})", .{ if (k == .fnopen) "zopen" else "zins", op.d % 16 });
            if (k == .fnopen) want_slot = slotOf(op.a, false);
            var eff: Eff = .{};
            const what = op.a % 8; // 0..3 succeed, then a duplicate, then a failing function
            if (k == .fnsel) {
                eff.reads = true;
                w.print("select {s}{s} from (select 1 union all select 2)", .{ inner, if (what == 7) "+zfail(0)" else "" }) catch unreachable;
                if (what == 7) eff.fails = .abort;
            } else {
                const tt: T = if (isFts(t) or isRt(t)) .u else t;
                const n = 1 + op.b % 2;
                w.print("insert into {s} select id, r from (", .{sqlName(tt)}) catch unreachable;
                for (0..n) |j| {
                    const id = newId(tt);
                    ids.set(id);
                    w.print("{s}select {d} as id, {d} as r", .{ if (j == 0) "" else " union all ", env.base + @as(i64, @intCast(id)), rOf(id) }) catch unreachable;
                }
                {
                    const id = newId(tt);
                    ids.set(id);
                    w.print(" union all select {d}, {s}", .{ env.base + @as(i64, @intCast(id)), inner }) catch unreachable;
                }
                if (what == 4 or what == 5) w.print(" union all select 1, 1", .{}) catch unreachable;
                if (what >= 6) w.print(" union all select null, zfail({d})", .{if (what == 6) 0 else op.d % 5}) catch unreachable;
                if (what >= 4) eff.fails = .abort;
                w.print(")", .{}) catch unreachable;
                eff.rows = ids;
                outer_temp = tt == .tm;
                outer_write = true;
            }
            defer outer_temp = false;
            defer outer_write = false;
            w.writeByte(0) catch unreachable;
            inner_conflict = false;
            var e = exec(text[0 .. w.end - 1 :0]);
            const own = k != .fnsel and what == 7 and op.d % 5 != 0;
            armed = (armed and disarmNow()) or own;
            if (own and op.d % 5 == 4) intr = true;
            note(": {s}\n", .{nm(e)});
            if (e != null) {
                weak.setUnion(ids);
                weak.setUnion(log.rows);
                if (inner_conflict and e.? == error.SqliteError) e = error.Conflict;
            }
            applyWrite(e, eff);
            swap("a write that calls a function");
            armed = false;
        },
        .q, .fq => {
            const i = slotOf(op.a, false).?;
            const texts = [_][:0]const u8{ "select x from p", "select id from t union all select x from p", "select id from vector_store.v union all select id from t union all select x from p", "select rowid from ft union all select x from p", "select id from u union all select x from p", "pragma main.table_info(t)", "select id from temp.tm union all select x from p" };
            var j = op.b % texts.len;
            if (j == 2 and place != .stores) j = 1;
            if (j == 3 and place != .memory and known.module_read and !begun()) j = 4; // the handle stays stuck
            const sql = if (k == .q) texts[j] else txt("select zins({d}) from p", .{op.b % 16});
            note(" slot {d}: {s}", .{ i, sql });
            slots[i] = .{ .kind = if (k == .q) .query else .fquery };
            var e: ?anyerror = null;
            if (a.prepare(sql)) |x| {
                slots[i].st = x;
                if (slots[i].st.?.step()) |r| {
                    slots[i].on = r == .row;
                } else |y| e = y;
            } else |x| e = x;
            armed = armed and disarmNow();
            note(": {s}\n", .{nm(e)});
            if (e != null) {
                weak.setUnion(log.rows);
                if (slots[i].st) |*st| if (op.d & 1 == 0) {
                    st.finalize() catch {};
                    slots[i] = .{};
                };
                if (slots[i].st == null) slots[i] = .{};
            }
            applyWrite(e, .{ .reads = true });
            swap("a query starts");
        },
        .blob => {
            if (known.module_read and place != .memory and !begun()) return note(" -\n", .{});
            const i = slotOf(op.a, false).?;
            var e: ?anyerror = null;
            if (sqlite.Blob.open(&a.sqlite_db, "main", "bl", "x", 1)) |x| {
                slots[i] = .{ .kind = .blob, .blob = x, .on = true };
            } else |x| e = x;
            armed = armed and disarmNow();
            note(" slot {d}: {s}\n", .{ i, nm(e) });
            applyWrite(e, .{ .reads = true });
            swap("a blob handle opens");
        },
        .step => {
            const i = slotOf(op.a, true).?;
            const s = &slots[i];
            if (s.kind == .blob) {
                var x: [4]u8 = undefined;
                const e = if (op.b % 2 == 0) errOf(s.blob.?.read(&x, 0)) else errOf(s.blob.?.reopen(1));
                armed = armed and disarmNow();
                note(" blob {d}: {s}\n", .{ i, nm(e) });
                if (e != null and armed) {
                    for (cands.items) |x2| {
                        emit(x2);
                        if (x2.txn or x2.has(.live)) emit(x2.dropAll());
                    }
                    swap("a blob read");
                }
                return;
            }
            const was = s.on;
            const r = s.st.?.step();
            armed = armed and disarmNow();
            note(" {d} ({t}{s}): ", .{ i, s.kind, if (was) "" else ", not running" });
            if (r) |x| note("{t}\n", .{x}) else |x| note("{t}\n", .{x});
            const e = errOf(r);
            if (s.kind == .write) {
                if (!was) {
                    // It was refused and starts again.
                    s.on = e == null and r catch unreachable == .row;
                    if (e != null) weak.setUnion(s.ids);
                    applyWrite(e, .{ .rows = s.ids, .ctr = s.ctr, .slot = if (s.on) i else null, .any = true, .fails = s.fails });
                    return swap("a refused write runs again");
                }
                if (e == null and (r catch unreachable) == .row) {
                    for (cands.items) |x| if (x.w[i] != .lost or !x.lost) emit(x);
                    return swap("a write whose rows are lost goes on");
                }
                s.on = false;
                if (e != null) weak.setUnion(s.ids);
                end_step = true;
                applyEnd(i, e);
                end_step = false;
                return swap("an open write ends with a wrong result");
            }
            if (e != null or (r catch unreachable) == .done) s.on = false else s.on = true;
            if (e != null) weak.setUnion(log.rows);
            applyWrite(e, .{ .reads = true, .any = true });
            swap("a query goes on");
        },
        .reset, .fin => {
            note("\n", .{});
            endSlot(slotOf(op.a, true).?, k);
        },
        .begin, .begimm, .prepb => {
            if (k == .prepb and (held or begun())) return note(" -\n", .{});
            if (k == .begimm and anyOpen() and place == .stores and known.begin_immediate) return note(" -\n", .{});
            const e = errOf(if (k == .prepb) a.beginPreparable(.{ .writes = if (place == .stores) &.{ .main, .{ .store = .{ .kind = .vector, .name = "default" } }, .{ .store = .{ .kind = .graph, .name = "default" } } } else &.{.main} }) else if (op.d % 2 == 0) (if (k == .begin) a.begin() else a.beginImmediate()) else a.exec(if (k == .begin) "begin" else "begin immediate"));
            armed = armed and disarmNow();
            note("{s}: {s}\n", .{ if (op.d % 2 == 0) "" else " (sql)", nm(e) });
            applyBeginOf(e, k, op.d % 2 != 0);
            swap("begin");
            if (e == null) {
                preparable = k == .prepb;
                raw = k != .prepb and op.d % 2 != 0;
            }
        },
        .commit => {
            if (preparable) {
                xid_n += 1;
                xid = @splat(7);
                std.mem.writeInt(u64, xid[0..8], xid_n, .little);
                var e = errOf(a.prepareTransaction(xid));
                // Beside an open statement it is refused and changes nothing (#887).
                if (e != null and e.? == error.ObjectTransactionActive) {
                    armed = armed and disarmNow();
                    note(" (prepare): {s}\n", .{nm(e)});
                    if (!anyOpen()) return fails("a prepare is refused with no statement open");
                    for (cands.items) |x| emit(x);
                    return swap("refused prepare");
                }
                // A refused prepare drops the notifications of a write that is still open.
                if (e != null) for (cands.items) |x| may_lose.setUnion(x.cur.rows.differenceWith(x.com.rows));
                armed = armed and disarmNow();
                note(" (prepare): {s}\n", .{nm(e)});
                const list = env.r.?.preparedTransactions(gpa) catch &.{};
                defer gpa.free(list);
                if (e == null and list.len == 0) return fails("a prepared transaction is not listed");
                if (e == null and anyOpen()) return fails("a prepare beside an open statement");
                if (list.len != 0) {
                    if (e != null) note("  it is prepared all the same\n", .{});
                    e = null;
                    held = true;
                }
                for (cands.items) |x| if (e) |y| {
                    if (x.txn and !allowed(&x, y, .{ .any = true })) continue;
                    emit(x);
                    if (x.txn) {
                        emit(x.dropAll());
                        var o = x.dropAll();
                        o.closed();
                        emit(o);
                        for (&o.w) |*w| if (w.* == .lost) {
                            w.* = .undone;
                        };
                        emit(o);
                        if (y == error.CantOpen) { // its rows in TEMP tables can stay saved
                            var in_temp: Set = .empty;
                            for (0..used) |j| if (tab[j] == .tm) in_temp.set(j);
                            o.com.rows.setUnion(x.cur.rows.intersectWith(in_temp));
                            o.cur = o.com;
                            emit(o);
                        }
                    }
                } else if (x.txn and !x.lost and bothEmpty(&x)) {
                    var o = x;
                    o.prep = .{ .rows = x.cur.rows.differenceWith(x.com.rows) };
                    may_lose.setUnion(o.prep.?.rows);
                    weak.setUnion(o.prep.?.rows);
                    for (&o.prep.?.ctr, x.cur.ctr, x.com.ctr) |*p, q, z| p.* = q - z;
                    var temp: Set = .empty;
                    for (0..used) |j| if (tab[j] == .tm) temp.set(j);
                    o.com.rows.setUnion(o.prep.?.rows.intersectWith(temp));
                    o.prep.?.rows = o.prep.?.rows.differenceWith(temp);
                    o.cur = o.com;
                    o.closed();
                    for (&o.w) |*w| if (w.* == .live) {
                        w.* = .undone;
                    };
                    emit(o);
                };
                swap("prepare");
                if (e == null) preparable = false else {
                    const y = errOf(a.rollback());
                    note("  rollback: {s}\n", .{nm(y)});
                    preparable = false;
                    applyRollback(y);
                    swap("rollback after a failed prepare");
                }
                return;
            }
            const e = errOf(if (op.d % 2 == 0) a.commit() else a.exec("commit"));
            armed = armed and disarmNow();
            note("{s}: {s}\n", .{ if (op.d % 2 == 0) "" else " (sql)", nm(e) });
            applyCommit(e);
            swap("commit");
        },
        .rollback => {
            const e = errOf(if (op.d % 2 == 0) a.rollback() else a.exec("rollback"));
            armed = armed and disarmNow();
            note("{s}: {s}\n", .{ if (op.d % 2 == 0) "" else " (sql)", nm(e) });
            applyRollback(e);
            swap("rollback");
            if (e == null) preparable = false;
        },
        .sp, .rel, .rto => {
            const name = ([_][:0]const u8{ "s0", "s1", "s2" })[op.a % 3];
            const e = errOf(if (op.d % 2 == 0) switch (k) {
                .sp => a.savepoint(name),
                .rel => a.releaseSavepoint(name),
                else => a.rollbackToSavepoint(name),
            } else a.exec(txt("{s} {s}", .{ switch (k) {
                .sp => "savepoint",
                .rel => "release",
                else => "rollback to",
            }, name })));
            armed = armed and disarmNow();
            note(" {s}{s}: {s}\n", .{ name, if (op.d % 2 == 0) "" else " (sql)", nm(e) });
            if (e == null and k == .sp) for (cands.items) |x| if (x.n == 5) { // out of range of the reference
                broken = true;
                return;
            };
            if (e == null and k == .sp and begun() and op.d % 2 == 0) call_sp = true;
            if (e == null and k == .sp and !begun()) raw = op.d % 2 != 0;
            applySavepoint(k, @intCast(op.a % 3 + 1), e);
            swap("a savepoint command");
        },
        .kv, .node, .vec, .note => {
            const t: T = switch (k) {
                .kv => .kv,
                .node => .node,
                .vec => .vec,
                else => .note,
            };
            if (k == .note and raw) {
                // #852: a transaction that SQL text began holds no messages, so the call is refused.
                for (cands.items) |x| if (!x.txn or x.lost) return note(" -\n", .{});
                if (call_sp or was_hurt or armed) return note(" -\n", .{});
                const e = errOf(a.notify("m", "0"));
                note(" (SQL text began): {s}\n", .{nm(e)});
                if (e == null) return fails("notify is accepted in a transaction that SQL text began");
                return;
            }
            const id = newId(t);
            var b1: [24]u8 = undefined;
            const text = std.fmt.bufPrint(&b1, "{d}", .{env.base + @as(i64, @intCast(id))}) catch unreachable;
            const e = errOf(switch (k) {
                .kv => a.kvPut("n", text, "x"),
                .node => a.putGraphNode(.{ .graph_name = "gr", .node_id = text, .kind = "k" }),
                .vec => a.putVector("vv", text, .{ .f32 = &.{ 1, 2 } }),
                else => a.notify("m", text),
            });
            armed = armed and disarmNow();
            note(" {d}: {s}\n", .{ id, nm(e) });
            if (k == .note and e == null) {
                for (cands.items) |x| {
                    if (x.lost) continue;
                    var o = x;
                    o.cur.rows.set(id);
                    if (!x.txn) {
                        if (x.has(.live) or x.has(.undone) or x.has(.lost)) emit(o);
                        o.com.rows.set(id);
                    }
                    emit(o);
                }
                return swap("notify");
            }
            applyWrite(e, .{ .rows = one(id), .busy = anyWrite(), .call = true });
            swap("a Zova call");
        },
        .fnread => {
            if (!design.function_reads) return note(" -\n", .{});
            const t = pick(op.b);
            const tt: T = if (isFts(t) or isRt(t)) .u else t;
            var ids: Set = .empty;
            for (0..3) |_| ids.set(newId(tt));
            var id: [3]usize = undefined;
            var it = ids.iterator(.{});
            for (&id) |*x| x.* = it.next().?;
            read_err = null;
            outer_write = true;
            var e = exec(txt("insert into {s} select id, r from (select {d} as id, {d} as r union all select {d}, zread({d}) union all select {d}, {d})", .{ sqlName(tt), env.base + @as(i64, @intCast(id[0])), rOf(id[0]), env.base + @as(i64, @intCast(id[1])), op.d % 4, env.base + @as(i64, @intCast(id[2])), rOf(id[2]) }));
            outer_write = false;
            const hit = armed;
            armed = armed and disarmNow();
            _ = hit;
            note(": {s}\n", .{nm(e)});
            if (e != null) weak.setUnion(ids);
            if (e != null and read_err != null and e.? == error.Constraint) e = error.SqliteError;
            applyWrite(e, .{ .rows = ids, .any = read_err != null });
            if (e != null and read_err != null) for (cands.items) |x| {
                if (x.txn and !x.lost) emit(x.dropAll());
                if (!x.txn and x.has(.live)) emit(x.dropAll());
            };
            swap("a write whose function reads");
        },
        .trg => {
            const id = newId(.trg);
            var ids = one(id);
            const x = env.base + @as(i64, @intCast(id));
            var e: ?anyerror = null;
            if (op.b % 2 == 0) {
                e = exec(txt("select zova_trgm_put('ix','{d}','record','m','{d}','some word{d}')", .{ x, x, id }));
            } else {
                const id2 = newId(.u);
                ids.set(id2);
                e = exec(txt("insert into u select {d}, case when zova_trgm_put('ix','{d}','record','m','{d}','some word{d}') is null then 2 else 2 end", .{ env.base + @as(i64, @intCast(id2)), x, x, id }));
            }
            armed = armed and disarmNow();
            note(": {s}\n", .{nm(e)});
            if (!armed and e != null and e.? == error.SqliteError and (b_acts or b_txn or held or was_hurt)) e = if (b_txn or held) error.Busy else error.Conflict; // it hides which one
            applyWrite(e, .{ .rows = ids, .busy = anyWrite() });
            swap("a trigram call");
        },
        .fnend => {
            const which: usize = op.a % ends_n.len;
            // In a write: rollback and rollback to are #859; a begin whose write fails is #844.
            const in_write = op.b % 2 == 0 and !((which == 1 or which == 5) and known.function_ends);
            const by_call = op.d % 2 != 0;
            const pass = op.d & 2 != 0;
            const then_fails = in_write and op.d & 12 == 0;
            if ((which == 6 or which == 3) and anyOpen() and place == .stores and known.begin_immediate) return note(" -\n", .{});
            // #878: a savepoint in a query's function is refused, except in a transaction.
            const no_sp = which == 3 and place != .memory and (!begun() or c.sqlite3_get_autocommit(h) != 0);
            if (no_sp and (known.query_savepoint or in_write)) return note(" -\n", .{});
            for (cands.items) |x| if (which == 3 and x.n == 5) return note(" -\n", .{}); // it has to end before the query does
            end_ran = false;
            end_began = false;
            end_err = null;
            var ids: Set = .empty;
            var e: ?anyerror = null;
            const was = begun();
            var was_lost = false;
            for (cands.items) |x| was_lost = was_lost or x.lost;
            if (in_write) {
                const t = pick(op.b / 2);
                const tt: T = if (isFts(t) or isRt(t)) .u else t;
                const id1 = newId(tt);
                const id2 = newId(tt);
                ids.set(id1);
                ids.set(id2);
                silent.setUnion(ids);
                weak.setUnion(ids);
                outer_write = true;
                e = exec(txt("insert into {s} select id, r from (select {d} as id, {d} as r union all select {d}, zend({d},{d},{d}){s})", .{ sqlName(tt), env.base + @as(i64, @intCast(id1)), if (by_call) rOf(id1) else @as(u8, 2), env.base + @as(i64, @intCast(id2)), which, @intFromBool(by_call), @intFromBool(pass), if (then_fails) " union all select null, zfail(0)" else "" }));
                outer_write = false;
            } else e = exec(txt("select zend({d},{d},{d}) from p limit 1", .{ which, @intFromBool(by_call), @intFromBool(pass) }));
            armed = armed and disarmNow();
            note(": {s}\n", .{nm(e)});
            if (end_ran and no_sp) {
                if (end_err == null) return fails("a savepoint in a query's function is not refused");
                if (end_err.? != error.Misuse and !(was_lost and end_err.? == error.Conflict) and !(anyWrite() and end_err.? == error.Busy) and !hard(end_err.?)) return fails("a savepoint in a query's function fails with another error");
            }
            if (end_ran and !no_sp and !(design.refuses and in_write)) {
                outer_now = if (in_write) .write else .query;
                defer outer_now = .none;
                switch (which) {
                    0 => applyCommit(end_err),
                    1 => applyRollback(end_err),
                    3 => applySavepoint(.sp, 1, end_err),
                    4 => applySavepoint(.rel, 1, end_err),
                    5 => applySavepoint(.rto, 1, end_err),
                    else => applyBegin(end_err, which == 6, !by_call),
                }
                inner_swap = true;
                defer inner_swap = false;
                swap("a function begins or ends a transaction");
                if (fail_what != null) return;
                if (end_err == null) {
                    if (which <= 1) preparable = false;
                    if (!was and which != 0 and which != 1 and which != 4 and which != 5) {
                        end_began = true;
                        raw = !by_call;
                        preparable = false;
                    }
                }
            }
            if (e != null) weak.setUnion(ids);
            applyWrite(e, .{ .rows = ids, .reads = !in_write, .any = !in_write, .fails = if (then_fails or (pass and end_err != null) or (in_write and which == 1 and !design.refuses)) .abort else .no });
            end_began = false;
            swap("a statement whose function begins or ends a transaction");
        },
        .prag => {
            const e = exec("pragma main.user_version");
            armed = armed and disarmNow();
            note(": {s}\n", .{nm(e)});
            applyWrite(e, .{ .reads = true });
            swap("a pragma");
        },
        .sel => {
            note("\n", .{});
            checkOwn();
        },
        .a_ckpt => {
            const e = errOf(a.checkpoint(.passive));
            armed = armed and disarmNow();
            note(": {s}\n", .{nm(e)});
            applyWrite(e, .{ .reads = true, .any = true });
            swap("a checkpoint");
        },
        .a_ddl => {
            const e = exec(if (op.a % 2 == 0) "create table if not exists main.zz(x)" else "drop table if exists main.zz");
            armed = armed and disarmNow();
            note(": {s}\n", .{nm(e)});
            applyWrite(e, .{ .any = e != null and e.? == error.Locked });
            swap("a schema change");
        },
        .backup => {
            if (op.d % 3 != 0) return note(" -\n", .{});
            env.backups += 1;
            const path = env.dir.path(txt("copy{d}.zova", .{env.backups})) catch unreachable;
            const e = errOf(a.backupTo(path, .{}));
            note(": {s} [{s}]\n", .{ nm(e), c.sqlite3_errmsg(h) });
            if (e == null and place == .file) {
                var copy = Database.openWithOptions(path, .{}) catch return fails("a backup does not open");
                defer copy.deinit();
                const s = look(&copy, env.look_r) catch return fails("a backup cannot be read");
                for (cands.items) |x| {
                    // The copy is of the moment that the own transaction or open query reads.
                    if (s.rows.eql(x.com.rows.intersectWith(mask(false))) and (s.b[0] == b_have[0] or ((x.txn or anyOpen()) and s.b[0] < b_have[0]))) emit(x);
                }
                if (next.items.len == 0 and known.backup and held and anyOpen()) {
                    for (cands.items) |x| emit(x);
                }
                if (next.items.len == 0) why("backup", s.rows);
                return swap("a backup's rows differ");
            }
            for (cands.items) |x| if (e == null or allowed(&x, e.?, .{ .any = anyOpen() or x.txn or place == .stores })) emit(x);
            swap("a backup");
        },
        .resolve => {
            if (!held or begun() or anyWrite()) return note(" -\n", .{});
            const by = if (op.b % 2 == 0) a else &env.r.?;
            if (op.b % 2 != 0) b_acts = true;
            const commits = op.a % 4 != 0;
            const answer = by.resolvePrepared(xid, if (commits) .commit else .abort);
            const e = errOf(answer);
            if (answer) |z| {
                if (z.outcome == .unknown) return fails("a prepared transaction is unknown when it is resolved");
            } else |_| {}
            note(" {s}: {s}\n", .{ if (commits) "commit" else "abort", nm(e) });
            if (e) |x| {
                if (x != error.Busy and x != error.Conflict and !anyOpen()) fails("a prepared transaction cannot be resolved");
                return;
            }
            held = false;
            if (anyOpen()) stale = true;
            applyResolve(commits);
            swap("resolve");
        },
        .b_ins, .b_inc, .b_beg, .b_commit, .b_rb, .b_ddl, .b_ckpt => {
            const b = &env.b.?;
            var e: ?anyerror = null;
            const pend = if (b_txn) &b_pend else &b_have;
            const pctr = if (b_txn) &b_pctr else &b_ctr;
            switch (k) {
                .b_ins => {
                    b_row += 1;
                    const t = pick(op.a);
                    var b1: [60]u8 = undefined;
                    const text = if (t == .tm or isFts(t)) txt("insert into u values ({d},2)", .{b_row}) else txt("insert into {s} values {s}", .{ sqlName(t), (switch (t) {
                        .rt, .vrt => std.fmt.bufPrint(&b1, "({d},1,2)", .{b_row}),
                        else => std.fmt.bufPrint(&b1, "({d},1)", .{b_row}),
                    }) catch unreachable });
                    note(" {s}", .{text});
                    e = errOf(b.exec(text));
                    if (e == null) {
                        pend[0] += 1;
                        pend[1] += b_row - (1 << 40);
                    }
                },
                .b_inc => {
                    const m: usize = if (place == .stores) op.b % 2 else 0;
                    e = errOf(b.exec(if (m == 0) "update main.ctr set n=n+1" else "update vector_store.ctr2 set n=n+1"));
                    if (e == null and kept[m] and openQuery()) {
                        if (!known.gives_up) return fails("another handle writes a file that is kept for an open query");
                        seen875 += 1; // nothing is lost: the own write after it gets Conflict
                    }
                    if (e == null) pctr[m] += 1;
                },
                .b_beg => if (!b_txn) {
                    e = errOf(if (op.a % 2 == 0) b.begin() else b.beginImmediate());
                    if (e == null) {
                        b_txn = true;
                        b_pend = .{ 0, 0 };
                        b_pctr = .{ 0, 0 };
                    }
                },
                .b_commit, .b_rb => if (b_txn) {
                    e = errOf(if (k == .b_commit) b.commit() else b.rollback());
                    if (e == null and k == .b_commit) {
                        for (&b_have, b_pend) |*x, y| x.* += y;
                        for (&b_ctr, b_pctr) |*x, y| x.* += y;
                    }
                    if (e != null) b.rollback() catch {};
                    b_txn = false;
                },
                .b_ddl => e = errOf(b.exec(if (op.a % 2 == 0) "create table if not exists main.zy(x)" else "drop table if exists main.zy")),
                else => e = errOf(b.checkpoint(if (op.a % 2 == 0) .passive else .truncate)),
            }
            note(": {s}\n", .{nm(e)});
            const was = b_txn or (e != null and (k == .b_commit or k == .b_rb));
            if (e == null) b_acts = true;
            if (e) |x| {
                if (b_txn and x == error.Conflict) {
                    b.rollback() catch {};
                    b_txn = false;
                }
                if (k == .b_ckpt and was) return;
                const mine = !quiet() or held or was or k == .b_ckpt;
                if (!(mine and (x == error.Busy or x == error.Conflict)) and !(x == error.Conflict and k != .b_ins)) fails("another handle is refused for no reason");
            }
        },
    }
}

// ---------------------------------------------------------------- one sequence
fn openDb(p: Place) !void {
    place = p;
    env.dir = membership.Dir.init();
    env.base = 1000;
    env.backups = 0;
    const main = try env.dir.path("main.zova");
    if (p == .memory) env.a = try Database.createMemory() else {
        env.a = try Database.create(main);
        if (p == .stores) {
            try zova.createVectorStore(try env.dir.path("v.zova"));
            try zova.createGraphStore(try env.dir.path("g.zova"));
            try env.a.bindVectorStore(try env.dir.path("v.zova"));
            try env.a.bindGraphStore(try env.dir.path("g.zova"));
        }
    }
    const a = &env.a;
    try a.exec("pragma foreign_keys=on; create table p(x integer primary key); insert into p values (1),(2),(3); create table t(id integer primary key, r); insert into t values (1,1); create table u(id integer primary key, r); insert into u values (1,1); create table c(id integer primary key, r references p(x) deferrable initially deferred); insert into c values (1,1); create table ctr(n); insert into ctr values (0); create table bl(id integer primary key, x blob); insert into bl values (1, zeroblob(9000)); create virtual table ft using fts5(x); create virtual table rt using rtree(id,lo,hi); create virtual table tg using fts5(x, tokenize='trigram')");
    try a.installExtension("trgm");
    try a.exec("select zova_trgm_create_index('ix')");
    if (p == .stores) try a.exec("create table vector_store.v(id integer primary key, r); insert into vector_store.v values (1,1); create table vector_store.ctr2(n); insert into vector_store.ctr2 values (0); create table graph_store.g(id integer primary key, r); insert into graph_store.g values (1,1); create virtual table vector_store.vft using fts5(x); create virtual table vector_store.vrt using rtree(id,lo,hi)");
    try a.createGraph("gr");
    try a.createVectorCollection("vv", .{ .dimensions = 2, .metric = .l2 });
    try a.exec("create trigger tt after insert on t when new.r=1 begin select zova_notify('m', cast(new.id as text)); end");
    try a.trackTable("t", .{ .keys = 1_000_000, .bytes = 1_000_000_000 });
    _ = try a.registerTrackingConsumer("t", "reader", .{});
    if (p == .stores) try a.exec("create trigger vector_store.tv after insert on v when new.r=1 begin select zova_notify('m', cast(new.id as text)); end");
    env.r = null;
    env.b = null;
    if (p != .memory) {
        a.deinit();
        env.a = try Database.openWithOptions(main, .{ .busy_timeout_ms = 1 });
        env.r = try Database.openWithOptions(main, .{ .busy_timeout_ms = 200 });
        if (!no_b) env.b = try Database.openWithOptions(main, .{ .busy_timeout_ms = 1 });
        try a.exec("pragma foreign_keys=on");
    }
    try a.exec("create temp table tm(id integer primary key, r); insert into tm values (1,1)");
    if (tiny_cache) { // changes are written before the commit, and pages are read again
        try a.exec("pragma main.cache_size=1; pragma temp.cache_size=1; pragma cache_spill=1");
        if (p == .stores) try a.exec("pragma vector_store.cache_size=1; pragma graph_store.cache_size=1");
    }
    const h = a.sqlite_db.handle;
    _ = c.sqlite3_create_function_v2(h, "zread", 1, c.SQLITE_UTF8, null, readFn, null, null, null);
    _ = c.sqlite3_create_function_v2(h, "zins", 1, c.SQLITE_UTF8, null, insFn, null, null, null);
    _ = c.sqlite3_create_function_v2(h, "zopen", 1, c.SQLITE_UTF8, null, openFn, null, null, null);
    _ = c.sqlite3_create_function_v2(h, "zend", 3, c.SQLITE_UTF8, null, endFn, null, null, null);
    _ = c.sqlite3_create_function_v2(h, "zfail", 1, c.SQLITE_UTF8, null, failFn, null, null, null);
    env.sub = try a.listen("m");
    slots = @splat(.{});
    io_hit = false;
    hurt_hit = false;
    call_hurt = false;
    b_acts = false;
    b_txn = false;
    b_row = 1 << 40;
    b_have = .{ 0, 0 };
    b_ctr = .{ 0, 0 };
    held = false;
    raw = false;
    preparable = false;
    stale = false;
    intr = false;
    now_kind = .none;
    env.look_a = try lookText(true);
    env.look_r = try lookText(false);
    cands.clearRetainingCapacity();
    next.clearRetainingCapacity();
    try cands.append(gpa, .{});
}
fn lookText(own: bool) ![:0]const u8 {
    var w: std.Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    const o = &w.writer;
    const range = "between ?1 and ?1+159";
    for ([_]T{ .t, .u, .c, .rt, .vrt, .v, .g, .tm }) |t| {
        if ((t == .v or t == .g or t == .vrt) and place != .stores) continue;
        if (t == .tm and !own) continue;
        try o.print("select {d}, id, 0 from {s} where id " ++ range ++ " union all ", .{ @backingInt(t), sqlName(t) });
    }
    for ([_]T{ .ft, .tg, .vft }) |t| {
        if (t == .vft and place != .stores) continue;
        try o.print("select {d}, rowid, 0 from {s} where rowid " ++ range ++ " union all ", .{ @backingInt(t), sqlName(t) });
    }
    try o.print("select {d}, cast(document_id as integer), 0 from main._zova_ext_trgm_documents where cast(document_id as integer) " ++ range ++ " union all ", .{@backingInt(T.trg)});
    try o.print("select {d}, cast(cast(key as text) as integer), 0 from main._zova_kv where cast(cast(key as text) as integer) " ++ range ++ " union all ", .{@backingInt(T.kv)});
    try o.print("select {d}, cast(node_id as integer), 0 from {s}._zova_graph_nodes where cast(node_id as integer) " ++ range ++ " union all ", .{ @backingInt(T.node), if (place == .stores) "graph_store" else "main" });
    try o.print("select {d}, cast(vector_id as integer), 0 from {s}._zova_vectors where cast(vector_id as integer) " ++ range ++ " union all ", .{ @backingInt(T.vec), if (place == .stores) "vector_store" else "main" });
    try o.print("select 97, n, 0 from main.ctr", .{});
    if (place == .stores) try o.print(" union all select 98, n, 0 from vector_store.ctr2", .{});
    if (!own) {
        try o.print(" union all select 99, count(*), coalesce(sum(id - 1099511627776), 0) from (select id from t where id > 1099511627776 union all select id from u where id > 1099511627776 union all select id from c where id > 1099511627776 union all select id from rt where id > 1099511627776", .{});
        if (place == .stores) try o.print(" union all select id from vector_store.v where id > 1099511627776 union all select id from graph_store.g where id > 1099511627776 union all select id from vector_store.vrt where id > 1099511627776", .{});
        try o.print(")", .{});
    }
    try o.writeByte(0);
    const all = try w.toOwnedSlice();
    return all[0 .. all.len - 1 :0];
}
fn shut() void {
    for (&slots) |*s| {
        if (s.st) |*x| x.finalize() catch {};
        if (s.blob) |*x| x.close() catch {};
        s.* = .{};
    }
    env.sub.deinit();
    if (env.b) |*x| x.deinit();
    if (env.r) |*x| x.deinit();
    env.a.deinit();
    gpa.free(env.look_a.ptr[0 .. env.look_a.len + 1]);
    gpa.free(env.look_r.ptr[0 .. env.look_r.len + 1]);
    env.dir.deinit();
}
var hit_now: Fault = .none;
var io_hit = false; // since the database was opened
var seen871: usize = 0;
var seen875: usize = 0;
var seen_msgs: usize = 0;
var call_hurt = false; // a begin or a blob call outside a transaction met an injected failure
var hurt_hit = false; // any injected failure since the database was opened
/// Nothing of the caller is open, but a module's own statement still runs: the handle keeps its hidden read (#854).
fn moduleHolds() bool {
    const h = env.a.sqlite_db.handle;
    note("  handle: autocommit {d}, transaction state {d}\n", .{ c.sqlite3_get_autocommit(h), c.sqlite3_txn_state(h, null) });
    if (c.sqlite3_get_autocommit(h) != 0) return false;
    var s = c.sqlite3_next_stmt(h, null);
    while (s != null) : (s = c.sqlite3_next_stmt(h, s)) if (c.sqlite3_stmt_busy(s) != 0) {
        note("  still running: {s}\n", .{if (c.sqlite3_sql(s)) |x| std.mem.span(x) else "a blob"});
        return true;
    };
    // The module's statement has ended since, unseen by Zova: the read stays all the same.
    for ([_][]const u8{ "blob slot", "from ft", "into ft", "from vft", "into vft", "from tg", "into tg", "from rt", "into rt", "into vrt", "from vrt", "[fn ft", "[fn vft", "[fn rt", "[fn vrt", "[fn tg" }) |x|
        if (std.mem.indexOf(u8, trace.items, x) != null) return true;
    return false;
}
/// Runs the calls, ends everything and looks at what is left.
fn many(d: *Database, sql: [:0]const u8) i64 {
    var q = d.prepare(sql) catch return -1;
    defer q.finalize() catch {};
    _ = q.step() catch return -2;
    return q.columnInt64(0);
}
fn sequence(ops: []const Op) void {
    sequence1(ops);
    if (fail_what != null and place != .memory and !anyOpen() and moduleHolds()) {
        broken = true;
    }
    if (broken) fail_what = null; // the caller opens a new database
}
fn inTransaction() bool {
    const last = cands.items[cands.items.len - 1];
    return last.txn and !last.lost;
}
fn autocommit() bool {
    return c.sqlite3_get_autocommit(env.a.sqlite_db.handle) != 0;
}
fn sequence1(ops: []const Op) void {
    told = false;
    kept = .{ false, false };
    broken = false;
    env.base += N;
    used = 0;
    got = @splat(0);
    weak = .empty;
    may_lose = .empty;
    silent = .empty;
    fk_bad = .empty;
    fail_what = null;
    trace.clearRetainingCapacity();
    for (cands.items) |*k| {
        k.com.rows = .empty;
        k.cur = k.com;
    }
    for (ops) |op| {
        const from = trace.items.len;
        const inside = inTransaction();
        hit_now = .none;
        run(op);
        if (!inside and hit_now != .none) switch (@as(K, @fromBackingInt(@intCast(op.k)))) {
            .begin, .begimm, .sp, .blob => call_hurt = true,
            else => {},
        };
        if (broken) return;
        if (std.mem.indexOf(u8, trace.items[from..], "Conflict") != null) told = true;
        if (begun() or !openQuery() or was_hurt or std.mem.indexOf(u8, trace.items[from..], "Conflict") != null) kept = .{ false, false }; // a refused write gives the reservation up
        if (!openQuery()) read_ended = false else if (begun() or inside or std.mem.indexOf(u8, trace.items[from..], "commit") != null or std.mem.indexOf(u8, trace.items[from..], "rollback") != null) {
            read_ended = true;
            kept = .{ false, false };
        }
        endLeftRead();
        if (fail_what != null) return;
        if (held) {
            const list = env.r.?.preparedTransactions(gpa) catch &.{};
            defer gpa.free(list);
            if (list.len == 0) return fails("a prepared transaction has disappeared");
        }
        drain();
        checkOthers();
        if (fail_what != null) return;
    }
    note("  -- end\n", .{});
    armed = false;
    if (!anyOpen() and quiet()) intr = false;
    if (b_txn) run(.{ .k = @backingInt(K.b_rb), .a = 0, .b = 0, .d = 0, .f = .none, .at = 0 });
    const before = ops.len % 2 == 0;
    for (0..2) |i| {
        if ((i == 0) == before) {
            for (0..slots_n) |j| if (slots[j].kind != .none) {
                endSlot(j, .fin);
                if (fail_what != null) return;
            };
            continue;
        }
        // The caller ends its transaction, if it thinks it has one.
        var in = false;
        for (cands.items) |k| in = in or k.txn or k.lost;
        if (in) {
            if (!preparable) run(.{ .k = @backingInt(K.commit), .a = 0, .b = 0, .d = 0, .f = .none, .at = 0 });
            if (fail_what != null) return;
            in = false;
            for (cands.items) |k| in = in or k.txn or k.lost;
            if (in) run(.{ .k = @backingInt(K.rollback), .a = 0, .b = 0, .d = 0, .f = .none, .at = 0 });
        }
        if (fail_what != null) return;
    }
    if (intr and !quiet()) { // the interrupt held as long as something was open
        intr = false;
        run(.{ .k = @backingInt(K.rollback), .a = 0, .b = 0, .d = 0, .f = .none, .at = 0 });
        if (fail_what != null) return;
    }
    if (!quiet()) return fails("still in a transaction");
    drain();
    checkOthers();
    if (fail_what != null) return;
    if (held) run(.{ .k = @backingInt(K.resolve), .a = 1, .b = 1, .d = 0, .f = .none, .at = 0 });
    if (fail_what != null) return;
    b_acts = false;
    stale = false;
    checkOwn();
    checkOthers();
    if (fail_what != null) return;
    // Everything works again, on both handles, and is saved.
    run(.{ .k = @backingInt(K.ins), .a = 0, .b = 1, .d = 0, .f = .none, .at = 0 });
    if (fail_what == null) {
        run(.{ .k = @backingInt(K.b_ins), .a = 1, .b = 0, .d = 0, .f = .none, .at = 0 });
        checkOthers();
        checkOwn();
    }
    if (fail_what != null) return;
    var certain = mask(true);
    for (cands.items) |k| if (!k.com.rows.intersectWith(certain).eql(cands.items[0].com.rows.intersectWith(certain)) or !std.meta.eql(k.com.ctr, cands.items[0].com.ctr)) return fails("the reference is still undecided");
    for (0..used) |i| if (tab[i] == .note) {
        for (cands.items) |k| {
            if (!k.com.rows.isSet(i)) break;
        } else certain.set(i);
    };
    drain();
    if (fail_what != null) return;
    const both = cands.items[0].com.rows.intersectWith(certain);
    const saved = &both;
    for (0..used) |i| if (saved.isSet(i) and !may_lose.isSet(i) and !silent.isSet(i) and (tab[i] == .t or tab[i] == .v or tab[i] == .note) and got[i] == 0) {
        note("  !! saved, not notified: {d}\n", .{i});
        return fails("a saved row's notification is lost");
    };
    if (sqlite.holding.load(.monotonic) != 0) return fails("notifications are still held");
    // Change tracking has the key of each saved row.
    var tracked: Set = .empty;
    var page = env.a.readTrackingPage(gpa, "t", "reader", null, .{ .limit = 1000, .rows = false }) catch |e| {
        note("  tracking: {t}\n", .{e});
        return fails("change tracking cannot be read");
    };
    defer page.deinit();
    for (page.entries) |x| {
        const l = x.key[0].integer - env.base;
        if (l >= 0 and l < N) tracked.set(@intCast(l));
    }
    env.a.acknowledgeTracking("t", "reader", page.ack_revision) catch |e| {
        note("  tracking: {t}\n", .{e});
        return fails("change tracking cannot be acknowledged");
    };
    for (0..used) |i| if (saved.isSet(i) and tab[i] == .t and !tracked.isSet(i)) {
        note("  !! saved, not tracked: {d}\n", .{i});
        return fails("a saved row is not tracked");
    };
    checkFile();
}

/// SQLite's own check of the file, indexes and full-text tables included.
fn checkFile() void {
    var q = env.a.prepare("pragma quick_check") catch return fails("the file check cannot start");
    defer q.finalize() catch {};
    while ((q.step() catch return fails("the file check fails")) == .row) {
        const x = q.columnText(0);
        if (std.mem.eql(u8, x, "ok")) continue;
        if (io_hit and std.mem.indexOf(u8, x, "malformed inverted index for FTS5") != null) {
            broken = true; // #863; a new database follows
            return;
        }
        if (hurt_hit and (std.mem.indexOf(u8, x, "malformed inverted index for FTS5") != null or std.mem.indexOf(u8, x, "fts5: checksum mismatch") != null)) {
            broken = true;
            return;
        }
        note("  !! file check: {s}\n", .{x});
        fails("the file check complains");
    }
}

/// Each sequence has its own mix of calls and, half the time, few different tables.
var mix: [weights.len]u8 = undefined;
var pool: ?[4]u8 = null;
/// Mixes of steps for one question each (ZBIAS). `hurt` is one in how many steps gets an injected failure, `only` the calls that get it.
const Focus = struct { name: []const u8, ops: []const struct { K, u8 }, hurt: u8, only: []const K = &.{} };
const focus = [_]Focus{
    // a call of Zova fails inside the caller's transaction, and undoing it fails too
    .{ .name = "lose", .hurt = 2, .only = &.{ .kv, .node, .vec, .trg, .fnread }, .ops = &.{ .{ .q, 3 }, .{ .ret, 14 }, .{ .begin, 9 }, .{ .sp, 3 }, .{ .ins, 7 }, .{ .kv, 6 }, .{ .node, 5 }, .{ .vec, 5 }, .{ .trg, 3 }, .{ .fnread, 5 }, .{ .step, 14 }, .{ .fin, 5 }, .{ .sel, 3 }, .{ .commit, 5 }, .{ .rollback, 2 }, .{ .b_ins, 2 } } },
    // two queries that end one after the other, with writes of other handles in between
    .{ .name = "two", .hurt = 30, .ops = &.{ .{ .q, 9 }, .{ .fq, 2 }, .{ .ins, 6 }, .{ .inc, 6 }, .{ .bad, 1 }, .{ .fin, 8 }, .{ .step, 3 }, .{ .sel, 5 }, .{ .b_ins, 4 }, .{ .b_inc, 6 }, .{ .begin, 1 }, .{ .commit, 1 } } },
    // prepared transactions beside open statements
    .{ .name = "prep", .hurt = 12, .ops = &.{ .{ .prepb, 12 }, .{ .commit, 10 }, .{ .resolve, 7 }, .{ .q, 8 }, .{ .fq, 2 }, .{ .ret, 6 }, .{ .blob, 1 }, .{ .ins, 7 }, .{ .inc, 2 }, .{ .bad, 2 }, .{ .fnsel, 2 }, .{ .step, 5 }, .{ .reset, 2 }, .{ .fin, 7 }, .{ .sel, 3 }, .{ .sp, 2 }, .{ .rel, 1 }, .{ .rollback, 2 }, .{ .begin, 2 }, .{ .begimm, 1 }, .{ .kv, 2 }, .{ .b_ins, 3 }, .{ .b_inc, 1 }, .{ .b_beg, 1 }, .{ .b_commit, 1 }, .{ .backup, 1 } } },
    // several open writes in one transaction, ended in any order (#839, #841)
    .{ .name = "open", .hurt = 60, .ops = &.{ .{ .ret, 16 }, .{ .bad, 9 }, .{ .fin, 13 }, .{ .step, 3 }, .{ .reset, 3 }, .{ .begin, 5 }, .{ .sp, 5 }, .{ .rto, 4 }, .{ .rel, 2 }, .{ .ins, 7 }, .{ .commit, 5 }, .{ .sel, 4 }, .{ .incret, 3 }, .{ .note, 3 } } },
    // real failures with several statements open
    .{ .name = "io", .hurt = 3, .ops = &.{ .{ .q, 6 }, .{ .ret, 9 }, .{ .incret, 3 }, .{ .ins, 6 }, .{ .bad, 2 }, .{ .orx, 3 }, .{ .fq, 2 }, .{ .fnsel, 2 }, .{ .fnread, 5 }, .{ .step, 9 }, .{ .reset, 2 }, .{ .fin, 5 }, .{ .sel, 4 }, .{ .begin, 4 }, .{ .sp, 2 }, .{ .commit, 4 }, .{ .rollback, 1 }, .{ .b_ins, 3 }, .{ .b_inc, 2 }, .{ .kv, 1 } } },
    // OR FAIL and refused commits beside an open write
    .{ .name = "fail", .hurt = 25, .ops = &.{ .{ .orx, 12 }, .{ .bad, 3 }, .{ .fkbad, 5 }, .{ .ret, 10 }, .{ .q, 4 }, .{ .ins, 4 }, .{ .step, 6 }, .{ .fin, 7 }, .{ .reset, 2 }, .{ .begin, 2 }, .{ .commit, 3 }, .{ .sel, 3 }, .{ .b_ins, 3 }, .{ .b_inc, 3 }, .{ .b_beg, 2 }, .{ .b_commit, 2 } } },
};
var focused: ?Focus = null;
var mix_name: ?[]const u8 = null; // of `focus`; null: all calls
var tiny_cache = false;
fn newMix(rnd: std.Random) void {
    const even = rnd.uintLessThan(u8, 4) == 0;
    for (&mix, weights) |*m, w| m.* = if (even) w[1] else w[1] * ([_]u8{ 0, 0, 1, 1, 2, 4 })[rnd.uintLessThan(usize, 6)];
    // Something has to open a transaction or a statement.
    if (mix[@backingInt(K.ret)] + mix[@backingInt(K.q)] + mix[@backingInt(K.fnopen)] == 0) mix[@backingInt(K.ret)] = 14;
    focused = null;
    if (mix_name) |name| for (focus) |f| if (std.mem.eql(u8, f.name, name)) {
        for (&mix, weights) |*m, w| {
            m.* = 0;
            for (f.ops) |x| if (x[0] == w[0]) {
                m.* = x[1] * ([_]u8{ 1, 1, 2, 3 })[rnd.uintLessThan(usize, 4)];
            };
        }
        focused = f;
    };
    pool = if (rnd.boolean()) .{ rnd.int(u8), rnd.int(u8), rnd.int(u8), rnd.int(u8) } else null;
}
fn byte(rnd: std.Random) u8 {
    return if (pool) |x| x[rnd.uintLessThan(usize, 4)] else rnd.int(u8);
}
fn draw(rnd: std.Random, faults: bool, quietly: bool) Op {
    var total: usize = 0;
    for (mix) |w| total += w;
    while (true) {
        var x = rnd.uintLessThan(usize, total);
        const k = for (weights, mix) |w, m| {
            if (x < m) break w[0];
            x -= m;
        } else unreachable;
        if (quietly and std.mem.startsWith(u8, @tagName(k), "b_")) continue;
        const hurt = faults and rnd.uintLessThan(u8, if (focused) |f| f.hurt else 9) == 0 and (focused == null or focused.?.only.len == 0 or std.mem.indexOfScalar(K, focused.?.only, k) != null);
        const kind: Fault = if (hurt) @fromBackingInt(@intCast(1 + rnd.uintLessThan(u8, 6))) else .none;
        const far: u16 = ([_]u16{ 3, 10, 40, 150 })[rnd.uintLessThan(usize, 4)];
        return .{ .k = @backingInt(k), .a = rnd.int(u8), .b = byte(rnd), .d = byte(rnd), .f = kind, .at = 1 + rnd.uintLessThan(u16, switch (kind) {
            .io, .iosticky, .full => @min(far, 12),
            else => far,
        }) };
    }
}
var no_b = false;
fn fresh(p: Place, ops: []const Op) !?[]const u8 {
    try openDb(p);
    defer shut();
    sequence(ops);
    return fail_what;
}

const Part = struct { place: Place, mix: ?[]const u8 = null, tiny: bool = false, first: u64, count: u64 };
const in_memory_dir = @import("builtin").os.tag == .linux;
const parts = [_]Part{
    .{ .place = .memory, .first = 901_000_000, .count = 280 },
    .{ .place = .file, .first = 902_000_000, .count = 140 },
    .{ .place = .stores, .first = 903_000_000, .count = 120 },
    .{ .place = .memory, .mix = "open", .first = 904_000_000, .count = 200 },
    .{ .place = .file, .mix = "open", .first = 905_000_000, .count = 120 },
    .{ .place = .stores, .mix = "two", .first = 906_000_000, .count = 100 },
    .{ .place = .file, .mix = "prep", .first = 907_000_000, .count = 100 },
    .{ .place = .stores, .mix = "prep", .tiny = true, .first = 908_000_000, .count = 80 },
    .{ .place = .stores, .mix = "lose", .first = 909_000_000, .count = 80 },
    .{ .place = .file, .mix = "io", .tiny = true, .first = 910_000_000, .count = 100 },
    .{ .place = .stores, .mix = "io", .first = 911_000_000, .count = 80 },
    .{ .place = .file, .mix = "fail", .first = 912_000_000, .count = 100 },
};

/// Sequence `n` of a part. Returns how many calls are in `list`.
fn generate(n: u64, list: *[18]Op) usize {
    var prng = std.Random.DefaultPrng.init(n);
    const rnd = prng.random();
    newMix(rnd);
    const len = 4 + rnd.uintLessThan(usize, 15);
    // One in three without failures, one in three without the other handle.
    const with_faults = rnd.uintLessThan(u8, 3) != 0;
    const quietly = rnd.uintLessThan(u8, 3) == 0;
    for (list[0..len]) |*x| x.* = draw(rnd, with_faults, quietly);
    return len;
}

/// Take calls and failures out of a sequence while it still fails the same way.
fn shorten(p: Place, list: *[18]Op, len: *usize, what: []const u8) !void {
    var changed = true;
    while (changed) {
        changed = false;
        var i: usize = 0;
        while (i < len.*) {
            var less = list.*;
            std.mem.copyForwards(Op, less[i .. len.* - 1], less[i + 1 .. len.*]);
            const w = try fresh(p, less[0 .. len.* - 1]);
            if (w != null and std.mem.eql(u8, w.?, what)) {
                list.* = less;
                len.* -= 1;
                changed = true;
            } else i += 1;
        }
        for (0..len.*) |j| if (list[j].f != .none) {
            var less = list.*;
            less[j].f = .none;
            const w = try fresh(p, less[0..len.*]);
            if (w != null and std.mem.eql(u8, w.?, what)) {
                list.* = less;
                changed = true;
            }
        };
    }
}

/// Run sequences `first`, `first + 1`, ... of a part: `count` of them, or for
/// `seconds`. Returns the first that fails.
fn wrongSequence(part: Part, first: u64, count: u64, seconds: u64, report: bool) !?u64 {
    try install();
    mix_name = part.mix;
    tiny_cache = part.tiny;
    defer {
        trace.clearAndFree(gpa);
        cands.clearAndFree(gpa);
        next.clearAndFree(gpa);
    }
    const start = std.Io.Clock.awake.now(std.testing.io);
    try openDb(part.place);
    var opened = true;
    defer if (opened) shut();
    var n = first;
    while (if (seconds != 0) start.untilNow(std.testing.io, .awake).toSeconds() < seconds else n < first + count) : (n += 1) {
        var list: [18]Op = undefined;
        var len = generate(n, &list);
        sequence(list[0..len]);
        const what = fail_what orelse {
            if (report and count == 1) std.debug.print("\n{s}\nsequence {d}: right\n", .{ trace.items, n });
            if (broken or env.base > 1000 + N * 60) {
                shut();
                opened = false;
                try openDb(part.place);
                opened = true;
            }
            continue;
        };
        if (!report) return n;
        shut();
        opened = false;
        const used_trace = try gpa.dupe(u8, trace.items);
        defer gpa.free(used_trace);
        if (try fresh(part.place, list[0..len])) |again| {
            try shorten(part.place, &list, &len, again);
            _ = try fresh(part.place, list[0..len]);
            std.debug.print("\n{t}, {s}, sequence {d}: {s}\n{s}\n", .{ part.place, part.mix orelse "all calls", n, again, trace.items });
        } else std.debug.print("\n{t}, {s}, sequence {d}: {s} (only on a database used before)\n{s}\n", .{ part.place, part.mix orelse "all calls", n, what, used_trace });
        return n;
    }
    return null;
}

fn number(name: [:0]const u8) !?u64 {
    return if (std.c.getenv(name)) |x| try std.fmt.parseInt(u64, std.mem.span(x), 10) else null;
}

test "random sequences beside open statements keep every row and report every loss" {
    const only = try number("ZOVA_RANDOM_PART");
    const seconds = try number("ZOVA_RANDOM_SECONDS") orelse 0;
    const seed = try number("ZOVA_RANDOM_SEED");
    // A database in memory does not read it by itself.
    if (std.c.getenv("CWAL_MUTATE")) |x| cwal.fault.mutate = std.mem.span(x);
    var failed: usize = 0;
    for (parts, 0..) |part, i| {
        if (only != null and only.? != i) continue;
        // On disk the syncs take minutes. On Linux build.zig runs this in memory.
        if (only == null and !in_memory_dir and part.place != .memory) continue;
        if (try number("ZOVA_RANDOM_ONE")) |n| {
            failed += @intFromBool(try wrongSequence(part, n, 1, 0, true) != null);
            continue;
        }
        const first = if (seed) |x| x * 1_000_000 + @as(u64, i) * 100_000 else part.first;
        if (try wrongSequence(part, first, part.count, seconds, true)) |n| {
            std.debug.print("ZOVA_RANDOM_PART={d} ZOVA_RANDOM_ONE={d} runs it again\n", .{ i, n });
            failed += 1;
        }
    }
    try std.testing.expectEqual(0, failed);
}

test "random sequences see each bug that was fixed" {
    if (!in_memory_dir) return error.SkipZigTest;
    // SQLite's own checks stop at some of them.
    if (c.sqlite3_compileoption_used("DEBUG") != 0) return error.SkipZigTest;
    const before = cwal.fault.mutate;
    defer cwal.fault.mutate = before;
    const Bug = struct { mutation: [:0]const u8, place: Place, mix: ?[]const u8 = null, first: u64, count: u64, keep_freed: bool = false };
    for ([_]Bug{
        .{ .mutation = "open-write-released", .place = .file, .first = 700_100_000, .count = 15 }, // #657
        .{ .mutation = "rollback-by-statement-only,rollback-not-owed", .place = .memory, .first = 700_000_182, .count = 70 }, // #837
        .{ .mutation = "lost-transaction-goes-on", .place = .file, .first = 700_100_016, .count = 20 }, // #837
        .{ .mutation = "open-write-unmarked", .place = .stores, .first = 700_200_013, .count = 20 }, // #839
        .{ .mutation = "open-write-loss-unnoticed", .place = .memory, .first = 700_000_020, .count = 20 }, // #839
        .{ .mutation = "function-write-allowed", .place = .memory, .first = 700_000_000, .count = 23 }, // #844
        .{ .mutation = "function-write-in-transaction", .place = .memory, .first = 700_000_000, .count = 32 }, // #844
        .{ .mutation = "function-call-unchecked", .place = .memory, .first = 700_000_383, .count = 20 }, // #859
        .{ .mutation = "notify-after-loss", .place = .stores, .first = 700_200_325, .count = 20 }, // #845
        .{ .mutation = "text-begin-unseen", .place = .memory, .first = 700_000_000, .count = 20 }, // #852
        // It takes a statement of the R-Tree module for the one that keeps the
        // read open. Another statement at the same address, once that one is
        // freed, would end the read after all.
        .{ .mutation = "read-kept-by-any-statement", .place = .file, .first = 700_100_397, .count = 20, .keep_freed = true }, // #854
        .{ .mutation = "hidden-read-counts-as-transaction", .place = .file, .first = 700_100_000, .count = 80 }, // open statements
        .{ .mutation = "call-transaction-is-callers", .place = .file, .first = 700_100_309, .count = 20 }, // open statements
        .{ .mutation = "refused-commit-asked", .place = .file, .first = 700_100_405, .count = 20 }, // #860
        .{ .mutation = "prepare-beside-query", .place = .file, .first = 891_001_595, .count = 20 }, // #858, #887
        .{ .mutation = "blob-open-unchecked", .place = .file, .first = 891_000_831, .count = 20 }, // #866
        .{ .mutation = "first-error-wins", .place = .stores, .mix = "fail", .first = 899_000_083, .count = 20 }, // #860
        .{ .mutation = "savepoint-in-query-allowed", .place = .file, .first = 902_000_041, .count = 20 }, // #878
        .{ .mutation = "begin-immediate-refused-late", .place = .stores, .mix = "prep", .first = 8_938_617_700_440, .count = 20 }, // #861
    }) |bug| {
        cwal.fault.mutate = bug.mutation;
        keep_freed = bug.keep_freed;
        defer releaseKept();
        errdefer std.debug.print("\n{s}: not seen\n", .{bug.mutation});
        const wrong = try wrongSequence(.{ .place = bug.place, .mix = bug.mix, .first = 0, .count = 0 }, bug.first, bug.count, 0, false);
        try std.testing.expect(wrong != null);
    }
}

// The random calls do not end an open write in the function of another one.
test "#879: a write that ends in the function of a write that fails keeps its notifications" {
    const F = struct {
        var write: ?sqlite.Statement = null;
        var finish = false;
        var worked = false;
        fn end(ctx: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
            if (write) |*w| {
                worked = !finish or while (w.step()) |s| {
                    if (s == .done) break true;
                } else |_| false;
                w.deinit();
            }
            write = null;
            c.sqlite3_result_int(ctx, 0);
        }
    };
    for ([_]bool{ true, false }) |finish| for ([_]bool{ true, false }) |query| {
        var dir = membership.Dir.init();
        defer dir.deinit();
        var a = try zova.Database.create(try dir.path("main.zova"));
        defer a.deinit();
        try a.exec("create table t(id integer primary key check(id<>0)); create table two(k integer primary key); insert into two values (1),(2); create trigger tt after insert on t begin select zova_notify('c', cast(new.id as text)); end");
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_create_function_v2(a.sqlite_db.handle, "zfinish", 0, c.SQLITE_UTF8, null, F.end, null, null, null));
        var listener = try a.listen("c");
        defer listener.deinit();
        var reader: ?sqlite.Statement = null;
        defer if (reader) |*q| q.deinit();
        if (query) {
            reader = try a.prepare("select k from two");
            _ = try reader.?.step();
        }
        F.finish = finish;
        F.worked = false;
        F.write = try a.prepare("insert into t values (1),(2) returning id");
        _ = try F.write.?.step();
        try std.testing.expectError(error.Constraint, a.exec("insert into t select case k when 1 then 8 else zfinish() end from two"));
        try std.testing.expect(F.worked and F.write == null);
        var count = try a.prepare("select count(*) from t");
        defer count.deinit();
        _ = try count.step();
        const rows = count.columnInt64(0);
        // Without a query the failing write takes the other one's rows along.
        try std.testing.expectEqual(@as(i64, if (query) 2 else 0), rows);
        var messages: i64 = 0;
        while (try listener.tryReceive(std.testing.allocator)) |message| : (messages += 1) {
            var m = message;
            m.deinit(std.testing.allocator);
        }
        try std.testing.expectEqual(rows, messages);
    };
}
