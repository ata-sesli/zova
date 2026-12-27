import native = require("../index.js");

import { callNative, normalizeNativeError, type UnknownName } from "./errors.js";

/** What a primary does when a standby falls behind its retention limits. */
export type ReplicationPolicyName = "invalidate" | "retain" | "backpressure";

/**
 * Options for `enableReplication` and `setReplicationOptions`. A byte limit of
 * 0 or unset selects the default limit.
 */
export interface ReplicationOptions {
  /** `"invalidate"` (the default), `"retain"` or `"backpressure"`. */
  policy?: ReplicationPolicyName;
  copyLagLimitBytes?: number;
  retentionLimitBytes?: number;
  /**
   * The producer's minimum time between cuts in milliseconds; commits within
   * it share one envelope. 0 or unset selects the default (50 ms).
   */
  minCutIntervalMs?: number;
}

/** Why a replication history was invalidated. */
export type InvalidationReasonName =
  | "copy_lag"
  | "retention"
  | "discontinuity"
  | "manual"
  | UnknownName;

export interface ReplicationInvalidation {
  reason: InvalidationReasonName;
  /** The last envelope of the history that stays valid. */
  lastValidK: number;
  /** Unix milliseconds, one-second precision. */
  timeMs: number;
}

/**
 * The replication status of a set. On a set without replication `enabled` is
 * false, `historyId` is empty and the numbers are 0.
 */
export interface ReplicationStatus {
  enabled: boolean;
  historyId: string;
  /** The last envelope cut; 0 before the first cut. */
  lastK: number;
  /** Committed bytes not yet copied into the history. */
  copyLagBytes: number;
  /** Bytes the history retains. */
  retainedBytes: number;
  /** A producer holds the set's producer lease. */
  producerRunning: boolean;
  /** Set once the history is invalidated; `remintHistory` starts a new one. */
  invalidation?: ReplicationInvalidation;
  /**
   * Main has not adopted `historyId` yet. Replication state is node-local:
   * an enable or a re-mint names the new history in the node state, and main
   * adopts it later in a commit of its own that never waits (a busy main or a
   * prepared transaction holding it defers it).
   */
  historyAdoptionPending: boolean;
  /** Main's own history id, absent when it has none; `historyId` once adopted. */
  mainHistoryId?: string;
  /** Store slots whose file the node state routes elsewhere than main's row. */
  pathAdoptionPending: number;
  /**
   * Prepared transactions open, neither committed nor aborted, in the history
   * at `lastK` (at most 8); not how many are held now, which
   * `Database.preparedTransactions` lists.
   */
  openPreparedRecords: number;
  /** Prepare files of resolved transactions that wait to be removed. */
  retiredPreparedSidecars: number;
}

/**
 * A replication position: the history id as 32 lowercase hex characters and
 * the last envelope number in that history (`k`), 0 at its start.
 */
export interface ReplicationPosition {
  historyId: string;
  k: number;
}

export interface StandbyPositions {
  received: ReplicationPosition;
  applied: ReplicationPosition;
}

/** The standby position `Standby.wait` waits for. */
export type StandbyPositionName = "received" | "applied";

/**
 * @internal A token the native library returned with an operation that
 * completed. Not validated: an error here would read as that operation's.
 */
export let commitTokenFromNative: (bytes: Uint8Array) => CommitToken;

/**
 * Alpha: a commit token: the cut of a source history that holds every commit
 * finished on the set before `Database.commitToken()` returned it, on any
 * handle. `toBytes()` is portable: store it or send it to another process or
 * machine, rebuild it with `CommitToken.fromBytes`, and wait on it with
 * `Standby.wait` on any standby of the same history.
 */
export class CommitToken {
  readonly #bytes: Uint8Array;

  private constructor(bytes: Uint8Array) {
    this.#bytes = bytes;
  }

  /**
   * A token from its 64 portable bytes. Throws `ZOVA_INVALID_ARGUMENT` for a
   * wrong length, an unknown version or nonzero reserved bytes.
   */
  static fromBytes(bytes: Uint8Array): CommitToken {
    const copy = Uint8Array.from(bytes);
    callNative(() => native.commitTokenPosition(copy));
    return new CommitToken(copy);
  }

  static {
    commitTokenFromNative = (bytes) => new CommitToken(bytes);
  }

