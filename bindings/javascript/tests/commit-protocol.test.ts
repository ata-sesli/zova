import { afterEach, describe, expect, test } from "bun:test";
import { copyFileSync, linkSync, mkdtempSync, readFileSync, rmSync, unlinkSync, writeFileSync } from "node:fs";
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

function count(db: Database, sql: string): bigint {
  const statement = db.prepare(sql);
  try {
    statement.step();
    return statement.columnInteger(0);
  } finally {
    statement.close();
  }
}

describe("checkpoint and commit protocol", () => {
  test("a 1.x database is refused with MigrationRequired and left unchanged", () => {
    const file = path("format-15.zova");
    copyFileSync(join(import.meta.dir, "..", "..", "..", "tests", "fixtures", "format-15.zova"), file);
    const before = readFileSync(file);
    const error = expectCode(() => Database.open(file), "ZOVA_MIGRATION_REQUIRED");
    expect(error.message).toContain("this database was created by Zova 1.x; run `zova migrate`");
    expect(readFileSync(file).equals(before)).toBe(true);
  });

  test("checkpoint reports WAL frames per member", () => {
    const memory = Database.createMemory();
    try {
      const [member] = memory.checkpoint();
      expect(member).toEqual({ member: "main", slot: 0, busy: false, walFrames: 0, checkpointedFrames: 0 });
    } finally {
      memory.close();
    }
    const db = Database.create(path("checkpoint.zova"));
    try {
      expectCode(() => db.checkpoint("bogus" as never), "ZOVA_INVALID_ARGUMENT");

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

  test("runs on AsyncDatabase", async () => {
    const db = AsyncDatabase.create(path("async.zova"));
    try {
      await db.exec("create table rows(x); insert into rows values(1)");
      const [member] = await db.checkpoint("passive");
      expect(member.walFrames).toBeGreaterThan(0);
    } finally {
      await db.close();
    }
  });

  test("a CWAL set has writers and readers", () => {
    const file = path("fresh.zova");
    const db = Database.create(file);
    try {
      db.exec("create table rows(x); insert into rows values (1)");
      Database.open(file).close();
      const reader = Database.open(file, { readOnly: true });
      try {
        expect(count(reader, "select count(*) from rows")).toBe(1n);
        expectCode(() => reader.exec("insert into rows values (2)"), "ZOVA_READ_ONLY");
      } finally {
        reader.close();
      }
      db.exec("insert into rows values (2)");
    } finally {
      db.close();
    }
    // Two read-write handles side by side.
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
    Database.create(file).close();
    // A member with a second hard link is refused while the link exists.
    linkSync(file, alias);
    const owned = expectCode(() => Database.open(file), "ZOVA_MEMBER_OWNED");
    expect(owned.status).toBe(41);
    expect(owned.message).toContain("hard link");
    unlinkSync(alias);
    // The CWAL flag in the header without CWAL's marker tables: a 1.x file
    // with CWAL's application id, in WAL mode.
    copyFileSync(join(import.meta.dir, "..", "..", "..", "tests", "fixtures", "format-15.zova"), file);
    const bytes = readFileSync(file);
    bytes.set([2, 2], 18);
    bytes.writeInt32BE(1514362673, 68);
    writeFileSync(file, bytes);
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
    const setup = Database.create(file);
    setup.bindStore("object", store);
    setup.close();
    const db = Database.open(file);
    try {
      expect(db.checkpoint().map((member) => member.member)).toEqual(["main", "object_store"]);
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
    } finally {
      db.close();
    }
  });
});
