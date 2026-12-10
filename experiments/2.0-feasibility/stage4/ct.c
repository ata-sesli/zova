/*
** Stage 4 experiment: opt-in transactional key-level change tracking.
**
** Schemes (all trigger programs on unmodified SQLite):
**   none   : no tracking.
**   vec    : the vector change-history program (src/vector_maintenance.zig)
**            transplanted to a generic table: per-row revision, 16-byte
**            token per revision, append-only log (revision -> key), inline
**            retirement of revisions older than 4096 every 256 revisions.
**   ncrow  : net change, one log row per key holding its latest revision,
**            a revision per changed row.
**   nctxn  : net change, one revision per transaction (txid function reset
**            by the commit/rollback hooks).
**
** Revisions come from a durable per-table state row, never max(rev)+1.
**
** Commands:
**   oracle SCHEME SEED ROUNDS RECURSIVE   randomized state-difference check
**   mono                                  revision monotonicity / pruning
**   perf SCHEME DIR N BATCH [REPEAT]      timing (see perf())
**   prune DIR N                           retention cleanup cost
*/
#include "sqlite3.h"
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static double now_us(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec * 1e6 + t.tv_nsec / 1e3;
}
static void ex(sqlite3 *db, const char *sql) {
  char *e = 0;
  if (sqlite3_exec(db, sql, 0, 0, &e) != SQLITE_OK) {
    fprintf(stderr, "FATAL exec [%.300s]: %s\n", sql, e ? e : "?");
    exit(2);
  }
}
static char *fmt(const char *f, ...) {
  va_list ap;
  va_start(ap, f);
  char *s = sqlite3_vmprintf(f, ap);
  va_end(ap);
  return s;
}
static void exf(sqlite3 *db, const char *f, ...) {
  va_list ap;
  va_start(ap, f);
  char *s = sqlite3_vmprintf(f, ap);
  va_end(ap);
  ex(db, s);
  sqlite3_free(s);
}
static sqlite3_int64 q1(sqlite3 *db, const char *sql) {
  sqlite3_stmt *s;
  if (sqlite3_prepare_v2(db, sql, -1, &s, 0) != SQLITE_OK) {
    fprintf(stderr, "FATAL prepare [%s]: %s\n", sql, sqlite3_errmsg(db));
    exit(2);
  }
  sqlite3_int64 v = 0;
  int rc = sqlite3_step(s);
  if (rc == SQLITE_ROW) v = sqlite3_column_int64(s, 0);
  else if (rc != SQLITE_DONE) {
    fprintf(stderr, "FATAL step [%s]: %s\n", sql, sqlite3_errmsg(db));
    exit(2);
  }
  sqlite3_finalize(s);
  return v;
}
static sqlite3_int64 q1f(sqlite3 *db, const char *f, ...) {
  va_list ap;
  va_start(ap, f);
  char *s = sqlite3_vmprintf(f, ap);
  va_end(ap);
  sqlite3_int64 v = q1(db, s);
  sqlite3_free(s);
  return v;
}

/* ------------------------------------------------------------ functions */
static sqlite3_int64 cur_txid = 0;
static void fn_txid(sqlite3_context *c, int n, sqlite3_value **v) {
  (void)n, (void)v;
  if (cur_txid == 0) {
    sqlite3_randomness(sizeof cur_txid, &cur_txid);
    cur_txid |= 1;
    if (cur_txid < 0) cur_txid = -cur_txid;
  }
  sqlite3_result_int64(c, cur_txid);
}
static int hook_commit(void *p) { (void)p; cur_txid = 0; return 0; }
static void hook_rollback(void *p) { (void)p; cur_txid = 0; }
static void fn_nonce(sqlite3_context *c, int n, sqlite3_value **v) {
  (void)n, (void)v;
  unsigned char b[16];
  sqlite3_randomness(16, b);
  sqlite3_result_blob(c, b, 16, SQLITE_TRANSIENT);
}
static void reg(sqlite3 *db) {
  sqlite3_create_function(db, "_ct_txid", 0, SQLITE_UTF8, 0, fn_txid, 0, 0);
  sqlite3_create_function(db, "_ct_nonce", 0, SQLITE_UTF8, 0, fn_nonce, 0, 0);
  sqlite3_commit_hook(db, hook_commit, 0);
  sqlite3_rollback_hook(db, hook_rollback, 0);
}
static sqlite3 *open_db(const char *path) {
  sqlite3 *db;
  if (sqlite3_open(path, &db) != SQLITE_OK) { fprintf(stderr, "open %s\n", path); exit(2); }
  ex(db, "pragma journal_mode=wal; pragma synchronous=full; pragma foreign_keys=on");
  reg(db);
  return db;
}

/* ------------------------------------------------------- tracking setup */
/* A tracked table: name, key column list, key expressions over new./old. */
typedef struct {
  const char *name;
  const char *keydecl; /* "id integer" or "k1 text, k2 integer" */
  const char *keycols; /* "id" or "k1, k2" */
  const char *keysel;  /* select list producing the key from the table: "id" or "rowid" */
} Tbl;

