/*
** Stage 1 experiment: online index construction by widening a partial index
** (architecture I-B, research round 3).
**
**   start : CREATE INDEX on an empty stub table, then move its sqlite_schema
**           row to the target table as `... WHERE <target> AND 0` (no scan).
**   batch : one write transaction: insert the entries of the next key range
**           through an imposter table on the index b-tree, rewrite the
**           coverage predicate to include that range, bump schema_version.
**   final : rewrite the predicate to the target definition.
**
** Unmodified SQLite: public API plus SQLITE_TESTCTRL_IMPOSTER and
** SQLITE_DBCONFIG_WRITABLE_SCHEMA (the mechanisms RBU uses).
*/
#include "sqlite3.h"
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* ------------------------------------------------------------------ util */
static double now_ms(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}
static void fatal(sqlite3 *db, const char *what) {
  fprintf(stderr, "FATAL %s: %s\n", what, db ? sqlite3_errmsg(db) : "");
  exit(2);
}
static void ex(sqlite3 *db, const char *sql) {
  char *e = 0;
  if (sqlite3_exec(db, sql, 0, 0, &e) != SQLITE_OK) {
    fprintf(stderr, "FATAL exec [%s]: %s\n", sql, e ? e : "?");
    exit(2);
  }
}
static int exs(sqlite3 *db, const char *sql) { return sqlite3_exec(db, sql, 0, 0, 0); }
static char *fmt(const char *f, ...) {
  va_list ap;
  va_start(ap, f);
  char *s = sqlite3_vmprintf(f, ap);
  va_end(ap);
  return s;
}
static sqlite3_int64 q1(sqlite3 *db, const char *sql) {
  sqlite3_stmt *s;
  if (sqlite3_prepare_v2(db, sql, -1, &s, 0) != SQLITE_OK) fatal(db, sql);
  sqlite3_int64 v = 0;
  int rc = sqlite3_step(s);
  if (rc == SQLITE_ROW) v = sqlite3_column_int64(s, 0);
  else if (rc != SQLITE_DONE) fatal(db, sql);
  sqlite3_finalize(s);
  return v;
}
static char *qtext(sqlite3 *db, const char *sql) {
  sqlite3_stmt *s;
  if (sqlite3_prepare_v2(db, sql, -1, &s, 0) != SQLITE_OK) fatal(db, sql);
  char *r = 0;
  int rc = sqlite3_step(s);
  if (rc == SQLITE_ROW && sqlite3_column_type(s, 0) != SQLITE_NULL) r = sqlite3_mprintf("%s", sqlite3_column_text(s, 0));
  else if (rc != SQLITE_ROW && rc != SQLITE_DONE) fatal(db, sql);
  sqlite3_finalize(s);
  return r;
}
static sqlite3 *open_db(const char *path) {
  sqlite3 *db;
  if (sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, 0) != SQLITE_OK) fatal(db, "open");
  sqlite3_busy_timeout(db, 20000);
  ex(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON");
  return db;
}
static uint64_t rnd_r(uint64_t *s) {
  *s ^= *s << 13;
  *s ^= *s >> 7;
  *s ^= *s << 17;
  return *s;
}

/* ------------------------------------------------------------------ spec */
typedef struct Spec {
  const char *name;
  const char *tbl;
  const char *idx;
  const char *cols;      /* CREATE INDEX column list */
  const char *where;     /* target predicate or NULL */
  int unique;            /* final index is UNIQUE */
  int nkey;              /* key columns of the coverage range */
  const char *key;       /* "id" or "k1,k2" */
  const char *keydesc;   /* ORDER BY for walking the key downwards */
  const char *keyquote;  /* SQL rendering a key as a literal list */
  const char *imp_cols;  /* imposter column definitions */
  const char *imp_pk;    /* imposter PRIMARY KEY (index order) */
  const char *imp_sel;   /* index record values selected from tbl */
  const char *imp_ord;   /* ORDER BY on tbl giving index order */
  char imp_ord_sql[160];  /* "ORDER BY <imp_ord>", filled at startup */
} Spec;

static Spec specs[] = {
  {"col", "t", "ix", "a", NULL, 0, 1, "id", "id DESC", "quote(id)",
   "c0 INTEGER COLLATE BINARY, r INTEGER", "c0, r", "a, id", "a, id"},
  {"comp", "t", "ix", "b COLLATE NOCASE DESC, a", NULL, 0, 1, "id", "id DESC", "quote(id)",
   "c0 TEXT COLLATE NOCASE, c1 INTEGER COLLATE BINARY, r INTEGER", "c0 DESC, c1, r", "b, a, id",
   "b COLLATE NOCASE DESC, a, id"},
  {"expr", "t", "ix", "lower(b), a % 7, substr(b,1,2) COLLATE NOCASE", NULL, 0, 1, "id", "id DESC", "quote(id)",
   "c0 COLLATE BINARY, c1 COLLATE BINARY, c2 COLLATE NOCASE, r INTEGER", "c0, c1, c2, r",
   "lower(b), a % 7, substr(b,1,2), id", "lower(b), a % 7, substr(b,1,2) COLLATE NOCASE, id"},
  {"partial", "t", "ix", "a", "c > 0.5", 0, 1, "id", "id DESC", "quote(id)",
   "c0 INTEGER COLLATE BINARY, r INTEGER", "c0, r", "a, id", "a, id"},
  {"wr", "w", "ix", "v", NULL, 0, 2, "k1,k2", "k1 DESC, k2 DESC", "quote(k1)||','||quote(k2)",
   "c0 INTEGER COLLATE BINARY, p1 TEXT COLLATE BINARY, p2 INTEGER COLLATE BINARY", "c0, p1, p2", "v, k1, k2",
   "v, k1, k2"},
  /* unique: progressive (UNIQUE during build) uses imp_pk over key columns */
  {"uprog", "t", "ix", "u", NULL, 1, 1, "id", "id DESC", "quote(id)",
   "c0 INTEGER COLLATE BINARY, r INTEGER", "c0", "u, id", "u, id"},
  /* unique, deferred: built non-unique, validated, then declared UNIQUE */
  {"udef", "t", "ix", "u", NULL, 0, 1, "id", "id DESC", "quote(id)",
   "c0 INTEGER COLLATE BINARY, r INTEGER", "c0, r", "u, id", "u, id"},
};
static Spec *find_spec(const char *n) {
  for (size_t i = 0; i < sizeof specs / sizeof specs[0]; i++)
    if (!strcmp(specs[i].name, n)) return &specs[i];
  fprintf(stderr, "no spec %s\n", n);
  exit(2);
}

/* key expression as a row value when it has several columns */
static char *keyexpr(Spec *s) { return s->nkey > 1 ? fmt("(%s)", s->key) : fmt("%s", s->key); }
static char *coverage(Spec *s, const char *bound) {
  char *k = keyexpr(s);
  char *c = bound ? fmt("%s >= (%s)", k, bound) : fmt("0");
  sqlite3_free(k);
  if (s->where) {
    char *w = fmt("(%s) AND (%s)", s->where, c);
    sqlite3_free(c);
    return w;
  }
  return c;
}
static char *index_sql(Spec *s, int unique_now, const char *pred) {
  if (pred) return fmt("CREATE %sINDEX %s ON %s(%s) WHERE %s", unique_now ? "UNIQUE " : "", s->idx, s->tbl, s->cols, pred);
  return fmt("CREATE %sINDEX %s ON %s(%s)", unique_now ? "UNIQUE " : "", s->idx, s->tbl, s->cols);
}

/* ------------------------------------------------------------- schema ops */
static long long bumps = 0;
static void bump_cookie(sqlite3 *db) {
  sqlite3_int64 v = q1(db, "PRAGMA schema_version");
  char *sql = fmt("PRAGMA schema_version=%lld", v + 1);
  ex(db, sql);
  sqlite3_free(sql);
  bumps++;
}
static void set_index_sql(sqlite3 *db, Spec *s, const char *sql) {
  int on = 1, off = 0;
  sqlite3_db_config(db, SQLITE_DBCONFIG_WRITABLE_SCHEMA, on, 0);
  sqlite3_stmt *st;
  if (sqlite3_prepare_v2(db, "UPDATE sqlite_schema SET tbl_name=?1, sql=?2 WHERE type='index' AND name=?3", -1, &st, 0)) fatal(db, "prep schema upd");
  sqlite3_bind_text(st, 1, s->tbl, -1, SQLITE_STATIC);
  sqlite3_bind_text(st, 2, sql, -1, SQLITE_STATIC);
  sqlite3_bind_text(st, 3, s->idx, -1, SQLITE_STATIC);
  if (sqlite3_step(st) != SQLITE_DONE || sqlite3_changes(db) != 1) fatal(db, "schema upd");
  sqlite3_finalize(st);
  sqlite3_db_config(db, SQLITE_DBCONFIG_WRITABLE_SCHEMA, off, 0);
  bump_cookie(db);
}

