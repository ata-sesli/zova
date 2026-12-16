//! Writer handles and N read-only reader handles on one database set,
//! checked out and returned by caller threads.
//!
//! Every handle is an ordinary `Database` opened from the same path and
//! options. The writers open read-write; the readers open read-only. On
//! plain WAL a pool has one writer, and its `begin` starts an immediate
//! transaction, so a write transaction takes the write lock before it reads.
//! On CWAL a pool may have up to 64 writers (`PoolOptions.writer_count`),
//! and a writer's `begin` is an ordinary optimistic begin (#315): writers on
//! disjoint members commit at once, and a conflict ends in `error.Conflict`.
//! `beginImmediate` keeps its meaning on both. A checkout hands one handle
//! to one caller until that caller releases it; the pool starts no threads
//! of its own.
//!
//! `Checkout` is the slot bookkeeping, shared with the C ABI pool in
//! `c_api/pool.zig`, which owns C database handles instead of `Database`
//! values.

const std = @import("std");
const zova = @import("zova.zig");
const sqlite = @import("sqlite.zig");
const notify = @import("notify.zig");

const Database = zova.Database;
const Error = zova.Error;
const ExtensionRegistry = zova.ExtensionRegistry;

/// Readers a pool opens when the caller asks for 0.
pub const default_reader_count: u32 = 4;
/// Most readers one pool may open.
pub const max_reader_count: u32 = 64;
/// Most writers one pool may open: a CWAL set's writer slots (D20).
pub const max_writer_count: u32 = 64;
/// Busy timeout of every pool handle when the caller asks for 0.
pub const default_busy_timeout_ms: u32 = 5000;

/// Options of `Pool.open`, applied to every handle of the pool.
pub const PoolOptions = struct {
    /// Number of read-only reader handles; 0 selects `default_reader_count`.
    /// The count is fixed for the life of the pool.
    reader_count: u32 = 0,
    /// Number of writer handles; 0 selects 1. More than one needs a CWAL
    /// set (`error.InvalidArgument` on plain WAL) and at most 64. Each
    /// takes one of the set's writer slots.
    writer_count: u32 = 0,
    /// Open every handle, the writer included, read-only. Writes through the
    /// writer then fail with `error.ReadOnly`.
    read_only: bool = false,
    /// SQLite busy timeout of every handle; 0 selects
    /// `default_busy_timeout_ms`. Use `Database.setBusyTimeout` on a checked
    /// out handle to change one handle.
    busy_timeout_ms: u32 = 0,
    /// Extension code available to every handle; null selects the bundled
    /// extensions.
    extensions: ?ExtensionRegistry = null,
};

/// How long a checkout waits for a free handle. `null` waits until one is
/// free; 0 fails at once when none is.
pub const Timeout = ?u32;

/// Reject what a pool cannot serve: an in-memory database is private to one
/// SQLite connection, so N+1 handles would be N+1 unrelated databases.
pub fn validatePath(path: []const u8) Error!void {
    if (path.len == 0 or std.mem.eql(u8, path, ":memory:")) return error.InvalidArgument;
}

/// Resolve the reader count and busy timeout defaults.
pub fn resolveReaderCount(requested: u32) Error!u32 {
    if (requested == 0) return default_reader_count;
    if (requested > max_reader_count) return error.InvalidArgument;
    return requested;
}

/// Resolve the writer count default; whether the set may have several
/// writers is checked once the first one is open (`checkWriterCount`).
pub fn resolveWriterCount(requested: u32) Error!u32 {
    if (requested == 0) return 1;
    if (requested > max_writer_count) return error.InvalidArgument;
    return requested;
}

/// Several writers need a CWAL set: on plain WAL one writer holds the write
/// lock at a time.
pub fn checkWriterCount(first_writer: *const Database, writer_count: u32) Error!void {
    if (writer_count > 1 and first_writer.commitProtocol() != .cwal) return error.InvalidArgument;
}

