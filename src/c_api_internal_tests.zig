const std = @import("std");
const c_api_internal = @import("c_api_internal.zig");
const databaseHandleRaw = @import("c_api/handles.zig").databaseHandleRaw;
const FreshBuildHandle = @import("c_api/handles.zig").FreshBuildHandle;
const setLastErrorCopy = @import("c_api/errors.zig").setLastErrorCopy;
const emptyExtensionInfo = @import("c_api/results.zig").emptyExtensionInfo;
const emptyExtensionList = @import("c_api/results.zig").emptyExtensionList;
const emptyNotification = @import("c_api/results.zig").emptyNotification;
const emptyVector = @import("c_api/results.zig").emptyVector;
const emptyVectorCollectionInfo = @import("c_api/results.zig").emptyVectorCollectionInfo;
const emptyVectorSearchResults = @import("c_api/results.zig").emptyVectorSearchResults;
const f32AbiValues = @import("c_api/values.zig").f32AbiValues;
const freshBuildCacheDiagnostics = @import("c_api/fresh_build.zig").freshBuildCacheDiagnostics;
const i8AbiValues = @import("c_api/values.zig").i8AbiValues;
const sqlite = @import("sqlite.zig");
const zova = @import("zova.zig");
const zova_buffer = @import("c_api/types.zig").zova_buffer;
const zova_buffer_free = @import("c_api/results.zig").zova_buffer_free;
const ZOVA_COMPACT_NO_VERIFY = @import("c_api/types.zig").ZOVA_COMPACT_NO_VERIFY;
const zova_database = @import("c_api/types.zig").zova_database;
const zova_database_backup = @import("c_api/database.zig").zova_database_backup;
const zova_database_begin = @import("c_api/database.zig").zova_database_begin;
const zova_database_begin_immediate = @import("c_api/database.zig").zova_database_begin_immediate;
const zova_database_changes = @import("c_api/database.zig").zova_database_changes;
const zova_database_close = @import("c_api/database.zig").zova_database_close;
const zova_database_commit = @import("c_api/database.zig").zova_database_commit;
const zova_database_compact = @import("c_api/database.zig").zova_database_compact;
const zova_database_create = @import("c_api/database.zig").zova_database_create;

/// Create a plain WAL database through the C ABI, for tests of store
/// management, plain WAL itself, or protocol switching.
fn createPlainC(path: [*:0]const u8, out_db: *?*zova_database) zova_status {
    return c_api_internal.zova_database_create_with_options(&.{
        .path = path,
        .page_size = 0,
        .out_db = out_db,
        .out_error_message = null,
        .commit_protocol = c_api_internal.ZOVA_COMMIT_PROTOCOL_PLAIN_WAL,
    });
}
const zova_database_create_memory = @import("c_api/database.zig").zova_database_create_memory;
const zova_database_create_with_extensions = @import("c_api/database.zig").zova_database_create_with_extensions;
const zova_database_exec = @import("c_api/database.zig").zova_database_exec;
const zova_database_extension_check = @import("c_api/extensions.zig").zova_database_extension_check;
const zova_database_extension_check_all = @import("c_api/extensions.zig").zova_database_extension_check_all;
const zova_database_extension_drop = @import("c_api/extensions.zig").zova_database_extension_drop;
const zova_database_extension_info = @import("c_api/extensions.zig").zova_database_extension_info;
const zova_database_extension_install = @import("c_api/extensions.zig").zova_database_extension_install;
const zova_database_extension_list = @import("c_api/extensions.zig").zova_database_extension_list;
const zova_database_format_info = @import("c_api/types.zig").zova_database_format_info;
const zova_database_last_error_message = @import("c_api/errors.zig").zova_database_last_error_message;
const zova_database_last_insert_rowid = @import("c_api/database.zig").zova_database_last_insert_rowid;
const zova_database_listen = @import("c_api/notifications.zig").zova_database_listen;
const zova_database_migrate = @import("c_api/database.zig").zova_database_migrate;
const zova_database_notify = @import("c_api/notifications.zig").zova_database_notify;
const zova_database_open = @import("c_api/database.zig").zova_database_open;
const zova_database_open_options_request = @import("c_api/types.zig").zova_database_open_options_request;
const zova_database_open_request = @import("c_api/types.zig").zova_database_open_request;
const zova_database_open_with_extensions = @import("c_api/database.zig").zova_database_open_with_extensions;
const zova_database_open_with_options = @import("c_api/database.zig").zova_database_open_with_options;
const zova_database_prepare = @import("c_api/statements.zig").zova_database_prepare;
const zova_database_probe_format = @import("c_api/database.zig").zova_database_probe_format;
const zova_database_register_function = @import("c_api/sql_functions.zig").zova_database_register_function;
const zova_database_release_savepoint = @import("c_api/database.zig").zova_database_release_savepoint;
const zova_database_restore = @import("c_api/database.zig").zova_database_restore;
const zova_database_rollback = @import("c_api/database.zig").zova_database_rollback;
const zova_database_rollback_to_savepoint = @import("c_api/database.zig").zova_database_rollback_to_savepoint;
const zova_database_savepoint = @import("c_api/database.zig").zova_database_savepoint;
const zova_database_set_busy_timeout = @import("c_api/database.zig").zova_database_set_busy_timeout;
const zova_database_total_changes = @import("c_api/database.zig").zova_database_total_changes;
const zova_database_vacuum = @import("c_api/database.zig").zova_database_vacuum;
const zova_extension_bundle_trust = @import("c_api/extensions.zig").zova_extension_bundle_trust;
const zova_extension_bundle_untrust = @import("c_api/extensions.zig").zova_extension_bundle_untrust;
const zova_extension_bundle_verify = @import("c_api/extensions.zig").zova_extension_bundle_verify;
const zova_extension_info_free = @import("c_api/results.zig").zova_extension_info_free;
const zova_extension_list_free = @import("c_api/results.zig").zova_extension_list_free;
const zova_format_compatibility = @import("c_api/types.zig").zova_format_compatibility;
const zova_fresh_build = @import("c_api/types.zig").zova_fresh_build;
const zova_fresh_build_abort = @import("c_api/fresh_build.zig").zova_fresh_build_abort;
const zova_fresh_build_begin = @import("c_api/fresh_build.zig").zova_fresh_build_begin;
const zova_fresh_build_destroy = @import("c_api/fresh_build.zig").zova_fresh_build_destroy;
const zova_fresh_build_finish = @import("c_api/fresh_build.zig").zova_fresh_build_finish;
const zova_fresh_build_fts_rows = @import("c_api/fresh_build.zig").zova_fresh_build_fts_rows;
const zova_fresh_build_graph = @import("c_api/fresh_build.zig").zova_fresh_build_graph;
const zova_fresh_build_profile = @import("c_api/types.zig").zova_fresh_build_profile;
const zova_fresh_build_table_rows = @import("c_api/fresh_build.zig").zova_fresh_build_table_rows;
const zova_fresh_build_vectors = @import("c_api/fresh_build.zig").zova_fresh_build_vectors;
const zova_fresh_value = @import("c_api/types.zig").zova_fresh_value;
const zova_graph_build_fresh_keyed = @import("c_api/graphs.zig").zova_graph_build_fresh_keyed;
const zova_graph_build_fresh_prepared_keyed = @import("c_api/graphs.zig").zova_graph_build_fresh_prepared_keyed;
const zova_graph_create = @import("c_api/graphs.zig").zova_graph_create;
const zova_graph_degree = @import("c_api/graphs.zig").zova_graph_degree;
const zova_graph_degree_many_keyed = @import("c_api/graphs.zig").zova_graph_degree_many_keyed;
const zova_graph_delete = @import("c_api/graphs.zig").zova_graph_delete;
const zova_graph_edge = @import("c_api/types.zig").zova_graph_edge;
const zova_graph_edge_delete = @import("c_api/graphs.zig").zova_graph_edge_delete;
const zova_graph_edge_delete_many = @import("c_api/graphs.zig").zova_graph_edge_delete_many;
const zova_graph_edge_exists = @import("c_api/graphs.zig").zova_graph_edge_exists;
const zova_graph_edge_free = @import("c_api/results.zig").zova_graph_edge_free;
const zova_graph_edge_get = @import("c_api/graphs.zig").zova_graph_edge_get;
const zova_graph_edge_payload_get_many = @import("c_api/graphs.zig").zova_graph_edge_payload_get_many;
const zova_graph_edge_payload_replace_many = @import("c_api/graphs.zig").zova_graph_edge_payload_replace_many;
const zova_graph_edge_payload_replacement = @import("c_api/types.zig").zova_graph_edge_payload_replacement;
const zova_graph_edge_payload_results = @import("c_api/types.zig").zova_graph_edge_payload_results;
const zova_graph_edge_payload_results_free = @import("c_api/results.zig").zova_graph_edge_payload_results_free;
const zova_graph_edge_put = @import("c_api/graphs.zig").zova_graph_edge_put;
const zova_graph_edge_put_many = @import("c_api/graphs.zig").zova_graph_edge_put_many;
const zova_graph_edge_put_many_keyed = @import("c_api/graphs.zig").zova_graph_edge_put_many_keyed;
const zova_graph_exists = @import("c_api/graphs.zig").zova_graph_exists;
const zova_graph_fresh_edge_payload_input = @import("c_api/types.zig").zova_graph_fresh_edge_payload_input;
const zova_graph_fresh_node_input = @import("c_api/types.zig").zova_graph_fresh_node_input;
const zova_graph_info = @import("c_api/types.zig").zova_graph_info;
const zova_graph_info_free = @import("c_api/results.zig").zova_graph_info_free;
const zova_graph_info_get = @import("c_api/graphs.zig").zova_graph_info_get;
const zova_graph_list = @import("c_api/types.zig").zova_graph_list;
const zova_graph_list_free = @import("c_api/results.zig").zova_graph_list_free;
const zova_graph_neighbor_direction = @import("c_api/types.zig").zova_graph_neighbor_direction;
const zova_graph_neighbor_results = @import("c_api/types.zig").zova_graph_neighbor_results;
const zova_graph_neighbor_results_free = @import("c_api/results.zig").zova_graph_neighbor_results_free;
const zova_graph_neighbors = @import("c_api/graphs.zig").zova_graph_neighbors;
const zova_graph_neighbors_keyed = @import("c_api/graphs.zig").zova_graph_neighbors_keyed;
const zova_graph_node = @import("c_api/types.zig").zova_graph_node;
const zova_graph_node_delete = @import("c_api/graphs.zig").zova_graph_node_delete;
const zova_graph_node_delete_many = @import("c_api/graphs.zig").zova_graph_node_delete_many;
const zova_graph_node_exists = @import("c_api/graphs.zig").zova_graph_node_exists;
const zova_graph_node_free = @import("c_api/results.zig").zova_graph_node_free;
const zova_graph_node_get = @import("c_api/graphs.zig").zova_graph_node_get;
const zova_graph_node_put = @import("c_api/graphs.zig").zova_graph_node_put;
const zova_graph_node_put_many = @import("c_api/graphs.zig").zova_graph_node_put_many;
const zova_graph_node_put_many_keyed = @import("c_api/graphs.zig").zova_graph_node_put_many_keyed;
const zova_graph_scan = @import("c_api/graphs.zig").zova_graph_scan;
const zova_graph_target_type = @import("c_api/types.zig").zova_graph_target_type;
const zova_graph_walk = @import("c_api/graphs.zig").zova_graph_walk;
const zova_graph_walk_direction = @import("c_api/graphs.zig").zova_graph_walk_direction;
const zova_graph_walk_direction_profiled = @import("c_api/graphs.zig").zova_graph_walk_direction_profiled;
const zova_graph_walk_profile = @import("c_api/types.zig").zova_graph_walk_profile;
const zova_graph_walk_results = @import("c_api/types.zig").zova_graph_walk_results;
const zova_graph_walk_results_free = @import("c_api/results.zig").zova_graph_walk_results_free;
const zova_graphs_list = @import("c_api/graphs.zig").zova_graphs_list;
const zova_kv_bytes = @import("c_api/types.zig").zova_kv_bytes;
const zova_kv_put = @import("c_api/kv.zig").zova_kv_put;
const zova_message = @import("c_api/types.zig").zova_message;
const zova_message_free = @import("c_api/results.zig").zova_message_free;
const ZOVA_MIGRATE_NO_VERIFY = @import("c_api/types.zig").ZOVA_MIGRATE_NO_VERIFY;
const zova_notification_free = @import("c_api/results.zig").zova_notification_free;
const zova_object_exists = @import("c_api/objects.zig").zova_object_exists;
const zova_object_id = @import("c_api/types.zig").zova_object_id;
const zova_object_id_from_bytes = @import("c_api/objects.zig").zova_object_id_from_bytes;
const zova_object_put = @import("c_api/objects.zig").zova_object_put;
const zova_object_compression = @import("c_api/types.zig").zova_object_compression;
const zova_object_set_compression = @import("c_api/objects.zig").zova_object_set_compression;
const ZOVA_OPEN_READ_ONLY = @import("c_api/types.zig").ZOVA_OPEN_READ_ONLY;
const zova_sql_function_call = @import("c_api/types.zig").zova_sql_function_call;
const ZOVA_SQL_FUNCTION_DETERMINISTIC = @import("c_api/types.zig").ZOVA_SQL_FUNCTION_DETERMINISTIC;
const ZOVA_SQL_FUNCTION_DIRECT_ONLY = @import("c_api/types.zig").ZOVA_SQL_FUNCTION_DIRECT_ONLY;
const ZOVA_SQL_FUNCTION_INNOCUOUS = @import("c_api/types.zig").ZOVA_SQL_FUNCTION_INNOCUOUS;
const zova_sql_result = @import("c_api/types.zig").zova_sql_result;
const zova_sql_result_type = @import("c_api/types.zig").zova_sql_result_type;
const zova_statement = @import("c_api/types.zig").zova_statement;
const zova_statement_bind_blob = @import("c_api/statements.zig").zova_statement_bind_blob;
const zova_statement_bind_double = @import("c_api/statements.zig").zova_statement_bind_double;
const zova_statement_bind_int64 = @import("c_api/statements.zig").zova_statement_bind_int64;
const zova_statement_bind_null = @import("c_api/statements.zig").zova_statement_bind_null;
const zova_statement_bind_text = @import("c_api/statements.zig").zova_statement_bind_text;
const zova_statement_clear_bindings = @import("c_api/statements.zig").zova_statement_clear_bindings;
const zova_statement_column_blob = @import("c_api/statements.zig").zova_statement_column_blob;
const zova_statement_column_count = @import("c_api/statements.zig").zova_statement_column_count;
const zova_statement_column_double = @import("c_api/statements.zig").zova_statement_column_double;
const zova_statement_column_int64 = @import("c_api/statements.zig").zova_statement_column_int64;
const zova_statement_column_name = @import("c_api/statements.zig").zova_statement_column_name;
const zova_statement_column_text = @import("c_api/statements.zig").zova_statement_column_text;
const zova_statement_column_type = @import("c_api/statements.zig").zova_statement_column_type;
const zova_statement_finalize = @import("c_api/statements.zig").zova_statement_finalize;
const zova_statement_parameter_count = @import("c_api/statements.zig").zova_statement_parameter_count;
const zova_statement_parameter_index = @import("c_api/statements.zig").zova_statement_parameter_index;
const zova_statement_reset = @import("c_api/statements.zig").zova_statement_reset;
const zova_statement_step = @import("c_api/statements.zig").zova_statement_step;
const zova_status = @import("c_api/types.zig").zova_status;
const zova_status_name = @import("c_api/errors.zig").zova_status_name;
const zova_step_result = @import("c_api/types.zig").zova_step_result;
const zova_subscription = @import("c_api/types.zig").zova_subscription;
const zova_subscription_close = @import("c_api/notifications.zig").zova_subscription_close;
const zova_subscription_try_receive = @import("c_api/notifications.zig").zova_subscription_try_receive;
const zova_text = @import("c_api/types.zig").zova_text;
const zova_text_free = @import("c_api/results.zig").zova_text_free;
const zova_vector = @import("c_api/types.zig").zova_vector;
const zova_vector_collection_create = @import("c_api/vectors.zig").zova_vector_collection_create;
const zova_vector_collection_create_request = @import("c_api/types.zig").zova_vector_collection_create_request;
const zova_vector_collection_delete = @import("c_api/vectors.zig").zova_vector_collection_delete;
const zova_vector_collection_delete_request = @import("c_api/types.zig").zova_vector_collection_delete_request;
const zova_vector_collection_info = @import("c_api/types.zig").zova_vector_collection_info;
const zova_vector_collection_info_free = @import("c_api/results.zig").zova_vector_collection_info_free;
const zova_vector_collection_info_get = @import("c_api/vectors.zig").zova_vector_collection_info_get;
const zova_vector_collection_info_get_request = @import("c_api/types.zig").zova_vector_collection_info_get_request;
const zova_vector_collection_list = @import("c_api/types.zig").zova_vector_collection_list;
const zova_vector_collection_list_free = @import("c_api/results.zig").zova_vector_collection_list_free;
const zova_vector_collections_list = @import("c_api/vectors.zig").zova_vector_collections_list;
const zova_vector_collections_list_request = @import("c_api/types.zig").zova_vector_collections_list_request;
const zova_vector_delete_many = @import("c_api/vectors.zig").zova_vector_delete_many;
const zova_vector_element_type = @import("c_api/types.zig").zova_vector_element_type;
const zova_vector_exists = @import("c_api/vectors.zig").zova_vector_exists;
const zova_vector_free = @import("c_api/results.zig").zova_vector_free;
const zova_vector_get = @import("c_api/vectors.zig").zova_vector_get;
const zova_vector_get_request = @import("c_api/types.zig").zova_vector_get_request;
const zova_vector_input = @import("c_api/types.zig").zova_vector_input;
const zova_vector_metric = @import("c_api/types.zig").zova_vector_metric;
const zova_vector_multi_i8_aggregation = @import("c_api/types.zig").zova_vector_multi_i8_aggregation;
const zova_vector_multi_i8_search_mode = @import("c_api/types.zig").zova_vector_multi_i8_search_mode;
const zova_vector_put = @import("c_api/vectors.zig").zova_vector_put;
const zova_vector_put_many = @import("c_api/vectors.zig").zova_vector_put_many;
const zova_vector_put_many_request = @import("c_api/types.zig").zova_vector_put_many_request;
const zova_vector_put_request = @import("c_api/types.zig").zova_vector_put_request;
const zova_vector_search = @import("c_api/vectors.zig").zova_vector_search;
const zova_vector_search_by_id = @import("c_api/vectors.zig").zova_vector_search_by_id;
const zova_vector_search_by_id_in = @import("c_api/vectors.zig").zova_vector_search_by_id_in;
const zova_vector_search_by_id_in_request = @import("c_api/types.zig").zova_vector_search_by_id_in_request;
const zova_vector_search_by_id_in_within = @import("c_api/vectors.zig").zova_vector_search_by_id_in_within;
const zova_vector_search_by_id_in_within_request = @import("c_api/types.zig").zova_vector_search_by_id_in_within_request;
const zova_vector_search_by_id_request = @import("c_api/types.zig").zova_vector_search_by_id_request;
const zova_vector_search_by_id_within = @import("c_api/vectors.zig").zova_vector_search_by_id_within;
const zova_vector_search_by_id_within_request = @import("c_api/types.zig").zova_vector_search_by_id_within_request;
const zova_vector_search_in = @import("c_api/vectors.zig").zova_vector_search_in;
const zova_vector_search_in_request = @import("c_api/types.zig").zova_vector_search_in_request;
const zova_vector_search_in_within = @import("c_api/vectors.zig").zova_vector_search_in_within;
const zova_vector_search_in_within_request = @import("c_api/types.zig").zova_vector_search_in_within_request;
const zova_vector_search_multi_i8 = @import("c_api/vectors.zig").zova_vector_search_multi_i8;
const zova_vector_search_request = @import("c_api/types.zig").zova_vector_search_request;
const zova_vector_search_results = @import("c_api/types.zig").zova_vector_search_results;
const zova_vector_search_results_free = @import("c_api/results.zig").zova_vector_search_results_free;
const zova_vector_search_within = @import("c_api/vectors.zig").zova_vector_search_within;
const zova_vector_search_within_request = @import("c_api/types.zig").zova_vector_search_within_request;
const zova_version = @import("version.zig");

