//! Online index build (#412, I1).
//!
//! Every shape is built online under a random write workload between
//! batches. `integrity_check` runs after every batch and every write burst:
//! it checks the partial index against every row, with its predicate, so it
//! checks each intermediate coverage. At the end the index b-tree, read in
//! its own order through an imposter, must equal the same index built
//! offline (`CREATE INDEX`) on a copy of the table, and so must its stored
//! statement.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const tracking = @import("change_tracking.zig");
const online = @import("online_index.zig");
const zova = @import("zova.zig");

const c = sqlite.c;
const testing = std.testing;
const Tracker = tracking.Tracker;

/// Table shapes: the key the workload names rows by.
pub const Shape = enum {
    /// `id INTEGER PRIMARY KEY`.
    ipk,
    /// A rowid table without a declared key.
    rowid,
    /// WITHOUT ROWID, `PRIMARY KEY(k1 NOCASE, k2 DESC)`.
    without_rowid,
    /// `id INTEGER PRIMARY KEY` with untyped and mixed-type columns.
    mixed,
};

pub const Spec = struct {
    name: []const u8,
    shape: Shape,
    /// The CREATE INDEX column list and predicate.
    cols: []const u8,
    where: ?[]const u8 = null,
    unique: bool = false,
};

pub const specs = [_]Spec{
    .{ .name = "composite", .shape = .ipk, .cols = "b COLLATE NOCASE DESC, a, c DESC" },
    .{ .name = "expression", .shape = .ipk, .cols = "lower(b), a % 7 DESC, substr(b, 1, 2) COLLATE NOCASE" },
    .{ .name = "partial", .shape = .ipk, .cols = "a, b", .where = "c > 0.5" },
    .{ .name = "rowid", .shape = .rowid, .cols = "c DESC, a" },
    .{ .name = "without-rowid", .shape = .without_rowid, .cols = "a DESC, b COLLATE NOCASE" },
    .{ .name = "without-rowid-key", .shape = .without_rowid, .cols = "k2, a" },
    .{ .name = "partial-desc-expr", .shape = .without_rowid, .cols = "upper(b) DESC, c", .where = "a IS NOT NULL AND a % 3 <> 0" },
    .{ .name = "mixed", .shape = .mixed, .cols = "a DESC, b, c COLLATE RTRIM" },
    .{ .name = "single-desc", .shape = .ipk, .cols = "c DESC" },
};

pub fn ddl(shape: Shape) [:0]const u8 {
    return switch (shape) {
        .ipk => "CREATE TABLE t(id INTEGER PRIMARY KEY, a INT, b TEXT, c REAL)",
        .rowid => "CREATE TABLE t(a INT, b TEXT, c REAL)",
        .without_rowid => "CREATE TABLE t(k1 TEXT COLLATE NOCASE, k2 INT, a INT, b TEXT, c REAL, PRIMARY KEY(k1, k2 DESC)) WITHOUT ROWID",
        .mixed => "CREATE TABLE t(id INTEGER PRIMARY KEY, a, b NUMERIC, c TEXT)",
    };
}

/// Copy `main.t` into `o.t`, keeping rowids.
fn copySql(shape: Shape) [:0]const u8 {
    return switch (shape) {
        .ipk, .mixed, .without_rowid => "INSERT INTO o.t SELECT * FROM main.t",
        .rowid => "INSERT INTO o.t(rowid, a, b, c) SELECT rowid, a, b, c FROM main.t",
    };
}

pub const Conn = struct {
    db: *sqlite.Database,
    tracker: *Tracker,

    fn memory() !Conn {
        const db = try testing.allocator.create(sqlite.Database);
        errdefer testing.allocator.destroy(db);
        db.* = try sqlite.Database.open(":memory:");
        errdefer db.deinit();
        const tracker = try Tracker.attach(testing.allocator, db, .own);
        return .{ .db = db, .tracker = tracker };
    }

    pub fn file(path: [:0]const u8) !Conn {
        const db = try testing.allocator.create(sqlite.Database);
        errdefer testing.allocator.destroy(db);
        db.* = try sqlite.Database.open(path);
        errdefer db.deinit();
        try db.exec("pragma journal_mode = wal");
        const tracker = try Tracker.attach(testing.allocator, db, .own);
        return .{ .db = db, .tracker = tracker };
    }

    pub fn deinit(m: *Conn) void {
        m.tracker.deinit();
        m.db.deinit();
        testing.allocator.destroy(m.db);
    }

    pub fn execf(m: *Conn, comptime fmt: []const u8, args: anytype) !void {
        var buf: [4096]u8 = undefined;
        try m.db.exec(try std.fmt.bufPrintSentinel(&buf, fmt, args, 0));
    }

    pub fn int(m: *Conn, comptime fmt: []const u8, args: anytype) !i64 {
        var buf: [4096]u8 = undefined;
        var stmt = try m.db.prepare(try std.fmt.bufPrintSentinel(&buf, fmt, args, 0));
        defer stmt.deinit();
        if (try stmt.step() != .row) return error.NoRow;
        return stmt.columnInt64(0);
    }
};

/// Set while a test expects checks to fail: no diagnostics then.
pub var expecting_failure = false;

pub fn integrityOk(db: *sqlite.Database) !bool {
    var stmt = try db.prepare("pragma integrity_check");
    defer stmt.deinit();
    if (try stmt.step() != .row) return false;
    const ok = std.mem.eql(u8, stmt.columnText(0), "ok");
    if (!ok and !expecting_failure) std.debug.print("integrity_check: {s}\n", .{stmt.columnText(0)});
    return ok;
}

/// The index b-tree of `schema.index` in its own order: entry count and
/// every entry (type, quoted value and bytes of each column).
pub fn dumpIndex(allocator: std.mem.Allocator, db: *sqlite.Database, schema: [:0]const u8, index: []const u8) !struct { count: i64, text: []u8 } {
    var create: std.Io.Writer.Allocating = .init(allocator);
    defer create.deinit();
    var select: std.Io.Writer.Allocating = .init(allocator);
    defer select.deinit();
    var root: c_int = 0;
    {
        var buf: [256]u8 = undefined;
        var stmt = try db.prepare(try std.fmt.bufPrintSentinel(&buf, "select rootpage from {s}.sqlite_schema where type = 'index' and name = ?1", .{schema}, 0));
        defer stmt.deinit();
        try stmt.bindText(1, index);
        if (try stmt.step() != .row) return error.NoIndex;
        root = @intCast(stmt.columnInt64(0));
    }
    {
        var stmt = try db.prepare("select coll, \"desc\" from pragma_index_xinfo(?1, ?2) order by seqno");
        defer stmt.deinit();
        try stmt.bindText(1, index);
        try stmt.bindText(2, schema);
        try create.writer.writeAll("CREATE TABLE _zova_chk(");
        var keys: std.Io.Writer.Allocating = .init(allocator);
        defer keys.deinit();
        try select.writer.print("select count(*), coalesce(group_concat(", .{});
        var i: usize = 0;
        while (try stmt.step() == .row) : (i += 1) {
            try create.writer.print("e{d} COLLATE \"{s}\", ", .{ i, stmt.columnText(0) });
            try keys.writer.print("{s}e{d}{s}", .{ if (i == 0) "" else ", ", i, if (stmt.columnInt64(1) != 0) " DESC" else "" });
            try select.writer.print("{s}typeof(e{d}) || ':' || quote(e{d}) || ':' || hex(e{d})", .{ if (i == 0) "" else " || ',' || ", i, i, i });
        }
        try create.writer.print("PRIMARY KEY({s})) WITHOUT ROWID", .{keys.written()});
        try select.writer.print(", '|'), '') from (select * from {s}._zova_chk)", .{schema});
    }
    const create_sql = try create.toOwnedSliceSentinel(0);
    defer allocator.free(create_sql);
    const select_sql = try select.toOwnedSliceSentinel(0);
    defer allocator.free(select_sql);

    try db.begin();
    defer db.commit() catch {};
    defer _ = c.sqlite3_test_control(c.SQLITE_TESTCTRL_IMPOSTER, db.handle, "main", @as(c_int, 0), @as(c_int, 1));
    _ = c.sqlite3_test_control(c.SQLITE_TESTCTRL_IMPOSTER, db.handle, schema.ptr, @as(c_int, 1), root);
    const rc = c.sqlite3_exec(db.handle, create_sql.ptr, null, null, null);
    _ = c.sqlite3_test_control(c.SQLITE_TESTCTRL_IMPOSTER, db.handle, schema.ptr, @as(c_int, 0), @as(c_int, 0));
    if (rc != c.SQLITE_OK) return error.Imposter;
    var stmt = try db.prepare(select_sql);
    defer stmt.deinit();
    if (try stmt.step() != .row) return error.NoRow;
    return .{ .count = stmt.columnInt64(0), .text = try allocator.dupe(u8, stmt.columnText(1)) };
}

fn indexSql(allocator: std.mem.Allocator, db: *sqlite.Database, schema: []const u8, index: []const u8) ![]u8 {
    var buf: [256]u8 = undefined;
    var stmt = try db.prepare(try std.fmt.bufPrintSentinel(&buf, "select sql from {s}.sqlite_schema where type = 'index' and name = ?1", .{schema}, 0));
    defer stmt.deinit();
    try stmt.bindText(1, index);
    if (try stmt.step() != .row) return error.NoIndex;
    return allocator.dupe(u8, stmt.columnText(0));
}

/// The finished index equals the same index built offline on a copy of
/// the table: entries, order and stored statement.
fn equalsOffline(m: *Conn, spec: Spec) !bool {
    const a = testing.allocator;
    try m.db.exec("attach ':memory:' as o");
    defer m.db.exec("detach o") catch {};
    try m.execf("CREATE TABLE o.{s}", .{ddl(spec.shape)["CREATE TABLE ".len..]});
    try m.db.exec(copySql(spec.shape));
    try m.execf("CREATE {s}INDEX o.ix ON t({s}){s}{s}", .{ if (spec.unique) "UNIQUE " else "", spec.cols, if (spec.where != null) " WHERE " else "", spec.where orelse "" });

    const online_dump = try dumpIndex(a, m.db, "main", "ix");
    defer a.free(online_dump.text);
    const offline_dump = try dumpIndex(a, m.db, "o", "ix");
    defer a.free(offline_dump.text);
    const online_sql = try indexSql(a, m.db, "main", "ix");
    defer a.free(online_sql);
    const offline_sql = try indexSql(a, m.db, "o", "ix");
    defer a.free(offline_sql);
    const rows = try m.int("select count(*) from main.t", .{});
    const ok = online_dump.count == offline_dump.count and std.mem.eql(u8, online_dump.text, offline_dump.text) and std.mem.eql(u8, online_sql, offline_sql);
    if (!ok and !expecting_failure) {
        std.debug.print("{s}: online {d} entries, offline {d}, rows {d}\n  online sql:  {s}\n  offline sql: {s}\n", .{ spec.name, online_dump.count, offline_dump.count, rows, online_sql, offline_sql });
        const at = std.mem.indexOfDiff(u8, online_dump.text, offline_dump.text) orelse 0;
        const from = at -| 120;
        std.debug.print("  online:  ...{s}\n  offline: ...{s}\n", .{ online_dump.text[from..@min(online_dump.text.len, at + 120)], offline_dump.text[from..@min(offline_dump.text.len, at + 120)] });
    }
    return ok;
}

// ------------------------------------------------------------ workload

pub const Workload = struct {
    rng: std.Random.DefaultPrng,
    shape: Shape,
    rows: u32,

    fn r(w: *Workload, n: u32) u32 {
        return w.rng.random().uintLessThan(u32, n);
    }

    fn valA(w: *Workload, out: *std.Io.Writer) !void {
        if (w.r(20) == 0) return out.writeAll("NULL");
        if (w.shape == .mixed) return switch (w.r(6)) {
            0 => out.print("{d}", .{w.r(100)}),
            1 => out.print("{d}.5", .{w.r(50)}),
            2 => out.print("'t{d}'", .{w.r(30)}),
            3 => out.print("x'{x:0>4}'", .{w.r(4096)}),
            4 => out.print("('n' || char(0) || '{d}')", .{w.r(5)}),
            else => out.print("'{d}'", .{w.r(40)}),
        };
        return out.print("{d}", .{w.r(100)});
    }

    fn valB(w: *Workload, out: *std.Io.Writer) !void {
        if (w.r(20) == 0) return out.writeAll("NULL");
        const x: u8 = @intCast((if (w.r(2) == 0) @as(u32, 'a') else 'A') + w.r(4));
        const y: u8 = @intCast((if (w.r(2) == 0) @as(u32, 'a') else 'A') + w.r(4));
        if (w.shape == .mixed and w.r(3) == 0) return out.print("{d}", .{w.r(30)});
        return out.print("'{c}{c}'", .{ x, y });
    }

    fn valC(w: *Workload, out: *std.Io.Writer) !void {
        if (w.r(20) == 0) return out.writeAll("NULL");
        if (w.shape == .mixed) return switch (w.r(3)) {
            0 => out.print("'c{d} '", .{w.r(20)}),
            1 => out.print("'c{d}'", .{w.r(20)}),
            else => out.print("{d}", .{w.r(20)}),
        };
        if (w.r(4) == 0) return out.print("{d}.0", .{w.r(3)});
        return out.print("0.{d:0>3}", .{w.r(1000)});
    }

    fn key(w: *Workload, out: *std.Io.Writer) !void {
        switch (w.shape) {
            .without_rowid => try out.print("k1 = '{c}{d}' AND k2 = {d}", .{ @as(u8, if (w.r(2) == 0) 'k' else 'K'), w.r(50), w.r(2 * w.rows / 50 + 1) }),
            .rowid => try out.print("rowid = {d}", .{1 + w.r(2 * w.rows)}),
            .ipk, .mixed => try out.print("id = {d}", .{1 + w.r(2 * w.rows)}),
        }
    }

    fn insert(w: *Workload, out: *std.Io.Writer, conflict: []const u8) !void {
        switch (w.shape) {
            .without_rowid => try out.print("INSERT {s} INTO t(k1, k2, a, b, c) VALUES('{c}{d}', {d}, ", .{ conflict, @as(u8, if (w.r(2) == 0) 'k' else 'K'), w.r(50), w.r(2 * w.rows / 50 + 1) }),
            .rowid => try out.print("INSERT {s} INTO t(rowid, a, b, c) VALUES({d}, ", .{ conflict, 1 + w.r(2 * w.rows) }),
            .ipk, .mixed => try out.print("INSERT {s} INTO t(id, a, b, c) VALUES({d}, ", .{ conflict, 1 + w.r(2 * w.rows) }),
        }
        try w.valA(out);
        try out.writeAll(", ");
        try w.valB(out);
        try out.writeAll(", ");
        try w.valC(out);
        try out.writeAll(")");
    }

    /// One random write statement.
    fn write(w: *Workload, out: *std.Io.Writer) !void {
        switch (w.r(8)) {
            0, 1 => try w.insert(out, if (w.r(2) == 0) "OR IGNORE" else "OR REPLACE"),
            2 => {
                try out.writeAll("UPDATE t SET a = ");
                try w.valA(out);
                try out.writeAll(", b = ");
                try w.valB(out);
                try out.writeAll(" WHERE ");
                try w.key(out);
            },
            3 => {
                try out.writeAll("UPDATE t SET c = ");
                try w.valC(out);
                try out.writeAll(" WHERE ");
                try w.key(out);
            },
            4 => {
                try out.writeAll("DELETE FROM t WHERE ");
                try w.key(out);
            },
            // The row's key moves.
            5 => switch (w.shape) {
                .without_rowid => {
                    try out.print("UPDATE OR IGNORE t SET k2 = {d} WHERE ", .{w.r(2 * w.rows / 50 + 1)});
                    try w.key(out);
                },
                .rowid => {
                    try out.print("UPDATE OR IGNORE t SET rowid = {d} WHERE ", .{1 + w.r(2 * w.rows)});
                    try w.key(out);
                },
                .ipk, .mixed => {
                    try out.print("UPDATE OR IGNORE t SET id = {d} WHERE ", .{1 + w.r(2 * w.rows)});
                    try w.key(out);
                },
            },
            6 => switch (w.shape) {
                .without_rowid => try out.print("UPDATE t SET a = coalesce(a, 0) + 1 WHERE k2 BETWEEN {d} AND {d}", .{ w.r(40), w.r(40) + 2 }),
                .rowid => try out.print("UPDATE t SET b = upper(b) WHERE rowid BETWEEN {d} AND {d}", .{ w.r(2 * w.rows), w.r(2 * w.rows) + 10 }),
                .ipk, .mixed => try out.print("UPDATE t SET b = lower(b), c = NULL WHERE id BETWEEN {d} AND {d}", .{ w.r(2 * w.rows), w.r(2 * w.rows) + 10 }),
            },
            else => switch (w.shape) {
                .without_rowid => try out.print("DELETE FROM t WHERE k2 = {d}", .{w.r(2 * w.rows / 50 + 1)}),
                .rowid => try out.print("DELETE FROM t WHERE rowid BETWEEN {d} AND {d}", .{ w.r(2 * w.rows), w.r(2 * w.rows) + 5 }),
                .ipk, .mixed => try out.print("DELETE FROM t WHERE id BETWEEN {d} AND {d}", .{ w.r(2 * w.rows), w.r(2 * w.rows) + 5 }),
            },
        }
    }

    pub fn burst(w: *Workload, m: *Conn, count: u32) !void {
        var buf: [1024]u8 = undefined;
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            // Some writes in a multi-statement transaction, some rolled back.
            const txn = w.r(10);
            if (txn == 0) try m.db.exec("begin");
            const in_txn = txn == 0;
            var j: u32 = 0;
            while (j < (if (in_txn) @as(u32, 4) else 1)) : (j += 1) {
                var out: std.Io.Writer = .fixed(&buf);
                try w.write(&out);
                try out.writeByte(0);
                const sql = out.buffered();
                try m.db.exec(sql[0 .. sql.len - 1 :0]);
            }
            if (in_txn) try m.db.exec(if (w.r(3) == 0) "rollback" else "commit");
        }
    }

    pub fn fill(w: *Workload, m: *Conn) !void {
        try m.db.exec("begin");
        var buf: [1024]u8 = undefined;
        var i: u32 = 0;
        while (i < w.rows) : (i += 1) {
            var out: std.Io.Writer = .fixed(&buf);
            try w.insert(&out, "OR IGNORE");
            try out.writeByte(0);
            const sql = out.buffered();
            try m.db.exec(sql[0 .. sql.len - 1 :0]);
        }
        try m.db.exec("commit");
    }
};

const Scenario = struct {
    rows: u32 = 600,
    batch: u32 = 37,
    writes: u32 = 12,
    seed: u64 = 1,
    /// Track the table before the build (the build then adds a consumer
    /// only).
    pretracked: bool = false,
    mutation: online.Mutation = .none,
    /// Resume the build (`Build.resumeBuild`) right after its start and
    /// after every this many steps, with writes while it is not running.
    /// 0: never.
    resume_every: u32 = 0,
};

/// Build `spec` online under the workload. False if any check failed;
/// engine errors propagate.
fn runScenario(spec: Spec, sc: Scenario) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(spec.shape));
    var w: Workload = .{ .rng = .init(sc.seed), .shape = spec.shape, .rows = sc.rows };
    try w.fill(&m);
    if (sc.pretracked) _ = try m.tracker.track("t", .{ .keys = 1 << 30, .bytes = 1 << 40 });

    var sql_buf: [512]u8 = undefined;
    const sql = try std.fmt.bufPrint(&sql_buf, "CREATE INDEX ix ON t({s}){s}{s}", .{ spec.cols, if (spec.where != null) " WHERE " else "", spec.where orelse "" });
    const options: online.Options = .{
        .initial_batch = sc.batch,
        .min_batch = sc.batch,
        .max_batch = sc.batch,
        .mutation = sc.mutation,
    };
    var current: ?*online.Build = (try online.Build.start(testing.allocator, m.db, m.tracker, sql, options)).?;
    defer if (current) |b| b.deinit();
    var ok = try integrityOk(m.db);
    var steps: u32 = 0;
    while (ok) : (steps += 1) {
        if (sc.resume_every != 0 and steps % sc.resume_every == 0) {
            // Stopped between steps: writes go on, then a new execution
            // resumes from the durable state alone.
            current.?.deinit();
            current = null;
            try w.burst(&m, sc.writes);
            current = try online.Build.resumeBuild(testing.allocator, m.db, m.tracker, "ix", options);
        }
        const build = current.?;
        try w.burst(&m, sc.writes);
        ok = try integrityOk(m.db);
        if (!ok) break;
        const done = try build.step();
        ok = try integrityOk(m.db);
        if (done) break;
        if (steps > 10_000) return error.TooManyBatches;
    }
    if (!ok) return false;
    const build = current.?;
    // Writes after the build: SQLite maintains the finished index.
    try w.burst(&m, sc.writes);
    if (!try integrityOk(m.db)) return false;
    if (!try equalsOffline(&m, spec)) return false;
    // The build's consumer is gone; its own tracking too.
    if (sc.pretracked) {
        try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from _zova_ct_consumers", .{}));
    } else {
        try testing.expectError(error.NotTracked, m.tracker.idOf("t"));
    }
    if (sc.resume_every == 0) try testing.expect(build.stats.backlog_entries > 0);
    try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from _zova_index_builds", .{}));
    return true;
}

