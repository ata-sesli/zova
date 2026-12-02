//! Zova-owned database identity layer.
//!
//! This module is the first layer above the plain SQLite wrapper. A database
//! enters Zova mode by using a `.zova` file path through `zova.Database`.
//! The file is still a SQLite database underneath, but Zova validates private
//! metadata before treating it as a Zova-owned database.
//!
//! Zova 1.x preserves the explicit migration path documented in
//! `docs/storage-compatibility.md`. The current storage format is version `13`:
//! `_zova_meta.format_version = '13'` plus
//! the required private object, vector, graph, key-value, and extension
//! registry schemas.
//! `Database.open` is intentionally non-mutating: it validates the file and
//! rejects migration-required, future, unsupported legacy, incomplete, or
//! invalid private schemas instead of repairing or migrating them.
//!
//! Existing SQLite files can be converted into new `.zova` files with
//! `convertSqliteToZova`. Conversion copies the source with SQLite's backup
//! API, initializes Zova metadata in the destination, and never mutates the
//! source file.
//!
//! Zova object APIs use deterministic SHA-256 object identity and private
//! FastCDC chunking by default. `putObject` stores whole caller bytes as content-addressed
//! chunk BLOB rows, `putObjectChunk` stores verified loose chunks for
//! receive-side transfer workflows, `assembleObjectFromChunks` turns verified
//! chunks into complete objects, `getObject` reconstructs and verifies the full
//! object in memory, `objectManifest` and `getObjectChunk` expose verified
//! read-side chunk primitives, `readObjectRange` serves caller-requested byte
//! ranges without full-object allocation, `ObjectWriter` streams caller bytes
//! through the same FastCDC-v1 chunker without retaining the full object, and
//! delete helpers remove only Zova-owned object or unreferenced chunk rows.
//! User SQL references and transfer state remain application-owned.
//!
//! Zova vector APIs follow pgvector's philosophy: vectors are native searchable
//! numeric values, while labels and application metadata stay in user SQL
//! tables. Current vector search is exact flat scan through Zig/C APIs and
//! read-only SQL integration; approximate indexes and payload filters are
//! intentionally deferred.
//! Migrations, transfer-session state, peer protocols, and repair tooling are
//! intentionally absent from this release.

const std = @import("std");

const extension_impl = @import("extension.zig");

const graph_impl = @import("graph.zig");

const graph_sql = @import("graph_sql.zig");

const kv_impl = @import("kv.zig");

const notify_impl = @import("notify.zig");

const object_impl = @import("object.zig");

const sqlite = @import("sqlite.zig");

const statement_cache = @import("statement_cache.zig");

const graph_walk_scratch = @import("graph_walk_scratch.zig");

const vector_impl = @import("vector.zig");

const vector_sql = @import("vector_sql.zig");

const version = @import("version.zig");

const zova_error = @import("zova_error.zig");

const metadata_table = @import("database/types.zig").metadata_table;

const objects_table = @import("database/types.zig").objects_table;

const chunks_table = @import("database/types.zig").chunks_table;

const object_chunks_table = @import("database/types.zig").object_chunks_table;

const kv_table = @import("database/types.zig").kv_table;

const bound_stores_table = @import("database/types.zig").bound_stores_table;

const magic_value = @import("database/types.zig").magic_value;

const format_version = @import("database/types.zig").format_version;

pub const minimum_migratable_format = @import("database/types.zig").minimum_migratable_format;

/// Compatibility class assigned to a Zova storage format version.
///
/// `migratable` marks formats this release can migrate explicitly into the
/// current format; `unsupported_legacy` marks formats older than the earliest
/// migratable format, and `unsupported_future` marks formats newer than this
/// release.
pub const FormatCompatibility = @import("database/types.zig").FormatCompatibility;

const parseFormatVersion = @import("database/format.zig").parseFormatVersion;

const classifyFormatVersion = @import("database/format.zig").classifyFormatVersion;

/// Non-mutating classification result for one Zova database file.
///
/// `format_version` is the strictly parsed `_zova_meta.format_version` value
/// and `compatibility` is how this release treats that format.
pub const DatabaseFormatInfo = @import("database/types.zig").DatabaseFormatInfo;

/// Probe one database's storage format without mutation.
///
/// The probe opens the file with a raw read-only SQLite connection, reads only
/// the historical identity metadata required for classification, and never
/// attaches bound stores, repairs schemas, or writes. Recognized but
/// incompatible databases probe successfully; malformed or non-Zova inputs are
/// rejected exactly as `Database.open` rejects them.
pub const probeDatabaseFormat = @import("database/migration.zig").probeDatabaseFormat;

/// Experimental: the commit protocol a set opens with, from main's raw
/// header, without SQLite. Sees only checkpointed content, so an enable
/// that stopped before its checkpoint still probes as `.none`.
pub fn probeCommitProtocol(path: [:0]const u8) Error!Database.CommitProtocol {
    return if (try commit_protocol.rawFlagSet(path)) .cwal else .none;
}

/// Read and classify `_zova_meta.format_version` using the same strict parsing
/// as `probeDatabaseFormat`, so open and probe cannot disagree.
const readFormatClassification = @import("database/format.zig").readFormatClassification;

/// One registered storage-format migration.
///
/// Steps are keyed by exact `(from, to)` versions and must be adjacent:
/// `to == from + 1`. There is deliberately no catch-all upgrader and no way to
/// skip versions; migrating across several formats applies one registered step
/// at a time.
const MigrationStep = @import("database/types.zig").MigrationStep;

pub const migration_steps = @import("database/migration.zig").migration_steps;

pub const findMigrationStep = @import("database/migration.zig").findMigrationStep;

const migrateFormat9To10 = @import("database/migration.zig").migrateFormat9To10;

const migrateFormat10To11 = @import("database/migration.zig").migrateFormat10To11;

/// Role-aware validation of one Zova file at an exact expected storage
/// format, structurally equivalent to the existing open-time and attach-time
/// validators while intentionally omitting only requirements introduced by
/// later formats (currently the format-10 private key-value schema that
/// migration itself adds).
///
/// Used by migration preflight so a forged or malformed file — wrong or
/// missing magic, missing metadata, malformed required tables, a store role
/// without its identity or schema, or a main with a malformed bound-store
/// table — can never be transformed. Object and KV validation is selected by
/// the exact source format so every adjacent step validates the schema that
/// actually existed at that version.
const validateMigrationSourceSchema = @import("database/migration.zig").validateMigrationSourceSchema;

/// Apply the single registered adjacent migration step for this database's
/// storage format and return the new version.
///
/// The exact expected source identity, version, role, and schema are validated
/// after `BEGIN IMMEDIATE` so validation and mutation share one stable
/// transaction. Schema work happens first, `_zova_meta.format_version` is
/// updated as the final statement, and every failure path rolls back
/// completely so the version never advances on SQL, allocation, constraint,
/// or validation failure.
pub const runMigrationStep = @import("database/migration.zig").runMigrationStep;

const runMigrationsToCurrentReporting = @import("database/migration.zig").runMigrationsToCurrentReporting;

const validateForeignKeys = @import("database/migration.zig").validateForeignKeys;

const bound_object_store_role = @import("database/types.zig").bound_object_store_role;

const bound_vector_store_role = @import("database/types.zig").bound_vector_store_role;

const bound_graph_store_role = @import("database/types.zig").bound_graph_store_role;

const batch_mutation_savepoint = @import("database/types.zig").batch_mutation_savepoint;

const BatchMutationScope = @import("database/types.zig").BatchMutationScope;

const bound_object_store_name = @import("database/types.zig").bound_object_store_name;

const bound_vector_store_name = @import("database/types.zig").bound_vector_store_name;

const bound_graph_store_name = @import("database/types.zig").bound_graph_store_name;

const bound_object_store_schema_name = @import("database/types.zig").bound_object_store_schema_name;

const bound_vector_store_schema_name = @import("database/types.zig").bound_vector_store_schema_name;

const bound_graph_store_schema_name = @import("database/types.zig").bound_graph_store_schema_name;

const bundled_extensions = @import("database/types.zig").bundled_extensions;

const bound_stores_schema_sql = @import("database/types.zig").bound_stores_schema_sql;

pub const ObjectId = @import("database/types.zig").ObjectId;

pub const ObjectChunkId = @import("database/types.zig").ObjectChunkId;

pub const ObjectChunk = @import("database/types.zig").ObjectChunk;

pub const ObjectManifest = @import("database/types.zig").ObjectManifest;

pub const ObjectChunkData = @import("database/types.zig").ObjectChunkData;

pub const Object = @import("database/types.zig").Object;

/// Physical object chunking profile. Existing methods use `.deduplication`;
/// `.streaming` stores fixed 1 MiB chunks for large sequential workloads.
pub const ObjectStorageProfile = @import("database/types.zig").ObjectStorageProfile;

pub const ObjectPutOptions = @import("database/types.zig").ObjectPutOptions;
pub const ObjectCompression = @import("database/types.zig").ObjectCompression;

pub const ObjectReaderError = @import("database/types.zig").ObjectReaderError;

pub const KvPutEntry = @import("database/types.zig").KvPutEntry;
pub const KvScanOptions = @import("database/types.zig").KvScanOptions;
pub const KvEntry = @import("database/types.zig").KvEntry;
pub const KvScanResult = @import("database/types.zig").KvScanResult;

pub const ObjectReader = struct {
    inner: object_impl.ObjectReader,

    pub fn read(self: *ObjectReader, buffer: []u8) object_impl.ObjectReaderError!usize {
        return self.inner.read(buffer);
    }

    pub fn deinit(self: *ObjectReader) void {
        self.inner.deinit();
    }
};

pub const ObjectSeekableReader = object_impl.ObjectSeekableReader;

pub const ObjectWriter = struct {
    inner: object_impl.ObjectWriter,
    sqlite_db: *sqlite.Database,
    bound: bool,

    pub fn write(self: *ObjectWriter, bytes: []const u8) Error!void {
        return self.inner.write(bytes);
    }

    pub fn finish(self: *ObjectWriter) Error!ObjectId {
        if (!self.bound) return self.inner.finish();

        const owns_transaction = !hasActiveTransaction(self.sqlite_db);
        var committed = false;
        if (owns_transaction) try self.sqlite_db.beginImmediate();
        errdefer if (owns_transaction and !committed) self.sqlite_db.rollback() catch {};

        const id = try self.inner.finish();
        try incrementBoundEpoch(self.sqlite_db, .object);

        if (owns_transaction) try self.sqlite_db.commit();
        committed = true;
        return id;
    }

    pub fn cancel(self: *ObjectWriter) Error!void {
        return self.inner.cancel();
    }

    pub fn deinit(self: *ObjectWriter) void {
        self.inner.deinit();
    }
};

/// Compute the content identity for a Zova object.
pub fn objectId(bytes: []const u8) ObjectId {
    return object_impl.objectId(bytes);
}

/// Compute the content identity for a single Zova object chunk.
pub fn objectChunkId(bytes: []const u8) ObjectChunkId {
    return object_impl.objectChunkId(bytes);
}

pub const Error = @import("database/types.zig").Error;

/// Options applied only while creating a fresh Zova database.
pub const CreateOptions = @import("database/types.zig").CreateOptions;

pub const max_vector_dimensions = @import("database/types.zig").max_vector_dimensions;

pub const VectorMetric = @import("database/types.zig").VectorMetric;

pub const VectorElementType = @import("database/types.zig").VectorElementType;

pub const VectorCollectionOptions = @import("database/types.zig").VectorCollectionOptions;

pub const VectorCollectionInfo = @import("database/types.zig").VectorCollectionInfo;

pub const VectorCollectionList = @import("database/types.zig").VectorCollectionList;

pub const VectorInput = @import("database/types.zig").VectorInput;

pub const VectorValuesConst = @import("database/types.zig").VectorValuesConst;

pub const VectorValuesOwned = @import("database/types.zig").VectorValuesOwned;

pub const Vector = @import("database/types.zig").Vector;

pub const VectorSearchResult = @import("database/types.zig").VectorSearchResult;

pub const VectorSearchResults = @import("database/types.zig").VectorSearchResults;

pub const MultiI8CosineSearchMode = @import("database/types.zig").MultiI8CosineSearchMode;

pub const MultiI8CosineSearchOptions = @import("database/types.zig").MultiI8CosineSearchOptions;

pub const Notification = @import("database/types.zig").Notification;

pub const NotificationSubscription = @import("database/types.zig").NotificationSubscription;

pub const GraphTargetType = @import("database/types.zig").GraphTargetType;

pub const GraphInfo = @import("database/types.zig").GraphInfo;

pub const GraphList = @import("database/types.zig").GraphList;

pub const GraphNodeInput = @import("database/types.zig").GraphNodeInput;

pub const FreshGraphNodeInput = @import("database/types.zig").FreshGraphNodeInput;

pub const GraphNode = @import("database/types.zig").GraphNode;

pub const GraphEdgeInput = @import("database/types.zig").GraphEdgeInput;

pub const FreshGraphEdgeInput = @import("database/types.zig").FreshGraphEdgeInput;

pub const FreshGraphBuildProfile = @import("database/types.zig").FreshGraphBuildProfile;

pub const GraphEdgePayloadReplacement = @import("database/types.zig").GraphEdgePayloadReplacement;

pub const GraphEdgePayloadLookup = @import("database/types.zig").GraphEdgePayloadLookup;

pub const GraphEdgePayloadLookupList = @import("database/types.zig").GraphEdgePayloadLookupList;

pub const GraphEdge = @import("database/types.zig").GraphEdge;

pub const GraphNeighborDirection = @import("database/types.zig").GraphNeighborDirection;

pub const GraphNeighborsOptions = @import("database/types.zig").GraphNeighborsOptions;

pub const GraphDegreeOptions = @import("database/types.zig").GraphDegreeOptions;

pub const GraphNeighbor = @import("database/types.zig").GraphNeighbor;

pub const GraphNeighborList = @import("database/types.zig").GraphNeighborList;

pub const GraphKeyedNeighbor = @import("database/types.zig").GraphKeyedNeighbor;

pub const GraphKeyedNeighborList = @import("database/types.zig").GraphKeyedNeighborList;

pub const GraphKeyedNodeLookup = @import("database/types.zig").GraphKeyedNodeLookup;

pub const GraphKeyedNodeLookupList = @import("database/types.zig").GraphKeyedNodeLookupList;

pub const GraphKeyedEdgeLookup = @import("database/types.zig").GraphKeyedEdgeLookup;

pub const GraphKeyedEdgeLookupList = @import("database/types.zig").GraphKeyedEdgeLookupList;

pub const GraphScanCursor = @import("database/types.zig").GraphScanCursor;

pub const GraphScanOptions = @import("database/types.zig").GraphScanOptions;

pub const GraphScanNode = @import("database/types.zig").GraphScanNode;

pub const GraphScanEdge = @import("database/types.zig").GraphScanEdge;

pub const GraphScanResult = @import("database/types.zig").GraphScanResult;

pub const GraphWalkOptions = @import("database/types.zig").GraphWalkOptions;

pub const GraphWalkDirectionOptions = @import("database/types.zig").GraphWalkDirectionOptions;

pub const GraphWalkScanProfile = @import("database/types.zig").GraphWalkScanProfile;

pub const GraphWalkItem = @import("database/types.zig").GraphWalkItem;

pub const GraphWalk = @import("database/types.zig").GraphWalk;

pub const Extension = @import("database/types.zig").Extension;

pub const ExtensionRegistry = @import("database/types.zig").ExtensionRegistry;

pub const ExtensionManifest = @import("database/types.zig").ExtensionManifest;

pub const ExtensionInfo = @import("database/types.zig").ExtensionInfo;

pub const ExtensionList = @import("database/types.zig").ExtensionList;

pub const ExtensionSalvageMode = @import("database/types.zig").ExtensionSalvageMode;

pub const ExtensionSalvageContext = @import("database/types.zig").ExtensionSalvageContext;

pub const ExtensionSalvageResult = @import("database/types.zig").ExtensionSalvageResult;

pub const DynamicExtensionSet = @import("database/types.zig").DynamicExtensionSet;

pub const DynamicExtensionTrustRecord = @import("database/types.zig").DynamicExtensionTrustRecord;

pub const DynamicExtensionTrustedList = @import("database/types.zig").DynamicExtensionTrustedList;

pub const DynamicExtensionTrustStoreOptions = @import("database/types.zig").DynamicExtensionTrustStoreOptions;

pub const DynamicExtensionBundleInfo = @import("database/types.zig").DynamicExtensionBundleInfo;

pub const DynamicExtensionOwnedRegistry = @import("database/types.zig").DynamicExtensionOwnedRegistry;

pub const extension_dynamic = @import("database/types.zig").extension_dynamic;

/// Information about the optional object store bound to a main `.zova` file.
///
/// Single-file Zova remains the default. This struct is returned only when a
/// main database has explicitly been bound to one external object store.
pub const BoundObjectStoreInfo = @import("database/types.zig").BoundObjectStoreInfo;

const BoundObjectStore = @import("database/types.zig").BoundObjectStore;

pub const SplitObjectStoreCounts = @import("database/types.zig").SplitObjectStoreCounts;

pub const SplitObjectStoreResult = @import("database/types.zig").SplitObjectStoreResult;

/// Information about the optional vector store bound to a main `.zova` file.
///
/// Single-file Zova remains the default. This struct is returned only when a
/// main database has explicitly been bound to one external vector store.
pub const BoundVectorStoreInfo = @import("database/types.zig").BoundVectorStoreInfo;

const BoundVectorStore = @import("database/types.zig").BoundVectorStore;

pub const SplitVectorStoreCounts = @import("database/types.zig").SplitVectorStoreCounts;

pub const SplitVectorStoreResult = @import("database/types.zig").SplitVectorStoreResult;

/// Information about the optional graph store bound to a main `.zova` file.
pub const BoundGraphStoreInfo = @import("database/types.zig").BoundGraphStoreInfo;

const BoundGraphStore = @import("database/types.zig").BoundGraphStore;

pub const SplitGraphStoreCounts = @import("database/types.zig").SplitGraphStoreCounts;

pub const SplitGraphStoreResult = @import("database/types.zig").SplitGraphStoreResult;

/// Options for opening an existing `.zova` database.
pub const OpenOptions = @import("database/types.zig").OpenOptions;

const ExtensionOpenMode = @import("database/types.zig").ExtensionOpenMode;

/// Options for `Database.backupTo`.
pub const BackupOptions = @import("database/types.zig").BackupOptions;

/// Options for `Database.compactTo`.
pub const CompactOptions = @import("database/types.zig").CompactOptions;

/// Options and results for `Database.reclaimSpace`.
pub const ReclaimOptions = @import("database/types.zig").ReclaimOptions;
pub const ReclaimResult = @import("database/types.zig").ReclaimResult;
pub const ReclaimedMember = @import("database/types.zig").ReclaimedMember;
pub const AutoVacuumMode = @import("database/types.zig").AutoVacuumMode;

/// Journal mode and checkpoint types for `Database.setJournalMode`,
/// `Database.journalModes` and `Database.checkpoint`.
pub const JournalMode = @import("database/types.zig").JournalMode;
pub const JournalModeMember = @import("database/types.zig").JournalModeMember;
pub const JournalModeReport = @import("database/types.zig").JournalModeReport;
pub const CheckpointMode = @import("database/types.zig").CheckpointMode;
pub const CheckpointedMember = @import("database/types.zig").CheckpointedMember;
pub const CheckpointResult = @import("database/types.zig").CheckpointResult;

/// Options for `restoreBackup`.
pub const RestoreOptions = @import("database/types.zig").RestoreOptions;

/// Options for `migrateDatabase`.
pub const MigrateOptions = @import("database/types.zig").MigrateOptions;

/// Progress reporting for migration, backup, and compaction.
pub const Progress = @import("database/types.zig").Progress;
pub const ProgressPhase = @import("database/types.zig").ProgressPhase;
pub const ProgressMember = @import("database/types.zig").ProgressMember;
pub const ProgressCallback = @import("database/types.zig").ProgressCallback;

