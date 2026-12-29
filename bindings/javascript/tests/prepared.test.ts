import { afterEach, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import native from "../index.js";
import { AsyncDatabase, Database, Standby, UnknownCodeError, ZovaError, isDefinitelyNotPrepared } from "../js/index.js";
import { preparedToken } from "../js/prepared.js";

const temporaryDirectories: string[] = [];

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

function count(db: Database): number {
  const statement = db.prepare("select count(*) from t");
  try {
    statement.step();
    return Number(statement.columnInteger(0));
  } finally {
    statement.close();
  }
}

test("prepared transactions: prepare, outcome, list, resolve with retries, forget, and the Busy points", () => {
  const dir = mkdtempSync(join(tmpdir(), "zova-javascript-prepared-"));
  temporaryDirectories.push(dir);
  const path = join(dir, "prepared.zova");
  const db = Database.create(path);
  try {
    db.setBusyTimeout(5000);
    db.exec("create table t(x)");
    db.beginPreparable({ writes: ["main"] });
    db.exec("insert into t values (1)");
    const xid = new Uint8Array(16).fill(0x51);
    expect(db.prepareTransaction(xid)).toEqual({ state: "not_replicated" });
    expect(count(db)).toBe(0);
    expect(db.preparedOutcome(xid)).toBe("prepared");
    const listed = db.preparedTransactions();
    expect(listed.length).toBe(1);
    expect(Array.from(listed[0].xid)).toEqual(Array.from(xid));
    expect(listed[0].installed).toBe(true);

    const other = Database.open(path);
    try {
      other.setBusyTimeout(5000);
      other.begin();
      const started = Date.now();
      expect(caught(() => other.exec("insert into t values (9)")).code).toBe("ZOVA_BUSY");
      expect(Date.now() - started).toBeLessThan(2000);
      expect(caught(() => other.exec("insert into t values (9)")).code).toBe("ZOVA_BUSY");
      expect(caught(() => db.forgetPrepared(xid)).code).toBe("ZOVA_BUSY");

      expect(db.resolvePrepared(xid, "commit")).toEqual({ outcome: "committed", recorded: true, token: { state: "not_replicated" } });
      expect(db.resolvePrepared(xid, "abort")).toEqual({ outcome: "committed", recorded: false, token: { state: "not_replicated" } });
      expect(caught(() => other.exec("insert into t values (9)")).code).toBe("ZOVA_CONFLICT");
      other.rollback();
      other.exec("insert into t values (9)");
    } finally {
      other.close();
    }
    expect(count(db)).toBe(2);

    db.beginPreparable({ writes: ["main"] });
    db.exec("insert into t values (2)");
    const reused = caught(() => db.prepareTransaction(xid));
    expect(reused.code).toBe("ZOVA_PREPARED_ID_IN_USE");
    expect(isDefinitelyNotPrepared(reused)).toBe(true);
    expect(db.forgetPrepared(xid)).toBe(true);
    expect(db.preparedOutcome(xid)).toBe("unknown");
    expect(caught(() => db.preparedOutcome(new Uint8Array(16))).code).toBe("ZOVA_INVALID_ARGUMENT");

    // An id that is not 16 bytes is refused before the native call: nothing
    // was prepared, and the transaction is still open.
    for (const length of [0, 15, 17]) {
      db.beginPreparable({ writes: ["main"] });
      db.exec("insert into t values (5)");
      const refused = caught(() => db.prepareTransaction(new Uint8Array(length).fill(0x54)));
      expect(refused.code).toBe("ZOVA_INVALID_ARGUMENT");
      expect(isDefinitelyNotPrepared(refused)).toBe(true);
      expect(count(db)).toBe(3);
      expect(db.preparedTransactions()).toEqual([]);
      db.rollback();
      expect(count(db)).toBe(2);
    }

    // Resolved before the set replicated: its retry then has a token of the
    // new history. An unknown id has none.
    const earlier = new Uint8Array(16).fill(0x52);
    db.beginPreparable({ writes: ["main"] });
    db.exec("insert into t values (3)");
    db.prepareTransaction(earlier);
    db.resolvePrepared(earlier, "commit");
    db.enableReplication();
    const replicated = db.resolvePrepared(earlier, "abort");
    expect([replicated.outcome, replicated.recorded]).toEqual(["committed", false]);
    if (replicated.token.state !== "available") throw new Error(replicated.token.state);
    expect(replicated.token.token.position().historyId).toBe(db.historyPosition().historyId);
    expect(db.resolvePrepared(xid, "abort")).toEqual({
      outcome: "unknown",
      recorded: false,
      token: { state: "unavailable" },
    });

    // A prepare on the replicating set has a token too.
    const onReplicated = new Uint8Array(16).fill(0x53);
    db.beginPreparable({ writes: ["main"] });
    db.exec("insert into t values (4)");
    expect(db.prepareTransaction(onReplicated).state).toBe("available");
    // A standby lists it, as the promoted set would.
    const bootstrap = join(dir, "bootstrap");
    const standbyPath = join(dir, "standby.zova");
    db.exportBootstrap(bootstrap);
    Standby.create(standbyPath, bootstrap);
    const standby = Standby.open(standbyPath);
    try {
      expect(standby.openPreparedXids().map((id) => Array.from(id))).toEqual([Array.from(onReplicated)]);
    } finally {
      standby.close();
    }
    const aborted = db.resolvePrepared(onReplicated, "abort");
    expect([aborted.outcome, aborted.recorded, aborted.token.state]).toEqual(["aborted", true, "available"]);
  } finally {
    db.close();
  }
});

test("prepared transactions: AsyncDatabase resolves, asks, lists and forgets", async () => {
  const dir = mkdtempSync(join(tmpdir(), "zova-javascript-prepared-"));
  temporaryDirectories.push(dir);
  const path = join(dir, "prepared.zova");
  const db = Database.create(path);
  try {
    db.exec("create table t(x)");
    db.beginPreparable({ writes: ["main"] });
    db.exec("insert into t values (1)");
    db.prepareTransaction(new Uint8Array(16).fill(0x52));
  } finally {
    db.close();
  }
  const resolver = AsyncDatabase.open(path);
  try {
    expect(await resolver.preparedOutcome(xid())).toBe("prepared");
    const listed = await resolver.preparedTransactions();
    expect(listed.map((entry) => [Array.from(entry.xid), entry.installed])).toEqual([[Array.from(xid()), true]]);
    await expect(resolver.forgetPrepared(xid())).rejects.toMatchObject({ code: "ZOVA_BUSY" });
    expect(await resolver.resolvePrepared(xid(), "abort")).toEqual({ outcome: "aborted", recorded: true, token: { state: "not_replicated" } });
    expect(await resolver.preparedTransactions()).toEqual([]);
    expect(await resolver.forgetPrepared(xid())).toBe(true);
  } finally {
    await resolver.close();
  }

  function xid(): Uint8Array {
    return new Uint8Array(16).fill(0x52);
  }
});

test("a token from a completed prepare never throws, even one this version cannot read", () => {
  const bytes = new Uint8Array(64).fill(9);
  const token = preparedToken({ state: "available", token: bytes });
  if (token.state !== "available") throw new Error(token.state);
  expect(token.token.toBytes()).toEqual(bytes);
  // Reading it is a call of its own, and may fail.
  expect(caught(() => token.token.position()).code).toBe("ZOVA_INVALID_ARGUMENT");
  expect(preparedToken({ state: "unavailable" })).toEqual({ state: "unavailable" });
  expect(preparedToken({ state: "not_replicated" })).toEqual({ state: "not_replicated" });
});

test("an unknown token state is an error after the call completed, never a no vote", async () => {
  // The native calls run; then the addon reports a token state from a newer
  // library, as src/error.rs encodes it.
  const addon = native.NativeDatabase.prototype;
  const real = {
    prepareTransaction: addon.prepareTransaction,
    resolvePrepared: addon.resolvePrepared,
    asyncResolvePrepared: addon.asyncResolvePrepared,
  };
  const unknownState = () =>
    new Error(
      "__ZOVA_ERROR__:0:ZOVA_UNKNOWN_CODE:prepared token state:77:unknown prepared token state code 77 from the native library; the native call completed",
    );
  const expectUnknown = (error: unknown) => {
    expect(error).toBeInstanceOf(UnknownCodeError);
    const unknown = error as UnknownCodeError;
    expect([unknown.what, unknown.rawCode, unknown.status]).toEqual(["prepared token state", 77, 0]);
    expect(unknown.message).toContain("the native call completed");
    expect(isDefinitelyNotPrepared(unknown)).toBe(false);
  };

  const dir = mkdtempSync(join(tmpdir(), "zova-javascript-prepared-"));
  temporaryDirectories.push(dir);
  const path = join(dir, "prepared.zova");
  const first = new Uint8Array(16).fill(0x61);
  const second = new Uint8Array(16).fill(0x62);
  const db = Database.create(path);
  try {
    addon.prepareTransaction = function (xid) {
      real.prepareTransaction.call(this, xid);
      throw unknownState();
    };
    addon.resolvePrepared = function (xid, decision) {
      real.resolvePrepared.call(this, xid, decision);
      throw unknownState();
    };
    addon.asyncResolvePrepared = async function (xid, decision) {
      await real.asyncResolvePrepared.call(this, xid, decision);
      throw unknownState();
    };

    db.exec("create table t (x integer)");
    for (const xid of [first, second]) {
      db.beginPreparable({ writes: ["main"] });
      db.exec("insert into t values (1)");
      expectUnknown(caught(() => db.prepareTransaction(xid)));
      expect(db.preparedOutcome(xid)).toBe("prepared");
      if (xid === first) {
        expectUnknown(caught(() => db.resolvePrepared(xid, "commit")));
        expect(db.preparedOutcome(xid)).toBe("committed");
      }
    }
    const resolver = await AsyncDatabase.open(path);
    try {
      expectUnknown(await resolver.resolvePrepared(second, "abort").catch((error: unknown) => error));
      expect(await resolver.preparedOutcome(second)).toBe("aborted");
    } finally {
      await resolver.close();
    }
  } finally {
    Object.assign(addon, real);
    db.close();
  }
});

test("a prepare beside an open query changes nothing", () => {
  const dir = mkdtempSync(join(tmpdir(), "zova-javascript-prepared-"));
  temporaryDirectories.push(dir);
  const db = Database.create(join(dir, "open-query.zova"));
  try {
    db.exec("create table t(x)");
    const id = db.putObject(new Uint8Array(100).fill(7));
    const xid = new Uint8Array(16).fill(0x57);
    const refused = () => {
      const error = caught(() => db.prepareTransaction(xid));
      expect(error.code).toBe("ZOVA_OBJECT_TRANSACTION_ACTIVE");
      expect(isDefinitelyNotPrepared(error)).toBe(true);
      expect(db.preparedTransactions()).toEqual([]);
    };
    db.beginPreparable({ writes: ["main"] });
    db.exec("insert into t values (1), (2)");
    for (const sql of ["select x from t", "insert into t values (3), (4) returning x"]) {
      const query = db.prepare(sql);
      query.step();
      refused();
      query.close();
    }
    const reader = db.objectReader(id);
    refused();
    reader.close();
    // The transaction went on, and is prepared now.
    expect(count(db)).toBe(4);
    db.prepareTransaction(xid);
    expect(count(db)).toBe(0);
    db.resolvePrepared(xid, "commit");
    expect(count(db)).toBe(4);

    // Or it is rolled back.
    db.beginPreparable({ writes: ["main"] });
    db.exec("delete from t");
    const query = db.prepare("select 1");
    query.step();
    refused();
    db.rollback();
    query.close();
    expect(count(db)).toBe(4);
  } finally {
    db.close();
  }
});
