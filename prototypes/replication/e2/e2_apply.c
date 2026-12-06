/*
** E2 (notes/zova-2.0-replication-design.md section 7): the apply module.
** Plain SQLite 3.53.4 compiled from the wrapper TU (c/zova_apply.c) with
** Zova's production flags plus SQLITE_DEBUG; sqlite_dbpage is enabled here
** only to READ pages for the comparisons.
**
**   byte   byte replay of a workload corpus, per envelope, for page sizes
**          4096 and 65536 and auto_vacuum none, incremental and full
**   wset   write-set exactness: which attached files a write transaction
**          and a WAL write lock reach, per registration shape (H4)
**   cache  cache coherence of the applier connection after a commit (H5)
**   errors error injection (wrong size, pending-byte page, temp, unknown
**          schema, update, delete, trigger use)
*/
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <unistd.h>
#include "sqlite3.h"
#include "zova_apply.h"

static const char *g_dir;
static int g_fail = 0;
#define CHECK(c, ...) do { if (!(c)) { printf("  FAIL: " __VA_ARGS__); printf("\n"); g_fail++; } } while (0)

static void die(sqlite3 *db, const char *what) { fprintf(stderr, "FATAL %s: %s\n", what, db ? sqlite3_errmsg(db) : ""); exit(2); }
static void ex(sqlite3 *db, const char *sql) {
  char *e = 0;
  if (sqlite3_exec(db, sql, 0, 0, &e) != SQLITE_OK) { fprintf(stderr, "FATAL %s: %s\n", sql, e); exit(2); }
}
static int exrc(sqlite3 *db, const char *sql) { return sqlite3_exec(db, sql, 0, 0, 0); }
static long long q1(sqlite3 *db, const char *sql) {
  sqlite3_stmt *s; if (sqlite3_prepare_v2(db, sql, -1, &s, 0)) die(db, sql);
  long long v = sqlite3_step(s) == SQLITE_ROW ? sqlite3_column_int64(s, 0) : -1;
  sqlite3_finalize(s); return v;
}
static char *qtext(sqlite3 *db, const char *sql) {
  sqlite3_stmt *s; if (sqlite3_prepare_v2(db, sql, -1, &s, 0)) die(db, sql);
  char *r = sqlite3_step(s) == SQLITE_ROW ? sqlite3_mprintf("%s", sqlite3_column_text(s, 0)) : sqlite3_mprintf("(none)");
  sqlite3_finalize(s); return r;
}
static uint32_t be32(const unsigned char *p) { return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]; }
static void path(char *out, const char *name) { snprintf(out, 600, "%s/%s", g_dir, name); }
static void rmdb(const char *p) {
  char t[700]; unlink(p);
  snprintf(t, sizeof t, "%s-wal", p); unlink(t);
  snprintf(t, sizeof t, "%s-shm", p); unlink(t);
}
static sqlite3 *op(const char *p) {
  sqlite3 *db;
  if (sqlite3_open(p, &db) != SQLITE_OK) die(db, "open");
  return db;
}
static void copyfile(const char *a, const char *b) {
  FILE *i = fopen(a, "rb"), *o = fopen(b, "wb"); char buf[65536]; size_t n;
  if (!i || !o) { fprintf(stderr, "FATAL copy %s\n", a); exit(2); }
  while ((n = fread(buf, 1, sizeof buf, i))) fwrite(buf, 1, n, o);
  fclose(i); fclose(o);
}

/* ---- envelopes: the final image of each page in a range of committed WAL frames ---- */
typedef struct {
  int ps;
  uint32_t n;        /* images */
  uint32_t cap;
  uint32_t *pgno;
  unsigned char *img;
  uint32_t dbsize;   /* the last commit's size */
} Env;

typedef struct { const char *wal; long off; uint32_t salt1, salt2; int ps; } WalCursor;

static void envAdd(Env *e, uint32_t pg, const unsigned char *data) {
  for (uint32_t i = 0; i < e->n; i++)
    if (e->pgno[i] == pg) { memcpy(e->img + (size_t)i * e->ps, data, e->ps); return; }
  if (e->n == e->cap) {
    e->cap = e->cap ? e->cap * 2 : 64;
    e->pgno = realloc(e->pgno, e->cap * sizeof(uint32_t));
    e->img = realloc(e->img, (size_t)e->cap * e->ps);
  }
  e->pgno[e->n] = pg; memcpy(e->img + (size_t)e->n * e->ps, data, e->ps); e->n++;
}
static void envFree(Env *e) { free(e->pgno); free(e->img); memset(e, 0, sizeof *e); }

