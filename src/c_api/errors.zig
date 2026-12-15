//! C ABI status mapping and connection-owned diagnostic messages.

const std = @import("std");
const sqlite = @import("../sqlite.zig");
const zova_version = @import("../version.zig");
const cwal_set = @import("../database/cwal_set.zig");
const filesystem = @import("../database/filesystem.zig");
const migration_required_message = @import("../database/migration.zig").migration_required_message;

const DatabaseHandle = @import("handles.zig").DatabaseHandle;
const allocator = @import("values.zig").allocator;
const lockDatabaseHandle = @import("handles.zig").lockDatabaseHandle;
const lockParentHandle = @import("handles.zig").lockParentHandle;
const zova_database = @import("types.zig").zova_database;
const zova_message = @import("types.zig").zova_message;
const zova_message_free = @import("results.zig").zova_message_free;
const zova_status = @import("types.zig").zova_status;

pub fn zova_abi_version_major() callconv(.c) u32 {
    return zova_version.abi_version_major;
}

pub fn zova_abi_version_minor() callconv(.c) u32 {
    return zova_version.abi_version_minor;
}

pub fn zova_abi_version_patch() callconv(.c) u32 {
    return zova_version.abi_version_patch;
}

pub fn zova_abi_version_string() callconv(.c) [*:0]const u8 {
    return zova_version.abi_version_string;
}

// Accept a raw integer instead of a Zig enum so accidental or future C enum
// values cannot trigger a Zig enum safety check.

pub fn zova_status_name(status: c_int) callconv(.c) [*:0]const u8 {
    return statusName(status);
}

// Free functions are null-safe and reset containers. That makes repeated frees
// harmless for callers that follow the container API instead of freeing fields.

pub fn zova_database_last_error_message(db: ?*zova_database) callconv(.c) [*:0]const u8 {
    const handle = lockParentHandle(db) orelse return "invalid database handle";
    defer handle.mutex.unlock();
    if (handle.last_error) |message| return message.ptr;
    return "";
}

// No-handle operations cannot use connection-scoped diagnostics, so request
// structs optionally carry an owned zova_message for callers that want details.

pub fn failDb(handle: *DatabaseHandle, err: anyerror) zova_status {
    const status = statusFromError(err);
    setLastError(handle, err);
    return status;
}

pub fn failDbSqliteResult(handle: *DatabaseHandle, rc: c_int) zova_status {
    const sqlite_message = handle.db.errorMessage();
    if (!std.mem.eql(u8, sqlite_message, "not an error") and sqlite_message.len > 0) {
        setLastErrorString(handle, sqlite_message);
    } else {
        setLastErrorString(handle, "SQLite error");
    }
    return statusFromSqliteResultCode(rc);
}

pub fn failDbStatusString(handle: *DatabaseHandle, status: zova_status, message: []const u8) zova_status {
    setLastErrorString(handle, message);
    return status;
}

pub fn okDb(handle: *DatabaseHandle) zova_status {
    clearLastError(handle);
    return .OK;
}

pub fn failMessage(message: ?*zova_message, err: anyerror) zova_status {
    // A location refusal names the path and why (#296).
    setMessage(message, filesystem.takeDetail(err) orelse fixedMessage(err) orelse @errorName(err));
    return statusFromError(err);
}

/// `failMessage` for a failed open: a CWAL open's own detail first (the
/// writer-slot limit), when it failed with the error being reported.
pub fn failOpenMessage(message: ?*zova_message, err: anyerror) zova_status {
    if (cwal_set.takeOpenDetail(err)) |detail| {
        setMessage(message, detail);
        return statusFromError(err);
    }
    return failMessage(message, err);
}

pub fn failMessageStatusString(message: ?*zova_message, status: zova_status, text: []const u8) zova_status {
    setMessage(message, text);
    return status;
}

// Prefer the message SQLite gave when the call failed, then Zova's fixed
// message for a failure SQLite did not report, then SQLite's current error
// when this call caused it; fall back to the Zig error name for other Zova-native
// failures or argument validation.

