//! Prepared transactions (#401, roadmap P1): `prepare`, `resolveOutcome`,
//! `lookupOutcome` and `forgetOutcome` on a raw two-member CWAL set.
//!
//! A prepared transaction is invisible and durable in its sidecar, and its
//! members are held: no other R EX until it is resolved. A commit applies
//! its images and an abort records its row, on the prepare's lowest write
//! member, before the sidecar and the hold go. The kill matrix starts a
//! child that resolves and dies at a named point; the parent then retries
//! with the same or the opposite decision, with another handle open (the
//! death check and fence recovery) or with none (recovery by the next
//! opener alone), and checks that the outcome, the data and the files
//! agree.
const std = @import("std");
const cwal = @import("cwal.zig");
const os = cwal.os;
const cwal_child = @import("child.zig");
const test_child = @import("../test_child.zig");
const c = @import("sqlite_c");

var registered = false;

fn registerOnce() void {
    if (registered) return;
    cwal.register();
    registered = true;
}

const Set = struct {
    tmp: std.testing.TmpDir,
    buf: [2][256]u8 = undefined,
    paths: [2][:0]const u8 = undefined,
    list: [2][]const u8 = undefined,

    /// In place: `paths` point into `buf`. Each member has `t` with
    /// `base` rows.
    fn init(set: *Set, base: usize) !void {
        return set.initVacuum(base, false);
    }

    /// `init`, with `auto_vacuum = full` when `vacuum` is set, so a commit
    /// that frees pages truncates the file.
    fn initVacuum(set: *Set, base: usize, vacuum: bool) !void {
        set.* = .{ .tmp = std.testing.tmpDir(.{}) };
        for (0..2) |i| {
            set.paths[i] = try std.fmt.bufPrintSentinel(&set.buf[i], ".zig-cache/tmp/{s}/{s}", .{ &set.tmp.sub_path, if (i == 0) "main.db" else "s1.db" }, 0);
            set.list[i] = set.paths[i];
            var db: ?*c.sqlite3 = null;
            defer _ = c.sqlite3_close(db);
            if (c.sqlite3_open_v2(set.paths[i].ptr, &db, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, null) != c.SQLITE_OK) return error.Sqlite;
            if (vacuum and c.sqlite3_exec(db, "pragma auto_vacuum = full", null, null, null) != c.SQLITE_OK) return error.Sqlite;
            if (c.sqlite3_exec(db, "pragma journal_mode=wal; create table t(k integer primary key, v blob)", null, null, null) != c.SQLITE_OK) return error.Sqlite;
            // One transaction: a sync per row costs Windows minutes (#304).
            if (c.sqlite3_exec(db, "begin", null, null, null) != c.SQLITE_OK) return error.Sqlite;
            for (0..base) |_| {
                if (c.sqlite3_exec(db, "insert into t(v) values (randomblob(300))", null, null, null) != c.SQLITE_OK) return error.Sqlite;
            }
            if (c.sqlite3_exec(db, "commit", null, null, null) != c.SQLITE_OK) return error.Sqlite;
        }
    }

    fn slice(set: *const Set) []const []const u8 {
        return &set.list;
    }

    fn deinit(set: *Set) void {
        set.tmp.cleanup();
    }

    /// The number of live sidecars (and leftover temp files) of the set.
    fn sidecars(set: *const Set) !usize {
        var ids: [16]cwal.Xid = undefined;
        return cwal.Conn.liveSidecars(set.paths[0], &ids, false);
    }
};

const writer: cwal.Options = .{ .mode = .cwal, .role = .writer, .busy_timeout_ms = 0 };
const base_rows = 2000;
const added = 200;

fn xidOf(n: u8) cwal.Xid {
    var x: cwal.Xid = @splat(0xa5);
    x[15] = n;
    return x;
}

/// The first column of `sql`'s first row. Outside a transaction, read at
/// one cut, as Zova's statements do (database/cwal_set.zig): a raw
/// autocommit read sees each member's live wal-index, a dead commit's
/// published frames included.
fn count(conn: *cwal.Conn, comptime sql: [:0]const u8) !i64 {
    const own = c.sqlite3_get_autocommit(conn.db) != 0;
    if (own) try conn.beginRead(0);
    defer if (own) conn.rollbackOpen();
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(conn.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.Sqlite;
    return c.sqlite3_column_int64(stmt, 0);
}

fn rows(conn: *cwal.Conn) ![2]i64 {
    return .{ try count(conn, "select count(*) from main.t"), try count(conn, "select count(*) from m1.t") };
}

fn integrityOk(conn: *cwal.Conn) !bool {
    try conn.beginRead(0);
    defer conn.rollbackOpen();
    inline for (.{ "main", "m1" }) |schema| {
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(conn.db, "pragma " ++ schema ++ ".integrity_check", -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
        defer _ = c.sqlite3_finalize(stmt);
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.Sqlite;
        if (!std.mem.eql(u8, std.mem.span(c.sqlite3_column_text(stmt, 0)), "ok")) return false;
    }
    return true;
}

fn holdCount(conn: *cwal.Conn) usize {
    var n: usize = 0;
    for (conn.holdsNow()) |h| {
        if (h.state != 0) n += 1;
    }
    return n;
}

/// Prepare `xid`: add `added` rows to each member, deleting a few, in one
/// declared transaction.
fn prepareRows(conn: *cwal.Conn, xid: cwal.Xid) cwal.Conn.PrepareError!void {
    try conn.beginDeclared(0b11, 0b11);
    for (0..added) |_| {
        try conn.exec("insert into main.t(v) values (randomblob(300))");
        try conn.exec("insert into m1.t(v) values (randomblob(300))");
    }
    try conn.exec("delete from main.t where k in (1, 2)");
    try conn.exec("insert into main.t(v) values (randomblob(300)), (randomblob(300))");
    try conn.prepare(xid);
}

fn expectRows(conn: *cwal.Conn, outcome: cwal.Conn.Outcome) !void {
    const want: i64 = if (outcome == .committed) base_rows + added else base_rows;
    const got = try rows(conn);
    try std.testing.expectEqual(want, got[0]);
    try std.testing.expectEqual(want, got[1]);
}

fn scenarioCommit() anyerror!void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    const other = try cwal.Conn.open(set.slice(), writer);
    defer other.close();

    try prepareRows(w, xidOf(1));
    try std.testing.expectEqual(@as(usize, 1), try set.sidecars());
    try std.testing.expectEqual(@as(usize, 1), holdCount(other));
    try expectRows(other, .aborted);
    try std.testing.expectEqual(cwal.Conn.Outcome.prepared, try other.lookupOutcome(xidOf(1)));
    // Held: no other writer of either member, from either handle.
    try std.testing.expectError(error.Busy, other.autocommit("insert into main.t(v) values (1)"));
    try std.testing.expectError(error.Busy, w.autocommit("insert into m1.t(v) values (1)"));
    try expectRows(w, .aborted);
    try std.testing.expectEqual(@as(usize, 1), try w.preparedOutstanding());

    const r = try other.resolveOutcome(xidOf(1), true);
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, r.outcome);
    try std.testing.expect(r.recorded);
    try expectRows(w, .committed);
    try expectRows(other, .committed);
    try std.testing.expect(try integrityOk(w));
    try std.testing.expectEqual(@as(usize, 0), try set.sidecars());
    try std.testing.expectEqual(@as(usize, 0), holdCount(w));
    try std.testing.expectEqual(@as(usize, 0), try w.preparedOutstanding());
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, try w.lookupOutcome(xidOf(1)));
    // A retry, either way, returns the recorded outcome.
    try std.testing.expectEqual(cwal.Conn.Resolution{ .outcome = .committed, .recorded = false }, try w.resolveOutcome(xidOf(1), false));
    // SQL cannot write the outcome table.
    if (w.autocommit("delete from main._zova_cwal_outcome")) |_| return error.TestUnexpectedResult else |_| {}
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, try w.lookupOutcome(xidOf(1)));
    try w.autocommit("insert into main.t(v) values (1)");
    // The writes after it keep the marker protocol consistent.
    try w.beginDeclared(0b11, 0b11);
    try w.exec("insert into main.t(v) values (2)");
    try w.exec("insert into m1.t(v) values (2)");
    try w.commit();
}

fn scenarioAbort() !void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();

    try prepareRows(w, xidOf(2));
    const r = try w.resolveOutcome(xidOf(2), false);
    try std.testing.expectEqual(cwal.Conn.Resolution{ .outcome = .aborted, .recorded = true }, r);
    try expectRows(w, .aborted);
    try std.testing.expect(try integrityOk(w));
    try std.testing.expectEqual(cwal.Conn.Outcome.aborted, try w.lookupOutcome(xidOf(2)));
    try std.testing.expectEqual(cwal.Conn.Resolution{ .outcome = .aborted, .recorded = false }, try w.resolveOutcome(xidOf(2), true));
    try expectRows(w, .aborted);
    try std.testing.expectEqual(@as(usize, 0), try set.sidecars());
}

fn scenarioDuplicates() anyerror!void {
    var set: Set = undefined;
    try set.init(10);
    defer set.deinit();
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();

    // Unknown ids, a zero id, and no write: refused or nothing.
    try std.testing.expectEqual(cwal.Conn.Outcome.unknown, try w.lookupOutcome(xidOf(9)));
    try std.testing.expectEqual(cwal.Conn.Resolution{ .outcome = .unknown, .recorded = false }, try w.resolveOutcome(xidOf(9), true));
    try w.beginDeclared(0b01, 0b01);
    try w.exec("insert into main.t(v) values (1)");
    try std.testing.expectError(error.Misuse, w.prepare(@splat(0)));
    try std.testing.expectEqual(@as(i64, 10), try count(w, "select count(*) from main.t"));

    // Held: a second prepare of the id is refused, and rolled back.
    try w.beginDeclared(0b01, 0b01);
    try w.exec("insert into main.t(v) values (1)");
    try w.prepare(xidOf(3));
    try std.testing.expectError(error.Busy, w.forgetOutcome(xidOf(3)));
    const other = try cwal.Conn.open(set.slice(), writer);
    defer other.close();
    // The hold refuses main's writes, so the duplicate is on m1.
    try other.beginDeclared(0b10, 0b10);
    try other.exec("insert into m1.t(v) values (1)");
    try std.testing.expectError(error.Duplicate, other.prepare(xidOf(3)));
    try std.testing.expectEqual(@as(i64, 10), try count(other, "select count(*) from m1.t"));
    _ = try w.resolveOutcome(xidOf(3), true);
    try std.testing.expectEqual(@as(i64, 11), try count(other, "select count(*) from main.t"));

    // Recorded: refused on the member that records it.
    try w.beginDeclared(0b01, 0b01);
    try w.exec("insert into main.t(v) values (1)");
    try std.testing.expectError(error.Duplicate, w.prepare(xidOf(3)));
    try std.testing.expectEqual(@as(i64, 11), try count(w, "select count(*) from main.t"));

    // Forgotten: unknown, and a lookup no longer finds it.
    try std.testing.expect(try w.forgetOutcome(xidOf(3)));
    try std.testing.expectEqual(cwal.Conn.Outcome.unknown, try w.lookupOutcome(xidOf(3)));
    try std.testing.expect(!try w.forgetOutcome(xidOf(3)));
}

fn scenarioReopen() anyerror!void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    {
        const w = try cwal.Conn.open(set.slice(), writer);
        defer w.close();
        try prepareRows(w, xidOf(4));
    }
    // Without its shared page (a new one starts its marker counter at
    // zero), the next opener rebuilds the counter from the markers and
    // the sidecars.
    var snap_buf: [300]u8 = undefined;
    const snap = try std.fmt.bufPrintSentinel(&snap_buf, "{s}-cwal-snap", .{set.paths[0]}, 0);
    os.unlink(snap) catch {};
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    try std.testing.expectEqual(@as(usize, 1), holdCount(w));
    try std.testing.expectEqual(cwal.Conn.Outcome.prepared, try w.lookupOutcome(xidOf(4)));
    try expectRows(w, .aborted);
    try std.testing.expectError(error.Busy, w.autocommit("insert into main.t(v) values (1)"));
    var sc = try cwal.Conn.readSidecar(set.paths[0], &xidOf(4)) orelse return error.TestUnexpectedResult;
    const num = sc.num;
    sc.deinit();
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, (try w.resolveOutcome(xidOf(4), true)).outcome);
    try expectRows(w, .committed);
    try std.testing.expect(try integrityOk(w));
    // The marker counter stayed above the prepare's number.
    try w.beginDeclared(0b11, 0b11);
    try w.exec("insert into main.t(v) values (2)");
    try w.exec("insert into m1.t(v) values (2)");
    try w.commit();
    try std.testing.expectEqual(@as(i64, base_rows + added + 1), try count(w, "select count(*) from m1.t"));
    // Marker numbers only grow: the next commit's is above the prepare's.
    try std.testing.expect(try count(w, "select txn from main._zova_cwal_marker where k = 0") > num);
}

fn scenarioCheckpoint() !void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    try prepareRows(w, xidOf(5));
    _ = try w.checkpointMember(0);
    _ = try w.checkpointMember(1);
    try expectRows(w, .aborted);
    try std.testing.expect(try integrityOk(w));
    _ = try w.resolveOutcome(xidOf(5), true);
    try expectRows(w, .committed);
    _ = try w.checkpointMember(0);
    _ = try w.checkpointMember(1);
    try std.testing.expect(try integrityOk(w));
}

test "prepare: a prepared transaction is invisible, held, and its commit applies it" {
    registerOnce();
    try scenarioCommit();
}

test "prepare: an abort records its outcome and leaves the data as it was" {
    registerOnce();
    try scenarioAbort();
}

test "prepare: an id is refused while held or recorded, and forget makes it unknown" {
    registerOnce();
    try scenarioDuplicates();
}

test "prepare: holds come back from the sidecars after every handle closed" {
    registerOnce();
    try scenarioReopen();
}

test "prepare: a checkpoint of a held member copies only committed frames" {
    registerOnce();
    try scenarioCheckpoint();
}

// -- Base identity (#405) -----------------------------------------------------

const changed_rows = 20;

/// Prepare `xid` on both members, then change main's base outside the
/// hold, as a write before a restarted set rebuilt its holds would: with
/// every handle closed and the sidecar set aside, a writer rewrites rows
/// on pages the prepare's images replace (and, with `alloc`, grows main
/// by new pages). With the sidecar back, the next opener holds the
/// members again. Returns the open handle; the caller resolves.
fn changeBase(set: *Set, xid: cwal.Xid, alloc: bool) !*cwal.Conn {
    {
        const w = try cwal.Conn.open(set.slice(), writer);
        defer w.close();
        try prepareRows(w, xid);
    }
    var pbuf: [300]u8 = undefined;
    const path = try cwal.Conn.sidecarPath(&pbuf, set.paths[0], &xid, false);
    var abuf: [310]u8 = undefined;
    const aside = try std.fmt.bufPrintSentinel(&abuf, "{s}.aside", .{path}, 0);
    var snap_buf: [300]u8 = undefined;
    const snap = try std.fmt.bufPrintSentinel(&snap_buf, "{s}-cwal-snap", .{set.paths[0]}, 0);
    try os.rename(path, aside);
    os.unlink(snap) catch {};
    {
        const w = try cwal.Conn.open(set.slice(), writer);
        defer w.close();
        try std.testing.expectEqual(@as(usize, 0), holdCount(w));
        // The rows next to the prepare's delete (k 1, 2) and its appends.
        try w.autocommit(std.fmt.comptimePrint("update main.t set v = x'01' where k between 3 and {d} or k > {d}", .{ 2 + changed_rows / 2, base_rows - changed_rows / 2 }));
        if (alloc) {
            try w.autocommit("create table main.u(v blob)");
            for (0..50) |_| try w.autocommit("insert into main.u(v) values (randomblob(3000))");
        }
    }
    try os.rename(aside, path);
    os.unlink(snap) catch {};
    const w = try cwal.Conn.open(set.slice(), writer);
    errdefer w.close();
    try std.testing.expectEqual(@as(usize, 1), holdCount(w));
    return w;
}

