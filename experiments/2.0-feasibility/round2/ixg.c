/*
** Round 2, I-B2 generalized: online index construction in index-key order for
** arbitrary index shapes, driven by the generic net-change log (nc.c, pre2).
**
** The index entry layout (expressions/columns, collation, direction, and the
** trailing rowid or PRIMARY KEY columns) is read from PRAGMA index_xinfo of the
** same index created on an empty in-memory copy of the schema. Coverage is the
** partial-index predicate  [W AND] entry <_index bound , expanded into a
** NULL-safe lexicographic comparison with per-column collation and direction.
**
**   start : stub index moved onto t with coverage 0; register at the head
**   run   : snapshot entries >= bound, sorted in index order (read txn)
**   batch : (write txn) consume the log into temp._chg (current entry of every
**           row changed since registration); insert the run slice minus changed
**           rows plus changed rows whose current entry is in [lo, hi); widen
**   unique: deferred: duplicate scan in a read txn at V, then in the final
**           write txn check rows changed since V and declare UNIQUE
**
**   check SPEC ROWS BATCH SEED [INJECT]   INJECT: 0 none, 1 dup before scan,
**                                         2 dup after scan, 3 dup+undo after scan
*/
#define NC_NO_MAIN
#include "nc.c"
#include <pthread.h>

static char *qtext(sqlite3 *db, const char *sql) {
  sqlite3_stmt *s;
  if (sqlite3_prepare_v2(db, sql, -1, &s, 0) != SQLITE_OK) { fprintf(stderr, "FATAL prep [%s]: %s\n", sql, sqlite3_errmsg(db)); exit(2); }
  char *r = 0;
  if (sqlite3_step(s) == SQLITE_ROW && sqlite3_column_type(s, 0) != SQLITE_NULL) r = fmt("%s", sqlite3_column_text(s, 0));
  sqlite3_finalize(s);
  return r;
}

/* ----------------------------------------------------------------- specs */
typedef struct {
  const char *name;
  int shape;          /* 0: t(id IPK), 1: rowid table, 2: WITHOUT ROWID (k1 NOCASE, k2 DESC) */
  const char *cols;   /* CREATE INDEX column list */
  const char *where;  /* target predicate or NULL */
  int unique;
  const char *exprs;  /* expression key columns in order, '|' separated */
} Spec;
static Spec specs[] = {
    {"comp", 0, "b COLLATE NOCASE DESC, a, c DESC", 0, 0, 0},
    {"expr", 0, "lower(b), a % 7 DESC, substr(b,1,2) COLLATE NOCASE", 0, 0, "lower(b)|a % 7|substr(b,1,2)"},
    {"partial", 0, "a, b", "c > 0.5", 0, 0},
    {"real", 1, "c DESC, a", 0, 0, 0},
    {"wr", 2, "a DESC, b COLLATE NOCASE", 0, 0, 0},
    {"wrkey", 2, "k2, a", 0, 0, 0},
    {"uab", 0, "a, b COLLATE NOCASE", 0, 1, 0},
    {"upart", 0, "a", "c > 0.5", 1, 0},
    {"uexpr", 2, "lower(b)", 0, 1, "lower(b)"},
};
static const char *shape_ddl[] = {
    "CREATE TABLE t(id INTEGER PRIMARY KEY, a INT, b TEXT, c REAL)",
    "CREATE TABLE t(a INT, b TEXT, c REAL)",
    "CREATE TABLE t(k1 TEXT COLLATE NOCASE, k2 INT, a INT, b TEXT, c REAL, PRIMARY KEY(k1, k2 DESC)) WITHOUT ROWID",
};
static Trk shape_trk[] = {
    {"t", "id integer", "id", "id", 0, {0}, {0}},
    {"t", "rid integer", "rid", "rowid", 0, {0}, {0}},
    {"t", "k1 text collate nocase, k2 integer", "k1, k2", "k1, k2", 2, {0, 1}, {0}},
};
/* primary key of the shape: columns, aliases in temp tables, collations */
static const char *pk_cols[3][2] = {{"id", 0}, {"rowid", 0}, {"k1", "k2"}};
static const char *pk_log[3][2] = {{"id", 0}, {"rid", 0}, {"k1", "k2"}};
static const char *pk_coll[3][2] = {{"BINARY", 0}, {"BINARY", 0}, {"NOCASE", "BINARY"}};
static int npk(int shape) { return shape == 2 ? 2 : 1; }

