//! Read-only inspection commands and their data loading.

const std = @import("std");
const zova = @import("zova");

const ChunkDetail = @import("types.zig").ChunkDetail;
const ChunkList = @import("types.zig").ChunkList;
const ChunkReference = @import("types.zig").ChunkReference;
const CommandContext = @import("types.zig").CommandContext;
const DatabaseSummary = @import("types.zig").DatabaseSummary;
const ReplicationSummary = @import("types.zig").ReplicationSummary;
const beginInspectionRead = @import("common.zig").beginInspectionRead;
const betweenReads = @import("common.zig").betweenReads;
const endInspectionRead = @import("common.zig").endInspectionRead;
const ExitCode = @import("common.zig").ExitCode;
const ManifestRow = @import("types.zig").ManifestRow;
const NumericStats = @import("types.zig").NumericStats;
const ObjectDetail = @import("types.zig").ObjectDetail;
const ObjectList = @import("types.zig").ObjectList;
const OutputFormat = @import("types.zig").OutputFormat;
const StatsSummary = @import("types.zig").StatsSummary;
const TableList = @import("types.zig").TableList;
const TopChunkStats = @import("types.zig").TopChunkStats;
const TopObjectStats = @import("types.zig").TopObjectStats;
const VectorCollectionDetail = @import("types.zig").VectorCollectionDetail;
const VectorCollectionListSummary = @import("types.zig").VectorCollectionListSummary;
const VectorCollectionStats = @import("types.zig").VectorCollectionStats;
const boundedCommandErrorFormat = @import("parse.zig").boundedCommandErrorFormat;
const boundedCommandUsageMessage = @import("parse.zig").boundedCommandUsageMessage;
const default_list_limit = @import("common.zig").default_list_limit;
const StorePlace = @import("common.zig").StorePlace;
const namedStorePlace = @import("common.zig").namedStorePlace;
const storePlaces = @import("common.zig").storePlaces;
const fileSize = @import("common.zig").fileSize;
const fileSizeWithSuffix = @import("common.zig").fileSizeWithSuffix;
const graphCommandErrorFormat = @import("parse.zig").graphCommandErrorFormat;
const graphCommandUsageMessage = @import("parse.zig").graphCommandUsageMessage;
const graphInspectErrorFormat = @import("render.zig").graphInspectErrorFormat;
const inspectErrorFormat = @import("render.zig").inspectErrorFormat;
const isValidCliVectorName = @import("common.zig").isValidCliVectorName;
const lowerHexAlloc = @import("common.zig").lowerHexAlloc;
const max_list_limit = @import("common.zig").max_list_limit;
const openInspectionDatabase = @import("common.zig").openInspectionDatabase;
const openReportedDatabase = @import("common.zig").openReportedDatabase;
const usesCwal = @import("common.zig").usesCwal;
const openErrorFormat = @import("render.zig").openErrorFormat;
const parseBoundedCommandArgs = @import("parse.zig").parseBoundedCommandArgs;
const parseGraphNeighborsCommandArgs = @import("parse.zig").parseGraphNeighborsCommandArgs;
const parseGraphNodeCommandArgs = @import("parse.zig").parseGraphNodeCommandArgs;
const parseGraphWalkCommandArgs = @import("parse.zig").parseGraphWalkCommandArgs;
const parseHex32 = @import("parse.zig").parseHex32;
const parseLimit = @import("parse.zig").parseLimit;
const scalarTextAlloc = @import("common.zig").scalarTextAlloc;
const scalarU64 = @import("common.zig").scalarU64;
const usageErrorFormat = @import("render.zig").usageErrorFormat;
const vectorInspectErrorFormat = @import("render.zig").vectorInspectErrorFormat;
const writeJsonErrorWithKind = @import("render.zig").writeJsonErrorWithKind;
const writeChunkJson = @import("inspect_render.zig").writeChunkJson;
const writeChunkText = @import("inspect_render.zig").writeChunkText;
const writeChunksJson = @import("inspect_render.zig").writeChunksJson;
const writeChunksText = @import("inspect_render.zig").writeChunksText;
const writeGraphJson = @import("inspect_render.zig").writeGraphJson;
const writeGraphNeighborsJson = @import("inspect_render.zig").writeGraphNeighborsJson;
const writeGraphNeighborsText = @import("inspect_render.zig").writeGraphNeighborsText;
const writeGraphNodeJson = @import("inspect_render.zig").writeGraphNodeJson;
const writeGraphNodeText = @import("inspect_render.zig").writeGraphNodeText;
const writeGraphText = @import("inspect_render.zig").writeGraphText;
const writeGraphWalkJson = @import("inspect_render.zig").writeGraphWalkJson;
const writeGraphWalkText = @import("inspect_render.zig").writeGraphWalkText;
const writeGraphsJson = @import("inspect_render.zig").writeGraphsJson;
const writeGraphsText = @import("inspect_render.zig").writeGraphsText;
const writeInfoJson = @import("inspect_render.zig").writeInfoJson;
const writeInfoText = @import("inspect_render.zig").writeInfoText;
const writeObjectJson = @import("inspect_render.zig").writeObjectJson;
const writeObjectText = @import("inspect_render.zig").writeObjectText;
const writeObjectsJson = @import("inspect_render.zig").writeObjectsJson;
const writeObjectsText = @import("inspect_render.zig").writeObjectsText;
const writeStatsJson = @import("inspect_render.zig").writeStatsJson;
const writeStatsText = @import("inspect_render.zig").writeStatsText;
const writeTablesJson = @import("inspect_render.zig").writeTablesJson;
const writeTablesText = @import("inspect_render.zig").writeTablesText;
const writeVectorCollectionJson = @import("inspect_render.zig").writeVectorCollectionJson;
const writeVectorCollectionText = @import("inspect_render.zig").writeVectorCollectionText;
const writeVectorsJson = @import("inspect_render.zig").writeVectorsJson;
const writeVectorsText = @import("inspect_render.zig").writeVectorsText;

pub fn infoCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    var format: OutputFormat = .text;
    var path_arg: ?[]const u8 = null;

    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            if (format == .json) return usageErrorFormat(stderr, "info", format, "duplicate --json");
            format = .json;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return usageErrorFormat(stderr, "info", format, "unknown flag");
        } else if (path_arg == null) {
            path_arg = arg;
        } else {
            return usageErrorFormat(stderr, "info", format, "info accepts only [--json] <file.zova>");
        }
    }

    const raw_path = path_arg orelse return usageErrorFormat(stderr, "info", format, "info requires <file.zova>");
    const path = try allocator.dupeSentinel(u8, raw_path, 0);
    defer allocator.free(path);

    // Probed before the open, as `zova doctor` does, so the probe sees the
    // files as the open found them.
    const protocol = zova.classifyCommitProtocol(path) catch null;

    var db = openReportedDatabase(ctx, path, protocol) catch |err| return openErrorFormat(stderr, "info", format, err);
    defer db.deinit();

    // One read for all numbers: they are those of one commit.
    var summary = load: {
        const inspection_read = try beginInspectionRead(&db);
        defer endInspectionRead(&db, inspection_read);
        var loaded = try loadDatabaseSummary(allocator, &db, path);
        errdefer loaded.deinit(allocator);
        loaded.protocol = protocol;
        loaded.stores = try db.listStoresWithoutEpochs(allocator);
        break :load loaded;
    };
    defer summary.deinit(allocator);

    switch (format) {
        .text => try writeInfoText(stdout, raw_path, summary),
        .json => try writeInfoJson(stdout, summary),
    }
    return ExitCode.ok;
}

