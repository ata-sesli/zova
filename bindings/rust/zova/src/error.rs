use std::ffi::{CStr, NulError};
use std::fmt;

pub type Result<T> = std::result::Result<T, Error>;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum Status {
    InvalidArgument,
    OutOfMemory,
    Busy,
    Locked,
    Constraint,
    CantOpen,
    ReadOnly,
    Corrupt,
    Misuse,
    SqliteError,
    /// A progress callback cancelled the operation.
    Interrupted,
    /// A WAL transaction that has read tried to write after another handle
    /// committed. The transaction stays open but cannot write, and waiting
    /// does not help: roll it back and run it again.
    BusySnapshot,
    NotZovaPath,
    NotZovaDatabase,
    UnsupportedZovaVersion,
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
    ObjectReaderClosed,
    BoundStoreExists,
    BoundStoreNotFound,
    BoundStoreInvalid,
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
    MigrationRequired,
    UnsupportedFutureFormat,
    UnsupportedLegacyFormat,
    NoMigrationPath,
    /// A CWAL member the call needs is fenced: a cross-file commit failed or
    /// died after part of it had published, and recovery could not clear the
    /// fence for this call. Roll back and retry the transaction; the next
    /// transaction that needs the member recovers it while other handles stay
    /// open. If this persists, close every handle of the set, then reopen.
    CommitSetBroken,
    /// CWAL found a state it cannot resolve alone. Retrying the same call
    /// does not help; the case decides what does:
    /// - A read-only open failed: open the set read-write once, with no
    ///   other handle open. That finishes an interrupted promotion, and
    ///   finishes or rolls back an interrupted enable or disable of CWAL or
    ///   replication. If the message says that the promotion of a standby was
    ///   interrupted and to promote it again, call `Standby::open` and
    ///   `Standby::promote` instead.
    /// - The message names prepared transactions made on another
    ///   installation (this set is a copy, a restore or a move across file
    ///   systems): resolve them on the original installation.
    /// - The message names a prepare file in `<main>-prep/` that is damaged
    ///   or missing: restore it. Its transaction is still prepared.
    /// - Otherwise do what the message says, or run `zova salvage`. Salvage
    ///   drops prepared transactions: do not use it for the two cases before
    ///   this one.
    CommitSetNeedsRepair,
    /// A CWAL member file belongs to another set, has more than one hard
    /// link, or is still held by a reader of the set it was unbound from:
    /// close the other set's handles, or remove the extra link.
    MemberOwned,
    /// The database is on a network filesystem: use a local filesystem.
    UnsupportedFilesystem,
    /// A multi-writer CWAL transaction was aborted because it conflicted with
    /// another writer. Roll back and retry the whole transaction; Zova never
    /// replays it.
    Conflict,
    /// Under the backpressure policy, a write transaction while the replication
    /// copy lag is at its limit. Retry after the producer catches up.
    ReplicationBackpressure,
    /// The replication history was invalidated. Standbys must be created again
    /// from a bootstrap.
    ReplicationHistoryInvalidated,
    /// The envelope asked for is no longer retained. The standby must be
    /// created again from a bootstrap.
    ReplicationHistoryUnavailable,
    /// A member of a replication-enabled set was changed outside Zova. The
    /// history must be minted again.
    ReplicationHistoryDiscontinuity,
    /// The envelope or request names another replication history.
    ReplicationHistoryMismatch,
    /// The envelope asked for is not cut yet. Retry later.
    ReplicationEnvelopeNotReady,
    /// The standby expected the envelope after its received position.
    ReplicationEnvelopeOutOfOrder,
    /// The standby's sidecar or the bootstrap is missing or invalid. Delete the
    /// standby and create it again from a bootstrap.
    ReplicationNeedsBootstrap,
    /// A read-write open of a replication standby. Open it read-only, or
    /// promote it first.
    ReplicationStandby,
    /// The envelope or bootstrap bytes are invalid, or the envelope does not
    /// continue the standby's received position. The standby is unchanged.
    ReplicationEnvelopeCorrupt,
    /// The prepared-transaction id is held or recorded on this set. Ids are
    /// never reused. Nothing was prepared.
    PreparedIdInUse,
    /// A commit resolution, or an enable of replication, found a store the
    /// prepared transaction writes changed since its prepare. An invariant
    /// violation, not a retryable conflict: nothing was applied or enabled
    /// and the transaction stays prepared. An abort fails with it only if the
    /// store that records the abort changed.
    PreparedMemberChanged,
    /// A write to a tracked table while its change history is over a hard
    /// limit. The statement changed nothing; retry after an acknowledgement or
    /// maintenance makes progress.
    TrackingBackpressure,
    /// The tracking consumer expired; register it again.
    TrackingExpired,
    /// The table's tracking history was reset, retracked, or the consumer was
    /// registered again since the cursor was issued.
    TrackingIncarnationChanged,
    /// The table is not tracked.
    TrackingNotTracked,
    /// The table is already tracked.
    TrackingAlreadyTracked,
    /// No tracking consumer of that name is registered for the table.
    TrackingConsumerNotFound,
    /// The tracked table was dropped; untrack it by the name it was tracked
    /// under.
    TrackingOrphaned,
    /// The index under an online build was dropped, replaced or renamed, or
    /// another execution of the build took over. The build stops; its status
    /// says what is left.
    IndexChanged,
    /// The online build's execution spent its snapshot budget
    /// (`max_snapshots`). The build is left resumable: resume or cancel it.
    IndexBuildExpired,
    /// An index or table of the requested name exists.
    IndexExists,
    /// A key-value key, value or batch is over its size limit.
    KvTooLarge,
    /// Stored key-value data is corrupt.
    KvCorrupt,
    Unknown(i32),
}

