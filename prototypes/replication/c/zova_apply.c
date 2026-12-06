/*
** Replication prototype (notes/zova-2.0-replication-design.md, F3 approach b):
** the wrapper translation unit. It includes the unmodified bundled
** amalgamation, so SQLite's SQLITE_PRIVATE (static) functions are visible,
** and adds one private, write-only virtual table that writes whole page
** images into one attached database through the pager.
**
** Compile THIS file instead of sqlite3.c (never both). Nothing in
** vendor/sqlite3.53.4 is modified.
**
** Differences from sqlite_dbpage (which this follows):
**   - write-only: no scan, no rowid, no delete or update;
**   - a write transaction starts on the target b-tree only (dbpage starts
**     one on every attached database);
**   - refuses TEMP, unknown schemas, wrong sizes and the pending-byte page;
**   - DIRECTONLY: not usable from triggers or views;
**   - truncations are kept per database and applied in xSync, compared with
**     the pager's page count (dbpage compares with the b-tree's cached count,
**     which is stale after page writes beyond the end);
**   - optional pageReinit of each written page (ZOVA_APPLY_REINIT).
**
** Registration shapes measured by E2:
**   "zova_apply"   eponymous-only (xCreate NULL), lives in main;
**   "zova_apply_t" creatable, so the applier can put it in TEMP:
**                  CREATE VIRTUAL TABLE temp.zova_apply_t USING zova_apply_t
*/
#include "sqlite3.c"

/* Q1: the hard version pin. The S1-S4 inventory was taken from 3.53.4. */
#if SQLITE_VERSION_NUMBER != 3053004
#error "zova_apply is qualified for SQLite 3.53.4 only (feasibility B4.3 Q1)"
#endif
#define ZOVA_APPLY_QUALIFIED_SOURCEID SQLITE_SOURCE_ID

#define ZOVA_APPLY_REINIT 1
#define SQLITE_PTRSIZE_INT intptr_t

typedef struct ZovaApplyTable {
  sqlite3_vtab base;
  sqlite3 *db;
  int flags;
  Pgno aTrunc[SQLITE_MAX_ATTACHED + 2]; /* 0: none; else the new size */
  u8 aHasTrunc[SQLITE_MAX_ATTACHED + 2];
} ZovaApplyTable;

static int zaConnect(sqlite3 *db, void *pAux, int argc, const char *const *argv,
                     sqlite3_vtab **ppVtab, char **pzErr) {
  ZovaApplyTable *pTab;
  int rc;
  (void)argc; (void)argv; (void)pzErr;
  sqlite3_vtab_config(db, SQLITE_VTAB_DIRECTONLY);
  rc = sqlite3_declare_vtab(db, "CREATE TABLE x(schema TEXT, pgno INTEGER, data BLOB)");
  if (rc != SQLITE_OK) return rc;
  pTab = sqlite3_malloc64(sizeof(*pTab));
  if (pTab == 0) return SQLITE_NOMEM;
  memset(pTab, 0, sizeof(*pTab));
  pTab->db = db;
  pTab->flags = (int)(SQLITE_PTRSIZE_INT)pAux;
  *ppVtab = &pTab->base;
  return SQLITE_OK;
}

static int zaDisconnect(sqlite3_vtab *pVtab) {
  sqlite3_free(pVtab);
  return SQLITE_OK;
}

/* Write-only: every scan is empty. */
static int zaBestIndex(sqlite3_vtab *tab, sqlite3_index_info *p) {
  (void)tab;
  p->estimatedCost = 1e99;
  p->estimatedRows = 0;
  return SQLITE_OK;
}
typedef struct { sqlite3_vtab_cursor base; } ZovaApplyCursor;
static int zaOpen(sqlite3_vtab *v, sqlite3_vtab_cursor **pp) {
  ZovaApplyCursor *c = sqlite3_malloc64(sizeof(*c));
  (void)v;
  if (!c) return SQLITE_NOMEM;
  memset(c, 0, sizeof(*c));
  *pp = &c->base;
  return SQLITE_OK;
}
static int zaClose(sqlite3_vtab_cursor *c) { sqlite3_free(c); return SQLITE_OK; }
static int zaFilter(sqlite3_vtab_cursor *c, int i, const char *s, int n, sqlite3_value **a) {
  (void)c; (void)i; (void)s; (void)n; (void)a;
  return SQLITE_OK;
}
static int zaNext(sqlite3_vtab_cursor *c) { (void)c; return SQLITE_OK; }
static int zaEof(sqlite3_vtab_cursor *c) { (void)c; return 1; }
static int zaColumn(sqlite3_vtab_cursor *c, sqlite3_context *x, int i) { (void)c; (void)x; (void)i; return SQLITE_OK; }
static int zaRowid(sqlite3_vtab_cursor *c, sqlite_int64 *r) { (void)c; *r = 0; return SQLITE_OK; }

static int zaFail(ZovaApplyTable *pTab, const char *zErr) {
  sqlite3_free(pTab->base.zErrMsg);
  pTab->base.zErrMsg = sqlite3_mprintf("zova_apply: %s", zErr);
  return SQLITE_ERROR;
}

