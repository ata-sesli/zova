/*
** Zova's SQLite translation unit (#357; notes/zova-2.0-replication-design.md
** F3 and F13, feasibility B4.1-B4.3).
**
** Every native build compiles THIS file instead of sqlite3.c, never both. It
** includes the unmodified bundled amalgamation, so SQLite's private
** (SQLITE_PRIVATE, static) functions are visible here, and adds one module:
** zova_page_apply, a write-only page module that a replication standby uses to
** apply source page images through SQLite's own pager and WAL writer. It also
** adds zova_page_read, which a source's bootstrap export uses to read page
** images at a read snapshot (#363).
**
** This file is the only Zova code allowed to use SQLite internals. Every
** internal it uses is listed in zova_sqlite_inventory.md (S1-S4), and a
** comment beside each use names the S4 item it relies on. Upgrading the
** bundled SQLite requires the qualification in that inventory (Q1-Q5)
** before the pin below moves.
**
** The browser package (bindings/wasm) compiles this file as well, with
** ZOVA_STATEMENTS_ONLY: the unmodified sqlite3.c and the functions that run
** statements and roll back (#837, #839, #841), without the page module and
** the other helpers (decision O2).
*/

#ifndef ZOVA_STATEMENTS_ONLY

/* Whenever a statement starts, SQLite sends SQLITE_FCNTL_TRACE to the file of
** each database the statement uses. The CWAL VFS learns from it which members
** a transaction reads (#546, src/cwal/cwal.zig `txn_read`). A documented
** build option, set here because every native build compiles this file. */
#ifndef SQLITE_USE_FCNTL_TRACE
#define SQLITE_USE_FCNTL_TRACE 1
#endif

#endif /* ZOVA_STATEMENTS_ONLY */

#include "sqlite3.c"

/* Q1: the hard version pin. The S1-S4 inventory was taken from 3.53.4. */
#if SQLITE_VERSION_NUMBER != 3053004
#error "zova_sqlite.c is qualified for SQLite 3.53.4 only; see zova_sqlite_inventory.md (Q1-Q5)"
#endif

#ifndef ZOVA_STATEMENTS_ONLY

/* Q1: the qualified amalgamation's source ID. A modified amalgamation that
** keeps the version number has another source ID, and registration refuses
** it with SQLITE_MISMATCH. */
#define ZOVA_SQLITE_QUALIFIED_SOURCE_ID \
  "2026-07-24 19:02:57 bf7c7f30031888f4e796e429ab3978879485813aaca6f641c7b33e4e09459bcc"

/*
** zova_page_apply: a write-only copy of SQLite's sqlite_dbpage module.
**
**   CREATE TABLE x(schema TEXT, pgno INTEGER, data BLOB)
**
** INSERT INTO temp.zova_page_apply(schema, pgno, data) writes `data`, a
** whole page image, as page `pgno` of attached database `schema`, inside the
** connection's current transaction. A NULL `data` truncates `schema` to
** `pgno - 1` pages at commit. Differences from sqlite_dbpage:
**   - write-only: every scan is empty, and UPDATE and DELETE are refused;
**   - a write transaction starts on the target b-tree only (dbpage starts one
**     on every attached database), so the write set is exactly the schemas
**     written (E2, H4);
**   - not eponymous: the table exists only in `temp`, created by
**     zova_page_apply_register. Creating it in any other schema is refused,
**     so nothing is ever written to a member's sqlite_schema;
**   - DIRECTONLY, so triggers and views cannot use it;
**   - refuses `temp`, unknown schemas, page 0, a wrong image size and the
**     pending-byte page;
**   - truncations are kept per database and applied in xSync against the
**     pager's page count (dbpage compares with the b-tree's cached count,
**     which is stale after writes past the end);
**   - no SQLITE_Defensive check: only the replication applier registers the
**     module, on a connection that runs no user SQL.
**
** After COMMIT the caller must reset the connection's cache
** (sqlite3_db_release_memory) before it reads a written schema through the
** b-tree, and must not read a target schema through the b-tree inside the
** apply transaction (S4 item 7), unless it says that the images of the
** schema are complete:
**
** INSERT INTO temp.zova_page_apply(schema) VALUES (...) applies the
** truncation of `schema` at once and gives the b-tree layer the new page
** count, so that SQL on `schema` may follow in the same transaction (#630,
** S4 item 21). No image of `schema` may come after it, and no savepoint may
** be older than it.
*/

typedef struct ZovaPageApplyTable {
  sqlite3_vtab base;
  sqlite3 *db;
  /* Pending truncation per database index: the new size, if aHasTrunc. */
  Pgno aTrunc[SQLITE_MAX_ATTACHED + 2];
  u8 aHasTrunc[SQLITE_MAX_ATTACHED + 2];
} ZovaPageApplyTable;

typedef struct ZovaPageApplyCursor {
  sqlite3_vtab_cursor base;
} ZovaPageApplyCursor;

static int zovaPageApplyInit(sqlite3 *db, sqlite3_vtab **ppVtab){
  ZovaPageApplyTable *pTab;
  int rc;
  /* S3: public virtual-table API. */
  sqlite3_vtab_config(db, SQLITE_VTAB_DIRECTONLY);
  rc = sqlite3_declare_vtab(db, "CREATE TABLE x(schema TEXT, pgno INTEGER, data BLOB)");
  if( rc!=SQLITE_OK ) return rc;
  pTab = sqlite3_malloc64(sizeof(*pTab));
  if( pTab==0 ) return SQLITE_NOMEM;
  memset(pTab, 0, sizeof(*pTab));
  pTab->db = db;
  *ppVtab = &pTab->base;
  return SQLITE_OK;
}

/* xCreate differs from xConnect, so the module is not eponymous (S3). It
** refuses every schema but temp. */
static int zovaPageApplyCreate(
  sqlite3 *db, void *pAux, int argc, const char *const *argv,
  sqlite3_vtab **ppVtab, char **pzErr
){
  (void)pAux;
  if( argc<2 || sqlite3_stricmp(argv[1], "temp")!=0 ){
    *pzErr = sqlite3_mprintf("zova_page_apply: only temp may hold the table");
    return SQLITE_ERROR;
  }
  return zovaPageApplyInit(db, ppVtab);
}

static int zovaPageApplyConnect(
  sqlite3 *db, void *pAux, int argc, const char *const *argv,
  sqlite3_vtab **ppVtab, char **pzErr
){
  (void)pAux; (void)argc; (void)argv; (void)pzErr;
  return zovaPageApplyInit(db, ppVtab);
}

static int zovaPageApplyDisconnect(sqlite3_vtab *pVtab){
  sqlite3_free(pVtab);
  return SQLITE_OK;
}

/* Write-only: every scan is empty. */
static int zovaPageApplyBestIndex(sqlite3_vtab *pVtab, sqlite3_index_info *pInfo){
  (void)pVtab;
  pInfo->estimatedCost = 1e99;
  pInfo->estimatedRows = 0;
  return SQLITE_OK;
}

