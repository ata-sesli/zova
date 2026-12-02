//! Driver for the multi-writer CWAL prototype (src/mw.zig): seeds a set,
//! runs scripted or randomized writer and reader processes that log what
//! they observed, and dumps the recovered final state for mwtest.py.
//!
//!   mw seed <dir> --members N --keys K
//!   mw exec <dir> --members N --role writer|reader --mode M      (stdin script)
//!   mw work <dir> --members N --role writer|reader --mode M --label L
//!           [--txns T --keys K --seed S --base B --wmax W --rmax R
//!            --allow MASK --cross PCT --ckpt PCT --global 1
//!            --rfix MASK --hold-ms MS]
//!
//! --mode mixed (work): each transaction picks declared or occ at random.
//! exec's `begin TID R W [d|o]` picks the strategy per transaction.
//!   mw dump <dir> --members N
//!   mw plain <dir> --members N --txns T --wmask MASK   (no protocol: sync baseline)
//!   mw plapply <dir> --seed S   (power loss: roll back unsynced writes,
//!                                once every process of the set is dead)
const std = @import("std");
const c = @import("c");
const mw = @import("mw");

fn bufPrintZ(buf: []u8, comptime fmt: []const u8, args: anytype) std.fmt.BufPrintError![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, fmt, args, 0);
}

fn out(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
    _ = c.write(1, text.ptr, text.len);
}

fn die(comptime fmt: []const u8, args: anytype) noreturn {
    out("FAIL " ++ fmt ++ "\n", args);
    c.exit(1);
}

const Args = struct {
    list: []const [:0]const u8,

    fn get(self: Args, name: []const u8) ?[]const u8 {
        var i: usize = 3;
        while (i + 1 < self.list.len) : (i += 1) {
            if (std.mem.eql(u8, self.list[i], name)) return self.list[i + 1];
        }
        return null;
    }

    fn int(self: Args, name: []const u8, default: u64) u64 {
        const v = self.get(name) orelse return default;
        return std.fmt.parseInt(u64, v, 0) catch die("bad {s}", .{name});
    }
};

var rng_state: u64 = 0x853c49e6748fea9b;

fn rand() u64 {
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17;
    return rng_state;
}

fn below(n: u64) u64 {
    return if (n == 0) 0 else rand() % n;
}

fn bit(m: usize) u32 {
    return @as(u32, 1) << @intCast(m);
}

// ---------------------------------------------------------------------------
// SQL on a handle
// ---------------------------------------------------------------------------

const Row = struct { a: i64, b: i64 };

fn queryRow(h: *mw.Handle, sql: [:0]const u8) mw.Error!?Row {
    var stmt: ?*c.sqlite3_stmt = null;
    const prc = c.sqlite3_prepare_v2(h.db, sql.ptr, -1, &stmt, null);
    if (prc != c.SQLITE_OK) return h.mapError(prc);
    defer _ = c.sqlite3_finalize(stmt);
    const rc = c.sqlite3_step(stmt);
    if (rc == c.SQLITE_DONE) return null;
    if (rc != c.SQLITE_ROW) return h.mapError(rc);
    return .{ .a = c.sqlite3_column_int64(stmt, 0), .b = if (c.sqlite3_column_count(stmt) > 1) c.sqlite3_column_int64(stmt, 1) else 0 };
}

/// The writer of (m, k)'s current version.
fn get(h: *mw.Handle, m: usize, k: u64) mw.Error!i64 {
    try h.touch(m);
    var buf: [128]u8 = undefined;
    const sql = bufPrintZ(&buf, "select t, v from {s}.kv where k = {d}", .{ mw.schema_names[m], k }) catch unreachable;
    const row = (try queryRow(h, sql)) orelse return error.Protocol;
    return row.a;
}

fn put(h: *mw.Handle, m: usize, k: u64, tid: u64, logged: *u32) mw.Error!void {
    try h.touch(m);
    var buf: [160]u8 = undefined;
    try h.exec(bufPrintZ(&buf, "update {s}.kv set v = v + 1, t = {d} where k = {d}", .{ mw.schema_names[m], tid, k }) catch unreachable);
    if (logged.* & bit(m) == 0) {
        try h.exec(bufPrintZ(&buf, "insert into {s}.log(t) values ({d})", .{ mw.schema_names[m], tid }) catch unreachable);
        logged.* |= bit(m);
    }
}

