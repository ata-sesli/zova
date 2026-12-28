//! Internal CLI argument and result types with their owned-memory cleanup.

const std = @import("std");
const zova = @import("zova");
const sqlite = zova.sqlite;

pub const OutputFormat = enum {
    text,
    json,
};

pub const CommandContext = struct {
    registry: zova.ExtensionRegistry,
    /// stderr is an ANSI-capable terminal: show the rewriting progress line.
    stderr_terminal: bool = false,
};

pub const ParsedGlobalArgs = struct {
    args: []const []const u8,
    extension_paths: []const []const u8,

    pub fn deinit(self: *ParsedGlobalArgs, allocator: std.mem.Allocator) void {
        allocator.free(self.args);
        allocator.free(self.extension_paths);
    }
};

/// `store` is the `--store` name (#299), or null when none was given: the
/// command then reads the store `default`.
pub const BoundedCommandArgs = struct {
    format: OutputFormat,
    limit: usize,
    path: []const u8,
    id: ?[]const u8,
    store: ?[]const u8 = null,
};

pub const GraphNodeCommandArgs = struct {
    format: OutputFormat,
    store: ?[]const u8 = null,
    path: []const u8,
    graph_name: []const u8,
    node_id: []const u8,
};

pub const GraphNeighborsCommandArgs = struct {
    format: OutputFormat,
    store: ?[]const u8 = null,
    limit: usize,
    path: []const u8,
    graph_name: []const u8,
    node_id: []const u8,
    incoming: bool,
    edge_type: ?[]const u8,
};

pub const GraphWalkCommandArgs = struct {
    format: OutputFormat,
    store: ?[]const u8 = null,
    limit: usize,
    max_depth: u32,
    path: []const u8,
    graph_name: []const u8,
    node_id: []const u8,
    edge_type: ?[]const u8,
};

pub const SalvageCommandArgs = struct {
    format: OutputFormat,
    limit: usize,
    dry_run: bool,
    source_path: []const u8,
    destination_path: ?[]const u8,
};

pub const OperationalCommandArgs = struct {
    format: OutputFormat,
    verify: bool,
    progress: bool = false,
    store_files: bool = false,
    source_path: []const u8,
    destination_path: []const u8,
};

pub const SplitRole = enum {
    objects,
    vectors,
    graphs,
};

pub const SplitCommandArgs = struct {
    format: OutputFormat,
    role: SplitRole,
    main_path: []const u8,
    store_path: []const u8,
    /// The `--name` of the new store (#299), `default` when none was given.
    name: []const u8 = "default",
};

pub const DropLostStoresArgs = struct {
    format: OutputFormat,
    main_path: []const u8,
    confirmed: bool,
    stores: []const zova.LostStore,
    /// `--relocate <kind>-store:<name>=<path>`.
    moves: []const zova.StoreMove,
    /// `--commit-prepared <id>` and `--abort-prepared <id>`.
    prepared: []const zova.PreparedChoice,
};

pub const RelocateStoresArgs = struct {
    format: OutputFormat,
    main_path: []const u8,
    /// The moves as given, `<kind>-store:<name>=<path>` each. They follow the
    /// main path in the arguments, with `--json` anywhere between them.
    moves: []const []const u8,
};

pub const ObjectStoreAction = enum {
    create,
    bind,
    info,
    unbind,
};

pub const ExtensionAction = enum {
    upgrade,
    rebuild,
    list,
    info,
    check,
    drop,
    install,
    trust,
    untrust,
    trusted,
    scaffold,
    build,
    pack,
    verify,
};

pub const ObjectStoreCommandArgs = struct {
    format: OutputFormat,
    action: ObjectStoreAction,
    main_path: ?[]const u8,
    store_path: ?[]const u8,
    /// The `--name` of the store (#299), or null when none was given: bind
    /// and unbind then act on the store `default`, and info lists every
    /// store of the kind.
    name: ?[]const u8 = null,
};

pub const ExtensionCommandArgs = struct {
    format: OutputFormat,
    action: ExtensionAction,
    path: ?[]const u8,
    name: ?[]const u8,
    version: ?[]const u8 = null,
    out_path: ?[]const u8 = null,
    smoke: bool = false,
};

pub const BoundedCommandParseError = error{
    DuplicateJson,
    DuplicateLimit,
    MissingLimitValue,
    InvalidLimit,
    UnknownFlag,
    MissingPath,
    MissingId,
    ExtraArgs,
    DuplicateStoreName,
    MissingStoreName,
    InvalidStoreName,
};