/* Build-start: no table scan. Returns the transaction's duration (ms). */
static double ib_start(sqlite3 *db, Spec *s, int unique_during_build) {
  double t0 = now_ms();
  ex(db, "BEGIN IMMEDIATE");
  ex(db, "CREATE TABLE IF NOT EXISTS _ib_state(idx TEXT PRIMARY KEY, bound TEXT, done INT NOT NULL)");
  char *sql = fmt("CREATE TABLE _ib_stub_%s(x); CREATE INDEX %s ON _ib_stub_%s(x);", s->idx, s->idx, s->idx);
  ex(db, sql);
  sqlite3_free(sql);
  char *pred = coverage(s, NULL);
  char *isql = index_sql(s, unique_during_build, pred);
  set_index_sql(db, s, isql);
  sqlite3_free(pred);
  sqlite3_free(isql);
  sql = fmt("INSERT INTO _ib_state VALUES(%Q, NULL, 0)", s->idx);
  ex(db, sql);
  sqlite3_free(sql);
  ex(db, "COMMIT");
  double t1 = now_ms() - t0;
  sql = fmt("DROP TABLE _ib_stub_%s", s->idx);
  ex(db, sql);
  sqlite3_free(sql);
  return t1;
}

static double ph[6]; /* bound, imposter, insert, schema, commit, rows */
static long long wal_frames_written = 0, wal_last = 0;
typedef struct Spec Spec;
static double ib2_start(sqlite3 *db, Spec *s);
static double ib2_run(sqlite3 *db, int resume);
static int ib2_batch(sqlite3 *db, Spec *s, int n, double *excl_ms);
static long long ib2_chg_scanned;
static long long ib2_pos;
static int wal_count_hook(void *a, sqlite3 *db, const char *z, int n) {
  (void)a; (void)z;
  /* n = frames in the WAL after this commit; a drop means a restart */
  wal_frames_written += n >= wal_last ? n - wal_last : n;
  wal_last = n;
  if (n >= 1000) sqlite3_wal_checkpoint(db, z); /* as the default hook does */
  return SQLITE_OK;
}
/* One batch of up to n rows. Returns 1 when the build finished. */
static int ib_batch(sqlite3 *db, Spec *s, int n, int unique_during_build, double *excl_ms, int *rc_out) {
  *rc_out = SQLITE_OK;
  ex(db, "BEGIN IMMEDIATE");
  double t0 = now_ms(); /* exclusion starts once the write lock is held */
  char *sql = fmt("SELECT bound FROM _ib_state WHERE idx=%Q AND done=0", s->idx);
  char *bound = qtext(db, sql);
  sqlite3_free(sql);
  sqlite3_int64 present = q1(db, "SELECT count(*) FROM _ib_state WHERE done=0");
  if (!present) {
    ex(db, "COMMIT");
    return 1;
  }
  double p0 = now_ms();
  char *k = keyexpr(s);
  char *below = bound ? fmt("WHERE %s < (%s)", k, bound) : fmt("");
  sql = fmt("SELECT %s FROM %s %s ORDER BY %s LIMIT 1 OFFSET %d", s->keyquote, s->tbl, below, s->keydesc, n - 1);
  char *nb = qtext(db, sql);
  sqlite3_free(sql);
  sqlite3_int64 root = 0;
  sql = fmt("SELECT rootpage FROM sqlite_schema WHERE type='index' AND name=%Q", s->idx);
  root = q1(db, sql);
  sqlite3_free(sql);
  double p1 = now_ms();
  ph[0] += p1 - p0;
  sqlite3_test_control(SQLITE_TESTCTRL_IMPOSTER, db, "main", 1, (int)root);
  sql = fmt("CREATE TABLE _ib_imp(%s, PRIMARY KEY(%s)) WITHOUT ROWID", s->imp_cols, s->imp_pk);
  int rc = sqlite3_exec(db, sql, 0, 0, 0);
  sqlite3_free(sql);
  sqlite3_test_control(SQLITE_TESTCTRL_IMPOSTER, db, "main", 0, 0);
  if (rc) fatal(db, "imposter");
  double p2 = now_ms();
  ph[1] += p2 - p1;
  char *lo = nb ? fmt("%s >= (%s)", k, nb) : fmt("1");
  char *hi = bound ? fmt("%s < (%s)", k, bound) : fmt("1");
  /* negative controls for the oracle: IB_SABOTAGE=1 drops one row of the
  ** batch, =2 inserts nothing but still widens the predicate */
  const char *sab = getenv("IB_SABOTAGE");
  static int sabotaged = 0;
  int sabo = sab && !sabotaged && bound ? atoi(sab) : 0;
  if (sabo) sabotaged = 1;
  sql = fmt("INSERT INTO _ib_imp SELECT %s FROM %s WHERE (%s) AND (%s) AND (%s) %s", s->imp_sel, s->tbl, s->where ? s->where : "1", lo, hi,
            sabo == 1 ? "LIMIT -1 OFFSET 1" : sabo == 2 ? "LIMIT 0" : (getenv("IB_SORT") && *getenv("IB_SORT")) ? s->imp_ord_sql : "");
  rc = sqlite3_exec(db, sql, 0, 0, 0);
  sqlite3_free(sql);
  if (rc != SQLITE_OK) {
    /* e.g. a UNIQUE conflict in the progressive variant */
    *rc_out = sqlite3_extended_errcode(db);
    fprintf(stderr, "batch insert failed: %s\n", sqlite3_errmsg(db));
    ex(db, "ROLLBACK");
    sqlite3_test_control(SQLITE_TESTCTRL_IMPOSTER, db, "main", 0, 1);
    return -1;
  }
  double p3 = now_ms();
  ph[2] += p3 - p2;
  ph[5] += sqlite3_changes(db);
  int last = nb == NULL;
  char *pred = last ? (s->where ? fmt("%s", s->where) : NULL) : coverage(s, nb);
  char *isql = index_sql(s, last ? s->unique : unique_during_build, pred);
  set_index_sql(db, s, isql);
  sql = last ? fmt("UPDATE _ib_state SET bound=NULL, done=1 WHERE idx=%Q", s->idx) : fmt("UPDATE _ib_state SET bound=%Q WHERE idx=%Q", nb, s->idx);
  ex(db, sql);
  sqlite3_free(sql);
  double p4 = now_ms();
  ph[3] += p4 - p3;
  ex(db, "COMMIT");
  ph[4] += now_ms() - p4;
  *excl_ms = now_ms() - t0;
  /* drop the imposter: reset this connection's schemas */
  sqlite3_test_control(SQLITE_TESTCTRL_IMPOSTER, db, "main", 0, 1);
  sqlite3_free(pred);
  sqlite3_free(isql);
  sqlite3_free(lo);
  sqlite3_free(hi);
  sqlite3_free(below);
  sqlite3_free(k);
  sqlite3_free(bound);
  sqlite3_free(nb);
  return last;
}

/* ---------------------------------------------------------------- oracles */
static int check_integrity(sqlite3 *db, const char *tbl) {
  char *sql = fmt("PRAGMA integrity_check(%s)", tbl);
  sqlite3_stmt *st;
  if (sqlite3_prepare_v2(db, sql, -1, &st, 0)) fatal(db, "ic prep");
  sqlite3_free(sql);
  int ok = 1;
  while (sqlite3_step(st) == SQLITE_ROW) {
    const char *r = (const char *)sqlite3_column_text(st, 0);
    if (strcmp(r, "ok")) {
      if (ok) fprintf(stderr, "INTEGRITY: %s\n", r);
      ok = 0;
    }
  }
  sqlite3_finalize(st);
  return ok;
}

static int same_value(sqlite3_stmt *a, sqlite3_stmt *b, int i) {
  int ta = sqlite3_column_type(a, i), tb = sqlite3_column_type(b, i);
  if (ta != tb) return 0;
  switch (ta) {
    case SQLITE_NULL: return 1;
    case SQLITE_INTEGER: return sqlite3_column_int64(a, i) == sqlite3_column_int64(b, i);
    case SQLITE_FLOAT: return sqlite3_column_double(a, i) == sqlite3_column_double(b, i);
    default: {
      int na = sqlite3_column_bytes(a, i), nb = sqlite3_column_bytes(b, i);
      return na == nb && !memcmp(sqlite3_column_blob(a, i), sqlite3_column_blob(b, i), na);
    }
  }
}

