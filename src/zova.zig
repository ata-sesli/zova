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
const Footprint = sqlite.Footprint;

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
pub const CommitProtocolProbe = @import("database/migration.zig").CommitProtocolProbe;
pub const classifyCommitProtocol = @import("database/migration.zig").classifyCommitProtocol;
pub const migration_required_message = @import("database/migration.zig").migration_required_message;

/// The detail of the last error on the calling thread, if that error is
/// `err`: text such as "zova: the bound object_store ... is missing", which
/// the C ABI and the language bindings give as the error's message. Null if
/// Zova recorded none, as for most errors.
///
/// Call it right after the call that returned `err`, on the same thread: a
/// later call can replace the detail. Reading it clears it, also when it
/// belongs to another error. Read it after every error: a detail left unread
/// is returned for a later failure with the same error that recorded none,
/// unless that failure is an open, which clears it first. The text is Zova's
/// memory and stays valid until this thread's next call into Zova.
pub fn takeErrorDetail(err: anyerror) ?[]const u8 {
    const of_open = cwal_set.takeOpenDetail(err);
    const of_refusal = @import("database/filesystem.zig").takeDetail(err);
    return of_open orelse of_refusal;
}

/// Experimental: the WAL name suffix of a file of a replication-enabled set,
/// in place of `-wal` (#359). A file copy of such a set must include it.
pub const replication_wal_suffix = cwal_set.hidden_wal_suffix;

/// Experimental: whether the database file `path` is protected as a file of
/// a replication-enabled set: SQLite's own openers refuse it as not a
/// database, and its WAL is `<path>` + `replication_wal_suffix` (#359).
pub fn isReplicationProtected(path: []const u8) Error!bool {
    return cwal_set.isProtected(path);
}

/// Experimental: opens a set for salvage without changing one of its files
/// (#938). An open repairs the set first, and between `begin` and `end` this
/// thread's opens do that in copies of the files beside the database files.
/// Until `end` every other program gets `Busy` from an open of the set.
pub const UnchangedSource = struct {
    files: ?cwal_set.PrivateFiles = null,

    /// Before the first open of the set of `path`. `copies` names a directory
    /// that does not exist yet: `end` deletes it. Nothing happens for a set
    /// of which another program has a file open: that program repaired it.
    /// If that one salvages the set too, or still repairs it, this waits for
    /// it as an open does, and returns `Busy` if it takes too long.
    /// Nor for a replication standby: its open can apply what it received,
    /// which changes the database files. `CantOpen`, with a detail, if the
    /// files cannot be copied.
    pub fn begin(self: *UnchangedSource, path: [:0]const u8, copies: []const u8) Error!void {
        if (!cwal_set.available or cwal_set.mutated("salvage-in-place")) return;
        if (try cwal_set.hasStandbyDir(path)) return;
        self.files = @as(cwal_set.PrivateFiles, undefined);
        self.files.?.init(path, copies, (OpenOptions{}).busy_timeout_ms) catch |err| {
            const held = err == error.Busy and self.files.?.held;
            self.files = null;
            if (err != error.Busy) return refuseCopies(copies);
            if (held) return error.Busy;
        };
    }

    /// After the first open, successful or not: whether its result counts.
    /// If not, another program has a file of the set open; close what the
    /// open returned, call `end`, and open the set again.
    pub fn opened(self: *UnchangedSource) Error!bool {
        const files = if (self.files) |*files| files else return true;
        if (files.copy_failed) return refuseCopies(files.dir);
        if (files.held) return error.Busy;
        files.opening = false;
        return !files.given_up;
    }

    /// Every handle of the set is closed.
    pub fn end(self: *UnchangedSource) void {
        if (self.files) |*files| files.deinit();
        self.files = null;
    }

    fn refuseCopies(copies: []const u8) Error {
        filesystem.setDetail(error.CantOpen, "the files beside the database files, such as its -wal, cannot be copied to {s}, where salvage reads them so that the source stays unchanged; free some space there, or give the permission to write there and to read them", .{copies});
        return error.CantOpen;
    }
};

/// A prepared transaction's 128-bit id, chosen by its coordinator (#410).
/// An id is never reused, not even after `Database.forgetPrepared`.
pub const PreparedXid = [16]u8;

/// A prepared transaction outstanding on a set (#407, #410): its id, and
/// whether it was prepared on main's installation as it is now. One that
/// is not `installed` was prepared on another installation of the set (a
/// file-level copy, a restore, or a move across file systems): a
/// read-write open is refused while it exists, and only the original
/// installation can resolve it.
pub const PreparedTransaction = cwal_set.PreparedTransaction;

/// A prepared transaction's outcome (#410). `unknown`: neither held nor
/// recorded: never prepared, a prepare that failed before it was durable,
/// or a forgotten outcome. `prepared`: held with no outcome recorded, in
/// doubt until its coordinator resolves it. `committed` and `aborted`: the
/// recorded decision.
pub const PreparedOutcome = cwal_set.PreparedOutcome;

/// What `Database.resolvePrepared` recorded (#410): `outcome` after the
/// call, and whether this call `recorded` it. A repeat of a resolution
/// returns the recorded outcome with `recorded` false; a request for the
/// other decision changes nothing and returns the recorded one too.
/// `unknown` for an id that is neither held nor recorded: nothing is
/// recorded then.
pub const PreparedResolution = cwal_set.PreparedResolution;

/// The commit token of a prepare or a resolution (#418), or why there is
/// none. `available`: a standby whose received position reaches the token
/// has the operation; its cut may not exist yet, so the token alone is no
/// durability, no standby receipt and no failover-safe acknowledgement.
/// `not_replicated`: the set has no source history. `unavailable`: the set
/// replicates, but no token can be shown to cover the operation; that is no
/// failure, no abort and no replication evidence. The call's own result
/// stands in every state; `Database.commitToken` may give a token later.
pub const PreparedToken = cwal_set.PreparedToken;
pub const PreparedTokenState = cwal_set.PreparedTokenState;

/// A coordinator's decision for a prepared transaction (#410).
pub const PreparedDecision = @import("database/types.zig").PreparedDecision;

/// A member of a set that a preparable transaction declares (#410): main,
/// or the bound store `name` of `kind`.
pub const PreparedMember = union(enum) {
    main,
    store: struct { kind: StoreKind, name: []const u8 },
};

/// The members a preparable transaction reads and writes (#410). A member
/// it writes is read too. At least one write.
pub const PreparableScope = struct {
    reads: []const PreparedMember = &.{},
    writes: []const PreparedMember = &.{},
};

/// The prepared transactions outstanding on the set whose main file is
/// `path`, read from its sidecars without opening the set (#410). Free the
/// slice with `allocator`.
pub fn inspectPreparedTransactions(allocator: std.mem.Allocator, path: []const u8) Error![]PreparedTransaction {
    var capacity: usize = 16;
    while (true) {
        const out = try allocator.alloc(PreparedTransaction, capacity);
        const n = cwal_set.listPrepared(path, out) catch |err| {
            allocator.free(out);
            return err;
        };
        if (n <= capacity) return allocator.realloc(out, n) catch out[0..n];
        allocator.free(out);
        capacity = n;
    }
}

/// Retired prepared resources in `<main>-prep/` (#410, #411), for `zova
/// info` and `zova doctor`: the ids that have a `.zprep.tmp` leftover (a
/// prepare that failed before its sidecar became durable, removed by the
/// next opener that has the set alone) or a `.zprep-retired` file (the
/// sidecar of a resolved prepare on a replication-enabled set, kept until
/// its history no longer needs it), each id counted once even if it has
/// both. Live `.zprep` sidecars, the outstanding prepares, are never
/// counted. The count is diagnostic only: no file is removed because of
/// it.
pub fn retiredPreparedSidecars(path: []const u8) Error!usize {
    return cwal_set.retiredPrepared(path);
}

