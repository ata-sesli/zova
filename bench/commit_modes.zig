//! Issue #303: commit cost of CWAL against plain WAL through `zova.Database`.
//!
//! Port to I' (fb2f072) for the 2026-12-17 campaign (R5): I' binds at most
//! one store per kind (`bindVectorStore`, `bindObjectStore`,
//! `bindGraphStore`) and has no named stores or store views, so a set has
//! at most 3 stores (4 members) and store writes go through the
//! `Database` methods, which route to the bound store. `setCommitProtocol`
//! in I' needs every member in WAL mode first, so both protocols switch
//! every member to WAL, and CWAL then switches the protocol. The long
//! reader reads every member (`long_reader=1`) or only main
//! (`long_reader=main`, the reader of the #303 baseline).
//!
//! One invocation measures one point and prints one `key=value` line, so each
//! point gets its own process (clean RSS, CPU time and fsync count).
//! `scripts/bench-commit-modes.sh` runs the matrix and the summary.
//!
//! Usage:
//!   <binary> point <empty dir> protocol=cwal|plain stores=N shape=S
//!            [readers=N] [long_reader=0|1|main] [read_rate=N] [seconds=N]
//!            [max_commits=N] [batch=N]
//!   <binary> prepare <empty dir> protocol=cwal|plain stores=N
//!   <binary> crash <empty dir> protocol=cwal|plain stores=N
//!   <binary> recover <dir left by crash>
//!
//! The program runs inside <dir> and binds stores by relative path, so a
//! copied set is independent. `point` and `crash` use the set already in <dir> when there is one
//! (made by `prepare`, which seeds every key once), else they prepare it.
//!
//! Shapes: `single-main` (one autocommit KV write on main), `single-store`
//! (one autocommit write on store s0 only), `cross-T` (one transaction that
//! writes main and T-1 stores; `cross-all` writes every member) and
//! `batch-T` (one transaction of `batch` writes spread over T members).
//!
//! A set is main plus N stores. Store i is a vector, object or graph store
//! (i mod 3) named `s<i>`. A main write is `kvPut`; a store write is
//! `putVector`, `putObject` or `putGraphNode`. Keys and ids rotate over
//! 10,000 values, so the files stop growing except for objects.
//!
//! The writer runs closed-loop: `warmup` unmeasured commits (at most one
//! second of them), then commits
//! until `seconds` pass or `max_commits` are done. Each commit is timed from
//! its first call to its return; `commits_per_s` is commits over the sum of
//! those times, so WAL sampling between commits is excluded. Member WAL sizes
//! are sampled every 16 commits. Readers use read-only handles, each paced at
//! `read_rate` reads/s against its start time; one read is a transaction
//! that reads main and, when the set has stores, store s0. `read_waits`
//! counts reads retried after `Busy`. A long reader holds one read
//! transaction, which has read every member, open for the whole point.
//!
//! fsyncs are counted only when `bench/commit_modes_syncs.c` is preloaded
//! (`LD_PRELOAD`, Linux); otherwise `syncs_per_commit=-`.

const std = @import("std");
const builtin = @import("builtin");
const zova = @import("zova");

const allocator = std.heap.c_allocator;
const key_space = 10_000;
const max_stores = 3;
const max_samples = 1 << 20;
const vector_dimensions = 8;
const object_size = 256;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn now() std.Io.Timestamp {
    return std.Io.Clock.awake.now(io());
}

fn elapsedNs(start: std.Io.Timestamp) u64 {
    return @intCast(@max(0, start.durationTo(now()).toNanoseconds()));
}

const Protocol = enum { cwal, plain };

/// `every`: the long reader reads every member (the #303 fix). `main`: it
/// reads only main, as in the #303 baseline.
const LongReader = enum { none, every, main };

const ShapeKind = enum { single_main, single_store, cross, batch };

const Shape = struct {
    kind: ShapeKind,
    /// Members written per commit (main first, then s0, s1, ...).
    touched: u32,
};

const Config = struct {
    protocol: Protocol = .cwal,
    stores: u32 = 0,
    shape: Shape = .{ .kind = .single_main, .touched = 1 },
    shape_text: []const u8 = "single-main",
    readers: u32 = 0,
    long_reader: LongReader = .none,
    read_rate: u32 = 200,
    seconds: u32 = 3,
    max_commits: u32 = 3000,
    warmup: u32 = 20,
    batch: u32 = 1000,
};

