//! Live membership on a CWAL set (#295, notes/cwal-live-membership.md):
//! bind, unbind and split while other handles keep the set open, their
//! failed preconditions, the three defects of section 3, crashes at each
//! membership step (handles of child processes killed through CWAL_KILL
//! and CWAL_CRASH_AT), and the mutations that must be caught. Built with CWAL's
//! test hooks (build.zig: test-cwal-membership).

const std = @import("std");
const builtin = @import("builtin");
const zova = @import("zova.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_child = @import("cwal/child.zig");
const cwal_set = @import("database/cwal_set.zig");
const filesystem = @import("database/filesystem.zig");
const sqlite = @import("sqlite.zig");
const test_child = @import("test_child.zig");
const testingDbPath = @import("zova_test_support.zig").testingDbPath;
const chmod = @import("zova_test_support.zig").testingChmod;

const os = cwal.os;
const Database = zova.Database;
const gpa = std.testing.allocator;

fn sleepMs(ms: u64) void {
    os.sleepNs(ms * std.time.ns_per_ms);
}

pub const Dir = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    folder: []const u8 = "",

    pub fn init() Dir {
        return .{ .tmp = std.testing.tmpDir(.{}), .arena = .init(gpa) };
    }

    /// Everything is in a new folder of this name.
    pub fn in(folder: []const u8) !Dir {
        var d = init();
        errdefer d.deinit();
        const inner = try d.tmp.dir.createDirPathOpen(std.testing.io, folder, .{ .open_options = .{ .iterate = true } });
        d.tmp.dir.close(std.testing.io);
        d.tmp.dir = inner;
        d.folder = folder;
        return d;
    }

    pub fn deinit(d: *Dir) void {
        d.arena.deinit();
        d.tmp.cleanup();
    }

    pub fn path(d: *Dir, name: []const u8) ![:0]const u8 {
        const buf = try d.arena.allocator().alloc(u8, std.fs.max_path_bytes);
        if (d.folder.len == 0) return testingDbPath(buf, d.tmp.sub_path[0..], name);
        return testingDbPath(buf, d.tmp.sub_path[0..], try std.fs.path.join(d.arena.allocator(), &.{ d.folder, name }));
    }
};

fn storeCount(db: *Database) !usize {
    var list = try db.listStores(gpa);
    defer list.deinit(gpa);
    return list.items.len;
}

fn rowCount(db: *Database) !i64 {
    var stmt = try db.sqlite_db.prepare("select count(*) from main._zova_bound_stores");
    defer stmt.deinit();
    try std.testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

pub fn vectorsOf(db: *Database, name: []const u8) !zova.VectorStoreView {
    return (try db.storeView(.vector, name)).vectors();
}

/// A CWAL set: main bound to a vector store `default` holding collection
/// `v`, closed.
pub fn createSet(main: [:0]const u8, store: [:0]const u8) !void {
    try zova.createVectorStore(store);
    var db = try Database.create(main);
    defer db.deinit();
    try std.testing.expect(db.cwal_conn != null);
    try db.bindVectorStore(store);
    try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    try db.putVector("v", "a", .{ .f32 = &.{ 1, 2 } });
}

/// SQLite's quick_check on every member, and a set that is neither broken
/// nor torn.
pub fn expectHealthy(db: *Database) !void {
    const state = (try db.cwalState()).?;
    try std.testing.expect(!state.broken);
    try std.testing.expect(!state.torn);
    try expectIntact(db);
}

pub fn expectIntact(db: *Database) !void {
    var list = try db.listStores(gpa);
    defer list.deinit(gpa);
    var buf: [256]u8 = undefined;
    try quickCheck(db, "main");
    for (list.items) |*info| {
        const schema = info.schema();
        try quickCheck(db, try std.fmt.bufPrint(&buf, "{s}", .{schema.sqliteName()}));
    }
}

fn quickCheck(db: *Database, schema: []const u8) !void {
    var buf: [256]u8 = undefined;
    const sql = try std.fmt.bufPrintSentinel(&buf, "pragma \"{s}\".quick_check", .{schema}, 0);
    var stmt = try db.sqlite_db.prepare(sql);
    defer stmt.deinit();
    try std.testing.expect(try stmt.step() == .row);
    try std.testing.expectEqualStrings("ok", stmt.columnText(0));
}

test "a bind and an unbind run while another writer and a reader keep the set open" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    const extra = try d.path("extra.zova");
    try createSet(main, try d.path("store.zova"));
    try zova.createVectorStore(extra);

    var a = try Database.open(main);
    defer a.deinit();
    var b = try Database.open(main);
    defer b.deinit();
    var r = try Database.openWithOptions(main, .{ .read_only = true });
    defer r.deinit();
    try std.testing.expectEqual(@as(usize, 1), try storeCount(&r));

    try a.bindNamedStore(.vector, "extra", extra);
    try std.testing.expectEqual(@as(usize, 2), try storeCount(&a));
    try std.testing.expectEqual(@as(usize, 2), try storeCount(&b));
    try std.testing.expectEqual(@as(usize, 2), try storeCount(&r));

    // Another writer writes the new store; the reader and the binder read it.
    const bv = try vectorsOf(&b, "extra");
    try bv.createVectorCollection("e", .{ .dimensions = 2, .metric = .l2 });
    try bv.putVector("e", "k", .{ .f32 = &.{ 3, 4 } });
    try std.testing.expect(try (try vectorsOf(&r, "extra")).hasVectorCollection("e"));
    const av = try vectorsOf(&a, "extra");
    try std.testing.expect(try av.hasVectorCollection("e"));
    // The old store routes as before.
    try a.putVector("v", "b", .{ .f32 = &.{ 5, 6 } });
    try std.testing.expect(try r.hasVectorCollection("v"));

    // The other writer unbinds it: views of it on every handle fail.
    try b.unbindNamedStore(.vector, "extra");
    try std.testing.expectError(error.BoundStoreNotFound, av.hasVectorCollection("e"));
    try std.testing.expectError(error.BoundStoreNotFound, a.storeView(.vector, "extra"));
    try std.testing.expectError(error.BoundStoreNotFound, r.storeView(.vector, "extra"));
    try std.testing.expectEqual(@as(usize, 1), try storeCount(&r));
    try a.putVector("v", "c", .{ .f32 = &.{ 7, 8 } });

    // The file is free again: bound once more, it keeps its data.
    try a.bindNamedStore(.vector, "extra", extra);
    try std.testing.expect(try (try vectorsOf(&r, "extra")).hasVectorCollection("e"));
    try expectHealthy(&a);
    try expectHealthy(&r);
}

var hook_reader: ?*Database = null;
var hook_rows: ?i64 = null;
pub var hook_failed: ?anyerror = null;

fn beginReaderAtPending(name: []const u8) void {
    if (!std.mem.eql(u8, name, "bind-pending")) return;
    const r = hook_reader orelse return;
    r.exec("begin") catch |err| {
        hook_failed = err;
        return;
    };
    hook_rows = rowCount(r) catch |err| {
        hook_failed = err;
        return;
    };
}

test "a reader keeps its membership view for its transaction, and sees a bind at its next one" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    const extra = try d.path("extra.zova");
    try createSet(main, try d.path("store.zova"));
    try zova.createVectorStore(extra);

    var a = try Database.open(main);
    defer a.deinit();
    var r = try Database.openWithOptions(main, .{ .read_only = true });
    defer r.deinit();

    // The reader's transaction begins once the bind's key has committed
    // (section 3.3 covers a reader that pins main at the key while the bind
    // is undone).
    hook_reader = &r;
    hook_rows = null;
    hook_failed = null;
    cwal.test_delay.point_hook = beginReaderAtPending;
    defer cwal.test_delay.point_hook = null;
    try a.bindNamedStore(.vector, "extra", extra);
    cwal.test_delay.point_hook = null;
    if (hook_failed) |err| return err;
    try std.testing.expectEqual(@as(?i64, 1), hook_rows);

    // Inside its transaction the reader still sees one store.
    try std.testing.expectEqual(@as(i64, 1), try rowCount(&r));
    try r.exec("commit");
    try std.testing.expectEqual(@as(i64, 2), try rowCount(&r));
    try std.testing.expectEqual(@as(usize, 2), try storeCount(&r));
    try std.testing.expect(!try (try vectorsOf(&r, "extra")).hasVectorCollection("e"));
    try expectHealthy(&a);
}

test "a bind and an unbind refuse each failed precondition and leave the set unchanged" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    const extra = try d.path("extra.zova");
    try createSet(main, try d.path("store.zova"));
    try zova.createVectorStore(extra);

    var a = try Database.open(main);
    defer a.deinit();
    var b = try Database.open(main);
    defer b.deinit();
    var r = try Database.openWithOptions(main, .{ .read_only = true });
    defer r.deinit();

    // A read-only handle changes nothing.
    try std.testing.expectError(error.ReadOnly, r.bindNamedStore(.vector, "extra", extra));
    try std.testing.expectError(error.ReadOnly, r.unbindNamedStore(.vector, "default"));
    // Not inside a transaction, and not with a statement open.
    try a.exec("begin");
    try std.testing.expectError(error.ObjectTransactionActive, a.bindNamedStore(.vector, "extra", extra));
    try std.testing.expectError(error.ObjectTransactionActive, a.unbindNamedStore(.vector, "default"));
    try a.exec("rollback");
    {
        var stmt = try a.prepare("select 1 union all select 2");
        defer stmt.deinit();
        try std.testing.expect(try stmt.step() == .row);
        try std.testing.expectError(error.ObjectTransactionActive, a.bindNamedStore(.vector, "extra", extra));
        try std.testing.expectError(error.ObjectTransactionActive, a.unbindNamedStore(.vector, "default"));
    }
    // Names.
    try std.testing.expectError(error.BoundStoreExists, a.bindNamedStore(.vector, "default", extra));
    try std.testing.expectError(error.BoundStoreNotFound, a.unbindNamedStore(.vector, "missing"));
    // Another handle holds the membership gate.
    try cwal_set.lockGate(b.cwal_conn.?);
    try std.testing.expectError(error.Busy, a.bindNamedStore(.vector, "extra", extra));
    try std.testing.expectError(error.Busy, a.unbindNamedStore(.vector, "default"));
    cwal_set.unlockGate(b.cwal_conn.?);
    // A member of the set, and a store of another kind: the second fails
    // in the activation, after the key and the grow, and is undone.
    try std.testing.expectError(error.BoundStoreExists, a.bindNamedStore(.vector, "extra", main));
    const graphs = try d.path("graphs.zova");
    try zova.createGraphStore(graphs);
    try std.testing.expectError(error.NotZovaDatabase, a.bindNamedStore(.vector, "extra", graphs));

    try std.testing.expectEqual(@as(usize, 1), try storeCount(&a));
    try std.testing.expectEqual(@as(usize, 1), try storeCount(&r));
    try std.testing.expectEqual(@as(i64, 1), try rowCount(&b));
    try expectHealthy(&a);
    // Nothing was left behind: the bind now succeeds.
    try a.bindNamedStore(.vector, "extra", extra);
    try std.testing.expectEqual(@as(usize, 2), try storeCount(&r));
}

test "a store file that another open set owns is refused with MemberOwned" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    const other_main = try d.path("other.zova");
    const shared = try d.path("shared.zova");
    try createSet(main, try d.path("store.zova"));
    try createSet(other_main, shared);

    var other = try Database.open(other_main);
    defer other.deinit();
    var a = try Database.open(main);
    defer a.deinit();
    try std.testing.expectError(error.MemberOwned, a.bindNamedStore(.vector, "shared", shared));
    try std.testing.expectEqual(@as(usize, 1), try storeCount(&a));
    try other.putVector("v", "z", .{ .f32 = &.{ 9, 9 } });
    try expectHealthy(&a);
    try expectHealthy(&other);
}

test "a set grows from main alone to 30 stores with a reader open, refuses the 31st, and reuses a freed slot" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    {
        var db = try Database.create(main);
        db.deinit();
    }
    var a = try Database.open(main);
    defer a.deinit();
    var r = try Database.openWithOptions(main, .{ .read_only = true });
    defer r.deinit();

    var name_buf: [32]u8 = undefined;
    for (1..zova.max_bound_store_slot + 1) |i| {
        const name = try std.fmt.bufPrint(&name_buf, "s{d}", .{i});
        const path = try d.path(try std.fmt.bufPrint(&name_buf, "s{d}.zova", .{i}));
        try zova.createVectorStore(path);
        try a.bindNamedStore(.vector, try std.fmt.bufPrint(&name_buf, "s{d}", .{i}), path);
        _ = name;
        try std.testing.expectEqual(i, try storeCount(&r));
        const view = (try r.storeView(.vector, try std.fmt.bufPrint(&name_buf, "s{d}", .{i})));
        try std.testing.expectEqual(@as(u8, @intCast(i)), view.slot);
    }
    const extra = try d.path("s31.zova");
    try zova.createVectorStore(extra);
    {
        const before = try d.tmp.dir.readFileAlloc(std.testing.io, "s31.zova", gpa, .limited(16 << 20));
        defer gpa.free(before);
        try std.testing.expectError(error.BoundStoreLimit, a.bindNamedStore(.vector, "s31", extra));
        const after = try d.tmp.dir.readFileAlloc(std.testing.io, "s31.zova", gpa, .limited(16 << 20));
        defer gpa.free(after);
        try std.testing.expectEqualSlices(u8, before, after);
    }
    try std.testing.expectError(error.BoundStoreLimit, a.splitObjectStore(try d.path("objects.zova")));
    try std.testing.expectError(error.FileNotFound, d.tmp.dir.access(std.testing.io, "objects.zova", .{}));
    try std.testing.expectEqual(@as(usize, zova.max_bound_store_slot), try storeCount(&r));

    // Writes reach the last store while the reader stays open.
    const last = try vectorsOf(&a, "s30");
    try last.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
    try last.putVector("c", "k", .{ .f32 = &.{ 1, 1 } });
    try std.testing.expect(try (try vectorsOf(&r, "s30")).hasVectorCollection("c"));

    // Unbinding s5 frees slot 5 for the next bind.
    try a.unbindNamedStore(.vector, "s5");
    try a.bindNamedStore(.vector, "s31", extra);
    try std.testing.expectEqual(@as(u8, 5), (try r.storeView(.vector, "s31")).slot);
    try std.testing.expectEqual(@as(usize, zova.max_bound_store_slot), try storeCount(&r));
    try expectHealthy(&a);
    try expectHealthy(&r);
}