static int zovaPageApplyOpen(sqlite3_vtab *pVtab, sqlite3_vtab_cursor **ppCursor){
  ZovaPageApplyCursor *pCsr;
  (void)pVtab;
  pCsr = sqlite3_malloc64(sizeof(*pCsr));
  if( pCsr==0 ) return SQLITE_NOMEM;
  memset(pCsr, 0, sizeof(*pCsr));
  *ppCursor = &pCsr->base;
  return SQLITE_OK;
}

static int zovaPageApplyClose(sqlite3_vtab_cursor *pCursor){
  sqlite3_free(pCursor);
  return SQLITE_OK;
}

static int zovaPageApplyFilter(
  sqlite3_vtab_cursor *pCursor, int idxNum, const char *idxStr,
  int argc, sqlite3_value **argv
){
  (void)pCursor; (void)idxNum; (void)idxStr; (void)argc; (void)argv;
  return SQLITE_OK;
}

static int zovaPageApplyNext(sqlite3_vtab_cursor *pCursor){
  (void)pCursor;
  return SQLITE_OK;
}

static int zovaPageApplyEof(sqlite3_vtab_cursor *pCursor){
  (void)pCursor;
  return 1;
}

static int zovaPageApplyColumn(sqlite3_vtab_cursor *pCursor, sqlite3_context *ctx, int i){
  (void)pCursor; (void)ctx; (void)i;
  return SQLITE_OK;
}

static int zovaPageApplyRowid(sqlite3_vtab_cursor *pCursor, sqlite_int64 *pRowid){
  (void)pCursor;
  *pRowid = 0;
  return SQLITE_OK;
}

static int zovaPageApplyFail(ZovaPageApplyTable *pTab, const char *zErr){
  sqlite3_free(pTab->base.zErrMsg);
  pTab->base.zErrMsg = sqlite3_mprintf("zova_page_apply: %s", zErr);
  return SQLITE_ERROR;
}

/* The images of database `iDb` are complete. The rows before decoded the pages
** again (zovaPageApplyUpdate), so what is left is the size: a page that the
** b-tree layer allocates from here on must not be cut in xSync. */
static int zovaPageApplyComplete(ZovaPageApplyTable *pTab, int iDb){
  Btree *pBt = pTab->db->aDb[iDb].pBt;
  Pager *pPager = sqlite3BtreePager(pBt);
  int nPage = 0;
  int rc = SQLITE_OK;
  if( sqlite3BtreeTxnState(pBt)!=SQLITE_TXN_WRITE ) return zovaPageApplyFail(pTab, "no images");
  sqlite3BtreeEnter(pBt);
  sqlite3PagerPagecount(pPager, &nPage);
  if( pTab->aHasTrunc[iDb] ){
    pTab->aHasTrunc[iDb] = 0;
    if( pTab->aTrunc[iDb]<(Pgno)nPage ){
      sqlite3PagerTruncateImage(pPager, pTab->aTrunc[iDb]);
      nPage = (int)pTab->aTrunc[iDb];
    }
  }
  /* S2: BtShared.pPage1, nPage. The header of page 1 has the count. */
  btreeSetNPage(pBt->pBt, pBt->pBt->pPage1);
  if( pBt->pBt->nPage!=(Pgno)nPage ) rc = SQLITE_CORRUPT;
  sqlite3BtreeLeave(pBt);
  return rc;
}

/* INSERT INTO temp.zova_page_apply(schema, pgno, data). argv[0] is the old
** rowid (NULL for an INSERT), argv[1] the new rowid, argv[2..4] the columns. */
static int zovaPageApplyUpdate(
  sqlite3_vtab *pVtab, int argc, sqlite3_value **argv, sqlite_int64 *pRowid
){
  ZovaPageApplyTable *pTab = (ZovaPageApplyTable *)pVtab;
  sqlite3 *db = pTab->db;
  const char *zSchema;
  sqlite3_int64 iPgno;
  Pgno pgno;
  int iDb, szPage, rc;
  Btree *pBt;
  Pager *pPager;
  DbPage *pDbPage = 0;

  (void)pRowid;
  if( argc==1 ) return zovaPageApplyFail(pTab, "cannot delete");
  if( sqlite3_value_type(argv[0])!=SQLITE_NULL ){
    return zovaPageApplyFail(pTab, "cannot update");
  }
  zSchema = (const char *)sqlite3_value_text(argv[2]);
  if( zSchema==0 ) return zovaPageApplyFail(pTab, "schema required");
  /* S1: sqlite3FindDbName. S2: sqlite3.aDb[].pBt. */
  iDb = sqlite3FindDbName(db, zSchema);
  if( iDb<0 ) return zovaPageApplyFail(pTab, "no such schema");
  if( iDb==1 ) return zovaPageApplyFail(pTab, "temp is not a member");
  if( iDb>=SQLITE_MAX_ATTACHED+2 ) return zovaPageApplyFail(pTab, "no such schema");
  pBt = db->aDb[iDb].pBt;
  if( pBt==0 ) return zovaPageApplyFail(pTab, "no b-tree");
  if( sqlite3_value_type(argv[3])==SQLITE_NULL && sqlite3_value_type(argv[4])==SQLITE_NULL ){
    return zovaPageApplyComplete(pTab, iDb);
  }
  if( sqlite3_value_type(argv[3])!=SQLITE_INTEGER ){
    return zovaPageApplyFail(pTab, "bad page number");
  }
  iPgno = sqlite3_value_int64(argv[3]);
  if( iPgno<1 || iPgno>0xfffffffe ) return zovaPageApplyFail(pTab, "bad page number");
  pgno = (Pgno)iPgno;
  szPage = sqlite3BtreeGetPageSize(pBt);

  if( sqlite3_value_type(argv[4])==SQLITE_NULL ){
    if( pgno<2 ) return zovaPageApplyFail(pTab, "cannot truncate below one page");
    /* The truncation runs in xSync, inside the write transaction that
    ** this begins (S4 items 1 and 8). */
    rc = sqlite3BtreeBeginTrans(pBt, 1, 0);
    if( rc==SQLITE_OK ){
      pTab->aTrunc[iDb] = pgno - 1;
      pTab->aHasTrunc[iDb] = 1;
    }
    return rc;
  }
  if( sqlite3_value_type(argv[4])!=SQLITE_BLOB || sqlite3_value_bytes(argv[4])!=szPage ){
    return zovaPageApplyFail(pTab, "bad page value");
  }
  /* S2: PENDING_BYTE_PAGE over Btree.pBt (BtShared.pageSize). */
  if( pgno==PENDING_BYTE_PAGE(pBt->pBt) ){
    return zovaPageApplyFail(pTab, "pending-byte page");
  }

  /* S4 item 8: a write transaction, and the WAL write lock, on this b-tree
  ** only. */
  rc = sqlite3BtreeBeginTrans(pBt, 1, 0);
  if( rc!=SQLITE_OK ) return rc;
  pPager = sqlite3BtreePager(pBt);
  /* S4 item 3: a page past the end grows the pager's dbSize. */
  rc = sqlite3PagerGet(pPager, pgno, &pDbPage, 0);
  if( rc==SQLITE_OK ){
    rc = sqlite3PagerWrite(pDbPage);
    if( rc==SQLITE_OK ){
      memcpy(sqlite3PagerGetData(pDbPage), sqlite3_value_blob(argv[4]), szPage);
      /* S1: decode it again if the b-tree layer had. */
      sqlite3BtreeEnter(pBt);
      pageReinit(pDbPage);
      sqlite3BtreeLeave(pBt);
    }
  }
  sqlite3PagerUnref(pDbPage);
  return rc;
}

