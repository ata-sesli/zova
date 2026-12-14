//! Online index build process-kill tests (#417), built with CWAL test
//! hooks (build.zig: test-online-index-crash). The test name matches the
//! step's filter.
test "online_index_crash_tests suite" {
    _ = @import("online_index_crash_tests.zig");
}
