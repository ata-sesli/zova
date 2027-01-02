//! Thin SQLite wrapper for Zova v0.
//!
//! This module deliberately stays close to SQLite's C API. It owns database
//! and statement handles, maps a small set of common result codes into Zig
//! errors, exposes explicit transaction helpers, and keeps raw SQLite access
//! available through `sqlite.c`.
//!
//! Object storage, vector storage, migrations, Zova system tables, ORM
//! behavior, query building, async behavior, and connection pooling are
//! intentionally absent from this module today. Plain SQLite usage should not
//! require Zova-specific schema setup.
//!
//! The stable v0 package surface is `zova.sqlite`. Database paths stay
//! zero-terminated, `deinit` keeps assert-style close behavior, transaction
//! helpers stay manual, and raw result-code/debug needs should use
//! `errorMessage()` or the public `sqlite.c` escape hatch.
//!
//! Zova v0 is not a stricter, distributed, or more concurrent SQL dialect. It
//! does not alter SQLite PRAGMAs on open; callers remain responsible for
//! connection settings such as journal mode, synchronous mode, and foreign
//! keys. The vendored SQLite build keeps FTS5 enabled and relies on modern
//! SQLite's built-in JSON support.

const std = @import("std");

/// Raw SQLite C bindings.
///
/// Zova keeps this public on purpose: the wrapper below covers the common
/// v0 lifecycle, statement, and transaction paths, but callers can still drop
/// down to SQLite directly when they need an API Zova does not wrap yet.
pub const c = @import("sqlite_c");
pub const Footprint = @import("database/footprint.zig").Footprint;

/// Error set for the small public SQLite wrapper.
///
/// The wrapper maps common SQLite result codes to named Zig errors and folds
/// everything else into `SqliteError` until Zova needs more detail.
pub const Error = error{
    SqliteError,
    InvalidArgument,
    Busy,
    /// A WAL transaction that has read tried to write after another handle
    /// committed. SQLite does not wait on this: the transaction stays open but
    /// cannot write, so roll it back and run it again (`SQLITE_BUSY_SNAPSHOT`).
    BusySnapshot,
    Locked,
    Constraint,
    CantOpen,
    Misuse,
    NoMemory,
    Interrupt,
    ReadOnly,
    Corrupt,
    /// A connection's commit protocol (`Coordinator`) found its set broken
    /// (zova_error.zig).
    CommitSetBroken,
    /// A multi-writer CWAL transaction was aborted because it conflicted
    /// with another writer (zova_error.zig).
    Conflict,
    /// A Zova call's transaction named a bound store that another handle
    /// unbound meanwhile (#295, zova_error.zig).
    BoundStoreNotFound,
    /// A replicated CWAL set's backpressure policy refused a write while
    /// the replication copy lags by its limit (#361, zova_error.zig).
    ReplicationBackpressure,
    /// A tracked table's history is over a hard limit after the bounded
    /// cleanup, so the write statement was refused (#408, #413). Retry
    /// after an acknowledgement or maintenance makes progress.
    TrackingBackpressure,
};

pub fn sqlAfterTrivia(sql: []const u8) []const u8 {
    var rest = sql;
    while (rest.len != 0) {
        rest = std.mem.trimStart(u8, rest, " \t\n\r\x0b\x0c");
        if (std.mem.startsWith(u8, rest, "--")) {
            const newline = std.mem.indexOfScalar(u8, rest, '\n') orelse return "";
            rest = rest[newline + 1 ..];
        } else if (std.mem.startsWith(u8, rest, "/*")) {
            const end = std.mem.indexOf(u8, rest[2..], "*/") orelse return "";
            rest = rest[end + 4 ..];
        } else break;
    }
    return rest;
}

/// The words of one SQL statement, comments skipped: an identifier or
/// keyword, a quoted name with its quotes, or any other byte.
pub const SqlWords = struct {
    rest: []const u8,

    /// The words of `statement` from its first keyword: SQLite accepts empty
    /// statements before it.
    pub fn of(statement: *c.sqlite3_stmt) SqlWords {
        var words: SqlWords = .{ .rest = std.mem.span(c.sqlite3_sql(statement) orelse return .{ .rest = "" }) };
        while (true) {
            const before = words;
            const word = words.next() orelse return words;
            if (word[0] != ';') return before;
        }
    }

    fn next(self: *SqlWords) ?[]const u8 {
        const byte_order_mark = "\xef\xbb\xbf";
        self.rest = sqlAfterTrivia(self.rest);
        while (std.mem.startsWith(u8, self.rest, byte_order_mark)) self.rest = sqlAfterTrivia(self.rest[byte_order_mark.len..]);
        if (self.rest.len == 0) return null;
        var end: usize = 1;
        switch (self.rest[0]) {
            '"', '\'', '`' => |quote| while (end < self.rest.len) : (end += 1) {
                if (self.rest[end] != quote) continue;
                end += 1;
                if (end == self.rest.len or self.rest[end] != quote) break;
            },
            '[' => end = if (std.mem.indexOfScalar(u8, self.rest, ']')) |close| close + 1 else self.rest.len,
            else => |first| if (isNameByte(first)) while (end < self.rest.len and isNameByte(self.rest[end])) : (end += 1) {},
        }
        defer self.rest = self.rest[end..];
        return self.rest[0..end];
    }

    /// Skip the next word if it is `keyword`.
    pub fn skip(self: *SqlWords, keyword: []const u8) bool {
        var after = self.*;
        if (!std.ascii.eqlIgnoreCase(after.next() orelse return false, keyword)) return false;
        self.* = after;
        return true;
    }

    fn isNameByte(byte: u8) bool {
        return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '$' or byte >= 0x80;
    }
};

/// A statement that nests inside a transaction, with the savepoint's name as
/// the statement spells it (`savepointNameEql`).
pub const SavepointStatement = union(enum) {
    savepoint: []const u8,
    release: []const u8,
    rollback_to: []const u8,

    fn of(statement: *c.sqlite3_stmt) ?SavepointStatement {
        // Transaction statements read no row and write nothing.
        if (c.sqlite3_column_count(statement) != 0 or c.sqlite3_stmt_readonly(statement) == 0) return null;
        var words = SqlWords.of(statement);
        if (words.skip("savepoint")) return .{ .savepoint = words.next() orelse return null };
        if (words.skip("release")) {
            _ = words.skip("savepoint");
            return .{ .release = words.next() orelse return null };
        }
        if (!words.skip("rollback")) return null;
        if (!words.skip("to")) {
            if (!words.skip("transaction")) return null;
            if (!words.skip("to")) {
                // `ROLLBACK TRANSACTION name`, perhaps with `TO`.
                _ = words.next();
                if (!words.skip("to")) return null;
            }
        }
        _ = words.skip("savepoint");
        return .{ .rollback_to = words.next() orelse return null };
    }
};

/// Whether `statement` is a `VACUUM` that rebuilds main in place:
/// `VACUUM INTO` and one of another schema are not.
fn vacuumsMain(statement: *c.sqlite3_stmt) bool {
    if (c.sqlite3_stmt_readonly(statement) != 0) return false;
    var words = SqlWords.of(statement);
    if (!words.skip("vacuum")) return false;
    if (words.skip("into")) return false;
    const schema = words.next() orelse return true;
    if (schema[0] == ';') return true;
    return !words.skip("into") and savepointNameEql(schema, "main");
}

/// Whether two spellings name the same savepoint: quotes do not count, nor
/// does ASCII case.
pub fn savepointNameEql(a: []const u8, b: []const u8) bool {
    var left: NameBytes = .of(a);
    var right: NameBytes = .of(b);
    while (left.next()) |byte| {
        if (std.ascii.toLower(byte) != std.ascii.toLower(right.next() orelse return false)) return false;
    }
    return right.next() == null;
}

/// The bytes of a name, without its quotes and their doubling.
const NameBytes = struct {
    rest: []const u8,
    quote: ?u8,

    fn of(spelled: []const u8) NameBytes {
        if (spelled.len >= 2) switch (spelled[0]) {
            '"', '\'', '`' => |quote| return .{ .rest = spelled[1 .. spelled.len - 1], .quote = quote },
            '[' => return .{ .rest = spelled[1 .. spelled.len - 1], .quote = null },
            else => {},
        };
        return .{ .rest = spelled, .quote = null };
    }

    fn next(self: *NameBytes) ?u8 {
        if (self.rest.len == 0) return null;
        const byte = self.rest[0];
        self.rest = self.rest[if (byte == self.quote) @min(2, self.rest.len) else 1..];
        return byte;
    }
};

/// Return the runtime SQLite library version used by this build.
pub fn version() []const u8 {
    return std.mem.span(c.sqlite3_libversion());
}

/// Return UTF-8 text from a SQLite scalar function or virtual table callback.
///
/// SQLite can keep a virtual table's text past the cursor's next search, inside
/// an aggregate, so a pointer into the cursor's rows is not enough (#674).
///
/// Zig cannot safely use SQLite's `SQLITE_TRANSIENT` function-pointer macro
/// directly, so this makes a SQLite-owned copy and asks SQLite to free it.
pub fn resultText(ctx: *c.sqlite3_context, value: []const u8) void {
    const raw_copy = c.sqlite3_malloc64(@intCast(value.len + 1)) orelse {
        c.sqlite3_result_error_nomem(ctx);
        return;
    };
    const copy: [*]u8 = @ptrCast(raw_copy);
    @memcpy(copy[0..value.len], value);
    copy[value.len] = 0;

    c.sqlite3_result_text64(
        ctx,
        copy,
        @intCast(value.len),
        c.sqlite3_free,
        c.SQLITE_UTF8,
    );
}

/// Return blob bytes from a SQLite scalar function callback.
///
/// Non-empty blobs are copied into SQLite-owned memory. Empty blobs use
/// SQLite's zeroblob API so they stay zero-length blobs instead of SQL NULL.
pub fn resultBlob(ctx: *c.sqlite3_context, value: []const u8) void {
    if (value.len == 0) {
        _ = c.sqlite3_result_zeroblob64(ctx, 0);
        return;
    }

    const raw_copy = c.sqlite3_malloc64(@intCast(value.len)) orelse {
        c.sqlite3_result_error_nomem(ctx);
        return;
    };
    const copy: [*]u8 = @ptrCast(raw_copy);
    @memcpy(copy[0..value.len], value);

    c.sqlite3_result_blob64(ctx, copy, @intCast(value.len), c.sqlite3_free);
}

/// Explicit SQLite open mode used when callers need to avoid SQLite's default
/// create-on-open behavior.
pub const OpenFlags = enum {
    /// Open an existing database for reads and writes.
    read_write,
    /// Open an existing database for reads only.
    read_only,
};

/// Owns one SQLite database connection.
///
/// `Database` is a thin owner around `sqlite3*`. It does not hide SQL, build
/// queries, or manage schemas. Callers prepare and execute normal SQLite SQL,
/// while Zova centralizes handle ownership and result-code mapping.
/// Scheduling hook for deterministic concurrency tests only. It runs before
/// every statement step on one connection, so a test can commit from another
/// connection between the statements of one read. It is keyed by the SQLite
/// connection, not by a `Database` value, because statements outlive moves of
/// the wrapper.
pub const StepHook = struct {
    connection: *c.sqlite3,
    context: ?*anyopaque,
    run: *const fn (?*anyopaque) void,
};

pub var before_step_hook: if (@import("builtin").is_test) ?StepHook else void = if (@import("builtin").is_test) null else {};

pub const Authorizer = *const fn (?*anyopaque, c_int, [*c]const u8, [*c]const u8, [*c]const u8, [*c]const u8) callconv(.c) c_int;

/// A cross-file commit protocol that owns a connection (the experimental
/// CWAL, database/cwal_set.zig). Installed on the connection itself, so every
/// `Database` wrapper over it routes transaction starts, commits and
/// authorizer changes through it.
pub const Coordinator = struct {
    context: *anyopaque,
    /// Whether the handle may write. SQLite does not know it: a read-only
    /// handle opens its files for writing too, for their wal-index.
    writes: bool,
    /// `Statement.step` calls that are running on the connection, one inside
    /// the other: a function that a statement calls steps statements of its
    /// own.
    depth: u32 = 0,
    /// A statement that writes started inside a query's own read
    /// (`join_statement`), and `commit_statements` has not run for it yet.
    wrote: bool = false,
    /// A `RELEASE` that should have ended the open transaction failed, and
    /// SQLite rolled back what the transaction wrote but left it open: no
    /// commit or release may succeed before a rollback (#732).
    lost: bool = false,
    /// The write that has just ended read a commit that is not on the disk,
    /// and may never be: what it found out is not told.
    unsettled: bool = false,
    /// `prepare_commit` has run for the statement that `execCommitting` runs.
    committing: bool = false,
    /// The caller's transaction is gone, or must go: every statement fails
    /// with `Conflict` until the caller's `rollback`.
    conflicted: bool = false,
    /// The open transaction must be rolled back as soon as no statement of
    /// the connection is being stepped (`loseAll`): whose it is.
    owed: ?Whose = null,
    /// See `Database.readOnWhenDropped`.
    reads_on_when_dropped: bool = false,
    /// The statements that `Statement.step` started and that have rows left.
    /// SQLite's own list also has those that its modules keep open, and blob
    /// handles. One that raw SQLite calls ended may still be here.
    open: std.ArrayList(*c.sqlite3_stmt) = .empty,
    /// A commit was undone after it had published a file (`queriesUndone`).
    /// Until the queries that were open then have ended, SQLite reads that
    /// file with what was undone. `undone_open`: those of them that have not
    /// said so yet.
    undone: bool = false,
    undone_open: std.ArrayList(*c.sqlite3_stmt) = .empty,
    /// With `undone`, before `statement` starts, or before `schema` is read
    /// without a statement: `Conflict` if it would read such a file.
    refuse_undone: *const fn (context: *anyopaque, statement: ?*c.sqlite3_stmt, schema: ?[:0]const u8) Error!void,
    /// Whether a query that was open when a commit was undone still holds a
    /// file of it.
    reads_undone: *const fn (context: *anyopaque) bool,
    /// Start a transaction; `immediate` asks for the write lock up front.
    /// `footprint` is the complete footprint of a declared transaction
    /// (database/footprint.zig), or null for an undeclared one.
    begin: *const fn (context: *anyopaque, immediate: bool, footprint: ?Footprint) Error!void,
    /// Before a statement that may commit: with `release`, the `RELEASE` of
    /// that savepoint, which commits only when it ends the transaction; or
    /// null, a `COMMIT`, or a `RELEASE` in SQL text, of any savepoint.
    prepare_commit: *const fn (context: *anyopaque, release: ?[:0]const u8) Error!void,
    /// Whether the innermost open savepoint started the transaction.
    at_start: *const fn (context: *anyopaque) bool,
    /// After that statement, whether or not it committed.
    end_commit: *const fn (context: *anyopaque) void,
    /// The error for a commit the protocol's commit hook refused.
    commit_refused: *const fn (context: *anyopaque) Error,
    /// After SQLITE_MISUSE: a message naming the member the protocol's lock
    /// gate refused for being outside the open transaction's declared
    /// footprint (#313), written into `buffer`, or null for another misuse.
    footprint_violation: *const fn (context: *anyopaque, buffer: []u8) ?[]const u8,
    /// After SQLITE_AUTH: why the protocol refused the statement, or null
    /// when it did not or has nothing to add to SQLite's message.
    denied_reason: *const fn (context: *anyopaque) ?[:0]const u8,
    /// SQLite is about to read `schema` without starting a statement: a blob
    /// handle or a backup.
    reads_schema: *const fn (context: *anyopaque, schema: []const u8) void,
    /// Whether the members that the next statements name count as read
    /// (`countReads`).
    count_reads: *const fn (context: *anyopaque, on: bool) void,
    /// Set the authorizer the protocol consults after its own checks.
    set_authorizer: *const fn (context: *anyopaque, callback: ?Authorizer, user: ?*anyopaque) void,
    /// Run a `savepoint` statement, `sql`, which starts a transaction when
    /// the connection is in autocommit mode.
    savepoint: *const fn (context: *anyopaque, sql: [:0]const u8) Error!void,
    /// Before the first step of a query (`isQuery`) or a content PRAGMA
    /// (`isContentPragma`) in autocommit mode: the protocol may open a read
    /// transaction that `statement` owns.
    begin_statement_read: *const fn (context: *anyopaque, statement: *c.sqlite3_stmt) Error!void,
    /// Before the first step of any other statement in autocommit mode: it
    /// may start a transaction, or write and commit on its own. An error
    /// fails the step before SQLite runs it. True: the protocol ran the
    /// statement itself (a transaction start it opens its own way), and the
    /// step reports it done without running it.
    begin_statement_write: *const fn (context: *anyopaque, statement: *c.sqlite3_stmt) Error!bool,
    /// Before the first step of a statement inside a query's own read
    /// (`in_statement_read`). The caller is in autocommit mode: what the
    /// statement writes commits with it, and a transaction it starts is the
    /// caller's. True: the protocol ran the statement itself.
    join_statement: *const fn (context: *anyopaque, statement: *c.sqlite3_stmt) Error!bool,
    /// Between two steps, while `wrote`: commit what the statements that
    /// ended wrote inside a query's own read, which goes on.
    commit_statements: *const fn (context: *anyopaque) Error!void,
    /// After a statement that ended, or returned its first row: SQLite may
    /// commit an open write itself as soon as its last statement ends, so
    /// the protocol prepares that commit now (#659). On an error the open
    /// write is rolled back.
    prepare_open_write: *const fn (context: *anyopaque) Error!void,
    /// For tests: whether that is prepared.
    open_write_marked: *const fn (context: *anyopaque) bool,
    /// `statement` finished or was reset, also just before it is finalized,
    /// or is a content PRAGMA at its first row:
    /// commit what it wrote, and end the read transaction it owns, if any.
    /// It is still valid. An error: what it wrote is not saved.
    end_statement_read: *const fn (context: *anyopaque, statement: *c.sqlite3_stmt) Error!void,
    /// The open transaction is a query's own read from
    /// `begin_statement_read`, not one the caller started.
    in_statement_read: *const fn (context: *anyopaque) bool,
    /// The open transaction was rolled back without a statement: end it for
    /// the protocol, as after a `ROLLBACK`. `lost`: the caller did not ask for
    /// it (`loseAll`).
    rolled_back: *const fn (context: *anyopaque, lost: bool) void,
    /// Whether the protocol, or change tracking in it, has refused a commit
    /// since the last call. A hook of the program's own may have done it.
    refused_commit: *const fn (context: *anyopaque) bool,
    /// Set the busy timeout of the protocol and of the connection.
    set_busy_timeout: *const fn (context: *anyopaque, milliseconds: u32) void,
    /// The error for a statement the protocol refused in a way SQLite
    /// reports as `SQLITE_LOCKED`, if it did.
    refusal: *const fn (context: *anyopaque) ?Error,
    /// A statement in autocommit mode failed at its first step, and SQLite
    /// ended it: true when the protocol removed the cause, so that the
    /// statement starts again (a fence its own death check recorded, #598, or
    /// another handle's commit while it waited to write, #824). Also for one
    /// inside a transaction, which stays open: a decided prepared
    /// transaction's hold refused it (#833). `tries` counts the starts that
    /// failed, from 1; the protocol sets the limit.
    recover_statement: *const fn (context: *anyopaque, tries: u8) bool,
    /// A write in autocommit mode is at its first row, which the caller has
    /// not seen: true if it read what an unfinished commit of a dead handle
    /// changes. It is rolled back then, and starts again once
    /// `recover_statement` has settled that commit. At its end that would be
    /// too late.
    reads_unfinished: *const fn (context: *anyopaque) bool,
    /// Where the protocol keeps the prepared statement for `sql`, one
    /// transaction-control statement (`execKept`), or null to prepare it
    /// this time. The protocol finalizes what it keeps before the
    /// connection closes.
    kept_statement: *const fn (context: *anyopaque, sql: [:0]const u8) ?*?*c.sqlite3_stmt,
};