/* ------------------------------------------------------- entry layout */
#define MAXE 8
static Spec *S;
static int m, nk;              /* entry columns, key columns */
static char *E[MAXE];          /* entry expressions over t */
static char C[MAXE][32];       /* collations */
static int D[MAXE];            /* DESC */
static const char *W;          /* target predicate or NULL */

static void layout(void) {
  sqlite3 *db;
  sqlite3_open(":memory:", &db);
  ex(db, shape_ddl[S->shape]);
  exf(db, "CREATE INDEX ix ON t(%s)%s%s", S->cols, S->where ? " WHERE " : "", S->where ? S->where : "");
  sqlite3_stmt *st;
  sqlite3_prepare_v2(db, "SELECT cid, name, desc, coll, key FROM pragma_index_xinfo('ix') ORDER BY seqno", -1, &st, 0);
  char ex_buf[512] = "";
  snprintf(ex_buf, sizeof ex_buf, "%s", S->exprs ? S->exprs : "");
  char *save = 0, *next_expr = strtok_r(ex_buf, "|", &save);
  m = nk = 0;
  while (sqlite3_step(st) == SQLITE_ROW) {
    int cid = sqlite3_column_int(st, 0);
    if (cid == -2) {
      E[m] = fmt("(%s)", next_expr);
      next_expr = strtok_r(0, "|", &save);
    } else if (cid == -1) E[m] = fmt("rowid");
    else E[m] = fmt("%s", sqlite3_column_text(st, 1));
    D[m] = sqlite3_column_int(st, 2);
    snprintf(C[m], sizeof C[m], "%s", sqlite3_column_text(st, 3));
    if (sqlite3_column_int(st, 4)) nk++;
    m++;
  }
  sqlite3_finalize(st);
  sqlite3_close(db);
  W = S->where;
  printf("layout %s:", S->name);
  for (int i = 0; i < m; i++) printf(" %s%s COLLATE %s%s", i < nk ? "" : "+", E[i], C[i], D[i] ? " DESC" : "");
  printf("%s%s\n", W ? " WHERE " : "", W ? W : "");
}

static char *X_table(int i);
/* entry <_index bound, NULL-safe; X(i) names column i, B[i] are SQL literals */
static char *lt(char *(*X)(int), char **B, int i) {
  if (i == m) return fmt("0");
  char *x = X(i), *rest = lt(X, B, i + 1), *r;
  int bnull = !strcmp(B[i], "NULL");
  int desc = D[i] && !(getenv("IXG_BREAK") && !strcmp(getenv("IXG_BREAK"), "desc") && X == X_table);
  char *less = desc ? (bnull ? fmt("%s IS NOT NULL", x) : fmt("(%s IS NOT NULL AND %s COLLATE %s > %s)", x, x, C[i], B[i]))
                    : (bnull ? 0 : fmt("(%s IS NULL OR %s COLLATE %s < %s)", x, x, C[i], B[i]));
  char *eq = bnull ? fmt("%s IS NULL", x) : fmt("(%s IS NOT NULL AND %s COLLATE %s = %s)", x, x, C[i], B[i]);
  if (!strcmp(rest, "0")) r = less ? fmt("%s", less) : fmt("0");
  else r = less ? fmt("(%s OR (%s AND %s))", less, eq, rest) : fmt("(%s AND %s)", eq, rest);
  sqlite3_free(x), sqlite3_free(rest), sqlite3_free(less), sqlite3_free(eq);
  return r;
}
static char *X_table(int i) { return fmt("%s", E[i]); }
static char *X_temp(int i) { return fmt("e%d", i); }

