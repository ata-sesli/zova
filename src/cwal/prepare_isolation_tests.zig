//! The read-hold rule for prepared transactions (#403, roadmap P3, D-4).
//!
//! A prepare is refused (`Busy`) when a member it read is write-held by
//! another prepared transaction, and a resolver writes only over its own
//! hold. Every prepare's reads then stay current until it resolves, so the
//! resolution order is a serial order. Without the rule (mutation
//! `prep-read-held-ok`, round two's rule) the schedule B->A->C->B is
//! allowed: B reads X under A's write hold and prepares, A commits, a
//! reader C sees A without B, then B commits.
//!
//! A three-member raw set: X is `m1.t[1].n`, Y is `m2.t[1].n`, and main
//! is read-only shared state.
const std = @import("std");
const cwal = @import("cwal.zig");
const c = @import("sqlite_c");

var registered = false;

fn registerOnce() void {
    if (registered) return;
    cwal.register();
    registered = true;
}

const members = 3;
const names = [members][]const u8{ "main.db", "s1.db", "s2.db" };
const schemas = [members][]const u8{ "main", "m1", "m2" };
const x_bit: u32 = 0b010;
const y_bit: u32 = 0b100;

const Set = struct {
    tmp: std.testing.TmpDir,
    buf: [members][256]u8 = undefined,
    paths: [members][:0]const u8 = undefined,
    list: [members][]const u8 = undefined,

    /// In place: `paths` point into `buf`. Each member has `t(k, n)` with
    /// row 1 at n = 0.
    fn init(set: *Set) !void {
        set.* = .{ .tmp = std.testing.tmpDir(.{}) };
        for (0..members) |i| {
            set.paths[i] = try std.fmt.bufPrintSentinel(&set.buf[i], ".zig-cache/tmp/{s}/{s}", .{ &set.tmp.sub_path, names[i] }, 0);
            set.list[i] = set.paths[i];
            var db: ?*c.sqlite3 = null;
            defer _ = c.sqlite3_close(db);
            if (c.sqlite3_open_v2(set.paths[i].ptr, &db, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, null) != c.SQLITE_OK) return error.Sqlite;
            if (c.sqlite3_exec(db, "pragma journal_mode=wal; create table t(k integer primary key, n integer not null); insert into t values (1, 0)", null, null, null) != c.SQLITE_OK) return error.Sqlite;
        }
    }

    fn slice(set: *const Set) []const []const u8 {
        return &set.list;
    }

    fn deinit(set: *Set) void {
        set.tmp.cleanup();
    }
};

const writer: cwal.Options = .{ .mode = .cwal, .role = .writer, .busy_timeout_ms = 0 };

fn xidOf(n: u32) cwal.Xid {
    var x: cwal.Xid = @splat(0x3c);
    std.mem.writeInt(u32, x[12..16], n, .little);
    return x;
}