pub fn statsCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    var format: OutputFormat = .text;
    var limit: usize = default_list_limit;
    var saw_limit = false;
    var path_arg: ?[]const u8 = null;

    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--json")) {
            if (format == .json) return usageErrorFormat(stderr, "stats", format, "duplicate --json");
            format = .json;
        } else if (std.mem.eql(u8, arg, "--limit")) {
            if (saw_limit) return usageErrorFormat(stderr, "stats", format, "duplicate --limit");
            saw_limit = true;
            index += 1;
            if (index >= args.len) return usageErrorFormat(stderr, "stats", format, "--limit requires a value");
            limit = parseLimit(args[index], max_list_limit) catch return usageErrorFormat(stderr, "stats", format, "invalid --limit");
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return usageErrorFormat(stderr, "stats", format, "unknown flag");
        } else if (path_arg == null) {
            path_arg = arg;
        } else {
            return usageErrorFormat(stderr, "stats", format, "stats accepts only [--json] [--limit <n>] <file.zova>");
        }
    }

    const raw_path = path_arg orelse return usageErrorFormat(stderr, "stats", format, "stats requires <file.zova>");
    const path = try allocator.dupeSentinel(u8, raw_path, 0);
    defer allocator.free(path);

    var db = openInspectionDatabase(ctx, path) catch |err| return openErrorFormat(stderr, "stats", format, err);
    defer db.deinit();

    // One read for all numbers: they are those of one commit.
    var summary = load: {
        const inspection_read = try beginInspectionRead(&db);
        defer endInspectionRead(&db, inspection_read);
        break :load try loadStatsSummary(allocator, &db, path, limit);
    };
    defer summary.deinit(allocator);

    switch (format) {
        .text => try writeStatsText(stdout, raw_path, limit, summary),
        .json => try writeStatsJson(stdout, limit, summary),
    }
    return ExitCode.ok;
}

pub fn objectsCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseBoundedCommandArgs(args, false) catch |err| return usageErrorFormat(stderr, "objects", boundedCommandErrorFormat(args), boundedCommandUsageMessage("objects", err));
    const path = try allocator.dupeSentinel(u8, parsed.path, 0);
    defer allocator.free(path);

    var db = openInspectionDatabase(ctx, path) catch |err| return openErrorFormat(stderr, "objects", parsed.format, err);
    defer db.deinit();
    const place = namedStorePlace(zova.ObjectStoreView, &db, parsed.store) catch |err| return storeErrorFormat(stderr, "objects", parsed.format, .object, parsed.store, err);

    var list = try loadObjectList(allocator, &db, place.prefix(), parsed.limit);
    defer list.deinit(allocator);

    switch (parsed.format) {
        .text => try writeObjectsText(stdout, parsed.path, parsed.limit, list),
        .json => try writeObjectsJson(stdout, parsed.limit, list),
    }
    return ExitCode.ok;
}

pub fn objectCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseBoundedCommandArgs(args, true) catch |err| return usageErrorFormat(stderr, "object", boundedCommandErrorFormat(args), boundedCommandUsageMessage("object", err));
    const id_text = parsed.id orelse return usageErrorFormat(stderr, "object", parsed.format, "object requires <file.zova> <object-id>");
    const id = parseHex32(id_text) catch return usageErrorFormat(stderr, "object", parsed.format, "object id must be 64 hex characters");
    const path = try allocator.dupeSentinel(u8, parsed.path, 0);
    defer allocator.free(path);

    var db = openInspectionDatabase(ctx, path) catch |err| return openErrorFormat(stderr, "object", parsed.format, err);
    defer db.deinit();
    const place = namedStorePlace(zova.ObjectStoreView, &db, parsed.store) catch |err| return storeErrorFormat(stderr, "object", parsed.format, .object, parsed.store, err);

    var detail = loadObjectDetail(allocator, &db, place.prefix(), id, parsed.limit) catch |err| return inspectErrorFormat(stderr, "object", parsed.format, err);
    defer detail.deinit(allocator);

    switch (parsed.format) {
        .text => try writeObjectText(stdout, parsed.path, parsed.limit, detail),
        .json => try writeObjectJson(stdout, parsed.limit, detail),
    }
    return ExitCode.ok;
}

pub fn chunksCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseBoundedCommandArgs(args, false) catch |err| return usageErrorFormat(stderr, "chunks", boundedCommandErrorFormat(args), boundedCommandUsageMessage("chunks", err));
    const path = try allocator.dupeSentinel(u8, parsed.path, 0);
    defer allocator.free(path);

    var db = openInspectionDatabase(ctx, path) catch |err| return openErrorFormat(stderr, "chunks", parsed.format, err);
    defer db.deinit();
    const place = namedStorePlace(zova.ObjectStoreView, &db, parsed.store) catch |err| return storeErrorFormat(stderr, "chunks", parsed.format, .object, parsed.store, err);

    var list = try loadChunkList(allocator, &db, place.prefix(), parsed.limit);
    defer list.deinit(allocator);

    switch (parsed.format) {
        .text => try writeChunksText(stdout, parsed.path, parsed.limit, list),
        .json => try writeChunksJson(stdout, parsed.limit, list),
    }
    return ExitCode.ok;
}

pub fn chunkCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseBoundedCommandArgs(args, true) catch |err| return usageErrorFormat(stderr, "chunk", boundedCommandErrorFormat(args), boundedCommandUsageMessage("chunk", err));
    const id_text = parsed.id orelse return usageErrorFormat(stderr, "chunk", parsed.format, "chunk requires <file.zova> <chunk-id>");
    const id = parseHex32(id_text) catch return usageErrorFormat(stderr, "chunk", parsed.format, "chunk id must be 64 hex characters");
    const path = try allocator.dupeSentinel(u8, parsed.path, 0);
    defer allocator.free(path);

    var db = openInspectionDatabase(ctx, path) catch |err| return openErrorFormat(stderr, "chunk", parsed.format, err);
    defer db.deinit();
    const place = namedStorePlace(zova.ObjectStoreView, &db, parsed.store) catch |err| return storeErrorFormat(stderr, "chunk", parsed.format, .object, parsed.store, err);

    var detail = loadChunkDetail(allocator, &db, place.prefix(), id, parsed.limit) catch |err| return inspectErrorFormat(stderr, "chunk", parsed.format, err);
    defer detail.deinit(allocator);

    switch (parsed.format) {
        .text => try writeChunkText(stdout, parsed.path, parsed.limit, detail),
        .json => try writeChunkJson(stdout, parsed.limit, detail),
    }
    return ExitCode.ok;
}

