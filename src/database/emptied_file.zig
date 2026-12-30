//! A database file of 0 or 1 byte beside a WAL or a rollback journal with
//! bytes in it (#792). SQLite takes such a file for a new database and
//! deletes both as leftovers of an older one. An empty file also gets there
//! when a copy fails on a full disk, and the real file is then put back
//! without its last commits. So every open of a file that must exist already
//! asks `sideFile` first: `filesystem.openExisting`, `attachExisting` and
//! `openImmutable`, and the CWAL VFS.
//!
//! The browser needs no such check: its package alone has access to the
//! files, which other code cannot replace by name.

const std = @import("std");
const builtin = @import("builtin");
const fault = if (builtin.os.tag == .emscripten) struct {} else @import("../cwal/cwal.zig").fault;

/// SQLite's names, and the WAL of a replicating set's file
/// (cwal/protect.zig).
const suffixes = [_][]const u8{ "-wal", "-zwal", "-journal" };

/// The longest suffix after the longest path.
pub const max_len = std.Io.Dir.max_path_bytes + "-journal".len;

/// The WAL or journal with bytes in it beside a file of 0 or 1 byte at
/// `path` (SQLite's Unix VFS reports a file of 1 byte as empty), else null.
/// Asks only for the files' sizes: it opens neither, since closing one
/// would drop this process's locks on it. `CantOpen` if a check fails: SQLite
/// would delete what is there (#920).
pub fn sideFile(path: []const u8, buffer: *[max_len]u8) error{CantOpen}!?[]const u8 {
    if (comptime builtin.os.tag == .emscripten) return null;
    const io = std.Io.Threaded.global_single_threaded.io();
    const file = try stat(io, path) orelse return null;
    if (file.kind != .file or file.size > 1) return null;
    if (try beside(io, path, buffer)) |found| return found;
    // SQLite follows a link before it names the side files.
    var resolved: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // Windows cannot name every volume's files; there SQLite gets the
    // resolved name.
    const len = std.Io.Dir.cwd().realPathFile(io, path, &resolved) catch |err| return if (missing(err) or builtin.os.tag == .windows) null else error.CantOpen;
    return beside(io, resolved[0..len], buffer);
}

fn beside(io: std.Io, path: []const u8, buffer: *[max_len]u8) error{CantOpen}!?[]const u8 {
    for (suffixes) |suffix| {
        const name = std.fmt.bufPrint(buffer, "{s}{s}", .{ path, suffix }) catch return null;
        const file = try stat(io, name) orelse continue;
        if (file.size != 0) return name;
    }
    return null;
}

fn stat(io: std.Io, path: []const u8) error{CantOpen}!?std.Io.File.Stat {
    const file = if (fault.shouldFail("check-emptied")) error.InputOutput else std.Io.Dir.cwd().statFile(io, path, .{});
    return file catch |err| if (missing(err)) null else error.CantOpen;
}

/// No file has a name that is too long.
fn missing(err: anyerror) bool {
    return err == error.FileNotFound or err == error.NameTooLong or fault.mutated("unsure-emptied");
}
