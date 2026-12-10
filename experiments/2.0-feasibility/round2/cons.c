/*
** Round 2, change tracking: durable consumer positions on the net-change log.
**
**   consumer MECH SEED SECONDS BUDGET   writer thread + consumer mirror oracle
**
** The consumer keeps a mirror of table `a` (the oracle table) in a separate
** in-memory database. It registers, scans, pages through the log, acks, and
** reinitializes on Expired / IncarnationChanged. Meanwhile a writer thread
** runs the random oracle workload; a maintenance step enforces a distinct-key
** BUDGET on the log and expires consumers behind the new floor; tracking is
** occasionally reset (new incarnation) and the consumer connection reopened.
** At the end the consumer drains to the head and the mirror must equal `a`.
*/
#define NC_NO_MAIN
#include "nc.c"
#include <pthread.h>

/* ------------------------------------------------------ consumer schema */
static void consumer_schema(sqlite3 *db) {
  ex(db, "create table if not exists _ct_cons(tbl text not null, name text not null, incarnation blob not null,"
         " pos integer not null, expired integer not null default 0, lag_limit integer not null, lease_ms integer not null,"
         " last_ack_ms integer not null, primary key(tbl, name)) without rowid");
}
static sqlite3_int64 now_ms(void) { return (sqlite3_int64)(now_us() / 1000); }

enum { OK = 0, EXPIRED = 1, INCARNATION = 2, MISSING = 3 };

/* Register (or reset) a consumer at the current head, in one write transaction.
** Returns the head R; every change after this has rev > R. */
static sqlite3_int64 cons_register(sqlite3 *db, const char *T, const char *name, sqlite3_int64 lag_limit) {
  ex(db, "begin immediate");
  sqlite3_int64 r = q1f(db, "select rev from _ct_st_%s", T);
  exf(db, "insert or replace into _ct_cons values(%Q, %Q, (select incarnation from _ct_st_%s), %lld, 0, %lld, 600000, %lld)",
      T, name, T, r, lag_limit, now_ms());
  ex(db, "commit");
  return r;
}

/* Status of a consumer inside the current (read) transaction. */
static int cons_status(sqlite3 *db, const char *T, const char *name, sqlite3_int64 *pos) {
  sqlite3_stmt *s;
  char *q = fmt("select c.pos, c.expired, c.incarnation = st.incarnation, st.floor from _ct_cons c, _ct_st_%s st where c.tbl=%Q and c.name=%Q", T, T, name);
  sqlite3_prepare_v2(db, q, -1, &s, 0);
  sqlite3_free(q);
  int rc = MISSING;
  if (sqlite3_step(s) == SQLITE_ROW) {
    *pos = sqlite3_column_int64(s, 0);
    if (sqlite3_column_int(s, 1)) rc = EXPIRED;
    else if (!sqlite3_column_int(s, 2)) rc = INCARNATION;
    else if (*pos < sqlite3_column_int64(s, 3)) rc = EXPIRED; /* defensive: floor passed it */
    else rc = OK;
  }
  sqlite3_finalize(s);
  return rc;
}

static long snap_checks, snap_mismatch;
/* Mirror helpers: the mirror is "m.a" in an attached memory database. */
static void mirror_apply(sqlite3 *db, sqlite3_int64 id, int present) {
  exf(db, "delete from m.a where id=%lld", id);
  if (present) exf(db, "insert into m.a select * from main.a where id=%lld", id);
}