/// A reader's view of member m: log length and its last writer.
fn view(h: *mw.Handle, m: usize) mw.Error!Row {
    try h.touch(m);
    var buf: [160]u8 = undefined;
    const sql = bufPrintZ(&buf, "select count(*), coalesce((select t from {s}.log order by id desc limit 1), 0) from {s}.log", .{ mw.schema_names[m], mw.schema_names[m] }) catch unreachable;
    return (try queryRow(h, sql)) orelse error.Protocol;
}

// ---------------------------------------------------------------------------
// seed
// ---------------------------------------------------------------------------

fn seed(dir: []const u8, members: usize, keys: u64) void {
    _ = c.mkdir(@ptrCast(dir.ptr), 0o755);
    for (0..members) |m| {
        var buf: [1100]u8 = undefined;
        const path = bufPrintZ(&buf, "{s}/m{d}.db", .{ dir, m }) catch unreachable;
        var db: ?*c.sqlite3 = null;
        if (c.sqlite3_open_v2(path.ptr, &db, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, null) != c.SQLITE_OK) die("open {s}", .{path});
        defer _ = c.sqlite3_close(db);
        var sql_buf: [256]u8 = undefined;
        const stmts = [_][:0]const u8{
            "pragma journal_mode=wal",
            "create table kv(k integer primary key, v integer not null, t integer not null)",
            "create table log(id integer primary key, t integer not null)",
            "create table cwal_marker(k integer primary key, txn integer not null, mask integer not null)",
            "insert into cwal_marker values (0, 0, 0)",
            "begin",
        };
        for (stmts) |s| if (c.sqlite3_exec(db, s.ptr, null, null, null) != c.SQLITE_OK) die("seed {s}: {s}", .{ s, c.sqlite3_errmsg(db) });
        for (0..keys) |k| {
            const s = bufPrintZ(&sql_buf, "insert into kv values ({d}, 0, 0)", .{k}) catch unreachable;
            if (c.sqlite3_exec(db, s.ptr, null, null, null) != c.SQLITE_OK) die("seed: {s}", .{c.sqlite3_errmsg(db)});
        }
        if (c.sqlite3_exec(db, "commit", null, null, null) != c.SQLITE_OK) die("seed commit", .{});
    }
    out("ok\n", .{});
}

// ---------------------------------------------------------------------------
// exec: one command per stdin line, one reply line each
// ---------------------------------------------------------------------------

/// `--mode mixed`: the strategy is chosen per transaction.
fn isMixed(args: Args) bool {
    return std.mem.eql(u8, args.get("--mode") orelse "", "mixed");
}

fn openHandle(args: Args, dir: []const u8) *mw.Handle {
    const role = std.meta.stringToEnum(mw.Role, args.get("--role") orelse "writer") orelse die("bad --role", .{});
    const mode = if (isMixed(args)) .declared else std.meta.stringToEnum(mw.Mode, args.get("--mode") orelse "declared") orelse die("bad --mode", .{});
    return mw.Handle.open(.{
        .dir = dir,
        .members = args.int("--members", 2),
        .role = role,
        .mode = mode,
        .wait_ms = args.int("--wait-ms", 10_000),
    }) catch |err| {
        out("open-err {s} {s}\n", .{ @errorName(err), mw.last_sqlite[0..mw.last_sqlite_len] });
        c.exit(2);
    };
}

fn parseWord(it: *std.mem.TokenIterator(u8, .scalar)) u64 {
    const w = it.next() orelse return 0;
    return std.fmt.parseInt(u64, w, 0) catch 0;
}

