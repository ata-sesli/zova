//! The write-lock pin (`pinWriteLock` in cwal.zig): the set's handles never
//! take SQLite's WAL write lock through the unix VFS, and instead hold it
//! SHARED from when they map a wal-index (the rebuild of the set's first
//! handle included) until they unmap it. These tests check that the pin keeps every connection outside
//! the protocol from writing a member or taking the write lock, in this
//! process (SQLite's per-file lock counts) and in another one (the fcntl
//! lock), that PASSIVE checkpoints and reads still run, and that a close or
//! a death releases it.
//!
//! A "foreign" process is forked before the parent opens anything, so its
//! SQLite has no state for the files and takes every lock with fcntl, as
//! another program's SQLite would. Every connection outside the protocol
//! opens after the set's first handle: that open removes each member's
//! wal-index, and a connection that has the old one mapped locks another
//! file.
const std = @import("std");
const cwal = @import("cwal.zig");
const c = @import("sqlite_c");

var registered = false;

fn registerOnce() void {
    if (registered) return;
    cwal.register();
    registered = true;
}

const Set = struct {
    tmp: std.testing.TmpDir,
    buf: [2][256]u8 = undefined,
    paths: [2][:0]const u8 = undefined,
    list: [2][]const u8 = undefined,

    /// In place: `paths` point into `buf`.
    fn init(set: *Set) !void {
        set.* = .{ .tmp = std.testing.tmpDir(.{}) };
        for (0..2) |i| {
            set.paths[i] = try std.fmt.bufPrintSentinel(&set.buf[i], ".zig-cache/tmp/{s}/{s}", .{ &set.tmp.sub_path, if (i == 0) "main.db" else "s1.db" }, 0);
            set.list[i] = set.paths[i];
            var db: ?*c.sqlite3 = null;
            defer _ = c.sqlite3_close(db);
            if (c.sqlite3_open_v2(set.paths[i].ptr, &db, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, null) != c.SQLITE_OK) return error.Sqlite;
            if (c.sqlite3_exec(db, "pragma journal_mode=wal; create table t(k integer primary key, v text)", null, null, null) != c.SQLITE_OK) return error.Sqlite;
        }
    }

    fn slice(set: *const Set) []const []const u8 {
        return &set.list;
    }

    fn deinit(set: *Set) void {
        set.tmp.cleanup();
    }
};

const writer: cwal.Options = .{ .mode = .cwal, .role = .writer, .busy_timeout_ms = 0 };

/// A connection outside the protocol, through SQLite's default VFS, as
/// `zova_database_probe_format`, `zova doctor` or another program open a
/// member.
const Outside = struct {
    db: ?*c.sqlite3 = null,

    fn open(path: [:0]const u8) !Outside {
        var o: Outside = .{};
        if (c.sqlite3_open_v2(path.ptr, &o.db, c.SQLITE_OPEN_READWRITE, null) != c.SQLITE_OK) return error.Sqlite;
        _ = c.sqlite3_busy_timeout(o.db, 0);
        return o;
    }

    fn close(o: *Outside) void {
        _ = c.sqlite3_close(o.db);
    }

    /// The primary result code of `sql`.
    fn exec(o: *Outside, sql: [:0]const u8) c_int {
        return c.sqlite3_exec(o.db, sql.ptr, null, null, null) & 0xff;
    }

    /// The result code of a write transaction, rolled back if it began.
    fn write(o: *Outside) c_int {
        const rc = o.exec("begin immediate");
        if (rc != c.SQLITE_OK) return rc;
        const ins = o.exec("insert into t(v) values ('outside')");
        if (ins != c.SQLITE_OK) {
            _ = o.exec("rollback");
            return ins;
        }
        return o.exec("commit");
    }

    /// A checkpoint after a read: until the connection has read the
    /// database, its WAL is not open and a checkpoint does nothing.
    fn checkpoint(o: *Outside, mode: c_int) c_int {
        const rc = o.read();
        if (rc != c.SQLITE_OK) return rc;
        return c.sqlite3_wal_checkpoint_v2(o.db, "main", mode, null, null) & 0xff;
    }

    fn read(o: *Outside) c_int {
        return o.exec("select count(*) from t");
    }
};

