/*
** zova_rollback (src/zova_sqlite.c, #837): the ROLLBACK that Zova's cleanup
** uses. Every case runs twice, once with the SQL statement and once with the
** function, and both must leave the same behind: S4 item 25 in
** src/zova_sqlite_inventory.md. With -Dsqlite-invariants, SQLite's own
** assertions check the statement counts.
**
**   same      what the transaction held (rows, a savepoint, a deferred
**             constraint, TEMP rows, a new table, full-text and r-tree rows),
**             with 0, 1 and 2 open queries: the queries end on their snapshot
**             while another connection writes and checkpoints
**   writer    an open INSERT ... RETURNING ends with SQLITE_ABORT_ROLLBACK
**   refused   no transaction, a commit hook, an SQL function, a trigger
**   hook      a rollback hook that calls back in while memory runs out
**   interrupt ROLLBACK fails while a query is open; the function does not
**   memory    each allocation fails once, and all of them from each one on:
**             the transaction is always gone and the connection usable
**   reads     zova_end_reads (#871): the read that SQLite keeps after a
**             failure rolled back an r-tree write ends, also with every
**             allocation failing, and the error before it stays readable;
**             a transaction, a query or a blob handle keeps its read
**   schemas   a schema change fails beside an open statement (#924, S4 item
**             35): the connection goes on at once, and the statement too. What
**             points into the parsed schema keeps it until it ends. Also after
**             each allocation of the next read has failed. The sanitizer build
**             shows that nothing uses freed memory
*/
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <process.h>
#define zova_getpid _getpid
#else
#include <unistd.h>
#define zova_getpid getpid
#endif

/* As in the build: declares sqlite3_preupdate_hook. */
#ifndef SQLITE_ENABLE_PREUPDATE_HOOK
#define SQLITE_ENABLE_PREUPDATE_HOOK 1
#endif
#include "sqlite3.h"
#include "zova_sqlite.h"

#define ROWS 400

static int g_fail = 0;
static char g_case[200];
static char g_path[600];

#define CHECK(c, ...)                                                          \
  do {                                                                         \
    if (!(c)) {                                                                \
      printf("  FAIL %s: ", g_case);                                           \
      printf(__VA_ARGS__);                                                     \
      printf("\n");                                                            \
      g_fail++;                                                                \
    }                                                                          \
  } while (0)

/* ---- allocations that fail ---------------------------------------------- */
static sqlite3_mem_methods g_mem;
static long g_count = 0;  /* allocations since `arm` */
static long g_at = 0;     /* the one that fails; 0 for none */
static int g_all = 0;     /* and every later one */

static int refuse(void) {
  g_count++;
  return g_at && (g_count == g_at || (g_all && g_count > g_at));
}
static void *memMalloc(int n) { return refuse() ? 0 : g_mem.xMalloc(n); }
static void *memRealloc(void *p, int n) { return refuse() ? 0 : g_mem.xRealloc(p, n); }
static void arm(long at, int all) { g_count = 0; g_at = at; g_all = all; }

/* ---- helpers ------------------------------------------------------------ */
static void die(sqlite3 *db, const char *what) {
  fprintf(stderr, "FATAL %s: %s: %s\n", g_case, what, db ? sqlite3_errmsg(db) : "");
  exit(2);
}
static int exrc(sqlite3 *db, const char *sql) { return sqlite3_exec(db, sql, 0, 0, 0); }
static void ex(sqlite3 *db, const char *sql) { if (exrc(db, sql)) die(db, sql); }
static long long q1(sqlite3 *db, const char *sql) {
  sqlite3_stmt *s;
  long long v;
  if (sqlite3_prepare_v2(db, sql, -1, &s, 0) || sqlite3_step(s) != SQLITE_ROW) die(db, sql);
  v = sqlite3_column_int64(s, 0);
  sqlite3_finalize(s);
  return v;
}
static void rmdb(void) {
  static const char *const ends[] = {"", "-wal", "-shm", "-journal"};
  char p[640];
  for (int i = 0; i < 4; i++) {
    snprintf(p, sizeof p, "%s%s", g_path, ends[i]);
    remove(p);
  }
}
static sqlite3 *openDb(void) {
  sqlite3 *db;
  if (sqlite3_open(g_path, &db)) die(db, "open");
  ex(db, "PRAGMA journal_mode=wal; PRAGMA synchronous=off; PRAGMA foreign_keys=on; PRAGMA wal_autocheckpoint=0;");
  return db;
}
static void schema(sqlite3 *db) {
  ex(db,
     "CREATE TABLE q(id INTEGER PRIMARY KEY, x TEXT);"
     "CREATE INDEX qx ON q(x);"
     "CREATE TABLE t(id INTEGER PRIMARY KEY, x TEXT);"
     "CREATE TABLE parent(id INTEGER PRIMARY KEY);"
     "CREATE TABLE child(p REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED);"
     "CREATE VIRTUAL TABLE f USING fts5(body);"
     "CREATE VIRTUAL TABLE r USING rtree(id, x0, x1);"
     "INSERT INTO f VALUES('one');"
     "INSERT INTO r VALUES(1, 0, 1);"
     "WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<400)"
     " INSERT INTO q SELECT i, printf('%0200d', i) FROM n;");
}