fn members(config: Config) u32 {
    return config.stores + 1;
}

const StoreKind = enum { vector, object, graph };

fn storeKind(index: u32) StoreKind {
    return switch (index % 3) {
        0 => .vector,
        1 => .object,
        else => .graph,
    };
}

fn parseShape(text: []const u8, member_count: u32) !Shape {
    if (std.mem.eql(u8, text, "single-main")) return .{ .kind = .single_main, .touched = 1 };
    if (std.mem.eql(u8, text, "single-store")) {
        if (member_count < 2) return error.InvalidArgument;
        return .{ .kind = .single_store, .touched = 1 };
    }
    inline for (.{ .{ "cross-", ShapeKind.cross }, .{ "batch-", ShapeKind.batch } }) |entry| {
        if (std.mem.startsWith(u8, text, entry[0])) {
            const rest = text[entry[0].len..];
            const touched = if (std.mem.eql(u8, rest, "all")) member_count else try std.fmt.parseInt(u32, rest, 10);
            if (touched == 0 or touched > member_count) return error.InvalidArgument;
            if (entry[1] == .cross and touched < 2) return error.InvalidArgument;
            return .{ .kind = entry[1], .touched = touched };
        }
    }
    return error.InvalidArgument;
}

fn parseConfig(args: []const [:0]const u8) !Config {
    var config: Config = .{};
    var shape_text: []const u8 = "single-main";
    for (args) |arg| {
        const eq = std.mem.indexOfScalar(u8, arg, '=') orelse return error.InvalidArgument;
        const name = arg[0..eq];
        const value = arg[eq + 1 ..];
        if (std.mem.eql(u8, name, "protocol")) {
            config.protocol = std.meta.stringToEnum(Protocol, value) orelse return error.InvalidArgument;
        } else if (std.mem.eql(u8, name, "shape")) {
            shape_text = value;
        } else if (std.mem.eql(u8, name, "long_reader")) {
            config.long_reader = if (std.mem.eql(u8, value, "main")) .main else if ((try std.fmt.parseInt(u32, value, 10)) != 0) .every else .none;
        } else {
            const number = try std.fmt.parseInt(u32, value, 10);
            if (std.mem.eql(u8, name, "stores")) config.stores = number //
            else if (std.mem.eql(u8, name, "readers")) config.readers = number //
            else if (std.mem.eql(u8, name, "read_rate")) config.read_rate = number //
            else if (std.mem.eql(u8, name, "seconds")) config.seconds = number //
            else if (std.mem.eql(u8, name, "max_commits")) config.max_commits = number //
            else if (std.mem.eql(u8, name, "warmup")) config.warmup = number //
            else if (std.mem.eql(u8, name, "batch")) config.batch = number //
            else return error.InvalidArgument;
        }
    }
    if (config.stores > max_stores or config.readers > 64 or config.read_rate == 0 or config.max_commits == 0 or config.batch == 0) return error.InvalidArgument;
    config.shape = try parseShape(shape_text, members(config));
    config.shape_text = shape_text;
    return config;
}

const Paths = struct {
    dir: []const u8,

    fn main(self: Paths, buffer: []u8) [:0]const u8 {
        return std.fmt.bufPrintSentinel(buffer, "{s}/main.zova", .{self.dir}, 0) catch unreachable;
    }

    fn store(self: Paths, buffer: []u8, index: u32) [:0]const u8 {
        return std.fmt.bufPrintSentinel(buffer, "{s}/s{d}.zova", .{ self.dir, index }, 0) catch unreachable;
    }

    fn wal(self: Paths, buffer: []u8, member: u32) []const u8 {
        return if (member == 0)
            std.fmt.bufPrint(buffer, "{s}/main.zova-wal", .{self.dir}) catch unreachable
        else
            std.fmt.bufPrint(buffer, "{s}/s{d}.zova-wal", .{ self.dir, member - 1 }) catch unreachable;
    }
};

fn schemaName(index: u32) []const u8 {
    return switch (storeKind(index)) {
        .vector => "vector_store",
        .object => "object_store",
        .graph => "graph_store",
    };
}