test "online index: every shape equals offline CREATE INDEX under writes" {
    for (specs) |spec| {
        for ([_]u64{ 1, 2 }) |seed| {
            testing.expect(try runScenario(spec, .{ .seed = seed, .pretracked = seed == 2 })) catch |err| {
                std.debug.print("spec {s} seed {d} failed\n", .{ spec.name, seed });
                return err;
            };
        }
    }
}

test "online index: batch sizes from one entry to the whole table" {
    for ([_]u32{ 1, 2, 5, 1000 }) |batch| {
        try testing.expect(try runScenario(specs[0], .{ .batch = batch, .rows = 150, .writes = 6, .seed = 7 }));
        try testing.expect(try runScenario(specs[6], .{ .batch = batch, .rows = 150, .writes = 6, .seed = 8 }));
    }
}

test "online index: a batch ends right for every size of backlog, ties and an exhausted run (#459)" {
    // Test builds compare each batch's selection with a sort of both
    // sources (`checkSelection`); here every way to choose it is taken.
    const n = 4;
    for ([_]i64{ 0, 1, n - 1, n, n + 1, 3 * n }) |k| {
        for ([_]bool{ false, true }) |resumed| {
            errdefer std.debug.print("{d} pending entries, resumed {}\n", .{ k, resumed });
            var m = try Conn.memory();
            defer m.deinit();
            try m.db.exec(ddl(.ipk));
            try m.db.exec("with recursive s(i) as (select 1 union all select i + 1 from s where i < 20) insert into t select i, i, printf('m%02d', i), 0 from s");
            const options: online.Options = .{ .initial_batch = n, .min_batch = n, .max_batch = n };
            var build = (try online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX ix ON t(b)", options)).?;
            defer build.deinit();
            // The first batch ends at m05.
            try testing.expect(!try build.step());
            // k entries between m05 and m06, then rows whose entry stays
            // what it is in the run, at and beside the next bounds.
            try m.execf("with recursive s(i) as (select 1 union all select i + 1 from s where i < {d}) insert into t select 100 + i, i, printf('m05x%02d', i), 0 from s where i <= {d}", .{ k, k });
            try m.db.exec("update t set a = -a, b = b where id in (6, 8, 9, 10, 12, 13)");
            if (resumed) {
                const stopped = build;
                build = try online.Build.resumeBuild(testing.allocator, m.db, m.tracker, "ix", options);
                stopped.deinit();
            }
            var steps: usize = 0;
            var pending_only = false;
            while (steps < 2) : (steps += 1) {
                try testing.expect(!try build.step());
                pending_only = pending_only or build.last.popped == n;
                try testing.expect(try integrityOk(m.db));
            }
            // After a resume the k entries are in the new run instead.
            if (!resumed) try testing.expectEqual(k > 2 * n, pending_only);
            // Entries after the run's last, so that the run ends first.
            try m.db.exec("with recursive s(i) as (select 1 union all select i + 1 from s where i < 10) insert into t select 200 + i, i, printf('z%02d', i), 0 from s");
            while (!try build.step()) try testing.expect(try integrityOk(m.db));
            try testing.expect(build.last.popped > 0 and build.last.popped == build.last.entries);
            try testing.expect(try integrityOk(m.db));
            try testing.expect(try equalsOffline(&m, .{ .name = "backlog", .shape = .ipk, .cols = "b" }));
        }
    }
    // Small batches of every shape, whose entries often stay the same.
    for (specs) |spec| {
        for ([_]u32{ 1, 2, 3, 5 }) |batch| {
            testing.expect(try runScenario(spec, .{ .batch = batch, .rows = 150, .writes = 8, .seed = 20 + batch, .resume_every = if (batch == 3) 4 else 0 })) catch |err| {
                std.debug.print("spec {s} batch {d} failed\n", .{ spec.name, batch });
                return err;
            };
        }
    }
}

test "online index: empty table and IF NOT EXISTS" {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, "create index if not exists main.\"i x\" on t(a desc, b) where c > 0;", .{})).?;
    defer build.deinit();
    try testing.expect(try build.step());
    try testing.expect(try integrityOk(m.db));
    const stored = try indexSql(testing.allocator, m.db, "main", "i x");
    defer testing.allocator.free(stored);
    try testing.expectEqualStrings("CREATE INDEX \"i x\" on t(a desc, b) where c > 0", stored);

    try testing.expectEqual(@as(?*online.Build, null), try online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX IF NOT EXISTS \"i x\" ON t(c)", .{}));
    try testing.expectError(error.AlreadyExists, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX \"i x\" ON t(c)", .{}));
    try testing.expectError(error.AlreadyExists, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX t ON t(c)", .{}));
}

test "online index: refusals leave nothing behind" {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try m.db.exec("insert into t values (1, 1, 'a', 0.5), (2, 2, 'b', 0.7)");
    const objects = try m.int("select count(*) from sqlite_schema", .{});
    try testing.expectError(error.InvalidArgument, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX temp.x ON t(a)", .{}));
    try testing.expectError(error.InvalidArgument, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX x ON nope(a)", .{}));
    try testing.expectError(error.InvalidArgument, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX x ON t(nope)", .{}));
    try testing.expectError(error.InvalidArgument, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX x ON t(random())", .{}));
    try testing.expectError(error.InvalidArgument, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX x ON t(a) WHERE ?1", .{}));
    try testing.expectError(error.InvalidArgument, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX x ON t(a); DROP TABLE t", .{}));
    try testing.expectError(error.InvalidArgument, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX x ON _zova_ct_state(a)", .{}));
    try m.db.exec("begin");
    try testing.expectError(error.ObjectTransactionActive, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX x ON t(a)", .{}));
    try m.db.exec("rollback");
    try testing.expectEqual(objects, try m.int("select count(*) from sqlite_schema", .{}));
    try testing.expectError(error.NotTracked, m.tracker.idOf("t"));
    try testing.expect(try integrityOk(m.db));

    // Both rows have the key 1: duplicates fail the start, as offline. The
    // build's own objects (the build state table, tracking's state tables)
    // may stay; nothing of the index, its build row or the tracking does.
    try testing.expectError(error.Constraint, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE UNIQUE INDEX u ON t(c > 0)", .{}));
    try testing.expectEqual(objects, try m.int("select count(*) from sqlite_schema where tbl_name not like '\\_zova\\_%' escape '\\' and name <> 'sqlite_sequence'", .{}));
    try testing.expectEqual(0, try m.int("select count(*) from _zova_index_builds", .{}));
    try testing.expectError(error.NotTracked, m.tracker.idOf("t"));
    try testing.expect(try integrityOk(m.db));
}

test "online index: parsing CREATE INDEX" {
    const a = testing.allocator;
    {
        var p = try online.parseCreateIndex(a, "create unique index if not exists \"m\".[i] on 't'(a, (b || ',') desc, f(c, 'x)'), d collate nocase asc) where a > 0 and b <> ')' ; ");
        defer p.deinit(a);
        try testing.expect(p.unique and p.if_not_exists);
        try testing.expectEqualStrings("m", p.schema.?);
        try testing.expectEqualStrings("i", p.name);
        try testing.expectEqualStrings("t", p.table);
        try testing.expectEqual(@as(usize, 4), p.items.len);
        try testing.expectEqualStrings("a", p.items[0]);
        try testing.expectEqualStrings("(b || ',')", p.items[1]);
        try testing.expectEqualStrings("f(c, 'x)')", p.items[2]);
        try testing.expectEqualStrings("d collate nocase", p.items[3]);
        try testing.expectEqualStrings("a > 0 and b <> ')'", p.where.?);
        try testing.expectEqualStrings("[i] on 't'(a, (b || ',') desc, f(c, 'x)'), d collate nocase asc) where a > 0 and b <> ')' ", p.full);
    }
    {
        var p = try online.parseCreateIndex(a, "CREATE INDEX \"a\"\"b\" /* c, ) */ ON `t``u` ( -- x)\n e )");
        defer p.deinit(a);
        try testing.expectEqualStrings("a\"b", p.name);
        try testing.expectEqualStrings("t`u", p.table);
        try testing.expectEqualStrings("e", p.items[0]);
        try testing.expectEqual(@as(?[]const u8, null), p.where);
    }
    {
        // Blob literals, numbers SQLite reads as one token (`1e+5`, `0x1F`,
        // `1_000`), and a block comment running to the end.
        var p = try online.parseCreateIndex(a, "CREATE INDEX x ON t(a || x'29', b + 1e+5, c + 0x1F, d + 1_000) WHERE a <> x'2c' /* trailing");
        defer p.deinit(a);
        try testing.expectEqual(@as(usize, 4), p.items.len);
        try testing.expectEqualStrings("a || x'29'", p.items[0]);
        try testing.expectEqualStrings("b + 1e+5", p.items[1]);
        try testing.expectEqualStrings("c + 0x1F", p.items[2]);
        try testing.expectEqualStrings("d + 1_000", p.items[3]);
        try testing.expectEqualStrings("a <> x'2c'", p.where.?);
    }
    for ([_][]const u8{
        "CREATE INDEX x ON t()",      "CREATE INDEX x ON t(a",    "CREATE INDEX x ON t(a) WHERE", "CREATE TABLE x(a)",                  "CREATE INDEX x ON t(a,)",             "CREATE INDEX x ON t(a) x",            "CREATE INDEX x ON t('a)",
        // SQLite's tokenizer: unterminated quotes, parameters, illegal
        // characters and an embedded NUL.
        "CREATE INDEX [x ON t(a)",    "CREATE INDEX \"x ON t(a)", "CREATE INDEX `x ON t(a)",      "CREATE INDEX x ON t(a) WHERE a > ?", "CREATE INDEX x ON t(a) WHERE a > :p", "CREATE INDEX x ON t(a) WHERE a > $p", "CREATE INDEX x ON t(a) WHERE a ! 1",
        "CREATE INDEX x ON t(a)\x00",
    }) |bad| {
        try testing.expectError(error.InvalidArgument, online.parseCreateIndex(a, bad));
    }
}

test "online index: the stored statement matches SQLite's for odd spellings" {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec("CREATE TABLE \"my t\"(\"a b\" INT, c TEXT)");
    try m.db.exec("insert into \"my t\" values (3, 'x'), (1, 'y'), (2, NULL)");
    try m.db.exec("attach ':memory:' as o");
    defer m.db.exec("detach o") catch {};
    try m.db.exec("CREATE TABLE o.\"my t\"(\"a b\" INT, c TEXT)");
    const cases = [_]struct { online: []const u8, offline: [:0]const u8, name: []const u8 }{
        .{
            .online = "create   index main.[i  1]  /* note */ on \"my t\" ( \"a b\" DESC , c collate nocase )  where c is not null ; ",
            .offline = "create   index o.[i  1]  /* note */ on \"my t\" ( \"a b\" DESC , c collate nocase )  where c is not null ; ",
            .name = "i  1",
        },
        .{
            .online = "CREATE INDEX 'i2' ON 'my t'(+\"a b\", length(c))",
            .offline = "CREATE INDEX o.'i2' ON 'my t'(+\"a b\", length(c))",
            .name = "i2",
        },
    };
    for (cases) |case| {
        const build = (try online.Build.start(testing.allocator, m.db, m.tracker, case.online, .{})).?;
        defer build.deinit();
        try build.run();
        try testing.expect(try integrityOk(m.db));
        try m.db.exec(case.offline);
        const online_sql = try indexSql(testing.allocator, m.db, "main", case.name);
        defer testing.allocator.free(online_sql);
        const offline_sql = try indexSql(testing.allocator, m.db, "o", case.name);
        defer testing.allocator.free(offline_sql);
        try testing.expectEqualStrings(offline_sql, online_sql);
    }
}

const ix_sql = "CREATE INDEX ix ON t(b COLLATE NOCASE DESC, a, c DESC)";
const fixed_25: online.Options = .{ .initial_batch = 25, .min_batch = 25, .max_batch = 25 };

test "online index: a reset or an untrack fails the build and leaves a valid partial index" {
    for ([_]bool{ false, true }) |untrack| {
        var m = try Conn.memory();
        defer m.deinit();
        try m.db.exec(ddl(.ipk));
        var w: Workload = .{ .rng = .init(11), .shape = .ipk, .rows = 400 };
        try w.fill(&m);
        {
            const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, fixed_25)).?;
            defer build.deinit();
            try testing.expect(!try build.step());
            try w.burst(&m, 10);
            if (untrack) try m.tracker.untrack(build.id) else try m.tracker.reset(build.id);
            try w.burst(&m, 10);
            try testing.expectError(if (untrack) error.NotTracked else error.IncarnationChanged, build.step());
            // Writers keep maintaining the partial index.
            try w.burst(&m, 10);
            try testing.expect(try integrityOk(m.db));
            try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from _zova_index_builds where name = 'ix' and phase = 'building' and owns_tracking = 1", .{}));
        }
        // Dropping the partial index lets a new build of the name replace
        // the stale state, adopting the stale build's tracking if the table
        // still has it.
        try m.db.exec("drop index ix");
        const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, fixed_25)).?;
        defer build.deinit();
        try testing.expect(build.owns_tracking);
        while (!try build.step()) try w.burst(&m, 10);
        try testing.expect(try equalsOffline(&m, specs[0]));
        try testing.expectError(error.NotTracked, m.tracker.idOf("t"));
        try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from _zova_index_builds", .{}));
    }
}

/// Whether a reset of the table's history fails a running build.
fn resetFails(mutation: online.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    var w: Workload = .{ .rng = .init(17), .shape = .ipk, .rows = 200 };
    try w.fill(&m);
    var options = fixed_25;
    options.mutation = mutation;
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options)).?;
    defer build.deinit();
    try testing.expect(!try build.step());
    try m.tracker.reset(build.id);
    try w.burst(&m, 10);
    return if (build.step()) |_| false else |err| err == error.IncarnationChanged;
}

test "online index: reset-resnapshots is detected" {
    try testing.expect(try resetFails(.none));
    try testing.expect(!try resetFails(.reset_resnapshots));
}

/// True if a build whose consumer expires between batches snapshots
/// again and completes an index equal to the offline one.
fn expiredResnapshots(mutation: online.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    var w: Workload = .{ .rng = .init(12), .shape = .ipk, .rows = 400 };
    try w.fill(&m);
    // A small key budget: a burst between two batches expires the build's
    // consumer.
    _ = try m.tracker.track("t", .{ .keys = 20, .bytes = 1 << 40, .retained_multiplier = 1000 });
    var options = fixed_25;
    options.mutation = mutation;
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options)).?;
    defer build.deinit();
    var consistent = true;
    while (true) {
        // A missed change can also fail a writer or a batch.
        w.burst(&m, 60) catch return false;
        const done = build.step() catch return false;
        if (!try integrityOk(m.db)) consistent = false;
        if (done) break;
    }
    // The table's own tracking stays.
    _ = try m.tracker.idOf("t");
    return consistent and build.stats.snapshots >= 2 and try equalsOffline(&m, specs[0]);
}

test "online index: an expired consumer snapshots again from the bound" {
    try testing.expect(try expiredResnapshots(.none));
    expecting_failure = true;
    defer expecting_failure = false;
    try testing.expect(!try expiredResnapshots(.expired_skips_snapshot));
}

/// Replace the index under a running build (`rename`: rename its table
/// instead). True if the build stopped with `IndexChanged` and every index
/// stayed consistent.
fn replacedIndexStops(mutation: online.Mutation, rename: bool) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    var w: Workload = .{ .rng = .init(13), .shape = .ipk, .rows = 300 };
    try w.fill(&m);
    var options = fixed_25;
    options.mutation = mutation;
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options)).?;
    defer build.deinit();
    try testing.expect(!try build.step());
    if (rename) {
        try m.db.exec("alter table t rename to t2");
    } else {
        try m.db.exec("drop index ix");
        try m.db.exec("create index ix on t(c, a)");
    }
    const stopped = if (build.step()) |_| false else |err| err == error.IndexChanged;
    return stopped and try integrityOk(m.db);
}

test "online index: a replaced or moved index stops the build" {
    try testing.expect(try replacedIndexStops(.none, false));
    try testing.expect(try replacedIndexStops(.none, true));
    expecting_failure = true;
    defer expecting_failure = false;
    // no-identity-check: the build writes its entries into the new index.
    try testing.expect(!try replacedIndexStops(.no_identity_check, false));
}

/// Whether the build state follows every batch: batch count, consumed
/// revision, phase and ownership, and is gone at the end.
fn stateFollows(mutation: online.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    var w: Workload = .{ .rng = .init(14), .shape = .ipk, .rows = 300 };
    try w.fill(&m);
    var options = fixed_25;
    options.mutation = mutation;
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options)).?;
    defer build.deinit();
    if (try m.int("select count(*) from _zova_index_builds where name = 'ix' and table_name = 't' and owns_tracking = 1 and target_sql = '{s}'", .{ix_sql}) != 1) return false;
    var consumed_seen = false;
    while (true) {
        try w.burst(&m, 10);
        if (try build.step()) break;
        if (try m.int("select batches from _zova_index_builds where name = 'ix' and phase = 'building' and tracking_id = {d}", .{build.id}) != build.stats.batches) return false;
        const consumed = try m.int("select consumed from _zova_index_builds where name = 'ix'", .{});
        if (consumed != build.consumed) return false;
        if (consumed > 0) consumed_seen = true;
    }
    return consumed_seen and try m.int("select count(*) from _zova_index_builds", .{}) == 0;
}

fn nowNs() u64 {
    return @intCast(std.Io.Clock.now(.awake, std.Io.Threaded.global_single_threaded.io()).nanoseconds);
}

/// Another connection holding the write lock for `hold_ms`.
/// Counts the sleeps of connections opened while it is installed as the
/// default VFS, which SQLite's default busy handler takes between tries:
/// 1 ms, rising to 100 ms once 228 ms have passed.
const VfsSleeps = struct {
    var vfs: c.sqlite3_vfs = undefined;
    var base: *c.sqlite3_vfs = undefined;
    var any: std.atomic.Value(u32) = .init(0);
    var long: std.atomic.Value(u32) = .init(0);

    fn install() !void {
        base = c.sqlite3_vfs_find(null) orelse return error.SqliteError;
        vfs = base.*;
        vfs.zName = "zova_test_sleeps";
        vfs.xSleep = sleep;
        any.store(0, .release);
        long.store(0, .release);
        if (c.sqlite3_vfs_register(&vfs, 1) != c.SQLITE_OK) return error.SqliteError;
    }

    /// After every connection opened with it is closed.
    fn uninstall() void {
        _ = c.sqlite3_vfs_register(base, 1);
        _ = c.sqlite3_vfs_unregister(&vfs);
    }

    fn sleep(_: ?*c.sqlite3_vfs, us: c_int) callconv(.c) c_int {
        if (us >= 100 * std.time.us_per_ms) _ = long.fetchAdd(1, .acq_rel);
        _ = any.fetchAdd(1, .acq_rel);
        return base.xSleep.?(base, us);
    }
};

const LockHolder = struct {
    path: [:0]const u8,
    hold_ms: i64,
    /// With `VfsSleeps` installed: if the waiting connection sleeps through
    /// the VFS (SQLite's default busy handler), release when it starts a
    /// 100 ms sleep instead, however long that takes.
    in_long_sleep: bool = false,
    held: std.atomic.Value(bool) = .init(false),
    released_ns: std.atomic.Value(u64) = .init(0),
    err: ?anyerror = null,

    fn run(h: *LockHolder) void {
        h.hold() catch |err| {
            h.err = err;
            h.held.store(true, .release);
        };
    }

    fn hold(h: *LockHolder) !void {
        var db = try sqlite.Database.open(h.path);
        defer db.deinit();
        try db.exec("begin immediate");
        h.held.store(true, .release);
        if (h.in_long_sleep) {
            const t0 = nowNs();
            while (VfsSleeps.long.load(.acquire) == 0) {
                const elapsed = nowNs() - t0;
                if (VfsSleeps.any.load(.acquire) == 0 and elapsed >= @as(u64, @intCast(h.hold_ms)) * std.time.ns_per_ms) break;
                if (elapsed >= 10 * std.time.ns_per_s) return error.Timeout;
                std.Io.Clock.Duration.sleep(.{ .raw = .fromMicroseconds(100), .clock = .awake }, std.Io.Threaded.global_single_threaded.io()) catch {};
            }
        } else {
            std.Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(h.hold_ms), .clock = .awake }, std.Io.Threaded.global_single_threaded.io()) catch {};
        }
        try db.exec("commit");
        h.released_ns.store(nowNs(), .release);
    }
};

const LockWait = struct {
    /// The step's error, if it failed.
    err: ?anyerror,
    /// From the holder's commit to the step taking the lock (0: it did
    /// not). Not to the step's end, which adds the batch's commits.
    after_release_ns: u64,
    /// From the start of that step to its end.
    step_ns: u64,
    /// The builder connection's busy timeout after the step.
    timeout_ms: i64,
    /// The VFS sleeps the builder connection took, and those of 100 ms.
    sleeps: u32,
    long_sleeps: u32,
};