  /** The token's 64 portable bytes. */
  toBytes(): Uint8Array {
    return Uint8Array.from(this.#bytes);
  }

  /** The history and cut the token names; `k` 0 means no replication envelope is needed yet. */
  position(): ReplicationPosition {
    return callNative(() => native.commitTokenPosition(this.#bytes));
  }
}

/**
 * Alpha: a replication standby. It receives envelopes from a primary and
 * applies them in order. Open the standby database itself with
 * `Database.open(path, { readOnly: true })`; a read-write open throws
 * `ZOVA_REPLICATION_STANDBY`. One handle at a time applies to a standby: a
 * second `open` throws `ZOVA_BUSY`.
 */
export class Standby {
  readonly #native: native.NativeStandby;

  private constructor(standby: native.NativeStandby) {
    this.#native = standby;
  }

  /**
   * Create a standby database at `path` from the bootstrap in `bootstrapDir`.
   * Throws `ZOVA_DESTINATION_EXISTS` when `path` exists and
   * `ZOVA_REPLICATION_NEEDS_BOOTSTRAP` when the bootstrap is missing.
   */
  static create(path: string, bootstrapDir: string): void {
    callNative(() => native.NativeStandby.create(path, bootstrapDir));
  }

  static open(path: string): Standby {
    return new Standby(callNative(() => native.NativeStandby.open(path)));
  }

  /**
   * Store one envelope received from the primary. A damaged envelope throws
   * `ZOVA_REPLICATION_ENVELOPE_CORRUPT`.
   */
  receive(envelope: Uint8Array): void {
    callNative(() => this.#native.receive(envelope));
  }

  /** Apply up to `maxEnvelopes` received envelopes (0 for all); returns how many were applied. */
  apply(maxEnvelopes = 0): number {
    return callNative(() => this.#native.apply(maxEnvelopes));
  }

  positions(): StandbyPositions {
    return callNative(() => this.#native.positions());
  }

  /**
   * How many prepared transactions are open, neither committed nor aborted,
   * in the history at the applied position (at most 8): those that a
   * promotion there leaves in doubt.
   */
  openPreparedRecords(): number {
    return callNative(() => this.#native.openPreparedRecords());
  }

  /**
   * The ids (16 bytes each) of the prepared transactions
   * `openPreparedRecords` counts, ascending. Envelopes received but not
   * applied do not count, and `promote` applies them first. The list does
   * not show that every vote reached the standby: compare its received
   * position with the prepares' tokens before a promotion.
   */
  openPreparedXids(): Uint8Array[] {
    return callNative(() => this.#native.openPreparedXids());
  }

  /**
   * Wait on the worker thread pool until the standby's `which` position
   * reaches `token`, or `timeoutMs` passes (unset waits without limit; 0
   * checks once); resolves to whether it was reached. Rejects with
   * `ZOVA_REPLICATION_HISTORY_MISMATCH` for a token of another history, and
   * with `ZOVA_MISUSE` when the standby is closed or promoted while it
   * waits. Each pending wait occupies a worker thread.
   */
  async wait(
    token: CommitToken,
    which: StandbyPositionName = "applied",
    timeoutMs?: number,
  ): Promise<boolean> {
    try {
      return await this.#native.wait(token.toBytes(), which, timeoutMs);
    } catch (error) {
      throw normalizeNativeError(error);
    }
  }

  /**
   * Apply every received envelope, then turn the standby into an ordinary
   * writable CWAL set at its path; returns the last applied position of the
   * history it followed. The promoted set does not replicate:
   * `enableReplication` on it mints a new history. Closes the standby
   * whatever the result. Throws `ZOVA_BUSY` while a reader has the standby
   * open (nothing changes) and `ZOVA_DESTINATION_EXISTS` if `<path>-stores`
   * exists. After a crash or another error, open the standby and promote
   * again; if `open` throws `ZOVA_REPLICATION_NEEDS_BOOTSTRAP`, the set is
   * already promoted. While a promotion runs, `open` throws `ZOVA_BUSY`.
   * After an interrupted one a read-only open of the set throws
   * `ZOVA_COMMIT_SET_NEEDS_REPAIR`, whose message says how to finish it.
   */
  promote(): ReplicationPosition {
    return callNative(() => this.#native.promote());
  }

  /** Close the standby; a pending `wait` rejects with `ZOVA_MISUSE`. */
  close(): void {
    this.#native.close();
  }
}

/** Options for `Producer.open`. */
export interface ProducerOptions {
  /** Overrides the set's minimum time between cuts; 0 or unset uses the set's. */
  minCutIntervalMs?: number;
}

/**
 * Alpha: the producer of a replication-enabled set. It cuts every new commit
 * into envelopes, which `Database.readEnvelope` returns. One producer per set
 * (`ZOVA_BUSY`). `run()` works on the worker thread pool until `stop()` or
 * `close()`; it rejects with `ZOVA_REPLICATION_HISTORY_INVALIDATED` or
 * `ZOVA_REPLICATION_HISTORY_DISCONTINUITY` once the history is invalidated.
 */
export class Producer {
  readonly #native: native.NativeProducer;

  private constructor(producer: native.NativeProducer) {
    this.#native = producer;
  }

  static open(path: string, options: ProducerOptions = {}): Producer {
    return new Producer(
      callNative(() => native.NativeProducer.open(path, options.minCutIntervalMs)),
    );
  }

  /** Cut commits into envelopes until `stop()` or `close()`. */
  async run(): Promise<void> {
    try {
      await this.#native.run();
    } catch (error) {
      throw normalizeNativeError(error);
    }
  }

  /** Make `run()` resolve; also before it starts. */
  stop(): void {
    callNative(() => this.#native.stop());
  }

  /** Stop `run()`; the producer is released once it returns. */
  close(): void {
    this.#native.close();
  }
}