static char *keyexpr(const Tbl *t, const char *row) {
  /* "new.k1, new.k2" */
  char buf[512] = "";
  char cols[256];
  snprintf(cols, sizeof cols, "%s", t->keysel);
  char *save = 0;
  for (char *c = strtok_r(cols, ", ", &save); c; c = strtok_r(0, ", ", &save)) {
    if (buf[0]) strcat(buf, ", ");
    strcat(buf, row);
    strcat(buf, ".");
    strcat(buf, c);
  }
  return fmt("%s", buf);
}
static char *keychanged(const Tbl *t) {
  char buf[512] = "";
  char cols[256];
  snprintf(cols, sizeof cols, "%s", t->keysel);
  char *save = 0;
  for (char *c = strtok_r(cols, ", ", &save); c; c = strtok_r(0, ", ", &save)) {
    if (buf[0]) strcat(buf, " or ");
    char one[128];
    snprintf(one, sizeof one, "old.%s is not new.%s", c, c);
    strcat(buf, one);
  }
  return fmt("(%s)", buf);
}

static void install_state(sqlite3 *db) {
  ex(db,
     "create table if not exists _ct_state(tbl text primary key, incarnation blob not null,"
     " rev integer not null default 0 check(typeof(rev)='integer' and rev>=0 and rev<9223372036854775807),"
     " txid integer not null default 0, token blob not null default (zeroblob(16)),"
     " floor integer not null default 0, floor_token blob not null default (zeroblob(16)))");
}

/* opts: idx = maintain the (rev) index on the net-change log. */
static void install(sqlite3 *db, const char *scheme, const Tbl *t, int idx) {
  if (!strcmp(scheme, "none")) return;
  install_state(db);
  exf(db, "insert into _ct_state(tbl, incarnation) values(%Q, _ct_nonce())", t->name);
  char *kn = keyexpr(t, "new"), *ko = keyexpr(t, "old"), *kc = keychanged(t);
  if (!strcmp(scheme, "vec")) {
    exf(db, "create table _ct_log_%s(rev integer primary key, token blob not null, %s) without rowid", t->name, t->keydecl);
    char *body_new = fmt(
        "select case when not exists(select 1 from _ct_state where tbl=%Q) then raise(abort,'tracking missing') end;"
        "select case when exists(select 1 from _ct_state where tbl=%Q and rev=9223372036854775806) then raise(abort,'revision exhausted') end;"
        "update _ct_state set rev=rev+1, token=_ct_nonce() where tbl=%Q;"
        "insert into _ct_log_%s(rev, token, %s) select rev, token, %s from _ct_state where tbl=%Q;",
        t->name, t->name, t->name, t->name, t->keycols, kn, t->name);
    char *body_old = fmt(
        "select case when not exists(select 1 from _ct_state where tbl=%Q) then raise(abort,'tracking missing') end;"
        "select case when exists(select 1 from _ct_state where tbl=%Q and rev=9223372036854775806) then raise(abort,'revision exhausted') end;"
        "update _ct_state set rev=rev+1, token=_ct_nonce() where tbl=%Q;"
        "insert into _ct_log_%s(rev, token, %s) select rev, token, %s from _ct_state where tbl=%Q;",
        t->name, t->name, t->name, t->name, t->keycols, ko, t->name);
    exf(db, "create trigger _ct_%s_i after insert on %s begin %s end", t->name, t->name, body_new);
    exf(db, "create trigger _ct_%s_u after update on %s begin %s end", t->name, t->name, body_new);
    exf(db, "create trigger _ct_%s_m after update on %s when %s begin %s end", t->name, t->name, kc, body_old);
    exf(db, "create trigger _ct_%s_d after delete on %s begin %s end", t->name, t->name, body_old);
    /* One retirement trigger per tracked table, as in the vector program. */
    exf(db,
        "create trigger _ct_%s_retire after update of rev on _ct_state when new.tbl=%Q and new.rev=old.rev+1 and new.rev>4096 and new.rev%%256=0 and new.incarnation=old.incarnation begin "
        "update _ct_state set floor=new.rev-4096, floor_token=(select token from _ct_log_%s where rev=new.rev-4096) where tbl=new.tbl;"
        "delete from _ct_log_%s where rev<=new.rev-4096; end",
        t->name, t->name, t->name, t->name);
    sqlite3_free(body_new), sqlite3_free(body_old);
  } else if (!strcmp(scheme, "ncopt")) {
    /* Per-table integer-keyed state row; upsert skips keys already at this revision. */
    exf(db, "create table _ct_st_%s(id integer primary key check(id=1), rev integer not null default 0 check(typeof(rev)='integer' and rev>=0 and rev<9223372036854775807), txid integer not null default 0)", t->name);
    exf(db, "insert into _ct_st_%s(id) values(1)", t->name);
    exf(db, "create table _ct_log_%s(%s, rev integer not null, primary key(%s)) without rowid", t->name, t->keydecl, t->keycols);
    if (idx) exf(db, "create index _ct_log_%s_rev on _ct_log_%s(rev)", t->name, t->name);
    char *bump = fmt("update _ct_st_%s set rev=rev+1, txid=_ct_txid() where id=1 and txid<>_ct_txid();", t->name);
    char *up_new = fmt("insert into _ct_log_%s(%s, rev) select %s, rev from _ct_st_%s where id=1 on conflict(%s) do update set rev=excluded.rev where rev<>excluded.rev;",
                       t->name, t->keycols, kn, t->name, t->keycols);
    char *up_old = fmt("insert into _ct_log_%s(%s, rev) select %s, rev from _ct_st_%s where id=1 on conflict(%s) do update set rev=excluded.rev where rev<>excluded.rev;",
                       t->name, t->keycols, ko, t->name, t->keycols);
    char *up_old_if = fmt("insert into _ct_log_%s(%s, rev) select %s, rev from _ct_st_%s where id=1 and %s on conflict(%s) do update set rev=excluded.rev where rev<>excluded.rev;",
                          t->name, t->keycols, ko, t->name, kc, t->keycols);
    exf(db, "create trigger _ct_%s_i after insert on %s begin %s %s end", t->name, t->name, bump, up_new);
    exf(db, "create trigger _ct_%s_u after update on %s begin %s %s %s end", t->name, t->name, bump, up_new, up_old_if);
    exf(db, "create trigger _ct_%s_d after delete on %s begin %s %s end", t->name, t->name, bump, up_old);
    sqlite3_free(bump), sqlite3_free(up_new), sqlite3_free(up_old), sqlite3_free(up_old_if);
  } else {
    int txn = !strcmp(scheme, "nctxn");
    exf(db, "create table _ct_log_%s(%s, rev integer not null, primary key(%s)) without rowid", t->name, t->keydecl, t->keycols);
    if (idx) exf(db, "create index _ct_log_%s_rev on _ct_log_%s(rev)", t->name, t->name);
    char *bump = txn ? fmt("update _ct_state set rev=rev+1, txid=_ct_txid() where tbl=%Q and txid is not _ct_txid();", t->name)
                     : fmt("update _ct_state set rev=rev+1 where tbl=%Q;", t->name);
    char *up_new = fmt("insert into _ct_log_%s(%s, rev) select %s, rev from _ct_state where tbl=%Q on conflict(%s) do update set rev=excluded.rev;",
                       t->name, t->keycols, kn, t->name, t->keycols);
    char *up_old = fmt("insert into _ct_log_%s(%s, rev) select %s, rev from _ct_state where tbl=%Q on conflict(%s) do update set rev=excluded.rev;",
                       t->name, t->keycols, ko, t->name, t->keycols);
    char *up_old_if = fmt("insert into _ct_log_%s(%s, rev) select %s, rev from _ct_state where tbl=%Q and %s on conflict(%s) do update set rev=excluded.rev;",
                          t->name, t->keycols, ko, t->name, kc, t->keycols);
    exf(db, "create trigger _ct_%s_i after insert on %s begin %s %s end", t->name, t->name, bump, up_new);
    exf(db, "create trigger _ct_%s_u after update on %s begin %s %s %s end", t->name, t->name, bump, up_new, up_old_if);
    exf(db, "create trigger _ct_%s_d after delete on %s begin %s %s end", t->name, t->name, bump, up_old);
    sqlite3_free(bump), sqlite3_free(up_new), sqlite3_free(up_old), sqlite3_free(up_old_if);
  }
  sqlite3_free(kn), sqlite3_free(ko), sqlite3_free(kc);
}