/// Open a Zova file read-only through SQLite, outside any protocol, as a
/// diagnostic read; a file of a replication-enabled set is read through the
/// CWAL VFS, which SQLite's own openers cannot (#359).
pub fn openSqliteReadOnly(path: [:0]const u8) Error!sqlite.Database {
    return cwal_set.openReadOnly(path);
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

const prepare_savepoint = "zova_prepare";
const batch_mutation_savepoint = @import("database/types.zig").batch_mutation_savepoint;

const BatchMutationScope = @import("database/types.zig").BatchMutationScope;

const bundled_extensions = @import("database/types.zig").bundled_extensions;
const bundled_recoveries = @import("database/types.zig").bundled_recoveries;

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
    /// Where the writer saves: a bound object store, or main.
    view: ObjectStoreView,

    pub fn write(self: *ObjectWriter, bytes: []const u8) Error!void {
        return self.inner.write(bytes);
    }

    /// Save the object and return its id. Fails with `BoundStoreNotFound`,
    /// and saves nothing, when a bind, a split or an unbind moved the set's
    /// objects elsewhere since the writer was opened (#663): cancel it and
    /// write the object again with a new writer. `write` can fail the same
    /// way when it stores chunks.
    pub fn finish(self: *ObjectWriter) Error!ObjectId {
        if (self.view.slot == 0) return self.inner.finish();
        const schema = self.inner.storage_schema;

        const sqlite_db = &self.view.db.sqlite_db;
        const owns_transaction = !hasActiveTransaction(sqlite_db);
        var committed = false;
        if (owns_transaction) try sqlite_db.beginDeclared(.member(schema.slot));
        errdefer if (owns_transaction and !committed) sqlite_db.rollback() catch {};

        const id = try self.inner.finish();
        try incrementBoundEpoch(sqlite_db, .object, &schema);

        if (owns_transaction) try sqlite_db.commit();
        committed = true;
        return id;
    }

    /// Cancel an unfinished writer and remove the chunks it stored that no
    /// object uses, also from the store a split moved them to.
    pub fn cancel(self: *ObjectWriter) Error!void {
        self.inner.cancel() catch |err| {
            if (err != error.BoundStoreNotFound) return err;
            // The file of an unbound store is not the set's to change, and
            // only a set's first object store can come from a split.
            const db = self.view.db;
            const moved_to = if (self.view.slot == 0) db.onlyObjectStore() else null;
            if (moved_to) |view| {
                self.view = view;
                self.inner.storage_schema = (try view.store()).?.schema;
                self.inner.allow_active_transactions = true;
                self.inner.guard = view.writerGuard();
                return self.inner.cancel();
            }
            self.inner.closed = true;
        };
    }

    pub fn deinit(self: *ObjectWriter) void {
        if (!self.inner.closed) self.cancel() catch {};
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

pub const SplitObjectStoreCounts = @import("database/types.zig").SplitObjectStoreCounts;

pub const SplitObjectStoreResult = @import("database/types.zig").SplitObjectStoreResult;

/// Information about the optional vector store bound to a main `.zova` file.
///
/// Single-file Zova remains the default. This struct is returned only when a
/// main database has explicitly been bound to one external vector store.
pub const BoundVectorStoreInfo = @import("database/types.zig").BoundVectorStoreInfo;

pub const SplitVectorStoreCounts = @import("database/types.zig").SplitVectorStoreCounts;

pub const SplitVectorStoreResult = @import("database/types.zig").SplitVectorStoreResult;

/// Information about the optional graph store bound to a main `.zova` file.
pub const BoundGraphStoreInfo = @import("database/types.zig").BoundGraphStoreInfo;

pub const SplitGraphStoreCounts = @import("database/types.zig").SplitGraphStoreCounts;

pub const SplitGraphStoreResult = @import("database/types.zig").SplitGraphStoreResult;

/// Options for opening an existing `.zova` database.
pub const OpenOptions = @import("database/types.zig").OpenOptions;

const ExtensionOpenMode = @import("database/types.zig").ExtensionOpenMode;

/// Moves, options and result for `Database.relocateStores`.
pub const StoreMove = @import("database/bound_stores.zig").StoreMove;
pub const RelocateOptions = @import("database/types.zig").RelocateOptions;
pub const LostStore = @import("database/bound_stores.zig").LostStore;
pub const DropLostStoresOptions = @import("database/types.zig").DropLostStoresOptions;
pub const DropLostStoresResult = @import("database/types.zig").DropLostStoresResult;
pub const PreparedChoice = @import("database/types.zig").PreparedChoice;
pub const RelocateResult = @import("database/types.zig").RelocateResult;

/// Options for `Database.backupTo`.
pub const BackupOptions = @import("database/types.zig").BackupOptions;

/// Options for `Database.compactTo`.
pub const CompactOptions = @import("database/types.zig").CompactOptions;

/// Options and results for `Database.reclaimSpace`.
pub const ReclaimOptions = @import("database/types.zig").ReclaimOptions;
pub const ReclaimResult = @import("database/types.zig").ReclaimResult;
pub const ReclaimedMember = @import("database/types.zig").ReclaimedMember;
pub const AutoVacuumMode = @import("database/types.zig").AutoVacuumMode;

/// Checkpoint types for `Database.checkpoint`.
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
/// The source is read as plain SQLite and is never mutated: commits in its
/// `-wal` are copied and stay there (#805). The one exception is a rollback
/// journal that a crash left: SQLite first rolls the unfinished transaction
/// back, as at any open. A Zova database or store fails with
/// `ZovaNameConflict` before SQLite opens it for writing, or after that
/// rollback, when its schema can't be read without it.
///
/// The destination must use the `.zova` extension and must not already exist.
/// On native builds it is a CWAL set, and its `application_id` is the
/// protocol's, not the source's. Source schema objects with `_zova_` names are
/// rejected because that namespace is reserved for Zova-owned metadata inside
/// `.zova` files. The destination gets its name once it is complete, as
/// `backupTo` describes.
///
/// Fails with `DestinationExists`, before it writes anything, when a deleted
/// database left a non-empty `-wal` or `-journal`, a `-prep` directory with an
/// unresolved prepared transaction, a `-zwal` with commits, or the `-node`,
/// `-repl` or `-standby` of a replicating database or standby at `dest_path`,
/// as `Database.backupTo` does.
pub fn convertSqliteToZova(source_path: [:0]const u8, dest_path: [:0]const u8) Error!void {
    var files: CopyFiles = try .init(dest_path, .convert);
    defer files.deinit();

    try ensureSourcePathExists(source_path);

    try filesystem.refuseEmptied(source_path, error.NotZovaDatabase);
    if (try isZovaFile(source_path)) return refuseZovaSource(source_path);
    var source = try sqlite.Database.open(source_path);
    if (!cwal_set.mutated("convert-checkpoints-source")) filesystem.keepWal(&source);
    defer filesystem.closeUnchanged(&source);

    try rejectReservedZovaNames(&source);

    try files.create();
    {
        var dest = try sqlite.Database.open(files.main.unfinished);
        defer dest.deinit();

        try backupMainDatabase(&source, &dest);
        try initializeZovaSchema(&dest);
        // The backup copies the source's journal mode; every native Zova
        // file uses WAL (#292, #293).
        if (!@import("database/paths.zig").wasm_opfs and !wal_mode.mutated(.convert_skips_wal)) try wal_mode.enable(&dest, "main");
    }

    {
        var validated = try Database.openUnfinishedCopy(files.main.unfinished, bundledExtensionRegistry());
        defer validated.deinit();
    }
    cwal_set.hit("copy-verified");
    try files.enableCwal();
    cwal_set.hit("copy-finished");
    try files.publish();
}

/// Whether the database file at `path` is Zova's, as its header or its own
/// pages show without a lock and without its WAL (#805). Changes no file, so
/// not a Zova set either whose recovery is due: plain SQLite knows no commit
/// across files, and would keep main's part of one that died.
fn isZovaFile(path: [:0]const u8) Error!bool {
    if (cwal_set.mutated("convert-opens-zova-file")) return false;
    if (try commit_protocol.rawFlagSet(path) or try cwal_set.isProtected(path)) return true;
    // Stores and older formats have no mark in the header.
    if (!filesystem.opens_immutable) return false;
    var db = filesystem.openImmutable(path) catch return false;
    defer db.deinit();
    // The file can be torn while another connection writes it, or while a
    // rollback journal is due. `rejectReservedZovaNames` refuses it then.
    return tableExists(&db, "_zova_meta") catch false;
}

fn refuseZovaSource(path: []const u8) Error {
    filesystem.setDetail(error.ZovaNameConflict, "{s} is a Zova database or store already, not a plain SQLite database; nothing was converted and nothing was changed", .{path});
    return error.ZovaNameConflict;
}

/// Restore a backup `.zova` file into a new destination `.zova` file.
///
/// This uses SQLite's online backup API and never overwrites an existing
/// destination. The source must already be a valid current-format Zova file.
/// It can also be one without CWAL: a backup or a set that Zova 2.0.0-alpha.1
/// wrote in plain WAL mode, or a file exported by the browser package.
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

    var raw = try filesystem.openExisting(path, .read_only);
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
    errdefer abandonNotifications(&raw, notifications);
    return .{ .sqlite_db = raw, .notifications = notifications, .raw_chunk_table = raw_chunk_table };
}

/// Restore a backup `.zova` file with process-registered extension code.
pub fn restoreBackupWithExtensions(source_path: [:0]const u8, dest_path: [:0]const u8, options: RestoreOptions, registry: ExtensionRegistry) Error!void {
    var source = try Database.openCopySource(source_path, registry, .enforce);
    defer source.deinit();

    try source.backupTo(dest_path, .{ .verify = options.verify, .store_files = options.store_files });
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
    if (options.store_files) {
        filesystem.setDetail(error.InvalidArgument, "an in-memory restore holds every store inline; it cannot copy store files", .{});
        return error.InvalidArgument;
    }

    var source = try Database.openCopySource(source_path, registry, .enforce);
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
/// source set offline; main and every store are locked for the duration of the
/// copy. A 1.x source file in WAL mode that this process cannot write cannot
/// be locked and gives `ReadOnly`; `takeErrorDetail` names it.
///
/// The destination is storage format 16, and on native builds a CWAL set. A
/// format-16 database without CWAL, such as a plain-WAL set of
/// 2.0.0-alpha.1 or a file exported by the browser package, is a source of
/// a native build as well (`migrateWithoutCwal`). A Zova 1.6.0 cwal-1 set is accepted when
/// every member's `-wal` is absent or empty; it is read through immutable
/// connections while the 1.6.0 writer lock is held. `NoMigrationPath` for a
/// readable source is explained by `migrationRefusal`.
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
    const check_source = if (migration_impl.converts_to_cwal) &checkCopySource else null;
    return planMigrationSet(allocator, source_path, destination_path, options.verify, registry, bundledExtensionRegistry(), check_source);
}

fn checkCopySource(path: [:0]const u8, registry: ExtensionRegistry) Error!void {
    var source = try Database.openCopySource(path, registry, .inspect);
    source.deinit();
}

pub const MigrationPlan = @import("database/migration.zig").MigrationPlan;
pub const MigrationPlanMember = @import("database/migration.zig").MigrationPlanMember;
pub const MigrationMemberSizes = @import("database/migration.zig").MigrationMemberSizes;
pub const MigrationPlanExtension = @import("database/migration.zig").MigrationPlanExtension;
pub const MigrationPreflight = @import("database/migration.zig").MigrationPreflight;
const planMigrationSet = @import("database/migration.zig").planMigrationSet;
const migration_impl = @import("database/migration.zig");
const damaged_store = @import("database/damaged_store.zig");
pub const MigrationRefusal = migration_impl.MigrationRefusal;
/// Why migrating `source_path` returned `NoMigrationPath`: already a Zova 2
/// database, or a cwal-1 set with unrecovered transactions. Reads the source
/// again without writing it; null when neither applies now.
pub const migrationRefusal = migration_impl.migrationRefusal;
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
    // A main carrying the CWAL flag is a cwal-1 set (1.6.0
    // `-Dexperimental-cwal`), read through immutable connections, or a cwal-2
    // set, which is already a Zova 2 database. A build without CWAL cannot
    // read either.
    const access = try migration_impl.sourceAccess(source_path);
    if (access == .immutable) try migration_impl.requireCwal1Source(source_path);

    // Fast classification before touching destinations so unsupported sources
    // are rejected without creating anything.
    const early = try classifyMigrationSource(source_path, access);
    if (early.compatibility == .current and access == .read_only and migration_impl.converts_to_cwal) {
        return migrateWithoutCwal(source_path, destination_path, options, registry);
    }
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
    // contend with it. Every store gets a lock of its own before it is read:
    // a 1.x write that changes only stores does not take main's (#770).
    //
    // Destination reservation happens under the same lock; existing
    // destinations are still rejected before anything is copied.
    //
    // Immutable connections take no locks, so a cwal-1 source is held by
    // the 1.6.0 writer exclusion instead, and checked clean under it: every
    // member's `-wal` absent or empty (2.0 has no cwal-1 recovery).
    {
        var locks: migration_impl.SourceLocks = .{};
        defer locks.release();
        var cwal1_lock: migration_impl.Cwal1WriterLock = .{};
        defer cwal1_lock.release();
        switch (access) {
            .read_only => try locks.lockLegacy(source_path),
            .immutable => {
                cwal1_lock = try migration_impl.Cwal1WriterLock.acquire(source_path);
                try migration_impl.requireEmptyWal(source_path);
            },
        }

        // Plan from the locked stable state.
        collectMigrationBindings(allocator, source_path, access, &bindings, &binding_count) catch |err| return migration_impl.damagedSource(err, source_path, null);
        if (access == .immutable) {
            for (bindings[0..binding_count]) |binding| try migration_impl.requireEmptyWal(binding.store_path);
        }

        main_final = try allocator.dupeSentinel(u8, destination_path, 0);
        // Every destination member is a sibling of main, in one directory.
        try filesystem.requireWritableLocal(main_final.?);
        if (cwal_set.available) try filesystem.requireNewCwal(main_final.?, .main);
        // Like a copy, a migrated file does not go beside what a deleted
        // database left: SQLite would replay its WAL into the file, and
        // beside its prepares or replication state the set does not open.
        // The reserved names keep new files away until publication.
        try @import("database/copy_files.zig").checkName(main_final.?, null);
        publication = try @import("database/migration_publication.zig").Publication.init(allocator, destination_path);
        try publication.?.reserve(0, main_final.?);
        for (bindings[0..binding_count], 1..) |*binding, index| {
            const sibling = try migrationSiblingPath(allocator, destination_path, binding.suffix);
            allocator.free(binding.final_path);
            binding.final_path = sibling;
            if (cwal_set.available) try filesystem.requireNewCwal(sibling, .store);
            try @import("database/copy_files.zig").checkName(sibling, main_final.?);
            try publication.?.reserve(index, binding.final_path);
        }
        if (fault_hook) |hook| try hook(.after_destination_reservation);

        if (access == .read_only) for (bindings[0..binding_count]) |binding| {
            locks.lockLegacy(binding.store_path) catch |err| {
                // The preflight says what is wrong with a missing or invalid
                // store.
                if (err != error.ReadOnly) try preflightMigrationSet(source_path, access, source_format_version, bindings[0..binding_count]);
                return err;
            };
        };

        // Preflight the whole set under the locks: exact source schema plus
        // every recorded store's identity, role, epoch, schema, and
        // cross-checked IDs.
        try preflightMigrationSet(source_path, access, source_format_version, bindings[0..binding_count]);

        // Stage, copy-forward, and transform every member in the exclusively
        // owned recovery directory. Copy and migration are separate phases
        // with their own fault boundaries.
        main_staging = try publication.?.stage(0);
        {
            var main_copy_source = try migration_impl.openMigrationSource(source_path, access);
            defer main_copy_source.deinit();
            try copyForwardMember(&main_copy_source, main_staging.?, options.progress, .main, 0);
            if (fault_hook) |hook| try hook(.after_main_copy);
        }
        try migration_impl.checkStagedCopy(main_staging.?, source_path, options.verify);
        {
            var staged = try sqlite.Database.open(main_staging.?);
            defer staged.deinit();
            try runMigrationsToCurrentReporting(&staged, options.progress, .main, 0);
            try migration_impl.setStagedWal(&staged);
            if (fault_hook) |hook| try hook(.after_main_migration);
        }
        for (bindings[0..binding_count], 1..) |*binding, index| {
            const staged_path = try publication.?.stage(index);
            allocator.free(binding.staging_path);
            binding.staging_path = staged_path;
            binding.staged = true;
            const member = std.meta.stringToEnum(ProgressMember, binding.role) orelse return error.BoundStoreInvalid;
            // Format 16 gives the migrated stores slots 1, 2, 3 in this order
            // (`migrateFormat15To16`).
            const slot: u8 = @intCast(index);
            var store_source = try migration_impl.openMigrationSource(binding.store_path, access);
            defer store_source.deinit();
            try copyForwardMember(&store_source, binding.staging_path, options.progress, member, slot);
            if (fault_hook) |hook| try hook(.after_store_copy);
            {
                var copy = try sqlite.Database.open(binding.staging_path);
                defer copy.deinit();
                try migration_impl.repairCopiedEpoch(&copy, .{ .key = binding.epoch_key, .value = binding.epoch, .store_path = binding.store_path, .exact = true, .salvageable = false });
            }
            // After the repair: this check refuses the damage that it repairs.
            try migration_impl.checkStagedCopy(binding.staging_path, binding.store_path, options.verify);
            var staged = try sqlite.Database.open(binding.staging_path);
            defer staged.deinit();
            try runMigrationsToCurrentReporting(&staged, options.progress, member, slot);
            try migration_impl.setStagedWal(&staged);
            if (fault_hook) |hook| try hook(.after_store_migration);
        }
        if (access == .immutable) try cwal1_lock.requireNoWriter(source_path);
    }

    // Verify the staged set with bindings pointing at staging paths, then
    // rewrite only the destination binding paths for publication.
    try rebindMigrationSet(main_staging.?, bindings[0..binding_count], .staging);
    if (options.verify) {
        var staged = try Database.openUnfinishedCopy(main_staging.?, registry);
        defer staged.deinit();
        try verifyCurrentDatabase(&staged, options.progress);
        if (fault_hook) |hook| try hook(.after_validation);
    }
    try rebindMigrationSet(main_staging.?, bindings[0..binding_count], .final);
    // Enable cwal-2 on the staged set with plain SQLite, which
    // leaves every WAL truncated and creates no CWAL sidecar or ownership
    // record; the first open at the final path creates them. Verification
    // ran above on the plain-WAL set: enabling only adds marker tables, the
    // `commit_protocol` key and the application_id.
    if (cwal_set.available) {
        try migration_impl.enableStagedCwal(main_staging.?, bindings[0..binding_count]);
    }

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

/// Migrate a format-16 database without CWAL: it is copied as `backupTo`
/// copies it, into a CWAL set with every store in a file of its own when the
/// source has store files. Nothing of the source changes, and no other handle commits
/// to it meanwhile.
// badbox-ignore zig/copy-with-undecided-rows: only a CWAL set has prepared transactions
fn migrateWithoutCwal(source_path: [:0]const u8, destination_path: [:0]const u8, options: MigrateOptions, registry: ExtensionRegistry) Error!void {
    try filesystem.requireWritableLocal(destination_path);
    try filesystem.requireNewCwal(destination_path, .main);
    var locks: migration_impl.SourceLocks = .{};
    defer locks.release();
    try locks.acquire(source_path);
    var source = try Database.openCopySource(source_path, registry, .inspect);
    defer source.deinit();
    var files: CopyFiles = try .init(destination_path, .copy);
    defer files.deinit();
    try source.copySetPages(&files, true, options.progress);
    var stores = try source.listStoresWithoutEpochs(std.heap.c_allocator);
    defer stores.deinit(std.heap.c_allocator);
    const plain_wal = try isPlainWalSet(&source.sqlite_db, stores.items);
    for (files.stores[0..files.count]) |*file| for (stores.items) |*store| {
        if (store.kind != file.kind or !std.mem.eql(u8, store.name, file.name)) continue;
        var copy = try sqlite.Database.open(file.unfinished);
        defer copy.deinit();
        try migration_impl.repairCopiedEpoch(&copy, .{ .key = store.kind.epochKey(), .value = store.epoch, .store_path = store.path, .exact = !plain_wal, .salvageable = true });
    };
    try source.finishCopy(&files, options.verify, options.progress);
}

/// Browser OPFS migration stage: the pool cannot rename or link files, so
/// filesystem publication cannot run there. Copy, migrate and verify a
/// single-file source into `destination_path` in the same pool and emit no
/// publish events; the browser runtime publishes the verified copy over the
/// source in one journaled SQLite transaction. Bound-store sets are rejected.
// badbox-ignore zig/migration-store-unlocked, zig/source-opened-checkpoints: a source with stores is refused, and main is locked; the browser has no WAL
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
        try collectMigrationBindings(allocator, source_path, .read_only, &bindings, &binding_count);
        if (binding_count != 0) return error.BoundStoreInvalid;
        try preflightMigrationSet(source_path, .read_only, source_format_version, bindings[0..0]);

        var copy_source = try filesystem.openExisting(source_path, .read_only);
        defer copy_source.deinit();
        try copyForwardMember(&copy_source, destination_path, options.progress, .main, 0);
    }
    try migration_impl.checkStagedCopy(destination_path, source_path, options.verify);
    {
        var staged = try sqlite.Database.open(destination_path);
        defer staged.deinit();
        try runMigrationsToCurrentReporting(&staged, options.progress, .main, 0);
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

/// `deinitNotifications` while the connection, whose open failed, still runs
/// statements.
fn abandonNotifications(db: *sqlite.Database, hub: *notify_impl.Hub) void {
    db.setTransactionObserver(null) catch {};
    deinitNotifications(hub);
}

pub fn bundledExtensionRegistry() ExtensionRegistry {
    return .{ .extensions = &bundled_extensions, .recoveries = &bundled_recoveries };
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
const wal_mode = @import("database/wal.zig");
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
    /// Attached bound stores, indexed by slot - 1.
    stores: [max_bound_store_slot]?*BoundStore = @splat(null),
    /// Next `BoundStore.generation`. Views name their handle, so a counter
    /// per handle is enough to tell a store from one bound later at its slot.
    next_store_generation: u64 = 1,
    /// Under CWAL, the cwal connection's membership generation `stores`
    /// was last brought in line with (`syncStores`, #295), each store's
    /// attach serial then, and the stores replaced since, kept allocated
    /// until the handle closes because a call may still hold one.
    stores_generation: u64 = 0,
    stores_synced: bool = false,
    store_serials: [max_bound_store_slot]u32 = @splat(0),
    retired_stores: std.ArrayList(*BoundStore) = .empty,
    /// Set by the C ABI for one call made through a store view: calls of
    /// the view's kind that name no store go to the view's store, and calls
    /// of another kind fail with `Misuse`. Zig callers use `storeView`.
    call_route: ?StoreView = null,
    main_graph_edge_types: graph_impl.GraphEdgeTypeCache = .{},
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
    /// The CWAL set handle that owns `sqlite_db` (database/cwal_set.zig).
    /// Null on an in-memory database, on read-only media, on a database
    /// without CWAL opened to read or convert it, and in the browser.
    cwal_conn: ?*cwal_set.Conn = null,
    /// How this handle was opened, so a replication transition can open the
    /// set again. Null on handles that cannot make one.
    reopen: ?Reopen = null,
    /// Data versions `hasChanged` saw last, one per set member in
    /// `setMembers` order. `change_member_count` 0: never looked.
    change_versions: [max_set_members]u32 = @splat(0),
    change_member_count: u8 = 0,
    /// The handle cannot write (`isReadOnly`).
    read_only: bool = false,
    /// The open transaction was begun by `beginPreparable` (#410).
    preparable: bool = false,
    /// A CWAL set opened with `immutable=1` on read-only media, outside the
    /// CWAL engine (#296). `cwal_conn` is null on such a handle.
    immutable_cwal: bool = false,
    /// `openRefusedCwalSetForSalvageWithExtensions` opened this handle.
    salvage: bool = false,
    /// The change tracker this handle attached at open (#413): a
    /// connection that writes a tracked table needs one. Null on a standby,
    /// in a build without tracking, after `detachTracker`, or when the
    /// attach failed (`tracker_error`); tracked writes are refused then.
    tracker: ?*change_tracking.Tracker = null,
    tracker_error: ?Error = null,

    const Reopen = struct { options: OpenOptions, extension_mode: ExtensionOpenMode };

    /// Create a new initialized `.zova` database.
    ///
    /// This never overwrites an existing file. The file is initialized with the
    /// private `_zova_meta` table, the current format version, and the required
    /// object, vector, graph, key-value, and extension registry schemas. A
    /// native file is written as `<its name>.<random>.unfinished` and renamed
    /// once it is complete; a crash can leave such a file, which can be deleted.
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
    ///
    /// Fails with `DestinationExists`, and writes nothing, when a deleted
    /// database left one of these at `path`: a non-empty `-wal` or `-journal`,
    /// a `-prep` directory with an unresolved prepared transaction, a
    /// `-standby`, a `-repl`, or a `-node` together with a `-zwal` that holds
    /// commits. The message names it.
    // badbox-ignore zig/new-file-under-final-name: only in memory or in the browser, which cannot rename a file
    pub fn createWithOptionsAndExtensions(path: [:0]const u8, options: CreateOptions, registry: ExtensionRegistry) Error!Database {
        try registry.validate();
        try validateCreateOptions(options);
        const memory = isMemoryPath(path);
        if (!memory) {
            if (!isZovaPath(path)) return error.NotZovaPath;
            // A network filesystem is refused, and read-only media cannot
            // hold a new database (#296).
            try filesystem.requireWritableLocal(path);
            if (cwal_set.available) try filesystem.requireNewCwal(path, .main);

            if (!@import("database/paths.zig").wasm_opfs) return createNative(path, options, registry);
            try @import("database/paths.zig").reserveDestinationZovaFile(path);
        }

        var raw = try sqlite.Database.open(path);
        // Until `db` below owns them: its deinit frees both.
        var raw_owned = true;
        errdefer if (raw_owned) raw.deinit();

        try applyCreateOptions(&raw, options);
        try enableIncrementalAutoVacuum(&raw);
        try enableForeignKeys(&raw);
        try initializeZovaSchema(&raw);
        try vector_sql.register(&raw);
        try graph_sql.register(&raw);
        try extension_impl.registerSqlForInstalled(&raw, registry);
        const notifications = try initNotifications(&raw);
        errdefer if (raw_owned) abandonNotifications(&raw, notifications);
        var db: Database = .{
            .sqlite_db = raw,
            .notifications = notifications,
            .extension_registry = registry,
            .reopen = if (memory) null else .{ .options = .{}, .extension_mode = .enforce },
        };
        raw_owned = false;
        db.attachTracker();
        return db;
    }

    /// Create a database file: under a temporary name until it is complete,
    /// so a crash leaves nothing at `path` that looks like a database (#687).
    /// It is in WAL mode and a one-member CWAL set (#293).
    fn createNative(path: [:0]const u8, options: CreateOptions, registry: ExtensionRegistry) Error!Database {
        var files: CopyFiles = try .init(path, .create);
        defer files.deinit();
        try files.create();
        {
            var raw = try sqlite.Database.open(files.main.unfinished);
            defer raw.deinit();
            try applyCreateOptions(&raw, options);
            try enableIncrementalAutoVacuum(&raw);
            try initializeZovaSchema(&raw);
            try migration_impl.setStagedWal(&raw);
        }
        cwal_set.hit("create-initialized");
        try files.enableCwal();
        try files.publish();
        return openWithOptionsAndExtensions(path, .{}, registry);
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
    ///
    /// On native builds every database uses the cross-file commit protocol.
    /// One of the current format without it, which 2.0.0-alpha.1 could write
    /// and the browser package exports, fails with `MigrationRequired`, as a
    /// 1.x database does: `migrateDatabase` writes a copy that opens.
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
        return openInternal(path, options, registry, .enforce);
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
        return openInternal(path, options, registry, .inspect);
    }

    /// Open a database for diagnostic extension metadata inspection with
    /// process-registered extension code available to explicit checks.
    /// Forces read-only inspection; normal extension hooks are not run.
    /// It also reads a database without the cross-file commit protocol,
    /// which `open` refuses.
    pub fn openForExtensionInspectionWithExtensions(path: [:0]const u8, options: OpenOptions, registry: ExtensionRegistry) Error!Database {
        filesystem.clearDetail();
        try registry.validate();
        if (!isZovaPath(path)) return error.NotZovaPath;
        return openPathAs(path, .{
            .read_only = true,
            .busy_timeout_ms = options.busy_timeout_ms,
        }, registry, .inspect, .read);
    }

    fn openInternal(path: [:0]const u8, requested: OpenOptions, registry: ExtensionRegistry, extension_mode: ExtensionOpenMode) Error!Database {
        // A failed open reports no detail that an earlier call left unread.
        filesystem.clearDetail();
        try registry.validate();
        if (!isZovaPath(path)) return error.NotZovaPath;
        return openPathAs(path, requested, registry, extension_mode, .refuse);
    }

    /// Open the source of a restore or a migration read-only. Unlike `open`,
    /// this also reads a set in the rollback journal mode, such as a file
    /// exported by the browser package (#687). Not public.
    pub fn openCopySource(path: [:0]const u8, registry: ExtensionRegistry, extension_mode: ExtensionOpenMode) Error!Database {
        filesystem.clearDetail();
        try registry.validate();
        if (!isZovaPath(path)) return error.NotZovaPath;
        return openPathAs(path, .{ .read_only = true }, registry, extension_mode, .read);
    }

    /// Open an unfinished copy, which is not a CWAL set yet, to verify it.
    fn openUnfinishedCopy(path: [:0]const u8, registry: ExtensionRegistry) Error!Database {
        var db = try openPathAs(path, .{ .read_only = true }, registry, .enforce, .read);
        errdefer db.deinit();
        try migration_impl.acceptAnyCollation(&db.sqlite_db);
        return db;
    }

    /// Open a database file of any name. `without_cwal` says what to do with
    /// one that is not a CWAL set.
    fn openPathAs(path: [:0]const u8, requested: OpenOptions, registry: ExtensionRegistry, extension_mode: ExtensionOpenMode, without_cwal: WithoutCwal) Error!Database {
        var look: cwal_set.Look = .init(requested.busy_timeout_ms);
        defer look.release();
        while (true) return openPathOnce(path, requested, registry, extension_mode, without_cwal, &look) catch |err| {
            // Another handle has the set alone, to relocate a store for
            // example, and can change anything read so far, or did. This one
            // holds nothing of the set now, so that the other can finish
            // (#791).
            if (look.again(path, err)) continue;
            const refused = look.gaveUp(err);
            damaged_store.name(refused, path, &.{});
            return refused;
        };
    }

    fn openPathOnce(path: [:0]const u8, requested: OpenOptions, registry: ExtensionRegistry, extension_mode: ExtensionOpenMode, without_cwal: WithoutCwal, look: *cwal_set.Look) cwal_set.OpenError!Database {
        look.begin();
        try ensurePathExists(path);
        if (!requested.read_only) try refuseWritableStandby(path);
        // Where main lives decides how it opens (#296): never on a network
        // filesystem; read-only, with no status, on read-only media, in a
        // read-only directory, or when main itself is not writable.
        var options = requested;
        options.read_only = true;
        switch (try filesystem.classifyParent(path)) {
            .network => |name| return filesystem.networkError(std.fs.path.dirname(path) orelse ".", name),
            .read_only_filesystem => {
                // `immutable=1` reads every member outside the CWAL VFS,
                // which a protected file needs (#359).
                if (try cwal_set.isProtected(path)) {
                    filesystem.setDetail(error.ReadOnly, "{s} is a replication-enabled set on a read-only filesystem, which Zova does not open; disable replication on writable media first", .{path});
                    return error.ReadOnly;
                }
                return openPlain(path, options, registry, extension_mode, without_cwal, true, look);
            },
            // Without a WAL there are no files a reader must find.
            .read_only_directory => if (without_cwal != .read or try cwal_set.isProtected(path) or try wal_mode.fileIsWal(path)) try requireReaderFiles(path),
            .local_writable => if (filesystem.isWritable(path)) {
                options.read_only = requested.read_only;
            },
        }
        if (try commit_protocol.rawFlagSet(path)) {
            if (!cwal_set.available) return error.UnsupportedZovaVersion;
            if (without_cwal != .read or !try migration_impl.leftCwal(path)) {
                return openCwal(path, options, registry, extension_mode, null, null, look);
            }
        }
        return openPlain(path, options, registry, extension_mode, without_cwal, false, look);
    }

    /// A replication standby (#363) has a sidecar directory,
    /// `<main>-standby`. Only its `replication.Standby` handle writes to
    /// it; ordinary handles open it read-only until `Standby.promote`
    /// (#365) renames the directory.
    fn refuseWritableStandby(path: []const u8) Error!void {
        if (!try cwal_set.hasStandbyDir(path)) return;
        filesystem.setDetail(error.ReplicationStandby, "the database is a replication standby; open it read-only or promote it", .{});
        return error.ReplicationStandby;
    }

    /// `ReadOnly` unless `member`'s `-wal` is absent or empty: `immutable=1`
    /// would ignore what it holds.
    fn requireRecovered(member: []const u8) Error!void {
        migration_impl.requireEmptyWal(member) catch |err| switch (err) {
            error.NoMigrationPath => {
                filesystem.setDetail(error.ReadOnly, "the database has uncommitted recovery work and the medium is read-only; open it once on writable media", .{});
                return error.ReadOnly;
            },
            else => return err,
        };
    }

    /// Check a bound store before it is attached with `immutable=1`: it
    /// must be on read-only media too, with an empty `-wal`.
    fn immutableMember(member: []const u8) Error!void {
        switch (try filesystem.classifyParent(member)) {
            .read_only_filesystem => {},
            .network => |name| return filesystem.networkError(std.fs.path.dirname(member) orelse ".", name),
            else => {
                filesystem.setDetail(error.ReadOnly, "main is on a read-only filesystem but its store {s} is not; a set opens read-only on read-only media only when every member is on it", .{member});
                return error.ReadOnly;
            },
        }
        try requireRecovered(member);
    }

    /// A read-only open in a directory this process cannot write in goes
    /// through the normal reader path, which cannot create its files there:
    /// each must exist already (#296), else `ReadOnly` names the missing
    /// one. A CWAL reader also opens its sidecars and each `-wal` for
    /// writing (the shared page, member ownership and recovery), so under
    /// CWAL these must be writable too.
    fn requireReaderFiles(path: [:0]const u8) Error!void {
        const cwal = try commit_protocol.rawFlagSet(path);
        var members: std.ArrayList([:0]u8) = .empty;
        defer {
            for (members.items) |member| std.heap.c_allocator.free(member);
            members.deinit(std.heap.c_allocator);
        }
        try members.append(std.heap.c_allocator, try std.heap.c_allocator.dupeSentinel(u8, path, 0));
        {
            // Main's database file lags its WAL while another process writes
            // the set, and a checkpoint that copies only part of the WAL
            // leaves it torn (#356). A torn file names no member reliably:
            // check main's files alone, and let the open list the members.
            var db = try cwal_set.openImmutable(path);
            defer db.deinit();
            if (loadBoundStoreRows(std.heap.c_allocator, &db)) |loaded| {
                var rows = loaded;
                defer rows.deinit(std.heap.c_allocator);
                for (rows.items) |row| try members.append(std.heap.c_allocator, try std.heap.c_allocator.dupeSentinel(u8, row.path, 0));
            } else |err| if (!mayBeTorn(err)) return err;
        }
        const dir = std.fs.path.dirname(path) orelse ".";
        for (members.items, 0..) |member, index| {
            // A store the file still lists after its unbind can be gone.
            if (index != 0 and !filesystem.canAccess(member, .{})) continue;
            const suffixes: []const []const u8 = if (!cwal)
                &.{ "-wal", "-shm" }
            else if (index == 0)
                &.{ "-wal", "-shm", "-cwal-mgate", "-cwal-own", "-cwal-gate", "-cwal-alive", "-cwal-lock", "-cwal-snap" }
            else
                &.{ "-wal", "-shm", "-cwal-mgate", "-cwal-own" };
            // A protected member's WAL has the hidden name (#359).
            const protected = cwal and try cwal_set.isProtected(member);
            for (suffixes) |listed| {
                const suffix = if (protected and std.mem.eql(u8, listed, "-wal")) cwal_set.hidden_wal_suffix else listed;
                var buffer: [std.c.PATH_MAX]u8 = undefined;
                const file = std.fmt.bufPrintSentinel(&buffer, "{s}{s}", .{ member, suffix }, 0) catch return error.CantOpen;
                if (!filesystem.canAccess(file, .{})) {
                    filesystem.setDetail(error.ReadOnly, "the directory {s} is not writable and {s} is missing; open the database once where it can be written", .{ dir, file });
                    return error.ReadOnly;
                }
                if (cwal and !std.mem.eql(u8, suffix, "-shm") and !filesystem.isWritable(file)) {
                    filesystem.setDetail(error.ReadOnly, "the directory {s} is not writable and a CWAL reader needs to write {s}", .{ dir, file });
                    return error.ReadOnly;
                }
            }
        }
    }

    /// Whether main's database file, read without its WAL, can give `err`
    /// because a checkpoint copied only some of its pages (#356, #908). The
    /// open then finds out whether the file is damaged.
    fn mayBeTorn(err: Error) bool {
        return err == error.Corrupt or (err == error.BoundStoreInvalid and !cwal_set.mutated("stale-rows-refused"));
    }

    /// Every member of a CWAL set is in WAL mode (#292, #293), and the
    /// engine would switch one that is not as it opens the set: refuse such
    /// a set first, reading each member's file header, which converts
    /// nothing. Main's file lists the stores; a torn one names no member
    /// reliably (#356), and a store the engine finds missing is its to
    /// report. A protected file's page 1 is transformed (#359) and only a
    /// CWAL set, all in WAL mode, protects one.
    /// `moves` are the new files of moved stores.
    fn refuseCwalMemberOutOfWal(path: [:0]const u8, moves: []const StoreMove, look: *cwal_set.Look) Error!void {
        if (!try cwal_set.isProtected(path) and !try wal_mode.fileIsWal(path)) return wal_mode.refuseFileOutOfWal(path);
        var db = try cwal_set.openImmutable(path);
        defer db.deinit();
        if (moves.len > 0) try store_routing.attachMoves(&db, path, moves);
        var rows = loadBoundStoreRows(std.heap.c_allocator, &db) catch |err| return if (mayBeTorn(err)) {} else err;
        defer rows.deinit(std.heap.c_allocator);
        for (rows.items) |row| try cwal_set.refuseStoreOutOfWal(path, row.path, look);
    }

    /// Experimental: open a CWAL set whose open was refused with
    /// `CommitSetNeedsRepair`, with `MemberOwned` because a store that it
    /// lists is bound to another database, or because a store that it lists
    /// has no file, or one that the system does not answer for, for salvage only. Such a store is left out: `listStores`
    /// and the store views do not have it (#716, #630). A set without CWAL
    /// is read too. Every other member is opened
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
        try refuseProtectedSalvage(path);
        // Nothing changes a set that no open accepts.
        var look: cwal_set.Look = .init(0);
        look.confirmed = true;
        return openPlain(path, .{ .read_only = true }, registry, .inspect, .salvage, false, &look) catch |err| {
            damaged_store.name(err, path, &.{});
            return @errorCast(err);
        };
    }

    /// Salvage does not read the main file of a replication-enabled set
    /// (#359): a set refused for an interrupted enable or disable is
    /// repaired by a read-write open; an enabled set needs replication
    /// disabled first.
    fn refuseProtectedSalvage(member: []const u8) Error!void {
        if (!try cwal_set.isProtected(member)) return;
        filesystem.setDetail(error.CommitSetNeedsRepair, "{s} is a file of a replication-enabled set, which salvage does not read; open the set read-write once, with no other handle open, or disable replication, then salvage; if a store's file is lost, remove the store with `zova drop-lost-stores` first", .{member});
        return error.CommitSetNeedsRepair;
    }

    /// Attach the stores of a refused set, without those that are another
    /// database's now or have no file, and return the rows of the rest.
    fn attachSalvagedStores(raw: *sqlite.Database, options: OpenOptions) Error!BoundStoreRows {
        const allocator = std.heap.c_allocator;
        var rows = try loadBoundStoreRows(allocator, raw);
        errdefer rows.deinit(allocator);
        var keep: [max_bound_store_slot]bool = @splat(true);
        for (rows.items, 0..) |*row, index| {
            // Also one whose path does not answer (#922).
            if (presence(row.path) != .present) {
                keep[index] = false;
                continue;
            }
            // A store too damaged to say is attached, which checks it again.
            keep[index] = !(cwal_set.takenStore(row.path, row.bound_set_id) catch false);
        }
        try rows.retain(allocator, keep[0..rows.items.len]);
        try attachRows(allocator, raw, &rows, options, null);
        return rows;
    }

    /// What an open does with a set that is not a CWAL set. In the browser
    /// package no database is one, and `refuse` and `read` open it.
    const WithoutCwal = enum {
        /// `MigrationRequired` (#687). A writer finishes a stopped enable.
        refuse,
        /// Read it, in WAL or rollback journal mode: the source of a copy,
        /// an unfinished copy, or a diagnostic inspection. Needs a read-only
        /// open.
        read,
        /// Read a refused CWAL set's members outside the protocol.
        salvage,
    };

    /// Open a set through plain SQLite. With `immutable`, on read-only
    /// media, every member opens with `immutable=1`, a CWAL set's too:
    /// nothing can change the files (#296).
    fn openPlain(path: [:0]const u8, options: OpenOptions, registry: ExtensionRegistry, extension_mode: ExtensionOpenMode, without_cwal: WithoutCwal, immutable: bool, look: *cwal_set.Look) cwal_set.OpenError!Database {
        const flags: sqlite.OpenFlags = if (options.read_only) .read_only else .read_write;
        // `immutable=1` ignores the WAL, so every member's must be empty.
        if (immutable) try requireRecovered(path);
        var raw = if (immutable)
            try filesystem.openImmutable(path)
        else if (without_cwal == .salvage)
            try cwal_set.openForSalvage(path)
        else
            try filesystem.openExisting(path, flags);
        var raw_open = true;
        // A refused open, such as a 1.x database that needs migration, must
        // leave the files as they were: no checkpoint at close.
        errdefer if (raw_open) {
            _ = sqlite.c.sqlite3_db_config(raw.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
            raw.deinit();
        };
        if (without_cwal != .refuse or immutable) {
            // A read-only connection never checkpoints; this makes sure.
            _ = sqlite.c.sqlite3_db_config(raw.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
        }
        if (options.busy_timeout_ms != 0) try raw.setBusyTimeout(options.busy_timeout_ms);
        if (!immutable and without_cwal != .salvage) {
            if (cwal_set.available and try commit_protocol.sqliteFlagSet(&raw)) {
                // An enable committed the flag but stopped before
                // checkpointing it. A writer finishes it, then opens the set
                // as CWAL; a reader must not write, so the set needs a
                // read-write open first.
                if (options.read_only) {
                    _ = sqlite.c.sqlite3_db_config(raw.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
                    filesystem.setDetail(error.CommitSetNeedsRepair, "the switch of {s} to CWAL stopped before its last step; open the database once for writing, which finishes it", .{path});
                    return error.CommitSetNeedsRepair;
                }
                try cwal_set.finishEnable(&raw);
                raw_open = false;
                raw.deinit();
                return openCwal(path, options, registry, extension_mode, null, null, look);
            }
            try commit_protocol.refuseSqliteFlag(&raw);
        }

        try enableForeignKeys(&raw);
        try validateZovaSchema(&raw);
        const immutable_cwal = immutable and cwal_set.available and try commit_protocol.sqliteFlagSet(&raw);
        if (cwal_set.available and without_cwal == .refuse and !immutable_cwal) return migration_impl.refuseWithoutCwal();
        try @import("vector_maintenance.zig").register(&raw);
        // Attach every bound store before validating any, so validation
        // sees whether each member is in WAL mode.
        var rows: BoundStoreRows = if (without_cwal == .salvage)
            try attachSalvagedStores(&raw, options)
        else
            try attachConfiguredBoundStores(std.heap.c_allocator, &raw, options, if (immutable) immutableMember else null);
        defer rows.deinit(std.heap.c_allocator);
        errdefer for (rows.items) |*row| {
            const schema = row.schema();
            raw.detachDatabase(schema.sqliteName()) catch {};
        };
        // An `immutable=1` member reports no WAL mode; every native 2.0 set
        // is in WAL mode.
        const plain_wal_set = immutable or try isPlainWalSet(&raw, rows.items);
        for (rows.items) |*row| {
            if (immutable_cwal) try validateCwalBoundStore(&raw, row) else try validateConfiguredBoundStore(&raw, row, plain_wal_set);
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
        errdefer abandonNotifications(&raw, notifications);
        var db: Database = .{
            .sqlite_db = raw,
            .notifications = notifications,
            .extension_registry = registry,
            .read_only = options.read_only,
            .immutable_cwal = immutable_cwal,
            .salvage = without_cwal == .salvage,
        };
        errdefer db.removeBoundStores();
        for (rows.items) |*row| try db.addBoundStore(row.kind, row.name, row.slot);
        db.attachTracker();
        return db;
    }

    /// Open a set whose main file holds the CWAL flag (database/cwal_set.zig).
    /// With `relocation`, for `relocateStores`.
    /// With `drop`, for `dropLostStores`: the stores it names have no file.
    /// Both, if that call also names moved stores.
    fn openCwal(path: [:0]const u8, options: OpenOptions, registry: ExtensionRegistry, extension_mode: ExtensionOpenMode, relocation: ?*relocate.Relocation, drop: ?*drop_lost.Drop, look: *cwal_set.Look) cwal_set.OpenError!Database {
        if (!wal_mode.mutated(.open_allows_rollback)) try refuseCwalMemberOutOfWal(path, if (relocation) |r| r.moves else &.{}, look);
        const conn = try cwal_set.open(path, options, relocation, drop, look);
        var raw = cwal_set.connection(conn);
        errdefer cwal_set.close(conn, &raw);
        // 2.0.0-alpha.1 could switch a set to plain WAL, and a crash could
        // stop it after it cleared the flag but before the checkpoint.
        if (!try commit_protocol.sqliteFlagSet(&raw)) return migration_impl.refuseWithoutCwal();
        // An enable or disable of replication that a crash stopped (#359)
        // is rolled back by the next writer that has the set alone; a reader
        // must not write, so the set needs a read-write open first. A
        // standby's main declares replication when its source replicates,
        // but its files are never protected and its replication state is
        // the sidecar's (#363): the layout does not apply to it.
        if (!cwal_set.isStandby(conn) and try cwal_set.replicationLayout(conn, &raw) == .interrupted) {
            if (!cwal_set.isWriter(conn)) {
                if (!cwal_set.unwritableTransitionDetail(conn, error.CommitSetNeedsRepair)) filesystem.setDetail(error.CommitSetNeedsRepair, "an enable or disable of replication was interrupted; open the set read-write once, with no other handle open, to roll it back", .{});
                return error.CommitSetNeedsRepair;
            }
            if (cwal_set.mutated("reenable-before-rollback")) try cwal_set.translatePrepares(conn);
            try cwal_set.finishReplicationTransition(conn, &raw);
        }

        // A promotion a crash stopped after it renamed the standby (#406):
        // a writer that has the set alone finishes it; a reader is refused.
        if (!cwal_set.isStandby(conn)) try cwal_set.finishPromotion(conn);
        // A copied, restored or moved set is a new node (#402).
        try cwal_set.checkInstallation(conn);
        // Prepares made before the history take its identities (#416),
        // before this handle can resolve, cut or export. Not when lost
        // stores are removed: one that wrote such a store ends the history,
        // but the removal can still be refused (#630). It ends the history
        // itself, and the next open translates the rest.
        if (drop == null or cwal_set.mutated("drop-translates")) try cwal_set.translatePrepares(conn);
        try enableForeignKeys(&raw);
        // Validate in one read transaction: outside one, each statement
        // would begin its own read of every member (#303).
        try raw.begin();
        var validated = false;
        defer if (!validated) raw.rollback() catch {};
        try validateZovaSchema(&raw);
        // A main that changed outside the source history (F10).
        try cwal_set.checkHistoryIdentity(conn, &raw);
        try @import("vector_maintenance.zig").register(&raw);
        // The binding rows must name exactly the stores the set attached.
        var rows = try loadBoundStoreRows(std.heap.c_allocator, &raw);
        defer rows.deinit(std.heap.c_allocator);
        // A bind's pending store is attached but not routed to (#295).
        const active = cwal_set.activeMembers(conn);
        if (drop) |d| {
            var keep: [max_bound_store_slot]bool = undefined;
            for (rows.items, 0..) |*row, i| keep[i] = d.slots() & (@as(u32, 1) << @intCast(row.slot)) == 0;
            try rows.retain(std.heap.c_allocator, keep[0..rows.items.len]);
        }
        for (rows.items) |row| {
            // The open skips a store whose file is gone, since main's
            // database file can still list one it unbound (#356); a store
            // the rows list must exist.
            if (active & (@as(u32, 1) << @intCast(row.slot)) == 0) {
                // A standby's row names the source's file, not its own.
                if (cwal_set.isStandby(conn)) try ensurePathExists(row.path) else try ensureStoreExists(row.kind.role(), row.name, row.path);
            }
        }
        if (@popCount(active & ~@as(u32, 1)) != rows.items.len) return error.BoundStoreInvalid;
        for (rows.items) |*row| {
            if (active & (@as(u32, 1) << @intCast(row.slot)) == 0) return error.BoundStoreInvalid;
            if (cwal_set.isStandby(conn)) {
                try validateStandbyBoundStore(&raw, row);
                continue;
            }
            // `cwal_set.open` checked the stores main's database file lists;
            // that file can be torn or lack one (#356).
            try filesystem.refuseNetwork(row.path);
            try validateCwalBoundStore(&raw, row);
        }
        try raw.commit();
        validated = true;
        if (drop == null) cwal_set.requireRows(conn);
        // Main adopts a history the node state minted (#402) and the paths
        // of a promotion's overrides (#406), unless busy. A drop leaves both
        // to the next open: a commit to main would hide the torn one that an
        // open with the lost store back must roll back.
        if (drop == null) try cwal_set.adoptHistory(conn, &raw);
        if (relocation == null and drop == null) try cwal_set.adoptPaths(conn, &raw);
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
        errdefer abandonNotifications(&raw, notifications);
        var db: Database = .{
            .sqlite_db = raw,
            .notifications = notifications,
            .extension_registry = registry,
            .cwal_conn = conn,
            .reopen = .{ .options = options, .extension_mode = extension_mode },
            .read_only = options.read_only,
        };
        errdefer db.removeBoundStores();
        try db.syncStores();
        db.attachTracker();
        return db;
    }

    /// Save the new paths of bound stores whose files were moved or renamed,
    /// so that the CWAL set whose main file is `path` opens again. Every
    /// store that is missing must be in `moves`, and no other handle may have
    /// the set open (`Busy`). The files are not moved, copied or deleted;
    /// each store's `-wal` and `-zwal`, those of the two that it has, must
    /// be beside its new file.
    /// Calling it again with the same moves changes nothing.
    ///
    /// The present path of a store accepts a file that was changed or replaced
    /// outside Zova. Every such store must be in `moves`, and none may have a
    /// WAL with commits beside it (`CommitSetNeedsRepair`).
    ///
    /// A new path can be the recorded path of another store in `moves`. A WAL
    /// with commits there must be known to belong to the store that has the
    /// name now, and one at any other name must not be known to be another
    /// store's (`CommitSetNeedsRepair`). At a name that no store had, one that
    /// nothing is known about is accepted and reported in `unproven`.
    ///
    /// Each file must be the store main has bound (`BoundStoreInvalid`), and
    /// its recorded path must not hold another copy (`BoundStoreExists`) or
    /// commits left in a WAL (`CommitSetNeedsRepair`). A set with a commit
    /// that recovery would roll back is refused (`CommitSetNeedsRepair`): an
    /// older copy of a store looks the same. An older copy that only
    /// single-file commits followed cannot be told apart, so check
    /// `RelocateResult.unproven`.
    ///
    /// If the system does not say what is at a recorded path, as for a disk
    /// that failed but is still mounted, the file is accepted only if it is as
    /// the last clean close of the set left it, with every commit. Otherwise
    /// `CantOpen`: unmount the disk and call again.
    ///
    /// A replication standby is refused (`ReplicationStandby`), and a set
    /// without the commit protocol (`MigrationRequired`), as `open` refuses
    /// it.
    pub fn relocateStores(path: [:0]const u8, moves: []const StoreMove, options: RelocateOptions) Error!RelocateResult {
        return relocateStoresNow(path, moves, options) catch |err| {
            relocate.longPathDetail(err, path, moves);
            damaged_store.name(err, path, moves);
            return err;
        };
    }

    fn relocateStoresNow(path: [:0]const u8, moves: []const StoreMove, options: RelocateOptions) Error!RelocateResult {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        if (!isZovaPath(path)) return error.NotZovaPath;
        try ensurePathExists(path);
        try refuseWritableStandby(path);
        try filesystem.requireWritableLocal(path);
        if (!filesystem.isWritable(path)) return error.ReadOnly;
        try requireCwalFlag(path, options.busy_timeout_ms);
        var relocation: relocate.Relocation = undefined;
        var look: cwal_set.Look = .init(options.busy_timeout_ms);
        defer look.release();
        // Starts again as an open does; a set that is open is `Busy`.
        var db = while (true) break openRelocated(path, moves, options, &relocation, &look) catch |err| {
            if (look.again(path, err)) continue;
            return look.gaveUp(err);
        };
        defer db.deinit();
        relocate.save(db.cwal_conn.?, &db.sqlite_db, &relocation) catch |err| return look.gaveUp(err);
        return .{ .unproven = relocation.unproven() };
    }

    fn openRelocated(path: [:0]const u8, moves: []const StoreMove, options: RelocateOptions, relocation: *relocate.Relocation, look: *cwal_set.Look) cwal_set.OpenError!Database {
        look.begin();
        try relocate.precheck(path, moves);
        relocation.* = .init(moves);
        return openCwal(path, .{ .busy_timeout_ms = options.busy_timeout_ms }, ExtensionRegistry.empty(), .inspect, relocation, null, look);
    }

    /// Fail with the error `open` gives unless `path` is a CWAL set. An open
    /// finishes a stopped enable, though, also when it then misses a store.
    fn requireCwalFlag(path: [:0]const u8, busy_timeout_ms: u32) Error!void {
        if (try commit_protocol.rawFlagSet(path)) return;
        if (openInternal(path, .{ .busy_timeout_ms = busy_timeout_ms }, ExtensionRegistry.empty(), .inspect)) |opened| {
            var db = opened;
            db.deinit();
        } else |err| if (!try commit_protocol.rawFlagSet(path)) return err;
    }

    /// Remove bound stores whose files are lost from the CWAL set whose main
    /// file is `path`, so that the set opens again without them. **All data
    /// of the stores is given up for good.** A backup made before the loss is
    /// better, and so is `relocateStores` if a file was only moved; to first
    /// copy what the other files hold, use `zova salvage`.
    ///
    /// Every store without a file must be in `stores` (`NotZovaDatabase`, or
    /// `CantOpen` if its directory is gone too), and none of them may have a
    /// file at its recorded path (`BoundStoreExists`), nor a path that does not
    /// answer (`CantOpen`: unmount a failed disk). A store that was only
    /// moved, renamed or changed outside Zova goes into `options.moves` with
    /// its present path, under the rules of `relocateStores`; its new path is
    /// saved in the same commit. Without
    /// `options.confirm_data_loss` the call fails with `InvalidArgument`. No
    /// other handle may have the set open (`Busy`). No store file is read,
    /// changed or deleted. The stores go in one commit; a call that ended
    /// before it can be made again, and after it fails with
    /// `BoundStoreNotFound`.
    ///
    /// References to the stores elsewhere in the set stay, and Zova cannot
    /// find them. A commit that wrote a lost store and other files stays in
    /// the other files, so past commits are no longer whole. A commit that a
    /// crash interrupted is rolled back as in an ordinary open, unless only
    /// a lost store lacks it. If a store in `options.moves` lacks it, that
    /// file could be an older copy: the call then rolls the commit back only
    /// if the file is as the last close left it, and otherwise fails with
    /// `CommitSetNeedsRepair`.
    ///
    /// Prepared transactions: `options.prepared` must have the coordinator's
    /// decision for each one that wrote a lost store, holds main, or holds a
    /// store whose newest cross-file commit also wrote a lost store;
    /// otherwise `Busy`, with a detail that names them. The commit that
    /// removes the stores carries the decisions out. Of a committed
    /// transaction it keeps only what that wrote outside the lost stores.
    /// The outcomes are recorded in main, where `preparedOutcome`,
    /// `resolvePrepared` and `forgetPrepared` find them. `InvalidArgument`
    /// for a decision against an outcome that is already recorded, and for a
    /// transaction that the set does not know.
    ///
    /// A replication source loses its history (`remintHistory`), also if the
    /// call fails or the process dies while it removes the stores, though a
    /// refusal does not end it. The same holds for a file in `options.moves`
    /// that was changed outside Zova: a refusal leaves it as not accepted. A
    /// standby is refused (`ReplicationStandby`) and must be bootstrapped
    /// again.
    ///
    /// Free the result with `deinit`.
    pub fn dropLostStores(allocator: std.mem.Allocator, path: [:0]const u8, stores: []const LostStore, options: DropLostStoresOptions) Error!DropLostStoresResult {
        return dropLostStoresNow(allocator, path, stores, options) catch |err| {
            relocate.longPathDetail(err, path, options.moves);
            damaged_store.name(err, path, options.moves);
            return err;
        };
    }

    fn dropLostStoresNow(allocator: std.mem.Allocator, path: [:0]const u8, stores: []const LostStore, options: DropLostStoresOptions) Error!DropLostStoresResult {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        if (!isZovaPath(path)) return error.NotZovaPath;
        try drop_lost.checkArguments(stores, options);
        try ensurePathExists(path);
        try refuseWritableStandby(path);
        try filesystem.requireWritableLocal(path);
        if (!filesystem.isWritable(path)) return error.ReadOnly;
        try requireCwalFlag(path, options.busy_timeout_ms);
        var drop: drop_lost.Drop = undefined;
        var moved: relocate.Relocation = undefined;
        var look: cwal_set.Look = .init(options.busy_timeout_ms);
        defer look.release();
        // Starts again as an open does; a set that is open is `Busy`.
        var db = while (true) break openWithoutLost(path, stores, options, &drop, &moved, &look) catch |err| {
            if (look.again(path, err)) continue;
            return look.gaveUp(err);
        };
        defer db.deinit();
        const dropped = drop_lost.save(allocator, db.cwal_conn.?, &db.sqlite_db, &drop, if (options.moves.len != 0) &moved else null) catch |err| return look.gaveUp(err);
        for (dropped.items) |*info| info.epoch = 0;
        return .{ .dropped = dropped, .unproven = moved.unproven() };
    }

    fn openWithoutLost(path: [:0]const u8, stores: []const LostStore, options: DropLostStoresOptions, drop: *drop_lost.Drop, moved: *relocate.Relocation, look: *cwal_set.Look) cwal_set.OpenError!Database {
        look.begin();
        try drop_lost.precheck(path, stores);
        if (options.moves.len != 0) try relocate.precheck(path, options.moves);
        drop.* = .init(stores, options);
        moved.* = .init(options.moves);
        return openCwal(path, .{ .busy_timeout_ms = options.busy_timeout_ms }, ExtensionRegistry.empty(), .inspect, if (options.moves.len != 0) moved else null, drop, look);
    }

    /// This handle cannot write: it was opened read-only, or a read-write
    /// open found the set on read-only media, in a directory this process
    /// cannot write in, or with main not writable, and opened it read-only
    /// (#296). Writes fail with `ReadOnly`.
    pub fn isReadOnly(self: *const Database) bool {
        return self.read_only;
    }

    /// State of a CWAL set as one handle sees it (`cwalState`).
    pub const CwalState = cwal_set.State;

    /// The CWAL state of the set this
    /// handle has open, with every member's marker read at one commit. Null
    /// on a handle that does not use CWAL: an in-memory database, one on
    /// read-only media, and every database of the browser package.
    pub fn cwalState(self: *Database) Error!?CwalState {
        const conn = self.cwal_conn orelse return null;
        const read_scope = try self.beginRead(null);
        defer self.endRead(read_scope);
        return try cwal_set.setState(conn);
    }

    /// Open the set at `path` again after a replication transition, as `reopen` opened
    /// it, and replace this handle with the new one; keep the settings of
    /// object compression, immediate begin and notifications.
    fn reopenAfterTransition(self: *Database, path: [:0]const u8, reopen: Reopen) Error!void {
        var next = openInternal(path, reopen.options, self.extension_registry, reopen.extension_mode) catch |err| {
            // The set changed, so this handle must not write it.
            self.sqlite_db.setQueryOnly(true) catch {};
            return err;
        };
        next.object_compression = self.object_compression;
        next.notifications.shared = self.notifications.shared;
        _ = sqlite.c.sqlite3_db_config(self.sqlite_db.handle, sqlite.c.SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, @as(c_int, 1), @as(?*c_int, null));
        self.deinit();
        self.* = next;
    }

    /// What `enableReplication` writes into the replication state file
    /// (docs/replication-format.md, "Replication state file").
    pub const ReplicationPolicy = enum(u32) { invalidate = 0, retain = 1, backpressure = 2 };

    /// The default copy-lag limit, 1 GiB. It is configurable: a zero
    /// `copy_lag_limit_bytes` selects it, any other value replaces it (#361).
    pub const default_copy_lag_limit_bytes: u64 = 1 << 30;

    /// The default retention limit, 4 GiB of history segment bytes. A zero
    /// `retention_limit_bytes` selects it, any other value replaces it
    /// (#364).
    pub const default_retention_limit_bytes: u64 = 4 << 30;

    /// The default minimum time between the producer's cuts, 50 ms
    /// (provisional until Gate S row S5). A zero `min_cut_interval_ms`
    /// selects it (#362).
    pub const default_min_cut_interval_ms: u32 = 50;

    pub const ReplicationOptions = struct {
        /// At the copy-lag limit: `invalidate` records the invalidation
        /// durably, then lets SQLite reuse the WAL; `retain` keeps the WAL
        /// growing; `backpressure` fails new write transactions with
        /// `ReplicationBackpressure` until the copy catches up.
        policy: ReplicationPolicy = .invalidate,
        /// The committed WAL bytes not yet copied into the history, counted
        /// as frames x (page size + 24). Zero: `default_copy_lag_limit_bytes`.
        copy_lag_limit_bytes: u64 = 0,
        /// The history's segment bytes retained for registered standbys
        /// (#364). Segments are reclaimed whole: under `invalidate` the
        /// retained bytes exceed the limit by at most the segment that holds
        /// the last cut (64 MiB plus that segment's last envelope); under
        /// `backpressure` also by the cuts of commits made before the gate
        /// closed (docs/replication-format.md, "Retention"). At the limit,
        /// `invalidate` expires the standbys that still need the oldest
        /// segments (`ReplicationHistoryUnavailable` for them; the history
        /// stays valid), `retain` keeps them, `backpressure` fails new write
        /// transactions with `ReplicationBackpressure` until an
        /// acknowledgement or `forgetStandby` lets them go. Zero:
        /// `default_retention_limit_bytes`.
        retention_limit_bytes: u64 = 0,
        /// The producer's minimum time between cuts: commits within it
        /// share one envelope (#362). Zero: `default_min_cut_interval_ms`.
        /// A producer's own option overrides it for that run.
        min_cut_interval_ms: u32 = 0,

        fn settings(options: ReplicationOptions) cwal_set.ReplicationSettings {
            return .{
                .policy = @backingInt(options.policy),
                .copy_lag_limit_bytes = if (options.copy_lag_limit_bytes == 0) default_copy_lag_limit_bytes else options.copy_lag_limit_bytes,
                .retention_limit_bytes = if (options.retention_limit_bytes == 0) default_retention_limit_bytes else options.retention_limit_bytes,
                .min_cut_interval_ms = if (options.min_cut_interval_ms == 0) default_min_cut_interval_ms else options.min_cut_interval_ms,
            };
        }
    };

    /// Why a replication history was invalidated (docs/replication-format.md).
    pub const ReplicationInvalidationReason = enum(u32) { none = 0, copy_lag = 1, retention = 2, discontinuity = 3, manual = 4 };

    pub const ReplicationStatus = struct {
        enabled: bool = false,
        history_id: [16]u8 = @splat(0),
        /// The last envelope durable in the retained history (0: none yet).
        last_k: u64 = 0,
        /// Committed WAL bytes not yet copied into the history, every member.
        copy_lag_bytes: u64 = 0,
        /// Bytes the history's archives hold.
        retained_bytes: u64 = 0,
        /// Whether a producer holds the set's producer lease (#362).
        producer_running: bool = false,
        invalidated: bool = false,
        invalidation_reason: ReplicationInvalidationReason = .none,
        /// With an invalidation: the last valid position k.
        invalidation_last_valid_k: u64 = 0,
        /// With an invalidation: when it was recorded, in Unix milliseconds
        /// with one-second precision. The state file keeps whole seconds,
        /// so the value is always a multiple of 1000.
        invalidation_time_ms: i64 = 0,
        /// Main has not adopted `history_id` yet (#402): its own history
        /// id, `main_history_id`, is the one it held before the last
        /// enable or re-mint. Adoption is a commit of main that never waits;
        /// a busy main or a prepared transaction holding it defers it.
        history_adoption_pending: bool = false,
        /// Main's `history_id`, which equals `history_id` once adopted.
        main_history_id: ?[16]u8 = null,
        /// The slots whose store file the node state routes elsewhere than
        /// main's row names, until main adopts the path (#406). A slot's
        /// bit stays set until a checkpoint has copied the adopted path into
        /// main's database file, which a reader of an older snapshot can
        /// delay (#416).
        path_adoption_pending: u32 = 0,
        /// Prepared transactions open in the history at `last_k` (#418):
        /// what a standby that applied it holds, not what is held now
        /// (`preparedTransactions`).
        open_prepared_records: u32 = 0,
        /// Retired prepared resources of the set
        /// (`retiredPreparedSidecars`). Informational: no file is removed
        /// because of it. The status fails if they cannot be counted, as
        /// for every other field, rather than report a count that is wrong.
        retired_prepared_sidecars: u32 = 0,
    };

    /// Enable replication on the CWAL set this handle has open: name a new
    /// history in the node state `<main>-node` (role `enabling`),
    /// checkpoint every member (TRUNCATE), protect every file of the set
    /// (P3: each WAL under the hidden name `<file>-zwal`, page-1 bytes
    /// 18/19 = 3 on disk), create the replication state file
    /// `<main>-repl/state`, and record role `enabled` (the commit point);
    /// then open the set again through this handle. Main's pages are not
    /// written: main adopts the history id later in a commit of its own
    /// that never waits (#402).
    /// Needs a read-write handle from `create` or `open`, outside a
    /// transaction (`ObjectTransactionActive`), with none of the caller's
    /// statements left open (`Misuse`), and no other handle on the set
    /// (`Busy`). Settings of the old handle other than object compression
    /// are not kept. An in-memory database fails with `Misuse`. Outstanding prepared transactions stay
    /// prepared and held, and resolve in the new history. One whose members
    /// are no longer what it prepared fails the enable before anything
    /// changes (`PreparedMemberChanged`, with a detail naming it): abort it
    /// or repair the set. A `<file>-zwal` with commits that a deleted
    /// database left at the name of a member also fails it before anything
    /// changes (`CommitSetNeedsRepair`, with a detail naming the file): move
    /// that file away. So does a file or directory of the set that this
    /// process cannot write (`ReadOnly`, with a detail naming it), and so does
    /// a bind that died and cannot be undone now, because a prepared
    /// transaction holds main (`Busy`, with a detail naming the store), and
    /// so does a failed check whether the set has a history already
    /// (`CantOpen`): call it again.
    /// Nothing to do on an enabled set. A crash at any step is rolled back by the
    /// next read-write open (database/cwal_set.zig `enableReplication`).
    pub fn enableReplication(self: *Database, options: ReplicationOptions) Error!void {
        try self.requireReplicable();
        // First: once the transition has begun, the handle has no tracker.
        const path = try self.mainPathAlloc();
        defer std.heap.c_allocator.free(path);
        const reopen = try self.beginReplicationTransition();
        var not_begun = false;
        cwal_set.enableReplication(self.cwal_conn.?, &self.sqlite_db, options.settings(), &not_begun) catch |err| {
            // Refused before anything changed, or undone: the handle stays
            // writable.
            const refused = err == error.Busy or err == error.PreparedMemberChanged or err == error.ReadOnly or not_begun;
            if (refused and !cwal_set.transitionUnfinished(self.cwal_conn.?, &self.sqlite_db)) self.attachTracker() else self.sqlite_db.setQueryOnly(true) catch {};
            return err;
        };
        try self.reopenAfterTransition(path, reopen);
    }

    /// Disable replication on the set this handle has open: discard the
    /// history (the state file and `history_id`), remove the protection of
    /// every file, and return main to `commit_protocol = 'cwal-2'`; then
    /// open the set again through this handle. Preconditions as
    /// `enableReplication`, and `Busy` while a prepared transaction is
    /// outstanding. A file or directory of the set that this process cannot
    /// write fails it before anything changes (`ReadOnly`, with a detail
    /// naming it), and so does a failed check of the state file (`CantOpen`):
    /// call it again. Nothing to do on a set without replication.
    pub fn disableReplication(self: *Database) Error!void {
        try self.requireReplicable();
        // First: once the transition has begun, the handle has no tracker.
        const path = try self.mainPathAlloc();
        defer std.heap.c_allocator.free(path);
        const reopen = try self.beginReplicationTransition();
        var not_begun = false;
        cwal_set.disableReplication(self.cwal_conn.?, &self.sqlite_db, &not_begun) catch |err| {
            // `Busy` after the disable began (Windows, a file another program
            // keeps open): the next read-write open finishes it.
            const refused = err == error.Busy or err == error.ReadOnly or not_begun;
            if (refused and !cwal_set.transitionUnfinished(self.cwal_conn.?, &self.sqlite_db)) self.attachTracker() else self.sqlite_db.setQueryOnly(true) catch {};
            return err;
        };
        try self.reopenAfterTransition(path, reopen);
    }

    /// Start a new source history (F10): give up the current one (reason
    /// `manual` unless it is invalidated already), record a fresh
    /// history id in the node state (main adopts it later in a commit of
    /// its own, #402), and start every member's stream again; the first
    /// cut bootstraps every member. A still-valid history may be given up
    /// too (reason `manual`). It fails with
    /// `Misuse` while a prepared transaction is outstanding, with a detail
    /// naming how many: resolve them first. Existing standbys and the positions
    /// they hold cannot continue against the new history: each must
    /// bootstrap from it again. The way out of
    /// `ReplicationHistoryDiscontinuity` and of an invalidation. Read-write,
    /// outside a transaction
    /// (`ObjectTransactionActive`), and no other handle may have the set open
    /// (`Busy`), a producer included. `Misuse` on a set without replication.
    /// A crash leaves the history invalidated until it runs again
    /// (database/cwal_set.zig `remintHistory`).
    pub fn remintHistory(self: *Database) Error!void {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        const reopen = self.reopen orelse return error.Misuse;
        if (reopen.options.read_only) return error.ReadOnly;
        const conn = self.cwal_conn orelse return error.Misuse;
        try self.sqlite_db.refuseInFunction();
        return cwal_set.remintHistory(conn, &self.sqlite_db);
    }

    /// Replace the replication policy and limits of the set this handle has
    /// open, durably; every handle of the set applies them from its next
    /// write or checkpoint. `Misuse` on a set without replication.
    pub fn setReplicationOptions(self: *Database, options: ReplicationOptions) Error!void {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        const reopen = self.reopen orelse return error.Misuse;
        if (reopen.options.read_only) return error.ReadOnly;
        const conn = self.cwal_conn orelse return error.Misuse;
        return cwal_set.setReplicationOptions(conn, options.settings());
    }

    /// The replication status of the set this handle has open; `enabled`
    /// is false (and every other field zero) on a set without replication.
    /// `allocator` is unused for now (O3 reserves it for per-member detail).
    pub fn replicationStatus(self: *Database, allocator: std.mem.Allocator) Error!ReplicationStatus {
        _ = allocator;
        // Without CWAL compiled in, no set replicates.
        if (!cwal_set.available) return .{};
        const conn = self.cwal_conn orelse return .{};
        const st = (try cwal_set.replicationStatus(conn)) orelse return .{};
        var out: ReplicationStatus = .{
            .enabled = true,
            .history_id = st.history_id,
            .last_k = st.last_k,
            .copy_lag_bytes = st.copy_lag_bytes,
            .retained_bytes = st.retained_bytes,
            .open_prepared_records = st.open_count,
            .producer_running = cwal_set.producerRunning(conn),
            .main_history_id = try replication_identity.read(&self.sqlite_db),
        };
        const path = try self.mainPathAlloc();
        defer std.heap.c_allocator.free(path);
        out.retired_prepared_sidecars = std.math.cast(u32, try cwal_set.retiredPrepared(path)) orelse std.math.maxInt(u32);
        if (try cwal_set.nodeState(conn)) |node| {
            out.history_adoption_pending = node.history_adoption_pending;
            out.path_adoption_pending = node.path_adoption_pending;
        }
        if (st.invalidation) |inval| {
            out.invalidated = true;
            out.invalidation_reason = std.enums.fromInt(ReplicationInvalidationReason, @backingInt(inval.reason)) orelse .none;
            out.invalidation_last_valid_k = inval.k;
            out.invalidation_time_ms = inval.time * 1000;
        }
        return out;
    }

    /// Envelope `k` of the source history `history_id`, in `allocator`'s
    /// memory: opaque bytes the caller ships to a standby (#360). Not cut
    /// yet: `ReplicationEnvelopeNotReady` (`ReplicationHistoryInvalidated`
    /// or `ReplicationHistoryDiscontinuity` once the history is
    /// invalidated). No longer retained: `ReplicationHistoryUnavailable`.
    /// Another history: `ReplicationHistoryMismatch`. `Misuse` on a set
    /// without replication.
    pub fn readEnvelope(self: *Database, allocator: std.mem.Allocator, history_id: replication.HistoryId, k: u64) Error![]u8 {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        const conn = self.cwal_conn orelse return error.Misuse;
        return cwal_set.readEnvelope(conn, allocator, history_id, k);
    }

    /// Write a bootstrap of the source history to `dest_dir`, which must
    /// not exist (`DestinationExists`), and return its position (#363): a
    /// new cut k, `<slot>.zova` for each member exactly at cut k, and
    /// `position`, written last. `replication.Standby.create` makes a
    /// standby from it, which then receives envelopes k+1 onward
    /// (`readEnvelope`). A producer may run meanwhile: the history lock is
    /// held only for the cut. The copy's read snapshot pins a read mark on
    /// every member until it ends, so the WALs grow and a RESTART or
    /// TRUNCATE checkpoint returns busy meanwhile; copy lag does not grow
    /// from the export while a producer runs. A history invalidated during
    /// the export fails it with `ReplicationHistoryInvalidated` or
    /// `ReplicationHistoryDiscontinuity`. `standby_name` registers the new standby for retention at k in the
    /// same state store as the cut, so no later cut reclaims the envelopes
    /// after k before it reads them; a registration is a retention floor,
    /// not an acknowledgement of receipt (#364). Without a name, register
    /// the standby with `acknowledge` before a later cut starts a new
    /// segment. After an error the files it wrote are removed; a crash leaves `dest_dir` without `position`, which
    /// `Standby.create` refuses (`ReplicationNeedsBootstrap`): delete it
    /// and export again. Autocommit only (`ObjectTransactionActive` inside a
    /// transaction); `ReadOnly` on a read-only handle; `Misuse` on a set without
    /// replication.
    pub fn exportBootstrap(self: *Database, dest_dir: []const u8, standby_name: ?[]const u8) Error!replication.Position {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        if (self.reopen) |reopen| if (reopen.options.read_only) return error.ReadOnly;
        const conn = self.cwal_conn orelse return error.Misuse;
        try self.refuseActiveTransaction();
        const p = try cwal_set.exportBootstrap(conn, dest_dir, standby_name);
        return .{ .history_id = p.history_id, .k = p.k };
    }

    /// Report a standby's positions to the source history's retention
    /// (#364): standby `standby_name` (caller-chosen, 1 to 64 bytes)
    /// received every envelope through `received` and applied every one
    /// through `applied`. The history keeps every envelope after the lowest
    /// received position (or export registration) of its registered
    /// standbys, up to `retention_limit_bytes` under the policy; with none
    /// registered, only from the segment that holds the last cut. Positions
    /// only advance: a lower one than recorded changes nothing. The first
    /// acknowledgement of a new name registers it (at most 32). Errors:
    /// `ReplicationHistoryMismatch` for another history; the history's
    /// stable error once it is invalidated; `ReplicationHistoryUnavailable`
    /// when retention expired the standby or the history no longer holds
    /// the envelope after `received` (bootstrap it again, or
    /// `forgetStandby`); `InvalidArgument` for a position past the last cut,
    /// `applied` past `received`, a bad name, or a 33rd name.
    /// `ObjectTransactionActive` inside a transaction; `Misuse` on a set
    /// without replication; `ReadOnly` on a read-only handle.
    pub fn acknowledge(self: *Database, standby_name: []const u8, received: replication.Position, applied: replication.Position) Error!void {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        if (self.reopen) |reopen| if (reopen.options.read_only) return error.ReadOnly;
        const conn = self.cwal_conn orelse return error.Misuse;
        try self.refuseActiveTransaction();
        try cwal_set.acknowledge(conn, standby_name, .{ .history_id = received.history_id, .k = received.k }, .{ .history_id = applied.history_id, .k = applied.k });
    }

    /// Stop retaining history for standby `standby_name` (#364); the
    /// segments only it held are reclaimed. An unknown name changes
    /// nothing. `ObjectTransactionActive` inside a transaction; `Misuse` on
    /// a set without replication; `ReadOnly` on a read-only handle.
    pub fn forgetStandby(self: *Database, standby_name: []const u8) Error!void {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        if (self.reopen) |reopen| if (reopen.options.read_only) return error.ReadOnly;
        const conn = self.cwal_conn orelse return error.Misuse;
        try self.refuseActiveTransaction();
        try cwal_set.forgetStandby(conn, standby_name);
    }

    /// The source history's position: its id and the last cut (`k` 0
    /// before the first). `Misuse` on a set without replication.
    pub fn historyPosition(self: *Database) Error!replication.Position {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        const conn = self.cwal_conn orelse return error.Misuse;
        const p = try cwal_set.historyPosition(conn);
        return .{ .history_id = p.history_id, .k = p.k };
    }

    /// A commit token (#364): a cut of the source history that contains
    /// every commit finished on the set before the call, on any handle. A
    /// standby whose received (applied) position reaches it holds (serves)
    /// those commits (`replication.Standby.wait`). A pure read under the
    /// history's state lock; nothing is recorded per commit. `k` 0 means
    /// no replication envelope is needed yet; right after an enable `k` is
    /// 1, since the enable's reopen adopts the new history in main, the
    /// history's first commit (#402). `ObjectTransactionActive` inside an
    /// open transaction (its writes are not committed); `Misuse` on a set
    /// without replication. A read-only handle may ask too. Once the history is
    /// invalidated, `ReplicationHistoryInvalidated` or
    /// `ReplicationHistoryDiscontinuity`, since no further cut comes. It
    /// covers prepares and resolutions finished before the call too (#418).
    /// `Busy` if a member's WAL-index header stays half-written for 100 ms:
    /// ask again.
    pub fn commitToken(self: *Database) Error!replication.Token {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        const conn = self.cwal_conn orelse return error.Misuse;
        try self.refuseActiveTransaction();
        const p = try cwal_set.commitToken(conn);
        return .{ .history_id = p.history_id, .k = p.k };
    }

    /// Whether the set this handle has open is replication-enabled.
    pub fn replicationEnabled(self: *const Database) bool {
        const conn = self.cwal_conn orelse return false;
        return cwal_set.replicationEnabled(conn);
    }

    // ---------------------------------------------------------- tracking

    /// Change tracking (#413, docs/change-tracking.md): track a table of
    /// `main` by its current name. Budgets bound its retained history.
    pub const TrackingBudgets = change_tracking.Budgets;
    pub const TrackingConsumerOptions = change_tracking.ConsumerOptions;
    pub const TrackingExpiryReason = change_tracking.ExpiryReason;
    pub const TrackingStatus = change_tracking.Status;
    pub const TrackingConsumer = change_tracking.Consumer;
    pub const TrackingPage = change_tracking.ReadPage;
    pub const TrackingEntry = change_tracking.Entry;
    pub const TrackingValue = change_tracking.Value;
    pub const TrackingReadOptions = change_tracking.Tracker.ReadOptions;
    pub const TrackingStatusOptions = struct {
        /// Count the history's pages too: a page walk of the log.
        physical_pages: bool = false,
    };

    fn trackerFor(self: *Database) Error!*change_tracking.Tracker {
        if (comptime !change_tracking.available) return error.UnsupportedZovaVersion;
        if (self.cwal_conn) |conn| if (cwal_set.isStandby(conn)) {
            filesystem.setDetail(error.ReplicationStandby, "change tracking is not available on a replication standby: use the source", .{});
            return error.ReplicationStandby;
        };
        if (self.tracker) |t| return t;
        if (self.tracker_error) |err| return err;
        filesystem.setDetail(error.Misuse, "change tracking is detached from this handle", .{});
        return error.Misuse;
    }

    /// The tracker, for a call that runs a transaction of its own.
    fn trackerOutsideTransaction(self: *Database) Error!*change_tracking.Tracker {
        const t = try self.trackerFor();
        try self.refuseCallerTransaction();
        return t;
    }

    fn trackedId(self: *Database, t: *change_tracking.Tracker, table: []const u8) Error!change_tracking.Id {
        _ = self;
        return t.idOf(table) catch |err| tracking_api.mapError(err);
    }

    /// Start tracking `table` in `main`: every committed change to it from
    /// now on is logged by key. Runs its own transaction, as every tracking
    /// call but a page and an expiry read does: inside the caller's, these
    /// fail with `ObjectTransactionActive` and change nothing. On a
    /// replication standby every tracking call fails with
    /// `ReplicationStandby`.
    pub fn trackTable(self: *Database, table: []const u8, budgets: TrackingBudgets) Error!void {
        const t = try self.trackerOutsideTransaction();
        _ = t.track(table, budgets) catch |err| return tracking_api.mapError(err);
    }

    /// Stop tracking `table`, removing its history and consumers. Also
    /// removes an orphan's history, named by the name it was tracked under.
    pub fn untrackTable(self: *Database, table: []const u8) Error!void {
        const t = try self.trackerOutsideTransaction();
        const id = try self.trackedId(t, table);
        t.untrack(id) catch |err| return tracking_api.mapError(err);
    }

    /// Replace `table`'s budgets; they are enforced at once, within the
    /// bounded cleanup, and by every later transaction.
    pub fn setTrackingBudgets(self: *Database, table: []const u8, budgets: TrackingBudgets) Error!void {
        const t = try self.trackerOutsideTransaction();
        const id = try self.trackedId(t, table);
        t.setBudgets(id, budgets, tracking_api.nowMs()) catch |err| return tracking_api.mapError(err);
    }

    /// Register `consumer` of `table` at the head revision, which it
    /// returns: the consumer reads every change committed after it.
    /// Registering again replaces the options, clears an expiry, moves the
    /// consumer to the head and invalidates its cursors.
    pub fn registerTrackingConsumer(self: *Database, table: []const u8, consumer: []const u8, options: TrackingConsumerOptions) Error!i64 {
        try tracking_api.checkConsumer(consumer);
        const t = try self.trackerOutsideTransaction();
        const id = try self.trackedId(t, table);
        return t.register(id, consumer, options, tracking_api.nowMs()) catch |err| tracking_api.mapError(err);
    }

    pub fn unregisterTrackingConsumer(self: *Database, table: []const u8, consumer: []const u8) Error!void {
        try tracking_api.checkConsumer(consumer);
        const t = try self.trackerOutsideTransaction();
        const id = try self.trackedId(t, table);
        t.unregister(id, consumer) catch |err| return tracking_api.mapError(err);
    }

    /// Why `consumer` expired, or null while it is live.
    pub fn trackingConsumerExpiry(self: *Database, table: []const u8, consumer: []const u8) Error!?TrackingExpiryReason {
        try tracking_api.checkConsumer(consumer);
        const t = try self.trackerFor();
        const id = try self.trackedId(t, table);
        return t.expiry(id, consumer) catch |err| tracking_api.mapError(err);
    }

    /// Read up to `options.limit` changes after `cursor` (null: after the
    /// consumer's acknowledged position), with the rows they name, in one
    /// snapshot: the open transaction's, or a read transaction of its own.
    /// The caller frees the page (`deinit`). In an open transaction that
    /// changed tracked rows, a failure such as a disk error can end that
    /// transaction: then every call returns `Conflict` until `rollback`.
    pub fn readTrackingPage(self: *Database, allocator: std.mem.Allocator, table: []const u8, consumer: []const u8, cursor: ?[]const u8, options: TrackingReadOptions) Error!TrackingPage {
        try tracking_api.checkConsumer(consumer);
        const t = try self.trackerFor();
        const id = try self.trackedId(t, table);
        return t.read(allocator, id, consumer, cursor, options) catch |err| tracking_api.mapError(err);
    }

    /// `consumer` applied every change of `table` through `revision` (a
    /// page's `ack_revision`). Also expires consumers past their lag limit
    /// or lease and reclaims history no consumer needs, within bounds.
    pub fn acknowledgeTracking(self: *Database, table: []const u8, consumer: []const u8, revision: i64) Error!void {
        try tracking_api.checkConsumer(consumer);
        const t = try self.trackerOutsideTransaction();
        const id = try self.trackedId(t, table);
        t.ack(id, consumer, revision, tracking_api.nowMs()) catch |err| return tracking_api.mapError(err);
    }

    /// One bounded maintenance transaction for `table`: lease and lag
    /// expiry, budget enforcement and reclamation. Returns whether more
    /// work remains.
    pub fn maintainTracking(self: *Database, table: []const u8) Error!bool {
        const t = try self.trackerOutsideTransaction();
        const id = try self.trackedId(t, table);
        const progress = t.maintain(id, tracking_api.nowMs()) catch |err| return tracking_api.mapError(err);
        return progress.more;
    }

    /// Discard `table`'s history: a new incarnation; every consumer must
    /// register again (`TrackingIncarnationChanged`).
    pub fn resetTracking(self: *Database, table: []const u8) Error!void {
        const t = try self.trackerOutsideTransaction();
        const id = try self.trackedId(t, table);
        t.reset(id) catch |err| return tracking_api.mapError(err);
    }

    /// `table`'s tracking status, read in one transaction. The caller
    /// frees it (`deinit`).
    pub fn trackingStatus(self: *Database, allocator: std.mem.Allocator, table: []const u8, options: TrackingStatusOptions) Error!TrackingStatus {
        const t = try self.trackerOutsideTransaction();
        const id = try self.trackedId(t, table);
        var st = t.status(allocator, id) catch |err| return tracking_api.mapError(err);
        errdefer st.deinit(allocator);
        if (options.physical_pages) st.physical_pages = t.physicalPages(id) catch |err| return tracking_api.mapError(err);
        return st;
    }

    // ------------------------------------------------- online index builds

    /// Online index builds (#419, docs/online-index.md): build an index on
    /// a table of `main` while writers keep writing, a bounded batch at a
    /// time, resumable after a stop or a crash.
    pub const IndexBuild = index_build_api.IndexBuild;
    pub const IndexBuildOptions = index_build_api.Options;
    pub const IndexBuildProgress = index_build_api.Progress;
    pub const IndexBuildViolation = index_build_api.Violation;
    pub const IndexBuildState = index_build_api.State;
    pub const IndexBuildStatus = index_build_api.Status;

    /// Builds write: a read-only handle (a replication standby is one) is
    /// refused before anything is written.
    fn indexBuildTracker(self: *Database) Error!*change_tracking.Tracker {
        if (comptime !change_tracking.available) return error.UnsupportedZovaVersion;
        if (!online_index.mutated(.read_only_unchecked) and self.isReadOnly()) {
            filesystem.setDetail(error.ReadOnly, "an online index build writes; open the database read-write", .{});
            return error.ReadOnly;
        }
        return self.trackerFor();
    }

    /// Start building the index of `sql`, one CREATE [UNIQUE] INDEX
    /// statement on a table of `main`. Null for IF NOT EXISTS when the
    /// index exists. The start creates the empty index and the build's
    /// state; `IndexBuild.step` does the rest. Runs its own transactions:
    /// inside the caller's, it fails with `ObjectTransactionActive`, as do a
    /// resume, a cancel and a step. A unique build refused at its first
    /// snapshot fails with `Constraint` and leaves nothing; `violation`,
    /// when given, then receives the duplicate key, which the caller frees
    /// (`IndexBuildViolation.deinit` with `allocator`).
    pub fn startIndexBuild(self: *Database, allocator: std.mem.Allocator, sql: []const u8, options: IndexBuildOptions, violation: ?*?IndexBuildViolation) Error!?*IndexBuild {
        if (violation) |v| v.* = null;
        const t = try self.indexBuildTracker();
        var early: ?IndexBuildViolation = null;
        errdefer if (early) |*v| {
            if (violation) |out| out.* = v.* else v.deinit(allocator);
        };
        const build = (online_index.Build.startReporting(allocator, &self.sqlite_db, t, sql, options.engine(), &early) catch |err| {
            if (err == error.Constraint and early != null) index_build_api.refusedDetail();
            return index_build_api.mapError(err);
        }) orelse return null;
        return try index_build_api.wrap(allocator, build);
    }

    /// Continue the build of index `name` that an earlier execution left
    /// (a stop, a failure, a process exit), from its durable state.
    pub fn resumeIndexBuild(self: *Database, allocator: std.mem.Allocator, name: []const u8, options: IndexBuildOptions) Error!*IndexBuild {
        const t = try self.indexBuildTracker();
        const build = online_index.Build.resumeBuild(allocator, &self.sqlite_db, t, name, options.engine()) catch |err| return index_build_api.mapError(err);
        return index_build_api.wrap(allocator, build);
    }

    /// Cancel the build of index `name` that an earlier execution left, or
    /// continue its interrupted cancellation: the handle's steps remove the
    /// index a batch at a time, then the build's state.
    pub fn cancelIndexBuild(self: *Database, allocator: std.mem.Allocator, name: []const u8, options: IndexBuildOptions) Error!*IndexBuild {
        const t = try self.indexBuildTracker();
        const build = online_index.Build.cancelBuild(allocator, &self.sqlite_db, t, name, options.engine()) catch |err| return index_build_api.mapError(err);
        return index_build_api.wrap(allocator, build);
    }

    /// The durable status of the build of index `name`, from its state row
    /// and the index's stored statement: what any handle or process sees.
    /// Null if there is no such build. The caller frees it (`deinit`).
    pub fn indexBuildStatus(self: *Database, allocator: std.mem.Allocator, name: []const u8) Error!?IndexBuildStatus {
        if (comptime !change_tracking.available) return error.UnsupportedZovaVersion;
        return online_index.describe(allocator, &self.sqlite_db, name) catch |err| index_build_api.mapError(err);
    }

    /// Every build's durable status, by name. The caller frees each entry
    /// (`deinit`) and the slice.
    pub fn listIndexBuilds(self: *Database, allocator: std.mem.Allocator) Error![]IndexBuildStatus {
        if (comptime !change_tracking.available) return error.UnsupportedZovaVersion;
        return online_index.describeAll(allocator, &self.sqlite_db) catch |err| index_build_api.mapError(err);
    }

    /// `Misuse` with a detail for an in-memory database and for read-only
    /// media, which have no commit protocol to replicate.
    fn requireReplicable(self: *const Database) Error!void {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        if (self.cwal_conn != null) return;
        filesystem.setDetail(error.Misuse, "replication needs a database file on writable media", .{});
        return error.Misuse;
    }

    // badbox-ignore zig/autocommit-is-not-idle: `releaseStatements` refuses a write that is still running
    fn beginReplicationTransition(self: *Database) Error!Reopen {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        const reopen = self.reopen orelse return error.Misuse;
        if (reopen.options.read_only) return error.ReadOnly;
        if (sqlite.c.sqlite3_get_autocommit(self.sqlite_db.handle) == 0) return transactionActive(&self.sqlite_db);
        errdefer self.attachTracker();
        try self.releaseStatements();
        return reopen;
    }

    /// Finalize every statement that Zova and SQLite keep on this handle,
    /// before it is closed and opened again: the caches, the tracker's (the
    /// reopened handle attaches its own) and those of FTS5 and R-Tree tables.
    /// `Misuse` if one is left, which is the caller's.
    fn releaseStatements(self: *Database) Error!void {
        self.kv_statements.deinit();
        self.kv_statements = .{};
        self.idle_statements.deinit();
        self.idle_statements = .{};
        cwal_set.releaseStatements(&self.sqlite_db);
        self.detachTracker();
        if (sqlite.c.sqlite3_next_stmt(self.sqlite_db.handle, null) == null) return;
        // A used virtual table keeps its statements prepared until it is
        // disconnected, and SQLite does that when it forgets the schema
        // (#719). Not beside a running statement, which is the caller's.
        if (!hasBusyStatement(&self.sqlite_db)) {
            if (self.cwal_conn) |conn| {
                conn.dropSchemas() catch |err| return cwal_set.mapError(err);
            } else try self.sqlite_db.exec("pragma writable_schema = reset");
            if (sqlite.c.sqlite3_next_stmt(self.sqlite_db.handle, null) == null) return;
        }
        filesystem.setDetail(error.Misuse, "a statement of this handle is still open; finalize it first", .{});
        return error.Misuse;
    }

    fn mainPathAlloc(self: *Database) Error![:0]u8 {
        const main_path = sqlite.c.sqlite3_db_filename(self.sqlite_db.handle, "main") orelse return error.Misuse;
        return std.heap.c_allocator.dupeSentinel(u8, std.mem.span(main_path), 0);
    }

    /// Attach this handle's change tracker (`tracker`), unless attached.
    /// A failure does not fail the open: tracked writes are refused on the
    /// handle, and tracking calls return the error.
    fn attachTracker(self: *Database) void {
        if (comptime !change_tracking.available) return;
        if (self.tracker != null) return;
        if (self.cwal_conn) |conn| if (cwal_set.isStandby(conn)) return;
        const hooks: change_tracking.Tracker.Hooks = if (self.cwal_conn) |conn| .{ .cwal = conn } else .own;
        self.tracker = change_tracking.Tracker.attachOwned(std.heap.c_allocator, self.sqlite_db, hooks) catch |err| {
            self.tracker_error = tracking_api.mapError(err);
            return;
        };
        self.tracker_error = null;
    }

    /// Internal, for tests, benchmarks and a caller-owned tracker
    /// (`Tracker.attachDatabase`): detach the tracker this handle attached.
    /// Tracked writes are refused on the handle until a tracker attaches.
    pub fn detachTracker(self: *Database) void {
        if (comptime !change_tracking.available) return;
        if (self.tracker) |t| t.deinit();
        self.tracker = null;
    }

    /// Close the underlying SQLite connection.
    pub fn deinit(self: *Database) void {
        self.detachTracker();
        self.main_graph_edge_types.deinit();
        self.removeBoundStores();
        for (self.retired_stores.items) |store| {
            store.edge_types.deinit();
            std.heap.c_allocator.destroy(store);
        }
        self.retired_stores.deinit(std.heap.c_allocator);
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

    /// Explicit repair at the installed data version; no implicit upgrade. It
    /// may delete data that cannot be repaired: for `trgm`, documents that lost
    /// trigrams or are otherwise invalid (#673).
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
    /// On a database file a writer's transaction is optimistic: it may end in
    /// `error.Conflict`, after which the caller rolls back and runs the whole
    /// transaction again.
    pub fn begin(self: *Database) Error!void {
        try self.sqlite_db.begin();
        self.preparable = false;
        self.notifications.begin() catch |err| {
            self.sqlite_db.rollback() catch {};
            return err;
        };
    }

    /// Start an immediate SQLite transaction and notification delivery scope.
    pub fn beginImmediate(self: *Database) Error!void {
        try self.sqlite_db.beginImmediate();
        self.preparable = false;
        self.notifications.begin() catch |err| {
            self.sqlite_db.rollback() catch {};
            return err;
        };
    }

    /// Start the transaction and notification scope of a fresh-build session
    /// (`zova_fresh_build_begin`), declared (#313, database/footprint.zig)
    /// over main, whose tables the session fills and checks, and the members
    /// its graph and vector loads route to. Ordinary calls are refused while
    /// a session is open, so no other member is reached. Like any begin, it
    /// is refused inside an open transaction, a preparable one included,
    /// which stays open. `zova_fresh_build_begin` joins an ordinary
    /// transaction with a savepoint instead, and refuses a preparable one.
    pub fn beginFreshBuild(self: *Database) Error!void {
        var footprint: Footprint = .main;
        // With no default store of a kind, the session's loads of that kind
        // fail and reach no member.
        const graphs: ?u8 = if (self.defaultGraphs()) |view| view.slot else |_| null;
        const vectors: ?u8 = if (self.defaultVectors()) |view| view.slot else |_| null;
        for ([_]?u8{ graphs, vectors }) |slot| {
            const member = Footprint.member(slot orelse continue);
            footprint.read |= member.read;
            footprint.write |= member.write;
        }
        // Without a commit protocol a session still starts beside a running
        // write, and the two are saved together.
        if (self.sqlite_db.coordinator() == null) try self.sqlite_db.beginImmediate() else try self.sqlite_db.beginDeclared(footprint);
        self.preparable = false;
        self.notifications.begin() catch |err| {
            self.sqlite_db.rollback() catch {};
            return err;
        };
    }

    /// Commit the active transaction, then deliver pending notifications.
    pub fn commit(self: *Database) Error!void {
        try self.sqlite_db.refuseInFunction();
        self.preparable = false;
        try self.sqlite_db.commit();
        self.notifications.commit();
    }

    /// Roll back the active transaction and discard pending notifications.
    pub fn rollback(self: *Database) Error!void {
        try self.sqlite_db.refuseInFunction();
        self.preparable = false;
        try self.sqlite_db.rollback();
        self.notifications.rollback();
    }

    // Prepared transactions (#410): a participant's side of a two-phase
    // commit run by an external coordinator. docs/concurrency.md,
    // "Prepared transactions", is the contract.

    /// The CWAL handle a prepared-transaction call runs on:
    /// `UnsupportedZovaVersion` on a build without CWAL, `Misuse` on a set
    /// without CWAL, `ReplicationStandby` on a standby. With `writes`,
    /// `ReadOnly` on a read-only handle.
    fn preparedConn(self: *Database, writes: bool) Error!*cwal_set.Conn {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        const conn = self.cwal_conn orelse {
            filesystem.setDetail(error.Misuse, "prepared transactions need a CWAL set; enable CWAL first", .{});
            return error.Misuse;
        };
        if (cwal_set.isStandby(conn)) {
            filesystem.setDetail(error.ReplicationStandby, "prepared transactions are not available on a replication standby", .{});
            return error.ReplicationStandby;
        }
        if (writes and self.read_only) return error.ReadOnly;
        return conn;
    }

    fn preparedSlot(self: *Database, member: PreparedMember) Error!u8 {
        return switch (member) {
            .main => 0,
            .store => |store| (try self.storeView(store.kind, store.name)).slot,
        };
    }

    /// Start a transaction that `prepareTransaction` can prepare (#410).
    /// It declares the members it reads and writes (`scope`, at least one
    /// write; a write is a read too): it waits up to the busy timeout for
    /// them, never ends in `Conflict`, and a call that reaches a member
    /// outside `scope` fails. Inside it, ordinary Zova calls and SQL run
    /// as in any transaction; `commit` and `rollback` end it as usual.
    ///
    /// `Misuse` on a set without CWAL, `ObjectTransactionActive` inside an
    /// open transaction, `ReadOnly` on a read-only handle, `ReplicationStandby` on a standby,
    /// `InvalidArgument` without a write, and `BoundStoreNotFound` for a
    /// store that is not bound.
    pub fn beginPreparable(self: *Database, scope: PreparableScope) Error!void {
        _ = try self.preparedConn(true);
        try self.sqlite_db.refuseInFunction();
        if (scope.writes.len == 0) return error.InvalidArgument;
        try self.refuseActiveTransaction();
        var footprint: Footprint = .{ .any_sql = true };
        for (scope.writes) |member| {
            const f = Footprint.member(try self.preparedSlot(member));
            footprint.read |= f.read;
            footprint.write |= f.write;
        }
        for (scope.reads) |member| footprint.read |= Footprint.readOf(try self.preparedSlot(member)).read;
        if (self.cwal_conn) |conn| cwal_set.releaseDecided(conn, footprint.read & ~footprint.write);
        try self.sqlite_db.beginDeclared(footprint);
        self.notifications.begin() catch |err| {
            self.sqlite_db.rollback() catch {};
            return err;
        };
        cwal_set.markPreparable(&self.sqlite_db);
        self.preparable = true;
    }

    /// Whether the open transaction is one `beginPreparable` started, and
    /// not a later one begun after SQL text ended that one.
    pub fn preparableOpen(self: *Database) bool {
        return self.preparable and cwal_set.markedPreparable(&self.sqlite_db) and hasActiveTransaction(&self.sqlite_db);
    }

    /// Prepare the open preparable transaction (`beginPreparable`) as
    /// `xid` (#410). The transaction ends whatever the result, with two
    /// exceptions.
    ///
    /// `ObjectTransactionActive`: a query is open on this handle, whatever it
    /// reads: a statement that has started and not ended, `returning` rows
    /// that are not all read, an object reader, a BLOB handle, or the
    /// query whose SQL function makes this call. Nothing was prepared or
    /// changed, and the transaction stays open: end the query and prepare
    /// again, or roll back (#887).
    ///
    /// `Misuse` in an SQL function of a write: the same holds.
    ///
    /// On success its changes are durable but invisible, and every member
    /// in its `scope`, read or written, is held until `resolvePrepared`
    /// commits or aborts it, from any writer handle of the set, in this
    /// process or another, also after a crash: a write to one is `Busy`. Its notifications are discarded: a prepared transaction's
    /// commit delivers no notifications, in this process or any other. Its
    /// durable effects (change tracking included) apply with its commit.
    ///
    /// The result is the prepare's token (`PreparedToken`, #418). It never
    /// fails the prepare: once the prepare is durable the call succeeds,
    /// also where no token covers it.
    ///
    /// On any other error it was rolled back. These errors mean that nothing was
    /// prepared: `UnsupportedZovaVersion` (a build without CWAL),
    /// `InvalidArgument` (an all-zero id), `Misuse` (no open
    /// preparable transaction, where any other open transaction stays
    /// open; it wrote nothing; or a member it wrote
    /// cannot take part: no outcome table, or no valid store id),
    /// `PreparedIdInUse`, `Busy` (a member it reads is write-held by
    /// another prepared transaction: an immediate no vote; or no hold
    /// slot is free) and `Conflict`. Any other error, `CantOpen`,
    /// `CommitSetBroken`, `CommitSetNeedsRepair` or `SqliteError`, means
    /// the prepare may have become durable before the failure: ask
    /// `preparedOutcome(xid)` (after reopening the set if this handle
    /// is broken), and resolve a `prepared` one as the coordinator
    /// decides.
    pub fn prepareTransaction(self: *Database, xid: PreparedXid) Error!PreparedToken {
        if (!cwal_set.available) return error.UnsupportedZovaVersion;
        try self.sqlite_db.refuseInFunction();
        const still_open = self.preparableOpen();
        // A conflict rolled it back, and no other transaction began since.
        const conflicted = self.preparable and cwal_set.markedPreparable(&self.sqlite_db) and self.sqlite_db.conflicted();
        // Before anything changes: the transaction stays open.
        const open_query = still_open and self.queryOpen() catch |err| {
            self.preparable = false;
            self.endPreparable();
            return err;
        };
        if (open_query) {
            filesystem.setDetail(error.ObjectTransactionActive, "a transaction cannot be prepared while a query is open on this handle; finish, reset or close it and prepare again: the transaction is still open", .{});
            return error.ObjectTransactionActive;
        }
        self.preparable = false;
        const conn = self.cwal_conn orelse return error.Misuse;
        if (!still_open and !conflicted) return error.Misuse;
        errdefer self.endPreparable();
        if (conflicted) return error.Conflict;
        if (std.mem.allEqual(u8, &xid, 0)) return error.InvalidArgument;
        const token = try cwal_set.prepare(conn, xid);
        self.notifications.rollback();
        return token;
    }

    /// Whether a query is open on this handle: a statement that has started
    /// and not ended, or a BLOB handle, whatever file it reads. After the
    /// prepare SQLite would go on reading the prepared pages, for every query
    /// beside it too, and a later commit replaces them (#887).
    fn queryOpen(self: *Database) Error!bool {
        if (cwal_set.mutated("prepare-beside-query")) return false;
        const db = self.sqlite_db.handle;
        var handles = false;
        var statement = sqlite.c.sqlite3_next_stmt(db, null);
        while (statement) |s| : (statement = sqlite.c.sqlite3_next_stmt(db, s)) {
            if (sqlite.c.sqlite3_stmt_busy(s) == 0) continue;
            // A BLOB handle is a statement without SQL. No savepoint starts
            // beside one that writes.
            if (sqlite.c.sqlite3_sql(s) != null or sqlite.c.sqlite3_stmt_readonly(s) == 0) return true;
            handles = true;
        }
        if (!handles) return false;
        // The caller's stay open.
        try self.closeHiddenHandles();
        statement = sqlite.c.sqlite3_next_stmt(db, null);
        while (statement) |s| : (statement = sqlite.c.sqlite3_next_stmt(db, s)) {
            if (sqlite.c.sqlite3_stmt_busy(s) != 0) return true;
        }
        return false;
    }

    /// SQLite's R-Tree and Geopoly keep a BLOB handle of their own open from a
    /// write to the end of the transaction, or to a savepoint.
    // badbox-ignore zig/own-savepoint-start-unseen: a preparable transaction is open, and after an error the prepare ends it
    fn closeHiddenHandles(self: *Database) Error!void {
        try self.sqlite_db.savepoint(prepare_savepoint);
        try self.sqlite_db.releaseSavepoint(prepare_savepoint);
    }

    fn endPreparable(self: *Database) void {
        if (hasActiveTransaction(&self.sqlite_db) or self.sqlite_db.conflicted()) self.sqlite_db.rollback() catch {};
        self.notifications.rollback();
    }

    /// Record `decision` for prepared transaction `xid` and release its
    /// holds (#410). A retry is safe: it returns the recorded outcome with
    /// `recorded` false, also when the other decision was recorded first
    /// (which changes nothing). An `unknown` id records nothing.
    ///
    /// `token` covers the recorded outcome, also on a retry (#418), and never
    /// changes the result: the resolution stands where it is `unavailable`,
    /// as on an invalidated history. A retry's token may name an earlier cut
    /// than the first call's, or one of a newer history. An `unknown` id has
    /// none, since nothing was resolved.
    ///
    /// A commit first checks every member it writes: if one is another
    /// store, another incarnation of it, or no longer at the prepare's
    /// base, it fails with `PreparedMemberChanged`, an invariant violation
    /// to investigate, not a retryable conflict. Nothing is applied and the
    /// transaction stays prepared and held. An abort still resolves it,
    /// unless the first member it writes (main, else the store in the lowest
    /// slot), which records the abort, is another store or incarnation: then
    /// the abort fails with `PreparedMemberChanged` too.
    ///
    /// Either decision fails with `CommitSetNeedsRepair`, and the
    /// transaction stays prepared and held, if its prepare file is damaged,
    /// or gone with no outcome recorded (#416). `Busy`, never `prepared`,
    /// while a prepare under this id runs, if it ended during the call, or if
    /// another transaction held a member this call needs past the busy
    /// timeout: this call recorded nothing, retry.
    ///
    /// `CantOpen`, `SqliteError`, `CommitSetBroken` or any other error not
    /// named here does not say which: the decision may already be recorded,
    /// since the prepare file is removed after it, or the file cannot be
    /// read now and nothing is recorded. Retry with the same decision, or
    /// ask `preparedOutcome` (after reopening the set if this handle is
    /// broken). After any failure repeat it: only that also releases holds
    /// the first call left (#833).
    ///
    /// `ObjectTransactionActive` inside an open transaction, `ReadOnly` on a read-only
    /// handle, `InvalidArgument` for an all-zero id.
    pub fn resolvePrepared(self: *Database, xid: PreparedXid, decision: PreparedDecision) Error!PreparedResolution {
        const conn = try self.preparedConn(true);
        try self.sqlite_db.refuseInFunction();
        try self.refuseActiveTransaction();
        if (std.mem.allEqual(u8, &xid, 0)) return error.InvalidArgument;
        const resolution = try cwal_set.resolvePrepared(conn, xid, decision == .commit);
        // A hold on main deferred history adoption (#402); the resolution
        // may have released it. Its result stands either way: a failed
        // adoption is retried at the next opportunity.
        cwal_set.adoptHistory(conn, &self.sqlite_db) catch {};
        cwal_set.adoptPaths(conn, &self.sqlite_db) catch {};
        return resolution;
    }

    /// The outcome of prepared transaction `xid` (#410), read at one cut.
    /// A read-only handle may ask. `ObjectTransactionActive` inside an open
    /// transaction.
    ///
    /// `Busy`, never `prepared` or `unknown`, while a prepare under this id
    /// runs, and after one died unfinished until a writer has recovered it:
    /// a writer's call does so itself, waiting up to the busy timeout; a
    /// read-only handle's cannot. Ask again; it is no vote (#416).
    pub fn preparedOutcome(self: *Database, xid: PreparedXid) Error!PreparedOutcome {
        const conn = try self.preparedConn(false);
        try self.refuseActiveTransaction();
        if (std.mem.allEqual(u8, &xid, 0)) return error.InvalidArgument;
        return cwal_set.preparedOutcome(conn, xid);
    }

    /// The recorded outcome of `xid` read in the open transaction, holds
    /// ignored: `committed`, `aborted` or `unknown`. For `zova info`. If a disk error
    /// here ends the open transaction, every call returns `Conflict` until
    /// `rollback`.
    pub fn recordedPreparedOutcome(self: *Database, xid: PreparedXid) Error!PreparedOutcome {
        const conn = self.cwal_conn orelse return .unknown;
        if (self.sqlite_db.conflicted()) return error.Conflict;
        const before = self.sqlite_db.beforeRaw();
        errdefer self.sqlite_db.afterRaw(before);
        return cwal_set.recordedOutcome(conn, xid);
    }

    /// Delete the recorded outcome of `xid` once its coordinator needs it
    /// no more (#410); true when there was one. `Busy` while `xid` is held:
    /// an unresolved prepared transaction is never discarded. A hold whose
    /// resolver died after it recorded the outcome is released first (#833).
    /// The id must
    /// still never be reused: afterwards it reads `unknown`, so a late
    /// resolution of the old transaction could not be told apart.
    pub fn forgetPrepared(self: *Database, xid: PreparedXid) Error!bool {
        const conn = try self.preparedConn(true);
        try self.sqlite_db.refuseInFunction();
        try self.refuseActiveTransaction();
        if (std.mem.allEqual(u8, &xid, 0)) return error.InvalidArgument;
        return cwal_set.forgetPrepared(conn, xid);
    }

    /// The prepared transactions outstanding on the set this handle has
    /// open (#410), from their sidecars: the ids a recovering coordinator
    /// resolves. The preparer of a listed id may still be running, or have
    /// died before its prepare was durable, or its resolver may have died
    /// after it recorded the outcome; `preparedOutcome` and
    /// `resolvePrepared` tell. Free the slice with `allocator`.
    pub fn preparedTransactions(self: *Database, allocator: std.mem.Allocator) Error![]PreparedTransaction {
        _ = try self.preparedConn(false);
        const path = try self.mainPathAlloc();
        defer std.heap.c_allocator.free(path);
        return inspectPreparedTransactions(allocator, path);
    }

    /// Create a named SQLite savepoint on this Zova connection.
    ///
    /// Names use Zova's strict savepoint identifier rule: ASCII, 1-64 bytes,
    /// first byte `[A-Za-z_]`, remaining bytes `[A-Za-z0-9_]`, and no
    /// case-insensitive `_zova_` prefix.
    ///
    /// `Misuse` on database files in an SQL function that a query calls
    /// outside a transaction: use `withSavepoint` there.
    pub fn savepoint(self: *Database, name: []const u8) Error!void {
        try self.sqlite_db.refuseSavepoint();
        try self.openSavepoint(name);
    }

    fn openSavepoint(self: *Database, name: []const u8) Error!void {
        const followed = self.notifications.following() and hasActiveTransaction(&self.sqlite_db);
        const owner = try self.sqlite_db.startSavepoint(name);
        if (followed) return;
        self.notifications.beginAtSavepoint(name) catch |err| {
            self.sqlite_db.undoSavepoint(name, owner);
            return err;
        };
    }

    /// Roll back changes made after a named SQLite savepoint.
    ///
    /// SQLite keeps the savepoint active after `ROLLBACK TO`; call
    /// `releaseSavepoint` when the checkpoint should be removed.
    pub fn rollbackToSavepoint(self: *Database, name: []const u8) Error!void {
        try self.sqlite_db.rollbackToSavepoint(name);
    }

    /// Release a named SQLite savepoint. Releasing the one that started the
    /// transaction commits it. When that commit is refused, either what it
    /// wrote is still there and the release can be tried again, or it is
    /// gone: then `commit` and `releaseSavepoint` fail until `rollback`, or
    /// `rollbackToSavepoint` of that same savepoint.
    pub fn releaseSavepoint(self: *Database, name: []const u8) Error!void {
        try self.sqlite_db.releaseSavepoint(name);
    }

    /// Run a callback inside a named SQLite savepoint.
    ///
    /// The savepoint is released when the callback succeeds. If the callback
    /// returns an error, Zova rolls back to the savepoint, releases it, and then
    /// returns the callback error unless cleanup itself fails. A release that
    /// fails, such as a commit that breaks a deferred foreign key, is undone in
    /// the same way, and its error is returned. No transaction this call
    /// started stays open or, after a `Conflict`, blocks the handle; one the
    /// caller opened does.
    ///
    /// If the callback ends the savepoint itself, the call fails, also when
    /// the callback succeeded, and undoes nothing: what the callback wrote
    /// before that is a part of the caller's transaction, or saved. A
    /// savepoint of the caller's with the same name stays as it is.
    pub fn withSavepoint(
        self: *Database,
        name: []const u8,
        context: anytype,
        comptime callback: fn (@TypeOf(context)) Error!void,
    ) Error!void {
        const owned = !inCallerTransaction(&self.sqlite_db);
        const owner: sqlite.TransactionOwner = if (owned) .call else .caller;
        try self.openSavepoint(name);
        // A write the callback left running blocks every release, so only a
        // rollback ends the transaction then. After a `Conflict` on a CWAL
        // set, only a rollback makes the handle usable again.
        defer if (owned and (inCallerTransaction(&self.sqlite_db) or self.sqlite_db.conflicted())) self.rollback() catch {};
        const depth = self.sqlite_db.savepointDepth(name);
        var watch: sqlite.SavepointWatch = undefined;
        self.sqlite_db.watchSavepoints(&watch);
        const result = callback(context);
        watch.end();
        const ended = if (cwal_set.mutated("savepoint-by-name-only"))
            self.sqlite_db.savepointDepth(name) == 0
        else if (cwal_set.mutated("savepoint-depth-only-after-callback"))
            self.sqlite_db.savepointDepth(name) < depth
        else
            watch.lowest < depth;
        // After a loss, `Conflict` says more: the caller can try again.
        if (ended and !self.sqlite_db.lostEverything()) return self.sqlite_db.noSavepoint(name);
        // If the callback ended the savepoint, there is nothing to undo.
        const undoes = !ended;
        result catch |callback_err| {
            self.releaseAbove(name, depth) catch |cleanup_err| {
                if (undoes) self.sqlite_db.abandonTransaction(owner);
                return cleanup_err;
            };
            self.rollbackToSavepoint(name) catch |cleanup_err| {
                if (undoes) self.sqlite_db.abandonTransaction(owner);
                return cleanup_err;
            };
            self.releaseSavepoint(name) catch |cleanup_err| return cleanup_err;
            return callback_err;
        };
        self.releaseOwn(name, depth) catch |release_err| {
            self.releaseAbove(name, depth) catch {
                if (undoes) self.sqlite_db.abandonTransaction(owner);
                return release_err;
            };
            self.rollbackToSavepoint(name) catch {
                if (undoes) self.sqlite_db.abandonTransaction(owner);
                return release_err;
            };
            self.releaseSavepoint(name) catch {};
            return release_err;
        };
    }

    /// Release the savepoints named `name` that lie above the one at `depth`:
    /// SQL reaches only the newest of a name.
    fn releaseAbove(self: *Database, name: []const u8, depth: usize) Error!void {
        if (cwal_set.mutated("savepoint-by-name-only")) return;
        while (self.sqlite_db.savepointDepth(name) > depth) try self.releaseSavepoint(name);
    }

    fn releaseOwn(self: *Database, name: []const u8, depth: usize) Error!void {
        try self.releaseAbove(name, depth);
        try self.releaseSavepoint(name);
    }

    /// Reclaim SQLite free pages with an explicit in-place `VACUUM`.
    ///
    /// Zova never runs `VACUUM` automatically after object or vector deletes.
    /// This method is a thin SQLite wrapper for applications that deliberately
    /// want SQLite to rebuild the database file and potentially shrink it.
    /// On a CWAL set it rebuilds main only, as one single-file commit, and
    /// fails with `ReadOnly` on a reader. `ObjectTransactionActive` inside a
    /// transaction.
    ///
    /// Fails with `Misuse`, and changes nothing, while a tracked table has
    /// neither a primary key nor an index: `VACUUM` gives its rows new row
    /// numbers, by which its changes are logged. So does the SQL statement
    /// on this handle.
    pub fn vacuum(self: *Database) Error!void {
        try self.refuseCallerTransaction();
        // `Statement.step` runs `vacuum_guard.check` for this one.
        const conn = self.cwal_conn orelse return self.exec("vacuum");
        if (!cwal_set.isWriter(conn)) return error.ReadOnly;
        // Another handle can track a table, or drop an index, between the
        // check and main's lock.
        for (0..max_vacuum_checks) |_| {
            const checked = cwal_set.mainHeader(conn);
            try vacuum_guard.check(&self.sqlite_db);
            if (checked == null) continue;
            try cwal_set.beginVacuum(conn, false);
            defer cwal_set.endVacuum(conn);
            const locked = cwal_set.mainHeader(conn) orelse continue;
            if (!std.mem.eql(u8, &locked, &checked.?)) continue;
            return self.exec("vacuum");
        }
        return error.Busy;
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
    /// rollback, and savepoint release semantics. After a `Conflict` ended the
    /// transaction it fails with `Conflict` until the rollback. In a transaction
    /// that SQL text began, which has no scope to hold the message, it fails
    /// with `InvalidArgument`.
    pub fn notify(self: *Database, channel: []const u8, payload: []const u8) Error!void {
        try self.notifications.notify(channel, payload);
    }

    /// Create a named graph for application-provided relationship nodes.
    pub fn createGraph(self: *Database, name: []const u8) Error!void {
        return (try self.defaultGraphs()).createGraph(name);
    }

    /// Delete a graph and all of its Zova-owned graph nodes and edges.
    pub fn deleteGraph(self: *Database, name: []const u8) Error!void {
        return (try self.defaultGraphs()).deleteGraph(name);
    }

    /// Return whether a graph exists.
    pub fn hasGraph(self: *Database, name: []const u8) Error!bool {
        return (try self.defaultGraphs()).hasGraph(name);
    }

    /// Return owned metadata for one graph.
    pub fn graphInfo(self: *Database, allocator: std.mem.Allocator, name: []const u8) Error!GraphInfo {
        return (try self.defaultGraphs()).graphInfo(allocator, name);
    }

    /// List graphs sorted by ascending name.
    pub fn listGraphs(self: *Database, allocator: std.mem.Allocator) Error!GraphList {
        return (try self.defaultGraphs()).listGraphs(allocator);
    }

    /// Create or update a graph node.
    pub fn putGraphNode(self: *Database, input: GraphNodeInput) Error!void {
        return (try self.defaultGraphs()).putGraphNode(input);
    }

    /// Upsert graph nodes atomically, using a savepoint in a caller transaction.
    pub fn putGraphNodes(self: *Database, inputs: []const GraphNodeInput) Error!void {
        return (try self.defaultGraphs()).putGraphNodes(inputs);
    }

    /// Upsert graph nodes atomically and return aligned opaque row keys.
    pub fn putGraphNodesKeyed(self: *Database, inputs: []const GraphNodeInput, out_keys: []i64) Error!void {
        return (try self.defaultGraphs()).putGraphNodesKeyed(inputs, out_keys);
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
        return (try self.defaultGraphs()).buildFreshGraphKeyed(graph_name, nodes, edges, out_node_keys, out_edge_keys);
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
        return (try self.defaultGraphs()).buildFreshGraphKeyedProfiled(graph_name, nodes, edges, out_node_keys, out_edge_keys, profile);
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
        return (try self.defaultGraphs()).buildFreshGraphPreparedKeyed(graph_name, nodes, edges, out_node_keys, out_edge_keys);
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
        return (try self.defaultGraphs()).buildFreshGraphPreparedKeyedProfiled(graph_name, nodes, edges, out_node_keys, out_edge_keys, profile);
    }

    /// Return an owned graph node.
    pub fn getGraphNode(self: *Database, allocator: std.mem.Allocator, graph_name: []const u8, node_id: []const u8) Error!GraphNode {
        return (try self.defaultGraphs()).getGraphNode(allocator, graph_name, node_id);
    }

    /// Return whether a graph node exists.
    pub fn hasGraphNode(self: *Database, graph_name: []const u8, node_id: []const u8) Error!bool {
        return (try self.defaultGraphs()).hasGraphNode(graph_name, node_id);
    }

    /// Delete a graph node and its incident graph edges only.
    pub fn deleteGraphNode(self: *Database, graph_name: []const u8, node_id: []const u8) Error!void {
        return (try self.defaultGraphs()).deleteGraphNode(graph_name, node_id);
    }

    /// Delete graph nodes and incident edges atomically, including in caller transactions.
    pub fn deleteGraphNodes(self: *Database, graph_name: []const u8, node_ids: []const []const u8) Error!void {
        return (try self.defaultGraphs()).deleteGraphNodes(graph_name, node_ids);
    }

    /// Create an explicit directed graph edge.
    pub fn putGraphEdge(self: *Database, input: GraphEdgeInput) Error!void {
        return (try self.defaultGraphs()).putGraphEdge(input);
    }

    /// Insert graph edges atomically, using a savepoint in a caller transaction.
    pub fn putGraphEdges(self: *Database, inputs: []const GraphEdgeInput) Error!void {
        return (try self.defaultGraphs()).putGraphEdges(inputs);
    }

    /// Insert graph edges atomically and return aligned opaque row keys.
    pub fn putGraphEdgesKeyed(self: *Database, inputs: []const GraphEdgeInput, out_keys: []i64) Error!void {
        return (try self.defaultGraphs()).putGraphEdgesKeyed(inputs, out_keys);
    }

    pub fn graphEdgePayloadsGetMany(self: *Database, allocator: std.mem.Allocator, graph_name: []const u8, keys: []const i64) Error!GraphEdgePayloadLookupList {
        return (try self.defaultGraphs()).graphEdgePayloadsGetMany(allocator, graph_name, keys);
    }

    pub fn replaceGraphEdgePayloads(self: *Database, graph_name: []const u8, replacements: []const GraphEdgePayloadReplacement) Error!void {
        return (try self.defaultGraphs()).replaceGraphEdgePayloads(graph_name, replacements);
    }

    /// Return whether an explicit graph edge exists.
    pub fn hasGraphEdge(self: *Database, graph_name: []const u8, from_node_id: []const u8, edge_type: []const u8, to_node_id: []const u8) Error!bool {
        return (try self.defaultGraphs()).hasGraphEdge(graph_name, from_node_id, edge_type, to_node_id);
    }

    /// Return an owned explicit graph edge.
    pub fn getGraphEdge(self: *Database, allocator: std.mem.Allocator, graph_name: []const u8, from_node_id: []const u8, edge_type: []const u8, to_node_id: []const u8) Error!GraphEdge {
        return (try self.defaultGraphs()).getGraphEdge(allocator, graph_name, from_node_id, edge_type, to_node_id);
    }

    /// Delete an explicit graph edge.
    pub fn deleteGraphEdge(self: *Database, input: GraphEdgeInput) Error!void {
        return (try self.defaultGraphs()).deleteGraphEdge(input);
    }

    /// Delete graph edges atomically, using a savepoint in a caller transaction.
    /// Missing endpoints and edges are ignored for replay safety.
    pub fn deleteGraphEdges(self: *Database, inputs: []const GraphEdgeInput) Error!void {
        return (try self.defaultGraphs()).deleteGraphEdges(inputs);
    }

    /// Return bounded incoming or outgoing graph neighbors.
    pub fn graphNeighbors(self: *Database, allocator: std.mem.Allocator, options: GraphNeighborsOptions) Error!GraphNeighborList {
        return (try self.defaultGraphs()).graphNeighbors(allocator, options);
    }

    /// Return bounded incoming or outgoing neighbors with opaque row keys.
    pub fn graphNeighborsKeyed(self: *Database, allocator: std.mem.Allocator, options: GraphNeighborsOptions) Error!GraphKeyedNeighborList {
        return (try self.defaultGraphs()).graphNeighborsKeyed(allocator, options);
    }

    pub fn graphNodesGetManyKeyed(self: *Database, allocator: std.mem.Allocator, graph_name: []const u8, keys: []const i64) Error!GraphKeyedNodeLookupList {
        return (try self.defaultGraphs()).graphNodesGetManyKeyed(allocator, graph_name, keys);
    }

    pub fn graphEdgesGetManyKeyed(self: *Database, allocator: std.mem.Allocator, graph_name: []const u8, keys: []const i64) Error!GraphKeyedEdgeLookupList {
        return (try self.defaultGraphs()).graphEdgesGetManyKeyed(allocator, graph_name, keys);
    }

    /// Count incoming or outgoing graph edges, optionally restricted by type.
    pub fn graphDegree(self: *Database, options: GraphDegreeOptions) Error!u64 {
        return (try self.defaultGraphs()).graphDegree(options);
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
        return (try self.defaultGraphs()).graphDegreeManyKeyed(graph_name, node_keys, direction, edge_type, out_degrees);
    }

    /// Return independently bounded opaque-key node and edge topology pages.
    pub fn graphScan(self: *Database, allocator: std.mem.Allocator, options: GraphScanOptions) Error!GraphScanResult {
        return (try self.defaultGraphs()).graphScan(allocator, options);
    }

    /// Return a bounded directed walk from one graph node.
    pub fn graphWalk(self: *Database, allocator: std.mem.Allocator, options: GraphWalkOptions) Error!GraphWalk {
        return (try self.defaultGraphs()).graphWalk(allocator, options);
    }

    /// Return a bounded incoming or outgoing directed walk from one graph node.
    pub fn graphWalkDirection(self: *Database, allocator: std.mem.Allocator, options: GraphWalkDirectionOptions) Error!GraphWalk {
        return (try self.defaultGraphs()).graphWalkDirection(allocator, options);
    }

    /// Run an incoming or outgoing graph walk with diagnostic stage metrics.
    pub fn graphWalkDirectionProfiled(
        self: *Database,
        allocator: std.mem.Allocator,
        options: GraphWalkDirectionOptions,
        profile: *GraphWalkScanProfile,
    ) Error!GraphWalk {
        return (try self.defaultGraphs()).graphWalkDirectionProfiled(allocator, options, profile);
    }

    /// Copy this database to a new `.zova` destination with SQLite's online
    /// backup API.
    ///
    /// The destination must not already exist. When verification is enabled,
    /// Zova opens the copy, runs SQLite `quick_check`, and validates object,
    /// chunk, vector, and graph rows through the public read paths.
    ///
    /// A set whose bound stores are all named `default` is copied into one
    /// self-contained file: each store's rows go into main's tables of its
    /// kind. That copy holds only Zova's storage of each store, so it fails
    /// with `Misuse` when a store file holds a table, view, index or trigger
    /// Zova does not own (#574). Any other set, and every set with
    /// `options.store_files`, is copied as a set: each bound store into its
    /// own new file beside the destination, `<stem>.<kind>s.<name>.zova`
    /// (for example `copy.vectors.images.zova`), bound to the copied main.
    /// None of those files may exist either.
    ///
    /// On native builds the copy is a CWAL set of its own, whatever this
    /// database's protocol. It takes over no commit marker, prepared
    /// transaction or replication history, and its `application_id` is the
    /// protocol's.
    ///
    /// Every file is written as `<its name>.<random>.unfinished` and renamed
    /// once the whole copy is complete, main last. A crash can leave such
    /// files, which can be deleted, and store files without a main. When
    /// another file took a name meanwhile, the copy fails with
    /// `DestinationExists`. It fails the same way, before it writes anything,
    /// when a deleted database left a non-empty `-wal` or `-journal`, or a
    /// `-zwal` with commits, at one of the names, or a `-prep` directory
    /// with an unresolved prepared transaction or the `-node`, `-repl` or
    /// `-standby` of a replicating database or standby at
    /// `destination_path`, or at a store's name a `-cwal-own` that names
    /// another database; the message names it, and Zova never deletes it.
    ///
    /// Fails with `Busy`, before it touches a file, while a write outside a
    /// transaction still runs on this handle, such as an `insert` whose
    /// `returning` rows are not all read. Fails with `Busy` as well inside a
    /// transaction with uncommitted changes in any file of the set; one that
    /// only read does not stop it. And it fails with `Busy` while a query is
    /// open that was open when a commit of this handle failed and was undone.
    pub fn backupTo(self: *Database, destination_path: [:0]const u8, options: BackupOptions) Error!void {
        try self.refuseRunningWrite();
        try self.refuseUndecidedCopy();
        var files: CopyFiles = try .init(destination_path, .copy);
        defer files.deinit();
        try self.copySetPages(&files, options.store_files, options.progress);
        try self.finishCopy(&files, options.verify, options.progress);
    }

    /// Copy main into its file of `files` page by page, then each store:
    /// inline into the copied main, or into a file this adds to `files`.
    fn copySetPages(self: *Database, files: *CopyFiles, store_files: bool, progress: ?ProgressCallback) Error!void {
        // A CWAL set: one read of every member at one commit, held from the
        // choice of files through the store copies, so a store another
        // handle binds or unbinds is copied or left out whole (#668).
        try self.refreshStores();
        try self.refuseUncommittedSetWrite();
        const read_scope = if (self.cwal_conn != null) try self.beginRead(null) else false;
        defer self.endRead(read_scope);
        try self.syncStores();
        var buffer: [max_set_members]wal_mode.Member = undefined;
        const stores = self.setMembers(&buffer)[1..];
        if (self.copiesToFiles(store_files)) {
            for (stores) |member| {
                const store = self.stores[member.slot - 1].?;
                try files.addStore(store.kind, store.name());
            }
        } else try self.refuseForeignStoreObjects();
        try files.create();
        {
            var dest = try sqlite.Database.open(files.main.unfinished);
            defer dest.deinit();
            try backupMainDatabaseReporting(&self.sqlite_db, &dest, progress, .main, 0);
        }
        cwal_set.hit("copy-main-copied");
        if (files.count == 0) return self.inlineBoundStoresIntoDestination(files.main.unfinished, progress);
        for (stores, files.stores[0..files.count]) |member, *file| {
            var dest = try sqlite.Database.open(file.unfinished);
            defer dest.deinit();
            try backupSchemaReporting(&self.sqlite_db, member.schema, &dest, progress, member.member, member.slot);
        }
        cwal_set.hit("copy-stores-copied");
    }

    /// Whether a copy puts the stores into files of their own.
    fn copiesToFiles(self: *const Database, store_files: bool) bool {
        return self.hasBoundStores() and (store_files or !self.copiesInline());
    }

    /// Copy this database's main schema and data into a new in-memory database
    /// using SQLite's online backup API.
    ///
    /// The returned database is isolated, volatile, and initialized with the
    /// same connection-local SQL vector/graph helpers and notification wiring
    /// as an opened database. Its stores are held inline, so a set with a
    /// store not named `default` fails with `Misuse` (`backupTo`).
    fn restoreIntoMemory(self: *Database, registry: ExtensionRegistry) Error!Database {
        var raw = try sqlite.Database.open(":memory:");
        errdefer raw.deinit();
        // The caller gets this connection, with triggers on (#813).
        try cwal_set.stopTriggers(&raw);
        {
            // See `backupTo`.
            const read_scope = if (self.cwal_conn != null) try self.beginRead(null) else false;
            defer self.endRead(read_scope);
            try self.syncStores();
            try backupMainDatabase(&self.sqlite_db, &raw);
            try @import("vector_maintenance.zig").register(&raw);
            try self.inlineBoundStoresIntoDatabase(&raw, null);
        }
        // badbox-ignore zig/protocol-state-kept-without-connection: always cleared; only the read above asks for the connection
        try clearCommitProtocol(&raw);
        try cwal_set.startTriggers(&raw);
        try enableForeignKeys(&raw);
        try vector_sql.register(&raw);
        try graph_sql.register(&raw);
        try extension_impl.registerSqlForInstalled(&raw, registry);
        const notifications = try initNotifications(&raw);
        errdefer abandonNotifications(&raw, notifications);
        return .{ .sqlite_db = raw, .notifications = notifications, .extension_registry = registry };
    }

    /// Write a compact copy to a new `.zova` destination using SQLite
    /// `VACUUM INTO`.
    ///
    /// This is the explicit space-reclaiming copy path. The source database is
    /// not replaced, and the destination must not already exist. The copy uses
    /// `auto_vacuum = incremental`, so `reclaimSpace` works on it. On a CWAL
    /// set it needs a writer handle and fails with `ReadOnly` on a reader.
    ///
    /// Other handles may commit meanwhile. A copy of a CWAL set holds one
    /// committed state of every member. When main changed while
    /// `VACUUM INTO` ran, an inline copy takes main again, page by page, and
    /// compacts that copy, which needs more time and disk space, and fails
    /// when an index of main uses an SQL function the caller registered. A
    /// query that is open on this handle has the same effect; the copy then
    /// holds what the query reads, as with `backupTo`.
    ///
    /// Stores are copied as `backupTo` copies them: inline when every bound
    /// store is named `default` and `options.store_files` is not set, else
    /// each into its own compacted file beside the destination. A write that
    /// still runs on this handle fails the call as it fails `backupTo`.
    pub fn compactTo(self: *Database, destination_path: [:0]const u8, options: CompactOptions) Error!void {
        try self.refuseRunningWrite();
        try self.refuseUndecidedCopy();
        try self.refreshStores();
        var files: CopyFiles = try .init(destination_path, .copy);
        defer files.deinit();
        if (self.copiesToFiles(options.store_files)) return self.compactToFiles(&files, options);
        {
            const read_scope = if (self.cwal_conn != null) try self.beginRead(null) else false;
            defer self.endRead(read_scope);
            try self.syncStores();
            try self.refuseForeignStoreObjects();
        }

        try self.refuseCallerTransaction();
        // `VACUUM INTO` cannot report pages as it copies: report its start and end.
        const pages = try schemaPageCount(&self.sqlite_db, "main");
        try ProgressCallback.emit(options.progress, .{ .phase = .copy, .member = .main, .done = 0, .total = pages });

        // Format 13 copies are incremental whatever the source's mode, so
        // compaction is the conversion path for older files. SQLite keeps this
        // setting for every later `VACUUM` on this connection, which matches
        // the format-13 creation policy. Preparing the pragma sets it. Running
        // it would write main, whose lock another write or a prepared
        // transaction may hold (#876). A read-only handle is refused there,
        // before any lock.
        {
            var mode = try self.prepare("pragma main.auto_vacuum = incremental");
            defer mode.deinit();
            if (self.isReadOnly() or cwal_set.mutated("compact-locks-main")) while (try mode.step() == .row) {};
        }
        var vacuum_stmt = try self.prepare("vacuum into ?");
        defer vacuum_stmt.deinit();

        try files.create();
        try vacuum_stmt.bindText(1, files.main.unfinished);
        // `VACUUM INTO` runs alone: beside a query of this handle, main is
        // copied page by page, as when another handle changed it (#876).
        const beside_query = !cwal_set.mutated("compact-vacuums-beside-query") and sqlite.runsStatement(self.sqlite_db.handle);
        // `VACUUM INTO` reads main outside any transaction, so another handle
        // can commit to main and a store before the stores are read (#655).
        const shares_read = self.cwal_conn != null;
        const vacuumed_version = if (shares_read) try self.dataVersion("main") else 0;
        const vacuumed_stores = self.stores_generation;
        if (!beside_query) {
            if (self.cwal_conn) |conn| try cwal_set.beginVacuum(conn, true);
            defer if (self.cwal_conn) |conn| cwal_set.endVacuum(conn);
            try vacuum_stmt.expectDone();
        }
        var main_changed = beside_query;
        var needs_files = false;
        {
            // One read of every member at one commit, held through the store
            // copies: main as vacuumed belongs to it unless main changed.
            const read_scope = if (shares_read) try self.beginRead(null) else false;
            defer self.endRead(read_scope);
            try self.syncStores();
            needs_files = self.copiesToFiles(options.store_files);
            // Also without stores: `VACUUM INTO` takes what a transaction that
            // is being prepared, or whose process died there, has in main's
            // WAL (#939).
            const checked = !cwal_set.mutated("compact-main-unchecked") or self.hasBoundStores() or self.stores_generation != vacuumed_stores;
            if (shares_read and checked and try self.dataVersion("main") != vacuumed_version) main_changed = true;
            if (main_changed and !needs_files) {
                files.restart();
                try files.create();
                var dest = try sqlite.Database.open(files.main.unfinished);
                defer dest.deinit();
                try backupMainDatabase(&self.sqlite_db, &dest);
            }
            if (!needs_files) {
                try ProgressCallback.emit(options.progress, .{ .phase = .copy, .member = .main, .done = pages, .total = pages });
                try self.inlineBoundStoresIntoDestination(files.main.unfinished, options.progress);
            }
        }
        // Another handle bound a store meanwhile that needs its own file.
        if (needs_files) {
            files.restart();
            return self.compactToFiles(&files, options);
        }
        cwal_set.hit("copy-main-copied");
        if (beside_query) {
            try vacuumMainCopy(&files, self.extension_registry, "a query of this handle is open, and the copy of main made beside it", "; compact again once the query has ended");
        } else if (main_changed) try vacuumMainCopy(&files, self.extension_registry, "main changed while it was compacted, and its second copy", "; compact again while nothing else writes to main");
        try self.finishCopy(&files, options.verify, options.progress);
    }

    /// `VACUUM INTO` attaches its target, and a set can use every attach
    /// slot: copy each member page by page, as `backupTo` does, then vacuum
    /// each copy on its own connection. Main's copy keeps its row numbers.
    fn compactToFiles(self: *Database, files: *CopyFiles, options: CompactOptions) Error!void {
        if (self.cwal_conn) |conn| if (!cwal_set.isWriter(conn)) return error.ReadOnly;
        try self.copySetPages(files, options.store_files, options.progress);
        try vacuumMainCopy(files, self.extension_registry, "the copy of main", "");
        for (files.stores[0..files.count]) |*file| try vacuumCopy(file.unfinished);
        try self.finishCopy(files, options.verify, options.progress);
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
    /// call owns its step boundaries, and with `error.Busy` while a write on
    /// this handle still runs outside one.
    // badbox-ignore zig/autocommit-is-not-idle: `refuseRunningWrite` refuses a write that is still running
    pub fn reclaimSpace(self: *Database, options: ReclaimOptions) Error!ReclaimResult {
        if (options.step_pages == 0) return error.InvalidArgument;
        if (sqlite.c.sqlite3_get_autocommit(self.sqlite_db.handle) == 0) return transactionActive(&self.sqlite_db);
        try self.refuseRunningWrite();
        try self.refreshStores();

        const reclaim = @import("database/reclaim.zig");
        var budget = reclaim.Budget.init(options.max_pages);
        var result: ReclaimResult = .{};
        var buffer: [max_set_members]wal_mode.Member = undefined;
        for (self.setMembers(&buffer)) |member| {
            result.entries[result.count] = try reclaim.reclaimSchema(&self.sqlite_db, member.schema, member.member, member.slot, options.step_pages, &budget);
            result.count += 1;
        }
        return result;
    }

    /// Run a WAL checkpoint on every member of this set: the main database,
    /// then each attached object, vector and graph store. Members not in WAL
    /// mode report zero frames. A member whose
    /// checkpoint could not finish because another handle held a lock reports
    /// `busy` instead of failing the call. Fails with
    /// `ObjectTransactionActive` inside a transaction, and while a query on
    /// this handle still reads one of the files.
    // badbox-ignore zig/autocommit-is-not-idle: `refreshStores` finds nothing to change beside a running write, which keeps other handles from changing the stores
    pub fn checkpoint(self: *Database, mode: CheckpointMode) Error!CheckpointResult {
        if (sqlite.c.sqlite3_get_autocommit(self.sqlite_db.handle) == 0) return transactionActive(&self.sqlite_db);
        var buffer: [max_set_members]wal_mode.Member = undefined;
        // A query left open by a transaction that has ended still reads its
        // files, and SQLite does not checkpoint a file that this connection
        // reads (#702).
        // A listed store that another handle unbound can be detached already:
        // its state is then -1.
        for (self.setMembers(&buffer)) |member| {
            if (sqlite.c.sqlite3_txn_state(self.sqlite_db.handle, member.schema.ptr) > sqlite.c.SQLITE_TXN_NONE) return transactionActive(&self.sqlite_db);
        }
        try self.refreshStores();
        var result: CheckpointResult = .{};
        // A CWAL writer checkpoints through the engine; a CWAL reader's
        // direct checkpoint is refused by the VFS and reports busy.
        const cwal_writer: ?*cwal_set.Conn = if (self.cwal_conn) |conn| (if (cwal_set.isWriter(conn)) conn else null) else null;
        for (self.setMembers(&buffer)) |member| {
            if (!self.listsMember(member)) continue;
            result.entries[result.count] = wal_mode.checkpoint(&self.sqlite_db, member, mode, cwal_writer) catch |err| {
                if (self.unboundSince(member)) continue;
                return err;
            };
            result.count += 1;
        }
        return result;
    }

    /// Report whether any member of this set changed since the previous call
    /// on this handle: a commit through this handle, another handle, or
    /// another process. The first call on a handle reports true. Inside a
    /// transaction, commits by others show up after it ends. Each call costs
    /// one `pragma data_version` per member and touches no table.
    /// On a CWAL set it follows stores that other handles bind, split or
    /// unbind.
    pub fn hasChanged(self: *Database) Error!bool {
        try self.refreshStores();
        var buffer: [max_set_members]wal_mode.Member = undefined;
        var versions: [max_set_members]u32 = undefined;
        var count: usize = 0;
        for (self.setMembers(&buffer)) |member| {
            if (!self.listsMember(member)) continue;
            versions[count] = self.dataVersion(member.schema) catch |err| {
                if (self.unboundSince(member)) continue;
                return err;
            };
            count += 1;
        }
        const changed = self.change_member_count != count or
            !std.mem.eql(u32, self.change_versions[0..count], versions[0..count]);
        @memcpy(self.change_versions[0..count], versions[0..count]);
        self.change_member_count = @intCast(count);
        return changed;
    }

    /// The pager's data version of one member. It changes on commits by
    /// this connection and by others, but the pager notices another
    /// connection's commit only when a read transaction starts, so the
    /// pragma runs first to start one.
    fn dataVersion(self: *Database, schema: [:0]const u8) Error!u32 {
        var sql_buffer: [128]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&sql_buffer, "pragma {s}.data_version", .{schema}, 0) catch return error.InvalidArgument;
        try self.sqlite_db.exec(sql);
        var data_version: c_uint = 0;
        const rc = sqlite.c.sqlite3_file_control(self.sqlite_db.handle, schema.ptr, sqlite.c.SQLITE_FCNTL_DATA_VERSION, &data_version);
        if (rc != sqlite.c.SQLITE_OK) return error.SqliteError;
        return data_version;
    }

    /// The set's members in member order: main, then the object stores, the
    /// vector stores and the graph stores, each kind in slot order. The CWAL
    /// engine indexes members by slot (`cwal_set.readMembers`), not by this
    /// order.
    fn setMembers(self: *const Database, buffer: *[max_set_members]wal_mode.Member) []const wal_mode.Member {
        var count: usize = 0;
        buffer[count] = .{ .member = .main, .schema = "main" };
        count += 1;
        for (std.meta.tags(StoreKind)) |kind| {
            for (self.stores) |entry| {
                const store = entry orelse continue;
                if (store.kind != kind) continue;
                buffer[count] = .{ .member = progressMember(kind), .slot = store.schema.slot, .schema = store.schema.sqliteName() };
                count += 1;
            }
        }
        return buffer[0..count];
    }

    /// Whether `member`, of an earlier `setMembers`, is still in the list. A
    /// retired store keeps its memory until the handle closes, so no later
    /// store has the same name pointer.
    fn listsMember(self: *const Database, member: wal_mode.Member) bool {
        if (member.slot == 0) return true;
        const store = self.stores[member.slot - 1] orelse return false;
        return store.schema.sqliteName().ptr == member.schema.ptr;
    }

    /// Whether a call on `member` failed because another handle unbound that
    /// store since the call listed its members (#818): the call's own
    /// statements bring the attached stores up to date.
    fn unboundSince(self: *Database, member: wal_mode.Member) bool {
        self.refreshStores() catch return false;
        return !self.listsMember(member);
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

    /// Bind the graph store `default` (`bindNamedStore`).
    pub fn bindGraphStore(self: *Database, path: [:0]const u8) Error!void {
        return self.bindNamedStore(.graph, default_store_name, path);
    }

    /// Move existing single-file graph storage into a new bound graph store
    /// named `default` (`splitNamedStore`).
    pub fn splitGraphStore(self: *Database, store_path: [:0]const u8) Error!SplitGraphStoreResult {
        return self.splitStore(.graph, default_store_name, store_path);
    }

    /// Return information about the graph store `default`, if bound.
    pub fn boundGraphStore(self: *Database, allocator: std.mem.Allocator) Error!?BoundGraphStoreInfo {
        const info = (try self.namedStoreInfo(allocator, .graph, default_store_name)) orelse return null;
        allocator.free(info.name);
        return .{ .path = info.path, .store_id = info.store_id, .bound_set_id = info.bound_set_id, .graph_epoch = info.epoch };
    }

    /// Remove the binding of the graph store `default` (`unbindNamedStore`).
    pub fn unbindGraphStore(self: *Database) Error!void {
        return self.unbindNamedStore(.graph, default_store_name);
    }

    /// Bind the object store `default` (`bindNamedStore`).
    pub fn bindObjectStore(self: *Database, path: [:0]const u8) Error!void {
        return self.bindNamedStore(.object, default_store_name, path);
    }

    /// Move existing single-file object storage into a new bound object store
    /// named `default`.
    ///
    /// User SQL tables remain in the main database. The destination must not
    /// already exist, and the main database must not already have an object
    /// store binding.
    pub fn splitObjectStore(self: *Database, store_path: [:0]const u8) Error!SplitObjectStoreResult {
        return self.splitStore(.object, default_store_name, store_path);
    }

    /// Return information about the object store `default`, if bound.
    pub fn boundObjectStore(self: *Database, allocator: std.mem.Allocator) Error!?BoundObjectStoreInfo {
        const info = (try self.namedStoreInfo(allocator, .object, default_store_name)) orelse return null;
        allocator.free(info.name);
        return .{ .path = info.path, .store_id = info.store_id, .bound_set_id = info.bound_set_id, .object_epoch = info.epoch };
    }

    /// Remove the binding of the object store `default`.
    ///
    /// This never deletes or mutates the object store file itself.
    pub fn unbindObjectStore(self: *Database) Error!void {
        return self.unbindNamedStore(.object, default_store_name);
    }

    /// Bind the vector store `default` (`bindNamedStore`).
    pub fn bindVectorStore(self: *Database, path: [:0]const u8) Error!void {
        return self.bindNamedStore(.vector, default_store_name, path);
    }

    /// Move existing single-file vector storage into a new bound vector store
    /// named `default`.
    ///
    /// User SQL tables remain in the main database. The destination must not
    /// already exist, and the main database must not already have a vector
    /// store binding.
    pub fn splitVectorStore(self: *Database, store_path: [:0]const u8) Error!SplitVectorStoreResult {
        return self.splitStore(.vector, default_store_name, store_path);
    }

    /// Return information about the vector store `default`, if bound.
    pub fn boundVectorStore(self: *Database, allocator: std.mem.Allocator) Error!?BoundVectorStoreInfo {
        const info = (try self.namedStoreInfo(allocator, .vector, default_store_name)) orelse return null;
        allocator.free(info.name);
        return .{ .path = info.path, .store_id = info.store_id, .bound_set_id = info.bound_set_id, .vector_epoch = info.epoch };
    }

    /// Remove the binding of the vector store `default`.
    ///
    /// This never deletes or mutates the vector store file itself.
    pub fn unbindVectorStore(self: *Database) Error!void {
        return self.unbindNamedStore(.vector, default_store_name);
    }

    /// Bind the existing store file at `path` as the store `name` of `kind`,
    /// at the lowest free slot. Up to 30 stores of any kinds can be bound.
    ///
    /// Once a store of a kind is bound, calls of that kind that name no
    /// store go to its `default` store, so main's own tables of that kind
    /// must be empty: binding the first store of a kind while main holds
    /// data of that kind fails with `BoundStoreExists` (`splitNamedStore`
    /// moves it instead). Fails with `InvalidArgument` for a name outside
    /// `[a-z][a-z0-9_]{0,31}`, `BoundStoreExists` when `(kind, name)` is
    /// bound or the file is already bound to this database, and
    /// `BoundStoreLimit` when every slot is taken. A path without a file, or
    /// with one that is no store of `kind`, fails with `NotZovaDatabase` and
    /// is left as it was. The store is attached as schema `<kind>_store` for `default` and `<kind>_store_<name>`
    /// otherwise. On a CWAL set a bound store that was not writable when this
    /// handle opened the set can fail a bind and a split with `ReadOnly`, the
    /// store named and nothing changed.
    pub fn bindNamedStore(self: *Database, kind: StoreKind, name: []const u8, path: [:0]const u8) Error!void {
        return switch (kind) {
            inline else => |k| self.bindStore(k, name, path),
        };
    }

    /// Move main's own data of `kind` into a new store file at `path`, bound
    /// as `name`. No store of `kind` may be bound yet (`BoundStoreExists`), and
    /// `path` must not exist (`DestinationExists`), nor may a non-empty `-wal`
    /// or `-journal` of a deleted store be beside it. A split of a CWAL set also
    /// takes an existing file that is an empty store of `kind` and was never
    /// bound, such as the one an interrupted split leaves, so the same split
    /// can be repeated.
    pub fn splitNamedStore(self: *Database, kind: StoreKind, name: []const u8, path: [:0]const u8) Error!SplitStoreResult {
        return switch (kind) {
            .object => .{ .object = try self.splitStore(.object, name, path) },
            .vector => .{ .vector = try self.splitStore(.vector, name, path) },
            .graph => .{ .graph = try self.splitStore(.graph, name, path) },
        };
    }

    /// Remove the binding of the store `name` of `kind`
    /// (`BoundStoreNotFound` when there is none). The store file is neither
    /// deleted nor changed. Views of the store fail afterwards with
    /// `BoundStoreNotFound`.
    pub fn unbindNamedStore(self: *Database, kind: StoreKind, name: []const u8) Error!void {
        if (!isValidStoreName(name)) return error.InvalidArgument;
        return switch (kind) {
            inline else => |k| self.unbindStore(k, name),
        };
    }

    /// The binding of the store `name` of `kind`, or null when there is none.
    /// Free it with `deinit`.
    pub fn namedStoreInfo(self: *Database, allocator: std.mem.Allocator, kind: StoreKind, name: []const u8) Error!?StoreInfo {
        if (!isValidStoreName(name)) return error.InvalidArgument;
        const read_scope = try self.beginRead(null);
        defer self.endRead(read_scope);
        var info = (try loadBoundStoreRow(allocator, &self.sqlite_db, kind, name)) orelse return null;
        errdefer info.deinit(allocator);
        try self.readStoreEpoch(&info);
        return info;
    }

    /// Every bound store, ordered by slot, read at one commit. Free the list
    /// with `deinit`.
    pub fn listStores(self: *Database, allocator: std.mem.Allocator) Error!StoreList {
        const read_scope = try self.beginRead(null);
        defer self.endRead(read_scope);
        var stores = try self.listStoresWithoutEpochs(allocator);
        errdefer stores.deinit(allocator);
        for (stores.items) |*info| try self.readStoreEpoch(info);
        return stores;
    }

    /// `listStores` for a caller that needs no epochs. It reads only main's
    /// binding rows, so a store with a malformed epoch, which `listStores`
    /// fails on, does not stop it (#466). `epoch` is the one in main's binding row, which
    /// only a set without CWAL keeps.
    pub fn listStoresWithoutEpochs(self: *Database, allocator: std.mem.Allocator) Error!StoreList {
        const read_scope = try self.beginRead(null);
        defer self.endRead(read_scope);
        var stores = try loadBoundStoreRows(allocator, &self.sqlite_db);
        errdefer stores.deinit(allocator);
        if (self.salvage) {
            var keep: [max_bound_store_slot]bool = undefined;
            for (stores.items, 0..) |*info, index| keep[index] = self.stores[info.slot - 1] != null;
            try stores.retain(allocator, keep[0..stores.items.len]);
        }
        return stores;
    }

    /// On a handle for salvage, the stores that main's file lists and its WAL
    /// does not, if a file lacks the newest commit over several files. That
    /// commit can be the unbind of these stores, and recovery would drop it:
    /// a copy without them leaves out what the set still has. A bind that no
    /// checkpoint brought into main's file is not found.
    pub fn listUnfinishedUnbinds(self: *Database, allocator: std.mem.Allocator) Error!StoreList {
        if (!self.salvage or cwal_set.mutated("salvage-hides-unbind")) return .{};
        const newest = try self.memberMarker("main") orelse return .{};
        for (1..max_bound_store_slot + 1) |slot| {
            if (newest.mask >> @intCast(slot) & 1 == 0) continue;
            const store = self.stores[slot - 1] orelse break;
            const marker = try self.memberMarker(store.schema.sqliteName()) orelse break;
            if (marker.txn < newest.txn) break;
        } else return .{};
        const path = try self.mainPathAlloc();
        defer std.heap.c_allocator.free(path);
        var file = cwal_set.openImmutable(path) catch |err| return if (mayBeTorn(err)) .{} else err;
        defer file.deinit();
        var stores = loadBoundStoreRows(allocator, &file) catch |err| return if (mayBeTorn(err)) .{} else err;
        errdefer stores.deinit(allocator);
        var listed = try loadBoundStoreRows(allocator, &self.sqlite_db);
        defer listed.deinit(allocator);
        var keep: [max_bound_store_slot]bool = @splat(true);
        for (stores.items, 0..) |*info, index| for (listed.items) |*row| {
            if (row.kind == info.kind and std.mem.eql(u8, row.name, info.name)) keep[index] = false;
        };
        try stores.retain(allocator, keep[0..stores.items.len]);
        return stores;
    }

    /// The marker of the newest commit over several files in one member.
    fn memberMarker(self: *Database, schema: []const u8) Error!?struct { txn: i64, mask: u32 } {
        var buffer: [128]u8 = undefined;
        var exists = try self.sqlite_db.prepare(std.fmt.bufPrintSentinel(&buffer, "select 1 from {s}.sqlite_schema where name = '_zova_cwal_marker'", .{schema}, 0) catch return error.Misuse);
        defer exists.deinit();
        if (try exists.step() == .done) return null;
        var stmt = try self.sqlite_db.prepare(std.fmt.bufPrintSentinel(&buffer, "select txn, mask from {s}._zova_cwal_marker where k = 0", .{schema}, 0) catch return error.Misuse);
        defer stmt.deinit();
        return if (try stmt.step() == .row) .{ .txn = stmt.columnInt64(0), .mask = @intCast(stmt.columnInt64(1)) } else null;
    }

    /// Set `info.epoch`, read from main's binding row, to the store's own
    /// counter: the public epoch in both protocols. Under CWAL main's column
    /// is not kept; under plain WAL it mirrors the store's (#310). A handle
    /// that opened main without its stores (the CLI's repair paths, always
    /// plain) keeps main's value.
    fn readStoreEpoch(self: *Database, info: *StoreInfo) Error!void {
        if (self.findBoundStore(info.kind, info.name) == null) return;
        const schema = info.schema();
        info.epoch = try readBoundEpoch(&self.sqlite_db, info.kind, &schema);
    }

    /// A view that routes the calls of `kind` to the bound store `name`.
    /// Fails with `InvalidArgument` for an invalid name and
    /// `BoundStoreNotFound` when no such store is bound. The view borrows
    /// this database and shares its connection and transactions; once the
    /// store is unbound, its calls fail with `BoundStoreNotFound`.
    pub fn storeView(self: *Database, kind: StoreKind, name: []const u8) Error!StoreView {
        if (!isValidStoreName(name)) return error.InvalidArgument;
        try self.refreshStores();
        const store = self.findBoundStore(kind, name) orelse return error.BoundStoreNotFound;
        return .{ .db = self, .kind = kind, .slot = store.schema.slot, .generation = store.generation };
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

    /// Create a native vector collection.
    pub fn createVectorCollection(
        self: *Database,
        name: []const u8,
        options: VectorCollectionOptions,
    ) Error!void {
        return (try self.defaultVectors()).createVectorCollection(name, options);
    }

    /// Return whether a valid vector collection exists.
    pub fn hasVectorCollection(self: *Database, name: []const u8) Error!bool {
        return (try self.defaultVectors()).hasVectorCollection(name);
    }

    /// Return owned metadata for one existing vector collection.
    pub fn vectorCollectionInfo(
        self: *Database,
        allocator: std.mem.Allocator,
        name: []const u8,
    ) Error!VectorCollectionInfo {
        return (try self.defaultVectors()).vectorCollectionInfo(allocator, name);
    }

    /// List all vector collections sorted by ascending name.
    pub fn listVectorCollections(
        self: *Database,
        allocator: std.mem.Allocator,
    ) Error!VectorCollectionList {
        return (try self.defaultVectors()).listVectorCollections(allocator);
    }

    /// Store or replace one vector row in a collection.
    pub fn putVector(
        self: *Database,
        collection_name: []const u8,
        vector_id: []const u8,
        values: VectorValuesConst,
    ) Error!void {
        return (try self.defaultVectors()).putVector(collection_name, vector_id, values);
    }

    /// Store or replace vector rows atomically, including in caller transactions.
    pub fn putVectors(
        self: *Database,
        collection_name: []const u8,
        inputs: []const VectorInput,
    ) Error!void {
        return (try self.defaultVectors()).putVectors(collection_name, inputs);
    }

    /// Load one vector row into owned memory.
    pub fn getVector(
        self: *Database,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        vector_id: []const u8,
    ) Error!Vector {
        return (try self.defaultVectors()).getVector(allocator, collection_name, vector_id);
    }

    /// Return whether a vector id exists in an existing collection.
    pub fn hasVector(
        self: *Database,
        collection_name: []const u8,
        vector_id: []const u8,
    ) Error!bool {
        return (try self.defaultVectors()).hasVector(collection_name, vector_id);
    }

    /// Delete one vector row from an existing collection.
    pub fn deleteVector(
        self: *Database,
        collection_name: []const u8,
        vector_id: []const u8,
    ) Error!void {
        return (try self.defaultVectors()).deleteVector(collection_name, vector_id);
    }

    /// Delete vector rows atomically, including in caller transactions.
    /// Missing and duplicate ids are ignored.
    pub fn deleteVectors(
        self: *Database,
        collection_name: []const u8,
        vector_ids: []const []const u8,
    ) Error!void {
        return (try self.defaultVectors()).deleteVectors(collection_name, vector_ids);
    }

    /// Delete a vector collection and all private vector rows in it.
    pub fn deleteVectorCollection(self: *Database, name: []const u8) Error!void {
        return (try self.defaultVectors()).deleteVectorCollection(name);
    }

    /// Search one vector collection with an exact flat scan.
    pub fn searchVectors(
        self: *Database,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        query: VectorValuesConst,
        limit: usize,
    ) Error!VectorSearchResults {
        return (try self.defaultVectors()).searchVectors(allocator, collection_name, query, limit);
    }

    /// Search a raw-i8 cosine collection against multiple queries.
    pub fn searchMultiI8Cosine(
        self: *Database,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        options: MultiI8CosineSearchOptions,
        limit: usize,
    ) Error!VectorSearchResults {
        return (try self.defaultVectors()).searchMultiI8Cosine(allocator, collection_name, options, limit);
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
        return (try self.defaultVectors()).searchVectorsWithin(allocator, collection_name, query, max_distance, limit);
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
        return (try self.defaultVectors()).searchVectorsIn(allocator, collection_name, query, candidate_ids, limit);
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
        return (try self.defaultVectors()).searchVectorsInWithin(allocator, collection_name, query, candidate_ids, max_distance, limit);
    }

    /// Search one vector collection using an existing vector as the query.
    pub fn searchVectorsById(
        self: *Database,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        source_vector_id: []const u8,
        limit: usize,
    ) Error!VectorSearchResults {
        return (try self.defaultVectors()).searchVectorsById(allocator, collection_name, source_vector_id, limit);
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
        return (try self.defaultVectors()).searchVectorsByIdIn(allocator, collection_name, source_vector_id, candidate_ids, limit);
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
        return (try self.defaultVectors()).searchVectorsByIdWithin(allocator, collection_name, source_vector_id, max_distance, limit);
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
        return (try self.defaultVectors()).searchVectorsByIdInWithin(allocator, collection_name, source_vector_id, candidate_ids, max_distance, limit);
    }

    /// Create an incremental object writer for this database connection.
    pub fn objectWriter(self: *Database, allocator: std.mem.Allocator) Error!ObjectWriter {
        return (try self.defaultObjects()).objectWriter(allocator);
    }

    /// Create an object writer using an explicitly selected storage profile.
    /// The streaming profile is accepted by this facade once the selected
    /// object store supports the fixed-1MiB representation.
    pub fn objectWriterWithOptions(self: *Database, allocator: std.mem.Allocator, options: ObjectPutOptions) Error!ObjectWriter {
        return (try self.defaultObjects()).objectWriterWithOptions(allocator, options);
    }

    /// Open a sequential reader over one stored object and pin its snapshot.
    pub fn objectReader(self: *Database, id: ObjectId) Error!ObjectReader {
        return (try self.defaultObjects()).objectReader(id);
    }

    /// Open a seekable, verified reader over one stored object. It pins no
    /// snapshot between calls and must not outlive this database.
    pub fn objectSeekableReader(self: *Database, allocator: std.mem.Allocator, id: ObjectId) Error!ObjectSeekableReader {
        return (try self.defaultObjects()).objectSeekableReader(allocator, id);
    }

    /// Store raw bytes as a content-addressed Zova object.
    ///
    /// The put is operation-atomic and joins an active caller transaction
    /// through an internal savepoint without committing it, so a SQL row
    /// referencing the returned id can be written in the same caller
    /// transaction.
    pub fn putObject(self: *Database, bytes: []const u8) Error!ObjectId {
        return (try self.defaultObjects()).putObject(bytes);
    }

    /// Store raw bytes using an explicitly selected storage profile.
    pub fn putObjectWithOptions(self: *Database, bytes: []const u8, options: ObjectPutOptions) Error!ObjectId {
        return (try self.defaultObjects()).putObjectWithOptions(bytes, options);
    }

    /// Load and verify an object by id.
    pub fn getObject(self: *Database, allocator: std.mem.Allocator, id: ObjectId) Error!Object {
        return (try self.defaultObjects()).getObject(allocator, id);
    }

    /// Read a byte range from a logical object into a caller-provided buffer.
    pub fn readObjectRange(self: *Database, id: ObjectId, offset: u64, buffer: []u8) Error!usize {
        return (try self.defaultObjects()).readObjectRange(id, offset, buffer);
    }

    /// Return the public manifest for one object.
    pub fn objectManifest(self: *Database, allocator: std.mem.Allocator, id: ObjectId) Error!ObjectManifest {
        return (try self.defaultObjects()).objectManifest(allocator, id);
    }

    /// Return whether a stored chunk hash exists.
    pub fn hasObjectChunk(self: *Database, hash: ObjectChunkId) Error!bool {
        return (try self.defaultObjects()).hasObjectChunk(hash);
    }

    /// Store one verified loose object chunk.
    pub fn putObjectChunk(self: *Database, expected_hash: ObjectChunkId, bytes: []const u8) Error!void {
        return (try self.defaultObjects()).putObjectChunk(expected_hash, bytes);
    }

    /// Store one verified loose chunk using an explicitly selected profile.
    pub fn putObjectChunkWithOptions(
        self: *Database,
        expected_hash: ObjectChunkId,
        bytes: []const u8,
        options: ObjectPutOptions,
    ) Error!void {
        return (try self.defaultObjects()).putObjectChunkWithOptions(expected_hash, bytes, options);
    }

    /// Assemble a complete object from already-verified chunks.
    pub fn assembleObjectFromChunks(
        self: *Database,
        id: ObjectId,
        size_bytes: u64,
        chunks: []const ObjectChunk,
    ) Error!void {
        return (try self.defaultObjects()).assembleObjectFromChunks(id, size_bytes, chunks);
    }

    /// Assemble an object using an explicitly selected storage profile.
    pub fn assembleObjectFromChunksWithOptions(
        self: *Database,
        id: ObjectId,
        size_bytes: u64,
        chunks: []const ObjectChunk,
        options: ObjectPutOptions,
    ) Error!void {
        return (try self.defaultObjects()).assembleObjectFromChunksWithOptions(id, size_bytes, chunks, options);
    }

    /// Delete one unreferenced loose chunk if possible.
    pub fn deleteObjectChunk(self: *Database, hash: ObjectChunkId) Error!bool {
        return (try self.defaultObjects()).deleteObjectChunk(hash);
    }

    /// Load and verify one chunk by hash.
    pub fn getObjectChunk(
        self: *Database,
        allocator: std.mem.Allocator,
        hash: ObjectChunkId,
    ) Error!ObjectChunkData {
        return (try self.defaultObjects()).getObjectChunk(allocator, hash);
    }

    /// Return whether an object id exists without loading object bytes.
    pub fn hasObject(self: *Database, id: ObjectId) Error!bool {
        return (try self.defaultObjects()).hasObject(id);
    }

    /// Return the original full object byte length.
    pub fn objectSize(self: *Database, id: ObjectId) Error!u64 {
        return (try self.defaultObjects()).objectSize(id);
    }

    /// Return the number of FastCDC chunks in the object manifest.
    pub fn objectChunkCount(self: *Database, id: ObjectId) Error!u64 {
        return (try self.defaultObjects()).objectChunkCount(id);
    }

    /// Delete one Zova object and garbage-collect its unreferenced chunks.
    pub fn deleteObject(self: *Database, id: ObjectId) Error!void {
        return (try self.defaultObjects()).deleteObject(id);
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
        const read_scope = keys.len > 1 and try self.beginRead(.readOf(0));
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

    /// Start an internal read transaction for a public read that issues more
    /// than one statement, so every statement sees the same committed state
    /// even while other handles commit (#259). Inside a caller transaction, or
    /// while an open statement already holds this connection's snapshot, the
    /// read joins that view and this returns false. A read of one member
    /// passes its footprint (#313, database/footprint.zig); a read that
    /// spans members passes null and is not declared.
    fn beginRead(self: *Database, footprint: ?Footprint) Error!bool {
        if (hasActiveTransaction(&self.sqlite_db)) return false;
        if (footprint) |f| try self.sqlite_db.beginDeclared(f) else try self.sqlite_db.begin();
        return true;
    }

    /// End a read started by `beginRead`. The transaction only read, so a
    /// failed commit loses nothing and falls back to a rollback.
    fn endRead(self: *Database, owns_transaction: bool) void {
        if (!owns_transaction) return;
        self.sqlite_db.commit() catch self.sqlite_db.rollback() catch {};
    }

    /// Begin one Zova-owned mutation: a savepoint inside a caller
    /// transaction, else a transaction declared with `footprint` (#313).
    fn beginBatchMutation(self: *Database, footprint: Footprint) Error!BatchMutationScope {
        if (hasActiveTransaction(&self.sqlite_db)) {
            return .{ .savepoint = try self.sqlite_db.startSavepoint(batch_mutation_savepoint) };
        }
        try self.sqlite_db.beginDeclared(footprint);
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
            .savepoint => |owner| self.sqlite_db.undoSavepoint(batch_mutation_savepoint, owner),
        }
    }

    /// Refuse a call that cannot run while the handle has a transaction or
    /// a running query open. The transaction stays as it is.
    fn refuseActiveTransaction(self: *Database) Error!void {
        if (hasActiveTransaction(&self.sqlite_db)) return transactionActive(&self.sqlite_db);
    }

    /// Refuse a call that runs transactions of its own inside the caller's.
    /// A query running in autocommit mode does not stop it, although a CWAL
    /// set holds a read transaction open for one.
    fn refuseCallerTransaction(self: *Database) Error!void {
        if (inCallerTransaction(&self.sqlite_db)) return transactionActive(&self.sqlite_db);
    }

    /// Refuse a call that begins a transaction while a write outside one
    /// still runs on this handle: SQLite reports autocommit meanwhile, but
    /// the call's transaction would take the write in (`writeRunning`).
    fn refuseRunningWrite(self: *Database) Error!void {
        if (inCallerTransaction(&self.sqlite_db)) return;
        if (sqlite.c.sqlite3_txn_state(self.sqlite_db.handle, null) == sqlite.c.SQLITE_TXN_WRITE) return filesystem.writeRunning();
    }

    /// Refuse a copy that would take the rows of a transaction this handle
    /// prepared (#868), or those of a commit that was undone (#877). A
    /// transaction that is lost already fails with its
    /// `Conflict` first.
    fn refuseUndecidedCopy(self: *Database) Error!void {
        if (self.sqlite_db.conflicted()) return;
        if (self.cwal_conn) |conn| try cwal_set.refuseCopyBesideOldQuery(conn);
    }

    /// Refuse a copy inside a transaction that wrote a file of the set.
    /// SQLite's page copy refuses a file with uncommitted changes, but a
    /// store copied with SQL would bring them along (#665).
    // badbox-ignore zig/stale-store-list: every caller has updated the list
    fn refuseUncommittedSetWrite(self: *Database) Error!void {
        var buffer: [max_set_members]wal_mode.Member = undefined;
        for (self.setMembers(&buffer)) |member| {
            if (sqlite.c.sqlite3_txn_state(self.sqlite_db.handle, member.schema.ptr) != sqlite.c.SQLITE_TXN_WRITE) continue;
            filesystem.setDetail(error.Busy, "the open transaction has uncommitted changes; commit or roll back, then copy", .{});
            return error.Busy;
        }
    }

    /// Clear from a copied main what belongs to its source alone: the flag,
    /// the markers, the outcomes of prepared transactions, and the keys of
    /// a replication history and of unfinished binds.
    fn clearCommitProtocol(copy: *sqlite.Database) Error!void {
        try copy.exec("pragma main.application_id = 0");
        try commit_protocol.removeLeftovers(copy, &.{"main"});
        // A copy starts no replication history of its own (#359), and has
        // no node state: the node-local keys stay with the source (#402).
        try copy.exec("delete from main._zova_meta where key in ('history_id', '" ++ cwal_set.pending_bind_key ++ "', '" ++ cwal_set.pending_unbind_key ++ "')");
    }

    fn inlineBoundStoresIntoDestination(self: *Database, destination_path: [:0]const u8, progress: ?ProgressCallback) Error!void {
        if (!self.hasBoundStores()) return;

        var destination = try sqlite.Database.open(destination_path);
        defer destination.deinit();
        try cwal_set.stopTriggers(&destination);
        try self.inlineBoundStoresIntoDatabase(&destination, progress);
    }

    /// Copy the contents of every attached bound store into the destination's
    /// main storage and remove the copied binding metadata.
    ///
    /// This is the in-memory counterpart of `inlineBoundStoresIntoDestination`:
    /// it makes the destination self-contained regardless of the source's
    /// bound object, vector, or graph store configuration.
    ///
    /// Main has one set of tables per kind and no store names, so only a set
    /// whose stores are all named `default` is copied this way; any other
    /// fails with `Misuse`. Only Zova's storage of each store is copied, so
    /// a store holding anything else fails with `Misuse` too
    /// (`refuseForeignStoreObjects`).
    ///
    /// Each store is copied with SQL, so `copy` progress for its member
    /// reports only the start and end, in the store's pages. The statements
    /// share one transaction, so another handle's commit cannot leave the
    /// copy of one store with rows of two commits (#655).
    ///
    /// Triggers are off in `destination`, so none of the application's fires
    /// (#813). Of Zova's own, only those of the vector history are on the
    /// tables written here, and `copyVectorStorage` copies that history.
    // badbox-ignore zig/autocommit-is-not-idle, zig/stale-store-list: a running write was refused first (refuseRunningWrite), and an in-memory restore copies from a handle of its own that runs nothing else; every caller has updated the store list
    fn inlineBoundStoresIntoDatabase(self: *Database, destination: *sqlite.Database, progress: ?ProgressCallback) Error!void {
        if (!self.hasBoundStores()) return;
        if (!self.copiesInline()) return error.Misuse;
        const owns_read = sqlite.c.sqlite3_get_autocommit(self.sqlite_db.handle) != 0;
        if (owns_read) try self.sqlite_db.begin();
        defer self.endRead(owns_read);
        try self.refuseForeignStoreObjects();
        try @import("vector_maintenance.zig").register(destination);

        var buffer: [max_set_members]wal_mode.Member = undefined;
        for (self.setMembers(&buffer)[1..]) |member| {
            const store = self.stores[member.slot - 1].?;
            const pages = try schemaPageCount(&self.sqlite_db, member.schema);
            try ProgressCallback.emit(progress, .{ .phase = .copy, .member = member.member, .slot = member.slot, .done = 0, .total = pages });
            switch (store.kind) {
                .object => {
                    try clearMainObjectStorage(destination);
                    try copyObjectStorage(&self.sqlite_db, store.schema, destination, .main);
                },
                .vector => {
                    try clearMainVectorStorage(destination);
                    try copyVectorStorage(&self.sqlite_db, store.schema, destination, .main);
                },
                .graph => {
                    try clearMainGraphStorage(destination);
                    try copyGraphStorage(&self.sqlite_db, store.schema, destination, .main);
                },
            }
            try deleteBoundStoreRows(destination, store.kind);
            try ProgressCallback.emit(progress, .{ .phase = .copy, .member = member.member, .slot = member.slot, .done = pages, .total = pages });
        }
    }

    /// Fail with `Misuse` when a bound store holds a table, view, index or
    /// trigger Zova does not own: one whose name has neither the `_zova_`
    /// prefix of Zova's storage nor SQLite's `sqlite_`. A copy that holds the
    /// stores inline copies only Zova's storage, so it would drop it (#574).
    /// The detail names the store and the first such object, tables first.
    fn refuseForeignStoreObjects(self: *Database) Error!void {
        var buffer: [max_set_members]wal_mode.Member = undefined;
        for (self.setMembers(&buffer)[1..]) |member| {
            const store = self.stores[member.slot - 1].?;
            var sql_buffer: [256]u8 = undefined;
            const sql = std.fmt.bufPrintSentinel(&sql_buffer,
                \\select type, name from "{s}".sqlite_schema
                \\where name not like '\_zova\_%' escape '\' and name not like 'sqlite\_%' escape '\'
                \\order by type <> 'table', name limit 1
            , .{member.schema}, 0) catch return error.InvalidArgument;
            var stmt = try self.sqlite_db.prepare(sql);
            defer stmt.deinit();
            if (try stmt.step() == .row) {
                filesystem.setDetail(error.Misuse, "the {s} store {s} holds the {s} {s}, which a single-file copy would drop; copy the set with its store files", .{ @tagName(store.kind), store.name(), stmt.columnText(0), stmt.columnText(1) });
                return error.Misuse;
            }
        }
    }

    /// Whether a copy of this set holds its stores inline in main: every
    /// bound store is named `default`, so each kind has at most one, and
    /// main's tables of that kind can take its rows.
    fn copiesInline(self: *const Database) bool {
        for (self.stores) |entry| {
            const store = entry orelse continue;
            if (!std.mem.eql(u8, store.name(), default_store_name)) return false;
        }
        return true;
    }

    /// Finish the copy in `files`: bind the copied main to the copied store
    /// files, clear what a CWAL set's copy took over from its source, put
    /// every member in WAL mode, verify the copy, make it a CWAL set of its
    /// own, and give its files their final names. Until it is verified,
    /// main lists the stores' unfinished files.
    fn finishCopy(self: *Database, files: *CopyFiles, verify: bool, progress: ?ProgressCallback) Error!void {
        try files.setStorePaths(.unfinished);
        // Whatever this handle's protocol: a set on read-only media opens
        // without a CWAL connection, and a stopped switch leaves markers in
        // a set that opens as a plain one.
        if (comptime cwal_set.available) {
            for (files.stores[0..files.count]) |*file| {
                var store_copy = try sqlite.Database.open(file.unfinished);
                defer store_copy.deinit();
                try commit_protocol.removeLeftovers(&store_copy, &.{"main"});
            }
            var dest = try sqlite.Database.open(files.main.unfinished);
            defer dest.deinit();
            try cwal_set.stopTriggers(&dest);
            try clearCommitProtocol(&dest);
        }
        // Every member of a native copy uses WAL, as its source's do
        // (#292, #293); `VACUUM INTO` writes its file in the rollback
        // journal.
        if (!@import("database/paths.zig").wasm_opfs and !wal_mode.mutated(.copy_skips_wal)) {
            var dest = try sqlite.Database.open(files.main.unfinished);
            defer dest.deinit();
            try wal_mode.enable(&dest, "main");
            for (files.stores[0..files.count]) |*file| {
                var store_copy = try sqlite.Database.open(file.unfinished);
                defer store_copy.deinit();
                try wal_mode.enable(&store_copy, "main");
            }
        }
        if (verify) {
            var copy = try openUnfinishedCopy(files.main.unfinished, self.extension_registry);
            defer copy.deinit();
            try verifyCurrentDatabase(&copy, progress);
        }
        cwal_set.hit("copy-verified");
        try files.setStorePaths(.final);
        try files.enableCwal();
        cwal_set.hit("copy-finished");
        try files.publish();
    }

    /// Why a handle without a CWAL connection cannot bind, split or unbind a
    /// store file: it reads a set on read-only media, or its database is in
    /// memory, where a store file would have no commit protocol (#687).
    fn refuseStoreFiles(self: *Database) Error {
        if (self.read_only) return error.ReadOnly;
        filesystem.setDetail(error.Misuse, "an in-memory database cannot bind, split or unbind store files; use a database file", .{});
        return error.Misuse;
    }

    /// Fail with `BoundStoreExists` when the attached store `store_id` is
    /// already bound to this database under another name.
    fn rejectBoundStoreId(self: *Database, store_id: []const u8) Error!void {
        var rows = try loadBoundStoreRows(std.heap.c_allocator, &self.sqlite_db);
        defer rows.deinit(std.heap.c_allocator);
        for (rows.items) |row| {
            if (std.mem.eql(u8, row.store_id, store_id)) return error.BoundStoreExists;
        }
    }

    /// Bind the existing store file `path` as the store `name` of `kind`.
    fn bindStore(self: *Database, comptime kind: StoreKind, name: []const u8, path: [:0]const u8) Error!void {
        if (!isValidStoreName(name)) return error.InvalidArgument;
        // A file of a replication-enabled set is refused before anything
        // is written, its owner file included (#359).
        if (self.cwal_conn == null) return self.refuseStoreFiles();
        try cwal_set.refuseProtectedBind(self.cwal_conn, path);
        _ = self.bindStoreCwal(kind, name, path, .bind) catch |err| return self.bindFailed(err);
    }

    /// Move the single-file storage of `kind` into a new bound store `name`.
    fn splitStore(self: *Database, comptime kind: StoreKind, name: []const u8, store_path: [:0]const u8) Error!StoreStorage(kind).SplitResult {
        if (!isValidStoreName(name)) return error.InvalidArgument;
        if (self.cwal_conn == null) return self.refuseStoreFiles();
        return self.bindStoreCwal(kind, name, store_path, .split) catch |err| self.bindFailed(err);
    }

    /// The error of a bind or split. SQLite attaches no UTF-8 file, as every
    /// store is, to a UTF-16 database, and does not say so here (#912).
    fn bindFailed(self: *Database, err: Error) Error {
        if (err != error.SqliteError or sqlite.c.sqlite3_errcode(self.sqlite_db.handle) != sqlite.c.SQLITE_OK) return err;
        var stmt = self.sqlite_db.prepare("pragma encoding") catch return err;
        defer stmt.deinit();
        if ((stmt.step() catch return err) != .row or std.mem.eql(u8, stmt.columnText(0), "UTF-8")) return err;
        filesystem.setDetail(err, "the database keeps its text in {s}, and a store file can only be bound to a database that keeps it in UTF-8; nothing was changed", .{stmt.columnText(0)});
        return err;
    }

    /// Remove the binding of the store `name` of `kind`. Never deletes or
    /// mutates the store file.
    fn unbindStore(self: *Database, comptime kind: StoreKind, name: []const u8) Error!void {
        if (self.cwal_conn == null) return self.refuseStoreFiles();
        return self.unbindStoreCwal(kind, name);
    }

    const CwalBind = enum { bind, split };

    /// Fail with `DestinationExists` unless `store` is a store of `kind` as
    /// `create` leaves it: no row, never bound, and nothing Zova does not
    /// own. A CWAL split that stopped before its commit leaves such a file.
    fn expectUnusedStore(kind: StoreKind, store: *sqlite.Database) Error!void {
        const unused = isUnusedStore(kind, store) catch |err| switch (err) {
            error.Busy, error.Locked, error.Interrupt, error.OutOfMemory => return err,
            else => false,
        };
        if (!unused) return error.DestinationExists;
    }

    fn isUnusedStore(kind: StoreKind, store: *sqlite.Database) Error!bool {
        std.heap.c_allocator.free(try kind.validateStandaloneAlloc(std.heap.c_allocator, store));
        if (try metadataValueAlloc(std.heap.c_allocator, store, "bound_set_id")) |value| {
            std.heap.c_allocator.free(value);
            return false;
        }
        switch (kind) {
            inline else => |k| {
                const counts = try StoreStorage(k).counts(store, .main);
                if (!std.meta.eql(counts, std.mem.zeroes(@TypeOf(counts)))) return false;
            },
        }
        var foreign = try store.prepare("select 1 from sqlite_schema where name not like '\\_zova\\_%' escape '\\' and name not like 'sqlite\\_%' escape '\\' limit 1");
        defer foreign.deinit();
        return try foreign.step() == .done;
    }

    fn splitDestinationInUse(path: [:0]const u8) Error {
        filesystem.setDetail(error.DestinationExists, "{s} already exists and is not an empty store that was never bound, so the split moved nothing and main still has every row", .{path});
        return error.DestinationExists;
    }

    /// A CWAL bind's check, on the plain connection `cwal_set.prepareStore`
    /// opens to the file before changing it, that the file is a store of
    /// `kind` the set does not bind yet: the checks step 8 repeats in the
    /// activation, made before the file's journal mode or contents change.
    const StoreIdentityCheck = struct {
        db: *Database,
        kind: StoreKind,
        /// A split into a file that already existed: it must be unused.
        unused: bool,

        pub fn check(self: StoreIdentityCheck, store: *sqlite.Database) Error!void {
            if (self.unused) try expectUnusedStore(self.kind, store);
            const store_id = try self.kind.validateStandaloneAlloc(std.heap.c_allocator, store);
            defer std.heap.c_allocator.free(store_id);
            const read_scope = try self.db.beginRead(Footprint.readOf(0));
            defer self.db.endRead(read_scope);
            try self.db.rejectBoundStoreId(store_id);
        }
    };

    /// Step 5 of `bindStoreCwal`. A file this call did not create is checked
    /// before anything is created beside it (#754).
    fn takeStore(conn: anytype, slot: u8, path: [:0]const u8, identity: StoreIdentityCheck, created: bool) Error!void {
        if (!created) try cwal_set.refuseOtherFile(path, identity);
        try cwal_set.prepareStore(conn, slot, path, identity);
    }

    /// Bind (`.bind`) or split out (`.split`) a store of a CWAL set while
    /// other handles keep the set open and writing (#295,
    /// notes/cwal-live-membership.md sections 4.3, 4.4 and 4.6). The named
    /// points are for crash and pause tests (`cwal_set.hit`).
    fn bindStoreCwal(self: *Database, comptime kind: StoreKind, name: []const u8, path: [:0]const u8, comptime mode: CwalBind) Error!StoreStorage(kind).SplitResult {
        const conn = self.cwal_conn.?;
        const storage = StoreStorage(kind);
        // Step 1.
        if (!isZovaPath(path)) return error.NotZovaPath;
        try (if (mode == .split) filesystem.requireNewCwal(path, .store) else filesystem.requireCwal(path, .store));
        try self.sqlite_db.refuseInFunction();
        try self.refuseActiveTransaction();
        if (!cwal_set.isWriter(conn)) return error.ReadOnly;
        if (hasBusyStatement(&self.sqlite_db)) return error.Misuse;
        try ensureMainDatabaseRole(&self.sqlite_db);
        try ensureBoundStoreTable(&self.sqlite_db);
        // Steps 2 and 3.
        try cwal_set.lockGate(conn);
        defer cwal_set.unlockGate(conn);
        cwal_set.hit("bind-gate");
        // A replication-enabled set (#575): no bind while a bootstrap
        // export copies, so the export's members stay its cut's.
        const replicated = cwal_set.replicationEnabled(conn);
        if (replicated) try cwal_set.refuseBindDuringExport(conn);
        try cwal_set.reconcile(conn);
        try cwal_set.refuseUnfinishedUnbind(conn, path);
        try self.syncStores();
        // Step 4 reads main's database file before the read scope: a torn
        // file needs a checkpoint of main, which no open read may hold back.
        const file_slots = try cwal_set.fileSlots(conn);
        // Step 1's checks, and step 4, now that no membership change runs.
        const slot = blk: {
            const read_scope = try self.beginRead(Footprint.readOf(0));
            defer self.endRead(read_scope);
            try self.checkCwalBind(kind, name, mode);
            break :blk try cwal_set.freeSlot(conn, &self.sqlite_db, file_slots);
        };
        // A slot whose store was unbound since the last durable cut keeps
        // its stream until a cut ends it (#594).
        if (replicated) try cwal_set.refuseBindIntoDepartedSlot(conn, slot);
        try cwal_set.refuseBindBesideReadOnly(conn);
        const schema = kind.schema(name, slot);

        // Step 5.
        if (replicated) try cwal_set.refuseLeftStoreWal(path);
        // The set writes every member, so a store must be on a local writable
        // filesystem (#296). The checks before this one come first, so that
        // the store of an unfinished unbind is named as that while its drive
        // is away (#730).
        try filesystem.requireWritableLocal(path);
        var created = false;
        if (mode == .split) {
            if (storage.create(path)) |_| {
                created = true;
                cwal_set.createdOutside(path);
            } else |err| {
                if (err != error.DestinationExists) return err;
                // What a deleted store left refused the name, and the message
                // says so; no file has it.
                if (isUnusedName(path)) return err;
                if (try cwal_set.isProtected(path)) return splitDestinationInUse(path);
            }
        }
        var key_written = false;
        var grown = false;
        var undo = true;
        errdefer if (undo) {
            cwal_set.undoBind(conn, slot, path, replicated, key_written, grown);
            if (created and !key_written) deleteDestinationFile(path);
            self.syncStores() catch {};
        };
        const stored_path = try std.heap.c_allocator.dupeSentinel(u8, path, 0);
        defer std.heap.c_allocator.free(stored_path);
        const existing = mode == .split and !created;
        takeStore(conn, slot, stored_path, StoreIdentityCheck{ .db = self, .kind = kind, .unused = existing }, created) catch |err| {
            // Of an existing file, only an unused store is taken.
            if (existing) switch (err) {
                error.DestinationExists, error.MemberOwned, error.BoundStoreExists, error.NotZovaDatabase => return splitDestinationInUse(path),
                else => {},
            };
            return err;
        };
        cwal_set.hit("bind-prepared");

        // Step 6.
        key_written = true;
        try cwal_set.writePendingKey(&self.sqlite_db, .{ .slot = slot, .role = kind.role(), .name = name, .path = stored_path });
        cwal_set.hit("bind-pending");
        // P3 (#575): every member of a replication-enabled set is
        // protected. The file is protected after the key lists it (an undo
        // or the reconcile of an abandoned key unprotects it again) and
        // before the set attaches it, so no handle attaches it plain.
        if (replicated) {
            try cwal_set.protectCandidate(stored_path);
            cwal_set.hit("bind-protected");
        }

        // Step 7.
        grown = true;
        try cwal_set.grow(conn, slot);
        cwal_set.hit("bind-attached");

        // Step 8: the activation, one commit over {main, S}. It reads every
        // member: the checks compare the new store's identity with the
        // stores already bound.
        const both = Footprint.main.write | Footprint.member(slot).write;
        try self.sqlite_db.beginDeclared(.{ .read = cwal_set.presentMembers(conn) | both, .write = both });
        var ended = false;
        errdefer if (!ended) self.sqlite_db.rollback() catch {};
        try self.checkCwalBind(kind, name, mode);
        const copied = if (mode == .split) try storage.counts(&self.sqlite_db, .main) else std.mem.zeroes(@FieldType(storage.SplitResult, "copied"));
        const store_id_alloc = try kind.validateAttachedAlloc(std.heap.c_allocator, &self.sqlite_db, schema.sqliteName());
        defer std.heap.c_allocator.free(store_id_alloc);
        const store_id = try copyStoreId(store_id_alloc);
        try self.rejectBoundStoreId(store_id_alloc);
        var bound_set_id: [64]u8 = undefined;
        randomHex64(&bound_set_id);
        inline for (.{ "bound_set_id", comptime kind.epochKey() }, .{ @as([]const u8, &bound_set_id), "0" }) |key, value| {
            setAttachedMetadataValue(&self.sqlite_db, schema.sqliteName(), key, value) catch |err| {
                // SQLite's message does not say which file is damaged (#466).
                if (err == error.Corrupt) filesystem.setDetail(err, "the {s} of the store {s} cannot be written: {s}; nothing was bound", .{ key, path, self.sqlite_db.errorMessage() });
                return err;
            };
        }
        try insertBoundStoreRowAt(&self.sqlite_db, kind, name, slot, stored_path, store_id_alloc, &bound_set_id);
        try self.sqlite_db.exec("delete from main._zova_meta where key = '" ++ cwal_set.pending_bind_key ++ "'");
        if (mode == .split) {
            if (kind == .graph) self.main_graph_edge_types.clear();
            try storage.copyMainToStore(&self.sqlite_db, schema);
            try storage.clearMain(&self.sqlite_db);
            try storage.expectMainCleared(&self.sqlite_db);
            if (!std.meta.eql(copied, try storage.counts(&self.sqlite_db, schema))) return error.BoundStoreInvalid;
        }
        cwal_set.setMemberOp(conn, true, slot, "bind-window");
        // A commit that fails can have reached some of the files. Main's
        // list says whether the store is bound, once that commit is finished
        // or rolled back there; only then is the bind undone (4.6).
        undo = false;
        cwal_set.commitBind(&self.sqlite_db) catch |err| {
            self.sqlite_db.rollback() catch {};
            ended = true;
            switch (cwal_set.settleFailedBind(conn, slot)) {
                .bound => {},
                .unbound => {
                    undo = true;
                    return err;
                },
                .unknown => return err,
            }
        };
        ended = true;
        cwal_set.hit("bind-committed");

        // Step 9.
        cwal_set.checkpointBound(conn, slot);
        _ = cwal_set.checkpointMainFull(conn);
        cwal_set.hit("bind-checkpointed");
        // The store is bound: a failure to read the new list is not the
        // bind's (#677). The handle reads it before its next use of a store.
        self.refreshStores() catch {};
        return .{
            .store_path = path,
            .store_id = store_id,
            .bound_set_id = bound_set_id,
            .copied = copied,
            .cleared = copied,
            .verified = mode == .split,
        };
    }

    /// A CWAL bind's preconditions, read in the transaction the caller
    /// opened on main: `(kind, name)` is free; a bind into an empty kind
    /// needs main's own tables of that kind empty, and a split needs no
    /// store of that kind yet.
    fn checkCwalBind(self: *Database, kind: StoreKind, name: []const u8, mode: CwalBind) Error!void {
        if (try hasBoundStoreRow(&self.sqlite_db, kind, name)) return error.BoundStoreExists;
        const has_kind = try hasBoundStoreOfKind(&self.sqlite_db, kind);
        switch (mode) {
            .bind => if (!has_kind) {
                const has_rows = switch (kind) {
                    inline else => |k| try StoreStorage(k).mainHasRows(&self.sqlite_db),
                };
                if (has_rows) return error.BoundStoreExists;
            },
            .split => if (has_kind) return error.BoundStoreExists,
        }
    }

    /// Unbind a store of a CWAL set while other handles keep the set open
    /// and writing (#295, notes/cwal-live-membership.md section 4.5).
    ///
    /// On a replication-enabled set (#594) the removal commit also lists
    /// the store's file (`cwal_set.pending_unbind_key`); after the detach
    /// the file gets the plain layout and the key goes
    /// (`cwal_set.finishPendingUnbind`, which the next reconcile runs if
    /// the unbind stops first). The first cut that does not see the store
    /// ends its stream. `Busy` while a bootstrap export copies.
    fn unbindStoreCwal(self: *Database, comptime kind: StoreKind, name: []const u8) Error!void {
        const conn = self.cwal_conn.?;
        // Step 1.
        try self.sqlite_db.refuseInFunction();
        try self.refuseActiveTransaction();
        if (!cwal_set.isWriter(conn)) return error.ReadOnly;
        if (hasBusyStatement(&self.sqlite_db)) return error.Misuse;
        // Step 2.
        try cwal_set.lockGate(conn);
        defer cwal_set.unlockGate(conn);
        cwal_set.hit("unbind-gate");
        const replicated = cwal_set.replicationEnabled(conn);
        if (replicated) try cwal_set.refuseUnbindDuringExport(conn);
        try cwal_set.reconcile(conn);
        try self.syncStores();
        // Step 3: the removal commit. It reserves every member, reads which
        // stores' markers name S, and writes its own marker into main and
        // each of those (fix B), so no marker that names S stays newest.
        const present = cwal_set.presentMembers(conn);
        try self.sqlite_db.beginDeclared(.{ .read = present, .write = present });
        var committed = false;
        errdefer if (!committed) self.sqlite_db.rollback() catch {};
        var row = (try loadBoundStoreRow(std.heap.c_allocator, &self.sqlite_db, kind, name)) orelse return error.BoundStoreNotFound;
        defer row.deinit(std.heap.c_allocator);
        const slot = row.slot;
        cwal_set.setMarkerExtra(conn, try cwal_set.markersNaming(conn, &self.sqlite_db, slot));
        try cwal_set.keepOutcomes(conn, slot);
        try deleteBoundStoreRow(&self.sqlite_db, kind, name);
        if (replicated) try cwal_set.writePendingUnbind(conn, &self.sqlite_db, slot);
        cwal_set.setMemberOp(conn, false, slot, "unbind-window");
        errdefer if (!committed) cwal_set.storeStays(conn, slot);
        try cwal_set.storeLeaving(conn, slot);
        try self.sqlite_db.commit();
        committed = true;
        cwal_set.hit("unbind-committed");
        // Steps 4 and 5; step 6 is the deferred gate release.
        self.idle_statements.deinit();
        cwal_set.finishUnbind(conn, slot);
        cwal_set.hit("unbind-checkpointed");
        // Best effort: the next reconcile finishes what this cannot.
        if (replicated) cwal_set.finishPendingUnbind(conn) catch filesystem.clearDetail();
        self.syncStores() catch {};
    }

    /// Under CWAL, bring `stores` in line with the members the cwal
    /// connection routes to (#295): another handle may have bound or
    /// unbound a store since. It reads no SQL, so it runs inside a
    /// transaction declared on one store too. A store attached again since
    /// (its attach serial changed) gets a new `BoundStore`, so views of the
    /// old one fail with `BoundStoreNotFound`.
    fn syncStores(self: *Database) Error!void {
        const conn = self.cwal_conn orelse return;
        const generation = cwal_set.generation(conn);
        if (self.stores_synced and generation == self.stores_generation) return;
        const active = cwal_set.activeMembers(conn);
        var changed = false;
        for (1..max_bound_store_slot + 1) |index| {
            const slot: u8 = @intCast(index);
            const routed = active & (@as(u32, 1) << @intCast(slot)) != 0;
            const serial = cwal_set.attachSerial(conn, slot);
            if (self.stores[slot - 1]) |store| {
                if (routed and self.store_serials[slot - 1] == serial and std.mem.eql(u8, store.schema.sqliteName(), cwal_set.memberSchema(conn, slot))) continue;
                self.retireBoundStore(slot);
                changed = true;
            }
            if (!routed) continue;
            const member = parseStoreSchema(cwal_set.memberSchema(conn, slot)) orelse return error.BoundStoreInvalid;
            try self.addBoundStore(member.kind, member.name, slot);
            self.store_serials[slot - 1] = serial;
            changed = true;
        }
        if (changed) {
            // Cached statements name schemas by slot.
            self.idle_statements.deinit();
            self.main_graph_edge_types.clear();
        }
        self.stores_generation = generation;
        self.stores_synced = true;
    }

    /// Outside a transaction, bring the cwal member set and then `stores`
    /// up to the set's; inside one, only `stores`.
    fn refreshStores(self: *Database) Error!void {
        const conn = self.cwal_conn orelse return;
        if (!hasActiveTransaction(&self.sqlite_db)) try cwal_set.refresh(conn);
        try self.syncStores();
    }

    fn retireBoundStore(self: *Database, slot: u8) void {
        const store = self.stores[slot - 1] orelse return;
        self.stores[slot - 1] = null;
        self.retired_stores.append(std.heap.c_allocator, store) catch {
            store.edge_types.deinit();
            std.heap.c_allocator.destroy(store);
        };
    }

    fn addBoundStore(self: *Database, kind: StoreKind, name: []const u8, slot: u8) Error!void {
        std.debug.assert(slot >= 1 and slot <= max_bound_store_slot and self.stores[slot - 1] == null);
        const store = try std.heap.c_allocator.create(BoundStore);
        store.* = .{
            .kind = kind,
            .name_len = @intCast(name.len),
            .schema = kind.schema(name, slot),
            .generation = self.next_store_generation,
        };
        @memcpy(store.name_buf[0..name.len], name);
        self.next_store_generation += 1;
        self.stores[slot - 1] = store;
    }

    fn removeBoundStore(self: *Database, slot: u8) void {
        const store = self.stores[slot - 1] orelse return;
        store.edge_types.deinit();
        std.heap.c_allocator.destroy(store);
        self.stores[slot - 1] = null;
    }

    fn removeBoundStores(self: *Database) void {
        for (1..max_bound_store_slot + 1) |slot| self.removeBoundStore(@intCast(slot));
    }

    fn findBoundStore(self: *Database, kind: StoreKind, name: []const u8) ?*BoundStore {
        for (self.stores) |entry| {
            const store = entry orelse continue;
            if (store.kind == kind and std.mem.eql(u8, store.name(), name)) return store;
        }
        return null;
    }

    fn boundStoreCount(self: *const Database, kind: StoreKind) usize {
        var count: usize = 0;
        for (self.stores) |entry| {
            if (entry) |store| {
                if (store.kind == kind) count += 1;
            }
        }
        return count;
    }

    fn hasBoundStores(self: *const Database) bool {
        for (self.stores) |entry| if (entry != null) return true;
        return false;
    }

    /// The attached store of `kind` a view at `slot` was made for; null for
    /// a view of main's own tables. `BoundStoreNotFound` once that store is
    /// unbound, or for a view of main once a store of `kind` is bound.
    fn resolveStore(self: *Database, kind: StoreKind, slot: u8, generation: u64) Error!?*BoundStore {
        try self.refreshStores();
        if (slot == 0) {
            if (self.boundStoreCount(kind) != 0) return error.BoundStoreNotFound;
            return null;
        }
        const store = self.stores[slot - 1] orelse return error.BoundStoreNotFound;
        if (store.kind != kind or store.generation != generation) return error.BoundStoreNotFound;
        return store;
    }

    /// Where a call of `kind` that names no store goes: main's own tables
    /// while no store of `kind` is bound, else the `default` store of `kind`
    /// (`BoundStoreNotFound` when there is none).
    fn defaultView(self: *Database, comptime View: type, kind: StoreKind) Error!View {
        try self.refreshStores();
        if (self.call_route) |route| {
            if (route.kind != kind) return error.Misuse;
            return .{ .db = self, .slot = route.slot, .generation = route.generation };
        }
        if (self.findBoundStore(kind, default_store_name)) |store| {
            return .{ .db = self, .slot = store.schema.slot, .generation = store.generation };
        }
        if (self.boundStoreCount(kind) != 0) return error.BoundStoreNotFound;
        return .{ .db = self, .slot = 0, .generation = 0 };
    }

    /// The set's object store while it has exactly one.
    fn onlyObjectStore(self: *Database) ?ObjectStoreView {
        if (self.boundStoreCount(.object) != 1) return null;
        for (self.stores) |entry| {
            const bound = entry orelse continue;
            if (bound.kind == .object) return .{ .db = self, .slot = bound.schema.slot, .generation = bound.generation };
        }
        return null;
    }

    fn defaultObjects(self: *Database) Error!ObjectStoreView {
        return self.defaultView(ObjectStoreView, .object);
    }

    fn defaultVectors(self: *Database) Error!VectorStoreView {
        return self.defaultView(VectorStoreView, .vector);
    }

    fn defaultGraphs(self: *Database) Error!GraphStoreView {
        return self.defaultView(GraphStoreView, .graph);
    }

    /// A view of every place that holds data of `View`'s kind: each bound
    /// store of that kind in slot order, or main's own tables while none is
    /// bound. `View` is `ObjectStoreView`, `VectorStoreView` or
    /// `GraphStoreView`; the views are written to `buffer`.
    pub fn kindViews(self: *Database, comptime View: type, buffer: *[max_bound_store_slot]View) []View {
        const kind: StoreKind = switch (View) {
            ObjectStoreView => .object,
            VectorStoreView => .vector,
            GraphStoreView => .graph,
            else => @compileError("kindViews takes a store view type"),
        };
        // A failed refresh keeps the stores this handle knows; calls on a
        // removed one then fail with `BoundStoreNotFound` at their begin.
        self.refreshStores() catch {};
        var count: usize = 0;
        for (self.stores) |entry| {
            const store = entry orelse continue;
            if (store.kind != kind) continue;
            buffer[count] = .{ .db = self, .slot = store.schema.slot, .generation = store.generation };
            count += 1;
        }
        if (count == 0) {
            buffer[0] = .{ .db = self, .slot = 0, .generation = 0 };
            count = 1;
        }
        return buffer[0..count];
    }
};

/// Most members of a set: main and one per bound-store slot.
const max_set_members = 1 + max_bound_store_slot;

/// How often `vacuum` checks the tracked tables again because another handle
/// committed before it held main's lock.
const max_vacuum_checks = 100;

/// One attached bound store of a `Database`. Heap-allocated: `Database`
/// moves by value, and graph facades keep a pointer to `edge_types`.
const BoundStore = struct {
    kind: StoreKind,
    name_len: u8,
    name_buf: [max_store_name_len]u8 = undefined,
    schema: object_impl.StorageSchema,
    /// Unique per process, so a view never reaches a later store at the
    /// same slot.
    generation: u64,
    edge_types: graph_impl.GraphEdgeTypeCache = .{},

    fn name(self: *const BoundStore) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

/// The kind and store name of an attached store's schema name
/// (`StoreKind.schema`): its role for `default`, `<role>_<name>` otherwise.
fn parseStoreSchema(schema: []const u8) ?struct { kind: StoreKind, name: []const u8 } {
    for (std.meta.tags(StoreKind)) |kind| {
        const role = kind.role();
        if (std.mem.eql(u8, schema, role)) return .{ .kind = kind, .name = default_store_name };
        if (schema.len > role.len + 1 and std.mem.startsWith(u8, schema, role) and schema[role.len] == '_') {
            const store_name = schema[role.len + 1 ..];
            if (isValidStoreName(store_name)) return .{ .kind = kind, .name = store_name };
        }
    }
    return null;
}

/// Whether a statement of `db` is mid-step.
fn hasBusyStatement(db: *sqlite.Database) bool {
    var statement = sqlite.c.sqlite3_next_stmt(db.handle, null);
    while (statement) |each| : (statement = sqlite.c.sqlite3_next_stmt(db.handle, each)) {
        if (sqlite.c.sqlite3_stmt_busy(each) != 0) return true;
    }
    return false;
}

/// Compact the standalone copy at `path` in place, with the incremental
/// `auto_vacuum` every file Zova creates or compacts uses.
fn vacuumCopy(path: [:0]const u8) Error!void {
    var copy = try sqlite.Database.open(path);
    defer copy.deinit();
    try copy.exec("pragma main.auto_vacuum = incremental");
    try copy.exec("vacuum");
}

/// Compact the copied main of `files`, with the SQL functions of its
/// installed extensions, which an index can use. An index on a function that
/// only the caller's connection has fails it. `VACUUM INTO` a second file
/// keeps the row numbers that change tracking logged; a `VACUUM` in place
/// would not (#667). The browser, which cannot rename that file, has no
/// change tracking.
fn vacuumMainCopy(files: *CopyFiles, registry: ExtensionRegistry, comptime what: []const u8, comptime advice: []const u8) Error!void {
    var compacted: ?@import("database/copy_files.zig").File = if (@import("database/paths.zig").wasm_opfs) null else try files.main.sibling();
    errdefer if (compacted) |*file| {
        file.remove();
        file.deinit();
    };
    {
        var copy = try sqlite.Database.open(files.main.unfinished);
        defer copy.deinit();
        try extension_impl.registerSqlForInstalled(&copy, registry);
        try copy.exec("pragma main.auto_vacuum = incremental");
        vacuumInto(&copy, if (compacted) |*file| file.unfinished else null) catch |err| {
            filesystem.setDetail(err, what ++ " could not be compacted: {s}" ++ advice, .{copy.errorMessage()});
            return err;
        };
    }
    if (compacted) |file| files.replaceMain(file);
}

/// `VACUUM INTO` the empty file `path`, or `VACUUM` in place without one.
fn vacuumInto(copy: *sqlite.Database, path: ?[:0]const u8) Error!void {
    const into = path orelse return copy.exec("vacuum");
    var stmt = try copy.prepare("vacuum into ?");
    defer stmt.deinit();
    try stmt.bindText(1, into);
    try stmt.expectDone();
}

const CopyFiles = @import("database/copy_files.zig").CopyFiles;

/// A `Database` view of one bound store (`Database.storeView`). It holds the
/// database and the store's slot; `objects`, `vectors` and `graphs` return
/// the calls of the store's kind, and fail with `Misuse` for another kind.
/// Every call fails with `BoundStoreNotFound` once the store is unbound.
pub const StoreView = struct {
    db: *Database,
    kind: StoreKind,
    slot: u8,
    generation: u64,

    pub fn objects(self: StoreView) Error!ObjectStoreView {
        if (self.kind != .object) return error.Misuse;
        return .{ .db = self.db, .slot = self.slot, .generation = self.generation };
    }

    pub fn vectors(self: StoreView) Error!VectorStoreView {
        if (self.kind != .vector) return error.Misuse;
        return .{ .db = self.db, .slot = self.slot, .generation = self.generation };
    }

    pub fn graphs(self: StoreView) Error!GraphStoreView {
        if (self.kind != .graph) return error.Misuse;
        return .{ .db = self.db, .slot = self.slot, .generation = self.generation };
    }

    /// Whether the store is still bound.
    pub fn isValid(self: StoreView) bool {
        _ = self.db.resolveStore(self.kind, self.slot, self.generation) catch return false;
        return true;
    }
};

/// What `Database.splitNamedStore` moved, by store kind.
pub const SplitStoreResult = union(StoreKind) {
    object: SplitObjectStoreResult,
    vector: SplitVectorStoreResult,
    graph: SplitGraphStoreResult,
};

/// Schema names of a set's members in member order, built from main's
/// binding rows before a `Database` exists.
const SetSchemas = struct {
    schemas: [max_bound_store_slot]object_impl.StorageSchema = undefined,
    names: [max_set_members][:0]const u8 = undefined,

    fn fromRows(self: *SetSchemas, rows: []const BoundStoreRow) []const [:0]const u8 {
        var count: usize = 0;
        self.names[count] = "main";
        count += 1;
        for (std.meta.tags(StoreKind)) |kind| {
            for (rows) |*row| {
                if (row.kind != kind) continue;
                self.schemas[count - 1] = row.schema();
                self.names[count] = self.schemas[count - 1].sqliteName();
                count += 1;
            }
        }
        return self.names[0..count];
    }
};

fn progressMember(kind: StoreKind) ProgressMember {
    return switch (kind) {
        .object => .object_store,
        .vector => .vector_store,
        .graph => .graph_store,
    };
}

/// Schemas attached to `db` besides `main` and `temp`.
fn attachedSchemaCount(db: *sqlite.Database) Error!usize {
    var stmt = try db.prepare("select count(*) from pragma_database_list where seq >= 2");
    defer stmt.deinit();
    if (try stmt.step() != .row) return error.SqliteError;
    return @intCast(stmt.columnInt64(0));
}

/// Object calls routed to one object store (`Database.storeView`), or to
/// main's own object tables when no object store is bound.
pub const ObjectStoreView = struct {
    db: *Database,
    /// Bound-store slot, or 0 for main's own tables.
    slot: u8,
    /// `BoundStore.generation` of the store the view was made for, so a
    /// view never reaches a store bound later at the same slot.
    generation: u64,

    fn store(self: ObjectStoreView) Error!?*BoundStore {
        return self.db.resolveStore(.object, self.slot, self.generation);
    }

    fn isBound(self: ObjectStoreView) bool {
        return self.slot != 0;
    }

    /// The schema this view reads and writes.
    pub fn storageSchema(self: ObjectStoreView) Error!object_impl.StorageSchema {
        return if (try self.store()) |bound| bound.schema else .main;
    }

    fn incrementEpoch(self: ObjectStoreView) Error!void {
        const bound = (try self.store()) orelse return;
        try incrementBoundEpoch(&self.db.sqlite_db, .object, &bound.schema);
    }

    fn objectDatabase(self: ObjectStoreView) Error!object_impl.Database {
        const bound = try self.store();
        return .{
            .sqlite_db = &self.db.sqlite_db,
            .storage_schema = if (bound) |b| b.schema else .main,
            // Synchronous object mutations always join an active caller
            // transaction through an internal savepoint. The streaming writer
            // keeps its main-store rejection and is allowed inside caller
            // transactions only for an attached bound object store.
            .allow_active_transactions = bound != null,
            .statement_cache = &self.db.idle_statements,
            .compression = self.db.object_compression,
            .raw_chunk_table = self.db.raw_chunk_table,
        };
    }

    /// The schema whose epoch an object writer advances when it finishes.
    fn epochSchema(self: ObjectStoreView) Error!?object_impl.StorageSchema {
        return if (try self.store()) |bound| bound.schema else null;
    }

    fn writerGuard(self: ObjectStoreView) object_impl.ObjectWriter.Guard {
        return .{ .context = self.db, .slot = self.slot, .generation = self.generation, .check = checkWriter };
    }

    /// Runs inside the writer's transaction, so on a CWAL set no other
    /// handle can move the objects between this check and the commit. Without
    /// CWAL a handle knows only the changes it made itself (#660).
    fn checkWriter(guard: object_impl.ObjectWriter.Guard) Error!void {
        const db: *Database = @ptrCast(@alignCast(guard.context));
        _ = try db.resolveStore(.object, guard.slot, guard.generation);
    }

    /// Each object mutation runs as one transaction, or one savepoint in a
    /// caller transaction, bound or not (#313).
    fn beginObjectMutation(self: ObjectStoreView) Error!BatchMutationScope {
        return self.db.beginBatchMutation(.member(self.slot));
    }
    /// Create an incremental object writer for this database connection.
    pub fn objectWriter(self: ObjectStoreView, allocator: std.mem.Allocator) Error!ObjectWriter {
        var objects = try self.objectDatabase();
        var inner = try objects.objectWriter(allocator);
        inner.guard = self.writerGuard();
        return .{ .inner = inner, .view = self };
    }

    /// Create an object writer using an explicitly selected storage profile.
    /// The streaming profile is accepted by this facade once the selected
    /// object store supports the fixed-1MiB representation.
    pub fn objectWriterWithOptions(self: ObjectStoreView, allocator: std.mem.Allocator, options: ObjectPutOptions) Error!ObjectWriter {
        var objects = try self.objectDatabase();
        var inner = try objects.objectWriterWithOptions(allocator, options);
        inner.guard = self.writerGuard();
        return .{ .inner = inner, .view = self };
    }

    /// Open a sequential reader over one stored object and pin its snapshot.
    pub fn objectReader(self: ObjectStoreView, id: ObjectId) Error!ObjectReader {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var objects = try self.objectDatabase();
        return .{ .inner = try objects.objectReader(id) };
    }

    /// Open a seekable, verified reader over one stored object. It pins no
    /// snapshot between calls and must not outlive this database.
    pub fn objectSeekableReader(self: ObjectStoreView, allocator: std.mem.Allocator, id: ObjectId) Error!ObjectSeekableReader {
        var objects = try self.objectDatabase();
        return objects.objectSeekableReader(allocator, id);
    }

    /// Store raw bytes as a content-addressed Zova object.
    ///
    /// The put is operation-atomic and joins an active caller transaction
    /// through an internal savepoint without committing it, so a SQL row
    /// referencing the returned id can be written in the same caller
    /// transaction.
    pub fn putObject(self: ObjectStoreView, bytes: []const u8) Error!ObjectId {
        const scope = try self.beginObjectMutation();
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};

        // Inside the transaction, so no other handle's put lands between
        // the check and the write.
        const existed = self.isBound() and try self.hasObject(objectId(bytes));
        var objects = try self.objectDatabase();
        const result = try objects.putObject(bytes);
        if (!existed) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
        return result;
    }

    /// Store raw bytes using an explicitly selected storage profile.
    pub fn putObjectWithOptions(self: ObjectStoreView, bytes: []const u8, options: ObjectPutOptions) Error!ObjectId {
        const scope = try self.beginObjectMutation();
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};

        // Inside the transaction, so no other handle's put lands between
        // the check and the write.
        const existed = self.isBound() and try self.hasObject(objectId(bytes));
        var objects = try self.objectDatabase();
        const result = try objects.putObjectWithOptions(bytes, options);
        if (!existed) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
        return result;
    }

    /// Load and verify an object by id.
    pub fn getObject(self: ObjectStoreView, allocator: std.mem.Allocator, id: ObjectId) Error!Object {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var objects = try self.objectDatabase();
        return objects.getObject(allocator, id);
    }

    /// Read a byte range from a logical object into a caller-provided buffer.
    pub fn readObjectRange(self: ObjectStoreView, id: ObjectId, offset: u64, buffer: []u8) Error!usize {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var objects = try self.objectDatabase();
        return objects.readObjectRange(id, offset, buffer);
    }

    /// Return the public manifest for one object.
    pub fn objectManifest(self: ObjectStoreView, allocator: std.mem.Allocator, id: ObjectId) Error!ObjectManifest {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var objects = try self.objectDatabase();
        return objects.objectManifest(allocator, id);
    }

    /// Return whether a stored chunk hash exists.
    pub fn hasObjectChunk(self: ObjectStoreView, hash: ObjectChunkId) Error!bool {
        var objects = try self.objectDatabase();
        return objects.hasObjectChunk(hash);
    }

    /// Store one verified loose object chunk.
    pub fn putObjectChunk(self: ObjectStoreView, expected_hash: ObjectChunkId, bytes: []const u8) Error!void {
        const scope = try self.beginObjectMutation();
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};
        const existed = self.isBound() and try self.hasObjectChunk(expected_hash);

        var objects = try self.objectDatabase();
        try objects.putObjectChunk(expected_hash, bytes);
        if (self.isBound() and !existed) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }

    /// Store one verified loose chunk using an explicitly selected profile.
    pub fn putObjectChunkWithOptions(
        self: ObjectStoreView,
        expected_hash: ObjectChunkId,
        bytes: []const u8,
        options: ObjectPutOptions,
    ) Error!void {
        const scope = try self.beginObjectMutation();
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};
        const existed = self.isBound() and try self.hasObjectChunk(expected_hash);

        var objects = try self.objectDatabase();
        try objects.putObjectChunkWithOptions(expected_hash, bytes, options);
        if (self.isBound() and !existed) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }

    /// Assemble a complete object from already-verified chunks.
    pub fn assembleObjectFromChunks(
        self: ObjectStoreView,
        id: ObjectId,
        size_bytes: u64,
        chunks: []const ObjectChunk,
    ) Error!void {
        const scope = try self.beginObjectMutation();
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};

        var objects = try self.objectDatabase();
        try objects.assembleObjectFromChunks(id, size_bytes, chunks);
        if (self.isBound()) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }

    /// Assemble an object using an explicitly selected storage profile.
    pub fn assembleObjectFromChunksWithOptions(
        self: ObjectStoreView,
        id: ObjectId,
        size_bytes: u64,
        chunks: []const ObjectChunk,
        options: ObjectPutOptions,
    ) Error!void {
        const scope = try self.beginObjectMutation();
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};

        var objects = try self.objectDatabase();
        try objects.assembleObjectFromChunksWithOptions(id, size_bytes, chunks, options);
        if (self.isBound()) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }

    /// Delete one unreferenced loose chunk if possible.
    pub fn deleteObjectChunk(self: ObjectStoreView, hash: ObjectChunkId) Error!bool {
        const scope = try self.beginObjectMutation();
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};

        var objects = try self.objectDatabase();
        const deleted = try objects.deleteObjectChunk(hash);
        if (self.isBound() and deleted) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
        return deleted;
    }

    /// Load and verify one chunk by hash.
    pub fn getObjectChunk(
        self: ObjectStoreView,
        allocator: std.mem.Allocator,
        hash: ObjectChunkId,
    ) Error!ObjectChunkData {
        var objects = try self.objectDatabase();
        return objects.getObjectChunk(allocator, hash);
    }

    /// Return whether an object id exists without loading object bytes.
    pub fn hasObject(self: ObjectStoreView, id: ObjectId) Error!bool {
        var objects = try self.objectDatabase();
        return objects.hasObject(id);
    }

    /// Return the original full object byte length.
    pub fn objectSize(self: ObjectStoreView, id: ObjectId) Error!u64 {
        var objects = try self.objectDatabase();
        return objects.objectSize(id);
    }

    /// Return the number of FastCDC chunks in the object manifest.
    pub fn objectChunkCount(self: ObjectStoreView, id: ObjectId) Error!u64 {
        var objects = try self.objectDatabase();
        return objects.objectChunkCount(id);
    }

    /// Delete one Zova object and garbage-collect its unreferenced chunks.
    pub fn deleteObject(self: ObjectStoreView, id: ObjectId) Error!void {
        const scope = try self.beginObjectMutation();
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};

        var objects = try self.objectDatabase();
        try objects.deleteObject(id);
        if (self.isBound()) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }
};

/// Vector calls routed to one vector store (`Database.storeView`), or to
/// main's own vector tables when no vector store is bound.
pub const VectorStoreView = struct {
    db: *Database,
    /// Bound-store slot, or 0 for main's own tables.
    slot: u8,
    /// `BoundStore.generation` of the store the view was made for, so a
    /// view never reaches a store bound later at the same slot.
    generation: u64,

    fn store(self: VectorStoreView) Error!?*BoundStore {
        return self.db.resolveStore(.vector, self.slot, self.generation);
    }

    fn isBound(self: VectorStoreView) bool {
        return self.slot != 0;
    }

    /// The schema this view reads and writes.
    pub fn storageSchema(self: VectorStoreView) Error!object_impl.StorageSchema {
        return if (try self.store()) |bound| bound.schema else .main;
    }

    fn incrementEpoch(self: VectorStoreView) Error!void {
        const bound = (try self.store()) orelse return;
        try incrementBoundEpoch(&self.db.sqlite_db, .vector, &bound.schema);
    }

    fn vectorDatabase(self: VectorStoreView) Error!vector_impl.Database {
        const bound = try self.store();
        return .{
            .sqlite_db = &self.db.sqlite_db,
            .storage_schema = if (bound) |b| b.schema else .main,
            .statement_cache = &self.db.idle_statements,
        };
    }

    /// Each vector mutation runs as one transaction, or one savepoint in a
    /// caller transaction, bound or not (#313).
    fn beginVectorMutation(self: VectorStoreView) Error!BatchMutationScope {
        try @import("extension_operations.zig").requireSourceIdle(&self.db.sqlite_db);
        return self.db.beginBatchMutation(.member(self.slot));
    }
    /// Create a native vector collection.
    pub fn createVectorCollection(
        self: VectorStoreView,
        name: []const u8,
        options: VectorCollectionOptions,
    ) Error!void {
        const scope = try self.beginVectorMutation();
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};

        var vectors = try self.vectorDatabase();
        try vectors.createVectorCollection(name, options);
        if (self.isBound()) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }

    /// Return whether a valid vector collection exists.
    pub fn hasVectorCollection(self: VectorStoreView, name: []const u8) Error!bool {
        var vectors = try self.vectorDatabase();
        return vectors.hasVectorCollection(name);
    }

    /// Return owned metadata for one existing vector collection.
    pub fn vectorCollectionInfo(
        self: VectorStoreView,
        allocator: std.mem.Allocator,
        name: []const u8,
    ) Error!VectorCollectionInfo {
        var vectors = try self.vectorDatabase();
        return vectors.vectorCollectionInfo(allocator, name);
    }

    /// List all vector collections sorted by ascending name.
    pub fn listVectorCollections(
        self: VectorStoreView,
        allocator: std.mem.Allocator,
    ) Error!VectorCollectionList {
        var vectors = try self.vectorDatabase();
        return vectors.listVectorCollections(allocator);
    }

    /// Store or replace one vector row in a collection.
    pub fn putVector(
        self: VectorStoreView,
        collection_name: []const u8,
        vector_id: []const u8,
        values: VectorValuesConst,
    ) Error!void {
        const scope = try self.beginVectorMutation();
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};

        var vectors = try self.vectorDatabase();
        try vectors.putVector(collection_name, vector_id, values);
        if (self.isBound()) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }

    /// Store or replace vector rows atomically, including in caller transactions.
    pub fn putVectors(
        self: VectorStoreView,
        collection_name: []const u8,
        inputs: []const VectorInput,
    ) Error!void {
        const scope = try self.beginVectorMutation();
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};

        var vectors = try self.vectorDatabase();
        try vectors.putVectors(collection_name, inputs);
        if (self.isBound() and inputs.len != 0) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }

    /// Load one vector row into owned memory.
    pub fn getVector(
        self: VectorStoreView,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        vector_id: []const u8,
    ) Error!Vector {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var vectors = try self.vectorDatabase();
        return vectors.getVector(allocator, collection_name, vector_id);
    }

    /// Return whether a vector id exists in an existing collection.
    pub fn hasVector(
        self: VectorStoreView,
        collection_name: []const u8,
        vector_id: []const u8,
    ) Error!bool {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var vectors = try self.vectorDatabase();
        return vectors.hasVector(collection_name, vector_id);
    }

    /// Delete one vector row from an existing collection.
    pub fn deleteVector(
        self: VectorStoreView,
        collection_name: []const u8,
        vector_id: []const u8,
    ) Error!void {
        const scope = try self.beginVectorMutation();
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};

        var vectors = try self.vectorDatabase();
        try vectors.deleteVector(collection_name, vector_id);
        if (self.isBound()) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }

    /// Delete vector rows atomically, including in caller transactions.
    /// Missing and duplicate ids are ignored.
    pub fn deleteVectors(
        self: VectorStoreView,
        collection_name: []const u8,
        vector_ids: []const []const u8,
    ) Error!void {
        const scope = try self.beginVectorMutation();
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};

        var vectors = try self.vectorDatabase();
        try vectors.deleteVectors(collection_name, vector_ids);
        if (self.isBound() and vector_ids.len != 0) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }

    /// Delete a vector collection and all private vector rows in it.
    pub fn deleteVectorCollection(self: VectorStoreView, name: []const u8) Error!void {
        const scope = try self.beginVectorMutation();
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};

        var vectors = try self.vectorDatabase();
        try vectors.deleteVectorCollection(name);
        if (self.isBound()) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }

    /// Search one vector collection with an exact flat scan.
    pub fn searchVectors(
        self: VectorStoreView,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        query: VectorValuesConst,
        limit: usize,
    ) Error!VectorSearchResults {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var vectors = try self.vectorDatabase();
        return vectors.searchVectors(allocator, collection_name, query, limit);
    }

    /// Search a raw-i8 cosine collection against multiple queries.
    pub fn searchMultiI8Cosine(
        self: VectorStoreView,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        options: MultiI8CosineSearchOptions,
        limit: usize,
    ) Error!VectorSearchResults {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var vectors = try self.vectorDatabase();
        return vectors.searchMultiI8Cosine(allocator, collection_name, options, limit);
    }

    /// Search one vector collection with an exact flat scan and distance cap.
    pub fn searchVectorsWithin(
        self: VectorStoreView,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        query: VectorValuesConst,
        max_distance: f64,
        limit: usize,
    ) Error!VectorSearchResults {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var vectors = try self.vectorDatabase();
        return vectors.searchVectorsWithin(allocator, collection_name, query, max_distance, limit);
    }

    /// Search one vector collection over a caller-supplied candidate id set.
    pub fn searchVectorsIn(
        self: VectorStoreView,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        query: VectorValuesConst,
        candidate_ids: []const []const u8,
        limit: usize,
    ) Error!VectorSearchResults {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var vectors = try self.vectorDatabase();
        return vectors.searchVectorsIn(allocator, collection_name, query, candidate_ids, limit);
    }

    /// Search one vector collection over candidates with an inclusive distance cap.
    pub fn searchVectorsInWithin(
        self: VectorStoreView,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        query: VectorValuesConst,
        candidate_ids: []const []const u8,
        max_distance: f64,
        limit: usize,
    ) Error!VectorSearchResults {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var vectors = try self.vectorDatabase();
        return vectors.searchVectorsInWithin(allocator, collection_name, query, candidate_ids, max_distance, limit);
    }

    /// Search one vector collection using an existing vector as the query.
    pub fn searchVectorsById(
        self: VectorStoreView,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        source_vector_id: []const u8,
        limit: usize,
    ) Error!VectorSearchResults {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var vectors = try self.vectorDatabase();
        return vectors.searchVectorsById(allocator, collection_name, source_vector_id, limit);
    }

    /// Search candidates using an existing vector as the query.
    pub fn searchVectorsByIdIn(
        self: VectorStoreView,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        source_vector_id: []const u8,
        candidate_ids: []const []const u8,
        limit: usize,
    ) Error!VectorSearchResults {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var vectors = try self.vectorDatabase();
        return vectors.searchVectorsByIdIn(allocator, collection_name, source_vector_id, candidate_ids, limit);
    }

    /// Search by existing vector id with an inclusive distance cap.
    pub fn searchVectorsByIdWithin(
        self: VectorStoreView,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        source_vector_id: []const u8,
        max_distance: f64,
        limit: usize,
    ) Error!VectorSearchResults {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var vectors = try self.vectorDatabase();
        return vectors.searchVectorsByIdWithin(allocator, collection_name, source_vector_id, max_distance, limit);
    }

    /// Search candidates by existing vector id with an inclusive distance cap.
    pub fn searchVectorsByIdInWithin(
        self: VectorStoreView,
        allocator: std.mem.Allocator,
        collection_name: []const u8,
        source_vector_id: []const u8,
        candidate_ids: []const []const u8,
        max_distance: f64,
        limit: usize,
    ) Error!VectorSearchResults {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var vectors = try self.vectorDatabase();
        return vectors.searchVectorsByIdInWithin(allocator, collection_name, source_vector_id, candidate_ids, max_distance, limit);
    }
};

