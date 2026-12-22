//! The size of CWAL's and replication's path buffers.

const std = @import("std");

/// The longest path these take. Zig's own maximum on Windows is 98 KiB, and
/// a few such buffers in the frames of one call overflow a thread's stack,
/// which has 1 MiB there by default. CWAL supports paths of 260 characters
/// there (6.3 of notes/cwal-windows.md), and `os_windows` refuses one of
/// 1024: at most 3 KiB of UTF-8.
pub const max_path_bytes = if (@import("builtin").os.tag == .windows) 4096 else std.Io.Dir.max_path_bytes;
