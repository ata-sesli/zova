# Zova API stability

This document defines Zova's public contract. The `1.0.0` release established
the compatibility commitments below for 1.x, following the release-candidate
validation period.

The current `2.0.0-alpha.1` release is a preview of a new major version. Its API,
ABI and storage format may still change before 2.0.0. It keeps the commitments
below except where it breaks 1.x on purpose:

- The storage format is 16. A 1.x database must be migrated first.
- A new native file database is a CWAL set, on which `begin` is optimistic and a
  transaction can fail with `ZOVA_CONFLICT`. The plain-WAL option of create gives
  the locking of 1.x's WAL mode.
- The journal-mode API is gone, and a native database with a file outside WAL
  mode is refused.
- The C ABI is 2.0.0: request and result structs changed, so C code, extensions
  and plugins must be rebuilt.
- Binding a store under a kind and name that are already bound fails with
  `ZOVA_BOUND_STORE_EXISTS`; 1.x replaced the binding.
- On a CWAL set, a Zova write call or a savepoint call made while a query on the
  same handle is active outside a transaction fails with `ZOVA_MISUSE`. A SQL
  statement that writes is allowed there, is saved when it ends, and can fail with
  `ZOVA_CONFLICT`.
- Databases on network filesystems are refused.
- Intel macOS is not supported.
- The Go module path ends in `/v2`.

The [2.0.0-alpha.1 release notes](.github/release-notes/v2.0.0-alpha.1.md) list
every change, and [Migrating from Zova 1.x to 2.0](docs/migrating-to-2.0.md) says
what to do about each one and lists every removed symbol. Replication, prepared transactions, change tracking and online
index builds are alpha surfaces, described below.

