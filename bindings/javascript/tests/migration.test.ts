import { afterEach, describe, expect, test } from "bun:test";
import { copyFileSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import {
  AsyncDatabase,
  Database,
  migrateDatabase,
  probeFormat,
  Step,
  ZovaError,
} from "../js/index.js";

const temporaryDirectories: string[] = [];

function temporaryDirectory(): string {
  const directory = mkdtempSync(join(tmpdir(), "zova-javascript-migration-"));
  temporaryDirectories.push(directory);
  return directory;
}

function format9FixtureCopy(name: string): string {
  const directory = temporaryDirectory();
  const source = join(directory, name);
  copyFileSync(
    join(import.meta.dir, "..", "..", "..", "tests", "fixtures", "format-9.zova"),
    source,
  );
  return source;
}

function sameBytes(a: Uint8Array, b: Uint8Array): boolean {
  return a.byteLength === b.byteLength && a.every((byte, index) => byte === b[index]);
}

afterEach(() => {
  for (const directory of temporaryDirectories.splice(0)) {
    rmSync(directory, { force: true, recursive: true });
  }
});

describe("Storage-format migration", () => {
  test(
    "probeFormat classifies migratable and current formats",
    () => {
      const source = format9FixtureCopy("probe-source.zova");
      const before = readFileSync(source);

      const info = probeFormat(source);
      expect(info.formatVersion).toBe(9);
      expect(info.compatibility).toBe("migratable");

      const current = join(temporaryDirectory(), "current.zova");
      const database = Database.create(current);
      database.exec("create table t(id integer)");
      database.close();

      const currentInfo = probeFormat(current);
      expect(currentInfo.formatVersion).toBe(16);
      expect(currentInfo.compatibility).toBe("current");

      expect(sameBytes(readFileSync(source), before)).toBe(true);
    },
    60_000,
  );

  test("probeFormat rejects non-Zova paths", () => {
    const path = join(temporaryDirectory(), "not-zova.txt");
    writeFileSync(path, "not a zova file");
    expect(() => probeFormat(path)).toThrow(ZovaError);
    try {
      probeFormat(path);
    } catch (error) {
      expect((error as ZovaError).code).toBe("ZOVA_NOT_ZOVA_PATH");
    }
  });

  test("migrateDatabase copies the fixture forward and reopens", () => {
    const source = format9FixtureCopy("migrate-source.zova");
    const destination = join(temporaryDirectory(), "migrate-destination.zova");
    const before = readFileSync(source);

    migrateDatabase(source, destination);

    const info = probeFormat(destination);
    expect(info.formatVersion).toBe(16);
    expect(info.compatibility).toBe("current");
    expect(sameBytes(readFileSync(source), before)).toBe(true);

    const database = Database.open(destination);
    const statement = database.prepare("select count(*) from user_documents");
    expect(statement.step()).toBe(Step.Row);
    expect(statement.columnInteger(0)).toBe(3n);
    expect(statement.step()).toBe(Step.Done);
    statement.close();
    database.exec("create table post_migration(id integer primary key, note text)");
    database.close();
  });

  test("migrateDatabase refuses existing destinations", () => {
    const source = format9FixtureCopy("migrate-fail-source.zova");
    const destination = join(temporaryDirectory(), "occupied.zova");
    writeFileSync(destination, "occupied");
    try {
      migrateDatabase(source, destination);
      throw new Error("expected migrateDatabase to fail");
    } catch (error) {
      expect(error).toBeInstanceOf(ZovaError);
      expect((error as ZovaError).code).toBe("ZOVA_DESTINATION_EXISTS");
    }
  });

  test("migrateDatabase reports no migration path for current formats", () => {
    const directory = temporaryDirectory();
    const current = join(directory, "current-source.zova");
    const destination = join(directory, "current-destination.zova");
    const database = Database.create(current);
    database.exec("create table t(id integer)");
    database.close();

    try {
      migrateDatabase(current, destination);
      throw new Error("expected migrateDatabase to fail");
    } catch (error) {
      expect(error).toBeInstanceOf(ZovaError);
      expect((error as ZovaError).code).toBe("ZOVA_NO_MIGRATION_PATH");
      expect((error as ZovaError).message).toContain("already a Zova 2 database");
    }
    expect(() => readFileSync(destination)).toThrow();
  });

  test("migrateDatabase writes CWAL by default and plain WAL on request", async () => {
    const source = format9FixtureCopy("migrate-protocol-source.zova");
    const cwalExpected = process.platform === "linux" || process.platform === "darwin"
      ? "cwal"
      : "plain_wal";
    const protocolOf = (path: string) => {
      const database = Database.open(path);
      try {
        return database.commitProtocol();
      } finally {
        database.close();
      }
    };

    const byDefault = join(temporaryDirectory(), "migrate-protocol-default.zova");
    migrateDatabase(source, byDefault);
    expect(protocolOf(byDefault)).toBe(cwalExpected);

    const plain = join(temporaryDirectory(), "migrate-protocol-plain.zova");
    migrateDatabase(source, plain, true, undefined, "plain_wal");
    expect(protocolOf(plain)).toBe("plain_wal");

    const asyncPlain = join(temporaryDirectory(), "migrate-protocol-async-plain.zova");
    await AsyncDatabase.migrateDatabase(source, asyncPlain, true, undefined, undefined, "plain_wal");
    expect(protocolOf(asyncPlain)).toBe("plain_wal");

    const asyncCwal = join(temporaryDirectory(), "migrate-protocol-async-cwal.zova");
    await AsyncDatabase.migrateDatabase(source, asyncCwal);
    expect(protocolOf(asyncCwal)).toBe(cwalExpected);

    const bogus = join(temporaryDirectory(), "migrate-protocol-bogus.zova");
    expect(() =>
      migrateDatabase(source, bogus, true, undefined, "bogus" as "cwal"),
    ).toThrow();
    await expect(
      AsyncDatabase.migrateDatabase(source, bogus, true, undefined, undefined, "bogus" as "cwal"),
    ).rejects.toThrow();
    expect(() => readFileSync(bogus)).toThrow();
  });

  test("async probe and migration run off the event loop and match sync results", async () => {
    const source = format9FixtureCopy("async-migrate-source.zova");
    const destination = join(temporaryDirectory(), "async-migrate-destination.zova");

    const info = await AsyncDatabase.probeFormat(source);
    expect(info.formatVersion).toBe(9);
    expect(info.compatibility).toBe("migratable");

    await AsyncDatabase.migrateDatabase(source, destination);

    const migratedInfo = await AsyncDatabase.probeFormat(destination);
    expect(migratedInfo.formatVersion).toBe(16);
    expect(migratedInfo.compatibility).toBe("current");

    const syncInfo = probeFormat(destination);
    expect(syncInfo.formatVersion).toBe(migratedInfo.formatVersion);
    expect(syncInfo.compatibility).toBe(migratedInfo.compatibility);
  });

  test("migrateDatabase with empty extension options matches plain migration", async () => {
    const source = format9FixtureCopy("migrate-ext-empty-source.zova");
    const before = readFileSync(source);
    const destination = join(temporaryDirectory(), "migrate-ext-empty-destination.zova");
    migrateDatabase(source, destination, true, { bundlePaths: [] });
    expect(probeFormat(destination)).toEqual({ formatVersion: 16, compatibility: "current" });

    const asyncDestination = join(temporaryDirectory(), "migrate-ext-empty-async.zova");
    await AsyncDatabase.migrateDatabase(source, asyncDestination, true, { bundlePaths: [] });
    expect(probeFormat(asyncDestination)).toEqual({ formatVersion: 16, compatibility: "current" });
    expect(sameBytes(readFileSync(source), before)).toBe(true);
  });

  test("migrateDatabase with an unloadable bundle fails without output", async () => {
    const source = format9FixtureCopy("migrate-ext-missing-source.zova");
    const directory = temporaryDirectory();
    const extensions = {
      bundlePaths: [join(directory, "missing.zovaext")],
      trustStorePath: join(directory, "trust.json"),
    };
    const destination = join(directory, "migrate-ext-missing.zova");
    expect(() => migrateDatabase(source, destination, true, extensions)).toThrow(ZovaError);
    await expect(
      AsyncDatabase.migrateDatabase(source, destination, true, extensions),
    ).rejects.toBeInstanceOf(ZovaError);
    expect(readdirSync(directory)).toEqual([]);
  });
});