test "a split moves main's graph into a new store while a reader keeps the set open" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    const graphs = try d.path("graphs.zova");
    try createSet(main, try d.path("store.zova"));
    {
        var db = try Database.open(main);
        defer db.deinit();
        try db.createGraph("g");
        try db.putGraphNode(.{ .graph_name = "g", .node_id = "n1", .kind = "k" });
    }
    var a = try Database.open(main);
    defer a.deinit();
    var r = try Database.openWithOptions(main, .{ .read_only = true });
    defer r.deinit();
    try std.testing.expect(try r.hasGraphNode("g", "n1"));

    const result = try a.splitNamedStore(.graph, "default", graphs);
    try std.testing.expect(result.graph.verified);
    try std.testing.expectEqual(@as(usize, 2), try storeCount(&r));
    try std.testing.expect(try r.hasGraphNode("g", "n1"));
    try a.putGraphNode(.{ .graph_name = "g", .node_id = "n2", .kind = "k" });
    try std.testing.expect(try r.hasGraphNode("g", "n2"));
    try expectHealthy(&a);
    try expectHealthy(&r);
}

test "a split takes an existing file only when it is an unused store of its kind (#672)" {
    if (!cwal_set.available) return error.SkipZigTest;
    const File = enum { unused, with_row, with_table, was_bound, bound_elsewhere, other_kind, plain_database, not_a_database };
    for (std.enums.values(File)) |file| {
        errdefer std.debug.print("existing file: {t}\n", .{file});
        var d = Dir.init();
        defer d.deinit();
        const main = try d.path("main.zova");
        const objects = try d.path("objects.zova");
        const elsewhere = try d.path("elsewhere.zova");
        switch (file) {
            .unused => try zova.createObjectStore(objects),
            .with_table => {
                try zova.createObjectStore(objects);
                var store = try sqlite.Database.open(objects);
                defer store.deinit();
                try store.exec("create table mine(x)");
            },
            .with_row, .was_bound, .bound_elsewhere => {
                try zova.createObjectStore(objects);
                var other = try Database.create(elsewhere);
                defer other.deinit();
                try other.bindObjectStore(objects);
                if (file == .with_row) _ = try other.putObject("a row of the other set");
                if (file != .bound_elsewhere) try other.unbindObjectStore();
            },
            .other_kind => try zova.createVectorStore(objects),
            .plain_database => {
                var plain = try sqlite.Database.open(objects);
                defer plain.deinit();
                try plain.exec("create table mine(x)");
            },
            .not_a_database => try d.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "objects.zova", .data = &@as([4096]u8, @splat('x')) }),
        }

        var a = try Database.create(main);
        defer a.deinit();
        const id = try a.putObject("a row of main");
        if (file == .unused) {
            _ = try a.splitObjectStore(objects);
            try std.testing.expectEqual(@as(usize, 1), try storeCount(&a));
        } else {
            const before = try d.tmp.dir.readFileAlloc(std.testing.io, "objects.zova", gpa, .limited(16 << 20));
            defer gpa.free(before);
            _ = zova.takeErrorDetail(error.DestinationExists);
            try std.testing.expectError(error.DestinationExists, a.splitObjectStore(objects));
            const detail = zova.takeErrorDetail(error.DestinationExists) orelse return error.NoDetail;
            try std.testing.expect(std.mem.indexOf(u8, detail, "main still has every row") != null);
            const after = try d.tmp.dir.readFileAlloc(std.testing.io, "objects.zova", gpa, .limited(16 << 20));
            defer gpa.free(after);
            try std.testing.expectEqualSlices(u8, before, after);
            try std.testing.expectEqual(@as(usize, 0), try storeCount(&a));
        }
        try std.testing.expect(try a.hasObject(id));
        try expectHealthy(&a);
    }
}

// ---------------------------------------------------------------------------
// Child processes: crashes at each membership step, partial and whole
// ---------------------------------------------------------------------------

const Outcome = cwal_child.Outcome;

const Op = enum { bind, unbind, split };

/// One set's files. `extra` is the store the operation binds, splits into
/// or unbinds; `t` is a second store an unbind keeps.
const Case = struct {
    d: *Dir,
    op: Op,
    main: [:0]const u8,
    store: [:0]const u8,
    extra: [:0]const u8,
    t: [:0]const u8,
    /// `extra`'s bound_set_id before the operation (bind and split: none).
    set_id_before: ?[64]u8 = null,

    fn init(d: *Dir, op: Op) !Case {
        return .{
            .d = d,
            .op = op,
            .main = try d.path("main.zova"),
            .store = try d.path("store.zova"),
            .extra = try d.path("extra.zova"),
            .t = try d.path("t.zova"),
        };
    }

    /// bind: main and `default`. split: the same, with a graph in main.
    /// unbind: main, `default`, `extra` and `t`, after a commit over
    /// `extra` and `t` (section 3.1: T's newest marker names S).
    /// `stale`: `extra` was in another set before (section 3.2).
    fn setup(case: *Case, stale: bool) !void {
        try createSet(case.main, case.store);
        switch (case.op) {
            .bind => {
                try zova.createVectorStore(case.extra);
                if (stale) try makeStale(case.d, case.extra);
            },
            .split => {
                var db = try Database.open(case.main);
                defer db.deinit();
                try db.createGraph("g");
                try db.putGraphNode(.{ .graph_name = "g", .node_id = "n1", .kind = "k" });
            },
            .unbind => {
                try zova.createVectorStore(case.extra);
                try zova.createVectorStore(case.t);
                var db = try Database.open(case.main);
                defer db.deinit();
                try db.bindNamedStore(.vector, "extra", case.extra);
                try db.bindNamedStore(.vector, "t", case.t);
                const s = try vectorsOf(&db, "extra");
                const t = try vectorsOf(&db, "t");
                try s.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
                try t.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
                try db.begin();
                try s.putVector("c", "st", .{ .f32 = &.{ 1, 1 } });
                try t.putVector("c", "st", .{ .f32 = &.{ 2, 2 } });
                try db.commit();
            },
        }
        if (case.op == .bind) case.set_id_before = try boundSetId(case.extra);
    }

    /// Start a child process that runs the operation with `env` set.
    fn spawn(case: *const Case, env: []const [2][]const u8) !test_child.Child {
        return cwal_child.spawn(run, .{ case.op, case.main, case.extra }, .{ .env = env });
    }

    fn run(op: Op, main: [:0]const u8, extra: [:0]const u8) !void {
        var db = try Database.open(main);
        defer db.deinit();
        switch (op) {
            .bind => try db.bindNamedStore(.vector, "extra", extra),
            .split => _ = try db.splitNamedStore(.graph, "default", extra),
            .unbind => try db.unbindNamedStore(.vector, "extra"),
        }
    }

    /// Whether the operation's store is listed: the new set.
    fn changed(case: *const Case, db: *Database) !bool {
        const kind: zova.StoreKind = if (case.op == .split) .graph else .vector;
        const name = if (case.op == .split) "default" else "extra";
        const listed = if (db.storeView(kind, name)) |_| true else |err| switch (err) {
            error.BoundStoreNotFound => false,
            else => return err,
        };
        return if (case.op == .unbind) !listed else listed;
    }
};

/// Make `path` a store that was in another set before: bound there, many
/// cross-file commits so its marker names that set's members with a high
/// number, then unbound.
fn makeStale(d: *Dir, path: [:0]const u8) !void {
    const other_main = try d.path("other.zova");
    try createSet(other_main, try d.path("other-store.zova"));
    var db = try Database.open(other_main);
    defer db.deinit();
    try db.bindNamedStore(.vector, "x", path);
    const x = try vectorsOf(&db, "x");
    try x.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
    var key_buf: [16]u8 = undefined;
    for (0..40) |i| {
        const key = try std.fmt.bufPrint(&key_buf, "k{d}", .{i});
        try db.begin();
        try x.putVector("c", key, .{ .f32 = &.{ 1, 1 } });
        try db.putVector("v", key, .{ .f32 = &.{ 1, 1 } });
        try db.commit();
    }
    try db.unbindNamedStore(.vector, "x");
}

/// `path`'s bound_set_id, read outside any set.
fn boundSetId(path: [:0]const u8) !?[64]u8 {
    var db = try sqlite.Database.open(path);
    defer db.deinit();
    var stmt = try db.prepare("select value from _zova_meta where key = 'bound_set_id'");
    defer stmt.deinit();
    if (try stmt.step() != .row) return null;
    const text = stmt.columnText(0);
    if (text.len != 64) return null;
    var out: [64]u8 = undefined;
    @memcpy(&out, text);
    return out;
}

/// The membership state a crash may leave: the old set, the new one, or
/// either (inside the window, where recovery decides).
const Expect = enum { old, new, either };

pub var violation_buf: [512]u8 = undefined;

/// I3 and the checks after a crash, from a fresh handle once every
/// handle of the crashed run is gone: the set opens, is healthy, holds the
/// old or the new membership as `expect` allows, keeps the data of both
/// states, and the store's file agrees with main's row (atomicity). Null,
/// or what was violated.
fn verify(case: *const Case, expect: Expect) ?[]const u8 {
    verifyInner(case, expect) catch |err| {
        if (std.mem.indexOfScalar(u8, &violation_buf, 0) == null or violation_buf[0] == 0)
            return std.fmt.bufPrint(&violation_buf, "{s}", .{@errorName(err)}) catch "violation";
        return std.mem.sliceTo(&violation_buf, 0);
    };
    return null;
}

pub fn fail(comptime fmt: []const u8, args: anytype) error{Violation} {
    _ = std.fmt.bufPrintSentinel(&violation_buf, fmt, args, 0) catch {};
    return error.Violation;
}

fn verifyInner(case: *const Case, expect: Expect) !void {
    violation_buf[0] = 0;
    var row_set_id: ?[64]u8 = null;
    var changed: bool = undefined;
    {
        var db = Database.open(case.main) catch |err| return fail("open: {s}", .{@errorName(err)});
        defer db.deinit();
        expectHealthy(&db) catch |err| return fail("unhealthy: {s}", .{@errorName(err)});
        changed = try case.changed(&db);
        switch (expect) {
            .old => if (changed) return fail("new set where only the old one may be", .{}),
            .new => if (!changed) return fail("old set where only the new one may be", .{}),
            .either => {},
        }
        // Both states keep the data.
        if (!try db.hasVectorCollection("v")) return fail("default store lost v", .{});
        switch (case.op) {
            .split => if (!try db.hasGraphNode("g", "n1")) return fail("graph node lost", .{}),
            .unbind => {
                if (!try (try vectorsOf(&db, "t")).hasVectorCollection("c")) return fail("t lost c", .{});
                if (!changed and !try (try vectorsOf(&db, "extra")).hasVectorCollection("c")) return fail("extra lost c", .{});
            },
            .bind => {},
        }
        if (case.op == .bind and changed) {
            var list = try db.listStores(gpa);
            defer list.deinit(gpa);
            for (list.items) |*info| {
                if (!std.mem.eql(u8, info.name, "extra")) continue;
                if (info.bound_set_id.len == 64) row_set_id = info.bound_set_id[0..64].*;
            }
        }
        // A write and a read on every member still work.
        try db.putVector("v", "after", .{ .f32 = &.{ 0, 0 } });
    }
    if (case.op == .bind) {
        // Atomicity: the store's file has the activation exactly when main
        // has the row.
        const id = try boundSetId(case.extra);
        if (changed) {
            if (!std.meta.eql(id, row_set_id)) return fail("store's bound_set_id differs from main's row", .{});
        } else if (!std.meta.eql(id, case.set_id_before)) {
            return fail("store kept a rolled-back activation", .{});
        }
        // I4: the old set left the file free; it binds now.
        if (!changed) {
            var db = try Database.open(case.main);
            defer db.deinit();
            db.bindNamedStore(.vector, "extra", case.extra) catch |err| return fail("rebind after crash: {s}", .{@errorName(err)});
        }
    }
    // The same split can be repeated: it takes the file the first one left,
    // if any (#672).
    if (case.op == .split and !changed) {
        var db = try Database.open(case.main);
        defer db.deinit();
        _ = db.splitNamedStore(.graph, "default", case.extra) catch |err| return fail("split again after crash: {s}", .{@errorName(err)});
        if (!try db.hasGraphNode("g", "n1")) return fail("graph node lost by the second split", .{});
    }
}

const bind_points = [_]struct { []const u8, Expect }{
    .{ "bind-gate", .old },
    .{ "bind-prepared", .old },
    .{ "bind-pending", .old },
    .{ "bind-attached", .old },
    .{ "bind-window", .old },
    .{ "bind-committed", .new },
    .{ "bind-checkpointed", .new },
};

const unbind_points = [_]struct { []const u8, Expect }{
    .{ "unbind-gate", .old },
    .{ "unbind-window", .old },
    .{ "unbind-committed", .new },
    .{ "unbind-checkpointed", .new },
};

/// Run the case's operation in a child process, to its end.
fn runCase(case: *const Case, env: []const [2][]const u8) !Outcome {
    var child = try case.spawn(env);
    return cwal_child.outcome(&child);
}

/// Kill the handle running `op` at `point`. `partial`: another writer has
/// the set open throughout, keeps writing after the death (#314's death
/// check and fence recovery) and must see the same membership state.
fn crashAt(op: Op, point: []const u8, expect: Expect, partial: bool, env_extra: []const [2][]const u8, stale: bool) !?[]const u8 {
    var d = Dir.init();
    defer d.deinit();
    var case = try Case.init(&d, op);
    try case.setup(stale);
    var env: [8][2][]const u8 = undefined;
    env[0] = .{ "CWAL_KILL", point };
    for (env_extra, 1..) |kv, i| env[i] = kv;
    var outcome: Outcome = undefined;
    if (partial) {
        var w = try Database.openWithOptions(case.main, .{ .busy_timeout_ms = 10_000 });
        defer w.deinit();
        outcome = try runCase(&case, env[0 .. env_extra.len + 1]);
        w.putVector("v", "w", .{ .f32 = &.{ 1, 1 } }) catch |err| return fail("survivor write: {s}", .{@errorName(err)});
        const changed = try case.changed(&w);
        if (expect == .old and changed) return fail("survivor sees the new set", .{});
        if (expect == .new and !changed) return fail("survivor sees the old set", .{});
        expectHealthy(&w) catch |err| return fail("survivor unhealthy: {s}", .{@errorName(err)});
    } else outcome = try runCase(&case, env[0 .. env_extra.len + 1]);
    if (outcome != .killed) return fail("{s} not reached ({s})", .{ point, @tagName(outcome) });
    return verify(&case, expect);
}

