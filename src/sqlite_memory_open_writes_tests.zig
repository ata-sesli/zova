//! A failed allocation in SQLite while writes are open or running (#841,
//! #859): each allocation of a call fails once, beside two open writes or in a
//! query of a running write's function. Whoever says that its rows are saved
//! has them saved, the messages that arrive are those of the saved rows, and a
//! transaction that is gone is `Conflict` for everything until `rollback()`. On
//! one file, with a bound store and in memory. The allocator is
//! sqlite_memory_tests.zig's (build.zig: test-sqlite-memory).

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const cwal_set = @import("database/cwal_set.zig");
const test_support = @import("zova_test_support.zig");
const memory = @import("sqlite_memory_tests.zig").memory;

const c = sqlite.c;
const Database = zova.Database;
const testing = std.testing;

const Place = enum { memory, file, store };

/// The database of one place, which each case opens again: creating it for
/// every allocation takes minutes on Windows.
const Files = struct {
    tmp: testing.TmpDir,
    buffer: [std.fs.max_path_bytes]u8 = undefined,
    main: [:0]const u8 = undefined,
    place: Place,

    fn init(self: *Files, place: Place) !void {
        self.* = .{ .tmp = testing.tmpDir(.{}), .place = place };
        errdefer self.tmp.cleanup();
        self.main = try test_support.testingDbPath(&self.buffer, &self.tmp.sub_path, "main.zova");
        if (place == .memory) return;
        var f: Fixture = .{ .main = self.main, .place = place, .db = try Database.create(self.main) };
        defer f.db.deinit();
        if (place == .store) {
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            const store = try test_support.testingDbPath(&buffer, &self.tmp.sub_path, "v.zova");
            try zova.createVectorStore(store);
            try f.db.bindVectorStore(store);
        }
        try f.createTables();
    }

    fn deinit(self: *Files) void {
        self.tmp.cleanup();
    }
};

const Fixture = struct {
    main: [:0]const u8,
    db: Database,
    place: Place,
    /// Another handle, which sees what is in the files.
    reader: ?Database = null,

    fn init(self: *Fixture, files: *const Files) !void {
        const memory_only = files.place == .memory;
        self.* = .{ .main = files.main, .place = files.place, .db = if (memory_only) try Database.createMemory() else try Database.open(files.main) };
        errdefer self.db.deinit();
        if (memory_only) return self.createTables();
        try self.run("delete from a; delete from @b; delete from @h; delete from @log; delete from @s");
    }

    fn createTables(self: *Fixture) !void {
        try self.db.exec("create table a(id integer primary key)");
        try self.db.exec("create trigger ta after insert on a begin select zova_notify('rows', new.id); end");
        try self.run("create table @b(id integer primary key); create trigger @tb after insert on b begin select zova_notify('rows', 100 + new.id); end; create table @h(id integer primary key, r); create table @log(x); create table @s(id integer primary key) strict, without rowid; create trigger @th after insert on h begin insert into log values (new.id); end");
        try self.db.exec("create table big(x); with recursive n(i) as (values(1) union all select i + 1 from n where i < 50) insert into big select zeroblob(3000) from n");
    }

    fn deinit(self: *Fixture) void {
        if (self.reader) |*db| db.deinit();
        self.db.deinit();
    }

    /// The handle that sees what is saved, once the writes have ended.
    fn saved(self: *Fixture) !*Database {
        if (self.place == .memory) return &self.db;
        if (self.reader == null) self.reader = try Database.open(self.main);
        return &self.reader.?;
    }

    /// `@` is the schema of the store's tables.
    fn sql(self: *Fixture, text: []const u8, buffer: *[600]u8) [:0]const u8 {
        var out = std.Io.Writer.fixed(buffer);
        for (text) |byte| if (byte == '@') out.writeAll(if (self.place == .store) "vector_store." else "") catch unreachable else out.writeByte(byte) catch unreachable;
        out.writeByte(0) catch unreachable;
        return buffer[0 .. out.end - 1 :0];
    }

    fn run(self: *Fixture, text: []const u8) !void {
        var buffer: [600]u8 = undefined;
        try self.db.sqlite_db.exec(self.sql(text, &buffer));
    }

    /// The rows `id` in `table`, in the file as another handle reads it.
    fn has(self: *Fixture, table: []const u8, id: i64) !bool {
        const db = try self.saved();
        var text: [100]u8 = undefined;
        var buffer: [600]u8 = undefined;
        var statement = try db.prepare(self.sql(try std.fmt.bufPrint(&text, "select count(*) from {s} where id = {d}", .{ table, id }), &buffer));
        defer statement.finalize() catch {};
        try testing.expectEqual(.row, try statement.step());
        return statement.columnInt64(0) == 1;
    }
};