/// One build step while another connection holds the write lock for
/// `hold_ms`, with the builder connection's busy timeout `timeout_ms`; if
/// the builder waits in SQLite's default busy handler, until that handler
/// starts a 100 ms sleep. The build then completes once the lock is free.
fn lockWait(mutation: online.Mutation, hold_ms: i64, timeout_ms: u32) !LockWait {
    try VfsSleeps.install();
    defer VfsSleeps.uninstall();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/wait.db", .{tmp.sub_path[0..]}, 0);
    var m = try Conn.file(path);
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    var w: Workload = .{ .rng = .init(19), .shape = .ipk, .rows = 200 };
    try w.fill(&m);
    try m.db.setBusyTimeout(timeout_ms);
    var options = fixed_25;
    options.mutation = mutation;
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options)).?;
    defer build.deinit();

    var holder: LockHolder = .{ .path = path, .hold_ms = hold_ms, .in_long_sleep = true };
    const thread = try std.Thread.spawn(.{}, LockHolder.run, .{&holder});
    while (!holder.held.load(.acquire)) std.atomic.spinLoopHint();
    if (holder.err) |err| {
        thread.join();
        return err;
    }
    const t0 = nowNs();
    const stepped = build.step();
    const end = nowNs();
    thread.join();
    if (holder.err) |err| return err;
    const result: LockWait = .{
        .err = if (stepped) |_| null else |err| err,
        .after_release_ns = if (stepped) |_| build.last.held_at_ns -| holder.released_ns.load(.acquire) else |_| 0,
        .step_ns = end - t0,
        .timeout_ms = try m.int("pragma busy_timeout", .{}),
        .sleeps = VfsSleeps.any.load(.acquire),
        .long_sleeps = VfsSleeps.long.load(.acquire),
    };
    try build.run();
    try testing.expect(try equalsOffline(&m, specs[0]));
    return result;
}

test "online index: a build waiting for the write lock polls in short steps" {
    const short = try lockWait(.none, 240, 5000);
    try testing.expectEqual(@as(?anyerror, null), short.err);
    try testing.expect(short.after_release_ns < 60 * std.time.ns_per_ms);
    try testing.expectEqual(@as(i64, 5000), short.timeout_ms);
    try testing.expectEqual(@as(u32, 0), short.sleeps);
    const default = try lockWait(.busy_default, 240, 5000);
    try testing.expectEqual(@as(?anyerror, null), default.err);
    try testing.expect(default.long_sleeps >= 1);
    // SQLite's default handler, once 228 ms of its sleeps have passed,
    // tries again only every 100 ms. A lock freed as one of those sleeps
    // starts is taken about 100 ms late, however long the sleeps before it
    // took: the holder waits for that sleep, not for a time.
    try testing.expect(default.after_release_ns >= 60 * std.time.ns_per_ms);
}

test "online index: the short poll keeps the busy timeout and restores it" {
    const timed_out = try lockWait(.none, 600, 50);
    try testing.expectEqual(@as(?anyerror, error.Busy), timed_out.err);
    try testing.expect(timed_out.step_ns < 400 * std.time.ns_per_ms);
    try testing.expectEqual(@as(i64, 50), timed_out.timeout_ms);
    // busy-no-deadline: the step waits for the holder and succeeds.
    try testing.expectEqual(@as(?anyerror, null), (try lockWait(.busy_no_deadline, 600, 50)).err);
    // busy-timeout-lost: the connection is left without its timeout.
    try testing.expectEqual(@as(i64, 0), (try lockWait(.busy_timeout_lost, 600, 50)).timeout_ms);
}

/// Batches without writes, then batches after writer bursts. True if the
/// build paused only after the batches that read writers' changes.
fn pausesOnlyForWriters(mutation: online.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    var w: Workload = .{ .rng = .init(23), .shape = .ipk, .rows = 300 };
    try w.fill(&m);
    var options = fixed_25;
    options.mutation = mutation;
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options)).?;
    defer build.deinit();
    for (0..3) |_| try testing.expect(!try build.step());
    if (build.stats.pauses != 0 or build.resume_ns != 0) return false;
    try w.burst(&m, 10);
    try testing.expect(!try build.step());
    if (build.resume_ns == 0) return false;
    // The pause owed is one batch's lock time: a test thread descheduled
    // that long would find it over. The step must still pause when it owes
    // one.
    build.resume_ns = @max(build.resume_ns, nowNs() + 20 * std.time.ns_per_ms);
    try testing.expect(!try build.step());
    if (build.stats.pauses != 1 or build.stats.pause_ns == 0) return false;
    while (!try build.step()) {}
    return try equalsOffline(&m, specs[0]);
}

test "online index: a build pauses between batches only while writers write" {
    try testing.expect(try pausesOnlyForWriters(.none));
    expecting_failure = true;
    defer expecting_failure = false;
    try testing.expect(!try pausesOnlyForWriters(.pause_always));
}

/// A writer that never waits for the lock (busy timeout 0) and records when
/// each of its transactions began and committed.
const EagerWriter = struct {
    conn: *Conn,
    stop: std.atomic.Value(bool) = .init(false),
    commits: std.ArrayList([2]u64) = .empty,
    err: ?anyerror = null,

    /// Commits that both began and ended within [from_ns, to_ns].
    fn inside(e: *const EagerWriter, from_ns: u64, to_ns: u64) usize {
        var n: usize = 0;
        for (e.commits.items) |t| {
            if (t[0] >= from_ns and t[1] <= to_ns) n += 1;
        }
        return n;
    }

    fn run(e: *EagerWriter) void {
        e.loop() catch |err| {
            e.err = err;
        };
    }

    fn loop(e: *EagerWriter) !void {
        var next: i64 = 1_000_000;
        while (!e.stop.load(.acquire)) {
            const t0 = nowNs();
            e.conn.db.exec("begin immediate") catch |err| switch (err) {
                error.Busy => continue,
                else => return err,
            };
            try e.conn.execf("insert into t(id, a, b, c) values ({d}, 1, 'eager', 0.25)", .{next});
            next += 1;
            try e.conn.db.exec("commit");
            try e.commits.append(testing.allocator, .{ t0, nowNs() });
        }
    }
};

/// Commits an eager writer makes inside a build's pause (from 1 ms after
/// it begins to 1 ms before it ends), and the pause's length. The pause
/// ends when the build went on, not when it was due: a Windows sleep can
/// return up to a clock tick (15.6 ms) early. The build then asks for the
/// lock or, with `pause-in-transaction`, where the pause begins once the
/// batch has the lock, goes on with the batch.
fn commitsInPause(mutation: online.Mutation) !struct { commits: usize, pause_ns: u64 } {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/pause.db", .{tmp.sub_path[0..]}, 0);
    var m = try Conn.file(path);
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    var w: Workload = .{ .rng = .init(29), .shape = .ipk, .rows = 300 };
    try w.fill(&m);
    // The build waits for the eager writer's transactions to end.
    try m.db.setBusyTimeout(10_000);
    var options = fixed_25;
    // Pause 99 times the batch's lock time.
    options.max_duty_percent = 1;
    options.mutation = mutation;
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options)).?;
    defer build.deinit();
    try testing.expect(!try build.step());
    try w.burst(&m, 10);
    try testing.expect(!try build.step());
    try testing.expect(build.resume_ns != 0);
    // Owe enough that a pause ending a tick early is still long.
    build.resume_ns = @max(build.resume_ns, nowNs() + 100 * std.time.ns_per_ms);

    var other = try Conn.file(path);
    defer other.deinit();
    var eager: EagerWriter = .{ .conn = &other };
    defer eager.commits.deinit(testing.allocator);
    const thread = try std.Thread.spawn(.{}, EagerWriter.run, .{&eager});
    const stepped = build.step();
    eager.stop.store(true, .release);
    thread.join();
    if (eager.err) |err| return err;
    try testing.expect(!try stepped);
    const last = build.last;
    const pause_at = last.pause_at_ns;
    try testing.expect(pause_at != 0);
    // `state_ns` counts from taking the lock, a pause there included, and
    // ends before the commit.
    const pause_end = if (pause_at == last.held_at_ns) last.held_at_ns + last.state_ns else last.held_at_ns - last.wait_ns;
    const commits = eager.inside(pause_at + std.time.ns_per_ms, pause_end -| std.time.ns_per_ms);
    // Finish without the mutation and without the pause owed. Under
    // `pause-in-transaction` the pause falls inside the batch's lock time,
    // so the next pause owed is 99 times it (`max_duty_percent = 1`): each
    // step that still sees the eager writer's commits pauses 99 times
    // longer than the one before, reaching hours (#470).
    build.options.mutation = .none;
    build.resume_ns = 0;
    while (!try build.step()) {}
    try testing.expect(try integrityOk(m.db));
    return .{ .commits = commits, .pause_ns = pause_end - pause_at };
}

test "online index: a pause holds no lock" {
    const paused = try commitsInPause(.none);
    try testing.expect(paused.pause_ns >= 20 * std.time.ns_per_ms);
    try testing.expect(paused.commits > 0);
    // pause-in-transaction: the batch holds the lock through the pause.
    const held = try commitsInPause(.pause_in_transaction);
    try testing.expect(held.pause_ns >= 20 * std.time.ns_per_ms);
    try testing.expectEqual(@as(usize, 0), held.commits);
}

test "online index: a timeout or a stop during a pause leaves the build as between batches" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/pause-stop.db", .{tmp.sub_path[0..]}, 0);
    var m = try Conn.file(path);
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    var w: Workload = .{ .rng = .init(31), .shape = .ipk, .rows = 300 };
    try w.fill(&m);
    try m.db.setBusyTimeout(50);
    var options = fixed_25;
    options.max_duty_percent = 10;
    {
        // A timeout: the lock is busy past the pause and the busy timeout.
        const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options)).?;
        defer build.deinit();
        try testing.expect(!try build.step());
        try w.burst(&m, 10);
        try testing.expect(!try build.step());
        try testing.expect(build.resume_ns != 0);
        // The pause owed is 9 times the last batch's lock time, its fsyncs
        // included: unbounded. Owe at least 100 ms from when the holder has
        // the lock, however long it took to start, so the step still
        // pauses, and hold the lock 400 ms past the pause and the 50 ms busy
        // timeout.
        const owed_ms: i64 = @intCast((build.resume_ns -| nowNs()) / std.time.ns_per_ms + 1);
        var holder: LockHolder = .{ .path = path, .hold_ms = owed_ms + 100 + 50 + 400 };
        const thread = try std.Thread.spawn(.{}, LockHolder.run, .{&holder});
        while (!holder.held.load(.acquire)) std.atomic.spinLoopHint();
        build.resume_ns = @max(build.resume_ns, nowNs() + 100 * std.time.ns_per_ms);
        const failed = build.step();
        thread.join();
        if (holder.err) |err| return err;
        try testing.expectError(error.Busy, failed);
        try testing.expectEqual(@as(u64, 1), build.stats.pauses);
        try testing.expectEqual(@as(i64, 50), try m.int("pragma busy_timeout", .{}));
        // The retry takes no second pause and the build completes.
        try testing.expect(!try build.step());
        try testing.expectEqual(@as(u64, 1), build.stats.pauses);
        while (!try build.step()) try w.burst(&m, 5);
        try testing.expect(try equalsOffline(&m, specs[0]));
    }
    try m.db.exec("drop index ix");
    {
        // A stop: the caller ends the build while it owes a pause.
        const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options)).?;
        try testing.expect(!try build.step());
        try w.burst(&m, 10);
        try testing.expect(!try build.step());
        try testing.expect(build.resume_ns != 0);
        build.deinit();
        try w.burst(&m, 10);
        try testing.expect(try integrityOk(m.db));
        try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from _zova_index_builds where name = 'ix' and phase = 'building'", .{}));
    }
}

test "online index: the build state follows every batch" {
    try testing.expect(try stateFollows(.none));
    try testing.expect(!try stateFollows(.no_state_row));
}

/// Two builds on one untracked table: the first owns its tracking and
/// finishes first. True if the second completes and the tracking is gone
/// at the end.
fn ownershipPasses(mutation: online.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    var w: Workload = .{ .rng = .init(15), .shape = .ipk, .rows = 300 };
    try w.fill(&m);
    var options = fixed_25;
    options.mutation = mutation;
    const first = (try online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX ia ON t(a)", options)).?;
    defer first.deinit();
    var big = options;
    big.initial_batch = 5;
    big.min_batch = 5;
    big.max_batch = 5;
    const second = (try online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX ib ON t(b)", big)).?;
    defer second.deinit();
    try testing.expect(first.owns_tracking and !second.owns_tracking);
    var first_done = false;
    while (true) {
        try w.burst(&m, 5);
        if (!first_done) first_done = try first.step();
        const done = second.step() catch |err| switch (err) {
            error.NotTracked => return false,
            else => return err,
        };
        if (!try integrityOk(m.db)) return false;
        if (done) break;
    }
    if (!first_done) return error.TestUnexpectedResult;
    if (m.tracker.idOf("t")) |_| return false else |err| if (err != error.NotTracked) return err;
    return true;
}

test "online index: owned tracking passes to the table's other build, and stays for other consumers" {
    try testing.expect(try ownershipPasses(.none));
    try testing.expect(!try ownershipPasses(.untrack_always));

    // A consumer someone registered on the build's tracking keeps it.
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    var w: Workload = .{ .rng = .init(16), .shape = .ipk, .rows = 200 };
    try w.fill(&m);
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, fixed_25)).?;
    defer build.deinit();
    _ = try m.tracker.register(build.id, "app", .{}, 0);
    try build.run();
    try testing.expectEqual(build.id, try m.tracker.idOf("t"));
    try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from _zova_ct_consumers where name = 'app'", .{}));
}

test "online index: format-16 validation of the build state" {
    var m = try Conn.memory();
    defer m.deinit();
    try testing.expect(try online.validateSchema(m.db));
    try m.db.exec(ddl(.ipk));
    try m.db.exec("insert into t(a, b, c) values (1, 'x', 2)");
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, .{})).?;
    defer build.deinit();
    try testing.expect(try online.validateSchema(m.db));
    try build.run();
    try testing.expect(try online.validateSchema(m.db));
    const bad = [_][:0]const u8{
        "alter table _zova_index_builds add column extra integer",
        "create table _zova_ib_stub(x)",
        "drop table _zova_index_builds; create view _zova_index_builds as select 1",
    };
    for (bad) |sql| {
        try m.db.exec("savepoint v");
        try m.db.exec(sql);
        try testing.expect(!try online.validateSchema(m.db));
        try m.db.exec("rollback to v; release v");
    }
    try testing.expect(try online.validateSchema(m.db));
}

/// With `online.test_mutation` set to `mutation`: true if a Zova
/// database refuses consumer names starting with `_zova_`, and refuses to
/// open once its build state is damaged.
fn zovaRefusals(mutation: online.Mutation) !bool {
    online.test_mutation = mutation;
    defer online.test_mutation = .none;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/v.zova", .{tmp.sub_path[0..]}, 0);
    var reserved = true;
    {
        var db = try zova.Database.create(path);
        defer db.deinit();
        try db.exec("create table t(id integer primary key, a)");
        try db.trackTable("t", .{ .keys = 1 << 20, .bytes = 1 << 30 });
        for ([_][]const u8{ "_zova_index_build:x", "_zova_" }) |name| {
            if (db.registerTrackingConsumer("t", name, .{})) |_| reserved = false else |err| if (err != error.InvalidArgument) return err;
        }
        _ = try db.registerTrackingConsumer("t", "zova_app", .{});
        const build = (try online.Build.start(testing.allocator, &db.sqlite_db, db.tracker.?, "create index ia on t(a)", .{})).?;
        defer build.deinit();
        try build.run();
    }
    {
        var db = try zova.Database.open(path);
        defer db.deinit();
        try db.exec("alter table _zova_index_builds add column extra integer");
    }
    var db = zova.Database.open(path) catch |err| return reserved and err == error.NotZovaDatabase;
    db.deinit();
    return false;
}

test "online index: a Zova database refuses a damaged build state and reserves _zova_ consumers" {
    try testing.expect(try zovaRefusals(.none));
    try testing.expect(!try zovaRefusals(.consumer_prefix_open));
    try testing.expect(!try zovaRefusals(.open_skips_build_state));
}

test "online index: the backlog pops in entry order from its index" {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.without_rowid));
    var w: Workload = .{ .rng = .init(3), .shape = .without_rowid, .rows = 100 };
    try w.fill(&m);
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX ix ON t(upper(b) DESC, c) WHERE a IS NOT NULL", .{})).?;
    defer build.deinit();
    const plan = try build.backlogPlan(testing.allocator);
    defer testing.allocator.free(plan);
    try testing.expect(std.mem.indexOf(u8, plan, "USING INDEX _zova_ib_chg_") != null);
    try testing.expect(std.mem.indexOf(u8, plan, "TEMP B-TREE") == null);
    try build.run();
}

test "online index: other connections parse every coverage and maintain it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/online.db", .{tmp.sub_path[0..]}, 0);
    var m = try Conn.file(path);
    defer m.deinit();
    try m.db.exec(ddl(.without_rowid));
    var w: Workload = .{ .rng = .init(5), .shape = .without_rowid, .rows = 300 };
    try w.fill(&m);
    // A second writer with its own tracker, and a reader without one.
    var other = try Conn.file(path);
    defer other.deinit();
    var reader = try sqlite.Database.open(path);
    defer reader.deinit();
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX ix ON t(a DESC, b COLLATE NOCASE)", .{ .initial_batch = 40, .min_batch = 40, .max_batch = 40 })).?;
    defer build.deinit();
    var ow: Workload = .{ .rng = .init(6), .shape = .without_rowid, .rows = 300 };
    while (true) {
        try ow.burst(&other, 10);
        try testing.expect(try integrityOk(&reader));
        if (try build.step()) break;
    }
    try testing.expect(try integrityOk(other.db));
    try testing.expect(try equalsOffline(&m, specs[4]));
}

test "online index: mutations are detected" {
    const cases = [_]struct { mutation: online.Mutation, spec: Spec }{
        .{ .mutation = .merge_one_step, .spec = specs[2] },
        // A batch must end at a changed row whose entry is what it was.
        .{ .mutation = .merge_tie_below, .spec = specs[2] },
        .{ .mutation = .desc_predicate, .spec = specs[0] },
        .{ .mutation = .desc_predicate, .spec = specs[8] },
        .{ .mutation = .skip_consume, .spec = specs[1] },
        .{ .mutation = .run_unfiltered, .spec = specs[3] },
        .{ .mutation = .pending_all, .spec = specs[4] },
        .{ .mutation = .backlog_key_order, .spec = specs[6] },
        .{ .mutation = .bound_ignores_backlog, .spec = specs[2] },
    };
    expecting_failure = true;
    defer expecting_failure = false;
    for (cases) |case| {
        const detected = if (runScenario(case.spec, .{ .mutation = case.mutation, .seed = 9 })) |ok| !ok else |_| true;
        testing.expect(detected) catch |err| {
            std.debug.print("mutation {s} on {s} not detected\n", .{ @tagName(case.mutation), case.spec.name });
            return err;
        };
    }
}

/// Whether `start` refuses invalid options. The last case (a minimum above
/// the maximum) is reached only when every earlier one is refused: with
/// the check gone it would fail `clamp`'s assertion.
fn optionsRefused(mutation: online.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    const bad = [_]online.Options{
        .{ .max_duty_percent = 0 },
        .{ .max_duty_percent = 101 },
        .{ .batch_budget_us = 0 },
        .{ .min_batch = 0 },
        .{ .max_snapshots = 0 },
        .{ .min_batch = 8, .max_batch = 4 },
    };
    for (bad) |case| {
        var options = case;
        options.mutation = mutation;
        if (online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options)) |build| {
            build.?.deinit();
            return false;
        } else |err| if (err != error.InvalidArgument) return err;
    }
    return true;
}

/// Whether `start` inside the caller's open transaction is refused with
/// `InvalidArgument`.
fn refusedInTransaction(mutation: online.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try m.db.exec("insert into t values (1, 1, 'a', 0.5)");
    var options = fixed_25;
    options.mutation = mutation;
    try m.db.exec("begin");
    const started = online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options);
    if (c.sqlite3_get_autocommit(m.db.handle) == 0) try m.db.exec("rollback");
    if (started) |build| {
        build.?.deinit();
        return false;
    } else |err| return err == error.ObjectTransactionActive;
}

/// Whether `start` refuses a table named like Zova's private objects
/// first: before it creates anything, and before it finds an index of the
/// name already there (`IF NOT EXISTS`). The tracker refuses such a table
/// too, but only after that check.
fn reservedTableRefused(mutation: online.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec("create table _zova_user(id integer primary key, a)");
    try m.db.exec("insert into _zova_user values (1, 1), (2, 2)");
    try m.db.exec("create index uy on _zova_user(a)");
    const objects = try m.int("select count(*) from sqlite_schema", .{});
    var options = fixed_25;
    options.mutation = mutation;
    for ([_][]const u8{ "CREATE INDEX ux ON _zova_user(a)", "CREATE INDEX IF NOT EXISTS uy ON _zova_user(a)" }) |sql| {
        if (online.Build.start(testing.allocator, m.db, m.tracker, sql, options)) |build| {
            if (build) |b| b.deinit();
            return false;
        } else |err| if (err != error.InvalidArgument) return false;
    }
    return objects == try m.int("select count(*) from sqlite_schema", .{});
}

test "online index: start refuses invalid options, an open transaction and a reserved table" {
    try testing.expect(try optionsRefused(.none));
    try testing.expect(try refusedInTransaction(.none));
    try testing.expect(try reservedTableRefused(.none));
    expecting_failure = true;
    defer expecting_failure = false;
    try testing.expect(!try optionsRefused(.no_option_check));
    try testing.expect(!try refusedInTransaction(.no_autocommit_check));
    try testing.expect(!try reservedTableRefused(.no_reserved_table_check));
}

