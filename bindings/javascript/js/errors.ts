const encodedErrorPattern =
  /__ZOVA_ERROR__:(-?\d+):([^:]+):([\s\S]*)$/;

export class ZovaError extends Error {
  readonly code: string;
  readonly status: number;

  constructor(code: string, status: number, message: string) {
    super(message);
    this.name = "ZovaError";
    this.code = code;
    this.status = status;
  }
}

/**
 * The native call completed, but its result holds a code this package does not
 * know, from a newer native library, where the value cannot be used without
 * knowing it. It is not a failure of the operation: what the call changed
 * stays changed. `what` names the kind of code and `rawCode` is the number;
 * `code` is `"ZOVA_UNKNOWN_CODE"` and `status` 0.
 *
 * A value that only informs is returned as `"unknown(<code>)"` instead.
 */
export class UnknownCodeError extends ZovaError {
  readonly what: string;
  readonly rawCode: number;

  constructor(what: string, rawCode: number, message: string) {
    super("ZOVA_UNKNOWN_CODE", 0, message);
    this.name = "UnknownCodeError";
    this.what = what;
    this.rawCode = rawCode;
  }
}

/** The name of a code of a newer native library, with its number. */
export type UnknownName = `unknown(${number})`;

const unknownCodePattern = /^([^:]+):(-?\d+):([\s\S]*)$/;

export function normalizeNativeError(error: unknown): unknown {
  if (error instanceof ZovaError) {
    return error;
  }
  if (!(error instanceof Error)) {
    return error;
  }
  const match = encodedErrorPattern.exec(error.message);
  if (match === null) {
    return error;
  }
  if (match[2] === "ZOVA_UNKNOWN_CODE") {
    const unknown = unknownCodePattern.exec(match[3]);
    if (unknown !== null) {
      return new UnknownCodeError(unknown[1], Number(unknown[2]), unknown[3]);
    }
  }
  return new ZovaError(match[2], Number(match[1]), match[3]);
}

export function callNative<T>(operation: () => T): T {
  try {
    return operation();
  } catch (error) {
    throw normalizeNativeError(error);
  }
}

export function invalidArgument(message: string): ZovaError {
  return new ZovaError("ZOVA_INVALID_ARGUMENT", 1, message);
}