static sqlite3_int64 state_rev(sqlite3 *db, const char *scheme, const char *tbl) {
  if (!strcmp(scheme, "ncopt")) return q1f(db, "select rev from _ct_st_%s", tbl);
  return q1f(db, "select rev from _ct_state where tbl=%Q", tbl);
}

/* ----------------------------------------------------------- the oracle */
static const Tbl otabs[] = {
    {"a", "id integer", "id", "id"},             /* IPK + 2 unique + partial/expr unique */
    {"w", "k1 text, k2 integer", "k1, k2", "k1, k2"}, /* composite PK, WITHOUT ROWID */
    {"p", "id integer", "id", "id"},             /* FK parent */
    {"c", "id integer", "id", "id"},             /* FK child: cascade */
    {"n", "id integer", "id", "id"},             /* FK child: set null */
    {"r", "rid integer", "rid", "rowid"},        /* rowid table without IPK */
};
#define NT (int)(sizeof otabs / sizeof otabs[0])

static void oracle_schema(sqlite3 *db) {
  ex(db,
     "create table a(id integer primary key, u1 text unique, u2 integer unique, x integer, s text, v integer);"
     "create unique index a_pu on a(x) where v > 50;"
     "create unique index a_eu on a(lower(s));"
     "create table w(k1 text, k2 integer, u integer unique, v integer, primary key(k1, k2)) without rowid;"
     "create table p(id integer primary key, v integer);"
     "create table c(id integer primary key, pid integer references p(id) on delete cascade on update cascade, v integer);"
     "create table n(id integer primary key, pid integer references p(id) on delete set null on update set null, v integer);"
     "create table r(s text unique, v integer);");
}

static unsigned rs;
static unsigned rnd(unsigned n) {
  rs = rs * 1103515245u + 12345u;
  return (rs >> 8) % n;
}
static const char *conflict(void) {
  static const char *c[] = {"", "or replace ", "or ignore ", "or abort ", "or fail ", "or rollback "};
  const char *r = c[rnd(6)];
  return getenv("NOREPLACE") && r == c[1] ? "" : r;
}