/* One page in one read transaction: rows (rev, id) > cursor, rev > pos, with
** the row's content from the same snapshot. Returns the status; sets
** *more, advances the cursor, and sets *head to the snapshot's head.
** The mirror lives in another database, so apply happens in the same read
** transaction (attached temp db writes do not need the main write lock). */
static int cons_page(sqlite3 *db, const char *T, const char *name, sqlite3_int64 *cur_rev, sqlite3_int64 *cur_key, int limit, int *more,
                     sqlite3_int64 *head, long *applied) {
  ex(db, "begin");
  sqlite3_int64 pos;
  int st = cons_status(db, T, name, &pos);
  if (st != OK) { ex(db, "commit"); return st; }
  if (*cur_rev < pos) *cur_rev = pos, *cur_key = INT64_MIN;
  *head = q1f(db, "select rev from _ct_st_%s", T);
  sqlite3_stmt *s;
  char *q = fmt("select l.rev, l.id, t.id is not null from _ct_log_%s l left join main.%s t on t.id = l.id"
                " where l.rev > ?1 or (l.rev = ?1 and l.id > ?2) order by l.rev, l.id limit ?3", T, T);
  sqlite3_prepare_v2(db, q, -1, &s, 0);
  sqlite3_free(q);
  sqlite3_bind_int64(s, 1, *cur_rev), sqlite3_bind_int64(s, 2, *cur_key), sqlite3_bind_int(s, 3, limit);
  int n = 0;
  while (sqlite3_step(s) == SQLITE_ROW) {
    *cur_rev = sqlite3_column_int64(s, 0), *cur_key = sqlite3_column_int64(s, 1);
    mirror_apply(db, *cur_key, sqlite3_column_int(s, 2));
    n++, (*applied)++;
  }
  sqlite3_finalize(s);
  *more = n == limit;
  if (!*more) { /* caught up in this snapshot: the mirror must equal the table now */
    snap_checks++;
    snap_mismatch += q1(db, "select (select count(*) from (select * from main.a except select * from m.a)) + (select count(*) from (select * from m.a except select * from main.a))") != 0;
  }
  ex(db, "commit");
  return OK;
}

/* Ack: everything through rev `upto` is applied. Prunes up to the new floor. */
static int cons_ack(sqlite3 *db, const char *T, const char *name, sqlite3_int64 upto) {
  ex(db, "begin immediate");
  sqlite3_int64 pos;
  int st = cons_status(db, T, name, &pos);
  if (st != OK) { ex(db, "commit"); return st; }
  if (upto > pos) exf(db, "update _ct_cons set pos=%lld, last_ack_ms=%lld where tbl=%Q and name=%Q", upto, now_ms(), T, name);
  /* floor = min position of unexpired consumers of this incarnation (or head). */
  sqlite3_int64 floor = q1f(db, "select coalesce((select min(pos) from _ct_cons c, _ct_st_%s st where c.tbl=%Q and not c.expired and c.incarnation=st.incarnation), (select rev from _ct_st_%s))", T, T, T);
  if (floor > q1f(db, "select floor from _ct_st_%s", T)) {
    exf(db, "update _ct_st_%s set floor=%lld", T, floor);
    exf(db, "delete from _ct_log_%s where rev <= %lld", T, floor);
  }
  ex(db, "commit");
  return OK;
}

/* Maintenance: distinct-key budget, revision-lag and lease expiry. */
static long expirations;
static void maintain(sqlite3 *db, const char *T, sqlite3_int64 budget) {
  ex(db, "begin immediate");
  sqlite3_int64 head = q1f(db, "select rev from _ct_st_%s", T), n = q1f(db, "select count(*) from _ct_log_%s", T);
  sqlite3_int64 floor = q1f(db, "select floor from _ct_st_%s", T), newfloor = floor;
  if (n > budget) /* smallest floor that leaves at most `budget` keys */
    newfloor = q1f(db, "select rev from _ct_log_%s order by rev limit 1 offset %lld", T, n - budget - 1);
  /* expire by lag, lease, or the budget floor */
  long e = sqlite3_total_changes(db);
  exf(db, "update _ct_cons set expired=1 where tbl=%Q and not expired and (pos < %lld or %lld - pos > lag_limit or %lld - last_ack_ms > lease_ms)",
      T, newfloor, head, now_ms());
  expirations += sqlite3_total_changes(db) - e;
  if (newfloor > floor) {
    exf(db, "update _ct_st_%s set floor=%lld", T, newfloor);
    exf(db, "delete from _ct_log_%s where rev <= %lld", T, newfloor);
  }
  ex(db, "commit");
}

/* New incarnation: history discarded, revisions keep counting up. */
static void reset_tracking(sqlite3 *db, const char *T) {
  ex(db, "begin immediate");
  exf(db, "update _ct_st_%s set incarnation=_ct_nonce(), floor=rev", T);
  exf(db, "delete from _ct_log_%s", T);
  ex(db, "commit");
}