static char *order_by(char *(*X)(int)) {
  sqlite3_str *s = sqlite3_str_new(0);
  for (int i = 0; i < m; i++) {
    char *x = X(i);
    sqlite3_str_appendf(s, "%s%s COLLATE %s%s", i ? ", " : "", x, C[i], D[i] ? " DESC" : "");
    sqlite3_free(x);
  }
  return sqlite3_str_finish(s);
}
static char *list(const char *fmt_one, int n) { /* "e0, e1, ..." */
  sqlite3_str *s = sqlite3_str_new(0);
  for (int i = 0; i < n; i++) sqlite3_str_appendf(s, i ? ", " : ""), sqlite3_str_appendf(s, fmt_one, i, i);
  return sqlite3_str_finish(s);
}
static char *entry_sel(void) {
  sqlite3_str *s = sqlite3_str_new(0);
  for (int i = 0; i < m; i++) sqlite3_str_appendf(s, "%s%s AS e%d", i ? ", " : "", E[i], i);
  return sqlite3_str_finish(s);
}
static char *pk_sel(void) {
  return npk(S->shape) == 2 ? fmt("k1 AS p0, k2 AS p1") : fmt("%s AS p0", pk_cols[S->shape][0]);
}
static char *pk_match(const char *a, const char *b) {
  if (npk(S->shape) == 2) return fmt("%s.p0 = %s.p0 COLLATE NOCASE AND %s.p1 = %s.p1", a, b, a, b);
  return fmt("%s.p0 = %s.p0", a, b);
}

/* ----------------------------------------------------------- schema ops */
static void set_index_sql(sqlite3 *db, int unique, const char *pred) {
  char *sql = pred ? fmt("CREATE %sINDEX ix ON t(%s) WHERE %s", unique ? "UNIQUE " : "", S->cols, pred)
                   : fmt("CREATE %sINDEX ix ON t(%s)%s%s", unique ? "UNIQUE " : "", S->cols, W ? " WHERE " : "", W ? W : "");
  sqlite3_int64 v = q1(db, "PRAGMA schema_version");
  sqlite3_db_config(db, SQLITE_DBCONFIG_WRITABLE_SCHEMA, 1, 0);
  sqlite3_stmt *st;
  sqlite3_prepare_v2(db, "UPDATE sqlite_schema SET tbl_name='t', sql=?1 WHERE type='index' AND name='ix'", -1, &st, 0);
  sqlite3_bind_text(st, 1, sql, -1, SQLITE_STATIC);
  if (sqlite3_step(st) != SQLITE_DONE || sqlite3_changes(db) != 1) { fprintf(stderr, "schema update failed\n"); exit(2); }
  sqlite3_finalize(st);
  sqlite3_db_config(db, SQLITE_DBCONFIG_WRITABLE_SCHEMA, 0, 0);
  exf(db, "PRAGMA schema_version=%lld", v + 1);
  sqlite3_free(sql);
}
static char *coverage(char **B) { /* the table-level partial predicate for bound B */
  char *l = B ? lt(X_table, B, 0) : fmt("0");
  char *r = W ? fmt("(%s) AND %s", W, l) : fmt("%s", l);
  sqlite3_free(l);
  return r;
}
static void imposter(sqlite3 *db, const char *name, int on) {
  if (!on) { sqlite3_test_control(SQLITE_TESTCTRL_IMPOSTER, db, "main", 0, 1); return; }
  sqlite3_int64 root = q1(db, "SELECT rootpage FROM sqlite_schema WHERE type='index' AND name='ix'");
  sqlite3_str *s = sqlite3_str_new(0);
  sqlite3_str_appendf(s, "CREATE TABLE %s(", name);
  for (int i = 0; i < m; i++) sqlite3_str_appendf(s, "e%d COLLATE %s, ", i, C[i]);
  sqlite3_str_appendf(s, "PRIMARY KEY(");
  for (int i = 0; i < m; i++) sqlite3_str_appendf(s, "%se%d%s", i ? ", " : "", i, D[i] ? " DESC" : "");
  sqlite3_str_appendf(s, ")) WITHOUT ROWID");
  char *sql = sqlite3_str_finish(s);
  sqlite3_test_control(SQLITE_TESTCTRL_IMPOSTER, db, "main", 1, (int)root);
  int rc = sqlite3_exec(db, sql, 0, 0, 0);
  sqlite3_test_control(SQLITE_TESTCTRL_IMPOSTER, db, "main", 0, 0);
  if (rc) { fprintf(stderr, "imposter: %s\n", sqlite3_errmsg(db)); exit(2); }
  sqlite3_free(sql);
}