test "c abi validates null pointers" {
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_create(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_create_with_extensions(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_open_with_options(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_open_with_extensions(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_extension_bundle_verify(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_extension_bundle_trust(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_extension_bundle_untrust(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_register_function(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_set_busy_timeout(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_object_id_from_bytes(null, 1, null));
    var id = zova_object_id{ .bytes = @as([32]u8, @splat(0)) };
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_object_id_from_bytes(null, 1, &id));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_collection_create(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_put(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_search(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_search_multi_i8(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_collection_info_get(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_collections_list(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_put_many(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_collection_delete(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_search_within(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_search_in_within(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_search_by_id(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_search_by_id_in(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_search_by_id_within(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_search_by_id_in_within(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_begin(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_begin_immediate(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_commit(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_rollback(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_vacuum(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_savepoint(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_rollback_to_savepoint(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_release_savepoint(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_backup(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_compact(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_restore(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_last_insert_rowid(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_changes(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_total_changes(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_notify(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_listen(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_subscription_try_receive(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_subscription_close(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_create(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_exists(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_info_get(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graphs_list(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_delete(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_node_put(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_node_put_many(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_node_put_many_keyed(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_build_fresh_keyed(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_build_fresh_prepared_keyed(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_node_get(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_node_exists(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_node_delete(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_node_delete_many(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_edge_put(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_edge_put_many(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_edge_put_many_keyed(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_edge_delete_many(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_edge_get(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_edge_exists(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_edge_delete(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_neighbors(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_neighbors_keyed(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_degree(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_degree_many_keyed(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_scan(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_walk(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_walk_direction(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_delete_many(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_prepare(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_statement_finalize(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_statement_step(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_statement_reset(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_statement_clear_bindings(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_statement_bind_null(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_statement_bind_int64(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_statement_bind_double(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_statement_bind_text(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_statement_bind_blob(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_statement_parameter_count(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_statement_parameter_index(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_statement_column_count(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_statement_column_name(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_statement_column_type(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_statement_column_int64(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_statement_column_double(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_statement_column_text(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_statement_column_blob(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_buffer_free_and_status_for_test());
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_probe_format(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_migrate(null));
}

test "c abi probe and migrate cover compatibility success failure and immutability" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();

    // helpers
    const copyFixture = struct {
        fn call(fixture: []const u8, dest: [:0]const u8) !void {
            const io2 = std.Io.Threaded.global_single_threaded.io();
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io2, fixture, std.testing.allocator, .limited(64 * 1024 * 1024));
            defer std.testing.allocator.free(bytes);
            try std.Io.Dir.cwd().writeFile(io2, .{ .sub_path = dest, .data = bytes });
        }
    }.call;
    const fileHash = struct {
        fn call(path: [:0]const u8) ![32]u8 {
            const io2 = std.Io.Threaded.global_single_threaded.io();
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io2, path, std.testing.allocator, .limited(64 * 1024 * 1024));
            defer std.testing.allocator.free(bytes);
            var d: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &d, .{});
            return d;
        }
    }.call;

    // Current format probe
    {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&buf, ".zig-cache/tmp/{s}/c-probe-current.zova", .{tmp.sub_path[0..]}, 0);
        {
            var db = try zova.Database.create(path);
            defer db.deinit();
        }
        var out: zova_database_format_info = undefined;
        out = .{ .format_version = 0xdeadbeef, .compatibility = 0x7fffffff };
        var msg = zova_message{ .data = null, .len = 0 };
        defer zova_message_free(&msg);
        try std.testing.expectEqual(zova_status.OK, zova_database_probe_format(&.{ .path = path, .out_info = &out, .out_error_message = &msg }));
        try std.testing.expectEqual(@as(u32, 16), out.format_version);
        try std.testing.expectEqual(@backingInt(zova_format_compatibility.CURRENT), out.compatibility);
    }
    // Migratable fixture
    {
        var src_buf: [std.fs.max_path_bytes]u8 = undefined;
        const src = try std.fmt.bufPrintSentinel(&src_buf, ".zig-cache/tmp/{s}/c-probe-migratable.zova", .{tmp.sub_path[0..]}, 0);
        try copyFixture("tests/fixtures/format-9.zova", src);
        var out: zova_database_format_info = undefined;
        out = .{};
        var msg = zova_message{ .data = null, .len = 0 };
        defer zova_message_free(&msg);
        try std.testing.expectEqual(zova_status.OK, zova_database_probe_format(&.{ .path = src, .out_info = &out, .out_error_message = &msg }));
        try std.testing.expectEqual(@as(u32, 9), out.format_version);
        try std.testing.expectEqual(@backingInt(zova_format_compatibility.MIGRATABLE), out.compatibility);
    }
    // Future and legacy synthetic
    for ([_]struct { ver: []const u8, expected: zova_format_compatibility }{
        .{ .ver = "17", .expected = .UNSUPPORTED_FUTURE },
        .{ .ver = "8", .expected = .UNSUPPORTED_LEGACY },
    }) |case| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&buf, ".zig-cache/tmp/{s}/c-probe-{s}.zova", .{ tmp.sub_path[0..], case.ver }, 0);
        {
            var db = try zova.Database.create(path);
            defer db.deinit();
        }
        {
            var raw = try sqlite.Database.open(path);
            defer raw.deinit();
            var stmt = try raw.prepare("update _zova_meta set value = ? where key = 'format_version'");
            defer stmt.deinit();
            try stmt.bindText(1, case.ver);
            _ = try stmt.step();
        }
        var out: zova_database_format_info = undefined;
        out = .{};
        var msg = zova_message{ .data = null, .len = 0 };
        defer zova_message_free(&msg);
        try std.testing.expectEqual(zova_status.OK, zova_database_probe_format(&.{ .path = path, .out_info = &out, .out_error_message = &msg }));
        try std.testing.expectEqual(@backingInt(case.expected), out.compatibility);
        try std.testing.expectEqual(try std.fmt.parseInt(u32, case.ver, 10), out.format_version);
    }
    // Successful migrate with source immutability and bound-store reporting
    {
        var src_buf: [std.fs.max_path_bytes]u8 = undefined;
        const src = try std.fmt.bufPrintSentinel(&src_buf, ".zig-cache/tmp/{s}/c-migrate-src.zova", .{tmp.sub_path[0..]}, 0);
        try copyFixture("tests/fixtures/format-9.zova", src);
        const before = try fileHash(src);
        var dst_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dst = try std.fmt.bufPrintSentinel(&dst_buf, ".zig-cache/tmp/{s}/c-migrate-dst.zova", .{tmp.sub_path[0..]}, 0);
        var msg = zova_message{ .data = null, .len = 0 };
        defer zova_message_free(&msg);
        try std.testing.expectEqual(zova_status.OK, zova_database_migrate(&.{ .source_path = src, .destination_path = dst, .flags = 0, .out_error_message = &msg }));
        const after = try fileHash(src);
        try std.testing.expectEqualSlices(u8, &before, &after);
        var out: zova_database_format_info = undefined;
        out = .{};
        var probe_msg = zova_message{ .data = null, .len = 0 };
        defer zova_message_free(&probe_msg);
        try std.testing.expectEqual(zova_status.OK, zova_database_probe_format(&.{ .path = dst, .out_info = &out, .out_error_message = &probe_msg }));
        try std.testing.expectEqual(@as(u32, 16), out.format_version);
        try std.testing.expectEqual(@backingInt(zova_format_compatibility.CURRENT), out.compatibility);
        // destination is openable and no private names leaked via C output (checked via probe/migrate out_info)
        var db = try zova.Database.open(dst);
        defer db.deinit();
        try std.testing.expectEqual(@as(u32, 16), try std.fmt.parseInt(u32, zova_version.format_version, 10));
    }
    // Destination exists
    {
        var src_buf: [std.fs.max_path_bytes]u8 = undefined;
        const src = try std.fmt.bufPrintSentinel(&src_buf, ".zig-cache/tmp/{s}/c-migrate-dest-exists-src.zova", .{tmp.sub_path[0..]}, 0);
        try copyFixture("tests/fixtures/format-9.zova", src);
        var dst_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dst = try std.fmt.bufPrintSentinel(&dst_buf, ".zig-cache/tmp/{s}/c-migrate-dest-exists-dst.zova", .{tmp.sub_path[0..]}, 0);
        {
            var db = try zova.Database.create(dst);
            defer db.deinit();
        }
        var msg = zova_message{ .data = null, .len = 0 };
        defer zova_message_free(&msg);
        try std.testing.expectEqual(zova_status.DESTINATION_EXISTS, zova_database_migrate(&.{ .source_path = src, .destination_path = dst, .flags = 0, .out_error_message = &msg }));
    }
    // Unsupported future/legacy via C
    for ([_]struct { ver: []const u8, expected: zova_status }{
        .{ .ver = "17", .expected = .UNSUPPORTED_FUTURE_FORMAT },
        .{ .ver = "8", .expected = .UNSUPPORTED_LEGACY_FORMAT },
    }) |case| {
        var src_buf: [std.fs.max_path_bytes]u8 = undefined;
        const src = try std.fmt.bufPrintSentinel(&src_buf, ".zig-cache/tmp/{s}/c-migrate-unsupported-{s}.zova", .{ tmp.sub_path[0..], case.ver }, 0);
        // Plain WAL: raw SQLite edits the file below.
        {
            var db = try zova.Database.createWithOptions(src, .{ .commit_protocol = .plain_wal });
            defer db.deinit();
        }
        {
            var raw = try sqlite.Database.open(src);
            defer raw.deinit();
            var stmt = try raw.prepare("update _zova_meta set value = ? where key = 'format_version'");
            defer stmt.deinit();
            try stmt.bindText(1, case.ver);
            _ = try stmt.step();
        }
        var dst_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dst = try std.fmt.bufPrintSentinel(&dst_buf, ".zig-cache/tmp/{s}/c-migrate-unsupported-{s}-dst.zova", .{ tmp.sub_path[0..], case.ver }, 0);
        var msg = zova_message{ .data = null, .len = 0 };
        defer zova_message_free(&msg);
        const status = zova_database_migrate(&.{ .source_path = src, .destination_path = dst, .flags = 0, .out_error_message = &msg });
        try std.testing.expectEqual(case.expected, status);
        // no destination published
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, dst, .{}));
    }
    // NoMigrationPath (migrate current)
    {
        var src_buf: [std.fs.max_path_bytes]u8 = undefined;
        const src = try std.fmt.bufPrintSentinel(&src_buf, ".zig-cache/tmp/{s}/c-migrate-current.zova", .{tmp.sub_path[0..]}, 0);
        {
            var db = try zova.Database.create(src);
            defer db.deinit();
        }
        var dst_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dst = try std.fmt.bufPrintSentinel(&dst_buf, ".zig-cache/tmp/{s}/c-migrate-current-dst.zova", .{tmp.sub_path[0..]}, 0);
        var msg = zova_message{ .data = null, .len = 0 };
        defer zova_message_free(&msg);
        try std.testing.expectEqual(zova_status.NO_MIGRATION_PATH, zova_database_migrate(&.{ .source_path = src, .destination_path = dst, .flags = 0, .out_error_message = &msg }));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, dst, .{}));
    }
    // Busy source
    {
        var src_buf: [std.fs.max_path_bytes]u8 = undefined;
        const src = try std.fmt.bufPrintSentinel(&src_buf, ".zig-cache/tmp/{s}/c-migrate-busy.zova", .{tmp.sub_path[0..]}, 0);
        try copyFixture("tests/fixtures/format-9.zova", src);
        var lock = try sqlite.Database.open(src);
        defer lock.deinit();
        try lock.exec("begin immediate");
        var dst_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dst = try std.fmt.bufPrintSentinel(&dst_buf, ".zig-cache/tmp/{s}/c-migrate-busy-dst.zova", .{tmp.sub_path[0..]}, 0);
        var msg = zova_message{ .data = null, .len = 0 };
        defer zova_message_free(&msg);
        const status = zova_database_migrate(&.{ .source_path = src, .destination_path = dst, .flags = 0, .out_error_message = &msg });
        try std.testing.expect(status == .BUSY or status == .LOCKED);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, dst, .{}));
    }
    // Verification failure (corrupt _zova_chunks)
    {
        var src_buf: [std.fs.max_path_bytes]u8 = undefined;
        const src = try std.fmt.bufPrintSentinel(&src_buf, ".zig-cache/tmp/{s}/c-migrate-verify-fail.zova", .{tmp.sub_path[0..]}, 0);
        try copyFixture("tests/fixtures/format-9.zova", src);
        {
            var raw = try sqlite.Database.open(src);
            defer raw.deinit();
            try raw.exec("update _zova_chunks set data = randomblob(size_bytes) where rowid = (select rowid from _zova_chunks limit 1)");
        }
        const before = try fileHash(src);
        var dst_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dst = try std.fmt.bufPrintSentinel(&dst_buf, ".zig-cache/tmp/{s}/c-migrate-verify-dst.zova", .{tmp.sub_path[0..]}, 0);
        var msg = zova_message{ .data = null, .len = 0 };
        defer zova_message_free(&msg);
        const status = zova_database_migrate(&.{ .source_path = src, .destination_path = dst, .flags = 0, .out_error_message = &msg });
        // verification failure maps to check_failed (CORRUPT etc) -> non-OK, not DEST exists
        try std.testing.expect(status != .OK);
        try std.testing.expect(status != .DESTINATION_EXISTS);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, dst, .{}));
        const after = try fileHash(src);
        try std.testing.expectEqualSlices(u8, &before, &after);
        // with NO_VERIFY it would succeed
        var dst2_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dst2 = try std.fmt.bufPrintSentinel(&dst2_buf, ".zig-cache/tmp/{s}/c-migrate-verify-dst2.zova", .{tmp.sub_path[0..]}, 0);
        var msg2 = zova_message{ .data = null, .len = 0 };
        defer zova_message_free(&msg2);
        try std.testing.expectEqual(zova_status.OK, zova_database_migrate(&.{ .source_path = src, .destination_path = dst2, .flags = ZOVA_MIGRATE_NO_VERIFY, .out_error_message = &msg2 }));
        _ = try std.Io.Dir.cwd().statFile(io, dst2, .{});
    }
    // Zero output before work: probe with invalid path must zero out_info
    {
        var out: zova_database_format_info = undefined;
        out = .{ .format_version = 0xdeadbeef, .compatibility = 0x7fffffff };
        var msg = zova_message{ .data = null, .len = 0 };
        defer zova_message_free(&msg);
        try std.testing.expectEqual(zova_status.NOT_ZOVA_PATH, zova_database_probe_format(&.{ .path = "bad.txt", .out_info = &out, .out_error_message = &msg }));
        try std.testing.expectEqual(@as(u32, 0), out.format_version);
        try std.testing.expectEqual(@as(c_int, 0), out.compatibility);
    }
}

const SqlFunctionTestState = struct {
    calls: usize = 0,
    destroyed: bool = false,
    saw_user_data: bool = false,
    saw_null: bool = false,
    saw_int: bool = false,
    saw_float: bool = false,
    saw_text: bool = false,
    saw_blob: bool = false,
};

fn sqlFunctionDestroy(user_data: ?*anyopaque) callconv(.c) void {
    const state: *SqlFunctionTestState = @ptrCast(@alignCast(user_data.?));
    state.destroyed = true;
}

fn sqlFunctionMixed(user_data: ?*anyopaque, call: ?*const zova_sql_function_call, out: ?*zova_sql_result) callconv(.c) void {
    const state: *SqlFunctionTestState = @ptrCast(@alignCast(user_data.?));
    const args = call.?.argv.?[0..call.?.argc];
    state.calls += 1;
    state.saw_user_data = call.?.user_data == user_data;
    state.saw_null = args[0].value_type == .NULL;
    state.saw_int = args[1].value_type == .INTEGER and args[1].int64_value == 7;
    state.saw_float = args[2].value_type == .FLOAT and args[2].double_value == 2.5;
    state.saw_text = args[3].value_type == .TEXT and args[3].data_len == 3 and std.mem.eql(u8, bytesFromAny(args[3].data, args[3].data_len), "abc");
    state.saw_blob = args[4].value_type == .BLOB and args[4].data_len == 3 and std.mem.eql(u8, bytesFromAny(args[4].data, args[4].data_len), &.{ 0x0a, 0x0b, 0x0c });
    out.?.* = .{ .result_type = @backingInt(zova_sql_result_type.INTEGER), .int64_value = 42 };
}

fn sqlFunctionText(_: ?*anyopaque, _: ?*const zova_sql_function_call, out: ?*zova_sql_result) callconv(.c) void {
    out.?.* = .{ .result_type = @backingInt(zova_sql_result_type.TEXT), .data = "hello".ptr, .data_len = 5 };
}

const sql_function_blob_bytes = [_]u8{ 1, 2, 3, 4 };

fn sqlFunctionBlob(_: ?*anyopaque, _: ?*const zova_sql_function_call, out: ?*zova_sql_result) callconv(.c) void {
    out.?.* = .{ .result_type = @backingInt(zova_sql_result_type.BLOB), .data = &sql_function_blob_bytes, .data_len = sql_function_blob_bytes.len };
}

fn sqlFunctionError(_: ?*anyopaque, _: ?*const zova_sql_function_call, out: ?*zova_sql_result) callconv(.c) void {
    out.?.* = .{ .result_type = @backingInt(zova_sql_result_type.ERROR), .error_message = "callback failed".ptr, .error_message_len = "callback failed".len };
}

fn sqlFunctionContains(_: ?*anyopaque, call: ?*const zova_sql_function_call, out: ?*zova_sql_result) callconv(.c) void {
    const args = call.?.argv.?[0..call.?.argc];
    if (args.len != 2 or args[0].value_type != .TEXT or args[1].value_type != .TEXT) {
        out.?.* = .{ .result_type = @backingInt(zova_sql_result_type.ERROR), .error_message = "regexp expects two text args".ptr, .error_message_len = "regexp expects two text args".len };
        return;
    }
    const needle = bytesFromAny(args[0].data, args[0].data_len);
    const haystack = bytesFromAny(args[1].data, args[1].data_len);
    const matched = std.mem.indexOf(u8, haystack, needle) != null;
    out.?.* = .{ .result_type = @backingInt(zova_sql_result_type.INTEGER), .int64_value = @intFromBool(matched) };
}

fn sqlFunctionContainsIgnoreCase(_: ?*anyopaque, call: ?*const zova_sql_function_call, out: ?*zova_sql_result) callconv(.c) void {
    const args = call.?.argv.?[0..call.?.argc];
    if (args.len != 2 or args[0].value_type != .TEXT or args[1].value_type != .TEXT) {
        out.?.* = .{ .result_type = @backingInt(zova_sql_result_type.ERROR), .error_message = "iregexp expects two text args".ptr, .error_message_len = "iregexp expects two text args".len };
        return;
    }
    const needle = bytesFromAny(args[0].data, args[0].data_len);
    const haystack = bytesFromAny(args[1].data, args[1].data_len);
    const matched = asciiContainsIgnoreCase(haystack, needle);
    out.?.* = .{ .result_type = @backingInt(zova_sql_result_type.INTEGER), .int64_value = @intFromBool(matched) };
}

fn asciiContainsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |start| {
        var matched = true;
        for (needle, 0..) |needle_byte, offset| {
            if (std.ascii.toLower(haystack[start + offset]) != std.ascii.toLower(needle_byte)) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

fn bytesFromAny(ptr: ?*const anyopaque, len: usize) []const u8 {
    const many: [*]const u8 = @ptrCast(ptr.?);
    return many[0..len];
}

test "c abi validates scalar sql function registration requests" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/c-api-sql-function-validation.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&.{
        .path = db_path,
        .out_db = &db,
        .out_error_message = null,
    }));
    defer _ = zova_database_close(db);

    var state = SqlFunctionTestState{};
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_register_function(&.{
        .db = null,
        .name = "app_fn",
        .arity = 0,
        .flags = 0,
        .user_data = &state,
        .callback = sqlFunctionMixed,
        .destroy = null,
    }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_register_function(&.{
        .db = db,
        .name = null,
        .arity = 0,
        .flags = 0,
        .user_data = &state,
        .callback = sqlFunctionMixed,
        .destroy = null,
    }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_register_function(&.{
        .db = db,
        .name = "1bad",
        .arity = 0,
        .flags = 0,
        .user_data = &state,
        .callback = sqlFunctionMixed,
        .destroy = null,
    }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_register_function(&.{
        .db = db,
        .name = "zova_private",
        .arity = 0,
        .flags = 0,
        .user_data = &state,
        .callback = sqlFunctionMixed,
        .destroy = null,
    }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_register_function(&.{
        .db = db,
        .name = "app_fn",
        .arity = -2,
        .flags = 0,
        .user_data = &state,
        .callback = sqlFunctionMixed,
        .destroy = null,
    }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_register_function(&.{
        .db = db,
        .name = "app_fn",
        .arity = 128,
        .flags = 0,
        .user_data = &state,
        .callback = sqlFunctionMixed,
        .destroy = null,
    }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_register_function(&.{
        .db = db,
        .name = "app_fn",
        .arity = 0,
        .flags = 0xffff_ffff,
        .user_data = &state,
        .callback = sqlFunctionMixed,
        .destroy = null,
    }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_register_function(&.{
        .db = db,
        .name = "app_fn",
        .arity = 0,
        .flags = 0,
        .user_data = &state,
        .callback = null,
        .destroy = null,
    }));

    try std.testing.expectEqual(zova_status.OK, zova_database_register_function(&.{
        .db = db,
        .name = "app_fn",
        .arity = 0,
        .flags = ZOVA_SQL_FUNCTION_DETERMINISTIC,
        .user_data = &state,
        .callback = sqlFunctionText,
        .destroy = null,
    }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_register_function(&.{
        .db = db,
        .name = "app_fn",
        .arity = 0,
        .flags = 0,
        .user_data = &state,
        .callback = sqlFunctionText,
        .destroy = null,
    }));
}

test "c abi registers scalar sql functions on zova owned connections" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/c-api-sql-functions.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&.{
        .path = db_path,
        .out_db = &db,
        .out_error_message = null,
    }));

    var state = SqlFunctionTestState{};
    try std.testing.expectEqual(zova_status.OK, zova_database_register_function(&.{
        .db = db,
        .name = "app_mix",
        .arity = 5,
        .flags = ZOVA_SQL_FUNCTION_DETERMINISTIC | ZOVA_SQL_FUNCTION_INNOCUOUS,
        .user_data = &state,
        .callback = sqlFunctionMixed,
        .destroy = sqlFunctionDestroy,
    }));
    try std.testing.expectEqual(zova_status.OK, zova_database_register_function(&.{
        .db = db,
        .name = "app_text",
        .arity = 0,
        .flags = ZOVA_SQL_FUNCTION_DIRECT_ONLY,
        .user_data = null,
        .callback = sqlFunctionText,
        .destroy = null,
    }));
    try std.testing.expectEqual(zova_status.OK, zova_database_register_function(&.{
        .db = db,
        .name = "app_blob",
        .arity = -1,
        .flags = 0,
        .user_data = null,
        .callback = sqlFunctionBlob,
        .destroy = null,
    }));
    try std.testing.expectEqual(zova_status.OK, zova_database_register_function(&.{
        .db = db,
        .name = "app_fail",
        .arity = 0,
        .flags = 0,
        .user_data = null,
        .callback = sqlFunctionError,
        .destroy = null,
    }));

    var stmt: ?*zova_statement = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_prepare(&.{
        .db = db,
        .sql = "select app_mix(null, 7, 2.5, 'abc', x'0a0b0c'), app_text(), app_blob(1, 2)",
        .out_statement = &stmt,
    }));
    var step_result: zova_step_result = undefined;
    try std.testing.expectEqual(zova_status.OK, zova_statement_step(&.{ .statement = stmt, .out_result = &step_result }));
    try std.testing.expectEqual(zova_step_result.ROW, step_result);

    var int_value: i64 = 0;
    try std.testing.expectEqual(zova_status.OK, zova_statement_column_int64(&.{ .statement = stmt, .index = 0, .out_value = &int_value }));
    try std.testing.expectEqual(@as(i64, 42), int_value);

    var text = zova_text{ .data = null, .len = 0 };
    defer zova_text_free(&text);
    try std.testing.expectEqual(zova_status.OK, zova_statement_column_text(&.{ .statement = stmt, .index = 1, .out_text = &text }));
    try std.testing.expectEqualStrings("hello", text.data.?[0..text.len]);

    var blob = zova_buffer{ .data = null, .len = 0 };
    defer zova_buffer_free(&blob);
    try std.testing.expectEqual(zova_status.OK, zova_statement_column_blob(&.{ .statement = stmt, .index = 2, .out_buffer = &blob }));
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, blob.data.?[0..blob.len]);
    try std.testing.expectEqual(zova_status.OK, zova_statement_finalize(stmt));

    try std.testing.expectEqual(@as(usize, 1), state.calls);
    try std.testing.expect(state.saw_user_data);
    try std.testing.expect(state.saw_null);
    try std.testing.expect(state.saw_int);
    try std.testing.expect(state.saw_float);
    try std.testing.expect(state.saw_text);
    try std.testing.expect(state.saw_blob);

    try std.testing.expectEqual(zova_status.SQLITE_ERROR, zova_database_exec(&.{ .db = db, .sql = "select app_fail()" }));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(zova_database_last_error_message(db)), "callback failed") != null);

    try std.testing.expect(!state.destroyed);
    try std.testing.expectEqual(zova_status.OK, zova_database_close(db));
    try std.testing.expect(state.destroyed);
}

test "c abi app regexp callbacks coexist with fts5 on zova owned connection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/c-api-fts-regexp.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&.{
        .path = db_path,
        .out_db = &db,
        .out_error_message = null,
    }));
    defer _ = zova_database_close(db);

    try std.testing.expectEqual(zova_status.OK, zova_database_register_function(&.{
        .db = db,
        .name = "regexp",
        .arity = 2,
        .flags = ZOVA_SQL_FUNCTION_DETERMINISTIC | ZOVA_SQL_FUNCTION_INNOCUOUS,
        .user_data = null,
        .callback = sqlFunctionContains,
        .destroy = null,
    }));
    try std.testing.expectEqual(zova_status.OK, zova_database_register_function(&.{
        .db = db,
        .name = "iregexp",
        .arity = 2,
        .flags = ZOVA_SQL_FUNCTION_DETERMINISTIC | ZOVA_SQL_FUNCTION_INNOCUOUS,
        .user_data = null,
        .callback = sqlFunctionContainsIgnoreCase,
        .destroy = null,
    }));

    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql =
        \\create virtual table docs using fts5(body);
        \\insert into docs (body) values ('zova wraps sqlite');
        \\insert into docs (body) values ('plain unrelated row');
    }));

    var stmt: ?*zova_statement = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_prepare(&.{
        .db = db,
        .sql = "select body from docs where docs match 'sqlite' and regexp('zova', body) and iregexp('SQLITE', body)",
        .out_statement = &stmt,
    }));
    defer _ = zova_statement_finalize(stmt);

    var step_result: zova_step_result = undefined;
    try std.testing.expectEqual(zova_status.OK, zova_statement_step(&.{ .statement = stmt, .out_result = &step_result }));
    try std.testing.expectEqual(zova_step_result.ROW, step_result);

    var text = zova_text{ .data = null, .len = 0 };
    defer zova_text_free(&text);
    try std.testing.expectEqual(zova_status.OK, zova_statement_column_text(&.{ .statement = stmt, .index = 0, .out_text = &text }));
    try std.testing.expectEqualStrings("zova wraps sqlite", text.data.?[0..text.len]);

    try std.testing.expectEqual(zova_status.OK, zova_statement_step(&.{ .statement = stmt, .out_result = &step_result }));
    try std.testing.expectEqual(zova_step_result.DONE, step_result);
}

test "c abi app callbacks coexist with bundled extension vector graph and notification sql" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/c-api-coexistence.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&.{
        .path = db_path,
        .out_db = &db,
        .out_error_message = null,
    }));
    defer _ = zova_database_close(db);

    try std.testing.expectEqual(zova_status.OK, zova_database_register_function(&.{
        .db = db,
        .name = "regexp",
        .arity = 2,
        .flags = ZOVA_SQL_FUNCTION_DETERMINISTIC | ZOVA_SQL_FUNCTION_INNOCUOUS,
        .user_data = null,
        .callback = sqlFunctionContains,
        .destroy = null,
    }));

    try std.testing.expectEqual(zova_status.OK, zova_database_extension_install(&.{
        .db = db,
        .name = "trgm",
    }));
    try std.testing.expectEqual(zova_status.OK, zova_database_extension_check(&.{
        .db = db,
        .name = "trgm",
    }));

    try std.testing.expectEqual(zova_status.OK, zova_vector_collection_create(&.{
        .db = db,
        .name = "co_vectors",
        .options = .{ .dimensions = 2, .metric = @backingInt(zova_vector_metric.L2), .element_type = @backingInt(zova_vector_element_type.I8) },
    }));
    const near = [_]i8{ 1, 0 };
    const far = [_]i8{ 5, 0 };
    try std.testing.expectEqual(zova_status.OK, zova_vector_put(&.{
        .db = db,
        .collection_name = "co_vectors",
        .vector_id = "near",
        .values = i8AbiValues(&near),
    }));
    try std.testing.expectEqual(zova_status.OK, zova_vector_put(&.{
        .db = db,
        .collection_name = "co_vectors",
        .vector_id = "far",
        .values = i8AbiValues(&far),
    }));

    try std.testing.expectEqual(zova_status.OK, zova_graph_create(&.{ .db = db, .name = "co_graph" }));
    try std.testing.expectEqual(zova_status.OK, zova_graph_node_put(&.{
        .db = db,
        .graph_name = "co_graph",
        .node_id = "near",
        .kind = "vector",
        .target_type = @backingInt(zova_graph_target_type.VECTOR),
        .target_namespace = "co_vectors",
        .target_ref = "near",
    }));
    try std.testing.expectEqual(zova_status.OK, zova_graph_node_put(&.{
        .db = db,
        .graph_name = "co_graph",
        .node_id = "far",
        .kind = "vector",
        .target_type = @backingInt(zova_graph_target_type.VECTOR),
        .target_namespace = "co_vectors",
        .target_ref = "far",
    }));
    try std.testing.expectEqual(zova_status.OK, zova_graph_edge_put(&.{
        .db = db,
        .graph_name = "co_graph",
        .from_node_id = "near",
        .edge_type = "compares_to",
        .to_node_id = "far",
    }));

    {
        var statement: ?*zova_statement = null;
        try std.testing.expectEqual(zova_status.OK, zova_database_prepare(&.{
            .db = db,
            .sql = "select regexp('zova', 'zova callbacks')",
            .out_statement = &statement,
        }));
        defer _ = zova_statement_finalize(statement);

        var step_result: zova_step_result = undefined;
        try std.testing.expectEqual(zova_status.OK, zova_statement_step(&.{ .statement = statement, .out_result = &step_result }));
        try std.testing.expectEqual(zova_step_result.ROW, step_result);
        var matched: i64 = 0;
        try std.testing.expectEqual(zova_status.OK, zova_statement_column_int64(&.{ .statement = statement, .index = 0, .out_value = &matched }));
        try std.testing.expectEqual(@as(i64, 1), matched);
    }

    {
        var statement: ?*zova_statement = null;
        try std.testing.expectEqual(zova_status.OK, zova_database_prepare(&.{
            .db = db,
            .sql = "select zova_notify('coexistence', 'ok')",
            .out_statement = &statement,
        }));
        defer _ = zova_statement_finalize(statement);

        var step_result: zova_step_result = undefined;
        try std.testing.expectEqual(zova_status.OK, zova_statement_step(&.{ .statement = statement, .out_result = &step_result }));
        try std.testing.expectEqual(zova_step_result.ROW, step_result);
    }

    {
        const query = [_]u8{ 1, 0 };
        var statement: ?*zova_statement = null;
        try std.testing.expectEqual(zova_status.OK, zova_database_prepare(&.{
            .db = db,
            .sql = "select vector_id from zova_vector_search where collection = 'co_vectors' and query_vector = zova_vector_encode_i8(?) and top_k = 1 order by rank",
            .out_statement = &statement,
        }));
        defer _ = zova_statement_finalize(statement);
        try std.testing.expectEqual(zova_status.OK, zova_statement_bind_blob(&.{ .statement = statement, .index = 1, .data = &query, .len = query.len }));

        var step_result: zova_step_result = undefined;
        try std.testing.expectEqual(zova_status.OK, zova_statement_step(&.{ .statement = statement, .out_result = &step_result }));
        try std.testing.expectEqual(zova_step_result.ROW, step_result);

        var text = zova_text{ .data = null, .len = 0 };
        defer zova_text_free(&text);
        try std.testing.expectEqual(zova_status.OK, zova_statement_column_text(&.{ .statement = statement, .index = 0, .out_text = &text }));
        try std.testing.expectEqualStrings("near", text.data.?[0..text.len]);
    }

    {
        var statement: ?*zova_statement = null;
        try std.testing.expectEqual(zova_status.OK, zova_database_prepare(&.{
            .db = db,
            .sql =
            \\select node_id
            \\from zova_graph_neighbors
            \\where graph_name = 'co_graph'
            \\  and source_node_id = 'near'
            \\  and direction = 'outgoing'
            \\  and "limit" = 1
            ,
            .out_statement = &statement,
        }));
        defer _ = zova_statement_finalize(statement);

        var step_result: zova_step_result = undefined;
        try std.testing.expectEqual(zova_status.OK, zova_statement_step(&.{ .statement = statement, .out_result = &step_result }));
        try std.testing.expectEqual(zova_step_result.ROW, step_result);

        var text = zova_text{ .data = null, .len = 0 };
        defer zova_text_free(&text);
        try std.testing.expectEqual(zova_status.OK, zova_statement_column_text(&.{ .statement = statement, .index = 0, .out_text = &text }));
        try std.testing.expectEqualStrings("far", text.data.?[0..text.len]);
    }
}

test "c abi maps incompatible storage formats to unsupported zova version" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cases = [_]struct { file_name: []const u8, version_value: []const u8, expected: zova_status }{
        .{ .file_name = "c-abi-format-9.zova", .version_value = "9", .expected = .MIGRATION_REQUIRED },
        .{ .file_name = "c-abi-format-8.zova", .version_value = "8", .expected = .UNSUPPORTED_LEGACY_FORMAT },
        .{ .file_name = "c-abi-format-17.zova", .version_value = "17", .expected = .UNSUPPORTED_FUTURE_FORMAT },
    };

    for (cases) |case| {
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path[0..], case.file_name }, 0);

        {
            var raw = try sqlite.Database.open(db_path);
            defer raw.deinit();
            try raw.exec("create table _zova_meta (key text primary key, value text not null)");
            try raw.exec("insert into _zova_meta (key, value) values ('magic', 'zova')");
            var insert = try raw.prepare("insert into _zova_meta (key, value) values ('format_version', ?)");
            defer insert.deinit();
            try insert.bindText(1, case.version_value);
            _ = try insert.step();
        }

        var db: ?*zova_database = null;
        const status = zova_database_open(&.{
            .path = db_path,
            .out_db = &db,
            .out_error_message = null,
        });
        try std.testing.expectEqual(case.expected, status);
        try std.testing.expect(db == null);
    }

    // The genuine released format-9 fixture through the public ABI.
    var fixture_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const fixture_path = try std.fmt.bufPrintSentinel(&fixture_buffer, "tests/fixtures/format-9.zova", .{}, 0);
    var fixture_db: ?*zova_database = null;
    const fixture_status = zova_database_open(&.{
        .path = fixture_path,
        .out_db = &fixture_db,
        .out_error_message = null,
    });
    try std.testing.expectEqual(zova_status.MIGRATION_REQUIRED, fixture_status);
    try std.testing.expect(fixture_db == null);
}

test "c abi open names a bound store whose file is missing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try std.fmt.bufPrintSentinel(&main_buffer, ".zig-cache/tmp/{s}/main.zova", .{tmp.sub_path[0..]}, 0);
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try std.fmt.bufPrintSentinel(&store_buffer, ".zig-cache/tmp/{s}/vectors.zova", .{tmp.sub_path[0..]}, 0);
    {
        try zova.createVectorStore(store_path);
        var db = try zova.Database.create(main_path);
        defer db.deinit();
        try db.bindVectorStore(store_path);
    }
    try tmp.dir.rename("vectors.zova", tmp.dir, "moved.zova", std.testing.io);

    var db: ?*zova_database = null;
    var message: zova_message = .{ .data = null, .len = 0 };
    defer zova_message_free(&message);
    try std.testing.expectEqual(zova_status.NOT_ZOVA_DATABASE, zova_database_open(&.{ .path = main_path, .out_db = &db, .out_error_message = &message }));
    const text = message.data.?[0..message.len];
    try std.testing.expect(std.mem.indexOf(u8, text, "vector_store \"default\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, store_path) != null);
}

test "c abi open options validate flags and support read-only handles" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/c-api-readonly.zova", .{tmp.sub_path[0..]}, 0);

    var writable: ?*zova_database = null;
    var create_request = zova_database_open_request{
        .path = db_path,
        .out_db = &writable,
        .out_error_message = null,
    };
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&create_request));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = writable, .sql = "create table notes (body text not null)" }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = writable, .sql = "insert into notes (body) values ('kept')" }));
    var object_id = zova_object_id{ .bytes = @as([32]u8, @splat(0)) };
    try std.testing.expectEqual(zova_status.OK, zova_object_put(&.{
        .db = writable,
        .data = "readonly object",
        .len = "readonly object".len,
        .out_id = &object_id,
    }));
    try std.testing.expectEqual(zova_status.OK, zova_vector_collection_create(&.{
        .db = writable,
        .name = "chunks",
        .options = .{ .dimensions = 2, .metric = @backingInt(zova_vector_metric.L2), .element_type = @backingInt(zova_vector_element_type.F32) },
    }));
    const values = [_]f32{ 1.0, 2.0 };
    try std.testing.expectEqual(zova_status.OK, zova_vector_put(&.{
        .db = writable,
        .collection_name = "chunks",
        .vector_id = "v1",
        .values = f32AbiValues(&values),
    }));
    try std.testing.expectEqual(zova_status.OK, zova_database_close(writable));

    var invalid_message = zova_message{ .data = null, .len = 0 };
    var invalid_db: ?*zova_database = null;
    const invalid_request = zova_database_open_options_request{
        .path = db_path,
        .flags = 0xffff_ffff,
        .busy_timeout_ms = 0,
        .out_db = &invalid_db,
        .out_error_message = &invalid_message,
    };
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_open_with_options(&invalid_request));
    try std.testing.expect(invalid_db == null);
    zova_message_free(&invalid_message);

    var readonly: ?*zova_database = null;
    const readonly_request = zova_database_open_options_request{
        .path = db_path,
        .flags = ZOVA_OPEN_READ_ONLY,
        .busy_timeout_ms = 1,
        .out_db = &readonly,
        .out_error_message = null,
    };
    try std.testing.expectEqual(zova_status.OK, zova_database_open_with_options(&readonly_request));
    defer _ = zova_database_close(readonly);

    var stmt: ?*zova_statement = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_prepare(&.{
        .db = readonly,
        .sql = "select body from notes",
        .out_statement = &stmt,
    }));
    var step_result: zova_step_result = undefined;
    try std.testing.expectEqual(zova_status.OK, zova_statement_step(&.{ .statement = stmt, .out_result = &step_result }));
    try std.testing.expectEqual(zova_step_result.ROW, step_result);
    try std.testing.expectEqual(zova_status.OK, zova_statement_finalize(stmt));

    var object_exists: u8 = 0;
    try std.testing.expectEqual(zova_status.OK, zova_object_exists(&.{
        .db = readonly,
        .id = object_id,
        .out_exists = &object_exists,
    }));
    try std.testing.expectEqual(@as(u8, 1), object_exists);

    var exists: u8 = 0;
    try std.testing.expectEqual(zova_status.OK, zova_vector_exists(&.{
        .db = readonly,
        .collection_name = "chunks",
        .vector_id = "v1",
        .out_exists = &exists,
    }));
    try std.testing.expectEqual(@as(u8, 1), exists);

    var distance_stmt: ?*zova_statement = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_prepare(&.{
        .db = readonly,
        .sql = "select zova_vector_distance('chunks', 'v1', ?1)",
        .out_statement = &distance_stmt,
    }));
    const query_bytes = std.mem.asBytes(&values);
    try std.testing.expectEqual(zova_status.OK, zova_statement_bind_blob(&.{
        .statement = distance_stmt,
        .index = 1,
        .data = query_bytes.ptr,
        .len = query_bytes.len,
    }));
    try std.testing.expectEqual(zova_status.OK, zova_statement_step(&.{ .statement = distance_stmt, .out_result = &step_result }));
    try std.testing.expectEqual(zova_step_result.ROW, step_result);
    try std.testing.expectEqual(zova_status.OK, zova_statement_finalize(distance_stmt));

    try std.testing.expectEqual(zova_status.READ_ONLY, zova_database_exec(&.{ .db = readonly, .sql = "insert into notes (body) values ('blocked')" }));
    var blocked_object_id = zova_object_id{ .bytes = @as([32]u8, @splat(0)) };
    const blocked_object_status = zova_object_put(&.{
        .db = readonly,
        .data = "blocked object",
        .len = "blocked object".len,
        .out_id = &blocked_object_id,
    });
    try std.testing.expect(blocked_object_status != .OK);
    try std.testing.expectEqual(zova_status.READ_ONLY, zova_vector_put(&.{
        .db = readonly,
        .collection_name = "chunks",
        .vector_id = "v2",
        .values = f32AbiValues(&values),
    }));
    const vacuum_status = zova_database_vacuum(&.{ .db = readonly });
    try std.testing.expect(vacuum_status == .READ_ONLY or vacuum_status == .SQLITE_ERROR);
    try std.testing.expectEqual(zova_status.OK, zova_database_set_busy_timeout(&.{ .db = readonly, .milliseconds = 0 }));
    try std.testing.expectEqual(zova_status.OK, zova_database_set_busy_timeout(&.{ .db = readonly, .milliseconds = 2 }));
}

test "c abi exposes graph lifecycle nodes edges and traversal" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/c-api-graph.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&.{
        .path = db_path,
        .out_db = &db,
        .out_error_message = null,
    }));
    defer _ = zova_database_close(db);

    try std.testing.expectEqualStrings("ZOVA_GRAPH_NOT_FOUND", std.mem.span(zova_status_name(@backingInt(zova_status.GRAPH_NOT_FOUND))));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_create(&.{ .db = db, .name = null }));
    try std.testing.expectEqual(zova_status.GRAPH_INVALID, zova_graph_create(&.{ .db = db, .name = "_zova_private" }));

    try std.testing.expectEqual(zova_status.OK, zova_graph_create(&.{ .db = db, .name = "app" }));
    try std.testing.expectEqual(zova_status.GRAPH_EXISTS, zova_graph_create(&.{ .db = db, .name = "app" }));

    var exists: u8 = 0;
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_exists(&.{ .db = db, .name = "app", .out_exists = null }));
    try std.testing.expectEqual(zova_status.OK, zova_graph_exists(&.{ .db = db, .name = "app", .out_exists = &exists }));
    try std.testing.expectEqual(@as(u8, 1), exists);

    try std.testing.expectEqual(zova_status.OK, zova_graph_node_put(&.{
        .db = db,
        .graph_name = "app",
        .node_id = "message:1",
        .kind = "message",
        .target_type = @backingInt(zova_graph_target_type.RECORD),
        .target_namespace = null,
        .target_ref = "messages:1",
    }));
    try std.testing.expectEqual(zova_status.OK, zova_graph_node_put(&.{
        .db = db,
        .graph_name = "app",
        .node_id = "message:2",
        .kind = "message",
        .target_type = @backingInt(zova_graph_target_type.RECORD),
        .target_namespace = null,
        .target_ref = "messages:2",
    }));
    try std.testing.expectEqual(zova_status.OK, zova_graph_node_put(&.{
        .db = db,
        .graph_name = "app",
        .node_id = "attachment:1",
        .kind = "attachment",
        .target_type = @backingInt(zova_graph_target_type.EXTERNAL),
        .target_namespace = "attachments",
        .target_ref = "",
    }));
    try std.testing.expectEqual(zova_status.GRAPH_INVALID, zova_graph_node_put(&.{
        .db = db,
        .graph_name = "app",
        .node_id = "_zova_bad",
        .kind = "message",
        .target_type = @backingInt(zova_graph_target_type.NONE),
        .target_namespace = null,
        .target_ref = null,
    }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_node_put(&.{
        .db = db,
        .graph_name = "app",
        .node_id = "bad-target",
        .kind = "message",
        .target_type = 99,
        .target_namespace = null,
        .target_ref = null,
    }));

    var info = zova_graph_info{ .name = null, .name_len = 0, .node_count = 0, .edge_count = 0 };
    defer zova_graph_info_free(&info);
    try std.testing.expectEqual(zova_status.OK, zova_graph_info_get(&.{ .db = db, .name = "app", .out_info = &info }));
    try std.testing.expectEqualStrings("app", info.name.?[0..info.name_len]);
    try std.testing.expectEqual(@as(u64, 3), info.node_count);
    zova_graph_info_free(&info);

    var graphs = zova_graph_list{ .items = null, .len = 0 };
    defer zova_graph_list_free(&graphs);
    try std.testing.expectEqual(zova_status.OK, zova_graphs_list(&.{ .db = db, .out_list = &graphs }));
    try std.testing.expectEqual(@as(usize, 1), graphs.len);

    var node = zova_graph_node{
        .graph_name = null,
        .graph_name_len = 0,
        .node_id = null,
        .node_id_len = 0,
        .kind = null,
        .kind_len = 0,
        .target_type = @backingInt(zova_graph_target_type.NONE),
        .target_namespace = null,
        .target_namespace_len = 0,
        .target_ref = null,
        .target_ref_len = 0,
        .has_target_namespace = 0,
        .has_target_ref = 0,
    };
    defer zova_graph_node_free(&node);
    try std.testing.expectEqual(zova_status.OK, zova_graph_node_get(&.{ .db = db, .graph_name = "app", .node_id = "attachment:1", .out_node = &node }));
    try std.testing.expectEqualStrings("attachment:1", node.node_id.?[0..node.node_id_len]);
    try std.testing.expectEqual(@as(u8, 1), node.has_target_namespace);
    try std.testing.expectEqualStrings("attachments", node.target_namespace.?[0..node.target_namespace_len]);
    try std.testing.expectEqual(@as(u8, 1), node.has_target_ref);
    try std.testing.expectEqual(@as(usize, 0), node.target_ref_len);

    try std.testing.expectEqual(zova_status.GRAPH_NODE_NOT_FOUND, zova_graph_edge_put(&.{
        .db = db,
        .graph_name = "app",
        .from_node_id = "message:1",
        .edge_type = "missing",
        .to_node_id = "missing",
    }));
    try std.testing.expectEqual(zova_status.OK, zova_graph_edge_put(&.{ .db = db, .graph_name = "app", .from_node_id = "message:1", .edge_type = "replies_to", .to_node_id = "message:2" }));
    try std.testing.expectEqual(zova_status.OK, zova_graph_edge_put(&.{ .db = db, .graph_name = "app", .from_node_id = "message:1", .edge_type = "has_attachment", .to_node_id = "attachment:1" }));

    var edge = zova_graph_edge{ .graph_name = null, .graph_name_len = 0, .from_node_id = null, .from_node_id_len = 0, .edge_type = null, .edge_type_len = 0, .to_node_id = null, .to_node_id_len = 0 };
    defer zova_graph_edge_free(&edge);
    try std.testing.expectEqual(zova_status.OK, zova_graph_edge_get(&.{ .db = db, .graph_name = "app", .from_node_id = "message:1", .edge_type = "has_attachment", .to_node_id = "attachment:1", .out_edge = &edge }));
    try std.testing.expectEqualStrings("has_attachment", edge.edge_type.?[0..edge.edge_type_len]);

    var edge_exists: u8 = 0;
    try std.testing.expectEqual(zova_status.OK, zova_graph_edge_exists(&.{ .db = db, .graph_name = "app", .from_node_id = "message:1", .edge_type = "has_attachment", .to_node_id = "attachment:1", .out_exists = &edge_exists }));
    try std.testing.expectEqual(@as(u8, 1), edge_exists);

    var neighbors = zova_graph_neighbor_results{ .items = null, .len = 0 };
    defer zova_graph_neighbor_results_free(&neighbors);
    try std.testing.expectEqual(zova_status.OK, zova_graph_neighbors(&.{
        .db = db,
        .graph_name = "app",
        .node_id = "message:1",
        .direction = @backingInt(zova_graph_neighbor_direction.OUTGOING),
        .edge_type = null,
        .limit = 10,
        .out_results = &neighbors,
    }));
    try std.testing.expectEqual(@as(usize, 2), neighbors.len);
    zova_graph_neighbor_results_free(&neighbors);
    try std.testing.expectEqual(zova_status.OK, zova_graph_neighbors(&.{
        .db = db,
        .graph_name = "app",
        .node_id = "message:2",
        .direction = @backingInt(zova_graph_neighbor_direction.INCOMING),
        .edge_type = "replies_to",
        .limit = 0,
        .out_results = &neighbors,
    }));
    try std.testing.expectEqual(@as(usize, 0), neighbors.len);

    const too_large_limit: usize = @as(usize, @intCast(std.math.maxInt(i64))) + 1;
    try std.testing.expectEqual(zova_status.GRAPH_INVALID, zova_graph_neighbors(&.{
        .db = db,
        .graph_name = "app",
        .node_id = "message:1",
        .direction = @backingInt(zova_graph_neighbor_direction.OUTGOING),
        .edge_type = null,
        .limit = too_large_limit,
        .out_results = &neighbors,
    }));

    var walk = zova_graph_walk_results{ .items = null, .len = 0 };
    defer zova_graph_walk_results_free(&walk);
    try std.testing.expectEqual(zova_status.OK, zova_graph_walk(&.{
        .db = db,
        .graph_name = "app",
        .start_node_id = "message:1",
        .edge_type = null,
        .max_depth = 1,
        .limit = 10,
        .out_results = &walk,
    }));
    try std.testing.expectEqual(@as(usize, 3), walk.len);
    try std.testing.expectEqual(@as(u32, 0), walk.items.?[0].depth);
    try std.testing.expectEqual(@as(u32, 1), walk.items.?[1].depth);
    try std.testing.expectEqual(@as(u8, 1), walk.items.?[1].has_predecessor_node_id);
    zova_graph_walk_results_free(&walk);
    try std.testing.expectEqual(zova_status.OK, zova_graph_walk_direction(&.{
        .db = db,
        .graph_name = "app",
        .start_node_id = "message:1",
        .direction = @backingInt(zova_graph_neighbor_direction.OUTGOING),
        .edge_type = "replies_to",
        .max_depth = 1,
        .limit = 10,
        .out_results = &walk,
    }));
    try std.testing.expectEqual(@as(usize, 2), walk.len);
    try std.testing.expectEqualStrings("message:1", walk.items.?[0].node_id.?[0..walk.items.?[0].node_id_len]);
    try std.testing.expectEqualStrings("message:2", walk.items.?[1].node_id.?[0..walk.items.?[1].node_id_len]);
    zova_graph_walk_results_free(&walk);
    try std.testing.expectEqual(zova_status.OK, zova_graph_walk_direction(&.{
        .db = db,
        .graph_name = "app",
        .start_node_id = "message:2",
        .direction = @backingInt(zova_graph_neighbor_direction.INCOMING),
        .edge_type = "replies_to",
        .max_depth = 1,
        .limit = 10,
        .out_results = &walk,
    }));
    try std.testing.expectEqual(@as(usize, 2), walk.len);
    try std.testing.expectEqualStrings("message:2", walk.items.?[0].node_id.?[0..walk.items.?[0].node_id_len]);
    try std.testing.expectEqualStrings("message:1", walk.items.?[1].node_id.?[0..walk.items.?[1].node_id_len]);
    zova_graph_walk_results_free(&walk);

    var walk_profile: zova_graph_walk_profile = .{};
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_walk_direction_profiled(&.{
        .db = db,
        .graph_name = "app",
        .start_node_id = "message:1",
        .direction = @backingInt(zova_graph_neighbor_direction.OUTGOING),
        .edge_type = "replies_to",
        .max_depth = 1,
        .limit = 10,
        .out_results = &walk,
        .out_profile = null,
    }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_walk_direction_profiled(&.{
        .db = db,
        .graph_name = "app",
        .start_node_id = "message:1",
        .direction = @backingInt(zova_graph_neighbor_direction.OUTGOING),
        .edge_type = "replies_to",
        .max_depth = 1,
        .limit = 10,
        .out_results = null,
        .out_profile = &walk_profile,
    }));
    try std.testing.expectEqual(zova_status.OK, zova_graph_walk_direction_profiled(&.{
        .db = db,
        .graph_name = "app",
        .start_node_id = "message:1",
        .direction = @backingInt(zova_graph_neighbor_direction.OUTGOING),
        .edge_type = "replies_to",
        .max_depth = 1,
        .limit = 10,
        .out_results = &walk,
        .out_profile = &walk_profile,
    }));
    try std.testing.expectEqual(@as(usize, 2), walk.len);
    try std.testing.expectEqualStrings("message:1", walk.items.?[0].node_id.?[0..walk.items.?[0].node_id_len]);
    try std.testing.expectEqualStrings("message:2", walk.items.?[1].node_id.?[0..walk.items.?[1].node_id_len]);
    try std.testing.expectEqual(@as(u64, 1), walk_profile.frontier_expansions);
    try std.testing.expectEqual(@as(u64, 1), walk_profile.adjacency_query_binds);
    try std.testing.expectEqual(@as(u64, 1), walk_profile.adjacency_rows_stepped);
    try std.testing.expectEqual(@as(u64, 2), walk_profile.result_count);
    try std.testing.expect(walk_profile.mutex_wait_ms >= 0);
    try std.testing.expect(walk_profile.root_lookup_ms >= 0);
    try std.testing.expect(walk_profile.adjacency_prepare_ms >= 0);
    try std.testing.expect(walk_profile.adjacency_execute_ms >= 0);
    try std.testing.expect(walk_profile.bfs_bookkeeping_allocation_ms >= 0);
    try std.testing.expect(walk_profile.c_abi_result_export_ms >= 0);
    try std.testing.expect(walk_profile.total_profiled_ms >= walk_profile.c_abi_result_export_ms);
    const accounted_profile_ms = walk_profile.mutex_wait_ms + walk_profile.root_lookup_ms +
        walk_profile.adjacency_prepare_ms + walk_profile.adjacency_execute_ms +
        walk_profile.bfs_bookkeeping_allocation_ms + walk_profile.c_abi_result_export_ms;
    try std.testing.expect(walk_profile.total_profiled_ms >= accounted_profile_ms);
    zova_graph_walk_results_free(&walk);

    try std.testing.expectEqual(zova_status.OK, zova_graph_walk_direction_profiled(&.{
        .db = db,
        .graph_name = "app",
        .start_node_id = "message:2",
        .direction = @backingInt(zova_graph_neighbor_direction.INCOMING),
        .edge_type = "replies_to",
        .max_depth = 1,
        .limit = 10,
        .out_results = &walk,
        .out_profile = &walk_profile,
    }));
    try std.testing.expectEqual(@as(usize, 2), walk.len);
    try std.testing.expectEqualStrings("message:2", walk.items.?[0].node_id.?[0..walk.items.?[0].node_id_len]);
    try std.testing.expectEqualStrings("message:1", walk.items.?[1].node_id.?[0..walk.items.?[1].node_id_len]);
    try std.testing.expectEqual(@as(u64, 2), walk_profile.result_count);
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_walk_direction(&.{
        .db = db,
        .graph_name = "app",
        .start_node_id = "message:2",
        .direction = 99,
        .edge_type = null,
        .max_depth = 1,
        .limit = 10,
        .out_results = &walk,
    }));
    zova_graph_walk_results_free(&walk);
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_graph_walk_direction(&.{
        .db = db,
        .graph_name = null,
        .start_node_id = "message:2",
        .direction = @backingInt(zova_graph_neighbor_direction.INCOMING),
        .edge_type = null,
        .max_depth = 1,
        .limit = 10,
        .out_results = &walk,
    }));
    try std.testing.expectEqual(zova_status.GRAPH_INVALID, zova_graph_walk(&.{
        .db = db,
        .graph_name = "app",
        .start_node_id = "message:1",
        .edge_type = null,
        .max_depth = 1,
        .limit = too_large_limit,
        .out_results = &walk,
    }));

    try std.testing.expectEqual(zova_status.OK, zova_database_begin_immediate(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.OK, zova_graph_walk_direction(&.{
        .db = db,
        .graph_name = "app",
        .start_node_id = "message:2",
        .direction = @backingInt(zova_graph_neighbor_direction.INCOMING),
        .edge_type = "replies_to",
        .max_depth = 1,
        .limit = 10,
        .out_results = &walk,
    }));
    try std.testing.expectEqual(@as(usize, 2), walk.len);
    zova_graph_walk_results_free(&walk);
    try std.testing.expectEqual(zova_status.OK, zova_graph_node_put(&.{
        .db = db,
        .graph_name = "app",
        .node_id = "message:rollback",
        .kind = "message",
        .target_type = @backingInt(zova_graph_target_type.NONE),
        .target_namespace = null,
        .target_ref = null,
    }));
    try std.testing.expectEqual(zova_status.OK, zova_database_rollback(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.GRAPH_NODE_NOT_FOUND, zova_graph_node_get(&.{ .db = db, .graph_name = "app", .node_id = "message:rollback", .out_node = &node }));

    try std.testing.expectEqual(zova_status.OK, zova_database_close(db));
    db = null;

    var readonly: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_open_with_options(&.{
        .path = db_path,
        .flags = ZOVA_OPEN_READ_ONLY,
        .busy_timeout_ms = 0,
        .out_db = &readonly,
        .out_error_message = null,
    }));
    defer _ = zova_database_close(readonly);
    try std.testing.expectEqual(zova_status.OK, zova_graph_exists(&.{ .db = readonly, .name = "app", .out_exists = &exists }));
    try std.testing.expectEqual(zova_status.READ_ONLY, zova_graph_create(&.{ .db = readonly, .name = "readonly_new" }));
}

test "c abi validates vector request shapes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/c-api-vector-validation.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    var create_request = zova_database_open_request{
        .path = db_path,
        .out_db = &db,
        .out_error_message = null,
    };
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&create_request));
    defer _ = zova_database_close(db);

    const invalid_metric_request = zova_vector_collection_create_request{
        .db = db,
        .name = "bad",
        .options = .{ .dimensions = 2, .metric = 99, .element_type = @backingInt(zova_vector_element_type.F32) },
    };
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_collection_create(&invalid_metric_request));

    const create_collection_request = zova_vector_collection_create_request{
        .db = db,
        .name = "chunks",
        .options = .{ .dimensions = 2, .metric = @backingInt(zova_vector_metric.L2), .element_type = @backingInt(zova_vector_element_type.F32) },
    };
    try std.testing.expectEqual(zova_status.OK, zova_vector_collection_create(&create_collection_request));

    const bad_values_request = zova_vector_put_request{
        .db = db,
        .collection_name = "chunks",
        .vector_id = "id",
        .values = .{ .element_type = @backingInt(zova_vector_element_type.F32), .f32_values = null, .f16_values = null, .i8_values = null, .values_len = 2 },
    };
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_put(&bad_values_request));

    var search_results = zova_vector_search_results{ .items = null, .len = 0 };
    const bad_search_request = zova_vector_search_request{
        .db = db,
        .collection_name = "chunks",
        .query = .{ .element_type = @backingInt(zova_vector_element_type.F32), .f32_values = null, .f16_values = null, .i8_values = null, .values_len = 2 },
        .limit = 10,
        .out_results = &search_results,
    };
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_search(&bad_search_request));

    const bad_candidates_request = zova_vector_search_in_request{
        .db = db,
        .collection_name = "chunks",
        .query = f32AbiValues(&.{}),
        .candidate_ids = null,
        .candidate_count = 1,
        .limit = 10,
        .out_results = &search_results,
    };
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_search_in(&bad_candidates_request));

    const null_candidate_entries = [_]?[*:0]const u8{null};
    const bad_candidate_entry_request = zova_vector_search_in_request{
        .db = db,
        .collection_name = "chunks",
        .query = f32AbiValues(&.{}),
        .candidate_ids = &null_candidate_entries,
        .candidate_count = null_candidate_entries.len,
        .limit = 10,
        .out_results = &search_results,
    };
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_search_in(&bad_candidate_entry_request));

    const bad_many_request = zova_vector_put_many_request{
        .db = db,
        .collection_name = "chunks",
        .vectors = null,
        .vectors_len = 1,
    };
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_put_many(&bad_many_request));

    const bad_input_values = [_]zova_vector_input{.{
        .id = "id",
        .values = .{ .element_type = @backingInt(zova_vector_element_type.F32), .f32_values = null, .f16_values = null, .i8_values = null, .values_len = 2 },
    }};
    const bad_input_values_request = zova_vector_put_many_request{
        .db = db,
        .collection_name = "chunks",
        .vectors = &bad_input_values,
        .vectors_len = bad_input_values.len,
    };
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_put_many(&bad_input_values_request));

    const bad_by_id_candidates = zova_vector_search_by_id_in_request{
        .db = db,
        .collection_name = "chunks",
        .source_vector_id = "id",
        .candidate_ids = null,
        .candidate_count = 1,
        .limit = 10,
        .out_results = &search_results,
    };
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_search_by_id_in(&bad_by_id_candidates));

    zova_vector_search_results_free(&search_results);
}

test "c abi vector delete many validates atomically and does not retain inputs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/c-api-vector-delete-many.zova", .{tmp.sub_path[0..]}, 0);
    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&.{ .path = db_path, .out_db = &db, .out_error_message = null }));
    defer _ = zova_database_close(db);
    try std.testing.expectEqual(zova_status.OK, zova_vector_collection_create(&.{
        .db = db,
        .name = "chunks",
        .options = .{ .dimensions = 2, .metric = @backingInt(zova_vector_metric.L2), .element_type = @backingInt(zova_vector_element_type.F32) },
    }));
    const values = [_]f32{ 1, 2 };
    try std.testing.expectEqual(zova_status.OK, zova_vector_put(&.{ .db = db, .collection_name = "chunks", .vector_id = "a", .values = f32AbiValues(&values) }));

    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_delete_many(&.{ .db = db, .collection_name = "chunks", .vector_ids = null, .vector_count = 1 }));
    const invalid_ids = [_]?[*:0]const u8{ "a", null };
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_delete_many(&.{ .db = db, .collection_name = "chunks", .vector_ids = &invalid_ids, .vector_count = invalid_ids.len }));

    var exists: u8 = 0;
    try std.testing.expectEqual(zova_status.OK, zova_vector_exists(&.{ .db = db, .collection_name = "chunks", .vector_id = "a", .out_exists = &exists }));
    try std.testing.expectEqual(@as(u8, 1), exists);

    var ids = [_]?[*:0]const u8{ "a", "missing", "a" };
    try std.testing.expectEqual(zova_status.OK, zova_database_begin(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.OK, zova_vector_delete_many(&.{ .db = db, .collection_name = "chunks", .vector_ids = &ids, .vector_count = ids.len }));
    try std.testing.expectEqual(zova_status.OK, zova_database_rollback(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.OK, zova_vector_exists(&.{ .db = db, .collection_name = "chunks", .vector_id = "a", .out_exists = &exists }));
    try std.testing.expectEqual(@as(u8, 1), exists);

    try std.testing.expectEqual(zova_status.OK, zova_vector_delete_many(&.{ .db = db, .collection_name = "chunks", .vector_ids = &ids, .vector_count = ids.len }));
    ids[0] = "borrowed-input-was-not-retained";
    exists = 1;
    try std.testing.expectEqual(zova_status.OK, zova_vector_exists(&.{ .db = db, .collection_name = "chunks", .vector_id = "a", .out_exists = &exists }));
    try std.testing.expectEqual(@as(u8, 0), exists);
    try std.testing.expectEqual(zova_status.OK, zova_vector_delete_many(&.{ .db = db, .collection_name = "chunks", .vector_ids = null, .vector_count = 0 }));
    try std.testing.expectEqual(zova_status.VECTOR_COLLECTION_NOT_FOUND, zova_vector_delete_many(&.{ .db = db, .collection_name = "missing", .vector_ids = null, .vector_count = 0 }));
}

test "c abi exposes vector collection management batch writes and expanded search" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/c-api-vector-parity.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    var create_request = zova_database_open_request{
        .path = db_path,
        .out_db = &db,
        .out_error_message = null,
    };
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&create_request));
    defer _ = zova_database_close(db);

    const create_chunks = zova_vector_collection_create_request{
        .db = db,
        .name = "chunks",
        .options = .{ .dimensions = 2, .metric = @backingInt(zova_vector_metric.L2), .element_type = @backingInt(zova_vector_element_type.F32) },
    };
    const create_docs = zova_vector_collection_create_request{
        .db = db,
        .name = "docs",
        .options = .{ .dimensions = 2, .metric = @backingInt(zova_vector_metric.DOT), .element_type = @backingInt(zova_vector_element_type.F32) },
    };
    try std.testing.expectEqual(zova_status.OK, zova_vector_collection_create(&create_docs));
    try std.testing.expectEqual(zova_status.OK, zova_vector_collection_create(&create_chunks));

    const source_values = [_]f32{ 0.0, 0.0 };
    const near_values = [_]f32{ 1.0, 0.0 };
    const near_updated = [_]f32{ 1.0, 1.0 };
    const tie_values = [_]f32{ 2.0, 0.0 };
    const far_values = [_]f32{ 10.0, 0.0 };
    const inputs = [_]zova_vector_input{
        .{ .id = "source", .values = .{ .element_type = @backingInt(zova_vector_element_type.F32), .f32_values = &source_values, .f16_values = null, .i8_values = null, .values_len = source_values.len } },
        .{ .id = "near", .values = .{ .element_type = @backingInt(zova_vector_element_type.F32), .f32_values = &near_values, .f16_values = null, .i8_values = null, .values_len = near_values.len } },
        .{ .id = "tie", .values = .{ .element_type = @backingInt(zova_vector_element_type.F32), .f32_values = &tie_values, .f16_values = null, .i8_values = null, .values_len = tie_values.len } },
        .{ .id = "far", .values = .{ .element_type = @backingInt(zova_vector_element_type.F32), .f32_values = &far_values, .f16_values = null, .i8_values = null, .values_len = far_values.len } },
        .{ .id = "near", .values = .{ .element_type = @backingInt(zova_vector_element_type.F32), .f32_values = &near_updated, .f16_values = null, .i8_values = null, .values_len = near_updated.len } },
    };
    const put_many = zova_vector_put_many_request{
        .db = db,
        .collection_name = "chunks",
        .vectors = &inputs,
        .vectors_len = inputs.len,
    };
    try std.testing.expectEqual(zova_status.OK, zova_vector_put_many(&put_many));

    var fetched = emptyVector();
    const get_near = zova_vector_get_request{
        .db = db,
        .collection_name = "chunks",
        .vector_id = "near",
        .out_vector = &fetched,
    };
    try std.testing.expectEqual(zova_status.OK, zova_vector_get(&get_near));
    try std.testing.expectEqualStrings("near", fetched.id.?[0..fetched.id_len]);
    try std.testing.expectEqual(@as(c_int, @backingInt(zova_vector_element_type.F32)), fetched.element_type);
    try std.testing.expectEqualSlices(f32, &near_updated, fetched.f32_values.?[0..fetched.values_len]);
    zova_vector_free(&fetched);

    var info = zova_vector_collection_info{
        .name = null,
        .name_len = 0,
        .dimensions = 0,
        .metric = 0,
        .element_type = 0,
        .vector_count = 0,
    };
    const info_request = zova_vector_collection_info_get_request{
        .db = db,
        .name = "chunks",
        .out_info = &info,
    };
    try std.testing.expectEqual(zova_status.OK, zova_vector_collection_info_get(&info_request));
    try std.testing.expectEqualStrings("chunks", info.name.?[0..info.name_len]);
    try std.testing.expectEqual(@as(u32, 2), info.dimensions);
    try std.testing.expectEqual(@as(c_int, @backingInt(zova_vector_metric.L2)), info.metric);
    try std.testing.expectEqual(@as(c_int, @backingInt(zova_vector_element_type.F32)), info.element_type);
    try std.testing.expectEqual(@as(u64, 4), info.vector_count);
    zova_vector_collection_info_free(&info);

    var list = zova_vector_collection_list{ .items = null, .len = 0 };
    const list_request = zova_vector_collections_list_request{
        .db = db,
        .out_list = &list,
    };
    try std.testing.expectEqual(zova_status.OK, zova_vector_collections_list(&list_request));
    defer zova_vector_collection_list_free(&list);
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings("chunks", list.items.?[0].name.?[0..list.items.?[0].name_len]);
    try std.testing.expectEqual(@as(c_int, @backingInt(zova_vector_element_type.F32)), list.items.?[0].element_type);
    try std.testing.expectEqualStrings("docs", list.items.?[1].name.?[0..list.items.?[1].name_len]);

    var results = zova_vector_search_results{ .items = null, .len = 0 };
    const query = [_]f32{ 0.0, 0.0 };
    const within_request = zova_vector_search_within_request{
        .db = db,
        .collection_name = "chunks",
        .query = .{ .element_type = @backingInt(zova_vector_element_type.F32), .f32_values = &query, .f16_values = null, .i8_values = null, .values_len = query.len },
        .max_distance = 2.0,
        .limit = 10,
        .out_results = &results,
    };
    try std.testing.expectEqual(zova_status.OK, zova_vector_search_within(&within_request));
    try std.testing.expectEqual(@as(usize, 3), results.len);
    try std.testing.expectEqualStrings("source", results.items.?[0].id.?[0..results.items.?[0].id_len]);
    zova_vector_search_results_free(&results);

    const candidates = [_]?[*:0]const u8{ "far", "missing", "near", "source", "near" };
    const by_id_in_request = zova_vector_search_by_id_in_request{
        .db = db,
        .collection_name = "chunks",
        .source_vector_id = "source",
        .candidate_ids = &candidates,
        .candidate_count = candidates.len,
        .limit = 10,
        .out_results = &results,
    };
    try std.testing.expectEqual(zova_status.OK, zova_vector_search_by_id_in(&by_id_in_request));
    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expectEqualStrings("near", results.items.?[0].id.?[0..results.items.?[0].id_len]);
    try std.testing.expectEqualStrings("far", results.items.?[1].id.?[0..results.items.?[1].id_len]);
    zova_vector_search_results_free(&results);

    const by_id_within_request = zova_vector_search_by_id_within_request{
        .db = db,
        .collection_name = "chunks",
        .source_vector_id = "source",
        .max_distance = 2.0,
        .limit = 10,
        .out_results = &results,
    };
    try std.testing.expectEqual(zova_status.OK, zova_vector_search_by_id_within(&by_id_within_request));
    try std.testing.expectEqual(@as(usize, 2), results.len);
    zova_vector_search_results_free(&results);

    const by_id_in_within_request = zova_vector_search_by_id_in_within_request{
        .db = db,
        .collection_name = "chunks",
        .source_vector_id = "source",
        .candidate_ids = &candidates,
        .candidate_count = candidates.len,
        .max_distance = 2.0,
        .limit = 10,
        .out_results = &results,
    };
    try std.testing.expectEqual(zova_status.OK, zova_vector_search_by_id_in_within(&by_id_in_within_request));
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqualStrings("near", results.items.?[0].id.?[0..results.items.?[0].id_len]);
    zova_vector_search_results_free(&results);

    const search_in_within_request = zova_vector_search_in_within_request{
        .db = db,
        .collection_name = "chunks",
        .query = .{ .element_type = @backingInt(zova_vector_element_type.F32), .f32_values = &query, .f16_values = null, .i8_values = null, .values_len = query.len },
        .candidate_ids = &candidates,
        .candidate_count = candidates.len,
        .max_distance = 2.0,
        .limit = 10,
        .out_results = &results,
    };
    try std.testing.expectEqual(zova_status.OK, zova_vector_search_in_within(&search_in_within_request));
    try std.testing.expectEqual(@as(usize, 2), results.len);
    zova_vector_search_results_free(&results);

    const source_search = zova_vector_search_by_id_request{
        .db = db,
        .collection_name = "chunks",
        .source_vector_id = "source",
        .limit = 10,
        .out_results = &results,
    };
    try std.testing.expectEqual(zova_status.OK, zova_vector_search_by_id(&source_search));
    try std.testing.expectEqual(@as(usize, 3), results.len);
    try std.testing.expect(!std.mem.eql(u8, "source", results.items.?[0].id.?[0..results.items.?[0].id_len]));
    zova_vector_search_results_free(&results);

    const dot_values = [_]f32{ 2.0, 0.0 };
    const dot_inputs = [_]zova_vector_input{.{
        .id = "dot-a",
        .values = .{ .element_type = @backingInt(zova_vector_element_type.F32), .f32_values = &dot_values, .f16_values = null, .i8_values = null, .values_len = dot_values.len },
    }};
    const dot_many = zova_vector_put_many_request{
        .db = db,
        .collection_name = "docs",
        .vectors = &dot_inputs,
        .vectors_len = dot_inputs.len,
    };
    try std.testing.expectEqual(zova_status.OK, zova_vector_put_many(&dot_many));
    const dot_query = [_]f32{ 1.0, 0.0 };
    const dot_within = zova_vector_search_within_request{
        .db = db,
        .collection_name = "docs",
        .query = .{ .element_type = @backingInt(zova_vector_element_type.F32), .f32_values = &dot_query, .f16_values = null, .i8_values = null, .values_len = dot_query.len },
        .max_distance = -1.0,
        .limit = 10,
        .out_results = &results,
    };
    try std.testing.expectEqual(zova_status.OK, zova_vector_search_within(&dot_within));
    try std.testing.expectEqual(@as(usize, 1), results.len);
    zova_vector_search_results_free(&results);

    const delete_collection = zova_vector_collection_delete_request{
        .db = db,
        .name = "chunks",
    };
    try std.testing.expectEqual(zova_status.OK, zova_vector_collection_delete(&delete_collection));
    try std.testing.expectEqual(zova_status.VECTOR_COLLECTION_NOT_FOUND, zova_vector_get(&get_near));
    try std.testing.expectEqual(zova_status.VECTOR_COLLECTION_NOT_FOUND, zova_vector_collection_delete(&delete_collection));
}

test "c abi exposes raw typed i8 and f16 vectors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/c-api-typed-vectors.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&.{
        .path = db_path,
        .out_db = &db,
        .out_error_message = null,
    }));
    defer _ = zova_database_close(db);

    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_collection_create(&.{
        .db = db,
        .name = "bad",
        .options = .{ .dimensions = 2, .metric = @backingInt(zova_vector_metric.L2), .element_type = 99 },
    }));

    try std.testing.expectEqual(zova_status.OK, zova_vector_collection_create(&.{
        .db = db,
        .name = "bytes",
        .options = .{ .dimensions = 2, .metric = @backingInt(zova_vector_metric.L2), .element_type = @backingInt(zova_vector_element_type.I8) },
    }));
    try std.testing.expectEqual(zova_status.OK, zova_vector_collection_create(&.{
        .db = db,
        .name = "halves",
        .options = .{ .dimensions = 2, .metric = @backingInt(zova_vector_metric.L2), .element_type = @backingInt(zova_vector_element_type.F16) },
    }));

    const near_i8 = [_]i8{ 1, 0 };
    const far_i8 = [_]i8{ 5, 0 };
    const query_i8 = [_]i8{ 0, 0 };
    try std.testing.expectEqual(zova_status.OK, zova_vector_put(&.{
        .db = db,
        .collection_name = "bytes",
        .vector_id = "near",
        .values = .{ .element_type = @backingInt(zova_vector_element_type.I8), .f32_values = null, .f16_values = null, .i8_values = &near_i8, .values_len = near_i8.len },
    }));
    try std.testing.expectEqual(zova_status.OK, zova_vector_put(&.{
        .db = db,
        .collection_name = "bytes",
        .vector_id = "far",
        .values = .{ .element_type = @backingInt(zova_vector_element_type.I8), .f32_values = null, .f16_values = null, .i8_values = &far_i8, .values_len = far_i8.len },
    }));

    const near_f16 = [_]u16{ 0x3c00, 0x0000 };
    const far_f16 = [_]u16{ 0x4400, 0x0000 };
    const f16_inputs = [_]zova_vector_input{
        .{ .id = "near", .values = .{ .element_type = @backingInt(zova_vector_element_type.F16), .f32_values = null, .f16_values = &near_f16, .i8_values = null, .values_len = near_f16.len } },
        .{ .id = "far", .values = .{ .element_type = @backingInt(zova_vector_element_type.F16), .f32_values = null, .f16_values = &far_f16, .i8_values = null, .values_len = far_f16.len } },
    };
    try std.testing.expectEqual(zova_status.OK, zova_vector_put_many(&.{
        .db = db,
        .collection_name = "halves",
        .vectors = &f16_inputs,
        .vectors_len = f16_inputs.len,
    }));

    var fetched = emptyVector();
    try std.testing.expectEqual(zova_status.OK, zova_vector_get(&.{
        .db = db,
        .collection_name = "bytes",
        .vector_id = "near",
        .out_vector = &fetched,
    }));
    try std.testing.expectEqual(@as(c_int, @backingInt(zova_vector_element_type.I8)), fetched.element_type);
    try std.testing.expectEqualStrings("near", fetched.id.?[0..fetched.id_len]);
    try std.testing.expectEqualSlices(i8, &near_i8, fetched.i8_values.?[0..fetched.values_len]);
    zova_vector_free(&fetched);

    var results = emptyVectorSearchResults();
    try std.testing.expectEqual(zova_status.OK, zova_vector_search(&.{
        .db = db,
        .collection_name = "bytes",
        .query = .{ .element_type = @backingInt(zova_vector_element_type.I8), .f32_values = null, .f16_values = null, .i8_values = &query_i8, .values_len = query_i8.len },
        .limit = 2,
        .out_results = &results,
    }));
    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expectEqualStrings("near", results.items.?[0].id.?[0..results.items.?[0].id_len]);
    zova_vector_search_results_free(&results);

    const typed_candidates = [_]?[*:0]const u8{"far"};
    try std.testing.expectEqual(zova_status.OK, zova_vector_search_in(&.{
        .db = db,
        .collection_name = "bytes",
        .query = .{ .element_type = @backingInt(zova_vector_element_type.I8), .f32_values = null, .f16_values = null, .i8_values = &query_i8, .values_len = query_i8.len },
        .candidate_ids = &typed_candidates,
        .candidate_count = typed_candidates.len,
        .limit = 2,
        .out_results = &results,
    }));
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqualStrings("far", results.items.?[0].id.?[0..results.items.?[0].id_len]);
    zova_vector_search_results_free(&results);

    try std.testing.expectEqual(zova_status.OK, zova_vector_get(&.{
        .db = db,
        .collection_name = "halves",
        .vector_id = "near",
        .out_vector = &fetched,
    }));
    try std.testing.expectEqual(@as(c_int, @backingInt(zova_vector_element_type.F16)), fetched.element_type);
    try std.testing.expectEqualSlices(u16, &near_f16, fetched.f16_values.?[0..fetched.values_len]);
    zova_vector_free(&fetched);

    var info = emptyVectorCollectionInfo();
    try std.testing.expectEqual(zova_status.OK, zova_vector_collection_info_get(&.{ .db = db, .name = "halves", .out_info = &info }));
    try std.testing.expectEqual(@as(c_int, @backingInt(zova_vector_element_type.F16)), info.element_type);
    zova_vector_collection_info_free(&info);
}

test "c abi searches multi-query raw i8 cosine vectors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/c-api-multi-i8.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&.{ .path = db_path, .out_db = &db, .out_error_message = null }));
    defer _ = zova_database_close(db);

    try std.testing.expectEqual(zova_status.OK, zova_vector_collection_create(&.{
        .db = db,
        .name = "bytes",
        .options = .{ .dimensions = 2, .metric = @backingInt(zova_vector_metric.COSINE), .element_type = @backingInt(zova_vector_element_type.I8) },
    }));
    const balanced = [_]i8{ 10, 10 };
    const east = [_]i8{ 10, 0 };
    const inputs = [_]struct { id: [*:0]const u8, values: []const i8 }{
        .{ .id = "balanced", .values = &balanced },
        .{ .id = "east", .values = &east },
    };
    for (inputs) |input| {
        try std.testing.expectEqual(zova_status.OK, zova_vector_put(&.{
            .db = db,
            .collection_name = "bytes",
            .vector_id = input.id,
            .values = .{ .element_type = @backingInt(zova_vector_element_type.I8), .f32_values = null, .f16_values = null, .i8_values = input.values.ptr, .values_len = input.values.len },
        }));
    }

    const queries = [_]i8{ 10, 0, 0, 10 };
    var results = emptyVectorSearchResults();
    try std.testing.expectEqual(zova_status.OK, zova_vector_search_multi_i8(&.{
        .db = db,
        .collection_name = "bytes",
        .query_values = &queries,
        .query_values_len = queries.len,
        .query_count = 2,
        .dimensions = 2,
        .candidate_ids = null,
        .candidate_count = 0,
        .mode = @backingInt(zova_vector_multi_i8_search_mode.GLOBAL_MIN_COSINE),
        .aggregation = @backingInt(zova_vector_multi_i8_aggregation.MIN_COSINE),
        .prefilter_query_index = 0,
        .prefilter_limit = 0,
        .limit = 1,
        .out_results = &results,
    }));
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqualStrings("balanced", results.items.?[0].id.?[0..results.items.?[0].id_len]);
    zova_vector_search_results_free(&results);

    const only_east = [_]?[*:0]const u8{"east"};
    try std.testing.expectEqual(zova_status.OK, zova_vector_search_multi_i8(&.{
        .db = db,
        .collection_name = "bytes",
        .query_values = &queries,
        .query_values_len = queries.len,
        .query_count = 2,
        .dimensions = 2,
        .candidate_ids = &only_east,
        .candidate_count = only_east.len,
        .mode = @backingInt(zova_vector_multi_i8_search_mode.GLOBAL_MIN_COSINE),
        .aggregation = @backingInt(zova_vector_multi_i8_aggregation.MIN_COSINE),
        .prefilter_query_index = 0,
        .prefilter_limit = 0,
        .limit = 1,
        .out_results = &results,
    }));
    try std.testing.expectEqualStrings("east", results.items.?[0].id.?[0..results.items.?[0].id_len]);
    zova_vector_search_results_free(&results);

    try std.testing.expectEqual(zova_status.OK, zova_vector_search_multi_i8(&.{
        .db = db,
        .collection_name = "bytes",
        .query_values = &queries,
        .query_values_len = queries.len,
        .query_count = 2,
        .dimensions = 2,
        .candidate_ids = null,
        .candidate_count = 0,
        .mode = @backingInt(zova_vector_multi_i8_search_mode.CBM_PREFILTER_MIN_COSINE),
        .aggregation = @backingInt(zova_vector_multi_i8_aggregation.MIN_COSINE),
        .prefilter_query_index = 0,
        .prefilter_limit = 1,
        .limit = 1,
        .out_results = &results,
    }));
    try std.testing.expectEqualStrings("east", results.items.?[0].id.?[0..results.items.?[0].id_len]);
    zova_vector_search_results_free(&results);

    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_vector_search_multi_i8(&.{
        .db = db,
        .collection_name = "bytes",
        .query_values = &queries,
        .query_values_len = queries.len - 1,
        .query_count = 2,
        .dimensions = 2,
        .candidate_ids = null,
        .candidate_count = 0,
        .mode = @backingInt(zova_vector_multi_i8_search_mode.GLOBAL_MIN_COSINE),
        .aggregation = @backingInt(zova_vector_multi_i8_aggregation.MIN_COSINE),
        .prefilter_query_index = 0,
        .prefilter_limit = 0,
        .limit = 1,
        .out_results = &results,
    }));

    const zero_query = [_]i8{ 0, 0 };
    try std.testing.expectEqual(zova_status.VECTOR_INVALID, zova_vector_search_multi_i8(&.{
        .db = db,
        .collection_name = "bytes",
        .query_values = &zero_query,
        .query_values_len = zero_query.len,
        .query_count = 1,
        .dimensions = 2,
        .candidate_ids = null,
        .candidate_count = 0,
        .mode = @backingInt(zova_vector_multi_i8_search_mode.GLOBAL_MIN_COSINE),
        .aggregation = @backingInt(zova_vector_multi_i8_aggregation.MIN_COSINE),
        .prefilter_query_index = 0,
        .prefilter_limit = 0,
        .limit = 1,
        .out_results = &results,
    }));
}

fn zova_buffer_free_and_status_for_test() zova_status {
    zova_buffer_free(null);
    return .INVALID_ARGUMENT;
}

test "c abi exposes transaction helpers and vacuum" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/c-api-vacuum.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    var create_request = zova_database_open_request{
        .path = db_path,
        .out_db = &db,
        .out_error_message = null,
    };
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&create_request));
    defer _ = zova_database_close(db);

    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "create table notes (body text not null)" }));
    try std.testing.expectEqual(zova_status.OK, zova_database_begin(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "insert into notes (body) values ('rollback')" }));
    try std.testing.expectEqual(zova_status.OK, zova_database_rollback(&.{ .db = db }));

    try std.testing.expectEqual(zova_status.OK, zova_database_begin_immediate(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "insert into notes (body) values ('commit')" }));
    try std.testing.expectEqual(zova_status.OK, zova_database_commit(&.{ .db = db }));

    const object_id = try databaseHandleRaw(db).?.db.putObject("vacuum keeps objects");
    const deleted_id = try databaseHandleRaw(db).?.db.putObject("vacuum after delete");
    try databaseHandleRaw(db).?.db.deleteObject(deleted_id);
    try databaseHandleRaw(db).?.db.createVectorCollection("vectors", .{ .dimensions = 2, .metric = .l2 });
    try databaseHandleRaw(db).?.db.putVector("vectors", "v1", .{ .f32 = &.{ 1.0, 2.0 } });

    try std.testing.expectEqual(zova_status.OK, zova_database_vacuum(&.{ .db = db }));

    try std.testing.expect(try databaseHandleRaw(db).?.db.hasObject(object_id));
    try std.testing.expect(!try databaseHandleRaw(db).?.db.hasObject(deleted_id));
    try std.testing.expect(try databaseHandleRaw(db).?.db.hasVector("vectors", "v1"));
    var count_stmt: ?*zova_statement = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_prepare(&.{ .db = db, .sql = "select count(*) from notes where body = 'commit'", .out_statement = &count_stmt }));
    defer _ = zova_statement_finalize(count_stmt);
    var step_result: zova_step_result = undefined;
    try std.testing.expectEqual(zova_status.OK, zova_statement_step(&.{ .statement = count_stmt, .out_result = &step_result }));
    var count: i64 = 0;
    try std.testing.expectEqual(zova_status.OK, zova_statement_column_int64(&.{ .statement = count_stmt, .index = 0, .out_value = &count }));
    try std.testing.expectEqual(@as(i64, 1), count);
}

fn expectCAbiOperationalCopy(path: [:0]const u8, object_id: zova_object_id) !void {
    var db: ?*zova_database = null;
    var open_request = zova_database_open_request{
        .path = path,
        .out_db = &db,
        .out_error_message = null,
    };
    try std.testing.expectEqual(zova_status.OK, zova_database_open(&open_request));
    defer _ = zova_database_close(db);

    var stmt: ?*zova_statement = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_prepare(&.{
        .db = db,
        .sql = "select count(*) from records where body = 'kept'",
        .out_statement = &stmt,
    }));
    defer _ = zova_statement_finalize(stmt);

    var step_result: zova_step_result = undefined;
    try std.testing.expectEqual(zova_status.OK, zova_statement_step(&.{ .statement = stmt, .out_result = &step_result }));
    try std.testing.expectEqual(zova_step_result.ROW, step_result);

    var count: i64 = 0;
    try std.testing.expectEqual(zova_status.OK, zova_statement_column_int64(&.{ .statement = stmt, .index = 0, .out_value = &count }));
    try std.testing.expectEqual(@as(i64, 1), count);

    var exists: u8 = 0;
    try std.testing.expectEqual(zova_status.OK, zova_object_exists(&.{
        .db = db,
        .id = object_id,
        .out_exists = &exists,
    }));
    try std.testing.expectEqual(@as(u8, 1), exists);

    exists = 0;
    try std.testing.expectEqual(zova_status.OK, zova_vector_exists(&.{
        .db = db,
        .collection_name = "records",
        .vector_id = "r1",
        .out_exists = &exists,
    }));
    try std.testing.expectEqual(@as(u8, 1), exists);
}

test "c abi backs up compacts and restores zova databases" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try std.fmt.bufPrintSentinel(&source_buffer, ".zig-cache/tmp/{s}/c-api-ops-source.zova", .{tmp.sub_path[0..]}, 0);

    var backup_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const backup_path = try std.fmt.bufPrintSentinel(&backup_buffer, ".zig-cache/tmp/{s}/c-api-ops-backup.zova", .{tmp.sub_path[0..]}, 0);

    var compact_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const compact_path = try std.fmt.bufPrintSentinel(&compact_buffer, ".zig-cache/tmp/{s}/c-api-ops-compact.zova", .{tmp.sub_path[0..]}, 0);

    var restored_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const restored_path = try std.fmt.bufPrintSentinel(&restored_buffer, ".zig-cache/tmp/{s}/c-api-ops-restored.zova", .{tmp.sub_path[0..]}, 0);

    var existing_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const existing_path = try std.fmt.bufPrintSentinel(&existing_buffer, ".zig-cache/tmp/{s}/c-api-ops-existing.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    var create_request = zova_database_open_request{
        .path = source_path,
        .out_db = &db,
        .out_error_message = null,
    };
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&create_request));
    defer _ = zova_database_close(db);

    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{
        .db = db,
        .sql = "create table records (body text not null); insert into records (body) values ('kept')",
    }));

    var object_id = zova_object_id{ .bytes = @as([32]u8, @splat(0)) };
    try std.testing.expectEqual(zova_status.OK, zova_object_put(&.{
        .db = db,
        .data = "c abi backup object",
        .len = "c abi backup object".len,
        .out_id = &object_id,
    }));

    try std.testing.expectEqual(zova_status.OK, zova_vector_collection_create(&.{
        .db = db,
        .name = "records",
        .options = .{ .dimensions = 2, .metric = @backingInt(zova_vector_metric.L2), .element_type = @backingInt(zova_vector_element_type.F32) },
    }));
    const values = [_]f32{ 1.0, 2.0 };
    try std.testing.expectEqual(zova_status.OK, zova_vector_put(&.{
        .db = db,
        .collection_name = "records",
        .vector_id = "r1",
        .values = f32AbiValues(&values),
    }));

    try std.testing.expectEqual(zova_status.OK, zova_database_backup(&.{
        .db = db,
        .destination_path = backup_path,
        .flags = 0,
    }));
    try std.testing.expectEqual(zova_status.OK, zova_database_compact(&.{
        .db = db,
        .destination_path = compact_path,
        .flags = ZOVA_COMPACT_NO_VERIFY,
    }));

    var restore_message = zova_message{ .data = null, .len = 0 };
    defer zova_message_free(&restore_message);
    try std.testing.expectEqual(zova_status.OK, zova_database_restore(&.{
        .source_path = backup_path,
        .destination_path = restored_path,
        .flags = 0,
        .out_error_message = &restore_message,
    }));

    try expectCAbiOperationalCopy(backup_path, object_id);
    try expectCAbiOperationalCopy(compact_path, object_id);
    try expectCAbiOperationalCopy(restored_path, object_id);

    var existing: ?*zova_database = null;
    var existing_request = zova_database_open_request{
        .path = existing_path,
        .out_db = &existing,
        .out_error_message = null,
    };
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&existing_request));
    try std.testing.expectEqual(zova_status.OK, zova_database_close(existing));

    try std.testing.expectEqual(zova_status.DESTINATION_EXISTS, zova_database_backup(&.{
        .db = db,
        .destination_path = existing_path,
        .flags = 0,
    }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_backup(&.{
        .db = db,
        .destination_path = backup_path,
        .flags = 0xffff_ffff,
    }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_restore(&.{
        .source_path = backup_path,
        .destination_path = restored_path,
        .flags = 0xffff_ffff,
        .out_error_message = &restore_message,
    }));
}

test "c abi serializes mixed object vector and database calls on one handle" {
    const Worker = struct {
        db: ?*zova_database,
        worker_index: usize,
        object_id: zova_object_id = .{ .bytes = @as([32]u8, @splat(0)) },
        status: zova_status = .OK,

        fn run(ctx: *@This()) void {
            if (ctx.worker_index % 2 == 0) {
                var data_buffer: [64]u8 = undefined;
                const data = std.fmt.bufPrint(&data_buffer, "threaded object {d}", .{ctx.worker_index}) catch {
                    ctx.status = .OUT_OF_MEMORY;
                    return;
                };
                ctx.status = zova_object_put(&.{
                    .db = ctx.db,
                    .data = data.ptr,
                    .len = data.len,
                    .out_id = &ctx.object_id,
                });
            } else {
                var id_buffer: [32]u8 = undefined;
                const vector_id = std.fmt.bufPrintSentinel(&id_buffer, "v-{d}", .{ctx.worker_index}, 0) catch {
                    ctx.status = .OUT_OF_MEMORY;
                    return;
                };
                const values = [_]f32{ @floatFromInt(ctx.worker_index), 1.0 };
                ctx.status = zova_vector_put(&.{
                    .db = ctx.db,
                    .collection_name = "mixed",
                    .vector_id = vector_id.ptr,
                    .values = f32AbiValues(&values),
                });
            }
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/c-api-threaded-mixed.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&.{
        .path = db_path,
        .out_db = &db,
        .out_error_message = null,
    }));
    defer _ = zova_database_close(db);

    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "create table events (body text)" }));
    try std.testing.expectEqual(zova_status.OK, zova_vector_collection_create(&.{
        .db = db,
        .name = "mixed",
        .options = .{ .dimensions = 2, .metric = @backingInt(zova_vector_metric.L2), .element_type = @backingInt(zova_vector_element_type.F32) },
    }));

    var contexts: [12]Worker = undefined;
    var threads: [contexts.len]std.Thread = undefined;
    for (&contexts, 0..) |*context, index| {
        context.* = .{ .db = db, .worker_index = index };
    }
    for (&threads, &contexts) |*thread, *context| {
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{context});
    }
    for (threads) |thread| thread.join();
    for (contexts) |context| try std.testing.expectEqual(zova_status.OK, context.status);

    var object_count: usize = 0;
    for (contexts) |context| {
        if (context.worker_index % 2 != 0) continue;
        var exists: u8 = 0;
        try std.testing.expectEqual(zova_status.OK, zova_object_exists(&.{
            .db = db,
            .id = context.object_id,
            .out_exists = &exists,
        }));
        try std.testing.expectEqual(@as(u8, 1), exists);
        object_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 6), object_count);

    var info = emptyVectorCollectionInfo();
    try std.testing.expectEqual(zova_status.OK, zova_vector_collection_info_get(&.{
        .db = db,
        .name = "mixed",
        .out_info = &info,
    }));
    defer zova_vector_collection_info_free(&info);
    try std.testing.expectEqual(@as(u64, 6), info.vector_count);
}

