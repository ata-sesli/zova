//! Stores unbound, bound again and replaced beside an open query, in
//! processes that are killed (#895): the open query keeps main's checkpoint
//! back, so main's database file still lists the stores as they were while
//! main's WAL lists them as they are, in other slots or not at all. Every
//! later open must find the set whole and go on working. Part of
//! test-cwal-membership.

const std = @import("std");
const builtin = @import("builtin");
const zova = @import("zova.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_child = @import("cwal/child.zig");
const cwal_set = @import("database/cwal_set.zig");
const membership = @import("database_cwal_membership_tests.zig");
const sqlite = @import("sqlite.zig");
const test_child = @import("test_child.zig");

const Database = zova.Database;
const testing = std.testing;
const gpa = std.heap.c_allocator;

/// The files of a case: `main` with store `p` bound as the vector store
/// `default`, `q` an unbound store, `other` another database.
const Files = struct {
    main: [:0]const u8,
    other: [:0]const u8,
    p: [:0]const u8,
    q: [:0]const u8,
    /// Where `p` is moved to.
    away: [:0]const u8,
    /// Where main's objects are split into.
    objects: [:0]const u8,

    /// Of the attached file `path`: its bit in an acknowledgement.
    fn bit(files: Files, path: []const u8) u8 {
        if (std.mem.eql(u8, std.fs.path.basename(path), std.fs.path.basename(files.objects))) return 8;
        return if (std.mem.eql(u8, std.fs.path.basename(path), std.fs.path.basename(files.q))) 4 else 2;
    }
};

/// What a process of a case tells its parent: a transaction it committed or
/// prepared, or a step that failed.
const Note = extern struct {
    kind: enum(u8) { committed, prepared, forgotten, failed, ended },
    /// The files that the transaction wrote: 1 main, 2 `p`, 4 `q`, 8 `objects`.
    files: u8 = 0,
    id: u16 = 0,
    step: u8 = 0,
    text: [27]u8 = @splat(0),

    fn send(note: Note) void {
        test_child.parent.send(std.mem.asBytes(&note)) catch @panic("send");
    }
};

const Attached = struct { schema: [:0]const u8, file: u8 };

fn attached(arena: std.mem.Allocator, files: Files, db: *Database) ![]Attached {
    var out: std.ArrayList(Attached) = .empty;
    var stmt = try db.sqlite_db.prepare("select name, file from pragma_database_list where name not in ('main', 'temp')");
    defer stmt.deinit();
    while (try stmt.step() == .row) try out.append(arena, .{
        .schema = try arena.dupeSentinel(u8, stmt.columnText(0), 0),
        .file = files.bit(stmt.columnText(1)),
    });
    return out.items;
}

/// One transaction that writes `id` to main and to every store.
fn write(arena: std.mem.Allocator, files: Files, db: *Database, id: u16, prepare: bool) !u8 {
    var written: u8 = 1;
    if (prepare) {
        var members: std.ArrayList(zova.PreparedMember) = .empty;
        try members.append(arena, .main);
        const stores = try db.listStores(arena);
        for (stores.items) |store| try members.append(arena, .{ .store = .{ .kind = store.kind, .name = store.name } });
        try db.beginPreparable(.{ .writes = members.items });
    } else try db.sqlite_db.exec("begin");
    errdefer db.sqlite_db.exec("rollback") catch {};
    for (try attached(arena, files, db)) |store| {
        try db.sqlite_db.exec(try std.fmt.allocPrintSentinel(arena, "insert into \"{s}\".t2 values ({d})", .{ store.schema, id }, 0));
        written |= store.file;
    }
    try db.sqlite_db.exec(try std.fmt.allocPrintSentinel(arena, "insert into main.t values ({d})", .{id}, 0));
    if (prepare) _ = try db.prepareTransaction(xidOf(id)) else try db.sqlite_db.exec("commit");
    return written;
}

fn xidOf(id: u16) zova.PreparedXid {
    var xid: zova.PreparedXid = @splat(7);
    std.mem.writeInt(u16, xid[0..2], id, .little);
    return xid;
}

var kill_at: []const u8 = "";
var kill_from: []const u8 = "";
var armed = false;

fn onPoint(name: []const u8) void {
    if (armed and std.mem.eql(u8, name, kill_at)) cwal.test_delay.crashAt(name);
    if (std.mem.eql(u8, name, kill_from)) armed = true;
}

/// A process: its steps, then its death. The first step that needs one opens
/// the set.
///   r e  open a second handle with a query that stays open; end both
///   l    close the second handle, and leave its query open
///   B U  bind `p` as the default vector store; unbind that store
///   Y    bind `q` as the default vector store
///   N M  bind `p` as the vector store "nn"; unbind that store
///   Q X  bind `q` as the vector store "qq"; unbind that store
///   S    split main's own vectors into `p`, which must not exist
///   A    split main's own objects into `objects`
///   W P  commit, or prepare, a transaction in main and every store
///   T    commit every prepared transaction
///   g G  checkpoint the stores; checkpoint everything
///   E Z  enable replication; make a replication cut
///   C    close
///   O    the steps after it use the other database, and count for nothing
///   m w  move `p`'s files away; and back
///   d    delete `p`'s files
///   F f  give `p`, or `q`, another time, as another program that writes
///        it does
///   R D  relocate `p` to where it was moved; drop it as lost
///   h<n>  with every commit whole, put the first `n` of the pages that main's WAL has into main's
///        file, as a checkpoint that dies does; `H<n>` only the `n`th, as a
///        power failure can. "NoPage" if there are fewer
///   k<from>/<at>  die at the named point `at` (`cwal.test_delay`), the
///        first time after `from`; `at` with a slot, such as `sync-m0`
fn process(files: Files, steps: []const u8, first_id: u16, timeout: u32) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    const arena = arena_state.allocator();
    var set = files.main;
    var id = first_id;
    var a: Database = undefined;
    var open = false;
    var b: Database = undefined;
    var query: sqlite.Statement = undefined;
    var it = std.mem.tokenizeScalar(u8, steps, ' ');
    while (it.next()) |step| {
        const result: anyerror!void = run: {
            if (!open and std.mem.indexOfScalar(u8, "UBYNMQXSAWPTEgGZ", step[0]) != null) {
                a = Database.openWithOptions(set, .{ .busy_timeout_ms = timeout }) catch |err| break :run err;
                open = true;
            }
            switch (step[0]) {
                'r' => {
                    b = Database.openWithOptions(set, .{ .busy_timeout_ms = timeout }) catch |err| break :run err;
                    query = b.sqlite_db.prepare("select id from t") catch |err| break :run err;
                    _ = query.step() catch |err| break :run err;
                },
                'l' => b.deinit(),
                'e' => {
                    query.deinit();
                    b.deinit();
                },
                'B' => break :run a.bindVectorStore(files.p),
                'U' => break :run a.unbindVectorStore(),
                'Y' => break :run a.bindVectorStore(files.q),
                'N' => break :run a.bindNamedStore(.vector, "nn", files.p),
                'M' => break :run a.unbindNamedStore(.vector, "nn"),
                'Q' => break :run a.bindNamedStore(.vector, "qq", files.q),
                'X' => break :run a.unbindNamedStore(.vector, "qq"),
                'S' => {
                    _ = a.splitVectorStore(files.p) catch |err| break :run err;
                    break :run a.sqlite_db.exec("create table vector_store.t2(id integer primary key)");
                },
                'A' => {
                    _ = a.splitObjectStore(files.objects) catch |err| break :run err;
                    break :run a.sqlite_db.exec("create table object_store.t2(id integer primary key)");
                },
                'W', 'P' => {
                    const written = write(arena, files, &a, id, step[0] == 'P') catch |err| break :run err;
                    if (set.ptr == files.main.ptr) (Note{ .kind = if (step[0] == 'P') .prepared else .committed, .files = written, .id = id }).send();
                    id += 1;
                },
                'T' => break :run resolveAll(&a),
                'g' => for (try attached(arena, files, &a)) |store| {
                    const sql = try std.fmt.allocPrintSentinel(arena, "pragma \"{s}\".wal_checkpoint(passive)", .{store.schema}, 0);
                    a.sqlite_db.exec(sql) catch |err| break :run err;
                },
                'G' => break :run a.sqlite_db.exec("pragma wal_checkpoint(full)"),
                'E' => break :run a.enableReplication(.{}),
                'Z' => _ = cwal_set.replicationCut(a.cwal_conn.?) catch |err| break :run err,
                'C' => {
                    a.deinit();
                    open = false;
                },
                'O' => set = files.other,
                'm' => move(files.p, files.away),
                'w' => move(files.away, files.p),
                'd' => {
                    for (suffixes) |suffix| {
                        const name = try std.fmt.allocPrint(arena, "{s}{s}", .{ files.p, suffix });
                        std.Io.Dir.cwd().deleteFile(testing.io, name) catch |err| if (err != error.FileNotFound) break :run err;
                    }
                    (Note{ .kind = .forgotten, .files = 2 }).send();
                },
                'F', 'f' => {
                    const file = std.Io.Dir.cwd().openFile(testing.io, if (step[0] == 'F') files.p else files.q, .{ .mode = .read_write }) catch |err| break :run err;
                    defer file.close(testing.io);
                    file.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(1_600_000_000 * std.time.ns_per_s) } }) catch |err| break :run err;
                },
                'R' => _ = Database.relocateStores(set, &.{.{ .kind = .vector, .path = files.away }}, .{}) catch |err| break :run err,
                'D' => {
                    var dropped = Database.dropLostStores(gpa, set, &.{.{ .kind = .vector }}, .{ .confirm_data_loss = true }) catch |err| break :run err;
                    dropped.deinit(gpa);
                },
                'h', 'H' => {
                    const n = std.fmt.parseInt(usize, step[1..], 10) catch unreachable;
                    halfCheckpoint(arena, set, if (step[0] == 'h') 0 else n - 1, n) catch |err| break :run err;
                },
                'k' => {
                    const slash = std.mem.indexOfScalar(u8, step, '/').?;
                    kill_from = step[1..slash];
                    kill_at = step[slash + 1 ..];
                    armed = kill_from.len == 0;
                    cwal.test_delay.point_hook = onPoint;
                },
                else => unreachable,
            }
        };
        result catch |err| {
            var note: Note = .{ .kind = .failed, .step = step[0] };
            const name = @errorName(err);
            const len = @min(name.len, note.text.len);
            @memcpy(note.text[0..len], name[0..len]);
            note.send();
        };
    }
    (Note{ .kind = .ended }).send();
    cwal.fault.crash();
}

