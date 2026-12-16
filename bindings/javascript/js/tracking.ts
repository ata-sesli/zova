import type { UnknownName } from "./errors.js";

/** A key or row value: null, a 64-bit integer, a float, text or bytes. */
export type TrackingValue = bigint | number | string | Uint8Array | null;

/**
 * Budgets that bound a tracked table's retained history. Past a budget the
 * oldest revisions are dropped and the consumers that still need them expire;
 * past a hard limit (a multiple of the budgets) writes to the table throw
 * `ZOVA_TRACKING_BACKPRESSURE`.
 */
export interface TrackingBudgets {
  /** Retained log rows (changed keys); above 0. */
  keys: number;
  /** Retained logical bytes; above 0. */
  bytes: number;
  /** Hard limit on retained history, in budgets; 0 or unset selects 2. */
  retainedMultiplier?: number;
  /** Hard limit on reclaimable history, in budgets; 0 or unset selects 1. */
  reclaimableMultiplier?: number;
}

/** When a consumer expires on its own; 0 or unset means no limit. */
export interface TrackingConsumerOptions {
  /** Revisions the head may run past the consumer's acknowledged revision. */
  lagLimit?: number;
  /** Wall-clock milliseconds since the last acknowledgement. */
  leaseMs?: number;
}

export interface TrackingReadOptions {
  /** Entries per page; 0 or unset selects 1000. */
  limit?: number;
  /** Read no rows. */
  keysOnly?: boolean;
}

/** Why a consumer expired. */
export type TrackingExpiryName = "key_budget" | "byte_budget" | "lag_limit" | "lease" | UnknownName;

/** One changed key at the revision of its latest change. */
export interface TrackingEntry {
  revision: number;
  /** The rowid, or the PRIMARY KEY columns in order. */
  key: TrackingValue[];
  /** The row in the page's column order; absent when deleted or keys-only. */
  row?: TrackingValue[];
  deleted: boolean;
}

/**
 * A page of changes read in one snapshot. Every change through
 * `ackRevision` is in this page or an earlier one of the sequence:
 * acknowledge it once they are applied. `cursor` resumes after the page.
 */
export interface TrackingPage {
  entries: TrackingEntry[];
  columns: string[];
  cursor: Uint8Array;
  ackRevision: number;
  head: number;
  reachedHead: boolean;
}

export interface TrackingConsumerStatus {
  name: string;
  /** The acknowledged revision. */
  revision: number;
  lag: number;
  /** Absent unless the consumer expired. */
  expiry?: TrackingExpiryName;
  /** Registered before the last reset. */
  stale: boolean;
}

export interface TrackingStatus {
  /** For diagnostics: a new id after untrack and track. */
  id: number;
  /** Absent once the table was dropped. */
  table?: string;
  incarnation: number;
  head: number;
  floor: number;
  rowsRetained: number;
  bytesRetained: number;
  rowsReclaimable: number;
  bytesReclaimable: number;
  budgets: Required<TrackingBudgets>;
  enforcementBehind: boolean;
  oversizedRevision: boolean;
  /** Writes refused by backpressure on this handle. */
  refused: number;
  /** Absent unless asked for. */
  physicalPages?: number;
  consumers: TrackingConsumerStatus[];
}