/// A build of the name of a failed build whose index was dropped. True if
/// it takes over the tracking the failed build owned.
fn adoptsStaleTracking(mutation: online.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    var w: Workload = .{ .rng = .init(37), .shape = .ipk, .rows = 200 };
    try w.fill(&m);
    {
        const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, fixed_25)).?;
        defer build.deinit();
        try testing.expect(build.owns_tracking);
        try testing.expect(!try build.step());
        try m.tracker.reset(build.id);
        try testing.expectError(error.IncarnationChanged, build.step());
    }
    try m.db.exec("drop index ix");
    var options = fixed_25;
    options.mutation = mutation;
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options)).?;
    defer build.deinit();
    return build.owns_tracking;
}

test "online index: a build takes over the tracking a failed build of its name owned" {
    try testing.expect(try adoptsStaleTracking(.none));
    try testing.expect(!try adoptsStaleTracking(.no_stale_adoption));
}

/// Adds a column to the table from another connection when the builder
/// starts reading the entry layout, after `start` read the table.
const Alterer = struct {
    other: *sqlite.Database,
    done: bool = false,
    err: ?anyerror = null,

    fn trace(_: c_uint, context: ?*anyopaque, _: ?*anyopaque, x: ?*anyopaque) callconv(.c) c_int {
        const self: *Alterer = @ptrCast(@alignCast(context.?));
        const sql = std.mem.span(@as([*:0]const u8, @ptrCast(x.?)));
        if (!self.done and std.mem.startsWith(u8, sql, "savepoint zova_ib_layout")) {
            self.done = true;
            self.other.exec("alter table t add column z") catch |err| {
                self.err = err;
            };
        }
        return 0;
    }
};

/// True if a table changed between `start` reading it and the start
/// transaction makes `start` fail with `Busy` and leaves nothing behind.
fn tableChangeRefused(mutation: online.Mutation) !bool {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/alter.db", .{tmp.sub_path[0..]}, 0);
    var m = try Conn.file(path);
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try m.db.exec("insert into t values (1, 1, 'a', 0.5), (2, 2, 'b', 0.7)");
    var other = try sqlite.Database.open(path);
    defer other.deinit();
    var alterer: Alterer = .{ .other = &other };
    _ = c.sqlite3_trace_v2(m.db.handle, c.SQLITE_TRACE_STMT, Alterer.trace, &alterer);
    var options = fixed_25;
    options.mutation = mutation;
    const started = online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options);
    _ = c.sqlite3_trace_v2(m.db.handle, 0, null, null);
    if (alterer.err) |err| return err;
    try testing.expect(alterer.done);
    if (started) |build| {
        build.?.deinit();
        return false;
    } else |err| if (err != error.Busy) return err;
    if (try m.int("select count(*) from sqlite_schema where type = 'index'", .{}) != 0) return false;
    if (m.tracker.idOf("t")) |_| return false else |err| if (err != error.NotTracked) return err;
    return true;
}

test "online index: a table changed while the build starts refuses the start" {
    try testing.expect(try tableChangeRefused(.none));
    try testing.expect(!try tableChangeRefused(.no_table_check));
}

/// An authorizer that hides the `name` column of `table` from the UPDATE
/// statements on it, as SQL NULL: an update keyed by name changes no row.
/// Lets a test reach a guard after a lookup by the same key in the same
/// transaction.
const HideName = struct {
    table: []const u8,
    in_update: bool = false,
    hidden: usize = 0,

    fn auth(context: ?*anyopaque, action: c_int, a1: [*c]const u8, a2: [*c]const u8, _: [*c]const u8, _: [*c]const u8) callconv(.c) c_int {
        const self: *HideName = @ptrCast(@alignCast(context.?));
        const object: []const u8 = if (a1 != null) std.mem.span(a1) else "";
        switch (action) {
            c.SQLITE_UPDATE => self.in_update = std.mem.eql(u8, object, self.table),
            c.SQLITE_READ => if (self.in_update and std.mem.eql(u8, object, self.table) and a2 != null and std.mem.eql(u8, std.mem.span(a2), "name")) {
                self.hidden += 1;
                return c.SQLITE_IGNORE;
            },
            c.SQLITE_FUNCTION => {},
            else => self.in_update = false,
        }
        return c.SQLITE_OK;
    }
};

/// A batch whose update of `table` by name changes no row. True if it
/// fails with `expected` and leaves the database consistent.
fn noRowFails(mutation: online.Mutation, table: []const u8, expected: anyerror) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    var w: Workload = .{ .rng = .init(41), .shape = .ipk, .rows = 200 };
    try w.fill(&m);
    var options = fixed_25;
    options.mutation = mutation;
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options)).?;
    defer build.deinit();
    try testing.expect(!try build.step());
    var hide: HideName = .{ .table = table };
    _ = c.sqlite3_set_authorizer(m.db.handle, HideName.auth, &hide);
    const stepped = build.step();
    _ = c.sqlite3_set_authorizer(m.db.handle, null, null);
    try testing.expect(hide.hidden > 0);
    const failed = if (stepped) |_| false else |err| err == expected;
    return failed and try integrityOk(m.db);
}

test "online index: a batch whose state or index statement update changes no row fails" {
    try testing.expect(try noRowFails(.none, "_zova_index_builds", error.IndexChanged));
    try testing.expect(try noRowFails(.none, "sqlite_master", error.Corrupt));
    expecting_failure = true;
    defer expecting_failure = false;
    try testing.expect(!try noRowFails(.no_state_check, "_zova_index_builds", error.IndexChanged));
    try testing.expect(!try noRowFails(.no_index_row_check, "sqlite_master", error.Corrupt));
}

/// With `online.test_mutation` set to `mutation`: true if `sql` fails to
/// parse with `InvalidArgument`.
fn parseRefused(mutation: online.Mutation, sql: []const u8) !bool {
    online.test_mutation = mutation;
    defer online.test_mutation = .none;
    var p = online.parseCreateIndex(testing.allocator, sql) catch |err| return err == error.InvalidArgument;
    p.deinit(testing.allocator);
    return false;
}

test "online index: every parser refusal has a mutation that accepts its statement" {
    const cases = [_]struct { mutation: online.Mutation, sql: []const u8 }{
        .{ .mutation = .parse_allows_nul, .sql = "CREATE INDEX x ON t(a)\x00" },
        .{ .mutation = .parse_allows_any_token, .sql = "CREATE INDEX x ON t(a) WHERE a > ?" },
        .{ .mutation = .parse_allows_any_token, .sql = "CREATE INDEX x ON t(a) WHERE a ! 1" },
        .{ .mutation = .parse_no_create, .sql = "DROP INDEX x ON t(a)" },
        .{ .mutation = .parse_no_index_keyword, .sql = "CREATE VIEW x ON t(a)" },
        .{ .mutation = .parse_no_if_not_exists, .sql = "CREATE INDEX IF EXISTS NOT x ON t(a)" },
        .{ .mutation = .parse_no_name_check, .sql = "CREATE INDEX 12 ON t(a)" },
        .{ .mutation = .parse_no_dotted_name_check, .sql = "CREATE INDEX m. 12 ON t(a)" },
        .{ .mutation = .parse_no_on, .sql = "CREATE INDEX x IN t(a)" },
        .{ .mutation = .parse_no_table_name_check, .sql = "CREATE INDEX x ON 12(a)" },
        .{ .mutation = .parse_no_list_open, .sql = "CREATE INDEX x ON t a b)" },
        .{ .mutation = .parse_allows_empty_item, .sql = "CREATE INDEX x ON t(a,)" },
        .{ .mutation = .parse_allows_semicolon_in_list, .sql = "CREATE INDEX x ON t(a; b)" },
        .{ .mutation = .parse_allows_unclosed_list, .sql = "CREATE INDEX x ON t(a" },
        .{ .mutation = .parse_allows_empty_where, .sql = "CREATE INDEX x ON t(a) WHERE" },
        .{ .mutation = .parse_allows_trailing, .sql = "CREATE INDEX x ON t(a) x" },
        .{ .mutation = .parse_allows_trailing, .sql = "CREATE INDEX x ON t(a); DROP TABLE t" },
    };
    for (cases) |case| {
        testing.expect(try parseRefused(.none, case.sql) and !try parseRefused(case.mutation, case.sql)) catch |err| {
            std.debug.print("mutation {s} on {s} not detected\n", .{ @tagName(case.mutation), case.sql });
            return err;
        };
    }
}

/// On a table `t` (or the table `setup` creates): true if `start` refuses
/// `sql` with `expected` and leaves the schema and the tracking as they
/// were.
fn startRefused(mutation: online.Mutation, setup: [:0]const u8, sql: []const u8, expected: anyerror) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try m.db.exec("insert into t values (1, 1, 'a', 0.5), (2, 2, 'b', 0.7)");
    try m.db.exec(setup);
    const objects = try m.int("select count(*) from sqlite_schema", .{});
    var options = fixed_25;
    options.mutation = mutation;
    if (online.Build.start(testing.allocator, m.db, m.tracker, sql, options)) |build| {
        if (build) |b| b.deinit();
        return false;
    } else |err| if (err != expected) return false;
    if (objects != try m.int("select count(*) from sqlite_schema", .{})) return false;
    if (m.tracker.idOf("t")) |_| return false else |err| if (err != error.NotTracked) return err;
    return try integrityOk(m.db);
}

test "online index: every start refusal has a mutation that starts the build" {
    const cases = [_]struct { mutation: online.Mutation, setup: [:0]const u8 = "", sql: []const u8, expected: anyerror }{
        // Deferred uniqueness is I2 (#415).
        .{ .mutation = .any_schema, .sql = "CREATE INDEX temp.x ON t(a)", .expected = error.InvalidArgument },
        .{ .mutation = .no_statement_validation, .sql = "CREATE INDEX x ON t(nope)", .expected = error.InvalidArgument },
        .{ .mutation = .virtual_table_allowed, .setup = "create virtual table v using fts5(a)", .sql = "CREATE INDEX x ON v(a)", .expected = error.Unsupported },
        // Every name of the rowid is a column.
        .{ .mutation = .shadowed_rowid, .setup = "create table r(rowid, _rowid_, oid, a); insert into r values (7, 8, 9, 1)", .sql = "CREATE INDEX x ON r(a)", .expected = error.Unsupported },
    };
    expecting_failure = true;
    defer expecting_failure = false;
    for (cases) |case| {
        testing.expect(try startRefused(.none, case.setup, case.sql, case.expected) and !try startRefused(case.mutation, case.setup, case.sql, case.expected)) catch |err| {
            std.debug.print("mutation {s} on {s} not detected\n", .{ @tagName(case.mutation), case.sql });
            return err;
        };
    }
}

/// True if a start whose index name is taken, by an index or a table,
/// fails with `AlreadyExists`.
fn takenNameRefused(mutation: online.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try m.db.exec("create index ix on t(a)");
    var options = fixed_25;
    options.mutation = mutation;
    for ([_][]const u8{ "CREATE INDEX ix ON t(c)", "CREATE INDEX t ON t(c)" }) |sql| {
        if (online.Build.start(testing.allocator, m.db, m.tracker, sql, options)) |build| {
            if (build) |b| b.deinit();
            return false;
        } else |err| if (err != error.AlreadyExists) return false;
    }
    return true;
}

/// True if a start refuses an existing `_zova_index_builds` that is not
/// exactly the build state table, with `Corrupt`.
fn damagedBuildsTableRefused(mutation: online.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try m.db.exec("insert into t values (1, 1, 'a', 0.5)");
    {
        const build = (try online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX ia ON t(a)", fixed_25)).?;
        defer build.deinit();
        try build.run();
    }
    try m.db.exec("alter table _zova_index_builds add column extra integer");
    var options = fixed_25;
    options.mutation = mutation;
    if (online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options)) |build| {
        if (build) |b| b.deinit();
        return false;
    } else |err| return err == error.Corrupt;
}

test "online index: a taken name and a damaged build state table refuse the start" {
    try testing.expect(try takenNameRefused(.none));
    try testing.expect(try damagedBuildsTableRefused(.none));
    expecting_failure = true;
    defer expecting_failure = false;
    try testing.expect(!try takenNameRefused(.no_exists_check));
    try testing.expect(!try damagedBuildsTableRefused(.builds_table_unchecked));
}

/// With `online.test_mutation` set to `mutation`: true if format-16
/// validation refuses the build state after `damage`.
fn validationRefuses(mutation: online.Mutation, damage: [:0]const u8) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try m.db.exec("insert into t(a, b, c) values (1, 'x', 2)");
    {
        const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, .{})).?;
        defer build.deinit();
        try build.run();
    }
    try m.db.exec(damage);
    online.test_mutation = mutation;
    defer online.test_mutation = .none;
    return !try online.validateSchema(m.db);
}

test "online index: every format-16 build state refusal has a mutation that accepts it" {
    const cases = [_]struct { mutation: online.Mutation, damage: [:0]const u8 }{
        .{ .mutation = .builds_schema_unchecked, .damage = "alter table _zova_index_builds add column extra integer" },
        .{ .mutation = .ib_objects_allowed, .damage = "create table _zova_ib_stub(x)" },
        // A trigger shares the table's name: two catalog rows.
        .{ .mutation = .builds_kind_unchecked, .damage = "create trigger _zova_index_builds after insert on t begin select 1; end" },
    };
    for (cases) |case| {
        testing.expect(try validationRefuses(.none, case.damage) and !try validationRefuses(case.mutation, case.damage)) catch |err| {
            std.debug.print("mutation {s} on {s} not detected\n", .{ @tagName(case.mutation), case.damage });
            return err;
        };
    }
}

/// True if the builder's window refuses the history of a dropped table
/// with `Orphaned`.
fn windowRefusesOrphan(mutation: tracking.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    m.tracker.mutation = mutation;
    try m.db.exec(ddl(.ipk));
    const id = try m.tracker.track("t", .{ .keys = 1 << 20, .bytes = 1 << 30 });
    _ = try m.tracker.register(id, "_zova_index_build:ix", .{}, 0);
    try m.db.exec("insert into t values (1, 1, 'a', 0.5)");
    try m.db.exec("drop table t");
    try m.db.exec("begin");
    defer m.db.exec("rollback") catch {};
    _ = m.tracker.window(id, "_zova_index_build:ix") catch |err| return err == error.Orphaned;
    return false;
}

test "online index: the builder's window refuses a dropped table's history" {
    try testing.expect(try windowRefusesOrphan(.none));
    try testing.expect(!try windowRefusesOrphan(.window_allows_orphaned));
}

// ------------------------------------------------------- uniqueness (I2)
//
// A unique build is checked against the same CREATE UNIQUE INDEX run
// offline on a copy of the table as it stands when the build decides:
// a declared index must equal the offline one, and a refused build must be
// one offline refuses too. Rows start with distinct keys; each case gives
// rows duplicate keys at one point of the build.

pub const UniqueSpec = struct {
    spec: Spec,
    /// Makes row ?1 a duplicate of row ?2: equal under the index's
    /// collations, numeric comparison and predicate, not byte for byte
    /// where the index has a collation.
    dup: [:0]const u8,
    /// Gives rows ?1 and ?2 keys that would be equal but for a NULL.
    nulls: [:0]const u8,
    /// Gives row ?1 row ?2's key, outside the predicate (partial only).
    outside: ?[:0]const u8 = null,
};

pub const unique_specs = [_]UniqueSpec{
    .{
        .spec = .{ .name = "unique-composite", .shape = .ipk, .cols = "b COLLATE NOCASE DESC, a", .unique = true },
        .dup = "UPDATE t SET (b, a) = (SELECT upper(b), a FROM t WHERE id = ?2) WHERE id = ?1",
        .nulls = "UPDATE t SET (b, a) = (NULL, 0) WHERE id IN (?1, ?2)",
    },
    .{
        .spec = .{ .name = "unique-partial", .shape = .ipk, .cols = "a", .where = "c > 0.5", .unique = true },
        .dup = "UPDATE t SET a = (SELECT a FROM t WHERE id = ?2) WHERE id = ?1",
        .nulls = "UPDATE t SET a = NULL WHERE id IN (?1, ?2)",
        .outside = "UPDATE t SET (a, c) = (SELECT a, 0.25 FROM t WHERE id = ?2) WHERE id = ?1",
    },
    .{
        .spec = .{ .name = "unique-expression", .shape = .without_rowid, .cols = "lower(b), a % 7", .unique = true },
        .dup = "UPDATE t SET (b, a) = (SELECT upper(b), a + 7 FROM t WHERE k2 = ?2) WHERE k2 = ?1",
        .nulls = "UPDATE t SET (b, a) = (NULL, 7) WHERE k2 IN (?1, ?2)",
    },
    .{
        // An untyped column: 3.0 and 3 are the same key.
        .spec = .{ .name = "unique-real", .shape = .mixed, .cols = "a", .unique = true },
        .dup = "UPDATE t SET a = (SELECT a + 0.0 FROM t WHERE id = ?2) WHERE id = ?1",
        .nulls = "UPDATE t SET a = NULL WHERE id IN (?1, ?2)",
    },
    .{
        // A key column of the table, with its declared NOCASE.
        .spec = .{ .name = "unique-table-key", .shape = .without_rowid, .cols = "a, k1", .unique = true },
        .dup = "UPDATE t SET (a, k1) = (SELECT a, upper(k1) FROM t WHERE k2 = ?2) WHERE k2 = ?1",
        .nulls = "UPDATE t SET (a, k1) = (NULL, 'kz') WHERE k2 IN (?1, ?2)",
    },
};

/// The column naming a row by number.
fn rowColumn(shape: Shape) []const u8 {
    return if (shape == .without_rowid) "k2" else "id";
}

/// Rows 1..n with distinct keys for every unique spec.
pub fn uniqueFill(m: *Conn, shape: Shape, n: u32) !void {
    const series = "WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM s WHERE i < {d}) ";
    switch (shape) {
        .ipk => try m.execf(series ++ "INSERT INTO t(id, a, b, c) SELECT i, i, 'b' || i, i + 0.25 FROM s", .{n}),
        .mixed => try m.execf(series ++ "INSERT INTO t(id, a, b, c) SELECT i, i, i, 'c' || i FROM s", .{n}),
        .without_rowid => try m.execf(series ++ "INSERT INTO t(k1, k2, a, b, c) SELECT 'k' || i, i, i, 'b' || i, i + 0.25 FROM s", .{n}),
        .rowid => unreachable,
    }
}

fn exec2(db: *sqlite.Database, sql: [:0]const u8, x: i64, y: i64) !void {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try stmt.bindInt64(1, x);
    try stmt.bindInt64(2, y);
    while (try stmt.step() == .row) {}
}

/// A copy of row `of` under the new row number `as`: a duplicate for every
/// unique spec.
fn insertCopy(m: *Conn, shape: Shape, as: u32, of: u32) !void {
    switch (shape) {
        .ipk, .mixed => try m.execf("INSERT INTO t(id, a, b, c) SELECT {d}, a, b, c FROM t WHERE id = {d}", .{ as, of }),
        .without_rowid => try m.execf("INSERT INTO t(k1, k2, a, b, c) SELECT k1, {d}, a, b, c FROM t WHERE k2 = {d}", .{ as, of }),
        .rowid => unreachable,
    }
}

/// Changes that leave every key as it is: one log row per row in [lo, hi].
fn touch(m: *Conn, shape: Shape, lo: u32, hi: u32) !void {
    try m.execf("UPDATE t SET c = c WHERE {s} BETWEEN {d} AND {d}", .{ rowColumn(shape), lo, hi });
}

/// Whether CREATE UNIQUE INDEX succeeds offline on a copy of the table.
fn offlineUniqueOk(m: *Conn, spec: Spec) !bool {
    try m.db.exec("attach ':memory:' as o");
    defer m.db.exec("detach o") catch {};
    try m.execf("CREATE TABLE o.{s}", .{ddl(spec.shape)["CREATE TABLE ".len..]});
    try m.db.exec(copySql(spec.shape));
    m.execf("CREATE UNIQUE INDEX o.ix ON t({s}){s}{s}", .{ spec.cols, if (spec.where != null) " WHERE " else "", spec.where orelse "" }) catch |err| {
        if (err == error.Constraint) return false;
        return err;
    };
    return true;
}

fn uniqueSql(buf: []u8, spec: Spec) ![]const u8 {
    return std.fmt.bufPrint(buf, "CREATE UNIQUE INDEX ix ON t({s}){s}{s}", .{ spec.cols, if (spec.where != null) " WHERE " else "", spec.where orelse "" });
}

const Inject = enum {
    none,
    /// Before `start`: the early check refuses.
    before_start,
    /// Between batches: the scan refuses.
    during_build,
    /// After the scan, a window of one batch: the final transaction
    /// refuses.
    after_scan,
    /// After the scan, a window above one batch: a probe round refuses.
    late_round,
    /// A duplicate row inserted between batches and deleted later.
    inserted_then_deleted,
    /// Keys equal but for a NULL, before `start` and between batches.
    null_keys,
    /// Equal keys, one row outside the predicate (partial only).
    outside_where,
    /// After a first probe round, a duplicate of a row unchanged since the
    /// scan: the next round refuses.
    between_rounds,
    /// After a first probe round, a row that round validated takes another
    /// row's key: the next round refuses.
    validated_key_changed,
    /// After the scan, a duplicate row inserted and deleted again, with a
    /// window that takes a round.
    late_inserted_then_deleted,
    /// A row outside the predicate with another's key moves into it after
    /// the scan (partial only): the final transaction refuses.
    into_where,
    /// A duplicate made between batches leaves the predicate before the
    /// scan (partial only).
    out_of_where,
};

