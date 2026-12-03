//! The SQLite schema one object, vector or graph call reads and writes: main's
//! own tables, or one attached bound store. A value owns copies of its names,
//! so it stays valid however long a reader or writer keeps it; once its store
//! is detached, statements on it fail instead of reaching another store.

const std = @import("std");

/// Longest attached schema name: a kind's 1.x schema name (at most
/// `object_store`), an underscore, and a 32-byte store name.
pub const max_name_len = "object_store_".len + 32;

pub const Schema = struct {
    name_buf: [max_name_len:0]u8 = @splat(0),
    prefix_buf: [max_name_len + 1]u8 = @splat(0),
    len: u8 = 0,
    /// Bound-store slot, or 0 for main. Statement caches key on it.
    slot: u8 = 0,

    pub const main: Schema = init("main", 0);

    pub fn init(name: []const u8, slot: u8) Schema {
        std.debug.assert(name.len != 0 and name.len <= max_name_len);
        var schema: Schema = .{ .len = @intCast(name.len), .slot = slot };
        @memcpy(schema.name_buf[0..name.len], name);
        @memcpy(schema.prefix_buf[0..name.len], name);
        schema.prefix_buf[name.len] = '.';
        return schema;
    }

    pub fn isMain(self: *const Schema) bool {
        return self.slot == 0;
    }

    /// The schema name followed by a dot, for qualifying table names.
    pub fn prefix(self: *const Schema) []const u8 {
        return self.prefix_buf[0 .. @as(usize, self.len) + 1];
    }

    /// The schema name, NUL-terminated for SQLite calls.
    pub fn sqliteName(self: *const Schema) [:0]const u8 {
        return self.name_buf[0..self.len :0];
    }
};
