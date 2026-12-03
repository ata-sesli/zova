//! Shared model of the multi-handle stress programs (issue #265).
//!
//! A writer commits numbered generations. Generation g writes, in one
//! transaction, a SQL row, an object, a vector, a graph node with an edge from
//! g-1, a KV entry and a notification, sets the head to g, and deletes
//! generation g-window from every subsystem. The live generations after
//! commit g are therefore (g-window, g] in every subsystem.
//!
//! A reader checks one read transaction against that model. On a single
//! file, and on a bound set in rollback-journal mode or under the cross-file
//! commit protocol (CWAL), every subsystem must agree with the head read from
//! the main file. On a bound set in plain WAL mode each file is checked on its
//! own, because a WAL read transaction pins each file when it first reads it
//! (docs/concurrency.md, "Bound stores").
//!
//! Under CWAL the writer also commits, after each generation g, a write to
//! the vector store alone (issue #310): vector "last" of collection "s" holds
//! g. A reader at head h therefore sees "last" at h - 1 or h.

const std = @import("std");
const zova = @import("zova");

pub const window: u64 = 32;
pub const notification_channel = "gen";

pub const Journal = enum { delete, wal, cwal };

pub const Config = struct {
    bound: bool,
    journal: Journal,

    pub const all = [_]Config{
        .{ .bound = false, .journal = .delete },
        .{ .bound = false, .journal = .wal },
        .{ .bound = true, .journal = .delete },
        .{ .bound = true, .journal = .wal },
    };

    /// A bound CWAL set. Not in `all`: a CWAL set has one read-write handle,
    /// so only the multi-process driver runs it, with read-only readers.
    pub const bound_cwal = Config{ .bound = true, .journal = .cwal };

    /// Whether one read transaction sees every member at one commit.
    pub fn consistentAcrossFiles(self: Config) bool {
        return !self.bound or self.journal != .wal;
    }

    pub fn name(self: Config) []const u8 {
        return switch (self.journal) {
            .delete => if (self.bound) "bound-rollback" else "single-rollback",
            .wal => if (self.bound) "bound-wal" else "single-wal",
            .cwal => "bound-cwal",
        };
    }

    pub fn parse(text: []const u8) ?Config {
        for (all ++ [_]Config{bound_cwal}) |config| {
            if (std.mem.eql(u8, config.name(), text)) return config;
        }
        return null;
    }
};

/// Paths of one set: `<dir>/main.zova` and, when bound, its three stores.
pub const SetPaths = struct {
    main: [:0]u8,
    objects: [:0]u8,
    vectors: [:0]u8,
    graphs: [:0]u8,

    pub fn init(allocator: std.mem.Allocator, dir: []const u8) !SetPaths {
        return .{
            .main = try std.fmt.allocPrintSentinel(allocator, "{s}/main.zova", .{dir}, 0),
            .objects = try std.fmt.allocPrintSentinel(allocator, "{s}/objects.zova", .{dir}, 0),
            .vectors = try std.fmt.allocPrintSentinel(allocator, "{s}/vectors.zova", .{dir}, 0),
            .graphs = try std.fmt.allocPrintSentinel(allocator, "{s}/graphs.zova", .{dir}, 0),
        };
    }
};

/// Create the set with generation 0 (no live entries).
pub fn createSet(paths: SetPaths, config: Config) !void {
    var db = try zova.Database.create(paths.main);
    defer db.deinit();
    if (config.bound) {
        try zova.createObjectStore(paths.objects);
        try zova.createVectorStore(paths.vectors);
        try zova.createGraphStore(paths.graphs);
        try db.bindObjectStore(paths.objects);
        try db.bindVectorStore(paths.vectors);
        try db.bindGraphStore(paths.graphs);
    }
    if (config.journal == .wal) {
        try db.exec("pragma main.journal_mode=wal");
        if (config.bound) try db.exec("pragma object_store.journal_mode=wal; pragma vector_store.journal_mode=wal; pragma graph_store.journal_mode=wal");
    }
    if (config.journal == .cwal) try db.setCommitProtocol(.cwal);
    try db.exec("create table records(gen integer primary key, object_id blob not null)");
    try db.exec("create table head(k integer primary key check (k = 0), gen integer not null)");
    try db.exec("insert into head values (0, 0)");
    try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
    try db.createGraph("g");
    if (config.journal == .cwal) try db.createVectorCollection("s", .{ .dimensions = 2, .metric = .l2 });
}

