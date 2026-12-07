/*
** Zova's SQLite translation unit (zova_sqlite.c): its one Zova entry point.
** Internal to Zova; not part of the public C ABI (include/zova.h).
*/
#ifndef ZOVA_SQLITE_H
#define ZOVA_SQLITE_H

#include "sqlite3.h"

/* Register the write-only page module on `db` and create its only table,
** temp.zova_page_apply. Returns SQLITE_MISMATCH, and registers nothing, if
** the linked SQLite is not the qualified one. */
int zova_page_apply_register(sqlite3 *db);

#endif