static char *random_op(void) {
  int k = rnd(40);
  const char *cf = conflict();
  switch (rnd(22)) {
  case 0: return fmt("insert %sinto a(id,u1,u2,x,s,v) values(%d,'u%d',%d,%d,'S%d',%d)", cf, k, rnd(40), rnd(40), rnd(20), rnd(30), rnd(100));
  case 1: return fmt("insert into a(id,u1,u2,x,s,v) values(%d,'u%d',%d,%d,'s%d',%d) on conflict(id) do update set v=excluded.v, u1=excluded.u1", k, rnd(40), rnd(40), rnd(20), rnd(30), rnd(100));
  case 2: return fmt("insert into a(id,u1,u2,x,s,v) values(%d,'u%d',%d,%d,'s%d',%d) on conflict do nothing", k, rnd(40), rnd(40), rnd(20), rnd(30), rnd(100));
  case 3: return fmt("update %sa set id=%d where id=%d", cf, rnd(40), k);
  case 4: return fmt("update %sa set u1='u%d', x=%d, v=%d where id=%d", cf, rnd(40), rnd(20), rnd(100), k);
  case 5: return fmt("update %sa set s='S%d' where id %% 7 = %d", cf, rnd(30), rnd(7));
  case 6: return fmt("delete from a where id=%d or u2=%d", k, rnd(40));
  case 7: return fmt("insert %sinto w(k1,k2,u,v) values('k%d',%d,%d,%d)", cf, rnd(8), rnd(6), rnd(40), rnd(100));
  case 8: return fmt("update %sw set k2=%d where k1='k%d'", cf, rnd(6), rnd(8));
  case 9: return fmt("update %sw set k1='k%d', u=%d where k2=%d", cf, rnd(8), rnd(40), rnd(6));
  case 10: return fmt("delete from w where k1='k%d' and k2=%d", rnd(8), rnd(6));
  case 11: return fmt("insert %sinto p(id,v) values(%d,%d)", cf, rnd(15), rnd(100));
  case 12: return fmt("update %sp set id=%d where id=%d", cf, rnd(15), rnd(15));
  case 13: return fmt("delete from p where id=%d", rnd(15));
  case 14: return fmt("insert %sinto c(id,pid,v) values(%d,%d,%d)", cf, k, rnd(15), rnd(100));
  case 15: return fmt("insert %sinto n(id,pid,v) values(%d,%d,%d)", cf, k, rnd(15), rnd(100));
  case 16: return fmt("insert %sinto r(rowid,s,v) values(%d,'r%d',%d)", cf, rnd(30), rnd(30), rnd(100));
  case 17: return fmt("update %sr set rowid=%d where rowid=%d", cf, rnd(30), rnd(30));
  case 18: return fmt("update %sr set s='r%d' where rowid=%d", cf, rnd(30), rnd(30));
  case 19: return fmt("insert into r(s,v) values('r%d',%d) on conflict(s) do update set v=v+1", rnd(30), rnd(100));
  case 20: return fmt("delete from r where v > %d", 90 + rnd(10));
  default: if (getenv("NOREPLACE")) return fmt("delete from a where id=%d", k);
    return fmt("replace into a(id,u1,u2,x,s,v) values(%d,'u%d',%d,%d,'S%d',%d)", k, rnd(40), rnd(40), rnd(20), rnd(30), 51 + rnd(49));
  }
}

/* Rows of t whose content differs between main and snap, by key; each must
** be in the log after pos. Returns the number of missing keys. */
static int check_table(sqlite3 *db, const char *scheme, const Tbl *t, sqlite3_int64 pos, int verbose, long *changed, long *reported) {
  const char *rowsel = !strcmp(t->keysel, "rowid") ? "rowid as rid, *" : "*";
  char *diff = fmt(
      "with d as (select * from (select %s from main.%s except select * from snap.%s) union all select * from (select * from snap.%s except select %s from main.%s)),"
      " k as (select distinct %s from d)"
      " select count(*), sum(not exists(select 1 from _ct_log_%s l where %s and l.rev > %lld)) from k",
      rowsel, t->name, t->name, t->name, rowsel, t->name, t->keycols, t->name,
      /* key match */
      !strcmp(t->keycols, "k1, k2") ? "l.k1 is k.k1 and l.k2 is k.k2" : (!strcmp(t->keysel, "rowid") ? "l.rid = k.rid" : "l.id = k.id"),
      pos);
  sqlite3_stmt *s;
  if (sqlite3_prepare_v2(db, diff, -1, &s, 0) != SQLITE_OK) { fprintf(stderr, "prep diff %s: %s\n", t->name, sqlite3_errmsg(db)); exit(2); }
  sqlite3_step(s);
  long n = sqlite3_column_int64(s, 0), miss = sqlite3_column_int64(s, 1);
  sqlite3_finalize(s);
  sqlite3_free(diff);
  *changed += n;
  *reported += q1f(db, "select count(*) from (select distinct %s from _ct_log_%s where rev > %lld)", t->keycols, t->name, pos);
  if (miss && verbose) printf("    MISSING %s: %ld of %ld changed keys not in the log\n", t->name, miss, n);
  (void)scheme;
  return (int)miss;
}

