/* Standalone reproduction: with SQLITE_CONFIG_STMTJRNL_SPILL above 128 KiB,
** a valid statement whose statement journal spills to a temporary file fails
** with SQLITE_FULL (unix VFS, WAL mode, explicit transaction). Stock SQLite
** only; no Zova code. See notes/zova-2.0-stmt-journal-spill.md.
**
**   cc -O1 -I<sqlite> sqlite_stmtjrnl_spill_repro.c <sqlite>/sqlite3.c -lm -lpthread
**   ./a.out /tmp/repro.db 65536    # UPDATE succeeds
**   ./a.out /tmp/repro.db 196608   # UPDATE fails: rc=13 database or disk is full
**
** Built with -DSQLITE_DEBUG, the second run stops at the assertion
** nBuf==(nBuf&0x1ffff) in seekAndWriteFd, called from memjrnlCreateFile.
*/
#include <stdio.h>
#include <stdlib.h>
#include "sqlite3.h"

static int run(sqlite3 *db, const char *sql) {
  char *err = 0;
  int rc = sqlite3_exec(db, sql, 0, 0, &err);
  if (rc != SQLITE_OK) printf("rc=%d (%s) for: %s\n", rc, err, sql);
  sqlite3_free(err);
  return rc;
}

int main(int argc, char **argv) {
  sqlite3 *db;
  int rc;
  if (argc != 3) {
    fprintf(stderr, "usage: %s <db> <spill-bytes>\n", argv[0]);
    return 2;
  }
  if (sqlite3_config(SQLITE_CONFIG_STMTJRNL_SPILL, atoi(argv[2])) != SQLITE_OK) return 2;
  remove(argv[1]);
  if (sqlite3_open(argv[1], &db) != SQLITE_OK) return 2;
  if (run(db, "pragma journal_mode=wal;"
              "create table t(id integer primary key, u integer unique, pad blob);"
              "with recursive n(i) as (select 1 union all select i+1 from n where i<100000)"
              " insert into t select i, i, randomblob(200) from n;")) return 1;
  if (run(db, "begin; insert into t values (0, 0, x'00');")) return 1;
  rc = run(db, "update t set pad = randomblob(200), u = u + 1000000 where id > 0");
  printf("update rc=%d autocommit=%d\n", rc, sqlite3_get_autocommit(db));
  run(db, "commit");
  sqlite3_close(db);
  return rc == SQLITE_OK ? 0 : 1;
}