fn expectNoViolation(v: ?[]const u8, label: []const u8) !void {
    if (v) |text| {
        std.debug.print("{s}: {s}\n", .{ label, text });
        return error.TestUnexpectedResult;
    }
}

test "a bind, a split and an unbind killed at each step leave the old set or the new one" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |partial| {
        for (bind_points) |p| {
            try expectNoViolation(try crashAt(.bind, p[0], p[1], partial, &.{}, false), p[0]);
            try expectNoViolation(try crashAt(.split, p[0], p[1], partial, &.{}, false), p[0]);
        }
        for (unbind_points) |p| try expectNoViolation(try crashAt(.unbind, p[0], p[1], partial, &.{}, false), p[0]);
    }
}

test "section 3.2: a store that was in another set before binds, and a crash after its grow leaves the old set" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]bool{ false, true }) |partial| {
        for (bind_points) |p| try expectNoViolation(try crashAt(.bind, p[0], p[1], partial, &.{}, true), p[0]);
    }
}

test "mutation no-prepare-truncate: a stale store marker is caught after a crash" {
    if (!cwal_set.available) return error.SkipZigTest;
    const env = [_][2][]const u8{.{ "CWAL_MUTATE", "no-prepare-truncate" }};
    var caught: usize = 0;
    for ([_][]const u8{ "bind-attached", "bind-window" }) |point| {
        if (try crashAt(.bind, point, .old, false, &env, true)) |text| {
            std.debug.print("no-prepare-truncate at {s}: {s}\n", .{ point, text });
            caught += 1;
        }
    }
    try std.testing.expect(caught > 0);
}

/// Crash the operation at every CWAL event in turn (`CWAL_CRASH_AT`), with
/// or without power loss, until it finishes. Returns the violations. With
/// power loss and no mutation, once per power-loss round
/// (`cwal.PowerLossRounds`).
fn sweep(op: Op, env_extra: []const [2][]const u8, powerloss_seed: ?u64, stride: u64, max_runs: usize) !usize {
    var mutation: []const u8 = cwal.fault.mutate;
    for (env_extra) |kv| {
        if (std.mem.eql(u8, kv[0], "CWAL_MUTATE") and kv[1].len != 0) mutation = kv[1];
    }
    var violations: usize = 0;
    var rounds: cwal.PowerLossRounds = .init(powerloss_seed != null, mutation);
    while (rounds.next()) |_| violations += try sweepFrom(op, env_extra, powerloss_seed, 1, stride, max_runs);
    return violations;
}

fn sweepFrom(op: Op, env_extra: []const [2][]const u8, powerloss_seed: ?u64, first: u64, stride: u64, max_runs: usize) !usize {
    var violations: usize = 0;
    var at: u64 = first;
    var runs: usize = 0;
    events: while (runs < max_runs) : ({
        at += stride;
        runs += 1;
    }) {
        // Every outcome of a small power loss (`cwal.PowerLossOutcomes`).
        var outcomes: cwal.PowerLossOutcomes = .init(at);
        while (outcomes.next()) {
            var d = Dir.init();
            defer d.deinit();
            var case = try Case.init(&d, op);
            try case.setup(false);
            var at_buf: [24]u8 = undefined;
            var seed_buf: [24]u8 = undefined;
            var env: [8][2][]const u8 = undefined;
            var n: usize = 0;
            env[n] = .{ "CWAL_CRASH_AT", try std.fmt.bufPrintSentinel(&at_buf, "{d}", .{at}, 0) };
            n += 1;
            if (powerloss_seed) |seed| {
                env[n] = .{ "CWAL_POWERLOSS", "1" };
                env[n + 1] = .{ "CWAL_SEED", try std.fmt.bufPrintSentinel(&seed_buf, "{d}", .{seed + at}, 0) };
                n += 2;
            }
            for (env_extra) |kv| {
                env[n] = kv;
                n += 1;
            }
            const outcome = try runCase(&case, env[0..n]);
            if (outcome == .failed) {
                violations += 1;
                std.debug.print("{s} crash at {d}: the operation failed\n", .{ @tagName(op), at });
                continue :events;
            }
            // Finished: the operation completed before event `at`.
            const expect: Expect = if (outcome == .finished) .new else .either;
            if (verify(&case, expect)) |text| {
                violations += 1;
                std.debug.print("{s} crash at {d}{s}: {s}\n", .{ @tagName(op), at, if (powerloss_seed != null) " (power loss)" else "", text });
            }
            if (outcome == .finished) break :events;
        }
    }
    return violations;
}

test "a bind, a split and an unbind crashed at every CWAL event keep I3 and atomicity" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Op{ .bind, .split, .unbind }) |op| {
        try std.testing.expectEqual(@as(usize, 0), try sweep(op, &.{}, null, 1, 4000));
    }
}

test "a bind, a split and an unbind crashed with power loss keep I3 and atomicity" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Op{ .bind, .split, .unbind }) |op| {
        try std.testing.expectEqual(@as(usize, 0), try sweep(op, &.{}, 7, 3, 4000));
    }
}

test "mutation no-wal-listing: a crashed bind is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    // The pending key and the activation's row reach main's database file
    // only at a later checkpoint; an opener that reads that file alone
    // misses the store, whose marker then goes unread. The opener runs
    // here, in the verifying process.
    setMutation("no-wal-listing");
    defer setMutation("");
    const caught = try sweep(.bind, &.{}, null, 1, 4000);
    std.debug.print("no-wal-listing: {d} crash points caught\n", .{caught});
    try std.testing.expect(caught > 0);
}

/// A bind's caller (a child process) killed inside its activation commit,
/// at main's WAL sync (probe commit-sync-first): main's frames are written
/// but not published, so main lists the new store only by the pending key.
/// Handle `b` keeps the set open throughout and never attached the store.
/// `b` then writes main, which the dead commit fenced: fence recovery needs
/// every store the commit wrote, and `b` attaches the new one from the key.
/// Null, or `b`'s error.
fn liveFenceAfterBindKill(mutation: [:0]const u8) !?anyerror {
    var d = Dir.init();
    defer d.deinit();
    var case = try Case.init(&d, .bind);
    try case.setup(false);
    var b = try Database.open(case.main);
    defer b.deinit();
    try b.exec("create table z(x)");
    if (try runCase(&case, &.{ .{ "CWAL_CRASH_TAG", "commit-sync-first" }, .{ "CWAL_CRASH_AT", "1" } }) != .killed) return error.TestUnexpectedResult;
    // The mutation applies to b, the handle that recovers the fence.
    setMutation(mutation);
    defer setMutation("");
    var tries: usize = 0;
    while (true) : (tries += 1) {
        b.exec("insert into z values (1)") catch |err| switch (err) {
            error.Busy, error.Locked, error.Conflict => {
                if (tries > 200) return @as(?anyerror, err);
                sleepMs(5);
                continue;
            },
            else => return @as(?anyerror, err),
        };
        break;
    }
    try expectHealthy(&b);
    var stmt = try b.sqlite_db.prepare("select count(*) from z");
    defer stmt.deinit();
    try std.testing.expect(try stmt.step() == .row);
    try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(0));
    return null;
}

test "a live handle recovers a bind killed inside its activation window; mutation skip-pending-key is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    try std.testing.expectEqual(@as(?anyerror, null), try liveFenceAfterBindKill(""));
    const caught = try liveFenceAfterBindKill("skip-pending-key");
    std.debug.print("skip-pending-key: {s}\n", .{if (caught) |err| @errorName(err) else "not caught"});
    try std.testing.expect(caught != null);
}

// ---------------------------------------------------------------------------
// Retention (sections 3.3, 4.7) and the two release-early mutations
// ---------------------------------------------------------------------------

pub fn setMutation(value: [:0]const u8) void {
    cwal_child.setHooks(&.{.{ "CWAL_MUTATE", value }});
}

/// Bind `path` into `other` as `extra`: true if refused with MemberOwned.
fn claimRefused(other: *Database, path: [:0]const u8) !bool {
    return claimRefusedAs(other, .vector, path);
}

fn claimRefusedAs(other: *Database, kind: zova.StoreKind, path: [:0]const u8) !bool {
    other.bindNamedStore(kind, "extra", path) catch |err| switch (err) {
        error.MemberOwned => return true,
        else => return err,
    };
    return false;
}

var pin_reader: ?*Database = null;
var pin_armed = false;
var pin_failed: ?anyerror = null;

/// Begin `pin_reader`'s read at the first commit the binder closes once
/// armed: the bind's key commit.
fn pinAfterFirstCommit(name: []const u8) void {
    if (!pin_armed or !std.mem.eql(u8, name, "closed")) return;
    pin_armed = false;
    const r = pin_reader orelse return;
    r.exec("begin") catch |err| {
        pin_failed = err;
        return;
    };
    _ = rowCount(r) catch |err| {
        pin_failed = err;
    };
}

/// A second writer of main that, once armed, creates a graph in main at
/// the bind's pending key: the activation's check then finds main's own
/// graph tables in use and refuses to bind a first graph store.
var graph_writer: ?*Database = null;
var graph_writer_armed = false;
var graph_writer_failed: ?anyerror = null;

fn pinThenWriteGraphAtPending(name: []const u8) void {
    pinAfterFirstCommit(name);
    if (!graph_writer_armed or !std.mem.eql(u8, name, "bind-pending")) return;
    graph_writer_armed = false;
    const w = graph_writer orelse return;
    w.createGraph("g") catch |err| {
        graph_writer_failed = err;
    };
}

/// Section 3.3: a bind that fails after its pending key (another writer
/// creates a graph in main between the key and the activation, so the
/// activation refuses the set's first graph store) is undone and keeps the
/// store until main's checkpoint passes the undo. Reader `r2` pins main between the key and its delete,
/// so a checkpoint copies the key, not the delete, into main's database
/// file. Null, or what was violated: another set took the store, and an
/// opener of this set, which lists the store from main's file, fails.
fn undoRetention() !?[]const u8 {
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    const other_main = try d.path("other.zova");
    const extra = try d.path("extra.zova");
    try createSet(main, try d.path("store.zova"));
    try createSet(other_main, try d.path("other-store.zova"));
    try zova.createGraphStore(extra);

    var a = try Database.open(main);
    defer a.deinit();
    var r2 = try Database.openWithOptions(main, .{ .read_only = true });
    defer r2.deinit();
    var other = try Database.open(other_main);
    defer other.deinit();
    var w = try Database.open(main);
    defer w.deinit();

    pin_reader = &r2;
    pin_failed = null;
    pin_armed = true;
    graph_writer = &w;
    graph_writer_failed = null;
    graph_writer_armed = true;
    cwal.test_delay.point_hook = pinThenWriteGraphAtPending;
    const bound = a.bindNamedStore(.graph, "extra", extra);
    cwal.test_delay.point_hook = null;
    pin_armed = false;
    const wrote = !graph_writer_armed;
    graph_writer_armed = false;
    if (pin_failed) |err| return err;
    if (graph_writer_failed) |err| return err;
    if (!wrote) return error.TestUnexpectedResult;
    // The activation refuses the graph store after the key: main's own
    // graph tables are no longer empty.
    if (bound) |_| return error.TestUnexpectedResult else |err| if (err != error.BoundStoreExists) return err;
    try std.testing.expectEqual(@as(usize, 1), try storeCount(&a));

    const refused = try claimRefusedAs(&other, .graph, extra);
    // Copies main's WAL up to r2's snapshot: the key, not its delete.
    _ = try a.checkpoint(.passive);
    var violation: ?[]const u8 = null;
    if (Database.open(main)) |opened| {
        var fresh = opened;
        fresh.deinit();
    } else |err| violation = try std.fmt.bufPrint(&violation_buf, "opener failed: {s}", .{@errorName(err)});
    if (!refused and violation == null) violation = "another set took the store while main's file listed it";
    try r2.exec("commit");
    if (refused) {
        // Main's checkpoint now passes the undo: the store is given up.
        _ = try a.checkpoint(.full);
        try a.putVector("v", "x", .{ .f32 = &.{ 1, 1 } });
        try std.testing.expect(!try claimRefusedAs(&other, .graph, extra));
    }
    return violation;
}

/// Unbind's retention (4.7): with reader `r` pinning main since the bind's
/// key, an unbind detaches the store but keeps it until main's checkpoint
/// passes the removal. Null, or what was violated.
fn unbindRetention() !?[]const u8 {
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    const other_main = try d.path("other.zova");
    const extra = try d.path("extra.zova");
    try createSet(main, try d.path("store.zova"));
    try createSet(other_main, try d.path("other-store.zova"));
    try zova.createVectorStore(extra);

    var a = try Database.open(main);
    defer a.deinit();
    var r = try Database.openWithOptions(main, .{ .read_only = true });
    defer r.deinit();
    var other = try Database.open(other_main);
    defer other.deinit();

    // r's read begins after the key's commit and before the grow, so r
    // never attaches the store and pins main short of the activation.
    hook_reader = &r;
    hook_rows = null;
    hook_failed = null;
    cwal.test_delay.point_hook = beginReaderAtPending;
    const bound = a.bindNamedStore(.vector, "extra", extra);
    cwal.test_delay.point_hook = null;
    if (hook_failed) |err| return err;
    try bound;
    try a.unbindNamedStore(.vector, "extra");

    const refused = try claimRefused(&other, extra);
    var violation: ?[]const u8 = null;
    // Main's file still lists the store (the key): an opener claims it.
    if (Database.open(main)) |opened| {
        var fresh = opened;
        fresh.deinit();
    } else |err| violation = try std.fmt.bufPrint(&violation_buf, "opener failed: {s}", .{@errorName(err)});
    if (!refused and violation == null) violation = "another set took the store while main's file listed it";
    try r.exec("commit");
    if (refused) {
        _ = try a.checkpoint(.full);
        try a.putVector("v", "x", .{ .f32 = &.{ 1, 1 } });
        try std.testing.expect(!try claimRefused(&other, extra));
    }
    return violation;
}

