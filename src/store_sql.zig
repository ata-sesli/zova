//! Which attached schema a SQL vector or graph helper reads.
//!
//! The helpers take an optional store name (`store` argument or hidden
//! column). With a name, they read that bound store: the `default` store of a
//! kind is attached as `<kind>_store`, any other as `<kind>_store_<name>`.
//! Without one they follow the routing of calls that name no store: main's
//! own tables while no store of the kind is attached, else the `default`
//! store. A store that is not attached is `BoundStoreNotFound`.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const Schema = @import("store_schema.zig").Schema;
const isValidStoreName = @import("database/bound_stores.zig").isValidStoreName;
const default_store_name = @import("database/bound_stores.zig").default_store_name;

pub const Error = sqlite.Error || error{ InvalidArgument, BoundStoreNotFound };

/// The schema of store `store` (or of the unnamed route) whose 1.x schema name
/// is `role` (`vector_store` or `graph_store`). Slot 0 marks main; a bound
/// store gets slot 1, which only statement caches read, and SQL helpers use
/// none.
pub fn resolve(db: *sqlite.Database, role: []const u8, store: ?[]const u8) Error!Schema {
    var buffer: [@import("store_schema.zig").max_name_len]u8 = undefined;
    if (store) |name| {
        if (!isValidStoreName(name)) return error.InvalidArgument;
        const schema_name = if (std.mem.eql(u8, name, default_store_name))
            role
        else
            std.fmt.bufPrint(&buffer, "{s}_{s}", .{ role, name }) catch return error.InvalidArgument;
        if (!try isAttached(db, schema_name)) return error.BoundStoreNotFound;
        return Schema.init(schema_name, 1);
    }
    if (try isAttached(db, role)) return Schema.init(role, 1);
    if (try anyNamedAttached(db, role)) return error.BoundStoreNotFound;
    return .main;
}

fn isAttached(db: *sqlite.Database, schema_name: []const u8) Error!bool {
    var stmt = try db.prepare("select 1 from pragma_database_list where name = ?1");
    defer stmt.deinit();
    try stmt.bindText(1, schema_name);
    return try stmt.step() == .row;
}

fn anyNamedAttached(db: *sqlite.Database, role: []const u8) Error!bool {
    var stmt = try db.prepare("select 1 from pragma_database_list where substr(name, 1, ?2) = ?1 || '_'");
    defer stmt.deinit();
    try stmt.bindText(1, role);
    try stmt.bindInt64(2, @intCast(role.len + 1));
    return try stmt.step() == .row;
}
