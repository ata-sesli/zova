import native = require("../index.js");

import { normalizeNativeError, ZovaError } from "./errors.js";
import type { SqlValue } from "./sql-function.js";
import { Subscription } from "./subscription.js";
import type { ExtensionOptions } from "./types.js";
import { nativeExtensionOptions } from "./types.js";

export interface PoolOptions {
  /** Read-only reader handles, fixed for the life of the pool. 0 or unset selects 4; at most 64. */
  readerCount?: number;
  /** Open every handle, the writer included, read-only. */
  readOnly?: boolean;
  /** SQLite busy timeout of every handle in milliseconds. 0 or unset selects 5000. */
  busyTimeoutMs?: number;
  /** Previously trusted native bundles and linked plugins, loaded once for every handle. */
  extensions?: ExtensionOptions;
}

/**
 * One writer and N read-only readers on one database file, driven from
 * Node's worker threads.
 *
 * Reads (`query`, `getObject`) run on reader handles in parallel with each
 * other and with the writer. Writes (`exec`, `putObject`) run on the writer
 * one at a time, in call order. Each call checks a handle out for that call
 * only, so a transaction must fit in one `exec` call; a transaction left
 * open is rolled back when the call returns its handle.
 */
export class AsyncPool {
  readonly #native: native.NativePool;
  #writes: Promise<void> = Promise.resolve();
  #closing = false;
  #closed = false;
  #closePromise: Promise<void> | undefined;

  private constructor(pool: native.NativePool) {
    this.#native = pool;
  }

  /** Open a pool on an existing database file. In-memory databases are refused. */
  static open(path: string, options: PoolOptions = {}): AsyncPool {
    try {
      return new AsyncPool(
        native.NativePool.open(path, {
          readerCount: options.readerCount,
          readOnly: options.readOnly,
          busyTimeoutMs: options.busyTimeoutMs,
          extensions: nativeExtensionOptions(options.extensions),
        }),
      );
    } catch (error) {
      throw normalizeNativeError(error);
    }
  }

  get readerCount(): number {
    return this.#native.readerCount;
  }

  get closed(): boolean {
    return this.#closed;
  }

  /** Run a query on a free reader and return every row as an array of column values. */
  query(sql: string, params: readonly SqlValue[] = []): Promise<SqlValue[][]> {
    return this.#read(() => this.#native.asyncQuery(sql, [...params]));
  }

  getObject(id: Uint8Array): Promise<Uint8Array> {
    return this.#read(() => this.#native.asyncGetObject(id));
  }

  /** Run SQL on the writer after every earlier write. */
  exec(sql: string): Promise<void> {
    return this.#write(() => this.#native.asyncExec(sql));
  }

  putObject(data: Uint8Array): Promise<Uint8Array> {
    return this.#write(() => this.#native.asyncPutObject(data));
  }

  /**
   * Subscribe to notifications committed on any handle of the pool. Each one
   * arrives after the publishing transaction commits. The subscription keeps
   * the native pool open until it is closed.
   */
  listen(channel: string): Subscription {
    if (this.#closing) {
      throw this.#closedError();
    }
    try {
      return Subscription.create(this.#native.listen(channel));
    } catch (error) {
      throw normalizeNativeError(error);
    }
  }

  /**
   * Wait for queued writes, then drop the pool. Reads still running finish
   * first; the native handles close when the last one does.
   */
  close(): Promise<void> {
    if (this.#closePromise !== undefined) {
      return this.#closePromise;
    }
    this.#closing = true;
    this.#closePromise = this.#writes.then(() => {
      this.#native.close();
      this.#closed = true;
    });
    return this.#closePromise;
  }

  #closedError(): ZovaError {
    return new ZovaError("ZOVA_MISUSE", 16, "pool is closing or closed");
  }

  #read<T>(operation: () => Promise<T>): Promise<T> {
    if (this.#closing) {
      return Promise.reject(this.#closedError());
    }
    try {
      return operation().catch((error: unknown) => {
        throw normalizeNativeError(error);
      });
    } catch (error) {
      return Promise.reject(normalizeNativeError(error));
    }
  }

  #write<T>(operation: () => Promise<T>): Promise<T> {
    if (this.#closing) {
      return Promise.reject(this.#closedError());
    }
    const result = this.#writes.then(operation).catch((error: unknown) => {
      throw normalizeNativeError(error);
    });
    this.#writes = result.then(
      () => undefined,
      () => undefined,
    );
    return result;
  }
}