impl Status {
    pub fn from_raw(code: i32) -> Self {
        match code {
            zova_sys::ZOVA_INVALID_ARGUMENT => Self::InvalidArgument,
            zova_sys::ZOVA_OUT_OF_MEMORY => Self::OutOfMemory,
            zova_sys::ZOVA_BUSY => Self::Busy,
            zova_sys::ZOVA_LOCKED => Self::Locked,
            zova_sys::ZOVA_CONSTRAINT => Self::Constraint,
            zova_sys::ZOVA_CANT_OPEN => Self::CantOpen,
            zova_sys::ZOVA_READ_ONLY => Self::ReadOnly,
            zova_sys::ZOVA_CORRUPT => Self::Corrupt,
            zova_sys::ZOVA_MISUSE => Self::Misuse,
            zova_sys::ZOVA_SQLITE_ERROR => Self::SqliteError,
            zova_sys::ZOVA_INTERRUPTED => Self::Interrupted,
            zova_sys::ZOVA_BUSY_SNAPSHOT => Self::BusySnapshot,
            zova_sys::ZOVA_NOT_ZOVA_PATH => Self::NotZovaPath,
            zova_sys::ZOVA_NOT_ZOVA_DATABASE => Self::NotZovaDatabase,
            zova_sys::ZOVA_UNSUPPORTED_ZOVA_VERSION => Self::UnsupportedZovaVersion,
            zova_sys::ZOVA_DESTINATION_EXISTS => Self::DestinationExists,
            zova_sys::ZOVA_ZOVA_NAME_CONFLICT => Self::ZovaNameConflict,
            zova_sys::ZOVA_OBJECT_NOT_FOUND => Self::ObjectNotFound,
            zova_sys::ZOVA_OBJECT_ALREADY_EXISTS => Self::ObjectAlreadyExists,
            zova_sys::ZOVA_OBJECT_CHUNK_NOT_FOUND => Self::ObjectChunkNotFound,
            zova_sys::ZOVA_OBJECT_CHUNK_HASH_MISMATCH => Self::ObjectChunkHashMismatch,
            zova_sys::ZOVA_OBJECT_CORRUPT => Self::ObjectCorrupt,
            zova_sys::ZOVA_OBJECT_MANIFEST_INVALID => Self::ObjectManifestInvalid,
            zova_sys::ZOVA_OBJECT_RANGE_INVALID => Self::ObjectRangeInvalid,
            zova_sys::ZOVA_OBJECT_TOO_LARGE => Self::ObjectTooLarge,
            zova_sys::ZOVA_OBJECT_TRANSACTION_ACTIVE => Self::ObjectTransactionActive,
            zova_sys::ZOVA_OBJECT_WRITER_CLOSED => Self::ObjectWriterClosed,
            zova_sys::ZOVA_OBJECT_READER_CLOSED => Self::ObjectReaderClosed,
            zova_sys::ZOVA_BOUND_STORE_EXISTS => Self::BoundStoreExists,
            zova_sys::ZOVA_BOUND_STORE_NOT_FOUND => Self::BoundStoreNotFound,
            zova_sys::ZOVA_BOUND_STORE_INVALID => Self::BoundStoreInvalid,
            zova_sys::ZOVA_BOUND_STORE_LIMIT => Self::BoundStoreLimit,
            zova_sys::ZOVA_VECTOR_COLLECTION_EXISTS => Self::VectorCollectionExists,
            zova_sys::ZOVA_VECTOR_COLLECTION_NOT_FOUND => Self::VectorCollectionNotFound,
            zova_sys::ZOVA_VECTOR_NOT_FOUND => Self::VectorNotFound,
            zova_sys::ZOVA_VECTOR_DIMENSION_MISMATCH => Self::VectorDimensionMismatch,
            zova_sys::ZOVA_VECTOR_CORRUPT => Self::VectorCorrupt,
            zova_sys::ZOVA_VECTOR_INVALID => Self::VectorInvalid,
            zova_sys::ZOVA_GRAPH_EXISTS => Self::GraphExists,
            zova_sys::ZOVA_GRAPH_NOT_FOUND => Self::GraphNotFound,
            zova_sys::ZOVA_GRAPH_NODE_NOT_FOUND => Self::GraphNodeNotFound,
            zova_sys::ZOVA_GRAPH_EDGE_NOT_FOUND => Self::GraphEdgeNotFound,
            zova_sys::ZOVA_GRAPH_INVALID => Self::GraphInvalid,
            zova_sys::ZOVA_EXTENSION_NOT_FOUND => Self::ExtensionNotFound,
            zova_sys::ZOVA_EXTENSION_EXISTS => Self::ExtensionExists,
            zova_sys::ZOVA_EXTENSION_INVALID => Self::ExtensionInvalid,
            zova_sys::ZOVA_EXTENSION_INCOMPATIBLE => Self::ExtensionIncompatible,
            zova_sys::ZOVA_EXTENSION_UNAVAILABLE => Self::ExtensionUnavailable,
            zova_sys::ZOVA_MIGRATION_REQUIRED => Self::MigrationRequired,
            zova_sys::ZOVA_UNSUPPORTED_FUTURE_FORMAT => Self::UnsupportedFutureFormat,
            zova_sys::ZOVA_UNSUPPORTED_LEGACY_FORMAT => Self::UnsupportedLegacyFormat,
            zova_sys::ZOVA_NO_MIGRATION_PATH => Self::NoMigrationPath,
            zova_sys::ZOVA_COMMIT_SET_BROKEN => Self::CommitSetBroken,
            zova_sys::ZOVA_COMMIT_SET_NEEDS_REPAIR => Self::CommitSetNeedsRepair,
            zova_sys::ZOVA_MEMBER_OWNED => Self::MemberOwned,
            zova_sys::ZOVA_UNSUPPORTED_FILESYSTEM => Self::UnsupportedFilesystem,
            zova_sys::ZOVA_CONFLICT => Self::Conflict,
            zova_sys::ZOVA_REPLICATION_BACKPRESSURE => Self::ReplicationBackpressure,
            zova_sys::ZOVA_REPLICATION_HISTORY_INVALIDATED => Self::ReplicationHistoryInvalidated,
            zova_sys::ZOVA_REPLICATION_HISTORY_UNAVAILABLE => Self::ReplicationHistoryUnavailable,
            zova_sys::ZOVA_REPLICATION_HISTORY_DISCONTINUITY => {
                Self::ReplicationHistoryDiscontinuity
            }
            zova_sys::ZOVA_REPLICATION_HISTORY_MISMATCH => Self::ReplicationHistoryMismatch,
            zova_sys::ZOVA_REPLICATION_ENVELOPE_NOT_READY => Self::ReplicationEnvelopeNotReady,
            zova_sys::ZOVA_REPLICATION_ENVELOPE_OUT_OF_ORDER => Self::ReplicationEnvelopeOutOfOrder,
            zova_sys::ZOVA_REPLICATION_NEEDS_BOOTSTRAP => Self::ReplicationNeedsBootstrap,
            zova_sys::ZOVA_REPLICATION_STANDBY => Self::ReplicationStandby,
            zova_sys::ZOVA_REPLICATION_ENVELOPE_CORRUPT => Self::ReplicationEnvelopeCorrupt,
            zova_sys::ZOVA_PREPARED_ID_IN_USE => Self::PreparedIdInUse,
            zova_sys::ZOVA_PREPARED_MEMBER_CHANGED => Self::PreparedMemberChanged,
            zova_sys::ZOVA_TRACKING_BACKPRESSURE => Self::TrackingBackpressure,
            zova_sys::ZOVA_TRACKING_EXPIRED => Self::TrackingExpired,
            zova_sys::ZOVA_TRACKING_INCARNATION_CHANGED => Self::TrackingIncarnationChanged,
            zova_sys::ZOVA_TRACKING_NOT_TRACKED => Self::TrackingNotTracked,
            zova_sys::ZOVA_TRACKING_ALREADY_TRACKED => Self::TrackingAlreadyTracked,
            zova_sys::ZOVA_TRACKING_CONSUMER_NOT_FOUND => Self::TrackingConsumerNotFound,
            zova_sys::ZOVA_TRACKING_ORPHANED => Self::TrackingOrphaned,
            zova_sys::ZOVA_INDEX_CHANGED => Self::IndexChanged,
            zova_sys::ZOVA_INDEX_BUILD_EXPIRED => Self::IndexBuildExpired,
            zova_sys::ZOVA_INDEX_EXISTS => Self::IndexExists,
            zova_sys::ZOVA_KV_TOO_LARGE => Self::KvTooLarge,
            zova_sys::ZOVA_KV_CORRUPT => Self::KvCorrupt,
            other => Self::Unknown(other),
        }
    }

