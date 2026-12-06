/* Replication prototype: the apply module's one entry point (zova_apply.c). */
#ifndef ZOVA_APPLY_H
#define ZOVA_APPLY_H
#include "sqlite3.h"
#define ZOVA_APPLY_REINIT 1
int zova_apply_register(sqlite3 *db, int flags);
#endif