/* Inside one read transaction: the index b-tree, scanned in its own order
** through a read-only imposter, equals the rows its current predicate
** selects, in index order, with the same stored values and types. */
static int check_content(sqlite3 *db, Spec *s, long long *entries) {
  ex(db, "BEGIN");
  char *sql = fmt("SELECT sql FROM sqlite_schema WHERE type='index' AND name=%Q", s->idx);
  char *isql = qtext(db, sql);
  sqlite3_free(sql);
  if (!isql) {
    ex(db, "COMMIT");
    return 1;
  }
  const char *w = strstr(isql, " WHERE ");
  const char *pred = w ? w + 7 : "1";
  sql = fmt("SELECT rootpage FROM sqlite_schema WHERE type='index' AND name=%Q", s->idx);
  sqlite3_int64 root = q1(db, sql);
  sqlite3_free(sql);
  sqlite3_test_control(SQLITE_TESTCTRL_IMPOSTER, db, "main", 2, (int)root);
  /* the check imposter keys all columns so it scans in full record order */
  sql = fmt("CREATE TABLE _ib_chk(%s, PRIMARY KEY(%s)) WITHOUT ROWID", s->imp_cols, s->imp_pk);
  if (sqlite3_exec(db, sql, 0, 0, 0)) fatal(db, "chk imposter");
  sqlite3_free(sql);
  sqlite3_test_control(SQLITE_TESTCTRL_IMPOSTER, db, "main", 0, 0);
  sqlite3_stmt *a, *b;
  sql = fmt("SELECT %s FROM %s NOT INDEXED WHERE %s ORDER BY %s", s->imp_sel, s->tbl, pred, s->imp_ord);
  if (sqlite3_prepare_v2(db, sql, -1, &a, 0)) fatal(db, sql);
  sqlite3_free(sql);
  if (sqlite3_prepare_v2(db, "SELECT * FROM _ib_chk", -1, &b, 0)) fatal(db, "chk scan");
  int ok = 1, n = sqlite3_column_count(a);
  long long rows = 0;
  for (;;) {
    int ra = sqlite3_step(a), rb = sqlite3_step(b);
    if (ra != rb) {
      fprintf(stderr, "CONTENT: row count differs at %lld (expected %s)\n", rows, ra == SQLITE_ROW ? "more" : "fewer");
      ok = 0;
      break;
    }
    if (ra != SQLITE_ROW) break;
    for (int i = 0; i < n; i++)
      if (!same_value(a, b, i)) {
        fprintf(stderr, "CONTENT: row %lld col %d differs: [%s] vs [%s]\n", rows, i, sqlite3_column_text(a, i), sqlite3_column_text(b, i));
        ok = 0;
      }
    if (!ok) break;
    rows++;
  }
  sqlite3_finalize(a);
  sqlite3_finalize(b);
  ex(db, "COMMIT");
  sqlite3_test_control(SQLITE_TESTCTRL_IMPOSTER, db, "main", 0, 1);
  sqlite3_free(isql);
  if (entries) *entries = rows;
  return ok;
}

/* ---------------------------------------------------------------- workload */
typedef struct {
  const char *path;
  Spec *spec;
  volatile int stop;
  int id;
  int pace_us;      /* writer: sleep between transactions */
  long long ops, errors, busy, reprepares, mismatches, refused_plans;
  double lat_max, lat_sum;
  double *lat;      /* per-transaction latencies, ms */
  long long nlat, caplat;
  long long uniq_rejects, replace_deletes;
  int uniq_u;       /* writer: u values never collide */
} Worker;

static void rec_lat(Worker *w, double ms) {
  w->lat_sum += ms;
  if (ms > w->lat_max) w->lat_max = ms;
  if (w->nlat < w->caplat) w->lat[w->nlat++] = ms;
}

static void populate(sqlite3 *db, const char *tbl, long long n, uint64_t seed) {
  uint64_t r = seed;
  ex(db, "BEGIN");
  if (!strcmp(tbl, "t")) {
    sqlite3_stmt *st;
    sqlite3_prepare_v2(db, "INSERT INTO t(id,a,b,c,u,pad) VALUES(?,?,?,?,?,zeroblob(64))", -1, &st, 0);
    for (long long i = 0; i < n; i++) {
      long long id = (i - n / 10) * 3 + (long long)(rnd_r(&r) % 3);
      sqlite3_bind_int64(st, 1, id);
      if (rnd_r(&r) % 50 == 0) sqlite3_bind_null(st, 2);
      else sqlite3_bind_int64(st, 2, (long long)(rnd_r(&r) % (n / 10 + 1)) - (long long)(n / 40));
      char b[8];
      for (int j = 0; j < 6; j++) b[j] = (rnd_r(&r) & 1 ? 'A' : 'a') + (char)(rnd_r(&r) % 6);
      b[6] = 0;
      sqlite3_bind_text(st, 3, b, -1, SQLITE_TRANSIENT);
      sqlite3_bind_double(st, 4, (double)(rnd_r(&r) % 1000) / 1000.0);
      if (rnd_r(&r) % 20 == 0) sqlite3_bind_null(st, 5);
      else sqlite3_bind_int64(st, 5, id * 7);
      if (sqlite3_step(st) != SQLITE_DONE) fatal(db, "populate t");
      sqlite3_reset(st);
    }
    sqlite3_finalize(st);
  } else {
    sqlite3_stmt *st;
    sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO w(k1,k2,v) VALUES(?,?,?)", -1, &st, 0);
    for (long long i = 0; i < n; i++) {
      char b[6];
      for (int j = 0; j < 4; j++) b[j] = (rnd_r(&r) & 1 ? 'A' : 'a') + (char)(rnd_r(&r) % 5);
      b[4] = 0;
      sqlite3_bind_text(st, 1, b, -1, SQLITE_TRANSIENT);
      sqlite3_bind_int64(st, 2, (long long)(rnd_r(&r) % 1000) - 200);
      sqlite3_bind_int64(st, 3, (long long)(rnd_r(&r) % 1000));
      if (sqlite3_step(st) != SQLITE_DONE) fatal(db, "populate w");
      sqlite3_reset(st);
    }
    sqlite3_finalize(st);
  }
  ex(db, "COMMIT");
}

static void create_tables(sqlite3 *db) {
  ex(db, "CREATE TABLE IF NOT EXISTS t(id INTEGER PRIMARY KEY, a INTEGER, b TEXT, c REAL, u INTEGER, pad BLOB)");
  ex(db, "CREATE TABLE IF NOT EXISTS w(k1 TEXT, k2 INTEGER, v INTEGER, PRIMARY KEY(k1,k2)) WITHOUT ROWID");
}

/* Writer: random single-statement transactions on the spec's table, with
** prepared statements kept across the builder's schema changes. */
static void *writer_main(void *arg) {
  Worker *w = arg;
  sqlite3 *db = open_db(w->path);
  uint64_t r = 0x9E3779B97F4A7C15ull ^ (uint64_t)(w->id + 1) * 7919;
  int is_t = !strcmp(w->spec->tbl, "t");
  const char *sqls_t[] = {
    "INSERT INTO t(a,b,c,u,pad) VALUES(?1,?2,?3,?4,zeroblob(64))",          /* new key above all */
    "INSERT OR REPLACE INTO t(id,a,b,c,u,pad) VALUES(?5,?1,?2,?3,?4,zeroblob(64))", /* any range, REPLACE */
    "UPDATE t SET a=?1, b=?2, c=?3 WHERE id=?5",
    "UPDATE OR IGNORE t SET id=?6 WHERE id=?5",                             /* move across the boundary */
    "DELETE FROM t WHERE id=?5",
    "UPDATE t SET u=?4 WHERE id=?5",
  };
  const char *sqls_w[] = {
    "INSERT OR REPLACE INTO w(k1,k2,v) VALUES(?2,?5,?1)",
    "UPDATE w SET v=?1 WHERE k1=?2 AND k2=?5",
    "UPDATE OR IGNORE w SET k1=?7 WHERE k1=?2 AND k2=?5",
    "DELETE FROM w WHERE k1=?2 AND k2=?5",
  };
  int nst = is_t ? 6 : 4;
  long long useq = 0;
  sqlite3_stmt *st[6];
  for (int i = 0; i < nst; i++)
    if (sqlite3_prepare_v2(db, is_t ? sqls_t[i] : sqls_w[i], -1, &st[i], 0)) fatal(db, "writer prep");
  while (!w->stop) {
    int op = (int)(rnd_r(&r) % nst);
    sqlite3_stmt *s = st[op];
    long long span = 60000;
    long long id = (long long)(rnd_r(&r) % (span * 2)) - span / 3;
    char b[8], b2[8];
    for (int j = 0; j < (is_t ? 6 : 4); j++) {
      b[j] = (rnd_r(&r) & 1 ? 'A' : 'a') + (char)(rnd_r(&r) % (is_t ? 6 : 5));
      b2[j] = (rnd_r(&r) & 1 ? 'A' : 'a') + (char)(rnd_r(&r) % (is_t ? 6 : 5));
    }
    b[is_t ? 6 : 4] = 0;
    b2[is_t ? 6 : 4] = 0;
    sqlite3_bind_int64(s, 1, (long long)(rnd_r(&r) % 5000) - 1000);
    sqlite3_bind_text(s, 2, b, -1, SQLITE_TRANSIENT);
    if (is_t) {
      sqlite3_bind_double(s, 3, (double)(rnd_r(&r) % 1000) / 1000.0);
      if (w->uniq_u) sqlite3_bind_int64(s, 4, 1000000000000ll + (useq++) * 16 + w->id);
      else if (rnd_r(&r) % 4 == 0) sqlite3_bind_int64(s, 4, (long long)(rnd_r(&r) % 1000000));
      else sqlite3_bind_null(s, 4);
      sqlite3_bind_int64(s, 5, id);
      sqlite3_bind_int64(s, 6, (long long)(rnd_r(&r) % (span * 2)) - span / 3);
    } else {
      sqlite3_bind_int64(s, 5, (long long)(rnd_r(&r) % 1000) - 200);
      sqlite3_bind_text(s, 7, b2, -1, SQLITE_TRANSIENT);
    }
    double t0 = now_ms();
    int rc = sqlite3_step(s);
    double dt = now_ms() - t0;
    sqlite3_reset(s);
    sqlite3_clear_bindings(s);
    if (rc == SQLITE_DONE) {
      w->ops++;
      rec_lat(w, dt);
    } else if ((rc & 0xff) == SQLITE_CONSTRAINT) {
      w->uniq_rejects++;
    } else if ((rc & 0xff) == SQLITE_BUSY) {
      w->busy++;
    } else {
      w->errors++;
      fprintf(stderr, "writer error %d: %s\n", rc, sqlite3_errmsg(db));
    }
    if (w->pace_us) usleep(w->pace_us);
  }
  for (int i = 0; i < nst; i++) {
    w->reprepares += sqlite3_stmt_status(st[i], SQLITE_STMTSTATUS_REPREPARE, 0);
    sqlite3_finalize(st[i]);
  }
  sqlite3_close(db);
  return 0;
}

