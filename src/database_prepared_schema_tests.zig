//! A prepare takes its pages back after SQLite has committed them, with the
//! tables they changed. The handle that prepared must not go on with those
//! tables: the next change by another handle gets the same schema cookie, and
//! SQLite would read one table as another (#840).
//! Each case ends with a comparison of that handle with one opened afterwards.
//! Built with CWAL's test hooks (build.zig: test-cwal-membership-2).

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};

const testing = std.testing;
const Database = zova.Database;
const Dir = membership.Dir;

/// The file whose tables change. `one_file`: main, in a set without a store.
const Place = enum { one_file, main, vector, graph };
/// What the prepared transaction changes, and what another handle does later.
const Change = enum { none, create, create_index, drop, drop_index, add_column };
const End = enum { abort, commit, undecided };

const vectors: zova.PreparedMember = .{ .store = .{ .kind = .vector, .name = zova.default_store_name } };
const xid: zova.PreparedXid = @splat(0x84);
/// `other` first: SQLite looks its name up before any transaction begins.
const tables = [_][]const u8{ "other", "mine", "gone", "t" };

const Case = struct {
    place: Place,
    prepared: Change,
    end: End = .abort,
    /// The handle that prepared decides, not the other one.
    own: bool = false,
    later: Change = .create,
    /// The comparison runs in one transaction.
    transaction: bool = false,
    /// The statement kept from before the prepare runs first, not last.
    backwards: bool = false,
    /// The handle writes to a table it knows before it reads any.
    writes: bool = false,
    /// A query of the handle that prepares, open across the prepare. It ends
    /// then, after the decision, or after the later change. Until it ends the
    /// handle reads what was prepared, and loads its tables again.
    query: enum { none, prepare, decision, change } = .none,
    /// The transaction, and so the query, reads every file of the set. Else a
    /// new query beside this one ends in `Conflict`, as after any transaction:
    /// it would see two moments.
    all: bool = false,
    /// A write of the prepare fails (`cwal.fault`).
    fail: [:0]const u8 = "",

    fn schema(case: Case) []const u8 {
        return switch (case.place) {
            .one_file, .main => "main",
            .vector => "vector_store",
            .graph => "graph_store",
        };
    }

    fn member(case: Case) zova.PreparedMember {
        return switch (case.place) {
            .one_file, .main => .main,
            .vector => vectors,
            .graph => .{ .store = .{ .kind = .graph, .name = zova.default_store_name } },
        };
    }

    fn change(case: Case, db: *Database, what: Change, name: []const u8) !void {
        const s = case.schema();
        switch (what) {
            .none => try exec(db, "insert into {s}.t(x) values (50)", .{s}),
            .create => {
                try exec(db, "create table {s}.{s}(x)", .{ s, name });
                try exec(db, "insert into {s}.{s} values (7)", .{ s, name });
            },
            .create_index => try exec(db, "create index {s}.{s}_i on t(x)", .{ s, name }),
            .drop => try exec(db, "drop table {s}.gone", .{s}),
            .drop_index => try exec(db, "drop index {s}.t_i", .{s}),
            .add_column => try exec(db, "alter table {s}.t add column {s}_c default 3", .{ s, name }),
        }
    }

    /// What `db` answers about every table, one line each.
    fn answers(case: Case, db: *Database, kept: *sqlite.Statement, out: *std.Io.Writer) !void {
        const s = case.schema();
        if (case.backwards) try rows(kept, out);
        for (0..tables.len) |i| {
            const table = tables[if (case.backwards) tables.len - 1 - i else i];
            try answer(db, out, "select * from {s}.{s} order by 1", .{ s, table });
            try answer(db, out, "select count(*) from {s}.{s} where x = 7", .{ s, table });
        }
        if (!case.backwards) try rows(kept, out);
        try answer(db, out, "select type, name, rootpage from {s}.sqlite_schema order by 2", .{s});
        try answer(db, out, "select name from pragma_table_info('t', '{s}')", .{s});
        try answer(db, out, "pragma {s}.integrity_check", .{s});
    }

    /// Whether the handle that prepared and a new one agree on every table,
    /// also after a write of the first to each.
    fn right(case: Case, main: [:0]const u8, a: *Database, kept: *sqlite.Statement, ask: [:0]const u8) !bool {
        var buffers: [3][8192]u8 = undefined;
        var texts: [3][]const u8 = undefined;
        if (case.transaction) try a.begin();
        {
            errdefer if (case.transaction) a.rollback() catch {};
            if (case.writes) try exec(a, "insert into {s}.t(x) values (88)", .{case.schema()});
            var out: std.Io.Writer = .fixed(&buffers[0]);
            try case.answers(a, kept, &out);
            texts[0] = out.buffered();
        }
        if (case.transaction) try a.commit();
        var fresh = try membership.openWaiting(main);
        defer fresh.deinit();
        for (texts[1..], buffers[1..], 0..) |*text, *buffer, round| {
            // It writes to each table that a new handle finds.
            if (round == 1 and case.end != .undecided) for (tables) |table| {
                if (!try has(&fresh, case.schema(), table)) continue;
                try exec(a, "insert into {s}.{s}(x) values (99)", .{ case.schema(), table });
                if (try number(&fresh, "select count(*) from {s}.{s} where x = 99", .{ case.schema(), table }) != 1) {
                    if (loud) std.debug.print("{any}: the write to {s} went elsewhere\n", .{ case, table });
                    return false;
                }
            };
            var again = try fresh.sqlite_db.prepare(ask);
            defer again.deinit();
            var out: std.Io.Writer = .fixed(buffer);
            try case.answers(&fresh, &again, &out);
            text.* = out.buffered();
        }
        if (!std.mem.eql(u8, texts[0], texts[1])) {
            if (loud) std.debug.print("{any}\nthe handle that prepared:\n{s}a new one:\n{s}\n", .{ case, texts[0], texts[1] });
            return false;
        }
        // The new handle again, after the writes.
        const intact = std.mem.endsWith(u8, texts[2], "ok,;\n");
        if (!intact and loud) std.debug.print("{any}\nafter its writes:\n{s}\n", .{ case, texts[2] });
        return intact;
    }

    fn expectPrepared(case: Case, db: *Database) !void {
        const rows_of = if (case.prepared == .create) "mine" else "t";
        for (0..2) |_| {
            const found = number(db, "select count(*) from {s}.{s} where x in (7, 50)", .{ case.schema(), rows_of });
            if (case.all or case.place == .one_file) try testing.expectEqual(@as(i64, 1), try found) else try testing.expectError(error.Conflict, found);
        }
        // So no write of the handle can be running when the query ends.
        try testing.expectError(error.Conflict, exec(db, "insert into {s}.t(x) values (60)", .{case.schema()}));
        try testing.expectError(error.Conflict, exec(db, "insert into temp.own values (60)", .{}));
    }

    fn run(case: Case) !bool {
        var d = Dir.init();
        defer d.deinit();
        const main = try d.path("main.zova");
        if (case.place == .one_file) {
            var db = try Database.create(main);
            db.deinit();
        } else try membership.createSet(main, try d.path("vectors.zova"));
        var b = try membership.openWaiting(main);
        defer b.deinit();
        if (case.place == .graph) {
            const graphs = try d.path("graphs.zova");
            try zova.createGraphStore(graphs);
            try b.bindGraphStore(graphs);
        }
        const s = case.schema();
        try exec(&b, "create table {s}.t(x)", .{s});
        try exec(&b, "create index {s}.t_i on t(x)", .{s});
        try exec(&b, "create table {s}.gone(x)", .{s});
        try exec(&b, "insert into {s}.t values (1), (2), (3)", .{s});
        try exec(&b, "insert into {s}.gone values (5)", .{s});

        var a = try membership.openWaiting(main);
        defer a.deinit();
        if (case.query != .none) try exec(&a, "create table temp.own(x)", .{});
        var buf: [128]u8 = undefined;
        var wide: [256]u8 = undefined;
        const ask = try std.fmt.bufPrintSentinel(&buf, "select x from {s}.t order by rowid", .{s}, 0);
        var kept = try a.sqlite_db.prepare(ask);
        defer kept.deinit();
        try testing.expect(try kept.step() == .row);
        try kept.reset();
        var open: ?sqlite.Statement = null;
        defer close(&open);

        const beside_it: []const zova.PreparedMember = if (!case.all) &.{} else if (case.place == .main) &.{vectors} else &.{.main};
        try a.beginPreparable(.{ .writes = &.{case.member()}, .reads = beside_it });
        {
            errdefer if (a.sqlite_db.coordinator() != null) a.rollback() catch {};
            try case.change(&a, case.prepared, "mine");
            if (case.query != .none) open = try started(&a, if (case.all)
                try std.fmt.bufPrintSentinel(&wide, "select x, (select count(*) from main.sqlite_schema), (select count(*) from vector_store.sqlite_schema) from {s}.t order by rowid", .{s}, 0)
            else
                ask);
        }
        if (case.fail.len != 0) membership.setFault(case.fail, "1");
        const vote = a.prepareTransaction(xid);
        // This also ends a mutation.
        if (case.fail.len != 0) membership.setFault("", "");
        if (vote) |_| try testing.expect(case.fail.len == 0) else |err| if (case.fail.len == 0) return err;

        if (case.query == .prepare) close(&open);
        if (case.end != .undecided) {
            if (case.own and case.query == .decision) {
                // Refused while the query is open, whatever it decides.
                for ([_]zova.PreparedDecision{ .abort, .commit }) |decision| try testing.expectError(error.ObjectTransactionActive, a.resolvePrepared(xid, decision));
                try case.expectPrepared(&a);
                close(&open);
            }
            _ = try (if (case.own) &a else &b).resolvePrepared(xid, if (case.end == .commit) .commit else .abort);
            if (open != null and case.query == .decision) {
                try case.expectPrepared(&a);
                close(&open);
            }
            // A commit has dropped it already.
            const again = case.later == case.prepared and (case.later == .drop or case.later == .drop_index);
            if (case.end != .commit or !again) try case.change(&b, case.later, "other");
        }
        if (case.query == .change) {
            try case.expectPrepared(&a);
            close(&open);
        }
        return case.right(main, &a, &kept, ask);
    }
};

