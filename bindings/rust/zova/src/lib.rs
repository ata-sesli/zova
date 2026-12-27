//! Safe Rust bindings for Zova's C ABI.
//!
//! This Rust binding currently covers database lifecycle, records through
//! prepared SQL statements, transactions, explicit vacuum, free-page reclaim,
//! set-wide WAL checkpoints, bound-store management, the
//! experimental cross-file
//! commit protocol,
//! backup/compact/restore, objects, chunks, manifests, range reads, assembly, `ObjectWriter`,
//! vector collections, vector CRUD, exact vector search, and SQL-native vector
//! queries through prepared statements, graphs, graph traversal, opaque-key
//! graph topology, fresh-build sessions, application SQL functions, and
//! statically linked plugins. Use `SharedDatabase` when one serialized handle
//! should be shared across Rust threads.

mod bound_store;
mod database;
mod error;
mod extension;
mod fresh_build;
mod graph;
mod graph_keyed;
mod index_build;
mod kv;
mod notification;
mod object;
mod pool;
mod prepared;
mod progress;
mod replication;
mod shared;
mod sized;
mod sql_function;
mod statement;
mod store_view;
mod tracking;
mod vector;
mod wal;

pub use bound_store::{
    create_store, drop_lost_stores, relocate_stores, BoundStoreInfo, DropLostStoresOptions,
    DroppedStores, LostStore, SplitStoreCounts, StoreEntry, StoreKind, StoreMove, StoreRole,
    DEFAULT_STORE_NAME,
};
pub use database::{
    abi_version, abi_version_string, migrate_database, migrate_database_with_extensions,
    migrate_database_with_plugins, migrate_database_with_plugins_and_progress,
    migrate_database_with_progress, probe_format, restore_backup, restore_backup_to_memory,
    trust_extension_bundle, untrust_extension_bundle, verify_extension_bundle, AbiVersion,
    AutoVacuum, BackupOptions, CompactOptions, CreateOptions, Database, ExtensionOptions,
    FormatCompatibility, FormatInfo, LinkedPlugin, MigrateOptions, OpenOptions, ReclaimOptions,
    ReclaimedMember, RestoreOptions,
};
pub use error::{Error, Result, Status};
pub use extension::ExtensionInfo;
pub use fresh_build::{
    FreshBuild, FreshBuildProfile, FreshBuildResult, FreshValue, OwnedFreshBuild,
};
pub use graph::{
    GraphDegreeOptions, GraphEdge, GraphEdgeInput, GraphInfo, GraphNeighbor,
    GraphNeighborDirection, GraphNeighborsOptions, GraphNode, GraphNodeInput, GraphTargetType,
    GraphWalkItem, GraphWalkOptions, DEFAULT_GRAPH_NAME,
};
pub use graph_keyed::{
    GraphEdgePayloadReplacement, GraphFreshEdgeInput, GraphFreshEdgePayloadInput, GraphFreshKeys,
    GraphFreshNodeInput, GraphKeyedDegreeOptions, GraphKeyedEdge, GraphKeyedNeighbor,
    GraphKeyedNode, GraphScanCursor, GraphScanOptions, GraphScanPage, GraphWalkDirectionOptions,
    GraphWalkProfile,
};
pub use index_build::{
    IndexBuild, IndexBuildOptions, IndexBuildPhase, IndexBuildProgress, IndexBuildState,
    IndexBuildStatus, IndexBuildViolation, IndexViolationAt,
};
pub use kv::{KvEntry, KvScanEntry, KvScanOptions, KvScanPage};
pub use notification::{Notification, Subscription};
pub use object::{
    object_chunk_id, object_id, ObjectChunkId, ObjectCompression, ObjectId, ObjectManifest,
    ObjectManifestChunk, ObjectPutOptions, ObjectReader, ObjectStorageProfile, ObjectWriter,
    OwnedObjectReader, OwnedObjectWriter,
};
pub use object::{ObjectSeekableReader, OwnedObjectSeekableReader};
pub use pool::{Pool, PoolOptions, PoolReader, PoolSubscription, PoolWriter};
pub use prepared::{
    is_definitely_not_prepared, PreparableScope, PreparedDecision, PreparedMember, PreparedOutcome,
    PreparedResolution, PreparedToken, PreparedTransaction, PreparedXid,
};
pub use progress::{Progress, ProgressMember, ProgressPhase};
pub use replication::{
    CommitToken, Invalidation, InvalidationReason, Producer, ProducerOptions, ReplicationOptions,
    ReplicationPolicy, ReplicationPosition, ReplicationStatus, Standby, StandbyPosition,
    StandbyPositions,
};
pub use shared::SharedObjectSeekableReader;
pub use shared::{
    SharedDatabase, SharedDatabaseGuard, SharedFreshBuild, SharedIndexBuild, SharedObjectReader,
    SharedObjectWriter, SharedStatement, SharedSubscription,
};
pub use sql_function::{SqlFunctionFlags, SqlFunctionResult, SqlValue};
pub use statement::{ColumnType, OwnedStatement, Statement, Step};
pub use store_view::{GraphStoreView, ObjectStoreView, StoreView, VectorStoreView};
pub use tracking::{
    TrackingBudgets, TrackingConsumerOptions, TrackingConsumerStatus, TrackingEntry,
    TrackingExpiry, TrackingPage, TrackingReadOptions, TrackingRow, TrackingStatus, TrackingValue,
};
pub use vector::{
    Vector, VectorCollectionInfo, VectorCollectionOptions, VectorElementType, VectorInput,
    VectorMetric, VectorMultiI8Aggregation, VectorMultiI8SearchMode, VectorMultiI8SearchOptions,
    VectorSearchResult, VectorValues, VectorValuesOwned,
};
pub use wal::{CheckpointMode, CheckpointedMember};
