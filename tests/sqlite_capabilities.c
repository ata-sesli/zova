/* sqlite3.h declares sqlite3_preupdate_* only with this flag; the library
 * must have been built with it too, which the option check below and the
 * link of sqlite3_preupdate_hook both prove. */
#define SQLITE_ENABLE_PREUPDATE_HOOK
#include "sqlite_capabilities.h"
#include <stdlib.h>
#include <string.h>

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

static int query_text(sqlite3 *db, const char *sql, char *out, size_t size) {
    sqlite3_stmt *stmt = NULL;
    int ok = sqlite3_prepare_v2(db, sql, -1, &stmt, NULL) == SQLITE_OK && sqlite3_step(stmt) == SQLITE_ROW;
    if (ok) {
        const unsigned char *text = sqlite3_column_text(stmt, 0);
        snprintf(out, size, "%s", text ? (const char *)text : "");
    }
    sqlite3_finalize(stmt);
    return ok;
}

/* Online index builds (#412) write an index b-tree through an imposter table
 * (SQLITE_TESTCTRL_IMPOSTER, on the vendored, unmodified sqlite3.c): the test
 * control must be compiled in (no SQLITE_UNTESTABLE); a WITHOUT ROWID
 * imposter on the index's root page reads its entries in index order and
 * writes them; resetting drops the imposter; and a schema-qualified imposter
 * name is refused, which is why the build's is unqualified. */
static int imposter_writes_index(void) {
    sqlite3 *db = NULL;
    char text[128] = "";
    char root_sql[32] = "";
    int root = 0;
    int ok = sqlite3_open(":memory:", &db) == SQLITE_OK &&
             sqlite3_exec(db, "CREATE TABLE t(a INTEGER PRIMARY KEY, b); CREATE INDEX ix ON t(b DESC);"
                              "INSERT INTO t VALUES(1, 'x'), (2, 'z'), (3, 'y');", NULL, NULL, NULL) == SQLITE_OK &&
             query_text(db, "SELECT rootpage FROM sqlite_schema WHERE name = 'ix'", root_sql, sizeof root_sql);
    if (ok) root = atoi(root_sql);
    ok = ok && root > 1;
    if (ok) {
        int on = sqlite3_test_control(SQLITE_TESTCTRL_IMPOSTER, db, "main", 1, root);
        int created = sqlite3_exec(db, "CREATE TABLE imp(b, a, PRIMARY KEY(b DESC, a)) WITHOUT ROWID", NULL, NULL, NULL);
        sqlite3_test_control(SQLITE_TESTCTRL_IMPOSTER, db, "main", 0, 0);
        ok = on == SQLITE_OK && created == SQLITE_OK &&
             query_text(db, "SELECT group_concat(b || a, ',') FROM imp", text, sizeof text) && strcmp(text, "z2,y3,x1") == 0 &&
             sqlite3_exec(db, "INSERT INTO imp VALUES('w', 9)", NULL, NULL, NULL) == SQLITE_OK &&
             query_text(db, "SELECT group_concat(b || a, ',') FROM imp", text, sizeof text) && strcmp(text, "z2,y3,x1,w9") == 0;
        if (!ok) fprintf(stderr, "SQLite imposter table did not read or write the index (%s)\n", text);
    }
    if (ok) {
        /* The entry written through the imposter is in the index. */
        sqlite3_test_control(SQLITE_TESTCTRL_IMPOSTER, db, "main", 0, 1);
        ok = query_text(db, "PRAGMA integrity_check", text, sizeof text) && strstr(text, "wrong # of entries in index ix") != NULL &&
             query_text(db, "SELECT count(*) FROM sqlite_schema WHERE name = 'imp'", text, sizeof text) && strcmp(text, "0") == 0 &&
             sqlite3_exec(db, "SELECT * FROM imp", NULL, NULL, NULL) != SQLITE_OK;
        if (!ok) fprintf(stderr, "SQLite imposter reset or index write not as expected (%s)\n", text);
    }
    if (ok) {
        int qualified;
        sqlite3_test_control(SQLITE_TESTCTRL_IMPOSTER, db, "main", 1, root);
        qualified = sqlite3_exec(db, "CREATE TABLE main.imp2(b, a, PRIMARY KEY(b DESC, a)) WITHOUT ROWID", NULL, NULL, NULL);
        sqlite3_test_control(SQLITE_TESTCTRL_IMPOSTER, db, "main", 0, 0);
        sqlite3_test_control(SQLITE_TESTCTRL_IMPOSTER, db, "main", 0, 1);
        ok = qualified != SQLITE_OK;
        if (!ok) fprintf(stderr, "SQLite accepted a schema-qualified imposter name\n");
    }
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
    if (!imposter_writes_index()) return 1;
    return preupdate_hook_fires() ? 0 : 1;
}
