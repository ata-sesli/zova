//! Issue #303: commit cost of CWAL against plain WAL through `zova.Database`.
//!
//! One invocation measures one point and prints one `key=value` line, so each
//! point gets its own process (clean RSS, CPU time and fsync count).
//! `scripts/bench-commit-modes.sh` runs the matrix and the summary.
//!
//! Usage:
//!   <binary> point <empty dir> protocol=cwal|plain stores=N shape=S
//!            [readers=N] [long_reader=0|1] [read_rate=N] [seconds=N]
//!            [max_commits=N] [batch=N]
//!   <binary> point <empty dir> protocol=cwal|plain stores=N shape=single-main
//!            writers=N strategy=declared|occ|mixed [seconds=N]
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
//! With `writers=N` the point measures conflicting load instead (#316): N
//! threads, each with its own read-write handle, commit `single-main` writes
//! to main for `seconds`. A `declared` writer calls `kvPut` outside a
//! transaction, so Zova declares it on main and it waits for the other
//! writers (up to CWAL's 10 s busy timeout). An `occ` writer wraps the same
//! write in `begin`/`commit`; on `Conflict`, `Busy` or `BusySnapshot` it
//! rolls back, counts an abort and runs it again. `mixed` alternates the two
//! by thread. `wall_commits_per_s` is commits over wall time, the figure to
//! compare against `writers=1`; latencies span the first attempt to the
//! commit, retries included.
//!
//! fsyncs are counted only when `bench/commit_modes_syncs.c` is preloaded
//! (`LD_PRELOAD`, Linux); otherwise `syncs_per_commit=-`.

const std = @import("std");
const builtin = @import("builtin");
const zova = @import("zova");

const allocator = std.heap.c_allocator;
const key_space = 10_000;
const max_stores = 30;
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

const ShapeKind = enum { single_main, single_store, cross, batch };

const Strategy = enum { declared, occ, mixed };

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
    long_reader: bool = false,
    read_rate: u32 = 200,
    seconds: u32 = 3,
    max_commits: u32 = 3000,
    warmup: u32 = 20,
    batch: u32 = 1000,
    /// 0 runs the ordinary point; N >= 1 the conflicting-load point.
    writers: u32 = 0,
    strategy: Strategy = .declared,
};

fn members(config: Config) u32 {
    return config.stores + 1;
}

fn storeKind(index: u32) zova.StoreKind {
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
        } else if (std.mem.eql(u8, name, "strategy")) {
            config.strategy = std.meta.stringToEnum(Strategy, value) orelse return error.InvalidArgument;
        } else if (std.mem.eql(u8, name, "long_reader")) {
            config.long_reader = (try std.fmt.parseInt(u32, value, 10)) != 0;
        } else {
            const number = try std.fmt.parseInt(u32, value, 10);
            if (std.mem.eql(u8, name, "stores")) config.stores = number //
            else if (std.mem.eql(u8, name, "readers")) config.readers = number //
            else if (std.mem.eql(u8, name, "read_rate")) config.read_rate = number //
            else if (std.mem.eql(u8, name, "seconds")) config.seconds = number //
            else if (std.mem.eql(u8, name, "max_commits")) config.max_commits = number //
            else if (std.mem.eql(u8, name, "warmup")) config.warmup = number //
            else if (std.mem.eql(u8, name, "batch")) config.batch = number //
            else if (std.mem.eql(u8, name, "writers")) config.writers = number //
            else return error.InvalidArgument;
        }
    }
    if (config.stores > max_stores or config.readers > 64 or config.read_rate == 0 or config.max_commits == 0 or config.batch == 0) return error.InvalidArgument;
    config.shape = try parseShape(shape_text, members(config));
    config.shape_text = shape_text;
    if (config.writers > 64 or (config.writers != 0 and (config.shape.kind != .single_main or config.readers != 0 or config.long_reader))) return error.InvalidArgument;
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

fn storeName(buffer: []u8, index: u32) []const u8 {
    return std.fmt.bufPrint(buffer, "s{d}", .{index}) catch unreachable;
}

