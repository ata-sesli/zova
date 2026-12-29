import native = require("../index.js");

import { callNative, normalizeNativeError, ZovaError } from "./errors.js";
import { FreshBuild } from "./fresh-build.js";
import { graphKeys } from "./graph.js";
import type {
  GraphDegreeOptions,
  GraphEdge,
  GraphEdgeInput,
  GraphEdgePayloadReplacement,
  GraphFreshEdgeInput,
  GraphFreshKeys,
  GraphFreshNodeInput,
  GraphInfo,
  GraphKeyedDegreeOptions,
  GraphKeyedEdge,
  GraphKeyedNeighbor,
  GraphKeyedNode,
  GraphKeys,
  GraphNeighbor,
  GraphNeighborsOptions,
  GraphNode,
  GraphNodeInput,
  GraphScanOptions,
  GraphScanPage,
  GraphWalkDirectionOptions,
  GraphWalkDirectionProfiled,
  GraphWalkItem,
  GraphWalkOptions,
} from "./graph.js";
import {
  ObjectReader,
  ObjectSeekableReader,
  ObjectWriter,
  type ObjectCompression,
  type ObjectManifest,
  type ObjectManifestChunkInput,
  type ObjectPutOptions,
} from "./object.js";
import { sqlFunctionTrampoline } from "./sql-function.js";
import type { SqlFunction, SqlFunctionOptions } from "./sql-function.js";
import type {
  TrackingBudgets,
  TrackingConsumerOptions,
  TrackingExpiryName,
  TrackingPage,
  TrackingReadOptions,
  TrackingStatus,
} from "./tracking.js";
import { CommitToken } from "./replication.js";
import { IndexBuild, withRefusal } from "./index-build.js";
import type { IndexBuildOptions, IndexBuildStatus } from "./index-build.js";
import { nativeMembers, preparedResolution, preparedToken } from "./prepared.js";
import type {
  PreparableScope,
  PreparedDecision,
  PreparedOutcome,
  PreparedResolution,
  PreparedToken,
  PreparedTransaction,
} from "./prepared.js";
import type {
  ReplicationOptions,
  ReplicationPosition,
  ReplicationStatus,
} from "./replication.js";
import { Statement } from "./statement.js";
import { GraphStoreView, ObjectStoreView, VectorStoreView } from "./store-view.js";
import type { StoreView } from "./store-view.js";
import { Subscription } from "./subscription.js";
import {
  checkpointedMember, nativeExtensionOptions, reclaimedMember,
} from "./types.js";
import type {
  BoundStoreInfo, CheckpointedMember, CheckpointModeName, SplitStoreCounts,
  DropLostStoresOptions, DroppedStores, LostStore, StoreEntry, StoreKind, StoreMove, StoreRole,
  CreateOptions, ExtensionInfo, ExtensionOptions, FormatInfo, KvEntry, KvScanOptions, KvScanPage, OpenOptions, ReclaimedMember,
  ReclaimOptions,
} from "./types.js";
import type {
  Vector,
  VectorCollectionInfo,
  VectorCollectionOptions,
  VectorInput,
  VectorMultiI8SearchOptions,
  VectorSearchOptions,
  VectorSearchResult,
  VectorValues,
} from "./vector.js";

function isPromiseLike(value: unknown): value is PromiseLike<unknown> {
  return (
    (typeof value === "object" || typeof value === "function") &&
    value !== null &&
    "then" in value &&
    typeof value.then === "function"
  );
}

export class Database {
  readonly #native: native.NativeDatabase;

  private constructor(database: native.NativeDatabase) {
    this.#native = database;
  }

  static create(path: string, extensions?: ExtensionOptions): Database {
    return new Database(
      callNative(() => native.NativeDatabase.create(path, nativeExtensionOptions(extensions))),
    );
  }

  /** Create a new database with creation-time settings such as page size. */
  static createWithOptions(path: string, options: CreateOptions = {}): Database {
    return new Database(
      callNative(() => native.NativeDatabase.createWithOptions(path, options.pageSize)),
    );
  }

  static createMemory(): Database {
    return new Database(callNative(() => native.NativeDatabase.createMemory()));
  }

  static restoreBackupToMemory(source: string, verify = true): Database {
    return new Database(
      callNative(() => native.restoreBackupToMemory(source, verify)),
    );
  }

  static open(path: string, options: OpenOptions = {}): Database {
    return new Database(
      callNative(() =>
        native.NativeDatabase.open(path, {
          readOnly: options.readOnly,
          busyTimeoutMs: options.busyTimeoutMs,
          extensions: nativeExtensionOptions(options.extensions),
        }),
      ),
    );
  }

  /**
   * Open for extension maintenance without running installed extension hooks,
   * so `extensionUpgrade` and `extensionRebuild` can repair a database whose
   * extension check fails.
   */
  static openForExtensionUpgrade(path: string, options: OpenOptions = {}): Database {
    return new Database(
      callNative(() =>
        native.NativeDatabase.openForExtensionUpgrade(path, {
          readOnly: options.readOnly,
          busyTimeoutMs: options.busyTimeoutMs,
          extensions: nativeExtensionOptions(options.extensions),
        }),
      ),
    );
  }

  get closed(): boolean {
    return this.#native.closed;
  }