    pub fn raw(self) -> i32 {
        match self {
            Self::InvalidArgument => zova_sys::ZOVA_INVALID_ARGUMENT,
            Self::OutOfMemory => zova_sys::ZOVA_OUT_OF_MEMORY,
            Self::Busy => zova_sys::ZOVA_BUSY,
            Self::Locked => zova_sys::ZOVA_LOCKED,
            Self::Constraint => zova_sys::ZOVA_CONSTRAINT,
            Self::CantOpen => zova_sys::ZOVA_CANT_OPEN,
            Self::ReadOnly => zova_sys::ZOVA_READ_ONLY,
            Self::Corrupt => zova_sys::ZOVA_CORRUPT,
            Self::Misuse => zova_sys::ZOVA_MISUSE,
            Self::SqliteError => zova_sys::ZOVA_SQLITE_ERROR,
            Self::Interrupted => zova_sys::ZOVA_INTERRUPTED,
            Self::BusySnapshot => zova_sys::ZOVA_BUSY_SNAPSHOT,
            Self::NotZovaPath => zova_sys::ZOVA_NOT_ZOVA_PATH,
            Self::NotZovaDatabase => zova_sys::ZOVA_NOT_ZOVA_DATABASE,
            Self::UnsupportedZovaVersion => zova_sys::ZOVA_UNSUPPORTED_ZOVA_VERSION,
            Self::DestinationExists => zova_sys::ZOVA_DESTINATION_EXISTS,
            Self::ZovaNameConflict => zova_sys::ZOVA_ZOVA_NAME_CONFLICT,
            Self::ObjectNotFound => zova_sys::ZOVA_OBJECT_NOT_FOUND,
            Self::ObjectAlreadyExists => zova_sys::ZOVA_OBJECT_ALREADY_EXISTS,
            Self::ObjectChunkNotFound => zova_sys::ZOVA_OBJECT_CHUNK_NOT_FOUND,
            Self::ObjectChunkHashMismatch => zova_sys::ZOVA_OBJECT_CHUNK_HASH_MISMATCH,
            Self::ObjectCorrupt => zova_sys::ZOVA_OBJECT_CORRUPT,
            Self::ObjectManifestInvalid => zova_sys::ZOVA_OBJECT_MANIFEST_INVALID,
            Self::ObjectRangeInvalid => zova_sys::ZOVA_OBJECT_RANGE_INVALID,
            Self::ObjectTooLarge => zova_sys::ZOVA_OBJECT_TOO_LARGE,
            Self::ObjectTransactionActive => zova_sys::ZOVA_OBJECT_TRANSACTION_ACTIVE,
            Self::ObjectWriterClosed => zova_sys::ZOVA_OBJECT_WRITER_CLOSED,
            Self::ObjectReaderClosed => zova_sys::ZOVA_OBJECT_READER_CLOSED,
            Self::BoundStoreExists => zova_sys::ZOVA_BOUND_STORE_EXISTS,
            Self::BoundStoreNotFound => zova_sys::ZOVA_BOUND_STORE_NOT_FOUND,
            Self::BoundStoreInvalid => zova_sys::ZOVA_BOUND_STORE_INVALID,
            Self::BoundStoreLimit => zova_sys::ZOVA_BOUND_STORE_LIMIT,
            Self::VectorCollectionExists => zova_sys::ZOVA_VECTOR_COLLECTION_EXISTS,
            Self::VectorCollectionNotFound => zova_sys::ZOVA_VECTOR_COLLECTION_NOT_FOUND,
            Self::VectorNotFound => zova_sys::ZOVA_VECTOR_NOT_FOUND,
            Self::VectorDimensionMismatch => zova_sys::ZOVA_VECTOR_DIMENSION_MISMATCH,
            Self::VectorCorrupt => zova_sys::ZOVA_VECTOR_CORRUPT,
            Self::VectorInvalid => zova_sys::ZOVA_VECTOR_INVALID,
            Self::GraphExists => zova_sys::ZOVA_GRAPH_EXISTS,
            Self::GraphNotFound => zova_sys::ZOVA_GRAPH_NOT_FOUND,
            Self::GraphNodeNotFound => zova_sys::ZOVA_GRAPH_NODE_NOT_FOUND,
            Self::GraphEdgeNotFound => zova_sys::ZOVA_GRAPH_EDGE_NOT_FOUND,
            Self::GraphInvalid => zova_sys::ZOVA_GRAPH_INVALID,
            Self::ExtensionNotFound => zova_sys::ZOVA_EXTENSION_NOT_FOUND,
            Self::ExtensionExists => zova_sys::ZOVA_EXTENSION_EXISTS,
            Self::ExtensionInvalid => zova_sys::ZOVA_EXTENSION_INVALID,
            Self::ExtensionIncompatible => zova_sys::ZOVA_EXTENSION_INCOMPATIBLE,
            Self::ExtensionUnavailable => zova_sys::ZOVA_EXTENSION_UNAVAILABLE,
            Self::MigrationRequired => zova_sys::ZOVA_MIGRATION_REQUIRED,
            Self::UnsupportedFutureFormat => zova_sys::ZOVA_UNSUPPORTED_FUTURE_FORMAT,
            Self::UnsupportedLegacyFormat => zova_sys::ZOVA_UNSUPPORTED_LEGACY_FORMAT,
            Self::NoMigrationPath => zova_sys::ZOVA_NO_MIGRATION_PATH,
            Self::CommitSetBroken => zova_sys::ZOVA_COMMIT_SET_BROKEN,
            Self::CommitSetNeedsRepair => zova_sys::ZOVA_COMMIT_SET_NEEDS_REPAIR,
            Self::MemberOwned => zova_sys::ZOVA_MEMBER_OWNED,
            Self::UnsupportedFilesystem => zova_sys::ZOVA_UNSUPPORTED_FILESYSTEM,
            Self::Conflict => zova_sys::ZOVA_CONFLICT,
            Self::ReplicationBackpressure => zova_sys::ZOVA_REPLICATION_BACKPRESSURE,
            Self::ReplicationHistoryInvalidated => zova_sys::ZOVA_REPLICATION_HISTORY_INVALIDATED,
            Self::ReplicationHistoryUnavailable => zova_sys::ZOVA_REPLICATION_HISTORY_UNAVAILABLE,
            Self::ReplicationHistoryDiscontinuity => {
                zova_sys::ZOVA_REPLICATION_HISTORY_DISCONTINUITY
            }
            Self::ReplicationHistoryMismatch => zova_sys::ZOVA_REPLICATION_HISTORY_MISMATCH,
            Self::ReplicationEnvelopeNotReady => zova_sys::ZOVA_REPLICATION_ENVELOPE_NOT_READY,
            Self::ReplicationEnvelopeOutOfOrder => zova_sys::ZOVA_REPLICATION_ENVELOPE_OUT_OF_ORDER,
            Self::ReplicationNeedsBootstrap => zova_sys::ZOVA_REPLICATION_NEEDS_BOOTSTRAP,
            Self::ReplicationStandby => zova_sys::ZOVA_REPLICATION_STANDBY,
            Self::ReplicationEnvelopeCorrupt => zova_sys::ZOVA_REPLICATION_ENVELOPE_CORRUPT,
            Self::PreparedIdInUse => zova_sys::ZOVA_PREPARED_ID_IN_USE,
            Self::PreparedMemberChanged => zova_sys::ZOVA_PREPARED_MEMBER_CHANGED,
            Self::TrackingBackpressure => zova_sys::ZOVA_TRACKING_BACKPRESSURE,
            Self::TrackingExpired => zova_sys::ZOVA_TRACKING_EXPIRED,
            Self::TrackingIncarnationChanged => zova_sys::ZOVA_TRACKING_INCARNATION_CHANGED,
            Self::TrackingNotTracked => zova_sys::ZOVA_TRACKING_NOT_TRACKED,
            Self::TrackingAlreadyTracked => zova_sys::ZOVA_TRACKING_ALREADY_TRACKED,
            Self::TrackingConsumerNotFound => zova_sys::ZOVA_TRACKING_CONSUMER_NOT_FOUND,
            Self::TrackingOrphaned => zova_sys::ZOVA_TRACKING_ORPHANED,
            Self::IndexChanged => zova_sys::ZOVA_INDEX_CHANGED,
            Self::IndexBuildExpired => zova_sys::ZOVA_INDEX_BUILD_EXPIRED,
            Self::IndexExists => zova_sys::ZOVA_INDEX_EXISTS,
            Self::KvTooLarge => zova_sys::ZOVA_KV_TOO_LARGE,
            Self::KvCorrupt => zova_sys::ZOVA_KV_CORRUPT,
            Self::Unknown(code) => code,
        }
    }

