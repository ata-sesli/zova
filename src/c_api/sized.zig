//! Structs of the C ABI that can gain fields (#418, B1). Each begins with
//! `struct_size`, the size of the struct its writer was compiled with, and
//! declares `first_release_last_field`, the last field it had when it was
//! first released: every size from there up is served. The rule for callers
//! is in include/zova.h, "Structs that can grow".

const std = @import("std");

/// Larger sizes are refused: no struct comes near this, so it is a size that
/// was never set.
pub const max_size = 4096;

/// The smallest size served: the struct as first released.
pub fn minimum(comptime T: type) comptime_int {
    return std.mem.alignForward(usize, fieldEnd(T, T.first_release_last_field), @alignOf(T));
}

fn fieldEnd(comptime T: type, comptime field: []const u8) usize {
    return @offsetOf(T, field) + @sizeOf(@FieldType(T, field));
}

/// Whether a struct of `size` bytes has the whole field. An output field
/// that owns memory must not be allocated for a caller without it.
pub fn has(comptime T: type, comptime field: []const u8, size: usize) bool {
    const end = comptime fieldEnd(T, field);
    return end <= size;
}

/// The size the caller set, or null for one that is refused. Reads
/// `struct_size` only.
pub fn callerSize(comptime T: type, ptr: *const T) ?usize {
    comptime check(T);
    const size = ptr.struct_size;
    if (size < minimum(T) or size > max_size) return null;
    return size;
}

/// What to report when `callerSize` or `read` refuses the size.
pub fn refusal(comptime T: type) []const u8 {
    return comptime std.fmt.comptimePrint("struct_size of {s} must be {d} to {d}: set it to sizeof({s}) before the call", .{ name(T), minimum(T), max_size, name(T) });
}

/// What to report when `read` finds a field this version does not know.
pub fn unknownFields(comptime T: type) []const u8 {
    return comptime std.fmt.comptimePrint("{s} sets a field that this version of Zova does not have", .{name(T)});
}

fn name(comptime T: type) []const u8 {
    const full = @typeName(T);
    return full[if (std.mem.lastIndexOfScalar(u8, full, '.')) |dot| dot + 1 else 0..];
}

/// Writes the fields of `value` that a struct of `size` bytes has. It leaves
/// `struct_size` and every byte outside those fields alone.
pub fn write(comptime T: type, out: *T, size: usize, value: T) void {
    inline for (comptime std.meta.fieldNames(T)) |field| {
        if (comptime std.mem.eql(u8, field, "struct_size")) continue;
        if (has(T, field, size)) @field(out, field) = @field(value, field);
    }
}

pub const ReadError = error{ Size, UnknownFields };

/// A copy of the caller's input struct. A field its size leaves out has its
/// default; bytes past this version's struct must be zero.
pub fn read(comptime T: type, in: *const T) ReadError!T {
    const size = callerSize(T, in) orelse return error.Size;
    return readSized(T, in, size);
}

fn readSized(comptime T: type, in: *const T, size: usize) ReadError!T {
    var value: T = .{};
    inline for (comptime std.meta.fieldNames(T)) |field| {
        if (comptime std.mem.eql(u8, field, "struct_size")) continue;
        if (has(T, field, size)) @field(value, field) = @field(in, field);
    }
    if (size > @sizeOf(T)) {
        const bytes: [*]const u8 = @ptrCast(in);
        if (!std.mem.allEqual(u8, bytes[@sizeOf(T)..size], 0)) return error.UnknownFields;
    }
    return value;
}

/// `struct_size` comes first, and padding is always a named reserved field:
/// a caller's size must never cover a byte that a later version gives a
/// meaning. 32-bit targets pad after pointers; their callers are built with
/// the library (bindings/wasm).
fn check(comptime T: type) void {
    if (@offsetOf(T, "struct_size") != 0 or @FieldType(T, "struct_size") != u32) @compileError(@typeName(T) ++ ": struct_size must be a u32 and come first");
    if (@sizeOf(usize) != 8) return;
    var end: usize = 0;
    for (std.meta.fieldNames(T)) |field| {
        if (@offsetOf(T, field) != end) @compileError(@typeName(T) ++ ": implicit padding before " ++ field);
        end = fieldEnd(T, field);
    }
    if (end != @sizeOf(T)) @compileError(@typeName(T) ++ ": implicit padding at the end");
}

const testing = std.testing;
const types = @import("types.zig");

/// The structs callers size. Zova sizes the elements of its own lists.
const caller_sized = .{
    types.zova_replication_options,
    types.zova_index_build_options,
    types.zova_replication_status,
    types.zova_tracking_status,
    types.zova_index_build_progress,
    types.zova_prepared_resolution,
};
const inputs = .{ types.zova_replication_options, types.zova_index_build_options };
const elements = .{ types.zova_tracking_consumer_status, types.zova_index_build_status };

/// A struct as released, and the same struct after it gained two fields.
const Released = extern struct {
    struct_size: u32 = @sizeOf(Released),
    flag: u32 = 0,
    const first_release_last_field = "flag";
};
const Grown = extern struct {
    struct_size: u32 = @sizeOf(Grown),
    flag: u32 = 0,
    count: u64 = 0,
    text: ?*const u8 = null,
    const first_release_last_field = "flag";
};

const guard = 0xA5;

