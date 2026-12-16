import { expect, test } from "bun:test";
import * as runtime from "../src/runtime.mjs";

// Little-endian u32 fields, as native/bridge.c writes them.
const fields = (...values) => runtime.reply(new Uint8Array(new Uint32Array(values).buffer));
const absent = 0xffffffff;

function unknown(run, what, rawCode) {
  let caught;
  try { run(); } catch (error) { caught = error; }
  expect(caught).toMatchObject({ status: "ZOVA_UNKNOWN_CODE", statusCode: 0, what, rawCode });
  expect(caught.message).toBe(`unknown ${what} code ${rawCode} from the native library; the native call completed`);
}

test("codes that decide a result decode, and unknown ones are errors", () => {
  ["cosine", "l2", "dot"].forEach((metric, code) =>
    expect(runtime.readCollection(fields(absent, 3, code, 0, 5, 0))).toMatchObject({ metric, elementType: "f32", vectorCount: 5n }));
  ["f32", "f16", "i8"].forEach((elementType, code) =>
    expect(runtime.readCollection(fields(absent, 3, 0, code, 5, 0))).toMatchObject({ metric: "cosine", elementType }));
  unknown(() => runtime.readCollection(fields(absent, 3, 77, 0, 5, 0)), "vector metric", 77);
  unknown(() => runtime.readCollection(fields(absent, 3, 0, 77, 5, 0)), "vector element type", 77);
  // One unknown entry fails the list; it never gets shorter.
  unknown(() => fields(2, absent, 3, 0, 0, 5, 0, absent, 3, 77, 0, 5, 0).list(runtime.readCollection), "vector metric", 77);

  expect(fields(0, 1, 0x3f800000).values()).toEqual(new Float32Array([1]));
  expect(fields(1, 2, 0x00020001).values()).toEqual(new Uint16Array([1, 2]));
  expect(fields(2, 4, 0x04030201).values()).toEqual(new Int8Array([1, 2, 3, 4]));
  unknown(() => fields(77, 4).values(), "vector element type", 77);

  ["none", "record", "object", "object-chunk", "vector", "entity", "fact", "concept", "external"].forEach((type, code) =>
    expect(runtime.readTargetType(fields(code))).toBe(type));
  unknown(() => runtime.readTargetType(fields(77)), "graph target type", 77);

  ["current", "migratable", "unsupported_legacy", "unsupported_future"].forEach((name, code) =>
    expect(runtime.readCompatibility(code)).toBe(name));
  unknown(() => runtime.readCompatibility(77), "format compatibility", 77);

  expect(runtime.isRow(1)).toBe(true);
  expect(runtime.isRow(2)).toBe(false);
  unknown(() => runtime.isRow(77), "step result", 77);
});

test("an unknown SQL function argument type fails the call", () => {
  expect(runtime.readSqlArgument(fields(0))).toBeNull();
  expect(runtime.readSqlArgument(fields(1, 7, 0))).toBe(7n);
  expect(runtime.readSqlArgument(fields(2, 0, 0x3fe00000))).toBe(0.5);
  expect(runtime.readSqlArgument(fields(3, 2, 0x6261))).toBe("ab");
  expect(runtime.readSqlArgument(fields(4, 2, 0x6261))).toEqual(new Uint8Array([0x61, 0x62]));
  expect(() => runtime.readSqlArgument(fields(77))).toThrow("SQL function argument has unknown value type 77");
});

test("codes that only inform keep their number when unknown", () => {
  ["copy", "migrate", "verify", "publish"].forEach((phase, code) =>
    expect(runtime.progressEvent(code, 0, 1, 2)).toEqual({ phase, member: null, done: 1, total: 2 }));
  ["main", "object_store", "vector_store", "graph_store"].forEach((member, index) =>
    expect(runtime.progressEvent(0, index + 1, 1, 2).member).toBe(member));
  expect(runtime.progressEvent(77, 78, 1, 2)).toEqual({ phase: "unknown(77)", member: "unknown(78)", done: 1, total: 2 });

  const reclaimed = (member, autoVacuum) => [member, autoVacuum, 4096, 9, 0, 1, 0];
  expect(fields(3, ...reclaimed(1, 2), ...reclaimed(77, 1), ...reclaimed(4, 78)).list(runtime.readReclaimed)
    .map(entry => [entry.member, entry.autoVacuum, entry.pagesReleased]))
    .toEqual([["main", "incremental", 9], ["unknown(77)", "full", 9], ["graph_store", "unknown(78)", 9]]);
});
