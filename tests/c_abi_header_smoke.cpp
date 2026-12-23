#include "zova.h"

#include <cstddef>
#include <cstdint>
#include <type_traits>

static_assert(sizeof(zova_object_id) == 32, "object ids are fixed 32-byte SHA-256 values");
static_assert(sizeof(zova_object_chunk_id) == 32, "chunk ids are fixed 32-byte SHA-256 values");
static_assert(ZOVA_VECTOR_METRIC_COSINE == 0, "vector metric values are stable");
static_assert(ZOVA_VECTOR_METRIC_L2 == 1, "vector metric values are stable");
static_assert(ZOVA_VECTOR_METRIC_DOT == 2, "vector metric values are stable");
static_assert(ZOVA_VECTOR_ELEMENT_TYPE_F32 == 0, "vector element type values are stable");
static_assert(ZOVA_VECTOR_ELEMENT_TYPE_F16 == 1, "vector element type values are stable");
static_assert(ZOVA_VECTOR_ELEMENT_TYPE_I8 == 2, "vector element type values are stable");
static_assert(ZOVA_STEP_ROW == 1, "step result values are stable");
static_assert(ZOVA_STEP_DONE == 2, "step result values are stable");
static_assert(ZOVA_COLUMN_INTEGER == 1, "column type values are stable");
static_assert(ZOVA_COLUMN_NULL == 5, "column type values are stable");
static_assert(ZOVA_VECTOR_INVALID == 75, "vector status values are stable");
static_assert(ZOVA_GRAPH_TARGET_NONE == 0, "graph target values are stable");
static_assert(ZOVA_GRAPH_TARGET_EXTERNAL == 8, "graph target values are stable");
static_assert(ZOVA_GRAPH_NEIGHBOR_OUTGOING == 0, "graph direction values are stable");
static_assert(ZOVA_GRAPH_INVALID == 84, "graph status values are stable");
static_assert(ZOVA_EXTENSION_NOT_FOUND == 90, "extension status values are stable");
static_assert(ZOVA_EXTENSION_UNAVAILABLE == 94, "extension status values are stable");
static_assert(ZOVA_BACKUP_NO_VERIFY == 1u, "backup flags are stable");
static_assert(ZOVA_COMPACT_NO_VERIFY == 1u, "compact flags are stable");
static_assert(ZOVA_RESTORE_NO_VERIFY == 1u, "restore flags are stable");
static_assert(ZOVA_BACKUP_STORE_FILES == 2u, "backup flags are stable");
static_assert(ZOVA_COMPACT_STORE_FILES == 2u, "compact flags are stable");
static_assert(ZOVA_RESTORE_STORE_FILES == 2u, "restore flags are stable");
static_assert(ZOVA_MIGRATE_NO_VERIFY == 1u, "migrate flags are stable");
static_assert(ZOVA_MIGRATION_REQUIRED == 35, "migration status values are stable");
static_assert(ZOVA_UNSUPPORTED_FUTURE_FORMAT == 36, "future format status values are stable");
static_assert(ZOVA_UNSUPPORTED_LEGACY_FORMAT == 37, "legacy format status values are stable");
static_assert(ZOVA_NO_MIGRATION_PATH == 38, "no migration path status values are stable");
static_assert(ZOVA_BUSY_SNAPSHOT == 19, "busy snapshot status value is stable");
static_assert(ZOVA_POOL_WAIT_FOREVER == UINT32_MAX, "pool wait-forever value is stable");
static_assert(sizeof(zova_pool_open_request) == 88 && offsetof(zova_pool_open_request, reader_count) == 12 &&
                  offsetof(zova_pool_open_request, busy_timeout_ms) == 16 && offsetof(zova_pool_open_request, out_pool) == 64 &&
                  offsetof(zova_pool_open_request, writer_count) == 80,
              "pool open request layout is stable");
static_assert(sizeof(zova_pool_acquire_request) == 24 && offsetof(zova_pool_acquire_request, timeout_ms) == 8 &&
                  offsetof(zova_pool_acquire_request, out_db) == 16,
              "pool acquire request layout is stable");
static_assert(sizeof(zova_pool_release_request) == 16, "pool release request layout is stable");
static_assert(sizeof(zova_pool_listen_request) == 24 && offsetof(zova_pool_listen_request, out_subscription) == 16,
              "pool listen request layout is stable");
static_assert(sizeof(zova_database_has_changed_request) == 16 && offsetof(zova_database_has_changed_request, out_changed) == 8,
              "has_changed request layout is stable");
static_assert(sizeof(zova_pool_register_function_request) == 48 && offsetof(zova_pool_register_function_request, callback) == 32,
              "pool register function request layout is stable");
static_assert(sizeof(zova_pool_set_object_compression_request) == 16, "pool compression request layout is stable");
static_assert(ZOVA_COMMIT_SET_BROKEN == 39 && ZOVA_COMMIT_SET_NEEDS_REPAIR == 40 && ZOVA_MEMBER_OWNED == 41 &&
                  ZOVA_UNSUPPORTED_FILESYSTEM == 42 && ZOVA_CONFLICT == 43 && ZOVA_BOUND_STORE_LIMIT == 64,
              "CWAL status values are stable");
static_assert(ZOVA_COMMIT_PROTOCOL_CWAL == 1 && ZOVA_COMMIT_PROTOCOL_PLAIN_WAL == 2, "commit protocol values are stable");
static_assert(ZOVA_REPLICATION_BACKPRESSURE == 100 && ZOVA_REPLICATION_HISTORY_INVALIDATED == 101 &&
                  ZOVA_REPLICATION_HISTORY_UNAVAILABLE == 102 && ZOVA_REPLICATION_HISTORY_DISCONTINUITY == 103 &&
                  ZOVA_REPLICATION_HISTORY_MISMATCH == 104 && ZOVA_REPLICATION_ENVELOPE_NOT_READY == 105 &&
                  ZOVA_REPLICATION_ENVELOPE_OUT_OF_ORDER == 106 && ZOVA_REPLICATION_NEEDS_BOOTSTRAP == 107 &&
                  ZOVA_REPLICATION_STANDBY == 108 && ZOVA_REPLICATION_ENVELOPE_CORRUPT == 109,
              "replication status values are stable");
static_assert(ZOVA_PREPARED_ID_IN_USE == 110 && ZOVA_PREPARED_MEMBER_CHANGED == 111,
              "prepared-transaction status values are stable");
static_assert(std::is_same<decltype(zova_prepared_resolution::recorded), uint8_t>::value &&
                  std::is_same<decltype(zova_prepared_transaction::installed), uint8_t>::value &&
                  std::is_same<decltype(zova_standby_wait_request::out_reached), uint8_t *>::value &&
                  std::is_same<decltype(zova_database_has_changed_request::out_changed), uint8_t *>::value,
              "every boolean is a uint8_t");
static_assert(sizeof(zova_prepared_resolution) == 80 && offsetof(zova_prepared_resolution, outcome) == 4 &&
                  offsetof(zova_prepared_resolution, recorded) == 8 &&
                  offsetof(zova_prepared_resolution, token_state) == 12 && offsetof(zova_prepared_resolution, token) == 16 &&
                  sizeof(zova_prepared_transaction) == 17 && offsetof(zova_prepared_transaction, installed) == 16,
              "prepared-transaction result layouts are stable");