pub fn vectorsCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseBoundedCommandArgs(args, false) catch |err| return usageErrorFormat(stderr, "vectors", boundedCommandErrorFormat(args), boundedCommandUsageMessage("vectors", err));
    const path = try allocator.dupeSentinel(u8, parsed.path, 0);
    defer allocator.free(path);

    var db = openInspectionDatabase(ctx, path) catch |err| return openErrorFormat(stderr, "vectors", parsed.format, err);
    defer db.deinit();
    const place = namedStorePlace(zova.VectorStoreView, &db, parsed.store) catch |err| return storeErrorFormat(stderr, "vectors", parsed.format, .vector, parsed.store, err);

    var list = try loadVectorCollectionList(allocator, &db, place.prefix(), parsed.limit);
    defer list.deinit(allocator);

    switch (parsed.format) {
        .text => try writeVectorsText(stdout, parsed.path, parsed.limit, list),
        .json => try writeVectorsJson(stdout, parsed.limit, list),
    }
    return ExitCode.ok;
}

pub fn vectorCollectionCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseBoundedCommandArgs(args, true) catch |err| return usageErrorFormat(stderr, "vector-collection", boundedCommandErrorFormat(args), boundedCommandUsageMessage("vector-collection", err));
    const name = parsed.id orelse return usageErrorFormat(stderr, "vector-collection", parsed.format, "vector-collection requires <file.zova> <name>");
    if (!isValidCliVectorName(name)) {
        return usageErrorFormat(stderr, "vector-collection", parsed.format, "vector collection name is invalid");
    }

    const path = try allocator.dupeSentinel(u8, parsed.path, 0);
    defer allocator.free(path);

    var db = openInspectionDatabase(ctx, path) catch |err| return openErrorFormat(stderr, "vector-collection", parsed.format, err);
    defer db.deinit();
    const place = namedStorePlace(zova.VectorStoreView, &db, parsed.store) catch |err| return storeErrorFormat(stderr, "vector-collection", parsed.format, .vector, parsed.store, err);

    var detail = loadVectorCollectionDetail(allocator, &db, place.prefix(), name, parsed.limit) catch |err| return vectorInspectErrorFormat(stderr, "vector-collection", parsed.format, err);
    defer detail.deinit(allocator);

    switch (parsed.format) {
        .text => try writeVectorCollectionText(stdout, parsed.path, parsed.limit, detail),
        .json => try writeVectorCollectionJson(stdout, parsed.limit, detail),
    }
    return ExitCode.ok;
}

pub fn graphsCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseBoundedCommandArgs(args, false) catch |err| return usageErrorFormat(stderr, "graphs", boundedCommandErrorFormat(args), boundedCommandUsageMessage("graphs", err));
    const path = try allocator.dupeSentinel(u8, parsed.path, 0);
    defer allocator.free(path);

    var db = openInspectionDatabase(ctx, path) catch |err| return openErrorFormat(stderr, "graphs", parsed.format, err);
    defer db.deinit();
    const place = namedStorePlace(zova.GraphStoreView, &db, parsed.store) catch |err| return storeErrorFormat(stderr, "graphs", parsed.format, .graph, parsed.store, err);

    var list = try place.view.listGraphs(allocator);
    defer list.deinit(allocator);
    const visible_len = @min(parsed.limit, list.items.len);
    const visible = list.items[0..visible_len];
    const truncated = list.items.len > parsed.limit;

    switch (parsed.format) {
        .text => try writeGraphsText(stdout, parsed.path, parsed.limit, visible, truncated),
        .json => try writeGraphsJson(stdout, parsed.limit, visible, truncated),
    }
    return ExitCode.ok;
}

pub fn graphCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseBoundedCommandArgs(args, true) catch |err| return usageErrorFormat(stderr, "graph", boundedCommandErrorFormat(args), boundedCommandUsageMessage("graph", err));
    const graph_name = parsed.id orelse return usageErrorFormat(stderr, "graph", parsed.format, "graph requires <file.zova> <graph>");
    const path = try allocator.dupeSentinel(u8, parsed.path, 0);
    defer allocator.free(path);

    var db = openInspectionDatabase(ctx, path) catch |err| return openErrorFormat(stderr, "graph", parsed.format, err);
    defer db.deinit();
    const place = namedStorePlace(zova.GraphStoreView, &db, parsed.store) catch |err| return storeErrorFormat(stderr, "graph", parsed.format, .graph, parsed.store, err);

    var info = place.view.graphInfo(allocator, graph_name) catch |err| return graphInspectErrorFormat(stderr, "graph", parsed.format, err);
    defer info.deinit(allocator);

    switch (parsed.format) {
        .text => try writeGraphText(stdout, parsed.path, info),
        .json => try writeGraphJson(stdout, info),
    }
    return ExitCode.ok;
}

pub fn graphNodeCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseGraphNodeCommandArgs(args) catch |err| return usageErrorFormat(stderr, "graph-node", graphCommandErrorFormat(args), graphCommandUsageMessage("graph-node", err));
    const path = try allocator.dupeSentinel(u8, parsed.path, 0);
    defer allocator.free(path);

    var db = openInspectionDatabase(ctx, path) catch |err| return openErrorFormat(stderr, "graph-node", parsed.format, err);
    defer db.deinit();
    const place = namedStorePlace(zova.GraphStoreView, &db, parsed.store) catch |err| return storeErrorFormat(stderr, "graph-node", parsed.format, .graph, parsed.store, err);

    var node = place.view.getGraphNode(allocator, parsed.graph_name, parsed.node_id) catch |err| return graphInspectErrorFormat(stderr, "graph-node", parsed.format, err);
    defer node.deinit(allocator);

    switch (parsed.format) {
        .text => try writeGraphNodeText(stdout, parsed.path, node),
        .json => try writeGraphNodeJson(stdout, node),
    }
    return ExitCode.ok;
}

pub fn graphNeighborsCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseGraphNeighborsCommandArgs(args) catch |err| return usageErrorFormat(stderr, "graph-neighbors", graphCommandErrorFormat(args), graphCommandUsageMessage("graph-neighbors", err));
    const path = try allocator.dupeSentinel(u8, parsed.path, 0);
    defer allocator.free(path);

    var db = openInspectionDatabase(ctx, path) catch |err| return openErrorFormat(stderr, "graph-neighbors", parsed.format, err);
    defer db.deinit();
    const place = namedStorePlace(zova.GraphStoreView, &db, parsed.store) catch |err| return storeErrorFormat(stderr, "graph-neighbors", parsed.format, .graph, parsed.store, err);

    const requested_limit = if (parsed.limit == std.math.maxInt(usize)) parsed.limit else parsed.limit + 1;
    var neighbors = place.view.graphNeighbors(allocator, .{
        .graph_name = parsed.graph_name,
        .node_id = parsed.node_id,
        .direction = if (parsed.incoming) .incoming else .outgoing,
        .edge_type = parsed.edge_type,
        .limit = requested_limit,
    }) catch |err| return graphInspectErrorFormat(stderr, "graph-neighbors", parsed.format, err);
    defer neighbors.deinit(allocator);

    const visible_len = @min(parsed.limit, neighbors.items.len);
    const visible = neighbors.items[0..visible_len];
    const truncated = neighbors.items.len > parsed.limit;

    switch (parsed.format) {
        .text => try writeGraphNeighborsText(stdout, parsed.path, parsed.graph_name, parsed.node_id, parsed.limit, if (parsed.incoming) .incoming else .outgoing, visible, truncated),
        .json => try writeGraphNeighborsJson(stdout, parsed.graph_name, parsed.node_id, parsed.limit, if (parsed.incoming) .incoming else .outgoing, visible, truncated),
    }
    return ExitCode.ok;
}