/// A commit over a changed base is refused: nothing applied, the hold
/// kept, the mismatch counted. An abort still resolves it.
fn scenarioBaseChanged(alloc: bool) !void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    const w = try changeBase(&set, xidOf(6), alloc);
    defer w.close();
    try std.testing.expectError(error.MemberChanged, w.resolveOutcome(xidOf(6), true));
    try std.testing.expectEqual(@as(u64, 1), w.stats.base_mismatches);
    try std.testing.expectEqual(@as(usize, 1), holdCount(w));
    try std.testing.expectEqual(@as(usize, 1), try set.sidecars());
    try std.testing.expectEqual(cwal.Conn.Outcome.prepared, try w.lookupOutcome(xidOf(6)));
    try std.testing.expectEqual(@as(i64, changed_rows), try count(w, "select count(*) from main.t where v = x'01'"));
    try std.testing.expect(try integrityOk(w));
    // An abort applies nothing, so it needs no check.
    try std.testing.expectEqual(cwal.Conn.Resolution{ .outcome = .aborted, .recorded = true }, try w.resolveOutcome(xidOf(6), false));
    try std.testing.expectEqual(@as(i64, changed_rows), try count(w, "select count(*) from main.t where v = x'01'"));
    try std.testing.expectEqual(@as(i64, base_rows), (try rows(w))[1]);
    try std.testing.expect(try integrityOk(w));
}

fn scenarioBaseChangedInPlace() anyerror!void {
    return scenarioBaseChanged(false);
}

fn scenarioBaseChangedGrown() anyerror!void {
    return scenarioBaseChanged(true);
}

test "prepare: a commit over a base changed outside the hold is refused and keeps the hold" {
    registerOnce();
    try scenarioBaseChanged(false);
    try scenarioBaseChanged(true);
}

test "prepare: without the base check, a commit over a changed base loses rows or corrupts" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    cwal.fault.mutate = "prep-no-base-check";
    for ([_]bool{ false, true }) |alloc| {
        var set: Set = undefined;
        try set.init(base_rows);
        defer set.deinit();
        const w = try changeBase(&set, xidOf(7), alloc);
        defer w.close();
        try std.testing.expectEqual(cwal.Conn.Outcome.committed, (try w.resolveOutcome(xidOf(7), true)).outcome);
        const kept = count(w, "select count(*) from main.t where v = x'01'") catch -1;
        const intact = integrityOk(w) catch false;
        try std.testing.expect(kept < changed_rows or !intact);
    }
}

/// The base identity is logical content: a base read partly from WAL
/// frames (past the wal-index's first hash table) and a checkpoint of
/// either member, in `mode`, between prepare and resolution change
/// nothing.
fn scenarioBaseCheckpoint(mode: c_int) !void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    // About 4700 frames: main's base pages sit in its WAL, some past the
    // first hash table's 4062 frames.
    try w.autocommit("create table main.big(v blob)");
    try w.autocommit("insert into main.big(v) with recursive n(i) as (select 1 union all select i + 1 from n where i < 4500) select randomblob(3000) from n");
    for (0..20) |i| {
        var buf: [96]u8 = undefined;
        try w.autocommit(try std.fmt.bufPrintSentinel(&buf, "update main.t set v = randomblob(300) where k = {d}", .{3 + i}, 0));
    }
    try prepareRows(w, xidOf(8));
    for (0..2) |m| try std.testing.expect((try w.checkpointMemberMode(m, mode)).ran);
    try expectRows(w, .aborted);
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, (try w.resolveOutcome(xidOf(8), true)).outcome);
    try std.testing.expectEqual(@as(u64, 0), w.stats.base_mismatches);
    try expectRows(w, .committed);
    try std.testing.expect(try integrityOk(w));
}

test "prepare: checkpoints of any mode between prepare and resolution keep the base identity" {
    registerOnce();
    try scenarioBaseCheckpoint(c.SQLITE_CHECKPOINT_PASSIVE);
    try scenarioBaseCheckpoint(c.SQLITE_CHECKPOINT_RESTART);
    try scenarioBaseCheckpoint(c.SQLITE_CHECKPOINT_TRUNCATE);
}

fn baseHash(pages: []const []const u8, pgnos: []const u32) [16]u8 {
    var h: cwal.Conn.BaseHasher = .{};
    for (pages, pgnos) |p, pgno| h.page(pgno, p);
    var out: [16]u8 = undefined;
    h.final(pgnos, &out);
    return out;
}

fn vectorPages() [2][4096]u8 {
    var pages: [2][4096]u8 = undefined;
    for (&pages[0], 0..) |*b, i| b.* = @intCast(i % 251);
    @memset(&pages[1], 0x5a);
    return pages;
}

// Permanent vectors: the hash is part of the ZPREP v1 base identity
// (docs/storage-compatibility.md), so a sidecar written by one build must
// check under another.
test "prepare: the base identity hash is the pages, then their numbers" {
    const pages = vectorPages();
    const a: []const u8 = &pages[0];
    const b: []const u8 = &pages[1];
    // No pages: BLAKE3 of the empty input (its published value).
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xaf, 0x13, 0x49, 0xb9, 0xf5, 0xf9, 0xa1, 0xa6, 0xa0, 0x40, 0x4d, 0xea, 0x36, 0xdc, 0xc9, 0x49 }, &baseHash(&.{}, &.{}));
    // Pages 1 (bytes i % 251) and 7 (all 0x5a).
    const v1 = baseHash(&.{ a, b }, &.{ 1, 7 });
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xc7, 0x18, 0x6b, 0x86, 0xf5, 0xb9, 0x29, 0x24, 0x35, 0x77, 0x0a, 0x0c, 0xc4, 0x78, 0x29, 0x48 }, &v1);
    // The same as one BLAKE3 over a || b || le32(1) || le32(7), with
    // bytes 24-27 and 92-99 of page 1 zeroed.
    var flat: [2 * 4096 + 8]u8 = undefined;
    @memcpy(flat[0..4096], a);
    @memset(flat[24..28], 0);
    @memset(flat[92..100], 0);
    @memcpy(flat[4096..8192], b);
    std.mem.writeInt(u32, flat[8192..8196], 1, .little);
    std.mem.writeInt(u32, flat[8196..8200], 7, .little);
    var one: [16]u8 = undefined;
    std.crypto.hash.Blake3.hash(&flat, &one, .{});
    try std.testing.expectEqualSlices(u8, &one, &v1);
    // Page numbers and order are covered, not only the bytes.
    try std.testing.expect(!std.mem.eql(u8, &v1, &baseHash(&.{ a, b }, &.{ 1, 8 })));
    try std.testing.expect(!std.mem.eql(u8, &v1, &baseHash(&.{ b, a }, &.{ 1, 7 })));
}

fn isCounterByte(i: usize) bool {
    return (i >= 24 and i < 28) or (i >= 92 and i < 100);
}

test "prepare: the base hash ignores exactly page 1's 12 counter bytes" {
    // The smallest page size, and one larger than a BLAKE3 chunk.
    for ([_]usize{ 512, 4096 }) |size| {
        var page: [4096]u8 = vectorPages()[0];
        const p = page[0..size];
        const one = baseHash(&.{p}, &.{1});
        const two = baseHash(&.{p}, &.{2});
        var ignored: usize = 0;
        for (p, 0..) |*b, i| {
            b.* ^= 0xff;
            defer b.* ^= 0xff;
            const same = std.mem.eql(u8, &one, &baseHash(&.{p}, &.{1}));
            try std.testing.expectEqual(isCounterByte(i), same);
            if (same) ignored += 1;
            // On any other page the same offsets are data.
            if (isCounterByte(i)) try std.testing.expect(!std.mem.eql(u8, &two, &baseHash(&.{p}, &.{2})));
        }
        try std.testing.expectEqual(@as(usize, 12), ignored);
    }
}

test "prepare: without the page numbers, the base hash misses a page moved to another number" {
    if (!cwal.hooks) return error.SkipZigTest;
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    cwal.fault.mutate = "base-hash-no-pgno";
    const pages = vectorPages();
    const a: []const u8 = &pages[0];
    const b: []const u8 = &pages[1];
    try std.testing.expectEqualSlices(u8, &baseHash(&.{ a, b }, &.{ 1, 7 }), &baseHash(&.{ a, b }, &.{ 1, 8 }));
}

test "prepare: a prepare that truncates a member, and one that grows it, commit over their base" {
    registerOnce();
    var set: Set = undefined;
    try set.initVacuum(base_rows, true);
    defer set.deinit();
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    const before = try count(w, "select page_count from pragma_page_count('main')");
    try w.beginDeclared(0b01, 0b01);
    try w.exec("delete from main.t where k > 500");
    try w.prepare(xidOf(9));
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, (try w.resolveOutcome(xidOf(9), true)).outcome);
    try std.testing.expectEqual(@as(i64, 500), try count(w, "select count(*) from main.t"));
    try std.testing.expect(try count(w, "select page_count from pragma_page_count('main')") < before);
    try std.testing.expect(try integrityOk(w));
    try prepareRows(w, xidOf(10));
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, (try w.resolveOutcome(xidOf(10), true)).outcome);
    try std.testing.expectEqual(@as(i64, 500 + added), try count(w, "select count(*) from main.t"));
    try std.testing.expectEqual(@as(u64, 0), w.stats.base_mismatches);
    try std.testing.expect(try integrityOk(w));
}

// -- Injected failures ----------------------------------------------------------

/// Fail the `at`th operation tagged `tags` from now on (`fault.shouldFail`),
/// and every later one if `sticky`.
fn failFrom(tags: []const u8, at: u64, sticky: bool) void {
    cwal.fault.fail_seen = 0;
    cwal.fault.fail_at = at;
    cwal.fault.fail_sticky = sticky;
    cwal.fault.fail_tag = tags;
}

fn failNone() void {
    cwal.fault.fail_tag = null;
    cwal.fault.fail_at = 0;
    cwal.fault.fail_sticky = false;
}

// -- Kill matrix --------------------------------------------------------------

/// In a child: the point that ends it.
var kill_point: []const u8 = "";

fn killAt(name: []const u8) void {
    if (std.mem.eql(u8, name, kill_point)) cwal.test_delay.exitAt(name);
}

const Case = struct { commit: bool, point: []const u8 };
const kill_cases = [_]Case{
    .{ .commit = true, .point = "resolve-before-commit" },
    .{ .commit = true, .point = "sync-m1" },
    .{ .commit = true, .point = "phase2" },
    .{ .commit = true, .point = "resolve-before-unlink" },
    .{ .commit = true, .point = "resolve-unlinked" },
    .{ .commit = true, .point = "resolve-before-release" },
    .{ .commit = false, .point = "resolve-before-commit" },
    .{ .commit = false, .point = "sync-m0" },
    .{ .commit = false, .point = "resolve-before-unlink" },
    .{ .commit = false, .point = "resolve-unlinked" },
    .{ .commit = false, .point = "resolve-before-release" },
};

/// Once the child's resolution reaches its commit point, the outcome is
/// decided; a retry, either way, must return it.
fn decidedAt(case: Case) bool {
    return std.mem.eql(u8, case.point, "resolve-before-unlink") or std.mem.eql(u8, case.point, "resolve-unlinked") or std.mem.eql(u8, case.point, "resolve-before-release");
}

/// A child's body; it ends at its point with exit code 0 (a clean `_exit`
/// leaves no handle behind but releases nothing in the shared page, as a
/// crash).
fn resolveUntil(paths: []const []const u8, case: Case) !void {
    const w = try cwal.Conn.open(paths, writer);
    try prepareRows(w, xidOf(7));
    kill_point = case.point;
    cwal.test_delay.point_hook = killAt;
    _ = try w.resolveOutcome(xidOf(7), case.commit);
    return error.PointNotReached;
}

fn killCase(case: Case, online: bool, same: bool) !void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    const keeper: ?*cwal.Conn = if (online) try cwal.Conn.open(set.slice(), writer) else null;
    defer if (keeper) |k| k.close();
    var child = try cwal_child.spawn(resolveUntil, .{ set.slice(), case }, .{});
    try child.finish();

    const w = keeper orelse try cwal.Conn.open(set.slice(), writer);
    var w_open = keeper == null;
    defer if (w_open) w.close();
    const decision = if (same) case.commit else !case.commit;
    const r = try w.resolveOutcome(xidOf(7), decision);
    const first: cwal.Conn.Outcome = if (case.commit) .committed else .aborted;
    if (decidedAt(case)) try std.testing.expectEqual(first, r.outcome);
    try std.testing.expect(r.outcome == .committed or r.outcome == .aborted);
    try std.testing.expectEqual(r.outcome, try w.lookupOutcome(xidOf(7)));
    try expectRows(w, r.outcome);
    try std.testing.expect(try integrityOk(w));
    try std.testing.expectEqual(@as(usize, 0), holdCount(w));
    try std.testing.expectEqual(@as(usize, 0), try set.sidecars());
    // Nothing is held or fenced: both members take a write.
    try w.beginDeclared(0b11, 0b11);
    try w.exec("insert into main.t(v) values (1)");
    try w.exec("insert into m1.t(v) values (1)");
    try w.commit();
    // And a fresh opener alone agrees.
    if (w_open) {
        w_open = false;
        w.close();
        const again = try cwal.Conn.open(set.slice(), writer);
        defer again.close();
        try std.testing.expectEqual(r.outcome, try again.lookupOutcome(xidOf(7)));
        try std.testing.expect(try integrityOk(again));
        try std.testing.expectEqual(@as(usize, 0), holdCount(again));
    }
}

fn killMatrix() anyerror!void {
    for (kill_cases) |case| {
        for ([_]bool{ true, false }) |online| {
            for ([_]bool{ true, false }) |same| {
                killCase(case, online, same) catch |err| {
                    std.debug.print("kill case {s} commit={} online={} same={}: {s}\n", .{ case.point, case.commit, online, same, @errorName(err) });
                    return err;
                };
            }
        }
    }
}

test "prepare: a resolver killed at any point is finished by a retry (44 cases)" {
    registerOnce();
    try killMatrix();
}

/// A prepare killed in its phase two: before its sidecar is durable it is
/// rolled back and unknown; after, it is held and resolves as any other.
const prepare_points = [_][]const u8{ "prep-before-rename", "prep-renamed", "prep-sidecar-durable", "prep-before-rollback", "prep-before-install" };

/// The failure `killPrepare`'s child has from its prepare on.
var child_fail: ?ChildFail = null;
const ChildFail = struct { tag: []const u8, at: u64 };

/// A child's body, as `resolveUntil`.
fn prepareUntil(paths: []const []const u8, point: []const u8, fail: ?ChildFail) !void {
    const w = try cwal.Conn.open(paths, writer);
    kill_point = point;
    cwal.test_delay.point_hook = killAt;
    if (fail) |f| failFrom(f.tag, f.at, false);
    try prepareRows(w, xidOf(8));
    return error.PointNotReached;
}

/// Kill a child at `point` of a prepare of `xidOf(8)`. Returns the handle
/// that had the set open meanwhile (`online`), else null.
fn killPrepare(set: *const Set, point: []const u8, online: bool) !?*cwal.Conn {
    const keeper: ?*cwal.Conn = if (online) try cwal.Conn.open(set.slice(), writer) else null;
    errdefer if (keeper) |k| k.close();
    var child = try cwal_child.spawn(prepareUntil, .{ set.slice(), point, child_fail }, .{});
    try child.finish();
    return keeper;
}