static int g_rollbacks;
static void onRollback(void *p) { (void)p; g_rollbacks++; }

static int byStatement(sqlite3 *db) { return exrc(db, "ROLLBACK"); }

typedef struct Work {
  const char *name;
  const char *sql;
} Work;
static const Work g_work[] = {
    {"rows", "BEGIN; INSERT INTO t VALUES(1, 'a'); UPDATE q SET x='changed';"},
    {"savepoint", "SAVEPOINT a; INSERT INTO t VALUES(1, 'a'); SAVEPOINT b; UPDATE q SET x='changed';"},
    {"constraint", "BEGIN; INSERT INTO child VALUES(7); INSERT INTO t VALUES(1, 'a');"},
    {"temp", "CREATE TEMP TABLE IF NOT EXISTS m(x); BEGIN; INSERT INTO temp.m VALUES(1); INSERT INTO t VALUES(1, 'a');"},
    {"schema", "BEGIN; CREATE TABLE extra(x); INSERT INTO extra VALUES(1); INSERT INTO t VALUES(1, 'a');"},
    {"virtual", "BEGIN; INSERT INTO f VALUES('two'); INSERT INTO r VALUES(2, 0, 1); INSERT INTO t VALUES(1, 'a');"},
    {"nothing", "BEGIN;"},
};
#define WORKS ((int)(sizeof g_work / sizeof g_work[0]))

/* What a query over all rows of `q` returns: its count, or the error it ends
** with. `started` rows were read before. */
static int finish(sqlite3_stmt *s, int started) {
  int rc;
  while ((rc = sqlite3_step(s)) == SQLITE_ROW) {
    const char *x = (const char *)sqlite3_column_text(s, 1);
    started++;
    if (!x || strlen(x) != 200) return -1; /* not its snapshot */
  }
  return rc == SQLITE_DONE ? started : -rc;
}

typedef struct After {
  int rc, autocommit, rollbacks, query[2], temp, reader, checkpoint[2], full, extra;
} After;

/* One transaction, `queries` open queries over many pages, and its rollback.
** `other` writes and checkpoints before the queries go on. */
static After once(const Work *w, int queries, int (*rollback)(sqlite3 *)) {
  After a;
  sqlite3 *db, *other;
  sqlite3_stmt *s[2] = {0, 0};
  memset(&a, 0, sizeof a);
  rmdb();
  db = openDb();
  schema(db);
  other = openDb();
  sqlite3_rollback_hook(db, onRollback, 0);
  ex(other, "PRAGMA wal_checkpoint(TRUNCATE)");
  for (int i = 0; i < queries; i++) {
    /* The first by the table, the second by the index. */
    if (sqlite3_prepare_v2(db, i ? "SELECT id, x FROM q ORDER BY x" : "SELECT id, x FROM q ORDER BY id", -1, &s[i], 0)) die(db, "query");
    for (int k = 0; k < 10; k++)
      if (sqlite3_step(s[i]) != SQLITE_ROW) die(db, "query step");
  }
  ex(db, w->sql);
  g_rollbacks = 0;
  a.rc = rollback(db);
  a.autocommit = sqlite3_get_autocommit(db);
  a.rollbacks = g_rollbacks;
  a.reader = sqlite3_txn_state(db, "main");
  ex(other, "UPDATE q SET x=printf('%0201d', id)");
  sqlite3_wal_checkpoint_v2(other, 0, SQLITE_CHECKPOINT_TRUNCATE, &a.checkpoint[0], &a.checkpoint[1]);
  for (int i = 0; i < queries; i++) {
    a.query[i] = finish(s[i], 10);
    sqlite3_finalize(s[i]);
  }
  ex(other, "UPDATE q SET x=printf('%0200d', id)");
  /* The connection is outside a transaction and usable. */
  a.temp = exrc(db, "SELECT * FROM temp.m") ? -1 : (int)q1(db, "SELECT count(*) FROM temp.m");
  a.extra = exrc(db, "SELECT * FROM extra");
  a.full = (int)q1(db, "SELECT count(*) FROM f") * 10 + (int)q1(db, "SELECT count(*) FROM r");
  CHECK(exrc(db, "RELEASE a") == SQLITE_ERROR, "a savepoint is left");
  CHECK(q1(db, "SELECT count(*) FROM t") == 0, "a row is left");
  CHECK(exrc(db, "INSERT INTO t VALUES(1, 'b')") == SQLITE_OK, "the next write fails: %s", sqlite3_errmsg(db));
  CHECK(q1(other, "SELECT count(*) FROM t") == 1, "the next write is not saved");
  CHECK(exrc(db, "BEGIN; DELETE FROM t; COMMIT") == SQLITE_OK, "the next transaction fails: %s", sqlite3_errmsg(db));
  CHECK(q1(other, "SELECT count(*) FROM t") == 0, "the next commit is not saved");
  CHECK(q1(db, "SELECT count(*) FROM pragma_integrity_check WHERE integrity_check='ok'") == 1, "integrity");
  sqlite3_close(db);
  sqlite3_close(other);
  return a;
}