    pub fn name(self) -> String {
        unsafe {
            let ptr = zova_sys::zova_status_name(self.raw());
            if ptr.is_null() {
                return format!("ZOVA_UNKNOWN_STATUS_{}", self.raw());
            }
            CStr::from_ptr(ptr).to_string_lossy().into_owned()
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum Error {
    Zova {
        status: Status,
        status_name: String,
        message: Option<String>,
    },
    InteriorNul {
        context: &'static str,
    },
    NonUtf8Path,
    InvalidUtf8Text,
    /// The native call completed, but its result holds a code this binding
    /// does not know, from a newer native library: `code` is the number and
    /// `what` names its kind. It is not a failure of the operation: what the
    /// call changed stays changed. [`Error::status`] is `None`.
    UnknownCode {
        what: &'static str,
        code: i64,
    },
}

impl Error {
    pub(crate) fn unknown_code(what: &'static str, code: impl Into<i64>) -> Self {
        Self::UnknownCode {
            what,
            code: code.into(),
        }
    }

    pub(crate) fn from_status(code: i32, message: Option<String>) -> Self {
        let status = Status::from_raw(code);
        Self::Zova {
            status,
            status_name: status.name(),
            message,
        }
    }

    pub fn status(&self) -> Option<Status> {
        match self {
            Self::Zova { status, .. } => Some(*status),
            _ => None,
        }
    }
}

impl From<NulError> for Error {
    fn from(_: NulError) -> Self {
        Self::InteriorNul { context: "string" }
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Zova {
                status_name,
                message,
                ..
            } => match message {
                Some(message) if !message.is_empty() => write!(f, "{status_name}: {message}"),
                _ => write!(f, "{status_name}"),
            },
            Self::InteriorNul { context } => write!(f, "{context} contains an interior NUL byte"),
            Self::NonUtf8Path => write!(f, "path is not valid UTF-8"),
            Self::InvalidUtf8Text => write!(f, "SQL text column is not valid UTF-8"),
            Self::UnknownCode { what, code } => write!(
                f,
                "unknown {what} code {code} from the native library; the native call completed"
            ),
        }
    }
}

impl std::error::Error for Error {}

#[cfg(test)]
mod tests {
    use super::{Error, Status};

    #[test]
    fn an_unknown_status_stays_an_error_with_its_number() {
        for code in [-91, 999] {
            let error = Error::from_status(code, None);
            assert_eq!(error.status(), Some(Status::Unknown(code)));
            assert_eq!(error.status().unwrap().raw(), code);
            assert!(!crate::is_definitely_not_prepared(&error));
        }
    }

    #[test]
    fn an_unknown_code_is_no_operation_failure() {
        let error = Error::unknown_code("prepared outcome", 77u32);
        assert_eq!(error.status(), None);
        assert!(!crate::is_definitely_not_prepared(&error));
        assert_eq!(
            error.to_string(),
            "unknown prepared outcome code 77 from the native library; the native call completed"
        );
    }

    /// 112 is reserved: an older library may still return it, and it must not
    /// read as a status or as a no vote.
    #[test]
    fn the_reserved_status_112_is_unknown_and_no_vote() {
        assert_eq!(Status::from_raw(112), Status::Unknown(112));
        assert_eq!(Status::Unknown(112).name(), "ZOVA_UNKNOWN_STATUS");
        let error = Error::from_status(112, None);
        assert_eq!(error.status(), Some(Status::Unknown(112)));
        assert!(!crate::is_definitely_not_prepared(&error));
    }

    /// Every status the ABI names has a variant, and both mappings agree.
    #[test]
    fn every_abi_status_has_a_variant() {
        let mut named = 0;
        for code in 1..1000 {
            // The ABI names a code it does not define `ZOVA_UNKNOWN_STATUS`.
            if Status::Unknown(code).name() == "ZOVA_UNKNOWN_STATUS" {
                continue;
            }
            named += 1;
            let status = Status::from_raw(code);
            assert_ne!(status, Status::Unknown(code), "{}", status.name());
            assert_eq!(status.raw(), code);
        }
        assert!(named > 80, "{named}");
    }
}
