//! Writers that wait for the same file get it in the order in which they came
//! (#952). Part of test-cwal-membership.
const std = @import("std");
const zova = @import("zova.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_set = @import("database/cwal_set.zig");
const test_child = @import("test_child.zig");
const cwal_child = @import("cwal/child.zig");
const Dir = @import("database_cwal_membership_tests.zig").Dir;
const Database = zova.Database;
const testing = std.testing;

/// Every way to wait for a file: in SQLite's busy handler, in a declared
/// begin, and at an optimistic transaction's first write.
const Way = enum { statement, immediate, optimistic };
const ways = std.enums.values(Way);

fn write(db: *Database, way: Way, who: u32) !void {
    var buffer: [64]u8 = undefined;
    const insert = try std.fmt.bufPrintSentinel(&buffer, "insert into log(who) values ({d})", .{who}, 0);
    switch (way) {
        .statement => return db.exec(insert),
        .immediate => try db.beginImmediate(),
        .optimistic => try db.begin(),
    }
    errdefer db.rollback() catch {};
    try db.exec(insert);
    try db.commit();
}

/// As a caller does it: an optimistic transaction that waited while another
/// one committed gets `Conflict` and starts again.
fn writeAgain(db: *Database, way: Way, who: u32) !void {
    while (true) return write(db, way, who) catch |err| if (err == error.Conflict and way == .optimistic) continue else return err;
}

fn now() i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(testing.io).nanoseconds, std.time.ns_per_ms));
}

/// What a waiter does once it has its place.
const Then = enum { wait, stop };

/// Another process that writes one row at each 'w' and answers with 'd'
/// (done), 'b' (`Busy`) or 'c' (`Conflict`). It sends 'q' when it takes a place. With `stop` it
/// then does nothing until the next byte.
const Waiter = struct {
    child: test_child.Child,

    var then: Then = .wait;

    fn init(path: []const u8, way: Way, who: u32, timeout_ms: u32, what: Then, mutation: []const u8) !Waiter {
        var self: Waiter = .{ .child = try cwal_child.spawn(body, .{ path, way, who, timeout_ms, what, mutation }, .{}) };
        errdefer self.child.kill();
        try self.expect('o');
        return self;
    }

    fn body(path: []const u8, way: Way, who: u32, timeout_ms: u32, what: Then, mutation: []const u8) !void {
        then = what;
        const path_z = try testing.allocator.dupeSentinel(u8, path, 0);
        defer testing.allocator.free(path_z);
        var db = try Database.openWithOptions(path_z, .{ .busy_timeout_ms = timeout_ms });
        defer db.deinit();
        // The open takes it from the environment.
        cwal.fault.mutate = mutation;
        cwal.test_delay.point_hook = placed;
        defer cwal.test_delay.point_hook = null;
        try test_child.parent.send("o");
        var order: [1]u8 = undefined;
        while (true) {
            test_child.parent.receive(&order) catch return;
            if (order[0] == 's') {
                try test_child.parent.send(&.{@intCast(db.cwal_conn.?.stats.queue_left)});
                continue;
            }
            const answer: []const u8 = if (write(&db, way, who)) "d" else |err| switch (err) {
                error.Busy => "b",
                error.Conflict => "c",
                else => return err,
            };
            try test_child.parent.send(answer);
        }
    }

    fn placed(name: []const u8) void {
        if (!std.mem.eql(u8, name, "queued")) return;
        test_child.parent.send("q") catch test_child.exit(1);
        if (then == .stop) {
            var byte: [1]u8 = undefined;
            test_child.parent.receive(&byte) catch test_child.exit(1);
        }
    }

    fn expect(self: *Waiter, answer: u8) !void {
        var got: [1]u8 = undefined;
        try self.child.receive(&got);
        try testing.expectEqual(answer, got[0]);
    }

    /// Start its write, and return once it waits in the row.
    fn queue(self: *Waiter) !void {
        try self.child.send("w");
        try self.expect('q');
    }

    fn expectNeverLeft(self: *Waiter) !void {
        try self.child.send("s");
        try self.expect(0);
    }
};