The separate `zova-wasm` browser package was experimental from rc.3 through
1.4.0 and excluded from this commitment. From 1.5.0 it is a stable 1.x surface
with the exceptions named in [Browser package](#browser-package-zova-wasm).
JavaScript/TypeScript elsewhere in this document refers to the native `zova-js`
package.

## Supported public surfaces

The following capabilities are part of the stable 1.x contract wherever a
binding exposes them:

- database create, open, read-only open, in-memory create, close, backup,
  compact, in-place free-page reclaim, set-wide WAL checkpoints, restore, SQL
  execution, prepared statements, transactions, and savepoints;
- explicit format probing and copy-forward migration;
- transactional byte-key/byte-value storage and atomic batches;
- content-addressed objects, manifests, chunks, range reads, assembly,
  streaming writers, and chunking-policy selection;
- f32, f16, and i8 vector collections, exact search, candidates, and batches;
- public graph CRUD, batches, neighbors, degree, and directional walks;
- bundled extension lifecycle operations;
- same-process application notifications; and
- version, status, and diagnostic reporting.

Public names, argument meanings, status/error categories, ownership rules,
transaction semantics, deterministic ordering, and documented thread-safety
guarantees are compatibility commitments. Additive APIs may appear in 1.x.
Removing an API or changing accepted data, ownership, ordering, or successful
behavior requires a new major version unless the old behavior is a correctness
or safety defect.

## Binding boundary

The bindings intentionally differ where a low-level facility does not have an
idiomatic safe representation.

| Capability | Zig | C | Rust | Python | Go | JavaScript/TypeScript |
| --- | --- | --- | --- | --- | --- | --- |
| SQL, lifecycle, transactions, backup | Yes | Yes | Yes | Yes | Yes | Yes |
| In-memory databases | Yes | Yes | Yes | Yes | Yes | Yes |
| Format probe and migration | Yes | Yes | Yes | Yes | Yes | Yes |
| KV and notifications | Yes | Yes | Yes | Yes | Yes | Yes |
| Objects and exact vectors | Yes | Yes | Yes | Yes | Yes | Yes |
| Public graph CRUD and traversal | Yes | Yes | Yes | Yes | Yes | Yes |
| Opaque-key topology, payloads, scans, fresh build | Yes | Yes | Yes | Yes | Yes | Yes |
| Store create/bind/split/unbind management | Yes | Yes | Yes | Yes | Yes | Yes |
| Application-authored callbacks/extensions | Selected surfaces | Selected surfaces | SQL functions, linked plugins | SQL functions, linked plugins | SQL functions, linked plugins | SQL functions, linked plugins |
| Cross-file commit protocol (CWAL) | Yes | Yes | Yes | Yes | Yes | Yes |

The low-level opaque-key and fresh-build APIs are supported C ABI contracts,
not private implementation hooks. The safe Rust crate, the Python package,
the Go package, and the native JavaScript/TypeScript package expose every C
ABI function. In JavaScript the low-level surfaces are on the synchronous
`Database`; `AsyncDatabase` remains a queued subset.

Bound-store management (`zova_database_create_store`,
`zova_database_bind_store`, `zova_database_split_store`,
`zova_database_unbind_store`, `zova_database_relocate_stores`,
`zova_database_bound_store_info`, `zova_database_list_stores` and
`zova_database_store_view`) is part of the stable contract for the object,
vector and graph roles, and every native binding wraps it. The browser package
does not offer it: a named browser database is one file.

The cross-file commit protocol (CWAL, `zova_database_set_commit_protocol` and
`zova_database_commit_protocol`) is part of the stable contract from 2.0.0,
together with its statuses (see [Errors and statuses](#errors-and-statuses)).
Every native library supports it; on Windows it has
[limits of its own](docs/concurrency.md#cwal-on-windows). The browser package does not offer it.
`zova_database_commit_protocol` reports `ZOVA_COMMIT_PROTOCOL_CWAL` or
`ZOVA_COMMIT_PROTOCOL_PLAIN_WAL` on every native build.

Replication (`zova_database_enable_replication`,
`zova_database_disable_replication`, `_set_replication_options`,
`_replication_status`, `_remint_history`, `_history_position`,
`_read_envelope`, `_export_bootstrap`, `_acknowledge_standby`,
`_forget_standby` and
`_commit_token`, `zova_replication_token_position`, the `zova_producer` handle
and its `open`, `run`, `stop` and `close` calls, the `zova_standby` handle and
its `create`, `open`, `close`, `receive`, `apply`, `positions`,
`open_prepared_records`, `open_prepared_xids`, `wait` and `promote` calls, the statuses 100–109 and `zova replication`) is an alpha
surface in the 2.0 pre-releases; [Replication](docs/replication.md) describes
it. Names and
shapes may still change until 2.0.0-beta.1 freezes them. It needs CWAL, so the
platform limits above apply, and the browser package does not offer it. Every
native binding wraps it; in JavaScript, `AsyncDatabase` offers every database
call, `Producer.run` works on the worker thread pool, and `Standby` is
synchronous.

Eight C structs can gain fields in 2.x: `zova_replication_options`,
`zova_replication_status`, `zova_tracking_status`,
`zova_tracking_consumer_status`, `zova_index_build_options`,
`zova_index_build_progress`, `zova_index_build_status` and
`zova_prepared_resolution`. Each begins with `struct_size`. New fields go at
the end, 0 in a new input field selects the earlier behavior, and the size a
struct has in 2.0.0 stays accepted. Every other C struct keeps its layout.
`include/zova.h`, "Structs that can grow", has the full rule. Earlier 2.0
pre-releases had other layouts for these structs; code built against them must
be rebuilt.

Prepared transactions (`zova_database_begin_preparable`,
`_prepare_transaction`, `_resolve_prepared`, `_prepared_outcome`,
`_forget_prepared`, `_prepared_list` and the statuses 110–111) are an alpha
surface in the 2.0 pre-releases;
[Prepared transactions](docs/concurrency.md#prepared-transactions) describes
the participant contract. Names and shapes may still change until
2.0.0-beta.1 freezes them. They need CWAL, so the platform limits above
apply, and the browser package does not offer them. Every native binding
wraps them; in JavaScript, `AsyncDatabase` offers the calls that need no
transaction (resolve, outcome, forget and list). A prepare and a resolution
that succeed also report a replication token in one of three states
(`ZOVA_PREPARED_TOKEN_NOT_REPLICATED`, `_AVAILABLE`, `_UNAVAILABLE`).
Unavailable is not a failure or an abort: the call's own result stands.
Available alone proves no standby receipt. A binding that receives a state it
does not know fails with its unknown-code error, which says that the native
call completed; it never reports the state as not replicated.

Change tracking (`zova_database_track_table`, `_untrack_table`,
`_set_tracking_budgets`, `_register_tracking_consumer`,
`_unregister_tracking_consumer`, `_tracking_consumer_expiry`,
`_read_tracking_page`, `_acknowledge_tracking`, `_maintain_tracking`,
`_reset_tracking` and `_tracking_status`, `zova_tracking_page_free`,
`zova_tracking_status_free`, the statuses 113–119 and
`zova tracking status`) is an alpha surface in the 2.0 pre-releases;
[Change tracking](docs/change-tracking.md) describes it. Names and shapes may
still change until 2.0.0-beta.1 freezes them. Every native build offers it,
on plain WAL and CWAL; the browser package does not. Every native binding
wraps it; in JavaScript, `AsyncDatabase` offers every call. Cursors are
opaque bytes: their contents are not part of the contract.

Online index builds (`zova_database_start_index_build`,
`_resume_index_build`, `_cancel_index_build` and `_list_index_builds`,
`zova_index_build_step`, `_cancel`, `_get_progress`, `_get_violation`,
`_violation_free` and `_destroy`, `zova_index_build_list_free`, the statuses
120–122 and `zova index build|resume|cancel|status`) are an alpha surface in
the 2.0 pre-releases; [Online index builds](docs/online-index.md) describes
them. Names and shapes may still change until 2.0.0-beta.1 freezes them.
Every native build offers them, on plain WAL and CWAL, for tables of main
only; the browser package does not. Every native binding wraps them; in
JavaScript, `AsyncDatabase` offers every call and steps a build on the worker
thread pool.

## Errors and statuses

- C status numbers and their meanings are stable throughout 1.x. New statuses
  may be added; existing values are not renumbered.
- Bindings preserve the underlying Zova status category when they return a
  language-native error or exception.
- Invalid pointers, lengths, capacities, enum values, UTF-8, and malformed
  requests fail before authoritative mutation where documented.
- Batch operations are atomic. They either own a transaction or use an internal
  savepoint when joining a caller transaction.
- Migration-required, unsupported-future, unsupported-legacy, and
  no-migration-path are distinct outcomes.
- A write from a stale WAL read view is `ZOVA_BUSY_SNAPSHOT`, distinct from
  `ZOVA_BUSY` since 1.6.0. `docs/concurrency.md` states, per lock error,
  whether the call waits for the busy timeout, whether the transaction stays
  open, and whether to retry the call or the whole transaction.
- From 2.0.0 each CWAL status has one meaning and one reaction:
  - `ZOVA_COMMIT_SET_BROKEN` (39): a member the call needs is fenced by a
    cross-file commit that failed or died after part of it had published, and
    recovery could not clear the fence for this call. Roll back and retry the
    transaction; the next transaction that needs the member recovers it while
    other handles stay open. If the status persists, close every handle of the
    set, then reopen.
  - `ZOVA_COMMIT_SET_NEEDS_REPAIR` (40): CWAL found a state it cannot resolve
    alone. Do not retry the same call. If a read-only open failed, open the set
    read-write once, with no other handle open. If the message names prepared
    transactions of another installation, resolve them on the original
    installation. If it names a prepare file in `<main>-prep/` that is damaged
    or missing, restore the file. Otherwise do what the message says, or run `zova salvage`;
    salvage drops prepared transactions, so never use it for those two cases.
  - `ZOVA_MEMBER_OWNED` (41): the file belongs to another set, has more than
    one hard link, or (after an unbind) a reader of the old set still holds
    it. Close the other set's handles, or remove the extra link.
  - `ZOVA_UNSUPPORTED_FILESYSTEM` (42): the location is a network filesystem,
    at create, open (read-only too), bind, store creation or the migration
    destination. The message names the directory and filesystem. Use a local
    filesystem.
  - `ZOVA_READ_ONLY` (14) from create, bind, store creation or migrate: the
    directory or medium is read-only. From open: the database is on a
    read-only directory or medium and cannot be opened there (a file the
    reader needs is missing, or a `-wal` needs recovery); the message says
    which. Otherwise such an open succeeds as a read-only handle, which
    `zova_database_is_read_only` reports.
  - `ZOVA_CONFLICT` (43): a multi-writer CWAL transaction was aborted because
    it conflicted with another writer. Later statements return it until the
    rollback, which succeeds. Retry the whole transaction; Zova never replays
    caller code. A begin or a write that returns it because a query of an
    ended transaction is still open has started nothing: finish or close that
    query, then retry (`docs/concurrency.md`). It is distinct from `ZOVA_BUSY` and `ZOVA_BUSY_SNAPSHOT`.
  - `ZOVA_BUSY` (10) from a CWAL open: the set has no free read-write slot
    (64 read-write handles are open), or a protocol switch or repair holds
    it. Open read-only, or retry after a writer closes.
  - `ZOVA_MIGRATION_REQUIRED` (35) from open: an older, migratable storage
    format, such as any 1.x database. Run `zova migrate`.
  - `ZOVA_BOUND_STORE_LIMIT` (64): the database already has 30 bound stores.
    Unbind a store first; retrying the same bind does not help.
  - Replication statuses (alpha, numbered 100–109):
    `ZOVA_REPLICATION_BACKPRESSURE` (100), `_HISTORY_INVALIDATED` (101),
    `_HISTORY_UNAVAILABLE` (102), `_HISTORY_DISCONTINUITY` (103),
    `_HISTORY_MISMATCH` (104), `_ENVELOPE_NOT_READY` (105),
    `_ENVELOPE_OUT_OF_ORDER` (106), `_NEEDS_BOOTSTRAP` (107), `_STANDBY` (108:
    a read-write open of a standby; open it read-only) and
    `_ENVELOPE_CORRUPT` (109: a damaged envelope; fetch it again). The header
    documents the reaction to each one.
  - Prepared-transaction statuses (alpha, numbered 110–111):
    `ZOVA_PREPARED_ID_IN_USE` (110: the id is held or recorded; ids are never
    reused) and `ZOVA_PREPARED_MEMBER_CHANGED` (111: a commit resolution, or
    an enable of replication, found a store the prepared transaction writes
    changed since its prepare; an invariant violation, not a retryable
    conflict, and the transaction stays prepared; an abort fails with it only
    if the member that records the abort is another store). 112 is reserved and never
    used again: earlier 2.0 pre-releases returned it for a prepare on a
    replication-enabled set.
  - Change-tracking statuses (alpha, numbered 113–119):
    `ZOVA_TRACKING_BACKPRESSURE` (113: a write passed a hard limit; the
    statement was undone, the transaction stays open), `_EXPIRED` (114),
    `_INCARNATION_CHANGED` (115: a stale cursor or consumer), `_NOT_TRACKED`
    (116), `_ALREADY_TRACKED` (117), `_CONSUMER_NOT_FOUND` (118) and
    `_ORPHANED` (119: the table was dropped). `docs/change-tracking.md`
    documents the reaction to each one.
  - Online index build statuses (alpha, numbered 120–122):
    `ZOVA_INDEX_CHANGED` (120: the build's index was dropped, replaced or
    renamed, or another execution of the build won), `ZOVA_INDEX_BUILD_EXPIRED`
    (121: the execution spent its snapshot budget; the build is resumable)
    and `ZOVA_INDEX_EXISTS` (122: an index or table of the name exists).
    `docs/online-index.md` documents the reaction to each one.

  Each reaches the caller with a message: SQLite's, recorded when the call
  failed, or a fixed Zova message when SQLite reported nothing.

## Ownership and lifetimes

- C request inputs are borrowed for the duration of the call unless a specific
  API states otherwise.
- C outputs described as owned must be released with their matching Zova free
  function. Free functions are safe for zeroed outputs and are idempotent where
  documented.
- Database, statement, writer, subscription, and fresh-build handles have
  explicit terminal operations. A pointer is invalid after successful terminal
  cleanup.
- Opaque graph keys are database-local identities. They are not portable public
  IDs and remain valid only for the lifetime of their underlying row. A split,
  a backup, a compact and a restore keep them. `zova salvage` does not: it
  inserts the rows again, so read the keys anew from a salvaged database.
- High-level bindings copy native diagnostics and owned results before another
  serialized call can replace native scratch storage.

## Transactions and notifications

SQLite remains the transaction engine. On a plain-WAL database, Zova helpers
preserve normal SQLite commit, rollback, savepoint, busy, and locking behavior. A
CWAL set adds locks and statuses of its own; see
[Cross-file commit protocol](docs/concurrency.md#cross-file-commit-protocol).

Synchronous object mutations are operation-atomic and join a caller-owned
transaction. `putObject`, `putObjectWithOptions`, chunk writes, object
assembly, and `deleteObject` own a `begin immediate` transaction when no
transaction is active, and otherwise take an internal savepoint. A failure
undoes only that operation's own chunks, manifests, and metadata; the caller
transaction is never committed or rolled back on its behalf, and earlier caller
work in the same transaction survives.

The streaming `ObjectWriter` is the documented exception. It holds no
transaction across `write` calls, so a main-store object writer used inside an
active caller transaction still fails with `ZOVA_OBJECT_TRANSACTION_ACTIVE`.
Its contract and lifetime are unchanged, and a bound object store still allows
the writer inside caller transactions.

Notifications are explicit, same-process, in-memory events attached to one open
database handle, or shared by every handle of one pool. They are delivered only
after the owning transaction commits.
Rollback discards pending events; savepoint rollback discards inner events;
savepoint release preserves them for the outer transaction. They are not a
cross-process log, durable queue, replication stream, or automatic change feed.

Raw SQL transaction scopes are rejected for notification publication when Zova
cannot track their lifetime. Each subscription has the documented bounded queue
and overflow report behavior.

`zova_database_has_changed` reports whether any member of a database set
committed since the previous call on the same handle, including commits by other
handles and other processes. The first call on a handle reports a change.

## Scoped helper cleanup

A scoped transaction or savepoint helper unwinds its scope on every exit path.
Returning an error rolls back. A panic unwinding the closure also rolls back
before the helper releases its connection lock, and then propagates unchanged.
Cleanup never panics and never re-acquires the lock to discard the scope.

Cleanup applies to unwinding panics only. `panic = "abort"` profiles and process
termination are outside this contract; the native connection is then reclaimed by
SQLite's own crash recovery.

If a rollback itself fails, the connection's transaction state is unknown and
that handle is retired: subsequent calls on it fail with a documented error
instead of silently continuing on possibly-open work. Drop the handle and open a
new one.

## Thread safety

One C database handle may be called from multiple threads, but calls on that
handle are serialized. Child handles share the same serialization boundary.
This is safety, not parallel execution. Use separate database handles for true
concurrent SQLite work. A pool (`Pool` in Zig, `zova_pool` in C) owns
writer handles (one on plain WAL, up to 64 on a CWAL set) and N read-only
reader handles and hands each to one caller at a time; see
[Concurrency](docs/concurrency.md#pool-writers-and-readers).

Language bindings may impose a stricter policy. Rust's single-owner `Database`
is not `Send` or `Sync`; `SharedDatabase` is the explicit serialized shared
surface. JavaScript `AsyncDatabase` queues work FIFO. Binding documentation is
authoritative for these stricter rules.

## Extensions

The bundled-extension lifecycle, manifest validation, ABI minimum enforcement,
and extension records are supported. Extension minimum ABI values use numeric
`major.minor.patch`; the release reports numeric ABI components `2.0.0` and
the full release identity `2.0.0-alpha.1` separately.

In published 1.0.0/1.1.0, the experimental bundle-producer CLI and
application-authored callback surfaces are outside the stable authoring contract.
Dynamic native extensions run in-process and retain their documented trust and
platform boundaries.

The portable plugin descriptor and explicit extension-data upgrade APIs are
included in 1.0.0; authoring in those releases remains experimental as above.
Those historical 1.0.0/1.1.0 guarantees do not include generated-C dynamic loading
or high-level bundle-selection wrappers. The 1.2.0 authoring contract
targets the versioned common C descriptor, negotiated host services, typed SQL
operations and documented lifecycle/ownership rules. Zig helpers use the same
C layouts, not a separate plugin ABI. Legacy Zig bundle production, algorithm
reference implementations and high-level callback-authoring wrappers are not
promoted to stable APIs merely by inclusion in the repository.
The [authoring support matrix](docs/extension-authoring.md#support-and-compatibility)
separates current support from earlier release guarantees.

## Zig implementation state and raw SQLite access

The supported Zig application surface consists of documented operations and
documented input/result types. Accessibility of a field in the exported
`Database` struct does not make that field a supported application interface.
Its field layout, cache state, notification hub, bound-store bookkeeping, and
registry storage are implementation details. Applications must use the methods
rather than construct, replace, or mutate that state directly. Internal fields
may change as implementation evolves; this is a documentation boundary, not
an assertion that Zig enforces field privacy.

`takeErrorDetail(err)` returns the explanation Zova recorded for the last error
on the calling thread, if that error is `err`: the text that the C ABI gives as
the error's message. The wording is not a contract; the error itself is.

The currently accessible `sqlite_db` connection is an advanced escape hatch,
not a promise to preserve the `Database` representation. Prefer Zova's `exec`,
`prepare`, transaction helpers, and subsystem methods. Low-level access must
not modify private storage, close or replace the connection, manage Zova's
attachments, or bypass its notification/transaction bookkeeping. It does not
inherit the C handle's serialization guarantees. This boundary does not remove
the separately exported `sqlite` wrapper or change existing function signatures.

## Maintenance connection modes

Maintenance APIs remain available under their existing names. They are advanced
operations with narrower usage contracts, not interchangeable alternatives to
normal `open`/`openWithOptions`:

| Operation | Intended use and restrictions |
| --- | --- |
| `openForExtensionInspection` / `openForExtensionInspectionWithExtensions` | Read-only inspection of core schema and installed extension metadata; installed extension code/checks/SQL hooks are not automatically required or run. Do not assume ordinary extension initialization occurred. |
| `openForExtensionUpgradeWithExtensions` / C `zova_database_open_for_extension_upgrade` and `zova_database_open_for_extension_upgrade_with_plugins` | Explicit extension maintenance without normal installed-hook initialization. Upgrade, close, and reopen normally before application use; no implicit upgrade occurs. |
| `openForObjectStoreManagement` / `openForObjectStoreManagementWithExtensions` | Repair or replace bound-store metadata by opening only the main file. Object/vector/graph operations do not access the configured external stores through this handle. Close and reopen normally after maintenance. Plain-WAL databases only: a CWAL set fails with `UnsupportedZovaVersion`. |
| `unknownExtensionStorage` | Diagnose extension-private storage without a registered installed owner; not an application-data enumeration API. |
| `registerExtensionSqlForDiagnostics` | Explicitly register the SQL facilities needed for extension diagnostics. This does not turn an inspection handle into a normally initialized application connection. |

Use ordinary open methods for application CRUD. These restrictions document
existing modes; they do not introduce new runtime access controls or rename APIs.

## Public profiling contracts

Public graph-walk and fresh-build profiling interfaces are distinct from
private benchmark instrumentation. Their existing C symbols, request/result
layouts, field types, units, and documented meanings remain compatibility
commitments. Calling them diagnostic does not permit an ABI-breaking change.

- Fields ending in `_ms` report elapsed milliseconds for their named scope,
  not CPU time or a performance guarantee. Instrumentation affects execution.
- Row/result/expansion counters count the named events. Bind/prepare/statement
  counters describe actual execution work, not logical input cardinality; an
  optimization may reduce them without changing query results.
- A stage that is not executed contributes zero. A measured stage may also
  report zero because of timer resolution. Zero alone is not a cache-hit flag.
- Existing structures have no general availability flag. A new unavailable
  measurement must not silently be encoded as zero, NaN, or a negative value.
  If availability or a new stage model cannot be expressed compatibly, add a
  separately specified interface with explicit availability/versioning.
- Cached operations still account for work performed within the existing named
  scope. For example, adjacency preparation currently includes statement setup
  and constant binding, not only SQL compilation; a cache hit does not imply
  that this entire scope must be zero.
- Totals and component scopes are not universally additive. Fresh-build graph
  subphases sit within graph work, and public graph-walk bookkeeping includes
  residual traversal time and cleanup rather than an independently timed
  allocator-only measurement. Do not sum every field to estimate wall time.
- Interpret complete profiles only after a successful call. Error-path values
  are not a complete or comparable sample unless explicitly documented otherwise.

Preserve these meanings as implementations change. Do not relabel an existing
field to describe a different operation, append fields to an unversioned C
output struct in place, or remove a profiling function. New incompatible
measurement models require an additive interface or a major-version decision.
Compare profiled runs with equivalent instrumentation; use unprofiled calls
for authoritative application performance measurements.

## Browser package (`zova-wasm`)

From 1.5.0, `zova-wasm` keeps these commitments throughout 1.x:

- **API.** The declarations in `bindings/wasm/api/index.d.ts` are the public
  surface. They follow native `zova-js` names, argument shapes and results, as
  mapped in the [parity table](bindings/wasm/README.md#native-api-parity).
  Changes within 1.x are additions. CI fails when the emitted declarations
  differ from that file, or when a `zova-js` name has no row in the table.
- **Calls.** Every database method returns a promise. Each database owns one
  dedicated worker, and its calls run in request order.
- **Errors.** Failures reject with `ZovaError`: `code` is the status name and
  `status` its number, the same values as the C ABI and `zova-js`.
  `ZovaWasmError` and `statusCode` remain as deprecated aliases throughout 1.x.
- **Storage and ownership.** A persistent name matches
  `^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$`. Its database lives in the origin's
  private file system (OPFS) in the directory `.zova-<name>`; a
  `.zova-<name>.pending` entry marks an import or copy in progress. One owner
  holds a name at a time through the Web Lock `zova:opfs:<name>`, requested
  without waiting; a second opener rejects with `ZOVA_BUSY`. Applications must
  not change those entries or take that lock. Files inside the directory are
  implementation details.
- **Browsers.** Chromium-based desktop browsers, version 149 or later, and
  desktop Firefox, version 155 or later, in a secure context with module
  workers, Web Locks and OPFS synchronous access handles. Releases are tested
  in Helium (Chromium 149), Playwright Chromium (153) and Playwright Firefox
  (155). Safari, WebKit, mobile and private browsing are not qualified.

Named exceptions to native parity, each a browser constraint:

- Calls that take a file path in `zova-js` take a persistent name.
- There are no run-time extension bundles, trust store or `LinkedPlugin`;
  plugins are linked into a custom module at build time.
- SQL functions are `{ module, export }` worker modules, because SQLite calls
  them synchronously inside the worker.
- One connection per name at a time; a database is not shared between
  workers or tabs. Notifications stay within one worker.
- The browser package does not create or bind stores, and a named browser
  database is one file, so a database with bound stores cannot be migrated
  (`ZOVA_BOUND_STORE_INVALID`).
- `Step` is a constant object rather than a TypeScript enum,
  `parameterCount` is a property, and `Statement.close()` is `finalize()`.

The worker message protocol, the `channel`, `runtime` and `worker` modules,
bridge operation numbers, and real quota, crash and performance behavior beyond
the tested cases are not public contracts.

## Not public contracts

Private `_zova_*` tables, indexes, query plans, generated private integer keys
other than explicitly returned opaque keys, private benchmark counters, TEMP tables,
and internal cache sizes are implementation details. Applications must not read
or modify private storage directly.

Human-readable CLI diagnostics are not a machine protocol. Use documented JSON
output or library APIs where available.

## Storage compatibility

API stability does not mean every release opens every file directly. The
separate [storage compatibility contract](docs/storage-compatibility.md) governs
format probing and explicit migration. Zova never migrates silently.