fn prepareKillCase(point: []const u8, online: bool) !void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    const keeper = try killPrepare(&set, point, online);
    defer if (keeper) |k| k.close();

    const w = keeper orelse try cwal.Conn.open(set.slice(), writer);
    defer if (keeper == null) w.close();
    const durable = !std.mem.eql(u8, point, "prep-before-rename");
    // Never visible before its resolution.
    try expectRows(w, .aborted);
    try std.testing.expect(try integrityOk(w));
    // Durable: held. Not durable: never prepared. Its preparer left only a
    // reserved hold: a reader cannot settle it and is refused, until this
    // writer has.
    var options = writer;
    options.role = .reader;
    const reader = try cwal.Conn.open(set.slice(), options);
    defer reader.close();
    const want: cwal.Conn.Outcome = if (durable) .prepared else .unknown;
    if (reader.lookupOutcome(xidOf(8))) |o| try std.testing.expectEqual(want, o) else |err| {
        try std.testing.expectEqual(error.Busy, err);
        try std.testing.expect(online);
    }
    try std.testing.expectEqual(want, try w.lookupOutcome(xidOf(8)));
    try std.testing.expectEqual(want, try reader.lookupOutcome(xidOf(8)));
    const r = try w.resolveOutcome(xidOf(8), true);
    try std.testing.expectEqual(r.outcome, try w.lookupOutcome(xidOf(8)));
    try std.testing.expectEqual(if (durable) cwal.Conn.Outcome.committed else .unknown, r.outcome);
    try expectRows(w, if (durable) .committed else .aborted);
    try std.testing.expect(try integrityOk(w));
    try std.testing.expectEqual(@as(usize, 0), holdCount(w));
    try std.testing.expectEqual(@as(usize, 0), try set.sidecars());
    try w.beginDeclared(0b11, 0b11);
    try w.exec("insert into main.t(v) values (1)");
    try w.exec("insert into m1.t(v) values (1)");
    try w.commit();
}

fn prepareKills() anyerror!void {
    for (prepare_points) |point| {
        for ([_]bool{ true, false }) |online| {
            prepareKillCase(point, online) catch |err| {
                std.debug.print("prepare kill {s} online={}: {s}\n", .{ point, online, @errorName(err) });
                return err;
            };
        }
    }
}

test "prepare: a prepare killed in its phase two is rolled back or held, never visible (10 cases)" {
    registerOnce();
    try prepareKills();
}

/// A prepare that died between its sidecar's rename and the directory's
/// sync: the name can still be lost with the power, so whoever settles the
/// hold syncs the directory first, and says nothing while it cannot.
fn scenarioSettleSync() anyerror!void {
    for ([_]bool{ true, false }) |online| {
        var set: Set = undefined;
        try set.init(base_rows);
        defer set.deinit();
        const keeper = try killPrepare(&set, "prep-renamed", online);
        defer if (keeper) |k| k.close();
        {
            failFrom("raw-dir-sync", 1, true);
            defer failNone();
            if (keeper) |k| {
                try std.testing.expectError(error.Io, k.lookupOutcome(xidOf(8)));
            } else if (cwal.Conn.open(set.slice(), writer)) |w| {
                w.close();
                return error.TestUnexpectedResult;
            } else |err| try std.testing.expectEqual(error.Io, err);
            try std.testing.expect(cwal.fault.fail_seen != 0);
        }
        const w = keeper orelse try cwal.Conn.open(set.slice(), writer);
        defer if (keeper == null) w.close();
        try std.testing.expectEqual(cwal.Conn.Outcome.prepared, try w.lookupOutcome(xidOf(8)));
        try std.testing.expectEqual(cwal.Conn.Outcome.committed, (try w.resolveOutcome(xidOf(8), true)).outcome);
        try expectRows(w, .committed);
    }
}

test "prepare: a dead prepare's sidecar is a vote only once its directory is synced (2 cases)" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    try scenarioSettleSync();
}

// A lookup during a resolution's commit window reads at a cut: it sees
// the prepare as prepared (or is refused), never the commit half done.
var window_reader: ?*cwal.Conn = null;
var window_seen: ?anyerror!cwal.Conn.Outcome = null;

fn lookupInWindow(name: []const u8) void {
    if (!std.mem.eql(u8, name, "phase2")) return;
    const r = window_reader orelse return;
    window_reader = null;
    window_seen = r.lookupOutcome(xidOf(6));
}

fn scenarioWindowLookup() anyerror!void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    const other = try cwal.Conn.open(set.slice(), writer);
    defer other.close();
    try prepareRows(w, xidOf(6));
    window_reader = other;
    window_seen = null;
    cwal.test_delay.point_hook = lookupInWindow;
    const r = w.resolveOutcome(xidOf(6), true);
    cwal.test_delay.point_hook = null;
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, (try r).outcome);
    const seen = window_seen orelse return error.TestUnexpectedResult;
    if (seen) |o| try std.testing.expectEqual(cwal.Conn.Outcome.prepared, o) else |err| try std.testing.expectEqual(error.Busy, err);
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, try other.lookupOutcome(xidOf(6)));
}

test "prepare: a lookup during a resolution's commit window reads at a cut" {
    registerOnce();
    try scenarioWindowLookup();
}

// A lookup's two reads, the recorded outcome and the holds, with a
// resolution between them: whatever the order, it must not say `unknown`
// of a transaction that commits (a coordinator reads that as never
// prepared).
var between_resolver: ?*cwal.Conn = null;
var between_commit = true;

fn resolveBetweenReads(name: []const u8) void {
    if (!std.mem.eql(u8, name, "outcome-between-reads")) return;
    const w = between_resolver orelse return;
    between_resolver = null;
    _ = w.resolveOutcome(xidOf(10), between_commit) catch |err| std.debug.panic("resolve between reads: {s}", .{@errorName(err)});
}

fn scenarioLookupRace() anyerror!void {
    for ([_]bool{ true, false }) |commit_it| {
        for ([_]cwal.Role{ .writer, .reader }) |role| {
            var set: Set = undefined;
            try set.init(base_rows);
            defer set.deinit();
            const w = try cwal.Conn.open(set.slice(), writer);
            defer w.close();
            var options = writer;
            options.role = role;
            const other = try cwal.Conn.open(set.slice(), options);
            defer other.close();
            try prepareRows(w, xidOf(10));
            between_resolver = w;
            between_commit = commit_it;
            cwal.test_delay.point_hook = resolveBetweenReads;
            const seen = other.lookupOutcome(xidOf(10));
            cwal.test_delay.point_hook = null;
            try std.testing.expect(between_resolver == null);
            const want: cwal.Conn.Outcome = if (commit_it) .committed else .aborted;
            const got = try seen;
            if (got != .prepared) try std.testing.expectEqual(want, got);
            try std.testing.expectEqual(want, try other.lookupOutcome(xidOf(10)));
        }
    }
}

test "prepare: a resolution between a lookup's two reads never reads as unknown (4 cases)" {
    registerOnce();
    try scenarioLookupRace();
}

// While a prepare runs, its hold is only reserved: it can still fail, so a
// lookup by any handle is `Busy`, never `prepared` nor `unknown`.
var live_handles: [2]*cwal.Conn = undefined;
var live_point: []const u8 = "";
var live_seen: [2]?anyerror!cwal.Conn.Outcome = .{ null, null };

fn lookupDuringPrepare(name: []const u8) void {
    if (!std.mem.eql(u8, name, live_point)) return;
    live_point = "";
    for (live_handles, &live_seen) |h, *seen| seen.* = h.lookupOutcome(xidOf(11));
}

fn scenarioLookupLive() anyerror!void {
    for (prepare_points) |point| {
        var set: Set = undefined;
        try set.init(base_rows);
        defer set.deinit();
        const w = try cwal.Conn.open(set.slice(), writer);
        defer w.close();
        const other = try cwal.Conn.open(set.slice(), writer);
        defer other.close();
        var options = writer;
        options.role = .reader;
        const reader = try cwal.Conn.open(set.slice(), options);
        defer reader.close();
        live_handles = .{ other, reader };
        live_seen = .{ null, null };
        live_point = point;
        cwal.test_delay.point_hook = lookupDuringPrepare;
        const r = prepareRows(w, xidOf(11));
        cwal.test_delay.point_hook = null;
        try r;
        for (live_seen) |seen| try std.testing.expectError(error.Busy, seen orelse return error.TestUnexpectedResult);
        for (live_handles) |h| try std.testing.expectEqual(cwal.Conn.Outcome.prepared, try h.lookupOutcome(xidOf(11)));
    }
}

test "prepare: a lookup is Busy while its prepare still runs (5 cases)" {
    registerOnce();
    try scenarioLookupLive();
}

// -- Store slots, copies and the sweep (#407) -----------------------------------

/// A prepare that writes m1 alone holds slot 1: a `remove` of slot 1,
/// committed on main, and a detach of it are refused with `Busy`; once
/// resolved, nothing refuses them.
fn scenarioRemoveHeld() anyerror!void {
    var set: Set = undefined;
    try set.init(10);
    defer set.deinit();
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    const other = try cwal.Conn.open(set.slice(), writer);
    defer other.close();
    try w.beginDeclared(0b10, 0b10);
    try w.exec("insert into m1.t(v) values (1)");
    try w.prepare(xidOf(12));

    try other.beginDeclared(0b01, 0b01);
    try other.exec("insert into main.t(v) values (1)");
    other.setMemberOp(.remove, 1, null);
    try std.testing.expectError(error.Busy, other.commit());
    if (c.sqlite3_get_autocommit(other.db) == 0) other.rollbackOpen();
    try std.testing.expectEqual(@as(i64, 10), try count(other, "select count(*) from main.t"));
    try std.testing.expectError(error.Busy, other.detachMember(1, .release));
    try std.testing.expectEqual(@as(usize, 1), holdCount(other));

    try std.testing.expectEqual(cwal.Conn.Outcome.committed, (try w.resolveOutcome(xidOf(12), true)).outcome);
    try std.testing.expectEqual(@as(i64, 11), try count(other, "select count(*) from m1.t"));
    try std.testing.expect(try integrityOk(other));
}

test "prepare: a held slot cannot be removed or detached until its prepare is resolved" {
    registerOnce();
    try scenarioRemoveHeld();
}

/// Copy the files of directory `from` and its subdirectories into `to`,
/// as a file-level copy does: new files, so new inodes.
fn copyTree(from: []const u8, to: []const u8) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.Dir.cwd().createDir(io, to, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    var dir = try std.Io.Dir.cwd().openDir(io, from, .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        var from_buffer: [512]u8 = undefined;
        var to_buffer: [512]u8 = undefined;
        const source = try std.fmt.bufPrint(&from_buffer, "{s}/{s}", .{ from, entry.name });
        const destination = try std.fmt.bufPrint(&to_buffer, "{s}/{s}", .{ to, entry.name });
        switch (entry.kind) {
            .directory => try copyTree(source, destination),
            .file => try std.Io.Dir.cwd().copyFile(source, std.Io.Dir.cwd(), destination, io, .{}),
            else => {},
        }
    }
}

/// A writer open of `paths` fails with `ProtocolViolation` (a handle that
/// opened is closed, not printed).
fn expectOpenRefused(paths: []const []const u8) !void {
    if (cwal.Conn.open(paths, writer)) |opened| {
        opened.close();
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expectEqual(error.ProtocolViolation, err);
}

/// A file-level copy of a set with a live sidecar (decisions 7.6): a
/// writer open of the copy is refused before it changes anything, a reader
/// opens it and holds nothing, and the original resolves the prepare.
fn scenarioCopied() anyerror!void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    {
        const w = try cwal.Conn.open(set.slice(), writer);
        defer w.close();
        try prepareRows(w, xidOf(13));
    }
    var copy: Set = undefined;
    try copy.init(0);
    defer copy.deinit();
    var dir_buffers: [2][256]u8 = undefined;
    const from = try std.fmt.bufPrint(&dir_buffers[0], ".zig-cache/tmp/{s}", .{&set.tmp.sub_path});
    const to = try std.fmt.bufPrint(&dir_buffers[1], ".zig-cache/tmp/{s}", .{&copy.tmp.sub_path});
    try copyTree(from, to);

    var ids: [2]cwal.Xid = undefined;
    try std.testing.expectEqual(@as(usize, 1), try cwal.Conn.foreignSidecars(copy.paths[0], &ids));
    try std.testing.expectEqualSlices(u8, &xidOf(13), &ids[0]);
    try std.testing.expectEqual(@as(usize, 0), try cwal.Conn.foreignSidecars(set.paths[0], &ids));
    try expectOpenRefused(copy.slice());
    {
        const r = try cwal.Conn.open(copy.slice(), .{ .mode = .cwal, .role = .reader, .busy_timeout_ms = 0 });
        defer r.close();
        try std.testing.expectEqual(@as(usize, 0), holdCount(r));
        try expectRows(r, .aborted);
    }
    try expectOpenRefused(copy.slice());
    try std.testing.expectEqual(@as(usize, 1), try copy.sidecars());

    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    try std.testing.expectEqual(@as(usize, 1), holdCount(w));
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, (try w.resolveOutcome(xidOf(13), true)).outcome);
    try expectRows(w, .committed);
}

test "prepare: a file-level copy with a live sidecar refuses writer opens; the original resolves it" {
    registerOnce();
    try scenarioCopied();
}

/// A main file created again in place (ext4 reuses its inode number at
/// once) is another installation only by its birth time. Recorded as a
/// sidecar whose birth time is not main's: a writer open refuses it, and
/// with the recorded time restored the original resolves it. Skips where
/// the file system reports no birth time.
fn scenarioBirthTime() anyerror!void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    {
        const w = try cwal.Conn.open(set.slice(), writer);
        defer w.close();
        try prepareRows(w, xidOf(14));
    }
    var buf: [1100]u8 = undefined;
    const path = try cwal.Conn.sidecarPath(&buf, set.paths[0], &xidOf(14), false);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.Io.Threaded.global_single_threaded.io(), path, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(bytes);
    const btime = std.mem.readInt(u64, bytes[72..80], .little);
    if (btime == 0) return error.SkipZigTest;
    try std.testing.expectEqual(cwal.fileId(set.paths[0].ptr).?.btime, btime);
    try rewriteBirthTime(path, bytes, btime +% 1);
    try std.testing.expect(!(try cwal.Conn.sidecarInstalled(set.paths[0], &xidOf(14))).?);
    try expectOpenRefused(set.slice());
    try rewriteBirthTime(path, bytes, btime);
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, (try w.resolveOutcome(xidOf(14), true)).outcome);
    try expectRows(w, .committed);
}

/// Write `bytes`, a sidecar, to `path` with `btime` as main's birth time
/// and its CRC recomputed.
fn rewriteBirthTime(path: []const u8, bytes: []u8, btime: u64) !void {
    std.mem.writeInt(u64, bytes[72..80], btime, .little);
    const crc = std.hash.crc.@"CRC-32/ISCSI".hash(bytes[0 .. bytes.len - 4]);
    std.mem.writeInt(u32, bytes[bytes.len - 4 ..][0..4], crc, .little);
    try std.Io.Dir.cwd().writeFile(std.Io.Threaded.global_single_threaded.io(), .{ .sub_path = path, .data = bytes });
}

test "prepare: a sidecar records main's birth time; another birth time is another installation" {
    registerOnce();
    try scenarioBirthTime();
}

/// Kill a child at `point` of its commit of `xidOf(7)`. Returns the handle
/// that had the set open meanwhile (`online`), else null.
fn killResolver(set: *Set, point: []const u8, online: bool) !?*cwal.Conn {
    const keeper: ?*cwal.Conn = if (online) try cwal.Conn.open(set.slice(), writer) else null;
    errdefer if (keeper) |k| k.close();
    var child = try cwal_child.spawn(resolveUntil, .{ set.slice(), .{ .commit = true, .point = point } }, .{});
    try child.finish();
    return keeper;
}