fn setLastError(handle: *DatabaseHandle, err: anyerror) void {
    if (filesystem.takeDetail(err)) |message| return setLastErrorString(handle, message);
    if (handle.sqlite_failure.message(err)) |message| return setLastErrorString(handle, message);
    if (fixedMessage(err)) |message| return setLastErrorString(handle, message);
    setLastErrorString(handle, currentSqliteError(handle) orelse @errorName(err));
}

/// The message of the failure SQLite last reported in this call
/// (`Database.recordFailures` clears an earlier call's). Null after a success,
/// for which SQLite has texts too ("no more rows available").
fn currentSqliteError(handle: *DatabaseHandle) ?[]const u8 {
    switch (sqlite.c.sqlite3_errcode(handle.db.sqlite_db.handle)) {
        sqlite.c.SQLITE_OK, sqlite.c.SQLITE_ROW, sqlite.c.SQLITE_DONE => return null,
        else => {},
    }
    const message = handle.db.errorMessage();
    return if (message.len != 0) message else null;
}

fn setLastErrorString(handle: *DatabaseHandle, message: []const u8) void {
    clearLastError(handle);
    setLastErrorCopy(handle, message, allocator.dupeSentinel(u8, message, 0) catch null);
}

/// Store `copy` of `message`, or, when allocating the copy failed, as much of
/// `message` as fits in the handle's fallback buffer.
pub fn setLastErrorCopy(handle: *DatabaseHandle, message: []const u8, copy: ?[:0]u8) void {
    if (copy) |owned| {
        handle.last_error = owned;
        return;
    }
    const buffer = &handle.last_error_fallback;
    var len = @min(message.len, buffer.len);
    // Do not cut a UTF-8 sequence in half.
    if (len < message.len) while (len > 0 and (message[len] & 0xc0) == 0x80) : (len -= 1) {};
    @memcpy(buffer[0..len], message[0..len]);
    buffer[len] = 0;
    handle.last_error = buffer[0..len :0];
}

pub fn clearLastError(handle: *DatabaseHandle) void {
    if (handle.last_error) |message| {
        if (message.ptr != &handle.last_error_fallback) allocator.free(message);
    }
    handle.last_error = null;
}

fn setMessage(message: ?*zova_message, text: []const u8) void {
    const out = message orelse return;
    clearMessage(out);
    const copy = allocator.dupeSentinel(u8, text, 0) catch return;
    out.* = .{ .data = copy.ptr, .len = text.len };
}

pub fn clearMessage(message: ?*zova_message) void {
    const out = message orelse return;
    zova_message_free(out);
}