/// Whether each saved row of `a` and `@b` sent one message, and no other row.
fn messagesMatch(f: *Fixture, sub: *zova.NotificationSubscription) !bool {
    var sent: [200]u8 = @splat(0);
    while (try sub.tryReceive(testing.allocator)) |note| {
        defer @constCast(&note).deinit(testing.allocator);
        sent[try std.fmt.parseInt(usize, note.payload, 10)] += 1;
    }
    const db = try f.saved();
    var buffer: [600]u8 = undefined;
    var saved = try db.prepare(f.sql("select id from a union all select 100 + id from @b", &buffer));
    defer saved.finalize() catch {};
    while (try saved.step() == .row) sent[@intCast(saved.columnInt64(0))] ^= 1;
    return std.mem.allEqual(u8, &sent, 0);
}

const Transaction = enum { none, begin, savepoint };

/// What fails beside the two open writes.
const Event = enum {
    insert_main,
    insert_store,
    release,
    sql_release,
    release_outer,
    sql_release_outer,
    release_unknown,
    sql_release_unknown,
    commit,
    begin,
    begin_immediate,
    sql_begin,
    blob_open,

    fn run(self: Event, f: *Fixture) !void {
        switch (self) {
            .insert_main => try f.db.exec("insert into a values (30)"),
            .insert_store => try f.run("insert into @b values (30)"),
            .release => try f.db.releaseSavepoint("i"),
            .sql_release => try f.db.exec("release i"),
            .release_outer => try f.db.releaseSavepoint("s"),
            .sql_release_outer => try f.db.exec("release s"),
            .release_unknown => try f.db.releaseSavepoint("nosuch"),
            .sql_release_unknown => try f.db.exec("release nosuch"),
            .commit => try f.db.commit(),
            .begin => try f.db.begin(),
            .begin_immediate => try f.db.beginImmediate(),
            .sql_begin => try f.db.exec("begin"),
            .blob_open => {
                var blob = try sqlite.Blob.open(&f.db.sqlite_db, "main", "big", "x", 1);
                try blob.close();
            },
        }
    }

    fn begins(self: Event) bool {
        return self == .begin or self == .begin_immediate or self == .sql_begin;
    }

    fn fits(self: Event, how: Transaction) bool {
        return if (how == .none) !self.endsSomething() else !self.begins();
    }

    fn endsSomething(self: Event) bool {
        return switch (self) {
            .insert_main, .insert_store, .begin, .begin_immediate, .sql_begin, .blob_open => false,
            else => true,
        };
    }
};

fn end(statement: *sqlite.Statement) !void {
    errdefer statement.finalize() catch {};
    while (try statement.step() == .row) {}
    try statement.finalize();
}

fn good(result: anyerror!void) bool {
    return !std.meta.isError(result);
}

const Found = struct { reached: bool, right: bool };