fn execCmd(args: Args, dir: []const u8) void {
    var h: ?*mw.Handle = openHandle(args, dir);
    out("ready recovery={s}\n", .{mw.last_recovery[0..mw.last_recovery_len]});
    var logged: u32 = 0;
    var tid: u64 = 0;
    var line_buf: [1024]u8 = undefined;
    var len: usize = 0;
    while (true) {
        const nl = std.mem.indexOfScalar(u8, line_buf[0..len], '\n');
        if (nl == null) {
            if (len == line_buf.len) die("line too long", .{});
            const got = c.read(0, line_buf[len..].ptr, line_buf.len - len);
            if (got <= 0) break;
            len += @intCast(got);
            continue;
        }
        const line = line_buf[0..nl.?];
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const cmd = it.next() orelse "";
        const hh = h orelse die("closed", .{});
        if (std.mem.eql(u8, cmd, "begin")) {
            tid = parseWord(&it);
            const r: u32 = @intCast(parseWord(&it));
            const w: u32 = @intCast(parseWord(&it));
            const mode: mw.Mode = if (it.next()) |word| switch (word[0]) {
                'd' => .declared,
                'o' => .occ,
                else => die("bad strategy {s}", .{word}),
            } else hh.mode;
            logged = 0;
            if (hh.beginAs(tid, r, w, mode)) out("ok\n", .{}) else |err| out("err {s}\n", .{@errorName(err)});
        } else if (std.mem.eql(u8, cmd, "get")) {
            const m = parseWord(&it);
            const k = parseWord(&it);
            if (get(hh, m, k)) |t| out("ok {d}\n", .{t}) else |err| out("err {s}\n", .{@errorName(err)});
        } else if (std.mem.eql(u8, cmd, "put")) {
            const m = parseWord(&it);
            const k = parseWord(&it);
            if (put(hh, m, k, tid, &logged)) out("ok\n", .{}) else |err| out("err {s}\n", .{@errorName(err)});
        } else if (std.mem.eql(u8, cmd, "commit")) {
            if (hh.commit()) out("ok\n", .{}) else |err| out("err {s}\n", .{@errorName(err)});
        } else if (std.mem.eql(u8, cmd, "rollback")) {
            hh.rollback();
            out("ok\n", .{});
        } else if (std.mem.eql(u8, cmd, "read")) {
            readView(hh, tid);
        } else if (std.mem.eql(u8, cmd, "ckpt")) {
            const m = parseWord(&it);
            if (hh.checkpoint(m)) |ran| out("ok {s}\n", .{if (ran) "ran" else "skipped"}) else |err| out("err {s}\n", .{@errorName(err)});
        } else if (std.mem.eql(u8, cmd, "state")) {
            printState(hh);
        } else if (std.mem.eql(u8, cmd, "kill")) {
            mw.fault.kill();
        } else if (std.mem.eql(u8, cmd, "powerloss")) {
            mw.fault.crash();
        } else if (std.mem.eql(u8, cmd, "stop")) {
            mw.fault.requestStop();
            mw.fault.crash();
        } else if (std.mem.eql(u8, cmd, "close")) {
            hh.close();
            h = null;
            out("ok\n", .{});
            c.exit(0);
        } else if (std.mem.eql(u8, cmd, "sleep")) {
            _ = c.usleep(@intCast(parseWord(&it) * 1000));
            out("ok\n", .{});
        } else {
            out("err unknown\n", .{});
        }
        std.mem.copyForwards(u8, &line_buf, line_buf[nl.? + 1 .. len]);
        len -= nl.? + 1;
    }
    if (h) |hh| hh.close();
}

fn readView(h: *mw.Handle, tid: u64) void {
    h.begin(tid, 0, 0) catch |err| {
        out("err {s}\n", .{@errorName(err)});
        return;
    };
    var buf: [2048]u8 = undefined;
    var n: usize = 0;
    for (0..h.nmembers) |m| {
        const v = view(h, m) catch |err| {
            h.rollback();
            out("err {s}\n", .{@errorName(err)});
            return;
        };
        n += (std.fmt.bufPrint(buf[n..], " m{d}={d}:{d}", .{ m, v.a, v.b }) catch unreachable).len;
    }
    h.rollback();
    mw.fault.checkStop();
    out("ok{s}\n", .{buf[0..n]});
}

fn printState(h: *mw.Handle) void {
    const d = &h.page.data[h.page.cur & 1];
    var buf: [2048]u8 = undefined;
    var n: usize = 0;
    n += (std.fmt.bufPrint(buf[n..], "ok win={x} fence={x} ctr={d} syncs={d}", .{ d.win, d.fence, h.page.ctr, mw.fault.syncs }) catch unreachable).len;
    for (d.commit, 0..) |e, w| {
        if (e.active == 0) continue;
        n += (std.fmt.bufPrint(buf[n..], " entry{d}=t{d}:w{x}:r{x}:n{d}", .{ w, e.tid, e.wmask, e.rmask, e.num }) catch unreachable).len;
    }
    out("{s}\n", .{buf[0..n]});
}

