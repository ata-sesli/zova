//! The history identity of a replication-enabled set (format 16,
//! notes/zova-2.0-replication-design.md F10).
//!
//! Main's `_zova_meta` key `history_id` holds 16 random bytes as 32
//! lowercase hexadecimal characters. A position is (`history_id`, k), and
//! replication envelopes carry the raw 16 bytes
//! (docs/replication-format.md).
//!
//! The node state (`<main>-node`, #402) names the history: enabling
//! replication and every operation that starts a new history (F10) mint it
//! there, without writing main. Main adopts it later in a commit of its own
//! (`cwal_set.adoptHistory`), so the key may lag the node's history, and a
//! set with replication off may keep a stale one: the node state decides.
//! Validation only requires a key present to be well formed.

const std = @import("std");
const sqlite = @import("../sqlite.zig");

const Error = @import("types.zig").Error;
const metadataValueAlloc = @import("metadata.zig").metadataValueAlloc;
const setAttachedMetadataValue = @import("metadata.zig").setAttachedMetadataValue;

/// `_zova_meta` key in main.
pub const meta_key = "history_id";
pub const len = 16;
pub const text_len = 2 * len;

pub const HistoryId = [len]u8;

/// Parse the stored form: exactly 32 lowercase hexadecimal characters.
pub fn parse(text: []const u8) ?HistoryId {
    if (text.len != text_len) return null;
    var id: HistoryId = undefined;
    for (&id, 0..) |*byte, index| {
        const high = lowerHexDigit(text[2 * index]) orelse return null;
        const low = lowerHexDigit(text[2 * index + 1]) orelse return null;
        byte.* = high << 4 | low;
    }
    return id;
}

pub fn format(id: *const HistoryId) [text_len]u8 {
    return std.fmt.bytesToHex(id.*, .lower);
}

fn lowerHexDigit(char: u8) ?u8 {
    return switch (char) {
        '0'...'9' => char - '0',
        'a'...'f' => char - 'a' + 10,
        else => null,
    };
}

/// Main's history id. Null when the key is absent; `NotZovaDatabase` when
/// it is malformed.
pub fn read(db: *sqlite.Database) Error!?HistoryId {
    const value = try metadataValueAlloc(std.heap.c_allocator, db, meta_key) orelse return null;
    defer std.heap.c_allocator.free(value);
    return parse(value) orelse error.NotZovaDatabase;
}

/// Write `id` as main's history id. The caller owns the transaction
/// (history adoption, #402).
pub fn write(db: *sqlite.Database, id: *const HistoryId) Error!void {
    const text = format(id);
    try setAttachedMetadataValue(db, "main", meta_key, &text);
}

/// Validate main's history id: any key present must be well formed.
pub fn validate(db: *sqlite.Database) Error!void {
    _ = try read(db);
}
