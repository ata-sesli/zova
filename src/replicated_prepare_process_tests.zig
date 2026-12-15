//! Replicated prepared transactions end to end, every role a process of its
//! own (#369 Gate A, prepare rows): a source whose writer takes a
//! coordinator's commands, its producer, a shipper, and the real applier
//! (`replication.Standby`) behind a socket. The coordinator is the test. It
//! keeps the contract (docs/concurrency.md, C1 to C5): a vote counts once the
//! standby received the prepare's token, the decision is logged before it is
//! sent, and an id is forgotten once the standby received the resolution's
//! token. Processes are killed throughout. Then the source dies with a
//! prepare open on every held member, the standby is promoted, some prepares
//! resolve there, and replication is enabled over the rest, twice.

const std = @import("std");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const replication = @import("replication.zig");
const fx = @import("replication_export_tests.zig");
const set_fx = @import("replicated_prepare_reenable_tests.zig");

const Database = zova.Database;
const Xid = zova.PreparedXid;
const c = std.c;
const a = testing.allocator;

const standby_name = "standby";
/// How long anything may take: bounded by time, since a commit on a slow
/// disk takes tens of milliseconds.
const limit_ms = 60_000;

fn nowMs() u64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
}

fn sleepMs(ms: u64) void {
    _ = c.nanosleep(&.{ .sec = @intCast(ms / 1000), .nsec = @intCast(ms % 1000 * std.time.ns_per_ms) }, null);
}

// -- Pipes ---------------------------------------------------------------------

/// False at the peer's end (it closed or died).
fn writeAll(fd: c_int, bytes: []const u8) bool {
    var rest = bytes;
    while (rest.len != 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n <= 0) return false;
        rest = rest[@intCast(n)..];
    }
    return true;
}

fn readAll(fd: c_int, bytes: []u8) bool {
    var rest = bytes;
    while (rest.len != 0) {
        const n = c.read(fd, rest.ptr, rest.len);
        if (n <= 0) return false;
        rest = rest[@intCast(n)..];
    }
    return true;
}

fn send(fd: c_int, value: anytype) bool {
    return writeAll(fd, std.mem.asBytes(value));
}

fn receive(fd: c_int, value: anytype) bool {
    return readAll(fd, std.mem.asBytes(value));
}

fn ignoreSigpipe() void {
    const action: c.Sigaction = .{ .handler = .{ .handler = c.SIG.IGN }, .mask = std.mem.zeroes(c.sigset_t), .flags = 0 };
    _ = c.sigaction(.PIPE, &action, null);
}

// -- The transactions ------------------------------------------------------------

/// The members a transaction writes. Each kind has at most one prepare open,
/// since a prepare holds what it writes.
const Kind = enum(u32) { one, two, main };
const kinds = std.enums.values(Kind);

/// Sequence 0 is the prepare the set was made with, before its history.
fn keyOf(buffer: []u8, seq: u32) ![]const u8 {
    return if (seq == 0) "prepared" else std.fmt.bufPrint(buffer, "p{d}", .{seq});
}

const main_value = 100;

fn writeKind(db: *Database, kind: Kind, seq: u32) !void {
    var buffer: [16]u8 = undefined;
    const key = try keyOf(&buffer, seq);
    switch (kind) {
        .one => try set_fx.put(db, .a, key),
        .two => {
            try set_fx.put(db, .b, key);
            try set_fx.put(db, .c, key);
        },
        .main => {
            var sql: [64]u8 = undefined;
            try db.exec(try std.fmt.bufPrintSentinel(&sql, "insert into t values ({d})", .{main_value + seq}, 0));
        },
    }
}

