# Zova Go Bindings

This module contains the source-first Go bindings for Zova.

It covers:

- database create/open/close
- SQLite-to-Zova conversion
- SQL `exec`
- prepared statements with bind/step/column access
- explicit transactions
- explicit named savepoints
- explicit `VACUUM`
- backup, compact copy, and restore-to-new-file
- objects, chunks, manifests, range reads, assembly, and `ObjectWriter`
- vector collections, vector CRUD, batch writes, collection management, exact
  search, candidate search, search-by-id, thresholds, and SQL-native vector
  search
- graph lifecycle, node/edge CRUD, neighbors, and bounded walk traversal
- bundled extension lifecycle for process-registered extensions such as `trgm`
- same-process transaction-aware app events with `Listen` / `Notify`

## Contents

1. [How It Fits](#how-it-fits)
2. [Install](#install)
3. [Build Requirements](#build-requirements)
4. [Publishing](#publishing)
5. [Handle Policy](#handle-policy)
6. [Pools](#pools)
7. [Savepoints](#savepoints)
8. [Operational Safety](#operational-safety)
9. [Extensions](#extensions)
10. [App Events](#app-events)
11. [Objects](#objects)
12. [Vectors](#vectors)
13. [Bound Stores](#bound-stores)
14. [Graphs](#graphs)
15. [Low-Level Surfaces](#low-level-surfaces)
16. [Example](#example)

## How It Fits

The Go package uses cgo over Zova's C ABI. Your Go code talks to `DB` and
`Stmt`; the package handles C ownership and copies outputs into Go values.

```mermaid
flowchart LR
    App["Go app"]
    GoPkg["bindings/go<br/>DB and Stmt"]
    CABI["libzova_c.a<br/>C ABI"]
    File["local .zova file"]

    App --> GoPkg
    GoPkg --> CABI
    CABI --> File
```

## Install

Add the binding with (`2.0.0-alpha.1` is a prerelease, so name the version):

```sh
go get github.com/ata-sesli/zova/bindings/go/v2@v2.0.0-alpha.1
```

Import it as:

```go
import zova "github.com/ata-sesli/zova/bindings/go/v2"
```

The Go package uses cgo. Release versions 1.5.0 and later include `zova.h` and a
prebuilt static `libzova_c.a` for each supported platform under `native/`, so
`go get` is enough to build:

| GOOS/GOARCH | Library |
|---|---|
| `linux/amd64`, `linux/arm64` | release C ABI archive |
| `darwin/arm64` | release C ABI archive |
| `windows/amd64` | MinGW build for cgo's GCC (the C ABI archive's `zova_c.lib` is MSVC) |

cgo still needs a C compiler: GCC or Clang on Linux and macOS, MinGW GCC on
Windows. On other platforms, or to link your own build, see
[Build Requirements](#build-requirements).

Version 1.4.0 and earlier do not include libraries; point cgo at a release C ABI
archive as described below.

The current `.zova` format is 16, and Zova does not migrate older
format databases in place. Format-9, format-10, format-11, format-12, format-13, format-14 and format-15 databases can be probed and
migrated forward with the package-level `ProbeFormat(path)` and
`MigrateDatabase(source, destination, options...)` functions: migration is
explicit, copy-forward, publishes a separately validated format-16 destination,
and never mutates the source. `MigrateDatabaseWithExtensions(source,
destination, options, extensions)` takes the same `ExtensionOptions` as
`OpenWithExtensions` for databases with a non-bundled extension installed.
`MigrateOptions.CommitProtocol` selects the migrated set's commit protocol;
its zero value means `CommitProtocolCWAL`.

`MigrateDatabaseWithPlugins` and `MigrateDatabaseWithPluginsAndProgress`
also accept statically linked plugins.

## Build Requirements

The Go binding uses cgo over `include/zova.h` and links the local static C ABI
library.

Which headers and library cgo uses depends on where the module comes from and
on one build tag:

| Build | Search paths |
|---|---|
| Released module, 1.5.0 and later | `native/include` and `native/<goos>_<goarch>` in the module (`cgo_prebuilt.go`) |
| Repository checkout | `../../include` and `../../zig-out/lib` (`cgo_checkout.go`) |
| Either, with `-tags zova_external` | none; `CGO_CFLAGS` and `CGO_LDFLAGS` supply them |

Use `zova_external` to link a different Zova C ABI build, such as one with
statically linked plugins, or a platform without a bundled library. With
1.4.0 and earlier, download the matching prebuilt C ABI archive from the Zova
GitHub Release and point cgo at its `include` and `lib` directories:

```sh
CGO_CFLAGS="-I/path/to/zova-c-abi/include" \
CGO_LDFLAGS="-L/path/to/zova-c-abi/lib -lzova_c" \
go test -tags zova_external ./...
```

The tag is optional for 1.4.0 and earlier, which have no bundled paths.

The prebuilt libraries are built by Zova's release workflow from the Zig
source. The module bundles static libraries, not generated C, so a first build
does not compile Zova; the released module is about 33 MB to download.

Linux and macOS C ABI builds bundle the required Zig compiler-runtime helpers
so the archive can be linked by the system C toolchain. Release verification
builds in `ReleaseSafe` and checks the packaged archive with C/C++ and Go/cgo consumers.

From the repository root, build the C ABI first:

```sh
zig build c-abi -Doptimize=ReleaseSafe
```

Then run Go tests:

```sh
cd bindings/go
go test ./...
```

The default cgo flags expect:

- headers in `../../include`
- `libzova_c.a` in `../../zig-out/lib`

That default works inside this repository. On Windows, cgo cannot link the
MSVC `zova_c.lib` that `zig build c-abi` produces; build a MinGW archive into
the same directory instead:

```sh
sh scripts/build-go-windows-archive.sh zig-out/lib
```

When using the Go module from another project, point cgo at an installed or
locally built Zova C ABI:

```sh
CGO_CFLAGS="-I/path/to/zova/include" \
CGO_LDFLAGS="-L/path/to/zova/zig-out/lib -lzova_c" \
go test -tags zova_external ./...
```

The C ABI build also installs its public headers into the selected prefix:

```sh
zig build c-abi -Doptimize=ReleaseSafe -p /path/to/zova-prefix

CGO_CFLAGS="-I/path/to/zova-prefix/include" \
CGO_LDFLAGS="-L/path/to/zova-prefix/lib -lzova_c" \
go test -tags zova_external ./...
```

For local test runs, `test.sh` accepts `ZOVA_INCLUDE_DIR` and `ZOVA_LIB_DIR`
and translates them into cgo flags:

```sh
ZOVA_INCLUDE_DIR=/path/to/include ZOVA_LIB_DIR=/path/to/lib sh test.sh
```

The CWAL tests skip, or return early, on a library without CWAL. CI sets
`ZOVA_REQUIRE_CWAL=1` so that they fail instead.

You need Zig `0.17.0` or newer, cgo enabled, and a working C compiler.

## Publishing

Go modules are published by Git tags, not by uploading to a central registry.
Because this module lives in the `bindings/go` subdirectory, the release tag
must include that subdirectory prefix, such as `bindings/go/v2.0.0-alpha.1`. The module
path ends in `/v2` for major version 2, but the module stays in `bindings/go`,
so the tag has no `/v2` component.

The **Publish Release** workflow creates the tag. It copies the release commit,
runs `scripts/prepare-go-module.py` to add `native/` with every platform's
library from the Release Artifacts run, makes `cgo_prebuilt.go` the default,
builds `examples/basic` from a separate module against the result, and commits
it as a child of the release commit. The Go tag points at that child; the
release commit and `main` stay free of binaries. Do not create the Go tag by
hand.

To check the released layout locally for your platform:

```sh
zig build c-abi -Doptimize=ReleaseSafe
cp -R bindings/go /tmp/zova-go-module
python3 scripts/prepare-go-module.py /tmp/zova-go-module \
  --lib "$(go env GOOS)_$(go env GOARCH)=zig-out/lib/libzova_c.a" --check
```

After pushing the tag, ask the public Go module proxy to resolve it:

```sh
GOPROXY=proxy.golang.org go list -m github.com/ata-sesli/zova/bindings/go/v2@v2.0.0-alpha.1
```

The module path is:

```text
github.com/ata-sesli/zova/bindings/go/v2
```

## Handle Policy

The Zova C ABI serializes calls on one database handle, so one native handle is
safe but not parallel. The Go wrapper keeps its own `DB` mutex as a simple
Go-level guard around the same contract. Open multiple `DB` handles to the same
file for parallel work; SQLite locking rules still apply across handles.

Object writers also use their parent `DB` lock. Zova writer operations reject
active user transactions, so finish or cancel writers outside explicit
application transactions.

Use `OpenWithOptions` with `OpenOptions{ReadOnly: true}` for read-only handles,
and `SetBusyTimeout` when an application wants SQLite to wait briefly on
cross-handle contention. No nonzero timeout is installed by default. A write
from a WAL transaction whose view predates another handle's commit fails with
`StatusBusySnapshot` without waiting: roll back and run the transaction again.
`docs/concurrency.md` lists, per lock error, whether to wait or retry.

A result may hold a code this module does not know, from a newer native
library. Where the value cannot be used without knowing it, the call returns an
`*UnknownCodeError` (`What`, `Code`), which is not an `*Error`: the native call
itself completed, and what it changed stays changed. A value that only informs
is returned as its number, which is none of the type's constants.

Use `LastInsertRowID`, `Changes`, `TotalChanges`, and `Stmt.ColumnName` for
normal application SQL record helpers. They do not expose or stabilize Zova's
private `_zova_*` tables.

## Pools

`OpenPool` opens a fixed number of writers (one by default) and read-only
readers on one database file. A `*Pool` is safe to use from many goroutines.

```go
pool, err := zova.OpenPool("app.zova", zova.PoolOptions{ReaderCount: 4})
if err != nil {
	return err
}
defer pool.Close()

writer, err := pool.Writer(ctx) // waits for the writer or for ctx
if err != nil {
	return err
}
err = writer.Exec("insert into notes(body) values ('draft')")
writer.Close() // hands the handle back

reader, err := pool.Reader(ctx)
```

What runs in parallel: each reader and the writer are separate SQLite
connections, so up to `ReaderCount` reads run at the same time as one write.
In WAL mode a reader sees the last committed state and does not wait for the
writer. With one writer, writes run one at a time. On a CWAL database,
`WriterCount` up to 64 opens several writers: their `Begin` is optimistic, a
transaction that conflicts with another writer's commit fails with
`StatusConflict` until it is rolled back, and Zova calls such as `KvPut` or
`PutVector` on different members commit in parallel. `BeginImmediate`
reserves every member instead. A reader rejects writes with
`StatusReadOnly`.

- `Reader(ctx)` and `Writer(ctx)` wait until a handle is free, the context is
  done (its error is returned), or the pool closes.
- The returned `*DB` is an ordinary handle. `Close` hands it back and rolls
  back any transaction still open on it; calls after that return
  `StatusMisuse`.
- `RegisterFunction`, `SetObjectCompression`, and `Close` apply to every
  handle and return `StatusMisuse` while any handle is checked out. Pool
  functions run on several handles at once, so they must be safe for
  concurrent use.
- In-memory databases are refused. `ReaderCount` 0 selects 4 and at most 64
  are allowed; `WriterCount` 0 selects 1 and at most 64 are allowed, more than
  one only on CWAL (`StatusInvalidArgument` on plain WAL); `BusyTimeoutMS` 0
  selects 5000.

## Savepoints

Use explicit savepoints for partial rollback inside one database connection:

```go
if err := db.BeginImmediate(); err != nil {
    log.Fatal(err)
}
if err := db.Savepoint("attach_file"); err != nil {
    log.Fatal(err)
}
if err := db.Exec("insert into attachments(filename) values ('draft.txt')"); err != nil {
    log.Fatal(err)
}
if err := db.RollbackToSavepoint("attach_file"); err != nil {
    log.Fatal(err)
}
if err := db.ReleaseSavepoint("attach_file"); err != nil {
    log.Fatal(err)
}
if err := db.Commit(); err != nil {
    log.Fatal(err)
}
```

Savepoint names are strict ASCII identifiers: 1-64 bytes, first byte
`[A-Za-z_]`, remaining bytes `[A-Za-z0-9_]`, and no case-insensitive `_zova_`
prefix. `RollbackToSavepoint` keeps the savepoint active; `ReleaseSavepoint`
removes it.
An inner released savepoint can still be undone by rolling back an outer
transaction or savepoint.

Use `WithSavepoint` when you want rollback cleanup tied to a callback:

```go
if err := db.WithSavepoint("attach_file", func(db *zova.DB) error {
    return db.Exec("insert into attachments(filename) values ('draft.txt')")
}); err != nil {
    log.Fatal(err)
}
```

`WithSavepoint` is cleanup ergonomics, not a multi-call concurrency lock. The
Go wrapper still serializes individual calls with its internal mutex.

## Operational Safety

Use `BackupTo` for a faithful snapshot, `CompactTo` for a space-reclaiming
copy, and `RestoreBackup` to copy a backup into a new destination file.
Destinations must be `.zova` paths and are never overwritten.

```go
if err := db.BackupTo("app.backup.zova"); err != nil {
    log.Fatal(err)
}
if err := db.CompactTo("app.compact.zova"); err != nil {
    log.Fatal(err)
}
if err := zova.RestoreBackup("app.backup.zova", "app.restored.zova"); err != nil {
    log.Fatal(err)
}
```

The zero-value options verify destinations after copying. Use
`BackupOptions{NoVerify: true}`, `CompactOptions{NoVerify: true}`, or
`RestoreOptions{NoVerify: true}` only when you will verify separately.

A set whose bound stores are all named `default` is copied into one file, which
holds only Zova's own storage of each store; if a store file also holds an
application table, the copy fails with `StatusMisuse` naming the store and table.
Set `StoreFiles: true` to copy each store into its own file beside the
destination, keeping every table in it (`RestoreBackupToMemory` refuses it).

`ReclaimSpace` releases free pages in place, in short write transactions, from
files in incremental auto-vacuum mode, the default for files created by
format 13. It returns one `ReclaimedMember` per member file; a member in
`AutoVacuumNone` mode releases nothing and needs `CompactTo` instead.
`ReclaimOptions{MaxPages: n}` caps one call.

```go
members, err := db.ReclaimSpace()
if err != nil {
    log.Fatal(err)
}
fmt.Println(members[0].PagesReleased, members[0].FreePagesLeft)
```

`Checkpoint` runs a WAL checkpoint on the main file and every attached store
and returns one `CheckpointedMember` per member with its WAL and checkpointed
frame counts; a member not in WAL mode reports zero frames. See
`docs/concurrency.md`.

```go
members, err := db.Checkpoint(zova.CheckpointTruncate)
```

Bound stores keep a main database's objects, vectors or graphs in separate
`.zova` files. `CreateStore(zova.StoreRoleObject, path)` creates an empty
store; `BindStore`, `SplitStore` (which moves existing rows and returns
`SplitStoreCounts`), `UnbindStore` and `BoundStore` (nil when unbound) run on
`DB`. They need a read-write handle outside a transaction; a bound path is
recorded as given.

```go
if err := zova.CreateStore(zova.StoreRoleObject, "objects.zova"); err != nil {
    log.Fatal(err)
}
if err := db.BindStore(zova.StoreRoleObject, "objects.zova"); err != nil {
    log.Fatal(err)
}
```

A new file database is a one-member CWAL set;
`CreateWithOptions(path, zova.CreateOptions{CommitProtocol: zova.CommitProtocolPlainWAL})`
creates a plain WAL database instead. Opening a database from Zova 1.x fails with
`StatusMigrationRequired` ("this database was created by Zova 1.x; run `zova migrate`") and leaves
its files unchanged.

`CommitProtocol()` reports the set's commit protocol: `CommitProtocolCWAL` or
`CommitProtocolPlainWAL`.
`SetCommitProtocol(zova.CommitProtocolCWAL)` switches every member to WAL mode
and the set to the cross-file commit protocol (CWAL), so a transaction that
writes several members commits atomically across them, and
`CommitProtocolPlainWAL` switches back and leaves every member in WAL mode.
Switching reopens the handle. The handle must be on a file and the only one
on the set, outside a
transaction, with no open child handles or registered SQL functions; register
SQL functions after switching. A CWAL set allows up to 64 read-write handles and
any number of read-only ones. Do not open its member files with another SQLite
library in the same process. See `docs/concurrency.md`.

Diagnostic recovery commands such as `zova doctor`, `zova salvage --dry-run`,
and `zova salvage <source> <destination>` are CLI-first. In v0.25, CLI salvage
copies valid core data and uses extension salvage hooks for extension-owned
storage. The Go package does not expose typed doctor/salvage report APIs yet,
and library code should not parse the human text output as a stable binding
contract.

## Extensions

Go exposes lifecycle methods for extensions already present in the current
process registry. The default registry includes bundled extensions such as
`trgm`, so Go applications can install, list, check, and drop `trgm` directly.
Native and generated-C builds from 1.2.0 expose trusted bundle selection:

```go
extensions := zova.ExtensionOptions{BundlePaths: []string{"./search.zovaext"}}
db, err := zova.CreateWithExtensions("app.zova", extensions)
// Reopen: zova.OpenWithExtensions(path, zova.OpenOptions{}, extensions).
```

Set `TrustStorePath` for a non-default store. First trust the bundle using
`zova extension trust ./search.zovaext`; opening never grants trust. Code and
dependencies must match the host. `DB.Close` releases children before libraries.
This support is not present in published 1.1.0 artifacts. Application
scalar callbacks and explicit data upgrades remain unwrapped. See the
[capability matrix](../../docs/extensions.md#availability-and-binding-matrix).

See [../../docs/extensions.md](../../docs/extensions.md) for the current host
contract and trust model. A fuller records/objects/vectors/graphs example lives
in `examples/extensions`.

```go
if err := db.InstallExtension("trgm"); err != nil {
    return err
}
info, err := db.ExtensionInfo("trgm")
if err != nil {
    return err
}
fmt.Println(info.StoragePrefix)
if err := db.CheckExtensions(); err != nil {
    return err
}

put, err := db.Prepare("select zova_trgm_put('messages', ?1, 'record', 'messages', ?2, ?3)")
if err != nil {
    return err
}
defer put.Close()
_ = put.BindText(1, "message:123")
_ = put.BindText(2, "123")
_ = put.BindText(3, "attachment upload failed")
_, _ = put.Step()

search, err := db.Prepare(`
    select document_id, score
    from zova_trgm_search
    where index_name = 'messages'
      and query = ?1
      and "limit" = 10
    order by rank`)
if err != nil {
    return err
}
defer search.Close()
_ = search.BindText(1, "attachement failed")
```

## App Events

Use `Listen` / `Notify` for same-process storage workflow notifications. They
are explicit, in-memory, local to one open `DB` handle, and delivered only after
the surrounding Zova transaction commits. Rollback discards pending
notifications.

```go
sub, err := db.Listen("message:123:attachments")
if err != nil {
    log.Fatal(err)
}
defer sub.Close()

if err := db.BeginImmediate(); err != nil {
    log.Fatal(err)
}
if err := db.Exec("insert into attachments(message_id, name) values (123, 'photo.jpg')"); err != nil {
    log.Fatal(err)
}
if err := db.Notify("message:123:attachments", "changed"); err != nil {
    log.Fatal(err)
}
if err := db.Commit(); err != nil {
    log.Fatal(err)
}

note, err := sub.TryReceive()
if err != nil {
    log.Fatal(err)
}
if note != nil {
    log.Println(note.Channel, note.Payload)
}
```

SQL `zova_notify(...)` follows the same transaction rules when the surrounding
transaction/savepoint was opened through Zova helpers; raw SQL transaction
scopes are rejected because Zova cannot track their notification lifetime.

Event delivery is queue-only in v0.18: no callbacks, no blocking receive, no
cross-process delivery, no replay after restart, and no automatic logging of SQL,
object, vector, or graph mutations. Each subscription queue holds 1024
notifications and drops the oldest entries on overflow; the next received
notification reports how many were dropped before it.

Handles of one `Pool` share notifications: a commit on any pool handle
delivers to subscriptions on every pool handle and to `Pool.Listen`
subscriptions, which keep no handle checked out and are safe to use from
several goroutines. Close them before `Pool.Close`, which returns
`StatusMisuse` while one is open. To notice commits made by other handles or
processes, call `DB.HasChanged()`: it reports whether the main database or a
bound store committed since the previous call on that handle, and the first
call reports true.

## Objects

Objects are content-addressed byte values stored by Zova while application
metadata stays in your SQL tables.

```go
db.Exec("create table attachments(id integer primary key, object_id blob not null)")

writer, err := db.ObjectWriter()
if err != nil {
    log.Fatal(err)
}
writer.Write([]byte("hello "))
writer.Write([]byte("from Go"))
objectID, err := writer.Finish()
if err != nil {
    log.Fatal(err)
}

insert, _ := db.Prepare("insert into attachments(object_id) values (?1)")
defer insert.Close()
insert.BindBlob(1, objectID[:])
insert.Step()
```

Use `PutObject` for in-memory bytes, `ObjectWriter` for streamed writes,
`ReadObjectRange` for previews, and `ObjectManifest` / `GetObjectChunk` /
`PutObjectChunk` / `AssembleObjectFromChunks` for receive-side chunk flows.

`db.SetObjectCompression(zova.ObjectCompressionLZ4)` makes that handle store
each new chunk as an LZ4 block when that is smaller than the chunk. The setting
is per handle, defaults to `ObjectCompressionNone`, and is not stored in the
file. Object IDs, chunk hashes and manifests are unchanged, and every read
decodes compressed chunks.

To serve large objects over HTTP with Range support, open an
`ObjectSeekableReader`. It implements `io.ReadSeeker` and `io.Closer`, verifies
each chunk once before returning its bytes, and holds no read transaction
between calls:

```go
reader, err := db.ObjectSeekableReader(objectID)
if err != nil {
    log.Fatal(err)
}
defer reader.Close()
http.ServeContent(w, r, "video.mp4", time.Time{}, reader)
```

## Vectors

Vectors are native Zova rows grouped into named collections. Application
metadata stays in SQL tables, usually with a `vector_id text` column that points
at a vector row.

```go
db.Exec("create table chunks(id integer primary key, vector_id text not null, text text not null)")

err := db.CreateVectorCollection("chunks", zova.VectorCollectionOptions{
    Dimensions:  2,
    Metric:      zova.VectorMetricL2,
    ElementType: zova.VectorElementTypeF32,
})
if err != nil {
    log.Fatal(err)
}

err = db.PutVectors("chunks", []zova.VectorInput{
    {ID: "intro", Values: zova.VectorValues{ElementType: zova.VectorElementTypeF32, F32: []float32{0, 0}}},
    {ID: "api", Values: zova.VectorValues{ElementType: zova.VectorElementTypeF32, F32: []float32{1, 0}}},
})
if err != nil {
    log.Fatal(err)
}

results, err := db.SearchVectors("chunks", zova.VectorValues{ElementType: zova.VectorElementTypeF32, F32: []float32{0.2, 0}}, 5)
if err != nil {
    log.Fatal(err)
}
for _, result := range results {
    fmt.Println(result.ID, result.Distance)
}
```

Vectors are typed by default. Collections use `VectorCollectionOptions` and
`VectorValues`. `F16` values
are raw IEEE 754 binary16 bits carried as `uint16`; `I8` values are raw signed
bytes with no quantization metadata.

```go
err = db.CreateVectorCollection("scores_i8", zova.VectorCollectionOptions{
    Dimensions:  2,
    Metric:      zova.VectorMetricL2,
    ElementType: zova.VectorElementTypeI8,
})
if err != nil {
    log.Fatal(err)
}
err = db.PutVector("scores_i8", "near", zova.VectorValues{
    ElementType: zova.VectorElementTypeI8,
    I8:          []int8{1, -1},
})

err = db.CreateVectorCollection("halves", zova.VectorCollectionOptions{
    Dimensions:  2,
    Metric:      zova.VectorMetricL2,
    ElementType: zova.VectorElementTypeF16,
})
if err != nil {
    log.Fatal(err)
}
err = db.PutVector("halves", "one", zova.VectorValues{
    ElementType: zova.VectorElementTypeF16,
    F16:         []uint16{0x3c00, 0x0000},
})
```

Use `SearchVectorsIn` when SQL has already selected candidate vector ids from
metadata. Use `SearchVectorsByID*` when an existing stored vector is the query.
Threshold variants use inclusive `distance <= maxDistance`; distances are always
lower-is-better.

## Bound Stores

A database can bind up to 30 object, vector and graph stores, each under a name.
The object, vector, and graph methods above transparently use the stores named
`default` after `Open`.

`CreateStore(role, path)` creates an empty store file. `BindStore`, `SplitStore`
(which moves existing rows), `UnbindStore` and `BoundStore` act on the store named
`default`; `BindNamedStore`, `SplitNamedStore`, `UnbindNamedStore` and
`NamedStore` take a name, and `ListStores` lists every store.
`StoreView(kind, name)` returns a view with that store's own object, vector or
graph methods.

`BindStore` fails with `StatusBoundStoreExists` when the kind and name are already
bound. To move a store file, unbind it first. After store files were moved,
`RelocateStores(path, moves, busyTimeoutMS)` saves their new paths, so that a CWAL
set opens again; it returns the indexes of the files that it could not show to be
the newest copy of their store. See
[Optional Bound Stores](../../README.md#optional-bound-object-vector-and-graph-stores).

Zova also registers SQL-native exact vector search on `.zova` connections. Use
`EncodeVectorBlob` to bind little-endian `f32` query blobs through prepared
statements:

```go
stmt, err := db.Prepare(`
select c.vector_id, c.text, s.distance
from zova_vector_search as s
join chunks as c on c.vector_id = s.vector_id
where s.collection = ?1
  and s.query_vector = ?2
  and s.top_k = ?3
order by s.rank`)
if err != nil {
    log.Fatal(err)
}
stmt.BindText(1, "chunks")
stmt.BindBlob(2, zova.EncodeVectorBlob([]float32{0.2, 0}))
stmt.BindInt64(3, 5)
```

Scalar distance functions are available too:

```sql
select zova_vector_distance('chunks', vector_id, ?1) as distance
from chunks
where source = 'docs'
order by distance
limit 10
```

## Graphs

Graphs store relationship topology while application metadata stays in SQL
tables, objects, and vectors. Apps provide stable node IDs and can point nodes
at records, objects, object chunks, vectors, entities, facts, concepts, or
external references.

```go
name := zova.DefaultGraphName
targetTable := "messages"
targetID := "1"
entityRef := "zova"
db.CreateGraph(name)

db.PutGraphNode(zova.GraphNodeInput{
    GraphName:       name,
    NodeID:          "message:1",
    Kind:            "message",
    TargetType:      zova.GraphTargetRecord,
    TargetNamespace: &targetTable,
    TargetRef:       &targetID,
})
db.PutGraphNode(zova.GraphNodeInput{
    GraphName:  name,
    NodeID:     "entity:zova",
    Kind:       "entity",
    TargetType: zova.GraphTargetEntity,
    TargetRef:  &entityRef,
})
db.PutGraphEdge(zova.GraphEdgeInput{
    GraphName:  name,
    FromNodeID: "message:1",
    EdgeType:   "mentions",
    ToNodeID:   "entity:zova",
})
```

Use `GraphNeighbors` for one-hop expansion and `GraphWalk` for bounded directed
walks. Zova validates object, chunk, and vector targets it owns, but arbitrary
SQL row existence remains the application's job. Node IDs may contain sensitive
app identifiers, so choose export-safe IDs when files may leave the app.

SQL-native graph helpers are available through ordinary prepared statements:

```go
stmt, err := db.Prepare(`
select m.body
from zova_graph_neighbors as g
join messages as m on m.graph_node_id = g.node_id
where g.graph_name = 'default'
  and g.source_node_id = 'message:1'
  and g."limit" = 20
order by g.rank`)
```

Use `zova_graph_neighbors` for one-hop joins and `zova_graph_walk` for bounded
directed walks with `depth`, `predecessor_node_id`, and `edge_type` columns.

## Low-Level Surfaces

The Go package wraps every function in the C ABI. Beyond the APIs above:

- Batch graph writes: `PutGraphNodes`, `PutGraphEdges`, `DeleteGraphNodes`,
  `DeleteGraphEdges`, and `GraphDegree`.
- Opaque-key graph APIs: `PutGraphNodesKeyed`, `PutGraphEdgesKeyed`,
  `GetGraphNodesKeyed`, `GetGraphEdgesKeyed`, `GraphNeighborsKeyed`,
  `GraphDegreesKeyed`, `GetGraphEdgePayloads`, `ReplaceGraphEdgePayloads`,
  `GraphScan` cursor pages, `GraphWalkDirection` (and its `Profiled` form),
  and the `BuildFreshGraph*Keyed` builders. Keys are opaque `int64` values;
  do not persist them across a graph rebuild.
- `DB.BeginFreshBuild` returns a `FreshBuild` that loads tables, FTS tables,
  one graph and vector collections into empty targets, then publishes them
  together with `Finish`. `Close` rolls back an unfinished session. While it
  is active, other calls on the same `DB` fail with `StatusInvalidArgument`.
- `DeleteVectors` and `SearchVectorsMultiI8`.
- `RegisterFunction` registers a scalar SQL function. Arguments arrive as
  `nil`, `int64`, `float64`, `string`, or `[]byte`; returning an error or
  panicking fails the statement. The function runs while the `DB` lock is
  held, so it must not call methods on the same `DB`.
- `LinkedPlugin` with `CreateWithPlugins`, `OpenWithPlugins`,
  `OpenForExtensionUpgrade`, `ExtensionUpgrade`, and `ExtensionRebuild`. A
  `LinkedPlugin.Descriptor` points at a static `zova_plugin_descriptor_v1` in
  C memory, typically from a cgo-linked C library.
- `CreateWithOptions`, and `VerifyExtensionBundle`, `TrustExtensionBundle`
  and `UntrustExtensionBundle`.

`ObjectIDFor` and `ObjectChunkIDFor` compute the same ids as
`zova_object_id_from_bytes` and `zova_object_chunk_id_from_bytes` in Go.

## Example

```go
package main

import (
    "fmt"
    "log"

    zova "github.com/ata-sesli/zova/bindings/go/v2"
)

func main() {
    db, err := zova.Create("example.zova")
    if err != nil {
        log.Fatal(err)
    }
    defer db.Close()

    if err := db.Exec("create table notes(id integer primary key, body text not null)"); err != nil {
        log.Fatal(err)
    }

    insert, err := db.Prepare("insert into notes(body) values (?1)")
    if err != nil {
        log.Fatal(err)
    }
    defer insert.Close()

    if err := insert.BindText(1, "hello from Go"); err != nil {
        log.Fatal(err)
    }
    step, err := insert.Step()
    if err != nil {
        log.Fatal(err)
    }
    fmt.Println(step == zova.StepDone)
}
```