static int oracle(const char *scheme, unsigned seed, int rounds, int recursive) {
  sqlite3 *db = open_db(":memory:");
  rs = seed;
  if (recursive) ex(db, "pragma recursive_triggers=on");
  oracle_schema(db);
  /* r: tracked by rowid; the log column is called rid. */
  for (int i = 0; i < NT; i++) install(db, scheme, &otabs[i], 1);
  ex(db, "attach ':memory:' as snap");
  long misses = 0, changed = 0, reported = 0, stmts = 0, failed = 0;
  for (int round = 0; round < rounds; round++) {
    /* Consumer position: the per-table state revision. */
    sqlite3_int64 pos[NT];
    for (int i = 0; i < NT; i++) {
      pos[i] = state_rev(db, scheme, otabs[i].name);
      exf(db, "drop table if exists snap.%s", otabs[i].name);
      const char *rowsel = !strcmp(otabs[i].keysel, "rowid") ? "rowid as rid, *" : "*";
      exf(db, "create table snap.%s as select %s from main.%s", otabs[i].name, rowsel, otabs[i].name);
    }
    int txns = 1 + rnd(4);
    for (int x = 0; x < txns; x++) {
      int explicit_txn = rnd(4) != 0;
      if (explicit_txn) ex(db, "begin");
      int nsp = 0;
      int ops = 1 + rnd(12);
      for (int o = 0; o < ops; o++) {
        if (explicit_txn && rnd(6) == 0) { exf(db, "savepoint sp%d", nsp++); }
        char *op = random_op();
        int rc = sqlite3_exec(db, op, 0, 0, 0);
        stmts++;
        if (rc != SQLITE_OK) failed++;
        sqlite3_free(op);
        if (explicit_txn && sqlite3_get_autocommit(db)) { explicit_txn = 0; nsp = 0; } /* OR ROLLBACK ended it */
        if (explicit_txn && nsp && rnd(4) == 0) {
          int which = rnd(nsp);
          if (rnd(2)) { exf(db, "rollback to sp%d", which); nsp = which + 1; } /* sp<which> stays open */
          else { exf(db, "release sp%d", which); nsp = which; }
        }
      }
      if (explicit_txn) ex(db, rnd(5) == 0 ? "rollback" : "commit");
    }
    long m = 0;
    for (int i = 0; i < NT; i++) m += check_table(db, scheme, &otabs[i], pos[i], misses < 5, &changed, &reported);
    misses += m;
    if (!strcmp(scheme, "vec")) {
      /* The vector log retires history; a consumer behind the floor gets HistoryUnavailable, not a silent miss. */
      for (int i = 0; i < NT; i++)
        if (q1f(db, "select floor from _ct_state where tbl=%Q", otabs[i].name) > pos[i]) { printf("    history retired past pos (expected only with >4096 revs)\n"); }
    }
    long fk = q1(db, "select count(*) from pragma_foreign_key_check");
    if (fk) { printf("    FK violations present: %ld\n", fk); }
  }
  printf("oracle scheme=%s seed=%u rounds=%d recursive_triggers=%d: statements=%ld failed=%ld changed_keys=%ld reported_keys=%ld MISSING=%ld\n",
         scheme, seed, rounds, recursive, stmts, failed, changed, reported, misses);
  sqlite3_close(db);
  return misses ? 1 : 0;
}

/* ------------------------------------------- targeted single-case checks */
static int one_case(const char *scheme, int recursive, const char *label, const char *setup, const char *op) {
  sqlite3 *db = open_db(":memory:");
  if (recursive) ex(db, "pragma recursive_triggers=on");
  oracle_schema(db);
  for (int i = 0; i < NT; i++) install(db, scheme, &otabs[i], 1);
  ex(db, setup);
  ex(db, "attach ':memory:' as snap");
  sqlite3_int64 pos[NT];
  for (int i = 0; i < NT; i++) {
    pos[i] = state_rev(db, scheme, otabs[i].name);
    const char *rowsel = !strcmp(otabs[i].keysel, "rowid") ? "rowid as rid, *" : "*";
    exf(db, "create table snap.%s as select %s from main.%s", otabs[i].name, rowsel, otabs[i].name);
  }
  char *e = 0;
  int rc = sqlite3_exec(db, op, 0, 0, &e);
  long changed = 0, reported = 0, miss = 0;
  for (int i = 0; i < NT; i++) miss += check_table(db, scheme, &otabs[i], pos[i], 0, &changed, &reported);
  printf("  %-44s rc=%d changed=%ld reported=%ld missing=%ld%s\n", label, rc, changed, reported, miss, miss ? "  <-- MISS" : "");
  sqlite3_free(e);
  sqlite3_close(db);
  return miss ? 1 : 0;
}

