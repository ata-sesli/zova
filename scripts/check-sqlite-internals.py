#!/usr/bin/env python3
"""Q2 of src/zova_sqlite_inventory.md: fingerprint the SQLite internals that
src/zova_sqlite.c depends on.

Hashes the exact text of each S1/S2 item and of the code the S4 behaviour
items describe, taken from the bundled amalgamation, and compares the hashes
with the committed list src/zova_sqlite_fingerprints.txt. Any difference
means the amalgamation changed under the page module: the inventory must be
reviewed again (Q3) before the list is updated with --update.

Also checks that no new code steps a statement past zova_step (RAW_CALLS), or
prepares one past zova_prepare (RAW_PREPARES).

    python3 scripts/check-sqlite-internals.py            # check
    python3 scripts/check-sqlite-internals.py --update   # rewrite the list
    python3 scripts/check-sqlite-internals.py --sqlite vendor/sqlite3.x/sqlite3.c
"""

import argparse
import hashlib
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_SQLITE = ROOT / "vendor" / "sqlite3.55.0" / "sqlite3.c"
FINGERPRINTS = ROOT / "src" / "zova_sqlite_fingerprints.txt"

# (kind, name, inventory item). Functions and structs are hashed from their
# first definition to their closing brace; macros and typedefs hash every
# definition line of that name; opcodes hash their case in sqlite3VdbeExec.
ITEMS = [
    # S1: internal functions the module calls.
    ("function", "sqlite3FindDbName", "S1"),
    ("function", "sqlite3BtreeBeginTrans", "S1, S4.8"),
    ("function", "sqlite3BtreePager", "S1"),
    ("function", "sqlite3BtreeGetPageSize", "S1"),
    ("function", "sqlite3BtreeEnter", "S1"),
    ("function", "sqlite3BtreeLeave", "S1"),
    ("function", "sqlite3PagerGet", "S1"),
    ("function", "sqlite3PagerWrite", "S1, S4.3"),
    ("function", "sqlite3PagerGetData", "S1"),
    ("function", "sqlite3PagerUnref", "S1"),
    ("function", "sqlite3PagerPagecount", "S1"),
    ("function", "sqlite3PagerTruncateImage", "S1"),
    ("function", "pageReinit", "S1, S4.21"),
    ("function", "btreeSetNPage", "S1, S4.21"),
    ("function", "sqlite3BtreeTxnState", "S1"),
    # S2: structures and macros the module reads.
    ("typedef", "Pgno", "S2"),
    ("struct", "Db", "S2: sqlite3.aDb[].pBt"),
    ("struct", "sqlite3", "S2: sqlite3.aDb, nDb"),
    ("struct", "Btree", "S2: Btree.pBt, inTrans"),
    ("struct", "BtShared", "S2: BtShared.pageSize, pPage1, nPage"),
    ("struct", "MemPage", "S4.7: decoded page state"),
    ("macro", "PENDING_BYTE_PAGE", "S2"),
    ("macro", "PENDING_BYTE", "S2"),
    ("macro", "SQLITE_NOMEM_BKPT", "S2"),
    # S4: the commit path the module relies on.
    ("function", "vdbeCommit", "S4.1, S4.2, S4.38"),
    ("function", "sqlite3VtabSync", "S4.1, S4.38"),
    ("function", "sqlite3BtreeCommitPhaseOne", "S1, S4.1, S4.38"),
    ("function", "autoVacuumCommit", "S4.6"),
    ("function", "sqlite3PagerCommitPhaseOne", "S4.4"),
    ("function", "pagerWalFrames", "S4.4"),
    ("function", "pager_write_changecounter", "S4.5"),
    ("function", "walFrames", "S4.4, S4.41"),
    ("function", "walWriteOneFrame", "S4.4, S4.32"),
    ("function", "sqlite3WalBeginWriteTransaction", "S4.8, S4.41"),
    ("function", "btreeInitPage", "S4.7"),
    ("function", "sqlite3_db_release_memory", "S4.7"),
    ("function", "walRestartLog", "G1, S4.41"),
    ("function", "walCheckpoint", "G1: checkpoint reset, S4.41"),
    ("struct", "WalIndexHdr", "R1: wal-index header, S4.41"),
    # Change capture (#408): the parsed-schema helpers, S1/S2 and S4.11-14.
    ("function", "sqlite3HashFind", "S1: capture helpers"),
    ("function", "sqlite3PrimaryKeyIndex", "S1, S4.14"),
    ("function", "sqlite3StrICmp", "S1, S4.13"),
    ("struct", "Hash", "S2: Schema hashes"),
    ("struct", "HashElem", "S2: Schema hashes"),
    ("macro", "sqliteHashFirst", "S2"),
    ("macro", "sqliteHashNext", "S2"),
    ("macro", "sqliteHashData", "S2"),
    ("struct", "Schema", "S2: schema_cookie, tblHash, trigHash"),
    ("struct", "Table", "S2: zName, pTrigger, pIndex, iPKey, eTabType, tabFlags"),
    ("struct", "Trigger", "S2: zName, table, pTabSchema, bReturning, pNext"),
    ("struct", "Index", "S2: aiColumn, nKeyCol, idxType, pNext"),
    ("macro", "IsOrdinaryTable", "S2"),
    ("macro", "HasRowid", "S2"),
    ("macro", "IsPrimaryKeyIndex", "S2"),
    ("opcode", "OP_SetCookie", "S4.11, S4.29"),
    ("function", "sqlite3FinishTrigger", "S4.12"),
    ("function", "sqlite3CodeRowTrigger", "S4.12"),
    ("function", "sqlite3TriggerList", "S4.13"),
    # TEMP writes (#654): a compiled statement's program, S1/S2 and S4.16-18.
    ("function", "sqlite3Reprepare", "S1, S4.18"),
    ("struct", "Vdbe", "S2: db, aOp, nOp, expired, eVdbeState, pProgram; S4.27: cacheCtr; S4.28: usesStmtJournal, rc, errorAction, nChange; S4.29: pFrame"),
    ("struct", "VdbeFrame", "S2, S4.29"),
    ("macro", "VDBE_READY_STATE", "S2"),
    ("struct", "VdbeOp", "S2: opcode, p4type, p1, p2, p4"),
    ("struct", "SubProgram", "S2: aOp, nOp, pNext"),
    ("macro", "P4_FUNCDEF", "S2, S4.17"),
    ("macro", "P4_FUNCCTX", "S2, S4.17"),
    ("struct", "sqlite3_context", "S2: pFunc"),
    ("struct", "FuncDef", "S2: funcFlags"),
    ("macro", "SQLITE_FUNC_BUILTIN", "S2, S4.17"),
    ("function", "sqlite3FinishCoding", "S4.16, S4.27"),
    ("opcode", "OP_Transaction", "S4.16, S4.21, S4.30, S4.33"),
    ("function", "sqlite3VdbeLinkSubProgram", "S4.17"),
    ("function", "sqlite3CreateFunc", "S4.17"),
    # Savepoints (#732): whether a RELEASE ends the transaction.
    ("struct", "Savepoint", "S2: zName, pNext"),
    ("opcode", "OP_Savepoint", "S4.19"),
    # Commit markers (#659): the change counts.
    ("function", "sqlite3VdbeSetChanges", "S4.20"),
    # Cleanup rollbacks (#837): what ROLLBACK does.
    ("function", "sqlite3RollbackAll", "S1, S4.25, S4.28, S4.29, S4.36"),
    ("function", "sqlite3VdbeHalt", "S1, S4.25, S4.28, S4.29"),
    ("function", "sqlite3CloseSavepoints", "S1, S4.25"),
    ("function", "sqlite3OomClear", "S1"),
    ("macro", "VDBE_RUN_STATE", "S2"),
    ("opcode", "OP_AutoCommit", "S4.25, S4.26"),
    ("function", "sqlite3BtreeRollback", "S1, S4.25, S4.38"),
    ("function", "sqlite3BtreeTripAllCursors", "S4.25"),
    ("function", "btreeEndTransaction", "S4.25, S4.38"),
    ("function", "checkActiveVdbeCnt", "S4.25"),
    # Writes that are open together, and a BEGIN beside one (#839, #841).
    ("function", "sqlite3VdbeCloseStatement", "S4.26, S4.27, S4.30"),
    ("function", "sqlite3VdbeCloseStatementIfNeeded", "S4.26, S4.28"),
    ("function", "sqlite3Error", "S1"),
    ("function", "sqlite3ErrStr", "S1, S4.33"),
    ("macro", "VDBE_HALT_STATE", "S2, S4.33"),
    ("opcode", "OP_ResultRow", "S4.27, S4.28"),
    ("function", "sqlite3VdbeRewind", "S4.27: Vdbe.cacheCtr"),
    ("function", "sqlite3Step", "S4.27: Vdbe.pResultRow; S4.28, S4.29"),
    ("function", "sqlite3VdbeReset", "S4.27: Vdbe.pResultRow; S4.28, S4.31"),
    ("function", "sqlite3VdbeMakeReady", "S4.28: Vdbe.usesStmtJournal; S4.30"),
    ("macro", "OE_Fail", "S2, S4.28"),
    # A write that everything was rolled back under (#859). OP_OpenRead and
    # OP_OpenWrite share the code of OP_ReopenIdx.
    ("opcode", "OP_ReopenIdx", "S4.29: Vdbe.expired"),
    ("opcode", "OP_TypeCheck", "S4.29: Vdbe.expired"),
    ("opcode", "OP_Insert", "S4.29: Vdbe.expired"),
    ("opcode", "OP_Delete", "S4.29: Vdbe.expired"),
    ("opcode", "OP_IdxDelete", "S4.29: Vdbe.expired"),
    ("opcode", "OP_VUpdate", "S4.29"),
    ("opcode", "OP_Clear", "S4.29"),
    ("opcode", "OP_ParseSchema", "S4.29"),
    ("opcode", "OP_VRename", "S4.29: Vdbe.expired"),
    # What a write's trigram functions change (#844, #857).
    ("function", "sqlite3VdbeAddFunctionCall", "S4.30"),
    ("function", "sqlite3VtabSavepoint", "S1, S4.30"),
    ("function", "sqlite3VtabBegin", "S4.30"),
    ("function", "sqlite3BtreeBeginStmt", "S1, S4.30, S4.37"),
    ("function", "sqlite3PagerOpenSavepoint", "S4.30"),
    ("function", "pagerOpenSavepoint", "S4.30"),
    # Reads that nothing needs (#871): what keeps one, and what ends it.
    ("function", "sqlite3BtreeCommit", "S1, S4.31"),
    ("function", "sqlite3BtreeCommitPhaseTwo", "S1, S4.31, S4.38"),
    ("function", "rtreeEndTransaction", "S4.31"),
    ("function", "rtreeSavepoint", "S4.31"),
    ("function", "nodeAcquire", "S4.31"),
    ("function", "nodeBlobReset", "S1, S4.31"),
    ("function", "rtreeClose", "S4.31"),
    ("struct", "Rtree", "S2: pNodeBlob, nCursor, inWrTrans"),
    ("struct", "VTable", "S2: pMod, pVtab"),
    # A schema change that failed beside a running statement (#924).
    ("function", "sqlite3ResetOneSchema", "S4.35"),
    ("function", "sqlite3VdbeSchemaInUse", "S4.35"),
    ("function", "schemaIsValid", "S4.35"),
    ("function", "sqlite3SchemaClear", "S1, S4.35"),
    ("function", "sqlite3ExpireStmtsUsingSchema", "S1, S4.35"),
    ("function", "sqlite3BtreeGetMeta", "S1"),
    ("function", "sqlite3VdbeDisplayP4", "S4.35"),
    ("struct", "Incrblob", "S4.35: pTab"),
    ("macro", "DB_ResetWanted", "S2, S4.35"),
    # A write that goes on after a rollback under it (#883).
    ("function", "fts5RollbackMethod", "S1, S4.36"),
    ("function", "sqlite3Fts5IndexRollback", "S4.36"),
    # Full-text terms that a failed flush keeps (#869).
    ("function", "fts5SavepointMethod", "S1, S4.37"),
    ("function", "fts5ReleaseMethod", "S1, S4.37"),
    ("function", "fts5RollbackToMethod", "S4.37"),
    ("function", "sqlite3Fts5FlushToDisk", "S4.37"),
    ("function", "sqlite3Fts5IndexBeginWrite", "S4.37"),
    ("function", "sqlite3Fts5StorageSync", "S4.37"),
    ("function", "fts5IndexCloseReader", "S1, S4.37"),
    ("function", "fts5StructureInvalidate", "S1, S4.37"),
    ("function", "sqlite3BtreeSavepoint", "S1, S4.37"),
    ("struct", "Fts5FullTable", "S2: p, pStorage, iSavepoint"),
    ("struct", "Fts5Storage", "S2: pIndex, bTotalsValid"),
    ("struct", "Fts5Index", "S2: rc, flushRc, bInSync, nPendingData, nContentlessDelete, iWriteRowid, bDelete"),
    ("struct", "Fts5Config", "S2: db, zDb, pzErrmsg"),
    ("struct", "Module", "S2: pModule"),
    # TEMP in a prepare (#881).
    ("function", "sqlite3ExpirePreparedStatements", "S1, S4.38"),
    ("function", "sqlite3ResetAllSchemasOfConnection", "S1, S4.38"),
    # The texts of a row in a UTF-16 database (#912).
    ("macro", "ENC", "S2, S4.39"),
    ("function", "sqlite3ApiExit", "S1, S4.39"),
    ("struct", "sqlite3_value", "S2: flags, enc"),
    # Statements whose commits share a sync (#953).
    ("struct", "KeyInfo", "S2, S4.40: nAllField, aColl"),
    ("struct", "CollSeq", "S2, S4.40: xCmp"),
    ("macro", "P4_COLLSEQ", "S2, S4.40"),
    ("macro", "P4_KEYINFO", "S2, S4.40"),
    ("macro", "PAGER_SYNCHRONOUS_FULL", "S2, S4.40"),
    ("function", "sqlite3BinaryCompare", "S2, S4.40"),
    ("function", "nocaseCollatingFunc", "S2, S4.40"),
    ("function", "rtrimCollFunc", "S2, S4.40"),
    # A write after the WAL was emptied under its transaction (#955).
    ("struct", "Pager", "S2, S4.41: pWal"),
    ("struct", "Wal", "S2, S4.41: readLock, hdr"),
    ("function", "walFindFrame", "S4.41"),
    ("function", "walRestartHdr", "S4.41"),
    ("function", "walIndexRecover", "S4.41"),
    ("function", "walTryBeginRead", "S4.41"),
    # The module is a copy of sqlite_dbpage's write path.
    ("function", "dbpageBeginTrans", "dbpage"),
    ("function", "dbpageUpdate", "dbpage"),
    ("function", "dbpageBegin", "dbpage"),
    ("function", "dbpageSync", "dbpage"),
    ("function", "dbpageRollbackTo", "dbpage"),
]