test "c abi multi-handle reads and vector search follow sqlite locking" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/c-api-multi-handle-read.zova", .{tmp.sub_path[0..]}, 0);

    var writer: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&.{
        .path = db_path,
        .out_db = &writer,
        .out_error_message = null,
    }));
    defer _ = zova_database_close(writer);

    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = writer, .sql = "create table records (body text not null)" }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = writer, .sql = "insert into records (body) values ('visible')" }));
    try std.testing.expectEqual(zova_status.OK, zova_vector_collection_create(&.{
        .db = writer,
        .name = "vectors",
        .options = .{ .dimensions = 2, .metric = @backingInt(zova_vector_metric.L2), .element_type = @backingInt(zova_vector_element_type.F32) },
    }));
    const values = [_]f32{ 1.0, 2.0 };
    try std.testing.expectEqual(zova_status.OK, zova_vector_put(&.{
        .db = writer,
        .collection_name = "vectors",
        .vector_id = "v1",
        .values = f32AbiValues(&values),
    }));

    var reader: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_open(&.{
        .path = db_path,
        .out_db = &reader,
        .out_error_message = null,
    }));
    defer _ = zova_database_close(reader);

    try std.testing.expectEqual(zova_status.OK, zova_database_begin_immediate(&.{ .db = writer }));
    defer _ = zova_database_rollback(&.{ .db = writer });

    var stmt: ?*zova_statement = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_prepare(&.{
        .db = reader,
        .sql = "select count(*) from records",
        .out_statement = &stmt,
    }));
    defer _ = zova_statement_finalize(stmt);
    var step_result: zova_step_result = undefined;
    try std.testing.expectEqual(zova_status.OK, zova_statement_step(&.{ .statement = stmt, .out_result = &step_result }));
    try std.testing.expectEqual(zova_step_result.ROW, step_result);
    var count: i64 = 0;
    try std.testing.expectEqual(zova_status.OK, zova_statement_column_int64(&.{ .statement = stmt, .index = 0, .out_value = &count }));
    try std.testing.expectEqual(@as(i64, 1), count);

    var results = emptyVectorSearchResults();
    try std.testing.expectEqual(zova_status.OK, zova_vector_search(&.{
        .db = reader,
        .collection_name = "vectors",
        .query = f32AbiValues(&values),
        .limit = 1,
        .out_results = &results,
    }));
    defer zova_vector_search_results_free(&results);
    try std.testing.expectEqual(@as(usize, 1), results.len);
}