static_assert(ZOVA_PREPARED_TOKEN_NOT_REPLICATED == 0 && ZOVA_PREPARED_TOKEN_AVAILABLE == 1 &&
                  ZOVA_PREPARED_TOKEN_UNAVAILABLE == 2,
              "prepared-transaction token states are stable");
static_assert(ZOVA_PREPARED_XID_LEN == 16 && sizeof(zova_prepared_xid) == 16, "prepared-transaction ids are 16 bytes");
static_assert(ZOVA_PREPARED_OUTCOME_UNKNOWN == 0 && ZOVA_PREPARED_OUTCOME_PREPARED == 1 &&
                  ZOVA_PREPARED_OUTCOME_COMMITTED == 2 && ZOVA_PREPARED_OUTCOME_ABORTED == 3 &&
                  ZOVA_PREPARED_COMMIT == 1 && ZOVA_PREPARED_ABORT == 2,
              "prepared-transaction outcome and decision values are stable");
static_assert(ZOVA_REPLICATION_POLICY_INVALIDATE == 1 && ZOVA_REPLICATION_POLICY_RETAIN == 2 &&
                  ZOVA_REPLICATION_POLICY_BACKPRESSURE == 3,
              "replication policy values are stable");
// Structs that can grow: these are their 2.0.0 sizes, the smallest that
// callers may pass. They never change once 2.0.0 is released.
static_assert(offsetof(zova_replication_options, struct_size) == 0 && offsetof(zova_replication_status, struct_size) == 0 &&
                  offsetof(zova_tracking_status, struct_size) == 0 && offsetof(zova_tracking_consumer_status, struct_size) == 0 &&
                  offsetof(zova_index_build_options, struct_size) == 0 && offsetof(zova_index_build_progress, struct_size) == 0 &&
                  offsetof(zova_index_build_status, struct_size) == 0 && offsetof(zova_prepared_resolution, struct_size) == 0,
              "struct_size comes first");
static_assert(sizeof(zova_replication_options) == 32 && offsetof(zova_replication_options, policy) == 4 &&
                  offsetof(zova_replication_options, min_cut_interval_ms) == 8 &&
                  offsetof(zova_replication_options, copy_lag_limit_bytes) == 16 &&
                  offsetof(zova_replication_options, retention_limit_bytes) == 24,
              "replication options layout is stable");
static_assert(sizeof(zova_database_enable_replication_request) == 16 &&
                  offsetof(zova_database_enable_replication_request, options) == 8,
              "enable replication request layout is stable");
static_assert(sizeof(zova_replication_position) == 40 && offsetof(zova_replication_position, k) == 32,
              "replication position layout is stable");
static_assert(sizeof(zova_standby_create_request) == 24 && offsetof(zova_standby_create_request, out_error_message) == 16,
              "standby create request layout is stable");
static_assert(sizeof(zova_standby_open_request) == 24 && offsetof(zova_standby_open_request, out_standby) == 8,
              "standby open request layout is stable");
static_assert(sizeof(zova_standby_receive_request) == 32 && offsetof(zova_standby_receive_request, len) == 16,
              "standby receive request layout is stable");
static_assert(sizeof(zova_standby_apply_request) == 32 && offsetof(zova_standby_apply_request, out_applied) == 16,
              "standby apply request layout is stable");
static_assert(ZOVA_REPLICATION_REASON_NONE == 0 && ZOVA_REPLICATION_REASON_COPY_LAG == 1 &&
                  ZOVA_REPLICATION_REASON_RETENTION == 2 && ZOVA_REPLICATION_REASON_DISCONTINUITY == 3 &&
                  ZOVA_REPLICATION_REASON_MANUAL == 4,
              "replication invalidation reason values are stable");
static_assert(sizeof(zova_database_set_replication_options_request) == 16 &&
                  offsetof(zova_database_set_replication_options_request, options) == 8,
              "set replication options request layout is stable");
static_assert(sizeof(zova_replication_status) == 136 && offsetof(zova_replication_status, enabled) == 4 &&
                  offsetof(zova_replication_status, invalidation_reason) == 8 &&
                  offsetof(zova_replication_status, history_id) == 16 && offsetof(zova_replication_status, last_k) == 48 &&
                  offsetof(zova_replication_status, invalidation_time_ms) == 80 &&
                  offsetof(zova_replication_status, history_adoption_pending) == 88 &&
                  offsetof(zova_replication_status, path_adoption_pending) == 92 &&
                  offsetof(zova_replication_status, main_history_id) == 96 &&
                  offsetof(zova_replication_status, open_prepared_records) == 128 &&
                  offsetof(zova_replication_status, retired_prepared_sidecars) == 132,
              "replication status layout is stable");
static_assert(sizeof(zova_database_replication_status_request) == 16 &&
                  offsetof(zova_database_replication_status_request, out_status) == 8,
              "replication status request layout is stable");
static_assert(sizeof(zova_database_export_bootstrap_request) == 32 && sizeof(zova_database_acknowledge_standby_request) == 96 &&
                  offsetof(zova_database_acknowledge_standby_request, received) == 16 && offsetof(zova_database_acknowledge_standby_request, applied) == 56,
              "replication export and acknowledgement layouts");
static_assert(sizeof(zova_database_read_envelope_request) == 56 && offsetof(zova_database_read_envelope_request, k) == 40 &&
                  offsetof(zova_database_read_envelope_request, out_buffer) == 48,
              "read envelope request layout is stable");
static_assert(sizeof(zova_producer_run_request) == 16 && offsetof(zova_producer_run_request, out_error_message) == 8,
              "producer run request layout is stable");
static_assert(sizeof(zova_producer_open_request) == 32 && offsetof(zova_producer_open_request, min_cut_interval_ms) == 8 &&
                  offsetof(zova_producer_open_request, out_producer) == 16,
              "producer open request layout is stable");
static_assert(ZOVA_TRACKING_BACKPRESSURE == 113 && ZOVA_TRACKING_EXPIRED == 114 && ZOVA_TRACKING_INCARNATION_CHANGED == 115 &&
                  ZOVA_TRACKING_NOT_TRACKED == 116 && ZOVA_TRACKING_ALREADY_TRACKED == 117 &&
                  ZOVA_TRACKING_CONSUMER_NOT_FOUND == 118 && ZOVA_TRACKING_ORPHANED == 119,
              "change-tracking status values are stable");
static_assert(ZOVA_TRACKING_EXPIRY_NONE == 0 && ZOVA_TRACKING_EXPIRY_KEY_BUDGET == 1 && ZOVA_TRACKING_EXPIRY_BYTE_BUDGET == 2 &&
                  ZOVA_TRACKING_EXPIRY_LAG_LIMIT == 3 && ZOVA_TRACKING_EXPIRY_LEASE == 4,
              "tracking expiry values are stable");
static_assert(ZOVA_TRACKING_ROW_NOT_READ == 0 && ZOVA_TRACKING_ROW_PRESENT == 1 && ZOVA_TRACKING_ROW_DELETED == 2,
              "tracking row states are stable");
static_assert(sizeof(zova_tracking_budgets) == 24 && offsetof(zova_tracking_budgets, retained_multiplier) == 16,
              "tracking budgets layout is stable");
static_assert(sizeof(zova_database_tracking_budgets_request) == 40 &&
                  offsetof(zova_database_tracking_budgets_request, budgets) == 16,
              "tracking budgets request layout is stable");
