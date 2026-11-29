import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { linkSync, mkdtempSync, rmSync, unlinkSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { AsyncDatabase, createStore, Database, ZovaError } from "../js/index.js";

const temporaryDirectories: string[] = [];

function path(name: string): string {
  const created = mkdtempSync(join(tmpdir(), "zova-javascript-journal-"));
  temporaryDirectories.push(created);
  return join(created, name);
}

afterEach(() => {
  for (const created of temporaryDirectories.splice(0)) {
    rmSync(created, { force: true, recursive: true });
  }
});

function expectCode(run: () => unknown, code: string): ZovaError {
  try {
    run();
  } catch (error) {
    expect(error).toBeInstanceOf(ZovaError);
    expect((error as ZovaError).code).toBe(code);
    return error as ZovaError;
  }
  throw new Error(`expected ${code}`);
}

/**
 * Return false for a library built without CWAL, or fail when
 * ZOVA_REQUIRE_CWAL=1, so that a test's early return cannot pass unnoticed.
 */
function cwalUnsupported(): false {
  if (process.env.ZOVA_REQUIRE_CWAL === "1") {
    throw new Error("ZOVA_REQUIRE_CWAL=1, but the native library was built without -Dexperimental-cwal");
  }
  return false;
}

/** Enable CWAL, or return false on a library built without it. */
function enableCwal(db: Database): boolean {
  try {
    db.setCommitProtocol("cwal");
    return true;
  } catch (error) {
    if (error instanceof ZovaError && error.code === "ZOVA_UNSUPPORTED_ZOVA_VERSION") return cwalUnsupported();
    throw error;
  }
}

function count(db: Database, sql: string): bigint {
  const statement = db.prepare(sql);
  try {
    statement.step();
    return statement.columnInteger(0);
  } finally {
    statement.close();
  }
}

describe("journal mode and checkpoint", () => {
  test("switch, report and checkpoint the set", () => {
    const file = path("journal.zova");
    const db = Database.create(file);
    try {
      expect(db.journalModes()).toEqual([{ member: "main", journalMode: "delete" }]);
      expect(db.setJournalMode("wal")).toEqual([{ member: "main", journalMode: "wal" }]);
      expectCode(() => db.setJournalMode("off"), "ZOVA_INVALID_ARGUMENT");
      expectCode(() => db.setJournalMode("bogus" as never), "ZOVA_INVALID_ARGUMENT");
      expectCode(() => db.checkpoint("bogus" as never), "ZOVA_INVALID_ARGUMENT");

      db.begin();
      expectCode(() => db.setJournalMode("delete"), "ZOVA_OBJECT_TRANSACTION_ACTIVE");
      expectCode(() => db.checkpoint(), "ZOVA_OBJECT_TRANSACTION_ACTIVE");
      db.rollback();

      db.exec("create table rows(x); insert into rows values(1)");
      const [passive] = db.checkpoint();
      expect(passive.journalMode).toBe("wal");
      expect(passive.busy).toBe(false);
      expect(passive.walFrames).toBeGreaterThan(0);
      expect(passive.checkpointedFrames).toBe(passive.walFrames);
      expect(db.checkpoint("truncate")[0].walFrames).toBe(0);
    } finally {
      db.close();
    }

    // WAL is stored in the file.
    const reopened = Database.open(file);
    try {
      expect(reopened.journalModes()[0].journalMode).toBe("wal");
      expect(reopened.setJournalMode("delete")[0].journalMode).toBe("delete");
    } finally {
      reopened.close();
    }
  });

  test("runs on AsyncDatabase", async () => {
    const db = AsyncDatabase.create(path("async.zova"));
    try {
      expect((await db.setJournalMode("wal"))[0].journalMode).toBe("wal");
      expect((await db.journalModes())[0].journalMode).toBe("wal");
      await db.exec("create table rows(x); insert into rows values(1)");
      const [member] = await db.checkpoint("passive");
      expect(member.walFrames).toBeGreaterThan(0);
      await expect(db.setJournalMode("memory")).rejects.toBeInstanceOf(ZovaError);
    } finally {
      await db.close();
    }
  });

  // Runs against any native library: one built without -Dexperimental-cwal
  // refuses both protocols, and a CWAL build switches a WAL set and back.
  test("set the commit protocol, or report an unsupported library", () => {
    const file = path("protocol.zova");
    const db = Database.create(file);
    try {
      expectCode(() => db.setCommitProtocol("bogus" as never), "ZOVA_INVALID_ARGUMENT");
      let code = "";
      try {
        db.setCommitProtocol("cwal");
      } catch (error) {
        expect(error).toBeInstanceOf(ZovaError);
        code = (error as ZovaError).code;
      }
      if (code === "ZOVA_UNSUPPORTED_ZOVA_VERSION") {
        expectCode(() => db.setCommitProtocol("none"), "ZOVA_UNSUPPORTED_ZOVA_VERSION");
        cwalUnsupported();
        return;
      }
      // CWAL needs every member in WAL mode.
      expect(code).toBe("ZOVA_MISUSE");
      db.setJournalMode("wal");
      db.exec("create table rows(x)");
      db.setCommitProtocol("cwal");
      expectCode(() => Database.open(file), "ZOVA_BUSY");
      db.setCommitProtocol("none");
    } finally {
      db.close();
    }
  });

  test("set the commit protocol on AsyncDatabase", async () => {
    const db = AsyncDatabase.create(path("async-protocol.zova"));
    try {
      await expect(db.setCommitProtocol("bogus" as never)).rejects.toBeInstanceOf(ZovaError);
      await db.setJournalMode("wal");
      const outcome = await db.setCommitProtocol("cwal").then(
        () => "ok",
        (error: ZovaError) => error.code,
      );
      expect(["ok", "ZOVA_UNSUPPORTED_ZOVA_VERSION"]).toContain(outcome);
      if (outcome === "ok") await db.setCommitProtocol("none");
      else cwalUnsupported();
    } finally {
      await db.close();
    }
  });

  test("a CWAL set has one writer and readers, and switches back", () => {
    const file = path("fresh.zova");
    const db = Database.create(file);
    try {
      db.setJournalMode("wal");
      // Right after the switch to WAL, with nothing written yet.
      if (!enableCwal(db)) return;
      db.exec("create table rows(x); insert into rows values (1)");
      expectCode(() => Database.open(file), "ZOVA_BUSY");
      const reader = Database.open(file, { readOnly: true });
      try {
        expect(count(reader, "select count(*) from rows")).toBe(1n);
        expectCode(() => reader.exec("insert into rows values (2)"), "ZOVA_READ_ONLY");
        // Switching back needs the set to itself.
        expectCode(() => db.setCommitProtocol("none"), "ZOVA_BUSY");
      } finally {
        reader.close();
      }
      db.setCommitProtocol("none");
      db.exec("insert into rows values (2)");
    } finally {
      db.close();
    }
    // A plain set again: two read-write handles side by side.
    const first = Database.open(file);
    const second = Database.open(file);
    try {
      second.exec("insert into rows values (3)");
      expect(count(first, "select count(*) from rows")).toBe(3n);
    } finally {
      second.close();
      first.close();
    }
  });

  test("CWAL reports MemberOwned and CommitSetNeedsRepair by name", () => {
    const file = path("owned.zova");
    const alias = `${file}.alias`;
    const db = Database.create(file);
    try {
      db.setJournalMode("wal");
      if (!enableCwal(db)) return;
    } finally {
      db.close();
    }
    // A member with a second hard link is refused while the link exists.
    linkSync(file, alias);
    expect(expectCode(() => Database.open(file), "ZOVA_MEMBER_OWNED").status).toBe(41);
    unlinkSync(alias);
    const plain = Database.open(file);
    plain.setCommitProtocol("none");
    plain.close();

    // The CWAL flag in the header without CWAL's marker tables. Written from
    // another process: a CWAL member must not be opened with another SQLite
    // library in this one.
    execFileSync(process.execPath, ["-e", [
      'const { Database } = require("bun:sqlite");',
      "const db = new Database(process.env.ZOVA_TEST_FILE);",
      'db.exec("pragma application_id = 1514362673");',
      'db.exec("pragma wal_checkpoint(truncate)");',
      "db.close();",
    ].join(" ")], { env: { ...process.env, ZOVA_TEST_FILE: file } });
    expect(expectCode(() => Database.open(file), "ZOVA_COMMIT_SET_NEEDS_REPAIR").status).toBe(40);
    expectCode(() => Database.open(file, { readOnly: true }), "ZOVA_COMMIT_SET_NEEDS_REPAIR");
  });

  test("CWAL commits a transaction across main and a bound store", () => {
    const file = path("main.zova");
    const store = file.replace(/main\.zova$/, "objects.zova");
    createStore("object", store);
    const setup = Database.create(file);
    setup.bindStore("object", store);
    setup.close();
    const db = Database.open(file);
    try {
      expect(db.setJournalMode("wal").map((member) => member.member)).toEqual(["main", "object_store"]);
      if (!enableCwal(db)) return;
      // The set has one writer, and its bindings stay fixed while CWAL is on.
      expectCode(() => Database.open(file), "ZOVA_BUSY");
      expect(db.boundStore("object")?.path).toBe(store);
      expectCode(() => db.unbindStore("object"), "ZOVA_MISUSE");
      db.exec("create table rows(x)");
      db.begin();
      db.exec("insert into rows values (1)");
      const kept = db.putObject(new TextEncoder().encode("committed with the row"));
      db.commit();
      db.begin();
      db.exec("insert into rows values (2)");
      const lost = db.putObject(new TextEncoder().encode("rolled back with the row"));
      db.rollback();
      const reader = Database.open(file, { readOnly: true });
      try {
        expect(count(reader, "select count(*) from rows")).toBe(1n);
        expect(new TextDecoder().decode(reader.getObject(kept))).toBe("committed with the row");
        expect(reader.hasObject(lost)).toBe(false);
      } finally {
        reader.close();
      }
      db.setCommitProtocol("none");
    } finally {
      db.close();
    }
  });
});
