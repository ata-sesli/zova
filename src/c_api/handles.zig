//! Private C ABI handle state, mutexes, and checked handle conversion.

const std = @import("std");
const zova = @import("../zova.zig");
const sqlite = @import("../sqlite.zig");
const pool_impl = @import("../pool.zig");
const notify = @import("../notify.zig");

const allocator = @import("values.zig").allocator;
const zova_database = @import("types.zig").zova_database;
const zova_pool = @import("types.zig").zova_pool;
const zova_fresh_build = @import("types.zig").zova_fresh_build;
const zova_fresh_build_profile = @import("types.zig").zova_fresh_build_profile;
const zova_object_reader = @import("types.zig").zova_object_reader;
const zova_object_seekable_reader = @import("types.zig").zova_object_seekable_reader;
const zova_object_writer = @import("types.zig").zova_object_writer;
const zova_sql_destroy_callback = @import("types.zig").zova_sql_destroy_callback;
const zova_sql_function_call = @import("types.zig").zova_sql_function_call;
const zova_sql_result = @import("types.zig").zova_sql_result;
const zova_statement = @import("types.zig").zova_statement;
const zova_subscription = @import("types.zig").zova_subscription;

// This mode is private to the single-worker Emscripten build. Native callers
// always retain per-handle serialization.
const AbiMutex = if (@import("builtin").os.tag == .emscripten) struct {
    pub fn lock(_: *@This()) void {}
    pub fn unlock(_: *@This()) void {}
} else struct {
    state: std.Io.Mutex = .init,
    // Per-mutex scheduling hook for deterministic concurrency tests only.
    before_lock: if (@import("builtin").is_test) ?*const fn (?*anyopaque) void else void = if (@import("builtin").is_test) null else {},
    before_lock_context: if (@import("builtin").is_test) ?*anyopaque else void = if (@import("builtin").is_test) null else {},

    pub fn lock(self: *AbiMutex) void {
        if (@import("builtin").is_test) if (self.before_lock) |hook| hook(self.before_lock_context);
        std.Io.Threaded.mutexLockUncancelable(&self.state);
    }

    pub fn unlock(self: *AbiMutex) void {
        std.Io.Threaded.mutexUnlock(&self.state);
    }
};

// These opaque declarations match `include/zova.h`. The real state lives in
// DatabaseHandle and WriterHandle below so C callers cannot depend on layout.

pub const DatabaseHandle = struct {
    db: zova.Database,
    dynamic_extensions: ?zova.DynamicExtensionSet = null,
    extension_registry: ?zova.DynamicExtensionOwnedRegistry = null,
    // One C ABI database handle is internally serialized. This mutex protects
    // the SQLite/Zova handle, child-handle counts, and connection-scoped error
    // message. It is intentionally per-handle, not global; separate handles can
    // still run independently and follow normal SQLite locking behavior.
    mutex: AbiMutex = .{},
    live_statements: usize = 0,
    live_writers: usize = 0,
    live_readers: usize = 0,
    live_subscriptions: usize = 0,
    fresh_build_active: bool = false,
    sql_functions: std.ArrayList(SqlFunctionRegistration) = .empty,
    // Connection-scoped diagnostic text. This mirrors SQLite's model closely:
    // callers can ask the database handle for the most recent useful message,
    // and the pointer is borrowed until another call on the handle replaces it.
    last_error: ?[:0]u8 = null,
    /// Holds `last_error`, truncated, when allocating its copy failed, so low
    /// memory does not leave the message empty.
    last_error_fallback: [256:0]u8 = undefined,
    /// The first SQLite failure of the current call, which `last_error`
    /// reports in place of what cleanup left in `sqlite3_errmsg`.
    sqlite_failure: sqlite.Failure = .{},
    /// The pool that owns this handle, or null for a standalone handle. A
    /// pool handle is closed by `zova_pool_close`, never by
    /// `zova_database_close`.
    pool: ?*PoolHandle = null,
    /// Reader index in the pool, or `pool_writer_slot` for the writer.
    pool_slot: u32 = 0,
    /// Set while a pool handle is not checked out; ordinary calls refuse it.
    pool_idle: bool = false,
};

