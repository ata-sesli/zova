//! Shared public error set for the Zova-owned database layer.

const sqlite = @import("sqlite.zig");

/// Error set for `.zova` identity, object, and vector behavior.
///
/// SQLite operation failures keep using the wrapped SQLite errors.
pub const Error = sqlite.Error || error{
    NotZovaPath,
    NotZovaDatabase,
    UnsupportedZovaVersion,
    /// The database reports a storage format this release no longer opens but
    /// can still migrate explicitly. Reserved for format probing and
    /// classification; emitted by the open path once precise open errors land.
    MigrationRequired,
    /// The database reports a storage format newer than this release.
    UnsupportedFutureFormat,
    /// No adjacent migration step is registered for the database's storage
    /// format: current formats cannot migrate again, pre-migratable formats
    /// have no registered path, and future formats are never migratable.
    NoMigrationPath,
    /// The database reports a pre-migration storage format with no direct
    /// migration path into this release.
    UnsupportedLegacyFormat,
    DestinationExists,
    ZovaNameConflict,
    ObjectNotFound,
    ObjectAlreadyExists,
    ObjectChunkNotFound,
    ObjectChunkHashMismatch,
    ObjectCorrupt,
    ObjectManifestInvalid,
    ObjectRangeInvalid,
    ObjectTooLarge,
    ObjectTransactionActive,
    ObjectWriterClosed,
    BoundStoreExists,
    BoundStoreNotFound,
    BoundStoreInvalid,
    /// Every bound-store slot (1-30) is taken.
    BoundStoreLimit,
    VectorCollectionExists,
    VectorCollectionNotFound,
    VectorNotFound,
    VectorDimensionMismatch,
    VectorCorrupt,
    VectorInvalid,
    GraphExists,
    GraphNotFound,
    GraphNodeNotFound,
    GraphEdgeNotFound,
    GraphInvalid,
    ExtensionNotFound,
    ExtensionExists,
    ExtensionInvalid,
    ExtensionIncompatible,
    ExtensionUnavailable,
    ExtensionUntrusted,
    ExtensionLoadFailed,
    KvTooLarge,
    KvCorrupt,
    /// A CWAL member file belongs to another set, has more than one hard
    /// link, or is still held by a reader of the set it was unbound from.
    /// Close the other set's handles, or remove the extra link.
    MemberOwned,
    /// A CWAL member the call needs is fenced: a cross-file commit failed or
    /// died after part of it had published, and recovery could not clear the
    /// fence for this call. Roll back and retry the transaction; the next
    /// transaction that needs the member recovers it while other handles stay
    /// open. If this persists, close every handle of the set, then reopen.
    CommitSetBroken,
    /// CWAL recovery found a state it cannot resolve alone, for example
    /// because a connection outside the protocol checkpointed an interrupted
    /// commit. Retrying does not help. After a failed read-only open, open
    /// the set read-write once. If a prepare file in `<main>-prep/` is
    /// damaged or missing, restore it. Otherwise run `zova salvage`, which
    /// drops prepared transactions.
    CommitSetNeedsRepair,
    /// The database is on a network filesystem, where CWAL cannot run. Use a
    /// local filesystem.
    UnsupportedFilesystem,
    /// A multi-writer CWAL transaction was aborted because it conflicted with
    /// another writer. Roll back and retry the whole transaction; Zova never
    /// replays it.
    Conflict,
    /// Replication (#363): an envelope's bytes are invalid, or it does not
    /// continue the standby's received cut.
    ReplicationFormatCorrupt,
    /// The standby's sidecar is missing or invalid. Create the standby again
    /// from a bootstrap.
    ReplicationNeedsBootstrap,
    /// The envelope or request names another replication history.
    ReplicationHistoryMismatch,
    /// The standby received envelope `k` while it expected `received + 1`.
    ReplicationEnvelopeOutOfOrder,
    /// A read-write open of a replication standby. Open it read-only, or
    /// promote it first.
    ReplicationStandby,
    /// Replication (#361): the set's policy is `backpressure` and the
    /// replication copy lags by its copy-lag limit, so new write
    /// transactions fail until it catches up. Not a full disk: retry after
    /// the copy advances (a RESTART or TRUNCATE checkpoint copies).
    ReplicationBackpressure,
    /// Replication (#360): the history was invalidated (the status names
    /// the reason and the last valid k). Standbys must bootstrap again; the
    /// source can mint a new history.
    ReplicationHistoryInvalidated,
    /// Replication (#360): the envelope is no longer retained. The standby
    /// must bootstrap again.
    ReplicationHistoryUnavailable,
    /// Replication (#360): a change to a member that bypassed the history
    /// was detected (F10). Writes continue; cuts and envelope reads fail
    /// until a new history is minted.
    ReplicationHistoryDiscontinuity,
    /// Replication (#360): the envelope is not cut yet. Retry later.
    ReplicationEnvelopeNotReady,
    /// Prepared transactions (#410): the id is already in use on this set,
    /// held by an outstanding prepared transaction or recorded as resolved.
    /// Ids are never reused. The transaction was rolled back; nothing was
    /// prepared.
    PreparedIdInUse,
    /// Prepared transactions (#410): a commit resolution found a store the
    /// prepared transaction writes changed since the prepare: another store
    /// at its slot, another incarnation of it, or another base. An invariant
    /// violation to investigate, not a retryable conflict. Nothing was
    /// applied and the transaction stays prepared and held.
    PreparedMemberChanged,
    /// Change tracking (#413): the consumer expired (`trackingConsumerExpiry`
    /// gives the reason). Register it again; it resumes at the head.
    TrackingExpired,
    /// Change tracking (#413): the table's history was reset, or a cursor
    /// belongs to an earlier tracking of the table, history incarnation or
    /// registration of the consumer. Register again, or read without the
    /// cursor.
    TrackingIncarnationChanged,
    /// Change tracking (#413): the table is not tracked.
    TrackingNotTracked,
    /// Change tracking (#413): the table is already tracked.
    TrackingAlreadyTracked,
    /// Change tracking (#413): no consumer of that name is registered.
    TrackingConsumerNotFound,
    /// Change tracking (#413): the tracked table was dropped; only
    /// `untrackTable` (by its old name) removes its history.
    TrackingOrphaned,
    /// Online index builds (#419): the index under the build was dropped,
    /// replaced or renamed, or another execution of the same build took
    /// over. The build stops; `indexBuildStatus` says what is left.
    IndexChanged,
    /// Online index builds (#419): the execution spent its snapshot budget.
    /// The build is left resumable: resume or cancel it.
    IndexBuildExpired,
    /// Online index builds (#419): an index or table of the name exists.
    IndexExists,
    OutOfMemory,
};