/// Create a standalone object-store `.zova` file.
///
/// This is opt-in storage for a main database that later calls
/// `Database.bindObjectStore`. Normal `.zova` files remain single-file by
/// default, and object-store files are rejected by `Database.open` as main
/// databases.
pub const createObjectStore = @import("database/lifecycle.zig").createObjectStore;

/// Create a standalone vector-store `.zova` file.
///
/// This is opt-in storage for a main database that later calls
/// `Database.bindVectorStore`. Normal `.zova` files remain single-file by
/// default, and vector-store files are rejected by `Database.open` as main
/// databases.
pub const createVectorStore = @import("database/lifecycle.zig").createVectorStore;

/// Create a standalone graph-store `.zova` file.
pub const createGraphStore = @import("database/lifecycle.zig").createGraphStore;

/// Convert an existing SQLite database file into a new `.zova` database.
///
/// The source is opened as plain SQLite and is never mutated. The destination
/// must use the `.zova` extension and must not already exist. Source schema
/// objects with `_zova_` names are rejected because that namespace is reserved
/// for Zova-owned metadata inside `.zova` files.
pub fn convertSqliteToZova(source_path: [:0]const u8, dest_path: [:0]const u8) Error!void {
    try reserveDestinationZovaFile(dest_path);
    errdefer deleteDestinationFile(dest_path);

    try ensureSourcePathExists(source_path);

    var source = try sqlite.Database.open(source_path);
    defer source.deinit();

    try rejectReservedZovaNames(&source);

    {
        var dest = try sqlite.Database.open(dest_path);
        defer dest.deinit();

        try backupMainDatabase(&source, &dest);
        try initializeZovaSchema(&dest);
    }

    var validated = try Database.open(dest_path);
    validated.deinit();
}

/// Restore a backup `.zova` file into a new destination `.zova` file.
///
/// This uses SQLite's online backup API and never overwrites an existing
/// destination. The source must already be a valid current-format Zova file.
pub fn restoreBackup(source_path: [:0]const u8, dest_path: [:0]const u8, options: RestoreOptions) Error!void {
    try restoreBackupWithExtensions(source_path, dest_path, options, bundledExtensionRegistry());
}

/// Open any Zova database file for read-only logical inspection.
///
/// Unlike `Database.open`, this does not enforce the current storage format,
/// role, or schema: the runtime SQL helpers are registered so vector, graph,
/// and notification APIs work against migratable format-9 sources during
/// migration verification. The handle is always read-only.
pub fn openForLogicalInspection(path: [:0]const u8) Error!Database {
    if (!isZovaPath(path)) return error.NotZovaPath;
    try ensureSourcePathExists(path);
    try commit_protocol.refuseRawFlag(path);

    var raw = try sqlite.Database.openWithFlags(path, .read_only);
    errdefer raw.deinit();
    try commit_protocol.refuseSqliteFlag(&raw);
    try enableForeignKeys(&raw);
    try vector_sql.register(&raw);
    try graph_sql.register(&raw);
    // Installed-extension SQL is registered so bundled behavior (for example
    // trigram functions) can be exercised against migratable sources.
    try extension_impl.registerSqlForInstalled(&raw, bundledExtensionRegistry());
    const raw_chunk_table = try tableExists(&raw, object_impl.chunks_table) and
        !try tableColumnExists(&raw, object_impl.chunks_table, "encoding");
    const notifications = try initNotifications(&raw);
    errdefer deinitNotifications(notifications);
    return .{ .sqlite_db = raw, .notifications = notifications, .raw_chunk_table = raw_chunk_table };
}

/// Restore a backup `.zova` file with process-registered extension code.
pub fn restoreBackupWithExtensions(source_path: [:0]const u8, dest_path: [:0]const u8, options: RestoreOptions, registry: ExtensionRegistry) Error!void {
    if (!isZovaPath(source_path)) return error.NotZovaPath;

    var source = try Database.openWithOptionsAndExtensions(source_path, .{ .read_only = true }, registry);
    defer source.deinit();

    try source.backupTo(dest_path, .{ .verify = options.verify });
}

/// Restore a backup `.zova` file into a new volatile in-memory database.
///
/// This reuses the same SQLite online backup guarantees as file-backed
/// restore. The returned database owns the source's schema and data entirely
/// in memory and never creates database, WAL, or journal files.
pub fn restoreBackupToMemory(source_path: [:0]const u8, options: RestoreOptions) Error!Database {
    return restoreBackupToMemoryWithExtensions(source_path, options, bundledExtensionRegistry());
}

/// Restore a backup `.zova` file into a new in-memory database with
/// process-registered extension code.
pub fn restoreBackupToMemoryWithExtensions(source_path: [:0]const u8, options: RestoreOptions, registry: ExtensionRegistry) Error!Database {
    if (!isZovaPath(source_path)) return error.NotZovaPath;

    var source = try Database.openWithOptionsAndExtensions(source_path, .{ .read_only = true }, registry);
    defer source.deinit();

    var memory = try source.restoreIntoMemory(registry);
    if (options.verify) {
        errdefer memory.deinit();
        try verifyCurrentDatabase(&memory, null);
    }
    return memory;
}

/// Explicitly migrate one `.zova` database and every bound store from its
/// released storage format to the current format.
///
/// Migration is offline and copy-forward: the source main and store files are
/// never modified, all work happens in same-directory staging files, migrated
/// stores are published before the destination main database, and the
/// destination main is published last as the commit marker. Any ordinary
/// failure removes every file the attempt created. The caller must keep the
/// source set offline; the source main is locked for the duration of the copy.
pub fn migrateDatabase(source_path: [:0]const u8, destination_path: [:0]const u8, options: MigrateOptions) Error!void {
    return migrateDatabaseWithExtensions(source_path, destination_path, options, bundledExtensionRegistry());
}

/// `migrateDatabase` with process-registered extension code. The registry
/// participates in staged-set verification exactly as it does for open.
pub fn migrateDatabaseWithExtensions(
    source_path: [:0]const u8,
    destination_path: [:0]const u8,
    options: MigrateOptions,
    registry: ExtensionRegistry,
) Error!void {
    return migrateDatabaseInternal(std.heap.c_allocator, source_path, destination_path, options, registry, null);
}

/// Plan a migration without creating or modifying anything: the planned file
/// set and whether each destination exists, per-member SQLite page sizes, the
/// installed extensions and whether `registry` provides them, and the same
/// classification, destination and source/bound-store preflight checks
/// `migrateDatabaseWithExtensions` runs. `MigrationPlan.failure` holds the
/// first error that migration would return from those checks, or null.
///
/// Path and source-existence errors are returned directly. The source is not
/// locked, so a concurrent writer can still change the outcome; disk space,
/// the copy itself and post-migration verification are not exercised.
pub fn planMigration(
    allocator: std.mem.Allocator,
    source_path: [:0]const u8,
    destination_path: [:0]const u8,
    options: MigrateOptions,
    registry: ExtensionRegistry,
) Error!MigrationPlan {
    return planMigrationSet(allocator, source_path, destination_path, options.verify, registry, bundledExtensionRegistry());
}

pub const MigrationPlan = @import("database/migration.zig").MigrationPlan;
pub const MigrationPlanMember = @import("database/migration.zig").MigrationPlanMember;
pub const MigrationMemberSizes = @import("database/migration.zig").MigrationMemberSizes;
pub const MigrationPlanExtension = @import("database/migration.zig").MigrationPlanExtension;
pub const MigrationPreflight = @import("database/migration.zig").MigrationPreflight;
const planMigrationSet = @import("database/migration.zig").planMigrationSet;
const classifyMigrationSource = @import("database/migration.zig").classifyMigrationSource;
const requireMigratable = @import("database/migration.zig").requireMigratable;
const preflightMigrationSet = @import("database/migration.zig").preflightMigrationSet;

/// Test-only fault points covering every phase boundary required by the
/// migration safety model. Production callers always pass `null`. Module-pub
/// for the test suite but deliberately absent from the package exports.
pub const MigrateFaultPoint = enum {
    after_destination_reservation,
    after_main_copy,
    after_main_migration,
    after_store_copy,
    after_store_migration,
    after_validation,
    after_store_publication,
    before_main_publication,
    after_main_publication,
};

pub const MigrateFaultHook = *const fn (point: MigrateFaultPoint) Error!void;

pub fn migrateDatabaseInternal(
    allocator: std.mem.Allocator,
    source_path: [:0]const u8,
    destination_path: [:0]const u8,
    options: MigrateOptions,
    registry: ExtensionRegistry,
    fault_hook: ?MigrateFaultHook,
) Error!void {
    if (!isZovaPath(source_path)) return error.NotZovaPath;
    if (!isZovaPath(destination_path)) return error.NotZovaPath;
    try ensureSourcePathExists(source_path);
    // A CWAL set has the current format, so like a plain current file it
    // needs no migration. A build without CWAL cannot open it.
    if (try commit_protocol.rawFlagSet(source_path)) return if (cwal_set.available) error.NoMigrationPath else error.UnsupportedZovaVersion;

    // Fast classification before touching destinations so unsupported sources
    // are rejected without creating anything.
    const early = try classifyMigrationSource(source_path);
    try requireMigratable(early.compatibility);
    const source_format_version = early.format_version;
    if (@import("database/paths.zig").wasm_opfs) {
        return migrateOpfsStaging(allocator, source_path, destination_path, source_format_version, options, registry);
    }

    // Everything allocated from here on is owned by the single guarded
    // cleanup below and flows through the caller-supplied allocator so
    // allocation-fault injection can exercise every path.
    var bindings: [3]MigrateBindingPlan = undefined;
    var binding_count: usize = 0;
    var committed = false;
    var main_final: ?[:0]u8 = null;
    var main_staging: ?[:0]u8 = null;
    var publication: ?@import("database/migration_publication.zig").Publication = null;
    defer if (publication) |*p| p.deinit();
    errdefer if (!committed) {
        if (main_staging) |staging| {
            allocator.free(staging);
            main_staging = null;
        }
        for (bindings[0..binding_count]) |*binding| {
            binding.deinit(allocator);
        }
        if (main_final) |final| allocator.free(final);
    };

    // Lock the source main database before collecting the binding plan so no
    // writer can unbind or rebind a store between planning and copying:
    // concurrent writers receive Busy/Locked instead of a torn snapshot. The
    // lock lives on its own connection so the backup reads below never
    // contend with it.
    //
    // Destination reservation happens under the same lock; existing
    // destinations are still rejected before anything is copied.
    {
        var lock = try sqlite.Database.open(source_path);
        defer lock.deinit();
        try lock.beginImmediate();
        defer lock.rollback() catch {};

        // Plan from the locked stable state.
        try collectMigrationBindings(allocator, source_path, &bindings, &binding_count);

        main_final = try allocator.dupeSentinel(u8, destination_path, 0);
        try ensureDestinationZovaPathAvailable(main_final.?);
        publication = try @import("database/migration_publication.zig").Publication.init(allocator, destination_path);
        try publication.?.reserve(0, main_final.?);
        for (bindings[0..binding_count], 1..) |*binding, index| {
            const sibling = try migrationSiblingPath(allocator, destination_path, binding.suffix);
            allocator.free(binding.final_path);
            binding.final_path = sibling;
            try publication.?.reserve(index, binding.final_path);
        }
        if (fault_hook) |hook| try hook(.after_destination_reservation);

        // Preflight the whole set under the lock: exact source schema plus
        // every recorded store's identity, role, epoch, schema, and
        // cross-checked IDs.
        try preflightMigrationSet(source_path, source_format_version, bindings[0..binding_count]);

        // Stage, copy-forward, and transform every member in the exclusively
        // owned recovery directory. Copy and migration are separate phases
        // with their own fault boundaries.
        main_staging = try publication.?.stage(0);
        {
            var main_copy_source = try sqlite.Database.openWithFlags(source_path, .read_only);
            defer main_copy_source.deinit();
            try copyForwardMember(&main_copy_source, main_staging.?, options.progress, .main);
            if (fault_hook) |hook| try hook(.after_main_copy);
        }
        {
            var staged = try sqlite.Database.open(main_staging.?);
            defer staged.deinit();
            try runMigrationsToCurrentReporting(&staged, options.progress, .main);
            if (fault_hook) |hook| try hook(.after_main_migration);
        }
        for (bindings[0..binding_count], 1..) |*binding, index| {
            const staged_path = try publication.?.stage(index);
            allocator.free(binding.staging_path);
            binding.staging_path = staged_path;
            binding.staged = true;
            const member = std.meta.stringToEnum(ProgressMember, binding.role) orelse return error.BoundStoreInvalid;
            var store_source = try sqlite.Database.openWithFlags(binding.store_path, .read_only);
            defer store_source.deinit();
            try copyForwardMember(&store_source, binding.staging_path, options.progress, member);
            if (fault_hook) |hook| try hook(.after_store_copy);
            var staged = try sqlite.Database.open(binding.staging_path);
            defer staged.deinit();
            try runMigrationsToCurrentReporting(&staged, options.progress, member);
            if (fault_hook) |hook| try hook(.after_store_migration);
        }
    }

    // Verify the staged set with bindings pointing at staging paths, then
    // rewrite only the destination binding paths for publication.
    try rebindMigrationSet(main_staging.?, bindings[0..binding_count], .staging);
    if (options.verify) {
        try verifyOperationalCopyReporting(main_staging.?, registry, options.progress);
        if (fault_hook) |hook| try hook(.after_validation);
    }
    try rebindMigrationSet(main_staging.?, bindings[0..binding_count], .final);

    // The source lock was released when staging completed. Publish stores
    // first and the main database last as the commit marker.
    const publish_total: u64 = binding_count + 1;
    for (0..binding_count) |index| {
        try publication.?.publish(index + 1);
        if (fault_hook) |hook| try hook(.after_store_publication);
        try ProgressCallback.emit(options.progress, .{ .phase = .publish, .member = null, .done = index + 1, .total = publish_total });
    }

    if (fault_hook) |hook| try hook(.before_main_publication);
    try publication.?.publish(0);
    publication.?.committed = true;
    // The set is committed: this event cannot cancel it.
    ProgressCallback.emit(options.progress, .{ .phase = .publish, .member = null, .done = publish_total, .total = publish_total }) catch {};

    committed = true;
    allocator.free(main_final.?);
    if (main_staging) |staging| allocator.free(staging);
    for (bindings[0..binding_count]) |*binding| binding.deinit(allocator);
    binding_count = 0;
    if (fault_hook) |hook| try hook(.after_main_publication);
}

/// Browser OPFS migration stage: the pool cannot rename or link files, so
/// filesystem publication cannot run there. Copy, migrate and verify a
/// single-file source into `destination_path` in the same pool and emit no
/// publish events; the browser runtime publishes the verified copy over the
/// source in one journaled SQLite transaction. Bound-store sets are rejected.
fn migrateOpfsStaging(
    allocator: std.mem.Allocator,
    source_path: [:0]const u8,
    destination_path: [:0]const u8,
    source_format_version: u32,
    options: MigrateOptions,
    registry: ExtensionRegistry,
) Error!void {
    try reserveDestinationZovaFile(destination_path);
    errdefer deleteDestinationFile(destination_path);
    {
        var lock = try sqlite.Database.open(source_path);
        defer lock.deinit();
        try lock.beginImmediate();
        defer lock.rollback() catch {};

        var bindings: [3]MigrateBindingPlan = undefined;
        var binding_count: usize = 0;
        // Free completed bindings even when collection fails partway.
        defer for (bindings[0..binding_count]) |*binding| binding.deinit(allocator);
        try collectMigrationBindings(allocator, source_path, &bindings, &binding_count);
        if (binding_count != 0) return error.BoundStoreInvalid;
        try preflightMigrationSet(source_path, source_format_version, bindings[0..0]);

        var copy_source = try sqlite.Database.openWithFlags(source_path, .read_only);
        defer copy_source.deinit();
        try copyForwardMember(&copy_source, destination_path, options.progress, .main);
    }
    {
        var staged = try sqlite.Database.open(destination_path);
        defer staged.deinit();
        try runMigrationsToCurrentReporting(&staged, options.progress, .main);
    }
    if (options.verify) try verifyOperationalCopyReporting(destination_path, registry, options.progress);
}

/// One planned bound-store member of a migration set.
///
/// `role` and `suffix` are static strings; the other five fields are owned.
pub const MigrateBindingPlan = @import("database/migration.zig").MigrateBindingPlan;

/// Collect the main database's bound-store rows, if any. Single-file mains
/// produce zero bindings.
pub const collectMigrationBindings = @import("database/migration.zig").collectMigrationBindings;

/// Validate one recorded bound store before any copying: the file must exist,
/// carry a genuine migratable format-9 schema under its role, and its stored
/// identity must match the main database's binding row exactly.
const validateMigrationStoreBinding = @import("database/migration.zig").validateMigrationStoreBinding;

/// Copy one source member forward into a fresh staging file. Migration of the
/// staged copy is a separate step so each phase has its own fault boundary.
const copyForwardMember = @import("database/migration.zig").copyForwardMember;

const MigrateRebindTarget = @import("database/migration.zig").MigrateRebindTarget;

/// Rewrite only the destination binding paths in a staged main database.
const rebindMigrationSet = @import("database/migration.zig").rebindMigrationSet;

/// Derive a destination sibling name `<stem>.<suffix>.zova` from a
/// destination whose name ends in `.zova`.
const migrationSiblingPath = @import("database/migration.zig").migrationSiblingPath;

fn initNotifications(db: *sqlite.Database) Error!*notify_impl.Hub {
    const allocator = std.heap.c_allocator;
    const hub = allocator.create(notify_impl.Hub) catch return error.OutOfMemory;
    hub.* = notify_impl.Hub.init(allocator);
    errdefer allocator.destroy(hub);
    try notify_impl.registerSql(db, hub);
    return hub;
}

fn deinitNotifications(hub: *notify_impl.Hub) void {
    const allocator = std.heap.c_allocator;
    hub.deinit();
    allocator.destroy(hub);
}

pub fn bundledExtensionRegistry() ExtensionRegistry {
    return ExtensionRegistry.init(&bundled_extensions);
}

pub fn salvageInstalledExtensions(
    allocator: std.mem.Allocator,
    source: *sqlite.Database,
    destination: ?*sqlite.Database,
    registry: ExtensionRegistry,
    mode: ExtensionSalvageMode,
) Error!ExtensionSalvageResult {
    return extension_impl.salvageInstalled(allocator, source, destination, registry, mode);
}

const validateCreateOptions = @import("database/lifecycle.zig").validateCreateOptions;

const applyCreateOptions = @import("database/lifecycle.zig").applyCreateOptions;
const applyCreateJournalMode = @import("database/lifecycle.zig").applyCreateJournalMode;
const journal = @import("database/journal.zig");
const enableIncrementalAutoVacuum = @import("database/lifecycle.zig").enableIncrementalAutoVacuum;