/* -------------------------------------------------------------- builder */
static sqlite3_int64 consumed;   /* log revision consumed into temp._chg */
static char **bound;             /* NULL: nothing covered yet */
static long long pos;            /* next run position */
static double max_excl;

static void ib_start(sqlite3 *db) {
  ex(db, "BEGIN IMMEDIATE");
  ex(db, "CREATE TABLE _ib_stub(x); CREATE INDEX ix ON _ib_stub(x)");
  char *cov = coverage(0);
  set_index_sql(db, 0, cov);
  sqlite3_free(cov);
  ex(db, "COMMIT");
  ex(db, "DROP TABLE _ib_stub");
}
/* (Re)register at the head and snapshot the run from the bound upwards. */
static void ib_run(sqlite3 *db) {
  ex(db, "BEGIN IMMEDIATE");
  consumed = q1(db, "SELECT rev FROM _ct_st_t");
  ex(db, "COMMIT");
  char *ecols = list("e%d", m), *pcols = list("p%d", npk(S->shape));
  ex(db, "DROP TABLE IF EXISTS temp._run; DROP TABLE IF EXISTS temp._chg");
  exf(db, "CREATE TEMP TABLE _run(%s, %s)", ecols, pcols);
  sqlite3_str *s = sqlite3_str_new(0);
  sqlite3_str_appendf(s, "CREATE TEMP TABLE _chg(");
  for (int i = 0; i < npk(S->shape); i++) sqlite3_str_appendf(s, "p%d COLLATE %s, ", i, pk_coll[S->shape][i]);
  sqlite3_str_appendf(s, "present INT, %s, PRIMARY KEY(%s)) WITHOUT ROWID", ecols, pcols);
  char *chg = sqlite3_str_finish(s);
  ex(db, chg);
  sqlite3_free(chg);
  char *es = entry_sel(), *ps = pk_sel(), *ob = order_by(X_table);
  char *from = bound ? lt(X_table, bound, 0) : fmt("0");
  ex(db, "BEGIN");
  exf(db, "INSERT INTO temp._run SELECT %s, %s FROM main.t WHERE %s%s%sNOT %s ORDER BY %s", es, ps, W ? "(" : "", W ? W : "", W ? ") AND " : "", from, ob);
  ex(db, "COMMIT");
  pos = 1;
  sqlite3_free(ecols), sqlite3_free(pcols), sqlite3_free(es), sqlite3_free(ps), sqlite3_free(ob), sqlite3_free(from);
}
/* Consume the log: current entry (or absence) of every row changed since. */
static void consume(sqlite3 *db) {
  if (getenv("IXG_BREAK") && !strcmp(getenv("IXG_BREAK"), "chg")) { consumed = q1(db, "SELECT rev FROM _ct_st_t"); return; }
  int k = npk(S->shape);
  char *es = entry_sel(), *ps = pk_sel();
  sqlite3_str *j = sqlite3_str_new(0), *lk = sqlite3_str_new(0);
  for (int i = 0; i < k; i++) {
    sqlite3_str_appendf(j, "%sx.p%d = l.%s COLLATE %s", i ? " AND " : "", i, pk_log[S->shape][i], pk_coll[S->shape][i]);
    sqlite3_str_appendf(lk, "%sl.%s", i ? ", " : "", pk_log[S->shape][i]);
  }
  char *jn = sqlite3_str_finish(j), *lks = sqlite3_str_finish(lk), *xe = list("x.e%d", m);
  exf(db, "INSERT OR REPLACE INTO temp._chg SELECT %s, coalesce(x.w, 0), %s FROM main._ct_log_t l LEFT JOIN"
          " (SELECT %s, %s AS w, %s FROM main.t) x ON %s WHERE l.rev > %lld",
      lks, xe, ps, W ? W : "1", es, jn, consumed);
  consumed = q1(db, "SELECT rev FROM _ct_st_t");
  sqlite3_free(es), sqlite3_free(ps), sqlite3_free(jn), sqlite3_free(lks), sqlite3_free(xe);
}
static char **run_entry(sqlite3 *db, long long p) {
  sqlite3_stmt *st;
  char *q = fmt("SELECT %s FROM temp._run WHERE rowid=%lld", list("quote(e%d)", m), p);
  sqlite3_prepare_v2(db, q, -1, &st, 0);
  sqlite3_free(q);
  char **b = 0;
  if (sqlite3_step(st) == SQLITE_ROW) {
    b = calloc(m, sizeof *b);
    for (int i = 0; i < m; i++) b[i] = fmt("%s", sqlite3_column_text(st, i));
  }
  sqlite3_finalize(st);
  return b;
}
/* One batch. Returns 1 when the build has covered everything. */
static int ib_batch(sqlite3 *db, int n) {
  double t0 = now_us();
  ex(db, "BEGIN IMMEDIATE");
  consume(db);
  char **hi = run_entry(db, pos + n); /* NULL: last batch */
  imposter(db, "_imp", 1);
  char *ecols = list("e%d", m), *pm = pk_match("c", "r");
  char *lo_c = bound ? lt(X_temp, bound, 0) : fmt("0"), *hi_c = hi ? lt(X_temp, hi, 0) : fmt("1");
  exf(db, "INSERT INTO _imp SELECT %s FROM temp._run r WHERE r.rowid >= %lld AND r.rowid < %lld AND NOT EXISTS (SELECT 1 FROM temp._chg c WHERE %s)"
          " UNION ALL SELECT %s FROM temp._chg WHERE present AND NOT %s AND %s",
      ecols, pos, hi ? pos + n : (long long)1 << 62, pm, ecols, lo_c, hi_c);
  char *cov = hi ? coverage(hi) : 0;
  set_index_sql(db, 0, cov); /* the last batch installs the (non-unique) target */
  ex(db, "COMMIT");
  imposter(db, 0, 0);
  double e = (now_us() - t0) / 1000;
  if (e > max_excl) max_excl = e;
  bound = hi;
  pos += n;
  sqlite3_free(ecols), sqlite3_free(pm), sqlite3_free(lo_c), sqlite3_free(hi_c), sqlite3_free(cov);
  return hi == 0;
}