static int zovaPageApplyBegin(sqlite3_vtab *pVtab){
  ZovaPageApplyTable *pTab = (ZovaPageApplyTable *)pVtab;
  memset(pTab->aHasTrunc, 0, sizeof(pTab->aHasTrunc));
  return SQLITE_OK;
}

/* S4 item 1: vdbeCommit calls xSync before it commits the b-trees, so the
** truncations set the size of each member's commit. */
static int zovaPageApplySync(sqlite3_vtab *pVtab){
  ZovaPageApplyTable *pTab = (ZovaPageApplyTable *)pVtab;
  int i;
  for(i=0; i<pTab->db->nDb && i<SQLITE_MAX_ATTACHED+2; i++){
    Btree *pBt;
    Pager *pPager;
    int nPage = 0;
    if( !pTab->aHasTrunc[i] ) continue;
    pTab->aHasTrunc[i] = 0;
    pBt = pTab->db->aDb[i].pBt;
    if( pBt==0 ) continue;
    pPager = sqlite3BtreePager(pBt);
    sqlite3BtreeEnter(pBt);
    sqlite3PagerPagecount(pPager, &nPage);
    if( pTab->aTrunc[i]<(Pgno)nPage ){
      sqlite3PagerTruncateImage(pPager, pTab->aTrunc[i]);
    }
    sqlite3BtreeLeave(pBt);
  }
  return SQLITE_OK;
}

/* S4 item 9: no xSavepoint; a rollback only clears the pending truncations. */
static int zovaPageApplyRollbackTo(sqlite3_vtab *pVtab, int iSavepoint){
  ZovaPageApplyTable *pTab = (ZovaPageApplyTable *)pVtab;
  (void)iSavepoint;
  memset(pTab->aHasTrunc, 0, sizeof(pTab->aHasTrunc));
  return SQLITE_OK;
}

static int zovaPageApplyRollback(sqlite3_vtab *pVtab){
  return zovaPageApplyRollbackTo(pVtab, 0);
}

static sqlite3_module zovaPageApplyModule = {
  2,                          /* iVersion */
  zovaPageApplyCreate,        /* xCreate */
  zovaPageApplyConnect,       /* xConnect */
  zovaPageApplyBestIndex,     /* xBestIndex */
  zovaPageApplyDisconnect,    /* xDisconnect */
  zovaPageApplyDisconnect,    /* xDestroy */
  zovaPageApplyOpen,          /* xOpen */
  zovaPageApplyClose,         /* xClose */
  zovaPageApplyFilter,        /* xFilter */
  zovaPageApplyNext,          /* xNext */
  zovaPageApplyEof,           /* xEof */
  zovaPageApplyColumn,        /* xColumn */
  zovaPageApplyRowid,         /* xRowid */
  zovaPageApplyUpdate,        /* xUpdate */
  zovaPageApplyBegin,         /* xBegin */
  zovaPageApplySync,          /* xSync */
  0,                          /* xCommit */
  zovaPageApplyRollback,      /* xRollback */
  0,                          /* xFindFunction */
  0,                          /* xRename */
  0,                          /* xSavepoint */
  0,                          /* xRelease */
  zovaPageApplyRollbackTo,    /* xRollbackTo */
  0,                          /* xShadowName */
  0                           /* xIntegrity */
};

/*
** zova_page_read: page `pgno` of attached database `zSchema`, as the
** connection's open transaction on that b-tree sees it, copied into `pOut`
** (`nOut` bytes, exactly the page size). A replication source's bootstrap
** export (#363) reads every member's pages this way inside the read snapshot
** of the cut it exports, so each image is the member exactly at that cut,
** WAL frames included.
**
** The pending-byte page holds no data and the pager refuses it; it reads as
** zeros. Returns SQLITE_MISUSE without an open transaction on the b-tree,
** SQLITE_RANGE for a page past the pager's page count or a wrong `nOut`,
** SQLITE_ERROR for `temp` or an unknown schema, and SQLITE_MISMATCH if the
** SQLite in this translation unit is not the qualified one (Q1).
*/
int zova_page_read(
  sqlite3 *db, const char *zSchema, unsigned int pgno, void *pOut, int nOut
){
  int iDb, rc, nPage;
  Btree *pBt;
  Pager *pPager;
  DbPage *pDbPage = 0;

  if( strcmp(sqlite3_sourceid(), ZOVA_SQLITE_QUALIFIED_SOURCE_ID)!=0 ){
    return SQLITE_MISMATCH;
  }
  if( db==0 || zSchema==0 || pOut==0 ) return SQLITE_MISUSE;
  sqlite3_mutex_enter(db->mutex);
  /* S1: sqlite3FindDbName. S2: sqlite3.aDb[].pBt. */
  iDb = sqlite3FindDbName(db, zSchema);
  if( iDb<0 || iDb==1 || iDb>=db->nDb || (pBt = db->aDb[iDb].pBt)==0 ){
    rc = SQLITE_ERROR;
  }else if( sqlite3BtreeTxnState(pBt)==SQLITE_TXN_NONE ){
    /* S1: sqlite3BtreeTxnState. Without a transaction the pager holds no
    ** snapshot (S4 item 10). */
    rc = SQLITE_MISUSE;
  }else if( nOut!=sqlite3BtreeGetPageSize(pBt) ){
    rc = SQLITE_RANGE;
  }else{
    pPager = sqlite3BtreePager(pBt);
    sqlite3PagerPagecount(pPager, &nPage);
    if( pgno<1 || pgno>(unsigned int)nPage ){
      rc = SQLITE_RANGE;
    }else if( pgno==PENDING_BYTE_PAGE(pBt->pBt) ){
      memset(pOut, 0, nOut);
      rc = SQLITE_OK;
    }else{
      /* S4 item 10: the page as of the transaction's snapshot. */
      rc = sqlite3PagerGet(pPager, (Pgno)pgno, &pDbPage, 0);
      if( rc==SQLITE_OK ) memcpy(pOut, sqlite3PagerGetData(pDbPage), nOut);
      sqlite3PagerUnref(pDbPage);
    }
  }
  sqlite3_mutex_leave(db->mutex);
  return rc;
}

