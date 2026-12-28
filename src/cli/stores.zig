//! Bound-store management and split commands.

const std = @import("std");
const zova = @import("zova");

const CommandContext = @import("types.zig").CommandContext;
const ExitCode = @import("common.zig").ExitCode;
const ObjectStoreAction = @import("types.zig").ObjectStoreAction;
const ObjectStoreCommandArgs = @import("types.zig").ObjectStoreCommandArgs;
const OutputFormat = @import("types.zig").OutputFormat;
const RelocateStoresArgs = @import("types.zig").RelocateStoresArgs;
const SplitCommandArgs = @import("types.zig").SplitCommandArgs;
const SplitRole = @import("types.zig").SplitRole;
const argsContain = @import("parse.zig").argsContain;
const beforeReport = @import("common.zig").beforeReport;
const cli_json_version = @import("common.zig").cli_json_version;
const graphStoreUsageMessage = @import("parse.zig").graphStoreUsageMessage;
const objectStoreUsageMessage = @import("parse.zig").objectStoreUsageMessage;
const openDatabaseWithOptions = @import("common.zig").openDatabaseWithOptions;
const openErrorFormat = @import("render.zig").openErrorFormat;
const parseObjectStoreCommandArgs = @import("parse.zig").parseObjectStoreCommandArgs;
const parseRelocateStoresArgs = @import("parse.zig").parseRelocateStoresArgs;
const parseDropLostStoresArgs = @import("parse.zig").parseDropLostStoresArgs;
const dropLostStoresUsageMessage = @import("parse.zig").dropLostStoresUsageMessage;
const unconfirmed_drop_message = @import("parse.zig").unconfirmed_drop_message;
const DropLostStoresArgs = @import("types.zig").DropLostStoresArgs;
const parseSplitCommandArgs = @import("parse.zig").parseSplitCommandArgs;
const parseStoreMove = @import("parse.zig").parseStoreMove;
const invalid_store_move_message = @import("parse.zig").invalid_store_move_message;
const relocateStoresUsageMessage = @import("parse.zig").relocateStoresUsageMessage;
const readWriteErrorFormat = @import("render.zig").readWriteErrorFormat;
const scalarU64 = @import("common.zig").scalarU64;
const splitUsageMessage = @import("parse.zig").splitUsageMessage;
const usageErrorFormat = @import("render.zig").usageErrorFormat;
const vectorStoreUsageMessage = @import("parse.zig").vectorStoreUsageMessage;
const writeErrorLine = @import("render.zig").writeErrorLine;
const writeJsonErrorWithKind = @import("render.zig").writeJsonErrorWithKind;
const writeJsonErrorWithKindAndMessage = @import("render.zig").writeJsonErrorWithKindAndMessage;
const writeJsonString = @import("render.zig").writeJsonString;
const writeJsonStringFormat = @import("render.zig").writeJsonStringFormat;

pub fn splitCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseSplitCommandArgs(args) catch |err| {
        const format: OutputFormat = if (argsContain(args, "--json")) .json else .text;
        return usageErrorFormat(stderr, "split", format, splitUsageMessage(err));
    };

    const main_z = try allocator.dupeSentinel(u8, parsed.main_path, 0);
    defer allocator.free(main_z);
    const store_z = try allocator.dupeSentinel(u8, parsed.store_path, 0);
    defer allocator.free(store_z);

    var db = openDatabaseWithOptions(ctx, main_z, .{}) catch |err| return readWriteErrorFormat(stderr, "split", parsed.format, parsed.main_path, err, openErrorFormat);
    defer db.deinit();

    switch (parsed.role) {
        .objects => {
            const split = db.splitNamedStore(.object, parsed.name, store_z) catch |err| return readWriteErrorFormat(stderr, "split", parsed.format, parsed.main_path, err, splitErrorFormat);
            const result = split.object;
            try writeSplitObjectSuccess(stdout, parsed, result);
        },
        .vectors => {
            const split = db.splitNamedStore(.vector, parsed.name, store_z) catch |err| return readWriteErrorFormat(stderr, "split", parsed.format, parsed.main_path, err, splitErrorFormat);
            const result = split.vector;
            try writeSplitVectorSuccess(stdout, parsed, result);
        },
        .graphs => {
            const split = db.splitNamedStore(.graph, parsed.name, store_z) catch |err| return readWriteErrorFormat(stderr, "split", parsed.format, parsed.main_path, err, splitErrorFormat);
            const result = split.graph;
            try writeSplitGraphSuccess(stdout, parsed, result);
        },
    }
    return ExitCode.ok;
}

