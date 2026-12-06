//! The replication prototype's producer loop, shared by `zova-repl produce`
//! (its own process) and, for follow-up C, a thread inside the benchmark's
//! writer process. Not production code.
//!
//! Modes:
//!   poll  sleep `interval_us` after each cut (E6 variant 4)
//!   wake  sleep on the commit wake-up (`Source.waitCommit`), then keep at
//!         least `min_interval_us` between cut starts, so the commits that
//!         arrive meanwhile coalesce into one envelope (variants 5 and 6)
const std = @import("std");
const zova = @import("zova");
const repl = @import("zova_repl");
const sys = @import("cwal_sys");

const Database = zova.Database;

pub const Options = struct {
    interval_us: u32 = 1000,
    max_cuts: u64 = 0,
    hash: bool = false,
    wake: bool = false,
    min_interval_us: u32 = 0,
    stop: ?*const std.atomic.Value(bool) = null,
};

pub const Stats = struct {
    cuts: u64 = 0,
    skipped: u64 = 0,
    /// Envelope latency of each cut's oldest commit (us): commit to cut
    /// durable in cuts.log.
    lat: std.ArrayList(u64) = .empty,
    /// Wake-ups that found no new commit (timeouts and spurious).
    idle: u64 = 0,

    pub fn deinit(s: *Stats) void {
        s.lat.deinit(std.heap.c_allocator);
    }

    pub fn print(s: *Stats, who: []const u8, cpu_us: u64, wakes: u64) void {
        std.mem.sort(u64, s.lat.items, {}, std.sort.asc(u64));
        const n = s.lat.items.len;
        const p = struct {
            fn at(v: []const u64, q: usize) u64 {
                if (v.len == 0) return 0;
                return v[@min(v.len - 1, v.len * q / 100)];
            }
        };
        std.debug.print("{s}: cuts={d} skipped={d} idle={d} writer_wakes={d} lat_p50_us={d} lat_p99_us={d} lat_max_us={d} cpu_us={d}\n", .{
            who, s.cuts, s.skipped, s.idle, wakes, p.at(s.lat.items, 50), p.at(s.lat.items, 99), if (n == 0) 0 else s.lat.items[n - 1], cpu_us,
        });
    }
};

fn die(comptime fmt: []const u8, a: anytype) noreturn {
    std.debug.print(fmt ++ "\n", a);
    std.process.exit(2);
}

pub fn fileId(path: [*:0]const u8) ?[2]u64 {
    var st: sys.struct_stat = undefined;
    if (sys.stat(path, &st) != 0) return null;
    return .{ @intCast(st.st_dev), @intCast(st.st_ino) };
}

fn writeAll(fd: c_int, bytes: []const u8) void {
    if (sys.write(fd, bytes.ptr, bytes.len) != bytes.len) die("write failed", .{});
}

const Sha = std.crypto.hash.sha2.Sha256;

/// Hash (and optionally dump) member m's pages at the open snapshot, read
/// through sqlite_dbpage. Returns the page count.
fn snapshotPages(db: *Database, schema: []const u8, hash: ?*Sha, dump_fd: c_int) !u32 {
    var q: [256]u8 = undefined;
    const sql = std.fmt.bufPrintSentinel(&q, "select pgno, data from sqlite_dbpage('{s}') order by pgno", .{schema}, 0) catch unreachable;
    var stmt = try db.sqlite_db.prepare(sql);
    defer stmt.deinit();
    var n: u32 = 0;
    while (try stmt.step() == .row) {
        const data = stmt.columnBlob(1);
        if (hash) |h| h.update(data);
        if (dump_fd >= 0) writeAll(dump_fd, data);
        n += 1;
    }
    return n;
}

fn stopped(o: Options) bool {
    return if (o.stop) |s| s.load(.acquire) else false;
}