static void same(void) {
  for (int w = 0; w < WORKS; w++)
    for (int queries = 0; queries <= 2; queries++) {
      After a, b;
      snprintf(g_case, sizeof g_case, "same: %s, %d open queries", g_work[w].name, queries);
      a = once(&g_work[w], queries, byStatement);
      b = once(&g_work[w], queries, zova_rollback);
      CHECK(a.rc == 0 && b.rc == 0, "results %d and %d", a.rc, b.rc);
      CHECK(!memcmp(&a, &b, sizeof a),
            "ROLLBACK: autocommit %d, hook %d, read %d, queries %d %d, checkpoint %d %d, temp %d, full %d, extra %d; "
            "the function: autocommit %d, hook %d, read %d, queries %d %d, checkpoint %d %d, temp %d, full %d, extra %d",
            a.autocommit, a.rollbacks, a.reader, a.query[0], a.query[1], a.checkpoint[0], a.checkpoint[1], a.temp, a.full, a.extra,
            b.autocommit, b.rollbacks, b.reader, b.query[0], b.query[1], b.checkpoint[0], b.checkpoint[1], b.temp, b.full, b.extra);
      CHECK(b.autocommit == 1 && b.rollbacks == 1, "autocommit %d, rollback hook called %d times", b.autocommit, b.rollbacks);
      /* A new table drops the schema, which ends the open queries. */
      if (strcmp(g_work[w].name, "schema"))
        for (int i = 0; i < queries; i++) CHECK(b.query[i] == ROWS, "open query %d ends with %d", i, b.query[i]);
    }
}

static void writer(void) {
  int (*const by[2])(sqlite3 *) = {byStatement, zova_rollback};
  for (int i = 0; i < 2; i++) {
    sqlite3 *db;
    sqlite3_stmt *s;
    snprintf(g_case, sizeof g_case, "writer: %s", i ? "the function" : "ROLLBACK");
    rmdb();
    db = openDb();
    schema(db);
    ex(db, "BEGIN");
    if (sqlite3_prepare_v2(db, "INSERT INTO t VALUES(1,'a'),(2,'b') RETURNING id", -1, &s, 0) || sqlite3_step(s) != SQLITE_ROW) die(db, "returning");
    CHECK(by[i](db) == SQLITE_OK, "the rollback fails");
    CHECK(sqlite3_get_autocommit(db) == 1, "still in a transaction");
    CHECK(sqlite3_step(s) != SQLITE_DONE || q1(db, "SELECT count(*) FROM t") == 0, "the write went on");
    sqlite3_finalize(s);
    CHECK(q1(db, "SELECT count(*) FROM t") == 0, "rows are left");
    ex(db, "INSERT INTO t VALUES(3,'c')");
    sqlite3_close(db);
    db = openDb();
    CHECK(q1(db, "SELECT count(*) FROM t") == 1, "the next write is not saved");
    sqlite3_close(db);
  }
}

static int g_inside;
static void sqlRollback(sqlite3_context *c, int n, sqlite3_value **v) {
  (void)n; (void)v;
  g_inside = zova_rollback(sqlite3_context_db_handle(c));
  sqlite3_result_int(c, 0);
}
static int onCommit(void *p) { g_inside = zova_rollback((sqlite3 *)p); return 0; }

