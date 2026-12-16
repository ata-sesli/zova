import { afterEach, describe, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import {
  AsyncDatabase,
  CommitToken,
  Database,
  Producer,
  Standby,
  ZovaError,
  isDefinitelyNotPrepared,
} from "../js/index.js";

const temporaryDirectories: string[] = [];

function directory(): string {
  const created = mkdtempSync(join(tmpdir(), "zova-javascript-replication-"));
  temporaryDirectories.push(created);
  return created;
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

/** Fail on a library without CWAL when ZOVA_REQUIRE_CWAL=1. */
function cwalUnsupported(): void {
  if (process.env.ZOVA_REQUIRE_CWAL === "1") {
    throw new Error("ZOVA_REQUIRE_CWAL=1, but the native library was built without CWAL");
  }
}

describe("replication", () => {
  test("enable and disable replication on a CWAL set", async () => {
    const file = join(directory(), "replication.zova");
    const db = Database.createWithOptions(file, { commitProtocol: "plain_wal" });
    try {
      // Replication needs CWAL; a plain WAL set refuses it.
      const refused = caught(() => db.enableReplication());
      if (refused.code === "ZOVA_UNSUPPORTED_ZOVA_VERSION") {
        cwalUnsupported();
        return;
      }
      expect(refused.code).toBe("ZOVA_MISUSE");
      expect(caught(() => db.disableReplication()).code).toBe("ZOVA_MISUSE");
      db.setCommitProtocol("cwal");
      db.exec("create table rows(x); insert into rows values (1)");
      db.disableReplication();
      expect(caught(() => db.enableReplication({ policy: "bogus" as never })).code).toBe(
        "ZOVA_INVALID_ARGUMENT",
      );
      expect(caught(() => db.enableReplication({ copyLagLimitBytes: -1 })).code).toBe(
        "ZOVA_INVALID_ARGUMENT",
      );
      db.enableReplication({ policy: "retain", copyLagLimitBytes: 1 << 20 });
      // An enabled set is left as it is, and stays writable.
      db.enableReplication();
      db.exec("insert into rows values (2)");
      db.disableReplication();
      expect(db.commitProtocol()).toBe("cwal");
    } finally {
      db.close();
    }

    const asyncDb = AsyncDatabase.open(file);
    try {
      await asyncDb.enableReplication({ policy: "backpressure" });
      await asyncDb.disableReplication();
    } finally {
      await asyncDb.close();
    }
  });

  test("a standby without a bootstrap needs one", () => {
    const dir = directory();
    const file = join(dir, "standby.zova");
    const missing = caught(() => Standby.open(file));
    if (missing.code === "ZOVA_UNSUPPORTED_ZOVA_VERSION") {
      cwalUnsupported();
      return;
    }
    expect(missing.code).toBe("ZOVA_REPLICATION_NEEDS_BOOTSTRAP");
    const error = caught(() => Standby.create(file, join(dir, "missing")));
    expect(error.code).toBe("ZOVA_REPLICATION_NEEDS_BOOTSTRAP");
    expect(error.status).toBe(107);
  });
  test("a producer cuts envelopes and remint starts a new history", async () => {
    const file = join(directory(), "producer.zova");
    const db = Database.createWithOptions(file, { commitProtocol: "plain_wal" });
    try {
      // Any handle reports a status; a set without replication is not enabled.
      const plain = db.replicationStatus();
      expect(plain.enabled).toBe(false);
      expect(plain.historyId).toBe("");
      try {
        db.setCommitProtocol("cwal");
      } catch (error) {
        if (error instanceof ZovaError && error.code === "ZOVA_UNSUPPORTED_ZOVA_VERSION") {
          cwalUnsupported();
          return;
        }
        throw error;
      }
      db.exec("create table rows(x); insert into rows values (1)");
      expect(caught(() => db.setReplicationOptions()).code).toBe("ZOVA_MISUSE");
      expect(caught(() => db.enableReplication({ minCutIntervalMs: -1 })).code).toBe(
        "ZOVA_INVALID_ARGUMENT",
      );
      db.enableReplication({ minCutIntervalMs: 5 });
      db.setReplicationOptions({ policy: "retain", minCutIntervalMs: 5 });
      const status = db.replicationStatus();
      expect(status.enabled).toBe(true);
      expect(status.producerRunning).toBe(false);
      expect(status.invalidation).toBeUndefined();
      const start = db.historyPosition();
      expect(start).toEqual({ historyId: status.historyId, k: 0 });
      expect(caught(() => db.readEnvelope(start.historyId, 1)).code).toBe(
        "ZOVA_REPLICATION_ENVELOPE_NOT_READY",
      );
      expect(caught(() => db.readEnvelope("short", 1)).code).toBe("ZOVA_INVALID_ARGUMENT");

      const producer = Producer.open(file, { minCutIntervalMs: 5 });
      try {
        expect(caught(() => Producer.open(file)).code).toBe("ZOVA_BUSY");
        expect(db.replicationStatus().producerRunning).toBe(true);
        const running = producer.run();
        db.exec("insert into rows values (2)");
        const deadline = Date.now() + 5000;
        while (db.historyPosition().k === 0 && Date.now() < deadline) {
          await new Promise((resolve) => setTimeout(resolve, 10));
        }
        producer.stop();
        await running;
      } finally {
        producer.close();
      }
      const cut = db.historyPosition();
      expect(cut.k).toBeGreaterThanOrEqual(1);
      for (let k = 1; k <= cut.k; k += 1) {
        expect(db.readEnvelope(cut.historyId, k).length).toBeGreaterThan(0);
      }
    } finally {
      db.close();
    }

    const asyncDb = AsyncDatabase.open(file);
    try {
      const before = await asyncDb.historyPosition();
      expect((await asyncDb.readEnvelope(before.historyId, 1)).length).toBeGreaterThan(0);
      await asyncDb.setReplicationOptions({ policy: "invalidate" });
      await asyncDb.remintHistory();
      const status = await asyncDb.replicationStatus();
      expect(status.historyId).not.toBe(before.historyId);
      expect(status.lastK).toBe(0);
      await expect(asyncDb.readEnvelope(before.historyId, 1)).rejects.toMatchObject({
        code: "ZOVA_REPLICATION_HISTORY_MISMATCH",
      });
    } finally {
      await asyncDb.close();
    }
  });

  test("commit tokens round-trip and name the history", async () => {
    expect(caught(() => CommitToken.fromBytes(new Uint8Array(64))).code).toBe(
      "ZOVA_INVALID_ARGUMENT",
    );
    expect(caught(() => CommitToken.fromBytes(new Uint8Array(3))).code).toBe(
      "ZOVA_INVALID_ARGUMENT",
    );
    const file = join(directory(), "token.zova");
    const db = Database.createWithOptions(file, { commitProtocol: "plain_wal" });
    try {
      try {
        db.setCommitProtocol("cwal");
      } catch (error) {
        if ((error as ZovaError).code === "ZOVA_UNSUPPORTED_ZOVA_VERSION") {
          cwalUnsupported();
          return;
        }
        throw error;
      }
      db.exec("create table rows(x)");
      expect(caught(() => db.commitToken()).code).toBe("ZOVA_MISUSE");
      db.enableReplication();
      const token = db.commitToken();
      // The enable's reopen adopted the new history in main's first commit
      // (#402), not yet cut: the token names the next envelope, k 1.
      const history = db.historyPosition();
      expect(token.position().historyId).toBe(history.historyId);
      expect([history.k, token.position().k]).toEqual([0, 1]);
      const bytes = token.toBytes();
      expect(bytes.length).toBe(64);
      expect(CommitToken.fromBytes(bytes).toBytes()).toEqual(bytes);
      const reserved = Uint8Array.from(bytes);
      reserved[63] = 1;
      expect(caught(() => CommitToken.fromBytes(reserved)).code).toBe("ZOVA_INVALID_ARGUMENT");
      // A commit the producer has not cut yet needs the next envelope.
      db.exec("insert into rows values (1)");
      expect(db.commitToken().position().k).toBe(1);
      db.exec("begin; insert into rows values (2)");
      expect(caught(() => db.commitToken()).code).toBe("ZOVA_OBJECT_TRANSACTION_ACTIVE");
      db.exec("commit");
    } finally {
      db.close();
    }
    const asyncDb = AsyncDatabase.open(file);
    try {
      expect((await asyncDb.commitToken()).position().k).toBe(1);
    } finally {
      await asyncDb.close();
    }
  });

  test("export, ship, wait, acknowledge and promote", async () => {
    const dir = directory();
    const file = join(dir, "source.zova");
    const bootstrap = join(dir, "bootstrap");
    const standbyFile = join(dir, "standby.zova");
    const db = Database.createWithOptions(file, { commitProtocol: "plain_wal" });
    let last;
    try {
      try {
        db.setCommitProtocol("cwal");
      } catch (error) {
        if ((error as ZovaError).code === "ZOVA_UNSUPPORTED_ZOVA_VERSION") {
          cwalUnsupported();
          return;
        }
        throw error;
      }
      db.exec("create table rows(x); insert into rows values (1)");
      expect(caught(() => db.exportBootstrap(bootstrap)).code).toBe("ZOVA_MISUSE");
      db.enableReplication({ minCutIntervalMs: 5 });
      const exported = db.exportBootstrap(bootstrap, "s1");
      expect(exported).toEqual(db.historyPosition());
      Standby.create(standbyFile, bootstrap);
      const standby = Standby.open(standbyFile);

      // A commit after the export, its token, and the producer's cut of it.
      db.exec("insert into rows values (2)");
      const token = db.commitToken();
      expect(await standby.wait(token, "received", 0)).toBe(false);
      const producer = Producer.open(file, { minCutIntervalMs: 5 });
      try {
        const running = producer.run();
        const deadline = Date.now() + 5000;
        while (db.historyPosition().k <= exported.k && Date.now() < deadline) {
          await new Promise((resolve) => setTimeout(resolve, 10));
        }
        producer.stop();
        await running;
      } finally {
        producer.close();
      }
      last = db.historyPosition();
      expect(last.k).toBeGreaterThan(exported.k);

      // A wait on the worker pool resolves once this thread applies.
      const applied = standby.wait(token, "applied", 10000);
      for (let k = exported.k + 1; k <= last.k; k += 1) {
        standby.receive(db.readEnvelope(last.historyId, k));
      }
      standby.apply();
      expect(await applied).toBe(true);

      expect(standby.openPreparedRecords()).toBe(0);
      const positions = standby.positions();
      expect(positions.applied).toEqual(last);
      db.acknowledge("s1", positions.received, positions.applied);
      const behind = { historyId: positions.received.historyId, k: positions.received.k - 1 };
      expect(caught(() => db.acknowledge("s1", behind, positions.applied)).code).toBe(
        "ZOVA_INVALID_ARGUMENT",
      );
      expect(
        caught(() => db.acknowledge("s1", { historyId: "short", k: 1 }, positions.applied)).code,
      ).toBe("ZOVA_INVALID_ARGUMENT");
      expect(
        caught(() => db.acknowledge("s1", { ...positions.received, k: -1 }, positions.applied))
          .code,
      ).toBe("ZOVA_INVALID_ARGUMENT");
      db.forgetStandby("s1");
      db.forgetStandby("never-registered");

      // The same calls on the worker thread pool.
      const asyncDb = AsyncDatabase.open(file);
      try {
        await asyncDb.acknowledge("s2", positions.received, positions.applied);
        await asyncDb.forgetStandby("s2");
        const again = await asyncDb.exportBootstrap(join(dir, "bootstrap-2"), "s3");
        expect(again.historyId).toBe(last.historyId);
        await asyncDb.forgetStandby("s3");
        await expect(asyncDb.acknowledge("", positions.received, positions.applied)).rejects
          .toMatchObject({ code: "ZOVA_INVALID_ARGUMENT" });
      } finally {
        await asyncDb.close();
      }

      // A wait pending when the standby closes rejects with ZOVA_MISUSE.
      db.exec("insert into rows values (3)");
      const pending = standby.wait(db.commitToken());
      await new Promise((resolve) => setTimeout(resolve, 20));
      standby.close();
      await expect(pending).rejects.toMatchObject({ code: "ZOVA_MISUSE" });
    } finally {
      db.close();
    }

    // A standby refuses prepared transactions.
    const reader = Database.open(standbyFile, { readOnly: true });
    try {
      const refused = caught(() => reader.beginPreparable({ writes: ["main"] }));
      expect(refused.code).toBe("ZOVA_REPLICATION_STANDBY");
      expect(isDefinitelyNotPrepared(refused)).toBe(true);
    } finally {
      reader.close();
    }

    expect(Standby.open(standbyFile).promote()).toEqual(last);
    const writer = Database.open(standbyFile);
    try {
      writer.exec("insert into rows values (4)");
    } finally {
      writer.close();
    }
  });
});