/// The message for a writer count `checkWriterCount` or
/// `resolveWriterCount` refused.
pub const writer_count_message = "writer_count must be at most 64, and more than 1 needs a CWAL database";

pub fn resolveBusyTimeout(requested: u32) Error!u32 {
    if (requested == 0) return default_busy_timeout_ms;
    if (requested > std.math.maxInt(c_int)) return error.InvalidArgument;
    return requested;
}

/// Open one pool member. A writer's `begin` is immediate on plain WAL
/// (`Database.immediate_begin`); readers open read-only.
pub fn openMember(path: [:0]const u8, role: enum { writer, reader }, read_only: bool, busy_timeout_ms: u32, registry: ExtensionRegistry) Error!Database {
    var db = try Database.openWithOptionsAndExtensions(path, .{
        .read_only = read_only or role == .reader,
        .busy_timeout_ms = busy_timeout_ms,
    }, registry);
    if (role == .writer) db.immediate_begin = true;
    return db;
}

/// Roll back a transaction a caller left open on a handle it releases, so the
/// next caller starts in autocommit mode and the snapshot does not pin the WAL.
/// A `Conflict` that awaits its rollback gets it.
pub fn resetForRelease(db: *Database) void {
    if (sqlite.c.sqlite3_get_autocommit(db.sqlite_db.handle) != 0 and !db.sqlite_db.conflicted()) {
        // Nothing pends here unless the transaction ended on the raw SQLite
        // handle, where Zova does not see how.
        return db.notifications.rollback();
    }
    db.rollback() catch {
        // A failed ROLLBACK leaves SQLite's own transaction state; clear the
        // notification scopes so the next caller does not inherit them.
        db.notifications.rollback();
    };
}

/// Free-slot bookkeeping of `writer_count` writers and `reader_count`
/// readers. Waiting callers sleep on a condition variable; nothing here
/// touches SQLite.
pub const Checkout = struct {
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    /// Bit i set: reader i is checked out.
    readers_out: u64 = 0,
    reader_count: u32,
    /// Bit i set: writer i is checked out.
    writers_out: u64 = 0,
    writer_count: u32 = 1,

    pub fn init(reader_count: u32, writer_count: u32) Checkout {
        std.debug.assert(reader_count > 0 and reader_count <= max_reader_count);
        std.debug.assert(writer_count > 0 and writer_count <= max_writer_count);
        return .{ .reader_count = reader_count, .writer_count = writer_count };
    }

    fn allMask(count: u32) u64 {
        return if (count == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(count)) - 1;
    }

    fn io() std.Io {
        return std.Io.Threaded.global_single_threaded.io();
    }

    /// Check out a free reader slot, waiting up to `timeout`. Fails with
    /// `error.Busy` when the timeout passes first.
    pub fn acquireReader(self: *Checkout, timeout: Timeout) Error!u32 {
        const all = allMask(self.reader_count);
        self.mutex.lockUncancelable(io());
        defer self.mutex.unlock(io());
        const deadline = startDeadline(timeout);
        while (self.readers_out == all) try self.wait(deadline);
        const slot: u32 = @intCast(@ctz(~self.readers_out));
        self.readers_out |= @as(u64, 1) << @intCast(slot);
        return slot;
    }

    /// Check out a free writer slot, waiting up to `timeout`.
    pub fn acquireWriter(self: *Checkout, timeout: Timeout) Error!u32 {
        const all = allMask(self.writer_count);
        self.mutex.lockUncancelable(io());
        defer self.mutex.unlock(io());
        const deadline = startDeadline(timeout);
        while (self.writers_out == all) try self.wait(deadline);
        const slot: u32 = @intCast(@ctz(~self.writers_out));
        self.writers_out |= @as(u64, 1) << @intCast(slot);
        return slot;
    }

    pub fn releaseReader(self: *Checkout, slot: u32) void {
        self.mutex.lockUncancelable(io());
        defer self.mutex.unlock(io());
        const bit = @as(u64, 1) << @intCast(slot);
        std.debug.assert(self.readers_out & bit != 0);
        self.readers_out &= ~bit;
        self.condition.broadcast(io());
    }

    pub fn releaseWriter(self: *Checkout, slot: u32) void {
        self.mutex.lockUncancelable(io());
        defer self.mutex.unlock(io());
        const bit = @as(u64, 1) << @intCast(slot);
        std.debug.assert(self.writers_out & bit != 0);
        self.writers_out &= ~bit;
        self.condition.broadcast(io());
    }

    /// Lock the bookkeeping when no handle is checked out, so the caller can
    /// change or close every handle while checkouts wait. Fails with
    /// `error.Misuse` while any handle is checked out. Pair with `unlockIdle`.
    pub fn lockIdle(self: *Checkout) Error!void {
        self.mutex.lockUncancelable(io());
        if (self.writers_out != 0 or self.readers_out != 0) {
            self.mutex.unlock(io());
            return error.Misuse;
        }
    }

    pub fn unlockIdle(self: *Checkout) void {
        self.mutex.unlock(io());
    }

    const Deadline = union(enum) { none, never, at: std.Io.Clock.Timestamp };

    fn startDeadline(timeout: Timeout) Deadline {
        const ms = timeout orelse return .never;
        if (ms == 0) return .none;
        return .{ .at = std.Io.Clock.Timestamp.fromNow(io(), .{ .raw = .fromMilliseconds(ms), .clock = .awake }) };
    }

    fn wait(self: *Checkout, deadline: Deadline) Error!void {
        const timeout: std.Io.Timeout = switch (deadline) {
            .none => return error.Busy,
            .never => .none,
            .at => |at| .{ .deadline = at },
        };
        self.condition.waitTimeout(io(), &self.mutex, timeout) catch return error.Busy;
    }
};