/// Returns 0 when stopped or `max_cuts` reached, 3 when the history broke.
pub fn run(main_path: [:0]const u8, o: Options, stats: *Stats) !u8 {
    var full: [4096]u8 = undefined;
    const rp = std.mem.sliceTo(sys.realpath(main_path.ptr, &full) orelse die("realpath", .{}), 0);
    var db = try Database.openWithOptions(main_path, .{ .read_only = true });
    defer db.deinit();
    const conn = db.cwal_conn orelse die("not a CWAL set", .{});
    const src = conn.repl orelse die("replication not enabled (no {s}-repl)", .{rp});
    var cuts_path: [4200]u8 = undefined;
    const cp = std.fmt.bufPrintSentinel(&cuts_path, "{s}-repl/cuts.log", .{rp}, 0) catch unreachable;
    const cuts_fd = sys.open(cp.ptr, sys.O_RDWR | sys.O_CREAT | sys.O_APPEND | sys.O_CLOEXEC, @as(c_uint, 0o644));
    if (cuts_fd < 0) die("cuts.log", .{});
    defer _ = sys.close(cuts_fd);
    // k continues across producer restarts: count the lines already there.
    var k: u64 = 0;
    {
        var b: [65536]u8 = undefined;
        _ = sys.lseek(cuts_fd, 0, sys.SEEK_SET);
        while (true) {
            const r = sys.read(cuts_fd, &b, b.len);
            if (r <= 0) break;
            k += std.mem.count(u8, b[0..@intCast(r)], "\n");
        }
    }
    const retry_us: u32 = if (o.wake) @max(o.min_interval_us, 1000) else o.interval_us;
    var last_start: u64 = 0;
    while (o.max_cuts == 0 or stats.cuts < o.max_cuts) {
        if (stopped(o)) break;
        if (src.isInvalid()) {
            std.debug.print("producer: history invalidated (reason {d}); stopping\n", .{src.st.reason});
            return 3;
        }
        // Wake mode: the sequence number before this cut, so a commit that
        // lands during the cut wakes the next one.
        const seq = src.commitSeq();
        last_start = repl.monoUs();
        const first = src.takeFirstUncut();
        // Refresh the membership, then mark streams to bootstrap before the
        // cut so the gate refuses their restarts meanwhile.
        db.begin() catch |err| {
            std.debug.print("producer: begin {s}\n", .{@errorName(err)});
            _ = sys.usleep(retry_us);
            continue;
        };
        db.rollback() catch {};
        for (0..repl.max_slots) |m| {
            const sl = src.slot(m);
            if (!conn.has(m)) {
                if (sl.active != 0 and src.lockSlot(m, true)) {
                    src.endStream(m) catch {};
                    src.unlockSlot(m);
                }
                continue;
            }
            const id = fileId(conn.paths[m].ptr) orelse continue;
            if (sl.active == 1 and sl.dev == id[0] and sl.ino == id[1]) continue;
            if (sl.active == 2) continue;
            if (src.lockSlot(m, true)) {
                src.beginStream(m, id[0], id[1]) catch {};
                src.unlockSlot(m);
            }
        }
        conn.repl_full_cut = true;
        db.begin() catch |err| {
            conn.repl_full_cut = false;
            std.debug.print("producer: cut begin {s}\n", .{@errorName(err)});
            _ = sys.usleep(retry_us);
            continue;
        };
        conn.repl_full_cut = false;
        var line: [16384]u8 = undefined;
        var w: usize = 0;
        w += (std.fmt.bufPrint(line[w..], "{d} {d}", .{ k + 1, conn.cut_generation }) catch unreachable).len;
        var ok = true;
        for (0..repl.max_slots) |m| {
            if (!conn.has(m)) continue;
            const h = @TypeOf(conn.*).headerFields(&conn.cut[m]);
            const sl = src.slot(m);
            var pos: u64 = 0;
            var digest: [32]u8 = @splat(0);
            var hasher = Sha.init(.{});
            if (sl.active == 2) {
                const id = fileId(conn.paths[m].ptr) orelse {
                    ok = false;
                    break;
                };
                const stream = sl.stream + 1;
                var bp: [4200]u8 = undefined;
                const boot = std.fmt.bufPrintSentinel(&bp, "{s}-repl/boot{d}.{d}", .{ rp, m, stream }, 0) catch unreachable;
                const fd = sys.open(boot.ptr, sys.O_RDWR | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, @as(c_uint, 0o644));
                if (fd < 0) die("boot", .{});
                _ = try snapshotPages(&db, conn.schemas[m], &hasher, fd);
                _ = sys.fsync(fd);
                _ = sys.close(fd);
                if (!src.lockSlot(m, true)) die("lock", .{});
                try src.startStream(m, stream, h.salts, h.mx, id[0], id[1]);
                src.unlockSlot(m);
                pos = h.mx;
            } else if (sl.active == 1 and src.streamOf(m, conn.paths[m].ptr)) {
                var wb: [4200]u8 = undefined;
                const wal = std.fmt.bufPrintSentinel(&wb, "{s}-wal", .{conn.paths[m]}, 0) catch unreachable;
                if (!src.lockSlot(m, true)) die("lock", .{});
                src.copyTo(m, wal.ptr, h.salts, h.mx, h.page_size) catch |err| {
                    src.unlockSlot(m);
                    std.debug.print("producer: copy slot {d}: {s}\n", .{ m, @errorName(err) });
                    db.rollback() catch {};
                    return 3;
                };
                pos = src.positionOf(m, h.salts, h.mx) orelse {
                    src.unlockSlot(m);
                    std.debug.print("producer: slot {d}: cut position unknown\n", .{m});
                    db.rollback() catch {};
                    return 3;
                };
                src.unlockSlot(m);
                if (o.hash) _ = try snapshotPages(&db, conn.schemas[m], &hasher, -1);
            } else {
                // Joined after the membership scan: bootstrap next round.
                ok = false;
                break;
            }
            hasher.final(&digest);
            w += (std.fmt.bufPrint(line[w..], " {d}:{d}:{d}:{x}:{d}:{x}", .{ m, src.slot(m).stream, pos, h.salts, h.mx, digest }) catch unreachable).len;
        }
        db.rollback() catch {};
        if (!ok) {
            stats.skipped += 1;
            continue;
        }
        line[w] = '\n';
        writeAll(cuts_fd, line[0 .. w + 1]);
        _ = sys.fsync(cuts_fd);
        if (first != 0) stats.lat.append(std.heap.c_allocator, repl.monoUs() -| first) catch {};
        k += 1;
        stats.cuts += 1;
        if (o.wake) {
            // Sleep until a commit after `seq`; the timeout only bounds
            // how late a stop request is seen.
            while (!stopped(o) and src.commitSeq() == seq) {
                src.waitCommit(seq, 100_000);
                if (src.commitSeq() == seq) stats.idle += 1;
            }
            // Coalescing: at least min_interval_us between cut starts.
            const since = repl.monoUs() - last_start;
            if (since < o.min_interval_us) _ = sys.usleep(@intCast(o.min_interval_us - since));
        } else if (o.interval_us != 0) _ = sys.usleep(o.interval_us);
    }
    return 0;
}

/// Thread CPU time in microseconds (RUSAGE_THREAD).
pub fn threadCpuUs() u64 {
    var ru: std.os.linux.rusage = undefined;
    _ = std.os.linux.getrusage(std.os.linux.rusage.THREAD, &ru);
    return @as(u64, @intCast(ru.utime.sec)) * 1_000_000 + @as(u64, @intCast(ru.utime.usec)) + @as(u64, @intCast(ru.stime.sec)) * 1_000_000 + @as(u64, @intCast(ru.stime.usec));
}
