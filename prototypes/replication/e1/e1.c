/*
** E1 refusal matrix driver (notes/zova-2.0-replication-design.md section 7).
** Built once per build (v1.6.0, 89b6aa9, prototype) against that build's
** zova.h and libzova_c.a. Each op prints one line: "<op> <status> <message>".
*/
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "zova.h"

static void report(const char *op, zova_status st, zova_message *m, zova_database *db) {
  const char *msg = "";
  if (m && m->data) msg = m->data;
  else if (db && st != ZOVA_OK) msg = zova_database_last_error_message(db);
  printf("%s %s %s\n", op, zova_status_name(st), msg ? msg : "");
  fflush(stdout);
}

static zova_status open_rw(const char *path, zova_database **db, zova_message *m) {
  zova_database_open_request r = {.path = path, .out_db = db, .out_error_message = m};
  return zova_database_open(&r);
}

static void write_some(zova_database *db, int n, int meta) {
  char sql[256];
  zova_database_exec_request e = {.db = db};
  e.sql = "create table if not exists t(x)";
  zova_database_exec(&e);
  for (int i = 0; i < n; i++) {
    snprintf(sql, sizeof sql, "insert into t values (%d)", i);
    e.sql = sql;
    zova_database_exec(&e);
    float v[4] = {(float)i, 1, 2, 3};
    char id[32];
    snprintf(id, sizeof id, "v%d-%d", getpid(), i);
    zova_vector_put_request p = {.db = db, .collection_name = "c", .vector_id = id,
                                 .values = {.element_type = ZOVA_VECTOR_ELEMENT_TYPE_F32, .f32_values = v, .values_len = 4}};
    zova_status st = zova_vector_put(&p);
    if (st != ZOVA_OK && i == 0) report("vector_put", st, 0, db);
  }
  if (meta) {
    e.sql = "update _zova_meta set value = 'cwal-2-repl' where key = 'commit_protocol'";
    zova_status st = zova_database_exec(&e);
    report("set_meta", st, 0, db);
  }
}

int main(int argc, char **argv) {
  if (argc < 3) { fprintf(stderr, "usage: e1 <op> <path> [arg]\n"); return 2; }
  const char *op = argv[1], *path = argv[2];
  zova_message m = {0};
  zova_database *db = 0;
  zova_status st;
  if (!strcmp(op, "mkset")) {
    /* path is the main file; argv[3] the vector store file. */
    zova_database_create_options_request c = {.path = path, .out_db = &db, .out_error_message = &m};
    st = zova_database_create_with_options(&c);
    report("create", st, &m, 0);
    if (st) return 1;
    zova_database_create_store_request cs = {.path = argv[3], .member = ZOVA_PROGRESS_MEMBER_VECTOR_STORE};
    report("create_store", zova_database_create_store(&cs), 0, 0);
    zova_database_bind_store_request b = {.db = db, .member = ZOVA_PROGRESS_MEMBER_VECTOR_STORE, .path = argv[3]};
    report("bind", zova_database_bind_store(&b), 0, db);
    zova_vector_collection_create_request vc = {.db = db, .name = "c",
      .options = {.dimensions = 4, .metric = ZOVA_VECTOR_METRIC_L2, .element_type = ZOVA_VECTOR_ELEMENT_TYPE_F32}};
    report("collection", zova_vector_collection_create(&vc), 0, db);
    write_some(db, 20, 0);
    report("close", zova_database_close(db), 0, 0);
    return 0;
  }
  if (!strcmp(op, "dirty") || !strcmp(op, "dirtymeta") || !strcmp(op, "hold")) {
    st = open_rw(path, &db, &m);
    report("open", st, &m, 0);
    if (st) return 1;
    write_some(db, 10, !strcmp(op, "dirtymeta"));
    if (!strcmp(op, "hold")) {
      printf("ready\n");
      fflush(stdout);
      char buf[16];
      while (read(0, buf, sizeof buf) > 0) {}
    }
    _exit(0); /* no close: WAL frames, -shm and sidecars stay as after a crash */
  }
  if (!strcmp(op, "open")) {
    st = open_rw(path, &db, &m);
  } else if (!strcmp(op, "open_ro")) {
    zova_database_open_options_request r = {.path = path, .flags = ZOVA_OPEN_READ_ONLY, .out_db = &db, .out_error_message = &m};
    st = zova_database_open_with_options(&r);
  } else if (!strcmp(op, "open_ext")) {
    zova_database_open_extensions_request r = {.path = path, .out_db = &db, .out_error_message = &m};
    st = zova_database_open_with_extensions(&r);
  } else if (!strcmp(op, "pool") || !strcmp(op, "pool_ro")) {
    zova_pool *pool = 0;
    zova_pool_open_request r = {.path = path, .flags = strcmp(op, "pool") ? ZOVA_OPEN_READ_ONLY : 0, .out_pool = &pool, .out_error_message = &m};
    st = zova_pool_open(&r);
    report(op, st, &m, 0);
    if (st == ZOVA_OK) zova_pool_close(pool);
    return 0;
  } else if (!strcmp(op, "bindinto")) {
    /* path: a new main to create; argv[3]: the store file to bind. */
    zova_database_create_options_request c = {.path = path, .out_db = &db, .out_error_message = &m};
    st = zova_database_create_with_options(&c);
    if (st) { report("bindinto-create", st, &m, 0); return 1; }
    zova_database_bind_store_request b = {.db = db, .member = ZOVA_PROGRESS_MEMBER_VECTOR_STORE, .path = argv[3]};
    st = zova_database_bind_store(&b);
    report(op, st, 0, db);
    zova_database_close(db);
    return 0;
  } else if (!strcmp(op, "backup") || !strcmp(op, "compact")) {
    st = open_rw(path, &db, &m);
    if (st == ZOVA_OK) {
      if (!strcmp(op, "backup")) {
        zova_database_backup_request r = {.db = db, .destination_path = argv[3]};
        st = zova_database_backup(&r);
      } else {
        zova_database_compact_request r = {.db = db, .destination_path = argv[3]};
        st = zova_database_compact(&r);
      }
      report(op, st, 0, db);
      zova_database_close(db);
      return 0;
    }
  } else {
    fprintf(stderr, "unknown op %s\n", op);
    return 2;
  }
  report(op, st, &m, db);
  if (st == ZOVA_OK) {
    zova_database_exec_request e = {.db = db, .sql = "select count(*) from t"};
    report("read", zova_database_exec(&e), 0, db);
    zova_database_close(db);
  }
  return 0;
}