fn createSet(paths: Paths, protocol: Protocol, stores: u32) !void {
    var path_buffer: [4096]u8 = undefined;
    // A database is created as a one-member CWAL set (#293). Binding a store
    // to a CWAL set is refused until #295, so a set with stores is created
    // as plain WAL, bound, then switched.
    var db = try zova.Database.createWithOptions(paths.main(&path_buffer), .{
        .commit_protocol = if (protocol == .cwal and stores == 0) .cwal else .plain_wal,
    });
    defer db.deinit();
    var name_buffer: [16]u8 = undefined;
    for (0..stores) |i| {
        const index: u32 = @intCast(i);
        var store_buffer: [4096]u8 = undefined;
        const path = paths.store(&store_buffer, index);
        const name = storeName(&name_buffer, index);
        switch (storeKind(index)) {
            .object => try zova.createObjectStore(path),
            .vector => try zova.createVectorStore(path),
            .graph => try zova.createGraphStore(path),
        }
        try db.bindNamedStore(storeKind(index), name, path);
        const view = try db.storeView(storeKind(index), name);
        switch (storeKind(index)) {
            .vector => try (try view.vectors()).createVectorCollection("c", .{ .dimensions = vector_dimensions, .metric = .l2 }),
            .graph => try (try view.graphs()).createGraph("g"),
            .object => {},
        }
    }
    switch (protocol) {
        .cwal => try db.setCommitProtocol(.cwal),
        // A new store file is not in WAL mode, so switch every store to WAL
        // as the multi-handle stress tests do.
        .plain => {
            for (0..stores) |i| {
                var sql_buffer: [128]u8 = undefined;
                const sql = std.fmt.bufPrintSentinel(&sql_buffer, "pragma {s}_store_s{d}.journal_mode=wal", .{ @tagName(storeKind(@intCast(i))), i }, 0) catch unreachable;
                try db.exec(sql);
            }
        },
    }
}

