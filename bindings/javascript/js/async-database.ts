import native = require("../index.js");

import { normalizeNativeError, ZovaError } from "./errors.js";
import type {
  TrackingBudgets,
  TrackingConsumerOptions,
  TrackingExpiryName,
  TrackingPage,
  TrackingReadOptions,
  TrackingStatus,
} from "./tracking.js";
import { preparedResolution } from "./prepared.js";
import { CommitToken } from "./replication.js";
import { IndexBuild, withRefusal } from "./index-build.js";
import type { IndexBuildOptions, IndexBuildStatus } from "./index-build.js";
import type {
  PreparedDecision,
  PreparedOutcome,
  PreparedResolution,
  PreparedTransaction,
} from "./prepared.js";
import type {
  ReplicationOptions,
  ReplicationPosition,
  ReplicationStatus,
} from "./replication.js";
import type {
  GraphEdgeInput,
  GraphNodeInput,
  GraphWalkItem,
  GraphWalkOptions,
} from "./graph.js";
import type {
  CheckpointedMember,
  CheckpointModeName,
  CommitProtocolName,
  ExtensionOptions,
  FormatInfo,
  OpenOptions,
  ReclaimedMember,
  ReclaimOptions,
} from "./types.js";
import {
  checkpointedMember,
  nativeExtensionOptions,
  reclaimedMember,
} from "./types.js";
import type { KvEntry, KvScanOptions, KvScanPage } from "./types.js";
import type { ProgressOptions } from "./progress.js";
import { withProgress } from "./progress.js";
import { ObjectSeekableReader } from "./object.js";
import type { ObjectCompression } from "./object.js";
import { Subscription } from "./subscription.js";
import type {
  VectorInput,
  VectorSearchOptions,
  VectorSearchResult,
  VectorValues,
} from "./vector.js";

export class AsyncDatabase {
  readonly #native: native.NativeDatabase;
  #tail: Promise<void> = Promise.resolve();
  #closing = false;
  #closed = false;
  #closePromise: Promise<void> | undefined;

  private constructor(database: native.NativeDatabase) {
    this.#native = database;
  }

  static create(path: string, extensions?: ExtensionOptions): AsyncDatabase {
    return new AsyncDatabase(
      native.NativeDatabase.create(path, nativeExtensionOptions(extensions)),
    );
  }

  static createMemory(): AsyncDatabase {
    return new AsyncDatabase(native.NativeDatabase.createMemory());
  }

  static open(path: string, options: OpenOptions = {}): AsyncDatabase {
    return new AsyncDatabase(
      native.NativeDatabase.open(path, {
        readOnly: options.readOnly,
        busyTimeoutMs: options.busyTimeoutMs,
        extensions: nativeExtensionOptions(options.extensions),
      }),
    );
  }

  static restoreBackupToMemory(source: string, verify = true): Promise<AsyncDatabase> {
    return native
      .asyncRestoreBackupToMemory(source, verify)
      .then((database: native.NativeDatabase) => new AsyncDatabase(database))
      .catch((error: unknown) => {
        throw normalizeNativeError(error);
      });
  }

  /** `storeFiles` works as in `Database.backupTo`. */
  static restoreBackup(
    source: string,
    destination: string,
    verify = true,
    storeFiles = false,
  ): Promise<void> {
    return native
      .asyncRestoreBackup(source, destination, verify, storeFiles)
      .catch((error: unknown) => {
        throw normalizeNativeError(error);
      });
  }

  static probeFormat(path: string): Promise<FormatInfo> {
    return native
      .asyncProbeFormat(path)
      .then((info: native.NativeFormatInfo) => ({
        formatVersion: info.formatVersion,
        compatibility: info.compatibility as FormatInfo["compatibility"],
      }))
      .catch((error: unknown) => {
        throw normalizeNativeError(error);
      });
  }

