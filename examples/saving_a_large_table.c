/* Save a large table with its indexes built at the end:
 * docs/saving-a-large-table.md.
 *
 * usage: saving_a_large_table <new directory of its own>/shop.zova <same directory>/catalog.zova
 */
#include "zova.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define ROWS 20000
#define SLICE_ROWS 5000

static zova_database *db;

static void check(zova_status status, const char *what) {
    if (status == ZOVA_OK) return;
    fprintf(stderr, "%s: %s: %s\n", what, zova_status_name(status),
            db == NULL ? "" : zova_database_last_error_message(db));
    exit(1);
}

/* Whether another handle was in the way, so the same work can run again. */
static int again(zova_status status) {
    return status == ZOVA_CONFLICT || status == ZOVA_BUSY;
}

/* One statement in a transaction of its own. */
static void exec(const char *sql) {
    zova_database_exec_request request = {db, sql};
    zova_status status = zova_database_exec(&request);
    for (int attempt = 1; again(status) && attempt < 100; attempt++) status = zova_database_exec(&request);
    check(status, sql);
}

/* Copy the first column of each row into names, at most limit of them. */
static int column(const char *sql, char names[][64], int limit) {
    zova_statement *statement = NULL;
    zova_database_prepare_request prepare = {db, sql, &statement};
    zova_step_result step;
    int count = 0;
    check(zova_database_prepare(&prepare), sql);
    zova_statement_step_request next = {statement, &step};
    for (;;) {
        zova_text text = {0};
        zova_statement_column_text_request column = {statement, 0, &text};
        check(zova_statement_step(&next), sql);
        if (step != ZOVA_STEP_ROW || count == limit) break;
        check(zova_statement_column_text(&column), sql);
        snprintf(names[count++], 64, "%.*s", (int)text.len, text.data);
        zova_text_free(&text);
    }
    check(zova_statement_finalize(statement), sql);
    return count;
}

static zova_status insert_rows(const char *table, int save, int start) {
    static const char *const categories[] = {"books", "toys", "garden"};
    char sql[160], name[32];
    zova_statement *insert = NULL;
    zova_step_result step;
    snprintf(sql, sizeof sql, "insert into object_store_catalog.%s values (?1, ?2, ?3)", table);
    zova_database_prepare_request prepare = {db, sql, &insert};
    zova_status status = zova_database_prepare(&prepare);
    for (int n = start; status == ZOVA_OK && n < start + SLICE_ROWS && n < ROWS; n++) {
        const char *category = categories[n % 3];
        int length = snprintf(name, sizeof name, "product %d", n);
        zova_statement_bind_text_request first = {insert, 1, (const uint8_t *)category, strlen(category)};
        zova_statement_bind_text_request second = {insert, 2, (const uint8_t *)name, (size_t)length};
        zova_statement_bind_int64_request third = {insert, 3, 100 + (int64_t)n * save};
        zova_statement_step_request next = {insert, &step};
        status = zova_statement_bind_text(&first);
        if (status == ZOVA_OK) status = zova_statement_bind_text(&second);
        if (status == ZOVA_OK) status = zova_statement_bind_int64(&third);
        if (status == ZOVA_OK) status = zova_statement_step(&next);
        if (status == ZOVA_OK) status = zova_statement_reset(insert);
    }
    if (insert != NULL) zova_statement_finalize(insert);
    return status;
}

/* One slice in one transaction, again if another handle was in the way. */
static void insert_slice(const char *table, int save, int start) {
    zova_database_simple_request transaction = {db};
    zova_status status = ZOVA_BUSY;
    for (int attempt = 0; again(status) && attempt < 100; attempt++) {
        status = zova_database_begin(&transaction);
        if (status != ZOVA_OK) continue;
        status = insert_rows(table, save, start);
        if (status == ZOVA_OK) status = zova_database_commit(&transaction);
        if (status != ZOVA_OK) {
            zova_status failed = status;
            check(zova_database_rollback(&transaction), "rollback");
            status = failed;
        }
    }
    check(status, "insert a slice");
}

static void save_products(int save) {
    static const char *const indexed[] = {"category", "price"};
    char current[1][64] = {""}, saved[16][64], table[64], sql[256];
    int number = 1;
    if (column("select table_name from current_tables where kind = 'products'", current, 1) == 1)
        number = atoi(current[0] + strlen("products_")) + 1;
    int count = column("select name from object_store_catalog.sqlite_schema"
                       " where type = 'table' and name glob 'products_[0-9]*'",
                       saved, 16);
    for (int i = 0; i < count; i++) {
        if (strcmp(saved[i], current[0]) == 0) continue;
        snprintf(sql, sizeof sql, "drop table object_store_catalog.%s", saved[i]);
        exec(sql);
    }

    snprintf(table, sizeof table, "products_%d", number);
    snprintf(sql, sizeof sql, "create table object_store_catalog.%s(category text, name text, price int)", table);
    exec(sql);
    for (int start = 0; start < ROWS; start += SLICE_ROWS) insert_slice(table, save, start);
    for (int i = 0; i < 2; i++) {
        snprintf(sql, sizeof sql, "create index object_store_catalog.%s_%s on %s(%s)", table, indexed[i], table, indexed[i]);
        exec(sql);
    }
    zova_checkpoint_result copied;
    zova_database_checkpoint_request checkpoint = {db, ZOVA_CHECKPOINT_TRUNCATE, &copied};
    check(zova_database_checkpoint(&checkpoint), "checkpoint");
    snprintf(sql, sizeof sql, "insert or replace into current_tables values ('products', '%s')", table);
    exec(sql);
}

/* Read the row and the table in one transaction. */
static void print_cheapest(const char *category) {
    char table[1][64], names[3][64], sql[256];
    zova_database_simple_request transaction = {db};
    check(zova_database_begin(&transaction), "begin");
    if (column("select table_name from current_tables where kind = 'products'", table, 1) == 1) {
        snprintf(sql, sizeof sql, "select name from object_store_catalog.%s where category = '%s' order by price limit 3",
                 table[0], category);
        int count = column(sql, names, 3);
        for (int i = 0; i < count; i++) printf("%s: %s\n", table[0], names[i]);
    }
    check(zova_database_rollback(&transaction), "rollback");
}

int main(int argc, char **argv) {
    if (argc != 3) {
        fprintf(stderr, "usage: %s shop.zova catalog.zova\n", argv[0]);
        return 2;
    }
    zova_message message = {0};
    zova_database_create_store_request store = {argv[2], ZOVA_PROGRESS_MEMBER_OBJECT_STORE, &message};
    check(zova_database_create_store(&store), "create the store");
    zova_database_open_request create = {argv[1], &db, &message};
    check(zova_database_create(&create), "create the database");
    zova_database_bind_store_request bind = {db, ZOVA_PROGRESS_MEMBER_OBJECT_STORE, argv[2], "catalog"};
    check(zova_database_bind_store(&bind), "bind the store");
    exec("create table current_tables(kind text primary key, table_name text not null)");

    for (int save = 1; save <= 3; save++) {
        save_products(save);
        print_cheapest("toys");
    }
    return zova_database_close(db) == ZOVA_OK ? 0 : 1;
}