fn createSet(paths: Paths, protocol: Protocol, stores: u32) !void {
    var path_buffer: [4096]u8 = undefined;
    var db = try zova.Database.create(paths.main(&path_buffer));
    defer db.deinit();
    for (0..stores) |i| {
        const index: u32 = @intCast(i);
        var store_buffer: [4096]u8 = undefined;
        const path = paths.store(&store_buffer, index);
        switch (storeKind(index)) {
            .object => {
                try zova.createObjectStore(path);
                try db.bindObjectStore(path);
            },
            .vector => {
                try zova.createVectorStore(path);
                try db.bindVectorStore(path);
                try db.createVectorCollection("c", .{ .dimensions = vector_dimensions, .metric = .l2 });
            },
            .graph => {
                try zova.createGraphStore(path);
                try db.bindGraphStore(path);
                try db.createGraph("g");
            },
        }
    }
    // A fresh database is not in WAL mode. Both protocols switch every
    // member to WAL, as the multi-handle stress tests do; I' refuses to
    // switch to CWAL unless every member is in WAL mode.
    try db.exec("pragma main.journal_mode=wal");
    for (0..stores) |i| {
        var sql_buffer: [128]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&sql_buffer, "pragma {s}.journal_mode=wal", .{schemaName(@intCast(i))}, 0) catch unreachable;
        try db.exec(sql);
    }
    if (protocol == .cwal) try db.setCommitProtocol(.cwal);
}

const Writer = struct {
    db: *zova.Database,
    n: u64 = 0,

    fn init(db: *zova.Database, stores: u32) !Writer {
        _ = stores;
        return .{ .db = db };
    }

    /// One write on `member` (0 is main, i + 1 is store s<i>).
    fn write(self: *Writer, member: u32) !void {
        const n = self.n;
        self.n += 1;
        var id_buffer: [32]u8 = undefined;
        const id = std.fmt.bufPrint(&id_buffer, "k{d}", .{n % key_space}) catch unreachable;
        if (member == 0) {
            var value_buffer: [64]u8 = undefined;
            @memset(&value_buffer, 'v');
            _ = std.fmt.bufPrint(&value_buffer, "{d}", .{n}) catch unreachable;
            return self.db.kvPut("ns", id, &value_buffer);
        }
        const index = member - 1;
        switch (storeKind(index)) {
            .vector => {
                var values: [vector_dimensions]f32 = undefined;
                for (&values, 0..) |*value, i| value.* = @floatFromInt((n + i) % 1000);
                try self.db.putVector("c", id, .{ .f32 = &values });
            },
            .object => {
                var bytes: [object_size]u8 = undefined;
                var prng = std.Random.DefaultPrng.init(n *% 0x9e3779b97f4a7c15 +% member);
                prng.random().bytes(&bytes);
                _ = try self.db.putObject(&bytes);
            },
            .graph => try self.db.putGraphNode(.{ .graph_name = "g", .node_id = id, .kind = "n" }),
        }
    }

    fn commitOne(self: *Writer, shape: Shape, batch: u32) !void {
        switch (shape.kind) {
            .single_main => try self.write(0),
            .single_store => try self.write(1),
            .cross => {
                try self.db.begin();
                errdefer self.db.rollback() catch {};
                for (0..shape.touched) |member| try self.write(@intCast(member));
                try self.db.commit();
            },
            .batch => {
                try self.db.begin();
                errdefer self.db.rollback() catch {};
                for (0..batch) |i| try self.write(@intCast(i % shape.touched));
                try self.db.commit();
            },
        }
    }
};

fn exists(path: []const u8) bool {
    std.Io.Dir.cwd().access(io(), path, .{}) catch return false;
    return true;
}

/// Create the set and seed every key once, so reads find rows and later
/// writes replace them. The runner prepares one set per protocol and store
/// count and copies it for each point.
fn prepareSet(paths: Paths, protocol: Protocol, stores: u32) !void {
    try createSet(paths, protocol, stores);
    var main_buffer: [4096]u8 = undefined;
    var db = try zova.Database.open(paths.main(&main_buffer));
    defer db.deinit();
    var writer = try Writer.init(&db, stores);
    try db.begin();
    errdefer db.rollback() catch {};
    for (0..key_space) |i| {
        writer.n = i;
        try writer.write(0);
        if (stores > 0) {
            writer.n = i;
            try writer.write(1);
        }
    }
    try db.commit();
    _ = try db.checkpoint(.truncate);
}