/// `relocate-stores`: save the new paths of stores whose files were moved, so
/// that a CWAL set opens again. It opens the set itself: no command can open
/// a set with a missing store.
pub fn relocateStoresCommand(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const command = "relocate-stores";
    const parsed = parseRelocateStoresArgs(args) catch |err| {
        const format: OutputFormat = if (argsContain(args, "--json")) .json else .text;
        return usageErrorFormat(stderr, command, format, relocateStoresUsageMessage(err));
    };

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var moves: std.ArrayList(zova.StoreMove) = .empty;
    for (parsed.moves) |arg| {
        if (std.mem.eql(u8, arg, "--json")) continue;
        const move = parseStoreMove(arg) orelse return usageErrorFormat(stderr, command, parsed.format, invalid_store_move_message);
        try moves.append(arena.allocator(), .{ .kind = move.kind, .name = move.name, .path = try arena.allocator().dupeSentinel(u8, move.path, 0) });
    }

    const main_z = try arena.allocator().dupeSentinel(u8, parsed.main_path, 0);
    const result = zova.Database.relocateStores(main_z, moves.items, .{}) catch |err| return readWriteErrorFormat(stderr, command, parsed.format, parsed.main_path, err, splitErrorFormat);
    try writeRelocateStoresSuccess(stdout, parsed, moves.items, result);
    return ExitCode.ok;
}

const unproven_message = "nothing shows that this file is the newest copy of the store; if an older copy exists elsewhere, compare them before writing, and check that a -wal or -zwal file beside it is its own";

fn writeRelocateStoresSuccess(stdout: *std.Io.Writer, parsed: RelocateStoresArgs, moves: []const zova.StoreMove, result: zova.RelocateResult) !void {
    switch (parsed.format) {
        .text => {
            try stdout.print("relocate-stores: ok\nmain_path: {s}\n", .{parsed.main_path});
            try writeMovesText(stdout, moves, result.unproven);
        },
        .json => {
            try stdout.print("{{\n  \"cli_json_version\": {d},\n  \"status\": \"ok\",\n  \"command\": \"relocate-stores\",\n  \"main_path\": ", .{cli_json_version});
            try writeJsonString(stdout, parsed.main_path);
            try stdout.writeAll(",\n  \"stores\": [");
            try writeMovesJson(stdout, moves, result.unproven);
            try stdout.writeAll("]\n}\n");
        },
    }
}

fn writeMovesText(stdout: *std.Io.Writer, moves: []const zova.StoreMove, unproven_moves: u32) !void {
    for (moves, 0..) |move, index| {
        const unproven = unproven_moves >> @intCast(index) & 1 != 0;
        try stdout.print("store: kind={s} name={s} path={s} proven={}\n", .{ @tagName(move.kind), move.name, move.path, !unproven });
        if (unproven) try stdout.print("warning: {s}: " ++ unproven_message ++ "\n", .{move.path});
    }
}

/// The items of a JSON array, up to its closing bracket.
fn writeMovesJson(stdout: *std.Io.Writer, moves: []const zova.StoreMove, unproven_moves: u32) !void {
    for (moves, 0..) |move, index| {
        const unproven = unproven_moves >> @intCast(index) & 1 != 0;
        try stdout.print("{s}\n    {{\"kind\": \"{s}\", \"name\": ", .{ if (index == 0) "" else ",", @tagName(move.kind) });
        try writeJsonString(stdout, move.name);
        try stdout.writeAll(", \"path\": ");
        try writeJsonString(stdout, move.path);
        try stdout.print(", \"proven\": {}", .{!unproven});
        if (unproven) try stdout.writeAll(", \"warning\": \"" ++ unproven_message ++ "\"");
        try stdout.writeAll("}");
    }
    if (moves.len != 0) try stdout.writeAll("\n  ");
}

