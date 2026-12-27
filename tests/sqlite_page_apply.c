/*
** Qualification of Zova's SQLite translation unit and its page module
** (src/zova_sqlite.c, #357): Q1 and the module-level part of Q4 in
** src/zova_sqlite_inventory.md. Gate A row A5 runs it with
** -Dsqlite-invariants, which adds SQLITE_DEBUG, so SQLite's own pager-state
** assertions check the module's call order.
**
**   version  Q1: the linked SQLite is the qualified one
**   byte     P-R7 byte identity over E2's corpus: page sizes 4096 and 65536
**            by auto_vacuum none, incremental and full
**   wset     write-set exactness: an apply to one attached schema starts a
**            write transaction and takes the WAL write lock on it only (H4)
**   cache    the applier's cache after commit, with the mandatory reset (H5)
**   follow   SQL after the images in their transaction (S4 item 21): the files
**            are the ones that the same SQL leaves after an ordinary commit
**   errors   refused inputs leave the database unchanged; the module is not
**            eponymous, lives only in temp and is DIRECTONLY
**   faults   WAL write, fsync and SQLITE_FULL errors injected through a VFS:
**            the apply rolls back, publishes nothing, and the next apply of
**            the same envelope succeeds
**
** Envelopes are built as a standby will receive them: the final image of
** each page over a range of committed WAL frames, plus the last commit's
** database size. Pages are compared from the database files after a
** TRUNCATE checkpoint of both sides, so the test needs no sqlite_dbpage
** (Zova's builds leave it out).
*/
#include <stdint.h>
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

#include "sqlite3.h"
#include "zova_sqlite.h"

#define QUALIFIED_VERSION_NUMBER 3053004
#define QUALIFIED_SOURCE_ID \
  "2026-07-24 19:02:57 bf7c7f30031888f4e796e429ab3978879485813aaca6f641c7b33e4e09459bcc"

static char g_prefix[512];
static int g_fail = 0;

#define CHECK(c, ...)                                                          \
  do {                                                                         \
    if (!(c)) {                                                                \
      printf("  FAIL: " __VA_ARGS__);                                          \
      printf("\n");                                                            \
      g_fail++;                                                                \
    }                                                                          \
  } while (0)

static void die(sqlite3 *db, const char *what) {
  fprintf(stderr, "FATAL %s: %s\n", what, db ? sqlite3_errmsg(db) : "");
  exit(2);
}
static void ex(sqlite3 *db, const char *sql) {
  char *err = 0;
  if (sqlite3_exec(db, sql, 0, 0, &err) != SQLITE_OK) {
    fprintf(stderr, "FATAL %s: %s\n", sql, err ? err : "");
    exit(2);
  }
}
static int exrc(sqlite3 *db, const char *sql) { return sqlite3_exec(db, sql, 0, 0, 0); }
static long long q1(sqlite3 *db, const char *sql) {
  sqlite3_stmt *st;
  long long v;
  if (sqlite3_prepare_v2(db, sql, -1, &st, 0) != SQLITE_OK) die(db, sql);
  v = sqlite3_step(st) == SQLITE_ROW ? sqlite3_column_int64(st, 0) : -1;
  sqlite3_finalize(st);
  return v;
}
static int textIs(sqlite3 *db, const char *sql, const char *want) {
  sqlite3_stmt *st;
  int ok;
  if (sqlite3_prepare_v2(db, sql, -1, &st, 0) != SQLITE_OK) die(db, sql);
  ok = sqlite3_step(st) == SQLITE_ROW && sqlite3_column_text(st, 0) != 0 &&
       strcmp((const char *)sqlite3_column_text(st, 0), want) == 0;
  if (!ok && sqlite3_column_text(st, 0)) printf("    %s: %.300s\n", sql, sqlite3_column_text(st, 0));
  sqlite3_finalize(st);
  return ok;
}
static uint32_t be32(const unsigned char *p) {
  return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | (uint32_t)p[3];
}
static void path(char *out, const char *name) { snprintf(out, 600, "%s%s", g_prefix, name); }
static void rmdb(const char *p) {
  char t[700];
  remove(p);
  snprintf(t, sizeof t, "%s-wal", p);
  remove(t);
  snprintf(t, sizeof t, "%s-shm", p);
  remove(t);
}
static sqlite3 *openDb(const char *p, const char *vfs) {
  sqlite3 *db = 0;
  if (sqlite3_open_v2(p, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, vfs) != SQLITE_OK) die(db, "open");
  return db;
}
static unsigned char *readFile(const char *p, long *size) {
  FILE *f = fopen(p, "rb");
  unsigned char *data;
  long n;
  if (!f) {
    *size = 0;
    return 0;
  }
  fseek(f, 0, SEEK_END);
  n = ftell(f);
  fseek(f, 0, SEEK_SET);
  data = malloc(n ? (size_t)n : 1);
  if (fread(data, 1, (size_t)n, f) != (size_t)n) exit(2);
  fclose(f);
  *size = n;
  return data;
}
static void copyFile(const char *a, const char *b) {
  long n;
  unsigned char *data = readFile(a, &n);
  FILE *o = fopen(b, "wb");
  if (!data || !o || fwrite(data, 1, (size_t)n, o) != (size_t)n) {
    fprintf(stderr, "FATAL copy %s\n", a);
    exit(2);
  }
  fclose(o);
  free(data);
}

/* ---- envelopes ---- */

typedef struct {
  int page_size;
  uint32_t n, cap;
  uint32_t *pgno;
  unsigned char *img;
  uint32_t db_size; /* the last commit's size in pages */
} Envelope;

typedef struct {
  char wal[700];
  long off;
  uint32_t salt1, salt2;
  int page_size;
} WalCursor;

static void envAdd(Envelope *e, uint32_t pg, const unsigned char *data) {
  uint32_t i;
  for (i = 0; i < e->n; i++) {
    if (e->pgno[i] == pg) {
      memcpy(e->img + (size_t)i * e->page_size, data, e->page_size);
      return;
    }
  }
  if (e->n == e->cap) {
    e->cap = e->cap ? e->cap * 2 : 64;
    e->pgno = realloc(e->pgno, e->cap * sizeof(uint32_t));
    e->img = realloc(e->img, (size_t)e->cap * e->page_size);
  }
  e->pgno[e->n] = pg;
  memcpy(e->img + (size_t)e->n * e->page_size, data, e->page_size);
  e->n++;
}
static void envFree(Envelope *e) {
  free(e->pgno);
  free(e->img);
  memset(e, 0, sizeof *e);
}