const coordinator_key = "zova_commit_coordinator";

fn coordinatorOf(handle: *c.sqlite3) ?*Coordinator {
    const value = c.sqlite3_get_clientdata(handle, coordinator_key) orelse return null;
    return @ptrCast(@alignCast(value));
}

const open_allocator = std.heap.c_allocator;

/// Before a statement starts: a place in `Coordinator.open`, so that noting it
/// cannot fail after it has run.
fn reserveOpen(handle: *c.sqlite3, co: *Coordinator) Error!void {
    if (co.open.items.len < @min(co.open.capacity, co.undone_open.capacity)) return;
    var i: usize = 0;
    while (i < co.open.items.len) {
        if (isOpen(handle, co.open.items[i])) i += 1 else _ = co.open.swapRemove(i);
    }
    co.open.ensureUnusedCapacity(open_allocator, 1) catch return error.NoMemory;
    co.undone_open.ensureTotalCapacity(open_allocator, co.open.items.len + 1) catch return error.NoMemory;
}

fn noteOpen(co: *Coordinator, statement: *c.sqlite3_stmt, open: bool) void {
    const at = std.mem.indexOfScalar(*c.sqlite3_stmt, co.open.items, statement);
    if (open) {
        if (at == null) co.open.appendAssumeCapacity(statement);
    } else {
        if (at) |i| _ = co.open.swapRemove(i);
        _ = takeUndone(co, statement);
    }
}

/// Whether `statement` was open when a commit was undone, and has not said so
/// yet.
fn takeUndone(co: *Coordinator, statement: *c.sqlite3_stmt) bool {
    const at = std.mem.indexOfScalar(*c.sqlite3_stmt, co.undone_open.items, statement) orelse return false;
    _ = co.undone_open.swapRemove(at);
    return true;
}

/// A commit on `handle` failed after it had published a file, and is undone
/// (#877). Every query that is open now reads on from what is undone, or beside
/// it, so each ends with `Conflict`. That also covers a table function, which
/// can read another file than its own. An open write says itself that its rows
/// are gone.
pub fn queriesUndone(handle: *c.sqlite3) void {
    if (mutated("undone-query-goes-on")) return;
    const co = coordinatorOf(handle) orelse return;
    co.undone = true;
    co.undone_open.clearRetainingCapacity();
    for (co.open.items) |statement| {
        if (isOpen(handle, statement) and c.sqlite3_stmt_readonly(statement) != 0) co.undone_open.appendAssumeCapacity(statement);
    }
    var at = running;
    while (at) |r| : (at = r.outer) if (r.handle == handle and !r.writes) {
        r.undone = true;
    };
}

/// The error of such a query, and of what would read such a file since.
pub fn undoneRead(handle: *c.sqlite3) Error {
    _ = c.sqlite3_set_errmsg(handle, c.SQLITE_ABORT, "a commit on this handle failed and was undone; the queries that were open then must end first");
    return recordFailure(handle, error.Conflict);
}

/// Whether `statement`, which may be gone, is there and has rows left.
fn isOpen(handle: *c.sqlite3, statement: *c.sqlite3_stmt) bool {
    var at = c.sqlite3_next_stmt(handle, null);
    while (at) |s| : (at = c.sqlite3_next_stmt(handle, s)) if (s == statement) return c.sqlite3_stmt_busy(s) != 0;
    return false;
}

/// Whether any statement or blob of the connection is open, also a query of a
/// TEMP table, or one that calls the function that asks.
pub fn runsStatement(handle: *c.sqlite3) bool {
    var at = c.sqlite3_next_stmt(handle, null);
    while (at) |s| : (at = c.sqlite3_next_stmt(handle, s)) if (c.sqlite3_stmt_busy(s) != 0) return true;
    return c.sqlite3_get_autocommit(handle) == 0;
}

/// A statement of the caller's that has rows left, except `ending`. FTS5 and
/// R-Tree keep statements open that never end, so SQLite's list does not
/// answer that (#854).
pub fn openStatement(handle: *c.sqlite3, ending: *c.sqlite3_stmt) ?*c.sqlite3_stmt {
    const co = coordinatorOf(handle) orelse return null;
    return for (co.open.items) |statement| {
        if (statement != ending and isOpen(handle, statement)) break statement;
    } else null;
}

/// The commit protocol goes with its connection.
pub fn freeCoordinator(co: *Coordinator) void {
    co.open.deinit(open_allocator);
    co.undone_open.deinit(open_allocator);
}

/// How many savepoints were open at least since `watch`: whether one that was
/// open then has ended, whatever is open now under its name.
/// `Database.watchSavepoints`.
pub const SavepointWatch = struct {
    handle: *c.sqlite3,
    lowest: usize,
    outer: ?*SavepointWatch,

    pub fn end(self: *SavepointWatch) void {
        noteDepth(self.handle);
        watching = self.outer;
    }
};
threadlocal var watching: ?*SavepointWatch = null;

/// Before and after whatever may end a savepoint.
fn noteDepth(handle: *c.sqlite3) void {
    var at = watching orelse return;
    const depth: usize = @intCast(zova_savepoint_depth(handle, null));
    while (true) {
        if (at.handle == handle) at.lowest = @min(at.lowest, depth);
        at = at.outer orelse return;
    }
}

/// Follows the open transaction of a connection through every statement,
/// SQL text included: whether it committed or rolled back, and its
/// savepoints (notify.zig). SQLite's commit and rollback hooks cannot serve:
/// each has one user, and the commit hook does not run for a transaction
/// that wrote nothing. The callbacks must not use the connection.
pub const TransactionObserver = struct {
    context: *anyopaque,
    /// SQL text (`BEGIN`, `SAVEPOINT`) began a transaction, not one of the
    /// calls of `Database` below.
    started: *const fn (context: *anyopaque) void,
    /// Whether there is anything to follow. While not, only `started` is
    /// called.
    following: *const fn (context: *anyopaque) bool,
    /// Before a savepoint statement: an error fails it before it runs.
    before_savepoint: *const fn (context: *anyopaque, statement: SavepointStatement) Error!void,
    /// After it, unless it ended the transaction.
    after_savepoint: *const fn (context: *anyopaque, statement: SavepointStatement, succeeded: bool) void,
    /// The transaction ended.
    ended: *const fn (context: *anyopaque, committed: bool) void,
    /// While a write holds notifications (`holding`): after each step and
    /// each reset of a statement.
    after_statement: *const fn (context: *anyopaque, statement: *c.sqlite3_stmt, after: AfterStatement) void,
};

/// What a step or a reset did to the notifications that writes hold.
pub const AfterStatement = struct {
    /// What the statement itself wrote.
    own: enum {
        /// It has rows left: nothing is decided.
        open,
        /// It ended without an error.
        ended,
        /// It failed, or starts again: it wrote nothing.
        undone,
    },
    /// Everything written outside a transaction up to now.
    all: enum {
        /// Another write has rows left, or the caller has a transaction.
        open,
        saved,
        /// SQLite rolled it back.
        undone,
    },
};

/// What happened to the writes of other statements when one ended.
const Others = enum {
    /// Undone if the one that ended is a write that failed.
    follow,
    /// Not undone, although it failed.
    kept,
    undone,
};

/// Rolls back like `ROLLBACK`, without a statement (`zova_sqlite.c`).
extern fn zova_rollback(db: *c.sqlite3) c_int;
extern fn zova_keep_index_terms(db: *c.sqlite3) void;

/// Every connection that runs an application's writes, once it is open: a
/// failed write leaves alone what is in a full-text table's memory (#869).
pub fn keepIndexTerms(handle: *c.sqlite3) void {
    if (!mutated("index-terms-unprotected")) zova_keep_index_terms(handle);
}
extern fn zova_savepoint_depth(db: *c.sqlite3, name: ?[*:0]const u8) c_int;

/// `sqlite3_step` and `sqlite3_reset`, except that a write that fails after it
/// has returned a row takes the transaction with it (#841, `zova_sqlite.c`). A
/// test sets `keep` to take a part of the fix out.
extern fn zova_step(statement: *c.sqlite3_stmt, keep: c_int) c_int;
extern fn zova_reset(statement: *c.sqlite3_stmt, keep: c_int) c_int;

/// `sqlite3_prepare_v3`, after a schema reset that SQLite has put off (#924,
/// `zova_sqlite.c`). Nothing else prepares a statement.
pub extern fn zova_prepare(db: ?*c.sqlite3, sql: [*]const u8, len: c_int, flags: c_uint, out: *?*c.sqlite3_stmt, tail: ?*[*c]const u8) c_int;
/// The reset alone, for a call that reads the parsed schema itself.
pub extern fn zova_reset_schemas(db: ?*c.sqlite3) void;

/// Whether the last step was refused as busy before it did anything.
extern fn zova_refused(statement: *c.sqlite3_stmt) c_int;

/// The parts of `loseAll` in `zova_sqlite.c`.
extern fn zova_writes_lost(db: *c.sqlite3) void;
extern fn zova_stop_writes(db: *c.sqlite3) void;
extern fn zova_is_writing(db: *c.sqlite3) c_int;
extern fn zova_failed_keeping(statement: *c.sqlite3_stmt) c_int;
extern fn zova_has_failed(statement: *c.sqlite3_stmt) c_int;
extern fn zova_drop_index_terms(db: *c.sqlite3) void;

/// Ends a read that no statement or transaction needs (`zova_sqlite.c`).
extern fn zova_end_reads(db: *c.sqlite3) void;

fn stepMutation() c_int {
    return if (mutated("open-write-fails-alone")) 1 else if (mutated("open-write-loss-unnoticed")) 2 else if (mutated("row-text-unready")) 3 else 0;
}

/// SQLite can leave a read open that nothing needs after a failure: a virtual
/// table's module may hold a blob handle while SQLite rolls back, as the
/// R-Tree's does, and closes it too late. The next query would read that old
/// snapshot (#871). Call it after every rollback and every failed call.
fn endKeptRead(handle: *c.sqlite3) void {
    if (!mutated("read-kept")) zova_end_reads(handle);
}

fn isFailure(rc: c_int) bool {
    return rc != c.SQLITE_OK and rc != c.SQLITE_ROW and rc != c.SQLITE_DONE;
}

fn stepRaw(statement: *c.sqlite3_stmt) c_int {
    const rc = zova_step(statement, stepMutation());
    if (isFailure(rc)) endKeptRead(c.sqlite3_db_handle(statement).?);
    return rc;
}

/// `sqlite3_reset`, which ends a statement that has rows left or that SQLite
/// refused as busy.
fn resetRaw(statement: *c.sqlite3_stmt) c_int {
    const rc = zova_reset(statement, stepMutation());
    if (isFailure(rc)) endKeptRead(c.sqlite3_db_handle(statement).?);
    return rc;
}

/// Whether something is written on `handle` that is not saved yet.
fn isWriting(handle: *c.sqlite3) bool {
    return zova_is_writing(handle) != 0;
}

/// Whether a connection of this process ever owed a rollback. Until then,
/// statements check nothing more.
var any_owed: std.atomic.Value(bool) = .init(false);

/// Whose transaction is lost.
pub const Whose = enum {
    /// A statement's or a Zova call's own: its error says it.
    own,
    /// The caller's: on database files everything fails with `Conflict` until
    /// its `rollback`.
    caller,
};

/// Where a connection without a commit protocol notes that it owes a
/// rollback: the client data is one of these marks. The place is made before
/// it is needed (`reserveOwed`), so that noting it cannot fail.
const owed_key = "zova_owed_rollback";
var owed_marks: struct { no: u8 = 0, own: u8 = 0, caller: u8 = 0 } = .{};

fn reserveOwed(handle: *c.sqlite3) Error!void {
    if (coordinatorOf(handle) != null or c.sqlite3_get_clientdata(handle, owed_key) != null) return;
    if (c.sqlite3_set_clientdata(handle, owed_key, &owed_marks.no, null) != c.SQLITE_OK) return error.NoMemory;
}

