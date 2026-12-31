//! Prepared transactions on replication-enabled sets (#416), built with the
//! test hooks (build.zig: test-replicated-prepare). Each suite's name must
//! match one of the step's filters: a suite that matches none is not compiled,
//! and neither are the tests it imports.
test "replicated_prepare_base_tests suite" {
    _ = @import("replicated_prepare_base_tests.zig");
}

test "replicated_prepare_reenable_tests suite" {
    _ = @import("replicated_prepare_reenable_tests.zig");
}

test "replicated_prepare_new_store_tests suite" {
    _ = @import("replicated_prepare_new_store_tests.zig");
}

test "replicated_prepare_process_tests suite" {
    _ = @import("replicated_prepare_process_tests.zig");
}

test "replicated_prepare_remint_tests suite" {
    _ = @import("replicated_prepare_remint_tests.zig");
}

// Of these two files only the tests that build.zig's filters name: the others
// run without the hooks, in test-replication.
test "replication_standby_tests promotion suite" {
    _ = @import("replication_standby_tests.zig");
}

test "replication_prepare_source_tests kills suite" {
    _ = @import("replication_prepare_source_tests.zig");
}
