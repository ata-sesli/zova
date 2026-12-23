# Zova Rust Bindings

This workspace contains the source-first Rust bindings for Zova.

It contains:

- `zova-sys`: raw C ABI declarations and static linking.
- `zova`: safe Rust wrappers for database lifecycle, SQL prepared statements,
  transactions, explicit vacuum, objects, chunks, manifests, range reads,
  assembly, `ObjectWriter`, vector collections, vector CRUD, and exact vector
  search, graphs, bundled extension lifecycle, plus backup, compact copy,
  restore-to-new-file, and same-process app events.

## Contents

1. [How It Fits](#how-it-fits)
2. [Install From crates.io](#install-from-cratesio)
3. [Local Build](#local-build)
4. [Handle Policy](#handle-policy)
5. [Pools](#pools)
6. [Example](#example)
7. [Savepoints](#savepoints)
8. [App Events](#app-events)
9. [Graphs](#graphs)
10. [Operational Safety](#operational-safety)
11. [Extensions](#extensions)

## How It Fits

Rust users normally use the safe `zova` crate. The lower-level `zova-sys` crate
is there for ABI coverage and for users who explicitly want raw C calls.

```mermaid
flowchart LR
    App["Rust app"]
    Safe["zova crate<br/>safe API"]
    Sys["zova-sys<br/>raw C ABI"]
    CABI["libzova_c.a"]
    File["local .zova file"]

    App --> Safe
    Safe --> Sys
    Sys --> CABI
    CABI --> File
```

## Install From crates.io

Use the safe crate for normal Rust applications:

```toml
[dependencies]
zova = "2.0.0-alpha.1"
```

Use the raw FFI crate only when you want to call the C ABI directly:

```toml
[dependencies]
zova-sys = "2.0.0-alpha.1"
```

Both crates contain native code. The default build path compiles Zova's static C
ABI library through `zova-sys` from target-specific generated C, so registry
users still need:

- Rust,
- Clang and a platform linker/SDK (clang-cl and MSVC tools on Windows).

Zova 1.0.0 established the stable native 1.x contract described in
[API_STABILITY.md](../../API_STABILITY.md).
The current `.zova` `format_version` is `16`.
Zova does not migrate older format databases in place. Format-9,
format-10, format-11, format-12, format-13, format-14 and format-15 databases can be probed and migrated forward with the crate-level
`probe_format(path)` and `migrate_database(source, destination, options)`
functions: migration is explicit, copy-forward, publishes a separately
validated format-16 destination, and never mutates the source.
`migrate_database_with_extensions(source, destination, options, &extensions)`
takes the same `ExtensionOptions` as `Database::open_with_extensions` for
databases with a non-bundled extension installed.
`MigrateOptions::commit_protocol` selects the migrated set's commit protocol;
it defaults to `CommitProtocol::Cwal`.

`migrate_database_with_plugins` and its progress variant also accept
statically linked plugins.

The safe `zova` crate covers every function in the C ABI:

- Opaque-key graph APIs: `put_graph_nodes_keyed`, `get_graph_edges_keyed`,
  `graph_neighbors_keyed`, `graph_degrees_keyed`, edge payloads, `graph_scan`
  pages, directional walks with an optional profile, and keyed fresh graph
  builds with or without edge payloads.
- `Database::begin_fresh_build` returns a `FreshBuild` session that loads
  tables, FTS tables, one graph and vector collections, then publishes them
  together with `finish`. Dropping the session rolls it back.
- `search_vectors_multi_i8` for multi-row int8 queries.
- `register_function` for application-defined scalar SQL functions. Panics and
  non-UTF-8 text arguments become SQL errors.
- `LinkedPlugin` with `create_with_plugins`, `open_with_plugins`,
  `open_for_extension_upgrade`, `extension_upgrade` and `extension_rebuild`.
- `create_with_options`, `abi_version`, and the extension bundle
  `verify_extension_bundle`, `trust_extension_bundle` and
  `untrust_extension_bundle` functions.

`SharedDatabase` exposes the same methods; its `register_function` requires a
`Send` closure.

## Native Build

Registry builds use target-specific generated-C packages selected automatically
by Cargo. Install Rust and Clang (clang-cl/MSVC tools on Windows); Zig is not
needed. Supported release targets are Linux GNU x86_64/arm64, macOS arm64, and
Windows MSVC x86_64. Unsupported automatic targets fail explicitly.

`ZOVA_LIB_DIR` selects a caller-provided native library. `ZOVA_SOURCE_DIR`
selects an explicit Zig source tree and requires Zig 0.17.0. `ZOVA_INCLUDE_DIR`
overrides header metadata. See [zova-sys build requirements](zova-sys/README.md#native-build).

The CWAL tests return early, and pass, on a library without CWAL. CI sets
`ZOVA_REQUIRE_CWAL=1` so that they fail instead.

Maintainers generate all four source packages with
`python3 scripts/generate-rust-platforms.py`. Each package records target and
version metadata and hashes. CI verifies the same six-crate artifact set on
all four platforms before ordered publication.

## Handle Policy

The C ABI serializes calls on one `zova_database` handle, so the native handle
can be called from multiple threads safely, one call at a time. Rust exposes two
safe surfaces on top of that:

- `Database` is the single-owner API. It is deliberately not `Send` or `Sync`,
  and its methods use mutable borrows.
- `SharedDatabase` is the opt-in shared API. It is `Clone + Send + Sync`,
  serializes calls with a Rust mutex, and copies C ABI diagnostics before
  another Rust thread can replace them.

Use one `SharedDatabase` when you want a simple shared storage handle, such as
from Tauri commands or worker threads. It is safe, but not parallel: one call on
that handle runs at a time. Open multiple `Database` or `SharedDatabase` handles
to the same file for true concurrent SQLite work and let SQLite locking decide
cross-handle concurrency.

For multi-call units that must not interleave with other calls on the same
shared handle, use `SharedDatabase::with_exclusive`,
`SharedDatabase::transaction`, or `SharedDatabase::transaction_immediate`.

Use `Database::open_with_options` with `OpenOptions { read_only: true, .. }`
or `SharedDatabase::open_with_options` for read-only handles, and
`set_busy_timeout` when an application wants SQLite to wait briefly on
cross-handle contention. No nonzero timeout is installed by default. A write
from a WAL transaction whose view predates another handle's commit fails with
`Status::BusySnapshot` without waiting: roll back and run the transaction
again. `docs/concurrency.md` lists, per lock error, whether to wait or retry.

## Pools

`Pool` opens a fixed number of writers (one by default) and read-only readers
on one database file. It is `Clone + Send + Sync`; share it between threads.

```rust,no_run
use zova::{Pool, PoolOptions};

let pool = Pool::open("app.zova", PoolOptions { reader_count: 4, ..Default::default() })?;
let mut writer = pool.writer(None)?;          // waits until the writer is free
writer.exec("insert into notes(body) values ('draft')")?;
drop(writer);                                 // hands the handle back
let reader = pool.reader(Some(std::time::Duration::from_millis(50)))?;
# Ok::<(), zova::Error>(())
```

What runs in parallel: each reader and the writer are separate SQLite
connections, so up to `reader_count` reads run at the same time as one write.
In WAL mode a reader sees the last committed state and does not wait for the
writer. With one writer, writes run one at a time. On a CWAL database,
`writer_count` up to 64 opens several writers: their `begin` is optimistic, a
transaction that conflicts with another writer's commit fails with
`Status::Conflict` until it is rolled back, and Zova calls such as `kv_put`
or `put_vector` on different members commit in parallel. `begin_immediate`
reserves every member instead. A reader rejects writes with
`Status::ReadOnly`.

- `reader(timeout)` and `writer(timeout)` return guards that deref to
  `Database`. `None` waits until a handle is free; a timeout that expires
  returns `Status::Busy`.
- Dropping a guard, or the `Database` from `into_database()`, returns the
  handle and rolls back any transaction still open on it. A handle with a
  live statement or object reader stays checked out until that child closes.
- Guards are not `Send`: use a handle on the thread that checked it out.
- `register_function` and `set_object_compression` apply to every handle and
  return `Status::Misuse` while any handle is checked out. Pool functions must
  be `Send + Sync`, since several handles call them at once.
- The native pool closes when the last `Pool` clone and the last checked-out
  handle are dropped. In-memory databases are refused. `reader_count` 0
  selects 4 and at most 64 are allowed; `writer_count` 0 selects 1 and at most
  64 are allowed, more than one only on CWAL (`Status::InvalidArgument` on
  plain WAL); `busy_timeout_ms` 0 selects 5000.

## Example

Records use prepared SQL statements:

```rust
use zova::{Database, Step};

let mut db = Database::create("example.zova")?;
db.exec("create table notes(id integer primary key, body text not null)")?;

let mut insert = db.prepare("insert into notes(body) values (?1)")?;
insert.bind_text(1, "hello from Rust")?;
assert_eq!(insert.step()?, Step::Done);
assert_eq!(db.changes()?, 1);
let rowid = db.last_insert_rowid()?;
```

Use `Database::changes`, `Database::total_changes`,
`Database::last_insert_rowid`, and `Statement::column_name` for normal
application SQL record helpers. They are not a public interface to Zova's
private `_zova_*` tables.

## Savepoints

Use explicit savepoints for partial rollback inside one connection:

```rust
let mut db = Database::open("app.zova")?;
db.begin_immediate()?;
db.savepoint("attach_file")?;
db.exec("insert into attachments(filename) values ('draft.txt')")?;
db.rollback_to_savepoint("attach_file")?;
db.release_savepoint("attach_file")?;
db.commit()?;
```

`SharedDatabase` exposes the same methods. Inside
`SharedDatabase::transaction` or `transaction_immediate`, the guard also has
`savepoint`, `rollback_to_savepoint`, and `release_savepoint`, so nested
checkpoints do not interleave with other threads on the shared handle.

Savepoint names are strict ASCII identifiers: 1-64 bytes, first byte
`[A-Za-z_]`, remaining bytes `[A-Za-z0-9_]`, and no case-insensitive `_zova_`
prefix. `ROLLBACK TO` keeps the savepoint active; `RELEASE` removes it.
An inner released savepoint can still be undone by rolling back an outer
transaction or savepoint.

Use `with_savepoint` when you want rollback cleanup tied to a closure:

```rust
db.with_savepoint("attach_file", |db| {
    db.exec("insert into attachments(filename) values ('draft.txt')")?;
    Ok(())
})?;
```

`SharedDatabase::with_savepoint` and `SharedDatabaseGuard::with_savepoint`
hold the shared Rust mutex for the whole closure, so the scoped unit does not
interleave with other threads using the same shared handle.

## App Events

Use `listen` / `notify` for same-process storage workflow notifications. They
are explicit, in-memory, local to one open database handle, and delivered only
after the surrounding Zova transaction commits. Rollback discards pending
notifications.

```rust
let mut db = Database::open("app.zova")?;
let mut sub = db.listen("message:123:attachments")?;

db.begin_immediate()?;
db.exec("insert into attachments(message_id, name) values (123, 'photo.jpg')")?;
db.notify("message:123:attachments", "changed")?;
db.commit()?;

if let Some(note) = sub.try_receive()? {
    assert_eq!(note.channel, "message:123:attachments");
}
```

`SharedDatabase` exposes the same methods. Inside
`SharedDatabase::transaction` or `transaction_immediate`, call `guard.notify`
so the notification belongs to the same serialized transaction scope.
SQL `zova_notify(...)` follows the same transaction rules when the surrounding
transaction/savepoint was opened through Zova helpers; raw SQL transaction
scopes are rejected because Zova cannot track their notification lifetime.

Event delivery is queue-only in v0.18: no callbacks, no blocking receive, no
cross-process delivery, no replay after restart, and no automatic logging of SQL,
object, or vector mutations. Each subscription queue holds 1024 notifications
and drops the oldest entries on overflow; the next received notification reports
how many were dropped before it.

## Graphs

Use graphs when an app needs stable relationships across SQL records, objects,
chunks, vectors, entities, facts, concepts, or external references. Zova stores
the relationship rows; your app still owns the real metadata and chooses stable
node IDs.

```rust
use zova::{
    Database, GraphEdgeInput, GraphNodeInput, GraphTargetType, DEFAULT_GRAPH_NAME,
};

let mut db = Database::open("app.zova")?;
if !db.has_graph(DEFAULT_GRAPH_NAME)? {
    db.create_graph(DEFAULT_GRAPH_NAME)?;
}

db.put_graph_node(GraphNodeInput {
    graph_name: DEFAULT_GRAPH_NAME,
    node_id: "message:123",
    kind: "message",
    target_type: GraphTargetType::Record,
    target_namespace: Some("messages"),
    target_ref: Some("123"),
})?;
db.put_graph_node(GraphNodeInput {
    graph_name: DEFAULT_GRAPH_NAME,
    node_id: "object:8f...",
    kind: "attachment",
    target_type: GraphTargetType::Object,
    target_namespace: Some("sha256"),
    target_ref: Some("8f..."),
})?;
db.put_graph_edge(GraphEdgeInput {
    graph_name: DEFAULT_GRAPH_NAME,
    from_node_id: "message:123",
    edge_type: "has_attachment",
    to_node_id: "object:8f...",
})?;
```

`Database` and `SharedDatabase` expose graph create/list/info/delete, node and
edge CRUD, atomic node/edge batch mutation, neighbor queries, degree, and
bounded walks. `SharedDatabaseGuard` exposes the same graph methods for
transaction and savepoint closures. Vector batch deletion is also available
through `delete_vectors`.

Zova validates Zova-owned target references for objects, object chunks, and
vectors during diagnostics. It does not validate arbitrary user SQL row
existence; if records should participate in graphs, store the same stable node
ID or target reference in your user table and join back from graph traversal
results in app code.

Graph node IDs can contain app identifiers that may be sensitive in exports or
logs. Choose export-safe IDs when that matters.

Zova also registers read-only SQL graph virtual tables on Zova connections. Use
them through normal prepared statements when you want to join traversal results
directly back to app tables:

```rust
let mut stmt = db.prepare(
    "select m.body
     from zova_graph_neighbors as g
     join messages as m on m.graph_node_id = g.node_id
     where g.graph_name = 'default'
       and g.source_node_id = 'message:123'
       and g.\"limit\" = 20
     order by g.rank",
)?;
```

`zova_graph_neighbors` returns one-hop nodes. `zova_graph_walk` returns bounded
directed walks with `depth`, `predecessor_node_id`, and `edge_type`.

## Operational Safety

Use `backup_to` for a faithful snapshot, `compact_to` for a space-reclaiming
copy, and `restore_backup` to copy a backup into a new destination file.
Destinations must be `.zova` paths and are never overwritten.

```rust
use zova::{restore_backup, BackupOptions, CompactOptions, Database, RestoreOptions};

let mut db = Database::open("app.zova")?;
db.backup_to("app.backup.zova", BackupOptions::default())?;
db.compact_to("app.compact.zova", CompactOptions::default())?;
restore_backup(
    "app.backup.zova",
    "app.restored.zova",
    RestoreOptions::default(),
)?;
```

`SharedDatabase` exposes the same `backup_to` and `compact_to` methods. By
default, each operation verifies the destination after copying. Pass
`BackupOptions { verify: false, ..Default::default() }` (likewise for
`CompactOptions` and `RestoreOptions`) only when you will verify separately.

A set whose bound stores are all named `default` is copied into one file, which
holds only Zova's own storage of each store; if a store file also holds an
application table, the copy fails with `Misuse` naming the store and table.
Set `store_files: true` to copy each store into its own file beside the
destination, keeping every table in it (`restore_backup_to_memory` refuses
it).

`reclaim_space` releases free pages in place, in short write transactions, from
files in incremental auto-vacuum mode, the default for files created by
format 13. It returns one `ReclaimedMember` per member file; a member in
`AutoVacuum::None` mode releases nothing and needs `compact_to` instead.
`ReclaimOptions { max_pages, .. }` caps one call.

```rust
use zova::ReclaimOptions;

let members = db.reclaim_space(ReclaimOptions::default())?;
println!("{} pages released", members[0].pages_released);
```

`checkpoint` runs a WAL checkpoint on the main file and every attached store
and returns one `CheckpointedMember` per member with its WAL and checkpointed
frame counts; a member not in WAL mode reports zero frames. See
`docs/concurrency.md`.

```rust
use zova::CheckpointMode;

for member in db.checkpoint(CheckpointMode::Truncate)? {
    println!("{:?} {} frames", member.member, member.wal_frames);
}
```

Bound stores keep a main database's objects, vectors or graphs in separate
`.zova` files. `create_store(StoreRole::Object, path)` creates an empty store;
`bind_store`, `split_store` (which moves existing rows and returns
`SplitStoreCounts`), `unbind_store` and `bound_store` (`None` when unbound) run
on `Database` and `SharedDatabase`. They need a read-write handle outside a
transaction; a bound path is recorded as given.

```rust
use zova::StoreRole;

zova::create_store(StoreRole::Object, "objects.zova")?;
db.bind_store(StoreRole::Object, "objects.zova")?;
let info = db.bound_store(StoreRole::Object)?.expect("bound");
```

A new file database is a one-member CWAL set; `create_with_options` with
`CreateOptions { commit_protocol: CommitProtocol::PlainWal, ..CreateOptions::default() }`
creates a plain WAL database instead. Opening a database from Zova 1.x fails with
`ZOVA_MIGRATION_REQUIRED` ("this database was created by Zova 1.x; run `zova migrate`") and leaves
its files unchanged.

`commit_protocol()` reports the set's commit protocol: `CommitProtocol::Cwal`
or `CommitProtocol::PlainWal`.
`set_commit_protocol(CommitProtocol::Cwal)` switches every member to WAL mode
and the set to the cross-file commit protocol (CWAL), so a transaction that
writes several members commits atomically across them, and
`CommitProtocol::PlainWal` switches back and leaves every member in WAL mode.
`SharedDatabase` has the same calls. Switching reopens the handle. The handle must be on a file and the only one
on the set, outside a transaction, with no open
child handles or registered SQL functions; register SQL functions after
switching. A CWAL set allows up to 64 read-write handles and any number of read-only
ones. Do not open its member files with another SQLite library in the same
process. See `docs/concurrency.md`.

Diagnostic recovery commands such as `zova doctor`, `zova salvage --dry-run`,
and `zova salvage <source> <destination>` are CLI-first. In v0.25, CLI salvage
copies valid core data and uses extension salvage hooks for extension-owned
storage. The Rust crates do not expose typed doctor/salvage report APIs yet,
and library code should not parse the human text output as a stable binding
contract.

## Extensions

Rust exposes lifecycle methods for extensions already present in the current
process registry. The default registry includes bundled extensions such as
`trgm`, so Rust applications can install, list, check, and drop `trgm` directly.
The low-level `zova-sys` crate exposes the C ABI for scalar SQL callback
registration and trusted `.zovaext` bundle loading. From 1.2.0, safe Rust and
generated-C packages support explicit selection at create/open:

```rust
let extensions = zova::ExtensionOptions {
    bundle_paths: vec!["./search.zovaext".into()],
    trust_store_path: None,
};
let mut db = zova::Database::create_with_extensions("app.zova", &extensions)?;
db.install_extension("search")?;
// Reopen with Database::open_with_extensions(path, OpenOptions, &extensions).
```

`SharedDatabase` provides the same constructors. First trust the bundle using
`zova extension trust ./search.zovaext`; opening never grants trust. Code must
match the host and include its runtime dependencies. Libraries remain alive
through child handles. Published 1.1.0 packages do not include this
support. Application callbacks and explicit data upgrades remain raw C/sys
only, not safe Rust wrappers. See the
[capability matrix](../../docs/extensions.md#availability-and-binding-matrix).

See [../../docs/extensions.md](../../docs/extensions.md) for the current host
contract and trust model. A fuller records/objects/vectors/graphs example lives
in `zova/examples/extensions.rs`.

```rust
let mut db = Database::open("app.zova")?;
db.install_extension("trgm")?;

let info = db.extension_info("trgm")?;
assert_eq!(info.storage_prefix, "_zova_ext_trgm_");
db.check_extensions()?;

let mut put = db.prepare(
    "select zova_trgm_put('messages', ?1, 'record', 'messages', ?2, ?3)"
)?;
put.bind_text(1, "message:123")?;
put.bind_text(2, "123")?;
put.bind_text(3, "attachment upload failed")?;
assert_eq!(put.step()?, Step::Row);

let mut search = db.prepare(
    "select document_id, score from zova_trgm_search \
     where index_name = 'messages' and query = ?1 and \"limit\" = 10 \
     order by rank"
)?;
search.bind_text(1, "attachement failed")?;
```

Objects can live beside ordinary SQL metadata:

```rust
use std::convert::TryFrom;
use zova::{Database, ObjectId, Step};

let mut db = Database::create("files.zova")?;
db.exec("create table attachments(id integer primary key, object_id blob not null)")?;

let id = db.put_object(b"file bytes")?;

let mut insert = db.prepare("insert into attachments(object_id) values (?1)")?;
insert.bind_blob(1, id.as_ref())?;
assert_eq!(insert.step()?, Step::Done);
drop(insert);

let mut query = db.prepare("select object_id from attachments where id = 1")?;
assert_eq!(query.step()?, Step::Row);
let stored_id = ObjectId::try_from(query.column_blob(0)?.unwrap().as_slice())?;
drop(query);

assert_eq!(db.get_object(stored_id)?, b"file bytes");
```

For large writes, use `Database::object_writer()` to stream data into Zova
without keeping the complete object in memory. Transfer state, filenames, MIME
types, and application references still belong in user SQL tables.
Writer operations serialize through their parent database handle at the C ABI
boundary. Single-file object writes keep the existing object transaction policy;
when an object store is bound, object writes participate in the same Zova
transaction/savepoint scope through SQLite `ATTACH`.

`Database::set_object_compression(ObjectCompression::Lz4)` (also on
`SharedDatabase`) makes that handle store each new chunk as an LZ4 block when
that is smaller than the chunk. The setting is per handle, defaults to
`ObjectCompression::None`, and is not stored in the file. Object IDs, chunk
hashes and manifests are unchanged, and every read decodes compressed chunks.

Vectors follow Zova's SQL-metadata model: store labels, document ids, and other
metadata in ordinary tables, and store numeric vectors in a named collection.

```rust
use zova::{Database, VectorCollectionOptions, VectorInput, VectorMetric};

let mut db = Database::create("vectors.zova")?;
db.exec("create table chunks(id text primary key, vector_id text not null, body text)")?;

db.create_vector_collection(
    "chunks",
    VectorCollectionOptions {
        dimensions: 2,
        metric: VectorMetric::L2,
        element_type: zova::VectorElementType::F32,
    },
)?;
db.put_vectors(
    "chunks",
    &[
        VectorInput { id: "v1", values: zova::VectorValues::F32(&[0.0, 0.0]) },
        VectorInput { id: "v2", values: zova::VectorValues::F32(&[1.0, 0.0]) },
    ],
)?;

let nearest = db.search_vectors("chunks", zova::VectorValues::F32(&[0.0, 0.0]), 2)?;
assert_eq!(nearest[0].id, "v1");
```

Vectors are typed by default. Use `VectorElementType`, `VectorCollectionOptions`,
and `VectorValues`.
`F16` values are raw IEEE 754 binary16 bits carried as `u16`; `I8` values are
raw signed bytes with no quantization metadata.

```rust
use zova::{VectorCollectionOptions, VectorElementType, VectorMetric, VectorValues, VectorValuesOwned};

db.create_vector_collection(
    "scores_i8",
    VectorCollectionOptions {
        dimensions: 2,
        metric: VectorMetric::L2,
        element_type: VectorElementType::I8,
    },
)?;
db.put_vector("scores_i8", "near", VectorValues::I8(&[1, -1]))?;

db.create_vector_collection(
    "halves",
    VectorCollectionOptions {
        dimensions: 2,
        metric: VectorMetric::L2,
        element_type: VectorElementType::F16,
    },
)?;
db.put_vector("halves", "one", VectorValues::F16(&[0x3c00, 0x0000]))?;
assert_eq!(db.get_vector("halves", "one")?.values, VectorValuesOwned::F16(vec![0x3c00, 0]));
```

SQL-native vector search is available through prepared statements too. Bind
query vectors as little-endian `f32` blobs when calling `zova_vector_distance`
or querying `zova_vector_search`; see `zova/examples/vectors.rs` for a complete
metadata join example.

## Bound Stores

A database can bind up to 30 object, vector and graph stores, each under a name.
The object, vector, and graph methods above transparently use the stores named
`default` after `Database::open` or `SharedDatabase::open`.

`create_store(role, path)` creates an empty store file. `bind_store`,
`split_store` (which moves existing rows), `unbind_store` and `bound_store` act on
the store named `default`; `bind_named_store`, `split_named_store`,
`unbind_named_store` and `named_store` take a name, and `list_stores` lists every
store. `store_view(kind, name)` returns a view with that store's own object,
vector or graph methods.

`bind_store` fails with `ZOVA_BOUND_STORE_EXISTS` when the kind and name are
already bound. To move a store file, unbind it first. After store files were
moved, `relocate_stores(path, moves, busy_timeout_ms)` saves their new paths, so
that a CWAL set opens again; it returns the indexes of the files that it could not
show to be the newest copy of their store. See
[Optional Bound Stores](../../README.md#optional-bound-object-vector-and-graph-stores).