test "c abi notifications are transaction aware and SQL callable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/c-api-notify.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&.{
        .path = db_path,
        .out_db = &db,
        .out_error_message = null,
    }));

    var subscription: ?*zova_subscription = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_listen(&.{
        .db = db,
        .channel = "messages",
        .out_subscription = &subscription,
    }));

    try std.testing.expectEqual(zova_status.MISUSE, zova_database_close(db));

    var out = emptyNotification();
    defer zova_notification_free(&out);
    var has_notification: u8 = 0;

    const invalid_utf8_channel = [_:0]u8{ 0xc3, 0xa9 };
    const invalid_payload = [_]u8{0xff};
    const invalid_channels = [_][*:0]const u8{
        "",
        "bad channel",
        "_zova_private",
        &invalid_utf8_channel,
    };
    for (invalid_channels) |channel| {
        var invalid_subscription: ?*zova_subscription = null;
        try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_listen(&.{
            .db = db,
            .channel = channel,
            .out_subscription = &invalid_subscription,
        }));
        try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_notify(&.{
            .db = db,
            .channel = channel,
            .payload = "payload",
            .payload_len = "payload".len,
        }));
    }
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_notify(&.{
        .db = db,
        .channel = "messages",
        .payload = invalid_payload[0..].ptr,
        .payload_len = invalid_payload.len,
    }));

    try std.testing.expectEqual(zova_status.OK, zova_database_notify(&.{
        .db = db,
        .channel = "messages",
        .payload = "outside",
        .payload_len = "outside".len,
    }));
    try std.testing.expectEqual(zova_status.OK, zova_subscription_try_receive(&.{
        .subscription = subscription,
        .out_notification = &out,
        .out_has_notification = &has_notification,
    }));
    try std.testing.expectEqual(@as(u8, 1), has_notification);
    try std.testing.expectEqualStrings("messages", out.channel.?[0..out.channel_len]);
    try std.testing.expectEqualStrings("outside", out.payload.?[0..out.payload_len]);

    try std.testing.expectEqual(zova_status.OK, zova_database_begin_immediate(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.OK, zova_database_notify(&.{
        .db = db,
        .channel = "messages",
        .payload = "committed",
        .payload_len = "committed".len,
    }));
    try std.testing.expectEqual(zova_status.OK, zova_subscription_try_receive(&.{
        .subscription = subscription,
        .out_notification = &out,
        .out_has_notification = &has_notification,
    }));
    try std.testing.expectEqual(@as(u8, 0), has_notification);
    try std.testing.expectEqual(zova_status.OK, zova_database_commit(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.OK, zova_subscription_try_receive(&.{
        .subscription = subscription,
        .out_notification = &out,
        .out_has_notification = &has_notification,
    }));
    try std.testing.expectEqual(@as(u8, 1), has_notification);
    try std.testing.expectEqualStrings("committed", out.payload.?[0..out.payload_len]);

    try std.testing.expectEqual(zova_status.OK, zova_database_begin_immediate(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.OK, zova_database_notify(&.{
        .db = db,
        .channel = "messages",
        .payload = "rolled-back",
        .payload_len = "rolled-back".len,
    }));
    try std.testing.expectEqual(zova_status.OK, zova_database_rollback(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.OK, zova_subscription_try_receive(&.{
        .subscription = subscription,
        .out_notification = &out,
        .out_has_notification = &has_notification,
    }));
    try std.testing.expectEqual(@as(u8, 0), has_notification);

    var statement: ?*zova_statement = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_prepare(&.{
        .db = db,
        .sql = "select zova_notify('messages', 'from-sql')",
        .out_statement = &statement,
    }));
    var step_result: zova_step_result = undefined;
    try std.testing.expectEqual(zova_status.OK, zova_statement_step(&.{ .statement = statement, .out_result = &step_result }));
    try std.testing.expectEqual(zova_step_result.ROW, step_result);
    try std.testing.expectEqual(zova_status.OK, zova_statement_finalize(statement));
    try std.testing.expectEqual(zova_status.OK, zova_subscription_try_receive(&.{
        .subscription = subscription,
        .out_notification = &out,
        .out_has_notification = &has_notification,
    }));
    try std.testing.expectEqual(@as(u8, 1), has_notification);
    try std.testing.expectEqualStrings("from-sql", out.payload.?[0..out.payload_len]);

    try std.testing.expectEqual(zova_status.SQLITE_ERROR, zova_database_exec(&.{
        .db = db,
        .sql = "select zova_notify('_zova_private', 'payload')",
    }));
    try std.testing.expectEqual(zova_status.SQLITE_ERROR, zova_database_exec(&.{
        .db = db,
        .sql = "select zova_notify('messages', cast(x'ff' as text))",
    }));
    try std.testing.expectEqual(zova_status.OK, zova_subscription_try_receive(&.{
        .subscription = subscription,
        .out_notification = &out,
        .out_has_notification = &has_notification,
    }));
    try std.testing.expectEqual(@as(u8, 0), has_notification);

    try std.testing.expectEqual(zova_status.OK, zova_subscription_close(subscription));
    try std.testing.expectEqual(zova_status.OK, zova_database_close(db));
}

test "c abi in-memory notifications follow transaction boundaries and close ordering" {
    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create_memory(&.{
        .out_db = &db,
        .out_error_message = null,
    }));

    var subscription: ?*zova_subscription = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_listen(&.{
        .db = db,
        .channel = "messages",
        .out_subscription = &subscription,
    }));

    var out = emptyNotification();
    defer zova_notification_free(&out);
    var has_notification: u8 = 0;

    try std.testing.expectEqual(zova_status.OK, zova_database_begin_immediate(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.OK, zova_database_notify(&.{
        .db = db,
        .channel = "messages",
        .payload = "committed",
        .payload_len = "committed".len,
    }));
    try std.testing.expectEqual(zova_status.OK, zova_subscription_try_receive(&.{
        .subscription = subscription,
        .out_notification = &out,
        .out_has_notification = &has_notification,
    }));
    try std.testing.expectEqual(@as(u8, 0), has_notification);
    try std.testing.expectEqual(zova_status.OK, zova_database_commit(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.OK, zova_subscription_try_receive(&.{
        .subscription = subscription,
        .out_notification = &out,
        .out_has_notification = &has_notification,
    }));
    try std.testing.expectEqual(@as(u8, 1), has_notification);
    try std.testing.expectEqualStrings("committed", out.payload.?[0..out.payload_len]);
    try std.testing.expectEqual(@as(u64, 1), out.sequence);
    try std.testing.expectEqual(@as(u64, 0), out.dropped_before);

    try std.testing.expectEqual(zova_status.MISUSE, zova_database_close(db));
    try std.testing.expectEqual(zova_status.OK, zova_database_notify(&.{
        .db = db,
        .channel = "messages",
        .payload = "after-rejected-close",
        .payload_len = "after-rejected-close".len,
    }));
    try std.testing.expectEqual(zova_status.OK, zova_subscription_try_receive(&.{
        .subscription = subscription,
        .out_notification = &out,
        .out_has_notification = &has_notification,
    }));
    try std.testing.expectEqual(@as(u8, 1), has_notification);
    try std.testing.expectEqualStrings("after-rejected-close", out.payload.?[0..out.payload_len]);

    try std.testing.expectEqual(zova_status.OK, zova_subscription_close(subscription));
    try std.testing.expectEqual(zova_status.OK, zova_database_close(db));
}

test "c abi in-memory kv failure discards state and pending notifications" {
    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create_memory(&.{
        .out_db = &db,
        .out_error_message = null,
    }));

    var subscription: ?*zova_subscription = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_listen(&.{
        .db = db,
        .channel = "cache:search-results",
        .out_subscription = &subscription,
    }));

    var out = emptyNotification();
    defer zova_notification_free(&out);
    var has_notification: u8 = 0;

    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{
        .db = db,
        .sql = "insert into _zova_kv(namespace, key, value) values (cast('search-results' as blob), cast('stable' as blob), cast('kept' as blob))",
    }));

    try std.testing.expectEqual(zova_status.OK, zova_database_begin_immediate(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.OK, zova_database_notify(&.{
        .db = db,
        .channel = "cache:search-results",
        .payload = "generation:1",
        .payload_len = "generation:1".len,
    }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{
        .db = db,
        .sql = "create trigger zova_kv_fail before insert on _zova_kv when new.value = cast('boom' as blob) begin select raise(abort,'injected kv failure'); end",
    }));
    try std.testing.expectEqual(zova_status.CONSTRAINT, zova_database_exec(&.{
        .db = db,
        .sql = "insert into _zova_kv(namespace, key, value) values (cast('search-results' as blob), cast('boom' as blob), cast('boom' as blob))",
    }));
    try std.testing.expectEqual(zova_status.OK, zova_database_rollback(&.{ .db = db }));

    try std.testing.expectEqual(zova_status.OK, zova_subscription_try_receive(&.{
        .subscription = subscription,
        .out_notification = &out,
        .out_has_notification = &has_notification,
    }));
    try std.testing.expectEqual(@as(u8, 0), has_notification);

    var statement: ?*zova_statement = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_prepare(&.{
        .db = db,
        .sql = "select count(*) from _zova_kv where namespace = cast('search-results' as blob)",
        .out_statement = &statement,
    }));
    var step_result: zova_step_result = undefined;
    try std.testing.expectEqual(zova_status.OK, zova_statement_step(&.{ .statement = statement, .out_result = &step_result }));
    try std.testing.expectEqual(zova_step_result.ROW, step_result);
    var kv_count: i64 = 0;
    try std.testing.expectEqual(zova_status.OK, zova_statement_column_int64(&.{
        .statement = statement,
        .index = 0,
        .out_value = &kv_count,
    }));
    try std.testing.expectEqual(@as(i64, 1), kv_count);
    try std.testing.expectEqual(zova_status.OK, zova_statement_finalize(statement));

    try std.testing.expectEqual(zova_status.OK, zova_subscription_close(subscription));
    try std.testing.expectEqual(zova_status.OK, zova_database_close(db));
}

fn testingKvPut(db: ?*zova_database, key: []const u8) zova_status {
    return zova_kv_put(&.{
        .db = db,
        .ns = .{ .data = "errors".ptr, .len = "errors".len },
        .key = .{ .data = key.ptr, .len = key.len },
        .value = .{ .data = "value".ptr, .len = "value".len },
    });
}

fn expectLastError(db: ?*zova_database, expected: []const u8) !void {
    try std.testing.expectEqualStrings(expected, std.mem.span(zova_database_last_error_message(db)));
}

test "c abi reports a failed write's sqlite message after its cleanup rolls back" {
    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create_memory(&.{ .out_db = &db, .out_error_message = null }));
    defer _ = zova_database_close(db);
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{
        .db = db,
        .sql = "create trigger kv_abort before insert on _zova_kv when new.key = cast('abort' as blob) begin select raise(abort, 'kv write refused'); end",
    }));

    // The write's own transaction: the cleanup ROLLBACK succeeds, which
    // resets SQLite's message to "not an error" (#285).
    try std.testing.expectEqual(zova_status.CONSTRAINT, testingKvPut(db, "abort"));
    try expectLastError(db, "kv write refused");

    // Inside a caller transaction the cleanup is ROLLBACK TO a savepoint.
    try std.testing.expectEqual(zova_status.OK, zova_database_begin_immediate(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.CONSTRAINT, testingKvPut(db, "abort"));
    try expectLastError(db, "kv write refused");
    try std.testing.expectEqual(zova_status.OK, zova_database_rollback(&.{ .db = db }));
}

test "c abi reports a failed write's sqlite message after sqlite ended the transaction" {
    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create_memory(&.{ .out_db = &db, .out_error_message = null }));
    defer _ = zova_database_close(db);
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{
        .db = db,
        .sql = "create trigger kv_rollback before insert on _zova_kv when new.key = cast('rollback' as blob) begin select raise(rollback, 'kv transaction ended'); end",
    }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{
        .db = db,
        .sql = "create trigger chunk_rollback before insert on _zova_chunks begin select raise(rollback, 'chunk transaction ended'); end",
    }));

    // SQLite ends the transaction itself, so the cleanup ROLLBACK fails with
    // "cannot rollback - no transaction is active" (#285).
    try std.testing.expectEqual(zova_status.CONSTRAINT, testingKvPut(db, "rollback"));
    try expectLastError(db, "kv transaction ended");

    // Inside a caller transaction the failing cleanup is ROLLBACK TO.
    try std.testing.expectEqual(zova_status.OK, zova_database_begin_immediate(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.CONSTRAINT, testingKvPut(db, "rollback"));
    try expectLastError(db, "kv transaction ended");

    // The object path of the browser failure in #281.
    var id: zova_object_id = undefined;
    try std.testing.expectEqual(zova_status.CONSTRAINT, zova_object_put(&.{ .db = db, .data = "object".ptr, .len = "object".len, .out_id = &id }));
    try expectLastError(db, "chunk transaction ended");

    // A later failure reports its own message, not the saved one.
    try std.testing.expectEqual(zova_status.SQLITE_ERROR, zova_database_exec(&.{ .db = db, .sql = "select * from missing_table" }));
    try expectLastError(db, "no such table: missing_table");
}

test "c abi keeps a truncated last error when copying it cannot allocate" {
    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create_memory(&.{ .out_db = &db, .out_error_message = null }));
    defer _ = zova_database_close(db);
    const handle = databaseHandleRaw(db).?;

    setLastErrorCopy(handle, "write failed", null);
    try expectLastError(db, "write failed");

    // 257 bytes, with a two-byte 'é' across the 256-byte buffer's end: the
    // truncated message keeps only whole UTF-8 sequences.
    var long: [257]u8 = undefined;
    long[0] = 'x';
    for (0..128) |index| @memcpy(long[1 + index * 2 ..][0..2], "\u{e9}");
    setLastErrorCopy(handle, &long, null);
    const kept = std.mem.span(zova_database_last_error_message(db));
    try std.testing.expectEqual(@as(usize, 255), kept.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(kept));

    // A later allocated message replaces the fallback without freeing it.
    try std.testing.expectEqual(zova_status.SQLITE_ERROR, zova_database_exec(&.{ .db = db, .sql = "select * from missing_table" }));
    try expectLastError(db, "no such table: missing_table");
}

test "c abi fresh builder loads predeclared tables fts graph payloads and vectors atomically" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/fresh-builder.zova", .{tmp.sub_path[0..]}, 0);
    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&.{ .path = path, .out_db = &db, .out_error_message = null }));
    defer _ = zova_database_close(db);
    const handle = databaseHandleRaw(db).?;
    try handle.db.exec("pragma cache_size=-4096");

    try std.testing.expectEqual(zova_status.OK, zova_database_begin(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{
        .db = db,
        .sql = "create table records(id integer primary key,body text not null); create index records_body_idx on records(body); create virtual table records_fts using fts5(body); create table topology_refs(node_key integer not null,edge_key integer not null); create virtual table topology_fts using fts5(node_key unindexed,body)",
    }));
    try std.testing.expectEqual(zova_status.OK, zova_vector_collection_create(&.{
        .db = db,
        .name = "embedding",
        .options = .{ .dimensions = 2, .metric = 0, .element_type = 2 },
    }));

    var build: ?*zova_fresh_build = null;
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_begin(&.{ .db = db, .out_build = &build }));
    defer zova_fresh_build_destroy(build);
    {
        var cache_size = try handle.db.prepare("pragma cache_size");
        defer cache_size.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try cache_size.step());
        try std.testing.expectEqual(@as(i64, -4096), cache_size.columnInt64(0));
    }
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_exec(&.{ .db = db, .sql = "select 1" }));

    const columns = [_]?[*:0]const u8{ "id", "body" };
    const values = [_]zova_fresh_value{
        .{ .value_type = 1, .int64_value = 1, .float64_value = 0, .bytes = null, .bytes_len = 0 },
        .{ .value_type = 3, .int64_value = 0, .float64_value = 0, .bytes = "first", .bytes_len = 5 },
        .{ .value_type = 1, .int64_value = 2, .float64_value = 0, .bytes = null, .bytes_len = 0 },
        .{ .value_type = 3, .int64_value = 0, .float64_value = 0, .bytes = "second", .bytes_len = 6 },
    };
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_table_rows(&.{
        .build = build,
        .table_name = "records",
        .column_names = &columns,
        .column_count = columns.len,
        .values = &values,
        .row_count = 2,
    }));
    const fts_columns = [_]?[*:0]const u8{"body"};
    const fts_values = [_]zova_fresh_value{
        .{ .value_type = 3, .int64_value = 0, .float64_value = 0, .bytes = "first", .bytes_len = 5 },
        .{ .value_type = 3, .int64_value = 0, .float64_value = 0, .bytes = "second", .bytes_len = 6 },
    };
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_fts_rows(&.{
        .build = build,
        .table_name = "records_fts",
        .column_names = &fts_columns,
        .column_count = 1,
        .values = &fts_values,
        .row_count = 2,
    }));

    const nodes = [_]zova_graph_fresh_node_input{
        .{ .node_id = "a", .kind = "node", .target_type = 0, .target_namespace = null, .target_ref = null },
        .{ .node_id = "b", .kind = "node", .target_type = 0, .target_namespace = null, .target_ref = null },
    };
    const payload = [_]u8{ 1, 2, 3, 4 };
    const edges = [_]zova_graph_fresh_edge_payload_input{
        .{ .from_node_ordinal = 0, .edge_type = "links", .to_node_ordinal = 1, .payload = &payload, .payload_len = payload.len },
    };
    var provisional_node_keys = [_]i64{ -1, -1 };
    var provisional_edge_keys = [_]i64{-1};
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_graph(&.{
        .build = build,
        .graph_name = "app",
        .nodes = &nodes,
        .nodes_len = nodes.len,
        .edges = &edges,
        .edges_len = edges.len,
        .out_node_keys = &provisional_node_keys,
        .out_node_keys_capacity = provisional_node_keys.len,
        .out_edge_keys = &provisional_edge_keys,
        .out_edge_keys_capacity = provisional_edge_keys.len,
    }));
    try std.testing.expectEqualSlices(i64, &.{ 1, 2 }, &provisional_node_keys);
    try std.testing.expectEqualSlices(i64, &.{1}, &provisional_edge_keys);
    const topology_columns = [_]?[*:0]const u8{ "node_key", "edge_key" };
    const topology_values = [_]zova_fresh_value{
        .{ .value_type = 1, .int64_value = provisional_node_keys[1], .float64_value = 0, .bytes = null, .bytes_len = 0 },
        .{ .value_type = 1, .int64_value = provisional_edge_keys[0], .float64_value = 0, .bytes = null, .bytes_len = 0 },
    };
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_table_rows(&.{
        .build = build,
        .table_name = "topology_refs",
        .column_names = &topology_columns,
        .column_count = topology_columns.len,
        .values = &topology_values,
        .row_count = 1,
    }));
    const topology_fts_columns = [_]?[*:0]const u8{ "node_key", "body" };
    const topology_fts_values = [_]zova_fresh_value{
        .{ .value_type = 1, .int64_value = provisional_node_keys[0], .float64_value = 0, .bytes = null, .bytes_len = 0 },
        .{ .value_type = 3, .int64_value = 0, .float64_value = 0, .bytes = "linked", .bytes_len = 6 },
    };
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_fts_rows(&.{
        .build = build,
        .table_name = "topology_fts",
        .column_names = &topology_fts_columns,
        .column_count = topology_fts_columns.len,
        .values = &topology_fts_values,
        .row_count = 1,
    }));
    const vector_values = [_]i8{ 3, 4 };
    var vector_id_buffer: [32]u8 = undefined;
    const vector_id = try std.fmt.bufPrintSentinel(&vector_id_buffer, "edge:{d}", .{provisional_edge_keys[0]}, 0);
    const vectors = [_]zova_vector_input{.{
        .id = vector_id,
        .values = .{ .element_type = 2, .f32_values = null, .f16_values = null, .i8_values = &vector_values, .values_len = vector_values.len },
    }};
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_vectors(&.{ .build = build, .collection_name = "embedding", .vectors = &vectors, .vectors_len = 1 }));

    var node_keys = [_]i64{ 91, 92 };
    var edge_keys = [_]i64{93};
    var profile: zova_fresh_build_profile = .{};
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_finish(&.{
        .build = build,
        .out_node_keys = &node_keys,
        .out_node_keys_capacity = node_keys.len,
        .out_edge_keys = &edge_keys,
        .out_edge_keys_capacity = edge_keys.len,
        .out_profile = &profile,
    }));
    try std.testing.expectEqualSlices(i64, &.{ 1, 2 }, &node_keys);
    try std.testing.expectEqualSlices(i64, &.{1}, &edge_keys);
    try std.testing.expectEqual(@as(u64, 3), profile.table_rows);
    try std.testing.expectEqual(@as(u64, 3), profile.fts_rows);
    try std.testing.expectEqual(@as(u64, 1), profile.vector_rows);
    try std.testing.expectEqual(@as(u64, 4), profile.payload_bytes);
    try std.testing.expect(freshBuildCacheDiagnostics(build).?.cache_restore_ms > 0);

    {
        var cache_size = try handle.db.prepare("pragma cache_size");
        defer cache_size.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try cache_size.step());
        try std.testing.expectEqual(@as(i64, -4096), cache_size.columnInt64(0));
    }
    {
        var rows = try handle.db.prepare("select count(*) from records");
        defer rows.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try rows.step());
        try std.testing.expectEqual(@as(i64, 2), rows.columnInt64(0));
        var index = try handle.db.prepare("select count(*) from sqlite_schema where name='records_body_idx'");
        defer index.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try index.step());
        try std.testing.expectEqual(@as(i64, 1), index.columnInt64(0));
        var refs = try handle.db.prepare("select node_key,edge_key from topology_refs");
        defer refs.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try refs.step());
        try std.testing.expectEqual(provisional_node_keys[1], refs.columnInt64(0));
        try std.testing.expectEqual(provisional_edge_keys[0], refs.columnInt64(1));
        var fts = try handle.db.prepare("select node_key from topology_fts where topology_fts match 'linked'");
        defer fts.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try fts.step());
        try std.testing.expectEqual(provisional_node_keys[0], fts.columnInt64(0));
    }
    var stored_vector: zova_vector = .{ .id = null, .id_len = 0, .element_type = 0, .f32_values = null, .f16_values = null, .i8_values = null, .values_len = 0 };
    defer zova_vector_free(&stored_vector);
    try std.testing.expectEqual(zova_status.OK, zova_vector_get(&.{ .db = db, .collection_name = "embedding", .vector_id = vector_id, .out_vector = &stored_vector }));

    var payload_results: zova_graph_edge_payload_results = .{ .items = null, .len = 0 };
    defer zova_graph_edge_payload_results_free(&payload_results);
    try std.testing.expectEqual(zova_status.OK, zova_graph_edge_payload_get_many(&.{
        .db = db,
        .graph_name = "app",
        .edge_keys = &edge_keys,
        .key_count = 1,
        .out_results = &payload_results,
    }));
    try std.testing.expectEqualSlices(u8, &payload, payload_results.items.?[0].payload.?[0..payload.len]);
    const replacement_payload = [_]u8{9};
    const replacements = [_]zova_graph_edge_payload_replacement{.{ .edge_key = edge_keys[0], .payload = &replacement_payload, .payload_len = 1 }};
    try std.testing.expectEqual(zova_status.OK, zova_graph_edge_payload_replace_many(&.{
        .db = db,
        .graph_name = "app",
        .replacements = &replacements,
        .replacement_count = 1,
    }));
    zova_graph_edge_payload_results_free(&payload_results);
    try std.testing.expectEqual(zova_status.OK, zova_graph_edge_payload_get_many(&.{
        .db = db,
        .graph_name = "app",
        .edge_keys = &edge_keys,
        .key_count = 1,
        .out_results = &payload_results,
    }));
    try std.testing.expectEqualSlices(u8, &replacement_payload, payload_results.items.?[0].payload.?[0..1]);

    try std.testing.expectEqual(zova_status.OK, zova_database_rollback(&.{ .db = db }));
    {
        var schema = try handle.db.prepare("select count(*) from sqlite_schema where name='records'");
        defer schema.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try schema.step());
        try std.testing.expectEqual(@as(i64, 0), schema.columnInt64(0));
    }

    {
        var capacity_build: ?*zova_fresh_build = null;
        try std.testing.expectEqual(zova_status.OK, zova_fresh_build_begin(&.{ .db = db, .out_build = &capacity_build }));
        defer zova_fresh_build_destroy(capacity_build);
        var capacity_node_keys = [_]i64{ 31, 32 };
        var capacity_edge_keys = [_]i64{33};
        try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_fresh_build_graph(&.{
            .build = capacity_build,
            .graph_name = "capacity-rejected",
            .nodes = &nodes,
            .nodes_len = nodes.len,
            .edges = &edges,
            .edges_len = edges.len,
            .out_node_keys = &capacity_node_keys,
            .out_node_keys_capacity = 1,
            .out_edge_keys = &capacity_edge_keys,
            .out_edge_keys_capacity = capacity_edge_keys.len,
        }));
        try std.testing.expectEqualSlices(i64, &.{ 31, 32 }, &capacity_node_keys);
        try std.testing.expectEqualSlices(i64, &.{33}, &capacity_edge_keys);
        try std.testing.expect(!(try handle.db.hasGraph("capacity-rejected")));
    }

    {
        var aborted_build: ?*zova_fresh_build = null;
        try std.testing.expectEqual(zova_status.OK, zova_fresh_build_begin(&.{ .db = db, .out_build = &aborted_build }));
        defer zova_fresh_build_destroy(aborted_build);
        var aborted_node_keys = [_]i64{ -1, -1 };
        var aborted_edge_keys = [_]i64{-1};
        try std.testing.expectEqual(zova_status.OK, zova_fresh_build_graph(&.{
            .build = aborted_build,
            .graph_name = "aborted",
            .nodes = &nodes,
            .nodes_len = nodes.len,
            .edges = &edges,
            .edges_len = edges.len,
            .out_node_keys = &aborted_node_keys,
            .out_node_keys_capacity = aborted_node_keys.len,
            .out_edge_keys = &aborted_edge_keys,
            .out_edge_keys_capacity = aborted_edge_keys.len,
        }));
        try std.testing.expectEqualSlices(i64, &.{ 1, 2 }, &aborted_node_keys);
        try std.testing.expectEqualSlices(i64, &.{1}, &aborted_edge_keys);
        try std.testing.expectEqual(zova_status.OK, zova_fresh_build_abort(aborted_build));
        try std.testing.expect(!(try handle.db.hasGraph("aborted")));
        var cache_size = try handle.db.prepare("pragma cache_size");
        defer cache_size.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try cache_size.step());
        try std.testing.expectEqual(@as(i64, -4096), cache_size.columnInt64(0));
    }

    var rejected_build: ?*zova_fresh_build = null;
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_begin(&.{ .db = db, .out_build = &rejected_build }));
    defer zova_fresh_build_destroy(rejected_build);
    var unchanged_node_keys = [_]i64{ 71, 72 };
    var unchanged_edge_keys = [_]i64{73};
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_graph(&.{
        .build = rejected_build,
        .graph_name = "rejected",
        .nodes = &nodes,
        .nodes_len = nodes.len,
        .edges = &edges,
        .edges_len = edges.len,
        .out_node_keys = &unchanged_node_keys,
        .out_node_keys_capacity = unchanged_node_keys.len,
        .out_edge_keys = &unchanged_edge_keys,
        .out_edge_keys_capacity = unchanged_edge_keys.len,
    }));
    try std.testing.expectEqualSlices(i64, &.{ 1, 2 }, &unchanged_node_keys);
    try std.testing.expectEqualSlices(i64, &.{1}, &unchanged_edge_keys);
    var finish_node_keys = [_]i64{ 71, 72 };
    var finish_edge_keys = [_]i64{73};
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_fresh_build_finish(&.{
        .build = rejected_build,
        .out_node_keys = &finish_node_keys,
        .out_node_keys_capacity = 0,
        .out_edge_keys = &finish_edge_keys,
        .out_edge_keys_capacity = 0,
        .out_profile = null,
    }));
    try std.testing.expectEqualSlices(i64, &.{ 71, 72 }, &finish_node_keys);
    try std.testing.expectEqualSlices(i64, &.{73}, &finish_edge_keys);
    try std.testing.expect(!(try handle.db.hasGraph("rejected")));
    {
        var cache_size = try handle.db.prepare("pragma cache_size");
        defer cache_size.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try cache_size.step());
        try std.testing.expectEqual(@as(i64, -4096), cache_size.columnInt64(0));
    }

    var finish_only_build: ?*zova_fresh_build = null;
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_begin(&.{ .db = db, .out_build = &finish_only_build }));
    defer zova_fresh_build_destroy(finish_only_build);
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_graph(&.{
        .build = finish_only_build,
        .graph_name = "finish-only",
        .nodes = &nodes,
        .nodes_len = nodes.len,
        .edges = &edges,
        .edges_len = edges.len,
        .out_node_keys = null,
        .out_node_keys_capacity = 0,
        .out_edge_keys = null,
        .out_edge_keys_capacity = 0,
    }));
    var finish_only_node_keys = [_]i64{ -1, -1 };
    var finish_only_edge_keys = [_]i64{-1};
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_finish(&.{
        .build = finish_only_build,
        .out_node_keys = &finish_only_node_keys,
        .out_node_keys_capacity = finish_only_node_keys.len,
        .out_edge_keys = &finish_only_edge_keys,
        .out_edge_keys_capacity = finish_only_edge_keys.len,
        .out_profile = null,
    }));
    try std.testing.expectEqualSlices(i64, &.{ 1, 2 }, &finish_only_node_keys);
    try std.testing.expectEqualSlices(i64, &.{1}, &finish_only_edge_keys);
}

test "c abi fresh builder reuses enforced foreign-key validation evidence" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/fresh-builder-validation-evidence.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&.{
        .path = db_path,
        .out_db = &db,
        .out_error_message = null,
    }));
    defer _ = zova_database_close(db);

    var build: ?*zova_fresh_build = null;
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_begin(&.{ .db = db, .out_build = &build }));
    defer zova_fresh_build_destroy(build);
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_finish(&.{
        .build = build,
        .out_node_keys = null,
        .out_node_keys_capacity = 0,
        .out_edge_keys = null,
        .out_edge_keys_capacity = 0,
        .out_profile = null,
    }));

    const diagnostics = freshBuildCacheDiagnostics(build).?;
    try std.testing.expect(diagnostics.baseline_foreign_key_check_ran);
    try std.testing.expect(diagnostics.validation_fast_path);
    try std.testing.expect(!diagnostics.foreign_key_check_ran);
    try std.testing.expect(!diagnostics.deferred_foreign_keys_pending);
}

test "c abi fresh builder retains full validation for unresolved deferred foreign keys" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/fresh-builder-deferred-foreign-key.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&.{
        .path = db_path,
        .out_db = &db,
        .out_error_message = null,
    }));
    defer _ = zova_database_close(db);

    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{
        .db = db,
        .sql =
        \\create table parents(id integer primary key);
        \\create table children(
        \\  parent_id integer references parents(id) deferrable initially deferred
        \\);
        ,
    }));
    var build: ?*zova_fresh_build = null;
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_begin(&.{ .db = db, .out_build = &build }));
    defer zova_fresh_build_destroy(build);
    const columns = [_]?[*:0]const u8{"parent_id"};
    const values = [_]zova_fresh_value{.{
        .value_type = 1,
        .int64_value = 42,
        .float64_value = 0,
        .bytes = null,
        .bytes_len = 0,
    }};
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_table_rows(&.{
        .build = build,
        .table_name = "children",
        .column_names = &columns,
        .column_count = columns.len,
        .values = &values,
        .row_count = 1,
    }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_fresh_build_finish(&.{
        .build = build,
        .out_node_keys = null,
        .out_node_keys_capacity = 0,
        .out_edge_keys = null,
        .out_edge_keys_capacity = 0,
        .out_profile = null,
    }));

    const diagnostics = freshBuildCacheDiagnostics(build).?;
    try std.testing.expect(!diagnostics.validation_fast_path);
    try std.testing.expect(diagnostics.foreign_key_check_ran);
    try std.testing.expect(diagnostics.deferred_foreign_keys_pending);
    const handle = databaseHandleRaw(db).?;
    var children = try handle.db.prepare("select count(*) from children");
    defer children.deinit();
    try std.testing.expectEqual(sqlite.Step.row, try children.step());
    try std.testing.expectEqual(@as(i64, 0), children.columnInt64(0));
}

test "c abi manages bundled extension lifecycle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/c-api-extension-lifecycle.zova", .{tmp.sub_path[0..]}, 0);

    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_extension_install(null));

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&.{
        .path = db_path,
        .out_db = &db,
        .out_error_message = null,
    }));
    defer _ = zova_database_close(db);

    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_extension_list(&.{
        .db = db,
        .out_list = null,
    }));
    try std.testing.expectEqual(zova_status.EXTENSION_NOT_FOUND, zova_database_extension_install(&.{
        .db = db,
        .name = "missing_ext",
    }));
    try std.testing.expectEqual(zova_status.EXTENSION_INVALID, zova_database_extension_install(&.{
        .db = db,
        .name = "bad name",
    }));

    try std.testing.expectEqual(zova_status.OK, zova_database_extension_install(&.{
        .db = db,
        .name = "trgm",
    }));
    try std.testing.expectEqual(zova_status.EXTENSION_EXISTS, zova_database_extension_install(&.{
        .db = db,
        .name = "trgm",
    }));

    var info = emptyExtensionInfo();
    defer zova_extension_info_free(&info);
    try std.testing.expectEqual(zova_status.OK, zova_database_extension_info(&.{
        .db = db,
        .name = "trgm",
        .out_info = &info,
    }));
    try std.testing.expectEqualStrings("trgm", info.name.?[0..info.name_len]);
    try std.testing.expectEqualStrings("0.1.0", info.version.?[0..info.version_len]);
    try std.testing.expectEqualStrings("_zova_ext_trgm_", info.storage_prefix.?[0..info.storage_prefix_len]);
    try std.testing.expectEqualStrings("2.0.0", info.zova_abi_min.?[0..info.zova_abi_min_len]);
    try std.testing.expectEqualStrings("sql,trgm", info.capabilities.?[0..info.capabilities_len]);
    try std.testing.expectEqual(@as(u8, 1), info.required);

    try std.testing.expectEqual(zova_status.OK, zova_database_extension_check(&.{
        .db = db,
        .name = "trgm",
    }));
    try std.testing.expectEqual(zova_status.OK, zova_database_extension_check_all(&.{ .db = db }));

    var list = emptyExtensionList();
    defer zova_extension_list_free(&list);
    try std.testing.expectEqual(zova_status.OK, zova_database_extension_list(&.{
        .db = db,
        .out_list = &list,
    }));
    try std.testing.expectEqual(@as(usize, 1), list.len);
    try std.testing.expectEqualStrings("trgm", list.items.?[0].name.?[0..list.items.?[0].name_len]);

    try std.testing.expectEqual(zova_status.OK, zova_database_extension_drop(&.{
        .db = db,
        .name = "trgm",
    }));
    try std.testing.expectEqual(zova_status.EXTENSION_NOT_FOUND, zova_database_extension_info(&.{
        .db = db,
        .name = "trgm",
        .out_info = &info,
    }));
    try std.testing.expectEqual(zova_status.EXTENSION_NOT_FOUND, zova_database_extension_check(&.{
        .db = db,
        .name = "trgm",
    }));

    zova_extension_info_free(null);
    zova_extension_list_free(null);
}

const linked_plugin: c_api_internal.zova_plugin_descriptor_v1 = .{
    .struct_size = @sizeOf(c_api_internal.zova_plugin_descriptor_v1),
    .abi_version = 1,
    .name = "linked_test",
    .version = "1.0.0",
    .storage_prefix = "_zova_ext_linked_test_",
    .zova_abi_min = "2.0.0",
};