/// Member `m`'s n, inside the open transaction.
fn val(conn: *cwal.Conn, m: usize) !i64 {
    var buf: [64]u8 = undefined;
    const sql = try std.fmt.bufPrintSentinel(&buf, "select n from {s}.t where k = 1", .{schemas[m]}, 0);
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(conn.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.Sqlite;
    return c.sqlite3_column_int64(stmt, 0);
}

/// Every member's n, read at one cut.
fn cut(conn: *cwal.Conn) ![members]i64 {
    try conn.beginRead(0);
    defer conn.rollbackOpen();
    var out: [members]i64 = undefined;
    for (0..members) |m| out[m] = try val(conn, m);
    return out;
}

fn bump(conn: *cwal.Conn, m: usize) !void {
    var buf: [64]u8 = undefined;
    const sql = try std.fmt.bufPrintSentinel(&buf, "update {s}.t set n = n + 1 where k = 1", .{schemas[m]}, 0);
    try conn.exec(sql);
}

fn integrityOk(conn: *cwal.Conn) !bool {
    try conn.beginRead(0);
    defer conn.rollbackOpen();
    for (schemas) |schema| {
        var buf: [64]u8 = undefined;
        const sql = try std.fmt.bufPrintSentinel(&buf, "pragma {s}.integrity_check", .{schema}, 0);
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(conn.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
        defer _ = c.sqlite3_finalize(stmt);
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.Sqlite;
        if (!std.mem.eql(u8, std.mem.span(c.sqlite3_column_text(stmt, 0)), "ok")) return false;
    }
    return true;
}

fn expectCommitted(r: cwal.Conn.Resolution) !void {
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, r.outcome);
    try std.testing.expect(r.recorded);
}

const Cycle = enum { prevented, allowed };

/// The directed schedule of round three (r3-decisions section 1). Returns
/// whether the cycle B->A->C->B happened; with the rule it must not, and
/// the rest of the schedule checks what the rule keeps.
fn scenarioCycle() !Cycle {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const a = try cwal.Conn.open(set.slice(), writer);
    defer a.close();
    const b = try cwal.Conn.open(set.slice(), writer);
    defer b.close();
    const reader = try cwal.Conn.open(set.slice(), writer);
    defer reader.close();

    // A write-holds X.
    try a.beginDeclared(0, x_bit);
    try a.exec("update m1.t set n = 1 where k = 1");
    try a.prepare(xidOf(71));
    // B reads X (the pre-image), writes Y, prepares.
    try b.beginDeclared(x_bit, y_bit);
    const bx = try val(b, 1);
    try b.exec("update m2.t set n = 1 where k = 1");
    const b_prepared = if (b.prepare(xidOf(72))) |_| true else |err| blk: {
        try std.testing.expectEqual(error.Busy, err);
        try std.testing.expect(c.sqlite3_get_autocommit(b.db) != 0);
        break :blk false;
    };
    try expectCommitted(try a.resolveOutcome(xidOf(71), true));
    const seen = try cut(reader);
    if (b_prepared) {
        try expectCommitted(try b.resolveOutcome(xidOf(72), true));
        if (bx == 0 and seen[1] == 1 and seen[2] == 0) return .allowed;
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual([members]i64{ 0, 1, 0 }, seen);

    // B again, after A's resolution: reads X=1 and prepares.
    try b.beginDeclared(x_bit, y_bit);
    try std.testing.expectEqual(@as(i64, 1), try val(b, 1));
    try b.exec("update m2.t set n = 1 where k = 1");
    try b.prepare(xidOf(72));
    try expectCommitted(try b.resolveOutcome(xidOf(72), true));

    // Prepares that share only a read member both prepare and commit; a
    // write to the read-held member is refused; a reader sees the
    // committed state, not the held one.
    try a.beginDeclared(0b001, x_bit);
    _ = try val(a, 0);
    try a.exec("update m1.t set n = 2 where k = 1");
    try a.prepare(xidOf(73));
    try b.beginDeclared(0b001, y_bit);
    _ = try val(b, 0);
    try b.exec("update m2.t set n = 2 where k = 1");
    try b.prepare(xidOf(74));
    try std.testing.expectError(error.Busy, reader.beginDeclared(0, 0b001));
    try std.testing.expectEqual([members]i64{ 0, 1, 1 }, try cut(reader));
    try expectCommitted(try a.resolveOutcome(xidOf(73), true));
    try expectCommitted(try b.resolveOutcome(xidOf(74), true));
    try std.testing.expectEqual([members]i64{ 0, 2, 2 }, try cut(reader));
    try std.testing.expect(try integrityOk(reader));
    return .prevented;
}

test "prepare isolation: the cycle B->A->C->B is prevented" {
    registerOnce();
    try std.testing.expectEqual(Cycle.prevented, try scenarioCycle());
}

test "prepare isolation: round two's rule (prep-read-held-ok) allows the cycle" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    cwal.fault.mutate = "prep-read-held-ok";
    try std.testing.expectEqual(Cycle.allowed, try scenarioCycle());
}

test "prepare isolation: a resolver over another prepare's read hold is an invariant violation" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    // Only the prepare-time check is off, so B prepares over A's write
    // hold and A's resolver meets B's read hold on its write member.
    cwal.fault.mutate = "prep-read-check-off";
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const a = try cwal.Conn.open(set.slice(), writer);
    defer a.close();
    const b = try cwal.Conn.open(set.slice(), writer);
    defer b.close();
    try a.beginDeclared(0, x_bit);
    try a.exec("update m1.t set n = 1 where k = 1");
    try a.prepare(xidOf(81));
    try b.beginDeclared(x_bit, y_bit);
    try b.exec("update m2.t set n = 1 where k = 1");
    try b.prepare(xidOf(82));
    try std.testing.expectError(error.ProtocolViolation, a.resolveOutcome(xidOf(81), true));
    try std.testing.expectEqual(@as(u64, 1), a.stats.hold_overlaps);
    cwal.fault.mutate = saved;
    // B, then A: the order of B's read.
    try expectCommitted(try b.resolveOutcome(xidOf(82), true));
    try expectCommitted(try a.resolveOutcome(xidOf(81), true));
    try std.testing.expectEqual([members]i64{ 0, 1, 1 }, try cut(a));
}