fn besideTwoWrites(files: *const Files, how: Transaction, event: Event, second_first: bool, at: usize) !Found {
    var f: Fixture = undefined;
    try f.init(files);
    defer f.deinit();
    const db = &f.db;
    const place = f.place;
    var sub = try db.listen("rows");
    defer sub.deinit();
    switch (how) {
        .none => {},
        .begin => try db.begin(),
        .savepoint => try db.savepoint("s"),
    }
    if (how != .none) {
        try db.exec("insert into a values (5)");
        try db.savepoint("i");
    }
    var buffer: [600]u8 = undefined;
    var writes = [2]sqlite.Statement{
        try db.prepare("insert into a values (10), (11) returning id"),
        try db.prepare(f.sql("insert into @b values (20), (21) returning id", &buffer)),
    };
    for (&writes) |*write| try testing.expectEqual(.row, try write.step());

    memory.fail(at, .one);
    const result: anyerror!void = event.run(&f);
    const reached = memory.count >= at;
    memory.fail(0, .one);
    // A transaction of the caller that is gone although nobody ended it.
    const lost = how != .none and c.sqlite3_get_autocommit(db.sqlite_db.handle) != 0;
    var ends: [2]anyerror!void = undefined;
    for ([_]usize{ @intFromBool(second_first), @intFromBool(!second_first) }) |i| ends[i] = end(&writes[i]);
    const next: anyerror!void = db.exec("insert into a values (40)");
    const committed: anyerror!void = if (how == .none and !(event.begins() and good(result))) {} else db.commit();
    if (!good(committed)) db.rollback() catch {};
    try db.exec("insert into a values (41)");

    const all = good(committed);
    var right = true;
    if (try f.has("a", 10) != (all and good(ends[0]))) right = false;
    if (try f.has("@b", 20) != (all and good(ends[1]))) right = false;
    // In memory the next statement runs by itself after a lost transaction.
    if (try f.has("a", 40) != ((all or (lost and place == .memory)) and good(next))) right = false;
    if (lost) for (ends) |one| if (good(one)) {
        right = false;
    };
    if (how != .none and try f.has("a", 5) != all) right = false;
    if (try f.has(if (event == .insert_store) "@b" else "a", 30) != (all and (event == .insert_main or event == .insert_store) and good(result))) right = false;
    if (!try f.has("a", 41)) right = false;
    if (!try messagesMatch(&f, &sub)) {
        right = false;
        std.debug.print("the messages are not those of the saved rows\n", .{});
    }
    if (lost and place != .memory) {
        for ([_]anyerror!void{ ends[0], ends[1], next, committed }) |one| {
            if (one) |_| right = false else |err| if (err != error.Conflict) {
                right = false;
            }
        }
        if (event.endsSomething()) if (result) |_| {
            right = false;
        } else |err| if (err != error.NoMemory) {
            right = false;
        };
    }
    if (!right) std.debug.print("{t}, {t}, {t}, the second ends first {}, allocation {d}: {any}, transaction lost {}, the writes {any} and {any}, the next {any}, commit {any}\n", .{ place, how, event, second_first, at, result, lost, ends[0], ends[1], next, committed });
    return .{ .reached = reached, .right = right };
}

fn besideTwoWritesIn(place: Place, transactions: []const Transaction) !void {
    if (place != .memory and !cwal_set.available) return error.SkipZigTest;
    try memory.install();
    var files: Files = undefined;
    try files.init(place);
    defer files.deinit();
    var wrong: usize = 0;
    var all: usize = 0;
    for (transactions) |how| for (std.enums.values(Event)) |event| for ([_]bool{ false, true }) |second_first| {
        if (!event.fits(how)) continue;
        var at: usize = 1;
        while (true) : (at += 1) {
            const found = try besideTwoWrites(&files, how, event, second_first, at);
            if (!found.reached) break;
            all += 1;
            if (!found.right) wrong += 1;
        }
        try testing.expect(at > 1);
    };
    std.debug.print("{d} of {d} are wrong\n", .{ wrong, all });
    try testing.expectEqual(0, wrong);
}

// Several tests, because CI limits the time of each.
test "a failed allocation beside two open writes in memory: whoever loses rows is told" {
    try besideTwoWritesIn(.memory, std.enums.values(Transaction));
}