/// #295 section 9.3: kill `op` at `point`, then let another set claim the
/// operation's store while main's database file may still list it, and
/// open the set. Returns the claiming bind's error, after checking that the
/// set opened healthy with the store, or null, after checking that it opened
/// healthy without it.
fn openAfterClaim(op: Op, point: [:0]const u8) !?anyerror {
    var d = Dir.init();
    defer d.deinit();
    var case = try Case.init(&d, op);
    try case.setup(false);
    if (try runCase(&case, &.{.{ "CWAL_KILL", point }}) != .killed) return error.TestUnexpectedResult;
    const other_main = try d.path("other.zova");
    try createSet(other_main, try d.path("other-store.zova"));
    var other = try Database.open(other_main);
    defer other.deinit();
    other.bindNamedStore(.vector, "extra", case.extra) catch |err| {
        // Refused (#716): the store is still this set's.
        var db = try Database.open(case.main);
        defer db.deinit();
        try expectHealthy(&db);
        try std.testing.expect(try (try vectorsOf(&db, "extra")).hasVectorCollection("c"));
        return @as(?anyerror, err);
    };
    var db = try Database.open(case.main);
    defer db.deinit();
    try expectHealthy(&db);
    try std.testing.expectError(error.BoundStoreNotFound, db.storeView(.vector, "extra"));
    try db.putVector("v", "after", .{ .f32 = &.{ 0, 0 } });
    if (op == .unbind) try std.testing.expect(try (try vectorsOf(&db, "t")).hasVectorCollection("c"));
    return null;
}

test "section 9.3: after a crash, another set can claim a store only once main no longer lists it" {
    if (!cwal_set.available) return error.SkipZigTest;
    // The removal committed but main's database file still has the row:
    // the listing is stale, and the set opens without the store.
    try std.testing.expectEqual(@as(?anyerror, null), try openAfterClaim(.unbind, "unbind-committed"));
    // Still a member (row): the other set's bind is refused.
    try std.testing.expectEqual(@as(?anyerror, error.MemberOwned), try openAfterClaim(.unbind, "unbind-gate"));
    // Only a dead bind's key lists it: the store is the other set's (#710).
    try std.testing.expectEqual(@as(?anyerror, null), try openAfterClaim(.bind, "bind-pending"));
}

test "section 3.3: a bind undone after its pending key keeps the store until main's checkpoint" {
    if (!cwal_set.available) return error.SkipZigTest;
    try expectNoViolation(try undoRetention(), "undo retention");
}

test "an unbind keeps the store until main's checkpoint passes the removal" {
    if (!cwal_set.available) return error.SkipZigTest;
    try expectNoViolation(try unbindRetention(), "unbind retention");
}

test "mutations undo-release-early and own-release-early are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer setMutation("");
    setMutation("undo-release-early");
    const undo = try undoRetention();
    std.debug.print("undo-release-early: {s}\n", .{undo orelse "not caught"});
    try std.testing.expect(undo != null);
    setMutation("own-release-early");
    const own = try unbindRetention();
    std.debug.print("own-release-early: {s}\n", .{own orelse "not caught"});
    try std.testing.expect(own != null);
}

// ---------------------------------------------------------------------------
// I2 at the window's close, and the generation-outside-window mutation
// ---------------------------------------------------------------------------

fn waitFor(path: [:0]const u8) !void {
    var waited: usize = 0;
    while (!os.exists(path)) : (waited += 1) {
        if (waited > 15_000) return error.Timeout;
        sleepMs(1);
    }
}

/// Pause the binder (a child process) right after its activation's
/// window closed: at `op-late` under the mutation, else after the second
/// commit's close. A reader that looks then must see the row and the
/// store together, or neither. It also looks once between the two commits:
/// one that refreshes only after the second takes the store list from its
/// own cut, and is right whenever the generation changes (#644). Null, or
/// what was violated.
fn windowCloseView(mutate: bool) !?[]const u8 {
    var d = Dir.init();
    defer d.deinit();
    var case = try Case.init(&d, .bind);
    try case.setup(false);
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrintSentinel(&dir_buf, ".zig-cache/tmp/{s}", .{d.tmp.sub_path[0..]}, 0);
    const point: [:0]const u8 = if (mutate) "bind-attached,op-late" else "bind-attached,closed:2";
    const name = if (mutate) "op-late" else "closed";
    var env = [_][2][]const u8{
        .{ "CWAL_PAUSE", point },
        .{ "CWAL_PAUSE_DIR", dir },
        .{ "CWAL_LABEL", "b" },
        .{ "CWAL_MUTATE", if (mutate) "generation-outside-window" else "" },
    };
    var r = try Database.openWithOptions(case.main, .{ .read_only = true });
    defer r.deinit();
    var child = try case.spawn(&env);
    defer child.kill();
    var path_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    try waitFor(try std.fmt.bufPrintSentinel(&path_buf, "{s}/b.bind-attached.reached", .{dir}, 0));
    try std.testing.expectEqual(@as(i64, 1), try rowCount(&r));
    os.close(try os.open(try std.fmt.bufPrintSentinel(&path_buf, "{s}/b.bind-attached.go", .{dir}, 0), .{ .access = .write, .create = true }));
    try waitFor(try std.fmt.bufPrintSentinel(&path_buf, "{s}/b.{s}.reached", .{ dir, name }, 0));
    const rows = try rowCount(&r);
    const listed = if (r.storeView(.vector, "extra")) |_| true else |err| switch (err) {
        error.BoundStoreNotFound => false,
        else => return err,
    };
    var violation: ?[]const u8 = null;
    if ((rows == 2) != listed) violation = try std.fmt.bufPrint(&violation_buf, "I2: {d} rows, store {s}", .{ rows, if (listed) "routed" else "not routed" });
    const go = try std.fmt.bufPrintSentinel(&path_buf, "{s}/b.{s}.go", .{ dir, name }, 0);
    os.close(try os.open(go, .{ .access = .write, .create = true }));
    if (try cwal_child.outcome(&child) != .finished) return error.TestUnexpectedResult;
    return violation;
}

test "a reader at the activation's window close sees the row and the store together; generation-outside-window is caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    try expectNoViolation(try windowCloseView(false), "window close");
    const caught = try windowCloseView(true);
    std.debug.print("generation-outside-window: {s}\n", .{caught orelse "not caught"});
    try std.testing.expect(caught != null);
}

// ---------------------------------------------------------------------------
// Several writers (sections 7 and 8)
// ---------------------------------------------------------------------------

test "an unbind waits for an open optimistic write to its store; an optimistic transaction begun before an unbind fails at commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    var case = try Case.init(&d, .unbind);
    try case.setup(false);
    var a = try Database.open(case.main);
    defer a.deinit();
    var b = try Database.open(case.main);
    defer b.deinit();
    const bs = try vectorsOf(&b, "extra");

    // b's open write holds its reservation on the store: the unbind waits
    // for it (I5), and runs once b has committed.
    try a.setBusyTimeout(200);
    try b.begin();
    try bs.putVector("c", "occ", .{ .f32 = &.{ 3, 3 } });
    try std.testing.expectError(error.Busy, a.unbindNamedStore(.vector, "extra"));
    try b.commit();
    try a.unbindNamedStore(.vector, "extra");
    try std.testing.expectError(error.BoundStoreNotFound, bs.putVector("c", "occ2", .{ .f32 = &.{ 3, 3 } }));

    // A transaction begun before a membership change commits nothing: its
    // footprint was computed under the older generation (#315).
    try a.bindNamedStore(.vector, "extra", case.extra);
    try b.begin();
    try a.unbindNamedStore(.vector, "extra");
    try b.putVector("v", "occ3", .{ .f32 = &.{ 1, 1 } });
    try std.testing.expectError(error.Conflict, b.commit());
    b.rollback() catch {};
    try std.testing.expect(!try b.hasVector("v", "occ3"));
    try b.putVector("v", "after", .{ .f32 = &.{ 1, 1 } });
    try expectHealthy(&b);
}

const TimedUnbind = struct {
    db: *Database,
    elapsed_ms: u64 = 0,
    result: ?anyerror = null,

    fn run(self: *TimedUnbind) void {
        const start = cwal.monotonicNs();
        self.db.unbindNamedStore(.vector, "extra") catch |err| {
            self.result = err;
        };
        self.elapsed_ms = (cwal.monotonicNs() - start) / std.time.ns_per_ms;
    }
};

test "an unbind's checkpoint does not stall an optimistic writer whose read predates the unbind" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    var case = try Case.init(&d, .unbind);
    try case.setup(false);
    var a = try Database.open(case.main);
    defer a.deinit();
    var b = try Database.open(case.main);
    defer b.deinit();
    try a.setBusyTimeout(3000);
    try b.setBusyTimeout(3000);
    try a.sqlite_db.exec("create table t(x)");

    // b's read pins main's older snapshot, so the unbind's FULL checkpoint
    // of main cannot finish until b ends it; b's first write to main waits
    // for R[main] EX, which each checkpoint attempt holds. The attempts
    // must leave room for b: b writes, fails at commit (#315), and ends
    // its read, and the checkpoint then finishes, well inside the timeout.
    try b.begin();
    try b.sqlite_db.exec("select count(*) from t");
    var unbind: TimedUnbind = .{ .db = &a };
    const thread = try std.Thread.spawn(.{}, TimedUnbind.run, .{&unbind});
    sleepMs(100);
    const write_start = cwal.monotonicNs();
    const wrote = b.sqlite_db.exec("insert into t values (1)");
    const committed = if (wrote) |_| b.commit() else |err| err;
    b.rollback() catch {};
    const write_ms = (cwal.monotonicNs() - write_start) / std.time.ns_per_ms;
    thread.join();
    try std.testing.expectError(error.Conflict, committed);
    try std.testing.expectEqual(@as(?anyerror, null), unbind.result);
    try std.testing.expect(write_ms < 1500);
    try std.testing.expect(unbind.elapsed_ms < 1500);
    try expectHealthy(&b);
}

fn releaseAfter(go: [:0]const u8) void {
    sleepMs(300);
    if (os.open(go, .{ .access = .write, .create = true })) |fd| os.close(fd) else |_| {}
}

test "a declared write waits for an unbind's removal commit, then routes by the new membership" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    var case = try Case.init(&d, .unbind);
    try case.setup(false);
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrintSentinel(&dir_buf, ".zig-cache/tmp/{s}", .{d.tmp.sub_path[0..]}, 0);
    var env = [_][2][]const u8{
        .{ "CWAL_PAUSE", "unbind-window" },
        .{ "CWAL_PAUSE_DIR", dir },
        .{ "CWAL_LABEL", "u" },
    };
    var w = try Database.openWithOptions(case.main, .{ .busy_timeout_ms = 10_000 });
    defer w.deinit();
    const ws = try vectorsOf(&w, "extra");
    const wt = try vectorsOf(&w, "t");
    var child = try case.spawn(&env);
    defer child.kill();
    var path_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    const reached = try std.fmt.bufPrintSentinel(&path_buf, "{s}/u.unbind-window.reached", .{dir}, 0);
    var waited: usize = 0;
    while (!os.exists(reached)) : (waited += 1) {
        if (waited > 15_000) return error.Timeout;
        sleepMs(1);
    }
    var go_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    const go = try std.fmt.bufPrintSentinel(&go_buf, "{s}/u.unbind-window.go", .{dir}, 0);
    const thread = try std.Thread.spawn(.{}, releaseAfter, .{go});
    const started = @as(i128, cwal.monotonicNs());
    try wt.putVector("c", "waited", .{ .f32 = &.{ 4, 4 } });
    const elapsed_ms = @divTrunc(@as(i128, cwal.monotonicNs()) - started, std.time.ns_per_ms);
    thread.join();
    try std.testing.expect(elapsed_ms >= 250);
    try std.testing.expectEqual(Outcome.finished, try cwal_child.outcome(&child));
    try std.testing.expectError(error.BoundStoreNotFound, ws.putVector("c", "late", .{ .f32 = &.{ 5, 5 } }));
    try std.testing.expectEqual(@as(usize, 2), try storeCount(&w));
    try expectHealthy(&w);
}

test "an object writer on another handle fails at finish once its store is unbound" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    const objs = try d.path("objs.zova");
    try createSet(main, try d.path("store.zova"));
    try zova.createObjectStore(objs);
    var a = try Database.open(main);
    defer a.deinit();
    try a.bindNamedStore(.object, "objs", objs);
    var b = try Database.open(main);
    defer b.deinit();
    var writer = try (try (try b.storeView(.object, "objs")).objects()).objectWriter(gpa);
    defer writer.deinit();
    try writer.write("hello");
    try a.unbindNamedStore(.object, "objs");
    if (writer.finish()) |_| {
        return error.TestUnexpectedResult;
    } else |err| switch (err) {
        error.BoundStoreNotFound, error.Busy => {},
        else => return err,
    }
    try b.putVector("v", "after", .{ .f32 = &.{ 1, 1 } });
    try expectHealthy(&b);
}

/// Leave main's database file torn (#356): a page of its schema b-tree is
/// from a later commit than the page that points to it. `r`'s read pins a
/// snapshot, so a PASSIVE checkpoint after a later commit copies only the
/// pages that commit did not touch: it skips page 1, which still points to
/// schema leaves the dropped tables freed and the fill rows reused. SQLite
/// reads the set through main's WAL meanwhile; an `immutable=1` read of the
/// file fails with `Corrupt` until a checkpoint copies the whole WAL.
fn tearMain(a: *Database, r: *Database, main: [:0]const u8) !void {
    var name: [128]u8 = undefined;
    try a.begin();
    for (0..150) |index| {
        const sql = try std.fmt.bufPrintSentinel(&name, "create table pad_{d:0>3}_{s}(x)", .{ index, "pppppppppppppppppppppppppppppppppppppppppppppppppppppppppppp" }, 0);
        try a.sqlite_db.exec(sql);
    }
    try a.commit();
    _ = try a.checkpoint(.full);
    try a.begin();
    for (0..150) |index| {
        const sql = try std.fmt.bufPrintSentinel(&name, "drop table pad_{d:0>3}_{s}", .{ index, "pppppppppppppppppppppppppppppppppppppppppppppppppppppppppppp" }, 0);
        try a.sqlite_db.exec(sql);
    }
    try a.sqlite_db.exec("create table fill(b blob)");
    try a.sqlite_db.exec("with recursive n(i) as (select 1 union all select i + 1 from n where i < 200) insert into fill select randomblob(3000) from n");
    try a.commit();

    try r.exec("begin");
    {
        var stmt = try r.sqlite_db.prepare("select count(*) from main.fill");
        defer stmt.deinit();
        try std.testing.expect(try stmt.step() == .row);
    }
    try a.sqlite_db.exec("create table after_pin(x)");
    _ = try a.checkpoint(.passive);
    try r.exec("commit");

    var file = try cwal_set.openImmutable(main);
    defer file.deinit();
    try std.testing.expectError(error.Corrupt, file.exec("select count(*) from sqlite_schema"));
}