/// A resolver killed after its outcome commit, before its unlink or its
/// release: the next writer's open releases the hold (and removes the
/// sidecar) with no resolution call.
fn sweepCase(point: []const u8, online: bool) !void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    const keeper = try killResolver(&set, point, online);
    defer if (keeper) |k| k.close();

    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    // Offline after the unlink, no hold came back: nothing to sweep.
    const expect_swept: u64 = if (online or std.mem.eql(u8, point, "resolve-before-unlink")) 1 else 0;
    try std.testing.expectEqual(expect_swept, w.stats.swept);
    try std.testing.expectEqual(@as(usize, 0), holdCount(w));
    if (keeper) |k| try std.testing.expectEqual(@as(usize, 0), holdCount(k));
    try std.testing.expectEqual(@as(usize, 0), try set.sidecars());
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, try w.lookupOutcome(xidOf(7)));
    try expectRows(w, .committed);
    // A resolution after the sweep, either way, returns the recorded
    // outcome and applies nothing again.
    for ([_]bool{ true, false }) |decision| {
        try std.testing.expectEqual(cwal.Conn.Resolution{ .outcome = .committed, .recorded = false }, try w.resolveOutcome(xidOf(7), decision));
    }
    try expectRows(w, .committed);
    try w.beginDeclared(0b11, 0b11);
    try w.exec("insert into main.t(v) values (1)");
    try w.exec("insert into m1.t(v) values (1)");
    try w.commit();
}

fn sweepCases() anyerror!void {
    for ([_][]const u8{ "resolve-before-unlink", "resolve-before-release" }) |point| {
        for ([_]bool{ true, false }) |online| {
            sweepCase(point, online) catch |err| {
                std.debug.print("sweep case {s} online={}: {s}\n", .{ point, online, @errorName(err) });
                return err;
            };
        }
    }
}

test "prepare: an open releases the holds whose outcome a killed resolver recorded (4 cases)" {
    registerOnce();
    try sweepCases();
}

// -- A resolution or a forget on one member, killed once published (#416) ---------

/// Prepare `xid`: one row for m1 alone.
fn prepareOne(conn: *cwal.Conn, xid: cwal.Xid) cwal.Conn.PrepareError!void {
    try conn.beginDeclared(0, 0b10);
    try conn.exec("insert into m1.t(v) values (1)");
    try conn.prepare(xid);
}

const SoloStep = enum { prepare, commit, abort, forget };

/// A child's body, as `resolveUntil`.
fn soloUntil(paths: []const []const u8, step: SoloStep, point: []const u8) !void {
    const w = try cwal.Conn.open(paths, writer);
    kill_point = point;
    if (step == .prepare) cwal.test_delay.point_hook = killAt;
    try prepareOne(w, xidOf(9));
    if (step == .forget) _ = try w.resolveOutcome(xidOf(9), true);
    cwal.test_delay.point_hook = killAt;
    if (step == .forget) {
        _ = try w.forgetOutcome(xidOf(9));
    } else {
        _ = try w.resolveOutcome(xidOf(9), step == .commit);
    }
    return error.PointNotReached;
}

/// A child runs `step` for `xidOf(9)`, prepared on m1 alone, and is killed
/// at `point`, with m1 published and its window open. Returns a handle that
/// was open meanwhile.
fn killSolo(set: *const Set, step: SoloStep, point: []const u8) !*cwal.Conn {
    const keeper = try cwal.Conn.open(set.slice(), writer);
    errdefer keeper.close();
    var child = try cwal_child.spawn(soloUntil, .{ set.slice(), step, point }, .{});
    try child.finish();
    return keeper;
}

const Release = enum { open, write, forget };

/// A lookup reads a durable resolution whose resolver died. A forget and the
/// next writer's open release its hold, and so does a write, which goes on
/// (#833).
fn scenarioSoloResolved(commit: bool, release: Release) !void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    const k = try killSolo(&set, if (commit) .commit else .abort, "phase2");
    defer k.close();
    const want: cwal.Conn.Outcome = if (commit) .committed else .aborted;
    try std.testing.expectEqual(want, try k.lookupOutcome(xidOf(9)));
    try std.testing.expectEqual([2]i64{ base_rows, base_rows + @as(i64, @intFromBool(commit)) }, try rows(k));
    try std.testing.expectEqual(@as(usize, 1), holdCount(k));
    if (release == .write) try k.autocommit("insert into m1.t(v) values (2)");
    if (release == .forget) try std.testing.expect(try k.forgetOutcome(xidOf(9)));
    try std.testing.expectEqual(@as(u64, @intFromBool(release != .open)), k.stats.swept);

    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    try std.testing.expectEqual(@as(u64, @intFromBool(release == .open)), w.stats.swept);
    try std.testing.expectEqual(@as(usize, 0), holdCount(k));
    try std.testing.expectEqual(@as(usize, 0), try set.sidecars());
    if (release != .write) try k.autocommit("insert into m1.t(v) values (2)");
    try std.testing.expectEqual(release != .forget, try k.forgetOutcome(xidOf(9)));
    try std.testing.expectEqual(cwal.Conn.Outcome.unknown, try w.lookupOutcome(xidOf(9)));
    try std.testing.expect(try integrityOk(w));
}

fn scenarioSoloCommitted() anyerror!void {
    for (std.enums.values(Release)) |release| try scenarioSoloResolved(true, release);
}

fn scenarioSoloAborted() anyerror!void {
    for (std.enums.values(Release)) |release| try scenarioSoloResolved(false, release);
}

/// A child: a prepare that reads main and writes m1, killed as its
/// resolution has published m1.
fn deadDecision(paths: []const []const u8) !void {
    const w = try cwal.Conn.open(paths, writer);
    try w.beginDeclared(0b01, 0b10);
    try w.exec("insert into m1.t(v) values (1)");
    try w.prepare(xidOf(9));
    kill_point = "phase2";
    cwal.test_delay.point_hook = killAt;
    _ = try w.resolveOutcome(xidOf(9), true);
    return error.PointNotReached;
}

/// A write of a member the decided transaction only read finds no trace of
/// the dead commit on it, and still learns that it was recorded (#833).
fn scenarioDeadDecision() anyerror!void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    const k = try cwal.Conn.open(set.slice(), writer);
    defer k.close();
    var child = try cwal_child.spawn(deadDecision, .{set.slice()}, .{});
    try child.finish();
    try std.testing.expectEqual(@as(usize, 1), holdCount(k));
    try k.beginDeclared(0, 0b01);
    try k.exec("insert into main.t(v) values (1)");
    try k.commit();
    try std.testing.expectEqual(@as(u64, 1), k.stats.swept);
    try std.testing.expectEqual(@as(usize, 0), holdCount(k));
    try std.testing.expectEqual(@as(usize, 0), try set.sidecars());
    try std.testing.expectEqual([2]i64{ base_rows + 1, base_rows + 1 }, try rows(k));
    try std.testing.expect(try integrityOk(k));
}

test "prepare: a write finds the outcome of a resolver that died in its commit, on a member it only read (#833)" {
    registerOnce();
    try scenarioDeadDecision();
}

/// A member declared as a write and not written is held, also by a set that
/// opens again with only the sidecar to tell it (#884).
fn scenarioUnwritten() anyerror!void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    for ([_]bool{ false, true }) |commit| {
        {
            const w = try cwal.Conn.open(set.slice(), writer);
            defer w.close();
            try w.beginDeclared(0b11, 0b11);
            try w.exec("insert into m1.t(v) values (1)");
            try w.prepare(xidOf(7));
            try std.testing.expectError(error.Busy, w.autocommit("insert into main.t(v) values (1)"));
        }
        const w = try cwal.Conn.open(set.slice(), writer);
        defer w.close();
        try std.testing.expectError(error.Busy, w.autocommit("insert into main.t(v) values (1)"));
        var sc = try cwal.Conn.readSidecar(set.paths[0], &xidOf(7)) orelse return error.TestUnexpectedResult;
        defer sc.deinit();
        try std.testing.expectEqual([2]u32{ 0b10, 0b01 }, [2]u32{ sc.wmask, sc.rmask });
        try std.testing.expect((try w.resolveOutcome(xidOf(7), commit)).recorded);
        try std.testing.expectEqual(@as(usize, 0), holdCount(w));
        try w.autocommit("insert into main.t(v) values (1)");
        try std.testing.expect(try w.forgetOutcome(xidOf(7)));
        try std.testing.expect(try integrityOk(w));
    }
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    try std.testing.expectEqual([2]i64{ base_rows + 2, base_rows + 1 }, try rows(w));
}

test "prepare: a member declared as a write and not written is held (#884)" {
    registerOnce();
    try scenarioUnwritten();
}

/// A handle prepares with a query open: what it reads has the row of its own
/// commit. No lookup of it may take that for the outcome (#858).
fn scenarioOwnPrepare(commit: bool, by_other: bool) !void {
    errdefer std.debug.print("^ commit: {}, decided by another handle: {}\n", .{ commit, by_other });
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    const k = try cwal.Conn.open(set.slice(), writer);
    defer k.close();
    const other = try cwal.Conn.open(set.slice(), writer);
    defer other.close();
    // An earlier one, whose row is true.
    try prepareOne(k, xidOf(8));
    _ = try k.resolveOutcome(xidOf(8), true);
    const x = xidOf(9);
    var query: ?*c.sqlite3_stmt = null;
    {
        defer _ = c.sqlite3_finalize(query);
        try k.beginDeclared(0b11, 0b11);
        try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(k.db, "select k from m1.t", -1, &query, null));
        try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(query));
        try k.exec("insert into main.t(v) values (1); insert into m1.t(v) values (1)");
        try k.prepare(x);
        for ([_]bool{ false, true }) |decided| {
            if (decided) {
                if (!by_other) break;
                try std.testing.expect((try other.resolveOutcome(x, commit)).recorded);
            }
            const held: usize = @intFromBool(!decided);
            try std.testing.expectEqual(.unknown, try k.recordedOutcome(x));
            try std.testing.expectEqual(.committed, try k.recordedOutcome(xidOf(8)));
            try std.testing.expectError(error.Busy, k.lookupOutcome(x));
            try std.testing.expectError(error.Busy, k.forgetOutcome(x));
            if (k.resolveOutcome(x, commit)) |_| return error.ResolvedBesideQuery else |err| {
                try std.testing.expect(err == error.Busy or err == error.Conflict);
            }
            k.sweepResolved();
            try std.testing.expect(!k.releaseDecided(std.math.maxInt(u32)));
            try std.testing.expectEqual(held, holdCount(other));
            try std.testing.expectEqual(held, try set.sidecars());
            try std.testing.expectEqual(@as(u64, 0), k.stats.swept);
        }
    }
    const want: cwal.Conn.Outcome = if (commit) .committed else .aborted;
    if (!by_other) {
        try std.testing.expectEqual(.prepared, try k.lookupOutcome(x));
        try std.testing.expect((try k.resolveOutcome(x, commit)).recorded);
    }
    try std.testing.expectEqual(want, try k.lookupOutcome(x));
    try std.testing.expectEqual(want, try other.lookupOutcome(x));
    const more: i64 = @intFromBool(commit);
    try std.testing.expectEqual([2]i64{ base_rows + more, base_rows + 1 + more }, try rows(k));
    try std.testing.expectEqual([2]i64{ base_rows + more, base_rows + 1 + more }, try rows(other));
    try std.testing.expect(try k.forgetOutcome(x));
    try std.testing.expect(try integrityOk(other));
}

test "prepare: a handle with a query open never takes its own prepare for the outcome (#858)" {
    registerOnce();
    for ([_]bool{ true, false }) |commit| for ([_]bool{ false, true }) |by_other| try scenarioOwnPrepare(commit, by_other);
}

/// The same with no lookup first: the open's own read finds the outcome.
fn scenarioSoloSwept() anyerror!void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    const k = try killSolo(&set, .commit, "phase2");
    defer k.close();
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    try std.testing.expectEqual(@as(u64, 1), w.stats.swept);
    try k.autocommit("insert into m1.t(v) values (2)");
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, try k.lookupOutcome(xidOf(9)));
}

/// A durable forget whose caller died: the next lookup finds no outcome.
fn scenarioSoloForgotten() anyerror!void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    const k = try killSolo(&set, .forget, "phase2");
    defer k.close();
    try std.testing.expectEqual(cwal.Conn.Outcome.unknown, try k.lookupOutcome(xidOf(9)));
    try std.testing.expect(!try k.forgetOutcome(xidOf(9)));
    try std.testing.expectEqual([2]i64{ base_rows, base_rows + 1 }, try rows(k));
}

/// A prepare killed while its frames on its one member are published is
/// never finished by a read: the row stays invisible, and a read takes no
/// query for it.
fn scenarioSoloPrepare() anyerror!void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    const k = try killSolo(&set, .prepare, "prep-before-rollback");
    defer k.close();
    try std.testing.expectEqual([2]i64{ base_rows, base_rows }, try rows(k));
    try std.testing.expectEqual(@as(u64, 0), k.stats.solo_queries);
    try std.testing.expectEqual(cwal.Conn.Outcome.prepared, try k.lookupOutcome(xidOf(9)));
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, (try k.resolveOutcome(xidOf(9), true)).outcome);
    try std.testing.expectEqual([2]i64{ base_rows, base_rows + 1 }, try rows(k));
}

test "prepare: a killed resolution, forget or prepare on one member, as the next reads see it (5 cases)" {
    registerOnce();
    try scenarioSoloCommitted();
    try scenarioSoloAborted();
    try scenarioSoloSwept();
    try scenarioSoloForgotten();
    try scenarioSoloPrepare();
}

// -- Sidecars that cannot be read, or go missing (#416) --------------------------

const read_failures = [_][]const u8{ "prep-sidecar-open", "prep-sidecar-read", "prep-sidecar-alloc" };

/// Expect `xid` still prepared and its members held, as `conn` sees them.
fn expectStillHeld(conn: *cwal.Conn, xid: cwal.Xid) !void {
    try std.testing.expectEqual(@as(usize, 1), holdCount(conn));
    try std.testing.expectEqual(cwal.Conn.Outcome.prepared, try conn.lookupOutcome(xid));
    try std.testing.expectError(error.Busy, conn.autocommit("insert into main.t(v) values (1)"));
    try std.testing.expectError(error.Busy, conn.autocommit("insert into m1.t(v) values (1)"));
}

/// A sidecar that cannot be read now (no descriptor, an I/O error, no
/// memory) fails the resolution and keeps the prepare; so does an open,
/// which cannot rebuild the hold. Once it can be read, all is as before.
fn scenarioUnreadable() anyerror!void {
    for (read_failures) |tag| {
        for ([_]bool{ true, false }) |commit_it| {
            var set: Set = undefined;
            try set.init(base_rows);
            defer set.deinit();
            {
                const w = try cwal.Conn.open(set.slice(), writer);
                defer w.close();
                const other = try cwal.Conn.open(set.slice(), writer);
                defer other.close();
                try prepareRows(w, xidOf(12));
                {
                    failFrom(tag, 1, true);
                    defer failNone();
                    try std.testing.expectError(error.Io, other.resolveOutcome(xidOf(12), commit_it));
                    try std.testing.expect(cwal.fault.fail_seen != 0);
                }
                try expectStillHeld(other, xidOf(12));
                try expectStillHeld(w, xidOf(12));
            }
            {
                failFrom(tag, 1, true);
                defer failNone();
                try expectOpenFails(&set, error.Io);
                // Listed without opening the set: no guess either.
                if (std.mem.eql(u8, tag, "prep-sidecar-open")) try std.testing.expectError(error.Io, cwal.Conn.sidecarInstalled(set.paths[0], &xidOf(12)));
            }
            const w = try cwal.Conn.open(set.slice(), writer);
            defer w.close();
            try expectStillHeld(w, xidOf(12));
            const want: cwal.Conn.Outcome = if (commit_it) .committed else .aborted;
            try std.testing.expectEqual(cwal.Conn.Resolution{ .outcome = want, .recorded = true }, try w.resolveOutcome(xidOf(12), commit_it));
            try expectRows(w, want);
        }
    }
}