/* Register zova_page_apply on `db` and create its only table,
** temp.zova_page_apply. Returns SQLITE_MISMATCH, and registers nothing, if
** the SQLite in this translation unit is not the qualified one (Q1). */
int zova_page_apply_register(sqlite3 *db){
  int rc;
  if( strcmp(sqlite3_sourceid(), ZOVA_SQLITE_QUALIFIED_SOURCE_ID)!=0 ){
    return SQLITE_MISMATCH;
  }
  rc = sqlite3_create_module_v2(db, "zova_page_apply", &zovaPageApplyModule, 0, 0);
  if( rc==SQLITE_OK ){
    rc = sqlite3_exec(db,
        "CREATE VIRTUAL TABLE temp.zova_page_apply USING zova_page_apply", 0, 0, 0);
  }
  return rc;
}

/*
** Change capture (#408): read-only views of the connection's parsed schema,
** cheap enough for every tracked statement. Every pointer is read under the
** connection mutex and nothing is kept: S2 Schema, Table and Trigger fields
** (S4 items 11-13).
*/

/* The schema cookies of `schema` and of temp as this connection has them
** parsed (S4 item 11). SQLITE_ERROR for an unknown schema. */
int zova_schema_cookies(sqlite3 *db, const char *zSchema, int *pMain, int *pTemp){
  int iDb;
  int rc = SQLITE_ERROR;
  sqlite3_mutex_enter(db->mutex);
  iDb = sqlite3FindDbName(db, zSchema);
  if( iDb>=0 && db->aDb[iDb].pSchema!=0 && db->aDb[1].pSchema!=0 ){
    *pMain = db->aDb[iDb].pSchema->schema_cookie;
    *pTemp = db->aDb[1].pSchema->schema_cookie;
    rc = SQLITE_OK;
  }
  sqlite3_mutex_leave(db->mutex);
  return rc;
}

/* A number that grows when a schema of the connection is cleared, which SQLite
** does when the database has a newer one (S4 item 11). A detached database is
** taken out of it. */
sqlite3_uint64 zova_schema_loads(sqlite3 *db){
  sqlite3_uint64 n = 0;
  int i;
  sqlite3_mutex_enter(db->mutex);
  for(i=0; i<db->nDb; i++){
    if( i!=1 && db->aDb[i].pSchema!=0 ) n += (u32)db->aDb[i].pSchema->iGeneration;
  }
  sqlite3_mutex_leave(db->mutex);
  return n;
}

/* Every statement is prepared again before it starts the next time: one that
** names a table without its database may mean another table now, and a PRAGMA
** may have its answer compiled in. One that runs now goes on. */
void zova_expire_statements(sqlite3 *db){
  sqlite3_mutex_enter(db->mutex);
  sqlite3ExpirePreparedStatements(db, 1);
  sqlite3_mutex_leave(db->mutex);
}

/* The name of the table trigger `zTrigger` of `zSchema` is on, or NULL if
** there is no such trigger or schema. The name is SQLite's own: it is valid
** until the connection's schema changes, so the caller copies it at once. */
const char *zova_trigger_table(sqlite3 *db, const char *zSchema, const char *zTrigger){
  int iDb;
  const char *zTable = 0;
  sqlite3_mutex_enter(db->mutex);
  iDb = sqlite3FindDbName(db, zSchema);
  if( iDb>=0 && db->aDb[iDb].pSchema!=0 ){
    Trigger *pTrig = sqlite3HashFind(&db->aDb[iDb].pSchema->trigHash, zTrigger);
    if( pTrig ) zTable = pTrig->table;
  }
  sqlite3_mutex_leave(db->mutex);
  return zTable;
}

/* Whether the `nCount` triggers of `zSchema.zTable` whose names start with
** `zPrefix` (ASCII case-insensitive) are all its triggers with that prefix
** and fire before every other trigger on the table, with no TEMP trigger on
** it (S4 items 12-13): 1 if so, 0 if not, -1 for an unknown table. */
int zova_triggers_first(sqlite3 *db, const char *zSchema, const char *zTable, const char *zPrefix, int nCount){
  int iDb;
  int rc = -1;
  sqlite3_mutex_enter(db->mutex);
  iDb = sqlite3FindDbName(db, zSchema);
  if( iDb>=0 && db->aDb[iDb].pSchema!=0 && db->aDb[1].pSchema!=0 ){
    Schema *pSchema = db->aDb[iDb].pSchema;
    Table *pTab = sqlite3HashFind(&pSchema->tblHash, zTable);
    if( pTab ){
      int nPrefix = (int)strlen(zPrefix);
      int nLead = 0, nAll = 0, bLead = 1;
      Trigger *pTrig;
      rc = 1;
      if( iDb!=1 ){
        HashElem *p;
        for(p=sqliteHashFirst(&db->aDb[1].pSchema->trigHash); p; p=sqliteHashNext(p)){
          pTrig = (Trigger*)sqliteHashData(p);
          if( pTrig->pTabSchema==pSchema && pTrig->table && !pTrig->bReturning
           && sqlite3StrICmp(pTrig->table, pTab->zName)==0 ){
            rc = 0;
          }
        }
      }
      for(pTrig=pTab->pTrigger; pTrig; pTrig=pTrig->pNext){
        if( sqlite3_strnicmp(pTrig->zName, zPrefix, nPrefix)==0 ){
          nAll++;
          if( bLead ) nLead++;
        }else{
          bLead = 0;
        }
      }
      if( nAll!=nCount || nLead!=nCount ) rc = 0;
    }
  }
  sqlite3_mutex_leave(db->mutex);
  return rc;
}

/* The key of table `zSchema.zTable` as the connection has it parsed (S4 item
** 14): 0 for the rowid (an INTEGER PRIMARY KEY, or no declared key), else
** the number of PRIMARY KEY columns, with their column indexes (as
** sqlite3_preupdate_old takes them) in `aiCol`. -1 for an unknown schema or
** a name that is not an ordinary table, -2 if the key has more than `nCol`
** columns. */
int zova_table_key(sqlite3 *db, const char *zSchema, const char *zTable, int *aiCol, int nCol){
  int iDb;
  int rc = -1;
  sqlite3_mutex_enter(db->mutex);
  iDb = sqlite3FindDbName(db, zSchema);
  if( iDb>=0 && db->aDb[iDb].pSchema!=0 ){
    Table *pTab = sqlite3HashFind(&db->aDb[iDb].pSchema->tblHash, zTable);
    if( pTab && IsOrdinaryTable(pTab) ){
      Index *pPk = 0;
      if( !HasRowid(pTab) ){
        pPk = sqlite3PrimaryKeyIndex(pTab);
      }else if( pTab->iPKey<0 ){
        Index *pIdx;
        for(pIdx=pTab->pIndex; pIdx; pIdx=pIdx->pNext){
          if( IsPrimaryKeyIndex(pIdx) ){ pPk = pIdx; break; }
        }
      }
      if( pPk==0 ){
        rc = 0;
      }else if( pPk->nKeyCol>nCol ){
        rc = -2;
      }else{
        int i;
        for(i=0; i<pPk->nKeyCol; i++) aiCol[i] = pPk->aiColumn[i];
        rc = pPk->nKeyCol;
      }
    }
  }
  sqlite3_mutex_leave(db->mutex);
  return rc;
}