const Outcome = union(enum) {
    declared,
    refused: online.Violation.At,
};

fn expectedOutcome(inject: Inject) Outcome {
    return switch (inject) {
        .before_start => .{ .refused = .early },
        .during_build => .{ .refused = .scan },
        .after_scan, .late_round, .between_rounds, .validated_key_changed, .into_where => .{ .refused = .late },
        .none, .inserted_then_deleted, .null_keys, .outside_where, .late_inserted_then_deleted, .out_of_where => .declared,
    };
}

/// Build `u` online with `inject`. True if the build reached the expected
/// outcome, offline agrees, and what it leaves is right: a declared index
/// equal to offline that SQLite enforces, or nothing of a refused one.
fn uniqueCase(u: UniqueSpec, inject: Inject, mutation: online.Mutation) !bool {
    const spec = u.spec;
    const shape = spec.shape;
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(shape));
    try uniqueFill(&m, shape, 200);
    switch (inject) {
        .before_start => try exec2(m.db, u.dup, 150, 3),
        .null_keys => try exec2(m.db, u.nulls, 10, 20),
        .outside_where, .into_where => try exec2(m.db, u.outside.?, 10, 20),
        else => {},
    }
    var sql_buf: [256]u8 = undefined;
    var options: online.Options = .{ .initial_batch = 16, .min_batch = 16, .max_batch = 16, .mutation = mutation };
    options.mutation = mutation;
    var outcome: Outcome = .declared;
    var late_rounds: u64 = 0;
    const started = online.Build.start(testing.allocator, m.db, m.tracker, try uniqueSql(&sql_buf, spec), options);
    if (started) |maybe| {
        const build = maybe.?;
        defer build.deinit();
        var injected = false;
        var deleted = false;
        var second = false;
        while (true) {
            const between = build.phase == .batches and build.stats.batches == 3;
            switch (inject) {
                .during_build => if (between and !injected) {
                    try exec2(m.db, u.dup, 150, 3);
                    injected = true;
                },
                .inserted_then_deleted => {
                    if (between and !injected) {
                        try insertCopy(&m, shape, 1000, 3);
                        injected = true;
                    }
                    if (build.phase == .batches and build.stats.batches == 6 and !deleted) {
                        try m.execf("DELETE FROM t WHERE {s} = 1000", .{rowColumn(shape)});
                        deleted = true;
                    }
                },
                .null_keys => if (between and !injected) {
                    try exec2(m.db, u.nulls, 30, 40);
                    injected = true;
                },
                .outside_where => if (between and !injected) {
                    try exec2(m.db, u.outside.?, 30, 40);
                    injected = true;
                },
                .after_scan => if (build.phase == .late and !injected) {
                    try exec2(m.db, u.dup, 150, 3);
                    injected = true;
                },
                .late_round => if (build.phase == .late and !injected) {
                    try exec2(m.db, u.dup, 150, 3);
                    try touch(&m, shape, 100, 140);
                    injected = true;
                },
                .between_rounds, .validated_key_changed => {
                    // A window of 100 rows (rows 1 to 100 validated), then
                    // one of 41 with the duplicate.
                    if (build.phase == .late and !injected) {
                        try touch(&m, shape, 1, 100);
                        injected = true;
                    } else if (build.phase == .late and build.stats.late_rounds == 1 and !second) {
                        if (inject == .between_rounds) try exec2(m.db, u.dup, 150, 3) else try exec2(m.db, u.dup, 3, 150);
                        try touch(&m, shape, 101, 140);
                        second = true;
                    }
                },
                .late_inserted_then_deleted => if (build.phase == .late and !injected) {
                    try insertCopy(&m, shape, 1000, 3);
                    try touch(&m, shape, 1, 100);
                    try m.execf("DELETE FROM t WHERE {s} = 1000", .{rowColumn(shape)});
                    injected = true;
                },
                .into_where => if (build.phase == .late and !injected) {
                    try m.db.exec("UPDATE t SET c = 0.75 WHERE id = 10");
                    injected = true;
                },
                .out_of_where => {
                    if (between and !injected) {
                        try exec2(m.db, u.dup, 10, 20);
                        injected = true;
                    }
                    if (build.phase == .batches and build.stats.batches == 6 and !deleted) {
                        try m.db.exec("UPDATE t SET c = 0.25 WHERE id = 10");
                        deleted = true;
                    }
                },
                .none, .before_start => {},
            }
            const done = build.step() catch |err| {
                if (err != error.Constraint) return err;
                outcome = .{ .refused = build.violation.?.at };
                // Every later step reports the refusal too.
                try testing.expectError(error.Constraint, build.step());
                break;
            };
            if (done) break;
            if (build.stats.batches > 1000) return error.TooManyBatches;
        }
        late_rounds = build.stats.late_rounds;
        if (outcome == .declared and mutation == .none) {
            // The scan reads the index in its order: no sort.
            const plan = try build.scanPlan(testing.allocator);
            defer testing.allocator.free(plan);
            try testing.expect(std.mem.indexOf(u8, plan, "INDEX ix") != null);
            try testing.expect(std.mem.indexOf(u8, plan, "TEMP B-TREE") == null);
        }
    } else |err| {
        if (err != error.Constraint) return err;
        outcome = .{ .refused = .early };
    }

    const expected = expectedOutcome(inject);
    var ok = std.meta.eql(outcome, expected);
    if (inject == .late_round and late_rounds == 0) ok = false;
    if (inject == .after_scan and late_rounds != 0) ok = false;
    if ((inject == .between_rounds or inject == .validated_key_changed) and late_rounds != 2) ok = false;
    if (inject == .late_inserted_then_deleted and late_rounds == 0) ok = false;
    if (!try integrityOk(m.db)) ok = false;
    if (try offlineUniqueOk(&m, spec) != (outcome == .declared)) ok = false;
    switch (outcome) {
        .declared => {
            if (!try equalsOffline(&m, spec)) ok = false;
            // SQLite enforces it: a new duplicate fails.
            if (exec2(m.db, u.dup, 5, 6)) |_| {
                ok = false;
            } else |err| if (err != error.Constraint) return err;
            if (!try integrityOk(m.db)) ok = false;
        },
        .refused => {
            if (try m.int("select count(*) from sqlite_schema where name = 'ix'", .{}) != 0) ok = false;
            if (try m.int("select count(*) from _zova_index_builds", .{}) != 0) ok = false;
        },
    }
    if (m.tracker.idOf("t")) |_| {
        ok = false;
    } else |err| if (err != error.NotTracked) return err;
    if (!ok and !expecting_failure) std.debug.print("{s} {s}: {any}, expected {any}, late rounds {d}\n", .{ spec.name, @tagName(inject), outcome, expected, late_rounds });
    return ok;
}

test "online index: a unique build declares or refuses as offline CREATE UNIQUE INDEX" {
    for (unique_specs) |u| {
        for (std.enums.values(Inject)) |inject| {
            const partial_only = inject == .outside_where or inject == .into_where or inject == .out_of_where;
            if (partial_only and u.outside == null) continue;
            testing.expect(try uniqueCase(u, inject, .none)) catch |err| {
                std.debug.print("{s} {s} failed\n", .{ u.spec.name, @tagName(inject) });
                return err;
            };
        }
    }
}

test "online index: unique mutations are detected" {
    const cases = [_]struct { mutation: online.Mutation, spec: usize, inject: Inject }{
        .{ .mutation = .unique_early_skipped, .spec = 0, .inject = .before_start },
        .{ .mutation = .unique_scan_skipped, .spec = 0, .inject = .during_build },
        .{ .mutation = .unique_late_skipped, .spec = 0, .inject = .after_scan },
        .{ .mutation = .unique_late_skipped, .spec = 2, .inject = .late_round },
        .{ .mutation = .unique_nulls_counted, .spec = 0, .inject = .null_keys },
        .{ .mutation = .unique_nulls_counted, .spec = 3, .inject = .null_keys },
        .{ .mutation = .unique_ignores_where, .spec = 1, .inject = .outside_where },
        .{ .mutation = .unique_binary_compare, .spec = 0, .inject = .during_build },
        // The index's NOCASE over a BINARY column: in the probes too. (The
        // table-key spec's NOCASE is the column's own, which a comparison
        // without COLLATE uses anyway.)
        .{ .mutation = .unique_binary_compare, .spec = 0, .inject = .after_scan },
        .{ .mutation = .unique_declared_on_violation, .spec = 1, .inject = .during_build },
        .{ .mutation = .unique_late_skipped, .spec = 0, .inject = .between_rounds },
        .{ .mutation = .unique_late_skipped, .spec = 4, .inject = .validated_key_changed },
        .{ .mutation = .unique_late_skipped, .spec = 1, .inject = .into_where },
        .{ .mutation = .unique_ignores_where, .spec = 1, .inject = .into_where },
    };
    for (cases) |case| try testing.expect(try uniqueCase(unique_specs[case.spec], case.inject, .none));
    expecting_failure = true;
    defer expecting_failure = false;
    for (cases) |case| {
        const detected = if (uniqueCase(unique_specs[case.spec], case.inject, case.mutation)) |ok| !ok else |_| true;
        testing.expect(detected) catch |err| {
            std.debug.print("mutation {s} on {s} {s} not detected\n", .{ @tagName(case.mutation), unique_specs[case.spec].spec.name, @tagName(case.inject) });
            return err;
        };
    }
}

/// Probe rounds while a writer changes rows: `burst(round)` rows before
/// each step of the checks. Returns the build's stats; the index must be
/// declared and equal offline.
fn lateRounds(burst: *const fn (usize) u32, mutation: online.Mutation) !online.Stats {
    const u = unique_specs[0];
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try uniqueFill(&m, .ipk, 2000);
    var sql_buf: [256]u8 = undefined;
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, try uniqueSql(&sql_buf, u.spec), .{ .initial_batch = 16, .min_batch = 16, .max_batch = 16, .mutation = mutation })).?;
    defer build.deinit();
    var round: usize = 0;
    while (true) {
        if (build.phase == .late) {
            const n = burst(round);
            if (n != 0) try touch(&m, .ipk, 1, n);
            round += 1;
        }
        if (try build.step()) break;
        if (round > 2 * online.Build.max_late_rounds) return error.TooManyRounds;
    }
    try testing.expect(try integrityOk(m.db));
    try testing.expect(try equalsOffline(&m, u.spec));
    // The final transaction is a batch: its probes are in the batch costs.
    try testing.expect(build.stats.max_batch_ns >= build.last.hold_ns);
    try testing.expect(build.last.reconcile_ns > 0);
    return build.stats;
}

fn outpacing(round: usize) u32 {
    return @intCast(@min(2000, 100 + 50 * round));
}

fn slowing(round: usize) u32 {
    return @as(u32, 400) >> @intCast(@min(round, 8));
}

test "online index: probe rounds converge or the final transaction probes what is left" {
    // A writer outpacing the probes: the window never shrinks, so the
    // first round's successor goes to the final transaction.
    const fast = try lateRounds(&outpacing, .none);
    try testing.expectEqual(@as(u64, 1), fast.late_rounds);
    try testing.expectEqual(@as(u64, 1), fast.late_forced);
    // A writer slowing down: rounds until the window fits a batch.
    const slow = try lateRounds(&slowing, .none);
    try testing.expect(slow.late_rounds >= 3);
    try testing.expect(slow.late_rounds <= online.Build.max_late_rounds);
    try testing.expectEqual(@as(u64, 0), slow.late_forced);
    // Without the cap and the no-shrink exit, rounds never end.
    try testing.expectError(error.TooManyRounds, lateRounds(&outpacing, .unique_rounds_unbounded));
}

test "online index: statements prepared before the unique declaration enforce it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/unique.db", .{tmp.sub_path[0..]}, 0);
    const u = unique_specs[0];
    var m = try Conn.file(path);
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try uniqueFill(&m, .ipk, 200);
    var other = try Conn.file(path);
    defer other.deinit();
    var sql_buf: [256]u8 = undefined;
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, try uniqueSql(&sql_buf, u.spec), .{ .initial_batch = 16, .min_batch = 16, .max_batch = 16 })).?;
    defer build.deinit();
    try testing.expect(!try build.step());
    // Prepared on the other connection while the index is partial: row 3's
    // key under NOCASE, and a REPLACE of row 4's.
    var insert = try other.db.prepare("INSERT INTO t(id, a, b, c) VALUES (1000, 3, 'B3', 9.25)");
    defer insert.deinit();
    var replace = try other.db.prepare("INSERT OR REPLACE INTO t(id, a, b, c) VALUES (1001, 4, 'B4', 9.5)");
    defer replace.deinit();
    while (!try build.step()) {}
    try testing.expect(try equalsOffline(&m, u.spec));

    // An offline unique index on a copy, to replay the REPLACE on.
    try m.db.exec("attach ':memory:' as o");
    defer m.db.exec("detach o") catch {};
    try m.execf("CREATE TABLE o.{s}", .{ddl(.ipk)["CREATE TABLE ".len..]});
    try m.db.exec(copySql(.ipk));
    try m.execf("CREATE UNIQUE INDEX o.ix ON t({s})", .{u.spec.cols});

    try testing.expectError(error.Constraint, insert.step());
    try testing.expectEqual(sqlite.Step.done, try replace.step());
    try m.db.exec("INSERT OR REPLACE INTO o.t(id, a, b, c) VALUES (1001, 4, 'B4', 9.5)");
    try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from (select * from main.t except select * from o.t union all select * from o.t except select * from main.t)", .{}));
    try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from main.t where id = 4", .{}));
    const a = testing.allocator;
    const online_dump = try dumpIndex(a, m.db, "main", "ix");
    defer a.free(online_dump.text);
    const offline_dump = try dumpIndex(a, m.db, "o", "ix");
    defer a.free(offline_dump.text);
    try testing.expectEqualStrings(offline_dump.text, online_dump.text);
    try testing.expect(try integrityOk(m.db));
    try testing.expect(try integrityOk(other.db));
}

/// Inserts a copy of row 3 from another connection when the build runs
/// the statement containing `pattern` (its scan, or a round's probes):
/// after that read transaction's log revision, before it ends.
const ScanWriter = struct {
    other: *Conn,
    pattern: []const u8,
    done: bool = false,
    err: ?anyerror = null,

    fn trace(_: c_uint, context: ?*anyopaque, _: ?*anyopaque, x: ?*anyopaque) callconv(.c) c_int {
        const self: *ScanWriter = @ptrCast(@alignCast(context.?));
        const sql = std.mem.span(@as([*:0]const u8, @ptrCast(x.?)));
        if (!self.done and std.mem.indexOf(u8, sql, self.pattern) != null) {
            self.done = true;
            insertCopy(self.other, .ipk, 1000, 3) catch |err| {
                self.err = err;
            };
        }
        return 0;
    }
};

/// True if a duplicate committed while the scan (`round`: a probe round)
/// reads is refused.
fn scanRaceRefused(mutation: online.Mutation, round: bool) !bool {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/scan.db", .{tmp.sub_path[0..]}, 0);
    const u = unique_specs[0];
    var m = try Conn.file(path);
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try uniqueFill(&m, .ipk, 200);
    var other = try Conn.file(path);
    defer other.deinit();
    var sql_buf: [256]u8 = undefined;
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, try uniqueSql(&sql_buf, u.spec), .{ .initial_batch = 16, .min_batch = 16, .max_batch = 16, .mutation = mutation })).?;
    defer build.deinit();
    var writer: ScanWriter = .{ .other = &other, .pattern = if (round) " l join (select " else "having count(*) > 1" };
    var refused = false;
    var touched = false;
    while (true) {
        // A round: a window of 100 rows after the scan.
        if (round and build.phase == .late and !touched) {
            try touch(&m, .ipk, 1, 100);
            touched = true;
        }
        if (build.phase == (if (round) online.Build.Phase.late else .scan)) _ = c.sqlite3_trace_v2(m.db.handle, c.SQLITE_TRACE_STMT, ScanWriter.trace, &writer);
        const done = build.step() catch |err| {
            if (err != error.Constraint) return err;
            refused = true;
            break;
        };
        _ = c.sqlite3_trace_v2(m.db.handle, 0, null, null);
        if (writer.err) |err| return err;
        if (done) break;
    }
    _ = c.sqlite3_trace_v2(m.db.handle, 0, null, null);
    try testing.expect(writer.done);
    if (round and build.stats.late_rounds == 0) return false;
    if (!refused) return false;
    return build.violation.?.at == .late and !try offlineUniqueOk(&m, u.spec);
}

test "online index: the probes start at the scan's and each round's log revision" {
    try testing.expect(try scanRaceRefused(.none, false));
    try testing.expect(!try scanRaceRefused(.unique_late_from_head, false));
    try testing.expect(try scanRaceRefused(.none, true));
    try testing.expect(!try scanRaceRefused(.unique_round_from_head, true));
}

/// True if a consumer expiry after the scan scans again and finds the
/// duplicate made before it.
fn expiryRescans(mutation: online.Mutation) !bool {
    const u = unique_specs[0];
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try uniqueFill(&m, .ipk, 200);
    _ = try m.tracker.track("t", .{ .keys = 20, .bytes = 1 << 40, .retained_multiplier = 1000 });
    var sql_buf: [256]u8 = undefined;
    var options = fixed_25;
    options.mutation = mutation;
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, try uniqueSql(&sql_buf, u.spec), options)).?;
    defer build.deinit();
    var injected = false;
    var refused = false;
    while (true) {
        if (build.phase == .late and !injected) {
            // The duplicate, then enough changes to expire the consumer.
            try exec2(m.db, u.dup, 150, 3);
            try expireConsumers(&m);
            injected = true;
        }
        const done = build.step() catch |err| {
            if (err != error.Constraint) return err;
            refused = true;
            break;
        };
        if (done) break;
    }
    // The table's own tracking stays.
    _ = try m.tracker.idOf("t");
    if (!refused) return false;
    return build.stats.unique_scans == 2 and build.violation.?.at == .scan and !try offlineUniqueOk(&m, u.spec);
}

test "online index: a consumer expiry during the checks scans again" {
    try testing.expect(try expiryRescans(.none));
    try testing.expect(!try expiryRescans(.unique_no_rescan_on_expiry));
}

test "online index: a refusal that cannot take the write lock is tried again" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/refuse.db", .{tmp.sub_path[0..]}, 0);
    const u = unique_specs[0];
    var m = try Conn.file(path);
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try uniqueFill(&m, .ipk, 200);
    var sql_buf: [256]u8 = undefined;
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, try uniqueSql(&sql_buf, u.spec), .{ .initial_batch = 16, .min_batch = 16, .max_batch = 16 })).?;
    defer build.deinit();
    while (build.phase != .scan) try testing.expect(!try build.step());
    // The scan finds the duplicate; another connection holds the lock the
    // drop needs.
    try exec2(m.db, u.dup, 150, 3);
    var other = try sqlite.Database.open(path);
    defer other.deinit();
    try other.exec("begin immediate");
    try testing.expectError(error.Busy, build.step());
    try testing.expectEqual(online.Violation.At.scan, build.violation.?.at);
    try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from sqlite_schema where name = 'ix'", .{}));
    try other.exec("commit");
    const entries = try m.int("select count(*) from t", .{});
    // The refusal deletes the index a batch at a time; every state between
    // is a valid index.
    var steps: usize = 0;
    while (true) : (steps += 1) {
        if (steps > 100) return error.TooManySteps;
        const done = build.step() catch |err| {
            try testing.expectEqual(error.Constraint, err);
            break;
        };
        try testing.expect(!done);
        try testing.expect(build.last.entries <= 16);
        try testing.expect(try integrityOk(m.db));
    }
    try testing.expect(steps >= 200 / 16);
    try testing.expectEqual(@as(u64, @intCast(entries)), build.stats.cancel_entries);
    try testing.expectError(error.Constraint, build.step());
    try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from sqlite_schema where name = 'ix'", .{}));
    try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from _zova_index_builds", .{}));
    try testing.expectError(error.NotTracked, m.tracker.idOf("t"));
    try testing.expect(try integrityOk(m.db));
}

// ------------------------------------------------------ snapshot budget

/// Changes in three transactions, past a key budget of 20: enforcement
/// advances the floor over the older revisions (never the newest) and
/// expires the consumers it passes.
fn expireConsumers(m: *Conn) !void {
    try touch(m, .ipk, 1, 30);
    try touch(m, .ipk, 31, 60);
    try touch(m, .ipk, 61, 90);
}