test "#356: a bind after a partial checkpoint of main left its database file torn" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    const extra = try d.path("extra.zova");
    try createSet(main, try d.path("store.zova"));
    try zova.createVectorStore(extra);

    var a = try Database.open(main);
    defer a.deinit();
    var r = try Database.openWithOptions(main, .{ .read_only = true });
    defer r.deinit();
    try tearMain(&a, &r, main);

    // The raw probes of main's commit protocol read the file too.
    try std.testing.expectEqual(zova.CommitProtocolProbe.cwal2, try zova.classifyCommitProtocol(main));
    try std.testing.expectError(error.NoMigrationPath, zova.migrateDatabase(main, try d.path("migrated.zova"), .{}));
    try std.testing.expectEqual(@as(?zova.MigrationRefusal, .zova2), zova.migrationRefusal(main));
    // So does a read-only open in a directory this process cannot write.
    {
        const dir = std.fs.path.dirname(main).?;
        try chmod(dir, 0o555);
        defer chmod(dir, 0o755) catch {};
        var ro = try Database.openWithOptions(main, .{ .read_only = true });
        defer ro.deinit();
        try std.testing.expectEqual(@as(usize, 1), try storeCount(&ro));
    }

    // Such an open reads the stores only afterwards, and still refuses one on
    // a network filesystem.
    {
        defer filesystem.test_network_file = null;
        filesystem.test_network_file = "store.zova";
        try std.testing.expectError(error.UnsupportedFilesystem, Database.open(main));
        try std.testing.expectError(error.UnsupportedFilesystem, Database.openWithOptions(main, .{ .read_only = true }));
    }

    try a.bindNamedStore(.vector, "extra", extra);
    try std.testing.expectEqual(@as(usize, 2), try storeCount(&a));
    try std.testing.expectEqual(@as(usize, 2), try storeCount(&r));
    try expectHealthy(&a);
}

test "#356: a bind and an open while main's database file still lists an unbound store whose file is gone" {
    if (!cwal_set.available) return error.SkipZigTest;
    // r has the store's file open, and Windows deletes no such file. The
    // next test gets there without r.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    const extra = try d.path("extra.zova");
    const other = try d.path("other.zova");
    try createSet(main, try d.path("store.zova"));
    try zova.createVectorStore(extra);
    try zova.createVectorStore(other);

    var a = try Database.open(main);
    defer a.deinit();
    try a.bindNamedStore(.vector, "extra", extra);
    var r = try Database.openWithOptions(main, .{ .read_only = true });
    defer r.deinit();

    // r's read pins main at the binding row, so the unbind's FULL
    // checkpoint of main cannot finish: the file keeps listing extra.
    try a.setBusyTimeout(200);
    try r.exec("begin");
    try std.testing.expectEqual(@as(i64, 2), try rowCount(&r));
    try a.unbindNamedStore(.vector, "extra");
    try os.unlink(extra);

    try a.bindNamedStore(.vector, "other", other);
    try std.testing.expectEqual(@as(usize, 2), try storeCount(&a));
    var opened = try Database.openWithOptions(main, .{ .read_only = true });
    try std.testing.expectEqual(@as(usize, 2), try storeCount(&opened));
    opened.deinit();
    try r.exec("commit");
    try std.testing.expectEqual(@as(usize, 2), try storeCount(&r));
    try expectHealthy(&a);
}

test "#356: an open and a bind after an unbind killed before its checkpoint, whose store's file is gone" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    var case = try Case.init(&d, .unbind);
    try case.setup(false);
    const other = try d.path("other.zova");
    try zova.createVectorStore(other);
    if (try runCase(&case, &.{.{ "CWAL_KILL", "unbind-committed" }}) != .killed) return error.PointNotReached;
    {
        // Main's file alone still lists the three stores.
        var file = try cwal_set.openImmutable(case.main);
        defer file.deinit();
        var stmt = try file.prepare("select count(*) from _zova_bound_stores");
        defer stmt.deinit();
        try std.testing.expect(try stmt.step() == .row);
        try std.testing.expectEqual(@as(i64, 3), stmt.columnInt64(0));
    }
    try os.unlink(case.extra);
    var a = try Database.open(case.main);
    defer a.deinit();
    try std.testing.expectEqual(@as(usize, 2), try storeCount(&a));
    try a.bindNamedStore(.vector, "other", other);
    try std.testing.expectEqual(@as(usize, 3), try storeCount(&a));
    try expectHealthy(&a);
}

test "#356: an open still refuses a set whose bound store's file is missing" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    const store = try d.path("store.zova");
    try createSet(main, store);
    try os.unlink(store);
    try std.testing.expectError(error.NotZovaDatabase, Database.open(main));
    try std.testing.expectError(error.NotZovaDatabase, Database.openWithOptions(main, .{ .read_only = true }));
}

/// Prepare, through the CWAL connection (internal until P6, #410), a write
/// to the set's bound store alone, running `sql` on it ({s} is its schema).
fn prepareStoreWrite(db: *Database, xid: cwal.Xid, comptime sql: []const u8) !usize {
    const conn = db.cwal_conn.?;
    const s: usize = @ctz(conn.present & ~@as(u32, 1));
    var buf: [256]u8 = undefined;
    try conn.beginDeclared(@as(u32, 1) << @intCast(s), @as(u32, 1) << @intCast(s));
    errdefer if (sqlite.c.sqlite3_get_autocommit(conn.db) == 0) conn.rollbackOpen();
    try conn.exec(try std.fmt.bufPrintSentinel(&buf, sql, .{conn.schemas[s]}, 0));
    try conn.prepare(xid);
    return s;
}

test "a prepare records each bound store's identity from its store id, and refuses a store without one (#407)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    const store = try d.path("store.zova");
    try createSet(main, store);
    var store_id: [32]u8 = undefined;
    {
        var raw = try sqlite.Database.open(store);
        defer raw.deinit();
        var stmt = try raw.prepare("select value from _zova_meta where key = 'store_id'");
        defer stmt.deinit();
        try std.testing.expect(try stmt.step() == .row);
        _ = try std.fmt.hexToBytes(&store_id, stmt.columnText(0));
    }
    var db = try Database.open(main);
    defer db.deinit();
    const conn = db.cwal_conn.?;
    const xid: cwal.Xid = @splat(0x47);
    const s = try prepareStoreWrite(&db, xid, "insert into \"{s}\"._zova_meta(key, value) values ('p5', 'x')");
    {
        var sc = try cwal.Conn.readSidecar(main, &xid) orelse return error.TestUnexpectedResult;
        defer sc.deinit();
        try std.testing.expectEqual(@as(usize, 1), sc.nmembers);
        try std.testing.expectEqual(@as(u32, @intCast(s)), sc.members[0].slot);
        // Without replication the incarnation is 0.
        try std.testing.expectEqualSlices(u8, &cwal.storeIdentity(&store_id, 0), &sc.members[0].store);
    }
    try std.testing.expect((try conn.resolveOutcome(xid, true)).recorded);

    // A store whose id is gone cannot take part: nothing is held.
    const missing: cwal.Xid = @splat(0x48);
    try std.testing.expectError(error.Misuse, prepareStoreWrite(&db, missing, "delete from \"{s}\"._zova_meta where key = 'store_id'"));
    try std.testing.expectEqual(@as(usize, 0), try conn.preparedOutstanding());
    try std.testing.expect(try cwal.Conn.readSidecar(main, &missing) == null);
    try expectHealthy(&db);
}

// ---------------------------------------------------------------------------
// Prepared transactions through the public API (#410)
// ---------------------------------------------------------------------------

pub fn setFault(tag: [:0]const u8, at: [:0]const u8) void {
    cwal_child.setHooks(&.{ .{ "CWAL_FAIL_TAG", tag }, .{ "CWAL_FAIL_AT", at } });
}

fn clearHooks() void {
    setFault("", "");
    setMutation("");
}

pub fn openWaiting(path: [:0]const u8) !Database {
    return Database.openWithOptions(path, .{ .busy_timeout_ms = 5000 });
}

/// Prepare `xid`: one row into main's `t`.
fn preparePublic(db: *Database, xid: zova.PreparedXid, value: i64) !void {
    try db.beginPreparable(.{ .writes = &.{.main} });
    var buf: [64]u8 = undefined;
    try db.exec(try std.fmt.bufPrintSentinel(&buf, "insert into t values ({d})", .{value}, 0));
    _ = try db.prepareTransaction(xid);
}

fn inTransaction(db: *Database) bool {
    return sqlite.c.sqlite3_get_autocommit(db.sqlite_db.handle) == 0;
}

fn countRows(db: *Database) !i64 {
    var stmt = try db.sqlite_db.prepare("select count(*) from t");
    defer stmt.deinit();
    try std.testing.expect(try stmt.step() == .row);
    return stmt.columnInt64(0);
}

fn createPreparedSet(d: *Dir) ![:0]const u8 {
    const main = try d.path("main.zova");
    const store = try d.path("store.zova");
    try createSet(main, store);
    var db = try Database.open(main);
    defer db.deinit();
    try db.exec("create table t(x)");
    return main;
}

test "public prepared transactions: prepare, outcome, list, resolve with retries, forget, id reuse; no notifications (#410)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try createPreparedSet(&d);
    var db = try openWaiting(main);
    defer db.deinit();
    var subscription = try db.listen("c");
    defer subscription.deinit();
    const xid: zova.PreparedXid = @splat(0x51);

    try std.testing.expectEqual(zova.PreparedOutcome.unknown, try db.preparedOutcome(xid));
    try db.beginPreparable(.{ .writes = &.{.main} });
    try db.exec("insert into t values (1)");
    try db.notify("c", "prepared");
    _ = try db.prepareTransaction(xid);
    try std.testing.expect(!db.preparable);
    // Invisible until resolved, and its notification is discarded.
    try std.testing.expectEqual(@as(i64, 0), try countRows(&db));
    try std.testing.expect(try subscription.tryReceive(gpa) == null);
    try std.testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(xid));
    {
        const listed = try db.preparedTransactions(gpa);
        defer gpa.free(listed);
        try std.testing.expectEqual(@as(usize, 1), listed.len);
        try std.testing.expectEqualSlices(u8, &xid, &listed[0].xid);
        try std.testing.expect(listed[0].installed);
        const inspected = try zova.inspectPreparedTransactions(gpa, main);
        defer gpa.free(inspected);
        try std.testing.expectEqual(@as(usize, 1), inspected.len);
    }
    // Never discarded while unresolved.
    try std.testing.expectError(error.Busy, db.forgetPrepared(xid));
    try std.testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(xid));
    // Resolution: recorded once; a repeat and the opposite decision return
    // the recorded outcome.
    try std.testing.expectEqual(zova.PreparedResolution{ .outcome = .committed, .recorded = true, .token = .not_replicated }, try db.resolvePrepared(xid, .commit));
    try std.testing.expectEqual(zova.PreparedResolution{ .outcome = .committed, .recorded = false, .token = .not_replicated }, try db.resolvePrepared(xid, .commit));
    try std.testing.expectEqual(zova.PreparedResolution{ .outcome = .committed, .recorded = false, .token = .not_replicated }, try db.resolvePrepared(xid, .abort));
    try std.testing.expectEqual(@as(i64, 1), try countRows(&db));
    try std.testing.expect(try subscription.tryReceive(gpa) == null);
    // A recorded id is in use, and the transaction ended.
    try std.testing.expectError(error.PreparedIdInUse, preparePublic(&db, xid, 2));
    try std.testing.expect(!db.preparable);
    try db.exec("insert into t values (2)");
    // An abort: nothing applied.
    const aborted: zova.PreparedXid = @splat(0x52);
    try preparePublic(&db, aborted, 3);
    try std.testing.expectEqual(zova.PreparedResolution{ .outcome = .aborted, .recorded = true, .token = .not_replicated }, try db.resolvePrepared(aborted, .abort));
    try std.testing.expectEqual(zova.PreparedResolution{ .outcome = .aborted, .recorded = false, .token = .not_replicated }, try db.resolvePrepared(aborted, .commit));
    try std.testing.expectEqual(@as(i64, 2), try countRows(&db));
    // Forget: the outcome goes, the id reads unknown.
    try std.testing.expect(try db.forgetPrepared(xid));
    try std.testing.expect(!try db.forgetPrepared(xid));
    try std.testing.expectEqual(zova.PreparedOutcome.unknown, try db.preparedOutcome(xid));
    // An unknown id records nothing.
    const never: zova.PreparedXid = @splat(0x53);
    try std.testing.expectEqual(zova.PreparedResolution{ .outcome = .unknown, .recorded = false, .token = .not_replicated }, try db.resolvePrepared(never, .commit));
    try std.testing.expectEqual(zova.PreparedOutcome.unknown, try db.preparedOutcome(never));
    // Argument and state errors.
    const zero: zova.PreparedXid = @splat(0);
    try std.testing.expectError(error.InvalidArgument, db.preparedOutcome(zero));
    try std.testing.expectError(error.InvalidArgument, preparePublic(&db, zero, 4));
    try std.testing.expectError(error.Misuse, db.prepareTransaction(never));
    try db.begin();
    try std.testing.expectError(error.Misuse, db.prepareTransaction(never));
    try std.testing.expectError(error.ObjectTransactionActive, db.resolvePrepared(never, .commit));
    try std.testing.expectError(error.ObjectTransactionActive, db.beginPreparable(.{ .writes = &.{.main} }));
    try db.rollback();
    try std.testing.expectError(error.InvalidArgument, db.beginPreparable(.{ .reads = &.{.main} }));
    try std.testing.expectError(error.BoundStoreNotFound, db.beginPreparable(.{ .writes = &.{.{ .store = .{ .kind = .graph, .name = "nowhere" } }} }));
    // commit and rollback end a preparable transaction as usual.
    try db.beginPreparable(.{ .writes = &.{.main} });
    try db.exec("insert into t values (5)");
    try db.commit();
    try std.testing.expectEqual(@as(i64, 3), try countRows(&db));
    try expectHealthy(&db);
}