static int cases(const char *scheme, int recursive) {
  printf("cases scheme=%s recursive_triggers=%d\n", scheme, recursive);
  int bad = 0;
  const char *base =
      "insert into a values(1,'u1',1,1,'s1',60),(2,'u2',2,2,'s2',60),(3,'u3',3,3,'s3',60),(4,'u4',4,4,'s4',10);"
      "insert into w values('k',1,1,0),('k',2,2,0);"
      "insert into p values(1,0),(2,0);"
      "insert into c values(1,1,0),(2,1,0),(3,2,0);"
      "insert into n values(1,1,0),(2,2,0);"
      "insert into r(rowid,s,v) values(1,'r1',0),(2,'r2',0);";
  bad += one_case(scheme, recursive, "insert", base, "insert into a values(9,'u9',9,9,'s9',0)");
  bad += one_case(scheme, recursive, "update non-key", base, "update a set v=v+1 where id=1");
  bad += one_case(scheme, recursive, "delete", base, "delete from a where id=1");
  bad += one_case(scheme, recursive, "PK change (IPK)", base, "update a set id=10 where id=1");
  bad += one_case(scheme, recursive, "composite PK change (WITHOUT ROWID)", base, "update w set k2=7 where k2=1");
  bad += one_case(scheme, recursive, "rowid change (no IPK)", base, "update r set rowid=9 where rowid=1");
  bad += one_case(scheme, recursive, "REPLACE same PK", base, "replace into a values(1,'u1',1,1,'s1',61)");
  bad += one_case(scheme, recursive, "REPLACE deleting 3 rows (pk,u1,u2)", base, "replace into a values(1,'u2',3,7,'s7',0)");
  bad += one_case(scheme, recursive, "REPLACE via partial unique index", base, "replace into a values(8,'u8',8,2,'s8',99)");
  bad += one_case(scheme, recursive, "REPLACE via expression unique index", base, "replace into a values(8,'u8',8,8,'S3',0)");
  bad += one_case(scheme, recursive, "UPDATE OR REPLACE deleting other row", base, "update or replace a set u1='u2' where id=1");
  bad += one_case(scheme, recursive, "REPLACE on WITHOUT ROWID unique", base, "replace into w values('z',1,2,5)");
  bad += one_case(scheme, recursive, "REPLACE on rowid-table unique", base, "replace into r(s,v) values('r1',5)");
  bad += one_case(scheme, recursive, "UPSERT do update", base, "insert into a values(1,'u1',1,1,'s1',0) on conflict(id) do update set v=99");
  bad += one_case(scheme, recursive, "UPSERT do nothing", base, "insert into a values(1,'x',1,1,'s1',0) on conflict do nothing");
  bad += one_case(scheme, recursive, "FK on delete cascade", base, "delete from p where id=1");
  bad += one_case(scheme, recursive, "FK on update cascade", base, "update p set id=5 where id=1");
  bad += one_case(scheme, recursive, "REPLACE parent -> FK cascade", base, "replace into p values(1,9)");
  bad += one_case(scheme, recursive, "savepoint rollback-to then commit", base,
                  "begin; insert into a values(20,'u20',20,20,'s20',0); savepoint s; update a set v=5 where id=2; rollback to s; release s; commit");
  bad += one_case(scheme, recursive, "txn rollback", base, "begin; delete from a; rollback");
  bad += one_case(scheme, recursive, "OR FAIL partial statement", base, "update or fail a set u2=u2+1");
  bad += one_case(scheme, recursive, "DELETE all (truncate opt.)", base, "delete from c");
  return bad;
}

/* -------------------------------------------------------- monotonicity */
static void rm_db(const char *p);
static int mono(const char *dir) {
  char *path = fmt("%s/ct-mono.db", dir);
  rm_db(path);
  Tbl t = {"a", "id integer", "id", "id"};
  sqlite3 *db = open_db(path);
  ex(db, "create table a(id integer primary key, v integer)");
  install(db, "nctxn", &t, 1);
  ex(db, "insert into a values(1,0); insert into a values(2,0); insert into a values(3,0)");
  sqlite3_int64 r1 = q1(db, "select rev from _ct_state where tbl='a'");
  /* Consumer catches up to r1, retention prunes every log row (floor = r1). */
  ex(db, "delete from a where id=2");
  sqlite3_int64 consumer = q1(db, "select rev from _ct_state where tbl='a'");
  exf(db, "delete from _ct_log_a where rev <= %lld; update _ct_state set floor=%lld where tbl='a'", consumer, consumer);
  printf("mono: rev after 4 txns=%lld log rows after prune=%lld\n", consumer, q1(db, "select count(*) from _ct_log_a"));
  sqlite3_close(db);
  db = open_db(path);
  ex(db, "update a set v=1 where id=1");
  sqlite3_int64 r2 = q1(db, "select rev from _ct_log_a where id=1");
  printf("mono: after reopen, change to id=1 got rev %lld (> consumer %lld: %s)\n", r2, consumer, r2 > consumer ? "ok" : "FAIL");
  /* Negative control: max(rev)+1 allocation after pruning. */
  sqlite3_int64 maxp1 = q1(db, "select coalesce(max(rev),0)+1 from _ct_log_a") ;
  ex(db, "delete from _ct_log_a");
  sqlite3_int64 maxp1_pruned = q1(db, "select coalesce(max(rev),0)+1 from _ct_log_a");
  printf("mono: control max(rev)+1 = %lld before prune, %lld after prune (consumer at %lld would %s)\n", maxp1, maxp1_pruned, consumer,
         maxp1_pruned <= consumer ? "MISS the next change" : "see it");
  /* Savepoint and transaction rollback reuse only uncommitted numbers. */
  sqlite3_int64 before = q1(db, "select rev from _ct_state where tbl='a'");
  ex(db, "begin; update a set v=2 where id=1; rollback");
  ex(db, "update a set v=3 where id=3");
  printf("mono: rolled-back txn: state %lld -> next committed rev %lld (rolled-back number reused, never visible)\n", before,
         q1(db, "select rev from _ct_log_a where id=3"));
  /* Exhaustion: the CHECK refuses the last value instead of overflowing to REAL. */
  ex(db, "update _ct_state set rev=9223372036854775805 where tbl='a'");
  int rc1 = sqlite3_exec(db, "update a set v=4 where id=1", 0, 0, 0);
  int rc2 = sqlite3_exec(db, "update a set v=5 where id=1", 0, 0, 0);
  printf("mono: exhaustion: write at max-2 rc=%d, then rc=%d (%s), state rev=%lld\n", rc1, rc2, sqlite3_errmsg(db),
         q1(db, "select rev from _ct_state"));
  /* VACUUM keeps the state row (and renumbers rowids only for tables without IPK). */
  sqlite3_close(db);
  rm_db(path);
  sqlite3_free(path);
  return r2 > consumer ? 0 : 1;
}

