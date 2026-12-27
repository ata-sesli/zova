//! #824: what a check of the schemas costs at the start of a write.
//! <binary> <empty dir> <files>: prints the median and p95 in microseconds.
const std = @import("std");
const zova = @import("zova");
const allocator = std.heap.c_allocator;
fn now() i96 {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds;
}
const Between = enum { nothing, one, all };
const What = enum { write, kv, immediate, begin };
pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    _ = args.next();
    const dir = args.next().?;
    const files = try std.fmt.parseInt(usize, args.next().?, 10);
    const rounds: usize = if (args.next()) |n| try std.fmt.parseInt(usize, n, 10) else 2000;
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/main.zova", .{dir}, 0);
    {
        var made = try zova.Database.create(path);
        defer made.deinit();
        for (1..files) |i| {
            const store = try std.fmt.allocPrintSentinel(allocator, "{s}/s{d}.zova", .{ dir, i }, 0);
            const name = try std.fmt.allocPrintSentinel(allocator, "s{d}", .{i}, 0);
            try zova.createVectorStore(store);
            try made.bindNamedStore(.vector, name, store);
        }
    }
    var a = try zova.Database.open(path);
    defer a.deinit();
    var b = try zova.Database.open(path);
    defer b.deinit();
    // The schema name of each store, as SQLite has it.
    var names: std.ArrayList([]const u8) = .empty;
    {
        var list = try a.prepare("select name from pragma_database_list where name <> 'temp' order by seq");
        defer list.deinit();
        while (try list.step() == .row) try names.append(allocator, try allocator.dupe(u8, list.columnText(0)));
    }
    if (names.items.len != files) return error.Setup;
    var each: std.ArrayList([:0]const u8) = .empty;
    for (names.items) |name| {
        try b.exec(try std.fmt.allocPrintSentinel(allocator, "create table \"{s}\".log(x integer primary key, y)", .{name}, 0));
        try b.exec(try std.fmt.allocPrintSentinel(allocator, "insert into \"{s}\".log values (1, 0)", .{name}, 0));
        try each.append(allocator, try std.fmt.allocPrintSentinel(allocator, "update \"{s}\".log set y = y + 1", .{name}, 0));
    }
    try b.kvPut("n", "k", "v");
    var write = try a.prepare("update main.log set y = y + 1");
    defer write.deinit();
    const samples = try allocator.alloc(u64, rounds);
    for (std.enums.values(What)) |what| for (std.enums.values(Between)) |between| {
        for (samples) |*sample| {
            switch (between) {
                .nothing => {},
                .one => try b.exec(each.items[files - 1]),
                .all => {
                    try b.begin();
                    for (each.items) |sql| try b.exec(sql);
                    try b.commit();
                },
            }
            const start = now();
            switch (what) {
                .write => {
                    _ = try write.step();
                    try write.reset();
                },
                .kv => try a.kvPut("n", "k", "v"),
                .immediate => {
                    try a.beginImmediate();
                    try a.commit();
                },
                .begin => {
                    try a.begin();
                    try a.commit();
                },
            }
            sample.* = @intCast(now() - start);
        }
        std.mem.sort(u64, samples, {}, std.sort.asc(u64));
        std.debug.print("files={d} what={t} between={t} p50={d:.2} p95={d:.2}\n", .{ files, what, between, @as(f64, @floatFromInt(samples[rounds / 2])) / 1000, @as(f64, @floatFromInt(samples[rounds * 95 / 100])) / 1000 });
    };
}