/// Copy the pages `from..to`, counted over the pages that the commits in
/// `path`'s WAL wrote, in page order, from there to `path`. Nothing has the
/// file open.
fn halfCheckpoint(arena: std.mem.Allocator, path: [:0]const u8, from: usize, to: usize) !void {
    const io = testing.io;
    const wal = for ([_][]const u8{ "-zwal", "-wal" }) |suffix| {
        const name = try std.fmt.allocPrint(arena, "{s}{s}", .{ path, suffix });
        break std.Io.Dir.cwd().readFileAlloc(io, name, arena, .unlimited) catch continue;
    } else return error.NoWal;
    const page_size = std.mem.readInt(u32, wal[8..12], .big);
    var newest: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    var commit: std.ArrayList(struct { u32, []const u8 }) = .empty;
    var at: usize = 32;
    while (at + 24 + page_size <= wal.len) : (at += 24 + page_size) {
        const header = wal[at..][0..24];
        if (!std.mem.eql(u8, header[8..16], wal[16..24])) break;
        try commit.append(arena, .{ std.mem.readInt(u32, header[0..4], .big), wal[at + 24 ..][0..page_size] });
        if (std.mem.readInt(u32, header[4..8], .big) == 0) continue;
        for (commit.items) |frame| try newest.put(arena, frame[0], frame[1]);
        commit.clearRetainingCapacity();
    }
    var pages: std.ArrayList(u32) = .empty;
    var it = newest.keyIterator();
    while (it.next()) |page| try pages.append(arena, page.*);
    if (to > pages.items.len) return error.NoPage;
    std.mem.sort(u32, pages.items, {}, std.sort.asc(u32));
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    for (pages.items[from..to]) |page| {
        const bytes = try arena.dupe(u8, newest.get(page).?);
        // Every write to main keeps its protection (`protect`).
        if (page == 1) _ = try file.readPositionalAll(io, bytes[18..20], 18);
        try file.writePositionalAll(io, bytes, @as(u64, page - 1) * page_size);
    }
}

