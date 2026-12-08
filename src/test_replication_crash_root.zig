//! Replication process-kill tests (#363, #359), built with CWAL test hooks
//! (build.zig: test-replication-crash). The test name matches the step's
//! filter.
test "replication_crash_tests suite" {
    _ = @import("replication_crash_tests.zig");
}
