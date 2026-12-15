import { afterEach, describe, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { AsyncDatabase, Database, ZovaError } from "../js/index.js";

const temporaryDirectories: string[] = [];

function databasePath(): string {
  const created = mkdtempSync(join(tmpdir(), "zova-javascript-tracking-"));
  temporaryDirectories.push(created);
  return join(created, "tracking.zova");
}

afterEach(() => {
  for (const created of temporaryDirectories.splice(0)) {
    rmSync(created, { force: true, recursive: true });
  }
});

function caught(run: () => unknown): ZovaError {
  try {
    run();
  } catch (error) {
    expect(error).toBeInstanceOf(ZovaError);
    return error as ZovaError;
  }
  throw new Error("expected a ZovaError");
}

const budgets = { keys: 1000, bytes: 1 << 20 };

describe("change tracking (#413)", () => {
  test("reads pages in revision order and acknowledges a safe boundary", () => {
    const database = Database.createMemory();
    try {
      database.exec("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)");
      database.trackTable("t", budgets);
      expect(caught(() => database.trackTable("t", budgets)).code).toBe(
        "ZOVA_TRACKING_ALREADY_TRACKED",
      );
      expect(database.trackingStatus("t").consumers).toEqual([]);
      expect(database.registerTrackingConsumer("t", "c")).toBe(0);
      database.exec("INSERT INTO t(id, v) VALUES (1, 'a'), (2, 'b')");
      database.exec("DELETE FROM t WHERE id = 1");
      database.exec("INSERT INTO t(id, v) VALUES (3, 'c')");

      const first = database.readTrackingPage("t", "c", null, { limit: 2 });
      expect(first.columns).toEqual(["id", "v"]);
      expect(first.entries.map((e) => [e.revision, e.key, e.deleted])).toEqual([
        [1, [2n], false],
        [2, [1n], true],
      ]);
      expect(first.entries[0]!.row).toEqual([2n, "b"]);
      expect(first.entries[1]!.row).toBeUndefined();
      expect(first.ackRevision).toBe(2);
      expect(first.head).toBe(3);
      expect(first.reachedHead).toBe(false);

      const second = database.readTrackingPage("t", "c", first.cursor, { keysOnly: true });
      expect(second.entries.map((e) => [e.revision, e.key, e.row, e.deleted])).toEqual([
        [3, [3n], undefined, false],
      ]);
      expect(second.reachedHead).toBe(true);
      expect(second.ackRevision).toBe(3);

      expect(caught(() => database.acknowledgeTracking("t", "c", 4)).code).toBe(
        "ZOVA_INVALID_ARGUMENT",
      );
      database.acknowledgeTracking("t", "c", second.ackRevision);
      const status = database.trackingStatus("t");
      expect(status.table).toBe("t");
      expect(status.head).toBe(3);
      expect(status.physicalPages).toBeUndefined();
      expect(status.budgets).toEqual({
        keys: 1000,
        bytes: 1 << 20,
        retainedMultiplier: 2,
        reclaimableMultiplier: 1,
      });
      expect(status.consumers).toEqual([
        { name: "c", revision: 3, lag: 0, stale: false },
      ]);
      expect(database.trackingStatus("t", true).physicalPages).toBeGreaterThan(0);
    } finally {
      database.close();
    }
  });

  test("refuses stale cursors and reports expiry and orphaning", () => {
    const database = Database.createMemory();
    try {
      database.exec("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)");
      database.trackTable("t", budgets);
      database.registerTrackingConsumer("t", "c");
      database.exec("INSERT INTO t(id, v) VALUES (1, 'a')");
      const cursor = database.readTrackingPage("t", "c").cursor;

      database.registerTrackingConsumer("t", "c");
      expect(caught(() => database.readTrackingPage("t", "c", cursor)).code).toBe(
        "ZOVA_TRACKING_INCARNATION_CHANGED",
      );
      const again = database.readTrackingPage("t", "c").cursor;
      database.resetTracking("t");
      expect(caught(() => database.readTrackingPage("t", "c", again)).code).toBe(
        "ZOVA_TRACKING_INCARNATION_CHANGED",
      );

      database.registerTrackingConsumer("t", "c", { lagLimit: 1 });
      // Two revisions: lag 2 exceeds the limit.
      database.exec("INSERT INTO t(id, v) VALUES (2, 'b')");
      database.exec("INSERT INTO t(id, v) VALUES (3, 'c')");
      while (database.maintainTracking("t")) {}
      expect(database.trackingConsumerExpiry("t", "c")).toBe("lag_limit");
      expect(caught(() => database.readTrackingPage("t", "c")).code).toBe(
        "ZOVA_TRACKING_EXPIRED",
      );

      database.unregisterTrackingConsumer("t", "c");
      expect(caught(() => database.readTrackingPage("t", "c")).code).toBe(
        "ZOVA_TRACKING_CONSUMER_NOT_FOUND",
      );
      expect(() => database.registerTrackingConsumer("t", "c", { lagLimit: -1 })).toThrow();

      database.registerTrackingConsumer("t", "d");
      database.exec("DROP TABLE t");
      expect(caught(() => database.readTrackingPage("t", "d")).code).toBe(
        "ZOVA_TRACKING_ORPHANED",
      );
      expect(database.trackingStatus("t").table).toBeUndefined();
      database.untrackTable("t");
      expect(caught(() => database.trackingStatus("t")).code).toBe("ZOVA_TRACKING_NOT_TRACKED");
    } finally {
      database.close();
    }
  });

  test("refuses writes past the hard limit with backpressure", () => {
    const database = Database.createMemory();
    try {
      database.exec("CREATE TABLE t(id INTEGER PRIMARY KEY)");
      database.trackTable("t", { keys: 1000, bytes: 1 << 20 });
      database.registerTrackingConsumer("t", "c");
      database.setTrackingBudgets("t", { keys: 1, bytes: 1 << 20, retainedMultiplier: 1 });
      // The check looks at the history a write finds: one large commit
      // leaves more to clean up than a commit does, so the next write fails.
      database.exec(
        "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 5000) INSERT INTO t(id) SELECT i FROM n",
      );
      const error = caught(() => database.exec("INSERT INTO t(id) VALUES (9000)"));
      expect(error.code).toBe("ZOVA_TRACKING_BACKPRESSURE");
      expect(database.trackingStatus("t").refused).toBeGreaterThan(0);
    } finally {
      database.close();
    }
  });

  test("a handle opened before tracking records its writes", () => {
    const path = databasePath();
    const first = Database.create(path);
    const second = Database.open(path);
    try {
      first.exec("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)");
      first.trackTable("t", budgets);
      first.registerTrackingConsumer("t", "c");
      second.exec("INSERT INTO t(id, v) VALUES (7, 'x')");
      const page = first.readTrackingPage("t", "c");
      expect(page.entries.map((e) => e.key)).toEqual([[7n]]);
    } finally {
      second.close();
      first.close();
    }
  });

  test("runs on the worker thread pool", async () => {
    const database = AsyncDatabase.create(databasePath());
    try {
      await database.exec("CREATE TABLE t(id INTEGER PRIMARY KEY, v BLOB)");
      await database.trackTable("t", budgets);
      await database.setTrackingBudgets("t", { keys: 2000, bytes: 1 << 20 });
      expect(await database.registerTrackingConsumer("t", "c", { leaseMs: 60_000 })).toBe(0);
      await database.exec("INSERT INTO t(id, v) VALUES (1, x'0102')");
      const page = await database.readTrackingPage("t", "c");
      expect(page.entries[0]!.row).toEqual([1n, new Uint8Array([1, 2])]);
      await database.acknowledgeTracking("t", "c", page.ackRevision);
      expect(await database.trackingConsumerExpiry("t", "c")).toBeNull();
      expect(await database.maintainTracking("t")).toBe(false);
      await database.resetTracking("t");
      const status = await database.trackingStatus("t");
      expect(status.budgets.keys).toBe(2000);
      expect(status.consumers[0]!.stale).toBe(true);
      await database.unregisterTrackingConsumer("t", "c");
      await database.untrackTable("t");
      await expect(database.trackingStatus("t")).rejects.toMatchObject({
        code: "ZOVA_TRACKING_NOT_TRACKED",
      });
    } finally {
      await database.close();
    }
  });
});
