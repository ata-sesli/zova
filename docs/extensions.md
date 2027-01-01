# Zova Extensions

New in 1.2.0: [transactional vector maintenance](#transactional-vector-maintenance-format-12)
describes the negotiated source-history service and the explicit format-12
migration. The [authoring guide](extension-authoring.md) covers the common C ABI,
buildable examples, compatibility boundaries and artifact release gates.

New in 1.3.0: [plugins linked into the host process](#plugins-linked-into-the-host-process)
and edge payload reads and batched keyed adjacency in the plugin data service.

New in 1.4.0: the Rust, Go, Python and JavaScript bindings migrate databases
that have non-bundled extensions installed, and `zova migrate --dry-run`
reports whether every installed extension is available.

Zova extensions are trusted process code that can install and manage private
Zova storage, then expose a SQL surface on every opened connection.

The [NetworKit PageRank reference](../examples/networkit-pagerank/README.md)
demonstrates a stateless external algorithm using only bounded graph scans and
SQL row operations. It is separately built and explicitly trusted, not bundled
into Zova. It preserves node identities and snapshots, handles dangling nodes,
and exposes finite-iteration/convergence and phase-timing results.

The [USearch HNSW reference](../examples/usearch-hnsw/README.md) demonstrates a
persistent approximate index with automatic snapshot-correct reconciliation,
explicit build/refresh, rollback and recovery. Neither reference changes core
algorithms or is bundled into Zova.

The database stores extension metadata. It does not store executable code,
library paths, search paths, or anything that Zova auto-loads.

## Availability and binding matrix

The matrix describes 2.0.0-alpha.5. Published 1.1.0
packages retain their previous generated-C and binding loading restrictions.

The `1.0.0` release introduced bundled lifecycle management,
application C scalar callbacks, and the legacy native bundle contract subject
to the build restrictions below; `2.0.0-alpha.5` retains that contract. The portable plugin ABI and explicit
extension-data upgrades described later are also included; application-authored
extensions in those published releases remain outside the stable authoring
contract. The [2.0.0-alpha.5 target boundary](extension-authoring.md#support-and-compatibility)
is narrower than promising stability for every implementation in this repository.

| Host build | Bundled `trgm` lifecycle | Application C scalar callbacks | Dynamic `.zovaext` loading |
| --- | --- | --- | --- |
| Native Zig-built Linux/macOS host | Yes | Yes, through C ABI | Yes, explicit trusted bundles |
| Native Zig-built Windows host | Yes | Yes, through C ABI | Yes, explicit trusted bundles |
| Generated-C native packages | Yes | Yes, through C ABI | Yes, explicit trusted native bundles |
| Public `zova-wasm` JavaScript API | Yes | No | No; plugins can be linked into a custom module at build time |

Native and generated-C distributions use the same trusted loader and per-handle
registry lifetime. Native bundles must match the host OS, architecture and
deployment target; portable describes the C contract, not a universal binary.

| Caller surface | Bundled lifecycle | App scalar callbacks | External bundles | Explicit data upgrades |
| --- | --- | --- | --- | --- |
| Native Zig registry | Yes | Native SQL registration | On loader-capable builds | Yes |
| C / raw Rust `zova-sys` | Yes | Yes | On loader-capable builds | Yes |
| Safe Rust / Python / Go / `zova-js` | Yes | Scalar SQL functions | Explicit selection at create/open | Yes |
| `zova-wasm` | Yes | `registerFunction` with a worker module | No; statically linked plugins in custom builds | Yes |

The CLI exposes lifecycle operations and, on loader-capable builds, bundle
management, including the explicit `extension upgrade` command.
The bundle producer scaffolds legacy Zig code. Portable authors use
`include/zova_plugin.h` or the same layouts through `zova.extension_plugin`.
The negotiated operations service registers typed scalar/table SQL operations;
it is distinct from the application's raw C scalar-callback interface.

## Model

An extension has two parts:

- a manifest that names the extension and its private storage prefix
- process-provided code with lifecycle and SQL-registration hooks

Installed metadata lives in `_zova_extensions`. Extension-owned private storage
must use `_zova_ext_<name>_...` names. For example, an extension named `trgm`
owns `_zova_ext_trgm_docs`, `_zova_ext_trgm_postings`, and indexes with the
same prefix.

In the current v2.0.0-alpha.5 model, all installed extensions are required. Opening a
database with installed extension metadata but without matching process code
fails during normal open. Diagnostic commands can still inspect the metadata so
they can explain what is missing.

Registry composition is validated before create, open, install, or check work
starts. Duplicate extension names or duplicate storage prefixes are invalid, and
external extensions cannot shadow bundled extensions such as `trgm`.

## Trust Boundary

Extension code is native trusted code. Treat it like application code linked
into the same process.

A `.zova` file may say which extensions it needs, but the application or CLI
process decides which extension code is available. Zova never loads code just
because a database asks for it.

Zova supports three process-owned extension sources in v2.0.0-alpha.5:

- bundled extensions shipped with Zova, such as `trgm`
- app-registered native Zig extensions supplied by the application process
- explicitly trusted local `.zovaext` bundle folders supplied by the user or app

Deferred for later work:

- extension signing
- marketplace or network fetching
- optional installed extensions
- high-level Rust, Go, Python, or JavaScript extension authoring APIs

The manifest's `capabilities` field is descriptive metadata, not a permission
grant or security boundary. Verification can load a library and execute its
native initializers even before trust is recorded. Neither verification nor
trusting a hash establishes that native code is safe or sandboxed.

## Trusted Local `.zovaext` Bundles

A dynamic extension bundle is a local folder ending in `.zovaext`.

Required bundle shape:

```text
my_ext.zovaext/
  extension.json
  libmy_ext
```

The library name is recorded in `extension.json`. The experimental builder uses
the platform dynamic-library convention: `libmy_ext.dylib` on macOS,
`libmy_ext.so` on Linux, and `my_ext.dll` on Windows. Whatever name is chosen,
the path must remain relative to the bundle, contain no native directory
separators, and the native artifact must be built against a compatible Zova
extension ABI.

`extension.json` contains:

```json
{
  "name": "my_ext",
  "version": "0.1.0",
  "storage_prefix": "_zova_ext_my_ext_",
  "zova_abi_min": "2.0.0",
  "capabilities": "sql",
  "library": "libmy_ext",
  "entrypoint": "zova_extension_entry"
}
```

`entrypoint` is optional and defaults to `zova_extension_entry`. The library path
must be relative to the bundle, must not contain `..`, and must stay inside the
bundle.

Dynamic extensions are native trusted code. They must be built for the same
Zova/Zig extension ABI when using the legacy entrypoint; the explicit portable
entrypoint uses plugin ABI v1 instead. Loading a bundle means running code in the current
process with the same trust level as the application.

Trust a bundle before loading it:

```sh
zova extension trust ./my_ext.zovaext
zova extension trusted
```

Trust records live at `$ZOVA_TRUST_STORE` when set, otherwise
`$XDG_CONFIG_HOME/zova/trusted_extensions.json`, otherwise
`$HOME/.config/zova/trusted_extensions.json`. A trust record stores the
canonical bundle path, extension identity, manifest hash, library hash, a
bundle-wide content hash covering every other file in the bundle (dependencies
included), and the trust timestamp.

If `extension.json`, the native library, or any other bundle file changes,
loading fails until the bundle is trusted again. On Windows, sibling
dependency DLLs are executable bundle files and are therefore covered by this
check: a dependency replaced after trust is rejected before any of its code
can run.

Load trusted bundles explicitly for one CLI process:

```sh
zova --extension ./my_ext.zovaext extension install app.zova my_ext
zova --extension ./my_ext.zovaext check --deep app.zova
```

Zova never scans trusted bundles automatically. A `.zova` database can require
an extension by name, but it cannot make Zova load a library path. The process
opening the database must provide the bundle with `--extension` or with a
registry-aware native API.

C callers use the same trust boundary through the C ABI:

- `zova_extension_bundle_verify` checks a local bundle and entrypoint without
  writing trust.
- `zova_extension_bundle_trust` records the current manifest/library hashes and
  the bundle-wide content digest in the selected trust store.
- `zova_extension_bundle_untrust` removes a trust record by identifier.
- `zova_database_create_with_extensions` and
  `zova_database_open_with_extensions` open a handle with explicitly supplied
  trusted bundle paths composed with Zova's bundled registry.

Opening with a bundle never trusts it automatically. If the bundle is missing,
untrusted, or has changed since trust was recorded, open/create fails before the
database handle is returned. Loaded bundle libraries stay alive until the C ABI
database handle is closed. After opening, C callers use the existing extension
lifecycle calls such as `zova_database_extension_install`,
`zova_database_extension_check`, `zova_database_extension_list`, and
`zova_database_extension_info`. SQL functions from an extension `register_sql`
hook are available on Zova-owned C ABI connections once that extension is
installed and on later opens when its bundle code is provided.

The registry is fixed for the lifetime of a database handle. To change the set
of available external bundles, close the handle and open/create another one with
the desired bundle list.

The native integration model is the combination of app-defined scalar
SQL callbacks and explicitly trusted `.zovaext` bundles. Zova does not expose a
raw `sqlite3 *` accessor as the extension path; code that needs SQL functions on
Zova-owned connections should use `zova_database_register_function`, trusted
extension bundles, or native Zig registry injection.

Remove trust by name or bundle path:

```sh
zova extension untrust my_ext
zova extension untrust ./my_ext.zovaext
```

## Prebuilt reference extensions

The NetworKit PageRank and USearch HNSW references are not bundled with Zova.
Prebuilt bundles are published as their own GitHub releases, independent of
Zova package releases, under tags of the form `extensions/<name>/v<version>`
(for example `extensions/usearch/v1.0.0`). The version is the extension's own;
each release states the minimum Zova version it loads on. Both extensions
remain experimental references.

Each release carries one archive per platform, named
`zova-extension-<name>-v<version>-<platform>.tar.gz`, for `linux-x86_64`,
`linux-arm64`, `macos-arm64` and `windows-x86_64`, each with a
`.sha256` file. Download the archive matching your host, verify it, extract it
and trust the bundle:

```sh
shasum -a 256 -c zova-extension-usearch-v1.0.0-macos-arm64.tar.gz.sha256
tar -xzf zova-extension-usearch-v1.0.0-macos-arm64.tar.gz
zova extension trust ./usearch.zovaext
zova --extension ./usearch.zovaext extension install app.zova usearch
```

Keep the extracted directory in place: trust is recorded for that path and for
its exact contents. Applications select the same directory through their
binding's create/open extension options.

Runtime requirements:

| Extension | Linux | macOS | Windows |
| --- | --- | --- | --- |
| `usearch` | none beyond the C++ standard library | none | Visual C++ runtime |
| `networkit` | GCC OpenMP runtime (`libgomp.so.1`) | Homebrew `libomp` (`brew install libomp`) | Visual C++ runtime with OpenMP (`vcomp140.dll`) |

On macOS the `networkit` bundle loads `libomp` from Homebrew's default
location and fails to load without it. The OpenMP runtime is deliberately not
copied into the bundle, because a second copy can abort an application that
already uses OpenMP. Bundles are not code-signed or notarized; on macOS a
downloaded archive may need its quarantine attribute cleared before loading.
A native bundle is trusted process code, not a sandbox.

Maintainers publish with the manual `Extension Release` workflow, which builds
and exercises the bundle on every platform before creating the release.
Published bundles are immutable: releasing again requires a new extension
version.

## Experimental Bundle Builder

The experimental producer-side CLI builds local legacy Zig extensions. It
removes manual bundle-shape work; it does not compile portable C/C++ plugins.

Create a minimal Zig extension project:

```sh
zova extension scaffold ./sample_ext --name sample_ext --version 0.1.0
```

Build the native dynamic library with the same Zig package layout Zova uses:

```sh
zova extension build ./sample_ext
```

The experimental builder passes Zova's vendored SQLite include directory to Zig
because extension code that imports `zova.sqlite` needs `sqlite3.h` visible at
compile time. Manual bridge builds need the same include path.

Pack it into the existing `.zovaext` directory format:

```sh
zova extension pack ./sample_ext --out ./sample_ext.zovaext
```

Verify bundle metadata, library containment, hashes, and the entrypoint symbol:

```sh
zova extension verify ./sample_ext.zovaext
zova extension verify --smoke ./sample_ext.zovaext
```

`--smoke` opens the native library, verifies the configured entrypoint against
the bundle manifest, creates a temporary `.zova`, installs the extension, runs
the extension check hook, and reopens the temporary database with the same
loaded registry. It does not trust the bundle for later commands.
Trust and install remain explicit:

```sh
zova extension trust ./sample_ext.zovaext
zova --extension ./sample_ext.zovaext extension install app.zova sample_ext
```

The builder path expects the dynamic library to export the configured entrypoint
symbol, defaulting to `zova_extension_entry`. Empty libraries, missing libraries,
and missing entrypoint symbols fail during `pack` or `verify --smoke` before the
bundle can be trusted or installed.

For downstream bridge builds, `zig build-obj` is the simplest fallback shape:
link the produced object into the host and verify it is non-empty and exports
the expected C symbols. `zig build-lib -static` should produce a non-empty
archive with the same symbols; do not trust a static archive unless an explicit
symbol check passes. These object/static modes are diagnostics for host-owned
bridge builds, not new `zova extension build` modes.

## Bundled `trgm`

The first bundled extension is `trgm`.

Install it with the normal CLI build:

```sh
zova extension install app.zova trgm
```

After install, default Zova opens know about the bundled code and register the
SQL surface:

```sql
zova_trgm_similarity(a text, b text)
zova_trgm_create_index(index_name text)
zova_trgm_drop_index(index_name text)
zova_trgm_put(index_name, document_id, target_type, target_namespace, target_ref, text)
zova_trgm_delete(index_name, document_id)
zova_trgm_search
```

`trgm` stores no raw indexed text. It stores a normalized length, a SHA-256 text
hash, unique trigram counts, and postings. Search ranks with Jaccard similarity
over byte trigrams and orders ties by `document_id`.

`zova_trgm_put`, `zova_trgm_delete`, and `zova_trgm_drop_index` change the index
completely or not at all. After an error, inside a transaction too, the index is
as it was before the call. When one of them, or a search, fails with `Busy`,
`Conflict` or `Interrupt`, the statement that called it returns that error, so
the [rules for retrying](concurrency.md) apply. Every other error is
`SqliteError`, with its cause in the error message.

Zova 1.6.1, 2.0.0-alpha.1 and older versions did not do that: a write that
failed or was killed there could leave an index that does not match itself. The
database then does not open, with `ExtensionInvalid`. This command repairs it:

```sh
zova extension rebuild app.zova trgm
```

It rebuilds the counts, and it **deletes** each document that has lost trigrams
or is otherwise invalid. The index has no copy of the text, so such a document
cannot be repaired. Other documents keep their trigrams and scores. Then put
again every document that may be missing; to be sure, put all of them. The
command does not list the documents that it deletes, and a stopped write can have
removed a document without a trace. The repair happens completely or not at all.
Opening a database never does it by itself. If the extension's tables or metadata
are missing, the command fails with `ExtensionInvalid` and changes nothing.

`target_namespace` and `target_ref` may be null for app-owned targets such as
`record`, `entity`, `fact`, `concept`, and `external`. Zova-owned targets
(`object`, `object_chunk`, `vector`, and `graph`) require enough reference data
for Zova to validate the target.

`zova_trgm_put` fails if a Zova-owned target does not exist. Deleting a target
does not delete its documents from the index: the database stays valid, and a
search can still return such a document. To remove it, call `zova_trgm_delete`.

Object and vector targets may live in bound object/vector stores. `trgm` follows
normal Zova target validation through the opened database, while the extension
registry and `_zova_ext_trgm_*` index tables remain in the main database.
`zova_trgm_put` has no parameter for a store's name, so it looks a Zova-owned
target up in the `default` store of its kind only, and refuses a target in a
store of another name. A document that was put before its target was split into
such a store stays searchable, but it cannot be put again while the target is
there. Use an application-owned target type such as `external` for these.

Use `trgm` for fuzzy target lookup:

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

select document_id, target_type, target_namespace, target_ref, score
from zova_trgm_search
where index_name = 'messages'
  and query = 'attachement failed'
  and threshold = 0.20
  and "limit" = 10
order by rank;
```

This is different from SQLite FTS. FTS is for tokenized full-text search:
documents, terms, phrase matching, and ranking by textual relevance. `trgm` is
for typo-tolerant matching of short labels, filenames, identifiers, titles, or
target records. It also differs from vectors: vectors are for semantic
similarity, while trigram similarity is lexical and deterministic.

Accepted target types are `record`, `object`, `object_chunk`, `vector`, `graph`,
`entity`, `fact`, `concept`, and `external`. Zova validates object IDs, object
chunk IDs, vectors, and graph nodes when possible. It does not validate
arbitrary application SQL row existence.

## Manifest

The foundation manifest contains:

- `name`: ASCII, 1-64 bytes, outside the reserved `_zova_` namespace
- `version`: extension version text
- `storage_prefix`: exactly `_zova_ext_<name>_`
- `zova_abi_min`: minimum Zova ABI version expected by the extension
- `capabilities`: short capability text
- `required`: must be `true` in the current host slice
- `manifest_json`: optional extra manifest data, bounded and stored as text

Names, prefixes, duplicate registry prefixes, duplicate installed prefixes, and
invalid installed rows are rejected.

`zova_abi_min` must be a canonical `major.minor.patch` version. Zova rejects a
manifest when its ABI major differs from the host or its minimum version is
newer than the host. The `2.0.0-alpha.5` host reports numeric ABI `2.0.0`, so
an extension built for a 1.x host must declare a 2.x minimum and be rebuilt
and retested before a 2.x host loads it. A database keeps the minimum its
extension was installed with; when the host's registry supplies the code and
declares an `X.0.0` minimum, a stored minimum of an older major is accepted,
and an upgrade records the registry's. Extension authors should rebuild and
retest whenever their required ABI changes.

## Lifecycle

Install and drop run inside a lifecycle savepoint.

On install:

1. Zova validates the manifest and registry.
2. The install hook creates extension-owned storage.
3. Zova records the installed metadata row.
4. The optional SQL registration hook runs.
5. Zova audits extension private storage ownership.
6. Zova validates core private schema.
7. The lifecycle savepoint is released.

If any step fails, Zova rolls back the savepoint. The database must not be left
with a partial install.

On drop:

1. Zova validates installed metadata and matching process code.
2. The drop hook removes extension-owned storage.
3. Zova removes the installed metadata row.
4. Zova audits that no owned private objects remain.
5. Zova validates core private schema.
6. The lifecycle savepoint is released.

If an extension leaves `_zova_ext_<name>_...` storage behind, drop fails and the
metadata row remains installed.

Update, enable, and disable are deferred.

## SQL Registration

An extension may register connection-local SQL functions or read-only virtual
tables from its `register_sql` hook.

SQL registration runs when a Zova connection opens with matching registered
extension code. It also runs after install before the lifecycle savepoint is
released, so extension checks can use the SQL surface immediately.

Read-only opens still register connection-local extension SQL hooks and run
extension checks. Hooks and checks used during read-only open must not write
schema or data; SQLite's read-only error path rejects any attempted write.

If `register_sql` fails during install, the install savepoint rolls back the
extension metadata and private storage created by that install. If it fails
during normal open, the handle is not returned.

Do not put executable code paths in database metadata. Do not load extension
code from SQL.

## Storage Rules

Extensions may create private SQLite tables, indexes, views, and triggers only
under their own prefix:

```text
_zova_ext_<name>_...
```

They must not claim or damage core Zova storage such as `_zova_objects`,
`_zova_vectors`, `_zova_graphs`, `_zova_extensions`, or `_zova_meta`.

Unknown `_zova_ext_*` objects without an installed owner are reported by
diagnostics as extension issues.

Extension private storage lives in the main database in this host slice.
Extensions can still refer to objects and vectors in bound stores through
normal target refs; the extension-owned tables themselves are not stored in the
bound store.

## Diagnostics

`zova check --deep` and `zova doctor` report extension issues without printing
private schema SQL or indexed/private data.

They can inspect installed metadata even when normal open fails because required
extension code is unavailable.

`zova extension list` and `zova extension info` can also inspect installed
metadata without registered code. `zova extension check`, `drop`, and `install`
still require matching process-registered extension code.

## Binding Lifecycle APIs

The C ABI, Rust, Go, Python, and JavaScript bindings can manage extensions that are already
registered in the current process. In the default Zova build that means bundled
extensions such as `trgm`: install, list, info, check, check all, and drop.

Those binding APIs do not make `.zova` files executable. C callers can supply
trusted `.zovaext` bundles at handle create/open time on loader-capable builds;
high-level Rust, Go, Python, and JavaScript dynamic-loading APIs are deferred.

When a dynamic bundle is missing or untrusted, diagnostics point back to the
process boundary: supply the bundle with `--extension <bundle.zovaext>` for that
command, or run `zova extension trust <bundle.zovaext>` after verifying the
local code is expected.

The binding example files include an `extensions` example that installs `trgm`,
indexes records, object filenames, vector chunks, and graph entities, then uses
normal prepared statements to query `zova_trgm_search`.

Extension operations do not auto-notify listeners. Applications or trusted
extension workflows should call Zova's same-process `notify` API explicitly when
they want listeners to react to an indexing workflow.

## C ABI Scalar SQL Functions

Zova exposes a controlled C ABI path for registering scalar
SQL functions on a Zova-owned connection:

```c
zova_sql_function_register_request request = {
    .db = db,
    .name = "app_score",
    .arity = 1,
    .flags = ZOVA_SQL_FUNCTION_DETERMINISTIC,
    .user_data = state,
    .callback = app_score_callback,
    .destroy = app_score_destroy,
};
zova_database_register_function(&request);
```

Function names are ASCII identifiers, 1-64 bytes, and may not use `zova_` or
`_zova_` prefixes. Arity is `-1` for varargs or `0..127` for fixed arity.
Registration is per open SQLite connection; registering a function on one
`zova_database` handle does not install it on other handles. Functions
registered on an application-owned raw SQLite handle are not automatically
present on Zova-owned handles.

The callback receives borrowed `zova_sql_value` arguments and fills one
`zova_sql_result`. Zova copies text, blob, and error bytes before SQLite
observes the result. That copy happens after the callback returns: do not return
pointers to callback-local stack arrays or free result storage inside the
callback. Use literals, callback arguments, or user-data-owned buffers kept
valid until the invoking statement step returns. Do not retain argument
pointers beyond this invocation.

See `examples/c_callbacks/` for small C snippets covering deterministic scalar
registration, text/blob arguments and results, and callback error propagation.

Callbacks run while the database handle is inside Zova's serialization boundary.
They must not re-enter the same `zova_database` handle. The destructor, when
provided, runs when SQLite releases the registered function, normally during
database close.

Function flags are caller-selected. Zova does not silently add deterministic,
direct-only, innocuous, or subtype behavior. Aggregate/window functions, SQLite
subtype support, and unregister support are not exposed.
Callbacks that should not run from schema contexts such as generated columns,
indexes, triggers, or views should be registered with
`ZOVA_SQL_FUNCTION_DIRECT_ONLY`.

This iteration exposes the low-level C ABI and `zova-sys` declarations only.
Safe high-level Rust, Go, Python, and JavaScript callback APIs are not exposed.

## Operational Copies

Backup, compact, and restore preserve `_zova_extensions` and extension-owned
tables through normal SQLite copying. When extension code is available, Zova
can verify the extension through its check hook.

If required extension code is unavailable during verification, the operation
fails clearly instead of silently treating extension-owned storage as healthy.
Use diagnostics with the same process registry or CLI `--extension` bundle list
that the application will use.

SQLite-to-Zova conversion does not install external extensions and never loads
extension code from the source database. It copies normal application tables,
indexes, views, and triggers into a new `.zova` file, then initializes Zova core
metadata. Source objects whose names start with `_zova_`, including
`_zova_ext_*`, are rejected as reserved and the failed destination is removed.
Application tables with extension-adjacent names outside that reserved prefix
remain ordinary app-owned SQL tables.

Salvage support is hook-based. Zova core never copies `_zova_ext_*` tables by
guessing their meaning. During salvage, core asks installed extension code for
an optional salvage hook. The hook may copy, rebuild, or skip its own storage.

If extension code is unavailable, or if the extension has no salvage hook, Zova
skips that extension's private storage and reports bounded skipped counts. The
destination is not marked as having that extension installed unless the hook
explicitly rebuilt enough storage and asks Zova to write installed metadata.

In v2.0.0-alpha.5, the bundled `trgm` extension retains the valid-subset salvage hook
introduced in v1.0.0. When
the source has required trgm private schema and metadata, the hook copies valid
indexes, documents, and postings, rebuilds derived term rows, and asks Zova to
mark `trgm` installed in the destination only after the rebuilt storage passes
the extension check. It leaves out documents that have lost trigrams or whose
reference is malformed. A document whose target is gone, or is in a named store,
is kept, as a normal open and a backup keep it. The report counts the documents
that are left out (`skipped_extension_documents`) and names them, so that the
application can put their text again. It skips unrecoverable trgm storage without leaving private
tables behind and without printing indexed text, term bytes, or private schema
SQL.

## Moving Databases That Require Extensions

When you copy or share a `.zova` file with installed extensions, move the
required extension code along with the application or document which bundled
extensions are required.

Bundled extensions such as `trgm` are available in the normal Zova CLI and
default native opens. Dynamic local extensions are not stored in the database;
the receiving process must trust and provide the `.zovaext` bundle again:

```sh
zova extension trust ./my_ext.zovaext
zova --extension ./my_ext.zovaext doctor app.zova
```

A database cannot force another machine to load extension code. Missing code is
reported as an extension health issue.

## Authoring Shape

Native Zig extension code provides a manifest and hooks:

```zig
const ext = zova.Extension{
    .manifest = .{
        .name = "my_ext",
        .version = "0.1.0",
        .storage_prefix = "_zova_ext_my_ext_",
        .zova_abi_min = "2.0.0",
        .capabilities = "sql",
    },
    .install = install,
    .check = check,
    .drop = drop,
    .register_sql = registerSql,
};

const registry = zova.ExtensionRegistry.init(&.{ext});
var db = try zova.Database.openWithExtensions("app.zova", registry);
```

The binding APIs can manage extensions already present in the process
registry, such as bundled `trgm`, and the C ABI can open handles with explicitly
trusted `.zovaext` bundles on loader-capable builds. High-level Rust, Go, Python, and JavaScript extension
authoring APIs are still deferred. The stable contract is the trust boundary:
extension code comes from the process, not from the database file.

Use Zig `comptime` helpers where they make extension glue safer, such as
validating function signatures or generating repetitive registration wrappers.
Keep direct SQLite calls and the core `zova.sqlite` layer thin and explicit so
downstream bridge builds remain easy to inspect and debug.

See `examples/zig_bridge/` for a minimal bridge that exposes one C-callable
smoke function while registering SQL on a Zova-owned connection through a Zig
extension registry.

## Explicit extension-data upgrades

This section describes the API included in 1.0.0, subject to the host and binding restrictions above.

The installed `_zova_extensions.version` value records the data contract that
last completed installation or upgrade. The loaded manifest's `version` is the
code release and, for legacy descriptors, its target data contract. These are deliberately coupled: even
a code-only version change needs an explicit no-op upgrade hook. This avoids
guessing whether a new binary understands old storage. No new metadata columns
or Zova file-format change are required.

Legacy normal open requires an exact installed/loaded version match. It never
upgrades, drops, or reinstalls extension data. To upgrade, build and explicitly
trust the target bundle, then run:

```sh
zova --extension ./new-plugin.zovaext extension upgrade app.zova my_plugin
```

An upgrade declares an exact source and target `major.minor.patch` version.
Only forward numeric paths are supported. Equal versions, downgrades,
undeclared paths, and non-triplet version strings return
`ExtensionIncompatible` (`ZOVA_EXTENSION_INCOMPATIBLE` in C). Missing target
code returns `ExtensionUnavailable`; an uninstalled name returns
`ExtensionNotFound`. There is no automatic path search or multi-hop upgrade:
install the intermediate code and explicitly execute each declared step.

For portable plugins, return a `zova_plugin_upgrade_descriptor_v1` through the
existing v1 entrypoint. Set `base.struct_size` to the extended size,
`base.flags = ZOVA_PLUGIN_HAS_UPGRADE_V1`, `from_version` to the exact installed
version, and `upgrade` to a non-null lifecycle hook. The base manifest version
is the target. Old hosts reject the new flag safely; unflagged descriptors keep
their original layout and behavior. Native Zig registries may instead supply
`Registry.upgrades` entries with `name`, `from_version`, `to_version`, and
`hook`. Legacy Zig descriptors are not enlarged: their manifests retain the
same exact-version behavior, and they have no upgrade path unless a host
registers one or the author explicitly adopts the portable extended descriptor.

The hook must preserve logical data and must not edit extension metadata, issue
transaction commands, or perform external irreversible work. It receives the
target manifest (Zig) or the existing temporary host service/context (C).
Upgrade, target SQL registration/checking, schema/core validation, and metadata
publication are enclosed in one savepoint. SQL, allocation, hook, or validation
failure rolls back the operation; earlier caller-transaction work survives.
Success inside a caller transaction is provisional until that caller commits.
Caller rollback undoes both data and metadata changes. Close the maintenance
connection after commit or rollback and reopen with matching code before use.

Zig exposes `openForExtensionUpgradeWithExtensions` and `upgradeExtension`.
C/raw `zova-sys` expose `zova_database_open_for_extension_upgrade` (the existing
trusted-bundle open request, with zero flags) and
`zova_database_extension_upgrade` (the existing named extension request).
The maintenance open validates the current core/file format but intentionally
does not run installed extension hooks. It is not a normal application open.

### Plugins linked into the host process

A C host that links a plugin into its own executable does not need a `.zovaext`
bundle or a trust record for it. `zova_database_create_with_plugins`,
`zova_database_open_with_plugins` and
`zova_database_open_for_extension_upgrade_with_plugins` take a
`zova_database_open_plugins_request`: the trusted-bundle open request plus an
array of `zova_plugin_descriptor_v1` pointers. Linked plugins are composed with
the bundled registry and any listed bundles exactly as bundle plugins are, and
the same lifecycle calls (`zova_database_extension_install`, upgrade, rebuild,
drop) then apply by name.

```c
#include "zova.h"
#include "zova_plugin.h"

extern const zova_plugin_descriptor_v1 my_plugin; /* defined by the host */

const zova_plugin_descriptor_v1 *plugins[] = { &my_plugin };
zova_database *db = NULL;
zova_database_open_plugins_request request = {
    .path = "app.zova",
    .plugins = plugins,
    .plugin_count = 1,
    .out_db = &db,
};
zova_status status = zova_database_open_with_plugins(&request);
```

Every descriptor, and everything it points to, must stay valid until the handle
is closed. The host vouches for code it links: no hash is recorded and the trust
store is consulted only for bundle paths in the same request. An installed
extension is required at every later open, so a database that has a linked
plugin installed must always be opened with that plugin supplied.
`zova_database_migrate_with_extensions` takes the same bundle paths and
descriptors for format migration; see
[storage compatibility](storage-compatibility.md).
Existing high-level bindings are unchanged.

### Opt-in code/data compatibility

The 2.0.0-alpha.5 host supports `ZOVA_PLUGIN_HAS_DATA_COMPATIBILITY_V1`
without changing the storage format or installed metadata. Legacy descriptors and bundled
`trgm` keep the exact-version behavior above. A code-only update may instead
declare explicitly that it understands the installed data, with no upgrade hook
and no metadata writes on open.

Return a `zova_plugin_compatibility_descriptor_v1` from the same v1 entrypoint:

```c
static const zova_plugin_compatibility_descriptor_v1 plugin = {
    {{sizeof(zova_plugin_compatibility_descriptor_v1), ZOVA_PLUGIN_ABI_V1,
      ZOVA_PLUGIN_HAS_DATA_COMPATIBILITY_V1,
      "example", "3.1.0", "_zova_ext_example_", "1.0.0", "",
      install, check, drop, register_sql}, NULL, NULL},
    "1.0.0", "1.0.0,2.0.0"
};
```

Here `base.base.version` and the trusted bundle manifest identify code **3.1.0**.
`data_version` is the installation/upgrade target **1.0.0**. The comma-separated
list accepts data **1.0.0** and **2.0.0** exactly. All data versions must be
canonical `major.minor.patch` strings; whitespace, ranges, empty entries, or a
missing target are invalid. The list is limited to 2048 bytes. Descriptor strings
remain immutable and library-owned until unload. The unused upgrade fields must
be null; old hosts reject the new flag rather than misinterpret the descriptor.

With `ZOVA_PLUGIN_HAS_UPGRADE_V1` also set, the embedded `from_version` and
`upgrade` declare one forward **data** path to `data_version`, not to the code
version. A source version need not be accepted for normal use if the upgrade
hook can transform it. Equal versions and data downgrades remain unsupported.
An older code binary may open newer data only when its explicit list accepts it;
that does not downgrade or rewrite the data. ABI requirements are independently
validated against the host; acceptance cannot override an incompatible ABI.

Native Zig authors use `Registry.compatibilities` entries with `name`,
`data_version`, and `accepted_data_versions`, while `Manifest.version` remains
the code identity. `Registry.upgrades` paths then refer to data versions. The
legacy native `Extension` descriptor is not enlarged. Registration uses the
visible data version to select callback generations after transaction rollback.

No migration is needed: existing installed version text is preserved and must
be explicitly listed to be accepted. Normal opens never infer compatibility or
invoke upgrades. A mismatch remains `ExtensionIncompatible` /
`ZOVA_EXTENSION_INCOMPATIBLE`. Inspect installed extension info for the stored
version, the trusted bundle for code/ABI identity, and its descriptor for the
accepted/target data versions. Backup/restore carries installed data metadata,
not executable code; supply an explicitly compatible registry when restoring.

Backups/restores preserve the installed version and upgraded data; verification
needs the matching code. Salvage never invokes an upgrade hook: it uses an
exact-version salvage hook when available, otherwise reports the extension as
skipped. When both Zova file migration and extension upgrades are required,
migrate the file first with code matching the installed extension version, then
perform the explicit extension upgrade on the migrated database. Maintenance
open is not a bypass for an old or unsupported Zova format.

## Language-neutral plugin ABI v1

This section describes the API included in 1.0.0, subject to the host and binding restrictions above.

`include/zova_plugin.h` is the standalone C/C++ authoring contract. A portable
bundle explicitly selects `"entrypoint": "zova_plugin_entry_v1"` in its
`extension.json`. All other manifest fields and trust-store checks are unchanged.
The default `zova_extension_entry` remains the legacy Zig-native contract; it is
never interpreted as a portable descriptor. Existing Zig bundles still require
their existing compiler/layout compatibility. Plugin ABI v1 is independent of
the database format and package version.

Implement the header's entry function and return a static immutable
`zova_plugin_descriptor_v1` for host ABI 1, or NULL for an unsupported host ABI.
Set `struct_size = sizeof(zova_plugin_descriptor_v1)`, `abi_version = 1`, and
`flags = 0` for a base-only descriptor (the upgrade tail above uses its explicit
flag). Descriptor strings must match the bundle manifest. The host rejects
short descriptors, unknown versions/flags and invalid manifests before invoking
lifecycle hooks. Larger descriptors may append fields, which v1 ignores.
Every v1 field must be present; optional hooks are represented by NULL.

Hooks receive a temporary host-service table and opaque connection context.
`exec_sql` accepts a nonempty, NUL-free UTF-8 SQL buffer of at most 1 MiB and a
64-bit byte length. It copies the buffer; the plugin retains ownership. Never
retain the host table/context, use it from another thread, or issue transaction
or savepoint commands. Install/drop run inside Zova's lifecycle savepoint;
failure rolls back their work. Check hooks must be read-only. Registration hooks
must be repeatable on reopen. This first host table supports SQL execution, not
native scalar-function registration; the application callback API is unchanged.

Status 0 means success, 2 maps to out-of-memory, and other nonzero hook statuses
map to an extension error. Host execution returns 1 for SQL errors and 3 for
invalid arguments. No allocation crosses the ABI: plugins must release their
own temporary allocations before returning, and descriptor strings remain
borrowed until the library unloads. No C++ exception may cross a hook or entry
boundary. Use the header's calling-convention/export macros and default packing.
See `tests/plugin_fixture.c` and `.cpp` for minimal compilable examples.

This remains trusted in-process native code, not a sandbox. Loading a library
can itself execute native initializers before descriptor validation. C/C++
fixtures run under `zig build test-extensions` on the existing native loader
path, including the Windows module loader. Generated-C packages from 1.2.0
enable that same loader. Libraries must match the host's
OS, architecture, and deployment target.

## Negotiated host services (1.2.0)

The portable host now preserves `zova_plugin_host_v1` as its first member and
appends a service lookup in `zova_plugin_service_host_v1`. Check the host's
`struct_size` before accessing that lookup. Request the exact service version
and minimum structure size; unknown services, versions or larger requirements
return `ZOVA_PLUGIN_UNSUPPORTED` with a null output. Required services must also
be declared in descriptor flags, so older hosts reject the plugin before hooks
run. The upgrade flag can be combined with required-service flags. Installed
data/version matching and the legacy Zig descriptor remain unchanged.

The first two services are:

- **Query v1:** one parameterized read-only `SELECT`/`WITH` query with synchronous
  typed row callbacks. Rows preserve SQLite value types, including empty BLOB
  versus NULL and embedded NUL in text. Inputs remain valid until the call
  returns; result bytes remain valid only during the row callback. Copy any
  retained result using the plugin's allocator. No host-owned result allocation
  or destructor crosses the ABI.
- **Diagnostics v1:** copy SQLite's current error message into a caller buffer
  of at most 1024 bytes. It is length-delimited, not NUL-terminated. Truncation
  returns `LIMIT`; later database work may replace the message.

Queries accept up to 256 parameters and 128 columns. SQL, total parameter bytes
and total delivered bytes each have a 1 MiB ceiling; row limits are at most
4096. A delivered row's byte cost includes its value descriptors and text/blob
bytes. Both result limits are mandatory. Exceeding a budget or cancellation can
follow earlier row callbacks: discard partial results on failure. Statements are
finalized on success, SQL error, limit, callback failure or allocation failure.
These limits bound delivery, not arbitrary SQL runtime or SQLite working memory.
PRAGMAs, multiple statements, transaction commands and mutations are rejected by
the query service before execution. Side-effecting SQL functions are forbidden
by the author contract; native plugins remain trusted, not sandboxed.

Host/context/service tables are borrowed within the current hook and its thread.
Row callbacks may return `OK`, `OUT_OF_MEMORY` or `CANCELED`; other statuses are
invalid arguments. Connection services reject reentry from a row callback.
Plugins must not retain these contexts, throw C++ exceptions across the boundary
or call the public database API recursively. Service statuses are distinct from
the application's `zova_status`; a nonzero lifecycle-hook status still fails the
existing lifecycle operation.

The row callback and its `user_data` stay plugin-owned. The host borrows them
only until the query returns, never invokes callbacks afterward, and does not
call a destructor for them. Release callback state on every return path,
including cancellation and errors; keep the library loaded until the call ends.
Recoverable Zig errors must be translated into statuses. Rust panics and C++
exceptions must not unwind through C; a Zig panic, native crash or process abort
is not recoverable or transaction-safe through this interface.

Zig authors use `zova.extension_plugin` (implemented in the standalone
`src/extension_plugin_api.zig`) and `Client` over these same C layouts. That
module has no SQLite/engine dependency. `examples/plugin_query.zig` is compiled
as a real portable library alongside the C and C++ fixtures and loaded through
the existing trusted loader in `zig build test-extensions`.

### Authoritative data and private-storage services

`ZOVA_PLUGIN_SERVICE_DATA` provides bounded graph node/edge scans, keyed batches,
incoming/outgoing adjacency, vector collection metadata, public-ID vector
batches, and vector scans. `Client.read` is the Zig helper. The request operation
selects a documented row layout in `include/zova_plugin.h`; every row uses the
same `zova_plugin_value_v1` callback representation as queries. Graph keys remain
opaque. No graph membership key, table name, attachment alias or raw connection
is exposed. Vector values remain exact little-endian f32/f16 bytes or signed i8;
they are not quantized or widened for the plugin.

Each call accepts at most 4096 input/output rows and a 1 MiB delivery budget,
including value descriptors and variable bytes. Graph cursors are exclusive
`(created_order,key)` pairs; vector pages advance by the copied last public ID
under BINARY ordering. One lookahead row sets `has_more`. Batch ordinals preserve
input order, duplicates and missing results. Empty batches still validate the
graph/collection. On failure the page output stays empty; discard callbacks
already received. Return `CANCELED` or `OUT_OF_MEMORY` from a callback to stop.

Related calls in one hook use a host-owned savepoint with pinned main and bound
source snapshots. It joins a caller transaction, sees its earlier writes and
never commits it. A failed hook rolls back only hook work. Source mutations and
service reentry during callbacks are forbidden. The pinned view shows main and
every bound store at one commit.

The adapter performs set-wise indexed reads, not one prepared query per input
key. Integer keys remain borrowed. Vector-ID batches allocate only 16-byte
iovec descriptors per ID on 64-bit targets (at most 64 KiB plus arena overhead),
not copied strings. Length-delimited IDs, including NUL, retain their identity.
Row conversion uses fixed stack buffers, borrows SQLite bytes and allocates no
result page. Vector validation visits each delivered element without allocating
an owned/widened vector. Consumers must separately budget and measure decoding
and algorithm working memory; no ANN/PageRank speed claim follows from this
transport. Bounds limit delivery/conversion, not arbitrary SQL/native CPU or
SQLite's internal workspace.

`ZOVA_PLUGIN_SERVICE_STORAGE` / `Client.storage` accepts a single parameterized
SELECT/WITH/INSERT/UPDATE/DELETE, including RETURNING, against the plugin's
private main tables. Declare tables/indexes through install/upgrade first.
Use `main.<private_table>` qualification, especially for count(*)/EXISTS: SQLite
otherwise provides no resolved schema for these reads, and the host rejects
ambiguous access rather than guessing. The authorizer rejects core/other-owner
tables, attached/TEMP storage, triggers/views, DDL, PRAGMAs, transaction commands
and user-defined functions. Permitted pure functions are count, sum, avg, min,
max, total, coalesce, ifnull, nullif, length, octet_length, typeof, abs, lower,
upper, hex, unhex, substr, substring and round. An application override of one
of these names is rejected too; no application callback runs through the private
storage service. Every call owns a savepoint;
constraint faults, cancellation, allocation or result-budget failures roll back
the complete call while preserving earlier work. Read-only connections may read
but cannot write. QueryRequest budgets/borrowed lifetimes apply; supply a row
callback even to a command with no result rows.

Declare required services with `REQUIRES_DATA_V1` / `REQUIRES_STORAGE_V1` so older
hosts reject before hooks run. Optional services can still be probed. Existing
`exec_sql`, query services, installed extensions, `trgm`, schemas and formats
remain compatible. Native plugins are trusted process code, not sandboxed.

The additional operation and vector-maintenance services are described below.
Data/storage access alone does not guarantee a persistent index's freshness;
authors must validate source coverage in the caller's snapshot.

## SQL operation registration

Portable plugins negotiate `ZOVA_PLUGIN_SERVICE_OPERATIONS` version 1 during
their `register_sql` hook. Declare `ZOVA_PLUGIN_REQUIRES_OPERATIONS_V1` when
required. The base descriptor, application ABI and storage format do not change.
The standalone Zig author helper is `Client.registerOperation`; C/Rust authors
use the matching layouts in `zova_plugin.h` / raw `zova-sys::plugin`.

An operation's local name becomes `zova_<extension-name>_<local-name>`:

```sql
SELECT zova_example_score(?1);
SELECT node_id, score FROM zova_example_rank(?1) ORDER BY score DESC, node_id;
```

These are ordinary prepared statements: no new native invocation surface or
binding-specific result API is required. Scalar operations emit exactly one
typed value. Table operations supply named result columns plus required hidden
argument columns. The host pulls one row through `open` / `next` / `close` and
copies borrowed bytes before advancing. SQL `LIMIT`, reset, finalization,
cancellation and errors close the cursor. This does not require materializing a
complete result in host memory. Plugin working memory remains plugin-owned.

Every operation declares **exact** or **approximate** semantics; installing one
does not change any core search/traversal behavior. Authors document the metric,
accuracy/configuration and emitted order. `ORDERED` means deterministic plugin
emission, not a replacement for an application's SQL `ORDER BY`. For explicit
paging, put the cursor and page limit in the operation's typed arguments.

Arguments have no implicit numeric/text conversions. NULL requires `nullable`.
The interface bounds arguments to 32, result columns to 64, and input/each row
to 1 MiB (including Value records). It does not bound the algorithm's total CPU
or private working memory. See the header for precise pointer/count and status
contracts. Callbacks use authorized query/data/private-storage services on the
already-owned connection; they never reacquire public handle mutexes or expose
SQLite handles. Source reads keep the SQL cursor's snapshot, which shows main
and every bound store at one commit.

Operations are read-only unless a scalar declares `MUTATING`. Mutating scalars
are called through a standalone SELECT and may write only their private tables
through the storage service; each invocation has an atomic savepoint. They fail
on read-only connections and inside an already-active DML statement. Multiple
successful calls are not one batch: use a caller transaction when they must be
committed together. Table operations remain read-only. Legacy `exec_sql`,
registration during invocation, recursion and persistent view/trigger calls are
not supported. Query functions must obey the existing no-side-effects contract;
trusted native code is not sandboxed.

Registration copies names/types and takes state ownership only on success.
Failed install/registration/upgrade destroys new state without replacing old
callbacks. SQL names are connection-local and cannot overwrite another function,
module, table or view. Re-registration must preserve the signature and semantic
flags. Reopen reruns the installed extension's `register_sql` hook. Callback code
must remain loaded until all statements and the connection close.

Successful prior registrations are retained until connection close (up to 64
revisions per operation), allowing a caller transaction to roll back an upgrade
or drop without dangling callbacks. Invocation resolves the visible data
version and a transaction-controlled connection-local registration generation;
same-version rebuilds and code-only registrations therefore roll back too.
A dropped/unavailable generation fails before entering plugin code. All
retained states receive exactly one destroy call at connection close. This is
connection lifetime management, not persistent-index freshness or automatic
maintenance: algorithm caches must still validate their source snapshot tokens.

High-level trusted-bundle selection and generated-C loading are available in
1.2.0 and later packages as described above. SQL operation results themselves
use the existing statement interface.

## Native Artifact Notes

Native extension artifacts must be built for the target platform and a
compatible Zova extension ABI. On macOS, build extension bundles and bridge
objects with the same deployment-target policy used by the host application and
Zova release artifacts. A library built for a newer macOS deployment target may
link with warnings or fail in older host deployments.

The current release workflow keeps produced Zova artifacts on the existing
platform matrix. External extension builders should treat deployment target,
architecture, and ABI compatibility as part of their own release contract.

## v1.0.0 Stability Limits

v1.0.0 established the 1.x extension-platform boundary: controlled scalar
SQL callbacks through the C ABI, low-level `zova-sys` declarations, trusted local
`.zovaext` bundle loading, and Zig registry injection for native hosts.

Deferred from this release: aggregate/window SQL callbacks, SQLite subtype
support, unregister APIs, raw `sqlite3 *` exposure as the normal extension path,
and safe high-level Rust, Go, Python, and JavaScript callbacks. Since 1.5.0 the
bindings register scalar SQL callbacks (`register_function` in Rust and Python,
`RegisterFunction` in Go, `registerFunction` in JavaScript); the other
limitations remain in 2.0.0-alpha.5.

## Transactional vector maintenance (format 12)

Format 12 introduces source-local vector tracking for #136.
The [USearch reference](../examples/usearch-hnsw/README.md) implements #141's
persistent HNSW bases, automatic snapshot-local reconciliation, and atomic batch
refresh through these documented services. Core exact search remains unchanged.
This work does not bump package or application ABI versions.

## Authoring interface

Require `ZOVA_PLUGIN_REQUIRES_VECTOR_MAINTENANCE_V1` and negotiate service 6,
version 1 (`zova_plugin_vector_maintenance_service_v1`). Zig authors use
`Client.vectorView` and `Client.vectorChanges`; raw Rust layouts live in
`zova_sys::plugin`. Only public collection names, IDs, values and opaque view
tokens cross the interface, never SQLite handles or private storage identifiers.

A view contains a collection incarnation, revision and branch token in the
caller's visible SQLite snapshot. A revision alone is not a cache key: rollback
can undo revision 20 and another write can create a different revision 20.
Their tokens differ. Deleting/recreating a collection changes its incarnation,
even if its public name and private row number are reused.

Build a base generation by scanning values and capturing coverage in one
hook/operation or caller transaction. Persist coverage together with the
plugin's generation/configuration. A token is source coverage evidence, not
proof that the algorithm built its index correctly. Capturing a view alone is
not an index build.

Changes stream as `revision, vector_id, found, current_values`. Values are final
values in this snapshot, not historical payload copies. IDs can repeat; apply
their final values or remove missing IDs. Visible additions/replacements must
become searchable; filtering stale candidates alone omits new vectors.
Start `after_revision=0`; page with `next_revision`, retaining original `since`
coverage and the same snapshot. Requests allow 4096 rows and 1 MiB delivered
bytes. Copy borrowed rows when needed and discard partial delivery on error.

## Snapshots, caches and recovery

Use immutable base generations and call-local or snapshot-associated deltas,
not one mutable newest index for all readers. Cache validity includes incarnation,
configuration/data version and source view. Source writes and history roll back
together through savepoints and caller transactions. Never promote provisional
cache state to committed authority. Read-only queries can reconcile in memory.
Native vector and graph writes are rejected with `Busy` while a plugin source
cursor is live on the same connection; reset/finalize releases it. Other
connections remain free to commit, while older WAL readers retain their
historical source/history pages.

Each collection retains 4096 changes, retired in 256-change blocks: at most
4351 records. History stores IDs and small tokens, not full vector payloads.
This bounds logical history, not WAL growth while long-lived readers pin older
pages. Applications still control read-transaction lifetimes and checkpoint
pressure; maintenance never invalidates an older caller snapshot to reclaim space.
Collection deletion removes its history. `HISTORY_UNAVAILABLE` (7) means coverage
predates retention; reconstruct against this snapshot or fail clearly.
`SOURCE_CHANGED` (8) means recreation, divergent/rolled-back coverage or a future
view; discard the incompatible generation. Neither is an empty successful delta.
SQL, allocation/callback, corruption and budget failures leave outputs zeroed.

Persistent triggers track native puts, replacements, deletes, batches, fresh
loads and cascades. Tracking failures abort the authoritative statement; batch
savepoints also undo earlier rows of the failed batch. No per-row algorithm
callback, whole-HNSW copying or full-index persistence is introduced.

The journal lives with vectors, including in bound vector stores. Whole-collection
backup/restore/split preserves identity and retained history; merges establish
new destination views. Plugin generations remain in main. A transaction that
writes main and a bound source commits both or neither, across a crash too. A
later transaction can still change the source without the generation, so always
validate persisted generation
coverage against the visible source-local journal before reuse. Compatible older
generations can reconcile forward; missing/incompatible coverage requires
reconstruction or a clear error. A main commit marker alone cannot prove freshness.
Durability settings are unchanged.

## Lifecycle, cleanup and explicit recovery

The 1.2.0 host completed the following native contract without changing
package/application ABI 1.2.0, plugin ABI v1, or persistent format 12.

- Install, upgrade, rebuild and drop use operation-owned savepoints. Failure
  rolls back their SQL without discarding earlier caller work. Success inside
  a caller transaction is provisional until the caller commits.
- `register_sql` initializes connection-local callbacks/state. It and `check`
  may read but must not persist writes. Portable host services reject those
  writes even on writable handles. Physical read-only opens still support
  registration, local state allocation and valid-index queries.
- Portable lifecycle SQL cannot commit/roll back, change savepoints, attach
  databases or alter connection PRAGMAs. Those boundaries belong to the host.
  Legacy native Zig hooks receive direct database access and must obey this
  contract themselves. Native plugins are trusted code, not sandboxed code.
- SQL rollback precedes disposal of failed pending callback state. The host
  then publishes successful registrations. A private TEMP generation marker
  rolls back with SQL, selecting the previous callbacks after same-version
  rebuild, code-only registration, upgrade, or drop/reinstall rollback. It is
  connection-local, excluded from backup, and not a persistent schema change.
- Active cursors and statements must finish before close. Cursor `close` and
  state `destroy` callbacks release resources before library unloading. An
  application C handle rejects close while child handles remain live.

Zova does not roll back arbitrary plugin working memory or filesystem/network
effects. Plugins must stage mutable cache changes or invalidate them on failure,
and key reusable caches by the caller-visible source identity/token, not just a
data version or the newest index. External irreversible effects are never
SQLite-atomic. Registration generations protect callback lifetime/selection;
source-view tokens protect algorithm/index freshness.

### Damaged or incomplete indexes

The plugin's `check` hook decides whether its private representation is valid.
Core does not interpret index bytes or guess whether dropping a table is safe.
Normal open fails if a required plugin is missing, incompatible or unhealthy.
Diagnostic inspection retains its explicit no-initialization behavior.

An author may supply an explicit `rebuild` callback through a
`zova_plugin_recovery_descriptor_v1` with `HAS_RECOVERY_V1`. The fixed upgrade
and compatibility prefixes remain present; unused fields are null. At least
one of `rebuild` or `salvage` is required. Older hosts reject the new flag.
The rebuild callback receives the **installed data version**, not the preferred
installation target. It may reconstruct its own private main-schema tables and
indexes, but not rewrite extension metadata or authoritative core data.
Registration, the plugin health check and core/schema validation run before
publication. Failure also discards new callback state. A data-layout change must
still use an explicit forward upgrade, not rebuild.

```sh
zova --extension ./plugin.zovaext extension rebuild app.zova plugin_name
```

Zig exposes `Database.rebuildExtension`; C/raw Rust expose
`zova_database_extension_rebuild` using the existing named extension request.
For an unhealthy database, use the explicit maintenance open
`zova_database_open_for_extension_upgrade`, then rebuild, commit if applicable,
close and reopen normally. A missing recovery hook returns
`ExtensionUnavailable`. Normal open never invokes rebuild automatically.

### Portable salvage

The optional salvage callback receives separate, borrowed source and
destination hosts/contexts, a request containing the stored data version and
`PLAN`/`COPY`, and a zero-initialized result. Plan has no destination. Source
reads use bounded services inside a pinned transaction, including bound stores;
source writes are rejected by portable services and discarded by the enclosing
source savepoint. Salvage can also read a set that Zova does not open normally;
main and its stores can then differ by their last commit.
Host/context/request/row pointers cannot be retained.

The plugin may recover a valid subset or report a skip; it owns that decision.
For copy it writes only its destination namespace. The host preserves the
source data version, initializes/checks the recovered portable plugin and
validates ownership before committing the per-extension savepoint. Errors,
invalid results and rejected checks leave no metadata, partial tables or new
callbacks. A skipped copy is rolled back too. Earlier caller work survives.

Copy recovery is explicit and per extension; a successful earlier extension is
not made globally atomic with a later extension or external files. Salvage
commits its destination in several steps. Each step reaches main and the bound
stores completely or not at all, across a crash too, but the salvage as a whole
is not one transaction: if it stops early, the destination is incomplete, so
salvage again to a new path. Missing code or salvage hooks remain reported
skips, never guessed copies. Bundled `trgm` retains its native valid-subset
salvage and installed-data compatibility.

Backup/restore copies persistent metadata/private data, not code, local TEMP
markers or caches. Supply trusted compatible code on reopen. Every plugin must
account for source identity changes and validate its saved coverage after restore.

## Format transition

Open never upgrades format 11. Explicit copy-forward 11→12 adds tracking beside
existing vectors, assigns initial tracking identities and starts revision zero.
Existing database/store IDs, public IDs, native row keys, values, graph ordering,
payloads and extension data remain unchanged. Formats 9/10 retain their adjacent
steps. Object/graph payload schemas are unchanged. Version metadata advances last
inside each per-file migration transaction; interrupted set publication uses
the existing migration recovery protocol, not a cross-file WAL atomicity claim.