static_assert(sizeof(zova_database_register_tracking_consumer_request) == 48 &&
                  offsetof(zova_database_register_tracking_consumer_request, options) == 24 &&
                  offsetof(zova_database_register_tracking_consumer_request, out_revision) == 40,
              "register tracking consumer request layout is stable");
static_assert(sizeof(zova_database_tracking_consumer_request) == 24 &&
                  sizeof(zova_database_tracking_consumer_expiry_request) == 32 &&
                  offsetof(zova_database_tracking_consumer_expiry_request, out_expiry) == 24,
              "tracking consumer request layouts are stable");
static_assert(sizeof(zova_tracking_entry) == 40 && offsetof(zova_tracking_entry, row_state) == 24 &&
                  offsetof(zova_tracking_entry, row) == 32,
              "tracking entry layout is stable");
static_assert(sizeof(zova_tracking_page) == 80 && offsetof(zova_tracking_page, cursor) == 32 &&
                  offsetof(zova_tracking_page, ack_revision) == 48 && offsetof(zova_tracking_page, reached_head) == 64 &&
                  offsetof(zova_tracking_page, internal) == 72,
              "tracking page layout is stable");
static_assert(sizeof(zova_database_read_tracking_page_request) == 56 &&
                  offsetof(zova_database_read_tracking_page_request, limit) == 40 &&
                  offsetof(zova_database_read_tracking_page_request, keys_only) == 44 &&
                  offsetof(zova_database_read_tracking_page_request, out_page) == 48,
              "read tracking page request layout is stable");
static_assert(sizeof(zova_database_acknowledge_tracking_request) == 32 &&
                  offsetof(zova_database_acknowledge_tracking_request, revision) == 24 &&
                  sizeof(zova_database_maintain_tracking_request) == 24,
              "acknowledge and maintain tracking request layouts are stable");
static_assert(sizeof(zova_tracking_consumer_status) == 40 && offsetof(zova_tracking_consumer_status, expiry) == 4 &&
                  offsetof(zova_tracking_consumer_status, name) == 8 && offsetof(zova_tracking_consumer_status, stale) == 32,
              "tracking consumer status layout is stable");
static_assert(sizeof(zova_tracking_status) == 144 && offsetof(zova_tracking_status, enforcement_behind) == 4 &&
                  offsetof(zova_tracking_status, id) == 8 && offsetof(zova_tracking_status, budgets) == 80 &&
                  offsetof(zova_tracking_status, refused) == 104 &&
                  offsetof(zova_tracking_status, consumers) == 120 && offsetof(zova_tracking_status, internal) == 136,
              "tracking status layout is stable");
static_assert(sizeof(zova_database_tracking_status_request) == 32 &&
                  offsetof(zova_database_tracking_status_request, out_status) == 24,
              "tracking status request layout is stable");
static_assert(ZOVA_INDEX_CHANGED == 120 && ZOVA_INDEX_BUILD_EXPIRED == 121 && ZOVA_INDEX_EXISTS == 122,
              "online index build status values are stable");
static_assert(ZOVA_INDEX_BUILD_BUILDING == 0 && ZOVA_INDEX_BUILD_VALIDATING == 1 && ZOVA_INDEX_BUILD_FINISHING == 2 &&
                  ZOVA_INDEX_BUILD_CANCELLING == 3 && ZOVA_INDEX_BUILD_DONE == 4,
              "index build phases are stable");
static_assert(ZOVA_INDEX_BUILD_INCOMPLETE == 0 && ZOVA_INDEX_BUILD_AWAITING_VALIDATION == 1 && ZOVA_INDEX_BUILD_DECLARED == 2 &&
                  ZOVA_INDEX_BUILD_CANCEL_INTERRUPTED == 3 && ZOVA_INDEX_BUILD_INDEX_MISSING == 4 &&
                  ZOVA_INDEX_BUILD_INDEX_CHANGED == 5,
              "index build states are stable");
static_assert(ZOVA_INDEX_VIOLATION_NONE == 0 && ZOVA_INDEX_VIOLATION_EARLY == 1 && ZOVA_INDEX_VIOLATION_SCAN == 2 &&
                  ZOVA_INDEX_VIOLATION_LATE == 3,
              "index violation values are stable");
static_assert(sizeof(zova_index_build_options) == 40 && offsetof(zova_index_build_options, batch_budget_us) == 4 &&
                  offsetof(zova_index_build_options, budgets) == 16,
              "index build options layout is stable");
static_assert(sizeof(zova_index_build_violation) == 32 && offsetof(zova_index_build_violation, key) == 8 &&
                  offsetof(zova_index_build_violation, key_len) == 16 && offsetof(zova_index_build_violation, internal) == 24,
              "index build violation layout is stable");
static_assert(sizeof(zova_database_start_index_build_request) == 40 &&
                  offsetof(zova_database_start_index_build_request, out_violation) == 32 &&
                  sizeof(zova_database_index_build_request) == 32 &&
                  offsetof(zova_database_index_build_request, out_build) == 24,
              "index build request layouts are stable");
static_assert(sizeof(zova_index_build_progress) == 64 && offsetof(zova_index_build_progress, phase) == 4 &&
                  offsetof(zova_index_build_progress, unique) == 8 && offsetof(zova_index_build_progress, run_done) == 16 &&
                  offsetof(zova_index_build_progress, cancel_entries) == 56,
              "index build progress layout is stable");
static_assert(sizeof(zova_index_build_status) == 56 && offsetof(zova_index_build_status, state) == 4 &&
                  offsetof(zova_index_build_status, name) == 8 && offsetof(zova_index_build_status, batches) == 40 &&
                  offsetof(zova_index_build_status, unique) == 48,
              "index build status layout is stable");
static_assert(sizeof(zova_index_build_list) == 24 && sizeof(zova_database_list_index_builds_request) == 24 &&
                  offsetof(zova_database_list_index_builds_request, out_list) == 16,
              "index build list layouts are stable");
static_assert(sizeof(zova_commit_protocol) == 4, "commit protocol is a 32-bit value");
static_assert(sizeof(zova_database_set_commit_protocol_request) == 16, "set commit protocol request is fixed layout");
static_assert(offsetof(zova_database_set_commit_protocol_request, protocol) == 8, "set commit protocol request layout is stable");
static_assert(sizeof(zova_database_create_store_request) == 24 && offsetof(zova_database_create_store_request, member) == 8 &&
                  offsetof(zova_database_create_store_request, out_error_message) == 16,
              "create store request layout is stable");
static_assert(sizeof(zova_database_bind_store_request) == 32 && offsetof(zova_database_bind_store_request, member) == 8 &&
                  offsetof(zova_database_bind_store_request, path) == 16 &&
                  offsetof(zova_database_bind_store_request, name) == 24,
              "bind store request layout is stable");
static_assert(sizeof(zova_split_store_result) == 64 && offsetof(zova_split_store_result, edges) == 56,
              "split store result layout is stable");
static_assert(sizeof(zova_database_split_store_request) == 40 && offsetof(zova_database_split_store_request, path) == 16 &&
                  offsetof(zova_database_split_store_request, out_result) == 24 &&
                  offsetof(zova_database_split_store_request, name) == 32,
              "split store request layout is stable");
static_assert(sizeof(zova_database_unbind_store_request) == 24 && offsetof(zova_database_unbind_store_request, member) == 8 &&
                  offsetof(zova_database_unbind_store_request, name) == 16,
              "unbind store request layout is stable");