const Case = struct {
    dir: Dir,
    path: [:0]const u8,
    db: Database,

    fn init(case: *Case) !void {
        case.dir = Dir.init();
        errdefer case.dir.deinit();
        case.path = try case.dir.path("main.zova");
        case.db = try Database.create(case.path);
        errdefer case.db.deinit();
        try case.db.exec("create table log(id integer primary key, who)");
        try case.db.setBusyTimeout(30_000);
    }

    fn deinit(case: *Case) void {
        case.db.deinit();
        case.dir.deinit();
    }

    /// Hold the file with a write of its own, number 0. Undone at the end, it
    /// gives no optimistic transaction a reason for `Conflict`.
    fn hold(case: *Case) !void {
        try case.db.beginImmediate();
        try case.db.exec("insert into log(who) values (0)");
    }

    fn rows(case: *Case, sql: [:0]const u8) !i64 {
        var statement = try case.db.prepare(sql);
        defer statement.deinit();
        try testing.expect(try statement.step() == .row);
        return statement.columnInt64(0);
    }

    /// Who wrote, in order.
    fn expectOrder(case: *Case, order: []const u32) !void {
        var statement = try case.db.prepare("select who from log order by id");
        defer statement.deinit();
        for (order) |who| {
            try testing.expect(try statement.step() == .row);
            try testing.expectEqual(@as(i64, who), statement.columnInt64(0));
        }
        try testing.expect(try statement.step() == .done);
    }
};

test "#952: writes that start later do not pass a waiting one" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (ways) |way| for (ways) |later| {
        errdefer std.debug.print("{t}, later {t}\n", .{ way, later });
        var case: Case = undefined;
        try case.init();
        defer case.deinit();
        var waiter = try Waiter.init(case.path, way, 1, 30_000, .wait, "");
        defer waiter.child.kill();
        try case.hold();
        try waiter.queue();
        try case.db.rollback();
        for (0..3) |_| try writeAgain(&case.db, later, 2);
        try waiter.expect('d');
        try case.expectOrder(&.{ 1, 2, 2, 2 });
    };
}

test "#952: without the queue, later writes pass a waiting one" {
    if (!cwal_set.available) return error.SkipZigTest;
    // The waiter asks between two of the writes only by chance.
    for (0..10) |_| if (try passedWithoutQueue() > 5) return;
    return error.TestUnexpectedResult;
}

/// How many later writes a waiting one lets pass.
fn passedWithoutQueue() !i64 {
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    // The open takes it from the environment.
    cwal.fault.mutate = "no-queue";
    defer cwal.fault.mutate = "";
    var waiter = try Waiter.init(case.path, .statement, 1, 30_000, .wait, "no-queue");
    defer waiter.child.kill();
    try case.hold();
    try waiter.child.send("w");
    // Its sleeps grow to 100 ms. The file is free for some us at a time.
    try testing.io.sleep(.fromMilliseconds(200), .awake);
    var answer: [1]u8 = undefined;
    for (0..200) |_| {
        try case.db.commit();
        try case.hold();
        if (try waiter.child.poll(&answer, 2) != null) break;
    }
    try case.db.commit();
    return case.rows("select count(*) from log where id < ifnull((select id from log where who = 1), 1000)");
}

test "#952: waiting writers get the file in the order in which they came" {
    if (!cwal_set.available) return error.SkipZigTest;
    var case: Case = undefined;
    try case.init();
    defer case.deinit();
    var waiters: [6]Waiter = undefined;
    var started: usize = 0;
    defer for (waiters[0..started]) |*waiter| waiter.child.kill();
    for (&waiters, 1..) |*waiter, who| {
        waiter.* = try Waiter.init(case.path, if (who % 2 == 0) .statement else .immediate, @intCast(who), 30_000, .wait, "");
        started += 1;
    }
    try case.hold();
    for (&waiters) |*waiter| try waiter.queue();
    try case.db.commit();
    try write(&case.db, .statement, 7);
    for (&waiters) |*waiter| try waiter.expect('d');
    try case.expectOrder(&.{ 0, 1, 2, 3, 4, 5, 6, 7 });
    // Nobody took a healthy row for one that does not move.
    for (&waiters) |*waiter| try waiter.expectNeverLeft();
}

