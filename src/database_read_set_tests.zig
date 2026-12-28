//! What a transaction from `begin` counts as read on a CWAL set (#546): its
//! commit checks the members it used, not every member of the set. A member
//! counts when a statement that names it starts, a blob handle is opened on
//! it, or a backup copies it; and every member counts when a statement was
//! still open at the `begin`, or when SQLite does not report its statements.
//! Built with CWAL's test hooks (build.zig: test-cwal-membership-2).

const std = @import("std");
const zova = @import("zova.zig");
const membership = @import("database_cwal_membership_tests.zig");
const sqlite = @import("sqlite.zig");
const plugin = @import("extension_plugin.zig");
const cwal_child = @import("cwal/child.zig");
const test_child = @import("test_child.zig");

const c = sqlite.c;
const testing = std.testing;
const Pair = @import("database_cwal_open_statement_tests.zig").Pair;
const setMutation = membership.setMutation;
const available = @import("database/cwal_set.zig").available;

const store_schema = "vector_store";

/// Handle `a` runs a transaction that uses `used` and writes `other`, while
/// handle `b` writes `used`. Both have a table `x`, an FTS5 table `f` and an
/// R*Tree `g`.
const Fixture = struct {
    p: Pair,
    used: [:0]const u8 = store_schema,
    buf: [512]u8 = undefined,
    query: ?sqlite.Statement = null,
    raw: ?*c.sqlite3_stmt = null,
    blob: ?sqlite.Blob = null,
    backups: usize = 0,

    fn init(self: *Fixture) !void {
        self.* = .{ .p = undefined };
        try self.p.init(true);
        errdefer self.deinit();
        for ([_][:0]const u8{ "main", store_schema }) |schema| {
            self.used = schema;
            try self.sql(&self.p.a, "create table $.x(k integer primary key, b); insert into $.x values (1, x'0102'), (2, x'0304')");
            try self.sql(&self.p.a, "create virtual table $.f using fts5(t); insert into $.f values ('word')");
            try self.sql(&self.p.a, "create virtual table $.g using rtree(id, lo, hi); insert into $.g values (1, 0, 1)");
        }
        self.used = store_schema;
        try self.p.a.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
        try self.p.a.putVector("c", "one", .{ .f32 = &.{ 1, 2 } });
        try self.p.a.kvPut("n", "one", "1");
        // Both handles have loaded every schema.
        try self.p.b.exec("select count(*) from r, v");
    }

    fn deinit(self: *Fixture) void {
        self.p.closeHandles();
        self.p.d.deinit();
    }

    fn other(self: *const Fixture) [:0]const u8 {
        return if (std.mem.eql(u8, self.used, "main")) store_schema else "main";
    }

    /// `$` is the member the transaction uses, `%` the one it writes.
    fn text(self: *Fixture, template: []const u8) ![:0]const u8 {
        var out: std.Io.Writer = .fixed(&self.buf);
        for (template) |char| switch (char) {
            '$' => try out.writeAll(self.used),
            '%' => try out.writeAll(self.other()),
            else => try out.writeByte(char),
        };
        try out.writeByte(0);
        return self.buf[0 .. out.end - 1 :0];
    }

    fn sql(self: *Fixture, db: *zova.Database, template: []const u8) !void {
        try db.sqlite_db.exec(try self.text(template));
    }

    /// A statement whose failure the application sees and goes on.
    fn fails(self: *Fixture, template: []const u8) !void {
        if (self.p.a.sqlite_db.exec(try self.text(template))) |_| return error.TestUnexpectedResult else |_| {}
    }

    /// Run each statement to its end.
    fn all(self: *Fixture, template: []const u8) !void {
        var st = try self.p.a.sqlite_db.prepare(try self.text(template));
        defer st.deinit();
        while (try st.step() == .row) {}
    }

    fn openQuery(self: *Fixture, template: []const u8) !void {
        self.query = try self.p.a.sqlite_db.prepare(try self.text(template));
        try testing.expect(try self.query.?.step() == .row);
    }

    fn openBlob(self: *Fixture) !void {
        self.blob = try sqlite.Blob.open(&self.p.a.sqlite_db, self.used, "x", "b", 1);
    }

    fn close(self: *Fixture) void {
        if (self.query) |*st| st.deinit();
        self.query = null;
        if (self.raw) |st| _ = c.sqlite3_finalize(st);
        self.raw = null;
        if (self.blob) |*blob| blob.close() catch {};
        self.blob = null;
    }
};

