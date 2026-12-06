//! Replication prototype tool (prototypes/replication). Built in the
//! prototype tree by setup.sh as `zova-repl`; not production code.
//!
//!   zova-repl create <main> <stores>            a CWAL set with <stores> vector stores
//!   zova-repl enable <main> [policy] [limit]    cwal-2-repl, checkpointed into main's
//!                                               file, then <main>-repl/ (E1 finding)
//!   zova-repl produce <main> <interval_us> <cuts|0> [hash] [wake=<min_us>]
//!                                               the producer (src/producer.zig):
//!                                               full cuts, copies, bootstrap
//!                                               images, cuts.log; `wake=` sleeps
//!                                               on the commit wake-up instead of
//!                                               polling (follow-up C)
//!   zova-repl workload <main> <seed> <ops> [no-close]
//!   zova-repl status <main>
//!   zova-repl e5 <main> <action> [arg]          E5 single steps (see e5())
const std = @import("std");
const zova = @import("zova");
const repl = @import("zova_repl");
const sys = @import("cwal_sys");
const producer = @import("repl_producer");

const Database = zova.Database;

fn die(comptime fmt: []const u8, a: anytype) noreturn {
    std.debug.print(fmt ++ "\n", a);
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) die("usage: zova-repl create|enable|produce|workload|status <main> ...", .{});
    const cmd = args[1];
    const main_path = args[2];
    if (std.mem.eql(u8, cmd, "create")) return create(main_path, try std.fmt.parseInt(u32, args[3], 10));
    if (std.mem.eql(u8, cmd, "enable")) {
        const policy: repl.Policy = if (args.len > 3) std.meta.stringToEnum(repl.Policy, args[3]) orelse die("policy?", .{}) else .invalidate;
        const limit: u32 = if (args.len > 4) try std.fmt.parseInt(u32, args[4], 10) else 0;
        return enable(main_path, policy, limit);
    }
    if (std.mem.eql(u8, cmd, "produce")) {
        var o: producer.Options = .{
            .interval_us = try std.fmt.parseInt(u32, args[3], 10),
            .max_cuts = try std.fmt.parseInt(u64, args[4], 10),
        };
        for (args[5..]) |a| {
            if (std.mem.eql(u8, a, "hash")) o.hash = true else if (std.mem.startsWith(u8, a, "wake=")) {
                o.wake = true;
                o.min_interval_us = try std.fmt.parseInt(u32, a[5..], 10);
            } else die("produce: unknown option {s}", .{a});
        }
        return produce(main_path, o);
    }
    if (std.mem.eql(u8, cmd, "workload")) return workload(
        main_path,
        try std.fmt.parseInt(u64, args[3], 10),
        try std.fmt.parseInt(u32, args[4], 10),
        args.len > 5 and std.mem.eql(u8, args[5], "no-close"),
    );
    if (std.mem.eql(u8, cmd, "status")) return status(main_path);
    if (std.mem.eql(u8, cmd, "e5")) return e5(main_path, args[3..]);
    die("unknown command {s}", .{cmd});
}

// -- Set setup ----------------------------------------------------------------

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
        std.debug.print("bind s{d}: {s} at step {s}\n", .{ n, @errorName(e), bind_step });
        if (@errorReturnTrace()) |t| std.debug.dumpErrorReturnTrace(t);
        return e;
    };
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

fn enable(main_path: [:0]const u8, policy: repl.Policy, limit: u32) !u8 {
    {
        var db = try Database.open(main_path);
        defer db.deinit();
        try db.exec("update _zova_meta set value = 'cwal-2-repl' where key = 'commit_protocol'");
        // E1: an incompatible build reads the protocol from main's database
        // file, so the value must be there before any history exists.
        _ = try db.checkpoint(.truncate);
    }
    var buf: [4096]u8 = undefined;
    const real = std.fmt.bufPrintSentinel(&buf, "{s}", .{main_path}, 0) catch unreachable;
    var full: [4096]u8 = undefined;
    const rp = sys.realpath(real.ptr, &full) orelse die("realpath", .{});
    try repl.Source.create(std.mem.sliceTo(rp, 0), policy, limit);
    return 0;
}

