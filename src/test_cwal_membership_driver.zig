//! Membership torture driver (#295): the commands `prototypes/cwal/torture.py`
//! runs for its `bind`, `unbind`, `split` and `churn` sections, built with
//! CWAL's test hooks (`zig build cwal-membership-driver`), so CWAL_KILL,
//! CWAL_CRASH_AT and CWAL_POWERLOSS apply to every process.
//!
//! A set is `<dir>/main.zova` with table `t(k, s)` in main and the store
//! files `<dir>/s<i>.zova` (vector stores with collection `c`). Every writer
//! commit inserts `t(k, s)` and vector `k` into store `s` (or, on a split
//! set, into main's own collection `c`, with `s` empty) in one transaction.
//!
//!   create DIR STORES BOUND      STORES files, s1..sBOUND bound
//!   create-split DIR STORES      main holds collection c; no store bound
//!   writer DIR TAG SEED COUNT    prints `ack <key>` after each commit
//!   prep-writer DIR COUNT        as writer, through prepared transactions
//!                                over main and s1, enabling and disabling
//!                                replication between them (#302); prints
//!                                `prepared <key>`, `ack <key>`, and
//!                                `repl-begin` and `repl <0|1>` around each
//!                                transition
//!   reader DIR MS                prints `mixed <key> <store>` and a summary
//!   bind DIR I | unbind DIR I | split DIR I    one membership change;
//!                                prints its CWAL event count
//!   churn DIR SEED COUNT         random binds and unbinds of s1..sSTORES
//!   check DIR [ACKS]             reopen and check I1-I4, then `ok`; ACKS
//!                                holds keys, `prepared:<key>` and
//!                                `repl:<0|1>`
const std = @import("std");
const zova = @import("zova.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_set = @import("database/cwal_set.zig");
const filesystem = @import("database/filesystem.zig");

const Database = zova.Database;
const gpa = std.heap.c_allocator;

extern "c" fn fgets(buf: [*]u8, size: c_int, stream: *std.c.FILE) ?[*]u8;

var out_buf: [4096]u8 = undefined;

fn say(comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.bufPrint(&out_buf, fmt ++ "\n", args) catch return;
    _ = std.c.write(1, text.ptr, text.len);
}

fn sleepMs(ms: u64) void {
    _ = std.c.nanosleep(&.{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) }, null);
}

fn nowMs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
}

var path_buf: [8][1024]u8 = undefined;
var path_next: usize = 0;

fn pathZ(comptime fmt: []const u8, args: anytype) [:0]const u8 {
    const buf = &path_buf[path_next % path_buf.len];
    path_next += 1;
    return std.fmt.bufPrintSentinel(buf, fmt, args, 0) catch unreachable;
}

fn mainPath(dir: []const u8) [:0]const u8 {
    return pathZ("{s}/main.zova", .{dir});
}

fn storePath(dir: []const u8, i: usize) [:0]const u8 {
    return pathZ("{s}/s{d}.zova", .{ dir, i });
}

fn storeName(buf: []u8, i: usize) []const u8 {
    return std.fmt.bufPrint(buf, "s{d}", .{i}) catch unreachable;
}

fn storeCountOnDisk(dir: []const u8) usize {
    var i: usize = 1;
    while (std.c.access(storePath(dir, i), std.c.F_OK) == 0) i += 1;
    return i - 1;
}

/// The membership calls may meet a concurrent change or a busy gate.
fn retriable(err: anyerror) bool {
    return switch (err) {
        error.Busy, error.Locked, error.Conflict, error.BoundStoreNotFound, error.BoundStoreExists, error.Stale => true,
        else => false,
    };
}

fn create(dir: []const u8, stores: usize, bound: usize, split: bool) !void {
    for (1..stores + 1) |i| try zova.createVectorStore(storePath(dir, i));
    var db = try Database.create(mainPath(dir));
    defer db.deinit();
    if (db.commitProtocol() != .cwal) return error.NotCwal;
    try db.sqlite_db.exec("create table t(k text primary key, s text not null)");
    if (split) {
        // The split's target file is created by the split itself.
        for (1..stores + 1) |i| _ = std.c.unlink(storePath(dir, i));
        try db.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
        return;
    }
    // Every file gets collection `c` while bound; files past `bound` are
    // unbound again.
    var name_buf: [16]u8 = undefined;
    for (1..stores + 1) |i| {
        const name = storeName(&name_buf, i);
        try db.bindNamedStore(.vector, name, storePath(dir, i));
        const view = try (try db.storeView(.vector, name)).vectors();
        try view.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
        if (i > bound) try db.unbindNamedStore(.vector, name);
    }
}