test "c api opens with plugin descriptors linked into the process" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/linked.zova", .{tmp.sub_path[0..]}, 0);
    const plugins = [_]?*const c_api_internal.zova_plugin_descriptor_v1{&linked_plugin};
    var handle: ?*zova_database = null;
    var req: c_api_internal.zova_database_open_plugins_request = .{
        .path = path.ptr,
        .flags = 0,
        .busy_timeout_ms = 0,
        .extension_bundle_paths = null,
        .extension_bundle_count = 0,
        .trust_store_path = null,
        .plugins = &plugins,
        .plugin_count = plugins.len,
        .out_db = &handle,
        .out_error_message = null,
    };
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_create_with_plugins(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_open_with_plugins(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_open_for_extension_upgrade_with_plugins(null));
    const missing = [_]?*const c_api_internal.zova_plugin_descriptor_v1{null};
    req.plugins = &missing;
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_create_with_plugins(&req));
    req.plugins = null;
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_create_with_plugins(&req));
    try std.testing.expect(handle == null);
    req.plugins = &plugins;

    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_create_with_plugins(&req));
    try std.testing.expectEqual(zova_status.OK, zova_database_extension_install(&.{ .db = handle, .name = "linked_test" }));
    try std.testing.expectEqual(zova_status.OK, zova_database_close(handle));
    handle = null;

    // An installed extension is required at open, so the bundled registry alone refuses.
    try std.testing.expectEqual(zova_status.EXTENSION_UNAVAILABLE, zova_database_open(&.{ .path = path.ptr, .out_db = &handle, .out_error_message = null }));
    try std.testing.expect(handle == null);

    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_open_with_plugins(&req));
    var info = emptyExtensionInfo();
    defer zova_extension_info_free(&info);
    try std.testing.expectEqual(zova_status.OK, zova_database_extension_info(&.{ .db = handle, .name = "linked_test", .out_info = &info }));
    try std.testing.expectEqual(zova_status.OK, zova_database_close(handle));
    handle = null;

    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_open_for_extension_upgrade_with_plugins(&req));
    try std.testing.expectEqual(zova_status.OK, zova_database_close(handle));
    handle = null;

    // Without plugins or bundles the call is the ordinary open.
    req.plugin_count = 0;
    try std.testing.expectEqual(zova_status.EXTENSION_UNAVAILABLE, c_api_internal.zova_database_open_with_plugins(&req));
}

test "c api migrates a database with a non-bundled extension only when its code is supplied" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var src_buf: [std.fs.max_path_bytes]u8 = undefined;
    const src = try std.fmt.bufPrintSentinel(&src_buf, ".zig-cache/tmp/{s}/linked-src.zova", .{tmp.sub_path[0..]}, 0);
    const io = std.Io.Threaded.global_single_threaded.io();
    {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "tests/fixtures/format-11.zova", std.testing.allocator, .limited(64 * 1024 * 1024));
        defer std.testing.allocator.free(bytes);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = src, .data = bytes });
    }
    const plugins = [_]?*const c_api_internal.zova_plugin_descriptor_v1{&linked_plugin};
    {
        // Install into the genuine format-11 file the way a 1.1.0 host would have.
        var set = try zova.DynamicExtensionSet.loadWithPlugins(std.testing.allocator, &.{}, .{}, &plugins);
        defer set.deinit();
        var raw = try sqlite.Database.open(src);
        defer raw.deinit();
        try @import("extension.zig").install(&raw, set.registry(), "linked_test", null);
    }
    var plain_buf: [std.fs.max_path_bytes]u8 = undefined;
    const plain = try std.fmt.bufPrintSentinel(&plain_buf, ".zig-cache/tmp/{s}/linked-plain.zova", .{tmp.sub_path[0..]}, 0);
    try std.testing.expectEqual(zova_status.EXTENSION_UNAVAILABLE, zova_database_migrate(&.{ .source_path = src, .destination_path = plain, .flags = 0, .out_error_message = null }));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, plain, .{}));

    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_migrate_with_extensions(null));
    var dst_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dst = try std.fmt.bufPrintSentinel(&dst_buf, ".zig-cache/tmp/{s}/linked-dst.zova", .{tmp.sub_path[0..]}, 0);
    var req: c_api_internal.zova_database_migrate_extensions_request = .{ .source_path = src, .destination_path = dst, .plugin_count = 1 };
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_migrate_with_extensions(&req));
    req.plugins = &plugins;
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_migrate_with_extensions(&req));

    var handle: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_open_with_plugins(&.{
        .path = dst.ptr,
        .flags = 0,
        .busy_timeout_ms = 0,
        .extension_bundle_paths = null,
        .extension_bundle_count = 0,
        .trust_store_path = null,
        .plugins = &plugins,
        .plugin_count = plugins.len,
        .out_db = &handle,
        .out_error_message = null,
    }));
    var info = emptyExtensionInfo();
    defer zova_extension_info_free(&info);
    try std.testing.expectEqual(zova_status.OK, zova_database_extension_info(&.{ .db = handle, .name = "linked_test", .out_info = &info }));
    try std.testing.expectEqual(zova_status.OK, zova_database_close(handle));
}

/// Records C progress events and optionally cancels at one event index.
const ProgressRecorder = struct {
    events: [512]c_api_internal.zova_progress = undefined,
    count: usize = 0,
    cancel_at: ?usize = null,

    fn callback(user_data: ?*anyopaque, progress: ?*const c_api_internal.zova_progress) callconv(.c) i32 {
        const self: *ProgressRecorder = @ptrCast(@alignCast(user_data.?));
        const index = self.count;
        if (index < self.events.len) self.events[index] = progress.?.*;
        self.count += 1;
        if (self.cancel_at) |cancel| if (cancel == index) return 1;
        return 0;
    }

    fn slice(self: *const ProgressRecorder) []const c_api_internal.zova_progress {
        return self.events[0..@min(self.count, self.events.len)];
    }

    fn countPhase(self: *const ProgressRecorder, phase: u32) usize {
        var n: usize = 0;
        for (self.slice()) |event| n += @intFromBool(event.phase == phase);
        return n;
    }

    /// Each phase/member/slot group keeps its total, never decreases, and ends at total.
    fn expectWellFormed(self: *const ProgressRecorder) !void {
        const events = self.slice();
        try std.testing.expect(events.len > 0);
        for (events, 0..) |event, index| {
            try std.testing.expect(event.phase <= c_api_internal.ZOVA_PROGRESS_PUBLISH);
            try std.testing.expect(event.member <= c_api_internal.ZOVA_PROGRESS_MEMBER_GRAPH_STORE);
            try std.testing.expect(event.done <= event.total);
            const next_same_group = index + 1 < events.len and events[index + 1].phase == event.phase and
                events[index + 1].member == event.member and events[index + 1].slot == event.slot;
            if (next_same_group) {
                try std.testing.expectEqual(event.total, events[index + 1].total);
                try std.testing.expect(events[index + 1].done >= event.done);
            } else {
                try std.testing.expectEqual(event.total, event.done);
            }
        }
    }
};

test "c api backup and compact report throttled progress and cancel with ZOVA_INTERRUPTED" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();
    var source_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = try std.fmt.bufPrintSentinel(&source_buffer, ".zig-cache/tmp/{s}/progress-src.zova", .{tmp.sub_path[0..]}, 0);
    var backup_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const backup_path = try std.fmt.bufPrintSentinel(&backup_buffer, ".zig-cache/tmp/{s}/progress-backup.zova", .{tmp.sub_path[0..]}, 0);
    var compact_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const compact_path = try std.fmt.bufPrintSentinel(&compact_buffer, ".zig-cache/tmp/{s}/progress-compact.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&.{ .path = source_path, .out_db = &db, .out_error_message = null }));
    defer _ = zova_database_close(db);
    {
        // 1000 KV entries make verify report far more items than the 101
        // whole-percent steps the bridge may forward.
        const raw = &databaseHandleRaw(db).?.db;
        var entries: [1000]@import("kv.zig").PutEntry = undefined;
        var keys: [1000][8]u8 = undefined;
        for (&entries, &keys, 0..) |*entry, *key, index| {
            std.mem.writeInt(u64, key, index, .big);
            entry.* = .{ .key = key, .value = "progress" };
        }
        try raw.kvPutMany("progress", &entries);
    }

    // Cancelling the first backup event leaves no destination and a usable handle.
    var cancelled: ProgressRecorder = .{ .cancel_at = 0 };
    try std.testing.expectEqual(zova_status.INTERRUPTED, c_api_internal.zova_database_backup_with_progress(&.{
        .db = db,
        .destination_path = backup_path,
        .progress = ProgressRecorder.callback,
        .progress_user_data = &cancelled,
    }));
    try std.testing.expectEqual(@as(usize, 1), cancelled.count);
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(zova_database_last_error_message(db)), "cancelled") != null);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, backup_path, .{}));

    var recorder: ProgressRecorder = .{};
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_backup_with_progress(&.{
        .db = db,
        .destination_path = backup_path,
        .progress = ProgressRecorder.callback,
        .progress_user_data = &recorder,
    }));
    try recorder.expectWellFormed();
    try std.testing.expectEqual(c_api_internal.ZOVA_PROGRESS_COPY, recorder.slice()[0].phase);
    try std.testing.expectEqual(c_api_internal.ZOVA_PROGRESS_MEMBER_MAIN, recorder.slice()[0].member);
    const verify_events = recorder.countPhase(c_api_internal.ZOVA_PROGRESS_VERIFY);
    try std.testing.expect(verify_events > 1);
    try std.testing.expect(verify_events <= 102);
    for (recorder.slice()) |event| if (event.phase == c_api_internal.ZOVA_PROGRESS_VERIFY) {
        try std.testing.expectEqual(c_api_internal.ZOVA_PROGRESS_MEMBER_NONE, event.member);
        try std.testing.expect(event.total >= 1000);
    };

    // Cancelling during verify removes the compacted copy.
    var cancel_verify: ProgressRecorder = .{ .cancel_at = 3 };
    try std.testing.expectEqual(zova_status.INTERRUPTED, c_api_internal.zova_database_compact_with_progress(&.{
        .db = db,
        .destination_path = compact_path,
        .progress = ProgressRecorder.callback,
        .progress_user_data = &cancel_verify,
    }));
    try std.testing.expectEqual(c_api_internal.ZOVA_PROGRESS_VERIFY, cancel_verify.slice()[3].phase);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, compact_path, .{}));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "select 1" }));

    // A null callback behaves like the plain call.
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_compact_with_progress(&.{
        .db = db,
        .destination_path = compact_path,
    }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_backup_with_progress(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_compact_with_progress(&.{
        .db = db,
        .destination_path = compact_path,
        .flags = 0xffff_ffff,
    }));
}

test "c api migrate reports progress and a cancelled migration leaves the source unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();
    var src_buf: [std.fs.max_path_bytes]u8 = undefined;
    const src = try std.fmt.bufPrintSentinel(&src_buf, ".zig-cache/tmp/{s}/progress-migrate-src.zova", .{tmp.sub_path[0..]}, 0);
    const fixture = try std.Io.Dir.cwd().readFileAlloc(io, "tests/fixtures/format-9.zova", std.testing.allocator, .limited(64 * 1024 * 1024));
    defer std.testing.allocator.free(fixture);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = src, .data = fixture });
    var dst_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dst = try std.fmt.bufPrintSentinel(&dst_buf, ".zig-cache/tmp/{s}/progress-migrate-dst.zova", .{tmp.sub_path[0..]}, 0);

    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_migrate_with_progress(null));

    var msg = zova_message{ .data = null, .len = 0 };
    defer zova_message_free(&msg);
    var cancelled: ProgressRecorder = .{ .cancel_at = 1 };
    try std.testing.expectEqual(zova_status.INTERRUPTED, c_api_internal.zova_database_migrate_with_progress(&.{
        .source_path = src,
        .destination_path = dst,
        .progress = ProgressRecorder.callback,
        .progress_user_data = &cancelled,
        .out_error_message = &msg,
    }));
    try std.testing.expect(std.mem.indexOf(u8, msg.data.?[0..msg.len], "cancelled") != null);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, dst, .{}));
    {
        const after = try std.Io.Dir.cwd().readFileAlloc(io, src, std.testing.allocator, .limited(64 * 1024 * 1024));
        defer std.testing.allocator.free(after);
        try std.testing.expectEqualSlices(u8, fixture, after);
    }

    var recorder: ProgressRecorder = .{};
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_migrate_with_progress(&.{
        .source_path = src,
        .destination_path = dst,
        .progress = ProgressRecorder.callback,
        .progress_user_data = &recorder,
        .out_error_message = &msg,
    }));
    try recorder.expectWellFormed();
    try std.testing.expect(recorder.countPhase(c_api_internal.ZOVA_PROGRESS_COPY) > 0);
    try std.testing.expect(recorder.countPhase(c_api_internal.ZOVA_PROGRESS_MIGRATE) > 0);
    try std.testing.expect(recorder.countPhase(c_api_internal.ZOVA_PROGRESS_VERIFY) > 0);
    const last = recorder.slice()[recorder.slice().len - 1];
    try std.testing.expectEqual(c_api_internal.ZOVA_PROGRESS_PUBLISH, last.phase);
    try std.testing.expectEqual(c_api_internal.ZOVA_PROGRESS_MEMBER_NONE, last.member);
    try std.testing.expectEqual(last.total, last.done);
}

test "c api reclaim releases free pages in bounded steps and reports each member" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/reclaim.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&.{ .path = db_path, .out_db = &db, .out_error_message = null }));
    defer _ = zova_database_close(db);
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "create table scratch(data blob); with recursive n(i) as (select 1 union all select i + 1 from n where i < 300) insert into scratch select zeroblob(4000) from n; drop table scratch" }));

    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_reclaim(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_reclaim(&.{ .db = db }));

    // A bounded call releases exactly max_pages; step_pages = 0 selects the default step.
    var bounded: c_api_internal.zova_reclaim_result = .{};
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_reclaim(&.{ .db = db, .max_pages = 100, .out_result = &bounded }));
    try std.testing.expectEqual(@as(usize, 1), bounded.member_count);
    const first = bounded.members[0];
    try std.testing.expectEqual(c_api_internal.ZOVA_PROGRESS_MEMBER_MAIN, first.member);
    try std.testing.expectEqual(c_api_internal.ZOVA_AUTO_VACUUM_INCREMENTAL, first.auto_vacuum);
    try std.testing.expectEqual(@as(u32, 4096), first.page_size);
    try std.testing.expectEqual(@as(u64, 100), first.pages_released);
    try std.testing.expect(first.free_pages_left > 0);

    var rest: c_api_internal.zova_reclaim_result = .{};
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_reclaim(&.{ .db = db, .step_pages = 64, .out_result = &rest }));
    try std.testing.expectEqual(first.free_pages_left, rest.members[0].pages_released);
    try std.testing.expectEqual(@as(u64, 0), rest.members[0].free_pages_left);

    try std.testing.expectEqual(zova_status.OK, zova_database_begin(&.{ .db = db }));
    var during: c_api_internal.zova_reclaim_result = .{ .member_count = 9 };
    try std.testing.expectEqual(zova_status.OBJECT_TRANSACTION_ACTIVE, c_api_internal.zova_database_reclaim(&.{ .db = db, .out_result = &during }));
    try std.testing.expectEqual(@as(usize, 0), during.member_count);
    try std.testing.expectEqual(zova_status.OK, zova_database_rollback(&.{ .db = db }));
}

test "c api checkpoint covers the set and validates requests" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/checkpoint.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, createPlainC(db_path, &db));
    defer _ = zova_database_close(db);

    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_checkpoint(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_checkpoint(&.{ .db = db }));
    var checkpoint: c_api_internal.zova_checkpoint_result = .{};
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_checkpoint(&.{ .db = db, .mode = 9, .out_result = &checkpoint }));

    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "pragma journal_mode=wal; create table rows(x); insert into rows values(1)" }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_checkpoint(&.{ .db = db, .out_result = &checkpoint }));
    try std.testing.expectEqual(@as(usize, 1), checkpoint.member_count);
    try std.testing.expectEqual(c_api_internal.ZOVA_PROGRESS_MEMBER_MAIN, checkpoint.members[0].member);
    try std.testing.expectEqual(@as(u32, 0), checkpoint.members[0].busy);
    try std.testing.expect(checkpoint.members[0].wal_frames > 0);
    try std.testing.expectEqual(checkpoint.members[0].wal_frames, checkpoint.members[0].checkpointed_frames);

    try std.testing.expectEqual(zova_status.OK, zova_database_begin(&.{ .db = db }));
    var during: c_api_internal.zova_checkpoint_result = .{ .member_count = 9 };
    try std.testing.expectEqual(zova_status.OBJECT_TRANSACTION_ACTIVE, c_api_internal.zova_database_checkpoint(&.{ .db = db, .out_result = &during }));
    try std.testing.expectEqual(@as(usize, 0), during.member_count);
    try std.testing.expectEqual(zova_status.OK, zova_database_rollback(&.{ .db = db }));
}

test "c api maps and names the CWAL statuses with a fixed message" {
    try std.testing.expectEqual(@as(c_int, 39), @backingInt(zova_status.COMMIT_SET_BROKEN));
    try std.testing.expectEqual(@as(c_int, 40), @backingInt(zova_status.COMMIT_SET_NEEDS_REPAIR));
    try std.testing.expectEqual(@as(c_int, 41), @backingInt(zova_status.MEMBER_OWNED));
    try std.testing.expectEqual(@as(c_int, 42), @backingInt(zova_status.UNSUPPORTED_FILESYSTEM));
    try std.testing.expectEqual(@as(c_int, 43), @backingInt(zova_status.CONFLICT));
    try std.testing.expectEqualStrings("ZOVA_COMMIT_SET_BROKEN", std.mem.span(zova_status_name(39)));
    try std.testing.expectEqualStrings("ZOVA_COMMIT_SET_NEEDS_REPAIR", std.mem.span(zova_status_name(40)));
    try std.testing.expectEqualStrings("ZOVA_MEMBER_OWNED", std.mem.span(zova_status_name(41)));
    try std.testing.expectEqualStrings("ZOVA_UNSUPPORTED_FILESYSTEM", std.mem.span(zova_status_name(42)));
    try std.testing.expectEqualStrings("ZOVA_CONFLICT", std.mem.span(zova_status_name(43)));

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create_memory(&.{ .out_db = &db, .out_error_message = null }));
    defer _ = zova_database_close(db);
    const handle = databaseHandleRaw(db).?;
    const failDb = @import("c_api/errors.zig").failDb;
    const failMessage = @import("c_api/errors.zig").failMessage;
    const cases = [_]struct { err: anyerror, status: zova_status, text: []const u8 }{
        .{ .err = error.CommitSetBroken, .status = .COMMIT_SET_BROKEN, .text = "close every handle" },
        .{ .err = error.CommitSetNeedsRepair, .status = .COMMIT_SET_NEEDS_REPAIR, .text = "restore a damaged or missing file in <main>-prep/; otherwise run zova salvage, which drops prepared transactions" },
        .{ .err = error.MemberOwned, .status = .MEMBER_OWNED, .text = "hard link" },
        .{ .err = error.UnsupportedFilesystem, .status = .UNSUPPORTED_FILESYSTEM, .text = "local filesystem" },
        .{ .err = error.Conflict, .status = .CONFLICT, .text = "retry the whole transaction" },
        .{ .err = error.BoundStoreLimit, .status = .BOUND_STORE_LIMIT, .text = "30 stores" },
    };
    for (cases) |case| {
        // A failed SQLite call leaves a connection error behind; the fixed
        // message must win over it.
        try std.testing.expect(zova_database_exec(&.{ .db = db, .sql = "select * from no_such_table" }) != .OK);
        try std.testing.expectEqual(case.status, failDb(handle, case.err));
        const last = std.mem.span(zova_database_last_error_message(db));
        try std.testing.expect(std.mem.indexOf(u8, last, case.text) != null);

        var message: zova_message = .{ .data = null, .len = 0 };
        defer zova_message_free(&message);
        try std.testing.expectEqual(case.status, failMessage(&message, case.err));
        try std.testing.expect(std.mem.indexOf(u8, message.data.?[0..message.len], case.text) != null);
    }
}

fn expectOpenStatus(path: [:0]const u8, status: zova_status, text: []const u8) !void {
    var db: ?*zova_database = null;
    var message: zova_message = .{ .data = null, .len = 0 };
    defer zova_message_free(&message);
    try std.testing.expectEqual(status, zova_database_open(&.{ .path = path, .out_db = &db, .out_error_message = &message }));
    try std.testing.expect(db == null);
    try std.testing.expect(std.mem.indexOf(u8, message.data.?[0..message.len], text) != null);
}

test "c api reports a network filesystem, read-only media and a read-only handle (#296)" {
    const filesystem = @import("database/filesystem.zig");
    defer filesystem.test_override = null;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/c-api-filesystem.zova", .{tmp.sub_path[0..]}, 0);
    {
        var db: ?*zova_database = null;
        try std.testing.expectEqual(zova_status.OK, zova_database_create(&.{ .path = db_path, .out_db = &db, .out_error_message = null }));
        var read_only: u8 = 1;
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_is_read_only(db, &read_only));
        try std.testing.expectEqual(@as(u8, 0), read_only);
        try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_is_read_only(db, null));
        try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "create table t(x)" }));
        try std.testing.expectEqual(zova_status.OK, zova_database_close(db));
    }

    filesystem.test_override = .{ .network = "nfs" };
    try expectOpenStatus(db_path, .UNSUPPORTED_FILESYSTEM, "is on nfs; Zova databases need a local filesystem");
    {
        var db: ?*zova_database = null;
        var message: zova_message = .{ .data = null, .len = 0 };
        defer zova_message_free(&message);
        var new_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const new_path = try std.fmt.bufPrintSentinel(&new_buffer, ".zig-cache/tmp/{s}/c-api-new.zova", .{tmp.sub_path[0..]}, 0);
        try std.testing.expectEqual(zova_status.UNSUPPORTED_FILESYSTEM, zova_database_create(&.{ .path = new_path, .out_db = &db, .out_error_message = &message }));
        try std.testing.expect(std.mem.indexOf(u8, message.data.?[0..message.len], "is on nfs") != null);
        filesystem.test_override = .read_only_filesystem;
        zova_message_free(&message);
        try std.testing.expectEqual(zova_status.READ_ONLY, zova_database_create(&.{ .path = new_path, .out_db = &db, .out_error_message = &message }));
        try std.testing.expect(std.mem.indexOf(u8, message.data.?[0..message.len], "read-only filesystem") != null);
    }

    // On read-only media a read-write open is a read-only handle. Windows
    // classifies no location yet (#304), so it never opens immutable.
    if (!filesystem.opens_immutable) return;
    filesystem.test_override = .read_only_filesystem;
    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_open(&.{ .path = db_path, .out_db = &db, .out_error_message = null }));
    defer _ = zova_database_close(db);
    var read_only: u8 = 0;
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_is_read_only(db, &read_only));
    try std.testing.expectEqual(@as(u8, 1), read_only);
    try std.testing.expectEqual(zova_status.READ_ONLY, zova_database_exec(&.{ .db = db, .sql = "insert into t values (1)" }));
}

test "c api reports CWAL member ownership, repair and a broken set with their messages" {
    // The body reaches into the CWAL connection, which only exists in a CWAL
    // build.
    if (comptime @import("database/cwal_set.zig").available) try expectCwalStatuses();
}

fn expectCwalStatuses() !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/owned.zova", .{tmp.sub_path[0..]}, 0);
    var alias_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const alias_path = try std.fmt.bufPrintSentinel(&alias_buffer, ".zig-cache/tmp/{s}/alias.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create(&.{ .path = db_path, .out_db = &db, .out_error_message = null }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_set_commit_protocol(&.{ .db = db, .protocol = c_api_internal.ZOVA_COMMIT_PROTOCOL_CWAL }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "create table rows(x)" }));

    // A set admits 64 read-write handles (zova.h); the next read-write open
    // is BUSY with the writer-slot message, and a read-only open still works.
    {
        var writers: [63]?*zova_database = @splat(null);
        defer for (writers) |writer| {
            if (writer != null) _ = zova_database_close(writer);
        };
        for (&writers) |*writer| try std.testing.expectEqual(zova_status.OK, zova_database_open(&.{ .path = db_path, .out_db = writer, .out_error_message = null }));
        try expectOpenStatus(db_path, .BUSY, "writer slot is taken");
        var extra_reader: ?*zova_database = null;
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_open_with_options(&.{ .path = db_path, .flags = c_api_internal.ZOVA_OPEN_READ_ONLY, .busy_timeout_ms = 0, .out_db = &extra_reader, .out_error_message = null }));
        try std.testing.expectEqual(zova_status.OK, zova_database_close(extra_reader));
    }

    // A fenced member that fence recovery cannot finish (here: a fence bit
    // without its commit's record) breaks the set for writers; readers
    // still read the member as it was before the fenced commit.
    var reader: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_open_with_options(&.{ .path = db_path, .flags = c_api_internal.ZOVA_OPEN_READ_ONLY, .busy_timeout_ms = 0, .out_db = &reader, .out_error_message = null }));
    const conn = databaseHandleRaw(db).?.db.cwal_conn.?;
    const page = conn.snap.?;
    const current = &page.data[@atomicLoad(u64, &page.cur, .seq_cst) & 1];
    @atomicStore(u32, &current.fence, 1, .seq_cst);
    try std.testing.expectEqual(zova_status.COMMIT_SET_BROKEN, zova_database_exec(&.{ .db = db, .sql = "insert into rows values (1)" }));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(zova_database_last_error_message(db)), "close every handle") != null);
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = reader, .sql = "select count(*) from rows" }));
    @atomicStore(u32, &current.fence, 0, .seq_cst);
    try std.testing.expectEqual(zova_status.OK, zova_database_close(reader));
    try std.testing.expectEqual(zova_status.OK, zova_database_close(db));

    // A member with a second hard link is refused while the link exists.
    const link_io = std.Io.Threaded.global_single_threaded.io();
    // Zig's `hardLink` has no Windows implementation.
    try @import("cwal/cwal.zig").os.link(db_path, alias_path);
    try expectOpenStatus(db_path, .MEMBER_OWNED, "hard link");
    try std.Io.Dir.cwd().deleteFile(link_io, alias_path);

    // The CWAL flag in the header without CWAL's marker tables.
    try std.testing.expectEqual(zova_status.OK, zova_database_open(&.{ .path = db_path, .out_db = &db, .out_error_message = null }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_set_commit_protocol(&.{ .db = db, .protocol = c_api_internal.ZOVA_COMMIT_PROTOCOL_PLAIN_WAL }));
    var checkpoint: c_api_internal.zova_checkpoint_result = .{};
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_checkpoint(&.{ .db = db, .mode = @import("c_api/types.zig").ZOVA_CHECKPOINT_TRUNCATE, .out_result = &checkpoint }));
    try std.testing.expectEqual(zova_status.OK, zova_database_close(db));
    {
        const io = std.Io.Threaded.global_single_threaded.io();
        const file = try std.Io.Dir.cwd().openFile(io, db_path, .{ .mode = .read_write });
        defer file.close(io);
        var application_id: [4]u8 = undefined;
        std.mem.writeInt(u32, &application_id, 1514362673, .big);
        try file.writePositionalAll(io, &application_id, 68);
    }
    try expectOpenStatus(db_path, .COMMIT_SET_NEEDS_REPAIR, "zova salvage");
}

test "c api store views accept only the calls of their store's kind" {
    const ci = c_api_internal;
    const types = @import("c_api/types.zig");
    const members = [_]u32{ types.ZOVA_PROGRESS_MEMBER_OBJECT_STORE, types.ZOVA_PROGRESS_MEMBER_VECTOR_STORE, types.ZOVA_PROGRESS_MEMBER_GRAPH_STORE };
    const names = [_][*:0]const u8{ "docs", "images", "social" };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [4][std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&buffers[0], ".zig-cache/tmp/{s}/kinds.zova", .{tmp.sub_path[0..]}, 0);
    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, createPlainC(db_path, &db));
    defer _ = zova_database_close(db);

    var views: [3]?*zova_database = .{ null, null, null };
    defer for (views) |view| ci.zova_database_store_view_free(view);
    for (members, names, &views, buffers[1..]) |member, name, *view, *buffer| {
        const path = try std.fmt.bufPrintSentinel(buffer, ".zig-cache/tmp/{s}/kinds-{s}.zova", .{ tmp.sub_path[0..], std.mem.span(name) }, 0);
        try std.testing.expectEqual(zova_status.OK, ci.zova_database_create_store(&.{ .member = member, .path = path, .out_error_message = null }));
        try std.testing.expectEqual(zova_status.OK, ci.zova_database_bind_store(&.{ .db = db, .member = member, .path = path, .name = name }));
        try std.testing.expectEqual(zova_status.OK, ci.zova_database_store_view(db, member, name, view));
    }

    for (views, 0..) |view, index| {
        const expect = struct {
            fn status(own: bool) zova_status {
                return if (own) .OK else .MISUSE;
            }
        };
        var id: zova_object_id = undefined;
        try std.testing.expectEqual(expect.status(index == 0), zova_object_put(&.{ .db = view, .data = "doc", .len = 3, .out_id = &id }));
        try std.testing.expectEqual(expect.status(index == 1), zova_vector_collection_create(&.{
            .db = view,
            .name = "c",
            .options = .{ .dimensions = 2, .metric = @backingInt(zova_vector_metric.L2), .element_type = @backingInt(zova_vector_element_type.F32) },
        }));
        try std.testing.expectEqual(expect.status(index == 2), zova_graph_create(&.{ .db = view, .name = "g" }));
        // SQL and KV belong to main, not to any store.
        try std.testing.expectEqual(zova_status.MISUSE, zova_database_exec(&.{ .db = view, .sql = "select 1" }));
        try std.testing.expectEqual(zova_status.MISUSE, zova_kv_put(&.{
            .db = view,
            .ns = .{ .data = "ns", .len = 2 },
            .key = .{ .data = "k", .len = 1 },
            .value = .{ .data = "v", .len = 1 },
        }));
    }
}

test "c api store views reject bad requests, see no rebound store, and join one transaction" {
    const ci = c_api_internal;
    const types = @import("c_api/types.zig");
    const vector_member = types.ZOVA_PROGRESS_MEMBER_VECTOR_STORE;
    const kv_count = @import("c_api/kv.zig").zova_kv_count;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [3][std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&buffers[0], ".zig-cache/tmp/{s}/edges.zova", .{tmp.sub_path[0..]}, 0);
    const images_path = try std.fmt.bufPrintSentinel(&buffers[1], ".zig-cache/tmp/{s}/edges-images.zova", .{tmp.sub_path[0..]}, 0);
    const text_path = try std.fmt.bufPrintSentinel(&buffers[2], ".zig-cache/tmp/{s}/edges-text.zova", .{tmp.sub_path[0..]}, 0);
    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, createPlainC(db_path, &db));
    defer _ = zova_database_close(db);
    for ([_][*:0]const u8{ images_path, text_path }, [_][*:0]const u8{ "images", "text" }) |path, name| {
        try std.testing.expectEqual(zova_status.OK, ci.zova_database_create_store(&.{ .member = vector_member, .path = path, .out_error_message = null }));
        try std.testing.expectEqual(zova_status.OK, ci.zova_database_bind_store(&.{ .db = db, .member = vector_member, .path = path, .name = name }));
    }

    // Bad requests: no output, an unknown member, a bad name, no default
    // store, and a view of a view.
    var view: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, ci.zova_database_store_view(db, vector_member, "images", null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, ci.zova_database_store_view(null, vector_member, "images", &view));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, ci.zova_database_store_view(db, 99, "images", &view));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, ci.zova_database_store_view(db, vector_member, "Bad-Name", &view));
    try std.testing.expectEqual(zova_status.BOUND_STORE_NOT_FOUND, ci.zova_database_store_view(db, vector_member, null, &view));
    try std.testing.expectEqual(@as(?*zova_database, null), view);
    var images: ?*zova_database = null;
    var text: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, ci.zova_database_store_view(db, vector_member, "images", &images));
    defer ci.zova_database_store_view_free(images);
    try std.testing.expectEqual(zova_status.OK, ci.zova_database_store_view(db, vector_member, "text", &text));
    defer ci.zova_database_store_view_free(text);
    try std.testing.expectEqual(zova_status.MISUSE, ci.zova_database_store_view(images, vector_member, "text", &view));
    try std.testing.expectEqual(@as(?*zova_database, null), view);

    const options: types.zova_vector_collection_options = .{ .dimensions = 2, .metric = @backingInt(zova_vector_metric.L2), .element_type = @backingInt(zova_vector_element_type.F32) };
    for ([_]?*zova_database{ images, text }) |store| {
        try std.testing.expectEqual(zova_status.OK, zova_vector_collection_create(&.{ .db = store, .name = "c", .options = options }));
    }
    const Probe = struct {
        fn write(main: ?*zova_database, stores: [2]?*zova_database, id: [:0]const u8) !void {
            try std.testing.expectEqual(zova_status.OK, testingKvPut(main, id));
            for (stores) |store| try std.testing.expectEqual(zova_status.OK, zova_vector_put(&.{ .db = store, .collection_name = "c", .vector_id = id, .values = f32AbiValues(&.{ 1.0, 2.0 }) }));
        }
        fn present(stores: [2]?*zova_database, id: [:0]const u8) ![2]bool {
            var found: [2]bool = undefined;
            for (stores, &found) |store, *one| {
                var exists: u8 = 0;
                try std.testing.expectEqual(zova_status.OK, zova_vector_exists(&.{ .db = store, .collection_name = "c", .vector_id = id, .out_exists = &exists }));
                one.* = exists != 0;
            }
            return found;
        }
    };
    var count: u64 = 0;

    // A transaction begun through one view and committed through the other
    // covers main and both stores.
    try std.testing.expectEqual(zova_status.OK, zova_database_begin_immediate(&.{ .db = images }));
    try Probe.write(db, .{ images, text }, "kept");
    try std.testing.expectEqual(zova_status.OK, zova_database_commit(&.{ .db = text }));
    try std.testing.expectEqual([2]bool{ true, true }, try Probe.present(.{ images, text }, "kept"));
    try std.testing.expectEqual(zova_status.OK, kv_count(&.{ .db = db, .ns = .{ .data = "errors".ptr, .len = "errors".len }, .out_count = &count }));
    try std.testing.expectEqual(@as(u64, 1), count);

    try std.testing.expectEqual(zova_status.OK, zova_database_begin(&.{ .db = db }));
    try Probe.write(db, .{ images, text }, "dropped");
    try std.testing.expectEqual(zova_status.OK, zova_database_rollback(&.{ .db = images }));
    try std.testing.expectEqual([2]bool{ false, false }, try Probe.present(.{ images, text }, "dropped"));
    try std.testing.expectEqual(zova_status.OK, kv_count(&.{ .db = db, .ns = .{ .data = "errors".ptr, .len = "errors".len }, .out_count = &count }));
    try std.testing.expectEqual(@as(u64, 1), count);

    // After unbind the view fails, and binding the store again under the
    // same name does not revive it.
    try std.testing.expectEqual(zova_status.OK, ci.zova_database_unbind_store(&.{ .db = db, .member = vector_member, .name = "text" }));
    var exists: u8 = 0;
    try std.testing.expectEqual(zova_status.BOUND_STORE_NOT_FOUND, zova_vector_exists(&.{ .db = text, .collection_name = "c", .vector_id = "kept", .out_exists = &exists }));
    try std.testing.expectEqual(zova_status.OK, ci.zova_database_bind_store(&.{ .db = db, .member = vector_member, .path = text_path, .name = "text" }));
    try std.testing.expectEqual(zova_status.BOUND_STORE_NOT_FOUND, zova_vector_exists(&.{ .db = text, .collection_name = "c", .vector_id = "kept", .out_exists = &exists }));
    try std.testing.expectEqual(zova_status.OK, ci.zova_database_store_view(db, vector_member, "text", &view));
    defer ci.zova_database_store_view_free(view);
    try std.testing.expectEqual(zova_status.OK, zova_vector_exists(&.{ .db = view, .collection_name = "c", .vector_id = "kept", .out_exists = &exists }));
    try std.testing.expectEqual(@as(u8, 1), exists);
}

test "c api backup progress names each store of a kind by its slot" {
    const ci = c_api_internal;
    const vector_member = @import("c_api/types.zig").ZOVA_PROGRESS_MEMBER_VECTOR_STORE;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [4][std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&buffers[0], ".zig-cache/tmp/{s}/slots.zova", .{tmp.sub_path[0..]}, 0);
    const images_path = try std.fmt.bufPrintSentinel(&buffers[1], ".zig-cache/tmp/{s}/slots.vectors.images.zova", .{tmp.sub_path[0..]}, 0);
    const text_path = try std.fmt.bufPrintSentinel(&buffers[2], ".zig-cache/tmp/{s}/slots.vectors.text.zova", .{tmp.sub_path[0..]}, 0);
    const backup_path = try std.fmt.bufPrintSentinel(&buffers[3], ".zig-cache/tmp/{s}/slots-backup.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, createPlainC(db_path, &db));
    defer _ = zova_database_close(db);
    for ([_][:0]const u8{ images_path, text_path }, [_][*:0]const u8{ "images", "text" }) |path, name| {
        try std.testing.expectEqual(zova_status.OK, ci.zova_database_create_store(&.{ .member = vector_member, .path = path, .out_error_message = null }));
        try std.testing.expectEqual(zova_status.OK, ci.zova_database_bind_store(&.{ .db = db, .member = vector_member, .path = path, .name = name }));
    }

    var recorder: ProgressRecorder = .{};
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_backup_with_progress(&.{
        .db = db,
        .destination_path = backup_path,
        .progress = ProgressRecorder.callback,
        .progress_user_data = &recorder,
    }));
    try recorder.expectWellFormed();
    // Both stores have the same member; their slots tell them apart.
    var first_slots: [4]u32 = undefined;
    var first_count: usize = 0;
    var previous_slot: ?u32 = null;
    for (recorder.slice()) |event| {
        if (event.phase != c_api_internal.ZOVA_PROGRESS_COPY) continue;
        if (event.member == c_api_internal.ZOVA_PROGRESS_MEMBER_MAIN) {
            try std.testing.expectEqual(@as(u32, 0), event.slot);
            continue;
        }
        try std.testing.expectEqual(vector_member, event.member);
        if (previous_slot != event.slot) {
            first_slots[first_count] = event.slot;
            first_count += 1;
            previous_slot = event.slot;
        }
    }
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, first_slots[0..first_count]);
    for (recorder.slice()) |event| if (event.phase == c_api_internal.ZOVA_PROGRESS_VERIFY) {
        try std.testing.expectEqual(@as(u32, 0), event.slot);
    };
}