fn resolveAll(db: *Database) !void {
    const list = try db.preparedTransactions(gpa);
    defer gpa.free(list);
    for (list) |one| _ = try db.resolvePrepared(one.xid, .commit);
}

const suffixes = [_][]const u8{ "", "-wal", "-shm", "-zwal" };

fn move(from: []const u8, to: []const u8) void {
    for (suffixes) |suffix| {
        var buffers: [2][1100]u8 = undefined;
        const old = std.fmt.bufPrint(&buffers[0], "{s}{s}", .{ from, suffix }) catch unreachable;
        const new = std.fmt.bufPrint(&buffers[1], "{s}{s}", .{ to, suffix }) catch unreachable;
        std.Io.Dir.cwd().rename(old, std.Io.Dir.cwd(), new, testing.io) catch {};
    }
}

/// Every transaction that a case's processes committed or prepared, and what
/// else they told.
const Told = struct {
    transactions: std.ArrayList(Note) = .empty,
    /// The steps that failed, and "missed" for a process that did not reach
    /// the point where it had to die.
    failed: std.ArrayList(u8) = .empty,

    fn deinit(told: *Told) void {
        told.transactions.deinit(gpa);
        told.failed.deinit(gpa);
    }

    fn listen(told: *Told, child: *test_child.Child, dies_early: bool) !void {
        while (true) {
            var note: Note = undefined;
            child.receive(std.mem.asBytes(&note)) catch break;
            switch (note.kind) {
                .committed, .prepared => try told.transactions.append(gpa, note),
                .forgotten => for (told.transactions.items) |*old| {
                    old.files &= ~note.files;
                },
                .failed => try told.failed.print(gpa, "{c} {s}, ", .{ note.step, std.mem.sliceTo(&note.text, 0) }),
                .ended => if (dies_early) try told.failed.appendSlice(gpa, "missed, "),
            }
        }
        try testing.expectEqual(cwal_child.Outcome.killed, try cwal_child.outcome(child));
    }

    /// Every transaction is whole in the files it wrote, and no store has one
    /// that main lacks.
    fn expect(told: *const Told, files: Files, db: *Database) !void {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const stores = try attached(arena, files, db);
        for (told.transactions.items) |one| {
            if (!try has(arena, db, "main", "t", one.id)) return error.LostInMain;
            for (stores) |store| {
                if (one.files & store.file != 0 and !try has(arena, db, store.schema, "t2", one.id)) return error.LostInStore;
            }
        }
        for (stores) |store| {
            var stmt = try db.sqlite_db.prepare(try std.fmt.allocPrintSentinel(arena, "select count(*) from \"{s}\".t2 where id not in (select id from main.t)", .{store.schema}, 0));
            defer stmt.deinit();
            try testing.expect(try stmt.step() == .row);
            if (stmt.columnInt64(0) != 0) return error.HalfTransaction;
        }
    }
};

fn has(arena: std.mem.Allocator, db: *Database, schema: []const u8, table: []const u8, id: u16) !bool {
    var stmt = try db.sqlite_db.prepare(try std.fmt.allocPrintSentinel(arena, "select 1 from \"{s}\".{s} where id = {d}", .{ schema, table, id }, 0));
    defer stmt.deinit();
    return try stmt.step() == .row;
}

/// The set after its processes: who opens it first.
const Look = enum {
    writer,
    /// A read-only handle.
    reader,
    /// This process, which had it open, idle, before the first of them.
    live,
};

