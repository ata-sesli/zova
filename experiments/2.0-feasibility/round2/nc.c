/*
** Round 2, change tracking: capture mechanisms for rows that triggers do not
** see (REPLACE conflict deletions, incremental blob writes), on top of the
** round 1 `ncopt` net-change program (per-table state row, per-transaction
** revision, key -> latest revision log with a revision index).
**
** Mechanisms (MECH):
**   base   : ncopt as in round 1, recursive_triggers off (known incomplete)
**   rec    : base + PRAGMA recursive_triggers=on
**   before : base + generated BEFORE INSERT/UPDATE triggers that log every row
**            a REPLACE could delete through each non-PK unique index
**   pre    : base + preupdate hook: DELETE events on tracked tables are
**            buffered per connection and drained into the log by the tracked
**            table's AFTER triggers; a buffered blob write vetoes the commit
**
** Commands:
**   cases MECH | oracle MECH SEED ROUNDS | probes | perf MECH DIR N BATCH UNIQ
*/
#include "sqlite3.h"
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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

/* ------------------------------------------------------- tracked tables */
#define MAXU 4
typedef struct {
  const char *name;
  const char *keydecl; /* log key columns with types */
  const char *keycols; /* log key column names */
  const char *keysel;  /* key columns of the table ("rowid" for rowid keys) */
  int npk;             /* 0: key is the rowid; else PK column indexes */
  int pkcol[2];
  const char *uniq[MAXU]; /* non-PK unique conflict predicates over T.* and new.* */
} Trk;

static Trk *trk[16];
static int ntrk;
static long vetoes, discarded;

/* Per-connection state: the transaction id and the preupdate buffers. */
typedef struct {
  sqlite3_int64 txid;
  sqlite3_str *buf[16];
  int nbuf[16], nblob[16];
} Ctx;

static int find(const char *name) {
  for (int i = 0; i < ntrk; i++)
    if (!strcmp(trk[i]->name, name)) return i;
  return -1;
}
static void clear_buffers(Ctx *x) {
  for (int i = 0; i < 16; i++) {
    if (x->buf[i]) sqlite3_free(sqlite3_str_finish(x->buf[i]));
    x->buf[i] = 0, x->nbuf[i] = 0, x->nblob[i] = 0;
  }
}