/// A forked process that runs one command per byte from the parent and
/// answers each with one byte: a SQLite result code, or 255 on failure.
const Foreign = struct {
    pid: std.c.pid_t,
    from_child: c_int,
    to_child: c_int,

    fn spawn(set: *const Set) !Foreign {
        var up: [2]c_int = undefined;
        var down: [2]c_int = undefined;
        if (std.c.pipe(&up) != 0 or std.c.pipe(&down) != 0) return error.PipeFailed;
        const pid = std.c.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) {
            _ = std.c.close(up[0]);
            _ = std.c.close(down[1]);
            childMain(set, down[0], up[1]);
        }
        _ = std.c.close(up[1]);
        _ = std.c.close(down[0]);
        return .{ .pid = pid, .from_child = up[0], .to_child = down[1] };
    }

    fn childMain(set: *const Set, in: c_int, out: c_int) noreturn {
        var handle: ?*cwal.Conn = null;
        while (true) {
            var cmd: u8 = 0;
            if (std.c.read(in, @ptrCast(&cmd), 1) != 1) std.c._exit(0);
            const result: u8 = switch (cmd) {
                // A handle of the set that writes main (and so pins it).
                'H' => blk: {
                    handle = cwal.Conn.open(set.slice(), writer) catch break :blk 255;
                    handle.?.autocommit("insert into main.t(v) values ('foreign handle')") catch break :blk 254;
                    break :blk 0;
                },
                else => blk: {
                    var o = Outside.open(set.paths[0]) catch break :blk 255;
                    defer o.close();
                    break :blk @intCast(switch (cmd) {
                        'w' => o.write(),
                        'r' => o.read(),
                        'p' => o.checkpoint(c.SQLITE_CHECKPOINT_PASSIVE),
                        'f' => o.checkpoint(c.SQLITE_CHECKPOINT_FULL),
                        'R' => o.checkpoint(c.SQLITE_CHECKPOINT_RESTART),
                        't' => o.checkpoint(c.SQLITE_CHECKPOINT_TRUNCATE),
                        else => 255,
                    });
                },
            };
            _ = std.c.write(out, @ptrCast(&result), 1);
        }
    }

    fn run(child: *Foreign, cmd: u8) !c_int {
        if (std.c.write(child.to_child, @ptrCast(&cmd), 1) != 1) return error.ChildDied;
        var b: u8 = 0;
        if (std.c.read(child.from_child, @ptrCast(&b), 1) != 1) return error.ChildDied;
        if (b >= 254) return error.ChildFailed;
        return b;
    }

    fn kill(child: *Foreign) void {
        _ = std.c.kill(child.pid, std.c.SIG.KILL);
        child.wait();
    }

    fn stop(child: *Foreign) void {
        _ = std.c.close(child.to_child);
        child.wait();
    }

    fn wait(child: *Foreign) void {
        var status: c_int = 0;
        _ = std.c.waitpid(child.pid, &status, 0);
        _ = std.c.close(child.from_child);
        _ = std.c.close(child.to_child);
    }
};

fn rowCount(conn: *cwal.Conn, comptime sql: [:0]const u8) !i64 {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(conn.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.Sqlite;
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.Sqlite;
    return c.sqlite3_column_int64(stmt, 0);
}

test "pin: another process can neither write a member nor run a FULL, RESTART or TRUNCATE checkpoint while a handle has it; PASSIVE checkpoints and reads run" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    var child = try Foreign.spawn(&set);
    defer child.stop();

    // No handle open: the other process writes and checkpoints as usual.
    try std.testing.expectEqual(c.SQLITE_OK, try child.run('w'));
    try std.testing.expectEqual(c.SQLITE_OK, try child.run('f'));

    const conn = try cwal.Conn.open(set.slice(), writer);
    try conn.autocommit("insert into main.t(v) values ('a')");
    try conn.autocommit("insert into m1.t(v) values ('a')");
    for ([_]u8{ 'w', 'f', 'R', 't' }) |cmd| try std.testing.expectEqual(c.SQLITE_BUSY, try child.run(cmd));
    try std.testing.expectEqual(c.SQLITE_OK, try child.run('p'));
    try std.testing.expectEqual(c.SQLITE_OK, try child.run('r'));
    // The pin never blocks the set's own writes, checkpoints included.
    try conn.autocommit("insert into main.t(v) values ('b')");
    try std.testing.expectEqual(@as(i64, 3), try rowCount(conn, "select count(*) from main.t"));
    conn.close();

    // The last close released it.
    try std.testing.expectEqual(c.SQLITE_OK, try child.run('w'));
    try std.testing.expectEqual(c.SQLITE_OK, try child.run('t'));
}

test "pin: a connection outside the protocol in the same process waits for the last handle of the process to close" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();

    const a = try cwal.Conn.open(set.slice(), writer);
    const b = try cwal.Conn.open(set.slice(), writer);
    try a.autocommit("insert into main.t(v) values ('a')");
    try b.autocommit("insert into main.t(v) values ('b')");
    var o = try Outside.open(set.paths[0]);
    defer o.close();
    try std.testing.expectEqual(c.SQLITE_BUSY, o.write());
    try std.testing.expectEqual(c.SQLITE_BUSY, o.checkpoint(c.SQLITE_CHECKPOINT_FULL));
    try std.testing.expectEqual(c.SQLITE_OK, o.checkpoint(c.SQLITE_CHECKPOINT_PASSIVE));
    try std.testing.expectEqual(c.SQLITE_OK, o.read());
    // One handle closes: the other's pin remains.
    a.close();
    try std.testing.expectEqual(c.SQLITE_BUSY, o.write());
    try b.autocommit("insert into main.t(v) values ('c')");
    b.close();
    try std.testing.expectEqual(c.SQLITE_OK, o.write());
}