/// The vector store names bound now, as SQL sees them.
fn boundNames(db: *Database, names: *std.ArrayList([]u8)) !void {
    for (names.items) |n| gpa.free(n);
    names.clearRetainingCapacity();
    var list = try db.listStores(gpa);
    defer list.deinit(gpa);
    for (list.items) |*row| {
        if (row.kind == .vector) try names.append(gpa, try gpa.dupe(u8, row.name));
    }
}

fn writer(dir: []const u8, tag: []const u8, seed: u64, count: usize) !void {
    var db = try Database.open(mainPath(dir));
    defer db.deinit();
    var rng = std.Random.DefaultPrng.init(seed);
    const random = rng.random();
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var k: usize = 0;
    var failures: usize = 0;
    while (k < count) {
        boundNames(&db, &names) catch |err| {
            if (!retriable(err)) return err;
            continue;
        };
        var key_buf: [64]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buf, "{s}-{d}", .{ tag, k });
        const store: []const u8 = if (names.items.len == 0) "" else names.items[random.uintLessThan(usize, names.items.len)];
        writePair(&db, key, store) catch |err| {
            db.rollback() catch {};
            if (!retriable(err)) {
                say("err {s} {s}", .{ key, @errorName(err) });
                return err;
            }
            failures += 1;
            if (std.c.getenv("MEMB_DEBUG") != null) say("retry {s} {s}", .{ key, @errorName(err) });
            continue;
        };
        say("ack {s}", .{key});
        k += 1;
    }
    say("done {d} retried {d} events={d}", .{ k, failures, cwal.fault.count() });
}

/// #302: commits through prepared transactions, with replication enabled
/// and disabled between them, so the files Zova creates itself (the
/// prepares' sidecars, the replication state, the WALs' protection
/// renames) are made and removed under the power-loss model.
fn prepWriter(dir: []const u8, count: usize) !void {
    var db = try Database.open(mainPath(dir));
    defer db.deinit();
    var k: usize = 0;
    while (k < count) : (k += 1) {
        if (k % 2 == 1) {
            say("repl-begin", .{});
            const enable = !db.replicationEnabled();
            if (enable) try db.enableReplication(.{}) else try db.disableReplication();
            say("repl {d}", .{@intFromBool(enable)});
        }
        var key_buf: [64]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buf, "p-{d}", .{k});
        const xid = xidOf(key);
        try db.beginPreparable(.{ .writes = &.{ .main, .{ .store = .{ .kind = .vector, .name = "s1" } } } });
        var stmt = try db.sqlite_db.prepare("insert into t values (?1, 's1')");
        defer stmt.deinit();
        try stmt.bindText(1, key);
        _ = try stmt.step();
        const values: [2]f32 = .{ 1, @floatFromInt(key.len) };
        const view = try (try db.storeView(.vector, "s1")).vectors();
        try view.putVector("c", key, .{ .f32 = &values });
        _ = try db.prepareTransaction(xid);
        say("prepared {s}", .{key});
        const resolution = try db.resolvePrepared(xid, .commit);
        if (resolution.outcome != .committed) return error.NotCommitted;
        say("ack {s}", .{key});
    }
    say("done {d} events={d}", .{ k, cwal.fault.count() });
}

fn xidOf(key: []const u8) zova.PreparedXid {
    var xid: zova.PreparedXid = @splat(0);
    @memcpy(xid[0..@min(key.len, xid.len)], key[0..@min(key.len, xid.len)]);
    return xid;
}

