/**
 * Prepared transactions (2.0 alpha surface, #410): a participant's side of
 * a two-phase commit run by an external coordinator, on a CWAL set.
 *
 * `Database.beginPreparable` starts a transaction that declares the members
 * it reads and writes; `Database.prepareTransaction` makes its changes
 * durable but invisible under a coordinator-chosen 16-byte id and ends it.
 * Any writer handle of the set, in any process and also after a crash, then
 * resolves it with `Database.resolvePrepared`.
 *
 * While a query is open on the handle, a prepare throws
 * `ZOVA_OBJECT_TRANSACTION_ACTIVE`: nothing was prepared or changed, and the
 * transaction is still open. End the query (a statement that has not returned
 * its last row, `returning` rows that are not all read, an object reader) and
 * prepare again, or roll back.
 *
 * Any other failed prepare was rolled back. `ZOVA_INVALID_ARGUMENT`, `ZOVA_MISUSE`,
 * `ZOVA_READ_ONLY`, `ZOVA_BUSY`, `ZOVA_CONFLICT`, `ZOVA_PREPARED_ID_IN_USE`
 * and `ZOVA_REPLICATION_STANDBY` mean nothing was prepared (`isDefinitelyNotPrepared`). Any other error may follow a prepare
 * that became durable: ask `preparedOutcome(xid)` (from a new handle after
 * `ZOVA_COMMIT_SET_BROKEN`) and resolve a prepared one as the coordinator
 * decides. Ending the local transaction never means that no durable prepare
 * exists.
 *
 * A prepared transaction holds every member it declared, for reading or
 * writing. While it holds a member:
 * - A prepared-member write refusal returns ZOVA_BUSY immediately,
 *   regardless of the configured busy timeout.
 * - The transaction remains open and may continue operating on other
 *   members, subject to normal isolation checks.
 * - Retrying the refused write inside the same OCC transaction is not a
 *   valid retry strategy: it returns Busy while the hold exists and
 *   Conflict after resolution.
 * - To perform that write, the caller must restart the transaction after
 *   resolution.
 * - A prepare-time read-hold refusal is different: it rolls back the
 *   transaction and constitutes an immediate no vote.
 *
 * A prepared transaction's commit delivers no notifications; its durable
 * effects, change tracking included, apply with its commit. Ids are never
 * reused, also not after `forgetPrepared`. A file-level copy of a set with
 * prepared transactions refuses read-write opens until they are resolved on
 * the original installation. Standbys refuse prepared transactions
 * (`ZOVA_REPLICATION_STANDBY`).
 */

import type { NativePreparedResolution, NativePreparedToken } from "../index.js";

import { ZovaError } from "./errors.js";
import { commitTokenFromNative, type CommitToken } from "./replication.js";

/** A member: `"main"`, or a bound store by kind and name (default "default"). */
export type PreparedMember =
  | "main"
  | { kind: "object" | "vector" | "graph"; name?: string };

/** The members a preparable transaction reads and writes (at least one write). */
export interface PreparableScope {
  reads?: PreparedMember[];
  writes: PreparedMember[];
}

export type PreparedDecision = "commit" | "abort";

/** `"prepared"` is in doubt; `"unknown"` was never prepared, failed before it was durable, or was forgotten. */
export type PreparedOutcome = "unknown" | "prepared" | "committed" | "aborted";

/**
 * The replication token of a prepare or a resolution that succeeded.
 *
 * - `"not_replicated"`: the set has no source history. It never replicated,
 *   stopped, or was promoted and not enabled again. There is nothing to wait
 *   for.
 * - `"available"`: `token` covers the operation: wait for it with
 *   `Standby.wait`, or compare its position. It alone proves no standby
 *   receipt and no durability on the source: the envelope it names may not
 *   exist yet.
 * - `"unavailable"`: the set replicates, but no token can be shown to cover
 *   the operation. Not a failure or an abort, and no statement about
 *   replication: the call's own result stands. `Database.commitToken` says
 *   why, or gives a token later.
 */
export type PreparedToken =
  | { state: "not_replicated" }
  | { state: "available"; token: CommitToken }
  | { state: "unavailable" };

/**
 * What `resolvePrepared` recorded: the outcome after the call, whether this
 * call recorded it, and the token that covers it. A retry's token may be
 * lower than the first call's, or in a newer history. An unknown id leaves
 * nothing to cover: its state is `"unavailable"`, or `"not_replicated"`
 * without a history.
 */
export interface PreparedResolution {
  outcome: PreparedOutcome;
  recorded: boolean;
  token: PreparedToken;
}

/** An outstanding prepared transaction; `installed` false: prepared on another installation (a file-level copy). */
export interface PreparedTransaction {
  xid: Uint8Array;
  installed: boolean;
}

const definitelyNotPrepared = new Set([
  "ZOVA_INVALID_ARGUMENT",
  "ZOVA_MISUSE",
  "ZOVA_READ_ONLY",
  "ZOVA_BUSY",
  "ZOVA_CONFLICT",
  "ZOVA_OBJECT_TRANSACTION_ACTIVE",
  "ZOVA_PREPARED_ID_IN_USE",
  "ZOVA_REPLICATION_STANDBY",
]);

/**
 * Whether an error thrown by `prepareTransaction` means that nothing was
 * prepared. `ZOVA_OBJECT_TRANSACTION_ACTIVE` also means that the transaction
 * is still open: end the open query and prepare again, or roll back. When
 * false, the transaction may be prepared: ask
 * `preparedOutcome`. It speaks only about the attempt that threw `error`:
 * repeating an uncertain prepare throws `ZOVA_MISUSE`, although the first
 * attempt may be durable. Pass it no other call's error: `ZOVA_BUSY` from
 * `preparedOutcome` is not a no vote.
 */
export function isDefinitelyNotPrepared(error: unknown): boolean {
  return error instanceof ZovaError && definitelyNotPrepared.has(error.code);
}

/** @internal */
export function preparedToken(raw: NativePreparedToken): PreparedToken {
  // The native addon throws UnknownCodeError for a state it does not know.
  return raw.token == null
    ? { state: raw.state as "not_replicated" | "unavailable" }
    : { state: "available", token: commitTokenFromNative(raw.token) };
}

/** @internal */
export function preparedResolution(raw: NativePreparedResolution): PreparedResolution {
  return {
    outcome: raw.outcome as PreparedOutcome,
    recorded: raw.recorded,
    token: preparedToken(raw.token),
  };
}

/** @internal */
export function nativeMembers(members: PreparedMember[] | undefined): { kind: string; name?: string }[] {
  return (members ?? []).map((member) =>
    member === "main" ? { kind: "main" } : { kind: member.kind, name: member.name },
  );
}