fn expectOpenFails(set: *const Set, want: anyerror) !void {
    if (cwal.Conn.open(set.slice(), writer)) |w| {
        w.close();
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expectEqual(want, err);
}

/// A writer open that cannot read which installation a sidecar is of does
/// not go on as if it were this one.
fn scenarioUnreadInstall() anyerror!void {
    var set: Set = undefined;
    try set.init(10);
    defer set.deinit();
    {
        const w = try cwal.Conn.open(set.slice(), writer);
        defer w.close();
        try prepareRows(w, xidOf(12));
    }
    failFrom("prep-sidecar-open", 1, false);
    defer failNone();
    try expectOpenFails(&set, error.Io);
}

/// Flip one bit of the file at `path`, at `offset`.
fn flipBit(path: [:0]const u8, offset: u64) !void {
    const io = std.testing.io;
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    var byte: [1]u8 = undefined;
    if (try file.readPositionalAll(io, &byte, offset) != 1) return error.TestUnexpectedResult;
    byte[0] ^= 1;
    try file.writePositionalAll(io, &byte, offset);
}

/// A damaged sidecar keeps its hold and refuses every resolution and every
/// open, before a restart and after it.
fn scenarioDamaged() anyerror!void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    var buf: [1100]u8 = undefined;
    const path = try cwal.Conn.sidecarPath(&buf, set.paths[0], &xidOf(12), false);
    {
        const w = try cwal.Conn.open(set.slice(), writer);
        defer w.close();
        try prepareRows(w, xidOf(12));
        try flipBit(path, 300);
        for ([_]bool{ true, false }) |commit_it| {
            try std.testing.expectError(error.ProtocolViolation, w.resolveOutcome(xidOf(12), commit_it));
            try expectStillHeld(w, xidOf(12));
        }
    }
    try expectOpenFails(&set, error.ProtocolViolation);
    try flipBit(path, 300);
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    try expectStillHeld(w, xidOf(12));
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, (try w.resolveOutcome(xidOf(12), true)).outcome);
    try expectRows(w, .committed);
}

/// A hold whose sidecar something outside Zova took away, with no outcome
/// recorded: a resolution neither answers `unknown` nor releases it.
fn scenarioLost() anyerror!void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    try prepareRows(w, xidOf(12));
    var buf: [1100]u8 = undefined;
    const path = try cwal.Conn.sidecarPath(&buf, set.paths[0], &xidOf(12), false);
    var aside_buf: [1100]u8 = undefined;
    const aside = try std.fmt.bufPrintSentinel(&aside_buf, "{s}.aside", .{set.paths[0]}, 0);
    try os.rename(path, aside);
    for ([_]bool{ true, false }) |commit_it| {
        try std.testing.expectError(error.ProtocolViolation, w.resolveOutcome(xidOf(12), commit_it));
        try expectStillHeld(w, xidOf(12));
    }
    try os.rename(aside, path);
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, (try w.resolveOutcome(xidOf(12), true)).outcome);
    try expectRows(w, .committed);
}

/// A dead prepare whose sidecar is durable but cannot be read now, or is
/// damaged: recovery settles nothing, and its members stay refused.
fn scenarioSettleUnread() anyerror!void {
    for (read_failures ++ [_][]const u8{"damaged"}) |tag| {
        const damaged = std.mem.eql(u8, tag, "damaged");
        const want: anyerror = if (damaged) error.ProtocolViolation else error.Io;
        var set: Set = undefined;
        try set.init(base_rows);
        defer set.deinit();
        const w = (try killPrepare(&set, "prep-sidecar-durable", true)).?;
        defer w.close();
        var buf: [1100]u8 = undefined;
        const path = try cwal.Conn.sidecarPath(&buf, set.paths[0], &xidOf(8), false);
        {
            if (damaged) try flipBit(path, 300) else failFrom(tag, 1, true);
            defer failNone();
            try std.testing.expectError(want, w.lookupOutcome(xidOf(8)));
            try std.testing.expectError(want, w.resolveOutcome(xidOf(8), true));
            if (w.autocommit("insert into main.t(v) values (1)")) |_| return error.TestUnexpectedResult else |_| {}
            try std.testing.expectEqual(@as(usize, 1), holdCount(w));
        }
        if (damaged) try flipBit(path, 300);
        try std.testing.expectEqual(cwal.Conn.Outcome.prepared, try w.lookupOutcome(xidOf(8)));
        try std.testing.expectEqual(cwal.Conn.Outcome.committed, (try w.resolveOutcome(xidOf(8), true)).outcome);
        try expectRows(w, .committed);
    }
}

/// `xid` answers `want` on `conn`, and again after every handle closed
/// (closing `conn`); then it resolves, or can be prepared again.
fn expectSameAfterRestart(set: *const Set, conn: *cwal.Conn, xid: cwal.Xid, want: cwal.Conn.Outcome) !void {
    {
        defer conn.close();
        try std.testing.expectEqual(want, try conn.lookupOutcome(xid));
        try expectRows(conn, .aborted);
    }
    try std.testing.expectEqual(@as(usize, if (want == .prepared) 1 else 0), try set.sidecars());
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    try std.testing.expectEqual(want, try w.lookupOutcome(xid));
    if (want == .unknown) {
        try std.testing.expectEqual(cwal.Conn.Outcome.unknown, (try w.resolveOutcome(xid, false)).outcome);
        try prepareRows(w, xid);
    }
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, (try w.resolveOutcome(xid, true)).outcome);
    try expectRows(w, .committed);
    try std.testing.expect(try integrityOk(w));
}

/// A prepare that fails at each of its directory steps, once or from there
/// on: it leaves a prepare that resolves, or nothing, and the id's answer
/// is the same after a restart. The steps: the directory made (1) and its
/// entry synced (2), the sidecar renamed (3) and synced (4), and taken back
/// (5) and that synced (6).
fn scenarioFailedPrepare() anyerror!void {
    for (1..6) |at| {
        for ([_]bool{ false, true }) |sticky| {
            errdefer std.debug.print("prepare failing at step {d} sticky={}\n", .{ at, sticky });
            var set: Set = undefined;
            try set.init(base_rows);
            defer set.deinit();
            const w = try cwal.Conn.open(set.slice(), writer);
            var w_open = true;
            defer if (w_open) w.close();
            failFrom("prep-dir-op,raw-dir-sync", at, sticky);
            defer failNone();
            const r = prepareRows(w, xidOf(13));
            // Nothing has answered for it yet, and nothing may while its
            // sidecar is not known to be gone or to stay.
            const left = sticky and (at == 3 or at == 4);
            if (left) try std.testing.expectError(error.Io, w.lookupOutcome(xidOf(13)));
            failNone();
            if (at == 5) try r else try std.testing.expectError(error.Io, r);
            const want: cwal.Conn.Outcome = if (at == 5 or (at == 4 and sticky)) .prepared else .unknown;
            w_open = false;
            try expectSameAfterRestart(&set, w, xidOf(13), want);
        }
    }
}

/// A prepare that failed at its directory's sync and was killed while it
/// took its sidecar back.
fn failedPrepareKills() anyerror!void {
    child_fail = .{ .tag = "raw-dir-sync", .at = 2 };
    defer child_fail = null;
    for ([_][]const u8{ "prep-failed", "prep-failed-unlinked", "prep-before-install" }) |point| {
        for ([_]bool{ true, false }) |online| {
            errdefer std.debug.print("failed prepare killed at {s} online={}\n", .{ point, online });
            var set: Set = undefined;
            try set.init(base_rows);
            defer set.deinit();
            const keeper = try killPrepare(&set, point, online);
            var keeper_open = keeper != null;
            defer if (keeper_open) keeper.?.close();
            {
                // The dead process may not have synced the removal: no
                // answer until this one has.
                failFrom("raw-dir-sync", 1, true);
                defer failNone();
                if (keeper) |k| try std.testing.expectError(error.Io, k.lookupOutcome(xidOf(8))) else try expectOpenFails(&set, error.Io);
            }
            const w = keeper orelse try cwal.Conn.open(set.slice(), writer);
            keeper_open = false;
            const want: cwal.Conn.Outcome = if (std.mem.eql(u8, point, "prep-failed")) .prepared else .unknown;
            try expectSameAfterRestart(&set, w, xidOf(8), want);
        }
    }
}

/// A resolver killed after the prepare file lost its name and before the
/// directory's sync: the next one syncs it before the hold goes. The file is
/// under its temporary name until then, so that one which comes back after a
/// power loss is no prepare (#304).
fn scenarioUnlinkUnsynced() anyerror!void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    var w = (try killResolver(&set, "resolve-unlinked", true)).?;
    defer w.close();
    var buf: [1100]u8 = undefined;
    const tmp = try cwal.Conn.sidecarPath(&buf, set.paths[0], &xidOf(7), true);
    try std.testing.expect(cwal.os.exists(tmp));
    {
        failFrom("raw-dir-sync", 1, true);
        defer failNone();
        try std.testing.expectError(error.Io, w.resolveOutcome(xidOf(7), true));
        try std.testing.expectError(error.Busy, w.forgetOutcome(xidOf(7)));
        try std.testing.expectEqual(@as(usize, 1), holdCount(w));
    }
    try std.testing.expectEqual(cwal.Conn.Resolution{ .outcome = .committed, .recorded = false }, try w.resolveOutcome(xidOf(7), true));
    try std.testing.expectEqual(@as(usize, 0), holdCount(w));
    try expectRows(w, .committed);
    // The next open that has the set alone removes the leftover.
    w.close();
    w = try cwal.Conn.open(set.slice(), writer);
    try std.testing.expect(!cwal.os.exists(tmp));
    try expectRows(w, .committed);
    // A resolution that is not interrupted leaves none.
    try w.beginDeclared(0b11, 0b11);
    try w.exec("insert into main.t(v) values (1)");
    try w.exec("insert into m1.t(v) values (1)");
    try w.prepare(xidOf(9));
    _ = try w.resolveOutcome(xidOf(9), false);
    const other = try cwal.Conn.sidecarPath(&buf, set.paths[0], &xidOf(9), true);
    try std.testing.expect(!cwal.os.exists(other));
}

/// A child's body: a prepare in `dir`, which another process made and left
/// unsynced, then a power loss, the `seed`th.
fn prepareUnsynced(paths: []const []const u8, dir: [:0]const u8, seed: usize) !void {
    for (0..seed) |_| _ = cwal.fault.random();
    cwal.fault.powerloss = true;
    const w = try cwal.Conn.open(paths, writer);
    // The first commit syncs the new WALs' entries, in the same
    // directory. The other process makes `<main>-prep` after it.
    try w.beginDeclared(0b11, 0b11);
    try w.exec("insert into main.t(v) values (1)");
    try w.exec("insert into m1.t(v) values (1)");
    try w.commit();
    try w.beginDeclared(0b11, 0b11);
    cwal.raw_file.leftUnsyncedDir(dir);
    try w.exec("insert into main.t(v) values (1)");
    try w.exec("insert into m1.t(v) values (1)");
    try w.prepare(xidOf(13));
    cwal.fault.crash();
}

/// The directory `<main>-prep` made by a process that died before it synced
/// its entry: a prepare in it survives a power loss.
fn scenarioDirUnsynced() anyerror!void {
    for (0..8) |seed| {
        var set: Set = undefined;
        try set.init(50);
        defer set.deinit();
        var buf: [1100]u8 = undefined;
        const dir = try cwal.Conn.sidecarDir(&buf, set.paths[0]);
        try os.mkdir(dir);
        var child = try cwal_child.spawn(prepareUnsynced, .{ set.slice(), dir, seed }, .{});
        // Killed by the crash, not an exit code.
        try std.testing.expectEqual(test_child.Result.killed, try child.wait());
        const w = try cwal.Conn.open(set.slice(), writer);
        defer w.close();
        try std.testing.expectEqual(cwal.Conn.Outcome.prepared, try w.lookupOutcome(xidOf(13)));
        try std.testing.expectEqual(cwal.Conn.Outcome.committed, (try w.resolveOutcome(xidOf(13), true)).outcome);
        try std.testing.expectEqual(@as(i64, 52), try count(w, "select count(*) from main.t"));
    }
}

/// A child process whose prepare of `xidOf(13)` starts when a point of the
/// parent's resolution says so, and stops at `point` until `finish`.
const LivePrepare = struct {
    child: test_child.Child,

    /// In the child.
    var child_point: []const u8 = "";

    /// Returns once the child has the set open.
    fn init(set: *const Set, point: []const u8) !LivePrepare {
        var self: LivePrepare = .{ .child = try cwal_child.spawn(body, .{ set.slice(), point }, .{}) };
        errdefer self.child.kill();
        var byte: [1]u8 = undefined;
        try self.child.receive(&byte);
        return self;
    }
    fn body(paths: []const []const u8, point: []const u8) !void {
        const w = try cwal.Conn.open(paths, writer);
        try test_child.parent.send("o");
        var byte: [1]u8 = undefined;
        try test_child.parent.receive(&byte);
        child_point = point;
        cwal.test_delay.point_hook = atPoint;
        try prepareRows(w, xidOf(13));
        w.close();
    }
    /// Ends the child when the parent closes its end or dies, too.
    fn atPoint(name: []const u8) void {
        if (!std.mem.eql(u8, name, child_point)) return;
        child_point = "";
        test_child.parent.send("p") catch test_child.exit(5);
        var byte: [1]u8 = undefined;
        test_child.parent.receive(&byte) catch test_child.exit(2);
    }
    /// The child's prepare runs, and has reached its point.
    fn run(self: *LivePrepare) !void {
        try self.child.send("s");
        var byte: [1]u8 = undefined;
        try self.child.receive(&byte);
    }
    /// Let the prepare end, and the child with it.
    fn finish(self: *LivePrepare) !void {
        try self.child.send("e");
        try self.child.finish();
    }
    fn deinit(self: *LivePrepare) void {
        self.child.kill();
    }
};

/// What happens at `race_point` of a resolution.
var race_point: []const u8 = "";
var race_child: ?*LivePrepare = null;
var race_other: ?*cwal.Conn = null;
var race_result: anyerror!void = {};

fn raceAt(name: []const u8) void {
    if (!std.mem.eql(u8, name, race_point)) return;
    race_point = "";
    race_result = race();
}

fn race() !void {
    if (race_other) |o| {
        if (race_child == null) return prepareRows(o, xidOf(13));
        // Resolved and forgotten, so that the id can be prepared again
        // (which its coordinator must not do).
        _ = try o.resolveOutcome(xidOf(13), false);
        if (!try o.forgetOutcome(xidOf(13))) return error.TestUnexpectedResult;
    }
    try race_child.?.run();
}

/// `w`'s resolution of `xidOf(13)` with `race` at `point`.
fn resolveRaced(w: *cwal.Conn, commit_it: bool, point: []const u8, child: ?*LivePrepare, other: ?*cwal.Conn) !cwal.Conn.Resolution {
    race_point = point;
    race_child = child;
    race_other = other;
    race_result = error.PointNotReached;
    cwal.test_delay.point_hook = raceAt;
    const r = w.resolveOutcome(xidOf(13), commit_it);
    cwal.test_delay.point_hook = null;
    failNone();
    try race_result;
    return r;
}

/// A prepare that reserves its hold after the resolution looked for one to
/// settle: `Busy`, whatever its sidecar's state, and nothing is released.
fn scenarioResolveReserved() anyerror!void {
    // Without a sidecar yet; with one that is no vote yet, and must not even
    // be read.
    for ([_][]const u8{ "prep-before-rename", "prep-renamed" }) |point| {
        for ([_]bool{ true, false }) |commit_it| {
            var set: Set = undefined;
            try set.init(base_rows);
            defer set.deinit();
            var child = try LivePrepare.init(&set, point);
            defer child.deinit();
            const w = try cwal.Conn.open(set.slice(), writer);
            defer w.close();
            if (cwal.hooks and std.mem.eql(u8, point, "prep-renamed")) failFrom("prep-sidecar-open", 1, true);
            try std.testing.expectError(error.Busy, resolveRaced(w, commit_it, "resolve-settled", &child, null));
            try std.testing.expectEqual(@as(usize, 1), holdCount(w));
            try child.finish();
            try std.testing.expectEqual(cwal.Conn.Outcome.prepared, try w.lookupOutcome(xidOf(13)));
            const want: cwal.Conn.Outcome = if (commit_it) .committed else .aborted;
            try std.testing.expectEqual(want, (try w.resolveOutcome(xidOf(13), commit_it)).outcome);
            try expectRows(w, want);
        }
    }
}