/// Whether transaction `seq` is visible; its two stores agree.
fn visible(db: *Database, kind: Kind, seq: u32) !bool {
    var buffer: [16]u8 = undefined;
    const key = try keyOf(&buffer, seq);
    switch (kind) {
        .one => return set_fx.has(db, .a, key),
        .two => {
            const b = try set_fx.has(db, .b, key);
            try testing.expectEqual(b, try set_fx.has(db, .c, key));
            return b;
        },
        .main => {
            const n = try set_fx.count(db, main_value + seq);
            try testing.expect(n == 0 or n == 1);
            return n == 1;
        },
    }
}

fn prepare(db: *Database, kind: Kind, seq: u32, xid: Xid) !void {
    const writes: []const zova.PreparedMember = switch (kind) {
        .one => &.{set_fx.member(.a)},
        .two => &.{ set_fx.member(.b), set_fx.member(.c) },
        .main => &.{.main},
    };
    try db.beginPreparable(.{ .writes = writes });
    writeKind(db, kind, seq) catch |err| {
        db.rollback() catch {};
        return err;
    };
    _ = try db.prepareTransaction(xid);
}

// -- The source's writer -----------------------------------------------------------

const Command = extern struct {
    op: enum(u32) { prepare, resolve, forget, outcome, local },
    kind: Kind = .one,
    seq: u32 = 0,
    commit: u32 = 0,
    xid: Xid = @splat(0),
};

const Reply = extern struct {
    outcome: zova.PreparedOutcome = .unknown,
    replicated: u32 = 0,
    /// A cut that contains the operation.
    history: [16]u8 = @splat(0),
    k: u64 = 0,
};

/// A token for whatever finished before the call, also for an operation an
/// earlier process finished: the open set of the last cut is the holds' and
/// no token is owed, so the next commit token covers it. The producer runs.
fn settledToken(db: *Database, reply: *Reply) !void {
    const conn = db.cwal_conn.?;
    if (!db.replicationEnabled()) return;
    const deadline = nowMs() + limit_ms;
    while (try cwal_set.replicationCutOwed(conn)) {
        if (nowMs() > deadline) return error.CutStillOwed;
        sleepMs(1);
    }
    const token = try db.commitToken();
    reply.* = .{ .outcome = reply.outcome, .replicated = 1, .history = token.history_id, .k = token.k };
}

fn run(db: *Database, command: *const Command) !Reply {
    const conn = db.cwal_conn.?;
    var reply: Reply = .{};
    switch (command.op) {
        .prepare => {
            try prepare(db, command.kind, command.seq, command.xid);
            reply.outcome = .prepared;
            const token = cwal_set.preparedToken(conn);
            if (db.replicationEnabled()) reply = .{ .outcome = .prepared, .replicated = 1, .history = token.history_id, .k = token.k };
        },
        .resolve => {
            const r = try db.resolvePrepared(command.xid, if (command.commit == 1) .commit else .abort);
            reply.outcome = r.outcome;
            const token = cwal_set.resolvedToken(conn);
            if (r.recorded and db.replicationEnabled()) {
                reply = .{ .outcome = r.outcome, .replicated = 1, .history = token.history_id, .k = token.k };
            } else try settledToken(db, &reply);
        },
        .forget => _ = try db.forgetPrepared(command.xid),
        .outcome => {
            reply.outcome = try db.preparedOutcome(command.xid);
            try settledToken(db, &reply);
        },
        .local => {
            var buffer: [16]u8 = undefined;
            try set_fx.put(db, .d, try std.fmt.bufPrint(&buffer, "d{d}", .{command.seq}));
        },
    }
    return reply;
}

fn retry(deadline: u64, err: anyerror) !void {
    if (err != error.Busy and err != error.Conflict) return err;
    if (nowMs() > deadline) return error.StillBusy;
    sleepMs(1);
}

fn openRetry(path: [:0]const u8) !Database {
    const deadline = nowMs() + limit_ms;
    while (true) return fx.open(path) catch |err| {
        try retry(deadline, err);
        continue;
    };
}