const Case = struct {
    processes: []const []const u8,
    /// Main never had a store before the first process.
    bare: bool = false,
    look: Look = .writer,
    /// The steps that fail, as `Told.failed` lists them; null: any.
    failed: ?[]const u8 = "",
    /// Also open the other database.
    other: bool = false,
    /// Set if `h` or `H` found no such page; nothing is checked then.
    last_page: ?*bool = null,
    /// Every open is refused with this error.
    refused: ?anyerror = null,
    /// A step deletes a file that its process has open, which Windows refuses.
    deletes_open: bool = false,
    /// What this process, not those before it, does with a mutation.
    mutation: []const u8 = "",

    fn run(case: Case) !void {
        if (case.deletes_open and builtin.os.tag == .windows) return;
        var d = membership.Dir.init();
        defer d.deinit();
        const files: Files = .{
            .main = try d.path("m.zova"),
            .other = try d.path("o.zova"),
            .p = try d.path("p.zova"),
            .q = try d.path("q.zova"),
            .away = try d.path("away.zova"),
            .objects = try d.path("objects.zova"),
        };
        try if (case.bare) createBare(files) else create(files);
        var told: Told = .{};
        defer told.deinit();
        var live: ?Database = if (case.look == .live) try Database.open(files.main) else null;
        defer if (live) |*db| db.deinit();
        for (case.processes, 1..) |steps, n| {
            // Its handle follows the member list only when it is used.
            if (live) |*db| try told.expect(files, db);
            var child = try cwal_child.spawn(process, .{ files, steps, @as(u16, @intCast(n * 100)), 100 }, .{});
            defer child.kill();
            try told.listen(&child, std.mem.indexOfScalar(u8, steps, 'k') != null);
        }
        const outside = cwal.fault.mutate;
        defer cwal.fault.mutate = outside;
        if (case.mutation.len > 0) cwal.fault.mutate = case.mutation;
        errdefer if (case.mutation.len == 0 and told.failed.items.len > 0) std.debug.print("failed steps: {s}\n", .{told.failed.items});
        if (case.last_page) |last| if (std.mem.find(u8, told.failed.items, " NoPage, ") != null) {
            last.* = true;
            return;
        };
        if (case.refused) |err| for ([_]bool{ true, false, false }) |read_only| {
            try testing.expectError(err, Database.openWithOptions(files.main, .{ .read_only = read_only }));
        };
        if (case.failed) |want| try testing.expectEqualStrings(want, told.failed.items);
        if (case.refused != null) return;
        if (live) |*db| {
            try resolveAll(db);
            try told.expect(files, db);
            _ = try commit(&told, files, db, 9000);
            db.deinit();
            live = null;
        }
        if (case.look == .reader) {
            var db = try Database.openWithOptions(files.main, .{ .read_only = true });
            defer db.deinit();
            const prepared = try db.preparedTransactions(gpa);
            defer gpa.free(prepared);
            if (prepared.len == 0) try told.expect(files, &db);
        }
        for (0..2) |n| {
            var db = try Database.open(files.main);
            defer db.deinit();
            try resolveAll(&db);
            try told.expect(files, &db);
            _ = try commit(&told, files, &db, @intCast(9100 + 10 * n));
            // An open beside this one.
            var beside = try Database.open(files.main);
            defer beside.deinit();
            try told.expect(files, &beside);
            _ = try commit(&told, files, &beside, @intCast(9101 + 10 * n));
            try told.expect(files, &db);
        }
        try goOn(&told, files);
        if (case.other) {
            var db = try Database.open(files.other);
            defer db.deinit();
            try db.sqlite_db.exec("insert into t values (1)");
        }
    }

    fn commit(told: *Told, files: Files, db: *Database, id: u16) !void {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const written = try write(arena_state.allocator(), files, db, id, false);
        try told.transactions.append(gpa, .{ .kind = .committed, .files = written, .id = id });
    }

    /// The set's stores can all be unbound, bound and written again, with
    /// nothing missing in any that no other database has.
    fn goOn(told: *Told, files: Files) !void {
        {
            var db = try Database.open(files.main);
            defer db.deinit();
            for ([_][]const u8{ "default", "nn", "qq" }) |name| {
                db.unbindNamedStore(.vector, name) catch |err| if (err != error.BoundStoreNotFound) return err;
            }
            // Replication ends the stream of an unbound store at a cut.
            if (cwal_set.replicationEnabled(db.cwal_conn.?)) _ = try cwal_set.replicationCut(db.cwal_conn.?);
            for ([_][:0]const u8{ files.p, files.away, files.q }, [_][]const u8{ "p", "moved", "q" }) |path, name| {
                std.Io.Dir.cwd().access(testing.io, path, .{}) catch continue;
                db.bindNamedStore(.vector, name, path) catch |err| if (err != error.MemberOwned) return err;
            }
            try told.expect(files, &db);
            try commit(told, files, &db, 9900);
        }
        var db = try Database.open(files.main);
        defer db.deinit();
        try told.expect(files, &db);
    }

    fn create(files: Files) !void {
        try membership.createSet(files.main, files.p);
        try zova.createVectorStore(files.q);
        {
            var db = try Database.create(files.other);
            defer db.deinit();
            try db.sqlite_db.exec("create table t(id integer primary key); insert into t values (0)");
        }
        var db = try Database.open(files.main);
        defer db.deinit();
        try db.bindNamedStore(.vector, "qq", files.q);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        for (try attached(arena, files, &db)) |store| {
            try db.sqlite_db.exec(try std.fmt.allocPrintSentinel(arena, "create table \"{s}\".t2(id integer primary key)", .{store.schema}, 0));
        }
        try db.sqlite_db.exec("create table t(id integer primary key); insert into t values (0)");
        try db.unbindNamedStore(.vector, "qq");
    }

    /// As `create`, with a main file that never had a store.
    fn createBare(files: Files) !void {
        try create(files);
        {
            var db = try Database.open(files.main);
            defer db.deinit();
            try db.unbindVectorStore();
        }
        for (suffixes) |suffix| {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const name = try std.fmt.bufPrint(&buf, "{s}{s}", .{ files.main, suffix });
            std.Io.Dir.cwd().deleteFile(testing.io, name) catch |err| if (err != error.FileNotFound) return err;
        }
        var db = try Database.create(files.main);
        defer db.deinit();
        try db.sqlite_db.exec("create table t(id integer primary key); insert into t values (0)");
    }

    fn print(case: Case) void {
        for (case.processes) |steps| std.debug.print(" [{s}]", .{steps});
    }
};

/// Run every case, and name those that fail.
fn runAll(cases: []const Case) !void {
    if (!cwal_set.available) return error.SkipZigTest;
    var bad: usize = 0;
    for (cases) |case| case.run() catch |err| {
        bad += 1;
        std.debug.print("{t}", .{err});
        if (zova.takeErrorDetail(err)) |detail| std.debug.print(" ({s})", .{detail});
        case.print();
        std.debug.print(" {t}\n", .{case.look});
    };
    if (bad == 0) return;
    std.debug.print("{d} of {d} cases failed\n", .{ bad, cases.len });
    return error.TestUnexpectedResult;
}

test "#895 a store unbound and bound again beside an open query, then a kill" {
    try runAll(&.{
        .{ .processes = &.{ "W r U", "r B W" } },
        .{ .processes = &.{ "W r U", "r B W" }, .look = .reader },
        .{ .processes = &.{ "W r U", "r B W" }, .look = .live },
        // The process keeps the store until main's checkpoint.
        .{ .processes = &.{"W r U B W"}, .failed = "B Busy, " },
        .{ .processes = &.{ "W r U", "r B W", "r U W" } },
        .{ .processes = &.{ "W r U", "r B W", "r U W", "r B W" } },
        .{ .processes = &.{ "W r U", "r B W", "r U W", "r B W", "r U W", "r B W" } },
        .{ .processes = &.{ "W r U", "r B Q W", "r W" } },
        .{ .processes = &.{ "W r U", "r Q W", "r B W" } },
        .{ .processes = &.{ "W r U", "r Q W", "r B W", "r U X W", "r B Q W" } },
        .{ .processes = &.{ "W r U", "r N W" } },
        .{ .processes = &.{ "W r U", "r N W", "r M W", "r B W" } },
        .{ .processes = &.{ "W r U", "O B U C", "r B W" } },
        .{ .processes = &.{ "W r U", "r B W", "r U W", "O B" }, .other = true },
        .{ .processes = &.{ "W r U", "r B W", "r U W", "O kbind-attached/write-m1 B" } },
        .{ .processes = &.{ "W r U", "d" } },
        .{ .processes = &.{ "W r U W", "m" } },
        .{ .processes = &.{ "W r U", "r B W", "r U W", "d" } },
        .{ .processes = &.{ "W r U", "r B W", "m W w" }, .failed = "W CommitSetNeedsRepair, " },
    });
}

