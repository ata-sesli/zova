//! Live-membership tests (#295), built with CWAL test hooks (build.zig:
//! test-cwal-membership). The test name matches the step's filter.
test "database_cwal_membership_tests suite" {
    _ = @import("database_cwal_membership_tests.zig");
}

test "database_relocate_crash_tests suite" {
    _ = @import("database_relocate_crash_tests.zig");
}

test "database_drop_lost_crash_tests suite" {
    _ = @import("database_drop_lost_crash_tests.zig");
}

test "database_shared_sync_tests suite" {
    _ = @import("database_shared_sync_tests.zig");
}

test "database_failed_check_tests suite" {
    _ = @import("database_failed_check_tests.zig");
}

test "database_cwal_dead_commit_tests suite" {
    _ = @import("database_cwal_dead_commit_tests.zig");
}

test "database_cwal_open_statement_tests suite" {
    _ = @import("database_cwal_open_statement_tests.zig");
}
test "database_cwal_begin_beside_write_tests suite" {
    _ = @import("database_cwal_begin_beside_write_tests.zig");
}
test "database_cwal_open_writes_tests suite" {
    _ = @import("database_cwal_open_writes_tests.zig");
}
test "database_cwal_refused_writes_tests suite" {
    _ = @import("database_cwal_refused_writes_tests.zig");
}
test "database_cwal_lost_writes_tests suite" {
    _ = @import("database_cwal_lost_writes_tests.zig");
}
// Also in test-core, which has no test hooks and skips its mutations.
test "database_notifications_tests suite" {
    _ = @import("database_notifications_tests.zig");
}

test "database_read_set_tests suite" {
    _ = @import("database_read_set_tests.zig");
}

test "database_schema_rule_tests suite" {
    _ = @import("database_schema_rule_tests.zig");
}

test "database_outdated_schema_tests suite" {
    _ = @import("database_outdated_schema_tests.zig");
}

test "database_cwal_savepoint_tests suite" {
    _ = @import("database_cwal_savepoint_tests.zig");
}

test "database_cwal_temp_write_tests suite" {
    _ = @import("database_cwal_temp_write_tests.zig");
}

test "database_open_wait_tests suite" {
    _ = @import("database_open_wait_tests.zig");
}

test "database_copy_crash_tests suite" {
    _ = @import("database_copy_crash_tests.zig");
}

test "database_cwal_joined_write_tests suite" {
    _ = @import("database_cwal_joined_write_tests.zig");
}

test "database_cwal_failed_call_tests suite" {
    _ = @import("database_cwal_failed_call_tests.zig");
}

test "database_cwal_failed_cleanup_tests suite" {
    _ = @import("database_cwal_failed_cleanup_tests.zig");
}

test "database_cwal_open_statement_faults_tests suite" {
    _ = @import("database_cwal_open_statement_faults_tests.zig");
}

test "database_failed_raw_call_tests suite" {
    _ = @import("database_failed_raw_call_tests.zig");
}

test "database_kept_read_tests suite" {
    _ = @import("database_kept_read_tests.zig");
}

test "database_store_file_safety_tests suite" {
    _ = @import("database_store_file_safety_tests.zig");
}

test "database_read_only_files_tests suite" {
    _ = @import("database_read_only_files_tests.zig");
}

test "database_lost_commit_tests suite" {
    _ = @import("database_lost_commit_tests.zig");
}

test "database_damaged_store_tests suite" {
    _ = @import("database_damaged_store_tests.zig");
}

test "database_emptied_file_tests suite" {
    _ = @import("database_emptied_file_tests.zig");
}

test "database_convert_source_tests suite" {
    _ = @import("database_convert_source_tests.zig");
}

test "database_decided_hold_tests suite" {
    _ = @import("database_decided_hold_tests.zig");
}

test "database_prepared_schema_tests suite" {
    _ = @import("database_prepared_schema_tests.zig");
}

test "database_lost_part_tests suite" {
    _ = @import("database_lost_part_tests.zig");
}

test "database_failed_commit_fence_tests suite" {
    _ = @import("database_failed_commit_fence_tests.zig");
}

test "database_undone_commit_tests suite" {
    _ = @import("database_undone_commit_tests.zig");
}

test "database_prepare_temp_tests suite" {
    _ = @import("database_prepare_temp_tests.zig");
}

test "database_prepare_open_query_tests suite" {
    _ = @import("database_prepare_open_query_tests.zig");
}

test "database_open_statement_random_tests suite" {
    _ = @import("database_open_statement_random_tests.zig");
}

test "database_failed_read_tests suite" {
    _ = @import("database_failed_read_tests.zig");
}

test "database_store_leftover_tests suite" {
    _ = @import("database_store_leftover_tests.zig");
}

test "database_failed_bind_tests suite" {
    _ = @import("database_failed_bind_tests.zig");
}

test "database_cwal_rebound_store_tests suite" {
    _ = @import("database_cwal_rebound_store_tests.zig");
}

test "database_moved_outcome_tests suite" {
    _ = @import("database_moved_outcome_tests.zig");
}

test "database_recovery_cut_tests suite" {
    _ = @import("database_recovery_cut_tests.zig");
}

test "database_kept_note_tests suite" {
    _ = @import("database_kept_note_tests.zig");
}

test "database_saving_a_large_table_tests suite" {
    _ = @import("database_saving_a_large_table_tests.zig");
}

test "database_cwal_fair_writers_tests suite" {
    _ = @import("database_cwal_fair_writers_tests.zig");
}
