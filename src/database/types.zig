//! Database option, identity, and result types shared by the facade and internal modules.

const std = @import("std");
const extension_dynamic_impl = @import("../extension_dynamic.zig");
const extension_impl = @import("../extension.zig");
const graph_impl = @import("../graph.zig");
const kv_impl = @import("../kv.zig");
const notify_impl = @import("../notify.zig");
const object_impl = @import("../object.zig");
const sqlite = @import("../sqlite.zig");
const trgm_impl = @import("../trgm.zig");
const vector_impl = @import("../vector.zig");
const version = @import("../version.zig");
const zova_error = @import("../zova_error.zig");

const metadata_table = "_zova_meta";

const objects_table = "_zova_objects";

const chunks_table = "_zova_chunks";

const object_chunks_table = "_zova_object_chunks";

const kv_table = kv_impl.kv_table;

pub const bound_stores_table = "_zova_bound_stores";

pub const magic_value = "zova";

pub const format_version = version.format_version;

pub const minimum_migratable_format = "9";

/// Compatibility class assigned to a Zova storage format version.
///
/// `migratable` marks formats this release can migrate explicitly into the
/// current format; `unsupported_legacy` marks formats older than the earliest
/// migratable format, and `unsupported_future` marks formats newer than this
/// release.
pub const FormatCompatibility = enum {
    current,
    migratable,
    unsupported_legacy,
    unsupported_future,
};

/// Non-mutating classification result for one Zova database file.
///
/// `format_version` is the strictly parsed `_zova_meta.format_version` value
/// and `compatibility` is how this release treats that format.
pub const DatabaseFormatInfo = struct {
    format_version: u32,
    compatibility: FormatCompatibility,
};

/// One registered storage-format migration.
///
/// Steps are keyed by exact `(from, to)` versions and must be adjacent:
/// `to == from + 1`. There is deliberately no catch-all upgrader and no way to
/// skip versions; migrating across several formats applies one registered step
/// at a time.
pub const MigrationStep = struct {
    from_version: u32,
    to_version: u32,
    apply: *const fn (db: *sqlite.Database) Error!void,
    /// Tables whose rows the step copies into a new table before it drops the
    /// old one. A row that the old table lost, and only its indexes still
    /// show, would be gone without an error, so `checkStagedCopy` always
    /// checks a file with one of these tables first.
    rebuilds: []const Table = &.{},
    /// Tables that keep their rows and indexes and get other columns.
    alters: []const Table = &.{},

    /// A table that the step changes, and the statement that creates it as
    /// the step leaves it.
    pub const Table = struct { table: []const u8, sql: [:0]const u8 };
};

pub const bound_object_store_role = "object_store";

pub const bound_vector_store_role = "vector_store";

pub const bound_graph_store_role = "graph_store";

pub const batch_mutation_savepoint = "zova_batch_mutation";

pub const BatchMutationScope = union(enum) { transaction, savepoint: sqlite.TransactionOwner };

/// Savepoint used by synchronous object mutations that join a caller
/// transaction. It is distinct from `batch_mutation_savepoint` so an object
/// mutation can nest inside a batch mutation scope.
pub const object_mutation_savepoint = "zova_object_mutation";

pub const ObjectMutationScope = BatchMutationScope;

const bound_object_store_name = "default";

const bound_vector_store_name = "default";

const bound_graph_store_name = "default";

pub const bound_object_store_schema_name = "object_store";

pub const bound_vector_store_schema_name = "vector_store";

pub const bound_graph_store_schema_name = "graph_store";

pub const bundled_extensions = [_]extension_impl.Extension{
    trgm_impl.extension(),
};

pub const bundled_recoveries = [_]extension_impl.Recovery{
    .{ .name = trgm_impl.name, .rebuild_hook = trgm_impl.rebuild },
};

