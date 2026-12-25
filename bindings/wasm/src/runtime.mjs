const encoder = new TextEncoder();
const decoder = new TextDecoder();
const invalid = message => Object.assign(new Error(message), { status: "ZOVA_INVALID_ARGUMENT", statusCode: 1 });

// `waitMs` waits that long for a lock that a terminated worker is still
// releasing; ownership is otherwise never queued.
function acquireOwnership(name, waitMs = 0) {
  if (!globalThis.navigator?.locks?.request) {
    throw Object.assign(new Error("Web Locks are required for persistent databases"), { status: "ZOVA_CANT_OPEN", statusCode: 13 });
  }
  return new Promise((resolve, reject) => {
    let unlock;
    const held = new Promise(release => { unlock = release; });
    // Hold the callback open for the entire storage lifetime. Never queue or
    // steal a lock. Worker termination also releases this browser-owned lock.
    const options = waitMs > 0 ? { mode: "exclusive", signal: AbortSignal.timeout(waitMs) } : { mode: "exclusive", ifAvailable: true };
    const released = navigator.locks.request("zova:opfs:" + name, options, lock => {
        if (!lock) {
          reject(Object.assign(new Error("Database is in use: " + name), { status: "ZOVA_BUSY", statusCode: 10 }));
          return;
        }
        resolve(async () => { unlock(); await released; });
        return held;
      });
    released.catch(error => reject(error?.name === "TimeoutError"
      ? Object.assign(new Error("Database is in use: " + name), { status: "ZOVA_BUSY", statusCode: 10 }) : error));
  });
}

// A database being created under a new name (import, backup, compact or
// restore) is marked by a root-level file until it is complete. The next owner
// of that name removes an incomplete creation before using the name.
const opfsRoot = () => navigator.storage.getDirectory();
const pendingName = name => ".zova-" + name + ".pending";
async function clearInterruptedCreation(name) {
  const root = await opfsRoot();
  try { await root.getFileHandle(pendingName(name)); } catch { return; }
  await root.removeEntry(".zova-" + name, { recursive: true }).catch(error => { if (error?.name !== "NotFoundError") throw error; });
  await root.removeEntry(pendingName(name));
}
const setPending = async name => { await (await opfsRoot()).getFileHandle(pendingName(name), { create: true }); };
const clearPending = async name => { await (await opfsRoot()).removeEntry(pendingName(name)).catch(() => undefined); };
const autoVacuumModes = ["none", "full", "incremental"];
const copyStaging = ["/copy.zova-journal", "/copy.zova"];
// A plain SQLite database imported for conversion, beside the converted /db.zova.
const convertSource = "/convert-source.sqlite";

const phases = ["copy", "migrate", "verify", "publish"];
const members = [null, "main", "object_store", "vector_store", "graph_store"];
const compatibilities = ["current", "migratable", "unsupported_legacy", "unsupported_future"];
const migrationStaging = ["/migrate.zova-journal", "/migrate.zova"];

const metrics = ["cosine", "l2", "dot"];
const elementTypes = ["f32", "f16", "i8"];
const targetTypes = ["none", "record", "object", "object-chunk", "vector", "entity", "fact", "concept", "external"];
const directions = ["outgoing", "incoming"];
const absent = 0xffffffff;
// A result code this package does not know: an error where the value cannot be
// used without knowing it, and its number as the name where it only informs.
export const unknownCode = (what, raw) => Object.assign(
  new Error(`unknown ${what} code ${raw} from the native library; the native call completed`),
  { status: "ZOVA_UNKNOWN_CODE", statusCode: 0, what, rawCode: raw });
export function decoded(names, raw, what) {
  const name = names[raw];
  if (name === undefined) throw unknownCode(what, raw);
  return name;
}
export const named = (names, raw) => names[raw] === undefined ? `unknown(${raw})` : names[raw];
export const isRow = raw => {
  if (raw !== 1 && raw !== 2) throw unknownCode("step result", raw);
  return raw === 1;
};
function code(names, value, label) {
  const index = names.indexOf(value);
  if (index < 0) throw invalid("Unknown " + label);
  return index;
}
function count(value, label) {
  if (!Number.isInteger(value) || value < 0 || value >= absent) throw invalid(label + " must be a non-negative integer");
  return value;
}
function vectorValues(values) {
  const type = values instanceof Float32Array ? 0 : values instanceof Uint16Array ? 1 : values instanceof Int8Array ? 2 : -1;
  if (type < 0) throw invalid("Vector values must be a Float32Array, Uint16Array or Int8Array");
  return [type, values];
}

// Request and reply encoding shared with native/bridge.c: little-endian fields
// padded to four bytes, NUL-terminated strings, `absent` for a missing string.
function request() {
  let buffer = new Uint8Array(256);
  let view = new DataView(buffer.buffer);
  let length = 0;
  const reserve = size => {
    const start = length;
    length += Math.ceil(size / 4) * 4;
    if (length > buffer.length) {
      const grown = new Uint8Array(Math.max(length, buffer.length * 2));
      grown.set(buffer);
      buffer = grown;
      view = new DataView(buffer.buffer);
    }
    return start;
  };
  const self = {
    u32(value) { const at = reserve(4); view.setUint32(at, value, true); return self; },
    f64(value) {
      if (typeof value !== "number") throw invalid("Expected a number");
      const at = reserve(8); view.setFloat64(at, value, true); return self;
    },
    u64(value) {
      if (typeof value !== "bigint" || value < 0n || value >= (1n << 64n)) throw invalid("Expected an unsigned 64-bit bigint");
      const at = reserve(8); view.setBigUint64(at, value, true); return self;
    },
    // Reserve before touching `buffer`: growth replaces it.
    raw(bytes) {
      if (!(bytes instanceof Uint8Array)) throw invalid("Expected a Uint8Array");
      const at = reserve(bytes.length); buffer.set(bytes, at); return self;
    },
    bytes(bytes) { return self.u32(count(bytes.length, "Byte length")).raw(bytes); },
    str(text) {
      if (text === undefined || text === null) return self.u32(absent);
      if (typeof text !== "string" || text.includes("\0")) throw invalid("Names and identifiers must be strings without NUL bytes");
      const bytes = encoder.encode(text);
      self.u32(count(bytes.length, "Text length"));
      const at = reserve(bytes.length + 1); buffer.set(bytes, at);
      return self;
    },
    values(values) {
      const [type, data] = vectorValues(values);
      return self.u32(type).u32(count(data.length, "Vector length")).raw(new Uint8Array(data.buffer, data.byteOffset, data.byteLength));
    },
    each(items, write) {
      if (!Array.isArray(items) && !(items instanceof BigInt64Array)) throw invalid("Expected an array");
      self.u32(count(items.length, "Item count"));
      for (const item of items) write(self, item);
      return self;
    },
    finish: () => buffer.subarray(0, length),
  };
  return self;
}
export function reply(bytes) {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  let at = 0;
  const take = size => { const start = at; at += Math.ceil(size / 4) * 4; return start; };
  const self = {
    all: bytes,
    u32: () => view.getUint32(take(4), true),
    u64: () => view.getBigUint64(take(8), true),
    f64: () => view.getFloat64(take(8), true),
    raw: size => { const start = take(size); return bytes.slice(start, start + size); },
    str: () => {
      const size = self.u32();
      if (size === absent) return undefined;
      const start = take(size);
      return decoder.decode(bytes.subarray(start, start + size));
    },
    list: read => Array.from({ length: self.u32() }, () => read(self)),
    values: () => {
      const type = self.u32();
      const width = decoded([4, 2, 1], type, "vector element type");
      const length = self.u32();
      const raw = self.raw(length * width).buffer;
      return type === 0 ? new Float32Array(raw) : type === 1 ? new Uint16Array(raw) : new Int8Array(raw);
    },
  };
  return self;
}
export const readCollection = r => ({ name: r.str(), dimensions: r.u32(), metric: decoded(metrics, r.u32(), "vector metric"),
  elementType: decoded(elementTypes, r.u32(), "vector element type"), vectorCount: r.u64() });