static void fn_txid(sqlite3_context *c, int n, sqlite3_value **v) {
  (void)n, (void)v;
  Ctx *x = sqlite3_user_data(c);
  if (x->txid == 0) {
    sqlite3_randomness(sizeof x->txid, &x->txid);
    x->txid = (x->txid & 0x7fffffffffffffffLL) | 1;
  }
  sqlite3_result_int64(c, x->txid);
}
static void fn_nonce(sqlite3_context *c, int n, sqlite3_value **v) {
  (void)n, (void)v;
  unsigned char b[16];
  sqlite3_randomness(16, b);
  sqlite3_result_blob(c, b, 16, SQLITE_TRANSIENT);
}
/* _ct_drain(T): the buffered keys of T as a JSON array of arrays, or NULL. */
static void fn_drain(sqlite3_context *c, int n, sqlite3_value **v) {
  (void)n;
  Ctx *x = sqlite3_user_data(c);
  int i = find((const char *)sqlite3_value_text(v[0]));
  if (i < 0 || !x->nbuf[i]) return;
  sqlite3_str_appendchar(x->buf[i], 1, ']');
  char *s = sqlite3_str_finish(x->buf[i]);
  x->buf[i] = 0, x->nbuf[i] = 0, x->nblob[i] = 0;
  sqlite3_result_text(c, s, -1, sqlite3_free);
}
static void fn_pending(sqlite3_context *c, int n, sqlite3_value **v) {
  (void)n;
  Ctx *x = sqlite3_user_data(c);
  int i = find((const char *)sqlite3_value_text(v[0]));
  sqlite3_result_int(c, i >= 0 && x->nbuf[i] > 0);
}
static int hook_commit(void *p) {
  Ctx *x = p;
  x->txid = 0;
  int veto = 0;
  for (int i = 0; i < 16; i++) {
    if (x->nblob[i]) veto = 1;
    else if (x->nbuf[i]) discarded++; /* rows of a failed statement: rolled back */
  }
  if (veto) vetoes++;
  clear_buffers(x);
  return veto;
}
static void hook_rollback(void *p) {
  Ctx *x = p;
  x->txid = 0;
  clear_buffers(x);
}
#ifdef SQLITE_ENABLE_PREUPDATE_HOOK
static void append_value(sqlite3_str *s, sqlite3_value *v) {
  switch (sqlite3_value_type(v)) {
  case SQLITE_INTEGER: sqlite3_str_appendf(s, "%lld", sqlite3_value_int64(v)); break;
  case SQLITE_FLOAT: sqlite3_str_appendf(s, "%!.17g", sqlite3_value_double(v)); break;
  case SQLITE_NULL: sqlite3_str_appendall(s, "null"); break;
  default: { /* prototype: keys without quotes or backslashes */
    sqlite3_str_appendf(s, "\"%s\"", (const char *)sqlite3_value_text(v));
  }
  }
}
static void hook_pre(void *p, sqlite3 *db, int op, const char *zdb, const char *zname, sqlite3_int64 k1, sqlite3_int64 k2) {
  (void)zdb, (void)k2;
  if (op != SQLITE_DELETE) return;
  Ctx *x = p;
  int ti = find(zname);
  if (ti < 0) return;
  Trk *t = trk[ti];
  sqlite3_str *b = x->buf[ti];
  if (!b) b = x->buf[ti] = sqlite3_str_new(0), sqlite3_str_appendchar(b, 1, '[');
  else sqlite3_str_appendchar(b, 1, ',');
  sqlite3_str_appendchar(b, 1, '[');
  if (t->npk == 0) sqlite3_str_appendf(b, "%lld", k1);
  for (int i = 0; i < t->npk; i++) {
    sqlite3_value *v = 0;
    sqlite3_preupdate_old(db, t->pkcol[i], &v);
    if (i) sqlite3_str_appendchar(b, 1, ',');
    append_value(b, v);
  }
  sqlite3_str_appendchar(b, 1, ']');
  x->nbuf[ti]++;
  if (sqlite3_preupdate_blobwrite(db) >= 0) x->nblob[ti]++;
}
#endif

static int use_pre, use_rec;
static sqlite3 *open_db(const char *path) {
  sqlite3 *db;
  if (sqlite3_open(path, &db) != SQLITE_OK) exit(2);
  sqlite3_busy_timeout(db, 5000);
  ex(db, "pragma journal_mode=wal; pragma synchronous=full; pragma foreign_keys=on");
  if (use_rec) ex(db, "pragma recursive_triggers=on");
  Ctx *x = calloc(1, sizeof *x); /* leaked with the connection: prototype */
  sqlite3_create_function(db, "_ct_txid", 0, SQLITE_UTF8, x, fn_txid, 0, 0);
  sqlite3_create_function(db, "_ct_nonce", 0, SQLITE_UTF8, 0, fn_nonce, 0, 0);
  sqlite3_create_function(db, "_ct_drain", 1, SQLITE_UTF8, x, fn_drain, 0, 0);
  sqlite3_create_function(db, "_ct_pending", 1, SQLITE_UTF8, x, fn_pending, 0, 0);
  sqlite3_commit_hook(db, hook_commit, x);
  sqlite3_rollback_hook(db, hook_rollback, x);
#ifdef SQLITE_ENABLE_PREUPDATE_HOOK
  if (use_pre) sqlite3_preupdate_hook(db, hook_pre, x);
#endif
  return db;
}