test "#952: two handles of one process wait in turn" {
    if (!cwal_set.available) return error.SkipZigTest;
    const Thread = struct {
        var waits: std.atomic.Value(bool) = .init(false);

        fn placed(name: []const u8) void {
            if (std.mem.eql(u8, name, "queued")) waits.store(true, .seq_cst);
        }

        fn run(db: *Database, way: Way, failure: *?anyerror) void {
            write(db, way, 1) catch |err| {
                failure.* = err;
            };
        }
    };
    for (ways) |way| {
        errdefer std.debug.print("{t}\n", .{way});
        var case: Case = undefined;
        try case.init();
        defer case.deinit();
        var second = try Database.openWithOptions(case.path, .{ .busy_timeout_ms = 30_000 });
        defer second.deinit();
        Thread.waits.store(false, .seq_cst);
        cwal.test_delay.point_hook = Thread.placed;
        defer cwal.test_delay.point_hook = null;
        try case.hold();
        var failure: ?anyerror = null;
        const thread = try std.Thread.spawn(.{}, Thread.run, .{ &second, way, &failure });
        while (!Thread.waits.load(.seq_cst) and failure == null) try testing.io.sleep(.fromMilliseconds(1), .awake);
        const ended = case.db.rollback();
        const wrote = writeAgain(&case.db, way, 2);
        thread.join();
        if (failure) |err| return err;
        try ended;
        try wrote;
        try case.expectOrder(&.{ 1, 2 });
    }
}

test "#952: the place of a killed waiter is free" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (ways) |way| {
        errdefer std.debug.print("{t}\n", .{way});
        var case: Case = undefined;
        try case.init();
        defer case.deinit();
        var killed = try Waiter.init(case.path, way, 1, 30_000, .wait, "");
        defer killed.child.kill();
        var next = try Waiter.init(case.path, way, 2, 30_000, .wait, "");
        defer next.child.kill();
        try case.hold();
        try killed.queue();
        try next.queue();
        killed.child.kill();
        try case.db.rollback();
        try next.expect('d');
        try next.expectNeverLeft();
        try write(&case.db, way, 3);
        try case.expectOrder(&.{ 2, 3 });
    }
}

test "#952: an optimistic transaction that waited runs again before the others" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "queue-again" }) |mutation| {
        errdefer std.debug.print("{s}\n", .{mutation});
        var case: Case = undefined;
        try case.init();
        defer case.deinit();
        var first = try Waiter.init(case.path, .optimistic, 1, 30_000, .wait, mutation);
        defer first.child.kill();
        // It keeps the row from being empty.
        var second = try Waiter.init(case.path, .statement, 2, 30_000, .stop, "");
        defer second.child.kill();
        try case.hold();
        try first.queue();
        try second.queue();
        try case.db.commit();
        // Another one committed while it waited.
        try first.expect('c');
        try first.child.send("w");
        // Behind the other one, it would be too old again.
        try first.expect(if (mutation.len == 0) 'd' else 'q');
        if (mutation.len != 0) continue;
        // Once it has committed, it waits like all others.
        try first.child.send("w");
        try first.expect('q');
        try second.child.send("x");
        try second.expect('d');
        try first.expect('c');
        try case.expectOrder(&.{ 0, 1, 2 });
    }
}