/// Expire the build's consumer `expiries` times (writes before steps until
/// it has: an I1 build's in its batches, a unique build's after its scan),
/// with `max` snapshots. Null if the build finished; `Expired` if it ran out
/// of snapshots, after checking what it left.
fn snapshotBudget(unique: bool, max: u32, expiries: u32, mutation: online.Mutation) !?anyerror {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try uniqueFill(&m, .ipk, 400);
    // A small key budget (`expireConsumers`).
    _ = try m.tracker.track("t", .{ .keys = 20, .bytes = 1 << 40, .retained_multiplier = 1000 });
    var sql_buf: [256]u8 = undefined;
    const sql = if (unique) try uniqueSql(&sql_buf, unique_specs[0].spec) else ix_sql;
    var options = fixed_25;
    options.max_snapshots = max;
    options.mutation = mutation;
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, sql, options)).?;
    defer build.deinit();
    var steps: usize = 0;
    const failed: ?anyerror = while (true) : (steps += 1) {
        if (steps > 1000) return error.TooManySteps;
        const in_phase = if (unique) build.phase == .late else build.phase == .batches;
        if (in_phase and build.snapshots_taken - 1 < expiries) try expireConsumers(&m);
        if (build.step()) |done| {
            if (done) break null;
        } else |err| {
            if (err != error.Expired) return err;
            break err;
        }
    };
    try testing.expect(try integrityOk(m.db));
    if (failed == null) {
        try testing.expectEqual(expiries + 1, build.snapshots_taken);
        try testing.expect(try equalsOffline(&m, if (unique) unique_specs[0].spec else specs[0]));
        return null;
    }
    try testing.expectEqual(expiries, build.snapshots_taken);
    try testing.expect(build.exhausted);
    try testing.expectError(error.Expired, build.step());
    // Nothing published: the index keeps its last coverage, or stays
    // without UNIQUE; the state row, the consumer and the tracking stay
    // for I3's cancellation.
    const stored = try indexSql(testing.allocator, m.db, "main", "ix");
    defer testing.allocator.free(stored);
    try testing.expect(!std.mem.eql(u8, stored, build.target_sql));
    if (unique) try testing.expectEqualStrings(build.full_sql, stored);
    try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from _zova_index_builds where name = 'ix' and phase = 'building'", .{}));
    try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from _zova_ct_consumers", .{}));
    _ = try m.tracker.idOf("t");
    return @as(?anyerror, error.Expired);
}

test "online index: a build takes at most max_snapshots snapshots" {
    for ([_]bool{ false, true }) |unique| {
        // Within the budget, and exactly at it.
        try testing.expectEqual(@as(?anyerror, null), try snapshotBudget(unique, 1, 0, .none));
        try testing.expectEqual(@as(?anyerror, null), try snapshotBudget(unique, 3, 2, .none));
        try testing.expectEqual(@as(?anyerror, null), try snapshotBudget(unique, 8, 7, .none));
        // One expiry more.
        try testing.expectEqual(@as(?anyerror, error.Expired), try snapshotBudget(unique, 3, 3, .none));
        try testing.expectEqual(@as(?anyerror, error.Expired), try snapshotBudget(unique, 8, 8, .none));
        try testing.expectEqual(@as(?anyerror, error.Expired), try snapshotBudget(unique, 1, 1, .none));
        // snapshots-unbounded: the build goes on.
        try testing.expectEqual(@as(?anyerror, null), try snapshotBudget(unique, 3, 3, .snapshots_unbounded));
    }
    // The default.
    try testing.expectEqual(@as(u32, 8), (online.Options{}).max_snapshots);
}

// ---------------------------------------------------------------- resume

test "online index: a build resumed between steps equals offline CREATE INDEX" {
    for (specs) |spec| {
        for ([_]u64{ 1, 2 }) |seed| {
            testing.expect(try runScenario(spec, .{ .seed = seed, .pretracked = seed == 2, .resume_every = 3 })) catch |err| {
                std.debug.print("spec {s} seed {d} failed\n", .{ spec.name, seed });
                return err;
            };
        }
    }
    // Resumed before every step.
    try testing.expect(try runScenario(specs[0], .{ .seed = 3, .rows = 200, .resume_every = 1 }));
    try testing.expect(try runScenario(specs[7], .{ .seed = 4, .rows = 200, .resume_every = 1 }));
}

/// Where a unique build is stopped before its resume.
const UniqueStop = enum {
    /// After a few batches: phase `building` with a bound.
    batches,
    /// After its last batch: the coverage complete, uniqueness undecided.
    scan,
    /// After the scan, before the final transaction (the same durable
    /// state as `scan`).
    late,
};

/// A unique build stopped at `stop`, a duplicate (or only changes) made
/// while it is not running, then resumed: it must declare or refuse as
/// offline CREATE UNIQUE INDEX does. False if it did not.
fn uniqueResumed(u: UniqueSpec, stop: UniqueStop, dup: bool, mutation: online.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(u.spec.shape));
    try uniqueFill(&m, u.spec.shape, 300);
    var sql_buf: [256]u8 = undefined;
    const sql = try uniqueSql(&sql_buf, u.spec);
    var options = fixed_25;
    options.mutation = mutation;
    {
        const build = (try online.Build.start(testing.allocator, m.db, m.tracker, sql, options)).?;
        defer build.deinit();
        var steps: usize = 0;
        while (true) : (steps += 1) {
            if (steps > 1000) return error.TooManySteps;
            const at: UniqueStop = switch (build.phase) {
                .batches => if (steps == 3) .batches else .scan,
                .scan => .scan,
                .late => .late,
                .cleanup, .cancel => unreachable,
            };
            if (at == stop and (stop != .scan or build.phase == .scan)) break;
            try testing.expect(!try build.step());
        }
    }
    if (dup) try exec2(m.db, u.dup, 5, 6) else try touch(&m, u.spec.shape, 1, 50);
    const offline_ok = try offlineUniqueOk(&m, u.spec);
    const build = try online.Build.resumeBuild(testing.allocator, m.db, m.tracker, "ix", options);
    defer build.deinit();
    try testing.expect(try integrityOk(m.db));
    build.run() catch |err| {
        if (err != error.Constraint) return err;
        // Refused: the index and its state are gone.
        try testing.expectError(error.NoIndex, indexSql(testing.allocator, m.db, "main", "ix"));
        try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from _zova_index_builds", .{}));
        return !offline_ok;
    };
    return offline_ok and try integrityOk(m.db) and try equalsOffline(&m, u.spec);
}

test "online index: a unique build resumed in its batches or checks declares or refuses as offline" {
    for (unique_specs) |u| {
        for ([_]UniqueStop{ .batches, .scan, .late }) |stop| {
            for ([_]bool{ false, true }) |dup| {
                testing.expect(try uniqueResumed(u, stop, dup, .none)) catch |err| {
                    std.debug.print("{s} stopped at {s}, dup {}\n", .{ u.spec.name, @tagName(stop), dup });
                    return err;
                };
            }
        }
    }
}

/// A build stopped in `finishing`, made as its last batch leaves it: the
/// index with its target statement, the row in `finishing`, the consumer.
fn finishingResumed(owns: bool, mutation: online.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try uniqueFill(&m, .ipk, 100);
    const id = try m.tracker.track("t", .{ .keys = 1 << 30, .bytes = 1 << 40 });
    try m.db.exec(ix_sql);
    try m.db.exec(online.builds_schema_sql);
    try m.execf("insert into _zova_index_builds values ('ix', 't', {d}, {d}, 'finishing', '{s}', 0, 9)", .{ id, @intFromBool(owns), ix_sql });
    _ = try m.tracker.register(id, "_zova_index_build:ix", .{}, 0);
    var options = fixed_25;
    options.mutation = mutation;
    const build = try online.Build.resumeBuild(testing.allocator, m.db, m.tracker, "ix", options);
    defer build.deinit();
    if (!try build.step()) return false;
    try testing.expect(try integrityOk(m.db));
    if (try m.int("select count(*) from _zova_ct_consumers", .{}) != 0) return false;
    if (try m.int("select count(*) from _zova_index_builds", .{}) != 0) return false;
    // Owned tracking goes; the table's own stays.
    if (owns) {
        try testing.expectError(error.NotTracked, m.tracker.idOf("t"));
    } else {
        try testing.expectEqual(id, try m.tracker.idOf("t"));
    }
    return try equalsOffline(&m, specs[0]);
}

test "online index: a build resumed in finishing only cleans up" {
    try testing.expect(try finishingResumed(true, .none));
    try testing.expect(try finishingResumed(false, .none));
}

/// The build state of `ix`, its consumer's position and stored statement:
/// what a refused resume must leave as it was.
fn resumeState(m: *Conn, out: []u8) ![]const u8 {
    var stmt = try m.db.prepare(
        \\select coalesce((select group_concat(tracking_id || ',' || owns_tracking || ',' || phase || ',' || consumed || ',' || batches) from _zova_index_builds), '')
        \\  || '|' || coalesce((select group_concat(name || ',' || pos) from _zova_ct_consumers), '')
        \\  || '|' || coalesce((select sql from sqlite_schema where name = 'ix'), '')
    );
    defer stmt.deinit();
    if (try stmt.step() != .row) return error.NoRow;
    const text = stmt.columnText(0);
    @memcpy(out[0..text.len], text);
    return out[0..text.len];
}

/// Damage `ix`'s stored statement, then restore it.
fn setIxSql(m: *Conn, sql: []const u8) !void {
    const version = try m.int("pragma schema_version", .{});
    try m.db.exec("pragma writable_schema = 1");
    defer m.db.exec("pragma writable_schema = 0") catch {};
    var stmt = try m.db.prepare("update sqlite_schema set sql = ?1 where name = 'ix'");
    defer stmt.deinit();
    try stmt.bindText(1, sql);
    try stmt.expectDone();
    try m.execf("pragma schema_version = {d}", .{version + 1});
}

/// Whether every refusal of `resumeBuild` refuses and writes nothing.
fn resumeRefused(mutation: online.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try uniqueFill(&m, .ipk, 200);
    var options = fixed_25;
    options.mutation = mutation;
    {
        const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options)).?;
        defer build.deinit();
        try testing.expect(!try build.step());
        try testing.expect(!try build.step());
    }
    try touch(&m, .ipk, 1, 20);
    var before_buf: [4096]u8 = undefined;
    const before = try resumeState(&m, &before_buf);
    const Case = struct {
        fn refused(cm: *Conn, opts: online.Options, name: []const u8, expected: anyerror, was: []const u8) !bool {
            if (online.Build.resumeBuild(testing.allocator, cm.db, cm.tracker, name, opts)) |b| {
                b.deinit();
                return false;
            } else |err| if (err != expected) return err;
            var buf: [4096]u8 = undefined;
            try testing.expectEqualStrings(was, try resumeState(cm, &buf));
            return true;
        }
    };
    // No build of that name; an open transaction.
    if (!try Case.refused(&m, options, "iy", error.InvalidArgument, before)) return false;
    try m.db.exec("begin");
    if (!try Case.refused(&m, options, "ix", error.ObjectTransactionActive, before)) return false;
    try m.db.exec("rollback");
    // A statement with the build's bound that it does not write.
    const stored = try indexSql(testing.allocator, m.db, "main", "ix");
    defer testing.allocator.free(stored);
    {
        const damaged = try std.mem.replaceOwned(u8, testing.allocator, stored, " OR ", " OR  ");
        defer testing.allocator.free(damaged);
        try setIxSql(&m, damaged);
        var buf: [4096]u8 = undefined;
        const now = try resumeState(&m, &buf);
        if (!try Case.refused(&m, options, "ix", error.IndexChanged, now)) return false;
        try setIxSql(&m, stored);
    }
    // `finishing` with a coverage, not the target.
    try m.db.exec("update _zova_index_builds set phase = 'finishing'");
    {
        var buf: [4096]u8 = undefined;
        const now = try resumeState(&m, &buf);
        if (!try Case.refused(&m, options, "ix", error.IndexChanged, now)) return false;
    }
    try m.db.exec("update _zova_index_builds set phase = 'building'");
    try testing.expectEqualStrings(before, try resumeState(&m, &before_buf));
    // A renamed table: SQLite rewrites the index's statement.
    try m.db.exec("alter table t rename to u");
    {
        var buf: [4096]u8 = undefined;
        const now = try resumeState(&m, &buf);
        if (!try Case.refused(&m, options, "ix", error.IndexChanged, now)) return false;
    }
    try m.db.exec("alter table u rename to t");
    // The index is gone: a stale row, for the cancellation.
    try m.db.exec("drop index ix");
    {
        var buf: [4096]u8 = undefined;
        const now = try resumeState(&m, &buf);
        if (!try Case.refused(&m, options, "ix", error.IndexChanged, now)) return false;
    }
    return true;
}

test "online index: resume refuses a state it did not write, and writes nothing" {
    try testing.expect(try resumeRefused(.none));
}

/// A second execution resumes the build while the first runs: the first
/// must stop at its next batch, the second finish it.
fn takenOver(mutation: online.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try uniqueFill(&m, .ipk, 300);
    var options = fixed_25;
    options.mutation = mutation;
    const first = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options)).?;
    defer first.deinit();
    try testing.expect(!try first.step());
    // Every entry changes before the second registers.
    try m.db.exec("update t set a = a + 1000");
    const second = try online.Build.resumeBuild(testing.allocator, m.db, m.tracker, "ix", options);
    defer second.deinit();
    try m.db.exec("update t set c = c + 1 where id <= 100");
    if (first.step()) |_| return false else |err| if (err != error.IndexChanged) return err;
    try second.run();
    return try integrityOk(m.db) and try equalsOffline(&m, specs[0]);
}

test "online index: a second execution of a build stops the first" {
    try testing.expect(try takenOver(.none));
}

const TrackingChange = enum { untracked, replaced, reset };

/// The table's tracking untracked, replaced (untracked and tracked again)
/// or reset while the build is stopped, with writes: the resumed build
/// tracks it again and owns it, uses the new one, or registers again.
fn trackingChanged(change: TrackingChange, pretracked: bool) !void {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    var w: Workload = .{ .rng = .init(11), .shape = .ipk, .rows = 300 };
    try w.fill(&m);
    const budgets: tracking.Budgets = .{ .keys = 1 << 30, .bytes = 1 << 40 };
    if (pretracked) _ = try m.tracker.track("t", budgets);
    const old = blk: {
        const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, fixed_25)).?;
        defer build.deinit();
        try testing.expect(!try build.step());
        break :blk build.id;
    };
    try w.burst(&m, 10);
    switch (change) {
        .untracked => try m.tracker.untrack(old),
        .replaced => {
            try m.tracker.untrack(old);
            try w.burst(&m, 10);
            _ = try m.tracker.track("t", budgets);
        },
        .reset => try m.tracker.reset(old),
    }
    try w.burst(&m, 10);
    const build = try online.Build.resumeBuild(testing.allocator, m.db, m.tracker, "ix", fixed_25);
    defer build.deinit();
    const owns = change == .untracked or (change == .reset and !pretracked);
    try testing.expectEqual(owns, build.owns_tracking);
    try testing.expectEqual(change != .replaced and change != .untracked, build.id == old);
    try testing.expectEqual(@as(i64, 1), try m.int("select count(*) from _zova_index_builds where tracking_id = {d} and owns_tracking = {d}", .{ build.id, @intFromBool(owns) }));
    while (!try build.step()) {
        try w.burst(&m, 10);
        try testing.expect(try integrityOk(m.db));
    }
    try testing.expect(try equalsOffline(&m, specs[0]));
    if (owns) {
        try testing.expectError(error.NotTracked, m.tracker.idOf("t"));
    } else {
        _ = try m.tracker.idOf("t");
    }
}

test "online index: a resumed build follows the table's tracking" {
    for ([_]TrackingChange{ .untracked, .replaced, .reset }) |change| {
        for ([_]bool{ false, true }) |pretracked| {
            trackingChanged(change, pretracked) catch |err| {
                std.debug.print("{s}, pretracked {}\n", .{ @tagName(change), pretracked });
                return err;
            };
        }
    }
}

test "online index: a resume has the whole max_snapshots budget" {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try uniqueFill(&m, .ipk, 400);
    _ = try m.tracker.track("t", .{ .keys = 20, .bytes = 1 << 40, .retained_multiplier = 1000 });
    var options = fixed_25;
    options.max_snapshots = 1;
    {
        const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options)).?;
        defer build.deinit();
        try testing.expect(!try build.step());
        try expireConsumers(&m);
        try testing.expectError(error.Expired, build.step());
    }
    const build = try online.Build.resumeBuild(testing.allocator, m.db, m.tracker, "ix", options);
    defer build.deinit();
    try testing.expectEqual(@as(u32, 1), build.snapshots_taken);
    try build.run();
    try testing.expect(try integrityOk(m.db));
    try testing.expect(try equalsOffline(&m, specs[0]));
}

test "online index: resume mutations are detected" {
    expecting_failure = true;
    defer expecting_failure = false;
    for ([_]online.Mutation{ .resume_empty_refused, .resume_bound_from_start }) |mutation| {
        const detected = if (runScenario(specs[0], .{ .mutation = mutation, .seed = 5, .rows = 200, .resume_every = 3 })) |ok| !ok else |_| true;
        testing.expect(detected) catch |err| {
            std.debug.print("mutation {s} not detected\n", .{@tagName(mutation)});
            return err;
        };
    }
    // The scan is the only check of a duplicate made while the build was
    // stopped with its coverage complete.
    try testing.expect(!try uniqueResumed(unique_specs[0], .scan, true, .resume_complete_skips_checks));
    try testing.expect(!try finishingResumed(true, .resume_finishing_skips_cleanup));
    for ([_]online.Mutation{ .resume_skips_byte_check, .resume_finishing_any_sql, .resume_stale_row_accepted }) |mutation| {
        const detected = if (resumeRefused(mutation)) |ok| !ok else |_| true;
        testing.expect(detected) catch |err| {
            std.debug.print("mutation {s} not detected\n", .{@tagName(mutation)});
            return err;
        };
    }
    try testing.expect(!try takenOver(.consumer_takeover_unchecked));
}

// ------------------------------------------------------------------ CWAL

const cwal_set = @import("database/cwal_set.zig");
const replication = @import("replication.zig");
const export_fx = @import("replication_export_tests.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;

/// A CWAL set (main and a vector store member) with the table of `shape`
/// filled on main, and three handles: the builder's, a writer's and one
/// for prepared transactions.
const CwalSet = struct {
    tmp: std.testing.TmpDir,
    main_buf: [256]u8 = undefined,
    db: zova.Database = undefined,
    writer: zova.Database = undefined,
    preparer: zova.Database = undefined,

    const store_member: zova.PreparedMember = .{ .store = .{ .kind = .vector, .name = zova.default_store_name } };

    fn init(s: *CwalSet, shape: Shape, w: *Workload) !void {
        s.* = .{ .tmp = testing.tmpDir(.{}) };
        errdefer s.tmp.cleanup();
        const main = try std.fmt.bufPrintSentinel(&s.main_buf, ".zig-cache/tmp/{s}/main.zova", .{s.tmp.sub_path[0..]}, 0);
        var store_buf: [256]u8 = undefined;
        const store = try std.fmt.bufPrintSentinel(&store_buf, ".zig-cache/tmp/{s}/store.zova", .{s.tmp.sub_path[0..]}, 0);
        try zova.createVectorStore(store);
        {
            var db = try zova.Database.create(main);
            defer db.deinit();
            try testing.expect(db.cwal_conn != null);
            try db.bindVectorStore(store);
            try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
            try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
            try db.exec(ddl(shape));
        }
        s.db = try zova.Database.openWithOptions(main, .{ .busy_timeout_ms = 5000 });
        errdefer s.db.deinit();
        s.writer = try zova.Database.openWithOptions(main, .{ .busy_timeout_ms = 5000 });
        errdefer s.writer.deinit();
        s.preparer = try zova.Database.openWithOptions(main, .{ .busy_timeout_ms = 5000 });
        errdefer s.preparer.deinit();
        var wc = s.writerConn();
        try w.fill(&wc);
    }

    fn deinit(s: *CwalSet) void {
        s.preparer.deinit();
        s.writer.deinit();
        s.db.deinit();
        s.tmp.cleanup();
    }

    fn conn(s: *CwalSet) Conn {
        return .{ .db = &s.db.sqlite_db, .tracker = s.db.tracker.? };
    }

    fn writerConn(s: *CwalSet) Conn {
        return .{ .db = &s.writer.sqlite_db, .tracker = s.writer.tracker.? };
    }
};

/// `equalsOffline` without ATTACH (CWAL refuses it): the same index built
/// offline on a copy of the table in main.
fn equalsCopy(m: *Conn, spec: Spec) !bool {
    const a = testing.allocator;
    try m.execf("CREATE TABLE t2{s}", .{ddl(spec.shape)["CREATE TABLE t".len..]});
    defer m.db.exec("DROP TABLE t2") catch {};
    try m.db.exec(switch (spec.shape) {
        .ipk, .mixed, .without_rowid => "INSERT INTO t2 SELECT * FROM t",
        .rowid => "INSERT INTO t2(rowid, a, b, c) SELECT rowid, a, b, c FROM t",
    });
    const where = if (spec.where != null) " WHERE " else "";
    try m.execf("CREATE INDEX ix2 ON t2({s}){s}{s}", .{ spec.cols, where, spec.where orelse "" });
    const online_dump = try dumpIndex(a, m.db, "main", "ix");
    defer a.free(online_dump.text);
    const offline_dump = try dumpIndex(a, m.db, "main", "ix2");
    defer a.free(offline_dump.text);
    const stored = try indexSql(a, m.db, "main", "ix");
    defer a.free(stored);
    var buf: [512]u8 = undefined;
    const want = try std.fmt.bufPrint(&buf, "CREATE INDEX ix ON t({s}){s}{s}", .{ spec.cols, where, spec.where orelse "" });
    const ok = online_dump.count == offline_dump.count and std.mem.eql(u8, online_dump.text, offline_dump.text) and std.mem.eql(u8, stored, want);
    if (!ok) std.debug.print("{s}: online {d} entries, offline {d}\n  stored: {s}\n", .{ spec.name, online_dump.count, offline_dump.count, stored });
    return ok;
}

test "online index: on CWAL, a build under another handle's writes, resumed, equals offline" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Spec{ specs[0], specs[2], specs[6] }) |spec| {
        var w: Workload = .{ .rng = .init(21), .shape = spec.shape, .rows = 300 };
        var s: CwalSet = undefined;
        try s.init(spec.shape, &w);
        defer s.deinit();
        var m = s.conn();
        var wc = s.writerConn();
        var sql_buf: [512]u8 = undefined;
        const sql = try std.fmt.bufPrint(&sql_buf, "CREATE INDEX ix ON t({s}){s}{s}", .{ spec.cols, if (spec.where != null) " WHERE " else "", spec.where orelse "" });
        var current: ?*online.Build = (try online.Build.start(testing.allocator, m.db, m.tracker, sql, fixed_25)).?;
        defer if (current) |b| b.deinit();
        var steps: usize = 0;
        while (true) : (steps += 1) {
            if (steps > 1000) return error.TooManySteps;
            if (steps == 4) {
                current.?.deinit();
                current = null;
                try w.burst(&wc, 8);
                current = try online.Build.resumeBuild(testing.allocator, m.db, m.tracker, "ix", fixed_25);
            }
            try w.burst(&wc, 8);
            try testing.expect(try integrityOk(m.db));
            if (try current.?.step()) break;
            try testing.expect(try integrityOk(m.db));
        }
        try w.burst(&wc, 8);
        try testing.expect(try integrityOk(m.db));
        try testing.expect(try equalsCopy(&m, spec));
        try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from _zova_index_builds", .{}));
    }
}