/* ----------------------------------------------------- deferred unique */
static char *dup_query(const char *indexed) {
  sqlite3_str *nn = sqlite3_str_new(0), *gb = sqlite3_str_new(0);
  for (int i = 0; i < nk; i++) {
    sqlite3_str_appendf(nn, " AND %s IS NOT NULL", E[i]);
    sqlite3_str_appendf(gb, "%s%s COLLATE %s", i ? ", " : "", E[i], C[i]);
  }
  char *a = sqlite3_str_finish(nn), *b = sqlite3_str_finish(gb);
  char *q = fmt("SELECT count(*) FROM (SELECT 1 FROM main.t %s WHERE %s%s GROUP BY %s HAVING count(*) > 1)", indexed, W ? W : "1", a, b);
  sqlite3_free(a), sqlite3_free(b);
  return q;
}
static void inject(sqlite3 *db, int undo) {
  /* a row equal to an existing one under the index's comparison, different bytes */
  const char *ins = S->shape == 0 ? "INSERT INTO t(id,a,b,c) SELECT 9000000, a, upper(b), 0.9 FROM t WHERE %s AND a IS NOT NULL AND b IS NOT NULL LIMIT 1"
                                  : "INSERT INTO t(k1,k2,a,b,c) SELECT 'zz', 1, a, upper(b), 0.9 FROM t WHERE %s AND b IS NOT NULL LIMIT 1";
  if (!undo) exf(db, ins, W ? W : "1");
  else exf(db, S->shape == 0 ? "DELETE FROM t WHERE id=9000000" : "DELETE FROM t WHERE k1='zz' AND k2=1");
}
/* Returns 1 if declared UNIQUE, 0 if refused; *agree: decision == oracle */
static int ib_unique(sqlite3 *db, int inject_mode, int *agree) {
  if (inject_mode == 1) inject(db, 0);
  char *dq = dup_query("INDEXED BY ix");
  ex(db, "BEGIN");
  sqlite3_int64 v = q1(db, "SELECT rev FROM _ct_st_t");
  sqlite3_int64 dups = q1(db, dq);
  ex(db, "COMMIT");
  if (inject_mode >= 2) inject(db, 0);
  if (inject_mode == 3) inject(db, 1);
  ex(db, "BEGIN IMMEDIATE");
  sqlite3_int64 c0 = consumed;
  consumed = v < c0 ? v : c0; /* re-consume everything after the scan point */
  consume(db);
  (void)c0;
  sqlite3_str *eq = sqlite3_str_new(0), *nn = sqlite3_str_new(0);
  for (int i = 0; i < nk; i++) {
    sqlite3_str_appendf(eq, " AND %s COLLATE %s = c.e%d", E[i], C[i], i);
    sqlite3_str_appendf(nn, " AND c.e%d IS NOT NULL", i);
  }
  char *eqs = sqlite3_str_finish(eq), *nns = sqlite3_str_finish(nn);
  sqlite3_int64 late = dups ? 0 : q1f(db, "SELECT count(*) FROM temp._chg c WHERE c.present%s AND (SELECT count(*) FROM main.t INDEXED BY ix WHERE %s%s) > 1", nns, W ? W : "1", eqs);
  int ok = dups == 0 && late == 0;
  char *oq = dup_query("NOT INDEXED");
  sqlite3_int64 oracle = q1(db, oq);
  *agree = ok == (oracle == 0);
  if (ok) set_index_sql(db, 1, 0);
  ex(db, "COMMIT");
  printf("  unique: scan_dups=%lld late_dups=%lld oracle_dups=%lld -> %s (%s)\n", dups, late, oracle, ok ? "DECLARED UNIQUE" : "REFUSED", *agree ? "agrees" : "DISAGREES");
  sqlite3_free(dq), sqlite3_free(eqs), sqlite3_free(nns), sqlite3_free(oq);
  return ok;
}