const Step = *const fn (f: *Fixture) anyerror!void;

fn nothing(_: *Fixture) !void {}

/// SQL text as a step, run to its end.
fn run(comptime template: []const u8) Step {
    return struct {
        fn step(f: *Fixture) !void {
            try f.sql(&f.p.a, template);
        }
    }.step;
}

fn rows(comptime template: []const u8) Step {
    return struct {
        fn step(f: *Fixture) !void {
            try f.all(template);
        }
    }.step;
}

fn failing(comptime template: []const u8) Step {
    return struct {
        fn step(f: *Fixture) !void {
            try f.fails(template);
        }
    }.step;
}

fn opened(comptime template: []const u8) Step {
    return struct {
        fn step(f: *Fixture) !void {
            try f.openQuery(template);
        }
    }.step;
}

fn finishQuery(f: *Fixture) !void {
    while (try f.query.?.step() == .row) {}
}

fn openBlob(f: *Fixture) !void {
    try f.openBlob();
}

fn readBlob(f: *Fixture) !void {
    var bytes: [2]u8 = undefined;
    try f.blob.?.read(&bytes, 0);
}

fn moveBlob(f: *Fixture) !void {
    try f.blob.?.reopen(2);
    try readBlob(f);
}

fn openAndReadBlob(f: *Fixture) !void {
    try openBlob(f);
    try readBlob(f);
}

fn missingBlob(f: *Fixture) !void {
    if (sqlite.Blob.open(&f.p.a.sqlite_db, f.used, "x", "b", 99)) |_| return error.TestUnexpectedResult else |_| {}
}

fn backup(f: *Fixture) !void {
    var name: [32]u8 = undefined;
    f.backups += 1;
    var copy = try sqlite.Database.open(try f.p.d.path(try std.fmt.bufPrint(&name, "copy-{d}.db", .{f.backups})));
    defer copy.deinit();
    try @import("database/backup.zig").backupSchemaReporting(&f.p.a.sqlite_db, f.used, &copy, null, .main, 0);
}

/// Zova's own reads: a vector in the store, a key in main.
fn zovaRead(f: *Fixture) !void {
    if (std.mem.eql(u8, f.used, "main")) {
        const got = try f.p.a.kvGet(testing.allocator, "n", "one");
        got.deinit(testing.allocator);
    } else try testing.expect(try f.p.a.hasVector("c", "one"));
}

/// A query that raw SQLite calls started.
fn rawQuery(f: *Fixture) !void {
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(f.p.a.sqlite_db.handle, (try f.text("select k from $.x")).ptr, -1, &f.raw, null));
    try testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(f.raw));
}

fn finishRaw(f: *Fixture) !void {
    var rc = c.sqlite3_step(f.raw);
    while (rc == c.SQLITE_ROW) rc = c.sqlite3_step(f.raw);
    try testing.expectEqual(c.SQLITE_DONE, rc);
}

/// A raw write that another handle's transaction refused, and that goes on in
/// the transaction: SQLite resumes it where it stopped.
fn refusedRaw(f: *Fixture) !void {
    try f.p.b.beginImmediate();
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(f.p.a.sqlite_db.handle, (try f.text("insert into %.x(b) select b from $.x")).ptr, -1, &f.raw, null));
    try testing.expectEqual(c.SQLITE_BUSY, c.sqlite3_step(f.raw));
    try f.p.b.rollback();
}

fn neverRun(f: *Fixture) !void {
    var st = try f.p.a.sqlite_db.prepare(try f.text("select * from $.x"));
    st.deinit();
}

const Case = struct {
    name: []const u8,
    /// Before the `begin`, in it, and after the transaction.
    before: Step = nothing,
    inside: Step = nothing,
    after: Step = nothing,
};

/// SQLite starts no savepoint while a write is under way.
fn applies(case: Case, kind: Kind) bool {
    return kind != .savepoint or case.before != &refusedRaw;
}