/// Format-16 binding table. `slot` is the store's CWAL member slot (main is
/// slot 0 and has no row). `epoch` is unused under CWAL, where the store's own
/// `<kind>_epoch` counts; a set without CWAL kept a copy of it here.
pub const bound_stores_schema_sql =
    \\create table _zova_bound_stores (
    \\  role text not null check (role in ('object_store', 'vector_store', 'graph_store')),
    \\  name text not null check (length(name) between 1 and 32 and name not glob '*[^a-z0-9_]*' and substr(name, 1, 1) glob '[a-z]'),
    \\  slot integer not null unique check (slot between 1 and 30),
    \\  path text not null,
    \\  store_id text not null check (length(store_id) = 64),
    \\  bound_set_id text not null check (length(bound_set_id) = 64),
    \\  epoch integer not null check (epoch >= 0),
    \\  created_at_unix integer not null,
    \\  primary key (role, name)
    \\)
;

/// Highest bound-store slot: `SQLITE_MAX_ATTACHED`, since main is not attached.
pub const max_bound_store_slot = 30;

/// Format 9-15 binding table: one fixed `default` row per role and one epoch
/// column per kind. Migration validates sources against it.
pub const format15_bound_stores_schema_sql =
    \\create table _zova_bound_stores (
    \\  role text not null check (role in ('object_store', 'vector_store', 'graph_store')),
    \\  name text not null check (name = 'default'),
    \\  path text not null,
    \\  store_id text not null check (length(store_id) = 64),
    \\  bound_set_id text not null check (length(bound_set_id) = 64),
    \\  object_epoch integer check (object_epoch is null or object_epoch >= 0),
    \\  vector_epoch integer check (vector_epoch is null or vector_epoch >= 0),
    \\  graph_epoch integer check (graph_epoch is null or graph_epoch >= 0),
    \\  created_at_unix integer not null,
    \\  primary key (role, name)
    \\)
;

pub const ObjectId = object_impl.ObjectId;

pub const ObjectChunkId = object_impl.ObjectChunkId;

pub const ObjectChunk = object_impl.ObjectChunk;

pub const ObjectManifest = object_impl.ObjectManifest;

pub const ObjectChunkData = object_impl.ObjectChunkData;

pub const Object = object_impl.Object;

/// Physical object chunking profile. Existing methods use `.deduplication`;
/// `.streaming` stores fixed 1 MiB chunks for large sequential workloads.
pub const ObjectStorageProfile = object_impl.ObjectStorageProfile;

pub const ObjectPutOptions = object_impl.ObjectPutOptions;
pub const ObjectCompression = object_impl.ObjectCompression;

pub const ObjectReaderError = object_impl.ObjectReaderError;

pub const KvPutEntry = kv_impl.PutEntry;
pub const KvScanOptions = kv_impl.ScanOptions;
pub const KvEntry = kv_impl.Entry;
pub const KvScanResult = kv_impl.ScanResult;

pub const Error = zova_error.Error;

/// Options applied only while creating a fresh Zova database.
pub const CreateOptions = struct {
    /// SQLite page size selected before Zova creates its private schema.
    /// Zero preserves SQLite's default page size.
    page_size: u32 = 0,
};

pub const max_vector_dimensions = vector_impl.max_vector_dimensions;

pub const VectorMetric = vector_impl.VectorMetric;

pub const VectorElementType = vector_impl.VectorElementType;

pub const VectorCollectionOptions = vector_impl.VectorCollectionOptions;

pub const VectorCollectionInfo = vector_impl.VectorCollectionInfo;

pub const VectorCollectionList = vector_impl.VectorCollectionList;

pub const VectorInput = vector_impl.VectorInput;

pub const VectorValuesConst = vector_impl.VectorValuesConst;

pub const VectorValuesOwned = vector_impl.VectorValuesOwned;

pub const Vector = vector_impl.Vector;

pub const VectorSearchResult = vector_impl.VectorSearchResult;

pub const VectorSearchResults = vector_impl.VectorSearchResults;

pub const MultiI8CosineSearchMode = vector_impl.MultiI8CosineSearchMode;

pub const MultiI8CosineSearchOptions = vector_impl.MultiI8CosineSearchOptions;

pub const Notification = notify_impl.Notification;

pub const NotificationSubscription = notify_impl.NotificationSubscription;

pub const GraphTargetType = graph_impl.GraphTargetType;

