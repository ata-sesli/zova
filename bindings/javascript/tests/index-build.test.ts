import { afterEach, describe, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { AsyncDatabase, Database, IndexBuildRefusedError, ZovaError } from "../js/index.js";

const temporaryDirectories: string[] = [];

function databasePath(): string {
  const created = mkdtempSync(join(tmpdir(), "zova-javascript-index-build-"));
  temporaryDirectories.push(created);
  return join(created, "index-build.zova");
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

function fill(rows: number, distinct: number): string {
  return (
    "CREATE TABLE t(id INTEGER PRIMARY KEY, v INTEGER); " +
    `WITH RECURSIVE s(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM s WHERE i < ${rows}) ` +
    `INSERT INTO t SELECT i, i % ${distinct} FROM s`
  );
}

describe("online index builds (#419)", () => {
  test("a build steps, resumes after close, and blocks the database's close", () => {
    const path = databasePath();
    const database = Database.create(path);
    try {
      database.exec(fill(10_000, 97));
      const build = database.startIndexBuild("CREATE INDEX ix ON t(v)");
      expect(build).not.toBeNull();
      expect(build!.step()).toBe(false);
      const progress = build!.progress();
      expect(progress.phase).toBe("building");
      expect(progress.runTotal).toBe(10_000);
      expect(build!.violation()).toBeNull();
      expect(caught(() => database.close()).code).toBe("ZOVA_MISUSE");
      build!.close();
      build!.close();
      expect(build!.closed).toBe(true);
      expect(caught(() => build!.step()).code).toBe("ZOVA_MISUSE");

      const status = database.indexBuildStatus("ix");
      expect(status?.state).toBe("incomplete");
      expect(status?.table).toBe("t");
      expect(status?.batches).toBe(1);
      expect(database.indexBuildStatus("nothing")).toBeNull();
      expect(caught(() => database.startIndexBuild("CREATE INDEX ix ON t(id)")).code).toBe(
        "ZOVA_INDEX_EXISTS",
      );
      expect(database.startIndexBuild("CREATE INDEX IF NOT EXISTS ix ON t(id)")).toBeNull();

      const resumed = database.resumeIndexBuild("ix");
      resumed.run();
      expect(resumed.progress().phase).toBe("done");
      resumed.close();
      expect(database.indexBuilds()).toEqual([]);
    } finally {
      database.close();
    }
  });

  test("refusals name the key and leave nothing", () => {
    const database = Database.createMemory();
    try {
      database.exec(fill(100, 50));
      expect(
        caught(() => database.startIndexBuild("CREATE INDEX ix ON t(v)", { maxDutyPercent: 101 }))
          .code,
      ).toBe("ZOVA_INVALID_ARGUMENT");
      const refused = caught(() => database.startIndexBuild("CREATE UNIQUE INDEX ux ON t(v)"));
      expect(refused).toBeInstanceOf(IndexBuildRefusedError);
      expect(refused.code).toBe("ZOVA_CONSTRAINT");
      expect((refused as IndexBuildRefusedError).violation).toEqual({ at: "early", key: ["0"] });
      expect(database.indexBuilds()).toEqual([]);

      database.exec("CREATE TABLE u(id INTEGER PRIMARY KEY, v INTEGER); INSERT INTO u VALUES (1, 1)");
      const build = database.startIndexBuild("CREATE UNIQUE INDEX uu ON u(v)")!;
      database.exec("INSERT INTO u VALUES (2, 1)");
      expect(caught(() => build.run()).code).toBe("ZOVA_CONSTRAINT");
      expect(build.violation()?.key).toEqual(["1"]);
      build.close();
    } finally {
      database.close();
    }
  });

  test("cancel and a dropped index", () => {
    const database = Database.createMemory();
    try {
      database.exec(fill(10_000, 97));
      const build = database.startIndexBuild("CREATE INDEX ix ON t(v)")!;
      build.step();
      build.cancel();
      build.run();
      expect(build.progress().cancelEntries).toBeGreaterThan(0);
      build.close();
      expect(database.indexBuilds()).toEqual([]);

      const dropped = database.startIndexBuild("CREATE INDEX ix ON t(v)")!;
      dropped.step();
      database.exec("DROP INDEX ix");
      expect(caught(() => dropped.step()).code).toBe("ZOVA_INDEX_CHANGED");
      dropped.close();
      expect(database.indexBuildStatus("ix")?.state).toBe("index_missing");
      const cancel = database.cancelIndexBuild("ix");
      cancel.run();
      cancel.close();
      expect(database.indexBuilds()).toEqual([]);
    } finally {
      database.close();
    }
  });

  test("calls during runAsync run before the next step; cancel and abort take effect", async () => {
    const database = Database.create(databasePath());
    try {
      database.exec(fill(100_000, 997));
      const build = database.startIndexBuild("CREATE INDEX ix ON t(v)", { batchBudgetUs: 1000 })!;
      const controller = new AbortController();
      const aborted = build
        .runAsync({ signal: controller.signal })
        .then(() => null, (error: unknown) => error as ZovaError);
      const first = build.progress().batches;
      while (build.progress().batches < first + 3) {
        await new Promise((resolve) => setTimeout(resolve, 1));
      }
      // Each call waits for the step in progress, and one more if that step
      // ended before the call began to wait; the smallest of several waits
      // leaves out those in which this thread did not run. Starved calls
      // return when the build is done.
      let fewest = Number.POSITIVE_INFINITY;
      for (let i = 0; i < 5; i += 1) {
        const before = build.progress().batches;
        database.exec("SELECT 1");
        const after = build.progress();
        expect(after.phase).toBe("building");
        fewest = Math.min(fewest, after.batches - before);
      }
      expect(fewest).toBeLessThanOrEqual(4);
      controller.abort();
      expect((await aborted)?.code).toBe("ZOVA_INTERRUPTED");
      expect(build.progress().phase).toBe("building");

      const run = build.runAsync();
      const resumed = build.progress().batches;
      while (build.progress().batches < resumed + 1) {
        await new Promise((resolve) => setTimeout(resolve, 1));
      }
      build.cancel();
      await run;
      expect(build.progress().cancelEntries).toBeGreaterThan(0);
      build.close();
      expect(database.indexBuilds()).toEqual([]);
    } finally {
      database.close();
    }
  });

  test("AsyncDatabase runs a build on the worker and stops on abort", async () => {
    const database = AsyncDatabase.create(databasePath());
    try {
      await database.exec(fill(20_000, 997));
      const build = (await database.startIndexBuild("CREATE INDEX ix ON t(v)"))!;
      const controller = new AbortController();
      controller.abort();
      const aborted = await database
        .runIndexBuild(build, { signal: controller.signal })
        .then(() => null, (error: unknown) => error as ZovaError);
      expect(aborted?.code).toBe("ZOVA_INTERRUPTED");
      expect(await database.indexBuildStatus("ix")).not.toBeNull();

      await database.runIndexBuild(build);
      expect(build.progress().phase).toBe("done");
      build.close();
      expect(await database.indexBuilds()).toEqual([]);

      await expect(database.startIndexBuild("CREATE UNIQUE INDEX ux ON t(v)")).rejects.toBeInstanceOf(
        IndexBuildRefusedError,
      );
    } finally {
      await database.close();
    }
  });
});
