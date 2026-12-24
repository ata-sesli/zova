//! Private C ABI handle state, mutexes, and checked handle conversion.

const std = @import("std");
const zova = @import("../zova.zig");
const sqlite = @import("../sqlite.zig");
const pool_impl = @import("../pool.zig");
const notify = @import("../notify.zig");

const allocator = @import("values.zig").allocator;
const failDbStatusString = @import("errors.zig").failDbStatusString;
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
const zova_status = @import("types.zig").zova_status;

// This mode is private to the single-worker Emscripten build. Native callers
// always retain per-handle serialization.
pub const AbiMutex = if (@import("builtin").os.tag == .emscripten) struct {
    pub fn lock(_: *@This()) void {}
    pub fn lockInTurn(_: *@This()) void {}
    pub fn unlock(_: *@This()) void {}
} else struct {
    state: std.Io.Mutex = .init,
    /// Held by the one caller next in line for `state`. The mutex is not
    /// fair: a thread that unlocks and locks it again at once beats the
    /// waiter it woke. `lockInTurn` waits behind a caller that waits.
    turn: std.Io.Mutex = .init,
    // Per-mutex scheduling hook for deterministic concurrency tests only.
    before_lock: if (@import("builtin").is_test) ?*const fn (?*anyopaque) void else void = if (@import("builtin").is_test) null else {},
    before_lock_context: if (@import("builtin").is_test) ?*anyopaque else void = if (@import("builtin").is_test) null else {},

    pub fn lock(self: *AbiMutex) void {
        if (@import("builtin").is_test) if (self.before_lock) |hook| hook(self.before_lock_context);
        if (!self.state.tryLock()) self.lockInTurn();
    }

    /// `lock` for a call that its caller repeats in a loop, such as a build
    /// step: a caller already waiting goes first.
    pub fn lockInTurn(self: *AbiMutex) void {
        std.Io.Threaded.mutexLockUncancelable(&self.turn);
        defer std.Io.Threaded.mutexUnlock(&self.turn);
        std.Io.Threaded.mutexLockUncancelable(&self.state);
    }

    pub fn unlock(self: *AbiMutex) void {
        std.Io.Threaded.mutexUnlock(&self.state);
    }
};

// These opaque declarations match `include/zova.h`. The real state lives in
// DatabaseHandle and WriterHandle below so C callers cannot depend on layout.

/// What a `zova_database` pointer points at: the `abi_tag` field of a
/// database handle or of a store view. Callers only ever see the address of
/// the tag, so the handles' own layout stays private.
pub const AbiTag = enum(u32) {
    database = 0x7a6f_7664,
    store_view = 0x7a6f_7673,
    _,
};

pub const DatabaseHandle = struct {
    abi_tag: AbiTag = .database,
    db: zova.Database,
    /// Live store views of this handle. Close detaches them, so a later call
    /// through one fails with `ZOVA_BOUND_STORE_NOT_FOUND` instead of
    /// reaching freed memory.
    views: std.ArrayList(*StoreViewHandle) = .empty,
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
    /// Online index build handles (#419); close refuses while any is live.
    live_index_builds: usize = 0,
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
    /// Reader or writer index in the pool (`pool_writer`).
    pool_slot: u32 = 0,
    /// A pool writer, not a reader.
    pool_writer: bool = false,
    /// Set while a pool handle is not checked out; ordinary calls refuse it.
    pool_idle: bool = false,
};

/// The C pointer for `handle`.
pub fn databaseAbi(handle: *DatabaseHandle) *zova_database {
    return @ptrCast(&handle.abi_tag);
}

/// A `zova_database` that routes the calls of one store kind to one bound
/// store of its parent handle (zova_database_store_view). It shares the
/// parent's connection, mutex and diagnostics.
pub const StoreViewHandle = struct {
    abi_tag: AbiTag = .store_view,
    /// Null once the parent handle is closed.
    parent: ?*DatabaseHandle,
    view: zova.StoreView,
};

pub fn storeViewAbi(view: *StoreViewHandle) *zova_database {
    return @ptrCast(&view.abi_tag);
}

fn abiTag(db: *zova_database) *AbiTag {
    return @ptrCast(@alignCast(db));
}

pub fn storeViewHandle(db: ?*zova_database) ?*StoreViewHandle {
    const ptr = db orelse return null;
    const tag = abiTag(ptr);
    if (tag.* != .store_view) return null;
    return @alignCast(@fieldParentPtr("abi_tag", tag));
}