/* -------------------------------------------------------------- oracles */
static int integrity(sqlite3 *v) {
  char *r = qtext(v, "PRAGMA integrity_check");
  int ok = r && !strcmp(r, "ok");
  if (!ok) printf("  integrity_check: %s\n", r ? r : "?");
  sqlite3_free(r);
  return ok;
}
/* The index b-tree in its own order equals the qualifying rows sorted by the
** index's ORDER BY semantics (content, order, collation, NULL placement). */
static int content_order(sqlite3 *v) {
  ex(v, "BEGIN");
  imposter(v, "_chk", 1);
  sqlite3_str *qs = sqlite3_str_new(0);
  for (int i = 0; i < m; i++) sqlite3_str_appendf(qs, "%squote(e%d)", i ? "||','||" : "", i);
  char *qe = sqlite3_str_finish(qs), *es = entry_sel(), *ob = order_by(X_table);
  char *q1s = fmt("SELECT count(*), group_concat(%s, '|') FROM (SELECT * FROM _chk)", qe);
  char *q2s = fmt("SELECT count(*), group_concat(%s, '|') FROM (SELECT %s FROM main.t NOT INDEXED WHERE %s ORDER BY %s)", qe, es, W ? W : "1", ob);
  char *a = qtext(v, q1s), *b = qtext(v, q2s);
  sqlite3_int64 na = q1(v, q1s), nb = q1(v, q2s);
  ex(v, "COMMIT");
  imposter(v, 0, 0);
  int ok = na == nb && ((!a && !b) || (a && b && !strcmp(a, b)));
  printf("  content+order: index=%lld rows=%lld %s\n", na, nb, ok ? "EQUAL" : "DIFFERENT");
  sqlite3_free(qe), sqlite3_free(es), sqlite3_free(ob), sqlite3_free(q1s), sqlite3_free(q2s), sqlite3_free(a), sqlite3_free(b);
  return ok;
}