/// Print a wrong answer.
var loud = true;

fn exec(db: *Database, comptime sql: []const u8, args: anytype) !void {
    var buf: [256]u8 = undefined;
    try db.exec(try std.fmt.bufPrintSentinel(&buf, sql, args, 0));
}

fn started(db: *Database, sql: [:0]const u8) !sqlite.Statement {
    var statement = try db.sqlite_db.prepare(sql);
    errdefer statement.deinit();
    try testing.expect(try statement.step() == .row);
    return statement;
}

fn close(statement: *?sqlite.Statement) void {
    if (statement.*) |*open| open.deinit();
    statement.* = null;
}

fn number(db: *Database, comptime sql: []const u8, args: anytype) !i64 {
    var buf: [256]u8 = undefined;
    var statement = try started(db, try std.fmt.bufPrintSentinel(&buf, sql, args, 0));
    defer statement.deinit();
    return statement.columnInt64(0);
}

fn has(db: *Database, schema: []const u8, table: []const u8) !bool {
    return try number(db, "select count(*) from {s}.sqlite_schema where name = '{s}'", .{ schema, table }) != 0;
}

/// Every value of every row, or the error.
fn rows(statement: *sqlite.Statement, out: *std.Io.Writer) !void {
    while (true) {
        const step = statement.step() catch |err| {
            try out.print("{s}\n", .{@errorName(err)});
            statement.reset() catch {};
            return;
        };
        if (step == .done) break;
        for (0..@intCast(statement.columnCount())) |i| try out.print("{s},", .{statement.columnText(@intCast(i))});
        try out.writeAll(";");
    }
    try statement.reset();
    try out.writeAll("\n");
}

