import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { copyFileSync, existsSync, linkSync, mkdtempSync, readFileSync, rmSync, unlinkSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { AsyncDatabase, createStore, Database, ZovaError } from "../js/index.js";

const temporaryDirectories: string[] = [];

function path(name: string): string {
  const created = mkdtempSync(join(tmpdir(), "zova-javascript-commit-protocol-"));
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
    throw new Error("ZOVA_REQUIRE_CWAL=1, but the native library was built without CWAL");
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

function createPlain(file: string): Database {
  return Database.createWithOptions(file, { commitProtocol: "plain_wal" });
}

describe("checkpoint and commit protocol", () => {
  test("create makes a CWAL set by default and plain WAL on request", () => {
    const defaultFile = path("default.zova");
    const plainFile = path("plain.zova");
    const db = Database.create(defaultFile);
    const defaultProtocol = db.commitProtocol();
    db.kvPut(Buffer.from("n"), Buffer.from("k"), Buffer.from("v"));
    db.close();
    // Only a native library without CWAL creates plain WAL by default.
    if (defaultProtocol === "plain_wal") cwalUnsupported();
    else expect(defaultProtocol).toBe("cwal");
    const plain = createPlain(plainFile);
    expect(plain.commitProtocol()).toBe("plain_wal");
    plain.close();

    for (const [file, expected] of [
      [defaultFile, defaultProtocol],
      [plainFile, "plain_wal"],
    ] as const) {
      const reopened = Database.open(file);
      try {
        expect(reopened.commitProtocol()).toBe(expected);
      } finally {
        reopened.close();
      }
    }
    const bogus = path("bogus.zova");
    expectCode(() => Database.createWithOptions(bogus, { commitProtocol: "none" as never }), "ZOVA_INVALID_ARGUMENT");
    expect(existsSync(bogus)).toBe(false);
  });

  test("a 1.x database is refused with MigrationRequired and left unchanged", () => {
    const file = path("format-15.zova");
    copyFileSync(join(import.meta.dir, "..", "..", "..", "tests", "fixtures", "format-15.zova"), file);
    const before = readFileSync(file);
    const error = expectCode(() => Database.open(file), "ZOVA_MIGRATION_REQUIRED");
    expect(error.message).toContain("this database was created by Zova 1.x; run `zova migrate`");
    expect(readFileSync(file).equals(before)).toBe(true);
  });

  test("checkpoint reports WAL frames per member", () => {
    const db = createPlain(path("checkpoint.zova"));
    try {
      db.exec("pragma journal_mode=delete");
      const [rollback] = db.checkpoint();
      expect(rollback).toEqual({ member: "main", slot: 0, busy: false, walFrames: 0, checkpointedFrames: 0 });
      expectCode(() => db.checkpoint("bogus" as never), "ZOVA_INVALID_ARGUMENT");

      db.exec("pragma journal_mode=wal");
      db.begin();
      expectCode(() => db.checkpoint(), "ZOVA_OBJECT_TRANSACTION_ACTIVE");
      db.rollback();

      db.exec("create table rows(x); insert into rows values(1)");
      const [passive] = db.checkpoint();
      expect(passive.busy).toBe(false);
      expect(passive.walFrames).toBeGreaterThan(0);
      expect(passive.checkpointedFrames).toBe(passive.walFrames);
      expect(db.checkpoint("truncate")[0].walFrames).toBe(0);
    } finally {
      db.close();
    }
  });

  test("a set outside CWAL reports plain WAL", () => {
    const memory = Database.createMemory();
    try {
      expect(memory.commitProtocol()).toBe("plain_wal");
      expect("setJournalMode" in memory).toBe(false);
      expect("journalModes" in memory).toBe(false);
      expectCode(() => memory.setCommitProtocol("none" as never), "ZOVA_INVALID_ARGUMENT");
      // An in-memory database cannot change its protocol.
      let error: ZovaError | undefined;
      try {
        memory.setCommitProtocol("cwal");
      } catch (caught) {
        error = caught as ZovaError;
      }
      expect(error).toBeInstanceOf(ZovaError);
      expect(["ZOVA_MISUSE", "ZOVA_UNSUPPORTED_ZOVA_VERSION"]).toContain(error!.code);
      if (error!.code === "ZOVA_MISUSE") expect(error!.message).toContain("in-memory");
    } finally {
      memory.close();
    }

    const file = path("plain.zova");
    const db = createPlain(file);
    expect(db.commitProtocol()).toBe("plain_wal");
    db.close();
    const reader = Database.open(file, { readOnly: true });
    try {
      expect(reader.commitProtocol()).toBe("plain_wal");
    } finally {
      reader.close();
    }
  });

  test("runs on AsyncDatabase", async () => {
    const db = AsyncDatabase.create(path("async.zova"));
    try {
      const protocol = await db.commitProtocol();
      if (protocol === "plain_wal") cwalUnsupported();
      else expect(protocol).toBe("cwal");
      // A new database is in WAL mode already.
      await db.exec("create table rows(x); insert into rows values(1)");
      const [member] = await db.checkpoint("passive");
      expect(member.walFrames).toBeGreaterThan(0);
    } finally {
      await db.close();
    }
  });

  // Runs against any native library: one built without CWAL
  // refuses both protocols, and a CWAL build switches a set and back.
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
        expectCode(() => db.setCommitProtocol("plain_wal"), "ZOVA_UNSUPPORTED_ZOVA_VERSION");
        cwalUnsupported();
        return;
      }
      // CWAL switches every member to WAL mode itself.
      expect(code).toBe("");
      expect(db.commitProtocol()).toBe("cwal");
      db.exec("create table rows(x)");
      // A CWAL set admits several writers.
      Database.open(file).close();
      db.setCommitProtocol("plain_wal");
      expect(db.commitProtocol()).toBe("plain_wal");
      // Switching back keeps every member in WAL mode.
      expect(count(db, "select count(*) from pragma_journal_mode where journal_mode = 'wal'")).toBe(1n);
    } finally {
      db.close();
    }
  });

  test("set the commit protocol on AsyncDatabase", async () => {
    const db = AsyncDatabase.create(path("async-protocol.zova"));
    try {
      await expect(db.setCommitProtocol("bogus" as never)).rejects.toBeInstanceOf(ZovaError);
      const outcome = await db.setCommitProtocol("cwal").then(
        () => "ok",
        (error: ZovaError) => error.code,
      );
      expect(["ok", "ZOVA_UNSUPPORTED_ZOVA_VERSION"]).toContain(outcome);
      if (outcome === "ok") {
        expect(await db.commitProtocol()).toBe("cwal");
        await db.setCommitProtocol("plain_wal");
        expect(await db.commitProtocol()).toBe("plain_wal");
      } else cwalUnsupported();
    } finally {
      await db.close();
    }
  });

  test("a CWAL set has writers and readers, and switches back", () => {
    const file = path("fresh.zova");
    const db = Database.create(file);
    try {
      // Right after create, with nothing written yet.
      if (!enableCwal(db)) return;
      db.exec("create table rows(x); insert into rows values (1)");
      Database.open(file).close();
      const reader = Database.open(file, { readOnly: true });
      try {
        expect(count(reader, "select count(*) from rows")).toBe(1n);
        expectCode(() => reader.exec("insert into rows values (2)"), "ZOVA_READ_ONLY");
        // Switching back needs the set to itself.
        expectCode(() => db.setCommitProtocol("plain_wal"), "ZOVA_BUSY");
      } finally {
        reader.close();
      }
      db.setCommitProtocol("plain_wal");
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
      if (!enableCwal(db)) return;
    } finally {
      db.close();
    }
    // A member with a second hard link is refused while the link exists.
    linkSync(file, alias);
    const owned = expectCode(() => Database.open(file), "ZOVA_MEMBER_OWNED");
    expect(owned.status).toBe(41);
    expect(owned.message).toContain("hard link");
    unlinkSync(alias);
    const plain = Database.open(file);
    plain.setCommitProtocol("plain_wal");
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
    const repair = expectCode(() => Database.open(file), "ZOVA_COMMIT_SET_NEEDS_REPAIR");
    expect(repair.status).toBe(40);
    expect(repair.message).toContain("zova salvage");
    expectCode(() => Database.open(file, { readOnly: true }), "ZOVA_COMMIT_SET_NEEDS_REPAIR");
  });

  test("CWAL refuses a read-write open past the writer-slot limit with ZOVA_BUSY", () => {
    // A set admits 64 read-write handles; the next read-write open is
    // ZOVA_BUSY with the writer-slot message, and a read-only open works.
    const file = path("writers.zova");
    const writers = [Database.create(file)];
    try {
      if (writers[0].commitProtocol() !== "cwal") {
        cwalUnsupported();
        return;
      }
      while (writers.length < 64) writers.push(Database.open(file));
      const busy = expectCode(() => Database.open(file), "ZOVA_BUSY");
      expect(busy.message).toContain("writer slot is taken");
      Database.open(file, { readOnly: true }).close();
    } finally {
      for (const writer of writers) writer.close();
    }
  });

  test("CWAL commits a transaction across main and a bound store", () => {
    const file = path("main.zova");
    const store = file.replace(/main\.zova$/, "objects.zova");
    createStore("object", store);
    // Bound before the switch; the set changes its members live below.
    const setup = createPlain(file);
    setup.bindStore("object", store);
    setup.close();
    const db = Database.open(file);
    try {
      expect(db.checkpoint().map((member) => member.member)).toEqual(["main", "object_store"]);
      if (!enableCwal(db)) return;
      // The set admits several writers, and changes its members while
      // another handle has it open; that handle sees each change.
      const other = Database.open(file);
      try {
        expect(db.boundStore("object")?.path).toBe(store);
        db.unbindStore("object");
        expect(other.boundStore("object")).toBeNull();
        db.bindStore("object", store);
        expect(other.boundStore("object")?.path).toBe(store);
      } finally {
        other.close();
      }
      // A split with a read-only handle open: at its next read, the reader
      // sees the new store and the object moved into it.
      const split = file.replace(/main\.zova$/, "objects-split.zova");
      const splitReader = Database.open(file, { readOnly: true });
      try {
        db.unbindStore("object");
        expect(splitReader.boundStore("object")).toBeNull();
        const moved = db.putObject(new TextEncoder().encode("moved by the split"));
        expect(db.splitStore("object", split).objects).toBe(1n);
        expect(splitReader.boundStore("object")?.path).toBe(split);
        expect(splitReader.hasObject(moved)).toBe(true);
      } finally {
        splitReader.close();
      }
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
      db.setCommitProtocol("plain_wal");
    } finally {
      db.close();
    }
  });
});