/* Reader: in one read transaction, a range query forced through the index
** (with the snapshot's own predicate appended, so the planner may use it)
** must equal the same query with NOT INDEXED. */
static void *reader_main(void *arg) {
  Worker *w = arg;
  sqlite3 *db = open_db(w->path);
  uint64_t r = 0xD1B54A32D192ED03ull ^ (uint64_t)w->id;
  Spec *s = w->spec;
  const char *col = !strcmp(s->name, "wr") ? "v" : !strcmp(s->name, "uprog") ? "u" : "a";
  while (!w->stop) {
    double t0 = now_ms();
    if (exs(db, "BEGIN")) {
      w->errors++;
      continue;
    }
    char *sql = fmt("SELECT sql FROM sqlite_schema WHERE type='index' AND name=%Q", s->idx);
    char *isql = qtext(db, sql);
    sqlite3_free(sql);
    if (isql && !strcmp(s->name, "col") ) {
      const char *wh = strstr(isql, " WHERE ");
      long long lo = (long long)(rnd_r(&r) % 4000) - 1000;
      char *q1s = fmt("SELECT count(*), total(%s) FROM %s INDEXED BY %s WHERE %s BETWEEN %lld AND %lld%s%s", s->key, s->tbl, s->idx, col, lo, lo + 50, wh ? " AND " : "", wh ? wh + 7 : "");
      char *q2s = fmt("SELECT count(*), total(%s) FROM %s NOT INDEXED WHERE %s BETWEEN %lld AND %lld%s%s", s->key, s->tbl, col, lo, lo + 50, wh ? " AND " : "", wh ? wh + 7 : "");
      sqlite3_stmt *a = 0, *b = 0;
      int ra = sqlite3_prepare_v2(db, q1s, -1, &a, 0);
      if (ra != SQLITE_OK) {
        if (w->refused_plans++ < 3) fprintf(stderr, "reader: planner refused INDEXED BY (%s) for predicate [%s]\n", sqlite3_errmsg(db), wh ? wh + 7 : "-");
      } else if (sqlite3_prepare_v2(db, q2s, -1, &b, 0) == SQLITE_OK) {
        if (sqlite3_step(a) == SQLITE_ROW && sqlite3_step(b) == SQLITE_ROW) {
          if (sqlite3_column_int64(a, 0) != sqlite3_column_int64(b, 0) || sqlite3_column_double(a, 1) != sqlite3_column_double(b, 1)) {
            w->mismatches++;
            fprintf(stderr, "READER MISMATCH: %s\n", q1s);
          }
        }
      }
      sqlite3_finalize(a);
      sqlite3_finalize(b);
      sqlite3_free(q1s);
      sqlite3_free(q2s);
    } else {
      /* point read by key */
      long long id = (long long)(rnd_r(&r) % 120000) - 20000;
      char *q = fmt("SELECT count(*) FROM %s WHERE %s=%lld", s->tbl, !strcmp(s->tbl, "t") ? "id" : "k2", id);
      q1(db, q);
      sqlite3_free(q);
    }
    sqlite3_free(isql);
    exs(db, "COMMIT");
    w->ops++;
    rec_lat(w, now_ms() - t0);
    if (w->pace_us) usleep(w->pace_us);
  }
  sqlite3_close(db);
  return 0;
}

static int cmp_d(const void *a, const void *b) {
  double x = *(const double *)a, y = *(const double *)b;
  return x < y ? -1 : x > y;
}
static double pct(Worker *w, double p) {
  if (!w->nlat) return 0;
  qsort(w->lat, (size_t)w->nlat, sizeof(double), cmp_d);
  long long i = (long long)(p * (double)(w->nlat - 1));
  return w->lat[i];
}

static off_t file_size(const char *p) {
  struct stat st;
  return stat(p, &st) ? 0 : st.st_size;
}
typedef struct { const char *wal; volatile int stop; off_t max; } WalMon;
static void *walmon_main(void *arg) {
  WalMon *m = arg;
  while (!m->stop) {
    off_t z = file_size(m->wal);
    if (z > m->max) m->max = z;
    usleep(2000);
  }
  return 0;
}

static void fresh_db(const char *path, Spec *s, long long rows, uint64_t seed) {
  char buf[600];
  unlink(path);
  snprintf(buf, sizeof buf, "%s-wal", path);
  unlink(buf);
  snprintf(buf, sizeof buf, "%s-shm", path);
  unlink(buf);
  sqlite3 *db;
  if (sqlite3_open(path, &db)) fatal(db, "open fresh");
  ex(db, "PRAGMA auto_vacuum=INCREMENTAL; PRAGMA journal_mode=WAL");
  create_tables(db);
  populate(db, s->tbl, rows, seed);
  ex(db, "PRAGMA wal_checkpoint(TRUNCATE)");
  sqlite3_close(db);
}

/* ------------------------------------------------------------------ modes */
/* check: build under concurrent writers/readers; after every committed batch
** check integrity and content from an independent connection. */
static int mode_check(const char *path, Spec *s, long long rows, int batch, int nwriters, int udb) {
  fresh_db(path, s, rows, 12345);
  sqlite3 *b = open_db(path), *v = open_db(path);
  Worker ws[8] = {0}, rd = {0};
  pthread_t th[8], rt;
  for (int i = 0; i < nwriters; i++) {
    ws[i] = (Worker){.path = path, .spec = s, .id = i, .pace_us = 200, .caplat = 0};
    pthread_create(&th[i], 0, writer_main, &ws[i]);
  }
  rd = (Worker){.path = path, .spec = s, .id = 99, .pace_us = 300};
  pthread_create(&rt, 0, reader_main, &rd);
  usleep(100000);
  double st_ms = ib_start(b, s, udb);
  printf("start transaction: %.2f ms\n", st_ms);
  int bad = 0, nb = 0, done = 0;
  long long entries = 0;
  if (!check_integrity(v, s->tbl) || !check_content(v, s, &entries)) bad++;
  while (!done) {
    double ex_ms;
    int rc;
    int r = ib_batch(b, s, batch, udb, &ex_ms, &rc);
    if (r < 0) {
      printf("build stopped: batch failed rc=%d\n", rc);
      break;
    }
    done = r;
    nb++;
    if (!check_integrity(v, s->tbl)) bad++;
    if (!check_content(v, s, &entries)) bad++;
    usleep(2000);
  }
  usleep(200000);
  for (int i = 0; i < nwriters; i++) ws[i].stop = 1;
  rd.stop = 1;
  for (int i = 0; i < nwriters; i++) pthread_join(th[i], 0);
  pthread_join(rt, 0);
  if (!check_integrity(v, s->tbl)) bad++;
  if (!check_content(v, s, &entries)) bad++;
  char *final = qtext(v, "SELECT sql FROM sqlite_schema WHERE name='ix'");
  long long wops = 0, werr = 0, wrep = 0, wcons = 0;
  for (int i = 0; i < nwriters; i++) wops += ws[i].ops, werr += ws[i].errors, wrep += ws[i].reprepares, wcons += ws[i].uniq_rejects;
  printf("spec=%s rows=%lld batches=%d bad_checks=%d final_entries=%lld writer_ops=%lld writer_errors=%lld writer_constraint=%lld writer_reprepares=%lld reader_queries=%lld reader_mismatches=%lld reader_refused_plans=%lld reader_errors=%lld\nfinal_sql=%s\n",
         s->name, rows, nb, bad, entries, wops, werr, wcons, wrep, rd.ops, rd.mismatches, rd.refused_plans, rd.errors, final);
  /* the finished index must be usable without any predicate in the query */
  if (!strcmp(s->name, "col")) {
    sqlite3_stmt *ep;
    if (sqlite3_prepare_v2(v, "EXPLAIN QUERY PLAN SELECT id FROM t WHERE a=5", -1, &ep, 0)) fatal(v, "eqp");
    while (sqlite3_step(ep) == SQLITE_ROW) printf("plan(a=5): %s\n", sqlite3_column_text(ep, 3));
    sqlite3_finalize(ep);
  }
  sqlite3_free(final);
  sqlite3_close(b);
  sqlite3_close(v);
  return bad ? 1 : 0;
}

