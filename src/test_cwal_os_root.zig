//! The parts of CWAL's tests that a target without CWAL can run: its OS layer
//! (#304).
test "cwal lock_tests suite" {
    _ = @import("cwal/lock_tests.zig");
}

test "cwal os_tests suite" {
    _ = @import("cwal/os_tests.zig");
}