/* Read the committed frames after the cursor. Returns the number of commits. */
static int walRead(WalCursor *c, Env *e) {
  FILE *f = fopen(c->wal, "rb");
  if (!f) return 0;
  fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
  unsigned char *w = malloc(n ? n : 1);
  if (fread(w, 1, n, f) != (size_t)n) exit(2);
  fclose(f);
  if (c->off == 0) {
    if (n < 32) { free(w); return 0; }
    c->ps = (int)be32(w + 8); c->salt1 = be32(w + 16); c->salt2 = be32(w + 20); c->off = 32;
  }
  e->ps = c->ps;
  int commits = 0;
  long off = c->off, fsz = 24 + c->ps;
  Env pend = { .ps = c->ps };
  while (off + fsz <= n) {
    unsigned char *h = w + off;
    if (be32(h + 8) != c->salt1 || be32(h + 12) != c->salt2) break;
    envAdd(&pend, be32(h), h + 24);
    off += fsz;
    if (be32(h + 4)) {
      for (uint32_t i = 0; i < pend.n; i++) envAdd(e, pend.pgno[i], pend.img + (size_t)i * pend.ps);
      e->dbsize = be32(h + 4);
      pend.n = 0; c->off = off; commits++;
    }
  }
  envFree(&pend); free(w);
  return commits;
}

/* Apply one envelope to schema `schema` through table `tab`. Pages past the
** final size are not sent; the truncation row goes last. */
static int applyEnv(sqlite3 *db, const char *tab, const char *schema, Env *e, int commit) {
  char sql[200];
  snprintf(sql, sizeof sql, "insert into %s(schema, pgno, data) values (?1, ?2, ?3)", tab);
  sqlite3_stmt *ins;
  if (sqlite3_prepare_v2(db, sql, -1, &ins, 0)) die(db, sql);
  ex(db, "begin");
  int rc = SQLITE_OK;
  for (uint32_t i = 0; i < e->n && rc == SQLITE_OK; i++) {
    if (e->pgno[i] > e->dbsize) continue;
    sqlite3_bind_text(ins, 1, schema, -1, SQLITE_STATIC);
    sqlite3_bind_int64(ins, 2, e->pgno[i]);
    sqlite3_bind_blob(ins, 3, e->img + (size_t)i * e->ps, e->ps, SQLITE_STATIC);
    rc = sqlite3_step(ins) == SQLITE_DONE ? SQLITE_OK : SQLITE_ERROR;
    sqlite3_reset(ins);
  }
  if (rc == SQLITE_OK) {
    sqlite3_bind_text(ins, 1, schema, -1, SQLITE_STATIC);
    sqlite3_bind_int64(ins, 2, (sqlite3_int64)e->dbsize + 1);
    sqlite3_bind_null(ins, 3);
    rc = sqlite3_step(ins) == SQLITE_DONE ? SQLITE_OK : SQLITE_ERROR;
    sqlite3_reset(ins);
  }
  if (rc != SQLITE_OK) printf("  apply error: %s\n", sqlite3_errmsg(db));
  sqlite3_finalize(ins);
  if (!commit) return rc;
  if (rc == SQLITE_OK) ex(db, "commit"); else ex(db, "rollback");
  return rc;
}

/* ---- byte comparison through sqlite_dbpage, fresh connections ---- */
typedef struct { int pages_a, pages_b, diff_pages, p1_excluded_diffs; } Cmp;
static Cmp compare(const char *a, const char *b, int ps) {
  Cmp r = {0};
  sqlite3 *da = op(a), *db = op(b);
  r.pages_a = (int)q1(da, "select count(*) from sqlite_dbpage");
  r.pages_b = (int)q1(db, "select count(*) from sqlite_dbpage");
  sqlite3_stmt *sa, *sb;
  sqlite3_prepare_v2(da, "select pgno, data from sqlite_dbpage order by pgno", -1, &sa, 0);
  sqlite3_prepare_v2(db, "select pgno, data from sqlite_dbpage order by pgno", -1, &sb, 0);
  while (sqlite3_step(sa) == SQLITE_ROW && sqlite3_step(sb) == SQLITE_ROW) {
    const unsigned char *x = sqlite3_column_blob(sa, 1), *y = sqlite3_column_blob(sb, 1);
    int pg = sqlite3_column_int(sa, 0);
    for (int i = 0; i < ps; i++) {
      if (x[i] == y[i]) continue;
      if (pg == 1 && ((i >= 24 && i < 28) || (i >= 92 && i < 100))) { r.p1_excluded_diffs++; continue; }
      r.diff_pages++;
      if (r.diff_pages <= 3) printf("    page %d differs at byte %d\n", pg, i);
      break;
    }
  }
  sqlite3_finalize(sa); sqlite3_finalize(sb);
  sqlite3_close(da); sqlite3_close(db);
  return r;
}