pub const GraphCommandParseError = error{
    DuplicateJson,
    DuplicateLimit,
    DuplicateIncoming,
    DuplicateEdgeType,
    DuplicateMaxDepth,
    MissingLimitValue,
    MissingEdgeTypeValue,
    MissingMaxDepthValue,
    InvalidLimit,
    InvalidMaxDepth,
    UnknownFlag,
    MissingPath,
    MissingGraph,
    MissingNode,
    ExtraArgs,
    DuplicateStoreName,
    MissingStoreName,
    InvalidStoreName,
};

pub const SalvageCommandParseError = error{
    DuplicateJson,
    DuplicateDryRun,
    DuplicateLimit,
    MissingLimitValue,
    InvalidLimit,
    UnknownFlag,
    MissingSource,
    MissingDestination,
    DestinationNotAllowed,
    ExtraArgs,
};

pub const ObjectStoreCommandParseError = error{
    MissingAction,
    UnknownAction,
    DuplicateJson,
    UnknownFlag,
    MissingMainPath,
    MissingStorePath,
    ExtraArgs,
    DuplicateStoreName,
    MissingStoreName,
    InvalidStoreName,
    NameNotAllowed,
};

pub const ExtensionCommandParseError = error{
    MissingAction,
    UnknownAction,
    DuplicateJson,
    DuplicateName,
    DuplicateVersion,
    DuplicateOut,
    DuplicateSmoke,
    UnknownFlag,
    MissingFlagValue,
    MissingPath,
    MissingName,
    MissingVersion,
    MissingOut,
    InvalidName,
    ExtraArgs,
};

pub const SplitCommandParseError = error{
    MissingRole,
    DuplicateRole,
    DuplicateJson,
    UnknownFlag,
    MissingMainPath,
    MissingStorePath,
    SamePath,
    ExtraArgs,
    DuplicateStoreName,
    MissingStoreName,
    InvalidStoreName,
};

pub const DropLostStoresParseError = error{
    DuplicateJson,
    DuplicateConfirm,
    UnknownFlag,
    MissingMainPath,
    MissingStore,
    MissingRelocation,
    MissingPreparedId,
    OutOfMemory,
};

pub const RelocateStoresParseError = error{
    DuplicateJson,
    UnknownFlag,
    MissingMainPath,
    MissingMove,
};

pub const ReplicationSummary = union(enum) {
    source: zova.Database.ReplicationStatus,
    standby: zova.replication.Positions,
};

pub const DatabaseSummary = struct {
    format_version: []u8,
    database_bytes: u64,
    wal_bytes: u64,
    page_count: u64,
    page_size: u64,
    freelist_count: u64,
    object_count: u64,
    object_logical_bytes: u64,
    chunk_count: u64,
    manifest_count: u64,
    loose_chunk_count: u64,
    chunk_bytes: u64,
    vector_collection_count: u64,
    vector_count: u64,
    kv_entry_count: u64,
    kv_key_bytes: u64,
    kv_value_bytes: u64,
    kv_allocated_bytes: u64,
    user_table_count: u64,
    private_table_count: u64,
    /// Whether the set uses the cross-file commit protocol, by the name
    /// `zova info` prints.
    commit_protocol: enum { cwal, plain_wal } = .plain_wal,
    /// What a raw probe read of the main file's commit protocol (`zova
    /// doctor`); null when not probed.
    protocol: ?zova.CommitProtocolProbe = null,
    /// A replication source's status or a standby's positions; null on a
    /// set without replication.
    replication: ?ReplicationSummary = null,
    /// Prepared transactions outstanding on the set (#407), read from its
    /// sidecars: how many, and the first of them.
    prepared_count: usize = 0,
    prepared: [8]PreparedEntry = undefined,
    /// Temp sidecars of prepares that failed before they became durable
    /// (#410), removed by the next opener that has the set alone.
    prepared_retired: usize = 0,
    /// Every bound store, in slot order (#299); `zova info` fills it.
    stores: zova.StoreList = .{},

    /// One outstanding prepared transaction: its id, whether this
    /// installation prepared it, and the outcome recorded for it, if any
    /// (`unknown`: in doubt; recorded: resolved, released at the next
    /// writer open).
    pub const PreparedEntry = struct { xid: [16]u8, installed: bool, outcome: zova.PreparedOutcome };

    pub fn preparedListed(self: *const DatabaseSummary) []const PreparedEntry {
        return self.prepared[0..@min(self.prepared_count, self.prepared.len)];
    }

    pub fn deinit(self: *DatabaseSummary, allocator: std.mem.Allocator) void {
        allocator.free(self.format_version);
        self.stores.deinit(allocator);
    }
};