/// Graph calls routed to one graph store (`Database.storeView`), or to
/// main's own graph tables when no graph store is bound.
pub const GraphStoreView = struct {
    db: *Database,
    /// Bound-store slot, or 0 for main's own tables.
    slot: u8,
    /// `BoundStore.generation` of the store the view was made for, so a
    /// view never reaches a store bound later at the same slot.
    generation: u64,

    fn store(self: GraphStoreView) Error!?*BoundStore {
        return self.db.resolveStore(.graph, self.slot, self.generation);
    }

    fn isBound(self: GraphStoreView) bool {
        return self.slot != 0;
    }

    /// The schema this view reads and writes.
    pub fn storageSchema(self: GraphStoreView) Error!object_impl.StorageSchema {
        return if (try self.store()) |bound| bound.schema else .main;
    }

    fn incrementEpoch(self: GraphStoreView) Error!void {
        const bound = (try self.store()) orelse return;
        try incrementBoundEpoch(&self.db.sqlite_db, .graph, &bound.schema);
    }

    fn graphDatabase(self: GraphStoreView) Error!graph_impl.Database {
        const bound = try self.store();
        return .{
            .sqlite_db = &self.db.sqlite_db,
            .storage_schema = if (bound) |b| b.schema else .main,
            .edge_type_cache = if (bound) |b| &b.edge_types else &self.db.main_graph_edge_types,
            .statement_cache = &self.db.idle_statements,
            .walk_scratch = &self.db.graph_walk_scratch,
        };
    }

    fn invalidateActiveGraphEdgeTypes(self: GraphStoreView) void {
        const bound = self.store() catch return;
        if (bound) |b| b.edge_types.clear() else self.db.main_graph_edge_types.clear();
    }

    /// Each single-row graph mutation runs as one transaction, or one
    /// savepoint in a caller transaction, bound or not (#313).
    fn beginGraphMutation(self: GraphStoreView) Error!BatchMutationScope {
        try @import("extension_operations.zig").requireSourceIdle(&self.db.sqlite_db);
        return self.db.beginBatchMutation(.member(self.slot));
    }
    /// Create a named graph for application-provided relationship nodes.
    pub fn createGraph(self: GraphStoreView, name: []const u8) Error!void {
        self.invalidateActiveGraphEdgeTypes();
        const scope = try self.beginGraphMutation();
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};
        var graphs = try self.graphDatabase();
        try graphs.createGraph(name);
        if (self.isBound()) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }

    /// Delete a graph and all of its Zova-owned graph nodes and edges.
    pub fn deleteGraph(self: GraphStoreView, name: []const u8) Error!void {
        self.invalidateActiveGraphEdgeTypes();
        const scope = try self.beginGraphMutation();
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};
        var graphs = try self.graphDatabase();
        try graphs.deleteGraph(name);
        if (self.isBound()) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }

    /// Return whether a graph exists.
    pub fn hasGraph(self: GraphStoreView, name: []const u8) Error!bool {
        var graphs = try self.graphDatabase();
        return try graphs.hasGraph(name);
    }

    /// Return owned metadata for one graph.
    pub fn graphInfo(self: GraphStoreView, allocator: std.mem.Allocator, name: []const u8) Error!GraphInfo {
        var graphs = try self.graphDatabase();
        return try graphs.graphInfo(allocator, name);
    }

    /// List graphs sorted by ascending name.
    pub fn listGraphs(self: GraphStoreView, allocator: std.mem.Allocator) Error!GraphList {
        var graphs = try self.graphDatabase();
        return try graphs.listGraphs(allocator);
    }

    /// Create or update a graph node.
    pub fn putGraphNode(self: GraphStoreView, input: GraphNodeInput) Error!void {
        const scope = try self.beginGraphMutation();
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};
        var graphs = try self.graphDatabase();
        try graphs.putGraphNode(input);
        if (self.isBound()) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }

    /// Upsert graph nodes atomically, using a savepoint in a caller transaction.
    pub fn putGraphNodes(self: GraphStoreView, inputs: []const GraphNodeInput) Error!void {
        const scope = try self.db.beginBatchMutation(.member(self.slot));
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};
        var graphs = try self.graphDatabase();
        try graphs.putGraphNodes(inputs);
        if (self.isBound() and inputs.len != 0) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }

    /// Upsert graph nodes atomically and return aligned opaque row keys.
    pub fn putGraphNodesKeyed(self: GraphStoreView, inputs: []const GraphNodeInput, out_keys: []i64) Error!void {
        if (out_keys.len != inputs.len) return error.InvalidArgument;
        const scope = try self.db.beginBatchMutation(.member(self.slot));
        var finished = false;
        errdefer if (!finished) self.db.rollbackBatchMutation(scope) catch {};
        var graphs = try self.graphDatabase();
        try graphs.putGraphNodesKeyed(inputs, out_keys);
        if (self.isBound() and inputs.len != 0) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        finished = true;
    }

    /// Build one graph atomically in an otherwise empty native graph store.
    pub fn buildFreshGraphKeyed(
        self: GraphStoreView,
        graph_name: []const u8,
        nodes: []const FreshGraphNodeInput,
        edges: []const FreshGraphEdgeInput,
        out_node_keys: []i64,
        out_edge_keys: []i64,
    ) Error!void {
        return self.buildFreshGraphKeyedProfiled(graph_name, nodes, edges, out_node_keys, out_edge_keys, null);
    }

    pub fn buildFreshGraphKeyedProfiled(
        self: GraphStoreView,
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
        const scope = try self.db.beginBatchMutation(.member(self.slot));
        var finished = false;
        errdefer if (!finished) self.db.rollbackBatchMutation(scope) catch {};
        var graphs = try self.graphDatabase();
        try graphs.buildFreshGraphKeyedProfiled(graph_name, nodes, edges, temporary_node_keys, temporary_edge_keys, profile);
        if (self.isBound()) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        finished = true;
        @memcpy(out_node_keys, temporary_node_keys);
        @memcpy(out_edge_keys, temporary_edge_keys);
    }

    /// Build trusted, final-order graph input atomically without normalization.
    pub fn buildFreshGraphPreparedKeyed(
        self: GraphStoreView,
        graph_name: []const u8,
        nodes: []const FreshGraphNodeInput,
        edges: []const FreshGraphEdgeInput,
        out_node_keys: []i64,
        out_edge_keys: []i64,
    ) Error!void {
        return self.buildFreshGraphPreparedKeyedProfiled(graph_name, nodes, edges, out_node_keys, out_edge_keys, null);
    }

    pub fn buildFreshGraphPreparedKeyedProfiled(
        self: GraphStoreView,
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
        const scope = try self.db.beginBatchMutation(.member(self.slot));
        var finished = false;
        errdefer if (!finished) self.db.rollbackBatchMutation(scope) catch {};
        var graphs = try self.graphDatabase();
        try graphs.buildFreshGraphPreparedKeyedProfiled(graph_name, nodes, edges, temporary_node_keys, temporary_edge_keys, profile);
        if (self.isBound()) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        finished = true;
        @memcpy(out_node_keys, temporary_node_keys);
        @memcpy(out_edge_keys, temporary_edge_keys);
    }

    /// Return an owned graph node.
    pub fn getGraphNode(self: GraphStoreView, allocator: std.mem.Allocator, graph_name: []const u8, node_id: []const u8) Error!GraphNode {
        var graphs = try self.graphDatabase();
        return try graphs.getGraphNode(allocator, graph_name, node_id);
    }

    /// Return whether a graph node exists.
    pub fn hasGraphNode(self: GraphStoreView, graph_name: []const u8, node_id: []const u8) Error!bool {
        var graphs = try self.graphDatabase();
        return try graphs.hasGraphNode(graph_name, node_id);
    }

    /// Delete a graph node and its incident graph edges only.
    pub fn deleteGraphNode(self: GraphStoreView, graph_name: []const u8, node_id: []const u8) Error!void {
        const scope = try self.beginGraphMutation();
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};
        var graphs = try self.graphDatabase();
        try graphs.deleteGraphNode(graph_name, node_id);
        if (self.isBound()) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }

    /// Delete graph nodes and incident edges atomically, including in caller transactions.
    pub fn deleteGraphNodes(self: GraphStoreView, graph_name: []const u8, node_ids: []const []const u8) Error!void {
        const scope = try self.db.beginBatchMutation(.member(self.slot));
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};
        var graphs = try self.graphDatabase();
        try graphs.deleteGraphNodes(graph_name, node_ids);
        if (self.isBound() and node_ids.len != 0) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }

    /// Create an explicit directed graph edge.
    pub fn putGraphEdge(self: GraphStoreView, input: GraphEdgeInput) Error!void {
        self.invalidateActiveGraphEdgeTypes();
        const scope = try self.beginGraphMutation();
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};
        var graphs = try self.graphDatabase();
        try graphs.putGraphEdge(input);
        if (self.isBound()) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }

    /// Insert graph edges atomically, using a savepoint in a caller transaction.
    pub fn putGraphEdges(self: GraphStoreView, inputs: []const GraphEdgeInput) Error!void {
        self.invalidateActiveGraphEdgeTypes();
        const scope = try self.db.beginBatchMutation(.member(self.slot));
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};
        var graphs = try self.graphDatabase();
        try graphs.putGraphEdges(inputs);
        if (self.isBound() and inputs.len != 0) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }

    /// Insert graph edges atomically and return aligned opaque row keys.
    pub fn putGraphEdgesKeyed(self: GraphStoreView, inputs: []const GraphEdgeInput, out_keys: []i64) Error!void {
        self.invalidateActiveGraphEdgeTypes();
        if (out_keys.len != inputs.len) return error.InvalidArgument;
        const scope = try self.db.beginBatchMutation(.member(self.slot));
        var finished = false;
        errdefer if (!finished) self.db.rollbackBatchMutation(scope) catch {};
        var graphs = try self.graphDatabase();
        try graphs.putGraphEdgesKeyed(inputs, out_keys);
        if (self.isBound() and inputs.len != 0) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        finished = true;
    }

    pub fn graphEdgePayloadsGetMany(self: GraphStoreView, allocator: std.mem.Allocator, graph_name: []const u8, keys: []const i64) Error!GraphEdgePayloadLookupList {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var graphs = try self.graphDatabase();
        return try graphs.graphEdgePayloadsGetMany(allocator, graph_name, keys);
    }

    pub fn replaceGraphEdgePayloads(self: GraphStoreView, graph_name: []const u8, replacements: []const GraphEdgePayloadReplacement) Error!void {
        const scope = try self.db.beginBatchMutation(.member(self.slot));
        var finished = false;
        errdefer if (!finished) self.db.rollbackBatchMutation(scope) catch {};
        var graphs = try self.graphDatabase();
        try graphs.replaceGraphEdgePayloads(graph_name, replacements);
        if (self.isBound() and replacements.len != 0) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        finished = true;
    }

    /// Return whether an explicit graph edge exists.
    pub fn hasGraphEdge(self: GraphStoreView, graph_name: []const u8, from_node_id: []const u8, edge_type: []const u8, to_node_id: []const u8) Error!bool {
        var graphs = try self.graphDatabase();
        return try graphs.hasGraphEdge(graph_name, from_node_id, edge_type, to_node_id);
    }

    /// Return an owned explicit graph edge.
    pub fn getGraphEdge(self: GraphStoreView, allocator: std.mem.Allocator, graph_name: []const u8, from_node_id: []const u8, edge_type: []const u8, to_node_id: []const u8) Error!GraphEdge {
        var graphs = try self.graphDatabase();
        return try graphs.getGraphEdge(allocator, graph_name, from_node_id, edge_type, to_node_id);
    }

    /// Delete an explicit graph edge.
    pub fn deleteGraphEdge(self: GraphStoreView, input: GraphEdgeInput) Error!void {
        const scope = try self.beginGraphMutation();
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};
        var graphs = try self.graphDatabase();
        try graphs.deleteGraphEdge(input);
        if (self.isBound()) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }

    /// Delete graph edges atomically, using a savepoint in a caller transaction.
    /// Missing endpoints and edges are ignored for replay safety.
    pub fn deleteGraphEdges(self: GraphStoreView, inputs: []const GraphEdgeInput) Error!void {
        const scope = try self.db.beginBatchMutation(.member(self.slot));
        var committed = false;
        errdefer if (!committed) self.db.rollbackBatchMutation(scope) catch {};
        var graphs = try self.graphDatabase();
        try graphs.deleteGraphEdges(inputs);
        if (self.isBound() and inputs.len != 0) try self.incrementEpoch();
        try self.db.finishBatchMutation(scope);
        committed = true;
    }

    /// Return bounded incoming or outgoing graph neighbors.
    pub fn graphNeighbors(self: GraphStoreView, allocator: std.mem.Allocator, options: GraphNeighborsOptions) Error!GraphNeighborList {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var graphs = try self.graphDatabase();
        return try graphs.graphNeighbors(allocator, options);
    }

    /// Return bounded incoming or outgoing neighbors with opaque row keys.
    pub fn graphNeighborsKeyed(self: GraphStoreView, allocator: std.mem.Allocator, options: GraphNeighborsOptions) Error!GraphKeyedNeighborList {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var graphs = try self.graphDatabase();
        return try graphs.graphNeighborsKeyed(allocator, options);
    }

    pub fn graphNodesGetManyKeyed(self: GraphStoreView, allocator: std.mem.Allocator, graph_name: []const u8, keys: []const i64) Error!GraphKeyedNodeLookupList {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var graphs = try self.graphDatabase();
        return try graphs.graphNodesGetManyKeyed(allocator, graph_name, keys);
    }

    pub fn graphEdgesGetManyKeyed(self: GraphStoreView, allocator: std.mem.Allocator, graph_name: []const u8, keys: []const i64) Error!GraphKeyedEdgeLookupList {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var graphs = try self.graphDatabase();
        return try graphs.graphEdgesGetManyKeyed(allocator, graph_name, keys);
    }

    /// Count incoming or outgoing graph edges, optionally restricted by type.
    pub fn graphDegree(self: GraphStoreView, options: GraphDegreeOptions) Error!u64 {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var graphs = try self.graphDatabase();
        return try graphs.graphDegree(options);
    }

    /// Count degrees for opaque node keys while preserving caller order.
    pub fn graphDegreeManyKeyed(
        self: GraphStoreView,
        graph_name: []const u8,
        node_keys: []const i64,
        direction: GraphNeighborDirection,
        edge_type: ?[]const u8,
        out_degrees: []u64,
    ) Error!void {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var graphs = try self.graphDatabase();
        return try graphs.graphDegreeManyKeyed(graph_name, node_keys, direction, edge_type, out_degrees);
    }

    /// Return independently bounded opaque-key node and edge topology pages.
    pub fn graphScan(self: GraphStoreView, allocator: std.mem.Allocator, options: GraphScanOptions) Error!GraphScanResult {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var graphs = try self.graphDatabase();
        return try graphs.graphScan(allocator, options);
    }

    /// Return a bounded directed walk from one graph node.
    pub fn graphWalk(self: GraphStoreView, allocator: std.mem.Allocator, options: GraphWalkOptions) Error!GraphWalk {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var graphs = try self.graphDatabase();
        return try graphs.graphWalk(allocator, options);
    }

    /// Return a bounded incoming or outgoing directed walk from one graph node.
    pub fn graphWalkDirection(self: GraphStoreView, allocator: std.mem.Allocator, options: GraphWalkDirectionOptions) Error!GraphWalk {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var graphs = try self.graphDatabase();
        return try graphs.graphWalkDirection(allocator, options);
    }

    /// Run an incoming or outgoing graph walk with diagnostic stage metrics.
    pub fn graphWalkDirectionProfiled(
        self: GraphStoreView,
        allocator: std.mem.Allocator,
        options: GraphWalkDirectionOptions,
        profile: *GraphWalkScanProfile,
    ) Error!GraphWalk {
        const read_scope = try self.db.beginRead(.readOf(self.slot));
        defer self.db.endRead(read_scope);
        var graphs = try self.graphDatabase();
        return try graphs.graphWalkDirectionProfiled(allocator, options, profile);
    }
};