/// The same after the resolution saw a vote: another handle resolves and
/// forgets it, and the id is prepared again.
fn scenarioResolveReservedLate() anyerror!void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    var child = try LivePrepare.init(&set, "prep-before-rename");
    defer child.deinit();
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    const other = try cwal.Conn.open(set.slice(), writer);
    defer other.close();
    try prepareRows(w, xidOf(13));
    try std.testing.expectError(error.Busy, resolveRaced(w, true, "resolve-held", &child, other));
    try std.testing.expectEqual(@as(usize, 1), holdCount(w));
    try child.finish();
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, (try w.resolveOutcome(xidOf(13), true)).outcome);
    try expectRows(w, .committed);
}

/// A prepare that ends after the resolution found no hold: `Busy`, not a
/// success that resolved nothing.
fn scenarioResolvePrepared() anyerror!void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    const other = try cwal.Conn.open(set.slice(), writer);
    defer other.close();
    try std.testing.expectError(error.Busy, resolveRaced(w, true, "resolve-not-held", null, other));
    try expectStillHeld(w, xidOf(13));
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, (try w.resolveOutcome(xidOf(13), true)).outcome);
    try expectRows(w, .committed);
}

test "prepare: a resolution that meets a prepare of its id still running is Busy (4 cases)" {
    registerOnce();
    try scenarioResolveReserved();
}

test "prepare: a resolution whose vote was resolved, forgotten and prepared again meanwhile is Busy" {
    registerOnce();
    try scenarioResolveReservedLate();
}

test "prepare: a resolution never answers prepared" {
    registerOnce();
    try scenarioResolvePrepared();
}

test "prepare: a sidecar that cannot be read keeps its prepare, and the call can be retried (6 cases)" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    try scenarioUnreadable();
    try scenarioUnreadInstall();
}

test "prepare: a damaged or missing sidecar keeps its hold and is never unknown" {
    registerOnce();
    try scenarioDamaged();
    try scenarioLost();
}

test "prepare: a dead prepare whose sidecar cannot be read is not settled (4 cases)" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    try scenarioSettleUnread();
}

test "prepare: a prepare that fails at any directory step, or is killed taking its sidecar back, answers the same after a restart (16 cases)" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    try scenarioFailedPrepare();
    try failedPrepareKills();
}

test "prepare: a sidecar's removal is durable before its hold goes" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    try scenarioUnlinkUnsynced();
}

test "prepare: a prepare in a directory another process left unsynced survives a power loss (8 cases)" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    try scenarioDirUnsynced();
}

// -- Store identity (#407) ------------------------------------------------------

/// The store ids a managed test set reports, per slot (`Options.store_id`);
/// null: missing.
var test_store_ids: [2]?[32]u8 = .{ null, null };
fn testStoreId(conn: *cwal.Conn, s: usize, out: *[32]u8) cwal.Error!bool {
    _ = conn;
    out.* = test_store_ids[s] orelse return false;
    return true;
}
const managed: cwal.Options = .{ .mode = .cwal, .role = .writer, .busy_timeout_ms = 0, .store_id = testStoreId };
const store_a: [32]u8 = @splat(0x11);
const store_b: [32]u8 = @splat(0x22);
var test_incarnation_bump: u64 = 0;
fn bumpIncarnation(s: usize, incarnation: u64) u64 {
    _ = s;
    return incarnation + test_incarnation_bump;
}

/// Member m's recorded store identity in `xid`'s sidecar.
fn recordedStore(set: *const Set, xid: cwal.Xid, m: u32) ![16]u8 {
    var sc = try cwal.Conn.readSidecar(set.paths[0], &xid) orelse return error.TestUnexpectedResult;
    defer sc.deinit();
    for (sc.members[0..sc.nmembers]) |member| {
        if (member.slot == m) return member.store;
    }
    return error.TestUnexpectedResult;
}

/// A refused resolution applied nothing and kept the sidecar and the hold.
fn expectIdentityRefused(set: *const Set, w: *cwal.Conn, xid: cwal.Xid, commit_it: bool, mismatches: u64) !void {
    try std.testing.expectError(error.MemberChanged, w.resolveOutcome(xid, commit_it));
    try std.testing.expectEqual(mismatches, w.stats.identity_mismatches);
    try std.testing.expectEqual(@as(usize, 1), try set.sidecars());
    try std.testing.expectEqual(@as(usize, 1), holdCount(w));
    try std.testing.expectEqual(cwal.Conn.Outcome.prepared, try w.lookupOutcome(xid));
}

/// Slot 1 records the store identity of its id and incarnation, main the
/// zero sentinel. A commit over another store at slot 1 (a replacement,
/// or another store reusing the slot across a restart) or another
/// incarnation of it is refused, applying nothing; with the store back, a
/// retry commits.
fn scenarioStoreCommit() anyerror!void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    test_store_ids = .{ null, store_a };
    defer test_store_ids = .{ null, null };
    defer cwal.test_delay.incarnation_hook = null;
    {
        const w = try cwal.Conn.open(set.slice(), managed);
        defer w.close();
        try prepareRows(w, xidOf(20));
        try std.testing.expectEqualSlices(u8, &@as([16]u8, @splat(0)), &try recordedStore(&set, xidOf(20), 0));
        try std.testing.expectEqualSlices(u8, &cwal.storeIdentity(&store_a, 0), &try recordedStore(&set, xidOf(20), 1));
        // Replaced in place.
        test_store_ids[1] = store_b;
        try expectIdentityRefused(&set, w, xidOf(20), true, 1);
        try expectRows(w, .aborted);
        // Another incarnation of the same store.
        test_store_ids[1] = store_a;
        cwal.test_delay.incarnation_hook = bumpIncarnation;
        test_incarnation_bump = 1;
        try expectIdentityRefused(&set, w, xidOf(20), true, 2);
        cwal.test_delay.incarnation_hook = null;
        // A missing id.
        test_store_ids[1] = null;
        try expectIdentityRefused(&set, w, xidOf(20), true, 3);
        try expectRows(w, .aborted);
    }
    // A restart that finds another store at the slot, then the original.
    test_store_ids[1] = store_b;
    {
        const w = try cwal.Conn.open(set.slice(), managed);
        defer w.close();
        try expectIdentityRefused(&set, w, xidOf(20), true, 1);
    }
    test_store_ids[1] = store_a;
    const w = try cwal.Conn.open(set.slice(), managed);
    defer w.close();
    try std.testing.expectEqual(cwal.Conn.Resolution{ .outcome = .committed, .recorded = true }, try w.resolveOutcome(xidOf(20), true));
    try expectRows(w, .committed);
    try std.testing.expect(try integrityOk(w));
    try std.testing.expectEqual(@as(usize, 0), try set.sidecars());
}

/// An abort checks only the member it records on (the lowest it wrote):
/// a prepare of slot 1 alone is refused over another store there, while
/// one that also wrote main aborts.
fn scenarioStoreAbort() anyerror!void {
    var set: Set = undefined;
    try set.init(10);
    defer set.deinit();
    test_store_ids = .{ null, store_a };
    defer test_store_ids = .{ null, null };
    const w = try cwal.Conn.open(set.slice(), managed);
    defer w.close();
    try w.beginDeclared(0b10, 0b10);
    try w.exec("insert into m1.t(v) values (1)");
    try w.prepare(xidOf(21));
    test_store_ids[1] = store_b;
    try expectIdentityRefused(&set, w, xidOf(21), false, 1);
    test_store_ids[1] = store_a;
    try std.testing.expectEqual(cwal.Conn.Resolution{ .outcome = .aborted, .recorded = true }, try w.resolveOutcome(xidOf(21), false));
    try std.testing.expectEqual(@as(i64, 10), try count(w, "select count(*) from m1.t"));

    try prepareRows(w, xidOf(22));
    test_store_ids[1] = store_b;
    try std.testing.expectEqual(cwal.Conn.Resolution{ .outcome = .aborted, .recorded = true }, try w.resolveOutcome(xidOf(22), false));
    try std.testing.expectEqual(@as(u64, 1), w.stats.identity_mismatches);
    try std.testing.expectEqual(@as(usize, 0), try set.sidecars());
}

/// A prepare writing a managed store without a valid id is refused before
/// anything is held; one writing main alone needs none.
fn scenarioStoreMissing() anyerror!void {
    var set: Set = undefined;
    try set.init(10);
    defer set.deinit();
    test_store_ids = .{ null, null };
    const w = try cwal.Conn.open(set.slice(), managed);
    defer w.close();
    try w.beginDeclared(0b10, 0b10);
    try w.exec("insert into m1.t(v) values (1)");
    try std.testing.expectError(error.Misuse, w.prepare(xidOf(23)));
    if (c.sqlite3_get_autocommit(w.db) == 0) w.rollbackOpen();
    try std.testing.expectEqual(@as(usize, 0), holdCount(w));
    try std.testing.expectEqual(@as(usize, 0), try set.sidecars());
    try std.testing.expectEqual(@as(i64, 10), try count(w, "select count(*) from m1.t"));
    try w.beginDeclared(0b01, 0b01);
    try w.exec("insert into main.t(v) values (1)");
    try w.prepare(xidOf(24));
    try std.testing.expectEqual(cwal.Conn.Outcome.committed, (try w.resolveOutcome(xidOf(24), true)).outcome);
}

test "prepare: a resolution checks each member's store identity, refusing another store or incarnation" {
    registerOnce();
    try scenarioStoreCommit();
}

test "prepare: an abort checks the store identity of the member it records on" {
    registerOnce();
    try scenarioStoreAbort();
}

test "prepare: a managed store without a valid id cannot be prepared" {
    registerOnce();
    try scenarioStoreMissing();
}

test "prepare: ZPREP v1 store identity test vectors" {
    var ascending: [32]u8 = undefined;
    for (&ascending, 0..) |*b, i| b.* = @intCast(i);
    const vectors = [_]struct { id: [32]u8, incarnation: u64, hex: []const u8 }{
        .{ .id = @splat(0), .incarnation = 0, .hex = "59b3b2d497dfec4c14ac0cc7fceb39f1" },
        .{ .id = ascending, .incarnation = 1, .hex = "166a7f4bde1e8434e7bade42cc0c06ba" },
        .{ .id = @splat(0xff), .incarnation = 0x0123456789abcdef, .hex = "f3e97fb0cb20bde459617faa93cfcb45" },
    };
    for (vectors) |v| {
        const got = cwal.storeIdentity(&v.id, v.incarnation);
        var want: [16]u8 = undefined;
        _ = try std.fmt.hexToBytes(&want, v.hex);
        try std.testing.expectEqualSlices(u8, &want, &got);
    }
}

// -- Frames that a prepare leaves in the WAL (#555) -------------------------------

fn walPathOf(set: *const Set, m: usize, buf: []u8) ![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}-wal", .{set.paths[m]}, 0);
}

fn walSize(set: *const Set, m: usize) !i64 {
    var buf: [300]u8 = undefined;
    const fd = os.open(try walPathOf(set, m, &buf), .{}) catch |err| return if (err == error.NotFound) 0 else err;
    defer os.close(fd);
    return os.fileSize(fd) orelse error.Io;
}

/// Cut member m's WAL to `size` bytes, as something outside Zova could.
fn cutWal(set: *const Set, m: usize, size: u64) !void {
    var buf: [300]u8 = undefined;
    const fd = try os.open(try walPathOf(set, m, &buf), .{ .access = .read_write });
    defer os.close(fd);
    try os.truncate(fd, size);
}

/// Remove both members' -shm and the shared page, as a restart of the
/// machine does with files in memory: the next opener reads the WALs.
fn loseShm(set: *const Set) !void {
    var buf: [300]u8 = undefined;
    for (0..2) |m| os.unlink(try std.fmt.bufPrintSentinel(&buf, "{s}-shm", .{set.paths[m]}, 0)) catch {};
    os.unlink(try std.fmt.bufPrintSentinel(&buf, "{s}-cwal-snap", .{set.paths[0]}, 0)) catch {};
}

fn emptyWals(conn: *cwal.Conn) !void {
    for (0..2) |m| try std.testing.expect((try conn.checkpointMemberMode(m, c.SQLITE_CHECKPOINT_TRUNCATE)).ran);
}

/// A prepare does not cut its frames: no truncation and no sync for it, and
/// the file keeps them, after a restart of the WAL and without one.
fn scenarioKeepsFrames() anyerror!void {
    for ([_]bool{ true, false }) |restarted| for ([_]bool{ true, false }) |commit_it| {
        errdefer std.debug.print("keeps frames: restarted={} commit={}\n", .{ restarted, commit_it });
        var set: Set = undefined;
        try set.init(base_rows);
        defer set.deinit();
        const w = try cwal.Conn.open(set.slice(), writer);
        defer w.close();
        try emptyWals(w);
        if (!restarted) {
            try w.beginDeclared(0b11, 0b11);
            try w.exec("update main.t set v = randomblob(300) where k = 50");
            try w.exec("update m1.t set v = randomblob(300) where k = 50");
            try w.commit();
        }
        const before = [2]i64{ try walSize(&set, 0), try walSize(&set, 1) };
        failFrom("fence-truncate,fence-fsync", 0, false);
        defer failNone();
        const cut = w.stats.discarded_bytes;
        try prepareRows(w, xidOf(20));
        try std.testing.expectEqual(@as(u64, 0), cwal.fault.fail_seen);
        try std.testing.expectEqual(cut, w.stats.discarded_bytes);
        for (0..2) |m| try std.testing.expect(try walSize(&set, m) > before[m] + 10 * 4096);
        try expectRows(w, .aborted);
        const want: cwal.Conn.Outcome = if (commit_it) .committed else .aborted;
        try std.testing.expectEqual(want, (try w.resolveOutcome(xidOf(20), commit_it)).outcome);
        try expectRows(w, want);
        try std.testing.expect(try integrityOk(w));
    };
}

test "#555 a prepare leaves its frames in the WAL: no truncation, no sync, the right rows after it" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    try scenarioKeepsFrames();
}

/// A prepare with one frame more than the limit is cut, one at the limit is
/// not. The limit is `auto_truncate_factor` (4) times the size of an
/// automatic checkpoint, also for the first write after the set was opened,
/// when no wal-index header has the page size yet.
fn scenarioLargePrepare() anyerror!void {
    var frames: u32 = 0;
    for (0..5) |step| {
        const first = step > 2;
        errdefer std.debug.print("large prepare, step {d}\n", .{step});
        var set: Set = undefined;
        try set.init(base_rows);
        defer set.deinit();
        var options = writer;
        options.autocheckpoint = switch (step) {
            0 => 1000,
            1, 3 => std.math.divCeil(u32, frames, 4) catch unreachable,
            else => (frames - 1) / 4,
        };
        // The first open of a new set writes its marker tables.
        if (first) (try cwal.Conn.open(set.slice(), options)).close();
        const w = try cwal.Conn.open(set.slice(), options);
        defer w.close();
        if (!first) try emptyWals(w);
        if (first) try std.testing.expect(try walSize(&set, 1) <= 0);
        try prepareRows(w, xidOf(21));
        const sizes = [2]i64{ try walSize(&set, 0), try walSize(&set, 1) };
        switch (step) {
            0 => {
                const per = @divExact(sizes[1] - 32, 4096 + 24);
                try std.testing.expect(per > 12);
                frames = @intCast(per);
            },
            1, 3 => try std.testing.expectEqual(@as(i64, 32) + frames * (4096 + 24), sizes[1]),
            else => try std.testing.expectEqual(@as(i64, 32), sizes[1]),
        }
        try std.testing.expectEqual(cwal.Conn.Outcome.committed, (try w.resolveOutcome(xidOf(21), true)).outcome);
        try expectRows(w, .committed);
        // The frames go with the next checkpoint that empties the WAL.
        try emptyWals(w);
        try std.testing.expectEqual(@as(i64, 0), try walSize(&set, 1));
        try std.testing.expect(try integrityOk(w));
    }
}

