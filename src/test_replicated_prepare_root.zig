//! Prepared transactions on replication-enabled sets (#416), built with the
//! test-only bypass (build.zig: test-replicated-prepare). The test names
//! match the step's filters.
test "replicated_prepare_tests suite" {
    _ = @import("replicated_prepare_tests.zig");
    _ = @import("replicated_prepare_base_tests.zig");
    _ = @import("replicated_prepare_reenable_tests.zig");
    _ = @import("replicated_prepare_process_tests.zig");
}
