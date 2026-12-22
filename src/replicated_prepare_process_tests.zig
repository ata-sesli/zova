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
const builtin = @import("builtin");
const testing = std.testing;
const zova = @import("zova.zig");
const cwal_set = @import("database/cwal_set.zig");
const cwal = if (cwal_set.available) @import("cwal/cwal.zig") else struct {};
const cwal_child = if (cwal_set.available) @import("cwal/child.zig") else struct {};
const test_child = @import("test_child.zig");
const replication = @import("replication.zig");
const fx = @import("replication_export_tests.zig");
const set_fx = @import("replicated_prepare_reenable_tests.zig");
const stall = @import("replicated_prepare_stall.zig");

const Database = zova.Database;
const Xid = zova.PreparedXid;
const c = std.c;
const os = cwal.os;
const a = testing.allocator;

const standby_name = "standby";
/// How long anything may take: bounded by time, since a commit on a slow
/// disk takes tens of milliseconds.
const limit_ms = 60_000;

fn nowMs() u64 {
    return os.monotonicNs() / std.time.ns_per_ms;
}

fn sleepMs(ms: u64) void {
    os.sleepUs(ms * std.time.us_per_ms);
}

// -- Sockets -------------------------------------------------------------------

/// Sockets named by a file, which Windows has too, through its own library.
const Socket = if (builtin.os.tag == .windows) struct {
    handle: usize,

    const none = std.math.maxInt(usize);

    /// Must run once in each process that uses a socket.
    fn startup() !void {
        var data: [512]u8 align(8) = undefined;
        if (ws2.WSAStartup(0x0202, &data) != 0) return error.Socket;
    }

    fn open() !Socket {
        const handle = ws2.socket(1, 1, 0);
        return if (handle == none) error.Socket else .{ .handle = handle };
    }

    fn close(s: Socket) void {
        _ = ws2.closesocket(s.handle);
    }

    fn connect(s: Socket, address: *const Address) bool {
        return ws2.connect(s.handle, address, @sizeOf(Address)) == 0;
    }

    fn listen(s: Socket, address: *const Address) bool {
        return ws2.bind(s.handle, address, @sizeOf(Address)) == 0 and ws2.listen(s.handle, 8) == 0;
    }

    fn accept(s: Socket) !Socket {
        const handle = ws2.accept(s.handle, null, null);
        return if (handle == none) error.Accept else .{ .handle = handle };
    }

    fn write(s: Socket, bytes: []const u8) isize {
        return ws2.send(s.handle, bytes.ptr, @intCast(@min(bytes.len, 1 << 20)), 0);
    }

    fn read(s: Socket, bytes: []u8) isize {
        return ws2.recv(s.handle, bytes.ptr, @intCast(@min(bytes.len, 1 << 20)), 0);
    }
} else struct {
    handle: c_int,

    /// A write to a peer that died fails instead of ending the process.
    fn startup() !void {
        const action: c.Sigaction = .{ .handler = .{ .handler = c.SIG.IGN }, .mask = std.mem.zeroes(c.sigset_t), .flags = 0 };
        _ = c.sigaction(.PIPE, &action, null);
    }

    fn open() !Socket {
        const handle = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
        return if (handle < 0) error.Socket else .{ .handle = handle };
    }

    fn close(s: Socket) void {
        _ = c.close(s.handle);
    }

    fn connect(s: Socket, address: *const Address) bool {
        return c.connect(s.handle, @ptrCast(address), @sizeOf(Address)) == 0;
    }

    fn listen(s: Socket, address: *const Address) bool {
        return c.bind(s.handle, @ptrCast(address), @sizeOf(Address)) == 0 and c.listen(s.handle, 8) == 0;
    }

    fn accept(s: Socket) !Socket {
        const handle = c.accept(s.handle, null, null);
        return if (handle < 0) error.Accept else .{ .handle = handle };
    }

    fn write(s: Socket, bytes: []const u8) isize {
        return c.write(s.handle, bytes.ptr, bytes.len);
    }

    fn read(s: Socket, bytes: []u8) isize {
        return c.read(s.handle, bytes.ptr, bytes.len);
    }
};

const Address = if (builtin.os.tag == .windows) extern struct { family: u16, path: [108]u8 } else c.sockaddr.un;

