import type { LinkedPlugin } from "./extension.js";
import type { UnknownName } from "./errors.js";
import type { PreparedDecision } from "./prepared.js";
import type { ProgressMember } from "./progress.js";

export enum Step {
  Row = "row",
  Done = "done",
}

export type ColumnType = "integer" | "float" | "text" | "blob" | "null";

export interface OpenOptions {
  readonly readOnly?: boolean;
  readonly busyTimeoutMs?: number;
  readonly extensions?: ExtensionOptions;
}

/**
 * Explicit native bundle selection, not a trust grant. Code must match the
 * host. `plugins` adds descriptors linked into this process.
 */
export interface ExtensionOptions {
  readonly bundlePaths?: readonly string[];
  readonly trustStorePath?: string;
  readonly plugins?: readonly LinkedPlugin[];
}

/** Settings applied when a new database file is created. */
export interface CreateOptions {
  /** SQLite page size in bytes; omitted or 0 keeps SQLite's default. */
  readonly pageSize?: number;
}

/** Copy only the array containers for the synchronous native request. */
export function nativeExtensionOptions(options?: ExtensionOptions):
  { bundlePaths: string[]; trustStorePath?: string; plugins?: bigint[] } | undefined {
  return options
    ? {
        bundlePaths: [...(options.bundlePaths ?? [])],
        trustStorePath: options.trustStorePath,
        plugins: options.plugins?.map((plugin) => plugin.address),
      }
    : undefined;
}

export interface ExtensionInfo {
  name: string;
  version: string;
  storagePrefix: string;
  zovaAbiMin: string;
  capabilities: string;
  required: boolean;
  installedAtUnix: bigint;
  manifestJson: string;
}

export type FormatCompatibilityName =
  | "current"
  | "migratable"
  | "unsupported_legacy"
  | "unsupported_future";

export interface FormatInfo {
  readonly formatVersion: number;
  readonly compatibility: FormatCompatibilityName;
}

/** SQLite `auto_vacuum` mode of one member file. */
export type AutoVacuumMode = "none" | "full" | "incremental" | UnknownName;

/**
 * Options for `reclaimSpace`. `maxPages` bounds the pages released by the
 * call across every member (default 0: every free page); `stepPages` is the
 * number of pages released per write transaction (default 1024).
 */
export interface ReclaimOptions {
  readonly maxPages?: number;
  readonly stepPages?: number;
}

/**
 * What `reclaimSpace` did for one member file. When `autoVacuum` is `"none"`
 * the member releases nothing and only `compactTo` drops its free pages.
 */
export interface ReclaimedMember {
  readonly member: ProgressMember;
  /** The bound store's slot (`listStores`), or 0 for the main database. */
  readonly slot: number;
  readonly autoVacuum: AutoVacuumMode;
  readonly pageSize: number;
  readonly pagesReleased: number;
  readonly freePagesLeft: number;
}

export function reclaimedMember(raw: {
  member: string;
  slot: number;
  autoVacuum: string;
  pageSize: number;
  pagesReleased: number;
  freePagesLeft: number;
}): ReclaimedMember {
  return {
    member: raw.member as ProgressMember,
    slot: raw.slot,
    autoVacuum: raw.autoVacuum as AutoVacuumMode,
    pageSize: raw.pageSize,
    pagesReleased: raw.pagesReleased,
    freePagesLeft: raw.freePagesLeft,
  };
}

/** SQLite WAL checkpoint mode for `checkpoint`. */
export type CheckpointModeName = "passive" | "full" | "restart" | "truncate";

/** Role of a bound store. */
export type StoreRole = "object" | "vector" | "graph";

/** Kind of a bound store for `Database.store`; the singular names work too. */
export type StoreKind = "objects" | "vectors" | "graphs" | StoreRole;

/** One bound store, from `listStores` or `dropLostStores`. */
export interface StoreEntry {
  readonly role: StoreRole;
  readonly name: string;
  /** The store's slot, from 1 to 30. */
  readonly slot: number;
  /** The path as recorded at bind time. */
  readonly path: string;
}