// ---------------------------------------------------------------------------
// work: randomized transactions, logged for mwtest.py
// ---------------------------------------------------------------------------

const Log = struct {
    fd: c_int,
    buf: [8192]u8 = undefined,
    len: usize = 0,

    fn add(self: *Log, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(self.buf[self.len..], fmt, args) catch die("log line", .{});
        self.len += s.len;
    }

    /// One write(2): survives a SIGKILL of this process.
    fn flush(self: *Log) void {
        if (self.len == 0) return;
        if (c.write(self.fd, &self.buf, self.len) != self.len) die("log write", .{});
        self.len = 0;
    }
};

fn exitWith(code: u8, h: *mw.Handle, log: *Log, comptime why: []const u8, err: anyerror) noreturn {
    log.add("X " ++ why ++ " {s}\n", .{@errorName(err)});
    log.flush();
    out("exit " ++ why ++ " {s}\n", .{@errorName(err)});
    if (code != 4) h.close();
    c.exit(code);
}

fn work(args: Args, dir: []const u8) void {
    const members = args.int("--members", 2);
    const label = args.get("--label") orelse "w";
    rng_state ^= (args.int("--seed", 1) + 1) *% 0x9e3779b97f4a7c15;
    const txns = args.int("--txns", 100);
    const keys = args.int("--keys", 4);
    const base = args.int("--base", 1) * 1_000_000_000;
    const wmax = args.int("--wmax", 2);
    const rmax = args.int("--rmax", 1);
    const allow: u32 = @intCast(args.int("--allow", (@as(u64, 1) << @intCast(members)) - 1));
    const cross = args.int("--cross", 50);
    const ckpt = args.int("--ckpt", 5);
    const global = args.int("--global", 0) != 0;
    const quiet = args.int("--quiet", 0) != 0;
    const mixed = isMixed(args);
    const rfix: u32 = @intCast(args.int("--rfix", 0));
    const hold_ms = args.int("--hold-ms", 0);
    const all: u32 = @intCast((@as(u64, 1) << @intCast(members)) - 1);

    var path_buf: [1100]u8 = undefined;
    const log_path = bufPrintZ(&path_buf, "{s}/log-{s}.txt", .{ dir, label }) catch unreachable;
    var log: Log = .{ .fd = c.open(log_path.ptr, c.O_WRONLY | c.O_CREAT | c.O_APPEND | c.O_CLOEXEC, @as(c_uint, 0o644)) };
    if (log.fd < 0) die("log open", .{});
    var done_buf: [1100]u8 = undefined;
    const done_path = bufPrintZ(&done_buf, "{s}/done", .{dir}) catch unreachable;

    const h = openHandle(args, dir);
    if (mw.last_recovery_len != 0) {
        log.add("Y {s}\n", .{mw.last_recovery[0..mw.last_recovery_len]});
        log.flush();
    }
    var allowed: [mw.max_members]usize = undefined;
    var nallowed: usize = 0;
    for (0..members) |m| if (allow & bit(m) != 0) {
        allowed[nallowed] = m;
        nallowed += 1;
    };

    var counter: u64 = 0;
    var ok_count: u64 = 0;
    var attempts: u64 = 0;
    var aborts: [8]u64 = @splat(0);
    // Per strategy (declared, occ): commits and aborts.
    var ok_by: [2]u64 = @splat(0);
    var abort_by: [2]u64 = @splat(0);
    var fenced_run: u64 = 0;
    const t0 = mw.monotonicNs();
    const syncs0 = mw.fault.syncs;
    while (ok_count < txns) {
        attempts += 1;
        if (h.role == .reader) {
            if (c.access(done_path.ptr, c.F_OK) == 0) break;
            counter += 1;
            const tb = mw.monotonicNs();
            h.begin(base + counter, 0, 0) catch |err| {
                countAbort(&aborts, err);
                if (err == error.Live or err == error.Protocol) exitWith(4, h, &log, "violation", err);
                continue;
            };
            log.add("V {d} ", .{tb});
            var failed: ?mw.Error = null;
            var line: [1024]u8 = undefined;
            var n: usize = 0;
            for (0..members) |m| {
                const v = view(h, m) catch |err| {
                    failed = err;
                    break;
                };
                n += (std.fmt.bufPrint(line[n..], " {d}:{d}", .{ v.a, v.b }) catch unreachable).len;
            }
            h.rollback();
            if (failed) |err| {
                log.len = 0;
                countAbort(&aborts, err);
                if (err == error.Live or err == error.Protocol) exitWith(4, h, &log, "violation", err);
                continue;
            }
            // A power loss of the set may have started while this view was
            // read: then the other processes lost unsynced data while this
            // one still ran, which a real power loss cannot show anyone.
            mw.fault.checkStop();
            log.add("{d}{s}\n", .{ mw.monotonicNs(), line[0..n] });
            log.flush();
            ok_count += 1;
            continue;
        }

        if (ckpt != 0 and below(100) < ckpt) {
            _ = h.checkpoint(below(members)) catch |err| {
                if (err == error.Live or err == error.Protocol) exitWith(4, h, &log, "violation", err);
            };
        }
        // Write set: one allowed member, or (cross%) up to wmax of them.
        var wmask: u32 = bit(allowed[below(nallowed)]);
        if (below(100) < cross) {
            const extra = below(wmax);
            for (0..extra) |_| wmask |= bit(allowed[below(nallowed)]);
        }
        var rmask: u32 = rfix;
        for (0..below(rmax + 1)) |_| rmask |= bit(below(members));
        rmask &= ~wmask;
        const strat: mw.Mode = if (mixed) (if (below(2) == 0) .declared else .occ) else h.mode;
        const si: usize = if (strat == .declared) 0 else 1;
        counter += 1;
        const tid = base + counter;
        const tb = mw.monotonicNs();
        h.beginAs(tid, rmask, if (global) all else wmask, strat) catch |err| {
            abort_by[si] += 1;
            if (handleAbort(h, &log, &aborts, &fenced_run, err)) break;
            continue;
        };
        log.add("B {d} {d} {x} {x} {s}\n", .{ tid, tb, rmask, wmask, if (strat == .declared) "d" else "o" });
        var logged: u32 = 0;
        var failed: ?mw.Error = null;
        // Reads first (some before, some after writes, in member order).
        for (0..members) |m| {
            if ((rmask | wmask) & bit(m) == 0) continue;
            const k = below(keys);
            const t = get(h, m, k) catch |err| {
                failed = err;
                break;
            };
            log.add("R {d} {d} {d} {d}\n", .{ tid, m, k, t });
            if (wmask & bit(m) != 0) {
                const wk = if (below(2) == 0) k else below(keys);
                put(h, m, wk, tid, &logged) catch |err| {
                    failed = err;
                    break;
                };
                log.add("W {d} {d} {d}\n", .{ tid, m, wk });
            }
        }
        if (failed) |err| {
            h.rollback();
            log.len = 0;
            abort_by[si] += 1;
            if (handleAbort(h, &log, &aborts, &fenced_run, err)) break;
            continue;
        }
        log.flush();
        // A declared transaction holds its reservations meanwhile (X6).
        if (hold_ms != 0 and strat == .declared) _ = c.usleep(@intCast(hold_ms * 1000));
        if (h.commit()) {
            log.add("C {d} {d} ok\n", .{ tid, mw.monotonicNs() });
            log.flush();
            ok_count += 1;
            ok_by[si] += 1;
            fenced_run = 0;
        } else |err| {
            log.add("C {d} {d} err:{s}\n", .{ tid, mw.monotonicNs(), @errorName(err) });
            log.flush();
            abort_by[si] += 1;
            if (handleAbort(h, &log, &aborts, &fenced_run, err)) break;
        }
    }
    const elapsed = mw.monotonicNs() - t0;
    if (!quiet or true) {
        out("stats label={s} ok={d} attempts={d} elapsed_ns={d} syncs={d} cross={d} busy={d} conflict={d} retry={d} fenced={d} io={d} other={d} seqretry={d} snapretry={d} finished_dead={d} discarded_dead={d} fenced_dead={d} fenced_failed={d} truncated_failed={d} rebuild={d} rebuild_restarts={d} ok_declared={d} ok_occ={d} abort_declared={d} abort_occ={d}\n", .{
            label,                        ok_count,                 attempts,              elapsed,                    mw.fault.syncs - syncs0,
            h.stats.cross_commits,        aborts[0],                aborts[1],             aborts[2],                  aborts[3],
            aborts[4],                    aborts[5],                h.stats.seq_retries,   h.stats.snapshot_retries,   h.stats.finished_dead,
            h.stats.discarded_dead,       h.stats.fenced_dead,      h.stats.fenced_failed, h.stats.truncated_failed,   aborts[6],
            h.stats.rebuild_restarts,     ok_by[0],                 ok_by[1],              abort_by[0],                abort_by[1],
        });
    }
    h.close();
}

