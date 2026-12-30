# zova

Safe Rust bindings for Zova.

Zova is a SQLite-backed embedded database for records, objects, and vectors in
one local file. This crate wraps the lower-level `zova-sys` C ABI crate with
Rust ownership, error handling, and safe containers.

## Install

```toml
[dependencies]
zova = "2.0.0-alpha.4"
```

The crate builds Zova's native C ABI through `zova-sys`, so users need Rust,
Clang and the platform linker/SDK (clang-cl and MSVC tools on Windows). The native source is compiled for Cargo's
target; a caller-provided native library can be selected with `ZOVA_LIB_DIR`.

## What It Covers

- database create/open/convert
- SQL exec and prepared statements
- transactions and savepoints
- backup, compact copy, and restore
- objects, chunks, manifests, range reads, and `ObjectWriter`
- vector collections, CRUD, exact search, candidate search, thresholds, and
  SQL-native vector search
- same-process transaction-aware app events with `listen` / `notify`
- bound object, vector and graph stores: `create_store`, `bind_store`,
  `split_store`, `unbind_store` and `bound_store`; the object, vector and graph
  APIs use a bound store transparently after open
  - `relocate_stores` saves the new paths of store files that were moved, and
    `drop_lost_stores` removes stores whose files are lost, with all their data,
    and can resolve prepared transactions that are in the way in the same commit;
    either lets a CWAL set open again
- `SharedDatabase` for a cloneable, serialized Rust handle
- `Pool` for up to 64 writers and N read-only
  readers that run in parallel

`transaction`, `transaction_immediate`, and `with_savepoint` roll their scope
back when the closure returns an error and also when it panics. The panic then
propagates unchanged, so use `std::panic::catch_unwind` to recover from it. The
rollback happens before the connection lock is released. This does not apply to
`panic = "abort"` profiles or process termination. If a rollback fails, that
`SharedDatabase` handle is retired and its later calls fail; open a new one.

## Example

```rust
use zova::{Database, Step};

let mut db = Database::create("app.zova")?;
db.exec("create table notes(id integer primary key, body text not null)")?;

let mut insert = db.prepare("insert into notes(body) values (?1)")?;
insert.bind_text(1, "hello from Rust")?;
assert_eq!(insert.step()?, Step::Done);
# Ok::<(), zova::Error>(())
```

See the workspace README and examples for object and vector workflows.

## Trusted native plugins

Since 1.2.0, explicit bundle selection works in native and generated-C builds.

```rust
let extensions = zova::ExtensionOptions {
    bundle_paths: vec!["./search.zovaext".into()],
    trust_store_path: None,
};
let mut db = zova::Database::create_with_extensions("app.zova", &extensions)?;
db.install_extension("search")?;
# Ok::<(), zova::Error>(())
```

First trust the bundle with `zova extension trust ./search.zovaext`. Opening
never grants trust or selects code from database metadata. Reopen with
`Database::open_with_extensions(path, OpenOptions, &extensions)`; SharedDatabase
provides both constructors too. Child handles retain the connection and libraries.
Bundles and runtime dependencies must match the host OS/CPU/deployment target.
Browser WASM does not load native libraries. See the repository extension guide
for the authoring ABI and trust/lifetime contract.

## App Events

`Database::listen` and `Database::notify` provide queue-only, same-process app
events on one open Zova handle. Notifications are explicit and in-memory; they
are delivered after commit and discarded on rollback. They are not durable,
cross-process, replayable, or automatic mutation logs.

Handles of one `Pool` share notifications: a commit on any pool handle
delivers to subscriptions on every pool handle and to `Pool::listen`
subscriptions, which are `Send` and keep no handle checked out. To notice
commits made by other handles or processes, call `Database::has_changed` (or
`SharedDatabase::has_changed`): it reports whether the main database or a
bound store committed since the previous call on that handle, and the first
call returns `true`.