# S4 items 26 and 27: the functions that call sqlite3_step or sqlite3_exec
# themselves, not through zova_step or zova_exec (#839, #841). Each statement
# only reads, or ends before anything else runs on its connection. Do not add
# one that begins a transaction, or that can wait between two rows while
# another statement runs.
# The first word says who notices if such a statement ends the caller's
# transaction, as an I/O error or a full disk does (#849):
WHERE = {
    "private": "nobody has to: the connection is not the caller's",
    "own": "the call that runs it: the transaction is its own, or it ends the caller's whatever its result",
    "statement": "the look after the caller's statement, in which it runs",
    "checked": "`Before` in sqlite.zig, around the call",
}
RAW_CALLS = {
    "src/zova_sqlite.c": {
        "zova_step": ("checked", "the step itself"),
        "zovaStepRow": ("checked", "the step itself"),
        "zova_page_apply_register": ("own", "creates a virtual table, ends in the call; for a standby's applier and a resolution"),
    },
    "src/sqlite.zig": {
        "settle": ("own", "a rollback, which ends every statement's savepoint"),
    },
    "src/change_tracking.zig": {
        "adopt": ("statement", "reads"),
    },
    # Inside a tracked write or a commit; a page read in the caller's
    # transaction runs them through `Tracker.flushPending`.
    "src/change_tracking_acc.zig": {
        "overHardLimit": ("statement", "reads"),
        "write": ("checked", "reads, and an insert whose rows are read in one loop"),
        "join": ("statement", "one insert, ends in the call"),
        "done": ("checked", "one write, ends in the call"),
        "exec": ("checked", "a savepoint around a flush, which SQLite refuses beside an open write"),
    },
    "src/online_index.zig": {
        "setImposter": ("own", "a table in memory only, ends in the call"),
    },
    "src/replication_standby.zig": {
        "storeIdIn": ("private", "reads"),
        "promotedOverrides": ("private", "reads"),
        "readerResolver": ("private", "reads"),
        "memberMarker": ("private", "reads"),
        "stepInsert": ("private", "one insert on the applier's connection, ends in the call"),
        "queryInt": ("private", "reads"),
    },
    "src/cwal/cwal.zig": {
        "ownMember": ("private", "a pragma and a read"),
        "markerIn": ("private", "reads"),
        "pageCount": ("own", "reads, in a cut or a resolution"),
        "pageSize": ("own", "reads, in a cut"),
        "queryIs": ("own", "reads, in a begin or a commit"),
        "queryU64": ("own", "reads, in a begin or a commit"),
        "restoreMarker": ("private", "one write"),
        "abandonBegin": ("own", "a rollback, which ends every statement's savepoint"),
        # Also the lookup of `recordedPreparedOutcome`.
        "outcomeStep": ("checked", "one read or write, ends in the call"),
        "applyPrepared": ("own", "inserts that end in the call"),
        "applyImages": ("own", "inserts that end in the call"),
    },
    "src/database/cwal_set.zig": {
        "readStoreId": ("own", "reads, in `prepareTransaction`"),
        "resolveMembers": ("own", "reads, in a begin or an open"),
        "overrideRow": ("own", "reads"),
    },
    "bindings/wasm/native/bridge.c": {
        "recover_main": ("private", "reads"),
        "zw_migrate_publish": ("private", "pragmas"),
        "call_maintenance": ("private", "pragmas"),
    },
}