pub fn graphWalkCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseGraphWalkCommandArgs(args) catch |err| return usageErrorFormat(stderr, "graph-walk", graphCommandErrorFormat(args), graphCommandUsageMessage("graph-walk", err));
    const path = try allocator.dupeSentinel(u8, parsed.path, 0);
    defer allocator.free(path);

    var db = openInspectionDatabase(ctx, path) catch |err| return openErrorFormat(stderr, "graph-walk", parsed.format, err);
    defer db.deinit();
    const place = namedStorePlace(zova.GraphStoreView, &db, parsed.store) catch |err| return storeErrorFormat(stderr, "graph-walk", parsed.format, .graph, parsed.store, err);

    const requested_limit = if (parsed.limit == std.math.maxInt(usize)) parsed.limit else parsed.limit + 1;
    var walk = place.view.graphWalk(allocator, .{
        .graph_name = parsed.graph_name,
        .start_node_id = parsed.node_id,
        .edge_type = parsed.edge_type,
        .max_depth = parsed.max_depth,
        .limit = requested_limit,
    }) catch |err| return graphInspectErrorFormat(stderr, "graph-walk", parsed.format, err);
    defer walk.deinit(allocator);

    const visible_len = @min(parsed.limit, walk.items.len);
    const visible = walk.items[0..visible_len];
    const truncated = walk.items.len > parsed.limit;

    switch (parsed.format) {
        .text => try writeGraphWalkText(stdout, parsed.path, parsed.graph_name, parsed.node_id, parsed.limit, parsed.max_depth, visible, truncated),
        .json => try writeGraphWalkJson(stdout, parsed.graph_name, parsed.node_id, parsed.limit, parsed.max_depth, visible, truncated),
    }
    return ExitCode.ok;
}

pub fn tablesCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseBoundedCommandArgs(args, false) catch |err| return usageErrorFormat(stderr, "tables", boundedCommandErrorFormat(args), boundedCommandUsageMessage("tables", err));
    if (parsed.store != null) return usageErrorFormat(stderr, "tables", parsed.format, "tables takes no --store: SQL tables live in main");
    const path = try allocator.dupeSentinel(u8, parsed.path, 0);
    defer allocator.free(path);

    var db = openInspectionDatabase(ctx, path) catch |err| return openErrorFormat(stderr, "tables", parsed.format, err);
    defer db.deinit();

    var list = try loadTableList(allocator, &db, parsed.limit);
    defer list.deinit(allocator);

    switch (parsed.format) {
        .text => try writeTablesText(stdout, parsed.path, parsed.limit, list),
        .json => try writeTablesJson(stdout, parsed.limit, list),
    }
    return ExitCode.ok;
}

/// A standby's positions, read without its lock, or a source's status.
/// A `--store NAME` that names no place of the command's kind, or a failure
/// to find its place (#299).
fn storeErrorFormat(stderr: *std.Io.Writer, command: []const u8, format: OutputFormat, kind: zova.StoreKind, name: ?[]const u8, err: anyerror) !u8 {
    if (err != error.BoundStoreNotFound) return inspectErrorFormat(stderr, command, format, err);
    switch (format) {
        .text => try stderr.print("{s}: not found: no {s} store named {s} is bound\n", .{ command, @tagName(kind), name orelse "default" }),
        .json => try writeJsonErrorWithKind(stderr, command, "not found", err),
    }
    return ExitCode.check_failed;
}

fn loadReplicationSummary(allocator: std.mem.Allocator, db: *zova.Database, path: [:0]const u8) !?ReplicationSummary {
    if (try zova.replication.Standby.readPositions(allocator, path)) |positions| return .{ .standby = positions };
    const status = try db.replicationStatus(allocator);
    return if (status.enabled) .{ .source = status } else null;
}

pub fn loadDatabaseSummary(allocator: std.mem.Allocator, db: *zova.Database, path: [:0]const u8) !DatabaseSummary {
    const format_version = try scalarTextAlloc(allocator, db, "select value from _zova_meta where key = 'format_version'");
    errdefer allocator.free(format_version);
    var summary: DatabaseSummary = .{
        .format_version = format_version,
        .database_bytes = fileSize(path),
        .wal_bytes = try fileSizeWithSuffix(allocator, path, if (try zova.isReplicationProtected(path)) zova.replication_wal_suffix else "-wal"),
        .page_count = try scalarU64(db, "pragma page_count"),
        .page_size = try scalarU64(db, "pragma page_size"),
        .freelist_count = try scalarU64(db, "pragma freelist_count"),
        .object_count = 0,
        .object_logical_bytes = 0,
        .chunk_count = 0,
        .manifest_count = 0,
        .loose_chunk_count = 0,
        .chunk_bytes = 0,
        .vector_collection_count = 0,
        .vector_count = 0,
        .kv_entry_count = try scalarU64(db, "select count(*) from _zova_kv"),
        .kv_key_bytes = try scalarU64(db, "select coalesce(sum(length(namespace) + length(key)), 0) from _zova_kv"),
        .kv_value_bytes = try scalarU64(db, "select coalesce(sum(length(value)), 0) from _zova_kv"),
        .kv_allocated_bytes = try scalarU64(db,
            \\select coalesce(sum(pgsize), 0)
            \\from dbstat
            \\where name = '_zova_kv'
        ),
        .user_table_count = try scalarU64(db,
            \\select count(*)
            \\from sqlite_master
            \\where type = 'table'
            \\  and substr(name, 1, 6) != '_zova_'
            \\  and substr(name, 1, 7) != 'sqlite_'
        ),
        .private_table_count = try scalarU64(db,
            \\select count(*)
            \\from sqlite_master
            \\where type = 'table'
            \\  and substr(name, 1, 6) = '_zova_'
        ),
        .commit_protocol = if (usesCwal(db)) .cwal else .plain_wal,
    };
    summary.replication = try loadReplicationSummary(allocator, db, path);
    {
        const prepared = try zova.inspectPreparedTransactions(allocator, path);
        defer allocator.free(prepared);
        summary.prepared_count = prepared.len;
        for (prepared[0..@min(prepared.len, summary.prepared.len)], summary.prepared[0..@min(prepared.len, summary.prepared.len)]) |entry, *out| {
            out.* = .{ .xid = entry.xid, .installed = entry.installed, .outcome = try db.recordedPreparedOutcome(entry.xid) };
        }
        summary.prepared_retired = try zova.retiredPreparedSidecars(path);
    }

    // Objects and vectors of each bound store live in its attached schema;
    // main keeps them only while no store of their kind is bound.
    var object_buffer: [zova.max_bound_store_slot]StorePlace(zova.ObjectStoreView) = undefined;
    for (try storePlaces(zova.ObjectStoreView, db, &object_buffer)) |*place| {
        const objects = place.prefix();
        summary.object_count += try storeScalarU64(allocator, db, "select count(*) from {s}_zova_objects", .{objects});
        summary.object_logical_bytes += try storeScalarU64(allocator, db, "select coalesce(sum(size_bytes), 0) from {s}_zova_objects", .{objects});
        summary.chunk_count += try storeScalarU64(allocator, db, "select count(*) from {s}_zova_chunks", .{objects});
        summary.manifest_count += try storeScalarU64(allocator, db, "select count(*) from {s}_zova_object_chunks", .{objects});
        summary.loose_chunk_count += try storeScalarU64(allocator, db,
            \\select count(*)
            \\from {s}_zova_chunks c
            \\where not exists (
            \\  select 1 from {s}_zova_object_chunks oc where oc.chunk_hash = c.chunk_hash
            \\)
        , .{ objects, objects });
        summary.chunk_bytes += try storeScalarU64(allocator, db, "select coalesce(sum(size_bytes), 0) from {s}_zova_chunks", .{objects});
    }
    betweenReads(db);
    var vector_buffer: [zova.max_bound_store_slot]StorePlace(zova.VectorStoreView) = undefined;
    for (try storePlaces(zova.VectorStoreView, db, &vector_buffer)) |*place| {
        const vectors = place.prefix();
        summary.vector_collection_count += try storeScalarU64(allocator, db, "select count(*) from {s}_zova_vector_collections", .{vectors});
        summary.vector_count += try storeScalarU64(allocator, db, "select count(*) from {s}_zova_vectors", .{vectors});
    }
    return summary;
}