test "prepare isolation: an OCC writer that read a held member serializes before its resolution or conflicts" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const a = try cwal.Conn.open(set.slice(), writer);
    defer a.close();
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();

    // W reads X's pre-image, A commits, W's commit conflicts.
    try a.beginDeclared(0, x_bit);
    try bump(a, 1);
    try a.prepare(xidOf(91));
    try w.beginOcc();
    try std.testing.expectEqual(@as(i64, 0), try val(w, 1));
    try bump(w, 2);
    try expectCommitted(try a.resolveOutcome(xidOf(91), true));
    try std.testing.expectError(error.Conflict, w.commit());
    w.rollbackOpen();
    try std.testing.expectEqual([members]i64{ 0, 1, 0 }, try cut(w));

    // W commits first: it serializes before A, whose resolution follows.
    try a.beginDeclared(0, x_bit);
    try bump(a, 1);
    try a.prepare(xidOf(92));
    try w.beginOcc();
    try std.testing.expectEqual(@as(i64, 1), try val(w, 1));
    try bump(w, 2);
    try w.commit();
    try std.testing.expectEqual([members]i64{ 0, 1, 1 }, try cut(w));
    try expectCommitted(try a.resolveOutcome(xidOf(92), true));
    try std.testing.expectEqual([members]i64{ 0, 2, 1 }, try cut(w));
}

fn monoMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

/// W, optimistic with a long busy timeout, writes Y, then X while A's
/// prepare holds X. Fails with what that write returned, after checking
/// it did not wait on the hold.
fn occWriteHeld(a: *cwal.Conn, w: *cwal.Conn, xid: cwal.Xid) !void {
    try a.beginDeclared(0, x_bit);
    try bump(a, 1);
    try a.prepare(xid);
    try w.beginOcc();
    try bump(w, 2);
    const start = monoMs();
    bump(w, 1) catch |err| {
        try std.testing.expect(monoMs() - start < 1000);
        return err;
    };
    return error.TestUnexpectedResult;
}