test "online index: on CWAL, a prepare held on main makes a batch Busy at once; one on another member does not" {
    if (!cwal_set.available) return error.SkipZigTest;
    var w: Workload = .{ .rng = .init(22), .shape = .ipk, .rows = 300 };
    var s: CwalSet = undefined;
    try s.init(.ipk, &w);
    defer s.deinit();
    var m = s.conn();
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, fixed_25)).?;
    defer build.deinit();
    try testing.expect(!try build.step());

    // A prepare holding the store member: the batches go on.
    const on_store: zova.PreparedXid = @splat(0x41);
    try s.writer.beginPreparable(.{ .writes = &.{CwalSet.store_member} });
    try s.writer.putVector("v", "b", .{ .f32 = &.{ 3, 4 } });
    _ = try s.writer.prepareTransaction(on_store);
    try testing.expect(!try build.step());
    try testing.expect(!try build.step());
    // A failed start drops its index in a transaction on main only.
    try testing.expectError(error.Constraint, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE UNIQUE INDEX iu ON t(b)", fixed_25));
    try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from sqlite_schema where name = 'iu'", .{}));
    try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from _zova_index_builds where name = 'iu'", .{}));

    // A prepare holding main: the batch is refused at once, whatever the
    // busy timeout, and leaves the build as between batches.
    const on_main: zova.PreparedXid = @splat(0x42);
    try s.preparer.beginPreparable(.{ .writes = &.{.main} });
    try s.preparer.exec("INSERT INTO t(id, a, b, c) VALUES (100000, 1, 'zz', 0.5)");
    _ = try s.preparer.prepareTransaction(on_main);
    var before_buf: [4096]u8 = undefined;
    const before = try resumeState(&m, &before_buf);
    const t0 = nowNs();
    try testing.expectError(error.Busy, build.step());
    try testing.expect(nowNs() - t0 < std.time.ns_per_s);
    var after_buf: [4096]u8 = undefined;
    try testing.expectEqualStrings(before, try resumeState(&m, &after_buf));
    try testing.expect(try integrityOk(m.db));

    // Resolved, the build goes on to the end.
    try testing.expect((try s.db.resolvePrepared(on_main, .commit)).recorded);
    try testing.expect((try s.db.resolvePrepared(on_store, .commit)).recorded);
    try build.run();
    try testing.expect(try integrityOk(m.db));
    try testing.expect(try equalsCopy(&m, specs[0]));
}

// ------------------------------------------------------------ cancel

/// Where a build is when it is cancelled.
const CancelAt = enum {
    /// Right after its start: coverage `0`.
    started,
    /// After some batches: a coverage with a bound.
    partial,
    /// Stopped in `finishing` with the target, as its last batch leaves it.
    complete,
};

const CancelCase = struct {
    at: CancelAt = .partial,
    rows: u32 = 400,
    batch: u32 = 37,
    writes: u32 = 8,
    seed: u64 = 1,
    pretracked: bool = false,
    /// Cancel the running build (`cancel`) instead of a new execution
    /// (`cancelBuild`).
    live: bool = false,
    /// Kill and cancel again (`cancelBuild`) before every this many steps.
    /// 0: never.
    again_every: u32 = 0,
    mutation: online.Mutation = .none,
};

/// The entries of `main.ix`, 0 when it is gone.
fn ixEntries(m: *Conn) !i64 {
    const d = dumpIndex(testing.allocator, m.db, "main", "ix") catch |err| return if (err == error.NoIndex) 0 else err;
    testing.allocator.free(d.text);
    return d.count;
}

/// Cancel a build of `spec` under writes. False if a check failed: the
/// index valid after every step (integrity_check compares it with the
/// table under its coverage), no batch deleting more than a batch, the
/// consumer gone after the first, and at the end the index, the row, the
/// consumer and owned tracking gone.
fn cancelCase(spec: Spec, cc: CancelCase) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(spec.shape));
    var w: Workload = .{ .rng = .init(cc.seed), .shape = spec.shape, .rows = cc.rows };
    if (spec.unique) try uniqueFill(&m, spec.shape, cc.rows) else try w.fill(&m);
    const budgets: tracking.Budgets = .{ .keys = 1 << 30, .bytes = 1 << 40 };
    if (cc.pretracked) _ = try m.tracker.track("t", budgets);
    var sql_buf: [512]u8 = undefined;
    const sql = try std.fmt.bufPrint(&sql_buf, "CREATE {s}INDEX ix ON t({s}){s}{s}", .{ if (spec.unique) "UNIQUE " else "", spec.cols, if (spec.where != null) " WHERE " else "", spec.where orelse "" });
    const options: online.Options = .{ .initial_batch = cc.batch, .min_batch = cc.batch, .max_batch = cc.batch, .max_duty_percent = 100, .mutation = cc.mutation };
    var current: ?*online.Build = null;
    defer if (current) |b| b.deinit();
    {
        const build = (try online.Build.start(testing.allocator, m.db, m.tracker, sql, options)).?;
        current = build;
        switch (cc.at) {
            .started => {},
            .partial => for (0..3) |_| {
                try w.burst(&m, cc.writes);
                try testing.expect(!try build.step());
            },
            // A unique build stops with its coverage complete, before its
            // scan; another runs to the end.
            .complete => if (spec.unique) {
                while (build.phase == .batches) {
                    try w.burst(&m, cc.writes);
                    try testing.expect(!try build.step());
                }
            } else try build.run(),
        }
    }
    if (cc.at == .complete and !spec.unique) {
        current.?.deinit();
        current = null;
        try killedFinishing(&m, cc.pretracked);
    }
    if (cc.live and current != null) {
        try current.?.cancel();
    } else {
        if (current) |b| b.deinit();
        current = null;
        try w.burst(&m, cc.writes);
        current = try online.Build.cancelBuild(testing.allocator, m.db, m.tracker, "ix", options);
    }
    if (!try integrityOk(m.db)) return false;
    var steps: u32 = 0;
    var deleted: u64 = 0;
    while (true) : (steps += 1) {
        if (steps > 10_000) return error.TooManyBatches;
        if (cc.again_every != 0 and steps % cc.again_every == 0 and steps != 0) {
            deleted += current.?.stats.cancel_entries;
            current.?.deinit();
            current = null;
            try w.burst(&m, cc.writes);
            if (!try integrityOk(m.db)) return false;
            current = try online.Build.cancelBuild(testing.allocator, m.db, m.tracker, "ix", options);
        }
        const build = current.?;
        try w.burst(&m, cc.writes);
        const done = try build.step();
        if (!try integrityOk(m.db)) return false;
        if (build.last.entries > cc.batch) return false;
        // The first transaction released the consumer.
        if (try m.int("select count(*) from _zova_ct_consumers", .{}) != 0) return false;
        if (done) break;
    }
    deleted += current.?.stats.cancel_entries;
    try w.burst(&m, cc.writes);
    if (!try integrityOk(m.db)) return false;
    if (try m.int("select count(*) from sqlite_schema where name = 'ix'", .{}) != 0) return false;
    if (try m.int("select count(*) from _zova_index_builds", .{}) != 0) return false;
    if (cc.pretracked) {
        _ = try m.tracker.idOf("t");
    } else {
        try testing.expectError(error.NotTracked, m.tracker.idOf("t"));
    }
    // A complete index of a few hundred entries takes several batches.
    if (cc.at == .complete and deleted <= cc.batch) return false;
    return true;
}

/// After a build of `ix` ran to the end: the state a kill after its last
/// batch (or its declaration), before the cleanup, leaves. The row in
/// `finishing` with the index's statement, the consumer registered, and
/// the tracking owned unless `pretracked`.
fn killedFinishing(m: *Conn, pretracked: bool) !void {
    const id = if (pretracked) try m.tracker.idOf("t") else try m.tracker.track("t", .{ .keys = 1 << 30, .bytes = 1 << 40 });
    const target = try indexSql(testing.allocator, m.db, "main", "ix");
    defer testing.allocator.free(target);
    var row_buf: [256]u8 = undefined;
    var stmt = try m.db.prepare(try std.fmt.bufPrintSentinel(&row_buf, "insert into _zova_index_builds values ('ix', 't', {d}, {d}, 'finishing', ?1, 0, 9)", .{ id, @intFromBool(!pretracked) }, 0));
    defer stmt.deinit();
    try stmt.bindText(1, target);
    try stmt.expectDone();
    _ = try m.tracker.register(id, "_zova_index_build:ix", .{}, 0);
}

test "online index: every shape's build cancels to nothing, a valid index at every batch, under writes" {
    for (specs) |spec| {
        for ([_]CancelAt{ .started, .partial, .complete }) |at| {
            for ([_]u64{ 1, 2 }) |seed| {
                testing.expect(try cancelCase(spec, .{ .at = at, .seed = seed, .pretracked = seed == 2, .live = seed == 2 })) catch |err| {
                    std.debug.print("spec {s} at {s} seed {d} failed\n", .{ spec.name, @tagName(at), seed });
                    return err;
                };
            }
        }
    }
}

test "online index: a cancellation killed and cancelled again, repeatedly, ends the same" {
    for ([_]Spec{ specs[0], specs[1], specs[2], specs[4], specs[6], specs[7] }) |spec| {
        for ([_]CancelAt{ .partial, .complete }) |at| {
            for ([_]u32{ 1, 2 }) |every| {
                testing.expect(try cancelCase(spec, .{ .at = at, .again_every = every, .rows = 250, .batch = 20, .pretracked = every == 2 })) catch |err| {
                    std.debug.print("spec {s} at {s} every {d} failed\n", .{ spec.name, @tagName(at), every });
                    return err;
                };
            }
        }
    }
}

test "online index: a unique build cancels from its batches, its checks or declared" {
    for (unique_specs) |u| {
        for ([_]CancelAt{ .started, .partial, .complete }) |at| {
            testing.expect(try cancelCase(u.spec, .{ .at = at, .rows = 300, .writes = 0 })) catch |err| {
                std.debug.print("{s} at {s} failed\n", .{ u.spec.name, @tagName(at) });
                return err;
            };
        }
        testing.expect(try declaredCancelled(u, .none)) catch |err| {
            std.debug.print("{s} declared failed\n", .{u.spec.name});
            return err;
        };
    }
}

/// A unique build stopped declared (`finishing`, the UNIQUE target, the
/// consumer registered) and cancelled, killed after its first transaction,
/// cancelled again: never resumable as a build after the first.
fn declaredCancelled(u: UniqueSpec, mutation: online.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(u.spec.shape));
    try uniqueFill(&m, u.spec.shape, 300);
    var sql_buf: [256]u8 = undefined;
    const sql = try uniqueSql(&sql_buf, u.spec);
    var options = fixed_25;
    options.mutation = mutation;
    {
        const build = (try online.Build.start(testing.allocator, m.db, m.tracker, sql, options)).?;
        defer build.deinit();
        try build.run();
    }
    // The state a kill after the declaration leaves.
    try killedFinishing(&m, false);
    {
        const build = try online.Build.cancelBuild(testing.allocator, m.db, m.tracker, "ix", options);
        defer build.deinit();
        try testing.expectEqual(online.Build.Extent.complete, build.extent);
        if (try build.step()) return false;
    }
    if (!try integrityOk(m.db)) return false;
    // Not the declared index any more: resume refuses it.
    if (online.Build.resumeBuild(testing.allocator, m.db, m.tracker, "ix", options)) |b| {
        b.deinit();
        return false;
    } else |err| if (err != error.IndexChanged) return err;
    if (try m.int("select count(*) from _zova_ct_consumers", .{}) != 0) return false;
    const build = try online.Build.cancelBuild(testing.allocator, m.db, m.tracker, "ix", options);
    defer build.deinit();
    while (!try build.step()) if (!try integrityOk(m.db)) return false;
    if (try m.int("select count(*) from sqlite_schema where name = 'ix'", .{}) != 0) return false;
    if (try m.int("select count(*) from _zova_index_builds", .{}) != 0) return false;
    try testing.expectError(error.NotTracked, m.tracker.idOf("t"));
    return true;
}

test "online index: a cancellation deletes a batch per transaction, then drops the empty index" {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try uniqueFill(&m, .ipk, 200);
    {
        const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, fixed_25)).?;
        defer build.deinit();
        for (0..4) |_| try testing.expect(!try build.step());
    }
    const entries = try ixEntries(&m);
    try testing.expectEqual(@as(i64, 100), entries);
    const build = try online.Build.cancelBuild(testing.allocator, m.db, m.tracker, "ix", fixed_25);
    defer build.deinit();
    var left = entries;
    while (!try build.step()) {
        const now = try ixEntries(&m);
        try testing.expectEqual(@max(left - 25, 0), now);
        left = now;
    }
    // 100 entries: four batches of 25, the drop.
    try testing.expectEqual(@as(u64, 100), build.stats.cancel_entries);
    try testing.expectEqual(@as(u64, 5), build.stats.cancel_batches);
    try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from sqlite_schema where name = 'ix'", .{}));
}

test "online index: the cancellation reads and deletes through the index key, without a sort" {
    for (specs) |spec| {
        var m = try Conn.memory();
        defer m.deinit();
        try m.db.exec(ddl(spec.shape));
        var w: Workload = .{ .rng = .init(3), .shape = spec.shape, .rows = 100 };
        try w.fill(&m);
        var sql_buf: [512]u8 = undefined;
        const sql = try std.fmt.bufPrint(&sql_buf, "CREATE INDEX ix ON t({s}){s}{s}", .{ spec.cols, if (spec.where != null) " WHERE " else "", spec.where orelse "" });
        const build = (try online.Build.start(testing.allocator, m.db, m.tracker, sql, fixed_25)).?;
        defer build.deinit();
        try testing.expect(!try build.step());
        const plan = try build.cancelPlan(testing.allocator);
        defer testing.allocator.free(plan);
        testing.expect(std.mem.indexOf(u8, plan, "TEMP B-TREE") == null and std.mem.indexOf(u8, plan, "USING PRIMARY KEY (e0=?") != null) catch |err| {
            std.debug.print("{s}: {s}\n", .{ spec.name, plan });
            return err;
        };
    }
}

/// Whether every refusal of `cancelBuild` refuses and writes nothing.
fn cancelRefused(mutation: online.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try uniqueFill(&m, .ipk, 200);
    try m.db.exec("CREATE TABLE t2(id INTEGER PRIMARY KEY, a INT, b TEXT, c REAL)");
    var options = fixed_25;
    options.mutation = mutation;
    {
        const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options)).?;
        defer build.deinit();
        for (0..3) |_| try testing.expect(!try build.step());
    }
    const Case = struct {
        fn refused(cm: *Conn, opts: online.Options, name: []const u8, expected: anyerror) !bool {
            var buf: [4096]u8 = undefined;
            const was = try resumeState(cm, &buf);
            if (online.Build.cancelBuild(testing.allocator, cm.db, cm.tracker, name, opts)) |b| {
                // Accepted: run it, so that what it writes shows.
                defer b.deinit();
                b.run() catch {};
                return false;
            } else |err| if (err != expected) return err;
            var now_buf: [4096]u8 = undefined;
            try testing.expectEqualStrings(was, try resumeState(cm, &now_buf));
            return true;
        }
    };
    // No build of that name; an open transaction.
    if (!try Case.refused(&m, options, "iy", error.InvalidArgument)) return false;
    try m.db.exec("begin");
    if (!try Case.refused(&m, options, "ix", error.ObjectTransactionActive)) return false;
    try m.db.exec("rollback");
    // A building coverage it does not write.
    const stored = try indexSql(testing.allocator, m.db, "main", "ix");
    defer testing.allocator.free(stored);
    {
        const damaged = try std.mem.replaceOwned(u8, testing.allocator, stored, " OR ", " OR  ");
        defer testing.allocator.free(damaged);
        try setIxSql(&m, damaged);
        if (!try Case.refused(&m, options, "ix", error.IndexChanged)) return false;
        try setIxSql(&m, stored);
    }
    // The row's table is not its target's.
    try m.db.exec("update _zova_index_builds set table_name = 't2'");
    if (!try Case.refused(&m, options, "ix", error.IndexChanged)) return false;
    try m.db.exec("update _zova_index_builds set table_name = 't'");
    // A renamed table: no stale row.
    try m.db.exec("alter table t rename to u");
    if (!try Case.refused(&m, options, "ix", error.IndexChanged)) return false;
    try m.db.exec("alter table u rename to t");
    try setIxSql(&m, stored);
    // A unique target's undeclared complete statement in `finishing`.
    {
        try m.db.exec("update _zova_index_builds set phase = 'finishing', target_sql = 'CREATE UNIQUE INDEX ix ON t(b COLLATE NOCASE DESC, a, c DESC)'");
        try setIxSql(&m, ix_sql);
        if (!try Case.refused(&m, options, "ix", error.IndexChanged)) return false;
        try setIxSql(&m, stored);
        try m.db.exec("update _zova_index_builds set phase = 'building', target_sql = '" ++ ix_sql ++ "'");
    }
    // An index of that name on another table.
    {
        try m.db.exec("alter table t rename to u");
        try m.db.exec("alter table t2 rename to t");
        if (!try Case.refused(&m, options, "ix", error.IndexChanged)) return false;
        try m.db.exec("alter table t rename to t2");
        try m.db.exec("alter table u rename to t");
        // SQLite quotes the renamed table in the index's statement.
        try setIxSql(&m, stored);
    }
    // A cancellation, past its first transaction: `finishing` with a
    // coverage, the consumer released.
    {
        const build = try online.Build.cancelBuild(testing.allocator, m.db, m.tracker, "ix", options);
        defer build.deinit();
        try testing.expect(!try build.step());
    }
    const cancelling = try indexSql(testing.allocator, m.db, "main", "ix");
    defer testing.allocator.free(cancelling);
    try testing.expect(!std.mem.eql(u8, cancelling, stored));
    {
        const damaged = try std.mem.replaceOwned(u8, testing.allocator, cancelling, " OR ", " OR  ");
        defer testing.allocator.free(damaged);
        try setIxSql(&m, damaged);
        if (!try Case.refused(&m, options, "ix", error.IndexChanged)) return false;
        try setIxSql(&m, cancelling);
    }
    // The consumer registered again.
    {
        const id = try m.int("select tracking_id from _zova_index_builds", .{});
        _ = try m.tracker.register(id, "_zova_index_build:ix", .{}, 0);
        if (!try Case.refused(&m, options, "ix", error.IndexChanged)) return false;
        try m.tracker.unregister(id, "_zova_index_build:ix");
    }
    // And resume refuses the cancellation.
    if (online.Build.resumeBuild(testing.allocator, m.db, m.tracker, "ix", options)) |b| {
        b.deinit();
        return false;
    } else |err| if (err != error.IndexChanged) return err;
    // Recognized, it ends.
    const build = try online.Build.cancelBuild(testing.allocator, m.db, m.tracker, "ix", options);
    defer build.deinit();
    try build.run();
    return try integrityOk(m.db) and try m.int("select count(*) from sqlite_schema where name = 'ix'", .{}) == 0;
}

test "online index: cancellation refuses a state it did not write, and writes nothing" {
    try testing.expect(try cancelRefused(.none));
}

// A stale row (the drop committed, the cleanup did not): the cancellation
// only cleans up.
test "online index: a cancellation after the drop only cleans up" {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try uniqueFill(&m, .ipk, 100);
    {
        const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, fixed_25)).?;
        defer build.deinit();
        try testing.expect(!try build.step());
    }
    const id = try m.tracker.idOf("t");
    try m.tracker.unregister(id, "_zova_index_build:ix");
    try m.db.exec("update _zova_index_builds set phase = 'finishing'");
    try m.db.exec("drop index ix");
    const build = try online.Build.cancelBuild(testing.allocator, m.db, m.tracker, "ix", fixed_25);
    defer build.deinit();
    try testing.expect(try build.step());
    try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from _zova_index_builds", .{}));
    try testing.expectError(error.NotTracked, m.tracker.idOf("t"));
}