/// The storage operations that differ per bound-store kind.
fn StoreStorage(comptime kind: StoreKind) type {
    return switch (kind) {
        .object => struct {
            const SplitResult = SplitObjectStoreResult;
            const create = createObjectStore;
            const counts = objectStorageCounts;
            const mainHasRows = mainObjectStorageHasRows;
            const clearMain = clearMainObjectStorage;
            fn copyMainToStore(db: *sqlite.Database, schema: object_impl.StorageSchema) Error!void {
                try copyObjectStorage(db, .main, db, schema);
            }
            fn expectMainCleared(_: *sqlite.Database) Error!void {}
        },
        .vector => struct {
            const SplitResult = SplitVectorStoreResult;
            const create = createVectorStore;
            const counts = vectorStorageCounts;
            const mainHasRows = mainVectorStorageHasRows;
            const clearMain = clearMainVectorStorage;
            fn copyMainToStore(db: *sqlite.Database, schema: object_impl.StorageSchema) Error!void {
                try copyVectorStorage(db, .main, db, schema);
            }
            fn expectMainCleared(_: *sqlite.Database) Error!void {}
        },
        .graph => struct {
            const SplitResult = SplitGraphStoreResult;
            const create = createGraphStore;
            const counts = graphStorageCounts;
            const mainHasRows = mainGraphStorageHasRows;
            const clearMain = clearMainGraphStorage;
            fn copyMainToStore(db: *sqlite.Database, schema: object_impl.StorageSchema) Error!void {
                try copyGraphStorage(db, .main, db, schema);
            }
            fn expectMainCleared(db: *sqlite.Database) Error!void {
                const remaining = try graphStorageCounts(db, .main);
                if (remaining.graphs != 0 or remaining.nodes != 0 or remaining.edges != 0) return error.GraphInvalid;
            }
        },
    };
}