fn status(main_path: [:0]const u8) !u8 {
    var full: [4096]u8 = undefined;
    const rp = sys.realpath(main_path.ptr, &full) orelse die("realpath", .{});
    const src = repl.Source.open(std.mem.sliceTo(rp, 0)) orelse die("no history", .{});
    defer src.close();
    const st = src.st;
    std.debug.print("invalid={d} reason={d} slot={d} c={d} policy={d} limit={d} refusals={d} allows={d} seals={d} inline={d} close_refusals={d} backpressure={d}\n", .{
        st.invalid, st.reason, st.inval_slot, st.inval_c, st.policy, st.limit_frames, st.gate_refusals, st.gate_allows, st.seals, st.inline_copies, st.close_refusals, st.backpressure_hits,
    });
    for (0..repl.max_slots) |s| {
        const sl = src.slot(s);
        if (sl.active == 0 and sl.stream == 0) continue;
        std.debug.print("slot {d}: active={d} stream={d} copied_mx={d} c={d} gen_start={d} seal={d}@{d}\n", .{ s, sl.active, sl.stream, sl.copied_mx, sl.c, sl.gen_start_c, sl.seal_kind, sl.seal_mx });
    }
    return 0;
}

// -- Producer -----------------------------------------------------------------

fn fileId(path: [*:0]const u8) ?[2]u64 {
    return producer.fileId(path);
}

var stop_flag: std.atomic.Value(bool) = .init(false);

fn onTerm(_: c_int) callconv(.c) void {
    stop_flag.store(true, .release);
}

/// The producer as its own process. SIGTERM stops it after the current cut
/// and prints its statistics (follow-up C); E3 and E5 kill it with SIGKILL.
fn produce(main_path: [:0]const u8, o_in: producer.Options) !u8 {
    var o = o_in;
    o.stop = &stop_flag;
    _ = sys.signal(sys.SIGTERM, onTerm);
    var stats: producer.Stats = .{};
    defer stats.deinit();
    const rc = try producer.run(main_path, o, &stats);
    var full: [4096]u8 = undefined;
    const rp = std.mem.sliceTo(sys.realpath(main_path.ptr, &full) orelse die("realpath", .{}), 0);
    const wakes = if (repl.Source.open(rp)) |src| blk: {
        defer src.close();
        break :blk src.st.wakes;
    } else 0;
    stats.print("producer", producer.threadCpuUs(), wakes);
    return rc;
}

// -- Workload -----------------------------------------------------------------