/* --------------------------------------------------------------- writer */
static volatile int stop_writer;
static const char *g_path, *g_mech;
static unsigned g_seed;
static long w_stmts, w_failed, w_txns;
static void *writer(void *arg) {
  (void)arg;
  sqlite3 *db = open_db(g_path);
  unsigned seed = g_seed * 7919u + 1;
  while (!stop_writer) {
    rs = seed;
    int explicit_txn = rnd(3) != 0, ops = 1 + rnd(8);
    seed = rs;
    if (explicit_txn && sqlite3_exec(db, "begin immediate", 0, 0, 0) != SQLITE_OK) continue;
    for (int o = 0; o < ops; o++) {
      rs = seed;
      char *op = random_op();
      seed = rs;
      if (sqlite3_exec(db, op, 0, 0, 0) != SQLITE_OK) w_failed++;
      w_stmts++;
      sqlite3_free(op);
      if (explicit_txn && sqlite3_get_autocommit(db)) { explicit_txn = 0; break; }
    }
    if (explicit_txn) {
      rs = seed;
      int rb = rnd(6) == 0;
      seed = rs;
      sqlite3_exec(db, rb ? "rollback" : "commit", 0, 0, 0);
    }
    w_txns++;
  }
  sqlite3_close(db);
  return 0;
}

/* ------------------------------------------------------------- consumer */
typedef struct {
  long reinits, pages, applied, expired, incarnation, reopens, resets;
} CStats;

static sqlite3 *cons_open(const char *path) {
  sqlite3 *db = open_db(path);
  ex(db, "attach ':memory:' as m");
  ex(db, "create table m.a(id integer primary key, u1 text, u2 integer, x integer, s text, v integer)");
  return db;
}
/* Reinitialize: register at R first (pins the floor), then copy the table in
** key ranges over several read transactions. Rows copied in a newer state are
** fine; anything changed after R is in the log with rev > R. */
static sqlite3_int64 reinit(sqlite3 *db, CStats *cs) {
  cs->reinits++;
  sqlite3_int64 r = cons_register(db, "a", "c1", 100000);
  ex(db, "delete from m.a");
  sqlite3_int64 last = INT64_MIN;
  for (;;) {
    ex(db, "begin");
    sqlite3_int64 n0 = q1(db, "select count(*) from m.a");
    exf(db, "insert into m.a select * from main.a where id > %lld order by id limit 7", last);
    sqlite3_int64 got = q1(db, "select count(*) from m.a") - n0;
    if (got) last = q1(db, "select max(id) from m.a");
    ex(db, "commit");
    if (got < 7) break;
  }
  return r;
}

static int consumer_run(const char *mech, unsigned seed, int seconds, sqlite3_int64 budget, const char *dir) {
  char *path = fmt("%s/cons-%s-%u.db", dir, mech, seed);
  rm_db(path);
  g_path = path, g_mech = mech, g_seed = seed;
  sqlite3 *setup = open_db(path);
  ntrk = 0;
  oracle_schema(setup);
  install(setup, mech, &otabs[0]); /* track only `a` */
  consumer_schema(setup);
  sqlite3_close(setup);

  CStats cs = {0};
  sqlite3 *db = cons_open(path);
  sqlite3_int64 cur_rev = reinit(db, &cs), cur_key = INT64_MIN;
  stop_writer = 0;
  pthread_t th;
  pthread_create(&th, 0, writer, 0);
  double end = now_us() + seconds * 1e6;
  rs = seed * 31u + 7;
  unsigned crs = rs;
  int draining = 0;
  for (;;) {
    if (!draining && now_us() >= end) { stop_writer = 1; pthread_join(th, 0); draining = 1; }
    int more;
    sqlite3_int64 head;
    int st = cons_page(db, "a", "c1", &cur_rev, &cur_key, 5, &more, &head, &cs.applied);
    cs.pages++;
    if (st != OK) {
      if (st == EXPIRED) cs.expired++;
      else cs.incarnation++;
      cur_rev = reinit(db, &cs), cur_key = INT64_MIN;
      continue;
    }
    /* Ack whole revisions only: rev cur_rev-1 is complete while paging; the
    ** head is complete once a page comes back short. */
    sqlite3_int64 upto = more ? cur_rev - 1 : head;
    st = cons_ack(db, "a", "c1", upto);
    if (st != OK) continue; /* next page reports it */
    if (!more) cur_rev = head > cur_rev ? head : cur_rev, cur_key = INT64_MIN;
    if (draining && !more) break;
    /* disturbances */
    rs = crs;
    int d = rnd(getenv("CONS_PERIOD") ? (unsigned)atoi(getenv("CONS_PERIOD")) : 200u);
    crs = rs;
    if (d == 0) maintain(db, "a", budget);
    else if (d == 1) { /* reopen: position must survive */
      sqlite3_close(db);
      db = cons_open(path);
      cs.reopens++;
      /* the mirror is in memory: a reopen loses it, so this consumer must
      ** reinitialize; a durable mirror would continue from _ct_cons.pos */
      cur_rev = reinit(db, &cs), cur_key = INT64_MIN;
    } else if (d == 2 && rnd(4) == 0) { reset_tracking(db, "a"); cs.resets++; }
  }
  sqlite3_int64 diff = q1(db, "select (select count(*) from (select * from main.a except select * from m.a)) + (select count(*) from (select * from m.a except select * from main.a))");
  sqlite3_int64 rows = q1(db, "select count(*) from main.a"), logrows = q1(db, "select count(*) from _ct_log_a");
  printf("consumer mech=%s seed=%u secs=%d budget=%lld: writer txns=%ld stmts=%ld failed=%ld | consumer pages=%ld applied=%ld reinits=%ld "
         "(expired=%ld incarnation=%ld reopen=%ld) resets=%ld maint_expirations=%ld | rows=%lld log_rows=%lld snapshot_checks=%ld SNAPSHOT_MISMATCHES=%ld MIRROR_DIFF=%lld\n",
         mech, seed, seconds, budget, w_txns, w_stmts, w_failed, cs.pages, cs.applied, cs.reinits, cs.expired, cs.incarnation, cs.reopens,
         cs.resets, expirations, rows, logrows, snap_checks, snap_mismatch, diff);
  sqlite3_close(db);
  rm_db(path);
  return diff || snap_mismatch ? 1 : 0;
}