static void refused(void) {
  sqlite3 *db;
  sqlite3_stmt *s;
  snprintf(g_case, sizeof g_case, "refused");
  rmdb();
  db = openDb();
  schema(db);
  sqlite3_create_function(db, "undo", 0, SQLITE_UTF8, 0, sqlRollback, 0, 0);
  CHECK(zova_rollback(db) == SQLITE_ERROR, "accepted without a transaction");

  ex(db, "BEGIN; INSERT INTO t VALUES(1,'a'); SELECT undo();");
  CHECK(g_inside == SQLITE_MISUSE, "an SQL function gets %d", g_inside);
  CHECK(!sqlite3_get_autocommit(db), "an SQL function ended the transaction");
  ex(db, "CREATE TEMP TRIGGER g AFTER INSERT ON main.t BEGIN SELECT undo(); END");
  g_inside = -1;
  ex(db, "INSERT INTO t VALUES(2,'b')");
  CHECK(g_inside == SQLITE_MISUSE, "a trigger gets %d", g_inside);
  ex(db, "DROP TRIGGER temp.g; COMMIT");
  CHECK(q1(db, "SELECT count(*) FROM t") == 2, "a refused call changed something");

  sqlite3_commit_hook(db, onCommit, db);
  g_inside = -1;
  ex(db, "BEGIN; INSERT INTO t VALUES(3,'c'); COMMIT");
  CHECK(g_inside == SQLITE_MISUSE, "COMMIT's hook gets %d", g_inside);
  /* A commit that ends a statement in sqlite3_reset: none is being stepped. */
  if (sqlite3_prepare_v2(db, "INSERT INTO t VALUES(4,'d'),(5,'e') RETURNING id", -1, &s, 0) || sqlite3_step(s) != SQLITE_ROW) die(db, "returning");
  g_inside = -1;
  sqlite3_finalize(s);
  CHECK(g_inside == SQLITE_ERROR, "a reset's commit hook gets %d", g_inside);
  sqlite3_commit_hook(db, 0, 0);
  CHECK(q1(db, "SELECT count(*) FROM t") == 5, "a refused call changed a commit");

  /* The error of the call before stays readable. */
  ex(db, "BEGIN");
  CHECK(exrc(db, "SELECT nothing") == SQLITE_ERROR, "no error");
  CHECK(zova_rollback(db) == SQLITE_OK, "the rollback fails");
  CHECK(strstr(sqlite3_errmsg(db), "nothing") != 0, "the message is now '%s'", sqlite3_errmsg(db));
  sqlite3_close(db);
}

/* A rollback hook, or a virtual table's xRollback, that calls back in while
** memory runs out. */
static int g_hooks;
static int g_prepared;
static void hookCallsBack(void *p) {
  sqlite3 *db = (sqlite3 *)p;
  sqlite3_stmt *s = 0;
  if (g_hooks++) return;
  g_inside = zova_rollback(db);
  arm(1, 1);
  g_prepared = sqlite3_prepare_v2(db, "SELECT x FROM q", -1, &s, 0);
  arm(0, 0);
  sqlite3_finalize(s);
}
static void hook(void) {
  sqlite3 *db;
  int rc;
  snprintf(g_case, sizeof g_case, "hook");
  rmdb();
  db = openDb();
  schema(db);
  sqlite3_rollback_hook(db, hookCallsBack, db);
  ex(db, "BEGIN; INSERT INTO t VALUES(1,'a')");
  CHECK(zova_rollback(db) == SQLITE_OK, "the rollback fails");
  CHECK(g_hooks == 1 && g_inside == SQLITE_MISUSE, "called %d times, a rollback in it gets %d", g_hooks, g_inside);
  CHECK(g_prepared == SQLITE_NOMEM, "the hook's allocation did not fail: %d", g_prepared);
  CHECK(!sqlite3_is_interrupted(db), "the connection stays interrupted");
  rc = exrc(db, "INSERT INTO t VALUES(2,'b')");
  CHECK(rc == SQLITE_OK, "the next write fails with %d", rc);
  CHECK(q1(db, "SELECT count(*) FROM t") == 1, "wrong rows");
  sqlite3_close(db);
}

static void interrupted(void) {
  sqlite3 *db;
  sqlite3_stmt *s;
  snprintf(g_case, sizeof g_case, "interrupt");
  rmdb();
  db = openDb();
  schema(db);
  if (sqlite3_prepare_v2(db, "SELECT id, x FROM q ORDER BY id", -1, &s, 0) || sqlite3_step(s) != SQLITE_ROW) die(db, "query");
  ex(db, "BEGIN; INSERT INTO t VALUES(1,'a')");
  sqlite3_interrupt(db);
  CHECK(byStatement(db) == SQLITE_INTERRUPT && !sqlite3_get_autocommit(db), "ROLLBACK is not interrupted, so this case shows nothing");
  CHECK(zova_rollback(db) == SQLITE_OK && sqlite3_get_autocommit(db), "the function is interrupted");
  CHECK(sqlite3_is_interrupted(db), "the application's interrupt is gone");
  CHECK(sqlite3_step(s) == SQLITE_INTERRUPT, "the open query was not interrupted");
  sqlite3_finalize(s);
  ex(db, "INSERT INTO t VALUES(2,'b')");
  sqlite3_close(db);
  db = openDb();
  CHECK(q1(db, "SELECT count(*) FROM t WHERE id=2") == 1 && q1(db, "SELECT count(*) FROM t") == 1, "the next write is not saved alone");
  sqlite3_close(db);
}

