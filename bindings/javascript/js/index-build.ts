import native = require("../index.js");

import { callNative, normalizeNativeError, ZovaError } from "./errors.js";
import type { TrackingBudgets } from "./tracking.js";

/**
 * Options for a build's steps; 0 or unset selects the default:
 * `batchBudgetUs` 40000 (one batch's time budget), `maxDutyPercent` 50 (the
 * share of wall time `run` spends in batches), `maxSnapshots` 8 (snapshot
 * runs before the build expires with `ZOVA_INDEX_BUILD_EXPIRED`), and
 * `budgets` for the table's tracking when the build starts it.
 */
export interface IndexBuildOptions {
  batchBudgetUs?: number;
  maxDutyPercent?: number;
  maxSnapshots?: number;
  budgets?: TrackingBudgets;
}

/**
 * The duplicate key that refused a unique build: found at the start's first
 * snapshot (`early`; nothing was left), by the scan of the complete index
 * (`scan`), or in a row changed after the scan (`late`). `key` holds one SQL
 * literal per key column.
 */
export interface IndexBuildViolation {
  readonly at: "early" | "scan" | "late";
  readonly key: readonly string[];
}

/** "unknown": a phase of a newer native library. */
export type IndexBuildPhase = "building" | "validating" | "finishing" | "cancelling" | "done" | "unknown";

/** A handle's in-process progress; nothing here is stored. */
export interface IndexBuildProgress {
  readonly phase: IndexBuildPhase;
  readonly unique: boolean;
  /** Entries of the current snapshot run appended so far. */
  readonly runDone: number;
  /** Entries of the current snapshot run. */
  readonly runTotal: number;
  readonly batches: number;
  readonly snapshots: number;
  readonly backlogEntries: number;
  readonly cancelEntries: number;
}

/** "unknown": a state of a newer native library. */
export type IndexBuildState =
  | "incomplete"
  | "awaiting_validation"
  | "declared"
  | "cancel_interrupted"
  | "index_missing"
  | "index_changed"
  | "unknown";

/** A build's durable status, as any handle or process sees it. */
export interface IndexBuildStatus {
  readonly name: string;
  readonly table: string;
  /** The statement the build declares when complete. */
  readonly targetSql: string;
  /** The index's stored statement (its coverage while incomplete); null with no index. */
  readonly indexSql: string | null;
  readonly state: IndexBuildState;
  readonly unique: boolean;
  /** Committed batches, over every execution. */
  readonly batches: number;
}

/**
 * `ZOVA_CONSTRAINT` from a unique build's start that found a duplicate key:
 * nothing was left, and `violation` names the key.
 */
export class IndexBuildRefusedError extends ZovaError {
  readonly violation: IndexBuildViolation;

  constructor(error: ZovaError, violation: IndexBuildViolation) {
    super(error.code, error.status, error.message);
    this.name = "IndexBuildRefusedError";
    this.violation = violation;
  }
}

/** Attach a start's refusal, if the native database recorded one. */
export function withRefusal(database: native.NativeDatabase, error: unknown): unknown {
  const normalized = normalizeNativeError(error);
  if (normalized instanceof ZovaError && normalized.code === "ZOVA_CONSTRAINT") {
    const violation = database.takeIndexBuildRefusal();
    if (violation !== null && violation !== undefined) {
      return new IndexBuildRefusedError(normalized, violation as IndexBuildViolation);
    }
  }
  return normalized;
}

/**
 * One execution of an online index build, from `startIndexBuild`,
 * `resumeIndexBuild` or `cancelIndexBuild`. While it is open its database
 * cannot close. `close` releases the handle only: the build's durable state
 * stays, and `resumeIndexBuild` continues it later. Cancelling is explicit.
 */
export class IndexBuild {
  readonly #native: native.NativeIndexBuild;

  constructor(build: native.NativeIndexBuild) {
    this.#native = build;
  }

  get closed(): boolean {
    return this.#native.closed;
  }

  /**
   * One bounded step: a batch, a validation slice or a cleanup transaction.
   * True when the build, or its cancellation, is done. A unique build that
   * finds a duplicate key throws `ZOVA_CONSTRAINT` after removing the index
   * and its state; `violation()` names the key.
   */
  step(): boolean {
    return callNative(() => this.#native.step());
  }

  /** Step until done, on this thread. */
  run(): void {
    while (!this.step()) {
      // Each step is bounded by the batch budget.
    }
  }

  /**
   * Step until done on the worker thread pool. `progress`, `cancel` and calls
   * on the same `Database` wait for the step in progress, blocking this
   * thread, and run before the next step. Aborting `signal` stops at the next step boundary and
   * rejects with `ZOVA_INTERRUPTED`; the build stays resumable.
   */
  async runAsync(options?: { readonly signal?: AbortSignal }): Promise<void> {
    const signal = options?.signal;
    let token: native.NativeCancelToken | undefined;
    const onAbort = () => token?.cancel();
    if (signal !== undefined) {
      token = new native.NativeCancelToken();
      if (signal.aborted) {
        token.cancel();
      } else {
        signal.addEventListener("abort", onAbort, { once: true });
      }
    }
    try {
      await this.#native.asyncRun(token);
    } catch (error) {
      throw normalizeNativeError(error);
    } finally {
      signal?.removeEventListener("abort", onAbort);
    }
  }

  /** Cancel the build: later steps remove the index and its state. */
  cancel(): void {
    callNative(() => this.#native.cancel());
  }

  progress(): IndexBuildProgress {
    return callNative(() => this.#native.progress()) as IndexBuildProgress;
  }

  /** The duplicate key that refused a unique build, or null. */
  violation(): IndexBuildViolation | null {
    return (callNative(() => this.#native.violation()) ?? null) as IndexBuildViolation | null;
  }

  /** Release the handle; never cancels the build. Closing twice is a no-op. */
  close(): void {
    this.#native.close();
  }
}