/// `drop-lost-stores`: remove stores whose files are lost, so that a CWAL set
/// opens again without them. It opens the set itself, as `relocate-stores`.
pub fn dropLostStoresCommand(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const command = "drop-lost-stores";
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const parsed = parseDropLostStoresArgs(arena.allocator(), args) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const format: OutputFormat = if (argsContain(args, "--json")) .json else .text;
        return usageErrorFormat(stderr, command, format, dropLostStoresUsageMessage(err));
    };
    if (!parsed.confirmed) return usageErrorFormat(stderr, command, parsed.format, unconfirmed_drop_message);

    const main_z = try arena.allocator().dupeSentinel(u8, parsed.main_path, 0);
    const result = zova.Database.dropLostStores(arena.allocator(), main_z, parsed.stores, .{
        .confirm_data_loss = true,
        .prepared = parsed.prepared,
        .moves = parsed.moves,
    }) catch |err| return readWriteErrorFormat(stderr, command, parsed.format, parsed.main_path, err, splitErrorFormat);
    try writeDropLostStoresSuccess(stdout, parsed, result);
    return ExitCode.ok;
}

const dropped_message = "all data of these stores is given up; references to them elsewhere in the set stay";

fn writeDropLostStoresSuccess(stdout: *std.Io.Writer, parsed: DropLostStoresArgs, result: zova.DropLostStoresResult) !void {
    switch (parsed.format) {
        .text => {
            try stdout.print("drop-lost-stores: ok\nmain_path: {s}\n", .{parsed.main_path});
            for (result.dropped.items) |info| try stdout.print("dropped: kind={s} name={s} path={s}\n", .{ @tagName(info.kind), info.name, info.path });
            try stdout.writeAll("warning: " ++ dropped_message ++ "\n");
            try writeMovesText(stdout, parsed.moves, result.unproven);
            for (parsed.prepared) |choice| try stdout.print("prepared: {x} decision={s}\n", .{ &choice.xid, @tagName(choice.decision) });
        },
        .json => {
            try stdout.print("{{\n  \"cli_json_version\": {d},\n  \"status\": \"ok\",\n  \"command\": \"drop-lost-stores\",\n  \"main_path\": ", .{cli_json_version});
            try writeJsonString(stdout, parsed.main_path);
            try stdout.writeAll(",\n  \"dropped\": [");
            for (result.dropped.items, 0..) |info, index| {
                try stdout.print("{s}\n    {{\"kind\": \"{s}\", \"name\": ", .{ if (index == 0) "" else ",", @tagName(info.kind) });
                try writeJsonString(stdout, info.name);
                try stdout.writeAll(", \"path\": ");
                try writeJsonString(stdout, info.path);
                try stdout.writeAll("}");
            }
            try stdout.writeAll("\n  ],\n  \"warning\": \"" ++ dropped_message ++ "\",\n  \"stores\": [");
            try writeMovesJson(stdout, parsed.moves, result.unproven);
            try stdout.writeAll("],\n  \"prepared\": [");
            for (parsed.prepared, 0..) |choice, index| {
                try stdout.print("{s}{{\"id\": \"{x}\", \"decision\": \"{s}\"}}", .{ if (index == 0) "" else ", ", &choice.xid, @tagName(choice.decision) });
            }
            try stdout.writeAll("]\n}\n");
        },
    }
}

fn splitErrorFormat(stderr: *std.Io.Writer, command: []const u8, format: OutputFormat, err: anyerror) !u8 {
    switch (format) {
        .text => try writeErrorLine(stderr, "{s}: failed", .{command}, err),
        .json => try writeJsonErrorWithKind(stderr, command, "operation failed", err),
    }
    return ExitCode.open;
}

pub fn objectStoreCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseObjectStoreCommandArgs(args) catch |err| {
        const format: OutputFormat = if (argsContain(args, "--json")) .json else .text;
        return usageErrorFormat(stderr, "object-store", format, objectStoreUsageMessage(err));
    };

    const command_name = objectStoreCommandName(parsed.action);
    switch (parsed.action) {
        .create => {
            const store_path = parsed.store_path.?;
            const store_z = try allocator.dupeSentinel(u8, store_path, 0);
            defer allocator.free(store_z);

            zova.createObjectStore(store_z) catch |err| return objectStoreErrorFormat(stderr, command_name, parsed.format, err);
            try writeObjectStoreSuccess(stdout, parsed.format, command_name, null, store_path, null, true, true, null);
            return ExitCode.ok;
        },
        .bind, .info, .unbind => return storeAction(ctx, allocator, parsed, .object, .objects, command_name, stdout, stderr),
    }
}