test "a failed allocation beside two open writes in one file: whoever loses rows is told" {
    try besideTwoWritesIn(.file, std.enums.values(Transaction));
}

test "a failed allocation beside two open writes in a file and a store: whoever loses rows is told" {
    try besideTwoWritesIn(.store, &.{.none});
}

test "a failed allocation beside two open writes in a file and a store, after begin: whoever loses rows is told" {
    try besideTwoWritesIn(.store, &.{.begin});
}

test "a failed allocation beside two open writes in a file and a store, after a savepoint: whoever loses rows is told" {
    try besideTwoWritesIn(.store, &.{.savepoint});
}

/// Allocation `at` of a query fails, which takes the open write with it. Then a
/// column of the write's row is read, whose allocation `column_at` fails.
fn thenReadsColumn(files: *const Files, how: Transaction, reset: bool, at: usize, column_at: usize) !struct { reached: bool, column_reached: bool, right: bool } {
    var f: Fixture = undefined;
    try f.init(files);
    defer f.deinit();
    const db = &f.db;
    if (how == .begin) try db.begin();
    var write = try db.prepare("insert into a values (10), (11), (12) returning id");
    try testing.expectEqual(.row, try write.step());

    memory.fail(at, .one);
    const query: anyerror!void = db.exec("select sum(length(x)) from big");
    const reached = memory.count >= at;
    memory.fail(column_at, .one);
    // A number that is read as text needs memory.
    const text = write.columnText(0);
    const column_reached = column_at != 0 and memory.count >= column_at;
    const read = std.mem.eql(u8, text, "10");
    memory.fail(0, .one);
    const ended: anyerror!void = if (reset) write.finalize() else end(&write);
    const committed: anyerror!void = if (how == .begin) db.commit() else {};
    if (!good(committed)) db.rollback() catch {};
    try db.exec("insert into a values (41)");

    var right = read != column_reached;
    if (try f.has("a", 10) != (good(ended) and good(committed)) or try f.has("a", 10) != try f.has("a", 12)) right = false;
    if (good(query) and !column_reached and !good(ended)) right = false;
    if (how == .begin and !good(ended) and good(committed)) right = false;
    if (!try f.has("a", 41)) right = false;
    if (!right) std.debug.print("{t}, {t}, reset {}, allocation {d}, the column's {d}: the query {any}, the column '{s}', the write {any}, commit {any}\n", .{ f.place, how, reset, at, column_at, query, if (read) "10" else "", ended, committed });
    return .{ .reached = reached, .column_reached = column_reached, .right = right };
}

test "#935: a write that lost its rows says so after a column of its row was read" {
    try memory.install();
    var wrong: usize = 0;
    var all: usize = 0;
    var without_memory: usize = 0;
    for (std.enums.values(Place)) |place| {
        if (place != .memory and !cwal_set.available) continue;
        var files: Files = undefined;
        try files.init(place);
        defer files.deinit();
        for ([_]Transaction{ .none, .begin }) |how| for ([_]bool{ false, true }) |reset| {
            var at: usize = 1;
            while (true) : (at += 1) {
                var column_at: usize = 0;
                const reached = while (true) : (column_at += 1) {
                    const found = try thenReadsColumn(&files, how, reset, at, column_at);
                    all += 1;
                    if (!found.right) wrong += 1;
                    if (found.column_reached) without_memory += 1;
                    if (column_at > 0 and !found.column_reached) break found.reached;
                };
                if (!reached) break;
            }
            try testing.expect(at > 1);
        };
    }
    std.debug.print("{d} of {d} are wrong; the column had no memory in {d}\n", .{ wrong, all, without_memory });
    try testing.expect(without_memory > 0);
    try testing.expectEqual(0, wrong);
}