/// Every acknowledged prepare (`prepared:<key>` in the ACKS file) is still
/// prepared or committed; then every outstanding prepare is committed, so
/// the checks after it read the whole set. Returns the violations.
fn checkPrepared(db: *Database, acks_path: ?[]const u8) !usize {
    var violations: usize = 0;
    if (acks_path) |path| {
        const file = std.c.fopen(pathZ("{s}", .{path}), "r") orelse return error.CantOpen;
        defer _ = std.c.fclose(file);
        var line: [256]u8 = undefined;
        while (fgets(&line, line.len, file) != null) {
            const text = std.mem.trimEnd(u8, std.mem.sliceTo(&line, 0), "\n");
            if (!std.mem.startsWith(u8, text, "prepared:")) continue;
            const key = text["prepared:".len..];
            const outcome = try db.preparedOutcome(xidOf(key));
            if (outcome != .prepared and outcome != .committed) {
                say("violation acknowledged prepare {s} is {s}", .{ key, @tagName(outcome) });
                violations += 1;
            }
        }
    }
    const outstanding = try db.preparedTransactions(gpa);
    defer gpa.free(outstanding);
    for (outstanding) |p| _ = try db.resolvePrepared(p.xid, .commit);
    return violations;
}

fn writePair(db: *Database, key: []const u8, store: []const u8) !void {
    try db.begin();
    var stmt = try db.sqlite_db.prepare("insert into t values (?1, ?2)");
    defer stmt.deinit();
    try stmt.bindText(1, key);
    try stmt.bindText(2, store);
    _ = try stmt.step();
    const values: [2]f32 = .{ 1, @floatFromInt(key.len) };
    if (store.len == 0) {
        try db.putVector("c", key, .{ .f32 = &values });
    } else {
        const view = try (try db.storeView(.vector, store)).vectors();
        try view.putVector("c", key, .{ .f32 = &values });
    }
    try db.commit();
}

/// Within one read transaction, every row of `t` whose store is bound has
/// its vector there (I1, I2). Returns the number of rows checked.
fn checkSnapshot(db: *Database, mixed: *usize, quiet: bool) !usize {
    var rows: usize = 0;
    var stmt = try db.sqlite_db.prepare("select k, s from t");
    defer stmt.deinit();
    while (try stmt.step() == .row) {
        rows += 1;
        const key = stmt.columnText(0);
        const store = stmt.columnText(1);
        const present = if (store.len == 0) try db.hasVector("c", key) else blk: {
            const view = db.storeView(.vector, store) catch |err| {
                if (err == error.BoundStoreNotFound) continue;
                return err;
            };
            break :blk try (try view.vectors()).hasVector("c", key);
        };
        if (!present) {
            mixed.* += 1;
            if (!quiet) say("mixed {s} {s}", .{ key, store });
        }
    }
    return rows;
}

fn reader(dir: []const u8, ms: u64) !void {
    var db = try Database.openWithOptions(mainPath(dir), .{ .read_only = true });
    defer db.deinit();
    const end = nowMs() + ms;
    var reads: usize = 0;
    var mixed: usize = 0;
    var retried: usize = 0;
    while (nowMs() < end) {
        // db.begin: on a read-only handle a raw SQL BEGIN does not take
        // the coordinated snapshot of every member.
        db.begin() catch |err| {
            if (!retriable(err)) return err;
            retried += 1;
            continue;
        };
        _ = checkSnapshot(&db, &mixed, false) catch |err| {
            db.rollback() catch {};
            if (!retriable(err)) return err;
            retried += 1;
            continue;
        };
        try db.commit();
        reads += 1;
    }
    say("reads {d} mixed {d} retried {d}", .{ reads, mixed, retried });
}

fn member(dir: []const u8, op: []const u8, i: usize) !void {
    var db = try Database.open(mainPath(dir));
    defer db.deinit();
    var name_buf: [16]u8 = undefined;
    const name = storeName(&name_buf, i);
    if (std.mem.eql(u8, op, "bind")) {
        try db.bindNamedStore(.vector, name, storePath(dir, i));
    } else if (std.mem.eql(u8, op, "unbind")) {
        try db.unbindNamedStore(.vector, name);
    } else if (std.mem.eql(u8, op, "split")) {
        _ = std.c.unlink(storePath(dir, i));
        _ = try db.splitNamedStore(.vector, "default", storePath(dir, i));
    } else return error.Usage;
    say("done {s} {s} events={d}", .{ op, name, cwal.fault.count() });
}