pub fn vectorStoreCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseObjectStoreCommandArgs(args) catch |err| {
        const format: OutputFormat = if (argsContain(args, "--json")) .json else .text;
        return usageErrorFormat(stderr, "vector-store", format, vectorStoreUsageMessage(err));
    };

    const command_name = vectorStoreCommandName(parsed.action);
    switch (parsed.action) {
        .create => {
            const store_path = parsed.store_path.?;
            const store_z = try allocator.dupeSentinel(u8, store_path, 0);
            defer allocator.free(store_z);

            zova.createVectorStore(store_z) catch |err| return objectStoreErrorFormat(stderr, command_name, parsed.format, err);
            try writeObjectStoreSuccess(stdout, parsed.format, command_name, null, store_path, null, true, true, null);
            return ExitCode.ok;
        },
        .bind, .info, .unbind => return storeAction(ctx, allocator, parsed, .vector, .vectors, command_name, stdout, stderr),
    }
}

pub fn graphStoreCommand(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const parsed = parseObjectStoreCommandArgs(args) catch |err| {
        const format: OutputFormat = if (argsContain(args, "--json")) .json else .text;
        return usageErrorFormat(stderr, "graph-store", format, graphStoreUsageMessage(err));
    };

    const command_name = graphStoreCommandName(parsed.action);
    switch (parsed.action) {
        .create => {
            const store_path = parsed.store_path.?;
            const store_z = try allocator.dupeSentinel(u8, store_path, 0);
            defer allocator.free(store_z);
            zova.createGraphStore(store_z) catch |err| return objectStoreErrorFormat(stderr, command_name, parsed.format, err);
            try writeObjectStoreSuccess(stdout, parsed.format, command_name, null, store_path, null, true, true, null);
            return ExitCode.ok;
        },
        .bind, .info, .unbind => return storeAction(ctx, allocator, parsed, .graph, .graphs, command_name, stdout, stderr),
    }
}

/// bind, info and unbind of a store of `kind`: the store `--name` names, or
/// `default` without it. info without `--name` lists every store of the kind
/// (#299).
fn storeAction(
    ctx: CommandContext,
    allocator: std.mem.Allocator,
    parsed: ObjectStoreCommandArgs,
    kind: zova.StoreKind,
    role: SplitRole,
    command_name: []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const main_path = parsed.main_path.?;
    const main_z = try allocator.dupeSentinel(u8, main_path, 0);
    defer allocator.free(main_z);
    const name = parsed.name orelse "default";
    switch (parsed.action) {
        .create => unreachable,
        .bind => {
            const store_path = parsed.store_path.?;
            const store_z = try allocator.dupeSentinel(u8, store_path, 0);
            defer allocator.free(store_z);
            var db = openDatabaseWithOptions(ctx, main_z, .{}) catch |err| return readWriteErrorFormat(stderr, command_name, parsed.format, main_path, err, openErrorFormat);
            defer db.deinit();
            db.bindNamedStore(kind, name, store_z) catch |err| {
                beforeReport();
                if (err == error.BoundStoreExists and (needsSplit(&db, allocator, kind) catch false)) return boundStoreMigrationRequiredFormat(stderr, command_name, parsed.format, role, main_path, store_path);
                return readWriteErrorFormat(stderr, command_name, parsed.format, main_path, err, objectStoreErrorFormat);
            };
            beforeReport();
            // The bind is done, whatever this read finds: another process can
            // have unbound the store, or bound another one by its name (#796).
            var info = db.namedStoreInfo(allocator, kind, name) catch null;
            defer if (info) |*store| store.deinit(allocator);
            const store_id: ?[]const u8 = if (info) |store| if (std.mem.eql(u8, store.path, store_path)) store.store_id else null else null;
            try writeObjectStoreSuccess(stdout, parsed.format, command_name, main_path, store_path, store_id, false, true, null);
        },
        .info => {
            var db = openDatabaseWithOptions(ctx, main_z, .{ .read_only = true }) catch |err| return openErrorFormat(stderr, command_name, parsed.format, err);
            defer db.deinit();
            var stores = try db.listStoresWithoutEpochs(allocator);
            defer stores.deinit(allocator);
            if (parsed.name != null) {
                for (stores.items) |store| {
                    if (store.kind != kind or !std.mem.eql(u8, store.name, name)) continue;
                    try writeObjectStoreSuccess(stdout, parsed.format, command_name, main_path, store.path, store.store_id, false, true, name);
                    break;
                } else try writeObjectStoreSuccess(stdout, parsed.format, command_name, main_path, null, null, false, false, name);
            } else {
                try writeStoreListSuccess(stdout, parsed.format, command_name, main_path, kind, stores.items);
            }
        },
        .unbind => {
            var db = openDatabaseWithOptions(ctx, main_z, .{}) catch |err| return readWriteErrorFormat(stderr, command_name, parsed.format, main_path, err, openErrorFormat);
            defer db.deinit();
            db.unbindNamedStore(kind, name) catch |err| return readWriteErrorFormat(stderr, command_name, parsed.format, main_path, err, objectStoreErrorFormat);
            try writeObjectStoreSuccess(stdout, parsed.format, command_name, main_path, null, null, false, false, null);
        },
    }
    return ExitCode.ok;
}