/// A cancellation stopped with the table renamed: refused, or under
/// `cancel-stale-by-table` the row is deleted and the index stays.
fn renamedCancelRefused(mutation: online.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try uniqueFill(&m, .ipk, 100);
    var options = fixed_25;
    options.mutation = mutation;
    {
        const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options)).?;
        defer build.deinit();
        try testing.expect(!try build.step());
    }
    try m.db.exec("alter table t rename to u");
    if (online.Build.cancelBuild(testing.allocator, m.db, m.tracker, "ix", options)) |b| {
        defer b.deinit();
        b.run() catch {};
    } else |err| if (err != error.IndexChanged) return err;
    return try m.int("select count(*) from _zova_index_builds", .{}) == 1;
}

/// A cancellation's first transaction, killed: resume must not take the
/// complete index for a finished build.
fn firstBatchCounts(mutation: online.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try uniqueFill(&m, .ipk, 100);
    var options = fixed_25;
    options.mutation = mutation;
    {
        const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, options)).?;
        defer build.deinit();
        try build.run();
    }
    try killedFinishing(&m, false);
    {
        const build = try online.Build.cancelBuild(testing.allocator, m.db, m.tracker, "ix", options);
        defer build.deinit();
        try testing.expect(!try build.step());
    }
    if (online.Build.resumeBuild(testing.allocator, m.db, m.tracker, "ix", options)) |b| {
        b.deinit();
        return false;
    } else |err| if (err != error.IndexChanged) return err;
    return true;
}

/// Whether a running build's cancellation starts at `initial_batch`: the
/// build first grows its batch past twice that, then is cancelled; the
/// first cancellation batch must target `initial_batch` (#417, G4 on CWAL).
fn cancelStartsAtInitialBatch(mutation: online.Mutation) !bool {
    var m = try Conn.memory();
    defer m.deinit();
    try m.db.exec(ddl(specs[0].shape));
    var w: Workload = .{ .rng = .init(11), .shape = specs[0].shape, .rows = 2000 };
    try w.fill(&m);
    // A budget no batch here reaches: each batch grows by a quarter.
    const options: online.Options = .{ .initial_batch = 20, .min_batch = 1, .max_batch = 100_000, .batch_budget_us = 60_000_000, .max_duty_percent = 100, .mutation = mutation };
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX ix ON t(" ++ specs[0].cols ++ ")", options)).?;
    defer build.deinit();
    while (build.batch <= 2 * options.initial_batch) try testing.expect(!try build.step());
    try build.cancel();
    try testing.expect(!try build.step());
    try testing.expectEqual(@as(u64, 1), build.stats.cancel_batches);
    try testing.expect(try integrityOk(m.db));
    return build.last.target == options.initial_batch and build.last.entries == options.initial_batch;
}

test "online index: a running build's cancellation starts at the initial batch size" {
    try testing.expect(try cancelStartsAtInitialBatch(.none));
}

test "online index: cancel mutations are detected" {
    expecting_failure = true;
    defer expecting_failure = false;
    for ([_]online.Mutation{ .cancel_bound_not_lowered, .cancel_deletes_below_bound }) |mutation| {
        const detected = if (cancelCase(specs[0], .{ .mutation = mutation, .rows = 200, .batch = 10 })) |ok| !ok else |_| true;
        testing.expect(detected) catch |err| {
            std.debug.print("mutation {s} not detected\n", .{@tagName(mutation)});
            return err;
        };
    }
    // The first batch dropping a complete index: one batch, no entry
    // deleted in bounded batches.
    try testing.expect(!try cancelCase(specs[0], .{ .at = .complete, .mutation = .cancel_drop_nonempty, .rows = 200 }));
    try testing.expect(try firstBatchCounts(.none));
    try testing.expect(!try firstBatchCounts(.cancel_first_batch_skipped));
    for ([_]online.Mutation{ .cancel_skips_byte_check, .cancel_finishing_full_accepted, .cancel_consumer_unchecked, .row_identity_unchecked, .resume_skips_byte_check, .cancel_stale_by_table }) |mutation| {
        const detected = if (cancelRefused(mutation)) |ok| !ok else |_| true;
        testing.expect(detected) catch |err| {
            std.debug.print("mutation {s} not detected\n", .{@tagName(mutation)});
            return err;
        };
    }
    try testing.expect(try renamedCancelRefused(.none));
    try testing.expect(!try renamedCancelRefused(.cancel_stale_by_table));
    try testing.expect(!try declaredCancelled(unique_specs[0], .cancel_first_batch_skipped));
    try testing.expect(!try cancelStartsAtInitialBatch(.cancel_inherits_batch));
}

test "online index: on CWAL, a cancellation under another handle's writes, killed and cancelled again" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Spec{ specs[0], specs[2], specs[6] }) |spec| {
        var w: Workload = .{ .rng = .init(23), .shape = spec.shape, .rows = 300 };
        var s: CwalSet = undefined;
        try s.init(spec.shape, &w);
        defer s.deinit();
        var m = s.conn();
        var wc = s.writerConn();
        var sql_buf: [512]u8 = undefined;
        const sql = try std.fmt.bufPrint(&sql_buf, "CREATE INDEX ix ON t({s}){s}{s}", .{ spec.cols, if (spec.where != null) " WHERE " else "", spec.where orelse "" });
        {
            const build = (try online.Build.start(testing.allocator, m.db, m.tracker, sql, fixed_25)).?;
            defer build.deinit();
            for (0..4) |_| {
                try w.burst(&wc, 8);
                try testing.expect(!try build.step());
            }
        }
        var current: ?*online.Build = try online.Build.cancelBuild(testing.allocator, m.db, m.tracker, "ix", fixed_25);
        defer if (current) |b| b.deinit();
        var steps: usize = 0;
        while (true) : (steps += 1) {
            if (steps > 1000) return error.TooManySteps;
            if (steps % 2 == 1) {
                current.?.deinit();
                current = null;
                try w.burst(&wc, 8);
                current = try online.Build.cancelBuild(testing.allocator, m.db, m.tracker, "ix", fixed_25);
            }
            try w.burst(&wc, 8);
            if (try current.?.step()) break;
            try testing.expect(try integrityOk(m.db));
        }
        try testing.expect(try integrityOk(m.db));
        try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from sqlite_schema where name = 'ix'", .{}));
        try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from _zova_index_builds", .{}));
    }
}

test "online index: on CWAL, a prepare held on main makes a cancellation batch Busy at once" {
    if (!cwal_set.available) return error.SkipZigTest;
    var w: Workload = .{ .rng = .init(24), .shape = .ipk, .rows = 300 };
    var s: CwalSet = undefined;
    try s.init(.ipk, &w);
    defer s.deinit();
    var m = s.conn();
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, fixed_25)).?;
    defer build.deinit();
    for (0..3) |_| try testing.expect(!try build.step());
    try build.cancel();
    try testing.expect(!try build.step());

    // A prepare holding the store member: the batches go on.
    const on_store: zova.PreparedXid = @splat(0x43);
    try s.writer.beginPreparable(.{ .writes = &.{CwalSet.store_member} });
    try s.writer.putVector("v", "b", .{ .f32 = &.{ 3, 4 } });
    _ = try s.writer.prepareTransaction(on_store);
    try testing.expect(!try build.step());

    // A prepare holding main: refused at once, nothing written.
    const on_main: zova.PreparedXid = @splat(0x44);
    try s.preparer.beginPreparable(.{ .writes = &.{.main} });
    try s.preparer.exec("INSERT INTO t(id, a, b, c) VALUES (100000, 1, 'zz', 0.5)");
    _ = try s.preparer.prepareTransaction(on_main);
    var before_buf: [4096]u8 = undefined;
    const before = try resumeState(&m, &before_buf);
    const t0 = nowNs();
    try testing.expectError(error.Busy, build.step());
    try testing.expect(nowNs() - t0 < std.time.ns_per_s);
    var after_buf: [4096]u8 = undefined;
    try testing.expectEqualStrings(before, try resumeState(&m, &after_buf));
    try testing.expect(try integrityOk(m.db));

    try testing.expect((try s.db.resolvePrepared(on_main, .commit)).recorded);
    try testing.expect((try s.db.resolvePrepared(on_store, .commit)).recorded);
    try build.run();
    try testing.expect(try integrityOk(m.db));
    try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from sqlite_schema where name = 'ix'", .{}));
}

// ------------------------------------------------------------ main only

/// Every object, build row and consumer of the set, and the store's
/// objects: what a refused non-main build must leave as it was.
fn setState(m: *Conn, schema: []const u8) ![]u8 {
    var buf: [1024]u8 = undefined;
    var stmt = try m.db.prepare(try std.fmt.bufPrintSentinel(&buf,
        \\select coalesce((select group_concat(type || ' ' || name || ' ' || coalesce(sql, ''), '|') from (select * from main.sqlite_schema order by name)), '')
        \\  || '#' || coalesce((select group_concat(type || ' ' || name || ' ' || coalesce(sql, ''), '|') from (select * from "{s}".sqlite_schema order by name)), '')
        \\  || '#' || coalesce((select group_concat(name || ',' || table_name || ',' || phase || ',' || batches) from main._zova_index_builds), '')
        \\  || '#' || coalesce((select group_concat(id || ',' || name || ',' || pos) from main._zova_ct_consumers), '')
        \\  || '#' || (select count(*) from "{s}".u)
    , .{ schema, schema }, 0));
    defer stmt.deinit();
    if (try stmt.step() != .row) return error.NoRow;
    return testing.allocator.dupe(u8, stmt.columnText(0));
}

/// On a connection with a table `u` in `schema` only (a bound store or an
/// attached database) and the build state in main: true if `start` (the
/// index named or not in that schema) and `resumeBuild` of a row naming
/// `u` refuse with `InvalidArgument` and write nothing; so does
/// `cancelBuild` of that row.
fn nonMainRefused(m: *Conn, schema: []const u8, mutation: online.Mutation) !bool {
    var options = fixed_25;
    options.mutation = mutation;
    const before = try setState(m, schema);
    defer testing.allocator.free(before);
    var sql_buf: [256]u8 = undefined;
    for ([_][]const u8{ "CREATE INDEX ix ON u(a, b)", try std.fmt.bufPrint(&sql_buf, "CREATE INDEX \"{s}\".ix ON u(a, b)", .{schema}) }) |sql| {
        if (online.Build.start(testing.allocator, m.db, m.tracker, sql, options)) |b| {
            if (b) |build| {
                defer build.deinit();
                build.run() catch {};
            }
            return false;
        } else |err| if (err != error.InvalidArgument) return false;
        const now = try setState(m, schema);
        defer testing.allocator.free(now);
        if (!std.mem.eql(u8, before, now)) return false;
    }
    // A row naming `u`, as no start writes it, with its index there.
    if (online.Build.resumeBuild(testing.allocator, m.db, m.tracker, "iu", options)) |b| {
        defer b.deinit();
        b.run() catch {};
        return false;
    } else |err| if (err != error.InvalidArgument) return false;
    {
        const now = try setState(m, schema);
        defer testing.allocator.free(now);
        if (!std.mem.eql(u8, before, now)) return false;
    }
    // Nor cancelled: its row is not cleaned up as stale.
    if (online.Build.cancelBuild(testing.allocator, m.db, m.tracker, "iu", options)) |b| {
        defer b.deinit();
        b.run() catch {};
        return false;
    } else |err| if (err != error.InvalidArgument) return false;
    const now = try setState(m, schema);
    defer testing.allocator.free(now);
    return std.mem.eql(u8, before, now);
}

/// `u` in `schema` with rows, the build state table in main with a row
/// of a build of `iu` on it, and `iu` on `u` with the coverage `0`; main's
/// `t` tracked.
fn nonMainSetup(m: *Conn, schema: []const u8) !void {
    try m.execf("CREATE TABLE \"{s}\".u(id INTEGER PRIMARY KEY, a INT, b TEXT)", .{schema});
    try m.execf("INSERT INTO \"{s}\".u(a, b) WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n WHERE x < 100) SELECT x % 7, 'b' || x FROM n", .{schema});
    try m.execf("CREATE INDEX \"{s}\".iu ON u(a) WHERE 0", .{schema});
    // Main's own table tracked: the tracking catalog exists.
    _ = try m.tracker.track("t", .{ .keys = 1 << 30, .bytes = 1 << 40 });
    try m.db.exec(online.builds_schema_sql);
    try m.db.exec("insert into _zova_index_builds values ('iu', 'u', 1, 0, 'building', 'CREATE INDEX iu ON u(a)', 0, 1)");
}

test "online index: a table outside main is refused on an attached database, writing nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/main.db", .{tmp.sub_path[0..]}, 0);
    var m = try Conn.file(path);
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try m.execf("ATTACH '.zig-cache/tmp/{s}/other.db' AS aux", .{tmp.sub_path[0..]});
    try nonMainSetup(&m, "aux");
    expecting_failure = true;
    defer expecting_failure = false;
    try testing.expect(try nonMainRefused(&m, "aux", .none));
    try testing.expect(!try nonMainRefused(&m, "aux", .non_main_allowed));
}

test "online index: on CWAL, a table in a bound store is refused, writing nothing" {
    if (!cwal_set.available) return error.SkipZigTest;
    var w: Workload = .{ .rng = .init(25), .shape = .ipk, .rows = 50 };
    var s: CwalSet = undefined;
    try s.init(.ipk, &w);
    defer s.deinit();
    var m = s.conn();
    try nonMainSetup(&m, "vector_store");
    expecting_failure = true;
    defer expecting_failure = false;
    try testing.expect(try nonMainRefused(&m, "vector_store", .none));
    try testing.expect(!try nonMainRefused(&m, "vector_store", .non_main_allowed));
    // A main table of the set still builds.
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, ix_sql, fixed_25)).?;
    defer build.deinit();
    try build.run();
    try testing.expect(try equalsCopy(&m, specs[0]));
}

/// `cancelBuild` alone of a row naming `u` in an attached database: true
/// if it refuses with `InvalidArgument` and the row stays (under
/// `non-main-allowed` the row goes as stale).
fn nonMainCancelRefused(mutation: online.Mutation) !bool {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/main.db", .{tmp.sub_path[0..]}, 0);
    var m = try Conn.file(path);
    defer m.deinit();
    try m.db.exec(ddl(.ipk));
    try m.execf("ATTACH '.zig-cache/tmp/{s}/other.db' AS aux", .{tmp.sub_path[0..]});
    try nonMainSetup(&m, "aux");
    var options = fixed_25;
    options.mutation = mutation;
    if (online.Build.cancelBuild(testing.allocator, m.db, m.tracker, "iu", options)) |b| {
        defer b.deinit();
        b.run() catch {};
    } else |err| if (err != error.InvalidArgument) return err;
    return try m.int("select count(*) from _zova_index_builds where name = 'iu'", .{}) == 1;
}

test "online index: a cancellation of a row naming a table outside main is refused" {
    try testing.expect(try nonMainCancelRefused(.none));
    try testing.expect(!try nonMainCancelRefused(.non_main_allowed));
}

// ------------------------------------------------------------ replication

/// A replication-enabled CWAL set (main with `t` of `shape`, vector store
/// `vec`) filled by `w`, and a standby created from its bootstrap.
const ReplSet = struct {
    tmp: std.testing.TmpDir,
    set: export_fx.Set = .{},
    db: zova.Database = undefined,
    standby: replication.Standby = undefined,

    fn init(r: *ReplSet, shape: Shape, w: *Workload) !void {
        r.* = .{ .tmp = testing.tmpDir(.{}) };
        errdefer r.tmp.cleanup();
        const sub = r.tmp.sub_path[0..];
        r.set.main = try testingDbPath(&r.set.buffers[0], sub, "main.zova");
        r.set.store = try testingDbPath(&r.set.buffers[1], sub, "vec.zova");
        r.set.bootstrap = try testingDbPath(&r.set.buffers[2], sub, "bootstrap");
        r.set.standby = try testingDbPath(&r.set.buffers[3], sub, "standby.zova");
        {
            var db = try zova.Database.create(r.set.main);
            defer db.deinit();
            try db.exec(ddl(shape));
            try zova.createVectorStore(r.set.store);
            try db.bindNamedStore(.vector, "vec", r.set.store);
            const view = try (try db.storeView(.vector, "vec")).vectors();
            try view.createVectorCollection("vec", .{ .dimensions = 2, .metric = .l2 });
            try db.enableReplication(.{});
        }
        r.db = try export_fx.open(r.set.main);
        errdefer r.db.deinit();
        var m = r.conn();
        try w.fill(&m);
        _ = try r.db.exportBootstrap(r.set.bootstrap, null);
        try replication.Standby.create(r.set.standby, r.set.bootstrap);
        r.standby = try replication.Standby.open(testing.allocator, r.set.standby);
    }

    fn deinit(r: *ReplSet) void {
        r.standby.close();
        r.db.deinit();
        r.tmp.cleanup();
    }

    fn conn(r: *ReplSet) Conn {
        return .{ .db = &r.db.sqlite_db, .tracker = r.db.tracker.? };
    }

    /// Cut, ship every envelope to the standby and apply them; then a
    /// read-only open of the standby reads index `ix` as the source does:
    /// its catalog row (the coverage) and its entries in order, and its
    /// integrity_check passes.
    fn shipAndCompare(r: *ReplSet) !void {
        const a = testing.allocator;
        _ = try export_fx.cut(&r.db);
        try export_fx.follow(&r.db, &r.standby);
        var reader = try zova.Database.openWithOptions(r.set.standby, .{ .read_only = true });
        defer reader.deinit();
        try testing.expect(try integrityOk(&reader.sqlite_db));
        var m = r.conn();
        const exists = try m.int("select count(*) from sqlite_schema where name = 'ix'", .{});
        var rm: Conn = .{ .db = &reader.sqlite_db, .tracker = undefined };
        try testing.expectEqual(exists, try rm.int("select count(*) from sqlite_schema where name = 'ix'", .{}));
        if (exists == 0) return;
        const want_sql = try indexSql(a, m.db, "main", "ix");
        defer a.free(want_sql);
        const got_sql = try indexSql(a, rm.db, "main", "ix");
        defer a.free(got_sql);
        try testing.expectEqualStrings(want_sql, got_sql);
        const want = try dumpIndex(a, m.db, "main", "ix");
        defer a.free(want.text);
        const got = try dumpIndex(a, rm.db, "main", "ix");
        defer a.free(got.text);
        try testing.expectEqual(want.count, got.count);
        try testing.expectEqualStrings(want.text, got.text);
    }
};

test "online index: on a replication-enabled set, the standby replays every batch and cancellation to the source's index" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Spec{ specs[0], specs[6] }, 0..) |spec, i| {
        for ([_]bool{ false, true }) |cancel| {
            var w: Workload = .{ .rng = .init(31 + i), .shape = spec.shape, .rows = 300 };
            var r: ReplSet = undefined;
            try r.init(spec.shape, &w);
            defer r.deinit();
            var m = r.conn();
            var buf: [512]u8 = undefined;
            const sql = try std.fmt.bufPrint(&buf, "CREATE INDEX ix ON t({s}){s}{s}", .{ spec.cols, if (spec.where != null) " WHERE " else "", spec.where orelse "" });
            const build = (try online.Build.start(testing.allocator, m.db, m.tracker, sql, fixed_25)).?;
            defer build.deinit();
            try r.shipAndCompare();
            var steps: usize = 0;
            while (true) : (steps += 1) {
                if (cancel and steps == 6) try build.cancel();
                try w.burst(&m, 3);
                const done = try build.step();
                try r.shipAndCompare();
                if (done) break;
            }
            if (cancel) {
                try testing.expectEqual(@as(i64, 0), try m.int("select count(*) from sqlite_schema where name = 'ix'", .{}));
            } else {
                try testing.expect(try equalsCopy(&m, spec));
                // The copy oracle's table is gone again: one more cut.
                try r.shipAndCompare();
            }
        }
    }
}

test "online index: on a replication-enabled set, the standby replays a unique build's declaration" {
    if (!cwal_set.available) return error.SkipZigTest;
    const u = unique_specs[0];
    var w: Workload = .{ .rng = .init(35), .shape = u.spec.shape, .rows = 0 };
    var r: ReplSet = undefined;
    try r.init(u.spec.shape, &w);
    defer r.deinit();
    var m = r.conn();
    try uniqueFill(&m, u.spec.shape, 200);
    var buf: [512]u8 = undefined;
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, try uniqueSql(&buf, u.spec), fixed_25)).?;
    defer build.deinit();
    var steps: u32 = 0;
    while (true) : (steps += 1) {
        try touch(&m, u.spec.shape, 1 + steps * 7 % 150, 1 + steps * 7 % 150 + 30);
        const done = try build.step();
        try r.shipAndCompare();
        if (done) break;
    }
    var sql_buf: [512]u8 = undefined;
    const stored = try indexSql(testing.allocator, m.db, "main", "ix");
    defer testing.allocator.free(stored);
    try testing.expectEqualStrings(try uniqueSql(&sql_buf, u.spec), stored);
}