test "public prepared transactions: the five Busy points, a read-hold no vote, a store member (#410)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try createPreparedSet(&d);
    var db = try openWaiting(main);
    defer db.deinit();
    var other = try openWaiting(main);
    defer other.deinit();
    const xid: zova.PreparedXid = @splat(0x61);
    const store: zova.PreparedMember = .{ .store = .{ .kind = .vector, .name = zova.default_store_name } };
    try preparePublic(&db, xid, 1);

    // 1: a write to the held member is Busy at once, whatever the timeout.
    try other.begin();
    const started = cwal.monotonicNs();
    try std.testing.expectError(error.Busy, other.exec("insert into t values (9)"));
    try std.testing.expect(cwal.monotonicNs() - started < 2 * std.time.ns_per_s);
    // 2: the transaction stays open and may use other members.
    try std.testing.expect(inTransaction(&other));
    var read = try other.getVector(gpa, "v", "a");
    read.deinit(gpa);
    // 3: retrying inside it is Busy while held ...
    try std.testing.expectError(error.Busy, other.exec("insert into t values (9)"));
    try std.testing.expect((try db.resolvePrepared(xid, .commit)).recorded);
    // ... and Conflict after resolution.
    try std.testing.expectError(error.Conflict, other.exec("insert into t values (9)"));
    try other.rollback();
    // 4: restarted after resolution, the write goes through.
    try other.begin();
    try other.exec("insert into t values (9)");
    try other.commit();

    // 5: a prepare that read a member another prepared transaction holds
    // is refused and rolled back: an immediate no vote.
    const holder: zova.PreparedXid = @splat(0x62);
    try preparePublic(&db, holder, 2);
    const voter: zova.PreparedXid = @splat(0x63);
    try other.beginPreparable(.{ .reads = &.{.main}, .writes = &.{store} });
    try other.putVector("v", "b", .{ .f32 = &.{ 3, 4 } });
    try std.testing.expectError(error.Busy, other.prepareTransaction(voter));
    try std.testing.expect(!inTransaction(&other));
    try std.testing.expectEqual(zova.PreparedOutcome.unknown, try other.preparedOutcome(voter));
    _ = try db.resolvePrepared(holder, .abort);

    // A store member: prepared, then committed from the other handle.
    try other.beginPreparable(.{ .writes = &.{store} });
    try other.putVector("v", "b", .{ .f32 = &.{ 3, 4 } });
    _ = try other.prepareTransaction(voter);
    try std.testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(voter));
    try std.testing.expectEqual(zova.PreparedOutcome.committed, (try db.resolvePrepared(voter, .commit)).outcome);
    var vector = try db.getVector(gpa, "v", "b");
    vector.deinit(gpa);
    try expectHealthy(&db);
}

test "public prepared transactions: a failed prepare that may be durable is found by its id and resolved (#410)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    const main = try createPreparedSet(&d);
    defer clearHooks();
    const xid: zova.PreparedXid = @splat(0x71);
    {
        var db = try openWaiting(main);
        defer db.deinit();
        // The sidecar is durable, then a member's rollback fails: the
        // prepare fails, but the transaction is prepared.
        setFault("prep-rollback", "1");
        const failed: ?anyerror = if (preparePublic(&db, xid, 1)) |_| null else |err| err;
        clearHooks();
        try std.testing.expect(failed != null);
        // Not one of the errors that mean nothing was prepared.
        for ([_]anyerror{ error.InvalidArgument, error.Misuse, error.ReadOnly, error.Busy, error.Conflict, error.PreparedIdInUse, error.ReplicationStandby }) |definite| {
            try std.testing.expect(failed.? != definite);
        }
    }
    {
        var db = try openWaiting(main);
        defer db.deinit();
        try std.testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(xid));
        try std.testing.expectEqual(zova.PreparedOutcome.committed, (try db.resolvePrepared(xid, .commit)).outcome);
        try std.testing.expectEqual(@as(i64, 1), try countRows(&db));
        try expectHealthy(&db);
    }
    {
        var db = try openWaiting(main);
        defer db.deinit();
        // A failure before the sidecar is durable: nothing prepared, and
        // the handle goes on.
        const lost: zova.PreparedXid = @splat(0x72);
        setFault("prep-sidecar-fsync", "1");
        const failed: ?anyerror = if (preparePublic(&db, lost, 2)) |_| null else |err| err;
        clearHooks();
        try std.testing.expect(failed != null);
        try std.testing.expectEqual(zova.PreparedOutcome.unknown, try db.preparedOutcome(lost));
        try std.testing.expectEqual(@as(i64, 1), try countRows(&db));
        try preparePublic(&db, @splat(0x73), 2);
        _ = try db.resolvePrepared(@splat(0x73), .commit);
        try std.testing.expectEqual(@as(i64, 2), try countRows(&db));
        try expectHealthy(&db);
    }
}

test "public prepared transactions: refused on read-only handles and in memory; mutation prep-forget-held-ok is caught (#410)" {
    if (!cwal_set.available) return error.SkipZigTest;
    var d = Dir.init();
    defer d.deinit();
    defer clearHooks();
    const main = try createPreparedSet(&d);
    {
        var reader = try Database.openWithOptions(main, .{ .read_only = true });
        defer reader.deinit();
        try std.testing.expectError(error.ReadOnly, reader.beginPreparable(.{ .writes = &.{.main} }));
        try std.testing.expectError(error.ReadOnly, reader.resolvePrepared(@splat(1), .commit));
        try std.testing.expectError(error.ReadOnly, reader.forgetPrepared(@splat(1)));
        try std.testing.expectEqual(zova.PreparedOutcome.unknown, try reader.preparedOutcome(@splat(1)));
    }
    {
        var memory = try Database.createMemory();
        defer memory.deinit();
        try std.testing.expectError(error.Misuse, memory.beginPreparable(.{ .writes = &.{.main} }));
        try std.testing.expectError(error.Misuse, memory.preparedOutcome(@splat(1)));
    }
    {
        // The forget guard: with it off, a held id's forget is not refused.
        var db = try openWaiting(main);
        defer db.deinit();
        const xid: zova.PreparedXid = @splat(0x81);
        try preparePublic(&db, xid, 1);
        setMutation("prep-forget-held-ok");
        const mutated = db.forgetPrepared(xid);
        setMutation("");
        try std.testing.expect(if (mutated) |_| true else |_| false);
        try std.testing.expectError(error.Busy, db.forgetPrepared(xid));
        _ = try db.resolvePrepared(xid, .abort);
    }
}

// ---------------------------------------------------------------------------
// #598: a write after a peer died between its WAL restart and the new WAL
// header
// ---------------------------------------------------------------------------

/// Main's WAL header salts, on disk, and mxFrame of its wal-index header.
const MainWal = struct {
    salts: [8]u8,
    mx_frame: u32,

    /// Read by a child process: on POSIX a process that closes a file loses
    /// its locks on it, and this one may have the set open.
    fn read(main: [:0]const u8) !MainWal {
        var child = try cwal_child.spawn(send, .{main}, .{});
        defer child.kill();
        var bytes: [12]u8 = undefined;
        try child.receive(&bytes);
        try child.finish();
        return .{ .salts = bytes[0..8].*, .mx_frame = std.mem.readInt(u32, bytes[8..12], .native) };
    }

    fn send(main: [:0]const u8) !void {
        var bytes: [12]u8 = undefined;
        inline for (.{ "-wal", "-shm" }, .{ bytes[0..8], bytes[8..12] }) |suffix, out| {
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            const fd = try os.open(try std.fmt.bufPrintSentinel(&buffer, "{s}" ++ suffix, .{main}, 0), .{});
            defer os.close(fd);
            if (os.pread(fd, out, out.len, 16) != out.len) return error.ReadFailed;
        }
        try test_child.parent.send(&bytes);
    }
};

/// A table in main, one row, and main's WAL checkpointed whole but not
/// restarted: the next commit to main restarts it.
fn prepareRestart(db: *Database) !void {
    try db.exec("create table t(id integer primary key, v text)");
    try db.exec("insert into t values (1, 'before')");
    const result = try db.checkpoint(.full);
    const main = result.members()[0];
    try std.testing.expect(main.slot == 0 and !main.busy and main.wal_frames > 0 and main.checkpointed_frames == main.wal_frames);
}

/// A child process: opens the set, then with
/// CWAL_KILL=write-m0 commits one row to main alone. Main's WAL was
/// checkpointed whole, so SQLite restarts it in the wal-index, and the
/// handle dies at the write of the new WAL header: a single-member commit
/// that a death check can neither finish nor discard (#598).
fn restartAndDie(main: [:0]const u8) !void {
    var db = try Database.open(main);
    defer db.deinit();
    cwal_child.setHooks(&.{.{ "CWAL_KILL", "write-m0" }});
    try db.exec("insert into t values (2, 'dead')");
}

/// Kill `restartAndDie`'s handle and check the state it leaves: main
/// restarted in the wal-index, its old WAL header on disk.
fn killInRestart(case: *const Case) !void {
    const before: MainWal = try .read(case.main);
    try std.testing.expect(before.mx_frame != 0);
    var child = try cwal_child.spawn(restartAndDie, .{case.main}, .{});
    if (try cwal_child.outcome(&child) != .killed) return error.PointNotReached;
    const after: MainWal = try .read(case.main);
    if (after.mx_frame != 0) return error.PointNotReached;
    if (!std.mem.eql(u8, &before.salts, &after.salts)) return error.PointNotReached;
}

/// Rows 1 and, if `survivor`, 3; never the dead commit's row 2.
fn expectRows(db: *Database, survivor: ?bool) !void {
    var stmt = try db.sqlite_db.prepare("select group_concat(id) from (select id from t order by id)");
    defer stmt.deinit();
    try std.testing.expect(try stmt.step() == .row);
    const ids = stmt.columnText(0);
    if (std.mem.eql(u8, ids, "1") and survivor != true) return;
    if (std.mem.eql(u8, ids, "1,3") and survivor != false) return;
    std.debug.print("rows of t: {s}\n", .{ids});
    return error.TestUnexpectedResult;
}

/// The survivor, a handle open since before the death with a 10 s busy
/// timeout, writes main. Null, or its write's error, and how long the
/// write took.
fn writeAfterDeadRestart() !struct { err: ?anyerror, ms: u64 } {
    var d = Dir.init();
    defer d.deinit();
    var case = try Case.init(&d, .bind);
    try createSet(case.main, case.store);
    var w = try Database.openWithOptions(case.main, .{ .busy_timeout_ms = 10_000 });
    defer w.deinit();
    try prepareRestart(&w);
    try killInRestart(&case);
    const t0 = cwal.monotonicNs();
    const result = w.exec("insert into t values (3, 'survivor')");
    const ms = (cwal.monotonicNs() - t0) / std.time.ns_per_ms;
    if (result) |_| {} else |err| return .{ .err = err, .ms = ms };
    try expectRows(&w, true);
    try expectHealthy(&w);
    var other = try Database.open(case.main);
    defer other.deinit();
    try expectRows(&other, true);
    try expectHealthy(&other);
    return .{ .err = null, .ms = ms };
}

test "#598: a write after a peer died between its WAL restart and the new WAL header recovers the fence and does not return Busy" {
    if (!cwal_set.available) return error.SkipZigTest;
    const outcome = try writeAfterDeadRestart();
    std.debug.print("#598: the survivor's write took {d} ms\n", .{outcome.ms});
    if (outcome.err) |err| {
        std.debug.print("#598: the survivor's write: {s}\n", .{@errorName(err)});
        return error.TestUnexpectedResult;
    }
    // Waiting cannot clear the fence: the write does not spend its 10 s
    // busy timeout on it before recovering it.
    try std.testing.expect(outcome.ms < 5000);
}

test "#598 mutation no-statement-fence-recovery: the survivor's write returns Busy" {
    if (!cwal_set.available) return error.SkipZigTest;
    setMutation("no-statement-fence-recovery");
    defer setMutation("");
    const outcome = try writeAfterDeadRestart();
    std.debug.print("no-statement-fence-recovery: {s} after {d} ms\n", .{ if (outcome.err) |err| @errorName(err) else "not caught", outcome.ms });
    try std.testing.expectEqual(@as(?anyerror, error.Busy), outcome.err);
}

/// A surviving process: it opens the set and prepares main's restart, says
/// so, waits for `go` (the peer's death), then writes main with its hooks
/// reloaded from `env`: the write's fence recovery and retry run under
/// CWAL_CRASH_AT, with or without power loss.
const Survivor = struct {
    child: test_child.Child,

    fn spawn(main: [:0]const u8, env: []const [2][:0]const u8) !Survivor {
        return .{ .child = try cwal_child.spawn(run, .{ main, env }, .{}) };
    }

    fn run(main: [:0]const u8, env: []const [2][:0]const u8) !void {
        var w = try Database.openWithOptions(main, .{ .busy_timeout_ms = 10_000 });
        defer w.deinit();
        try prepareRestart(&w);
        try test_child.parent.send("r");
        var byte: [1]u8 = undefined;
        try test_child.parent.receive(&byte);
        cwal_child.setHooks(env);
        try w.exec("insert into t values (3, 'survivor')");
    }

    fn awaitReady(s: *Survivor) !void {
        var byte: [1]u8 = undefined;
        try s.child.receive(&byte);
    }

    fn wait(s: *Survivor) !Outcome {
        try s.child.send("g");
        return cwal_child.outcome(&s.child);
    }
};