/* -------------------------------------------------------------- workload */
static unsigned wseed;
static unsigned wr(unsigned *s, unsigned n) { *s = *s * 1103515245u + 12345u; return (*s >> 8) % n; }
static uint64_t uctr;
static long long uniq_val(void) { /* distinct for distinct counters (odd multiplier, 62-bit) */
  uint64_t x = __atomic_add_fetch(&uctr, 1, __ATOMIC_RELAXED);
  return (long long)((x * 0x9E3779B97F4A7C15ull) >> 2);
}
static char *val_a(unsigned *s) { return wr(s, 20) == 0 ? fmt("NULL") : S->unique ? fmt("%lld", uniq_val()) : fmt("%u", wr(s, 100)); }
static char *val_b(unsigned *s) {
  if (wr(s, 20) == 0) return fmt("NULL");
  if (S->unique) return fmt("'%c%lld'", wr(s, 2) ? 'x' : 'X', uniq_val());
  return fmt("'%c%c'", (wr(s, 2) ? 'a' : 'A') + wr(s, 4), (wr(s, 2) ? 'a' : 'A') + wr(s, 4));
}
static char *val_c(unsigned *s) {
  if (wr(s, 20) == 0) return fmt("NULL");
  return wr(s, 4) == 0 ? fmt("%u.0", wr(s, 3)) : fmt("0.%03u", wr(s, 1000));
}
static char *pk_lit(unsigned *s, int rows) {
  if (S->shape == 2) return fmt("k1='%c%u' AND k2=%u", wr(s, 2) ? 'k' : 'K', wr(s, 200), wr(s, 2 * rows / 200 + 1));
  return fmt("%s=%u", S->shape == 0 ? "id" : "rowid", 1 + wr(s, 2 * rows));
}
static char *insert_sql(unsigned *s, int rows, const char *conf) {
  char *a = val_a(s), *b = val_b(s), *c = val_c(s), *r;
  if (S->shape == 2) r = fmt("INSERT %s INTO t(k1,k2,a,b,c) VALUES('%c%u',%u,%s,%s,%s)", conf, wr(s, 2) ? 'k' : 'K', wr(s, 200), wr(s, 2 * rows / 200 + 1), a, b, c);
  else r = fmt("INSERT %s INTO t(%s,a,b,c) VALUES(%u,%s,%s,%s)", conf, S->shape == 0 ? "id" : "rowid", 1 + wr(s, 2 * rows), a, b, c);
  sqlite3_free(a), sqlite3_free(b), sqlite3_free(c);
  return r;
}
static char *random_write(unsigned *s, int rows) {
  char *k = pk_lit(s, rows), *a = val_a(s), *b = val_b(s), *c = val_c(s), *r;
  switch (wr(s, 7)) {
  case 0: r = insert_sql(s, rows, wr(s, 2) ? "OR IGNORE" : "OR REPLACE"); break;
  case 1: r = fmt("UPDATE t SET a=%s, b=%s WHERE %s", a, b, k); break;
  case 2: r = fmt("UPDATE t SET c=%s WHERE %s", c, k); break;
  case 3: r = fmt("UPDATE t SET b=%s WHERE %s", b, k); break;
  case 4:
    if (S->shape == 2) r = fmt("UPDATE OR IGNORE t SET k2=%u WHERE %s", wr(s, 2 * rows / 200 + 1), k);
    else r = fmt("UPDATE OR IGNORE t SET %s=%u WHERE %s", S->shape == 0 ? "id" : "rowid", 1 + wr(s, 2 * rows), k);
    break;
  case 5: r = fmt("DELETE FROM t WHERE %s", k); break;
  default: r = insert_sql(s, rows, "OR IGNORE");
  }
  sqlite3_free(k), sqlite3_free(a), sqlite3_free(b), sqlite3_free(c);
  return r;
}
static const char *g_path;
static int g_rows;
static volatile int w_stop;
static long w_ops, w_err;
static void *writer_main(void *arg) {
  unsigned s = wseed + (unsigned)(intptr_t)arg * 7919u;
  sqlite3 *db = open_db(g_path);
  while (!w_stop) {
    char *q = random_write(&s, g_rows);
    if (sqlite3_exec(db, q, 0, 0, 0) != SQLITE_OK) __atomic_add_fetch(&w_err, 1, __ATOMIC_RELAXED);
    __atomic_add_fetch(&w_ops, 1, __ATOMIC_RELAXED);
    sqlite3_free(q);
    usleep(150);
  }
  sqlite3_close(db);
  return 0;
}