/* "new.k1, new.k2" / "T.k1, T.k2" */
static char *cols_of(const Trk *t, const char *prefix) {
  char buf[512] = "", cols[256];
  snprintf(cols, sizeof cols, "%s", t->keysel);
  char *save = 0;
  for (char *c = strtok_r(cols, ", ", &save); c; c = strtok_r(0, ", ", &save)) {
    if (buf[0]) strcat(buf, ", ");
    strcat(buf, prefix), strcat(buf, "."), strcat(buf, c);
  }
  return fmt("%s", buf);
}
static char *keychanged(const Trk *t) {
  char buf[512] = "", cols[256];
  snprintf(cols, sizeof cols, "%s", t->keysel);
  char *save = 0;
  for (char *c = strtok_r(cols, ", ", &save); c; c = strtok_r(0, ", ", &save)) {
    char one[128];
    snprintf(one, sizeof one, "%sold.%s is not new.%s", buf[0] ? " or " : "", c, c);
    strcat(buf, one);
  }
  return fmt("(%s)", buf);
}
static char *json_cols(const Trk *t) {
  int n = t->npk ? t->npk : 1;
  char buf[256] = "";
  for (int i = 0; i < n; i++) {
    char one[64];
    snprintf(one, sizeof one, "%sj.value->>%d", i ? ", " : "", i);
    strcat(buf, one);
  }
  return fmt("%s", buf);
}

static void install(sqlite3 *db, const char *mech, Trk *t) {
  trk[ntrk++] = t;
  if (!strcmp(mech, "none")) return;
  const char *T = t->name;
  exf(db, "create table _ct_st_%s(id integer primary key check(id=1), incarnation blob not null default (_ct_nonce()),"
          " rev integer not null default 0 check(typeof(rev)='integer' and rev>=0 and rev<9223372036854775807),"
          " txid integer not null default 0, floor integer not null default 0)", T);
  exf(db, "insert into _ct_st_%s(id) values(1)", T);
  exf(db, "create table _ct_log_%s(%s, rev integer not null, primary key(%s)) without rowid", T, t->keydecl, t->keycols);
  exf(db, "create index _ct_log_%s_rev on _ct_log_%s(rev)", T, T);
  char *kn = cols_of(t, "new"), *ko = cols_of(t, "old"), *kc = keychanged(t), *kt = cols_of(t, T), *kj = json_cols(t);
  const char *ups = "do update set rev=excluded.rev where rev<>excluded.rev;";
  char *bump = fmt("update _ct_st_%s set rev=rev+1, txid=_ct_txid() where id=1 and txid<>_ct_txid();", T);
  char *up_new = fmt("insert into _ct_log_%s(%s, rev) select %s, rev from _ct_st_%s where id=1 on conflict(%s) %s", T, t->keycols, kn, T, t->keycols, ups);
  char *up_old = fmt("insert into _ct_log_%s(%s, rev) select %s, rev from _ct_st_%s where id=1 on conflict(%s) %s", T, t->keycols, ko, T, t->keycols, ups);
  char *up_old_if = fmt("insert into _ct_log_%s(%s, rev) select %s, rev from _ct_st_%s where id=1 and %s on conflict(%s) %s", T, t->keycols, ko, T, kc, t->keycols, ups);
  int pre = !strcmp(mech, "pre") || !strcmp(mech, "pre2");
  int pre2 = !strcmp(mech, "pre2"); /* drain only in WHEN-guarded triggers */
  char *drain = pre ? fmt("insert into _ct_log_%s(%s, rev) select %s, st.rev from json_each(_ct_drain('%s')) j, _ct_st_%s st where st.id=1 on conflict(%s) %s",
                          T, t->keycols, kj, T, T, t->keycols, ups)
                    : fmt("");
  if (pre2) {
    /* bump repeated in the drain: trigger firing order must not matter */
    const char *ev[3] = {"insert", "update", "delete"};
    for (int e = 0; e < 3; e++)
      exf(db, "create trigger _ctp_%s_%c after %s on %s when _ct_pending('%s') begin %s %s end", T, ev[e][0], ev[e], T, T, bump, drain);
    sqlite3_free(drain);
    drain = fmt("");
  }
  exf(db, "create trigger _ct_%s_i after insert on %s begin %s %s %s end", T, T, bump, up_new, drain);
  exf(db, "create trigger _ct_%s_u after update on %s begin %s %s %s %s end", T, T, bump, up_new, up_old_if, drain);
  if (pre && !pre2) exf(db, "create trigger _ct_%s_d after delete on %s begin %s %s end", T, T, bump, drain);
  else exf(db, "create trigger _ct_%s_d after delete on %s begin %s %s end", T, T, bump, up_old);
  if (!strcmp(mech, "before") && t->uniq[0]) {
    char *body = fmt("%s", bump);
    for (int i = 0; i < MAXU && t->uniq[i]; i++) {
      char *pred = fmt("%s", t->uniq[i]);
      char *s = fmt("%s insert into _ct_log_%s(%s, rev) select %s, st.rev from %s, _ct_st_%s st where st.id=1 and %s on conflict(%s) %s",
                    body, T, t->keycols, kt, T, T, pred, t->keycols, ups);
      sqlite3_free(body), sqlite3_free(pred);
      body = s;
    }
    exf(db, "create trigger _ctb_%s_i before insert on %s begin %s end", T, T, body);
    exf(db, "create trigger _ctb_%s_u before update on %s begin %s end", T, T, body);
    sqlite3_free(body);
  }
  sqlite3_free(kn), sqlite3_free(ko), sqlite3_free(kc), sqlite3_free(kt), sqlite3_free(kj);
  sqlite3_free(bump), sqlite3_free(up_new), sqlite3_free(up_old), sqlite3_free(up_old_if), sqlite3_free(drain);
}

