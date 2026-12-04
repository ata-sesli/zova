import { afterEach, expect, test } from "bun:test";
import { chmodSync, closeSync, mkdtempSync, openSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { AsyncDatabase, Database, ZovaError } from "../js/index.js";

const temporaryDirectories: string[] = [];

afterEach(() => {
  for (const created of temporaryDirectories.splice(0)) {
    rmSync(created, { force: true, recursive: true });
  }
});

/** Permissions are no barrier to root. */
function canWrite(file: string): boolean {
  try {
    closeSync(openSync(file, "r+"));
    return true;
  } catch {
    return false;
  }
}

// #296: no status for the downgrade; writes fail with ZOVA_READ_ONLY.
test("a read-write open of a main file it cannot write is read-only", async () => {
  const directory = mkdtempSync(join(tmpdir(), "zova-javascript-read-only-"));
  temporaryDirectories.push(directory);
  const file = join(directory, "main.zova");
  const created = Database.create(file);
  created.exec("create table t(x); insert into t values (1)");
  expect(created.isReadOnly()).toBe(false);
  created.close();

  const reader = Database.open(file, { readOnly: true });
  expect(reader.isReadOnly()).toBe(true);
  reader.close();

  // Windows does not classify a read-only main file yet (#304).
  if (process.platform === "win32") return;
  chmodSync(file, 0o444);
  try {
    if (canWrite(file)) return;
    const db = Database.open(file);
    try {
      expect(db.isReadOnly()).toBe(true);
      expect(() => db.exec("insert into t values (2)")).toThrow(ZovaError);
      try {
        db.exec("insert into t values (2)");
      } catch (error) {
        expect((error as ZovaError).code).toBe("ZOVA_READ_ONLY");
      }
    } finally {
      db.close();
    }
    const asyncDb = AsyncDatabase.open(file);
    try {
      expect(await asyncDb.isReadOnly()).toBe(true);
    } finally {
      await asyncDb.close();
    }
  } finally {
    chmodSync(file, 0o644);
  }
});