fn churn(dir: []const u8, seed: u64, count: usize) !void {
    var db = try Database.open(mainPath(dir));
    defer db.deinit();
    const stores = storeCountOnDisk(dir);
    var rng = std.Random.DefaultPrng.init(seed);
    const random = rng.random();
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var done: usize = 0;
    var retried: usize = 0;
    while (done < count) {
        const i = random.uintLessThan(usize, stores) + 1;
        var name_buf: [16]u8 = undefined;
        const name = storeName(&name_buf, i);
        boundNames(&db, &names) catch |err| {
            if (!retriable(err)) return err;
            continue;
        };
        var bound = false;
        for (names.items) |n| bound = bound or std.mem.eql(u8, n, name);
        // Keep at least one store bound for the writers.
        if (bound and names.items.len == 1) continue;
        const result = if (bound) db.unbindNamedStore(.vector, name) else db.bindNamedStore(.vector, name, storePath(dir, i));
        result catch |err| {
            // MemberOwned: another handle of this set still retains the
            // file after its unbind, until main's checkpoint.
            if (!retriable(err) and err != error.MemberOwned) {
                say("err {s} {s} {s}", .{ if (bound) "unbind" else "bind", name, @errorName(err) });
                return err;
            }
            retried += 1;
            if (std.c.getenv("MEMB_DEBUG") != null) say("retry {s} {s} {s}", .{ if (bound) "unbind" else "bind", name, @errorName(err) });
            continue;
        };
        say("ack {s} {s}", .{ if (bound) "unbind" else "bind", name });
        done += 1;
    }
    say("done {d} retried {d}", .{ done, retried });
}

fn check(dir: []const u8, acks_path: ?[]const u8) !u8 {
    var violations: usize = 0;
    var db = Database.open(mainPath(dir)) catch |err| {
        say("violation open {s}", .{@errorName(err)});
        if (filesystem.takeDetail(err)) |detail| say("detail {s}", .{detail});
        return 2;
    };
    defer db.deinit();
    const state = (try db.cwalState()).?;
    if (state.broken or state.torn) {
        say("violation state broken={} torn={}", .{ state.broken, state.torn });
        violations += 1;
    }
    violations += try checkPrepared(&db, acks_path);
    // I3: every row's store is attached, and no bind is left pending.
    var list = try db.listStores(gpa);
    defer list.deinit(gpa);
    try quickCheck(&db, "main", &violations);
    for (list.items) |*row| {
        _ = db.storeView(row.kind, row.name) catch |err| {
            say("violation row {s} not attached: {s}", .{ row.name, @errorName(err) });
            violations += 1;
            continue;
        };
        const schema = row.schema();
        try quickCheck(&db, schema.sqliteName(), &violations);
    }
    {
        var stmt = try db.sqlite_db.prepare("select count(*) from _zova_meta where key = 'cwal_pending_bind'");
        defer stmt.deinit();
        _ = try stmt.step();
        if (stmt.columnInt64(0) != 0) {
            say("violation pending key left", .{});
            violations += 1;
        }
    }
    // I1: pairs, and every acknowledged commit.
    var mixed: usize = 0;
    try db.sqlite_db.exec("begin");
    const rows = try checkSnapshot(&db, &mixed, false);
    try db.sqlite_db.exec("commit");
    violations += mixed;
    if (acks_path) |p| violations += try checkAcks(&db, p);
    // I3, I4: a file that is not a member is free: another set can bind it.
    _ = try db.checkpoint(.full);
    violations += try checkFree(dir, &list);
    if (violations == 0) say("ok rows {d} stores {d}", .{ rows, list.items.len }) else say("violations {d}", .{violations});
    return if (violations == 0) 0 else 2;
}

fn quickCheck(db: *Database, schema: []const u8, violations: *usize) !void {
    var buf: [256]u8 = undefined;
    const sql = try std.fmt.bufPrintSentinel(&buf, "pragma \"{s}\".quick_check", .{schema}, 0);
    var stmt = try db.sqlite_db.prepare(sql);
    defer stmt.deinit();
    _ = try stmt.step();
    if (!std.mem.eql(u8, stmt.columnText(0), "ok")) {
        say("violation quick_check {s}: {s}", .{ schema, stmt.columnText(0) });
        violations.* += 1;
    }
}