/* ---- byte replay ---- */
static const char *steps[] = {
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
#define NSTEPS ((int)(sizeof steps / sizeof steps[0]))

static void byteReplay(int ps, const char *av) {
  char src[600], stb[600], wal[700], name[64];
  snprintf(name, sizeof name, "e2s_%d_%s.db", ps, av); path(src, name);
  snprintf(name, sizeof name, "e2d_%d_%s.db", ps, av); path(stb, name);
  snprintf(wal, sizeof wal, "%s-wal", src);
  rmdb(src); rmdb(stb);
  sqlite3 *s = op(src);
  char sql[200];
  snprintf(sql, sizeof sql, "pragma page_size=%d; pragma auto_vacuum=%s; pragma journal_mode=wal; pragma wal_autocheckpoint=0;", ps, av);
  ex(s, sql);
  ex(s, "create table seed(x); insert into seed values (1); pragma wal_checkpoint(truncate);");
  copyfile(src, stb);
  sqlite3 *d = op(stb);
  ex(d, "pragma journal_mode=wal; pragma wal_autocheckpoint=0;");
  if (zova_apply_register(d, 0) != SQLITE_OK) die(d, "register");
  ex(d, "create virtual table temp.za using zova_apply_t");
  WalCursor cur = { .wal = wal };
  int envs = 0, bad = 0, excl = 0, fl_nonzero = 0, shrinks = 0, grows = 0;
  long long prev_pages = q1(s, "pragma page_count");
  for (int i = 0; i < NSTEPS; i++) {
    ex(s, steps[i]);
    if (!strcmp(av, "full")) {
      if (q1(s, "pragma freelist_count") != 0) fl_nonzero++;
    }
    Env e = {0};
    if (walRead(&cur, &e) == 0) { envFree(&e); continue; }
    long long pages = q1(s, "pragma page_count");
    if (pages < prev_pages) shrinks++;
    if (pages > prev_pages) grows++;
    prev_pages = pages;
    if (applyEnv(d, "temp.za", "main", &e, 1) != SQLITE_OK) bad++;
    sqlite3_db_release_memory(d); /* step 6 of applyEnvelope: reset the cache */
    envFree(&e);
    envs++;
    Cmp c = compare(src, stb, ps);
    excl += c.p1_excluded_diffs;
    if (c.pages_a != c.pages_b || c.diff_pages) {
      bad++;
      printf("    step %d: source %d pages, standby %d, %d differing pages\n", i, c.pages_a, c.pages_b, c.diff_pages);
    }
    char *ic = qtext(d, "pragma integrity_check");
    if (strcmp(ic, "ok")) { bad++; printf("    step %d: integrity_check %.300s\n", i, ic); }
    sqlite3_free(ic);
  }
  printf("  byte ps=%-5d av=%-11s envelopes %2d, shrinks %d, growths %d, mismatches %d, page-1 excluded-byte diffs %d%s\n",
         ps, av, envs, shrinks, grows, bad, excl, !strcmp(av, "full") ? (fl_nonzero ? ", FULL freelist NONZERO after a commit" : ", FULL freelist 0 after every commit") : "");
  CHECK(bad == 0, "byte replay ps=%d av=%s", ps, av);
  if (!strcmp(av, "full")) CHECK(fl_nonzero == 0, "H6: FULL auto-vacuum freelist nonzero after a commit");
  sqlite3_close(d); sqlite3_close(s);
}

/* ---- write set (H4) ---- */
static void writeSet(const char *shape) {
  char m[600], a1[600], a2[600], src[600], wal[700];
  path(m, "ws_main.db"); path(a1, "ws_a1.db"); path(a2, "ws_a2.db"); path(src, "ws_src.db");
  snprintf(wal, sizeof wal, "%s-wal", src);
  rmdb(m); rmdb(a1); rmdb(a2); rmdb(src);
  sqlite3 *s = op(src);
  ex(s, "pragma journal_mode=wal; pragma wal_autocheckpoint=0; create table t(x); pragma wal_checkpoint(truncate);");
  copyfile(src, a1);
  for (int i = 0; i < 2; i++) {
    sqlite3 *x = op(i ? a2 : m);
    ex(x, "pragma journal_mode=wal; create table t(x);");
    sqlite3_close(x);
  }
  ex(s, "insert into t values (1), (2);");
  Env e = {0}; WalCursor cur = { .wal = wal };
  walRead(&cur, &e);
  sqlite3 *d = op(m);
  char sql[700];
  snprintf(sql, sizeof sql, "attach '%s' as a1; attach '%s' as a2;", a1, a2);
  ex(d, sql);
  zova_apply_register(d, 0);
  const char *tab = "zova_apply";
  if (!strcmp(shape, "temp")) { ex(d, "create virtual table temp.za using zova_apply_t"); tab = "temp.za"; }
  applyEnv(d, tab, "a1", &e, 0);
  int st[3] = { sqlite3_txn_state(d, "main"), sqlite3_txn_state(d, "a1"), sqlite3_txn_state(d, "a2") };
  // Whose WAL write lock is held: a second connection's BEGIN IMMEDIATE.
  int locked[3];
  const char *files[3] = { m, a1, a2 };
  for (int i = 0; i < 3; i++) {
    sqlite3 *o = op(files[i]);
    sqlite3_busy_timeout(o, 0);
    int rc = exrc(o, "begin immediate");
    locked[i] = rc == SQLITE_BUSY;
    if (rc == SQLITE_OK) ex(o, "rollback");
    sqlite3_close(o);
  }
  ex(d, "commit");
  const char *nm[] = { "none", "read", "write" };
  printf("  wset %-9s txn_state main=%s a1=%s a2=%s; WAL write lock held: main=%d a1=%d a2=%d\n",
         shape, nm[st[0]], nm[st[1]], nm[st[2]], locked[0], locked[1], locked[2]);
  if (!strcmp(shape, "temp")) CHECK(st[0] != SQLITE_TXN_WRITE && st[2] != SQLITE_TXN_WRITE && st[1] == SQLITE_TXN_WRITE && !locked[0] && !locked[2] && locked[1], "H4 temp shape write set not exact");
  envFree(&e);
  sqlite3_close(d); sqlite3_close(s);
}

/* ---- cache coherence (H5) ---- */
static void cache(int variant) {
  char src[600], stb[600], wal[700];
  path(src, "c_src.db"); path(stb, "c_stb.db"); snprintf(wal, sizeof wal, "%s-wal", src);
  rmdb(src); rmdb(stb);
  sqlite3 *s = op(src);
  ex(s, "pragma journal_mode=wal; pragma wal_autocheckpoint=0;"
        "create table m(k integer primary key, n int, mask int); insert into m values (0, 1, 3);"
        "create table t(id integer primary key, v); insert into t values (1, 'a'), (2, 'b'); pragma wal_checkpoint(truncate);");
  copyfile(src, stb);
  ex(s, "update m set n = 123456789012, mask = 7 where k = 0;"
        "with recursive c(i) as (select 3 union all select i+1 from c where i<400) insert into t select i, hex(randomblob(20)) from c;");
  Env e = {0}; WalCursor cur = { .wal = wal };
  walRead(&cur, &e);
  sqlite3 *d = op(stb);
  ex(d, "pragma journal_mode=wal;");
  zova_apply_register(d, variant == 2 ? ZOVA_APPLY_REINIT : 0);
  ex(d, "create virtual table temp.za using zova_apply_t");
  // Decode the b-tree pages on the applier first.
  long long before = q1(d, "select count(*) from t") + q1(d, "select n from m");
  applyEnv(d, "temp.za", "main", &e, 1);
  if (variant == 1) sqlite3_db_release_memory(d);
  long long rows = q1(d, "select count(*) from t"), n = q1(d, "select n from m where k = 0");
  char *ic = qtext(d, "pragma integrity_check");
  // Then a b-tree write on the same connection, as a promoted standby would.
  int wrc = exrc(d, "insert into t values (1000, 'after'); update m set n = 5 where k = 0;");
  char *ic2 = qtext(d, "pragma integrity_check");
  sqlite3_close(d);
  d = op(stb);
  long long rows2 = q1(d, "select count(*) from t"); char *ic3 = qtext(d, "pragma integrity_check");
  const char *names[] = { "no reset", "release_memory", "pageReinit" };
  printf("  cache %-15s (read %lld before) after apply: rows %lld (want 400) n %lld (want 123456789012) check %s; write rc %d, check %s; reopened rows %lld (want 401) check %s\n",
         names[variant], before, rows, n, ic, wrc, ic2, rows2, ic3);
  int ok = rows == 400 && n == 123456789012LL && !strcmp(ic, "ok") && wrc == 0 && !strcmp(ic2, "ok") && rows2 == 401 && !strcmp(ic3, "ok");
  if (variant != 0) CHECK(ok, "H5 cache variant %s", names[variant]);
  else printf("    (no-reset outcome %s: informational)\n", ok ? "correct" : "WRONG");
  sqlite3_free(ic); sqlite3_free(ic2); sqlite3_free(ic3);
  sqlite3_close(d); sqlite3_close(s); envFree(&e);
}

/* ---- error injection ---- */
static void errors(void) {
  char m[600]; path(m, "err.db"); rmdb(m);
  sqlite3 *d = op(m);
  ex(d, "pragma journal_mode=wal; create table t(x); insert into t values (1);");
  zova_apply_register(d, 0);
  ex(d, "create virtual table temp.za using zova_apply_t");
  long long size0 = q1(d, "pragma page_count");
  unsigned char page[4096] = {0};
  struct { const char *what, *sql; int bytes; long long pg; } cases[] = {
    { "wrong size", "insert into temp.za values ('main', ?2, ?1)", 100, 2 },
    { "pending-byte page", "insert into temp.za values ('main', ?2, ?1)", 4096, 0x40000000 / 4096 + 1 },
    { "temp schema", "insert into temp.za values ('temp', ?2, ?1)", 4096, 2 },
    { "unknown schema", "insert into temp.za values ('nope', ?2, ?1)", 4096, 2 },
    { "page 0", "insert into temp.za values ('main', ?2, ?1)", 4096, 0 },
    { "truncate to 0", "insert into temp.za values ('main', 1, null)", 0, 0 },
    { "update", "update temp.za set data = ?1 where pgno = ?2", 4096, 2 },
    { "delete", "delete from temp.za where ?1 is not null and pgno = ?2", 4096, 2 },
  };
  int refused = 0, n = (int)(sizeof cases / sizeof cases[0]);
  for (int i = 0; i < n; i++) {
    ex(d, "begin");
    sqlite3_stmt *st;
    int rc = sqlite3_prepare_v2(d, cases[i].sql, -1, &st, 0);
    if (rc == SQLITE_OK) {
      sqlite3_bind_blob(st, 1, page, cases[i].bytes, SQLITE_STATIC);
      sqlite3_bind_int64(st, 2, cases[i].pg);
      rc = sqlite3_step(st);
      sqlite3_finalize(st);
    }
    // update and delete scan nothing, so they change nothing: also a refusal.
    int ok = rc != SQLITE_DONE || !strcmp(cases[i].what, "update") || !strcmp(cases[i].what, "delete");
    printf("  errors %-18s rc %d %s\n", cases[i].what, rc, rc == SQLITE_DONE ? "(no row matched)" : sqlite3_errmsg(d));
    refused += ok;
    ex(d, "rollback");
  }
  // DIRECTONLY: from a trigger.
  int trc = exrc(d, "create temp trigger tr after insert on t begin insert into temp.za values ('main', 2, zeroblob(4096)); end; insert into t values (2);");
  printf("  errors %-18s rc %d %s\n", "trigger use", trc, sqlite3_errmsg(d));
  CHECK(trc != SQLITE_OK, "DIRECTONLY: trigger use allowed");
  CHECK(refused == n, "error injection: %d of %d refused", refused, n);
  CHECK(q1(d, "pragma page_count") == size0 && !strcmp(qtext(d, "pragma quick_check"), "ok"), "error injection changed the database");
  sqlite3_close(d);
}

int main(int argc, char **argv) {
  g_dir = argc > 1 ? argv[1] : ".";
  printf("sqlite %s, sourceid %.20s..., SQLITE_DEBUG %s\n", sqlite3_libversion(), sqlite3_sourceid(),
#ifdef SQLITE_DEBUG
         "on"
#else
         "off"
#endif
  );
  int sizes[] = { 4096, 65536 };
  const char *avs[] = { "none", "incremental", "full" };
  for (int i = 0; i < 2; i++) for (int j = 0; j < 3; j++) byteReplay(sizes[i], avs[j]);
  writeSet("eponymous");
  writeSet("temp");
  for (int v = 0; v < 3; v++) cache(v);
  errors();
  printf("E2 %s (%d failures)\n", g_fail ? "FAILED" : "passed", g_fail);
  return g_fail ? 1 : 0;
}