test "c api copies an all-default set with an application table in a store file only with the store-files flags (#574)" {
    const ci = c_api_internal;
    const types = @import("c_api/types.zig");
    const io = std.Io.Threaded.global_single_threaded.io();
    try std.testing.expectEqual(@as(u32, 2), ci.ZOVA_BACKUP_STORE_FILES);
    try std.testing.expectEqual(@as(u32, 2), ci.ZOVA_COMPACT_STORE_FILES);
    try std.testing.expectEqual(@as(u32, 2), ci.ZOVA_RESTORE_STORE_FILES);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [6][std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&buffers[0], ".zig-cache/tmp/{s}/ledger.zova", .{tmp.sub_path[0..]}, 0);
    const store_path = try std.fmt.bufPrintSentinel(&buffers[1], ".zig-cache/tmp/{s}/ledger-vectors.zova", .{tmp.sub_path[0..]}, 0);
    const inline_path = try std.fmt.bufPrintSentinel(&buffers[2], ".zig-cache/tmp/{s}/ledger-inline.zova", .{tmp.sub_path[0..]}, 0);
    const backup_path = try std.fmt.bufPrintSentinel(&buffers[3], ".zig-cache/tmp/{s}/ledger-backup.zova", .{tmp.sub_path[0..]}, 0);
    const compact_path = try std.fmt.bufPrintSentinel(&buffers[4], ".zig-cache/tmp/{s}/ledger-compact.zova", .{tmp.sub_path[0..]}, 0);
    const restored_path = try std.fmt.bufPrintSentinel(&buffers[5], ".zig-cache/tmp/{s}/ledger-restored.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, createPlainC(db_path, &db));
    defer _ = zova_database_close(db);
    try std.testing.expectEqual(zova_status.OK, ci.zova_database_create_store(&.{ .member = types.ZOVA_PROGRESS_MEMBER_VECTOR_STORE, .path = store_path, .out_error_message = null }));
    try std.testing.expectEqual(zova_status.OK, ci.zova_database_bind_store(&.{ .db = db, .member = types.ZOVA_PROGRESS_MEMBER_VECTOR_STORE, .path = store_path }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{
        .db = db,
        .sql = "create table vector_store.ledger (request integer primary key); insert into vector_store.ledger values (7)",
    }));

    // Without the flag: MISUSE naming the store and the table, no destination.
    try std.testing.expectEqual(zova_status.MISUSE, zova_database_backup(&.{ .db = db, .destination_path = inline_path, .flags = 0 }));
    const message = std.mem.span(zova_database_last_error_message(db));
    try std.testing.expect(std.mem.indexOf(u8, message, "vector store default") != null);
    try std.testing.expect(std.mem.indexOf(u8, message, "table ledger") != null);
    try std.testing.expectEqual(zova_status.MISUSE, zova_database_compact(&.{ .db = db, .destination_path = inline_path, .flags = 0 }));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, inline_path, .{}));

    try std.testing.expectEqual(zova_status.OK, zova_database_backup(&.{ .db = db, .destination_path = backup_path, .flags = ci.ZOVA_BACKUP_STORE_FILES }));
    try std.testing.expectEqual(zova_status.OK, zova_database_compact(&.{ .db = db, .destination_path = compact_path, .flags = ci.ZOVA_COMPACT_NO_VERIFY | ci.ZOVA_COMPACT_STORE_FILES }));

    var restore_message = zova_message{ .data = null, .len = 0 };
    defer zova_message_free(&restore_message);
    try std.testing.expectEqual(zova_status.MISUSE, zova_database_restore(&.{ .source_path = backup_path, .destination_path = inline_path, .flags = 0, .out_error_message = &restore_message }));
    try std.testing.expect(std.mem.indexOf(u8, restore_message.data.?[0..restore_message.len], "table ledger") != null);
    zova_message_free(&restore_message);
    try std.testing.expectEqual(zova_status.OK, zova_database_restore(&.{ .source_path = backup_path, .destination_path = restored_path, .flags = ci.ZOVA_RESTORE_STORE_FILES, .out_error_message = &restore_message }));

    var memory: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.MISUSE, ci.zova_database_restore_to_memory(&.{ .source_path = backup_path, .flags = 0, .out_db = &memory, .out_error_message = null }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, ci.zova_database_restore_to_memory(&.{ .source_path = backup_path, .flags = ci.ZOVA_RESTORE_STORE_FILES, .out_db = &memory, .out_error_message = null }));
    try std.testing.expect(memory == null);

    for ([_][:0]const u8{ backup_path, compact_path, restored_path }) |copy_path| {
        var copy = try zova.Database.open(copy_path);
        defer copy.deinit();
        var stmt = try copy.prepare("select request from vector_store.ledger");
        defer stmt.deinit();
        try std.testing.expectEqual(.row, try stmt.step());
        try std.testing.expectEqual(@as(i64, 7), stmt.columnInt64(0));
    }
}

test "c api reports a bind with every slot taken as BOUND_STORE_LIMIT with its message" {
    const ci = c_api_internal;
    const object_member = @import("c_api/types.zig").ZOVA_PROGRESS_MEMBER_OBJECT_STORE;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/limit.zova", .{tmp.sub_path[0..]}, 0);
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const store_path = try std.fmt.bufPrintSentinel(&store_buffer, ".zig-cache/tmp/{s}/objects.zova", .{tmp.sub_path[0..]}, 0);

    try std.testing.expectEqual(zova_status.OK, ci.zova_database_create_store(&.{ .member = object_member, .path = store_path, .out_error_message = null }));
    {
        var setup = try zova.Database.createWithOptions(db_path, .{ .commit_protocol = .plain_wal });
        defer setup.deinit();
        for (0..30) |i| {
            var graph_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const graph_path = try std.fmt.bufPrintSentinel(&graph_buffer, ".zig-cache/tmp/{s}/graphs-{d}.zova", .{ tmp.sub_path[0..], i }, 0);
            try std.testing.expectEqual(zova_status.OK, ci.zova_database_create_store(&.{ .member = @import("c_api/types.zig").ZOVA_PROGRESS_MEMBER_GRAPH_STORE, .path = graph_path, .out_error_message = null }));
            var name_buffer: [16]u8 = undefined;
            try setup.bindNamedStore(.graph, try std.fmt.bufPrint(&name_buffer, "g{d}", .{i}), graph_path);
        }
    }
    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_open(&.{ .path = db_path, .out_db = &db, .out_error_message = null }));
    defer _ = zova_database_close(db);
    try std.testing.expectEqual(zova_status.BOUND_STORE_LIMIT, ci.zova_database_bind_store(&.{ .db = db, .member = object_member, .path = store_path }));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(zova_database_last_error_message(db)), "30 stores") != null);
}

test "c api says why a CWAL database refuses to change application_id (#713)" {
    if (!@import("database/cwal_set.zig").available) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/marked.zova", .{tmp.sub_path[0..]}, 0);
    {
        var setup = try zova.Database.create(db_path);
        setup.deinit();
    }
    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_open(&.{ .path = db_path, .out_db = &db, .out_error_message = null }));
    defer _ = zova_database_close(db);
    const reason = "application_id cannot be changed: Zova marks a CWAL database with it";
    const refused = zova_database_exec(&.{ .db = db, .sql = "pragma journal_mode = delete" });
    try std.testing.expectEqualStrings("not authorized", std.mem.span(zova_database_last_error_message(db)));
    try std.testing.expectEqual(refused, zova_database_exec(&.{ .db = db, .sql = "pragma application_id = 1234" }));
    try std.testing.expectEqualStrings(reason, std.mem.span(zova_database_last_error_message(db)));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "pragma application_id" }));
    var stmt: ?*zova_statement = null;
    try std.testing.expectEqual(refused, zova_database_prepare(&.{ .db = db, .sql = "pragma application_id = 1234", .out_statement = &stmt }));
    try std.testing.expectEqualStrings(reason, std.mem.span(zova_database_last_error_message(db)));
}

test "c api reports a write from a stale WAL view as BUSY_SNAPSHOT" {
    try std.testing.expectEqual(@as(c_int, 19), @backingInt(zova_status.BUSY_SNAPSHOT));
    try std.testing.expectEqualStrings("ZOVA_BUSY_SNAPSHOT", std.mem.span(zova_status_name(19)));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/snapshot.zova", .{tmp.sub_path[0..]}, 0);

    var writer: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, createPlainC(db_path, &writer));
    defer _ = zova_database_close(writer);
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = writer, .sql = "pragma journal_mode=wal; create table t(x integer)" }));
    var stale: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_open(&.{ .path = db_path, .out_db = &stale, .out_error_message = null }));
    defer _ = zova_database_close(stale);

    try std.testing.expectEqual(zova_status.OK, zova_database_begin(&.{ .db = stale }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = stale, .sql = "select count(*) from t" }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = writer, .sql = "insert into t values (1)" }));
    try std.testing.expectEqual(zova_status.BUSY_SNAPSHOT, zova_database_exec(&.{ .db = stale, .sql = "insert into t values (2)" }));
    // The transaction is still open; rolling back and running again succeeds.
    try std.testing.expectEqual(zova_status.OK, zova_database_rollback(&.{ .db = stale }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = stale, .sql = "insert into t values (2)" }));
}

test "c api set commit protocol validates the request and the handle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/protocol.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, createPlainC(db_path, &db));
    defer _ = zova_database_close(db);
    const handle = databaseHandleRaw(db).?;

    try std.testing.expectEqual(@as(u32, 1), c_api_internal.ZOVA_COMMIT_PROTOCOL_CWAL);
    try std.testing.expectEqual(@as(u32, 2), c_api_internal.ZOVA_COMMIT_PROTOCOL_PLAIN_WAL);
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_set_commit_protocol(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_set_commit_protocol(&.{ .db = null }));
    // 0 was ZOVA_COMMIT_PROTOCOL_NONE in 1.x: every undefined value is MISUSE.
    for ([_]u32{ 0, 3, std.math.maxInt(u32) }) |undefined_value| {
        try std.testing.expectEqual(zova_status.MISUSE, c_api_internal.zova_database_set_commit_protocol(&.{ .db = db, .protocol = undefined_value }));
        try std.testing.expect(std.mem.indexOf(u8, std.mem.span(zova_database_last_error_message(db)), "unknown commit protocol") != null);
    }

    var current: u32 = 0;
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_commit_protocol(null, &current));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_commit_protocol(db, null));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_commit_protocol(db, &current));
    try std.testing.expectEqual(c_api_internal.ZOVA_COMMIT_PROTOCOL_PLAIN_WAL, current);

    const plain_request: c_api_internal.zova_database_set_commit_protocol_request = .{ .db = db, .protocol = c_api_internal.ZOVA_COMMIT_PROTOCOL_PLAIN_WAL };
    const cwal_request: c_api_internal.zova_database_set_commit_protocol_request = .{ .db = db, .protocol = c_api_internal.ZOVA_COMMIT_PROTOCOL_CWAL };
    if (!@import("database/cwal_set.zig").available) {
        try std.testing.expectEqual(zova_status.UNSUPPORTED_ZOVA_VERSION, c_api_internal.zova_database_set_commit_protocol(&plain_request));
        try std.testing.expectEqual(zova_status.UNSUPPORTED_ZOVA_VERSION, c_api_internal.zova_database_set_commit_protocol(&cwal_request));
        return;
    }
    // Asking for the protocol the set already has changes nothing.
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_set_commit_protocol(&plain_request));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "create table rows(x); insert into rows values(1)" }));

    // An in-memory database cannot change its protocol.
    var memory: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create_memory(&.{ .out_db = &memory, .out_error_message = null }));
    defer _ = zova_database_close(memory);
    try std.testing.expectEqual(zova_status.MISUSE, c_api_internal.zova_database_set_commit_protocol(&.{ .db = memory, .protocol = c_api_internal.ZOVA_COMMIT_PROTOCOL_CWAL }));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(zova_database_last_error_message(memory)), "in-memory") != null);

    try std.testing.expectEqual(zova_status.OK, zova_database_begin(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.OBJECT_TRANSACTION_ACTIVE, c_api_internal.zova_database_set_commit_protocol(&cwal_request));
    try std.testing.expectEqual(zova_status.OK, zova_database_rollback(&.{ .db = db }));

    // The switch reopens the connection, so the handle must hold no child
    // handles and no registered SQL functions.
    var stmt: ?*zova_statement = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_prepare(&.{ .db = db, .sql = "select x from rows", .out_statement = &stmt }));
    try std.testing.expectEqual(zova_status.MISUSE, c_api_internal.zova_database_set_commit_protocol(&cwal_request));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(zova_database_last_error_message(db)), "1 statements") != null);
    try std.testing.expectEqual(zova_status.OK, zova_statement_finalize(stmt));
    try std.testing.expectEqual(zova.Database.CommitProtocol.plain_wal, handle.db.commitProtocol());

    var functions: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create_memory(&.{ .out_db = &functions, .out_error_message = null }));
    defer _ = zova_database_close(functions);
    try std.testing.expectEqual(zova_status.OK, zova_database_register_function(&.{ .db = functions, .name = "app_text", .arity = 0, .flags = 0, .user_data = null, .callback = sqlFunctionText, .destroy = null }));
    try std.testing.expectEqual(zova_status.MISUSE, c_api_internal.zova_database_set_commit_protocol(&.{ .db = functions, .protocol = c_api_internal.ZOVA_COMMIT_PROTOCOL_CWAL }));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(zova_database_last_error_message(functions)), "SQL functions") != null);

    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_set_commit_protocol(&cwal_request));
    try std.testing.expectEqual(zova.Database.CommitProtocol.cwal, handle.db.commitProtocol());
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_commit_protocol(db, &current));
    try std.testing.expectEqual(c_api_internal.ZOVA_COMMIT_PROTOCOL_CWAL, current);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_set_commit_protocol(&cwal_request));

    // Several writers per set; readers are unlimited.
    var second: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_open(&.{ .path = db_path, .out_db = &second, .out_error_message = null }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = second, .sql = "insert into rows values(3)" }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = second, .sql = "delete from rows where x = 3" }));
    try std.testing.expectEqual(zova_status.OK, zova_database_close(second));
    var reader: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_open_with_options(&.{ .path = db_path, .flags = ZOVA_OPEN_READ_ONLY, .busy_timeout_ms = 0, .out_db = &reader, .out_error_message = null }));
    try std.testing.expectEqual(zova_status.READ_ONLY, c_api_internal.zova_database_set_commit_protocol(&.{ .db = reader, .protocol = c_api_internal.ZOVA_COMMIT_PROTOCOL_PLAIN_WAL }));
    try std.testing.expectEqual(zova_status.OK, zova_database_close(reader));

    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "insert into rows values(2)" }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_set_commit_protocol(&plain_request));
    try std.testing.expectEqual(zova.Database.CommitProtocol.plain_wal, handle.db.commitProtocol());
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_commit_protocol(db, &current));
    try std.testing.expectEqual(c_api_internal.ZOVA_COMMIT_PROTOCOL_PLAIN_WAL, current);
    var count = try handle.db.prepare("select count(*) from rows");
    defer count.deinit();
    try std.testing.expectEqual(sqlite.Step.row, try count.step());
    try std.testing.expectEqual(@as(i64, 2), count.columnInt64(0));
}

test "c abi object compression is a per-handle setting validated at the boundary" {
    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create_memory(&.{
        .out_db = &db,
        .out_error_message = null,
    }));
    defer _ = zova_database_close(db);

    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_object_set_compression(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_object_set_compression(&.{ .db = null, .compression = @backingInt(zova_object_compression.LZ4) }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_object_set_compression(&.{ .db = db, .compression = 2 }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_object_set_compression(&.{ .db = db, .compression = -1 }));
    const handle = databaseHandleRaw(db).?;
    try std.testing.expectEqual(zova.ObjectCompression.none, handle.db.objectCompression());

    try std.testing.expectEqual(zova_status.OK, zova_object_set_compression(&.{ .db = db, .compression = @backingInt(zova_object_compression.LZ4) }));
    try std.testing.expectEqual(zova.ObjectCompression.lz4, handle.db.objectCompression());
    const text = "compressible compressible compressible compressible compressible compressible";
    var object_id = zova_object_id{ .bytes = @as([32]u8, @splat(0)) };
    try std.testing.expectEqual(zova_status.OK, zova_object_put(&.{ .db = db, .data = text, .len = text.len, .out_id = &object_id }));
    try std.testing.expectEqualSlices(u8, &zova.objectId(text), &object_id.bytes);
    var object = try handle.db.getObject(std.testing.allocator, object_id.bytes);
    defer object.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, text, object.bytes);
    {
        var stmt = try handle.db.prepare("select count(*) from _zova_chunks where encoding = 1");
        defer stmt.deinit();
        _ = try stmt.step();
        try std.testing.expectEqual(@as(i64, 1), stmt.columnInt64(0));
    }

    try std.testing.expectEqual(zova_status.OK, zova_object_set_compression(&.{ .db = db, .compression = @backingInt(zova_object_compression.NONE) }));
    try std.testing.expectEqual(zova.ObjectCompression.none, handle.db.objectCompression());
}

test "c abi fresh build on a CWAL set commits main and the store with one marker" {
    if (!@import("database/cwal_set.zig").available) return error.SkipZigTest;
    const testingDbPath = @import("zova_test_support.zig").testingDbPath;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var main_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var store_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const main_path = try testingDbPath(&main_buffer, tmp.sub_path[0..], "main.zova");
    const store_path = try testingDbPath(&store_buffer, tmp.sub_path[0..], "vectors.zova");
    try zova.createVectorStore(store_path);
    {
        var setup = try zova.Database.createWithOptions(main_path, .{ .commit_protocol = .plain_wal });
        defer setup.deinit();
        try setup.bindVectorStore(store_path);
        try setup.exec("create table records(id integer primary key, body text not null)");
    }
    {
        var setup = try zova.Database.open(main_path);
        defer setup.deinit();
        try setup.setCommitProtocol(.cwal);
    }

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_open(&.{ .path = main_path, .out_db = &db, .out_error_message = null }));
    defer _ = zova_database_close(db);
    const handle = databaseHandleRaw(db).?;
    try std.testing.expectEqual(zova.Database.CommitProtocol.cwal, handle.db.commitProtocol());
    try std.testing.expectEqual(zova_status.OK, zova_vector_collection_create(&.{
        .db = db,
        .name = "embedding",
        .options = .{ .dimensions = 2, .metric = 0, .element_type = 2 },
    }));
    const marker_sql = [_][:0]const u8{ "select txn, mask from main._zova_cwal_marker", "select txn, mask from vector_store._zova_cwal_marker" };
    var before: [2]i64 = undefined;
    for (marker_sql, 0..) |sql, i| {
        var stmt = try handle.db.sqlite_db.prepare(sql);
        defer stmt.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
        before[i] = stmt.columnInt64(0);
    }

    const cwal_set = @import("database/cwal_set.zig");
    const vector_slot = (try handle.db.storeView(.vector, "default")).slot;
    cwal_set.last_declared_commit = null;
    var build: ?*zova_fresh_build = null;
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_begin(&.{ .db = db, .out_build = &build }));
    defer zova_fresh_build_destroy(build);
    const columns = [_]?[*:0]const u8{ "id", "body" };
    const values = [_]zova_fresh_value{
        .{ .value_type = 1, .int64_value = 1, .float64_value = 0, .bytes = null, .bytes_len = 0 },
        .{ .value_type = 3, .int64_value = 0, .float64_value = 0, .bytes = "first", .bytes_len = 5 },
    };
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_table_rows(&.{
        .build = build,
        .table_name = "records",
        .column_names = &columns,
        .column_count = columns.len,
        .values = &values,
        .row_count = 1,
    }));
    const vector_values = [_]i8{ 3, 4 };
    const vectors = [_]zova_vector_input{.{
        .id = "first",
        .values = .{ .element_type = 2, .f32_values = null, .f16_values = null, .i8_values = &vector_values, .values_len = vector_values.len },
    }};
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_vectors(&.{ .build = build, .collection_name = "embedding", .vectors = &vectors, .vectors_len = 1 }));
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_finish(&.{
        .build = build,
        .out_node_keys = null,
        .out_node_keys_capacity = 0,
        .out_edge_keys = null,
        .out_edge_keys_capacity = 0,
        .out_profile = null,
    }));
    // The session declared main and the vector store, where its rows and
    // vectors went; with no graph store bound, its graphs would go to main.
    const footprint: sqlite.Footprint = .{ .read = 1 | (@as(u32, 1) << @intCast(vector_slot)), .write = 1 | (@as(u32, 1) << @intCast(vector_slot)) };
    const commit = cwal_set.last_declared_commit orelse return error.TestExpectedDeclaredCommit;
    try std.testing.expectEqual(footprint, commit.declared);
    try std.testing.expectEqual(footprint.write, commit.touched.write);

    for (marker_sql, 0..) |sql, i| {
        var stmt = try handle.db.sqlite_db.prepare(sql);
        defer stmt.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
        try std.testing.expect(stmt.columnInt64(0) > before[i]);
        try std.testing.expectEqual(@as(i64, 0b11), stmt.columnInt64(1));
    }
    {
        var rows = try handle.db.sqlite_db.prepare("select count(*) from records");
        defer rows.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try rows.step());
        try std.testing.expectEqual(@as(i64, 1), rows.columnInt64(0));
    }
    var stored: zova_vector = .{ .id = null, .id_len = 0, .element_type = 0, .f32_values = null, .f16_values = null, .i8_values = null, .values_len = 0 };
    defer zova_vector_free(&stored);
    try std.testing.expectEqual(zova_status.OK, zova_vector_get(&.{ .db = db, .collection_name = "embedding", .vector_id = "first", .out_vector = &stored }));
}

test "c api manages bound stores for each role" {
    const ci = c_api_internal;
    const object_member = @import("c_api/types.zig").ZOVA_PROGRESS_MEMBER_OBJECT_STORE;
    const vector_member = @import("c_api/types.zig").ZOVA_PROGRESS_MEMBER_VECTOR_STORE;
    const graph_member = @import("c_api/types.zig").ZOVA_PROGRESS_MEMBER_GRAPH_STORE;
    const zova_object_writer = @import("c_api/types.zig").zova_object_writer;
    const zova_object_writer_create = @import("c_api/objects.zig").zova_object_writer_create;
    const zova_object_writer_destroy = @import("c_api/objects.zig").zova_object_writer_destroy;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [7][std.fs.max_path_bytes]u8 = undefined;
    const main_path = try std.fmt.bufPrintSentinel(&buffers[0], ".zig-cache/tmp/{s}/main.zova", .{tmp.sub_path[0..]}, 0);
    const cwal_split_path = try std.fmt.bufPrintSentinel(&buffers[6], ".zig-cache/tmp/{s}/cwal-split.zova", .{tmp.sub_path[0..]}, 0);
    const objects_path = try std.fmt.bufPrintSentinel(&buffers[1], ".zig-cache/tmp/{s}/objects.zova", .{tmp.sub_path[0..]}, 0);
    const vectors_path = try std.fmt.bufPrintSentinel(&buffers[2], ".zig-cache/tmp/{s}/vectors.zova", .{tmp.sub_path[0..]}, 0);
    const graphs_path = try std.fmt.bufPrintSentinel(&buffers[3], ".zig-cache/tmp/{s}/graphs.zova", .{tmp.sub_path[0..]}, 0);
    const split_path = try std.fmt.bufPrintSentinel(&buffers[4], ".zig-cache/tmp/{s}/split.zova", .{tmp.sub_path[0..]}, 0);
    const not_zova_path = try std.fmt.bufPrintSentinel(&buffers[5], ".zig-cache/tmp/{s}/objects.db", .{tmp.sub_path[0..]}, 0);

    // create_store takes no handle and reports through its message.
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, ci.zova_database_create_store(null));
    var message: zova_message = .{ .data = null, .len = 0 };
    defer zova_message_free(&message);
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, ci.zova_database_create_store(&.{ .path = objects_path, .member = 1, .out_error_message = &message }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, ci.zova_database_create_store(&.{ .path = null, .member = object_member, .out_error_message = &message }));
    try std.testing.expectEqual(zova_status.NOT_ZOVA_PATH, ci.zova_database_create_store(&.{ .path = not_zova_path, .member = object_member, .out_error_message = &message }));
    try std.testing.expect(message.len != 0);
    try std.testing.expectEqual(zova_status.OK, ci.zova_database_create_store(&.{ .path = objects_path, .member = object_member, .out_error_message = &message }));
    try std.testing.expectEqual(@as(usize, 0), message.len);
    try std.testing.expectEqual(zova_status.DESTINATION_EXISTS, ci.zova_database_create_store(&.{ .path = objects_path, .member = object_member }));
    try std.testing.expectEqual(zova_status.OK, ci.zova_database_create_store(&.{ .path = vectors_path, .member = vector_member }));
    try std.testing.expectEqual(zova_status.OK, ci.zova_database_create_store(&.{ .path = graphs_path, .member = graph_member }));

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, createPlainC(main_path, &db));
    defer _ = zova_database_close(db);
    const handle = databaseHandleRaw(db).?;

    // Request validation.
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, ci.zova_database_bind_store(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, ci.zova_database_bind_store(&.{ .db = null, .member = object_member, .path = objects_path }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, ci.zova_database_bind_store(&.{ .db = db, .member = 0, .path = objects_path }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, ci.zova_database_bind_store(&.{ .db = db, .member = 5, .path = objects_path }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, ci.zova_database_bind_store(&.{ .db = db, .member = object_member, .path = null }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, ci.zova_database_split_store(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, ci.zova_database_unbind_store(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, ci.zova_database_unbind_store(&.{ .db = db, .member = 1 }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, ci.zova_database_bound_store_info(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, ci.zova_database_bound_store_info(&.{ .db = db, .member = object_member, .out_info = null }));

    var info: ci.zova_bound_store_info = .{};
    defer ci.zova_bound_store_info_free(&info);
    try std.testing.expectEqual(zova_status.BOUND_STORE_NOT_FOUND, ci.zova_database_bound_store_info(&.{ .db = db, .member = object_member, .out_info = &info }));
    try std.testing.expect(info.path == null);
    try std.testing.expectEqual(zova_status.BOUND_STORE_NOT_FOUND, ci.zova_database_unbind_store(&.{ .db = db, .member = object_member }));

    // A store of another role is not a store of this role.
    try std.testing.expectEqual(zova_status.NOT_ZOVA_DATABASE, ci.zova_database_bind_store(&.{ .db = db, .member = object_member, .path = vectors_path }));
    try std.testing.expectEqual(zova_status.NOT_ZOVA_PATH, ci.zova_database_bind_store(&.{ .db = db, .member = object_member, .path = not_zova_path }));

    // Bind, and the object lands in the store: it disappears with the binding.
    try std.testing.expectEqual(zova_status.OK, ci.zova_database_bind_store(&.{ .db = db, .member = object_member, .path = objects_path }));
    const text = "bound object bytes";
    var object_id = zova_object_id{ .bytes = @as([32]u8, @splat(0)) };
    try std.testing.expectEqual(zova_status.OK, zova_object_put(&.{ .db = db, .data = text, .len = text.len, .out_id = &object_id }));
    try std.testing.expect(try handle.db.hasObject(object_id.bytes));

    try std.testing.expectEqual(zova_status.OK, ci.zova_database_bound_store_info(&.{ .db = db, .member = object_member, .out_info = &info }));
    try std.testing.expectEqualStrings(objects_path, info.path.?[0..info.path_len]);
    try std.testing.expectEqual(@as(usize, 64), info.store_id_len);
    try std.testing.expectEqual(@as(usize, 64), info.bound_set_id_len);
    try std.testing.expectEqual(@as(u8, 0), info.path.?[info.path_len]);
    // A second call resets the owned info before filling it; free it first.
    ci.zova_bound_store_info_free(&info);
    try std.testing.expect(info.path == null and info.path_len == 0 and info.epoch == 0);

    // The object store cannot change under a live object writer; other roles can.
    var writer: ?*zova_object_writer = null;
    try std.testing.expectEqual(zova_status.OK, zova_object_writer_create(&.{ .db = db, .out_writer = &writer }));
    try std.testing.expectEqual(zova_status.MISUSE, ci.zova_database_unbind_store(&.{ .db = db, .member = object_member }));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(zova_database_last_error_message(db)), "1 writers") != null);
    try std.testing.expectEqual(zova_status.MISUSE, ci.zova_database_bind_store(&.{ .db = db, .member = object_member, .path = objects_path }));
    try std.testing.expectEqual(zova_status.OK, ci.zova_database_bind_store(&.{ .db = db, .member = vector_member, .path = vectors_path }));
    try std.testing.expectEqual(zova_status.OK, zova_object_writer_destroy(writer));

    // Not inside an explicit transaction.
    try std.testing.expectEqual(zova_status.OK, zova_database_begin(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.OBJECT_TRANSACTION_ACTIVE, ci.zova_database_bind_store(&.{ .db = db, .member = graph_member, .path = graphs_path }));
    try std.testing.expectEqual(zova_status.OBJECT_TRANSACTION_ACTIVE, ci.zova_database_unbind_store(&.{ .db = db, .member = vector_member }));
    try std.testing.expectEqual(zova_status.OK, zova_database_rollback(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.OK, ci.zova_database_bind_store(&.{ .db = db, .member = graph_member, .path = graphs_path }));
    try std.testing.expectEqual(zova_status.OK, ci.zova_database_bound_store_info(&.{ .db = db, .member = graph_member, .out_info = &info }));
    try std.testing.expectEqualStrings(graphs_path, info.path.?[0..info.path_len]);
    ci.zova_bound_store_info_free(&info);

    // A read-only handle reads the bindings and cannot change them.
    var reader: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_open_with_options(&.{ .path = main_path, .flags = ZOVA_OPEN_READ_ONLY, .busy_timeout_ms = 0, .out_db = &reader, .out_error_message = null }));
    try std.testing.expectEqual(zova_status.OK, ci.zova_database_bound_store_info(&.{ .db = reader, .member = vector_member, .out_info = &info }));
    try std.testing.expectEqualStrings(vectors_path, info.path.?[0..info.path_len]);
    ci.zova_bound_store_info_free(&info);
    try std.testing.expectEqual(zova_status.READ_ONLY, ci.zova_database_bind_store(&.{ .db = reader, .member = vector_member, .path = vectors_path }));
    try std.testing.expectEqual(zova_status.READ_ONLY, ci.zova_database_unbind_store(&.{ .db = reader, .member = vector_member }));
    try std.testing.expectEqual(zova_status.OK, zova_database_close(reader));

    // Unbind leaves the store file alone; binding it again brings the object back.
    try std.testing.expectEqual(zova_status.OK, ci.zova_database_unbind_store(&.{ .db = db, .member = object_member }));
    try std.testing.expect(!try handle.db.hasObject(object_id.bytes));
    try std.testing.expectEqual(zova_status.BOUND_STORE_NOT_FOUND, ci.zova_database_unbind_store(&.{ .db = db, .member = object_member }));
    try std.testing.expectEqual(zova_status.OK, ci.zova_database_bind_store(&.{ .db = db, .member = object_member, .path = objects_path }));
    try std.testing.expect(try handle.db.hasObject(object_id.bytes));

    // Split moves the main database's objects out and reports the counts.
    try std.testing.expectEqual(zova_status.OK, ci.zova_database_unbind_store(&.{ .db = db, .member = object_member }));
    try std.testing.expectEqual(zova_status.OK, zova_object_put(&.{ .db = db, .data = text, .len = text.len, .out_id = &object_id }));
    try std.testing.expectEqual(zova_status.BOUND_STORE_EXISTS, ci.zova_database_bind_store(&.{ .db = db, .member = object_member, .path = objects_path }));
    var split: ci.zova_split_store_result = .{ .vectors = 99 };
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, ci.zova_database_split_store(&.{ .db = db, .member = 9, .path = split_path, .out_result = &split }));
    try std.testing.expectEqual(@as(u64, 0), split.vectors);
    try std.testing.expectEqual(zova_status.OK, ci.zova_database_split_store(&.{ .db = db, .member = object_member, .path = split_path, .out_result = &split }));
    try std.testing.expectEqual(@as(u64, 1), split.objects);
    try std.testing.expect(split.chunks >= 1 and split.manifest_rows >= 1);
    try std.testing.expectEqual(@as(u64, 0), split.vector_collections + split.vectors + split.graphs + split.nodes + split.edges);
    try std.testing.expect(try handle.db.hasObject(object_id.bytes));
    try std.testing.expectEqual(zova_status.OK, ci.zova_database_bound_store_info(&.{ .db = db, .member = object_member, .out_info = &info }));
    try std.testing.expectEqualStrings(split_path, info.path.?[0..info.path_len]);
    ci.zova_bound_store_info_free(&info);
    try std.testing.expectEqual(zova_status.BOUND_STORE_EXISTS, ci.zova_database_split_store(&.{ .db = db, .member = object_member, .path = objects_path, .out_result = null }));
    // A bound role cannot be split, and the result pointer is optional.
    try std.testing.expectEqual(zova_status.BOUND_STORE_EXISTS, ci.zova_database_split_store(&.{ .db = db, .member = vector_member, .path = objects_path }));

    // A CWAL set changes its members while another handle has it open.
    if (@import("database/cwal_set.zig").available) {
        try std.testing.expectEqual(zova_status.OK, ci.zova_database_set_commit_protocol(&.{ .db = db, .protocol = ci.ZOVA_COMMIT_PROTOCOL_CWAL }));
        var other: ?*zova_database = null;
        try std.testing.expectEqual(zova_status.OK, zova_database_open_with_options(&.{ .path = main_path, .flags = 0, .busy_timeout_ms = 0, .out_db = &other, .out_error_message = null }));
        defer _ = zova_database_close(other);
        try std.testing.expectEqual(zova_status.OK, ci.zova_database_unbind_store(&.{ .db = db, .member = graph_member }));
        try std.testing.expectEqual(zova_status.BOUND_STORE_NOT_FOUND, ci.zova_database_bound_store_info(&.{ .db = other, .member = graph_member, .out_info = &info }));
        try std.testing.expectEqual(zova_status.OK, ci.zova_database_bind_store(&.{ .db = db, .member = graph_member, .path = graphs_path }));
        try std.testing.expectEqual(zova_status.OK, ci.zova_database_bound_store_info(&.{ .db = other, .member = graph_member, .out_info = &info }));
        try std.testing.expectEqualStrings(graphs_path, info.path.?[0..info.path_len]);
        ci.zova_bound_store_info_free(&info);
        try std.testing.expectEqual(zova_status.OK, ci.zova_database_unbind_store(&.{ .db = other, .member = graph_member }));

        // A split with a read-only handle open: at its next read, the
        // reader sees the new store and the object moved into it.
        var cwal_reader: ?*zova_database = null;
        try std.testing.expectEqual(zova_status.OK, zova_database_open_with_options(&.{ .path = main_path, .flags = ZOVA_OPEN_READ_ONLY, .busy_timeout_ms = 0, .out_db = &cwal_reader, .out_error_message = null }));
        defer _ = zova_database_close(cwal_reader);
        try std.testing.expectEqual(zova_status.OK, ci.zova_database_unbind_store(&.{ .db = db, .member = object_member }));
        try std.testing.expectEqual(zova_status.BOUND_STORE_NOT_FOUND, ci.zova_database_bound_store_info(&.{ .db = cwal_reader, .member = object_member, .out_info = &info }));
        try std.testing.expectEqual(zova_status.OK, zova_object_put(&.{ .db = db, .data = text, .len = text.len, .out_id = &object_id }));
        try std.testing.expectEqual(zova_status.OK, ci.zova_database_split_store(&.{ .db = db, .member = object_member, .path = cwal_split_path, .out_result = &split }));
        try std.testing.expectEqual(@as(u64, 1), split.objects);
        try std.testing.expectEqual(zova_status.OK, ci.zova_database_bound_store_info(&.{ .db = cwal_reader, .member = object_member, .out_info = &info }));
        try std.testing.expectEqualStrings(cwal_split_path, info.path.?[0..info.path_len]);
        ci.zova_bound_store_info_free(&info);
        try std.testing.expect(try databaseHandleRaw(cwal_reader).?.db.hasObject(object_id.bytes));
    }
}

test "c api migrate writes CWAL by default, plain WAL on request, and explains refusals" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();
    const cwal_available = @import("database/cwal_set.zig").available;

    const Copy = struct {
        fn file(sub: []const u8, fixture: []const u8, name: []const u8) !void {
            const io2 = std.Io.Threaded.global_single_threaded.io();
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io2, fixture, std.testing.allocator, .limited(64 * 1024 * 1024));
            defer std.testing.allocator.free(bytes);
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            const dest = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}/{s}", .{ sub, name });
            try std.Io.Dir.cwd().writeFile(io2, .{ .sub_path = dest, .data = bytes });
        }
    };
    try Copy.file(tmp.sub_path[0..], "tests/fixtures/format-15.zova", "f15.zova");

    var src_buf: [std.fs.max_path_bytes]u8 = undefined;
    const src = try std.fmt.bufPrintSentinel(&src_buf, ".zig-cache/tmp/{s}/f15.zova", .{tmp.sub_path[0..]}, 0);
    const cases = [_]struct { name: []const u8, flags: u32, expected: u32 }{
        .{ .name = "default.zova", .flags = 0, .expected = if (cwal_available) c_api_internal.ZOVA_COMMIT_PROTOCOL_CWAL else c_api_internal.ZOVA_COMMIT_PROTOCOL_PLAIN_WAL },
        .{ .name = "plain.zova", .flags = c_api_internal.ZOVA_MIGRATE_PLAIN_WAL, .expected = c_api_internal.ZOVA_COMMIT_PROTOCOL_PLAIN_WAL },
    };
    for (cases) |case| {
        var dst_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dst = try std.fmt.bufPrintSentinel(&dst_buf, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path[0..], case.name }, 0);
        var msg = zova_message{ .data = null, .len = 0 };
        defer zova_message_free(&msg);
        try std.testing.expectEqual(zova_status.OK, zova_database_migrate(&.{ .source_path = src, .destination_path = dst, .flags = case.flags, .out_error_message = &msg }));
        var db: ?*zova_database = null;
        try std.testing.expectEqual(zova_status.OK, zova_database_open(&.{ .path = dst, .out_db = &db, .out_error_message = null }));
        defer _ = zova_database_close(db);
        var protocol: u32 = 0;
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_commit_protocol(db, &protocol));
        try std.testing.expectEqual(case.expected, protocol);
    }

    // An undefined flag bit is rejected before any work.
    {
        var dst_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dst = try std.fmt.bufPrintSentinel(&dst_buf, ".zig-cache/tmp/{s}/bad-flag.zova", .{tmp.sub_path[0..]}, 0);
        var msg = zova_message{ .data = null, .len = 0 };
        defer zova_message_free(&msg);
        try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, zova_database_migrate(&.{ .source_path = src, .destination_path = dst, .flags = 1 << 2, .out_error_message = &msg }));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, dst, .{}));
    }

    // A plain-WAL source with plain-WAL output is refused with a message that
    // names the alternative.
    {
        var dst_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dst = try std.fmt.bufPrintSentinel(&dst_buf, ".zig-cache/tmp/{s}/again.zova", .{tmp.sub_path[0..]}, 0);
        var plain_buf: [std.fs.max_path_bytes]u8 = undefined;
        const plain = try std.fmt.bufPrintSentinel(&plain_buf, ".zig-cache/tmp/{s}/plain.zova", .{tmp.sub_path[0..]}, 0);
        var msg = zova_message{ .data = null, .len = 0 };
        defer zova_message_free(&msg);
        try std.testing.expectEqual(zova_status.NO_MIGRATION_PATH, zova_database_migrate(&.{ .source_path = plain, .destination_path = dst, .flags = c_api_internal.ZOVA_MIGRATE_PLAIN_WAL, .out_error_message = &msg }));
        try std.testing.expect(std.mem.indexOf(u8, msg.data.?[0..msg.len], "already a Zova 2 database") != null);
    }

    // A torn cwal-1 set is refused with the recovery instructions.
    if (cwal_available) {
        inline for (.{ "cwal1-torn.zova", "cwal1-torn.zova-wal", "cwal1-torn.objects.zova", "cwal1-torn.objects.zova-wal", "cwal1-torn.vectors.zova", "cwal1-torn.vectors.zova-wal" }) |member| {
            try Copy.file(tmp.sub_path[0..], "tests/fixtures/" ++ member, member);
        }
        var torn_buf: [std.fs.max_path_bytes]u8 = undefined;
        const torn = try std.fmt.bufPrintSentinel(&torn_buf, ".zig-cache/tmp/{s}/cwal1-torn.zova", .{tmp.sub_path[0..]}, 0);
        var dst_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dst = try std.fmt.bufPrintSentinel(&dst_buf, ".zig-cache/tmp/{s}/torn-out.zova", .{tmp.sub_path[0..]}, 0);
        var msg = zova_message{ .data = null, .len = 0 };
        defer zova_message_free(&msg);
        try std.testing.expectEqual(zova_status.NO_MIGRATION_PATH, zova_database_migrate(&.{ .source_path = torn, .destination_path = dst, .flags = c_api_internal.ZOVA_MIGRATE_PLAIN_WAL, .out_error_message = &msg }));
        try std.testing.expect(std.mem.indexOf(u8, msg.data.?[0..msg.len], "unrecovered transactions") != null);
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, dst, .{}));
    }
}

