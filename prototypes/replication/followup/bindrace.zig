//! Follow-up B: does the E3 bind `Corrupt` (REPORT 3.10) need replication?
//! Uses only the public Zova API, so it builds in the 89b6aa9 tree and in the
//! prototype tree alike (followup/build.patch adds the `bindrace` step).
//!
//!   zova-bindrace create <main> <stores>
//!   zova-bindrace workload <main> <seed> <ops>
//!       the E3 workload without its replication parts (same op mix and seed
//!       sequence as `zova-repl workload`)
//!   zova-bindrace reader <main> <interval_us> <seconds> [scan]
//!       an ordinary read-only handle: begin, read every attached schema
//!       (`scan`: every page, through `pragma quick_check`, like the hashing
//!       producer; otherwise sqlite_schema only), rollback, sleep
const std = @import("std");
const zova = @import("zova");

const Database = zova.Database;

extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
extern "c" fn usleep(us: c_uint) c_int;
extern "c" fn time(t: ?*i64) i64;

fn die(comptime fmt: []const u8, a: anytype) noreturn {
    std.debug.print(fmt ++ "\n", a);
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) die("usage: zova-bindrace create|workload|reader <main> ...", .{});
    const cmd = args[1];
    const main_path = args[2];
    if (std.mem.eql(u8, cmd, "create")) return create(main_path, try std.fmt.parseInt(u32, args[3], 10));
    if (std.mem.eql(u8, cmd, "workload")) return workload(main_path, try std.fmt.parseInt(u64, args[3], 10), try std.fmt.parseInt(u32, args[4], 10));
    if (std.mem.eql(u8, cmd, "reader")) return reader(
        main_path,
        try std.fmt.parseInt(u32, args[3], 10),
        try std.fmt.parseInt(i64, args[4], 10),
        args.len > 5 and std.mem.eql(u8, args[5], "scan"),
    );
    die("unknown command {s}", .{cmd});
}

fn storePath(buf: []u8, main_path: []const u8, n: u32) [:0]const u8 {
    const stem = if (std.mem.endsWith(u8, main_path, ".zova")) main_path[0 .. main_path.len - 5] else main_path;
    return std.fmt.bufPrintSentinel(buf, "{s}.s{d}.zova", .{ stem, n }, 0) catch unreachable;
}

fn storeName(buf: []u8, n: u32) []const u8 {
    return std.fmt.bufPrint(buf, "s{d}", .{n}) catch unreachable;
}

var bind_step: []const u8 = "";

fn bindNew(db: *Database, main_path: []const u8, n: u32) !void {
    var pb: [4096]u8 = undefined;
    const p = storePath(&pb, main_path, n);
    bindSteps(db, p, n) catch |e| {
        const w = mainWalIndex(main_path);
        std.debug.print("bind s{d}: {s} at step {s} (main wal-index: mxFrame={d} nBackfill={d})\n", .{ n, @errorName(e), bind_step, w[0], w[1] });
        if (@errorReturnTrace()) |t| std.debug.dumpErrorReturnTrace(t);
        return e;
    };
}

extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn pread(fd: c_int, buf: [*]u8, n: usize, off: i64) isize;
extern "c" fn close(fd: c_int) c_int;

/// main's wal-index header right after a failure: mxFrame (WalIndexHdr
/// offset 16) and the checkpoint's nBackfill (WalCkptInfo, offset 96).
/// nBackfill below mxFrame means a partial checkpoint: main's database file
/// then holds no single commit's state.
fn mainWalIndex(main_path: []const u8) [2]u32 {
    var b: [4200]u8 = undefined;
    const shm = std.fmt.bufPrintSentinel(&b, "{s}-shm", .{main_path}, 0) catch unreachable;
    const fd = open(shm.ptr, 0);
    if (fd < 0) return .{ 0, 0 };
    defer _ = close(fd);
    var h: [100]u8 = undefined;
    if (pread(fd, &h, h.len, 0) != h.len) return .{ 0, 0 };
    return .{ std.mem.readInt(u32, h[16..20], .little), std.mem.readInt(u32, h[96..100], .little) };
}