test "#555 a prepare of more frames than an automatic checkpoint leaves is cut from the WAL" {
    registerOnce();
    try scenarioLargePrepare();
}

const LeftKill = struct { point: []const u8, restarted: bool, fail: ?ChildFail = null };

/// A child's body, as `resolveUntil`.
fn prepareLeftUntil(paths: []const []const u8, kill: LeftKill) !void {
    const w = try cwal.Conn.open(paths, writer);
    if (kill.restarted) try emptyWals(w);
    kill_point = kill.point;
    cwal.test_delay.point_hook = killAt;
    try prepareRows(w, xidOf(22));
    return error.PointNotReached;
}

/// A child's body: a second handle meets a dead prepare, and dies at `point`
/// of its recovery. After an earlier recovery that died there, it may have
/// nothing left to do at that point (`must`).
fn recoverUntil(paths: []const []const u8, point: []const u8, must: bool) !void {
    const w = try cwal.Conn.open(paths, writer);
    kill_point = point;
    cwal.test_delay.point_hook = killAt;
    _ = w.lookupOutcome(xidOf(22)) catch {};
    if (must) return error.PointNotReached;
    cwal.test_delay.exitAt("left-recovered");
}

/// What a prepare left that died, is settled by `w`: held if its sidecar was
/// durable, else gone.
fn settleLeft(set: *const Set, w: *cwal.Conn, durable: bool, commit_it: bool) !void {
    try std.testing.expectEqual(if (durable) cwal.Conn.Outcome.prepared else .unknown, try w.lookupOutcome(xidOf(22)));
    try expectRows(w, .aborted);
    try std.testing.expect(try integrityOk(w));
    var want: cwal.Conn.Outcome = .unknown;
    if (durable) want = if (commit_it) .committed else .aborted;
    if (durable or commit_it) try std.testing.expectEqual(want, (try w.resolveOutcome(xidOf(22), commit_it)).outcome);
    try expectRows(w, want);
    try w.beginDeclared(0b11, 0b11);
    try w.exec("insert into main.t(v) values (1)");
    try w.exec("insert into m1.t(v) values (1)");
    try w.commit();
    const more: i64 = if (want == .committed) added else 0;
    try std.testing.expectEqual([2]i64{ base_rows + more + 1, base_rows + more + 1 }, try rows(w));
    try std.testing.expect(try integrityOk(w));
    try std.testing.expectEqual(@as(usize, 0), try set.sidecars());
}

const left_points = prepare_points ++ [_][]const u8{ "fence-publish-m0", "fence-header-m0", "fence-published-m0", "fence-publish-m1", "fence-header-m1", "fence-published-m1" };

fn scenarioLeftKills() anyerror!void {
    for (left_points) |point| for ([_]bool{ true, false }) |online| for ([_]bool{ true, false }) |commit_it| {
        errdefer std.debug.print("left kill {s} online={} commit={}\n", .{ point, online, commit_it });
        var set: Set = undefined;
        try set.init(base_rows);
        defer set.deinit();
        const keeper: ?*cwal.Conn = if (online) try cwal.Conn.open(set.slice(), writer) else null;
        defer if (keeper) |k| k.close();
        var child = try cwal_child.spawn(prepareLeftUntil, .{ set.slice(), LeftKill{ .point = point, .restarted = true } }, .{});
        try child.finish();
        if (!online) try loseShm(&set);
        const w = keeper orelse try cwal.Conn.open(set.slice(), writer);
        defer if (keeper == null) w.close();
        try settleLeft(&set, w, !std.mem.eql(u8, point, "prep-before-rename"), commit_it);
    };
}

test "#555 a prepare after a restart of the WAL, killed at any step of its rollback: held or gone (44 cases)" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    try scenarioLeftKills();
}

const recovery_points = [_][]const u8{ "fence-begin", "fence-reserved", "fence-publish-m0", "fence-header-m0", "fence-published-m0", "fence-truncated-m0", "fence-member-m0", "fence-publish-m1", "fence-header-m1", "fence-published-m1", "fence-truncated-m1", "fence-member-m1" };

/// The recovery of a dead prepare cuts its frames, and can die at any point,
/// twice.
fn scenarioLeftRecovery() anyerror!void {
    for (recovery_points) |point| for ([_]bool{ true, false }) |durable| for ([_]bool{ false, true }) |twice| {
        errdefer std.debug.print("left recovery {s} durable={} twice={}\n", .{ point, durable, twice });
        var set: Set = undefined;
        try set.init(base_rows);
        defer set.deinit();
        const keeper = try cwal.Conn.open(set.slice(), writer);
        defer keeper.close();
        var child = try cwal_child.spawn(prepareLeftUntil, .{ set.slice(), LeftKill{ .point = if (durable) "prep-before-rollback" else "prep-before-rename", .restarted = true } }, .{});
        try child.finish();
        try std.testing.expect(try walSize(&set, 1) > 10 * 4096);
        for (0..if (twice) 2 else 1) |n| {
            var recoverer = try cwal_child.spawn(recoverUntil, .{ set.slice(), point, n == 0 }, .{});
            try recoverer.finish();
        }
        try std.testing.expectEqual(if (durable) cwal.Conn.Outcome.prepared else .unknown, try keeper.lookupOutcome(xidOf(22)));
        for (0..2) |m| try std.testing.expectEqual(@as(i64, 32), try walSize(&set, m));
        try settleLeft(&set, keeper, durable, true);
    };
}

test "#555 the recovery of a dead prepare cuts its frames, killed at any point, once or twice (48 cases)" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    try scenarioLeftRecovery();
}

/// How a child leaves the frames of an aborted prepare behind.
const Left = struct {
    /// Commits of one row after the abort.
    commits: u32 = 0,
    /// A second, shorter prepare, aborted too.
    again: bool = false,
    /// The prepare spills pages before its commit.
    spill: bool = false,
};

/// A child's body; it ends without closing, so its frames stay.
fn leaveFrames(paths: []const []const u8, left: Left) !void {
    const w = try cwal.Conn.open(paths, writer);
    try emptyWals(w);
    if (left.spill) try w.exec("pragma main.cache_size = 5; pragma m1.cache_size = 5; pragma cache_spill = 1");
    try prepareRows(w, xidOf(23));
    _ = try w.resolveOutcome(xidOf(23), false);
    if (left.again) {
        try prepareOne(w, xidOf(24));
        _ = try w.resolveOutcome(xidOf(24), false);
    }
    for (0..left.commits) |_| {
        try w.beginDeclared(0b11, 0b11);
        try w.exec("insert into main.t(v) values (1)");
        try w.exec("insert into m1.t(v) values (1)");
        try w.commit();
    }
    cwal.test_delay.exitAt("left-frames");
}

fn scenarioLeftOver() anyerror!void {
    const cases = [_]Left{ .{}, .{ .commits = 1 }, .{ .commits = 2 }, .{ .commits = 5 }, .{ .commits = 40 }, .{ .again = true }, .{ .again = true, .commits = 1 }, .{ .spill = true }, .{ .spill = true, .commits = 2 } };
    for (cases) |left| for ([_]bool{ true, false }) |shm| {
        errdefer std.debug.print("leftover {any} shm lost={}\n", .{ left, shm });
        var set: Set = undefined;
        try set.init(base_rows);
        defer set.deinit();
        var child = try cwal_child.spawn(leaveFrames, .{ set.slice(), left }, .{});
        try child.finish();
        if (left.commits < 5) try std.testing.expect(try walSize(&set, 1) > 10 * 4096);
        if (shm) try loseShm(&set);
        const w = try cwal.Conn.open(set.slice(), writer);
        defer w.close();
        const want: i64 = base_rows + left.commits;
        try std.testing.expectEqual([2]i64{ want, want }, try rows(w));
        try std.testing.expect(try integrityOk(w));
        try std.testing.expectEqual(cwal.Conn.Outcome.aborted, try w.lookupOutcome(xidOf(23)));
        try w.autocommit("insert into m1.t(v) values (1)");
        try std.testing.expect(try integrityOk(w));
    };
}

test "#555 what follows the frames of an aborted prepare: every commit and no row of the prepare (18 cases)" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    try scenarioLeftOver();
}

/// Two pages, so that the first frame is the same in a commit and a prepare.
const torn_change = "update m1.t set v = zeroblob(300) where k in (700, 1500)";
const torn_rows = "select count(*) from m1.t where v = zeroblob(300)";

/// A child's body: a commit whose first frame a power loss then loses.
fn commitTorn(paths: []const []const u8) !void {
    const w = try cwal.Conn.open(paths, writer);
    try emptyWals(w);
    try w.autocommit(torn_change);
    cwal.test_delay.exitAt("left-torn");
}

/// Wait until another process made the file at `path`.
fn awaitFile(path: [:0]const u8) !void {
    for (0..30_000) |_| {
        if (os.exists(path)) return;
        os.sleepUs(1000);
    }
    return error.NotReached;
}

/// A child's body: the same change as a prepare, which dies at its `at`th
/// write to a WAL. It opens the set first: only the handle that read the WAL
/// writes its next header with the same salts.
fn prepareTorn(paths: []const []const u8, opened: [:0]const u8, go: [:0]const u8, at: [:0]const u8) !void {
    const w = try cwal.Conn.open(paths, writer);
    try report(opened, "1");
    try awaitFile(go);
    try w.beginDeclared(0, 0b10);
    try w.exec(torn_change);
    cwal_child.setHooks(&.{ .{ "CWAL_CRASH_TAG", "write-wal" }, .{ "CWAL_CRASH_AT", at } });
    try w.prepare(xidOf(25));
    cwal.test_delay.exitAt("left-prepared");
}

/// The frames of a torn commit can follow those of a dead prepare that wrote
/// the same first pages, and make that commit whole again. The recovery then
/// refuses it as a commit from outside, and the next open after every handle
/// died takes it, as before #555. In every other case it is absent; it is
/// never there in part.
fn scenarioLeftTorn() anyerror!void {
    for (1..40) |at| {
        errdefer std.debug.print("left torn at write {d}\n", .{at});
        var set: Set = undefined;
        try set.init(base_rows);
        defer set.deinit();
        var first = try cwal_child.spawn(commitTorn, .{set.slice()}, .{});
        try first.finish();
        var buf: [300]u8 = undefined;
        const wal = try walPathOf(&set, 1, &buf);
        {
            const fd = try os.open(wal, .{ .access = .read_write });
            defer os.close(fd);
            const zeros: [24]u8 = @splat(0);
            try std.testing.expectEqual(@as(isize, 24), os.pwrite(fd, &zeros, zeros.len, 32));
        }
        try loseShm(&set);
        var whole = false;
        const left = blk: {
            var names: [2][300]u8 = undefined;
            const opened = try std.fmt.bufPrintSentinel(&names[0], ".zig-cache/tmp/{s}/opened", .{&set.tmp.sub_path}, 0);
            const go = try std.fmt.bufPrintSentinel(&names[1], ".zig-cache/tmp/{s}/go", .{&set.tmp.sub_path}, 0);
            var number: [8]u8 = undefined;
            var second = try cwal_child.spawn(prepareTorn, .{ set.slice(), opened, go, try std.fmt.bufPrintSentinel(&number, "{d}", .{at}, 0) }, .{});
            try awaitFile(opened);
            const keeper = try cwal.Conn.open(set.slice(), writer);
            defer keeper.close();
            try std.testing.expectEqual(@as(i64, 0), try count(keeper, torn_rows));
            // The open leaves the torn commit: two frames.
            try std.testing.expectEqual(@as(i64, 32 + 2 * 4120), try walSize(&set, 1));
            try report(go, "1");
            if (try cwal_child.outcome(&second) == .finished) {
                try std.testing.expect(at > 2);
                return;
            }
            try std.testing.expectEqual(cwal.Conn.Outcome.unknown, try keeper.lookupOutcome(xidOf(25)));
            // A write settles what the dead handle left on every member.
            if (keeper.autocommit("insert into main.t(v) values (1)")) |_| {} else |err| {
                try std.testing.expectEqual(error.ProtocolViolation, err);
                whole = true;
            }
            break :blk try std.Io.Dir.cwd().readFileAlloc(std.testing.io, wal, std.testing.allocator, .unlimited);
        };
        defer std.testing.allocator.free(left);
        // The last close removed the WAL. Every handle dies instead.
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = wal, .data = left });
        try loseShm(&set);
        const w = try cwal.Conn.open(set.slice(), writer);
        defer w.close();
        // Only while its first frame is there again and its last one still is.
        // The writes: the WAL's header, then each frame's page and header.
        try std.testing.expectEqual(at == 4 or at == 5, whole);
        try std.testing.expectEqual(@as(i64, if (whole) 2 else 0), try count(w, torn_rows));
        try std.testing.expect(try integrityOk(w));
    }
    return error.TooManyWrites;
}

test "#555 a dead prepare over a torn commit with the same first pages: that commit is refused whole or absent" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    try scenarioLeftTorn();
    // The same with the frames cut, as they were before #555.
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    cwal.fault.mutate = "prep-cut-kept";
    try scenarioLeftTorn();
}

/// A connection from outside the protocol that begins to read when a prepare's
/// frames are published, and ends that read a while later.
const OutsideReader = struct {
    var db: ?*c.sqlite3 = null;
    var stmt: ?*c.sqlite3_stmt = null;
    var seen: i64 = 0;
    var ended: std.atomic.Value(bool) = .init(false);
    var thread: ?std.Thread = null;

    fn atStep(name: []const u8) void {
        if (!std.mem.eql(u8, name, "prep-before-rollback") or thread != null) return;
        if (c.sqlite3_step(stmt) == c.SQLITE_ROW) seen = c.sqlite3_column_int64(stmt, 0);
        thread = std.Thread.spawn(.{}, end, .{}) catch null;
    }

    fn end() void {
        os.sleepUs(150_000);
        ended.store(true, .seq_cst);
        _ = c.sqlite3_reset(stmt);
    }
};

test "#555 a prepare waits for an outside reader of its frames, as before, and then leaves them" {
    registerOnce();
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    var options = writer;
    options.busy_timeout_ms = 10_000;
    const w = try cwal.Conn.open(set.slice(), options);
    defer w.close();
    try emptyWals(w);
    const O = OutsideReader;
    O.ended.store(false, .seq_cst);
    O.thread = null;
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open_v2(set.paths[1].ptr, &O.db, c.SQLITE_OPEN_READWRITE, null));
    defer _ = c.sqlite3_close(O.db);
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(O.db, "select count(*) from t", -1, &O.stmt, null));
    defer _ = c.sqlite3_finalize(O.stmt);
    {
        cwal.test_delay.point_hook = O.atStep;
        defer cwal.test_delay.point_hook = null;
        defer if (O.thread) |t| t.join();
        try prepareRows(w, xidOf(27));
        try std.testing.expect(O.ended.load(.seq_cst));
    }
    // It saw the undecided rows; its next read does not.
    try std.testing.expectEqual(@as(i64, base_rows + added), O.seen);
    try std.testing.expect(try walSize(&set, 1) > 10 * 4096);
    try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(O.stmt));
    try std.testing.expectEqual(@as(i64, base_rows), c.sqlite3_column_int64(O.stmt, 0));
    _ = c.sqlite3_reset(O.stmt);
    try std.testing.expectEqual(cwal.Conn.Outcome.aborted, (try w.resolveOutcome(xidOf(27), false)).outcome);
    try expectRows(w, .aborted);
    try std.testing.expect(try integrityOk(w));
}