test "pin: every handle pins each member as it maps it, a reader too, until it detaches the member or closes" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();

    // A writer's first open writes the members' marker tables.
    (try cwal.Conn.open(set.slice(), writer)).close();
    // The first open removes every member's wal-index (`recover`), and its
    // first read rebuilds it under the write lock.
    const first = try cwal.Conn.open(set.slice(), .{ .mode = .cwal, .role = .reader, .busy_timeout_ms = 0 });
    var o = try Outside.open(set.paths[1]);
    defer o.close();
    try std.testing.expectEqual(c.SQLITE_BUSY, o.write());
    // A later handle that has only opened keeps the pin.
    const reader = try cwal.Conn.open(set.slice(), .{ .mode = .cwal, .role = .reader, .busy_timeout_ms = 0 });
    first.close();
    try std.testing.expectEqual(c.SQLITE_BUSY, o.write());
    // A detach releases the pin on that member. (mw P1 covers the attach.)
    try reader.detachMember(1, .release);
    try std.testing.expectEqual(c.SQLITE_OK, o.write());
    var main = try Outside.open(set.paths[0]);
    defer main.close();
    try std.testing.expectEqual(c.SQLITE_BUSY, main.write());
    reader.close();
    try std.testing.expectEqual(c.SQLITE_OK, main.write());
}

test "pin: a handle's death releases it" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    var child = try Foreign.spawn(&set);

    try std.testing.expectEqual(c.SQLITE_OK, try child.run('H'));
    var o = try Outside.open(set.paths[0]);
    defer o.close();
    try std.testing.expectEqual(c.SQLITE_BUSY, o.write());
    child.kill();
    try std.testing.expectEqual(c.SQLITE_OK, o.read());
    // The kernel dropped the dead process's pin with its other locks.
    try std.testing.expectEqual(c.SQLITE_OK, o.checkpoint(c.SQLITE_CHECKPOINT_FULL));
    o.close();
    o = try Outside.open(set.paths[0]);
    // A new handle recovers the set and sees the dead handle's commit.
    const conn = try cwal.Conn.open(set.slice(), writer);
    defer conn.close();
    try std.testing.expectEqual(@as(i64, 1), try rowCount(conn, "select count(*) from main.t where v = 'foreign handle'"));
    try conn.autocommit("insert into main.t(v) values ('after')");
    try std.testing.expectEqual(c.SQLITE_BUSY, o.write());
}

test "pin: without it, a connection outside the protocol writes while a handle is open (mutation)" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    const saved = cwal.fault.mutate;
    cwal.fault.mutate = "no-write-lock-pin";
    defer cwal.fault.mutate = saved;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();

    const conn = try cwal.Conn.open(set.slice(), writer);
    defer conn.close();
    try conn.autocommit("insert into main.t(v) values ('a')");
    var o = try Outside.open(set.paths[0]);
    defer o.close();
    try std.testing.expectEqual(c.SQLITE_OK, o.write());
}

/// Opens and closes another connection to member 0 in this process: a
/// second handle of the set, then one outside the protocol. close(2) on any
/// descriptor of a file drops every POSIX lock the process holds on it, so
/// neither may close a `-shm` descriptor of its own (cwal.zig
/// `readShmHead`, called only when no other handle of this set in this
/// process has the members mapped; SQLite keeps one `-shm` descriptor per
/// file and process). Returns another process's write afterwards.
fn writeAfterSameProcessCloses(set: *Set, child: *Foreign) !c_int {
    const a = try cwal.Conn.open(set.slice(), writer);
    defer a.close();
    try a.autocommit("insert into main.t(v) values ('a')");
    try std.testing.expectEqual(c.SQLITE_BUSY, try child.run('w'));
    const b = try cwal.Conn.open(set.slice(), writer);
    _ = try rowCount(b, "select count(*) from main.t");
    b.close();
    var o = try Outside.open(set.paths[0]);
    try std.testing.expectEqual(c.SQLITE_OK, o.read());
    o.close();
    return child.run('w');
}

test "pin: another connection of this process opening and closing a member keeps the pin" {
    registerOnce();
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    var child = try Foreign.spawn(&set);
    defer child.stop();
    try std.testing.expectEqual(c.SQLITE_BUSY, try writeAfterSameProcessCloses(&set, &child));
    // The handle's close released it.
    try std.testing.expectEqual(c.SQLITE_OK, try child.run('w'));
}

test "pin: a second handle that closes its own -shm descriptor drops the process's pin (mutation)" {
    if (!cwal.hooks) return error.SkipZigTest;
    registerOnce();
    const saved = cwal.fault.mutate;
    cwal.fault.mutate = "heads-despite-handle";
    defer cwal.fault.mutate = saved;
    var set: Set = undefined;
    try set.init();
    defer set.deinit();
    var child = try Foreign.spawn(&set);
    defer child.stop();
    try std.testing.expectEqual(c.SQLITE_OK, try writeAfterSameProcessCloses(&set, &child));
}
