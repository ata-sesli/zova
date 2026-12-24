// Several writers on a CWAL set (#315): a caller's begin() is optimistic and
// throws ZOVA_CONFLICT when another writer got there first, beginImmediate()
// reserves every member, Zova calls on disjoint members commit at once, and a
// set takes at most 64 read-write handles, pooled or not.

import { afterEach, describe, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { AsyncPool, createStore, Database, ZovaError } from "../js/index.js";

const temporaryDirectories: string[] = [];
const encoder = new TextEncoder();

function directory(): string {
  const created = mkdtempSync(join(tmpdir(), "zova-javascript-writers-"));
  temporaryDirectories.push(created);
  return created;
}

afterEach(() => {
  for (const created of temporaryDirectories.splice(0)) {
    rmSync(created, { force: true, recursive: true });
  }
});

function codeOf(run: () => unknown): string {
  try {
    run();
  } catch (error) {
    expect(error).toBeInstanceOf(ZovaError);
    return (error as ZovaError).code;
  }
  throw new Error("expected a ZovaError");
}

async function asyncCodeOf(run: () => Promise<unknown>): Promise<string> {
  try {
    await run();
  } catch (error) {
    expect(error).toBeInstanceOf(ZovaError);
    return (error as ZovaError).code;
  }
  throw new Error("expected a ZovaError");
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

function putVector(db: Database, id: string): void {
  db.putVector("v", id, new Float32Array([1, 2]));
}

/**
 * A main file with table t, bound to a vector store with collection v and an
 * object store, switched to CWAL; undefined on a library without CWAL.
 */
function cwalSet(): string | undefined {
  const dir = directory();
  const main = join(dir, "main.zova");
  createStore("vector", join(dir, "vectors.zova"));
  createStore("object", join(dir, "objects.zova"));
  const db = Database.createWithOptions(main, { commitProtocol: "plain_wal" });
  try {
    db.bindStore("vector", join(dir, "vectors.zova"));
    db.bindStore("object", join(dir, "objects.zova"));
    db.exec("CREATE TABLE t(x)");
    db.createVectorCollection("v", { dimensions: 2, metric: "l2", elementType: "f32" });
    try {
      db.setCommitProtocol("cwal");
    } catch (error) {
      if (error instanceof ZovaError && error.code === "ZOVA_UNSUPPORTED_ZOVA_VERSION") {
        if (process.env.ZOVA_REQUIRE_CWAL === "1") {
          throw new Error("ZOVA_REQUIRE_CWAL=1, but the native library was built without CWAL");
        }
        return undefined;
      }
      throw error;
    }
  } finally {
    db.close();
  }
  return main;
}

describe("several writers on a CWAL set", () => {
  test("writers on disjoint members commit while another holds a member", () => {
    const path = cwalSet();
    if (path === undefined) return;
    const a = Database.open(path, { busyTimeoutMs: 50 });
    const b = Database.open(path, { busyTimeoutMs: 50 });
    try {
      a.begin();
      a.exec("INSERT INTO t VALUES (1)");
      // a holds the main member; b commits on the vector store meanwhile.
      for (let i = 0; i < 5; i++) putVector(b, `held-${i}`);
      a.rollback();
      expect(count(b, "SELECT count(*) FROM t")).toBe(0n);
    } finally {
      a.close();
      b.close();
    }
  });

  // Closing a write with rows left commits it, and that can fail (#666).
  test.each(["cwal", "plain_wal"])("closing a write early says why it was not saved (%s)", (protocol) => {
    let path = cwalSet();
    if (path === undefined) return;
    if (protocol === "plain_wal") {
      path = join(directory(), "plain.zova");
      Database.createWithOptions(path, { commitProtocol: "plain_wal" }).close();
    }
    const db = Database.open(path);
    try {
      db.exec("PRAGMA foreign_keys = ON; CREATE TABLE p(a PRIMARY KEY); CREATE TABLE c(a REFERENCES p DEFERRABLE INITIALLY DEFERRED)");
      const broken = "INSERT INTO c VALUES (1), (2) RETURNING a";
      const write = db.prepare(broken);
      expect(write.step()).toBe("row");
      expect(codeOf(() => write.close())).toBe("ZOVA_CONSTRAINT");
      expect(write.closed).toBe(true);
      write.close();
      // An error that a step or a reset returned is not thrown again.
      for (const end of ["step", "reset"] as const) {
        const again = db.prepare(broken);
        again.step();
        if (end === "step") again.step();
        expect(codeOf(() => again[end]())).toBe("ZOVA_CONSTRAINT");
        again.close();
      }
      const saved = db.prepare("INSERT INTO c VALUES (NULL), (NULL) RETURNING a");
      expect(saved.step()).toBe("row");
      saved.close();
      expect(count(db, "SELECT count(*) FROM c")).toBe(2n);
    } finally {
      db.close();
    }
  });

  // A statement refused as busy keeps its bindings and its error, runs again
  // from its start, and takes no later write with it (#688).
  test("a refused statement runs again and loses no write", () => {
    const path = cwalSet();
    if (path === undefined) return;
    const a = Database.open(path, { busyTimeoutMs: 50 });
    const b = Database.open(path, { busyTimeoutMs: 50 });
    try {
      const refused = a.prepare("INSERT INTO t VALUES (?), (?) RETURNING x");
      refused.bindInteger(1, 7n);
      refused.bindInteger(2, 8n);
      b.exec("BEGIN IMMEDIATE");
      expect(() => refused.step()).toThrow("database is locked");
      b.exec("COMMIT");
      a.exec("INSERT INTO t VALUES (9)");
      expect(count(b, "SELECT count(*) FROM t WHERE x = 9")).toBe(1n);
      for (const want of [7n, 8n]) {
        expect(refused.step()).toBe("row");
        expect(refused.columnInteger(0)).toBe(want);
      }
      expect(refused.step()).toBe("done");
      b.exec("BEGIN IMMEDIATE");
      expect(codeOf(() => refused.step())).toBe("ZOVA_BUSY");
      b.exec("COMMIT");
      refused.reset();
      refused.close();
      expect(count(b, "SELECT count(*) FROM t")).toBe(3n);
    } finally {
      a.close();
      b.close();
    }
  });

  // A write with rows left keeps its member and is saved at its end, and a
  // write beside an open query is saved at once (#657, #658).
  test("statements that overlap on a handle lose no write", () => {
    const path = cwalSet();
    if (path === undefined) return;
    const a = Database.open(path, { busyTimeoutMs: 50 });
    const b = Database.open(path, { busyTimeoutMs: 50 });
    try {
      const write = a.prepare("INSERT INTO t VALUES (1), (2) RETURNING x");
      expect(write.step()).toBe("row");
      expect(count(a, "SELECT count(*) FROM t")).toBe(2n);
      expect(codeOf(() => b.exec("INSERT INTO t VALUES (9)"))).toBe("ZOVA_BUSY");
      expect(write.step()).toBe("row");
      expect(write.step()).toBe("done");
      write.close();
      b.exec("INSERT INTO t VALUES (3)");

      const query = a.prepare("SELECT x FROM t");
      expect(query.step()).toBe("row");
      a.exec("INSERT INTO t VALUES (4)");
      expect(count(b, "SELECT count(*) FROM t")).toBe(4n);
      putVector(b, "beside");
      query.close();
      expect(count(b, "SELECT count(*) FROM t")).toBe(4n);
    } finally {
      a.close();
      b.close();
    }
  });

  test("a forced conflict throws ZOVA_CONFLICT until the rollback", () => {
    const path = cwalSet();
    if (path === undefined) return;
    const a = Database.open(path);
    const b = Database.open(path);
    try {
      a.begin();
      b.begin();
      a.exec("INSERT INTO t VALUES (1)");
      a.commit();
      expect(codeOf(() => b.exec("INSERT INTO t VALUES (2)"))).toBe("ZOVA_CONFLICT");
      expect(codeOf(() => b.exec("SELECT 1"))).toBe("ZOVA_CONFLICT");
      expect(codeOf(() => b.commit())).toBe("ZOVA_CONFLICT");
      b.rollback();
      b.exec("INSERT INTO t VALUES (2)");
      expect(count(b, "SELECT count(*) FROM t")).toBe(2n);
    } finally {
      a.close();
      b.close();
    }
  });

  test("beginImmediate makes another writer wait, then throw ZOVA_BUSY", () => {
    const path = cwalSet();
    if (path === undefined) return;
    const a = Database.open(path);
    const b = Database.open(path, { busyTimeoutMs: 50 });
    try {
      a.beginImmediate();
      const start = performance.now();
      expect(codeOf(() => b.beginImmediate())).toBe("ZOVA_BUSY");
      expect(performance.now() - start).toBeGreaterThanOrEqual(40);
      expect(codeOf(() => putVector(b, "b"))).toBe("ZOVA_BUSY");
      a.exec("INSERT INTO t VALUES (1)");
      a.commit();
      putVector(b, "b");
    } finally {
      a.close();
      b.close();
    }
  });

  test("the 65th read-write handle throws ZOVA_BUSY", () => {
    const path = cwalSet();
    if (path === undefined) return;
    const writers: Database[] = [];
    try {
      for (let i = 0; i < 64; i++) writers.push(Database.open(path));
      let refusal: unknown;
      try {
        Database.open(path).close();
      } catch (error) {
        refusal = error;
      }
      expect(refusal).toBeInstanceOf(ZovaError);
      expect((refusal as ZovaError).code).toBe("ZOVA_BUSY");
      expect((refusal as ZovaError).message).toContain("64");
      Database.open(path, { readOnly: true }).close();
    } finally {
      for (const db of writers) db.close();
    }
    Database.open(path).close();
  });

  test("a pooled writer's begin is optimistic: its write gets ZOVA_CONFLICT, not a whole-set lock", async () => {
    const path = cwalSet();
    if (path === undefined) return;
    const pool = AsyncPool.open(path, { readerCount: 1, writerCount: 2, busyTimeoutMs: 50 });
    const holder = Database.open(path);
    try {
      expect(pool.writerCount).toBe(2);
      holder.beginImmediate();
      // The pooled writer's BEGIN does not wait; its first write does, and
      // then fails with a conflict instead of a lock error.
      expect(await asyncCodeOf(() => pool.exec("BEGIN; INSERT INTO t VALUES (2); COMMIT;"))).toBe("ZOVA_CONFLICT");
      holder.rollback();
      // The pool rolled the conflicted transaction back when the call returned its writer.
      await pool.exec("BEGIN; INSERT INTO t VALUES (3); COMMIT;");
      expect(await pool.query("SELECT x FROM t")).toEqual([[3n]]);
    } finally {
      holder.close();
      await pool.close();
    }
  });

  test("a pool with several writers runs disjoint writes in parallel", async () => {
    const path = cwalSet();
    if (path === undefined) return;
    // The default busy timeout: either writer may take any call, so the two
    // writers also wait on each other for the same member (two object writes,
    // or two table writes). A 50 ms timeout failed that wait with ZOVA_BUSY on
    // slow CI runners (macOS commits use F_FULLFSYNC). Object writes that
    // needed the main member would still fail, after the timeout, since the
    // holder keeps it until they finish.
    const pool = AsyncPool.open(path, { readerCount: 1, writerCount: 2 });
    const holder = Database.open(path);
    try {
      // While another handle holds the main member, object writes, which
      // touch only the object store, keep committing.
      holder.begin();
      holder.exec("INSERT INTO t VALUES (1)");
      const ids = await Promise.all(Array.from({ length: 10 }, (_, i) => pool.putObject(encoder.encode(`object ${i}`))));
      expect(ids.length).toBe(10);
      holder.rollback();
      // Table writes and object writes run on the two writers at once.
      await Promise.all([
        ...Array.from({ length: 20 }, (_, i) => pool.exec(`INSERT INTO t VALUES (${i})`)),
        ...Array.from({ length: 20 }, (_, i) => pool.putObject(encoder.encode(`more ${i}`))),
      ]);
      expect(await pool.query("SELECT count(*) FROM t")).toEqual([[20n]]);
    } finally {
      holder.close();
      await pool.close();
    }
  });

  test("a plain WAL pool keeps one writer", async () => {
    const path = join(directory(), "plain.zova");
    Database.createWithOptions(path, { commitProtocol: "plain_wal" }).close();
    for (const writerCount of [2, 65]) {
      expect(codeOf(() => AsyncPool.open(path, { writerCount }))).toBe("ZOVA_INVALID_ARGUMENT");
    }
    const pool = AsyncPool.open(path);
    expect(pool.writerCount).toBe(1);
    await pool.close();
  });
});