/// Something outside Zova emptied a WAL beside a dead prepare: refused, and
/// nothing is changed.
fn scenarioLeftEmptied() anyerror!void {
    for ([_]u64{ 0, 16 }) |size| {
        errdefer std.debug.print("left emptied to {d}\n", .{size});
        var set: Set = undefined;
        try set.init(base_rows);
        defer set.deinit();
        const keeper = try cwal.Conn.open(set.slice(), writer);
        defer keeper.close();
        var child = try cwal_child.spawn(prepareLeftUntil, .{ set.slice(), LeftKill{ .point = "prep-before-rollback", .restarted = true } }, .{});
        try child.finish();
        try cutWal(&set, 1, size);
        try std.testing.expectError(error.ProtocolViolation, keeper.lookupOutcome(xidOf(22)));
        try std.testing.expectEqual(@as(i64, @intCast(size)), try walSize(&set, 1));
    }
}

test "#555 a WAL emptied or shortened from outside beside a dead prepare is refused" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    try scenarioLeftEmptied();
}

/// While every handle is dead, a plain connection commits over the frames of
/// an aborted prepare, as before #555: with its commit in the WAL the open
/// takes its row; once that is in the database file, the open refuses the
/// store (#466). Neither shows a row of the prepare.
///
/// A file's time can stand still for 15.6 ms on Windows, and a change of the
/// same size in that time goes unseen (`cwal.FileStamp`), so the commit comes
/// later than that. SQLite leaves out the checkpoint of its last close without
/// a word if something still holds a lock on the file; the commit is then in
/// the WAL and the open rightly takes it, so the test makes the checkpoint.
fn scenarioLeftPlain() anyerror!void {
    for ([_]bool{ true, false }) |checkpointed| {
        errdefer std.debug.print("plain over leftovers, checkpointed={}\n", .{checkpointed});
        var set: Set = undefined;
        try set.init(base_rows);
        defer set.deinit();
        var child = try cwal_child.spawn(leaveFrames, .{ set.slice(), Left{} }, .{});
        try child.finish();
        const left = [2]?cwal.FileStamp{ os.fileStamp(set.paths[0]), os.fileStamp(set.paths[1]) };
        os.sleepUs(50 * std.time.us_per_ms);
        {
            var db: ?*c.sqlite3 = null;
            defer _ = c.sqlite3_close(db);
            try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_open_v2(set.paths[1].ptr, &db, c.SQLITE_OPEN_READWRITE, null));
            if (!checkpointed) try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_db_config(db, c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null)));
            try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(db, "insert into t(v) values (1)", null, null, null));
            if (checkpointed) {
                _ = c.sqlite3_busy_timeout(db, 10_000);
                try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_wal_checkpoint_v2(db, null, c.SQLITE_CHECKPOINT_TRUNCATE, null, null));
            }
        }
        if (checkpointed) {
            // Main and the store: as the dead process left them, and now.
            const now = [2]?cwal.FileStamp{ os.fileStamp(set.paths[0]), os.fileStamp(set.paths[1]) };
            errdefer std.debug.print("left {any}\nnow {any}\nthe store's WAL: {any} bytes\n", .{ left, now, walSize(&set, 1) });
            // Not `expectError`, which panics as it prints a connection.
            if (cwal.Conn.open(set.slice(), writer)) |w| {
                std.debug.print("the open took the store with {any} rows\n", .{rows(w)});
                w.close();
                return error.TestExpectedError;
            } else |err| try std.testing.expectEqual(error.ProtocolViolation, err);
            // Taken, so that no later refusal on this thread names this file.
            const named = cwal.store_changed.take() orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(std.fs.path.basename(set.paths[1]), std.fs.path.basename(named));
            continue;
        }
        const w = try cwal.Conn.open(set.slice(), writer);
        defer w.close();
        try std.testing.expectEqual([2]i64{ base_rows, base_rows + 1 }, try rows(w));
        try std.testing.expect(try integrityOk(w));
    }
}

test "#555 a plain connection commits over the frames of an aborted prepare: the open answers as before, and never with a row of the prepare" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    try scenarioLeftPlain();
    // The same answers with the frames cut, as they were before #555.
    cwal.fault.mutate = "prep-cut-kept";
    try scenarioLeftPlain();
}

// Readers that start at a step of a prepare, one after the other.
var left_readers: []const *cwal.Conn = &.{};
var left_reader: usize = 0;
var left_reader_wrong = false;

fn readAtStep(name: []const u8) void {
    if (!std.mem.startsWith(u8, name, "prep-") and !std.mem.startsWith(u8, name, "fence-") and !std.mem.startsWith(u8, name, "sync-m")) return;
    if (left_reader == left_readers.len) return;
    const r = left_readers[left_reader];
    // Its own read runs the hook too.
    cwal.test_delay.point_hook = null;
    defer cwal.test_delay.point_hook = readAtStep;
    r.beginRead(0) catch return;
    left_reader += 1;
    const seen = rows(r) catch return;
    if (seen[1] != base_rows + 4) left_reader_wrong = true;
}

fn scenarioLeftReaders(marks: bool) !void {
    var set: Set = undefined;
    try set.init(base_rows);
    defer set.deinit();
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    var options = writer;
    options.role = .reader;
    var old: [4]*cwal.Conn = undefined;
    var opened: usize = 0;
    defer for (old[0..opened]) |r| r.close();
    try emptyWals(w);
    for (&old) |*r| {
        try w.autocommit("insert into m1.t(v) values (1)");
        r.* = try cwal.Conn.open(set.slice(), options);
        opened += 1;
        // With `marks`, each holds a read mark of its own.
        if (marks) try r.*.beginRead(0);
        if (marks) _ = try count(r.*, "select count(*) from m1.t");
    }
    if (!marks) try emptyWals(w);
    var new: [12]*cwal.Conn = undefined;
    var started: usize = 0;
    defer for (new[0..started]) |r| r.close();
    for (&new) |*r| {
        r.* = try cwal.Conn.open(set.slice(), options);
        started += 1;
    }
    left_readers = &new;
    left_reader = 0;
    left_reader_wrong = false;
    cwal.test_delay.point_hook = readAtStep;
    {
        defer cwal.test_delay.point_hook = null;
        try prepareRows(w, xidOf(26));
    }
    try std.testing.expect(!left_reader_wrong);
    try std.testing.expect(left_reader >= 6);
    // The next writes overwrite the frames, under the readers.
    try std.testing.expectEqual(cwal.Conn.Outcome.aborted, (try w.resolveOutcome(xidOf(26), false)).outcome);
    for (0..30) |_| try w.autocommit("update m1.t set v = randomblob(301) where k % 20 = 0");
    for (new[0..left_reader]) |r| {
        try std.testing.expectEqual(@as(i64, base_rows + 4), try count(r, "select count(*) from m1.t"));
        try std.testing.expectEqual(@as(i64, 0), try count(r, "select count(*) from m1.t where length(v) = 301"));
        r.rollbackOpen();
    }
    if (marks) for (old, 1..) |r, n| {
        try std.testing.expectEqual(@as(i64, @intCast(base_rows + n)), try count(r, "select count(*) from m1.t"));
        r.rollbackOpen();
    };
    try std.testing.expect(try integrityOk(w));
}

test "#555 readers that start at each step of a prepare never see its rows, also once its frames are overwritten" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    for ([_]bool{ false, true }) |marks| {
        errdefer std.debug.print("readers, marks taken={}\n", .{marks});
        try scenarioLeftReaders(marks);
    }
}

// A power loss at each write, sync and truncation of a prepare, its
// resolution and one shorter commit, with a restarted WAL.

/// The steps a child finished, in a file that the power loss keeps.
fn report(path: []const u8, done: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = done });
}

fn powerLossBody(paths: []const []const u8, progress: []const u8, commit_it: bool, at: [:0]const u8) !void {
    const w = try cwal.Conn.open(paths, writer);
    try emptyWals(w);
    cwal_child.setHooks(&.{ .{ "CWAL_POWERLOSS", "1" }, .{ "CWAL_CRASH_AT", at } });
    try prepareRows(w, xidOf(27));
    try report(progress, "p");
    _ = try w.resolveOutcome(xidOf(27), commit_it);
    try report(progress, "r");
    try w.autocommit("insert into m1.t(v) values (1)");
    try report(progress, "c");
    cwal.fault.crash();
}

/// Whether the child finished before event `at`.
fn powerLossAt(at: usize, commit_it: bool) !bool {
    var set: Set = undefined;
    try set.init(300);
    defer set.deinit();
    var buf: [300]u8 = undefined;
    const progress = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/progress", .{&set.tmp.sub_path});
    try report(progress, "0");
    var number: [8]u8 = undefined;
    var child = try cwal_child.spawn(powerLossBody, .{ set.slice(), progress, commit_it, try std.fmt.bufPrintSentinel(&number, "{d}", .{at}, 0) }, .{});
    try std.testing.expectEqual(.killed, try cwal_child.outcome(&child));
    const done = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, progress, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(done);
    try loseShm(&set);
    const w = try cwal.Conn.open(set.slice(), writer);
    defer w.close();
    try std.testing.expect(try integrityOk(w));
    const got = try w.lookupOutcome(xidOf(27));
    const resolved: cwal.Conn.Outcome = if (commit_it) .committed else .aborted;
    switch (done[0]) {
        '0' => try std.testing.expect(got == .unknown or got == .prepared),
        'p' => try std.testing.expect(got == .prepared or got == resolved),
        else => try std.testing.expectEqual(resolved, got),
    }
    const seen = try rows(w);
    const more: i64 = if (got == .committed) added else 0;
    try std.testing.expectEqual(300 + more, seen[0]);
    // The last commit is there if it was reported, and can be before.
    const last = seen[1] - 300 - more;
    try std.testing.expect(last == 1 or (last == 0 and done[0] != 'c'));
    try std.testing.expect(last == 0 or done[0] == 'r' or done[0] == 'c');
    if (got == .prepared) {
        try std.testing.expectEqual(resolved, (try w.resolveOutcome(xidOf(27), commit_it)).outcome);
        try std.testing.expectEqual(300 + @as(i64, if (commit_it) added else 0), (try rows(w))[0]);
        try std.testing.expect(try integrityOk(w));
    }
    return done[0] == 'c';
}

fn scenarioLeftPowerLoss(commit_it: bool) !void {
    for (1..3000) |at| {
        errdefer std.debug.print("power loss at event {d}, commit={}\n", .{ at, commit_it });
        if (try powerLossAt(at, commit_it)) return std.testing.expect(at > 20);
    }
    return error.TooManyEvents;
}

test "#555 a power loss at each event of a prepare after a restart of the WAL, its commit and the next write" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    try scenarioLeftPowerLoss(true);
}

test "#555 a power loss at each event of a prepare after a restart of the WAL, its abort and the next write" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    try scenarioLeftPowerLoss(false);
}

// -- Mutations ----------------------------------------------------------------

/// Each mutation breaks one rule; a scenario that checks the rule must fail.
const mutations = [_]struct { name: []const u8, scenario: *const fn () anyerror!void }{
    .{ .name = "prep-valid-commit-frame", .scenario = prepareKills },
    .{ .name = "prep-unwritten-free", .scenario = scenarioUnwritten },
    .{ .name = "prep-no-flag", .scenario = prepareKills },
    .{ .name = "prep-no-rollback", .scenario = scenarioCommit },
    .{ .name = "prep-no-ctr", .scenario = scenarioReopen },
    .{ .name = "prep-no-hold", .scenario = scenarioCommit },
    .{ .name = "prep-no-outcome", .scenario = scenarioCommit },
    .{ .name = "prep-always-apply", .scenario = killMatrix },
    .{ .name = "prep-no-abort-guard", .scenario = killMatrix },
    .{ .name = "prep-no-duplicate-check", .scenario = scenarioDuplicates },
    .{ .name = "outcome-raw-read", .scenario = scenarioWindowLookup },
    .{ .name = "outcome-holds-late", .scenario = scenarioLookupRace },
    .{ .name = "outcome-reserved-prepared", .scenario = scenarioLookupLive },
    .{ .name = "outcome-reserved-prepared", .scenario = prepareKills },
    .{ .name = "prep-settle-no-sync", .scenario = scenarioSettleSync },
    .{ .name = "prep-settle-no-sync", .scenario = failedPrepareKills },
    .{ .name = "prep-settle-no-sync", .scenario = scenarioUnlinkUnsynced },
    .{ .name = "prep-unreadable-absent", .scenario = scenarioUnreadable },
    .{ .name = "prep-unreadable-absent", .scenario = scenarioDamaged },
    .{ .name = "prep-unreadable-absent", .scenario = scenarioSettleUnread },
    .{ .name = "prep-install-unread-here", .scenario = scenarioUnreadInstall },
    .{ .name = "prep-lost-released", .scenario = scenarioLost },
    .{ .name = "prep-resolve-reserved", .scenario = scenarioResolveReserved },
    .{ .name = "prep-resolve-reserved-late", .scenario = scenarioResolveReservedLate },
    .{ .name = "prep-resolve-prepared", .scenario = scenarioResolvePrepared },
    .{ .name = "prep-settle-unread-drops", .scenario = scenarioSettleUnread },
    .{ .name = "prep-unlink-unchecked", .scenario = scenarioFailedPrepare },
    .{ .name = "prep-unlink-late", .scenario = failedPrepareKills },
    .{ .name = "prep-dir-unsynced", .scenario = scenarioDirUnsynced },
    .{ .name = "outcome-unprotected", .scenario = scenarioCommit },
    .{ .name = "prep-no-base-check", .scenario = scenarioBaseChangedInPlace },
    .{ .name = "prep-no-base-check", .scenario = scenarioBaseChangedGrown },
    .{ .name = "prep-remove-held-ok", .scenario = scenarioRemoveHeld },
    .{ .name = "prep-no-install-check", .scenario = scenarioCopied },
    .{ .name = "prep-install-no-btime", .scenario = scenarioBirthTime },
    .{ .name = "prep-no-sweep", .scenario = sweepCases },
    .{ .name = "prep-write-no-release", .scenario = scenarioSoloCommitted },
    .{ .name = "prep-write-no-release", .scenario = scenarioSoloAborted },
    .{ .name = "prep-release-undecided", .scenario = scenarioCommit },
    .{ .name = "solo-cut-unsettled", .scenario = scenarioSoloCommitted },
    .{ .name = "solo-cut-unsettled", .scenario = scenarioSoloAborted },
    // Either one settles a one-member resolution whose resolver died.
    .{ .name = "solo-cut-unsettled,prep-dead-decision-kept", .scenario = scenarioSoloSwept },
    .{ .name = "solo-cut-unsettled,prep-dead-decision-kept", .scenario = scenarioDeadDecision },
    .{ .name = "solo-cut-unsettled", .scenario = scenarioSoloForgotten },
    .{ .name = "prep-no-flag", .scenario = scenarioSoloPrepare },
    .{ .name = "prep-no-store-check", .scenario = scenarioStoreCommit },
    .{ .name = "prep-no-store-check", .scenario = scenarioStoreAbort },
    .{ .name = "prep-cut-kept", .scenario = scenarioKeepsFrames },
    .{ .name = "prep-large-uncut", .scenario = scenarioLargePrepare },
    .{ .name = "fence-prep-uncut", .scenario = scenarioLeftRecovery },
    .{ .name = "emptied-wal-trusted", .scenario = scenarioLeftEmptied },
    .{ .name = "prep-valid-commit-frame", .scenario = scenarioLeftKills },
};

test "prepare: every prepared-transaction mutation is caught" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    const saved = cwal.fault.mutate;
    defer cwal.fault.mutate = saved;
    for (mutations) |m| {
        cwal.fault.mutate = m.name;
        if (m.scenario()) |_| {
            std.debug.print("mutation {s} was not caught\n", .{m.name});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}