static_assert(sizeof(zova_store_move) == 24 && offsetof(zova_store_move, name) == 8 && offsetof(zova_store_move, path) == 16,
              "store move layout is stable");
static_assert(sizeof(zova_database_relocate_stores_request) == 48 && offsetof(zova_database_relocate_stores_request, moves_len) == 16 &&
                  offsetof(zova_database_relocate_stores_request, busy_timeout_ms) == 24 &&
                  offsetof(zova_database_relocate_stores_request, out_unproven) == 32 &&
                  offsetof(zova_database_relocate_stores_request, out_error_message) == 40,
              "relocate stores request layout is stable");
static_assert(sizeof(zova_bound_store_info) == 56 && offsetof(zova_bound_store_info, bound_set_id_len) == 40 &&
                  offsetof(zova_bound_store_info, epoch) == 48,
              "bound store info layout is stable");
static_assert(sizeof(zova_database_bound_store_info_request) == 32 &&
                  offsetof(zova_database_bound_store_info_request, out_info) == 16 &&
                  offsetof(zova_database_bound_store_info_request, name) == 24,
              "bound store info request layout is stable");
static_assert(sizeof(zova_store_info) == 40 && offsetof(zova_store_info, slot) == 4 && offsetof(zova_store_info, name) == 8 &&
                  offsetof(zova_store_info, name_len) == 16 && offsetof(zova_store_info, path) == 24 &&
                  offsetof(zova_store_info, path_len) == 32,
              "store info layout is stable");
static_assert(sizeof(zova_store_list) == 16 && offsetof(zova_store_list, len) == 8, "store list layout is stable");
static_assert(sizeof(zova_database_list_stores_request) == 16 && offsetof(zova_database_list_stores_request, out_list) == 8,
              "list stores request layout is stable");
static_assert(ZOVA_FORMAT_CURRENT == 0, "format compatibility values are stable");
static_assert(ZOVA_FORMAT_MIGRATABLE == 1, "format compatibility values are stable");
static_assert(ZOVA_FORMAT_UNSUPPORTED_LEGACY == 2, "format compatibility values are stable");
static_assert(ZOVA_FORMAT_UNSUPPORTED_FUTURE == 3, "format compatibility values are stable");
static_assert(sizeof(zova_database_format_info) == 8, "format info is fixed 8-byte layout");
static_assert(alignof(zova_database_format_info) == 4, "format info alignment is stable");
static_assert(offsetof(zova_database_format_info, format_version) == 0, "format info layout is stable");
static_assert(offsetof(zova_database_format_info, compatibility) == 4, "format info layout is stable");
static_assert(sizeof(zova_database_probe_format_request) == 24, "probe request is fixed layout");
static_assert(alignof(zova_database_probe_format_request) == 8, "probe request alignment is stable");
static_assert(offsetof(zova_database_probe_format_request, path) == 0, "probe request layout is stable");
static_assert(offsetof(zova_database_probe_format_request, out_info) == 8, "probe request layout is stable");
static_assert(offsetof(zova_database_probe_format_request, out_error_message) == 16, "probe request layout is stable");
static_assert(sizeof(zova_database_migrate_request) == 32, "migrate request is fixed layout");
static_assert(alignof(zova_database_migrate_request) == 8, "migrate request alignment is stable");
static_assert(offsetof(zova_database_migrate_request, source_path) == 0, "migrate request layout is stable");
static_assert(offsetof(zova_database_migrate_request, destination_path) == 8, "migrate request layout is stable");
static_assert(offsetof(zova_database_migrate_request, flags) == 16, "migrate request layout is stable");
static_assert(offsetof(zova_database_migrate_request, out_error_message) == 24, "migrate request layout is stable");
static_assert(ZOVA_AUTO_VACUUM_NONE == 0, "auto-vacuum values are stable");
static_assert(ZOVA_AUTO_VACUUM_FULL == 1, "auto-vacuum values are stable");
static_assert(ZOVA_AUTO_VACUUM_INCREMENTAL == 2, "auto-vacuum values are stable");
static_assert(ZOVA_RECLAIM_MAX_MEMBERS == 31, "reclaim member capacity is main plus 30 stores");
static_assert(sizeof(zova_reclaimed_member) == 32, "reclaimed member is fixed layout");
static_assert(offsetof(zova_reclaimed_member, member) == 0, "reclaimed member layout is stable");
static_assert(offsetof(zova_reclaimed_member, auto_vacuum) == 4, "reclaimed member layout is stable");
static_assert(offsetof(zova_reclaimed_member, page_size) == 8, "reclaimed member layout is stable");
static_assert(offsetof(zova_reclaimed_member, slot) == 12, "reclaimed member layout is stable");
static_assert(offsetof(zova_reclaimed_member, pages_released) == 16, "reclaimed member layout is stable");
static_assert(offsetof(zova_reclaimed_member, free_pages_left) == 24, "reclaimed member layout is stable");
static_assert(offsetof(zova_reclaim_result, members) == sizeof(size_t), "reclaim result layout is stable");
static_assert(sizeof(zova_reclaim_result) == sizeof(size_t) + 31 * sizeof(zova_reclaimed_member), "reclaim result is fixed layout");
static_assert(offsetof(zova_database_reclaim_request, max_pages) == 8, "reclaim request layout is stable");
static_assert(offsetof(zova_database_reclaim_request, step_pages) == 16, "reclaim request layout is stable");
static_assert(offsetof(zova_database_reclaim_request, out_result) == 24, "reclaim request layout is stable");
static_assert(ZOVA_CHECKPOINT_PASSIVE == 0 && ZOVA_CHECKPOINT_FULL == 1 && ZOVA_CHECKPOINT_RESTART == 2 &&
                  ZOVA_CHECKPOINT_TRUNCATE == 3,
              "checkpoint mode values are stable");
static_assert(ZOVA_CHECKPOINT_MAX_MEMBERS == 31, "checkpoint member capacity is main plus 30 stores");
static_assert(sizeof(zova_checkpointed_member) == 32, "checkpointed member is fixed layout");
static_assert(offsetof(zova_checkpointed_member, busy) == 4, "checkpointed member layout is stable");
static_assert(offsetof(zova_checkpointed_member, wal_frames) == 8, "checkpointed member layout is stable");
static_assert(offsetof(zova_checkpointed_member, checkpointed_frames) == 16, "checkpointed member layout is stable");
static_assert(offsetof(zova_checkpointed_member, slot) == 24, "checkpointed member layout is stable");
static_assert(sizeof(zova_checkpoint_result) == sizeof(size_t) + 31 * sizeof(zova_checkpointed_member), "checkpoint result is fixed layout");
static_assert(offsetof(zova_database_checkpoint_request, mode) == 8, "checkpoint request layout is stable");
static_assert(offsetof(zova_database_checkpoint_request, out_result) == 16, "checkpoint request layout is stable");
static_assert(ZOVA_OBJECT_PROFILE_DEDUPLICATION == 0, "object profile values are stable");
static_assert(ZOVA_OBJECT_PROFILE_STREAMING == 1, "object profile values are stable");
static_assert(sizeof(zova_object_put_options) == sizeof(int), "object options use a C int");