/* VACUUM renumbering of rowids for a table without INTEGER PRIMARY KEY. */
static void vacuum_rowid(void) {
  sqlite3 *db = open_db(":memory:");
  Tbl t = {"r", "rid integer", "rid", "rowid"};
  ex(db, "create table r(s text unique, v integer)");
  install(db, "nctxn", &t, 1);
  ex(db, "insert into r(rowid,s,v) values(10,'a',0),(20,'b',0),(30,'c',0); delete from r where rowid=10");
  sqlite3_int64 rev = q1(db, "select rev from _ct_state");
  ex(db, "create temp table before as select rowid as rid, s from r");
  ex(db, "vacuum");
  long moved = q1(db, "select count(*) from before b join r on r.s=b.s where r.rowid<>b.rid");
  printf("vacuum: rows of a no-IPK table whose rowid changed=%ld, revisions logged by VACUUM=%lld\n", moved,
         q1(db, "select rev from _ct_state") - rev);
  sqlite3_close(db);
}

/* sqlite3_blob_write bypasses triggers. */
static void blob_bypass(void) {
  sqlite3 *db = open_db(":memory:");
  Tbl t = {"b", "id integer", "id", "id"};
  ex(db, "create table b(id integer primary key, data blob)");
  install(db, "nctxn", &t, 1);
  ex(db, "insert into b values(1, zeroblob(8))");
  sqlite3_int64 rev = q1(db, "select rev from _ct_state");
  sqlite3_blob *bl;
  sqlite3_blob_open(db, "main", "b", "data", 1, 1, &bl);
  sqlite3_blob_write(bl, "XXXXXXXX", 8, 0);
  sqlite3_blob_close(bl);
  printf("blob: incremental blob write changed the row=%lld, revisions logged=%lld\n",
         q1(db, "select data<>zeroblob(8) from b"), q1(db, "select rev from _ct_state") - rev);
  sqlite3_close(db);
}

/* --------------------------------------------------------------- perf */
static void rm_db(const char *p) {
  char b[512];
  unlink(p);
  snprintf(b, sizeof b, "%s-wal", p), unlink(b);
  snprintf(b, sizeof b, "%s-shm", p), unlink(b);
}
static int cmp_d(const void *a, const void *b) {
  double x = *(const double *)a, y = *(const double *)b;
  return x < y ? -1 : x > y;
}
/*
** perf SCHEME DIR N BATCH REPEAT
** SCHEME: none | other (tracking installed on another table) | vec | ncrow |
**         nctxn | nctxn-noidx | trig (empty trigger bodies) | rev (revision
**         bump only)
** Phases: insert N rows; update N rows (each key updated REPEAT times in a
** row, i.e. N/REPEAT distinct keys); delete N rows. BATCH rows per
** transaction. Prints p50 per transaction, per-row means, and sizes.
*/
static void perf(const char *scheme, const char *dir, int n, int batch, int repeat) {
  char *path = fmt("%s/ct-%s.db", dir, scheme);
  rm_db(path);
  sqlite3 *db = open_db(path);
  ex(db, "create table t(id integer primary key, a integer, b text, c blob)");
  ex(db, "create table other(id integer primary key, v integer)");
  Tbl t = {"t", "id integer", "id", "id"};
  Tbl o = {"other", "id integer", "id", "id"};
  if (!strcmp(scheme, "other")) install(db, "nctxn", &o, 1);
  else if (!strcmp(scheme, "nctxn-noidx")) install(db, "nctxn", &t, 0);
  else if (!strcmp(scheme, "nctxn-tok")) {
    /* Per-transaction (revision, token) ancestry rows for external consumers. */
    install(db, "nctxn", &t, 1);
    ex(db, "create table _ct_revs(tbl text not null, rev integer not null, token blob not null, primary key(tbl, rev)) without rowid;"
           "create trigger _ct_revs_t after update of rev on _ct_state begin insert into _ct_revs values(new.tbl, new.rev, _ct_nonce()); end;");
  }
  else if (!strcmp(scheme, "trig")) {
    ex(db, "create trigger ti after insert on t begin select 1; end;"
           "create trigger tu after update on t begin select 1; end;"
           "create trigger td after delete on t begin select 1; end;");
  } else if (!strcmp(scheme, "rev")) {
    install_state(db);
    ex(db, "insert into _ct_state(tbl, incarnation) values('t', _ct_nonce())");
    ex(db, "create trigger ti after insert on t begin update _ct_state set rev=rev+1 where tbl='t'; end;"
           "create trigger tu after update on t begin update _ct_state set rev=rev+1 where tbl='t'; end;"
           "create trigger td after delete on t begin update _ct_state set rev=rev+1 where tbl='t'; end;");
  } else if (!strcmp(scheme, "revtxn")) {
    install_state(db);
    ex(db, "insert into _ct_state(tbl, incarnation) values('t', _ct_nonce())");
    ex(db, "create trigger ti after insert on t begin update _ct_state set rev=rev+1, txid=_ct_txid() where tbl='t' and txid is not _ct_txid(); end;"
           "create trigger tu after update on t begin update _ct_state set rev=rev+1, txid=_ct_txid() where tbl='t' and txid is not _ct_txid(); end;"
           "create trigger td after delete on t begin update _ct_state set rev=rev+1, txid=_ct_txid() where tbl='t' and txid is not _ct_txid(); end;");
  } else install(db, scheme, &t, 1);
  sqlite3_stmt *ins, *upd, *del;
  sqlite3_prepare_v2(db, "insert into t(id,a,b,c) values(?1, ?1*7, printf('%040d', ?1), randomblob(64))", -1, &ins, 0);
  sqlite3_prepare_v2(db, "update t set a=a+1 where id=?1", -1, &upd, 0);
  sqlite3_prepare_v2(db, "delete from t where id=?1", -1, &del, 0);
  int ntx = n / batch;
  double *lat = malloc(sizeof(double) * ntx);
  const char *names[3] = {"insert", "update", "delete"};
  sqlite3_stmt *st[3] = {ins, upd, del};
  printf("perf scheme=%-11s dir=%s n=%d batch=%d repeat=%d\n", scheme, dir, n, batch, repeat);
  for (int ph = 0; ph < 3; ph++) {
    double t0 = now_us();
    for (int x = 0; x < ntx; x++) {
      double a = now_us();
      if (batch > 1) ex(db, "begin");
      for (int i = 0; i < batch; i++) {
        int row = x * batch + i;
        int key = ph == 1 ? (row / repeat) * repeat + 1 : row + 1;
        sqlite3_bind_int(st[ph], 1, key);
        if (sqlite3_step(st[ph]) != SQLITE_DONE) { fprintf(stderr, "step: %s\n", sqlite3_errmsg(db)); exit(2); }
        sqlite3_reset(st[ph]);
      }
      if (batch > 1) ex(db, "commit");
      lat[x] = now_us() - a;
      if (ph == 0 && x && x % (ntx / 4 ? ntx / 4 : 1) == 0) { fprintf(stderr, "  [%s %s %d/%d]\n", scheme, names[ph], x, ntx); }
    }
    double tot = now_us() - t0;
    qsort(lat, ntx, sizeof(double), cmp_d);
    long logrows = 0;
    if (q1(db, "select count(*) from sqlite_schema where name='_ct_log_t'")) logrows = q1(db, "select count(*) from _ct_log_t");
    printf("  %-6s p50/txn=%9.1f us  p99/txn=%9.1f us  mean/row=%7.2f us  log_rows=%ld\n", names[ph], lat[ntx / 2], lat[(ntx * 99) / 100], tot / n, logrows);
    if (ph == 0) {
      ex(db, "pragma wal_checkpoint(truncate)");
      long pages = q1(db, "pragma page_count");
      long logp = q1(db, "select count(*) from dbstat where name like '_ct_log_t%'");
      printf("  size after insert: db pages=%ld (log b-trees %ld pages = %.1f%%)\n", pages, logp, 100.0 * logp / pages);
    }
  }
  free(lat);
  sqlite3_finalize(ins), sqlite3_finalize(upd), sqlite3_finalize(del);
  sqlite3_close(db);
  rm_db(path);
  sqlite3_free(path);
}