/* Read the committed frames after the cursor into `e`. A WAL restarted by a
** checkpoint (new salts) is read from its first frame. Returns the number of
** commits read. */
static int walRead(WalCursor *c, Envelope *e) {
  long n, off, frame;
  int commits = 0;
  unsigned char *w = readFile(c->wal, &n);
  Envelope pending = {0};
  if (!w || n < 32) {
    free(w);
    return 0;
  }
  if (c->off == 0 || be32(w + 16) != c->salt1 || be32(w + 20) != c->salt2) {
    c->page_size = (int)be32(w + 8);
    c->salt1 = be32(w + 16);
    c->salt2 = be32(w + 20);
    c->off = 32;
  }
  e->page_size = c->page_size;
  pending.page_size = c->page_size;
  off = c->off;
  frame = 24 + c->page_size;
  while (off + frame <= n) {
    unsigned char *h = w + off;
    if (be32(h + 8) != c->salt1 || be32(h + 12) != c->salt2) break;
    envAdd(&pending, be32(h), h + 24);
    off += frame;
    if (be32(h + 4)) {
      uint32_t i;
      for (i = 0; i < pending.n; i++) envAdd(e, pending.pgno[i], pending.img + (size_t)i * pending.page_size);
      e->db_size = be32(h + 4);
      pending.n = 0;
      c->off = off;
      commits++;
    }
  }
  envFree(&pending);
  free(w);
  return commits;
}

/* Insert envelope `e` into `schema` through temp.zova_page_apply inside the
** caller's transaction: the images up to the final size, then the
** truncation. Returns the first failing result code. */
static int insertEnvelope(sqlite3 *db, const char *schema, const Envelope *e) {
  sqlite3_stmt *ins;
  uint32_t i;
  int rc = SQLITE_OK;
  if (sqlite3_prepare_v2(db, "insert into temp.zova_page_apply(schema, pgno, data) values (?1, ?2, ?3)", -1, &ins, 0) != SQLITE_OK)
    die(db, "prepare insert");
  for (i = 0; i < e->n && rc == SQLITE_OK; i++) {
    if (e->pgno[i] > e->db_size) continue;
    sqlite3_bind_text(ins, 1, schema, -1, SQLITE_STATIC);
    sqlite3_bind_int64(ins, 2, e->pgno[i]);
    sqlite3_bind_blob(ins, 3, e->img + (size_t)i * e->page_size, e->page_size, SQLITE_STATIC);
    rc = sqlite3_step(ins);
    rc = rc == SQLITE_DONE ? SQLITE_OK : sqlite3_reset(ins);
    sqlite3_reset(ins);
  }
  if (rc == SQLITE_OK) {
    sqlite3_bind_text(ins, 1, schema, -1, SQLITE_STATIC);
    sqlite3_bind_int64(ins, 2, (sqlite3_int64)e->db_size + 1);
    sqlite3_bind_null(ins, 3);
    rc = sqlite3_step(ins);
    rc = rc == SQLITE_DONE ? SQLITE_OK : sqlite3_reset(ins);
  }
  sqlite3_finalize(ins);
  return rc;
}

/* One apply: BEGIN (deferred), the rows, COMMIT, then the cache reset. On a
** failure the transaction is rolled back. */
static int applyEnvelope(sqlite3 *db, const char *schema, const Envelope *e) {
  int rc;
  ex(db, "begin");
  rc = insertEnvelope(db, schema, e);
  if (rc == SQLITE_OK) rc = exrc(db, "commit");
  if (rc != SQLITE_OK && !sqlite3_get_autocommit(db)) exrc(db, "rollback");
  sqlite3_db_release_memory(db);
  return rc;
}

/* Whether byte `at` of b-tree page `x` is in the gap between the cell pointers
** and the cells, which SQLite never reads: `y` has the same page header. */
static int inGap(const unsigned char *x, const unsigned char *y, int first, long at) {
  int head = first ? 100 : 0, type = x[head];
  int cells = x[head + 3] << 8 | x[head + 4], start = x[head + 5] << 8 | x[head + 6];
  if (type != 2 && type != 5 && type != 10 && type != 13) return 0;
  if (memcmp(x + head, y + head, 8)) return 0;
  return at >= head + (type < 8 ? 12 : 8) + 2 * cells && at < (start ? start : 65536);
}

/* Compare two database files page by page after a TRUNCATE checkpoint of
** each, excluding page 1 bytes 24-27 and 92-99 (P-R7), and with `gaps` the
** unused gap of a b-tree page. Returns the number of differing pages, or -1
** if the page counts differ. */
static int compareLive(sqlite3 *a_db, const char *a, sqlite3 *b_db, const char *b, int page_size, int *excluded, int gaps) {
  long na, nb, i;
  int diff = 0;
  unsigned char *x, *y;
  ex(a_db, "pragma wal_checkpoint(truncate)");
  ex(b_db, "pragma wal_checkpoint(truncate)");
  x = readFile(a, &na);
  y = readFile(b, &nb);
  if (na != nb) {
    printf("    files differ in size: %ld and %ld bytes\n", na, nb);
    free(x);
    free(y);
    return -1;
  }
  for (i = 0; i < na; i++) {
    long pg = i / page_size + 1, at = i % page_size;
    if (x[i] == y[i]) continue;
    if (pg == 1 && ((at >= 24 && at < 28) || (at >= 92 && at < 100))) {
      (*excluded)++;
      continue;
    }
    if (gaps && inGap(x + (pg - 1) * page_size, y + (pg - 1) * page_size, pg == 1, at)) continue;
    diff++;
    if (diff <= 3) printf("    page %ld differs at byte %ld\n", pg, at);
    i = pg * page_size - 1; /* next page */
  }
  free(x);
  free(y);
  return diff;
}

static int comparePages(sqlite3 *a_db, const char *a, sqlite3 *b_db, const char *b, int page_size, int *excluded) {
  return compareLive(a_db, a, b_db, b, page_size, excluded, 0);
}

/* ---- Q1 ---- */

static void version(void) {
  sqlite3 *db = openDb(":memory:", 0);
  int rc;
  printf("  version %s, source id %.20s...\n", sqlite3_libversion(), sqlite3_sourceid());
  CHECK(sqlite3_libversion_number() == QUALIFIED_VERSION_NUMBER, "Q1: linked SQLite %d is not the qualified %d", sqlite3_libversion_number(), QUALIFIED_VERSION_NUMBER);
  CHECK(strcmp(sqlite3_sourceid(), QUALIFIED_SOURCE_ID) == 0, "Q1: linked source id is not the qualified one");
  rc = zova_page_apply_register(db);
  CHECK(rc == SQLITE_OK, "Q1: registration failed: %d", rc);
  sqlite3_close(db);
}