export const readTargetType = r => decoded(targetTypes, r.u32(), "graph target type");
export const readReclaimed = r => ({ member: named(members, r.u32()), autoVacuum: named(autoVacuumModes, r.u32()), pageSize: r.u32(),
  pagesReleased: Number(r.u64()), freePagesLeft: Number(r.u64()) });
export const progressEvent = (phase, member, done, total) => ({ phase: named(phases, phase), member: named(members, member), done, total });
export const readCompatibility = raw => decoded(compatibilities, raw, "format compatibility");
export const readSqlArgument = r => {
  const type = r.u32();
  switch (type) {
    case 0: return null;
    case 1: return BigInt.asIntN(64, r.u64());
    case 2: return r.f64();
    case 3: return decoder.decode(r.raw(r.u32()));
    case 4: return r.raw(r.u32());
    default: throw new Error("SQL function argument has unknown value type " + type);
  }
};
const readGraph = r => ({ name: r.str(), nodeCount: r.u64(), edgeCount: r.u64() });
const readExtension = r => ({ name: r.str(), version: r.str(), storagePrefix: r.str(), zovaAbiMin: r.str(), capabilities: r.str(),
  required: r.u32() !== 0, installedAtUnix: BigInt.asIntN(64, r.u64()), manifestJson: r.str() });
const readSearch = r => ({ id: r.str(), distance: r.f64() });
const writeNode = (w, node) => w.str(node.graphName).str(node.nodeId).str(node.kind)
  .u32(code(targetTypes, node.targetType, "graph target type")).str(node.targetNamespace).str(node.targetRef);
const writeEdge = (w, edge) => w.str(edge.graphName).str(edge.fromNodeId).str(edge.edgeType).str(edge.toNodeId);
// Optional candidates and distance select the native search variant.
const searchOptions = (w, a) => {
  w.u32(count(a.limit, "Limit"));
  if (a.candidateIds === undefined) w.u32(0); else w.u32(1).each(a.candidateIds, writeText);
  return a.maxDistance === undefined ? w.u32(0) : w.u32(1).f64(a.maxDistance);
};
const writeText = (w, text) => { if (typeof text !== "string") throw invalid("Identifiers must be strings"); w.str(text); };
const profiles = ["deduplication", "streaming"];
// Absent selects the calls without options and their default profile.
const profile = name => name === undefined ? absent : code(profiles, name, "object storage profile");
function objectId(id) {
  if (!(id instanceof Uint8Array) || id.length !== 32) throw invalid("Object IDs are 32-byte Uint8Array values");
  return id;
}
// Graph keys and scan positions are signed 64-bit; the encoding carries their bits.
const signedKey = (value, label) => {
  if (typeof value !== "bigint" || value < -(1n << 63n) || value >= (1n << 63n)) throw invalid(label + " must be a signed 64-bit bigint");
  return BigInt.asUintN(64, value);
};
const writeGraphKey = (w, key) => w.u64(signedKey(key, "Graph key"));
const readGraphKey = r => BigInt.asIntN(64, r.u64());
const readKeys = r => BigInt64Array.from(r.list(readGraphKey));
// Batch calls whose results hold only typed arrays built for that reply.
const batchResults = new Set(["graph_node_put_many_keyed", "graph_edge_put_many_keyed", "graph_degrees_keyed",
  "graph_edge_payloads_get", "graph_build_fresh", "fresh_build_finish"]);
function resultBuffers(value, found = new Set()) {
  if (ArrayBuffer.isView(value)) found.add(value.buffer);
  else if (Array.isArray(value)) for (const item of value) resultBuffers(item, found);
  else if (value !== null && typeof value === "object") for (const item of Object.values(value)) resultBuffers(item, found);
  return [...found];
}
const writeOptionalBytes = (w, bytes) => bytes === undefined ? w.u32(0) : w.u32(1).bytes(bytes);
const writeFreshNode = (w, node) => w.str(node?.nodeId).str(node.kind)
  .u32(code(targetTypes, node.targetType, "graph target type")).str(node.targetNamespace).str(node.targetRef);
const writeFreshEdge = (w, edge) => w.u32(count(edge?.fromNodeOrdinal, "Node ordinal")).str(edge.edgeType)
  .u32(count(edge.toNodeOrdinal, "Node ordinal")).bytes(edge.payload ?? new Uint8Array());
const writeScanCursor = (w, cursor) => cursor === undefined ? w.u64(0n).u64(0n)
  : w.u64(signedKey(cursor.createdOrder, "Scan createdOrder")).u64(signedKey(cursor.key, "Scan key"));
const readWalkItem = r => {
  const item = { nodeId: r.str(), kind: r.str(), depth: r.u32() };
  const predecessorNodeId = r.str();
  const edgeType = r.str();
  if (predecessorNodeId !== undefined) item.predecessorNodeId = predecessorNodeId;
  if (edgeType !== undefined) item.edgeType = edgeType;
  return item;
};
const readWalkProfile = r => ({
  mutexWaitMs: r.f64(), rootLookupMs: r.f64(), adjacencyPrepareMs: r.f64(), adjacencyExecuteMs: r.f64(),
  bfsBookkeepingAllocationMs: r.f64(), cAbiResultExportMs: r.f64(), totalProfiledMs: r.f64(),
  frontierExpansions: Number(r.u64()), adjacencyQueryBinds: Number(r.u64()), adjacencyRowsStepped: Number(r.u64()),
  resultCount: Number(r.u64()),
});
const readFreshProfile = r => ({
  validationMs: r.f64(), tableLoadMs: r.f64(), ftsLoadMs: r.f64(), graphLoadMs: r.f64(), graphValidationMs: r.f64(),
  graphKeyGenerationMs: r.f64(), graphNodeLoadMs: r.f64(), graphEdgeLoadMs: r.f64(), vectorLoadMs: r.f64(),
  indexBuildMs: r.f64(), commitMs: r.f64(),
  tableRows: Number(r.u64()), ftsRows: Number(r.u64()), vectorRows: Number(r.u64()), payloadBytes: Number(r.u64()),
});
const freshValue = (w, value) => {
  if (value === null) return w.u32(0);
  if (typeof value === "bigint") return w.u32(1).u64(signedKey(value, "Fresh build integer"));
  if (typeof value === "number") return w.u32(2).f64(value);
  if (typeof value === "string") return w.u32(3).bytes(encoder.encode(value));
  if (value instanceof Uint8Array) return w.u32(4).bytes(value);
  throw invalid("Unsupported fresh build value");
};
const multiI8Modes = ["global-min-cosine", "cbm-prefilter-min-cosine"];
const multiI8Aggregations = ["min-cosine"];
const compressions = ["none", "lz4"];
const sqlFunctionFlags = { deterministic: 1, directOnly: 2, innocuous: 4 };