/* The rollback itself with allocation `at` failing. Returns how many the
** rollback made. */
static long memoryOnce(const Work *w, int queries, long at, int all) {
  sqlite3 *db, *other;
  sqlite3_stmt *s[2] = {0, 0};
  long made;
  int rc;
  rmdb();
  db = openDb();
  schema(db);
  other = openDb();
  sqlite3_rollback_hook(db, onRollback, 0);
  for (int i = 0; i < queries; i++) {
    if (sqlite3_prepare_v2(db, i ? "SELECT id, x FROM q ORDER BY x" : "SELECT id, x FROM q ORDER BY id", -1, &s[i], 0) || sqlite3_step(s[i]) != SQLITE_ROW) die(db, "query");
  }
  ex(db, w->sql);
  g_rollbacks = 0;
  arm(at, all);
  rc = zova_rollback(db);
  made = g_count;
  arm(0, 0);
  CHECK(rc == SQLITE_OK && sqlite3_get_autocommit(db) == 1, "returns %d, autocommit %d", rc, sqlite3_get_autocommit(db));
  CHECK(g_rollbacks == 1, "rollback hook called %d times", g_rollbacks);
  CHECK(!sqlite3_is_interrupted(db), "the connection stays interrupted");
  for (int i = 0; i < queries; i++) {
    int n = finish(s[i], 1);
    /* A query whose place could not be kept ends with an error, never with
    ** too few rows. */
    CHECK(n == ROWS || (at && n < -1) || !strcmp(w->name, "schema"), "open query %d ends with %d", i, n);
    sqlite3_finalize(s[i]);
  }
  rc = exrc(db, "INSERT INTO t VALUES(9,'z')");
  CHECK(rc == SQLITE_OK, "the next write fails: %s", sqlite3_errmsg(db));
  CHECK(q1(other, "SELECT count(*) FROM t") == 1, "the other connection sees %lld rows", q1(other, "SELECT count(*) FROM t"));
  CHECK(q1(other, "SELECT count(*) FROM pragma_integrity_check WHERE integrity_check='ok'") == 1, "integrity");
  sqlite3_close(db);
  sqlite3_close(other);
  return made;
}

static void memory(void) {
  long total = 0;
  for (int w = 0; w < WORKS; w++)
    for (int queries = 0; queries <= 2; queries++) {
      long made;
      snprintf(g_case, sizeof g_case, "memory: %s, %d open queries", g_work[w].name, queries);
      made = memoryOnce(&g_work[w], queries, 0, 0);
      for (int all = 0; all < 2; all++)
        for (long at = 1; at <= made; at++) {
          snprintf(g_case, sizeof g_case, "memory: %s, %d open queries, allocation %ld of %ld%s", g_work[w].name, queries, at, made, all ? " and later" : "");
          memoryOnce(&g_work[w], queries, at, all);
          total++;
        }
    }
  printf("  %ld failed allocations\n", total);
  snprintf(g_case, sizeof g_case, "memory");
  CHECK(total > 0, "a rollback made no allocation, so nothing was tested");
}

static void reads(void) {
  static const char *const fail[] = {
      "BEGIN; INSERT INTO r VALUES(2, 0, 1); INSERT INTO t VALUES(5,'a'); INSERT OR ROLLBACK INTO t VALUES(5,'b')",
      "INSERT INTO r VALUES(2, 0, 1), (2, 0, 1)",
  };
  for (int i = 0; i < 2; i++) {
    sqlite3 *db, *other;
    sqlite3_stmt *s;
    sqlite3_blob *b;
    snprintf(g_case, sizeof g_case, "reads: way %d", i);
    rmdb();
    db = openDb();
    schema(db);
    other = openDb();
    CHECK(exrc(db, fail[i]) == SQLITE_CONSTRAINT && sqlite3_get_autocommit(db), "it does not fail");
    CHECK(sqlite3_txn_state(db, 0) == SQLITE_TXN_READ, "SQLite keeps no read, so this case shows nothing");
    arm(1, 1);
    zova_end_reads(db);
    CHECK(g_count == 0, "%ld allocations", g_count);
    arm(0, 0);
    CHECK(sqlite3_txn_state(db, 0) == SQLITE_TXN_NONE, "the read is still open");
    CHECK(sqlite3_errcode(db) == SQLITE_CONSTRAINT, "the error is now %d", sqlite3_errcode(db));
    ex(other, "INSERT INTO t VALUES(9,'z')");
    CHECK(q1(db, "SELECT count(*) FROM t") == 1, "the next query reads old rows");
    zova_end_reads(db); /* nothing to do */

    ex(db, "BEGIN; INSERT INTO t VALUES(10,'y')");
    zova_end_reads(db);
    CHECK(sqlite3_txn_state(db, 0) == SQLITE_TXN_WRITE, "it ended a transaction");
    ex(db, "ROLLBACK; BEGIN; SELECT count(*) FROM t");
    zova_end_reads(db);
    CHECK(sqlite3_txn_state(db, 0) == SQLITE_TXN_READ, "it ended a transaction's read");
    ex(db, "COMMIT");

    if (sqlite3_prepare_v2(db, "SELECT id, x FROM q ORDER BY id", -1, &s, 0) || sqlite3_step(s) != SQLITE_ROW) die(db, "query");
    exrc(db, fail[i]);
    zova_end_reads(db);
    ex(other, "UPDATE q SET x='changed'");
    CHECK(finish(s, 1) == ROWS, "the open query lost its snapshot");
    sqlite3_finalize(s);
    CHECK(sqlite3_txn_state(db, 0) == SQLITE_TXN_NONE, "the query's end leaves a read");

    if (sqlite3_blob_open(db, "main", "q", "x", 1, 0, &b)) die(db, "blob");
    zova_end_reads(db);
    CHECK(sqlite3_txn_state(db, 0) == SQLITE_TXN_READ, "it ended a blob handle's read");
    sqlite3_blob_close(b);
    CHECK(q1(other, "SELECT count(*) FROM pragma_integrity_check WHERE integrity_check='ok'") == 1, "integrity");
    sqlite3_close(db);
    sqlite3_close(other);
  }
}

