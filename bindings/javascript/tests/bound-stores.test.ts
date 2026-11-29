import { afterEach, describe, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { createStore, Database, ZovaError } from "../js/index.js";

const temporaryDirectories: string[] = [];

function path(name: string): string {
  const created = mkdtempSync(join(tmpdir(), "zova-javascript-bound-"));
  temporaryDirectories.push(created);
  return join(created, name);
}

afterEach(() => {
  for (const created of temporaryDirectories.splice(0)) {
    rmSync(created, { force: true, recursive: true });
  }
});

function expectCode(run: () => unknown, code: string): void {
  try {
    run();
  } catch (error) {
    expect(error).toBeInstanceOf(ZovaError);
    expect((error as ZovaError).code).toBe(code);
    return;
  }
  throw new Error(`expected ${code}`);
}

const encoder = new TextEncoder();

describe("bound stores", () => {
  test("create, bind, unbind and report an object store", () => {
    const main = path("main.zova");
    const store = join(main, "..", "objects.zova");
    const vectors = join(main, "..", "vectors.zova");

    expectCode(() => createStore("object", join(main, "..", "x.db")), "ZOVA_NOT_ZOVA_PATH");
    createStore("object", store);
    expectCode(() => createStore("object", store), "ZOVA_DESTINATION_EXISTS");
    createStore("vector", vectors);
    expectCode(() => createStore("table" as never, join(main, "..", "t.zova")), "ZOVA_INVALID_ARGUMENT");

    const db = Database.create(main);
    try {
      expect(db.boundStore("object")).toBeNull();
      expectCode(() => db.bindStore("object", vectors), "ZOVA_NOT_ZOVA_DATABASE");

      db.bindStore("object", store);
      const id = db.putObject(encoder.encode("bound bytes"));
      const info = db.boundStore("object");
      expect(info?.path).toBe(store);
      expect(info?.storeId).toHaveLength(64);
      expect(info?.boundSetId).toHaveLength(64);
      expect(typeof info?.epoch).toBe("bigint");

      const writer = db.objectWriter();
      expectCode(() => db.unbindStore("object"), "ZOVA_MISUSE");
      writer.cancel();

      db.begin();
      expectCode(() => db.unbindStore("object"), "ZOVA_OBJECT_TRANSACTION_ACTIVE");
      db.rollback();

      db.unbindStore("object");
      expect(db.hasObject(id)).toBe(false);
      expectCode(() => db.unbindStore("object"), "ZOVA_BOUND_STORE_NOT_FOUND");
      db.bindStore("object", store);
      expect(db.hasObject(id)).toBe(true);
    } finally {
      db.close();
    }

    const reader = Database.open(main, { readOnly: true });
    try {
      expect(reader.boundStore("object")?.path).toBe(store);
      expectCode(() => reader.unbindStore("object"), "ZOVA_READ_ONLY");
    } finally {
      reader.close();
    }
  });

  test("split moves objects into a new store", () => {
    const main = path("main.zova");
    const store = join(main, "..", "objects.zova");
    const db = Database.create(main);
    try {
      const id = db.putObject(encoder.encode("moved"));
      const counts = db.splitStore("object", store);
      expect(counts.objects).toBe(1n);
      expect(counts.chunks >= 1n).toBe(true);
      expect([counts.vectors, counts.nodes, counts.edges]).toEqual([0n, 0n, 0n]);
      expect(db.boundStore("object")?.path).toBe(store);
      expect(db.hasObject(id)).toBe(true);
      expectCode(() => db.splitStore("object", join(main, "..", "again.zova")), "ZOVA_BOUND_STORE_EXISTS");
    } finally {
      db.close();
    }
  });
});