fn countAbort(aborts: *[8]u64, err: anyerror) void {
    const i: usize = switch (err) {
        error.Busy => 0,
        error.Conflict => 1,
        error.Retry => 2,
        error.Fenced => 3,
        error.Io => 4,
        error.Rebuild => 6,
        else => 5,
    };
    aborts[i] += 1;
}

/// Returns true when the worker should stop (fenced for a long time).
fn handleAbort(h: *mw.Handle, log: *Log, aborts: *[8]u64, fenced_run: *u64, err: anyerror) bool {
    countAbort(aborts, err);
    switch (err) {
        error.Live, error.Protocol => exitWith(4, h, log, "violation", err),
        error.Fenced => {
            fenced_run.* += 1;
            if (fenced_run.* > 200) {
                log.add("X fenced\n", .{});
                log.flush();
                return true;
            }
            _ = c.usleep(200);
        },
        error.Busy => _ = c.usleep(@intCast(50 + below(200))),
        else => {},
    }
    return false;
}

// ---------------------------------------------------------------------------
// dump: the recovered state
// ---------------------------------------------------------------------------

fn dump(args: Args, dir: []const u8) void {
    const members = args.int("--members", 2);
    const h = mw.Handle.open(.{ .dir = dir, .members = members, .role = .reader }) catch |err| {
        out("open-err {s} {s}\n", .{ @errorName(err), mw.last_recovery[0..mw.last_recovery_len] });
        c.exit(2);
    };
    out("recovery {s}\n", .{if (mw.last_recovery_len == 0) "none" else mw.last_recovery[0..mw.last_recovery_len]});
    for (0..members) |m| {
        var buf: [160]u8 = undefined;
        const ic = bufPrintZ(&buf, "pragma {s}.integrity_check", .{mw.schema_names[m]}) catch unreachable;
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(h.db, ic.ptr, -1, &stmt, null) != c.SQLITE_OK) die("integrity prepare", .{});
        while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
            const s = std.mem.span(c.sqlite3_column_text(stmt, 0));
            if (!std.mem.eql(u8, s, "ok")) out("integrity m{d} {s}\n", .{ m, s });
        }
        _ = c.sqlite3_finalize(stmt);
    }
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        h.begin(0, 0, 0) catch die("dump begin", .{});
        var ok = true;
        for (0..members) |m| {
            h.touch(m) catch {
                ok = false;
                break;
            };
        }
        if (!ok) {
            h.rollback();
            if (attempt > 100) die("dump snapshot", .{});
            continue;
        }
        for (0..members) |m| {
            var buf: [160]u8 = undefined;
            const q1 = bufPrintZ(&buf, "select id, t from {s}.log order by id", .{mw.schema_names[m]}) catch unreachable;
            dumpRows(h, q1, "L", m);
            const q2 = bufPrintZ(&buf, "select k, v, t from {s}.kv order by k", .{mw.schema_names[m]}) catch unreachable;
            dumpRows(h, q2, "K", m);
            const q3 = bufPrintZ(&buf, "select txn, mask from {s}.cwal_marker", .{mw.schema_names[m]}) catch unreachable;
            dumpRows(h, q3, "M", m);
        }
        h.rollback();
        break;
    }
    h.close();
}