pub const PoolHandle = struct {
    checkout: pool_impl.Checkout,
    writers: []*DatabaseHandle,
    readers: []*DatabaseHandle,
    dynamic_extensions: ?zova.DynamicExtensionSet = null,
    extension_registry: ?zova.DynamicExtensionOwnedRegistry = null,
    /// Subscriptions shared by every member, so notifications cross handles.
    subscriptions: notify.Subscriptions = notify.Subscriptions.init(allocator),
    /// Subscriptions made with zova_pool_listen; close refuses while any
    /// is open.
    live_subscriptions: std.atomic.Value(usize) = .init(0),

    /// Every writer, then every reader.
    pub fn member(self: *PoolHandle, index: usize) *DatabaseHandle {
        return if (index < self.writers.len) self.writers[index] else self.readers[index - self.writers.len];
    }

    pub fn memberCount(self: *const PoolHandle) usize {
        return self.writers.len + self.readers.len;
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
    /// Owns the two lists below and their items; a test can replace it.
    list_allocator: std.mem.Allocator = allocator,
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
            self.list_allocator.free(item.name);
            self.list_allocator.free(item.sql);
        }
        self.deferred_indexes.deinit(self.list_allocator);
        for (self.prepared_tables.items) |name| self.list_allocator.free(name);
        self.prepared_tables.deinit(self.list_allocator);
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
/// A store view is not accepted; `lockFailure` gives the status to return.
/// A refusal sets the handle's last error message where a live handle exists:
/// not for a view of a closed handle, nor for an idle pool handle.
pub fn lockDatabaseHandle(db: ?*zova_database) ?*DatabaseHandle {
    if (storeViewHandle(db)) |view| return refuseView(view);
    const handle = databaseHandleRaw(db) orelse return null;
    return lockOrdinary(handle);
}

/// `lockDatabaseHandle` for a call of `kind`: a store view of `kind` locks
/// its parent and routes the call to the view's store.
pub fn lockKindHandle(db: ?*zova_database, kind: zova.StoreKind) ?*DatabaseHandle {
    const view = storeViewHandle(db) orelse return lockDatabaseHandle(db);
    if (view.view.kind != kind) return refuseView(view);
    const handle = lockOrdinary(view.parent orelse return null) orelse return null;
    handle.db.call_route = view.view;
    return handle;
}

/// `lockDatabaseHandle` for a call that acts on the whole handle, such as a
/// transaction call: a store view locks its parent.
pub fn lockParentHandle(db: ?*zova_database) ?*DatabaseHandle {
    const view = storeViewHandle(db) orelse return lockDatabaseHandle(db);
    return lockOrdinary(view.parent orelse return null);
}

/// The status of a call whose lock function returned null: on a store view,
/// `BOUND_STORE_NOT_FOUND` once its parent is closed and `MISUSE` for a call
/// the view does not accept; `INVALID_ARGUMENT` otherwise.
pub fn lockFailure(db: ?*zova_database) zova_status {
    const view = storeViewHandle(db) orelse return .INVALID_ARGUMENT;
    if (view.parent == null) return .BOUND_STORE_NOT_FOUND;
    return .MISUSE;
}

fn lockOrdinary(handle: *DatabaseHandle) ?*DatabaseHandle {
    lockDatabaseCall(handle);
    if (handle.fresh_build_active or handle.pool_idle) {
        if (!handle.pool_idle) _ = failDbStatusString(handle, .INVALID_ARGUMENT, "a fresh build is active on this handle; finish or abort it first");
        handle.mutex.unlock();
        return null;
    }
    return handle;
}

/// Detach the live store views of a handle that is about to be freed.
pub fn detachViews(handle: *DatabaseHandle) void {
    for (handle.views.items) |view| view.parent = null;
    handle.views.deinit(allocator);
}

/// Refuse a call that `view` does not accept.
pub fn refuseView(view: *StoreViewHandle) ?*DatabaseHandle {
    const handle = view.parent orelse return null;
    handle.mutex.lock();
    defer handle.mutex.unlock();
    if (!handle.pool_idle) _ = failDbStatusString(handle, .MISUSE, "a store view does not accept this call; make it on the database handle or on a view of its kind");
    return null;
}

/// Lock the handle behind `db`, its own or a view's parent, to read its last
/// error message. Unlike an ordinary call, it may run during a fresh build.
pub fn lockForMessage(db: ?*zova_database) ?*DatabaseHandle {
    const handle = (if (storeViewHandle(db)) |view| view.parent else databaseHandleRaw(db)) orelse return null;
    lockDatabaseCall(handle);
    if (handle.pool_idle) {
        handle.mutex.unlock();
        return null;
    }
    return handle;
}

/// Lock `handle` for one C ABI call. The call starts with no recorded SQLite
/// failure, so its diagnostics describe its own first failure, and with no
/// store-view route.
pub fn lockDatabaseCall(handle: *DatabaseHandle) void {
    handle.mutex.lock();
    beginCall(handle);
}

/// `lockDatabaseCall` for a call repeated in a loop; see
/// `AbiMutex.lockInTurn`.
pub fn lockDatabaseCallInTurn(handle: *DatabaseHandle) void {
    handle.mutex.lockInTurn();
    beginCall(handle);
}

fn beginCall(handle: *DatabaseHandle) void {
    handle.db.sqlite_db.recordFailures(&handle.sqlite_failure);
    handle.db.call_route = null;
}

pub fn databaseHandleRaw(db: ?*zova_database) ?*DatabaseHandle {
    const ptr = db orelse return null;
    const tag = abiTag(ptr);
    if (tag.* != .database) return null;
    return @alignCast(@fieldParentPtr("abi_tag", tag));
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