/// The message for a stable status that Zova, not SQLite, reports, so that it
/// never reaches the caller with an empty or unrelated SQLite message.
fn fixedMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.CommitSetBroken => "the CWAL set is broken: a member is fenced by a cross-file commit that failed or died after part of it had published, and recovery could not clear it for this call; roll back and retry the transaction, and if this persists, close every handle of the set, then reopen",
        error.CommitSetNeedsRepair => "the CWAL set needs repair: recovery found a state it cannot resolve; run zova salvage instead of retrying the open",
        error.MemberOwned => "a CWAL member file belongs to another set, has more than one hard link, or is still held by a reader of the set it was unbound from",
        error.UnsupportedFilesystem => "the database is on a network filesystem; Zova databases need a local filesystem",
        error.Conflict => "the transaction conflicted with another CWAL writer and was aborted; roll back and retry the whole transaction",
        error.MigrationRequired => migration_required_message,
        error.ReplicationBackpressure => "the replication copy lag is at its limit under the backpressure policy; retry the write after the producer catches up",
        error.ReplicationHistoryInvalidated => "the replication history was invalidated; standbys must be created again from a bootstrap",
        error.ReplicationHistoryUnavailable => "the replication history no longer holds that envelope; the standby must be created again from a bootstrap",
        error.ReplicationHistoryDiscontinuity => "a member of the replication-enabled set was changed outside Zova; the history must be minted again",
        error.ReplicationHistoryMismatch => "the envelope or request names a different replication history",
        error.ReplicationEnvelopeNotReady => "the replication envelope is not cut yet; retry later",
        error.ReplicationEnvelopeOutOfOrder => "the standby expected the envelope after its received position",
        error.ReplicationNeedsBootstrap => "the standby has no valid sidecar or bootstrap; delete it and create it again from a bootstrap",
        error.ReplicationStandby => "the database is a replication standby; open it read-only or promote it",
        error.ReplicationFormatCorrupt => "the replication envelope or bootstrap is invalid, or does not continue the standby's received position",
        error.PreparedIdInUse => "the prepared-transaction id is held or recorded on this set; ids are never reused",
        error.PreparedMemberChanged => "a store the prepared transaction writes changed since its prepare; nothing was applied and the transaction stays prepared",
        error.PrepareReplicated => "prepared transactions are not available on a replication-enabled set",
        error.BoundStoreLimit => "every bound-store slot is taken: a database binds at most 30 stores; unbind a store first",
        error.TrackingBackpressure => "the tracked table's history is over a hard limit; retry the write after an acknowledgement or maintenance makes progress",
        error.TrackingExpired => "the tracking consumer expired; its expiry names the reason; register it again",
        error.TrackingIncarnationChanged => "the table's tracking history or the consumer's registration changed since the cursor was issued; register again or read without the cursor",
        error.TrackingNotTracked => "the table is not tracked",
        error.TrackingAlreadyTracked => "the table is already tracked",
        error.TrackingConsumerNotFound => "no tracking consumer of that name is registered for the table",
        error.TrackingOrphaned => "the tracked table was dropped; untrack it by the name it was tracked under",
        error.IndexChanged => "the index under the build was dropped, replaced or renamed, or another execution of the build took over; its status says what is left",
        error.IndexBuildExpired => "the index build spent its snapshot budget; it is left resumable: resume or cancel it",
        error.IndexExists => "an index or table of that name exists",
        else => null,
    };
}

// This is the only error translation table for the ABI. New public Zova errors
// should be considered here deliberately instead of leaking as SQLITE_ERROR.