pub const GraphInfo = graph_impl.GraphInfo;

pub const GraphList = graph_impl.GraphList;

pub const GraphNodeInput = graph_impl.GraphNodeInput;

pub const FreshGraphNodeInput = graph_impl.FreshGraphNodeInput;

pub const GraphNode = graph_impl.GraphNode;

pub const GraphEdgeInput = graph_impl.GraphEdgeInput;

pub const FreshGraphEdgeInput = graph_impl.FreshGraphEdgeInput;

pub const FreshGraphBuildProfile = graph_impl.FreshGraphBuildProfile;

pub const GraphEdgePayloadReplacement = graph_impl.GraphEdgePayloadReplacement;

pub const GraphEdgePayloadLookup = graph_impl.GraphEdgePayloadLookup;

pub const GraphEdgePayloadLookupList = graph_impl.GraphEdgePayloadLookupList;

pub const GraphEdge = graph_impl.GraphEdge;

pub const GraphNeighborDirection = graph_impl.GraphNeighborDirection;

pub const GraphNeighborsOptions = graph_impl.GraphNeighborsOptions;

pub const GraphDegreeOptions = graph_impl.GraphDegreeOptions;

pub const GraphNeighbor = graph_impl.GraphNeighbor;

pub const GraphNeighborList = graph_impl.GraphNeighborList;

pub const GraphKeyedNeighbor = graph_impl.GraphKeyedNeighbor;

pub const GraphKeyedNeighborList = graph_impl.GraphKeyedNeighborList;

pub const GraphKeyedNodeLookup = graph_impl.GraphKeyedNodeLookup;

pub const GraphKeyedNodeLookupList = graph_impl.GraphKeyedNodeLookupList;

pub const GraphKeyedEdgeLookup = graph_impl.GraphKeyedEdgeLookup;

pub const GraphKeyedEdgeLookupList = graph_impl.GraphKeyedEdgeLookupList;

pub const GraphScanCursor = graph_impl.GraphScanCursor;

pub const GraphScanOptions = graph_impl.GraphScanOptions;

pub const GraphScanNode = graph_impl.GraphScanNode;

pub const GraphScanEdge = graph_impl.GraphScanEdge;

pub const GraphScanResult = graph_impl.GraphScanResult;

pub const GraphWalkOptions = graph_impl.GraphWalkOptions;

pub const GraphWalkDirectionOptions = graph_impl.GraphWalkDirectionOptions;

pub const GraphWalkScanProfile = graph_impl.GraphWalkScanProfile;

pub const GraphWalkItem = graph_impl.GraphWalkItem;

pub const GraphWalk = graph_impl.GraphWalk;

pub const Extension = extension_impl.Extension;

pub const ExtensionRegistry = extension_impl.Registry;

pub const ExtensionManifest = extension_impl.Manifest;

pub const ExtensionInfo = extension_impl.InstalledInfo;

pub const ExtensionList = extension_impl.InstalledList;

pub const ExtensionSalvageMode = extension_impl.SalvageMode;

pub const ExtensionSalvageContext = extension_impl.SalvageContext;

pub const ExtensionSalvageResult = extension_impl.SalvageResult;

pub const DynamicExtensionSet = extension_dynamic_impl.DynamicExtensionSet;

pub const DynamicExtensionTrustRecord = extension_dynamic_impl.TrustRecord;

pub const DynamicExtensionTrustedList = extension_dynamic_impl.TrustedList;

pub const DynamicExtensionTrustStoreOptions = extension_dynamic_impl.TrustStoreOptions;

pub const DynamicExtensionBundleInfo = extension_dynamic_impl.BundleInfo;

pub const DynamicExtensionOwnedRegistry = extension_dynamic_impl.OwnedRegistry;

pub const extension_dynamic = extension_dynamic_impl;

/// Information about the optional object store bound to a main `.zova` file.
///
/// Single-file Zova remains the default. This struct is returned only when a
/// main database has explicitly been bound to one external object store.
pub const BoundObjectStoreInfo = struct {
    path: []u8,
    store_id: []u8,
    bound_set_id: []u8,
    object_epoch: u64,

    /// Free owned strings returned by `Database.boundObjectStore`.
    pub fn deinit(self: *BoundObjectStoreInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.store_id);
        allocator.free(self.bound_set_id);
    }
};