/* ---- P-R7 byte replay over E2's corpus ---- */

static const char *corpus[] = {
    "create table t1(id integer primary key, v text); create index t1_v on t1(v);"
    "create table t2(k text primary key, b blob) without rowid;",
    "with recursive c(i) as (select 1 union all select i+1 from c where i<3000) insert into t1 select i, hex(randomblob(40)) from c;",
    "with recursive c(i) as (select 1 union all select i+1 from c where i<40) insert into t2 select 'k'||i, randomblob(200000) from c;",
    "update t2 set b = randomblob(90000) where cast(substr(k, 2) as int) % 3 = 0; update t1 set v = hex(randomblob(60)) where id % 7 = 0;",
    "delete from t1 where id % 2 = 0; delete from t2 where k > 'k3';",
    "create index t1_v2 on t1(substr(v, 1, 8)); drop index t1_v; create table t3(x); insert into t3 values (1), (2);",
    "drop table t3; delete from t2;",
    "pragma incremental_vacuum(50);",
    "vacuum;",
    "with recursive c(i) as (select 1 union all select i+1 from c where i<500) insert into t2 select 'z'||i, randomblob(3000) from c;",
    "delete from t1 where id > 1000; pragma incremental_vacuum;",
};
#define CORPUS_STEPS ((int)(sizeof corpus / sizeof corpus[0]))

static void byteReplay(int page_size, const char *auto_vacuum) {
  char src[600], stb[600], name[64], sql[200];
  sqlite3 *s, *d;
  WalCursor cur;
  int i, envelopes = 0, bad = 0, excluded = 0, freelist_nonzero = 0, shrinks = 0, growths = 0;
  long long prev_pages;
  snprintf(name, sizeof name, "byte-src-%d-%s.db", page_size, auto_vacuum);
  path(src, name);
  snprintf(name, sizeof name, "byte-stb-%d-%s.db", page_size, auto_vacuum);
  path(stb, name);
  rmdb(src);
  rmdb(stb);
  s = openDb(src, 0);
  snprintf(sql, sizeof sql, "pragma page_size=%d; pragma auto_vacuum=%s; pragma journal_mode=wal; pragma wal_autocheckpoint=0;", page_size, auto_vacuum);
  ex(s, sql);
  ex(s, "create table seed(x); insert into seed values (1); pragma wal_checkpoint(truncate);");
  copyFile(src, stb);
  d = openDb(stb, 0);
  ex(d, "pragma journal_mode=wal; pragma wal_autocheckpoint=0;");
  if (zova_page_apply_register(d) != SQLITE_OK) die(d, "register");
  memset(&cur, 0, sizeof cur);
  snprintf(cur.wal, sizeof cur.wal, "%s-wal", src);
  prev_pages = q1(s, "pragma page_count");
  for (i = 0; i < CORPUS_STEPS; i++) {
    Envelope e = {0};
    long long pages;
    int diff, rc;
    ex(s, corpus[i]);
    /* H6: under FULL auto-vacuum a source commit leaves no free pages, so
    ** the standby's autoVacuumCommit is a no-op (S4 item 6). */
    if (!strcmp(auto_vacuum, "full") && q1(s, "pragma freelist_count") != 0) freelist_nonzero++;
    if (walRead(&cur, &e) == 0) {
      envFree(&e);
      continue;
    }
    pages = q1(s, "pragma page_count");
    if (pages < prev_pages) shrinks++;
    if (pages > prev_pages) growths++;
    prev_pages = pages;
    rc = applyEnvelope(d, "main", &e);
    if (rc != SQLITE_OK) {
      bad++;
      printf("    step %d: apply failed: %s\n", i, sqlite3_errmsg(d));
    }
    envFree(&e);
    envelopes++;
    diff = comparePages(s, src, d, stb, page_size, &excluded);
    if (diff != 0) {
      bad++;
      printf("    step %d: %d differing pages\n", i, diff);
    }
    if (!textIs(d, "pragma integrity_check", "ok")) bad++;
  }
  printf("  byte page_size=%-5d auto_vacuum=%-11s envelopes %2d, shrinks %d, growths %d, mismatches %d, page-1 excluded-byte diffs %d\n",
         page_size, auto_vacuum, envelopes, shrinks, growths, bad, excluded);
  CHECK(bad == 0, "P-R7 byte replay page_size=%d auto_vacuum=%s", page_size, auto_vacuum);
  CHECK(envelopes >= 8 && shrinks >= 1 && growths >= 1, "corpus did not grow and shrink (page_size=%d auto_vacuum=%s)", page_size, auto_vacuum);
  if (!strcmp(auto_vacuum, "full")) CHECK(freelist_nonzero == 0, "H6: FULL auto-vacuum left free pages after a commit");
  sqlite3_close(d);
  sqlite3_close(s);
  rmdb(src);
  rmdb(stb);
}

/* ---- H4 write set ---- */

static void writeSet(void) {
  char m[600], a1[600], a2[600], src[600], sql[2000];
  const char *files[3];
  const char *names[] = {"none", "read", "write"};
  int state[3], locked[3], i;
  sqlite3 *s, *d;
  WalCursor cur;
  Envelope e = {0};
  path(m, "wset-main.db");
  path(a1, "wset-a1.db");
  path(a2, "wset-a2.db");
  path(src, "wset-src.db");
  rmdb(m);
  rmdb(a1);
  rmdb(a2);
  rmdb(src);
  s = openDb(src, 0);
  ex(s, "pragma journal_mode=wal; pragma wal_autocheckpoint=0; create table t(x); pragma wal_checkpoint(truncate);");
  copyFile(src, a1);
  for (i = 0; i < 2; i++) {
    sqlite3 *x = openDb(i ? a2 : m, 0);
    ex(x, "pragma journal_mode=wal; create table t(x);");
    sqlite3_close(x);
  }
  ex(s, "insert into t values (1), (2);");
  memset(&cur, 0, sizeof cur);
  snprintf(cur.wal, sizeof cur.wal, "%s-wal", src);
  walRead(&cur, &e);
  d = openDb(m, 0);
  snprintf(sql, sizeof sql, "attach '%s' as a1; attach '%s' as a2;", a1, a2);
  ex(d, sql);
  if (zova_page_apply_register(d) != SQLITE_OK) die(d, "register");
  ex(d, "begin");
  CHECK(insertEnvelope(d, "a1", &e) == SQLITE_OK, "wset: insert failed: %s", sqlite3_errmsg(d));
  state[0] = sqlite3_txn_state(d, "main");
  state[1] = sqlite3_txn_state(d, "a1");
  state[2] = sqlite3_txn_state(d, "a2");
  files[0] = m;
  files[1] = a1;
  files[2] = a2;
  /* Whose WAL write lock is held: another connection's BEGIN IMMEDIATE. */
  for (i = 0; i < 3; i++) {
    sqlite3 *o = openDb(files[i], 0);
    int rc;
    sqlite3_busy_timeout(o, 0);
    rc = exrc(o, "begin immediate");
    locked[i] = rc == SQLITE_BUSY;
    if (rc == SQLITE_OK) ex(o, "rollback");
    sqlite3_close(o);
  }
  ex(d, "commit");
  sqlite3_db_release_memory(d);
  printf("  wset txn_state main=%s a1=%s a2=%s; WAL write lock held: main=%d a1=%d a2=%d\n",
         names[state[0]], names[state[1]], names[state[2]], locked[0], locked[1], locked[2]);
  CHECK(state[0] != SQLITE_TXN_WRITE && state[1] == SQLITE_TXN_WRITE && state[2] != SQLITE_TXN_WRITE,
        "H4: the write transaction is not on a1 only");
  CHECK(!locked[0] && locked[1] && !locked[2], "H4: the WAL write lock is not on a1 only");
  CHECK(q1(d, "select count(*) from a1.t") == 2, "wset: a1 does not hold the applied rows");
  envFree(&e);
  sqlite3_close(d);
  sqlite3_close(s);
  rmdb(m);
  rmdb(a1);
  rmdb(a2);
  rmdb(src);
}