const reading = struct {
    var db: *Database = undefined;
    var calls: usize = 0;
    var at: usize = 0;
    var reached = false;
    var result: anyerror!void = {};

    fn call(context: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
        calls += 1;
        if (calls == 1) {
            memory.fail(at, .one);
            result = db.exec("select sum(length(x)) from big");
            reached = memory.count >= at;
            memory.fail(0, .one);
        }
        c.sqlite3_result_int(context, 1);
    }
};

/// The table that a write changes.
const Target = enum {
    plain,
    trigger,
    strict,

    fn name(self: Target) []const u8 {
        return switch (self) {
            .plain => "@b",
            .trigger => "@h",
            .strict => "@s",
        };
    }
};

fn ignoreRow(_: ?*anyopaque, _: c_int, _: [*c]const u8, _: [*c]const u8, _: c.sqlite3_int64) callconv(.c) void {}

/// The function of a write hides that its own query ran out of memory. With an
/// update hook, as change tracking has, SQLite looks at more of a statement.
fn inFunction(files: *const Files, transaction: bool, target: Target, hook: bool, at: usize) !Found {
    var f: Fixture = undefined;
    try f.init(files);
    defer f.deinit();
    const db = &f.db;
    const place = f.place;
    if (c.sqlite3_create_function_v2(db.sqlite_db.handle, "f", 0, c.SQLITE_UTF8, null, reading.call, null, null, null) != c.SQLITE_OK) return error.SqliteError;
    if (hook) _ = c.sqlite3_update_hook(db.sqlite_db.handle, ignoreRow, null);
    reading.db = db;
    reading.calls = 0;
    reading.at = at;
    if (transaction) {
        try db.begin();
        try db.exec("insert into a values (5)");
    }
    const result = f.run(switch (target) {
        .plain => "insert into @b values (10), (11 * f()), (12)",
        .trigger => "insert into @h values (10, 1), (11, f()), (12, 1)",
        .strict => "insert into @s values (10 * f()), (11), (12)",
    });
    const alone = place == .memory and transaction and c.sqlite3_get_autocommit(db.sqlite_db.handle) != 0;
    const next: anyerror!void = db.exec("insert into a values (40)");
    const committed: anyerror!void = if (transaction) db.commit() else {};
    if (!good(committed)) db.rollback() catch {};
    try db.exec("insert into a values (41)");
    const all = good(committed);
    // A write that is stopped does not start over.
    var right = reading.calls == 1;
    for ([_]i64{ 10, 11, 12 }) |id| if (try f.has(target.name(), id) != (all and good(result))) {
        right = false;
    };
    // In memory it runs by itself after a lost transaction.
    if (try f.has("a", 40) != ((all or alone) and good(next))) right = false;
    if (transaction and try f.has("a", 5) != all) right = false;
    if (!try f.has("a", 41)) right = false;
    if (!right) std.debug.print("{t}, in a transaction {}, {t}, with a hook {}, allocation {d}: {d} calls, the query {any}, the write {any}, the next {any}, commit {any}\n", .{ place, transaction, target, hook, at, reading.calls, reading.result, result, next, committed });
    return .{ .reached = reading.reached, .right = right };
}

test "#859: a write whose function hides a query without memory is saved, or says that it isn't" {
    try memory.install();
    var wrong: usize = 0;
    var all: usize = 0;
    for (std.enums.values(Place)) |place| {
        if (place != .memory and !cwal_set.available) continue;
        var files: Files = undefined;
        try files.init(place);
        defer files.deinit();
        for ([_]bool{ false, true }) |transaction| for (std.enums.values(Target)) |target| for ([_]bool{ false, true }) |hook| {
            var at: usize = 1;
            while (true) : (at += 1) {
                const found = try inFunction(&files, transaction, target, hook, at);
                if (!found.reached) break;
                all += 1;
                if (!found.right) wrong += 1;
            }
            try testing.expect(at > 1);
        };
    }
    std.debug.print("{d} of {d} are wrong\n", .{ wrong, all });
    try testing.expectEqual(0, wrong);
}