pub const SplitObjectStoreCounts = struct {
    objects: u64 = 0,
    chunks: u64 = 0,
    manifest_rows: u64 = 0,
};

pub const SplitObjectStoreResult = struct {
    role: []const u8 = bound_object_store_role,
    store_path: []const u8,
    store_id: [64]u8,
    bound_set_id: [64]u8,
    copied: SplitObjectStoreCounts,
    cleared: SplitObjectStoreCounts,
    verified: bool,
};

/// Information about the optional vector store bound to a main `.zova` file.
///
/// Single-file Zova remains the default. This struct is returned only when a
/// main database has explicitly been bound to one external vector store.
pub const BoundVectorStoreInfo = struct {
    path: []u8,
    store_id: []u8,
    bound_set_id: []u8,
    vector_epoch: u64,

    /// Free owned strings returned by `Database.boundVectorStore`.
    pub fn deinit(self: *BoundVectorStoreInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.store_id);
        allocator.free(self.bound_set_id);
    }
};

pub const SplitVectorStoreCounts = struct {
    vector_collections: u64 = 0,
    vectors: u64 = 0,
};

pub const SplitVectorStoreResult = struct {
    role: []const u8 = bound_vector_store_role,
    store_path: []const u8,
    store_id: [64]u8,
    bound_set_id: [64]u8,
    copied: SplitVectorStoreCounts,
    cleared: SplitVectorStoreCounts,
    verified: bool,
};

/// Information about the optional graph store bound to a main `.zova` file.
pub const BoundGraphStoreInfo = struct {
    path: []u8,
    store_id: []u8,
    bound_set_id: []u8,
    graph_epoch: u64,

    pub fn deinit(self: *BoundGraphStoreInfo, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.store_id);
        allocator.free(self.bound_set_id);
    }
};

pub const SplitGraphStoreCounts = struct {
    graphs: u64 = 0,
    nodes: u64 = 0,
    edges: u64 = 0,
};

pub const SplitGraphStoreResult = struct {
    role: []const u8 = bound_graph_store_role,
    store_path: []const u8,
    store_id: [64]u8,
    bound_set_id: [64]u8,
    copied: SplitGraphStoreCounts,
    cleared: SplitGraphStoreCounts,
    verified: bool,
};

/// Options for opening an existing `.zova` database.
pub const OpenOptions = struct {
    /// Open the SQLite handle read-only. Read APIs and SQL queries work, while
    /// SQLite-backed writes return `error.ReadOnly`.
    read_only: bool = false,
    /// Initial SQLite busy timeout in milliseconds. A value of 0 leaves
    /// SQLite's default busy handling unchanged.
    busy_timeout_ms: u32 = 0,
};

/// Options for `Database.relocateStores`.
pub const RelocateOptions = struct {
    /// As `OpenOptions.busy_timeout_ms`.
    busy_timeout_ms: u32 = 0,
};

/// Result of `Database.relocateStores`.
pub const RelocateResult = struct {
    /// Bit `i`: nothing shows that the file of `moves[i]` is the newest copy
    /// of the store. Its size or modification time is not what the last
    /// close of the set recorded, the set was not closed cleanly, or that
    /// close left commits in the store's WAL. At a path that no store had,
    /// such a WAL can also be another store's: its commits are then in the
    /// wrong store.
    unproven: u32 = 0,
};

/// Options for `Database.dropLostStores`.
pub const DropLostStoresOptions = struct {
    /// As `OpenOptions.busy_timeout_ms`.
    busy_timeout_ms: u32 = 0,
    /// The caller gives up all data of the stores. False: the call fails with
    /// `InvalidArgument` and changes nothing.
    confirm_data_loss: bool = false,
    /// What becomes of the prepared transactions that are in the way of the
    /// removal, one entry per transaction. Others may be listed too.
    prepared: []const PreparedChoice = &.{},
    /// The present paths of stores that are not lost, but whose files were
    /// moved, renamed or changed outside Zova, as for
    /// `Database.relocateStores`.
    moves: []const @import("bound_stores.zig").StoreMove = &.{},
};