# S4 item 35: the functions that may call sqlite3_prepare themselves.
RAW_PREPARES = {
    ("src/zova_sqlite.c", "zova_prepare"),
    # A private connection that runs one read.
    ("bindings/wasm/native/bridge.c", "recover_main"),
}


def raw_calls(names):
    """The functions outside tests that call a function of `names`."""
    zig = re.compile(r"\s*(?:pub |export |inline |extern )*fn (\w+)\(")
    native = re.compile(r"(?!typedef|#)\w[\w *]*?\b(\w+)\([^;]*$")
    call = re.compile(r"\b(?:" + names + r")\(")
    found = set()
    files = [p for p in (ROOT / "src").rglob("*") if p.suffix in (".zig", ".c")]
    files += (ROOT / "bindings" / "wasm" / "native").glob("*.c")
    for path in files:
        name = path.relative_to(ROOT).as_posix()
        if "test" in name:
            continue
        inside = []
        for line in path.read_text(encoding="utf-8").splitlines():
            indent = len(line) - len(line.lstrip())
            head = (zig if path.suffix == ".zig" else native).match(line)
            if head:
                inside = [f for f in inside if f[0] < indent] + [(indent, head.group(1))]
            elif call.search(line) and not line.lstrip().startswith(("//", "*", "/*")):
                found.add((name, ["(no function)", *(f[1] for f in inside if f[0] < indent)][-1]))
    return found