/// Whose transaction the rollback that `handle` owes ends, if it owes one.
fn owedBy(handle: *c.sqlite3) ?Whose {
    if (!any_owed.load(.monotonic)) return null;
    if (coordinatorOf(handle)) |co| return co.owed;
    const mark = c.sqlite3_get_clientdata(handle, owed_key);
    if (mark == @as(?*anyopaque, &owed_marks.own)) return .own;
    if (mark == @as(?*anyopaque, &owed_marks.caller)) return .caller;
    return null;
}

fn setOwed(handle: *c.sqlite3, whose: ?Whose) void {
    if (whose != null) any_owed.store(true, .monotonic) else if (!any_owed.load(.monotonic)) return;
    if (coordinatorOf(handle)) |co| {
        co.owed = whose;
        return;
    }
    // Replacing the value of a key that is there allocates nothing.
    if (c.sqlite3_get_clientdata(handle, owed_key) == null) return;
    const mark = if (whose) |of| switch (of) {
        .own => &owed_marks.own,
        .caller => &owed_marks.caller,
    } else &owed_marks.no;
    _ = c.sqlite3_set_clientdata(handle, owed_key, mark, null);
}

/// Everything on `handle` that is not saved is gone, or has to go, and the
/// caller did not ask for it: a failure rolled it back, or left it half done.
/// The one place for that, whoever finds it:
///
/// - every write that has rows left to return fails from now on;
/// - a write that waits for a function that it calls is stopped (#859);
/// - what is still open is rolled back. A `ROLLBACK` is a statement, which an
///   interrupt or a failed allocation stops: the transaction would stay open,
///   and later writes would report success in it and be lost (#837). This one
///   fails only while a statement of the connection is being stepped, because
///   a function that the statement calls got here. Then the rollback is owed:
///   it runs when that statement returns, or before the next one, and nothing
///   else runs meanwhile;
/// - after the rollback, `rollbackDone`.
///
/// `whose` is what was open before the failure (`Before`). A loss that is
/// found again while the rollback is owed changes nothing about that.
pub fn loseAll(handle: *c.sqlite3, whose: Whose) void {
    if (!mutated("open-write-loss-unnoticed")) {
        if (mutated("one-lost-write-marked")) markOneLost(handle) else zova_writes_lost(handle);
    }
    const waits = writeWaits(handle) and !mutated("running-write-not-stopped");
    // Without autocommit, what is left can be rolled back, and nothing of it
    // can commit.
    if (waits or (c.sqlite3_get_autocommit(handle) != 0 and isWriting(handle))) zova_stop_writes(handle);
    _ = settle(handle, whose);
}

/// The mutation "one-lost-write-marked": as if only one write could be open.
// badbox-ignore zig/writes-lost-untold: the mutation; what follows where it is called tells the observer
fn markOneLost(handle: *c.sqlite3) void {
    var at = c.sqlite3_next_stmt(handle, null);
    var open: usize = 0;
    while (at) |statement| : (at = c.sqlite3_next_stmt(handle, statement)) {
        if (c.sqlite3_stmt_busy(statement) != 0 and c.sqlite3_stmt_readonly(statement) == 0) open += 1;
    }
    if (open < 2) zova_writes_lost(handle);
}

/// Roll back what is open on `handle`. Whether it is done, and not owed: then
/// whoever owes it is `whose`, unless that is noted already.
// badbox-ignore zig/raw-rollback: the mutation, in the one place that tells everyone
fn settle(handle: *c.sqlite3, whose: Whose) bool {
    const of = owedBy(handle) orelse whose;
    if (c.sqlite3_get_autocommit(handle) == 0) {
        if (mutated("rollback-by-statement-only")) {
            _ = c.sqlite3_exec(handle, "rollback", null, null, null);
        } else {
            _ = zova_rollback(handle);
        }
        if (c.sqlite3_get_autocommit(handle) == 0) {
            if (!mutated("rollback-not-owed")) setOwed(handle, of);
            return false;
        }
    }
    setOwed(handle, null);
    rollbackDone(handle, of);
    return true;
}

/// The rollback has run, and nothing is open any more.
fn rollbackDone(handle: *c.sqlite3, whose: Whose) void {
    endKeptRead(handle);
    noteDepth(handle);
    if (observerOf(handle)) |observer| observer.ended(observer.context, false);
    const co = coordinatorOf(handle) orelse return;
    const waits_for_caller = whose == .caller and !co.reads_on_when_dropped and !mutated("lost-transaction-goes-on");
    co.rolled_back(co.context, waits_for_caller);
    if (waits_for_caller) co.conflicted = true;
}

/// Whether the caller has a transaction open, and not only a query. While a
/// rollback is owed, whether the transaction that it ends is the caller's:
/// autocommit says nothing then.
fn callerTransaction(handle: *c.sqlite3) bool {
    return callerTransactionOf(handle, coordinatorOf(handle));
}

fn callerTransactionOf(handle: *c.sqlite3, co: ?*Coordinator) bool {
    if (owedBy(handle)) |whose| if (!mutated("single-write-counts-as-callers-transaction")) return whose == .caller;
    if (c.sqlite3_get_autocommit(handle) != 0) return false;
    const hidden = if (co) |coord| coord.in_statement_read(coord.context) else false;
    return !hidden or mutated("hidden-read-counts-as-transaction");
}

/// What a call may lose: read before it, since the engine switches autocommit
/// on again when it rolls back by itself.
pub const Before = struct {
    /// The caller has a transaction open.
    callers: bool,
    /// Something is written and not saved yet, also outside a transaction.
    writing: bool,
    co: ?*Coordinator,

    fn of(handle: *c.sqlite3) Before {
        return .with(handle, coordinatorOf(handle));
    }

    fn with(handle: *c.sqlite3, co: ?*Coordinator) Before {
        return .{ .callers = callerTransactionOf(handle, co), .writing = isWriting(handle), .co = co };
    }

    /// Whether that is gone now.
    fn gone(self: Before, handle: *c.sqlite3) bool {
        if (self.callers) return !callerTransactionOf(handle, self.co);
        return self.writing and !isWriting(handle);
    }

    /// It is, and the caller did not ask for it.
    fn lost(self: Before, handle: *c.sqlite3) void {
        if (self.callers or writeWaits(handle)) return loseAll(handle, if (self.callers) .caller else .own);
        // The engine ended the write. A query's own read may be open, and
        // goes on.
        if (mutated("one-lost-write-marked")) markOneLost(handle) else if (!mutated("open-write-loss-unnoticed")) zova_writes_lost(handle);
        endKeptRead(handle);
        if (observerOf(handle)) |observer| observer.ended(observer.context, false);
    }

    /// The caller's `commit` or `release` failed with `err`. If its
    /// transaction is gone with that, whether what follows waits for the
    /// caller's `rollback`.
    fn commitFailed(self: Before, handle: *c.sqlite3, err: Error) Error {
        if (mutated("refused-commit-asked")) return err;
        return self.failedWith(handle, err);
    }

    /// A call that is no step failed with `err`.
    fn failedWith(self: Before, handle: *c.sqlite3, err: Error) Error {
        if (self.gone(handle)) self.lost(handle);
        return err;
    }
};

/// The error of a write that went on after a rollback inside it
/// (`Running.lostPart`).
fn partLost(handle: *c.sqlite3) Error {
    _ = c.sqlite3_set_errmsg(handle, c.SQLITE_ABORT, "a read inside this write failed, and what the write had changed before is not saved");
    return recordFailure(handle, error.Conflict);
}

/// Whether a statement that was running ended with `rc` because an earlier
/// failure had rolled back what it wrote (`zova_writes_lost`). What was written
/// since is saved.
fn isLostWrite(statement: *c.sqlite3_stmt, rc: c_int) bool {
    return rc & 0xff == c.SQLITE_ABORT and c.sqlite3_stmt_readonly(statement) == 0;
}

/// After a prepare, the end of a statement or a call of a blob handle, with
/// SQLite's result `rc`. If SQLite rolled back everything for it, as it does
/// when it has no memory, what follows must not be saved without what came
/// before: on database files it fails until the caller's `rollback` (#837).
fn checkLost(handle: *c.sqlite3, before: Before, rc: c_int) void {
    if (rc == c.SQLITE_OK) return;
    endKeptRead(handle);
    if (!before.gone(handle)) return;
    if (askedFor(handle, rc)) return rolledBackBySql(handle, before);
    before.lost(handle);
}

/// A prepare returned `rc`. It can lose the transaction: the engine may have
/// to read the tables' definitions again.
fn prepareResult(handle: *c.sqlite3, before: Before, rc: c_int) Error!void {
    if (rc == c.SQLITE_OK) return;
    var err = failed(handle, rc);
    // The definitions it had to read are in a file whose last commit was
    // undone under an open query, and its pages may be gone. The file itself
    // is whole.
    if (rc & 0xff == c.SQLITE_CORRUPT or rc & 0xff == c.SQLITE_NOTADB) if (coordinatorOf(handle)) |co| {
        if (co.undone and co.reads_undone(co.context) and !mutated("undone-schema-corrupt")) err = undoneRead(handle);
    };
    if (!mutated("prepare-unchecked")) checkLost(handle, before, rc);
    return err;
}

/// Whether the SQL asked for the rollback that came with the failure `rc`. A
/// constraint does that only there: `ON CONFLICT ROLLBACK`, `RAISE(ROLLBACK)`,
/// and a commit that a hook refuses. If SQLite cannot undo a statement that
/// broke any other constraint, `rc` is the error of the undo. A write that
/// waits for a function has not asked for anything.
fn askedFor(handle: *c.sqlite3, rc: c_int) bool {
    return rc & 0xff == c.SQLITE_CONSTRAINT and !writeWaits(handle);
}

/// `ON CONFLICT ROLLBACK` or `RAISE(ROLLBACK)` rolled everything back. In a
/// transaction that is what the caller wants. Outside one, on database files,
/// the open writes were each to be saved, and say that they are not.
fn rolledBackBySql(handle: *c.sqlite3, before: Before) void {
    if (!before.callers) {
        if (coordinatorOf(handle) != null and !mutated("rollback-by-sql-unnoticed")) zova_writes_lost(handle);
    } else if (observerOf(handle)) |observer| observer.ended(observer.context, false);
}

/// Before a statement, or a call that looks at the transaction: do the
/// rollback that `handle` owes, or refuse.
fn settleOwed(handle: *c.sqlite3) Error!void {
    const whose = owedBy(handle) orelse return;
    if (!settle(handle, whose)) return transactionLost(handle);
}

/// The error of a statement that may not run, or whose work is gone, since
/// everything it belongs to is rolled back.
fn transactionLost(handle: *c.sqlite3) Error {
    _ = c.sqlite3_set_errmsg(handle, c.SQLITE_ABORT, "a call failed and could not be undone by itself, so the whole transaction is rolled back");
    return recordFailure(handle, if (coordinatorOf(handle) != null) error.Conflict else error.SqliteError);
}

/// The error of a write with rows left to return whose changes an earlier
/// failure undid (`isLostWrite`).
fn writeLost(handle: *c.sqlite3) Error {
    _ = c.sqlite3_set_errmsg(handle, c.SQLITE_ABORT, "another statement failed while this write was open, and what this write had changed was undone with it");
    return recordFailure(handle, if (coordinatorOf(handle) != null) error.Conflict else error.SqliteError);
}

fn mutated(name: []const u8) bool {
    return @import("database/cwal_set.zig").mutated(name);
}

/// Who started the transaction that a savepoint of a Zova call is part of
/// (`Database.startSavepoint`).
pub const TransactionOwner = enum {
    /// The savepoint did: the transaction is the call's own to end.
    call,
    /// A query's own read: the call runs inside that query.
    query,
    caller,
};

/// How many notifications writes hold, on every connection of the process.
/// Statements ask their observer only while there is one.
pub var holding: std.atomic.Value(usize) = .init(0);

/// The steps that run on this thread, one inside the other.
const Running = struct {
    handle: *c.sqlite3,
    /// Null for a function of Zova's that may write inside a write
    /// (`OwnFunction`).
    statement: ?*c.sqlite3_stmt,
    writes: bool,
    /// SQL or a call that ran inside this step ended the transaction, with
    /// success or not: whoever asked for it knows.
    ended: bool = false,
    outer: ?*Running,
    /// Something was written before this step and is not saved yet.
    pending: bool = false,
    /// A release that began to commit the caller's transaction failed, and
    /// what was written is gone.
    release_failed: bool = false,
    /// How often SQLite had prepared the statement again when everything was
    /// last rolled back under it in this step, or -1 (`rolledBackInStep`).
    rolled_back: c_int = -1,
    /// A commit was undone inside this query's step (`queriesUndone`).
    undone: bool = false,
    /// The error of one of Zova's functions that the statement called
    /// (`functionFailed`), and its text.
    failed: ?struct { err: Error, message: []const u8 } = null,

    /// Whether a rollback under this statement took what it had written so
    /// far. SQLite starts a statement that it prepares again from the
    /// beginning, after a rollback.
    fn lostPart(self: *const Running) bool {
        return self.lostBefore() and self.rolled_back == reprepares(self.statement.?);
    }

    /// Whether a rollback under this statement took what was written before
    /// it, whatever the statement did since.
    fn lostBefore(self: *const Running) bool {
        return self.rolled_back != -1 and !mutated("lost-write-is-done");
    }
};

/// One of Zova's SQL functions or tables fails with `message`. SQLite passes
/// on only a result code: it has none for `Conflict`, and a step that ends
/// with `SQLITE_BUSY` may run again. So the statement that called it is told,
/// and its step returns these errors, which say what the caller has to do.
/// The other errors stay `SqliteError`.
pub fn functionFailed(handle: ?*c.sqlite3, err: anyerror, message: []const u8) void {
    if (mutated("function-error-dropped")) return;
    const passed: Error = switch (err) {
        error.Busy => error.Busy,
        error.Conflict => error.Conflict,
        error.Interrupt => error.Interrupt,
        else => return,
    };
    var at = running;
    while (at) |r| : (at = r.outer) if (r.handle == handle and r.statement != null) {
        r.failed = .{ .err = passed, .message = message };
        return;
    };
}

/// What `functionFailed` told the statement that failed with `rc`. Its text
/// tells it from a later error: a program's function that ran its own SQL
/// can hide the first one.
fn functionError(frame: *const Running, rc: c_int) ?Error {
    const noted = frame.failed orelse return null;
    if (rc != c.SQLITE_ERROR) return null;
    if (!std.mem.eql(u8, std.mem.span(c.sqlite3_errmsg(frame.handle)), noted.message) and !mutated("hidden-function-error-told")) return null;
    return recordFailure(frame.handle, noted.err);
}

fn reprepares(statement: *c.sqlite3_stmt) c_int {
    return c.sqlite3_stmt_status(statement, c.SQLITE_STMTSTATUS_REPREPARE, 0);
}

/// Everything on `handle` is rolled back. Each write that is being stepped and
/// goes on notes it, so that it neither saves the rest of its rows nor reports
/// success (#883): the rollback comes from a statement inside it whose error
/// it is not told, such as a read of an R-Tree's. A write that has failed
/// caused the rollback itself: its own error says what happened.
pub fn rolledBackInStep(handle: *c.sqlite3) void {
    var at = running;
    while (at) |r| : (at = r.outer) {
        if (r.handle != handle or !r.writes) continue;
        if (zova_has_failed(r.statement.?) == 0 or mutated("own-rollback-noted")) r.rolled_back = reprepares(r.statement.?);
    }
}

/// Whether a write that is being stepped on `handle` goes on without what it
/// wrote before a rollback: nothing may commit what it has written since.
pub fn lostPartInStep(handle: *c.sqlite3) bool {
    if (mutated("lost-write-commits")) return false;
    var at = running;
    while (at) |r| : (at = r.outer) if (r.handle == handle and r.writes and r.lostPart()) return true;
    return false;
}