/// info without `--name` (#299): the top-level fields describe the `default`
/// store as before, `bound` included, so a script written for one store per
/// kind keeps working. `stores` then lists every store of `kind` in slot
/// order, `default` included; it is empty when none is bound.
fn writeStoreListSuccess(
    stdout: *std.Io.Writer,
    format: OutputFormat,
    command: []const u8,
    main_path: []const u8,
    kind: zova.StoreKind,
    stores: []const zova.StoreInfo,
) !void {
    var default_store: ?*const zova.StoreInfo = null;
    for (stores) |*store| {
        if (store.kind == kind and std.mem.eql(u8, store.name, "default")) default_store = store;
    }
    const bound = default_store != null;
    switch (format) {
        .text => {
            try stdout.print("{s}: ok\n", .{command});
            try stdout.print("main_path: {s}\n", .{main_path});
            if (default_store) |store| {
                try stdout.print("path: {s}\n", .{store.path});
                try stdout.print("store_id: {s}\n", .{store.store_id});
            }
            try stdout.print("bound: {}\n", .{bound});
            for (stores) |store| {
                if (store.kind != kind) continue;
                try stdout.print("store: name={s} slot={d} path={s} store_id={s}\n", .{ store.name, store.slot, store.path, store.store_id });
            }
        },
        .json => {
            try stdout.writeAll("{\n");
            try stdout.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
            try stdout.writeAll("  \"status\": \"ok\",\n  \"command\": ");
            try writeJsonString(stdout, command);
            try stdout.writeAll(",\n  \"main_path\": ");
            try writeJsonString(stdout, main_path);
            if (default_store) |store| {
                try stdout.writeAll(",\n  \"path\": ");
                try writeJsonString(stdout, store.path);
                try stdout.writeAll(",\n  \"store_id\": ");
                try writeJsonString(stdout, store.store_id);
            }
            try stdout.print(",\n  \"created\": false,\n  \"bound\": {},\n  \"stores\": [", .{bound});
            var first = true;
            for (stores) |store| {
                if (store.kind != kind) continue;
                try stdout.writeAll(if (first) "\n    {\"name\": " else ",\n    {\"name\": ");
                first = false;
                try writeJsonString(stdout, store.name);
                try stdout.print(", \"slot\": {d}, \"path\": ", .{store.slot});
                try writeJsonString(stdout, store.path);
                try stdout.writeAll(", \"store_id\": ");
                try writeJsonString(stdout, store.store_id);
                try stdout.writeAll("}");
            }
            try stdout.writeAll(if (first) "]\n}\n" else "\n  ]\n}\n");
        },
    }
}

fn objectStoreCommandName(action: ObjectStoreAction) []const u8 {
    return switch (action) {
        .create => "object-store-create",
        .bind => "object-store-bind",
        .info => "object-store-info",
        .unbind => "object-store-unbind",
    };
}

fn vectorStoreCommandName(action: ObjectStoreAction) []const u8 {
    return switch (action) {
        .create => "vector-store-create",
        .bind => "vector-store-bind",
        .info => "vector-store-info",
        .unbind => "vector-store-unbind",
    };
}

fn graphStoreCommandName(action: ObjectStoreAction) []const u8 {
    return switch (action) {
        .create => "graph-store-create",
        .bind => "graph-store-bind",
        .info => "graph-store-info",
        .unbind => "graph-store-unbind",
    };
}