fn statusFromError(err: anyerror) zova_status {
    return switch (err) {
        error.OutOfMemory, error.NoMemory => .OUT_OF_MEMORY,
        error.Busy => .BUSY,
        error.BusySnapshot => .BUSY_SNAPSHOT,
        error.Locked => .LOCKED,
        error.Constraint => .CONSTRAINT,
        error.CantOpen => .CANT_OPEN,
        error.ReadOnly => .READ_ONLY,
        error.Corrupt => .CORRUPT,
        error.Misuse => .MISUSE,
        error.NotZovaPath => .NOT_ZOVA_PATH,
        error.NotZovaDatabase => .NOT_ZOVA_DATABASE,
        error.UnsupportedZovaVersion => .UNSUPPORTED_ZOVA_VERSION,
        error.MigrationRequired => .MIGRATION_REQUIRED,
        error.UnsupportedLegacyFormat => .UNSUPPORTED_LEGACY_FORMAT,
        error.UnsupportedFutureFormat => .UNSUPPORTED_FUTURE_FORMAT,
        error.NoMigrationPath => .NO_MIGRATION_PATH,
        error.CommitSetBroken => .COMMIT_SET_BROKEN,
        error.CommitSetNeedsRepair => .COMMIT_SET_NEEDS_REPAIR,
        error.MemberOwned => .MEMBER_OWNED,
        error.UnsupportedFilesystem => .UNSUPPORTED_FILESYSTEM,
        error.Conflict => .CONFLICT,
        error.DestinationExists => .DESTINATION_EXISTS,
        error.ZovaNameConflict => .ZOVA_NAME_CONFLICT,
        error.ObjectNotFound => .OBJECT_NOT_FOUND,
        error.ObjectAlreadyExists => .OBJECT_ALREADY_EXISTS,
        error.ObjectChunkNotFound => .OBJECT_CHUNK_NOT_FOUND,
        error.ObjectChunkHashMismatch => .OBJECT_CHUNK_HASH_MISMATCH,
        error.ObjectCorrupt => .OBJECT_CORRUPT,
        error.ObjectManifestInvalid => .OBJECT_MANIFEST_INVALID,
        error.ObjectRangeInvalid => .OBJECT_RANGE_INVALID,
        error.ObjectTooLarge => .OBJECT_TOO_LARGE,
        error.ObjectTransactionActive => .OBJECT_TRANSACTION_ACTIVE,
        error.ObjectWriterClosed => .OBJECT_WRITER_CLOSED,
        error.ObjectReaderClosed => .OBJECT_READER_CLOSED,
        error.BoundStoreExists => .BOUND_STORE_EXISTS,
        error.BoundStoreNotFound => .BOUND_STORE_NOT_FOUND,
        error.BoundStoreInvalid => .BOUND_STORE_INVALID,
        error.BoundStoreLimit => .BOUND_STORE_LIMIT,
        error.VectorCollectionExists => .VECTOR_COLLECTION_EXISTS,
        error.VectorCollectionNotFound => .VECTOR_COLLECTION_NOT_FOUND,
        error.VectorNotFound => .VECTOR_NOT_FOUND,
        error.VectorDimensionMismatch => .VECTOR_DIMENSION_MISMATCH,
        error.VectorCorrupt => .VECTOR_CORRUPT,
        error.VectorInvalid => .VECTOR_INVALID,
        error.GraphExists => .GRAPH_EXISTS,
        error.GraphNotFound => .GRAPH_NOT_FOUND,
        error.GraphNodeNotFound => .GRAPH_NODE_NOT_FOUND,
        error.GraphEdgeNotFound => .GRAPH_EDGE_NOT_FOUND,
        error.GraphInvalid => .GRAPH_INVALID,
        error.ExtensionNotFound => .EXTENSION_NOT_FOUND,
        error.ExtensionExists => .EXTENSION_EXISTS,
        error.ExtensionInvalid => .EXTENSION_INVALID,
        error.ExtensionIncompatible => .EXTENSION_INCOMPATIBLE,
        error.ExtensionUnavailable => .EXTENSION_UNAVAILABLE,
        error.ExtensionUntrusted => .EXTENSION_UNAVAILABLE,
        error.ExtensionLoadFailed => .EXTENSION_UNAVAILABLE,
        error.KvTooLarge => .KV_TOO_LARGE,
        error.KvCorrupt => .KV_CORRUPT,
        error.ReplicationBackpressure => .REPLICATION_BACKPRESSURE,
        error.ReplicationHistoryInvalidated => .REPLICATION_HISTORY_INVALIDATED,
        error.ReplicationHistoryUnavailable => .REPLICATION_HISTORY_UNAVAILABLE,
        error.ReplicationHistoryDiscontinuity => .REPLICATION_HISTORY_DISCONTINUITY,
        error.ReplicationHistoryMismatch => .REPLICATION_HISTORY_MISMATCH,
        error.ReplicationEnvelopeNotReady => .REPLICATION_ENVELOPE_NOT_READY,
        error.ReplicationEnvelopeOutOfOrder => .REPLICATION_ENVELOPE_OUT_OF_ORDER,
        error.ReplicationNeedsBootstrap => .REPLICATION_NEEDS_BOOTSTRAP,
        error.ReplicationStandby => .REPLICATION_STANDBY,
        error.ReplicationFormatCorrupt => .REPLICATION_ENVELOPE_CORRUPT,
        error.PreparedIdInUse => .PREPARED_ID_IN_USE,
        error.PreparedMemberChanged => .PREPARED_MEMBER_CHANGED,
        error.PrepareReplicated => .PREPARE_REPLICATED,
        error.TrackingBackpressure => .TRACKING_BACKPRESSURE,
        error.TrackingExpired => .TRACKING_EXPIRED,
        error.TrackingIncarnationChanged => .TRACKING_INCARNATION_CHANGED,
        error.TrackingNotTracked => .TRACKING_NOT_TRACKED,
        error.TrackingAlreadyTracked => .TRACKING_ALREADY_TRACKED,
        error.TrackingConsumerNotFound => .TRACKING_CONSUMER_NOT_FOUND,
        error.TrackingOrphaned => .TRACKING_ORPHANED,
        error.IndexChanged => .INDEX_CHANGED,
        error.IndexBuildExpired => .INDEX_BUILD_EXPIRED,
        error.IndexExists => .INDEX_EXISTS,
        error.InvalidArgument => .INVALID_ARGUMENT,
        else => .SQLITE_ERROR,
    };
}