threadlocal var running: ?*Running = null;

/// Whether a write of `handle` waits for a function that it calls.
fn writeWaits(handle: *c.sqlite3) bool {
    var at = running;
    while (at) |r| : (at = r.outer) if (r.handle == handle and r.writes) return true;
    return false;
}

/// A function of Zova's that writes while the write that calls it runs: the
/// trigram functions. What it runs is its caller's part, so `refuseInWrite`
/// looks no further out. `enter` and `leave` around it.
pub const OwnFunction = struct {
    frame: Running,
    entered: bool = false,

    pub fn enter(self: *OwnFunction, handle: *c.sqlite3) void {
        self.* = .{ .frame = .{ .handle = handle, .statement = null, .writes = false, .pending = false, .outer = running } };
        // Only the write itself may call it. A program's function that calls
        // it through a query of its own could hide its error.
        var at = running;
        while (at) |r| : (at = r.outer) if (r.handle == handle) {
            if (!r.writes and !mutated("trigram-under-a-query-exempt")) return;
            running = &self.frame;
            self.entered = true;
            return;
        };
    }

    pub fn leave(self: *OwnFunction) void {
        if (self.entered) running = self.frame.outer;
    }
};

extern fn zova_savepoint_writes(db: *c.sqlite3) c_int;

/// Give a write that waits for an `OwnFunction` a savepoint if it has none,
/// so that what the function writes is undone with it.
pub fn savepointWaitingWrites(db: *Database) Error!void {
    if (mutated("trigram-no-savepoint")) return;
    const rc = zova_savepoint_writes(db.handle);
    if (rc != c.SQLITE_OK) return failed(db.handle, rc);
}

/// An SQL function may not write or control transactions on the handle of a
/// write that calls it (#844, #857): that write would be saved or undone
/// without it, or would lose its savepoint.
fn refuseInWrite(handle: *c.sqlite3) Error!void {
    if (mutated("function-write-allowed")) return;
    var at = running;
    while (at) |r| : (at = r.outer) {
        if (r.handle != handle) continue;
        if (r.statement == null) return;
        if (r.writes and !(mutated("trigram-covers-functions") and inOwnFunction(handle))) break;
        if (mutated("function-write-innermost")) return;
    } else return;
    if (mutated("function-write-in-transaction") and callerTransaction(handle)) return;
    const filesystem = @import("database/filesystem.zig");
    _ = c.sqlite3_set_errmsg(handle, c.SQLITE_MISUSE, filesystem.write_calls_this);
    return recordFailure(handle, filesystem.writeCallsThis());
}

/// On database files, an SQL function that a query calls outside a transaction
/// may not start a savepoint: it would lie in the query's own read, and be gone
/// when the query ends (#878). Within a `withSavepoint` it is, like that one,
/// ended before.
fn refuseSavepointInQuery(handle: *c.sqlite3) Error!void {
    if (running == null or !inStatementRead(handle) or mutated("savepoint-in-query-allowed")) return;
    var called = false;
    var at = running;
    while (at) |r| : (at = r.outer) if (r.handle == handle) {
        // `refuseInWrite` has the better reason.
        if (r.writes) return;
        called = true;
    };
    if (!called or zova_savepoint_depth(handle, null) > 0) return;
    const filesystem = @import("database/filesystem.zig");
    _ = c.sqlite3_set_errmsg(handle, c.SQLITE_MISUSE, filesystem.query_calls_this);
    return recordFailure(handle, filesystem.queryCallsThis());
}

fn inOwnFunction(handle: *c.sqlite3) bool {
    var at = running;
    while (at) |r| : (at = r.outer) if (r.handle == handle and r.statement == null) return true;
    return false;
}

/// Whether `statement` writes, or begins or ends a transaction or savepoint.
fn writesOrControls(statement: *c.sqlite3_stmt) bool {
    if (c.sqlite3_stmt_readonly(statement) == 0) return true;
    if (c.sqlite3_column_count(statement) != 0) return false;
    var words = SqlWords.of(statement);
    return for ([_][]const u8{ "begin", "commit", "end", "rollback", "savepoint", "release" }) |word| {
        if (words.skip(word)) break true;
    } else false;
}

/// Whether a commit that fails at the end of `statement` is worth more to the
/// caller than `result`. `ON CONFLICT FAIL` reports a constraint and keeps the
/// rows before it, so a caller would take them for saved (#860). Any other
/// constraint leaves something to save only if it was written before
/// (`pending`).
fn saysLess(result: Error!Step, statement: *c.sqlite3_stmt, pending: bool) bool {
    if (result) |_| return true else |err| {
        return err == error.Constraint and (pending or zova_failed_keeping(statement) != 0) and !mutated("first-error-wins");
    }
}

/// The caller ended its transaction, or tried to.
fn callerEnded(handle: *c.sqlite3) void {
    if (mutated("inner-end-not-asked")) return;
    var at = running;
    while (at) |r| : (at = r.outer) {
        if (r.handle == handle) r.ended = true;
    }
}

/// The statement whose end decides whether what runs now on `handle` counts:
/// the innermost that writes. Null inside a transaction, and while only
/// queries run.
pub fn runningWrite(handle: *c.sqlite3) ?*c.sqlite3_stmt {
    if (callerTransaction(handle)) return null;
    var at = running;
    while (at) |r| : (at = r.outer) if (r.handle == handle and r.writes) return r.statement;
    return null;
}

const observer_key = "zova_transaction_observer";

/// Calls of `Database` on this thread that begin a transaction: it is not
/// SQL text that does.
threadlocal var beginning: usize = 0;

/// `statement` ran, with no transaction of the caller open before.
fn observeStart(handle: *c.sqlite3, statement: *c.sqlite3_stmt) void {
    if (beginning != 0 or c.sqlite3_get_autocommit(handle) != 0 or inStatementRead(handle)) return;
    var words = SqlWords.of(statement);
    if (!words.skip("begin") and !words.skip("savepoint") or mutated("text-begin-unseen")) return;
    const value = c.sqlite3_get_clientdata(handle, observer_key) orelse return;
    const observer: *const TransactionObserver = @ptrCast(@alignCast(value));
    observer.started(observer.context);
}

/// Whether the caller's transaction on `handle` is gone and awaits its
/// `rollback` (`Database.conflicted`).
pub fn transactionGone(handle: *c.sqlite3) bool {
    const co = coordinatorOf(handle) orelse return false;
    return (co.conflicted or co.owed == .caller) and !mutated("notify-after-loss");
}

/// The observer of `handle`'s open transaction, if one follows it.
fn observerOf(handle: *c.sqlite3) ?*const TransactionObserver {
    const value = c.sqlite3_get_clientdata(handle, observer_key) orelse return null;
    const observer: *const TransactionObserver = @ptrCast(@alignCast(value));
    return if (observer.following(observer.context)) observer else null;
}

/// The first failure SQLite reported on a connection since
/// `Database.recordFailures`, with its message copied when it happened.
/// Cleanup that runs after a failure, such as a ROLLBACK, replaces or clears
/// `sqlite3_errmsg`, so the message cannot be read back afterwards. The C ABI
/// uses this for its connection diagnostics.
pub const Failure = struct {
    err: ?Error = null,
    len: usize = 0,
    buffer: [512]u8 = undefined,

    /// The recorded message, if the recorded failure is `err`. A call that
    /// fails with another error failed for a reason this record does not
    /// describe, such as a Zova check after a failure it tolerated.
    pub fn message(self: *const Failure, err: anyerror) ?[]const u8 {
        const recorded = self.err orelse return null;
        if (@as(anyerror, recorded) != err) return null;
        return self.buffer[0..self.len];
    }
};

const failure_key = "zova_failure";

fn failureOf(handle: *c.sqlite3) ?*Failure {
    const value = c.sqlite3_get_clientdata(handle, failure_key) orelse return null;
    return @ptrCast(@alignCast(value));
}

/// Record `err`, which SQLite just reported on `handle`, unless a failure is
/// already recorded: the first failure is the cause, and later ones usually
/// come from cleanup. Copies into the record's fixed buffer, so recording
/// never allocates.
pub fn recordFailure(handle: *c.sqlite3, err: Error) Error {
    return recordFailureText(handle, err, std.mem.span(c.sqlite3_errmsg(handle)));
}

/// `recordFailure` with the message `text` instead of SQLite's.
fn recordFailureText(handle: *c.sqlite3, err: Error, text: []const u8) Error {
    const failure = failureOf(handle) orelse return err;
    if (failure.err != null) return err;
    if (text.len == 0 or std.mem.eql(u8, text, "not an error")) return err;
    var len = @min(text.len, failure.buffer.len);
    // Do not cut a UTF-8 sequence in half.
    if (len < text.len) while (len > 0 and (text[len] & 0xc0) == 0x80) : (len -= 1) {};
    @memcpy(failure.buffer[0..len], text[0..len]);
    failure.len = len;
    failure.err = err;
    return err;
}

/// A SQLite call on `handle` returned `rc`.
fn failed(handle: *c.sqlite3, rc: c_int) Error {
    // Change tracking's backpressure: RAISE(ABORT, 'TrackingBackpressure')
    // in a capture trigger (change_tracking.zig).
    if (rc & 0xff == c.SQLITE_CONSTRAINT and std.mem.eql(u8, std.mem.span(c.sqlite3_errmsg(handle)), "TrackingBackpressure"))
        return recordFailure(handle, error.TrackingBackpressure);
    if (rc & 0xff == c.SQLITE_MISUSE) {
        if (coordinatorOf(handle)) |co| {
            var buffer: [256]u8 = undefined;
            if (co.footprint_violation(co.context, &buffer)) |text| return recordFailureText(handle, error.Misuse, text);
        }
    }
    if (rc & 0xff == c.SQLITE_AUTH) {
        if (coordinatorOf(handle)) |co| {
            if (co.denied_reason(co.context)) |text| _ = c.sqlite3_set_errmsg(handle, rc, text);
        }
    }
    return recordFailure(handle, mapResultCode(rc));
}

/// A read-only statement that reads rows: SELECT, WITH or VALUES. Every
/// read-only statement with result columns counts, except an EXPLAIN and a
/// PRAGMA, so that one spelled in an unexpected way is still a query.
pub fn isQuery(statement: *c.sqlite3_stmt) bool {
    if (c.sqlite3_stmt_readonly(statement) == 0 or c.sqlite3_column_count(statement) == 0) return false;
    if (c.sqlite3_stmt_isexplain(statement) != 0) return false;
    var words = SqlWords.of(statement);
    return !words.skip("pragma");
}

/// A ROLLBACK of the whole transaction, not to a savepoint.
pub fn isRollback(statement: *c.sqlite3_stmt) bool {
    var words = SqlWords.of(statement);
    return words.skip("rollback") and SavepointStatement.of(statement) == null;
}

fn isBeginImmediate(statement: *c.sqlite3_stmt) bool {
    var words = SqlWords.of(statement);
    return words.skip("begin") and (words.skip("immediate") or words.skip("exclusive"));
}

/// `BEGIN IMMEDIATE` or `EXCLUSIVE` while a transaction is open, as SQLite
/// refuses it. SQLite would take every file's write lock first and keep them
/// (#861).
pub fn refuseBeginImmediate(handle: *c.sqlite3) Error!void {
    if (mutated("begin-immediate-refused-late")) return;
    _ = c.sqlite3_set_errmsg(handle, c.SQLITE_ERROR, "cannot start a transaction within a transaction");
    return recordFailure(handle, error.SqliteError);
}

/// A COMMIT, END or RELEASE, of any savepoint.
fn commitsOrReleases(statement: *c.sqlite3_stmt, savepoint: ?SavepointStatement) bool {
    if (savepoint) |nested| return nested == .release;
    var words = SqlWords.of(statement);
    return words.skip("commit") or words.skip("end");
}

/// Whether `statement`, in the caller's transaction, is meant to end it.
fn endsTransaction(statement: *c.sqlite3_stmt, savepoint: ?SavepointStatement, co: *Coordinator) bool {
    if (savepoint) |nested| return nested == .release and co.at_start(co.context);
    return commitsOrReleases(statement, null) or isRollback(statement);
}

/// The PRAGMAs that only read what a commit can change in the database files:
/// header values, the page counts, the schema, and the checks. Not in it:
/// connection settings, what a commit does not change (`encoding`,
/// `journal_mode`), `data_version`, which only says that something changed,
/// and any that write or cannot run in a transaction (`wal_checkpoint`).
const content_pragmas = [_][]const u8{
    "user_version", "application_id",   "schema_version",    "page_count",      "freelist_count",
    "table_info",   "table_xinfo",      "table_list",        "index_list",      "index_info",
    "index_xinfo",  "foreign_key_list", "foreign_key_check", "integrity_check", "quick_check",
};

/// A `PRAGMA` of `content_pragmas` that does not set the value. The
/// `pragma_*` table-valued functions run inside a query (`isQuery`).
pub fn isContentPragma(statement: *c.sqlite3_stmt) bool {
    if (c.sqlite3_stmt_readonly(statement) == 0) return false;
    var words = SqlWords.of(statement);
    if (!words.skip("pragma")) return false;
    var name = words.next() orelse return false;
    if (words.skip(".")) name = words.next() orelse return false;
    return for (content_pragmas) |pragma| {
        if (savepointNameEql(name, pragma)) break true;
    } else false;
}

/// Whether the transaction open on `handle` is only the read its commit
/// protocol opened for a query in autocommit mode: the caller is still in
/// autocommit mode.
pub fn inStatementRead(handle: *c.sqlite3) bool {
    const co = coordinatorOf(handle) orelse return false;
    return co.in_statement_read(co.context);
}

/// `statement` ended: its connection's commit protocol commits what it wrote
/// and ends the read transaction it opened for it, if any.
fn endStatementRead(handle: *c.sqlite3, statement: *c.sqlite3_stmt) Error!void {
    if (coordinatorOf(handle)) |co| try co.end_statement_read(co.context, statement);
}

/// Map a failed exec or step on `handle`. A commit the connection's commit
/// protocol refused in its commit hook gets the protocol's error, so exec and
/// a prepared statement report the same refusal the same way. A write from a
/// stale WAL snapshot is reported apart from an ordinary lock conflict,
/// because waiting cannot clear it.
fn connectionError(handle: *c.sqlite3, rc: c_int) Error {
    const extended = c.sqlite3_extended_errcode(handle);
    if (extended == c.SQLITE_CONSTRAINT_COMMITHOOK) {
        if (coordinatorOf(handle)) |co| return recordFailure(handle, co.commit_refused(co.context));
    }
    if (rc == c.SQLITE_BUSY and extended == c.SQLITE_BUSY_SNAPSHOT) {
        // On a multi-writer set a stale write is a conflict with another
        // writer: the whole transaction must run again.
        if (coordinatorOf(handle) != null) return recordFailure(handle, error.Conflict);
        return recordFailure(handle, error.BusySnapshot);
    }
    if (rc == c.SQLITE_LOCKED) if (coordinatorOf(handle)) |co| if (co.refusal(co.context)) |err| return recordFailure(handle, err);
    return failed(handle, rc);
}

/// A statement's connection mutex, entered. `sqlite3_column_*` enter it
/// themselves; `sqlite3_value_*` do not, so hold it while reading values
/// from `sqlite3_column_value`. The mutex is recursive: code that SQLite
/// calls back, which already holds it, may enter it again. Null (a no-op)
/// in single-thread mode.
pub const ConnectionMutex = struct {
    mutex: ?*c.sqlite3_mutex,

    pub fn enter(stmt: *c.sqlite3_stmt) ConnectionMutex {
        const mutex = c.sqlite3_db_mutex(c.sqlite3_db_handle(stmt));
        c.sqlite3_mutex_enter(mutex);
        return .{ .mutex = mutex };
    }

    pub fn leave(self: ConnectionMutex) void {
        c.sqlite3_mutex_leave(self.mutex);
    }
};