/// A caller's struct at the start of a guarded buffer.
fn guarded(comptime T: type, buffer: *align(16) [max_size + 64]u8, size: u32) *T {
    @memset(buffer, guard);
    const out: *T = @ptrCast(buffer);
    out.struct_size = size;
    return out;
}

/// A value of T with every byte but `struct_size` set to `byte`.
fn filled(comptime T: type, byte: u8) T {
    var value: T = undefined;
    @memset(std.mem.asBytes(&value), byte);
    value.struct_size = @sizeOf(T);
    return value;
}

test "minimum sizes are those of the first release" {
    if (@sizeOf(usize) != 8) return error.SkipZigTest;
    const released = .{ 32, 40, 128, 144, 64, 12 };
    inline for (caller_sized, released) |T, size| try testing.expectEqual(@as(usize, size), minimum(T));
    inline for (elements, .{ 40, 56 }) |T, size| try testing.expectEqual(@as(usize, size), minimum(T));
}

test "a size outside the served range is refused" {
    inline for (caller_sized) |T| {
        var buffer: [max_size + 64]u8 align(16) = undefined;
        for ([_]u32{ 0, 1, 4, minimum(T) - 1, max_size + 1, std.math.maxInt(u32) }) |size| {
            try testing.expectEqual(null, callerSize(T, guarded(T, &buffer, size)));
            try testing.expect(std.mem.allEqual(u8, buffer[4..], guard));
        }
        for ([_]u32{ minimum(T), @sizeOf(T), @sizeOf(T) + 8, max_size }) |size|
            try testing.expectEqual(@as(?usize, size), callerSize(T, guarded(T, &buffer, size)));
    }
}

test "a write stays inside every smaller and larger struct" {
    inline for (caller_sized) |T| {
        var buffer: [max_size + 64]u8 align(16) = undefined;
        // Every size a shorter layout could have, not only the served ones.
        for (4..@sizeOf(T) + 24) |size| {
            const out = guarded(T, &buffer, @intCast(size));
            write(T, out, size, filled(T, 0x3C));
            try testing.expectEqual(@as(u32, @intCast(size)), out.struct_size);
            try testing.expect(std.mem.allEqual(u8, buffer[@min(size, @sizeOf(T))..], guard));
            inline for (comptime std.meta.fieldNames(T)) |field| {
                if (comptime std.mem.eql(u8, field, "struct_size")) continue;
                const expected: u8 = if (has(T, field, size)) 0x3C else guard;
                try testing.expect(std.mem.allEqual(u8, buffer[@offsetOf(T, field)..][0..@sizeOf(@FieldType(T, field))], expected));
            }
        }
    }
}

test "a read takes nothing past the caller's struct" {
    inline for (inputs) |T| {
        for (4..@sizeOf(T) + 1) |size| {
            // Guard bytes past the size would show as a value.
            var buffer: [max_size + 64]u8 align(16) = undefined;
            const in = guarded(T, &buffer, @intCast(size));
            @memset(buffer[4..size], 0);
            const value = try readSized(T, in, size);
            try testing.expectEqual(@as(T, .{}), value);
        }
        // A larger struct: the tail must be zero.
        var buffer: [max_size + 64]u8 align(16) = undefined;
        const size = @sizeOf(T) + 8;
        const in = guarded(T, &buffer, size);
        @memset(buffer[4..size], 0);
        try testing.expectEqual(@as(T, .{}), try read(T, in));
        buffer[size - 1] = 1;
        try testing.expectError(error.UnknownFields, read(T, in));
    }
}

test "a struct that grew serves callers of both layouts" {
    try testing.expectEqual(@sizeOf(Released), minimum(Grown));
    const byte: u8 = 1;

    // An old caller of a new library: the new fields are not written, so
    // nothing that they own may be allocated.
    var old: [2]Released = .{ .{}, .{ .struct_size = 7, .flag = 7 } };
    const old_out: *Grown = @ptrCast(@alignCast(&old[0]));
    const size = callerSize(Grown, old_out).?;
    try testing.expect(has(Grown, "flag", size) and !has(Grown, "count", size) and !has(Grown, "text", size));
    write(Grown, old_out, size, .{ .flag = 1, .count = 2, .text = &byte });
    try testing.expectEqual(Released{ .flag = 1 }, old[0]);
    try testing.expectEqual(Released{ .struct_size = 7, .flag = 7 }, old[1]);
    // As an input, its missing fields have their defaults.
    try testing.expectEqual(Grown{ .flag = 1 }, try read(Grown, old_out));

    // A new caller of an old library: the old fields are written, the new
    // ones keep the zeros the caller put there, and setting one is refused.
    var new: Grown = .{};
    const new_out: *Released = @ptrCast(&new);
    write(Released, new_out, callerSize(Released, new_out).?, .{ .flag = 1 });
    try testing.expectEqual(Grown{ .flag = 1 }, new);
    try testing.expectEqual(Released{ .flag = 1 }, try read(Released, new_out));
    new.count = 1;
    try testing.expectError(error.UnknownFields, read(Released, new_out));
}

test "a refusal names the struct and its sizes" {
    if (@sizeOf(usize) != 8) return error.SkipZigTest;
    try testing.expectEqualStrings("struct_size of zova_replication_options must be 32 to 4096: set it to sizeof(zova_replication_options) before the call", refusal(types.zova_replication_options));
}

comptime {
    for (elements) |T| check(T);
}
