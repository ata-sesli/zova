# SQLite internals inventory for `zova_sqlite.c`

`src/zova_sqlite.c` is the SQLite translation unit of every native Zova build:
the Zig library and C ABI (`build.zig`), the generated C bundle of the
`zova-sys-<platform>` crates (`scripts/update-generated-c.sh`), and through
them the Python, JavaScript and Go packages. It `#include`s the unmodified
`vendor/sqlite3.55.0/sqlite3.c` and adds `zova_page_apply`, the write-only page
module a replication standby uses, and `zova_page_read`, which a source's
bootstrap export uses (#357, #363; design F3 approach (b), F13 and
feasibility B4.1-B4.3 in `notes/zova-2.0-replication-design.md`), and
read-only views of the parsed schema for change capture (#408:
`zova_schema_cookies`, `zova_trigger_table`, `zova_triggers_first`,
`zova_table_key`), and what a compiled statement does with TEMP and with the
other databases (#654: `zova_temp_write_reads`, `zova_prepare_again`), and
whether a `RELEASE` ends the transaction (#732: `zova_release_ends`), and
setting the change counts (#659: `zova_set_changes`), and whether SQLite
loaded a schema again, after which every statement is prepared again (#824:
`zova_schema_loads`, `zova_expire_statements`), and a rollback that needs no
statement (#837: `zova_rollback`), and how many savepoints are open
(`zova_savepoint_depth`), and the steps that keep the savepoints of open writes
apart (#839, #841: `zova_step`, `zova_exec`, `zova_writes_lost`), and the end
of a write whose function lost the transaction (#859: `zova_stop_writes`),
whether a failed statement kept its rows (#860: `zova_failed_keeping`), and a
savepoint for a write that calls a trigram function (#844, #857:
`zova_savepoint_writes`), and ending a read that no statement needs (#871:
`zova_end_reads`), and a parsed schema that SQLite keeps after a schema change
failed beside a running statement (#924: `zova_reset_schemas`,
`zova_prepare`), and full-text terms that survive a failed write (#869:
`zova_keep_index_terms`), and TEMP in a prepare (#881: `zova_temp_aside`,
`zova_temp_settle`), and a write after the WAL was emptied under its
transaction (#955: `zova_unread_wal_header`).

The browser package compiles this file with `ZOVA_STATEMENTS_ONLY` (decision
O2): the unmodified `sqlite3.c` with `zova_rollback`, `zova_savepoint_depth`,
`zova_step`, `zova_exec`, `zova_writes_lost`, `zova_stop_writes`,
`zova_failed_keeping`, `zova_savepoint_writes`, `zova_end_reads`,
`zova_reset_schemas` and `zova_prepare` only. The page module and the other helpers stay out, and so do the features that need
them.

This file lists every SQLite internal the module depends on (S1-S4) and the
qualification an SQLite upgrade must pass (Q1-Q5). Line numbers refer to the
3.55.0 amalgamation.

## S1: internal functions called

| Function | Line | Use |
| --- | ---: | --- |
| `sqlite3FindDbName` | 130479 | schema name to `aDb` index |
| `sqlite3BtreeBeginTrans(pBt, 1, 0)` | 77968 | write transaction on the target b-tree only |
| `sqlite3BtreePager` | 84787 | the target's pager |
| `sqlite3BtreeGetPageSize` | 77272 | the required image size |
| `sqlite3BtreeEnter` / `sqlite3BtreeLeave` | 73883 / 73955 | b-tree mutex around a truncation in xSync |
| `sqlite3PagerGet` | 66099 | load or create the page |
| `sqlite3PagerWrite` | 66607 | journal and mark dirty; grows `dbSize` past the end |
| `sqlite3PagerGetData` | 67697 | the page buffer |
| `sqlite3PagerUnref` | 66169 | release the page |
| `sqlite3PagerPagecount` | 64290 | the pager's size before a truncation |
| `sqlite3PagerTruncateImage` | 64382 | shrink the image at commit |
| `pageReinit` | 76645 | decode a page again after its image is written (S4 item 21) |
| `btreeSetNPage` | 78666 | the b-tree layer's page count, from page 1's header (S4 item 21) |
| `sqlite3BtreeTxnState` | 85559 | `zova_page_read`: refuse a b-tree without a transaction; the module: the images of a schema are complete only if it has some |
| `sqlite3HashFind` | 40496 | change capture (#408): a schema's table or trigger by name |
| `sqlite3PrimaryKeyIndex` | 130622 | change capture: a WITHOUT ROWID table's key |
| `sqlite3StrICmp` | 38454 | change capture: table names, as `sqlite3TriggerList` compares them |
| `sqlite3GetToken` | 191510 | online index builds (#412): `zova_sql_token`, SQLite's own tokens of a CREATE INDEX statement |
| `sqlite3IsIdChar` | 191427 | online index builds: tells a keyword token from an operator |
| `sqlite3Reprepare` | 152519 | `zova_prepare_again` (#654): prepare a statement again, bindings kept |
| `sqlite3DbNameToBtree` | 197699 | `zova_schema_cookie` (#546): a schema name's b-tree |
| `sqlite3Get4byte` (`get4byte`) | 73811 | `zova_schema_cookie`: the cookie in page 1 |
| `sqlite3ExpirePreparedStatements(db, 1)` | 94366 | `zova_expire_statements` (#824): each statement is prepared again before its next start; one that runs goes on |
| `sqlite3RollbackAll(db, SQLITE_ABORT_ROLLBACK)` | 194129 | `zova_rollback` (#837, S4 item 25): roll back every database of the connection |
| `sqlite3VdbeHalt` | 92345 | `zova_rollback`: end the statement that stands in for `ROLLBACK` |
| `sqlite3CloseSavepoints` | 193818 | `zova_rollback`: forget the open savepoints |
| `sqlite3OomClear` | 32950 | `zova_rollback`: clear a failed allocation, as the end of an API call does, but keep the error that the application can read |
| `sqlite3Error` | 38168 | `zova_savepoint_writes`: the error of a savepoint that could not be opened |
| `sqlite3VtabSavepoint(db, SAVEPOINT_BEGIN, n)` | 167392 | `zova_savepoint_writes` (#844, S4 item 30): tell the virtual tables about a savepoint |
| `sqlite3BtreeBeginStmt` | 78750 | `zova_savepoint_writes`: open a write's savepoint in a b-tree |
| `sqlite3BtreeCommit` | 78597 | `zova_end_reads` (#871, S4 item 31): end a b-tree's read transaction |
| `sqlite3GetVTable` | 166469 | `zova_end_reads`: a virtual table's object on this connection |
| `nodeBlobReset`, `rtreeRollback` | 225089, 227723 | `zova_end_reads`: close an r-tree's blob handle; tell r-trees from other modules |
| `sqlite3ValueFree` | 88935 | `zova_end_reads`: drop the error that closing the handle sets |
| `sqlite3BtreeEnterAll`, `sqlite3BtreeLeaveAll` | 74012, 74024 | `zova_end_reads`, `zova_reset_schemas`: hold every b-tree's mutex |
| `sqlite3SchemaClear` | 135925 | `zova_reset_schemas` (#924, S4 item 35): drop a parsed schema |
| `sqlite3ExpireStmtsUsingSchema(db, i, 0)` | 94377 | `zova_reset_schemas`: the statements that use it are prepared again |
| `sqlite3BtreeGetMeta` | 84656 | `zova_step`: the cookie of a schema after a failure |
| `sqlite3ErrStr` | 194294 | `zova_refused`: SQLite's own words for an error |

`sqlite3BtreeLastPage`, which `sqlite_dbpage` compares a truncation with, is
not used: the pager's count is authoritative after writes past the end.

## S2: structures and macros read

| Item | Line | Use |
| --- | ---: | --- |
| `typedef u32 Pgno` | 17101 | page numbers, limit `0xfffffffe` |
| `struct sqlite3` fields `aDb`, `nDb` | 18976 | members of the connection |
| `struct Db` field `pBt` | 18788 | a member's b-tree (NULL when closed) |
| `struct Btree` field `pBt` | 73425 | the shared b-tree |
| `struct BtShared` fields `pageSize`, `pPage1`, `nPage` | 73505 | read by `PENDING_BYTE_PAGE`; the page count that SQL after the images goes by |
| `PENDING_BYTE_PAGE`, `PENDING_BYTE` | 73692 | the page the module refuses |
| `DbPage`, `Btree`, `Pager` | | opaque handles passed to S1 functions |
| `SQLITE_MAX_ATTACHED` | | size of the per-database truncation table |
| `struct Schema` fields `schema_cookie`, `tblHash`, `trigHash` | 18813 | change capture: the parsed schema (S4 items 11-14) |
| `struct MemPage` field `aData`; `BTREE_SCHEMA_VERSION` | 73328, 17493 | `zova_schema_cookie` (#546, S4 item 22) |
| `struct sqlite3` field `init.busy` | 19018 | `zova_loading_schema` (#546, S4 item 23) |
| `struct Schema` field `iGeneration` | 18815 | `zova_schema_loads` (#824): grows each time SQLite clears a loaded schema, which waits while a running statement uses it |
| `struct Hash`, `HashElem`; `sqliteHashFirst`, `sqliteHashNext`, `sqliteHashData` | 15684 | change capture: iterate TEMP triggers |
| `struct Table` fields `zName`, `pTrigger`, `pIndex`, `iPKey`, `eTabType`, `tabFlags` | 19749 | change capture: trigger order and key |
| `IsOrdinaryTable`, `HasRowid` | 19833 | change capture: table kind |
| `struct Trigger` fields `zName`, `table`, `pTabSchema`, `bReturning`, `pNext` | 21447 | change capture: trigger order |
| `struct Index` fields `aiColumn`, `nKeyCol`, `idxType`, `pNext`; `IsPrimaryKeyIndex` | 20114 | change capture: key columns |
| `struct Vdbe` fields `db`, `aOp`, `nOp`, `expired`, `eVdbeState`, `pProgram`; `VDBE_READY_STATE` | 25217 | TEMP writes (#654): a statement's program |
| `struct VdbeOp` fields `opcode`, `p4type`, `p1`, `p2`, `p4`; `P4_FUNCDEF`, `P4_FUNCCTX` | 17835 | TEMP writes: what the program does |
| `struct SubProgram` fields `aOp`, `nOp`, `pNext` | 17879 | TEMP writes: the triggers' programs |
| `struct sqlite3_context` field `pFunc`; `struct FuncDef` field `funcFlags`; `SQLITE_FUNC_BUILTIN` | 25154, 19291 | TEMP writes: functions that are not SQLite's own |
| `struct sqlite3` fields `pSavepoint`, `isTransactionSavepoint`; `struct Savepoint` fields `zName`, `pNext` | 18976, 19513 | the open savepoints (#732, S4 item 19; `zova_savepoint_depth`) |
| `struct sqlite3` fields `nChange`, `nTotalChange` | 19010 | the change counts (#659, S4 item 20) |
| `struct sqlite3` fields `autoCommit`, `pVdbe`, `nVdbeActive`, `nVdbeRead`, `nVdbeExec` | 18976 | `zova_rollback` (#837): whether a transaction is open, and the statement counts (S4 item 25); `zova_end_reads` (#871): whether anything needs the read |
| `struct sqlite3` fields `errCode`, `errByteOffset`, `pErr` | 18976 | `zova_end_reads`: keep the error that the application can read |
| `IsVirtual`; `struct VTable` fields `pMod`, `pVtab`; `struct Module` field `pModule`; `struct Rtree` fields `pNodeBlob`, `nCursor`, `inWrTrans` | 19727, 224524 | `zova_end_reads`: r-trees and their blob handles |
| `struct Vdbe` fields `db`, `ppVPrev`, `pVNext`, `eVdbeState`, `readOnly`, `bIsReader`; `VDBE_RUN_STATE` | 25217, 25297 | `zova_rollback`: the statement that stands in for `ROLLBACK`; all other fields are 0 |
| `struct sqlite3` field `nVdbeWrite`; `struct Vdbe` fields `db`, `pResultRow`, `cacheCtr`, `readOnly`, `eVdbeState`, `changeCntOn`, `rc`; `VDBE_RUN_STATE` | 18976, 25217 | `zova_step`, `zova_reset` (#841): whether a write that failed had come to its first row (S4 items 27 and 28) |
| `struct Vdbe` fields `eVdbeState`, `rc`, `pc`, `zErrMsg`; `VDBE_HALT_STATE` | 25217, 25298 | `zova_refused` (#688): whether a statement was refused before it did anything (S4 item 33) |
| `struct sqlite3` fields `autoCommit`, `pVdbe`; `struct Vdbe` fields `pVNext`, `eVdbeState`, `pResultRow`, `readOnly`, `expired`, `aOp`, `nOp`, `pFrame`, `pProgram`; `struct VdbeFrame` fields `pParent`, `aOp`, `nOp`; `struct SubProgram` fields `aOp`, `nOp`, `pNext`; `struct VdbeOp` field `opcode` | 18976, 25217, 24954 | `zova_stop_writes` (#859): the writes that wait for a function, and their programs (S4 item 29) |
| `struct sqlite3` fields `nDb`, `aDb`, `nStatement`, `nSavepoint`, `nDeferredCons`, `nDeferredImmCons`; `struct Vdbe` fields `iStatement`, `usesStmtJournal`, `nStmtDefCons`, `nStmtDefImmCons` | 18976, 25217 | `zova_savepoint_writes` (#844, #857): a savepoint for what a trigram function changes (S4 item 30) |
| `struct Vdbe` fields `rc`, `errorAction`, `nChange`, `changeCntOn`; `OE_Fail` | 25217 | `zova_writes_lost` (#841): make an open write fail when it goes on or ends (S4 item 28). Reading a column cuts `rc` to its low byte on a connection without extended codes, so `zova_step` compares that byte (#935). `zova_failed_keeping` (#860) reads `rc` and `errorAction`: whether a failed statement kept its rows. `zova_has_failed` (#883) reads `rc` inside a rollback: whether the statement caused it (S4 item 36) |
| `struct Vdbe` fields `db`, `btreeMask`, `expired`; `DbMaskTest` | 25217 | `zova_uses_schema` (#877): the files that a statement uses (S4 item 24) |
| `IsVirtual`; `struct VTable` fields `pMod`, `pVtab`; `struct Module` fields `pModule`; `fts5RollbackMethod` | 19727, 269384 | `zova_drop_index_terms` (#883): the terms that FTS5 holds in memory (S4 item 36) |
| `struct sqlite3` fields `aModule`, `aVTrans`, `nStatement`, `nSavepoint`, `autoCommit`; `struct Module` field `pModule`; `struct Fts5FullTable` fields `p`, `pStorage`, `iSavepoint`; `struct Fts5Storage` fields `pIndex`, `bTotalsValid`; `struct Fts5Index` fields `rc`, `flushRc`, `bInSync`, `nPendingData`, `nContentlessDelete`, `iWriteRowid`, `bDelete`; `struct Fts5Config` fields `db`, `zDb`, `pzErrmsg` | 18976, 19534, 267334, 271197, 257634, 248698 | `zova_keep_index_terms` (#869): the terms survive a failed flush (S4 item 37) |
| `struct Db` field `pBt` of TEMP; `struct sqlite3` field `nVdbeRead` | 18791, 18976 | `zova_temp_aside`, `zova_temp_settle` (#881, S4 item 38) |
| `ENC`; `struct Vdbe` fields `pResultRow`, `nResColumn`, `rc`; `struct sqlite3_value` fields `flags`, `enc`; `MEM_Str` | 19128, 25217, 24991 | `zova_step` (#912): the texts of a row (S4 item 39) |
| `struct Vdbe` fields `expired`, `explain`, `nResColumn`, `aOp`, `nOp`, `pProgram`; `struct SubProgram` fields `aOp`, `nOp`, `pNext`; `struct FuncDef` fields `funcFlags`, `zName`; `struct KeyInfo` fields `nAllField`, `aColl`; `struct CollSeq` field `xCmp`; `P4_COLLSEQ`, `P4_KEYINFO` | 25217, 17835, 19291, 19989, 19626 | `zova_keeps_to_itself` (#953): what a statement hands out (S4 item 40) |
| `struct Pager` field `pWal`; `struct Wal` fields `readLock`, `hdr`; `struct WalIndexHdr` | 60901, 68740, 68550 | `zova_unread_wal_header` (#955, S4 item 41): the header that a write compares |
| `sqlite3BinaryCompare`, `nocaseCollatingFunc`, `rtrimCollFunc` | 193671, 193726, 193694 | `zova_keeps_to_itself`: SQLite's own collations, by address |
| `struct sqlite3` fields `xUpdateCallback`, `mTrace`, `xPreUpdateCallback`, `xProgress`, `aDb`; `struct Db` field `safety_level`; `PAGER_SYNCHRONOUS_FULL` | 18976, 18788, 17186 | `zova_keeps_to_itself`: the application's hooks, and whether a commit is synced |
| `struct sqlite3` fields `bPendingSchemaReset`, `nSchemaLock`, `init.busy`, `pParse`, `mDbFlags`; `DbHasProperty`, `DbSetProperty`, `DB_SchemaLoaded`, `DB_ResetWanted`, `DBFLAG_SchemaKnownOk`; `struct Vdbe` fields `pVNext`, `eVdbeState`, `readOnly`, `explain`, `zSql`, `btreeMask`; `DbMaskZero`, `DbMaskUnion`, `DbMaskTest` | 18976, 18848, 25217 | `zova_reset_schemas`: a reset that waits, and the statements that need the schema until they end (S4 item 35) |

`SQLITE_NOMEM_BKPT` (22058) is not used directly; SQLITE_NOMEM comes back from
S1 functions.

## S3: public API relied on

- `sqlite3_create_module_v2`, `sqlite3_declare_vtab`,
  `sqlite3_vtab_config(SQLITE_VTAB_DIRECTONLY)`, the `sqlite3_value_*`
  accessors, `sqlite3_malloc64`, `sqlite3_free`, `sqlite3_mprintf`,
  `sqlite3_stricmp`, `sqlite3_exec`, `sqlite3_sourceid`.
- Eponymous rules: a NULL `xCreate` makes a module eponymous-only, and
  `xCreate == xConnect` makes it eponymous. `zova_page_apply` has distinct
  `xCreate` and `xConnect`, so it is not eponymous: its only table is the one
  `zova_page_apply_register` creates in `temp`, and `xCreate` refuses any
  other schema.
- Module version 2 callbacks: `xBegin`, `xSync`, `xRollback`, `xRollbackTo`;
  no `xCommit`, `xSavepoint` or `xRelease`.

## S4: behaviour relied on

1. `vdbeCommit` (91933) calls `sqlite3VtabSync` (167288), and so the module's
   `xSync`, before it commits any b-tree, and then runs
   `sqlite3BtreeCommitPhaseOne` (78476) on every b-tree in
   `SQLITE_TXN_WRITE`. The truncations applied in `xSync` therefore set the
   size each member commits.
2. In WAL mode no super-journal is written, so a multi-member apply commits
   each member separately (multi-member visibility is the standby's concern,
   #363).
3. `sqlite3PagerWrite` on a page past the end grows the pager's `dbSize`; the
   commit's size is the largest page written, unless truncated.
4. The commit is an ordinary WAL commit: `sqlite3PagerCommitPhaseOne` (66838)
   calls `pagerWalFrames` (63540) and `walFrames` (72386), which write the
   frames, the commit frame's database size and the fsyncs per
   `synchronous`.
5. `pager_write_changecounter` (63445) rewrites page 1 bytes 24-27 (change
   counter) and 92-99 (version-valid-for and SQLite version number) on
   commit. These are the only bytes in which a standby page may differ from
   the source page (P-R7, H7).
6. `autoVacuumCommit` (78365) runs under `auto_vacuum=FULL` and is a no-op
   only when the freelist is empty. Every source commit under FULL leaves an
   empty freelist (H6), so applying it does not move pages.
7. Decoded b-tree state (`MemPage`, 72458; `btreeInitPage`, 76381) is not
   refreshed by page writes. After `COMMIT` the applier resets the
   connection's cache with `sqlite3_db_release_memory` (193523) before it
   reads a written schema through the b-tree, and it never reads a target
   schema through the b-tree inside the apply transaction (H5), except as
   item 21 allows.
8. `sqlite3BtreeBeginTrans(pBt, 1, 0)` takes the WAL write lock through
   `sqlite3WalBeginWriteTransaction` (72034, `xShmLock`) on that member only,
   and returns `SQLITE_BUSY_SNAPSHOT` when the read snapshot is stale (H4).
9. There is no `xSavepoint`; `xRollback` and `xRollbackTo` drop the pending
   truncations, and the pager rolls back the page writes.
10. `zova_page_read` (#363): inside a read or write transaction,
    `sqlite3PagerGet` (66099) returns the page as of the transaction's
    snapshot, from the page cache, the WAL (`sqlite3WalFindFrame` up to the
    snapshot's `mxFrame`) or the database file, and
    `sqlite3PagerPagecount` (64290) is the snapshot's page count. The pager
    refuses the pending-byte page (`getPageNormal`, 65908), so
    `zova_page_read` returns zeros for it without calling the pager.

11. Change capture (#408) reads the parsed schema only when a connection's
    schema cookies differ from the ones it last saw. `OP_SetCookie` (102376)
    stores a schema change's new cookie in `pSchema->schema_cookie` in the
    statement that makes the change, and a connection that reloads a schema
    another connection changed reads the file's cookie with it. So a cookie
    unchanged since the last check means the parsed schema is unchanged.
12. `sqlite3FinishTrigger` (162770) prepends a new trigger to its table's
    `pTrigger` list (162871), and `sqlite3CodeRowTrigger` (163958) codes the
    triggers in list order: the newest trigger fires first. Capture triggers
    fire before every user trigger exactly when they lead the list.
13. `sqlite3TriggerList` (162474) prepends the TEMP triggers on a table to
    that list, comparing names with `sqlite3_stricmp`, so they fire before
    every trigger of the table's own schema. `zova_triggers_first` refuses a
    table with any. The trigger that stands for a `RETURNING` clause comes
    first of all; it changes nothing.
14. A rowid table with `iPKey >= 0` is keyed by the rowid (INTEGER PRIMARY
    KEY); otherwise its key is the index with `idxType` PRIMARYKEY, or the
    rowid if there is none. A WITHOUT ROWID table's key is
    `sqlite3PrimaryKeyIndex` (130622). `aiColumn[0..nKeyCol]` are table
    column indexes, which `sqlite3_preupdate_old` takes.
15. `sqlite3GetToken` (191510) returns one token's length and type: 0 and
    `TK_ILLEGAL` at the terminating NUL; `TK_SPACE` or `TK_COMMENT` for
    spaces and comments (an unterminated block comment runs to the end);
    `TK_ID` for identifiers, quoted ones included (`"x"`, `[x]`, `` `x` ``);
    a keyword's own type for keywords; `TK_STRING` for `'x'`;
    `TK_VARIABLE` for parameters; and `TK_ILLEGAL` for an unterminated
    quote. The tokens are the ones `sqlite3RunParser` (191842) parses, so
    `zova_sql_token` splits a statement exactly where SQLite does.
16. `sqlite3FinishCoding` (129613) codes one `OP_Transaction` (102234) in the
    statement's own program for every database the statement or one of its
    triggers uses: `p1` is the database, 1 for TEMP, and `p2` is 0 only if
    the statement does not write it. A virtual table's use is `OP_VOpen`,
    `OP_VBegin`, `OP_VUpdate`, `OP_VCreate` or `OP_VDestroy`. No other
    opcode of a program that writes TEMP starts to use a database.
17. A function call holds its `FuncDef` in P4, as `P4_FUNCDEF` or in an
    `sqlite3_context` (`P4_FUNCCTX`). `SQLITE_FUNC_BUILTIN` marks SQLite's
    own functions, which run no statements; `sqlite3CreateFunc` never sets
    it. `sqlite3VdbeLinkSubProgram` (90458) lists every trigger's program,
    nested ones included, in the statement's `pProgram`.
18. `sqlite3Reprepare` (152519) compiles a statement again on the schemas as
    the connection has them, keeps its bindings and leaves it ready to run.
    `sqlite3_step` calls it when the statement has `expired` or its first
    `OP_Transaction` finds another schema.
19. `OP_Savepoint` (101955) finds a savepoint by its name with
    `sqlite3StrICmp`, from the innermost on. `RELEASE` ends the transaction
    when the one it finds is the outermost (`pNext` is 0) and
    `isTransactionSavepoint` is set. If that commit fails, other than with
    `SQLITE_BUSY` or on a deferred constraint, SQLite has rolled back what the
    transaction wrote, and leaves the transaction and its savepoints open.
20. `sqlite3_changes64` and `sqlite3_total_changes64` return `nChange` and
    `nTotalChange`. When a statement that counts changes ends,
    `sqlite3VdbeSetChanges` (94291) sets the first and adds to the second, and
    a trigger's program saves and restores `nChange` in its frame. `VACUUM`
    saves both and restores them, as `zova_set_changes` does. Nothing else in
    SQLite uses them, except the SQL functions `changes()` and
    `total_changes()`.
21. SQL on a target schema may follow its images in their transaction once
    the row `(schema)` says that they are complete (#630). Four things of the
    b-tree layer are older than the images. Decoded pages: `pageReinit`, as
    the pager calls it when it restores a page, decodes one again if it is in
    use, as page 1 is in every transaction, and else marks it for
    `btreeInitPage`. The page count: `btreeSetNPage` reads it from page 1's
    header, as a rollback to a savepoint does. The size: the truncation runs
    before the SQL, not in `xSync`, which would cut what the SQL allocates;
    `sqlite3PagerTruncateImage` allows it with no savepoint open. The parsed
    schema: `OP_Transaction` (102234) compares the statement's cookie with
    the one in page 1 and has the statement compiled again on the schema that
    the images bring.
22. The schema cookie is the big-endian number at byte 40 of page 1, where
    `sqlite3BtreeGetMeta(BTREE_SCHEMA_VERSION)` reads it. Every change of a
    schema writes it there (`OP_SetCookie`, `sqlite3BtreeUpdateMeta`), and a
    rollback to a savepoint restores the page. `pPage1` is set for as long as
    the b-tree has a transaction. `sqlite3BtreeBeginTrans` (77968) reads
    page 1 before it asks the pager for the write lock, so the page is as it
    was when the VFS gets that request; and SQLite calls the commit hook
    before it writes a page of the commit (`vdbeCommit`).
23. `sqlite3InitOne` (151818) sets `init.busy` before it reads a schema and
    clears it at its end. Only a check in test builds uses it.
24. `SQLITE_USE_FCNTL_TRACE`, a documented build option that this file sets.
    `OP_Init` (107358) sends `SQLITE_FCNTL_TRACE` to the file of each database
    in the statement's `btreeMask` each time a statement with SQL text starts,
    before it reads a page. The code generator puts a database into that mask
    (`sqlite3VdbeUsesBtree`) with every opcode that opens its b-tree or its
    transaction, and a trigger's databases are in the outer statement's.
    `sqlite3_blob_open`, whose program has no SQL text, and
    `sqlite3_backup_step` send nothing.
25. `ROLLBACK` is `OP_AutoCommit` (102145): `sqlite3RollbackAll` while
    `autoCommit` is still 0, then `autoCommit = 1`, then `sqlite3VdbeHalt` on
    the statement itself, then `sqlite3CloseSavepoints`. `zova_rollback` makes
    the same calls in that order, with a statement of its own in
    `sqlite3.pVdbe` that has no program (#837). Three things depend on that
    statement. The snapshot of open queries: `btreeEndTransaction` (78503)
    keeps the read transaction only if `nVdbeRead` is more than 1, because it
    counts the `ROLLBACK` too; without it, a single open query would go on
    without its snapshot. The read transaction that nothing needs: a virtual
    table's `xRollback` can end the last reader after the b-trees were rolled
    back, as r-tree's does, and the halt then ends the read transaction.
    SQLite's own checks: `checkActiveVdbeCnt` (92201) compares the counts with
    the list. The rollback hook runs once: the halt's commit finds nothing to
    write, and `sqlite3RollbackAll` calls the hook only for a write
    transaction or while `autoCommit` is 0. SQLite sets `autoCommit` before it
    calls a commit hook, so `zova_rollback` finds no transaction there.
    `nVdbeExec` counts the statements being stepped.
26. `sqlite3.nStatement` counts the statement savepoints that are open.
    `OP_Transaction` (102234) adds one for a write that may have to be undone
    alone, in a transaction or beside another reader;
    `sqlite3VdbeCloseStatement` (92249) takes it away when that write returns
    its first row (`OP_ResultRow`) or ends. `BEGIN` (`OP_AutoCommit` 0) sets it
    to 0, in `sqlite3CloseSavepoints`, and would so forget the savepoint of a
    write that started in autocommit mode (#839). None is left then: an open
    write has returned a row, and inside a write that is still in its first
    step Zova refuses a `BEGIN` (`refuseInWrite`, #844).
27. A statement that changes several rows makes all its changes in its first
    step. For `RETURNING`, `sqlite3FinishCoding` puts the loop that returns
    rows after them and after `OP_FkCheck`, and that loop reads a temporary
    table. `OP_ResultRow` (99753) releases the write's savepoint
    (`Vdbe.iStatement`) at the first row. So writes that are open together have
    none, may end in any order, and none closes another one's (#841).
    `Vdbe.pResultRow` is set by `OP_ResultRow` and stays set until the
    statement ends, so it tells such a write from one inside its first step.
    `OP_ResultRow` also changes `Vdbe.cacheCtr`, before it releases the
    savepoint. `sqlite3VdbeRewind` (91606) sets it to 1 for the next run, and nothing
    else changes it, so after a step that failed it tells whether the write
    came to its first row (`zova_step`).
28. When a statement runs out of memory or disk space, or meets a value that is
    too big, `sqlite3VdbeHalt` undoes it alone if `Vdbe.usesStmtJournal` is
    set, and else rolls everything back. After any other error it undoes the
    statement alone. It does not say that the statement has no savepoint any
    more: `sqlite3VdbeCloseStatementIfNeeded` then does nothing, and the rows of
    a statement that failed stay. The same if the savepoint cannot be released
    at the first row, as when a virtual table's `xRelease` fails. So `zova_step`
    and `zova_reset` roll everything back when a write fails at its first row or
    later (`zovaUndoReturned`). They do it after `sqlite3VdbeHalt`, with the
    rollback of item 25, and only if something is still written.
    `sqlite3RollbackAll` does not stop an open write that has returned a row:
    its rows come from a temporary table, and it ends as if it had been saved.
    `zova_writes_lost` sets its `rc`, so that `sqlite3VdbeHalt` and
    `sqlite3VdbeReset` report the loss, and `errorAction` to `OE_Fail`, with
    which `sqlite3VdbeHalt` undoes nothing that was written since; the rule
    above leaves out its error, `SQLITE_ABORT`, for the same reason.
    `errorAction` is `OE_Fail` also after a constraint that keeps the rows
    before it (`OR FAIL`, `RAISE(FAIL)`), until the statement is reset
    (`zova_failed_keeping`, #860).
29. A write waits for a function that it calls, and everything is rolled back
    under it (#859). `sqlite3RollbackAll` invalidates the cursors that it has
    open, so their next use fails, but `OP_OpenWrite` would open another table
    without a transaction. It refuses that with `expired` 1, which only
    `OP_SetCookie` (for `TEMP`), `OP_ParseSchema` and `OP_VRename` clear.
    `sqlite3VdbeHalt` commits only while `autoCommit` is set, so
    `zova_stop_writes` clears it until the rollback that Zova then owes. Four
    steps change something without a cursor and can follow a function:
    `OP_VUpdate`, `OP_SetCookie`, `OP_Clear` and `OP_ParseSchema`. They become
    `OP_Noop`; their operands stay, and are freed with the program. Three more
    look at `expired` themselves: `OP_TypeCheck` (a `STRICT` table), and
    `OP_Insert` and `OP_Delete` with a table in P4 while an update or
    pre-update hook is set. They end with `SQLITE_SCHEMA`, and
    `sqlite3_step` then runs the statement again from its start. So the
    first becomes `OP_Noop` and the others lose their P4, which only the hook
    needs, and the use of the cursor fails. `OP_IdxDelete` looks at it only
    after it has used its cursor.
    `Vdbe.aOp` is the program that runs now: a trigger's, whose callers'
    programs are in `Vdbe.pFrame`; `Vdbe.pProgram` lists every trigger's
    program. With `expired` 1, `sqlite3Step` prepares the statement
    again before its next run, so the changed program runs only once.
30. `OP_Transaction` gives a write a savepoint of its own only if it has
    `usesStmtJournal`, and opens it only in the files that the statement
    changes. A write that changes one row has none, since it can only fail
    before its change. What a function wrote before the failure then stays.
    That matters for Zova's trigram functions, the only ones that may write
    inside a write (#844, #857). `sqlite3VdbeAddFunctionCall` counts a call as
    a possible failure, so a write that has changed a row before it calls a
    function has a savepoint already. So `zova_savepoint_writes` can give a
    write that waits for its function a savepoint late, as `OP_Transaction`
    does. The function's own write opens every missing savepoint below its own
    in each file (`sqlite3PagerOpenSavepoint`), and `sqlite3VtabBegin` tells a
    virtual table that joins later.
31. A failed statement can leave a read transaction with no statement running
    (#871). `sqlite3VdbeHalt` (92345) calls `sqlite3RollbackAll` while the
    statement still counts as a reader. `btreeEndTransaction` (78503) ends a
    b-tree's transaction only if `nVdbeRead` is at most 1; r-tree's blob
    handle (`Rtree.pNodeBlob`) is a second reader, which `xRollback` closes
    after the b-trees were rolled back. Not if a savepoint started since the
    r-tree's write: `xSavepoint` closes the handle, and so does `xSync` in a
    commit. SQLite ends such a read only when a later statement ends with
    nothing else running. `sqlite3BtreeCommit` of a read transaction writes
    nothing and cannot fail; with `nVdbeRead` 0 it ends the transaction.
    `nVdbeActive` counts blob handles too.
    R-tree can also open its handle after the rollback: if a read error inside
    `sqlite3_blob_reopen` rolls back everything, `nodeAcquire` (225098) opens a
    new handle and goes on, and `xRollback` has been called already. That
    handle stays until the next use of the table. `rtreeClose` shows when it
    may go: no cursor is open and no write runs. Closing it runs no SQL.
    FTS5 (`fts5DataRead`) opens no handle after such an error.
32. `walWriteOneFrame` (72298) writes a frame's page first and its header
    second, except for a padding frame that reaches the sync point. A header
    is the only write of `WAL_FRAME_HDRSIZE` bytes. Zova relies on no order:
    a frame counts only once both are there, by the salts and the checksum of
    its header (`walScan`, `walTail`, `observeWalWrite`, `writeThrough` in
    `src/cwal/cwal.zig`). A failed or refused header leaves its page behind
    the last valid frame, where nobody reads it.
33. A statement that `OP_Transaction` (102234) refuses as busy ends at once,
    through `abort_due_to_error` (107573), and `sqlite3_reset` reports the
    refusal again. Zova resets it itself, so that only the refused step fails
    (#688). `zova_refused` knows it by `Vdbe.pc`, which is 0 until the first
    row, and by the message: `abort_due_to_error` gives it SQLite's own words
    (`sqlite3ErrStr`), while a commit that `sqlite3VdbeHalt` could not make
    leaves `Vdbe.zErrMsg` empty and a `RELEASE` or `COMMIT` beside open writes
    has a message of its own. The errors of these are still reported again.
34. `quick_check` and `integrity_check` (in `sqlite3Pragma`, no fingerprint)
    compare the order of a `WITHOUT ROWID` table's keys, and say "row not in
    PRIMARY KEY order for " and the table's name for each row out of order.
    They stop after 100 findings unless given a number. Zova passes over that
    finding for a key whose collation the application can replace
    (`UnknownOrders` in `src/database/migration.zig`, `keyOrderTable` in
    `src/cli/integrity.zig`). An upgrade that changes the words makes healthy
    files fail; tests with "(#924)" in `src/migration_damaged_source_tests.zig`
    and `tests/cli.zig` notice it.
35. A schema change that fails or is undone leaves a parsed schema that is not
    the one on disk. `sqlite3ResetOneSchema` (130100) drops it only once no
    running statement uses that database (`sqlite3VdbeSchemaInUse`, 92227);
    until then it sets `bPendingSchemaReset`, and every other statement works
    with the wrong schema or fails (`schemaIsValid`). A change that only a
    statement or a savepoint undid is not noticed before the next prepare
    compares the cookies. `zova_step` compares them after each failure, and
    `zova_reset_schemas` drops the schema before the next statement is
    prepared or stepped. That is safe because a statement that goes on
    looks at `Vdbe.expired` before it uses a table of the schema (S4 item 29,
    `P4_TABLE`), except an `EXPLAIN` of a write (`sqlite3VdbeDisplayP4` shows
    `pTab->zName`) and a blob handle for writing (`Incrblob.pTab`, for the
    pre-update hook). An upgrade that adds a use of the parsed schema to a
    running statement has to be looked at here. `tests/sqlite_rollback.c`,
    group "schemas", notices it under the address sanitizer.
36. A statement inside a write, as of an R-tree or FTS5 table, can roll back
    everything for an error that the write is not told (#883): `nodeAcquire`
    goes on after a failed read, for one. The write's own `Vdbe.rc` is 0 then.
    `sqlite3VdbeHalt` and `OP_AutoCommit` roll back for a statement's own
    error, `ON CONFLICT ROLLBACK`, `RAISE(ROLLBACK)` and a refused commit only
    after they have set it. `sqlite3RollbackAll` calls each module's
    `xRollback` once; what the write gives to FTS5 afterwards stays in memory
    (`sqlite3Fts5IndexRollback` drops it) and would be saved by the next
    insert. `fts5RollbackMethod` may be called again: it only drops memory,
    ends the cursors' reads of the index and forgets the page size.
37. FTS5 keeps the terms of new rows in memory. `fts5SavepointMethod` and
    `fts5ReleaseMethod` write them to the file, and `fts5RollbackToMethod` drops
    them if `Fts5FullTable.iSavepoint` is above the savepoint. A flush that
    failed leaves part of the terms in the file (#869). `zova_keep_index_terms`
    replaces the two methods in FTS5's `Module`, which holds a pointer to a
    static table of functions, so a statement of any table made later uses the
    copy. `zovaFts5Flush` runs the original method in a b-tree savepoint whose
    number is above every open one (`sqlite3BtreeBeginStmt`); `db->nStatement`
    counts it meanwhile, so that the statements of the flush take numbers above
    it. After a failure it goes back to that savepoint and forgets what FTS5
    remembers of the failed write: its open reader, its structure, `rc`,
    `flushRc`, and `bTotalsValid` gets its old value. `iWriteRowid` at its
    largest makes FTS5 write the old terms before it takes a new row
    (`sqlite3Fts5IndexBeginWrite`). An upgrade that adds a remembered value to
    `Fts5Index` or `Fts5Storage`, or writes terms at another time, has to be
    looked at here. `src/sqlite_memory_fulltext_tests.zig` tries every
    allocation.
38. `vdbeCommit` calls the commit hook before it looks at any file, and
    afterwards skips a database whose `aDb[].pBt` is 0. `zova_temp_aside` uses
    that to take TEMP out of a prepare's commit (#881), after phase one of
    TEMP's own commit. FTS5 has written its terms by then: `sqlite3VtabSync`
    comes before the hook. Between the hook and `zova_temp_settle` no other
    statement runs on the connection. `zova_temp_settle` does what
    `vdbeCommit` and `sqlite3RollbackAll` do for one database; `nVdbeRead` is
    raised around it because `btreeEndTransaction` keeps a read open only if
    another statement reads.
39. In a UTF-16 database, `sqlite3_value_text` converts a register in place and
    returns 0 if it has no memory, with no other sign for the reader (#912).
    `zovaStepRow` converts the texts of `Vdbe.pResultRow` right after
    `sqlite3_step`, as a caller that reads them would do. If that fails, it
    sets `Vdbe.rc` as `OP_ResultRow` does when memory runs out, and the next
    `sqlite3_step` ends the statement (`sqlite3VdbeExec` starts with the check
    of `rc` for `SQLITE_NOMEM`).
40. What a statement reads leaves SQLite before the statement ends only in a
    result row, a function or a collation that is not SQLite's own,
    `sqlite_log()`, a virtual table, or a hook: update, preupdate, trace and
    progress (#953). `zova_keeps_to_itself` looks for each of them in the
    statement's program and its triggers' programs. An opcode that hands data
    to the application in another way must be added there.
41. A read that holds read mark 0 reads no WAL frame (`walFindFrame`), so the
    WAL may be emptied or started again beside it (`walRestartHdr`). That
    changes `mxFrame`, the salts and the header's own checksum only. A commit
    also changes `iChange` and `aFrameCksum` (`walFrames`), and mark 0 keeps a
    checkpoint from copying its frames (`walCheckpoint`); a rebuild starts
    `iChange` at 0 (`walIndexRecover`). `sqlite3WalBeginWriteTransaction` takes the write lock
    and then compares `Wal.hdr` with the shared header. Between the two,
    `Conn.takeEmptiedWal` (`src/cwal/cwal.zig`) sets `Wal.hdr` to the shared
    one if only those three fields differ and `mxFrame` is 0 (#955). The write
    then leaves mark 0 and takes an ordinary one (`walRestartLog`), and the
    pages in the connection's cache are still the newest. An upgrade that keeps
    anything else of the header in `struct Wal` or the pager has to be looked
    at here.

Also relied on by the replication design, outside the module: the wal-index
header layout (`struct WalIndexHdr`, R1) and the WAL restart and checkpoint
reset (`walRestartLog` 72210, `walCheckpoint` 70516, G1).

## Qualification of an SQLite upgrade

The bundled SQLite moves only when all of Q1-Q4 pass for the new version.

- **Q1, version pin.** `zova_sqlite.c` fails to compile unless
  `SQLITE_VERSION_NUMBER == 3055000`, and `zova_page_apply_register` returns
  `SQLITE_MISMATCH` unless `sqlite3_sourceid()` is the qualified source ID.
  `tests/sqlite_page_apply.c` checks both. An upgrade changes both pins in
  the same commit as the Q3 review.
- **Q2, fingerprints.** `scripts/check-sqlite-internals.py` hashes the text of
  every S1/S2 item and of the S4 code paths (`vdbeCommit`,
  `sqlite3VtabSync`, `sqlite3BtreeCommitPhaseOne`, `autoVacuumCommit`,
  `sqlite3PagerCommitPhaseOne`, `pagerWalFrames`,
  `pager_write_changecounter`, `sqlite3PagerWrite`,
  `sqlite3PagerTruncateImage`, `sqlite3BtreeBeginTrans`,
  `sqlite3WalBeginWriteTransaction`, `walFrames`, `pageReinit`,
  `btreeInitPage`, `struct MemPage`, `walRestartLog`, `walCheckpoint`,
  `struct WalIndexHdr`, `struct Pager`, `struct Wal`, `walFindFrame`,
  `walRestartHdr`, `walIndexRecover`, `walTryBeginRead`, `sqlite3FinishCoding`, `sqlite3VdbeLinkSubProgram`,
  `OP_AutoCommit`, `sqlite3BtreeRollback`, `btreeEndTransaction`,
  `sqlite3BtreeTripAllCursors`, `checkActiveVdbeCnt`, `sqlite3VdbeMakeReady`,
  `sqlite3BtreeCommit`, `sqlite3BtreeCommitPhaseTwo`, `rtreeEndTransaction`,
  `rtreeSavepoint`, `nodeAcquire`, `nodeBlobReset`, `rtreeClose`,
  and the `sqlite_dbpage` write path) and compares them
  with `src/zova_sqlite_fingerprints.txt`. CI runs it in the repository job.
  Run it with `--sqlite <new sqlite3.c>` to list what changed.
- **Q3, review.** For every changed item, a written review that S1-S4 still
  hold, recorded in the upgrade's pull request. Only then
  `check-sqlite-internals.py --update` rewrites the fingerprint list.
- **Q4, behaviour.** `zig build test-sqlite-page-apply`, also with
  `-Dsqlite-invariants=true` (adds `SQLITE_DEBUG`; Gate A row A5), and
  `scripts/check-generated-c-sanitizers.sh`:
  - `tests/sqlite_rollback.c`: `zova_rollback` leaves the same behind as
    `ROLLBACK`, also when any of its allocations fails (S4 item 25), and
    `zova_end_reads` ends only a read that nothing needs (S4 item 31), and a
    failed schema change beside a running statement leaves the connection
    usable (S4 item 35);
  - P-R7 byte replay over E2's corpus (page sizes 4096 and 65536 by
    `auto_vacuum` none, incremental and full): after each envelope every
    page equals the source except page 1 bytes 24-27 and 92-99, and
    `integrity_check` passes;
  - write-set exactness: an apply to one attached member starts a write
    transaction and takes the WAL write lock on that member only;
  - cache coherence after `sqlite3_db_release_memory`;
  - refusals: wrong image size, pending-byte page, `temp`, unknown schema,
    page 0, truncation below one page, UPDATE, DELETE, use from a trigger,
    a table outside `temp`, use without registration;
  - injected WAL write, fsync and `SQLITE_FULL` errors at the first, a middle
    and the last write or sync of the commit: the apply fails, nothing is
    published, and the same envelope then applies with byte identity.

  Crash at the B8 points and multi-member visibility need the standby and
  are qualified with #363.
- **Q5, fallback.** If an upgrade fails Q2-Q4 and cannot be qualified, Zova
  stays on the last qualified SQLite, and the private WAL writer (design F3
  approach (c)) becomes the plan, which needs its own maintainer decision
  (O1).