pub const Database = struct {
    handle: *c.sqlite3,
    // Engine-owned connection-local SQL facilities. Not a SQLite handle or
    // plugin author surface; cleanup runs after SQLite releases callbacks.
    extension_sql_state: ?*anyopaque = null,
    extension_sql_cleanup: ?*const fn (?*anyopaque) void = null,

    /// Open a SQLite database at `path`.
    ///
    /// `path` is zero-terminated to match SQLite's C API. Use `":memory:"` for
    /// an in-memory database. v0 intentionally keeps this as the only open API
    /// and does not add an `openZ` alias or allocator-based path helper.
    pub fn open(path: [:0]const u8) Error!Database {
        var raw_db: ?*c.sqlite3 = null;
        const rc = c.sqlite3_open(path.ptr, &raw_db);
        if (rc != c.SQLITE_OK) {
            if (raw_db) |db| {
                _ = c.sqlite3_close(db);
            }
            return mapResultCode(rc);
        }

        keepIndexTerms(raw_db.?);
        return .{ .handle = raw_db.? };
    }

    /// Open an existing SQLite database with explicit SQLite flags.
    ///
    /// Plain `open` intentionally preserves SQLite's convenient default of
    /// creating a missing file. Use this when the caller needs read-only open
    /// behavior or wants missing files to fail.
    pub fn openWithFlags(path: [:0]const u8, flags: OpenFlags) Error!Database {
        var raw_db: ?*c.sqlite3 = null;
        const sqlite_flags: c_int = switch (flags) {
            .read_write => c.SQLITE_OPEN_READWRITE,
            .read_only => c.SQLITE_OPEN_READONLY,
        };
        const rc = c.sqlite3_open_v2(path.ptr, &raw_db, sqlite_flags, null);
        if (rc != c.SQLITE_OK) {
            if (raw_db) |db| {
                _ = c.sqlite3_close(db);
            }
            return mapResultCode(rc);
        }

        keepIndexTerms(raw_db.?);
        return .{ .handle = raw_db.? };
    }

    /// Close the database connection.
    ///
    /// In v0 this asserts that all statements have already been finalized.
    /// Leaving statements alive at database close is treated as programmer
    /// misuse rather than a recoverable runtime condition. v0 does not expose
    /// a fallible close API.
    pub fn deinit(self: *Database) void {
        const rc = c.sqlite3_close(self.handle);
        std.debug.assert(rc == c.SQLITE_OK);
        if (self.extension_sql_cleanup) |cleanup| cleanup(self.extension_sql_state);
        self.extension_sql_state = null;
        self.extension_sql_cleanup = null;
    }

    /// Execute SQL that does not need bound parameters or returned rows: one
    /// `Statement` at a time, whose step refuses what may not run.
    pub fn exec(self: *Database, sql: [:0]const u8) Error!void {
        var rest: [*c]const u8 = sql.ptr;
        while (rest != null and rest[0] != 0) {
            var raw_stmt: ?*c.sqlite3_stmt = null;
            var tail: [*c]const u8 = null;
            try prepareResult(self.handle, .of(self.handle), zova_prepare(self.handle, rest, -1, 0, &raw_stmt, &tail));
            rest = tail;
            var stmt: Statement = .{ .db = self, .handle = raw_stmt orelse continue };
            defer stmt.deinit();
            while (try stmt.step() == .row) {}
        }
    }

    /// `exec` for one transaction-control statement that a connection runs
    /// again and again (`COMMIT`, `SAVEPOINT`, `RELEASE`, `ROLLBACK TO`):
    /// under a commit protocol, through the statement the protocol keeps for
    /// `sql`, prepared at first use, then stepped and reset. Parsing these
    /// on every commit cost more than running them (#303).
    pub fn execKept(self: *Database, sql: [:0]const u8) Error!void {
        const co = self.coordinator() orelse return self.exec(sql);
        const slot = co.kept_statement(co.context, sql) orelse return self.exec(sql);
        if (slot.* == null) try prepareResult(self.handle, .of(self.handle), zova_prepare(self.handle, sql.ptr, -1, c.SQLITE_PREPARE_PERSISTENT, slot, null));
        const handle = slot.*.?;
        // As `Statement.deinit`, without finalizing.
        defer {
            _ = resetRaw(handle);
            // It is done, or its step returned the error.
            endStatementRead(self.handle, handle) catch {};
        }
        var stmt: Statement = .{ .db = self, .handle = handle };
        while (try stmt.step() == .row) {}
    }

    /// Install `coordinator` on this connection, or remove it with null. It
    /// must outlive the connection or its removal; `destroy`, when given,
    /// runs once SQLite drops it (at close, or when it is replaced).
    pub fn setCoordinator(self: *Database, coordinator_value: ?*Coordinator, destroy: ?*const fn (?*anyopaque) callconv(.c) void) Error!void {
        const rc = c.sqlite3_set_clientdata(self.handle, coordinator_key, coordinator_value, destroy);
        if (rc != c.SQLITE_OK) return mapResultCode(rc);
    }

    /// Install `observer` on this connection, or remove it with null, which
    /// cannot fail. It must outlive the connection or its removal.
    pub fn setTransactionObserver(self: *Database, observer: ?*TransactionObserver) Error!void {
        const rc = c.sqlite3_set_clientdata(self.handle, observer_key, observer, null);
        if (rc != c.SQLITE_OK) return mapResultCode(rc);
    }

    /// The commit protocol that owns this connection, if any.
    pub fn coordinator(self: *const Database) ?*const Coordinator {
        return coordinatorOf(self.handle);
    }

    /// Run `sql`, which may commit, through the connection's commit
    /// protocol: `COMMIT`, or the `RELEASE` of savepoint `release`.
    fn execCommitting(self: *Database, sql: [:0]const u8, release: ?[:0]const u8) Error!void {
        const co = coordinatorOf(self.handle) orelse return self.exec(sql);
        try self.refuseInFunction();
        try settleOwed(self.handle);
        const before: Before = .of(self.handle);
        co.prepare_commit(co.context, release) catch |err| return before.commitFailed(self.handle, err);
        co.committing = true;
        defer {
            co.committing = false;
            // Without a transaction of the caller's, the markers are those of
            // an open write, which commits when it ends (#855).
            if (before.callers or mutated("markers-cleared-without-transaction")) co.end_commit(co.context);
        }
        try self.execKept(sql);
    }

    /// Attach another SQLite database under an internal schema name.
    ///
    /// This helper is intentionally narrow: the schema name must be a plain
    /// ASCII identifier (Zova derives it from a validated store name), while
    /// the path is bound as data. Zova uses this for bound stores without
    /// exposing a SQL-identifier escaping API.
    pub fn attachDatabase(self: *Database, path: []const u8, schema_name: []const u8) Error!void {
        if (!isInternalSchemaName(schema_name)) return error.InvalidArgument;

        var sql_buffer: [128]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&sql_buffer, "attach database ? as {s}", .{schema_name}, 0) catch unreachable;

        var stmt = try self.prepare(sql);
        defer stmt.deinit();

        try stmt.bindText(1, path);
        try stmt.expectDone();
    }

    /// Detach a database previously attached with `attachDatabase`.
    pub fn detachDatabase(self: *Database, schema_name: []const u8) Error!void {
        if (!isInternalSchemaName(schema_name)) return error.InvalidArgument;

        var sql_buffer: [64]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&sql_buffer, "detach database {s}", .{schema_name}, 0) catch unreachable;
        try self.exec(sql);
    }

    /// Set SQLite's connection-local query-only mode.
    ///
    /// This does not mutate the database file; it asks SQLite to reject write
    /// statements on this connection.
    pub fn setQueryOnly(self: *Database, enabled: bool) Error!void {
        if (enabled) {
            try self.exec("pragma query_only = on");
        } else {
            try self.exec("pragma query_only = off");
        }
    }

    /// Start a deferred SQLite transaction.
    ///
    /// This is a thin wrapper over `begin`; nested transaction behavior,
    /// locking, and failure modes are SQLite's normal semantics.
    pub fn begin(self: *Database) Error!void {
        try self.startsTransaction();
        beginning += 1;
        defer beginning -= 1;
        const before: Before = .of(self.handle);
        if (self.coordinator()) |co| return co.begin(co.context, false, null) catch |err| before.failedWith(self.handle, err);
        try self.exec("begin");
    }

    /// Start an immediate SQLite transaction.
    ///
    /// This acquires the write lock up front, which is often the clearer
    /// default for storage code that knows it is about to write. Locking and
    /// busy behavior follow SQLite's normal `begin immediate` semantics.
    pub fn beginImmediate(self: *Database) Error!void {
        try self.startsTransaction();
        beginning += 1;
        defer beginning -= 1;
        const before: Before = .of(self.handle);
        if (self.coordinator()) |co| return co.begin(co.context, true, null) catch |err| before.failedWith(self.handle, err);
        try self.exec("begin immediate");
    }

    /// Start a Zova-owned transaction declared with its complete footprint
    /// (database/footprint.zig). It is immediate when the footprint writes
    /// a member and deferred otherwise; without a commit protocol it is a
    /// plain `begin immediate` or `begin`. Fails with `Busy` while a
    /// statement that writes outside a transaction still runs.
    // badbox-ignore zig/autocommit-is-not-idle: the check finds the write that still runs
    pub fn beginDeclared(self: *Database, footprint: Footprint) Error!void {
        try self.startsTransaction();
        beginning += 1;
        defer beginning -= 1;
        const before: Before = .of(self.handle);
        if (self.coordinator()) |co| return co.begin(co.context, footprint.write != 0, footprint) catch |err| before.failedWith(self.handle, err);
        if (c.sqlite3_get_autocommit(self.handle) != 0 and c.sqlite3_txn_state(self.handle, null) == c.SQLITE_TXN_WRITE)
            return @import("database/filesystem.zig").writeRunning();
        try self.exec(if (footprint.write != 0) "begin immediate" else "begin");
    }

    /// Commit the active transaction using SQLite's normal `commit` semantics.
    pub fn commit(self: *Database) Error!void {
        try self.execCommitting("commit", null);
    }

    /// `Misuse` in an SQL function of a write that runs on this handle. The
    /// first thing of a call that writes, or begins or ends a transaction,
    /// before it changes anything.
    pub fn refuseInFunction(self: *Database) Error!void {
        if (mutated("function-call-unchecked")) return;
        try refuseInWrite(self.handle);
    }

    /// Before a savepoint that the caller asked for, and has to end.
    pub fn refuseSavepoint(self: *Database) Error!void {
        try refuseSavepointInQuery(self.handle);
    }

    /// Before a call that may start a transaction.
    fn startsTransaction(self: *Database) Error!void {
        try self.refuseInFunction();
        try settleOwed(self.handle);
        noteDepth(self.handle);
    }

    /// Roll back the active transaction using SQLite's normal `rollback` semantics.
    /// After `Conflict` on a CWAL set, it also succeeds with nothing to roll
    /// back. An interrupt or a lack of memory does not stop it: when it
    /// succeeds, no transaction is open.
    pub fn rollback(self: *Database) Error!void {
        try self.refuseInFunction();
        // Still open afterwards only if a statement is being stepped.
        var failure: Error = error.Misuse;
        if (!self.conflicted() and owedBy(self.handle) == null) {
            if (self.exec("rollback")) return else |err| failure = err;
            if (!self.conflicted() and !callerTransaction(self.handle)) return failure;
        }
        if (!settle(self.handle, .caller)) return failure;
        if (coordinatorOf(self.handle)) |co| {
            co.conflicted = false;
            co.rolled_back(co.context, false);
        }
        callerEnded(self.handle);
    }

    /// Whether the members that the next statements name count as read by a
    /// `begin` transaction (#546). To create a TEMP table, SQLite names every
    /// database, and for `create … if not exists` it names main if the object
    /// exists, though it reads no row of them. Off only for such statements of
    /// Zova: what they learn from a schema is checked at the commit anyway.
    pub fn countReads(self: *const Database, on: bool) void {
        if (self.coordinator()) |co| co.count_reads(co.context, on);
    }

    /// `exec` for SQL that creates and uses TEMP tables only.
    pub fn execTemp(self: *Database, sql: [:0]const u8) Error!void {
        self.countReads(false);
        defer self.countReads(true);
        try self.exec(sql);
    }

    /// Before SQLite reads `schema` in a way that starts no statement.
    pub fn readsSchema(self: *const Database, schema: []const u8) void {
        if (self.coordinator()) |co| co.reads_schema(co.context, schema);
    }

    /// For the commands that read what they can of a damaged file: when
    /// SQLite drops the open transaction for an error, such as a page that
    /// cannot be read, later statements do not fail with `Conflict`. Each
    /// reads for itself. A handle that can write is left as it is: what its
    /// lost transaction wrote must not be missed (#837).
    pub fn readOnWhenDropped(self: *Database) void {
        if (mutated("inspection-stops-at-a-drop")) return;
        const co = coordinatorOf(self.handle) orelse return;
        if (co.writes and !mutated("writer-reads-on")) return;
        co.reads_on_when_dropped = true;
    }

    /// Whether a `Conflict` on a CWAL set awaits `rollback`: until then,
    /// every statement fails with `Conflict`.
    pub fn conflicted(self: *const Database) bool {
        const co = self.coordinator() orelse return false;
        return co.conflicted;
    }

    /// Before statements that run on SQLite itself, not as a `Statement`:
    /// what they may lose, for `afterRaw`.
    pub fn beforeRaw(self: *const Database) Before {
        return .of(self.handle);
    }

    /// After such statements failed: if SQLite rolled back everything for it,
    /// what follows fails until the caller's `rollback`, and the files are
    /// released (#849). They must not ask for that rollback.
    pub fn afterRaw(self: *const Database, before: Before) void {
        if (mutated("raw-drop-unseen")) return;
        if (before.gone(self.handle)) before.lost(self.handle);
    }

    /// Create a named SQLite savepoint.
    ///
    /// Savepoint names are validated as plain ASCII identifiers before SQL is
    /// built: 1-64 bytes, first byte `[A-Za-z_]`, remaining bytes
    /// `[A-Za-z0-9_]`, and not the reserved `_zova_` prefix.
    pub fn savepoint(self: *Database, name: []const u8) Error!void {
        beginning += 1;
        defer beginning -= 1;
        try self.execSavepoint("savepoint", name);
    }

    /// `savepoint` for one of Zova's own calls. Returns who started the
    /// transaction it is part of: the caller may have had none open, at most
    /// a query (#738).
    pub fn startSavepoint(self: *Database, name: []const u8) Error!TransactionOwner {
        try self.startsTransaction();
        // Undoing it may have to wait for a statement that runs this call.
        try reserveOwed(self.handle);
        const owner: TransactionOwner = if (c.sqlite3_get_autocommit(self.handle) != 0) .call else if (inStatementRead(self.handle)) .query else .caller;
        try self.savepoint(name);
        return owner;
    }

    /// Undo a failed call's savepoint, from `startSavepoint`. If that fails,
    /// or SQLite has rolled back everything meanwhile, nothing of the
    /// transaction may be saved, since a part of the failed call would be, or
    /// the part before it would be missing: it is rolled back whole. If it
    /// was the caller's, on database files every statement then fails with
    /// `Conflict` until the caller's `rollback`.
    pub fn undoSavepoint(self: *Database, name: []const u8, owner: TransactionOwner) void {
        if (!self.conflicted() and owedBy(self.handle) == null and c.sqlite3_get_autocommit(self.handle) == 0) {
            if (self.rollbackToSavepoint(name)) {
                // Nothing of the call is left. If the release fails, an empty
                // savepoint in the caller's transaction does no harm.
                if (self.releaseSavepoint(name)) return else |_| {}
                if (owner != .call and c.sqlite3_get_autocommit(self.handle) == 0) return;
            } else |_| {}
            if (mutated("failed-undo-kept")) return;
        }
        self.abandonTransaction(owner);
    }

    /// Roll back everything after a cleanup that failed, `owner`'s
    /// transaction included.
    pub fn abandonTransaction(self: *Database, owner: TransactionOwner) void {
        if (owner != .call or mutated("call-transaction-is-callers")) return loseAll(self.handle, if (owner == .query) .own else .caller);
        // To its own statements the transaction looked like the caller's.
        if (owedBy(self.handle) != null) setOwed(self.handle, .own);
        loseAll(self.handle, .own);
        if (coordinatorOf(self.handle)) |co| co.conflicted = false;
    }

    /// How deep the newest savepoint of this valid name lies: 1 for the
    /// outermost one, 0 if none is open.
    pub fn savepointDepth(self: *const Database, name: []const u8) usize {
        var buffer: [65]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buffer, "{s}", .{name}, 0) catch unreachable;
        return @intCast(zova_savepoint_depth(self.handle, text.ptr));
    }

    /// Follow in `watch`, until its `end`, how many savepoints are open.
    pub fn watchSavepoints(self: *const Database, watch: *SavepointWatch) void {
        watch.* = .{ .handle = self.handle, .lowest = @intCast(zova_savepoint_depth(self.handle, null)), .outer = watching };
        watching = watch;
    }

    /// The error for a savepoint that has ended, as SQLite reports it.
    pub fn noSavepoint(self: *Database, name: []const u8) Error {
        var buffer: [96]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buffer, "no such savepoint: {s}", .{name}, 0) catch unreachable;
        _ = c.sqlite3_set_errmsg(self.handle, c.SQLITE_ERROR, text.ptr);
        return recordFailure(self.handle, error.SqliteError);
    }

    /// Whether everything was rolled back, or has to be, and the caller has
    /// to be told (`Conflict` on database files).
    pub fn lostEverything(self: *const Database) bool {
        return self.conflicted() or owedBy(self.handle) != null;
    }

    /// Roll back changes made after a named SQLite savepoint.
    ///
    /// SQLite keeps the savepoint active after `ROLLBACK TO`; call
    /// `releaseSavepoint` when the checkpoint should be removed.
    pub fn rollbackToSavepoint(self: *Database, name: []const u8) Error!void {
        try self.execSavepoint("rollback to", name);
    }

    /// Release a named SQLite savepoint. Releasing the outermost savepoint
    /// of a transaction that a savepoint started commits it.
    pub fn releaseSavepoint(self: *Database, name: []const u8) Error!void {
        try self.execSavepoint("release", name);
    }

    fn execSavepoint(self: *Database, comptime prefix: []const u8, name: []const u8) Error!void {
        try validateSavepointName(name);
        var sql_buffer: [96]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&sql_buffer, prefix ++ " {s}", .{name}, 0) catch unreachable;
        if (comptime std.mem.eql(u8, prefix, "release")) return self.execCommitting(sql, sql[prefix.len + 1 ..]);
        if (comptime std.mem.eql(u8, prefix, "savepoint")) if (self.coordinator()) |co| {
            try self.startsTransaction();
            const before: Before = .of(self.handle);
            return co.savepoint(co.context, sql) catch |err| before.failedWith(self.handle, err);
        };
        try self.execKept(sql);
    }

    /// Set SQLite's busy timeout in milliseconds.
    ///
    /// Passing 0 clears the busy handler, matching SQLite's C API.
    pub fn setBusyTimeout(self: *Database, milliseconds: u32) Error!void {
        if (milliseconds > std.math.maxInt(c_int)) return error.Misuse;
        if (self.coordinator()) |co| return co.set_busy_timeout(co.context, milliseconds);
        const rc = c.sqlite3_busy_timeout(self.handle, @intCast(milliseconds));
        if (rc != c.SQLITE_OK) return mapResultCode(rc);
    }

    pub const WalCheckpointMode = enum(c_int) {
        passive = c.SQLITE_CHECKPOINT_PASSIVE,
        full = c.SQLITE_CHECKPOINT_FULL,
        restart = c.SQLITE_CHECKPOINT_RESTART,
        truncate = c.SQLITE_CHECKPOINT_TRUNCATE,
    };

    /// Frame counts SQLite reports for one checkpointed schema. Both are -1
    /// when the schema is not in WAL mode.
    pub const WalCheckpoint = struct {
        busy: bool,
        log_frames: c_int,
        checkpointed_frames: c_int,
    };

    /// Checkpoint the WAL file of one attached schema. A checkpoint that could
    /// not finish because of a lock returns `busy` with the frame counts it
    /// reached, rather than an error.
    pub fn walCheckpoint(self: *Database, schema: [:0]const u8, mode: WalCheckpointMode) Error!WalCheckpoint {
        var log_frames: c_int = -1;
        var checkpointed_frames: c_int = -1;
        const rc = c.sqlite3_wal_checkpoint_v2(self.handle, schema.ptr, @backingInt(mode), &log_frames, &checkpointed_frames);
        if (rc != c.SQLITE_OK and rc != c.SQLITE_BUSY) return mapResultCode(rc);
        return .{ .busy = rc == c.SQLITE_BUSY, .log_frames = log_frames, .checkpointed_frames = checkpointed_frames };
    }

    /// Prepare SQL for repeated execution or bound parameters.
    ///
    /// The returned statement borrows this database connection. Finalize it
    /// with `Statement.deinit` before closing the database.
    pub fn prepare(self: *Database, sql: [:0]const u8) Error!Statement {
        var raw_stmt: ?*c.sqlite3_stmt = null;
        try prepareResult(self.handle, .of(self.handle), zova_prepare(self.handle, sql.ptr, -1, 0, &raw_stmt, null));

        return .{
            .db = self,
            .handle = raw_stmt.?,
        };
    }

    /// Prepare exactly one statement. Empty/comment-only input and additional
    /// statements are rejected without stepping anything. Trailing comments
    /// and whitespace are allowed. The caller still owns execution policy.
    pub fn prepareSingle(self: *Database, sql: [:0]const u8) Error!Statement {
        if (std.mem.indexOfScalar(u8, sql, 0) != null) return error.InvalidArgument;
        var raw_stmt: ?*c.sqlite3_stmt = null;
        var tail: [*c]const u8 = null;
        try prepareResult(self.handle, .of(self.handle), zova_prepare(self.handle, sql.ptr, -1, 0, &raw_stmt, &tail));
        const handle = raw_stmt orelse return error.InvalidArgument;
        errdefer _ = c.sqlite3_finalize(handle);
        // Never prepare rejected trailing SQL: some PRAGMAs have effects even
        // during preparation. Only whitespace/comments may follow the statement.
        if (tail != null and sqlAfterTrivia(std.mem.span(tail)).len != 0) return error.InvalidArgument;
        return .{ .db = self, .handle = handle };
    }

    /// Strict single SELECT/WITH query, rejecting preparation-time PRAGMAs
    /// before SQLite sees them. WITH mutations are rejected before execution.
    /// Side-effecting user functions remain the caller's responsibility.
    pub fn prepareReadQuery(self: *Database, sql: [:0]const u8) Error!Statement {
        const text = sqlAfterTrivia(sql);
        var end: usize = 0;
        while (end < text.len and std.ascii.isAlphabetic(text[end])) : (end += 1) {}
        if (!std.ascii.eqlIgnoreCase(text[0..end], "SELECT") and !std.ascii.eqlIgnoreCase(text[0..end], "WITH")) return error.InvalidArgument;
        var stmt = try self.prepareSingle(sql);
        errdefer stmt.deinit();
        if (!stmt.isReadOnly() or stmt.columnCount() == 0) return error.InvalidArgument;
        return stmt;
    }

    /// Single data statement, never preparation-time PRAGMAs or DDL. Storage
    /// ownership must additionally be enforced by a scoped authorizer.
    pub fn prepareDml(self: *Database, sql: [:0]const u8) Error!Statement {
        const text = sqlAfterTrivia(sql);
        var end: usize = 0;
        while (end < text.len and std.ascii.isAlphabetic(text[end])) : (end += 1) {}
        for ([_][]const u8{ "SELECT", "WITH", "INSERT", "UPDATE", "DELETE" }) |keyword| {
            if (std.ascii.eqlIgnoreCase(text[0..end], keyword)) return self.prepareSingle(sql);
        }
        return error.InvalidArgument;
    }

    /// Connection-scoped authorization. The caller exclusively owns this
    /// connection and must clear the callback after all statements finalize.
    /// On a connection with a commit protocol, the callback runs after the
    /// protocol's own checks, and clearing it leaves those in place.
    pub fn setAuthorizer(self: *Database, callback: ?Authorizer, context: ?*anyopaque) Error!void {
        if (self.coordinator()) |co| return co.set_authorizer(co.context, callback, context);
        const rc = c.sqlite3_set_authorizer(self.handle, callback, context);
        if (rc != c.SQLITE_OK) return mapResultCode(rc);
    }

    /// Number of rows modified by the most recent INSERT, UPDATE, or DELETE.
    pub fn changes(self: *Database) i64 {
        return @intCast(c.sqlite3_changes64(self.handle));
    }

    /// Total number of rows modified by INSERT, UPDATE, or DELETE on this connection.
    pub fn totalChanges(self: *Database) i64 {
        return @intCast(c.sqlite3_total_changes64(self.handle));
    }

    /// Rowid from the most recent successful INSERT on this connection.
    pub fn lastInsertRowId(self: *Database) i64 {
        return c.sqlite3_last_insert_rowid(self.handle);
    }

    /// Current SQLite error message for this connection.
    ///
    /// The slice is owned by SQLite and should be treated as borrowed.
    pub fn errorMessage(self: *Database) []const u8 {
        return std.mem.span(c.sqlite3_errmsg(self.handle));
    }

    /// Record this connection's failures in `failure`, starting empty, with
    /// no message left from an earlier call in `errorMessage`. The
    /// connection keeps the pointer, so `failure` must outlive it. Best
    /// effort: if SQLite cannot store the pointer, failures are not recorded.
    pub fn recordFailures(self: *Database, failure: *Failure) void {
        failure.err = null;
        if (c.sqlite3_errcode(self.handle) != c.SQLITE_OK) _ = c.sqlite3_set_errmsg(self.handle, c.SQLITE_OK, null);
        if (failureOf(self.handle) == failure) return;
        _ = c.sqlite3_set_clientdata(self.handle, failure_key, failure, null);
    }
};