/* INSERT INTO zova_apply(schema, pgno, data): data is a whole page image,
** or NULL to truncate the database to pgno-1 pages at commit. */
static int zaUpdate(sqlite3_vtab *pVtab, int argc, sqlite3_value **argv, sqlite_int64 *pRowid) {
  ZovaApplyTable *pTab = (ZovaApplyTable *)pVtab;
  sqlite3 *db = pTab->db;
  const char *zSchema;
  sqlite3_int64 iPg;
  Pgno pgno;
  int iDb, szPage, rc;
  Btree *pBt;
  Pager *pPager;
  DbPage *pDbPage = 0;
  (void)pRowid;
  if (argc == 1) return zaFail(pTab, "cannot delete");
  if (sqlite3_value_type(argv[0]) != SQLITE_NULL) return zaFail(pTab, "cannot update");
  zSchema = (const char *)sqlite3_value_text(argv[2]);
  if (zSchema == 0) return zaFail(pTab, "schema required");
  iDb = sqlite3FindDbName(db, zSchema);
  if (iDb < 0) return zaFail(pTab, "no such schema");
  if (iDb == 1) return zaFail(pTab, "temp is not a member");
  pBt = db->aDb[iDb].pBt;
  if (pBt == 0) return zaFail(pTab, "no b-tree");
  iPg = sqlite3_value_int64(argv[3]);
  if (iPg < 1 || iPg > 0xfffffffe) return zaFail(pTab, "bad page number");
  pgno = (Pgno)iPg;
  szPage = sqlite3BtreeGetPageSize(pBt);
  if (sqlite3_value_type(argv[4]) == SQLITE_NULL) {
    if (pgno < 2) return zaFail(pTab, "cannot truncate below one page");
    pTab->aTrunc[iDb] = pgno - 1;
    pTab->aHasTrunc[iDb] = 1;
    /* The write transaction is needed for the truncation too. */
    rc = sqlite3BtreeBeginTrans(pBt, 1, 0);
    return rc;
  }
  if (sqlite3_value_type(argv[4]) != SQLITE_BLOB || sqlite3_value_bytes(argv[4]) != szPage)
    return zaFail(pTab, "bad page value");
  if (pgno == PENDING_BYTE_PAGE(pBt->pBt)) return zaFail(pTab, "pending-byte page");
  rc = sqlite3BtreeBeginTrans(pBt, 1, 0);
  if (rc != SQLITE_OK) return rc;
  pPager = sqlite3BtreePager(pBt);
  rc = sqlite3PagerGet(pPager, pgno, &pDbPage, 0);
  if (rc == SQLITE_OK) {
    rc = sqlite3PagerWrite(pDbPage);
    if (rc == SQLITE_OK) {
      memcpy(sqlite3PagerGetData(pDbPage), sqlite3_value_blob(argv[4]), szPage);
      if (pTab->flags & ZOVA_APPLY_REINIT) {
        sqlite3BtreeEnter(pBt);
        pageReinit(pDbPage);
        sqlite3BtreeLeave(pBt);
      }
    }
  }
  sqlite3PagerUnref(pDbPage);
  /* A later image of a page past a pending truncation cancels nothing:
  ** the caller sends the truncation last, as the final size. */
  return rc;
}

static int zaBegin(sqlite3_vtab *pVtab) {
  ZovaApplyTable *pTab = (ZovaApplyTable *)pVtab;
  memset(pTab->aHasTrunc, 0, sizeof(pTab->aHasTrunc));
  return SQLITE_OK;
}

static int zaSync(sqlite3_vtab *pVtab) {
  ZovaApplyTable *pTab = (ZovaApplyTable *)pVtab;
  int i;
  for (i = 0; i < pTab->db->nDb && i < SQLITE_MAX_ATTACHED + 2; i++) {
    Btree *pBt;
    Pager *pPager;
    int nPage = 0;
    if (!pTab->aHasTrunc[i]) continue;
    pBt = pTab->db->aDb[i].pBt;
    if (pBt == 0) continue;
    pPager = sqlite3BtreePager(pBt);
    sqlite3BtreeEnter(pBt);
    sqlite3PagerPagecount(pPager, &nPage);
    if (pTab->aTrunc[i] < (Pgno)nPage) sqlite3PagerTruncateImage(pPager, pTab->aTrunc[i]);
    sqlite3BtreeLeave(pBt);
    pTab->aHasTrunc[i] = 0;
  }
  return SQLITE_OK;
}

static int zaRollbackTo(sqlite3_vtab *pVtab, int n) {
  ZovaApplyTable *pTab = (ZovaApplyTable *)pVtab;
  (void)n;
  memset(pTab->aHasTrunc, 0, sizeof(pTab->aHasTrunc));
  return SQLITE_OK;
}

static int zaRollback(sqlite3_vtab *pVtab) { return zaRollbackTo(pVtab, 0); }

#define ZA_MODULE(create)                                                               \
  { 2, create, zaConnect, zaBestIndex, zaDisconnect, zaDisconnect, zaOpen, zaClose,     \
    zaFilter, zaNext, zaEof, zaColumn, zaRowid, zaUpdate, zaBegin, zaSync, 0,           \
    zaRollback, 0, 0, 0, 0, zaRollbackTo, 0, 0 }

static sqlite3_module za_eponymous = ZA_MODULE(0);
static sqlite3_module za_creatable = ZA_MODULE(zaConnect);

/* The one exported entry point. flags: ZOVA_APPLY_REINIT. Returns
** SQLITE_MISMATCH if the linked library is not the qualified one (Q1). */
int zova_apply_register(sqlite3 *db, int flags) {
  int rc;
  if (strcmp(sqlite3_sourceid(), ZOVA_APPLY_QUALIFIED_SOURCEID) != 0) return SQLITE_MISMATCH;
  rc = sqlite3_create_module(db, "zova_apply", &za_eponymous, (void *)(SQLITE_PTRSIZE_INT)flags);
  if (rc == SQLITE_OK) rc = sqlite3_create_module(db, "zova_apply_t", &za_creatable, (void *)(SQLITE_PTRSIZE_INT)flags);
  return rc;
}
