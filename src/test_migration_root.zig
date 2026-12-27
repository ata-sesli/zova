test "migration_red_tests suite" {
    _ = @import("migration_red_tests.zig");
}

test "migration_tests suite" {
    _ = @import("migration_tests.zig");
}

test "migration_parity_tests suite" {
    _ = @import("migration_parity_tests.zig");
}

test "migration_plan_tests suite" {
    _ = @import("migration_plan_tests.zig");
}

test "progress_tests suite" {
    _ = @import("progress_tests.zig");
}

test "migration_cwal_tests suite" {
    _ = @import("migration_cwal_tests.zig");
}

test "format_16_state_fixture_tests suite" {
    _ = @import("format_16_state_fixture_tests.zig");
}

test "migration_damaged_source_tests suite" {
    _ = @import("migration_damaged_source_tests.zig");
}

test "migration_app_schema_tests suite" {
    _ = @import("migration_app_schema_tests.zig");
}