/// Read-only incremental access to one SQLite BLOB row.
///
/// The handle is deliberately limited to the SQLite primitive. Callers must
/// supply the active schema, table, column, and rowid; higher-level storage
/// code keeps those private and never returns the rowid to its callers. A
/// successful open pins the connection's read snapshot until the handle is
/// closed or the connection is closed.
pub const Blob = struct {
    db: *Database,
    handle: ?*c.sqlite3_blob,
    size: usize,

    pub fn open(
        db: *Database,
        schema_name: [:0]const u8,
        table_name: [:0]const u8,
        column_name: [:0]const u8,
        rowid: i64,
    ) Error!Blob {
        if (rowid <= 0) return error.InvalidArgument;

        try settleOwed(db.handle);
        // SQLite would open it outside the lost transaction, on newer data.
        if (db.conflicted() and !mutated("blob-in-lost-transaction")) return error.Conflict;
        if (db.coordinator()) |co| if (co.undone) try co.refuse_undone(co.context, null, schema_name);
        db.readsSchema(schema_name);
        var raw_blob: ?*c.sqlite3_blob = null;
        const before: Before = .of(db.handle);
        zova_reset_schemas(db.handle);
        const rc = c.sqlite3_blob_open(
            db.handle,
            schema_name.ptr,
            table_name.ptr,
            column_name.ptr,
            rowid,
            0,
            &raw_blob,
        );
        if (!mutated("blob-open-unchecked")) checkLost(db.handle, before, rc);
        if (rc != c.SQLITE_OK) return mapResultCode(rc);

        const handle = raw_blob orelse return error.NoMemory;
        const size = c.sqlite3_blob_bytes(handle);
        if (size < 0) {
            _ = c.sqlite3_blob_close(handle);
            return error.SqliteError;
        }
        return .{ .db = db, .handle = handle, .size = @intCast(size) };
    }

    /// Return the current BLOB length.
    pub fn bytes(self: *const Blob) Error!usize {
        const handle = self.handle orelse return error.Misuse;
        const size = c.sqlite3_blob_bytes(handle);
        if (size < 0) return error.SqliteError;
        return @intCast(size);
    }

    /// Read bytes at an in-range offset without allocating.
    pub fn read(self: *Blob, destination: []u8, offset: u64) Error!void {
        const handle = self.handle orelse return error.Misuse;
        if (offset > self.size) return error.InvalidArgument;
        const offset_usize: usize = @intCast(offset);
        if (destination.len > self.size - offset_usize) return error.InvalidArgument;
        if (destination.len == 0) return;
        if (destination.len > std.math.maxInt(c_int) or offset > std.math.maxInt(c_int)) {
            return error.InvalidArgument;
        }

        const rc = c.sqlite3_blob_read(
            handle,
            destination.ptr,
            @intCast(destination.len),
            @intCast(offset),
        );
        if (rc != c.SQLITE_OK) return self.failure(rc);
    }

    /// Move the read-only handle to another row in the same table/column.
    pub fn reopen(self: *Blob, rowid: i64) Error!void {
        const handle = self.handle orelse return error.Misuse;
        if (rowid <= 0) return error.InvalidArgument;
        const before: Before = .of(self.db.handle);
        const rc = c.sqlite3_blob_reopen(handle, rowid);
        checkLost(self.db.handle, before, rc);
        if (rc != c.SQLITE_OK) return self.failure(rc);
        const size = c.sqlite3_blob_bytes(handle);
        if (size < 0) return error.SqliteError;
        self.size = @intCast(size);
    }

    /// `Conflict` if the handle was open when a commit was undone (#877).
    fn failure(self: *const Blob, rc: c_int) Error {
        const co = self.db.coordinator() orelse return mapResultCode(rc);
        return if (co.undone and rc & 0xff == c.SQLITE_ABORT) undoneRead(self.db.handle) else mapResultCode(rc);
    }

    /// Close the handle. SQLite closes it even when close reports an error.
    pub fn close(self: *Blob) Error!void {
        const handle = self.handle orelse return;
        self.handle = null;
        self.size = 0;
        const before: Before = .of(self.db.handle);
        const rc = c.sqlite3_blob_close(handle);
        checkLost(self.db.handle, before, rc);
        if (rc != c.SQLITE_OK) return mapResultCode(rc);
    }

    /// Idempotent cleanup for error paths and deferred destruction.
    pub fn deinit(self: *Blob) void {
        self.close() catch {};
    }
};

fn validateSavepointName(name: []const u8) Error!void {
    if (name.len == 0 or name.len > 64) return error.InvalidArgument;
    if (hasReservedZovaPrefix(name)) return error.InvalidArgument;
    if (!isAsciiIdentStart(name[0])) return error.InvalidArgument;
    for (name[1..]) |byte| {
        if (!isAsciiIdentContinue(byte)) return error.InvalidArgument;
    }
}

fn isInternalSchemaName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (!isAsciiIdentStart(name[0])) return false;
    for (name[1..]) |byte| {
        if (!isAsciiIdentContinue(byte)) return false;
    }
    return true;
}

fn hasReservedZovaPrefix(name: []const u8) bool {
    const reserved = "_zova_";
    if (name.len < reserved.len) return false;
    for (reserved, 0..) |expected, index| {
        if (asciiLower(name[index]) != expected) return false;
    }
    return true;
}

fn isAsciiIdentStart(byte: u8) bool {
    return byte == '_' or (byte >= 'A' and byte <= 'Z') or (byte >= 'a' and byte <= 'z');
}

fn isAsciiIdentContinue(byte: u8) bool {
    return isAsciiIdentStart(byte) or (byte >= '0' and byte <= '9');
}

fn asciiLower(byte: u8) u8 {
    return if (byte >= 'A' and byte <= 'Z') byte + ('a' - 'A') else byte;
}