fn objectStoreErrorFormat(stderr: *std.Io.Writer, command: []const u8, format: OutputFormat, err: anyerror) !u8 {
    switch (format) {
        .text => {
            try writeErrorLine(stderr, "{s}: failed", .{command}, err);
            if (err == error.BoundStoreLimit) try stderr.writeAll(bound_store_limit_message ++ "\n");
        },
        .json => if (err == error.BoundStoreLimit)
            try writeJsonErrorWithKindAndMessage(stderr, command, "operation failed", @errorName(err), bound_store_limit_message)
        else
            try writeJsonErrorWithKind(stderr, command, "operation failed", err),
    }
    return ExitCode.open;
}

/// `BoundStoreLimit` (#299), as `ZOVA_BOUND_STORE_LIMIT` documents it.
const bound_store_limit_message = "every bound-store slot is taken: a database binds at most 30 stores; unbind a store first, retrying the same bind does not help";

/// For a bind that failed with `BoundStoreExists`: whether main holds data of
/// `kind` and no store of the kind is bound, so that `zova split` helps.
/// Otherwise the store, or its file, is or was already bound. The data is read
/// first, so that a store that another process splits off or binds in between
/// is seen.
fn needsSplit(db: *zova.Database, allocator: std.mem.Allocator, kind: zova.StoreKind) !bool {
    const held = try scalarU64(db, switch (kind) {
        .object => "select exists(select 1 from main._zova_objects) or exists(select 1 from main._zova_chunks) or exists(select 1 from main._zova_object_chunks)",
        .vector => "select exists(select 1 from main._zova_vector_collections) or exists(select 1 from main._zova_vectors)",
        .graph => "select exists(select 1 from main._zova_graphs) or exists(select 1 from main._zova_graph_nodes) or exists(select 1 from main._zova_graph_edge_types) or exists(select 1 from main._zova_graph_edges)",
    });
    return held != 0 and !try kindHasStore(db, allocator, kind);
}

fn kindHasStore(db: *zova.Database, allocator: std.mem.Allocator, kind: zova.StoreKind) !bool {
    var stores = try db.listStoresWithoutEpochs(allocator);
    defer stores.deinit(allocator);
    for (stores.items) |store| {
        if (store.kind == kind) return true;
    }
    return false;
}

fn boundStoreMigrationRequiredFormat(
    stderr: *std.Io.Writer,
    command: []const u8,
    format: OutputFormat,
    role: SplitRole,
    main_path: []const u8,
    store_path: []const u8,
) !u8 {
    const role_flag = splitRoleFlag(role);
    switch (format) {
        .text => {
            try stderr.print("{s}: failed: BoundStoreExists\n", .{command});
            try stderr.print("main database already contains {s} storage; run zova split {s} {s} {s}\n", .{
                splitRoleStorageName(role),
                role_flag,
                main_path,
                store_path,
            });
        },
        .json => {
            try stderr.writeAll("{\n");
            try stderr.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
            try stderr.writeAll("  \"status\": \"error\",\n");
            try stderr.writeAll("  \"command\": ");
            try writeJsonString(stderr, command);
            try stderr.writeAll(",\n  \"kind\": \"split required\",\n");
            try stderr.writeAll("  \"error\": \"BoundStoreExists\",\n");
            try stderr.writeAll("  \"suggested_command\": ");
            try writeJsonStringFormat(stderr, "zova split {s} {s} {s}", .{ role_flag, main_path, store_path });
            try stderr.writeAll("\n}\n");
        },
    }
    return ExitCode.open;
}