test "prepare isolation: an OCC write to a held member gets Busy at once, and the transaction stays open" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const a = try cwal.Conn.open(set.slice(), writer);
    defer a.close();
    var patient = writer;
    patient.busy_timeout_ms = 5000;
    const w = try cwal.Conn.open(set.slice(), patient);
    defer w.close();

    // Busy, with no wait on the hold.
    try std.testing.expectError(error.Busy, occWriteHeld(a, w, xidOf(101)));
    try std.testing.expectEqual(cwal.Refusal.held, w.refused);
    // The transaction stays open with its write to Y: a later statement
    // runs, a write to X gets Busy again, and the commit commits Y.
    try std.testing.expect(c.sqlite3_get_autocommit(w.db) == 0);
    try std.testing.expectEqual(cwal.Txn.occ, w.txn);
    try std.testing.expectEqual(@as(i64, 1), try val(w, 2));
    try std.testing.expectError(error.Busy, bump(w, 1));
    try w.commit();
    try std.testing.expectEqual([members]i64{ 0, 0, 1 }, try cut(w));
    try expectCommitted(try a.resolveOutcome(xidOf(101), true));
    try std.testing.expectEqual([members]i64{ 0, 1, 1 }, try cut(w));

    // A retry in the same transaction after the hold is resolved: either
    // resolution writes X (the prepare's rows, or the abort's outcome
    // row), past W's cut, so the write conflicts, as any stale write.
    try std.testing.expectError(error.Busy, occWriteHeld(a, w, xidOf(102)));
    try expectCommitted(try a.resolveOutcome(xidOf(102), true));
    try std.testing.expectError(error.Conflict, bump(w, 1));
    w.rollbackOpen();
    try std.testing.expectEqual([members]i64{ 0, 2, 1 }, try cut(w));
    try std.testing.expectError(error.Busy, occWriteHeld(a, w, xidOf(103)));
    _ = try a.resolveOutcome(xidOf(103), false);
    try std.testing.expectError(error.Conflict, bump(w, 1));
    w.rollbackOpen();
    // A new transaction writes it.
    try w.beginOcc();
    try bump(w, 1);
    try w.commit();
    try std.testing.expectEqual([members]i64{ 0, 3, 1 }, try cut(w));
    try std.testing.expect(try integrityOk(w));
}

test "prepare isolation: under prep-occ-held-conflict an OCC write to a held member gets Conflict" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    cwal.fault.mutate = "prep-occ-held-conflict";
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const a = try cwal.Conn.open(set.slice(), writer);
    defer a.close();
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    try std.testing.expectError(error.Conflict, occWriteHeld(a, w, xidOf(111)));
    w.rollbackOpen();
    try expectCommitted(try a.resolveOutcome(xidOf(111), true));
}

test "prepare isolation: a declared writer that read a held member commits before the resolution" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const a = try cwal.Conn.open(set.slice(), writer);
    defer a.close();
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    try a.beginDeclared(0, x_bit);
    try bump(a, 1);
    try a.prepare(xidOf(95));
    try w.beginDeclared(x_bit, y_bit);
    try std.testing.expectEqual(@as(i64, 0), try val(w, 1));
    try bump(w, 2);
    // W's R[X] SH keeps the resolver out until W ends.
    try std.testing.expectError(error.Busy, a.resolveOutcome(xidOf(95), true));
    try w.commit();
    try expectCommitted(try a.resolveOutcome(xidOf(95), true));
    try std.testing.expectEqual([members]i64{ 0, 1, 1 }, try cut(w));
}

// -- Stress with a serialization-graph check -----------------------------------

const max_txns = 4096;

/// One committed transaction (or a reader's cut): the version it read of
/// each member it read, and the members it wrote (each as read + 1).
const Txn = struct {
    read: [members]?i64 = @splat(null),
    wrote: u32 = 0,
};