test "#952: a stopped waiter does not stop the others" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (ways) |way| {
        errdefer std.debug.print("{t}\n", .{way});
        var case: Case = undefined;
        try case.init();
        defer case.deinit();
        var stopped = try Waiter.init(case.path, way, 1, 30_000, .stop, "");
        defer stopped.child.kill();
        var short = try Database.openWithOptions(case.path, .{ .busy_timeout_ms = 20 });
        defer short.deinit();
        var none = try Database.openWithOptions(case.path, .{ .busy_timeout_ms = 0 });
        defer none.deinit();
        // SQLite's own timeout, of which the handle's other waits know nothing.
        var pragma = try Database.openWithOptions(case.path, .{ .busy_timeout_ms = 30_000 });
        defer pragma.deinit();
        try pragma.exec("pragma busy_timeout = 0");
        try case.hold();
        try stopped.queue();
        try case.db.commit();

        const start = now();
        try write(&case.db, way, 2);
        try testing.expect(now() - start < 20_000);
        try testing.expectEqual(1, case.db.cwal_conn.?.stats.queue_left);
        try write(&case.db, way, 2);
        try testing.expectEqual(1, case.db.cwal_conn.?.stats.queue_left);
        // However short its wait, a write does not fail because of the row.
        for (0..3) |_| try write(&short, way, 3);
        try write(&none, way, 4);
        try write(&pragma, .statement, 5);

        try stopped.child.send("x");
        try stopped.expect(if (way == .optimistic) 'c' else 'd');
        const order = [_]u32{ 0, 2, 2, 3, 3, 3, 4, 5, 1 };
        try case.expectOrder(order[0 .. order.len - @intFromBool(way == .optimistic)]);
    }
}

test "#952: without the rule for a stopped waiter, a write waits its whole busy timeout" {
    if (!cwal_set.available) return error.SkipZigTest;
    cwal.fault.mutate = "queue-stuck";
    defer cwal.fault.mutate = "";
    for (ways) |way| {
        errdefer std.debug.print("{t}\n", .{way});
        var case: Case = undefined;
        try case.init();
        defer case.deinit();
        var stopped = try Waiter.init(case.path, way, 1, 30_000, .stop, "");
        defer stopped.child.kill();
        try case.hold();
        try stopped.queue();
        try case.db.commit();
        try case.db.setBusyTimeout(600);
        const start = now();
        try write(&case.db, way, 2);
        try testing.expect(now() - start >= 590);
    }
}

test "#952: a waiter gives up after the busy timeout and leaves the row" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_][]const u8{ "", "queue-place-kept" }) |mutation| for (ways) |way| {
        errdefer std.debug.print("{t}, {s}\n", .{ way, mutation });
        var case: Case = undefined;
        try case.init();
        defer case.deinit();
        var first = try Waiter.init(case.path, way, 1, 300, .wait, mutation);
        defer first.child.kill();
        try case.hold();
        const start = now();
        try first.queue();
        try first.expect(if (way == .optimistic) 'c' else 'b');
        const waited = now() - start;
        try testing.expect(waited >= 290 and waited < 20_000);

        var next = try Waiter.init(case.path, way, 2, 30_000, .wait, "");
        defer next.child.kill();
        try next.queue();
        try case.db.rollback();
        try next.expect('d');
        try next.child.send("s");
        // A place that stays taken looks like that of a stopped waiter.
        try next.expect(@intFromBool(mutation.len != 0));
        try case.expectOrder(&.{2});
    };
}

test "#952: a waiter that finds the row full still writes" {
    if (!cwal_set.available) return error.SkipZigTest;
    const ofd = cwal.os.ofd;
    for (ways) |way| for ([_]bool{ false, true }) |freed| {
        errdefer std.debug.print("{t}, freed {}\n", .{ way, freed });
        var case: Case = undefined;
        try case.init();
        defer case.deinit();
        const locks = case.db.cwal_conn.?.lock_fd;
        const first = cwal.Queue.byte(0, 0);
        for (0..cwal.Queue.places) |place| try testing.expect(ofd.tryLock(locks, first + @as(i64, @intCast(place)), .exclusive));
        var waiter = try Waiter.init(case.path, way, 1, if (freed) 30_000 else 300, .wait, "");
        defer waiter.child.kill();
        const start = now();
        try waiter.child.send("w");
        if (freed) {
            try testing.io.sleep(.fromMilliseconds(50), .awake);
            for (0..cwal.Queue.places) |place| ofd.unlock(locks, first + @as(i64, @intCast(place)));
        }
        // There is no place for it ('q'). Its last try asks for the file.
        var got: [1]u8 = undefined;
        try waiter.child.receive(&got);
        if (freed and got[0] == 'q') try waiter.child.receive(&got);
        try testing.expectEqual('d', got[0]);
        const waited = now() - start;
        try testing.expect(if (freed) waited < 20_000 else waited >= 290);
        try case.expectOrder(&.{1});
    };
}