const isZovaPath = @import("database/paths.zig").isZovaPath;
const filesystem = @import("database/filesystem.zig");
const vacuum_guard = @import("vacuum_guard.zig");

const isMemoryPath = @import("database/paths.zig").isMemoryPath;

const defaultIo = @import("database/paths.zig").defaultIo;

const ensureDestinationZovaPathAvailable = @import("database/paths.zig").ensureDestinationZovaPathAvailable;

const ensureParentPathExists = @import("database/paths.zig").ensureParentPathExists;

const reserveDestinationZovaFile = @import("database/paths.zig").reserveDestinationZovaFile;

const deleteDestinationFile = @import("database/paths.zig").deleteDestinationFile;

const ensurePathExists = @import("database/paths.zig").ensurePathExists;
const presence = @import("database/paths.zig").presence;
const isUnusedName = @import("database/paths.zig").isUnusedName;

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

const ensureStoreExists = @import("database/bound_stores.zig").ensureStoreExists;

/// Kind of a bound store: object, vector or graph.
pub const StoreKind = @import("database/bound_stores.zig").StoreKind;

/// One bound store: its kind, name, slot, path, identity and epoch.
pub const StoreInfo = @import("database/bound_stores.zig").BoundStoreRow;

/// Every bound store of a database, ordered by slot (`Database.listStores`).
pub const StoreList = @import("database/bound_stores.zig").BoundStoreRows;