const History = struct {
    txns: std.ArrayList(Txn) = .empty,
    /// writer[m][v]: the transaction that wrote version v of member m
    /// (version 0 is the initial state, no writer).
    writer: [members]std.AutoHashMapUnmanaged(i64, usize) = @splat(.empty),

    fn deinit(h: *History, gpa: std.mem.Allocator) void {
        h.txns.deinit(gpa);
        for (&h.writer) |*w| w.deinit(gpa);
    }

    fn commit(h: *History, gpa: std.mem.Allocator, t: Txn) !void {
        const id = h.txns.items.len;
        try h.txns.append(gpa, t);
        for (0..members) |m| {
            if (t.wrote & (@as(u32, 1) << @intCast(m)) == 0) continue;
            const gop = try h.writer[m].getOrPut(gpa, t.read[m].? + 1);
            if (gop.found_existing) return error.TwoWritersOfOneVersion;
            gop.value_ptr.* = id;
        }
    }

    /// Whether the direct serialization graph (wr, ww and rw edges) has a
    /// cycle.
    fn hasCycle(h: *const History, gpa: std.mem.Allocator) !bool {
        const n = h.txns.items.len;
        var edges: std.ArrayList([2]usize) = .empty;
        defer edges.deinit(gpa);
        for (h.txns.items, 0..) |t, id| {
            for (0..members) |m| {
                const v = t.read[m] orelse continue;
                // wr and ww: the version's writer comes first.
                if (h.writer[m].get(v)) |from| if (from != id) try edges.append(gpa, .{ from, id });
                // rw: the next version's writer comes after.
                if (h.writer[m].get(v + 1)) |to| if (to != id) try edges.append(gpa, .{ id, to });
            }
        }
        // Kahn's algorithm: a cycle leaves nodes with incoming edges.
        const indeg = try gpa.alloc(usize, n);
        defer gpa.free(indeg);
        @memset(indeg, 0);
        for (edges.items) |e| indeg[e[1]] += 1;
        var queue: std.ArrayList(usize) = .empty;
        defer queue.deinit(gpa);
        for (indeg, 0..) |d, i| if (d == 0) try queue.append(gpa, i);
        var seen: usize = 0;
        while (queue.pop()) |i| {
            seen += 1;
            for (edges.items) |e| {
                if (e[0] != i) continue;
                indeg[e[1]] -= 1;
                if (indeg[e[1]] == 0) try queue.append(gpa, e[1]);
            }
        }
        return seen != n;
    }
};

const Slot = struct {
    conn: *cwal.Conn,
    state: enum { idle, open, prepared } = .idle,
    occ: bool = false,
    txn: Txn = .{},
    write: u32 = 0,
    xid: cwal.Xid = undefined,
};