/// Result of advancing a prepared statement.
pub const Step = enum {
    /// The statement produced a row, and column accessors may be used.
    row,
    /// The statement finished without producing another row.
    done,
};

/// SQLite's five fundamental runtime column types.
///
/// This is the Zig shape of `sqlite3_column_type`. The value is most useful
/// before calling accessors that may perform SQLite type conversion.
pub const ColumnType = enum {
    integer,
    float,
    text,
    blob,
    null,
};

/// Owns one prepared SQLite statement.
///
/// A statement borrows its parent database and must be finalized with
/// `deinit`. Column slices returned from this type are borrowed from SQLite
/// and are valid only until the statement is stepped, reset, or finalized.
pub const Statement = struct {
    db: *Database,
    handle: *c.sqlite3_stmt,

    /// Finalize the prepared statement.
    ///
    /// SQLite returns the previous `step` error from `sqlite3_finalize`, so
    /// cleanup intentionally ignores the result. Callers should observe
    /// execution errors from `step`, not from deferred cleanup. A write that
    /// still has rows to return (`RETURNING`) commits here, and the commit's
    /// error is lost: `finalize` returns it.
    pub fn deinit(self: *Statement) void {
        self.finalize() catch {};
    }

    /// As `deinit`, but return the error of the commit that finalizing a
    /// write with rows left makes. The statement is finalized either way.
    pub fn finalize(self: *Statement) Error!void {
        defer _ = c.sqlite3_finalize(self.handle);
        const connection_handle = c.sqlite3_db_handle(self.handle).?;
        if (c.sqlite3_stmt_busy(self.handle) != 0) return self.reset();
        // The protocol still reads the statement's counters, so the reset
        // that finalizing would do comes first. An error it returns is that
        // of an earlier `step`.
        // It is not running, so this reset ends nothing.
        _ = resetRaw(self.handle);
        return endStatementRead(connection_handle, self.handle);
    }

    /// SQLite's statement classification, not a sandbox against side-effecting
    /// user functions or all PRAGMAs. Inspect before stepping the statement.
    pub fn isReadOnly(self: *Statement) bool {
        return c.sqlite3_stmt_readonly(self.handle) != 0;
    }

    /// Detect SQLite allocation failure after converting a column value.
    pub fn checkColumnError(self: *Statement) Error!void {
        if (c.sqlite3_errcode(self.db.handle) == c.SQLITE_NOMEM) return error.NoMemory;
    }

    /// Bind a signed 64-bit integer to a 1-based SQL parameter index.
    pub fn bindInt64(self: *Statement, index: c_int, value: i64) Error!void {
        const rc = c.sqlite3_bind_int64(self.handle, index, value);
        if (rc != c.SQLITE_OK) return mapResultCode(rc);
    }

    /// Bind SQL NULL to a 1-based SQL parameter index.
    pub fn bindNull(self: *Statement, index: c_int) Error!void {
        const rc = c.sqlite3_bind_null(self.handle, index);
        if (rc != c.SQLITE_OK) return mapResultCode(rc);
    }

    /// Bind a 64-bit floating point value to a 1-based SQL parameter index.
    pub fn bindDouble(self: *Statement, index: c_int, value: f64) Error!void {
        const rc = c.sqlite3_bind_double(self.handle, index, value);
        if (rc != c.SQLITE_OK) return mapResultCode(rc);
    }

    /// Bind UTF-8 text to a 1-based SQL parameter index.
    ///
    /// The input slice does not need to outlive this call. Zig cannot safely
    /// use SQLite's `SQLITE_TRANSIENT` function-pointer macro directly, so
    /// Zova makes a SQLite-owned copy and asks SQLite to free it when done.
    pub fn bindText(self: *Statement, index: c_int, value: []const u8) Error!void {
        const raw_copy = c.sqlite3_malloc64(@intCast(value.len + 1)) orelse return error.NoMemory;
        const copy: [*]u8 = @ptrCast(raw_copy);
        @memcpy(copy[0..value.len], value);
        copy[value.len] = 0;

        const rc = c.sqlite3_bind_text64(
            self.handle,
            index,
            copy,
            @intCast(value.len),
            c.sqlite3_free,
            c.SQLITE_UTF8,
        );
        if (rc != c.SQLITE_OK) return mapResultCode(rc);
    }

    /// Borrows `value` until this parameter is rebound, its bindings are
    /// cleared, or the statement is finalized. The caller must keep the bytes
    /// valid and unchanged for that lifetime.
    pub fn bindTextBorrowed(self: *Statement, index: c_int, value: []const u8) Error!void {
        const bytes: []const u8 = if (value.len == 0) "" else value;
        const rc = c.sqlite3_bind_text64(
            self.handle,
            index,
            bytes.ptr,
            @intCast(bytes.len),
            null,
            c.SQLITE_UTF8,
        );
        if (rc != c.SQLITE_OK) return mapResultCode(rc);
    }

    /// Bind blob bytes to a 1-based SQL parameter index.
    ///
    /// The input slice does not need to outlive this call. Non-empty blobs are
    /// copied into SQLite-owned memory. Empty blobs use SQLite's zeroblob API
    /// so they stay zero-length blobs instead of becoming SQL NULL.
    pub fn bindBlob(self: *Statement, index: c_int, value: []const u8) Error!void {
        if (value.len == 0) {
            const rc = c.sqlite3_bind_zeroblob64(self.handle, index, 0);
            if (rc != c.SQLITE_OK) return mapResultCode(rc);
            return;
        }

        const raw_copy = c.sqlite3_malloc64(@intCast(value.len)) orelse return error.NoMemory;
        const copy: [*]u8 = @ptrCast(raw_copy);
        @memcpy(copy[0..value.len], value);

        const rc = c.sqlite3_bind_blob64(
            self.handle,
            index,
            copy,
            @intCast(value.len),
            c.sqlite3_free,
        );
        if (rc != c.SQLITE_OK) return mapResultCode(rc);
    }

    /// Bind blob bytes without copying them.
    ///
    /// The caller must keep `value` alive and unchanged until this parameter
    /// is rebound or the statement is finalized. Resetting a statement keeps
    /// the borrowed binding active. Empty values are bound as zero-length
    /// blobs and do not borrow caller memory.
    pub fn bindBlobBorrowed(self: *Statement, index: c_int, value: []const u8) Error!void {
        if (value.len == 0) {
            const rc = c.sqlite3_bind_zeroblob64(self.handle, index, 0);
            if (rc != c.SQLITE_OK) return mapResultCode(rc);
            return;
        }
        const rc = c.sqlite3_bind_blob64(self.handle, index, value.ptr, @intCast(value.len), null);
        if (rc != c.SQLITE_OK) return mapResultCode(rc);
    }

    /// Advance the statement once.
    ///
    /// Returns `.row` when a result row is available and `.done` when the
    /// statement has completed.
    pub fn step(self: *Statement) Error!Step {
        var others: Others = .follow;
        const result = self.stepUnheld(&others);
        if (holding.load(.monotonic) != 0) self.afterStatement(if (result) |step_result| (if (step_result == .row) .open else .ended) else |_| .undone, others);
        return result;
    }

    /// Tell the observer what happened to the notifications that writes
    /// outside a transaction hold.
    fn afterStatement(self: *Statement, own: @FieldType(AfterStatement, "own"), others: Others) void {
        const handle = c.sqlite3_db_handle(self.handle).?;
        const observer = observerOf(handle) orelse return;
        const open = runningWrite(handle) != null or
            (c.sqlite3_get_autocommit(handle) == 0 and !inStatementRead(handle)) or
            c.sqlite3_txn_state(handle, null) == c.SQLITE_TXN_WRITE;
        const undone = switch (others) {
            // In a query's own read, and after `OR FAIL`, only what it
            // published itself is dropped (#879).
            .follow => own == .undone and c.sqlite3_stmt_readonly(self.handle) == 0 and
                (!inStatementRead(handle) or mutated("failed-write-takes-all-messages")) and
                (zova_failed_keeping(self.handle) == 0 or mutated("or-fail-takes-all-messages")),
            .kept => false,
            .undone => true,
        };
        const all: @FieldType(AfterStatement, "all") = if (open) .open else if (undone) .undone else .saved;
        observer.after_statement(observer.context, self.handle, .{ .own = own, .all = all });
    }

    /// `step` without the notifications.
    fn stepUnheld(self: *Statement, others: *Others) Error!Step {
        if (@import("builtin").is_test) if (before_step_hook) |hook| {
            if (c.sqlite3_db_handle(self.handle) == hook.connection) hook.run(hook.context);
        };
        const handle = c.sqlite3_db_handle(self.handle).?;
        const starts = c.sqlite3_stmt_busy(self.handle) == 0;
        if (starts and running != null and writesOrControls(self.handle)) refuseInWrite(handle) catch |err| {
            others.* = .kept;
            return err;
        };
        settleOwed(handle) catch |err| {
            others.* = .undone;
            return err;
        };
        if (starts and running != null and beginning == 0) {
            var words = SqlWords.of(self.handle);
            if (words.skip("savepoint")) refuseSavepointInQuery(handle) catch |err| {
                others.* = .kept;
                return err;
            };
        }
        const writes = c.sqlite3_stmt_readonly(self.handle) == 0;
        // The rollback may have to wait for a function that this write calls.
        if (starts and writes) try reserveOwed(handle);
        // Looked up once: every row of a query comes through here.
        const co = coordinatorOf(handle);
        if (starts) if (co) |coord| try reserveOpen(handle, coord);
        noteDepth(handle);
        if (!starts) if (co) |coord| if (coord.undone and takeUndone(coord, self.handle)) {
            others.* = .kept;
            self.resetUnheld(others) catch {};
            return undoneRead(handle);
        };
        const before: Before = .with(handle, co);
        var frame: Running = .{ .handle = handle, .statement = self.handle, .writes = writes, .pending = before.writing, .outer = null };
        // Whether the caller knows that its transaction ended.
        var asked = false;
        var lost_before = false;
        var result = self.stepChecked(co, others, &frame, &asked, &lost_before);
        noteDepth(handle);
        if (frame.undone) if (result) |_| {
            _ = resetRaw(self.handle);
            endStatementRead(handle, self.handle) catch {};
            result = undoneRead(handle);
        } else |_| {};
        const has_rows = if (result) |step_result| step_result == .row else |_| false;
        if (starts == has_rows) if (co) |coord| noteOpen(coord, self.handle, has_rows);
        // It went on after a rollback under it (#883). What it wrote since
        // goes too, and so does what is open beside it, or the caller's
        // transaction: that had lost its part already. One that SQLite started
        // again from the beginning has lost nothing of its own.
        const lost_part = frame.lostPart() or (frame.lostBefore() and (before.callers or before.writing));
        if (lost_part and !(mutated("lost-part-by-success-only") and std.meta.isError(result))) {
            others.* = .undone;
            loseAll(handle, if (before.callers) .caller else .own);
            if (!mutated("index-terms-kept")) zova_drop_index_terms(handle);
            // With rows left to return, it says so when it ends. An error of
            // its own stays.
            if (result) |_| {
                if (!has_rows) result = partLost(handle);
            } else |_| {}
        } else if (before.gone(handle)) {
            if (result) |_| asked = true else |_| {}
            if (!asked and !frame.ended) {
                if (!lost_before) before.lost(handle);
            } else if (before.callers) {
                callerEnded(handle);
            } else if (result) |_| {} else |_| rolledBackBySql(handle, before);
        } else if ((result == error.Conflict or frame.release_failed) and before.callers and !lost_before) {
            // The engine keeps a transaction open after a refused write, and
            // after a release that could not commit. End it, savepoints and
            // all.
            loseAll(handle, .caller);
        }
        if (@import("builtin").is_test and running == null) if (co) |coord| {
            // Whatever ran, a commit of the open write finds its markers.
            if (@import("cwal/cwal.zig").fault.mutate.len == 0) std.debug.assert(coord.open_write_marked(coord.context));
        };
        return result;
    }

    /// A commit protocol (`co`) may give a query that would read in autocommit
    /// mode a read transaction of its own (a CWAL reader: one view of every
    /// member, which SQLite's per-file lazy reads cannot promise).
    // badbox-ignore zig/autocommit-is-not-idle: it only tells whether the caller has a transaction; the protocol itself knows the writes that still run (begin_statement_write, prepare_open_write)
    fn stepChecked(self: *Statement, co: ?*Coordinator, others: *Others, frame: *Running, asked: *bool, lost_before: *bool) Error!Step {
        const connection_handle = frame.handle;
        const starts = c.sqlite3_stmt_busy(self.handle) == 0;
        // Inside a query's own read (`joins`), the caller is in autocommit
        // mode.
        const in_transaction = c.sqlite3_get_autocommit(connection_handle) == 0;
        const joins = if (co) |coord| in_transaction and coord.in_statement_read(coord.context) else false;
        if (starts) if (co) |coord| if (coord.undone) try coord.refuse_undone(coord.context, self.handle, null);
        defer if (starts and (!in_transaction or joins)) observeStart(connection_handle, self.handle);
        const savepoint = if (in_transaction) SavepointStatement.of(self.handle) else null;
        if (co) |coord| if (coord.lost and in_transaction and starts and commitsOrReleases(self.handle, savepoint)) {
            _ = c.sqlite3_set_errmsg(connection_handle, c.SQLITE_ERROR, "a release failed and rolled this transaction back: roll it back before you go on");
            return recordFailure(connection_handle, error.SqliteError);
        };
        // `join_statement` does it inside a query's own read.
        if (co != null and in_transaction and !joins and starts and isBeginImmediate(self.handle)) try refuseBeginImmediate(connection_handle);
        // SQL text commits as `Database.commit` does.
        const committing = if (co) |coord| in_transaction and !joins and starts and !coord.committing and commitsOrReleases(self.handle, savepoint) else false;
        if (committing) {
            co.?.prepare_commit(co.?.context, null) catch |err| {
                asked.* = mutated("refused-commit-asked");
                return err;
            };
        }
        defer if (committing) co.?.end_commit(co.?.context);
        if (savepoint) |statement| if (observerOf(connection_handle)) |observer| try observer.before_savepoint(observer.context, statement);
        const ends = in_transaction and !joins and co != null and endsTransaction(self.handle, savepoint, co.?);
        // What a release that commits may lose (`Coordinator.lost`).
        const at_stake = if (savepoint) |statement| statement == .release and c.sqlite3_txn_state(connection_handle, null) == c.SQLITE_TXN_WRITE else false;
        // A first step in autocommit mode that SQLite refused as busy or
        // locked ran nothing the caller sees: it runs again if the protocol
        // cleared the cause. So does one inside a transaction that a
        // decided prepared transaction's hold refused (#833).
        const may_retry = starts and !in_transaction;
        var tries: u8 = 0;
        var pragma_read = false;
        // A call inside this statement failed and rolled back everything.
        var abandoned = false;
        if (joins and starts) if (co) |coord| if (try coord.join_statement(coord.context, self.handle)) return .done;
        const rc = while (true) {
            if (starts and !in_transaction) {
                if (co) |coord| {
                    pragma_read = isContentPragma(self.handle);
                    if (pragma_read or isQuery(self.handle)) {
                        try coord.begin_statement_read(coord.context, self.handle);
                    } else if (try coord.begin_statement_write(coord.context, self.handle)) return .done;
                } else if (vacuumsMain(self.handle)) {
                    var db: Database = .{ .handle = connection_handle };
                    try @import("vacuum_guard.zig").check(&db);
                }
            }
            if (co) |coord| coord.depth += 1;
            const step_rc = blk: {
                frame.outer = running;
                running = frame;
                defer running = frame.outer;
                frame.rolled_back = -1;
                frame.failed = null;
                break :blk stepRaw(self.handle);
            };
            if (co) |coord| coord.depth -= 1;
            if (owedBy(connection_handle) != null) {
                // Everything goes when that rollback runs, below.
                frame.rolled_back = -1;
                abandoned = true;
                break step_rc;
            }
            // What was open before it is gone too: it does not run again.
            if (frame.lostBefore()) break step_rc;
            // So does one whose commit the protocol refused, which SQLite has
            // rolled back whole. A COMMIT that it refused inside a transaction
            // has ended the transaction, and does not run again.
            const refused = may_retry and step_rc & 0xff == c.SQLITE_CONSTRAINT and c.sqlite3_extended_errcode(connection_handle) == c.SQLITE_CONSTRAINT_COMMITHOOK;
            const unfinished = may_retry and step_rc == c.SQLITE_ROW and co != null and co.?.reads_unfinished(co.?.context);
            if (unfinished) _ = resetRaw(self.handle);
            if (!starts or (step_rc & 0xff != c.SQLITE_BUSY and step_rc & 0xff != c.SQLITE_LOCKED and !refused and !unfinished)) break step_rc;
            tries += 1;
            const coord = co orelse break step_rc;
            if (may_retry) {
                if (c.sqlite3_get_autocommit(connection_handle) == 0) break step_rc;
                endStatementRead(connection_handle, self.handle) catch {};
            }
            if (!coord.recover_statement(coord.context, tries)) {
                if (!unfinished) break step_rc;
                others.* = .undone;
                return recordFailure(connection_handle, coord.commit_refused(coord.context));
            }
            _ = resetRaw(self.handle);
            if (holding.load(.monotonic) != 0) if (observerOf(connection_handle)) |observer| {
                observer.after_statement(observer.context, self.handle, .{ .own = .undone, .all = .open });
            };
        };
        if (rc == c.SQLITE_ROW and !abandoned) {
            if (co) |coord| if (coord.wrote and coord.depth == 0) coord.commit_statements(coord.context) catch |err| {
                others.* = .undone;
                _ = resetRaw(self.handle);
                endStatementRead(connection_handle, self.handle) catch {};
                return err;
            };
            // A PRAGMA only borrows the protocol's read: the caller may start
            // a transaction while its rows are open, as in SQLite. The
            // statement keeps the view it has now until it ends.
            if (pragma_read) endStatementRead(connection_handle, self.handle) catch |err| {
                _ = resetRaw(self.handle);
                return err;
            };
            if (starts) if (co) |coord| coord.prepare_open_write(coord.context) catch |err| {
                others.* = .undone;
                _ = resetRaw(self.handle);
                endStatementRead(connection_handle, self.handle) catch {};
                return err;
            };
            return .row;
        }
        // SQLite rolls back everything after these, also in a query, but not
        // in one that reads no table.
        switch (rc & 0xff) {
            c.SQLITE_NOMEM, c.SQLITE_IOERR, c.SQLITE_FULL => if (c.sqlite3_txn_state(connection_handle, null) != c.SQLITE_TXN_WRITE) {
                others.* = .undone;
            },
            else => {},
        }
        const vetoed = if (co) |coord| rc & 0xff == c.SQLITE_CONSTRAINT and coord.refused_commit(coord.context) else false;
        const lost = !starts and !abandoned and isLostWrite(self.handle, rc);
        if (lost) others.* = .kept;
        lost_before.* = lost;
        var result: Error!Step = if (rc == c.SQLITE_DONE) .done else if (rc == c.SQLITE_ROW) .row else if (lost) writeLost(connection_handle) else functionError(frame, rc) orelse connectionError(connection_handle, rc);
        if (abandoned) {
            // Its rows belong to what is rolled back.
            others.* = .undone;
            _ = resetRaw(self.handle);
            _ = settle(connection_handle, .own);
            // Stopped, or it went on without what is rolled back.
            if (rc == c.SQLITE_DONE or rc == c.SQLITE_ROW or rc & 0xff == c.SQLITE_ABORT) result = transactionLost(connection_handle);
        }
        // A statement that was refused as busy starts again with the next
        // step, with its bindings, and only the refused step reports it. One
        // that still runs must end here: no later write on the connection
        // commits beside it, and ending it then would undo that write (#688).
        if (rc != c.SQLITE_DONE and (c.sqlite3_stmt_busy(self.handle) != 0 or zova_refused(self.handle) != 0)) _ = resetRaw(self.handle);
        endStatementRead(connection_handle, self.handle) catch |err| {
            others.* = .undone;
            const unsettled = co != null and co.?.unsettled;
            if (co) |coord| coord.unsettled = false;
            if (unsettled or saysLess(result, self.handle, frame.pending)) result = err;
        };
        if (co) |coord| coord.prepare_open_write(coord.context) catch |err| {
            others.* = .undone;
            if (saysLess(result, self.handle, frame.pending)) result = err;
        };
        // Who asked for the end of the transaction, if it has ended.
        asked.* = rc == c.SQLITE_DONE or isRollback(self.handle);
        if (!asked.*) if (result) |_| {} else |_| {
            const by_sql = askedFor(connection_handle, rc);
            // A commit fails with a constraint if a commit hook of the
            // program's own refuses it, or if the protocol does. After any
            // failure but the first, what follows waits for `rollback` (#866).
            asked.* = if (ends) (by_sql and !vetoed) or mutated("refused-commit-asked") else by_sql;
        };
        if (in_transaction) {
            const gone = at_stake and rc != c.SQLITE_DONE and c.sqlite3_get_autocommit(connection_handle) == 0 and c.sqlite3_txn_state(connection_handle, null) != c.SQLITE_TXN_WRITE;
            // In memory it ends whoever asked for that (#880).
            if (gone and (if (co == null) !mutated("memory-release-stays-open") else !asked.*)) frame.release_failed = true;
            if (co) |coord| coord.lost = switch (c.sqlite3_get_autocommit(connection_handle)) {
                0 => if (rc != c.SQLITE_DONE)
                    coord.lost or gone
                else
                    // Rolled back to its start, it goes on without what is gone.
                    coord.lost and !(savepoint != null and savepoint.? == .rollback_to and coord.at_start(coord.context)),
                else => false,
            };
            if (!joins) self.observeTransaction(savepoint, rc == c.SQLITE_DONE);
            // The R-Tree goes on after a read error that rolled back
            // everything (#883).
            if (!ends and rc == c.SQLITE_DONE and c.sqlite3_get_autocommit(connection_handle) != 0) endKeptRead(connection_handle);
        }
        return result;
    }

    /// Tell the connection's observer what this statement, which ran inside
    /// a transaction, did to it.
    fn observeTransaction(self: *Statement, savepoint: ?SavepointStatement, succeeded: bool) void {
        const connection_handle = c.sqlite3_db_handle(self.handle).?;
        const ended = c.sqlite3_get_autocommit(connection_handle) != 0;
        if (!ended and savepoint == null) return;
        const observer = observerOf(connection_handle) orelse return;
        if (!ended) return observer.after_savepoint(observer.context, savepoint.?, succeeded);
        // Only COMMIT, END, RELEASE and ROLLBACK end it and succeed. A
        // failed statement ended it by rolling it back.
        var words = SqlWords.of(self.handle);
        observer.ended(observer.context, succeeded and !words.skip("rollback"));
    }

    /// Step a statement that must not produce a row.
    ///
    /// Returns `error.SqliteError` when a row is available instead.
    pub fn expectDone(self: *Statement) Error!void {
        switch (try self.step()) {
            .done => {},
            .row => return error.SqliteError,
        }
    }

    /// Reset the statement so it can be executed again.
    ///
    /// Existing bindings are preserved, matching SQLite's behavior. Use
    /// `clearBindings` when the next execution should start unbound.
    pub fn reset(self: *Statement) Error!void {
        const open = c.sqlite3_stmt_busy(self.handle) != 0;
        var others: Others = .follow;
        const result = self.resetUnheld(&others);
        if (open and holding.load(.monotonic) != 0) self.afterStatement(if (result) .ended else |_| .undone, others);
        return result;
    }

    fn resetUnheld(self: *Statement, others: *Others) Error!void {
        const connection_handle = c.sqlite3_db_handle(self.handle).?;
        // Resetting a write that has rows left commits it, and the protocol
        // may refuse that commit.
        const busy = c.sqlite3_stmt_busy(self.handle) != 0;
        const co = coordinatorOf(connection_handle);
        const commits = busy and co != null;
        const before: Before = .with(connection_handle, co);
        const rc = resetRaw(self.handle);
        const lost = isLostWrite(self.handle, rc);
        // The reset of a statement that has ended rolls nothing back, and
        // repeats its error.
        if (busy and !lost) checkLost(connection_handle, before, rc);
        const err: ?Error = if (rc == c.SQLITE_OK) null else if (lost) writeLost(connection_handle) else if (commits) connectionError(connection_handle, rc) else failed(connection_handle, rc);
        // SQLite's own error says why the write is not saved.
        const ended: Error!void = if (co) |coord| coord.end_statement_read(coord.context, self.handle) else {};
        const unsettled = co != null and co.?.unsettled;
        if (co) |coord| coord.unsettled = false;
        const prepared: Error!void = if (co) |coord| coord.prepare_open_write(coord.context) else {};
        if (co) |coord| noteOpen(coord, self.handle, false);
        if (ended) {} else |_| others.* = .undone;
        if (prepared) {} else |_| others.* = .undone;
        if (err) |e| if (!unsettled and !saysLess(@as(Error!Step, e), self.handle, before.writing)) {
            if (!lost) others.* = .undone else if (others.* == .follow) others.* = .kept;
            return e;
        };
        try ended;
        try prepared;
        if (err) |e| {
            others.* = .undone;
            return e;
        }
    }

    /// Clear all currently bound SQL parameters on the statement.
    pub fn clearBindings(self: *Statement) Error!void {
        const rc = c.sqlite3_clear_bindings(self.handle);
        if (rc != c.SQLITE_OK) return mapResultCode(rc);
    }

    /// Read a 0-based column from the current row as a signed 64-bit integer.
    ///
    /// Like SQLite's column APIs, this does not validate the index. Callers are
    /// responsible for passing a valid column index for the current row.
    pub fn columnInt64(self: *Statement, index: c_int) i64 {
        return c.sqlite3_column_int64(self.handle, index);
    }

    /// Read a 0-based column from the current row as a 64-bit floating point value.
    ///
    /// Like SQLite's column APIs, this does not validate the index. Callers are
    /// responsible for passing a valid column index for the current row.
    pub fn columnDouble(self: *Statement, index: c_int) f64 {
        return c.sqlite3_column_double(self.handle, index);
    }

    /// Read a 0-based column from the current row as UTF-8 text.
    ///
    /// The returned slice is borrowed from SQLite. It remains valid until the
    /// next `step`, `reset`, or `deinit` on this statement. Call this only
    /// after `step` returns `.row`. Like SQLite's column APIs, this does not
    /// validate the index.
    pub fn columnText(self: *Statement, index: c_int) []const u8 {
        // SQLite documents this order as the safe way to force text conversion
        // before asking for the converted byte length.
        const ptr = c.sqlite3_column_text(self.handle, index);
        const bytes = c.sqlite3_column_bytes(self.handle, index);
        if (ptr == null or bytes <= 0) return "";

        const many: [*]const u8 = @ptrCast(ptr);
        return many[0..@intCast(bytes)];
    }

    /// Read a 0-based column from the current row as blob bytes.
    ///
    /// The returned slice is borrowed from SQLite. It remains valid until the
    /// next `step`, `reset`, or `deinit` on this statement. Call this only
    /// after `step` returns `.row`. Like SQLite's column APIs, this does not
    /// validate the index.
    pub fn columnBlob(self: *Statement, index: c_int) []const u8 {
        const ptr = c.sqlite3_column_blob(self.handle, index);
        const bytes = c.sqlite3_column_bytes(self.handle, index);
        if (ptr == null or bytes <= 0) return "";

        const many: [*]const u8 = @ptrCast(ptr);
        return many[0..@intCast(bytes)];
    }

    /// Return the runtime SQLite type of a column in the current row.
    ///
    /// Column indexes are 0-based. For the most precise result, call this
    /// before using accessors that may ask SQLite to convert the value.
    pub fn columnType(self: *Statement, index: c_int) ColumnType {
        return switch (c.sqlite3_column_type(self.handle, index)) {
            c.SQLITE_INTEGER => .integer,
            c.SQLITE_FLOAT => .float,
            c.SQLITE_TEXT => .text,
            c.SQLITE_BLOB => .blob,
            c.SQLITE_NULL => .null,
            else => unreachable,
        };
    }

    /// Return the number of columns produced by this statement.
    pub fn columnCount(self: *Statement) c_int {
        return c.sqlite3_column_count(self.handle);
    }

    /// Return the 0-based column name for a prepared statement result column.
    ///
    /// The returned slice is borrowed from SQLite and is valid until the
    /// statement is finalized or automatically reprepared. This validates the
    /// index before calling SQLite so bindings can surface clean misuse errors.
    pub fn columnName(self: *Statement, index: c_int) Error![]const u8 {
        if (index < 0 or index >= self.columnCount()) return error.Misuse;
        const ptr = c.sqlite3_column_name(self.handle, index) orelse return error.NoMemory;
        return std.mem.span(ptr);
    }

    /// Return the number of SQL parameters in this statement.
    pub fn parameterCount(self: *Statement) c_int {
        return c.sqlite3_bind_parameter_count(self.handle);
    }

    /// Return the 1-based index for a named SQL parameter.
    ///
    /// `name` must include SQLite's parameter prefix, such as `":id"`.
    /// SQLite returns `0` when the name is not present.
    pub fn parameterIndex(self: *Statement, name: [:0]const u8) c_int {
        return c.sqlite3_bind_parameter_index(self.handle, name.ptr);
    }
};