/// Each uses the member in the transaction.
const uses = [_]Case{
    .{ .name = "a query", .inside = rows("select * from $.x") },
    .{ .name = "a query with no row", .inside = rows("select * from $.x where k = 99") },
    .{ .name = "a query stopped at its first row", .inside = opened("select * from $.x") },
    .{ .name = "a statement that failed", .inside = failing("select json(b) from $.x") },
    .{ .name = "a savepoint that was rolled back", .inside = run("savepoint s; select * from $.x; rollback to s; release s") },
    .{ .name = "a view", .before = run("create temp view tv as select * from $.x"), .inside = rows("select * from tv"), .after = run("drop view tv") },
    .{ .name = "a TEMP trigger", .before = run("create temp trigger tt after insert on %.x begin select count(*) from $.x; end"), .after = run("drop trigger tt") },
    .{ .name = "a copy into TEMP", .inside = run("create temp table tc as select * from $.x"), .after = run("drop table if exists temp.tc") },
    // SQLite reads the new table into its schemas, all of them locked.
    .{ .name = "create temp table", .inside = run("create temp table tc(x)"), .after = run("drop table if exists temp.tc") },
    .{ .name = "sqlite_schema", .inside = rows("select name from $.sqlite_schema") },
    .{ .name = "PRAGMA table_info", .inside = rows("pragma $.table_info(x)") },
    .{ .name = "PRAGMA user_version", .inside = rows("pragma $.user_version") },
    .{ .name = "PRAGMA page_count", .inside = rows("pragma $.page_count") },
    .{ .name = "PRAGMA quick_check", .inside = rows("pragma $.quick_check") },
    .{ .name = "pragma_table_info", .inside = rows("select * from pragma_table_info('x', '$')") },
    .{ .name = "FTS5", .inside = rows("select * from $.f('word')") },
    .{ .name = "FTS5, no row", .inside = rows("select * from $.f('nothing')") },
    .{ .name = "R*Tree", .inside = rows("select * from $.g where lo < 5") },
    .{ .name = "dbstat", .inside = rows("select sum(pgsize) from dbstat('$')") },
    .{ .name = "a function that runs a query", .inside = rows("select call('a select count(*) from $.x')") },
    .{ .name = "a prepared statement, run again", .before = rows("select * from $.x"), .inside = rows("select * from $.x") },
    .{ .name = "a call of Zova", .inside = zovaRead },
    .{ .name = "a blob handle", .inside = openAndReadBlob },
    .{ .name = "a blob handle on a missing row", .inside = missingBlob },
    .{ .name = "a backup", .inside = backup },
    .{ .name = "a query left open", .before = opened("select * from $.x"), .inside = finishQuery },
    .{ .name = "a query of the other member left open", .before = opened("select * from %.x"), .inside = nothing },
    .{ .name = "a PRAGMA left open", .before = opened("pragma $.table_info(x)"), .inside = finishQuery },
    .{ .name = "a raw query left open", .before = rawQuery, .inside = finishRaw },
    .{ .name = "a raw write refused before, that goes on", .before = refusedRaw, .inside = finishRaw },
    .{ .name = "a blob handle left open", .before = openBlob, .inside = readBlob },
    .{ .name = "a blob handle left open and moved", .before = openBlob, .inside = moveBlob },
};

/// Neither uses the member in the transaction.
const does_not_use = [_]Case{
    .{ .name = "nothing" },
    .{ .name = "a query that ended before", .before = rows("select * from $.x") },
    .{ .name = "a TEMP table", .before = run("create temp table tc(x)"), .inside = run("insert into tc values (1); select * from tc"), .after = run("drop table if exists temp.tc") },
    .{ .name = "the other member", .inside = rows("select * from %.x, %.f") },
    .{ .name = "a query without a table", .inside = rows("select 1") },
    .{ .name = "a statement prepared and never run", .inside = neverRun },
    // SQLite leaves such a join out: its rows cannot change the result. That
    // `k` is unique is a matter of the schema.
    .{ .name = "a left join that no result needs", .inside = rows("select p.k from %.x p left join $.x q on q.k = p.k") },
};