/// Under CWAL, the write to the vector store alone that follows the commit of
/// generation `gen`.
pub fn writeStoreOnly(db: *zova.Database, gen: u64) !void {
    const values = vectorValues(gen);
    try db.putVector("s", "last", .{ .f32 = &values });
}

/// Object bytes of generation `gen`: a label and 64 to 40,000 seeded bytes, so
/// some objects span several chunks.
pub fn payload(buffer: []u8, seed: u64, gen: u64) []const u8 {
    var prng = std.Random.DefaultPrng.init(seed ^ (gen *% 0x9e3779b97f4a7c15));
    const random = prng.random();
    const label = std.fmt.bufPrint(buffer, "gen-{d}:", .{gen}) catch unreachable;
    const len = label.len + random.intRangeAtMost(usize, 64, 40_000);
    random.bytes(buffer[label.len..len]);
    return buffer[0..len];
}

pub const payload_buffer_len = 40_064;

pub fn key(buffer: []u8, gen: u64) []const u8 {
    return std.fmt.bufPrint(buffer, "gen-{d}", .{gen}) catch unreachable;
}

fn kvValue(buffer: []u8, gen: u64) []const u8 {
    return std.fmt.bufPrint(buffer, "value-{d}", .{gen}) catch unreachable;
}

fn vectorValues(gen: u64) [2]f32 {
    const value: f32 = @floatFromInt(gen);
    return .{ value, -value };
}

/// Oldest live generation when the head is `head` (0 when nothing is live).
pub fn oldestLive(head: u64) u64 {
    if (head == 0) return 0;
    return if (head > window) head - window + 1 else 1;
}

pub fn readHead(db: *zova.Database) !u64 {
    return @intCast(try scalar(db, "select gen from head where k = 0"));
}

fn scalar(db: *zova.Database, sql: [:0]const u8) !i64 {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    if ((try stmt.step()) != .row) return error.StressMissingRow;
    return stmt.columnInt64(0);
}

/// Write generation `gen` (head + 1) in the caller's open transaction.
pub fn writeGeneration(db: *zova.Database, seed: u64, gen: u64, payload_buffer: []u8) !void {
    var key_buffer: [32]u8 = undefined;
    var value_buffer: [32]u8 = undefined;
    const object_id = try db.putObject(payload(payload_buffer, seed, gen));
    {
        var stmt = try db.prepare("insert into records(gen, object_id) values (?, ?)");
        defer stmt.deinit();
        try stmt.bindInt64(1, @intCast(gen));
        try stmt.bindBlob(2, &object_id);
        _ = try stmt.step();
    }
    const gen_key = key(&key_buffer, gen);
    const values = vectorValues(gen);
    try db.putVector("v", gen_key, .{ .f32 = &values });
    try db.putGraphNode(.{ .graph_name = "g", .node_id = gen_key, .kind = "n" });
    // Generation gen-1 is still live: gen-window is deleted below.
    if (gen > 1) {
        var previous_buffer: [32]u8 = undefined;
        try db.putGraphEdge(.{ .graph_name = "g", .from_node_id = key(&previous_buffer, gen - 1), .edge_type = "next", .to_node_id = gen_key });
    }
    try db.kvPut("ns", gen_key, kvValue(&value_buffer, gen));
    {
        var stmt = try db.prepare("update head set gen = ? where k = 0");
        defer stmt.deinit();
        try stmt.bindInt64(1, @intCast(gen));
        _ = try stmt.step();
    }
    if (gen > window) try deleteGeneration(db, gen - window);
    try db.notify(notification_channel, gen_key);
}

fn deleteGeneration(db: *zova.Database, gen: u64) !void {
    var key_buffer: [32]u8 = undefined;
    const gen_key = key(&key_buffer, gen);
    var object_id: zova.ObjectId = undefined;
    {
        var stmt = try db.prepare("select object_id from records where gen = ?");
        defer stmt.deinit();
        try stmt.bindInt64(1, @intCast(gen));
        if ((try stmt.step()) != .row) return error.StressMissingRow;
        const blob = stmt.columnBlob(0);
        if (blob.len != object_id.len) return error.StressBadRow;
        @memcpy(&object_id, blob);
    }
    {
        var stmt = try db.prepare("delete from records where gen = ?");
        defer stmt.deinit();
        try stmt.bindInt64(1, @intCast(gen));
        _ = try stmt.step();
    }
    try db.deleteObject(object_id);
    try db.deleteVector("v", gen_key);
    try db.deleteGraphNode("g", gen_key);
    try db.kvDelete("ns", gen_key);
}