fn walBytes(paths: Paths, member_count: u32) u64 {
    var total: u64 = 0;
    var buffer: [4096]u8 = undefined;
    for (0..member_count) |member| {
        const stat = std.Io.Dir.cwd().statFile(io(), paths.wal(&buffer, @intCast(member)), .{}) catch continue;
        total += stat.size;
    }
    return total;
}

fn syncCounter() ?*const std.atomic.Value(u64) {
    const default_handle: ?*anyopaque = switch (builtin.os.tag) {
        .macos, .ios => @ptrFromInt(@as(usize, @bitCast(@as(isize, -2)))),
        else => null,
    };
    const symbol = std.c.dlsym(default_handle, "zova_bench_syncs") orelse return null;
    return @ptrCast(@alignCast(symbol));
}

fn lessThan(_: void, a: u64, b: u64) bool {
    return a < b;
}

fn percentile(sorted: []const u64, numerator: usize) u64 {
    if (sorted.len == 0) return 0;
    return sorted[@min(sorted.len - 1, sorted.len * numerator / 100)];
}

const Readers = struct {
    main_path: [:0]const u8,
    has_store: bool,
    rate: u32,
    stop: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    started: std.atomic.Value(u32) = .init(0),
    waits: std.atomic.Value(u64) = .init(0),
    mutex: std.Io.Mutex = .init,
    latencies: std.ArrayList(u64) = .empty,

    fn openReader(self: *Readers) !zova.Database {
        return zova.Database.openWithOptions(self.main_path, .{ .read_only = true, .busy_timeout_ms = 5000 });
    }

    fn readOnce(self: *Readers, db: *zova.Database, key: []const u8) !void {
        try db.begin();
        defer db.commit() catch {};
        const value = try db.kvGet(allocator, "ns", key);
        value.deinit(allocator);
        if (self.has_store) {
            var vector = db.getVector(allocator, "c", key) catch |err| switch (err) {
                error.VectorNotFound => return,
                else => return err,
            };
            vector.deinit(allocator);
        }
    }

    fn pacedMain(self: *Readers, index: u32) void {
        self.paced(index) catch |err| {
            std.debug.print("reader {d}: {s}\n", .{ index, @errorName(err) });
            self.failed.store(true, .release);
        };
    }

    fn paced(self: *Readers, index: u32) !void {
        var db = try self.openReader();
        defer db.deinit();
        _ = self.started.fetchAdd(1, .acq_rel);
        var local: std.ArrayList(u64) = .empty;
        defer local.deinit(allocator);
        var prng = std.Random.DefaultPrng.init(index);
        const interval: u64 = std.time.ns_per_s / self.rate;
        const start = now();
        var n: u64 = 0;
        var key_buffer: [32]u8 = undefined;
        while (!self.stop.load(.acquire)) : (n += 1) {
            const due = interval * n;
            const at = elapsedNs(start);
            if (due > at) io().sleep(.fromNanoseconds(@intCast(due - at)), .awake) catch {};
            if (self.stop.load(.acquire)) break;
            const key = std.fmt.bufPrint(&key_buffer, "k{d}", .{prng.random().uintLessThan(u64, key_space)}) catch unreachable;
            const read_start = now();
            while (true) {
                self.readOnce(&db, key) catch |err| switch (err) {
                    error.Busy => {
                        _ = self.waits.fetchAdd(1, .monotonic);
                        continue;
                    },
                    else => return err,
                };
                break;
            }
            try local.append(allocator, elapsedNs(read_start));
        }
        self.mutex.lockUncancelable(io());
        defer self.mutex.unlock(io());
        try self.latencies.appendSlice(allocator, local.items);
    }

    fn longMain(self: *Readers, which: LongReader) void {
        self.long(which) catch |err| {
            std.debug.print("long reader: {s}\n", .{@errorName(err)});
            self.failed.store(true, .release);
        };
    }

    fn long(self: *Readers, which: LongReader) !void {
        var db = try self.openReader();
        defer db.deinit();
        try db.begin();
        defer db.commit() catch {};
        if (which == .main) {
            // The #303 baseline's long reader: main only. A CWAL read pins
            // every member anyway; a plain WAL read holds back only main.
            var stmt = try db.sqlite_db.prepare("select count(*) from main.sqlite_schema");
            defer stmt.deinit();
            _ = try stmt.step();
        } else {
            // Read every member: a CWAL read pins them all, so in plain WAL
            // too the long reader holds back every member's checkpoint.
            var list = try db.sqlite_db.prepare("pragma database_list");
            defer list.deinit();
            while (try list.step() == .row) {
                var sql_buffer: [128]u8 = undefined;
                const sql = try std.fmt.bufPrintSentinel(&sql_buffer, "select count(*) from \"{s}\".sqlite_schema", .{list.columnText(1)}, 0);
                var stmt = try db.sqlite_db.prepare(sql);
                defer stmt.deinit();
                _ = try stmt.step();
            }
        }
        _ = self.started.fetchAdd(1, .acq_rel);
        while (!self.stop.load(.acquire)) io().sleep(.fromMilliseconds(5), .awake) catch {};
    }
};