/* Online index builds (#412): one token of the NUL-terminated SQL text `z`,
** as SQLite's own tokenizer reads it (sqlite3GetToken, S4 item 15). Returns
** the token's length in bytes, 0 at the terminating NUL, and its class in
** `*pClass`: 1 space or comment, 2 identifier or keyword (quoted
** identifiers included), 3 string literal, 4 number, 5 '(', 6 ')', 7 ',',
** 8 '.', 9 ';', 10 parameter, 11 illegal (an unterminated quote included),
** 12 any other token. */
int zova_sql_token(const char *z, int *pClass){
  int tokenType = TK_ILLEGAL;
  sqlite3_int64 n64 = sqlite3GetToken((const unsigned char*)z, &tokenType);
  int n;
  if( n64>0x7fffffff ){
    *pClass = 11;
    return 1;
  }
  n = (int)n64;
  switch( tokenType ){
    case TK_SPACE: case TK_COMMENT: *pClass = 1; break;
    case TK_ID: *pClass = 2; break;
    case TK_STRING: *pClass = 3; break;
    case TK_INTEGER: case TK_FLOAT: case TK_QNUMBER: *pClass = 4; break;
    case TK_LP: *pClass = 5; break;
    case TK_RP: *pClass = 6; break;
    case TK_COMMA: *pClass = 7; break;
    case TK_DOT: *pClass = 8; break;
    case TK_SEMI: *pClass = 9; break;
    case TK_VARIABLE: *pClass = 10; break;
    case TK_ILLEGAL: *pClass = 11; break;
    default:
      /* A keyword starts with an identifier character; operators do not. */
      *pClass = (n>0 && sqlite3IsIdChar((u8)z[0]) && !sqlite3Isdigit(z[0])) ? 2 : 12;
      break;
  }
  return n;
}

/* TEMP writes (#654): what the program of `pStmt` does, in `nOp` opcodes.
** Sets bits in `*pmDo`: 1 it writes TEMP, 2 it writes another database or
** SQLite cannot say (a virtual table), 4 it may read a database other than
** TEMP: directly, through a virtual table, or in a function that is not
** SQLite's own and may run statements (S4 items 16 and 17). */
static void zovaProgramFiles(const VdbeOp *aOp, int nOp, int *pmDo){
  int i;
  for(i=0; i<nOp; i++){
    const VdbeOp *pOp = &aOp[i];
    if( pOp->p4type==P4_FUNCDEF || pOp->p4type==P4_FUNCCTX ){
      const FuncDef *pFunc = pOp->p4type==P4_FUNCDEF ? pOp->p4.pFunc : pOp->p4.pCtx->pFunc;
      if( (pFunc->funcFlags & SQLITE_FUNC_BUILTIN)==0 ) *pmDo |= 4;
      continue;
    }
    switch( pOp->opcode ){
      case OP_Transaction:
        if( pOp->p1!=1 ) *pmDo |= pOp->p2 ? 2 : 4;
        else if( pOp->p2 ) *pmDo |= 1;
        break;
      case OP_VOpen: *pmDo |= 4; break;
      case OP_VBegin: case OP_VUpdate: case OP_VCreate: case OP_VDestroy: *pmDo |= 2; break;
      default: break;
    }
  }
}

/* TEMP writes (#654): 1 if `pStmt` writes TEMP, no other database, and may
** read another one; 0 if not; -1 if SQLite prepares it again before it runs,
** and what it does then is not known yet. */
int zova_temp_write_reads(sqlite3_stmt *pStmt){
  Vdbe *p = (Vdbe*)pStmt;
  const SubProgram *pSub;
  int mDo = 0;
  if( p->expired ) return -1;
  zovaProgramFiles(p->aOp, p->nOp, &mDo);
  if( (mDo & 3)!=1 ) return 0;
  /* The triggers' programs. The statement's own starts their
  ** transactions. */
  for(pSub=p->pProgram; pSub; pSub=pSub->pNext) zovaProgramFiles(pSub->aOp, pSub->nOp, &mDo);
  return mDo==5;
}

/* Prepare `pStmt`, which is not running, again on the schemas as the
** connection has them now, bindings kept, as `sqlite3_step` does after a
** schema change (S4 item 18). SQLITE_BUSY while it runs. */
int zova_prepare_again(sqlite3_stmt *pStmt){
  Vdbe *p = (Vdbe*)pStmt;
  sqlite3 *db = p->db;
  int rc;
  sqlite3_mutex_enter(db->mutex);
  rc = p->eVdbeState==VDBE_READY_STATE ? sqlite3Reprepare(p) : SQLITE_BUSY;
  sqlite3_mutex_leave(db->mutex);
  return rc;
}

/* Savepoints (#732): 1 if `RELEASE zName` would end the transaction, as
** OP_Savepoint decides it (S4 item 19): the savepoint is the outermost one
** and started the transaction. `zName` is the name without quotes; NULL
** takes the innermost savepoint. */
int zova_release_ends(sqlite3 *db, const char *zName){
  const Savepoint *p;
  int ends;
  sqlite3_mutex_enter(db->mutex);
  /* S2: sqlite3.pSavepoint, isTransactionSavepoint; struct Savepoint. */
  p = db->pSavepoint;
  if( zName ) while( p && sqlite3StrICmp(p->zName, zName) ) p = p->pNext;
  ends = p && p->pNext==0 && db->isTransactionSavepoint;
  sqlite3_mutex_leave(db->mutex);
  return ends;
}

/* 1 if a savepoint of that name is open (#837). */
int zova_has_savepoint(sqlite3 *db, const char *zName){
  const Savepoint *p;
  sqlite3_mutex_enter(db->mutex);
  /* S2: sqlite3.pSavepoint; struct Savepoint. */
  for(p=db->pSavepoint; p && sqlite3StrICmp(p->zName, zName); p=p->pNext){}
  sqlite3_mutex_leave(db->mutex);
  return p!=0;
}

/* Commit markers (#659): what sqlite3_changes64 and sqlite3_total_changes64
** return from now on, so that an update which the application did not make
** leaves its counts alone. */
void zova_set_changes(sqlite3 *db, sqlite3_int64 nChange, sqlite3_int64 nTotalChange){
  sqlite3_mutex_enter(db->mutex);
  /* S2: sqlite3.nChange, nTotalChange. */
  db->nChange = nChange;
  db->nTotalChange = nTotalChange;
  sqlite3_mutex_leave(db->mutex);
}

/* The schema cookie in page 1 of the attached database zDb as the connection
** has it now, with the open transaction's changes, or -1 if page 1 is not in
** memory (#546, S4 item 22). It takes no lock and reads no file, so the VFS
** may call it inside a request of the pager. */
sqlite3_int64 zova_schema_cookie(sqlite3 *db, const char *zDb){
  Btree *p = sqlite3DbNameToBtree(db, zDb);
  if( p==0 || p->pBt->pPage1==0 ) return -1;
  return (sqlite3_int64)get4byte(&p->pBt->pPage1->aData[36 + BTREE_SCHEMA_VERSION*4]);
}