const ws2 = struct {
    extern "ws2_32" fn WSAStartup(version: u16, data: *anyopaque) callconv(.winapi) c_int;
    extern "ws2_32" fn socket(family: c_int, kind: c_int, protocol: c_int) callconv(.winapi) usize;
    extern "ws2_32" fn closesocket(s: usize) callconv(.winapi) c_int;
    extern "ws2_32" fn connect(s: usize, address: *const Address, len: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn bind(s: usize, address: *const Address, len: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn listen(s: usize, backlog: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn accept(s: usize, address: ?*Address, len: ?*c_int) callconv(.winapi) usize;
    extern "ws2_32" fn send(s: usize, bytes: [*]const u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn recv(s: usize, bytes: [*]u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
};

/// False at the peer's end (it closed or died).
fn writeAll(peer: Socket, bytes: []const u8) bool {
    var rest = bytes;
    while (rest.len != 0) {
        const n = peer.write(rest);
        if (n <= 0) return false;
        rest = rest[@intCast(n)..];
    }
    return true;
}

fn readAll(peer: Socket, bytes: []u8) bool {
    var rest = bytes;
    while (rest.len != 0) {
        const n = peer.read(rest);
        if (n <= 0) return false;
        rest = rest[@intCast(n)..];
    }
    return true;
}

fn send(peer: Socket, value: anytype) bool {
    return writeAll(peer, std.mem.asBytes(value));
}

fn receive(peer: Socket, value: anytype) bool {
    return readAll(peer, std.mem.asBytes(value));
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

fn prepare(db: *Database, kind: Kind, seq: u32, xid: Xid) !zova.PreparedToken {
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
    return db.prepareTransaction(xid);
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

/// The operation's own token. An `unknown` outcome has none: nothing was
/// resolved, and `commitToken` names a cut that has whatever finished
/// before.
fn setToken(db: *Database, reply: *Reply, token: zova.PreparedToken) !void {
    const t: replication.Token = switch (token) {
        .not_replicated => return testing.expect(!db.replicationEnabled()),
        .available => |t| t,
        .unavailable => if (reply.outcome == .unknown) try db.commitToken() else return error.TokenUnavailable,
    };
    reply.* = .{ .outcome = reply.outcome, .replicated = 1, .history = t.history_id, .k = t.k };
}

fn run(db: *Database, command: *const Command) !Reply {
    var reply: Reply = .{};
    switch (command.op) {
        .prepare => {
            const token = try prepare(db, command.kind, command.seq, command.xid);
            reply.outcome = .prepared;
            try setToken(db, &reply, token);
        },
        .resolve => {
            const r = try db.resolvePrepared(command.xid, if (command.commit == 1) .commit else .abort);
            reply.outcome = r.outcome;
            try setToken(db, &reply, r.token);
        },
        .forget => _ = try db.forgetPrepared(command.xid),
        .outcome => {
            reply.outcome = try db.preparedOutcome(command.xid);
            // A lost reply's token (C2).
            if (db.replicationEnabled()) try setToken(db, &reply, .{ .available = try db.commitToken() });
        },
        .local => {
            var buffer: [16]u8 = undefined;
            try set_fx.put(db, .d, try std.fmt.bufPrint(&buffer, "d{d}", .{command.seq}));
        },
    }
    return reply;
}

/// Called in the `catch` of an attempt: `trace` is its error return trace.
fn retry(r: *stall.Retry, err: anyerror, trace: ?*const std.builtin.StackTrace) !void {
    if (err != error.Busy and err != error.Conflict) return err;
    if (r.failed(nowMs(), err, trace)) return error.StillBusy;
    sleepMs(1);
}

fn openRetry(path: [:0]const u8) !Database {
    var r: stall.Retry = .init(path, nowMs(), limit_ms, "open", .{});
    while (true) return fx.open(path) catch |err| {
        try retry(&r, err, @errorReturnTrace());
        continue;
    };
}

/// Commands come from the coordinator, its parent, and replies go to it.
fn writer(path: [:0]const u8) !void {
    var db = try openRetry(path);
    defer db.deinit();
    var command: Command = undefined;
    while (test_child.parent.receive(std.mem.asBytes(&command))) |_| {
        var r: stall.Retry = .init(path, nowMs(), limit_ms, "{t} {t} {d}", .{ command.op, command.kind, command.seq });
        const reply = while (true) break run(&db, &command) catch |err| {
            try retry(&r, err, @errorReturnTrace());
            continue;
        };
        test_child.parent.send(std.mem.asBytes(&reply)) catch return;
    } else |_| {}
}

// -- Producer, shipper and applier -----------------------------------------------

fn produce(path: [:0]const u8) !void {
    var r: stall.Retry = .init(path, nowMs(), limit_ms, "producer open", .{});
    var producer = while (true) break replication.Producer.open(path, .{ .min_cut_interval_ms = 2 }) catch |err| {
        try retry(&r, err, @errorReturnTrace());
        continue;
    };
    try producer.run();
}

const Ack = extern struct { history: [16]u8, received: u64, applied: u64 };

fn ackOf(standby: *const replication.Standby) Ack {
    const p = standby.positions();
    return .{ .history = p.received.history_id, .received = p.received.k, .applied = p.applied.k };
}

fn addressOf(socket_path: []const u8) !Address {
    var address = std.mem.zeroes(Address);
    address.family = 1; // AF_UNIX
    if (socket_path.len >= address.path.len) return error.NameTooLong;
    @memcpy(address.path[0..socket_path.len], socket_path);
    return address;
}

/// Send the history's envelopes to `socket_path` from where the applier is,
/// and record its acknowledgements at the source.
fn ship(path: [:0]const u8, socket_path: []const u8) !void {
    try Socket.startup();
    const address = try addressOf(socket_path);
    var db = try openRetry(path);
    defer db.deinit();
    while (true) {
        const peer: Socket = try .open();
        defer peer.close();
        if (!peer.connect(&address)) {
            sleepMs(1);
            continue;
        }
        var ack: Ack = undefined;
        while (receive(peer, &ack)) {
            // The applier acknowledges what it received, then what it
            // applied: ship after the second.
            const at: replication.Position = .{ .history_id = ack.history, .k = ack.received };
            var r: stall.Retry = .init(path, nowMs(), limit_ms, "acknowledge {d}", .{ack.applied});
            while (db.acknowledge(standby_name, at, .{ .history_id = ack.history, .k = ack.applied })) |_| break else |err| try retry(&r, err, @errorReturnTrace());
            if (ack.applied != ack.received) continue;
            const position = while (true) {
                const p = try db.historyPosition();
                if (p.k > ack.received) break p;
                sleepMs(1);
            };
            const bytes = try db.readEnvelope(std.heap.c_allocator, position.history_id, ack.received + 1);
            defer std.heap.c_allocator.free(bytes);
            const len: u64 = bytes.len;
            if (!send(peer, &len) or !writeAll(peer, bytes)) break;
        }
    }
}

/// Each applier binds `socket_path` anew: the last one may have been killed.
fn applyFrom(path: [:0]const u8, socket_path: [:0]const u8) !void {
    try Socket.startup();
    os.unlink(socket_path) catch |err| if (err != error.NotFound) return err;
    const address = try addressOf(socket_path);
    const listener: Socket = try .open();
    if (!listener.listen(&address)) return error.Socket;
    var standby = try replication.Standby.open(std.heap.c_allocator, path);
    defer standby.close();
    while (true) {
        const peer = try listener.accept();
        defer peer.close();
        _ = try standby.apply(0);
        if (!send(peer, &ackOf(&standby))) continue;
        var len: u64 = undefined;
        while (receive(peer, &len)) {
            const bytes = try std.heap.c_allocator.alloc(u8, @intCast(len));
            defer std.heap.c_allocator.free(bytes);
            if (!readAll(peer, bytes)) break;
            try standby.receive(bytes);
            if (!send(peer, &ackOf(&standby))) break;
            _ = try standby.apply(0);
            if (!send(peer, &ackOf(&standby))) break;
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
    socket: [:0]const u8,
    children: std.EnumArray(Role, ?test_child.Child) = .initFill(null),

    fn deinit(link: *Link) void {
        for (std.enums.values(Role)) |role| link.kill(role);
    }

    fn start(link: *Link, role: Role) !void {
        link.children.set(role, try switch (role) {
            .writer => cwal_child.spawn(writer, .{link.source}, .{}),
            .producer => cwal_child.spawn(produce, .{link.source}, .{}),
            .shipper => cwal_child.spawn(ship, .{ link.source, link.socket }, .{}),
            .applier => cwal_child.spawn(applyFrom, .{ link.standby, link.socket }, .{}),
        });
    }

    fn startAll(link: *Link) !void {
        for (std.enums.values(Role)) |role| try link.start(role);
    }

    fn kill(link: *Link, role: Role) void {
        if (link.children.getPtr(role).*) |*child| child.kill();
        link.children.set(role, null);
    }

    /// No process ends by itself.
    fn expectRunning(link: *Link) !void {
        for (std.enums.values(Role)) |role| {
            const child = if (link.children.getPtr(role).*) |*child| child else continue;
            if (child.running()) continue;
            const result = try child.wait();
            link.children.set(role, null);
            std.debug.print("{t} ended by itself: {any}\n", .{ role, result });
            return error.ProcessEnded;
        }
    }

    /// Whether the writer took `command`.
    fn command(link: *Link, what: *const Command) bool {
        const child = if (link.children.getPtr(.writer).*) |*child| child else return false;
        child.send(std.mem.asBytes(what)) catch return false;
        return true;
    }

    /// Its reply; null if it ended first.
    fn answer(link: *Link) ?Reply {
        const child = if (link.children.getPtr(.writer).*) |*child| child else return null;
        var reply: Reply = undefined;
        child.receive(std.mem.asBytes(&reply)) catch return null;
        return reply;
    }

    /// Run `what` at the writer.
    fn call(link: *Link, what: *const Command) !Reply {
        if (link.command(what)) if (link.answer()) |reply| return reply;
        std.debug.print("the writer ended in {t} {t} {d}\n", .{ what.op, what.kind, what.seq });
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
        if (!link.command(command)) return error.WriterGone;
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

/// `Coordinator.check` in a process of its own: what the coordinator knows
/// comes as arguments.
fn check(path: [:0]const u8, log: []Transaction, open: [kinds.len]?usize, local: u32, local_ends: [3]u32) !void {
    var co: Coordinator = .{ .log = .fromOwnedSlice(log), .open = .{ .values = open }, .local = local, .local_ends = local_ends };
    try co.check(path);
}

const vote_lost = 2;

/// Run `work` in a process of its own.
fn inProcess(comptime work: anytype, args: std.meta.ArgsTuple(@TypeOf(work))) !void {
    const body = struct {
        fn body(work_args: std.meta.ArgsTuple(@TypeOf(work))) !void {
            @call(.auto, work, work_args) catch |err| {
                if (err == error.VoteLost) test_child.exit(vote_lost);
                return err;
            };
        }
    }.body;
    var child = try cwal_child.spawn(body, .{args}, .{});
    const result = try child.wait();
    if (std.meta.eql(result, .{ .exited = vote_lost })) return error.VoteLost;
    if (!std.meta.eql(result, .{ .exited = 0 })) return error.ChildFailed;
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
        var link: Link = .{ .source = nodes[n], .standby = nodes[n + 1], .socket = socket };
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
        try inProcess(check, .{ nodes[n + 1], co.log.items, co.open.values, co.local, co.local_ends });
        // One resolves on the promoted set before it replicates again.
        // Only its writer runs.
        var alone: Link = .{ .source = nodes[n + 1], .standby = nodes[n + 1], .socket = socket };
        defer alone.deinit();
        try alone.start(.writer);
        try co.resolve(&alone, .one, false);
        if (n == 1) for (kinds) |kind| try co.resolve(&alone, kind, false);
        alone.kill(.writer);
        try inProcess(check, .{ nodes[n + 1], co.log.items, co.open.values, co.local, co.local_ends });
    }
    std.debug.print("prepares {d}, resolutions {d} ({d} repeated after a death), forgotten {d}; kills: writer {d}, producer, shipper or applier {d}\n", .{ co.counts.prepared, co.counts.resolved, co.counts.recovered, co.counts.forgotten, co.counts.writer_kills, co.counts.other_kills });
    try testing.expect(co.counts.writer_kills > 0 and co.counts.other_kills > 0 and co.counts.recovered > 0);
}

test "processes: a coordinator's prepares survive kills, two failovers and two enables over open prepares, and every decision holds" {
    if (!cwal_set.available) return error.SkipZigTest;
    chain(6, false) catch |err| {
        // A ReleaseSafe CI log names no error otherwise.
        std.debug.print("chain failed: {t}\n", .{err});
        return err;
    };
}

test "processes: a vote counted before the standby received it, and prepares a promotion drops, are caught" {
    if (!cwal_set.available) return error.SkipZigTest;
    try testing.expectError(error.VoteLost, chain(1, true));
    cwal.fault.mutate = "promote-prep-dropped";
    defer cwal.fault.mutate = "";
    try testing.expectError(error.VoteLost, chain(1, false));
}