/// The name of the store a call that names none means.
pub const default_store_name = @import("database/bound_stores.zig").default_store_name;

/// Whether `name` is a valid store name: `[a-z][a-z0-9_]{0,31}`.
pub const isValidStoreName = @import("database/bound_stores.zig").isValidStoreName;

/// Most bound stores of one database, of all kinds together.
pub const max_bound_store_slot = @import("database/types.zig").max_bound_store_slot;

const max_store_name_len = @import("database/bound_stores.zig").max_store_name_len;
const BoundStoreRow = @import("database/bound_stores.zig").BoundStoreRow;
const BoundStoreRows = @import("database/bound_stores.zig").BoundStoreRows;
const loadBoundStoreRow = @import("database/bound_stores.zig").loadBoundStoreRow;
const loadBoundStoreRows = @import("database/bound_stores.zig").loadBoundStoreRows;
const hasBoundStoreOfKind = @import("database/bound_stores.zig").hasBoundStoreOfKind;
const deleteBoundStoreRow = @import("database/bound_stores.zig").deleteBoundStoreRow;
const isPlainWalSet = @import("database/bound_stores.zig").isPlainWalSet;

const validateConfiguredBoundStore = @import("database/bound_stores.zig").validateConfiguredBoundStore;

const attachConfiguredBoundStores = @import("database/bound_stores.zig").attachConfiguredBoundStores;
const attachRows = @import("database/bound_stores.zig").attachRows;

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