/// How `a`'s transaction begins and ends.
const Kind = enum {
    begin,
    savepoint,
    /// `begin`, after the same steps in a transaction that was rolled back:
    /// SQLite has the pages and the statements already.
    again,

    fn start(kind: Kind, db: *zova.Database) !void {
        if (kind == .savepoint) try db.sqlite_db.exec("savepoint outside") else try db.begin();
    }

    fn end(kind: Kind, db: *zova.Database) !void {
        if (kind == .savepoint) try db.sqlite_db.exec("release outside") else try db.commit();
    }
};

/// Whether `a`'s commit fails with `Conflict`, although only `b` wrote the
/// member.
fn conflicts(f: *Fixture, case: Case, kind: Kind) !bool {
    const a = &f.p.a;
    defer f.close();
    if (kind == .again) {
        try case.before(f);
        try a.begin();
        case.inside(f) catch |err| {
            a.rollback() catch {};
            return err;
        };
        try a.rollback();
        f.close();
        try case.after(f);
    }
    try case.before(f);
    try kind.start(a);
    errdefer a.rollback() catch {};
    try case.inside(f);
    try f.sql(a, "insert into %.x(b) values (x'05')");
    try f.sql(&f.p.b, "insert into $.x(b) values (x'06')");
    const conflicted = if (kind.end(a)) |_| false else |err| conflicted: {
        a.rollback() catch {};
        break :conflicted err == error.Conflict;
    };
    f.close();
    try case.after(f);
    return conflicted;
}

/// How many of `cases` do not end as `expected`, for a member in both roles,
/// main and a store.
fn wrongCases(cases: []const Case, kind: Kind, expected: bool, quiet: bool) !usize {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var wrong: usize = 0;
    for ([_][:0]const u8{ store_schema, "main" }) |used| for (cases) |case| {
        f.used = used;
        if (!applies(case, kind)) continue;
        const got = conflicts(&f, case, kind) catch |err| {
            std.debug.print("{t}: {s} of {s}: {t}\n", .{ kind, case.name, used, err });
            return err;
        };
        if (got == expected) continue;
        wrong += 1;
        if (!quiet) std.debug.print("{t}: {s} of {s}: {s}\n", .{ kind, case.name, used, if (got) "Conflict" else "no Conflict" });
    };
    return wrong;
}