/** The new file of a bound store, for `relocateStores`. */
export interface StoreMove {
  readonly role: StoreRole;
  /** Default: `default`. */
  readonly name?: string;
  /** Recorded as given. */
  readonly path: string;
}

/** A bound store whose file is lost, for `dropLostStores`. */
export interface LostStore {
  readonly role: StoreRole;
  /** Default: `default`. */
  readonly name?: string;
}

/** Options of `dropLostStores`. */
export interface DropLostStoresOptions {
  /** Must be `true`: all data of the stores is given up for good. */
  readonly confirmDataLoss: boolean;
  /** How long to wait until no other handle has the set open. Default: 0. */
  readonly busyTimeoutMs?: number;
  /** The coordinator's decision for each prepared transaction that is in the way. */
  readonly prepared?: readonly PreparedChoice[];
  /**
   * The present files of stores that are not lost but were moved, renamed or
   * changed outside Zova, under the rules of `relocateStores`.
   */
  readonly moves?: readonly StoreMove[];
}

/** The coordinator's decision for one prepared transaction. */
export interface PreparedChoice {
  readonly xid: Uint8Array;
  readonly decision: PreparedDecision;
}

/** Result of `dropLostStores`. */
export interface DroppedStores {
  /** The removed stores with their recorded paths. */
  readonly stores: readonly StoreEntry[];
  /**
   * The indexes of the `moves` whose file nothing shows to be the newest copy
   * of its store, as from `relocateStores`.
   */
  readonly unproven: readonly number[];
}

/** The store bound for one role, from `boundStore`. */
export interface BoundStoreInfo {
  /** The path as recorded at bind time. */
  readonly path: string;
  readonly storeId: string;
  readonly boundSetId: string;
  readonly epoch: bigint;
}

/** Rows `splitStore` moved into the new store; only the split role's are set. */
export interface SplitStoreCounts {
  readonly objects: bigint;
  readonly chunks: bigint;
  readonly manifestRows: bigint;
  readonly vectorCollections: bigint;
  readonly vectors: bigint;
  readonly graphs: bigint;
  readonly nodes: bigint;
  readonly edges: bigint;
}

/**
 * What `checkpoint` did for one member file. `busy` is true when another
 * handle kept the checkpoint from finishing; the frame counts are 0 when the
 * member is not in WAL mode.
 */
export interface CheckpointedMember {
  readonly member: ProgressMember;
  /** The bound store's slot (`listStores`), or 0 for the main database. */
  readonly slot: number;
  readonly busy: boolean;
  readonly walFrames: number;
  readonly checkpointedFrames: number;
}

export function checkpointedMember(raw: {
  member: string;
  slot: number;
  busy: boolean;
  walFrames: number;
  checkpointedFrames: number;
}): CheckpointedMember {
  return {
    member: raw.member as ProgressMember,
    slot: raw.slot,
    busy: raw.busy,
    walFrames: raw.walFrames,
    checkpointedFrames: raw.checkpointedFrames,
  };
}

export interface KvEntry {
  readonly key: Uint8Array;
  readonly value: Uint8Array;
}

/**
 * Selects one page of a key-value namespace. Keys compare as raw bytes: a
 * shorter key sorts before every longer key it prefixes. Every given bound
 * applies. Continue a scan by passing the last returned key as `after`.
 */
export interface KvScanOptions {
  /** Only keys that begin with these bytes. */
  readonly prefix?: Uint8Array;
  /** Inclusive lower bound. */
  readonly start?: Uint8Array;
  /** Exclusive upper bound. */
  readonly end?: Uint8Array;
  /** Continue strictly after this key. */
  readonly after?: Uint8Array;
  /** Most entries returned; must be a positive integer. */
  readonly limit: number;
  /** Return keys only; every value is then empty. */
  readonly keysOnly?: boolean;
}

/** One scan page in ascending key byte order. */
export interface KvScanPage {
  readonly entries: KvEntry[];
  /** True when at least one further entry matches the same options. */
  readonly hasMore: boolean;
}