test "c api enables and disables replication and validates the request (#366)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/source.zova", .{tmp.sub_path[0..]}, 0);

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, createPlainC(db_path, &db));
    defer _ = zova_database_close(db);
    const handle = databaseHandleRaw(db).?;

    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_enable_replication(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_enable_replication(&.{ .db = null }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_disable_replication(null));
    // Option validation comes first, on any set.
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_enable_replication(&.{ .db = db, .options = &.{ .policy = 4 } }));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(zova_database_last_error_message(db)), "unknown replication policy") != null);

    if (!@import("database/cwal_set.zig").available) {
        try std.testing.expectEqual(zova_status.UNSUPPORTED_ZOVA_VERSION, c_api_internal.zova_database_enable_replication(&.{ .db = db }));
        return;
    }
    // A plain WAL set: enable CWAL first.
    try std.testing.expectEqual(zova_status.MISUSE, c_api_internal.zova_database_enable_replication(&.{ .db = db }));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(zova_database_last_error_message(db)), "enable CWAL first") != null);
    try std.testing.expectEqual(zova_status.MISUSE, c_api_internal.zova_database_disable_replication(db));

    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_set_commit_protocol(&.{ .db = db, .protocol = c_api_internal.ZOVA_COMMIT_PROTOCOL_CWAL }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "create table rows(x); insert into rows values(1)" }));
    // Disabling a CWAL set without replication does nothing.
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_disable_replication(db));

    // Enabling reopens the connection: no live child handles.
    var stmt: ?*zova_statement = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_prepare(&.{ .db = db, .sql = "select x from rows", .out_statement = &stmt }));
    try std.testing.expectEqual(zova_status.MISUSE, c_api_internal.zova_database_enable_replication(&.{ .db = db }));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(zova_database_last_error_message(db)), "cannot enable replication with live child handles: 1 statements") != null);
    try std.testing.expectEqual(zova_status.OK, zova_statement_finalize(stmt));
    try std.testing.expect(!handle.db.replicationEnabled());

    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_enable_replication(&.{ .db = db, .options = &.{ .policy = c_api_internal.ZOVA_REPLICATION_POLICY_RETAIN, .copy_lag_limit_bytes = 1 << 20 } }));
    try std.testing.expect(handle.db.replicationEnabled());
    // Enabling an enabled set does nothing.
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_enable_replication(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "insert into rows values(2)" }));

    try std.testing.expectEqual(zova_status.OK, zova_database_prepare(&.{ .db = db, .sql = "select x from rows", .out_statement = &stmt }));
    try std.testing.expectEqual(zova_status.MISUSE, c_api_internal.zova_database_disable_replication(db));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(zova_database_last_error_message(db)), "cannot disable replication") != null);
    try std.testing.expectEqual(zova_status.OK, zova_statement_finalize(stmt));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_disable_replication(db));
    try std.testing.expect(!handle.db.replicationEnabled());
    try std.testing.expectEqual(zova.Database.CommitProtocol.cwal, handle.db.commitProtocol());
}

test "c api standby handle: create, open, receive, apply, positions and the standby role (#366)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = std.testing.allocator;
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer a.free(dir);
    const source_path = try std.fmt.allocPrintSentinel(a, "{s}/source.zova", .{dir}, 0);
    defer a.free(source_path);
    const bootstrap = try std.fmt.allocPrintSentinel(a, "{s}/bootstrap", .{dir}, 0);
    defer a.free(bootstrap);
    const standby_path = try std.fmt.allocPrintSentinel(a, "{s}/standby.zova", .{dir}, 0);
    defer a.free(standby_path);

    var message: zova_message = .{ .data = null, .len = 0 };
    defer zova_message_free(&message);
    var standby: ?*c_api_internal.zova_standby = null;
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_standby_create(&.{ .path = null, .bootstrap_dir = bootstrap, .out_error_message = &message }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_standby_open(&.{ .path = standby_path, .out_standby = null }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_standby_receive(&.{ .standby = null }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_standby_apply(&.{ .standby = null }));

    if (!@import("database/cwal_set.zig").available) {
        try std.testing.expectEqual(zova_status.UNSUPPORTED_ZOVA_VERSION, c_api_internal.zova_standby_open(&.{ .path = standby_path, .out_standby = &standby }));
        return;
    }
    // Nothing at the path, and no bootstrap.
    try std.testing.expectEqual(zova_status.REPLICATION_NEEDS_BOOTSTRAP, c_api_internal.zova_standby_open(&.{ .path = standby_path, .out_standby = &standby, .out_error_message = &message }));
    try std.testing.expect(standby == null);
    try std.testing.expect(std.mem.indexOf(u8, message.data.?[0..message.len], "create it again from a bootstrap") != null);
    try std.testing.expectEqual(zova_status.REPLICATION_NEEDS_BOOTSTRAP, c_api_internal.zova_standby_create(&.{ .path = standby_path, .bootstrap_dir = bootstrap, .out_error_message = &message }));

    // A bootstrap at k = 0: a checkpointed main image and its position.
    // The source is a CWAL set, so its image carries the commit-marker table.
    var source: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_create_with_options(&.{ .path = source_path, .page_size = 0, .out_db = &source, .out_error_message = null, .commit_protocol = c_api_internal.ZOVA_COMMIT_PROTOCOL_CWAL }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = source, .sql = "create table rows(x); insert into rows values(1)" }));
    var checkpoint: c_api_internal.zova_checkpoint_result = .{};
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_checkpoint(&.{ .db = source, .mode = c_api_internal.ZOVA_CHECKPOINT_TRUNCATE, .out_result = &checkpoint }));
    try std.testing.expectEqual(zova_status.OK, zova_database_close(source));
    const io = std.Io.Threaded.global_single_threaded.io();
    const image = try std.Io.Dir.cwd().readFileAlloc(io, source_path, a, .unlimited);
    defer a.free(image);
    try std.Io.Dir.cwd().createDir(std.Io.Threaded.global_single_threaded.io(), bootstrap, .default_dir);
    var name_buffer: [std.fs.max_path_bytes]u8 = undefined;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name_buffer, "{s}/0.zova", .{bootstrap}), .data = image });
    const page_size: u32 = std.mem.readInt(u16, image[16..18], .big);
    const sidecar = @import("replication_sidecar.zig");
    const history_id: [16]u8 = .{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32, 0x10 };
    var record: sidecar.Record = .{ .history_id = history_id, .k = 0, .cut_generation = 0, .cut = .{} };
    record.cut.members[0] = .{ .slot = 0, .incarnation = 1, .page_size = page_size, .db_pages = @intCast(image.len / page_size) };
    record.cut.len = 1;
    var position_bytes: [sidecar.record_slot_len]u8 = undefined;
    sidecar.encodeBootstrapPosition(&record, &position_bytes);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name_buffer, "{s}/position", .{bootstrap}), .data = &position_bytes });
    // Its open set (#414): none.
    const replication_format = @import("replication_format.zig");
    var prepared_bytes: [replication_format.bootstrapPreparedLen(&.{})]u8 = undefined;
    replication_format.encodeBootstrapPrepared(history_id, 0, &.{}, &prepared_bytes);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name_buffer, "{s}/prepared", .{bootstrap}), .data = &prepared_bytes });

    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_create(&.{ .path = standby_path, .bootstrap_dir = bootstrap, .out_error_message = &message }));
    try std.testing.expectEqual(zova_status.DESTINATION_EXISTS, c_api_internal.zova_standby_create(&.{ .path = standby_path, .bootstrap_dir = bootstrap, .out_error_message = &message }));

    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_open(&.{ .path = standby_path, .out_standby = &standby, .out_error_message = &message }));
    {
        defer std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_close(standby)) catch unreachable;
        var second: ?*c_api_internal.zova_standby = null;
        try std.testing.expectEqual(zova_status.BUSY, c_api_internal.zova_standby_open(&.{ .path = standby_path, .out_standby = &second }));
        try std.testing.expect(second == null);

        var received: c_api_internal.zova_replication_position = .{};
        var applied: c_api_internal.zova_replication_position = .{};
        try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_standby_positions(standby, null, null));
        var open_records: u32 = 99;
        try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_standby_open_prepared_records(null, &open_records));
        try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_standby_open_prepared_records(standby, null));
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_open_prepared_records(standby, &open_records));
        try std.testing.expectEqual(@as(u32, 0), open_records);
        var xids: [1]c_api_internal.zova_prepared_xid = undefined;
        var xid_count: usize = 99;
        try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_standby_open_prepared_xids(null, &xids, xids.len, &xid_count));
        try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_standby_open_prepared_xids(standby, &xids, xids.len, null));
        try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_standby_open_prepared_xids(standby, null, 1, &xid_count));
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_open_prepared_xids(standby, &xids, xids.len, &xid_count));
        try std.testing.expectEqual(@as(usize, 0), xid_count);
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_positions(standby, &received, &applied));
        try std.testing.expectEqualStrings("0123456789abcdeffedcba9876543210", &received.history_id);
        try std.testing.expectEqualStrings("0123456789abcdeffedcba9876543210", &applied.history_id);
        try std.testing.expectEqual(@as(u64, 0), received.k);
        try std.testing.expectEqual(@as(u64, 0), applied.k);
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_positions(standby, null, &applied));

        const garbage = "not an envelope at all";
        try std.testing.expectEqual(zova_status.REPLICATION_ENVELOPE_CORRUPT, c_api_internal.zova_standby_receive(&.{ .standby = standby, .data = garbage.ptr, .len = garbage.len, .out_error_message = &message }));
        try std.testing.expect(std.mem.indexOf(u8, message.data.?[0..message.len], "envelope") != null);
        try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_standby_receive(&.{ .standby = standby, .data = null, .len = 4 }));

        var count: u64 = 99;
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_apply(&.{ .standby = standby, .max_envelopes = 0, .out_applied = &count }));
        try std.testing.expectEqual(@as(u64, 0), count);
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_apply(&.{ .standby = standby }));
    }

    // Ordinary handles: read-write is refused, read-only works.
    var refused: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.REPLICATION_STANDBY, zova_database_open(&.{ .path = standby_path, .out_db = &refused, .out_error_message = &message }));
    try std.testing.expect(refused == null);
    try std.testing.expect(std.mem.indexOf(u8, message.data.?[0..message.len], "open it read-only or promote it") != null);
    var reader: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_open_with_options(&.{ .path = standby_path, .flags = ZOVA_OPEN_READ_ONLY, .busy_timeout_ms = 0, .out_db = &reader, .out_error_message = &message }));
    defer _ = zova_database_close(reader);
    var stmt: ?*zova_statement = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_prepare(&.{ .db = reader, .sql = "select count(*) from rows", .out_statement = &stmt }));
    try std.testing.expectEqual(zova_status.OK, zova_statement_finalize(stmt));
}

const StandbyWaiter = struct {
    standby: ?*c_api_internal.zova_standby,
    token: c_api_internal.zova_replication_token,
    status: zova_status = .OK,
    reached: u8 = 7,

    fn run(self: *StandbyWaiter) void {
        self.status = c_api_internal.zova_standby_wait(&.{ .standby = self.standby, .token = &self.token, .which = c_api_internal.ZOVA_STANDBY_APPLIED, .timeout_ms = c_api_internal.ZOVA_STANDBY_WAIT_FOREVER, .out_reached = &self.reached });
    }
};

fn shipEnvelopes(db: ?*zova_database, standby: ?*c_api_internal.zova_standby, history_id: [c_api_internal.ZOVA_REPLICATION_HISTORY_ID_LEN]u8, from: u64, through: u64) !void {
    var k = from;
    while (k <= through) : (k += 1) {
        var buffer: zova_buffer = .{ .data = null, .len = 0 };
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_read_envelope(&.{ .db = db, .history_id = history_id, .k = k, .out_buffer = &buffer }));
        defer zova_buffer_free(&buffer);
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_receive(&.{ .standby = standby, .data = buffer.data, .len = buffer.len }));
    }
}

test "c api prepared transactions (#410)" {
    const xid: c_api_internal.zova_prepared_xid = .{ .bytes = @splat(0x41) };
    const zero: c_api_internal.zova_prepared_xid = .{};
    var outcome: u32 = 99;
    var resolution: c_api_internal.zova_prepared_resolution = .{};
    var token: c_api_internal.zova_replication_token = .{ .bytes = @splat(7) };
    var token_state: u32 = 99;
    var forgotten: u8 = 7;
    var count: usize = 0;
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_begin_preparable(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_prepare_transaction(null, &xid, &token, &token_state));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_resolve_prepared(null, &xid, c_api_internal.ZOVA_PREPARED_COMMIT, null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_prepared_outcome(null, &xid, &outcome));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_forget_prepared(null, &xid, null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_prepared_list(null, null, 0, &count));
    if (!@import("database/cwal_set.zig").available) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = std.testing.allocator;
    const path = try std.fmt.allocPrintSentinel(a, ".zig-cache/tmp/{s}/prepared.zova", .{tmp.sub_path[0..]}, 0);
    defer a.free(path);
    const plain_path = try std.fmt.allocPrintSentinel(a, ".zig-cache/tmp/{s}/plain.zova", .{tmp.sub_path[0..]}, 0);
    defer a.free(plain_path);

    const main_member = [_]c_api_internal.zova_prepared_member{.{ .member = c_api_internal.ZOVA_PROGRESS_MEMBER_MAIN }};
    // Plain WAL has no prepared transactions.
    var plain: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_create_with_options(&.{ .path = plain_path, .page_size = 0, .out_db = &plain, .out_error_message = null, .commit_protocol = c_api_internal.ZOVA_COMMIT_PROTOCOL_PLAIN_WAL }));
    defer _ = zova_database_close(plain);
    try std.testing.expectEqual(zova_status.MISUSE, c_api_internal.zova_database_begin_preparable(&.{ .db = plain, .writes = &main_member, .write_count = 1 }));

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_create_with_options(&.{ .path = path, .page_size = 0, .out_db = &db, .out_error_message = null, .commit_protocol = c_api_internal.ZOVA_COMMIT_PROTOCOL_CWAL }));
    defer _ = zova_database_close(db);
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "create table rows(x)" }));

    // A scope needs a write, and only known members.
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_begin_preparable(&.{ .db = db, .reads = &main_member, .read_count = 1 }));
    const bad_member = [_]c_api_internal.zova_prepared_member{.{ .member = 9 }};
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_begin_preparable(&.{ .db = db, .writes = &bad_member, .write_count = 1 }));
    const missing_store = [_]c_api_internal.zova_prepared_member{.{ .member = c_api_internal.ZOVA_PROGRESS_MEMBER_VECTOR_STORE, .name = "nowhere" }};
    try std.testing.expectEqual(zova_status.BOUND_STORE_NOT_FOUND, c_api_internal.zova_database_begin_preparable(&.{ .db = db, .writes = &missing_store, .write_count = 1 }));
    // Prepare needs a preparable transaction.
    try std.testing.expectEqual(zova_status.MISUSE, c_api_internal.zova_database_prepare_transaction(db, &xid, &token, &token_state));
    try std.testing.expectEqual(c_api_internal.ZOVA_PREPARED_TOKEN_UNAVAILABLE, token_state);

    // An all-zero id ends the transaction with nothing prepared.
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_begin_preparable(&.{ .db = db, .writes = &main_member, .write_count = 1 }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "insert into rows values(1)" }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_prepare_transaction(db, &zero, null, null));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_prepared_list(db, null, 0, &count));
    try std.testing.expectEqual(@as(usize, 0), count);

    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_begin_preparable(&.{ .db = db, .writes = &main_member, .write_count = 1 }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "insert into rows values(2)" }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_prepare_transaction(db, &xid, &token, &token_state));
    // No history: nothing to wait for.
    try std.testing.expectEqual(c_api_internal.ZOVA_PREPARED_TOKEN_NOT_REPLICATED, token_state);
    try std.testing.expectEqual(c_api_internal.zova_replication_token{}, token);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_prepared_outcome(db, &xid, &outcome));
    try std.testing.expectEqual(c_api_internal.ZOVA_PREPARED_OUTCOME_PREPARED, outcome);
    var listed: [2]c_api_internal.zova_prepared_transaction = undefined;
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_prepared_list(db, &listed, listed.len, &count));
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqualSlices(u8, &xid.bytes, &listed[0].xid.bytes);
    try std.testing.expectEqual(@as(u8, 1), listed[0].installed);

    // Held: a write to main is refused at once.
    try std.testing.expectEqual(zova_status.BUSY, zova_database_exec(&.{ .db = db, .sql = "insert into rows values(3)" }));
    // An unresolved prepared transaction is never forgotten.
    try std.testing.expectEqual(zova_status.BUSY, c_api_internal.zova_database_forget_prepared(db, &xid, &forgotten));

    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_resolve_prepared(db, &xid, 0, &resolution));
    try std.testing.expectEqual(c_api_internal.ZOVA_PREPARED_TOKEN_UNAVAILABLE, resolution.token_state);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_resolve_prepared(db, &xid, c_api_internal.ZOVA_PREPARED_COMMIT, &resolution));
    try std.testing.expectEqual(c_api_internal.ZOVA_PREPARED_OUTCOME_COMMITTED, resolution.outcome);
    try std.testing.expectEqual(@as(u8, 1), resolution.recorded);
    try std.testing.expectEqual(c_api_internal.ZOVA_PREPARED_TOKEN_NOT_REPLICATED, resolution.token_state);
    try std.testing.expectEqual(c_api_internal.zova_replication_token{}, resolution.token);
    // The opposite decision changes nothing and returns the recorded one.
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_resolve_prepared(db, &xid, c_api_internal.ZOVA_PREPARED_ABORT, &resolution));
    try std.testing.expectEqual(c_api_internal.ZOVA_PREPARED_OUTCOME_COMMITTED, resolution.outcome);
    try std.testing.expectEqual(@as(u8, 0), resolution.recorded);
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "insert into rows values(3)" }));
    // A recorded id is in use.
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_begin_preparable(&.{ .db = db, .writes = &main_member, .write_count = 1 }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "insert into rows values(4)" }));
    try std.testing.expectEqual(zova_status.PREPARED_ID_IN_USE, c_api_internal.zova_database_prepare_transaction(db, &xid, null, null));

    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_forget_prepared(db, &xid, &forgotten));
    try std.testing.expectEqual(@as(u8, 1), forgotten);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_prepared_outcome(db, &xid, &outcome));
    try std.testing.expectEqual(c_api_internal.ZOVA_PREPARED_OUTCOME_UNKNOWN, outcome);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_forget_prepared(db, &xid, &forgotten));
    try std.testing.expectEqual(@as(u8, 0), forgotten);
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_prepared_outcome(db, &zero, &outcome));

    // Resolved before the set replicated.
    const earlier: c_api_internal.zova_prepared_xid = .{ .bytes = @splat(0x42) };
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_begin_preparable(&.{ .db = db, .writes = &main_member, .write_count = 1 }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "insert into rows values(5)" }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_prepare_transaction(db, &earlier, null, null));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_resolve_prepared(db, &earlier, c_api_internal.ZOVA_PREPARED_COMMIT, &resolution));
    try std.testing.expectEqual(c_api_internal.ZOVA_PREPARED_TOKEN_NOT_REPLICATED, resolution.token_state);

    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_enable_replication(&.{ .db = db }));
    // Its retry now has a token of the new history.
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_resolve_prepared(db, &earlier, c_api_internal.ZOVA_PREPARED_ABORT, &resolution));
    try std.testing.expectEqual(c_api_internal.ZOVA_PREPARED_OUTCOME_COMMITTED, resolution.outcome);
    try std.testing.expectEqual(@as(u8, 0), resolution.recorded);
    try std.testing.expectEqual(c_api_internal.ZOVA_PREPARED_TOKEN_AVAILABLE, resolution.token_state);
    var covered: c_api_internal.zova_replication_position = .{};
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_replication_token_position(&resolution.token, &covered));
    var source: c_api_internal.zova_replication_position = .{};
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_history_position(db, &source));
    try std.testing.expectEqualStrings(&source.history_id, &covered.history_id);
    // An unknown id resolved nothing, so no token covers it.
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_resolve_prepared(db, &xid, c_api_internal.ZOVA_PREPARED_ABORT, &resolution));
    try std.testing.expectEqual(c_api_internal.ZOVA_PREPARED_OUTCOME_UNKNOWN, resolution.outcome);
    try std.testing.expectEqual(c_api_internal.ZOVA_PREPARED_TOKEN_UNAVAILABLE, resolution.token_state);
    try std.testing.expectEqual(c_api_internal.zova_replication_token{}, resolution.token);

    // A prepare on the replicating set: its own token, and it is open in the
    // history from the next cut (an export makes one).
    const replicated: c_api_internal.zova_prepared_xid = .{ .bytes = @splat(0x43) };
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_begin_preparable(&.{ .db = db, .writes = &main_member, .write_count = 1 }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "insert into rows values(6)" }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_prepare_transaction(db, &replicated, &token, &token_state));
    try std.testing.expectEqual(c_api_internal.ZOVA_PREPARED_TOKEN_AVAILABLE, token_state);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_replication_token_position(&token, &covered));
    try std.testing.expectEqualStrings(&source.history_id, &covered.history_id);
    const bootstrap = try std.fmt.allocPrintSentinel(a, ".zig-cache/tmp/{s}/bootstrap", .{tmp.sub_path[0..]}, 0);
    defer a.free(bootstrap);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_export_bootstrap(&.{ .db = db, .dest_dir = bootstrap, .out_position = &source }));
    try std.testing.expect(source.k >= covered.k);
    var status: c_api_internal.zova_replication_status = .{};
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_replication_status(&.{ .db = db, .out_status = &status }));
    try std.testing.expectEqual(@as(u32, 1), status.open_prepared_records);
    try std.testing.expectEqual(@as(u32, 0), status.retired_prepared_sidecars);
    // A standby of that bootstrap lists it (#605).
    const standby_path = try std.fmt.allocPrintSentinel(a, ".zig-cache/tmp/{s}/standby.zova", .{tmp.sub_path[0..]}, 0);
    defer a.free(standby_path);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_create(&.{ .path = standby_path, .bootstrap_dir = bootstrap }));
    var standby: ?*c_api_internal.zova_standby = null;
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_open(&.{ .path = standby_path, .out_standby = &standby }));
    var open_count: usize = 0;
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_open_prepared_xids(standby, null, 0, &open_count));
    try std.testing.expectEqual(@as(usize, 1), open_count);
    var open_xids: [2]c_api_internal.zova_prepared_xid = @splat(.{ .bytes = @splat(0) });
    open_count = 0;
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_open_prepared_xids(standby, &open_xids, open_xids.len, &open_count));
    try std.testing.expectEqual(@as(usize, 1), open_count);
    try std.testing.expectEqual(replicated, open_xids[0]);
    try std.testing.expectEqual(zero, open_xids[1]);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_close(standby));
    // A disable is refused while it is outstanding; a re-mint keeps it
    // (#489). It stays prepared.
    try std.testing.expectEqual(zova_status.BUSY, c_api_internal.zova_database_disable_replication(db));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_remint_history(db));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_prepared_outcome(db, &replicated, &outcome));
    try std.testing.expectEqual(c_api_internal.ZOVA_PREPARED_OUTCOME_PREPARED, outcome);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_resolve_prepared(db, &replicated, c_api_internal.ZOVA_PREPARED_COMMIT, &resolution));
    try std.testing.expectEqual(c_api_internal.ZOVA_PREPARED_OUTCOME_COMMITTED, resolution.outcome);
    try std.testing.expectEqual(@as(u8, 1), resolution.recorded);
    try std.testing.expectEqual(c_api_internal.ZOVA_PREPARED_TOKEN_AVAILABLE, resolution.token_state);
}

test "c api commit tokens, standby waits and promotion (#364, #365, #366)" {
    var message: zova_message = .{ .data = null, .len = 0 };
    defer zova_message_free(&message);
    var token: c_api_internal.zova_replication_token = .{};
    var position: c_api_internal.zova_replication_position = .{};
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_commit_token(null, &token));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_replication_token_position(null, &position));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_replication_token_position(&token, null));
    // An all-zero token has no version.
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_replication_token_position(&token, &position));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_standby_wait(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_standby_wait(&.{ .standby = null, .token = &token }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_standby_promote(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_standby_promote(&.{ .standby = null }));
    if (!@import("database/cwal_set.zig").available) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = std.testing.allocator;
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer a.free(dir);
    const source_path = try std.fmt.allocPrintSentinel(a, "{s}/source.zova", .{dir}, 0);
    defer a.free(source_path);
    const bootstrap = try std.fmt.allocPrintSentinel(a, "{s}/bootstrap", .{dir}, 0);
    defer a.free(bootstrap);
    const standby_path = try std.fmt.allocPrintSentinel(a, "{s}/standby.zova", .{dir}, 0);
    defer a.free(standby_path);

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_create_with_options(&.{ .path = source_path, .page_size = 0, .out_db = &db, .out_error_message = null, .commit_protocol = c_api_internal.ZOVA_COMMIT_PROTOCOL_CWAL }));
    defer _ = zova_database_close(db);
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "create table rows(x); insert into rows values(1)" }));
    // A set without replication has no tokens.
    try std.testing.expectEqual(zova_status.MISUSE, c_api_internal.zova_database_commit_token(db, &token));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_enable_replication(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_commit_token(db, null));
    // Main's adoption of the new history (#402) is its first commit, not
    // yet cut: k 1.
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_commit_token(db, &token));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_replication_token_position(&token, &position));
    try std.testing.expectEqual(@as(u64, 1), position.k);
    try std.testing.expectEqual(@as(u8, 1), token.bytes[0]);
    var source_position: c_api_internal.zova_replication_position = .{};
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_history_position(db, &source_position));
    try std.testing.expectEqualStrings(&source_position.history_id, &position.history_id);
    // Inside an open transaction a token would not cover its writes.
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "begin; insert into rows values(2)" }));
    try std.testing.expectEqual(zova_status.OBJECT_TRANSACTION_ACTIVE, c_api_internal.zova_database_commit_token(db, &token));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "commit" }));

    // The bootstrap: a cut of the live source, registering standby "s1".
    var exporter = try zova.Database.open(source_path);
    defer exporter.deinit();
    var exported: c_api_internal.zova_replication_position = .{};
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_export_bootstrap(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_export_bootstrap(&.{ .db = db, .dest_dir = bootstrap, .out_position = null }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "begin" }));
    try std.testing.expectEqual(zova_status.OBJECT_TRANSACTION_ACTIVE, c_api_internal.zova_database_export_bootstrap(&.{ .db = db, .dest_dir = bootstrap, .standby_name = "s1", .out_position = &exported }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "commit" }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_export_bootstrap(&.{ .db = db, .dest_dir = bootstrap, .standby_name = "s1", .out_position = &exported }));
    try std.testing.expectEqualStrings(&source_position.history_id, &exported.history_id);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_create(&.{ .path = standby_path, .bootstrap_dir = bootstrap, .out_error_message = &message }));

    // A commit after the export, its token, and the cut that holds it.
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "insert into rows values(3)" }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_commit_token(db, &token));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_replication_token_position(&token, &position));
    try std.testing.expectEqual(exported.k + 1, position.k);
    const last = try @import("database/cwal_set.zig").replicationCut(exporter.cwal_conn.?);
    try std.testing.expect(last >= position.k);

    var standby: ?*c_api_internal.zova_standby = null;
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_open(&.{ .path = standby_path, .out_standby = &standby, .out_error_message = &message }));
    var reached: u8 = 7;
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_standby_wait(&.{ .standby = standby, .token = &token, .which = 2 }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_wait(&.{ .standby = standby, .token = &token, .which = c_api_internal.ZOVA_STANDBY_RECEIVED, .timeout_ms = 0, .out_reached = &reached }));
    try std.testing.expectEqual(@as(u8, 0), reached);
    // A token of another history.
    var foreign = token;
    foreign.bytes[16] ^= 0xff;
    try std.testing.expectEqual(zova_status.REPLICATION_HISTORY_MISMATCH, c_api_internal.zova_standby_wait(&.{ .standby = standby, .token = &foreign, .timeout_ms = 0, .out_error_message = &message }));
    var bad_version = token;
    bad_version.bytes[0] = 2;
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_standby_wait(&.{ .standby = standby, .token = &bad_version, .timeout_ms = 0 }));

    try shipEnvelopes(db, standby, source_position.history_id, exported.k + 1, last);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_wait(&.{ .standby = standby, .token = &token, .which = c_api_internal.ZOVA_STANDBY_RECEIVED, .timeout_ms = 1000, .out_reached = &reached }));
    try std.testing.expectEqual(@as(u8, 1), reached);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_wait(&.{ .standby = standby, .token = &token, .which = c_api_internal.ZOVA_STANDBY_APPLIED, .timeout_ms = 10, .out_reached = &reached }));
    try std.testing.expectEqual(@as(u8, 0), reached);
    // A waiting thread sees the apply.
    {
        var waiter: StandbyWaiter = .{ .standby = standby, .token = token };
        const thread = try std.Thread.spawn(.{}, StandbyWaiter.run, .{&waiter});
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_apply(&.{ .standby = standby }));
        thread.join();
        try std.testing.expectEqual(zova_status.OK, waiter.status);
        try std.testing.expectEqual(@as(u8, 1), waiter.reached);
    }
    // Acknowledge what the standby holds, then forget it.
    {
        var received: c_api_internal.zova_replication_position = .{};
        var applied: c_api_internal.zova_replication_position = .{};
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_positions(standby, &received, &applied));
        try std.testing.expectEqual(last, applied.k);
        try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_acknowledge_standby(null));
        try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_acknowledge_standby(&.{ .db = db, .standby_name = null, .received = received, .applied = applied }));
        var not_hex = received;
        not_hex.history_id[0] = 'z';
        try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_acknowledge_standby(&.{ .db = db, .standby_name = "s1", .received = not_hex, .applied = applied }));
        var other = received;
        other.history_id[0] = if (other.history_id[0] == 'a') 'b' else 'a';
        try std.testing.expectEqual(zova_status.REPLICATION_HISTORY_MISMATCH, c_api_internal.zova_database_acknowledge_standby(&.{ .db = db, .standby_name = "s1", .received = other, .applied = other }));
        var behind = received;
        behind.k -= 1;
        try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_acknowledge_standby(&.{ .db = db, .standby_name = "s1", .received = behind, .applied = applied }));
        try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_acknowledge_standby(&.{ .db = db, .standby_name = "", .received = received, .applied = applied }));
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_acknowledge_standby(&.{ .db = db, .standby_name = "s1", .received = received, .applied = applied }));
        try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_forget_standby(db, null));
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_forget_standby(db, "s1"));
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_forget_standby(db, "never-registered"));
    }
    // A wait blocked when the handle closes returns ZOVA_MISUSE.
    {
        try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "insert into rows values(4)" }));
        var later: c_api_internal.zova_replication_token = .{};
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_commit_token(db, &later));
        var waiter: StandbyWaiter = .{ .standby = standby, .token = later };
        const thread = try std.Thread.spawn(.{}, StandbyWaiter.run, .{&waiter});
        try std.Io.sleep(std.Io.Threaded.global_single_threaded.io(), .fromMilliseconds(20), .awake);
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_close(standby));
        thread.join();
        try std.testing.expectEqual(zova_status.MISUSE, waiter.status);
        try std.testing.expectEqual(@as(u8, 0), waiter.reached);
    }

    // Promotion returns the old history's last applied position, frees the
    // handle, and leaves a writable set without replication.
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_open(&.{ .path = standby_path, .out_standby = &standby, .out_error_message = &message }));
    var promoted: c_api_internal.zova_replication_position = .{};
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_standby_promote(&.{ .standby = standby, .out_position = &promoted, .out_error_message = &message }));
    try std.testing.expectEqualStrings(&source_position.history_id, &promoted.history_id);
    try std.testing.expectEqual(last, promoted.k);
    var writer: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_open(&.{ .path = standby_path, .out_db = &writer, .out_error_message = &message }));
    defer _ = zova_database_close(writer);
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = writer, .sql = "insert into rows values(5)" }));
    try std.testing.expectEqual(zova_status.MISUSE, c_api_internal.zova_database_commit_token(writer, &token));
}

const ProducerRunner = struct {
    producer: ?*c_api_internal.zova_producer,
    status: zova_status = .OK,

    fn run(self: *ProducerRunner) void {
        self.status = c_api_internal.zova_producer_run(&.{ .producer = self.producer });
    }
};

fn historyPositionK(db: ?*zova_database) !u64 {
    var position: c_api_internal.zova_replication_position = .{};
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_history_position(db, &position));
    return position.k;
}