/* crash: a child process builds and is SIGKILLed at random points; the parent
** verifies the committed state and resumes, several times. */
static int mode_crash(const char *path, Spec *s, long long rows, int kills) {
  fresh_db(path, s, rows, 777);
  uint64_t r = 4242;
  int bad = 0;
  for (int k = 0; k <= kills; k++) {
    pid_t pid = fork();
    if (pid == 0) {
      sqlite3 *db = open_db(path);
      if (!q1(db, "SELECT count(*) FROM sqlite_schema WHERE name='_ib_state'") || !q1(db, "SELECT count(*) FROM _ib_state")) ib_start(db, s, 0);
      for (;;) {
        double e;
        int rc;
        if (ib_batch(db, s, 50, 0, &e, &rc) != 0) break;
      }
      _exit(0);
    }
    int st;
    if (k < kills) {
      usleep((useconds_t)(2000 + rnd_r(&r) % 60000));
      kill(pid, SIGKILL);
    }
    waitpid(pid, &st, 0);
    sqlite3 *v = open_db(path);
    long long e = 0;
    int ok = check_integrity(v, s->tbl) && check_content(v, s, &e);
    char *b = q1(v, "SELECT count(*) FROM sqlite_schema WHERE name='_ib_state'") ? qtext(v, "SELECT coalesce(bound,'<none>')||' done='||done FROM _ib_state") : NULL;
    printf("round %d: %s, entries=%lld state=%s\n", k, ok ? "ok" : "BAD", e, b ? b : "(not started)");
    sqlite3_free(b);
    if (!ok) bad++;
    sqlite3_close(v);
  }
  return bad;
}

/* perf: conventional CREATE INDEX vs I-B under a paced writer and reader. */
static int mode_perf(const char *path, Spec *s, long long rows, const char *how, double budget_ms, int pace_us) {
  fresh_db(path, s, rows, 99);
  char wal[600];
  snprintf(wal, sizeof wal, "%s-wal", path);
  sqlite3 *b = open_db(path);
  if (getenv("IB_CACHE_KIB")) {
    char *cs = fmt("PRAGMA cache_size=-%s", getenv("IB_CACHE_KIB"));
    ex(b, cs);
    sqlite3_free(cs);
  }
  sqlite3_wal_hook(b, wal_count_hook, 0);
  Worker wr = {.path = path, .spec = s, .id = 1, .pace_us = pace_us, .caplat = 4000000};
  Worker rd = {.path = path, .spec = specs, .id = 2, .pace_us = pace_us, .caplat = 4000000};
  wr.lat = malloc(sizeof(double) * wr.caplat);
  rd.lat = malloc(sizeof(double) * rd.caplat);
  Spec rs = *s;
  rs.name = "point";
  rd.spec = &rs;
  WalMon wm = {.wal = wal};
  pthread_t wt, rt, mt;
  /* warm-up second of plain writing to get the writer baseline */
  pthread_create(&wt, 0, writer_main, &wr);
  pthread_create(&rt, 0, reader_main, &rd);
  usleep(2000000);
  long long base_ops = wr.ops;
  double base_p50, base_p99, base_max;
  {
    Worker c = wr;
    c.lat = malloc(sizeof(double) * (size_t)wr.nlat);
    memcpy(c.lat, wr.lat, sizeof(double) * (size_t)wr.nlat);
    c.nlat = wr.nlat;
    base_p50 = pct(&c, 0.5);
    base_p99 = pct(&c, 0.99);
    base_max = c.nlat ? c.lat[c.nlat - 1] : 0;
    free(c.lat);
  }
  wr.nlat = 0;
  wr.lat_max = 0;
  rd.nlat = 0;
  rd.lat_max = 0;
  long long rd_base_ops = rd.ops;
  pthread_create(&mt, 0, walmon_main, &wm);
  long long ops0 = wr.ops, rops0 = rd.ops;
  double t0 = now_ms();
  double excl_max = 0, excl_sum = 0;
  int nb = 0;
  long long bumps0 = bumps;
  if (!strcmp(how, "create")) {
    char *sql = index_sql(s, s->unique, s->where);
    double a = now_ms();
    ex(b, sql);
    excl_max = now_ms() - a;
    excl_sum = excl_max;
    nb = 1;
    sqlite3_free(sql);
  } else if (!strcmp(how, "ib2")) {
    double e0 = ib2_start(b, s);
    excl_max = excl_sum = e0;
    double rm = ib2_run(b, 0);
    printf("  ib2 snapshot run (read txn, no exclusion): %.1f ms\n", rm);
    int n = 5000, done = 0;
    while (!done) {
      double e;
      done = ib2_batch(b, s, n, &e);
      nb++;
      if (nb % 100 == 0) fprintf(stderr, "  [ib2 progress] batch %d pos %lld excl %.1f ms n %d\n", nb, ib2_pos, e, n);
      excl_sum += e;
      if (e > excl_max) excl_max = e;
      double scale = e > 0 ? budget_ms / e : 2;
      if (scale > 2) scale = 2;
      if (scale < 0.5) scale = 0.5;
      n = (int)(n * scale);
      if (n < 100) n = 100;
      usleep((useconds_t)(e * 1000));
    }
    printf("  ib2 change-log size summed over batches (IB2_CHG_SIZE): %lld\n", ib2_chg_scanned);
  } else {
    double e0 = ib_start(b, s, 0);
    excl_max = e0;
    excl_sum = e0;
    int n = 1000, done = 0;
    while (!done) {
      double e;
      int rc;
      int r = ib_batch(b, s, n, 0, &e, &rc);
      if (r < 0) fatal(b, "perf batch");
      done = r;
      nb++;
      excl_sum += e;
      if (e > excl_max) excl_max = e;
      /* cooperative time budget: scale the next batch toward budget_ms */
      double scale = e > 0 ? budget_ms / e : 2;
      if (scale > 2) scale = 2;
      if (scale < 0.5) scale = 0.5;
      n = (int)(n * scale);
      if (n < 100) n = 100;
      /* yield: leave the writer at least as long as the batch held */
      usleep((useconds_t)(e * 1000));
    }
  }
  double total = now_ms() - t0;
  long long ops_during = wr.ops - ops0, rops_during = rd.ops - rops0;
  wm.stop = 1;
  pthread_join(mt, 0);
  wr.stop = rd.stop = 1;
  pthread_join(wt, 0);
  pthread_join(rt, 0);
  char *sz = qtext(b, "SELECT sum(pgsize) FROM dbstat WHERE name='ix'");
  long long dbpages = q1(b, "PRAGMA page_count");
  printf("perf how=%s spec=%s rows=%lld budget_ms=%.0f pace_us=%d\n", how, s->name, rows, budget_ms, pace_us);
  printf("  build_total_ms=%.1f batches=%d schema_bumps=%lld excl_max_ms=%.2f excl_sum_ms=%.1f\n", total, nb, bumps - bumps0, excl_max, excl_sum);
  printf("  writer_baseline: tx/s=%.0f p50=%.3f p99=%.3f max=%.2f ms\n", base_ops / 2.0, base_p50, base_p99, base_max);
  printf("  writer_during:   tx/s=%.0f p50=%.3f p99=%.3f p999=%.3f max=%.2f ms reprepares=%lld\n", ops_during / (total / 1000), pct(&wr, 0.5), pct(&wr, 0.99), pct(&wr, 0.999), wr.lat_max, wr.reprepares);
  printf("  reader_during:   q/s=%.0f p50=%.3f p99=%.3f max=%.2f ms (baseline q/s=%.0f)\n", rops_during / (total / 1000), pct(&rd, 0.5), pct(&rd, 0.99), rd.lat_max, rd_base_ops / 2.0);
  if (strcmp(how, "create")) printf("  batch phases (ms): bound=%.1f imposter=%.1f insert=%.1f (%.0f rows, %.2f us/row) schema=%.1f commit=%.1f\n", ph[0], ph[1], ph[2], ph[5], ph[2] * 1000 / (ph[5] ? ph[5] : 1), ph[3], ph[4]);
  printf("  builder_wal_frames_written=%lld (%.1f MB)\n", wal_frames_written, wal_frames_written * 4.096 / 1000);
  printf("  index_bytes=%s db_pages=%lld wal_max_bytes=%lld\n", sz ? sz : "?", dbpages, (long long)wm.max);
  sqlite3_free(sz);
  sqlite3 *v = open_db(path);
  printf("  integrity=%s\n", check_integrity(v, s->tbl) ? "ok" : "BAD");
  { long long e = 0; printf("  content=%s entries=%lld\n", check_content(v, s, &e) ? "ok" : "BAD", e); }
  sqlite3_close(v);
  sqlite3_close(b);
  return 0;
}