def extract_function(lines, name):
    start = re.compile(r"^(SQLITE_PRIVATE |SQLITE_API |static )[^;(]*\b" + re.escape(name) + r"\(")
    for i, line in enumerate(lines):
        if not start.match(line):
            continue
        # A prototype ends with ';' before any '{'.
        j = i
        while "{" not in lines[j] and not lines[j].rstrip().endswith(";"):
            j += 1
        if "{" not in lines[j]:
            continue
        while lines[j] != "}":
            j += 1
        return lines[i : j + 1]
    return None


def extract_struct(lines, name):
    head = "struct " + name + " {"
    for i, line in enumerate(lines):
        if line.strip() == head and not line.startswith(" "):
            j = i
            while not lines[j].startswith("};"):
                j += 1
            return lines[i : j + 1]
    return None


def extract_defines(lines, name):
    pattern = re.compile(r"^#\s*define\s+" + re.escape(name) + r"\b")
    found = [line for line in lines if pattern.match(line)]
    return found or None


def extract_typedef(lines, name):
    pattern = re.compile(r"^typedef\s.*\b" + re.escape(name) + r";")
    found = [line for line in lines if pattern.match(line)]
    return found or None


def extract_opcode(lines, name):
    head = "case " + name + ": {"
    for i, line in enumerate(lines):
        if line.split("/*")[0].rstrip() == head:
            j = i
            while lines[j] != "}":
                j += 1
            return lines[i : j + 1]
    return None