  close(): void {
    callNative(() => this.#native.close());
  }

  exec(sql: string): void {
    callNative(() => this.#native.exec(sql));
  }

  prepare(sql: string): Statement {
    return new Statement(callNative(() => this.#native.prepare(sql)));
  }

  begin(): void {
    callNative(() => this.#native.begin());
  }

  beginImmediate(): void {
    callNative(() => this.#native.beginImmediate());
  }

  commit(): void {
    callNative(() => this.#native.commit());
  }

  rollback(): void {
    callNative(() => this.#native.rollback());
  }

  savepoint(name: string): void;
  savepoint<T>(name: string, callback: (database: Database) => T): T;
  savepoint<T>(
    name: string,
    callback?: (database: Database) => T,
  ): T | void {
    const owned = callback !== undefined && !callNative(() => this.#native.inTransaction());
    callNative(() => this.#native.savepoint(name));
    if (callback === undefined) {
      return;
    }
    try {
      const value = callback(this);
      if (isPromiseLike(value)) {
        throw new ZovaError(
          "ZOVA_INVALID_ARGUMENT",
          1,
          "savepoint callback must be synchronous",
        );
      }
      this.releaseSavepoint(name);
      return value;
    } catch (error) {
      try {
        this.rollbackToSavepoint(name);
        this.releaseSavepoint(name);
      } catch {
        // Preserve the error that caused the savepoint to fail.
      }
      try {
        // End the transaction the savepoint started: a write left running
        // blocks its release, and a conflict waits for a rollback.
        if (owned && this.#native.inTransaction()) {
          this.#native.rollback();
        }
      } catch {
        // As above.
      }
      throw normalizeNativeError(error);
    }
  }

  rollbackToSavepoint(name: string): void {
    callNative(() => this.#native.rollbackToSavepoint(name));
  }

  releaseSavepoint(name: string): void {
    callNative(() => this.#native.releaseSavepoint(name));
  }

  transaction<T>(callback: (database: Database) => T): T {
    this.begin();
    try {
      const value = callback(this);
      if (isPromiseLike(value)) {
        throw new ZovaError(
          "ZOVA_INVALID_ARGUMENT",
          1,
          "transaction callback must be synchronous",
        );
      }
      this.commit();
      return value;
    } catch (error) {
      try {
        this.rollback();
      } catch {
        // Preserve the error that caused the transaction to fail.
      }
      throw normalizeNativeError(error);
    }
  }

  transactionImmediate<T>(callback: (database: Database) => T): T {
    this.beginImmediate();
    try {
      const value = callback(this);
      if (isPromiseLike(value)) {
        throw new ZovaError(
          "ZOVA_INVALID_ARGUMENT",
          1,
          "transaction callback must be synchronous",
        );
      }
      this.commit();
      return value;
    } catch (error) {
      try {
        this.rollback();
      } catch {
        // Preserve the error that caused the transaction to fail.
      }
      throw normalizeNativeError(error);
    }
  }

  setBusyTimeout(milliseconds: number): void {
    callNative(() => this.#native.setBusyTimeout(milliseconds));
  }

  vacuum(): void {
    callNative(() => this.#native.vacuum());
  }

  installExtension(name: string): void {
    callNative(() => this.#native.installExtension(name));
  }

  listExtensions(): ExtensionInfo[] {
    return callNative(() => this.#native.listExtensions());
  }

  extensionInfo(name: string): ExtensionInfo {
    return callNative(() => this.#native.extensionInfo(name));
  }

  checkExtension(name: string): void {
    callNative(() => this.#native.checkExtension(name));
  }

  checkExtensions(): void {
    callNative(() => this.#native.checkExtensions());
  }

  dropExtension(name: string): void {
    callNative(() => this.#native.dropExtension(name));
  }

  /** Run an installed extension's upgrade hook to the loaded version. */
  extensionUpgrade(name: string): void {
    callNative(() => this.#native.extensionUpgrade(name));
  }

  /** Run an installed extension's rebuild hook to recreate derived state. */
  extensionRebuild(name: string): void {
    callNative(() => this.#native.extensionRebuild(name));
  }

  /**
   * Register a scalar SQL function on this connection. `arity` -1 accepts any
   * number of arguments. Arguments arrive as `SqlValue`s: integers are
   * `bigint`, floats `number`. A thrown exception or an unsupported result
   * fails the statement with that message.
   *
   * The function runs synchronously while a statement steps. It must not use
   * this database or its statements: that call waits for the statement
   * already running and never returns.
   */
  registerFunction(
    name: string,
    arity: number,
    fn: SqlFunction,
    options: SqlFunctionOptions = {},
  ): void {
    callNative(() =>
      this.#native.registerFunction(
        name,
        arity,
        {
          deterministic: options.deterministic,
          directOnly: options.directOnly,
          innocuous: options.innocuous,
        },
        sqlFunctionTrampoline(fn),
      ),
    );
  }

  /** Start a fresh-build session; see `FreshBuild`. */
  beginFreshBuild(): FreshBuild {
    return new FreshBuild(callNative(() => this.#native.beginFreshBuild()));
  }

  /**
   * `storeFiles` copies every bound store into its own file beside the
   * destination, `<stem>.<kind>s.<name>.zova`, so each store file keeps every
   * table in it. Without it, a set whose stores are all named `default` is
   * copied into one file, and the copy fails with `ZOVA_MISUSE` when a store
   * file holds a table Zova does not own.
   *
   * Throws `ZOVA_BUSY`, and writes no file, while a query is open that was
   * open when this handle prepared a transaction, or that began beside it: it
   * reads rows that are not decided yet.
   */
  backupTo(destination: string, verify = true, storeFiles = false): void {
    callNative(() => this.#native.backupTo(destination, verify, storeFiles));
  }

  /**
   * `storeFiles` works as in `backupTo`, and so does `ZOVA_BUSY`. Into one
   * file it is also thrown, on every handle, while a prepared transaction
   * holds the main file.
   */
  compactTo(destination: string, verify = true, storeFiles = false): void {
    callNative(() => this.#native.compactTo(destination, verify, storeFiles));
  }

  /**
   * Release free pages of incremental auto-vacuum member files in place, each
   * step in its own short write transaction. Members are reported in a fixed
   * order: the main database, then each attached object, vector, and graph
   * store. Throws `ZOVA_OBJECT_TRANSACTION_ACTIVE` inside an explicit
   * transaction.
   */
  reclaimSpace(options: ReclaimOptions = {}): ReclaimedMember[] {
    return callNative(() =>
      this.#native.reclaimSpace(options.maxPages, options.stepPages),
    ).map(reclaimedMember);
  }

  /**
   * Run a WAL checkpoint on every member: the main database first, then each
   * attached object, vector and graph store. Members not in WAL mode report zero frames. Throws
   * `ZOVA_OBJECT_TRANSACTION_ACTIVE` inside a transaction.
   */
  checkpoint(mode: CheckpointModeName = "passive"): CheckpointedMember[] {
    return callNative(() => this.#native.checkpoint(mode)).map(checkpointedMember);
  }

  /**
   * Whether this handle cannot write: it was opened read-only, or a
   * read-write open found the database on read-only media, in a directory
   * this process cannot write in, or with its main file not writable, and
   * opened it read-only. Writes then fail with `ZOVA_READ_ONLY`.
   */
  isReadOnly(): boolean {
    return callNative(() => this.#native.isReadOnly());
  }

  /**
   * Alpha: enable replication on this CWAL set, so its commits are recorded
   * in a replication history a standby can follow. A set already
   * replicating is left as it is and keeps its options.
   *
   * It reopens the set through this handle. It needs a read-write handle on
   * a file (`ZOVA_MISUSE` for an in-memory database), outside a transaction
   * (`ZOVA_OBJECT_TRANSACTION_ACTIVE`), with no other handle on the set
   * (`ZOVA_BUSY`), and with no open statements, object readers or writers,
   * subscriptions, or registered SQL functions on this handle
   * (`ZOVA_MISUSE`): register SQL functions afterwards.
   * Outstanding prepared transactions stay prepared and held, and resolve in
   * the new history; if the members of one are no longer what it prepared,
   * this throws `ZOVA_PREPARED_MEMBER_CHANGED` and changes nothing.
   */
  enableReplication(options?: ReplicationOptions): void {
    callNative(() => this.#native.enableReplication(options));
  }

  /**
   * Alpha: stop replicating this set; it stays CWAL. A set that is not
   * replicating is left as it is. The preconditions of `enableReplication`
   * apply, and it throws `ZOVA_BUSY` while a prepared transaction is
   * outstanding.
   */
  disableReplication(): void {
    callNative(() => this.#native.disableReplication());
  }

  /**
   * Alpha: replace the policy and limits of this replication-enabled set.
   * Every handle of the set applies them from its next write or checkpoint.
   * A set without replication throws `ZOVA_MISUSE`.
   */
  setReplicationOptions(options?: ReplicationOptions): void {
    callNative(() => this.#native.setReplicationOptions(options));
  }

  /**
   * Track `table` (a table of main, by its current name): record the keys its
   * writes change, by revision, for named consumers. Throws
   * `ZOVA_TRACKING_ALREADY_TRACKED`. Every handle except a replication
   * standby records its writes; a plain SQLite connection cannot write a
   * tracked table.
   */
  trackTable(table: string, budgets: TrackingBudgets): void {
    callNative(() => this.#native.trackTable(table, budgets));
  }

  /** Stop tracking `table`; an orphaned table goes by the name it was tracked under. */
  untrackTable(table: string): void {
    callNative(() => this.#native.untrackTable(table));
  }

  /** Replace a tracked table's budgets; they apply at once. */
  setTrackingBudgets(table: string, budgets: TrackingBudgets): void {
    callNative(() => this.#native.setTrackingBudgets(table, budgets));
  }

  /**
   * Register `consumer` (or register it again) at the head; returns the
   * revision after which it reads. Registering again replaces the options,
   * clears an expiry and invalidates its earlier cursors.
   */
  registerTrackingConsumer(
    table: string,
    consumer: string,
    options?: TrackingConsumerOptions,
  ): number {
    return callNative(() => this.#native.registerTrackingConsumer(table, consumer, options));
  }

  unregisterTrackingConsumer(table: string, consumer: string): void {
    callNative(() => this.#native.unregisterTrackingConsumer(table, consumer));
  }

  /** Why `consumer` expired, or null while it is live. */
  trackingConsumerExpiry(table: string, consumer: string): TrackingExpiryName | null {
    return callNative(() => this.#native.trackingConsumerExpiry(table, consumer));
  }

  /**
   * Read the changes after `cursor` (unset: after the consumer's acknowledged
   * revision) in one snapshot: the open transaction's, or a read transaction
   * of its own. A cursor from before an untrack and track, a reset or a new
   * registration throws `ZOVA_TRACKING_INCARNATION_CHANGED`. In an open
   * transaction that changed tracked rows, a failure such as a disk error can
   * end that transaction: then every call throws `ZOVA_CONFLICT` until
   * `rollback()`.
   */
  readTrackingPage(
    table: string,
    consumer: string,
    cursor?: Uint8Array | null,
    options?: TrackingReadOptions,
  ): TrackingPage {
    return callNative(() =>
      this.#native.readTrackingPage(table, consumer, cursor ?? undefined, options),
    ) as TrackingPage;
  }

  /** `consumer` applied every change through `revision` (at most the head). */
  acknowledgeTracking(table: string, consumer: string, revision: number): void {
    callNative(() => this.#native.acknowledgeTracking(table, consumer, revision));
  }

  /** One bounded maintenance transaction; true while work remains. */
  maintainTracking(table: string): boolean {
    return callNative(() => this.#native.maintainTracking(table));
  }

  /** Drop the table's history and start a new incarnation. */
  resetTracking(table: string): void {
    callNative(() => this.#native.resetTracking(table));
  }

  /** The table's tracking state; `physicalPages` counts the history's pages. */
  trackingStatus(table: string, physicalPages = false): TrackingStatus {
    return callNative(() => this.#native.trackingStatus(table, physicalPages)) as TrackingStatus;
  }

  /**
   * Start building the index of `sql`, one `CREATE [UNIQUE] INDEX` statement
   * on a table of main, outside a transaction. Returns null for
   * `IF NOT EXISTS` when the index exists; a name in use throws
   * `ZOVA_INDEX_EXISTS`. A unique build refused at its start throws an
   * `IndexBuildRefusedError` naming the key; nothing is left.
   */
  startIndexBuild(sql: string, options?: IndexBuildOptions): IndexBuild | null {
    let build: native.NativeIndexBuild | null;
    try {
      build = this.#native.startIndexBuild(sql, options) ?? null;
    } catch (error) {
      throw withRefusal(this.#native, error);
    }
    return build === null ? null : new IndexBuild(build);
  }

  /** Continue the build of index `name` that an earlier execution left. */
  resumeIndexBuild(name: string, options?: IndexBuildOptions): IndexBuild {
    return new IndexBuild(callNative(() => this.#native.resumeIndexBuild(name, options)));
  }

  /**
   * Cancel the build of index `name`, or continue its interrupted
   * cancellation; the returned handle's steps do the work.
   */
  cancelIndexBuild(name: string, options?: IndexBuildOptions): IndexBuild {
    return new IndexBuild(callNative(() => this.#native.cancelIndexBuild(name, options)));
  }

  /** The durable status of the build of index `name`, or null. */
  indexBuildStatus(name: string): IndexBuildStatus | null {
    return (callNative(() => this.#native.indexBuildStatus(name)) ?? null) as IndexBuildStatus | null;
  }

  /** Every build's durable status, by name. */
  indexBuilds(): IndexBuildStatus[] {
    return callNative(() => this.#native.indexBuilds()) as IndexBuildStatus[];
  }

  /** Alpha: the replication status of this set; `enabled` is false without replication. */
  replicationStatus(): ReplicationStatus {
    return callNative(() => this.#native.replicationStatus()) as ReplicationStatus;
  }

  /**
   * Alpha: give up the current history and start a new one with a new
   * history id: the way out of `ZOVA_REPLICATION_HISTORY_DISCONTINUITY` and
   * of an invalidation. Existing standbys must be created again from a
   * bootstrap. Needs no other handle or producer on the set (`ZOVA_BUSY`).
   * A query still open from before this handle prepared a transaction gives
   * `ZOVA_BUSY` too: end it and call again.
   * Outstanding prepared transactions stay prepared and held, and resolve in
   * the new history; one whose members no longer match fails it with
   * `ZOVA_PREPARED_MEMBER_CHANGED` before anything changes.
   */
  remintHistory(): void {
    callNative(() => this.#native.remintHistory());
  }

  /**
   * Alpha: a `CommitToken` for every commit finished on the set so far, and
   * every prepare and resolution of a prepared transaction, on any handle.
   * Adds no work to commits; a read-only handle may take one. `ZOVA_BUSY` is
   * rare: another process stopped in the middle of a commit. Ask again.
   * Throws `ZOVA_OBJECT_TRANSACTION_ACTIVE` inside an open transaction,
   * `ZOVA_MISUSE` on a set without replication, and `ZOVA_REPLICATION_HISTORY_INVALIDATED` or
   * `ZOVA_REPLICATION_HISTORY_DISCONTINUITY` on an invalidated history.
   */
  commitToken(): CommitToken {
    return CommitToken.fromBytes(callNative(() => this.#native.commitToken()));
  }

  /**
   * Alpha (#410): start a transaction that `prepareTransaction` can prepare,
   * declaring the members it reads and writes. It waits up to the busy
   * timeout for them and never throws `ZOVA_CONFLICT`; `commit` and
   * `rollback` end it as usual. See prepared.ts for the contract, including
   * the five Busy points.
   */
  beginPreparable(scope: PreparableScope): void {
    callNative(() => this.#native.beginPreparable(nativeMembers(scope.writes), nativeMembers(scope.reads)));
  }

  /**
   * Alpha (#410): prepare the open preparable transaction as `xid` (16
   * bytes); the transaction ends whatever the result, with one exception: an
   * `xid` that is not 16 bytes throws `ZOVA_INVALID_ARGUMENT` before the
   * native call. Nothing was prepared and the transaction is still open: roll
   * it back. An error for which
   * `isDefinitelyNotPrepared` is false may follow a durable prepare: ask
   * `preparedOutcome(xid)`.
   *
   * Returns the prepare's replication token. A prepare never fails because of
   * its token. `UnknownCodeError` means that a newer native library returned
   * a token state this binding does not know: the transaction is prepared.
   */
  prepareTransaction(xid: Uint8Array): PreparedToken {
    return preparedToken(callNative(() => this.#native.prepareTransaction(xid)));
  }

  /**
   * Alpha (#410): record `decision` for `xid` and release its holds. A
   * retry returns the recorded outcome with `recorded` false, also after
   * the other decision. Either decision may throw:
   *
   * - `ZOVA_PREPARED_MEMBER_CHANGED`: an invariant violation, not a retryable
   *   conflict. Nothing was applied and the transaction stays prepared and
   *   held. An abort throws it only if the first member the transaction
   *   writes, which records the abort, is another store.
   * - `ZOVA_COMMIT_SET_NEEDS_REPAIR`: the prepare file of `xid` is damaged, or
   *   gone with no outcome recorded. The transaction stays prepared and held
   *   until the file is restored.
   * - `ZOVA_BUSY`: a prepare under `xid` is still running, or ended during the
   *   call, or another transaction held a member this call needs past the busy
   *   timeout. This call recorded nothing. Retry; it never proves an outcome.
   * - `ZOVA_CANT_OPEN`, `ZOVA_SQLITE_ERROR`, `ZOVA_COMMIT_SET_BROKEN` or
   *   another status not named here: the decision may already be recorded.
   *   Retry with the same decision, or ask `preparedOutcome`, from a new handle
   *   after `ZOVA_COMMIT_SET_BROKEN`.
   *
   * `UnknownCodeError` means that a newer native library returned a code this
   * binding does not know: the call completed. Ask `preparedOutcome`.
   */
  resolvePrepared(xid: Uint8Array, decision: PreparedDecision): PreparedResolution {
    return preparedResolution(callNative(() => this.#native.resolvePrepared(xid, decision)));
  }

  /**
   * Alpha (#410): the outcome of `xid`. A read-only handle may ask.
   *
   * `ZOVA_BUSY` means that there is no answer yet, and is neither vote: a
   * prepare under this id is still running, or its process died before it
   * finished and this handle could not recover it. A writer handle recovers
   * it, waiting up to its busy timeout; a read-only handle never does. Ask
   * again, from a writer handle.
   */
  preparedOutcome(xid: Uint8Array): PreparedOutcome {
    return callNative(() => this.#native.preparedOutcome(xid)) as PreparedOutcome;
  }

  /**
   * Alpha (#410): delete the recorded outcome of `xid`; true when there was
   * one. Throws `ZOVA_BUSY` while `xid` is held: an unresolved prepared
   * transaction is never discarded. The id must still never be reused.
   *
   * On a set that replicates, neither call it nor let the coordinator forget
   * its decision before every standby that may be promoted has received the
   * resolution's token: one promoted without the resolution still has `xid`
   * prepared. Without a token, see "With replication" in docs/concurrency.md.
   */
  forgetPrepared(xid: Uint8Array): boolean {
    return callNative(() => this.#native.forgetPrepared(xid));
  }

  /** Alpha (#410): the outstanding prepared transactions of the set. */
  preparedTransactions(): PreparedTransaction[] {
    return callNative(() => this.#native.preparedTransactions());
  }

  /** Alpha: the history id and the last cut (`k` 0 before the first cut). */
  historyPosition(): ReplicationPosition {
    return callNative(() => this.#native.historyPosition());
  }

  /**
   * Alpha: envelope `k` of history `historyId`, to ship to a standby. Throws
   * `ZOVA_REPLICATION_ENVELOPE_NOT_READY` before it is cut,
   * `ZOVA_REPLICATION_HISTORY_UNAVAILABLE` once it is no longer retained and
   * `ZOVA_REPLICATION_HISTORY_MISMATCH` for another history.
   */
  readEnvelope(historyId: string, k: number): Uint8Array {
    return callNative(() => this.#native.readEnvelope(historyId, k));
  }

  /**
   * Alpha: write a bootstrap of the live set to `destDir`, a directory that
   * must not exist yet, and return its cut; `Standby.create` starts a standby
   * from it. Other handles keep committing meanwhile. `standbyName` (1 to 64
   * bytes) also registers that standby for retention at the cut; without
   * one, register it with `acknowledge` before a later cut starts a new
   * segment. Needs a read-write handle (`ZOVA_READ_ONLY`) outside a
   * transaction (`ZOVA_OBJECT_TRANSACTION_ACTIVE`), on a set with
   * replication (`ZOVA_MISUSE`).
   */
  exportBootstrap(destDir: string, standbyName?: string): ReplicationPosition {
    return callNative(() => this.#native.exportBootstrap(destDir, standbyName));
  }

  /**
   * Alpha: report that standby `standbyName` received every envelope through
   * `received` and applied every one through `applied`. The history keeps
   * every envelope after the lowest received position (or export
   * registration) of its registered standbys, up to the retention limit
   * under the set's policy. Positions only advance; the first
   * acknowledgement of a new name registers it (at most 32). Throws
   * `ZOVA_REPLICATION_HISTORY_MISMATCH` for another history,
   * `ZOVA_REPLICATION_HISTORY_UNAVAILABLE` for a standby that retention
   * expired, and `ZOVA_INVALID_ARGUMENT` for a position past the last cut,
   * `applied` past `received`, a bad name or a 33rd name.
   */
  acknowledge(
    standbyName: string,
    received: ReplicationPosition,
    applied: ReplicationPosition,
  ): void {
    callNative(() => this.#native.acknowledge(standbyName, received, applied));
  }

  /**
   * Alpha: stop retaining history for standby `standbyName`; segments only it
   * held are reclaimed. An unknown name is not an error.
   */
  forgetStandby(standbyName: string): void {
    callNative(() => this.#native.forgetStandby(standbyName));
  }

  /**
   * Bind the store file at `path` as the store `name` (default "default") of
   * `role`. A database binds up to 30 stores, several of each role; names
   * match `[a-z][a-z0-9_]{0,31}` (`ZOVA_INVALID_ARGUMENT`). The path is
   * recorded as given. Throws `ZOVA_BOUND_STORE_EXISTS` when that store, or
   * that file, is already bound, and, for the first store of a role, while
   * this database still holds data of that role (`splitStore` moves it
   * instead); `ZOVA_BOUND_STORE_LIMIT` when 30 stores are bound.
   *
   * Once a role has a store, the calls of that role on this database go to
   * its "default" store (`ZOVA_BOUND_STORE_NOT_FOUND` when it has none);
   * `store` reaches the others.
   *
   * Bind, split and unbind need a read-write handle (`ZOVA_READ_ONLY`)
   * outside a transaction (`ZOVA_OBJECT_TRANSACTION_ACTIVE`), under either
   * commit protocol, on a set without replication (`ZOVA_MISUSE`). Changing
   * an object store also needs no open object writers or readers
   * (`ZOVA_MISUSE`).
   */
  bindStore(role: StoreRole, path: string, name?: string): void {
    callNative(() => this.#native.bindStore(role, path, name));
  }

  /**
   * Create a store file at `path`, move this database's data of `role` into
   * it in one transaction, and bind it as the store `name` (default
   * "default"). Throws `ZOVA_BOUND_STORE_EXISTS` when `role` already has a
   * store.
   */
  splitStore(role: StoreRole, path: string, name?: string): SplitStoreCounts {
    return callNative(() => this.#native.splitStore(role, path, name));
  }

  /**
   * Remove the binding of the store `name` (default "default") of `role`
   * (`ZOVA_BOUND_STORE_NOT_FOUND` when there is none). The store file is
   * left as it is.
   */
  unbindStore(role: StoreRole, name?: string): void {
    callNative(() => this.#native.unbindStore(role, name));
  }

  /** The store `name` (default "default") of `role`, or `null`. */
  boundStore(role: StoreRole, name?: string): BoundStoreInfo | null {
    return callNative(() => this.#native.boundStore(role, name)) ?? null;
  }

  /** Every bound store, ordered by slot, read from one snapshot. */
  listStores(): StoreEntry[] {
    return callNative(() => this.#native.listStores()) as StoreEntry[];
  }

  /**
   * A view of the bound store `name` of `kind`: an `ObjectStoreView`,
   * `VectorStoreView` or `GraphStoreView` with only that kind's calls. It
   * shares this database's connection; its transaction calls act on this
   * database. Calls throw `ZOVA_BOUND_STORE_NOT_FOUND` once the store is
   * unbound. The view keeps this database's connection open until the view
   * is closed too.
   */
  store(kind: "objects" | "object", name: string): ObjectStoreView;
  store(kind: "vectors" | "vector", name: string): VectorStoreView;
  store(kind: "graphs" | "graph", name: string): GraphStoreView;
  store(kind: StoreKind, name: string): StoreView;
  store(kind: StoreKind, name: string): StoreView {
    const view = new Database(callNative(() => this.#native.store(kind, name)));
    switch (kind) {
      case "objects":
      case "object":
        return new ObjectStoreView(view);
      case "vectors":
      case "vector":
        return new VectorStoreView(view);
      default:
        return new GraphStoreView(view);
    }
  }

  lastInsertRowid(): bigint {
    return callNative(() => this.#native.lastInsertRowid());
  }

  changes(): bigint {
    return callNative(() => this.#native.changes());
  }

  totalChanges(): bigint {
    return callNative(() => this.#native.totalChanges());
  }

  /**
   * Whether any member of this set (main and bound stores) changed since the
   * previous call on this handle: a commit through this handle, another
   * handle or another process. The first call returns true.
   */
  hasChanged(): boolean {
    return callNative(() => this.#native.hasChanged());
  }

  kvGet(namespace: Uint8Array, key: Uint8Array): Uint8Array | null {
    return callNative(() => this.#native.kvGet(namespace, key));
  }

  kvGetMany(
    namespace: Uint8Array,
    keys: readonly Uint8Array[],
  ): (Uint8Array | null)[] {
    return callNative(() =>
      this.#native.kvGetMany(namespace, [...keys]).map((value) => value ?? null),
    );
  }

  kvPut(namespace: Uint8Array, key: Uint8Array, value: Uint8Array): void {
    callNative(() => this.#native.kvPut(namespace, key, value));
  }

  kvPutMany(
    namespace: Uint8Array,
    entries: readonly KvEntry[],
  ): void {
    callNative(() =>
      this.#native.kvPutMany(
        namespace,
        entries.map((entry) => ({
          key: entry.key,
          value: entry.value,
        })),
      ),
    );
  }

  kvDelete(namespace: Uint8Array, key: Uint8Array): void {
    callNative(() => this.#native.kvDelete(namespace, key));
  }

  kvDeleteMany(namespace: Uint8Array, keys: readonly Uint8Array[]): void {
    callNative(() => this.#native.kvDeleteMany(namespace, [...keys]));
  }

  kvCount(namespace: Uint8Array): bigint {
    return callNative(() => this.#native.kvCount(namespace));
  }

  kvClearNamespace(namespace: Uint8Array): void {
    callNative(() => this.#native.kvClearNamespace(namespace));
  }

  /** Return one page of a namespace in ascending key byte order. */
  kvScan(namespace: Uint8Array, options: KvScanOptions): KvScanPage {
    return callNative(() => this.#native.kvScan(namespace, { ...options }));
  }

  /** Insert one entry only when its key is absent. Returns whether it was written. */
  kvPutIfAbsent(namespace: Uint8Array, key: Uint8Array, value: Uint8Array): boolean {
    return callNative(() => this.#native.kvPutIfAbsent(namespace, key, value));
  }

  /**
   * Replace one value only when the current value equals `expected` byte for
   * byte. A missing key never matches. Returns whether it was written.
   */
  kvCompareAndPut(
    namespace: Uint8Array,
    key: Uint8Array,
    expected: Uint8Array,
    value: Uint8Array,
  ): boolean {
    return callNative(() => this.#native.kvCompareAndPut(namespace, key, expected, value));
  }

  /**
   * Delete one entry only when its current value equals `expected` byte for
   * byte. A missing key never matches. Returns whether it was deleted.
   */
  kvCompareAndDelete(namespace: Uint8Array, key: Uint8Array, expected: Uint8Array): boolean {
    return callNative(() => this.#native.kvCompareAndDelete(namespace, key, expected));
  }

  listen(channel: string): Subscription {
    return Subscription.create(callNative(() => this.#native.listen(channel)));
  }

  notify(channel: string, payload: string): void {
    callNative(() => this.#native.notify(channel, payload));
  }

  /** Select chunk compression for objects written through this handle. */
  setObjectCompression(compression: ObjectCompression): void {
    callNative(() => this.#native.setObjectCompression(compression));
  }

  putObject(data: Uint8Array): Uint8Array {
    return callNative(() => this.#native.putObject(data));
  }

  putObjectWithOptions(
    data: Uint8Array,
    options: ObjectPutOptions,
  ): Uint8Array {
    return callNative(() => this.#native.putObjectWithOptions(data, options));
  }

  getObject(id: Uint8Array): Uint8Array {
    return callNative(() => this.#native.getObject(id));
  }

  readObjectRange(id: Uint8Array, offset: bigint, size: number): Uint8Array {
    return callNative(() => this.#native.readObjectRange(id, offset, size));
  }

  hasObject(id: Uint8Array): boolean {
    return callNative(() => this.#native.hasObject(id));
  }

  objectSize(id: Uint8Array): bigint {
    return callNative(() => this.#native.objectSize(id));
  }

  objectChunkCount(id: Uint8Array): bigint {
    return callNative(() => this.#native.objectChunkCount(id));
  }

  deleteObject(id: Uint8Array): void {
    callNative(() => this.#native.deleteObject(id));
  }

  objectManifest(id: Uint8Array): ObjectManifest {
    return callNative(() => this.#native.objectManifest(id));
  }

  getObjectChunk(hash: Uint8Array): Uint8Array {
    return callNative(() => this.#native.getObjectChunk(hash));
  }

  hasObjectChunk(hash: Uint8Array): boolean {
    return callNative(() => this.#native.hasObjectChunk(hash));
  }

  putObjectChunk(hash: Uint8Array, data: Uint8Array): void {
    callNative(() => this.#native.putObjectChunk(hash, data));
  }

  putObjectChunkWithOptions(
    hash: Uint8Array,
    data: Uint8Array,
    options: ObjectPutOptions,
  ): void {
    callNative(() => this.#native.putObjectChunkWithOptions(hash, data, options));
  }

  deleteObjectChunk(hash: Uint8Array): boolean {
    return callNative(() => this.#native.deleteObjectChunk(hash));
  }

  assembleObjectFromChunks(
    id: Uint8Array,
    sizeBytes: bigint,
    chunks: readonly ObjectManifestChunkInput[],
  ): void {
    callNative(() =>
      this.#native.assembleObjectFromChunks(id, sizeBytes, [...chunks]),
    );
  }

  assembleObjectFromChunksWithOptions(
    id: Uint8Array,
    sizeBytes: bigint,
    chunks: readonly ObjectManifestChunkInput[],
    options: ObjectPutOptions,
  ): void {
    callNative(() =>
      this.#native.assembleObjectFromChunksWithOptions(
        id,
        sizeBytes,
        [...chunks],
        options,
      ),
    );
  }

  objectWriter(): ObjectWriter {
    return new ObjectWriter(callNative(() => this.#native.objectWriter()));
  }

  objectWriterWithOptions(options: ObjectPutOptions): ObjectWriter {
    return new ObjectWriter(
      callNative(() => this.#native.objectWriterWithOptions(options)),
    );
  }

  objectReader(id: Uint8Array): ObjectReader {
    return new ObjectReader(callNative(() => this.#native.objectReader(id)));
  }

  objectSeekableReader(id: Uint8Array): ObjectSeekableReader {
    return new ObjectSeekableReader(
      callNative(() => this.#native.objectSeekableReader(id)),
    );
  }

  createVectorCollection(
    name: string,
    options: VectorCollectionOptions,
  ): void {
    callNative(() => this.#native.createVectorCollection(name, options));
  }

  hasVectorCollection(name: string): boolean {
    return callNative(() => this.#native.hasVectorCollection(name));
  }

  vectorCollectionInfo(name: string): VectorCollectionInfo {
    const info = callNative(() => this.#native.vectorCollectionInfo(name));
    return {
      ...info,
      metric: info.metric as VectorCollectionInfo["metric"],
      elementType:
        info.elementType as VectorCollectionInfo["elementType"],
    };
  }

  listVectorCollections(): VectorCollectionInfo[] {
    return callNative(() => this.#native.listVectorCollections()).map(
      (info) => ({
        ...info,
        metric: info.metric as VectorCollectionInfo["metric"],
        elementType:
          info.elementType as VectorCollectionInfo["elementType"],
      }),
    );
  }

  deleteVectorCollection(name: string): void {
    callNative(() => this.#native.deleteVectorCollection(name));
  }

  putVector(
    collectionName: string,
    vectorId: string,
    values: VectorValues,
  ): void {
    callNative(() => this.#native.putVector(collectionName, vectorId, values));
  }

  putVectors(
    collectionName: string,
    vectors: readonly VectorInput[],
  ): void {
    callNative(() => this.#native.putVectors(collectionName, [...vectors]));
  }

  getVector(collectionName: string, vectorId: string): Vector {
    return callNative(() => this.#native.getVector(collectionName, vectorId));
  }

  hasVector(collectionName: string, vectorId: string): boolean {
    return callNative(() => this.#native.hasVector(collectionName, vectorId));
  }

  deleteVector(collectionName: string, vectorId: string): void {
    callNative(() => this.#native.deleteVector(collectionName, vectorId));
  }

  deleteVectors(
    collectionName: string,
    vectorIds: readonly string[],
  ): void {
    callNative(() => this.#native.deleteVectors(collectionName, [...vectorIds]));
  }

  createGraph(name: string): void {
    callNative(() => this.#native.createGraph(name));
  }

  hasGraph(name: string): boolean {
    return callNative(() => this.#native.hasGraph(name));
  }

  graphInfo(name: string): GraphInfo {
    return callNative(() => this.#native.graphInfo(name));
  }

  listGraphs(): GraphInfo[] {
    return callNative(() => this.#native.listGraphs());
  }

  deleteGraph(name: string): void {
    callNative(() => this.#native.deleteGraph(name));
  }

  putGraphNode(input: GraphNodeInput): void {
    callNative(() => this.#native.putGraphNode(input));
  }

  putGraphNodes(inputs: readonly GraphNodeInput[]): void {
    callNative(() => this.#native.putGraphNodes([...inputs]));
  }

  getGraphNode(graphName: string, nodeId: string): GraphNode {
    const node = callNative(() =>
      this.#native.getGraphNode(graphName, nodeId),
    );
    return {
      ...node,
      targetType: node.targetType as GraphNode["targetType"],
    };
  }

  hasGraphNode(graphName: string, nodeId: string): boolean {
    return callNative(() => this.#native.hasGraphNode(graphName, nodeId));
  }

  deleteGraphNode(graphName: string, nodeId: string): void {
    callNative(() => this.#native.deleteGraphNode(graphName, nodeId));
  }

  deleteGraphNodes(graphName: string, nodeIds: readonly string[]): void {
    callNative(() =>
      this.#native.deleteGraphNodes(graphName, [...nodeIds]),
    );
  }

  putGraphEdge(input: GraphEdgeInput): void {
    callNative(() => this.#native.putGraphEdge(input));
  }

  putGraphEdges(inputs: readonly GraphEdgeInput[]): void {
    callNative(() => this.#native.putGraphEdges([...inputs]));
  }

  getGraphEdge(
    graphName: string,
    fromNodeId: string,
    edgeType: string,
    toNodeId: string,
  ): GraphEdge {
    return callNative(() =>
      this.#native.getGraphEdge(
        graphName,
        fromNodeId,
        edgeType,
        toNodeId,
      ),
    );
  }

  hasGraphEdge(
    graphName: string,
    fromNodeId: string,
    edgeType: string,
    toNodeId: string,
  ): boolean {
    return callNative(() =>
      this.#native.hasGraphEdge(
        graphName,
        fromNodeId,
        edgeType,
        toNodeId,
      ),
    );
  }

  deleteGraphEdge(input: GraphEdgeInput): void {
    callNative(() => this.#native.deleteGraphEdge(input));
  }

  deleteGraphEdges(inputs: readonly GraphEdgeInput[]): void {
    callNative(() => this.#native.deleteGraphEdges([...inputs]));
  }

  graphNeighbors(options: GraphNeighborsOptions): GraphNeighbor[] {
    return callNative(() => this.#native.graphNeighbors(options));
  }

  graphDegree(options: GraphDegreeOptions): bigint {
    return callNative(() => this.#native.graphDegree(options));
  }

  graphWalk(options: GraphWalkOptions): GraphWalkItem[] {
    return callNative(() => this.#native.graphWalk(options));
  }

  /** Insert or replace nodes atomically; returns their keys in input order. */
  putGraphNodesKeyed(inputs: readonly GraphNodeInput[]): BigInt64Array {
    return callNative(() => this.#native.putGraphNodesKeyed([...inputs]));
  }

  /** Insert edges atomically; returns their keys in input order. */
  putGraphEdgesKeyed(inputs: readonly GraphEdgeInput[]): BigInt64Array {
    return callNative(() => this.#native.putGraphEdgesKeyed([...inputs]));
  }

  /** Look nodes up by key; a missing key gives `null`. */
  getGraphNodesKeyed(graphName: string, nodeKeys: GraphKeys): (GraphKeyedNode | null)[] {
    return callNative(() =>
      this.#native.getGraphNodesKeyed(graphName, graphKeys(nodeKeys)).map((node) => node ?? null),
    );
  }

  /** Look edges up by key; a missing key gives `null`. */
  getGraphEdgesKeyed(graphName: string, edgeKeys: GraphKeys): (GraphKeyedEdge | null)[] {
    return callNative(() =>
      this.#native.getGraphEdgesKeyed(graphName, graphKeys(edgeKeys)).map((edge) => edge ?? null),
    );
  }

  graphNeighborsKeyed(options: GraphNeighborsOptions): GraphKeyedNeighbor[] {
    return callNative(() => this.#native.graphNeighborsKeyed(options));
  }

  /** Degree of each node key, in input order. */
  graphDegreesKeyed(options: GraphKeyedDegreeOptions): BigUint64Array {
    return callNative(() =>
      this.#native.graphDegreesKeyed({ ...options, nodeKeys: graphKeys(options.nodeKeys) }),
    );
  }

  /** Payload of each edge key; a missing key gives `null`. */
  getGraphEdgePayloads(graphName: string, edgeKeys: GraphKeys): (Uint8Array | null)[] {
    return callNative(() =>
      this.#native
        .getGraphEdgePayloads(graphName, graphKeys(edgeKeys))
        .map((payload) => payload ?? null),
    );
  }

  /** Replace edge payloads atomically. */
  replaceGraphEdgePayloads(
    graphName: string,
    replacements: readonly GraphEdgePayloadReplacement[],
  ): void {
    callNative(() => this.#native.replaceGraphEdgePayloads(graphName, [...replacements]));
  }

  /** One page of nodes and edges in creation order. */
  graphScan(options: GraphScanOptions): GraphScanPage {
    return callNative(() => this.#native.graphScan(options));
  }

  /** Breadth-first walk along outgoing or incoming edges. */
  graphWalkDirection(options: GraphWalkDirectionOptions): GraphWalkItem[] {
    return callNative(() => this.#native.graphWalkDirection(options));
  }

  graphWalkDirectionProfiled(options: GraphWalkDirectionOptions): GraphWalkDirectionProfiled {
    return callNative(() => this.#native.graphWalkDirectionProfiled(options));
  }

  /**
   * Create and load a new graph in one transaction. Duplicate edges are
   * merged, so their inputs share one key.
   */
  buildFreshGraphKeyed(
    graphName: string,
    nodes: readonly GraphFreshNodeInput[],
    edges: readonly GraphFreshEdgeInput[],
  ): GraphFreshKeys {
    return callNative(() =>
      this.#native.buildFreshGraphKeyed(graphName, [...nodes], [...edges]),
    );
  }

  /** Like `buildFreshGraphKeyed` for input that is already unique and valid. */
  buildFreshGraphPreparedKeyed(
    graphName: string,
    nodes: readonly GraphFreshNodeInput[],
    edges: readonly GraphFreshEdgeInput[],
  ): GraphFreshKeys {
    return callNative(() =>
      this.#native.buildFreshGraphPreparedKeyed(graphName, [...nodes], [...edges]),
    );
  }

  /** `buildFreshGraphPreparedKeyed` with edge payloads; an omitted payload is empty. */
  buildFreshGraphPreparedKeyedWithPayloads(
    graphName: string,
    nodes: readonly GraphFreshNodeInput[],
    edges: readonly GraphFreshEdgeInput[],
  ): GraphFreshKeys {
    return callNative(() =>
      this.#native.buildFreshGraphPreparedKeyedWithPayloads(graphName, [...nodes], [...edges]),
    );
  }

  searchVectors(
    collectionName: string,
    query: VectorValues,
    options: VectorSearchOptions,
  ): VectorSearchResult[] {
    return callNative(() =>
      this.#native.searchVectors(
        collectionName,
        query,
        options.candidateIds === undefined
          ? undefined
          : [...options.candidateIds],
        options.maxDistance,
        options.limit,
      ),
    );
  }

  /** Score each stored i8 vector against several query rows at once. */
  searchVectorsMultiI8(
    collectionName: string,
    options: VectorMultiI8SearchOptions,
  ): VectorSearchResult[] {
    return callNative(() =>
      this.#native.searchVectorsMultiI8(collectionName, {
        ...options,
        candidateIds:
          options.candidateIds === undefined ? undefined : [...options.candidateIds],
      }),
    );
  }

  searchVectorsById(
    collectionName: string,
    sourceVectorId: string,
    options: VectorSearchOptions,
  ): VectorSearchResult[] {
    return callNative(() =>
      this.#native.searchVectorsById(
        collectionName,
        sourceVectorId,
        options.candidateIds === undefined
          ? undefined
          : [...options.candidateIds],
        options.maxDistance,
        options.limit,
      ),
    );
  }
}

/**
 * Create an empty store file for `role` at `path`, which must end in `.zova`
 * and must not exist.
 */
export function createStore(role: StoreRole, path: string): void {
  callNative(() => native.createStore(role, path));
}

/**
 * Save the new paths of bound stores whose files were moved or renamed, so
 * that the CWAL set whose main file is `path` opens again. `moves` must have
 * every store that is missing, and no other handle may have the set open
 * (`ZOVA_BUSY` after `busyTimeoutMs`). No file is moved, copied or deleted; a
 * store's `-wal` and `-zwal` files, those of the two that it has, must be beside
 * its new file. A second call with the same moves changes nothing.
 *
 * The present path of a store accepts a file that was changed or replaced
 * outside Zova. Every such store must be in `moves`, and none may have a WAL
 * with commits beside it: `ZOVA_COMMIT_SET_NEEDS_REPAIR` otherwise, whose
 * message says what to do.
 *
 * Returns the indexes of the moves whose file nothing shows to be the newest
 * copy of its store. An older copy that only commits of that store alone
 * followed is not refused, and those commits are then missing.
 */
export function relocateStores(
  path: string,
  moves: readonly StoreMove[],
  options: Pick<OpenOptions, "busyTimeoutMs"> = {},
): number[] {
  return callNative(() =>
    native.relocateStores(
      path,
      nativeMoves(moves),
      options.busyTimeoutMs ?? 0,
    ),
  ) as number[];
}

function nativeMoves(moves: readonly StoreMove[]) {
  return moves.map(({ role, name = "default", path }) => ({ role, name, path }));
}

/**
 * Remove bound stores whose files are lost from the CWAL set whose main file is
 * `path`, so that the set opens again without them. **All data of the stores is
 * given up for good**, so the call fails with `ZOVA_INVALID_ARGUMENT` unless
 * `confirmDataLoss` is `true`. A backup made before the loss is better; a file
 * that was only moved needs `relocateStores` instead.
 *
 * `stores` must have every store that has no file, and no other handle may have
 * the set open (`ZOVA_BUSY`). A store that was only moved goes into
 * `options.moves`, and its new path is saved in the same commit. The stores go
 * in one commit: a call that ended before it can be made again, and after it
 * fails with `ZOVA_BOUND_STORE_NOT_FOUND`. References to the stores elsewhere in
 * the set stay, and past commits that also wrote them are no longer whole. The
 * history of a replication source is interrupted and must be minted again, also
 * when the call fails while it removes the stores, but not when it is refused.
 *
 * `options.prepared` must have a decision for each prepared transaction that
 * wrote a lost store, holds main, or holds a store whose newest commit over
 * several files wrote a lost store; otherwise the call fails with `ZOVA_BUSY`
 * and names them. The same commit carries the decisions out. Of a committed
 * transaction it keeps only what that wrote outside the lost stores.
 *
 * Fails with `ZOVA_BOUND_STORE_EXISTS` when a file is at a store's recorded path,
 * with `ZOVA_INVALID_ARGUMENT` for a decision against the recorded outcome or for
 * an unknown transaction, and with `ZOVA_COMMIT_SET_NEEDS_REPAIR` when a crash
 * interrupted a commit that a store in `moves` lacks and its file could be an
 * older copy.
 */
export function dropLostStores(
  path: string,
  stores: readonly LostStore[],
  options: DropLostStoresOptions,
): DroppedStores {
  return callNative(() =>
    native.dropLostStores(
      path,
      stores.map(({ role, name = "default" }) => ({ role, name })),
      options.confirmDataLoss,
      options.busyTimeoutMs ?? 0,
      (options.prepared ?? []).map(({ xid, decision }) => ({ xid, decision })),
      nativeMoves(options.moves ?? []),
    ),
  ) as DroppedStores;
}

/** `storeFiles` works as in `Database.backupTo`. */
export function restoreBackup(
  source: string,
  destination: string,
  verify = true,
  storeFiles = false,
): void {
  callNative(() => native.restoreBackup(source, destination, verify, storeFiles));
}

export function probeFormat(path: string): FormatInfo {
  return callNative(() => {
    const info = native.probeFormat(path);
    return {
      formatVersion: info.formatVersion,
      compatibility: info.compatibility as FormatInfo["compatibility"],
    };
  });
}

/**
 * Migrate a `.zova` file forward to this release's storage format. A database
 * with a non-bundled extension installed needs that extension's trusted
 * bundle in `extensions`, exactly as `Database.open` does.
 */
export function migrateDatabase(
  source: string,
  destination: string,
  verify = true,
  extensions?: ExtensionOptions,
): void {
  callNative(() =>
    native.migrateDatabase(
      source,
      destination,
      verify,
      nativeExtensionOptions(extensions),
    ),
  );
}

export function convertSqliteToZova(
  source: string,
  destination: string,
): void {
  callNative(() => native.convertSqliteToZova(source, destination));
}