function sqlText(sql) {
  if (typeof sql !== "string" || sql.includes("\0")) throw invalid("SQL must be a string without NUL bytes");
  return encoder.encode(sql + "\0");
}
function sqlValue(value) {
  if (value === null) return [0, 0n, 0, new Uint8Array()];
  if (typeof value === "bigint") {
    if (value < -(1n << 63n) || value >= (1n << 63n)) throw invalid("Integer is outside signed 64-bit range");
    return [1, value, 0, new Uint8Array()];
  }
  if (typeof value === "number" && Number.isFinite(value)) return [2, 0n, value, new Uint8Array()];
  if (typeof value === "string") return [3, 0n, 0, encoder.encode(value)];
  if (value instanceof Uint8Array) return [4, 0n, 0, value];
  throw invalid("Unsupported SQL parameter");
}

export function serveWorker(createModule, port = globalThis) {
  let module;
  let state = "new";
  let lastId = 0;
  let sqlite;
  let name;
  // The copy being written into another name's pool, from copy_begin until
  // it is published or discarded.
  let copy;
  let copies = 0;
  let currentId = 0;
  let queue = Promise.resolve();
  let pool;
  let releaseOwnership;
  // Whether the streamed import is a plain SQLite database to convert.
  let converting = false;
  // Opens /db.zova: create (0), open (1) or open for extension upgrade (2).
  // A read-only connection never writes, so it keeps the default journal.
  // Native create has no busy-timeout option, so a created name sets it after.
  const openFile = (mode, args = {}) => {
    const busyTimeoutMs = count(args.busyTimeoutMs ?? 0, "busyTimeoutMs");
    check(module._zw_open_file(mode, count(args.pageSize ?? 0, "pageSize"), args.readOnly ? 1 : 0, busyTimeoutMs));
    if (mode === 0 && busyTimeoutMs !== 0) call(61, request().u32(busyTimeoutMs));
    if (!args.readOnly) withBytes(sqlText("PRAGMA journal_mode=DELETE; PRAGMA synchronous=FULL;"), pointer => check(module._zw_exec(pointer)));
  };
  const check = status => {
    if (status === 0) return;
    const pointer = module._zw_error();
    const name = module.UTF8ToString(module._zw_status_name(status));
    throw Object.assign(new Error(pointer ? module.UTF8ToString(pointer) : name), { status: name, statusCode: status });
  };
  const withBytes = (bytes, use) => {
    const pointer = module._malloc(Math.max(bytes.length, 1));
    if (!pointer) throw new Error("WASM allocation failed");
    try {
      module.HEAPU8.set(bytes, pointer);
      return use(pointer, bytes.length);
    } finally { module._free(pointer); }
  };
  const readBytes = () => {
    const pointer = module._zw_bytes();
    const length = module._zw_length();
    // Obtain a fresh view after every native call: memory growth replaces it.
    return module.HEAPU8.slice(pointer, pointer + length);
  };
  // The helpers below act on the statement last prepared or selected.
  const bindAll = values => {
    if (!Array.isArray(values ?? [])) throw invalid("Parameters must be an array");
    const parameters = (values ?? []).map(sqlValue);
    check(module._zw_count(1));
    if (module._zw_number() !== parameters.length) throw invalid("Parameter count mismatch");
    parameters.forEach(([type, integer, real, bytes], index) => {
      withBytes(bytes, (pointer, length) => check(module._zw_bind(index + 1, type, integer, real, pointer, length)));
    });
  };
  const columnNames = () => {
    check(module._zw_count(0));
    const count = module._zw_number();
    const columns = [];
    for (let index = 0; index < count; index++) {
      check(module._zw_name(index));
      columns.push(decoder.decode(readBytes()));
    }
    return columns;
  };
  const readRows = (count, limit) => {
    const rows = [];
    while (rows.length < limit) {
      check(module._zw_step());
      if (!isRow(module._zw_number())) return { rows, done: true };
      const row = [];
      for (let index = 0; index < count; index++) {
        check(module._zw_column(index));
        switch (module._zw_number()) {
          case 1: row.push(module._zw_integer()); break;
          case 2: row.push(module._zw_float()); break;
          case 3: row.push(decoder.decode(readBytes())); break;
          case 4: row.push(readBytes()); break;
          case 5: row.push(null); break;
          default: throw unknownCode("column type", module._zw_number());
        }
      }
      rows.push(row);
    }
    return { rows, done: false };
  };
  const prepare = sql => {
    withBytes(sqlText(sql), pointer => check(module._zw_prepare(pointer)));
    return module._zw_number();
  };
  const query = args => {
    prepare(args.sql);
    try {
      bindAll(args.parameters);
      const columns = columnNames();
      return { columns, rows: readRows(columns.length, Infinity).rows };
    } finally { check(module._zw_finalize()); }
  };
  const call = (op, input) => withBytes(input ? input.finish() : new Uint8Array(), (pointer, length) => {
    check(module._zw_call(op, pointer, length));
    return reply(readBytes());
  });
  const flag = (op, input) => { call(op, input); return Boolean(module._zw_number()); };
  const unsigned = (op, input) => { call(op, input); return BigInt.asUintN(64, module._zw_integer()); };
  const edgeScope = a => request().str(a.graphName).str(a.nodeId).u32(code(directions, a.direction, "graph direction")).str(a.edgeType);
  const signed = (op, input) => { call(op, input); return module._zw_integer(); };
  const writeKey = (w, key) => w.bytes(key);
  const walkScope = a => edgeScope({ ...a, nodeId: a.startNodeId, direction: a.direction ?? "outgoing" })
    .u32(count(a.maxDepth, "Maximum depth")).u32(count(a.limit, "Limit"));
  // A fresh-build step whose input fails to encode rolls the session back,
  // as a failed native step does.
  const freshStep = (op, build) => {
    let input;
    try { input = build(); } catch (error) { try { call(135); } catch { /* already ended */ } throw error; }
    return call(op, input);
  };
  // App-defined SQL functions by registration ID. The bridge calls them
  // synchronously while a statement runs; see `answerSqlFunction`.
  const sqlFunctions = new Map();
  let lastSqlFunction = 0;
  // Operation numbers are shared with native/bridge.c.
  const calls = {
    object_put: a => call(1, request().bytes(a.data)).raw(32),
    object_get: a => call(2, request().raw(objectId(a.id))).all,
    object_read_range: a => call(3, request().raw(objectId(a.id)).u64(a.offset).u32(count(a.size, "Range size"))).all,
    object_exists: a => flag(4, request().raw(objectId(a.id))),
    object_size: a => unsigned(5, request().raw(objectId(a.id))),
    object_delete: a => void call(6, request().raw(objectId(a.id))),
    vector_collection_create: a => void call(10, request().str(a.name).u32(count(a.options?.dimensions, "Dimensions"))
      .u32(code(metrics, a.options.metric, "vector metric")).u32(code(elementTypes, a.options.elementType, "vector element type"))),
    vector_collection_exists: a => flag(11, request().str(a.name)),
    vector_collection_info: a => readCollection(call(12, request().str(a.name))),
    vector_collections_list: () => call(13, request().str(null)).list(readCollection),
    vector_collection_delete: a => void call(14, request().str(a.name)),
    vector_put_many: a => void call(15, request().str(a.collection).each(a.vectors, (w, vector) => w.str(vector.id).values(vector.values))),
    vector_get: a => { const r = call(16, request().str(a.collection).str(a.id)); return { id: r.str(), values: r.values() }; },
    vector_exists: a => flag(17, request().str(a.collection).str(a.id)),
    vector_delete: a => void call(18, request().str(a.collection).str(a.id)),
    vector_delete_many: a => void call(19, request().str(a.collection).each(a.ids, writeText)),
    vector_search: a => call(20, request().str(a.collection).values(a.query).u32(count(a.limit, "Limit"))).list(readSearch),
    vector_search_filtered: a => call(22, searchOptions(request().str(a.collection).values(a.query), a)).list(readSearch),
    vector_search_by_id_filtered: a => call(23, searchOptions(request().str(a.collection).str(a.id), a)).list(readSearch),
    vector_search_by_id: a => call(21, request().str(a.collection).str(a.id).u32(count(a.limit, "Limit"))).list(readSearch),
    graph_create: a => void call(30, request().str(a.name)),
    graph_exists: a => flag(31, request().str(a.name)),
    graph_info: a => readGraph(call(32, request().str(a.name))),
    graphs_list: () => call(33).list(readGraph),
    graph_delete: a => void call(34, request().str(a.name)),
    graph_node_put_many: a => void call(35, request().each(a.nodes, writeNode)),
    graph_node_get: a => {
      const r = call(36, request().str(a.graphName).str(a.nodeId));
      const node = { graphName: r.str(), nodeId: r.str(), kind: r.str(), targetType: readTargetType(r) };
      const targetNamespace = r.str();
      const targetRef = r.str();
      if (targetNamespace !== undefined) node.targetNamespace = targetNamespace;
      if (targetRef !== undefined) node.targetRef = targetRef;
      return node;
    },
    graph_node_exists: a => flag(37, request().str(a.graphName).str(a.nodeId)),
    graph_node_delete: a => void call(38, request().str(a.graphName).str(a.nodeId)),
    graph_node_delete_many: a => void call(39, request().str(a.graphName).each(a.nodeIds, writeText)),
    graph_edge_put_many: a => void call(40, request().each(a.edges, writeEdge)),
    graph_edge_delete_many: a => void call(41, request().each(a.edges, writeEdge)),
    graph_edge_get: a => { call(42, writeEdge(request(), a)); return { graphName: a.graphName, fromNodeId: a.fromNodeId, edgeType: a.edgeType, toNodeId: a.toNodeId }; },
    graph_edge_exists: a => flag(43, writeEdge(request(), a)),
    graph_edge_delete: a => void call(44, writeEdge(request(), a)),
    graph_neighbors: a => call(45, edgeScope(a).u32(count(a.limit, "Limit")))
      .list(r => ({ nodeId: r.str(), kind: r.str(), edgeType: r.str() })),
    graph_degree: a => unsigned(46, edgeScope(a)),
    graph_walk: a => call(47, walkScope(a)).list(readWalkItem),
    kv_get_many: a => call(50, request().bytes(a.namespace).each(a.keys, writeKey)).list(r => r.u32() ? r.raw(r.u32()) : null),
    kv_put_many: a => void call(51, request().bytes(a.namespace).each(a.entries, (w, entry) => w.bytes(entry?.key).bytes(entry.value))),
    kv_delete_many: a => void call(52, request().bytes(a.namespace).each(a.keys, writeKey)),
    kv_count: a => unsigned(53, request().bytes(a.namespace)),
    kv_clear_namespace: a => void call(54, request().bytes(a.namespace)),
    // Returns whether the savepoint started its transaction.
    savepoint: a => { const owned = !flag(69); call(55, request().str(a.name)); return owned; },
    // Undoes the savepoint and everything after it. If the savepoint started
    // its transaction, ends that too: a statement left running blocks every
    // release, and a conflict waits for a rollback.
    undo_savepoint: a => {
      let failure;
      try { call(57, request().str(a.name)); call(56, request().str(a.name)); } catch (error) { failure = error; }
      if (a.owned && flag(69)) return check(module._zw_transaction(2));
      if (failure) throw failure;
    },
    release_savepoint: a => void call(56, request().str(a.name)),
    rollback_to_savepoint: a => void call(57, request().str(a.name)),
    changes: () => signed(58),
    total_changes: () => signed(59),
    last_insert_rowid: () => signed(60),
    set_busy_timeout: a => void call(61, request().u32(count(a.milliseconds, "Busy timeout"))),
    notify: a => void call(62, request().str(a.channel).bytes(encoder.encode(a.payload))),
    listen: a => { call(63, request().str(a.channel)); return module._zw_number(); },
    subscription_receive: a => {
      const r = call(64, request().u32(count(a.handle, "Subscription")));
      return r.u32() ? { channel: r.str(), payload: decoder.decode(r.raw(r.u32())), sequence: r.u64(), droppedBefore: r.u64() } : null;
    },
    subscription_close: a => void call(65, request().u32(count(a.handle, "Subscription"))),
    object_put_with_options: a => call(87, request().bytes(a.data).u32(profile(a.profile))).raw(32),
    object_chunk_count: a => unsigned(84, request().raw(objectId(a.id))),
    object_manifest: a => {
      const r = call(85, request().raw(objectId(a.id)));
      return { objectId: r.raw(32), sizeBytes: r.u64(), chunkCount: r.u64(), chunker: r.str(),
        chunks: r.list(r => ({ index: r.u64(), hash: r.raw(32), offset: r.u64(), sizeBytes: r.u64() })) };
    },
    object_chunk_put: a => void call(80, request().raw(objectId(a.hash)).bytes(a.data).u32(profile(a.profile))),
    object_chunk_get: a => call(81, request().raw(objectId(a.hash))).all,
    object_chunk_exists: a => flag(82, request().raw(objectId(a.hash))),
    object_chunk_delete: a => flag(83, request().raw(objectId(a.hash))),
    object_assemble: a => void call(86, request().raw(objectId(a.id)).u64(a.sizeBytes).u32(profile(a.profile))
      .each(a.chunks, (w, chunk) => w.u64(chunk?.index).raw(objectId(chunk.hash)).u64(chunk.offset).u64(chunk.sizeBytes))),
    object_writer_create: a => { call(70, request().u32(profile(a.profile))); return module._zw_number(); },
    object_writer_write: a => void call(71, request().u32(count(a.handle, "Writer")).bytes(a.data)),
    object_writer_finish: a => call(72, request().u32(count(a.handle, "Writer"))).raw(32),
    object_writer_cancel: a => void call(73, request().u32(count(a.handle, "Writer"))),
    object_reader_create: a => { call(74, request().raw(objectId(a.id))); return module._zw_number(); },
    object_reader_read: a => call(75, request().u32(count(a.handle, "Reader")).u32(count(a.size, "Read size"))).all,
    object_seekable_create: a => {
      call(76, request().raw(objectId(a.id)));
      return { handle: module._zw_number(), size: BigInt.asUintN(64, module._zw_integer()) };
    },
    object_seekable_read_at: a => {
      call(78, request().u32(count(a.handle, "Reader")).u64(a.offset));
      return call(77, request().u32(a.handle).u32(count(a.size, "Read size"))).all;
    },
    object_stream_close: a => void call(79, request().u32(count(a.handle, "Stream"))),
    extension_install: a => void call(102, request().str(a.name)),
    extension_drop: a => void call(103, request().str(a.name)),
    extensions_list: () => call(104).list(readExtension),
    extension_info: a => readExtension(call(105, request().str(a.name))),
    extension_check: a => void call(106, request().str(a.name)),
    extensions_check_all: () => void call(107),
    object_id: a => call(88, request().bytes(a.data)).raw(32),
    object_chunk_id: a => call(89, request().bytes(a.data)).raw(32),
    kv_scan: a => {
      const w = request().bytes(a.namespace).bytes(a.prefix ?? new Uint8Array());
      for (const bound of [a.start, a.end, a.after]) writeOptionalBytes(w, bound);
      const r = call(110, w.u32(count(a.limit, "Limit")).u32(a.keysOnly ? 1 : 0));
      const hasMore = r.u32() !== 0;
      return { entries: r.list(r => ({ key: r.raw(r.u32()), value: r.raw(r.u32()) })), hasMore };
    },
    kv_put_if_absent: a => flag(111, request().bytes(a.namespace).bytes(a.key).bytes(a.value)),
    kv_compare_and_put: a => flag(112, request().bytes(a.namespace).bytes(a.key).bytes(a.expected).bytes(a.value)),
    kv_compare_and_delete: a => flag(113, request().bytes(a.namespace).bytes(a.key).bytes(a.expected)),
    object_set_compression: a => void call(114, request().u32(code(compressions, a.compression, "object compression"))),
    vector_search_multi_i8: a => {
      if (!(a.queryValues instanceof Int8Array)) throw invalid("queryValues must be an Int8Array");
      const w = request().str(a.collection).bytes(new Uint8Array(a.queryValues.buffer, a.queryValues.byteOffset, a.queryValues.byteLength))
        .u32(count(a.queryCount, "queryCount")).u32(count(a.dimensions, "dimensions"));
      if (a.candidateIds === undefined) w.u32(0); else w.u32(1).each(a.candidateIds, writeText);
      return call(115, w.u32(code(multiI8Modes, a.mode ?? "global-min-cosine", "multi-vector search mode"))
        .u32(code(multiI8Aggregations, a.aggregation ?? "min-cosine", "multi-vector aggregation"))
        .u32(count(a.prefilterQueryIndex ?? 0, "prefilterQueryIndex")).u32(count(a.prefilterLimit ?? 0, "prefilterLimit"))
        .u32(count(a.limit, "Limit"))).list(readSearch);
    },
    graph_node_put_many_keyed: a => readKeys(call(116, request().each(a.nodes, writeNode))),
    graph_edge_put_many_keyed: a => readKeys(call(117, request().each(a.edges, writeEdge))),
    graph_nodes_get_keyed: a => call(118, request().str(a.graphName).each(a.keys, writeGraphKey))
      .list(r => r.u32() ? { nodeKey: readGraphKey(r), nodeId: r.str(), kind: r.str(), createdOrder: readGraphKey(r) } : null),
    graph_edges_get_keyed: a => call(119, request().str(a.graphName).each(a.keys, writeGraphKey))
      .list(r => r.u32() ? { edgeKey: readGraphKey(r), sourceNodeKey: readGraphKey(r), edgeType: r.str(),
        targetNodeKey: readGraphKey(r), createdOrder: readGraphKey(r) } : null),
    graph_neighbors_keyed: a => call(120, edgeScope(a).u32(count(a.limit, "Limit")))
      .list(r => ({ edgeKey: readGraphKey(r), neighborNodeKey: readGraphKey(r), nodeId: r.str(), kind: r.str(), edgeType: r.str() })),
    graph_degrees_keyed: a => BigUint64Array.from(call(121, request().str(a.graphName).each(a.nodeKeys, writeGraphKey)
      .u32(code(directions, a.direction, "graph direction")).str(a.edgeType)).list(r => r.u64())),
    graph_edge_payloads_get: a => call(122, request().str(a.graphName).each(a.keys, writeGraphKey))
      .list(r => r.u32() ? r.raw(r.u32()) : null),
    graph_edge_payloads_replace: a => void call(123, request().str(a.graphName)
      .each(a.replacements, (w, item) => writeGraphKey(w, item?.edgeKey).bytes(item.payload))),
    graph_scan: a => {
      const r = call(124, writeScanCursor(writeScanCursor(request().str(a.graphName), a.nodeAfter), a.edgeAfter)
        .u32(count(a.nodeLimit, "nodeLimit")).u32(count(a.edgeLimit, "edgeLimit")));
      const hasMoreNodes = r.u32() !== 0;
      const hasMoreEdges = r.u32() !== 0;
      const nodes = r.list(r => ({ nodeKey: readGraphKey(r), nodeId: r.str(), kind: r.str(), createdOrder: readGraphKey(r) }));
      const edges = r.list(r => ({ edgeKey: readGraphKey(r), sourceNodeKey: readGraphKey(r), edgeType: r.str(),
        targetNodeKey: readGraphKey(r), createdOrder: readGraphKey(r) }));
      return { nodes, edges, hasMoreNodes, hasMoreEdges };
    },
    graph_walk_profiled: a => {
      const r = call(125, walkScope(a));
      const items = r.list(readWalkItem);
      return { items, profile: readWalkProfile(r) };
    },
    graph_build_fresh: a => {
      const op = { normalized: 126, prepared: 127, payloads: 128 }[a.variant];
      if (op === undefined) throw invalid("Unknown fresh graph builder");
      const r = call(op, request().str(a.graphName).each(a.nodes, writeFreshNode).each(a.edges, writeFreshEdge));
      return { nodeKeys: readKeys(r), edgeKeys: readKeys(r) };
    },
    fresh_build_begin: () => void call(129),
    fresh_build_rows: a => void freshStep(a.fts ? 131 : 130, () => {
      const w = request().str(a.tableName).each(a.columns, writeText);
      if (!Array.isArray(a.rows)) throw invalid("Rows must be an array");
      w.u32(count(a.rows.length, "Row count"));
      for (const row of a.rows) {
        if (!Array.isArray(row) || row.length !== a.columns.length) throw invalid("Each row needs one value per column");
        for (const value of row) freshValue(w, value);
      }
      return w;
    }),
    fresh_build_graph: a => void freshStep(132, () => request().str(a.graphName).each(a.nodes, writeFreshNode).each(a.edges, writeFreshEdge)),
    fresh_build_vectors: a => void freshStep(133, () => request().str(a.collection).each(a.vectors, (w, vector) => w.str(vector?.id).values(vector.values))),
    fresh_build_finish: () => {
      const r = call(134);
      return { nodeKeys: readKeys(r), edgeKeys: readKeys(r), profile: readFreshProfile(r) };
    },
    fresh_build_abort: () => void call(135),
    register_function: async a => {
      if (!Number.isInteger(a.arity) || a.arity < -1 || a.arity > 0x7fffffff) throw invalid("Arity must be -1 or a non-negative integer");
      if (typeof a.module !== "string" || typeof a.export !== "string") throw invalid("A SQL function is a module URL and an export name");
      let flags = 0;
      for (const [option, bit] of Object.entries(sqlFunctionFlags)) if (a.options?.[option]) flags |= bit;
      const input = request().str(a.name).u32(a.arity >>> 0).u32(flags);
      let loaded;
      try { loaded = await import(a.module); }
      catch (error) { throw invalid("Cannot load SQL function module " + a.module + ": " + String(error?.message ?? error)); }
      const fn = loaded[a.export];
      if (typeof fn !== "function") throw invalid("SQL function module " + a.module + " has no function export " + a.export);
      const id = ++lastSqlFunction;
      sqlFunctions.set(id, fn);
      try { call(136, input.u32(id)); } catch (error) { sqlFunctions.delete(id); throw error; }
    },
    abi_version: () => { const r = call(137); return { major: r.u32(), minor: r.u32(), patch: r.u32(), version: r.str() }; },
    extension_upgrade: a => void call(138, request().str(a.name)),
    extension_rebuild: a => void call(139, request().str(a.name)),
  };
  // Runs one SQL function call for the bridge. Its arguments are borrowed
  // WASM memory; the answer is copied by zw_sql_result before it returns.
  const answerSqlFunction = (id, pointer, length) => {
    const answer = (type, integer, real, bytes = new Uint8Array()) =>
      withBytes(bytes, (data, size) => module._zw_sql_result(type, integer, real, data, size));
    let value;
    try {
      const r = reply(module.HEAPU8.subarray(pointer, pointer + length));
      const args = Array.from({ length: r.u32() }, () => readSqlArgument(r));
      value = sqlFunctions.get(id)(...args);
    } catch (error) { return answer(5, 0n, 0, encoder.encode(String(error))); }
    if (value === null || value === undefined) return answer(0, 0n, 0);
    switch (typeof value) {
      case "bigint":
        if (value < -(1n << 63n) || value >= (1n << 63n)) return answer(5, 0n, 0, encoder.encode("SQL function result is outside the signed 64-bit range"));
        return answer(1, value, 0);
      case "number": return answer(2, 0n, value);
      case "boolean": return answer(1, value ? 1n : 0n, 0);
      case "string": return answer(3, 0n, 0, encoder.encode(value));
    }
    if (value instanceof Uint8Array) return answer(4, 0n, 0, value);
    const name = typeof value === "object" ? value.constructor?.name ?? "object" : typeof value;
    return answer(5, 0n, 0, encoder.encode("unsupported SQL function result type " + name));
  };
  // Step-by-step statement use; each acts on the statement `handle`.
  const statementCall = (op, a, input) => { check(module._zw_select(a.handle)); return call(op, input); };
  const probe = () => {
    check(module._zw_probe());
    return { formatVersion: Number(module._zw_integer()), compatibility: readCompatibility(module._zw_number()), bytes: module._zw_float() };
  };
  const progress = (phase, done, total) => port.postMessage({ id: currentId, progress: { phase, member: null, done, total } });
  const removeStaging = () => migrationStaging.forEach(name => pool.unlink(name));
  // Names with a stored database, without opening them. A name owned by
  // another worker is listed as in use with no size; an incomplete creation
  // (pending marker) is never listed.
  const listPersistent = async () => {
    if (!globalThis.navigator?.storage?.getDirectory) throw Object.assign(new Error("OPFS is unavailable"), { status: "ZOVA_CANT_OPEN", statusCode: 13 });
    const root = await opfsRoot();
    const names = [];
    const pending = new Set();
    for await (const [entry, handle] of root.entries()) {
      const marker = /^\.zova-([A-Za-z0-9][A-Za-z0-9_-]{0,63})\.pending$/.exec(entry);
      const pool = /^\.zova-([A-Za-z0-9][A-Za-z0-9_-]{0,63})$/.exec(entry);
      if (marker && handle.kind === "file") pending.add(marker[1]);
      else if (pool && handle.kind === "directory") names.push(pool[1]);
    }
    const sizeOf = async directory => {
      let bytes = 0;
      for await (const [, handle] of directory.entries()) bytes += handle.kind === "file" ? (await handle.getFile()).size : await sizeOf(handle);
      return bytes;
    };
    const listed = [];
    for (const listedName of names.sort()) {
      if (pending.has(listedName)) continue;
      let release;
      try { release = await acquireOwnership(listedName); }
      catch (error) {
        if (error?.status !== "ZOVA_BUSY") throw error;
        listed.push({ name: listedName, inUse: true });
        continue;
      }
      try {
        module ??= await createModule();
        sqlite ??= await module.zovaOpfsBootstrap();
        const listedPool = await sqlite.installOpfsSAHPoolVfs({ name: "zova-list-" + ++copies, directory: ".zova-" + listedName, initialCapacity: 6 });
        const stored = listedPool.getFileNames().includes("/db.zova");
        listedPool.pauseVfs();
        if (stored) listed.push({ name: listedName, bytes: await sizeOf(await root.getDirectoryHandle(".zova-" + listedName)), inUse: false });
      } finally { await release(); }
    }
    return listed;
  };
  // Removes a name's storage under its lock; resolves whether anything was stored.
  const deletePersistent = async deleted => {
    if (typeof deleted !== "string" || !/^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/.test(deleted)) throw invalid("Invalid persistent database name");
    if (!globalThis.navigator?.storage?.getDirectory) throw Object.assign(new Error("OPFS is unavailable"), { status: "ZOVA_CANT_OPEN", statusCode: 13 });
    const release = await acquireOwnership(deleted);
    try {
      let existed = true;
      await (await opfsRoot()).removeEntry(".zova-" + deleted, { recursive: true }).catch(error => {
        if (error?.name !== "NotFoundError") throw error;
        existed = false;
      });
      await clearPending(deleted);
      return existed;
    } finally { await release(); }
  };
  // Ends a streamed import that will not complete and releases its name.
  const abortImport = async () => {
    try { call(100, request().u32(0)); } catch { /* the file is removed below */ }
    module._zw_close();
    ["/db.zova-journal", "/db.zova-wal", "/db.zova", convertSource].forEach(file => pool.unlink(file));
    await clearPending(name);
    pool.pauseVfs();
    await releaseOwnership?.();
    state = "closed";
  };
  // The core's copy verification of the imported file, as native restore runs it.
  const verifyImport = () => call(101);
  // A native database copy uses CWAL, which the browser does not have: this
  // makes an imported one a browser database, and leaves any other file alone.
  const adoptImport = () => call(108);
  // Removes the staged copy and anything the copy created under the target name.
  const discardCopy = async () => {
    if (pool) copyStaging.forEach(file => pool.unlink(file));
    if (!copy) return;
    const current = copy;
    copy = undefined;
    if (current.created) ["/db.zova-journal", "/db.zova"].forEach(file => current.pool.unlink(file));
    if (current.pending) await clearPending(current.name);
    current.pool?.pauseVfs();
    await current.release();
  };
  // Requests in a worker that owns a persistent name without opening it.
  const maintain = async (operation, args) => {
    switch (operation) {
      case "probe": {
        const { formatVersion, compatibility } = probe();
        return { formatVersion, compatibility };
      }
      // Staging leaves the database unchanged. The caller sends
      // `migrate_publish` only if the migration was not cancelled meanwhile.
      case "migrate_stage": {
        const info = probe();
        if (info.compatibility === "current") {
          removeStaging();
          return { staged: false };
        }
        if (info.compatibility !== "migratable") {
          const future = info.compatibility === "unsupported_future";
          throw Object.assign(new Error(`Format ${info.formatVersion} cannot be migrated`),
            { status: future ? "ZOVA_UNSUPPORTED_FUTURE_FORMAT" : "ZOVA_UNSUPPORTED_LEGACY_FORMAT", statusCode: future ? 36 : 37 });
        }
        // The staged copy and the publication journal can each need the
        // whole database. Check before copying, not at a mid-copy quota error.
        const estimate = await Promise.resolve(navigator.storage.estimate?.()).catch(() => undefined);
        if (estimate?.quota !== undefined && estimate.usage !== undefined && estimate.quota - estimate.usage < 2 * info.bytes) {
          throw Object.assign(new Error(`Migration needs ${2 * info.bytes} free bytes of origin storage; ${estimate.quota - estimate.usage} are available`),
            { status: "ZOVA_CANT_OPEN", statusCode: 13 });
        }
        removeStaging();
        check(module._zw_migrate_stage(args.verify === false ? 0 : 1));
        return { staged: true };
      }
      case "migrate_publish": {
        if (!pool.getFileNames().includes("/migrate.zova")) throw invalid("No staged migration");
        progress("publish", 0, 1);
        check(module._zw_migrate_publish());
        progress("publish", 1, 1);
        removeStaging();
        return;
      }
      // After a cancelled or interrupted migration: restore committed state,
      // remove staging and report whether the publication had committed.
      case "migrate_settle": {
        const { compatibility } = probe();
        removeStaging();
        return { migrated: compatibility === "current" };
      }
      case "close":
        pool.pauseVfs();
        await releaseOwnership?.();
        state = "closed";
        return;
      default: throw invalid("Unknown maintenance operation");
    }
  };
  const dispatch = async (operation, args) => {
    if (state === "new" && operation === "list_persistent") return listPersistent();
    if (state === "new" && operation === "delete_persistent") return deletePersistent(args.name);
    if (operation === "initialize") {
      if (state !== "new") throw invalid("Worker already initialized");
      state = "initializing";
      if (args.data !== undefined && (args.name === undefined || !(args.data instanceof Uint8Array))) throw invalid("Import requires a name and Uint8Array bytes");
      if (args.name !== undefined && (typeof args.name !== "string" || !/^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/.test(args.name))) throw invalid("Invalid persistent database name");
      if (args.maintenance && (args.name === undefined || args.data !== undefined)) throw invalid("Maintenance requires a name only");
      if (args.restoreFrom !== undefined && args.name !== undefined) throw invalid("Restore to memory takes only a source name");
      // A memory database restored from a stored one: owned only while copying.
      const restoreFrom = args.restoreFrom;
      if (restoreFrom !== undefined) args = { name: restoreFrom, existing: true, verify: args.verify };
      let created = false;
      let marked = false;
      try {
        if (args.name !== undefined) releaseOwnership = await acquireOwnership(args.name, args.maintenance ? Number(args.waitMs ?? 0) : 0);
        module = await createModule();
        module.zovaProgress = (phase, member, done, total) => {
          port.postMessage({ id: currentId, progress: progressEvent(phase, member, done, total) });
          return 0;
        };
        module.zovaSqlFunction = answerSqlFunction;
        module.zovaSqlDestroy = id => sqlFunctions.delete(id);
        if (args.name === undefined) {
          check(module._zw_create(count(args.pageSize ?? 0, "pageSize")));
        } else {
          if (!globalThis.navigator?.storage?.getDirectory || typeof FileSystemFileHandle === "undefined" || !FileSystemFileHandle.prototype.createSyncAccessHandle) {
            throw Object.assign(new Error("OPFS synchronous storage is unavailable"), {status:"ZOVA_CANT_OPEN",statusCode:13});
          }
          await clearInterruptedCreation(args.name);
          sqlite = await module.zovaOpfsBootstrap();
          pool = await sqlite.installOpfsSAHPoolVfs({directory:".zova-" + args.name,initialCapacity:6});
          name = args.name;
          const vfs = sqlite.capi.sqlite3_vfs_find("opfs-sahpool");
          if (!vfs || sqlite.capi.sqlite3_vfs_register(vfs,1)) throw new Error("Cannot select OPFS VFS");
          if (args.maintenance) {
            state = "maintenance";
            return;
          }
          created = !pool.getFileNames().includes("/db.zova");
          if ((args.existing || args.readOnly || args.upgrade) && created) throw Object.assign(new Error("No stored database: " + args.name), { status: "ZOVA_NOT_ZOVA_DATABASE", statusCode: 31 });
          if (restoreFrom !== undefined) {
            call(94, request().str("/db.zova").u32(args.verify === false ? 0 : 1));
            pool.pauseVfs();
            pool = undefined;
            name = undefined;
            const release = releaseOwnership;
            releaseOwnership = undefined;
            await release();
            state = "open";
            return;
          }
          if (args.data !== undefined || args.importing) {
            // Import never replaces stored data; the validated open below
            // decides whether the bytes are an acceptable Zova database.
            if (!created) throw Object.assign(new Error("Database already exists: " + args.name), { status: "ZOVA_DESTINATION_EXISTS", statusCode: 33 });
            await setPending(args.name);
            marked = true;
          }
          if (args.importing) {
            converting = Boolean(args.convert);
            call(98, request().u32(converting ? 1 : 0));
            state = "importing";
            return;
          }
          if (args.data !== undefined) {
            try { pool.importDb("/db.zova", args.data); }
            catch (error) { throw Object.assign(new Error(String(error.message ?? error)), { status: "ZOVA_NOT_ZOVA_DATABASE", statusCode: 31 }); }
            adoptImport();
          }
          openFile(created && args.data === undefined ? 0 : args.upgrade ? 2 : 1, args);
          if (marked) {
            verifyImport();
            await clearPending(args.name);
            marked = false;
          }
        }
      } catch (error) {
        if (module) module._zw_close();
        if (pool) {
          if (created) {
            pool.unlink("/db.zova-journal");
            pool.unlink("/db.zova-wal");
            pool.unlink("/db.zova");
          }
          pool.pauseVfs();
        }
        if (marked) await clearPending(args.name);
        await releaseOwnership?.();
        throw error;
      }
      state = "open";
      return;
    }
    if (operation === "close" && state === "closed") return;
    if (state === "maintenance") return maintain(operation, args);
    if (state === "importing") {
      switch (operation) {
        case "import_write":
          if (!(args.data instanceof Uint8Array)) throw invalid("Imported chunks must be Uint8Array values");
          return void call(99, request().bytes(args.data));
        case "import_finish":
          try {
            call(100, request().u32(1));
            if (converting) {
              check(module._zw_convert());
              pool.unlink(convertSource);
            } else adoptImport();
            openFile(1);
            verifyImport();
            await clearPending(name);
          } catch (error) { await abortImport(); throw error; }
          state = "open";
          return;
        case "import_abort": case "close": return abortImport();
        default: throw invalid("Database is still being imported");
      }
    }
    if (state !== "open") throw invalid("Database is not open");
    switch (operation) {
      case "exec": return withBytes(sqlText(args.sql), pointer => check(module._zw_exec(pointer)));
      case "query": return query(args);
      case "kv_get": case "kv_put": case "kv_delete": {
        const value = operation === "kv_put" ? args.value : new Uint8Array();
        if (![args.namespace, args.key, value].every(x => x instanceof Uint8Array)) throw invalid("KV inputs must be Uint8Array values");
        const op = operation === "kv_get" ? 0 : operation === "kv_put" ? 1 : 2;
        return withBytes(args.namespace, (ns, nsLen) => withBytes(args.key, (key, keyLen) => withBytes(value, (data, len) => {
          check(module._zw_kv(op, ns, nsLen, key, keyLen, data, len));
          if (op === 0) return module._zw_number() ? readBytes() : null;
          if (op === 2) return Boolean(module._zw_number());
        })));
      }
      case "begin": return check(module._zw_transaction(0));
      case "begin_deferred": return check(module._zw_transaction(3));
      case "vacuum": return void call(90);
      case "reclaim":
        return call(91, request().u64(BigInt(count(args.maxPages ?? 0, "maxPages"))).u32(count(args.stepPages ?? 0, "stepPages")))
          .list(readReclaimed);
      // A verified copy to another persistent name, in requests the caller can
      // stop between: begin (own and check the target), stage (copy and verify
      // in this pool), publish (copy into the target pool) or discard.
      case "copy_begin": {
        if (!pool) throw invalid("Only persistent databases can be copied to a name; export() a memory database");
        if (copy) throw invalid("A copy is already in progress");
        if (typeof args.target !== "string" || !/^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/.test(args.target)) throw invalid("Invalid persistent database name");
        const exists = () => Object.assign(new Error("Database already exists: " + args.target), { status: "ZOVA_DESTINATION_EXISTS", statusCode: 33 });
        if (args.target === name) throw exists();
        copy = { name: args.target, release: await acquireOwnership(args.target), pending: false, created: false };
        try {
          await clearInterruptedCreation(copy.name);
          copy.vfs = "zova-copy-" + ++copies;
          copy.pool = await sqlite.installOpfsSAHPoolVfs({ name: copy.vfs, directory: ".zova-" + copy.name, initialCapacity: 6 });
          if (copy.pool.getFileNames().includes("/db.zova")) throw exists();
          await setPending(copy.name);
          copy.pending = true;
        } catch (error) { await discardCopy(); throw error; }
        return;
      }
      case "copy_stage":
        if (!copy) throw invalid("No copy in progress");
        copyStaging.forEach(file => pool.unlink(file));
        return void call(92, request().str("/copy.zova").u32(args.compact ? 1 : 0).u32(args.verify === false ? 0 : 1));
      case "copy_publish": {
        if (!copy || !pool.getFileNames().includes("/copy.zova")) throw invalid("No staged copy");
        progress("publish", 0, 1);
        copy.created = true;
        call(93, request().str("/copy.zova").str(copy.vfs));
        copyStaging.forEach(file => pool.unlink(file));
        await clearPending(copy.name);
        copy.pending = false;
        copy.created = false;
        await discardCopy();
        progress("publish", 1, 1);
        return;
      }
      case "copy_discard": return discardCopy();
      case "statement_step": {
        check(module._zw_select(args.handle));
        check(module._zw_count(0));
        const page = readRows(module._zw_number(), 1);
        return page.done ? { done: true } : { done: false, row: page.rows[0] };
      }
      case "statement_bind_one": {
        check(module._zw_select(args.handle));
        if (!Number.isInteger(args.index) || args.index < 1) throw invalid("Parameter index must be a positive integer");
        const [type, integer, real, bytes] = sqlValue(args.value);
        return withBytes(bytes, (pointer, length) => check(module._zw_bind(args.index, type, integer, real, pointer, length)));
      }
      case "statement_parameter_index": {
        statementCall(66, args, request().str(args.name));
        return module._zw_number() || null;
      }
      case "statement_reset_only": return void statementCall(67, args);
      case "statement_clear_bindings": return void statementCall(68, args);
      case "commit": return check(module._zw_transaction(1));
      case "rollback": return check(module._zw_transaction(2));
      // The committed file, or a serialized memory database. Rejects while a
      // transaction is open; callers hold the database between the reads.
      case "export": {
        call(95);
        try {
          const total = BigInt.asUintN(64, module._zw_integer());
          if (total >= BigInt(absent)) throw invalid("Database is too large for export(); use exportStream()");
          return call(96, request().u64(0n).u32(Number(total))).all;
        } finally { call(97); }
      }
      case "export_begin": call(95); return BigInt.asUintN(64, module._zw_integer());
      case "export_read": return call(96, request().u64(args.offset).u32(count(args.size, "Read size"))).all;
      case "export_end": return void call(97);
      case "prepare": {
        const handle = prepare(args.sql);
        try {
          check(module._zw_count(1));
          return { handle, parameterCount: module._zw_number(), columns: columnNames() };
        } catch (error) { module._zw_finalize(); throw error; }
      }
      case "statement_query":
        check(module._zw_select(args.handle));
        try {
          check(module._zw_reset());
          bindAll(args.parameters);
          const columns = columnNames();
          return { columns, rows: readRows(columns.length, Infinity).rows };
        } finally { module._zw_reset(); }
      case "statement_bind":
        check(module._zw_select(args.handle));
        check(module._zw_reset());
        try { return bindAll(args.parameters); }
        catch (error) { module._zw_reset(); throw error; }
      case "statement_fetch": {
        check(module._zw_select(args.handle));
        check(module._zw_count(0));
        const columns = module._zw_number();
        try {
          const page = readRows(columns, Math.max(1, count(args.maxRows, "Batch size")));
          if (page.done) module._zw_reset();
          return page;
        } catch (error) { module._zw_reset(); throw error; }
      }
      case "statement_reset":
        check(module._zw_select(args.handle));
        return check(module._zw_reset());
      case "statement_finalize":
        check(module._zw_select(args.handle));
        return check(module._zw_finalize());
      case "close":
        await discardCopy();
        check(module._zw_close());
        pool?.pauseVfs();
        await releaseOwnership?.();
        state = "closed";
        return;
      default:
        if (Object.hasOwn(calls, operation)) return calls[operation](args);
        throw invalid("Unknown worker operation");
    }
  };
  port.addEventListener("message", event => {
    const request = event.data;
    queue = queue.then(async () => {
      let fatal = false;
      try {
        if (!Number.isSafeInteger(request?.id) || request.id <= lastId) throw invalid("Request IDs must increase");
        lastId = request.id;
        currentId = request.id;
        const value = await dispatch(request.operation, request.args ?? {});
        // Byte results, and the typed arrays inside batch results, are fresh
        // copies out of WASM memory: move them, do not clone.
        const whole = value instanceof Uint8Array && value.byteOffset === 0 && value.byteLength === value.buffer.byteLength;
        const transfer = batchResults.has(request.operation) ? resultBuffers(value) : whole ? [value.buffer] : [];
        port.postMessage({ id: request.id, ok: true, value }, transfer);
      } catch (error) {
        fatal = state === "initializing" || error instanceof WebAssembly.RuntimeError;
        if (fatal) state = "failed";
        port.postMessage({ id: request?.id, ok: false, fatal, error: {
          message: String(error.message ?? error), status: error.status, statusCode: error.statusCode,
          what: error.what, rawCode: error.rawCode,
        } });
      } finally {
        if (module && state !== "failed") module._zw_release();
      }
    });
  });
}
