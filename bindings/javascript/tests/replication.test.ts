import { afterEach, describe, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { AsyncDatabase, Database, Standby, ZovaError } from "../js/index.js";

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
});