fn writer(path: [:0]const u8, control: c_int) !void {
    var db = try openRetry(path);
    defer db.deinit();
    var command: Command = undefined;
    while (receive(control, &command)) {
        const deadline = nowMs() + limit_ms;
        const reply = while (true) break run(&db, &command) catch |err| {
            try retry(deadline, err);
            continue;
        };
        if (!send(control, &reply)) return;
    }
}

// -- Producer, shipper and applier -----------------------------------------------

fn produce(path: [:0]const u8) !void {
    const deadline = nowMs() + limit_ms;
    var producer = while (true) break replication.Producer.open(path, .{ .min_cut_interval_ms = 2 }) catch |err| {
        try retry(deadline, err);
        continue;
    };
    try producer.run();
}

const Ack = extern struct { history: [16]u8, received: u64, applied: u64 };

fn ackOf(standby: *const replication.Standby) Ack {
    const p = standby.positions();
    return .{ .history = p.received.history_id, .received = p.received.k, .applied = p.applied.k };
}

/// Send the history's envelopes over `address` from where the applier is,
/// and record its acknowledgements at the source.
fn ship(path: [:0]const u8, address: *const c.sockaddr.un) !void {
    ignoreSigpipe();
    var db = try openRetry(path);
    defer db.deinit();
    while (true) {
        const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
        if (fd < 0) return error.Socket;
        defer _ = c.close(fd);
        if (c.connect(fd, @ptrCast(address), @sizeOf(c.sockaddr.un)) != 0) {
            sleepMs(1);
            continue;
        }
        var ack: Ack = undefined;
        while (receive(fd, &ack)) {
            // The applier acknowledges what it received, then what it
            // applied: ship after the second.
            const at: replication.Position = .{ .history_id = ack.history, .k = ack.received };
            const deadline = nowMs() + limit_ms;
            while (db.acknowledge(standby_name, at, .{ .history_id = ack.history, .k = ack.applied })) |_| break else |err| try retry(deadline, err);
            if (ack.applied != ack.received) continue;
            const position = while (true) {
                const p = try db.historyPosition();
                if (p.k > ack.received) break p;
                sleepMs(1);
            };
            const bytes = try db.readEnvelope(std.heap.c_allocator, position.history_id, ack.received + 1);
            defer std.heap.c_allocator.free(bytes);
            const len: u64 = bytes.len;
            if (!send(fd, &len) or !writeAll(fd, bytes)) break;
        }
    }
}

fn applyFrom(path: [:0]const u8, listener: c_int) !void {
    ignoreSigpipe();
    var standby = try replication.Standby.open(std.heap.c_allocator, path);
    defer standby.close();
    while (true) {
        const fd = c.accept(listener, null, null);
        if (fd < 0) return error.Accept;
        defer _ = c.close(fd);
        _ = try standby.apply(0);
        if (!send(fd, &ackOf(&standby))) continue;
        var len: u64 = undefined;
        while (receive(fd, &len)) {
            const bytes = try std.heap.c_allocator.alloc(u8, @intCast(len));
            defer std.heap.c_allocator.free(bytes);
            if (!readAll(fd, bytes)) break;
            try standby.receive(bytes);
            if (!send(fd, &ackOf(&standby))) break;
            _ = try standby.apply(0);
            if (!send(fd, &ackOf(&standby))) break;
        }
    }
}

// -- The coordinator ---------------------------------------------------------------

const Transaction = struct {
    xid: Xid,
    kind: Kind,
    seq: u32,
    /// The coordinator's log: set before any participant hears of it.
    decision: ?bool = null,
    forgotten: bool = false,
};

const Counts = struct { prepared: usize = 0, resolved: usize = 0, forgotten: usize = 0, writer_kills: usize = 0, other_kills: usize = 0, recovered: usize = 0 };

const Role = enum { writer, producer, shipper, applier };