/* ---- H5 cache coherence ---- */

static void cache(int reset) {
  char src[600], stb[600];
  sqlite3 *s, *d;
  WalCursor cur;
  Envelope e = {0};
  long long before, rows, n, rows2;
  int write_rc, check1, check2, check3, ok;
  path(src, "cache-src.db");
  path(stb, "cache-stb.db");
  rmdb(src);
  rmdb(stb);
  s = openDb(src, 0);
  ex(s, "pragma journal_mode=wal; pragma wal_autocheckpoint=0;"
        "create table m(k integer primary key, n int, mask int); insert into m values (0, 1, 3);"
        "create table t(id integer primary key, v); insert into t values (1, 'a'), (2, 'b'); pragma wal_checkpoint(truncate);");
  copyFile(src, stb);
  ex(s, "update m set n = 123456789012, mask = 7 where k = 0;"
        "with recursive c(i) as (select 3 union all select i+1 from c where i<400) insert into t select i, hex(randomblob(20)) from c;");
  memset(&cur, 0, sizeof cur);
  snprintf(cur.wal, sizeof cur.wal, "%s-wal", src);
  walRead(&cur, &e);
  d = openDb(stb, 0);
  ex(d, "pragma journal_mode=wal;");
  if (zova_page_apply_register(d) != SQLITE_OK) die(d, "register");
  /* Decode the b-tree pages on the applier first. */
  before = q1(d, "select count(*) from t") + q1(d, "select n from m");
  ex(d, "begin");
  CHECK(insertEnvelope(d, "main", &e) == SQLITE_OK, "cache: insert failed: %s", sqlite3_errmsg(d));
  ex(d, "commit");
  if (reset) sqlite3_db_release_memory(d);
  rows = q1(d, "select count(*) from t");
  n = q1(d, "select n from m where k = 0");
  check1 = textIs(d, "pragma integrity_check", "ok");
  /* Then a b-tree write on the same connection, as a promoted standby would. */
  write_rc = exrc(d, "insert into t values (1000, 'after'); update m set n = 5 where k = 0;");
  check2 = textIs(d, "pragma integrity_check", "ok");
  sqlite3_close(d);
  d = openDb(stb, 0);
  rows2 = q1(d, "select count(*) from t");
  check3 = textIs(d, "pragma integrity_check", "ok");
  ok = rows == 400 && n == 123456789012LL && check1 && write_rc == SQLITE_OK && check2 && rows2 == 401 && check3;
  printf("  cache %-14s (read %lld before) after apply: rows %lld (want 400), n %lld (want 123456789012); write rc %d; reopened rows %lld (want 401): %s\n",
         reset ? "release_memory" : "no reset", before, rows, n, write_rc, rows2, ok ? "correct" : "WRONG");
  if (reset) CHECK(ok, "H5: the applier's cache is wrong after release_memory");
  else printf("    (the no-reset outcome is informational: the reset is mandatory)\n");
  envFree(&e);
  sqlite3_close(d);
  sqlite3_close(s);
  rmdb(src);
  rmdb(stb);
}

/* ---- S4 item 21: SQL after the images, in their transaction ---- */

#define ROWS(t, a, b, n)                                                                              \
  "with recursive c(i) as (select " #a " union all select i+1 from c where i<" #b ") insert into " t \
  "(id, v, b) select i, 'n'||i, zeroblob(" #n ")||i from c;"

static const char *follow_setup =
    "create table stores(kind text, name text, path text, extra blob, primary key(kind, name));"
    "insert into stores values ('object','a','/a',zeroblob(900)), ('vector','b','/b',zeroblob(900)), ('graph','c','/c',zeroblob(900));"
    "create table outcomes(xid blob primary key, outcome int) without rowid;"
    "create table mark(k integer primary key, n int); insert into mark values (0, 1);"
    "create table f1(id integer primary key, v text, b blob); create index f1_v on f1(v);"
    "create table f2(id integer primary key, v text, b blob); create index f2_v on f2(v);" ROWS("f1", 1, 900, 200) ROWS("f2", 1, 700, 300);

/* What the images change, and SQL that only fits what they brought. */
static const struct {
  const char *what, *images, *sql;
} follows[] = {
    {"rows", "insert into f1 values (100000, 'p', x'01'); update mark set n = 2;", ""},
    {"growth", ROWS("f1", 5000, 7000, 300) "update mark set n = 2;", ""},
    {"shrink", "drop table f2; delete from f1 where id > 50; create table f2(id integer primary key, v text, b blob);", ""},
    {"free pages", "delete from f2 where id % 3 <> 0;", ""},
    {"stores", "update stores set path = '/moved'; insert into stores values ('object','d','/d',zeroblob(3000)); insert into outcomes values (x'01', 1);", ""},
    {"new table", "create table n1(id integer primary key, v text, b blob); create index n1_v on n1(v);" ROWS("n1", 1, 900, 100), ROWS("n1", 2000, 2400, 80) "delete from n1 where id % 2 = 0;"},
    {"alter", "alter table f1 add column w int default 5; alter table f2 rename to f3; create view vv as select * from f1;", "update f1 set w = id where id < 40; insert into f3 select id + 5000, v, b from f3 where id < 9; select count(*) from vv;"},
    {"drop", "drop index f1_v; create index f1_w on f1(b, v); drop table f2; create table f2(z text, y int); insert into f2 values ('new', 1);", "delete from f1 where v = 'n30'; insert into f2 values ('more', 2);"},
};
#define FOLLOWS ((int)(sizeof follows / sizeof follows[0]))

