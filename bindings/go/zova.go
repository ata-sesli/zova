// Package zova provides Go bindings for Zova's C ABI.
//
// This Go binding wraps every function in Zova's C ABI: database lifecycle,
// prepared SQL statements, transactions, SQLite-to-Zova conversion, explicit
// vacuum, backup/compact/restore, objects, vectors, graphs including
// opaque-key and fresh-build APIs, KV, notifications, extensions, linked
// plugins, and application SQL functions.
package zova

/*
#cgo LDFLAGS: -lzova_c
#cgo linux LDFLAGS: -lpthread -ldl -lm
#cgo windows LDFLAGS: -lntdll
#include <stdlib.h>
#include "zova.h"
*/
import "C"

import "fmt"

// Status is a Zova C ABI status code.
type Status int

const (
	StatusOK                              Status = C.ZOVA_OK
	StatusInvalidArgument                 Status = C.ZOVA_INVALID_ARGUMENT
	StatusOutOfMemory                     Status = C.ZOVA_OUT_OF_MEMORY
	StatusBusy                            Status = C.ZOVA_BUSY
	StatusLocked                          Status = C.ZOVA_LOCKED
	StatusConstraint                      Status = C.ZOVA_CONSTRAINT
	StatusCantOpen                        Status = C.ZOVA_CANT_OPEN
	StatusReadOnly                        Status = C.ZOVA_READ_ONLY
	StatusCorrupt                         Status = C.ZOVA_CORRUPT
	StatusMisuse                          Status = C.ZOVA_MISUSE
	StatusSQLiteError                     Status = C.ZOVA_SQLITE_ERROR
	StatusInterrupted                     Status = C.ZOVA_INTERRUPTED
	StatusBusySnapshot                    Status = C.ZOVA_BUSY_SNAPSHOT
	StatusNotZovaPath                     Status = C.ZOVA_NOT_ZOVA_PATH
	StatusNotZovaDatabase                 Status = C.ZOVA_NOT_ZOVA_DATABASE
	StatusUnsupportedZovaVersion          Status = C.ZOVA_UNSUPPORTED_ZOVA_VERSION
	StatusDestinationExists               Status = C.ZOVA_DESTINATION_EXISTS
	StatusZovaNameConflict                Status = C.ZOVA_ZOVA_NAME_CONFLICT
	StatusObjectNotFound                  Status = C.ZOVA_OBJECT_NOT_FOUND
	StatusObjectAlreadyExists             Status = C.ZOVA_OBJECT_ALREADY_EXISTS
	StatusObjectChunkNotFound             Status = C.ZOVA_OBJECT_CHUNK_NOT_FOUND
	StatusObjectChunkHashMismatch         Status = C.ZOVA_OBJECT_CHUNK_HASH_MISMATCH
	StatusObjectCorrupt                   Status = C.ZOVA_OBJECT_CORRUPT
	StatusObjectManifestInvalid           Status = C.ZOVA_OBJECT_MANIFEST_INVALID
	StatusObjectRangeInvalid              Status = C.ZOVA_OBJECT_RANGE_INVALID
	StatusObjectTooLarge                  Status = C.ZOVA_OBJECT_TOO_LARGE
	StatusObjectTransactionActive         Status = C.ZOVA_OBJECT_TRANSACTION_ACTIVE
	StatusObjectWriterClosed              Status = C.ZOVA_OBJECT_WRITER_CLOSED
	StatusObjectReaderClosed              Status = C.ZOVA_OBJECT_READER_CLOSED
	StatusBoundStoreExists                Status = C.ZOVA_BOUND_STORE_EXISTS
	StatusBoundStoreNotFound              Status = C.ZOVA_BOUND_STORE_NOT_FOUND
	StatusBoundStoreInvalid               Status = C.ZOVA_BOUND_STORE_INVALID
	StatusBoundStoreLimit                 Status = C.ZOVA_BOUND_STORE_LIMIT
	StatusVectorCollectionExists          Status = C.ZOVA_VECTOR_COLLECTION_EXISTS
	StatusVectorCollectionNotFound        Status = C.ZOVA_VECTOR_COLLECTION_NOT_FOUND
	StatusVectorNotFound                  Status = C.ZOVA_VECTOR_NOT_FOUND
	StatusVectorDimensionMismatch         Status = C.ZOVA_VECTOR_DIMENSION_MISMATCH
	StatusVectorCorrupt                   Status = C.ZOVA_VECTOR_CORRUPT
	StatusVectorInvalid                   Status = C.ZOVA_VECTOR_INVALID
	StatusGraphExists                     Status = C.ZOVA_GRAPH_EXISTS
	StatusGraphNotFound                   Status = C.ZOVA_GRAPH_NOT_FOUND
	StatusGraphNodeNotFound               Status = C.ZOVA_GRAPH_NODE_NOT_FOUND
	StatusGraphEdgeNotFound               Status = C.ZOVA_GRAPH_EDGE_NOT_FOUND
	StatusGraphInvalid                    Status = C.ZOVA_GRAPH_INVALID
	StatusExtensionNotFound               Status = C.ZOVA_EXTENSION_NOT_FOUND
	StatusExtensionExists                 Status = C.ZOVA_EXTENSION_EXISTS
	StatusExtensionInvalid                Status = C.ZOVA_EXTENSION_INVALID
	StatusExtensionIncompatible           Status = C.ZOVA_EXTENSION_INCOMPATIBLE
	StatusExtensionUnavailable            Status = C.ZOVA_EXTENSION_UNAVAILABLE
	StatusKVTooLarge                      Status = C.ZOVA_KV_TOO_LARGE
	StatusKVCorrupt                       Status = C.ZOVA_KV_CORRUPT
	StatusMigrationRequired               Status = C.ZOVA_MIGRATION_REQUIRED
	StatusUnsupportedFutureFormat         Status = C.ZOVA_UNSUPPORTED_FUTURE_FORMAT
	StatusUnsupportedLegacyFormat         Status = C.ZOVA_UNSUPPORTED_LEGACY_FORMAT
	StatusNoMigrationPath                 Status = C.ZOVA_NO_MIGRATION_PATH
	StatusCommitSetBroken                 Status = C.ZOVA_COMMIT_SET_BROKEN
	StatusCommitSetNeedsRepair            Status = C.ZOVA_COMMIT_SET_NEEDS_REPAIR
	StatusMemberOwned                     Status = C.ZOVA_MEMBER_OWNED
	StatusUnsupportedFilesystem           Status = C.ZOVA_UNSUPPORTED_FILESYSTEM
	StatusConflict                        Status = C.ZOVA_CONFLICT
	StatusReplicationBackpressure         Status = C.ZOVA_REPLICATION_BACKPRESSURE
	StatusReplicationHistoryInvalidated   Status = C.ZOVA_REPLICATION_HISTORY_INVALIDATED
	StatusReplicationHistoryUnavailable   Status = C.ZOVA_REPLICATION_HISTORY_UNAVAILABLE
	StatusReplicationHistoryDiscontinuity Status = C.ZOVA_REPLICATION_HISTORY_DISCONTINUITY
	StatusReplicationHistoryMismatch      Status = C.ZOVA_REPLICATION_HISTORY_MISMATCH
	StatusReplicationEnvelopeNotReady     Status = C.ZOVA_REPLICATION_ENVELOPE_NOT_READY
	StatusReplicationEnvelopeOutOfOrder   Status = C.ZOVA_REPLICATION_ENVELOPE_OUT_OF_ORDER
	StatusReplicationNeedsBootstrap       Status = C.ZOVA_REPLICATION_NEEDS_BOOTSTRAP
	StatusReplicationStandby              Status = C.ZOVA_REPLICATION_STANDBY
	StatusReplicationEnvelopeCorrupt      Status = C.ZOVA_REPLICATION_ENVELOPE_CORRUPT
	// StatusPreparedIDInUse: the prepared-transaction id is held or
	// recorded on this set. Ids are never reused. Nothing was prepared.
	StatusPreparedIDInUse Status = C.ZOVA_PREPARED_ID_IN_USE
	// StatusPreparedMemberChanged: a commit resolution found a store the
	// prepared transaction writes changed since its prepare. An invariant
	// violation, not a retryable conflict: nothing was applied and the
	// transaction stays prepared.
	StatusPreparedMemberChanged Status = C.ZOVA_PREPARED_MEMBER_CHANGED
	// StatusPrepareReplicated: prepared transactions are not available on a
	// replication-enabled set. Nothing was prepared.
	StatusPrepareReplicated          Status = C.ZOVA_PREPARE_REPLICATED
	StatusTrackingBackpressure       Status = C.ZOVA_TRACKING_BACKPRESSURE
	StatusTrackingExpired            Status = C.ZOVA_TRACKING_EXPIRED
	StatusTrackingIncarnationChanged Status = C.ZOVA_TRACKING_INCARNATION_CHANGED
	StatusTrackingNotTracked         Status = C.ZOVA_TRACKING_NOT_TRACKED
	StatusTrackingAlreadyTracked     Status = C.ZOVA_TRACKING_ALREADY_TRACKED
	StatusTrackingConsumerNotFound   Status = C.ZOVA_TRACKING_CONSUMER_NOT_FOUND
	StatusTrackingOrphaned           Status = C.ZOVA_TRACKING_ORPHANED
	StatusIndexChanged               Status = C.ZOVA_INDEX_CHANGED
	StatusIndexBuildExpired          Status = C.ZOVA_INDEX_BUILD_EXPIRED
	StatusIndexExists                Status = C.ZOVA_INDEX_EXISTS
)