  /**
   * Migrate a `.zova` file forward on a worker thread. `options` reports
   * progress and accepts an `AbortSignal`; a cancelled migration leaves the
   * source unchanged and creates no destination. `commitProtocol` is as for
   * `migrateDatabase`.
   */
  static migrateDatabase(
    source: string,
    destination: string,
    verify = true,
    extensions?: ExtensionOptions,
    options?: ProgressOptions,
    commitProtocol: CommitProtocolName = "cwal",
  ): Promise<void> {
    return withProgress(options, (progress, cancel) =>
      native.asyncMigrateDatabase(
        source,
        destination,
        verify,
        nativeExtensionOptions(extensions),
        progress,
        cancel,
        commitProtocol,
      ),
    ).catch((error: unknown) => {
      throw normalizeNativeError(error);
    });
  }

  get closed(): boolean {
    return this.#closed;
  }

  #enqueue<T>(operation: () => Promise<T>): Promise<T> {
    if (this.#closing) {
      return Promise.reject(
        new ZovaError(
          "ZOVA_MISUSE",
          16,
          "asynchronous database is closing or closed",
        ),
      );
    }
    const result = this.#tail.then(operation).catch((error) => {
      throw normalizeNativeError(error);
    });
    this.#tail = result.then(
      () => undefined,
      () => undefined,
    );
    return result;
  }

  exec(sql: string): Promise<void> {
    return this.#enqueue(() => this.#native.asyncExec(sql));
  }

  /**
   * `options` reports progress and accepts an `AbortSignal`; a cancelled
   * backup leaves no destination. `storeFiles` works as in
   * `Database.backupTo`.
   */
  backupTo(
    destination: string,
    verify = true,
    options?: ProgressOptions,
    storeFiles = false,
  ): Promise<void> {
    return this.#enqueue(() =>
      withProgress(options, (progress, cancel) =>
        this.#native.asyncBackupTo(destination, verify, progress, cancel, storeFiles),
      ),
    );
  }

  /** `Database.isReadOnly` on the worker thread pool. */
  isReadOnly(): Promise<boolean> {
    return this.#enqueue(() => this.#native.asyncIsReadOnly());
  }

  /** `options` works as in `backupTo`. */
  /** `Database.commitProtocol` on the worker thread pool. */
  commitProtocol(): Promise<CommitProtocolName> {
    return this.#enqueue(() => this.#native.asyncCommitProtocol());
  }

  /** `Database.setCommitProtocol` on the worker thread pool. */
  setCommitProtocol(protocol: CommitProtocolName): Promise<void> {
    return this.#enqueue(async () => {
      await this.#native.asyncSetCommitProtocol(protocol);
    });
  }

  /** `Database.enableReplication` on the worker thread pool. */
  enableReplication(options?: ReplicationOptions): Promise<void> {
    return this.#enqueue(async () => {
      await this.#native.asyncEnableReplication(options);
    });
  }

  /** `Database.disableReplication` on the worker thread pool. */
  disableReplication(): Promise<void> {
    return this.#enqueue(async () => {
      await this.#native.asyncDisableReplication();
    });
  }

  /** `Database.setReplicationOptions` on the worker thread pool. */
  setReplicationOptions(options?: ReplicationOptions): Promise<void> {
    return this.#enqueue(async () => {
      await this.#native.asyncSetReplicationOptions(options);
    });
  }

  /** `Database.trackTable` on the worker thread pool. */
  trackTable(table: string, budgets: TrackingBudgets): Promise<void> {
    return this.#enqueue(async () => {
      await this.#native.asyncTrackTable(table, budgets);
    });
  }

  /** `Database.untrackTable` on the worker thread pool. */
  untrackTable(table: string): Promise<void> {
    return this.#enqueue(async () => {
      await this.#native.asyncUntrackTable(table);
    });
  }

  /** `Database.setTrackingBudgets` on the worker thread pool. */
  setTrackingBudgets(table: string, budgets: TrackingBudgets): Promise<void> {
    return this.#enqueue(async () => {
      await this.#native.asyncSetTrackingBudgets(table, budgets);
    });
  }

  /** `Database.registerTrackingConsumer` on the worker thread pool. */
  registerTrackingConsumer(
    table: string,
    consumer: string,
    options?: TrackingConsumerOptions,
  ): Promise<number> {
    return this.#enqueue(() =>
      this.#native.asyncRegisterTrackingConsumer(table, consumer, options),
    );
  }

  /** `Database.unregisterTrackingConsumer` on the worker thread pool. */
  unregisterTrackingConsumer(table: string, consumer: string): Promise<void> {
    return this.#enqueue(async () => {
      await this.#native.asyncUnregisterTrackingConsumer(table, consumer);
    });
  }

  /** `Database.trackingConsumerExpiry` on the worker thread pool. */
  trackingConsumerExpiry(table: string, consumer: string): Promise<TrackingExpiryName | null> {
    return this.#enqueue(() => this.#native.asyncTrackingConsumerExpiry(table, consumer));
  }

  /** `Database.readTrackingPage` on the worker thread pool. */
  readTrackingPage(
    table: string,
    consumer: string,
    cursor?: Uint8Array | null,
    options?: TrackingReadOptions,
  ): Promise<TrackingPage> {
    return this.#enqueue(
      async () =>
        (await this.#native.asyncReadTrackingPage(
          table,
          consumer,
          cursor ?? undefined,
          options,
        )) as TrackingPage,
    );
  }

  /** `Database.acknowledgeTracking` on the worker thread pool. */
  acknowledgeTracking(table: string, consumer: string, revision: number): Promise<void> {
    return this.#enqueue(async () => {
      await this.#native.asyncAcknowledgeTracking(table, consumer, revision);
    });
  }

  /** `Database.maintainTracking` on the worker thread pool. */
  maintainTracking(table: string): Promise<boolean> {
    return this.#enqueue(() => this.#native.asyncMaintainTracking(table));
  }

  /** `Database.resetTracking` on the worker thread pool. */
  resetTracking(table: string): Promise<void> {
    return this.#enqueue(async () => {
      await this.#native.asyncResetTracking(table);
    });
  }

  /** `Database.trackingStatus` on the worker thread pool. */
  trackingStatus(table: string, physicalPages = false): Promise<TrackingStatus> {
    return this.#enqueue(
      async () =>
        (await this.#native.asyncTrackingStatus(table, physicalPages)) as TrackingStatus,
    );
  }

  /** `Database.startIndexBuild` on the worker thread pool. */
  startIndexBuild(sql: string, options?: IndexBuildOptions): Promise<IndexBuild | null> {
    return this.#enqueue(async () => {
      let build: native.NativeIndexBuild | null;
      try {
        build = (await this.#native.asyncStartIndexBuild(sql, options)) ?? null;
      } catch (error) {
        throw withRefusal(this.#native, error);
      }
      return build === null ? null : new IndexBuild(build);
    });
  }

  /** `Database.resumeIndexBuild` on the worker thread pool. */
  resumeIndexBuild(name: string, options?: IndexBuildOptions): Promise<IndexBuild> {
    return this.#enqueue(
      async () => new IndexBuild(await this.#native.asyncResumeIndexBuild(name, options)),
    );
  }

  /** `Database.cancelIndexBuild` on the worker thread pool. */
  cancelIndexBuild(name: string, options?: IndexBuildOptions): Promise<IndexBuild> {
    return this.#enqueue(
      async () => new IndexBuild(await this.#native.asyncCancelIndexBuild(name, options)),
    );
  }

  /**
   * Step `build` until done on the worker thread pool, queued with this
   * database's other operations: those called later start when the build is
   * done. `build.runAsync` runs outside the queue. Aborting `signal` stops at the next step
   * boundary and rejects with `ZOVA_INTERRUPTED`; the build stays resumable.
   */
  runIndexBuild(build: IndexBuild, options?: { readonly signal?: AbortSignal }): Promise<void> {
    return this.#enqueue(() => build.runAsync(options));
  }

  /** `Database.indexBuildStatus`, queued after earlier operations. */
  indexBuildStatus(name: string): Promise<IndexBuildStatus | null> {
    return this.#enqueue(
      async () => (this.#native.indexBuildStatus(name) ?? null) as IndexBuildStatus | null,
    );
  }

  /** `Database.indexBuilds`, queued after earlier operations. */
  indexBuilds(): Promise<IndexBuildStatus[]> {
    return this.#enqueue(async () => this.#native.indexBuilds() as IndexBuildStatus[]);
  }

  /** `Database.replicationStatus` on the worker thread pool. */
  replicationStatus(): Promise<ReplicationStatus> {
    return this.#enqueue(
      async () => (await this.#native.asyncReplicationStatus()) as ReplicationStatus,
    );
  }

  /** `Database.remintHistory` on the worker thread pool. */
  remintHistory(): Promise<void> {
    return this.#enqueue(async () => {
      await this.#native.asyncRemintHistory();
    });
  }

  /** `Database.commitToken` on the worker thread pool. */
  async commitToken(): Promise<CommitToken> {
    const bytes = await this.#enqueue(() => this.#native.asyncCommitToken());
    return CommitToken.fromBytes(bytes);
  }

  /**
   * `Database.resolvePrepared` on the worker thread pool. `AsyncDatabase`
   * has no transactions, so a coordinator prepares on a `Database` and may
   * resolve, ask and list here.
   */
  async resolvePrepared(xid: Uint8Array, decision: PreparedDecision): Promise<PreparedResolution> {
    return preparedResolution(await this.#enqueue(() => this.#native.asyncResolvePrepared(xid, decision)));
  }

  /**
   * `Database.preparedOutcome` on the worker thread pool. `ZOVA_BUSY` is
   * neither vote: ask again, from a writer handle.
   */
  async preparedOutcome(xid: Uint8Array): Promise<PreparedOutcome> {
    return (await this.#enqueue(() => this.#native.asyncPreparedOutcome(xid))) as PreparedOutcome;
  }

  /** `Database.forgetPrepared` on the worker thread pool. */
  forgetPrepared(xid: Uint8Array): Promise<boolean> {
    return this.#enqueue(() => this.#native.asyncForgetPrepared(xid));
  }

  /** `Database.preparedTransactions` on the worker thread pool. */
  preparedTransactions(): Promise<PreparedTransaction[]> {
    return this.#enqueue(() => this.#native.asyncPreparedTransactions());
  }

  /** `Database.historyPosition` on the worker thread pool. */
  historyPosition(): Promise<ReplicationPosition> {
    return this.#enqueue(() => this.#native.asyncHistoryPosition());
  }

  /** `Database.readEnvelope` on the worker thread pool. */
  readEnvelope(historyId: string, k: number): Promise<Uint8Array> {
    return this.#enqueue(() => this.#native.asyncReadEnvelope(historyId, k));
  }

  /** `Database.exportBootstrap` on the worker thread pool. */
  exportBootstrap(destDir: string, standbyName?: string): Promise<ReplicationPosition> {
    return this.#enqueue(() => this.#native.asyncExportBootstrap(destDir, standbyName));
  }

  /** `Database.acknowledge` on the worker thread pool. */
  acknowledge(
    standbyName: string,
    received: ReplicationPosition,
    applied: ReplicationPosition,
  ): Promise<void> {
    return this.#enqueue(async () => {
      await this.#native.asyncAcknowledge(standbyName, received, applied);
    });
  }

  /** `Database.forgetStandby` on the worker thread pool. */
  forgetStandby(standbyName: string): Promise<void> {
    return this.#enqueue(async () => {
      await this.#native.asyncForgetStandby(standbyName);
    });
  }

  /** `Database.checkpoint` on the worker thread pool. */
  checkpoint(mode: CheckpointModeName = "passive"): Promise<CheckpointedMember[]> {
    return this.#enqueue(async () =>
      (await this.#native.asyncCheckpoint(mode)).map(checkpointedMember),
    );
  }

  /** `Database.reclaimSpace` on the worker thread pool. */
  reclaimSpace(options: ReclaimOptions = {}): Promise<ReclaimedMember[]> {
    return this.#enqueue(async () =>
      (await this.#native.asyncReclaimSpace(options.maxPages, options.stepPages)).map(
        reclaimedMember,
      ),
    );
  }

  /** `options` and `storeFiles` work as in `backupTo`. */
  compactTo(
    destination: string,
    verify = true,
    options?: ProgressOptions,
    storeFiles = false,
  ): Promise<void> {
    return this.#enqueue(() =>
      withProgress(options, (progress, cancel) =>
        this.#native.asyncCompactTo(destination, verify, progress, cancel, storeFiles),
      ),
    );
  }

  /** Select chunk compression for objects written through this handle. */
  setObjectCompression(compression: ObjectCompression): Promise<void> {
    return this.#enqueue(() =>
      this.#native.asyncSetObjectCompression(compression),
    );
  }

  putObject(data: Uint8Array): Promise<Uint8Array> {
    return this.#enqueue(() => this.#native.asyncPutObject(data));
  }

  getObject(id: Uint8Array): Promise<Uint8Array> {
    return this.#enqueue(() => this.#native.asyncGetObject(id));
  }

  async objectSeekableReader(id: Uint8Array): Promise<ObjectSeekableReader> {
    const reader = await this.#enqueue(() =>
      this.#native.asyncObjectSeekableReader(id),
    );
    return new ObjectSeekableReader(reader);
  }

  kvGet(namespace: Uint8Array, key: Uint8Array): Promise<Uint8Array | null> {
    return this.#enqueue(async () => {
      const result = await this.#native.asyncKvGet(namespace, key);
      if (result.kind !== "get") {
        throw new ZovaError(
          "ZOVA_MISUSE",
          16,
          "unexpected kv get result kind",
        );
      }
      return result.value ?? null;
    });
  }

  kvGetMany(
    namespace: Uint8Array,
    keys: readonly Uint8Array[],
  ): Promise<(Uint8Array | null)[]> {
    return this.#enqueue(async () => {
      const result = await this.#native.asyncKvGetMany(namespace, [...keys]);
      if (result.kind !== "many") {
        throw new ZovaError(
          "ZOVA_MISUSE",
          16,
          "unexpected kv get many result kind",
        );
      }
      return (result.values ?? []).map((value) => value ?? null);
    });
  }

  kvPut(namespace: Uint8Array, key: Uint8Array, value: Uint8Array): Promise<void> {
    return this.#enqueue(async () => {
      const result = await this.#native.asyncKvPut(namespace, key, value);
      if (result.kind !== "void") {
        throw new ZovaError(
          "ZOVA_MISUSE",
          16,
          "unexpected kv put result kind",
        );
      }
    });
  }

  kvPutMany(
    namespace: Uint8Array,
    entries: readonly KvEntry[],
  ): Promise<void> {
    return this.#enqueue(async () => {
      const result = await this.#native.asyncKvPutMany(
        namespace,
        entries.map((entry) => ({
          key: entry.key,
          value: entry.value,
        })),
      );
      if (result.kind !== "void") {
        throw new ZovaError(
          "ZOVA_MISUSE",
          16,
          "unexpected kv put many result kind",
        );
      }
    });
  }

  kvDelete(namespace: Uint8Array, key: Uint8Array): Promise<void> {
    return this.#enqueue(async () => {
      const result = await this.#native.asyncKvDelete(namespace, key);
      if (result.kind !== "void") {
        throw new ZovaError(
          "ZOVA_MISUSE",
          16,
          "unexpected kv delete result kind",
        );
      }
    });
  }

  kvDeleteMany(namespace: Uint8Array, keys: readonly Uint8Array[]): Promise<void> {
    return this.#enqueue(async () => {
      const result = await this.#native.asyncKvDeleteMany(namespace, [...keys]);
      if (result.kind !== "void") {
        throw new ZovaError(
          "ZOVA_MISUSE",
          16,
          "unexpected kv delete many result kind",
        );
      }
    });
  }

  kvCount(namespace: Uint8Array): Promise<bigint> {
    return this.#enqueue(async () => {
      const result = await this.#native.asyncKvCount(namespace);
      if (result.kind !== "count" || result.count === undefined) {
        throw new ZovaError(
          "ZOVA_MISUSE",
          16,
          "unexpected kv count result kind",
        );
      }
      return result.count;
    });
  }

  kvClearNamespace(namespace: Uint8Array): Promise<void> {
    return this.#enqueue(async () => {
      const result = await this.#native.asyncKvClearNamespace(namespace);
      if (result.kind !== "void") {
        throw new ZovaError(
          "ZOVA_MISUSE",
          16,
          "unexpected kv clear namespace result kind",
        );
      }
    });
  }

  /** Return one page of a namespace in ascending key byte order. */
  kvScan(namespace: Uint8Array, options: KvScanOptions): Promise<KvScanPage> {
    return this.#enqueue(async () => {
      const result = await this.#native.asyncKvScan(namespace, { ...options });
      if (result.kind !== "scan" || result.page === undefined) {
        throw new ZovaError(
          "ZOVA_MISUSE",
          16,
          "unexpected kv scan result kind",
        );
      }
      return result.page;
    });
  }

  /** Insert one entry only when its key is absent. Resolves whether it was written. */
  kvPutIfAbsent(namespace: Uint8Array, key: Uint8Array, value: Uint8Array): Promise<boolean> {
    return this.#applied(() => this.#native.asyncKvPutIfAbsent(namespace, key, value));
  }

  /**
   * Replace one value only when the current value equals `expected` byte for
   * byte. A missing key never matches. Resolves whether it was written.
   */
  kvCompareAndPut(
    namespace: Uint8Array,
    key: Uint8Array,
    expected: Uint8Array,
    value: Uint8Array,
  ): Promise<boolean> {
    return this.#applied(() =>
      this.#native.asyncKvCompareAndPut(namespace, key, expected, value),
    );
  }

  /**
   * Delete one entry only when its current value equals `expected` byte for
   * byte. A missing key never matches. Resolves whether it was deleted.
   */
  kvCompareAndDelete(namespace: Uint8Array, key: Uint8Array, expected: Uint8Array): Promise<boolean> {
    return this.#applied(() => this.#native.asyncKvCompareAndDelete(namespace, key, expected));
  }

  #applied(run: () => Promise<{ kind: string; applied?: boolean }>): Promise<boolean> {
    return this.#enqueue(async () => {
      const result = await run();
      if (result.kind !== "applied" || result.applied === undefined) {
        throw new ZovaError(
          "ZOVA_MISUSE",
          16,
          "unexpected kv conditional write result kind",
        );
      }
      return result.applied;
    });
  }

  async listen(channel: string): Promise<Subscription> {
    const native = await this.#enqueue(() => this.#native.asyncListen(channel));
    return Subscription.create(native);
  }

  notify(channel: string, payload: string): Promise<void> {
    return this.#enqueue(() => this.#native.asyncNotify(channel, payload));
  }

  putVectors(
    collectionName: string,
    vectors: readonly VectorInput[],
  ): Promise<void> {
    return this.#enqueue(() =>
      this.#native.asyncPutVectors(collectionName, [...vectors]),
    );
  }

  searchVectors(
    collectionName: string,
    query: VectorValues,
    options: VectorSearchOptions,
  ): Promise<VectorSearchResult[]> {
    return this.#enqueue(() =>
      this.#native.asyncSearchVectors(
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

  putGraphNodes(inputs: readonly GraphNodeInput[]): Promise<void> {
    return this.#enqueue(() =>
      this.#native.asyncPutGraphNodes([...inputs]),
    );
  }

  putGraphEdges(inputs: readonly GraphEdgeInput[]): Promise<void> {
    return this.#enqueue(() =>
      this.#native.asyncPutGraphEdges([...inputs]),
    );
  }

  graphWalk(options: GraphWalkOptions): Promise<GraphWalkItem[]> {
    return this.#enqueue(() => this.#native.asyncGraphWalk(options));
  }

  close(): Promise<void> {
    if (this.#closePromise !== undefined) {
      return this.#closePromise;
    }
    this.#closing = true;
    this.#closePromise = this.#tail
      .then(() => this.#native.close())
      .then(() => {
        this.#closed = true;
      })
      .catch((error) => {
        this.#closing = false;
        this.#closePromise = undefined;
        throw normalizeNativeError(error);
      });
    return this.#closePromise;
  }
}