fn statusFromSqliteResultCode(rc: c_int) zova_status {
    return switch (rc) {
        sqlite.c.SQLITE_OK => .OK,
        sqlite.c.SQLITE_BUSY => .BUSY,
        sqlite.c.SQLITE_LOCKED => .LOCKED,
        sqlite.c.SQLITE_CONSTRAINT => .CONSTRAINT,
        sqlite.c.SQLITE_CANTOPEN => .CANT_OPEN,
        sqlite.c.SQLITE_READONLY => .READ_ONLY,
        sqlite.c.SQLITE_CORRUPT => .CORRUPT,
        sqlite.c.SQLITE_MISUSE => .MISUSE,
        sqlite.c.SQLITE_NOMEM => .OUT_OF_MEMORY,
        else => .SQLITE_ERROR,
    };
}

fn statusName(status: c_int) [*:0]const u8 {
    return switch (status) {
        @backingInt(zova_status.OK) => "ZOVA_OK",
        @backingInt(zova_status.INVALID_ARGUMENT) => "ZOVA_INVALID_ARGUMENT",
        @backingInt(zova_status.OUT_OF_MEMORY) => "ZOVA_OUT_OF_MEMORY",
        @backingInt(zova_status.BUSY) => "ZOVA_BUSY",
        @backingInt(zova_status.LOCKED) => "ZOVA_LOCKED",
        @backingInt(zova_status.CONSTRAINT) => "ZOVA_CONSTRAINT",
        @backingInt(zova_status.CANT_OPEN) => "ZOVA_CANT_OPEN",
        @backingInt(zova_status.READ_ONLY) => "ZOVA_READ_ONLY",
        @backingInt(zova_status.CORRUPT) => "ZOVA_CORRUPT",
        @backingInt(zova_status.MISUSE) => "ZOVA_MISUSE",
        @backingInt(zova_status.SQLITE_ERROR) => "ZOVA_SQLITE_ERROR",
        @backingInt(zova_status.INTERRUPTED) => "ZOVA_INTERRUPTED",
        @backingInt(zova_status.BUSY_SNAPSHOT) => "ZOVA_BUSY_SNAPSHOT",
        @backingInt(zova_status.NOT_ZOVA_PATH) => "ZOVA_NOT_ZOVA_PATH",
        @backingInt(zova_status.NOT_ZOVA_DATABASE) => "ZOVA_NOT_ZOVA_DATABASE",
        @backingInt(zova_status.UNSUPPORTED_ZOVA_VERSION) => "ZOVA_UNSUPPORTED_ZOVA_VERSION",
        @backingInt(zova_status.DESTINATION_EXISTS) => "ZOVA_DESTINATION_EXISTS",
        @backingInt(zova_status.ZOVA_NAME_CONFLICT) => "ZOVA_ZOVA_NAME_CONFLICT",
        @backingInt(zova_status.MIGRATION_REQUIRED) => "ZOVA_MIGRATION_REQUIRED",
        @backingInt(zova_status.UNSUPPORTED_FUTURE_FORMAT) => "ZOVA_UNSUPPORTED_FUTURE_FORMAT",
        @backingInt(zova_status.UNSUPPORTED_LEGACY_FORMAT) => "ZOVA_UNSUPPORTED_LEGACY_FORMAT",
        @backingInt(zova_status.NO_MIGRATION_PATH) => "ZOVA_NO_MIGRATION_PATH",
        @backingInt(zova_status.COMMIT_SET_BROKEN) => "ZOVA_COMMIT_SET_BROKEN",
        @backingInt(zova_status.COMMIT_SET_NEEDS_REPAIR) => "ZOVA_COMMIT_SET_NEEDS_REPAIR",
        @backingInt(zova_status.MEMBER_OWNED) => "ZOVA_MEMBER_OWNED",
        @backingInt(zova_status.UNSUPPORTED_FILESYSTEM) => "ZOVA_UNSUPPORTED_FILESYSTEM",
        @backingInt(zova_status.CONFLICT) => "ZOVA_CONFLICT",
        @backingInt(zova_status.OBJECT_NOT_FOUND) => "ZOVA_OBJECT_NOT_FOUND",
        @backingInt(zova_status.OBJECT_ALREADY_EXISTS) => "ZOVA_OBJECT_ALREADY_EXISTS",
        @backingInt(zova_status.OBJECT_CHUNK_NOT_FOUND) => "ZOVA_OBJECT_CHUNK_NOT_FOUND",
        @backingInt(zova_status.OBJECT_CHUNK_HASH_MISMATCH) => "ZOVA_OBJECT_CHUNK_HASH_MISMATCH",
        @backingInt(zova_status.OBJECT_CORRUPT) => "ZOVA_OBJECT_CORRUPT",
        @backingInt(zova_status.OBJECT_MANIFEST_INVALID) => "ZOVA_OBJECT_MANIFEST_INVALID",
        @backingInt(zova_status.OBJECT_RANGE_INVALID) => "ZOVA_OBJECT_RANGE_INVALID",
        @backingInt(zova_status.OBJECT_TOO_LARGE) => "ZOVA_OBJECT_TOO_LARGE",
        @backingInt(zova_status.OBJECT_TRANSACTION_ACTIVE) => "ZOVA_OBJECT_TRANSACTION_ACTIVE",
        @backingInt(zova_status.OBJECT_WRITER_CLOSED) => "ZOVA_OBJECT_WRITER_CLOSED",
        @backingInt(zova_status.OBJECT_READER_CLOSED) => "ZOVA_OBJECT_READER_CLOSED",
        @backingInt(zova_status.BOUND_STORE_EXISTS) => "ZOVA_BOUND_STORE_EXISTS",
        @backingInt(zova_status.BOUND_STORE_NOT_FOUND) => "ZOVA_BOUND_STORE_NOT_FOUND",
        @backingInt(zova_status.BOUND_STORE_INVALID) => "ZOVA_BOUND_STORE_INVALID",
        @backingInt(zova_status.BOUND_STORE_LIMIT) => "ZOVA_BOUND_STORE_LIMIT",
        @backingInt(zova_status.VECTOR_COLLECTION_EXISTS) => "ZOVA_VECTOR_COLLECTION_EXISTS",
        @backingInt(zova_status.VECTOR_COLLECTION_NOT_FOUND) => "ZOVA_VECTOR_COLLECTION_NOT_FOUND",
        @backingInt(zova_status.VECTOR_NOT_FOUND) => "ZOVA_VECTOR_NOT_FOUND",
        @backingInt(zova_status.VECTOR_DIMENSION_MISMATCH) => "ZOVA_VECTOR_DIMENSION_MISMATCH",
        @backingInt(zova_status.VECTOR_CORRUPT) => "ZOVA_VECTOR_CORRUPT",
        @backingInt(zova_status.VECTOR_INVALID) => "ZOVA_VECTOR_INVALID",
        @backingInt(zova_status.GRAPH_EXISTS) => "ZOVA_GRAPH_EXISTS",
        @backingInt(zova_status.GRAPH_NOT_FOUND) => "ZOVA_GRAPH_NOT_FOUND",
        @backingInt(zova_status.GRAPH_NODE_NOT_FOUND) => "ZOVA_GRAPH_NODE_NOT_FOUND",
        @backingInt(zova_status.GRAPH_EDGE_NOT_FOUND) => "ZOVA_GRAPH_EDGE_NOT_FOUND",
        @backingInt(zova_status.GRAPH_INVALID) => "ZOVA_GRAPH_INVALID",
        @backingInt(zova_status.EXTENSION_NOT_FOUND) => "ZOVA_EXTENSION_NOT_FOUND",
        @backingInt(zova_status.EXTENSION_EXISTS) => "ZOVA_EXTENSION_EXISTS",
        @backingInt(zova_status.EXTENSION_INVALID) => "ZOVA_EXTENSION_INVALID",
        @backingInt(zova_status.EXTENSION_INCOMPATIBLE) => "ZOVA_EXTENSION_INCOMPATIBLE",
        @backingInt(zova_status.EXTENSION_UNAVAILABLE) => "ZOVA_EXTENSION_UNAVAILABLE",
        @backingInt(zova_status.KV_TOO_LARGE) => "ZOVA_KV_TOO_LARGE",
        @backingInt(zova_status.KV_CORRUPT) => "ZOVA_KV_CORRUPT",
        @backingInt(zova_status.REPLICATION_BACKPRESSURE) => "ZOVA_REPLICATION_BACKPRESSURE",
        @backingInt(zova_status.REPLICATION_HISTORY_INVALIDATED) => "ZOVA_REPLICATION_HISTORY_INVALIDATED",
        @backingInt(zova_status.REPLICATION_HISTORY_UNAVAILABLE) => "ZOVA_REPLICATION_HISTORY_UNAVAILABLE",
        @backingInt(zova_status.REPLICATION_HISTORY_DISCONTINUITY) => "ZOVA_REPLICATION_HISTORY_DISCONTINUITY",
        @backingInt(zova_status.REPLICATION_HISTORY_MISMATCH) => "ZOVA_REPLICATION_HISTORY_MISMATCH",
        @backingInt(zova_status.REPLICATION_ENVELOPE_NOT_READY) => "ZOVA_REPLICATION_ENVELOPE_NOT_READY",
        @backingInt(zova_status.REPLICATION_ENVELOPE_OUT_OF_ORDER) => "ZOVA_REPLICATION_ENVELOPE_OUT_OF_ORDER",
        @backingInt(zova_status.REPLICATION_NEEDS_BOOTSTRAP) => "ZOVA_REPLICATION_NEEDS_BOOTSTRAP",
        @backingInt(zova_status.REPLICATION_STANDBY) => "ZOVA_REPLICATION_STANDBY",
        @backingInt(zova_status.REPLICATION_ENVELOPE_CORRUPT) => "ZOVA_REPLICATION_ENVELOPE_CORRUPT",
        @backingInt(zova_status.PREPARED_ID_IN_USE) => "ZOVA_PREPARED_ID_IN_USE",
        @backingInt(zova_status.PREPARED_MEMBER_CHANGED) => "ZOVA_PREPARED_MEMBER_CHANGED",
        @backingInt(zova_status.PREPARE_REPLICATED) => "ZOVA_PREPARE_REPLICATED",
        @backingInt(zova_status.TRACKING_BACKPRESSURE) => "ZOVA_TRACKING_BACKPRESSURE",
        @backingInt(zova_status.TRACKING_EXPIRED) => "ZOVA_TRACKING_EXPIRED",
        @backingInt(zova_status.TRACKING_INCARNATION_CHANGED) => "ZOVA_TRACKING_INCARNATION_CHANGED",
        @backingInt(zova_status.TRACKING_NOT_TRACKED) => "ZOVA_TRACKING_NOT_TRACKED",
        @backingInt(zova_status.TRACKING_ALREADY_TRACKED) => "ZOVA_TRACKING_ALREADY_TRACKED",
        @backingInt(zova_status.TRACKING_CONSUMER_NOT_FOUND) => "ZOVA_TRACKING_CONSUMER_NOT_FOUND",
        @backingInt(zova_status.TRACKING_ORPHANED) => "ZOVA_TRACKING_ORPHANED",
        @backingInt(zova_status.INDEX_CHANGED) => "ZOVA_INDEX_CHANGED",
        @backingInt(zova_status.INDEX_BUILD_EXPIRED) => "ZOVA_INDEX_BUILD_EXPIRED",
        @backingInt(zova_status.INDEX_EXISTS) => "ZOVA_INDEX_EXISTS",
        else => "ZOVA_UNKNOWN_STATUS",
    };
}