test "#895 a store that was unbound and bound again is protected as before" {
    try runAll(&.{
        // Something other than Zova changed it. A store that was just bound,
        // for the first time or again, has a stamp from the next open on.
        .{ .processes = &.{ "W r B", "F" }, .failed = null, .refused = error.CommitSetNeedsRepair },
        .{ .processes = &.{ "r Q W", "r W", "f" }, .refused = error.CommitSetNeedsRepair },
        .{ .processes = &.{ "W r U", "r B W", "r W", "F" }, .refused = error.CommitSetNeedsRepair },
        .{ .processes = &.{ "W r U", "r B W", "r U W", "r N W", "r W", "F" }, .refused = error.CommitSetNeedsRepair },
        // Its file is missing.
        .{ .processes = &.{ "W r B", "d" }, .failed = null, .refused = error.CommitSetNeedsRepair },
        .{ .processes = &.{ "W r U", "r B W", "d" }, .refused = error.CommitSetNeedsRepair },
        .{ .processes = &.{ "W r U", "r N W", "d" }, .refused = error.CommitSetNeedsRepair },
        // It is no other database's.
        .{ .processes = &.{ "W r U", "r B W", "O B" }, .failed = "B MemberOwned, " },
        .{ .processes = &.{ "W r U", "r N W", "O B" }, .failed = "B MemberOwned, " },
        // Unbound, it is.
        .{ .processes = &.{ "W r U", "F" } },
    });
}

/// One bind or unbind of `p` beside an open query, whole or killed.
const single_steps = [_][]const u8{
    "r U W",
    "U W",
    "r k/unbind-committed U",
    "r kunbind-gate/hdr-m0 U",
    "r B W",
    "B W",
    "r k/bind-prepared B",
    "r k/bind-pending B",
    "r k/bind-attached B",
    "r kbind-attached/write-m1 B",
    "r kbind-attached/write-m2 B",
    "r kbind-attached/hdr-m0 B",
    "r kbind-attached/hdr-m1 B",
    "r W",
};

fn everySecondStep(first: []const u8) !void {
    var cases: [single_steps.len]Case = undefined;
    var processes: [single_steps.len][2][]const u8 = undefined;
    for (&cases, &processes, single_steps) |*case, *both, second| {
        both.* = .{ first, second };
        // A step may be refused, such as a bind of a bound store.
        case.* = .{ .processes = both, .failed = null };
    }
    try runAll(&cases);
}

test "#895 every step after `r U W`" {
    try everySecondStep(single_steps[0]);
}

test "#895 every step after `U W`" {
    try everySecondStep(single_steps[1]);
}

test "#895 every step after `r k/unbind-committed U`" {
    try everySecondStep(single_steps[2]);
}

test "#895 every step after `r kunbind-gate/hdr-m0 U`" {
    try everySecondStep(single_steps[3]);
}

test "#895 every step after `r B W`" {
    try everySecondStep(single_steps[4]);
}

test "#895 every step after `B W`" {
    try everySecondStep(single_steps[5]);
}

test "#895 every step after `r k/bind-prepared B`" {
    try everySecondStep(single_steps[6]);
}

test "#895 every step after `r k/bind-pending B`" {
    try everySecondStep(single_steps[7]);
}

test "#895 every step after `r k/bind-attached B`" {
    try everySecondStep(single_steps[8]);
}

test "#895 every step after `r kbind-attached/write-m1 B`" {
    try everySecondStep(single_steps[9]);
}

test "#895 every step after `r kbind-attached/write-m2 B`" {
    try everySecondStep(single_steps[10]);
}

test "#895 every step after `r kbind-attached/hdr-m0 B`" {
    try everySecondStep(single_steps[11]);
}

test "#895 every step after `r kbind-attached/hdr-m1 B`" {
    try everySecondStep(single_steps[12]);
}

test "#895 every step after `r W`" {
    try everySecondStep(single_steps[13]);
}

test "#895 opens beside the open query itself" {
    try runAll(&.{
        .{ .processes = &.{"W r U C W C W"} },
        .{ .processes = &.{"W r U C B W C W"}, .failed = "B Busy, " },
        .{ .processes = &.{"W r U C N W C W"}, .failed = "N Busy, " },
        .{ .processes = &.{"W r U C Y W C W"} },
        .{ .processes = &.{"r Q W U X W C W"} },
        .{ .processes = &.{ "W r U", "r B W C W" } },
        .{ .processes = &.{ "W r U", "r B W C W", "r U C W Y W C W" } },
        .{ .processes = &.{ "W r U", "r Y W C W" } },
        .{ .processes = &.{ "W r U", "r Y W C W" }, .look = .reader },
    });
}

test "#895 a torn unbind or bind of a store that is in two slots" {
    try runAll(&.{
        .{ .processes = &.{ "W r U", "r B W Q W", "r kunbind-gate/write-m0 U" } },
        .{ .processes = &.{ "W r U", "r B W Q W", "r kunbind-gate/sync-m0 U" } },
        .{ .processes = &.{ "W r U", "r B W Q W", "r kunbind-gate/hdr-m0 U" } },
        .{ .processes = &.{ "W r U", "r B W Q W", "r kunbind-gate/write-m3 U" } },
        .{ .processes = &.{ "W r U", "r B W Q W", "r kunbind-gate/sync-m3 U" } },
        .{ .processes = &.{ "W r U", "r kbind-attached/write-m0 B" } },
        .{ .processes = &.{ "W r U", "r kbind-attached/sync-m0 B" } },
        .{ .processes = &.{ "W r U", "r kbind-attached/write-m2 B" } },
        .{ .processes = &.{ "W r U", "r kbind-attached/sync-m2 B" } },
        .{ .processes = &.{ "W r U", "r kbind-attached/hdr-m0 B" } },
        .{ .processes = &.{ "W r U", "r kbind-attached/sync-m0 B", "r B W" } },
        .{ .processes = &.{ "W r U", "r kbind-attached/sync-m0 N", "r W" } },
        .{ .processes = &.{ "W r U", "r kbind-attached/sync-m0 Y", "r B W" } },
    });
}