/// `scalarU64` over SQL whose `{s}` placeholders take a store schema prefix.
fn storeScalarU64(allocator: std.mem.Allocator, db: *zova.Database, comptime fmt: []const u8, args: anytype) !u64 {
    const sql = try std.fmt.allocPrintSentinel(allocator, fmt, args, 0);
    defer allocator.free(sql);
    return try scalarU64(db, sql);
}

/// `select` run once per place, each with its `{s}` placeholders replaced by
/// the place's schema prefix, joined with `union all`.
fn unionOverPlacesAlloc(allocator: std.mem.Allocator, places: anytype, select: []const u8) ![]u8 {
    var sql: std.Io.Writer.Allocating = .init(allocator);
    defer sql.deinit();
    for (places, 0..) |*place, index| {
        if (index != 0) try sql.writer.writeAll(" union all ");
        const part = try std.mem.replaceOwned(u8, allocator, select, "{s}", place.prefix());
        defer allocator.free(part);
        try sql.writer.writeAll(part);
    }
    return try sql.toOwnedSlice();
}

pub fn emptyDatabaseSummary(allocator: std.mem.Allocator) !DatabaseSummary {
    return .{
        .format_version = try allocator.dupe(u8, ""),
        .database_bytes = 0,
        .wal_bytes = 0,
        .page_count = 0,
        .page_size = 0,
        .freelist_count = 0,
        .object_count = 0,
        .object_logical_bytes = 0,
        .chunk_count = 0,
        .manifest_count = 0,
        .loose_chunk_count = 0,
        .chunk_bytes = 0,
        .vector_collection_count = 0,
        .vector_count = 0,
        .kv_entry_count = 0,
        .kv_key_bytes = 0,
        .kv_value_bytes = 0,
        .kv_allocated_bytes = 0,
        .user_table_count = 0,
        .private_table_count = 0,
    };
}

fn loadStatsSummary(allocator: std.mem.Allocator, db: *zova.Database, path: [:0]const u8, limit: usize) !StatsSummary {
    const database = try loadDatabaseSummary(allocator, db, path);
    errdefer {
        var cleanup = database;
        cleanup.deinit(allocator);
    }

    var object_buffer: [zova.max_bound_store_slot]StorePlace(zova.ObjectStoreView) = undefined;
    const object_places = try storePlaces(zova.ObjectStoreView, db, &object_buffer);
    const object_rows = try unionOverPlacesAlloc(allocator, object_places, "select size_bytes, chunk_count from {s}_zova_objects");
    defer allocator.free(object_rows);
    const chunk_rows = try unionOverPlacesAlloc(allocator, object_places, "select size_bytes from {s}_zova_chunks");
    defer allocator.free(chunk_rows);
    const object_sizes = try numericStats(allocator, db, "select coalesce(min(size_bytes), 0), coalesce(max(size_bytes), 0), coalesce(avg(size_bytes), 0) from ({s})", .{object_rows});
    const object_chunks = try numericStats(allocator, db, "select coalesce(min(chunk_count), 0), coalesce(max(chunk_count), 0), coalesce(avg(chunk_count), 0) from ({s})", .{object_rows});
    const chunk_sizes = try numericStats(allocator, db, "select coalesce(min(size_bytes), 0), coalesce(max(size_bytes), 0), coalesce(avg(size_bytes), 0) from ({s})", .{chunk_rows});
    var loose_chunk_bytes: u64 = 0;
    var manifest_bytes: u64 = 0;
    for (object_places) |*place| {
        const objects = place.prefix();
        loose_chunk_bytes += try storeScalarU64(allocator, db,
            \\select coalesce(sum(c.size_bytes), 0)
            \\from {s}_zova_chunks c
            \\where not exists (
            \\  select 1 from {s}_zova_object_chunks oc where oc.chunk_hash = c.chunk_hash
            \\)
        , .{ objects, objects });
        manifest_bytes += try storeScalarU64(allocator, db, "select coalesce(sum(size_bytes), 0) from {s}_zova_object_chunks", .{objects});
    }
    const deduped_bytes_saved = if (manifest_bytes > database.chunk_bytes) manifest_bytes - database.chunk_bytes else 0;

    const vector_collections = try loadVectorCollectionStats(allocator, db);
    errdefer {
        for (vector_collections) |*item| item.deinit(allocator);
        allocator.free(vector_collections);
    }

    const top_objects = try loadTopObjectStats(allocator, db, object_places, limit);
    errdefer {
        for (top_objects) |*item| item.deinit(allocator);
        allocator.free(top_objects);
    }

    const top_chunks = try loadTopChunkStats(allocator, db, object_places, limit);
    errdefer {
        for (top_chunks) |*item| item.deinit(allocator);
        allocator.free(top_chunks);
    }

    return .{
        .database = database,
        .object_size_min = object_sizes.min,
        .object_size_max = object_sizes.max,
        .object_size_avg = object_sizes.avg,
        .object_chunk_count_min = object_chunks.min,
        .object_chunk_count_max = object_chunks.max,
        .object_chunk_count_avg = object_chunks.avg,
        .chunk_size_min = chunk_sizes.min,
        .chunk_size_max = chunk_sizes.max,
        .chunk_size_avg = chunk_sizes.avg,
        .loose_chunk_bytes = loose_chunk_bytes,
        .deduped_bytes_saved = deduped_bytes_saved,
        .vector_collections = vector_collections,
        .top_objects = top_objects,
        .top_objects_truncated = database.object_count > limit,
        .top_chunks = top_chunks,
        .top_chunks_truncated = database.chunk_count > limit,
    };
}