fn writeSplitObjectSuccess(stdout: *std.Io.Writer, parsed: SplitCommandArgs, result: zova.SplitObjectStoreResult) !void {
    switch (parsed.format) {
        .text => {
            try stdout.writeAll("split: ok\n");
            try stdout.writeAll("role: objects\n");
            try stdout.print("name: {s}\n", .{parsed.name});
            try stdout.print("main_path: {s}\n", .{parsed.main_path});
            try stdout.print("store_path: {s}\n", .{parsed.store_path});
            try stdout.print("copied_objects: {d}\n", .{result.copied.objects});
            try stdout.print("copied_chunks: {d}\n", .{result.copied.chunks});
            try stdout.print("copied_manifest_rows: {d}\n", .{result.copied.manifest_rows});
            try stdout.print("cleared_objects: {d}\n", .{result.cleared.objects});
            try stdout.print("cleared_chunks: {d}\n", .{result.cleared.chunks});
            try stdout.print("cleared_manifest_rows: {d}\n", .{result.cleared.manifest_rows});
            try stdout.print("verified: {}\n", .{result.verified});
        },
        .json => {
            try writeSplitJsonHeader(stdout, parsed, result.store_id, result.bound_set_id, result.verified);
            try stdout.writeAll(",\n  \"copied\": {\n");
            try stdout.print("    \"objects\": {d},\n", .{result.copied.objects});
            try stdout.print("    \"chunks\": {d},\n", .{result.copied.chunks});
            try stdout.print("    \"manifest_rows\": {d}\n", .{result.copied.manifest_rows});
            try stdout.writeAll("  },\n  \"cleared\": {\n");
            try stdout.print("    \"objects\": {d},\n", .{result.cleared.objects});
            try stdout.print("    \"chunks\": {d},\n", .{result.cleared.chunks});
            try stdout.print("    \"manifest_rows\": {d}\n", .{result.cleared.manifest_rows});
            try stdout.writeAll("  }\n}\n");
        },
    }
}

fn writeSplitVectorSuccess(stdout: *std.Io.Writer, parsed: SplitCommandArgs, result: zova.SplitVectorStoreResult) !void {
    switch (parsed.format) {
        .text => {
            try stdout.writeAll("split: ok\n");
            try stdout.writeAll("role: vectors\n");
            try stdout.print("name: {s}\n", .{parsed.name});
            try stdout.print("main_path: {s}\n", .{parsed.main_path});
            try stdout.print("store_path: {s}\n", .{parsed.store_path});
            try stdout.print("copied_vector_collections: {d}\n", .{result.copied.vector_collections});
            try stdout.print("copied_vectors: {d}\n", .{result.copied.vectors});
            try stdout.print("cleared_vector_collections: {d}\n", .{result.cleared.vector_collections});
            try stdout.print("cleared_vectors: {d}\n", .{result.cleared.vectors});
            try stdout.print("verified: {}\n", .{result.verified});
        },
        .json => {
            try writeSplitJsonHeader(stdout, parsed, result.store_id, result.bound_set_id, result.verified);
            try stdout.writeAll(",\n  \"copied\": {\n");
            try stdout.print("    \"vector_collections\": {d},\n", .{result.copied.vector_collections});
            try stdout.print("    \"vectors\": {d}\n", .{result.copied.vectors});
            try stdout.writeAll("  },\n  \"cleared\": {\n");
            try stdout.print("    \"vector_collections\": {d},\n", .{result.cleared.vector_collections});
            try stdout.print("    \"vectors\": {d}\n", .{result.cleared.vectors});
            try stdout.writeAll("  }\n}\n");
        },
    }
}

fn writeSplitGraphSuccess(stdout: *std.Io.Writer, parsed: SplitCommandArgs, result: zova.SplitGraphStoreResult) !void {
    switch (parsed.format) {
        .text => {
            try stdout.writeAll("split: ok\n");
            try stdout.writeAll("role: graphs\n");
            try stdout.print("name: {s}\n", .{parsed.name});
            try stdout.print("main_path: {s}\n", .{parsed.main_path});
            try stdout.print("store_path: {s}\n", .{parsed.store_path});
            try stdout.print("copied_graphs: {d}\n", .{result.copied.graphs});
            try stdout.print("copied_nodes: {d}\n", .{result.copied.nodes});
            try stdout.print("copied_edges: {d}\n", .{result.copied.edges});
            try stdout.print("cleared_graphs: {d}\n", .{result.cleared.graphs});
            try stdout.print("cleared_nodes: {d}\n", .{result.cleared.nodes});
            try stdout.print("cleared_edges: {d}\n", .{result.cleared.edges});
            try stdout.print("verified: {}\n", .{result.verified});
        },
        .json => {
            try writeSplitJsonHeader(stdout, parsed, result.store_id, result.bound_set_id, result.verified);
            try stdout.writeAll(",\n  \"copied\": {\n");
            try stdout.print("    \"graphs\": {d},\n", .{result.copied.graphs});
            try stdout.print("    \"nodes\": {d},\n", .{result.copied.nodes});
            try stdout.print("    \"edges\": {d}\n", .{result.copied.edges});
            try stdout.writeAll("  },\n  \"cleared\": {\n");
            try stdout.print("    \"graphs\": {d},\n", .{result.cleared.graphs});
            try stdout.print("    \"nodes\": {d},\n", .{result.cleared.nodes});
            try stdout.print("    \"edges\": {d}\n", .{result.cleared.edges});
            try stdout.writeAll("  }\n}\n");
        },
    }
}