/* Durable position across reopen without reinit: register, page, ack, close,
** reopen, continue from _ct_cons.pos; also check pruning and monotonicity. */
static int durable_position(const char *mech, const char *dir) {
  char *path = fmt("%s/cons-durable.db", dir);
  rm_db(path);
  sqlite3 *db = open_db(path);
  ntrk = 0;
  oracle_schema(db);
  install(db, mech, &otabs[0]);
  consumer_schema(db);
  sqlite3_int64 r0 = cons_register(db, "a", "c1", 1000);
  ex(db, "insert into a values(1,'u1',1,1,'s1',0),(2,'u2',2,2,'s2',0)");
  ex(db, "update a set v=1 where id=1");
  sqlite3_int64 head = q1(db, "select rev from _ct_st_a");
  cons_ack(db, "a", "c1", head);
  sqlite3_int64 log_after_ack = q1(db, "select count(*) from _ct_log_a");
  sqlite3_close(db);
  db = open_db(path);
  sqlite3_int64 pos = q1(db, "select pos from _ct_cons");
  ex(db, "delete from a where id=2");
  sqlite3_int64 r = q1(db, "select rev from _ct_log_a where id=2");
  printf("durable: registered at %lld, acked %lld, log rows after ack/prune=%lld; after reopen pos=%lld, next change rev=%lld (%s)\n", r0, head,
         log_after_ack, pos, r, r > pos ? "ok" : "FAIL");
  /* budget expiry with a stalled consumer */
  for (int i = 10; i < 40; i++) exf(db, "insert into a values(%d,'u%d',%d,%d,'s%d',0)", i, i, i, i, i);
  maintain(db, "a", 10);
  printf("durable: stalled consumer after budget=10 maintenance: expired=%lld, log rows=%lld, floor=%lld\n", q1(db, "select expired from _ct_cons"),
         q1(db, "select count(*) from _ct_log_a"), q1(db, "select floor from _ct_st_a"));
  int bad = r <= pos;
  sqlite3_close(db);
  rm_db(path);
  return bad;
}

int main(int argc, char **argv) {
  if (argc >= 7 && !strcmp(argv[1], "consumer")) {
    use_rec = !strcmp(argv[2], "rec");
    use_pre = !strcmp(argv[2], "pre") || !strcmp(argv[2], "pre2");
    return consumer_run(argv[2], (unsigned)atoi(argv[3]), atoi(argv[4]), atoll(argv[5]), argv[6]);
  }
  if (argc >= 4 && !strcmp(argv[1], "durable")) {
    use_rec = !strcmp(argv[2], "rec");
    use_pre = !strcmp(argv[2], "pre") || !strcmp(argv[2], "pre2");
    return durable_position(argv[2], argv[3]);
  }
  fprintf(stderr, "usage: consumer MECH SEED SECONDS BUDGET DIR | durable MECH DIR\n");
  return 2;
}
