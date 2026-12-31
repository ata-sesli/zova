/*
** Zova's SQLite translation unit (zova_sqlite.c): its Zova entry points.
** Internal to Zova; not part of the public C ABI (include/zova.h).
*/
#ifndef ZOVA_SQLITE_H
#define ZOVA_SQLITE_H

#include "sqlite3.h"

/* Register the write-only page module on `db` and create its only table,
** temp.zova_page_apply. Returns SQLITE_MISMATCH, and registers nothing, if
** the linked SQLite is not the qualified one. */
int zova_page_apply_register(sqlite3 *db);

/* Copy page `pgno` of attached database `schema`, as the connection's open
** transaction on it sees it, into `out` (`out_len` bytes, the page size).
** The pending-byte page reads as zeros. SQLITE_MISUSE without an open
** transaction, SQLITE_RANGE past the page count or for a wrong `out_len`,
** SQLITE_ERROR for `temp` or an unknown schema, SQLITE_MISMATCH if the
** linked SQLite is not the qualified one. */
int zova_page_read(sqlite3 *db, const char *schema, unsigned int pgno, void *out, int out_len);

/* Change capture (#408): the schema cookies of `schema` and of temp as the
** connection has them parsed. SQLITE_ERROR for an unknown schema. */
int zova_schema_cookies(sqlite3 *db, const char *schema, int *main_cookie, int *temp_cookie);

/* Change capture (#408): the name of the table trigger `trigger` of
** `schema` is on, or NULL. Valid until the connection's schema changes. */
const char *zova_trigger_table(sqlite3 *db, const char *schema, const char *trigger);

/* Change capture (#408): 1 if the `count` triggers of `schema.table` named
** `prefix`... (ASCII case-insensitive) are all of them and fire before every
** other trigger on the table, with no TEMP trigger on it; 0 if not; -1 for
** an unknown table. */
int zova_triggers_first(sqlite3 *db, const char *schema, const char *table, const char *prefix, int count);

/* Change capture (#408): the key of `schema.table` as the connection has it
** parsed. 0 for the rowid; else the PRIMARY KEY column count, with their
** column indexes in `columns`. -1 for an unknown table, -2 for more than
** `count` key columns. */
int zova_table_key(sqlite3 *db, const char *schema, const char *table, int *columns, int count);

/* Online index builds (#412): one token of the NUL-terminated SQL text `z`
** as SQLite's tokenizer reads it. Returns its length (0 at the NUL) and its
** class in `*token_class`: 1 space or comment, 2 identifier or keyword, 3
** string, 4 number, 5 '(', 6 ')', 7 ',', 8 '.', 9 ';', 10 parameter, 11
** illegal, 12 other. */
int zova_sql_token(const char *z, int *token_class);

/* TEMP writes (#654): 1 if `statement` writes TEMP, no other database, and
** may read another one; 0 if not; -1 if SQLite prepares it again before it
** runs: call zova_prepare_again first. */
int zova_temp_write_reads(sqlite3_stmt *statement);

/* Prepare `statement` again on the schemas as the connection has them now,
** bindings kept. SQLITE_BUSY while it runs; else the prepare's result. */
int zova_prepare_again(sqlite3_stmt *statement);

/* Savepoints (#732): 1 if `RELEASE name` would end the transaction: that
** savepoint is the outermost one and started it. NULL for the innermost
** savepoint. */
int zova_release_ends(sqlite3 *db, const char *name);

/* How many savepoints are open from the outermost to the newest one of that
** name, itself included: 0 if none has it. All of them for NULL. */
int zova_savepoint_depth(sqlite3 *db, const char *name);

/* Commit markers (#659): set what sqlite3_changes64 and
** sqlite3_total_changes64 return. */
void zova_set_changes(sqlite3 *db, sqlite3_int64 changes, sqlite3_int64 total_changes);

/* Cleanup rollbacks (#837): roll back the open transaction as ROLLBACK does,
** without a statement, so that neither an interrupt nor a failed allocation
** can stop it. Open queries go on, on the snapshot they have. SQLITE_ERROR
** if no transaction is open, as in a commit hook. SQLITE_MISUSE, with nothing
** changed, while a statement of `db` is being stepped, as in an SQL function.
** The error of the call before it stays readable. Not for a rollback hook. */
int zova_rollback(sqlite3 *db);

/* Reads that nothing needs (#871): call it after a statement or blob handle
** failed. SQLite can leave a read transaction open then, with no statement
** running, and the next query would read its old snapshot. This ends it, and
** does nothing while a statement is running or a transaction is open. */
void zova_end_reads(sqlite3 *db);

/* sqlite3_step, and sqlite3_exec without a callback, except that an open write
** gives its savepoint up before another write starts, and fails once a failure
** has rolled back what it wrote (#841), and a BEGIN keeps the count of the
** savepoints that are open (#839). `keep` is 0; a test sets it to leave a part
** out. */
int zova_step(sqlite3_stmt *pStmt, int keep);
int zova_exec(sqlite3 *db, const char *sql);

/* After a schema change that failed or was undone beside a running statement
** (#924): SQLite keeps the old parsed schema until that statement ends. This
** clears it, unless an EXPLAIN of a write or a blob handle for writing still
** points into it. zova_step, zova_exec and zova_prepare do it first; call it
** before anything else that looks at the parsed schema. */
void zova_reset_schemas(sqlite3 *db);

/* sqlite3_prepare_v3; with no `flags` it is sqlite3_prepare_v2. */
int zova_prepare(sqlite3 *db, const char *sql, int bytes, unsigned int flags, sqlite3_stmt **out, const char **tail);

/* After everything was rolled back without the caller asking for it: the writes
** that still have rows to return fail from now on (#841). */
void zova_writes_lost(sqlite3 *db);

/* The same for a write that waits for an SQL function that it calls (#859): it
** goes no further and commits nothing. Autocommit is off afterwards. Roll back
** (zova_rollback) as soon as no statement of `db` is being stepped. */
void zova_stop_writes(sqlite3 *db);

/* 1 if a statement that failed kept what it had changed before, as OR FAIL
** does (#860). */
int zova_failed_keeping(sqlite3_stmt *pStmt);

/* Before one of Zova's SQL functions writes: the write that calls it gets a
** savepoint, so that a failure undoes what the function wrote as well. */
int zova_savepoint_writes(sqlite3 *db);

#endif