fn bindSteps(db: *Database, p: [:0]const u8, n: u32) !void {
    var nb: [16]u8 = undefined;
    bind_step = "create";
    try zova.createVectorStore(p);
    bind_step = "bind";
    try db.bindNamedStore(.vector, storeName(&nb, n), p);
    bind_step = "view";
    const view = try db.storeView(.vector, storeName(&nb, n));
    bind_step = "collection";
    try (try view.vectors()).createVectorCollection("c", .{ .dimensions = 8, .metric = .l2 });
}

fn create(main_path: [:0]const u8, stores: u32) !u8 {
    var db = try Database.create(main_path);
    defer db.deinit();
    try db.exec("create table w(k integer primary key, v blob)");
    var i: u32 = 1;
    while (i <= stores) : (i += 1) try bindNew(&db, main_path, i);
    return 0;
}

fn exists(path: [*:0]const u8) bool {
    return access(path, 0) == 0;
}

fn reader(main_path: [:0]const u8, interval_us: u32, seconds: i64, scan: bool) !u8 {
    const end = time(null) + seconds;
    var rounds: u64 = 0;
    var errors: u64 = 0;
    var db = try Database.openWithOptions(main_path, .{ .read_only = true });
    defer db.deinit();
    while (time(null) < end) {
        rounds += 1;
        readRound(&db, scan) catch |err| {
            errors += 1;
            std.debug.print("reader round {d}: {s}\n", .{ rounds, @errorName(err) });
            db.rollback() catch {};
        };
        if (interval_us != 0) _ = usleep(interval_us);
    }
    std.debug.print("reader: {d} rounds, {d} errors\n", .{ rounds, errors });
    return 0;
}

fn readRound(db: *Database, scan: bool) !void {
    // As the producer does: a first transaction refreshes the membership,
    // the second one reads.
    try db.begin();
    db.rollback() catch {};
    try db.begin();
    defer db.rollback() catch {};
    var names: [32][64]u8 = undefined;
    var lens: [32]usize = undefined;
    var n: usize = 0;
    {
        var st = try db.sqlite_db.prepare("select name from pragma_database_list where name <> 'temp'");
        defer st.deinit();
        while (try st.step() == .row and n < names.len) {
            const t = st.columnText(0);
            const l = @min(t.len, 63);
            @memcpy(names[n][0..l], t[0..l]);
            lens[n] = l;
            n += 1;
        }
    }
    for (0..n) |i| {
        var q: [256]u8 = undefined;
        const sql = if (scan)
            std.fmt.bufPrintSentinel(&q, "pragma \"{s}\".quick_check", .{names[i][0..lens[i]]}, 0) catch unreachable
        else
            std.fmt.bufPrintSentinel(&q, "select count(*) from \"{s}\".sqlite_schema", .{names[i][0..lens[i]]}, 0) catch unreachable;
        var st = try db.sqlite_db.prepare(sql);
        defer st.deinit();
        while (try st.step() == .row) {
            if (scan) {
                const t = st.columnText(0);
                if (!std.mem.eql(u8, t, "ok")) std.debug.print("reader: quick_check {s}: {s}\n", .{ names[i][0..lens[i]], t });
            }
        }
    }
}