/// Result of `Database.dropLostStores`.
pub const DropLostStoresResult = struct {
    /// The removed stores with their recorded paths; `epoch` is 0.
    dropped: @import("bound_stores.zig").BoundStoreRows,
    /// As `RelocateResult.unproven`, for `DropLostStoresOptions.moves`.
    unproven: u32 = 0,

    pub fn deinit(self: *DropLostStoresResult, allocator: std.mem.Allocator) void {
        self.dropped.deinit(allocator);
    }
};

/// One prepared transaction and its coordinator's decision, for
/// `DropLostStoresOptions.prepared`.
pub const PreparedChoice = struct {
    xid: [16]u8,
    decision: PreparedDecision,
};

/// A coordinator's decision for a prepared transaction (#410).
pub const PreparedDecision = enum { commit, abort };

pub const ExtensionOpenMode = enum {
    enforce,
    inspect,
};

/// Phase of a migration, backup, or compaction reported to a
/// `ProgressCallback`. The phase fixes the unit of `done` and `total`.
pub const ProgressPhase = enum {
    /// Copying one member file. Units: SQLite pages of the source member.
    copy,
    /// Migrating one staged member to the current format. Units: format
    /// migration steps.
    migrate,
    /// Checking the copied set. Units: stored objects, chunks, vectors, and
    /// KV entries, counted together.
    verify,
    /// Publishing the migrated set, bound stores first and the main database
    /// last. Units: member files.
    publish,
};

/// Member file a progress event belongs to: the main database or one of its
/// bound stores.
pub const ProgressMember = enum {
    main,
    object_store,
    vector_store,
    graph_store,
};

/// One progress event. Events for one phase, member and slot keep `total` fixed,
/// never decrease `done`, and end with `done == total`.
pub const Progress = struct {
    phase: ProgressPhase,
    /// Null when the phase covers the whole set (`verify`, `publish`).
    member: ?ProgressMember,
    /// Bound-store slot of `member` (`Database.listStores`), which tells
    /// apart several stores of one kind; 0 for main and for the whole-set
    /// phases. Migration events of a store report the slot the migrated set
    /// gives it.
    slot: u8 = 0,
    done: u64,
    total: u64,
};

/// Optional progress observer for long-running copy operations.
///
/// `report` runs synchronously on the calling thread, possibly once per
/// copied page batch or verified item, so it should be cheap. It must not call
/// Zova functions on the same database handle. Returning an error
/// (conventionally `error.Interrupt`) cancels the operation through the same
/// failure and cleanup path as any other error at that point.
pub const ProgressCallback = struct {
    context: ?*anyopaque = null,
    report: *const fn (context: ?*anyopaque, progress: Progress) zova_error.Error!void,

    pub fn emit(callback: ?ProgressCallback, progress: Progress) zova_error.Error!void {
        if (callback) |cb| try cb.report(cb.context, progress);
    }
};

/// Options for `Database.backupTo`.
pub const BackupOptions = struct {
    /// Open and validate the destination after copying.
    verify: bool = true,
    /// Receives copy and verify progress.
    progress: ?ProgressCallback = null,
    /// Copy every bound store into its own file beside the destination, as
    /// a set whose stores are not all named `default` is copied, so each
    /// store file keeps every table in it. Without it, a set whose stores
    /// are all named `default` is copied into one file, and the copy fails
    /// with `Misuse` when a store file holds a table Zova does not own.
    store_files: bool = false,
};

/// Options for `Database.compactTo`.
pub const CompactOptions = struct {
    /// Open and validate the destination after compacting.
    verify: bool = true,
    /// Receives copy and verify progress. `VACUUM INTO` runs as one step, so
    /// the main copy reports only its start and end.
    progress: ?ProgressCallback = null,
    /// Copy every bound store into its own file beside the destination, as
    /// a set whose stores are not all named `default` is copied, so each
    /// store file keeps every table in it. Without it, a set whose stores
    /// are all named `default` is copied into one file, and the copy fails
    /// with `Misuse` when a store file holds a table Zova does not own.
    store_files: bool = false,
};