/* ----------------------------------------------------------- the oracle */
static Trk otabs[] = {
    {"a", "id integer", "id", "id", 0, {0}, {"a.u1 = new.u1", "a.u2 = new.u2", "a.x = new.x and a.v > 50 and new.v > 50", "lower(a.s) = lower(new.s)"}},
    {"w", "k1 text, k2 integer", "k1, k2", "k1, k2", 2, {0, 1}, {"w.u = new.u"}},
    {"p", "id integer", "id", "id", 0, {0}, {0}},
    {"c", "id integer", "id", "id", 0, {0}, {0}},
    {"n", "id integer", "id", "id", 0, {0}, {0}},
    {"r", "rid integer", "rid", "rowid", 0, {0}, {"r.s = new.s"}},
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
static void setup_oracle(sqlite3 *db, const char *mech) {
  ntrk = 0;
  oracle_schema(db);
  for (int i = 0; i < NT; i++) install(db, mech, &otabs[i]);
}

static unsigned rs;
static unsigned rnd(unsigned n) {
  rs = rs * 1103515245u + 12345u;
  return (rs >> 8) % n;
}
static const char *conflict(void) {
  static const char *c[] = {"", "or replace ", "or ignore ", "or abort ", "or fail ", "or rollback "};
  return c[rnd(6)];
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
  default: return fmt("replace into a(id,u1,u2,x,s,v) values(%d,'u%d',%d,%d,'S%d',%d)", k, rnd(40), rnd(40), rnd(20), rnd(30), 51 + rnd(49));
  }
}
static const char *rowsel(const Trk *t) { return !strcmp(t->keysel, "rowid") ? "rowid as rid, *" : "*"; }
static void snapshot(sqlite3 *db, sqlite3_int64 *pos) {
  for (int i = 0; i < NT; i++) {
    pos[i] = q1f(db, "select rev from _ct_st_%s", otabs[i].name);
    exf(db, "drop table if exists snap.%s", otabs[i].name);
    exf(db, "create table snap.%s as select %s from main.%s", otabs[i].name, rowsel(&otabs[i]), otabs[i].name);
  }
}
static long check_table(sqlite3 *db, const Trk *t, sqlite3_int64 pos, long *changed, long *reported) {
  const char *match = t->npk == 2 ? "l.k1 is k.k1 and l.k2 is k.k2" : (!strcmp(t->keysel, "rowid") ? "l.rid = k.rid" : "l.id = k.id");
  char *diff = fmt(
      "with d as (select * from (select %s from main.%s except select * from snap.%s) union all select * from (select * from snap.%s except select %s from main.%s)),"
      " k as (select distinct %s from d)"
      " select count(*), coalesce(sum(not exists(select 1 from _ct_log_%s l where %s and l.rev > %lld)),0) from k",
      rowsel(t), t->name, t->name, t->name, rowsel(t), t->name, t->keycols, t->name, match, pos);
  sqlite3_stmt *s;
  if (sqlite3_prepare_v2(db, diff, -1, &s, 0) != SQLITE_OK) { fprintf(stderr, "prep diff %s: %s\n", t->name, sqlite3_errmsg(db)); exit(2); }
  sqlite3_step(s);
  long n = sqlite3_column_int64(s, 0), miss = sqlite3_column_int64(s, 1);
  sqlite3_finalize(s);
  sqlite3_free(diff);
  *changed += n;
  *reported += q1f(db, "select count(*) from _ct_log_%s where rev > %lld", t->name, pos);
  return miss;
}
static int oracle(const char *mech, unsigned seed, int rounds) {
  sqlite3 *db = open_db(":memory:");
  rs = seed;
  setup_oracle(db, mech);
  ex(db, "attach ':memory:' as snap");
  long misses = 0, changed = 0, reported = 0, stmts = 0, failed = 0;
  vetoes = discarded = 0;
  for (int round = 0; round < rounds; round++) {
    sqlite3_int64 pos[NT];
    snapshot(db, pos);
    int txns = 1 + rnd(4);
    for (int x = 0; x < txns; x++) {
      int explicit_txn = rnd(4) != 0, nsp = 0, ops = 1 + rnd(12);
      if (explicit_txn) ex(db, "begin");
      for (int o = 0; o < ops; o++) {
        if (explicit_txn && rnd(6) == 0) exf(db, "savepoint sp%d", nsp++);
        char *op = random_op();
        if (sqlite3_exec(db, op, 0, 0, 0) != SQLITE_OK) failed++;
        stmts++;
        sqlite3_free(op);
        if (explicit_txn && sqlite3_get_autocommit(db)) explicit_txn = 0, nsp = 0;
        if (explicit_txn && nsp && rnd(4) == 0) {
          int which = rnd(nsp);
          if (rnd(2)) exf(db, "rollback to sp%d", which), nsp = which + 1;
          else exf(db, "release sp%d", which), nsp = which;
        }
      }
      if (explicit_txn) ex(db, rnd(5) == 0 ? "rollback" : "commit");
    }
    for (int i = 0; i < NT; i++) misses += check_table(db, &otabs[i], pos[i], &changed, &reported);
  }
  printf("oracle mech=%s seed=%u rounds=%d: statements=%ld failed=%ld changed_keys=%ld reported_keys=%ld MISSING=%ld (vetoes=%ld discarded_leftovers=%ld)\n",
         mech, seed, rounds, stmts, failed, changed, reported, misses, vetoes, discarded);
  sqlite3_close(db);
  return misses ? 1 : 0;
}
static int one_case(const char *mech, const char *label, const char *setup, const char *op) {
  sqlite3 *db = open_db(":memory:");
  setup_oracle(db, mech);
  ex(db, setup);
  ex(db, "attach ':memory:' as snap");
  sqlite3_int64 pos[NT];
  snapshot(db, pos);
  int rc = sqlite3_exec(db, op, 0, 0, 0);
  long changed = 0, reported = 0, miss = 0;
  for (int i = 0; i < NT; i++) miss += check_table(db, &otabs[i], pos[i], &changed, &reported);
  printf("  %-44s rc=%d changed=%ld reported=%ld missing=%ld%s\n", label, rc, changed, reported, miss, miss ? "  <-- MISS" : "");
  sqlite3_close(db);
  return miss ? 1 : 0;
}
static int cases(const char *mech) {
  printf("cases mech=%s\n", mech);
  int bad = 0;
  const char *base =
      "insert into a values(1,'u1',1,1,'s1',60),(2,'u2',2,2,'s2',60),(3,'u3',3,3,'s3',60),(4,'u4',4,4,'s4',10);"
      "insert into w values('k',1,1,0),('k',2,2,0);"
      "insert into p values(1,0),(2,0);"
      "insert into c values(1,1,0),(2,1,0),(3,2,0);"
      "insert into n values(1,1,0),(2,2,0);"
      "insert into r(rowid,s,v) values(1,'r1',0),(2,'r2',0);";
  bad += one_case(mech, "PK change (IPK)", base, "update a set id=10 where id=1");
  bad += one_case(mech, "composite PK change (WITHOUT ROWID)", base, "update w set k2=7 where k2=1");
  bad += one_case(mech, "rowid change (no IPK)", base, "update r set rowid=9 where rowid=1");
  bad += one_case(mech, "REPLACE deleting 3 rows (pk,u1,u2)", base, "replace into a values(1,'u2',3,7,'s7',0)");
  bad += one_case(mech, "REPLACE via partial unique index", base, "replace into a values(8,'u8',8,2,'s8',99)");
  bad += one_case(mech, "REPLACE via expression unique index", base, "replace into a values(8,'u8',8,8,'S3',0)");
  bad += one_case(mech, "UPDATE OR REPLACE deleting other row", base, "update or replace a set u1='u2' where id=1");
  bad += one_case(mech, "REPLACE on WITHOUT ROWID unique", base, "replace into w values('z',1,2,5)");
  bad += one_case(mech, "REPLACE on rowid-table unique", base, "replace into r(s,v) values('r1',5)");
  bad += one_case(mech, "REPLACE parent -> FK cascade", base, "replace into p values(1,9)");
  bad += one_case(mech, "REPLACE then statement fails (FK)", base, "replace into c values(1,99,0)");
  bad += one_case(mech, "REPLACE in savepoint rolled back, commit", base,
                  "begin; savepoint s; replace into a values(1,'u2',3,7,'s7',0); rollback to s; release s; insert into a values(30,'u30',30,30,'s30',0); commit");
  bad += one_case(mech, "FK on delete cascade", base, "delete from p where id=1");
  bad += one_case(mech, "DELETE all", base, "delete from c");
  return bad;
}

