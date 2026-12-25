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
//!                                (neither syncs SQLite's files, `NoSync`)
//!   writer DIR TAG SEED COUNT [PAUSEMS]
//!                                prints `ack <key>` after each commit,
//!                                then sleeps PAUSEMS (S4 soak pacing)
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
//!
//! The S4 soak (#370, `torture.py --only soak`) adds replication roles; a
//! standby is a directory as well, `<dir>/main.zova` its path:
//!   enable DIR | remint DIR | vacuum DIR | status DIR
//!   bind-one DIR SEED            bind one store more (at most 30)
//!   unbind-to DIR N SEED         unbind random stores until N are bound
//!   limits DIR POLICY COPYLAG RETENTION      policy and limits, in bytes
//!   producer DIR CUTMS           the producer until killed
//!   export DIR BOOT NAME         bootstrap for standby NAME, registered
//!   standby-create DIR BOOT | promote DIR
//!   ship SRC STAGE NAME          envelopes to STAGE, acknowledgements back;
//!                                exits 3 when NAME expired, 4 when the
//!                                history ended
//!   apply DIR STAGE              receive and apply from STAGE
//!   prepare DIR KEY              leave one prepared transaction
//!   digest DIR                   digest of `t`, to compare a caught-up
//!                                standby with its source
//!   (`reader` also reports a snapshot with fewer rows than an earlier one)
const std = @import("std");
const builtin = @import("builtin");
const zova = @import("zova.zig");
const cwal = @import("cwal/cwal.zig");
const cwal_set = @import("database/cwal_set.zig");
const filesystem = @import("database/filesystem.zig");
const replication = @import("replication.zig");
const os = cwal.os;

const Database = zova.Database;
const c = @import("sqlite.zig").c;
const gpa = std.heap.c_allocator;

extern "c" fn fgets(buf: [*]u8, size: c_int, stream: *std.c.FILE) ?[*]u8;

var out_buf: [4096]u8 = undefined;

fn say(comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.bufPrint(&out_buf, fmt ++ "\n", args) catch return;
    os.append(stdout(), text);
}

/// Standard output, as the OS layer takes it.
fn stdout() c_int {
    if (builtin.os.tag != .windows) return 1;
    return @truncate(@as(isize, @bitCast(@intFromPtr(std.os.windows.peb().ProcessParameters.hStdOutput))));
}

fn sleepMs(ms: u64) void {
    os.sleepNs(ms * std.time.ns_per_ms);
}

fn nowMs() u64 {
    return os.monotonicNs() / std.time.ns_per_ms;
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
    while (os.exists(storePath(dir, i))) i += 1;
    return i - 1;
}

/// The membership calls may meet a concurrent change or a busy gate.
fn retriable(err: anyerror) bool {
    return switch (err) {
        error.Busy, error.Locked, error.Conflict, error.BoundStoreNotFound, error.BoundStoreExists, error.Stale => true,
        else => false,
    };
}

/// The default VFS without its syncs, for the rest of this process. `create`
/// ends before the crash a test is about, and its process is never the one
/// that crashes, so its syncs prove nothing: 5,000 for a set of 30 files,
/// two minutes on a Windows runner (#305).
const NoSync = struct {
    var vfs: c.sqlite3_vfs = undefined;
    var base: *c.sqlite3_vfs = undefined;
    /// The methods of the base VFS's files, which it picks per file, and the
    /// same ones without a sync.
    var from: [4]?*const c.sqlite3_io_methods = @splat(null);
    var to: [4]c.sqlite3_io_methods = undefined;

    /// Before the first open: the CWAL VFS copies the one it finds then, by
    /// a name that this one keeps.
    fn install() !void {
        base = c.sqlite3_vfs_find(null) orelse return error.NoVfs;
        vfs = base.*;
        vfs.pNext = null;
        vfs.xOpen = open;
        vfs.xDelete = delete;
        if (c.sqlite3_vfs_register(&vfs, 1) != c.SQLITE_OK) return error.NoVfs;
    }

    fn open(_: ?*c.sqlite3_vfs, name: [*c]const u8, file: ?*c.sqlite3_file, flags: c_int, out_flags: [*c]c_int) callconv(.c) c_int {
        const rc = base.xOpen.?(base, name, file, flags, out_flags);
        const methods: *const c.sqlite3_io_methods = file.?.pMethods orelse return rc;
        for (&from, &to) |*known, *without| {
            if (known.* == null) {
                known.* = methods;
                without.* = methods.*;
                without.xSync = sync;
            }
            if (known.* == methods) {
                file.?.pMethods = without;
                break;
            }
        }
        return rc;
    }

    fn sync(_: ?*c.sqlite3_file, _: c_int) callconv(.c) c_int {
        return c.SQLITE_OK;
    }

    fn delete(_: ?*c.sqlite3_vfs, name: [*c]const u8, _: c_int) callconv(.c) c_int {
        return base.xDelete.?(base, name, 0);
    }
};