fn loadObjectList(allocator: std.mem.Allocator, db: *zova.Database, prefix: []const u8, limit: usize) !ObjectList {
    const sql = try std.fmt.allocPrintSentinel(allocator,
        \\select object_id, size_bytes, chunk_count, chunker
        \\from {s}_zova_objects
        \\order by hex(object_id) asc
        \\limit +?
    , .{prefix}, 0);
    defer allocator.free(sql);
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try stmt.bindInt64(1, @intCast(limit));

    var items: std.ArrayList(TopObjectStats) = .empty;
    errdefer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit(allocator);
    }

    while ((try stmt.step()) == .row) {
        const size_bytes = std.math.cast(u64, stmt.columnInt64(1)) orelse return error.ObjectCorrupt;
        const chunk_count = std.math.cast(u64, stmt.columnInt64(2)) orelse return error.ObjectCorrupt;
        try items.append(allocator, .{
            .id_hex = try lowerHexAlloc(allocator, stmt.columnBlob(0)),
            .size_bytes = size_bytes,
            .chunk_count = chunk_count,
            .chunker = try allocator.dupe(u8, stmt.columnText(3)),
        });
    }

    return .{
        .items = try items.toOwnedSlice(allocator),
        .truncated = try storeScalarU64(allocator, db, "select count(*) from {s}_zova_objects", .{prefix}) > limit,
    };
}

fn loadObjectDetail(allocator: std.mem.Allocator, db: *zova.Database, prefix: []const u8, id: zova.ObjectId, limit: usize) !ObjectDetail {
    const metadata_sql = try std.fmt.allocPrintSentinel(allocator, "select object_id, size_bytes, chunk_count, chunker from {s}_zova_objects where object_id = ?", .{prefix}, 0);
    defer allocator.free(metadata_sql);
    var metadata = try db.prepare(metadata_sql);
    defer metadata.deinit();
    try metadata.bindBlob(1, &id);

    const step = try metadata.step();
    if (step == .done) return error.ObjectNotFound;

    const id_hex = try lowerHexAlloc(allocator, metadata.columnBlob(0));
    errdefer allocator.free(id_hex);
    const size_bytes: u64 = std.math.cast(u64, metadata.columnInt64(1)) orelse return error.ObjectCorrupt;
    const chunk_count: u64 = std.math.cast(u64, metadata.columnInt64(2)) orelse return error.ObjectCorrupt;
    const chunker = try allocator.dupe(u8, metadata.columnText(3));
    errdefer allocator.free(chunker);

    var rows: std.ArrayList(ManifestRow) = .empty;
    errdefer {
        for (rows.items) |*item| item.deinit(allocator);
        rows.deinit(allocator);
    }

    const manifest_sql = try std.fmt.allocPrintSentinel(allocator,
        \\select chunk_index, chunk_hash, offset, size_bytes
        \\from {s}_zova_object_chunks
        \\where object_id = ?
        \\order by chunk_index asc
        \\limit +?
    , .{prefix}, 0);
    defer allocator.free(manifest_sql);
    var manifest = try db.prepare(manifest_sql);
    defer manifest.deinit();
    try manifest.bindBlob(1, &id);
    try manifest.bindInt64(2, @intCast(limit));

    while ((try manifest.step()) == .row) {
        const raw_hash = manifest.columnBlob(1);
        if (raw_hash.len != @sizeOf(zova.ObjectChunkId)) return error.ObjectCorrupt;

        const chunk_index = std.math.cast(u64, manifest.columnInt64(0)) orelse return error.ObjectCorrupt;
        const chunk_offset = std.math.cast(u64, manifest.columnInt64(2)) orelse return error.ObjectCorrupt;
        const chunk_size = std.math.cast(u64, manifest.columnInt64(3)) orelse return error.ObjectCorrupt;
        try rows.append(allocator, .{
            .index = chunk_index,
            .chunk_hash_hex = try lowerHexAlloc(allocator, raw_hash),
            .offset = chunk_offset,
            .size_bytes = chunk_size,
        });
    }

    return .{
        .id_hex = id_hex,
        .size_bytes = size_bytes,
        .chunk_count = chunk_count,
        .chunker = chunker,
        .manifest = try rows.toOwnedSlice(allocator),
        .manifest_truncated = chunk_count > limit,
    };
}

fn loadChunkList(allocator: std.mem.Allocator, db: *zova.Database, prefix: []const u8, limit: usize) !ChunkList {
    const sql = try std.fmt.allocPrintSentinel(allocator,
        \\select c.chunk_hash, c.size_bytes, count(oc.chunk_hash)
        \\from {s}_zova_chunks c
        \\left join {s}_zova_object_chunks oc on oc.chunk_hash = c.chunk_hash
        \\group by c.chunk_hash, c.size_bytes
        \\order by hex(c.chunk_hash) asc
        \\limit +?
    , .{ prefix, prefix }, 0);
    defer allocator.free(sql);
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try stmt.bindInt64(1, @intCast(limit));

    var items: std.ArrayList(TopChunkStats) = .empty;
    errdefer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit(allocator);
    }

    while ((try stmt.step()) == .row) {
        const reference_count: u64 = @intCast(stmt.columnInt64(2));
        const size_bytes = std.math.cast(u64, stmt.columnInt64(1)) orelse return error.ObjectCorrupt;
        try items.append(allocator, .{
            .id_hex = try lowerHexAlloc(allocator, stmt.columnBlob(0)),
            .size_bytes = size_bytes,
            .reference_count = reference_count,
            .loose = reference_count == 0,
        });
    }

    return .{
        .items = try items.toOwnedSlice(allocator),
        .truncated = try storeScalarU64(allocator, db, "select count(*) from {s}_zova_chunks", .{prefix}) > limit,
    };
}

fn loadChunkDetail(allocator: std.mem.Allocator, db: *zova.Database, prefix: []const u8, id: zova.ObjectChunkId, limit: usize) !ChunkDetail {
    const metadata_sql = try std.fmt.allocPrintSentinel(allocator, "select chunk_hash, size_bytes from {s}_zova_chunks where chunk_hash = ?", .{prefix}, 0);
    defer allocator.free(metadata_sql);
    var metadata = try db.prepare(metadata_sql);
    defer metadata.deinit();
    try metadata.bindBlob(1, &id);

    const step = try metadata.step();
    if (step == .done) return error.ObjectChunkNotFound;

    const id_hex = try lowerHexAlloc(allocator, metadata.columnBlob(0));
    errdefer allocator.free(id_hex);
    const size_bytes: u64 = std.math.cast(u64, metadata.columnInt64(1)) orelse return error.ObjectCorrupt;
    const reference_count = try chunkReferenceCount(allocator, db, prefix, id);

    const references = try loadChunkReferences(allocator, db, prefix, id, limit);
    errdefer {
        for (references) |*item| item.deinit(allocator);
        allocator.free(references);
    }

    return .{
        .id_hex = id_hex,
        .size_bytes = size_bytes,
        .reference_count = reference_count,
        .loose = reference_count == 0,
        .references = references,
        .references_truncated = reference_count > limit,
    };
}

