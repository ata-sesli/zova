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

#endif
