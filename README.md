<a href="https://trendshift.io/repositories/62586?utm_source=trendshift-badge&amp;utm_medium=badge&amp;utm_campaign=badge-trendshift-62586" target="_blank" rel="noopener noreferrer"><img src="https://trendshift.io/api/badge/trendshift/repositories/62586/daily?language=Zig" alt="ata-sesli%2Fzova | Trendshift" width="250" height="55"/></a>

# Zova

SQLite-backed embedded database for records, objects, vectors, and graph-aware
relationships in local `.zova` files.

Zova keeps SQLite as the relational core and adds native storage for
content-addressed objects, chunk manifests, streaming writes, exact vector
search, SQL-native vector queries, graph relationships, SQL-native graph
traversal, transaction-aware app events, bound object/vector/graph stores,
diagnostics, salvage, backup, compact copy, restore, and a trusted extension
host foundation.

Current package version: `2.0.0-alpha.5`.

This is a prerelease of Zova 2.0: its API, ABI and storage format may still
change before 2.0.0, and a database it wrote may then not open or migrate. Keep
the originals and backups of your data. The latest stable release is 1.6.1. The
[release notes](.github/release-notes/v2.0.0-alpha.5.md) list what changed since
2.0.0-alpha.4. Those of
[2.0.0-alpha.4](.github/release-notes/v2.0.0-alpha.4.md) also list the known
limits. Those of
[2.0.0-alpha.3](.github/release-notes/v2.0.0-alpha.3.md),
[2.0.0-alpha.2](.github/release-notes/v2.0.0-alpha.2.md) and
[2.0.0-alpha.1](.github/release-notes/v2.0.0-alpha.1.md) list what changed
before that, since 1.6.1.

Zova `1.0.0` established the stable native 1.x contract. The current
`.zova` file `format_version` is `16`, and the
earliest migratable format is `9`. Open never migrates silently: format-9,
format-10, format-11, format-12, format-13, format-14 and format-15 databases are reported as migration-required and left byte-identical,
and downgrades are unsupported. Older databases migrate forward with the
explicit, copy-forward probe and migration surfaces (`zova format` and
`zova migrate` on the CLI, `zova_database_probe_format` and
`zova_database_migrate` on the C ABI, and aligned APIs in the Rust, Python, Go,
and JavaScript bindings). Migration writes only to a new, separately validated
format-16 destination and never mutates the source. The destination uses the
cross-file commit protocol (CWAL). A clean Zova 1.6.0 CWAL set migrates too, and
so does a 2.0.0-alpha.1 database without CWAL, which Zova no longer opens.

[API stability](API_STABILITY.md) defines the public contract, what 2.0 breaks
in it, and which 2.0 features are still alpha.
[Storage compatibility](docs/storage-compatibility.md) is the normative storage
contract. It distinguishes package version, C ABI version, SQLite version, and
Zova storage format, states which formats migrate forward, and documents the
migration workflow, offline locking, bound-store naming, temporary disk
requirements, interruption recovery, and extension compatibility.