const Writer = struct {
    db: *zova.Database,
    views: [max_stores]zova.StoreView = undefined,
    n: u64 = 0,

    fn init(db: *zova.Database, stores: u32) !Writer {
        var writer: Writer = .{ .db = db };
        var name_buffer: [16]u8 = undefined;
        for (0..stores) |i| writer.views[i] = try db.storeView(storeKind(@intCast(i)), storeName(&name_buffer, @intCast(i)));
        return writer;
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
        const view = self.views[index];
        switch (storeKind(index)) {
            .vector => {
                var values: [vector_dimensions]f32 = undefined;
                for (&values, 0..) |*value, i| value.* = @floatFromInt((n + i) % 1000);
                try (try view.vectors()).putVector("c", id, .{ .f32 = &values });
            },
            .object => {
                var bytes: [object_size]u8 = undefined;
                var prng = std.Random.DefaultPrng.init(n *% 0x9e3779b97f4a7c15 +% member);
                prng.random().bytes(&bytes);
                _ = try (try view.objects()).putObject(&bytes);
            },
            .graph => try (try view.graphs()).putGraphNode(.{ .graph_name = "g", .node_id = id, .kind = "n" }),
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
            const view = try db.storeView(.vector, "s0");
            var vector = (try view.vectors()).getVector(allocator, "c", key) catch |err| switch (err) {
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
                    error.Busy, error.BusySnapshot => {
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

    fn longMain(self: *Readers) void {
        self.long() catch |err| {
            std.debug.print("long reader: {s}\n", .{@errorName(err)});
            self.failed.store(true, .release);
        };
    }

    fn long(self: *Readers) !void {
        var db = try self.openReader();
        defer db.deinit();
        try db.begin();
        defer db.commit() catch {};
        // Read every member: a CWAL read pins them all, so in plain WAL too
        // the long reader holds back every member's checkpoint.
        var list = try db.sqlite_db.prepare("pragma database_list");
        defer list.deinit();
        while (try list.step() == .row) {
            var sql_buffer: [128]u8 = undefined;
            const sql = try std.fmt.bufPrintSentinel(&sql_buffer, "select count(*) from \"{s}\".sqlite_schema", .{list.columnText(1)}, 0);
            var stmt = try db.sqlite_db.prepare(sql);
            defer stmt.deinit();
            _ = try stmt.step();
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

/// Writers of a conflicting-load point (see the file comment).
const Contenders = struct {
    main_path: [:0]const u8,
    strategy: Strategy,
    deadline_ns: u64,
    start: std.Io.Timestamp = undefined,
    go: std.atomic.Value(bool) = .init(false),
    ready: std.atomic.Value(u32) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
    aborts: std.atomic.Value(u64) = .init(0),
    /// Longest run of aborts before one OCC commit succeeded.
    abort_streak: std.atomic.Value(u64) = .init(0),
    mutex: std.Io.Mutex = .init,
    latencies: std.ArrayList(u64) = .empty,

    fn main(self: *Contenders, index: u32) void {
        self.run(index) catch |err| {
            std.debug.print("writer {d}: {s}\n", .{ index, @errorName(err) });
            self.failed.store(true, .release);
        };
    }

    fn run(self: *Contenders, index: u32) !void {
        var db = try zova.Database.open(self.main_path);
        defer db.deinit();
        var writer = try Writer.init(&db, 0);
        writer.n = key_space + @as(u64, index) * 1_000_003;
        const occ = switch (self.strategy) {
            .declared => false,
            .occ => true,
            .mixed => index % 2 == 1,
        };
        var local: std.ArrayList(u64) = .empty;
        defer local.deinit(allocator);
        _ = self.ready.fetchAdd(1, .acq_rel);
        while (!self.go.load(.acquire)) std.atomic.spinLoopHint();
        while (elapsedNs(self.start) < self.deadline_ns) {
            const start = now();
            if (occ) {
                var streak: u64 = 0;
                while (true) {
                    occCommit(&db, &writer) catch |err| switch (err) {
                        error.Conflict, error.Busy, error.BusySnapshot => {
                            db.rollback() catch {};
                            streak += 1;
                            continue;
                        },
                        else => return err,
                    };
                    break;
                }
                _ = self.aborts.fetchAdd(streak, .monotonic);
                _ = self.abort_streak.fetchMax(streak, .monotonic);
            } else try writer.write(0);
            try local.append(allocator, elapsedNs(start));
        }
        self.mutex.lockUncancelable(io());
        defer self.mutex.unlock(io());
        try self.latencies.appendSlice(allocator, local.items);
    }

    fn occCommit(db: *zova.Database, writer: *Writer) !void {
        try db.begin();
        try writer.write(0);
        try db.commit();
    }
};

fn runContended(dir: []const u8, config: Config) !void {
    const paths: Paths = .{ .dir = dir };
    var main_buffer: [4096]u8 = undefined;
    const main_path = paths.main(&main_buffer);
    if (!exists(main_path)) try prepareSet(paths, config.protocol, config.stores);
    var contenders: Contenders = .{ .main_path = main_path, .strategy = config.strategy, .deadline_ns = @as(u64, config.seconds) * std.time.ns_per_s };
    defer contenders.latencies.deinit(allocator);
    var threads: [64]std.Thread = undefined;
    for (0..config.writers) |i| threads[i] = try std.Thread.spawn(.{}, Contenders.main, .{ &contenders, @as(u32, @intCast(i)) });
    while (contenders.ready.load(.acquire) < config.writers and !contenders.failed.load(.acquire)) io().sleep(.fromMilliseconds(1), .awake) catch {};
    const counter = syncCounter();
    const syncs_before = if (counter) |c| c.load(.monotonic) else 0;
    contenders.start = now();
    contenders.go.store(true, .release);
    for (threads[0..config.writers]) |thread| thread.join();
    const wall_ns = elapsedNs(contenders.start);
    const syncs_after = if (counter) |c| c.load(.monotonic) else 0;
    if (contenders.failed.load(.acquire)) return error.BenchmarkFailed;
    const measured = contenders.latencies.items;
    std.mem.sort(u64, measured, {}, lessThan);
    const commits = measured.len;
    var syncs_text: [32]u8 = undefined;
    const syncs = if (counter != null and commits > 0)
        std.fmt.bufPrint(&syncs_text, "{d:.3}", .{@as(f64, @floatFromInt(syncs_after - syncs_before)) / @as(f64, @floatFromInt(commits))}) catch unreachable
    else
        "-";
    var out_buffer: [1024]u8 = undefined;
    try writeStdout(try std.fmt.bufPrint(&out_buffer, "protocol={s} stores={d} members={d} shape={s} writers={d} strategy={s} commits={d} wall_commits_per_s={d:.1} commit_p50_us={d:.1} commit_p99_us={d:.1} commit_max_us={d:.1} aborts={d} abort_rate={d:.4} max_abort_streak={d} syncs_per_commit={s}\n", .{
        @tagName(config.protocol),                                                                    config.stores,
        members(config),                                                                              config.shape_text,
        config.writers,                                                                               @tagName(config.strategy),
        commits,                                                                                      @as(f64, @floatFromInt(commits)) * 1e9 / @as(f64, @floatFromInt(@max(wall_ns, 1))),
        @as(f64, @floatFromInt(percentile(measured, 50))) / 1e3,                                      @as(f64, @floatFromInt(percentile(measured, 99))) / 1e3,
        @as(f64, @floatFromInt(if (commits == 0) 0 else measured[commits - 1])) / 1e3,                contenders.aborts.load(.monotonic),
        @as(f64, @floatFromInt(contenders.aborts.load(.monotonic))) / @as(f64, @floatFromInt(@max(commits, 1))), contenders.abort_streak.load(.monotonic),
        syncs,
    }));
}

fn runPoint(dir: []const u8, config: Config) !void {
    if (config.writers != 0) return runContended(dir, config);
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
    if (config.long_reader) {
        threads[thread_count] = try std.Thread.spawn(.{}, Readers.longMain, .{&readers});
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
    const line = try std.fmt.bufPrint(&out_buffer, "protocol={s} stores={d} members={d} shape={s} batch={d} readers={d} long_reader={d} commits={d} commits_per_s={d:.1} commit_p50_us={d:.1} commit_p99_us={d:.1} syncs_per_commit={s} wal_peak_kb={d} wal_mean_kb={d} wal_end_kb={d} ckpt_frames={d} ckpt_done={d} reads={d} reads_per_s={d:.0} read_p50_us={d:.1} read_p99_us={d:.1} read_waits={d} open_us={d:.1} maxrss_kb={d} cpu_s={d:.2}\n", .{
        @tagName(config.protocol),                                                                          config.stores,
        member_count,                                                                                       config.shape_text,
        if (config.shape.kind == .batch) config.batch else 1,                                               config.readers,
        @intFromBool(config.long_reader),                                                                   commits,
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