int main() {
    if (zova_database_open_for_extension_upgrade(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_create_with_plugins(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_open_with_plugins(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_open_for_extension_upgrade_with_plugins(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_migrate_with_extensions(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_migrate_with_progress(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_backup_with_progress(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_compact_with_progress(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_reclaim(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_checkpoint(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_set_commit_protocol(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_commit_protocol(nullptr, nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_enable_replication(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_disable_replication(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_standby_create(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_standby_open(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_standby_close(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_standby_receive(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_standby_apply(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_standby_positions(nullptr, nullptr, nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_standby_open_prepared_records(nullptr, nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_standby_open_prepared_xids(nullptr, nullptr, 0, nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_standby_wait(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_standby_promote(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_commit_token(nullptr, nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_begin_preparable(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_prepare_transaction(nullptr, nullptr, nullptr, nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_resolve_prepared(nullptr, nullptr, ZOVA_PREPARED_COMMIT, nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_prepared_outcome(nullptr, nullptr, nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_forget_prepared(nullptr, nullptr, nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_prepared_list(nullptr, nullptr, 0, nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_export_bootstrap(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_acknowledge_standby(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_forget_standby(nullptr, nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_replication_token_position(nullptr, nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_set_replication_options(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_replication_status(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_track_table(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_untrack_table(nullptr, nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_set_tracking_budgets(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_register_tracking_consumer(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_unregister_tracking_consumer(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_tracking_consumer_expiry(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_read_tracking_page(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_acknowledge_tracking(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_maintain_tracking(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_reset_tracking(nullptr, nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_tracking_status(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_start_index_build(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_resume_index_build(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_cancel_index_build(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_index_build_step(nullptr, nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_index_build_cancel(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_index_build_get_progress(nullptr, nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_index_build_get_violation(nullptr, nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_index_build_destroy(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_list_index_builds(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_remint_history(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_history_position(nullptr, nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_read_envelope(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_producer_open(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_producer_run(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_producer_stop(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_producer_close(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_pool_open(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_pool_close(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_pool_reader_count(nullptr, nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_pool_writer_count(nullptr, nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_pool_acquire_reader(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_pool_acquire_writer(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_pool_release(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_pool_register_function(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_pool_set_object_compression(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_create_store(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_bind_store(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_split_store(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_unbind_store(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_relocate_stores(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_bound_store_info(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_extension_upgrade(nullptr) != ZOVA_INVALID_ARGUMENT ||
        zova_database_extension_rebuild(nullptr) != ZOVA_INVALID_ARGUMENT) return 1;
    zova_database *db = nullptr;
    zova_statement *statement = nullptr;
    zova_subscription *subscription = nullptr;
    zova_buffer buffer = {};
    zova_text text = {};
    zova_notification notification = {};
    zova_object_manifest manifest = {};
    zova_object_reader *object_reader = nullptr;
    zova_object_put_options object_options = {ZOVA_OBJECT_PROFILE_DEDUPLICATION};
    zova_object_put_with_options_request object_put_with_options = {};
    object_put_with_options.options = object_options;
    zova_object_writer_create_with_options_request object_writer_with_options = {};
    object_writer_with_options.options = object_options;
    zova_object_reader_create_request object_reader_create = {};
    object_reader_create.out_reader = &object_reader;
    zova_object_reader_read_request object_reader_read = {};
    object_reader_read.reader = object_reader;
    zova_object_reader_destroy_request object_reader_destroy = {};
    object_reader_destroy.reader = &object_reader;
    zova_object_seekable_reader *seekable_reader = nullptr;
    uint64_t seekable_size = 0;
    zova_object_seekable_reader_create_request seekable_create = {};
    seekable_create.out_reader = &seekable_reader;
    seekable_create.out_size = &seekable_size;
    zova_object_seekable_reader_read_request seekable_read = {};
    seekable_read.reader = seekable_reader;
    zova_object_seekable_reader_seek_request seekable_seek = {};
    seekable_seek.reader = seekable_reader;
    seekable_seek.offset = 0;
    zova_object_seekable_reader_destroy_request seekable_destroy = {};
    seekable_destroy.reader = &seekable_reader;
    zova_object_id id = {};
    zova_vector vector = {};
    zova_vector_search_results search_results = {};
    zova_vector_collection_info collection_info = {};
    zova_vector_collection_list collection_list = {};
    zova_graph_info graph_info = {};
    zova_graph_list graph_list = {};
    zova_graph_node graph_node = {};
    zova_graph_edge graph_edge = {};
    zova_graph_neighbor_results graph_neighbors = {};
    zova_graph_keyed_neighbor_results graph_keyed_neighbors = {};
    zova_graph_keyed_node_results graph_keyed_nodes = {};
    zova_graph_keyed_edge_results graph_keyed_edges = {};
    zova_graph_edge_payload_results graph_edge_payloads = {};
    zova_graph_scan_results graph_scan = {};
    zova_graph_walk_results graph_walk = {};
    zova_extension_info extension_info = {};
    zova_extension_list extension_list = {};
    zova_vector_collection_options options = {
        3,
        ZOVA_VECTOR_METRIC_COSINE,
        ZOVA_VECTOR_ELEMENT_TYPE_F32,
    };
    int8_t i8_values[2] = {1, 2};
    zova_vector_values typed_values = {};
    typed_values.element_type = ZOVA_VECTOR_ELEMENT_TYPE_I8;
    typed_values.i8_values = i8_values;
    typed_values.values_len = 2;
    zova_vector_input vector_inputs[1] = {};
    vector_inputs[0].id = "chunk-001";
    vector_inputs[0].values = typed_values;
    zova_vector_put_many_request put_many_request = {};
    put_many_request.vectors = vector_inputs;
    put_many_request.vectors_len = 1;
    const char *vector_ids[1] = {"chunk-001"};
    zova_vector_delete_many_request vector_delete_many_request = {};
    vector_delete_many_request.collection_name = "chunks";
    vector_delete_many_request.vector_ids = vector_ids;
    vector_delete_many_request.vector_count = 1;
    zova_database_prepare_request prepare_request = {};
    prepare_request.out_statement = &statement;
    zova_database_last_insert_rowid_request last_rowid_request = {};
    int64_t last_rowid = 0;
    last_rowid_request.out_rowid = &last_rowid;
    zova_database_changes_request changes_request = {};
    int64_t changes = 0;
    changes_request.out_changes = &changes;
    zova_database_total_changes_request total_changes_request = {};
    int64_t total_changes = 0;
    total_changes_request.out_total_changes = &total_changes;
    zova_database_notify_request notify_request = {};
    notify_request.channel = "events";
    notify_request.payload = reinterpret_cast<const uint8_t *>("changed");
    notify_request.payload_len = 7;
    zova_database_listen_request listen_request = {};
    listen_request.channel = "events";
    listen_request.out_subscription = &subscription;
    zova_subscription_try_receive_request receive_request = {};
    uint8_t has_notification = 0;
    receive_request.subscription = subscription;
    receive_request.out_notification = &notification;
    receive_request.out_has_notification = &has_notification;
    zova_statement_step_request step_request = {};
    step_request.statement = statement;
    zova_step_result step_result = ZOVA_STEP_DONE;
    step_request.out_result = &step_result;
    zova_statement_bind_text_request bind_text_request = {};
    bind_text_request.data = reinterpret_cast<const uint8_t *>("hello");
    bind_text_request.len = 5;
    zova_statement_column_type_request column_type_request = {};
    zova_column_type column_type = ZOVA_COLUMN_NULL;
    column_type_request.out_type = &column_type;
    zova_statement_column_name_request column_name_request = {};
    column_name_request.out_name = &text;
    zova_statement_column_text_request column_text_request = {};
    column_text_request.out_text = &text;
    zova_statement_column_blob_request column_blob_request = {};
    column_blob_request.out_buffer = &buffer;
    zova_database_simple_request simple_request = {};
    simple_request.db = db;
    zova_database_savepoint_request savepoint_request = {};
    savepoint_request.db = db;
    savepoint_request.name = "sp_one";
    zova_database_backup_request backup_request = {};
    backup_request.db = db;
    backup_request.destination_path = "backup.zova";
    zova_database_compact_request compact_request = {};
    compact_request.db = db;
    compact_request.destination_path = "compact.zova";
    zova_database_restore_request restore_request = {};
    restore_request.source_path = "backup.zova";
    restore_request.destination_path = "restored.zova";
    zova_database_format_info format_info = {};
    zova_database_probe_format_request probe_request = {};
    probe_request.path = "test.zova";
    probe_request.out_info = &format_info;
    zova_database_migrate_request migrate_request = {};
    migrate_request.source_path = "src.zova";
    migrate_request.destination_path = "dst.zova";
    migrate_request.flags = ZOVA_MIGRATE_NO_VERIFY | ZOVA_MIGRATE_PLAIN_WAL;
    const auto probe_fn = &zova_database_probe_format;
    const auto migrate_fn = &zova_database_migrate;
    zova_database_open_plugins_request plugins_request = {};
    plugins_request.plugin_count = 0;
    zova_database_migrate_extensions_request migrate_extensions_request = {};
    migrate_extensions_request.plugins = plugins_request.plugins;
    (void)migrate_extensions_request;
    zova_progress_fn progress_fn = [](void *, const zova_progress *progress) -> int32_t {
        return progress->phase == ZOVA_PROGRESS_PUBLISH && progress->member == ZOVA_PROGRESS_MEMBER_NONE ? 0 : 1;
    };
    zova_database_migrate_progress_request migrate_progress_request = {};
    migrate_progress_request.progress = progress_fn;
    zova_database_backup_progress_request backup_progress_request = {};
    backup_progress_request.progress = progress_fn;
    zova_database_compact_progress_request compact_progress_request = {};
    compact_progress_request.progress_user_data = nullptr;
    (void)migrate_progress_request;
    (void)backup_progress_request;
    (void)compact_progress_request;
    (void)probe_fn;
    (void)migrate_fn;
    zova_vector_collection_info_get_request info_request = {};
    info_request.out_info = &collection_info;
    zova_vector_collection_create_request create_collection_request = {};
    create_collection_request.options = options;
    zova_vector_collections_list_request list_request = {};
    list_request.out_list = &collection_list;
    zova_vector_collection_delete_request delete_collection_request = {};
    delete_collection_request.name = "chunks";
    zova_vector_search_request search_request = {};
    search_request.collection_name = "chunks";
    search_request.query = typed_values;
    search_request.limit = 0;
    search_request.out_results = &search_results;
    zova_vector_search_multi_i8_request multi_i8_request = {};
    multi_i8_request.collection_name = "chunks";
    multi_i8_request.query_values = nullptr;
    multi_i8_request.query_values_len = 0;
    multi_i8_request.query_count = 0;
    multi_i8_request.dimensions = 0;
    multi_i8_request.candidate_ids = nullptr;
    multi_i8_request.mode = ZOVA_VECTOR_MULTI_I8_SEARCH_GLOBAL_MIN_COSINE;
    multi_i8_request.aggregation = ZOVA_VECTOR_MULTI_I8_AGGREGATION_MIN_COSINE;
    multi_i8_request.out_results = &search_results;
    zova_vector_put_request put_request = {};
    put_request.values = typed_values;
    zova_vector_get_request get_request = {};
    get_request.out_vector = &vector;
    zova_vector_search_within_request within_request = {};
    within_request.collection_name = "chunks";
    within_request.max_distance = 0.0;
    zova_vector_search_in_within_request in_within_request = {};
    in_within_request.collection_name = "chunks";
    in_within_request.candidate_ids = nullptr;
    zova_vector_search_by_id_request by_id_request = {};
    by_id_request.collection_name = "chunks";
    by_id_request.source_vector_id = "chunk-001";
    zova_vector_search_by_id_in_request by_id_in_request = {};
    by_id_in_request.collection_name = "chunks";
    by_id_in_request.source_vector_id = "chunk-001";
    by_id_in_request.candidate_ids = nullptr;
    zova_vector_search_by_id_within_request by_id_within_request = {};
    by_id_within_request.collection_name = "chunks";
    by_id_within_request.source_vector_id = "chunk-001";
    zova_vector_search_by_id_in_within_request by_id_in_within_request = {};
    by_id_in_within_request.collection_name = "chunks";
    by_id_in_within_request.source_vector_id = "chunk-001";
    by_id_in_within_request.candidate_ids = nullptr;
    zova_graph_create_request graph_create_request = {};
    graph_create_request.name = "app";
    zova_graph_exists_request graph_exists_request = {};
    uint8_t graph_exists = 0;
    graph_exists_request.out_exists = &graph_exists;
    zova_graph_info_get_request graph_info_request = {};
    graph_info_request.out_info = &graph_info;
    zova_graph_list_request graph_list_request = {};
    graph_list_request.out_list = &graph_list;
    zova_graph_delete_request graph_delete_request = {};
    graph_delete_request.name = "app";
    zova_graph_node_put_request graph_node_put_request = {};
    graph_node_put_request.graph_name = "app";
    graph_node_put_request.node_id = "message:1";
    graph_node_put_request.kind = "message";
    graph_node_put_request.target_type = ZOVA_GRAPH_TARGET_RECORD;
    zova_graph_node_get_request graph_node_get_request = {};
    graph_node_get_request.out_node = &graph_node;
    zova_graph_node_exists_request graph_node_exists_request = {};
    graph_node_exists_request.out_exists = &graph_exists;
    zova_graph_node_delete_request graph_node_delete_request = {};
    graph_node_delete_request.node_id = "message:1";
    zova_graph_node_input graph_node_input = {};
    graph_node_input.graph_name = "app";
    graph_node_input.node_id = "message:1";
    graph_node_input.kind = "message";
    graph_node_input.target_type = ZOVA_GRAPH_TARGET_NONE;
    zova_graph_node_put_many_request graph_node_put_many_request = {};
    graph_node_put_many_request.nodes = &graph_node_input;
    graph_node_put_many_request.nodes_len = 1;
    int64_t graph_node_key = 0;
    zova_graph_node_put_many_keyed_request graph_node_put_many_keyed_request = {};
    graph_node_put_many_keyed_request.nodes = &graph_node_input;
    graph_node_put_many_keyed_request.nodes_len = 1;
    graph_node_put_many_keyed_request.out_node_keys = &graph_node_key;
    graph_node_put_many_keyed_request.out_node_keys_capacity = 1;
    zova_graph_fresh_node_input fresh_node_input = {};
    fresh_node_input.node_id = "fresh";
    fresh_node_input.kind = "node";
    zova_graph_fresh_edge_input fresh_edge_input = {};
    fresh_edge_input.edge_type = "links";
    zova_graph_build_fresh_keyed_request fresh_build_request = {};
    fresh_build_request.graph_name = "fresh";
    fresh_build_request.nodes = &fresh_node_input;
    fresh_build_request.nodes_len = 1;
    fresh_build_request.edges = &fresh_edge_input;
    fresh_build_request.edges_len = 1;
    const auto prepared_fresh_build = &zova_graph_build_fresh_prepared_keyed;
    (void)prepared_fresh_build;
    zova_graph_fresh_edge_payload_input fresh_payload_edge = {};
    fresh_payload_edge.edge_type = "links";
    zova_graph_build_fresh_prepared_keyed_with_payloads_request payload_build_request = {};
    payload_build_request.nodes = &fresh_node_input;
    payload_build_request.nodes_len = 1;
    payload_build_request.edges = &fresh_payload_edge;
    payload_build_request.edges_len = 1;
    const auto prepared_payload_build = &zova_graph_build_fresh_prepared_keyed_with_payloads;
    (void)prepared_payload_build;
    zova_graph_node_delete_many_request graph_node_delete_many_request = {};
    graph_node_delete_many_request.graph_name = "app";
    graph_node_delete_many_request.node_ids = nullptr;
    zova_graph_edge_put_request graph_edge_put_request = {};
    graph_edge_put_request.edge_type = "contains";
    zova_graph_edge_input graph_edge_input = {};
    graph_edge_input.graph_name = "app";
    graph_edge_input.from_node_id = "message:1";
    graph_edge_input.edge_type = "contains";
    graph_edge_input.to_node_id = "message:2";
    zova_graph_edge_put_many_request graph_edge_put_many_request = {};
    graph_edge_put_many_request.edges = &graph_edge_input;
    graph_edge_put_many_request.edges_len = 1;
    int64_t graph_edge_key = 0;
    zova_graph_edge_put_many_keyed_request graph_edge_put_many_keyed_request = {};
    graph_edge_put_many_keyed_request.edges = &graph_edge_input;
    graph_edge_put_many_keyed_request.edges_len = 1;
    graph_edge_put_many_keyed_request.out_edge_keys = &graph_edge_key;
    graph_edge_put_many_keyed_request.out_edge_keys_capacity = 1;
    fresh_build_request.out_node_keys = &graph_node_key;
    fresh_build_request.out_node_keys_capacity = 1;
    fresh_build_request.out_edge_keys = &graph_edge_key;
    fresh_build_request.out_edge_keys_capacity = 1;
    zova_graph_edge_delete_many_request graph_edge_delete_many_request = {};
    graph_edge_delete_many_request.edges = &graph_edge_input;
    graph_edge_delete_many_request.edges_len = 1;
    zova_graph_edge_get_request graph_edge_get_request = {};
    graph_edge_get_request.out_edge = &graph_edge;
    zova_graph_edge_exists_request graph_edge_exists_request = {};
    graph_edge_exists_request.out_exists = &graph_exists;
    zova_graph_edge_delete_request graph_edge_delete_request = {};
    graph_edge_delete_request.edge_type = "contains";
    zova_graph_neighbors_request graph_neighbors_request = {};
    graph_neighbors_request.direction = ZOVA_GRAPH_NEIGHBOR_OUTGOING;
    graph_neighbors_request.out_results = &graph_neighbors;
    zova_graph_neighbors_keyed_request graph_neighbors_keyed_request = {};
    graph_neighbors_keyed_request.direction = ZOVA_GRAPH_NEIGHBOR_OUTGOING;
    graph_neighbors_keyed_request.out_results = &graph_keyed_neighbors;
    zova_graph_nodes_get_many_keyed_request graph_nodes_get_many_keyed_request = {};
    graph_nodes_get_many_keyed_request.node_keys = &graph_node_key;
    graph_nodes_get_many_keyed_request.key_count = 1;
    graph_nodes_get_many_keyed_request.out_results = &graph_keyed_nodes;
    zova_graph_edges_get_many_keyed_request graph_edges_get_many_keyed_request = {};
    graph_edges_get_many_keyed_request.edge_keys = &graph_edge_key;
    graph_edges_get_many_keyed_request.key_count = 1;
    graph_edges_get_many_keyed_request.out_results = &graph_keyed_edges;
    zova_graph_edge_payload_get_many_request payload_get_request = {};
    payload_get_request.edge_keys = &graph_edge_key;
    payload_get_request.key_count = 1;
    payload_get_request.out_results = &graph_edge_payloads;
    zova_graph_edge_payload_replacement payload_replacement = {};
    payload_replacement.edge_key = graph_edge_key;
    zova_graph_edge_payload_replace_many_request payload_replace_request = {};
    payload_replace_request.replacements = &payload_replacement;
    payload_replace_request.replacement_count = 1;
    zova_fresh_build *fresh_builder = nullptr;
    zova_fresh_build_begin_request fresh_begin_request = {};
    fresh_begin_request.out_build = &fresh_builder;
    zova_fresh_value fresh_value = {};
    fresh_value.value_type = ZOVA_FRESH_VALUE_NULL;
    const char *fresh_columns[] = {"value"};
    zova_fresh_build_rows_request fresh_rows_request = {};
    fresh_rows_request.column_names = fresh_columns;
    fresh_rows_request.column_count = 1;
    fresh_rows_request.values = &fresh_value;
    fresh_rows_request.row_count = 1;
    zova_fresh_build_profile fresh_profile = {};
    zova_fresh_build_graph_request fresh_graph_request = {};
    int64_t provisional_node_key = 0;
    int64_t provisional_edge_key = 0;
    fresh_graph_request.out_node_keys = &provisional_node_key;
    fresh_graph_request.out_node_keys_capacity = 1;
    fresh_graph_request.out_edge_keys = &provisional_edge_key;
    fresh_graph_request.out_edge_keys_capacity = 1;
    zova_fresh_build_finish_request fresh_finish_request = {};
    fresh_finish_request.out_profile = &fresh_profile;
    const auto fresh_table_rows = &zova_fresh_build_table_rows;
    const auto fresh_fts_rows = &zova_fresh_build_fts_rows;
    const auto fresh_graph = &zova_fresh_build_graph;
    const auto fresh_vectors = &zova_fresh_build_vectors;
    const auto fresh_finish = &zova_fresh_build_finish;
    const auto fresh_abort = &zova_fresh_build_abort;
    const auto fresh_destroy = &zova_fresh_build_destroy;
    (void)fresh_table_rows; (void)fresh_fts_rows; (void)fresh_graph; (void)fresh_vectors;
    (void)fresh_finish; (void)fresh_abort; (void)fresh_destroy;
    uint64_t graph_degree = 0;
    zova_graph_degree_request graph_degree_request = {};
    graph_degree_request.direction = ZOVA_GRAPH_NEIGHBOR_OUTGOING;
    graph_degree_request.out_degree = &graph_degree;
    uint64_t graph_degrees[1] = {};
    zova_graph_degree_many_keyed_request graph_degree_many_keyed_request = {};
    graph_degree_many_keyed_request.node_keys = &graph_node_key;
    graph_degree_many_keyed_request.node_count = 1;
    graph_degree_many_keyed_request.direction = ZOVA_GRAPH_NEIGHBOR_OUTGOING;
    graph_degree_many_keyed_request.out_degrees = graph_degrees;
    graph_degree_many_keyed_request.out_degrees_capacity = 1;
    zova_graph_scan_request graph_scan_request = {};
    graph_scan_request.node_after = {0, 0};
    graph_scan_request.edge_after = {0, 0};
    graph_scan_request.out_results = &graph_scan;
    zova_graph_walk_request graph_walk_request = {};
    graph_walk_request.max_depth = 2;
    graph_walk_request.out_results = &graph_walk;
    zova_graph_walk_direction_request graph_walk_direction_request = {};
    graph_walk_direction_request.direction = ZOVA_GRAPH_NEIGHBOR_INCOMING;
    graph_walk_direction_request.out_results = &graph_walk;
    zova_graph_walk_profile graph_walk_profile = {};
    zova_graph_walk_direction_profiled_request graph_walk_profiled_request = {};
    graph_walk_profiled_request.direction = ZOVA_GRAPH_NEIGHBOR_OUTGOING;
    graph_walk_profiled_request.out_results = &graph_walk;
    graph_walk_profiled_request.out_profile = &graph_walk_profile;
    zova_database_extension_request extension_request = {};
    extension_request.db = db;
    extension_request.name = "trgm";
    zova_database_extension_info_request extension_info_request = {};
    extension_info_request.db = db;
    extension_info_request.name = "trgm";
    extension_info_request.out_info = &extension_info;
    zova_database_extension_list_request extension_list_request = {};
    extension_list_request.db = db;
    extension_list_request.out_list = &extension_list;

    zova_buffer_free(&buffer);
    zova_text_free(&text);
    zova_notification_free(&notification);
    zova_object_manifest_free(&manifest);
    zova_vector_free(&vector);
    zova_vector_search_results_free(&search_results);
    zova_vector_collection_info_free(&collection_info);
    zova_vector_collection_list_free(&collection_list);
    zova_graph_info_free(&graph_info);
    zova_graph_list_free(&graph_list);
    zova_graph_node_free(&graph_node);
    zova_graph_edge_free(&graph_edge);
    zova_graph_neighbor_results_free(&graph_neighbors);
    zova_graph_keyed_neighbor_results_free(&graph_keyed_neighbors);
    zova_graph_keyed_node_results_free(&graph_keyed_nodes);
    zova_graph_keyed_edge_results_free(&graph_keyed_edges);
    zova_graph_edge_payload_results_free(&graph_edge_payloads);
    zova_graph_scan_results_free(&graph_scan);
    zova_graph_walk_results_free(&graph_walk);
    zova_extension_info_free(&extension_info);
    zova_extension_list_free(&extension_list);

    return zova_database_close(db) == ZOVA_INVALID_ARGUMENT &&
                   options.metric == ZOVA_VECTOR_METRIC_COSINE &&
                   options.element_type == ZOVA_VECTOR_ELEMENT_TYPE_F32 &&
                   put_many_request.vectors_len == 1 &&
                   create_collection_request.options.element_type == ZOVA_VECTOR_ELEMENT_TYPE_F32 &&
                   put_request.values.values_len == 2 &&
                   get_request.out_vector == &vector &&
                   search_request.out_results == &search_results &&
                   info_request.out_info == &collection_info &&
                   list_request.out_list == &collection_list &&
                   delete_collection_request.name != nullptr &&
                   within_request.max_distance == 0.0 &&
                   in_within_request.candidate_ids == nullptr &&
                   by_id_request.source_vector_id != nullptr &&
                   by_id_in_request.candidate_ids == nullptr &&
                   by_id_within_request.source_vector_id != nullptr &&
                   by_id_in_within_request.candidate_ids == nullptr &&
                   graph_create_request.name != nullptr &&
                   graph_exists_request.out_exists == &graph_exists &&
                   graph_info_request.out_info == &graph_info &&
                   graph_list_request.out_list == &graph_list &&
                   graph_delete_request.name != nullptr &&
                   graph_node_put_request.target_type == ZOVA_GRAPH_TARGET_RECORD &&
                   graph_node_get_request.out_node == &graph_node &&
                   graph_node_exists_request.out_exists == &graph_exists &&
                   graph_node_delete_request.node_id != nullptr &&
                   graph_edge_put_request.edge_type != nullptr &&
                   graph_edge_get_request.out_edge == &graph_edge &&
                   graph_edge_exists_request.out_exists == &graph_exists &&
                   graph_edge_delete_request.edge_type != nullptr &&
                   graph_neighbors_request.direction == ZOVA_GRAPH_NEIGHBOR_OUTGOING &&
                   graph_neighbors_request.out_results == &graph_neighbors &&
                   graph_node_put_many_keyed_request.out_node_keys == &graph_node_key &&
                   graph_node_put_many_keyed_request.out_node_keys_capacity == 1 &&
                   graph_edge_put_many_keyed_request.out_edge_keys == &graph_edge_key &&
                   graph_edge_put_many_keyed_request.out_edge_keys_capacity == 1 &&
                   graph_neighbors_keyed_request.out_results == &graph_keyed_neighbors &&
                   graph_degree_many_keyed_request.out_degrees == graph_degrees &&
                   graph_scan_request.out_results == &graph_scan &&
                   graph_walk_request.max_depth == 2 &&
                   graph_walk_request.out_results == &graph_walk &&
                   graph_walk_direction_request.direction == ZOVA_GRAPH_NEIGHBOR_INCOMING &&
                   graph_walk_direction_request.out_results == &graph_walk &&
                   graph_walk_profiled_request.direction == ZOVA_GRAPH_NEIGHBOR_OUTGOING &&
                   graph_walk_profiled_request.out_results == &graph_walk &&
                   graph_walk_profiled_request.out_profile == &graph_walk_profile &&
                   graph_walk_profile.result_count == 0 &&
                   extension_request.name != nullptr &&
                   extension_info_request.out_info == &extension_info &&
                   extension_list_request.out_list == &extension_list &&
                   zova_status_name(ZOVA_EXTENSION_UNAVAILABLE) != nullptr &&
                   zova_status_name(ZOVA_GRAPH_INVALID) != nullptr &&
                   zova_status_name(ZOVA_VECTOR_INVALID) != nullptr &&
                   zova_status_name(ZOVA_OK) != nullptr &&
                   zova_abi_version_string() != nullptr &&
                   prepare_request.out_statement == &statement &&
                   last_rowid_request.out_rowid == &last_rowid &&
                   changes_request.out_changes == &changes &&
                   total_changes_request.out_total_changes == &total_changes &&
                   notify_request.payload_len == 7 &&
                   listen_request.out_subscription == &subscription &&
                   receive_request.out_notification == &notification &&
                   receive_request.out_has_notification == &has_notification &&
                   zova_subscription_close(subscription) == ZOVA_INVALID_ARGUMENT &&
                   step_request.out_result == &step_result &&
                   bind_text_request.len == 5 &&
                   column_type_request.out_type == &column_type &&
                   column_name_request.out_name == &text &&
                   column_text_request.out_text == &text &&
                   column_blob_request.out_buffer == &buffer &&
                    simple_request.db == db &&
                    probe_request.path != nullptr &&
                    probe_request.out_info == &format_info &&
                    migrate_request.flags == (ZOVA_MIGRATE_NO_VERIFY | ZOVA_MIGRATE_PLAIN_WAL) &&
                    format_info.format_version == 0 &&
                    probe_fn != nullptr &&
                    migrate_fn != nullptr &&
                    savepoint_request.name != nullptr &&
                   backup_request.destination_path != nullptr &&
                   compact_request.destination_path != nullptr &&
                   restore_request.source_path != nullptr &&
                   id.bytes[0] == 0
               ? 0
               : 1;
}