/* A row less, a few more, and enough to allocate and free pages. `%s` is the
** schema. */
static const char *follow_sql =
    "delete from stores where name = 'c'; insert or replace into outcomes values (x'aa01', 1), (x'aa02', 2); update mark set n = n + 5;"
    "create table %s.h(id integer primary key, v text, b blob);" ROWS("h", 1, 900, 500)
    "delete from h where id % 5 = 0; insert into outcomes select cast(id as blob), 1 from h; drop table h;"
    ROWS("f1", 20000, 20400, 700) "delete from f1 where id between 20 and 45;";

enum { FOLLOW_COMMIT, FOLLOW_ROLLBACK, FOLLOW_SAVEPOINT };

/* The images of a commit on the source, then SQL on them. The source runs the
** same SQL after its commit. `complete` 0 leaves the row that must come
** between them out. Returns 0 if both files are the same. */
static int follow(int which, int page_size, const char *auto_vacuum, int attached, int mode, int complete) {
  char src[600], stb[600], other[600], sql[1000], more[2000];
  const char *schema = attached ? "a1" : "main";
  sqlite3 *s, *d;
  sqlite3_stmt *held;
  WalCursor cur;
  Envelope e = {0};
  int round, excluded = 0, rc = SQLITE_OK, bad = 0;
  path(src, "follow-src.db");
  path(stb, "follow-stb.db");
  path(other, "follow-main.db");
  rmdb(src);
  rmdb(stb);
  rmdb(other);
  snprintf(more, sizeof more, follow_sql, schema);
  s = openDb(src, 0);
  snprintf(sql, sizeof sql, "pragma page_size=%d; pragma auto_vacuum=%s; pragma journal_mode=wal; pragma wal_autocheckpoint=0;", page_size, auto_vacuum);
  ex(s, sql);
  ex(s, follow_setup);
  ex(s, "pragma wal_checkpoint(truncate);");
  copyFile(src, stb);
  memset(&cur, 0, sizeof cur);
  snprintf(cur.wal, sizeof cur.wal, "%s-wal", src);
  ex(s, "begin");
  ex(s, follows[which].images);
  ex(s, "commit");
  if (!strcmp(auto_vacuum, "none") && !strcmp(follows[which].what, "shrink")) ex(s, "vacuum");
  walRead(&cur, &e);
  d = openDb(attached ? other : stb, 0);
  if (attached) {
    snprintf(sql, sizeof sql, "pragma journal_mode=wal; create table unrelated(x); attach '%s' as a1; pragma a1.journal_mode=wal;", stb);
    ex(d, sql);
  }
  ex(d, "pragma wal_autocheckpoint=0;");
  if (zova_page_apply_register(d) != SQLITE_OK) die(d, "register");
  /* Decode pages and parse the schema first, and keep a statement. */
  q1(d, "select sum(length(b)) + (select count(*) from stores) + (select count(*) from f2 where v > 'n3') from f1");
  if (sqlite3_prepare_v2(d, "update mark set n = n + 1", -1, &held, 0) != SQLITE_OK) die(d, "prepare held");
  for (round = mode == FOLLOW_ROLLBACK ? 0 : 1; round < 2; round++) {
    ex(d, "begin");
    rc = insertEnvelope(d, schema, &e);
    if (rc == SQLITE_OK && complete) {
      snprintf(sql, sizeof sql, "insert into temp.zova_page_apply(schema) values ('%s')", schema);
      rc = exrc(d, sql);
    }
    if (rc == SQLITE_OK && mode == FOLLOW_SAVEPOINT) {
      rc = exrc(d, "savepoint x");
      if (rc == SQLITE_OK) rc = exrc(d, more);
      if (rc == SQLITE_OK) rc = exrc(d, "rollback to x; release x");
    }
    if (rc == SQLITE_OK) {
      sqlite3_step(held);
      rc = sqlite3_reset(held);
    }
    if (rc == SQLITE_OK) rc = exrc(d, more);
    if (rc == SQLITE_OK) rc = exrc(d, follows[which].sql);
    if (rc == SQLITE_OK) rc = exrc(d, round ? "commit" : "rollback");
    if (rc != SQLITE_OK) break;
    if (!round && q1(d, "select (select count(*) from f1) * 10000 + (select count(*) from f2) * 10 + (select count(*) from stores)") != 9007003) bad++;
  }
  if (rc != SQLITE_OK) {
    bad++;
    if (complete) printf("    follow: %s\n", sqlite3_errmsg(d));
    if (!sqlite3_get_autocommit(d)) exrc(d, "rollback");
  } else {
    snprintf(sql, sizeof sql, "pragma %s.integrity_check", schema);
    if (!textIs(d, sql, "ok")) bad++;
    snprintf(more, sizeof more, follow_sql, "main");
    ex(s, "begin; update mark set n = n + 1;");
    if (mode == FOLLOW_SAVEPOINT) {
      ex(s, "savepoint x");
      ex(s, more);
      ex(s, "rollback to x; release x");
    }
    ex(s, more);
    ex(s, follows[which].sql);
    ex(s, "commit");
  }
  sqlite3_finalize(held);
  sqlite3_close(d);
  if (!bad) {
    d = openDb(stb, 0);
    if (!textIs(d, "pragma integrity_check", "ok") || compareLive(s, src, d, stb, page_size, &excluded, 1) != 0) bad++;
    sqlite3_close(d);
  }
  sqlite3_close(s);
  envFree(&e);
  rmdb(src);
  rmdb(stb);
  rmdb(other);
  return bad;
}

static void followAll(void) {
  static const char *vacuums[] = {"none", "incremental", "full"};
  static const int others[] = {512, 65536};
  int i, k, runs = 0, bad = 0;
#ifndef ZOVA_SQLITE_INVARIANTS
  int wrong = 0;
#endif
  for (i = 0; i < FOLLOWS; i++) {
    for (k = 0; k < 6; k++) {
      /* 4096 with each auto_vacuum, the other sizes, and attached. */
      int size = k < 3 || k == 5 ? 4096 : others[k - 3], one;
      const char *vacuum = vacuums[(k < 3 ? k : i + k) % 3];
      if (k == 5 && strstr(follows[i].images, "f3")) continue; /* a view in a1 */
      one = follow(i, size, vacuum, k == 5, (i + k) % 3, 1);
      CHECK(one == 0, "follow: %s, page_size=%d auto_vacuum=%s attached=%d mode=%d", follows[i].what, size, vacuum, k == 5, (i + k) % 3);
      runs++;
      bad += one != 0;
    }
#ifndef ZOVA_SQLITE_INVARIANTS
    wrong += follow(i, 4096, "none", 0, FOLLOW_COMMIT, 0) != 0; /* SQLite's assertions would stop it */
#endif
  }
  printf("  follow %d runs, %d wrong\n", runs, bad);
#ifndef ZOVA_SQLITE_INVARIANTS
  printf("  follow without the row between images and SQL: %d of %d wrong\n", wrong, FOLLOWS);
  CHECK(wrong > 0, "follow: the check does not see SQL on images that are not complete");
#endif
}