pub const pool_writer_slot = std.math.maxInt(u32);

pub const PoolHandle = struct {
    checkout: pool_impl.Checkout,
    writer: *DatabaseHandle,
    readers: []*DatabaseHandle,
    dynamic_extensions: ?zova.DynamicExtensionSet = null,
    extension_registry: ?zova.DynamicExtensionOwnedRegistry = null,
    /// Subscriptions shared by every member, so notifications cross handles.
    subscriptions: notify.Subscriptions = notify.Subscriptions.init(allocator),
    /// Subscriptions made with zova_pool_listen; close refuses while any
    /// is open.
    live_subscriptions: std.atomic.Value(usize) = .init(0),

    /// The writer first, then every reader.
    pub fn member(self: *PoolHandle, index: usize) *DatabaseHandle {
        return if (index == 0) self.writer else self.readers[index - 1];
    }

    pub fn memberCount(self: *const PoolHandle) usize {
        return self.readers.len + 1;
    }
};

pub fn poolHandle(pool: ?*zova_pool) ?*PoolHandle {
    const ptr = pool orelse return null;
    return @ptrCast(@alignCast(ptr));
}

pub const DeferredFreshIndex = struct {
    name: [:0]u8,
    sql: [:0]u8,
};

pub const FreshBuildCachePolicy = enum {
    graph_only,
    session,
    graph_and_deferred_indexes,
};

pub const FreshBuildCacheDiagnostics = struct {
    deferred_index_ms: f64 = 0,
    cache_restore_ms: f64 = 0,
    transaction_finish_ms: f64 = 0,
    baseline_foreign_key_check_ms: f64 = 0,
    baseline_foreign_key_check_ran: bool = false,
    foreign_key_check_ms: f64 = 0,
    foreign_key_check_ran: bool = false,
    deferred_foreign_keys_pending: bool = false,
    validation_fast_path: bool = false,
};

const FreshBuildValidationEvidence = struct {
    foreign_keys_enforced: bool,
    baseline_foreign_keys_validated: bool,
};

pub const FreshBuildHandle = struct {
    database: *DatabaseHandle,
    owns_transaction: bool,
    previous_cache_size: ?i64 = null,
    active: bool = true,
    deferred_indexes: std.ArrayList(DeferredFreshIndex) = .empty,
    prepared_tables: std.ArrayList([]u8) = .empty,
    node_keys: []i64 = &.{},
    edge_keys: []i64 = &.{},
    graph_loaded: bool = false,
    validation: FreshBuildValidationEvidence,
    profile: zova_fresh_build_profile = .{},
    cache_diagnostics: FreshBuildCacheDiagnostics = .{},

    pub fn deinit(self: *FreshBuildHandle) void {
        for (self.deferred_indexes.items) |item| {
            allocator.free(item.name);
            allocator.free(item.sql);
        }
        self.deferred_indexes.deinit(allocator);
        for (self.prepared_tables.items) |name| allocator.free(name);
        self.prepared_tables.deinit(allocator);
        if (self.node_keys.len != 0) allocator.free(self.node_keys);
        if (self.edge_keys.len != 0) allocator.free(self.edge_keys);
    }
};

const SqlFunctionRegistration = struct {
    name: [:0]u8,
    arity: c_int,

    pub fn deinit(self: *SqlFunctionRegistration) void {
        allocator.free(self.name);
    }
};

pub const SqlScalarFunctionContext = struct {
    user_data: ?*anyopaque,
    callback: *const fn (?*anyopaque, ?*const zova_sql_function_call, ?*zova_sql_result) callconv(.c) void,
    destroy: zova_sql_destroy_callback,
};

pub const WriterHandle = struct {
    // Writers are child handles tied to one database handle. Writer methods
    // serialize through the parent database mutex.
    db: *DatabaseHandle,
    writer: zova.ObjectWriter,
};