const setMetadataValue = @import("database/metadata.zig").setMetadataValue;

const setAttachedMetadataValue = @import("database/metadata.zig").setAttachedMetadataValue;

const hasBoundStoreRow = @import("database/bound_stores.zig").hasBoundStoreRow;

const insertBoundStoreRowAt = @import("database/bound_stores.zig").insertBoundStoreRowAt;

const incrementBoundEpoch = @import("database/bound_stores.zig").incrementBoundEpoch;
const readBoundEpoch = @import("database/bound_stores.zig").readBoundEpoch;

const objectStoreIdAlloc = @import("database/metadata.zig").objectStoreIdAlloc;

const metadataValueAlloc = @import("database/metadata.zig").metadataValueAlloc;

const isValidStoreId = @import("database/metadata.zig").isValidStoreId;

const randomHex64 = @import("database/metadata.zig").randomHex64;

const lowerHexInto = @import("database/metadata.zig").lowerHexInto;

const sqliteI64ToU64 = @import("database/metadata.zig").sqliteI64ToU64;

const copyStoreId = @import("database/bound_stores.zig").copyStoreId;

const hasActiveTransaction = @import("database/bound_stores.zig").hasActiveTransaction;
const inCallerTransaction = @import("database/bound_stores.zig").inCallerTransaction;
const transactionActive = @import("database/bound_stores.zig").transactionActive;