fn workload(main_path: [:0]const u8, seed: u64, ops: u32) !u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    var db = try Database.open(main_path);
    var next_store: u32 = 1;
    var live: std.ArrayList(u32) = .empty;
    defer live.deinit(std.heap.c_allocator);
    while (true) : (next_store += 1) {
        var nb: [16]u8 = undefined;
        _ = db.storeView(.vector, storeName(&nb, next_store)) catch break;
        try live.append(std.heap.c_allocator, next_store);
    }
    var counts: [12]u64 = @splat(0);
    var blob: [6000]u8 = undefined;
    var key: i64 = blk: {
        var st = try db.sqlite_db.prepare("select coalesce(max(k), 0) from w");
        defer st.deinit();
        _ = try st.step();
        break :blk st.columnInt64(0);
    };
    var i: u32 = 0;
    while (i < ops) : (i += 1) {
        const r = rnd.uintLessThan(u32, 100);
        rnd.bytes(&blob);
        const len = 100 + rnd.uintLessThan(usize, 5000);
        key += 1;
        const op: usize = if (r < 35) 0 else if (r < 70) 1 else if (r < 75) 2 else if (r < 78) 3 else if (r < 81) 4 else if (r < 87) 5 else if (r < 89) 6 else if (r < 94) 7 else if (r < 96) 8 else 9;
        const res: anyerror!void = switch (op) {
            0 => blk: {
                var stmt = db.sqlite_db.prepare("insert into w values (?1, ?2)") catch |e| break :blk e;
                defer stmt.deinit();
                stmt.bindInt64(1, key) catch |e| break :blk e;
                stmt.bindBlob(2, blob[0..len]) catch |e| break :blk e;
                _ = stmt.step() catch |e| break :blk e;
            },
            1 => blk: {
                if (live.items.len == 0) break :blk;
                const s = live.items[rnd.uintLessThan(usize, live.items.len)];
                var nb: [16]u8 = undefined;
                const view = db.storeView(.vector, storeName(&nb, s)) catch |e| break :blk e;
                const vv = view.vectors() catch |e| break :blk e;
                db.begin() catch |e| break :blk e;
                var ok = false;
                defer if (!ok) db.rollback() catch {};
                var stmt = db.sqlite_db.prepare("insert into w values (?1, ?2)") catch |e| break :blk e;
                defer stmt.deinit();
                stmt.bindInt64(1, key) catch |e| break :blk e;
                stmt.bindBlob(2, blob[0..@min(len, 800)]) catch |e| break :blk e;
                _ = stmt.step() catch |e| break :blk e;
                var idb: [32]u8 = undefined;
                const id = std.fmt.bufPrint(&idb, "v{d}", .{key}) catch unreachable;
                var vals: [8]f32 = undefined;
                for (&vals, 0..) |*v, j| v.* = @floatFromInt(j + @as(usize, @intCast(@mod(key, 97))));
                vv.putVector("c", id, .{ .f32 = &vals }) catch |e| break :blk e;
                db.commit() catch |e| break :blk e;
                ok = true;
            },
            2 => blk: {
                if (live.items.len >= 4) break :blk;
                while (true) : (next_store += 1) {
                    var pb: [4096]u8 = undefined;
                    if (!exists(storePath(&pb, main_path, next_store).ptr)) break;
                }
                bindNew(&db, main_path, next_store) catch |e| break :blk e;
                live.append(std.heap.c_allocator, next_store) catch {};
                next_store += 1;
            },
            3 => blk: {
                if (live.items.len == 0) break :blk;
                const idx = rnd.uintLessThan(usize, live.items.len);
                var nb: [16]u8 = undefined;
                db.unbindNamedStore(.vector, storeName(&nb, live.items[idx])) catch |e| break :blk e;
                _ = live.swapRemove(idx);
            },
            4 => db.exec("delete from w where k % 3 = 0 and k > (select max(k) - 300 from w)"),
            5 => blk: {
                _ = db.checkpoint(if (rnd.boolean()) .truncate else .restart) catch |e| break :blk e;
            },
            6 => db.vacuum(),
            7 => db.exec("update w set v = zeroblob(length(v)) where k % 7 = 0"),
            8 => blk: {
                db.deinit();
                db = Database.open(main_path) catch |e| die("reopen: {s}", .{@errorName(e)});
                break :blk;
            },
            9 => if (db.checkpoint(.passive)) |_| {} else |e| e,
            else => unreachable,
        };
        if (res) |_| counts[op] += 1 else |err| {
            counts[10] += 1;
            std.debug.print("workload op {d}: {s}\n", .{ op, @errorName(err) });
        }
    }
    db.deinit();
    std.debug.print("workload done: solo={d} multi={d} bind={d} unbind={d} delete={d} ckpt={d} vacuum={d} update={d} reopen={d} passive={d} errors={d}\n", .{
        counts[0], counts[1], counts[2], counts[3], counts[4], counts[5], counts[6], counts[7], counts[8], counts[9], counts[10],
    });
    return 0;
}