fn dumpRows(h: *mw.Handle, sql: [:0]const u8, comptime tag: []const u8, m: usize) void {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(h.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) die("dump prepare: {s}", .{c.sqlite3_errmsg(h.db)});
    defer _ = c.sqlite3_finalize(stmt);
    while (true) {
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) break;
        if (rc != c.SQLITE_ROW) die("dump step: {s}", .{c.sqlite3_errmsg(h.db)});
        var buf: [256]u8 = undefined;
        var n: usize = (std.fmt.bufPrint(&buf, tag ++ " {d}", .{m}) catch unreachable).len;
        for (0..@intCast(c.sqlite3_column_count(stmt))) |i| {
            n += (std.fmt.bufPrint(buf[n..], " {d}", .{c.sqlite3_column_int64(stmt, @intCast(i))}) catch unreachable).len;
        }
        out("{s}\n", .{buf[0..n]});
    }
}

// ---------------------------------------------------------------------------
// plain: the same commits through SQLite alone (sync-count baseline)
// ---------------------------------------------------------------------------

fn plain(args: Args, dir: []const u8) void {
    mw.register();
    const members = args.int("--members", 2);
    const txns = args.int("--txns", 100);
    const wmask: u32 = @intCast(args.int("--wmask", 1));
    var buf: [1200]u8 = undefined;
    const main_path = bufPrintZ(&buf, "{s}/m0.db", .{dir}) catch unreachable;
    var db: ?*c.sqlite3 = null;
    if (c.sqlite3_open_v2(main_path.ptr, &db, c.SQLITE_OPEN_READWRITE, "mw") != c.SQLITE_OK) die("open", .{});
    defer _ = c.sqlite3_close(db);
    _ = c.sqlite3_wal_autocheckpoint(db, 0);
    _ = c.sqlite3_db_config(db, c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
    for (1..members) |m| {
        const s = bufPrintZ(&buf, "attach '{s}/m{d}.db' as {s}", .{ dir, m, mw.schema_names[m] }) catch unreachable;
        if (c.sqlite3_exec(db, s.ptr, null, null, null) != c.SQLITE_OK) die("attach", .{});
    }
    for (0..members) |m| {
        const s = bufPrintZ(&buf, "pragma {s}.synchronous=full", .{mw.schema_names[m]}) catch unreachable;
        _ = c.sqlite3_exec(db, s.ptr, null, null, null);
    }
    const syncs0 = mw.fault.syncs;
    const t0 = mw.monotonicNs();
    for (0..txns) |i| {
        if (c.sqlite3_exec(db, "begin", null, null, null) != c.SQLITE_OK) die("begin", .{});
        for (0..members) |m| {
            if (wmask & bit(m) == 0) continue;
            const s = bufPrintZ(&buf, "update {s}.kv set v = v + 1, t = {d} where k = 0; insert into {s}.log(t) values ({d})", .{ mw.schema_names[m], i + 1, mw.schema_names[m], i + 1 }) catch unreachable;
            if (c.sqlite3_exec(db, s.ptr, null, null, null) != c.SQLITE_OK) die("update: {s}", .{c.sqlite3_errmsg(db)});
            if (@popCount(wmask) >= 2) {
                const s2 = bufPrintZ(&buf, "update {s}.cwal_marker set txn = {d}, mask = {d} where k = 0", .{ mw.schema_names[m], i + 1, wmask }) catch unreachable;
                if (c.sqlite3_exec(db, s2.ptr, null, null, null) != c.SQLITE_OK) die("marker", .{});
            }
        }
        if (c.sqlite3_exec(db, "commit", null, null, null) != c.SQLITE_OK) die("commit: {s}", .{c.sqlite3_errmsg(db)});
    }
    out("stats label=plain ok={d} elapsed_ns={d} syncs={d}\n", .{ txns, mw.monotonicNs() - t0, mw.fault.syncs - syncs0 });
}

pub fn main(init: std.process.Init.Minimal) void {
    const list = init.args.toSlice(std.heap.c_allocator) catch die("args", .{});
    if (list.len < 3) die("usage: mw seed|exec|work|dump|plain|plapply <dir> ...", .{});
    const args: Args = .{ .list = list };
    const cmd = list[1];
    const dir = list[2];
    if (std.mem.eql(u8, cmd, "seed")) {
        seed(dir, args.int("--members", 2), args.int("--keys", 4));
    } else if (std.mem.eql(u8, cmd, "exec")) {
        execCmd(args, dir);
    } else if (std.mem.eql(u8, cmd, "work")) {
        work(args, dir);
    } else if (std.mem.eql(u8, cmd, "dump")) {
        dump(args, dir);
    } else if (std.mem.eql(u8, cmd, "plain")) {
        plain(args, dir);
    } else if (std.mem.eql(u8, cmd, "plapply")) {
        // After every process of a power loss is dead: roll back unsynced writes.
        const z = std.heap.c_allocator.dupeSentinel(u8, dir, 0) catch die("oom", .{});
        out("ok lost={d}\n", .{mw.applyPowerLoss(z, @intCast(args.int("--seed", 1)))});
    } else die("unknown command {s}", .{cmd});
}