fn expectAll(cases: []const Case, expected: bool) !void {
    if (!available) return error.SkipZigTest;
    var wrong: usize = 0;
    for (std.enums.values(Kind)) |kind| wrong += try wrongCases(cases, kind, expected, false);
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "#546 a transaction commits beside a writer of a member it did not use" {
    try expectAll(&does_not_use, false);
}

test "#546 a transaction that used a member in any way conflicts with its writer" {
    try expectAll(&uses, true);
}

test "#546 a member read for the first time after another handle wrote it" {
    if (!available) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = &f.p.a;
    const total = struct {
        fn total(db: *zova.Database) ![]const u8 {
            return Pair.value(db, "select count(*) from vector_store.x");
        }
    }.total;
    try a.begin();
    try f.p.b.exec("insert into vector_store.x(b) values (x'06')");
    // The rows are those of the begin, so the commit fails.
    try testing.expectEqualStrings("2", try total(a));
    try a.exec("insert into main.x(b) values (x'05')");
    try testing.expectError(error.Conflict, a.commit());
    a.rollback() catch {};
    // Without a write there is nothing to check.
    try a.begin();
    try f.p.b.exec("insert into vector_store.x(b) values (x'06')");
    try testing.expectEqualStrings("3", try total(a));
    try a.commit();
}

test "#546 each part of what counts is needed" {
    if (!available) return error.SkipZigTest;
    defer setMutation("");
    for ([_][:0]const u8{ "trace-missing-trusted", "schema-read-uncounted", "open-statement-uncounted", "occ-no-read-validation" }) |mutation| {
        errdefer std.debug.print("{s}\n", .{mutation});
        setMutation(mutation);
        try testing.expect(try wrongCases(&uses, .begin, true, true) != 0);
    }
    // A SQLite that does not report its statements: every member counts.
    setMutation("no-statement-trace");
    try testing.expectEqual(@as(usize, 0), try wrongCases(&uses, .begin, true, false));
    try testing.expect(try wrongCases(&does_not_use, .begin, false, true) != 0);
}

// ---------------------------------------------------------------------------
// Zova's own calls
// ---------------------------------------------------------------------------

const Set = @import("database_schema_rule_tests.zig").Set;

/// Calls of `a` in a transaction, on a set with a vector and a graph store.
const Call = struct {
    name: []const u8,
    /// The table of the member that the call uses.
    uses: [:0]const u8,
    act: *const fn (db: *zova.Database) anyerror!void,

    var object: zova.ObjectId = undefined;

    fn prepare(set: *Set) !void {
        try set.a.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
        try set.a.putVector("c", "one", .{ .f32 = &.{ 1, 2 } });
        try set.a.createGraph("n");
        for ([_][]const u8{ "a", "b" }) |id| try set.a.putGraphNode(.{ .graph_name = "n", .node_id = id, .kind = "file" });
        try set.a.kvPut("n", "one", "1");
        object = try set.a.putObject("an object");
    }

    fn putVector(db: *zova.Database) !void {
        try db.putVector("c", "two", .{ .f32 = &.{ 3, 4 } });
    }
    fn searchVectors(db: *zova.Database) !void {
        var found = try db.searchVectors(testing.allocator, "c", .{ .f32 = &.{ 1, 2 } }, 1);
        found.deinit(testing.allocator);
    }
    fn deleteVector(db: *zova.Database) !void {
        try db.deleteVector("c", "one");
    }
    fn putNode(db: *zova.Database) !void {
        try db.putGraphNode(.{ .graph_name = "n", .node_id = "c", .kind = "file" });
    }
    fn putEdge(db: *zova.Database) !void {
        try db.putGraphEdge(.{ .graph_name = "n", .from_node_id = "a", .to_node_id = "b", .edge_type = "calls" });
    }
    fn putEdges(db: *zova.Database) !void {
        try db.putGraphEdges(&.{.{ .graph_name = "n", .from_node_id = "b", .to_node_id = "a", .edge_type = "calls" }});
    }
    fn deleteNodes(db: *zova.Database) !void {
        try db.deleteGraphNodes("n", &.{"c"});
    }
    fn deleteVectors(db: *zova.Database) !void {
        try db.deleteVectors("c", &.{"two"});
    }
    fn hasNode(db: *zova.Database) !void {
        try testing.expect(try db.hasGraphNode("n", "a"));
    }
    fn kvPut(db: *zova.Database) !void {
        try db.kvPut("n", "two", "2");
    }
    fn kvGet(db: *zova.Database) !void {
        const got = try db.kvGet(testing.allocator, "n", "one");
        got.deinit(testing.allocator);
    }
    fn putObject(db: *zova.Database) !void {
        _ = try db.putObject("another object");
    }
    fn readObject(db: *zova.Database) !void {
        var reader = try db.objectReader(object);
        defer reader.deinit();
        var bytes: [32]u8 = undefined;
        while (try reader.read(&bytes) != 0) {}
    }
    /// What the query service of the plugin ABI runs.
    fn pluginQuery(db: *zova.Database) !void {
        const sql = "select count(*) from vector_store.v";
        try plugin.executeQuery(testing.allocator, &db.sqlite_db, &.{ .sql = sql, .sql_len = sql.len, .row_limit = 1, .byte_limit = 64, .row = ignoreRow });
    }
    fn ignoreRow(_: ?*anyopaque, _: ?[*]const plugin.Value, _: u64) callconv(.c) i32 {
        return 0;
    }
};

const calls = [_]Call{
    .{ .name = "putVector", .uses = "v", .act = Call.putVector },
    .{ .name = "searchVectors", .uses = "v", .act = Call.searchVectors },
    .{ .name = "deleteVector", .uses = "v", .act = Call.deleteVector },
    .{ .name = "putGraphNode", .uses = "g", .act = Call.putNode },
    .{ .name = "putGraphEdge", .uses = "g", .act = Call.putEdge },
    .{ .name = "putGraphEdges", .uses = "g", .act = Call.putEdges },
    .{ .name = "deleteGraphNodes", .uses = "g", .act = Call.deleteNodes },
    .{ .name = "deleteVectors", .uses = "v", .act = Call.deleteVectors },
    .{ .name = "hasGraphNode", .uses = "g", .act = Call.hasNode },
    .{ .name = "kvPut", .uses = "r", .act = Call.kvPut },
    .{ .name = "kvGet", .uses = "r", .act = Call.kvGet },
    .{ .name = "putObject", .uses = "r", .act = Call.putObject },
    .{ .name = "objectReader", .uses = "r", .act = Call.readObject },
    .{ .name = "a plugin's query", .uses = "v", .act = Call.pluginQuery },
};

test "#546 each call of Zova in a transaction counts the member it uses, and no other" {
    if (!available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    try Call.prepare(&set);
    var wrong: usize = 0;
    var buf: [64]u8 = undefined;
    for (calls) |call| for ([_][:0]const u8{ "r", "v", "g" }) |written| {
        errdefer std.debug.print("{s} beside a write of {s}\n", .{ call.name, written });
        // `a` writes the third member, so that it has something to commit.
        const third = for ([_][:0]const u8{ "g", "v", "r" }) |t| {
            if (!std.mem.eql(u8, t, call.uses) and !std.mem.eql(u8, t, written)) break t;
        } else unreachable;
        try set.a.begin();
        try set.b.exec(try std.fmt.bufPrintSentinel(&buf, "insert into {s} values (1)", .{written}, 0));
        const got: ?anyerror = got: {
            call.act(&set.a) catch |err| break :got err;
            set.a.exec(try std.fmt.bufPrintSentinel(&buf, "insert into {s} values (1)", .{third}, 0)) catch |err| break :got err;
            set.a.commit() catch |err| break :got err;
            break :got null;
        };
        if (got != null) set.a.rollback() catch {};
        const expected: ?anyerror = if (std.mem.eql(u8, written, call.uses)) error.Conflict else null;
        if (got == null) for ([_][:0]const u8{ "one", "two" }) |id| {
            if (std.mem.eql(u8, call.uses, "v") and !try set.a.hasVector("c", id)) try set.a.putVector("c", id, .{ .f32 = &.{ 1, 2 } });
        };
        if (std.meta.eql(got, expected)) continue;
        wrong += 1;
        std.debug.print("{s} beside a write of {s}: {any}\n", .{ call.name, written, got });
    };
    try testing.expectEqual(@as(usize, 0), wrong);
}

/// Puts vectors without a pause until its parent has what it wants.
fn vectorWriter(main: [:0]const u8) !void {
    var db = try zova.Database.openWithOptions(main, .{ .busy_timeout_ms = 5000 });
    defer db.deinit();
    var n: u32 = 0;
    const deadline = std.Io.Clock.awake.now(testing.io).addDuration(.fromMilliseconds(1500));
    while (std.Io.Clock.awake.now(testing.io).nanoseconds < deadline.nanoseconds) : (n += 1) {
        try db.putVector("c", "busy", .{ .f32 = &.{ 1, 2 } });
        if (n == 10) try test_child.parent.send("r");
    }
}

test "#546 a transaction on main never fails beside a continuous vector writer" {
    if (!available) return error.SkipZigTest;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    try Call.prepare(&set);
    // Beside checkpoints without a pause, a `begin` can take a while.
    try set.a.setBusyTimeout(5000);
    var writer = try cwal_child.spawn(vectorWriter, .{set.main}, .{});
    var byte: [1]u8 = undefined;
    try writer.receive(&byte);
    var commits: u32 = 0;
    while (writer.running()) : (commits += 1) {
        errdefer std.debug.print("after {d} commits\n", .{commits});
        try set.a.begin();
        try set.a.exec("update r set x = x + 1");
        try set.a.kvPut("n", "one", "2");
        try set.a.commit();
    }
    try testing.expectEqual(cwal_child.Outcome.finished, try cwal_child.outcome(&writer));
    std.debug.print("#546 beside a vector writer: {d} commits, no Conflict\n", .{commits});
    try testing.expect(commits >= 20);
}