test "#895 two stores unbound beside an open query, then a kill" {
    try runAll(&.{
        .{ .processes = &.{"r Q W U X W"} },
        .{ .processes = &.{"r Q W U X W"}, .look = .reader },
        .{ .processes = &.{"r Q W U X W"}, .look = .live },
        .{ .processes = &.{"r Q W X U W"} },
        .{ .processes = &.{"r Q W U W"} },
        .{ .processes = &.{ "r Q W U X W", "m W", "w" } },
        .{ .processes = &.{ "r Q W U X W", "m W" } },
        .{ .processes = &.{"r Q W U e X W"} },
        .{ .processes = &.{ "Q W kunbind-gate/unbind-committed U", "X W" } },
        .{ .processes = &.{"Q W U kunbind-gate/unbind-committed X"} },
        .{ .processes = &.{"Q W U X W"} },
        .{ .processes = &.{ "r Q W U X W", "r B W" } },
    });
}

test "#895 a torn unbind of one of two stores" {
    try runAll(&.{
        .{ .processes = &.{ "Q W C", "r W kunbind-gate/write-m0 X" } },
        .{ .processes = &.{ "Q W C", "r W kunbind-gate/write-m0 U" } },
        .{ .processes = &.{ "Q W C", "r W kunbind-gate/write-m1 X" } },
        .{ .processes = &.{ "Q W C", "r W kunbind-gate/write-m2 U" } },
        .{ .processes = &.{ "Q W C", "r W kunbind-gate/sync-m0 X" } },
        .{ .processes = &.{ "Q W C", "r W kunbind-gate/sync-m0 U" } },
        .{ .processes = &.{ "Q W C", "r W kunbind-gate/sync-m1 X" } },
        .{ .processes = &.{ "Q W C", "r W kunbind-gate/sync-m2 U" } },
        .{ .processes = &.{ "Q W C", "r W kunbind-gate/hdr-m0 X" } },
        .{ .processes = &.{ "Q W C", "r W kunbind-gate/hdr-m0 U" } },
        .{ .processes = &.{ "Q W C", "r W kunbind-gate/hdr-m1 X" } },
        .{ .processes = &.{ "Q W C", "r W kunbind-gate/hdr-m2 U" } },
        .{ .processes = &.{"r Q W U kunbind-gate/write-m0 X"} },
        .{ .processes = &.{"r Q W U kunbind-gate/sync-m0 X"} },
        .{ .processes = &.{ "Q W C", "r W g kunbind-gate/sync-m0 X" } },
        .{ .processes = &.{ "r Q W kunbind-gate/write-m0 U", "W" } },
        .{ .processes = &.{ "r Q W kunbind-gate/sync-m0 U", "W" } },
        .{ .processes = &.{ "r Q W kunbind-gate/write-m2 U", "W" } },
    });
}

test "#895 a store bound under the name of one that was unbound beside an open query" {
    try runAll(&.{
        .{ .processes = &.{ "W r U", "r Y W" } },
        .{ .processes = &.{"W r U Y W"} },
        .{ .processes = &.{ "W r U", "r Y W" }, .look = .reader },
        .{ .processes = &.{ "W r U", "r Y W" }, .look = .live },
        .{ .processes = &.{ "W r U", "r Y W", "r U W" } },
        .{ .processes = &.{ "W r U", "r Y W", "r U B W" } },
        .{ .processes = &.{ "W r U", "r Y W N W" } },
        .{ .processes = &.{ "W r U", "r kbind-attached/sync-m0 Y" } },
        .{ .processes = &.{ "W r U", "r kbind-attached/sync-m2 Y" } },
        .{ .processes = &.{ "W r U", "r Y W", "r kunbind-gate/sync-m0 U" } },
        .{ .processes = &.{ "W r U", "r Y W", "r U W", "r B W" } },
    });
}

test "#895 a store unbound and bound again in a set with replication" {
    try runAll(&.{
        .{ .processes = &.{ "E W Z", "W r U Z", "r B W" } },
        .{ .processes = &.{ "E W Z", "W r U Z", "r B W Z W" } },
        .{ .processes = &.{ "E W Z", "W r U W Z", "r B W Z", "r U W" } },
        .{ .processes = &.{ "E W Z", "r Q W Z U X W" }, .failed = "X Busy, " },
        .{ .processes = &.{ "W r U", "r B W", "E W" } },
        .{ .processes = &.{ "E W Z", "W r U Z", "r Y W Z" } },
    });
}

test "#895 a store unbound and bound again, then moved or lost" {
    try runAll(&.{
        .{ .processes = &.{ "W r U", "r B W", "m R" } },
        .{ .processes = &.{ "W r U", "r B W", "m k/relocate-committed R", "W" } },
        .{ .processes = &.{ "W r U", "r B W", "d D" } },
        .{ .processes = &.{ "W C", "m k/relocate-committed R", "r U" } },
        .{ .processes = &.{ "W C", "m k/relocate-committed R", "U" } },
        .{ .processes = &.{ "W C", "m k/relocate-committed R", "r kunbind-gate/unbind-committed U" } },
        .{ .processes = &.{ "W C", "m R", "r U" } },
        .{ .processes = &.{ "W C", "m k/relocate-committed R", "r U", "r w kbind-prepared/write-m0 B" } },
    });
}

