//! docs/saving-a-large-table.md (#961): a whole new set of rows goes into a
//! table of its own, its indexes are built at the end, and a row in main names
//! the current table. The steps run in main and in stores, beside other
//! handles, and end early at each of them.

const std = @import("std");
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");
const test_child = @import("test_child.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Database = zova.Database;

const slice_rows = 500;

const Options = struct {
    rows: i64 = 1_200,
    /// Bytes added to each category, for a large index.
    padding: usize = 0,
    /// The name of each product exists twice.
    duplicates: bool = false,
    /// End this process after so many steps.
    die_after: ?usize = null,
};

/// One save, as the page describes it.
const Save = struct {
    db: *Database,
    schema: []const u8,
    options: Options,
    steps: usize = 0,
    repeats: usize = 0,

    fn stepped(save: *Save) void {
        save.steps += 1;
        if (save.options.die_after == save.steps) test_child.exit(7);
    }

    /// One statement in a transaction of its own.
    fn exec(save: *Save, comptime sql: []const u8, args: anytype) !void {
        const text = try std.fmt.allocPrintSentinel(gpa, sql, args, 0);
        defer gpa.free(text);
        while (true) {
            save.db.exec(text) catch |err| {
                try save.again(err);
                continue;
            };
            return save.stepped();
        }
    }

    /// Another handle was in the way; any other error ends the save.
    fn again(save: *Save, err: anyerror) !void {
        if (err != error.Conflict and err != error.Busy) return err;
        save.repeats += 1;
        if (save.repeats > 2_000) return err;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }

    fn insertSlice(save: *Save, table: i64, from: i64) !void {
        try save.db.begin();
        errdefer save.db.rollback() catch {};
        {
            const sql = try std.fmt.allocPrintSentinel(gpa, "insert into {s}.products_{d} values (?1, ?2, ?3)", .{ save.schema, table }, 0);
            defer gpa.free(sql);
            var insert = try save.db.prepare(sql);
            defer insert.deinit();
            const category = try gpa.alloc(u8, 16 + save.options.padding);
            defer gpa.free(category);
            @memset(category, 'x');
            var n = from;
            while (n < @min(from + slice_rows, save.options.rows)) : (n += 1) {
                _ = try std.fmt.bufPrint(category, "{d:0>16}", .{@as(u64, @intCast(@mod(n * 7919, save.options.rows)))});
                var name: [32]u8 = undefined;
                try insert.bindText(1, category);
                try insert.bindText(2, try std.fmt.bufPrint(&name, "product {d}", .{if (save.options.duplicates) @divTrunc(n, 2) else n}));
                try insert.bindInt64(3, n * table);
                _ = try insert.step();
                try insert.reset();
            }
        }
        // Rows that are written and not committed.
        save.stepped();
        try save.db.commit();
    }

    /// Returns the number of the new table, which is the current one now.
    fn run(save: *Save) !i64 {
        const current = try currentTable(save.db);
        while (try unfinished(save.db, save.schema, current)) |old|
            try save.exec("drop table {s}.products_{d}", .{ save.schema, old });
        const table = current + 1;
        try save.exec("create table {s}.products_{d}(category text, name text, price int)", .{ save.schema, table });
        var from: i64 = 0;
        while (from < save.options.rows) {
            save.insertSlice(table, from) catch |err| {
                try save.again(err);
                continue;
            };
            save.stepped();
            from += slice_rows;
        }
        try save.exec("create index {0s}.products_{1d}_category on products_{1d}(category)", .{ save.schema, table });
        try save.exec("create unique index {0s}.products_{1d}_name on products_{1d}(name)", .{ save.schema, table });
        _ = try save.db.checkpoint(.truncate);
        save.stepped();
        try save.exec("insert or replace into main.current_tables values ('products', {d})", .{table});
        return table;
    }
};

fn saveWith(db: *Database, schema: []const u8, options: Options) !i64 {
    var save: Save = .{ .db = db, .schema = schema, .options = options };
    return save.run();
}

fn one(db: *Database, comptime sql: []const u8, args: anytype) !?i64 {
    const text = try std.fmt.allocPrintSentinel(gpa, sql, args, 0);
    defer gpa.free(text);
    var stmt = try db.prepare(text);
    defer stmt.deinit();
    if (try stmt.step() == .done) return null;
    return stmt.columnInt64(0);
}

/// 0 before the first save.
fn currentTable(db: *Database) !i64 {
    return try one(db, "select number from main.current_tables where kind = 'products'", .{}) orelse 0;
}

/// A table of products that is not the current one.
fn unfinished(db: *Database, schema: []const u8, current: i64) !?i64 {
    return one(db, "select cast(substr(name, 10) as int) from {s}.sqlite_schema where type = 'table' and name glob 'products_[0-9]*' and name <> 'products_{d}'", .{ schema, current });
}

/// The current table is `table`, with all its rows and both indexes.
fn expectCurrent(db: *Database, schema: []const u8, table: i64, rows: i64) !void {
    try testing.expectEqual(table, try currentTable(db));
    if (table == 0) return;
    try testing.expectEqual(rows, (try one(db, "select count(*) from {s}.products_{d}", .{ schema, table })).?);
    try testing.expectEqual(table * @divExact(rows * (rows - 1), 2), (try one(db, "select sum(price) from {s}.products_{d}", .{ schema, table })).?);
    try testing.expectEqual(2, (try one(db, "select count(*) from {s}.sqlite_schema where type = 'index' and tbl_name = 'products_{d}'", .{ schema, table })).?);
}

const Place = struct { store: ?[]const u8, schema: []const u8 };
const places = [_]Place{
    .{ .store = null, .schema = "main" },
    .{ .store = "default", .schema = "object_store" },
    .{ .store = "catalog", .schema = "object_store_catalog" },
};

/// A set with the table in `place`, closed.
fn create(d: *membership.Dir, place: Place) ![:0]const u8 {
    const main = try d.path("main.zova");
    var db = try Database.create(main);
    defer db.deinit();
    if (place.store) |name| {
        const store = try d.path("store.zova");
        try zova.createObjectStore(store);
        try db.bindNamedStore(.object, name, store);
    }
    try db.exec("create table current_tables(kind text primary key, number int not null); create table small(a)");
    return main;
}

/// Small writes and reads on a handle of their own, until `stop`.
const Beside = struct {
    db: *Database,
    schema: []const u8,
    rows: i64,
    stop: std.atomic.Value(bool) = .init(false),
    written: i64 = 0,
    read: usize = 0,
    failed: ?anyerror = null,

    fn run(beside: *Beside) void {
        beside.loop() catch |err| {
            beside.failed = err;
        };
    }

    fn loop(beside: *Beside) !void {
        while (!beside.stop.load(.acquire)) {
            // A single statement needs no repeating by the caller.
            try beside.db.exec("insert into main.small values (1)");
            beside.written += 1;
            beside.readOnce() catch |err| if (err != error.Conflict) return err;
        }
    }

    /// The row and the table in one transaction.
    fn readOnce(beside: *Beside) !void {
        try beside.db.begin();
        defer beside.db.rollback() catch {};
        const table = try currentTable(beside.db);
        try expectCurrent(beside.db, beside.schema, table, beside.rows);
        if (table != 0) beside.read += 1;
    }
};

test "saving a large table: three saves in main, a default and a named store, beside another handle" {
    for (places) |place| {
        errdefer std.debug.print("^ {s}\n", .{place.schema});
        var d = membership.Dir.init();
        defer d.deinit();
        const main = try create(&d, place);
        var db = try Database.open(main);
        defer db.deinit();
        var other = try Database.open(main);
        defer other.deinit();
        try other.setBusyTimeout(60_000);
        try db.setBusyTimeout(60_000);

        var beside: Beside = .{ .db = &other, .schema = place.schema, .rows = 1_200 };
        const thread = try std.Thread.spawn(.{}, Beside.run, .{&beside});
        {
            defer {
                beside.stop.store(true, .release);
                thread.join();
            }
            for (1..4) |n| {
                try testing.expectEqual(@as(i64, @intCast(n)), try saveWith(&db, place.schema, .{}));
                try expectCurrent(&db, place.schema, @intCast(n), 1_200);
                // The one before stays for its readers until the next save.
                try testing.expectEqual(if (n == 1) null else @as(i64, @intCast(n - 1)), try unfinished(&db, place.schema, @intCast(n)));
            }
        }
        if (beside.failed) |err| return err;
        try testing.expectEqual(beside.written, (try one(&db, "select count(*) from main.small", .{})).?);
        try beside.readOnce();
        try testing.expect(beside.read > 0);
        try membership.expectHealthy(&db);
    }
}

test "saving a large table: a transaction that only reads goes on with the old table beside a save" {
    for (places) |place| {
        errdefer std.debug.print("^ {s}\n", .{place.schema});
        var d = membership.Dir.init();
        defer d.deinit();
        const main = try create(&d, place);
        var db = try Database.open(main);
        defer db.deinit();
        var reader = try Database.open(main);
        defer reader.deinit();
        for (0..2) |_| _ = try saveWith(&db, place.schema, .{});

        // Until the save ends, and the next one has dropped the table.
        try reader.begin();
        try expectCurrent(&reader, place.schema, 2, 1_200);
        for (0..2) |_| {
            _ = try saveWith(&db, place.schema, .{});
            try expectCurrent(&reader, place.schema, 2, 1_200);
        }
        try reader.commit();
        try expectCurrent(&reader, place.schema, 4, 1_200);
    }
}

/// Child: one save that ends with the process after `step` steps.
fn dieAfter(main: [:0]const u8, schema: []const u8, step: usize) !void {
    var db = try Database.open(main);
    _ = try saveWith(&db, schema, .{ .die_after = step });
    return error.NotReached;
}

test "saving a large table: a process that dies after any step leaves the old table current" {
    for (places) |place| {
        errdefer std.debug.print("^ {s}\n", .{place.schema});
        var d = membership.Dir.init();
        defer d.deinit();
        const main = try create(&d, place);
        // The third save and later ones have an old table to drop.
        const steps = steps: {
            var db = try Database.open(main);
            defer db.deinit();
            for (0..2) |_| _ = try saveWith(&db, place.schema, .{});
            var save: Save = .{ .db = &db, .schema = place.schema, .options = .{} };
            _ = try save.run();
            break :steps save.steps;
        };
        try testing.expect(steps > 10);

        var current: i64 = 3;
        for (1..steps + 1) |step| {
            errdefer std.debug.print("^ step {d} of {d}\n", .{ step, steps });
            var child = try test_child.spawn(dieAfter, .{ main, place.schema, step }, .{});
            try testing.expectEqual(test_child.Result{ .exited = 7 }, try child.wait());

            var db = try Database.open(main);
            defer db.deinit();
            try membership.expectHealthy(&db);
            // The last step is the one that names the new table.
            if (step == steps) current += 1;
            try expectCurrent(&db, place.schema, current, 1_200);
            current = try saveWith(&db, place.schema, .{});
            try expectCurrent(&db, place.schema, current, 1_200);
            try testing.expectEqual(current - 1, try unfinished(&db, place.schema, current));
            try testing.expectEqual(2, (try one(&db, "select count(*) from {s}.sqlite_schema where type = 'table' and name glob 'products_*'", .{place.schema})).?);
        }
    }
}

test "saving a large table: a duplicate found at the end and a full file leave the old table current" {
    for (places) |place| {
        errdefer std.debug.print("^ {s}\n", .{place.schema});
        var d = membership.Dir.init();
        defer d.deinit();
        const main = try create(&d, place);
        var db = try Database.open(main);
        defer db.deinit();
        for (0..2) |_| _ = try saveWith(&db, place.schema, .{});

        try testing.expectError(error.Constraint, saveWith(&db, place.schema, .{ .duplicates = true }));
        try expectCurrent(&db, place.schema, 2, 1_200);
        try testing.expectEqual(3, try saveWith(&db, place.schema, .{}));
        try expectCurrent(&db, place.schema, 3, 1_200);

        // The rows fit into what the old table leaves free, an index of this
        // size doesn't.
        const pages = (try one(&db, "pragma {s}.page_count", .{place.schema})).?;
        _ = try one(&db, "pragma {s}.max_page_count = {d}", .{ place.schema, pages + 150 });
        try testing.expectError(error.SqliteError, saveWith(&db, place.schema, .{ .padding = 400 }));
        try expectCurrent(&db, place.schema, 3, 1_200);
        try testing.expectEqual(4, try unfinished(&db, place.schema, 3));
        try testing.expectEqual(1_200, (try one(&db, "select count(*) from {s}.products_4", .{place.schema})).?);
        try testing.expectEqual(0, (try one(&db, "select count(*) from {s}.sqlite_schema where type = 'index' and tbl_name = 'products_4'", .{place.schema})).?);
        _ = try one(&db, "pragma {s}.max_page_count = 1000000", .{place.schema});
        try testing.expectEqual(4, try saveWith(&db, place.schema, .{}));
        try expectCurrent(&db, place.schema, 4, 1_200);
        try membership.expectHealthy(&db);
    }
}

test "saving a large table: an index larger than 32 MiB, and the checkpoint empties the log" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = membership.Dir.init();
    defer d.deinit();
    const place = places[2];
    const main = try create(&d, place);
    var db = try Database.open(main);
    defer db.deinit();
    var save: Save = .{ .db = &db, .schema = place.schema, .options = .{ .rows = 36_000, .padding = 1_000 } };
    _ = try save.run();
    try expectCurrent(&db, place.schema, 1, 36_000);
    try testing.expectEqual(0, (try d.tmp.dir.statFile(testing.io, "store.zova-wal", .{})).size);

    // The same index once more, without the checkpoint.
    try db.exec("drop index object_store_catalog.products_1_category");
    _ = try db.checkpoint(.truncate);
    try db.exec("create index object_store_catalog.products_1_category on products_1(category)");
    try testing.expect((try d.tmp.dir.statFile(testing.io, "store.zova-wal", .{})).size > 32 * 1024 * 1024);
    // The next write to any file of the set copies it.
    try db.exec("insert into main.small values (1)");
    try testing.expectEqual(0, (try d.tmp.dir.statFile(testing.io, "store.zova-wal", .{})).size);
    try expectCurrent(&db, place.schema, 1, 36_000);
    try membership.expectHealthy(&db);
}