fn answer(db: *Database, out: *std.Io.Writer, comptime sql: []const u8, args: anytype) !void {
    var buf: [256]u8 = undefined;
    const text = try std.fmt.bufPrintSentinel(&buf, sql, args, 0);
    try out.print("{s}: ", .{text});
    var statement = db.sqlite_db.prepare(text) catch |err| return out.print("{s}\n", .{@errorName(err)});
    defer statement.deinit();
    try rows(&statement, out);
}

const changes = [_]Change{ .create, .create_index, .drop, .drop_index, .add_column };

/// How many of `cases` end with a wrong answer or an error.
fn count(cases: []const Case) !usize {
    var wrong: usize = 0;
    for (cases) |case| {
        const ok = case.run() catch |err| failed: {
            if (loud) std.debug.print("{any}: {s}\n", .{ case, @errorName(err) });
            break :failed false;
        };
        if (!ok) wrong += 1;
    }
    return wrong;
}

/// Every mix of changes, whoever decides. An abort by the other handle in
/// every form, the rest in one each.
fn sweep(place: Place) !void {
    if (!cwal_set.available) return error.SkipZigTest;
    var wrong: usize = 0;
    for (changes) |prepared| {
        for (changes) |later| for ([_]bool{ false, true }) |other| {
            wrong += try count(&.{.{ .place = place, .prepared = prepared, .later = later, .transaction = other, .backwards = other }});
        };
        const base: Case = .{ .place = place, .prepared = prepared };
        var cases: [5]Case = @splat(base);
        cases[0].writes = true;
        cases[1].own = true;
        cases[2].end = .commit;
        cases[3].end = .commit;
        cases[3].own = true;
        cases[4].end = .undecided;
        wrong += try count(&cases);
        // Without the fix this insert is missing from the index.
        var indexed = base;
        indexed.writes = true;
        indexed.later = .create_index;
        wrong += try count(&.{indexed});
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "#840 after a prepare that changed tables of main, the handle has the right ones" {
    try sweep(.main);
}

test "#840 the same in a set with one file" {
    try sweep(.one_file);
}

test "#840 the same in a vector store" {
    try sweep(.vector);
}

test "#840 the same in a graph store" {
    try sweep(.graph);
}

/// SQLite changes no table that a query reads, so these prepare a new table.
fn beside(place: Place, all: bool) [3]Case {
    return .{
        .{ .place = place, .prepared = .create, .query = .prepare, .all = all },
        .{ .place = place, .prepared = .create, .query = .decision, .all = all },
        .{ .place = place, .prepared = .create, .query = .change, .all = all },
    };
}

test "#840 the same with a query open across the prepare" {
    if (!cwal_set.available) return error.SkipZigTest;
    var wrong: usize = 0;
    for ([_]Place{ .one_file, .main, .vector }) |place| for (beside(place, false)) |case| {
        for ([_]Change{ .create, .none }) |prepared| for ([_]End{ .abort, .commit }) |end| {
            var each = case;
            each.prepared = prepared;
            each.end = end;
            for ([_]bool{ false, true }) |own| for ([_]bool{ false, true }) |all| {
                // Its own decision ends the query first, or there is no other
                // file.
                if (own and case.query != .decision or all and place == .one_file) continue;
                each.own = own;
                each.all = all;
                wrong += try count(&.{each});
            };
        };
    };
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "#840 no query opened before the transaction can be open across a prepare" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    try membership.createSet(main, try d.path("vectors.zova"));
    var a = try membership.openWaiting(main);
    defer a.deinit();
    try a.exec("create table t(x)");
    try a.exec("insert into t values (1), (2)");
    var open: ?sqlite.Statement = try started(&a, "select x from t");
    defer close(&open);
    try testing.expectError(error.ObjectTransactionActive, a.beginPreparable(.{ .writes = &.{.main} }));
    close(&open);
    try a.beginPreparable(.{ .writes = &.{.main} });
    try a.rollback();
}

test "#840 the same after a prepare that failed half-way" {
    if (!cwal_set.available) return error.SkipZigTest;
    var wrong: usize = 0;
    for ([_]Place{ .one_file, .main, .vector }) |place| for ([_][:0]const u8{ "prep-sidecar-fsync", "prep-rollback" }) |fail| {
        for ([_]bool{ false, true }) |own| wrong += try count(&.{.{ .place = place, .prepared = .create, .fail = fail, .own = own }});
    };
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "#840 a prepare that changed no table loads none again" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    try membership.createSet(main, try d.path("vectors.zova"));
    var a = try membership.openWaiting(main);
    defer a.deinit();
    try a.exec("create table t(x)");
    var kept = try a.sqlite_db.prepare("select count(*) from t");
    defer kept.deinit();
    for ([_]zova.PreparedDecision{ .abort, .commit }, 1..) |decision, i| {
        const id: zova.PreparedXid = @splat(@intCast(i));
        // The first of each kind prepares Zova's own statements.
        for (0..2) |round| {
            try testing.expect(try kept.step() == .row);
            try kept.reset();
            const stats = &a.cwal_conn.?.stats;
            const before = .{ stats.schema_settles, stats.schema_moves, prepares(&kept) };
            try a.beginPreparable(.{ .writes = &.{.main} });
            try a.exec("insert into t values (1)");
            _ = try a.prepareTransaction(id);
            try testing.expect(!a.cwal_conn.?.schemas_raw);
            try testing.expect(try kept.step() == .row);
            try kept.reset();
            if (round == 1) try testing.expectEqual(before, .{ stats.schema_settles, stats.schema_moves, prepares(&kept) });
            _ = try a.resolvePrepared(id, decision);
            try testing.expect(try a.forgetPrepared(id));
        }
    }
}

fn prepares(statement: *sqlite.Statement) c_int {
    return sqlite.c.sqlite3_stmt_status(statement.handle, sqlite.c.SQLITE_STMTSTATUS_REPREPARE, 0);
}

test "#840 mutations: each part of the fix is needed" {
    if (!cwal_set.available) return error.SkipZigTest;
    loud = false;
    defer loud = true;
    defer cwal.fault.mutate = "";
    for ([_]Place{ .one_file, .main, .vector, .graph }) |place| {
        cwal.fault.mutate = "prepare-keeps-schema";
        for (changes) |prepared| for (changes) |later| {
            // Twice the same leaves the handle right by luck.
            if (prepared == later and later != .create and later != .add_column) continue;
            errdefer std.debug.print("{t}: {t}, then {t}\n", .{ place, prepared, later });
            const case: Case = .{ .place = place, .prepared = prepared, .later = later, .backwards = true, .transaction = true };
            try testing.expectEqual(@as(usize, 1), try count(&.{case}));
        };
        // The handle drops the tables only at its next begin.
        cwal.fault.mutate = "prepare-drops-late";
        try testing.expectEqual(@as(usize, 1), try count(&.{.{ .place = place, .prepared = .create }}));
        if (place == .graph) continue;
        // What it loads again beside the open query counts as final, or is
        // kept when that query ends.
        cwal.fault.mutate = "query-keeps-schema";
        try testing.expect(try count(&beside(place, place != .one_file)) != 0);
        cwal.fault.mutate = "reload-ends-raw,query-keeps-schema";
        const cases = beside(place, place != .one_file);
        try testing.expect(try count(&cases) != 0);
    }
}