/* ---- a schema change that fails beside an open statement (#924) --------- */
static int zex(sqlite3 *db, const char *sql) { return zova_exec(db, sql); }
static long long zq1(sqlite3 *db, const char *sql) {
  sqlite3_stmt *s = 0;
  long long v = -1;
  if (zova_prepare(db, sql, -1, 0, &s, 0) == SQLITE_OK && zova_step(s, 0) == SQLITE_ROW) v = sqlite3_column_int64(s, 0);
  sqlite3_finalize(s);
  return v;
}
static const char *const g_undone[] = {
    "ALTER TABLE t ADD COLUMN undone CHECK (undone > 5) DEFAULT 1",
    "CREATE VIRTUAL TABLE undone USING fts5(x, y = z)",
    "CREATE VIRTUAL TABLE undone USING rtree(x)",
    "CREATE UNIQUE INDEX undone ON t(x)",
    "ALTER TABLE t DROP COLUMN x",
    "SAVEPOINT s; CREATE TABLE undone(x); INSERT INTO undone VALUES(1); ROLLBACK TO s; RELEASE s",
    "SAVEPOINT s; ALTER TABLE t ADD COLUMN undone; ROLLBACK TO s; RELEASE s",
};
#define UNDONE ((int)(sizeof g_undone / sizeof g_undone[0]))

static void onPreUpdate(void *p, sqlite3 *db, int op, const char *zDb, const char *zName, sqlite3_int64 a, sqlite3_int64 b) {
  (void)db; (void)op; (void)zDb; (void)a; (void)b;
  *(size_t *)p += strlen(zName); /* reads the table's name */
}
/* A write calls it: a schema change fails, and the next read works. */
static int g_inner;
static void changesSchema(sqlite3_context *ctx, int argc, sqlite3_value **argv) {
  sqlite3 *db = sqlite3_context_db_handle(ctx);
  (void)argc;
  CHECK(zex(db, g_undone[sqlite3_value_int(argv[0])]) != SQLITE_OK, "the schema change does not fail");
  g_inner = (int)zq1(db, "SELECT count(*) FROM t WHERE id<3");
  sqlite3_result_int(ctx, 1);
}
/* The connection works, and has no trace of the schema change. */
static void schemaWorks(sqlite3 *db) {
  char sql[200];
  static int id = 1000;
  CHECK(zq1(db, "SELECT count(*) FROM t WHERE id<3") == 2, "a read: %s", sqlite3_errmsg(db));
  CHECK(zq1(db, "SELECT count(undone) FROM t") == -1, "the undone column is there");
  snprintf(sql, sizeof sql, "INSERT INTO t VALUES(%d, 'same'); UPDATE t SET x='same' WHERE id=%d", id, id);
  id++;
  CHECK(zex(db, sql) == SQLITE_OK, "a write: %s", sqlite3_errmsg(db));
  /* It stays: a table cannot be dropped beside an open statement. */
  snprintf(sql, sizeof sql, "CREATE TABLE later%d(y); INSERT INTO later%d VALUES(1); ALTER TABLE t RENAME TO tt; ALTER TABLE tt RENAME TO t", id, id);
  CHECK(zex(db, sql) == SQLITE_OK, "a schema change: %s", sqlite3_errmsg(db));
}