/// A violated invariant, with enough detail to reproduce it.
pub const Violation = struct {
    message: [256]u8 = undefined,
    len: usize = 0,

    pub fn set(self: *Violation, comptime fmt: []const u8, args: anytype) error{StressViolation} {
        self.len = if (std.fmt.bufPrint(&self.message, fmt, args)) |written| written.len else |_| self.message.len;
        return error.StressViolation;
    }

    pub fn text(self: *const Violation) []const u8 {
        return self.message[0..self.len];
    }
};

/// Check the reader's open read transaction against the model. `random`
/// picks the generations to read in full. Returns the head it saw.
pub fn checkView(
    db: *zova.Database,
    allocator: std.mem.Allocator,
    config: Config,
    seed: u64,
    random: std.Random,
    payload_buffer: []u8,
    violation: *Violation,
) !u64 {
    const head = try readHead(db);
    const oldest = oldestLive(head);
    const live: u64 = if (head == 0) 0 else head - oldest + 1;

    // The main file holds the head, the SQL rows and the KV entries, so they
    // agree in every configuration.
    const rows: u64 = @intCast(try scalar(db, "select count(*) from records"));
    if (rows != live) return violation.set("head {d}: {d} rows, expected {d}", .{ head, rows, live });
    if (live != 0) {
        const low: u64 = @intCast(try scalar(db, "select min(gen) from records"));
        const high: u64 = @intCast(try scalar(db, "select max(gen) from records"));
        if (low != oldest or high != head) return violation.set("head {d}: rows span {d}..{d}", .{ head, low, high });
    }
    const kv_count = try db.kvCount("ns");
    if (kv_count != live) return violation.set("head {d}: {d} KV entries, expected {d}", .{ head, kv_count, live });

    var key_buffer: [32]u8 = undefined;
    if (live != 0) {
        const gen = random.intRangeAtMost(u64, oldest, head);
        const gen_key = key(&key_buffer, gen);
        var value_buffer: [32]u8 = undefined;
        const kv = try db.kvGet(allocator, "ns", gen_key);
        defer kv.deinit(allocator);
        if (!kv.found or !std.mem.eql(u8, kv.value, kvValue(&value_buffer, gen))) return violation.set("head {d}: KV entry of gen {d} is wrong", .{ head, gen });

        var object_id: zova.ObjectId = undefined;
        {
            var stmt = try db.prepare("select object_id from records where gen = ?");
            defer stmt.deinit();
            try stmt.bindInt64(1, @intCast(gen));
            if ((try stmt.step()) != .row) return violation.set("head {d}: row of gen {d} missing", .{ head, gen });
            @memcpy(&object_id, stmt.columnBlob(0));
        }
        // Across files: in a consistent configuration the object, vector and
        // node must exist; otherwise only what exists must be right.
        const strict = config.consistentAcrossFiles();
        if (try db.hasObject(object_id)) {
            var object = try db.getObject(allocator, object_id);
            defer object.deinit(allocator);
            if (!std.mem.eql(u8, object.bytes, payload(payload_buffer, seed, gen))) return violation.set("head {d}: object of gen {d} has wrong bytes", .{ head, gen });
        } else if (strict) return violation.set("head {d}: object of gen {d} missing", .{ head, gen });

        if (try db.hasVector("v", gen_key)) {
            var vector = try db.getVector(allocator, "v", gen_key);
            defer vector.deinit(allocator);
            const expected = vectorValues(gen);
            if (!std.mem.eql(f32, vector.values.f32, &expected)) return violation.set("head {d}: vector of gen {d} is wrong", .{ head, gen });
        } else if (strict) return violation.set("head {d}: vector of gen {d} missing", .{ head, gen });

        if (!try db.hasGraphNode("g", gen_key) and strict) return violation.set("head {d}: node of gen {d} missing", .{ head, gen });
    }

    if (config.consistentAcrossFiles()) {
        // The stores hold exactly the live window: its ends exist and the
        // generations just outside it do not.
        if (live != 0) {
            for ([_]u64{ oldest, head }) |gen| {
                const gen_key = key(&key_buffer, gen);
                if (!try db.hasVector("v", gen_key)) return violation.set("head {d}: vector of gen {d} missing", .{ head, gen });
                if (!try db.hasGraphNode("g", gen_key)) return violation.set("head {d}: node of gen {d} missing", .{ head, gen });
            }
        }
        const after = key(&key_buffer, head + 1);
        if (try db.hasVector("v", after)) return violation.set("head {d}: vector of gen {d} visible before its commit", .{ head, head + 1 });
        if (try db.hasGraphNode("g", after)) return violation.set("head {d}: node of gen {d} visible before its commit", .{ head, head + 1 });
        if (oldest > 1) {
            const before = key(&key_buffer, oldest - 1);
            if (try db.hasVector("v", before)) return violation.set("head {d}: deleted vector of gen {d} still visible", .{ head, oldest - 1 });
            if (try db.hasGraphNode("g", before)) return violation.set("head {d}: deleted node of gen {d} still visible", .{ head, oldest - 1 });
        }
    }
    if (config.journal == .cwal) {
        // The store-only write after generation g holds g: at head h it is
        // h - 1 (not yet written after h) or h, and absent only before gen 1's.
        if (try db.hasVector("s", "last")) {
            var last = try db.getVector(allocator, "s", "last");
            defer last.deinit(allocator);
            const at: u64 = @intFromFloat(last.values.f32[0]);
            if (at > head or at + 1 < head) return violation.set("head {d}: store-only write holds gen {d}", .{ head, at });
        } else if (head > 1) return violation.set("head {d}: store-only write missing", .{head});
    }
    return head;
}