/// Crash the survivor's write at every CWAL event in turn, with or without
/// power loss, until it finishes. Each time a fresh handle then opens the
/// set: it is healthy, the dead commit's row is not there, and the
/// survivor's row is there if its write finished. Returns the violations.
fn sweepDeadRestart(powerloss_seed: ?u64, stride: u64) !usize {
    var violations: usize = 0;
    var rounds: cwal.PowerLossRounds = .init(powerloss_seed != null, cwal.fault.mutate);
    while (rounds.next()) |_| {
        var at: u64 = 1;
        var runs: usize = 0;
        while (runs < 4000) : ({
            at += stride;
            runs += 1;
        }) {
            var d = Dir.init();
            defer d.deinit();
            var case = try Case.init(&d, .bind);
            try createSet(case.main, case.store);
            var at_buf: [24]u8 = undefined;
            var seed_buf: [24]u8 = undefined;
            var env: [3][2][:0]const u8 = undefined;
            var n: usize = 0;
            env[n] = .{ "CWAL_CRASH_AT", try std.fmt.bufPrintSentinel(&at_buf, "{d}", .{at}, 0) };
            n += 1;
            if (powerloss_seed) |seed| {
                env[n] = .{ "CWAL_POWERLOSS", "1" };
                env[n + 1] = .{ "CWAL_SEED", try std.fmt.bufPrintSentinel(&seed_buf, "{d}", .{seed + at}, 0) };
                n += 2;
            }
            var survivor = try Survivor.spawn(case.main, env[0..n]);
            defer survivor.child.kill();
            try survivor.awaitReady();
            try killInRestart(&case);
            const outcome = try survivor.wait();
            const label = if (powerloss_seed != null) " (power loss)" else "";
            if (outcome == .failed) {
                violations += 1;
                std.debug.print("#598 survivor crash at {d}{s}: the write failed\n", .{ at, label });
                continue;
            }
            checkAfterSurvivor(&case, if (outcome == .finished) true else null) catch |err| {
                violations += 1;
                std.debug.print("#598 survivor crash at {d}{s}: {s}\n", .{ at, label, @errorName(err) });
            };
            if (outcome == .finished) {
                std.debug.print("#598 survivor sweep{s}: {d} runs\n", .{ label, runs + 1 });
                if (runs == 0) {
                    violations += 1;
                    std.debug.print("#598 survivor sweep{s}: no crash point before the write finished\n", .{label});
                }
                break;
            }
        }
    }
    return violations;
}

fn checkAfterSurvivor(case: *const Case, survivor: ?bool) !void {
    var db = try Database.openWithOptions(case.main, .{ .busy_timeout_ms = 10_000 });
    defer db.deinit();
    try expectHealthy(&db);
    try expectRows(&db, survivor);
    try db.exec("insert into t values (4, 'after')");
}

test "#598: the survivor's fence recovery and retry, killed at every CWAL event, leave a healthy set without the dead commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 0), try sweepDeadRestart(null, 1));
}

test "#598: the survivor's fence recovery and retry under power loss leave a healthy set without the dead commit" {
    if (!cwal_set.available) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 0), try sweepDeadRestart(11, 1));
}

// ---------------------------------------------------------------------------
// #305: a process dies while it rolls a dead commit back
// ---------------------------------------------------------------------------

/// Each step of main's rollback: before its header goes back, between the
/// two copies, back, and with its WAL cut.
const rollback_points = [_][]const u8{ "fence-publish-m0", "fence-header-m0", "fence-published-m0", "fence-truncated-m0" };

/// What died: a commit over main and the store that published main alone,
/// then the writer that rolled it back; or a prepare, which rolls its own
/// commit back.
const Died = enum { commit, prepare };

/// Which handle comes next. A writer has had the set open since before the
/// death.
const Next = enum {
    /// New handles.
    new,
    /// That writer.
    open,
    /// New handles, after that writer closed.
    closed,
};

const RollbackCase = struct {
    died: Died,
    point: []const u8,
    next: Next,
    /// The dead commit restarted main's WAL: it is rolled back to an empty
    /// one.
    restarted: bool = false,
    /// Main's wal-index is rebuilt after the death, from the WAL as it is.
    /// (A death between the two header copies makes that happen too.)
    rebuilt: bool = false,
    /// The prepare wrote more than its rollback leaves in a WAL (#555), so
    /// it cuts main's.
    cut: bool = false,

    const xid: zova.PreparedXid = @splat(0x35);
    /// It grows main, so it writes page 1, which every open reads.
    const dead_row = "insert into t values (2, zeroblob(100000))";

    fn dieInCommit(main: [:0]const u8) !void {
        var db = try Database.open(main);
        defer db.deinit();
        try db.begin();
        try db.exec(dead_row);
        try db.putVector("v", "dead", .{ .f32 = &.{ 9, 9 } });
        cwal_child.setHooks(&.{.{ "CWAL_KILL", "write-m1" }});
        try db.commit();
    }

    fn dieInRecovery(main: [:0]const u8) !void {
        var db = try openWaiting(main);
        defer db.deinit();
        try db.exec("insert into t values (4, 'recoverer')");
    }

    fn dieInPrepare(main: [:0]const u8, cut: [:0]const u8) !void {
        var db = try openWaiting(main);
        defer db.deinit();
        if (std.mem.eql(u8, cut, "cut")) db.cwal_conn.?.autocheckpoint = 1;
        try db.beginPreparable(.{ .writes = &.{.main} });
        try db.exec(dead_row);
        _ = try db.prepareTransaction(xid);
    }

    /// Make main's two header copies differ, so the next read rebuilds the
    /// wal-index. In a child process, as `MainWal.read`.
    fn tearMainHeader(main: [:0]const u8) !void {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const fd = try os.open(try std.fmt.bufPrintSentinel(&buffer, "{s}-shm", .{main}, 0), .{ .access = .read_write });
        defer os.close(fd);
        const map = os.mapShared(fd, 96) orelse return error.OpenFailed;
        defer os.unmap(map, 96);
        @as([*]volatile u8, @ptrCast(map))[8] +%= 1;
    }

    fn expectKilled(child: test_child.Child) !void {
        var c = child;
        if (try cwal_child.outcome(&c) != .killed) return error.PointNotReached;
    }

    /// Null, or the first check that failed.
    fn run(case: RollbackCase, mutation: []const u8) !?anyerror {
        var d = Dir.init();
        defer d.deinit();
        const main = try d.path("main.zova");
        try createSet(main, try d.path("store.zova"));
        var w = try openWaiting(main);
        var w_open = true;
        defer if (w_open) w.deinit();
        try prepareRestart(&w);
        // Unless this commit restarts it, the dead one does.
        if (!case.restarted) try w.exec("update t set v = 'again'");
        if (case.died == .commit) try expectKilled(try cwal_child.spawn(dieInCommit, .{main}, .{}));
        const env: []const [2][]const u8 = &.{ .{ "CWAL_KILL", case.point }, .{ "CWAL_MUTATE", mutation } };
        try expectKilled(switch (case.died) {
            .commit => try cwal_child.spawn(dieInRecovery, .{main}, .{ .env = env }),
            .prepare => try cwal_child.spawn(dieInPrepare, .{ main, if (case.cut) "cut" else "" }, .{ .env = env }),
        });
        if (case.rebuilt) {
            var child = try cwal_child.spawn(tearMainHeader, .{main}, .{});
            try child.finish();
        }
        if (case.next == .closed) {
            w.deinit();
            w_open = false;
        }
        case.check(main, if (case.next == .open) &w else null) catch |err| return @as(?anyerror, err);
        if (w_open) after(&w) catch |err| return @as(?anyerror, err);
        return null;
    }

    fn check(case: RollbackCase, main: [:0]const u8, open: ?*Database) !void {
        if (open) |w| {
            try expectRows(w, false);
            try case.settle(w);
        } else {
            // Read-only first: nothing has written since the death.
            var r = try Database.openWithOptions(main, .{ .read_only = true, .busy_timeout_ms = 5000 });
            defer r.deinit();
            try expectRows(&r, false);
            try std.testing.expectEqual(@as(usize, 1), try storeCount(&r));
            var db = try openWaiting(main);
            defer db.deinit();
            try expectRows(&db, false);
            try case.settle(&db);
            try after(&r);
        }
        var last = try openWaiting(main);
        defer last.deinit();
        try after(&last);
    }

    /// The prepare is prepared, since its sidecar was durable: abort it.
    /// Then write.
    fn settle(case: RollbackCase, db: *Database) !void {
        if (case.died == .prepare) {
            try std.testing.expectEqual(zova.PreparedOutcome.prepared, try db.preparedOutcome(xid));
            try std.testing.expectEqual(zova.PreparedOutcome.aborted, (try db.resolvePrepared(xid, .abort)).outcome);
        }
        try db.exec("insert into t values (3, 'survivor')");
    }

    fn after(db: *Database) !void {
        try expectRows(db, true);
        try std.testing.expect(!try db.hasVector("v", "dead"));
        try expectHealthy(db);
    }

    fn expectNone(case: RollbackCase) !void {
        errdefer std.debug.print("#305 {any}\n", .{case});
        const err = try case.run("") orelse return;
        return err;
    }
};

fn rollbackDeaths(died: Died) !void {
    if (!cwal_set.available) return error.SkipZigTest;
    for (rollback_points) |point| {
        for ([_]bool{ false, true }) |restarted| {
            for ([_]Next{ .new, .open, .closed }) |next| {
                for ([_]bool{ false, true }) |cut| {
                    if (cut and died == .commit) continue;
                    const case: RollbackCase = .{ .died = died, .point = point, .next = next, .restarted = restarted, .cut = cut };
                    // A small prepare's frames stay: that rollback has no cut.
                    if (died == .prepare and !cut and std.mem.eql(u8, point, "fence-truncated-m0")) {
                        try std.testing.expectError(error.PointNotReached, case.run(""));
                    } else try case.expectNone();
                }
            }
        }
    }
}

test "#305: a process that dies at any step of a commit's rollback leaves a set that opens, reads and writes" {
    try rollbackDeaths(.commit);
}

test "#305: a process that dies at any step of a prepare's own rollback leaves a set that opens, reads and writes" {
    try rollbackDeaths(.prepare);
}

test "#305: a wal-index rebuilt between a rollback's header and its WAL cut starts the rollback again" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Died{ .commit, .prepare }) |died| {
        for ([_]bool{ false, true }) |restarted| {
            for ([_]Next{ .new, .open }) |next| {
                for ([_]bool{ false, true }) |cut| {
                    if (cut and died == .commit) continue;
                    try (RollbackCase{ .died = died, .point = "fence-published-m0", .next = next, .restarted = restarted, .rebuilt = true, .cut = cut }).expectNone();
                }
            }
        }
    }
}

test "#305 mutation rollback-cut-first: a new handle cannot open the set" {
    if (!cwal_set.available) return error.SkipZigTest;
    for ([_]Died{ .commit, .prepare }) |died| {
        const case: RollbackCase = .{ .died = died, .point = "fence-truncated-m0", .next = .new, .cut = died == .prepare };
        const err = try case.run("rollback-cut-first");
        std.debug.print("rollback-cut-first, {s}: {s}\n", .{ @tagName(died), if (err) |e| @errorName(e) else "not caught" });
        try std.testing.expect(err != null);
    }
}

/// A commit to main and the store that dies at each CWAL event in turn, then
/// a query through a reader and a writer that were open before. The query
/// starts with `start`, in the transaction that the SQL `begin` starts if
/// any, and must see the commit whole or not at all, and never one that
/// recovery rolls back. Returns how many saw anything else, on the reader
/// and on the writer.
fn deadCommitQueries(begin: ?[:0]const u8, start: []const u8) ![2]usize {
    const write = struct {
        fn write(main: [:0]const u8, at: [:0]const u8) !void {
            var db = try Database.open(main);
            defer db.deinit();
            cwal_child.setHooks(&.{.{ "CWAL_CRASH_AT", at }});
            try db.begin();
            try db.exec("insert into t values (1)");
            try db.putVector("v", "b", .{ .f32 = &.{ 3, 4 } });
            try db.commit();
        }
    }.write;
    var wrong: [2]usize = @splat(0);
    var rolled_back: usize = 0;
    var at: u64 = 1;
    while (true) : (at += 1) {
        var d = Dir.init();
        defer d.deinit();
        const main = try d.path("main.zova");
        try createSet(main, try d.path("store.zova"));
        var seen: [2][2]i64 = undefined;
        {
            var w = try Database.open(main);
            defer w.deinit();
            try w.exec("create table t(x)");
            var r = try Database.openWithOptions(main, .{ .read_only = true });
            defer r.deinit();
            var at_buf: [24]u8 = undefined;
            var child = try cwal_child.spawn(write, .{ main, try std.fmt.bufPrintSentinel(&at_buf, "{d}", .{at}, 0) }, .{});
            switch (try cwal_child.outcome(&child)) {
                .finished => break,
                .failed => return error.TestUnexpectedResult,
                .killed => {},
            }
            for ([_]*Database{ &r, &w }, &seen) |db, *rows| {
                if (begin) |text| try db.exec(text);
                defer if (begin != null) db.exec("rollback") catch {};
                var sql: [160]u8 = undefined;
                var stmt = try db.sqlite_db.prepare(try std.fmt.bufPrintSentinel(&sql, "{s}select (select count(*) from t), (select count(*) - 1 from vector_store._zova_vectors)", .{start}, 0));
                defer stmt.deinit();
                try std.testing.expect(try stmt.step() == .row);
                rows.* = .{ stmt.columnInt64(0), stmt.columnInt64(1) };
            }
        }
        var db = try Database.open(main);
        defer db.deinit();
        const kept: i64 = if (try db.hasVector("v", "b")) 1 else 0;
        if (kept == 0) rolled_back += 1;
        for (seen, &wrong) |rows, *count| {
            // A commit durable but not yet published appears at recovery.
            if (rows[0] != rows[1] or rows[0] > kept) count.* += 1;
        }
    }
    try std.testing.expect(rolled_back != 0);
    std.debug.print("a query after \"{f}\" that starts with \"{f}\": {d} deaths, {d} rolled back, wrong rows: {d} reader, {d} writer\n", .{ std.zig.fmtString(begin orelse ""), std.zig.fmtString(start), at - 1, rolled_back, wrong[0], wrong[1] });
    return wrong;
}