/* Retention cleanup: N net-change log rows (half tombstones), prune half by revision. */
static void prune(const char *dir, int n) {
  char *path = fmt("%s/ct-prune.db", dir);
  rm_db(path);
  sqlite3 *db = open_db(path);
  Tbl t = {"t", "id integer", "id", "id"};
  ex(db, "create table t(id integer primary key, a integer)");
  install(db, "nctxn", &t, 1);
  ex(db, "begin");
  for (int i = 1; i <= n; i++) {
    exf(db, "insert into t values(%d, 0)", i);
    if (i % 100 == 0) ex(db, "commit; begin");
  }
  ex(db, "commit");
  exf(db, "delete from t where id %% 2 = 0");
  sqlite3_int64 floor = q1(db, "select rev from _ct_state") / 2;
  long before = q1(db, "select count(*) from _ct_log_t");
  double a = now_us();
  exf(db, "begin; delete from _ct_log_t where rev <= %lld; update _ct_state set floor=%lld; commit", floor, floor);
  double b = now_us();
  long after = q1(db, "select count(*) from _ct_log_t");
  printf("prune: n=%d log rows %ld -> %ld in %.1f ms (%.2f us/row)\n", n, before, after, (b - a) / 1e3, (b - a) / (before - after));
  sqlite3_close(db);
  rm_db(path);
  sqlite3_free(path);
}

int main(int argc, char **argv) {
  if (argc >= 2 && !strcmp(argv[1], "oracle") && argc >= 6) return oracle(argv[2], (unsigned)atoi(argv[3]), atoi(argv[4]), atoi(argv[5]));
  if (argc >= 2 && !strcmp(argv[1], "cases") && argc >= 4) return cases(argv[2], atoi(argv[3]));
  if (argc >= 3 && !strcmp(argv[1], "mono")) { int r = mono(argv[2]); vacuum_rowid(); blob_bypass(); return r; }
  if (argc >= 2 && !strcmp(argv[1], "perf") && argc >= 6) {
    perf(argv[2], argv[3], atoi(argv[4]), atoi(argv[5]), argc > 6 ? atoi(argv[6]) : 1);
    return 0;
  }
  if (argc >= 2 && !strcmp(argv[1], "prune") && argc >= 4) { prune(argv[2], atoi(argv[3])); return 0; }
  fprintf(stderr, "usage: see header\n");
  return 2;
}