/* reload: cost of one schema-cookie change for a connection that holds
** prepared statements, with a Zova-sized schema. */
static int mode_reload(const char *path, int extra_tables, int nstmts, int rounds) {
  unlink(path);
  sqlite3 *a = open_db(path), *c = open_db(path);
  create_tables(a);
  ex(a, "BEGIN");
  for (int i = 0; i < extra_tables; i++) {
    char *sql = fmt("CREATE TABLE x%d(id INTEGER PRIMARY KEY, k TEXT NOT NULL, v BLOB, n INTEGER CHECK(n>=0)); CREATE INDEX x%d_k ON x%d(k); CREATE TRIGGER x%d_t AFTER UPDATE ON x%d BEGIN SELECT 1; END;", i, i, i, i, i);
    ex(a, sql);
    sqlite3_free(sql);
  }
  ex(a, "COMMIT");
  sqlite3_stmt *st[64];
  for (int i = 0; i < nstmts; i++) {
    char *sql = fmt("SELECT v FROM x%d WHERE k=?", i % (extra_tables ? extra_tables : 1));
    if (sqlite3_prepare_v2(c, sql, -1, &st[i], 0)) fatal(c, "prep");
    sqlite3_free(sql);
  }
  double warm = 0, cold = 0;
  for (int r = 0; r < rounds; r++) {
    double t = now_ms();
    for (int i = 0; i < nstmts; i++) {
      sqlite3_step(st[i]);
      sqlite3_reset(st[i]);
    }
    warm += now_ms() - t;
    ex(a, "BEGIN IMMEDIATE");
    bump_cookie(a);
    ex(a, "COMMIT");
    t = now_ms();
    for (int i = 0; i < nstmts; i++) {
      sqlite3_step(st[i]);
      sqlite3_reset(st[i]);
    }
    cold += now_ms() - t;
  }
  printf("reload extra_tables=%d schema_objects=%lld stmts=%d: warm=%.3f ms, after-bump=%.3f ms, cost per bump per connection=%.3f ms\n", extra_tables,
         q1(c, "SELECT count(*) FROM sqlite_schema"), nstmts, warm / rounds, cold / rounds, (cold - warm) / rounds);
  for (int i = 0; i < nstmts; i++) sqlite3_finalize(st[i]);
  sqlite3_close(a);
  sqlite3_close(c);
  return 0;
}



/* ------------------------------------------------ I-B2: index-key widening */
/* Coverage grows along the index key of spec "col" (t.a, BINARY, NULLs
** first): the index holds exactly the rows with (a, rowid) below the bound.
**   start : stub transfer with coverage 0, plus a change-capture trigger set
**           that records every rowid written (_ib_chg), in one transaction;
**   run   : in a read transaction (no writer exclusion), the snapshot's
**           (a, rowid) pairs sorted into temp._ib_run, so run rowid = order;
**   batch : next run positions [p, p+n): their rows unless changed since the
**           snapshot, plus changed rows whose current key falls in the
**           range; appended through the imposter; predicate widened.
** Resume after a crash rebuilds the run from a new snapshot and clears the
** change log in the transaction that precedes it. */
static char *ib2_pred(const char *bound_k, long long bound_r, int nulls_only) {
  if (!bound_k) return fmt("0");
  if (nulls_only) return fmt("a IS NULL AND rowid < %lld", bound_r);
  return fmt("a IS NULL OR (a, rowid) < (%s, %lld)", bound_k, bound_r);
}

static double ib2_start(sqlite3 *db, Spec *s) {
  double t0 = now_ms();
  ex(db, "BEGIN IMMEDIATE");
  ex(db, "CREATE TABLE _ib_state(idx TEXT PRIMARY KEY, bound TEXT, done INT NOT NULL)");
  /* _ib_chg: rowids written since the run's snapshot (they leave the run);
  ** _ib_chgk: the (key, rowid) each write left, so a batch finds the changed
  ** rows now in its range by a range scan; stale pairs fail the join. */
  ex(db, "CREATE TABLE _ib_chg(rid INTEGER PRIMARY KEY)");
  /* not WITHOUT ROWID: its PRIMARY KEY columns would be NOT NULL, and
  ** INSERT OR IGNORE would silently drop every change to a NULL key */
  ex(db, "CREATE TABLE _ib_chgk(k, rid); CREATE INDEX _ib_chgk_k ON _ib_chgk(k, rid)");
  ex(db, "CREATE TRIGGER _ib_chg_i AFTER INSERT ON t BEGIN INSERT OR IGNORE INTO _ib_chg VALUES(NEW.rowid); INSERT OR IGNORE INTO _ib_chgk VALUES(NEW.a, NEW.rowid); END");
  ex(db, "CREATE TRIGGER _ib_chg_u AFTER UPDATE OF a, id ON t BEGIN INSERT OR IGNORE INTO _ib_chg VALUES(OLD.rowid); INSERT OR IGNORE INTO _ib_chg VALUES(NEW.rowid); INSERT OR IGNORE INTO _ib_chgk VALUES(NEW.a, NEW.rowid); END");
  ex(db, "CREATE TRIGGER _ib_chg_d AFTER DELETE ON t BEGIN INSERT OR IGNORE INTO _ib_chg VALUES(OLD.rowid); END");
  ex(db, "CREATE TABLE _ib_stub_ix(x); CREATE INDEX ix ON _ib_stub_ix(x);");
  char *isql = index_sql(s, 0, "0");
  set_index_sql(db, s, isql);
  sqlite3_free(isql);
  ex(db, "INSERT INTO _ib_state VALUES('ix', NULL, 0)");
  ex(db, "COMMIT");
  double t = now_ms() - t0;
  ex(db, "DROP TABLE _ib_stub_ix");
  return t;
}

/* The sorted snapshot run, from the current bound upwards. Returns ms spent
** in the read transaction (writers are not excluded). */
static double ib2_run(sqlite3 *db, int resume) {
  double t0 = now_ms();
  ex(db, "DROP TABLE IF EXISTS temp._ib_run");
  ex(db, "CREATE TEMP TABLE _ib_run(k, rid)");
  if (resume) ex(db, "BEGIN IMMEDIATE; DELETE FROM _ib_chg; DELETE FROM _ib_chgk; COMMIT");
  ex(db, "BEGIN");
  char *b = qtext(db, "SELECT bound FROM _ib_state");
  /* bound is "k|r" or NULL; rows below it are already covered */
  char *where = fmt("1");
  if (b) {
    char *bar = strchr(b, '|');
    *bar = 0;
    sqlite3_free(where);
    where = !strcmp(b, "NULL") ? fmt("a IS NOT NULL OR rowid >= %s", bar + 1) : fmt("a IS NOT NULL AND (a, rowid) >= (%s, %s)", b, bar + 1);
  }
  char *sql = fmt("INSERT INTO temp._ib_run SELECT a, rowid FROM main.t WHERE %s ORDER BY a, rowid", where);
  ex(db, sql);
  ex(db, "COMMIT");
  sqlite3_free(sql);
  sqlite3_free(where);
  sqlite3_free(b);
  return now_ms() - t0;
}

