#ifndef ZOVA_H
#define ZOVA_H

#include <stddef.h>
#include <stdint.h>

/*
 * Zova C ABI, v2.0.0-alpha.3.
 *
 * This header exposes a C-compatible API over Zova's Zig
 * implementation. The ABI is intentionally conservative: opaque handles,
 * request structs, fixed-size ids, explicit status codes, and caller-visible
 * ownership rules.
 *
 * Threading:
 * - A single zova_database handle may be called from multiple threads. Calls
 *   on the same handle are internally serialized and execute one at a time.
 * - Statements, object writers and readers, notification subscriptions and
 *   index builds are child handles of their parent database; their calls use
 *   the same parent serialization boundary.
 * - zova_database_close fails with ZOVA_MISUSE while live statements, object
 *   writers or readers, subscriptions, index builds, or a fresh-build session
 *   still exist. Finalize/destroy/close child handles before closing.
 * - After a successful close, statement finalize, or writer destroy, that C
 *   pointer is invalid and must not be used again. Coordinate these terminal
 *   calls so no other thread can still call through the same pointer.
 * - Multiple database handles may point at the same file for true concurrency;
 *   cross-handle locking follows normal SQLite behavior.
 * - Serialization is not callback reentrancy. Do not call back into the same
 *   handle from code that is already executing inside a Zova/SQLite callback.
 *
 * Strings and bytes:
 * - Paths and SQL are null-terminated C strings.
 * - Arbitrary object/chunk bytes and vector values use pointer + length.
 * - Vector input/output floats are expected to be IEEE-754 single precision.
 * - A null pointer with a non-zero length is invalid.
 *
 * Booleans:
 * - Every boolean is a uint8_t, in structs and behind output pointers. Zova
 *   writes exactly 0 (false) or 1 (true). In an input, 0 is false and any
 *   other value is true. Enum-like values and counts are not booleans.
 *
 * Ownership:
 * - Buffers/messages/manifests/vectors/search results returned by Zova are
 *   library-owned and must be released with the matching zova_*_free function.
 * - Input pointers are borrowed only for the duration of the call.
 * - zova_database_last_error_message returns a borrowed pointer scoped to the
 *   database handle; it is valid until the next call on that handle or close.
 *   Another thread's next serialized call on the same handle may replace it, so
 *   bindings should copy diagnostics immediately. It may be called while a
 *   fresh build is active. A call refused on a store view whose database is
 *   closed, or on a pool handle that is not checked out, has no handle to set
 *   a message on: the text is then "invalid database handle".
 * - out_error_message in a request is optional; NULL means no text is wanted.
 *   The caller owns the zova_message and must zero it ({0}) before its first
 *   use. The call first frees and zeroes what the message holds, so one
 *   message may be reused, then on a failure stores a new NUL-terminated text
 *   in it. After ZOVA_OK, and when memory for the text runs out, data is NULL
 *   and len 0. A call that returns ZOVA_INVALID_ARGUMENT for a NULL request
 *   touches no message.
 * - That text is a copy that refers to no handle: it stays valid after other
 *   calls, from any thread, and after the handle is closed, until
 *   zova_message_free or the next call that gets the same message. Calls that
 *   run at the same time need a message each.
 * - Read an output only after ZOVA_OK, unless the call says otherwise: a
 *   failed call may have reset it or left it unchanged.
 *
 * Structs that can grow:
 * - zova_replication_options, zova_replication_status, zova_tracking_status,
 *   zova_tracking_consumer_status, zova_index_build_options,
 *   zova_index_build_progress, zova_index_build_status and
 *   zova_prepared_resolution begin with uint32_t struct_size. Later versions
 *   add fields at their end only. No other struct grows, and structs nested
 *   in these do not either.
 * - The caller zeroes such a struct, then sets struct_size to its sizeof
 *   before every call: zova_replication_status status = {0};
 *   status.struct_size = sizeof(status); Zova never changes struct_size in a
 *   struct the caller allocated.
 * - Served sizes run from the struct's size in 2.0.0 to 4096. Any other,
 *   0 included, returns ZOVA_INVALID_ARGUMENT before the call has any effect
 *   and leaves the struct as it was; zova_database_last_error_message names
 *   the struct and the size it needs.
 * - A field is present when it lies wholly inside struct_size. Zova reads and
 *   writes present fields only, and no byte at or past struct_size.
 * - Outputs: fields of a larger struct that this version does not know keep
 *   what the caller put there, so zeros read as "not reported" in every
 *   field added later. A call that fails after it accepted the size resets
 *   the present fields to their empty values: 0 and NULL, '0' characters in
 *   history ids, -1 in physical_pages, and ZOVA_PREPARED_TOKEN_UNAVAILABLE
 *   in token_state. Zova allocates nothing for an
 *   output field that is not present, so the matching free function always
 *   releases everything.
 * - Inputs: a field that is not present acts as 0, and 0 always selects what
 *   the call did before the field existed. Bytes of a larger struct past the
 *   fields this version knows must be 0: anything else asks for something
 *   this version cannot do and returns ZOVA_INVALID_ARGUMENT. Reserved
 *   fields must be 0.
 * - Structs that Zova allocates, the elements of lists, carry the size Zova
 *   gave them. Read a field of an element only when it lies inside that
 *   element's struct_size. Lists are arrays of pointers, so an element's
 *   size never matters for reaching the next one.
 *
 * Scope:
 * - This ABI exposes database lifecycle, SQL exec, prepared statements,
 *   explicit transactions, explicit vacuum, in-place free-page reclaim,
 *   set-wide WAL checkpoints,
 *   bound object, vector and graph stores,
 *   the cross-file commit protocol (CWAL),
 *   conversion, backup, compact copy, restore-to-new-file, in-memory
 *   databases, objects, chunks, manifests, range reads, assembly,
 *   object writers and readers, native vectors, native graph relationships,
 *   key-value namespaces, fresh builds, SQL functions and extensions,
 *   connection pools, replication, prepared transactions, change tracking
 *   and online index builds.
 * - Vector metadata remains application-owned in user SQL tables. Vector search
 *   returns vector ids and distances only.
 * - zova_database connections register read-only SQL vector helpers:
 *   zova_vector_distance, zova_vector_distance_by_id, and zova_vector_search.
 *   Query vector blobs for f32 collections are little-endian IEEE-754 f32
 *   arrays. Typed collections use blobs matching their collection element type:
 *   f16 blobs are little-endian uint16 bit patterns and i8 blobs are raw signed
 *   bytes.
 * - zova_database connections register read-only SQL graph virtual tables:
 *   zova_graph_neighbors and zova_graph_walk. These are connection-local
 *   helpers for joining returned graph node ids back to application SQL rows.
 * - Zova does not automatically run VACUUM or change SQLite PRAGMAs.
 * - App notifications are same-process, in-memory, local to one database
 *   handle (or shared by the handles of one zova_pool), non-persistent, and
 *   delivered only to subscription queues, each holding at most 1024
 *   notifications. They are transaction-aware when callers use Zova
 *   transaction/savepoint helpers; raw SQL transaction scopes that Zova
 *   cannot track are rejected for zova_notify() and zova_database_notify
 *   (ZOVA_INVALID_ARGUMENT). Outside a transaction,
 *   zova_notify() inside a statement that writes delivers when that statement
 *   succeeds, and nothing if it fails; with rows left (RETURNING), when it is
 *   stepped to its end, reset or finalized. zova_database_has_changed
 *   detects commits from other handles and processes without notifications.
 */

