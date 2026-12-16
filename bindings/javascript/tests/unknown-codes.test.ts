import { expect, test } from "bun:test";

import { UnknownCodeError, ZovaError, isDefinitelyNotPrepared } from "../js/index.js";
import { callNative } from "../js/errors.js";

function thrownFrom(message: string): unknown {
  try {
    callNative(() => {
      throw new Error(message);
    });
  } catch (error) {
    return error;
  }
  throw new Error("expected an error");
}

// The message is what src/error.rs encodes; its own test pins the format.
test("an unknown code is an error of its own, not a failed operation", () => {
  const error = thrownFrom(
    "__ZOVA_ERROR__:0:ZOVA_UNKNOWN_CODE:prepared outcome:77:unknown prepared outcome code 77 from the native library; the native call completed",
  );
  expect(error).toBeInstanceOf(UnknownCodeError);
  expect(error).toBeInstanceOf(ZovaError);
  const unknown = error as UnknownCodeError;
  expect(unknown.what).toBe("prepared outcome");
  expect(unknown.rawCode).toBe(77);
  expect(unknown.code).toBe("ZOVA_UNKNOWN_CODE");
  expect(unknown.status).toBe(0);
  expect(unknown.message).toBe(
    "unknown prepared outcome code 77 from the native library; the native call completed",
  );
  expect(isDefinitelyNotPrepared(unknown)).toBe(false);
});

test("an unknown status stays an error with its number", () => {
  const error = thrownFrom("__ZOVA_ERROR__:999:ZOVA_UNKNOWN_STATUS:details");
  expect(error).toBeInstanceOf(ZovaError);
  expect(error).not.toBeInstanceOf(UnknownCodeError);
  expect((error as ZovaError).status).toBe(999);
  expect(isDefinitelyNotPrepared(error)).toBe(false);
});
