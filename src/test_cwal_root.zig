test "cwal_tests suite" {
    _ = @import("cwal/cwal_tests.zig");
}

test "cwal lock_tests suite" {
    _ = @import("cwal/lock_tests.zig");
}

test "cwal os_tests suite" {
    _ = @import("cwal/os_tests.zig");
}

test "cwal mw_process_tests suite" {
    _ = @import("cwal/mw_process_tests.zig");
}

test "cwal shm_tests suite" {
    _ = @import("cwal/shm_tests.zig");
}

test "cwal pin_tests suite" {
    _ = @import("cwal/pin_tests.zig");
}

test "cwal mark_tests suite" {
    _ = @import("cwal/mark_tests.zig");
}

test "cwal replica_tests suite" {
    _ = @import("cwal/replica_tests.zig");
}

test "cwal protect_tests suite" {
    _ = @import("cwal/protect_tests.zig");
}

test "cwal prepare_tests suite" {
    _ = @import("cwal/prepare_tests.zig");
}

test "cwal prepare_isolation_tests suite" {
    _ = @import("cwal/prepare_isolation_tests.zig");
}

test "cwal tracking_tests suite" {
    _ = @import("cwal/tracking_tests.zig");
}

test "cwal private_files suite" {
    _ = @import("cwal/private_files.zig");
}
