//! The history identity of a replication-enabled set (format 16,
//! notes/zova-2.0-replication-design.md F10).
//!
//! Main's `_zova_meta` key `history_id` holds 16 random bytes as 32
//! lowercase hexadecimal characters. A set whose `commit_protocol` is
//! `cwal-2-repl` must carry one. The value changes only inside a commit:
//! enabling replication mints it, and so does every operation that starts a
//! new history (F10). A position is (`history_id`, k), and replication
//! envelopes carry the raw 16 bytes (docs/replication-format.md).
//!
//! Validation tolerates a well-formed key on a set without `cwal-2-repl`:
//! enable and disable decide their own crash-safe order (#359).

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

/// Write a fresh random history id into main and return it. The caller owns
/// the transaction: the id changes only together with the commit that
/// starts the new history.
pub fn mint(db: *sqlite.Database) Error!HistoryId {
    var id: HistoryId = undefined;
    sqlite.c.sqlite3_randomness(len, &id);
    const text = format(&id);
    try setAttachedMetadataValue(db, "main", meta_key, &text);
    return id;
}

/// Validate main's history id against its declared protocol: `replicated`
/// requires the key, and any key present must be well formed.
pub fn validate(db: *sqlite.Database, replicated: bool) Error!void {
    const id = try read(db);
    if (replicated and id == null) return error.NotZovaDatabase;
}
