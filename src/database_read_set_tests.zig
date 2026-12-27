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

const c = sqlite.c;
const testing = std.testing;
const Pair = @import("database_cwal_open_statement_tests.zig").Pair;
const setMutation = membership.setMutation;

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

const Case = struct {
    name: []const u8,
    /// Before the `begin`, in it, and after the transaction.
    before: Step = nothing,
    inside: Step = nothing,
    after: Step = nothing,
};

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
    .{ .name = "a blob handle left open", .before = openBlob, .inside = readBlob },
    .{ .name = "a blob handle left open and moved", .before = openBlob, .inside = moveBlob },
};

/// Neither uses the member in the transaction.
const does_not_use = [_]Case{
    .{ .name = "nothing" },
    .{ .name = "a query that ended before", .before = rows("select * from $.x") },
    .{ .name = "a TEMP table", .inside = run("create temp table tc(x)"), .after = run("drop table if exists temp.tc") },
    .{ .name = "the other member", .inside = rows("select * from %.x, %.f") },
    .{ .name = "a query without a table", .inside = rows("select 1") },
};

/// Whether `a`'s commit fails with `Conflict`, although only `b` wrote the
/// member.
fn conflicts(f: *Fixture, case: Case) !bool {
    const a = &f.p.a;
    defer f.close();
    try case.before(f);
    try a.begin();
    errdefer a.rollback() catch {};
    try case.inside(f);
    try f.sql(a, "insert into %.x(b) values (x'05')");
    try f.sql(&f.p.b, "insert into $.x(b) values (x'06')");
    const conflicted = if (a.commit()) |_| false else |err| conflicted: {
        a.rollback() catch {};
        if (err != error.Conflict) {
            std.debug.print("commit after {s} of {s}: {t}\n", .{ case.name, f.used, err });
            break :conflicted false;
        }
        break :conflicted true;
    };
    f.close();
    try case.after(f);
    return conflicted;
}

/// Run `cases` for a member in both roles, main and a store.
fn expectAll(cases: []const Case, expected: bool) !void {
    if (!@import("database/cwal_set.zig").available) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var wrong: usize = 0;
    for ([_][:0]const u8{ store_schema, "main" }) |used| for (cases) |case| {
        f.used = used;
        const got = conflicts(&f, case) catch |err| {
            std.debug.print("{s} of {s}: {t}\n", .{ case.name, used, err });
            return err;
        };
        if (got == expected) continue;
        wrong += 1;
        std.debug.print("{s} of {s}: {s}\n", .{ case.name, used, if (got) "Conflict" else "no Conflict" });
    };
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "#546 a transaction commits beside a writer of a member it did not use" {
    try expectAll(&does_not_use, false);
}

test "#546 a transaction that used a member in any way conflicts with its writer" {
    try expectAll(&uses, true);
}
