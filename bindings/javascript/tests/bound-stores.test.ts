import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdtempSync, renameSync, rmSync, utimesSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import {
  AsyncDatabase, createStore, Database, dropLostStores, GraphStoreView, ObjectStoreView, relocateStores,
  restoreBackup,
  VectorStoreView, ZovaError,
} from "../js/index.js";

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
  test("relocateStores opens a set whose store file was moved", () => {
    const main = path("main.zova");
    const from = join(main, "..", "images.zova");
    const to = join(main, "..", "moved.zova");
    createStore("object", from);
    const created = Database.create(main);
    created.bindStore("object", from, "images");
    created.close();
    renameSync(from, to);
    expectCode(() => Database.open(main), "ZOVA_NOT_ZOVA_DATABASE");

    expectCode(() => relocateStores(main, [{ role: "object", path: to }]), "ZOVA_BOUND_STORE_NOT_FOUND");
    expectCode(() => relocateStores(main, []), "ZOVA_INVALID_ARGUMENT");
    expect(relocateStores(main, [{ role: "object", name: "images", path: to }])).toEqual([]);
    const db = Database.open(main);
    try {
      expect(db.boundStore("object", "images")?.path).toBe(to);
    } finally {
      db.close();
    }

    // Another modification time than the last close recorded.
    utimesSync(to, 1, 1);
    renameSync(to, from);
    expect(relocateStores(main, [{ role: "object", name: "images", path: from }], { busyTimeoutMs: 10 })).toEqual([0]);
  });

  test("dropLostStores opens a set without the lost store", () => {
    const main = path("main.zova");
    const images = join(main, "..", "images.zova");
    const vectors = join(main, "..", "vectors.zova");
    createStore("object", images);
    createStore("vector", vectors);
    const created = Database.create(main);
    created.bindStore("object", images, "images");
    created.bindStore("vector", vectors);
    created.close();

    const lost = [{ role: "object", name: "images" }] as const;
    const confirmed = { confirmDataLoss: true };
    expectCode(() => dropLostStores(main, lost, confirmed), "ZOVA_BOUND_STORE_EXISTS");
    rmSync(images);
    expectCode(() => Database.open(main), "ZOVA_NOT_ZOVA_DATABASE");
    expectCode(() => dropLostStores(main, lost, { confirmDataLoss: false }), "ZOVA_INVALID_ARGUMENT");
    expectCode(() => dropLostStores(main, [], confirmed), "ZOVA_INVALID_ARGUMENT");
    expectCode(() => dropLostStores(main, [...lost, { role: "object" }], confirmed), "ZOVA_BOUND_STORE_NOT_FOUND");
    const dropped = dropLostStores(main, lost, { confirmDataLoss: true, busyTimeoutMs: 10 });
    expect(dropped.unproven).toEqual([]);
    expect(dropped.stores.map(({ role, name, path }) => ({ role, name, path })))
      .toEqual([{ role: "object", name: "images", path: images }]);
    expectCode(() => dropLostStores(main, lost, confirmed), "ZOVA_BOUND_STORE_NOT_FOUND");
    const db = Database.open(main);
    try {
      expect(db.listStores().map((store) => store.path)).toEqual([vectors]);
    } finally {
      db.close();
    }
  });

  test("dropLostStores resolves a prepared transaction and moves a store", () => {
    const main = path("main.zova");
    const images = join(main, "..", "images.zova");
    const vectors = join(main, "..", "vectors.zova");
    const moved = join(main, "..", "moved.zova");
    createStore("object", images);
    createStore("vector", vectors);
    const xid = new Uint8Array(16).fill(7);
    const created = Database.create(main);
    created.bindStore("object", images);
    created.bindStore("vector", vectors);
    created.beginPreparable({ writes: ["main"] });
    created.exec("create table prepared(v)");
    created.prepareTransaction(xid);
    created.close();
    rmSync(images);
    renameSync(vectors, moved);

    const lost = [{ role: "object" }] as const;
    const options = { confirmDataLoss: true, moves: [{ role: "vector", path: moved }] } as const;
    expectCode(() => dropLostStores(main, lost, options), "ZOVA_BUSY");
    const dropped = dropLostStores(main, lost, { ...options, prepared: [{ xid, decision: "commit" }] });
    expect(dropped.stores.map((store) => store.path)).toEqual([images]);
    expect(dropped.unproven).toEqual([]);
    const db = Database.open(main);
    try {
      expect(db.listStores().map((store) => store.path)).toEqual([moved]);
      expect(db.preparedOutcome(xid)).toBe("committed");
      db.exec("insert into prepared values(1)");
    } finally {
      db.close();
    }
  });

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

  test("named stores are listed and reached through store views", () => {
    const main = path("main.zova");
    const objectsA = join(main, "..", "objects-a.zova");
    const objectsB = join(main, "..", "objects-b.zova");
    const graphs = join(main, "..", "graphs.zova");
    createStore("object", objectsA);
    createStore("object", objectsB);
    createStore("graph", graphs);

    const db = Database.create(main);
    try {
      expectCode(() => db.bindStore("object", objectsA, "Bad-Name"), "ZOVA_INVALID_ARGUMENT");
      db.bindStore("object", objectsA, "images");
      db.bindStore("object", objectsB);
      db.bindStore("graph", graphs, "social");
      expectCode(() => db.bindStore("object", objectsB, "images"), "ZOVA_BOUND_STORE_EXISTS");

      expect(db.listStores()).toEqual([
        { role: "object", name: "images", slot: 1, path: objectsA },
        { role: "object", name: "default", slot: 2, path: objectsB },
        { role: "graph", name: "social", slot: 3, path: graphs },
      ]);
      expect(db.boundStore("object", "images")?.path).toBe(objectsA);
      // The slot tells the two object stores apart in per-member results.
      for (const members of [db.checkpoint(), db.reclaimSpace()]) {
        expect(members.map(({ member, slot }) => [member, slot])).toEqual([
          ["main", 0],
          ["object_store", 1],
          ["object_store", 2],
          ["graph_store", 3],
        ]);
      }

      const images = db.store("objects", "images");
      const inImages = images.putObject(encoder.encode("image bytes"));
      const inDefault = db.putObject(encoder.encode("default bytes"));
      expect(db.hasObject(inImages)).toBe(false);
      expect(images.hasObject(inDefault)).toBe(false);
      expect(images.hasObject(inImages)).toBe(true);

      expect(images).toBeInstanceOf(ObjectStoreView);
      expect(images.kind).toBe("objects");
      expectCode(() => db.createGraph("g"), "ZOVA_BOUND_STORE_NOT_FOUND");
      // A view has only its kind's calls.
      for (const name of ["createGraph", "putVector", "exec", "kvPut", "store"]) {
        expect(name in images).toBe(false);
      }

      images.begin();
      const rolledBack = images.putObject(encoder.encode("rolled back"));
      db.rollback();
      expect(images.hasObject(rolledBack)).toBe(false);

      const social = db.store("graphs", "social");
      expect(social).toBeInstanceOf(GraphStoreView);
      social.createGraph("g");
      expect("putObject" in social).toBe(false);
      expectCode(() => db.store("graphs", "missing"), "ZOVA_BOUND_STORE_NOT_FOUND");
      images.close();
      db.unbindStore("graph", "social");
      expectCode(() => social.createGraph("h"), "ZOVA_BOUND_STORE_NOT_FOUND");
      social.close();
    } finally {
      db.close();
    }
  });
  test("one transaction spans main and two vector stores", () => {
    const imagesPath = path("vectors-images.zova");
    const textPath = path("vectors-text.zova");
    createStore("vector", imagesPath);
    createStore("vector", textPath);
    const db = Database.create(path("main.zova"));
    try {
      db.bindStore("vector", imagesPath, "images");
      db.bindStore("vector", textPath, "text");
      db.exec("create table notes(body text)");
      const images = db.store("vectors", "images");
      const text = db.store("vectors", "text");
      expect(images).toBeInstanceOf(VectorStoreView);
      const options = { dimensions: 2, elementType: "f32", metric: "l2" } as const;
      images.createVectorCollection("c", options);
      text.createVectorCollection("c", options);

      const write = (id: string) => {
        db.exec(`insert into notes values ('${id}')`);
        images.putVector("c", id, new Float32Array([1, 2]));
        text.putVector("c", id, new Float32Array([1, 2]));
      };
      const present = (id: string) => {
        const count = db.prepare(`select count(*) from notes where body = '${id}'`);
        count.step();
        const notes = count.columnInteger(0);
        count.close();
        return [notes === 1n, images.hasVector("c", id), text.hasVector("c", id)];
      };

      images.begin();
      write("kept");
      text.commit();
      expect(present("kept")).toEqual([true, true, true]);

      db.begin();
      write("dropped");
      images.rollback();
      expect(present("dropped")).toEqual([false, false, false]);
      images.close();
      text.close();
    } finally {
      db.close();
    }
  });

  test("a bind with every slot taken fails with ZOVA_BOUND_STORE_LIMIT", () => {
    const stores = Array.from({ length: 31 }, (_, index) => path(`s${index}.zova`));
    for (const store of stores) createStore("object", store);
    const db = Database.create(path("main.zova"));
    try {
      stores.slice(0, 30).forEach((store, index) => db.bindStore("object", store, `s${index}`));
      try {
        db.bindStore("object", stores[30], "s30");
        throw new Error("expected ZOVA_BOUND_STORE_LIMIT");
      } catch (error) {
        expect(error).toBeInstanceOf(ZovaError);
        expect((error as ZovaError).code).toBe("ZOVA_BOUND_STORE_LIMIT");
        expect((error as ZovaError).message).toContain("30 stores");
      }
    } finally {
      db.close();
    }
    // 31 store creations and 30 binds take 20-35 s on the Windows CI runner,
    // too close to the 30 s default of `bun run test`.
  }, 120_000);

  test("storeFiles keeps an application table in an all-default set (#574)", async () => {
    // An all-default set copies into one file, which would drop a table Zova
    // does not own in a store file: the copy refuses it, and storeFiles
    // copies each store into its own file instead.
    const main = path("main.zova");
    const dir = main.slice(0, -"main.zova".length);
    const vectors = `${dir}vectors.zova`;
    const inline = `${dir}inline.zova`;
    createStore("vector", vectors);
    const db = Database.create(main);
    try {
      db.bindStore("vector", vectors);
      db.exec("create table vector_store.ledger (request integer primary key)");
      db.exec("insert into vector_store.ledger values (8), (9)");

      try {
        db.backupTo(inline);
        throw new Error("expected ZOVA_MISUSE");
      } catch (error) {
        expect((error as ZovaError).code).toBe("ZOVA_MISUSE");
        expect((error as ZovaError).message).toContain("ledger");
      }
      expectCode(() => db.compactTo(inline), "ZOVA_MISUSE");
      expect(existsSync(inline)).toBe(false);

      db.backupTo(`${dir}backup.zova`, true, true);
      db.compactTo(`${dir}compact.zova`, true, true);
    } finally {
      db.close();
    }
    expectCode(() => restoreBackup(`${dir}backup.zova`, inline), "ZOVA_MISUSE");
    expect(existsSync(inline)).toBe(false);
    restoreBackup(`${dir}backup.zova`, `${dir}restored.zova`, true, true);
    expectCode(() => Database.restoreBackupToMemory(`${dir}backup.zova`), "ZOVA_MISUSE");

    const asyncDb = await AsyncDatabase.open(main);
    try {
      await asyncDb.backupTo(`${dir}async-backup.zova`, true, undefined, true);
      await asyncDb.compactTo(`${dir}async-compact.zova`, true, undefined, true);
    } finally {
      await asyncDb.close();
    }
    await AsyncDatabase.restoreBackup(`${dir}async-backup.zova`, `${dir}async-restored.zova`, true, true);

    for (const name of ["backup", "compact", "restored", "async-backup", "async-compact", "async-restored"]) {
      expect(existsSync(`${dir}${name}.vectors.default.zova`)).toBe(true);
      const copy = Database.open(`${dir}${name}.zova`);
      try {
        const sum = copy.prepare("select sum(request) from vector_store.ledger");
        sum.step();
        expect(sum.columnInteger(0)).toBe(17n);
        sum.close();
      } finally {
        copy.close();
      }
    }
  });
});