const DiagnosticStats = struct {
    extensions: u64 = 0,
    objects: u64 = 0,
    chunks: u64 = 0,
    object_logical_bytes: u64 = 0,
    object_physical_chunk_bytes: u64 = 0,
    object_referenced_chunk_bytes: u64 = 0,
    fastcdc_manifest_rows: u64 = 0,
    fixed_1m_manifest_rows: u64 = 0,
    fastcdc_chunk_rows: u64 = 0,
    fixed_1m_chunk_rows: u64 = 0,
    object_deduplicated_bytes: u64 = 0,
    vectors: u64 = 0,
    loose_chunks: u64 = 0,
    graphs: u64 = 0,
    graph_nodes: u64 = 0,
    graph_edges: u64 = 0,
};

pub const StatsSummary = struct {
    database: DatabaseSummary,
    object_size_min: u64,
    object_size_max: u64,
    object_size_avg: f64,
    object_chunk_count_min: u64,
    object_chunk_count_max: u64,
    object_chunk_count_avg: f64,
    chunk_size_min: u64,
    chunk_size_max: u64,
    chunk_size_avg: f64,
    loose_chunk_bytes: u64,
    deduped_bytes_saved: u64,
    vector_collections: []VectorCollectionStats,
    top_objects: []TopObjectStats,
    top_objects_truncated: bool,
    top_chunks: []TopChunkStats,
    top_chunks_truncated: bool,

    pub fn deinit(self: *StatsSummary, allocator: std.mem.Allocator) void {
        self.database.deinit(allocator);
        for (self.vector_collections) |*item| item.deinit(allocator);
        allocator.free(self.vector_collections);
        for (self.top_objects) |*item| item.deinit(allocator);
        allocator.free(self.top_objects);
        for (self.top_chunks) |*item| item.deinit(allocator);
        allocator.free(self.top_chunks);
    }
};

pub const VectorCollectionStats = struct {
    /// The bound vector store holding the collection, or null for main.
    store: ?[]u8 = null,
    name: []u8,
    dimensions: u64,
    metric: []u8,
    vector_count: u64,
    stored_bytes: u64,

    pub fn deinit(self: *VectorCollectionStats, allocator: std.mem.Allocator) void {
        if (self.store) |value| allocator.free(value);
        allocator.free(self.name);
        allocator.free(self.metric);
    }
};

pub const TopObjectStats = struct {
    id_hex: []u8,
    size_bytes: u64,
    chunk_count: u64,
    chunker: []u8,

    pub fn deinit(self: *TopObjectStats, allocator: std.mem.Allocator) void {
        allocator.free(self.id_hex);
        allocator.free(self.chunker);
    }
};

pub const TopChunkStats = struct {
    id_hex: []u8,
    size_bytes: u64,
    reference_count: u64,
    loose: bool,

    pub fn deinit(self: *TopChunkStats, allocator: std.mem.Allocator) void {
        allocator.free(self.id_hex);
    }
};

pub const NumericStats = struct {
    min: u64,
    max: u64,
    avg: f64,
};

pub const ObjectList = struct {
    items: []TopObjectStats,
    truncated: bool,

    pub fn deinit(self: *ObjectList, allocator: std.mem.Allocator) void {
        for (self.items) |*item| item.deinit(allocator);
        allocator.free(self.items);
    }
};

pub const ObjectDetail = struct {
    id_hex: []u8,
    size_bytes: u64,
    chunk_count: u64,
    chunker: []u8,
    manifest: []ManifestRow,
    manifest_truncated: bool,

    pub fn deinit(self: *ObjectDetail, allocator: std.mem.Allocator) void {
        allocator.free(self.id_hex);
        allocator.free(self.chunker);
        for (self.manifest) |*item| item.deinit(allocator);
        allocator.free(self.manifest);
    }
};

pub const ManifestRow = struct {
    index: u64,
    chunk_hash_hex: []u8,
    offset: u64,
    size_bytes: u64,

    pub fn deinit(self: *ManifestRow, allocator: std.mem.Allocator) void {
        allocator.free(self.chunk_hash_hex);
    }
};

pub const ChunkList = struct {
    items: []TopChunkStats,
    truncated: bool,

    pub fn deinit(self: *ChunkList, allocator: std.mem.Allocator) void {
        for (self.items) |*item| item.deinit(allocator);
        allocator.free(self.items);
    }
};