/* ---- refusals ---- */

static void errors(void) {
  char m[600], sql[700];
  unsigned char page[4096];
  sqlite3 *d, *plain;
  long long size0;
  int refused = 0, n, i, rc;
  struct {
    const char *what, *sql;
    int bytes;
    long long pgno;
    int pgno_as_text;
  } cases[] = {
      {"wrong size", "insert into temp.zova_page_apply values ('main', ?2, ?1)", 100, 2, 0},
      {"pending-byte page", "insert into temp.zova_page_apply values ('main', ?2, ?1)", 4096, 0x40000000 / 4096 + 1, 0},
      {"temp schema", "insert into temp.zova_page_apply values ('temp', ?2, ?1)", 4096, 2, 0},
      {"unknown schema", "insert into temp.zova_page_apply values ('nope', ?2, ?1)", 4096, 2, 0},
      {"null schema", "insert into temp.zova_page_apply values (null, ?2, ?1)", 4096, 2, 0},
      {"page 0", "insert into temp.zova_page_apply values ('main', ?2, ?1)", 4096, 0, 0},
      {"text page number", "insert into temp.zova_page_apply values ('main', ?2, ?1)", 4096, 2, 1},
      {"truncate to 0", "insert into temp.zova_page_apply values ('main', 1, null)", 0, 0, 0},
      {"update", "update temp.zova_page_apply set data = ?1 where pgno = ?2", 4096, 2, 0},
      {"delete", "delete from temp.zova_page_apply where ?1 is not null and pgno = ?2", 4096, 2, 0},
      {"main table", "insert into main.zova_page_apply values ('main', ?2, ?1)", 4096, 2, 0},
  };
  memset(page, 0, sizeof page);
  path(m, "errors.db");
  rmdb(m);
  d = openDb(m, 0);
  ex(d, "pragma journal_mode=wal; create table t(x); insert into t values (1);");
  if (zova_page_apply_register(d) != SQLITE_OK) die(d, "register");
  size0 = q1(d, "pragma page_count");
  n = (int)(sizeof cases / sizeof cases[0]);
  for (i = 0; i < n; i++) {
    sqlite3_stmt *st;
    int ok;
    ex(d, "begin");
    rc = sqlite3_prepare_v2(d, cases[i].sql, -1, &st, 0);
    if (rc == SQLITE_OK) {
      sqlite3_bind_blob(st, 1, page, cases[i].bytes, SQLITE_STATIC);
      if (cases[i].pgno_as_text) sqlite3_bind_text(st, 2, "two", -1, SQLITE_STATIC);
      else sqlite3_bind_int64(st, 2, cases[i].pgno);
      rc = sqlite3_step(st);
      sqlite3_finalize(st);
    }
    /* UPDATE and DELETE scan nothing, so they change nothing. */
    ok = rc != SQLITE_DONE || !strcmp(cases[i].what, "update") || !strcmp(cases[i].what, "delete");
    printf("  errors %-18s rc %d %s\n", cases[i].what, rc, rc == SQLITE_DONE ? "(no row matched)" : sqlite3_errmsg(d));
    refused += ok;
    ex(d, "rollback");
  }
  CHECK(refused == n, "refusals: %d of %d refused", refused, n);

  /* DIRECTONLY: not from a trigger. */
  rc = exrc(d, "create temp trigger tr after insert on t begin insert into temp.zova_page_apply values ('main', 2, zeroblob(4096)); end; insert into t values (2);");
  printf("  errors %-18s rc %d %s\n", "trigger use", rc, sqlite3_errmsg(d));
  CHECK(rc != SQLITE_OK, "DIRECTONLY: trigger use allowed");
  exrc(d, "drop trigger if exists temp.tr");

  /* Not eponymous and temp only: no table outside temp, none can be made. */
  rc = exrc(d, "create virtual table main.apply_copy using zova_page_apply");
  printf("  errors %-18s rc %d %s\n", "create in main", rc, sqlite3_errmsg(d));
  CHECK(rc != SQLITE_OK, "zova_page_apply created in main");
  CHECK(q1(d, "select count(*) from main.sqlite_schema where sql like '%zova_page_apply%'") == 0, "main's schema names zova_page_apply");

  CHECK(q1(d, "pragma page_count") == size0 && textIs(d, "pragma quick_check", "ok"), "refusals changed the database");
  CHECK(q1(d, "select count(*) from t") == 1, "refusals changed table t");
  sqlite3_close(d);

  /* Without registration the module does not exist. */
  plain = openDb(m, 0);
  snprintf(sql, sizeof sql, "insert into zova_page_apply values ('main', 2, zeroblob(4096))");
  rc = exrc(plain, sql);
  printf("  errors %-18s rc %d %s\n", "unregistered", rc, sqlite3_errmsg(plain));
  CHECK(rc != SQLITE_OK, "zova_page_apply usable without registration");
  sqlite3_close(plain);
  rmdb(m);
}

/* ---- I/O faults through a VFS shim ---- */

enum { FAULT_NONE, FAULT_WRITE, FAULT_SYNC, FAULT_FULL };
static int g_fault_kind = FAULT_NONE;
static int g_fault_countdown = 0; /* WAL writes or syncs before the fault */
static int g_fault_hits = 0;
static sqlite3_vfs *g_base_vfs = 0;

typedef struct FaultFile {
  sqlite3_file base;
  int is_wal;
  sqlite3_file *real;
} FaultFile;

static int faultArmed(int kind) {
  if (g_fault_kind != kind) return 0;
  if (g_fault_countdown > 0) {
    g_fault_countdown--;
    return 0;
  }
  g_fault_hits++;
  return 1;
}