fn writeSplitJsonHeader(
    stdout: *std.Io.Writer,
    parsed: SplitCommandArgs,
    store_id: [64]u8,
    bound_set_id: [64]u8,
    verified: bool,
) !void {
    try stdout.writeAll("{\n");
    try stdout.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
    try stdout.writeAll("  \"status\": \"ok\",\n");
    try stdout.writeAll("  \"command\": \"split\",\n");
    try stdout.writeAll("  \"role\": ");
    try writeJsonString(stdout, splitRoleJsonName(parsed.role));
    try stdout.writeAll(",\n  \"name\": ");
    try writeJsonString(stdout, parsed.name);
    try stdout.writeAll(",\n  \"main_path\": ");
    try writeJsonString(stdout, parsed.main_path);
    try stdout.writeAll(",\n  \"store_path\": ");
    try writeJsonString(stdout, parsed.store_path);
    try stdout.writeAll(",\n  \"created\": true,\n");
    try stdout.writeAll("  \"bound\": true,\n");
    try stdout.print("  \"verified\": {},\n", .{verified});
    try stdout.writeAll("  \"store_id\": ");
    try writeJsonString(stdout, store_id[0..]);
    try stdout.writeAll(",\n  \"bound_set_id\": ");
    try writeJsonString(stdout, bound_set_id[0..]);
}

fn splitRoleJsonName(role: SplitRole) []const u8 {
    return switch (role) {
        .objects => "objects",
        .vectors => "vectors",
        .graphs => "graphs",
    };
}

fn splitRoleFlag(role: SplitRole) []const u8 {
    return switch (role) {
        .objects => "--objects",
        .vectors => "--vectors",
        .graphs => "--graphs",
    };
}

fn splitRoleStorageName(role: SplitRole) []const u8 {
    return switch (role) {
        .objects => "object",
        .vectors => "vector",
        .graphs => "graph",
    };
}

fn writeObjectStoreSuccess(
    stdout: *std.Io.Writer,
    format: OutputFormat,
    command: []const u8,
    main_path: ?[]const u8,
    store_path: ?[]const u8,
    store_id: ?[]const u8,
    created: bool,
    bound: bool,
    name: ?[]const u8,
) !void {
    switch (format) {
        .text => {
            try stdout.print("{s}: ok\n", .{command});
            if (main_path) |value| try stdout.print("main_path: {s}\n", .{value});
            if (name) |value| try stdout.print("name: {s}\n", .{value});
            if (store_path) |value| try stdout.print("path: {s}\n", .{value});
            if (store_id) |value| try stdout.print("store_id: {s}\n", .{value});
            if (created) try stdout.writeAll("created: true\n");
            try stdout.print("bound: {}\n", .{bound});
        },
        .json => {
            try stdout.writeAll("{\n");
            try stdout.print("  \"cli_json_version\": {d},\n", .{cli_json_version});
            try stdout.writeAll("  \"status\": \"ok\",\n");
            try stdout.writeAll("  \"command\": ");
            try writeJsonString(stdout, command);
            if (main_path) |value| {
                try stdout.writeAll(",\n  \"main_path\": ");
                try writeJsonString(stdout, value);
            }
            if (name) |value| {
                try stdout.writeAll(",\n  \"name\": ");
                try writeJsonString(stdout, value);
            }
            if (store_path) |value| {
                try stdout.writeAll(",\n  \"path\": ");
                try writeJsonString(stdout, value);
            }
            if (store_id) |value| {
                try stdout.writeAll(",\n  \"store_id\": ");
                try writeJsonString(stdout, value);
            }
            try stdout.print(",\n  \"created\": {},\n  \"bound\": {}\n", .{ created, bound });
            try stdout.writeAll("}\n");
        },
    }
}