pub const ChunkDetail = struct {
    id_hex: []u8,
    size_bytes: u64,
    reference_count: u64,
    loose: bool,
    references: []ChunkReference,
    references_truncated: bool,

    pub fn deinit(self: *ChunkDetail, allocator: std.mem.Allocator) void {
        allocator.free(self.id_hex);
        for (self.references) |*item| item.deinit(allocator);
        allocator.free(self.references);
    }
};

pub const ChunkReference = struct {
    object_id_hex: []u8,
    chunk_index: u64,
    offset: u64,
    size_bytes: u64,

    pub fn deinit(self: *ChunkReference, allocator: std.mem.Allocator) void {
        allocator.free(self.object_id_hex);
    }
};

pub const VectorCollectionListSummary = struct {
    items: []VectorCollectionStats,
    truncated: bool,

    pub fn deinit(self: *VectorCollectionListSummary, allocator: std.mem.Allocator) void {
        for (self.items) |*item| item.deinit(allocator);
        allocator.free(self.items);
    }
};

pub const VectorCollectionDetail = struct {
    name: []u8,
    dimensions: u64,
    metric: []u8,
    vector_count: u64,
    stored_bytes: u64,
    vector_ids: [][]u8,
    vector_ids_truncated: bool,

    pub fn deinit(self: *VectorCollectionDetail, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.metric);
        for (self.vector_ids) |id| allocator.free(id);
        allocator.free(self.vector_ids);
    }
};

pub const TableList = struct {
    user_count: u64,
    private_count: u64,
    user_tables: [][]u8,
    private_tables: [][]u8,
    user_tables_truncated: bool,
    private_tables_truncated: bool,

    pub fn deinit(self: *TableList, allocator: std.mem.Allocator) void {
        for (self.user_tables) |name| allocator.free(name);
        allocator.free(self.user_tables);
        for (self.private_tables) |name| allocator.free(name);
        allocator.free(self.private_tables);
    }
};

pub const DiagnosticIssueCounts = struct {
    sqlite: u64 = 0,
    bound_store: u64 = 0,
    extension: u64 = 0,
    object: u64 = 0,
    chunk: u64 = 0,
    vector: u64 = 0,
    graph: u64 = 0,
};

pub const DiagnosticSeverityCounts = struct {
    info: u64 = 0,
    warning: u64 = 0,
    errors: u64 = 0,
    fatal: u64 = 0,
};

pub const DiagnosticIssueArea = enum {
    sqlite,
    bound_store,
    extension,
    object,
    chunk,
    vector,
    graph,
};

pub const DiagnosticIssue = struct {
    area: DiagnosticIssueArea,
    kind: []u8,
    severity: []const u8 = "error",
    detail: []u8,
    /// The bound store the issue is in, for object, chunk, vector, graph and
    /// bound-store issues; null for main's own tables and the whole set.
    store: ?[]u8 = null,
    object_id_hex: ?[]u8 = null,
    chunk_hash_hex: ?[]u8 = null,
    collection_name: ?[]u8 = null,
    vector_id: ?[]u8 = null,
    graph_name: ?[]u8 = null,
    node_id: ?[]u8 = null,
    edge_type: ?[]u8 = null,

    pub fn deinit(self: *DiagnosticIssue, allocator: std.mem.Allocator) void {
        allocator.free(self.kind);
        allocator.free(self.detail);
        if (self.store) |value| allocator.free(value);
        if (self.object_id_hex) |value| allocator.free(value);
        if (self.chunk_hash_hex) |value| allocator.free(value);
        if (self.collection_name) |value| allocator.free(value);
        if (self.vector_id) |value| allocator.free(value);
        if (self.graph_name) |value| allocator.free(value);
        if (self.node_id) |value| allocator.free(value);
        if (self.edge_type) |value| allocator.free(value);
    }
};