pub const ReaderHandle = struct {
    // Readers retain a manifest statement and therefore borrow the parent
    // database handle for their entire lifetime. Reader calls serialize
    // through the same parent mutex as statements and writers.
    db: *DatabaseHandle,
    reader: zova.ObjectReader,
};

pub const SeekableReaderHandle = struct {
    // Seekable readers pin no snapshot, but they borrow the parent database
    // connection and count as live readers until destroyed. Calls serialize
    // through the parent mutex.
    db: *DatabaseHandle,
    reader: zova.ObjectSeekableReader,
};

pub const StatementHandle = struct {
    // Statements borrow their parent database handle and must be finalized
    // before closing the database. Statement methods serialize through the
    // parent database mutex.
    db: *DatabaseHandle,
    statement: sqlite.Statement,
};

pub const SubscriptionHandle = struct {
    // A subscription is a child of one database handle (zova_database_listen)
    // or of a pool (zova_pool_listen). Receive and close on a database child
    // serialize through the parent database mutex; a pool child relies on
    // the pool's subscription lock and has no handle diagnostics.
    parent: union(enum) {
        db: *DatabaseHandle,
        pool: *PoolHandle,
    },
    subscription: zova.NotificationSubscription,
};

// Keep these numeric values synchronized with `include/zova.h`. Existing values
// should be treated as ABI surface once a release containing them is published.

/// Return a locked ordinary-operation handle. The caller must unlock on every
/// exit. Check exclusion under the execution lock, never before acquiring it.
pub fn lockDatabaseHandle(db: ?*zova_database) ?*DatabaseHandle {
    const handle = databaseHandleRaw(db) orelse return null;
    lockDatabaseCall(handle);
    if (handle.fresh_build_active or handle.pool_idle) {
        handle.mutex.unlock();
        return null;
    }
    return handle;
}

/// Lock `handle` for one C ABI call. The call starts with no recorded SQLite
/// failure, so its diagnostics describe its own first failure.
pub fn lockDatabaseCall(handle: *DatabaseHandle) void {
    handle.mutex.lock();
    handle.db.sqlite_db.recordFailures(&handle.sqlite_failure);
}

pub fn databaseHandleRaw(db: ?*zova_database) ?*DatabaseHandle {
    const ptr = db orelse return null;
    return @ptrCast(@alignCast(ptr));
}

/// Return an active session with its parent mutex held; caller must unlock.
/// Terminal pointer destruction still requires caller coordination.
pub fn lockFreshBuildHandle(build: ?*zova_fresh_build) ?*FreshBuildHandle {
    const ptr = build orelse return null;
    const handle: *FreshBuildHandle = @ptrCast(@alignCast(ptr));
    lockDatabaseCall(handle.database);
    if (!handle.active) {
        handle.database.mutex.unlock();
        return null;
    }
    return handle;
}

pub fn writerHandle(writer: ?*zova_object_writer) ?*WriterHandle {
    const ptr = writer orelse return null;
    return @ptrCast(@alignCast(ptr));
}

pub fn readerHandle(reader: ?*zova_object_reader) ?*ReaderHandle {
    const ptr = reader orelse return null;
    return @ptrCast(@alignCast(ptr));
}

pub fn seekableReaderHandle(reader: ?*zova_object_seekable_reader) ?*SeekableReaderHandle {
    const ptr = reader orelse return null;
    return @ptrCast(@alignCast(ptr));
}

pub fn statementHandle(statement: ?*zova_statement) ?*StatementHandle {
    const ptr = statement orelse return null;
    return @ptrCast(@alignCast(ptr));
}

pub fn subscriptionHandle(subscription: ?*zova_subscription) ?*SubscriptionHandle {
    const ptr = subscription orelse return null;
    return @ptrCast(@alignCast(ptr));
}

// A null pointer is valid only for empty byte slices. That keeps empty objects
// and zero-length range buffers ergonomic while still catching bad lengths.
