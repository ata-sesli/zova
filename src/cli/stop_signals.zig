//! The signals that ask a long-running command to stop: SIGINT and SIGTERM,
//! and on Windows Ctrl-C and Ctrl-Break.

const builtin = @import("builtin");
const std = @import("std");

/// Handlers that call `onStop` until `uninstall`, which puts the earlier
/// ones back. `onStop` must be safe in a signal handler, and on Windows also
/// on another thread.
pub fn StopSignals(comptime onStop: fn () void) type {
    return if (builtin.os.tag == .windows) WindowsStopSignals(onStop) else PosixStopSignals(onStop);
}

fn PosixStopSignals(comptime onStop: fn () void) type {
    return struct {
        previous_int: std.posix.Sigaction,
        previous_term: std.posix.Sigaction,

        const Self = @This();

        fn handle(_: std.posix.SIG) callconv(.c) void {
            onStop();
        }

        pub fn install() Self {
            const action: std.posix.Sigaction = .{
                .handler = .{ .handler = handle },
                .mask = std.posix.sigemptyset(),
                .flags = 0,
            };
            var signals: Self = undefined;
            std.posix.sigaction(.INT, &action, &signals.previous_int);
            std.posix.sigaction(.TERM, &action, &signals.previous_term);
            return signals;
        }

        pub fn uninstall(self: *const Self) void {
            std.posix.sigaction(.INT, &self.previous_int, null);
            std.posix.sigaction(.TERM, &self.previous_term, null);
        }
    };
}

/// The C runtime turns the console's Ctrl-C into SIGINT and Ctrl-Break into
/// SIGBREAK, and runs the handler on a thread of its own. Windows never
/// delivers SIGTERM.
fn WindowsStopSignals(comptime onStop: fn () void) type {
    return struct {
        previous_int: ?*const anyopaque,
        previous_break: ?*const anyopaque,

        const Self = @This();
        const sigint = 2;
        const sigbreak = 21;

        extern "c" fn signal(sig: c_int, handler: ?*const anyopaque) ?*const anyopaque;

        fn handle(sig: c_int) callconv(.c) void {
            // The runtime resets the signal to its default, which ends the
            // process, before it calls the handler.
            _ = signal(sig, &handle);
            onStop();
        }

        pub fn install() Self {
            return .{ .previous_int = signal(sigint, &handle), .previous_break = signal(sigbreak, &handle) };
        }

        pub fn uninstall(self: *const Self) void {
            _ = signal(sigint, self.previous_int);
            _ = signal(sigbreak, self.previous_break);
        }
    };
}