test "c api replication options, status, producer, envelopes, invalidation and remint (#366)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = std.testing.allocator;
    const dir = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer a.free(dir);
    const source_path = try std.fmt.allocPrintSentinel(a, "{s}/source.zova", .{dir}, 0);
    defer a.free(source_path);

    var message: zova_message = .{ .data = null, .len = 0 };
    defer zova_message_free(&message);
    var producer: ?*c_api_internal.zova_producer = null;
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_producer_open(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_producer_open(&.{ .path = source_path, .out_producer = null }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_producer_run(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_producer_stop(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_producer_close(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_replication_status(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_set_replication_options(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_read_envelope(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_remint_history(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_history_position(null, null));

    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, createPlainC(source_path, &db));
    defer _ = zova_database_close(db);
    var status: c_api_internal.zova_replication_status = .{ .enabled = 9 };
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_replication_status(&.{ .db = db, .out_status = null }));
    // Any handle reports a status: a set without replication is not enabled.
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_replication_status(&.{ .db = db, .out_status = &status }));
    try std.testing.expectEqual(@as(u8, 0), status.enabled);
    try std.testing.expectEqualStrings("00000000000000000000000000000000", &status.history_id);
    if (!@import("database/cwal_set.zig").available) {
        try std.testing.expectEqual(zova_status.UNSUPPORTED_ZOVA_VERSION, c_api_internal.zova_producer_open(&.{ .path = source_path, .out_producer = &producer }));
        return;
    }
    try std.testing.expectEqual(zova_status.MISUSE, c_api_internal.zova_database_set_replication_options(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.MISUSE, c_api_internal.zova_database_remint_history(db));
    var position: c_api_internal.zova_replication_position = .{};
    try std.testing.expectEqual(zova_status.MISUSE, c_api_internal.zova_database_history_position(db, &position));
    try std.testing.expectEqual(zova_status.MISUSE, c_api_internal.zova_producer_open(&.{ .path = source_path, .out_producer = &producer, .out_error_message = &message }));
    try std.testing.expect(producer == null);

    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_set_commit_protocol(&.{ .db = db, .protocol = c_api_internal.ZOVA_COMMIT_PROTOCOL_CWAL }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "create table rows(x); insert into rows values(1)" }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_enable_replication(&.{ .db = db, .options = &.{ .min_cut_interval_ms = 5 } }));

    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_replication_status(&.{ .db = db, .out_status = &status }));
    try std.testing.expectEqual(@as(u8, 1), status.enabled);
    try std.testing.expectEqual(@as(u8, 0), status.producer_running);
    try std.testing.expectEqual(@as(u8, 0), status.invalidated);
    try std.testing.expectEqual(c_api_internal.ZOVA_REPLICATION_REASON_NONE, status.invalidation_reason);
    try std.testing.expectEqual(@as(u64, 0), status.last_k);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_history_position(db, &position));
    try std.testing.expectEqualStrings(&status.history_id, &position.history_id);
    try std.testing.expectEqual(@as(u64, 0), position.k);
    const first_history = position.history_id;

    // Options: an unknown policy is refused; the cut interval is accepted.
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_set_replication_options(&.{ .db = db, .options = &.{ .policy = 7 } }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_set_replication_options(&.{ .db = db, .options = &.{ .policy = c_api_internal.ZOVA_REPLICATION_POLICY_RETAIN, .min_cut_interval_ms = 5 } }));

    // Envelope reads before the first cut and with bad ids.
    var buffer: zova_buffer = .{ .data = null, .len = 0 };
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_read_envelope(&.{ .db = db, .history_id = first_history, .k = 1, .out_buffer = null }));
    try std.testing.expectEqual(zova_status.REPLICATION_ENVELOPE_NOT_READY, c_api_internal.zova_database_read_envelope(&.{ .db = db, .history_id = first_history, .k = 1, .out_buffer = &buffer }));
    try std.testing.expect(buffer.data == null);
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_read_envelope(&.{ .db = db, .history_id = "not hexadecimal at all, 32 chars"[0..32].*, .k = 1, .out_buffer = &buffer }));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(zova_database_last_error_message(db)), "32 hexadecimal") != null);
    try std.testing.expectEqual(zova_status.REPLICATION_HISTORY_MISMATCH, c_api_internal.zova_database_read_envelope(&.{ .db = db, .history_id = @splat('0'), .k = 1, .out_buffer = &buffer }));

    // The producer: one per set; it cuts commits into envelopes.
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_producer_open(&.{ .path = source_path, .min_cut_interval_ms = 5, .out_producer = &producer, .out_error_message = &message }));
    var second: ?*c_api_internal.zova_producer = null;
    try std.testing.expectEqual(zova_status.BUSY, c_api_internal.zova_producer_open(&.{ .path = source_path, .out_producer = &second, .out_error_message = &message }));
    try std.testing.expect(second == null);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_replication_status(&.{ .db = db, .out_status = &status }));
    try std.testing.expectEqual(@as(u8, 1), status.producer_running);
    // Remint needs the set to itself: the producer holds it open.
    try std.testing.expectEqual(zova_status.BUSY, c_api_internal.zova_database_remint_history(db));
    {
        var runner: ProducerRunner = .{ .producer = producer };
        const thread = try std.Thread.spawn(.{}, ProducerRunner.run, .{&runner});
        try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "insert into rows values(2)" }));
        var waited: usize = 0;
        while (try historyPositionK(db) == 0 and waited < 500) : (waited += 1) try std.Io.sleep(std.Io.Threaded.global_single_threaded.io(), .fromMilliseconds(10), .awake);
        // A producer that runs refuses a second run and a close.
        try std.testing.expectEqual(zova_status.MISUSE, c_api_internal.zova_producer_close(producer));
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_producer_stop(producer));
        thread.join();
        try std.testing.expectEqual(zova_status.OK, runner.status);
    }
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_producer_close(producer));
    const cut_k = try historyPositionK(db);
    try std.testing.expect(cut_k >= 1);

    // Every cut is readable as an envelope. (No standby follows it here: the
    // first cut bootstraps main, so a standby needs a bootstrap the source
    // exports at a cut, which the engine does not offer yet.)
    {
        var k: u64 = 1;
        while (k <= cut_k) : (k += 1) {
            try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_read_envelope(&.{ .db = db, .history_id = first_history, .k = k, .out_buffer = &buffer }));
            defer zova_buffer_free(&buffer);
            try std.testing.expect(buffer.len > 0);
        }
        try std.testing.expectEqual(zova_status.REPLICATION_ENVELOPE_NOT_READY, c_api_internal.zova_database_read_envelope(&.{ .db = db, .history_id = first_history, .k = cut_k + 1, .out_buffer = &buffer }));
    }

    // An invalidation: the status names it, a producer run ends with it, and
    // remint starts a new history.
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "insert into rows values(3)" }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_set_replication_options(&.{ .db = db, .options = &.{ .policy = c_api_internal.ZOVA_REPLICATION_POLICY_INVALIDATE, .copy_lag_limit_bytes = 1 } }));
    databaseHandleRaw(db).?.db.cwal_conn.?.repl.?.fail_copy = true;
    var checkpoint: c_api_internal.zova_checkpoint_result = .{};
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_checkpoint(&.{ .db = db, .mode = c_api_internal.ZOVA_CHECKPOINT_TRUNCATE, .out_result = &checkpoint }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_replication_status(&.{ .db = db, .out_status = &status }));
    try std.testing.expectEqual(@as(u8, 1), status.invalidated);
    try std.testing.expectEqual(c_api_internal.ZOVA_REPLICATION_REASON_COPY_LAG, status.invalidation_reason);
    try std.testing.expectEqual(cut_k, status.invalidation_last_valid_k);
    try std.testing.expect(status.invalidation_time_ms > 0 and @rem(status.invalidation_time_ms, 1000) == 0);
    try std.testing.expectEqual(zova_status.REPLICATION_HISTORY_INVALIDATED, c_api_internal.zova_database_read_envelope(&.{ .db = db, .history_id = first_history, .k = cut_k + 1, .out_buffer = &buffer }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_producer_open(&.{ .path = source_path, .out_producer = &producer, .out_error_message = &message }));
    try std.testing.expectEqual(zova_status.REPLICATION_HISTORY_INVALIDATED, c_api_internal.zova_producer_run(&.{ .producer = producer }));
    try std.testing.expectEqual(zova_status.REPLICATION_HISTORY_INVALIDATED, c_api_internal.zova_producer_run(&.{ .producer = producer, .out_error_message = &message }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_producer_close(producer));
    // The text is the caller's: it outlives the producer.
    try std.testing.expectEqualStrings("the replication history was invalidated; standbys must be created again from a bootstrap", message.data.?[0..message.len]);
    try std.testing.expectEqual(@as(u8, 0), message.data.?[message.len]);

    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_remint_history(db));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_replication_status(&.{ .db = db, .out_status = &status }));
    try std.testing.expectEqual(@as(u8, 0), status.invalidated);
    try std.testing.expect(!std.mem.eql(u8, &first_history, &status.history_id));
    try std.testing.expectEqual(@as(u64, 0), status.last_k);
    try std.testing.expectEqual(zova_status.REPLICATION_HISTORY_MISMATCH, c_api_internal.zova_database_read_envelope(&.{ .db = db, .history_id = first_history, .k = 1, .out_buffer = &buffer }));

    // A stop before run makes run return at once.
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_producer_open(&.{ .path = source_path, .out_producer = &producer, .out_error_message = &message }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_producer_stop(producer));
    // The next call with the message frees the text, and a success leaves none.
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_producer_run(&.{ .producer = null, .out_error_message = &message }));
    try std.testing.expect(message.len != 0);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_producer_run(&.{ .producer = producer, .out_error_message = &message }));
    try std.testing.expect(message.data == null and message.len == 0);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_producer_close(producer));
}

test "c api names every replication status (#366)" {
    const names = [_]struct { zova_status, []const u8 }{
        .{ .REPLICATION_BACKPRESSURE, "ZOVA_REPLICATION_BACKPRESSURE" },
        .{ .REPLICATION_HISTORY_INVALIDATED, "ZOVA_REPLICATION_HISTORY_INVALIDATED" },
        .{ .REPLICATION_HISTORY_UNAVAILABLE, "ZOVA_REPLICATION_HISTORY_UNAVAILABLE" },
        .{ .REPLICATION_HISTORY_DISCONTINUITY, "ZOVA_REPLICATION_HISTORY_DISCONTINUITY" },
        .{ .REPLICATION_HISTORY_MISMATCH, "ZOVA_REPLICATION_HISTORY_MISMATCH" },
        .{ .REPLICATION_ENVELOPE_NOT_READY, "ZOVA_REPLICATION_ENVELOPE_NOT_READY" },
        .{ .REPLICATION_ENVELOPE_OUT_OF_ORDER, "ZOVA_REPLICATION_ENVELOPE_OUT_OF_ORDER" },
        .{ .REPLICATION_NEEDS_BOOTSTRAP, "ZOVA_REPLICATION_NEEDS_BOOTSTRAP" },
        .{ .REPLICATION_STANDBY, "ZOVA_REPLICATION_STANDBY" },
        .{ .REPLICATION_ENVELOPE_CORRUPT, "ZOVA_REPLICATION_ENVELOPE_CORRUPT" },
    };
    for (names, 100..) |entry, value| {
        try std.testing.expectEqual(@as(c_int, @intCast(value)), @backingInt(entry[0]));
        try std.testing.expectEqualStrings(entry[1], std.mem.span(c_api_internal.zova_status_name(@backingInt(entry[0]))));
    }
}

test "c api names every change-tracking status (#413)" {
    const names = [_]struct { zova_status, []const u8 }{
        .{ .TRACKING_BACKPRESSURE, "ZOVA_TRACKING_BACKPRESSURE" },
        .{ .TRACKING_EXPIRED, "ZOVA_TRACKING_EXPIRED" },
        .{ .TRACKING_INCARNATION_CHANGED, "ZOVA_TRACKING_INCARNATION_CHANGED" },
        .{ .TRACKING_NOT_TRACKED, "ZOVA_TRACKING_NOT_TRACKED" },
        .{ .TRACKING_ALREADY_TRACKED, "ZOVA_TRACKING_ALREADY_TRACKED" },
        .{ .TRACKING_CONSUMER_NOT_FOUND, "ZOVA_TRACKING_CONSUMER_NOT_FOUND" },
        .{ .TRACKING_ORPHANED, "ZOVA_TRACKING_ORPHANED" },
    };
    for (names, 113..) |entry, value| {
        try std.testing.expectEqual(@as(c_int, @intCast(value)), @backingInt(entry[0]));
        try std.testing.expectEqualStrings(entry[1], std.mem.span(c_api_internal.zova_status_name(@backingInt(entry[0]))));
    }
}

fn trackingText(value: c_api_internal.zova_sql_value) []const u8 {
    const data: [*]const u8 = @ptrCast(value.data.?);
    return data[0..value.data_len];
}

test "c api tracks a table, reads pages, acknowledges and reports status (#413)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const db_path = try std.fmt.bufPrintSentinel(&path_buffer, ".zig-cache/tmp/{s}/tracked.zova", .{tmp.sub_path[0..]}, 0);
    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, createPlainC(db_path, &db));
    defer _ = zova_database_close(db);
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "create table t(id integer primary key, v text); create table u(id integer primary key)" }));

    // Request validation.
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_track_table(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_track_table(&.{ .db = db, .table = null }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_read_tracking_page(&.{ .db = db, .table = "t", .consumer = "c", .out_page = null }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_tracking_status(&.{ .db = db, .table = "t", .out_status = null }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_untrack_table(null, "t"));

    const budgets = c_api_internal.zova_tracking_budgets{ .keys = 1000, .bytes = 1 << 20 };
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_track_table(&.{ .db = db, .table = "t", .budgets = budgets }));
    try std.testing.expectEqual(zova_status.TRACKING_ALREADY_TRACKED, c_api_internal.zova_database_track_table(&.{ .db = db, .table = "t", .budgets = budgets }));
    try std.testing.expectEqualStrings("the table is already tracked", std.mem.span(zova_database_last_error_message(db)));
    try std.testing.expectEqual(zova_status.TRACKING_NOT_TRACKED, c_api_internal.zova_database_untrack_table(db, "u"));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_track_table(&.{ .db = db, .table = "u", .budgets = .{ .keys = 0, .bytes = 1 } }));

    var revision: i64 = -1;
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_register_tracking_consumer(&.{ .db = db, .table = "t", .consumer = "c", .out_revision = &revision }));
    try std.testing.expectEqual(@as(i64, 0), revision);
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_register_tracking_consumer(&.{ .db = db, .table = "t", .consumer = "n", .options = .{ .lag_limit = -1 } }));
    try std.testing.expectEqual(zova_status.TRACKING_CONSUMER_NOT_FOUND, c_api_internal.zova_database_unregister_tracking_consumer(&.{ .db = db, .table = "t", .consumer = "nobody" }));

    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "insert into t values (1, 'one'), (2, 'two')" }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "delete from t where id = 2" }));

    var page: c_api_internal.zova_tracking_page = .{};
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_read_tracking_page(&.{ .db = db, .table = "t", .consumer = "c", .out_page = &page }));
    {
        defer c_api_internal.zova_tracking_page_free(&page);
        try std.testing.expectEqual(@as(usize, 2), page.len);
        try std.testing.expectEqual(@as(usize, 2), page.column_count);
        try std.testing.expectEqualStrings("id", std.mem.span(page.columns.?[0]));
        try std.testing.expectEqualStrings("v", std.mem.span(page.columns.?[1]));
        try std.testing.expectEqual(@as(i64, 2), page.head);
        try std.testing.expectEqual(@as(i64, 2), page.ack_revision);
        try std.testing.expectEqual(@as(u8, 1), page.reached_head);
        const first = page.entries.?[0];
        try std.testing.expectEqual(@as(i64, 1), first.revision);
        try std.testing.expectEqual(@as(usize, 1), first.key_len);
        try std.testing.expectEqual(@as(i64, 1), first.key.?[0].int64_value);
        try std.testing.expectEqual(c_api_internal.ZOVA_TRACKING_ROW_PRESENT, first.row_state);
        try std.testing.expectEqualStrings("one", trackingText(first.row.?[1]));
        const second = page.entries.?[1];
        try std.testing.expectEqual(@as(i64, 2), second.revision);
        try std.testing.expectEqual(@as(i64, 2), second.key.?[0].int64_value);
        try std.testing.expectEqual(c_api_internal.ZOVA_TRACKING_ROW_DELETED, second.row_state);
        try std.testing.expect(second.row == null);
        try std.testing.expect(page.cursor_len > 0);

        // The cursor resumes after the page.
        var next: c_api_internal.zova_tracking_page = .{};
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_read_tracking_page(&.{ .db = db, .table = "t", .consumer = "c", .cursor = page.cursor, .cursor_len = page.cursor_len, .out_page = &next }));
        defer c_api_internal.zova_tracking_page_free(&next);
        try std.testing.expectEqual(@as(usize, 0), next.len);
        try std.testing.expectEqual(@as(u8, 1), next.reached_head);

        try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_acknowledge_tracking(&.{ .db = db, .table = "t", .consumer = "c", .revision = 3 }));
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_acknowledge_tracking(&.{ .db = db, .table = "t", .consumer = "c", .revision = page.ack_revision }));

        // keys_only reads no rows; a reset makes the cursor stale.
        var keys: c_api_internal.zova_tracking_page = .{};
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_register_tracking_consumer(&.{ .db = db, .table = "t", .consumer = "k" }));
        try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "insert into t values (3, 'three')" }));
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_read_tracking_page(&.{ .db = db, .table = "t", .consumer = "k", .keys_only = 1, .limit = 10, .out_page = &keys }));
        defer c_api_internal.zova_tracking_page_free(&keys);
        try std.testing.expectEqual(@as(usize, 1), keys.len);
        try std.testing.expectEqual(c_api_internal.ZOVA_TRACKING_ROW_NOT_READ, keys.entries.?[0].row_state);
        try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_reset_tracking(db, "t"));
        try std.testing.expectEqual(zova_status.TRACKING_INCARNATION_CHANGED, c_api_internal.zova_database_read_tracking_page(&.{ .db = db, .table = "t", .consumer = "k", .cursor = keys.cursor, .cursor_len = keys.cursor_len, .out_page = &next }));
        try std.testing.expectEqual(@as(usize, 0), next.len);
        try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_read_tracking_page(&.{ .db = db, .table = "t", .consumer = "k", .cursor = null, .cursor_len = 1, .out_page = &next }));
    }

    // Lag-limit expiry, named by the expiry call and in status.
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_register_tracking_consumer(&.{ .db = db, .table = "t", .consumer = "c", .options = .{ .lag_limit = 1 } }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "insert into t values (4, 'x')" }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "insert into t values (5, 'x')" }));
    var more: u8 = 1;
    while (more != 0) try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_maintain_tracking(&.{ .db = db, .table = "t", .out_more = &more }));
    var expiry: u32 = 99;
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_tracking_consumer_expiry(&.{ .db = db, .table = "t", .consumer = "c", .out_expiry = &expiry }));
    try std.testing.expectEqual(c_api_internal.ZOVA_TRACKING_EXPIRY_LAG_LIMIT, expiry);
    try std.testing.expectEqual(zova_status.TRACKING_EXPIRED, c_api_internal.zova_database_read_tracking_page(&.{ .db = db, .table = "t", .consumer = "c", .out_page = &page }));

    var status: c_api_internal.zova_tracking_status = .{};
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_tracking_status(&.{ .db = db, .table = "t", .out_status = &status }));
    {
        defer c_api_internal.zova_tracking_status_free(&status);
        try std.testing.expectEqualStrings("t", std.mem.span(status.table.?));
        try std.testing.expect(status.id > 0);
        try std.testing.expectEqual(@as(i64, -1), status.physical_pages);
        try std.testing.expectEqual(@as(u64, 1000), status.budgets.keys);
        try std.testing.expectEqual(@as(u32, 2), status.budgets.retained_multiplier);
        try std.testing.expectEqual(@as(usize, 2), status.consumer_count);
        var found = false;
        for (status.consumers.?[0..status.consumer_count]) |consumer| {
            if (std.mem.eql(u8, std.mem.span(consumer.name.?), "c")) {
                try std.testing.expectEqual(c_api_internal.ZOVA_TRACKING_EXPIRY_LAG_LIMIT, consumer.expiry);
                found = true;
            }
        }
        try std.testing.expect(found);
    }
    try std.testing.expectEqual(status.consumers, null);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_tracking_status(&.{ .db = db, .table = "t", .physical_pages = 1, .out_status = &status }));
    try std.testing.expect(status.physical_pages > 0);
    c_api_internal.zova_tracking_status_free(&status);

    // New budgets; backpressure from exec and from a stepped statement.
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_set_tracking_budgets(&.{ .db = db, .table = "t", .budgets = .{ .keys = 10, .bytes = 1 << 20 } }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_unregister_tracking_consumer(&.{ .db = db, .table = "t", .consumer = "c" }));
    databaseHandleRaw(db).?.db.tracker.?.capture.allowance[1] = 0;
    var refused = false;
    for (0..100) |i| {
        var buf: [64]u8 = undefined;
        const status_code = zova_database_exec(&.{ .db = db, .sql = try std.fmt.bufPrintSentinel(&buf, "insert into t values ({d}, 0)", .{i + 100}, 0) });
        if (status_code == .OK) continue;
        try std.testing.expectEqual(zova_status.TRACKING_BACKPRESSURE, status_code);
        refused = true;
        break;
    }
    try std.testing.expect(refused);
    var stmt: ?*zova_statement = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_prepare(&.{ .db = db, .sql = "insert into t values (1000, 0)", .out_statement = &stmt }));
    var step: zova_step_result = .DONE;
    try std.testing.expectEqual(zova_status.TRACKING_BACKPRESSURE, zova_statement_step(&.{ .statement = stmt, .out_result = &step }));
    try std.testing.expectEqual(zova_status.OK, zova_statement_finalize(stmt));

    // A dropped table is orphaned until untracked by its old name. (An
    // expired consumer, like k past the key budget, reports its expiry first.)
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_register_tracking_consumer(&.{ .db = db, .table = "t", .consumer = "o" }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "drop table t" }));
    try std.testing.expectEqual(zova_status.TRACKING_ORPHANED, c_api_internal.zova_database_read_tracking_page(&.{ .db = db, .table = "t", .consumer = "o", .out_page = &page }));
    try std.testing.expectEqual(zova_status.TRACKING_ORPHANED, c_api_internal.zova_database_register_tracking_consumer(&.{ .db = db, .table = "t", .consumer = "p" }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_tracking_status(&.{ .db = db, .table = "t", .out_status = &status }));
    try std.testing.expectEqual(@as(?[*:0]const u8, null), status.table);
    c_api_internal.zova_tracking_status_free(&status);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_untrack_table(db, "t"));
    try std.testing.expectEqual(zova_status.TRACKING_NOT_TRACKED, c_api_internal.zova_database_tracking_status(&.{ .db = db, .table = "t", .out_status = &status }));
}

test "c api names every online index build status (#419)" {
    const names = [_]struct { zova_status, []const u8 }{
        .{ .INDEX_CHANGED, "ZOVA_INDEX_CHANGED" },
        .{ .INDEX_BUILD_EXPIRED, "ZOVA_INDEX_BUILD_EXPIRED" },
        .{ .INDEX_EXISTS, "ZOVA_INDEX_EXISTS" },
    };
    for (names, 120..) |entry, value| {
        try std.testing.expectEqual(@as(c_int, @intCast(value)), @backingInt(entry[0]));
        try std.testing.expectEqualStrings(entry[1], std.mem.span(c_api_internal.zova_status_name(@backingInt(entry[0]))));
    }
}

fn indexBuildDb(rows: u32, distinct: u32) !?*zova_database {
    var db: ?*zova_database = null;
    try std.testing.expectEqual(zova_status.OK, zova_database_create_memory(&.{ .out_db = &db, .out_error_message = null }));
    var buf: [192]u8 = undefined;
    const sql = try std.fmt.bufPrintSentinel(&buf, "create table t(id integer primary key, v integer); with recursive s(i) as (select 1 union all select i + 1 from s where i < {d}) insert into t select i, i % {d} from s", .{ rows, distinct }, 0);
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = sql }));
    return db;
}

fn listIndexBuilds(db: ?*zova_database, name: ?[*:0]const u8) !c_api_internal.zova_index_build_list {
    var list: c_api_internal.zova_index_build_list = .{};
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_list_index_builds(&.{ .db = db, .name = name, .out_list = &list }));
    return list;
}

test "c api starts, steps, lists, resumes and cancels an online index build (#419)" {
    const db = try indexBuildDb(10_000, 97);
    defer _ = zova_database_close(db);

    // Request validation.
    var build: ?*c_api_internal.zova_index_build = null;
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_start_index_build(null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_start_index_build(&.{ .db = db, .sql = "create index ix on t(v)" }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_start_index_build(&.{ .db = db, .sql = null, .out_build = &build }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_start_index_build(&.{ .db = db, .sql = "create index ix on t(v)", .options = &.{ .max_duty_percent = 101 }, .out_build = &build }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_resume_index_build(&.{ .db = db, .name = "ix", .out_build = &build }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_index_build_step(null, null));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_list_index_builds(&.{ .db = db }));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "create temp table w(a)" }));
    try std.testing.expectEqual(zova_status.INVALID_ARGUMENT, c_api_internal.zova_database_start_index_build(&.{ .db = db, .sql = "create index wx on w(a)", .out_build = &build }));
    try std.testing.expect(build == null);

    // Start and one step; the database refuses to close meanwhile.
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_start_index_build(&.{ .db = db, .sql = "create index ix on t(v)", .options = &.{ .batch_budget_us = 40_000 }, .out_build = &build }));
    var done: u8 = 1;
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_index_build_step(build, &done));
    try std.testing.expectEqual(@as(u8, 0), done);
    var progress: c_api_internal.zova_index_build_progress = .{};
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_index_build_get_progress(build, &progress));
    try std.testing.expectEqual(c_api_internal.ZOVA_INDEX_BUILD_BUILDING, progress.phase);
    try std.testing.expectEqual(@as(u64, 10_000), progress.run_total);
    try std.testing.expect(progress.run_done > 0 and progress.run_done < progress.run_total);
    try std.testing.expectEqual(zova_status.MISUSE, zova_database_close(db));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(zova_database_last_error_message(db)), "1 index builds") != null);
    var violation: c_api_internal.zova_index_build_violation = .{ .at = 9 };
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_index_build_get_violation(build, &violation));
    try std.testing.expectEqual(c_api_internal.ZOVA_INDEX_VIOLATION_NONE, violation.at);

    // Destroy releases the handle only: the build stays, incomplete.
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_index_build_destroy(build));
    {
        var list = try listIndexBuilds(db, null);
        defer c_api_internal.zova_index_build_list_free(&list);
        try std.testing.expectEqual(@as(usize, 1), list.len);
        const st = list.builds.?[0];
        try std.testing.expectEqualStrings("ix", std.mem.span(st.name.?));
        try std.testing.expectEqualStrings("t", std.mem.span(st.table.?));
        try std.testing.expectEqualStrings("CREATE INDEX ix on t(v)", std.mem.span(st.target_sql.?));
        try std.testing.expect(std.mem.indexOf(u8, std.mem.span(st.index_sql.?), " WHERE ") != null);
        try std.testing.expectEqual(c_api_internal.ZOVA_INDEX_BUILD_INCOMPLETE, st.state);
        try std.testing.expectEqual(@as(u8, 0), st.unique);
        try std.testing.expectEqual(@as(i64, 1), st.batches);
    }
    {
        var none = try listIndexBuilds(db, "nothing");
        defer c_api_internal.zova_index_build_list_free(&none);
        try std.testing.expectEqual(@as(usize, 0), none.len);
    }
    try std.testing.expectEqual(zova_status.INDEX_EXISTS, c_api_internal.zova_database_start_index_build(&.{ .db = db, .sql = "create index ix on t(id)", .out_build = &build }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_start_index_build(&.{ .db = db, .sql = "create index if not exists ix on t(id)", .out_build = &build }));
    try std.testing.expect(build == null);

    // Resume from two threads at once: steps serialize on the database.
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_resume_index_build(&.{ .db = db, .name = "ix", .out_build = &build }));
    const Stepper = struct {
        fn run(b: ?*c_api_internal.zova_index_build, out: *zova_status) void {
            var d: u8 = 0;
            while (d == 0) {
                out.* = c_api_internal.zova_index_build_step(b, &d);
                if (out.* != .OK) return;
            }
        }
    };
    var results = [2]zova_status{ .OK, .OK };
    var threads: [2]std.Thread = undefined;
    for (&threads, &results) |*t, *r| t.* = try std.Thread.spawn(.{}, Stepper.run, .{ build, r });
    for (threads) |t| t.join();
    try std.testing.expectEqual([2]zova_status{ .OK, .OK }, results);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_index_build_get_progress(build, &progress));
    try std.testing.expectEqual(c_api_internal.ZOVA_INDEX_BUILD_DONE, progress.phase);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_index_build_destroy(build));
    {
        var list = try listIndexBuilds(db, null);
        defer c_api_internal.zova_index_build_list_free(&list);
        try std.testing.expectEqual(@as(usize, 0), list.len);
    }

    // A running build cancelled; a leftover cancelled; a dropped index.
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_start_index_build(&.{ .db = db, .sql = "create index iy on t(v)", .out_build = &build }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_index_build_step(build, &done));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_index_build_cancel(build));
    done = 0;
    while (done == 0) try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_index_build_step(build, &done));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_index_build_get_progress(build, &progress));
    try std.testing.expect(progress.cancel_entries > 0);
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_index_build_destroy(build));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_start_index_build(&.{ .db = db, .sql = "create index iy on t(v)", .out_build = &build }));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_index_build_step(build, &done));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "drop index iy" }));
    try std.testing.expectEqual(zova_status.INDEX_CHANGED, c_api_internal.zova_index_build_step(build, &done));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_index_build_destroy(build));
    {
        var list = try listIndexBuilds(db, "iy");
        defer c_api_internal.zova_index_build_list_free(&list);
        try std.testing.expectEqual(c_api_internal.ZOVA_INDEX_BUILD_INDEX_MISSING, list.builds.?[0].state);
        try std.testing.expect(list.builds.?[0].index_sql == null);
    }
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_cancel_index_build(&.{ .db = db, .name = "iy", .out_build = &build }));
    done = 0;
    while (done == 0) try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_index_build_step(build, &done));
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_index_build_destroy(build));
    var empty = try listIndexBuilds(db, null);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    c_api_internal.zova_index_build_list_free(&empty);
}

test "c api reports a unique build's violation, early and late (#419)" {
    {
        const db = try indexBuildDb(100, 50);
        defer _ = zova_database_close(db);
        var build: ?*c_api_internal.zova_index_build = null;
        var violation: c_api_internal.zova_index_build_violation = .{};
        try std.testing.expectEqual(zova_status.CONSTRAINT, c_api_internal.zova_database_start_index_build(&.{ .db = db, .sql = "create unique index ux on t(v)", .out_build = &build, .out_violation = &violation }));
        try std.testing.expect(build == null);
        try std.testing.expect(std.mem.indexOf(u8, std.mem.span(zova_database_last_error_message(db)), "unique index build was refused") != null);
        try std.testing.expectEqual(c_api_internal.ZOVA_INDEX_VIOLATION_EARLY, violation.at);
        try std.testing.expectEqual(@as(usize, 1), violation.key_len);
        try std.testing.expectEqualStrings("0", std.mem.span(violation.key.?[0]));
        c_api_internal.zova_index_build_violation_free(&violation);
        try std.testing.expect(violation.key == null);
        c_api_internal.zova_index_build_violation_free(&violation);
        // Without out_violation.
        try std.testing.expectEqual(zova_status.CONSTRAINT, c_api_internal.zova_database_start_index_build(&.{ .db = db, .sql = "create unique index ux on t(v)", .out_build = &build }));
    }
    const db = try indexBuildDb(10_000, 10_000);
    defer _ = zova_database_close(db);
    var build: ?*c_api_internal.zova_index_build = null;
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_start_index_build(&.{ .db = db, .sql = "create unique index ux on t(v)", .out_build = &build }));
    defer _ = c_api_internal.zova_index_build_destroy(build);
    var done: u8 = 0;
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_index_build_step(build, &done));
    try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "update t set v = 5 where id = 1" }));
    var status: zova_status = .OK;
    while (status == .OK and done == 0) status = c_api_internal.zova_index_build_step(build, &done);
    try std.testing.expectEqual(zova_status.CONSTRAINT, status);
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(zova_database_last_error_message(db)), "unique index build was refused") != null);
    var violation: c_api_internal.zova_index_build_violation = .{};
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_index_build_get_violation(build, &violation));
    defer c_api_internal.zova_index_build_violation_free(&violation);
    try std.testing.expect(violation.at == c_api_internal.ZOVA_INDEX_VIOLATION_SCAN or violation.at == c_api_internal.ZOVA_INDEX_VIOLATION_LATE);
    try std.testing.expectEqualStrings("5", std.mem.span(violation.key.?[0]));
    var list = try listIndexBuilds(db, null);
    defer c_api_internal.zova_index_build_list_free(&list);
    try std.testing.expectEqual(@as(usize, 0), list.len);
}

/// Steps `build` without a break on its own thread, at most `max_steps`.
const IndexBuildStepper = struct {
    const max_steps = 200;

    build: ?*c_api_internal.zova_index_build,
    steps: std.atomic.Value(u32) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    ended: std.atomic.Value(bool) = .init(false),

    fn run(self: *IndexBuildStepper) void {
        defer self.ended.store(true, .seq_cst);
        var done: u8 = 0;
        while (done == 0 and !self.stop.load(.seq_cst) and self.steps.load(.seq_cst) < max_steps) {
            if (c_api_internal.zova_index_build_step(self.build, &done) != .OK) return;
            _ = self.steps.fetchAdd(1, .seq_cst);
        }
    }
};

test "a call on a stepping build's database runs before the next step" {
    const db = try indexBuildDb(100_000, 997);
    defer _ = zova_database_close(db);
    var build: ?*c_api_internal.zova_index_build = null;
    try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_database_start_index_build(&.{ .db = db, .sql = "create index ix on t(v)", .options = &.{ .batch_budget_us = 1000 }, .out_build = &build }));
    defer _ = c_api_internal.zova_index_build_destroy(build);

    var stepper: IndexBuildStepper = .{ .build = build };
    const thread = try std.Thread.spawn(.{}, IndexBuildStepper.run, .{&stepper});
    defer thread.join();
    defer stepper.stop.store(true, .seq_cst);
    while (stepper.steps.load(.seq_cst) < 3 and !stepper.ended.load(.seq_cst)) try std.Thread.yield();

    // The step in progress, and one more if it ended before the call began
    // to wait. The smallest of several waits leaves out those in which this
    // thread did not run. A starved call returns when the stepping ended.
    var fewest: u32 = std.math.maxInt(u32);
    for (0..6) |i| {
        const before = stepper.steps.load(.seq_cst);
        if (i % 2 == 0) {
            var progress: c_api_internal.zova_index_build_progress = .{};
            try std.testing.expectEqual(zova_status.OK, c_api_internal.zova_index_build_get_progress(build, &progress));
        } else try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = db, .sql = "select 1" }));
        fewest = @min(fewest, stepper.steps.load(.seq_cst) - before);
        try std.testing.expect(!stepper.ended.load(.seq_cst));
    }
    try std.testing.expect(fewest <= 2);
}

/// A database with tables whose names and index names need quoting, and a
/// fresh build of it that frees its lists through the test's allocator.
const FreshIndexCase = struct {
    db: ?*zova_database = null,
    build: ?*zova_fresh_build = null,

    const schema =
        \\create table "select"(v integer, w integer);
        \\create index a_first on "select"(v);
        \\create index "b""second" on "select"(w);
        \\create index """" on "select"(v, w);
        \\create index "c d'e[f]`g;--é" on "select"(w, v);
        \\create unique index "where" on "select"(v, w);
        \\create table Mixed(v integer, w integer);
        \\create index "m""1" on Mixed(v);
        \\create temp table other(v integer);
        \\create index temp.a_first on other(v);
    ;
    const names = "select group_concat(name || '|' || sql, char(10) order by name) from main.sqlite_schema where type='index' and tbl_name in ('select','Mixed')";

    fn begin(self: *FreshIndexCase, list_allocator: std.mem.Allocator) !void {
        try std.testing.expectEqual(zova_status.OK, zova_database_create_memory(&.{ .out_db = &self.db, .out_error_message = null }));
        errdefer self.end();
        try std.testing.expectEqual(zova_status.OK, zova_database_exec(&.{ .db = self.db, .sql = schema }));
        try std.testing.expectEqual(zova_status.OK, zova_fresh_build_begin(&.{ .db = self.db, .out_build = &self.build }));
        self.handle().list_allocator = list_allocator;
    }

    fn end(self: *FreshIndexCase) void {
        zova_fresh_build_destroy(self.build);
        _ = zova_database_close(self.db);
    }

    fn handle(self: *FreshIndexCase) *FreshBuildHandle {
        return @ptrCast(@alignCast(self.build.?));
    }

    fn load(self: *FreshIndexCase, table: [*:0]const u8, value: i64) zova_status {
        const columns = [_]?[*:0]const u8{ "v", "w" };
        const item: zova_fresh_value = .{ .value_type = 1, .int64_value = value, .float64_value = 0, .bytes = null, .bytes_len = 0 };
        const values = [_]zova_fresh_value{ item, item };
        return zova_fresh_build_table_rows(&.{ .build = self.build, .table_name = table, .column_names = &columns, .column_count = 2, .values = &values, .row_count = 1 });
    }

    /// The indexes with their SQL, as text the caller frees.
    fn indexes(self: *FreshIndexCase) ![]u8 {
        var stmt = try databaseHandleRaw(self.db).?.db.sqlite_db.prepare(names);
        defer stmt.deinit();
        try std.testing.expectEqual(sqlite.Step.row, try stmt.step());
        return std.testing.allocator.dupe(u8, stmt.columnText(0));
    }
};

test "a fresh build works with any index name (#676)" {
    var case: FreshIndexCase = .{};
    try case.begin(std.testing.allocator);
    defer case.end();
    const before = try case.indexes();
    defer std.testing.allocator.free(before);

    // A table's name matches in any case, also for the second batch of rows.
    for ([_][*:0]const u8{ "select", "SELECT", "mixed", "Mixed" }, 1..) |table, value| {
        try std.testing.expectEqual(zova_status.OK, case.load(table, @intCast(value)));
    }
    try std.testing.expectEqual(@as(usize, 6), case.handle().deferred_indexes.items.len);
    try std.testing.expectEqual(@as(usize, 2), case.handle().prepared_tables.items.len);
    try std.testing.expectEqual(zova_status.OK, zova_fresh_build_finish(&.{
        .build = case.build,
        .out_node_keys = null,
        .out_node_keys_capacity = 0,
        .out_edge_keys = null,
        .out_edge_keys_capacity = 0,
        .out_profile = null,
    }));

    const after = try case.indexes();
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
    var check = try databaseHandleRaw(case.db).?.db.sqlite_db.prepare("select (select count(*) from \"select\") * 10 + (select count(*) from mixed), integrity_check from pragma_integrity_check");
    defer check.deinit();
    try std.testing.expectEqual(sqlite.Step.row, try check.step());
    try std.testing.expectEqual(@as(i64, 22), check.columnInt64(0));
    try std.testing.expectEqualStrings("ok", check.columnText(1));
}

test "a fresh build that cannot drop an index fails and is destroyed safely (#676)" {
    const Refuse = struct {
        /// The drop to refuse, counted from 0; sqlite3 asks once per index.
        nth: usize,
        seen: usize = 0,

        fn authorize(context: ?*anyopaque, action: c_int, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8, _: [*c]const u8) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (action != sqlite.c.SQLITE_DROP_INDEX) return sqlite.c.SQLITE_OK;
            defer self.seen += 1;
            return if (self.seen == self.nth) sqlite.c.SQLITE_DENY else sqlite.c.SQLITE_OK;
        }
    };
    for (0..5) |nth| {
        var case: FreshIndexCase = .{};
        try case.begin(std.testing.allocator);
        defer case.end();
        const before = try case.indexes();
        defer std.testing.allocator.free(before);
        const raw = databaseHandleRaw(case.db).?.db.sqlite_db.handle;

        var refuse: Refuse = .{ .nth = nth };
        _ = sqlite.c.sqlite3_set_authorizer(raw, Refuse.authorize, &refuse);
        const status = case.load("select", 1);
        _ = sqlite.c.sqlite3_set_authorizer(raw, null, null);
        try std.testing.expect(status != .OK);
        try std.testing.expectEqual(nth + 1, refuse.seen);

        const after = try case.indexes();
        defer std.testing.allocator.free(after);
        try std.testing.expectEqualStrings(before, after);
    }
}

test "a fresh build that runs out of memory at an index is destroyed safely (#676)" {
    var completed = false;
    for (0..64) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        var case: FreshIndexCase = .{};
        try case.begin(failing.allocator());
        defer case.end();
        const status = case.load("select", 1);
        if (!failing.has_induced_failure) {
            try std.testing.expectEqual(zova_status.OK, status);
            completed = true;
            break;
        }
        try std.testing.expectEqual(zova_status.OUT_OF_MEMORY, status);
    }
    try std.testing.expect(completed);
}