pub const DiagnosticReport = struct {
    stats: DiagnosticStats = .{},
    issue_count: u64 = 0,
    issue_counts: DiagnosticIssueCounts = .{},
    severity_counts: DiagnosticSeverityCounts = .{},
    issues: []DiagnosticIssue = &.{},
    issues_truncated: bool = false,
    issue_limit: usize = 10,
    /// `check --deep` and `doctor` read everything in one transaction.
    one_moment: bool = true,
    missing_object_store: bool = false,
    missing_vector_store: bool = false,
    missing_graph_store: bool = false,
    /// The set's CWAL state, on a set in CWAL mode.
    commit_protocol: ?zova.Database.CwalState = null,
    /// Warnings, not issues: in a set without the cross-file commit
    /// protocol, a store whose epoch differs from main's binding row. Each
    /// is counted in `severity_counts.warning`; elsewhere the mismatch is an
    /// issue.
    epoch_mismatch_warnings: EpochMismatchWarnings = .{},
    /// CHECK constraints of ordinary tables (#526), which `check --deep` and
    /// `doctor` evaluate; null where they were not evaluated. A violated one
    /// is an issue; one not verified makes the check incomplete, never ok.
    check_constraints: ?CheckConstraintCounts = null,
    /// Warnings, not issues: the CHECK constraints that were not verified,
    /// at most `issue_limit` of them. Each is counted in
    /// `severity_counts.warning`.
    check_constraint_warnings: []CheckConstraintWarning = &.{},
    /// Warnings, not issues: the tables whose indexes `check --deep` could
    /// not compare with their rows, because an index uses a function that
    /// only the application has (#802). Each is counted in
    /// `severity_counts.warning`.
    index_warnings: []CheckConstraintWarning = &.{},

    pub const EpochMismatchWarnings = struct {
        object: bool = false,
        vector: bool = false,
        graph: bool = false,

        pub fn any(self: EpochMismatchWarnings) bool {
            return self.object or self.vector or self.graph;
        }
    };

    pub const CheckConstraintCounts = struct {
        verified: u64 = 0,
        not_verified: u64 = 0,
    };

    pub const CheckConstraintWarning = struct {
        /// The bound store of the table, or null for main.
        store: ?[]u8,
        detail: []u8,

        pub fn deinit(self: *CheckConstraintWarning, allocator: std.mem.Allocator) void {
            if (self.store) |value| allocator.free(value);
            allocator.free(self.detail);
        }
    };

    /// Whether a CHECK constraint was not verified: the check is then
    /// incomplete, and must not report ok.
    pub fn checkConstraintsIncomplete(self: *const DiagnosticReport) bool {
        const counts = self.check_constraints orelse return false;
        return counts.not_verified != 0;
    }

    pub fn deinit(self: *DiagnosticReport, allocator: std.mem.Allocator) void {
        for (self.issues) |*issue| issue.deinit(allocator);
        allocator.free(self.issues);
        for (self.check_constraint_warnings) |*warning| warning.deinit(allocator);
        allocator.free(self.check_constraint_warnings);
        for (self.index_warnings) |*warning| warning.deinit(allocator);
        allocator.free(self.index_warnings);
    }
};

pub const SalvageRecoverability = enum {
    recoverable,
    partially_recoverable,
    not_recoverable,
    unknown,
};

pub const SalvageCounts = struct {
    user_tables: u64 = 0,
    user_schema_objects: u64 = 0,
    user_rows: u64 = 0,
    extensions: u64 = 0,
    extension_private_objects: u64 = 0,
    extension_documents: u64 = 0,
    kv_entries: u64 = 0,
    graphs: u64 = 0,
    graph_nodes: u64 = 0,
    graph_edges: u64 = 0,
    objects: u64 = 0,
    chunks: u64 = 0,
    loose_chunks: u64 = 0,
    vector_collections: u64 = 0,
    vectors: u64 = 0,
};

pub const SalvagePlan = struct {
    report: DiagnosticReport,
    recoverability: SalvageRecoverability,
    recoverable: SalvageCounts,
    skipped: SalvageCounts,
    /// The bound stores whose files hold application tables, indexes, views
    /// or triggers (#574), with what salvage copies (or, in a dry run,
    /// would copy) and skips of them. Owned.
    store_user_sql: []StoreUserSql = &.{},
    /// What the source has and salvage leaves out on purpose (#712).
    left_out: std.EnumSet(SalvageLeftOut) = .empty,
    findings: SalvageFindings = .{},
    /// Everything salvage read of the source is of one moment (#848).
    one_moment: bool = true,

    pub fn deinit(self: *SalvagePlan, allocator: std.mem.Allocator) void {
        self.report.deinit(allocator);
        freeStoreUserSql(allocator, self.store_user_sql);
        self.store_user_sql = &.{};
        self.findings.deinit(allocator);
    }
};