fn workload(main_path: [:0]const u8, seed: u64, ops: u32, no_close: bool) !u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    var db = try Database.open(main_path);
    var next_store: u32 = 1;
    var live: std.ArrayList(u32) = .empty;
    defer live.deinit(std.heap.c_allocator);
    // The stores create made: s1.. while they exist.
    while (true) : (next_store += 1) {
        var nb: [16]u8 = undefined;
        _ = db.storeView(.vector, storeName(&nb, next_store)) catch break;
        try live.append(std.heap.c_allocator, next_store);
    }
    var counts: [12]u64 = @splat(0);
    var blob: [6000]u8 = undefined;
    // Keys continue after earlier phases (a reused key is a constraint
    // error, not a commit).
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
            // Solo commit on main.
            0 => blk: {
                var stmt = db.sqlite_db.prepare("insert into w values (?1, ?2)") catch |e| break :blk e;
                defer stmt.deinit();
                stmt.bindInt64(1, key) catch |e| break :blk e;
                stmt.bindBlob(2, blob[0..len]) catch |e| break :blk e;
                _ = stmt.step() catch |e| break :blk e;
            },
            // Multi-member commit: main and one store.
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
            // Bind a new store (at most 4 live).
            2 => blk: {
                if (live.items.len >= 4) break :blk;
                // Reuse a freed number's file name? No: a new file each time,
                // so a reused slot gets another member identity.
                while (true) : (next_store += 1) {
                    var pb: [4096]u8 = undefined;
                    if (fileId(storePath(&pb, main_path, next_store).ptr) == null) break;
                }
                bindNew(&db, main_path, next_store) catch |e| break :blk e;
                live.append(std.heap.c_allocator, next_store) catch {};
                next_store += 1;
            },
            // Unbind a store.
            3 => blk: {
                if (live.items.len == 0) break :blk;
                const idx = rnd.uintLessThan(usize, live.items.len);
                var nb: [16]u8 = undefined;
                db.unbindNamedStore(.vector, storeName(&nb, live.items[idx])) catch |e| break :blk e;
                _ = live.swapRemove(idx);
            },
            // Delete a range (frees pages, shrinks under auto-vacuum).
            4 => db.exec("delete from w where k % 3 = 0 and k > (select max(k) - 300 from w)"),
            // RESTART or TRUNCATE checkpoint (the gate).
            5 => blk: {
                _ = db.checkpoint(if (rnd.boolean()) .truncate else .restart) catch |e| break :blk e;
            },
            // VACUUM.
            6 => db.vacuum(),
            // Large update of main.
            7 => db.exec("update w set v = zeroblob(length(v)) where k % 7 = 0"),
            // Close and reopen (the last close when no producer is open).
            8 => blk: {
                if (no_close) break :blk;
                db.deinit();
                db = Database.open(main_path) catch |e| die("reopen: {s}", .{@errorName(e)});
            },
            9 => if (db.checkpoint(.passive)) |_| {} else |e| e,
            else => unreachable,
        };
        if (res) |_| counts[op] += 1 else |err| {
            counts[10] += 1;
            std.debug.print("workload op {d}: {s}\n", .{ op, @errorName(err) });
        }
        if (i % 200 == 0) std.debug.print("workload {d}/{d}\n", .{ i, ops });
    }
    db.deinit();
    std.debug.print("workload done: solo={d} multi={d} bind={d} unbind={d} delete={d} ckpt={d} vacuum={d} update={d} reopen={d} passive={d} errors={d}\n", .{
        counts[0], counts[1], counts[2], counts[3], counts[4], counts[5], counts[6], counts[7], counts[8], counts[9], counts[10],
    });
    return 0;
}

// -- E5 steps -------------------------------------------------------------------
//
// Each action is one process, so the producer, the checkpointer and a crash
// are separate:
//   write <n> [multi]     n commits on main (or main + store s1)
//   ckpt <restart|truncate>  public checkpoint of the whole set
//   sql <schema>          sqlite3_wal_checkpoint_v2(TRUNCATE) on the raw
//                         handle, as an extension would call it
//   pragma <schema>       pragma <schema>.wal_checkpoint(truncate)
//   unbind <n>            unbindNamedStore s<n> (finishUnbind)
//   close <n>             n solo commits, then the last close
// Every action prints its outcome and elapsed milliseconds.
fn nowMs() i64 {
    var ts: sys.struct_timespec = undefined;
    _ = sys.clock_gettime(sys.CLOCK_MONOTONIC, &ts);
    return @as(i64, @intCast(ts.tv_sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.tv_nsec)), 1_000_000);
}