static long long ib2_pos = 1; /* defined */
static long long ib2_chg_scanned = 0;
static int ib2_batch(sqlite3 *db, Spec *s, int n, double *excl_ms) {
  ex(db, "BEGIN IMMEDIATE");
  double t0 = now_ms();
  double p0 = t0;
  sqlite3_int64 total = q1(db, "SELECT coalesce(max(rowid),0) FROM temp._ib_run");
  long long hi_pos = ib2_pos + n; /* exclusive */
  int last = hi_pos > total;
  char *lo_k = 0, *hi_k = 0;
  long long lo_r = 0, hi_r = 0;
  char *cur = qtext(db, "SELECT bound FROM _ib_state");
  char *sql;
  if (!last) {
    sql = fmt("SELECT quote(k)||'|'||rid FROM temp._ib_run WHERE rowid=%lld", hi_pos);
    hi_k = qtext(db, sql);
    sqlite3_free(sql);
    char *bar = strchr(hi_k, '|');
    *bar = 0;
    hi_r = atoll(bar + 1);
  }
  if (cur) {
    lo_k = cur;
    char *bar = strchr(lo_k, '|');
    *bar = 0;
    lo_r = atoll(bar + 1);
  }
  /* imposter on the index root */
  sqlite3_int64 root = q1(db, "SELECT rootpage FROM sqlite_schema WHERE type='index' AND name='ix'");
  sqlite3_test_control(SQLITE_TESTCTRL_IMPOSTER, db, "main", 1, (int)root);
  if (sqlite3_exec(db, "CREATE TABLE _ib_imp(c0 INTEGER COLLATE BINARY, r INTEGER, PRIMARY KEY(c0, r)) WITHOUT ROWID", 0, 0, 0)) fatal(db, "imposter");
  sqlite3_test_control(SQLITE_TESTCTRL_IMPOSTER, db, "main", 0, 0);
  double p1 = now_ms();
  ph[0] += p1 - p0;
  /* range test for a (k, rid) pair: lo <= (k, rid) < hi, NULLs first */
  char *ge_lo = !lo_k ? fmt("1") : !strcmp(lo_k, "NULL") ? fmt("(%%K IS NOT NULL OR %%R >= %lld)", lo_r) : fmt("(%%K IS NOT NULL AND (%%K, %%R) >= (%s, %lld))", lo_k, lo_r);
  char *lt_hi = last ? fmt("1") : !strcmp(hi_k, "NULL") ? fmt("(%%K IS NULL AND %%R < %lld)", hi_r) : fmt("(%%K IS NULL OR (%%K, %%R) < (%s, %lld))", hi_k, hi_r);
  /* expand %K/%R placeholders */
  char *rng_run = 0, *rng_t = 0;
  {
    const char *pats[2][2] = {{"k", "rid"}, {"c.k", "c.rid"}};
    for (int v = 0; v < 2; v++) {
      char *both = fmt("%s AND %s", ge_lo, lt_hi);
      char buf[2048];
      size_t o = 0;
      for (char *c = both; *c && o < sizeof buf - 16; c++) {
        if (c[0] == '%' && (c[1] == 'K' || c[1] == 'R')) {
          o += (size_t)snprintf(buf + o, sizeof buf - o, "%s", pats[v][c[1] == 'R']);
          c++;
        } else buf[o++] = *c;
      }
      buf[o] = 0;
      if (v == 0) rng_run = fmt("%s", buf); else rng_t = fmt("%s", buf);
      sqlite3_free(both);
    }
  }
  /* unchanged snapshot rows in the run slice, plus changed rows now in range */
  if (getenv("IB2_CHG_SIZE")) ib2_chg_scanned += q1(db, "SELECT count(*) FROM _ib_chg");
  sql = fmt("INSERT INTO _ib_imp SELECT k, rid FROM ("
            " SELECT k, rid FROM temp._ib_run WHERE rowid >= %lld AND rowid < %lld AND rid NOT IN (SELECT rid FROM main._ib_chg)"
            " UNION ALL"
            " SELECT DISTINCT c.k, c.rid FROM main._ib_chgk c JOIN main.t t ON t.rowid = c.rid AND t.a IS c.k WHERE %s"
            ") ORDER BY 1, 2",
            ib2_pos, last ? (long long)1 << 62 : hi_pos, rng_t);
  int rc = sqlite3_exec(db, sql, 0, 0, 0);
  if (rc) fatal(db, sql);
  sqlite3_free(sql);
  double p2 = now_ms();
  ph[2] += p2 - p1;
  ph[5] += sqlite3_changes(db);
  char *pred = last ? NULL : ib2_pred(hi_k, hi_r, !strcmp(hi_k, "NULL"));
  char *isql = index_sql(s, 0, pred);
  set_index_sql(db, s, isql);
  if (last) {
    ex(db, "DROP TRIGGER _ib_chg_i; DROP TRIGGER _ib_chg_u; DROP TRIGGER _ib_chg_d; DROP TABLE _ib_chg; DROP TABLE _ib_chgk; UPDATE _ib_state SET bound=NULL, done=1");
  } else {
    sql = fmt("UPDATE _ib_state SET bound=%Q", fmt("%s|%lld", hi_k, hi_r));
    ex(db, sql);
    sqlite3_free(sql);
  }
  double p3 = now_ms();
  ph[3] += p3 - p2;
  ex(db, "COMMIT");
  ph[4] += now_ms() - p3;
  *excl_ms = now_ms() - t0;
  sqlite3_test_control(SQLITE_TESTCTRL_IMPOSTER, db, "main", 0, 1);
  ib2_pos = hi_pos;
  sqlite3_free(pred);
  sqlite3_free(isql);
  sqlite3_free(rng_run);
  sqlite3_free(rng_t);
  sqlite3_free(ge_lo);
  sqlite3_free(lt_hi);
  sqlite3_free(hi_k);
  sqlite3_free(cur);
  return last;
}

/* resume after a crash: a new run from the committed bound */
static void ib2_resume(sqlite3 *db, double *run_ms) {
  *run_ms = ib2_run(db, 1);
  ib2_pos = 1;
}

static int mode_ib2check(const char *path, long long rows, int batch, int nwriters) {
  Spec *s = find_spec("col");
  fresh_db(path, s, rows, 12345);
  sqlite3 *b = open_db(path), *v = open_db(path);
  Worker ws[8] = {0}, rd = {0};
  pthread_t th[8], rt;
  for (int i = 0; i < nwriters; i++) {
    ws[i] = (Worker){.path = path, .spec = s, .id = i, .pace_us = 200};
    pthread_create(&th[i], 0, writer_main, &ws[i]);
  }
  rd = (Worker){.path = path, .spec = s, .id = 99, .pace_us = 300};
  pthread_create(&rt, 0, reader_main, &rd);
  usleep(100000);
  ib2_start(b, s);
  ib2_run(b, 0);
  int bad = 0, nb = 0;
  long long e = 0;
  for (int done = 0; !done; nb++) {
    double x;
    done = ib2_batch(b, s, batch, &x);
    if (!check_integrity(v, "t") || !check_content(v, s, &e)) bad++;
    if (nb == 7) { /* simulate a builder restart: new run from a new snapshot */
      double rm;
      ib2_resume(b, &rm);
    }
    usleep(3000);
  }
  usleep(200000);
  for (int i = 0; i < nwriters; i++) ws[i].stop = 1;
  rd.stop = 1;
  for (int i = 0; i < nwriters; i++) pthread_join(th[i], 0);
  pthread_join(rt, 0);
  if (!check_integrity(v, "t") || !check_content(v, s, &e)) bad++;
  long long wops = 0, werr = 0;
  for (int i = 0; i < nwriters; i++) wops += ws[i].ops, werr += ws[i].errors;
  printf("ib2 rows=%lld batches=%d bad_checks=%d entries=%lld writer_ops=%lld writer_errors=%lld reader_queries=%lld reader_mismatches=%lld\n  final_sql=%s\n", rows, nb, bad, e, wops, werr, rd.ops, rd.mismatches,
         qtext(v, "SELECT sql FROM sqlite_schema WHERE name='ix'"));
  return bad != 0;
}