static void schemasOnce(int file, int txn, int undone, int way, long at) {
  static const struct { const char *name; const char *sql; int waits; } ways[] = {
      {"query", "SELECT id, x FROM q ORDER BY id", 0},
      {"sorted", "SELECT x FROM q ORDER BY x || 'a'", 0},
      {"changed table", "SELECT id, x FROM t", 0},
      {"join", "SELECT q.id, t.x FROM q LEFT JOIN t ON t.id=q.id", 0},
      {"insert", "INSERT INTO q(x) VALUES('n'), ('m') RETURNING id, x", 0},
      {"update", "UPDATE q SET x=x||'u' RETURNING id", 0},
      {"delete", "DELETE FROM q WHERE id>1 RETURNING x", 0},
      {"full text", "SELECT * FROM f WHERE f MATCH 'one OR two'", 0},
      {"r-tree", "SELECT * FROM r", 0},
      {"columns", "SELECT * FROM pragma_table_info('t')", 0},
      {"check", "PRAGMA integrity_check(5)", 0},
      {"explain query", "EXPLAIN SELECT * FROM q JOIN t USING(id)", 0},
      {"explain write", "EXPLAIN INSERT INTO t(x) SELECT x FROM q", 1},
      {"explain delete", "EXPLAIN DELETE FROM t WHERE x>'a'", 1},
      {"blob for writing", 0, 1},
      {"blob for reading", 0, 0},
  };
  sqlite3 *db;
  sqlite3_stmt *s = 0;
  sqlite3_blob *b = 0;
  size_t names = 0;
  int rc;
  long long n;
  /* ROLLBACK TO ends the open queries when it undoes a schema change. */
  const int ended = undone >= 5 ? SQLITE_ABORT : SQLITE_DONE;
  /* ALTER TABLE clears the schema itself, whatever points into it. */
  if (ways[way].waits && strstr(g_undone[undone], "ALTER")) return;
  snprintf(g_case, sizeof g_case, "schemas: %s, %s, %s, %.60s, allocation %ld", file ? "file" : "memory", txn ? "transaction" : "alone", ways[way].name, g_undone[undone], at);
  if (file) {
    rmdb();
    db = openDb();
  } else if (sqlite3_open(":memory:", &db)) die(db, "open");
  ex(db,
     "CREATE TABLE q(id INTEGER PRIMARY KEY, x TEXT); INSERT INTO q VALUES(1, 'a'), (2, 'b'), (3, 'c'), (4, 'd');"
     "CREATE INDEX qx ON q(x);"
     "CREATE TABLE t(id INTEGER PRIMARY KEY, x TEXT);"
     "CREATE VIRTUAL TABLE f USING fts5(body); INSERT INTO f VALUES('one');"
     "CREATE VIRTUAL TABLE r USING rtree(id, x0, x1); INSERT INTO r VALUES(1, 0, 1);"
     "CREATE TABLE big(x); INSERT INTO big VALUES('bytes'); INSERT INTO f VALUES('two'); INSERT INTO r VALUES(2, 0, 1), (3, 0, 1); INSERT INTO t VALUES(1, 'same'), (2, 'same')");
  sqlite3_preupdate_hook(db, onPreUpdate, &names);
  if (txn && zex(db, "BEGIN; INSERT INTO t VALUES(3, 'same')")) die(db, "begin");
  if (ways[way].sql) {
    if (zova_prepare(db, ways[way].sql, -1, 0, &s, 0) || zova_step(s, 0) != SQLITE_ROW) die(db, ways[way].sql);
  } else if (sqlite3_blob_open(db, "main", "big", "x", 1, strstr(ways[way].name, "writing") != 0, &b)) die(db, "blob");
  for (int i = 0; i < 2; i++) zex(db, g_undone[undone]);
  if (at) {
    arm(at, 0);
    zq1(db, "SELECT count(*) FROM t");
    arm(0, 0);
  }
  n = zq1(db, "SELECT count(*) FROM t WHERE id<3");
  if (!ways[way].waits) {
    /* Low memory can roll back; then a write ends. */
    CHECK(n == 2, "the next read: %lld, %s", n, sqlite3_errmsg(db));
    if (!at) schemaWorks(db);
  } else CHECK(n == 2 || n == -1, "the next read: %lld", n);
  if (b) {
    char byte = 'z';
    rc = strstr(ways[way].name, "writing") ? sqlite3_blob_write(b, &byte, 1, 0) : sqlite3_blob_read(b, &byte, 1, 0);
    CHECK(rc == SQLITE_OK || rc == ended, "the blob handle: %d", rc);
    sqlite3_blob_close(b);
  } else {
    do {
      for (int i = 0; i < sqlite3_column_count(s); i++) sqlite3_column_text(s, i);
    } while ((rc = zova_step(s, 0)) == SQLITE_ROW);
    if (!at) CHECK(rc == SQLITE_DONE || rc == ended, "the open statement ends with %d: %s", rc, sqlite3_errmsg(db));
    sqlite3_finalize(s);
  }
  schemaWorks(db);
  if (!sqlite3_get_autocommit(db)) CHECK(zex(db, "COMMIT") == SQLITE_OK, "commit: %s", sqlite3_errmsg(db));
  CHECK(zq1(db, "SELECT count(*) FROM pragma_integrity_check WHERE integrity_check='ok'") == 1, "integrity");
  CHECK(sqlite3_close(db) == SQLITE_OK, "close");
}