fn e5(main_path: [:0]const u8, a: []const [:0]const u8) !u8 {
    const action = a[0];
    var db = try Database.open(main_path);
    var closed = false;
    defer if (!closed) db.deinit();
    const t0 = nowMs();
    if (std.mem.eql(u8, action, "write") or std.mem.eql(u8, action, "close")) {
        const n = try std.fmt.parseInt(u32, a[1], 10);
        const multi = a.len > 2 and std.mem.eql(u8, a[2], "multi");
        var key: i64 = blk: {
            var st = try db.sqlite_db.prepare("select coalesce(max(k), 0) from w");
            defer st.deinit();
            _ = try st.step();
            break :blk st.columnInt64(0);
        };
        var done: u32 = 0;
        var first_err: ?anyerror = null;
        var blob: [3000]u8 = @splat(7);
        while (done < n) : (done += 1) {
            key += 1;
            blob[0] = @truncate(@as(u64, @bitCast(key)));
            const r: anyerror!void = blk: {
                if (multi) db.begin() catch |e| break :blk e;
                var stmt = db.sqlite_db.prepare("insert into w values (?1, ?2)") catch |e| break :blk e;
                defer stmt.deinit();
                stmt.bindInt64(1, key) catch |e| break :blk e;
                stmt.bindBlob(2, &blob) catch |e| break :blk e;
                _ = stmt.step() catch |e| break :blk e;
                if (multi) {
                    const view = db.storeView(.vector, "s1") catch |e| break :blk e;
                    const vv = view.vectors() catch |e| break :blk e;
                    var idb: [32]u8 = undefined;
                    var vals: [8]f32 = @splat(@floatFromInt(@mod(key, 97)));
                    _ = &vals;
                    vv.putVector("c", std.fmt.bufPrint(&idb, "v{d}", .{key}) catch unreachable, .{ .f32 = &vals }) catch |e| break :blk e;
                    db.commit() catch |e| break :blk e;
                }
            };
            r catch |e| {
                if (multi) db.rollback() catch {};
                first_err = e;
                break;
            };
        }
        if (std.mem.eql(u8, action, "close")) {
            db.deinit();
            closed = true;
        }
        std.debug.print("e5 {s}: committed={d} err={s} ms={d}\n", .{ action, done, if (first_err) |e| @errorName(e) else "none", nowMs() - t0 });
        return 0;
    }
    if (std.mem.eql(u8, action, "ckpt")) {
        const mode: zova.CheckpointMode = if (std.mem.eql(u8, a[1], "restart")) .restart else .truncate;
        const r = db.checkpoint(mode) catch |e| {
            std.debug.print("e5 ckpt: err={s} ms={d}\n", .{ @errorName(e), nowMs() - t0 });
            return 0;
        };
        var busy: u32 = 0;
        var frames: u64 = 0;
        for (r.members()) |m| {
            if (m.busy) busy += 1;
            frames += m.wal_frames;
        }
        std.debug.print("e5 ckpt: members={d} busy={d} wal_frames={d} ms={d}\n", .{ r.count, busy, frames, nowMs() - t0 });
        return 0;
    }
    // sql/pragma take a member index: its attached schema name.
    const schema: [:0]const u8 = if (a.len > 1) (if (std.fmt.parseInt(usize, a[1], 10)) |m| std.mem.span(db.cwal_conn.?.schemas[m].ptr) else |_| a[1]) else "main";
    if (std.mem.eql(u8, action, "sql")) {
        const c = zova.sqlite.c;
        var log: c_int = -1;
        var ck: c_int = -1;
        const rc = c.sqlite3_wal_checkpoint_v2(db.sqlite_db.handle, schema.ptr, c.SQLITE_CHECKPOINT_TRUNCATE, &log, &ck);
        std.debug.print("e5 sql: schema={s} rc={d} log={d} ckpt={d} ms={d}\n", .{ schema, rc, log, ck, nowMs() - t0 });
        return 0;
    }
    if (std.mem.eql(u8, action, "pragma")) {
        var q: [128]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&q, "pragma \"{s}\".wal_checkpoint(truncate)", .{schema}, 0) catch unreachable;
        var st = db.sqlite_db.prepare(sql) catch |e| {
            std.debug.print("e5 pragma: err={s}\n", .{@errorName(e)});
            return 0;
        };
        defer st.deinit();
        _ = st.step() catch |e| {
            std.debug.print("e5 pragma: err={s} ms={d}\n", .{ @errorName(e), nowMs() - t0 });
            return 0;
        };
        std.debug.print("e5 pragma: busy={d} log={d} ckpt={d} ms={d}\n", .{ st.columnInt64(0), st.columnInt64(1), st.columnInt64(2), nowMs() - t0 });
        return 0;
    }
    if (std.mem.eql(u8, action, "unbind")) {
        var nb: [16]u8 = undefined;
        db.unbindNamedStore(.vector, storeName(&nb, try std.fmt.parseInt(u32, a[1], 10))) catch |e| {
            std.debug.print("e5 unbind: err={s} ms={d}\n", .{ @errorName(e), nowMs() - t0 });
            return 0;
        };
        std.debug.print("e5 unbind: ok ms={d}\n", .{nowMs() - t0});
        return 0;
    }
    die("e5 action?", .{});
}
