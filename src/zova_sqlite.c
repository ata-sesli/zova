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
** statements, roll back and end reads (#837, #839, #841, #871), without the
** page module and the other helpers (decision O2).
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

/* Q1: the hard version pin. The S1-S4 inventory was taken from 3.55.0. */
#if SQLITE_VERSION_NUMBER != 3055000
#error "zova_sqlite.c is qualified for SQLite 3.55.0 only; see zova_sqlite_inventory.md (Q1-Q5)"
#endif

#ifndef ZOVA_STATEMENTS_ONLY

/* Q1: the qualified amalgamation's source ID. A modified amalgamation that
** keeps the version number has another source ID, and registration refuses
** it with SQLITE_MISMATCH. */
#define ZOVA_SQLITE_QUALIFIED_SOURCE_ID \
  "2026-12-07 14:18:39 c63252be05c68d554991a6c822b67595ea358916c16f2c27d1c611000e56a985"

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

/* Whether SQLite itself compares with `pColl`. */
static int zovaOwnCollation(const CollSeq *pColl){
  return pColl->xCmp==sqlite3BinaryCompare || pColl->xCmp==nocaseCollatingFunc || pColl->xCmp==rtrimCollFunc;
}

/* Shared syncs (#953): whether what `aOp` reads goes only to SQLite's own
** code. Sets `*piDb` to the one database it uses, or returns 0. */
static int zovaKeepsData(const VdbeOp *aOp, int nOp, int *piDb){
  int i, j;
  for(i=0; i<nOp; i++){
    const VdbeOp *pOp = &aOp[i];
    const CollSeq *pColl = 0;
    switch( pOp->p4type ){
      case P4_FUNCDEF: case P4_FUNCCTX: {
        const FuncDef *pFunc = pOp->p4type==P4_FUNCDEF ? pOp->p4.pFunc : pOp->p4.pCtx->pFunc;
        /* sqlite_log() hands its text to the application. */
        if( (pFunc->funcFlags & SQLITE_FUNC_BUILTIN)==0 || sqlite3StrICmp(pFunc->zName, "sqlite_log")==0 || sqlite3StrICmp(pFunc->zName, "load_extension")==0 ) return 0;
        break;
      }
      case P4_COLLSEQ: pColl = pOp->p4.pColl; break;
      case P4_KEYINFO: {
        const KeyInfo *pKey = pOp->p4.pKeyInfo;
        for(j=0; j<pKey->nAllField; j++){
          if( pKey->aColl[j] && !zovaOwnCollation(pKey->aColl[j]) ) return 0;
        }
        break;
      }
      default: break;
    }
    if( pColl && !zovaOwnCollation(pColl) ) return 0;
    switch( pOp->opcode ){
      case OP_Transaction:
        if( pOp->p2==0 || pOp->p1==1 || (*piDb>=0 && *piDb!=pOp->p1) ) return 0;
        *piDb = pOp->p1;
        break;
      case OP_VOpen: case OP_VBegin: case OP_VUpdate: case OP_VCreate: case OP_VDestroy:
      case OP_ParseSchema: case OP_SetCookie: case OP_Vacuum: case OP_Checkpoint: case OP_JournalMode:
        return 0;
      default: break;
    }
  }
  return 1;
}

/* Shared syncs (#953): the database that `pStmt` writes if it uses no other,
** its commits are synced, and nothing it reads can reach the application
** before it ends, unless an error says so; -1 if not. `xOwn` is the
** preupdate hook of Zova's change tracking. It looks at tracked tables only,
** whose triggers call functions of Zova's, which is a -1 too. */
int zova_keeps_to_itself(sqlite3_stmt *pStmt, void (*xOwn)(void)){
  Vdbe *p = (Vdbe*)pStmt;
  sqlite3 *db = p->db;
  const SubProgram *pSub;
  int iDb = -1;
  /* S2: Vdbe.expired, explain, nResColumn; the hooks of sqlite3. */
  if( p->expired || p->explain || p->nResColumn ) return -1;
  if( db->xUpdateCallback || db->mTrace ) return -1;
#ifdef SQLITE_ENABLE_PREUPDATE_HOOK
  if( db->xPreUpdateCallback && (void(*)(void))db->xPreUpdateCallback!=xOwn ) return -1;
#endif
#ifndef SQLITE_OMIT_PROGRESS_CALLBACK
  if( db->xProgress ) return -1;
#endif
  if( !zovaKeepsData(p->aOp, p->nOp, &iDb) ) return -1;
  /* The triggers' programs. The statement's own starts their
  ** transactions. */
  for(pSub=p->pProgram; pSub; pSub=pSub->pNext){
    if( !zovaKeepsData(pSub->aOp, pSub->nOp, &iDb) ) return -1;
  }
  if( iDb<0 || db->aDb[iDb].safety_level<PAGER_SYNCHRONOUS_FULL ) return -1;
  return iDb;
}

void zova_reset_schemas(sqlite3 *db);

/* Prepare `pStmt`, which is not running, again on the schemas as the
** connection has them now, bindings kept, as `sqlite3_step` does after a
** schema change (S4 item 18). SQLITE_BUSY while it runs. */
int zova_prepare_again(sqlite3_stmt *pStmt){
  Vdbe *p = (Vdbe*)pStmt;
  sqlite3 *db = p->db;
  int rc;
  sqlite3_mutex_enter(db->mutex);
  zova_reset_schemas(db);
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

/* The wal-index header that this connection took for its read of `zSchema`, if
** it reads the database file alone (read mark 0); otherwise 0. SQLite compares
** it with the shared one when a write starts. The caller may set it then, to a
** header that stands for the same pages (#955). S4 item 41. */
void *zova_unread_wal_header(sqlite3 *db, const char *zSchema){
  typedef char HeaderHas48Bytes[sizeof(WalIndexHdr)==48 ? 1 : -1];
  int i = sqlite3FindDbName(db, zSchema);
  /* S2: sqlite3.aDb, Db.pBt; Pager.pWal; Wal.readLock, hdr. */
  Btree *pBt = i>=0 ? db->aDb[i].pBt : 0;
  Wal *pWal = pBt ? sqlite3BtreePager(pBt)->pWal : 0;
  (void)sizeof(HeaderHas48Bytes);
  return pWal && pWal->readLock==0 ? &pWal->hdr : 0;
}

#endif /* ZOVA_STATEMENTS_ONLY: the browser package has the rest too. */

#ifdef SQLITE_ENABLE_RTREE
/* Close the blob handle that an r-tree of `db` opened after its rollback, S4
** item 31, under the condition that rtreeClose() has. */
static void endRtreeReads(sqlite3 *db){
  int i;
  for(i=0; i<db->nDb; i++){
    HashElem *k;
    /* S2: sqlite3.aDb, nDb; Schema.tblHash; struct Hash. */
    for(k=sqliteHashFirst(&db->aDb[i].pSchema->tblHash); k; k=sqliteHashNext(k)){
      Table *pTab = (Table*)sqliteHashData(k);
      VTable *pVtab = IsVirtual(pTab) ? sqlite3GetVTable(db, pTab) : 0;
      Rtree *p;
      /* geopoly has the same method. S2: struct VTable, Module, Rtree. */
      if( pVtab==0 || pVtab->pMod->pModule->xRollback!=rtreeRollback ) continue;
      p = (Rtree*)pVtab->pVtab;
      if( p->pNodeBlob && p->nCursor==0 && p->inWrTrans==0 ) nodeBlobReset(p);
    }
  }
}
#endif

/* How long the busy handler of `db` waits in all, in ms: 0 for none or for
** one of the caller's own. */
int zova_busy_timeout(sqlite3 *db){
  return db->busyTimeout; /* S2: sqlite3.busyTimeout */
}

/* Reads that nothing needs (#871): end the read transactions of `db`. It does
** nothing while a transaction is open or a statement is being stepped. An
** open statement or blob handle keeps the reads, and its end ends them.
**
** A statement that fails can leave them open: S4 item 31. It cannot fail,
** allocates nothing, and keeps the error of the call before it. */
void zova_end_reads(sqlite3 *db){
  int i;
  sqlite3_mutex_enter(db->mutex);
  /* S2: sqlite3.autoCommit, nVdbeActive, nVdbeExec. */
  if( db->autoCommit && db->nVdbeExec==0 ){
#ifdef SQLITE_ENABLE_RTREE
    if( db->nVdbeActive>0 ){
      /* Closing a blob handle sets the connection's error. Without pErr it
      ** sets only errCode. S2: sqlite3.errCode, errByteOffset, pErr. */
      sqlite3_value *pErr = db->pErr;
      int errCode = db->errCode;
      int errByteOffset = db->errByteOffset;
      db->pErr = 0;
      endRtreeReads(db);
      sqlite3ValueFree(db->pErr);
      db->pErr = pErr;
      db->errCode = errCode;
      db->errByteOffset = errByteOffset;
    }
#endif
    if( db->nVdbeActive==0 ){
      sqlite3BtreeEnterAll(db);
      for(i=0; i<db->nDb; i++){
        Btree *p = db->aDb[i].pBt;
        /* S1: sqlite3BtreeCommit, which writes nothing for a read. */
        if( p && sqlite3BtreeTxnState(p)==SQLITE_TXN_READ ) sqlite3BtreeCommit(p);
      }
      sqlite3BtreeLeaveAll(db);
    }
  }
  sqlite3_mutex_leave(db->mutex);
}

/* How deep the newest savepoint of that name lies: 1 for the outermost one, 0
** if none is open. Without a name, how many savepoints are open. */
int zova_savepoint_depth(sqlite3 *db, const char *zName){
  const Savepoint *p;
  int n = 0;
  sqlite3_mutex_enter(db->mutex);
  /* S2: sqlite3.pSavepoint; struct Savepoint. */
  for(p=db->pSavepoint; p && zName && sqlite3StrICmp(p->zName, zName); p=p->pNext){}
  for(; p; p=p->pNext) n++;
  sqlite3_mutex_leave(db->mutex);
  return n;
}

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

/* A write with rows to return makes all its changes in its first step, and
** gives its savepoint up at its first row: from then on nothing can undo it
** alone. S4 item 27. If it fails there or later, as without the memory for a
** row, `sqlite3VdbeHalt` can undo nothing and leave its rows, so everything
** has to go (S4 item 28). `returned` tells that the write came that far. Not
** if it fails because its rows are gone already: what was written since is not
** its own. */
int zova_is_writing(sqlite3 *db);
static void zovaUndoReturned(sqlite3 *db, int returned, int rc){
  int primary = rc & 0xff;
  if( !returned || primary==SQLITE_OK || primary==SQLITE_ROW || primary==SQLITE_DONE || primary==SQLITE_ABORT ) return;
  if( zova_is_writing(db) ) zovaRollbackAll(db);
}

/* `p`, a write with rows left to return, has lost what it wrote, so it must
** not end well: it fails at its next step (`zova_step`) or when it ends,
** without undoing what was written since (`OE_Fail`). S4 item 28. A statement
** that is no INSERT, UPDATE or DELETE has nothing to lose: some PRAGMAs return
** rows and count as writes. */
static void zovaWriteLost(Vdbe *p){
  if( p->eVdbeState!=VDBE_RUN_STATE || !p->pResultRow || p->readOnly || !p->changeCntOn || p->rc!=SQLITE_OK ) return;
  p->rc = SQLITE_ABORT_ROLLBACK;
  p->errorAction = OE_Fail;
  p->nChange = 0;
}

/* Everything was rolled back, and the caller did not ask for it: every write
** with rows left to return fails from now on (#841). */
void zova_writes_lost(sqlite3 *db){
  Vdbe *p;
  sqlite3_mutex_enter(db->mutex);
  for(p=db->pVdbe; p; p=p->pVNext) zovaWriteLost(p);
  sqlite3_mutex_leave(db->mutex);
}

/* A stopped write leaves out what it would still change without a cursor, and
** what would make SQLite run it again from its start: the check of a STRICT
** table's values, and the table that OP_Insert and OP_Delete hand to an update
** or pre-update hook, which is not freed with the program. */
static void zovaSkipChanges(VdbeOp *aOp, int nOp){
  int i;
  for(i=0; i<nOp; i++) switch( aOp[i].opcode ){
    case OP_VUpdate:
    case OP_SetCookie:
    case OP_Clear:
    case OP_ParseSchema:
    case OP_TypeCheck:
      aOp[i].opcode = OP_Noop;
      break;
    case OP_Insert:
    case OP_Delete:
      if( aOp[i].p4type!=P4_TABLE ) break;
      aOp[i].p4type = P4_NOTUSED;
      aOp[i].p4.pTab = 0;
  }
}

/* 1 if `pStmt` failed and kept what it had changed before, as OR FAIL and
** RAISE(FAIL) do (#860). 0 if its commit failed. Before the statement is reset
** or runs again. */
int zova_failed_keeping(sqlite3_stmt *pStmt){
  Vdbe *p = (Vdbe*)pStmt;
  /* S2: Vdbe.rc, errorAction; S4 item 28. */
  return (p->rc&0xff)==SQLITE_CONSTRAINT && p->rc!=SQLITE_CONSTRAINT_COMMITHOOK
      && p->errorAction==OE_Fail;
}

/* A commit was undone after `zSchema` had been published, and SQLite goes on
** reading it as it was then while any statement is open (#877). Every open
** cursor on it fails from now on: a blob handle has no step that Zova could
** refuse. It needs no memory. With SQLITE_ABORT the handle also gives its read
** back. S4 item 25. */
void zova_trip_reads(sqlite3 *db, const char *zSchema){
  int i;
  sqlite3_mutex_enter(db->mutex);
  i = sqlite3FindDbName(db, zSchema);
  if( i>=0 ) sqlite3BtreeTripAllCursors(db->aDb[i].pBt, SQLITE_ABORT, 0);
  sqlite3_mutex_leave(db->mutex);
}

/* 1 if `pStmt` may read or write `zSchema`, and also if SQLite prepares it
** again before it runs. S4 item 24. */
int zova_uses_schema(sqlite3_stmt *pStmt, const char *zSchema){
  Vdbe *p = (Vdbe*)pStmt;
  int i = sqlite3FindDbName(p->db, zSchema);
  /* S2: Vdbe.db, btreeMask, expired. */
  return i>=0 && (p->expired || DbMaskTest(p->btreeMask, i));
}

/* 1 if `pStmt`, which is being stepped, has an error of its own. SQLite sets
** that before it rolls back for the statement: for its error, for ON CONFLICT
** ROLLBACK and RAISE(ROLLBACK), and for a refused commit. S2: Vdbe.rc. */
int zova_has_failed(sqlite3_stmt *pStmt){
  return ((Vdbe*)pStmt)->rc!=SQLITE_OK;
}

/* A write went on after everything was rolled back under it (#883). What it
** then gave to an FTS5 table is in the table's memory: FTS5 was told of the
** rollback before, and SQLite does not tell it again. The next insert of this
** connection would save the terms of rows that are not there. S4 item 36. */
void zova_drop_index_terms(sqlite3 *db){
#ifdef SQLITE_ENABLE_FTS5
  int i;
  sqlite3_mutex_enter(db->mutex);
  sqlite3BtreeEnterAll(db);
  for(i=0; i<db->nDb; i++){
    HashElem *k;
    /* S2: sqlite3.aDb, nDb; Schema.tblHash; struct Hash, VTable, Module. */
    if( db->aDb[i].pSchema==0 ) continue;
    for(k=sqliteHashFirst(&db->aDb[i].pSchema->tblHash); k; k=sqliteHashNext(k)){
      Table *pTab = (Table*)sqliteHashData(k);
      VTable *pVtab = IsVirtual(pTab) ? sqlite3GetVTable(db, pTab) : 0;
      if( pVtab && pVtab->pMod->pModule->xRollback==fts5RollbackMethod ) fts5RollbackMethod(pVtab->pVtab);
    }
  }
  sqlite3BtreeLeaveAll(db);
  sqlite3_mutex_leave(db->mutex);
#else
  (void)db;
#endif
}

/* Everything was rolled back while a write waits for a function that it calls
** (#859). None of its rows may be saved then, also none that it would still
** write, so it is stopped: it fails where it next opens a table or uses a
** cursor, and with autocommit off it commits nothing where it does neither.
** What it could still change is left out: FTS5 would keep the terms of an
** updated row in memory until the next commit, and CREATE TABLE AS SELECT,
** CREATE INDEX and REINDEX change a page without a cursor, which has no
** transaction any more. The statement is prepared again before its next run.
** The caller owes the rollback, which switches autocommit on again, until the
** write has ended. S4 item 29. It needs no memory and cannot fail. */
void zova_stop_writes(sqlite3 *db){
  Vdbe *p;
  sqlite3_mutex_enter(db->mutex);
  for(p=db->pVdbe; p; p=p->pVNext){
    VdbeFrame *pFrame = p->pFrame;
    SubProgram *pProgram;
    if( p->eVdbeState!=VDBE_RUN_STATE || p->pResultRow || p->readOnly ) continue;
    p->expired = 1;
    /* In a trigger, `aOp` is the trigger's program. */
    while( pFrame && pFrame->pParent ) pFrame = pFrame->pParent;
    if( pFrame ) zovaSkipChanges(pFrame->aOp, pFrame->nOp);
    else zovaSkipChanges(p->aOp, p->nOp);
    for(pProgram=p->pProgram; pProgram; pProgram=pProgram->pNext) zovaSkipChanges(pProgram->aOp, pProgram->nOp);
  }
  db->autoCommit = 0;
  sqlite3_mutex_leave(db->mutex);
}

/* A write that waits for one of Zova's own functions gets a savepoint, if it
** has none, as `OP_Transaction` opens it. What the function writes then goes
** with the write when that fails. SQLite gives a write no savepoint if it
** changes a single row, and has it only in the files that the write itself
** changes; the function's own statement opens it in the others. The write has
** changed nothing yet: one that calls a function after its first change has a
** savepoint. S4 item 30. */
int zova_savepoint_writes(sqlite3 *db){
  Vdbe *p;
  int rc = SQLITE_OK;
  int i;
  sqlite3_mutex_enter(db->mutex);
  for(p=db->pVdbe; p && rc==SQLITE_OK; p=p->pVNext){
    if( p->eVdbeState!=VDBE_RUN_STATE || p->pResultRow || p->readOnly || p->iStatement ) continue;
    db->nStatement++;
    p->iStatement = db->nSavepoint + db->nStatement;
    p->usesStmtJournal = 1;
    p->nStmtDefCons = db->nDeferredCons;
    p->nStmtDefImmCons = db->nDeferredImmCons;
    rc = sqlite3VtabSavepoint(db, SAVEPOINT_BEGIN, p->iStatement-1);
    for(i=0; i<db->nDb && rc==SQLITE_OK; i++){
      Btree *pBt = db->aDb[i].pBt;
      if( pBt && sqlite3BtreeTxnState(pBt)==SQLITE_TXN_WRITE ) rc = sqlite3BtreeBeginStmt(pBt, p->iStatement);
    }
    if( rc!=SQLITE_OK ) sqlite3Error(db, rc);
  }
  sqlite3_mutex_leave(db->mutex);
  return rc;
}

/* 1 if something is written that is not saved yet: `sqlite3_txn_state` of all
** files, without its mutex, as `sqlite3_get_autocommit`. Every step asks. */
int zova_is_writing(sqlite3 *db){
  int i;
  /* S2: sqlite3.aDb, nDb; Db.pBt; Btree.inTrans. */
  for(i=0; i<db->nDb; i++){
    Btree *pBt = db->aDb[i].pBt;
    if( pBt && pBt->inTrans==TRANS_WRITE ) return 1;
  }
  return 0;
}

/* After a schema change that failed or was undone, SQLite 3.55.0 keeps the
** parsed schema, marked as out of date, while a running statement uses the
** database (S4 item 35). Until that statement ends, other statements fail on
** it (#924). Clear it now. A write that waits for a function finds out by
** `expired` before it uses a table again. Two do not look: an EXPLAIN of a
** write, which shows the names of tables, and an open blob handle for writing,
** which has no SQL. What they use stays until they end.
**
** Call it before anything that looks at the parsed schema: `zova_step`,
** `zova_prepare` and `zova_exec` do. */
void zova_reset_schemas(sqlite3 *db){
  Vdbe *p;
  yDbMask used;
  int i;
  sqlite3_mutex_enter(db->mutex);
  if( db->bPendingSchemaReset && db->nSchemaLock==0 && db->init.busy==0 && db->pParse==0 ){
    DbMaskZero(used);
    for(p=db->pVdbe; p; p=p->pVNext){
      if( p->eVdbeState==VDBE_RUN_STATE && !p->readOnly && (p->explain || p->zSql==0) ){
        DbMaskUnion(used, p->btreeMask);
      }
    }
    sqlite3BtreeEnterAll(db);
    db->bPendingSchemaReset = 0;
    for(i=0; i<db->nDb; i++){
      if( !DbHasProperty(db, i, DB_ResetWanted) ) continue;
      if( DbMaskTest(used, i) ){
        db->bPendingSchemaReset = 1;
      }else{
        sqlite3ExpireStmtsUsingSchema(db, i, 0);
        sqlite3SchemaClear(db->aDb[i].pSchema);
        db->mDbFlags &= ~DBFLAG_SchemaKnownOk;
      }
    }
    sqlite3BtreeLeaveAll(db);
  }
  sqlite3_mutex_leave(db->mutex);
}

/* After a statement failed: SQLite may have undone a schema change on disk but
** not in the parsed schema, and finds out by the cookie when it prepares the
** next statement, which then fails if the schema is in use (S4 item 35).
** Look at the cookies now. Only a database that is being read can have such a
** schema in use. */
static void zovaCheckCookies(sqlite3 *db){
  int i;
  sqlite3BtreeEnterAll(db);
  for(i=0; i<db->nDb; i++){
    Btree *pBt = db->aDb[i].pBt;
    u32 cookie;
    if( pBt==0 || !DbHasProperty(db, i, DB_SchemaLoaded) || sqlite3BtreeTxnState(pBt)==SQLITE_TXN_NONE ) continue;
    sqlite3BtreeGetMeta(pBt, BTREE_SCHEMA_VERSION, &cookie);
    if( (int)cookie==db->aDb[i].pSchema->schema_cookie ) continue;
    DbSetProperty(db, i, DB_ResetWanted);
    DbSetProperty(db, 1, DB_ResetWanted);
    db->mDbFlags &= ~DBFLAG_SchemaKnownOk;
    db->bPendingSchemaReset = 1;
  }
  sqlite3BtreeLeaveAll(db);
}

/* `sqlite3_prepare_v3`; with no `flags` it is `sqlite3_prepare_v2`. */
int zova_prepare(sqlite3 *db, const char *zSql, int nByte, unsigned int flags, sqlite3_stmt **ppStmt, const char **pzTail){
  zova_reset_schemas(db);
  return sqlite3_prepare_v3(db, zSql, nByte, flags, ppStmt, pzTail);
}

/* `sqlite3_step`, except that the texts of a row are UTF-8 when it returns
** (#912). In a UTF-16 database SQLite converts a text when it is read, which
** needs memory, and without memory there is no text: a reader cannot tell that
** from an empty one. Now the step fails there, as if memory had run out while
** SQLite made the row, and `sqlite3_step` ends the statement for it. S4 item
** 39. */
static int zovaStepRow(sqlite3_stmt *pStmt, int keep){
  Vdbe *p = (Vdbe*)pStmt;
  sqlite3 *db = p->db;
  int rc = sqlite3_step(pStmt);
  int i;
  /* S2: sqlite3.enc; Vdbe.pResultRow, nResColumn, rc; Mem.flags, enc. */
  if( rc!=SQLITE_ROW || ENC(db)==SQLITE_UTF8 || keep==3 ) return rc;
  sqlite3_mutex_enter(db->mutex);
  for(i=0; i<p->nResColumn; i++){
    Mem *pMem = &p->pResultRow[i];
    if( (pMem->flags & MEM_Str)==0 || pMem->enc==SQLITE_UTF8 || sqlite3_value_text(pMem) ) continue;
    p->rc = sqlite3ApiExit(db, SQLITE_NOMEM);
    rc = sqlite3_step(pStmt);
    break;
  }
  sqlite3_mutex_leave(db->mutex);
  return rc;
}

/* `zovaStepRow`, except that
**
** - a write that fails at its first row or later takes the whole transaction
**   with it (`zovaUndoReturned`, #841);
** - an open write fails once a failure has rolled back what it wrote. A
**   constraint (`ON CONFLICT ROLLBACK`) is not one: that rule is the caller's.
**
** Every statement that the application or a plugin runs, and every BEGIN,
** SAVEPOINT and COMMIT of Zova's own, comes through here or `zova_exec`. The
** few that call `sqlite3_step` or `sqlite3_exec` themselves, and those that
** SQLite's modules (FTS5, R-Tree) run inside a statement, only read, or end
** before anything else runs on the connection. Such a write's savepoint is the
** newest and closes first, whatever waits below it.
** `scripts/check-sqlite-internals.py` lists them, and fails for a new one.
**
** For tests, `keep` 1 leaves the first out, 2 the second, and 3 `zovaStepRow`. */
int zova_step(sqlite3_stmt *pStmt, int keep){
  Vdbe *p = (Vdbe*)pStmt;
  sqlite3 *db;
  int writing;
  int primary;
  int rc;
  if( p==0 || p->db==0 ) return sqlite3_step(pStmt);
  db = p->db;
  /* The next row of a query: nothing below concerns it. */
  if( p->eVdbeState==VDBE_RUN_STATE && p->readOnly && db->nVdbeWrite==0 ) return zovaStepRow(pStmt, keep);
  sqlite3_mutex_enter(db->mutex);
  /* `zovaWriteLost` set the code. Reading a column since then has cut it to
  ** SQLITE_ABORT, unless the connection has extended codes. */
  if( p->eVdbeState==VDBE_RUN_STATE && p->pResultRow && (p->rc&0xff)==SQLITE_ABORT ){
    int interrupted = sqlite3_is_interrupted(db);
    rc = sqlite3_reset(pStmt);
    /* As every statement that is stepped before the interrupt is over. */
    if( interrupted && rc!=SQLITE_OK ) rc = sqlite3_set_errmsg(db, SQLITE_INTERRUPT, 0)==SQLITE_OK ? SQLITE_INTERRUPT : SQLITE_NOMEM;
    sqlite3_mutex_leave(db->mutex);
    return rc;
  }
  zova_reset_schemas(db);
  writing = db->nVdbeWrite>0 && zova_is_writing(db);
  rc = zovaStepRow(pStmt, keep);
  /* S4 item 27: `cacheCtr` is 1 until the statement's first row. */
  if( keep!=1 ) zovaUndoReturned(db, p->changeCntOn && p->cacheCtr!=1 && p->eVdbeState!=VDBE_RUN_STATE, rc);
  primary = rc & 0xff;
  if( primary!=SQLITE_ROW && primary!=SQLITE_DONE ) zovaCheckCookies(db);
  if( writing && keep!=2 && primary!=SQLITE_ROW && primary!=SQLITE_DONE && primary!=SQLITE_CONSTRAINT
   && !zova_is_writing(db) ) zova_writes_lost(db);
  sqlite3_mutex_leave(db->mutex);
  return rc;
}

/* `sqlite3_reset`, with the first rule of `zova_step`: reading a column can
** run out of memory, and the reset reports it. */
int zova_reset(sqlite3_stmt *pStmt, int keep){
  Vdbe *p = (Vdbe*)pStmt;
  sqlite3 *db = p->db;
  int returned;
  int rc;
  sqlite3_mutex_enter(db->mutex);
  returned = p->changeCntOn && p->eVdbeState==VDBE_RUN_STATE && p->pResultRow;
  rc = sqlite3_reset(pStmt);
  if( keep!=1 ) zovaUndoReturned(db, returned, rc);
  sqlite3_mutex_leave(db->mutex);
  return rc;
}

/* Whether SQLite refused the last step as busy before the statement did
** anything. The statement has ended, and its reset would report that again
** (#688). So would the reset of a write whose commit was refused; only then
** the statement itself has no message, or one of its own. */
int zova_refused(sqlite3_stmt *pStmt){
  Vdbe *p = (Vdbe*)pStmt;
  return p->eVdbeState==VDBE_HALT_STATE && (p->rc&0xff)==SQLITE_BUSY && p->pc==0
      && p->zErrMsg && strcmp(p->zErrMsg, sqlite3ErrStr(p->rc))==0;
}

/* `sqlite3_exec` without a callback, each statement run by `zova_step`. The
** error message is the connection's. */
int zova_exec(sqlite3 *db, const char *zSql){
  int rc = SQLITE_OK;
  sqlite3_mutex_enter(sqlite3_db_mutex(db));
  while( rc==SQLITE_OK && zSql[0] ){
    sqlite3_stmt *pStmt = 0;
    rc = zova_prepare(db, zSql, -1, 0, &pStmt, &zSql);
    /* No statement: a comment or white space. */
    if( rc!=SQLITE_OK || pStmt==0 ) continue;
    while( zova_step(pStmt, 0)==SQLITE_ROW ){}
    rc = sqlite3_finalize(pStmt);
  }
  sqlite3_mutex_leave(sqlite3_db_mutex(db));
  return rc;
}

/* In the commit hook of a prepare (#881): if TEMP was written, run the first
** phase of its commit, which writes its file, and take it out of the commit
** that goes on. `*ppAside` is what `zova_temp_settle` needs, or 0. With an
** error nothing was taken, and the hook has to refuse the commit. S4 item 38. */
int zova_temp_aside(sqlite3 *db, void **ppAside){
  Btree *p = db->aDb[1].pBt;
  int rc;
  *ppAside = 0;
  if( p==0 || sqlite3BtreeTxnState(p)!=SQLITE_TXN_WRITE ) return SQLITE_OK;
  rc = sqlite3BtreeCommitPhaseOne(p, 0);
  if( rc!=SQLITE_OK ) return rc;
  *ppAside = p;
  db->aDb[1].pBt = 0;
  return SQLITE_OK;
}

/* After that commit, however it ended: give TEMP back, and commit it or roll it
** back. */
void zova_temp_settle(sqlite3 *db, void *pAside, int commit){
  Btree *p = (Btree*)pAside;
  sqlite3_mutex_enter(db->mutex);
  db->aDb[1].pBt = p;
  /* In place of the COMMIT that is over: the b-tree layer keeps TEMP open to
  ** read if another statement is. */
  db->nVdbeRead++;
  if( commit ){
    /* With `bCleanup`, SQLite goes on after an error too: the journal of TEMP
    ** is of no use to anyone else. */
    sqlite3BtreeCommitPhaseTwo(p, 1);
  }else{
    sqlite3BtreeRollback(p, SQLITE_OK, 0);
    sqlite3ExpirePreparedStatements(db, 0);
    sqlite3ResetAllSchemasOfConnection(db);
  }
  db->nVdbeRead--;
  sqlite3_mutex_leave(db->mutex);
}

#ifdef SQLITE_ENABLE_FTS5
/* FTS5 keeps the terms of new rows in memory and writes them to its tables
** when a savepoint opens, and some of them when one is released. If that
** failed, the terms of earlier rows were gone, although the transaction went
** on and could commit those rows (#869). So the terms are written in a
** savepoint of their own. If that fails, the tables go back to what they were,
** and the terms stay in memory, for the next savepoint or the commit. The
** caller gets the error, as before. S4 item 37. */
static int zovaFts5Flush(sqlite3_vtab *pVtab, int n, int release){
  Fts5FullTable *pTab = (Fts5FullTable*)pVtab;
  Fts5Storage *pStorage = pTab->pStorage;
  Fts5Index *pIndex = pStorage->pIndex;
  Fts5Config *pConfig = pTab->p.pConfig;
  sqlite3 *db = pConfig->db;
  int (*xMethod)(sqlite3_vtab*, int) = release ? fts5ReleaseMethod : fts5SavepointMethod;
  int iDb = sqlite3FindDbName(db, pConfig->zDb);
  Btree *pBt = iDb>=0 ? db->aDb[iDb].pBt : 0;
  int totals = pStorage->bTotalsValid;
  int nStatement = db->nStatement;
  int own;
  int rc;
  int rc2;
  /* Nothing to write, or a release that writes nothing. */
  if( pBt==0 || pConfig->pzErrmsg || pIndex->bInSync || sqlite3BtreeTxnState(pBt)!=SQLITE_TXN_WRITE
   || (pIndex->nPendingData==0 && pIndex->nContentlessDelete==0 && totals==0)
   || (release && n+1>=pTab->iSavepoint) ){
    return xMethod(pVtab, n);
  }
  /* Above every savepoint that is open, and below those that the statements
  ** of the flush open. */
  own = db->nSavepoint + db->nStatement;
  if( !release && own>n ) own = n;
  rc = sqlite3BtreeBeginStmt(pBt, own+1);
  if( rc==SQLITE_OK ){
    if( db->nSavepoint+db->nStatement<own+1 ) db->nStatement = own+1-db->nSavepoint;
    rc = xMethod(pVtab, n);
    /* A statement of the flush failed, and everything is rolled back. */
    if( db->aVTrans==0 ) return rc;
    db->nStatement = nStatement;
    if( rc==SQLITE_OK ) return sqlite3BtreeSavepoint(pBt, SAVEPOINT_RELEASE, own);
    fts5IndexCloseReader(pIndex);
    rc2 = sqlite3BtreeSavepoint(pBt, SAVEPOINT_ROLLBACK, own);
    if( rc2==SQLITE_OK ) rc2 = sqlite3BtreeSavepoint(pBt, SAVEPOINT_RELEASE, own);
    if( rc2!=SQLITE_OK ){
      /* The tables cannot go back: the transaction is lost. */
      sqlite3RollbackAll(db, SQLITE_ABORT_ROLLBACK);
      sqlite3CloseSavepoints(db);
      db->autoCommit = 1;
      return rc;
    }
    fts5StructureInvalidate(pIndex);
    pIndex->rc = SQLITE_OK;
    pIndex->flushRc = SQLITE_OK;
    pStorage->bTotalsValid = totals;
    /* The terms of the last row are complete, so the next row can have any
    ** rowid only after they are written. */
    pIndex->iWriteRowid = LARGEST_INT64;
    pIndex->bDelete = 0;
  }
  /* The terms are older than savepoint `n`, whose rollback keeps them. */
  if( pTab->iSavepoint>n ) pTab->iSavepoint = n;
  return rc;
}
static int zovaFts5Savepoint(sqlite3_vtab *pVtab, int n){ return zovaFts5Flush(pVtab, n, 0); }
static int zovaFts5Release(sqlite3_vtab *pVtab, int n){ return zovaFts5Flush(pVtab, n, 1); }
#endif

/* Every connection that runs the application's writes calls this once, before
** its first statement: FTS5's module, with the two functions above. It needs
** no memory. */
void zova_keep_index_terms(sqlite3 *db){
#ifdef SQLITE_ENABLE_FTS5
  static sqlite3_module module;
  sqlite3_mutex *pMain = sqlite3MutexAlloc(SQLITE_MUTEX_STATIC_MAIN);
  Module *pMod;
  sqlite3_mutex_enter(db->mutex);
  /* S2: sqlite3.aModule; struct Module. */
  pMod = (Module*)sqlite3HashFind(&db->aModule, "fts5");
  if( pMod ){
    sqlite3_mutex_enter(pMain);
    if( module.xCreate==0 ){
      module = *pMod->pModule;
      module.xSavepoint = zovaFts5Savepoint;
      module.xRelease = zovaFts5Release;
    }
    sqlite3_mutex_leave(pMain);
    pMod->pModule = &module;
  }
  sqlite3_mutex_leave(db->mutex);
#else
  (void)db;
#endif
}
