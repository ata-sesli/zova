import { afterEach, describe, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { AsyncPool, Database, ZovaError } from "../js/index.js";

const temporaryDirectories: string[] = [];

/** A WAL database with one `records` row. */
function walDatabase(): string {
  const directory = mkdtempSync(join(tmpdir(), "zova-javascript-pool-"));
  temporaryDirectories.push(directory);
  const path = join(directory, "pool.zova");
  // A new database is in WAL mode already.
  const db = Database.create(path);
  db.exec("CREATE TABLE records(id INTEGER PRIMARY KEY, body TEXT NOT NULL)");
  db.exec("CREATE TABLE filler(value INTEGER NOT NULL)");
  db.exec("INSERT INTO records(body) VALUES ('seed')");
  db.close();
  return path;
}

afterEach(() => {
  for (const directory of temporaryDirectories.splice(0)) {
    rmSync(directory, { force: true, recursive: true });
  }
});

describe("AsyncPool", () => {
  test("reads finish on readers while a long write runs on the writer", async () => {
    const pool = AsyncPool.open(walDatabase(), { readerCount: 3 });
    expect(pool.readerCount).toBe(3);
    const finished: string[] = [];
    // One write transaction that takes a while; the reads below do not
    // queue behind it and see the state before it commits.
    const write = pool
      .exec(
        "BEGIN; INSERT INTO records(body) VALUES ('written');" +
          " WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM n WHERE x < 500000)" +
          " INSERT INTO filler SELECT x FROM n; COMMIT;",
      )
      .then(() => {
        finished.push("write");
      });
    const reads = [0, 1, 2].map(() =>
      pool.query("SELECT count(*) FROM records").then((rows) => {
        finished.push("read");
        return rows;
      }),
    );
    for (const rows of await Promise.all(reads)) {
      expect(rows).toEqual([[1n]]);
    }
    await write;
    expect(finished).toEqual(["read", "read", "read", "write"]);
    expect(await pool.query("SELECT count(*) FROM records")).toEqual([[2n]]);
    await pool.close();
  });

  test("writes run in call order and queries bind and return every value type", async () => {
    const pool = AsyncPool.open(walDatabase(), { readerCount: 2 });
    await Promise.all(
      [1, 2, 3, 4, 5].map((value) => pool.exec(`INSERT INTO filler VALUES (${value})`)),
    );
    expect(await pool.query("SELECT group_concat(value, ',') FROM filler ORDER BY rowid")).toEqual([
      ["1,2,3,4,5"],
    ]);
    const blob = new Uint8Array([1, 2, 3]);
    const rows = await pool.query("SELECT ?1, ?2, ?3, ?4, ?5", [null, 7n, 1.5, "text", blob]);
    expect(rows).toEqual([[null, 7n, 1.5, "text", blob]]);
    await expect(pool.query("SELECT * FROM missing")).rejects.toBeInstanceOf(ZovaError);
    await expect(pool.exec("INSERT INTO missing VALUES (1)")).rejects.toBeInstanceOf(ZovaError);
    // A failed write does not block the next one.
    await pool.exec("INSERT INTO filler VALUES (6)");
    await pool.close();
  });

  test("a transaction left open by exec is rolled back", async () => {
    const pool = AsyncPool.open(walDatabase(), { readerCount: 1 });
    await pool.exec("BEGIN; INSERT INTO records(body) VALUES ('abandoned')");
    expect(await pool.query("SELECT count(*) FROM records")).toEqual([[1n]]);
    await pool.exec("INSERT INTO records(body) VALUES ('kept')");
    expect(await pool.query("SELECT count(*) FROM records")).toEqual([[2n]]);
    await pool.close();
  });

  test("objects are written on the writer and read on readers", async () => {
    const pool = AsyncPool.open(walDatabase());
    expect(pool.readerCount).toBe(4);
    const data = new Uint8Array(4096).fill(9);
    const id = await pool.putObject(data);
    const copies = await Promise.all([0, 1, 2, 3].map(() => pool.getObject(id)));
    for (const copy of copies) {
      expect(copy).toEqual(data);
    }
    await pool.close();
  });

  test("refuses in-memory databases and calls after close", async () => {
    expect(() => AsyncPool.open(":memory:")).toThrow(ZovaError);
    expect(() => AsyncPool.open(walDatabase(), { readerCount: 65 })).toThrow(ZovaError);
    const pool = AsyncPool.open(walDatabase(), { readerCount: 1 });
    await pool.close();
    expect(pool.closed).toBe(true);
    await expect(pool.query("SELECT 1")).rejects.toBeInstanceOf(ZovaError);
    await expect(pool.exec("SELECT 1")).rejects.toBeInstanceOf(ZovaError);
  });

  test("pool subscriptions receive notifications committed on the writer", async () => {
    const pool = AsyncPool.open(walDatabase(), { readerCount: 1 });
    const subscription = pool.listen("records");
    expect(() => pool.listen("_zova_reserved")).toThrow(ZovaError);

    expect(subscription.tryReceive()).toBeNull();

    // zova_notify outside a transaction commits at once; raw SQL transaction
    // scopes are refused for notifications.
    await pool.exec(
      "INSERT INTO records(body) VALUES ('announced'); SELECT zova_notify('records', 'inserted')",
    );
    const note = await subscription.tryReceiveAsync();
    expect(note?.payload).toBe("inserted");
    subscription.close();
    expect(subscription.closed).toBe(true);
    await pool.close();
    expect(() => pool.listen("records")).toThrow(ZovaError);
  });
});

describe("Database.hasChanged", () => {
  test("reports commits from another handle", () => {
    const path = walDatabase();
    const db = Database.open(path);
    const other = Database.open(path);
    expect(db.hasChanged()).toBe(true);
    expect(db.hasChanged()).toBe(false);
    other.exec("INSERT INTO records(body) VALUES ('changed')");
    expect(db.hasChanged()).toBe(true);
    expect(db.hasChanged()).toBe(false);
    other.close();
    db.close();
  });
});
