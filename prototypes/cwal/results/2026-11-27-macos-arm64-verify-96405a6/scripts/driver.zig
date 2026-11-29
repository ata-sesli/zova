//! Temporary verification driver (external worktree only, never committed).
//! VERIFY_MODE = setup | plain | hold | commit | enable, VERIFY_DIR = directory.
const std = @import("std");
const zova = @import("zova.zig");
const Database = zova.Database;

fn env(name: [*:0]const u8) ?[:0]const u8 {
    const v = std.c.getenv(name) orelse return null;
    return std.mem.span(v);
}
fn mark(comptime s: []const u8) void {
    std.debug.print("==MARK " ++ s ++ "\n", .{});
}
fn createWalSet(main: [:0]const u8, store: [:0]const u8) !void {
    try zova.createVectorStore(store);
    var db = try Database.create(main);
    defer db.deinit();
    try db.bindVectorStore(store);
    _ = try db.setJournalMode(.wal);
    try db.exec("create table t(x)");
}
fn crossCommit(db: *Database, i: usize) !void {
    var sql: [96]u8 = undefined;
    var id: [32]u8 = undefined;
    try db.begin();
    try db.exec(try std.fmt.bufPrintSentinel(&sql, "insert into t values ({d})", .{i}, 0));
    try db.putVector("v", try std.fmt.bufPrint(&id, "{d}", .{i}), .{ .f32 = &.{ 1, 2 } });
    try db.commit();
}

test "VERIFY driver" {
    const mode = env("VERIFY_MODE") orelse return error.SkipZigTest;
    const dir = env("VERIFY_DIR").?;
    var mb: [1024]u8 = undefined;
    var sb: [1024]u8 = undefined;
    var fb: [1024]u8 = undefined;
    const main = try std.fmt.bufPrintSentinel(&mb, "{s}/main.zova", .{dir}, 0);
    const store = try std.fmt.bufPrintSentinel(&sb, "{s}/store.zova", .{dir}, 0);
    if (std.mem.eql(u8, mode, "setup") or std.mem.eql(u8, mode, "plain")) {
        try createWalSet(main, store);
        var db = try Database.open(main);
        defer db.deinit();
        if (std.mem.eql(u8, mode, "setup")) try db.setCommitProtocol(.cwal);
        try db.createVectorCollection("v", .{ .dimensions = 2, .metric = .l2 });
        for (0..20) |i| try crossCommit(&db, i);
        std.debug.print("==DONE {s} protocol={s}\n", .{ mode, @tagName(db.commitProtocol()) });
    } else if (std.mem.eql(u8, mode, "hold")) {
        var db = try Database.open(main);
        defer db.deinit();
        try crossCommit(&db, 1000);
        const ready = try std.fmt.bufPrintSentinel(&fb, "{s}/ready", .{dir}, 0);
        const fd = std.c.open(ready.ptr, .{ .CREAT = true, .ACCMODE = .WRONLY }, @as(std.c.mode_t, 0o644));
        _ = std.c.close(fd);
        var stop_buf: [1024]u8 = undefined;
        const stop = try std.fmt.bufPrintSentinel(&stop_buf, "{s}/stop", .{dir}, 0);
        while (std.c.access(stop.ptr, 0) != 0) {
            var ts: std.c.timespec = .{ .sec = 0, .nsec = 50_000_000 };
            _ = std.c.nanosleep(&ts, null);
        }
        try crossCommit(&db, 1001);
        std.debug.print("==DONE hold: writer committed after the inspections, protocol={s}\n", .{@tagName(db.commitProtocol())});
    } else if (std.mem.eql(u8, mode, "commit")) {
        var db = try Database.open(main);
        defer db.deinit();
        try crossCommit(&db, 2000); // warm: statements prepared, WAL headers written
        mark("commit-begin");
        try crossCommit(&db, 2001);
        mark("commit-end");
    } else if (std.mem.eql(u8, mode, "enable")) {
        try createWalSet(main, store);
        var db = try Database.open(main);
        defer db.deinit();
        mark("enable-begin");
        try db.setCommitProtocol(.cwal);
        mark("enable-end");
    } else return error.BadMode;
}
