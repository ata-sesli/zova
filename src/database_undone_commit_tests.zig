//! A commit over several files that fails after it published one of them is
//! undone. A query that is open on the handle then keeps SQLite reading that
//! file with the undone rows, so the handle refuses to read it, and to copy the
//! set, until the query has ended (#877).
//! Built with CWAL's test hooks (build.zig: test-cwal-membership-8).

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};

const testing = std.testing;
const c = sqlite.c;
const Database = zova.Database;

const files = [_][:0]const u8{ "main", "vector_store", "object_store" };

/// What is open on the handle when the commit fails.
const Open = union(enum) {
    /// A query of this file.
    query: usize,
    /// A query of no file.
    values,
    blob: usize,
    nothing,
};

const opens = [_]Open{ .{ .query = 0 }, .{ .query = 1 }, .{ .query = 2 }, .values, .{ .blob = 0 }, .{ .blob = 1 }, .nothing };

/// When the query goes on.
const Next = enum { before_rollback, after_reads };

const Set = struct {
    d: membership.Dir,
    main: [:0]const u8,
    a: Database,
    b: Database,

    fn init(set: *Set) !void {
        set.d = .init();
        errdefer set.d.deinit();
        const main = try set.d.path("main.zova");
        set.main = main;
        const objects = try set.d.path("objects.zova");
        try membership.createSet(main, try set.d.path("vectors.zova"));
        try zova.createObjectStore(objects);
        set.a = try Database.open(main);
        errdefer set.a.deinit();
        try set.a.bindObjectStore(objects);
        inline for (files) |file| {
            try set.a.exec("create table " ++ file ++ ".t(v); insert into " ++ file ++ ".t values (1)");
            try set.a.exec("create table " ++ file ++ ".n(x, b); insert into " ++ file ++ ".n values (1, zeroblob(9)), (2, null), (3, null)");
        }
        set.b = try membership.openWaiting(main);
    }

    fn deinit(set: *Set) void {
        set.b.deinit();
        set.a.deinit();
        set.d.deinit();
    }
};