/// Several writers interleave declared and OCC transactions, prepares,
/// commits and aborts of prepares from any handle, and cuts, over three
/// members. Every committed transaction and cut goes into a history whose
/// serialization graph must stay acyclic.
fn stress(seed: u64, steps: usize) !struct { prepared: usize, refused: usize } {
    const gpa = std.testing.allocator;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    var slots: [4]Slot = undefined;
    for (&slots) |*s| s.* = .{ .conn = try cwal.Conn.open(set.slice(), writer) };
    defer for (slots) |s| s.conn.close();
    const reader = try cwal.Conn.open(set.slice(), writer);
    defer reader.close();
    var history: History = .{};
    defer history.deinit(gpa);
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    var next_xid: u32 = 1;
    var prepared: usize = 0;
    var refused: usize = 0;

    for (0..steps + 64) |step| {
        const draining = step >= steps;
        const s = &slots[rand.uintLessThan(usize, slots.len)];
        switch (s.state) {
            .idle => {
                if (draining) continue;
                if (rand.uintLessThan(u8, 5) == 0) {
                    var t: Txn = .{};
                    const seen = try cut(reader);
                    for (0..members) |m| t.read[m] = seen[m];
                    try history.commit(gpa, t);
                    continue;
                }
                const write: u32 = @as(u32, 1) << @intCast(rand.uintLessThan(u5, members));
                const read: u32 = rand.int(u3) & ~write;
                s.occ = rand.uintLessThan(u8, 4) == 0;
                (if (s.occ) s.conn.beginOcc() else s.conn.beginDeclared(read, write)) catch |err| switch (err) {
                    error.Busy => continue,
                    else => return err,
                };
                s.txn = .{};
                s.write = write;
                for (0..members) |m| {
                    if ((read | write) & (@as(u32, 1) << @intCast(m)) != 0) s.txn.read[m] = try val(s.conn, m);
                }
                s.state = .open;
            },
            .open => {
                for (0..members) |m| {
                    if (s.write & (@as(u32, 1) << @intCast(m)) == 0) continue;
                    bump(s.conn, m) catch |err| switch (err) {
                        error.Busy, error.Conflict => {
                            s.conn.rollbackOpen();
                            s.state = .idle;
                            break;
                        },
                        else => return err,
                    };
                } else {
                    s.txn.wrote = s.write;
                    if (!s.occ and !draining and rand.boolean()) {
                        s.xid = xidOf(next_xid);
                        next_xid += 1;
                        if (s.conn.prepare(s.xid)) |_| {
                            prepared += 1;
                            s.state = .prepared;
                        } else |err| switch (err) {
                            error.Busy => {
                                refused += 1;
                                s.state = .idle;
                            },
                            else => return err,
                        }
                    } else {
                        if (s.conn.commit()) |_| {
                            try history.commit(gpa, s.txn);
                        } else |err| switch (err) {
                            error.Busy, error.Conflict => s.conn.rollbackOpen(),
                            else => return err,
                        }
                        s.state = .idle;
                    }
                }
            },
            .prepared => {
                // Resolved from any idle handle.
                const by = &slots[rand.uintLessThan(usize, slots.len)];
                if (by.state != .idle and by != s) continue;
                const commit_it = rand.uintLessThan(u8, 4) != 0;
                if (by.conn.resolveOutcome(s.xid, commit_it)) |r| {
                    if (r.outcome == .committed) try history.commit(gpa, s.txn);
                    s.state = .idle;
                } else |err| switch (err) {
                    error.Busy => {},
                    else => return err,
                }
            },
        }
        if (draining and for (slots) |x| {
            if (x.state != .idle) break false;
        } else true) break;
    }
    // Whatever the draining left: end open transactions, resolve prepares.
    for (&slots) |*s| {
        if (s.state == .open) s.conn.rollbackOpen();
        if (s.state == .prepared) {
            const r = try s.conn.resolveOutcome(s.xid, true);
            try std.testing.expectEqual(cwal.Conn.Outcome.committed, r.outcome);
            try history.commit(gpa, s.txn);
        }
        s.state = .idle;
    }
    if (try history.hasCycle(gpa)) return error.SerializationCycle;
    // The final state is every committed write applied once.
    var final: Txn = .{};
    const seen = try cut(reader);
    for (0..members) |m| final.read[m] = seen[m];
    for (0..members) |m| try std.testing.expectEqual(@as(i64, @intCast(history.writer[m].count())), seen[m]);
    try history.commit(gpa, final);
    try std.testing.expect(!try history.hasCycle(gpa));
    try std.testing.expect(try integrityOk(reader));
    for (reader.holdsNow()) |h| try std.testing.expectEqual(@as(u32, 0), h.state);
    return .{ .prepared = prepared, .refused = refused };
}

test "prepare isolation: many interleaved prepares keep the serialization graph acyclic" {
    registerOnce();
    var prepared: usize = 0;
    var refused: usize = 0;
    for (0..4) |seed| {
        const r = try stress(0x403 + seed, 600);
        prepared += r.prepared;
        refused += r.refused;
    }
    // The schedule exercised both prepares and read-hold refusals.
    try std.testing.expect(prepared > 20);
    try std.testing.expect(refused > 0);
}

test "prepare isolation: under round two's rule the stress finds a serialization cycle" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    cwal.fault.mutate = "prep-read-held-ok";
    // Seeds whose schedules reach the cycle (the schedule is deterministic).
    for ([_]u64{ 0x901, 0x902 }) |seed| {
        try std.testing.expectError(error.SerializationCycle, stress(seed, 600));
    }
}