/// One source and its standby. The coordinator has no handle on either.
const Link = struct {
    source: [:0]const u8,
    standby: [:0]const u8,
    address: c.sockaddr.un,
    listener: c_int,
    control: c_int = -1,
    pids: std.EnumArray(Role, c.pid_t) = .initFill(0),

    fn init(source: [:0]const u8, standby: [:0]const u8, socket_path: []const u8) !Link {
        var address: c.sockaddr.un = std.mem.zeroes(c.sockaddr.un);
        address.family = c.AF.UNIX;
        if (socket_path.len >= address.path.len) return error.NameTooLong;
        @memcpy(address.path[0..socket_path.len], socket_path);
        const listener = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
        if (listener < 0) return error.Socket;
        errdefer _ = c.close(listener);
        if (c.bind(listener, @ptrCast(&address), @sizeOf(c.sockaddr.un)) != 0 or c.listen(listener, 8) != 0) return error.Socket;
        return .{ .source = source, .standby = standby, .address = address, .listener = listener };
    }

    fn deinit(link: *Link) void {
        for (std.enums.values(Role)) |role| link.kill(role);
        _ = c.close(link.listener);
    }

    fn start(link: *Link, role: Role) !void {
        var pair: [2]c_int = undefined;
        if (role == .writer and c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &pair) != 0) return error.Socket;
        const pid = c.fork();
        if (pid < 0) return error.Fork;
        if (pid == 0) {
            if (role == .writer) _ = c.close(pair[0]);
            if (role != .writer and link.control >= 0) _ = c.close(link.control);
            const result = switch (role) {
                .writer => writer(link.source, pair[1]),
                .producer => produce(link.source),
                .shipper => ship(link.source, &link.address),
                .applier => applyFrom(link.standby, link.listener),
            };
            result catch |err| {
                std.debug.print("{t}: {s}\n", .{ role, @errorName(err) });
                c._exit(1);
            };
            c._exit(0);
        }
        if (role == .writer) {
            _ = c.close(pair[1]);
            link.control = pair[0];
        }
        link.pids.set(role, pid);
    }

    fn startAll(link: *Link) !void {
        for (std.enums.values(Role)) |role| try link.start(role);
    }

    fn kill(link: *Link, role: Role) void {
        const pid = link.pids.get(role);
        if (pid == 0) return;
        _ = c.kill(pid, .KILL);
        var status: c_int = 0;
        _ = c.waitpid(pid, &status, 0);
        link.pids.set(role, 0);
        if (role == .writer) {
            _ = c.close(link.control);
            link.control = -1;
        }
    }

    /// No process ends by itself.
    fn expectRunning(link: *Link) !void {
        for (std.enums.values(Role)) |role| {
            const pid = link.pids.get(role);
            if (pid == 0) continue;
            var status: c_int = 0;
            if (c.waitpid(pid, &status, c.W.NOHANG) == 0) continue;
            link.pids.set(role, 0);
            std.debug.print("{t} ended by itself, status {x}\n", .{ role, status });
            return error.ProcessEnded;
        }
    }

    /// Run `command` at the writer.
    fn call(link: *Link, command: *const Command) !Reply {
        var reply: Reply = undefined;
        if (send(link.control, command) and receive(link.control, &reply)) return reply;
        std.debug.print("the writer ended in {t} {t} {d}\n", .{ command.op, command.kind, command.seq });
        try link.expectRunning();
        return error.WriterGone;
    }

    /// C2, C5: the standby received the envelope the token names, read
    /// from its files.
    fn waitReceived(link: *Link, reply: *const Reply) !void {
        try testing.expectEqual(@as(u32, 1), reply.replicated);
        const deadline = nowMs() + limit_ms;
        while (true) {
            const p = (try replication.Standby.readPositions(a, link.standby)) orelse return error.NotAStandby;
            if (!std.mem.eql(u8, &p.received.history_id, &reply.history)) return error.ReplicationHistoryMismatch;
            if (p.received.k >= reply.k) return;
            try link.expectRunning();
            if (nowMs() > deadline) {
                std.debug.print("received {d}, token {d}\n", .{ p.received.k, reply.k });
                return error.NotReceived;
            }
            sleepMs(1);
        }
    }
};