fn checkAcks(db: *Database, path: []const u8) !usize {
    const file = std.c.fopen(pathZ("{s}", .{path}), "r") orelse return error.CantOpen;
    defer _ = std.c.fclose(file);
    var stmt = try db.sqlite_db.prepare("select count(*) from t where k = ?1");
    defer stmt.deinit();
    var line: [256]u8 = undefined;
    var missing: usize = 0;
    while (fgets(&line, line.len, file) != null) {
        const text = std.mem.trimEnd(u8, std.mem.sliceTo(&line, 0), "\n");
        if (std.mem.startsWith(u8, text, "repl:")) {
            // The state the last finished transition left, with none after it.
            const want = std.mem.eql(u8, text, "repl:1");
            if (db.replicationEnabled() != want) {
                say("violation replication enabled={} after an acknowledged transition to {}", .{ db.replicationEnabled(), want });
                missing += 1;
            }
            continue;
        }
        // An acknowledged prepare, committed by `checkPrepared`.
        const key = if (std.mem.startsWith(u8, text, "prepared:")) text["prepared:".len..] else text;
        if (key.len == 0) continue;
        try stmt.reset();
        try stmt.bindText(1, key);
        _ = try stmt.step();
        if (stmt.columnInt64(0) == 0) {
            say("violation acknowledged {s} missing", .{key});
            missing += 1;
        }
    }
    return missing;
}

fn checkFree(dir: []const u8, list: *const zova.StoreList) !usize {
    // A copy: pathZ's buffer is reused by storePath below, and the deferred
    // unlink must not delete a store.
    var probe_buf: [1024]u8 = undefined;
    const probe_main = try std.fmt.bufPrintSentinel(&probe_buf, "{s}/probe.zova", .{dir}, 0);
    _ = std.c.unlink(probe_main);
    var probe = try Database.create(probe_main);
    defer {
        probe.deinit();
        _ = std.c.unlink(probe_main);
    }
    var owned: usize = 0;
    var name_buf: [16]u8 = undefined;
    outer: for (1..storeCountOnDisk(dir) + 1) |i| {
        const name = storeName(&name_buf, i);
        // By file: a split binds its file under the name "default".
        const file = std.fs.path.basename(storePath(dir, i));
        for (list.items) |*row| {
            if (std.mem.eql(u8, std.fs.path.basename(row.path), file)) continue :outer;
        }
        probe.bindNamedStore(.vector, "p", storePath(dir, i)) catch |err| {
            say("violation {s} is not a member and cannot be bound elsewhere: {s}", .{ name, @errorName(err) });
            owned += 1;
            continue;
        };
        try probe.unbindNamedStore(.vector, "p");
    }
    return owned;
}

fn arg(args: []const [:0]const u8, i: usize) ![:0]const u8 {
    if (i >= args.len) return error.Usage;
    return args[i];
}

fn int(args: []const [:0]const u8, i: usize) !usize {
    return std.fmt.parseInt(usize, try arg(args, i), 10);
}

pub fn main(init: std.process.Init.Minimal) !u8 {
    if (!cwal_set.available) return 77;
    const args = try init.args.toSlice(gpa);
    const cmd = try arg(args, 1);
    const dir = try arg(args, 2);
    run(cmd, dir, args) catch |err| {
        say("error {s} {s}", .{ cmd, @errorName(err) });
        return 1;
    };
    return 0;
}

fn run(cmd: []const u8, dir: []const u8, args: []const [:0]const u8) !void {
    if (std.mem.eql(u8, cmd, "create")) {
        try create(dir, try int(args, 3), try int(args, 4), false);
    } else if (std.mem.eql(u8, cmd, "create-split")) {
        try create(dir, try int(args, 3), 0, true);
    } else if (std.mem.eql(u8, cmd, "writer")) {
        try writer(dir, try arg(args, 3), try int(args, 4), try int(args, 5));
    } else if (std.mem.eql(u8, cmd, "prep-writer")) {
        try prepWriter(dir, try int(args, 3));
    } else if (std.mem.eql(u8, cmd, "reader")) {
        try reader(dir, try int(args, 3));
    } else if (std.mem.eql(u8, cmd, "bind") or std.mem.eql(u8, cmd, "unbind") or std.mem.eql(u8, cmd, "split")) {
        try member(dir, cmd, try int(args, 3));
    } else if (std.mem.eql(u8, cmd, "churn")) {
        try churn(dir, try int(args, 3), try int(args, 4));
    } else if (std.mem.eql(u8, cmd, "check")) {
        const code = try check(dir, if (args.len > 3) args[3] else null);
        if (code != 0) std.process.exit(code);
    } else return error.Usage;
}