/* Whether SQLite is loading a schema (#546, S4 item 23): a test check. */
int zova_loading_schema(sqlite3 *db){
  return db->init.busy;
}

#endif /* ZOVA_STATEMENTS_ONLY: the browser package has the rest too. */

/* Cleanup rollbacks (#837): roll back the open transaction, as ROLLBACK does,
** without a statement, so that neither an interrupt nor a failed allocation
** can stop it. SQLITE_OK if it did, SQLITE_ERROR if no transaction is open,
** and SQLITE_MISUSE, with nothing changed, while a statement of `db` is being
** stepped. The error of the call before it stays readable.
**
** A commit hook always gets SQLITE_ERROR: SQLite has set autoCommit by then.
** A rollback hook must not call this function. */
static void zovaRollbackAll(sqlite3 *db);
int zova_rollback(sqlite3 *db){
  int rc = SQLITE_OK;
  sqlite3_mutex_enter(db->mutex);
  /* S2: sqlite3.nVdbeExec, autoCommit. */
  if( db->nVdbeExec>0 ){
    rc = SQLITE_MISUSE;
  }else if( db->autoCommit ){
    rc = SQLITE_ERROR;
  }else{
    zovaRollbackAll(db);
  }
  sqlite3_mutex_leave(db->mutex);
  return rc;
}

/* What an OP_AutoCommit that rolls back does. */
static void zovaRollbackAll(sqlite3 *db){
  Vdbe self;
  /* S4 item 25: stand in for the ROLLBACK statement, which is running and
  ** counts as a reader. Without it, SQLite would end the read transaction
  ** of a single open query. S2: sqlite3.pVdbe, nVdbeActive, nVdbeRead;
  ** struct Vdbe, VDBE_RUN_STATE. */
  memset(&self, 0, sizeof(self));
  self.db = db;
  self.eVdbeState = VDBE_RUN_STATE;
  self.readOnly = 1;
  self.bIsReader = 1;
  self.pVNext = db->pVdbe;
  if( self.pVNext ) self.pVNext->ppVPrev = &self.pVNext;
  self.ppVPrev = &db->pVdbe;
  db->pVdbe = &self;
  db->nVdbeActive++;
  db->nVdbeRead++;
  db->nVdbeExec++;
  /* The same calls in the same order as OP_AutoCommit. The halt takes the
  ** statement out of the counts and ends the read transactions that no open
  ** query needs. It cannot be busy: nothing is left to commit. */
  sqlite3RollbackAll(db, SQLITE_ABORT_ROLLBACK);
  db->autoCommit = 1;
  sqlite3VdbeHalt(&self);
  sqlite3CloseSavepoints(db);
  db->nVdbeExec--;
  *self.ppVPrev = self.pVNext;
  if( self.pVNext ) self.pVNext->ppVPrev = self.ppVPrev;
  /* As at the end of an API call, but the connection's error stays. */
  sqlite3OomClear(db);
}

/* A write with rows left to return has made all its changes: a RETURNING
** statement does so in its first step, and later steps read a temporary
** table. S4 item 27. Its savepoint must not stay open while another write
** runs (#841). SQLite numbers these savepoints in the order in which they
** open, and closes a savepoint together with every later one, so an earlier
** write that ended first closed the later write's savepoint, and its number
** then belonged to other rows. So the statement gives its savepoint up. When
** that fails, the transaction goes, as at the end of a statement.
**
** From then on nothing can undo this statement alone. If it still fails, as
** without the memory for a row, the transaction has to go: without a statement
** journal, `sqlite3VdbeHalt` rolls everything back. Otherwise it would report
** the error and keep the rows (`late`, for a test). Before its next run the
** statement is prepared again, which gives it the journal back. */
static int zovaGiveUpSavepoint(Vdbe *p, int late){
  sqlite3 *db = p->db;
  int rc = SQLITE_OK;
  if( db->nStatement>0 && p->iStatement==db->nSavepoint+db->nStatement ){
    rc = sqlite3VdbeCloseStatement(p, SAVEPOINT_RELEASE);
    if( rc!=SQLITE_OK ){
      sqlite3RollbackAll(db, SQLITE_ABORT_ROLLBACK);
      sqlite3CloseSavepoints(db);
      db->autoCommit = 1;
      sqlite3Error(db, rc);
    }
  }
  /* Else the transaction it was counted in has ended, or it had none. */
  p->iStatement = 0;
  if( p->usesStmtJournal && late!=2 ){
    p->usesStmtJournal = 0;
    if( p->expired==0 ) p->expired = 2;
  }
  return rc;
}

/* Every write with rows left to return gives its savepoint up. */
static int zovaGiveUpSavepoints(sqlite3 *db, int late){
  Vdbe *p;
  int rc = SQLITE_OK;
  for(p=db->pVdbe; p && rc==SQLITE_OK; p=p->pVNext){
    if( p->eVdbeState==VDBE_RUN_STATE && p->pResultRow && !p->readOnly ) rc = zovaGiveUpSavepoint(p, late);
  }
  return rc;
}

/* Whether a write waits inside its first step for a function that it calls. */
static int zovaWriteCalls(Vdbe *self){
  Vdbe *p;
  for(p=self->db->pVdbe; p; p=p->pVNext){
    if( p!=self && p->eVdbeState==VDBE_RUN_STATE && !p->pResultRow && !p->readOnly ) return 1;
  }
  return 0;
}

/* `p`, a write with rows left to return, has lost what it wrote. SQLite would
** let it return its rows and end well. Instead it fails at its next step
** (`zova_step`) or when it ends, without undoing what was written since
** (`OE_Fail`). S4 item 28. A statement that is no INSERT, UPDATE or DELETE has
** nothing to lose: some PRAGMAs return rows and count as writes. */
static void zovaWriteLost(Vdbe *p){
  if( p->eVdbeState!=VDBE_RUN_STATE || !p->pResultRow || p->readOnly || !p->changeCntOn || p->rc!=SQLITE_OK ) return;
  p->rc = SQLITE_ABORT_ROLLBACK;
  p->errorAction = OE_Fail;
  p->nChange = 0;
}

/* After a call on `db` that returned `rc`, with a write transaction open before
** it (`writing`): if the failure rolled everything back, every write with rows
** left to return is lost. A constraint (`ON CONFLICT ROLLBACK`) keeps SQLite's
** rule. */
void zova_writes_lost(sqlite3 *db, int writing, int rc){
  Vdbe *p;
  int primary = rc & 0xff;
  if( !writing || primary==SQLITE_OK || primary==SQLITE_ROW || primary==SQLITE_DONE || primary==SQLITE_CONSTRAINT ) return;
  sqlite3_mutex_enter(db->mutex);
  if( sqlite3_txn_state(db, 0)!=SQLITE_TXN_WRITE ){
    for(p=db->pVdbe; p; p=p->pVNext) zovaWriteLost(p);
  }
  sqlite3_mutex_leave(db->mutex);
}

