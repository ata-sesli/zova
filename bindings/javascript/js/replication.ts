import native = require("../index.js");

import { callNative } from "./errors.js";

/** What a primary does when a standby falls behind its retention limits. */
export type ReplicationPolicyName = "invalidate" | "retain" | "backpressure";

/** Options for `enableReplication`. A byte limit of 0 or unset selects the default limit. */
export interface ReplicationOptions {
  /** `"invalidate"` (the default), `"retain"` or `"backpressure"`. */
  policy?: ReplicationPolicyName;
  copyLagLimitBytes?: number;
  retentionLimitBytes?: number;
}

/**
 * A replication position: the history id as 32 lowercase hex characters and
 * the number of commits in that history (`k`).
 */
export interface ReplicationPosition {
  historyId: string;
  k: number;
}

export interface StandbyPositions {
  received: ReplicationPosition;
  applied: ReplicationPosition;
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

  close(): void {
    this.#native.close();
  }
}