// Step is the result of advancing a prepared statement.
type Step int

const (
	StepRow  Step = C.ZOVA_STEP_ROW
	StepDone Step = C.ZOVA_STEP_DONE
)

// ColumnType is SQLite's runtime column type.
type ColumnType int

// FormatCompatibility is the compatibility class assigned to a Zova storage
// format version.
type FormatCompatibility int

const (
	FormatCurrent           FormatCompatibility = C.ZOVA_FORMAT_CURRENT
	FormatMigratable        FormatCompatibility = C.ZOVA_FORMAT_MIGRATABLE
	FormatUnsupportedLegacy FormatCompatibility = C.ZOVA_FORMAT_UNSUPPORTED_LEGACY
	FormatUnsupportedFuture FormatCompatibility = C.ZOVA_FORMAT_UNSUPPORTED_FUTURE
)

// FormatCompatibilityName returns the stable machine-readable name shared by
// every Zova binding, or "unknown(N)" for a value that is none of the
// constants.
func FormatCompatibilityName(compatibility FormatCompatibility) string {
	switch compatibility {
	case FormatCurrent:
		return "current"
	case FormatMigratable:
		return "migratable"
	case FormatUnsupportedLegacy:
		return "unsupported_legacy"
	case FormatUnsupportedFuture:
		return "unsupported_future"
	default:
		return fmt.Sprintf("unknown(%d)", int(compatibility))
	}
}

const (
	ColumnInteger ColumnType = C.ZOVA_COLUMN_INTEGER
	ColumnFloat   ColumnType = C.ZOVA_COLUMN_FLOAT
	ColumnText    ColumnType = C.ZOVA_COLUMN_TEXT
	ColumnBlob    ColumnType = C.ZOVA_COLUMN_BLOB
	ColumnNull    ColumnType = C.ZOVA_COLUMN_NULL
)

// ABIVersion returns the Zova C ABI version string.
func ABIVersion() string {
	return C.GoString(C.zova_abi_version_string())
}

// ABIVersionNumbers returns the Zova C ABI version components.
func ABIVersionNumbers() (major, minor, patch uint32) {
	return uint32(C.zova_abi_version_major()), uint32(C.zova_abi_version_minor()), uint32(C.zova_abi_version_patch())
}

// StatusName returns the stable C ABI status name.
func StatusName(status Status) string {
	return C.GoString(C.zova_status_name(C.zova_status(status)))
}