const Coordinator = struct {
    log: std.ArrayList(Transaction) = .empty,
    /// The open transaction of each kind, an index of `log`.
    open: std.EnumArray(Kind, ?usize) = .initFill(null),
    prng: std.Random.DefaultPrng = .init(1),
    seq: u32 = 0,
    local: u32 = 0,
    /// The local commits before each failover, at most one history's each.
    local_ends: [3]u32 = @splat(0),
    counts: Counts = .{},

    fn deinit(co: *Coordinator) void {
        co.log.deinit(a);
    }

    fn chance(co: *Coordinator, one_in: u32) bool {
        return co.prng.random().uintLessThan(u32, one_in) == 0;
    }

    /// Kill one process of the source or the applier and start it again.
    fn disturb(co: *Coordinator, link: *Link) !void {
        if (!co.chance(3)) return;
        const roles = [_]Role{ .producer, .shipper, .applier };
        const role = roles[co.prng.random().uintLessThan(usize, roles.len)];
        link.kill(role);
        try link.start(role);
        co.counts.other_kills += 1;
    }

    /// Run `command`, sometimes killing the writer while it runs; null if
    /// it was killed (it runs again, on the source as the dead one left it).
    fn call(co: *Coordinator, link: *Link, command: *const Command) !?Reply {
        if (!co.chance(4)) return try link.call(command);
        if (!send(link.control, command)) return error.WriterGone;
        sleepMs(co.prng.random().uintLessThan(u64, 12));
        link.kill(.writer);
        try link.start(.writer);
        co.counts.writer_kills += 1;
        return null;
    }

    /// Prepare a new transaction of `kind`. After a death, the participant
    /// says what it has (P6: maybe prepared). Returns once the vote counts.
    fn prepareNext(co: *Coordinator, link: *Link, kind: Kind, wait: bool) !void {
        while (true) {
            co.seq += 1;
            var xid: Xid = @splat(0x36);
            std.mem.writeInt(u32, xid[0..4], co.seq, .little);
            try co.log.append(a, .{ .xid = xid, .kind = kind, .seq = co.seq });
            const i = co.log.items.len - 1;
            const reply = try co.call(link, &.{ .op = .prepare, .kind = kind, .seq = co.seq, .xid = xid }) orelse
                try link.call(&.{ .op = .outcome, .xid = xid });
            if (reply.outcome == .unknown) {
                // Never prepared: a no vote, and the id is not used again.
                co.log.items[i].decision = false;
                co.log.items[i].forgotten = true;
                continue;
            }
            try testing.expectEqual(zova.PreparedOutcome.prepared, reply.outcome);
            if (wait) {
                try co.disturb(link);
                try link.waitReceived(&reply);
            }
            co.open.set(kind, i);
            co.counts.prepared += 1;
            return;
        }
    }

    /// Decide the open transaction of `kind`, in the log first, and resolve
    /// it until a participant answers. C5: forget it only once the standby
    /// received the resolution (`link`: its source replicates).
    fn resolve(co: *Coordinator, link: *Link, kind: Kind, replicated: bool) !void {
        const i = co.open.get(kind) orelse return;
        const t = &co.log.items[i];
        t.decision = !co.chance(3);
        const command: Command = .{ .op = .resolve, .xid = t.xid, .commit = @intFromBool(t.decision.?) };
        const reply = while (true) {
            if (try co.call(link, &command)) |reply| break reply;
            co.counts.recovered += 1;
        };
        try testing.expectEqual(@as(zova.PreparedOutcome, if (t.decision.?) .committed else .aborted), reply.outcome);
        co.open.set(kind, null);
        co.counts.resolved += 1;
        if (!replicated) {
            try testing.expectEqual(@as(u32, 0), reply.replicated);
            return;
        }
        try co.disturb(link);
        try link.waitReceived(&reply);
        if (co.chance(3)) {
            t.forgotten = true;
            while (try co.call(link, &.{ .op = .forget, .xid = t.xid }) == null) {}
            co.counts.forgotten += 1;
        }
    }

    fn writeLocal(co: *Coordinator, link: *Link) !void {
        co.local += 1;
        while (try co.call(link, &.{ .op = .local, .seq = co.local }) == null) {}
    }

    /// `rounds` times: resolve what each kind has open and prepare the next.
    fn rounds(co: *Coordinator, link: *Link, n: usize) !void {
        for (0..n) |_| {
            for (kinds) |kind| {
                try co.resolve(link, kind, true);
                try co.writeLocal(link);
                try co.prepareNext(link, kind, true);
            }
        }
    }

    /// The set at `path` after a failover has exactly the log: every open
    /// transaction prepared and held, every decided one as decided, and the
    /// local commits without a gap.
    fn check(co: *Coordinator, path: [:0]const u8) !void {
        var db = try fx.open(path);
        defer db.deinit();
        var open: usize = 0;
        for (kinds) |kind| if (co.open.get(kind)) |i| {
            open += 1;
            const t = co.log.items[i];
            if (try db.preparedOutcome(t.xid) != .prepared) {
                std.debug.print("{t} {d}: a counted vote was lost\n", .{ kind, t.seq });
                return error.VoteLost;
            }
            db.sqlite_db.setBusyTimeout(0) catch {};
            try testing.expectError(error.Busy, writeKind(&db, kind, 1_000_000));
        };
        const listed = try db.preparedTransactions(a);
        defer a.free(listed);
        try testing.expectEqual(open, listed.len);
        var main_rows: i64 = 0;
        for (co.log.items) |t| {
            const committed = t.decision orelse false;
            if (try visible(&db, t.kind, t.seq) != committed) {
                std.debug.print("{t} {d}: decision {any} not kept\n", .{ t.kind, t.seq, t.decision });
                return error.DecisionNotKept;
            }
            if (committed and t.kind == .main) main_rows += 1;
            const decision = t.decision orelse continue;
            const outcome = try db.preparedOutcome(t.xid);
            if (t.forgotten and outcome == .unknown) continue;
            try testing.expectEqual(@as(zova.PreparedOutcome, if (decision) .committed else .aborted), outcome);
        }
        var stmt = try db.sqlite_db.prepare("select count(*) from t");
        defer stmt.deinit();
        try testing.expect(try stmt.step() == .row);
        try testing.expectEqual(main_rows, stmt.columnInt64(0));
        // A failover may lose the last local commits, whose tokens nobody
        // waited for, but never one before another it kept.
        var gap = false;
        for (1..co.local + 1) |n| {
            for (co.local_ends) |end| if (n == end + 1) {
                gap = false;
            };
            var buffer: [16]u8 = undefined;
            const there = try set_fx.has(&db, .d, try std.fmt.bufPrint(&buffer, "d{d}", .{n}));
            if (there and gap) return error.LocalCommitGap;
            if (!there) gap = true;
        }
        var check_stmt = try db.sqlite_db.prepare("pragma integrity_check");
        defer check_stmt.deinit();
        try testing.expect(try check_stmt.step() == .row);
        try testing.expectEqualStrings("ok", check_stmt.columnText(0));
    }
};