/// Options for `Database.reclaimSpace`.
pub const ReclaimOptions = struct {
    /// Most pages released by this call across every member; 0 releases all
    /// free pages.
    max_pages: u64 = 0,
    /// Pages released per write transaction, so other writers can run in
    /// between. Must be at least 1.
    step_pages: u32 = 1024,
};

/// SQLite `auto_vacuum` mode of one member file.
pub const AutoVacuumMode = enum {
    none,
    full,
    incremental,
};

/// What `Database.reclaimSpace` did for one member file.
pub const ReclaimedMember = struct {
    member: ProgressMember,
    /// Bound-store slot (`Database.listStores`), or 0 for main.
    slot: u8,
    auto_vacuum: AutoVacuumMode,
    page_size: u32,
    /// Free pages released back to the filesystem by this call.
    pages_released: u64,
    /// Free pages still inside the file. Only `zova compact` releases them
    /// when `auto_vacuum` is `none`.
    free_pages_left: u64,
};

/// Members visited by `Database.reclaimSpace`: the main database first, then
/// each attached bound store: the object stores, then the vector stores, then
/// the graph stores, each kind in slot order.
pub const ReclaimResult = struct {
    entries: [1 + max_bound_store_slot]ReclaimedMember = undefined,
    count: usize = 0,

    pub fn members(self: *const ReclaimResult) []const ReclaimedMember {
        return self.entries[0..self.count];
    }
};

/// SQLite WAL checkpoint mode for `Database.checkpoint`.
pub const CheckpointMode = enum {
    /// Copy as many frames as possible without waiting for readers or writers.
    passive,
    /// Wait for writers, then copy every frame unless a reader still needs one.
    full,
    /// As `full`, then wait for readers so the next writer restarts the WAL.
    restart,
    /// As `restart`, then truncate the WAL file to zero bytes.
    truncate,
};

/// What `Database.checkpoint` did for one member file.
pub const CheckpointedMember = struct {
    member: ProgressMember,
    /// Bound-store slot (`Database.listStores`), or 0 for main.
    slot: u8,
    /// The checkpoint could not finish because another handle held a lock it
    /// waited for. Always false for `passive` and for members not in WAL mode.
    busy: bool,
    /// Frames in the WAL file after the checkpoint. Zero when the member is
    /// not in WAL mode.
    wal_frames: u64,
    /// Frames of the WAL file now copied into the database file. Zero when the
    /// member is not in WAL mode.
    checkpointed_frames: u64,
};

/// Members visited by `Database.checkpoint`, in `ReclaimResult` order.
pub const CheckpointResult = struct {
    entries: [1 + max_bound_store_slot]CheckpointedMember = undefined,
    count: usize = 0,

    pub fn members(self: *const CheckpointResult) []const CheckpointedMember {
        return self.entries[0..self.count];
    }
};

/// Options for `restoreBackup`.
pub const RestoreOptions = struct {
    /// Open and validate the restored destination after copying.
    verify: bool = true,
    /// Copy every bound store into its own file beside the destination, as
    /// a set whose stores are not all named `default` is copied, so each
    /// store file keeps every table in it. Without it, a set whose stores
    /// are all named `default` is copied into one file, and the copy fails
    /// with `Misuse` when a store file holds a table Zova does not own.
    /// `restoreBackupToMemory` holds stores inline, so it fails with
    /// `InvalidArgument` when this is set.
    store_files: bool = false,
};

/// Options for `migrateDatabase`.
pub const MigrateOptions = struct {
    /// Open and validate the migrated destination set after copying. Without
    /// it, a source file in which a step builds a table again from its rows is
    /// still checked for damage first.
    verify: bool = true,
    /// Receives copy, migrate, verify, and publish progress. The event after
    /// the destination main database is published follows the commit, so an
    /// error returned from it is ignored.
    progress: ?ProgressCallback = null,
};