fn chunkReferenceCount(allocator: std.mem.Allocator, db: *zova.Database, prefix: []const u8, id: zova.ObjectChunkId) !u64 {
    const sql = try std.fmt.allocPrintSentinel(allocator, "select count(*) from {s}_zova_object_chunks where chunk_hash = ?", .{prefix}, 0);
    defer allocator.free(sql);
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try stmt.bindBlob(1, &id);
    return switch (try stmt.step()) {
        .row => @intCast(stmt.columnInt64(0)),
        .done => 0,
    };
}

fn loadChunkReferences(allocator: std.mem.Allocator, db: *zova.Database, prefix: []const u8, id: zova.ObjectChunkId, limit: usize) ![]ChunkReference {
    const sql = try std.fmt.allocPrintSentinel(allocator,
        \\select object_id, chunk_index, offset, size_bytes
        \\from {s}_zova_object_chunks
        \\where chunk_hash = ?
        \\order by hex(object_id), chunk_index
        \\limit +?
    , .{prefix}, 0);
    defer allocator.free(sql);
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try stmt.bindBlob(1, &id);
    try stmt.bindInt64(2, @intCast(limit));

    var items: std.ArrayList(ChunkReference) = .empty;
    errdefer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit(allocator);
    }

    while ((try stmt.step()) == .row) {
        const chunk_index = std.math.cast(u64, stmt.columnInt64(1)) orelse return error.ObjectCorrupt;
        const offset = std.math.cast(u64, stmt.columnInt64(2)) orelse return error.ObjectCorrupt;
        const size_bytes = std.math.cast(u64, stmt.columnInt64(3)) orelse return error.ObjectCorrupt;
        try items.append(allocator, .{
            .object_id_hex = try lowerHexAlloc(allocator, stmt.columnBlob(0)),
            .chunk_index = chunk_index,
            .offset = offset,
            .size_bytes = size_bytes,
        });
    }

    return try items.toOwnedSlice(allocator);
}

/// Collections of every vector store in slot order, each by name.
fn loadVectorCollectionStats(allocator: std.mem.Allocator, db: *zova.Database) ![]VectorCollectionStats {
    var items: std.ArrayList(VectorCollectionStats) = .empty;
    errdefer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit(allocator);
    }

    var vector_buffer: [zova.max_bound_store_slot]StorePlace(zova.VectorStoreView) = undefined;
    for (try storePlaces(zova.VectorStoreView, db, &vector_buffer)) |*place| {
        const prefix = place.prefix();
        const sql = try std.fmt.allocPrintSentinel(allocator,
            \\select vc.name, vc.dimensions, vc.metric, count(v.vector_id), coalesce(sum(length(v."values")), 0)
            \\from {s}_zova_vector_collections vc
            \\left join {s}_zova_vectors v on v.collection_key = vc.collection_key
            \\group by vc.name, vc.dimensions, vc.metric
            \\order by vc.name
        , .{ prefix, prefix }, 0);
        defer allocator.free(sql);
        var stmt = try db.prepare(sql);
        defer stmt.deinit();

        while ((try stmt.step()) == .row) {
            const dimensions = std.math.cast(u64, stmt.columnInt64(1)) orelse return error.VectorCorrupt;
            var item: VectorCollectionStats = .{
                .name = try allocator.dupe(u8, stmt.columnText(0)),
                .dimensions = dimensions,
                .metric = &.{},
                .vector_count = @intCast(stmt.columnInt64(3)),
                .stored_bytes = @intCast(stmt.columnInt64(4)),
            };
            errdefer item.deinit(allocator);
            item.metric = try allocator.dupe(u8, stmt.columnText(2));
            if (place.name()) |store| item.store = try allocator.dupe(u8, store);
            try items.append(allocator, item);
        }
    }

    return try items.toOwnedSlice(allocator);
}

fn loadVectorCollectionList(allocator: std.mem.Allocator, db: *zova.Database, prefix: []const u8, limit: usize) !VectorCollectionListSummary {
    const sql = try std.fmt.allocPrintSentinel(allocator,
        \\select vc.name, vc.dimensions, vc.metric, count(v.vector_id), coalesce(sum(length(v."values")), 0)
        \\from {s}_zova_vector_collections vc
        \\left join {s}_zova_vectors v on v.collection_key = vc.collection_key
        \\group by vc.name, vc.dimensions, vc.metric
        \\order by vc.name
        \\limit +?
    , .{ prefix, prefix }, 0);
    defer allocator.free(sql);
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try stmt.bindInt64(1, @intCast(limit));

    var items: std.ArrayList(VectorCollectionStats) = .empty;
    errdefer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit(allocator);
    }

    while ((try stmt.step()) == .row) {
        const dimensions = std.math.cast(u64, stmt.columnInt64(1)) orelse return error.VectorCorrupt;
        try items.append(allocator, .{
            .name = try allocator.dupe(u8, stmt.columnText(0)),
            .dimensions = dimensions,
            .metric = try allocator.dupe(u8, stmt.columnText(2)),
            .vector_count = @intCast(stmt.columnInt64(3)),
            .stored_bytes = @intCast(stmt.columnInt64(4)),
        });
    }

    return .{
        .items = try items.toOwnedSlice(allocator),
        .truncated = try storeScalarU64(allocator, db, "select count(*) from {s}_zova_vector_collections", .{prefix}) > limit,
    };
}

fn loadVectorCollectionDetail(allocator: std.mem.Allocator, db: *zova.Database, prefix: []const u8, name: []const u8, limit: usize) !VectorCollectionDetail {
    const sql = try std.fmt.allocPrintSentinel(allocator,
        \\select vc.name, vc.dimensions, vc.metric, count(v.vector_id), coalesce(sum(length(v."values")), 0)
        \\from {s}_zova_vector_collections vc
        \\left join {s}_zova_vectors v on v.collection_key = vc.collection_key
        \\where vc.name = ?
        \\group by vc.name, vc.dimensions, vc.metric
    , .{ prefix, prefix }, 0);
    defer allocator.free(sql);
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try stmt.bindText(1, name);

    const step = try stmt.step();
    if (step == .done) return error.VectorCollectionNotFound;

    const owned_name = try allocator.dupe(u8, stmt.columnText(0));
    errdefer allocator.free(owned_name);
    const metric = try allocator.dupe(u8, stmt.columnText(2));
    errdefer allocator.free(metric);
    const vector_count: u64 = @intCast(stmt.columnInt64(3));

    const ids = try loadVectorIds(allocator, db, prefix, name, limit);
    errdefer {
        for (ids) |id| allocator.free(id);
        allocator.free(ids);
    }

    return .{
        .name = owned_name,
        .dimensions = std.math.cast(u64, stmt.columnInt64(1)) orelse return error.VectorCorrupt,
        .metric = metric,
        .vector_count = vector_count,
        .stored_bytes = @intCast(stmt.columnInt64(4)),
        .vector_ids = ids,
        .vector_ids_truncated = vector_count > limit,
    };
}

