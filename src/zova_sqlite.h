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

/* 1 if a savepoint of that name is open (#837). */
int zova_has_savepoint(sqlite3 *db, const char *name);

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

/* sqlite3_step, and sqlite3_exec without a callback, except that an open write
** gives its savepoint up before another write starts (#841), a write that fails
** undoes the writes that its SQL functions left open (#844), and a BEGIN keeps
** the count of the savepoints that are open (#839). `keep` is 0; a test sets it
** to leave a part out. */
int zova_step(sqlite3_stmt *pStmt, int keep);
int zova_exec(sqlite3 *db, const char *sql, int keep);

/* After a call that returned rc, with a write transaction open before it
** (writing): if it rolled everything back, the writes that still have rows to
** return fail from now on (#841). zova_step does this itself. */
void zova_writes_lost(sqlite3 *db, int writing, int rc);

#endif