/* ------------------------------------------------------- unique indexes */
/* Deferred uniqueness, after a non-unique I-B build of `ix`:
**   1. install touch triggers recording key values written from now on;
**   2. in one read transaction (no writer exclusion): note the touch log's
**      high-water mark and look for duplicates in that snapshot;
**   3. one write transaction: recheck only keys touched after the mark,
**      drop the triggers, declare the index UNIQUE, bump the cookie.
** Returns 0 when the index became UNIQUE, 1 when a duplicate was found. */
static int unique_finish(sqlite3 *db, Spec *s, sqlite3 *other_after_snapshot, double *excl_ms, double *valid_ms, long long *touched) {
  ex(db, "BEGIN IMMEDIATE");
  ex(db, "CREATE TABLE IF NOT EXISTS _ib_touch(seq INTEGER PRIMARY KEY, k)");
  ex(db, "CREATE TRIGGER _ib_touch_i AFTER INSERT ON t WHEN NEW.u IS NOT NULL BEGIN INSERT INTO _ib_touch(k) VALUES(NEW.u); END");
  ex(db, "CREATE TRIGGER _ib_touch_u AFTER UPDATE OF u ON t WHEN NEW.u IS NOT NULL BEGIN INSERT INTO _ib_touch(k) VALUES(NEW.u); END");
  ex(db, "COMMIT");
  double t0 = now_ms();
  ex(db, "BEGIN");
  sqlite3_int64 mark = q1(db, "SELECT coalesce(max(seq),0) FROM _ib_touch");
  sqlite3_int64 dup = q1(db, "SELECT count(*) FROM (SELECT 1 FROM t INDEXED BY ix WHERE u IS NOT NULL GROUP BY u HAVING count(*)>1)");
  ex(db, "COMMIT");
  *valid_ms = now_ms() - t0;
  if (other_after_snapshot) ex(other_after_snapshot, "INSERT INTO t(id,u) VALUES(99999999, (SELECT u FROM t WHERE u IS NOT NULL LIMIT 1))");
  double t1 = now_ms();
  ex(db, "BEGIN IMMEDIATE");
  char *sql = fmt("SELECT count(*) FROM _ib_touch WHERE seq > %lld", mark);
  *touched = q1(db, sql);
  sqlite3_free(sql);
  if (!dup) {
    sql = fmt("SELECT count(*) FROM (SELECT DISTINCT k FROM _ib_touch WHERE seq > %lld) tk WHERE (SELECT count(*) FROM t INDEXED BY ix WHERE u = tk.k) > 1", mark);
    dup = q1(db, sql);
    sqlite3_free(sql);
  }
  ex(db, "DROP TRIGGER _ib_touch_i; DROP TRIGGER _ib_touch_u; DROP TABLE _ib_touch");
  if (!dup) {
    char *isql = index_sql(s, 1, s->where);
    set_index_sql(db, s, isql);
    sqlite3_free(isql);
  }
  ex(db, "COMMIT");
  *excl_ms = now_ms() - t1;
  return dup ? 1 : 0;
}

static void ib_build_all(sqlite3 *db, Spec *s, int n, int udb) {
  ib_start(db, s, udb);
  for (;;) {
    double e;
    int rc;
    int r = ib_batch(db, s, n, udb, &e, &rc);
    if (r) break;
  }
}

/* Deterministic semantics demo. Rows id 1..2000 with u=id, plus a
** pre-existing duplicate u=777777 on ids 1 and 2 (built last). After the
** first batch, the application runs INSERT OR REPLACE with u=1900. */
static int mode_usem(const char *path, const char *variant) {
  unlink(path);
  sqlite3 *db = open_db(path);
  create_tables(db);
  ex(db, "WITH RECURSIVE c(i) AS (SELECT 3 UNION ALL SELECT i+1 FROM c WHERE i<2000) INSERT INTO t(id,u) SELECT i,i FROM c");
  ex(db, "INSERT INTO t(id,u) VALUES(1,777777),(2,777777)");
  sqlite3 *app = open_db(path);
  int prog = !strcmp(variant, "prog");
  Spec *s = find_spec(prog ? "uprog" : "udef");
  ib_start(db, s, prog);
  double e;
  int rc, r;
  r = ib_batch(db, s, 500, prog, &e, &rc);
  int arc = sqlite3_exec(app, "INSERT OR REPLACE INTO t(id,u) VALUES(5000,1900)", 0, 0, 0);
  printf("variant=%s: app INSERT OR REPLACE(u=1900) rc=%d; rows with u=1900: %lld; row id=1900 present: %lld\n", variant, arc,
         q1(app, "SELECT count(*) FROM t WHERE u=1900"), q1(app, "SELECT count(*) FROM t WHERE id=1900"));
  arc = sqlite3_exec(app, "INSERT INTO t(id,u) VALUES(5001,1800)", 0, 0, 0);
  printf("variant=%s: app plain INSERT(u=1800) rc=%d (%s)\n", variant, arc, arc ? sqlite3_errmsg(app) : "ok");
  for (r = 0; r == 0;) r = ib_batch(db, s, 500, prog, &e, &rc);
  if (r < 0) printf("variant=%s: build failed in a batch (rc=%d)\n", variant, rc);
  else {
    double ex_ms, v_ms;
    long long tch;
    int d = unique_finish(db, s, 0, &ex_ms, &v_ms, &tch);
    printf("variant=%s: build %s at validation\n", variant, d ? "failed (duplicate)" : "succeeded");
  }
  printf("variant=%s: afterwards row id=1900 present: %lld, index sql: %s\n", variant, q1(app, "SELECT count(*) FROM t WHERE id=1900"),
         qtext(app, "SELECT sql FROM sqlite_schema WHERE name='ix'"));
  sqlite3_close(app);
  sqlite3_close(db);
  return 0;
}

/* Concurrent deferred-unique build: writers with non-colliding u values;
** optionally inject one duplicate after the validation snapshot. */
static int mode_udef(const char *path, long long rows, int nwriters, int inject) {
  Spec *s = find_spec("udef");
  fresh_db(path, s, rows, 31337);
  sqlite3 *b = open_db(path), *v = open_db(path), *inj = inject ? open_db(path) : 0;
  Worker ws[8] = {0};
  pthread_t th[8];
  for (int i = 0; i < nwriters; i++) {
    ws[i] = (Worker){.path = path, .spec = s, .id = i, .pace_us = 100, .uniq_u = 1};
    pthread_create(&th[i], 0, writer_main, &ws[i]);
  }
  usleep(100000);
  ib_build_all(b, s, 1000, 0);
  usleep(300000);
  double ex_ms, v_ms;
  long long tch;
  int d = unique_finish(b, s, inj, &ex_ms, &v_ms, &tch);
  usleep(200000);
  for (int i = 0; i < nwriters; i++) ws[i].stop = 1;
  for (int i = 0; i < nwriters; i++) pthread_join(th[i], 0);
  long long wops = 0, wcons = 0, werr = 0;
  for (int i = 0; i < nwriters; i++) wops += ws[i].ops, wcons += ws[i].uniq_rejects, werr += ws[i].errors;
  long long e = 0;
  int ok = check_integrity(v, "t") && check_content(v, s, &e);
  printf("udef rows=%lld inject=%d: result=%s validation_read_ms=%.1f final_excl_ms=%.2f touched_after_snapshot=%lld writer_ops=%lld writer_constraint=%lld writer_errors=%lld integrity+content=%s entries=%lld\n  sql=%s\n",
         rows, inject, d ? "duplicate found, stays non-unique" : "UNIQUE", v_ms, ex_ms, tch, wops, wcons, werr, ok ? "ok" : "BAD", e,
         qtext(v, "SELECT sql FROM sqlite_schema WHERE name='ix'"));
  if (!d) {
    int rc = sqlite3_exec(v, "INSERT INTO t(id,u) VALUES(88888888,(SELECT u FROM t WHERE u IS NOT NULL LIMIT 1))", 0, 0, 0);
    printf("  duplicate insert after flip: rc=%d (%s)\n", rc, rc ? sqlite3_errmsg(v) : "accepted!");
  }
  return ok ? 0 : 1;
}

int main(int argc, char **argv) {
  if (argc < 3) {
    fprintf(stderr, "usage: ib check|crash|perf|reload ...\n");
    return 2;
  }
  const char *mode = argv[1], *path = argv[2];
  for (size_t i = 0; i < sizeof specs / sizeof specs[0]; i++) snprintf(specs[i].imp_ord_sql, sizeof specs[i].imp_ord_sql, "ORDER BY %s", specs[i].imp_ord);
  if (!strcmp(mode, "check")) return mode_check(path, find_spec(argv[3]), atoll(argv[4]), atoi(argv[5]), atoi(argv[6]), argc > 7 ? atoi(argv[7]) : 0);
  if (!strcmp(mode, "crash")) return mode_crash(path, find_spec(argv[3]), atoll(argv[4]), atoi(argv[5]));
  if (!strcmp(mode, "perf")) return mode_perf(path, find_spec(argv[3]), atoll(argv[4]), argv[5], atof(argv[6]), atoi(argv[7]));
  if (!strcmp(mode, "ib2check")) return mode_ib2check(path, atoll(argv[3]), atoi(argv[4]), atoi(argv[5]));
  if (!strcmp(mode, "usem")) return mode_usem(path, argv[3]);
  if (!strcmp(mode, "udef")) return mode_udef(path, atoll(argv[3]), atoi(argv[4]), atoi(argv[5]));
  if (!strcmp(mode, "reload")) return mode_reload(path, atoi(argv[3]), atoi(argv[4]), atoi(argv[5]));
  return 2;
}