static int fClose(sqlite3_file *f) {
  FaultFile *p = (FaultFile *)f;
  int rc = p->real->pMethods ? p->real->pMethods->xClose(p->real) : SQLITE_OK;
  sqlite3_free(p->real);
  return rc;
}
static int fRead(sqlite3_file *f, void *b, int n, sqlite3_int64 o) {
  FaultFile *p = (FaultFile *)f;
  return p->real->pMethods->xRead(p->real, b, n, o);
}
static int fWrite(sqlite3_file *f, const void *b, int n, sqlite3_int64 o) {
  FaultFile *p = (FaultFile *)f;
  if (p->is_wal && faultArmed(FAULT_WRITE)) return SQLITE_IOERR_WRITE;
  if (p->is_wal && faultArmed(FAULT_FULL)) return SQLITE_FULL;
  return p->real->pMethods->xWrite(p->real, b, n, o);
}
static int fTruncate(sqlite3_file *f, sqlite3_int64 s) {
  FaultFile *p = (FaultFile *)f;
  return p->real->pMethods->xTruncate(p->real, s);
}
static int fSync(sqlite3_file *f, int flags) {
  FaultFile *p = (FaultFile *)f;
  if (p->is_wal && faultArmed(FAULT_SYNC)) return SQLITE_IOERR_FSYNC;
  return p->real->pMethods->xSync(p->real, flags);
}
static int fFileSize(sqlite3_file *f, sqlite3_int64 *s) {
  FaultFile *p = (FaultFile *)f;
  return p->real->pMethods->xFileSize(p->real, s);
}
static int fLock(sqlite3_file *f, int l) {
  FaultFile *p = (FaultFile *)f;
  return p->real->pMethods->xLock(p->real, l);
}
static int fUnlock(sqlite3_file *f, int l) {
  FaultFile *p = (FaultFile *)f;
  return p->real->pMethods->xUnlock(p->real, l);
}
static int fCheckReservedLock(sqlite3_file *f, int *r) {
  FaultFile *p = (FaultFile *)f;
  return p->real->pMethods->xCheckReservedLock(p->real, r);
}
static int fFileControl(sqlite3_file *f, int op, void *a) {
  FaultFile *p = (FaultFile *)f;
  return p->real->pMethods->xFileControl(p->real, op, a);
}
static int fSectorSize(sqlite3_file *f) {
  FaultFile *p = (FaultFile *)f;
  return p->real->pMethods->xSectorSize(p->real);
}
static int fDeviceCharacteristics(sqlite3_file *f) {
  FaultFile *p = (FaultFile *)f;
  return p->real->pMethods->xDeviceCharacteristics(p->real);
}
static int fShmMap(sqlite3_file *f, int i, int s, int e, void volatile **pp) {
  FaultFile *p = (FaultFile *)f;
  return p->real->pMethods->xShmMap(p->real, i, s, e, pp);
}
static int fShmLock(sqlite3_file *f, int o, int n, int flags) {
  FaultFile *p = (FaultFile *)f;
  return p->real->pMethods->xShmLock(p->real, o, n, flags);
}
static void fShmBarrier(sqlite3_file *f) {
  FaultFile *p = (FaultFile *)f;
  p->real->pMethods->xShmBarrier(p->real);
}
static int fShmUnmap(sqlite3_file *f, int d) {
  FaultFile *p = (FaultFile *)f;
  return p->real->pMethods->xShmUnmap(p->real, d);
}

static const sqlite3_io_methods g_fault_methods = {
    2, fClose, fRead, fWrite, fTruncate, fSync, fFileSize, fLock, fUnlock, fCheckReservedLock,
    fFileControl, fSectorSize, fDeviceCharacteristics, fShmMap, fShmLock, fShmBarrier, fShmUnmap,
    0, 0};

static int fOpen(sqlite3_vfs *vfs, const char *name, sqlite3_file *f, int flags, int *out_flags) {
  FaultFile *p = (FaultFile *)f;
  int rc;
  (void)vfs;
  memset(p, 0, sizeof *p);
  p->real = sqlite3_malloc(g_base_vfs->szOsFile);
  if (!p->real) return SQLITE_NOMEM;
  memset(p->real, 0, g_base_vfs->szOsFile);
  rc = g_base_vfs->xOpen(g_base_vfs, name, p->real, flags, out_flags);
  if (rc != SQLITE_OK) {
    sqlite3_free(p->real);
    p->real = 0;
    return rc;
  }
  p->is_wal = (flags & SQLITE_OPEN_WAL) != 0;
  p->base.pMethods = &g_fault_methods;
  return SQLITE_OK;
}
static int fDelete(sqlite3_vfs *v, const char *n, int s) { (void)v; return g_base_vfs->xDelete(g_base_vfs, n, s); }
static int fAccess(sqlite3_vfs *v, const char *n, int f, int *r) { (void)v; return g_base_vfs->xAccess(g_base_vfs, n, f, r); }
static int fFullPathname(sqlite3_vfs *v, const char *n, int o, char *out) { (void)v; return g_base_vfs->xFullPathname(g_base_vfs, n, o, out); }
static void *fDlOpen(sqlite3_vfs *v, const char *n) { (void)v; return g_base_vfs->xDlOpen(g_base_vfs, n); }
static void fDlError(sqlite3_vfs *v, int n, char *m) { (void)v; g_base_vfs->xDlError(g_base_vfs, n, m); }
static void (*fDlSym(sqlite3_vfs *v, void *h, const char *s))(void) { (void)v; return g_base_vfs->xDlSym(g_base_vfs, h, s); }
static void fDlClose(sqlite3_vfs *v, void *h) { (void)v; g_base_vfs->xDlClose(g_base_vfs, h); }
static int fRandomness(sqlite3_vfs *v, int n, char *o) { (void)v; return g_base_vfs->xRandomness(g_base_vfs, n, o); }
static int fSleep(sqlite3_vfs *v, int m) { (void)v; return g_base_vfs->xSleep(g_base_vfs, m); }
static int fCurrentTime(sqlite3_vfs *v, double *t) { (void)v; return g_base_vfs->xCurrentTime(g_base_vfs, t); }
static int fGetLastError(sqlite3_vfs *v, int n, char *b) { (void)v; return g_base_vfs->xGetLastError ? g_base_vfs->xGetLastError(g_base_vfs, n, b) : 0; }
static int fCurrentTimeInt64(sqlite3_vfs *v, sqlite3_int64 *t) { (void)v; return g_base_vfs->xCurrentTimeInt64(g_base_vfs, t); }

static sqlite3_vfs g_fault_vfs;