Zova's bundled SQLite enables FTS5, R-Tree, Geopoly, carray, built-in math
functions, and the read-only `dbstat` virtual table. These compile options are
shared by native and WASM builds. `carray` takes native pointer bindings through
SQLite's C interface; enabling it does not add a high-level Zova array API.
`dbstat` is available for storage diagnostics; it is not a portable guarantee
for databases opened through an unrelated system SQLite build.
Native builds also enable SQLite's snapshot interface
(`SQLITE_ENABLE_SNAPSHOT`), for the cross-file commit protocol (CWAL), the
default for new databases; it adds no Zova API and is not
enabled in WASM builds. Native
and WASM builds enable SQLite's preupdate hook
(`SQLITE_ENABLE_PREUPDATE_HOOK`) for
[change tracking](docs/change-tracking.md); it costs nothing while no table is
tracked. Native
builds allow 30 attached databases per connection (`SQLITE_MAX_ATTACHED=30`,
SQLite's default is 10); WASM builds keep the default.

Zova also runs in browsers through `zova-wasm`, with worker-owned memory
databases and named OPFS persistence. It follows the native `zova-js` API,
except where a browser makes that impossible. From 1.5.0 it is a stable 1.x
surface; [API_STABILITY.md](API_STABILITY.md#browser-package-zova-wasm) names
the exceptions.
Rust packages now select target-specific generated-C companion crates without
requiring consumer-side Zig or native-source downloads. Python wheels retain
CPython 3.13 stable-ABI coverage for Python 3.13 and 3.14. Storage
is format 16 with explicit 15→16 migration; format 16 records named bound
stores, each with a persistent CWAL member slot, in a rebuilt binding table.
Format 15 reserved the on-disk
markers of the cross-file commit protocol and changed nothing else.
Format 14 added opt-in per-chunk LZ4 compression for objects; migrated chunks
stay uncompressed. Format 13 added a
chunk-reference index for fast object deletes; new files use incremental
auto-vacuum and `zova reclaim` releases free pages in place. Zova 1.5.0 used
format 14, Zova 1.4.0 used format 13 and Zova 1.3.0 used format 12.
See the
[browser package guide](bindings/wasm/README.md) for lifecycle and storage limits.

## Contents

1. [Install](#install)
2. [Dependency Matrix](#dependency-matrix)
3. [Quick Start](#quick-start)
4. [What Zova Stores](#what-zova-stores)
5. [Architecture](#architecture)
6. [Records](#records)
7. [Convert SQLite To Zova](#convert-sqlite-to-zova)
8. [Objects](#objects)
9. [Vectors](#vectors)
10. [SQL-Native Vector Search](#sql-native-vector-search)
11. [Graphs](#graphs)
12. [SQL-Native Graph Traversal](#sql-native-graph-traversal)
13. [Operational Safety](#operational-safety)
14. [App Events](#app-events)
15. [Replication, Prepared Transactions, Change Tracking And Online Indexes](#replication-prepared-transactions-change-tracking-and-online-indexes)
16. [Extensions](#extensions)
17. [Diagnostics And Salvage](#diagnostics-and-salvage)
18. [CLI](#cli)
19. [Bindings](#bindings)
20. [Build From Source](#build-from-source)
21. [Storage Compatibility](#storage-compatibility)
22. [SQLite Policy](#sqlite-policy)
23. [Current Boundaries](#current-boundaries)
24. [Testing](#testing)
25. [Release Package Policy](#release-package-policy)
26. [License](#license)

## Install

`2.0.0-alpha.5` is a prerelease, so package managers install it only when you
name it. Without a version, the commands below install 1.6.1, whose API and
storage format differ from this document.

JavaScript / TypeScript:

```sh
bun add zova-js@next
# or
npm install zova-js@next
```

Rust:

```sh
cargo add zova@2.0.0-alpha.5
```

or:

```toml
[dependencies]
zova = "2.0.0-alpha.5"
```

Python:

```sh
uv add "zova==2.0.0-alpha.5"
```

or:

```sh
python -m pip install "zova==2.0.0-alpha.5"
```

Go:

```sh
go get github.com/ata-sesli/zova/bindings/go/v2@v2.0.0-alpha.5
```

The Go binding uses cgo over Zova's C ABI. The released module carries the
prebuilt C ABI library for each supported platform; see [Go](#go).

C ABI:

```sh
# Download a matching zova-v2.0.0-alpha.5-<platform>-c-abi archive
# from the GitHub Release, or build it locally:
zig build c-abi
```

CLI:

```sh
# Download a matching zova-v2.0.0-alpha.5-<platform>-cli archive
# from the GitHub Release, or build it locally:
zig build
zig-out/bin/zova --help
```

## Dependency Matrix

Zova vendors SQLite. You do not need a system SQLite installation.

| Path | Main Command | Needs Zig | Needs Rust | Needs C Compiler | Notes |
|---|---|---:|---:|---:|---|
| JavaScript / TypeScript | `bun add zova-js@next` / `npm install zova-js@next` | no | no | no | prebuilt Node-API 8 packages for Node 22/24 and Bun |
| Rust | `cargo add zova@2.0.0-alpha.5` | no | yes | yes | `zova-sys` compiles the matching generated-C platform package with Clang |
| Python | `uv add "zova==2.0.0-alpha.5"` / `pip install "zova==2.0.0-alpha.5"` | no | no | no | stable-ABI wheels are published for Linux x86_64/arm64, macOS arm64 and Windows x86_64, and tested on CPython 3.13/3.14; PyPI source builds are not supported |
| Go | `go get github.com/ata-sesli/zova/bindings/go/v2@v2.0.0-alpha.5` | no | no | yes, cgo | 1.5.0 and later carry prebuilt `libzova_c.a` for Linux x86_64/arm64, macOS arm64 and Windows x86_64 (MinGW), and 1.5.0 to 1.6.1 also for macOS x86_64; 1.4.0 and earlier need a release C ABI archive |
| C ABI | release archive or `zig build c-abi` | no, if using a release archive | no | no, if using a release archive | static C ABI library and `zova.h` |
| Zig | package source | yes | no | yes | native API |
| CLI | release archive or `zig build` | no, if using a release archive | no | no, if using a release archive | source-built or prebuilt command line tool |

Minimum tool versions used by the project:

| Tool | Minimum / Current |
|---|---|
| Zig | `0.17.0` or newer |
| Rust | `1.79` or newer |
| Go | `1.22` or newer |
| Python | `3.13` or newer; 3.13 and 3.14 are tested |
| Node.js | `22.13` or newer in the Node 22 line, or Node 24 |
| Bun | current blocking CI release |
| SQLite | vendored `3.55.0` |

Source builds and CI use Zig 0.17.0. Rebuild legacy Zig-native extension bundles
with the matching compiler; their binary contract is compiler-dependent. The
portable C plugin ABI and Zova database format are unchanged by this toolchain
update.

## Quick Start

### JavaScript / TypeScript

```ts
import { Database } from "zova-js";

const db = Database.create("app.zova");
db.exec("create table notes(id integer primary key, body text not null)");
db.transaction((transaction) => {
  transaction.exec("insert into notes(body) values ('hello from TypeScript')");
});
db.close();
```

The npm package name is `zova-js`; the Zova product and native library names
remain unchanged.

### Rust

```rust
use zova::{Database, Step};

fn main() -> Result<(), zova::Error> {
    let mut db = Database::create("app.zova")?;
    db.exec("create table notes(id integer primary key, body text not null)")?;

    let mut insert = db.prepare("insert into notes(body) values (?1)")?;
    insert.bind_text(1, "hello from Rust")?;
    assert_eq!(insert.step()?, Step::Done);

    let object_id = db.put_object(b"large bytes live here")?;

    db.create_vector_collection(
        "chunks",
        zova::VectorCollectionOptions {
            dimensions: 2,
            metric: zova::VectorMetric::L2,
            element_type: zova::VectorElementType::F32,
        },
    )?;
    db.put_vector("chunks", "chunk:1", zova::VectorValues::F32(&[0.0, 1.0]))?;

    println!("stored object: {object_id:?}");
    Ok(())
}
```

### Python

```python
import zova

with zova.Database.create("app.zova") as db:
    db.exec("create table notes(id integer primary key, body text not null)")

    with db.prepare("insert into notes(body) values (?1)") as stmt:
        stmt.bind_text(1, "hello from Python")
        assert stmt.step() == zova.Step.DONE

    object_id = db.put_object(b"large bytes live here")

    db.create_vector_collection(
        "chunks",
        zova.VectorCollectionOptions(2, zova.VectorMetric.L2),
    )
    db.put_vector("chunks", "chunk:1", zova.VectorElementType.F32, [0.0, 1.0])
```

### Go

```go
package main

import zova "github.com/ata-sesli/zova/bindings/go/v2"

func main() {
    db, err := zova.Create("app.zova")
    if err != nil {
        panic(err)
    }
    defer db.Close()

    if err := db.Exec("create table notes(id integer primary key, body text not null)"); err != nil {
        panic(err)
    }
}
```

## What Zova Stores

Zova has four first-class storage shapes:

- **Records:** normal SQLite tables, indexes, views, triggers, and SQL.
- **Objects:** content-addressed bytes using either deduplicating FastCDC-v1
  chunks or fixed 1 MiB streaming chunks, addressed by `SHA-256(full bytes)`.
- **Vectors:** named vector collections with exact flat search and SQL-native
  query helpers.
- **Graphs:** named relationship graphs with application-provided stable node
  IDs and explicit directed edges.

Applications own their metadata in normal SQL tables. Zova-owned private tables
store object bytes, manifests, chunk rows, vector collections, and vector rows.
User tables should reference Zova object ids or vector ids.

```text
SQL row
  title       = "receipt.pdf"
  object_id   = <32-byte ObjectId>
  vector_id   = "receipt:chunk:42"
```

## Architecture

```mermaid
flowchart TD
    App["Application"]
    API["Zova API<br/>Rust, Python, Go, Zig, or C ABI"]
    CLI["zova CLI<br/>inspect, check, doctor, salvage, backup"]
    File["local .zova file<br/>SQLite database"]
    UserSQL["User SQL tables<br/>records and metadata"]
    Meta["_zova_meta<br/>identity and format"]
    Objects["_zova_objects<br/>object ids and sizes"]
    Chunks["_zova_chunks<br/>verified chunk BLOBs"]
    Manifest["_zova_object_chunks<br/>object manifests"]
    VecCols["_zova_vector_collections<br/>dimensions, metric, and element type"]
    Vecs["_zova_vectors<br/>typed vector BLOBs"]
    Graphs["_zova_graphs<br/>named relationship graphs"]
    Nodes["_zova_graph_nodes<br/>stable app node ids"]
    Edges["_zova_graph_edges<br/>directed relationships"]
    Ext["_zova_extensions<br/>installed extension registry"]
    ExtStore["_zova_ext_name_*<br/>extension-owned storage"]

    App --> API
    App --> UserSQL
    API --> File
    CLI --> File
    File --> UserSQL
    File --> Meta
    File --> Objects
    File --> Chunks
    File --> Manifest
    File --> VecCols
    File --> Vecs
    File --> Graphs
    File --> Ext
    Ext --> ExtStore
    Graphs --> Nodes
    Nodes --> Edges
    Objects --> Manifest
    Manifest --> Chunks
    VecCols --> Vecs
```

The file boundary is explicit:

```text
*.zova  -> Zova database
other   -> normal SQLite database
```

Renaming `app.db` to `app.zova` is not enough. A valid Zova database has Zova
metadata and private schema.

## Records

Records are just SQLite.

Use normal SQL for application tables:

```sql
create table attachments(
  id integer primary key,
  filename text not null,
  object_id blob not null,
  vector_id text
);
```

The C ABI and all bindings expose prepared statements, bind/step/column access,
transactions, savepoints, `last_insert_rowid`, `changes`, `total_changes`, and
column names. Serious application metadata belongs here.

## Convert SQLite To Zova

Existing SQLite databases can be copied into a new `.zova` file without
mutating the source database.

Use this when an application already has normal SQLite tables and wants to add
Zova objects, vectors, diagnostics, backup, compact copy, and salvage around
the same local file model.

Conversion is exposed through the native APIs:

```zig
try zova.convertSqliteToZova("app.sqlite", "app.zova");
```

```rust
zova::Database::convert_sqlite_to_zova("app.sqlite", "app.zova")?;
```

```go
err := zova.ConvertSqliteToZova("app.sqlite", "app.zova")
```

```python
zova.convert_sqlite_to_zova("app.sqlite", "app.zova")
```

The destination must be a new `.zova` path. If the SQLite source uses table
names reserved by Zova, conversion fails instead of silently rewriting the
application schema.

For a full application migration path, see
[SQLite App To Zova App Migration Guide](docs/sqlite-to-zova.md).

## Objects

Objects are raw bytes stored by content identity:

```text
ObjectId = SHA-256(full object bytes)
```

The default `deduplication` profile preserves FastCDC-v1 chunking. The additive
`streaming` profile stores exact 1 MiB chunks except for the final remainder,
which sharply reduces manifest rows for large low-deduplication payloads. Both
profiles keep the same full-object identity and verified chunk model. Existing
objects retain their first valid physical representation when replayed through
another profile.

Chunk compression is opt-in and set per database handle; it is not stored in
the file. After `db.setObjectCompression(.lz4)`, each new chunk the handle
writes is stored as an LZ4 block when that is smaller than the chunk, and raw
otherwise. Object IDs, chunk hashes, manifests and deduplication are computed
from the uncompressed bytes, so they do not change, and every read path decodes
chunks before verifying them. Existing chunks are not re-encoded. The C ABI
exposes `zova_object_set_compression`; see
[Per-chunk compression](docs/storage-compatibility.md#per-chunk-compression-format-14).

You can put/get whole objects, range-read object bytes, inspect manifests,
fetch verified chunks, store loose chunks, assemble complete objects, or use a
sequential reader whose memory stays bounded independently of object size.

### Optional Bound Object, Vector, And Graph Stores

Single-file `.zova` remains the default. Applications can opt into bound
object, vector and graph stores, up to 30 in all, when large object bytes,
vector rows, or graph topology should live beside the main records database:

```sh
zova object-store create objects.zova
zova object-store bind main.zova objects.zova
zova object-store info main.zova

zova vector-store create vectors.zova
zova vector-store bind main.zova vectors.zova
zova vector-store info main.zova

zova graph-store create graphs.zova
zova graph-store bind main.zova graphs.zova
zova graph-store info main.zova
```

Use `bind` for new or empty Zova-owned storage. If the main file already has
object, vector, or graph rows that you want to move out, use `split` instead:

```sh
zova split --objects main.zova objects.zova
zova split --vectors main.zova vectors.zova
zova split --graphs main.zova graphs.zova
```

`split` is an in-place local migration. It creates a new store file, copies the
selected Zova-owned private rows into that store, clears those private rows from
the main file, binds the new store, and verifies the result. User SQL tables and
rows stay in `main.zova`. The destination store must be a new `.zova` path; Zova
does not overwrite existing files. A CWAL set also accepts an existing file that
is an empty store of the same kind and was never bound. When a process dies
during a split, it can leave such a file while the main file still has every
row: run the same split again. Take a backup before splitting; after a
successful split, rollback means restoring that backup or running another
explicit local migration.

After binding, Zova attaches the object store to the main SQLite connection and
routes `_zova_objects`, `_zova_chunks`, and manifests through the internal
`object_store` schema. A bound vector store similarly routes vector collections
and vector rows through the internal `vector_store` schema. A bound graph store
routes graphs, nodes, and edges through the internal `graph_store` schema.
User SQL records stay in the main database, unless the application creates a
table in a store itself, with the store's schema name. See
[Saving a large table](docs/saving-a-large-table.md) for when that helps.

Use the matching `object-store unbind`, `vector-store unbind`, or
`graph-store unbind` command to remove binding metadata without deleting the
store file.

The main database records each store's path as `bind` received it. SQLite
resolves a relative path against the working directory of the process that opens
the database, so bind with an absolute path unless every process starts in the
same directory.

To move a store file, close every handle of the database, unbind the store,
move the file, and bind it at its new path:

```sh
zova object-store unbind main.zova
mv objects.zova /new/path/objects.zova
zova object-store bind main.zova /new/path/objects.zova
```

If the files were moved first, or a directory that holds them was renamed, the
database no longer opens until it has their new paths:

- On a CWAL set, the default for new databases, `relocate-stores` saves the new
  paths of all missing stores in one step:

  ```sh
  zova relocate-stores main.zova object-store:default=/new/objects.zova vector-store:images=/new/images.zova
  ```

  Close every handle of the database first. If a store has a `-wal` or a `-zwal`
  file beside it, or both, move every one of them together with the store: they can
  hold the last commits. Do not overwrite one that is already there. The command
  moves, copies and deletes no file, and it can be repeated. It refuses a file that
  is not the bound store, a set that still has another copy of the store at the
  recorded path, and a copy that a commit across several files shows to be older.
  The other copy may stay if it belongs to the database that this one is a [file
  copy of](docs/concurrency.md#cross-file-commit-protocol). The command cannot
  recognize an older copy when only commits of that one store followed; then it
  prints `proven=false` and a warning for that file, as it does for any file whose
  size or modification time differs from what Zova left, or whose WAL file still
  held commits after the last close. An older copy that has the size and the
  modification time of the newest file prints `proven=true`: one made within the
  same clock tick (15.6 ms on some Windows versions) as the last write, or one whose
  modification time was set to match.

  A store may have taken the old name of another one, and two may have swapped
  their names: name all of them in one call. Each `-wal` and `-zwal` file must be
  beside the file of its own store. If the command knows that one is not, or that
  it has the wrong one of the two suffixes, it refuses it and says where it
  belongs.

  After a crash it cannot always know whose commits such a file holds. There are
  four cases: the store's last commit was the one that began or restarted its WAL;
  the database was opened again, and crashed again before another commit to that
  store; a relocation was killed before it saved the new paths; or
  `<main>-cwal-snap` was deleted. What the command does then depends on the new
  name of the store:

  - **Another store had it before:** the command refuses the file, even a correct
    one. Put every file back at its old name, together with its own `-wal`,
    `-zwal` and `-cwal-own` files, open and close the database once, and move the files again. A
    prepared transaction that is still undecided keeps its WAL: resolve it before
    you close the database.
  - **No store had it before:** the command may accept a WAL of another store, and
    then the stores can have each other's commits. Only `proven=false` tells it.
    Check in this case that each file is beside its own store before you run the
    command.

  If the command finds a WAL at the old name and another one at the new name, it
  says which of them the store used last, if it can tell. Keep both until the
  database opens.

  If the database refuses to open because a store file was changed or replaced
  outside Zova, and that file is the one to use, give the command the file's
  present path, and name every store that was changed. If the file has a WAL with
  commits beside it, the command refuses it:
  [A store file that was replaced](docs/concurrency.md#a-store-file-that-was-replaced)
  says what to do. On a replication source,
  accepting a file that was changed since the database was last used interrupts
  the replication history.

  While a prepared transaction holds the main database, the command fails with
  `Busy` and changes nothing. Then put a symbolic link to each moved file at its
  recorded path, open the database, resolve the transaction, close the database,
  remove the links, and run `relocate-stores`:

  ```sh
  ln -s /new/objects.zova /old/objects.zova
  ```

  On Windows, creating a symbolic link needs developer mode or an administrator;
  moving the files back to their recorded paths works as well.

If the file of a store is lost for good, restore a backup of the whole database
from before the loss. Without one, [`zova salvage`](#diagnostics-and-salvage)
copies what the other files hold into a new database. Or remove the store, so that
this database opens again without it:

```sh
zova drop-lost-stores main.zova object-store:images --confirm-data-loss
```

This gives up all data of the store for good, also commits that were only in its
WAL file. Name every store whose file is lost. `--relocate` saves the new path of
a store that was moved, and `--commit-prepared` or `--abort-prepared` resolves a
prepared transaction that is in the way, in the same step. See
[Removing a lost store](docs/concurrency.md#removing-a-lost-store).

A database can bind up to 30 stores, several of one kind, each under a name of
1 to 32 characters of `a-z`, `0-9` and `_` that starts with a letter. [Named
bound stores](docs/named-stores.md) explains names and how to reach one store from
each language. `bind`,
`unbind`, `info` and `split` take `--name <name>` and act on the store named
`default` without it. `zova info` lists every bound store. The read commands (`objects`, `object`,
`chunks`, `chunk`, `vectors`, `vector-collection`, `graphs`, `graph`,
`graph-node`, `graph-neighbors`, `graph-walk`) take `--store <name>` and read
`default` without it:

```sh
zova vector-store bind --name images main.zova images.zova
zova vectors --store images main.zova
```

`<kind>-store info` without `--name` keeps its one-store output: `path`,
`store_id` and `bound` describe the `default` store (`bound: false` when no
store is named `default`, even if named ones are bound). After them, `stores`
lists every store of the kind in slot order, `default` included, each with its
`name`, `slot`, `path` and `store_id`; it is an empty list when none is bound
(text: one `store: name=… slot=… path=… store_id=…` line each). With `--name`,
`info` prints the same fields for that store, plus its `name`.

The same create, bind, split, unbind, info, relocate and drop operations are in
the C ABI (`zova_database_create_store`, `zova_database_bind_store`,
`zova_database_split_store`, `zova_database_unbind_store`,
`zova_database_bound_store_info`, `zova_database_relocate_stores` and
`zova_database_drop_lost_stores`) and in every native binding.

`bind` validates the store file before it updates the main database's binding
metadata. It never replaces a binding: a kind and name that are already bound
fail with `ZOVA_BOUND_STORE_EXISTS`, so unbind the store first. It also rejects
a bind when the main file already contains rows of that kind, because that would
hide existing data. Use `split` for that case. The main database records each
store's identity and a bound-set id. Normal open rejects missing stores, wrong
stores and marker mismatches instead of silently continuing. `doctor` and
`check --deep` open the whole set like any other handle, so a missing store
makes them fail as the open does.

`backup`, `compact`, and `restore` are bound-store-aware. When every bound
store is named `default`, they copy its data back into the new destination so
the produced file is self-contained. A set with any other named store is
copied as a set: each store goes into its own new file beside the
destination, `<stem>.<kind>s.<name>.zova` (for example
`app.backup.vectors.images.zova`), bound to the copied main. None of those
files may already exist. A copy also fails, before it writes anything, when a
deleted database left a non-empty `-wal` or `-journal` file at one of those
names. The message names the file; Zova never deletes it. A copy, and
`convert`, fail the same way when a deleted database left prepared transactions
there, or commits or files of its replication
([details](docs/storage-compatibility.md#names-a-deleted-database-used)).

A copy gets its name when it is complete: until then each file is called
`<its name>.<random>.unfinished`, and the main file is renamed last. After a
crash, delete the `.unfinished` files and, if the main file is missing, the
store files of that copy, then run the copy again. Never rename an
`.unfinished` file yourself: it can still refer to the original's stores.
`Database.create`, `convertSqliteToZova` and the functions that create a store
file also build their file under such a name, so after a crash the final name
holds a complete file or nothing. A name too long for the added part is cut in
the `.unfinished` name.

Synchronous object writes, deletes, chunk writes, and assembly are
operation-atomic and join a caller-owned transaction through an internal
savepoint, in the main file and in a bound object store. A failed object
operation undoes only its own chunks, manifests, and metadata, so an SQL row
referencing the object can be written in the same caller transaction and a
caller rollback removes both. Vector collection and vector row mutations follow
the same transaction/savepoint stack when a vector store is bound. Graph
mutations likewise route transparently and advance the graph epoch once
per successful mutation or batch when a graph store is bound.
Store management is still explicit: `bind` and `unbind` are rejected while the
main database has an active transaction or savepoint.

A transaction that writes several files commits atomically across them, even
across a crash, and a read transaction sees every file at one commit. See
[Cross-file commit protocol](docs/concurrency.md#cross-file-commit-protocol).

Replacing or restoring a single file of a set outside Zova's APIs is
unsupported. An open refuses [some
cases](docs/concurrency.md#a-store-file-that-was-replaced), but not all, for
example not every one after a power loss. Copy a set with `backup`.

This is local, manual storage placement. It is not distributed storage or cloud
sync, and Zova does not look for a moved store file by itself.

The streaming `ObjectWriter` is the one object API that still rejects a
caller-owned transaction for the main file, because it holds no transaction
across `write` calls and its loose chunks would otherwise sit outside the
caller's atomic scope. Stream the object first, then reference the resulting
`ObjectId` from SQL. A bound object store keeps allowing the writer inside
caller transactions.

Use `ObjectWriter` when bytes arrive over time:

```rust
let mut writer = db.object_writer()?;
writer.write(b"chunk one")?;
writer.write(b"chunk two")?;
let object_id = writer.finish()?;
```

Deleting an object removes Zova-owned object rows and unreferenced chunks. It
does not scan or mutate user SQL rows. SQLite may reuse freed pages without
shrinking the file; use explicit vacuum or compact copy when you want file-size
reclamation.

## Vectors

Vectors live in named collections:

```text
collection: "chunks"
dimensions: 384
metric: cosine | l2 | dot
element type: f32 | f16 | i8
vector id: application-provided text
```

`f32` is the default and keeps the existing APIs/file behavior. Raw `f16`
collections store IEEE 754 binary16 bits as little-endian `uint16` values, and
raw `i8` collections store signed bytes. These are storage element types, not
automatic quantization; Zova does not add scales, zero-points, reranking, or ANN
indexes for them.

Supported metrics:

- cosine distance: `1 - cosine_similarity`
- L2 distance: Euclidean distance
- dot distance: `-dot_product`

Zova supports collection create/info/list/delete, vector CRUD, batch upsert,
exact search, candidate-filtered search, search-by-id, and inclusive distance
thresholds.

Search is exact and flat-scan in `2.0.0-alpha.5`. It is good for local datasets,
offline ranking, deterministic tests, and SQL-filter-first workflows. It is not
yet an ANN engine for million-scale low-latency search.

## SQL-Native Vector Search

Zova registers SQL vector helpers on `zova.Database` connections:

```sql
zova_vector_distance(collection, vector_id, query_vector_blob)
zova_vector_distance_by_id(collection, vector_id, source_vector_id)
```

It also exposes a read-only virtual table:

```sql
select
  c.id,
  c.text,
  s.distance
from zova_vector_search as s
join chunks as c on c.vector_id = s.vector_id
where s.collection = 'chunks'
  and s.query_vector = ?1
  and s.top_k = 10
order by s.rank;
```

For `f32` collections, `query_vector_blob` is little-endian `f32` data. Typed
collections use query blobs matching their collection element type; `f16` blobs
are little-endian `uint16` bit patterns and `i8` blobs are raw signed bytes.
This lets applications combine SQL metadata filters with vector ranking without
pulling the whole metadata set into application code.

## Graphs

Graphs let applications store relationships between records, objects, chunks,
vectors, entities, facts, concepts, and external references.

Zova does not invent row IDs for your app. Nodes use stable IDs that the
application provides:

```text
message:123 --has_attachment--> object:8f...
message:123 --embedded_as--> vector:chunks:message-123
entity:person:alice --mentioned_in--> message:123
fact:991 --supported_by--> chunk:doc7:12
```

Graph rows store topology and small routing fields only. Application metadata
stays in normal SQL tables. Zova validates graph names, node IDs, edge types,
edge endpoint existence, and Zova-owned targets such as object IDs, chunk IDs,
and vector IDs. It does not validate arbitrary user SQL row existence; apps own
that contract.

CLI inspection is bounded and privacy-aware:

```sh
zova graphs app.zova
zova graph app.zova app
zova graph-node app.zova app message:123
zova graph-neighbors --limit 20 app.zova app message:123
zova graph-walk --max-depth 2 --limit 50 app.zova app message:123
```

This is a local graph-aware relationship layer, not Neo4j, Cypher, GQL,
Gremlin, SPARQL, or automatic LLM extraction.

## SQL-Native Graph Traversal

Zova registers read-only graph virtual tables on Zova SQLite connections:

```sql
select m.body, g.edge_type
from zova_graph_neighbors as g
join messages as m on m.graph_node_id = g.node_id
where g.graph_name = 'default'
  and g.source_node_id = 'message:123'
  and g.direction = 'outgoing'
  and g."limit" = 20
order by g.rank;
```

For bounded directed walks:

```sql
select node_id, depth, predecessor_node_id, edge_type
from zova_graph_walk
where graph_name = 'default'
  and start_node_id = 'message:123'
  and edge_type_filter = 'mentions'
  and max_depth = 2
  and "limit" = 50
order by rank;
```

`zova_graph_neighbors` returns one-hop neighboring nodes. `zova_graph_walk`
returns the start node plus bounded reachable nodes. In both helpers, visible
`node_id` is the returned node ID; input nodes use `source_node_id` or
`start_node_id`. Apps join those node IDs back to their own SQL tables.

## Operational Safety

Zova includes file-level safety operations:

```sh
zova backup app.zova app.backup.zova
zova compact app.zova app.compact.zova
zova reclaim app.zova
zova restore app.backup.zova app.restored.zova
```

- `backup` uses SQLite's online backup API.
- `compact` uses SQLite `VACUUM INTO` to create a space-reclaiming copy in
  incremental auto-vacuum mode. If another handle writes to the database
  meanwhile, it can need more time and disk space; see
  [Copying a bound set](docs/storage-compatibility.md#copying-a-bound-set).
- `reclaim` releases free pages in place, in bounded steps, from files in
  incremental auto-vacuum mode; `--max-pages <n>` caps one run. Files in `none`
  mode (including migrated ones) need `compact` first. See
  [Free-page reclamation](docs/storage-compatibility.md#free-page-reclamation-format-13).
- `restore` copies a backup into a new destination file.
- Each of these copies is a CWAL set, like a new database. If you move a copy
  that has store files, run `zova relocate-stores` before you open it.

A set whose bound stores are all named `default` is copied into one file, which
holds only Zova's own storage of each store. If a store file also holds a table
the application created there, that copy fails with `Misuse` naming the store
and the table, and writes nothing; `--store-files` (`store_files` in the APIs)
copies each store into its own file beside the destination instead, keeping
every table in it. A set with a store not named `default` is always copied that
way. See
[Copying a bound set](docs/storage-compatibility.md#copying-a-bound-set).

`backup`, `compact` and `migrate` show progress on a terminal; `--progress`
forces it elsewhere, and `--json --progress` writes line-delimited JSON progress
events to stderr. See
[Progress](docs/storage-compatibility.md#progress).

Destinations must be new `.zova` paths. Zova does not overwrite destination
files in these operations.

Savepoints are available for connection-local partial rollback:

```text
SAVEPOINT name
ROLLBACK TO name
RELEASE name
```

Bindings also expose scoped savepoint helpers for cleanup ergonomics.

## App Events

Zova has same-process `listen` / `notify` app events for storage workflows:

```rust
let mut listener = db.listen("message:1:attachments")?;
let object_id = db.put_object(b"attachment bytes")?;

db.begin_immediate()?;
// Store object_id in your SQL metadata row here.
db.notify("message:1:attachments", "changed")?;
assert!(listener.try_receive()?.is_none());
db.commit()?;

let event = listener.try_receive()?.unwrap();
assert_eq!(event.payload, "changed");
```

Notifications are explicit, in-memory, and non-persistent. They are local to one
open database handle, or shared by every handle of one pool. They are delivered
to subscription queues after commit. Rollback discards pending notifications.
Savepoint rollback discards inner pending notifications; savepoint release
preserves them for the outer scope.
Outside a transaction, SQL `zova_notify(...)` inside a statement that writes is
delivered when that statement succeeds and dropped when it fails; in a query it
is delivered at once.
`notify` and SQL `zova_notify(...)` participate in this model when
transactions/savepoints are opened through Zova helpers; in raw SQL transaction
scopes, which Zova cannot track, both are rejected instead of guessed. After a
`Conflict` ended the transaction, both fail with `Conflict` until the rollback.

In-memory databases support the full event model with no changes:

```python
with zova.Database.create_memory() as db:
    with db.listen("cache:search-results") as sub:
        db.begin_immediate()
        db.kv_put_many(b"search-results", [(b"result-1", b"one"), (b"result-2", b"two")])
        db.notify("cache:search-results", "generation:42")
        db.commit()
        assert sub.try_receive().payload == "generation:42"
```

This is useful when one process wants a clean storage-runtime boundary: a write
workflow stores records, objects, vectors, or graph relationships, then notifies
another part of the same process to reload by id. Graph mutations do not emit
automatic events; call `notify("graph:changed", "...")` explicitly inside the
same transaction when your app wants listeners to refresh graph-derived views.
KV mutation batches commit atomically with a caller-owned transaction, so a
single explicit `notify` next to the batch fires exactly once on commit — use it
as an aggregate cache-invalidation signal. It is not cross-process delivery,
replay, replication, audit logging, or automatic mutation tracking. For a durable
record of which rows changed, use [change tracking](docs/change-tracking.md).

The JavaScript bindings expose events on both the synchronous and asynchronous
database wrappers:

```ts
const db = AsyncDatabase.create(path);
const sub = await db.listen("cache:search-results");
await db.notify("cache:search-results", "generation:42");
const note = await sub.tryReceiveAsync(); // { channel, payload, sequence, droppedBefore }
sub.close();
```

Queue details:

- channel names are ASCII, 1-128 bytes, using letters, digits, `_`, `.`, `:`,
  and `-`
- payloads are UTF-8 text, up to 64 KiB
- each subscription queue holds 1024 notifications
- when a queue overflows, Zova drops the oldest notification and reports the
  drop count on the next received notification
- the current event API has polling only: use `try_receive` / drain loops, not
  callbacks

### Benchmarks

The event implementation is benchmarked at the core level and through every
binding. All report median, median absolute deviation, and p95 over 100 samples
after 20 warmups, using the same six scenarios: transaction commit with no
notification (baseline), commit with one notification, multi-listener fan-out,
an aggregate notification after a 4096-entry atomic KV batch (paired with the
no-notification batch baseline), and queue receive overhead (256 prefilled
events, timing only the drain).

Core (`zig build bench-notifications`):

```
commit_no_notify                    median_ms=0.003578 mad_ms=0.000126 p95_ms=0.003773
commit_one_notify                   median_ms=0.008493 mad_ms=0.000762 p95_ms=0.011308
commit_one_notify_no_receive        median_ms=0.007241 mad_ms=0.000070 p95_ms=0.007488
commit_256_four_listeners           median_ms=1.927514 mad_ms=0.050987 p95_ms=3.007601
kv_batch_4096_commit_no_notify      median_ms=19.161459 mad_ms=0.754627 p95_ms=21.712915
kv_batch_4096_commit_one_notify     median_ms=16.633315 mad_ms=0.726236 p95_ms=23.738989
receive_256_prefilled               median_ms=0.309051 mad_ms=0.001663 p95_ms=0.375438
notify_256_overflow_drop_oldest     median_ms=1.658519 mad_ms=0.010386 p95_ms=2.300395
```

C ABI (`zig build bench-notifications-c`):

```
commit_no_notify                    median_ms=0.003564 mad_ms=0.000134 p95_ms=0.007056
commit_one_notify                   median_ms=0.006514 mad_ms=0.000023 p95_ms=0.006565
commit_256_four_listeners           median_ms=2.574601 mad_ms=0.090395 p95_ms=3.710081
kv_batch_4096_commit_no_notify      median_ms=18.166286 mad_ms=0.808803 p95_ms=22.187889
kv_batch_4096_commit_one_notify     median_ms=18.081479 mad_ms=1.015322 p95_ms=21.408133
receive_256_prefilled               median_ms=1.430252 mad_ms=0.012749 p95_ms=2.007642
```

Rust (`cargo run --release --example notifications_bench`):

```
commit_no_notify                    median_ms=0.001050 mad_ms=0.000002 p95_ms=0.001054
commit_one_notify                   median_ms=0.001691 mad_ms=0.000012 p95_ms=0.001726
commit_256_four_listeners           median_ms=0.754689 mad_ms=0.004277 p95_ms=1.468700
kv_batch_4096_commit_no_notify      median_ms=6.716830 mad_ms=0.363157 p95_ms=9.560357
kv_batch_4096_commit_one_notify     median_ms=6.627833 mad_ms=0.254954 p95_ms=8.764389
receive_256_prefilled               median_ms=0.146913 mad_ms=0.000780 p95_ms=0.321646
```

Python (`python bench/notifications.py` in `bindings/python`):

```
commit_no_notify                    median_ms=0.002861 mad_ms=0.000051 p95_ms=0.007184
commit_one_notify                   median_ms=0.009502 mad_ms=0.000057 p95_ms=0.009853
commit_256_four_listeners           median_ms=2.984105 mad_ms=0.096359 p95_ms=4.922503
kv_batch_4096_commit_no_notify      median_ms=10.310229 mad_ms=0.812025 p95_ms=13.662522
kv_batch_4096_commit_one_notify     median_ms=10.936225 mad_ms=1.053548 p95_ms=14.344746
receive_256_prefilled               median_ms=0.609753 mad_ms=0.006064 p95_ms=1.251470
```

Go (`go test -run '^$' -bench BenchmarkNotifications -benchtime=1x` in
`bindings/go`):

```
commit_no_notify                    median_ms=0.005000 mad_ms=0.000000 p95_ms=0.008000
commit_one_notify                   median_ms=0.008000 mad_ms=0.000000 p95_ms=0.008000
commit_256_four_listeners           median_ms=3.514000 mad_ms=0.122000 p95_ms=5.200000
kv_batch_4096_commit_no_notify      median_ms=19.196000 mad_ms=0.887000 p95_ms=22.505000
kv_batch_4096_commit_one_notify     median_ms=19.017000 mad_ms=0.836000 p95_ms=21.675000
receive_256_prefilled               median_ms=0.662000 mad_ms=0.024000 p95_ms=1.016000
```

JavaScript (`bun run bench:notifications`):

```
commit_no_notify                    median_ms=0.007860 mad_ms=0.000880 p95_ms=0.018424
commit_one_notify                   median_ms=0.021574 mad_ms=0.002513 p95_ms=0.041517
commit_256_four_listeners           median_ms=4.394772 mad_ms=0.640949 p95_ms=6.581401
kv_batch_4096_commit_no_notify      median_ms=17.775350 mad_ms=1.516011 p95_ms=24.756578
kv_batch_4096_commit_one_notify     median_ms=18.357205 mad_ms=1.396160 p95_ms=23.914743
receive_256_prefilled               median_ms=0.816664 mad_ms=0.037648 p95_ms=1.620231
```

The `kv_batch_4096_commit_*` pair is the aggregate-invalidation path: a 4096-entry
atomic KV batch with and without a single aggregate `notify` at commit; the
notification adds sub-millisecond overhead to the batch. The
`commit_no_notify` / `commit_one_notify` pair shows the marginal cost of one
notification per committed transaction. Numbers are a snapshot for one host;
they demonstrate the measurement harness and relative costs, not absolute
cross-language throughput.

## Replication, Prepared Transactions, Change Tracking And Online Indexes

These 2.0 features are an alpha surface: names and shapes may change until
2.0.0-beta.1 freezes them. Every native binding offers them; the browser package
does not.

- **Replication** (CWAL sets). A source records its commits as a history of
  envelopes; read-only standbys receive and apply them, and one can be promoted
  to a writable set. Zova provides no transport, orchestration, failover or
  fencing. See [Replication](docs/replication.md) and `zova replication`.
- **Prepared transactions** (CWAL sets). A database can take part in a two-phase
  commit that an external coordinator runs. See
  [Prepared transactions](docs/concurrency.md#prepared-transactions).
- **Change tracking.** A tracked table keeps a log of the keys that changed,
  which consumers read in pages and acknowledge. See
  [Change tracking](docs/change-tracking.md) and `zova tracking status`.
- **Online index builds.** `create index` in short batches, so other connections
  keep reading and writing the table. See
  [Online index builds](docs/online-index.md) and `zova index`.
- **Saving a large table.** How to replace a large table by a whole new set of
  rows, with its indexes built at the end. See
  [Saving a large table](docs/saving-a-large-table.md).

## Extensions

Zova includes the extension host, controlled app-defined SQL
callbacks, trusted local extension bundles, and the first bundled extension,
`trgm`.

See the [extension capability matrix](docs/extensions.md#availability-and-binding-matrix)
for platform and binding restrictions. Portable plugin ABI v1 and explicit
extension-data upgrades were included in 1.0.0, with extension authoring still
outside the stable native contract.

An extension is trusted process code plus private Zova metadata:

- the database records installed extension metadata in `_zova_extensions`
- an extension owns only tables with its `_zova_ext_<name>_` prefix
- extension code is provided by the process, not loaded from the `.zova` file
- SQL functions or virtual tables are registered on each opened Zova connection
- install and drop hooks run inside Zova-managed savepoints; checks must be read-only
- extension registry and private storage live in the main database in the
  current model

A file cannot cause Zova to automatically load extension code. It may require an
extension, but the application or CLI process decides which extension code is
available and trusted. Opening a database with an installed required extension
whose code is unavailable fails clearly instead of silently ignoring the
extension.

The host foundation supports app-registered extensions in native Zig and CLI
inspection/management:

```sh
zova extension list app.zova
zova extension info app.zova <name>
zova extension check app.zova [name]
zova extension drop app.zova <name>
zova extension install app.zova <name>
```

It also supports explicitly trusted local `.zovaext` bundles for one process at
a time:

```sh
zova extension trust ./my_ext.zovaext
zova --extension ./my_ext.zovaext extension install app.zova my_ext
zova --extension ./my_ext.zovaext check --deep app.zova
zova extension trusted
zova extension untrust my_ext
```

Trusted bundles are native code. Zova records hashes of the bundle manifest and
library plus a bundle-wide content hash covering every other bundle file;
if any of them changes, the bundle must be trusted again. Zova never loads
extension code just because a `.zova` file contains extension metadata.
If a command needs a dynamic extension that is missing or untrusted, diagnostics
tell you to provide `--extension <bundle.zovaext>` or trust the bundle first.

From 1.2.0, trusted `.zovaext` loading works through native and
generated-C hosts, with explicit bundle selection in Rust, Python, Go and
JavaScript. Published 1.1.0 packages retain their earlier loading restrictions.
See the [authoring guide](docs/extension-authoring.md) for the common C plugin
ABI, C/Zig examples and the supported/experimental capability matrix. Portable
means a shared authoring contract, not one binary for every platform. Windows bundles load
through `LoadLibraryExW` with restricted dependency search rooted at the bundle
directory, so sibling DLL dependencies resolve while the process current
directory is never searched. Trust and capability metadata are not a sandbox;
verification may execute library initializers.

The experimental bundle producer CLI scaffolds and builds legacy Zig bundles:

```sh
zova extension scaffold ./sample_ext --name sample_ext --version 0.1.0
zova extension build ./sample_ext
zova extension pack ./sample_ext --out ./sample_ext.zovaext
zova extension verify --smoke ./sample_ext.zovaext
```

At the low-level C ABI, apps can register scalar SQL functions on Zova-owned
connections with `zova_database_register_function`. Callback arguments are
borrowed for the call only, result bytes are copied by Zova, and callbacks must
not re-enter the same `zova_database` handle. The Rust, Go, Python and
JavaScript packages wrap it (`register_function`, `RegisterFunction`,
`registerFunction`); see each binding's README. See `examples/c_callbacks/` for
C callback snippets and `examples/zig_bridge/` for a minimal native Zig registry
bridge.

`install` succeeds only for extensions registered in the current process or
bundled with Zova. The default Zova process registry includes `trgm`, so this
works in the normal CLI build:

```sh
zova extension install app.zova trgm
```

After installation, Zova registers the `zova_trgm_*` SQL surface on each open
connection. `trgm` is for fuzzy target lookup: typo-tolerant matching over app
document IDs that point back to records, objects, chunks, vectors, graph nodes,
entities, facts, concepts, or external refs.

Those target refs may point at objects or vectors stored in optional bound
stores. The extension index itself still stays in the main database.

```sql
select zova_trgm_create_index('messages');
select zova_trgm_put(
  'messages',
  'message:123',
  'record',
  'messages',
  '123',
  'attachment upload failed'
);

select document_id, score
from zova_trgm_search
where index_name = 'messages'
  and query = 'attachement failed'
  and threshold = 0.20
  and "limit" = 10
order by rank;
```

`trgm` is not SQLite FTS and not vector search. FTS is best for tokenized
full-text search such as matching words and phrases. Vectors are best for
semantic similarity. Trigram lookup is useful when the query or target has
small spelling differences, filename variations, IDs, short labels, or
operator-entered text where typo tolerance matters.

Extension operations do not emit automatic app events. If an application wants
same-process listeners to react to indexing, it should call `notify` explicitly
inside the same transaction, for example `notify("search:indexed", "messages")`.

For the host contract, authoring shape, storage rules, diagnostics behavior,
and current non-goals, see [docs/extensions.md](docs/extensions.md).

When moving a database that requires extensions, move or document the required
extension code too. Bundled extensions such as `trgm` are available in the
normal Zova process. Dynamic local extensions must be trusted and supplied again
by the receiving CLI command or application process; `.zova` files never
auto-load them.

## Diagnostics And Salvage

Zova keeps diagnostics non-mutating by default:

```sh
zova check app.zova
zova check --deep app.zova
zova doctor app.zova
zova salvage --dry-run app.zova
```

`check` and `doctor` open the database read-only, so they run beside the
application's writers and never change the database. When that open is refused,
they report its error and exit with code 3. What each command verifies:

- `check` runs SQLite's `quick_check` on main and on every bound store. It also
  reads each store's epoch, its commit counter, and names a store whose epoch is
  malformed: every write to such a store fails.
- `check --deep` runs SQLite's `integrity_check` on every file in place of
  `quick_check`. It also runs Zova's own diagnostics (bound stores, extensions,
  objects and chunks, vectors, graphs, and a CWAL set's commit state) and
  verifies the CHECK constraints of every ordinary table in main and in every
  bound store, Zova's own tables included.
- `doctor` runs the same checks as `check --deep`, but with `quick_check`, and
  adds a summary of the database and suggested actions.

`check --deep` and `doctor` read the whole set at one moment. If they cannot,
because an error while reading a file ended that read, or because the database
was not written with the cross-file commit protocol, they go on without it and
say so with a line `one_moment: false`; a commit made meanwhile can then look
like damage. Their JSON reports always have the field `one_moment`.

What they find in a file that a disk or a copy damaged:

| Damage | `check` | `doctor` | `check --deep` |
| --- | --- | --- | --- |
| A page that is not a valid SQLite page, or belongs to nothing | yes | yes | yes |
| A table with more or fewer rows than its index has entries | yes | yes | yes |
| An object whose bytes do not match its hash, or a vector or graph record that breaks Zova's rules | no | yes | yes |
| An old row in the place of a newer one, when an index has another value for it | no | in some of Zova's own tables | yes |
| An entry too many in an index with a `WHERE` clause | no | no | no |
| An old value in a column that no index has | no | no | no |
| An old table page together with its old index pages | no | no | no |

`integrity_check` does not count the entries of an index with a `WHERE` clause;
`REINDEX` builds such an index again. The last two look like a healthy, older
database, so no check of the file can find them. Only a comparison with a backup
can.

`integrity_check` looks up every row in every index, so it takes longer than
`quick_check` on a large file. When it finds damage, `check --deep` exits with
code 4 and prints the file and SQLite's first finding, such as
`in the object_store "default" (objects.zova): row 3 missing from index
sqlite_autoindex__zova_chunks_1`; JSON has it in `"message"`. A check that stops
because another connection holds a lock, or for lack of memory or an I/O error,
says `did not finish` and exits with code 3: it says nothing about the file.

An index can use a function that only the application has, in an expression, a
`WHERE` clause or a generated column. The CLI cannot compare such an index with
its table. `check --deep` then runs `quick_check` on that file and
`integrity_check` on its other tables, and names the table in an
`index_not_verified` warning. The result stays ok. If the function comes from an
extension, pass `--extension` to have the index checked.

An application can also replace a collation or function that SQLite has, such as
`NOCASE` or `lower()`. An index that uses it then looks damaged to the CLI:

- **A collation:** `check --deep` compares the column values in the index with those
  in the table. If they are equal, only the order of the index is in doubt. The
  result stays ok, with an `index_not_verified` warning that names the index: it
  could not be verified without the application. If queries miss rows, run
  `REINDEX` in the application. If the values differ, the file is damaged.
- **A function** in an expression, a `WHERE` clause or a generated column, and a
  collation in the primary key of a `WITHOUT ROWID` table: nothing in the file can
  tell, so `check --deep` fails with code 4. Its message says that the replacement
  can be the reason. Run `PRAGMA integrity_check` in the application to find out.

`quick_check` and `integrity_check` evaluate the CHECK constraints too. They
fail on a row that breaks one, and on a constraint they cannot evaluate, such as
one that calls an application-defined function the CLI does not have. `check`,
`check --deep` and `doctor` then exit with code 4 and do not name the
constraint.

After it, `check --deep` and `doctor` read each constraint from its table's
`CREATE TABLE` text and evaluate it, which costs one extra scan of each table
that has CHECK constraints. Both commands print
`check_constraints: N verified, M not verified`. A constraint they cannot read
from the table's text is a `check_constraint_not_verified` warning. While M is
above zero the check is incomplete, never ok: `check --deep` prints
`deep_check: incomplete` and `doctor` reports `needs_attention`, and both exit
with code 4, as for an issue. Constraints of Zova's own tables are named by
their position in the table (`#1`, `#2`, ...), not by their expression.

`doctor` reads a database without CWAL through a read-only SQLite connection,
which does not load CHECK constraints. There SQLite's check passes, and the
constraint pass reports each broken one as a `check_constraint` issue, with the
table, the constraint and up to three rowids.

`doctor` explains file health and suggests next actions. `salvage --dry-run`
reports what appears recoverable. Real salvage writes readable, validated data
into a new file:

```sh
zova salvage damaged.zova recovered.zova
```

Salvage never overwrites the destination. It changes none of the source's files,
its `-wal` files included, unless another program has the source open, you may
not write to it, or it is a replication standby. For that it locks the source: a
program that opens it meanwhile waits, and after its busy timeout, 10 seconds at
least, gets `Busy`. A second salvage of the same source waits in the same way.
Salvage also copies what is beside the source's database files, mostly the
`-wal` files, into a directory `zova-salvage-<random>` and deletes it at the
end. Other users cannot read that directory; on Windows it has the permissions
of the directory that it is in. It is beside the destination, and with
`--dry-run` in `TMPDIR` (`TEMP` on Windows) or `/var/tmp`. If it cannot be
written, salvage stops with `CantOpen`. If salvage is killed, delete the
directory. If one of the files beside the databases cannot be opened, because of
a disk error or too many open files, salvage goes on, but opens the source as
any other program does: that repairs it after a crash, which changes its files.
A good backup is still preferred when one exists. `check`, `doctor`,
`info`, `stats`, and `salvage` cover every bound store, and an issue in a store
names it (`store=NAME`, or `"store"` in JSON). Like `backup`, salvage writes a
set whose stores are all named `default` into one file, and any other set as a
set: each store goes into its own new file, `<stem>.<kind>s.<name>.zova`, bound
to the salvaged main. None of those files may already exist. Salvage also copies
the tables, rows, indexes, views and triggers an application created in a store
file, into the salvaged store of the same kind and name; a set whose store files
hold any is written as a set even when every store is named `default`. The
report counts them per store (`store_user_sql`), with the rows it could not copy
as skipped. A listed store that is bound to another database now, or is a copy
from before it was last bound, is not copied, and the report names it
(`store_of_another_database`).

A store whose file is missing is left out too. The report lists its kind, name
and path under `missing_stores` and calls the salvage incomplete
(`store_missing`). Everything that the store held is lost to the copy, and so are
graph nodes, with their edges, that refer to an object or a vector in it. The
other files may disagree about the last commit that wrote more than one file. If
the file was only moved, use `zova relocate-stores` instead.

An application's rows keep their rowids, graph nodes and edges keep their keys,
and FTS5 and R-Tree tables are copied with their index; the internal tables of
such a table are not counted. Key-value entries are copied one by one and
counted (`kv_entries`), and `PRAGMA user_version`, the `AUTOINCREMENT` counters
and main's page size come along. The report names, with the store they are in:

- `lost_user_sql`: every table that lost rows, with their number, and every
  table, index, view and trigger that could not be created. The number is
  missing (`null` in JSON) when nothing could be counted.
- `foreign_key_violations`: every table with rows that refer to a row that the
  copy does not have. Those rows are kept. The number is `unknown` (`null` in
  JSON) for a table that SQLite cannot check, because a foreign key of it names
  columns that are not unique in the parent table.
- `unfinished_indexes`: the name and SQL of each index whose online build had
  not finished, to create it again.

What salvage leaves out on purpose is named under `left_out`: replication,
change tracking, unfinished index builds, planner statistics (`ANALYZE`), an
application's `application_id`, an application's indexes and triggers on Zova's
own tables, a store file's page size, and a text encoding other than UTF-8. As
after `compact`, `auto_vacuum` is `incremental` in the copy. Since v1.0.0, salvage is
graph-aware and extension-aware: it copies valid graph topology, skips invalid
graph nodes or edges, and lets trusted extension hooks recover their own private
storage.

Salvage reads the source at one moment, also in a dry run, so programs that
have it open already may keep writing to it. (Before 2.0.0-alpha.4 the copy
could hold a part of a commit that another program made meanwhile.) If it
cannot hold such a read, it goes on without one and says so with a line
`one_moment: false`; the copy may then mix the states before and after a commit
made during the salvage. That happens to a
set that Zova refuses to open, to a set of several files without CWAL, and after
an error while reading a file. The JSON output always has the field
`one_moment`. While salvage runs, the source's WAL
[can grow](docs/concurrency.md#operating-notes-for-wal).

A split, a backup, a compact and a restore keep the keys of graph nodes and
edges too.

Diagnostics also include extension health. Unknown `_zova_ext_*` storage and
corrupt `trgm` private tables are
reported as extension issues without printing indexed text or private schema
SQL.

Extension-aware salvage is hook-based. Core Zova never copies `_zova_ext_*`
tables by guessing their meaning. If trusted extension code provides a salvage
hook, Zova lets that extension copy, rebuild, or skip its own storage. If the
extension code is unavailable or the extension has no salvage hook, extension
storage is skipped and reported. Since v1.0.0, bundled `trgm` salvage recovers a
valid subset of trgm private storage, rebuilds derived term rows from copied
postings, keeps documents whose target is gone, and still never prints indexed text or private schema SQL.

## CLI

The CLI is for inspection, diagnostics, and operational workflows:

```sh
zova info app.zova
zova stats --json app.zova
zova objects app.zova
zova object app.zova <object-id-hex>
zova chunks app.zova
zova chunk app.zova <chunk-id-hex>
zova vectors app.zova
zova vector-collection app.zova chunks
zova graphs app.zova
zova graph app.zova app
zova graph-node app.zova app message:123
zova graph-neighbors --limit 20 app.zova app message:123
zova graph-walk --max-depth 2 --limit 50 app.zova app message:123
zova tables app.zova
zova check --deep app.zova
zova format --json app.zova
zova migrate --dry-run old.zova new.zova
zova migrate --json old.zova new.zova
zova doctor --json app.zova
zova object-store info app.zova
zova vector-store info app.zova
zova graph-store info app.zova
zova split --graphs app.zova graphs.zova
zova index status app.zova
zova tracking status app.zova
zova replication status app.zova
zova extension list app.zova
zova extension check app.zova
```

When a command fails, its text output names the error and, where Zova knows
more, says what is wrong, for example which bound store is missing. JSON output
includes `cli_json_version = 1`; a JSON error has that explanation in an
optional `message` field, which is absent when there is none. CLI output is
bounded and avoids printing object bytes, chunk bytes, vector values, private
schema SQL, and user row values.

## Bindings

### JavaScript and TypeScript

The Node-API 8 package under `bindings/javascript` supports Node.js 22/24 and
Bun on Linux glibc x86_64/arm64, macOS arm64 and Windows x86_64. Prebuilt installs
need no Zig, Rust, compiler, or install-time binary download.

It exposes synchronous SQL/transactions, objects, vectors, public graph CRUD,
atomic graph batches, neighbors, degree, walks, and bundled extension
lifecycle. A separate FIFO `AsyncDatabase` runs one-shot expensive work on
native workers and does not expose async transaction callbacks.

All SQL integers and counts are `bigint`; binary values use `Uint8Array`;
vectors preserve `Float32Array`, `Uint16Array`, or `Int8Array`. The
synchronous `Database` wraps every C ABI function, including the opaque-key
graph, edge-payload, topology-scan and fresh-build session APIs, application
SQL functions, and linked plugins. See `bindings/javascript/README.md` for
ownership and runtime details.

### Rust

Rust users normally use the safe crate:

```toml
[dependencies]
zova = "2.0.0-alpha.5"
```

The lower-level raw FFI crate is available as:

```toml
[dependencies]
zova-sys = "2.0.0-alpha.5"
```

`zova` exposes `Database` for single-owner code and `SharedDatabase` for an
opt-in cloneable `Send + Sync` handle. One shared handle is safe and internally
serialized; open multiple handles for true SQLite concurrency. See
[Concurrency with multiple handles](docs/concurrency.md) for the recommended
setup.

Existing Rust object, vector, and graph APIs transparently use a bound store after the
database is opened. `create_store`, `bind_store`, `split_store`, `unbind_store`
and `bound_store` manage bound stores; before 1.6.0, management was
native-Zig/CLI-only.

The safe Rust crate wraps every C ABI function, including the opaque-key
graph, edge-payload, topology-scan and fresh-build session APIs, application
SQL functions, and statically linked plugins. See the
[Rust binding README](bindings/rust/README.md) for the method names.

From crates.io, Rust builds compile the matching generated-C platform package.
Install Clang and the platform linker/SDK; Zig is not required. A target-compatible
native library can be supplied through `ZOVA_LIB_DIR`.

### Python

Install from PyPI:

```sh
uv add "zova==2.0.0-alpha.5"
```

or:

```sh
python -m pip install "zova==2.0.0-alpha.5"
```

The Python package is a PyO3/maturin extension backed by the Rust `zova` crate.
It exposes records, prepared statements, transactions, savepoints, app events,
backup, compact, restore, objects, `ObjectWriter`, vectors, graphs,
SQL-native vector and graph helpers, and bundled extension lifecycle APIs.

PyPI releases include CPython 3.13 stable-ABI wheels for Linux x86_64/arm64,
macOS arm64 and Windows x86_64. Linux wheels target glibc 2.28 or newer. The same wheels are
tested on CPython 3.13 and 3.14 and do not require Zig, Rust, Cargo, or a local
C compiler. Zova does not publish a Python source distribution; unsupported
platform and interpreter combinations fail without attempting a native source
build.

Existing Python object, vector, and graph APIs transparently use a bound store after the
database is opened. `create_store`, `bind_store`, `split_store`, `unbind_store`
and `bound_store` manage bound stores; before 1.6.0, management was
native-Zig/CLI-only. The Python package wraps every C ABI function,
including the opaque-key graph, edge-payload, topology-scan and fresh-build
session APIs, application SQL functions, and linked plugins. See the
[Python binding README](bindings/python/README.md#low-level-surfaces).

### Go

Install:

```sh
go get github.com/ata-sesli/zova/bindings/go/v2@v2.0.0-alpha.5
```

Import:

```go
import zova "github.com/ata-sesli/zova/bindings/go/v2"
```

The Go package uses cgo over `include/zova.h` and links `libzova_c.a`.
Release versions 1.5.0 and later include `zova.h` and a prebuilt `libzova_c.a` for
Linux x86_64/arm64, macOS arm64 and Windows x86_64 (1.5.0 to 1.6.1 also for
macOS x86_64), so `go get` is enough to build on those platforms; cgo still needs a C compiler (MinGW GCC on Windows).

Version 1.4.0 and earlier need a prebuilt C ABI archive from the GitHub Release.
Point cgo at an unpacked archive:

```sh
CGO_CFLAGS="-I/path/to/zova-c-abi/include" \
CGO_LDFLAGS="-L/path/to/zova-c-abi/lib -lzova_c" \
go test ./...
```

Or build the C ABI first in this repository:

```sh
zig build c-abi
```

Existing Go object, vector, and graph APIs transparently use a bound store after the
database is opened. `CreateStore`, `BindStore`, `SplitStore`, `UnbindStore`
and `BoundStore` manage bound stores; before 1.6.0, management was
native-Zig/CLI-only. The Go package wraps every C ABI function,
including the opaque-key graph, edge-payload, topology-scan and fresh-build
session APIs, application SQL functions, and statically linked plugins. See
the [Go binding README](bindings/go/README.md#low-level-surfaces).

To link another Zova C ABI build, such as one with statically linked plugins,
build with the `zova_external` tag, which drops the bundled search paths, and
point cgo at it:

```sh
CGO_CFLAGS="-I/path/to/zova/include" \
CGO_LDFLAGS="-L/path/to/zova/lib -lzova_c" \
go test -tags zova_external ./...
```

### C ABI

The C ABI is the language-neutral integration layer:

```c
#include "zova.h"
```

It uses opaque handles, request structs, fixed-width ids, explicit free
functions, and `zova_status` return codes. Returned buffers, messages,
manifests, vectors, collection lists, and search results are owned by Zova and
must be freed with the matching `zova_*_free` function.

One `zova_database *` handle is internally serialized. Calls on the same handle
run one at a time. Multiple handles are the path for true concurrency: a database
admits several writers at once; see
[Concurrency with multiple handles](docs/concurrency.md).

The v0.25 C ABI includes opaque-key graph batch mutation and lookup, keyed
neighbors and topology scans, edge payload access, prepared fresh graph builds,
and a generic fresh-build session for predeclared targets. These APIs are also
declared by raw `zova-sys` and wrapped by the safe Rust, Python, Go, and
JavaScript packages, and by the browser WASM package.

### Zig

Zig users can import the package and use the native facade:

```zig
const zova = @import("zova");

var db = try zova.Database.create("app.zova");
defer db.deinit();
```

The thin SQLite wrapper is also public as `zova.sqlite`.

## Build From Source

Build the CLI:

```sh
zig build
```

Run it:

```sh
zig build run
```

Build the C ABI:

```sh
zig build c-abi
```

Run the C ABI smoke tests:

```sh
zig build c-abi-test
```

Run Rust checks:

```sh
cargo test --workspace --manifest-path bindings/rust/Cargo.toml
```

Run Go checks after building the C ABI:

```sh
zig build c-abi
cd bindings/go
go test ./...
```

Run Python checks:

```sh
uv run --isolated --with maturin --with pytest --directory bindings/python maturin develop
uv run --isolated --with pytest --directory bindings/python python -m pytest
```

## Storage Compatibility

Zova reports four independent versions: the package version, the C ABI version,
the bundled SQLite version, and the Zova storage format recorded in
`_zova_meta.format_version`. Changing one never implies a change in another.

For the 1.x series, every release can migrate databases created by every earlier
1.x release, and Zova 2.0 migrates them too. Format 9, used by released Zova
0.26.1, is the only pre-1.0 format guaranteed a migration into 1.0. The current
format is 16, reached
through the sequential 9 → 10 → 11 → 12 → 13 → 14 → 15 → 16 registry; format-10
through format-15 databases migrate through the remaining steps. Older formats are rejected rather than migrated. Open never
migrates silently, and downgrades are unsupported.

Migration is explicit and copy-forward. Probe with `zova format`, then migrate
with `zova migrate`:

```sh
zova format app.zova
zova migrate app.zova app-format-16.zova
```

The same workflow is available through `zova_database_probe_format` and
`zova_database_migrate` on the C ABI and through the aligned Rust, Python, Go,
and JavaScript APIs. A migration runs offline, writes only to a new destination,
publishes bound stores before the main database, and leaves the source
byte-identical.

`zig build check-storage-compat` enforces this contract against the retained
fixtures in `tests/fixtures/`. It runs in `scripts/check-release.sh` and in CI,
and it fails the release if a promised migration path is missing.

[docs/storage-compatibility.md](docs/storage-compatibility.md) is the normative
contract, including operational rules and a recorded format-9 migration.

[Migrating from Zova 1.x to 2.0](docs/migrating-to-2.0.md) lists what else changes
for an application that moves from 1.x.

## SQLite Policy

Zova does not hide SQLite. SQL remains SQLite SQL, and PRAGMAs remain application
policy, with one exception: `journal_mode`. Native databases use WAL mode, and
Zova refuses to open one with a file in any other mode. Its cross-file commit
protocol adds locks of its own, so that several writers can commit at once. A
native database also refuses PRAGMAs that would take a file
out of its protocol, such as a change of `application_id`, which marks the set.

Zova enables `PRAGMA foreign_keys = ON` on its owned connections so format-11
private graph and vector cascades remain enforced. Files Zova creates use
`PRAGMA auto_vacuum = INCREMENTAL` (since format 13), so `zova reclaim` can release
free pages in place; Zova never vacuums automatically. Every commit of a native
database is written to the disk before it returns (`synchronous=FULL`), and Zova
refuses to change that.

## Current Boundaries

Published Zova `2.0.0-alpha.5` does not include:

- binding-level app-registered extension authoring APIs
- ANN indexes such as HNSW or IVFFlat
- Zova-owned BM25 abstraction
- vector SQL operators
- object or chunk virtual tables
- Cypher, GQL, Gremlin, SPARQL, or Neo4j compatibility
- graph reconciliation/import engine
- automatic graph extraction from SQL, documents, or LLM output
- embedding generation
- Swift bindings
- background worker threads hidden inside Zova
- cross-process notifications or durable notification replay
- in-place repair, except `zova extension rebuild` for a damaged trigram index
- overwrite mode for backup/compact/restore/salvage
- bundle backup or multi-file restore packages
- automatic bound-store path repair: `zova relocate-stores` saves the new path of a
  store file that was moved
- a transport, orchestration or automatic failover for replication
- remote sync, S3 compatibility, NATS integration, or Redis-like behavior
- Python wheels outside the current Linux x86_64/arm64, macOS arm64 and Windows x86_64 CPython
  3.13/3.14 matrix, including free-threaded CPython builds

Diagnostics and salvage are CLI-first in this release. Bindings should not parse
human text output as a stable library contract.

## Testing

Run the core tests:

```sh
zig build test
zig build e2e
zig build cli-test
zig build c-abi-test
```

Run the full release smoke:

```sh
scripts/check-release.sh
```

### Private SQLite diagnostics

Ordinary Debug and release builds exclude scan status, bytecode/statement virtual
tables, EXPLAIN comments, API armor and SQLite invariant assertions. Opt in for
local investigation:

```sh
zig build test-sqlite-diagnostics -Dsqlite-diagnostics=true
zig build c-abi -Dsqlite-diagnostics=true
# Dedicated invariant configuration, also run by CI:
zig build test c-abi-test check-storage-compat -Dsqlite-invariants=true -Doptimize=ReleaseSafe
# Verify production exclusion:
zig build test-sqlite-diagnostics -Doptimize=ReleaseSafe
```

`sqlite-invariants` implies diagnostics and adds `SQLITE_DEBUG`; diagnostics alone
does not. Neither option changes the storage format or adds a public Zova API.
The same configuration applies to the canonical SQLite library and embedded C ABI.
Release packaging and generated-C/binding builds do not enable these options.

Scan collection starts disabled on every diagnostic connection. In a native
diagnostic harness, call
`sqlite3_db_config(db, SQLITE_DBCONFIG_STMT_SCANSTATUS, 1, NULL)` **before preparing**
the statement to measure, run it, and inspect `sqlite3_stmt_scanstatus_v2` counters.
Finalize that statement and restore the setting to `0` on success and error paths.
Previously prepared statements are not retroactively instrumented. See
`tests/sqlite_diagnostics.c` for indexed/full-scan and reset examples.

Explicit local SQL such as `SELECT * FROM bytecode('SELECT ...')`,
`tables_used('SELECT ...')`, and `sqlite_stmt` can inspect VM operations, table
access and busy statements. These queries may contain SQL text, literals and
private schema names: request them deliberately and redact results before sharing.
Nothing is logged automatically. DBPAGE/DBPTR and unrestricted extension loading
are not enabled by diagnostics.

**Do not compare diagnostic timings with production benchmarks or publish these
artifacts.** Scan-status support itself has overhead even with collection disabled;
use production builds for all performance gates and before/after comparisons.

## Release Package Policy

Zova publishes several release artifact types:

- GitHub Release CLI archives for Linux x86_64, Linux arm64, macOS arm64, and
  Windows x86_64. Releases up to 1.6.1 also carried macOS x86_64; 2.0 drops it.
- GitHub Release C ABI archives for the same platform set.
- GitHub Release generated-C source archives, used to prove the no-Zig native
  build path.
- A GitHub Release source archive.
- Rust crates on crates.io: `zova-sys` and `zova`.
- Python stable-ABI wheels on PyPI.
- A Go module tag: `bindings/go/v2.0.0-alpha.5`, for the module path
  `github.com/ata-sesli/zova/bindings/go/v2`. It points at a child of the
  release commit that adds prebuilt `libzova_c.a` files under
  `bindings/go/native/`.
- JavaScript/TypeScript Node-API packages on npm as `zova-js`, with native
  packages for the supported platform matrix.

The source archive includes:

- `README.md`
- `LICENSE`
- `build.zig`
- `build.zig.zon`
- `docs`
- `scripts`
- `bindings/rust`
- `bindings/go`
- `bindings/python`
- `bindings/javascript`
- `include`
- `src`
- `tests`
- `vendor`

The source archive does not include compiled CLI binaries, compiled C ABI
libraries, Rust `target` directories, Go build outputs, Python wheels, Python
native extensions, or cache directories.

The `zova-sys` crate is a small dispatcher. Four exact-version platform crates
carry generated C, headers, SQLite, license and provenance hashes. Consumers need
Clang and a platform linker/SDK; only explicit `ZOVA_SOURCE_DIR` builds need Zig.

Maintainer source-package command:

```sh
scripts/package-release.sh 2.0.0-alpha.5
```

Maintainer local distribution command for crates.io:

```sh
scripts/distribute-release.sh 2.0.0-alpha.5
```

Python is wheel-only and is published through the **Publish Release** workflow,
which uploads the complete supported platform matrix atomically.

GitHub Actions provides the preferred release flow:

1. Let CI pass on the exact commit.
2. Run **Release Artifacts** with the release version to build source, CLI,
   C ABI, generated-C, and Python wheel artifacts.
3. Inspect the uploaded artifacts.
4. Run **Publish Release** with the same version and the Release Artifacts run
   ID. The publish workflow verifies that the artifacts came from the checked
   out commit, uses the protected `release` environment, creates the GitHub and
   Go module tags, creates or updates the GitHub Release, then publishes
   crates.io, PyPI, and npm packages.

The publish workflow is intentionally tied to a specific Release Artifacts run:
it refuses to publish artifacts built from a different commit.

The first npm publication can use an `NPM_TOKEN` secret in the protected
`release` environment. After the packages exist, configure npm trusted
publishing for `publish-release.yml`; the workflow's OIDC permission then
allows token-free subsequent releases.

The local scripts remain useful for maintainer smoke tests. Do not run release
or distribution commands until the exact commit is ready to tag and publish.

The Go module tag is created only by the protected publish workflow, because the
module it tags carries every platform's prebuilt library.
`scripts/package-release.sh` creates the source tag, not the Go module tag.

## License

Zova is MIT licensed. See `LICENSE`.

SQLite is vendored in `vendor/sqlite3.55.0` and is public domain.
