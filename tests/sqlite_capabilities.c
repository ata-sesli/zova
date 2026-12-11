/* sqlite3.h declares sqlite3_preupdate_* only with this flag; the library
 * must have been built with it too, which the option check below and the
 * link of sqlite3_preupdate_hook both prove. */
#define SQLITE_ENABLE_PREUPDATE_HOOK
#include "sqlite_capabilities.h"

/* Counts the rows a change inserts (change tracking, #400). */
static void count_inserts(void *count, sqlite3 *db, int op, const char *schema, const char *table,
                          sqlite3_int64 old_key, sqlite3_int64 new_key) {
    (void)db; (void)schema; (void)table; (void)old_key; (void)new_key;
    if (op == SQLITE_INSERT) ++*(int *)count;
}

static int preupdate_hook_fires(void) {
    sqlite3 *db = NULL;
    int inserts = 0;
    int ok = sqlite3_open(":memory:", &db) == SQLITE_OK;
    if (ok) {
        sqlite3_preupdate_hook(db, count_inserts, &inserts);
        ok = sqlite3_exec(db, "CREATE TABLE hooked(x); INSERT INTO hooked VALUES(1),(2);", NULL, NULL, NULL) == SQLITE_OK &&
             inserts == 2;
    }
    if (!ok) fprintf(stderr, "SQLite preupdate hook did not fire (%d inserts)\n", inserts);
    sqlite3_close(db);
    return ok;
}

int main(void) {
    /* Native only: browser builds keep SQLite's defaults for these. */
    static const char *const native_options[] = {"ENABLE_SNAPSHOT", "MAX_ATTACHED=30"};
    for (size_t i = 0; i < sizeof native_options / sizeof native_options[0]; i++) {
        if (!sqlite3_compileoption_used(native_options[i])) {
            fprintf(stderr, "missing SQLite option: %s\n", native_options[i]);
            return 1;
        }
    }
    if (zova_sqlite_capabilities()) return 1;
    return preupdate_hook_fires() ? 0 : 1;
}
