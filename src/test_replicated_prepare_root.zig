//! Prepared transactions on replication-enabled sets (#416), built with the
//! test-only bypass (build.zig: test-replicated-prepare). The test name
//! matches the step's filter.
test "replicated_prepare_tests suite" {
    _ = @import("replicated_prepare_tests.zig");
}