test "#656: a query sees no commit that died, whatever stands before its first word" {
    if (!cwal_set.available) return error.SkipZigTest;
    var wrong: usize = 0;
    for ([_][]const u8{ "", "-- c\n", ";", "\xef\xbb\xbf", "\xef\xbb\xbf /* c */ ;;\n" }) |start| {
        const counts = try deadCommitQueries(null, start);
        wrong += counts[0] + counts[1];
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

/// A commit of main and the store by another process that dies or pauses on
/// the way, started before a copy or when the copy's `VACUUM INTO` starts,
/// which is after the copy's earlier reads of the set.
const CommitBesideCopy = struct {
    main: [:0]const u8,
    dir: [:0]const u8,
    /// `CWAL_CRASH_AT` or `CWAL_PAUSE`, and its value.
    hook: [2][:0]const u8,
    child: ?test_child.Child = null,
    ended: ?Outcome = null,
    failed: ?anyerror = null,

    const Copy = struct {
        compact: bool = false,
        files: bool = false,
        at_vacuum: bool = false,

        const all = [_]Copy{
            .{},
            .{ .files = true },
            .{ .compact = true },
            .{ .compact = true, .files = true },
            // A copy into store files runs no `VACUUM INTO` on the set.
            .{ .compact = true, .at_vacuum = true },
        };
    };

    fn commit(main: [:0]const u8, hook: [:0]const u8, value: [:0]const u8) !void {
        var db = try Database.open(main);
        defer db.deinit();
        cwal_child.setHooks(&.{.{ hook, value }});
        try db.begin();
        try db.exec("insert into t values (1)");
        try db.putVector("v", "b", .{ .f32 = &.{ 3, 4 } });
        try db.commit();
    }

    /// Returns once the process has ended, or paused.
    fn start(self: *CommitBesideCopy) !void {
        self.child = try cwal_child.spawn(commit, .{ self.main, self.hook[0], self.hook[1] }, .{ .env = &.{ .{ "CWAL_PAUSE_DIR", self.dir }, .{ "CWAL_LABEL", "w" } } });
        if (std.mem.eql(u8, self.hook[0], "CWAL_CRASH_AT")) {
            self.ended = try cwal_child.outcome(&self.child.?);
            return;
        }
        var buffer: [std.fs.max_path_bytes + 64]u8 = undefined;
        const reached = try std.fmt.bufPrintSentinel(&buffer, "{s}/w.{s}.reached", .{ self.dir, self.hook[1] }, 0);
        var waited: usize = 0;
        while (!os.exists(reached)) : (waited += 1) {
            if (waited > 15_000) return error.Timeout;
            sleepMs(1);
        }
    }

    fn deinit(self: *CommitBesideCopy) void {
        if (self.child) |*child| child.kill();
    }

    /// Let a paused process finish its commit.
    fn finish(self: *CommitBesideCopy) !void {
        var buffer: [std.fs.max_path_bytes + 64]u8 = undefined;
        const go = try std.fmt.bufPrintSentinel(&buffer, "{s}/w.{s}.go", .{ self.dir, self.hook[1] }, 0);
        os.close(try os.open(go, .{ .access = .write, .create = true }));
        try std.testing.expectEqual(Outcome.finished, try cwal_child.outcome(&self.child.?));
    }

    fn onStatement(_: c_uint, context: ?*anyopaque, _: ?*anyopaque, sql: ?*anyopaque) callconv(.c) c_int {
        const self: *CommitBesideCopy = @ptrCast(@alignCast(context.?));
        const text: [*:0]const u8 = @ptrCast(sql.?);
        if (self.child == null and self.failed == null and std.mem.startsWith(u8, std.mem.span(text), "vacuum into"))
            self.start() catch |err| {
                self.failed = err;
            };
        return 0;
    }

    /// Copy `db`, which was open before the other process started. Returns
    /// which members of the copy hold the commit: main, the store.
    fn run(self: *CommitBesideCopy, db: *Database, copy: Copy, out: [:0]const u8) ![2]bool {
        if (copy.at_vacuum) {
            _ = sqlite.c.sqlite3_trace_v2(db.sqlite_db.handle, sqlite.c.SQLITE_TRACE_STMT, onStatement, self);
        } else try self.start();
        const copied = if (copy.compact)
            db.compactTo(out, .{ .verify = false, .store_files = copy.files })
        else
            db.backupTo(out, .{ .verify = false, .store_files = copy.files });
        _ = sqlite.c.sqlite3_trace_v2(db.sqlite_db.handle, 0, null, null);
        if (self.failed) |err| return err;
        try std.testing.expect(self.child != null);
        try copied;
        var check = try Database.open(out);
        defer check.deinit();
        try std.testing.expect(try check.hasVector("v", "a"));
        return holds(&check);
    }

    fn holds(db: *Database) ![2]bool {
        var stmt = try db.sqlite_db.prepare("select count(*) from t");
        defer stmt.deinit();
        try std.testing.expect(try stmt.step() == .row);
        return .{ stmt.columnInt64(0) == 1, try db.hasVector("v", "b") };
    }
};

test "a copy holds no commit that died, whichever step it died at (#655)" {
    if (!cwal_set.available) return error.SkipZigTest;
    for (CommitBesideCopy.Copy.all) |copy| {
        var wrong: usize = 0;
        var rolled_back: usize = 0;
        var at: u64 = 1;
        while (true) : (at += 1) {
            var d = Dir.init();
            defer d.deinit();
            const main = try d.path("main.zova");
            try createSet(main, try d.path("store.zova"));
            var at_buf: [24]u8 = undefined;
            var beside: CommitBesideCopy = .{ .main = main, .dir = ".", .hook = .{ "CWAL_CRASH_AT", try std.fmt.bufPrintSentinel(&at_buf, "{d}", .{at}, 0) } };
            defer beside.deinit();
            const copied = copied: {
                var db = try Database.open(main);
                defer db.deinit();
                try db.exec("create table t(x)");
                break :copied beside.run(&db, copy, try d.path("copy.zova")) catch |err| {
                    std.debug.print("{any}: death at event {d}: {t}\n", .{ copy, at, err });
                    return err;
                };
            };
            switch (beside.ended.?) {
                .finished => break,
                .failed => return error.TestUnexpectedResult,
                .killed => {},
            }
            var db = try Database.open(main);
            defer db.deinit();
            const kept = try CommitBesideCopy.holds(&db);
            try std.testing.expectEqual(kept[0], kept[1]);
            if (!kept[0]) rolled_back += 1;
            // A commit durable but not yet published appears at recovery.
            if (copied[0] != copied[1] or (copied[0] and !kept[0])) wrong += 1;
        }
        std.debug.print("{any}: {d} deaths, {d} rolled back, {d} wrong copies\n", .{ copy, at - 1, rolled_back, wrong });
        try std.testing.expect(rolled_back != 0);
        try std.testing.expectEqual(@as(usize, 0), wrong);
    }
}

test "a copy holds nothing of a commit that has published main but not the set (#655)" {
    if (!cwal_set.available) return error.SkipZigTest;
    // sync-m1: main is published and the store is not. phase2: both are, and
    // the commit does not count for the set yet.
    for ([_][:0]const u8{ "sync-m1", "phase2" }) |point| for (CommitBesideCopy.Copy.all) |copy| {
        // Compacting starts with a write to the set, which waits for the
        // other commit to end.
        if (copy.compact and !copy.files and !copy.at_vacuum) continue;
        var d = Dir.init();
        defer d.deinit();
        const main = try d.path("main.zova");
        try createSet(main, try d.path("store.zova"));
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dir = try std.fmt.bufPrintSentinel(&dir_buf, ".zig-cache/tmp/{s}", .{d.tmp.sub_path[0..]}, 0);
        var db = try Database.open(main);
        defer db.deinit();
        try db.exec("create table t(x)");
        var beside: CommitBesideCopy = .{ .main = main, .dir = dir, .hook = .{ "CWAL_PAUSE", point } };
        defer beside.deinit();
        const copied = beside.run(&db, copy, try d.path("copy.zova")) catch |err| {
            std.debug.print("{any}: writer paused at {s}: {t}\n", .{ copy, point, err });
            return err;
        };
        try std.testing.expectEqual([2]bool{ false, false }, copied);
        try beside.finish();
        try std.testing.expectEqual([2]bool{ true, true }, try CommitBesideCopy.holds(&db));
    };
}

test "#683, #684: an SQL transaction sees no commit that died, whatever stands before its first word" {
    if (!cwal_set.available) return error.SkipZigTest;
    var wrong: usize = 0;
    for ([_][:0]const u8{ "begin", "\xef\xbb\xbfbegin", ";/* c */savepoint s" }) |begin| {
        const counts = try deadCommitQueries(begin, "");
        wrong += counts[0] + counts[1];
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

var stop_handle: ?*sqlite.c.sqlite3 = null;
var stop_reached = false;

fn stopStatement(_: ?*anyopaque) callconv(.c) c_int {
    return 1;
}

/// Interrupts every later statement of `stop_handle` once a bind's commit
/// is published.
fn stopAfterBindCommit(name: []const u8) void {
    if (!std.mem.eql(u8, name, "bind-committed")) return;
    stop_reached = true;
    sqlite.c.sqlite3_progress_handler(stop_handle, 1, stopStatement, null);
}

test "#754: a bind of a path without a file creates nothing there, and the mutation that claims it first does" {
    for ([_]bool{ false, true }) |mutation| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffers: [2][std.fs.max_path_bytes]u8 = undefined;
        const main = try testingDbPath(&buffers[0], tmp.sub_path[0..], "main.zova");
        const missing = try testingDbPath(&buffers[1], tmp.sub_path[0..], "missing.zova");
        var db = try Database.create(main);
        defer db.deinit();
        if (mutation) cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "bind-claims-any-file" }});
        defer cwal_child.setHooks(&.{.{ "CWAL_MUTATE", "" }});
        try std.testing.expectError(error.NotZovaDatabase, db.bindVectorStore(missing));
        try std.testing.expectEqual(mutation, os.exists(missing));
    }
}

test "a bind or split whose store list cannot be read after the commit reports success (#677)" {
    for ([_]bool{ false, true }) |split| {
        errdefer std.debug.print("split: {}\n", .{split});
        var d = Dir.init();
        defer d.deinit();
        const main = try d.path("main.zova");
        const objects = try d.path("objects.zova");
        var a = try Database.create(main);
        defer a.deinit();
        if (split) _ = try a.putObject("old") else try zova.createObjectStore(objects);

        stop_handle = a.sqlite_db.handle;
        stop_reached = false;
        cwal.test_delay.point_hook = stopAfterBindCommit;
        const outcome = if (split) changed: {
            const result = a.splitObjectStore(objects) catch |err| break :changed @as(zova.Error!void, err);
            try std.testing.expectEqual(result.copied, result.cleared);
            break :changed @as(zova.Error!void, {});
        } else a.bindObjectStore(objects);
        cwal.test_delay.point_hook = null;
        sqlite.c.sqlite3_progress_handler(stop_handle, 0, null, null);
        try std.testing.expect(stop_reached);
        try outcome;

        // The same handle and a new one use the store.
        try std.testing.expectEqual(split, try a.hasObject(zova.objectId("old")));
        const id = try a.putObject("new");
        try std.testing.expectEqual(@as(usize, 1), try storeCount(&a));
        var fresh = try Database.open(main);
        defer fresh.deinit();
        try std.testing.expect(try fresh.hasObject(id));
        try std.testing.expectEqual(split, try fresh.hasObject(zova.objectId("old")));
        try std.testing.expectEqual(@as(i64, 1), try rowCount(&fresh));
        try expectHealthy(&a);
    }
}

/// What another process, or another handle, does once a bind or split has
/// found no store table and before it creates one (#798).
const AtTable = struct {
    var main: [:0]const u8 = undefined;
    var other: [:0]const u8 = undefined;
    var holder: ?*Database = null;
    var outcome: ?anyerror!Outcome = null;

    fn bindOther(name: []const u8) void {
        if (!std.mem.eql(u8, name, "bind-table") or outcome != null) return;
        outcome = run();
    }

    fn run() anyerror!Outcome {
        var child = try cwal_child.spawn(bindInChild, .{ main, other }, .{});
        return cwal_child.outcome(&child);
    }

    fn bindInChild(main_path: [:0]const u8, other_path: [:0]const u8) !void {
        var db = try Database.open(main_path);
        defer db.deinit();
        try db.bindNamedStore(.graph, "other", other_path);
    }

    fn holdWriteLock(name: []const u8) void {
        if (!std.mem.eql(u8, name, "bind-table")) return;
        outcome = if (holder.?.exec("begin immediate; insert into t values (1)")) |_| Outcome.finished else |err| err;
    }
};

test "the first bind and split of a database succeed when another process creates the store table first (#798)" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer cwal.test_delay.point_hook = null;
    for ([_]bool{ false, true }) |split| {
        errdefer std.debug.print("split: {}\n", .{split});
        var d = Dir.init();
        defer d.deinit();
        AtTable.main = try d.path("main.zova");
        AtTable.other = try d.path("graphs.zova");
        AtTable.outcome = null;
        const objects = try d.path("objects.zova");
        try zova.createGraphStore(AtTable.other);
        var a = try Database.create(AtTable.main);
        defer a.deinit();
        if (split) _ = try a.putObject("old") else try zova.createObjectStore(objects);

        cwal.test_delay.point_hook = AtTable.bindOther;
        if (split) _ = try a.splitObjectStore(objects) else try a.bindObjectStore(objects);
        cwal.test_delay.point_hook = null;
        const other = AtTable.outcome orelse return error.PointNotReached;
        try std.testing.expectEqual(Outcome.finished, try other);

        try std.testing.expectEqual(@as(usize, 2), try storeCount(&a));
        try std.testing.expectEqual(split, try a.hasObject(zova.objectId("old")));
        try (try (try a.storeView(.graph, "other")).graphs()).createGraph("g");
        try expectHealthy(&a);
        var fresh = try Database.open(AtTable.main);
        defer fresh.deinit();
        try std.testing.expectEqual(@as(usize, 2), try storeCount(&fresh));
        try expectHealthy(&fresh);
    }
}

test "the first bind of a database is Busy while another handle keeps writing main, and can be repeated (#798)" {
    if (!cwal_set.available) return error.SkipZigTest;
    defer cwal.test_delay.point_hook = null;
    var d = Dir.init();
    defer d.deinit();
    const main = try d.path("main.zova");
    const objects = try d.path("objects.zova");
    try zova.createObjectStore(objects);
    var a = try Database.create(main);
    defer a.deinit();
    try a.exec("create table t(x)");
    try a.setBusyTimeout(20);
    var w = try Database.open(main);
    defer w.deinit();
    AtTable.holder = &w;
    AtTable.outcome = null;

    cwal.test_delay.point_hook = AtTable.holdWriteLock;
    const bound = a.bindObjectStore(objects);
    cwal.test_delay.point_hook = null;
    const held = AtTable.outcome orelse return error.PointNotReached;
    try std.testing.expectEqual(Outcome.finished, try held);
    try std.testing.expectError(error.Busy, bound);
    try std.testing.expectEqual(@as(usize, 0), try storeCount(&a));

    try w.exec("commit");
    try a.bindObjectStore(objects);
    try std.testing.expectEqual(@as(usize, 1), try storeCount(&a));
    try expectHealthy(&a);
}
