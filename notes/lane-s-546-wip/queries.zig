//! #546: what counting the used members costs a short statement.
//! <binary> <empty dir> <files>: medians in nanoseconds per statement.
const std = @import("std");
const zova = @import("zova");
const allocator = std.heap.c_allocator;
fn now() i96 {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds;
}
const What = enum { outside, inside, inside_all, inside_kv };
const per = 200;
pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    _ = args.next();
    const dir = args.next().?;
    const files = try std.fmt.parseInt(usize, args.next().?, 10);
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
    var sql: std.ArrayList(u8) = .empty;
    {
        var list = try a.prepare("select name from pragma_database_list where name <> 'temp' order by seq");
        defer list.deinit();
        var names: std.ArrayList([]const u8) = .empty;
        while (try list.step() == .row) try names.append(allocator, try allocator.dupe(u8, list.columnText(0)));
        for (names.items, 0..) |name, i| {
            try a.exec(try std.fmt.allocPrintSentinel(allocator, "create table \"{s}\".log(x integer primary key, y); insert into \"{s}\".log values (1, 0)", .{ name, name }, 0));
            try sql.appendSlice(allocator, try std.fmt.allocPrint(allocator, "{s}\"{s}\".log", .{ if (i == 0) "select 1 from " else ", ", name }));
        }
    }
    try a.kvPut("n", "k", "v");
    var one = try a.prepare("select y from main.log where x = 1");
    defer one.deinit();
    var all = try a.prepare(try std.fmt.allocPrintSentinel(allocator, "{s}", .{sql.items}, 0));
    defer all.deinit();
    const samples = try allocator.alloc(u64, 400);
    for (std.enums.values(What)) |what| {
        for (samples) |*sample| {
            if (what != .outside) try a.begin();
            const start = now();
            for (0..per) |_| {
                if (what == .inside_kv) {
                    const got = try a.kvGet(allocator, "n", "k");
                    got.deinit(allocator);
                    continue;
                }
                const st = if (what == .inside_all) &all else &one;
                while (try st.step() == .row) {}
                try st.reset();
            }
            sample.* = @intCast(now() - start);
            if (what != .outside) try a.commit();
        }
        std.mem.sort(u64, samples, {}, std.sort.asc(u64));
        std.debug.print("files={d} {t} p50={d}\n", .{ files, what, samples[samples.len / 2] / per });
    }
}