static int check(const char *spec, const char *dir, int rows, int batch, unsigned seed, int inject_mode) {
  for (size_t i = 0; i < sizeof specs / sizeof specs[0]; i++)
    if (!strcmp(specs[i].name, spec)) S = &specs[i];
  if (!S) return 2;
  layout();
  char *path = fmt("%s/ixg-%s.db", dir, spec);
  rm_db(path);
  g_path = path, g_rows = rows, wseed = seed;
  sqlite3 *db = open_db(path), *v = open_db(path);
  ex(db, shape_ddl[S->shape]);
  ntrk = 0;
  install(db, "pre2", &shape_trk[S->shape]);
  unsigned s = seed;
  ex(db, "BEGIN");
  for (int i = 0; i < rows; i++) {
    char *q = insert_sql(&s, rows, "OR IGNORE");
    ex(db, q);
    sqlite3_free(q);
  }
  ex(db, "COMMIT");
  pthread_t th[2];
  for (intptr_t i = 0; i < 2; i++) pthread_create(&th[i], 0, writer_main, (void *)i);
  usleep(50000);
  double t0 = now_us();
  ib_start(db);
  ib_run(db);
  int bad = 0, nb = 0;
  for (int done = 0; !done; nb++) {
    done = ib_batch(db, batch);
    if (!integrity(v)) bad++;
    if (nb == 4) ib_run(db); /* builder restart: re-register, new snapshot run */
    usleep(3000);
  }
  double build_ms = (now_us() - t0) / 1000;
  int agree = 1, uniq = 0;
  if (S->unique) uniq = ib_unique(db, inject_mode, &agree);
  usleep(100000);
  w_stop = 1;
  for (int i = 0; i < 2; i++) pthread_join(th[i], 0);
  if (!integrity(v)) bad++;
  if (!content_order(v)) bad++;
  if (!agree) bad++;
  char *final = qtext(v, "SELECT sql FROM sqlite_schema WHERE name='ix'");
  printf("check %s rows=%d batch=%d seed=%u inject=%d: batches=%d build=%.0f ms max_batch_txn=%.1f ms writer_ops=%ld errors=%ld BAD=%d\n  final: %s\n",
         spec, rows, batch, seed, inject_mode, nb, build_ms, max_excl, w_ops, w_err, bad, final);
  sqlite3_free(final);
  (void)uniq;
  sqlite3_close(v);
  sqlite3_close(db);
  rm_db(path);
  return bad != 0;
}

int main(int argc, char **argv) {
  use_pre = 1;
  if (argc >= 7 && !strcmp(argv[1], "check")) return check(argv[2], argv[3], atoi(argv[4]), atoi(argv[5]), (unsigned)atoi(argv[6]), argc >= 8 ? atoi(argv[7]) : 0);
  fprintf(stderr, "usage: check SPEC DIR ROWS BATCH SEED [INJECT]\n");
  return 2;
}