static void schemas(void) {
  for (int file = 0; file < 2; file++)
    for (int txn = 0; txn < 2; txn++)
      for (int undone = 0; undone < UNDONE; undone++)
        for (int way = 0; way < 16; way++) schemasOnce(file, txn, undone, way, 0);
  /* A failed read of the schema leaves a part of it. */
  for (int txn = 0; txn < 2; txn++)
    for (int undone = 5; undone < UNDONE; undone++)
      for (int way = 0; way < 16; way += 4)
        for (long at = 1; at <= 40; at++) schemasOnce(0, txn, undone, way, at);
  /* Inside a function that a statement calls, with and without the hook. */
  static const char *const calls[] = {
      "UPDATE t SET x=x||changes_schema(%d) WHERE id<3",
      "INSERT INTO t(x) SELECT changes_schema(%d) FROM t WHERE id<3",
      "DELETE FROM t WHERE id>2 AND changes_schema(%d)",
      "INSERT INTO strict_t VALUES(1, changes_schema(%d)), (2, 7)",
      "UPDATE strict_t SET n=n+changes_schema(%d)",
      "REPLACE INTO strict_t VALUES(1, changes_schema(%d)), (1, 8)",
      "SELECT changes_schema(%d) FROM t",
  };
  for (int undone = 0; undone < 5; undone++)
    for (int call = 0; call < 7; call++)
      for (int hooked = 0; hooked < 2; hooked++) {
        /* An assertion of SQLite's forbids that the function undoes something
        ** while the hook is on. The hook gets the right row all the same. */
        if (hooked && strstr(calls[call], "UPDATE strict_t") && sqlite3_compileoption_used("DEBUG")) continue;
        sqlite3 *db;
        size_t names = 0;
        char sql[200];
        int rc;
        snprintf(sql, sizeof sql, calls[call], undone);
        snprintf(g_case, sizeof g_case, "schemas: %s, hook %d, %.60s", sql, hooked, g_undone[undone]);
        if (sqlite3_open(":memory:", &db)) die(db, "open");
        schema(db);
        ex(db,
           "CREATE TABLE strict_t(k INTEGER PRIMARY KEY, n INTEGER CHECK (n > 0)) STRICT; INSERT INTO strict_t VALUES(3, 3), (4, 4);"
           "CREATE TABLE log(a, b); CREATE TRIGGER tr AFTER UPDATE ON t BEGIN INSERT INTO log VALUES(old.x, new.x); END;"
           "INSERT INTO t VALUES(1, 'same'), (2, 'same'), (3, 'more'), (4, 'more')");
        if (sqlite3_create_function_v2(db, "changes_schema", 1, SQLITE_UTF8, 0, changesSchema, 0, 0, 0)) die(db, "function");
        if (hooked) sqlite3_preupdate_hook(db, onPreUpdate, &names);
        g_inner = 0;
        rc = zex(db, sql);
        /* A write that needs the table's definition cannot go on without it. */
        CHECK(rc == SQLITE_OK || rc == SQLITE_CONSTRAINT || rc == SQLITE_ABORT || (rc == SQLITE_SCHEMA && (hooked || call > 2)), "the statement: %d %s", rc, sqlite3_errmsg(db));
        CHECK(g_inner == 2, "the read in the function: %d", g_inner);
        schemaWorks(db);
        CHECK(zq1(db, "SELECT count(*) FROM pragma_integrity_check WHERE integrity_check='ok'") == 1, "integrity");
        CHECK(sqlite3_close(db) == SQLITE_OK, "close");
      }
}

int main(int argc, char **argv) {
  sqlite3_mem_methods m;
  if (sqlite3_config(SQLITE_CONFIG_GETMALLOC, &g_mem)) return 2;
  m = g_mem;
  m.xMalloc = memMalloc;
  m.xRealloc = memRealloc;
  if (sqlite3_config(SQLITE_CONFIG_MALLOC, &m)) return 2;
  /* So that small allocations fail too. */
  if (sqlite3_config(SQLITE_CONFIG_LOOKASIDE, 0, 0)) return 2;
  snprintf(g_path, sizeof g_path, "%s/zova-rollback-%d.db", argc > 1 ? argv[1] : ".", (int)zova_getpid());
  static const struct { const char *name; void (*run)(void); } tests[] = {
      {"same", same}, {"writer", writer}, {"refused", refused}, {"hook", hook}, {"interrupt", interrupted}, {"memory", memory}, {"reads", reads}, {"schemas", schemas},
  };
  for (int i = 0; i < (int)(sizeof tests / sizeof tests[0]); i++) {
    int before = g_fail;
    printf("%s\n", tests[i].name);
    fflush(stdout);
    tests[i].run();
    printf("  %s\n", g_fail == before ? "ok" : "FAILED");
  }
  rmdb();
  printf(g_fail ? "%d failures\n" : "all passed\n", g_fail);
  return g_fail ? 1 : 0;
}