#ifdef __cplusplus
extern "C" {
#endif

/* Opaque handles. Callers must only pass them back to Zova functions. */
typedef struct zova_database zova_database;
typedef struct zova_object_writer zova_object_writer;
typedef struct zova_object_reader zova_object_reader;
typedef struct zova_object_seekable_reader zova_object_seekable_reader;
typedef struct zova_statement zova_statement;
typedef struct zova_subscription zova_subscription;
typedef struct zova_fresh_build zova_fresh_build;
/* Online index build handle (#419); see zova_database_start_index_build. */
typedef struct zova_index_build zova_index_build;
typedef struct zova_pool zova_pool;
typedef struct zova_standby zova_standby;
typedef struct zova_producer zova_producer;

enum {
    ZOVA_FRESH_VALUE_NULL = 0,
    ZOVA_FRESH_VALUE_INT64 = 1,
    ZOVA_FRESH_VALUE_FLOAT64 = 2,
    ZOVA_FRESH_VALUE_TEXT = 3,
    ZOVA_FRESH_VALUE_BLOB = 4
};

/* Stable status values for the 2.x ABI surface. */
typedef enum zova_status {
    ZOVA_OK = 0,
    ZOVA_INVALID_ARGUMENT = 1,
    ZOVA_OUT_OF_MEMORY = 2,
    /* From a CWAL open: the set has no free read-write slot (64 read-write
     * handles are open), or a protocol switch or repair holds it. Open
     * read-only, or retry after a writer closes. */
    ZOVA_BUSY = 10,
    ZOVA_LOCKED = 11,
    ZOVA_CONSTRAINT = 12,
    ZOVA_CANT_OPEN = 13,
    ZOVA_READ_ONLY = 14,
    ZOVA_CORRUPT = 15,
    ZOVA_MISUSE = 16,
    ZOVA_SQLITE_ERROR = 17,
    ZOVA_INTERRUPTED = 18,
    /* A WAL transaction that has read tried to write after another handle
     * committed. The transaction stays open but cannot write, and waiting does
     * not help: roll it back and run it again. Before 2.0.0-alpha.1 this case was
     * reported as ZOVA_BUSY. */
    ZOVA_BUSY_SNAPSHOT = 19,
    ZOVA_NOT_ZOVA_PATH = 30,
    ZOVA_NOT_ZOVA_DATABASE = 31,
    ZOVA_UNSUPPORTED_ZOVA_VERSION = 32,
    ZOVA_DESTINATION_EXISTS = 33,
    ZOVA_ZOVA_NAME_CONFLICT = 34,
    /* From open: an older, migratable storage format, such as any 1.x
     * database. Run zova migrate. */
    ZOVA_MIGRATION_REQUIRED = 35,
    ZOVA_UNSUPPORTED_FUTURE_FORMAT = 36,
    ZOVA_UNSUPPORTED_LEGACY_FORMAT = 37,
    ZOVA_NO_MIGRATION_PATH = 38,
    /* A CWAL member this call needs is fenced: a cross-file commit failed or
     * died after part of it had published, and recovery could not clear the
     * fence for this call. Recovery applies that commit whole or not at all.
     * Roll back and retry the transaction: the next transaction that needs
     * the member recovers it while other handles stay open. A single
     * statement outside a transaction is rolled back already, even if it has
     * returned rows: run it again. If the status persists, close every handle
     * of the set, then reopen. */
    ZOVA_COMMIT_SET_BROKEN = 39,
    /* CWAL found a state it cannot resolve alone. Retrying the same call does
     * not help; the case decides what does:
     * - A read-only open failed: open the set read-write once, with no other
     *   handle open. That finishes an interrupted promotion, and finishes or
     *   rolls back an interrupted enable or disable of CWAL or replication.
     *   If the message says that the promotion of a standby was interrupted
     *   and to promote it again, call zova_standby_open and
     *   zova_standby_promote instead.
     * - The message names prepared transactions made on another installation:
     *   this set is a file-level copy, a restore or a move across file
     *   systems. Resolve them on the original installation.
     * - The message names a prepare file in <main>-prep/ that is damaged or
     *   missing: restore it. Its transaction is still prepared.
     * - Otherwise do what the message says, or run zova salvage. Salvage drops
     *   prepared transactions: do not use it for the two cases before this
     *   one. */
    ZOVA_COMMIT_SET_NEEDS_REPAIR = 40,
    /* A CWAL member file belongs to another set, has more than one hard link,
     * or (after an unbind) a reader of the old set still holds it. Close the
     * other set's handles, or remove the extra link. */
    ZOVA_MEMBER_OWNED = 41,
    /* The database, a store, or a migration destination is on a network
     * filesystem (NFS, SMB/CIFS, AFS, Ceph, Lustre on Linux; nfs, smbfs,
     * afpfs, webdav on macOS), whose locks and shared memory are not
     * coherent across hosts. Read-only opens are refused too. The message
     * names the directory and its filesystem type. Move the files to a
     * local filesystem. FUSE and 9P mounts are not detected. */
    ZOVA_UNSUPPORTED_FILESYSTEM = 42,
    /* A multi-writer CWAL transaction was aborted because it conflicted with
     * another writer: one that committed to a member it used, or changed a
     * table in any member. Later statements return ZOVA_CONFLICT until rollback,
     * which succeeds. Retry the whole transaction: Zova never replays it.
     * On database files also after a call that failed, as when it is
     * interrupted or has no memory, and took the open transaction with it.
     * Distinct from ZOVA_BUSY and ZOVA_BUSY_SNAPSHOT. */
    ZOVA_CONFLICT = 43,
    ZOVA_OBJECT_NOT_FOUND = 50,
    ZOVA_OBJECT_ALREADY_EXISTS = 51,
    ZOVA_OBJECT_CHUNK_NOT_FOUND = 52,
    ZOVA_OBJECT_CHUNK_HASH_MISMATCH = 53,
    ZOVA_OBJECT_CORRUPT = 54,
    ZOVA_OBJECT_MANIFEST_INVALID = 55,
    ZOVA_OBJECT_RANGE_INVALID = 56,
    ZOVA_OBJECT_TOO_LARGE = 57,
    ZOVA_OBJECT_TRANSACTION_ACTIVE = 58,
    ZOVA_OBJECT_WRITER_CLOSED = 59,
    ZOVA_OBJECT_READER_CLOSED = 63,
    ZOVA_BOUND_STORE_EXISTS = 60,
    ZOVA_BOUND_STORE_NOT_FOUND = 61,
    ZOVA_BOUND_STORE_INVALID = 62,
    /* Every bound-store slot is taken: a database binds at most 30 stores.
     * Unbind a store first; retrying the same bind does not help. */
    ZOVA_BOUND_STORE_LIMIT = 64,
    ZOVA_VECTOR_COLLECTION_EXISTS = 70,
    ZOVA_VECTOR_COLLECTION_NOT_FOUND = 71,
    ZOVA_VECTOR_NOT_FOUND = 72,
    ZOVA_VECTOR_DIMENSION_MISMATCH = 73,
    ZOVA_VECTOR_CORRUPT = 74,
    ZOVA_VECTOR_INVALID = 75,
    ZOVA_GRAPH_EXISTS = 80,
    ZOVA_GRAPH_NOT_FOUND = 81,
    ZOVA_GRAPH_NODE_NOT_FOUND = 82,
    ZOVA_GRAPH_EDGE_NOT_FOUND = 83,
    ZOVA_GRAPH_INVALID = 84,
    ZOVA_EXTENSION_NOT_FOUND = 90,
    ZOVA_EXTENSION_EXISTS = 91,
    ZOVA_EXTENSION_INVALID = 92,
    ZOVA_EXTENSION_INCOMPATIBLE = 93,
    ZOVA_EXTENSION_UNAVAILABLE = 94,
    ZOVA_KV_TOO_LARGE = 95,
    ZOVA_KV_CORRUPT = 96,
    /* Replication (100-109, #366). Under the backpressure policy, a write
     * transaction while the copy lag is at its limit. Retry after the
     * producer catches up. Distinct from a full disk. */
    ZOVA_REPLICATION_BACKPRESSURE = 100,
    /* The history was invalidated; the replication status names the reason
     * and the last valid k. Standbys must be created again from a bootstrap. */
    ZOVA_REPLICATION_HISTORY_INVALIDATED = 101,
    /* The envelope asked for is no longer retained. The standby must be
     * created again from a bootstrap. */
    ZOVA_REPLICATION_HISTORY_UNAVAILABLE = 102,
    /* A member of a replication-enabled set was changed outside Zova. Writes
     * continue; the producer and envelope reads fail until the history is
     * minted again. */
    ZOVA_REPLICATION_HISTORY_DISCONTINUITY = 103,
    /* The envelope or request names another history_id. */
    ZOVA_REPLICATION_HISTORY_MISMATCH = 104,
    /* The envelope asked for is not cut yet. Retry later. */
    ZOVA_REPLICATION_ENVELOPE_NOT_READY = 105,
    /* The standby received envelope k while it expected received + 1. */
    ZOVA_REPLICATION_ENVELOPE_OUT_OF_ORDER = 106,
    /* The standby's sidecar or the bootstrap is missing or invalid. Delete
     * the standby and create it again from a bootstrap. */
    ZOVA_REPLICATION_NEEDS_BOOTSTRAP = 107,
    /* A read-write open of a replication standby through zova_database.
     * Open it read-only, or promote it first. */
    ZOVA_REPLICATION_STANDBY = 108,
    /* The envelope or bootstrap bytes are invalid, or the envelope does not
     * continue the standby's received position. Ship it again; the standby
     * is unchanged. */
    ZOVA_REPLICATION_ENVELOPE_CORRUPT = 109,
    /* Prepared transactions (110-111). */
    /* The prepared-transaction id is held or recorded on this set. Ids are
     * never reused, also not after zova_database_forget_prepared. Nothing
     * was prepared. */
    ZOVA_PREPARED_ID_IN_USE = 110,
    /* A commit resolution, or an enable of replication, found a store the
     * prepared transaction writes changed since its prepare: another store,
     * another incarnation of it, or no longer at the prepare's base. An
     * invariant violation to investigate, not a retryable conflict. Nothing
     * was applied or enabled and the transaction stays prepared. An abort
     * still resolves it, with one exception: an abort is recorded in the
     * first member the transaction writes (main, else the store in the lowest
     * slot), and returns this status too if that is another store or another
     * incarnation of it. */
    ZOVA_PREPARED_MEMBER_CHANGED = 111,
    /* 112 is reserved: 2.0 pre-releases returned it for a prepare on a
     * replication-enabled set. No status ever uses it again. */
    /* Change tracking (113-119, #413). A write to a tracked table while its
     * history is over a hard limit after the bounded cleanup. The refused
     * statement changed nothing; an open transaction stays open. Retry after
     * an acknowledgement or zova_database_maintain_tracking makes progress. */
    ZOVA_TRACKING_BACKPRESSURE = 113,
    /* The consumer expired; zova_database_tracking_consumer_expiry names the
     * reason. Register it again: it resumes at the head. */
    ZOVA_TRACKING_EXPIRED = 114,
    /* The table's history was reset, or the cursor belongs to an earlier
     * tracking of the table, history or registration of the consumer.
     * Register the consumer again, or read without the cursor. */
    ZOVA_TRACKING_INCARNATION_CHANGED = 115,
    /* The table is not tracked. */
    ZOVA_TRACKING_NOT_TRACKED = 116,
    /* The table is already tracked. */
    ZOVA_TRACKING_ALREADY_TRACKED = 117,
    /* No consumer of that name is registered for the table. */
    ZOVA_TRACKING_CONSUMER_NOT_FOUND = 118,
    /* The tracked table was dropped. Only zova_database_untrack_table, with
     * the name it was tracked under, removes its history. */
    ZOVA_TRACKING_ORPHANED = 119,
    /* Online index builds (120-122, #419). The index under the build was
     * dropped, replaced or renamed, or another execution of the same build
     * took over. The build stops; zova_database_list_index_builds says what
     * is left. */
    ZOVA_INDEX_CHANGED = 120,
    /* The build's execution spent its snapshot budget (max_snapshots). The
     * build is left resumable: resume or cancel it. */
    ZOVA_INDEX_BUILD_EXPIRED = 121,
    /* An index or table of the requested name exists. */
    ZOVA_INDEX_EXISTS = 122,
} zova_status;

typedef enum zova_vector_metric {
    ZOVA_VECTOR_METRIC_COSINE = 0,
    ZOVA_VECTOR_METRIC_L2 = 1,
    ZOVA_VECTOR_METRIC_DOT = 2,
} zova_vector_metric;

typedef enum zova_vector_element_type {
    ZOVA_VECTOR_ELEMENT_TYPE_F32 = 0,
    ZOVA_VECTOR_ELEMENT_TYPE_F16 = 1,
    ZOVA_VECTOR_ELEMENT_TYPE_I8 = 2,
} zova_vector_element_type;

typedef enum zova_vector_multi_i8_search_mode {
    ZOVA_VECTOR_MULTI_I8_SEARCH_GLOBAL_MIN_COSINE = 0,
    ZOVA_VECTOR_MULTI_I8_SEARCH_CBM_PREFILTER_MIN_COSINE = 1,
} zova_vector_multi_i8_search_mode;

typedef enum zova_vector_multi_i8_aggregation {
    ZOVA_VECTOR_MULTI_I8_AGGREGATION_MIN_COSINE = 0,
} zova_vector_multi_i8_aggregation;

typedef enum zova_graph_target_type {
    ZOVA_GRAPH_TARGET_NONE = 0,
    ZOVA_GRAPH_TARGET_RECORD = 1,
    ZOVA_GRAPH_TARGET_OBJECT = 2,
    ZOVA_GRAPH_TARGET_OBJECT_CHUNK = 3,
    ZOVA_GRAPH_TARGET_VECTOR = 4,
    ZOVA_GRAPH_TARGET_ENTITY = 5,
    ZOVA_GRAPH_TARGET_FACT = 6,
    ZOVA_GRAPH_TARGET_CONCEPT = 7,
    ZOVA_GRAPH_TARGET_EXTERNAL = 8,
} zova_graph_target_type;

typedef enum zova_graph_neighbor_direction {
    ZOVA_GRAPH_NEIGHBOR_OUTGOING = 0,
    ZOVA_GRAPH_NEIGHBOR_INCOMING = 1,
} zova_graph_neighbor_direction;

typedef enum zova_step_result {
    ZOVA_STEP_ROW = 1,
    ZOVA_STEP_DONE = 2,
} zova_step_result;

typedef enum zova_column_type {
    ZOVA_COLUMN_INTEGER = 1,
    ZOVA_COLUMN_FLOAT = 2,
    ZOVA_COLUMN_TEXT = 3,
    ZOVA_COLUMN_BLOB = 4,
    ZOVA_COLUMN_NULL = 5,
} zova_column_type;

typedef enum zova_sql_value_type {
    ZOVA_SQL_VALUE_NULL = 0,
    ZOVA_SQL_VALUE_INTEGER = 1,
    ZOVA_SQL_VALUE_FLOAT = 2,
    ZOVA_SQL_VALUE_TEXT = 3,
    ZOVA_SQL_VALUE_BLOB = 4,
} zova_sql_value_type;

typedef enum zova_sql_result_type {
    ZOVA_SQL_RESULT_NULL = 0,
    ZOVA_SQL_RESULT_INTEGER = 1,
    ZOVA_SQL_RESULT_FLOAT = 2,
    ZOVA_SQL_RESULT_TEXT = 3,
    ZOVA_SQL_RESULT_BLOB = 4,
    ZOVA_SQL_RESULT_ERROR = 5,
} zova_sql_result_type;

enum {
    ZOVA_SQL_FUNCTION_DETERMINISTIC = 1u << 0,
    ZOVA_SQL_FUNCTION_DIRECT_ONLY = 1u << 1,
    ZOVA_SQL_FUNCTION_INNOCUOUS = 1u << 2
};

/* Borrowed SQLite argument value, valid only during the callback. */
typedef struct zova_sql_value {
    zova_sql_value_type value_type;
    int64_t int64_value;
    double double_value;
    const void *data;
    size_t data_len;
} zova_sql_value;

/*
 * Callback result. Zova copies text/blob/error bytes before the callback result
 * is applied. `result_type` is an int so invalid foreign values can be reported
 * as SQLite callback errors.
 */
typedef struct zova_sql_result {
    int result_type;
    int64_t int64_value;
    double double_value;
    const void *data;
    size_t data_len;
    const char *error_message;
    size_t error_message_len;
} zova_sql_result;

typedef struct zova_sql_function_call {
    void *user_data;
    size_t argc;
    const zova_sql_value *argv;
} zova_sql_function_call;

typedef void (*zova_sql_scalar_callback)(void *user_data, const zova_sql_function_call *call, zova_sql_result *out_result);
typedef void (*zova_sql_destroy_callback)(void *user_data);

/* SHA-256 identity of full object bytes. */
typedef struct zova_object_id {
    uint8_t bytes[32];
} zova_object_id;

/* SHA-256 identity of one stored object chunk. */
typedef struct zova_object_chunk_id {
    uint8_t bytes[32];
} zova_object_chunk_id;

/* Owned byte buffer returned by Zova. Free with zova_buffer_free. */
typedef struct zova_buffer {
    uint8_t *data;
    size_t len;
} zova_buffer;

/* Owned message returned by no-handle operations. Free with zova_message_free. */
typedef struct zova_message {
    char *data;
    size_t len;
} zova_message;

/* Owned text returned by Zova. Free with zova_text_free. */
typedef struct zova_text {
    char *data;
    size_t len;
} zova_text;

/* Owned app notification returned by Zova. Free with zova_notification_free. */
typedef struct zova_notification {
    char *channel;
    size_t channel_len;
    char *payload;
    size_t payload_len;
    uint64_t sequence;
    uint64_t dropped_before;
} zova_notification;

/* One flat manifest row. Chunks are ordered by index. */
typedef struct zova_object_manifest_chunk {
    uint64_t index;
    zova_object_chunk_id hash;
    uint64_t offset;
    uint64_t size_bytes;
} zova_object_manifest_chunk;

/* Owned flat object manifest. Free with zova_object_manifest_free. */
typedef struct zova_object_manifest {
    zova_object_id object_id;
    uint64_t size_bytes;
    uint64_t chunk_count;
    const char *chunker;
    zova_object_manifest_chunk *chunks;
    size_t chunks_len;
} zova_object_manifest;

typedef enum zova_object_storage_profile {
    ZOVA_OBJECT_PROFILE_DEDUPLICATION = 0,
    ZOVA_OBJECT_PROFILE_STREAMING = 1,
} zova_object_storage_profile;

typedef struct zova_object_put_options {
    int profile;
} zova_object_put_options;

/*
 * Compression for object chunks a database handle writes. Request structs
 * carry it as a raw C int, like zova_object_storage_profile.
 */
typedef enum zova_object_compression {
    ZOVA_OBJECT_COMPRESSION_NONE = 0,
    ZOVA_OBJECT_COMPRESSION_LZ4 = 1,
} zova_object_compression;

/*
 * Selects the compression for object chunks this handle writes from now on:
 * object_put*, object writers opened afterwards, and object_chunk_put*. With
 * ZOVA_OBJECT_COMPRESSION_LZ4 a chunk is stored as an LZ4 block only when that
 * is smaller. Object and chunk ids, manifests, sizes and deduplication do not
 * change, and reads decode every stored encoding whatever this setting is.
 * The setting belongs to the handle and is not persisted; the default is
 * ZOVA_OBJECT_COMPRESSION_NONE. Unknown values return ZOVA_INVALID_ARGUMENT.
 */
typedef struct zova_object_set_compression_request {
    zova_database *db;
    int compression;
} zova_object_set_compression_request;

typedef struct zova_vector_collection_options {
    uint32_t dimensions;
    /*
     * Raw C int for ABI layout stability. Use ZOVA_VECTOR_METRIC_* constants.
     * This avoids enum-size differences from compiler options such as
     * -fshort-enums while still keeping named metric values.
     */
    int metric;
    int element_type;
} zova_vector_collection_options;

typedef struct zova_vector_values {
    int element_type;
    const float *f32_values;
    const uint16_t *f16_values;
    const int8_t *i8_values;
    size_t values_len;
} zova_vector_values;

/* Owned vector returned by Zova. Free with zova_vector_free. */
typedef struct zova_vector {
    char *id;
    size_t id_len;
    int element_type;
    float *f32_values;
    uint16_t *f16_values;
    int8_t *i8_values;
    size_t values_len;
} zova_vector;

typedef struct zova_vector_search_result {
    char *id;
    size_t id_len;
    double distance;
} zova_vector_search_result;

/* Owned vector search results. Free with zova_vector_search_results_free. */
typedef struct zova_vector_search_results {
    zova_vector_search_result *items;
    size_t len;
} zova_vector_search_results;

/* Owned vector collection info. Free with zova_vector_collection_info_free. */
typedef struct zova_vector_collection_info {
    char *name;
    size_t name_len;
    uint32_t dimensions;
    int metric;
    int element_type;
    uint64_t vector_count;
} zova_vector_collection_info;

/* Owned vector collection list. Free with zova_vector_collection_list_free. */
typedef struct zova_vector_collection_list {
    zova_vector_collection_info *items;
    size_t len;
} zova_vector_collection_list;

/* Borrowed input row for zova_vector_put_many. */
typedef struct zova_vector_input {
    const char *id;
    zova_vector_values values;
} zova_vector_input;

/* Owned graph info. Free with zova_graph_info_free. */
typedef struct zova_graph_info {
    char *name;
    size_t name_len;
    uint64_t node_count;
    uint64_t edge_count;
} zova_graph_info;

/* Owned graph list. Free with zova_graph_list_free. */
typedef struct zova_graph_list {
    zova_graph_info *items;
    size_t len;
} zova_graph_list;

/* Owned extension info. Free with zova_extension_info_free. */
typedef struct zova_extension_info {
    char *name;
    size_t name_len;
    char *version;
    size_t version_len;
    char *storage_prefix;
    size_t storage_prefix_len;
    char *zova_abi_min;
    size_t zova_abi_min_len;
    char *capabilities;
    size_t capabilities_len;
    uint8_t required;
    int64_t installed_at_unix;
    char *manifest_json;
    size_t manifest_json_len;
} zova_extension_info;

/* Owned extension info list. Free with zova_extension_list_free. */
typedef struct zova_extension_list {
    zova_extension_info *items;
    size_t len;
} zova_extension_list;

/* Owned graph node. Free with zova_graph_node_free. */
typedef struct zova_graph_node {
    char *graph_name;
    size_t graph_name_len;
    char *node_id;
    size_t node_id_len;
    char *kind;
    size_t kind_len;
    int target_type;
    char *target_namespace;
    size_t target_namespace_len;
    uint8_t has_target_namespace;
    char *target_ref;
    size_t target_ref_len;
    uint8_t has_target_ref;
} zova_graph_node;

/* Owned exact graph edge. Free with zova_graph_edge_free. */
typedef struct zova_graph_edge {
    char *graph_name;
    size_t graph_name_len;
    char *from_node_id;
    size_t from_node_id_len;
    char *edge_type;
    size_t edge_type_len;
    char *to_node_id;
    size_t to_node_id_len;
} zova_graph_edge;

typedef struct zova_graph_neighbor_result {
    char *node_id;
    size_t node_id_len;
    char *kind;
    size_t kind_len;
    char *edge_type;
    size_t edge_type_len;
} zova_graph_neighbor_result;

/* Owned graph neighbor results. Free with zova_graph_neighbor_results_free. */
typedef struct zova_graph_neighbor_results {
    zova_graph_neighbor_result *items;
    size_t len;
} zova_graph_neighbor_results;

typedef struct zova_graph_keyed_neighbor_result {
    int64_t edge_key;
    int64_t neighbor_node_key;
    char *node_id;
    size_t node_id_len;
    char *kind;
    size_t kind_len;
    char *edge_type;
    size_t edge_type_len;
} zova_graph_keyed_neighbor_result;

/* Owned keyed graph neighbor results. */
typedef struct zova_graph_keyed_neighbor_results {
    zova_graph_keyed_neighbor_result *items;
    size_t len;
} zova_graph_keyed_neighbor_results;

typedef struct zova_graph_keyed_node_result {
    uint8_t found; int64_t node_key; char *node_id; size_t node_id_len;
    char *kind; size_t kind_len; int64_t created_order;
} zova_graph_keyed_node_result;
typedef struct zova_graph_keyed_node_results { zova_graph_keyed_node_result *items; size_t len; } zova_graph_keyed_node_results;
typedef struct zova_graph_keyed_edge_result {
    uint8_t found; int64_t edge_key; int64_t source_node_key;
    char *edge_type; size_t edge_type_len; int64_t target_node_key; int64_t created_order;
} zova_graph_keyed_edge_result;
typedef struct zova_graph_keyed_edge_results { zova_graph_keyed_edge_result *items; size_t len; } zova_graph_keyed_edge_results;
typedef struct zova_graph_edge_payload_result {
    uint8_t found;
    int64_t edge_key;
    uint8_t *payload;
    size_t payload_len;
} zova_graph_edge_payload_result;
typedef struct zova_graph_edge_payload_results { zova_graph_edge_payload_result *items; size_t len; } zova_graph_edge_payload_results;

/* Public diagnostic ABI: elapsed *_ms values retain their named scopes/units.
 * Graph subphases overlap graph totals; do not sum every timing field.
 * A skipped stage contributes zero; timer resolution can also produce zero.
 * There is no general unavailable/cache-hit marker. Interpret complete samples
 * only after success. Preserve this layout; new incompatible measurements need
 * an additive interface. See API_STABILITY.md, Public profiling contracts. */
typedef struct zova_fresh_build_profile {
    double validation_ms;
    double table_load_ms;
    double fts_load_ms;
    double graph_load_ms;
    double graph_validation_ms;
    double graph_key_generation_ms;
    double graph_node_load_ms;
    double graph_edge_load_ms;
    double vector_load_ms;
    double index_build_ms;
    double commit_ms;
    uint64_t table_rows;
    uint64_t fts_rows;
    uint64_t vector_rows;
    uint64_t payload_bytes;
} zova_fresh_build_profile;

typedef struct zova_fresh_value {
    int value_type;
    int64_t int64_value;
    double float64_value;
    const uint8_t *bytes;
    size_t bytes_len;
} zova_fresh_value;

typedef struct zova_graph_scan_cursor {
    int64_t created_order;
    int64_t key;
} zova_graph_scan_cursor;

typedef struct zova_graph_scan_node {
    int64_t node_key;
    char *node_id;
    size_t node_id_len;
    char *kind;
    size_t kind_len;
    int64_t created_order;
} zova_graph_scan_node;

typedef struct zova_graph_scan_edge {
    int64_t edge_key;
    int64_t source_node_key;
    char *edge_type;
    size_t edge_type_len;
    int64_t target_node_key;
    int64_t created_order;
} zova_graph_scan_edge;

/* Owned independently paged node and edge topology rows. */
typedef struct zova_graph_scan_results {
    zova_graph_scan_node *nodes;
    size_t nodes_len;
    zova_graph_scan_edge *edges;
    size_t edges_len;
    uint8_t has_more_nodes;
    uint8_t has_more_edges;
} zova_graph_scan_results;

typedef struct zova_graph_walk_result {
    char *node_id;
    size_t node_id_len;
    char *kind;
    size_t kind_len;
    uint32_t depth;
    char *predecessor_node_id;
    size_t predecessor_node_id_len;
    uint8_t has_predecessor_node_id;
    char *edge_type;
    size_t edge_type_len;
    uint8_t has_edge_type;
} zova_graph_walk_result;

/* Owned graph walk results. Free with zova_graph_walk_results_free. */
typedef struct zova_graph_walk_results {
    zova_graph_walk_result *items;
    size_t len;
} zova_graph_walk_results;

/* Diagnostic stages and counters for one profiled directional graph walk.
 * Timings are elapsed milliseconds. Counters count named execution events,
 * not estimates. adjacency_prepare_ms includes setup/constant binding;
 * bfs_bookkeeping_allocation_ms includes residual traversal and cleanup.
 * Zero is not an unavailable/cache-hit marker (skipped work and timer rounding
 * can both produce zero). Complete samples require success. This public layout
 * and field meanings remain ABI contracts; see API_STABILITY.md. */
typedef struct zova_graph_walk_profile {
    double mutex_wait_ms;
    double root_lookup_ms;
    double adjacency_prepare_ms;
    double adjacency_execute_ms;
    double bfs_bookkeeping_allocation_ms;
    double c_abi_result_export_ms;
    double total_profiled_ms;
    uint64_t frontier_expansions;
    uint64_t adjacency_query_binds;
    uint64_t adjacency_rows_stepped;
    uint64_t result_count;
} zova_graph_walk_profile;

enum {
    ZOVA_OPEN_READ_ONLY = 1u << 0
};

/*
 * *_STORE_FILES copies every bound store into its own file beside the
 * destination, as a set with a store not named "default" is copied, so each
 * store file keeps every table in it. zova_database_restore_to_memory takes
 * no such flag (ZOVA_INVALID_ARGUMENT).
 */
enum {
    ZOVA_BACKUP_NO_VERIFY = 1u << 0,
    ZOVA_BACKUP_STORE_FILES = 1u << 1,
    ZOVA_COMPACT_NO_VERIFY = 1u << 0,
    ZOVA_COMPACT_STORE_FILES = 1u << 1,
    ZOVA_RESTORE_NO_VERIFY = 1u << 0,
    ZOVA_RESTORE_STORE_FILES = 1u << 1
};

/*
 * ZOVA_MIGRATE_NO_VERIFY skips the verification of the migrated copy. A source
 * file in which a format step builds a table again from its rows is checked for
 * damage all the same (ZOVA_CORRUPT); see docs/storage-compatibility.md.
 */
enum {
    ZOVA_MIGRATE_NO_VERIFY = 1u << 0
};

typedef enum zova_format_compatibility {
    ZOVA_FORMAT_CURRENT = 0,
    ZOVA_FORMAT_MIGRATABLE = 1,
    ZOVA_FORMAT_UNSUPPORTED_LEGACY = 2,
    ZOVA_FORMAT_UNSUPPORTED_FUTURE = 3
} zova_format_compatibility;

typedef struct zova_database_format_info {
    uint32_t format_version;
    int compatibility;
} zova_database_format_info;

typedef struct zova_database_probe_format_request {
    const char *path;
    zova_database_format_info *out_info;
    zova_message *out_error_message;
} zova_database_probe_format_request;

typedef struct zova_database_migrate_request {
    const char *source_path;
    const char *destination_path;
    uint32_t flags;
    zova_message *out_error_message;
} zova_database_migrate_request;

/* Declared in zova_plugin.h; hosts that link plugins include that header. */
struct zova_plugin_descriptor_v1;

/*
 * zova_database_migrate with host-supplied extension code. Migration verifies
 * the destination with every installed extension, so a database that has a
 * non-bundled extension installed needs that extension's code here: trusted
 * .zovaext bundle paths, plugin descriptors linked into the process, or both.
 * Both counts may be zero, which equals zova_database_migrate. Descriptors are
 * borrowed for the duration of the call.
 */
typedef struct zova_database_migrate_extensions_request {
    const char *source_path;
    const char *destination_path;
    uint32_t flags;
    const char *const *extension_bundle_paths;
    size_t extension_bundle_count;
    const char *trust_store_path;
    const struct zova_plugin_descriptor_v1 *const *plugins;
    size_t plugin_count;
    zova_message *out_error_message;
} zova_database_migrate_extensions_request;

/*
 * Progress reporting for backup, compact and migrate.
 *
 * phase fixes the unit of done and total: COPY counts SQLite pages of the
 * source member, MIGRATE counts format steps, VERIFY counts stored objects,
 * chunks, vectors and KV entries together, and PUBLISH counts member files.
 * member is ZOVA_PROGRESS_MEMBER_NONE for VERIFY and PUBLISH, which cover the
 * whole set. slot is the bound store's slot (zova_database_list_stores), which
 * tells apart several stores of one kind, and 0 for the main database and for
 * VERIFY and PUBLISH; a migrated store reports the slot the migrated set gives
 * it. Events for one phase, member and slot keep total fixed, never decrease
 * done, and end with done == total. Calls are throttled to whole-percent
 * changes, plus the first and last event of each phase, member and slot.
 *
 * The callback runs synchronously on the calling thread and must not call
 * Zova functions on the same database handle. The progress pointer is
 * borrowed for the call. A non-zero return cancels the operation through the
 * same cleanup as any failure at that point and the call returns
 * ZOVA_INTERRUPTED: a cancelled backup or compact removes its destination, and
 * a cancelled migration leaves the source set unchanged and creates no
 * destination files. The last migration event follows the commit of the
 * destination set, so its return value is ignored.
 */
typedef enum zova_progress_phase {
    ZOVA_PROGRESS_COPY = 0,
    ZOVA_PROGRESS_MIGRATE = 1,
    ZOVA_PROGRESS_VERIFY = 2,
    ZOVA_PROGRESS_PUBLISH = 3
} zova_progress_phase;

typedef enum zova_progress_member {
    ZOVA_PROGRESS_MEMBER_NONE = 0,
    ZOVA_PROGRESS_MEMBER_MAIN = 1,
    ZOVA_PROGRESS_MEMBER_OBJECT_STORE = 2,
    ZOVA_PROGRESS_MEMBER_VECTOR_STORE = 3,
    ZOVA_PROGRESS_MEMBER_GRAPH_STORE = 4
} zova_progress_member;

typedef struct zova_progress {
    uint32_t phase;
    uint32_t member;
    uint64_t done;
    uint64_t total;
    uint32_t slot;
} zova_progress;

typedef int32_t (*zova_progress_fn)(void *user_data, const zova_progress *progress);

/*
 * zova_database_migrate_with_extensions plus progress. progress may be NULL,
 * which equals zova_database_migrate_with_extensions.
 */
typedef struct zova_database_migrate_progress_request {
    const char *source_path;
    const char *destination_path;
    uint32_t flags;
    const char *const *extension_bundle_paths;
    size_t extension_bundle_count;
    const char *trust_store_path;
    const struct zova_plugin_descriptor_v1 *const *plugins;
    size_t plugin_count;
    zova_progress_fn progress;
    void *progress_user_data;
    zova_message *out_error_message;
} zova_database_migrate_progress_request;

/* Open/create requests use C strings and may return an owned error message. */
typedef struct zova_database_open_request {
    const char *path;
    zova_database **out_db;
    zova_message *out_error_message;
} zova_database_open_request;

/*
 * Create a fully initialized volatile in-memory database. The database is
 * isolated, never creates database/WAL/journal files, and is reclaimed when
 * the returned handle is closed. The path-based zova_database_create also
 * accepts ":memory:" as its path.
 */
typedef struct zova_database_create_memory_request {
    zova_database **out_db;
    zova_message *out_error_message;
} zova_database_create_memory_request;

/*
 * Restore a valid .zova backup file into a new volatile in-memory database
 * handle. flags uses ZOVA_RESTORE_NO_VERIFY; by default the in-memory copy is
 * verified after the restore.
 */
typedef struct zova_database_restore_to_memory_request {
    const char *source_path;
    uint32_t flags;
    zova_database **out_db;
    zova_message *out_error_message;
} zova_database_restore_to_memory_request;

/*
 * Fresh-database options. page_size = 0 preserves SQLite's default. The new
 * file database is a CWAL set of one file (see docs/concurrency.md).
 */
typedef struct zova_database_create_options_request {
    const char *path;
    uint32_t page_size;
    zova_database **out_db;
    zova_message *out_error_message;
} zova_database_create_options_request;

/*
 * Additive open options for existing .zova files. flags = 0 opens read/write.
 * ZOVA_OPEN_READ_ONLY opens the SQLite handle read-only. busy_timeout_ms = 0
 * leaves SQLite's default busy handling unchanged.
 */
typedef struct zova_database_open_options_request {
    const char *path;
    uint32_t flags;
    uint32_t busy_timeout_ms;
    zova_database **out_db;
    zova_message *out_error_message;
} zova_database_open_options_request;

/*
 * Open/create while loading explicitly trusted local .zovaext bundles. The
 * bundle code is kept loaded for the lifetime of the returned database handle.
 * Passing extension_bundle_count = 0 is equivalent to the normal bundled
 * registry path. create_with_extensions requires flags = 0 and
 * busy_timeout_ms = 0; open_with_extensions accepts ZOVA_OPEN_READ_ONLY and a
 * busy timeout like zova_database_open_with_options.
 */
typedef struct zova_database_open_extensions_request {
    const char *path;
    uint32_t flags;
    uint32_t busy_timeout_ms;
    const char *const *extension_bundle_paths;
    size_t extension_bundle_count;
    const char *trust_store_path;
    zova_database **out_db;
    zova_message *out_error_message;
} zova_database_open_extensions_request;

/*
 * zova_database_open_extensions_request plus C-v1 plugin descriptors already
 * linked into the host process. Linked plugins need no .zovaext bundle and no
 * trust record: the host vouches for code it links. They are composed with the
 * bundled registry and any listed bundles exactly as bundle plugins are. Every
 * descriptor, and everything it points to, must stay valid until the returned
 * handle is closed. NULL entries are INVALID_ARGUMENT. With both counts zero
 * the calls behave like their _with_extensions counterparts.
 */
typedef struct zova_database_open_plugins_request {
    const char *path;
    uint32_t flags;
    uint32_t busy_timeout_ms;
    const char *const *extension_bundle_paths;
    size_t extension_bundle_count;
    const char *trust_store_path;
    const struct zova_plugin_descriptor_v1 *const *plugins;
    size_t plugin_count;
    zova_database **out_db;
    zova_message *out_error_message;
} zova_database_open_plugins_request;

/*
 * Local extension bundle management. verify loads the entrypoint without
 * trusting the bundle. trust records the manifest/library hash in the selected
 * trust store. A NULL trust_store_path uses Zova's default trust store.
 */
typedef struct zova_extension_bundle_request {
    const char *bundle_path;
    const char *trust_store_path;
    zova_message *out_error_message;
} zova_extension_bundle_request;

typedef struct zova_extension_bundle_untrust_request {
    const char *identifier;
    const char *trust_store_path;
    uint8_t *out_removed;
    zova_message *out_error_message;
} zova_extension_bundle_untrust_request;

/*
 * Conversion never mutates the source and never overwrites the destination. It
 * returns ZOVA_DESTINATION_EXISTS before it writes anything when a deleted
 * database left a non-empty "-wal" or "-journal" file, a "-prep" directory with
 * an unresolved prepared transaction, a "-zwal" file with commits, or the
 * "-node", "-repl" or "-standby" of a replicating database or standby at the
 * destination's name. The message names it, and Zova never deletes it.
 */
typedef struct zova_convert_sqlite_to_zova_request {
    const char *source_path;
    const char *dest_path;
    zova_message *out_error_message;
} zova_convert_sqlite_to_zova_request;

/*
 * Operational copy requests never overwrite destination files. By default Zova
 * opens and verifies the destination after the copy. Use *_NO_VERIFY flags only
 * when the caller will verify separately.
 *
 * A database whose bound stores are all named "default" is copied into one
 * self-contained file. That copy holds only Zova's storage of each store, so
 * it fails with ZOVA_MISUSE, naming the store and the object, when a store
 * file holds a table, view, index or trigger Zova does not own. Any other
 * set, and every set with the *_STORE_FILES flag, is copied as a set: each
 * bound store into a new file beside the destination,
 * "<stem>.<kind>s.<name>.zova", bound to the copied main; none of those files
 * may exist (ZOVA_DESTINATION_EXISTS). In-memory restore holds stores inline
 * and fails with ZOVA_MISUSE for such a set.
 *
 * Backup and compact write each file as "<its name>.<random>.unfinished" and
 * rename it once the whole copy is complete, the main file last. After a crash
 * such files can be deleted. Creating a database file and converting a SQLite
 * file work the same way. When another file took a name meanwhile, the call
 * returns ZOVA_DESTINATION_EXISTS. It does so before it writes anything when a
 * deleted database left a non-empty "-wal" or "-journal" file, or a "-zwal"
 * file with commits, at one of the names, or a "-prep" directory with an
 * unresolved prepared transaction or the "-node", "-repl" or "-standby" of a
 * replicating database or standby at the destination's name, or a "-cwal-own"
 * naming another database at a store's name. The message names it, and Zova
 * never deletes it.
 *
 * Backup and compact return ZOVA_BUSY and write no file while a write outside
 * a transaction still runs on the same handle, such as an INSERT whose
 * RETURNING rows are not all read. Backup returns ZOVA_BUSY as well inside a
 * transaction with uncommitted changes in any file of the set; one that only
 * read does not stop it.
 *
 * Neither needs a lock that a prepared transaction or a write of another
 * handle holds. Both work while the handle has a query open; compact into one
 * file then needs the disk space of a second copy of main for a while, and
 * fails if an index of main uses an SQL function that the program registered.
 */
typedef struct zova_database_backup_request {
    zova_database *db;
    const char *destination_path;
    uint32_t flags;
} zova_database_backup_request;

typedef struct zova_database_compact_request {
    zova_database *db;
    const char *destination_path;
    uint32_t flags;
} zova_database_compact_request;

/*
 * zova_database_backup and zova_database_compact plus progress (see
 * zova_progress_fn). progress may be NULL, which equals the plain call.
 *
 * Inside an open transaction zova_database_vacuum, and zova_database_compact
 * on a set without bound stores, return ZOVA_OBJECT_TRANSACTION_ACTIVE and
 * change nothing.
 *
 * zova_database_vacuum, and VACUUM run as SQL, return ZOVA_MISUSE and change
 * nothing while a tracked table has neither a primary key nor an index: its
 * changes are logged by row number, which VACUUM changes. The error message
 * names the table. A compact copy keeps the row numbers.
 */
typedef struct zova_database_backup_progress_request {
    zova_database *db;
    const char *destination_path;
    uint32_t flags;
    zova_progress_fn progress;
    void *progress_user_data;
} zova_database_backup_progress_request;

typedef struct zova_database_compact_progress_request {
    zova_database *db;
    const char *destination_path;
    uint32_t flags;
    zova_progress_fn progress;
    void *progress_user_data;
} zova_database_compact_progress_request;

/*
 * zova_database_reclaim releases free pages of incremental auto-vacuum member
 * files in place, in short write transactions of at most step_pages pages
 * each (0 selects 1024), so other writers can run between steps. max_pages
 * bounds the pages released by the whole call across members; 0 releases
 * every free page. Members are reported in a fixed order: the main database,
 * then the attached object stores, vector stores and graph stores, each kind
 * by slot, with member set to a zova_progress_member value and slot to the
 * store's slot (0 for the main database). A member whose auto_vacuum is
 * ZOVA_AUTO_VACUUM_NONE releases nothing; zova_database_compact writes a copy
 * without its free pages. The call fails with ZOVA_OBJECT_TRANSACTION_ACTIVE
 * inside an explicit transaction; open object readers are allowed.
 * out_result is required and is reset before any work.
 */
typedef enum zova_auto_vacuum_mode {
    ZOVA_AUTO_VACUUM_NONE = 0,
    ZOVA_AUTO_VACUUM_FULL = 1,
    ZOVA_AUTO_VACUUM_INCREMENTAL = 2
} zova_auto_vacuum_mode;

enum {
    ZOVA_RECLAIM_MAX_MEMBERS = 31
};

typedef struct zova_reclaimed_member {
    uint32_t member;
    uint32_t auto_vacuum;
    uint32_t page_size;
    uint32_t slot;
    uint64_t pages_released;
    uint64_t free_pages_left;
} zova_reclaimed_member;

typedef struct zova_reclaim_result {
    size_t member_count;
    zova_reclaimed_member members[ZOVA_RECLAIM_MAX_MEMBERS];
} zova_reclaim_result;

typedef struct zova_database_reclaim_request {
    zova_database *db;
    uint64_t max_pages;
    uint32_t step_pages;
    zova_reclaim_result *out_result;
} zova_database_reclaim_request;

/*
 * WAL checkpoints for a whole database set: the main database and each
 * attached bound store. Members are reported in a fixed order: the main
 * database, then the attached object stores, vector stores and graph stores,
 * each kind by slot, with member set to a zova_progress_member value and slot
 * to the store's slot (0 for the main database).
 *
 * zova_database_checkpoint runs a WAL checkpoint of the given
 * zova_checkpoint_mode on every member (PASSIVE is 0, so a zero-initialized
 * request works). Members not in WAL mode report zero frames. busy is 1 when a
 * member's checkpoint could not finish because another handle held a lock;
 * the call still succeeds. It fails with ZOVA_OBJECT_TRANSACTION_ACTIVE inside
 * an explicit transaction. out_result is required and is reset before any
 * work.
 */
typedef enum zova_checkpoint_mode {
    ZOVA_CHECKPOINT_PASSIVE = 0,
    ZOVA_CHECKPOINT_FULL = 1,
    ZOVA_CHECKPOINT_RESTART = 2,
    ZOVA_CHECKPOINT_TRUNCATE = 3
} zova_checkpoint_mode;

enum {
    ZOVA_CHECKPOINT_MAX_MEMBERS = 31
};

typedef struct zova_checkpointed_member {
    uint32_t member;
    uint32_t busy;
    uint64_t wal_frames;
    uint64_t checkpointed_frames;
    uint32_t slot;
} zova_checkpointed_member;

typedef struct zova_checkpoint_result {
    size_t member_count;
    zova_checkpointed_member members[ZOVA_CHECKPOINT_MAX_MEMBERS];
} zova_checkpoint_result;

typedef struct zova_database_checkpoint_request {
    zova_database *db;
    uint32_t mode;
    zova_checkpoint_result *out_result;
} zova_database_checkpoint_request;

/*
 * The cross-file commit protocol (CWAL). Every set of files (the main
 * database and its bound stores) uses it: a transaction that writes several
 * members commits atomically across them, and one read sees every member at
 * one commit. An open needs no option. A set admits 64 read-write handles at
 * once (the next read-write open returns ZOVA_BUSY), and read-only opens are
 * unlimited. Do not open a member file with another SQLite library in the
 * same process: closing that connection releases this process's POSIX locks
 * on the file, including CWAL's. On Windows, CWAL needs NTFS
 * (ZOVA_UNSUPPORTED_FILESYSTEM) and limits the length of a member's path
 * (ZOVA_CANT_OPEN); see docs/concurrency.md.
 *
 * A database that 2.0.0-alpha.1 created or left without CWAL ("plain WAL")
 * returns ZOVA_MIGRATION_REQUIRED at open, like one from Zova 1.x, and its
 * files stay unchanged; zova_database_migrate writes a CWAL copy of it.
 * In-memory databases and the browser package have no such files and no CWAL.
 *
 * CWAL failures report ZOVA_COMMIT_SET_BROKEN, ZOVA_COMMIT_SET_NEEDS_REPAIR,
 * ZOVA_MEMBER_OWNED, ZOVA_UNSUPPORTED_FILESYSTEM and ZOVA_CONFLICT; the
 * zova_status enum documents each one's meaning and the caller's reaction.
 *
 * Read-only media and read-only directories (#296). A read-write open of a
 * database on a read-only filesystem, in a directory this process cannot
 * write in, or whose main file it cannot write, opens it read-only with no
 * status: zova_database_is_read_only sets *out to 1 on such a handle, and
 * on any handle opened read-only, else 0 (out is required). Writes then
 * return ZOVA_READ_ONLY. On a read-only filesystem every member opens with
 * SQLite's immutable=1, outside the commit protocol; this needs every member
 * on read-only media with an empty -wal, else the open returns
 * ZOVA_READ_ONLY ("the database has uncommitted recovery work and the medium
 * is read-only; open it once on writable media"). In a read-only directory
 * the normal reader path runs, and needs each member's -wal and -shm, and
 * under CWAL its sidecar files, to exist already (under CWAL, writable),
 * else ZOVA_READ_ONLY names the file. Creating a database, a store, a split
 * store or a migration destination on read-only media or in a read-only
 * directory returns ZOVA_READ_ONLY.
 */

/*
 * Replication (#366, 2.0 alpha surface). Zova provides local primitives and
 * no transport.
 *
 * zova_database_enable_replication switches the set this handle has open
 * to replication with a new history id, recorded in the node-local state
 * file <main>-node: it checkpoints every member, protects every member file,
 * creates the replication state, then opens the set again through the same
 * handle. Main adopts the history id later in a commit of its own that never
 * waits (history_adoption_pending in zova_replication_status). It
 * needs a read-write handle on a file (ZOVA_READ_ONLY, ZOVA_MISUSE for an
 * in-memory database), outside an explicit transaction
 * (ZOVA_OBJECT_TRANSACTION_ACTIVE), with no other handle on the set
 * (ZOVA_BUSY), and no live child handles or registered SQL functions on this
 * handle (ZOVA_MISUSE): register SQL functions afterwards. The ZOVA_MISUSE
 * message names the precondition that failed. A busy timeout set after open
 * returns to the value the handle was opened with. Outstanding prepared transactions stay
 * prepared and held, and resolve in the new history; if the members of one
 * are no longer what it prepared, the call returns
 * ZOVA_PREPARED_MEMBER_CHANGED and changes nothing. If a deleted database
 * left a "-zwal" file with commits at the name of a file of the set, the call
 * returns ZOVA_COMMIT_SET_NEEDS_REPAIR, names that file in the message and
 * changes nothing. If this process cannot write a file or directory of the
 * set, the call returns ZOVA_READ_ONLY, names it in the message and changes
 * nothing. If another process died in a bind and that bind cannot be undone
 * now, because a prepared transaction holds the main database, the call
 * returns ZOVA_BUSY, names the store in the message and changes nothing. On an
 * enabled set it does nothing.
 * options NULL selects every default. options->policy is a
 * zova_replication_policy value, 0 meaning
 * ZOVA_REPLICATION_POLICY_INVALIDATE; any other value is
 * ZOVA_INVALID_ARGUMENT. copy_lag_limit_bytes and retention_limit_bytes 0
 * select the default limit. min_cut_interval_ms is the producer's minimum
 * time between cuts (0: the default, 50 ms); commits within it share one
 * envelope.
 *
 * zova_database_disable_replication discards the history, removes the
 * protection and returns the set to cwal-2, with the same preconditions;
 * ZOVA_BUSY while a prepared transaction is outstanding, and ZOVA_READ_ONLY
 * as for the enable. On a set without replication it does nothing.
 *
 * zova_database_set_replication_options replaces the policy and limits of an
 * enabled set durably, all of them: a field that is 0, or options NULL,
 * restores defaults. Every handle of the set applies them from its next
 * write or checkpoint. It needs a read-write handle (ZOVA_READ_ONLY) and an
 * enabled set (ZOVA_MISUSE).
 *
 * zova_database_replication_status fills *out_status on any handle. On a set
 * without replication enabled is 0 and every other field is zero, with
 * history_id all '0'. invalidation_reason is a
 * zova_replication_invalidation_reason value, ZOVA_REPLICATION_REASON_NONE
 * unless invalidated is 1. invalidation_time_ms is Unix milliseconds with
 * one-second precision. Replication state is node-local: an enable or a
 * re-mint names the new history in the node state, and main adopts it later
 * in a commit of its own that never waits. Until then
 * history_adoption_pending is 1 and main_history_id is main's earlier id
 * (all '0' with has_main_history_id 0 when main has none).
 * path_adoption_pending is a mask of store slots whose file the node state
 * routes elsewhere than main's binding row, until main adopts the path.
 * open_prepared_records is how many prepared transactions are open, neither
 * committed nor aborted, in the history at last_k (at most 8); it is not how
 * many are held now, which zova_database_prepared_list returns.
 * retired_prepared_sidecars is how many prepare files of resolved
 * transactions wait to be removed. Both are 0 when enabled is 0.
 *
 * zova_database_remint_history gives up the current history (recording the
 * invalidation reason MANUAL unless it is invalidated already) and starts a
 * new one with a new history id. Existing standbys cannot continue against
 * the new history and must bootstrap again. It is the way out of
 * ZOVA_REPLICATION_HISTORY_DISCONTINUITY and of an invalidation. It needs a
 * read-write handle outside a transaction, and no other handle or producer
 * may have the set open (ZOVA_BUSY).
 * Outstanding prepared transactions stay prepared and held, and resolve in the new history; one whose members no
 * longer match fails it with ZOVA_PREPARED_MEMBER_CHANGED before anything
 * changes.
 *
 * zova_database_history_position sets the history id and the last cut k (0
 * before the first). zova_database_read_envelope returns envelope k of
 * history history_id in *out_buffer (free it with zova_buffer_free): opaque
 * bytes the caller ships to a standby. Not cut yet:
 * ZOVA_REPLICATION_ENVELOPE_NOT_READY; no longer retained:
 * ZOVA_REPLICATION_HISTORY_UNAVAILABLE; another history:
 * ZOVA_REPLICATION_HISTORY_MISMATCH; an invalidated history:
 * ZOVA_REPLICATION_HISTORY_INVALIDATED or _DISCONTINUITY. history_id is 32
 * hexadecimal characters, not NUL-terminated. Both return ZOVA_MISUSE on a
 * set without replication.
 *
 * zova_database_export_bootstrap writes a bootstrap of the live set to
 * dest_dir, a directory that must not exist yet: the files a standby starts
 * from with zova_standby_create, at cut k of the current history, which it
 * sets in *out_position. Other handles keep committing meanwhile. With a
 * non-NULL standby_name (1 to 64 bytes), the export also registers that
 * standby for retention at k, in the same durable step as the cut, so the
 * history keeps every envelope after k until the standby acknowledges or is
 * forgotten. A registration is a retention floor, not an acknowledgement
 * of receipt. With a NULL name, register the standby with
 * zova_database_acknowledge_standby before a later cut starts a new segment. After
 * an error the files it wrote are removed; a crash leaves dest_dir without
 * its position file, which zova_standby_create refuses
 * (ZOVA_REPLICATION_NEEDS_BOOTSTRAP): delete it and export again.
 *
 * zova_database_acknowledge_standby reports that standby standby_name received
 * every envelope through received and applied every one through applied.
 * The history keeps every envelope after the lowest received position (or
 * export registration) of its registered standbys, up to
 * retention_limit_bytes under the set's policy. Positions only advance: a
 * lower one than recorded changes nothing. The first acknowledgement of a
 * new name registers it, up to 32 names. Another history:
 * ZOVA_REPLICATION_HISTORY_MISMATCH. A standby that retention expired, or a
 * position whose next envelope is no longer retained:
 * ZOVA_REPLICATION_HISTORY_UNAVAILABLE (bootstrap it again or forget it).
 * A position past the last cut, applied past received, a name of 0 or more
 * than 64 bytes, or a 33rd name: ZOVA_INVALID_ARGUMENT.
 *
 * zova_database_forget_standby stops retaining history for standby_name;
 * segments only it held are reclaimed. An unknown name is not an error.
 *
 * Export, acknowledge and forget need a read-write handle (ZOVA_READ_ONLY)
 * outside a transaction (ZOVA_OBJECT_TRANSACTION_ACTIVE) on a set with
 * replication (ZOVA_MISUSE). Retention is bounded by retention_limit_bytes (0: 4 GiB)
 * and reclaims whole 64 MiB segments: under the invalidate policy the
 * history keeps at most the limit or the segment holding the last cut,
 * whichever is more, and expires the standbys that still need older
 * segments; retain keeps every segment a standby needs; backpressure fails
 * new write transactions with ZOVA_REPLICATION_BACKPRESSURE until an
 * acknowledgement or forget relieves it, and may exceed the limit by the
 * cuts of commits made before the gate closed.
 *
 * zova_producer_open opens the replication-enabled set at path as its
 * producer: a read-write handle of its own plus the set's producer lease.
 * Another live producer returns ZOVA_BUSY; the lease of a producer that died
 * is taken over. min_cut_interval_ms overrides the set's value for this
 * producer (0: the set's). zova_producer_run cuts every new commit into
 * envelopes and blocks until zova_producer_stop, then returns ZOVA_OK; it
 * returns ZOVA_REPLICATION_HISTORY_INVALIDATED or
 * ZOVA_REPLICATION_HISTORY_DISCONTINUITY once the history is invalidated,
 * or the status of the failed cut, with its text in out_error_message.
 * zova_producer_stop and zova_producer_close give no text: they return only
 * ZOVA_INVALID_ARGUMENT for a NULL handle and, for close, ZOVA_MISUSE.
 * zova_producer_stop may be called from any thread, also before run. Calling
 * run while it runs, or close while it runs, returns ZOVA_MISUSE. A
 * successful close frees the producer: make sure that no other thread still
 * calls run or stop on it. The producer keeps the set open, so enabling,
 * disabling or reminting waits for zova_producer_close.
 *
 * A standby is a replica of a replication-enabled set, written only through
 * its own zova_standby handle. zova_standby_create makes one at path from a
 * bootstrap directory: a position file plus <slot>.zova for each member at
 * that position. path, its -wal and -shm, and <path>-standby must not exist
 * (ZOVA_DESTINATION_EXISTS). A missing or invalid bootstrap returns
 * ZOVA_REPLICATION_NEEDS_BOOTSTRAP or ZOVA_REPLICATION_ENVELOPE_CORRUPT. A
 * crash during create, or an error after it began (ZOVA_BUSY too, on
 * Windows), leaves a standby that open refuses; delete path and
 * <path>-standby, then create it again.
 *
 * zova_standby_open recovers the standby (replica recovery, then the redo of
 * received envelopes) and returns its handle in *out_standby; close it with
 * zova_standby_close. One handle per standby: ZOVA_BUSY while another one has
 * it open or promotes it. A missing or invalid sidecar returns
 * ZOVA_REPLICATION_NEEDS_BOOTSTRAP. A missing store file returns
 * ZOVA_NOT_ZOVA_DATABASE, or ZOVA_CANTOPEN if its directory is missing too,
 * and the message names it; so does zova_standby_apply.
 *
 * zova_standby_receive makes one envelope durable and advances the received
 * position. Envelopes must arrive in order: a gap returns
 * ZOVA_REPLICATION_ENVELOPE_OUT_OF_ORDER, another history
 * ZOVA_REPLICATION_HISTORY_MISMATCH, invalid bytes
 * ZOVA_REPLICATION_ENVELOPE_CORRUPT. A repeat of a received envelope returns
 * ZOVA_OK and changes nothing. zova_standby_apply applies up to
 * max_envelopes received envelopes in order, each atomically (0: all), and
 * sets *out_applied (optional) to how many it applied. After any other
 * error from receive or apply, close the handle and open the standby again.
 *
 * zova_standby_positions sets the received and applied positions; either
 * output may be NULL, not both. history_id is 32 lowercase hexadecimal
 * characters, not NUL-terminated; k is the last envelope number, 0 at the
 * start of a history.
 *
 * zova_standby_open_prepared_records sets *out_count to how many prepared
 * transactions are open, neither committed nor aborted, in the history at
 * the applied position (at most 8): those that a promotion there leaves in
 * doubt.
 *
 * zova_standby_open_prepared_xids copies up to capacity of their ids into
 * out_xids (NULL when capacity is 0), ascending as bytes, and sets *out_count
 * to how many there are. Envelopes received but not applied do not count, and
 * zova_standby_promote applies them first. The list does not show that every
 * vote reached the standby: compare its received position with the prepares'
 * tokens before a promotion ("With replication" in docs/concurrency.md).
 *
 * A commit token names the cut of a source history that holds every commit
 * finished on the set before zova_database_commit_token, on any handle.
 * It is ZOVA_REPLICATION_TOKEN_LEN opaque, portable bytes: a token taken in
 * one process can be stored or sent to another process or machine and
 * waited on by any standby of the same history. Taking a token adds no
 * work to commits. A read-only handle may take one. Inside an open
 * transaction the call returns ZOVA_OBJECT_TRANSACTION_ACTIVE, and on a set
 * without replication ZOVA_MISUSE. On an invalidated history it returns
 * ZOVA_REPLICATION_HISTORY_INVALIDATED or
 * ZOVA_REPLICATION_HISTORY_DISCONTINUITY. The token also covers every
 * prepare and resolution of a prepared transaction that finished before the
 * call. ZOVA_BUSY is rare: another process stopped in the middle of a
 * commit. Ask again. k 0 means no replication envelope
 * is needed yet; right after an enable k is 1, since the enable's reopen
 * adopts the new history in main, the history's first commit.
 * zova_replication_token_position decodes a token into its
 * history and k, so a process without a standby handle can compare it with
 * the positions it reads; an unknown version or nonzero reserved bytes
 * return ZOVA_INVALID_ARGUMENT.
 *
 * zova_standby_wait waits until the standby's received
 * (ZOVA_STANDBY_RECEIVED) or applied (ZOVA_STANDBY_APPLIED) position reaches
 * the token, or timeout_ms passes (0 checks once; ZOVA_STANDBY_WAIT_FOREVER
 * waits without limit). It sets *out_reached (optional) to 1 or 0 and
 * returns ZOVA_OK either way. A token of another history returns
 * ZOVA_REPLICATION_HISTORY_MISMATCH. Any thread may wait while the handle's
 * caller receives and applies. A wait blocked when the handle is closed or
 * promoted returns ZOVA_MISUSE, and close and promote return after it has;
 * starting a wait on a closed handle is not allowed.
 *
 * zova_standby_promote turns the standby into an ordinary writable CWAL set
 * and sets *out_position (optional) to the last applied position of the
 * old history. The promoted set does not replicate: call
 * zova_database_enable_replication on it to mint a new history. The call
 * closes and frees the handle whatever its result; do not close it again.
 * ZOVA_BUSY while a reader has the standby open (nothing changes), and on
 * Windows while another program keeps one of its files open (go on as after
 * a crash);
 * ZOVA_DESTINATION_EXISTS if <path>-stores exists. After a crash or another
 * error, open the standby and promote again, with any handle; if open returns
 * ZOVA_REPLICATION_NEEDS_BOOTSTRAP, the set is already promoted. While a
 * promotion runs, zova_standby_open returns ZOVA_BUSY, and a read-only
 * zova_database_open returns ZOVA_BUSY or waits. After an interrupted one a
 * read-only open returns ZOVA_COMMIT_SET_NEEDS_REPAIR, whose message says how
 * to finish it.
 *
 * Ordinary handles open a standby's main path read-only. A read-write open
 * returns ZOVA_REPLICATION_STANDBY. Every error sets *out_error_message when
 * it is not NULL; free it with zova_message_free. Builds without CWAL return
 * ZOVA_UNSUPPORTED_ZOVA_VERSION, with two exceptions:
 * zova_database_replication_status returns ZOVA_OK with enabled 0, and
 * zova_replication_token_position, which needs no database, works.
 */
typedef enum zova_replication_policy {
    ZOVA_REPLICATION_POLICY_INVALIDATE = 1,
    ZOVA_REPLICATION_POLICY_RETAIN = 2,
    ZOVA_REPLICATION_POLICY_BACKPRESSURE = 3
} zova_replication_policy;

/* Sized by the caller ("Structs that can grow"). 0 selects the default in
 * every field: ZOVA_REPLICATION_POLICY_INVALIDATE, 50 ms, 1 GiB, 4 GiB. */
typedef struct zova_replication_options {
    uint32_t struct_size;
    uint32_t policy; /* a zova_replication_policy value */
    uint32_t min_cut_interval_ms;
    uint32_t reserved0;
    uint64_t copy_lag_limit_bytes;
    uint64_t retention_limit_bytes;
} zova_replication_options;

typedef struct zova_database_enable_replication_request {
    zova_database *db;
    const zova_replication_options *options; /* NULL: every default */
} zova_database_enable_replication_request;

#define ZOVA_REPLICATION_HISTORY_ID_LEN 32

typedef struct zova_replication_position {
    char history_id[ZOVA_REPLICATION_HISTORY_ID_LEN];
    uint64_t k;
} zova_replication_position;

typedef struct zova_database_set_replication_options_request {
    zova_database *db;
    const zova_replication_options *options; /* NULL: every default */
} zova_database_set_replication_options_request;

typedef enum zova_replication_invalidation_reason {
    ZOVA_REPLICATION_REASON_NONE = 0,
    ZOVA_REPLICATION_REASON_COPY_LAG = 1,
    ZOVA_REPLICATION_REASON_RETENTION = 2,
    ZOVA_REPLICATION_REASON_DISCONTINUITY = 3,
    ZOVA_REPLICATION_REASON_MANUAL = 4
} zova_replication_invalidation_reason;

/* Sized by the caller ("Structs that can grow"). */
typedef struct zova_replication_status {
    uint32_t struct_size;
    uint8_t enabled;
    uint8_t producer_running;
    uint8_t invalidated;
    uint8_t reserved0;
    uint32_t invalidation_reason;
    uint32_t reserved1;
    char history_id[ZOVA_REPLICATION_HISTORY_ID_LEN];
    uint64_t last_k;
    uint64_t copy_lag_bytes;
    uint64_t retained_bytes;
    uint64_t invalidation_last_valid_k;
    int64_t invalidation_time_ms;
    uint8_t history_adoption_pending;
    uint8_t has_main_history_id;
    uint8_t reserved2[2];
    uint32_t path_adoption_pending;
    char main_history_id[ZOVA_REPLICATION_HISTORY_ID_LEN];
    uint32_t open_prepared_records;
    uint32_t retired_prepared_sidecars;
} zova_replication_status;

typedef struct zova_database_replication_status_request {
    zova_database *db;
    zova_replication_status *out_status;
} zova_database_replication_status_request;

typedef struct zova_database_read_envelope_request {
    zova_database *db;
    char history_id[ZOVA_REPLICATION_HISTORY_ID_LEN];
    uint64_t k;
    zova_buffer *out_buffer;
} zova_database_read_envelope_request;

typedef struct zova_database_export_bootstrap_request {
    zova_database *db;
    const char *dest_dir;
    const char *standby_name; /* NULL: register no standby */
    zova_replication_position *out_position;
} zova_database_export_bootstrap_request;

typedef struct zova_database_acknowledge_standby_request {
    zova_database *db;
    const char *standby_name;
    zova_replication_position received;
    zova_replication_position applied;
} zova_database_acknowledge_standby_request;

typedef struct zova_producer_open_request {
    const char *path;
    uint32_t min_cut_interval_ms;
    zova_producer **out_producer;
    zova_message *out_error_message;
} zova_producer_open_request;

typedef struct zova_producer_run_request {
    zova_producer *producer;
    zova_message *out_error_message;
} zova_producer_run_request;

typedef struct zova_standby_create_request {
    const char *path;
    const char *bootstrap_dir;
    zova_message *out_error_message;
} zova_standby_create_request;

typedef struct zova_standby_open_request {
    const char *path;
    zova_standby **out_standby;
    zova_message *out_error_message;
} zova_standby_open_request;

typedef struct zova_standby_receive_request {
    zova_standby *standby;
    const uint8_t *data;
    size_t len;
    zova_message *out_error_message;
} zova_standby_receive_request;

typedef struct zova_standby_apply_request {
    zova_standby *standby;
    uint64_t max_envelopes;
    uint64_t *out_applied;
    zova_message *out_error_message;
} zova_standby_apply_request;

#define ZOVA_REPLICATION_TOKEN_LEN 64

typedef struct zova_replication_token {
    uint8_t bytes[ZOVA_REPLICATION_TOKEN_LEN];
} zova_replication_token;

/*
 * Prepared transactions (#410): a participant's side of a two-phase commit
 * run by an external coordinator, on a CWAL set. docs/concurrency.md,
 * "Prepared transactions", is the contract.
 *
 * zova_database_begin_preparable starts a transaction that declares the
 * members it reads and writes: member is ZOVA_PROGRESS_MEMBER_MAIN, or
 * ZOVA_PROGRESS_MEMBER_OBJECT_STORE, _VECTOR_STORE or _GRAPH_STORE with the
 * bound store's name (NULL: "default"). It needs at least one write; a
 * member written is read too. It waits up to the busy timeout for its
 * members and never ends in ZOVA_CONFLICT; a call that reaches a member
 * outside them fails. zova_database_commit and zova_database_rollback end
 * it as usual. zova_fresh_build_begin inside it returns
 * ZOVA_INVALID_ARGUMENT and leaves it open. ZOVA_MISUSE on a set without CWAL;
 * ZOVA_OBJECT_TRANSACTION_ACTIVE inside an open transaction;
 * ZOVA_READ_ONLY; ZOVA_REPLICATION_STANDBY on a standby.
 *
 * zova_database_prepare_transaction prepares it as xid, chosen by the
 * coordinator, unique and never all zero. The transaction ends whatever
 * the result, with one exception: ZOVA_OBJECT_TRANSACTION_ACTIVE means that
 * a query is open on this handle. Nothing was prepared and nothing changed:
 * the transaction is still open. Step the statement to its end, reset or
 * finalize it, or destroy the object reader, and prepare again, or roll
 * back. It does not matter what the query reads; a statement with RETURNING
 * rows that are not all read counts too, and so does the query that runs the
 * SQL function which makes this call. In a function that a write runs, the
 * call returns ZOVA_MISUSE and the transaction stays open as well.
 *
 * On ZOVA_OK its changes are durable but invisible, and every member it
 * declared, for reading or writing, is held until
 * zova_database_resolve_prepared commits or aborts it from any writer
 * handle, in any process, also after a crash.
 * Its notifications are discarded: a prepared transaction's commit
 * delivers no notifications. Its durable effects, change tracking
 * included, apply with its commit.
 *
 * With no open preparable transaction, it returns ZOVA_MISUSE, and any
 * other open transaction stays open: also one that SQL text began after SQL
 * text had ended the preparable one.
 *
 * Any other failed prepare was rolled back. ZOVA_INVALID_ARGUMENT, ZOVA_MISUSE,
 * ZOVA_READ_ONLY, ZOVA_BUSY, ZOVA_CONFLICT, ZOVA_PREPARED_ID_IN_USE and
 * ZOVA_REPLICATION_STANDBY mean nothing was prepared: vote no. ZOVA_BUSY
 * here is a prepare-time read-hold refusal (a member it read is write-held
 * by another prepared transaction) or no free hold slot: an immediate no
 * vote. Any other status may follow a prepare
 * that became durable: the transaction is in doubt. Ask
 * zova_database_prepared_outcome(xid), from a new handle if this one
 * reports ZOVA_COMMIT_SET_BROKEN, and resolve a prepared one as the
 * coordinator decides. Ending the local transaction never means that no
 * durable prepare exists. A status speaks only about the call that returned
 * it: repeating an uncertain prepare returns ZOVA_MISUSE, since no
 * transaction is open, although the first call may have prepared xid.
 *
 * While a prepared transaction holds a member, also one that it only read:
 * - A prepared-member write refusal returns ZOVA_BUSY immediately,
 *   regardless of the configured busy timeout.
 * - The transaction remains open and may continue operating on other
 *   members, subject to normal isolation checks.
 * - Retrying the refused write inside the same OCC transaction is not a
 *   valid retry strategy: it returns Busy while the hold exists and
 *   Conflict after resolution.
 * - To perform that write, the caller must restart the transaction after
 *   resolution.
 * - A prepare-time read-hold refusal is different: it rolls back the
 *   transaction and constitutes an immediate no vote.
 *
 * zova_database_resolve_prepared records decision (ZOVA_PREPARED_COMMIT or
 * ZOVA_PREPARED_ABORT) and releases the holds. *out_resolution (optional)
 * gets the outcome after the call and whether this call recorded it; one
 * with a refused struct_size leaves the transaction in doubt. A
 * retry returns the recorded outcome with recorded 0, also when the other
 * decision was recorded first, which changes nothing. An unknown xid
 * records nothing and returns outcome ZOVA_PREPARED_OUTCOME_UNKNOWN. Either
 * decision may return:
 * - ZOVA_PREPARED_MEMBER_CHANGED: see the status. The transaction stays
 *   prepared and held.
 * - ZOVA_COMMIT_SET_NEEDS_REPAIR: the prepare file of xid is damaged, or gone
 *   with no outcome recorded. The transaction stays prepared and held until
 *   the file is restored.
 * - ZOVA_BUSY: a prepare under xid is still running, or ended during the
 *   call, or another transaction held a member this call needs past the busy
 *   timeout. This call recorded nothing. Retry; it never proves an outcome.
 * - ZOVA_CANT_OPEN, ZOVA_SQLITE_ERROR, ZOVA_COMMIT_SET_BROKEN, or another
 *   status this comment does not name: the decision may already be recorded,
 *   since removing the prepare file comes after it and can fail too.
 *   ZOVA_CANT_OPEN is also what a prepare file that cannot be read now
 *   returns, and then nothing is recorded. Retry with the same decision, or
 *   ask zova_database_prepared_outcome, from a new handle if this one reports
 *   ZOVA_COMMIT_SET_BROKEN.
 *
 * Both calls report a replication token for what they did: prepare in
 * *out_token and *out_token_state (each may be NULL), resolve in the
 * resolution's token and token_state. The states:
 * - ZOVA_PREPARED_TOKEN_NOT_REPLICATED: the set has no source history. It
 *   never replicated, stopped, or was promoted and not enabled again. There
 *   is nothing to wait for.
 * - ZOVA_PREPARED_TOKEN_AVAILABLE: the token covers the operation. Wait for
 *   it with zova_standby_wait, or compare its position. It alone proves no
 *   standby receipt and no durability on the source: the envelope it names
 *   may not exist yet.
 * - ZOVA_PREPARED_TOKEN_UNAVAILABLE: the set replicates, but no token can be
 *   shown to cover the operation. This is not a failure or an abort, and it
 *   proves nothing about replication: the call's own result stands.
 *   zova_database_commit_token says why, or gives a token later.
 * Read the state only after ZOVA_OK; after any other status it means
 * nothing. After ZOVA_OK, any other value comes from a later version: the
 * call completed, so never read it as NOT_REPLICATED or as a failure. A
 * retried resolution returns a token that covers the recorded outcome, which
 * may be lower than the first call's, or in a newer history. Outcome UNKNOWN
 * leaves no operation to cover: the state is UNAVAILABLE, or NOT_REPLICATED
 * without a history.
 *
 * zova_database_prepared_outcome sets *out_outcome: UNKNOWN (never
 * prepared, a prepare that failed before it was durable, or forgotten),
 * PREPARED (in doubt), COMMITTED or ABORTED. A read-only handle may ask.
 * ZOVA_BUSY means that there is no answer yet: a prepare under this xid is
 * still running, or its process died before it finished and this handle
 * could not recover it. A writer handle recovers it, waiting up to its busy
 * timeout; a read-only handle never does. Ask again, from a writer handle.
 * This ZOVA_BUSY is neither vote, unlike one that
 * zova_database_prepare_transaction returns. *out_outcome holds an answer
 * only after ZOVA_OK; after any other status it means nothing.
 *
 * zova_database_forget_prepared deletes the recorded outcome of xid once
 * its coordinator needs it no more; *out_forgotten (optional) is 1 when
 * there was one. ZOVA_BUSY while xid is held: an unresolved prepared
 * transaction is never discarded. A forgotten xid reads UNKNOWN and must
 * still never be reused. On a set that replicates, neither call it nor let
 * the coordinator forget its decision before every standby that may be
 * promoted has received the resolution's token: one promoted without the
 * resolution still has xid prepared. Without a token, see "With replication"
 * in docs/concurrency.md.
 *
 * zova_database_prepared_list copies up to capacity outstanding prepared
 * transactions into out_transactions (NULL when capacity is 0) and sets
 * *out_count to how many there are. A recovering coordinator resolves each
 * by its own log; one it has no record of is presumed aborted. installed 0
 * marks one prepared on another installation of the set (a file-level
 * copy, a restore, or a move across file systems): read-write opens are
 * refused while it exists and only the original installation can resolve
 * it.
 *
 * Every call but prepared_outcome and prepared_list needs a writer handle.
 * Inside an open transaction begin_preparable, resolve_prepared,
 * prepared_outcome and forget_prepared return
 * ZOVA_OBJECT_TRANSACTION_ACTIVE; prepare_transaction returns it beside an
 * open query, and ZOVA_MISUSE without an open preparable transaction. The calls return ZOVA_INVALID_ARGUMENT
 * for a NULL or all-zero xid, ZOVA_MISUSE on a set without CWAL and
 * ZOVA_REPLICATION_STANDBY on a standby. Prepared transactions need a CWAL
 * set and are not available in the browser build. On a store view (zova_database_store_view),
 * zova_database_begin_preparable and zova_database_prepare_transaction act
 * on the view's database, as the other transaction calls do; the rest return
 * ZOVA_MISUSE.
 */
#define ZOVA_PREPARED_XID_LEN 16

typedef struct zova_prepared_xid {
    uint8_t bytes[ZOVA_PREPARED_XID_LEN];
} zova_prepared_xid;

#define ZOVA_PREPARED_OUTCOME_UNKNOWN 0u
#define ZOVA_PREPARED_OUTCOME_PREPARED 1u
#define ZOVA_PREPARED_OUTCOME_COMMITTED 2u
#define ZOVA_PREPARED_OUTCOME_ABORTED 3u

#define ZOVA_PREPARED_TOKEN_NOT_REPLICATED 0u
#define ZOVA_PREPARED_TOKEN_AVAILABLE 1u
#define ZOVA_PREPARED_TOKEN_UNAVAILABLE 2u

#define ZOVA_PREPARED_COMMIT 1u
#define ZOVA_PREPARED_ABORT 2u

typedef struct zova_prepared_member {
    uint32_t member;
    const char *name;
} zova_prepared_member;

typedef struct zova_database_begin_preparable_request {
    zova_database *db;
    const zova_prepared_member *reads;
    size_t read_count;
    const zova_prepared_member *writes;
    size_t write_count;
} zova_database_begin_preparable_request;

/* Sized by the caller ("Structs that can grow"). */
typedef struct zova_prepared_resolution {
    uint32_t struct_size;
    uint32_t outcome;
    uint8_t recorded;
    uint8_t reserved[3];
    uint32_t token_state; /* ZOVA_PREPARED_TOKEN_* */
    zova_replication_token token; /* all zero unless AVAILABLE */
} zova_prepared_resolution;

typedef struct zova_prepared_transaction {
    zova_prepared_xid xid;
    uint8_t installed;
} zova_prepared_transaction;

#define ZOVA_STANDBY_RECEIVED 0u
#define ZOVA_STANDBY_APPLIED 1u
#define ZOVA_STANDBY_WAIT_FOREVER UINT32_MAX

typedef struct zova_standby_wait_request {
    zova_standby *standby;
    const zova_replication_token *token;
    uint32_t which;
    uint32_t timeout_ms;
    uint8_t *out_reached;
    zova_message *out_error_message;
} zova_standby_wait_request;

typedef struct zova_standby_promote_request {
    zova_standby *standby;
    zova_replication_position *out_position;
    zova_message *out_error_message;
} zova_standby_promote_request;

/*
 * Change tracking (#413, docs/change-tracking.md): a net-change log of the
 * keys a table of main changed, by revision (one per committing
 * transaction), read by named consumers in pages and acknowledged by them.
 * Calls name a table by its current name in main. Every zova_database
 * handle except a replication standby tracks the writes it makes; a plain
 * SQLite connection cannot write a tracked table. The browser build does
 * not compile change tracking.
 *
 * On a replication standby every call returns ZOVA_REPLICATION_STANDBY: read
 * the history on the source. Every call but read_tracking_page and
 * tracking_consumer_expiry runs a transaction of its own; inside the
 * caller's it returns ZOVA_OBJECT_TRANSACTION_ACTIVE and changes nothing.
 *
 * Budgets bound the retained history: past one, the oldest revisions are
 * dropped and the consumers still needing them expire
 * (ZOVA_TRACKING_EXPIRY_KEY_BUDGET or _BYTE_BUDGET); past a hard limit,
 * writes to the table return ZOVA_TRACKING_BACKPRESSURE.
 */
typedef struct zova_tracking_budgets {
    uint64_t keys;                   /* retained log rows (changed keys), > 0 */
    uint64_t bytes;                  /* retained logical bytes, > 0 */
    uint32_t retained_multiplier;    /* hard limit on retained history, in budgets; 0: 2 */
    uint32_t reclaimable_multiplier; /* hard limit on reclaimable history, in budgets; 0: 1 */
} zova_tracking_budgets;

/* zova_database_track_table and zova_database_set_tracking_budgets. */
typedef struct zova_database_tracking_budgets_request {
    zova_database *db;
    const char *table;
    zova_tracking_budgets budgets;
} zova_database_tracking_budgets_request;

/* Consumer expiry. lag_limit: expire when the head is more than this many
 * revisions past the consumer's acknowledged revision. lease_ms: expire when
 * its last acknowledgement (or registration) is older, by the wall clock. 0:
 * no limit. Clock jumps move lease expiry only; budgets and hard limits do
 * not depend on it. */
typedef struct zova_tracking_consumer_options {
    int64_t lag_limit;
    int64_t lease_ms;
} zova_tracking_consumer_options;

/* Register (or register again) a consumer at the head: out_revision, when
 * not NULL, receives the revision after which it reads. Registering again
 * replaces the options, clears an expiry, moves the consumer to the head
 * and invalidates its earlier cursors. Consumer names are 1 to 255 bytes and
 * do not start with "_zova_" (reserved). */
typedef struct zova_database_register_tracking_consumer_request {
    zova_database *db;
    const char *table;
    const char *consumer;
    zova_tracking_consumer_options options;
    int64_t *out_revision;
} zova_database_register_tracking_consumer_request;

typedef struct zova_database_tracking_consumer_request {
    zova_database *db;
    const char *table;
    const char *consumer;
} zova_database_tracking_consumer_request;

typedef enum zova_tracking_expiry {
    ZOVA_TRACKING_EXPIRY_NONE = 0,
    ZOVA_TRACKING_EXPIRY_KEY_BUDGET = 1,
    ZOVA_TRACKING_EXPIRY_BYTE_BUDGET = 2,
    ZOVA_TRACKING_EXPIRY_LAG_LIMIT = 3,
    ZOVA_TRACKING_EXPIRY_LEASE = 4
} zova_tracking_expiry;

typedef struct zova_database_tracking_consumer_expiry_request {
    zova_database *db;
    const char *table;
    const char *consumer;
    uint32_t *out_expiry; /* a zova_tracking_expiry value */
} zova_database_tracking_consumer_expiry_request;

typedef enum zova_tracking_row_state {
    ZOVA_TRACKING_ROW_NOT_READ = 0, /* keys_only */
    ZOVA_TRACKING_ROW_PRESENT = 1,
    ZOVA_TRACKING_ROW_DELETED = 2
} zova_tracking_row_state;

/* One changed key at the revision of its latest change. The key is the
 * rowid (one integer) or the PRIMARY KEY columns in order; row holds
 * column_count values, in the page's column order, when row_state is
 * ZOVA_TRACKING_ROW_PRESENT. Text values are not NUL-terminated. */
typedef struct zova_tracking_entry {
    int64_t revision;
    const zova_sql_value *key;
    size_t key_len;
    uint32_t row_state;
    uint32_t reserved0;
    const zova_sql_value *row;
} zova_tracking_entry;

/*
 * Owned page, read in one snapshot: entries in (revision, key) order, with
 * the rows they name as of that snapshot. Every change through ack_revision
 * is in this page or an earlier one of the sequence: acknowledge it once
 * they are applied. reached_head is 1 when no entry follows in the snapshot.
 * cursor (opaque bytes, owned by the page) resumes after the page; it is
 * bound to the table's tracking, its history and the consumer's
 * registration. Free with zova_tracking_page_free.
 */
typedef struct zova_tracking_page {
    const zova_tracking_entry *entries;
    size_t len;
    const char *const *columns;
    size_t column_count;
    const uint8_t *cursor;
    size_t cursor_len;
    int64_t ack_revision;
    int64_t head;
    uint8_t reached_head;
    void *internal;
} zova_tracking_page;

/* Read the changes after cursor (NULL: after the consumer's acknowledged
 * revision). In an open transaction the page reads its snapshot; otherwise a
 * read transaction of its own. limit: entries, 0: 1000. keys_only: 1 reads
 * no rows. In an open transaction that changed tracked rows, a failure such
 * as a disk error can end that transaction: see ZOVA_CONFLICT. */
typedef struct zova_database_read_tracking_page_request {
    zova_database *db;
    const char *table;
    const char *consumer;
    const uint8_t *cursor;
    size_t cursor_len;
    uint32_t limit;
    uint8_t keys_only;
    zova_tracking_page *out_page;
} zova_database_read_tracking_page_request;

/* The consumer applied every change through revision, at most the head.
 * Also expires consumers past their lag limit or lease and reclaims history
 * no consumer needs, within bounds. */
typedef struct zova_database_acknowledge_tracking_request {
    zova_database *db;
    const char *table;
    const char *consumer;
    int64_t revision;
} zova_database_acknowledge_tracking_request;

/* One bounded maintenance transaction: lease and lag expiry, budget
 * enforcement and reclamation. out_more, when not NULL, is 1 while work
 * remains. */
typedef struct zova_database_maintain_tracking_request {
    zova_database *db;
    const char *table;
    uint8_t *out_more;
} zova_database_maintain_tracking_request;

/* One consumer in a zova_tracking_status. Zova allocates it and sets
 * struct_size ("Structs that can grow"). */
typedef struct zova_tracking_consumer_status {
    uint32_t struct_size;
    uint32_t expiry;  /* a zova_tracking_expiry value */
    const char *name;
    int64_t revision; /* acknowledged */
    int64_t lag;      /* head - revision */
    uint8_t stale;    /* registered before the last reset */
    uint8_t reserved0[7];
} zova_tracking_consumer_status;

/* Status of a tracked table, read in one transaction. The caller sizes the
 * struct ("Structs that can grow").
 *
 * The status owns everything it points to: table, the consumers array, each
 * element and its name. zova_tracking_status_free releases all of it at
 * once; never free a part, and use no pointer taken from the status after
 * it. Until then the pointers stay valid, whatever happens to the database
 * handle. consumers is NULL when consumer_count is 0.
 *
 * The free function resets the struct and keeps struct_size, so freeing
 * twice, or after a failed call, or a zeroed struct, does nothing. Free a
 * status before passing the struct to a call again: the call overwrites
 * what it holds without releasing it. */
typedef struct zova_tracking_status {
    uint32_t struct_size;
    uint8_t enforcement_behind;
    uint8_t oversized_revision;
    uint8_t reserved0[2];
    int64_t id;            /* diagnostics: a new id after untrack and track */
    const char *table;     /* NULL: orphaned (the table was dropped) */
    int64_t incarnation;   /* changes at each reset */
    int64_t head;
    int64_t floor;
    int64_t rows_retained;
    int64_t bytes_retained;
    int64_t rows_reclaimable;
    int64_t bytes_reclaimable;
    zova_tracking_budgets budgets;
    uint64_t refused;        /* writes refused by backpressure on this handle */
    int64_t physical_pages;  /* -1 unless requested */
    const zova_tracking_consumer_status *const *consumers; /* consumer_count pointers */
    size_t consumer_count;
    void *internal;
} zova_tracking_status;

typedef struct zova_database_tracking_status_request {
    zova_database *db;
    const char *table;
    uint8_t physical_pages; /* 1: count the history's pages (a page walk) */
    zova_tracking_status *out_status;
} zova_database_tracking_status_request;

/*
 * Online index builds (#419, docs/online-index.md): build an index on a
 * table of main while writers keep writing, one bounded batch per step,
 * resumable after a stop, a failure or a crash. Readers' queries use the
 * partial index only where its coverage implies their WHERE; the index is
 * complete, and UNIQUE, only when the build ends. Tables in another member
 * (a bound store, an attached or temp database) return
 * ZOVA_INVALID_ARGUMENT before anything is written. Inside an open
 * transaction start, resume, cancel_index_build and a step return
 * ZOVA_OBJECT_TRANSACTION_ACTIVE and write nothing. A read-only handle (a replication standby is one)
 * returns ZOVA_READ_ONLY before anything is written. The browser build
 * does not compile online index builds.
 *
 * A zova_index_build handle runs one execution. Steps run their own
 * transactions; between steps the database handle is free for other work.
 * A step holds the database handle's lock for its whole duration,
 * including the pause it owes writers first, so calls on the same handle
 * from other threads wait. zova_index_build_destroy releases the handle
 * only: it never cancels, and the durable build stays for
 * zova_database_resume_index_build or zova_database_cancel_index_build.
 * zova_database_close returns ZOVA_MISUSE while a build handle is live.
 * Destroying a handle while another thread uses it is undefined, as for
 * every handle.
 */

/* Steps' options, sized by the caller ("Structs that can grow"); 0 selects
 * the default in every field. budgets apply when the build starts the
 * table's tracking; all 0 selects the default budgets, and keys 0 with
 * another budget set returns ZOVA_INVALID_ARGUMENT. */
typedef struct zova_index_build_options {
    uint32_t struct_size;
    uint32_t batch_budget_us;  /* target writer exclusion per batch; 0: 40000 */
    uint32_t max_duty_percent; /* 1 to 100; 0: 50 */
    uint32_t max_snapshots;    /* per execution; 0: 8 */
    zova_tracking_budgets budgets;
} zova_index_build_options;

typedef enum zova_index_violation_at {
    ZOVA_INDEX_VIOLATION_NONE = 0,
    ZOVA_INDEX_VIOLATION_EARLY = 1, /* the start's first snapshot */
    ZOVA_INDEX_VIOLATION_SCAN = 2,  /* the scan of the complete index */
    ZOVA_INDEX_VIOLATION_LATE = 3   /* a row changed after the scan */
} zova_index_violation_at;

/* The duplicate key that refused a unique build (ZOVA_CONSTRAINT): key_len
 * SQL literals, one per key column. Owned by the caller; free with
 * zova_index_build_violation_free. at is ZOVA_INDEX_VIOLATION_NONE when
 * there is none. */
typedef struct zova_index_build_violation {
    uint32_t at; /* a zova_index_violation_at value */
    uint32_t reserved0;
    const char *const *key;
    size_t key_len;
    void *internal;
} zova_index_build_violation;

/* Start building the index of sql, one CREATE [UNIQUE] INDEX statement on
 * a table of main. *out_build receives the handle, or NULL for IF NOT
 * EXISTS when the index exists (ZOVA_OK). A name in use returns
 * ZOVA_INDEX_EXISTS. A unique build that finds duplicate keys at its start
 * returns ZOVA_CONSTRAINT and leaves nothing; out_violation, when not
 * NULL, receives the key. options NULL: defaults. */
typedef struct zova_database_start_index_build_request {
    zova_database *db;
    const char *sql;
    const zova_index_build_options *options;
    zova_index_build **out_build;
    zova_index_build_violation *out_violation;
} zova_database_start_index_build_request;

/* zova_database_resume_index_build continues the build of index name that
 * an earlier execution left; zova_database_cancel_index_build cancels it,
 * or continues its interrupted cancellation (the handle's steps remove the
 * index a batch at a time). No build of that name: ZOVA_INVALID_ARGUMENT. */
typedef struct zova_database_index_build_request {
    zova_database *db;
    const char *name;
    const zova_index_build_options *options;
    zova_index_build **out_build;
} zova_database_index_build_request;

typedef enum zova_index_build_phase {
    ZOVA_INDEX_BUILD_BUILDING = 0,   /* batches from the snapshot run and writers' backlog */
    ZOVA_INDEX_BUILD_VALIDATING = 1, /* a unique build validates the complete index */
    ZOVA_INDEX_BUILD_FINISHING = 2,  /* declared; the build's state goes */
    ZOVA_INDEX_BUILD_CANCELLING = 3, /* entries, then the index and the state go */
    ZOVA_INDEX_BUILD_DONE = 4        /* built, or cancelled */
} zova_index_build_phase;

/* In-process progress of a handle; nothing here is stored. run_done of
 * run_total entries of the current snapshot run are appended. Sized by the
 * caller ("Structs that can grow"). */
typedef struct zova_index_build_progress {
    uint32_t struct_size;
    uint32_t phase; /* a zova_index_build_phase value */
    uint8_t unique;
    uint8_t reserved0[7];
    uint64_t run_done;
    uint64_t run_total;
    uint64_t batches;
    uint64_t snapshots;
    uint64_t backlog_entries;
    uint64_t cancel_entries;
} zova_index_build_progress;

typedef enum zova_index_build_state {
    ZOVA_INDEX_BUILD_INCOMPLETE = 0,          /* partial coverage; resume continues */
    ZOVA_INDEX_BUILD_AWAITING_VALIDATION = 1, /* complete coverage, uniqueness to validate */
    ZOVA_INDEX_BUILD_DECLARED = 2,            /* declared complete; resume removes the state */
    ZOVA_INDEX_BUILD_CANCEL_INTERRUPTED = 3,  /* a cancellation stopped; cancel continues */
    ZOVA_INDEX_BUILD_INDEX_MISSING = 4,       /* no index of the name; cancel removes the rest */
    ZOVA_INDEX_BUILD_INDEX_CHANGED = 5        /* not the build's index; resume and cancel refuse */
} zova_index_build_state;

/* A build's durable status, from its state row and the index's stored
 * statement: what any handle or process sees. index_sql is the stored
 * statement (its coverage while incomplete), NULL with no index. There is
 * no fraction: the run's length is not stored. Zova allocates it and sets
 * struct_size ("Structs that can grow"). */
typedef struct zova_index_build_status {
    uint32_t struct_size;
    uint32_t state; /* a zova_index_build_state value */
    const char *name;
    const char *table;
    const char *target_sql;
    const char *index_sql;
    int64_t batches; /* committed, over every execution */
    uint8_t unique;
    uint8_t reserved0[7];
} zova_index_build_status;

/* Builds, by name. The list owns everything it points to: the builds array,
 * each element and its strings. zova_index_build_list_free releases all of
 * it at once; never free a part, and use no pointer taken from the list
 * after it. Until then the pointers stay valid, whatever happens to the
 * database handle. builds is NULL when len is 0.
 *
 * The free function zeroes the list, so freeing twice, or after a failed
 * call, or a zeroed list, does nothing. Free a list before passing it to a
 * call again: the call overwrites what it holds without releasing it. */
typedef struct zova_index_build_list {
    const zova_index_build_status *const *builds; /* len pointers */
    size_t len;
    void *internal;
} zova_index_build_list;

/* Every build's status, or only name's (an empty list when there is no
 * such build), read in one transaction. */
typedef struct zova_database_list_index_builds_request {
    zova_database *db;
    const char *name; /* NULL: every build */
    zova_index_build_list *out_list;
} zova_database_list_index_builds_request;

/*
 * Bound stores: a main database can keep its objects, its vectors and its
 * graphs in separate store files, several of each kind. member names the kind
 * with a zova_progress_member value: ZOVA_PROGRESS_MEMBER_OBJECT_STORE,
 * ZOVA_PROGRESS_MEMBER_VECTOR_STORE or ZOVA_PROGRESS_MEMBER_GRAPH_STORE; any
 * other value is ZOVA_INVALID_ARGUMENT. Each store has a name, unique within
 * its kind, that matches [a-z][a-z0-9_]{0,31} (else ZOVA_INVALID_ARGUMENT); a
 * NULL name field names the store "default". A set holds at most 30 bound
 * stores (ZOVA_BOUND_STORE_LIMIT for one more), each with a slot from 1 to
 * 30. Store paths must end in .zova (ZOVA_NOT_ZOVA_PATH). A bound path is recorded as given
 * and opened as given by every later open of the main database, so a
 * relative path resolves against the opening process's current directory.
 *
 * Routing: while no store of a kind is bound, that kind's data lives in the
 * main database. Once a kind has a bound store, calls of that kind on the
 * main handle go to its "default" store, and fail with
 * ZOVA_BOUND_STORE_NOT_FOUND when it has none. Calls reach any other store
 * through a store view (zova_database_store_view).
 *
 * zova_database_create_store creates an empty store file of member's kind at
 * a path that must not exist (ZOVA_DESTINATION_EXISTS), nor may a non-empty
 * "-wal" or "-journal" file of a deleted database be beside it; the message
 * names that file then. It takes no handle and reports failures in
 * out_error_message, which is optional.
 *
 * zova_database_bind_store binds the store file at path as the store name of
 * member's kind. It fails with ZOVA_BOUND_STORE_EXISTS when a store of that
 * kind and name is already bound, when the file is already bound, and, for
 * the first store of a kind, while the main database still holds data of
 * that kind; zova_database_split_store moves it instead. A path without a
 * file, or with one that is no store of member's kind, returns
 * ZOVA_NOT_ZOVA_DATABASE and is left as it was.
 *
 * zova_database_split_store creates a store file at path, moves the main
 * database's data of member's kind into it in one transaction, binds it as
 * the store name and verifies the set. It fails with ZOVA_BOUND_STORE_EXISTS
 * when member's kind already has a bound store. out_result is optional and
 * receives the moved row counts; only the counts of member's kind are set.
 *
 * zova_database_unbind_store removes the binding of the store name of
 * member's kind (ZOVA_BOUND_STORE_NOT_FOUND when there is none). The store
 * file is neither deleted nor changed.
 *
 * Bind, split and unbind need a read-write main database handle
 * (ZOVA_READ_ONLY) outside an explicit transaction
 * (ZOVA_OBJECT_TRANSACTION_ACTIVE), under either commit protocol, with or
 * without replication. Changing an object store also needs no live object
 * writers or readers on the handle (ZOVA_MISUSE). In CWAL mode a
 * bound store that was not writable when the handle opened the set can fail a
 * bind and a split with ZOVA_READ_ONLY; the message names it and nothing is
 * changed.
 *
 * zova_database_bound_store_info reports the binding of the store name of
 * member's kind, or returns ZOVA_BOUND_STORE_NOT_FOUND when there is none.
 * out_info is required and is reset before any work; free it with
 * zova_bound_store_info_free.
 *
 * zova_database_list_stores lists every bound store (member, slot, name and
 * path), ordered by slot, from one read snapshot. out_list is required and is
 * reset before any work; free it with zova_store_list_free.
 *
 * zova_database_store_view sets *out_view to a zova_database that routes the
 * calls of member's kind to the bound store name (NULL for "default"). The
 * view shares db's connection, lock and last error message. Object, vector
 * or graph calls of member's kind work through it; calls of another kind and
 * other database calls fail with ZOVA_MISUSE, except
 * zova_database_last_error_message and the transaction calls
 * (zova_database_begin, zova_database_begin_immediate, zova_database_commit,
 * zova_database_rollback and the savepoint calls), which act on db. A call
 * through a view fails with ZOVA_BOUND_STORE_NOT_FOUND once its store is
 * unbound or db is closed; closing db does not free its views. Free a view
 * with zova_database_store_view_free, never with zova_database_close; the
 * caller must not free a view while another thread calls through it or
 * closes db.
 */
typedef struct zova_database_create_store_request {
    const char *path;
    uint32_t member;
    zova_message *out_error_message;
} zova_database_create_store_request;

typedef struct zova_database_bind_store_request {
    zova_database *db;
    uint32_t member;
    const char *path;
    const char *name;
} zova_database_bind_store_request;

typedef struct zova_split_store_result {
    uint64_t objects;
    uint64_t chunks;
    uint64_t manifest_rows;
    uint64_t vector_collections;
    uint64_t vectors;
    uint64_t graphs;
    uint64_t nodes;
    uint64_t edges;
} zova_split_store_result;

typedef struct zova_database_split_store_request {
    zova_database *db;
    uint32_t member;
    const char *path;
    zova_split_store_result *out_result;
    const char *name;
} zova_database_split_store_request;

typedef struct zova_database_unbind_store_request {
    zova_database *db;
    uint32_t member;
    const char *name;
} zova_database_unbind_store_request;

/* The new file of a bound store. member is ZOVA_PROGRESS_MEMBER_OBJECT_STORE,
 * _VECTOR_STORE or _GRAPH_STORE; a NULL name is "default". */
typedef struct zova_store_move {
    uint32_t member;
    const char *name;
    const char *path;
} zova_store_move;

/*
 * Save the new paths of bound stores whose files were moved or renamed, so
 * that the CWAL set whose main file is path opens again. Every store that is
 * missing must be in moves, and no other handle may have the set open
 * (ZOVA_BUSY). The call does not move, copy or delete a file; a store's
 * "-wal" and "-zwal" files, those of the two that it has, must be beside its
 * new file. Calling it again with the same moves changes nothing. A new path
 * can be the recorded path of another store in moves.
 *
 * The present path of a store may be given too: that accepts a file which
 * was changed or replaced outside Zova, for which an open fails with
 * ZOVA_COMMIT_SET_NEEDS_REPAIR. Every such store must be in moves; one that
 * is not makes the call fail with that error too.
 *
 * ZOVA_BOUND_STORE_INVALID: a file is not the store this set has bound.
 * ZOVA_BOUND_STORE_EXISTS: another copy of the store is at its recorded
 * path, and no other database uses that file. ZOVA_MEMBER_OWNED: the store
 * would still be shared with the database that this one is a file copy of.
 * ZOVA_COMMIT_SET_NEEDS_REPAIR: commits were left behind at the recorded
 * path, a crash interrupted a commit, a file is an older copy, a file that
 * was changed has a WAL with commits beside it, a WAL with commits is known
 * to be another store's, or a store has the recorded path of another one and
 * the WAL with commits there is not known to be its own.
 * ZOVA_BUSY also while a prepared transaction holds main.
 * ZOVA_REPLICATION_STANDBY for a standby; ZOVA_MIGRATION_REQUIRED for a
 * database without CWAL, which must be migrated first. The message says what to do. A
 * refused call changes no path.
 *
 * out_unproven (may be NULL): bit i is set when nothing shows that the file
 * of moves[i] is the newest copy of its store. An older copy that only
 * commits of that store alone followed is not refused, and those commits are
 * then missing. Nor is a WAL of another store at a path that no store had, if
 * nothing is known about it; its commits are then in the wrong store.
 */
typedef struct zova_database_relocate_stores_request {
    const char *path;
    const zova_store_move *moves;
    size_t moves_len;
    uint32_t busy_timeout_ms;
    uint32_t *out_unproven;
    zova_message *out_error_message;
} zova_database_relocate_stores_request;

/* Owned bound-store info. Free with zova_bound_store_info_free. */
typedef struct zova_bound_store_info {
    char *path;
    size_t path_len;
    char *store_id;
    size_t store_id_len;
    char *bound_set_id;
    size_t bound_set_id_len;
    uint64_t epoch;
} zova_bound_store_info;

typedef struct zova_database_bound_store_info_request {
    zova_database *db;
    uint32_t member;
    zova_bound_store_info *out_info;
    const char *name;
} zova_database_bound_store_info_request;

/* One bound store. Owned by a zova_store_list. */
typedef struct zova_store_info {
    uint32_t member;
    uint32_t slot;
    char *name;
    size_t name_len;
    char *path;
    size_t path_len;
} zova_store_info;

/* Owned bound-store list. Free with zova_store_list_free. */
typedef struct zova_store_list {
    zova_store_info *items;
    size_t len;
} zova_store_list;

/* A bound store by its kind and name, as in zova_store_move. */
typedef struct zova_lost_store {
    uint32_t member;
    const char *name;
} zova_lost_store;

/* The coordinator's decision for one prepared transaction:
 * ZOVA_PREPARED_COMMIT or ZOVA_PREPARED_ABORT. */
typedef struct zova_prepared_choice {
    zova_prepared_xid xid;
    uint32_t decision;
} zova_prepared_choice;

/*
 * Remove bound stores whose files are lost from the CWAL set whose main file
 * is path, so that the set opens again without them. ALL DATA OF THE STORES
 * IS GIVEN UP FOR GOOD: the call fails with ZOVA_INVALID_ARGUMENT unless
 * confirm_data_loss is 1. A backup made before the loss is better; a file
 * that was only moved needs zova_database_relocate_stores instead.
 *
 * Every store that has no file must be in stores, and no other handle may
 * have the set open (ZOVA_BUSY). A store that is not lost but was moved,
 * renamed or changed outside Zova goes into moves (NULL with moves_len 0 for
 * none), under the rules of zova_database_relocate_stores; its path is saved
 * in the same commit, and out_unproven (may be NULL) is as in that call. No
 * lost store's path is read, changed or deleted. The stores go in one commit:
 * a call that ended before it can be made again, and after it fails with
 * ZOVA_BOUND_STORE_NOT_FOUND. References to the stores elsewhere in the set
 * stay, and past commits that also wrote them are no longer whole.
 *
 * ZOVA_BOUND_STORE_EXISTS: a file is at a store's recorded path, so it is not
 * lost. ZOVA_NOT_ZOVA_DATABASE or ZOVA_CANTOPEN: another store has no file
 * either. ZOVA_COMMIT_SET_NEEDS_REPAIR: a crash interrupted a commit that a
 * store in moves lacks, and its file could be an older copy.
 * ZOVA_REPLICATION_STANDBY for a standby, which must be bootstrapped again;
 * ZOVA_MIGRATION_REQUIRED for a database without CWAL. The history of a
 * replication source is interrupted and must be minted again, also when the
 * call fails while it removes the stores, but not when it is refused. The
 * message says what to do. A refused call removes no store.
 *
 * prepared (NULL with prepared_len 0 for none) must have the coordinator's
 * decision (ZOVA_PREPARED_COMMIT or ZOVA_PREPARED_ABORT) for each prepared
 * transaction that wrote a lost store, holds main, or holds a store whose
 * newest commit over several files wrote a lost store; otherwise ZOVA_BUSY,
 * with a message that names them. The commit that removes the stores carries
 * the decisions out and records the outcomes in main. A commit keeps only
 * what the transaction wrote outside the lost stores.
 * ZOVA_INVALID_ARGUMENT: a decision against the recorded outcome, or a
 * transaction that the set does not have.
 *
 * out_list (may be NULL) receives the removed stores with their recorded
 * paths; free it with zova_store_list_free.
 */
typedef struct zova_database_drop_lost_stores_request {
    const char *path;
    const zova_lost_store *stores;
    size_t stores_len;
    uint32_t busy_timeout_ms;
    uint8_t confirm_data_loss;
    const zova_prepared_choice *prepared;
    size_t prepared_len;
    const zova_store_move *moves;
    size_t moves_len;
    zova_store_list *out_list;
    uint32_t *out_unproven;
    zova_message *out_error_message;
} zova_database_drop_lost_stores_request;

typedef struct zova_database_list_stores_request {
    zova_database *db;
    zova_store_list *out_list;
} zova_database_list_stores_request;

typedef struct zova_database_restore_request {
    const char *source_path;
    const char *destination_path;
    uint32_t flags;
    zova_message *out_error_message;
} zova_database_restore_request;

/* SQL is passed through to SQLite unchanged. */
typedef struct zova_database_exec_request {
    zova_database *db;
    const char *sql;
} zova_database_exec_request;

/*
 * Register an app-defined scalar SQL function on this Zova-owned connection.
 * Function names are ASCII identifiers, 1-64 bytes, and may not use a zova_
 * or _zova_ prefix. Arity is -1 for varargs or 0..127 for fixed arity.
 *
 * Callbacks run inside the database handle serialization boundary. They must
 * not re-enter the same zova_database handle. Argument pointers are borrowed
 * for the callback only. Text/blob/error result pointers are copied by Zova
 * before SQLite observes the result.
 */
typedef struct zova_sql_function_register_request {
    zova_database *db;
    const char *name;
    int arity;
    uint32_t flags;
    void *user_data;
    zova_sql_scalar_callback callback;
    zova_sql_destroy_callback destroy;
} zova_sql_function_register_request;

typedef struct zova_database_simple_request {
    zova_database *db;
} zova_database_simple_request;

/*
 * Savepoint names are strict ASCII identifiers: 1-64 bytes, first byte
 * [A-Za-z_], remaining bytes [A-Za-z0-9_], and no case-insensitive _zova_
 * prefix. ROLLBACK TO keeps the savepoint active; RELEASE removes it.
 * Savepoint calls are serialized with the database handle, but they are not
 * callback-reentrant and do not change child statement/writer lifetime rules.
 */
typedef struct zova_database_savepoint_request {
    zova_database *db;
    const char *name;
} zova_database_savepoint_request;

typedef struct zova_database_busy_timeout_request {
    zova_database *db;
    uint32_t milliseconds;
} zova_database_busy_timeout_request;

typedef struct zova_database_last_insert_rowid_request {
    zova_database *db;
    int64_t *out_rowid;
} zova_database_last_insert_rowid_request;

typedef struct zova_database_changes_request {
    zova_database *db;
    int64_t *out_changes;
} zova_database_changes_request;

typedef struct zova_database_total_changes_request {
    zova_database *db;
    int64_t *out_total_changes;
} zova_database_total_changes_request;

/*
 * zova_database_has_changed sets *out_changed to 1 when any member of the set
 * (main and bound stores) changed since the previous call on this handle, and
 * to 0 otherwise. Commits by this handle, by other handles, and by other
 * processes all count. The first call on a handle reports 1. Inside a
 * transaction, commits by others show up after it ends. The call reads SQLite's
 * data version of each member and touches no table.
 */
typedef struct zova_database_has_changed_request {
    zova_database *db;
    uint8_t *out_changed;
} zova_database_has_changed_request;

/*
 * zova_database_in_transaction sets *out_open to 1 while a transaction that
 * the caller started is open on this handle, and to 0 otherwise. It is open
 * from a begin, or a savepoint outside a transaction, through a call or SQL
 * text, until its commit, release or rollback. After ZOVA_CONFLICT ended it on
 * a CWAL set, it counts as open until the rollback that the handle waits for.
 * A running query alone is not a transaction. The call only reads the
 * handle's state: it runs no SQL and reads no file.
 */
typedef struct zova_database_in_transaction_request {
    zova_database *db;
    uint8_t *out_open;
} zova_database_in_transaction_request;

/*
 * Publish a notification. After ZOVA_CONFLICT ended the transaction, it fails
 * with ZOVA_CONFLICT until zova_database_rollback and delivers nothing. So does
 * the next step of an open statement that calls zova_notify(). In a transaction
 * that SQL text began, it fails with ZOVA_INVALID_ARGUMENT, except inside a
 * savepoint from zova_database_savepoint.
 */
typedef struct zova_database_notify_request {
    zova_database *db;
    const char *channel;
    const uint8_t *payload;
    size_t payload_len;
} zova_database_notify_request;

typedef struct zova_database_listen_request {
    zova_database *db;
    const char *channel;
    zova_subscription **out_subscription;
} zova_database_listen_request;

typedef struct zova_subscription_try_receive_request {
    zova_subscription *subscription;
    zova_notification *out_notification;
    uint8_t *out_has_notification;
} zova_subscription_try_receive_request;

/*
 * Pool: up to 64 writer handles and N read-only reader handles on one
 * database file, opened from one set of options. Callers check handles out
 * from their own threads and hand them back; the pool starts no threads.
 *
 * zova_pool_open opens an existing file. reader_count = 0 selects 4 readers,
 * and at most 64 are allowed; the count is fixed. writer_count = 0 selects
 * one writer, and at most 64 are allowed (each takes one of the set's writer
 * slots).
 * zova_pool_writer_count reports the count. busy_timeout_ms = 0 selects
 * 5000 ms for every handle. flags accepts ZOVA_OPEN_READ_ONLY, which opens
 * the writers read-only too. Extension bundles and plugins load once and serve
 * every handle; plugin code may then run on several threads at once. An
 * in-memory database (":memory:") is INVALID_ARGUMENT: it belongs to one
 * connection. Readers run in parallel with the writers.
 *
 * acquire_reader and acquire_writer return a zova_database that belongs to the
 * caller until zova_pool_release. Use it with every zova_database_* call
 * except zova_database_close. A checkout waits up to timeout_ms for a free
 * handle and then returns BUSY; timeout_ms = 0 does not wait and
 * ZOVA_POOL_WAIT_FOREVER waits until one is free.
 * zova_database_begin on a writer is an ordinary optimistic begin, as on any
 * handle: writers on disjoint members commit at once. A transaction fails with
 * ZOVA_CONFLICT if another writer has committed to a member that it used, or
 * changed a table in any member, since the begin; roll it back and run it again.
 * zova_database_begin_immediate reserves every member, never returns
 * ZOVA_CONFLICT, and makes other writers wait (BUSY at their timeout).
 *
 * zova_pool_release hands a handle back. A transaction still open on it is
 * rolled back. Statements, object readers and writers, subscriptions, index
 * builds and fresh builds created from the handle must be finished first, or
 * release is MISUSE and the handle stays checked out. After release the
 * zova_database pointer must not be used; calls on it return INVALID_ARGUMENT
 * until it is checked out again.
 *
 * zova_pool_register_function and zova_pool_set_object_compression apply to
 * every handle and need every handle back (MISUSE otherwise). The SQL
 * function's destroy callback runs once, after the last handle closes.
 * zova_pool_close is MISUSE while any handle is checked out or any
 * zova_pool_listen subscription is open.
 *
 * The handles of a pool share one set of notification subscriptions: a
 * notification committed on any handle reaches subscriptions made with
 * zova_database_listen on any handle and with zova_pool_listen. A
 * zova_pool_listen subscription keeps no handle checked out, may be used from
 * any thread, and is received from and closed with zova_subscription_try_receive
 * and zova_subscription_close; those calls report errors by status only.
 */
#define ZOVA_POOL_WAIT_FOREVER UINT32_MAX

typedef struct zova_pool_open_request {
    const char *path;
    uint32_t flags;
    uint32_t reader_count;
    uint32_t busy_timeout_ms;
    const char *const *extension_bundle_paths;
    size_t extension_bundle_count;
    const char *trust_store_path;
    const struct zova_plugin_descriptor_v1 *const *plugins;
    size_t plugin_count;
    zova_pool **out_pool;
    zova_message *out_error_message;
    uint32_t writer_count;
} zova_pool_open_request;

typedef struct zova_pool_acquire_request {
    zova_pool *pool;
    uint32_t timeout_ms;
    zova_database **out_db;
} zova_pool_acquire_request;

typedef struct zova_pool_release_request {
    zova_pool *pool;
    zova_database *db;
} zova_pool_release_request;

typedef struct zova_pool_register_function_request {
    zova_pool *pool;
    const char *name;
    int arity;
    uint32_t flags;
    void *user_data;
    zova_sql_scalar_callback callback;
    zova_sql_destroy_callback destroy;
} zova_pool_register_function_request;

typedef struct zova_pool_set_object_compression_request {
    zova_pool *pool;
    int compression;
} zova_pool_set_object_compression_request;

typedef struct zova_pool_listen_request {
    zova_pool *pool;
    const char *channel;
    zova_subscription **out_subscription;
} zova_pool_listen_request;

typedef struct zova_database_prepare_request {
    zova_database *db;
    const char *sql;
    zova_statement **out_statement;
} zova_database_prepare_request;

typedef struct zova_statement_step_request {
    zova_statement *statement;
    zova_step_result *out_result;
} zova_statement_step_request;

typedef struct zova_statement_bind_null_request {
    zova_statement *statement;
    int index;
} zova_statement_bind_null_request;

typedef struct zova_statement_bind_int64_request {
    zova_statement *statement;
    int index;
    int64_t value;
} zova_statement_bind_int64_request;

typedef struct zova_statement_bind_double_request {
    zova_statement *statement;
    int index;
    double value;
} zova_statement_bind_double_request;

typedef struct zova_statement_bind_text_request {
    zova_statement *statement;
    int index;
    const uint8_t *data;
    size_t len;
} zova_statement_bind_text_request;

typedef struct zova_statement_bind_blob_request {
    zova_statement *statement;
    int index;
    const uint8_t *data;
    size_t len;
} zova_statement_bind_blob_request;

typedef struct zova_statement_parameter_count_request {
    zova_statement *statement;
    int *out_count;
} zova_statement_parameter_count_request;

typedef struct zova_statement_parameter_index_request {
    zova_statement *statement;
    const char *name;
    int *out_index;
} zova_statement_parameter_index_request;

typedef struct zova_statement_column_count_request {
    zova_statement *statement;
    int *out_count;
} zova_statement_column_count_request;

typedef struct zova_statement_column_name_request {
    zova_statement *statement;
    int index;
    zova_text *out_name;
} zova_statement_column_name_request;

typedef struct zova_statement_column_type_request {
    zova_statement *statement;
    int index;
    zova_column_type *out_type;
} zova_statement_column_type_request;

typedef struct zova_statement_column_int64_request {
    zova_statement *statement;
    int index;
    int64_t *out_value;
} zova_statement_column_int64_request;

typedef struct zova_statement_column_double_request {
    zova_statement *statement;
    int index;
    double *out_value;
} zova_statement_column_double_request;

typedef struct zova_statement_column_text_request {
    zova_statement *statement;
    int index;
    zova_text *out_text;
} zova_statement_column_text_request;

typedef struct zova_statement_column_blob_request {
    zova_statement *statement;
    int index;
    zova_buffer *out_buffer;
} zova_statement_column_blob_request;

/* Stores caller bytes as a complete content-addressed object. */
typedef struct zova_object_put_request {
    zova_database *db;
    const uint8_t *data;
    size_t len;
    zova_object_id *out_id;
} zova_object_put_request;

/* Stores bytes using an explicitly selected object storage profile. */
typedef struct zova_object_put_with_options_request {
    zova_database *db;
    const uint8_t *data;
    size_t len;
    zova_object_put_options options;
    zova_object_id *out_id;
} zova_object_put_with_options_request;

/* Returns full object bytes in an owned zova_buffer. */
typedef struct zova_object_get_request {
    zova_database *db;
    zova_object_id id;
    zova_buffer *out_buffer;
} zova_object_get_request;

/* Copies a byte range into caller-provided memory. */
typedef struct zova_object_read_range_request {
    zova_database *db;
    zova_object_id id;
    uint64_t offset;
    uint8_t *buffer;
    size_t buffer_len;
    size_t *out_copied;
} zova_object_read_range_request;

typedef struct zova_object_exists_request {
    zova_database *db;
    zova_object_id id;
    uint8_t *out_exists;
} zova_object_exists_request;

typedef struct zova_object_size_request {
    zova_database *db;
    zova_object_id id;
    uint64_t *out_size;
} zova_object_size_request;

typedef struct zova_object_chunk_count_request {
    zova_database *db;
    zova_object_id id;
    uint64_t *out_count;
} zova_object_chunk_count_request;

typedef struct zova_object_delete_request {
    zova_database *db;
    zova_object_id id;
} zova_object_delete_request;

typedef struct zova_object_manifest_get_request {
    zova_database *db;
    zova_object_id id;
    zova_object_manifest *out_manifest;
} zova_object_manifest_get_request;

typedef struct zova_object_chunk_get_request {
    zova_database *db;
    zova_object_chunk_id hash;
    zova_buffer *out_buffer;
} zova_object_chunk_get_request;

typedef struct zova_object_chunk_put_request {
    zova_database *db;
    zova_object_chunk_id expected_hash;
    const uint8_t *data;
    size_t len;
} zova_object_chunk_put_request;

typedef struct zova_object_chunk_put_with_options_request {
    zova_database *db;
    zova_object_chunk_id expected_hash;
    const uint8_t *data;
    size_t len;
    zova_object_put_options options;
} zova_object_chunk_put_with_options_request;

typedef struct zova_object_chunk_delete_request {
    zova_database *db;
    zova_object_chunk_id hash;
    uint8_t *out_deleted;
} zova_object_chunk_delete_request;

typedef struct zova_object_assemble_from_chunks_request {
    zova_database *db;
    zova_object_id id;
    uint64_t size_bytes;
    const zova_object_manifest_chunk *chunks;
    size_t chunk_count;
} zova_object_assemble_from_chunks_request;

typedef struct zova_object_assemble_from_chunks_with_options_request {
    zova_database *db;
    zova_object_id id;
    uint64_t size_bytes;
    const zova_object_manifest_chunk *chunks;
    size_t chunk_count;
    zova_object_put_options options;
} zova_object_assemble_from_chunks_with_options_request;

/* Streaming writers are explicit resources; destroy them when finished. */
typedef struct zova_object_writer_create_request {
    zova_database *db;
    zova_object_writer **out_writer;
} zova_object_writer_create_request;

typedef struct zova_object_writer_create_with_options_request {
    zova_database *db;
    zova_object_put_options options;
    zova_object_writer **out_writer;
} zova_object_writer_create_with_options_request;

typedef struct zova_object_writer_write_request {
    zova_object_writer *writer;
    const uint8_t *data;
    size_t len;
} zova_object_writer_write_request;

typedef struct zova_object_writer_finish_request {
    zova_object_writer *writer;
    zova_object_id *out_id;
} zova_object_writer_finish_request;

typedef struct zova_object_writer_cancel_request {
    zova_object_writer *writer;
} zova_object_writer_cancel_request;

typedef struct zova_object_reader_create_request {
    zova_database *db;
    zova_object_id id;
    zova_object_reader **out_reader;
} zova_object_reader_create_request;

typedef struct zova_object_reader_read_request {
    zova_object_reader *reader;
    uint8_t *buffer;
    size_t buffer_len;
    size_t *out_read;
} zova_object_reader_read_request;

/* Passing a null *reader makes destruction idempotent. */
typedef struct zova_object_reader_destroy_request {
    zova_object_reader **reader;
} zova_object_reader_destroy_request;

/* out_size is optional; when non-null it receives the object size. */
typedef struct zova_object_seekable_reader_create_request {
    zova_database *db;
    zova_object_id id;
    zova_object_seekable_reader **out_reader;
    uint64_t *out_size;
} zova_object_seekable_reader_create_request;

typedef struct zova_object_seekable_reader_read_request {
    zova_object_seekable_reader *reader;
    uint8_t *buffer;
    size_t buffer_len;
    size_t *out_read;
} zova_object_seekable_reader_read_request;

/* offset is absolute; offsets at or past the end are allowed and read 0 bytes. */
typedef struct zova_object_seekable_reader_seek_request {
    zova_object_seekable_reader *reader;
    uint64_t offset;
} zova_object_seekable_reader_seek_request;

/* Passing a null *reader makes destruction idempotent. */
typedef struct zova_object_seekable_reader_destroy_request {
    zova_object_seekable_reader **reader;
} zova_object_seekable_reader_destroy_request;

/* Borrowed byte slice for key-value operations. Zova copies caller input
 * during the call and retains no caller memory. */
typedef struct zova_kv_bytes {
    const uint8_t *data;
    size_t len;
} zova_kv_bytes;

/* Owned key-value get result. Free with zova_kv_get_result_free. */
typedef struct zova_kv_get_result {
    uint8_t found;
    zova_buffer value;
} zova_kv_get_result;

/* Owned many-get results. Free with zova_kv_get_many_results_free. */
typedef struct zova_kv_get_many_results {
    zova_kv_get_result *items;
    size_t len;
} zova_kv_get_many_results;

/* Borrowed batch put entry. */
typedef struct zova_kv_put_entry {
    zova_kv_bytes key;
    zova_kv_bytes value;
} zova_kv_put_entry;

typedef struct zova_kv_get_request {
    zova_database *db;
    zova_kv_bytes ns;
    zova_kv_bytes key;
    zova_kv_get_result *out_result;
} zova_kv_get_request;

typedef struct zova_kv_get_many_request {
    zova_database *db;
    zova_kv_bytes ns;
    const zova_kv_bytes *keys;
    size_t keys_len;
    zova_kv_get_many_results *out_results;
} zova_kv_get_many_request;

typedef struct zova_kv_put_request {
    zova_database *db;
    zova_kv_bytes ns;
    zova_kv_bytes key;
    zova_kv_bytes value;
} zova_kv_put_request;

typedef struct zova_kv_put_many_request {
    zova_database *db;
    zova_kv_bytes ns;
    const zova_kv_put_entry *entries;
    size_t entries_len;
} zova_kv_put_many_request;

typedef struct zova_kv_delete_request {
    zova_database *db;
    zova_kv_bytes ns;
    zova_kv_bytes key;
} zova_kv_delete_request;

typedef struct zova_kv_delete_many_request {
    zova_database *db;
    zova_kv_bytes ns;
    const zova_kv_bytes *keys;
    size_t keys_len;
} zova_kv_delete_many_request;

typedef struct zova_kv_count_request {
    zova_database *db;
    zova_kv_bytes ns;
    uint64_t *out_count;
} zova_kv_count_request;

typedef struct zova_kv_clear_namespace_request {
    zova_database *db;
    zova_kv_bytes ns;
} zova_kv_clear_namespace_request;

/* Owned scanned entry. value is empty for keys-only scans. */
typedef struct zova_kv_entry {
    zova_buffer key;
    zova_buffer value;
} zova_kv_entry;

/* Owned scan page in ascending key byte order. has_more is 1 when at least
 * one further entry matches the same request. Free with
 * zova_kv_scan_results_free. */
typedef struct zova_kv_scan_results {
    zova_kv_entry *items;
    size_t len;
    uint8_t has_more;
} zova_kv_scan_results;

/*
 * One page of a namespace. Keys compare as raw bytes; a shorter key sorts
 * before every longer key it prefixes. prefix (empty matches every key),
 * start (inclusive, when has_start), end (exclusive, when has_end) and after
 * (strictly greater, when has_after) all apply together. Continue a scan by
 * passing the last returned key as after. limit must be greater than zero.
 * Each call holds no statement afterwards; writes between pages are visible
 * to later pages.
 */
typedef struct zova_kv_scan_request {
    zova_database *db;
    zova_kv_bytes ns;
    zova_kv_bytes prefix;
    zova_kv_bytes start;
    uint8_t has_start;
    zova_kv_bytes end;
    uint8_t has_end;
    zova_kv_bytes after;
    uint8_t has_after;
    size_t limit;
    uint8_t keys_only;
    zova_kv_scan_results *out_results;
} zova_kv_scan_request;

/* Conditional writes set *out_applied to 1 when they wrote and 0 otherwise.
 * expected must equal the current value byte for byte; a missing key never
 * matches it. */
typedef struct zova_kv_put_if_absent_request {
    zova_database *db;
    zova_kv_bytes ns;
    zova_kv_bytes key;
    zova_kv_bytes value;
    uint8_t *out_applied;
} zova_kv_put_if_absent_request;

typedef struct zova_kv_compare_and_put_request {
    zova_database *db;
    zova_kv_bytes ns;
    zova_kv_bytes key;
    zova_kv_bytes expected;
    zova_kv_bytes value;
    uint8_t *out_applied;
} zova_kv_compare_and_put_request;

typedef struct zova_kv_compare_and_delete_request {
    zova_database *db;
    zova_kv_bytes ns;
    zova_kv_bytes key;
    zova_kv_bytes expected;
    uint8_t *out_applied;
} zova_kv_compare_and_delete_request;

typedef struct zova_vector_collection_create_request {
    zova_database *db;
    const char *name;
    zova_vector_collection_options options;
} zova_vector_collection_create_request;

typedef struct zova_vector_collection_exists_request {
    zova_database *db;
    const char *name;
    uint8_t *out_exists;
} zova_vector_collection_exists_request;

typedef struct zova_vector_put_request {
    zova_database *db;
    const char *collection_name;
    const char *vector_id;
    zova_vector_values values;
} zova_vector_put_request;

typedef struct zova_vector_get_request {
    zova_database *db;
    const char *collection_name;
    const char *vector_id;
    zova_vector *out_vector;
} zova_vector_get_request;

typedef struct zova_vector_exists_request {
    zova_database *db;
    const char *collection_name;
    const char *vector_id;
    uint8_t *out_exists;
} zova_vector_exists_request;

typedef struct zova_vector_delete_request {
    zova_database *db;
    const char *collection_name;
    const char *vector_id;
} zova_vector_delete_request;

typedef struct zova_vector_search_request {
    zova_database *db;
    const char *collection_name;
    zova_vector_values query;
    size_t limit;
    zova_vector_search_results *out_results;
} zova_vector_search_request;

typedef struct zova_vector_search_in_request {
    zova_database *db;
    const char *collection_name;
    zova_vector_values query;
    const char *const *candidate_ids;
    size_t candidate_count;
    size_t limit;
    zova_vector_search_results *out_results;
} zova_vector_search_in_request;

/*
 * Search a raw-i8 cosine collection with one or more contiguous query rows.
 * query_values_len must equal query_count * dimensions. Results use distance
 * = 1 - min cosine similarity, sorted by distance and then vector id. With
 * candidate_count == 0, the whole collection is searched.
 */
typedef struct zova_vector_search_multi_i8_request {
    zova_database *db;
    const char *collection_name;
    const int8_t *query_values;
    size_t query_values_len;
    size_t query_count;
    size_t dimensions;
    const char *const *candidate_ids;
    size_t candidate_count;
    int mode;
    int aggregation;
    size_t prefilter_query_index;
    size_t prefilter_limit;
    size_t limit;
    zova_vector_search_results *out_results;
} zova_vector_search_multi_i8_request;

typedef struct zova_vector_collection_info_get_request {
    zova_database *db;
    const char *name;
    zova_vector_collection_info *out_info;
} zova_vector_collection_info_get_request;

typedef struct zova_vector_collections_list_request {
    zova_database *db;
    zova_vector_collection_list *out_list;
} zova_vector_collections_list_request;

typedef struct zova_vector_put_many_request {
    zova_database *db;
    const char *collection_name;
    const zova_vector_input *vectors;
    size_t vectors_len;
} zova_vector_put_many_request;

typedef struct zova_vector_delete_many_request {
    zova_database *db;
    const char *collection_name;
    const char *const *vector_ids;
    size_t vector_count;
} zova_vector_delete_many_request;

typedef struct zova_vector_collection_delete_request {
    zova_database *db;
    const char *name;
} zova_vector_collection_delete_request;

typedef struct zova_vector_search_within_request {
    zova_database *db;
    const char *collection_name;
    zova_vector_values query;
    double max_distance;
    size_t limit;
    zova_vector_search_results *out_results;
} zova_vector_search_within_request;

typedef struct zova_vector_search_in_within_request {
    zova_database *db;
    const char *collection_name;
    zova_vector_values query;
    const char *const *candidate_ids;
    size_t candidate_count;
    double max_distance;
    size_t limit;
    zova_vector_search_results *out_results;
} zova_vector_search_in_within_request;

typedef struct zova_vector_search_by_id_request {
    zova_database *db;
    const char *collection_name;
    const char *source_vector_id;
    size_t limit;
    zova_vector_search_results *out_results;
} zova_vector_search_by_id_request;

typedef struct zova_vector_search_by_id_in_request {
    zova_database *db;
    const char *collection_name;
    const char *source_vector_id;
    const char *const *candidate_ids;
    size_t candidate_count;
    size_t limit;
    zova_vector_search_results *out_results;
} zova_vector_search_by_id_in_request;

typedef struct zova_vector_search_by_id_within_request {
    zova_database *db;
    const char *collection_name;
    const char *source_vector_id;
    double max_distance;
    size_t limit;
    zova_vector_search_results *out_results;
} zova_vector_search_by_id_within_request;

typedef struct zova_vector_search_by_id_in_within_request {
    zova_database *db;
    const char *collection_name;
    const char *source_vector_id;
    const char *const *candidate_ids;
    size_t candidate_count;
    double max_distance;
    size_t limit;
    zova_vector_search_results *out_results;
} zova_vector_search_by_id_in_within_request;

typedef struct zova_graph_create_request {
    zova_database *db;
    const char *name;
} zova_graph_create_request;

typedef struct zova_graph_exists_request {
    zova_database *db;
    const char *name;
    uint8_t *out_exists;
} zova_graph_exists_request;

typedef struct zova_graph_info_get_request {
    zova_database *db;
    const char *name;
    zova_graph_info *out_info;
} zova_graph_info_get_request;

typedef struct zova_graph_list_request {
    zova_database *db;
    zova_graph_list *out_list;
} zova_graph_list_request;

typedef struct zova_database_extension_request {
    zova_database *db;
    const char *name;
} zova_database_extension_request;

typedef struct zova_database_extension_info_request {
    zova_database *db;
    const char *name;
    zova_extension_info *out_info;
} zova_database_extension_info_request;

typedef struct zova_database_extension_list_request {
    zova_database *db;
    zova_extension_list *out_list;
} zova_database_extension_list_request;

typedef struct zova_graph_delete_request {
    zova_database *db;
    const char *name;
} zova_graph_delete_request;

typedef struct zova_graph_node_put_request {
    zova_database *db;
    const char *graph_name;
    const char *node_id;
    const char *kind;
    int target_type;
    const char *target_namespace;
    const char *target_ref;
} zova_graph_node_put_request;

/* Borrowed input row for zova_graph_node_put_many. */
typedef struct zova_graph_node_input {
    const char *graph_name;
    const char *node_id;
    const char *kind;
    int target_type;
    const char *target_namespace;
    const char *target_ref;
} zova_graph_node_input;

/*
 * All node inputs are validated before this atomic batch mutates the graph.
 * It joins an active Zova transaction; otherwise Zova opens and commits one
 * immediate transaction for the whole batch.
 */
typedef struct zova_graph_node_put_many_request {
    zova_database *db;
    const zova_graph_node_input *nodes;
    size_t nodes_len;
} zova_graph_node_put_many_request;

typedef struct zova_graph_node_put_many_keyed_request {
    zova_database *db;
    const zova_graph_node_input *nodes;
    size_t nodes_len;
    int64_t *out_node_keys;
    size_t out_node_keys_capacity;
} zova_graph_node_put_many_keyed_request;

typedef struct zova_graph_fresh_node_input {
    const char *node_id;
    const char *kind;
    int target_type;
    const char *target_namespace;
    const char *target_ref;
} zova_graph_fresh_node_input;

typedef struct zova_graph_fresh_edge_input {
    size_t from_node_ordinal;
    const char *edge_type;
    size_t to_node_ordinal;
} zova_graph_fresh_edge_input;

typedef struct zova_graph_fresh_edge_payload_input {
    size_t from_node_ordinal;
    const char *edge_type;
    size_t to_node_ordinal;
    const uint8_t *payload;
    size_t payload_len;
} zova_graph_fresh_edge_payload_input;

typedef struct zova_graph_build_fresh_keyed_request {
    zova_database *db;
    const char *graph_name;
    const zova_graph_fresh_node_input *nodes;
    size_t nodes_len;
    const zova_graph_fresh_edge_input *edges;
    size_t edges_len;
    int64_t *out_node_keys;
    size_t out_node_keys_capacity;
    int64_t *out_edge_keys;
    size_t out_edge_keys_capacity;
} zova_graph_build_fresh_keyed_request;

typedef struct zova_graph_build_fresh_prepared_keyed_with_payloads_request {
    zova_database *db;
    const char *graph_name;
    const zova_graph_fresh_node_input *nodes;
    size_t nodes_len;
    const zova_graph_fresh_edge_payload_input *edges;
    size_t edges_len;
    int64_t *out_node_keys;
    size_t out_node_keys_capacity;
    int64_t *out_edge_keys;
    size_t out_edge_keys_capacity;
} zova_graph_build_fresh_prepared_keyed_with_payloads_request;

typedef struct zova_graph_node_get_request {
    zova_database *db;
    const char *graph_name;
    const char *node_id;
    zova_graph_node *out_node;
} zova_graph_node_get_request;

typedef struct zova_graph_node_exists_request {
    zova_database *db;
    const char *graph_name;
    const char *node_id;
    uint8_t *out_exists;
} zova_graph_node_exists_request;

typedef struct zova_graph_node_delete_request {
    zova_database *db;
    const char *graph_name;
    const char *node_id;
} zova_graph_node_delete_request;

/*
 * Missing ids are ignored; every incident edge of an existing node is removed.
 * It joins an active Zova transaction; otherwise Zova owns one transaction.
 */
typedef struct zova_graph_node_delete_many_request {
    zova_database *db;
    const char *graph_name;
    const char *const *node_ids;
    size_t node_count;
} zova_graph_node_delete_many_request;

typedef struct zova_graph_edge_put_request {
    zova_database *db;
    const char *graph_name;
    const char *from_node_id;
    const char *edge_type;
    const char *to_node_id;
} zova_graph_edge_put_request;

/* Borrowed input row for zova_graph_edge_put_many. */
typedef struct zova_graph_edge_input {
    const char *graph_name;
    const char *from_node_id;
    const char *edge_type;
    const char *to_node_id;
} zova_graph_edge_input;

/*
 * All endpoints are validated before this atomic batch mutates the graph.
 * Exact duplicate edges are idempotent. It joins an active Zova transaction;
 * otherwise Zova opens and commits one immediate transaction for the batch.
 */
typedef struct zova_graph_edge_put_many_request {
    zova_database *db;
    const zova_graph_edge_input *edges;
    size_t edges_len;
} zova_graph_edge_put_many_request;

typedef struct zova_graph_edge_put_many_keyed_request {
    zova_database *db;
    const zova_graph_edge_input *edges;
    size_t edges_len;
    int64_t *out_edge_keys;
    size_t out_edge_keys_capacity;
} zova_graph_edge_put_many_keyed_request;

typedef struct zova_graph_edge_delete_many_request {
    zova_database *db;
    const zova_graph_edge_input *edges;
    size_t edges_len;
} zova_graph_edge_delete_many_request;

typedef struct zova_graph_edge_get_request {
    zova_database *db;
    const char *graph_name;
    const char *from_node_id;
    const char *edge_type;
    const char *to_node_id;
    zova_graph_edge *out_edge;
} zova_graph_edge_get_request;

typedef struct zova_graph_edge_exists_request {
    zova_database *db;
    const char *graph_name;
    const char *from_node_id;
    const char *edge_type;
    const char *to_node_id;
    uint8_t *out_exists;
} zova_graph_edge_exists_request;

typedef struct zova_graph_edge_delete_request {
    zova_database *db;
    const char *graph_name;
    const char *from_node_id;
    const char *edge_type;
    const char *to_node_id;
} zova_graph_edge_delete_request;

/*
 * Neighbors are emitted in edge insertion order, then neighbor node id. limit
 * bounds emitted neighbor rows; an existing source node with limit 0 succeeds
 * with an empty result.
 */
typedef struct zova_graph_neighbors_request {
    zova_database *db;
    const char *graph_name;
    const char *node_id;
    int direction;
    const char *edge_type;
    size_t limit;
    zova_graph_neighbor_results *out_results;
} zova_graph_neighbors_request;

typedef struct zova_graph_neighbors_keyed_request {
    zova_database *db;
    const char *graph_name;
    const char *node_id;
    int direction;
    const char *edge_type;
    size_t limit;
    zova_graph_keyed_neighbor_results *out_results;
} zova_graph_neighbors_keyed_request;

typedef struct zova_graph_nodes_get_many_keyed_request {
    zova_database *db; const char *graph_name; const int64_t *node_keys;
    size_t key_count; zova_graph_keyed_node_results *out_results;
} zova_graph_nodes_get_many_keyed_request;
typedef struct zova_graph_edges_get_many_keyed_request {
    zova_database *db; const char *graph_name; const int64_t *edge_keys;
    size_t key_count; zova_graph_keyed_edge_results *out_results;
} zova_graph_edges_get_many_keyed_request;

typedef struct zova_graph_edge_payload_get_many_request {
    zova_database *db;
    const char *graph_name;
    const int64_t *edge_keys;
    size_t key_count;
    zova_graph_edge_payload_results *out_results;
} zova_graph_edge_payload_get_many_request;

typedef struct zova_graph_edge_payload_replacement {
    int64_t edge_key;
    const uint8_t *payload;
    size_t payload_len;
} zova_graph_edge_payload_replacement;

typedef struct zova_graph_edge_payload_replace_many_request {
    zova_database *db;
    const char *graph_name;
    const zova_graph_edge_payload_replacement *replacements;
    size_t replacement_count;
} zova_graph_edge_payload_replace_many_request;

/*
 * zova_fresh_build_begin inside an open transaction joins it, except in a
 * preparable one (zova_database_begin_preparable): that returns
 * ZOVA_INVALID_ARGUMENT and the transaction stays open. While the build is
 * active, other calls on the handle are refused, and
 * zova_database_last_error_message says so.
 */
typedef struct zova_fresh_build_begin_request {
    zova_database *db;
    zova_fresh_build **out_build;
} zova_fresh_build_begin_request;

/* Typed row-major input for one predeclared, initially empty table or FTS target. */
typedef struct zova_fresh_build_rows_request {
    zova_fresh_build *build;
    const char *table_name;
    const char *const *column_names;
    size_t column_count;
    const zova_fresh_value *values;
    size_t row_count;
} zova_fresh_build_rows_request;

typedef struct zova_fresh_build_graph_request {
    zova_fresh_build *build;
    const char *graph_name;
    const zova_graph_fresh_node_input *nodes;
    size_t nodes_len;
    const zova_graph_fresh_edge_payload_input *edges;
    size_t edges_len;
    /*
     * Optional immediate outputs. Keys remain provisional until finish succeeds;
     * abort or a failed finish invalidates every key returned here.
     */
    int64_t *out_node_keys;
    size_t out_node_keys_capacity;
    int64_t *out_edge_keys;
    size_t out_edge_keys_capacity;
} zova_fresh_build_graph_request;

typedef struct zova_fresh_build_vectors_request {
    zova_fresh_build *build;
    const char *collection_name;
    const zova_vector_input *vectors;
    size_t vectors_len;
} zova_fresh_build_vectors_request;

typedef struct zova_fresh_build_finish_request {
    zova_fresh_build *build;
    int64_t *out_node_keys;
    size_t out_node_keys_capacity;
    int64_t *out_edge_keys;
    size_t out_edge_keys_capacity;
    zova_fresh_build_profile *out_profile;
} zova_fresh_build_finish_request;

/* Count edges adjacent to one existing node, optionally filtered by type. */
typedef struct zova_graph_degree_request {
    zova_database *db;
    const char *graph_name;
    const char *node_id;
    int direction;
    const char *edge_type;
    uint64_t *out_degree;
} zova_graph_degree_request;

typedef struct zova_graph_degree_many_keyed_request {
    zova_database *db;
    const char *graph_name;
    const int64_t *node_keys;
    size_t node_count;
    int direction;
    const char *edge_type;
    uint64_t *out_degrees;
    size_t out_degrees_capacity;
} zova_graph_degree_many_keyed_request;

typedef struct zova_graph_scan_request {
    zova_database *db;
    const char *graph_name;
    zova_graph_scan_cursor node_after;
    zova_graph_scan_cursor edge_after;
    size_t node_limit;
    size_t edge_limit;
    zova_graph_scan_results *out_results;
} zova_graph_scan_request;

/*
 * Walk follows outgoing edges in breadth-first order. The start node is the
 * first emitted row at depth 0; limit bounds emitted walk rows, including it.
 */
typedef struct zova_graph_walk_request {
    zova_database *db;
    const char *graph_name;
    const char *start_node_id;
    const char *edge_type;
    uint32_t max_depth;
    size_t limit;
    zova_graph_walk_results *out_results;
} zova_graph_walk_request;

/*
 * Directional bounded BFS. The start node is emitted at depth 0 and limit
 * counts emitted rows including it. Outgoing walks use edge insertion order
 * then destination node ID; incoming walks use edge insertion order then
 * source node ID.
 */
typedef struct zova_graph_walk_direction_request {
    zova_database *db;
    const char *graph_name;
    const char *start_node_id;
    int direction;
    const char *edge_type;
    uint32_t max_depth;
    size_t limit;
    zova_graph_walk_results *out_results;
} zova_graph_walk_direction_request;

/* ABI-additive diagnostic variant of zova_graph_walk_direction. */
typedef struct zova_graph_walk_direction_profiled_request {
    zova_database *db;
    const char *graph_name;
    const char *start_node_id;
    int direction;
    const char *edge_type;
    uint32_t max_depth;
    size_t limit;
    zova_graph_walk_results *out_results;
    zova_graph_walk_profile *out_profile;
} zova_graph_walk_direction_profiled_request;

/* ABI version helpers describe this C boundary, not the .zova file format. */
uint32_t zova_abi_version_major(void);
uint32_t zova_abi_version_minor(void);
uint32_t zova_abi_version_patch(void);
const char *zova_abi_version_string(void);
const char *zova_status_name(zova_status status);

/* Free functions are null-safe and reset the passed container to empty. */
void zova_buffer_free(zova_buffer *buffer);
void zova_message_free(zova_message *message);
void zova_text_free(zova_text *text);
void zova_notification_free(zova_notification *notification);
void zova_object_manifest_free(zova_object_manifest *manifest);
void zova_vector_free(zova_vector *vector);
void zova_vector_search_results_free(zova_vector_search_results *results);
void zova_vector_collection_info_free(zova_vector_collection_info *info);
void zova_vector_collection_list_free(zova_vector_collection_list *list);
void zova_graph_info_free(zova_graph_info *info);
void zova_graph_list_free(zova_graph_list *list);
void zova_extension_info_free(zova_extension_info *info);
void zova_extension_list_free(zova_extension_list *list);
void zova_bound_store_info_free(zova_bound_store_info *info);
void zova_store_list_free(zova_store_list *list);
void zova_graph_node_free(zova_graph_node *node);
void zova_graph_edge_free(zova_graph_edge *edge);
void zova_graph_neighbor_results_free(zova_graph_neighbor_results *results);
void zova_graph_keyed_neighbor_results_free(zova_graph_keyed_neighbor_results *results);
void zova_graph_keyed_node_results_free(zova_graph_keyed_node_results *results);
void zova_graph_keyed_edge_results_free(zova_graph_keyed_edge_results *results);
void zova_graph_edge_payload_results_free(zova_graph_edge_payload_results *results);
void zova_graph_scan_results_free(zova_graph_scan_results *results);
void zova_graph_walk_results_free(zova_graph_walk_results *results);

/* Atomic data loader for predeclared, initially empty targets. */
zova_status zova_fresh_build_begin(const zova_fresh_build_begin_request *request);
zova_status zova_fresh_build_table_rows(const zova_fresh_build_rows_request *request);
zova_status zova_fresh_build_fts_rows(const zova_fresh_build_rows_request *request);
zova_status zova_fresh_build_graph(const zova_fresh_build_graph_request *request);
zova_status zova_fresh_build_vectors(const zova_fresh_build_vectors_request *request);
zova_status zova_fresh_build_finish(const zova_fresh_build_finish_request *request);
zova_status zova_fresh_build_abort(zova_fresh_build *build);
void zova_fresh_build_destroy(zova_fresh_build *build);

/* Database lifecycle, SQL passthrough, prepared statements, and conversion. */
/*
 * Create a database at a path that must not exist. It also returns
 * ZOVA_DESTINATION_EXISTS, before it writes anything, beside a non-empty
 * "-wal" or "-journal" or other state that a deleted database left at that
 * name. The message names it, and Zova never deletes it.
 */
zova_status zova_database_create(const zova_database_open_request *request);
zova_status zova_database_create_memory(const zova_database_create_memory_request *request);
zova_status zova_database_create_with_options(const zova_database_create_options_request *request);
zova_status zova_database_create_with_extensions(const zova_database_open_extensions_request *request);
zova_status zova_database_open(const zova_database_open_request *request);
zova_status zova_database_open_with_options(const zova_database_open_options_request *request);
zova_status zova_database_open_with_extensions(const zova_database_open_extensions_request *request);
zova_status zova_extension_bundle_verify(const zova_extension_bundle_request *request);
zova_status zova_extension_bundle_trust(const zova_extension_bundle_request *request);
zova_status zova_extension_bundle_untrust(const zova_extension_bundle_untrust_request *request);
zova_status zova_database_close(zova_database *db);
zova_status zova_database_exec(const zova_database_exec_request *request);
zova_status zova_database_register_function(const zova_sql_function_register_request *request);
zova_status zova_database_begin(const zova_database_simple_request *request);
zova_status zova_database_begin_immediate(const zova_database_simple_request *request);
zova_status zova_database_commit(const zova_database_simple_request *request);
zova_status zova_database_rollback(const zova_database_simple_request *request);
zova_status zova_database_savepoint(const zova_database_savepoint_request *request);
zova_status zova_database_rollback_to_savepoint(const zova_database_savepoint_request *request);
zova_status zova_database_release_savepoint(const zova_database_savepoint_request *request);
zova_status zova_database_vacuum(const zova_database_simple_request *request);
zova_status zova_database_backup(const zova_database_backup_request *request);
zova_status zova_database_compact(const zova_database_compact_request *request);
zova_status zova_database_backup_with_progress(const zova_database_backup_progress_request *request);
zova_status zova_database_compact_with_progress(const zova_database_compact_progress_request *request);
zova_status zova_database_reclaim(const zova_database_reclaim_request *request);
zova_status zova_database_checkpoint(const zova_database_checkpoint_request *request);
zova_status zova_database_is_read_only(zova_database *db, uint8_t *out);
zova_status zova_database_enable_replication(const zova_database_enable_replication_request *request);
zova_status zova_database_disable_replication(zova_database *db);
zova_status zova_database_set_replication_options(const zova_database_set_replication_options_request *request);
zova_status zova_database_replication_status(const zova_database_replication_status_request *request);
zova_status zova_database_remint_history(zova_database *db);
zova_status zova_database_history_position(zova_database *db, zova_replication_position *out_position);
zova_status zova_database_read_envelope(const zova_database_read_envelope_request *request);
zova_status zova_database_export_bootstrap(const zova_database_export_bootstrap_request *request);
zova_status zova_database_acknowledge_standby(const zova_database_acknowledge_standby_request *request);
zova_status zova_database_forget_standby(zova_database *db, const char *standby_name);
zova_status zova_producer_open(const zova_producer_open_request *request);
zova_status zova_producer_run(const zova_producer_run_request *request);
zova_status zova_producer_stop(zova_producer *producer);
zova_status zova_producer_close(zova_producer *producer);
zova_status zova_standby_create(const zova_standby_create_request *request);
zova_status zova_standby_open(const zova_standby_open_request *request);
zova_status zova_standby_close(zova_standby *standby);
zova_status zova_standby_receive(const zova_standby_receive_request *request);
zova_status zova_standby_apply(const zova_standby_apply_request *request);
zova_status zova_standby_positions(zova_standby *standby, zova_replication_position *out_received, zova_replication_position *out_applied);
zova_status zova_standby_open_prepared_records(zova_standby *standby, uint32_t *out_count);
zova_status zova_standby_open_prepared_xids(zova_standby *standby, zova_prepared_xid *out_xids, size_t capacity, size_t *out_count);
zova_status zova_standby_wait(const zova_standby_wait_request *request);
zova_status zova_standby_promote(const zova_standby_promote_request *request);
zova_status zova_database_commit_token(zova_database *db, zova_replication_token *out_token);
zova_status zova_replication_token_position(const zova_replication_token *token, zova_replication_position *out_position);
zova_status zova_database_begin_preparable(const zova_database_begin_preparable_request *request);
zova_status zova_database_prepare_transaction(zova_database *db, const zova_prepared_xid *xid, zova_replication_token *out_token, uint32_t *out_token_state);
zova_status zova_database_resolve_prepared(zova_database *db, const zova_prepared_xid *xid, uint32_t decision, zova_prepared_resolution *out_resolution);
zova_status zova_database_prepared_outcome(zova_database *db, const zova_prepared_xid *xid, uint32_t *out_outcome);
zova_status zova_database_forget_prepared(zova_database *db, const zova_prepared_xid *xid, uint8_t *out_forgotten);
zova_status zova_database_prepared_list(zova_database *db, zova_prepared_transaction *out_transactions, size_t capacity, size_t *out_count);
zova_status zova_database_track_table(const zova_database_tracking_budgets_request *request);
zova_status zova_database_untrack_table(zova_database *db, const char *table);
zova_status zova_database_set_tracking_budgets(const zova_database_tracking_budgets_request *request);
zova_status zova_database_register_tracking_consumer(const zova_database_register_tracking_consumer_request *request);
zova_status zova_database_unregister_tracking_consumer(const zova_database_tracking_consumer_request *request);
zova_status zova_database_tracking_consumer_expiry(const zova_database_tracking_consumer_expiry_request *request);
zova_status zova_database_read_tracking_page(const zova_database_read_tracking_page_request *request);
void zova_tracking_page_free(zova_tracking_page *page);
zova_status zova_database_acknowledge_tracking(const zova_database_acknowledge_tracking_request *request);
zova_status zova_database_maintain_tracking(const zova_database_maintain_tracking_request *request);
zova_status zova_database_reset_tracking(zova_database *db, const char *table);
zova_status zova_database_tracking_status(const zova_database_tracking_status_request *request);
void zova_tracking_status_free(zova_tracking_status *status);
zova_status zova_database_start_index_build(const zova_database_start_index_build_request *request);
zova_status zova_database_resume_index_build(const zova_database_index_build_request *request);
zova_status zova_database_cancel_index_build(const zova_database_index_build_request *request);
/* One batch; *out_done is 1 when the build is complete or cancelled. A
 * unique build refused returns ZOVA_CONSTRAINT after removing its index and
 * state; zova_index_build_get_violation reads the key. The step holds the
 * database handle's lock, pause included; calls from other threads that wait
 * for the handle run before the next step. */
zova_status zova_index_build_step(zova_index_build *build, uint8_t *out_done);
/* Switch the build to cancellation; the next steps remove the index. */
zova_status zova_index_build_cancel(zova_index_build *build);
zova_status zova_index_build_get_progress(zova_index_build *build, zova_index_build_progress *out_progress);
zova_status zova_index_build_get_violation(zova_index_build *build, zova_index_build_violation *out_violation);
void zova_index_build_violation_free(zova_index_build_violation *violation);
zova_status zova_index_build_destroy(zova_index_build *build);
zova_status zova_database_list_index_builds(const zova_database_list_index_builds_request *request);
void zova_index_build_list_free(zova_index_build_list *list);
zova_status zova_database_create_store(const zova_database_create_store_request *request);
zova_status zova_database_bind_store(const zova_database_bind_store_request *request);
zova_status zova_database_split_store(const zova_database_split_store_request *request);
zova_status zova_database_unbind_store(const zova_database_unbind_store_request *request);
zova_status zova_database_relocate_stores(const zova_database_relocate_stores_request *request);
zova_status zova_database_drop_lost_stores(const zova_database_drop_lost_stores_request *request);
zova_status zova_database_bound_store_info(const zova_database_bound_store_info_request *request);
zova_status zova_database_list_stores(const zova_database_list_stores_request *request);
zova_status zova_database_store_view(zova_database *db, uint32_t member, const char *name, zova_database **out_view);
void zova_database_store_view_free(zova_database *view);
zova_status zova_database_set_busy_timeout(const zova_database_busy_timeout_request *request);
zova_status zova_database_last_insert_rowid(const zova_database_last_insert_rowid_request *request);
zova_status zova_database_changes(const zova_database_changes_request *request);
zova_status zova_database_total_changes(const zova_database_total_changes_request *request);
zova_status zova_database_has_changed(const zova_database_has_changed_request *request);
zova_status zova_database_in_transaction(const zova_database_in_transaction_request *request);
zova_status zova_database_notify(const zova_database_notify_request *request);
zova_status zova_database_listen(const zova_database_listen_request *request);
zova_status zova_subscription_try_receive(const zova_subscription_try_receive_request *request);
zova_status zova_subscription_close(zova_subscription *subscription);
zova_status zova_pool_open(const zova_pool_open_request *request);
zova_status zova_pool_close(zova_pool *pool);
zova_status zova_pool_reader_count(zova_pool *pool, uint32_t *out_count);
zova_status zova_pool_writer_count(zova_pool *pool, uint32_t *out_count);
zova_status zova_pool_acquire_reader(const zova_pool_acquire_request *request);
zova_status zova_pool_acquire_writer(const zova_pool_acquire_request *request);
zova_status zova_pool_release(const zova_pool_release_request *request);
zova_status zova_pool_register_function(const zova_pool_register_function_request *request);
zova_status zova_pool_set_object_compression(const zova_pool_set_object_compression_request *request);
zova_status zova_pool_listen(const zova_pool_listen_request *request);
zova_status zova_database_prepare(const zova_database_prepare_request *request);
const char *zova_database_last_error_message(zova_database *db);
zova_status zova_convert_sqlite_to_zova(const zova_convert_sqlite_to_zova_request *request);
zova_status zova_database_restore(const zova_database_restore_request *request);
zova_status zova_database_restore_to_memory(const zova_database_restore_to_memory_request *request);
zova_status zova_database_probe_format(const zova_database_probe_format_request *request);
zova_status zova_database_migrate(const zova_database_migrate_request *request);
zova_status zova_database_migrate_with_extensions(const zova_database_migrate_extensions_request *request);
zova_status zova_database_migrate_with_progress(const zova_database_migrate_progress_request *request);

/*
 * Prepared statements.
 *
 * Parameter indexes are 1-based. Column indexes are 0-based. Text and blob
 * bind inputs are borrowed for the call; column text/blob outputs are owned by
 * Zova and must be freed with zova_text_free or zova_buffer_free.
 *
 * A write that returns rows (RETURNING) is saved once its last step returned
 * ZOVA_STEP_DONE, or by zova_statement_reset or zova_statement_finalize
 * before that. An error from any of them means that it is not saved. Finalize
 * releases the statement even when it returns an error.
 *
 * A statement that is refused before its first row (ZOVA_BUSY,
 * ZOVA_BUSY_SNAPSHOT, ZOVA_CONFLICT) is already reset and keeps its bindings:
 * the next step runs it from its start, and zova_statement_reset returns
 * ZOVA_OK. So is a COMMIT that fails on a deferred foreign key: only the step
 * returns ZOVA_CONSTRAINT, not a later reset or finalize, and the transaction
 * stays open.
 */
zova_status zova_statement_finalize(zova_statement *statement);
zova_status zova_statement_step(const zova_statement_step_request *request);
zova_status zova_statement_reset(zova_statement *statement);
zova_status zova_statement_clear_bindings(zova_statement *statement);
zova_status zova_statement_bind_null(const zova_statement_bind_null_request *request);
zova_status zova_statement_bind_int64(const zova_statement_bind_int64_request *request);
zova_status zova_statement_bind_double(const zova_statement_bind_double_request *request);
zova_status zova_statement_bind_text(const zova_statement_bind_text_request *request);
zova_status zova_statement_bind_blob(const zova_statement_bind_blob_request *request);
zova_status zova_statement_parameter_count(const zova_statement_parameter_count_request *request);
zova_status zova_statement_parameter_index(const zova_statement_parameter_index_request *request);
zova_status zova_statement_column_count(const zova_statement_column_count_request *request);
zova_status zova_statement_column_name(const zova_statement_column_name_request *request);
zova_status zova_statement_column_type(const zova_statement_column_type_request *request);
zova_status zova_statement_column_int64(const zova_statement_column_int64_request *request);
zova_status zova_statement_column_double(const zova_statement_column_double_request *request);
zova_status zova_statement_column_text(const zova_statement_column_text_request *request);
zova_status zova_statement_column_blob(const zova_statement_column_blob_request *request);

/*
 * Object/chunk helpers and lifecycle operations.
 *
 * The id helpers use *_from_bytes names because C typedef names share the
 * ordinary identifier namespace, so a function named zova_object_id would
 * collide with the zova_object_id typedef.
 */
zova_status zova_object_id_from_bytes(const uint8_t *data, size_t len, zova_object_id *out_id);
zova_status zova_object_chunk_id_from_bytes(const uint8_t *data, size_t len, zova_object_chunk_id *out_id);

/* Synchronous object mutations are operation-atomic and join an active
 * caller transaction through an internal savepoint. They never commit or roll
 * back the caller's transaction, and a failure undoes only their own chunks,
 * manifests, and metadata. This covers object_put, object_put_with_options,
 * object_chunk_put, object_chunk_put_with_options, object_delete, and
 * object_assemble_from_chunks.
 */
zova_status zova_object_put(const zova_object_put_request *request);
zova_status zova_object_put_with_options(const zova_object_put_with_options_request *request);
zova_status zova_object_set_compression(const zova_object_set_compression_request *request);
zova_status zova_object_get(const zova_object_get_request *request);
zova_status zova_object_read_range(const zova_object_read_range_request *request);
zova_status zova_object_delete(const zova_object_delete_request *request);
zova_status zova_object_exists(const zova_object_exists_request *request);
zova_status zova_object_size(const zova_object_size_request *request);
zova_status zova_object_chunk_count(const zova_object_chunk_count_request *request);
zova_status zova_object_manifest_get(const zova_object_manifest_get_request *request);
zova_status zova_object_chunk_get(const zova_object_chunk_get_request *request);
zova_status zova_object_chunk_put(const zova_object_chunk_put_request *request);
zova_status zova_object_chunk_put_with_options(const zova_object_chunk_put_with_options_request *request);
zova_status zova_object_chunk_delete(const zova_object_chunk_delete_request *request);
zova_status zova_object_assemble_from_chunks(const zova_object_assemble_from_chunks_request *request);
zova_status zova_object_assemble_from_chunks_with_options(const zova_object_assemble_from_chunks_with_options_request *request);

/* ObjectWriter streams bytes into verified chunks and finishes as one object.
 * Unlike the synchronous object mutations above, a main-store writer rejects an
 * active caller transaction with ZOVA_OBJECT_TRANSACTION_ACTIVE: it holds no
 * transaction across write calls, so its loose chunks would otherwise sit
 * outside the caller's atomic scope. A bound object store still allows it.
 * The writer buffers chunks in memory and stores them in one transaction once
 * about 64 MiB are pending, and at finish, so the write size does not decide
 * the commit count. A failed commit drops the pending chunks and finish then
 * reports them missing; cancel and destroy never store pending chunks.
 * When a bind, a split or an unbind moved the set's objects elsewhere since
 * the writer was created, finish returns ZOVA_BOUND_STORE_NOT_FOUND and saves
 * nothing, and write can return it too: cancel the writer and write the object
 * again with a new one. Without CWAL only a change on the same handle is
 * noticed.
 */
zova_status zova_object_writer_create(const zova_object_writer_create_request *request);
zova_status zova_object_writer_create_with_options(const zova_object_writer_create_with_options_request *request);
zova_status zova_object_writer_write(const zova_object_writer_write_request *request);
zova_status zova_object_writer_finish(const zova_object_writer_finish_request *request);
zova_status zova_object_writer_cancel(const zova_object_writer_cancel_request *request);
zova_status zova_object_writer_destroy(zova_object_writer *writer);
zova_status zova_object_reader_create(const zova_object_reader_create_request *request);
zova_status zova_object_reader_read(const zova_object_reader_read_request *request);
zova_status zova_object_reader_destroy(const zova_object_reader_destroy_request *request);

/* The seekable reader serves verified reads at any offset, for HTTP range
 * streaming. It loads the chunk that holds the position whole, checks it
 * against its manifest SHA-256 before returning any of its bytes, and serves
 * later reads inside that chunk from a per-reader buffer. Like a partial
 * zova_object_read_range, it verifies chunks, not the whole-object hash. It
 * pins no snapshot between calls: each chunk load is a short read transaction,
 * so writers on other connections are not blocked while it stays open. A read
 * returns 0 bytes at or past the end, and ZOVA_OBJECT_NOT_FOUND once the
 * object was deleted and a new chunk is needed. A failed read leaves the
 * position unchanged. Like other child handles it must be destroyed before
 * the database is closed.
 */
zova_status zova_object_seekable_reader_create(const zova_object_seekable_reader_create_request *request);
zova_status zova_object_seekable_reader_read(const zova_object_seekable_reader_read_request *request);
zova_status zova_object_seekable_reader_seek(const zova_object_seekable_reader_seek_request *request);
zova_status zova_object_seekable_reader_destroy(const zova_object_seekable_reader_destroy_request *request);

/*
 * Native transactional key-value operations.
 *
 * Namespaces, keys, and values are opaque byte strings; byte equality is
 * exact. Batch requests validate completely before any mutation. Operations
 * join an active Zova transaction or own one atomic transaction. Callers
 * never retain Zova memory and Zova never retains caller input memory.
 * Returned values are Zova-owned; free with zova_kv_get_result_free /
 * zova_kv_get_many_results_free / zova_kv_scan_results_free.
 */
zova_status zova_kv_get(const zova_kv_get_request *request);
zova_status zova_kv_get_many(const zova_kv_get_many_request *request);
zova_status zova_kv_put(const zova_kv_put_request *request);
zova_status zova_kv_put_many(const zova_kv_put_many_request *request);
zova_status zova_kv_delete(const zova_kv_delete_request *request);
zova_status zova_kv_delete_many(const zova_kv_delete_many_request *request);
zova_status zova_kv_count(const zova_kv_count_request *request);
zova_status zova_kv_clear_namespace(const zova_kv_clear_namespace_request *request);
void zova_kv_get_result_free(zova_kv_get_result *result);
void zova_kv_get_many_results_free(zova_kv_get_many_results *results);
zova_status zova_kv_scan(const zova_kv_scan_request *request);
void zova_kv_scan_results_free(zova_kv_scan_results *results);
zova_status zova_kv_put_if_absent(const zova_kv_put_if_absent_request *request);
zova_status zova_kv_compare_and_put(const zova_kv_compare_and_put_request *request);
zova_status zova_kv_compare_and_delete(const zova_kv_compare_and_delete_request *request);

/*
 * Native vector operations.
 *
 * Collection names and vector ids are null-terminated UTF-8 C strings.
 * Value APIs use zova_vector_values and support raw f32, f16 IEEE-754
 * binary16 bits, and signed i8 values without quantization.
 * Search returns vector ids and lower-is-better distances only; applications
 * should query their own SQL tables for metadata.
 */
zova_status zova_vector_collection_create(const zova_vector_collection_create_request *request);
zova_status zova_vector_collection_exists(const zova_vector_collection_exists_request *request);
zova_status zova_vector_collection_info_get(const zova_vector_collection_info_get_request *request);
zova_status zova_vector_collections_list(const zova_vector_collections_list_request *request);
zova_status zova_vector_put(const zova_vector_put_request *request);
zova_status zova_vector_put_many(const zova_vector_put_many_request *request);
zova_status zova_vector_delete_many(const zova_vector_delete_many_request *request);
zova_status zova_vector_get(const zova_vector_get_request *request);
zova_status zova_vector_exists(const zova_vector_exists_request *request);
zova_status zova_vector_delete(const zova_vector_delete_request *request);
zova_status zova_vector_collection_delete(const zova_vector_collection_delete_request *request);
zova_status zova_vector_search(const zova_vector_search_request *request);
zova_status zova_vector_search_in(const zova_vector_search_in_request *request);
zova_status zova_vector_search_multi_i8(const zova_vector_search_multi_i8_request *request);
zova_status zova_vector_search_within(const zova_vector_search_within_request *request);
zova_status zova_vector_search_in_within(const zova_vector_search_in_within_request *request);
zova_status zova_vector_search_by_id(const zova_vector_search_by_id_request *request);
zova_status zova_vector_search_by_id_in(const zova_vector_search_by_id_in_request *request);
zova_status zova_vector_search_by_id_within(const zova_vector_search_by_id_within_request *request);
zova_status zova_vector_search_by_id_in_within(const zova_vector_search_by_id_in_within_request *request);

/*
 * Native graph operations.
 *
 * Graph names, node ids, node kinds, and edge types are application-owned
 * UTF-8 strings validated by Zova. Graph results contain topology and target
 * references only; applications should query their own SQL tables for metadata.
 * zova_graphs_list uses a plural name because zova_graph_list is the owned
 * result container typedef.
 */
zova_status zova_graph_create(const zova_graph_create_request *request);
zova_status zova_graph_exists(const zova_graph_exists_request *request);
zova_status zova_graph_info_get(const zova_graph_info_get_request *request);
zova_status zova_graphs_list(const zova_graph_list_request *request);

/*
 * Extension lifecycle helpers manage extensions already present in the process
 * registry. Normal C-created handles use Zova's bundled registry, including
 * bundled extensions such as trgm. The C ABI also exposes controlled scalar SQL
 * callback registration and trusted .zovaext bundle loading; it does not expose
 * raw sqlite3 handles as the normal extension path.
 */
zova_status zova_database_extension_install(const zova_database_extension_request *request);
/* Open explicitly for extension maintenance without running installed hooks.
 * Uses the same trusted-bundle request; flags must be zero. Upgrade, close and
 * reopen normally before application use. No implicit data/file migration. */
zova_status zova_database_open_for_extension_upgrade(const zova_database_open_extensions_request *request);
/* The create, open and upgrade-open calls above, accepting linked plugins. */
zova_status zova_database_create_with_plugins(const zova_database_open_plugins_request *request);
zova_status zova_database_open_with_plugins(const zova_database_open_plugins_request *request);
zova_status zova_database_open_for_extension_upgrade_with_plugins(const zova_database_open_plugins_request *request);
/* One declared forward path; savepoint rollback preserves caller work.
 * Unavailable code -> EXTENSION_UNAVAILABLE; unsupported/equal/backward version
 * -> EXTENSION_INCOMPATIBLE. Caller transaction commit remains the caller's job. */
zova_status zova_database_extension_upgrade(const zova_database_extension_request *request);
/* Explicit repair at the installed data version. Join an existing transaction
 * through an operation-atomic savepoint; no upgrade or metadata rewrite.
 * Missing recovery hook -> EXTENSION_UNAVAILABLE. Read-only writes fail.
 * For a damaged index use the explicit extension-maintenance open above, then
 * rebuild, commit, close and reopen normally. */
zova_status zova_database_extension_rebuild(const zova_database_extension_request *request);
zova_status zova_database_extension_list(const zova_database_extension_list_request *request);
zova_status zova_database_extension_info(const zova_database_extension_info_request *request);
zova_status zova_database_extension_check(const zova_database_extension_request *request);
zova_status zova_database_extension_check_all(const zova_database_simple_request *request);
zova_status zova_database_extension_drop(const zova_database_extension_request *request);

zova_status zova_graph_delete(const zova_graph_delete_request *request);
zova_status zova_graph_node_put(const zova_graph_node_put_request *request);
zova_status zova_graph_node_put_many(const zova_graph_node_put_many_request *request);
zova_status zova_graph_node_put_many_keyed(const zova_graph_node_put_many_keyed_request *request);
zova_status zova_graph_build_fresh_keyed(const zova_graph_build_fresh_keyed_request *request);
/* Trusted single-graph build: nodes are final-order unique rows and edges are
 * final-order, deduplicated ordinal topology. Contract violations fail
 * atomically; input-aligned opaque keys are published only on success. */
zova_status zova_graph_build_fresh_prepared_keyed(const zova_graph_build_fresh_keyed_request *request);
zova_status zova_graph_build_fresh_prepared_keyed_with_payloads(const zova_graph_build_fresh_prepared_keyed_with_payloads_request *request);
zova_status zova_graph_node_get(const zova_graph_node_get_request *request);
zova_status zova_graph_node_exists(const zova_graph_node_exists_request *request);
zova_status zova_graph_node_delete(const zova_graph_node_delete_request *request);
zova_status zova_graph_node_delete_many(const zova_graph_node_delete_many_request *request);
zova_status zova_graph_edge_put(const zova_graph_edge_put_request *request);
zova_status zova_graph_edge_put_many(const zova_graph_edge_put_many_request *request);
zova_status zova_graph_edge_put_many_keyed(const zova_graph_edge_put_many_keyed_request *request);
zova_status zova_graph_edge_delete_many(const zova_graph_edge_delete_many_request *request);
zova_status zova_graph_edge_get(const zova_graph_edge_get_request *request);
zova_status zova_graph_edge_exists(const zova_graph_edge_exists_request *request);
zova_status zova_graph_edge_delete(const zova_graph_edge_delete_request *request);
zova_status zova_graph_neighbors(const zova_graph_neighbors_request *request);
zova_status zova_graph_neighbors_keyed(const zova_graph_neighbors_keyed_request *request);
zova_status zova_graph_nodes_get_many_keyed(const zova_graph_nodes_get_many_keyed_request *request);
zova_status zova_graph_edges_get_many_keyed(const zova_graph_edges_get_many_keyed_request *request);
zova_status zova_graph_edge_payload_get_many(const zova_graph_edge_payload_get_many_request *request);
zova_status zova_graph_edge_payload_replace_many(const zova_graph_edge_payload_replace_many_request *request);
zova_status zova_graph_degree(const zova_graph_degree_request *request);
zova_status zova_graph_degree_many_keyed(const zova_graph_degree_many_keyed_request *request);
zova_status zova_graph_scan(const zova_graph_scan_request *request);
zova_status zova_graph_walk(const zova_graph_walk_request *request);
zova_status zova_graph_walk_direction(const zova_graph_walk_direction_request *request);
zova_status zova_graph_walk_direction_profiled(const zova_graph_walk_direction_profiled_request *request);

#ifdef __cplusplus
}
#endif

#endif