const rejectReservedZovaNames = @import("database/bound_stores.zig").rejectReservedZovaNames;

const isReservedZovaName = @import("database/bound_stores.zig").isReservedZovaName;

const backupMainDatabase = @import("database/backup.zig").backupMainDatabase;
const backupMainDatabaseReporting = @import("database/backup.zig").backupMainDatabaseReporting;
const backupSchemaReporting = @import("database/backup.zig").backupSchemaReporting;

/// Page count of one attached schema (`main` or a bound-store schema name).
fn schemaPageCount(db: *sqlite.Database, schema_name: []const u8) Error!u64 {
    var stmt = try prepareSchemaSql(db, "pragma {s}.page_count", .{schema_name});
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

    try migration_impl.acceptAnyCollation(&db.sqlite_db);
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
    var total = try countRows(&db.sqlite_db, "select count(*) from _zova_kv", .{});
    var objects: [max_bound_store_slot]ObjectStoreView = undefined;
    for (db.kindViews(ObjectStoreView, &objects)) |view| {
        const prefix = (try view.storageSchema()).prefix();
        total += try countRows(&db.sqlite_db, "select (select count(*) from {s}_zova_objects) + (select count(*) from {s}_zova_chunks)", .{ prefix, prefix });
    }
    var vectors: [max_bound_store_slot]VectorStoreView = undefined;
    for (db.kindViews(VectorStoreView, &vectors)) |view| {
        const prefix = (try view.storageSchema()).prefix();
        total += try countRows(&db.sqlite_db, "select count(*) from {s}_zova_vectors v join {s}_zova_vector_collections c on c.collection_key = v.collection_key", .{ prefix, prefix });
    }
    return total;
}

fn countRows(db: *sqlite.Database, comptime sql: []const u8, args: anytype) Error!u64 {
    var stmt = try prepareSchemaSql(db, sql, args);
    defer stmt.deinit();
    if ((try stmt.step()) != .row) return error.Corrupt;
    return try sqliteI64ToU64(stmt.columnInt64(0));
}

fn verifyQuickCheck(db: *Database) Error!void {
    try verifyQuickCheckMain(&db.sqlite_db);
    var buffer: [max_set_members]wal_mode.Member = undefined;
    for (db.setMembers(&buffer)[1..]) |member| try verifyQuickCheckAttached(&db.sqlite_db, member.schema);
}

const verifyQuickCheckMain = @import("database/backup.zig").verifyQuickCheckMain;

const verifyQuickCheckAttached = @import("database/backup.zig").verifyQuickCheckAttached;

const expectQuickCheckOk = @import("database/backup.zig").expectQuickCheckOk;

/// Verify every stored object by streaming it through `ObjectReader` into a
/// fixed buffer, so memory stays bounded by the reader's scratch plus this
/// buffer whatever the object size. The reader checks the manifest shape,
/// every chunk's size and SHA-256, and the whole-object SHA-256 against the id.
fn verifyStoredObjects(db: *Database, progress: *VerifyProgress) Error!void {
    var views: [max_bound_store_slot]ObjectStoreView = undefined;
    for (db.kindViews(ObjectStoreView, &views)) |view| try verifyStoredObjectsIn(view, progress);
}

fn verifyStoredObjectsIn(view: ObjectStoreView, progress: *VerifyProgress) Error!void {
    const db = view.db;
    const schema = try view.storageSchema();
    const prefix = schema.prefix();
    var objects = try prepareSchemaSql(&db.sqlite_db, "select object_id from {s}_zova_objects order by object_id", .{prefix});
    defer objects.deinit();

    var buffer: [64 * 1024]u8 = undefined;
    while ((try objects.step()) == .row) {
        const blob = objects.columnBlob(0);
        if (blob.len != @sizeOf(ObjectId)) return error.ObjectCorrupt;

        var id: ObjectId = undefined;
        @memcpy(id[0..], blob);

        var reader = try view.objectReader(id);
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
    var views: [max_bound_store_slot]ObjectStoreView = undefined;
    for (db.kindViews(ObjectStoreView, &views)) |view| try verifyStoredChunksIn(view, progress);
}

fn verifyStoredChunksIn(view: ObjectStoreView, progress: *VerifyProgress) Error!void {
    const allocator = verify_allocator;
    const db = view.db;
    const schema = try view.storageSchema();
    const prefix = schema.prefix();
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
            var chunk = try view.getObjectChunk(allocator, hash);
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
    var views: [max_bound_store_slot]VectorStoreView = undefined;
    for (db.kindViews(VectorStoreView, &views)) |view| try verifyStoredVectorsIn(view, progress);
}

fn verifyStoredVectorsIn(view: VectorStoreView, progress: *VerifyProgress) Error!void {
    const allocator = verify_allocator;
    const db = view.db;
    const schema = try view.storageSchema();
    const prefix = schema.prefix();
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

        var vector = try view.getVector(allocator, collection_name, vector_id);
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
const replication_identity = @import("database/replication_identity.zig");
const cwal_set = @import("database/cwal_set.zig");
const drop_lost = @import("database/drop_lost.zig");
const relocate = @import("database/relocate.zig");
const store_routing = @import("database/store_routing.zig");
const replication = @import("replication.zig");
const change_tracking = @import("change_tracking.zig");
const tracking_api = @import("database/tracking.zig");
const online_index = @import("online_index.zig");
const index_build_api = @import("database/index_build.zig");
const validateCwalBoundStore = @import("database/bound_stores.zig").validateCwalBoundStore;
const validateStandbyBoundStore = @import("database/bound_stores.zig").validateStandbyBoundStore;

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
        _ = @import("database_checkpoint_tests.zig");
        _ = @import("database_read_consistency_tests.zig");
        _ = @import("database_commit_protocol_tests.zig");
        _ = @import("database_cwal_set_tests.zig");
        _ = @import("database_copy_consistency_tests.zig");
        _ = @import("database_store_list_tests.zig");
        _ = @import("database_cwal_default_tests.zig");
        _ = @import("database_footprint_tests.zig");
        _ = @import("database_cwal_strategy_tests.zig");
        _ = @import("database_nested_begin_tests.zig");
        _ = @import("database_call_beside_write_tests.zig");
        _ = @import("database_filesystem_tests.zig");
        _ = @import("database_windows_tests.zig");
        _ = @import("database_journal_mode_tests.zig");
        _ = @import("database_moved_store_tests.zig");
        _ = @import("database_drop_lost_tests.zig");
        _ = @import("database_relocate_tests.zig");
        _ = @import("database/filesystem.zig");
    }
}