fn create(dir: []const u8, stores: usize, bound: usize, split: bool) !void {
    try NoSync.install();
    for (1..stores + 1) |i| try zova.createVectorStore(storePath(dir, i));
    var db = try Database.create(mainPath(dir));
    defer db.deinit();
    if (db.commitProtocol() != .cwal) return error.NotCwal;
    try db.sqlite_db.exec("create table t(k text primary key, s text not null)");
    if (split) {
        // The split's target file is created by the split itself.
        for (1..stores + 1) |i| os.unlink(storePath(dir, i)) catch {};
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

fn writer(dir: []const u8, tag: []const u8, seed: u64, count: usize, pause_ms: u64) !void {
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
    // A set that starts with bound stores has no collection in main.
    var had_stores = false;
    while (k < count) {
        boundNames(&db, &names) catch |err| {
            if (!retriable(err)) return err;
            continue;
        };
        // Two churners can unbind the last two stores at the same time: wait
        // until one is bound again.
        if (names.items.len != 0) had_stores = true else if (had_stores) continue;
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
            if (os.getenv("MEMB_DEBUG") != null) say("retry {s} {s}", .{ key, @errorName(err) });
            continue;
        };
        say("ack {s}", .{key});
        k += 1;
        if (pause_ms > 0) sleepMs(pause_ms);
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
    var stepbacks: usize = 0;
    var most_rows: usize = 0;
    while (nowMs() < end) {
        // db.begin: on a read-only handle a raw SQL BEGIN does not take
        // the coordinated snapshot of every member.
        db.begin() catch |err| {
            if (!retriable(err)) return err;
            retried += 1;
            continue;
        };
        const rows = checkSnapshot(&db, &mixed, false) catch |err| {
            db.rollback() catch {};
            if (!retriable(err)) return err;
            retried += 1;
            continue;
        };
        try db.commit();
        reads += 1;
        // Rows are never deleted: a snapshot with fewer than an earlier
        // one went back (P-R2 on a standby).
        if (rows < most_rows) {
            say("stepback {d} after {d}", .{ rows, most_rows });
            stepbacks += 1;
        }
        most_rows = @max(most_rows, rows);
    }
    say("reads {d} mixed {d} retried {d} stepbacks {d} rows {d}", .{ reads, mixed, retried, stepbacks, most_rows });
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
        os.unlink(storePath(dir, i)) catch {};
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
            if (os.getenv("MEMB_DEBUG") != null) say("retry {s} {s} {s}", .{ if (bound) "unbind" else "bind", name, @errorName(err) });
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
    os.unlink(probe_main) catch {};
    var probe = try Database.create(probe_main);
    defer {
        probe.deinit();
        os.unlink(probe_main) catch {};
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

/// The files of stores `s1` to `sN` (S4 soak). On a set `create` made they
/// are `<dir>/s<i>.zova`; a promoted set has them under
/// `main.zova-stores/`, so `<dir>/stores` keeps each one's path as seen
/// while it was bound, for `bind-one` to bind it again.
const StoreFiles = struct {
    paths: std.ArrayList(?[:0]u8) = .empty,

    fn load(db: *Database, dir: []const u8) !StoreFiles {
        var files: StoreFiles = .{};
        errdefer files.deinit();
        if (try readWhole(pathZ("{s}/stores", .{dir}))) |bytes| {
            defer gpa.free(bytes);
            var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
            while (lines.next()) |line| {
                const space = std.mem.indexOfScalar(u8, line, ' ') orelse return error.BadStoreFiles;
                try files.set(try std.fmt.parseInt(usize, line[0..space], 10), line[space + 1 ..]);
            }
        }
        var list = try db.listStores(gpa);
        defer list.deinit(gpa);
        for (list.items) |*row| {
            if (row.kind != .vector or !std.mem.startsWith(u8, row.name, "s")) continue;
            const i = std.fmt.parseInt(usize, row.name[1..], 10) catch continue;
            try files.set(i, row.path);
        }
        var i: usize = 1;
        while (os.exists(storePath(dir, i))) : (i += 1) {
            if (files.path(i) == null) try files.set(i, storePath(dir, i));
        }
        return files;
    }

    fn save(files: *const StoreFiles, dir: []const u8) !void {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        for (files.paths.items, 1..) |p, n| if (p) |file| try text.print(gpa, "{d} {s}\n", .{ n, file });
        try writeWhole(pathZ("{s}/stores", .{dir}), text.items);
    }

    fn set(files: *StoreFiles, i: usize, file: []const u8) !void {
        if (i == 0) return error.BadStoreFiles;
        while (files.paths.items.len < i) try files.paths.append(gpa, null);
        // `file` may be the path held now.
        const copy = try gpa.dupeSentinel(u8, file, 0);
        if (files.paths.items[i - 1]) |old| gpa.free(old);
        files.paths.items[i - 1] = copy;
    }

    fn path(files: *const StoreFiles, i: usize) ?[:0]const u8 {
        return if (i == 0 or i > files.paths.items.len) null else files.paths.items[i - 1];
    }

    fn count(files: *const StoreFiles) usize {
        return files.paths.items.len;
    }

    fn deinit(files: *StoreFiles) void {
        for (files.paths.items) |p| if (p) |file| gpa.free(file);
        files.paths.deinit(gpa);
    }
};

/// At most this many stores are bound (Gate S scale, D14).
const max_stores = 30;

/// `bind-one DIR SEED`: bind one store that is not bound, which a set with
/// replication enabled allows (it unbinds none): a file of `StoreFiles`
/// this node has, else a new store. A new store gets collection `c`
/// through a scratch set first, so no writer finds it without one.
fn bindOne(dir: []const u8, seed: u64) !void {
    var db = try openRetry(mainPath(dir));
    defer db.deinit();
    var files = try StoreFiles.load(&db, dir);
    defer files.deinit();
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    try boundNames(&db, &names);
    if (names.items.len >= max_stores) {
        say("full {d}", .{names.items.len});
        return;
    }
    var free: std.ArrayList(usize) = .empty;
    defer free.deinit(gpa);
    var name_buf: [16]u8 = undefined;
    for (1..files.count() + 2) |i| {
        const name = storeName(&name_buf, i);
        var bound = false;
        for (names.items) |n| bound = bound or std.mem.eql(u8, n, name);
        if (!bound) try free.append(gpa, i);
    }
    var rng = std.Random.DefaultPrng.init(seed);
    const i = free.items[rng.random().uintLessThan(usize, free.items.len)];
    const file: [:0]const u8 = if (files.path(i)) |p| (if (os.exists(p)) p else null) orelse storePath(dir, i) else storePath(dir, i);
    if (!os.exists(file)) try newStore(dir, file);
    const name = storeName(&name_buf, i);
    const end = nowMs() + 60_000;
    while (true) break db.bindNamedStore(.vector, name, file) catch |err| {
        if ((!retriable(err) and err != error.MemberOwned) or nowMs() > end) return err;
        sleepMs(10);
        continue;
    };
    try files.set(i, file);
    try files.save(dir);
    say("ack bind {s}", .{name});
}

/// A new vector store at `file` with collection `c`, made in a scratch set
/// and unbound from it again.
fn newStore(dir: []const u8, file: [:0]const u8) !void {
    try zova.createVectorStore(file);
    var scratch_buf: [1024]u8 = undefined;
    const scratch = try std.fmt.bufPrintSentinel(&scratch_buf, "{s}/scratch.zova", .{dir}, 0);
    os.unlink(scratch) catch {};
    var db = try Database.create(scratch);
    defer {
        db.deinit();
        os.unlink(scratch) catch {};
    }
    try db.bindNamedStore(.vector, "n", file);
    const view = try (try db.storeView(.vector, "n")).vectors();
    try view.createVectorCollection("c", .{ .dimensions = 2, .metric = .l2 });
    try db.unbindNamedStore(.vector, "n");
}

/// `unbind-to DIR N SEED`: unbind random stores until N are bound; on a
/// set without replication (a promoted one, before its enable).
fn unbindTo(dir: []const u8, n: usize, seed: u64) !void {
    var db = try openRetry(mainPath(dir));
    defer db.deinit();
    var files = try StoreFiles.load(&db, dir);
    defer files.deinit();
    try files.save(dir);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| gpa.free(name);
        names.deinit(gpa);
    }
    var rng = std.Random.DefaultPrng.init(seed);
    var unbound: usize = 0;
    while (true) {
        try boundNames(&db, &names);
        if (names.items.len <= n) break;
        const name = names.items[rng.random().uintLessThan(usize, names.items.len)];
        const end = nowMs() + 60_000;
        while (true) break db.unbindNamedStore(.vector, name) catch |err| {
            if ((!retriable(err) and err != error.MemberOwned) or nowMs() > end) return err;
            sleepMs(10);
            continue;
        };
        unbound += 1;
    }
    say("unbound {d}", .{unbound});
}

// -- S4 soak (#370): replication roles ------------------------------------------
//
// A node is a directory whose set is `<dir>/main.zova`, as above: the source,
// or a standby (`standby-create`), which `promote` turns into a source. The
// shipper and the applier of one standby share a staging directory: the
// shipper writes envelope k as `e<k>`, the applier writes its positions to
// `ack`, both by a rename, so a kill of either leaves whole files.

/// How many envelopes the shipper writes ahead of the applier's last
/// acknowledged receipt.
const ship_window = 64;

fn openRetry(path: [:0]const u8) !Database {
    const end = nowMs() + 60_000;
    while (true) return Database.open(path) catch |err| {
        if (!retriable(err) or nowMs() > end) return err;
        sleepMs(5);
        continue;
    };
}

fn readWhole(path: [:0]const u8) !?[]u8 {
    const fd = os.open(path, .{}) catch return null;
    defer os.close(fd);
    const bytes = try gpa.alloc(u8, @intCast(os.fileSize(fd) orelse return error.ReadFailed));
    errdefer gpa.free(bytes);
    var at: usize = 0;
    while (at < bytes.len) {
        const n = os.pread(fd, bytes[at..].ptr, bytes.len - at, at);
        if (n <= 0) return error.ReadFailed;
        at += @intCast(n);
    }
    return bytes;
}

/// Write `path` whole: a temporary file, then a rename over `path`.
fn writeWhole(path: [:0]const u8, bytes: []const u8) !void {
    var tmp_buf: [1024]u8 = undefined;
    const tmp = try std.fmt.bufPrintSentinel(&tmp_buf, "{s}.tmp", .{path}, 0);
    {
        const fd = os.open(tmp, .{ .access = .write, .create = true, .truncate = true }) catch return error.WriteFailed;
        defer os.close(fd);
        var at: usize = 0;
        while (at < bytes.len) {
            const n = os.pwrite(fd, bytes[at..].ptr, bytes.len - at, at);
            if (n <= 0) return error.WriteFailed;
            at += @intCast(n);
        }
    }
    os.rename(tmp, path) catch return error.WriteFailed;
}

fn envelopePath(stage: []const u8, k: u64) [:0]const u8 {
    return pathZ("{s}/e{d}", .{ stage, k });
}

/// The positions in `<stage>/ack`: `<history> <received k> <applied k>`.
fn readAck(stage: []const u8) !?replication.Positions {
    const bytes = (try readWhole(pathZ("{s}/ack", .{stage}))) orelse return null;
    defer gpa.free(bytes);
    var it = std.mem.tokenizeAny(u8, bytes, " \n");
    var history: replication.HistoryId = undefined;
    _ = try std.fmt.hexToBytes(&history, it.next() orelse return error.BadAck);
    const received = try std.fmt.parseInt(u64, it.next() orelse return error.BadAck, 10);
    const applied = try std.fmt.parseInt(u64, it.next() orelse return error.BadAck, 10);
    return .{ .received = .{ .history_id = history, .k = received }, .applied = .{ .history_id = history, .k = applied } };
}

fn writeAck(stage: []const u8, p: replication.Positions) !void {
    var buf: [128]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{s} {d} {d}\n", .{ std.fmt.bytesToHex(p.received.history_id, .lower), p.received.k, p.applied.k });
    try writeWhole(pathZ("{s}/ack", .{stage}), text);
}

fn samePositions(x: replication.Positions, y: replication.Positions) bool {
    return std.mem.eql(u8, &x.received.history_id, &y.received.history_id) and x.received.k == y.received.k and x.applied.k == y.applied.k;
}

/// The end of a history for this standby: exit 3 when it expired, 4 when
/// the history was invalidated or replaced.
fn historyEnd(err: anyerror) !u8 {
    switch (err) {
        error.ReplicationHistoryUnavailable => {
            say("expired", .{});
            return 3;
        },
        error.ReplicationHistoryInvalidated, error.ReplicationHistoryDiscontinuity, error.ReplicationHistoryMismatch => {
            say("invalidated {s}", .{@errorName(err)});
            return 4;
        },
        else => return err,
    }
}

/// `enable DIR`: enable replication (the set alone).
fn enableCmd(dir: []const u8) !void {
    var db = try openRetry(mainPath(dir));
    defer db.deinit();
    if (!db.replicationEnabled()) try db.enableReplication(.{});
    say("enabled", .{});
}

/// `limits DIR POLICY COPYLAG RETENTION`: the policy and both limits, in
/// bytes (0: the default).
fn limits(dir: []const u8, policy: []const u8, copy_lag: u64, retention: u64) !void {
    var db = try openRetry(mainPath(dir));
    defer db.deinit();
    const p = std.meta.stringToEnum(Database.ReplicationPolicy, policy) orelse return error.Usage;
    try db.setReplicationOptions(.{ .policy = p, .copy_lag_limit_bytes = copy_lag, .retention_limit_bytes = retention });
    say("limits {s} {d} {d}", .{ policy, copy_lag, retention });
}

/// `producer DIR CUTMS`: the set's producer until killed or the history
/// ends (`error producer <reason>`).
fn produce(dir: []const u8, cut_ms: u32) !void {
    var producer = while (true) break replication.Producer.open(mainPath(dir), .{ .min_cut_interval_ms = cut_ms }) catch |err| {
        if (!retriable(err)) return err;
        sleepMs(10);
        continue;
    };
    defer producer.close();
    say("producing", .{});
    try producer.run();
}

/// `export DIR BOOT NAME`: a bootstrap for standby NAME, registered for
/// retention at its cut (a former registration of NAME is forgotten).
fn exportTo(dir: []const u8, boot: []const u8, name: []const u8) !void {
    var db = try openRetry(mainPath(dir));
    defer db.deinit();
    try db.forgetStandby(name);
    const end = nowMs() + 60_000;
    const p = while (true) break db.exportBootstrap(boot, name) catch |err| {
        if (!retriable(err) or nowMs() > end) return err;
        sleepMs(10);
        continue;
    };
    say("exported {d}", .{p.k});
}

/// `standby-create DIR BOOT`.
fn standbyCreate(dir: []const u8, boot: []const u8) !void {
    try replication.Standby.create(mainPath(dir), boot);
    say("created", .{});
}

/// `ship SRC STAGE NAME`: acknowledge the applier's positions for standby
/// NAME at the source (again every second, so a standby that stopped
/// still learns it expired), and write the envelopes after its receipt
/// to STAGE, at most `ship_window` ahead. Exits 3 or 4 at the history's
/// end for NAME (`historyEnd`).
fn ship(src: []const u8, stage: []const u8, name: []const u8) !u8 {
    var db = try openRetry(mainPath(src));
    defer db.deinit();
    var next: u64 = 0;
    var acked: ?replication.Positions = null;
    var acked_ms: u64 = 0;
    while (true) {
        const ack = (try readAck(stage)) orelse {
            sleepMs(5);
            continue;
        };
        if (acked == null or !samePositions(acked.?, ack) or nowMs() - acked_ms >= 1000) {
            if (db.acknowledge(name, ack.received, ack.applied)) |_| {
                acked = ack;
                acked_ms = nowMs();
            } else |err| if (!retriable(err)) return historyEnd(err);
        }
        next = @max(next, ack.received.k + 1);
        const position = db.historyPosition() catch |err| return historyEnd(err);
        if (!std.mem.eql(u8, &position.history_id, &ack.received.history_id)) return historyEnd(error.ReplicationHistoryMismatch);
        var shipped = false;
        while (next <= position.k and next <= ack.received.k + ship_window) : (next += 1) {
            const bytes = db.readEnvelope(gpa, position.history_id, next) catch |err| {
                if (err == error.ReplicationEnvelopeNotReady or retriable(err)) break;
                return historyEnd(err);
            };
            defer gpa.free(bytes);
            try writeWhole(envelopePath(stage, next), bytes);
            shipped = true;
        }
        if (!shipped) sleepMs(2);
    }
}

/// `apply DIR STAGE`: the standby's receive-and-apply loop, from STAGE in
/// order; its positions go to `<STAGE>/ack` after every change.
fn applyLoop(dir: []const u8, stage: []const u8) !void {
    var standby = while (true) break replication.Standby.open(gpa, mainPath(dir)) catch |err| {
        if (!retriable(err)) return err;
        sleepMs(10);
        continue;
    };
    defer standby.close();
    var written: ?replication.Positions = null;
    var cleaned_ms: u64 = 0;
    while (true) {
        var worked = false;
        const received = standby.positions().received.k;
        const path = envelopePath(stage, received + 1);
        if (try readWhole(path)) |bytes| {
            defer gpa.free(bytes);
            try standby.receive(bytes);
            os.unlink(path) catch {};
            worked = true;
        }
        const p = standby.positions();
        if (p.applied.k < p.received.k) {
            _ = try standby.apply(0);
            worked = true;
        }
        const now = standby.positions();
        if (written == null or !samePositions(written.?, now)) {
            try writeAck(stage, now);
            written = now;
        }
        // Envelopes the shipper wrote again after their receipt.
        if (nowMs() - cleaned_ms > 10_000) {
            var k = now.received.k;
            while (k > 0 and k + 2 * ship_window > now.received.k) : (k -= 1) os.unlink(envelopePath(stage, k)) catch {};
            cleaned_ms = nowMs();
        }
        if (!worked) sleepMs(2);
    }
}

/// `promote DIR`: promote the standby (no reader may have it open).
fn promote(dir: []const u8) !void {
    const end = nowMs() + 60_000;
    while (true) {
        var standby = try replication.Standby.open(gpa, mainPath(dir));
        const p = standby.promote() catch |err| {
            if (!retriable(err) or nowMs() > end) return err;
            sleepMs(10);
            continue;
        };
        say("promoted {d}", .{p.k});
        return;
    }
}

/// `remint DIR`: a new history (the set alone).
fn remint(dir: []const u8) !void {
    var db = try openRetry(mainPath(dir));
    defer db.deinit();
    try db.remintHistory();
    say("reminted", .{});
}

/// `vacuum DIR`: VACUUM main.
fn vacuum(dir: []const u8) !void {
    var db = try openRetry(mainPath(dir));
    defer db.deinit();
    const end = nowMs() + 60_000;
    while (true) break db.vacuum() catch |err| {
        if (!retriable(err) or nowMs() > end) return err;
        sleepMs(10);
        continue;
    };
    say("vacuumed", .{});
}

/// `status DIR`: the source's replication status, one line.
fn status(dir: []const u8) !void {
    var db = try openRetry(mainPath(dir));
    defer db.deinit();
    const st = try db.replicationStatus(gpa);
    say("status k={d} lag={d} retained={d} invalidated={d} reason={s} producer={d} history={s}", .{ st.last_k, st.copy_lag_bytes, st.retained_bytes, @intFromBool(st.invalidated), @tagName(st.invalidation_reason), @intFromBool(st.producer_running), std.fmt.bytesToHex(st.history_id, .lower) });
}

/// `prepare DIR KEY`: one transaction over main and a bound store,
/// prepared and left open; prints `prepared KEY`.
fn prepareOne(dir: []const u8, key: []const u8) !void {
    var db = try openRetry(mainPath(dir));
    defer db.deinit();
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    try boundNames(&db, &names);
    if (names.items.len == 0) return error.NoStoreBound;
    const store = names.items[0];
    const end = nowMs() + 60_000;
    while (true) {
        prepareTxn(&db, key, store) catch |err| {
            db.rollback() catch {};
            if (!retriable(err) or nowMs() > end) return err;
            sleepMs(10);
            continue;
        };
        break;
    }
    say("prepared {s}", .{key});
}

fn prepareTxn(db: *Database, key: []const u8, store: []const u8) !void {
    try db.beginPreparable(.{ .writes = &.{ .main, .{ .store = .{ .kind = .vector, .name = store } } } });
    var stmt = try db.sqlite_db.prepare("insert into t values (?1, ?2)");
    defer stmt.deinit();
    try stmt.bindText(1, key);
    try stmt.bindText(2, store);
    _ = try stmt.step();
    const values: [2]f32 = .{ 1, @floatFromInt(key.len) };
    const view = try (try db.storeView(.vector, store)).vectors();
    try view.putVector("c", key, .{ .f32 = &values });
    _ = try db.prepareTransaction(xidOf(key));
}

/// `digest DIR`: a digest of `t` and its pairs, read-only, so a caught-up
/// standby and its source print the same line.
fn digest(dir: []const u8) !void {
    var db = try Database.openWithOptions(mainPath(dir), .{ .read_only = true });
    defer db.deinit();
    try db.begin();
    defer db.rollback() catch {};
    var hash = std.hash.Wyhash.init(0);
    var stmt = try db.sqlite_db.prepare("select k, s from t order by k");
    defer stmt.deinit();
    var rows: usize = 0;
    while (try stmt.step() == .row) : (rows += 1) {
        hash.update(stmt.columnText(0));
        hash.update(&.{0});
        hash.update(stmt.columnText(1));
        hash.update(&.{0});
    }
    var mixed: usize = 0;
    _ = try checkSnapshot(&db, &mixed, false);
    say("digest {x} rows {d} mixed {d}", .{ hash.final(), rows, mixed });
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
        try writer(dir, try arg(args, 3), try int(args, 4), try int(args, 5), if (args.len > 6) try int(args, 6) else 0);
    } else if (std.mem.eql(u8, cmd, "prep-writer")) {
        try prepWriter(dir, try int(args, 3));
    } else if (std.mem.eql(u8, cmd, "reader")) {
        try reader(dir, try int(args, 3));
    } else if (std.mem.eql(u8, cmd, "bind") or std.mem.eql(u8, cmd, "unbind") or std.mem.eql(u8, cmd, "split")) {
        try member(dir, cmd, try int(args, 3));
    } else if (std.mem.eql(u8, cmd, "churn")) {
        try churn(dir, try int(args, 3), try int(args, 4));
    } else if (std.mem.eql(u8, cmd, "bind-one")) {
        try bindOne(dir, try int(args, 3));
    } else if (std.mem.eql(u8, cmd, "unbind-to")) {
        try unbindTo(dir, try int(args, 3), try int(args, 4));
    } else if (std.mem.eql(u8, cmd, "enable")) {
        try enableCmd(dir);
    } else if (std.mem.eql(u8, cmd, "limits")) {
        try limits(dir, try arg(args, 3), try int(args, 4), try int(args, 5));
    } else if (std.mem.eql(u8, cmd, "producer")) {
        try produce(dir, @intCast(try int(args, 3)));
    } else if (std.mem.eql(u8, cmd, "export")) {
        try exportTo(dir, try arg(args, 3), try arg(args, 4));
    } else if (std.mem.eql(u8, cmd, "standby-create")) {
        try standbyCreate(dir, try arg(args, 3));
    } else if (std.mem.eql(u8, cmd, "ship")) {
        const code = try ship(dir, try arg(args, 3), try arg(args, 4));
        std.process.exit(code);
    } else if (std.mem.eql(u8, cmd, "apply")) {
        try applyLoop(dir, try arg(args, 3));
    } else if (std.mem.eql(u8, cmd, "promote")) {
        try promote(dir);
    } else if (std.mem.eql(u8, cmd, "remint")) {
        try remint(dir);
    } else if (std.mem.eql(u8, cmd, "vacuum")) {
        try vacuum(dir);
    } else if (std.mem.eql(u8, cmd, "status")) {
        try status(dir);
    } else if (std.mem.eql(u8, cmd, "prepare")) {
        try prepareOne(dir, try arg(args, 3));
    } else if (std.mem.eql(u8, cmd, "digest")) {
        try digest(dir);
    } else if (std.mem.eql(u8, cmd, "check")) {
        const code = try check(dir, if (args.len > 3) args[3] else null);
        if (code != 0) std.process.exit(code);
    } else return error.Usage;
}