fn openTimeNs(main_path: [:0]const u8) !u64 {
    var times: [5]u64 = undefined;
    for (&times) |*time| {
        const start = now();
        var db = try zova.Database.open(main_path);
        time.* = elapsedNs(start);
        db.deinit();
    }
    std.mem.sort(u64, &times, {}, lessThan);
    return times[2];
}

fn rusageLine() struct { maxrss_kb: i64, cpu_s: f64 } {
    const usage = std.posix.getrusage(std.c.rusage.SELF);
    const cpu = @as(f64, @floatFromInt(usage.utime.sec + usage.stime.sec)) +
        @as(f64, @floatFromInt(usage.utime.usec + usage.stime.usec)) / 1e6;
    // Linux reports KiB, macOS bytes.
    const rss: i64 = if (builtin.os.tag.isDarwin()) @divTrunc(usage.maxrss, 1024) else usage.maxrss;
    return .{ .maxrss_kb = rss, .cpu_s = cpu };
}

fn runPoint(dir: []const u8, config: Config) !void {
    const paths: Paths = .{ .dir = dir };
    var main_buffer: [4096]u8 = undefined;
    const main_path = paths.main(&main_buffer);
    const member_count = members(config);
    if (!exists(main_path)) try prepareSet(paths, config.protocol, config.stores);

    var db = try zova.Database.open(main_path);
    var writer = try Writer.init(&db, config.stores);
    writer.n = key_space;

    var readers: Readers = .{ .main_path = main_path, .has_store = config.stores > 0 and storeKind(0) == .vector, .rate = config.read_rate };
    defer readers.latencies.deinit(allocator);
    var threads: [65]std.Thread = undefined;
    var thread_count: usize = 0;
    for (0..config.readers) |i| {
        threads[thread_count] = try std.Thread.spawn(.{}, Readers.pacedMain, .{ &readers, @as(u32, @intCast(i)) });
        thread_count += 1;
    }
    if (config.long_reader != .none) {
        threads[thread_count] = try std.Thread.spawn(.{}, Readers.longMain, .{ &readers, config.long_reader });
        thread_count += 1;
    }
    while (readers.started.load(.acquire) < thread_count and !readers.failed.load(.acquire)) io().sleep(.fromMilliseconds(1), .awake) catch {};

    // Warm up for `warmup` commits or one second, whichever comes first.
    const warmup_start = now();
    for (0..config.warmup) |_| {
        if (elapsedNs(warmup_start) > std.time.ns_per_s) break;
        try writer.commitOne(config.shape, config.batch);
    }

    const counter = syncCounter();
    const syncs_before = if (counter) |c| c.load(.monotonic) else 0;
    const latencies = try allocator.alloc(u64, @min(config.max_commits, max_samples));
    defer allocator.free(latencies);
    var commits: usize = 0;
    var busy_ns: u64 = 0;
    var wal_peak: u64 = walBytes(paths, member_count);
    var wal_sum: u64 = 0;
    var wal_samples: u64 = 0;
    const deadline: u64 = @as(u64, config.seconds) * std.time.ns_per_s;
    const loop_start = now();
    while (commits < latencies.len and elapsedNs(loop_start) < deadline) {
        const start = now();
        try writer.commitOne(config.shape, config.batch);
        const ns = elapsedNs(start);
        latencies[commits] = ns;
        busy_ns += ns;
        commits += 1;
        if (commits % 16 == 0) {
            const size = walBytes(paths, member_count);
            wal_peak = @max(wal_peak, size);
            wal_sum += size;
            wal_samples += 1;
        }
    }
    const syncs_after = if (counter) |c| c.load(.monotonic) else 0;
    const wal_end = walBytes(paths, member_count);
    wal_peak = @max(wal_peak, wal_end);

    readers.stop.store(true, .release);
    for (threads[0..thread_count]) |thread| thread.join();
    if (readers.failed.load(.acquire)) return error.BenchmarkFailed;

    const checkpoint = try db.checkpoint(.passive);
    var ckpt_frames: u64 = 0;
    var ckpt_done: u64 = 0;
    for (checkpoint.members()) |member| {
        ckpt_frames += member.wal_frames;
        ckpt_done += member.checkpointed_frames;
    }
    db.deinit();
    const open_ns = try openTimeNs(main_path);

    const measured = latencies[0..commits];
    std.mem.sort(u64, measured, {}, lessThan);
    std.mem.sort(u64, readers.latencies.items, {}, lessThan);
    const reads = readers.latencies.items.len;
    const seconds_measured = @as(f64, @floatFromInt(elapsedNs(loop_start))) / 1e9;
    const usage = rusageLine();
    var syncs_text: [32]u8 = undefined;
    const syncs = if (counter != null and commits > 0)
        std.fmt.bufPrint(&syncs_text, "{d:.3}", .{@as(f64, @floatFromInt(syncs_after - syncs_before)) / @as(f64, @floatFromInt(commits))}) catch unreachable
    else
        "-";
    var out_buffer: [2048]u8 = undefined;
    const line = try std.fmt.bufPrint(&out_buffer, "protocol={s} stores={d} members={d} shape={s} batch={d} readers={d} long_reader={s} commits={d} commits_per_s={d:.1} commit_p50_us={d:.1} commit_p99_us={d:.1} syncs_per_commit={s} wal_peak_kb={d} wal_mean_kb={d} wal_end_kb={d} ckpt_frames={d} ckpt_done={d} reads={d} reads_per_s={d:.0} read_p50_us={d:.1} read_p99_us={d:.1} read_waits={d} open_us={d:.1} maxrss_kb={d} cpu_s={d:.2}\n", .{
        @tagName(config.protocol),                                                                          config.stores,
        member_count,                                                                                       config.shape_text,
        if (config.shape.kind == .batch) config.batch else 1,                                               config.readers,
        switch (config.long_reader) {
            .none => "0",
            .every => "1",
            .main => "main",
        },                                                                                                  commits,
        if (busy_ns == 0) 0 else @as(f64, @floatFromInt(commits)) * 1e9 / @as(f64, @floatFromInt(busy_ns)), @as(f64, @floatFromInt(percentile(measured, 50))) / 1e3,
        @as(f64, @floatFromInt(percentile(measured, 99))) / 1e3,                                            syncs,
        wal_peak / 1024,                                                                                    if (wal_samples == 0) wal_end / 1024 else wal_sum / wal_samples / 1024,
        wal_end / 1024,                                                                                     ckpt_frames,
        ckpt_done,                                                                                          reads,
        @as(f64, @floatFromInt(reads)) / seconds_measured,                                                  @as(f64, @floatFromInt(percentile(readers.latencies.items, 50))) / 1e3,
        @as(f64, @floatFromInt(percentile(readers.latencies.items, 99))) / 1e3,                             readers.waits.load(.monotonic),
        @as(f64, @floatFromInt(open_ns)) / 1e3,                                                             usage.maxrss_kb,
        usage.cpu_s,
    });
    try writeStdout(line);
}