/// What a salvage report names one by one (#712). Owned.
pub const SalvageFindings = struct {
    /// Application tables that lost rows, and tables, indexes, views and
    /// triggers that could not be created.
    lost_user_sql: std.ArrayList(SalvageFinding) = .empty,
    /// Tables with rows whose foreign key finds no row in the copy.
    foreign_key_violations: std.ArrayList(SalvageFinding) = .empty,
    unfinished_indexes: std.ArrayList(UnfinishedIndex) = .empty,
    /// The stores that main lists and that have no file (#630).
    missing_stores: std.ArrayList(MissingStore) = .empty,

    pub const UnfinishedIndex = struct { name: []u8, sql: []u8 };
    pub const MissingStore = struct { kind: zova.StoreKind, name: []u8, path: []u8 };

    pub fn add(
        self: *SalvageFindings,
        allocator: std.mem.Allocator,
        comptime list: enum { lost_user_sql, foreign_key_violations },
        store: ?[]const u8,
        kind: []const u8,
        name: []const u8,
        count: ?u64,
    ) !void {
        const owned_store = if (store) |value| try allocator.dupe(u8, value) else null;
        errdefer if (owned_store) |value| allocator.free(value);
        const owned_name = try allocator.dupe(u8, name);
        errdefer allocator.free(owned_name);
        try @field(self, @tagName(list)).append(allocator, .{ .store = owned_store, .kind = kind, .name = owned_name, .count = count });
    }

    pub fn deinit(self: *SalvageFindings, allocator: std.mem.Allocator) void {
        for ([_]*std.ArrayList(SalvageFinding){ &self.lost_user_sql, &self.foreign_key_violations }) |list| {
            for (list.items) |item| {
                if (item.store) |store| allocator.free(store);
                allocator.free(item.name);
            }
            list.deinit(allocator);
        }
        for (self.unfinished_indexes.items) |index| {
            allocator.free(index.name);
            allocator.free(index.sql);
        }
        self.unfinished_indexes.deinit(allocator);
        for (self.missing_stores.items) |store| {
            allocator.free(store.name);
            allocator.free(store.path);
        }
        self.missing_stores.deinit(allocator);
        self.* = .{};
    }
};

pub const SalvageFinding = struct {
    /// `<kind>:<name>` of the bound store whose file it is in, null for main.
    store: ?[]u8,
    /// `table`, `index`, `view` or `trigger`.
    kind: []const u8,
    name: []u8,
    /// Lost rows, or foreign keys that find no row. Null for what has no
    /// rows and for a table whose rows could not be counted.
    count: ?u64,
};

/// Healthy state that a salvaged database starts without (#712). It is
/// reported, and does not make the source partially recoverable.
pub const SalvageLeftOut = enum {
    replication,
    change_tracking,
    unfinished_index_builds,
    planner_statistics,
    application_id,
    objects_on_private_tables,
    page_size,
    encoding,

    pub fn detail(self: SalvageLeftOut) []const u8 {
        return switch (self) {
            .replication => "the replication history and its settings; enable replication again and create new standbys",
            .change_tracking => "tracked tables' histories and consumers; track the tables again",
            .unfinished_index_builds => "online index builds that had not finished; build the indexes again",
            .planner_statistics => "the query planner's statistics; run analyze",
            .application_id => "the application_id of a file",
            .objects_on_private_tables => "application indexes and triggers on Zova's own tables",
            .page_size => "the page_size of a store file",
            .encoding => "the text encoding; the salvaged database uses UTF-8",
        };
    }
};

/// Application SQL objects in one bound store's file (#574). In a dry run the
/// `copied_` counts are what salvage would copy.
pub const StoreUserSql = struct {
    kind: zova.StoreKind,
    name: []u8,
    counts: UserSqlCopyResult,
};

pub fn freeStoreUserSql(allocator: std.mem.Allocator, stores: []StoreUserSql) void {
    for (stores) |store| allocator.free(store.name);
    allocator.free(stores);
}

pub const SalvageExecutionResult = struct {
    plan: SalvagePlan,
    copied: SalvageCounts,
    destination_verified: bool,

    pub fn deinit(self: *SalvageExecutionResult, allocator: std.mem.Allocator) void {
        self.plan.deinit(allocator);
    }
};

pub const UserSqlCopyResult = struct {
    copied_tables: u64 = 0,
    skipped_tables: u64 = 0,
    copied_schema_objects: u64 = 0,
    skipped_schema_objects: u64 = 0,
    copied_rows: u64 = 0,
    skipped_rows: u64 = 0,
    /// The file's `user_version`, which salvage keeps (#712).
    user_version: i64 = 0,
};

pub const UserSqlRowCopyResult = struct {
    copied_rows: u64 = 0,
    skipped_rows: u64 = 0,
};