EXTRACT = {
    "opcode": extract_opcode,
    "function": extract_function,
    "struct": extract_struct,
    "macro": extract_defines,
    "typedef": extract_typedef,
}


def fingerprints(sqlite_c):
    lines = sqlite_c.read_text(encoding="utf-8", errors="surrogateescape").split("\n")
    out = []
    missing = []
    for kind, name, item in ITEMS:
        text = EXTRACT[kind](lines, name)
        if text is None:
            missing.append(f"{kind} {name}")
            continue
        digest = hashlib.sha256("\n".join(text).encode("utf-8", "surrogateescape")).hexdigest()
        out.append((f"{kind} {name}", digest, item))
    return out, missing


def read_list(path):
    entries = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line or line.startswith("#"):
            continue
        kind, name, digest = line.split()[:3]
        entries[f"{kind} {name}"] = digest
    return entries


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--sqlite", type=Path, default=DEFAULT_SQLITE)
    parser.add_argument("--update", action="store_true")
    args = parser.parse_args()

    listed = {(name, function) for name, functions in RAW_CALLS.items() for function in functions}
    found = raw_calls("sqlite3_step|sqlite3_exec")
    prepares = raw_calls(r"sqlite3_prepare\w*")
    for name, function in sorted(found - listed):
        print(f"{name}: {function} calls sqlite3_step or sqlite3_exec; use zova_step, or see RAW_CALLS", file=sys.stderr)
    for name, function in sorted(listed - found):
        print(f"{name}: {function} makes no raw call any more; remove it from RAW_CALLS", file=sys.stderr)
    unanswered = [f"{name}: {function}" for name, functions in RAW_CALLS.items() for function, (where, _) in functions.items() if where not in WHERE]
    for entry in unanswered:
        print(f"{entry}: who notices a lost transaction? See WHERE", file=sys.stderr)
    for name, function in sorted(prepares ^ RAW_PREPARES):
        print(f"{name}: {function} calls sqlite3_prepare; use zova_prepare, or see RAW_PREPARES", file=sys.stderr)
    if found != listed or unanswered or prepares != RAW_PREPARES:
        return 1

    current, missing = fingerprints(args.sqlite)
    if missing:
        for entry in missing:
            print(f"not found in {args.sqlite}: {entry}", file=sys.stderr)
        print("Q2: SQLite internals changed shape; review zova_sqlite_inventory.md (Q3)", file=sys.stderr)
        return 1

    if args.update:
        with FINGERPRINTS.open("w", encoding="utf-8") as f:
            f.write("# Q2 fingerprints of the SQLite internals src/zova_sqlite.c depends on.\n")
            f.write("# Written by scripts/check-sqlite-internals.py --update after a Q3 review;\n")
            f.write("# see src/zova_sqlite_inventory.md. Columns: kind, name, sha256, item.\n")
            for key, digest, item in current:
                f.write(f"{key} {digest} {item}\n")
        print(f"wrote {len(current)} fingerprints to {FINGERPRINTS.relative_to(ROOT)}")
        return 0

    expected = read_list(FINGERPRINTS)
    changed = [key for key, digest, _ in current if expected.get(key) != digest]
    stale = sorted(set(expected) - {key for key, _, _ in current})
    for key in changed:
        print(f"changed: {key}", file=sys.stderr)
    for key in stale:
        print(f"listed but not checked: {key}", file=sys.stderr)
    if changed or stale:
        print("Q2: SQLite internals changed; review zova_sqlite_inventory.md (Q3) before --update", file=sys.stderr)
        return 1
    print(f"Q2: {len(current)} SQLite internals match {FINGERPRINTS.relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