/// The text of a function's argument, "" for NULL. SQLite needs memory for a
/// number, and for any text of a UTF-16 database, and "" would be another name
/// or id (#912). A number without memory is NULL from then on: the type is
/// asked first.
pub fn valueText(value: ?*c.sqlite3_value) error{NoMemory}![]const u8 {
    if (c.sqlite3_value_type(value) == c.SQLITE_NULL) return "";
    const text = c.sqlite3_value_text(value) orelse return error.NoMemory;
    return text[0..@intCast(c.sqlite3_value_bytes(value))];
}

/// Set when a call of this thread fails because SQLite finds no database in a
/// file, which `SqliteError` does not say. Only its readers clear it.
pub threadlocal var not_a_database = false;

/// Convert a SQLite result code into Zova's small v0 error set.
fn mapResultCode(rc: c_int) Error {
    if (rc & 0xff == c.SQLITE_NOTADB) not_a_database = true;
    return switch (rc) {
        c.SQLITE_BUSY => error.Busy,
        c.SQLITE_LOCKED => error.Locked,
        c.SQLITE_CONSTRAINT => error.Constraint,
        c.SQLITE_CANTOPEN => error.CantOpen,
        c.SQLITE_MISUSE => error.Misuse,
        c.SQLITE_NOMEM => error.NoMemory,
        c.SQLITE_INTERRUPT => error.Interrupt,
        c.SQLITE_READONLY => error.ReadOnly,
        c.SQLITE_CORRUPT => error.Corrupt,
        else => error.SqliteError,
    };
}

test "result code mapping covers locked misuse and generic errors" {
    try std.testing.expectEqual(error.Locked, mapResultCode(c.SQLITE_LOCKED));
    try std.testing.expectEqual(error.Misuse, mapResultCode(c.SQLITE_MISUSE));
    try std.testing.expectEqual(error.NoMemory, mapResultCode(c.SQLITE_NOMEM));
    try std.testing.expectEqual(error.Interrupt, mapResultCode(c.SQLITE_INTERRUPT));
    try std.testing.expectEqual(error.ReadOnly, mapResultCode(c.SQLITE_READONLY));
    try std.testing.expectEqual(error.Corrupt, mapResultCode(c.SQLITE_CORRUPT));
    try std.testing.expectEqual(error.SqliteError, mapResultCode(c.SQLITE_ERROR));
}

comptime {
    if (@import("builtin").is_test) _ = @import("sqlite_tests.zig");
}