/* The list of statements is in the order in which they were prepared. A write
** that starts beside another one moves to its front, so that the open writes
** before a statement in the list are those that started after it. */
static void zovaStartsLast(Vdbe *p){
  sqlite3 *db = p->db;
  if( db->pVdbe==p ) return;
  *p->ppVPrev = p->pVNext;
  if( p->pVNext ) p->pVNext->ppVPrev = p->ppVPrev;
  p->pVNext = db->pVdbe;
  p->pVNext->ppVPrev = &p->pVNext;
  p->ppVPrev = &db->pVdbe;
  db->pVdbe = p;
}

/* A statement inside `zova_step`, and the one whose SQL function runs it. */
typedef struct ZovaStep ZovaStep;
struct ZovaStep {
  Vdbe *p;
  ZovaStep *pOuter;
  /* It is a write in its first step, the only one that changes anything. */
  u8 starts;
  /* It started in autocommit mode, with no other statement that reads or
  ** writes: everything in the transaction was written since. */
  u8 alone;
  /* One of its functions began a transaction, and it is not over. */
  u8 began;
  /* `zovaSavepoints` gave it a savepoint that SQLite did not provide for. */
  u8 given;
};
#if defined(_MSC_VER) && !defined(__clang__)
static __declspec(thread) ZovaStep *zovaSteps = 0;
#else
static __thread ZovaStep *zovaSteps = 0;
#endif

/* Whether a write that waits for its function needs a savepoint for what the
** function writes. One that is `alone` does not (`zovaWriteFailed`). */
static int zovaNeedsSavepoint(const ZovaStep *pStep, const sqlite3 *db){
  Vdbe *p = pStep->p;
  return p->db==db && pStep->starts && !pStep->alone && p->eVdbeState==VDBE_RUN_STATE;
}

/* A write is about to start inside `pStep`, by an SQL function. If a write that
** waits fails, everything that its functions wrote must go with it, in every
** file (#844, #857). SQLite gives a write no savepoint if it changes a single
** row, and has the savepoint only in the files that the write itself changes.
** So every write that waits gets one here if it has none, the outermost first,
** as `OP_Transaction` does it. It has changed nothing yet: SQLite gives a
** savepoint to every write that can fail after its first change, and one that
** calls a function can. */
static int zovaSavepoints(ZovaStep *pStep, sqlite3 *db){
  Vdbe *p;
  int rc;
  int i;
  if( pStep==0 ) return SQLITE_OK;
  rc = zovaSavepoints(pStep->pOuter, db);
  if( rc!=SQLITE_OK || !zovaNeedsSavepoint(pStep, db) ) return rc;
  p = pStep->p;
  if( p->iStatement!=0 ) return SQLITE_OK;
  db->nStatement++;
  p->iStatement = db->nSavepoint + db->nStatement;
  pStep->given = !p->usesStmtJournal;
  p->usesStmtJournal = 1;
  p->nStmtDefCons = db->nDeferredCons;
  p->nStmtDefImmCons = db->nDeferredImmCons;
  rc = sqlite3VtabSavepoint(db, SAVEPOINT_BEGIN, p->iStatement-1);
  for(i=0; i<db->nDb && rc==SQLITE_OK; i++){
    Btree *pBt = db->aDb[i].pBt;
    if( pBt && sqlite3BtreeTxnState(pBt)==SQLITE_TXN_WRITE ) rc = sqlite3BtreeBeginStmt(pBt, p->iStatement);
  }
  if( rc!=SQLITE_OK ) sqlite3Error(db, rc);
  return rc;
}

/* `sqlite3_step` for the first step of a write inside another one. With a
** savepoint of its own, `OP_Transaction` opens the savepoints of the writes
** that wait in every file that this one changes, before it changes it.
** SQLite's own loop would forget that when it prepares the statement again. */
static int zovaStepInside(Vdbe *p){
  sqlite3 *db = p->db;
  int uses = p->usesStmtJournal;
  int nRetry = 0;
  int rc;
  while( 1 ){
    int savedPc;
    p->usesStmtJournal = 1;
    rc = sqlite3Step(p);
    if( rc!=SQLITE_SCHEMA || nRetry++>=SQLITE_MAX_SCHEMA_RETRY ) break;
    savedPc = p->pc;
    rc = sqlite3Reprepare(p);
    if( rc!=SQLITE_OK ){
      const char *zErr = (const char*)sqlite3_value_text(db->pErr);
      sqlite3DbFree(db, p->zErrMsg);
      if( !db->mallocFailed ){
        p->zErrMsg = sqlite3DbStrDup(db, zErr);
        p->rc = rc = sqlite3ApiExit(db, rc);
      }else{
        p->zErrMsg = 0;
        p->rc = rc = SQLITE_NOMEM_BKPT;
      }
      break;
    }
    uses = p->usesStmtJournal;
    sqlite3_reset((sqlite3_stmt*)p);
    if( savedPc>=0 ) p->minWriteFileFormat = 254;
  }
  /* Its next run may be by itself. */
  if( p->eVdbeState!=VDBE_RUN_STATE ) p->usesStmtJournal = uses;
  return rc;
}

/* The write of `pStep` failed in its first step. What its functions wrote goes
** with its own changes (#844).
**
** SQLite has undone its savepoint, if it has one. If it started `alone` it has
** none: SQLite counts on rolling the whole transaction back, but does so only
** when no other write is open and the transaction is still the write's own. So
** this does it. The writes that its functions left open are lost.
**
** If a function began a transaction, that goes as well, with every write that
** is open: what the caller does next would otherwise run in it unnoticed.
** Returns 1 then.
**
** OR FAIL keeps what is written, and OR ROLLBACK keeps SQLite's rule. */
static int zovaWriteFailed(ZovaStep *pStep, int keep){
  Vdbe *p = pStep->p;
  sqlite3 *db = p->db;
  Vdbe *pOpen;
  int primary = p->rc & 0xff;
  int special = primary==SQLITE_NOMEM || primary==SQLITE_IOERR || primary==SQLITE_INTERRUPT || primary==SQLITE_FULL;
  if( p->eVdbeState!=VDBE_HALT_STATE || primary==SQLITE_OK ) return 0;
  if( !special && p->errorAction!=OE_Abort ) return 0;
  if( pStep->began && keep!=6 ){
    if( !db->autoCommit ) zovaRollbackAll(db);
    for(pOpen=db->pVdbe; pOpen; pOpen=pOpen->pVNext) zovaWriteLost(pOpen);
    return 1;
  }
  if( db->nVdbeWrite==0 ) return 0;
  if( pStep->alone && db->autoCommit ){
    zovaRollbackAll(db);
  }else if( (pStep->alone || !p->usesStmtJournal) && sqlite3_txn_state(db, 0)==SQLITE_TXN_WRITE ){
    return 0;
  }
  for(pOpen=db->pVdbe; pOpen && pOpen!=p; pOpen=pOpen->pVNext) zovaWriteLost(pOpen);
  return 0;
}