static void registerFaultVfs(void) {
  g_base_vfs = sqlite3_vfs_find(0);
  memset(&g_fault_vfs, 0, sizeof g_fault_vfs);
  g_fault_vfs.iVersion = 2;
  g_fault_vfs.szOsFile = (int)sizeof(FaultFile);
  g_fault_vfs.mxPathname = g_base_vfs->mxPathname;
  g_fault_vfs.zName = "zova_page_apply_fault";
  g_fault_vfs.xOpen = fOpen;
  g_fault_vfs.xDelete = fDelete;
  g_fault_vfs.xAccess = fAccess;
  g_fault_vfs.xFullPathname = fFullPathname;
  g_fault_vfs.xDlOpen = fDlOpen;
  g_fault_vfs.xDlError = fDlError;
  g_fault_vfs.xDlSym = fDlSym;
  g_fault_vfs.xDlClose = fDlClose;
  g_fault_vfs.xRandomness = fRandomness;
  g_fault_vfs.xSleep = fSleep;
  g_fault_vfs.xCurrentTime = fCurrentTime;
  g_fault_vfs.xGetLastError = fGetLastError;
  g_fault_vfs.xCurrentTimeInt64 = fCurrentTimeInt64;
  if (sqlite3_vfs_register(&g_fault_vfs, 0) != SQLITE_OK) die(0, "register fault vfs");
}

/* One fault case on a fresh source and standby: the source commits one
** envelope, the standby applies it with the fault armed after `countdown`
** WAL writes or syncs of the commit. Returns the number of WAL writes or
** syncs the commit made (with countdown < 0, no fault). */
typedef struct {
  int rc, hits, unchanged, retried, diff;
} FaultResult;

static int faultCase(int kind, int countdown, FaultResult *r) {
  char src[600], stb[600];
  sqlite3 *s, *d, *reader;
  WalCursor cur;
  Envelope e = {0};
  long long rows_before;
  int excluded = 0, counted;
  path(src, "fault-src.db");
  path(stb, "fault-stb.db");
  rmdb(src);
  rmdb(stb);
  s = openDb(src, 0);
  ex(s, "pragma journal_mode=wal; pragma wal_autocheckpoint=0;"
        "create table t(id integer primary key, v); insert into t values (1, 'a'); pragma wal_checkpoint(truncate);");
  copyFile(src, stb);
  ex(s, "with recursive c(i) as (select 2 union all select i+1 from c where i<300) insert into t select i, randomblob(500) from c;");
  memset(&cur, 0, sizeof cur);
  snprintf(cur.wal, sizeof cur.wal, "%s-wal", src);
  walRead(&cur, &e);
  d = openDb(stb, "zova_page_apply_fault");
  ex(d, "pragma journal_mode=wal; pragma synchronous=full;");
  if (zova_page_apply_register(d) != SQLITE_OK) die(d, "register");
  rows_before = q1(d, "select count(*) from t");

  /* The inserts only change pages in the pager cache; the WAL writes and
  ** syncs all happen in COMMIT. */
  ex(d, "begin");
  if (insertEnvelope(d, "main", &e) != SQLITE_OK) die(d, "insert");
  g_fault_kind = kind;
  g_fault_hits = 0;
  g_fault_countdown = countdown < 0 ? 1 << 30 : countdown;
  r->rc = exrc(d, "commit");
  counted = countdown < 0 ? (1 << 30) - g_fault_countdown : -1;
  r->hits = g_fault_hits;
  g_fault_kind = FAULT_NONE;
  if (!sqlite3_get_autocommit(d)) exrc(d, "rollback");
  sqlite3_db_release_memory(d);

  /* A fresh reader sees the old state: nothing was published. */
  reader = openDb(stb, 0);
  r->unchanged = q1(reader, "select count(*) from t") == rows_before && textIs(reader, "pragma integrity_check", "ok");
  sqlite3_close(reader);

  /* The same envelope applies afterwards, with byte identity. */
  r->retried = applyEnvelope(d, "main", &e) == SQLITE_OK;
  r->diff = comparePages(s, src, d, stb, e.page_size, &excluded);
  envFree(&e);
  sqlite3_close(d);
  sqlite3_close(s);
  rmdb(src);
  rmdb(stb);
  return counted;
}

/* For each fault kind, at the first, a middle and the last WAL write or
** sync of the commit: the apply fails, the standby is unchanged for a fresh
** reader, and the same envelope then applies with byte identity. */
static void faults(void) {
  static const struct {
    int kind;
    const char *name;
  } kinds[] = {{FAULT_WRITE, "write"}, {FAULT_SYNC, "fsync"}, {FAULT_FULL, "full"}};
  int k, cases = 0, good = 0;
  registerFaultVfs();
  for (k = 0; k < 3; k++) {
    FaultResult r;
    int total = faultCase(kinds[k].kind, -1, &r), p;
    int positions[3];
    positions[0] = 0;
    positions[1] = total / 2;
    positions[2] = total - 1;
    printf("  faults %-5s commit makes %d WAL %ss\n", kinds[k].name, total, kinds[k].kind == FAULT_SYNC ? "sync" : "write");
    CHECK(total >= 2 && r.rc == SQLITE_OK, "faults: counting run for %s", kinds[k].name);
    for (p = 0; p < 3; p++) {
      if (p > 0 && positions[p] == positions[p - 1]) continue;
      faultCase(kinds[k].kind, positions[p], &r);
      cases++;
      if (r.hits > 0 && r.rc != SQLITE_OK && r.unchanged && r.retried && r.diff == 0) good++;
      printf("  faults %-5s at %d: commit rc %d (%s), fault hit %d, unchanged %d, retry %d, differing pages %d\n",
             kinds[k].name, positions[p], r.rc, sqlite3_errstr(r.rc), r.hits, r.unchanged, r.retried, r.diff);
    }
  }
  CHECK(good == cases, "faults: %d of %d cases rolled back and retried cleanly", good, cases);
  sqlite3_vfs_unregister(&g_fault_vfs);
}

int main(int argc, char **argv) {
  const char *tmp = getenv("TMPDIR");
  int sizes[] = {4096, 65536};
  const char *auto_vacuums[] = {"none", "incremental", "full"};
  int i, j;
  if (argc > 1) tmp = argv[1];
  if (!tmp || !*tmp) tmp = ".";
  snprintf(g_prefix, sizeof g_prefix, "%s/zova-page-apply-%d-", tmp, (int)zova_getpid());
  printf("SQLite page module qualification (SQLITE_DEBUG %s)\n",
#ifdef ZOVA_SQLITE_INVARIANTS
         "on"
#else
         "off"
#endif
  );
  version();
  for (i = 0; i < 2; i++)
    for (j = 0; j < 3; j++) byteReplay(sizes[i], auto_vacuums[j]);
  writeSet();
  cache(0);
  cache(1);
  followAll();
  errors();
  faults();
  printf("page module qualification %s (%d failures)\n", g_fail ? "FAILED" : "passed", g_fail);
  return g_fail ? 1 : 0;
}