fn writeStdout(bytes: []const u8) !void {
    var buffer: [256]u8 = undefined;
    var writer = std.Io.File.stdout().writer(io(), &buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

/// Create a set, then commit cross-file transactions until killed.
fn runCrash(dir: []const u8, config: Config) !void {
    const paths: Paths = .{ .dir = dir };
    var main_buffer: [4096]u8 = undefined;
    const main_path = paths.main(&main_buffer);
    if (!exists(main_path)) try prepareSet(paths, config.protocol, config.stores);
    var db = try zova.Database.open(main_path);
    defer db.deinit();
    var writer = try Writer.init(&db, config.stores);
    writer.n = key_space;
    const shape: Shape = if (config.stores == 0) .{ .kind = .single_main, .touched = 1 } else .{ .kind = .cross, .touched = members(config) };
    try writeStdout("ready\n");
    while (true) try writer.commitOne(shape, config.batch);
}

/// Time 21 writer opens and 21 read-only opens of an existing set, with the
/// fsyncs each writer open issues.
fn runOpen(dir: []const u8) !void {
    const paths: Paths = .{ .dir = dir };
    var main_buffer: [4096]u8 = undefined;
    const main_path = paths.main(&main_buffer);
    const syncs = syncCounter();
    var writer_ns: [21]u64 = undefined;
    var reader_ns: [21]u64 = undefined;
    var sync_total: u64 = 0;
    // ZOVA_OPEN=writer or reader runs only that half, for syscall counting.
    const only: []const u8 = if (std.c.getenv("ZOVA_OPEN")) |value| std.mem.span(value) else "";
    @memset(&writer_ns, 0);
    @memset(&reader_ns, 0);
    if (!std.mem.eql(u8, only, "reader")) for (&writer_ns) |*time| {
        const before = if (syncs) |counter| counter.load(.acquire) else 0;
        const start = now();
        var db = try zova.Database.open(main_path);
        time.* = elapsedNs(start);
        if (syncs) |counter| sync_total += counter.load(.acquire) - before;
        db.deinit();
    };
    if (!std.mem.eql(u8, only, "writer")) for (&reader_ns) |*time| {
        const start = now();
        var db = try zova.Database.openWithOptions(main_path, .{ .read_only = true });
        time.* = elapsedNs(start);
        db.deinit();
    };
    std.mem.sort(u64, &writer_ns, {}, lessThan);
    std.mem.sort(u64, &reader_ns, {}, lessThan);
    var out_buffer: [256]u8 = undefined;
    try writeStdout(try std.fmt.bufPrint(&out_buffer, "open_us={d:.1} syncs_per_open={d:.2} read_only_open_us={d:.1}\n", .{
        @as(f64, @floatFromInt(writer_ns[10])) / 1e3, @as(f64, @floatFromInt(sync_total)) / 21.0, @as(f64, @floatFromInt(reader_ns[10])) / 1e3,
    }));
}

/// Time the first open after `crash` was killed, which runs recovery.
fn runRecover(dir: []const u8) !void {
    const paths: Paths = .{ .dir = dir };
    var main_buffer: [4096]u8 = undefined;
    const main_path = paths.main(&main_buffer);
    var buffer: [4096]u8 = undefined;
    var member_count: u32 = 1;
    while (member_count <= max_stores) : (member_count += 1) {
        std.Io.Dir.cwd().access(io(), paths.store(&buffer, member_count - 1), .{}) catch break;
    }
    const wal_before = walBytes(paths, member_count);
    const start = now();
    var db = try zova.Database.open(main_path);
    const first_ns = elapsedNs(start);
    db.deinit();
    const open_ns = try openTimeNs(main_path);
    var out_buffer: [256]u8 = undefined;
    try writeStdout(try std.fmt.bufPrint(&out_buffer, "members={d} wal_before_kb={d} recover_open_us={d:.1} open_us={d:.1}\n", .{
        member_count, wal_before / 1024, @as(f64, @floatFromInt(first_ns)) / 1e3, @as(f64, @floatFromInt(open_ns)) / 1e3,
    }));
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) {
        std.debug.print("usage: {s} point|crash|recover <dir> [key=value ...]\n", .{args[0]});
        return 2;
    }
    const command = args[1];
    // Work inside the set's directory and bind stores by relative path, so a
    // copy of a prepared set is independent of the original.
    if (std.c.chdir(args[2]) != 0) {
        std.debug.print("cannot enter {s}\n", .{args[2]});
        return 2;
    }
    const dir = ".";
    if (std.mem.eql(u8, command, "recover")) {
        try runRecover(dir);
        return 0;
    }
    if (std.mem.eql(u8, command, "open")) {
        try runOpen(dir);
        return 0;
    }
    const config = parseConfig(args[3..]) catch |err| {
        std.debug.print("invalid arguments: {s}\n", .{@errorName(err)});
        return 2;
    };
    if (std.mem.eql(u8, command, "prepare")) {
        try prepareSet(.{ .dir = dir }, config.protocol, config.stores);
    } else if (std.mem.eql(u8, command, "point")) {
        try runPoint(dir, config);
    } else if (std.mem.eql(u8, command, "crash")) {
        try runCrash(dir, config);
    } else {
        std.debug.print("unknown command: {s}\n", .{command});
        return 2;
    }
    return 0;
}