test "#895 prepared transactions and splits beside a store that was unbound and bound again" {
    try runAll(&.{
        .{ .processes = &.{ "W r U", "r B W P" } },
        .{ .processes = &.{ "W r U", "r B P" } },
        .{ .processes = &.{ "W r U", "r B W P" }, .look = .reader },
        .{ .processes = &.{"r Q W U X P"} },
        .{ .processes = &.{"r Q W U P"} },
        .{ .processes = &.{ "W r U", "r Y P" } },
        .{ .processes = &.{ "W r U", "r B P", "r T W" } },
        .{ .processes = &.{ "W r U", "r B P", "r T U W" } },
        .{ .processes = &.{ "W r U", "r B P", "U" }, .failed = "U Busy, " },
        .{ .processes = &.{ "P", "r T U", "r B W" } },
        .{ .processes = &.{"W r U d S W"}, .deletes_open = true },
        .{ .processes = &.{ "W r U", "d S W" } },
        .{ .processes = &.{ "W r U", "d r S W", "r U W" } },
    });
}

/// Main's file after `before`, with every first part of the pages of its WAL,
/// and with every single one: it can then list a store in two slots or in
/// none, or two stores under one name.
fn everyHalfCheckpoint(before: [2][]const u8) !void {
    return everyHalfCheckpointOf(false, before);
}

fn everyHalfCheckpointOf(bare: bool, before: [2][]const u8) !void {
    var bad = false;
    for ([_]u8{ 'h', 'H' }) |how| {
        var n: usize = 1;
        while (true) : (n += 1) {
            var buf: [8]u8 = undefined;
            const half = try std.fmt.bufPrint(&buf, "{c}{d}", .{ how, n });
            var told_end = false;
            runAll(&.{.{ .processes = &.{ before[0], before[1], half }, .bare = bare, .last_page = &told_end }}) catch {
                bad = true;
            };
            if (told_end) break;
        }
        // Main's rows, their index and its first page at least.
        try testing.expect(n > 3);
    }
    if (bad) return error.TestUnexpectedResult;
}

test "#895 a checkpoint of main that died halfway, after an unbind and a bind of the same store" {
    try everyHalfCheckpoint(.{ "W r U", "r B W" });
}

test "#895 a checkpoint of main that died halfway, after a store got another name" {
    try everyHalfCheckpoint(.{ "W r U", "r N W" });
}

test "#895 a checkpoint of main that died halfway, after another store got its name" {
    try everyHalfCheckpoint(.{ "W r U", "r Y W" });
}

test "#895 a checkpoint of main that died halfway, after two unbinds and a bind" {
    try everyHalfCheckpoint(.{ "r Q W U X W", "r B W" });
}

test "#895 a checkpoint of main that died halfway, after a bind that died" {
    try everyHalfCheckpoint(.{ "W r U", "r k/bind-attached B" });
}

test "#895 a checkpoint of main that died halfway, after a bind under another name that died" {
    try everyHalfCheckpoint(.{ "W r U", "r k/bind-attached N" });
}

/// Every mutation of the rules makes an open fail that must not.
fn found(mutation: []const u8, err: anyerror, processes: []const []const u8) !void {
    if (!cwal_set.available) return error.SkipZigTest;
    const case: Case = .{ .processes = processes, .failed = null, .mutation = mutation };
    try testing.expectError(err, case.run());
}

/// As `found`, for one of the pages that a checkpoint can end after, or for
/// one that it can have written alone.
fn foundHalfway(mutation: []const u8, how: u8, before: [2][]const u8) !void {
    if (!cwal_set.available) return error.SkipZigTest;
    var n: usize = 1;
    while (true) : (n += 1) {
        var buf: [8]u8 = undefined;
        const half = try std.fmt.bufPrint(&buf, "{c}{d}", .{ how, n });
        var told_end = false;
        const case: Case = .{ .processes = &.{ before[0], before[1], half }, .mutation = mutation, .last_page = &told_end };
        case.run() catch |err| return testing.expectEqual(error.CommitSetNeedsRepair, err);
        if (told_end) return error.TestUnexpectedResult;
    }
}

test "#895 mutation rebound-store-refused: a store that was bound again is refused" {
    try found("rebound-store-refused", error.CommitSetNeedsRepair, &.{ "W r U", "r B W" });
}

test "#895 mutation listed-twice-refused: a store that main's file lists as bound and as pending is refused" {
    try foundHalfway("listed-twice-refused", 'h', .{ "W r U", "r k/bind-attached N" });
}

test "#895 mutation rows-by-index: a store has the slot of another one" {
    try foundHalfway("rows-by-index", 'H', .{ "W r U", "r Y W" });
}

test "#895 mutation unlisted-counted: the marker of an unbound store names one that is gone" {
    try found("unlisted-counted", error.CommitSetNeedsRepair, &.{ "W r U", "r B W", "r U W" });
    try found("unlisted-counted", error.CommitSetNeedsRepair, &.{"r Q W U X W"});
}

test "#895 mutation unlisted-lacks: a commit is lost that only a store of a torn unbind seems to lack" {
    // The rules of #937 would refuse the set first, or leave the commit to a
    // pass that sees it in main.
    try found("unlisted-lacks,dropped-twice,dropped-same-pass", error.LostInMain, &.{ "Q W C", "r W kunbind-gate/sync-m0 U" });
    try found("unlisted-lacks,dropped-twice,dropped-same-pass", error.LostInMain, &.{ "Q W C", "r W kunbind-gate/write-m1 X" });
}

test "#895 mutation unlisted-attached: two stores of one name are attached" {
    try found("unlisted-attached", error.SqliteError, &.{ "W r U", "r Y W" });
}