/* --------------------------------------------------------------- probes */
static int auth_calls, auth_update_on_t;
static int auth_cb(void *p, int code, const char *a, const char *b, const char *c, const char *d) {
  (void)p, (void)c, (void)d;
  auth_calls++;
  if (code == SQLITE_UPDATE && a && !strcmp(a, "b")) auth_update_on_t++;
  (void)b;
  return SQLITE_OK;
}
static void probes(const char *mech) {
  printf("probes mech=%s\n", mech);
  /* 1. Incremental blob write on a tracked table. */
  {
    sqlite3 *db = open_db(":memory:");
    ntrk = 0;
    static Trk tb = {"b", "id integer", "id", "id", 0, {0}, {0}};
    ex(db, "create table b(id integer primary key, data blob)");
    install(db, mech, &tb);
    ex(db, "insert into b values(1, zeroblob(8))");
    sqlite3_int64 rev = q1(db, "select rev from _ct_st_b");
    sqlite3_set_authorizer(db, auth_cb, 0);
    auth_calls = auth_update_on_t = 0;
    sqlite3_blob *bl = 0;
    int rc_open = sqlite3_blob_open(db, "main", "b", "data", 1, 1, &bl);
    sqlite3_set_authorizer(db, 0, 0);
    int rc_w = bl ? sqlite3_blob_write(bl, "XXXXXXXX", 8, 0) : -1;
    int rc_c = bl ? sqlite3_blob_close(bl) : -1;
    printf("  blob autocommit: open rc=%d (authorizer calls=%d, SQLITE_UPDATE on b=%d) write rc=%d close rc=%d (%s); row changed=%lld revisions logged=%lld\n",
           rc_open, auth_calls, auth_update_on_t, rc_w, rc_c, sqlite3_errmsg(db), q1(db, "select data<>zeroblob(8) from b"),
           q1(db, "select rev from _ct_st_b") - rev);
    ex(db, "begin");
    sqlite3_blob_open(db, "main", "b", "data", 1, 1, &bl);
    rc_w = sqlite3_blob_write(bl, "YYYYYYYY", 8, 0);
    sqlite3_blob_close(bl);
    int rc_commit = sqlite3_exec(db, "commit", 0, 0, 0);
    printf("  blob in txn: write rc=%d commit rc=%d (%s); row changed=%lld\n", rc_w, rc_commit, sqlite3_errmsg(db),
           q1(db, "select cast(substr(data,1,1) as text)='Y' from b"));
    sqlite3_close(db);
  }
  /* 2. recursive_triggers changes user trigger semantics. */
  {
    sqlite3 *db = open_db(":memory:");
    ex(db, "create table u(id integer primary key, v integer);"
           "create trigger u_up after update on u when new.v < 5 begin update u set v = new.v + 1 where id = new.id; end;"
           "insert into u values(1,0); update u set v=1 where id=1");
    printf("  user self-updating trigger: final v=%lld (recursive_triggers=%d)\n", q1(db, "select v from u"), use_rec);
    sqlite3_close(db);
  }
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
/* MECH may be "other": tracking (pre) installed on another table only. */
static void perf(const char *mech, const char *dir, int n, int batch, int uniq) {
  char *path = fmt("%s/nc-%s.db", dir, mech);
  rm_db(path);
  sqlite3 *db = open_db(path);
  ntrk = 0;
  ex(db, uniq ? "create table t(id integer primary key, a integer, b text unique, c blob)" : "create table t(id integer primary key, a integer, b text, c blob)");
  ex(db, "create table other(id integer primary key, v integer)");
  static Trk tt = {"t", "id integer", "id", "id", 0, {0}, {"t.b = new.b"}};
  static Trk to = {"other", "id integer", "id", "id", 0, {0}, {0}};
  tt.uniq[0] = uniq ? "t.b = new.b" : 0;
  if (!strcmp(mech, "other")) install(db, "pre", &to);
  else install(db, mech, &tt);
  sqlite3_stmt *st[3];
  sqlite3_prepare_v2(db, "insert into t(id,a,b,c) values(?1, ?1*7, printf('%040d', ?1), randomblob(64))", -1, &st[0], 0);
  sqlite3_prepare_v2(db, "update t set a=a+1 where id=?1", -1, &st[1], 0);
  sqlite3_prepare_v2(db, "delete from t where id=?1", -1, &st[2], 0);
  int ntx = n / batch;
  double *lat = malloc(sizeof(double) * ntx);
  const char *names[3] = {"insert", "update", "delete"};
  printf("perf mech=%-7s pre_build=%d n=%d batch=%d uniq=%d\n", mech,
#ifdef SQLITE_ENABLE_PREUPDATE_HOOK
         1,
#else
         0,
#endif
         n, batch, uniq);
  for (int ph = 0; ph < 3; ph++) {
    double t0 = now_us();
    for (int x = 0; x < ntx; x++) {
      double a = now_us();
      if (batch > 1) ex(db, "begin");
      for (int i = 0; i < batch; i++) {
        sqlite3_bind_int(st[ph], 1, x * batch + i + 1);
        if (sqlite3_step(st[ph]) != SQLITE_DONE) { fprintf(stderr, "step: %s\n", sqlite3_errmsg(db)); exit(2); }
        sqlite3_reset(st[ph]);
      }
      if (batch > 1) ex(db, "commit");
      lat[x] = now_us() - a;
    }
    double tot = now_us() - t0;
    qsort(lat, ntx, sizeof(double), cmp_d);
    printf("  %-6s p50/txn=%9.1f us  mean/row=%7.2f us\n", names[ph], lat[ntx / 2], tot / n);
  }
  free(lat);
  for (int i = 0; i < 3; i++) sqlite3_finalize(st[i]);
  sqlite3_close(db);
  rm_db(path);
  sqlite3_free(path);
}

#ifndef NC_NO_MAIN
int main(int argc, char **argv) {
  if (argc < 3) { fprintf(stderr, "usage: see header\n"); return 2; }
  const char *mech = argv[2];
  use_rec = !strcmp(mech, "rec");
  use_pre = !strcmp(mech, "pre") || !strcmp(mech, "pre2") || !strcmp(mech, "other");
#ifndef SQLITE_ENABLE_PREUPDATE_HOOK
  if (use_pre) { fprintf(stderr, "pre needs the preupdate build\n"); return 2; }
#endif
  if (!strcmp(argv[1], "cases")) return cases(mech);
  if (!strcmp(argv[1], "oracle") && argc >= 5) return oracle(mech, (unsigned)atoi(argv[3]), atoi(argv[4]));
  if (!strcmp(argv[1], "probes")) { probes(mech); return 0; }
  if (!strcmp(argv[1], "perf") && argc >= 7) { perf(mech, argv[3], atoi(argv[4]), atoi(argv[5]), atoi(argv[6])); return 0; }
  return 2;
}
#endif
