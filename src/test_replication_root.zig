test "replication_format_tests suite" {
    _ = @import("replication_format_tests.zig");
}

test "database_replication_identity_tests suite" {
    _ = @import("database_replication_identity_tests.zig");
}

test "replication_state_tests suite" {
    _ = @import("replication_state_tests.zig");
}

test "replication_source_tests suite" {
    _ = @import("replication_source_tests.zig");
}

test "replication_history_tests suite" {
    _ = @import("replication_history_tests.zig");
}

test "replication_producer_tests suite" {
    _ = @import("replication_producer_tests.zig");
}

test "replication_sidecar_tests suite" {
    _ = @import("replication_sidecar_tests.zig");
}

test "replication_standby_tests suite" {
    _ = @import("replication_standby_tests.zig");
}

test "replication_prepare_source_tests suite" {
    _ = @import("replication_prepare_source_tests.zig");
}

test "prepare_exposure_tests suite" {
    _ = @import("prepare_exposure_tests.zig");
}

test "replication_prepare_token_tests suite" {
    _ = @import("replication_prepare_token_tests.zig");
}

test "replication_token_tests suite" {
    _ = @import("replication_token_tests.zig");
}

test "replication_retention_tests suite" {
    _ = @import("replication_retention_tests.zig");
}

test "replication_export_tests suite" {
    _ = @import("replication_export_tests.zig");
}

test "replication_bind_tests suite" {
    _ = @import("replication_bind_tests.zig");
}

test "replication_unbind_tests suite" {
    _ = @import("replication_unbind_tests.zig");
}

test "replication_export_prepared_tests suite" {
    _ = @import("replication_export_prepared_tests.zig");
}

test "replication_record_store_tests suite" {
    _ = @import("replication_record_store_tests.zig");
}

test "replication_promote_prepares_tests suite" {
    _ = @import("replication_promote_prepares_tests.zig");
}

test "replication_map_tests suite" {
    _ = @import("replication_map_tests.zig");
}

test "database_replication_protection_tests suite" {
    _ = @import("database_replication_protection_tests.zig");
}

test "replication_node_state_tests suite" {
    _ = @import("replication_node_state_tests.zig");
}

test "replication_wal_growth_tests suite" {
    _ = @import("replication_wal_growth_tests.zig");
}