fn loadVectorIds(allocator: std.mem.Allocator, db: *zova.Database, prefix: []const u8, collection_name: []const u8, limit: usize) ![][]u8 {
    const sql = try std.fmt.allocPrintSentinel(allocator,
        \\select v.vector_id
        \\from {s}_zova_vectors v
        \\join {s}_zova_vector_collections c on c.collection_key = v.collection_key
        \\where c.name = ?
        \\order by v.vector_id asc
        \\limit +?
    , .{ prefix, prefix }, 0);
    defer allocator.free(sql);
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try stmt.bindText(1, collection_name);
    try stmt.bindInt64(2, @intCast(limit));

    var ids: std.ArrayList([]u8) = .empty;
    errdefer {
        for (ids.items) |id| allocator.free(id);
        ids.deinit(allocator);
    }

    while ((try stmt.step()) == .row) {
        try ids.append(allocator, try allocator.dupe(u8, stmt.columnText(0)));
    }

    return try ids.toOwnedSlice(allocator);
}

fn loadTableList(allocator: std.mem.Allocator, db: *zova.Database, limit: usize) !TableList {
    const user_count = try scalarU64(db,
        \\select count(*)
        \\from sqlite_master
        \\where type = 'table'
        \\  and substr(name, 1, 6) != '_zova_'
        \\  and substr(name, 1, 7) != 'sqlite_'
    );
    const private_count = try scalarU64(db,
        \\select count(*)
        \\from sqlite_master
        \\where type = 'table'
        \\  and substr(name, 1, 6) = '_zova_'
    );

    const user_tables = try loadTableNames(allocator, db,
        \\select name
        \\from sqlite_master
        \\where type = 'table'
        \\  and substr(name, 1, 6) != '_zova_'
        \\  and substr(name, 1, 7) != 'sqlite_'
        \\order by name asc
        \\limit +?
    , limit);
    errdefer {
        for (user_tables) |name| allocator.free(name);
        allocator.free(user_tables);
    }

    const private_tables = try loadTableNames(allocator, db,
        \\select name
        \\from sqlite_master
        \\where type = 'table'
        \\  and substr(name, 1, 6) = '_zova_'
        \\order by name asc
        \\limit +?
    , limit);
    errdefer {
        for (private_tables) |name| allocator.free(name);
        allocator.free(private_tables);
    }

    return .{
        .user_count = user_count,
        .private_count = private_count,
        .user_tables = user_tables,
        .private_tables = private_tables,
        .user_tables_truncated = user_count > limit,
        .private_tables_truncated = private_count > limit,
    };
}

fn loadTableNames(allocator: std.mem.Allocator, db: *zova.Database, sql: [:0]const u8, limit: usize) ![][]u8 {
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try stmt.bindInt64(1, @intCast(limit));

    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }

    while ((try stmt.step()) == .row) {
        try names.append(allocator, try allocator.dupe(u8, stmt.columnText(0)));
    }

    return try names.toOwnedSlice(allocator);
}

fn loadTopObjectStats(allocator: std.mem.Allocator, db: *zova.Database, places: []const StorePlace(zova.ObjectStoreView), limit: usize) ![]TopObjectStats {
    const rows = try unionOverPlacesAlloc(allocator, places, "select object_id, size_bytes, chunk_count, chunker from {s}_zova_objects");
    defer allocator.free(rows);
    const sql = try std.fmt.allocPrintSentinel(allocator,
        \\select object_id, size_bytes, chunk_count, chunker
        \\from ({s})
        \\order by size_bytes desc, hex(object_id) asc
        \\limit +?
    , .{rows}, 0);
    defer allocator.free(sql);
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try stmt.bindInt64(1, @intCast(limit));

    var items: std.ArrayList(TopObjectStats) = .empty;
    errdefer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit(allocator);
    }

    while ((try stmt.step()) == .row) {
        const size_bytes = std.math.cast(u64, stmt.columnInt64(1)) orelse return error.ObjectCorrupt;
        const chunk_count = std.math.cast(u64, stmt.columnInt64(2)) orelse return error.ObjectCorrupt;
        try items.append(allocator, .{
            .id_hex = try lowerHexAlloc(allocator, stmt.columnBlob(0)),
            .size_bytes = size_bytes,
            .chunk_count = chunk_count,
            .chunker = try allocator.dupe(u8, stmt.columnText(3)),
        });
    }

    return try items.toOwnedSlice(allocator);
}

fn loadTopChunkStats(allocator: std.mem.Allocator, db: *zova.Database, places: []const StorePlace(zova.ObjectStoreView), limit: usize) ![]TopChunkStats {
    // A chunk's references are counted within its own store.
    const rows = try unionOverPlacesAlloc(allocator, places,
        \\select c.chunk_hash as chunk_hash, c.size_bytes as size_bytes, count(oc.chunk_hash) as reference_count
        \\from {s}_zova_chunks c
        \\left join {s}_zova_object_chunks oc on oc.chunk_hash = c.chunk_hash
        \\group by c.chunk_hash, c.size_bytes
    );
    defer allocator.free(rows);
    const sql = try std.fmt.allocPrintSentinel(allocator,
        \\select chunk_hash, size_bytes, reference_count
        \\from ({s})
        \\order by reference_count desc, hex(chunk_hash) asc
        \\limit +?
    , .{rows}, 0);
    defer allocator.free(sql);
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    try stmt.bindInt64(1, @intCast(limit));

    var items: std.ArrayList(TopChunkStats) = .empty;
    errdefer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit(allocator);
    }

    while ((try stmt.step()) == .row) {
        const reference_count: u64 = @intCast(stmt.columnInt64(2));
        const size_bytes = std.math.cast(u64, stmt.columnInt64(1)) orelse return error.ObjectCorrupt;
        try items.append(allocator, .{
            .id_hex = try lowerHexAlloc(allocator, stmt.columnBlob(0)),
            .size_bytes = size_bytes,
            .reference_count = reference_count,
            .loose = reference_count == 0,
        });
    }

    return try items.toOwnedSlice(allocator);
}

/// Min, max and average from SQL whose `{s}` placeholders take a store
/// schema prefix.
fn numericStats(allocator: std.mem.Allocator, db: *zova.Database, comptime fmt: []const u8, args: anytype) !NumericStats {
    const sql = try std.fmt.allocPrintSentinel(allocator, fmt, args, 0);
    defer allocator.free(sql);
    var stmt = try db.prepare(sql);
    defer stmt.deinit();
    return switch (try stmt.step()) {
        .row => .{
            .min = std.math.cast(u64, stmt.columnInt64(0)) orelse return error.ObjectCorrupt,
            .max = std.math.cast(u64, stmt.columnInt64(1)) orelse return error.ObjectCorrupt,
            .avg = stmt.columnDouble(2),
        },
        .done => .{ .min = 0, .max = 0, .avg = 0 },
    };
}