fn value(db: *Database, file: usize) !i64 {
    var buffer: [80]u8 = undefined;
    var stmt = try db.sqlite_db.prepare(try std.fmt.bufPrintSentinel(&buffer, "select v from {s}.t", .{files[file]}, 0));
    defer stmt.deinit();
    try testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

/// The bit of `file` in the engine's masks.
fn bitOf(db: *Database, file: []const u8) u32 {
    return for (db.cwal_conn.?.schemas, 0..) |schema, m| {
        if (std.mem.eql(u8, schema, file)) break @as(u32, 1) << @intCast(m);
    } else unreachable;
}

const Holder = struct {
    query: ?sqlite.Statement = null,
    blob: ?sqlite.Blob = null,

    fn init(open: Open, db: *Database) !Holder {
        var buffer: [80]u8 = undefined;
        switch (open) {
            .nothing => return .{},
            .blob => |file| return .{ .blob = try .open(&db.sqlite_db, files[file], "n", "b", 1) },
            .query, .values => {
                const sql = if (open == .values) "values (1), (2), (3)" else try std.fmt.bufPrintSentinel(&buffer, "select x from {s}.n", .{files[open.query]}, 0);
                var query = try db.sqlite_db.prepare(sql);
                errdefer query.deinit();
                try testing.expect(try query.step() == .row);
                return .{ .query = query };
            },
        }
    }

    /// Reads on, as the caller would.
    fn goOn(self: *Holder) !void {
        if (self.query) |*query| {
            for ([_]i64{ 2, 3 }) |x| {
                try testing.expect(try query.step() == .row);
                try testing.expectEqual(x, query.columnInt64(0));
            }
            try testing.expect(try query.step() == .done);
        }
        if (self.blob) |*blob| {
            var bytes: [9]u8 = undefined;
            try blob.read(&bytes, 0);
        }
    }

    fn deinit(self: *Holder) void {
        if (self.query) |*query| query.deinit();
        if (self.blob) |*blob| blob.deinit();
        self.* = .{};
    }
};

const Seen = struct { failures: usize = 0, undone: usize = 0, kept: usize = 0 };

/// A commit of main and the vector store fails at each of its writes or syncs
/// in turn.
fn sweep(open: Open, next: Next, tag: []const u8, full: bool, seen: *Seen) !void {
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    const a = &set.a;
    var right: i64 = 1;
    var at: usize = 1;
    while (true) : (at += 1) {
        errdefer std.debug.print("^ {any} open, {t}, {s} {d}, disk full {}\n", .{ open, next, tag, at, full });
        var holder: Holder = try .init(open, a);
        defer holder.deinit();
        try a.begin();
        try a.exec("update main.t set v = v + 1; update vector_store.t set v = v + 1");
        cwal.fault.fail_seen = 0;
        cwal.fault.fail_at = at;
        cwal.fault.fail_full = full;
        cwal.fault.fail_tag = tag;
        const committed: anyerror!void = a.commit();
        cwal.fault.fail_tag = null;
        cwal.fault.fail_at = 0;
        cwal.fault.fail_full = false;
        if (cwal.fault.fail_seen < at) {
            try committed;
            try holder.goOn();
            return;
        }
        if (committed) |_| {
            // What failed came after the commit was saved.
            right += 1;
            try holder.goOn();
            holder.deinit();
            for (0..2) |file| try testing.expectEqual(right, try value(a, file));
            continue;
        } else |_| {}
        seen.failures += 1;

        const published = a.cwal_conn.?.undone;
        const undone = a.cwal_conn.?.undoneReads();
        if (open == .nothing) try testing.expectEqual(0, undone);
        const stopped = undone != 0;
        if (stopped) seen.undone += 1 else seen.kept += 1;
        // Every query ends once a file was published. A blob handle of another
        // file reads what it always did.
        const holds = switch (open) {
            .blob => |file| undone & bitOf(a, files[file]) == 0,
            .nothing => true,
            .query, .values => published == 0,
        };
        if (next == .before_rollback) {
            if (holds) try holder.goOn() else try testing.expectError(error.Conflict, holder.goOn());
            // A blob handle that still reads keeps the view.
            holder.deinit();
        }
        try a.rollback();
        // Another handle is not affected.
        for (0..2) |file| try testing.expectEqual(right, try value(&set.b, file));
        if (next == .after_reads) {
            for (files, 0..) |file, i| {
                const want: i64 = if (i == 2) 1 else right;
                if (undone & bitOf(a, file) == 0) {
                    try testing.expectEqual(want, try value(a, i));
                } else {
                    try testing.expectError(error.Conflict, value(a, i));
                    try testing.expectError(error.Conflict, sqlite.Blob.open(&a.sqlite_db, file, "n", "b", 1));
                }
            }
            if (stopped) {
                try testing.expectError(error.Conflict, a.exec("update main.t set v = 90"));
                try testing.expectError(error.Conflict, a.exec("update vector_store.t set v = 90"));
                if (a.begin()) |_| {
                    a.rollback() catch {};
                    return error.TestUnexpectedResult;
                } else |err| try testing.expectEqual(error.Conflict, err);
                var name: [40]u8 = undefined;
                const copy = try set.d.path(try std.fmt.bufPrint(&name, "copy-{d}.zova", .{at}));
                try testing.expectError(error.Busy, a.backupTo(copy, .{}));
                try testing.expectError(error.Busy, a.compactTo(copy, .{}));
            }
            if (holds) try holder.goOn() else try testing.expectError(error.Conflict, holder.goOn());
            holder.deinit();
        }
        // The query has ended: the handle reads and writes what is saved.
        for (0..2) |file| try testing.expectEqual(right, try value(a, file));
        try a.exec("update main.t set v = v + 1; update vector_store.t set v = v + 1");
        right += 1;
        for (0..2) |file| try testing.expectEqual(right, try value(&set.b, file));
        try membership.expectHealthy(a);
    }
}

fn all() !void {
    if (!cwal_set.available) return error.SkipZigTest;
    var seen: Seen = .{};
    for (opens) |open| for (std.enums.values(Next)) |next| {
        try sweep(open, next, "write-wal", false, &seen);
        try sweep(open, next, "write-wal", true, &seen);
        try sweep(open, next, "sync-wal", false, &seen);
    };
    // Both kinds: undone after a file was published, and before.
    try testing.expect(seen.undone != 0 and seen.kept != 0);
}

test "#877: beside a query that was open when a commit was undone, nothing shows the undone rows" {
    try all();
}

/// The failed commit adds a table, and another handle then adds another one of
/// that name with other columns: SQLite's schema number is the same.
fn otherTable() !void {
    if (!cwal_set.available) return error.SkipZigTest;
    var undone: usize = 0;
    var loaded: usize = 0;
    // The pages of the new tables are gone when SQLite looks for their
    // definitions. A view has no page of its own: its undone definition is
    // still there to be loaded.
    for ([_]bool{ false, true }) |view| for ([_]bool{ false, true }) |open| for ([_][]const u8{ "write-wal", "sync-wal" }) |tag| {
        var at: usize = 1;
        while (true) : (at += 1) {
            errdefer std.debug.print("^ a query open {}, {s} {d}, a view {}\n", .{ open, tag, at, view });
            var set: Set = undefined;
            try set.init();
            defer set.deinit();
            var holder: Holder = try .init(if (open) .{ .query = 0 } else .nothing, &set.a);
            defer holder.deinit();
            try set.a.begin();
            try set.a.exec(if (view) "create view main.z as select 1 as p, 2 as q; create view vector_store.z as select 1 as p, 2 as q" else "create table main.z(p, q); create table vector_store.z(p, q); insert into main.z values (1, 2); insert into vector_store.z values (1, 2)");
            cwal.fault.fail_seen = 0;
            cwal.fault.fail_at = at;
            cwal.fault.fail_tag = tag;
            const committed: anyerror!void = set.a.commit();
            cwal.fault.fail_tag = null;
            cwal.fault.fail_at = 0;
            if (cwal.fault.fail_seen < at) {
                try committed;
                break;
            }
            if (!std.meta.isError(committed)) continue;
            undone += @intFromBool(set.a.cwal_conn.?.own_fence != null);
            try set.a.rollback();
            // The open query still reads the undone table, so SQLite loads its
            // definition for this, or its pages are gone.
            if (set.a.sqlite_db.prepare("select p from main.z")) |found| {
                loaded += 1;
                var stmt = found;
                stmt.deinit();
            } else |err| if (set.a.cwal_conn.?.undoneReads() & 1 != 0) try testing.expectEqual(error.Conflict, err);
            try set.b.exec(if (view) "create view main.z as select 20 as q, 10 as p; create view vector_store.z as select 20 as q, 10 as p" else "create table main.z(q, p); create table vector_store.z(q, p); insert into main.z values (20, 10); insert into vector_store.z values (20, 10)");
            if (open) holder.goOn() catch {};
            holder.deinit();
            for ([_][:0]const u8{ "select p from main.z", "select p from vector_store.z" }) |sql| {
                var stmt = try set.a.sqlite_db.prepare(sql);
                defer stmt.deinit();
                try testing.expect(try stmt.step() == .row);
                try testing.expectEqual(10, stmt.columnInt64(0));
            }
        }
    };
    try testing.expect(undone != 0 and loaded != 0);
}

test "#877: a table that a failed commit added is not used for another one of its name" {
    try otherTable();
}

fn remint() !void {
    if (!cwal_set.available) return error.SkipZigTest;
    var refused: usize = 0;
    var at: usize = 1;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    set.b.deinit();
    const enabled: anyerror!void = set.a.enableReplication(.{});
    set.b = try membership.openWaiting(set.main);
    try enabled;
    while (true) : (at += 1) {
        errdefer std.debug.print("^ write {d}\n", .{at});
        var holder: Holder = try .init(.{ .query = 2 }, &set.a);
        defer holder.deinit();
        try set.a.begin();
        try set.a.exec("update main.t set v = v + 1; update vector_store.t set v = v + 1");
        cwal.fault.fail_seen = 0;
        cwal.fault.fail_at = at;
        cwal.fault.fail_tag = "write-wal";
        const committed: anyerror!void = set.a.commit();
        cwal.fault.fail_tag = null;
        cwal.fault.fail_at = 0;
        if (cwal.fault.fail_seen < at) {
            try committed;
            break;
        }
        if (!std.meta.isError(committed)) continue;
        const stopped = set.a.cwal_conn.?.undoneReads() != 0;
        try set.a.rollback();
        if (!stopped) continue;
        try testing.expectError(error.Busy, set.a.remintHistory());
        const text = @import("database/filesystem.zig").takeDetail(error.Busy) orelse return error.NoDetail;
        try testing.expect(std.mem.indexOf(u8, text, "was undone") != null);
        refused += 1;
    }
    try testing.expect(refused != 0);
}

test "#877: the history is not re-minted beside such a query" {
    try remint();
}

test "#877: each rule is needed" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer cwal.fault.mutate = "";
    var missed: usize = 0;
    for ([_]struct { []const u8, *const fn () anyerror!void }{
        .{ "undone-view-trusted", all },
        .{ "undone-query-goes-on", all },
        .{ "undone-file-read", all },
        .{ "copy-undone", all },
        .{ "remint-undone", remint },
        .{ "undone-schema-corrupt", otherTable },
        .{ "undone-schema-kept", otherTable },
    }) |one| {
        cwal.fault.mutate = one[0];
        if (one[1]()) |_| {
            missed += 1;
            std.debug.print("mutation {s} is not noticed\n", .{one[0]});
        } else |_| {}
    }
    try testing.expectEqual(0, missed);
}
