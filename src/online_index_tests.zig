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
const Shape = enum {
    /// `id INTEGER PRIMARY KEY`.
    ipk,
    /// A rowid table without a declared key.
    rowid,
    /// WITHOUT ROWID, `PRIMARY KEY(k1 NOCASE, k2 DESC)`.
    without_rowid,
    /// `id INTEGER PRIMARY KEY` with untyped and mixed-type columns.
    mixed,
};

const Spec = struct {
    name: []const u8,
    shape: Shape,
    /// The CREATE INDEX column list and predicate.
    cols: []const u8,
    where: ?[]const u8 = null,
};

const specs = [_]Spec{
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

fn ddl(shape: Shape) [:0]const u8 {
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

const Conn = struct {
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

    fn file(path: [:0]const u8) !Conn {
        const db = try testing.allocator.create(sqlite.Database);
        errdefer testing.allocator.destroy(db);
        db.* = try sqlite.Database.open(path);
        errdefer db.deinit();
        try db.exec("pragma journal_mode = wal");
        const tracker = try Tracker.attach(testing.allocator, db, .own);
        return .{ .db = db, .tracker = tracker };
    }

    fn deinit(m: *Conn) void {
        m.tracker.deinit();
        m.db.deinit();
        testing.allocator.destroy(m.db);
    }

    fn execf(m: *Conn, comptime fmt: []const u8, args: anytype) !void {
        var buf: [4096]u8 = undefined;
        try m.db.exec(try std.fmt.bufPrintSentinel(&buf, fmt, args, 0));
    }

    fn int(m: *Conn, comptime fmt: []const u8, args: anytype) !i64 {
        var buf: [4096]u8 = undefined;
        var stmt = try m.db.prepare(try std.fmt.bufPrintSentinel(&buf, fmt, args, 0));
        defer stmt.deinit();
        if (try stmt.step() != .row) return error.NoRow;
        return stmt.columnInt64(0);
    }
};

/// Set while a test expects checks to fail: no diagnostics then.
var expecting_failure = false;

fn integrityOk(db: *sqlite.Database) !bool {
    var stmt = try db.prepare("pragma integrity_check");
    defer stmt.deinit();
    if (try stmt.step() != .row) return false;
    const ok = std.mem.eql(u8, stmt.columnText(0), "ok");
    if (!ok and !expecting_failure) std.debug.print("integrity_check: {s}\n", .{stmt.columnText(0)});
    return ok;
}

/// The index b-tree of `schema.index` in its own order: entry count and
/// every entry (type, quoted value and bytes of each column).
fn dumpIndex(allocator: std.mem.Allocator, db: *sqlite.Database, schema: [:0]const u8, index: []const u8) !struct { count: i64, text: []u8 } {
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
    try m.execf("CREATE INDEX o.ix ON t({s}){s}{s}", .{ spec.cols, if (spec.where != null) " WHERE " else "", spec.where orelse "" });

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

const Workload = struct {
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

    fn burst(w: *Workload, m: *Conn, count: u32) !void {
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

    fn fill(w: *Workload, m: *Conn) !void {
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
    const build = (try online.Build.start(testing.allocator, m.db, m.tracker, sql, .{
        .initial_batch = sc.batch,
        .min_batch = sc.batch,
        .max_batch = sc.batch,
        .mutation = sc.mutation,
    })).?;
    defer build.deinit();
    var ok = try integrityOk(m.db);
    while (ok) {
        try w.burst(&m, sc.writes);
        ok = try integrityOk(m.db);
        if (!ok) break;
        const done = try build.step();
        ok = try integrityOk(m.db);
        if (done) break;
        if (build.stats.batches > 10_000) return error.TooManyBatches;
    }
    if (!ok) return false;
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
    try testing.expect(build.stats.backlog_entries > 0);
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
    // Deferred uniqueness is I2 (#415).
    try testing.expectError(error.Unsupported, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE UNIQUE INDEX u ON t(a)", .{}));
    try testing.expectError(error.InvalidArgument, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX temp.x ON t(a)", .{}));
    try testing.expectError(error.InvalidArgument, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX x ON nope(a)", .{}));
    try testing.expectError(error.InvalidArgument, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX x ON t(nope)", .{}));
    try testing.expectError(error.InvalidArgument, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX x ON t(random())", .{}));
    try testing.expectError(error.InvalidArgument, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX x ON t(a) WHERE ?1", .{}));
    try testing.expectError(error.InvalidArgument, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX x ON t(a); DROP TABLE t", .{}));
    try testing.expectError(error.InvalidArgument, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX x ON _zova_ct_state(a)", .{}));
    try m.db.exec("begin");
    try testing.expectError(error.InvalidArgument, online.Build.start(testing.allocator, m.db, m.tracker, "CREATE INDEX x ON t(a)", .{}));
    try m.db.exec("rollback");
    try testing.expectEqual(objects, try m.int("select count(*) from sqlite_schema", .{}));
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
const LockHolder = struct {
    path: [:0]const u8,
    hold_ms: i64,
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
        std.Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(h.hold_ms), .clock = .awake }, std.Io.Threaded.global_single_threaded.io()) catch {};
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
};

/// One build step while another connection holds the write lock for
/// `hold_ms`, with the builder connection's busy timeout `timeout_ms`.
/// The build then completes once the lock is free.
fn lockWait(mutation: online.Mutation, hold_ms: i64, timeout_ms: u32) !LockWait {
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

    var holder: LockHolder = .{ .path = path, .hold_ms = hold_ms };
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
    };
    try build.run();
    try testing.expect(try equalsOffline(&m, specs[0]));
    return result;
}

/// Whether the VFS sleeps, which SQLite's default busy handler uses, last
/// about as long as asked: ten 1 ms sleeps within 30 ms. Not on Windows by
/// default, where `Sleep` rounds each one up to the scheduler tick
/// (15.6 ms).
fn preciseSleeps() bool {
    const t0 = nowNs();
    for (0..10) |_| _ = c.sqlite3_sleep(1);
    return nowNs() - t0 < 30 * std.time.ns_per_ms;
}

test "online index: a build waiting for the write lock polls in short steps" {
    const short = try lockWait(.none, 240, 5000);
    try testing.expectEqual(@as(?anyerror, null), short.err);
    try testing.expect(short.after_release_ns < 60 * std.time.ns_per_ms);
    try testing.expectEqual(@as(i64, 5000), short.timeout_ms);
    const default = try lockWait(.busy_default, 240, 5000);
    try testing.expectEqual(@as(?anyerror, null), default.err);
    // SQLite's default handler, past 228 ms of its sleeps, tries again
    // only every 100 ms: a lock freed at 240 ms is taken about 90 ms late.
    // Its schedule counts the sleeps it asks for, so where sleeps round up
    // to a coarse tick, its tries fall elsewhere (on Windows about 265 ms)
    // and this contrast does not hold.
    if (preciseSleeps()) try testing.expect(default.after_release_ns >= 60 * std.time.ns_per_ms);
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
/// it begins to 1 ms before it ends, as the build recorded them: with
/// `pause-in-transaction` it begins when the batch has the lock), and the
/// pause's length.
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
    const pause_at = build.last.pause_at_ns;
    const pause_ns = build.last.pause_ns;
    try testing.expect(pause_at != 0);
    const commits = eager.inside(pause_at + std.time.ns_per_ms, (pause_at + pause_ns) -| std.time.ns_per_ms);
    // Finish without the mutation and without the pause owed. Under
    // `pause-in-transaction` the pause falls inside the batch's lock time,
    // so the next pause owed is 99 times it (`max_duty_percent = 1`): each
    // step that still sees the eager writer's commits pauses 99 times
    // longer than the one before, reaching hours (#470).
    build.options.mutation = .none;
    build.resume_ns = 0;
    while (!try build.step()) {}
    try testing.expect(try integrityOk(m.db));
    return .{ .commits = commits, .pause_ns = pause_ns };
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
        // included: unbounded. Owe at least 100 ms, so the step still
        // pauses once the holder has the lock, and hold the lock 400 ms
        // past the pause and the 50 ms busy timeout.
        const now = nowNs();
        build.resume_ns = @max(build.resume_ns, now + 100 * std.time.ns_per_ms);
        const owed_ms: i64 = @intCast((build.resume_ns - now) / std.time.ns_per_ms + 1);
        var holder: LockHolder = .{ .path = path, .hold_ms = owed_ms + 50 + 400 };
        const thread = try std.Thread.spawn(.{}, LockHolder.run, .{&holder});
        while (!holder.held.load(.acquire)) std.atomic.spinLoopHint();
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
        var db = try zova.Database.createWithOptions(path, .{ .commit_protocol = .plain_wal });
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
    } else |err| return err == error.InvalidArgument;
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
        .{ .mutation = .unique_allowed, .sql = "CREATE UNIQUE INDEX u ON t(a)", .expected = error.Unsupported },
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