/* `sqlite3_step`, except that
**
** - an open write gives its savepoint up before another write starts, when a
**   transaction starts, or at its first row when it runs inside another write
**   (#841);
** - an open write fails once a failure has rolled back what it wrote
**   (`zova_writes_lost`);
** - a write that fails takes everything with it that its SQL functions wrote
**   (#844, #857: `zovaSavepoints`, `zovaWriteFailed`). `*pBegan`, unless null,
**   is 1 if that includes a transaction that a function began, and 2 if such a
**   transaction goes on;
** - a BEGIN keeps the number of open statement savepoints (#839). SQLite sets
**   it to 0 there, also while a statement in autocommit mode has one open.
**   That statement's savepoint would then stay behind, and a later statement
**   of the transaction would take it for its own: undoing that statement would
**   undo everything written since the first one.
**
** Every statement that the application or a plugin runs, and every BEGIN,
** SAVEPOINT and COMMIT of Zova's own, comes through here or `zova_exec`. The
** few that call `sqlite3_step` or `sqlite3_exec` themselves, and those that
** SQLite's modules (FTS5, R-Tree) run inside a statement, only read, or end
** before anything else runs on the connection. Such a write's savepoint is the
** newest and closes first, whatever waits below it.
** `scripts/check-sqlite-internals.py` lists them, and fails for a new one.
**
** For tests, `keep` 1 leaves the first out, 2 lets a write that gave its
** savepoint up fail and keep its rows, 3 leaves the second out, and 4 the
** third. 5 leaves only its savepoints out, and 6 keeps the transaction that a
** function began. */
int zova_step(sqlite3_stmt *pStmt, int keep, int *pBegan){
  Vdbe *p = (Vdbe*)pStmt;
  sqlite3 *db;
  int nStatement;
  int autoCommit;
  int writing;
  int inside = 0;
  ZovaStep step;
  ZovaStep *pStep;
  int rc = SQLITE_OK;
  int i;
  if( pBegan ) *pBegan = 0;
  if( p==0 || p->db==0 ) return sqlite3_step(pStmt);
  db = p->db;
  sqlite3_mutex_enter(db->mutex);
  if( p->eVdbeState==VDBE_RUN_STATE && p->pResultRow && p->rc==SQLITE_ABORT_ROLLBACK ){
    int interrupted = sqlite3_is_interrupted(db);
    rc = sqlite3_reset(pStmt);
    /* As every statement that is stepped before the interrupt is over. */
    if( interrupted && rc!=SQLITE_OK ) rc = sqlite3_set_errmsg(db, SQLITE_INTERRUPT, 0)==SQLITE_OK ? SQLITE_INTERRUPT : SQLITE_NOMEM;
    sqlite3_mutex_leave(db->mutex);
    return rc;
  }
  /* S4 item 27: a statement that has returned a row has a result row until
  ** it ends, and one inside its first step has none. */
  step.p = p;
  step.pOuter = zovaSteps;
  step.starts = !p->readOnly && p->eVdbeState!=VDBE_RUN_STATE;
  step.began = 0;
  step.given = 0;
  if( step.starts && db->nVdbeWrite>0 ){
    if( keep!=1 ) rc = zovaGiveUpSavepoints(db, keep);
    zovaStartsLast(p);
    if( rc==SQLITE_OK && keep!=4 && keep!=5 ){
      for(pStep=zovaSteps; pStep; pStep=pStep->pOuter) inside |= zovaNeedsSavepoint(pStep, db);
      if( inside ) rc = zovaSavepoints(zovaSteps, db);
    }
  }
  /* S2: sqlite3.nStatement, autoCommit; Vdbe.aOp, nOp. S4 item 26: only the
  ** statement's own OP_AutoCommit decides. A function that this statement
  ** calls can start a transaction as well, by a step of its own. */
  autoCommit = db->autoCommit;
  nStatement = db->nStatement;
  writing = db->nVdbeWrite>0 && sqlite3_txn_state(db, 0)==SQLITE_TXN_WRITE;
  /* S4 item 29: when OP_Transaction gives a statement a savepoint. */
  step.alone = autoCommit && db->nVdbeRead==0;
  if( rc==SQLITE_OK ){
    zovaSteps = &step;
    rc = inside ? zovaStepInside(p) : sqlite3_step(pStmt);
    zovaSteps = step.pOuter;
    if( pBegan && step.began ) *pBegan = 2;
    if( step.starts && keep!=4 && rc!=SQLITE_ROW && rc!=SQLITE_DONE && zovaWriteFailed(&step, keep) && pBegan ) *pBegan = 1;
    if( step.given && p->eVdbeState!=VDBE_RUN_STATE ) p->usesStmtJournal = 0;
    if( keep!=1 && rc==SQLITE_ROW && p->iStatement && db->nVdbeExec>0 && zovaWriteCalls(p) ){
      int rc2 = zovaGiveUpSavepoint(p, keep);
      if( rc2!=SQLITE_OK ) rc = rc2;
    }
  }
  /* The writes that wait for the function that ran this one learn that it began
  ** a transaction, or rolled one back. After that, everything in the
  ** transaction was written since they started. */
  if( autoCommit!=db->autoCommit && rc==SQLITE_DONE ){
    for(pStep=zovaSteps; pStep; pStep=pStep->pOuter){
      if( pStep->p->db!=db ) continue;
      pStep->began = autoCommit;
      if( !autoCommit ) pStep->alone = 1;
    }
  }
  if( autoCommit && !db->autoCommit && db->nVdbeWrite>0 ){
    for(i=0; i<p->nOp; i++){
      if( p->aOp[i].opcode!=OP_AutoCommit ) continue;
      if( p->aOp[i].p1==0 ){
        db->nStatement = nStatement;
        if( keep!=1 && rc==SQLITE_DONE ){
          int rc2 = zovaGiveUpSavepoints(db, keep);
          if( rc2!=SQLITE_OK ) rc = rc2;
        }
      }
      break;
    }
  }
  if( keep!=3 ) zova_writes_lost(db, writing, rc);
  sqlite3_mutex_leave(db->mutex);
  return rc;
}

/* `sqlite3_exec` without a callback, each statement run by `zova_step`. The
** error message is the connection's. */
int zova_exec(sqlite3 *db, const char *zSql, int keep){
  int rc = SQLITE_OK;
  sqlite3_mutex_enter(sqlite3_db_mutex(db));
  while( rc==SQLITE_OK && zSql[0] ){
    sqlite3_stmt *pStmt = 0;
    rc = sqlite3_prepare_v2(db, zSql, -1, &pStmt, &zSql);
    /* No statement: a comment or white space. */
    if( rc!=SQLITE_OK || pStmt==0 ) continue;
    while( zova_step(pStmt, keep, 0)==SQLITE_ROW ){}
    rc = sqlite3_finalize(pStmt);
  }
  sqlite3_mutex_leave(sqlite3_db_mutex(db));
  return rc;
}