// While a query is open, a checkpoint can copy the page that names main's
// store table and not the table's own page, which then has old content in
// main's file that is no store row.
test "#908 a store unbound or bound beside an open query, after the first bind was" {
    const first = [_][]const u8{ "W r B W", "W r B" };
    const second = [_][]const u8{ "r U", "r U C", "r U W", "r Q W", "r A W" };
    var cases: [2 * second.len + 12]Case = undefined;
    var processes: [2 * second.len][2][]const u8 = undefined;
    for (0..2 * second.len) |i| {
        processes[i] = .{ first[i / second.len], second[i % second.len] };
        cases[i] = .{ .processes = &processes[i], .bare = true, .look = if (i % 2 == 0) .writer else .reader };
    }
    cases[2 * second.len ..].* = .{
        // An open beside the handle that unbound the store.
        .{ .processes = &.{ "W r B W", "r U r" }, .bare = true },
        .{ .processes = &.{ "W r B W", "r U" }, .bare = true, .look = .live },
        // Closed, with the query ended and with it left open.
        .{ .processes = &.{ "W r Q e C", "r X e C" }, .bare = true },
        .{ .processes = &.{ "W r Q l C", "r X l C" }, .bare = true },
        .{ .processes = &.{ "W r Q C l", "r X C l" }, .bare = true, .look = .reader },
        .{ .processes = &.{ "W r B W", "r U W", "r B W" }, .bare = true },
        .{ .processes = &.{ "W r B W", "r U W", "r N W", "r M W" }, .bare = true },
        .{ .processes = &.{ "W r B W", "r U W", "r A Y W" }, .bare = true },
        .{ .processes = &.{ "W r B W", "r kunbind-gate/hdr-m0 U" }, .bare = true, .failed = null },
        .{ .processes = &.{ "W r B W", "r kunbind-gate/write-m1 U" }, .bare = true, .failed = null },
        .{ .processes = &.{ "W r B W", "r k/bind-pending Q" }, .bare = true, .failed = null },
        .{ .processes = &.{ "d W r S W", "r U W", "r Y W" }, .bare = true },
    };
    try runAll(&cases);
}

test "#908 a checkpoint of main that died halfway, after the first bind and an unbind" {
    try everyHalfCheckpointOf(true, .{ "W r B W", "r U W" });
}

test "#908 a checkpoint of main that died halfway, after the first two binds" {
    try everyHalfCheckpointOf(true, .{ "W r B W", "r Q W" });
}

test "#908 mutation stale-rows-refused: main's old page is taken for a damaged list" {
    if (!cwal_set.available) return error.SkipZigTest;
    const case: Case = .{ .processes = &.{ "W r B W", "r U" }, .bare = true, .mutation = "stale-rows-refused" };
    try testing.expectError(error.BoundStoreInvalid, case.run());
}

/// Statements that make a row of main's store table, or the key of a bind,
/// one that Zova never writes.
const damages = [_][:0]const u8{
    "update _zova_bound_stores set slot = 0",
    "update _zova_bound_stores set slot = 40",
    "update _zova_bound_stores set slot = 'x'",
    "update _zova_bound_stores set role = 'x'",
    "update _zova_bound_stores set name = 'Not a name'",
    "update _zova_bound_stores set name = printf('%0200d', 1)",
    "update _zova_bound_stores set path = 'store.txt'",
    "update _zova_bound_stores set path = 'gone.zova'",
    "update _zova_bound_stores set store_id = 'x'",
    "update _zova_bound_stores set bound_set_id = 'x'",
    "insert into _zova_meta (key, value) values ('cwal_pending_bind', 'x')",
};

const Where = enum { file, file_and_wal, wal, healed_in_wal };

/// Make a set, damage it with `damage`, and open it with `mutation`: the
/// error, or null.
fn openDamaged(damage: [:0]const u8, where: Where, read_only: bool, mutation: []const u8) !?anyerror {
    var d = membership.Dir.init();
    defer d.deinit();
    const main = try d.path("m.zova");
    try membership.createSet(main, try d.path("p.zova"));
    {
        var raw = try sqlite.Database.open(main);
        defer raw.deinit();
        _ = sqlite.c.sqlite3_db_config(raw.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
        try raw.exec("pragma ignore_check_constraints = on; pragma wal_checkpoint(truncate); create table before_damage as select * from _zova_bound_stores");
        if (where != .wal) try raw.exec("pragma wal_checkpoint(truncate)");
        try raw.exec(damage);
        if (where != .wal) try raw.exec("pragma wal_checkpoint(truncate)");
        switch (where) {
            .file, .wal => {},
            .file_and_wal => try raw.exec("create table later(x)"),
            .healed_in_wal => try raw.exec("begin; delete from _zova_bound_stores; insert into _zova_bound_stores select * from before_damage; delete from _zova_meta where key = 'cwal_pending_bind'; commit"),
        }
    }
    const outside = cwal.fault.mutate;
    defer cwal.fault.mutate = outside;
    cwal.fault.mutate = mutation;
    var db = Database.openWithOptions(main, .{ .read_only = read_only }) catch |err| return @as(?anyerror, err);
    defer db.deinit();
    var stores = try db.listStores(gpa);
    defer stores.deinit(gpa);
    try testing.expectEqual(1, stores.items.len);
    return null;
}

test "#908 a damaged store list is refused as before" {
    if (!cwal_set.available) return error.SkipZigTest;
    var bad: usize = 0;
    for (damages) |damage| for (std.enums.values(Where)) |where| for ([_]bool{ false, true }) |read_only| {
        // An old page cannot be a whole row with a path that Zova refuses.
        const healed = where == .healed_in_wal and std.mem.find(u8, damage, "store.txt") == null;
        const now = try openDamaged(damage, where, read_only, "");
        const before = if (healed) null else try openDamaged(damage, where, read_only, "stale-rows-refused,rows-by-index");
        const same = if (now) |a| if (before) |b| a == b else false else before == null;
        if (same) continue;
        bad += 1;
        std.debug.print("{s}, {t}, read-only {}: {t}, not {t}\n", .{ damage, where, read_only, now orelse error.Opened, before orelse error.Opened });
    };
    try testing.expectEqual(0, bad);
}

test "#908 mutation damaged-list-stale: a damaged list is taken for main's old page" {
    if (!cwal_set.available) return error.SkipZigTest;
    var missed: usize = 0;
    for (damages) |damage| {
        const err = try openDamaged(damage, .file, false, "damaged-list-stale");
        if (err == null or err.? != (try openDamaged(damage, .file, false, "")) orelse error.Opened) missed += 1;
    }
    try testing.expect(missed > 0);
}