/// Owns one initialized `.zova` database.
///
/// A Zova database is physically SQLite, but it must use the `.zova` extension
/// and contain valid `_zova_meta` metadata before `open` accepts it.
/// Use documented methods; accessible fields and this struct's layout are
/// implementation details, not stable application APIs. Do not mutate caches,
/// attachment state, notifications, or registry storage directly.
/// The accessible SQLite connection is an advanced escape hatch: do not close
/// or replace it, modify private storage, or bypass Zova bookkeeping. See
/// API_STABILITY.md for the raw-access and maintenance-mode boundaries.
pub const Database = struct {
    sqlite_db: sqlite.Database,
    notifications: *notify_impl.Hub,
    bound_object_store: ?BoundObjectStore = null,
    bound_vector_store: ?BoundVectorStore = null,
    bound_graph_store: ?BoundGraphStore = null,
    main_graph_edge_types: graph_impl.GraphEdgeTypeCache = .{},
    bound_graph_edge_types: graph_impl.GraphEdgeTypeCache = .{},
    kv_statements: kv_impl.StatementCache = .{},
    idle_statements: statement_cache.Cache = .{},
    /// Compression for object chunks written through this handle. Not
    /// persisted: a reopened handle starts with `.none`.
    object_compression: ObjectCompression = .none,
    /// Set only on logical-inspection handles over a pre-format-14 source,
    /// whose chunk table has no `encoding` column.
    raw_chunk_table: bool = false,
    graph_walk_scratch: graph_walk_scratch.GraphWalkScratch = graph_walk_scratch.GraphWalkScratch.init(),
    extension_registry: ExtensionRegistry = ExtensionRegistry.empty(),
    /// The CWAL set handle that owns `sqlite_db`, on a handle opened through
    /// the experimental cross-file commit protocol (database/cwal_set.zig).
    cwal_conn: ?*cwal_set.Conn = null,
    /// How this handle was opened, so `setCommitProtocol` can open the set
    /// again. Null on handles that cannot change the protocol.
    reopen: ?Reopen = null,
    /// Set on a pool's writer (pool.zig): `begin` starts an immediate
    /// transaction, so a write transaction takes the write lock first.
    immediate_begin: bool = false,
    /// Data versions `hasChanged` saw last, one per set member in
    /// `journalModes` order. `change_member_count` 0: never looked.
    change_versions: [4]u32 = .{ 0, 0, 0, 0 },
    change_member_count: u8 = 0,

    const Reopen = struct { options: OpenOptions, extension_mode: ExtensionOpenMode };

    /// The commit protocol of a Zova set (main and its bound stores).
    pub const CommitProtocol = enum {
        /// Each member commits on its own; a transaction that writes several
        /// members is not atomic across them after a crash.
        none,
        /// Experimental cross-file commit protocol (`-Dexperimental-cwal`).
        cwal,
    };

    /// Create a new initialized `.zova` database.
    ///
    /// This never overwrites an existing file. The file is initialized with the
    /// private `_zova_meta` table, format version `12`, and the required
    /// object, vector, graph, key-value, and extension registry schemas.
    pub fn create(path: [:0]const u8) Error!Database {
        return createWithOptionsAndExtensions(path, .{}, bundledExtensionRegistry());
    }

    /// Create a new initialized `.zova` database with fresh-file options.
    pub fn createWithOptions(path: [:0]const u8, options: CreateOptions) Error!Database {
        return createWithOptionsAndExtensions(path, options, bundledExtensionRegistry());
    }

    /// Create a new initialized `.zova` database with process-registered
    /// extension code available for later extension lifecycle calls.
    pub fn createWithExtensions(path: [:0]const u8, registry: ExtensionRegistry) Error!Database {
        return createWithOptionsAndExtensions(path, .{}, registry);
    }

    /// Create a new initialized `.zova` database with fresh-file options and
    /// process-registered extension code.
    ///
    /// A path of `":memory:"` creates a fully initialized volatile in-memory
    /// database instead of a file-backed one. No database, WAL, or journal
    /// file is created, and the database is reclaimed when its lifetime ends.
    /// Prefer the idiomatic `createMemory` family for that mode.
    pub fn createWithOptionsAndExtensions(path: [:0]const u8, options: CreateOptions, registry: ExtensionRegistry) Error!Database {
        try registry.validate();
        try validateCreateOptions(options);
        const memory = isMemoryPath(path);
        if (!memory) {
            if (!isZovaPath(path)) return error.NotZovaPath;

            if (@import("database/paths.zig").wasm_opfs) {
                try @import("database/paths.zig").reserveDestinationZovaFile(path);
            } else {
                const io = defaultIo();
                var file = std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }) catch |err| switch (err) {
                    error.PathAlreadyExists => return error.DestinationExists,
                    else => return error.CantOpen,
                };
                file.close(io);

                errdefer std.Io.Dir.cwd().deleteFile(io, path) catch {};
            }
        }

        var raw = try sqlite.Database.open(path);
        errdefer raw.deinit();

        try applyCreateOptions(&raw, options);
        try enableIncrementalAutoVacuum(&raw);
        try enableForeignKeys(&raw);
        try initializeZovaSchema(&raw);
        try applyCreateJournalMode(&raw, options);
        try vector_sql.register(&raw);
        try graph_sql.register(&raw);
        try extension_impl.registerSqlForInstalled(&raw, registry);
        const notifications = try initNotifications(&raw);
        errdefer deinitNotifications(notifications);
        return .{
            .sqlite_db = raw,
            .notifications = notifications,
            .extension_registry = registry,
            .reopen = if (memory) null else .{ .options = .{}, .extension_mode = .enforce },
        };
    }

    /// Create a new initialized volatile in-memory database.
    ///
    /// The database lives entirely in memory and is initialized with the same
    /// private `_zova_meta` metadata, format version, and object, vector, graph,
    /// and extension registry schemas as a file-backed `.zova` database. It
    /// never creates database, WAL, or journal files, is isolated from every
    /// other in-memory database, and is reclaimed when its lifetime ends. All
    /// SQL, object, vector, graph, extension, transaction, and diagnostic APIs
    /// behave exactly as they do for a file-backed database.
    pub fn createMemory() Error!Database {
        return createMemoryWithExtensions(bundledExtensionRegistry());
    }

    /// Create a new initialized in-memory database with process-registered
    /// extension code available for later extension lifecycle calls.
    pub fn createMemoryWithExtensions(registry: ExtensionRegistry) Error!Database {
        return createMemoryWithOptionsAndExtensions(.{}, registry);
    }

    /// Create a new initialized in-memory database with fresh-file options and
    /// process-registered extension code.
    pub fn createMemoryWithOptionsAndExtensions(options: CreateOptions, registry: ExtensionRegistry) Error!Database {
        return createWithOptionsAndExtensions(":memory:", options, registry);
    }

    /// Open an existing initialized `.zova` database.
    ///
    /// The `.zova` extension is the public opt-in boundary. Metadata is the
    /// actual validity check, so a renamed SQLite file is rejected. Open never
    /// repairs, migrates, or lazily initializes missing private schema.
    pub fn open(path: [:0]const u8) Error!Database {
        return openWithOptions(path, .{});
    }

    /// Open an existing initialized `.zova` database with process-registered
    /// extension code.
    pub fn openWithExtensions(path: [:0]const u8, registry: ExtensionRegistry) Error!Database {
        return openWithOptionsAndExtensions(path, .{}, registry);
    }

    /// Open an existing initialized `.zova` database with explicit options.
    ///
    /// Read-only opens still validate Zova metadata and register connection-
    /// local SQL vector and graph helpers, but they never write private schema
    /// or run migrations. Mutating SQL/object/vector/graph APIs fail through
    /// SQLite's normal read-only error path.
    pub fn openWithOptions(path: [:0]const u8, options: OpenOptions) Error!Database {
        return openWithOptionsAndExtensions(path, options, bundledExtensionRegistry());
    }

    /// Open an existing initialized `.zova` database with explicit options and
    /// process-registered extension code.
    pub fn openWithOptionsAndExtensions(path: [:0]const u8, options: OpenOptions, registry: ExtensionRegistry) Error!Database {
        return openInternal(path, options, true, registry, .enforce);
    }

    /// Open a database for diagnostic extension metadata inspection.
    ///
    /// This validates core Zova schema and extension registry shape, but does
    /// not require installed extension code, run extension checks, or register
    /// extension SQL hooks. It is intended for `doctor`, `check --deep`, and
    /// `zova extension list/info` fallback paths.
    /// Maintenance-only mode; do not assume normal extension initialization.
    pub fn openForExtensionInspection(path: [:0]const u8, options: OpenOptions) Error!Database {
        return openForExtensionInspectionWithExtensions(path, options, ExtensionRegistry.empty());
    }

    /// Explicit maintenance connection: validate the file format/core schema,
    /// but do not run incompatible extension hooks. Upgrade, close, then reopen
    /// normally before application use. Never performs an implicit upgrade.
    pub fn openForExtensionUpgradeWithExtensions(path: [:0]const u8, options: OpenOptions, registry: ExtensionRegistry) Error!Database {
        if (options.read_only) return error.ExtensionInvalid;
        return openInternal(path, options, true, registry, .inspect);
    }

    /// Open a database for diagnostic extension metadata inspection with
    /// process-registered extension code available to explicit checks.
    /// Forces read-only inspection; normal extension hooks are not run.
    pub fn openForExtensionInspectionWithExtensions(path: [:0]const u8, options: OpenOptions, registry: ExtensionRegistry) Error!Database {
        return openInternal(path, .{
            .read_only = true,
            .busy_timeout_ms = options.busy_timeout_ms,
        }, true, registry, .inspect);
    }

    /// Open only the main `.zova` file for bound-store binding management.
    ///
    /// This is for repairing or replacing binding metadata when the configured
    /// store path is no longer available. Object/vector/graph APIs on the returned
    /// handle use the main file only; normal application code should use `open`
    /// or `openWithOptions`.
    /// After repair, close and reopen normally to restore bound-store routing.
    pub fn openForObjectStoreManagement(path: [:0]const u8, options: OpenOptions) Error!Database {
        return openForObjectStoreManagementWithExtensions(path, options, bundledExtensionRegistry());
    }

    /// Open only the main `.zova` file for bound-store binding management with
    /// process-registered extension code.
    pub fn openForObjectStoreManagementWithExtensions(path: [:0]const u8, options: OpenOptions, registry: ExtensionRegistry) Error!Database {
        return openInternal(path, options, false, registry, .enforce);
    }

    fn openInternal(path: [:0]const u8, options: OpenOptions, load_bound_stores: bool, registry: ExtensionRegistry, extension_mode: ExtensionOpenMode) Error!Database {
        try registry.validate();
        if (!isZovaPath(path)) return error.NotZovaPath;
        try ensurePathExists(path);
        if (try commit_protocol.rawFlagSet(path)) {
            if (!cwal_set.available) return error.UnsupportedZovaVersion;
            if (!load_bound_stores) return error.UnsupportedZovaVersion;
            return openCwal(path, options, registry, extension_mode);
        }
        return openPlain(path, options, load_bound_stores, registry, extension_mode, .detect);
    }

    /// Experimental: open a CWAL set whose open was refused with
    /// `CommitSetNeedsRepair`, for salvage only. Every member is opened
    /// read-only through plain SQLite, outside the protocol: no recovery,
    /// no checkpoint, extension hooks not run (as
    /// `openForExtensionInspection`). Each member is read as its file and
    /// WAL hold it, so the members may disagree about the last cross-file
    /// commit; read each member's `_zova_cwal_marker` to see which. Do not
    /// open the set through CWAL in this process while the handle is open.
    pub fn openRefusedCwalSetForSalvageWithExtensions(path: [:0]const u8, registry: ExtensionRegistry) Error!Database {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        try registry.validate();
        if (!isZovaPath(path)) return error.NotZovaPath;
        try ensurePathExists(path);
        return openPlain(path, .{ .read_only = true }, true, registry, .inspect, .salvage);
    }

    const PlainOpenMode = enum {
        /// Refuse a CWAL set, or finish a stopped enable on a writer.
        detect,
        /// Read a refused CWAL set's members outside the protocol.
        salvage,
    };

    fn openPlain(path: [:0]const u8, options: OpenOptions, load_bound_stores: bool, registry: ExtensionRegistry, extension_mode: ExtensionOpenMode, mode: PlainOpenMode) Error!Database {
        const flags: sqlite.OpenFlags = if (options.read_only) .read_only else .read_write;
        var raw = try sqlite.Database.openWithFlags(path, flags);
        var raw_open = true;
        errdefer if (raw_open) raw.deinit();
        if (mode == .salvage) {
            // A read-only connection never checkpoints; this makes sure.
            _ = sqlite.c.sqlite3_db_config(raw.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
        }
        if (options.busy_timeout_ms != 0) try raw.setBusyTimeout(options.busy_timeout_ms);
        if (mode == .detect and cwal_set.available and load_bound_stores and try commit_protocol.sqliteFlagSet(&raw)) {
            // An enable committed the flag but stopped before checkpointing
            // it. A writer finishes it, then opens the set as CWAL; a reader
            // must not write, so the set needs a read-write open first.
            if (options.read_only) {
                _ = sqlite.c.sqlite3_db_config(raw.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
                return error.CommitSetNeedsRepair;
            }
            try cwal_set.finishEnable(&raw);
            raw_open = false;
            raw.deinit();
            return openCwal(path, options, registry, extension_mode);
        }
        if (mode == .detect) try commit_protocol.refuseSqliteFlag(&raw);

        try enableForeignKeys(&raw);
        try validateZovaSchema(&raw);
        try @import("vector_maintenance.zig").register(&raw);
        // Attach every bound store before validating any, so validation
        // sees each member's journal mode.
        const object_path = if (load_bound_stores) try attachConfiguredBoundStore(&raw, .object, options) else null;
        defer if (object_path) |bound_path| std.heap.c_allocator.free(bound_path);
        errdefer if (object_path != null) raw.detachDatabase(bound_object_store_schema_name) catch {};
        const vector_path = if (load_bound_stores) try attachConfiguredBoundStore(&raw, .vector, options) else null;
        defer if (vector_path) |bound_path| std.heap.c_allocator.free(bound_path);
        errdefer if (vector_path != null) raw.detachDatabase(bound_vector_store_schema_name) catch {};
        const graph_path = if (load_bound_stores) try attachConfiguredBoundStore(&raw, .graph, options) else null;
        defer if (graph_path) |bound_path| std.heap.c_allocator.free(bound_path);
        errdefer if (graph_path != null) raw.detachDatabase(bound_graph_store_schema_name) catch {};
        if (object_path) |bound_path| try validateConfiguredBoundStore(&raw, .object, bound_path);
        if (vector_path) |bound_path| try validateConfiguredBoundStore(&raw, .vector, bound_path);
        if (graph_path) |bound_path| try validateConfiguredBoundStore(&raw, .graph, bound_path);
        const bound_object_store: ?BoundObjectStore = if (object_path != null) .{} else null;
        const bound_vector_store: ?BoundVectorStore = if (vector_path != null) .{} else null;
        const bound_graph_store: ?BoundGraphStore = if (graph_path != null) .{} else null;
        if (load_bound_stores and !options.read_only and try commit_protocol.mainDeclaresProtocol(&raw)) {
            // What a stopped enable, or a disable past its commit point, left.
            var schemas: [4][:0]const u8 = undefined;
            const members = memberSchemas(&schemas, bound_object_store != null, bound_vector_store != null, bound_graph_store != null);
            try commit_protocol.removeLeftovers(&raw, members);
        }
        try vector_sql.register(&raw);
        try graph_sql.register(&raw);
        switch (extension_mode) {
            .enforce => {
                try extension_impl.registerSqlForInstalled(&raw, registry);
                try extension_impl.checkAll(&raw, registry);
            },
            .inspect => try extension_impl.validateInstalledRegistry(std.heap.c_allocator, &raw),
        }
        const notifications = try initNotifications(&raw);
        errdefer deinitNotifications(notifications);
        return .{
            .sqlite_db = raw,
            .notifications = notifications,
            .bound_object_store = bound_object_store,
            .bound_vector_store = bound_vector_store,
            .bound_graph_store = bound_graph_store,
            .extension_registry = registry,
            .reopen = if (load_bound_stores and mode == .detect) .{ .options = options, .extension_mode = extension_mode } else null,
        };
    }

    /// Open a set whose main file holds the CWAL flag (database/cwal_set.zig).
    fn openCwal(path: [:0]const u8, options: OpenOptions, registry: ExtensionRegistry, extension_mode: ExtensionOpenMode) Error!Database {
        const conn = try cwal_set.open(path, options);
        var raw = cwal_set.connection(conn);
        var conn_open = true;
        errdefer if (conn_open) cwal_set.close(conn, &raw);
        if (cwal_set.isWriter(conn) and !try commit_protocol.sqliteFlagSet(&raw)) {
            // A disable cleared the flag but stopped before checkpointing
            // it. Finish it while no other handle has the set open, then
            // open the set as a plain one.
            if (cwal_set.disable(conn, &raw)) |_| {
                conn_open = false;
                cwal_set.close(conn, &raw);
                return openInternal(path, options, true, registry, extension_mode);
            } else |err| if (err != error.Busy) return err;
        }

        try enableForeignKeys(&raw);
        try validateZovaSchema(&raw);
        try @import("vector_maintenance.zig").register(&raw);
        const bound_object_store: ?BoundObjectStore = if (try validateCwalBoundStore(&raw, .object)) .{} else null;
        const bound_vector_store: ?BoundVectorStore = if (try validateCwalBoundStore(&raw, .vector)) .{} else null;
        const bound_graph_store: ?BoundGraphStore = if (try validateCwalBoundStore(&raw, .graph)) .{} else null;
        if (options.read_only) try raw.setQueryOnly(true);
        try vector_sql.register(&raw);
        try graph_sql.register(&raw);
        switch (extension_mode) {
            .enforce => {
                try extension_impl.registerSqlForInstalled(&raw, registry);
                try extension_impl.checkAll(&raw, registry);
            },
            .inspect => try extension_impl.validateInstalledRegistry(std.heap.c_allocator, &raw),
        }
        const notifications = try initNotifications(&raw);
        errdefer deinitNotifications(notifications);
        return .{
            .sqlite_db = raw,
            .notifications = notifications,
            .bound_object_store = bound_object_store,
            .bound_vector_store = bound_vector_store,
            .bound_graph_store = bound_graph_store,
            .extension_registry = registry,
            .cwal_conn = conn,
            .reopen = .{ .options = options, .extension_mode = extension_mode },
        };
    }

    /// Schema names of a set's members, main first, in member order.
    fn memberSchemas(buffer: *[4][:0]const u8, object: bool, vector: bool, graph: bool) []const [:0]const u8 {
        var len: usize = 0;
        buffer[len] = "main";
        len += 1;
        const bound = [_]struct { bool, [:0]const u8 }{
            .{ object, bound_object_store_schema_name },
            .{ vector, bound_vector_store_schema_name },
            .{ graph, bound_graph_store_schema_name },
        };
        for (bound) |member| {
            if (!member[0]) continue;
            buffer[len] = member[1];
            len += 1;
        }
        return buffer[0..len];
    }

    /// The commit protocol of the set this handle has open.
    pub fn commitProtocol(self: *const Database) CommitProtocol {
        return if (self.cwal_conn != null) .cwal else .none;
    }

    /// State of a CWAL set as one handle sees it (`cwalState`).
    pub const CwalState = cwal_set.State;

    /// Experimental (`-Dexperimental-cwal`): the CWAL state of the set this
    /// handle has open, with every member's marker read at one commit. Null
    /// on a handle whose set is not in CWAL mode.
    pub fn cwalState(self: *Database) Error!?CwalState {
        const conn = self.cwal_conn orelse return null;
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        return try cwal_set.setState(conn);
    }

    /// Experimental, in `-Dexperimental-cwal` builds only (otherwise
    /// `UnsupportedZovaVersion`): switch the set this handle has open, main
    /// and its bound stores, to `protocol`, then open it again through this
    /// handle. Needs a read-write handle from `create` or `open`, outside a
    /// transaction (`ObjectTransactionActive`), with none of the caller's
    /// statements left open (`Misuse`), and no other handle on the set
    /// (`Busy`). Every member must be in WAL mode (`Misuse`).
    /// Settings of the old handle other than object compression are not
    /// kept (notes/cwal-integration-260.md §7).
    pub fn setCommitProtocol(self: *Database, protocol: CommitProtocol) Error!void {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        if (protocol == self.commitProtocol()) return;
        const reopen = self.reopen orelse return error.Misuse;
        if (reopen.options.read_only) return error.ReadOnly;
        if (sqlite.c.sqlite3_get_autocommit(self.sqlite_db.handle) == 0) return error.ObjectTransactionActive;
        self.kv_statements.deinit();
        self.kv_statements = .{};
        self.idle_statements.deinit();
        self.idle_statements = .{};
        if (sqlite.c.sqlite3_next_stmt(self.sqlite_db.handle, null) != null) return error.Misuse;
        const main_path = sqlite.c.sqlite3_db_filename(self.sqlite_db.handle, "main") orelse return error.Misuse;
        const path = try std.heap.c_allocator.dupeSentinel(u8, std.mem.span(main_path), 0);
        defer std.heap.c_allocator.free(path);

        switch (protocol) {
            .cwal => {
                var schemas: [4][:0]const u8 = undefined;
                const members = memberSchemas(&schemas, self.bound_object_store != null, self.bound_vector_store != null, self.bound_graph_store != null);
                try cwal_set.enable(&self.sqlite_db, members);
            },
            .none => try cwal_set.disable(self.cwal_conn.?, &self.sqlite_db),
        }
        var next = openInternal(path, reopen.options, true, self.extension_registry, reopen.extension_mode) catch |err| {
            // The set changed protocol, so this handle must not write it.
            self.sqlite_db.setQueryOnly(true) catch {};
            return err;
        };
        next.object_compression = self.object_compression;
        next.immediate_begin = self.immediate_begin;
        next.notifications.shared = self.notifications.shared;
        _ = sqlite.c.sqlite3_db_config(self.sqlite_db.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
        self.deinit();
        self.* = next;
    }

    /// Close the underlying SQLite connection.
    pub fn deinit(self: *Database) void {
        self.main_graph_edge_types.deinit();
        self.bound_graph_edge_types.deinit();
        self.kv_statements.deinit();
        self.idle_statements.deinit();
        self.graph_walk_scratch.deinit();
        if (self.cwal_conn) |conn| cwal_set.close(conn, &self.sqlite_db) else self.sqlite_db.deinit();
        deinitNotifications(self.notifications);
    }

    /// Install one process-registered extension into this database.
    ///
    /// The database records extension metadata and extension-owned storage, but
    /// never records executable paths or auto-loads code from the file.
    pub fn installExtension(self: *Database, name: []const u8) Error!void {
        try extension_impl.install(&self.sqlite_db, self.extension_registry, name, validateExtensionLifecycleCore);
    }

    /// Execute one declared forward extension-data path, atomically.
    pub fn upgradeExtension(self: *Database, name: []const u8) Error!void {
        try extension_impl.upgrade(std.heap.c_allocator, &self.sqlite_db, self.extension_registry, name, validateExtensionLifecycleCore);
    }

    /// Explicit plugin repair at the installed data version; no implicit upgrade.
    pub fn rebuildExtension(self: *Database, name: []const u8) Error!void {
        try extension_impl.rebuild(std.heap.c_allocator, &self.sqlite_db, self.extension_registry, name, validateExtensionLifecycleCore);
    }

    /// Return installed extension metadata sorted by extension name.
    pub fn listExtensions(self: *Database, allocator: std.mem.Allocator) Error!ExtensionList {
        return extension_impl.listInstalled(allocator, &self.sqlite_db);
    }

    /// Return the first extension-private SQLite object with no installed
    /// owner, if one exists.
    /// Maintenance diagnostic, not an application-data enumeration API.
    pub fn unknownExtensionStorage(self: *Database, allocator: std.mem.Allocator) Error!?[]u8 {
        return extension_impl.findUnknownPrivateStorage(allocator, &self.sqlite_db);
    }

    /// Return metadata for one installed extension.
    pub fn extensionInfo(self: *Database, allocator: std.mem.Allocator, name: []const u8) Error!ExtensionInfo {
        return extension_impl.loadInfo(allocator, &self.sqlite_db, name);
    }

    /// Run the registered extension's health check hook.
    pub fn checkExtension(self: *Database, name: []const u8) Error!void {
        try extension_impl.check(&self.sqlite_db, self.extension_registry, name);
    }

    /// Register SQL needed by one installed extension before diagnostic checks.
    /// Does not convert an inspection handle into a normally opened connection.
    pub fn registerExtensionSqlForDiagnostics(self: *Database, name: []const u8) Error!void {
        try extension_impl.registerSqlForInstalledExtension(&self.sqlite_db, self.extension_registry, name);
    }

    /// Drop one process-registered extension and its namespaced storage.
    pub fn dropExtension(self: *Database, name: []const u8) Error!void {
        try extension_impl.drop(&self.sqlite_db, self.extension_registry, name, validateExtensionLifecycleCore);
    }

    /// Execute SQL against the underlying SQLite database.
    pub fn exec(self: *Database, sql: [:0]const u8) Error!void {
        try self.sqlite_db.exec(sql);
    }

    /// Prepare SQL against the underlying SQLite database.
    pub fn prepare(self: *Database, sql: [:0]const u8) Error!sqlite.Statement {
        return try self.sqlite_db.prepare(sql);
    }

    /// Start a deferred SQLite transaction and notification delivery scope.
    /// On a pool's writer handle the transaction is immediate.
    pub fn begin(self: *Database) Error!void {
        if (self.immediate_begin) return self.beginImmediate();
        try self.sqlite_db.begin();
        self.notifications.begin() catch |err| {
            self.sqlite_db.rollback() catch {};
            return err;
        };
    }

    /// Start an immediate SQLite transaction and notification delivery scope.
    pub fn beginImmediate(self: *Database) Error!void {
        try self.sqlite_db.beginImmediate();
        self.notifications.begin() catch |err| {
            self.sqlite_db.rollback() catch {};
            return err;
        };
    }

    /// Commit the active transaction, then deliver pending notifications.
    pub fn commit(self: *Database) Error!void {
        try self.sqlite_db.commit();
        self.notifications.commit();
    }

    /// Roll back the active transaction and discard pending notifications.
    pub fn rollback(self: *Database) Error!void {
        try self.sqlite_db.rollback();
        self.notifications.rollback();
    }

    /// Create a named SQLite savepoint on this Zova connection.
    ///
    /// Names use Zova's strict savepoint identifier rule: ASCII, 1-64 bytes,
    /// first byte `[A-Za-z_]`, remaining bytes `[A-Za-z0-9_]`, and no
    /// case-insensitive `_zova_` prefix.
    pub fn savepoint(self: *Database, name: []const u8) Error!void {
        try self.sqlite_db.savepoint(name);
        self.notifications.savepoint(name) catch |err| {
            self.sqlite_db.releaseSavepoint(name) catch {};
            return err;
        };
    }

    /// Roll back changes made after a named SQLite savepoint.
    ///
    /// SQLite keeps the savepoint active after `ROLLBACK TO`; call
    /// `releaseSavepoint` when the checkpoint should be removed.
    pub fn rollbackToSavepoint(self: *Database, name: []const u8) Error!void {
        try self.sqlite_db.rollbackToSavepoint(name);
        self.notifications.rollbackToSavepoint(name);
    }

    /// Release a named SQLite savepoint.
    pub fn releaseSavepoint(self: *Database, name: []const u8) Error!void {
        try self.notifications.prepareReleaseSavepoint(name);
        try self.sqlite_db.releaseSavepoint(name);
        self.notifications.releaseSavepoint(name);
    }

    /// Run a callback inside a named SQLite savepoint.
    ///
    /// The savepoint is released when the callback succeeds. If the callback
    /// returns an error, Zova rolls back to the savepoint, releases it, and then
    /// returns the callback error unless cleanup itself fails.
    pub fn withSavepoint(
        self: *Database,
        name: []const u8,
        context: anytype,
        comptime callback: fn (@TypeOf(context)) Error!void,
    ) Error!void {
        try self.savepoint(name);
        callback(context) catch |callback_err| {
            self.rollbackToSavepoint(name) catch |cleanup_err| return cleanup_err;
            self.releaseSavepoint(name) catch |cleanup_err| return cleanup_err;
            return callback_err;
        };
        try self.releaseSavepoint(name);
    }

    /// Reclaim SQLite free pages with an explicit in-place `VACUUM`.
    ///
    /// Zova never runs `VACUUM` automatically after object or vector deletes.
    /// This method is a thin SQLite wrapper for applications that deliberately
    /// want SQLite to rebuild the database file and potentially shrink it.
    /// On a CWAL set it rebuilds main only, as one single-file commit, and
    /// fails with `ReadOnly` on a reader.
    pub fn vacuum(self: *Database) Error!void {
        const conn = self.cwal_conn orelse return self.exec("vacuum");
        try cwal_set.beginVacuum(conn, false);
        defer cwal_set.endVacuum(conn);
        try self.exec("vacuum");
    }

    /// Subscribe to explicit app notifications on `channel`: those published
    /// on this handle, or on any handle of the same pool.
    pub fn listen(self: *Database, channel: []const u8) Error!NotificationSubscription {
        return try self.notifications.listen(channel);
    }

    /// Queue an explicit app notification for this handle's subscriptions
    /// (every handle's, on a pool handle).
    ///
    /// Outside a Zova transaction helper this is immediately receiveable.
    /// Inside `begin`/`beginImmediate` and savepoints, delivery follows commit,
    /// rollback, and savepoint release semantics.
    pub fn notify(self: *Database, channel: []const u8, payload: []const u8) Error!void {
        try self.notifications.notify(channel, payload);
    }

    /// Create a named graph for application-provided relationship nodes.
    pub fn createGraph(self: *Database, name: []const u8) Error!void {
        self.invalidateActiveGraphEdgeTypes();
        const owns_transaction = try self.beginBoundGraphMutation();
        var committed = false;
        errdefer if (owns_transaction and !committed) self.sqlite_db.rollback() catch {};
        var graphs = self.graphDatabase();
        try graphs.createGraph(name);
        if (self.bound_graph_store != null) try incrementBoundEpoch(&self.sqlite_db, .graph);
        try self.finishBoundGraphMutation(owns_transaction);
        committed = true;
    }

    /// Delete a graph and all of its Zova-owned graph nodes and edges.
    pub fn deleteGraph(self: *Database, name: []const u8) Error!void {
        self.invalidateActiveGraphEdgeTypes();
        const owns_transaction = try self.beginBoundGraphMutation();
        var committed = false;
        errdefer if (owns_transaction and !committed) self.sqlite_db.rollback() catch {};
        var graphs = self.graphDatabase();
        try graphs.deleteGraph(name);
        if (self.bound_graph_store != null) try incrementBoundEpoch(&self.sqlite_db, .graph);
        try self.finishBoundGraphMutation(owns_transaction);
        committed = true;
    }

    /// Return whether a graph exists.
    pub fn hasGraph(self: *Database, name: []const u8) Error!bool {
        var graphs = self.graphDatabase();
        return try graphs.hasGraph(name);
    }

    /// Return owned metadata for one graph.
    pub fn graphInfo(self: *Database, allocator: std.mem.Allocator, name: []const u8) Error!GraphInfo {
        var graphs = self.graphDatabase();
        return try graphs.graphInfo(allocator, name);
    }

    /// List graphs sorted by ascending name.
    pub fn listGraphs(self: *Database, allocator: std.mem.Allocator) Error!GraphList {
        var graphs = self.graphDatabase();
        return try graphs.listGraphs(allocator);
    }

    /// Create or update a graph node.
    pub fn putGraphNode(self: *Database, input: GraphNodeInput) Error!void {
        const owns_transaction = try self.beginBoundGraphMutation();
        var committed = false;
        errdefer if (owns_transaction and !committed) self.sqlite_db.rollback() catch {};
        var graphs = self.graphDatabase();
        try graphs.putGraphNode(input);
        if (self.bound_graph_store != null) try incrementBoundEpoch(&self.sqlite_db, .graph);
        try self.finishBoundGraphMutation(owns_transaction);
        committed = true;
    }

    /// Upsert graph nodes atomically, using a savepoint in a caller transaction.
    pub fn putGraphNodes(self: *Database, inputs: []const GraphNodeInput) Error!void {
        const scope = try self.beginBatchMutation();
        var committed = false;
        errdefer if (!committed) self.rollbackBatchMutation(scope) catch {};
        var graphs = self.graphDatabase();
        try graphs.putGraphNodes(inputs);
        if (self.bound_graph_store != null and inputs.len != 0) try incrementBoundEpoch(&self.sqlite_db, .graph);
        try self.finishBatchMutation(scope);
        committed = true;
    }

    /// Upsert graph nodes atomically and return aligned opaque row keys.
    pub fn putGraphNodesKeyed(self: *Database, inputs: []const GraphNodeInput, out_keys: []i64) Error!void {
        if (out_keys.len != inputs.len) return error.InvalidArgument;
        const scope = try self.beginBatchMutation();
        var finished = false;
        errdefer if (!finished) self.rollbackBatchMutation(scope) catch {};
        var graphs = self.graphDatabase();
        try graphs.putGraphNodesKeyed(inputs, out_keys);
        if (self.bound_graph_store != null and inputs.len != 0) try incrementBoundEpoch(&self.sqlite_db, .graph);
        try self.finishBatchMutation(scope);
        finished = true;
    }

    /// Build one graph atomically in an otherwise empty native graph store.
    pub fn buildFreshGraphKeyed(
        self: *Database,
        graph_name: []const u8,
        nodes: []const FreshGraphNodeInput,
        edges: []const FreshGraphEdgeInput,
        out_node_keys: []i64,
        out_edge_keys: []i64,
    ) Error!void {
        return self.buildFreshGraphKeyedProfiled(graph_name, nodes, edges, out_node_keys, out_edge_keys, null);
    }

    pub fn buildFreshGraphKeyedProfiled(
        self: *Database,
        graph_name: []const u8,
        nodes: []const FreshGraphNodeInput,
        edges: []const FreshGraphEdgeInput,
        out_node_keys: []i64,
        out_edge_keys: []i64,
        profile: ?*FreshGraphBuildProfile,
    ) Error!void {
        self.invalidateActiveGraphEdgeTypes();
        if (out_node_keys.len != nodes.len or out_edge_keys.len != edges.len) return error.InvalidArgument;
        const temporary_node_keys = try std.heap.c_allocator.alloc(i64, nodes.len);
        defer std.heap.c_allocator.free(temporary_node_keys);
        const temporary_edge_keys = try std.heap.c_allocator.alloc(i64, edges.len);
        defer std.heap.c_allocator.free(temporary_edge_keys);
        const scope = try self.beginBatchMutation();
        var finished = false;
        errdefer if (!finished) self.rollbackBatchMutation(scope) catch {};
        var graphs = self.graphDatabase();
        try graphs.buildFreshGraphKeyedProfiled(graph_name, nodes, edges, temporary_node_keys, temporary_edge_keys, profile);
        if (self.bound_graph_store != null) try incrementBoundEpoch(&self.sqlite_db, .graph);
        try self.finishBatchMutation(scope);
        finished = true;
        @memcpy(out_node_keys, temporary_node_keys);
        @memcpy(out_edge_keys, temporary_edge_keys);
    }

    /// Build trusted, final-order graph input atomically without normalization.
    pub fn buildFreshGraphPreparedKeyed(
        self: *Database,
        graph_name: []const u8,
        nodes: []const FreshGraphNodeInput,
        edges: []const FreshGraphEdgeInput,
        out_node_keys: []i64,
        out_edge_keys: []i64,
    ) Error!void {
        return self.buildFreshGraphPreparedKeyedProfiled(graph_name, nodes, edges, out_node_keys, out_edge_keys, null);
    }

    pub fn buildFreshGraphPreparedKeyedProfiled(
        self: *Database,
        graph_name: []const u8,
        nodes: []const FreshGraphNodeInput,
        edges: []const FreshGraphEdgeInput,
        out_node_keys: []i64,
        out_edge_keys: []i64,
        profile: ?*FreshGraphBuildProfile,
    ) Error!void {
        self.invalidateActiveGraphEdgeTypes();
        if (out_node_keys.len != nodes.len or out_edge_keys.len != edges.len) return error.InvalidArgument;
        const temporary_node_keys = try std.heap.c_allocator.alloc(i64, nodes.len);
        defer std.heap.c_allocator.free(temporary_node_keys);
        const temporary_edge_keys = try std.heap.c_allocator.alloc(i64, edges.len);
        defer std.heap.c_allocator.free(temporary_edge_keys);
        const scope = try self.beginBatchMutation();
        var finished = false;
        errdefer if (!finished) self.rollbackBatchMutation(scope) catch {};
        var graphs = self.graphDatabase();
        try graphs.buildFreshGraphPreparedKeyedProfiled(graph_name, nodes, edges, temporary_node_keys, temporary_edge_keys, profile);
        if (self.bound_graph_store != null) try incrementBoundEpoch(&self.sqlite_db, .graph);
        try self.finishBatchMutation(scope);
        finished = true;
        @memcpy(out_node_keys, temporary_node_keys);
        @memcpy(out_edge_keys, temporary_edge_keys);
    }

    /// Return an owned graph node.
    pub fn getGraphNode(self: *Database, allocator: std.mem.Allocator, graph_name: []const u8, node_id: []const u8) Error!GraphNode {
        var graphs = self.graphDatabase();
        return try graphs.getGraphNode(allocator, graph_name, node_id);
    }

    /// Return whether a graph node exists.
    pub fn hasGraphNode(self: *Database, graph_name: []const u8, node_id: []const u8) Error!bool {
        var graphs = self.graphDatabase();
        return try graphs.hasGraphNode(graph_name, node_id);
    }

    /// Delete a graph node and its incident graph edges only.
    pub fn deleteGraphNode(self: *Database, graph_name: []const u8, node_id: []const u8) Error!void {
        const owns_transaction = try self.beginBoundGraphMutation();
        var committed = false;
        errdefer if (owns_transaction and !committed) self.sqlite_db.rollback() catch {};
        var graphs = self.graphDatabase();
        try graphs.deleteGraphNode(graph_name, node_id);
        if (self.bound_graph_store != null) try incrementBoundEpoch(&self.sqlite_db, .graph);
        try self.finishBoundGraphMutation(owns_transaction);
        committed = true;
    }

    /// Delete graph nodes and incident edges atomically, including in caller transactions.
    pub fn deleteGraphNodes(self: *Database, graph_name: []const u8, node_ids: []const []const u8) Error!void {
        const scope = try self.beginBatchMutation();
        var committed = false;
        errdefer if (!committed) self.rollbackBatchMutation(scope) catch {};
        var graphs = self.graphDatabase();
        try graphs.deleteGraphNodes(graph_name, node_ids);
        if (self.bound_graph_store != null and node_ids.len != 0) try incrementBoundEpoch(&self.sqlite_db, .graph);
        try self.finishBatchMutation(scope);
        committed = true;
    }

    /// Create an explicit directed graph edge.
    pub fn putGraphEdge(self: *Database, input: GraphEdgeInput) Error!void {
        self.invalidateActiveGraphEdgeTypes();
        const owns_transaction = try self.beginBoundGraphMutation();
        var committed = false;
        errdefer if (owns_transaction and !committed) self.sqlite_db.rollback() catch {};
        var graphs = self.graphDatabase();
        try graphs.putGraphEdge(input);
        if (self.bound_graph_store != null) try incrementBoundEpoch(&self.sqlite_db, .graph);
        try self.finishBoundGraphMutation(owns_transaction);
        committed = true;
    }

    /// Insert graph edges atomically, using a savepoint in a caller transaction.
    pub fn putGraphEdges(self: *Database, inputs: []const GraphEdgeInput) Error!void {
        self.invalidateActiveGraphEdgeTypes();
        const scope = try self.beginBatchMutation();
        var committed = false;
        errdefer if (!committed) self.rollbackBatchMutation(scope) catch {};
        var graphs = self.graphDatabase();
        try graphs.putGraphEdges(inputs);
        if (self.bound_graph_store != null and inputs.len != 0) try incrementBoundEpoch(&self.sqlite_db, .graph);
        try self.finishBatchMutation(scope);
        committed = true;
    }

    /// Insert graph edges atomically and return aligned opaque row keys.
    pub fn putGraphEdgesKeyed(self: *Database, inputs: []const GraphEdgeInput, out_keys: []i64) Error!void {
        self.invalidateActiveGraphEdgeTypes();
        if (out_keys.len != inputs.len) return error.InvalidArgument;
        const scope = try self.beginBatchMutation();
        var finished = false;
        errdefer if (!finished) self.rollbackBatchMutation(scope) catch {};
        var graphs = self.graphDatabase();
        try graphs.putGraphEdgesKeyed(inputs, out_keys);
        if (self.bound_graph_store != null and inputs.len != 0) try incrementBoundEpoch(&self.sqlite_db, .graph);
        try self.finishBatchMutation(scope);
        finished = true;
    }

    pub fn graphEdgePayloadsGetMany(self: *Database, allocator: std.mem.Allocator, graph_name: []const u8, keys: []const i64) Error!GraphEdgePayloadLookupList {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var graphs = self.graphDatabase();
        return try graphs.graphEdgePayloadsGetMany(allocator, graph_name, keys);
    }

    pub fn replaceGraphEdgePayloads(self: *Database, graph_name: []const u8, replacements: []const GraphEdgePayloadReplacement) Error!void {
        const scope = try self.beginBatchMutation();
        var finished = false;
        errdefer if (!finished) self.rollbackBatchMutation(scope) catch {};
        var graphs = self.graphDatabase();
        try graphs.replaceGraphEdgePayloads(graph_name, replacements);
        if (self.bound_graph_store != null and replacements.len != 0) try incrementBoundEpoch(&self.sqlite_db, .graph);
        try self.finishBatchMutation(scope);
        finished = true;
    }

    /// Return whether an explicit graph edge exists.
    pub fn hasGraphEdge(self: *Database, graph_name: []const u8, from_node_id: []const u8, edge_type: []const u8, to_node_id: []const u8) Error!bool {
        var graphs = self.graphDatabase();
        return try graphs.hasGraphEdge(graph_name, from_node_id, edge_type, to_node_id);
    }

    /// Return an owned explicit graph edge.
    pub fn getGraphEdge(self: *Database, allocator: std.mem.Allocator, graph_name: []const u8, from_node_id: []const u8, edge_type: []const u8, to_node_id: []const u8) Error!GraphEdge {
        var graphs = self.graphDatabase();
        return try graphs.getGraphEdge(allocator, graph_name, from_node_id, edge_type, to_node_id);
    }

    /// Delete an explicit graph edge.
    pub fn deleteGraphEdge(self: *Database, input: GraphEdgeInput) Error!void {
        const owns_transaction = try self.beginBoundGraphMutation();
        var committed = false;
        errdefer if (owns_transaction and !committed) self.sqlite_db.rollback() catch {};
        var graphs = self.graphDatabase();
        try graphs.deleteGraphEdge(input);
        if (self.bound_graph_store != null) try incrementBoundEpoch(&self.sqlite_db, .graph);
        try self.finishBoundGraphMutation(owns_transaction);
        committed = true;
    }

    /// Delete graph edges atomically, using a savepoint in a caller transaction.
    /// Missing endpoints and edges are ignored for replay safety.
    pub fn deleteGraphEdges(self: *Database, inputs: []const GraphEdgeInput) Error!void {
        const scope = try self.beginBatchMutation();
        var committed = false;
        errdefer if (!committed) self.rollbackBatchMutation(scope) catch {};
        var graphs = self.graphDatabase();
        try graphs.deleteGraphEdges(inputs);
        if (self.bound_graph_store != null and inputs.len != 0) try incrementBoundEpoch(&self.sqlite_db, .graph);
        try self.finishBatchMutation(scope);
        committed = true;
    }

    /// Return bounded incoming or outgoing graph neighbors.
    pub fn graphNeighbors(self: *Database, allocator: std.mem.Allocator, options: GraphNeighborsOptions) Error!GraphNeighborList {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var graphs = self.graphDatabase();
        return try graphs.graphNeighbors(allocator, options);
    }

    /// Return bounded incoming or outgoing neighbors with opaque row keys.
    pub fn graphNeighborsKeyed(self: *Database, allocator: std.mem.Allocator, options: GraphNeighborsOptions) Error!GraphKeyedNeighborList {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var graphs = self.graphDatabase();
        return try graphs.graphNeighborsKeyed(allocator, options);
    }

    pub fn graphNodesGetManyKeyed(self: *Database, allocator: std.mem.Allocator, graph_name: []const u8, keys: []const i64) Error!GraphKeyedNodeLookupList {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var graphs = self.graphDatabase();
        return try graphs.graphNodesGetManyKeyed(allocator, graph_name, keys);
    }

    pub fn graphEdgesGetManyKeyed(self: *Database, allocator: std.mem.Allocator, graph_name: []const u8, keys: []const i64) Error!GraphKeyedEdgeLookupList {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var graphs = self.graphDatabase();
        return try graphs.graphEdgesGetManyKeyed(allocator, graph_name, keys);
    }

    /// Count incoming or outgoing graph edges, optionally restricted by type.
    pub fn graphDegree(self: *Database, options: GraphDegreeOptions) Error!u64 {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var graphs = self.graphDatabase();
        return try graphs.graphDegree(options);
    }

    /// Count degrees for opaque node keys while preserving caller order.
    pub fn graphDegreeManyKeyed(
        self: *Database,
        graph_name: []const u8,
        node_keys: []const i64,
        direction: GraphNeighborDirection,
        edge_type: ?[]const u8,
        out_degrees: []u64,
    ) Error!void {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var graphs = self.graphDatabase();
        return try graphs.graphDegreeManyKeyed(graph_name, node_keys, direction, edge_type, out_degrees);
    }

    /// Return independently bounded opaque-key node and edge topology pages.
    pub fn graphScan(self: *Database, allocator: std.mem.Allocator, options: GraphScanOptions) Error!GraphScanResult {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var graphs = self.graphDatabase();
        return try graphs.graphScan(allocator, options);
    }

    /// Return a bounded directed walk from one graph node.
    pub fn graphWalk(self: *Database, allocator: std.mem.Allocator, options: GraphWalkOptions) Error!GraphWalk {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var graphs = self.graphDatabase();
        return try graphs.graphWalk(allocator, options);
    }

    /// Return a bounded incoming or outgoing directed walk from one graph node.
    pub fn graphWalkDirection(self: *Database, allocator: std.mem.Allocator, options: GraphWalkDirectionOptions) Error!GraphWalk {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var graphs = self.graphDatabase();
        return try graphs.graphWalkDirection(allocator, options);
    }

    /// Run an incoming or outgoing graph walk with diagnostic stage metrics.
    pub fn graphWalkDirectionProfiled(
        self: *Database,
        allocator: std.mem.Allocator,
        options: GraphWalkDirectionOptions,
        profile: *GraphWalkScanProfile,
    ) Error!GraphWalk {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var graphs = self.graphDatabase();
        return try graphs.graphWalkDirectionProfiled(allocator, options, profile);
    }

    /// Copy this database to a new `.zova` destination with SQLite's online
    /// backup API.
    ///
    /// The destination must not already exist. When verification is enabled,
    /// Zova opens the copy, runs SQLite `quick_check`, and validates object,
    /// chunk, vector, and graph rows through the public read paths.
    pub fn backupTo(self: *Database, destination_path: [:0]const u8, options: BackupOptions) Error!void {
        try reserveDestinationZovaFile(destination_path);
        errdefer deleteDestinationFile(destination_path);

        {
            // A CWAL set: one read of every member at one commit, held from
            // the main copy through the store copies.
            const read_scope = if (self.cwal_conn != null) try self.beginRead() else false;
            defer self.endRead(read_scope);
            {
                var dest = try sqlite.Database.open(destination_path);
                defer dest.deinit();
                try backupMainDatabaseReporting(&self.sqlite_db, &dest, options.progress, .main);
            }
            try self.inlineBoundStoresIntoDestination(destination_path, options.progress);
        }
        if (self.cwal_conn != null) {
            var dest = try sqlite.Database.open(destination_path);
            defer dest.deinit();
            try clearCommitProtocol(&dest);
        }
        if (options.verify) try verifyOperationalCopyReporting(destination_path, self.extension_registry, options.progress);
    }

    /// Copy this database's main schema and data into a new in-memory database
    /// using SQLite's online backup API.
    ///
    /// The returned database is isolated, volatile, and initialized with the
    /// same connection-local SQL vector/graph helpers and notification wiring
    /// as an opened database.
    fn restoreIntoMemory(self: *Database, registry: ExtensionRegistry) Error!Database {
        var raw = try sqlite.Database.open(":memory:");
        errdefer raw.deinit();
        {
            // See `backupTo`.
            const read_scope = if (self.cwal_conn != null) try self.beginRead() else false;
            defer self.endRead(read_scope);
            try backupMainDatabase(&self.sqlite_db, &raw);
            try @import("vector_maintenance.zig").register(&raw);
            try self.inlineBoundStoresIntoDatabase(&raw, null);
        }
        if (self.cwal_conn != null) try clearCommitProtocol(&raw);
        try enableForeignKeys(&raw);
        try vector_sql.register(&raw);
        try graph_sql.register(&raw);
        try extension_impl.registerSqlForInstalled(&raw, registry);
        const notifications = try initNotifications(&raw);
        errdefer deinitNotifications(notifications);
        return .{ .sqlite_db = raw, .notifications = notifications, .extension_registry = registry };
    }

    /// Write a compact copy to a new `.zova` destination using SQLite
    /// `VACUUM INTO`.
    ///
    /// This is the explicit space-reclaiming copy path. The source database is
    /// not replaced, and the destination must not already exist. The copy uses
    /// `auto_vacuum = incremental`, so `reclaimSpace` works on it. On a CWAL
    /// set the copy is a plain standalone file; it needs the writer, the one
    /// handle no other commit can interleave with, and fails with `ReadOnly`
    /// on a reader.
    pub fn compactTo(self: *Database, destination_path: [:0]const u8, options: CompactOptions) Error!void {
        try ensureDestinationZovaPathAvailable(destination_path);
        errdefer deleteDestinationFile(destination_path);

        // `VACUUM INTO` cannot report pages as it copies: report its start and end.
        const pages = try schemaPageCount(&self.sqlite_db, "main");
        try ProgressCallback.emit(options.progress, .{ .phase = .copy, .member = .main, .done = 0, .total = pages });

        // Format 13 copies are incremental whatever the source's mode, so
        // compaction is the conversion path for older files. SQLite keeps this
        // setting for every later `VACUUM` on this connection, which matches
        // the format-13 creation policy.
        try self.sqlite_db.exec("pragma main.auto_vacuum = incremental");
        var vacuum_stmt = try self.prepare("vacuum into ?");
        defer vacuum_stmt.deinit();

        try vacuum_stmt.bindText(1, destination_path);
        {
            if (self.cwal_conn) |conn| try cwal_set.beginVacuum(conn, true);
            defer if (self.cwal_conn) |conn| cwal_set.endVacuum(conn);
            try vacuum_stmt.expectDone();
        }
        try ProgressCallback.emit(options.progress, .{ .phase = .copy, .member = .main, .done = pages, .total = pages });

        try self.inlineBoundStoresIntoDestination(destination_path, options.progress);
        if (self.cwal_conn != null) {
            var dest = try sqlite.Database.open(destination_path);
            defer dest.deinit();
            try clearCommitProtocol(&dest);
        }
        if (options.verify) try verifyOperationalCopyReporting(destination_path, self.extension_registry, options.progress);
    }

    /// Release free pages back to the filesystem in bounded steps.
    ///
    /// Visits the main database, then each attached bound store. Each step
    /// runs `pragma incremental_vacuum` in its own write transaction of at most
    /// `options.step_pages` pages, so other writers can run between steps and
    /// an interruption keeps the steps already committed. Only members created
    /// with `auto_vacuum = incremental` (every file Zova creates or compacts
    /// from format 13 on) release pages; other members are reported with
    /// `pages_released = 0`, and `compactTo` is the way to convert them. In WAL
    /// mode the file shrinks at the next checkpoint. Fails with
    /// `error.ObjectTransactionActive` inside a caller transaction, because the
    /// call owns its step boundaries.
    pub fn reclaimSpace(self: *Database, options: ReclaimOptions) Error!ReclaimResult {
        if (options.step_pages == 0) return error.InvalidArgument;
        if (sqlite.c.sqlite3_get_autocommit(self.sqlite_db.handle) == 0) return error.ObjectTransactionActive;

        const reclaim = @import("database/reclaim.zig");
        var budget = reclaim.Budget.init(options.max_pages);
        var result: ReclaimResult = .{};
        result.entries[result.count] = try reclaim.reclaimSchema(&self.sqlite_db, "main", .main, options.step_pages, &budget);
        result.count += 1;
        if (self.bound_object_store != null) {
            result.entries[result.count] = try reclaim.reclaimSchema(&self.sqlite_db, bound_object_store_schema_name, .object_store, options.step_pages, &budget);
            result.count += 1;
        }
        if (self.bound_vector_store != null) {
            result.entries[result.count] = try reclaim.reclaimSchema(&self.sqlite_db, bound_vector_store_schema_name, .vector_store, options.step_pages, &budget);
            result.count += 1;
        }
        if (self.bound_graph_store != null) {
            result.entries[result.count] = try reclaim.reclaimSchema(&self.sqlite_db, bound_graph_store_schema_name, .graph_store, options.step_pages, &budget);
            result.count += 1;
        }
        return result;
    }

    /// Switch the journal mode of every member of this set: the main database
    /// and each attached bound store. Either every member ends in `mode`, or
    /// the call restores the members it already switched and fails.
    ///
    /// Only `delete`, `truncate`, `persist` and `wal` are accepted. Leaving WAL
    /// mode needs the only open handle on each file and fails with `Busy`
    /// otherwise. Fails with `ObjectTransactionActive` inside a transaction,
    /// `ReadOnly` on a read-only handle, and `InvalidArgument` for `wal` on an
    /// in-memory database. A CWAL set stays in WAL mode: `wal` changes
    /// nothing, and another mode fails with `Misuse` (switch the commit
    /// protocol back first). Returns the modes now in effect.
    pub fn setJournalMode(self: *Database, mode: JournalMode) Error!JournalModeReport {
        if (!mode.selectable()) return error.InvalidArgument;
        if (sqlite.c.sqlite3_get_autocommit(self.sqlite_db.handle) == 0) return error.ObjectTransactionActive;
        var buffer: [4]journal.Member = undefined;
        const members = self.journalMembers(&buffer);
        for (members) |member| {
            if (sqlite.c.sqlite3_db_readonly(self.sqlite_db.handle, member.schema.ptr) == 1) return error.ReadOnly;
        }
        if (self.cwal_conn) |conn| {
            if (!cwal_set.isWriter(conn)) return error.ReadOnly;
            if (mode != .wal) return error.Misuse;
            return self.journalModes();
        }
        try journal.writeAll(&self.sqlite_db, members, mode);
        return self.journalModes();
    }

    /// Journal mode of every member of this set, in the order the main
    /// database, then each attached object, vector and graph store.
    pub fn journalModes(self: *Database) Error!JournalModeReport {
        var buffer: [4]journal.Member = undefined;
        var report: JournalModeReport = .{};
        for (self.journalMembers(&buffer)) |member| {
            report.entries[report.count] = .{ .member = member.member, .journal_mode = try journal.read(&self.sqlite_db, member.schema) };
            report.count += 1;
        }
        return report;
    }

    /// Run a WAL checkpoint on every member of this set, in `journalModes`
    /// order. Members not in WAL mode report zero frames. A member whose
    /// checkpoint could not finish because another handle held a lock reports
    /// `busy` instead of failing the call. Fails with
    /// `ObjectTransactionActive` inside a transaction.
    pub fn checkpoint(self: *Database, mode: CheckpointMode) Error!CheckpointResult {
        if (sqlite.c.sqlite3_get_autocommit(self.sqlite_db.handle) == 0) return error.ObjectTransactionActive;
        var buffer: [4]journal.Member = undefined;
        var result: CheckpointResult = .{};
        for (self.journalMembers(&buffer)) |member| {
            result.entries[result.count] = try journal.checkpoint(&self.sqlite_db, member, mode);
            result.count += 1;
        }
        return result;
    }

    /// Report whether any member of this set changed since the previous call
    /// on this handle: a commit through this handle, another handle, or
    /// another process. The first call on a handle reports true. Inside a
    /// transaction, commits by others show up after it ends. Each call costs
    /// one `pragma data_version` per member and touches no table.
    pub fn hasChanged(self: *Database) Error!bool {
        var buffer: [4]journal.Member = undefined;
        const members = self.journalMembers(&buffer);
        var versions: [4]u32 = undefined;
        for (members, 0..) |member, index| versions[index] = try self.dataVersion(member.schema);
        const changed = self.change_member_count != members.len or
            !std.mem.eql(u32, self.change_versions[0..members.len], versions[0..members.len]);
        @memcpy(self.change_versions[0..members.len], versions[0..members.len]);
        self.change_member_count = @intCast(members.len);
        return changed;
    }

    /// The pager's data version of one member. It changes on commits by
    /// this connection and by others, but the pager notices another
    /// connection's commit only when a read transaction starts, so the
    /// pragma runs first to start one.
    fn dataVersion(self: *Database, schema: [:0]const u8) Error!u32 {
        var sql_buffer: [64]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&sql_buffer, "pragma {s}.data_version", .{schema}, 0) catch return error.InvalidArgument;
        try self.sqlite_db.exec(sql);
        var data_version: c_uint = 0;
        const rc = sqlite.c.sqlite3_file_control(self.sqlite_db.handle, schema.ptr, sqlite.c.SQLITE_FCNTL_DATA_VERSION, &data_version);
        if (rc != sqlite.c.SQLITE_OK) return error.SqliteError;
        return data_version;
    }

    fn journalMembers(self: *const Database, buffer: *[4]journal.Member) []const journal.Member {
        var count: usize = 0;
        buffer[count] = .{ .member = .main, .schema = "main" };
        count += 1;
        if (self.bound_object_store != null) {
            buffer[count] = .{ .member = .object_store, .schema = bound_object_store_schema_name };
            count += 1;
        }
        if (self.bound_vector_store != null) {
            buffer[count] = .{ .member = .vector_store, .schema = bound_vector_store_schema_name };
            count += 1;
        }
        if (self.bound_graph_store != null) {
            buffer[count] = .{ .member = .graph_store, .schema = bound_graph_store_schema_name };
            count += 1;
        }
        return buffer[0..count];
    }

    /// Set SQLite's busy timeout in milliseconds for this connection.
    ///
    /// Passing 0 clears the busy handler.
    pub fn setBusyTimeout(self: *Database, milliseconds: u32) Error!void {
        try self.sqlite_db.setBusyTimeout(milliseconds);
    }

    /// Rowid from the most recent successful INSERT on this connection.
    pub fn lastInsertRowid(self: *Database) i64 {
        return self.sqlite_db.lastInsertRowId();
    }

    /// Number of rows modified by the most recent INSERT, UPDATE, or DELETE.
    pub fn changes(self: *Database) i64 {
        return self.sqlite_db.changes();
    }

    /// Total number of rows modified by INSERT, UPDATE, or DELETE on this connection.
    pub fn totalChanges(self: *Database) i64 {
        return self.sqlite_db.totalChanges();
    }

    /// Current SQLite error message for the underlying connection.
    pub fn errorMessage(self: *Database) []const u8 {
        return self.sqlite_db.errorMessage();
    }

    pub fn bindGraphStore(self: *Database, path: [:0]const u8) Error!void {
        self.bound_graph_edge_types.clear();
        return self.bindStore(.graph, path);
    }

    /// Move existing single-file graph storage into a new bound graph store.
    pub fn splitGraphStore(self: *Database, store_path: [:0]const u8) Error!SplitGraphStoreResult {
        self.main_graph_edge_types.clear();
        self.bound_graph_edge_types.clear();
        return self.splitStore(.graph, store_path);
    }

    pub fn boundGraphStore(self: *Database, allocator: std.mem.Allocator) Error!?BoundGraphStoreInfo {
        return try loadBoundGraphStoreInfo(allocator, &self.sqlite_db);
    }

    pub fn unbindGraphStore(self: *Database) Error!void {
        self.bound_graph_edge_types.clear();
        return self.unbindStore(.graph);
    }

    /// Set this main database's optional external object-store binding.
    ///
    /// Single-file object storage remains the default until this method is
    /// called. If a binding already exists, this safely replaces it after the
    /// new store has been attached and validated.
    pub fn bindObjectStore(self: *Database, path: [:0]const u8) Error!void {
        return self.bindStore(.object, path);
    }

    /// Move existing single-file object storage into a new bound object store.
    ///
    /// User SQL tables remain in the main database. The destination must not
    /// already exist, and the main database must not already have an object
    /// store binding.
    pub fn splitObjectStore(self: *Database, store_path: [:0]const u8) Error!SplitObjectStoreResult {
        return self.splitStore(.object, store_path);
    }

    /// Return information about the optional bound object store, if present.
    pub fn boundObjectStore(self: *Database, allocator: std.mem.Allocator) Error!?BoundObjectStoreInfo {
        return try loadBoundObjectStoreInfo(allocator, &self.sqlite_db);
    }

    /// Remove the optional object-store binding from this main database.
    ///
    /// This never deletes or mutates the object store file itself.
    pub fn unbindObjectStore(self: *Database) Error!void {
        return self.unbindStore(.object);
    }

    /// Set this main database's optional external vector-store binding.
    ///
    /// Single-file vector storage remains the default until this method is
    /// called. If a binding already exists, this safely replaces it after the
    /// new store has been attached and validated.
    pub fn bindVectorStore(self: *Database, path: [:0]const u8) Error!void {
        return self.bindStore(.vector, path);
    }

    /// Move existing single-file vector storage into a new bound vector store.
    ///
    /// User SQL tables remain in the main database. The destination must not
    /// already exist, and the main database must not already have a vector
    /// store binding.
    pub fn splitVectorStore(self: *Database, store_path: [:0]const u8) Error!SplitVectorStoreResult {
        return self.splitStore(.vector, store_path);
    }

    /// Return information about the optional bound vector store, if present.
    pub fn boundVectorStore(self: *Database, allocator: std.mem.Allocator) Error!?BoundVectorStoreInfo {
        return try loadBoundVectorStoreInfo(allocator, &self.sqlite_db);
    }

    /// Remove the optional vector-store binding from this main database.
    ///
    /// This never deletes or mutates the vector store file itself.
    pub fn unbindVectorStore(self: *Database) Error!void {
        return self.unbindStore(.vector);
    }

    /// Select the compression for object chunks this handle writes from now
    /// on: `putObject`, object writers created afterwards, and
    /// `putObjectChunk`. With `.lz4`, a chunk is stored as an LZ4 block only
    /// when that is smaller. Object and chunk ids, manifests, sizes and
    /// deduplication do not change, and reads decode every stored encoding
    /// whatever this setting is. The setting belongs to this handle and is
    /// not persisted; the default is `.none`.
    pub fn setObjectCompression(self: *Database, compression: ObjectCompression) void {
        self.object_compression = compression;
    }

    /// Return the compression selected by `setObjectCompression`.
    pub fn objectCompression(self: *const Database) ObjectCompression {
        return self.object_compression;
    }

    /// Create an incremental object writer for this database connection.
    pub fn objectWriter(self: *Database, allocator: std.mem.Allocator) Error!ObjectWriter {
        var objects = self.objectDatabase();
        return .{
            .inner = try objects.objectWriter(allocator),
            .sqlite_db = &self.sqlite_db,
            .bound = self.bound_object_store != null,
        };
    }

    /// Create an object writer using an explicitly selected storage profile.
    /// The streaming profile is accepted by this facade once the selected
    /// object store supports the fixed-1MiB representation.
    pub fn objectWriterWithOptions(self: *Database, allocator: std.mem.Allocator, options: ObjectPutOptions) Error!ObjectWriter {
        var objects = self.objectDatabase();
        return .{
            .inner = try objects.objectWriterWithOptions(allocator, options),
            .sqlite_db = &self.sqlite_db,
            .bound = self.bound_object_store != null,
        };
    }

    /// Open a sequential reader over one stored object and pin its snapshot.
    pub fn objectReader(self: *Database, id: ObjectId) Error!ObjectReader {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var objects = self.objectDatabase();
        return .{ .inner = try objects.objectReader(id) };
    }

    /// Open a seekable, verified reader over one stored object. It pins no
    /// snapshot between calls and must not outlive this database.
    pub fn objectSeekableReader(self: *Database, allocator: std.mem.Allocator, id: ObjectId) Error!ObjectSeekableReader {
        var objects = self.objectDatabase();
        return objects.objectSeekableReader(allocator, id);
    }

    /// Create a native vector collection.
    pub fn createVectorCollection(
        self: *Database,
        name: []const u8,
        options: VectorCollectionOptions,
    ) Error!void {
        const scope = try self.beginBoundVectorMutation();
        var committed = false;
        errdefer if (!committed) self.rollbackBoundVectorMutation(scope) catch {};

        var vectors = self.vectorDatabase();
        try vectors.createVectorCollection(name, options);
        if (self.bound_vector_store != null) try incrementBoundEpoch(&self.sqlite_db, .vector);
        try self.finishBoundVectorMutation(scope);
        committed = true;
    }

    /// Return whether a valid vector collection exists.
    pub fn hasVectorCollection(self: *Database, name: []const u8) Error!bool {
        var vectors = self.vectorDatabase();
        return vectors.hasVectorCollection(name);
    }

    /// Return owned metadata for one existing vector collection.
    pub fn vectorCollectionInfo(
        self: *Database,
        allocator: std.mem.Allocator,
        name: []const u8,
    ) Error!VectorCollectionInfo {
        var vectors = self.vectorDatabase();
        return vectors.vectorCollectionInfo(allocator, name);
    }

    /// List all vector collections sorted by ascending name.
    pub fn listVectorCollections(
        self: *Database,
        allocator: std.mem.Allocator,
    ) Error!VectorCollectionList {
        var vectors = self.vectorDatabase();
        return vectors.listVectorCollections(allocator);
    }

    /// Store or replace one vector row in a collection.
    pub fn putVector(
        self: *Database,
        collection_name: []const u8,
        vector_id: []const u8,
        values: VectorValuesConst,
    ) Error!void {
        const scope = try self.beginBoundVectorMutation();
        var committed = false;
        errdefer if (!committed) self.rollbackBoundVectorMutation(scope) catch {};

        var vectors = self.vectorDatabase();
        try vectors.putVector(collection_name, vector_id, values);
        if (self.bound_vector_store != null) try incrementBoundEpoch(&self.sqlite_db, .vector);
        try self.finishBoundVectorMutation(scope);
        committed = true;
    }

    /// Store or replace vector rows atomically, including in caller transactions.
    pub fn putVectors(
        self: *Database,
        collection_name: []const u8,
        inputs: []const VectorInput,
    ) Error!void {
        try @import("extension_operations.zig").requireSourceIdle(&self.sqlite_db);
        const scope = try self.beginBatchMutation();
        var committed = false;
        errdefer if (!committed) self.rollbackBatchMutation(scope) catch {};

        var vectors = self.vectorDatabase();
        try vectors.putVectors(collection_name, inputs);
        if (self.bound_vector_store != null and inputs.len != 0) try incrementBoundEpoch(&self.sqlite_db, .vector);
        try self.finishBatchMutation(scope);
        committed = true;
    }

    /// Load one vector row into owned memory.
    pub fn getVector(
        self: *Database,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        vector_id: []const u8,
    ) Error!Vector {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var vectors = self.vectorDatabase();
        return vectors.getVector(allocator, collection_name, vector_id);
    }

    /// Return whether a vector id exists in an existing collection.
    pub fn hasVector(
        self: *Database,
        collection_name: []const u8,
        vector_id: []const u8,
    ) Error!bool {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var vectors = self.vectorDatabase();
        return vectors.hasVector(collection_name, vector_id);
    }

    /// Delete one vector row from an existing collection.
    pub fn deleteVector(
        self: *Database,
        collection_name: []const u8,
        vector_id: []const u8,
    ) Error!void {
        const scope = try self.beginBoundVectorMutation();
        var committed = false;
        errdefer if (!committed) self.rollbackBoundVectorMutation(scope) catch {};

        var vectors = self.vectorDatabase();
        try vectors.deleteVector(collection_name, vector_id);
        if (self.bound_vector_store != null) try incrementBoundEpoch(&self.sqlite_db, .vector);
        try self.finishBoundVectorMutation(scope);
        committed = true;
    }

    /// Delete vector rows atomically, including in caller transactions.
    /// Missing and duplicate ids are ignored.
    pub fn deleteVectors(
        self: *Database,
        collection_name: []const u8,
        vector_ids: []const []const u8,
    ) Error!void {
        try @import("extension_operations.zig").requireSourceIdle(&self.sqlite_db);
        const scope = try self.beginBatchMutation();
        var committed = false;
        errdefer if (!committed) self.rollbackBatchMutation(scope) catch {};

        var vectors = self.vectorDatabase();
        try vectors.deleteVectors(collection_name, vector_ids);
        if (self.bound_vector_store != null and vector_ids.len != 0) try incrementBoundEpoch(&self.sqlite_db, .vector);
        try self.finishBatchMutation(scope);
        committed = true;
    }

    /// Delete a vector collection and all private vector rows in it.
    pub fn deleteVectorCollection(self: *Database, name: []const u8) Error!void {
        const scope = try self.beginBoundVectorMutation();
        var committed = false;
        errdefer if (!committed) self.rollbackBoundVectorMutation(scope) catch {};

        var vectors = self.vectorDatabase();
        try vectors.deleteVectorCollection(name);
        if (self.bound_vector_store != null) try incrementBoundEpoch(&self.sqlite_db, .vector);
        try self.finishBoundVectorMutation(scope);
        committed = true;
    }

    /// Search one vector collection with an exact flat scan.
    pub fn searchVectors(
        self: *Database,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        query: VectorValuesConst,
        limit: usize,
    ) Error!VectorSearchResults {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var vectors = self.vectorDatabase();
        return vectors.searchVectors(allocator, collection_name, query, limit);
    }

    /// Search a raw-i8 cosine collection against multiple queries.
    pub fn searchMultiI8Cosine(
        self: *Database,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        options: MultiI8CosineSearchOptions,
        limit: usize,
    ) Error!VectorSearchResults {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var vectors = self.vectorDatabase();
        return vectors.searchMultiI8Cosine(allocator, collection_name, options, limit);
    }

    /// Search one vector collection with an exact flat scan and distance cap.
    pub fn searchVectorsWithin(
        self: *Database,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        query: VectorValuesConst,
        max_distance: f64,
        limit: usize,
    ) Error!VectorSearchResults {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var vectors = self.vectorDatabase();
        return vectors.searchVectorsWithin(allocator, collection_name, query, max_distance, limit);
    }

    /// Search one vector collection over a caller-supplied candidate id set.
    pub fn searchVectorsIn(
        self: *Database,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        query: VectorValuesConst,
        candidate_ids: []const []const u8,
        limit: usize,
    ) Error!VectorSearchResults {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var vectors = self.vectorDatabase();
        return vectors.searchVectorsIn(allocator, collection_name, query, candidate_ids, limit);
    }

    /// Search one vector collection over candidates with an inclusive distance cap.
    pub fn searchVectorsInWithin(
        self: *Database,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        query: VectorValuesConst,
        candidate_ids: []const []const u8,
        max_distance: f64,
        limit: usize,
    ) Error!VectorSearchResults {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var vectors = self.vectorDatabase();
        return vectors.searchVectorsInWithin(allocator, collection_name, query, candidate_ids, max_distance, limit);
    }

    /// Search one vector collection using an existing vector as the query.
    pub fn searchVectorsById(
        self: *Database,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        source_vector_id: []const u8,
        limit: usize,
    ) Error!VectorSearchResults {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var vectors = self.vectorDatabase();
        return vectors.searchVectorsById(allocator, collection_name, source_vector_id, limit);
    }

    /// Search candidates using an existing vector as the query.
    pub fn searchVectorsByIdIn(
        self: *Database,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        source_vector_id: []const u8,
        candidate_ids: []const []const u8,
        limit: usize,
    ) Error!VectorSearchResults {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var vectors = self.vectorDatabase();
        return vectors.searchVectorsByIdIn(allocator, collection_name, source_vector_id, candidate_ids, limit);
    }

    /// Search by existing vector id with an inclusive distance cap.
    pub fn searchVectorsByIdWithin(
        self: *Database,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        source_vector_id: []const u8,
        max_distance: f64,
        limit: usize,
    ) Error!VectorSearchResults {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var vectors = self.vectorDatabase();
        return vectors.searchVectorsByIdWithin(allocator, collection_name, source_vector_id, max_distance, limit);
    }

    /// Search candidates by existing vector id with an inclusive distance cap.
    pub fn searchVectorsByIdInWithin(
        self: *Database,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        source_vector_id: []const u8,
        candidate_ids: []const []const u8,
        max_distance: f64,
        limit: usize,
    ) Error!VectorSearchResults {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var vectors = self.vectorDatabase();
        return vectors.searchVectorsByIdInWithin(allocator, collection_name, source_vector_id, candidate_ids, max_distance, limit);
    }

    /// Store raw bytes as a content-addressed Zova object.
    ///
    /// The put is operation-atomic and joins an active caller transaction
    /// through an internal savepoint without committing it, so a SQL row
    /// referencing the returned id can be written in the same caller
    /// transaction.
    pub fn putObject(self: *Database, bytes: []const u8) Error!ObjectId {
        if (self.bound_object_store == null) {
            var objects = self.objectDatabase();
            return objects.putObject(bytes);
        }

        const id = objectId(bytes);
        const existed = try self.hasObject(id);
        const scope = try self.beginBoundObjectMutation();
        var committed = false;
        errdefer if (!committed) self.rollbackBoundObjectMutation(scope) catch {};

        var objects = self.objectDatabase();
        const result = try objects.putObject(bytes);
        if (!existed) try incrementBoundEpoch(&self.sqlite_db, .object);
        try self.finishBoundObjectMutation(scope);
        committed = true;
        return result;
    }

    /// Store raw bytes using an explicitly selected storage profile.
    pub fn putObjectWithOptions(self: *Database, bytes: []const u8, options: ObjectPutOptions) Error!ObjectId {
        if (self.bound_object_store == null) {
            var objects = self.objectDatabase();
            return objects.putObjectWithOptions(bytes, options);
        }

        const id = objectId(bytes);
        const existed = try self.hasObject(id);
        const scope = try self.beginBoundObjectMutation();
        var committed = false;
        errdefer if (!committed) self.rollbackBoundObjectMutation(scope) catch {};

        var objects = self.objectDatabase();
        const result = try objects.putObjectWithOptions(bytes, options);
        if (!existed) try incrementBoundEpoch(&self.sqlite_db, .object);
        try self.finishBoundObjectMutation(scope);
        committed = true;
        return result;
    }

    /// Load and verify an object by id.
    pub fn getObject(self: *Database, allocator: std.mem.Allocator, id: ObjectId) Error!Object {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var objects = self.objectDatabase();
        return objects.getObject(allocator, id);
    }

    /// Read a byte range from a logical object into a caller-provided buffer.
    pub fn readObjectRange(self: *Database, id: ObjectId, offset: u64, buffer: []u8) Error!usize {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var objects = self.objectDatabase();
        return objects.readObjectRange(id, offset, buffer);
    }

    /// Return the public manifest for one object.
    pub fn objectManifest(self: *Database, allocator: std.mem.Allocator, id: ObjectId) Error!ObjectManifest {
        const read_scope = try self.beginRead();
        defer self.endRead(read_scope);
        var objects = self.objectDatabase();
        return objects.objectManifest(allocator, id);
    }

    /// Return whether a stored chunk hash exists.
    pub fn hasObjectChunk(self: *Database, hash: ObjectChunkId) Error!bool {
        var objects = self.objectDatabase();
        return objects.hasObjectChunk(hash);
    }

    /// Store one verified loose object chunk.
    pub fn putObjectChunk(self: *Database, expected_hash: ObjectChunkId, bytes: []const u8) Error!void {
        const existed = if (self.bound_object_store != null) try self.hasObjectChunk(expected_hash) else false;
        const scope = try self.beginBoundObjectMutation();
        var committed = false;
        errdefer if (!committed) self.rollbackBoundObjectMutation(scope) catch {};

        var objects = self.objectDatabase();
        try objects.putObjectChunk(expected_hash, bytes);
        if (self.bound_object_store != null and !existed) try incrementBoundEpoch(&self.sqlite_db, .object);
        try self.finishBoundObjectMutation(scope);
        committed = true;
    }

    /// Store one verified loose chunk using an explicitly selected profile.
    pub fn putObjectChunkWithOptions(
        self: *Database,
        expected_hash: ObjectChunkId,
        bytes: []const u8,
        options: ObjectPutOptions,
    ) Error!void {
        const existed = if (self.bound_object_store != null) try self.hasObjectChunk(expected_hash) else false;
        const scope = try self.beginBoundObjectMutation();
        var committed = false;
        errdefer if (!committed) self.rollbackBoundObjectMutation(scope) catch {};

        var objects = self.objectDatabase();
        try objects.putObjectChunkWithOptions(expected_hash, bytes, options);
        if (self.bound_object_store != null and !existed) try incrementBoundEpoch(&self.sqlite_db, .object);
        try self.finishBoundObjectMutation(scope);
        committed = true;
    }

    /// Assemble a complete object from already-verified chunks.
    pub fn assembleObjectFromChunks(
        self: *Database,
        id: ObjectId,
        size_bytes: u64,
        chunks: []const ObjectChunk,
    ) Error!void {
        const scope = try self.beginBoundObjectMutation();
        var committed = false;
        errdefer if (!committed) self.rollbackBoundObjectMutation(scope) catch {};

        var objects = self.objectDatabase();
        try objects.assembleObjectFromChunks(id, size_bytes, chunks);
        if (self.bound_object_store != null) try incrementBoundEpoch(&self.sqlite_db, .object);
        try self.finishBoundObjectMutation(scope);
        committed = true;
    }

    /// Assemble an object using an explicitly selected storage profile.
    pub fn assembleObjectFromChunksWithOptions(
        self: *Database,
        id: ObjectId,
        size_bytes: u64,
        chunks: []const ObjectChunk,
        options: ObjectPutOptions,
    ) Error!void {
        const scope = try self.beginBoundObjectMutation();
        var committed = false;
        errdefer if (!committed) self.rollbackBoundObjectMutation(scope) catch {};

        var objects = self.objectDatabase();
        try objects.assembleObjectFromChunksWithOptions(id, size_bytes, chunks, options);
        if (self.bound_object_store != null) try incrementBoundEpoch(&self.sqlite_db, .object);
        try self.finishBoundObjectMutation(scope);
        committed = true;
    }

    /// Delete one unreferenced loose chunk if possible.
    pub fn deleteObjectChunk(self: *Database, hash: ObjectChunkId) Error!bool {
        const scope = try self.beginBoundObjectMutation();
        var committed = false;
        errdefer if (!committed) self.rollbackBoundObjectMutation(scope) catch {};

        var objects = self.objectDatabase();
        const deleted = try objects.deleteObjectChunk(hash);
        if (self.bound_object_store != null and deleted) try incrementBoundEpoch(&self.sqlite_db, .object);
        try self.finishBoundObjectMutation(scope);
        committed = true;
        return deleted;
    }

    /// Load and verify one chunk by hash.
    pub fn getObjectChunk(
        self: *Database,
        allocator: std.mem.Allocator,
        hash: ObjectChunkId,
    ) Error!ObjectChunkData {
        var objects = self.objectDatabase();
        return objects.getObjectChunk(allocator, hash);
    }

    /// Return whether an object id exists without loading object bytes.
    pub fn hasObject(self: *Database, id: ObjectId) Error!bool {
        var objects = self.objectDatabase();
        return objects.hasObject(id);
    }

    /// Return the original full object byte length.
    pub fn objectSize(self: *Database, id: ObjectId) Error!u64 {
        var objects = self.objectDatabase();
        return objects.objectSize(id);
    }

    /// Return the number of FastCDC chunks in the object manifest.
    pub fn objectChunkCount(self: *Database, id: ObjectId) Error!u64 {
        var objects = self.objectDatabase();
        return objects.objectChunkCount(id);
    }

    /// Delete one Zova object and garbage-collect its unreferenced chunks.
    pub fn deleteObject(self: *Database, id: ObjectId) Error!void {
        const scope = try self.beginBoundObjectMutation();
        var committed = false;
        errdefer if (!committed) self.rollbackBoundObjectMutation(scope) catch {};

        var objects = self.objectDatabase();
        try objects.deleteObject(id);
        if (self.bound_object_store != null) try incrementBoundEpoch(&self.sqlite_db, .object);
        try self.finishBoundObjectMutation(scope);
        committed = true;
    }

    /// Load one transactional key-value entry.
    ///
    /// Missing keys return `found = false`, not an error. Byte comparison is
    /// exact; no text normalization or implicit encoding is applied. The
    /// returned value is caller-owned when `found` is true.
    pub fn kvGet(self: *Database, allocator: std.mem.Allocator, namespace: []const u8, key: []const u8) Error!kv_impl.GetResult {
        var kv = self.kvDatabase();
        return kv.get(allocator, namespace, key);
    }

    /// Load many transactional key-value entries.
    ///
    /// Results align with the input key order and preserve duplicate keys
    /// exactly. Missing keys return `found = false`.
    pub fn kvGetMany(self: *Database, allocator: std.mem.Allocator, namespace: []const u8, keys: []const []const u8) Error![]kv_impl.GetResult {
        // One key is one statement, which already reads one committed state.
        const read_scope = keys.len > 1 and try self.beginRead();
        defer self.endRead(read_scope);
        var kv = self.kvDatabase();
        return kv.getMany(allocator, namespace, keys);
    }

    /// Insert or replace one transactional key-value entry.
    pub fn kvPut(self: *Database, namespace: []const u8, key: []const u8, value: []const u8) Error!void {
        var kv = self.kvDatabase();
        return kv.put(namespace, key, value);
    }

    /// Insert or replace many transactional key-value entries atomically.
    ///
    /// The whole batch validates before any mutation and either commits
    /// together or rolls back together. Empty batches succeed.
    pub fn kvPutMany(self: *Database, namespace: []const u8, entries: []const kv_impl.PutEntry) Error!void {
        var kv = self.kvDatabase();
        return kv.putMany(namespace, entries);
    }

    /// Delete one transactional key-value entry.
    ///
    /// Missing keys are ignored for replay safety.
    pub fn kvDelete(self: *Database, namespace: []const u8, key: []const u8) Error!void {
        var kv = self.kvDatabase();
        return kv.delete(namespace, key);
    }

    /// Delete many transactional key-value entries atomically.
    ///
    /// Missing keys are ignored. Empty batches succeed.
    pub fn kvDeleteMany(self: *Database, namespace: []const u8, keys: []const []const u8) Error!void {
        var kv = self.kvDatabase();
        return kv.deleteMany(namespace, keys);
    }

    /// Return the number of entries in one transactional key-value namespace.
    pub fn kvCount(self: *Database, namespace: []const u8) Error!u64 {
        var kv = self.kvDatabase();
        return kv.count(namespace);
    }

    /// Delete every entry in one transactional key-value namespace.
    pub fn kvClearNamespace(self: *Database, namespace: []const u8) Error!void {
        var kv = self.kvDatabase();
        return kv.clearNamespace(namespace);
    }

    /// Return one page of a transactional key-value namespace in ascending
    /// key byte order. See `KvScanOptions` for bounds and continuation.
    pub fn kvScan(self: *Database, allocator: std.mem.Allocator, namespace: []const u8, options: kv_impl.ScanOptions) Error!kv_impl.ScanResult {
        var kv = self.kvDatabase();
        return kv.scan(allocator, namespace, options);
    }

    /// Insert one transactional key-value entry only when its key is absent.
    /// Returns whether the entry was written.
    pub fn kvPutIfAbsent(self: *Database, namespace: []const u8, key: []const u8, value: []const u8) Error!bool {
        var kv = self.kvDatabase();
        return kv.putIfAbsent(namespace, key, value);
    }

    /// Replace one transactional key-value entry only when its current value
    /// equals `expected` byte for byte. Returns whether the entry was written.
    pub fn kvCompareAndPut(self: *Database, namespace: []const u8, key: []const u8, expected: []const u8, value: []const u8) Error!bool {
        var kv = self.kvDatabase();
        return kv.compareAndPut(namespace, key, expected, value);
    }

    /// Delete one transactional key-value entry only when its current value
    /// equals `expected` byte for byte. Returns whether the entry was deleted.
    pub fn kvCompareAndDelete(self: *Database, namespace: []const u8, key: []const u8, expected: []const u8) Error!bool {
        var kv = self.kvDatabase();
        return kv.compareAndDelete(namespace, key, expected);
    }

    fn kvDatabase(self: *Database) kv_impl.Database {
        return .{ .sqlite_db = &self.sqlite_db, .statement_cache = &self.kv_statements };
    }

    fn beginBoundObjectMutation(self: *Database) Error!?BatchMutationScope {
        if (self.bound_object_store == null) return null;
        return try self.beginBatchMutation();
    }

    fn finishBoundObjectMutation(self: *Database, scope: ?BatchMutationScope) Error!void {
        if (scope) |s| try self.finishBatchMutation(s);
    }

    fn rollbackBoundObjectMutation(self: *Database, scope: ?BatchMutationScope) Error!void {
        if (scope) |s| try self.rollbackBatchMutation(s);
    }

    fn objectDatabase(self: *Database) object_impl.Database {
        const bound = self.bound_object_store != null;
        return .{
            .sqlite_db = &self.sqlite_db,
            .storage_schema = if (bound) .object_store else .main,
            // Synchronous object mutations always join an active caller
            // transaction through an internal savepoint. The streaming writer
            // keeps its main-store rejection and is allowed inside caller
            // transactions only for an attached bound object store.
            .allow_active_transactions = bound,
            .statement_cache = &self.idle_statements,
            .compression = self.object_compression,
            .raw_chunk_table = self.raw_chunk_table,
        };
    }

    fn beginBoundVectorMutation(self: *Database) Error!?BatchMutationScope {
        try @import("extension_operations.zig").requireSourceIdle(&self.sqlite_db);
        if (self.bound_vector_store == null) return null;
        return try self.beginBatchMutation();
    }

    fn finishBoundVectorMutation(self: *Database, scope: ?BatchMutationScope) Error!void {
        if (scope) |s| try self.finishBatchMutation(s);
    }

    fn rollbackBoundVectorMutation(self: *Database, scope: ?BatchMutationScope) Error!void {
        if (scope) |s| try self.rollbackBatchMutation(s);
    }

    fn beginBoundGraphMutation(self: *Database) Error!bool {
        try @import("extension_operations.zig").requireSourceIdle(&self.sqlite_db);
        if (self.bound_graph_store == null or hasActiveTransaction(&self.sqlite_db)) return false;
        try self.sqlite_db.beginImmediate();
        return true;
    }

    /// Start an internal read transaction for a public read that issues more
    /// than one statement, so every statement sees the same committed state
    /// even while other handles commit (#259). Inside a caller transaction, or
    /// while an open statement already holds this connection's snapshot, the
    /// read joins that view and this returns false.
    fn beginRead(self: *Database) Error!bool {
        if (hasActiveTransaction(&self.sqlite_db)) return false;
        try self.sqlite_db.begin();
        return true;
    }

    /// End a read started by `beginRead`. The transaction only read, so a
    /// failed commit loses nothing and falls back to a rollback.
    fn endRead(self: *Database, owns_transaction: bool) void {
        if (!owns_transaction) return;
        self.sqlite_db.commit() catch self.sqlite_db.rollback() catch {};
    }

    fn beginBatchMutation(self: *Database) Error!BatchMutationScope {
        if (hasActiveTransaction(&self.sqlite_db)) {
            try self.sqlite_db.savepoint(batch_mutation_savepoint);
            return .savepoint;
        }
        try self.sqlite_db.beginImmediate();
        return .transaction;
    }

    fn finishBatchMutation(self: *Database, scope: BatchMutationScope) Error!void {
        switch (scope) {
            .transaction => try self.sqlite_db.commit(),
            .savepoint => try self.sqlite_db.releaseSavepoint(batch_mutation_savepoint),
        }
    }

    fn rollbackBatchMutation(self: *Database, scope: BatchMutationScope) Error!void {
        switch (scope) {
            .transaction => try self.sqlite_db.rollback(),
            .savepoint => {
                try self.sqlite_db.rollbackToSavepoint(batch_mutation_savepoint);
                try self.sqlite_db.releaseSavepoint(batch_mutation_savepoint);
            },
        }
    }

    fn finishBoundGraphMutation(self: *Database, owns_transaction: bool) Error!void {
        if (owns_transaction) try self.sqlite_db.commit();
    }

    fn vectorDatabase(self: *Database) vector_impl.Database {
        return .{
            .sqlite_db = &self.sqlite_db,
            .storage_schema = if (self.bound_vector_store != null) .vector_store else .main,
            .statement_cache = &self.idle_statements,
        };
    }

    fn graphDatabase(self: *Database) graph_impl.Database {
        return .{
            .sqlite_db = &self.sqlite_db,
            .storage_schema = if (self.bound_graph_store != null) .graph_store else .main,
            .edge_type_cache = if (self.bound_graph_store != null) &self.bound_graph_edge_types else &self.main_graph_edge_types,
            .statement_cache = &self.idle_statements,
            .walk_scratch = &self.graph_walk_scratch,
        };
    }

    fn invalidateActiveGraphEdgeTypes(self: *Database) void {
        if (self.bound_graph_store != null) self.bound_graph_edge_types.clear() else self.main_graph_edge_types.clear();
    }

    fn rejectBoundStoreManagementInsideMainTransaction(self: *Database) Error!void {
        if (hasActiveTransaction(&self.sqlite_db)) {
            return error.ObjectTransactionActive;
        }
    }

    /// A copy of a CWAL set holds every store inline, so it is a plain
    /// standalone file: clear the flag and the markers it copied from main.
    fn clearCommitProtocol(copy: *sqlite.Database) Error!void {
        try copy.exec("pragma main.application_id = 0");
        try commit_protocol.removeLeftovers(copy, &.{"main"});
    }

    fn inlineBoundStoresIntoDestination(self: *Database, destination_path: [:0]const u8, progress: ?ProgressCallback) Error!void {
        if (self.bound_object_store == null and self.bound_vector_store == null and self.bound_graph_store == null) return;

        var destination = try sqlite.Database.open(destination_path);
        defer destination.deinit();
        try self.inlineBoundStoresIntoDatabase(&destination, progress);
    }

    /// Copy the contents of every attached bound store into the destination's
    /// main storage and remove the copied binding metadata.
    ///
    /// This is the in-memory counterpart of `inlineBoundStoresIntoDestination`:
    /// it makes the destination self-contained regardless of the source's
    /// bound object, vector, or graph store configuration.
    ///
    /// Each store is copied with SQL, so `copy` progress for its member
    /// reports only the start and end, in the store's pages.
    fn inlineBoundStoresIntoDatabase(self: *Database, destination: *sqlite.Database, progress: ?ProgressCallback) Error!void {
        if (self.bound_object_store == null and self.bound_vector_store == null and self.bound_graph_store == null) return;
        try @import("vector_maintenance.zig").register(destination);

        if (self.bound_object_store != null) {
            const pages = try schemaPageCount(&self.sqlite_db, bound_object_store_schema_name);
            try ProgressCallback.emit(progress, .{ .phase = .copy, .member = .object_store, .done = 0, .total = pages });
            try clearMainObjectStorage(destination);
            try copyObjectStorage(&self.sqlite_db, .object_store, destination, .main);
            try deleteBoundStoreRows(destination, .object);
            try ProgressCallback.emit(progress, .{ .phase = .copy, .member = .object_store, .done = pages, .total = pages });
        }

        if (self.bound_vector_store != null) {
            const pages = try schemaPageCount(&self.sqlite_db, bound_vector_store_schema_name);
            try ProgressCallback.emit(progress, .{ .phase = .copy, .member = .vector_store, .done = 0, .total = pages });
            try clearMainVectorStorage(destination);
            try copyVectorStorage(&self.sqlite_db, .vector_store, destination, .main);
            try deleteBoundStoreRows(destination, .vector);
            try ProgressCallback.emit(progress, .{ .phase = .copy, .member = .vector_store, .done = pages, .total = pages });
        }

        if (self.bound_graph_store != null) {
            const pages = try schemaPageCount(&self.sqlite_db, bound_graph_store_schema_name);
            try ProgressCallback.emit(progress, .{ .phase = .copy, .member = .graph_store, .done = 0, .total = pages });
            try clearMainGraphStorage(destination);
            try copyGraphStorage(&self.sqlite_db, .graph_store, destination, .main);
            try deleteBoundStoreRows(destination, .graph);
            try ProgressCallback.emit(progress, .{ .phase = .copy, .member = .graph_store, .done = pages, .total = pages });
        }
    }

    /// Bind, or safely replace, the external store of `kind`.
    fn bindStore(self: *Database, comptime kind: StoreKind, path: [:0]const u8) Error!void {
        // A CWAL set changes members only while disabled (§7).
        if (self.cwal_conn != null) return error.Misuse;
        const schema_name = comptime kind.schemaName();
        const bound = &@field(self, boundStoreField(kind));

        try self.rejectBoundStoreManagementInsideMainTransaction();
        try ensureMainDatabaseRole(&self.sqlite_db);
        try ensureBoundStoreTable(&self.sqlite_db);
        if (sqlite.c.sqlite3_db_readonly(self.sqlite_db.handle, "main") == 1) return error.ReadOnly;

        const stored_path = try std.heap.c_allocator.dupeSentinel(u8, path, 0);
        defer std.heap.c_allocator.free(stored_path);

        const had_binding = try hasBoundStoreRow(&self.sqlite_db, kind);
        if (!had_binding and try StoreStorage(kind).mainHasRows(&self.sqlite_db)) return error.BoundStoreExists;
        // A new binding needs a free slot; check before the store is touched.
        if (!had_binding) _ = try lowestFreeSlot(&self.sqlite_db);

        var detached_old = false;
        if (had_binding and bound.* != null) {
            try self.sqlite_db.detachDatabase(schema_name);
            bound.* = null;
            detached_old = true;
        }
        errdefer if (detached_old) self.restoreConfiguredBoundStore(kind) catch {};

        // Attaching or replacing a bound store changes the schemas cached
        // SQL refers to, so dispose the cache first.
        self.idle_statements.deinit();
        try attachStore(&self.sqlite_db, kind, stored_path, false);
        errdefer self.sqlite_db.detachDatabase(schema_name) catch {};

        const store_id = try kind.validateAttachedAlloc(std.heap.c_allocator, &self.sqlite_db);
        defer std.heap.c_allocator.free(store_id);

        var bound_set_id: [64]u8 = undefined;
        randomHex64(&bound_set_id);
        try setAttachedMetadataValue(&self.sqlite_db, schema_name, "bound_set_id", &bound_set_id);
        try setAttachedMetadataValue(&self.sqlite_db, schema_name, comptime kind.epochKey(), "0");

        if (had_binding) {
            try updateBoundStoreRow(&self.sqlite_db, kind, stored_path, store_id, &bound_set_id);
        } else {
            try insertBoundStoreRow(&self.sqlite_db, kind, stored_path, store_id, &bound_set_id);
        }

        bound.* = .{};
    }

    /// Move the single-file storage of `kind` into a new bound store.
    fn splitStore(self: *Database, comptime kind: StoreKind, store_path: [:0]const u8) Error!StoreStorage(kind).SplitResult {
        // A CWAL set changes members only while disabled (§7).
        if (self.cwal_conn != null) return error.Misuse;
        const storage = StoreStorage(kind);
        const schema_name = comptime kind.schemaName();
        const bound = &@field(self, boundStoreField(kind));

        try self.rejectBoundStoreManagementInsideMainTransaction();
        try ensureMainDatabaseRole(&self.sqlite_db);
        try ensureBoundStoreTable(&self.sqlite_db);
        if (sqlite.c.sqlite3_db_readonly(self.sqlite_db.handle, "main") == 1) return error.ReadOnly;
        if (try hasBoundStoreRow(&self.sqlite_db, kind)) return error.BoundStoreExists;
        _ = try lowestFreeSlot(&self.sqlite_db);

        const copied_counts = try storage.counts(&self.sqlite_db, .main);

        try storage.create(store_path);
        errdefer deleteDestinationFile(store_path);

        // Attaching or replacing a bound store changes the schemas cached
        // SQL refers to, so dispose the cache first.
        self.idle_statements.deinit();
        try attachStore(&self.sqlite_db, kind, store_path, false);
        errdefer self.sqlite_db.detachDatabase(schema_name) catch {};

        try self.sqlite_db.beginImmediate();
        var committed = false;
        errdefer if (!committed) self.sqlite_db.rollback() catch {};

        const store_id_alloc = try kind.validateAttachedAlloc(std.heap.c_allocator, &self.sqlite_db);
        defer std.heap.c_allocator.free(store_id_alloc);
        const store_id = try copyStoreId(store_id_alloc);

        var bound_set_id: [64]u8 = undefined;
        randomHex64(&bound_set_id);
        try setAttachedMetadataValue(&self.sqlite_db, schema_name, "bound_set_id", &bound_set_id);
        try setAttachedMetadataValue(&self.sqlite_db, schema_name, comptime kind.epochKey(), "0");
        try insertBoundStoreRow(&self.sqlite_db, kind, store_path, store_id_alloc, &bound_set_id);

        bound.* = .{};
        errdefer bound.* = null;

        try storage.copyMainToStore(&self.sqlite_db);
        try storage.clearMain(&self.sqlite_db);
        try storage.expectMainCleared(&self.sqlite_db);

        try verifyCurrentDatabase(self, null);
        try self.sqlite_db.commit();
        committed = true;

        return .{
            .store_path = store_path,
            .store_id = store_id,
            .bound_set_id = bound_set_id,
            .copied = copied_counts,
            .cleared = copied_counts,
            .verified = true,
        };
    }

    /// Remove the binding of `kind`. Never deletes or mutates the store file.
    fn unbindStore(self: *Database, comptime kind: StoreKind) Error!void {
        // A CWAL set changes members only while disabled (§7).
        if (self.cwal_conn != null) return error.Misuse;
        try self.rejectBoundStoreManagementInsideMainTransaction();
        if (!try hasBoundStoreRow(&self.sqlite_db, kind)) return error.BoundStoreNotFound;

        const had_attached_store = @field(self, boundStoreField(kind)) != null;
        try self.detachBoundStore(kind);
        var deleted = false;
        errdefer if (had_attached_store and !deleted) self.restoreConfiguredBoundStore(kind) catch {};

        try deleteBoundStoreRows(&self.sqlite_db, kind);
        deleted = true;
    }

    fn detachBoundStore(self: *Database, comptime kind: StoreKind) Error!void {
        const bound = &@field(self, boundStoreField(kind));
        if (bound.* == null) return;
        // Cached SQL may refer to the attached schema being removed.
        self.idle_statements.deinit();
        try self.sqlite_db.detachDatabase(comptime kind.schemaName());
        bound.* = null;
    }

    fn restoreConfiguredBoundStore(self: *Database, comptime kind: StoreKind) Error!void {
        const bound = &@field(self, boundStoreField(kind));
        if (bound.* != null) return;
        self.idle_statements.deinit();
        bound.* = if (try openConfiguredBoundStore(&self.sqlite_db, kind, .{})) .{} else null;
    }
};

/// Name of the `Database` field that records whether a bound store of `kind` is attached.
fn boundStoreField(comptime kind: StoreKind) []const u8 {
    return "bound_" ++ @tagName(kind) ++ "_store";
}

/// The storage operations that differ per bound-store kind.
fn StoreStorage(comptime kind: StoreKind) type {
    return switch (kind) {
        .object => struct {
            const SplitResult = SplitObjectStoreResult;
            const create = createObjectStore;
            const counts = objectStorageCounts;
            const mainHasRows = mainObjectStorageHasRows;
            const clearMain = clearMainObjectStorage;
            fn copyMainToStore(db: *sqlite.Database) Error!void {
                try copyObjectStorage(db, .main, db, .object_store);
            }
            fn expectMainCleared(_: *sqlite.Database) Error!void {}
        },
        .vector => struct {
            const SplitResult = SplitVectorStoreResult;
            const create = createVectorStore;
            const counts = vectorStorageCounts;
            const mainHasRows = mainVectorStorageHasRows;
            const clearMain = clearMainVectorStorage;
            fn copyMainToStore(db: *sqlite.Database) Error!void {
                try copyVectorStorage(db, .main, db, .vector_store);
            }
            fn expectMainCleared(_: *sqlite.Database) Error!void {}
        },
        .graph => struct {
            const SplitResult = SplitGraphStoreResult;
            const create = createGraphStore;
            const counts = graphStorageCounts;
            const mainHasRows = mainGraphStorageHasRows;
            const clearMain = clearMainGraphStorage;
            fn copyMainToStore(db: *sqlite.Database) Error!void {
                try copyGraphStorage(db, .main, db, .graph_store);
            }
            fn expectMainCleared(db: *sqlite.Database) Error!void {
                const remaining = try graphStorageCounts(db, .main);
                if (remaining.graphs != 0 or remaining.nodes != 0 or remaining.edges != 0) return error.GraphInvalid;
            }
        },
    };
}

const isZovaPath = @import("database/paths.zig").isZovaPath;

const isMemoryPath = @import("database/paths.zig").isMemoryPath;

const defaultIo = @import("database/paths.zig").defaultIo;

const ensureDestinationZovaPathAvailable = @import("database/paths.zig").ensureDestinationZovaPathAvailable;

const ensureParentPathExists = @import("database/paths.zig").ensureParentPathExists;

const reserveDestinationZovaFile = @import("database/paths.zig").reserveDestinationZovaFile;

const deleteDestinationFile = @import("database/paths.zig").deleteDestinationFile;

const ensurePathExists = @import("database/paths.zig").ensurePathExists;

const missingPathError = @import("database/paths.zig").missingPathError;

const ensureSourcePathExists = @import("database/paths.zig").ensureSourcePathExists;

const initializeZovaSchema = @import("database/lifecycle.zig").initializeZovaSchema;

const enableForeignKeys = @import("database/lifecycle.zig").enableForeignKeys;

const initializeMetadata = @import("database/lifecycle.zig").initializeMetadata;

const initializeExtensionSchema = @import("database/lifecycle.zig").initializeExtensionSchema;

const initializeObjectSchema = @import("database/lifecycle.zig").initializeObjectSchema;

const initializeVectorSchema = @import("database/lifecycle.zig").initializeVectorSchema;

const initializeGraphSchema = @import("database/lifecycle.zig").initializeGraphSchema;

const initializeKvSchema = @import("database/lifecycle.zig").initializeKvSchema;

const markAsObjectStore = @import("database/lifecycle.zig").markAsObjectStore;

const markAsVectorStore = @import("database/lifecycle.zig").markAsVectorStore;

const markAsGraphStore = @import("database/lifecycle.zig").markAsGraphStore;

const ensureBoundStoreTable = @import("database/lifecycle.zig").ensureBoundStoreTable;

const validateOptionalBoundStoreSchema = @import("database/validation.zig").validateOptionalBoundStoreSchema;

const validateBoundStoreTable = @import("database/validation.zig").validateBoundStoreTable;

const ensureMainDatabaseRole = @import("database/validation.zig").ensureMainDatabaseRole;

const attachStore = @import("database/bound_stores.zig").attachStore;

const StoreKind = @import("database/bound_stores.zig").StoreKind;

const openConfiguredBoundStore = @import("database/bound_stores.zig").openConfiguredBoundStore;

const validateConfiguredBoundStore = @import("database/bound_stores.zig").validateConfiguredBoundStore;

const attachConfiguredBoundStore = @import("database/bound_stores.zig").attachConfiguredBoundStore;

const prepareSchemaSql = @import("database/metadata.zig").prepareSchemaSql;

const copyObjectStorage = @import("database/backup.zig").copyObjectStorage;

const copyVectorStorage = @import("database/backup.zig").copyVectorStorage;

const copyGraphStorage = @import("database/backup.zig").copyGraphStorage;

const optionalTextMatchesColumn = @import("database/backup.zig").optionalTextMatchesColumn;

const clearMainObjectStorage = @import("database/backup.zig").clearMainObjectStorage;

const clearMainVectorStorage = @import("database/backup.zig").clearMainVectorStorage;

const clearMainGraphStorage = @import("database/backup.zig").clearMainGraphStorage;

const mainObjectStorageHasRows = @import("database/backup.zig").mainObjectStorageHasRows;

const mainVectorStorageHasRows = @import("database/backup.zig").mainVectorStorageHasRows;

const mainGraphStorageHasRows = @import("database/backup.zig").mainGraphStorageHasRows;

const objectStorageCounts = @import("database/backup.zig").objectStorageCounts;

const vectorStorageCounts = @import("database/backup.zig").vectorStorageCounts;

const graphStorageCounts = @import("database/backup.zig").graphStorageCounts;

const countStorageRows = @import("database/backup.zig").countStorageRows;

const prepareObjectSchemaSql = @import("database/backup.zig").prepareObjectSchemaSql;

const deleteBoundStoreRows = @import("database/bound_stores.zig").deleteBoundStoreRows;

const validateObjectStoreDatabaseExpected = @import("database/validation.zig").validateObjectStoreDatabaseExpected;

const validateObjectStoreDatabase = @import("database/validation.zig").validateObjectStoreDatabase;

const validateAttachedObjectStoreAlloc = @import("database/validation.zig").validateAttachedObjectStoreAlloc;

const validateVectorStoreDatabaseExpected = @import("database/validation.zig").validateVectorStoreDatabaseExpected;

const validateVectorStoreDatabase = @import("database/validation.zig").validateVectorStoreDatabase;

const validateAttachedVectorStoreAlloc = @import("database/validation.zig").validateAttachedVectorStoreAlloc;

const validateGraphStoreDatabaseExpected = @import("database/validation.zig").validateGraphStoreDatabaseExpected;

const validateGraphStoreDatabase = @import("database/validation.zig").validateGraphStoreDatabase;

const validateAttachedGraphStoreAlloc = @import("database/validation.zig").validateAttachedGraphStoreAlloc;

const validateAttachedObjectSchema = @import("database/validation.zig").validateAttachedObjectSchema;

const validateAttachedVectorSchema = @import("database/validation.zig").validateAttachedVectorSchema;

const validateAttachedGraphSchema = @import("database/validation.zig").validateAttachedGraphSchema;

const validateAttachedExtensionSchema = @import("database/validation.zig").validateAttachedExtensionSchema;

const validateAttachedRequiredTable = @import("database/validation.zig").validateAttachedRequiredTable;

const attachedTableExists = @import("database/metadata.zig").attachedTableExists;

const attachedTableColumnExists = @import("database/metadata.zig").attachedTableColumnExists;

const attachedObjectStoreIdAlloc = @import("database/metadata.zig").attachedObjectStoreIdAlloc;

const expectAttachedMetadataValue = @import("database/metadata.zig").expectAttachedMetadataValue;

const attachedMetadataValueAlloc = @import("database/metadata.zig").attachedMetadataValueAlloc;

const attachedMetadataU64 = @import("database/metadata.zig").attachedMetadataU64;

const setMetadataValue = @import("database/metadata.zig").setMetadataValue;

const setAttachedMetadataValue = @import("database/metadata.zig").setAttachedMetadataValue;

const hasBoundStoreRow = @import("database/bound_stores.zig").hasBoundStoreRow;

const loadBoundObjectStoreInfo = @import("database/bound_stores.zig").loadBoundObjectStoreInfo;

const loadBoundVectorStoreInfo = @import("database/bound_stores.zig").loadBoundVectorStoreInfo;

const loadBoundGraphStoreInfo = @import("database/bound_stores.zig").loadBoundGraphStoreInfo;

const lowestFreeSlot = @import("database/bound_stores.zig").lowestFreeSlot;
const insertBoundStoreRow = @import("database/bound_stores.zig").insertBoundStoreRow;

const updateBoundStoreRow = @import("database/bound_stores.zig").updateBoundStoreRow;

const incrementBoundEpoch = @import("database/bound_stores.zig").incrementBoundEpoch;

const objectStoreIdAlloc = @import("database/metadata.zig").objectStoreIdAlloc;

const metadataValueAlloc = @import("database/metadata.zig").metadataValueAlloc;

const isValidStoreId = @import("database/metadata.zig").isValidStoreId;

const randomHex64 = @import("database/metadata.zig").randomHex64;

const lowerHexInto = @import("database/metadata.zig").lowerHexInto;

const sqliteI64ToU64 = @import("database/metadata.zig").sqliteI64ToU64;

const copyStoreId = @import("database/bound_stores.zig").copyStoreId;

const hasActiveTransaction = @import("database/bound_stores.zig").hasActiveTransaction;

const rejectReservedZovaNames = @import("database/bound_stores.zig").rejectReservedZovaNames;

const isReservedZovaName = @import("database/bound_stores.zig").isReservedZovaName;

const backupMainDatabase = @import("database/backup.zig").backupMainDatabase;
const backupMainDatabaseReporting = @import("database/backup.zig").backupMainDatabaseReporting;

/// Page count of one attached schema (`main` or a bound-store schema name).
fn schemaPageCount(db: *sqlite.Database, comptime schema_name: []const u8) Error!u64 {
    var stmt = try db.prepare("pragma " ++ schema_name ++ ".page_count");
    defer stmt.deinit();
    if ((try stmt.step()) != .row) return error.Corrupt;
    return try sqliteI64ToU64(stmt.columnInt64(0));
}

pub fn verifyOperationalCopy(path: [:0]const u8, registry: ExtensionRegistry) Error!void {
    return verifyOperationalCopyReporting(path, registry, null);
}

fn verifyOperationalCopyReporting(path: [:0]const u8, registry: ExtensionRegistry, progress: ?ProgressCallback) Error!void {
    var db = try Database.openWithOptionsAndExtensions(path, .{ .read_only = true }, registry);
    defer db.deinit();

    try verifyCurrentDatabase(&db, progress);
}

/// Counts `verify` progress across every checked object, chunk, vector, and
/// KV entry. The total is counted before checking starts.
const VerifyProgress = struct {
    callback: ?ProgressCallback,
    done: u64 = 0,
    total: u64 = 0,

    fn item(self: *VerifyProgress) Error!void {
        self.done += 1;
        try ProgressCallback.emit(self.callback, .{ .phase = .verify, .member = null, .done = self.done, .total = self.total });
    }
};

fn verifyCurrentDatabase(db: *Database, progress: ?ProgressCallback) Error!void {
    var counter = VerifyProgress{ .callback = progress };
    if (progress) |callback| {
        counter.total = try countVerifyItems(db);
        try callback.report(callback.context, .{ .phase = .verify, .member = null, .done = 0, .total = counter.total });
    }
    try verifyQuickCheck(db);
    try verifyStoredObjects(db, &counter);
    try verifyStoredChunks(db, &counter);
    try verifyStoredVectors(db, &counter);
    try verifyStoredKv(db, &counter);
}

fn countVerifyItems(db: *Database) Error!u64 {
    const object_prefix = if (db.bound_object_store != null) "object_store." else "";
    const vector_prefix = if (db.bound_vector_store != null) "vector_store." else "";
    var stmt = try prepareSchemaSql(&db.sqlite_db,
        \\select (select count(*) from {s}_zova_objects)
        \\  + (select count(*) from {s}_zova_chunks)
        \\  + (select count(*) from {s}_zova_vectors v join {s}_zova_vector_collections c on c.collection_key = v.collection_key)
        \\  + (select count(*) from _zova_kv)
    , .{ object_prefix, object_prefix, vector_prefix, vector_prefix });
    defer stmt.deinit();
    if ((try stmt.step()) != .row) return error.Corrupt;
    return try sqliteI64ToU64(stmt.columnInt64(0));
}

fn verifyQuickCheck(db: *Database) Error!void {
    try verifyQuickCheckMain(&db.sqlite_db);
    if (db.bound_object_store != null) try verifyQuickCheckAttached(&db.sqlite_db, bound_object_store_schema_name);
    if (db.bound_vector_store != null) try verifyQuickCheckAttached(&db.sqlite_db, bound_vector_store_schema_name);
    if (db.bound_graph_store != null) try verifyQuickCheckAttached(&db.sqlite_db, bound_graph_store_schema_name);
}

const verifyQuickCheckMain = @import("database/backup.zig").verifyQuickCheckMain;

const verifyQuickCheckAttached = @import("database/backup.zig").verifyQuickCheckAttached;

const expectQuickCheckOk = @import("database/backup.zig").expectQuickCheckOk;

/// Verify every stored object by streaming it through `ObjectReader` into a
/// fixed buffer, so memory stays bounded by the reader's scratch plus this
/// buffer whatever the object size. The reader checks the manifest shape,
/// every chunk's size and SHA-256, and the whole-object SHA-256 against the id.
fn verifyStoredObjects(db: *Database, progress: *VerifyProgress) Error!void {
    const prefix = if (db.bound_object_store != null) "object_store." else "";
    var objects = try prepareSchemaSql(&db.sqlite_db, "select object_id from {s}_zova_objects order by object_id", .{prefix});
    defer objects.deinit();

    var buffer: [64 * 1024]u8 = undefined;
    while ((try objects.step()) == .row) {
        const blob = objects.columnBlob(0);
        if (blob.len != @sizeOf(ObjectId)) return error.ObjectCorrupt;

        var id: ObjectId = undefined;
        @memcpy(id[0..], blob);

        var reader = try db.objectReader(id);
        defer reader.deinit();
        while (true) {
            // A failed read closes the reader and returns its real error, so
            // the loop never reads a closed reader.
            const read = reader.read(&buffer) catch |err| switch (err) {
                error.ObjectReaderClosed => return error.Misuse,
                else => |e| return e,
            };
            if (read == 0) break;
        }
        try progress.item();
    }
}

/// Verify every stored chunk row, including loose chunks no object references.
/// Chunks within the FastCDC limit use `getObjectChunk`; larger chunks can only
/// be fixed-1m streaming chunks and get the same checks against that limit.
fn verifyStoredChunks(db: *Database, progress: *VerifyProgress) Error!void {
    const allocator = verify_allocator;

    const prefix = if (db.bound_object_store != null) "object_store." else "";
    var chunks = try prepareSchemaSql(&db.sqlite_db, "select chunk_hash, size_bytes from {s}_zova_chunks order by chunk_hash", .{prefix});
    defer chunks.deinit();

    while ((try chunks.step()) == .row) {
        const blob = chunks.columnBlob(0);
        if (blob.len != @sizeOf(ObjectChunkId)) return error.ObjectCorrupt;

        var hash: ObjectChunkId = undefined;
        @memcpy(hash[0..], blob);

        const size = chunks.columnInt64(1);
        if (size > @as(i64, @intCast(fastcdc_max_chunk_size))) {
            try verifyFixedChunk(db, prefix, hash);
        } else {
            var chunk = try db.getObjectChunk(allocator, hash);
            chunk.deinit(allocator);
        }
        try progress.item();
    }
}

fn verifyFixedChunk(db: *Database, prefix: []const u8, hash: ObjectChunkId) Error!void {
    var stmt = try prepareSchemaSql(&db.sqlite_db, "select size_bytes, data, encoding from {s}_zova_chunks where chunk_hash = ?", .{prefix});
    defer stmt.deinit();
    try stmt.bindBlob(1, &hash);
    if ((try stmt.step()) != .row) return error.ObjectChunkNotFound;
    const size = stmt.columnInt64(0);
    if (size <= 0 or size > @as(i64, @intCast(fixed_max_chunk_size))) return error.ObjectCorrupt;
    const plain = try verify_allocator.alloc(u8, @intCast(size));
    defer verify_allocator.free(plain);
    try object_impl.decodeChunk(try object_impl.ChunkEncoding.fromColumn(stmt.columnInt64(2)), stmt.columnBlob(1), plain);
    if (!std.mem.eql(u8, &objectId(plain), &hash)) return error.ObjectCorrupt;
}

// The C backend cannot lower the memory.grow intrinsics behind page_allocator
// for the browser build, so verification there uses libc, as object.zig does.
const verify_allocator = if (@import("builtin").os.tag == .emscripten) std.heap.c_allocator else std.heap.page_allocator;
const fastcdc_max_chunk_size = @import("object_fastcdc.zig").max_size;
const fixed_max_chunk_size = @import("object_fixed_chunks.zig").max_size;

fn verifyStoredVectors(db: *Database, progress: *VerifyProgress) Error!void {
    const allocator = verify_allocator;

    const prefix = if (db.bound_vector_store != null) "vector_store." else "";
    var vectors = try prepareSchemaSql(&db.sqlite_db,
        \\select c.name, v.vector_id
        \\from {s}_zova_vectors v
        \\join {s}_zova_vector_collections c on c.collection_key = v.collection_key
        \\order by c.name, v.vector_id
    , .{ prefix, prefix });
    defer vectors.deinit();

    while ((try vectors.step()) == .row) {
        const collection_name = try allocator.dupe(u8, vectors.columnText(0));
        defer allocator.free(collection_name);

        const vector_id = try allocator.dupe(u8, vectors.columnText(1));
        defer allocator.free(vector_id);

        var vector = try db.getVector(allocator, collection_name, vector_id);
        vector.deinit(allocator);
        try progress.item();
    }
}

fn verifyStoredKv(db: *Database, progress: *VerifyProgress) Error!void {
    var stmt = try prepareSchemaSql(&db.sqlite_db,
        \\select namespace, key, value from _zova_kv order by namespace, key
    , .{});
    defer stmt.deinit();

    while ((try stmt.step()) == .row) {
        const namespace = stmt.columnBlob(0);
        const key = stmt.columnBlob(1);
        const value = stmt.columnBlob(2);
        _ = namespace;
        _ = key;
        _ = value;
        try progress.item();
    }
}

const mapSqliteResultCode = @import("database/metadata.zig").mapSqliteResultCode;

const validateZovaSchema = @import("database/validation.zig").validateZovaSchema;
const commit_protocol = @import("database/commit_protocol.zig");
const cwal_set = @import("database/cwal_set.zig");
const validateCwalBoundStore = @import("database/bound_stores.zig").validateCwalBoundStore;

const validateExtensionLifecycleCore = @import("database/validation.zig").validateExtensionLifecycleCore;

const validateExtensionSchema = @import("database/validation.zig").validateExtensionSchema;

const validateObjectSchema = @import("database/validation.zig").validateObjectSchema;

const validateObjectSchemaExpected = @import("database/validation.zig").validateObjectSchemaExpected;

const validateObjectSchemaSql = @import("database/validation.zig").validateObjectSchemaSql;

const validateVectorSchema = @import("database/validation.zig").validateVectorSchema;

const validateGraphSchema = @import("database/validation.zig").validateGraphSchema;

const validateKvSchema = @import("database/validation.zig").validateKvSchema;

const validateRequiredTable = @import("database/validation.zig").validateRequiredTable;

const tableExists = @import("database/metadata.zig").tableExists;

const tableColumnExists = @import("database/metadata.zig").tableColumnExists;

const schemaSqlEqual = @import("database/metadata.zig").schemaSqlEqual;

const skipAsciiWhitespace = @import("database/metadata.zig").skipAsciiWhitespace;

const MetadataKey = @import("database/metadata.zig").MetadataKey;

const expectMetadataValue = @import("database/metadata.zig").expectMetadataValue;

comptime {
    if (@import("builtin").is_test) {
        _ = @import("zova_tests.zig");
        _ = @import("database_lifecycle_tests.zig");
        _ = @import("database_verification_tests.zig");
        _ = @import("database_space_tests.zig");
        _ = @import("database_transactions_tests.zig");
        _ = @import("database_bound_stores_tests.zig");
        _ = @import("database_notifications_tests.zig");
        _ = @import("database_concurrency_tests.zig");
        _ = @import("pool_tests.zig");
        _ = @import("database_journal_tests.zig");
        _ = @import("database_read_consistency_tests.zig");
        _ = @import("database_commit_protocol_tests.zig");
        _ = @import("database_cwal_set_tests.zig");
    }
}
