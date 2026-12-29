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

const Fixture = struct {
    tmp: testing.TmpDir,
    buffer: [std.fs.max_path_bytes]u8 = undefined,
    main: [:0]const u8 = undefined,
    db: Database = undefined,
    place: Place,

    fn init(self: *Fixture, place: Place) !void {
        self.* = .{ .tmp = testing.tmpDir(.{}), .place = place };
        errdefer self.tmp.cleanup();
        self.main = try test_support.testingDbPath(&self.buffer, &self.tmp.sub_path, "main.zova");
        self.db = if (place == .memory) try Database.createMemory() else try Database.create(self.main);
        errdefer self.db.deinit();
        if (place == .store) {
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            const store = try test_support.testingDbPath(&buffer, &self.tmp.sub_path, "v.zova");
            try zova.createVectorStore(store);
            try self.db.bindVectorStore(store);
        }
        try self.db.exec("create table a(id integer primary key)");
        try self.db.exec("create trigger ta after insert on a begin select zova_notify('rows', new.id); end");
        try self.run("create table @b(id integer primary key); create trigger @tb after insert on b begin select zova_notify('rows', 100 + new.id); end; create table @h(id integer primary key, r); create table @log(x); create trigger @th after insert on h begin insert into log values (new.id); end");
        try self.db.exec("create table big(x); with recursive n(i) as (values(1) union all select i + 1 from n where i < 50) insert into big select zeroblob(3000) from n");
    }

    fn deinit(self: *Fixture) void {
        self.db.deinit();
        self.tmp.cleanup();
    }

    /// `@` is the schema of the store's tables.
    fn sql(self: *Fixture, text: []const u8, buffer: *[400]u8) [:0]const u8 {
        var out = std.Io.Writer.fixed(buffer);
        for (text) |byte| if (byte == '@') out.writeAll(if (self.place == .store) "vector_store." else "") catch unreachable else out.writeByte(byte) catch unreachable;
        out.writeByte(0) catch unreachable;
        return buffer[0 .. out.end - 1 :0];
    }

    fn run(self: *Fixture, text: []const u8) !void {
        var buffer: [400]u8 = undefined;
        try self.db.sqlite_db.exec(self.sql(text, &buffer));
    }

    /// The rows `id` in `table`, in the file as another handle reads it.
    fn has(self: *Fixture, table: []const u8, id: i64) !bool {
        var other: ?Database = if (self.place == .memory) null else try Database.open(self.main);
        defer if (other) |*db| db.deinit();
        const db = if (other) |*db| db else &self.db;
        var text: [100]u8 = undefined;
        var buffer: [400]u8 = undefined;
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
    var other: ?Database = if (f.place == .memory) null else try Database.open(f.main);
    defer if (other) |*db| db.deinit();
    const db = if (other) |*db| db else &f.db;
    var buffer: [400]u8 = undefined;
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

fn besideTwoWrites(place: Place, how: Transaction, event: Event, second_first: bool, at: usize) !Found {
    var f: Fixture = undefined;
    try f.init(place);
    defer f.deinit();
    const db = &f.db;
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
    var buffer: [400]u8 = undefined;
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

test "a failed allocation beside two open writes: whoever loses rows is told" {
    try memory.install();
    var wrong: usize = 0;
    var all: usize = 0;
    for (std.enums.values(Place)) |place| {
        if (place != .memory and !cwal_set.available) continue;
        for (std.enums.values(Transaction)) |how| for (std.enums.values(Event)) |event| for ([_]bool{ false, true }) |second_first| {
            if (!event.fits(how)) continue;
            var at: usize = 1;
            while (true) : (at += 1) {
                const found = try besideTwoWrites(place, how, event, second_first, at);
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

/// The function of a write hides that its own query ran out of memory.
fn inFunction(place: Place, transaction: bool, trigger: bool, at: usize) !Found {
    var f: Fixture = undefined;
    try f.init(place);
    defer f.deinit();
    const db = &f.db;
    if (c.sqlite3_create_function_v2(db.sqlite_db.handle, "f", 0, c.SQLITE_UTF8, null, reading.call, null, null, null) != c.SQLITE_OK) return error.SqliteError;
    reading.db = db;
    reading.calls = 0;
    reading.at = at;
    if (transaction) {
        try db.begin();
        try db.exec("insert into a values (5)");
    }
    const result = f.run(if (trigger) "insert into @h values (10, 1), (11, f()), (12, 1)" else "insert into @b values (10), (11 * f()), (12)");
    const alone = place == .memory and transaction and c.sqlite3_get_autocommit(db.sqlite_db.handle) != 0;
    const next: anyerror!void = db.exec("insert into a values (40)");
    const committed: anyerror!void = if (transaction) db.commit() else {};
    if (!good(committed)) db.rollback() catch {};
    try db.exec("insert into a values (41)");
    const all = good(committed);
    var right = true;
    for ([_]i64{ 10, 11, 12 }) |id| if (try f.has(if (trigger) "@h" else "@b", id) != (all and good(result))) {
        right = false;
    };
    // In memory it runs by itself after a lost transaction.
    if (try f.has("a", 40) != ((all or alone) and good(next))) right = false;
    if (transaction and try f.has("a", 5) != all) right = false;
    if (!try f.has("a", 41)) right = false;
    if (!right) std.debug.print("{t}, in a transaction {}, trigger {}, allocation {d}: the query {any}, the write {any}, the next {any}, commit {any}\n", .{ place, transaction, trigger, at, reading.result, result, next, committed });
    return .{ .reached = reading.reached, .right = right };
}

test "#859: a write whose function hides a query without memory is saved, or says that it isn't" {
    try memory.install();
    var wrong: usize = 0;
    var all: usize = 0;
    for (std.enums.values(Place)) |place| {
        if (place != .memory and !cwal_set.available) continue;
        for ([_]bool{ false, true }) |transaction| for ([_]bool{ false, true }) |trigger| {
            var at: usize = 1;
            while (true) : (at += 1) {
                const found = try inFunction(place, transaction, trigger, at);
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
