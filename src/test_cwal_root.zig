test "cwal_tests suite" {
    _ = @import("cwal/cwal_tests.zig");
}

test "cwal lock_tests suite" {
    _ = @import("cwal/lock_tests.zig");
}

test "cwal mw_process_tests suite" {
    _ = @import("cwal/mw_process_tests.zig");
}

test "cwal shm_tests suite" {
    _ = @import("cwal/shm_tests.zig");
}