/// Full check of a closed set after every process stopped: SQLite integrity
/// of every member, then the model at the head, with every live generation
/// read in full. On a bound WAL set a crash may leave the files at different
/// commits (docs/concurrency.md, limit 1); that is returned as
/// `cross_file_mismatch` instead of a violation.
pub fn verifyClosedSet(
    db: *zova.Database,
    allocator: std.mem.Allocator,
    config: Config,
    seed: u64,
    payload_buffer: []u8,
    violation: *Violation,
) !struct { head: u64, cross_file_mismatch: bool } {
    for ([_][:0]const u8{ "main", "object_store", "vector_store", "graph_store" }, 0..) |schema, index| {
        if (index != 0 and !config.bound) break;
        const sql = try std.fmt.allocPrintSentinel(allocator, "pragma {s}.integrity_check", .{schema}, 0);
        defer allocator.free(sql);
        var stmt = try db.prepare(sql);
        defer stmt.deinit();
        if ((try stmt.step()) != .row or !std.mem.eql(u8, stmt.columnText(0), "ok")) return violation.set("integrity_check of {s} failed", .{schema});
    }

    try db.begin();
    defer db.rollback() catch {};
    const head = try readHead(db);
    const oldest = oldestLive(head);
    var mismatch = false;
    var gen = oldest;
    while (head != 0 and gen <= head) : (gen += 1) {
        var key_buffer: [32]u8 = undefined;
        const gen_key = key(&key_buffer, gen);
        var object_id: zova.ObjectId = undefined;
        {
            var stmt = try db.prepare("select object_id from records where gen = ?");
            defer stmt.deinit();
            try stmt.bindInt64(1, @intCast(gen));
            if ((try stmt.step()) != .row) return violation.set("head {d}: row of gen {d} missing", .{ head, gen });
            @memcpy(&object_id, stmt.columnBlob(0));
        }
        const complete = try db.hasObject(object_id) and try db.hasVector("v", gen_key) and try db.hasGraphNode("g", gen_key);
        if (!complete) {
            if (config.consistentAcrossFiles()) return violation.set("head {d}: gen {d} incomplete across files", .{ head, gen });
            mismatch = true;
            continue;
        }
        var object = try db.getObject(allocator, object_id);
        defer object.deinit(allocator);
        if (!std.mem.eql(u8, object.bytes, payload(payload_buffer, seed, gen))) return violation.set("head {d}: object of gen {d} has wrong bytes", .{ head, gen });
    }
    // A store ahead of the main file still holds gen head+1, and a store
    // behind it still holds gen oldest-1.
    for ([_]u64{ head + 1, if (oldest > 1) oldest - 1 else 0 }) |gen_outside| {
        if (gen_outside == 0) continue;
        var key_buffer: [32]u8 = undefined;
        const gen_key = key(&key_buffer, gen_outside);
        const present = try db.hasObject(zova.objectId(payload(payload_buffer, seed, gen_outside))) or
            try db.hasVector("v", gen_key) or try db.hasGraphNode("g", gen_key);
        if (!present) continue;
        if (config.consistentAcrossFiles()) return violation.set("head {d}: gen {d} is outside the live window but still stored", .{ head, gen_outside });
        mismatch = true;
    }
    var prng = std.Random.DefaultPrng.init(seed);
    _ = try checkView(db, allocator, config, seed, prng.random(), payload_buffer, violation);
    return .{ .head = head, .cross_file_mismatch = mismatch };
}