/// Point every handle of a pool at the pool's subscriptions, so a
/// notification committed on one handle reaches subscriptions made through
/// any of them, or through the pool.
pub fn shareNotifications(db: *Database, subscriptions: *notify.Subscriptions) void {
    db.notifications.shared = subscriptions;
}

/// Writers (one on plain WAL, up to 64 on CWAL) and N read-only readers on
/// one database set.
///
/// Handles are checked out by caller threads with `acquireReader` and
/// `acquireWriter` and handed back with `release`. A checked-out handle
/// belongs to one thread until it is released; the pool itself may be
/// shared by any number of threads.
///
/// The handles share one set of notification subscriptions: a notification
/// committed on any handle is delivered to subscriptions made with `listen`
/// on the pool or on any of its handles.
pub const Pool = struct {
    allocator: std.mem.Allocator,
    checkout: Checkout,
    writers: []Database,
    readers: []Database,
    subscriptions: notify.Subscriptions,

    /// Open the pool on an existing database file. Every handle gets the same
    /// options and extension code. In-memory databases are refused with
    /// `error.InvalidArgument`.
    pub fn open(allocator: std.mem.Allocator, path: [:0]const u8, options: PoolOptions) Error!*Pool {
        try validatePath(path);
        const reader_count = try resolveReaderCount(options.reader_count);
        const writer_count = try resolveWriterCount(options.writer_count);
        const busy_timeout_ms = try resolveBusyTimeout(options.busy_timeout_ms);
        const registry = options.extensions orelse zova.bundledExtensionRegistry();

        const self = allocator.create(Pool) catch return error.OutOfMemory;
        errdefer allocator.destroy(self);
        const readers = allocator.alloc(Database, reader_count) catch return error.OutOfMemory;
        errdefer allocator.free(readers);
        const writers = allocator.alloc(Database, writer_count) catch return error.OutOfMemory;
        errdefer allocator.free(writers);

        var writers_opened: usize = 0;
        errdefer for (writers[0..writers_opened]) |*writer| writer.deinit();
        while (writers_opened < writer_count) : (writers_opened += 1) {
            writers[writers_opened] = try openMember(path, .writer, options.read_only, busy_timeout_ms, registry);
            if (writers_opened == 0) checkWriterCount(&writers[0], writer_count) catch |err| {
                writers[0].deinit();
                return err;
            };
        }
        var opened: usize = 0;
        errdefer for (readers[0..opened]) |*reader| reader.deinit();
        while (opened < reader_count) : (opened += 1) {
            readers[opened] = try openMember(path, .reader, options.read_only, busy_timeout_ms, registry);
        }

        self.* = .{
            .allocator = allocator,
            .checkout = Checkout.init(reader_count, writer_count),
            .writers = writers,
            .readers = readers,
            .subscriptions = notify.Subscriptions.init(std.heap.c_allocator),
        };
        for (self.writers) |*writer| shareNotifications(writer, &self.subscriptions);
        for (self.readers) |*reader| shareNotifications(reader, &self.subscriptions);
        return self;
    }

    /// Close every handle. Fails with `error.Misuse` while any handle is
    /// checked out. Subscriptions made with `listen` must be closed first.
    pub fn deinit(self: *Pool) Error!void {
        try self.checkout.lockIdle();
        for (self.writers) |*writer| writer.deinit();
        for (self.readers) |*reader| reader.deinit();
        self.subscriptions.deinit();
        const allocator = self.allocator;
        allocator.free(self.writers);
        allocator.free(self.readers);
        allocator.destroy(self);
    }

    pub fn readerCount(self: *const Pool) u32 {
        return @intCast(self.readers.len);
    }

    pub fn writerCount(self: *const Pool) u32 {
        return @intCast(self.writers.len);
    }

    /// Subscribe to notifications committed on any handle of the pool,
    /// without checking a handle out. Safe to call from any thread; the
    /// subscription may be received from and closed on any thread.
    pub fn listen(self: *Pool, channel: []const u8) Error!zova.NotificationSubscription {
        return self.subscriptions.listen(channel);
    }

    /// Check out a free reader, waiting up to `timeout` milliseconds (null:
    /// until one is free). Fails with `error.Busy` when none frees in time.
    pub fn acquireReader(self: *Pool, timeout: Timeout) Error!*Database {
        const slot = try self.checkout.acquireReader(timeout);
        return &self.readers[slot];
    }

    /// Check out a free writer, waiting up to `timeout` milliseconds (null:
    /// until one is free). Fails with `error.Busy` when none frees in time.
    pub fn acquireWriter(self: *Pool, timeout: Timeout) Error!*Database {
        const slot = try self.checkout.acquireWriter(timeout);
        return &self.writers[slot];
    }

    /// Hand back a checked-out handle. A transaction still open on it is
    /// rolled back. The caller must not use `db` afterwards.
    pub fn release(self: *Pool, db: *Database) void {
        resetForRelease(db);
        const writers = @intFromPtr(self.writers.ptr);
        if (@intFromPtr(db) >= writers and @intFromPtr(db) < writers + self.writers.len * @sizeOf(Database)) {
            return self.checkout.releaseWriter(@intCast((@intFromPtr(db) - writers) / @sizeOf(Database)));
        }
        const base = @intFromPtr(self.readers.ptr);
        const offset = @intFromPtr(db) - base;
        std.debug.assert(@intFromPtr(db) >= base and offset < self.readers.len * @sizeOf(Database));
        self.checkout.releaseReader(@intCast(offset / @sizeOf(Database)));
    }

    /// Select object compression on every handle. Fails with `error.Misuse`
    /// while any handle is checked out.
    pub fn setObjectCompression(self: *Pool, compression: zova.ObjectCompression) Error!void {
        try self.checkout.lockIdle();
        defer self.checkout.unlockIdle();
        for (self.writers) |*writer| writer.setObjectCompression(compression);
        for (self.readers) |*reader| reader.setObjectCompression(compression);
    }
};