const vote_lost = 2;

/// Run `work` in a process of its own.
fn inProcess(comptime work: anytype, args: anytype) !void {
    const pid = c.fork();
    if (pid < 0) return error.Fork;
    if (pid == 0) {
        @call(.auto, work, args) catch |err| {
            std.debug.print("{s}\n", .{@errorName(err)});
            c._exit(if (err == error.VoteLost) vote_lost else 1);
        };
        c._exit(0);
    }
    var status: c_int = 0;
    _ = c.waitpid(pid, &status, 0);
    if (status == @as(c_int, vote_lost) << 8) return error.VoteLost;
    if (status != 0) return error.ChildFailed;
}

fn enableAndExport(source: [:0]const u8, bootstrap: [:0]const u8) !void {
    var db = try fx.open(source);
    defer db.deinit();
    try db.enableReplication(.{});
    _ = try db.exportBootstrap(bootstrap, standby_name);
}

fn promote(path: [:0]const u8) !void {
    var standby = try replication.Standby.open(std.heap.c_allocator, path);
    _ = try standby.promote();
}

/// A chain A, B, C of `rounds_each` rounds on A and on B. With
/// `count_early` the coordinator counts the last votes before the standby
/// received them, which C2 forbids.
fn chain(rounds_each: usize, count_early: bool) !void {
    var set: set_fx.Set = undefined;
    try set.init();
    defer set.deinit();
    var co: Coordinator = .{};
    defer co.deinit();
    for (set_fx.xids, kinds) |xid, kind| {
        co.open.set(kind, co.log.items.len);
        try co.log.append(a, .{ .xid = xid, .kind = kind, .seq = 0 });
    }
    var buffers: [6][std.fs.max_path_bytes]u8 = undefined;
    const nodes = [_][:0]const u8{ set.main, try set.path(&buffers[0], "node-b.zova"), try set.path(&buffers[1], "node-c.zova") };
    const bootstraps = [_][:0]const u8{ try set.path(&buffers[2], "boot-b"), try set.path(&buffers[3], "boot-c") };
    const sockets = [_][:0]const u8{ try set.path(&buffers[4], "sb"), try set.path(&buffers[5], "sc") };
    for (bootstraps, sockets, 0..) |bootstrap, socket, n| {
        // The enable goes over every prepare still open.
        try inProcess(enableAndExport, .{ nodes[n], bootstrap });
        try inProcess(replication.Standby.create, .{ nodes[n + 1], bootstrap });
        var link = try Link.init(nodes[n], nodes[n + 1], socket);
        defer link.deinit();
        try link.startAll();
        try co.rounds(&link, rounds_each);
        if (count_early and n == 0) {
            try co.resolve(&link, .one, true);
            link.kill(.applier);
            try co.prepareNext(&link, .one, false);
        }
        try link.expectRunning();
        // The source dies, and is fenced: nothing opens it again (C4).
        for (std.enums.values(Role)) |role| link.kill(role);
        co.local_ends[n] = co.local;
        try inProcess(promote, .{nodes[n + 1]});
        try inProcess(Coordinator.check, .{ &co, nodes[n + 1] });
        // One resolves on the promoted set before it replicates again.
        var alone = try Link.init(nodes[n + 1], nodes[n + 1], if (n == 0) try set.path(&buffers[4], "ab") else try set.path(&buffers[5], "ac"));
        defer alone.deinit();
        try alone.start(.writer);
        try co.resolve(&alone, .one, false);
        if (n == 1) for (kinds) |kind| try co.resolve(&alone, kind, false);
        alone.kill(.writer);
        try inProcess(Coordinator.check, .{ &co, nodes[n + 1] });
    }
    std.debug.print("prepares {d}, resolutions {d} ({d} repeated after a death), forgotten {d}; kills: writer {d}, producer, shipper or applier {d}\n", .{ co.counts.prepared, co.counts.resolved, co.counts.recovered, co.counts.forgotten, co.counts.writer_kills, co.counts.other_kills });
    try testing.expect(co.counts.writer_kills > 0 and co.counts.other_kills > 0 and co.counts.recovered > 0);
}

test "processes: a coordinator's prepares survive kills, two failovers and two enables over open prepares, and every decision holds" {
    if (!cwal_set.available) return error.SkipZigTest;
    try chain(6, false);
}

test "processes: a vote counted before the standby received it, and prepares a promotion drops, are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectError(error.VoteLost, chain(1, true));
    cwal.fault.mutate = "promote-prep-dropped";
    defer cwal.fault.mutate = "";
    try testing.expectError(error.VoteLost, chain(1, false));
}
