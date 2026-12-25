use crate::bound_store::{
    bind_named_store_raw, bind_store_raw, bound_named_store_raw, bound_store_raw, list_stores_raw,
    split_named_store_raw, split_store_raw, unbind_named_store_raw, unbind_store_raw,
    BoundStoreInfo, SplitStoreCounts, StoreEntry, StoreKind, StoreRole,
};
use crate::database::{
    backup_flags, compact_flags, create_with_options_raw, cstring, empty_message,
    open_with_extensions_raw, open_with_plugins_raw, path_to_cstring, reclaim_request,
    reclaimed_members, restore_flags, take_message, BackupOptions, CompactOptions, CreateOptions,
    LinkedPlugin, OpenMode, ReclaimOptions, ReclaimedMember, RestoreOptions,
};
use crate::error::{Error, Result, Status};
use crate::extension::{
    check_extension_raw, check_extensions_raw, drop_extension_raw, extension_info_raw,
    extension_rebuild_raw, extension_upgrade_raw, install_extension_raw, list_extensions_raw,
    ExtensionInfo,
};
use crate::fresh_build::{FreshBuildResult, FreshSession, FreshValue};
use crate::graph::{
    create_graph_raw, delete_graph_edge_raw, delete_graph_edges_raw, delete_graph_node_raw,
    delete_graph_nodes_raw, delete_graph_raw, get_graph_edge_raw, get_graph_node_raw,
    graph_degree_raw, graph_info_raw, graph_neighbors_raw, graph_walk_raw, has_graph_edge_raw,
    has_graph_node_raw, has_graph_raw, list_graphs_raw, put_graph_edge_raw, put_graph_edges_raw,
    put_graph_node_raw, put_graph_nodes_raw, GraphDegreeOptions, GraphEdge, GraphEdgeInput,
    GraphInfo, GraphNeighbor, GraphNeighborsOptions, GraphNode, GraphNodeInput, GraphWalkItem,
    GraphWalkOptions,
};
use crate::graph_keyed::{
    build_fresh_graph_keyed_raw, build_fresh_graph_prepared_keyed_with_payloads_raw,
    get_graph_edge_payloads_raw, get_graph_edges_keyed_raw, get_graph_nodes_keyed_raw,
    graph_degrees_keyed_raw, graph_neighbors_keyed_raw, graph_scan_raw,
    graph_walk_direction_profiled_raw, graph_walk_direction_raw, put_graph_edges_keyed_raw,
    put_graph_nodes_keyed_raw, replace_graph_edge_payloads_raw, GraphEdgePayloadReplacement,
    GraphFreshEdgeInput, GraphFreshEdgePayloadInput, GraphFreshKeys, GraphFreshNodeInput,
    GraphKeyedDegreeOptions, GraphKeyedEdge, GraphKeyedNeighbor, GraphKeyedNode, GraphScanOptions,
    GraphScanPage, GraphWalkDirectionOptions, GraphWalkProfile,
};
use crate::kv::{
    kv_clear_namespace_raw, kv_compare_and_delete_raw, kv_compare_and_put_raw, kv_count_raw,
    kv_delete_many_raw, kv_delete_raw, kv_get_many_raw, kv_get_raw, kv_put_if_absent_raw,
    kv_put_many_raw, kv_put_raw, kv_scan_raw, KvEntry, KvScanOptions, KvScanPage,
};
use crate::notification::{
    empty_notification, listen_raw, notify_raw, take_notification, Notification,
};
use crate::object::{
    empty_buffer, empty_manifest, from_c_object_id, take_buffer, take_manifest, ObjectChunkId,
    ObjectCompression, ObjectId, ObjectManifest, ObjectManifestChunk, ObjectPutOptions,
};
use crate::progress::{Progress, ProgressBridge};
use crate::sql_function::{register_function_raw, SqlFunctionFlags, SqlFunctionResult, SqlValue};
use crate::statement::{ColumnType, Step};
use crate::vector::{
    candidate_ptrs, delete_vectors_raw, empty_collection_info, empty_search_results, empty_vector,
    search_vectors_multi_i8_raw, take_collection_info, take_collection_list, take_search_results,
    take_vector, vector_inputs, Vector, VectorCollectionInfo, VectorCollectionOptions, VectorInput,
    VectorMultiI8SearchOptions, VectorSearchResult, VectorValues,
};
use crate::wal::{checkpointed_members, CheckpointMode, CheckpointedMember, CommitProtocol};
use crate::{
    ExtensionOptions, GraphFreshEdgePayloadInput as FreshEdgeInput,
    GraphFreshNodeInput as FreshNodeInput, OpenOptions,
};
use std::cell::Cell;
use std::ffi::CStr;
use std::fmt;
use std::marker::PhantomData;
use std::ops::ControlFlow;
use std::path::Path;
use std::ptr::{self, NonNull};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, TryLockError};

/// One execution of an online index build on a [`SharedDatabase`]; see
/// [`crate::IndexBuild`]. It keeps the shared handle open until dropped, and
/// dropping it never cancels the build. Steps take the handle's lock, so
/// other calls on the handle wait while a step runs; they run before the next
/// step.
pub struct SharedIndexBuild {
    raw: crate::index_build::RawIndexBuild,
    inner: Arc<SharedDatabaseInner>,
    _not_sync: PhantomData<Cell<()>>,
}

/// Active fresh-build session on a [`SharedDatabase`].
///
/// While it is active, every other call on the shared handle fails. Dropping
/// an unfinished session rolls it back.
pub struct SharedFreshBuild {
    inner: Arc<SharedDatabaseInner>,
    session: FreshSession,
}

/// Cloneable, thread-safe Rust wrapper for one serialized Zova database handle.
///
/// A `SharedDatabase` is safe to use from multiple Rust threads, but calls on
/// one handle still execute one at a time. Open multiple database handles when
/// you need real SQLite concurrency.
#[derive(Clone)]
pub struct SharedDatabase {
    inner: Arc<SharedDatabaseInner>,
}

/// Owned prepared statement tied to a [`SharedDatabase`].
///
/// Dropping it while a write still has rows to return (`RETURNING`) commits
/// that write, and an error of the commit is lost. Step it until
/// [`crate::Step::Done`], or call `reset`, to see the error.
pub struct SharedStatement {
    raw: Option<NonNull<zova_sys::zova_statement>>,
    database: Arc<SharedDatabaseInner>,
    _not_sync: PhantomData<Cell<()>>,
}

/// Owned streaming object writer tied to a [`SharedDatabase`].
pub struct SharedObjectWriter {
    raw: Option<NonNull<zova_sys::zova_object_writer>>,
    database: Arc<SharedDatabaseInner>,
    _not_sync: PhantomData<Cell<()>>,
}

/// Owned sequential object reader tied to a [`SharedDatabase`].
pub struct SharedObjectReader {
    raw: Option<NonNull<zova_sys::zova_object_reader>>,
    database: Arc<SharedDatabaseInner>,
    _not_sync: PhantomData<Cell<()>>,
}

/// Seekable, verified object reader tied to a [`SharedDatabase`]. It behaves
/// like [`crate::ObjectSeekableReader`] and implements [`std::io::Read`] and
/// [`std::io::Seek`].
pub struct SharedObjectSeekableReader {
    raw: Option<NonNull<zova_sys::zova_object_seekable_reader>>,
    database: Arc<SharedDatabaseInner>,
    size: u64,
    position: u64,
    _not_sync: PhantomData<Cell<()>>,
}

/// Owned notification subscription tied to a [`SharedDatabase`].
pub struct SharedSubscription {
    raw: Option<NonNull<zova_sys::zova_subscription>>,
    database: Arc<SharedDatabaseInner>,
    _not_sync: PhantomData<Cell<()>>,
}

/// Scoped exclusive access to one shared database handle.
///
/// The guard keeps the Rust mutex for the lifetime of the closure passed to
/// `SharedDatabase::with_exclusive`, `transaction`, or `transaction_immediate`.
pub struct SharedDatabaseGuard<'db> {
    inner: &'db SharedDatabaseInner,
    _guard: MutexGuard<'db, ()>,
}

/// Prepared statement that borrows an exclusive shared-database guard.
///
/// Dropping it while a write still has rows to return (`RETURNING`) commits
/// that write, and an error of the commit is lost. Step it until
/// [`crate::Step::Done`], or call `reset`, to see the error.
pub struct SharedGuardStatement<'db> {
    raw: Option<NonNull<zova_sys::zova_statement>>,
    inner: &'db SharedDatabaseInner,
    _guard: PhantomData<&'db mut SharedDatabaseGuard<'db>>,
}

pub(crate) struct SharedDatabaseInner {
    raw: NonNull<zova_sys::zova_database>,
    mutex: Mutex<()>,
    /// Held by the one caller next in line for `mutex`. The mutex is not
    /// fair: a thread that unlocks and locks it again at once beats the
    /// waiter it woke. [`Self::lock_in_turn`] waits behind a caller that
    /// waits.
    turn: Mutex<()>,
    /// Set when a transaction or savepoint could not be unwound during
    /// panic cleanup. The native transaction state is then unknown, so the
    /// handle is never used for further work.
    cleanup_failed: AtomicBool,
    /// Set for a store view ([`SharedDatabase::store_view`]): `raw` is the
    /// view, and the parent's lock and cleanup state guard it.
    parent: Option<Arc<SharedDatabaseInner>>,
}

/// Unwind-safe cleanup for one caller-owned transaction or savepoint scope.
///
/// The scope is armed once it opens and disarmed only after the scope reaches a
/// terminal state. If a panic unwinds the caller before that happens, dropping
/// this guard rolls the scope back while the exclusive connection lock is still
/// held, so pending writes and writer locks never survive the unwind. Dropping
/// an armed guard never panics and never re-locks the connection.
struct ScopeCleanup<'db> {
    inner: &'db SharedDatabaseInner,
    name: Option<&'db str>,
    /// Whether the scope started its transaction, so nothing of it may stay
    /// open.
    owned: bool,
    armed: bool,
}

impl<'db> ScopeCleanup<'db> {
    fn transaction(inner: &'db SharedDatabaseInner) -> Self {
        Self {
            inner,
            name: None,
            owned: true,
            armed: true,
        }
    }

    fn savepoint(inner: &'db SharedDatabaseInner, name: &'db str, owned: bool) -> Self {
        Self {
            inner,
            name: Some(name),
            owned,
            armed: true,
        }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for ScopeCleanup<'_> {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        self.armed = false;

        let result = match self.name {
            None => self.inner.rollback_locked(),
            Some(name) => {
                // A savepoint rollback can itself fail; releasing afterwards is
                // best effort because the scope is already being abandoned.
                let rolled_back = self
                    .inner
                    .savepoint_locked(name, zova_sys::zova_database_rollback_to_savepoint);
                let released = self
                    .inner
                    .savepoint_locked(name, zova_sys::zova_database_release_savepoint);
                // A write left running blocks the release, and a `Conflict`
                // waits for a rollback.
                if self.owned && matches!(self.inner.in_transaction_locked(), Ok(true)) {
                    self.inner.rollback_locked()
                } else {
                    rolled_back.and(released)
                }
            }
        };
        if result.is_err() {
            self.inner.record_cleanup_failure();
        }
    }
}

// Safety: the C ABI serializes one `zova_database` handle internally. The Rust
// mutex adds a stronger binding-level rule: the FFI call and immediate
// last-error copy happen under one Rust lock, and the raw handle is closed only
// when the last Arc-held shared database, statement, or writer is dropped.
unsafe impl Send for SharedDatabaseInner {}
unsafe impl Sync for SharedDatabaseInner {}

// Safety: methods require `&mut self`, the raw statement is used only while the
// parent database lock is held, and the parent Arc keeps the native handle alive.
unsafe impl Send for SharedStatement {}

// Safety: methods require `&mut self`, the raw writer is used only while the
// parent database lock is held, and the parent Arc keeps the native handle alive.
unsafe impl Send for SharedObjectWriter {}

// Safety: methods require `&mut self`, the raw reader is used only while the
// parent database lock is held, and the parent Arc keeps the native handle alive.
unsafe impl Send for SharedObjectReader {}

// Safety: methods require `&mut self`, the raw reader is used only while the
// parent database lock is held, and the parent Arc keeps the native handle alive.
unsafe impl Send for SharedObjectSeekableReader {}

// Safety: methods require `&mut self`, and the parent Arc keeps the native
// database handle alive while receive/close serialize through the Rust mutex.
unsafe impl Send for SharedSubscription {}

impl SharedDatabase {
    pub fn create(path: impl AsRef<Path>) -> Result<Self> {
        Self::open_or_create(path, true)
    }

    /// Create with explicitly selected, previously trusted native bundles.
    pub fn create_with_extensions(
        path: impl AsRef<Path>,
        extensions: &ExtensionOptions,
    ) -> Result<Self> {
        Self::from_raw(open_with_extensions_raw(
            path.as_ref(),
            OpenMode::Create,
            OpenOptions::default(),
            extensions,
        )?)
    }

    /// Open with selected native bundles. All cloned and child handles retain
    /// the native registry and libraries through the shared connection.
    pub fn open_with_extensions(
        path: impl AsRef<Path>,
        options: OpenOptions,
        extensions: &ExtensionOptions,
    ) -> Result<Self> {
        Self::from_raw(open_with_extensions_raw(
            path.as_ref(),
            OpenMode::Open,
            options,
            extensions,
        )?)
    }

    /// Create a new database with creation-time settings such as page size.
    pub fn create_with_options(path: impl AsRef<Path>, options: CreateOptions) -> Result<Self> {
        Self::from_raw(create_with_options_raw(path.as_ref(), options)?)
    }

    /// Create with selected bundles plus plugins linked into this process.
    pub fn create_with_plugins(
        path: impl AsRef<Path>,
        extensions: &ExtensionOptions,
        plugins: &[LinkedPlugin],
    ) -> Result<Self> {
        Self::from_raw(open_with_plugins_raw(
            path.as_ref(),
            OpenMode::Create,
            OpenOptions::default(),
            extensions,
            plugins,
        )?)
    }

    /// Open with selected bundles plus plugins linked into this process.
    pub fn open_with_plugins(
        path: impl AsRef<Path>,
        options: OpenOptions,
        extensions: &ExtensionOptions,
        plugins: &[LinkedPlugin],
    ) -> Result<Self> {
        Self::from_raw(open_with_plugins_raw(
            path.as_ref(),
            OpenMode::Open,
            options,
            extensions,
            plugins,
        )?)
    }

    /// Open for extension maintenance without running installed hooks; see
    /// [`Database::open_for_extension_upgrade`](crate::Database::open_for_extension_upgrade).
    pub fn open_for_extension_upgrade(
        path: impl AsRef<Path>,
        options: OpenOptions,
        extensions: &ExtensionOptions,
    ) -> Result<Self> {
        Self::from_raw(open_with_extensions_raw(
            path.as_ref(),
            OpenMode::ExtensionUpgrade,
            options,
            extensions,
        )?)
    }

    pub fn open_for_extension_upgrade_with_plugins(
        path: impl AsRef<Path>,
        options: OpenOptions,
        extensions: &ExtensionOptions,
        plugins: &[LinkedPlugin],
    ) -> Result<Self> {
        Self::from_raw(open_with_plugins_raw(
            path.as_ref(),
            OpenMode::ExtensionUpgrade,
            options,
            extensions,
            plugins,
        )?)
    }

    /// Create a new fully initialized volatile in-memory database.
    ///
    /// The database never creates database, WAL, or journal files, is isolated
    /// from every other in-memory database, and is reclaimed when the last
    /// clone is dropped.
    pub fn create_memory() -> Result<Self> {
        let mut db = ptr::null_mut();
        let mut message = empty_message();
        let request = zova_sys::zova_database_create_memory_request {
            out_db: &mut db,
            out_error_message: &mut message,
        };
        let status = unsafe { zova_sys::zova_database_create_memory(&request) };
        if status != zova_sys::ZOVA_OK {
            return Err(Error::from_status(status, take_message(&mut message)));
        }
        Self::from_raw(db)
    }

    pub fn open(path: impl AsRef<Path>) -> Result<Self> {
        Self::open_or_create(path, false)
    }

    pub fn open_with_options(path: impl AsRef<Path>, options: OpenOptions) -> Result<Self> {
        let path = path_to_cstring(path.as_ref())?;
        let mut db = ptr::null_mut();
        let mut message = empty_message();
        let flags = if options.read_only {
            zova_sys::ZOVA_OPEN_READ_ONLY
        } else {
            0
        };
        let request = zova_sys::zova_database_open_options_request {
            path: path.as_ptr(),
            flags,
            busy_timeout_ms: options.busy_timeout_ms,
            out_db: &mut db,
            out_error_message: &mut message,
        };
        let status = unsafe { zova_sys::zova_database_open_with_options(&request) };
        if status != zova_sys::ZOVA_OK {
            return Err(Error::from_status(status, take_message(&mut message)));
        }
        Self::from_raw(db)
    }

    pub fn convert_sqlite_to_zova(
        source: impl AsRef<Path>,
        destination: impl AsRef<Path>,
    ) -> Result<()> {
        let source = path_to_cstring(source.as_ref())?;
        let destination = path_to_cstring(destination.as_ref())?;
        let mut message = empty_message();
        let request = zova_sys::zova_convert_sqlite_to_zova_request {
            source_path: source.as_ptr(),
            dest_path: destination.as_ptr(),
            out_error_message: &mut message,
        };
        let status = unsafe { zova_sys::zova_convert_sqlite_to_zova(&request) };
        if status == zova_sys::ZOVA_OK {
            return Ok(());
        }
        Err(Error::from_status(status, take_message(&mut message)))
    }

    /// Restore a valid `.zova` backup file into a new volatile in-memory database.
    ///
    /// The returned database owns the source's schema and data entirely in
    /// memory and never creates database, WAL, or journal files.
    pub fn restore_backup_to_memory(
        source: impl AsRef<Path>,
        options: RestoreOptions,
    ) -> Result<Self> {
        let source = path_to_cstring(source.as_ref())?;
        let mut db = ptr::null_mut();
        let mut message = empty_message();
        let request = zova_sys::zova_database_restore_to_memory_request {
            source_path: source.as_ptr(),
            flags: restore_flags(options),
            out_db: &mut db,
            out_error_message: &mut message,
        };
        let status = unsafe { zova_sys::zova_database_restore_to_memory(&request) };
        if status != zova_sys::ZOVA_OK {
            return Err(Error::from_status(status, take_message(&mut message)));
        }
        Self::from_raw(db)
    }

    pub fn exec(&self, sql: &str) -> Result<()> {
        let sql = cstring(sql, "sql")?;
        let _guard = self.inner.enter()?;
        let request = zova_sys::zova_database_exec_request {
            db: self.inner.raw_ptr(),
            sql: sql.as_ptr(),
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_database_exec(&request) })
    }

    pub fn prepare(&self, sql: &str) -> Result<SharedStatement> {
        let sql = cstring(sql, "sql")?;
        let _guard = self.inner.enter()?;
        let mut statement = ptr::null_mut();
        let request = zova_sys::zova_database_prepare_request {
            db: self.inner.raw_ptr(),
            sql: sql.as_ptr(),
            out_statement: &mut statement,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_database_prepare(&request) })?;
        let raw = NonNull::new(statement)
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None))?;
        Ok(SharedStatement {
            raw: Some(raw),
            database: self.inner.clone(),
            _not_sync: PhantomData,
        })
    }

    pub fn begin(&self) -> Result<()> {
        self.simple(zova_sys::zova_database_begin)
    }

    pub fn begin_immediate(&self) -> Result<()> {
        self.simple(zova_sys::zova_database_begin_immediate)
    }

    pub fn commit(&self) -> Result<()> {
        self.simple(zova_sys::zova_database_commit)
    }

    pub fn rollback(&self) -> Result<()> {
        self.simple(zova_sys::zova_database_rollback)
    }

    pub fn savepoint(&self, name: &str) -> Result<()> {
        self.savepoint_call(name, zova_sys::zova_database_savepoint)
    }

    pub fn rollback_to_savepoint(&self, name: &str) -> Result<()> {
        self.savepoint_call(name, zova_sys::zova_database_rollback_to_savepoint)
    }

    pub fn release_savepoint(&self, name: &str) -> Result<()> {
        self.savepoint_call(name, zova_sys::zova_database_release_savepoint)
    }

    /// Run `f` inside one named savepoint.
    ///
    /// A returned `Err` rolls back to the savepoint. A panic unwinding the
    /// closure does the same before the connection lock is released, and then
    /// propagates unchanged.
    pub fn with_savepoint<T>(
        &self,
        name: &str,
        f: impl FnOnce(&mut SharedDatabaseGuard<'_>) -> Result<T>,
    ) -> Result<T> {
        // A retired handle is rejected before the savepoint name is validated,
        // so callers see the retirement error rather than a name error.
        self.inner.ensure_usable()?;
        self.with_exclusive(|guard| guard.with_savepoint(name, f))
    }

    pub fn notify(&self, channel: &str, payload: &str) -> Result<()> {
        let _guard = self.inner.enter()?;
        notify_raw(self.inner.raw_ptr(), channel, payload)
    }

    pub fn listen(&self, channel: &str) -> Result<SharedSubscription> {
        let _guard = self.inner.enter()?;
        let raw = listen_raw(self.inner.raw_ptr(), channel)?;
        Ok(SharedSubscription {
            raw: Some(raw),
            database: self.inner.clone(),
            _not_sync: PhantomData,
        })
    }

    pub fn vacuum(&self) -> Result<()> {
        self.simple(zova_sys::zova_database_vacuum)
    }

    pub fn backup_to(&self, destination: impl AsRef<Path>, options: BackupOptions) -> Result<()> {
        let destination = path_to_cstring(destination.as_ref())?;
        let _guard = self.inner.enter()?;
        let request = zova_sys::zova_database_backup_request {
            db: self.inner.raw_ptr(),
            destination_path: destination.as_ptr(),
            flags: backup_flags(options),
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_database_backup(&request) })
    }

    pub fn compact_to(&self, destination: impl AsRef<Path>, options: CompactOptions) -> Result<()> {
        let destination = path_to_cstring(destination.as_ref())?;
        let _guard = self.inner.enter()?;
        let request = zova_sys::zova_database_compact_request {
            db: self.inner.raw_ptr(),
            destination_path: destination.as_ptr(),
            flags: compact_flags(options),
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_database_compact(&request) })
    }

    /// [`crate::Database::reclaim_space`] for a shared handle.
    pub fn reclaim_space(&self, options: ReclaimOptions) -> Result<Vec<ReclaimedMember>> {
        let _guard = self.inner.enter()?;
        let mut out = zova_sys::zova_reclaim_result::default();
        let request = reclaim_request(self.inner.raw_ptr(), options, &mut out);
        // SAFETY: the request and result outlive the synchronous call.
        self.inner
            .status_locked(unsafe { zova_sys::zova_database_reclaim(&request) })?;
        Ok(reclaimed_members(&out))
    }

    /// [`crate::Database::checkpoint`] for a shared handle.
    pub fn checkpoint(&self, mode: CheckpointMode) -> Result<Vec<CheckpointedMember>> {
        let _guard = self.inner.enter()?;
        let mut out = zova_sys::zova_checkpoint_result::default();
        let request = zova_sys::zova_database_checkpoint_request {
            db: self.inner.raw_ptr(),
            mode: mode.code(),
            out_result: &mut out,
        };
        // SAFETY: the request and result outlive the synchronous call.
        self.inner
            .status_locked(unsafe { zova_sys::zova_database_checkpoint(&request) })?;
        Ok(checkpointed_members(&out))
    }

    /// [`crate::Database::commit_protocol`] for a shared handle.
    pub fn commit_protocol(&self) -> Result<CommitProtocol> {
        let _guard = self.inner.enter()?;
        let mut code = 0;
        // SAFETY: `code` outlives the synchronous call.
        self.inner.status_locked(unsafe {
            zova_sys::zova_database_commit_protocol(self.inner.raw_ptr(), &mut code)
        })?;
        CommitProtocol::from_code(code)
    }

    /// [`crate::Database::is_read_only`] for a shared handle.
    pub fn is_read_only(&self) -> Result<bool> {
        let _guard = self.inner.enter()?;
        let mut out = 0u8;
        // SAFETY: `out` outlives the synchronous call.
        self.inner.status_locked(unsafe {
            zova_sys::zova_database_is_read_only(self.inner.raw_ptr(), &mut out)
        })?;
        Ok(out != 0)
    }

    /// [`crate::Database::set_commit_protocol`] for a shared handle.
    pub fn set_commit_protocol(&self, protocol: CommitProtocol) -> Result<()> {
        let _guard = self.inner.enter()?;
        let request = zova_sys::zova_database_set_commit_protocol_request {
            db: self.inner.raw_ptr(),
            protocol: protocol.code(),
        };
        // SAFETY: the request outlives the synchronous call.
        self.inner
            .status_locked(unsafe { zova_sys::zova_database_set_commit_protocol(&request) })
    }

    /// [`crate::Database::enable_replication`] for a shared handle.
    pub fn enable_replication(&self, options: crate::ReplicationOptions) -> Result<()> {
        let _guard = self.inner.enter()?;
        let options = options.to_raw();
        let request = zova_sys::zova_database_enable_replication_request {
            db: self.inner.raw_ptr(),
            options: &options,
        };
        // SAFETY: the request and options outlive the synchronous call.
        self.inner
            .status_locked(unsafe { zova_sys::zova_database_enable_replication(&request) })
    }

    /// [`crate::Database::disable_replication`] for a shared handle.
    pub fn disable_replication(&self) -> Result<()> {
        let _guard = self.inner.enter()?;
        // SAFETY: the handle stays valid for the synchronous call.
        self.inner.status_locked(unsafe {
            zova_sys::zova_database_disable_replication(self.inner.raw_ptr())
        })
    }

    /// [`crate::Database::set_replication_options`] for a shared handle.
    pub fn set_replication_options(&self, options: crate::ReplicationOptions) -> Result<()> {
        let _guard = self.inner.enter()?;
        crate::replication::raw_set_replication_options(self.inner.raw_ptr(), options, |status| {
            self.inner.status_locked(status)
        })
    }

    /// [`crate::Database::replication_status`] for a shared handle.
    pub fn replication_status(&self) -> Result<crate::ReplicationStatus> {
        let _guard = self.inner.enter()?;
        crate::replication::raw_replication_status(self.inner.raw_ptr(), |status| {
            self.inner.status_locked(status)
        })
    }

    /// [`crate::Database::track_table`] for a shared handle.
    pub fn track_table(&self, table: &str, budgets: crate::TrackingBudgets) -> Result<()> {
        let _guard = self.inner.enter()?;
        crate::tracking::raw_track_table(self.inner.raw_ptr(), table, budgets, false, &mut |s| {
            self.inner.status_locked(s)
        })
    }

    /// [`crate::Database::untrack_table`] for a shared handle.
    pub fn untrack_table(&self, table: &str) -> Result<()> {
        let _guard = self.inner.enter()?;
        crate::tracking::raw_table_call(
            self.inner.raw_ptr(),
            table,
            zova_sys::zova_database_untrack_table,
            &mut |s| self.inner.status_locked(s),
        )
    }

    /// [`crate::Database::set_tracking_budgets`] for a shared handle.
    pub fn set_tracking_budgets(&self, table: &str, budgets: crate::TrackingBudgets) -> Result<()> {
        let _guard = self.inner.enter()?;
        crate::tracking::raw_track_table(self.inner.raw_ptr(), table, budgets, true, &mut |s| {
            self.inner.status_locked(s)
        })
    }

    /// [`crate::Database::register_tracking_consumer`] for a shared handle.
    pub fn register_tracking_consumer(
        &self,
        table: &str,
        consumer: &str,
        options: crate::TrackingConsumerOptions,
    ) -> Result<i64> {
        let _guard = self.inner.enter()?;
        crate::tracking::raw_register(self.inner.raw_ptr(), table, consumer, options, &mut |s| {
            self.inner.status_locked(s)
        })
    }

    /// [`crate::Database::unregister_tracking_consumer`] for a shared handle.
    pub fn unregister_tracking_consumer(&self, table: &str, consumer: &str) -> Result<()> {
        let _guard = self.inner.enter()?;
        crate::tracking::raw_unregister(self.inner.raw_ptr(), table, consumer, &mut |s| {
            self.inner.status_locked(s)
        })
    }

    /// [`crate::Database::tracking_consumer_expiry`] for a shared handle.
    pub fn tracking_consumer_expiry(
        &self,
        table: &str,
        consumer: &str,
    ) -> Result<Option<crate::TrackingExpiry>> {
        let _guard = self.inner.enter()?;
        crate::tracking::raw_expiry(self.inner.raw_ptr(), table, consumer, &mut |s| {
            self.inner.status_locked(s)
        })
    }

    /// [`crate::Database::read_tracking_page`] for a shared handle.
    pub fn read_tracking_page(
        &self,
        table: &str,
        consumer: &str,
        cursor: Option<&[u8]>,
        options: crate::TrackingReadOptions,
    ) -> Result<crate::TrackingPage> {
        let _guard = self.inner.enter()?;
        crate::tracking::raw_read_page(
            self.inner.raw_ptr(),
            table,
            consumer,
            cursor,
            options,
            &mut |s| self.inner.status_locked(s),
        )
    }

    /// [`crate::Database::acknowledge_tracking`] for a shared handle.
    pub fn acknowledge_tracking(&self, table: &str, consumer: &str, revision: i64) -> Result<()> {
        let _guard = self.inner.enter()?;
        crate::tracking::raw_acknowledge(
            self.inner.raw_ptr(),
            table,
            consumer,
            revision,
            &mut |s| self.inner.status_locked(s),
        )
    }

    /// [`crate::Database::maintain_tracking`] for a shared handle.
    pub fn maintain_tracking(&self, table: &str) -> Result<bool> {
        let _guard = self.inner.enter()?;
        crate::tracking::raw_maintain(self.inner.raw_ptr(), table, &mut |s| {
            self.inner.status_locked(s)
        })
    }

    /// [`crate::Database::reset_tracking`] for a shared handle.
    pub fn reset_tracking(&self, table: &str) -> Result<()> {
        let _guard = self.inner.enter()?;
        crate::tracking::raw_table_call(
            self.inner.raw_ptr(),
            table,
            zova_sys::zova_database_reset_tracking,
            &mut |s| self.inner.status_locked(s),
        )
    }

    /// [`crate::Database::tracking_status`] for a shared handle.
    pub fn tracking_status(
        &self,
        table: &str,
        physical_pages: bool,
    ) -> Result<crate::TrackingStatus> {
        let _guard = self.inner.enter()?;
        crate::tracking::raw_status(self.inner.raw_ptr(), table, physical_pages, &mut |s| {
            self.inner.status_locked(s)
        })
    }

    fn index_build(&self, raw: NonNull<zova_sys::zova_index_build>) -> SharedIndexBuild {
        SharedIndexBuild {
            raw: crate::index_build::RawIndexBuild::new(raw),
            inner: Arc::clone(&self.inner),
            _not_sync: PhantomData,
        }
    }

    /// [`crate::Database::start_index_build`] for a shared handle.
    pub fn start_index_build(
        &self,
        sql: &str,
        options: crate::IndexBuildOptions,
    ) -> Result<Option<SharedIndexBuild>> {
        let _guard = self.inner.enter()?;
        let raw =
            crate::index_build::raw_start(self.inner.raw_ptr(), sql, options, None, &mut |s| {
                self.inner.status_locked(s)
            })?;
        Ok(raw.map(|raw| self.index_build(raw)))
    }

    /// [`crate::Database::start_index_build_reporting`] for a shared handle.
    pub fn start_index_build_reporting(
        &self,
        sql: &str,
        options: crate::IndexBuildOptions,
        violation: &mut Option<crate::IndexBuildViolation>,
    ) -> Result<Option<SharedIndexBuild>> {
        let _guard = self.inner.enter()?;
        let raw = crate::index_build::raw_start(
            self.inner.raw_ptr(),
            sql,
            options,
            Some(violation),
            &mut |s| self.inner.status_locked(s),
        )?;
        Ok(raw.map(|raw| self.index_build(raw)))
    }

    /// [`crate::Database::resume_index_build`] for a shared handle.
    pub fn resume_index_build(
        &self,
        name: &str,
        options: crate::IndexBuildOptions,
    ) -> Result<SharedIndexBuild> {
        let _guard = self.inner.enter()?;
        let raw =
            crate::index_build::raw_open(self.inner.raw_ptr(), name, options, false, &mut |s| {
                self.inner.status_locked(s)
            })?;
        Ok(self.index_build(raw))
    }

    /// [`crate::Database::cancel_index_build`] for a shared handle.
    pub fn cancel_index_build(
        &self,
        name: &str,
        options: crate::IndexBuildOptions,
    ) -> Result<SharedIndexBuild> {
        let _guard = self.inner.enter()?;
        let raw =
            crate::index_build::raw_open(self.inner.raw_ptr(), name, options, true, &mut |s| {
                self.inner.status_locked(s)
            })?;
        Ok(self.index_build(raw))
    }

    /// [`crate::Database::index_build_status`] for a shared handle.
    pub fn index_build_status(&self, name: &str) -> Result<Option<crate::IndexBuildStatus>> {
        let _guard = self.inner.enter()?;
        Ok(
            crate::index_build::raw_list(self.inner.raw_ptr(), Some(name), &mut |s| {
                self.inner.status_locked(s)
            })?
            .into_iter()
            .next(),
        )
    }

    /// [`crate::Database::index_builds`] for a shared handle.
    pub fn index_builds(&self) -> Result<Vec<crate::IndexBuildStatus>> {
        let _guard = self.inner.enter()?;
        crate::index_build::raw_list(self.inner.raw_ptr(), None, &mut |s| {
            self.inner.status_locked(s)
        })
    }

    /// [`crate::Database::remint_history`] for a shared handle.
    pub fn remint_history(&self) -> Result<()> {
        let _guard = self.inner.enter()?;
        // SAFETY: the handle stays valid for the synchronous call.
        self.inner
            .status_locked(unsafe { zova_sys::zova_database_remint_history(self.inner.raw_ptr()) })
    }

    /// [`crate::Database::history_position`] for a shared handle.
    pub fn history_position(&self) -> Result<crate::ReplicationPosition> {
        let _guard = self.inner.enter()?;
        crate::replication::raw_history_position(self.inner.raw_ptr(), |status| {
            self.inner.status_locked(status)
        })
    }

    /// [`crate::Database::commit_token`] for a shared handle.
    pub fn commit_token(&self) -> Result<crate::CommitToken> {
        let _guard = self.inner.enter()?;
        crate::replication::raw_commit_token(self.inner.raw_ptr(), |status| {
            self.inner.status_locked(status)
        })
    }

    /// [`crate::Database::begin_preparable`] for a shared handle.
    pub fn begin_preparable(&self, scope: &crate::PreparableScope) -> Result<()> {
        let _guard = self.inner.enter()?;
        crate::prepared::raw_begin_preparable(self.inner.raw_ptr(), scope, |status| {
            self.inner.status_locked(status)
        })
    }

    /// [`crate::Database::prepare_transaction`] for a shared handle.
    pub fn prepare_transaction(&self, xid: &crate::PreparedXid) -> Result<crate::PreparedToken> {
        let _guard = self.inner.enter()?;
        crate::prepared::raw_prepare_transaction(self.inner.raw_ptr(), xid, |status| {
            self.inner.status_locked(status)
        })
    }

    /// [`crate::Database::resolve_prepared`] for a shared handle.
    pub fn resolve_prepared(
        &self,
        xid: &crate::PreparedXid,
        decision: crate::PreparedDecision,
    ) -> Result<crate::PreparedResolution> {
        let _guard = self.inner.enter()?;
        crate::prepared::raw_resolve_prepared(self.inner.raw_ptr(), xid, decision, |status| {
            self.inner.status_locked(status)
        })
    }

    /// [`crate::Database::prepared_outcome`] for a shared handle.
    pub fn prepared_outcome(&self, xid: &crate::PreparedXid) -> Result<crate::PreparedOutcome> {
        let _guard = self.inner.enter()?;
        crate::prepared::raw_prepared_outcome(self.inner.raw_ptr(), xid, |status| {
            self.inner.status_locked(status)
        })
    }

    /// [`crate::Database::forget_prepared`] for a shared handle.
    pub fn forget_prepared(&self, xid: &crate::PreparedXid) -> Result<bool> {
        let _guard = self.inner.enter()?;
        crate::prepared::raw_forget_prepared(self.inner.raw_ptr(), xid, |status| {
            self.inner.status_locked(status)
        })
    }

    /// [`crate::Database::prepared_transactions`] for a shared handle.
    pub fn prepared_transactions(&self) -> Result<Vec<crate::PreparedTransaction>> {
        let _guard = self.inner.enter()?;
        crate::prepared::raw_prepared_transactions(self.inner.raw_ptr(), |status| {
            self.inner.status_locked(status)
        })
    }

    /// [`crate::Database::read_envelope`] for a shared handle.
    pub fn read_envelope(&self, history_id: &str, k: u64) -> Result<Vec<u8>> {
        let _guard = self.inner.enter()?;
        crate::replication::raw_read_envelope(self.inner.raw_ptr(), history_id, k, |status| {
            self.inner.status_locked(status)
        })
    }

    /// [`crate::Database::export_bootstrap`] for a shared handle.
    pub fn export_bootstrap(
        &self,
        dest_dir: impl AsRef<Path>,
        standby_name: Option<&str>,
    ) -> Result<crate::ReplicationPosition> {
        let _guard = self.inner.enter()?;
        crate::replication::raw_export_bootstrap(
            self.inner.raw_ptr(),
            dest_dir.as_ref(),
            standby_name,
            |status| self.inner.status_locked(status),
        )
    }

    /// [`crate::Database::acknowledge`] for a shared handle.
    pub fn acknowledge(
        &self,
        standby_name: &str,
        received: &crate::ReplicationPosition,
        applied: &crate::ReplicationPosition,
    ) -> Result<()> {
        let _guard = self.inner.enter()?;
        crate::replication::raw_acknowledge(
            self.inner.raw_ptr(),
            standby_name,
            received,
            applied,
            |status| self.inner.status_locked(status),
        )
    }

    /// [`crate::Database::forget_standby`] for a shared handle.
    pub fn forget_standby(&self, standby_name: &str) -> Result<()> {
        let _guard = self.inner.enter()?;
        crate::replication::raw_forget_standby(self.inner.raw_ptr(), standby_name, |status| {
            self.inner.status_locked(status)
        })
    }

    /// [`crate::Database::bind_store`] for a shared handle.
    pub fn bind_store(&self, role: StoreRole, path: impl AsRef<Path>) -> Result<()> {
        let _guard = self.inner.enter()?;
        bind_store_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            role,
            path.as_ref(),
        )
    }

    /// [`crate::Database::split_store`] for a shared handle.
    pub fn split_store(&self, role: StoreRole, path: impl AsRef<Path>) -> Result<SplitStoreCounts> {
        let _guard = self.inner.enter()?;
        split_store_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            role,
            path.as_ref(),
        )
    }

    /// [`crate::Database::unbind_store`] for a shared handle.
    pub fn unbind_store(&self, role: StoreRole) -> Result<()> {
        let _guard = self.inner.enter()?;
        unbind_store_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            role,
        )
    }

    /// [`crate::Database::bound_store`] for a shared handle.
    pub fn bound_store(&self, role: StoreRole) -> Result<Option<BoundStoreInfo>> {
        let _guard = self.inner.enter()?;
        bound_store_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            role,
        )
    }

    /// [`crate::Database::bind_named_store`] for a shared handle.
    pub fn bind_named_store(
        &self,
        role: StoreRole,
        name: &str,
        path: impl AsRef<Path>,
    ) -> Result<()> {
        let name = cstring(name, "store name")?;
        let _guard = self.inner.enter()?;
        bind_named_store_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            role,
            Some(&name),
            path.as_ref(),
        )
    }

    /// [`crate::Database::split_named_store`] for a shared handle.
    pub fn split_named_store(
        &self,
        role: StoreRole,
        name: &str,
        path: impl AsRef<Path>,
    ) -> Result<SplitStoreCounts> {
        let name = cstring(name, "store name")?;
        let _guard = self.inner.enter()?;
        split_named_store_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            role,
            Some(&name),
            path.as_ref(),
        )
    }

    /// [`crate::Database::unbind_named_store`] for a shared handle.
    pub fn unbind_named_store(&self, role: StoreRole, name: &str) -> Result<()> {
        let name = cstring(name, "store name")?;
        let _guard = self.inner.enter()?;
        unbind_named_store_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            role,
            Some(&name),
        )
    }

    /// [`crate::Database::named_store`] for a shared handle.
    pub fn named_store(&self, role: StoreRole, name: &str) -> Result<Option<BoundStoreInfo>> {
        let name = cstring(name, "store name")?;
        let _guard = self.inner.enter()?;
        bound_named_store_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            role,
            Some(&name),
        )
    }

    /// [`crate::Database::list_stores`] for a shared handle.
    pub fn list_stores(&self) -> Result<Vec<StoreEntry>> {
        let _guard = self.inner.enter()?;
        list_stores_raw(self.inner.raw_ptr(), |status| {
            self.inner.status_locked(status)
        })
    }

    /// A shared handle whose calls of `kind` go to the bound store `name`;
    /// see [`crate::StoreView`]. It shares this handle's connection and lock
    /// and keeps it open.
    pub fn store_view(&self, kind: StoreKind, name: &str) -> Result<SharedDatabase> {
        let name = cstring(name, "store name")?;
        let _guard = self.inner.enter()?;
        let mut view = ptr::null_mut();
        // SAFETY: name and view outlive the synchronous call.
        self.inner.status_locked(unsafe {
            zova_sys::zova_database_store_view(
                self.inner.raw_ptr(),
                kind.code(),
                name.as_ptr(),
                &mut view,
            )
        })?;
        let raw = NonNull::new(view)
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None))?;
        Ok(SharedDatabase {
            inner: Arc::new(SharedDatabaseInner {
                raw,
                mutex: Mutex::new(()),
                turn: Mutex::new(()),
                cleanup_failed: AtomicBool::new(false),
                parent: Some(self.inner.root_arc(&self.inner)),
            }),
        })
    }

    /// [`SharedDatabase::backup_to`] that reports [`Progress`]; see
    /// [`crate::Database::backup_to_with_progress`]. The closure runs on the
    /// calling thread while this handle is locked, so it must not use the
    /// same `SharedDatabase`.
    pub fn backup_to_with_progress(
        &self,
        destination: impl AsRef<Path>,
        options: BackupOptions,
        mut progress: impl FnMut(Progress) -> ControlFlow<()>,
    ) -> Result<()> {
        let destination = path_to_cstring(destination.as_ref())?;
        let _guard = self.inner.enter()?;
        let mut bridge = ProgressBridge::new(&mut progress);
        let request = zova_sys::zova_database_backup_progress_request {
            db: self.inner.raw_ptr(),
            destination_path: destination.as_ptr(),
            flags: backup_flags(options),
            progress: bridge.callback(),
            progress_user_data: bridge.user_data(),
        };
        // SAFETY: the request, path, and bridge outlive the synchronous call.
        let status = unsafe { zova_sys::zova_database_backup_with_progress(&request) };
        let result = self.inner.status_locked(status);
        bridge.finish(result)
    }

    /// [`SharedDatabase::compact_to`] that reports [`Progress`]; see
    /// [`SharedDatabase::backup_to_with_progress`].
    pub fn compact_to_with_progress(
        &self,
        destination: impl AsRef<Path>,
        options: CompactOptions,
        mut progress: impl FnMut(Progress) -> ControlFlow<()>,
    ) -> Result<()> {
        let destination = path_to_cstring(destination.as_ref())?;
        let _guard = self.inner.enter()?;
        let mut bridge = ProgressBridge::new(&mut progress);
        let request = zova_sys::zova_database_compact_progress_request {
            db: self.inner.raw_ptr(),
            destination_path: destination.as_ptr(),
            flags: compact_flags(options),
            progress: bridge.callback(),
            progress_user_data: bridge.user_data(),
        };
        // SAFETY: the request, path, and bridge outlive the synchronous call.
        let status = unsafe { zova_sys::zova_database_compact_with_progress(&request) };
        let result = self.inner.status_locked(status);
        bridge.finish(result)
    }

    /// See [`Database::in_transaction`](crate::Database::in_transaction).
    #[doc(hidden)]
    pub fn in_transaction(&self) -> Result<bool> {
        let _guard = self.inner.enter()?;
        self.inner.in_transaction_locked()
    }

    pub fn set_busy_timeout(&self, milliseconds: u32) -> Result<()> {
        let _guard = self.inner.enter()?;
        let request = zova_sys::zova_database_busy_timeout_request {
            db: self.inner.raw_ptr(),
            milliseconds,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_database_set_busy_timeout(&request) })
    }

    pub fn last_insert_rowid(&self) -> Result<i64> {
        let _guard = self.inner.enter()?;
        self.inner.last_insert_rowid_locked()
    }

    pub fn changes(&self) -> Result<i64> {
        let _guard = self.inner.enter()?;
        self.inner.changes_locked()
    }

    pub fn total_changes(&self) -> Result<i64> {
        let _guard = self.inner.enter()?;
        self.inner.total_changes_locked()
    }

    /// Whether any member of this set changed since the previous call on
    /// this handle; see [`Database::has_changed`](crate::Database::has_changed).
    pub fn has_changed(&self) -> Result<bool> {
        let _guard = self.inner.enter()?;
        let mut changed = 0;
        let request = zova_sys::zova_database_has_changed_request {
            db: self.inner.raw_ptr(),
            out_changed: &mut changed,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_database_has_changed(&request) })?;
        Ok(changed != 0)
    }

    /// Run `f` with exclusive access to the shared connection.
    ///
    /// The Rust mutex is held for the whole closure, so any scope `f` opens is
    /// unwound before other callers can observe the connection.
    pub fn with_exclusive<T>(
        &self,
        f: impl FnOnce(&mut SharedDatabaseGuard<'_>) -> Result<T>,
    ) -> Result<T> {
        let guard = self.inner.enter()?;
        let mut database = SharedDatabaseGuard {
            inner: &self.inner,
            _guard: guard,
        };
        f(&mut database)
    }

    /// Run `f` inside one deferred (`BEGIN`) transaction.
    ///
    /// A returned `Err` rolls the transaction back. A panic unwinding the
    /// closure also rolls the transaction back before the connection lock is
    /// released, and the panic then propagates unchanged. This makes no
    /// guarantee for `panic = "abort"` profiles or process termination.
    pub fn transaction<T>(
        &self,
        f: impl FnOnce(&mut SharedDatabaseGuard<'_>) -> Result<T>,
    ) -> Result<T> {
        self.transaction_with(zova_sys::zova_database_begin, f)
    }

    /// Run `f` inside one immediate (`BEGIN IMMEDIATE`) transaction.
    ///
    /// Cleanup behavior on `Err` and on an unwinding panic matches
    /// [`SharedDatabase::transaction`].
    pub fn transaction_immediate<T>(
        &self,
        f: impl FnOnce(&mut SharedDatabaseGuard<'_>) -> Result<T>,
    ) -> Result<T> {
        self.transaction_with(zova_sys::zova_database_begin_immediate, f)
    }

    /// Select the compression for object chunks written through this
    /// shared handle. See [`crate::Database::set_object_compression`].
    pub fn set_object_compression(&self, compression: ObjectCompression) -> Result<()> {
        let _guard = self.inner.enter()?;
        let request = zova_sys::zova_object_set_compression_request {
            db: self.inner.raw_ptr(),
            compression: compression.to_raw(),
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_object_set_compression(&request) })
    }

    pub fn put_object(&self, bytes: &[u8]) -> Result<ObjectId> {
        let _guard = self.inner.enter()?;
        let mut out = zova_sys::zova_object_id { bytes: [0; 32] };
        let request = zova_sys::zova_object_put_request {
            db: self.inner.raw_ptr(),
            data: bytes.as_ptr(),
            len: bytes.len(),
            out_id: &mut out,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_object_put(&request) })?;
        Ok(from_c_object_id(out))
    }

    pub fn put_object_with_options(
        &self,
        bytes: &[u8],
        options: ObjectPutOptions,
    ) -> Result<ObjectId> {
        let _guard = self.inner.enter()?;
        let mut out = zova_sys::zova_object_id { bytes: [0; 32] };
        let request = zova_sys::zova_object_put_with_options_request {
            db: self.inner.raw_ptr(),
            data: bytes.as_ptr(),
            len: bytes.len(),
            options: options.to_raw(),
            out_id: &mut out,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_object_put_with_options(&request) })?;
        Ok(from_c_object_id(out))
    }

    pub fn get_object(&self, id: ObjectId) -> Result<Vec<u8>> {
        let _guard = self.inner.enter()?;
        let mut buffer = empty_buffer();
        let request = zova_sys::zova_object_get_request {
            db: self.inner.raw_ptr(),
            id: id.to_c(),
            out_buffer: &mut buffer,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_object_get(&request) })?;
        Ok(take_buffer(&mut buffer))
    }

    /// Get one key-value entry. Returns `Ok(None)` when the key is absent.
    pub fn kv_get(&self, namespace: &[u8], key: &[u8]) -> Result<Option<Vec<u8>>> {
        let _guard = self.inner.enter()?;
        let db = self.inner.raw_ptr();
        let status = |status| self.inner.status_locked(status);
        kv_get_raw(db, status, namespace, key)
    }

    /// Get several key-value entries, preserving input order and duplicates.
    /// Missing keys map to `None`.
    pub fn kv_get_many(&self, namespace: &[u8], keys: &[&[u8]]) -> Result<Vec<Option<Vec<u8>>>> {
        let _guard = self.inner.enter()?;
        let db = self.inner.raw_ptr();
        let status = |status| self.inner.status_locked(status);
        kv_get_many_raw(db, status, namespace, keys)
    }

    /// Insert or replace one key-value entry.
    pub fn kv_put(&self, namespace: &[u8], key: &[u8], value: &[u8]) -> Result<()> {
        let _guard = self.inner.enter()?;
        let db = self.inner.raw_ptr();
        let status = |status| self.inner.status_locked(status);
        kv_put_raw(db, status, namespace, key, value)
    }

    /// Insert or replace several key-value entries in one atomic operation.
    pub fn kv_put_many(&self, namespace: &[u8], entries: &[KvEntry<'_>]) -> Result<()> {
        let _guard = self.inner.enter()?;
        let db = self.inner.raw_ptr();
        let status = |status| self.inner.status_locked(status);
        kv_put_many_raw(db, status, namespace, entries)
    }

    /// Delete one key-value entry. Deleting a missing key is not an error.
    pub fn kv_delete(&self, namespace: &[u8], key: &[u8]) -> Result<()> {
        let _guard = self.inner.enter()?;
        let db = self.inner.raw_ptr();
        let status = |status| self.inner.status_locked(status);
        kv_delete_raw(db, status, namespace, key)
    }

    /// Delete several key-value entries in one atomic operation. Missing keys
    /// are ignored.
    pub fn kv_delete_many(&self, namespace: &[u8], keys: &[&[u8]]) -> Result<()> {
        let _guard = self.inner.enter()?;
        let db = self.inner.raw_ptr();
        let status = |status| self.inner.status_locked(status);
        kv_delete_many_raw(db, status, namespace, keys)
    }

    /// Count entries in a namespace.
    pub fn kv_count(&self, namespace: &[u8]) -> Result<u64> {
        let _guard = self.inner.enter()?;
        let db = self.inner.raw_ptr();
        let status = |status| self.inner.status_locked(status);
        kv_count_raw(db, status, namespace)
    }

    /// Delete every entry in a namespace. An empty namespace is not an error.
    pub fn kv_clear_namespace(&self, namespace: &[u8]) -> Result<()> {
        let _guard = self.inner.enter()?;
        let db = self.inner.raw_ptr();
        let status = |status| self.inner.status_locked(status);
        kv_clear_namespace_raw(db, status, namespace)
    }

    /// Return one page of a namespace in ascending key byte order.
    pub fn kv_scan(&self, namespace: &[u8], options: &KvScanOptions<'_>) -> Result<KvScanPage> {
        let _guard = self.inner.enter()?;
        let db = self.inner.raw_ptr();
        let status = |status| self.inner.status_locked(status);
        kv_scan_raw(db, status, namespace, options)
    }

    /// Insert one entry only when its key is absent. Returns whether it was written.
    pub fn kv_put_if_absent(&self, namespace: &[u8], key: &[u8], value: &[u8]) -> Result<bool> {
        let _guard = self.inner.enter()?;
        let db = self.inner.raw_ptr();
        let status = |status| self.inner.status_locked(status);
        kv_put_if_absent_raw(db, status, namespace, key, value)
    }

    /// Replace one value only when the current value equals `expected` byte
    /// for byte. A missing key never matches. Returns whether it was written.
    pub fn kv_compare_and_put(
        &self,
        namespace: &[u8],
        key: &[u8],
        expected: &[u8],
        value: &[u8],
    ) -> Result<bool> {
        let _guard = self.inner.enter()?;
        let db = self.inner.raw_ptr();
        let status = |status| self.inner.status_locked(status);
        kv_compare_and_put_raw(db, status, namespace, key, expected, value)
    }

    /// Delete one entry only when its current value equals `expected` byte
    /// for byte. A missing key never matches. Returns whether it was deleted.
    pub fn kv_compare_and_delete(
        &self,
        namespace: &[u8],
        key: &[u8],
        expected: &[u8],
    ) -> Result<bool> {
        let _guard = self.inner.enter()?;
        let db = self.inner.raw_ptr();
        let status = |status| self.inner.status_locked(status);
        kv_compare_and_delete_raw(db, status, namespace, key, expected)
    }

    pub fn read_object_range(&self, id: ObjectId, offset: u64, buffer: &mut [u8]) -> Result<usize> {
        let _guard = self.inner.enter()?;
        let mut copied = 0;
        let request = zova_sys::zova_object_read_range_request {
            db: self.inner.raw_ptr(),
            id: id.to_c(),
            offset,
            buffer: buffer.as_mut_ptr(),
            buffer_len: buffer.len(),
            out_copied: &mut copied,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_object_read_range(&request) })?;
        Ok(copied)
    }

    pub fn has_object(&self, id: ObjectId) -> Result<bool> {
        let _guard = self.inner.enter()?;
        let mut exists = 0;
        let request = zova_sys::zova_object_exists_request {
            db: self.inner.raw_ptr(),
            id: id.to_c(),
            out_exists: &mut exists,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_object_exists(&request) })?;
        Ok(exists != 0)
    }

    pub fn object_size(&self, id: ObjectId) -> Result<u64> {
        let _guard = self.inner.enter()?;
        let mut size = 0;
        let request = zova_sys::zova_object_size_request {
            db: self.inner.raw_ptr(),
            id: id.to_c(),
            out_size: &mut size,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_object_size(&request) })?;
        Ok(size)
    }

    pub fn object_chunk_count(&self, id: ObjectId) -> Result<u64> {
        let _guard = self.inner.enter()?;
        let mut count = 0;
        let request = zova_sys::zova_object_chunk_count_request {
            db: self.inner.raw_ptr(),
            id: id.to_c(),
            out_count: &mut count,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_object_chunk_count(&request) })?;
        Ok(count)
    }

    pub fn delete_object(&self, id: ObjectId) -> Result<()> {
        let _guard = self.inner.enter()?;
        let request = zova_sys::zova_object_delete_request {
            db: self.inner.raw_ptr(),
            id: id.to_c(),
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_object_delete(&request) })
    }

    pub fn object_manifest(&self, id: ObjectId) -> Result<ObjectManifest> {
        let _guard = self.inner.enter()?;
        let mut manifest = empty_manifest();
        let request = zova_sys::zova_object_manifest_get_request {
            db: self.inner.raw_ptr(),
            id: id.to_c(),
            out_manifest: &mut manifest,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_object_manifest_get(&request) })?;
        Ok(take_manifest(&mut manifest))
    }

    pub fn get_object_chunk(&self, hash: ObjectChunkId) -> Result<Vec<u8>> {
        let _guard = self.inner.enter()?;
        let mut buffer = empty_buffer();
        let request = zova_sys::zova_object_chunk_get_request {
            db: self.inner.raw_ptr(),
            hash: hash.to_c(),
            out_buffer: &mut buffer,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_object_chunk_get(&request) })?;
        Ok(take_buffer(&mut buffer))
    }

    pub fn has_object_chunk(&self, hash: ObjectChunkId) -> Result<bool> {
        match self.get_object_chunk(hash) {
            Ok(_) => Ok(true),
            Err(error) if error.status() == Some(Status::ObjectChunkNotFound) => Ok(false),
            Err(error) => Err(error),
        }
    }

    pub fn put_object_chunk(&self, expected_hash: ObjectChunkId, bytes: &[u8]) -> Result<()> {
        let _guard = self.inner.enter()?;
        let request = zova_sys::zova_object_chunk_put_request {
            db: self.inner.raw_ptr(),
            expected_hash: expected_hash.to_c(),
            data: bytes.as_ptr(),
            len: bytes.len(),
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_object_chunk_put(&request) })
    }

    pub fn put_object_chunk_with_options(
        &self,
        expected_hash: ObjectChunkId,
        bytes: &[u8],
        options: ObjectPutOptions,
    ) -> Result<()> {
        let _guard = self.inner.enter()?;
        let request = zova_sys::zova_object_chunk_put_with_options_request {
            db: self.inner.raw_ptr(),
            expected_hash: expected_hash.to_c(),
            data: bytes.as_ptr(),
            len: bytes.len(),
            options: options.to_raw(),
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_object_chunk_put_with_options(&request) })
    }

    pub fn delete_object_chunk(&self, hash: ObjectChunkId) -> Result<bool> {
        let _guard = self.inner.enter()?;
        let mut deleted = 0;
        let request = zova_sys::zova_object_chunk_delete_request {
            db: self.inner.raw_ptr(),
            hash: hash.to_c(),
            out_deleted: &mut deleted,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_object_chunk_delete(&request) })?;
        Ok(deleted != 0)
    }

    pub fn assemble_object_from_chunks(
        &self,
        id: ObjectId,
        size_bytes: u64,
        chunks: &[ObjectManifestChunk],
    ) -> Result<()> {
        let c_chunks: Vec<_> = chunks.iter().map(ObjectManifestChunk::to_c).collect();
        let _guard = self.inner.enter()?;
        let request = zova_sys::zova_object_assemble_from_chunks_request {
            db: self.inner.raw_ptr(),
            id: id.to_c(),
            size_bytes,
            chunks: c_chunks.as_ptr(),
            chunk_count: c_chunks.len(),
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_object_assemble_from_chunks(&request) })
    }

    pub fn assemble_object_from_chunks_with_options(
        &self,
        id: ObjectId,
        size_bytes: u64,
        chunks: &[ObjectManifestChunk],
        options: ObjectPutOptions,
    ) -> Result<()> {
        let c_chunks: Vec<_> = chunks.iter().map(ObjectManifestChunk::to_c).collect();
        let _guard = self.inner.enter()?;
        let request = zova_sys::zova_object_assemble_from_chunks_with_options_request {
            db: self.inner.raw_ptr(),
            id: id.to_c(),
            size_bytes,
            chunks: c_chunks.as_ptr(),
            chunk_count: c_chunks.len(),
            options: options.to_raw(),
        };
        self.inner.status_locked(unsafe {
            zova_sys::zova_object_assemble_from_chunks_with_options(&request)
        })
    }

    pub fn object_writer(&self) -> Result<SharedObjectWriter> {
        let _guard = self.inner.enter()?;
        let mut writer = ptr::null_mut();
        let request = zova_sys::zova_object_writer_create_request {
            db: self.inner.raw_ptr(),
            out_writer: &mut writer,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_object_writer_create(&request) })?;
        let raw = NonNull::new(writer)
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None))?;
        Ok(SharedObjectWriter {
            raw: Some(raw),
            database: self.inner.clone(),
            _not_sync: PhantomData,
        })
    }

    pub fn object_writer_with_options(
        &self,
        options: ObjectPutOptions,
    ) -> Result<SharedObjectWriter> {
        let _guard = self.inner.enter()?;
        let mut writer = ptr::null_mut();
        let request = zova_sys::zova_object_writer_create_with_options_request {
            db: self.inner.raw_ptr(),
            options: options.to_raw(),
            out_writer: &mut writer,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_object_writer_create_with_options(&request) })?;
        let raw = NonNull::new(writer)
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None))?;
        Ok(SharedObjectWriter {
            raw: Some(raw),
            database: self.inner.clone(),
            _not_sync: PhantomData,
        })
    }

    pub fn object_reader(&self, id: ObjectId) -> Result<SharedObjectReader> {
        let _guard = self.inner.enter()?;
        let mut reader = ptr::null_mut();
        let request = zova_sys::zova_object_reader_create_request {
            db: self.inner.raw_ptr(),
            id: id.to_c(),
            out_reader: &mut reader,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_object_reader_create(&request) })?;
        let raw = NonNull::new(reader)
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None))?;
        Ok(SharedObjectReader {
            raw: Some(raw),
            database: self.inner.clone(),
            _not_sync: PhantomData,
        })
    }

    pub fn object_seekable_reader(&self, id: ObjectId) -> Result<SharedObjectSeekableReader> {
        let _guard = self.inner.enter()?;
        let mut reader = ptr::null_mut();
        let mut size = 0;
        let request = zova_sys::zova_object_seekable_reader_create_request {
            db: self.inner.raw_ptr(),
            id: id.to_c(),
            out_reader: &mut reader,
            out_size: &mut size,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_object_seekable_reader_create(&request) })?;
        let raw = NonNull::new(reader)
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None))?;
        Ok(SharedObjectSeekableReader {
            raw: Some(raw),
            database: self.inner.clone(),
            size,
            position: 0,
            _not_sync: PhantomData,
        })
    }

    pub fn create_vector_collection(
        &self,
        name: &str,
        options: VectorCollectionOptions,
    ) -> Result<()> {
        let name = cstring(name, "vector collection name")?;
        let _guard = self.inner.enter()?;
        let request = zova_sys::zova_vector_collection_create_request {
            db: self.inner.raw_ptr(),
            name: name.as_ptr(),
            options: zova_sys::zova_vector_collection_options {
                dimensions: options.dimensions,
                metric: options.metric.to_c(),
                element_type: options.element_type.to_c(),
            },
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_vector_collection_create(&request) })
    }

    pub fn has_vector_collection(&self, name: &str) -> Result<bool> {
        let name = cstring(name, "vector collection name")?;
        let _guard = self.inner.enter()?;
        let mut exists = 0;
        let request = zova_sys::zova_vector_collection_exists_request {
            db: self.inner.raw_ptr(),
            name: name.as_ptr(),
            out_exists: &mut exists,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_vector_collection_exists(&request) })?;
        Ok(exists != 0)
    }

    pub fn vector_collection_info(&self, name: &str) -> Result<VectorCollectionInfo> {
        let name = cstring(name, "vector collection name")?;
        let _guard = self.inner.enter()?;
        let mut info = empty_collection_info();
        let request = zova_sys::zova_vector_collection_info_get_request {
            db: self.inner.raw_ptr(),
            name: name.as_ptr(),
            out_info: &mut info,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_vector_collection_info_get(&request) })?;
        take_collection_info(&mut info)
    }

    pub fn list_vector_collections(&self) -> Result<Vec<VectorCollectionInfo>> {
        let _guard = self.inner.enter()?;
        let mut list = zova_sys::zova_vector_collection_list {
            items: ptr::null_mut(),
            len: 0,
        };
        let request = zova_sys::zova_vector_collections_list_request {
            db: self.inner.raw_ptr(),
            out_list: &mut list,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_vector_collections_list(&request) })?;
        take_collection_list(&mut list)
    }

    pub fn delete_vector_collection(&self, name: &str) -> Result<()> {
        let name = cstring(name, "vector collection name")?;
        let _guard = self.inner.enter()?;
        let request = zova_sys::zova_vector_collection_delete_request {
            db: self.inner.raw_ptr(),
            name: name.as_ptr(),
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_vector_collection_delete(&request) })
    }

    pub fn put_vector(
        &self,
        collection_name: &str,
        vector_id: &str,
        values: VectorValues<'_>,
    ) -> Result<()> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let vector_id = cstring(vector_id, "vector id")?;
        let _guard = self.inner.enter()?;
        let request = zova_sys::zova_vector_put_request {
            db: self.inner.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            vector_id: vector_id.as_ptr(),
            values: values.to_c(),
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_vector_put(&request) })
    }

    pub fn put_vectors(&self, collection_name: &str, vectors: &[VectorInput<'_>]) -> Result<()> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let (ids, inputs) = vector_inputs(vectors)?;
        let _guard = self.inner.enter()?;
        let request = zova_sys::zova_vector_put_many_request {
            db: self.inner.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            vectors: if inputs.is_empty() {
                ptr::null()
            } else {
                inputs.as_ptr()
            },
            vectors_len: inputs.len(),
        };
        let result = self
            .inner
            .status_locked(unsafe { zova_sys::zova_vector_put_many(&request) });
        drop(ids);
        result
    }

    pub fn get_vector(&self, collection_name: &str, vector_id: &str) -> Result<Vector> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let vector_id = cstring(vector_id, "vector id")?;
        let _guard = self.inner.enter()?;
        let mut vector = empty_vector();
        let request = zova_sys::zova_vector_get_request {
            db: self.inner.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            vector_id: vector_id.as_ptr(),
            out_vector: &mut vector,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_vector_get(&request) })?;
        take_vector(&mut vector)
    }

    pub fn has_vector(&self, collection_name: &str, vector_id: &str) -> Result<bool> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let vector_id = cstring(vector_id, "vector id")?;
        let _guard = self.inner.enter()?;
        let mut exists = 0;
        let request = zova_sys::zova_vector_exists_request {
            db: self.inner.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            vector_id: vector_id.as_ptr(),
            out_exists: &mut exists,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_vector_exists(&request) })?;
        Ok(exists != 0)
    }

    pub fn delete_vector(&self, collection_name: &str, vector_id: &str) -> Result<()> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let vector_id = cstring(vector_id, "vector id")?;
        let _guard = self.inner.enter()?;
        let request = zova_sys::zova_vector_delete_request {
            db: self.inner.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            vector_id: vector_id.as_ptr(),
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_vector_delete(&request) })
    }

    pub fn delete_vectors(&self, collection_name: &str, vector_ids: &[&str]) -> Result<()> {
        let _guard = self.inner.enter()?;
        delete_vectors_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            collection_name,
            vector_ids,
        )
    }

    pub fn search_vectors(
        &self,
        collection_name: &str,
        query: VectorValues<'_>,
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let _guard = self.inner.enter()?;
        let mut results = empty_search_results();
        let request = zova_sys::zova_vector_search_request {
            db: self.inner.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            query: query.to_c(),
            limit,
            out_results: &mut results,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_vector_search(&request) })?;
        take_search_results(&mut results)
    }

    pub fn search_vectors_in(
        &self,
        collection_name: &str,
        query: VectorValues<'_>,
        candidate_ids: &[&str],
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let (candidates, candidate_ptrs) = candidate_ptrs(candidate_ids)?;
        let _guard = self.inner.enter()?;
        let mut results = empty_search_results();
        let request = zova_sys::zova_vector_search_in_request {
            db: self.inner.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            query: query.to_c(),
            candidate_ids: if candidate_ptrs.is_empty() {
                ptr::null()
            } else {
                candidate_ptrs.as_ptr()
            },
            candidate_count: candidate_ptrs.len(),
            limit,
            out_results: &mut results,
        };
        let status = self
            .inner
            .status_locked(unsafe { zova_sys::zova_vector_search_in(&request) });
        drop(candidates);
        status?;
        take_search_results(&mut results)
    }

    pub fn search_vectors_within(
        &self,
        collection_name: &str,
        query: VectorValues<'_>,
        max_distance: f64,
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let _guard = self.inner.enter()?;
        let mut results = empty_search_results();
        let request = zova_sys::zova_vector_search_within_request {
            db: self.inner.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            query: query.to_c(),
            max_distance,
            limit,
            out_results: &mut results,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_vector_search_within(&request) })?;
        take_search_results(&mut results)
    }

    pub fn search_vectors_in_within(
        &self,
        collection_name: &str,
        query: VectorValues<'_>,
        candidate_ids: &[&str],
        max_distance: f64,
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let (candidates, candidate_ptrs) = candidate_ptrs(candidate_ids)?;
        let _guard = self.inner.enter()?;
        let mut results = empty_search_results();
        let request = zova_sys::zova_vector_search_in_within_request {
            db: self.inner.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            query: query.to_c(),
            candidate_ids: if candidate_ptrs.is_empty() {
                ptr::null()
            } else {
                candidate_ptrs.as_ptr()
            },
            candidate_count: candidate_ptrs.len(),
            max_distance,
            limit,
            out_results: &mut results,
        };
        let status = self
            .inner
            .status_locked(unsafe { zova_sys::zova_vector_search_in_within(&request) });
        drop(candidates);
        status?;
        take_search_results(&mut results)
    }

    pub fn search_vectors_by_id(
        &self,
        collection_name: &str,
        source_vector_id: &str,
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let source_vector_id = cstring(source_vector_id, "source vector id")?;
        let _guard = self.inner.enter()?;
        let mut results = empty_search_results();
        let request = zova_sys::zova_vector_search_by_id_request {
            db: self.inner.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            source_vector_id: source_vector_id.as_ptr(),
            limit,
            out_results: &mut results,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_vector_search_by_id(&request) })?;
        take_search_results(&mut results)
    }

    pub fn search_vectors_by_id_in(
        &self,
        collection_name: &str,
        source_vector_id: &str,
        candidate_ids: &[&str],
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let source_vector_id = cstring(source_vector_id, "source vector id")?;
        let (candidates, candidate_ptrs) = candidate_ptrs(candidate_ids)?;
        let _guard = self.inner.enter()?;
        let mut results = empty_search_results();
        let request = zova_sys::zova_vector_search_by_id_in_request {
            db: self.inner.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            source_vector_id: source_vector_id.as_ptr(),
            candidate_ids: if candidate_ptrs.is_empty() {
                ptr::null()
            } else {
                candidate_ptrs.as_ptr()
            },
            candidate_count: candidate_ptrs.len(),
            limit,
            out_results: &mut results,
        };
        let status = self
            .inner
            .status_locked(unsafe { zova_sys::zova_vector_search_by_id_in(&request) });
        drop(candidates);
        status?;
        take_search_results(&mut results)
    }

    pub fn search_vectors_by_id_within(
        &self,
        collection_name: &str,
        source_vector_id: &str,
        max_distance: f64,
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let source_vector_id = cstring(source_vector_id, "source vector id")?;
        let _guard = self.inner.enter()?;
        let mut results = empty_search_results();
        let request = zova_sys::zova_vector_search_by_id_within_request {
            db: self.inner.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            source_vector_id: source_vector_id.as_ptr(),
            max_distance,
            limit,
            out_results: &mut results,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_vector_search_by_id_within(&request) })?;
        take_search_results(&mut results)
    }

    pub fn search_vectors_by_id_in_within(
        &self,
        collection_name: &str,
        source_vector_id: &str,
        candidate_ids: &[&str],
        max_distance: f64,
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let source_vector_id = cstring(source_vector_id, "source vector id")?;
        let (candidates, candidate_ptrs) = candidate_ptrs(candidate_ids)?;
        let _guard = self.inner.enter()?;
        let mut results = empty_search_results();
        let request = zova_sys::zova_vector_search_by_id_in_within_request {
            db: self.inner.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            source_vector_id: source_vector_id.as_ptr(),
            candidate_ids: if candidate_ptrs.is_empty() {
                ptr::null()
            } else {
                candidate_ptrs.as_ptr()
            },
            candidate_count: candidate_ptrs.len(),
            max_distance,
            limit,
            out_results: &mut results,
        };
        let status = self
            .inner
            .status_locked(unsafe { zova_sys::zova_vector_search_by_id_in_within(&request) });
        drop(candidates);
        status?;
        take_search_results(&mut results)
    }

    pub fn create_graph(&self, name: &str) -> Result<()> {
        let _guard = self.inner.enter()?;
        create_graph_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
        )
    }

    pub fn has_graph(&self, name: &str) -> Result<bool> {
        let _guard = self.inner.enter()?;
        has_graph_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
        )
    }

    pub fn graph_info(&self, name: &str) -> Result<GraphInfo> {
        let _guard = self.inner.enter()?;
        graph_info_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
        )
    }

    pub fn list_graphs(&self) -> Result<Vec<GraphInfo>> {
        let _guard = self.inner.enter()?;
        list_graphs_raw(self.inner.raw_ptr(), |status| {
            self.inner.status_locked(status)
        })
    }

    pub fn delete_graph(&self, name: &str) -> Result<()> {
        let _guard = self.inner.enter()?;
        delete_graph_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
        )
    }

    pub fn put_graph_node(&self, input: GraphNodeInput<'_>) -> Result<()> {
        let _guard = self.inner.enter()?;
        put_graph_node_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            input,
        )
    }

    pub fn put_graph_nodes(&self, inputs: &[GraphNodeInput<'_>]) -> Result<()> {
        let _guard = self.inner.enter()?;
        put_graph_nodes_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            inputs,
        )
    }

    pub fn get_graph_node(&self, graph_name: &str, node_id: &str) -> Result<GraphNode> {
        let _guard = self.inner.enter()?;
        get_graph_node_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            node_id,
        )
    }

    pub fn has_graph_node(&self, graph_name: &str, node_id: &str) -> Result<bool> {
        let _guard = self.inner.enter()?;
        has_graph_node_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            node_id,
        )
    }

    pub fn delete_graph_node(&self, graph_name: &str, node_id: &str) -> Result<()> {
        let _guard = self.inner.enter()?;
        delete_graph_node_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            node_id,
        )
    }

    pub fn delete_graph_nodes(&self, graph_name: &str, node_ids: &[&str]) -> Result<()> {
        let _guard = self.inner.enter()?;
        delete_graph_nodes_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            node_ids,
        )
    }

    pub fn put_graph_edge(&self, input: GraphEdgeInput<'_>) -> Result<()> {
        let _guard = self.inner.enter()?;
        put_graph_edge_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            input,
        )
    }

    pub fn put_graph_edges(&self, inputs: &[GraphEdgeInput<'_>]) -> Result<()> {
        let _guard = self.inner.enter()?;
        put_graph_edges_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            inputs,
        )
    }

    pub fn get_graph_edge(
        &self,
        graph_name: &str,
        from_node_id: &str,
        edge_type: &str,
        to_node_id: &str,
    ) -> Result<GraphEdge> {
        let _guard = self.inner.enter()?;
        get_graph_edge_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            from_node_id,
            edge_type,
            to_node_id,
        )
    }

    pub fn has_graph_edge(
        &self,
        graph_name: &str,
        from_node_id: &str,
        edge_type: &str,
        to_node_id: &str,
    ) -> Result<bool> {
        let _guard = self.inner.enter()?;
        has_graph_edge_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            from_node_id,
            edge_type,
            to_node_id,
        )
    }

    pub fn delete_graph_edge(&self, input: GraphEdgeInput<'_>) -> Result<()> {
        let _guard = self.inner.enter()?;
        delete_graph_edge_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            input,
        )
    }

    pub fn delete_graph_edges(&self, inputs: &[GraphEdgeInput<'_>]) -> Result<()> {
        let _guard = self.inner.enter()?;
        delete_graph_edges_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            inputs,
        )
    }

    pub fn graph_degree(&self, options: GraphDegreeOptions<'_>) -> Result<u64> {
        let _guard = self.inner.enter()?;
        graph_degree_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            options,
        )
    }

    pub fn graph_neighbors(
        &self,
        options: GraphNeighborsOptions<'_>,
    ) -> Result<Vec<GraphNeighbor>> {
        let _guard = self.inner.enter()?;
        graph_neighbors_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            options,
        )
    }

    pub fn graph_walk(&self, options: GraphWalkOptions<'_>) -> Result<Vec<GraphWalkItem>> {
        let _guard = self.inner.enter()?;
        graph_walk_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            options,
        )
    }

    pub fn put_graph_nodes_keyed(&self, inputs: &[GraphNodeInput<'_>]) -> Result<Vec<i64>> {
        let _guard = self.inner.enter()?;
        put_graph_nodes_keyed_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            inputs,
        )
    }

    pub fn put_graph_edges_keyed(&self, inputs: &[GraphEdgeInput<'_>]) -> Result<Vec<i64>> {
        let _guard = self.inner.enter()?;
        put_graph_edges_keyed_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            inputs,
        )
    }

    pub fn get_graph_nodes_keyed(
        &self,
        graph_name: &str,
        node_keys: &[i64],
    ) -> Result<Vec<Option<GraphKeyedNode>>> {
        let _guard = self.inner.enter()?;
        get_graph_nodes_keyed_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            node_keys,
        )
    }

    pub fn get_graph_edges_keyed(
        &self,
        graph_name: &str,
        edge_keys: &[i64],
    ) -> Result<Vec<Option<GraphKeyedEdge>>> {
        let _guard = self.inner.enter()?;
        get_graph_edges_keyed_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            edge_keys,
        )
    }

    pub fn graph_neighbors_keyed(
        &self,
        options: GraphNeighborsOptions<'_>,
    ) -> Result<Vec<GraphKeyedNeighbor>> {
        let _guard = self.inner.enter()?;
        graph_neighbors_keyed_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            options,
        )
    }

    pub fn graph_degrees_keyed(&self, options: GraphKeyedDegreeOptions<'_>) -> Result<Vec<u64>> {
        let _guard = self.inner.enter()?;
        graph_degrees_keyed_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            options,
        )
    }

    pub fn get_graph_edge_payloads(
        &self,
        graph_name: &str,
        edge_keys: &[i64],
    ) -> Result<Vec<Option<Vec<u8>>>> {
        let _guard = self.inner.enter()?;
        get_graph_edge_payloads_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            edge_keys,
        )
    }

    pub fn replace_graph_edge_payloads(
        &self,
        graph_name: &str,
        replacements: &[GraphEdgePayloadReplacement<'_>],
    ) -> Result<()> {
        let _guard = self.inner.enter()?;
        replace_graph_edge_payloads_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            replacements,
        )
    }

    pub fn graph_scan(&self, options: GraphScanOptions<'_>) -> Result<GraphScanPage> {
        let _guard = self.inner.enter()?;
        graph_scan_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            options,
        )
    }

    pub fn graph_walk_direction(
        &self,
        options: GraphWalkDirectionOptions<'_>,
    ) -> Result<Vec<GraphWalkItem>> {
        let _guard = self.inner.enter()?;
        graph_walk_direction_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            options,
        )
    }

    pub fn graph_walk_direction_profiled(
        &self,
        options: GraphWalkDirectionOptions<'_>,
    ) -> Result<(Vec<GraphWalkItem>, GraphWalkProfile)> {
        let _guard = self.inner.enter()?;
        graph_walk_direction_profiled_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            options,
        )
    }

    pub fn build_fresh_graph_keyed(
        &self,
        graph_name: &str,
        nodes: &[GraphFreshNodeInput<'_>],
        edges: &[GraphFreshEdgeInput<'_>],
    ) -> Result<GraphFreshKeys> {
        let _guard = self.inner.enter()?;
        build_fresh_graph_keyed_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            nodes,
            edges,
            false,
        )
    }

    pub fn build_fresh_graph_prepared_keyed(
        &self,
        graph_name: &str,
        nodes: &[GraphFreshNodeInput<'_>],
        edges: &[GraphFreshEdgeInput<'_>],
    ) -> Result<GraphFreshKeys> {
        let _guard = self.inner.enter()?;
        build_fresh_graph_keyed_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            nodes,
            edges,
            true,
        )
    }

    pub fn build_fresh_graph_prepared_keyed_with_payloads(
        &self,
        graph_name: &str,
        nodes: &[GraphFreshNodeInput<'_>],
        edges: &[GraphFreshEdgePayloadInput<'_>],
    ) -> Result<GraphFreshKeys> {
        let _guard = self.inner.enter()?;
        build_fresh_graph_prepared_keyed_with_payloads_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            nodes,
            edges,
        )
    }

    pub fn search_vectors_multi_i8(
        &self,
        options: VectorMultiI8SearchOptions<'_>,
    ) -> Result<Vec<VectorSearchResult>> {
        let _guard = self.inner.enter()?;
        search_vectors_multi_i8_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            options,
        )
    }

    /// Start a fresh-build session; see [`Database::begin_fresh_build`](crate::Database::begin_fresh_build).
    pub fn begin_fresh_build(&self) -> Result<SharedFreshBuild> {
        let _guard = self.inner.enter()?;
        let session = FreshSession::begin(self.inner.raw_ptr(), |status| {
            self.inner.status_locked(status)
        })?;
        Ok(SharedFreshBuild {
            inner: Arc::clone(&self.inner),
            session,
        })
    }

    pub fn extension_upgrade(&self, name: &str) -> Result<()> {
        let _guard = self.inner.enter()?;
        extension_upgrade_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
        )
    }

    pub fn extension_rebuild(&self, name: &str) -> Result<()> {
        let _guard = self.inner.enter()?;
        extension_rebuild_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
        )
    }

    /// Register a scalar SQL function on this connection. See
    /// [`Database::register_function`]. The function runs on whichever thread
    /// steps a statement, one call at a time.
    pub fn register_function<F>(
        &self,
        name: &str,
        arity: i32,
        flags: SqlFunctionFlags,
        function: F,
    ) -> Result<()>
    where
        F: Fn(&[SqlValue<'_>]) -> SqlFunctionResult + Send + 'static,
    {
        let _guard = self.inner.enter()?;
        register_function_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
            arity,
            flags,
            function,
        )
    }

    pub fn install_extension(&self, name: &str) -> Result<()> {
        let _guard = self.inner.enter()?;
        install_extension_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
        )
    }

    pub fn list_extensions(&self) -> Result<Vec<ExtensionInfo>> {
        let _guard = self.inner.enter()?;
        list_extensions_raw(self.inner.raw_ptr(), |status| {
            self.inner.status_locked(status)
        })
    }

    pub fn extension_info(&self, name: &str) -> Result<ExtensionInfo> {
        let _guard = self.inner.enter()?;
        extension_info_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
        )
    }

    pub fn check_extension(&self, name: &str) -> Result<()> {
        let _guard = self.inner.enter()?;
        check_extension_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
        )
    }

    pub fn check_extensions(&self) -> Result<()> {
        let _guard = self.inner.enter()?;
        check_extensions_raw(self.inner.raw_ptr(), |status| {
            self.inner.status_locked(status)
        })
    }

    pub fn drop_extension(&self, name: &str) -> Result<()> {
        let _guard = self.inner.enter()?;
        drop_extension_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
        )
    }

    fn open_or_create(path: impl AsRef<Path>, create: bool) -> Result<Self> {
        let path = path_to_cstring(path.as_ref())?;
        let mut db = ptr::null_mut();
        let mut message = empty_message();
        let request = zova_sys::zova_database_open_request {
            path: path.as_ptr(),
            out_db: &mut db,
            out_error_message: &mut message,
        };
        let status = unsafe {
            if create {
                zova_sys::zova_database_create(&request)
            } else {
                zova_sys::zova_database_open(&request)
            }
        };
        if status != zova_sys::ZOVA_OK {
            return Err(Error::from_status(status, take_message(&mut message)));
        }
        Self::from_raw(db)
    }

    fn from_raw(raw: *mut zova_sys::zova_database) -> Result<Self> {
        let raw = NonNull::new(raw)
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None))?;
        Ok(Self {
            inner: Arc::new(SharedDatabaseInner {
                raw,
                mutex: Mutex::new(()),
                turn: Mutex::new(()),
                cleanup_failed: AtomicBool::new(false),
                parent: None,
            }),
        })
    }

    fn simple(
        &self,
        function: unsafe extern "C" fn(
            *const zova_sys::zova_database_simple_request,
        ) -> zova_sys::zova_status,
    ) -> Result<()> {
        let _guard = self.inner.enter()?;
        let request = zova_sys::zova_database_simple_request {
            db: self.inner.raw_ptr(),
        };
        self.inner.status_locked(unsafe { function(&request) })
    }

    fn savepoint_call(
        &self,
        name: &str,
        function: unsafe extern "C" fn(
            *const zova_sys::zova_database_savepoint_request,
        ) -> zova_sys::zova_status,
    ) -> Result<()> {
        let name = cstring(name, "savepoint name")?;
        let _guard = self.inner.enter()?;
        let request = zova_sys::zova_database_savepoint_request {
            db: self.inner.raw_ptr(),
            name: name.as_ptr(),
        };
        self.inner.status_locked(unsafe { function(&request) })
    }

    fn transaction_with<T>(
        &self,
        begin: unsafe extern "C" fn(
            *const zova_sys::zova_database_simple_request,
        ) -> zova_sys::zova_status,
        f: impl FnOnce(&mut SharedDatabaseGuard<'_>) -> Result<T>,
    ) -> Result<T> {
        self.with_exclusive(|guard| {
            guard.simple_locked(begin)?;

            // Armed for the whole scope so a panic in `f` still rolls the
            // transaction back before the connection lock is released.
            let mut cleanup = ScopeCleanup::transaction(guard.inner);
            match f(guard) {
                Ok(value) => match guard.commit_locked() {
                    Ok(()) => {
                        cleanup.disarm();
                        Ok(value)
                    }
                    Err(error) => {
                        // A failed commit leaves the scope armed so the cleanup
                        // guard still discards the uncommitted writes.
                        drop(cleanup);
                        Err(error)
                    }
                },
                Err(error) => {
                    drop(cleanup);
                    Err(error)
                }
            }
        })
    }
}

impl SharedDatabaseGuard<'_> {
    pub fn exec(&mut self, sql: &str) -> Result<()> {
        self.inner.ensure_usable()?;
        let sql = cstring(sql, "sql")?;
        let request = zova_sys::zova_database_exec_request {
            db: self.inner.raw_ptr(),
            sql: sql.as_ptr(),
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_database_exec(&request) })
    }

    /// Get one key-value entry. Returns `Ok(None)` when the key is absent.
    pub fn kv_get(&mut self, namespace: &[u8], key: &[u8]) -> Result<Option<Vec<u8>>> {
        self.inner.ensure_usable()?;
        let db = self.inner.raw_ptr();
        let status = |status| self.inner.status_locked(status);
        kv_get_raw(db, status, namespace, key)
    }

    /// Get several key-value entries, preserving input order and duplicates.
    /// Missing keys map to `None`.
    pub fn kv_get_many(
        &mut self,
        namespace: &[u8],
        keys: &[&[u8]],
    ) -> Result<Vec<Option<Vec<u8>>>> {
        self.inner.ensure_usable()?;
        let db = self.inner.raw_ptr();
        let status = |status| self.inner.status_locked(status);
        kv_get_many_raw(db, status, namespace, keys)
    }

    /// Insert or replace one key-value entry.
    pub fn kv_put(&mut self, namespace: &[u8], key: &[u8], value: &[u8]) -> Result<()> {
        self.inner.ensure_usable()?;
        let db = self.inner.raw_ptr();
        let status = |status| self.inner.status_locked(status);
        kv_put_raw(db, status, namespace, key, value)
    }

    /// Insert or replace several key-value entries in one atomic operation.
    pub fn kv_put_many(&mut self, namespace: &[u8], entries: &[KvEntry<'_>]) -> Result<()> {
        self.inner.ensure_usable()?;
        let db = self.inner.raw_ptr();
        let status = |status| self.inner.status_locked(status);
        kv_put_many_raw(db, status, namespace, entries)
    }

    /// Delete one key-value entry. Deleting a missing key is not an error.
    pub fn kv_delete(&mut self, namespace: &[u8], key: &[u8]) -> Result<()> {
        self.inner.ensure_usable()?;
        let db = self.inner.raw_ptr();
        let status = |status| self.inner.status_locked(status);
        kv_delete_raw(db, status, namespace, key)
    }

    /// Delete several key-value entries in one atomic operation. Missing keys
    /// are ignored.
    pub fn kv_delete_many(&mut self, namespace: &[u8], keys: &[&[u8]]) -> Result<()> {
        self.inner.ensure_usable()?;
        let db = self.inner.raw_ptr();
        let status = |status| self.inner.status_locked(status);
        kv_delete_many_raw(db, status, namespace, keys)
    }

    /// Count entries in a namespace.
    pub fn kv_count(&mut self, namespace: &[u8]) -> Result<u64> {
        self.inner.ensure_usable()?;
        let db = self.inner.raw_ptr();
        let status = |status| self.inner.status_locked(status);
        kv_count_raw(db, status, namespace)
    }

    /// Delete every entry in a namespace. An empty namespace is not an error.
    pub fn kv_clear_namespace(&mut self, namespace: &[u8]) -> Result<()> {
        self.inner.ensure_usable()?;
        let db = self.inner.raw_ptr();
        let status = |status| self.inner.status_locked(status);
        kv_clear_namespace_raw(db, status, namespace)
    }

    pub fn notify(&mut self, channel: &str, payload: &str) -> Result<()> {
        self.inner.ensure_usable()?;
        notify_raw(self.inner.raw_ptr(), channel, payload)
    }

    pub fn prepare(&mut self, sql: &str) -> Result<SharedGuardStatement<'_>> {
        self.inner.ensure_usable()?;
        let sql = cstring(sql, "sql")?;
        let mut statement = ptr::null_mut();
        let request = zova_sys::zova_database_prepare_request {
            db: self.inner.raw_ptr(),
            sql: sql.as_ptr(),
            out_statement: &mut statement,
        };
        self.inner
            .status_locked(unsafe { zova_sys::zova_database_prepare(&request) })?;
        let raw = NonNull::new(statement)
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None))?;
        Ok(SharedGuardStatement {
            raw: Some(raw),
            inner: self.inner,
            _guard: PhantomData,
        })
    }

    pub fn last_insert_rowid(&mut self) -> Result<i64> {
        self.inner.ensure_usable()?;
        self.inner.last_insert_rowid_locked()
    }

    pub fn changes(&mut self) -> Result<i64> {
        self.inner.ensure_usable()?;
        self.inner.changes_locked()
    }

    pub fn total_changes(&mut self) -> Result<i64> {
        self.inner.ensure_usable()?;
        self.inner.total_changes_locked()
    }

    pub fn savepoint(&mut self, name: &str) -> Result<()> {
        self.inner.ensure_usable()?;
        self.savepoint_locked(name, zova_sys::zova_database_savepoint)
    }

    pub fn rollback_to_savepoint(&mut self, name: &str) -> Result<()> {
        self.inner.ensure_usable()?;
        self.savepoint_locked(name, zova_sys::zova_database_rollback_to_savepoint)
    }

    pub fn release_savepoint(&mut self, name: &str) -> Result<()> {
        self.inner.ensure_usable()?;
        self.savepoint_locked(name, zova_sys::zova_database_release_savepoint)
    }

    /// Run `f` inside one named savepoint on the caller's transaction stack.
    ///
    /// A returned `Err` rolls back to the savepoint. A panic unwinding the
    /// closure does the same while the exclusive connection lock is still held,
    /// and then propagates unchanged.
    pub fn with_savepoint<T>(
        &mut self,
        name: &str,
        f: impl FnOnce(&mut SharedDatabaseGuard<'_>) -> Result<T>,
    ) -> Result<T> {
        self.inner.ensure_usable()?;
        let owned = !self.inner.in_transaction_locked()?;
        self.savepoint(name)?;

        // Armed for the whole scope so a panic in `f` rolls back to the
        // savepoint instead of leaving its writes pending in the caller scope.
        let mut cleanup = ScopeCleanup::savepoint(self.inner, name, owned);
        match f(self) {
            Ok(value) => {
                self.release_savepoint(name)?;
                cleanup.disarm();
                Ok(value)
            }
            Err(error) => {
                drop(cleanup);
                Err(error)
            }
        }
    }

    pub fn create_graph(&mut self, name: &str) -> Result<()> {
        self.inner.ensure_usable()?;
        create_graph_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
        )
    }

    pub fn has_graph(&mut self, name: &str) -> Result<bool> {
        self.inner.ensure_usable()?;
        has_graph_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
        )
    }

    pub fn graph_info(&mut self, name: &str) -> Result<GraphInfo> {
        self.inner.ensure_usable()?;
        graph_info_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
        )
    }

    pub fn list_graphs(&mut self) -> Result<Vec<GraphInfo>> {
        self.inner.ensure_usable()?;
        list_graphs_raw(self.inner.raw_ptr(), |status| {
            self.inner.status_locked(status)
        })
    }

    pub fn delete_graph(&mut self, name: &str) -> Result<()> {
        self.inner.ensure_usable()?;
        delete_graph_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
        )
    }

    pub fn put_graph_node(&mut self, input: GraphNodeInput<'_>) -> Result<()> {
        self.inner.ensure_usable()?;
        put_graph_node_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            input,
        )
    }

    pub fn put_graph_nodes(&mut self, inputs: &[GraphNodeInput<'_>]) -> Result<()> {
        self.inner.ensure_usable()?;
        put_graph_nodes_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            inputs,
        )
    }

    pub fn get_graph_node(&mut self, graph_name: &str, node_id: &str) -> Result<GraphNode> {
        self.inner.ensure_usable()?;
        get_graph_node_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            node_id,
        )
    }

    pub fn has_graph_node(&mut self, graph_name: &str, node_id: &str) -> Result<bool> {
        self.inner.ensure_usable()?;
        has_graph_node_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            node_id,
        )
    }

    pub fn delete_graph_node(&mut self, graph_name: &str, node_id: &str) -> Result<()> {
        self.inner.ensure_usable()?;
        delete_graph_node_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            node_id,
        )
    }

    pub fn delete_graph_nodes(&mut self, graph_name: &str, node_ids: &[&str]) -> Result<()> {
        self.inner.ensure_usable()?;
        delete_graph_nodes_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            node_ids,
        )
    }

    pub fn put_graph_edge(&mut self, input: GraphEdgeInput<'_>) -> Result<()> {
        self.inner.ensure_usable()?;
        put_graph_edge_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            input,
        )
    }

    pub fn put_graph_edges(&mut self, inputs: &[GraphEdgeInput<'_>]) -> Result<()> {
        self.inner.ensure_usable()?;
        put_graph_edges_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            inputs,
        )
    }

    pub fn get_graph_edge(
        &mut self,
        graph_name: &str,
        from_node_id: &str,
        edge_type: &str,
        to_node_id: &str,
    ) -> Result<GraphEdge> {
        self.inner.ensure_usable()?;
        get_graph_edge_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            from_node_id,
            edge_type,
            to_node_id,
        )
    }

    pub fn has_graph_edge(
        &mut self,
        graph_name: &str,
        from_node_id: &str,
        edge_type: &str,
        to_node_id: &str,
    ) -> Result<bool> {
        self.inner.ensure_usable()?;
        has_graph_edge_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            from_node_id,
            edge_type,
            to_node_id,
        )
    }

    pub fn delete_graph_edge(&mut self, input: GraphEdgeInput<'_>) -> Result<()> {
        self.inner.ensure_usable()?;
        delete_graph_edge_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            input,
        )
    }

    pub fn delete_graph_edges(&mut self, inputs: &[GraphEdgeInput<'_>]) -> Result<()> {
        self.inner.ensure_usable()?;
        delete_graph_edges_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            inputs,
        )
    }

    pub fn graph_degree(&mut self, options: GraphDegreeOptions<'_>) -> Result<u64> {
        self.inner.ensure_usable()?;
        graph_degree_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            options,
        )
    }

    pub fn graph_neighbors(
        &mut self,
        options: GraphNeighborsOptions<'_>,
    ) -> Result<Vec<GraphNeighbor>> {
        self.inner.ensure_usable()?;
        graph_neighbors_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            options,
        )
    }

    pub fn graph_walk(&mut self, options: GraphWalkOptions<'_>) -> Result<Vec<GraphWalkItem>> {
        self.inner.ensure_usable()?;
        graph_walk_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            options,
        )
    }

    pub fn put_graph_nodes_keyed(&mut self, inputs: &[GraphNodeInput<'_>]) -> Result<Vec<i64>> {
        self.inner.ensure_usable()?;
        put_graph_nodes_keyed_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            inputs,
        )
    }

    pub fn put_graph_edges_keyed(&mut self, inputs: &[GraphEdgeInput<'_>]) -> Result<Vec<i64>> {
        self.inner.ensure_usable()?;
        put_graph_edges_keyed_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            inputs,
        )
    }

    pub fn get_graph_nodes_keyed(
        &mut self,
        graph_name: &str,
        node_keys: &[i64],
    ) -> Result<Vec<Option<GraphKeyedNode>>> {
        self.inner.ensure_usable()?;
        get_graph_nodes_keyed_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            node_keys,
        )
    }

    pub fn get_graph_edges_keyed(
        &mut self,
        graph_name: &str,
        edge_keys: &[i64],
    ) -> Result<Vec<Option<GraphKeyedEdge>>> {
        self.inner.ensure_usable()?;
        get_graph_edges_keyed_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            edge_keys,
        )
    }

    pub fn graph_neighbors_keyed(
        &mut self,
        options: GraphNeighborsOptions<'_>,
    ) -> Result<Vec<GraphKeyedNeighbor>> {
        self.inner.ensure_usable()?;
        graph_neighbors_keyed_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            options,
        )
    }

    pub fn graph_degrees_keyed(
        &mut self,
        options: GraphKeyedDegreeOptions<'_>,
    ) -> Result<Vec<u64>> {
        self.inner.ensure_usable()?;
        graph_degrees_keyed_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            options,
        )
    }

    pub fn get_graph_edge_payloads(
        &mut self,
        graph_name: &str,
        edge_keys: &[i64],
    ) -> Result<Vec<Option<Vec<u8>>>> {
        self.inner.ensure_usable()?;
        get_graph_edge_payloads_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            edge_keys,
        )
    }

    pub fn replace_graph_edge_payloads(
        &mut self,
        graph_name: &str,
        replacements: &[GraphEdgePayloadReplacement<'_>],
    ) -> Result<()> {
        self.inner.ensure_usable()?;
        replace_graph_edge_payloads_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            replacements,
        )
    }

    pub fn graph_scan(&mut self, options: GraphScanOptions<'_>) -> Result<GraphScanPage> {
        self.inner.ensure_usable()?;
        graph_scan_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            options,
        )
    }

    pub fn graph_walk_direction(
        &mut self,
        options: GraphWalkDirectionOptions<'_>,
    ) -> Result<Vec<GraphWalkItem>> {
        self.inner.ensure_usable()?;
        graph_walk_direction_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            options,
        )
    }

    pub fn graph_walk_direction_profiled(
        &mut self,
        options: GraphWalkDirectionOptions<'_>,
    ) -> Result<(Vec<GraphWalkItem>, GraphWalkProfile)> {
        self.inner.ensure_usable()?;
        graph_walk_direction_profiled_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            options,
        )
    }

    pub fn build_fresh_graph_keyed(
        &mut self,
        graph_name: &str,
        nodes: &[GraphFreshNodeInput<'_>],
        edges: &[GraphFreshEdgeInput<'_>],
    ) -> Result<GraphFreshKeys> {
        self.inner.ensure_usable()?;
        build_fresh_graph_keyed_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            nodes,
            edges,
            false,
        )
    }

    pub fn build_fresh_graph_prepared_keyed(
        &mut self,
        graph_name: &str,
        nodes: &[GraphFreshNodeInput<'_>],
        edges: &[GraphFreshEdgeInput<'_>],
    ) -> Result<GraphFreshKeys> {
        self.inner.ensure_usable()?;
        build_fresh_graph_keyed_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            nodes,
            edges,
            true,
        )
    }

    pub fn build_fresh_graph_prepared_keyed_with_payloads(
        &mut self,
        graph_name: &str,
        nodes: &[GraphFreshNodeInput<'_>],
        edges: &[GraphFreshEdgePayloadInput<'_>],
    ) -> Result<GraphFreshKeys> {
        self.inner.ensure_usable()?;
        build_fresh_graph_prepared_keyed_with_payloads_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            graph_name,
            nodes,
            edges,
        )
    }

    pub fn extension_upgrade(&mut self, name: &str) -> Result<()> {
        self.inner.ensure_usable()?;
        extension_upgrade_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
        )
    }

    pub fn extension_rebuild(&mut self, name: &str) -> Result<()> {
        self.inner.ensure_usable()?;
        extension_rebuild_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
        )
    }

    pub fn register_function<F>(
        &mut self,
        name: &str,
        arity: i32,
        flags: SqlFunctionFlags,
        function: F,
    ) -> Result<()>
    where
        F: Fn(&[SqlValue<'_>]) -> SqlFunctionResult + Send + 'static,
    {
        self.inner.ensure_usable()?;
        register_function_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
            arity,
            flags,
            function,
        )
    }

    pub fn install_extension(&mut self, name: &str) -> Result<()> {
        self.inner.ensure_usable()?;
        install_extension_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
        )
    }

    pub fn list_extensions(&mut self) -> Result<Vec<ExtensionInfo>> {
        self.inner.ensure_usable()?;
        list_extensions_raw(self.inner.raw_ptr(), |status| {
            self.inner.status_locked(status)
        })
    }

    pub fn extension_info(&mut self, name: &str) -> Result<ExtensionInfo> {
        self.inner.ensure_usable()?;
        extension_info_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
        )
    }

    pub fn check_extension(&mut self, name: &str) -> Result<()> {
        self.inner.ensure_usable()?;
        check_extension_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
        )
    }

    pub fn check_extensions(&mut self) -> Result<()> {
        self.inner.ensure_usable()?;
        check_extensions_raw(self.inner.raw_ptr(), |status| {
            self.inner.status_locked(status)
        })
    }

    pub fn drop_extension(&mut self, name: &str) -> Result<()> {
        self.inner.ensure_usable()?;
        drop_extension_raw(
            self.inner.raw_ptr(),
            |status| self.inner.status_locked(status),
            name,
        )
    }

    fn simple_locked(
        &self,
        function: unsafe extern "C" fn(
            *const zova_sys::zova_database_simple_request,
        ) -> zova_sys::zova_status,
    ) -> Result<()> {
        self.inner.simple_locked(function)
    }

    fn savepoint_locked(
        &self,
        name: &str,
        function: unsafe extern "C" fn(
            *const zova_sys::zova_database_savepoint_request,
        ) -> zova_sys::zova_status,
    ) -> Result<()> {
        self.inner.savepoint_locked(name, function)
    }

    fn commit_locked(&self) -> Result<()> {
        self.inner.commit_locked()
    }
}

macro_rules! impl_shared_statement_api {
    ($statement:ty) => {
        pub fn parameter_count(&mut self) -> Result<usize> {
            self.with_raw(|raw, inner| statement_parameter_count(raw, inner))
        }

        pub fn parameter_index(&mut self, name: &str) -> Result<Option<usize>> {
            let name = cstring(name, "parameter name")?;
            self.with_raw(|raw, inner| statement_parameter_index(raw, inner, &name))
        }

        pub fn bind_null(&mut self, index: usize) -> Result<()> {
            self.with_raw(|raw, inner| statement_bind_null(raw, inner, index))
        }

        pub fn bind_i64(&mut self, index: usize, value: i64) -> Result<()> {
            self.with_raw(|raw, inner| statement_bind_i64(raw, inner, index, value))
        }

        pub fn bind_f64(&mut self, index: usize, value: f64) -> Result<()> {
            self.with_raw(|raw, inner| statement_bind_f64(raw, inner, index, value))
        }

        pub fn bind_text(&mut self, index: usize, value: &str) -> Result<()> {
            self.with_raw(|raw, inner| statement_bind_text(raw, inner, index, value))
        }

        pub fn bind_blob(&mut self, index: usize, value: &[u8]) -> Result<()> {
            self.with_raw(|raw, inner| statement_bind_blob(raw, inner, index, value))
        }

        pub fn step(&mut self) -> Result<Step> {
            self.with_raw(|raw, inner| statement_step(raw, inner))
        }

        pub fn reset(&mut self) -> Result<()> {
            self.with_raw(|raw, inner| statement_reset(raw, inner))
        }

        pub fn clear_bindings(&mut self) -> Result<()> {
            self.with_raw(|raw, inner| statement_clear_bindings(raw, inner))
        }

        pub fn column_count(&mut self) -> Result<usize> {
            self.with_raw(|raw, inner| statement_column_count(raw, inner))
        }

        pub fn column_name(&mut self, index: usize) -> Result<String> {
            self.with_raw(|raw, inner| statement_column_name(raw, inner, index))
        }

        pub fn column_type(&mut self, index: usize) -> Result<ColumnType> {
            self.with_raw(|raw, inner| statement_column_type(raw, inner, index))
        }

        pub fn column_i64(&mut self, index: usize) -> Result<i64> {
            self.with_raw(|raw, inner| statement_column_i64(raw, inner, index))
        }

        pub fn column_f64(&mut self, index: usize) -> Result<f64> {
            self.with_raw(|raw, inner| statement_column_f64(raw, inner, index))
        }

        pub fn column_text(&mut self, index: usize) -> Result<Option<String>> {
            self.with_raw(|raw, inner| statement_column_text(raw, inner, index))
        }

        pub fn column_blob(&mut self, index: usize) -> Result<Option<Vec<u8>>> {
            self.with_raw(|raw, inner| statement_column_blob(raw, inner, index))
        }
    };
}

impl SharedStatement {
    impl_shared_statement_api!(SharedStatement);

    fn with_raw<T>(
        &mut self,
        f: impl FnOnce(NonNull<zova_sys::zova_statement>, &SharedDatabaseInner) -> Result<T>,
    ) -> Result<T> {
        let raw = self.raw()?;
        let _guard = self.database.enter()?;
        f(raw, &self.database)
    }

    fn raw(&self) -> Result<NonNull<zova_sys::zova_statement>> {
        self.raw
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_MISUSE, None))
    }

    fn destroy(&mut self) {
        if let Some(raw) = self.raw.take() {
            let _guard = self.database.lock();
            unsafe {
                let _ = zova_sys::zova_statement_finalize(raw.as_ptr());
            }
        }
    }
}

impl SharedGuardStatement<'_> {
    impl_shared_statement_api!(SharedGuardStatement<'_>);

    fn with_raw<T>(
        &mut self,
        f: impl FnOnce(NonNull<zova_sys::zova_statement>, &SharedDatabaseInner) -> Result<T>,
    ) -> Result<T> {
        self.inner.ensure_usable()?;
        let raw = self.raw()?;
        f(raw, self.inner)
    }

    fn raw(&self) -> Result<NonNull<zova_sys::zova_statement>> {
        self.raw
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_MISUSE, None))
    }
}

impl SharedObjectWriter {
    pub fn write(&mut self, bytes: &[u8]) -> Result<()> {
        let raw = self.raw()?;
        let database = self.database.clone();
        let _guard = database.enter()?;
        let request = zova_sys::zova_object_writer_write_request {
            writer: raw.as_ptr(),
            data: bytes.as_ptr(),
            len: bytes.len(),
        };
        database.status_locked(unsafe { zova_sys::zova_object_writer_write(&request) })
    }

    pub fn finish(mut self) -> Result<ObjectId> {
        let raw = self.raw()?;
        let database = self.database.clone();
        let _guard = database.enter()?;
        let mut out = zova_sys::zova_object_id { bytes: [0; 32] };
        let request = zova_sys::zova_object_writer_finish_request {
            writer: raw.as_ptr(),
            out_id: &mut out,
        };
        database.status_locked(unsafe { zova_sys::zova_object_writer_finish(&request) })?;
        self.destroy_locked();
        Ok(from_c_object_id(out))
    }

    pub fn cancel(mut self) -> Result<()> {
        let raw = self.raw()?;
        let database = self.database.clone();
        let _guard = database.enter()?;
        let request = zova_sys::zova_object_writer_cancel_request {
            writer: raw.as_ptr(),
        };
        database.status_locked(unsafe { zova_sys::zova_object_writer_cancel(&request) })?;
        self.destroy_locked();
        Ok(())
    }

    fn raw(&self) -> Result<NonNull<zova_sys::zova_object_writer>> {
        self.raw
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_OBJECT_WRITER_CLOSED, None))
    }

    fn destroy_locked(&mut self) {
        if let Some(raw) = self.raw.take() {
            unsafe {
                let _ = zova_sys::zova_object_writer_destroy(raw.as_ptr());
            }
        }
    }

    fn destroy(&mut self) {
        if self.raw.is_none() {
            return;
        }
        let database = self.database.clone();
        let _guard = database.lock();
        self.destroy_locked();
    }
}

impl SharedObjectReader {
    pub fn read(&mut self, buffer: &mut [u8]) -> Result<usize> {
        let raw = self.raw()?;
        let database = self.database.clone();
        let _guard = database.enter()?;
        let mut read = 0;
        let request = zova_sys::zova_object_reader_read_request {
            reader: raw.as_ptr(),
            buffer: buffer.as_mut_ptr(),
            buffer_len: buffer.len(),
            out_read: &mut read,
        };
        database.status_locked(unsafe { zova_sys::zova_object_reader_read(&request) })?;
        Ok(read)
    }

    pub fn close(&mut self) -> Result<()> {
        if self.raw.is_none() {
            return Ok(());
        }
        let database = self.database.clone();
        let _guard = database.enter()?;
        self.destroy_locked(true)
    }

    fn raw(&self) -> Result<NonNull<zova_sys::zova_object_reader>> {
        self.raw
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_OBJECT_READER_CLOSED, None))
    }

    fn destroy_locked(&mut self, report_error: bool) -> Result<()> {
        let Some(raw) = self.raw else {
            return Ok(());
        };
        let mut raw_ptr = raw.as_ptr();
        let request = zova_sys::zova_object_reader_destroy_request {
            reader: &mut raw_ptr,
        };
        let status = unsafe { zova_sys::zova_object_reader_destroy(&request) };
        if status == zova_sys::ZOVA_OK {
            self.raw = None;
            return Ok(());
        }
        if report_error {
            self.database.status_locked(status)
        } else {
            Ok(())
        }
    }

    fn destroy(&mut self) {
        if self.raw.is_none() {
            return;
        }
        let database = self.database.clone();
        let _guard = database.lock();
        let _ = self.destroy_locked(false);
    }
}

impl Drop for SharedObjectReader {
    fn drop(&mut self) {
        self.destroy();
    }
}

impl SharedObjectSeekableReader {
    /// Total object size in bytes.
    pub fn size(&self) -> u64 {
        self.size
    }

    /// Current read position in bytes.
    pub fn position(&self) -> u64 {
        self.position
    }

    fn read_native(&mut self, buffer: &mut [u8]) -> Result<usize> {
        let raw = self.raw()?;
        let database = self.database.clone();
        let _guard = database.enter()?;
        let mut read = 0;
        let request = zova_sys::zova_object_seekable_reader_read_request {
            reader: raw.as_ptr(),
            buffer: buffer.as_mut_ptr(),
            buffer_len: buffer.len(),
            out_read: &mut read,
        };
        database.status_locked(unsafe { zova_sys::zova_object_seekable_reader_read(&request) })?;
        self.position += read as u64;
        Ok(read)
    }

    fn seek_native(&mut self, offset: u64) -> Result<()> {
        let raw = self.raw()?;
        let database = self.database.clone();
        let _guard = database.enter()?;
        let request = zova_sys::zova_object_seekable_reader_seek_request {
            reader: raw.as_ptr(),
            offset,
        };
        database.status_locked(unsafe { zova_sys::zova_object_seekable_reader_seek(&request) })?;
        self.position = offset;
        Ok(())
    }

    /// Explicitly close the reader. Drop also closes it, and repeated calls
    /// are successful no-ops.
    pub fn close(&mut self) -> Result<()> {
        if self.raw.is_none() {
            return Ok(());
        }
        let database = self.database.clone();
        let _guard = database.enter()?;
        self.destroy_locked(true)
    }

    fn raw(&self) -> Result<NonNull<zova_sys::zova_object_seekable_reader>> {
        self.raw
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_OBJECT_READER_CLOSED, None))
    }

    fn destroy_locked(&mut self, report_error: bool) -> Result<()> {
        let Some(raw) = self.raw else {
            return Ok(());
        };
        let mut raw_ptr = raw.as_ptr();
        let request = zova_sys::zova_object_seekable_reader_destroy_request {
            reader: &mut raw_ptr,
        };
        let status = unsafe { zova_sys::zova_object_seekable_reader_destroy(&request) };
        if status == zova_sys::ZOVA_OK {
            self.raw = None;
            return Ok(());
        }
        if report_error {
            self.database.status_locked(status)
        } else {
            Ok(())
        }
    }
}

impl std::io::Read for SharedObjectSeekableReader {
    fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
        self.read_native(buffer).map_err(std::io::Error::other)
    }
}

impl std::io::Seek for SharedObjectSeekableReader {
    fn seek(&mut self, position: std::io::SeekFrom) -> std::io::Result<u64> {
        let target = match position {
            std::io::SeekFrom::Start(offset) => Some(offset),
            std::io::SeekFrom::End(delta) => self.size.checked_add_signed(delta),
            std::io::SeekFrom::Current(delta) => self.position.checked_add_signed(delta),
        };
        let target = target.ok_or_else(|| {
            std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "seek before the start of the object",
            )
        })?;
        self.seek_native(target).map_err(std::io::Error::other)?;
        Ok(target)
    }
}

impl Drop for SharedObjectSeekableReader {
    fn drop(&mut self) {
        if self.raw.is_none() {
            return;
        }
        let database = self.database.clone();
        let _guard = database.lock();
        let _ = self.destroy_locked(false);
    }
}

impl SharedDatabaseInner {
    fn raw_ptr(&self) -> *mut zova_sys::zova_database {
        self.raw.as_ptr()
    }

    /// The `Arc` of [`Self::root`], given `this`, the `Arc` of self.
    fn root_arc(&self, this: &Arc<SharedDatabaseInner>) -> Arc<SharedDatabaseInner> {
        self.parent.clone().unwrap_or_else(|| this.clone())
    }

    /// The handle that owns the connection: the parent of a view, else self.
    fn root(&self) -> &SharedDatabaseInner {
        self.parent.as_deref().unwrap_or(self)
    }

    fn lock(&self) -> MutexGuard<'_, ()> {
        match self.root().mutex.try_lock() {
            Ok(guard) => guard,
            Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
            Err(TryLockError::WouldBlock) => self.lock_in_turn(),
        }
    }

    /// [`Self::lock`] for a call repeated in a loop, such as a build step: a
    /// caller already waiting goes first.
    fn lock_in_turn(&self) -> MutexGuard<'_, ()> {
        let root = self.root();
        let _turn = root
            .turn
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        root.mutex
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Reject work on a handle whose transaction or savepoint state is unknown.
    ///
    /// A failed unwind cleanup leaves the native transaction state unverified,
    /// so the handle is retired instead of being silently reused.
    fn ensure_usable(&self) -> Result<()> {
        if self.root().cleanup_failed.load(Ordering::Acquire) {
            return Err(Error::from_status(
                zova_sys::ZOVA_MISUSE,
                Some(
                    "shared database is unusable: a previous transaction rollback failed"
                        .to_owned(),
                ),
            ));
        }
        Ok(())
    }

    /// Acquire the exclusive connection lock for one operation, refusing to run
    /// on a handle retired by a failed unwind cleanup.
    fn enter(&self) -> Result<MutexGuard<'_, ()>> {
        let guard = self.lock();
        self.ensure_usable()?;
        Ok(guard)
    }

    /// Record an unwind cleanup failure. This runs while the connection lock is
    /// still held and must not itself fail.
    fn record_cleanup_failure(&self) {
        self.root().cleanup_failed.store(true, Ordering::Release);
    }

    fn simple_locked(
        &self,
        function: unsafe extern "C" fn(
            *const zova_sys::zova_database_simple_request,
        ) -> zova_sys::zova_status,
    ) -> Result<()> {
        let request = zova_sys::zova_database_simple_request { db: self.raw_ptr() };
        self.status_locked(unsafe { function(&request) })
    }

    fn savepoint_locked(
        &self,
        name: &str,
        function: unsafe extern "C" fn(
            *const zova_sys::zova_database_savepoint_request,
        ) -> zova_sys::zova_status,
    ) -> Result<()> {
        let name = cstring(name, "savepoint name")?;
        let request = zova_sys::zova_database_savepoint_request {
            db: self.raw_ptr(),
            name: name.as_ptr(),
        };
        self.status_locked(unsafe { function(&request) })
    }

    fn commit_locked(&self) -> Result<()> {
        self.ensure_usable()?;
        self.simple_locked(zova_sys::zova_database_commit)
    }

    fn rollback_locked(&self) -> Result<()> {
        self.simple_locked(zova_sys::zova_database_rollback)
    }

    fn status_locked(&self, status: i32) -> Result<()> {
        if status == zova_sys::ZOVA_OK {
            return Ok(());
        }
        let message = unsafe {
            let ptr = zova_sys::zova_database_last_error_message(self.raw_ptr());
            if ptr.is_null() {
                None
            } else {
                Some(CStr::from_ptr(ptr).to_string_lossy().into_owned())
            }
        };
        Err(Error::from_status(status, message))
    }

    fn last_insert_rowid_locked(&self) -> Result<i64> {
        let mut rowid = 0;
        let request = zova_sys::zova_database_last_insert_rowid_request {
            db: self.raw_ptr(),
            out_rowid: &mut rowid,
        };
        self.status_locked(unsafe { zova_sys::zova_database_last_insert_rowid(&request) })?;
        Ok(rowid)
    }

    fn changes_locked(&self) -> Result<i64> {
        let mut changes = 0;
        let request = zova_sys::zova_database_changes_request {
            db: self.raw_ptr(),
            out_changes: &mut changes,
        };
        self.status_locked(unsafe { zova_sys::zova_database_changes(&request) })?;
        Ok(changes)
    }

    fn in_transaction_locked(&self) -> Result<bool> {
        let mut open = 0;
        let request = zova_sys::zova_database_in_transaction_request {
            db: self.raw_ptr(),
            out_open: &mut open,
        };
        self.status_locked(unsafe { zova_sys::zova_database_in_transaction(&request) })?;
        Ok(open != 0)
    }

    fn total_changes_locked(&self) -> Result<i64> {
        let mut total_changes = 0;
        let request = zova_sys::zova_database_total_changes_request {
            db: self.raw_ptr(),
            out_total_changes: &mut total_changes,
        };
        self.status_locked(unsafe { zova_sys::zova_database_total_changes(&request) })?;
        Ok(total_changes)
    }
}

impl Drop for SharedDatabaseInner {
    fn drop(&mut self) {
        let _guard = self.lock();
        unsafe {
            if self.parent.is_some() {
                zova_sys::zova_database_store_view_free(self.raw.as_ptr());
            } else {
                let _ = zova_sys::zova_database_close(self.raw.as_ptr());
            }
        }
    }
}

impl SharedSubscription {
    pub fn try_receive(&mut self) -> Result<Option<Notification>> {
        let raw = self
            .raw
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_MISUSE, None))?;
        let _guard = self.database.enter()?;
        let mut notification = empty_notification();
        let mut has_notification = 0;
        let request = zova_sys::zova_subscription_try_receive_request {
            subscription: raw.as_ptr(),
            out_notification: &mut notification,
            out_has_notification: &mut has_notification,
        };
        self.database
            .status_locked(unsafe { zova_sys::zova_subscription_try_receive(&request) })?;
        if has_notification == 0 {
            return Ok(None);
        }
        Ok(Some(take_notification(&mut notification)?))
    }

    pub fn close(&mut self) -> Result<()> {
        if let Some(raw) = self.raw {
            let _guard = self.database.enter()?;
            self.database
                .status_locked(unsafe { zova_sys::zova_subscription_close(raw.as_ptr()) })?;
            self.raw = None;
        }
        Ok(())
    }
}

impl Drop for SharedSubscription {
    fn drop(&mut self) {
        if let Some(raw) = self.raw.take() {
            let _guard = self.database.lock();
            unsafe {
                let _ = zova_sys::zova_subscription_close(raw.as_ptr());
            }
        }
    }
}

impl Drop for SharedStatement {
    fn drop(&mut self) {
        self.destroy();
    }
}

impl Drop for SharedGuardStatement<'_> {
    fn drop(&mut self) {
        if let Some(raw) = self.raw.take() {
            unsafe {
                let _ = zova_sys::zova_statement_finalize(raw.as_ptr());
            }
        }
    }
}

impl Drop for SharedObjectWriter {
    fn drop(&mut self) {
        self.destroy();
    }
}

impl fmt::Debug for SharedDatabase {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SharedDatabase").finish_non_exhaustive()
    }
}

impl fmt::Debug for SharedStatement {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SharedStatement").finish_non_exhaustive()
    }
}

impl SharedFreshBuild {
    pub fn table_rows(
        &mut self,
        table_name: &str,
        columns: &[&str],
        values: &[FreshValue<'_>],
    ) -> Result<()> {
        let _guard = self.inner.enter()?;
        let inner = &self.inner;
        self.session.rows(
            |status| inner.status_locked(status),
            table_name,
            columns,
            values,
            false,
        )
    }

    pub fn fts_rows(
        &mut self,
        table_name: &str,
        columns: &[&str],
        values: &[FreshValue<'_>],
    ) -> Result<()> {
        let _guard = self.inner.enter()?;
        let inner = &self.inner;
        self.session.rows(
            |status| inner.status_locked(status),
            table_name,
            columns,
            values,
            true,
        )
    }

    pub fn graph(
        &mut self,
        graph_name: &str,
        nodes: &[FreshNodeInput<'_>],
        edges: &[FreshEdgeInput<'_>],
    ) -> Result<()> {
        let _guard = self.inner.enter()?;
        let inner = &self.inner;
        self.session.graph(
            |status| inner.status_locked(status),
            graph_name,
            nodes,
            edges,
        )
    }

    pub fn vectors(&mut self, collection_name: &str, vectors: &[VectorInput<'_>]) -> Result<()> {
        let _guard = self.inner.enter()?;
        let inner = &self.inner;
        self.session.vectors(
            |status| inner.status_locked(status),
            collection_name,
            vectors,
        )
    }

    pub fn finish(mut self) -> Result<FreshBuildResult> {
        let _guard = self.inner.enter()?;
        let inner = &self.inner;
        self.session.finish(|status| inner.status_locked(status))
    }

    pub fn abort(mut self) -> Result<()> {
        let _guard = self.inner.enter()?;
        let inner = &self.inner;
        self.session.abort(|status| inner.status_locked(status))
    }
}

impl SharedIndexBuild {
    /// [`crate::IndexBuild::step`]; holds the handle's lock for the step.
    /// Calls already waiting for the handle run first.
    pub fn step(&mut self) -> Result<bool> {
        let _guard = self.inner.lock_in_turn();
        self.inner.ensure_usable()?;
        let inner = &self.inner;
        self.raw.step(&mut |s| inner.status_locked(s))
    }

    /// Step until done. Between steps, calls waiting for the handle run.
    pub fn run(&mut self) -> Result<()> {
        while !self.step()? {}
        Ok(())
    }

    /// [`crate::IndexBuild::cancel`].
    pub fn cancel(&mut self) -> Result<()> {
        let _guard = self.inner.enter()?;
        let inner = &self.inner;
        self.raw.cancel(&mut |s| inner.status_locked(s))
    }

    /// [`crate::IndexBuild::progress`].
    pub fn progress(&mut self) -> Result<crate::IndexBuildProgress> {
        let _guard = self.inner.lock();
        let inner = &self.inner;
        self.raw.progress(&mut |s| inner.status_locked(s))
    }

    /// [`crate::IndexBuild::violation`].
    pub fn violation(&mut self) -> Result<Option<crate::IndexBuildViolation>> {
        let _guard = self.inner.lock();
        let inner = &self.inner;
        self.raw.violation(&mut |s| inner.status_locked(s))
    }
}

impl Drop for SharedIndexBuild {
    fn drop(&mut self) {
        let _guard = self.inner.lock();
        self.raw.destroy();
    }
}

impl fmt::Debug for SharedIndexBuild {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SharedIndexBuild").finish_non_exhaustive()
    }
}

impl Drop for SharedFreshBuild {
    fn drop(&mut self) {
        self.session.destroy();
    }
}

impl fmt::Debug for SharedFreshBuild {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SharedFreshBuild").finish_non_exhaustive()
    }
}

impl fmt::Debug for SharedObjectWriter {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SharedObjectWriter").finish_non_exhaustive()
    }
}

fn statement_parameter_count(
    raw: NonNull<zova_sys::zova_statement>,
    inner: &SharedDatabaseInner,
) -> Result<usize> {
    let mut count = 0;
    let request = zova_sys::zova_statement_parameter_count_request {
        statement: raw.as_ptr(),
        out_count: &mut count,
    };
    inner.status_locked(unsafe { zova_sys::zova_statement_parameter_count(&request) })?;
    Ok(count as usize)
}

fn statement_parameter_index(
    raw: NonNull<zova_sys::zova_statement>,
    inner: &SharedDatabaseInner,
    name: &std::ffi::CString,
) -> Result<Option<usize>> {
    let mut index = 0;
    let request = zova_sys::zova_statement_parameter_index_request {
        statement: raw.as_ptr(),
        name: name.as_ptr(),
        out_index: &mut index,
    };
    inner.status_locked(unsafe { zova_sys::zova_statement_parameter_index(&request) })?;
    if index == 0 {
        Ok(None)
    } else {
        Ok(Some(index as usize))
    }
}

fn statement_bind_null(
    raw: NonNull<zova_sys::zova_statement>,
    inner: &SharedDatabaseInner,
    index: usize,
) -> Result<()> {
    let request = zova_sys::zova_statement_bind_null_request {
        statement: raw.as_ptr(),
        index: checked_parameter_index(index)?,
    };
    inner.status_locked(unsafe { zova_sys::zova_statement_bind_null(&request) })
}

fn statement_bind_i64(
    raw: NonNull<zova_sys::zova_statement>,
    inner: &SharedDatabaseInner,
    index: usize,
    value: i64,
) -> Result<()> {
    let request = zova_sys::zova_statement_bind_int64_request {
        statement: raw.as_ptr(),
        index: checked_parameter_index(index)?,
        value,
    };
    inner.status_locked(unsafe { zova_sys::zova_statement_bind_int64(&request) })
}

fn statement_bind_f64(
    raw: NonNull<zova_sys::zova_statement>,
    inner: &SharedDatabaseInner,
    index: usize,
    value: f64,
) -> Result<()> {
    let request = zova_sys::zova_statement_bind_double_request {
        statement: raw.as_ptr(),
        index: checked_parameter_index(index)?,
        value,
    };
    inner.status_locked(unsafe { zova_sys::zova_statement_bind_double(&request) })
}

fn statement_bind_text(
    raw: NonNull<zova_sys::zova_statement>,
    inner: &SharedDatabaseInner,
    index: usize,
    value: &str,
) -> Result<()> {
    let request = zova_sys::zova_statement_bind_text_request {
        statement: raw.as_ptr(),
        index: checked_parameter_index(index)?,
        data: value.as_bytes().as_ptr(),
        len: value.len(),
    };
    inner.status_locked(unsafe { zova_sys::zova_statement_bind_text(&request) })
}

fn statement_bind_blob(
    raw: NonNull<zova_sys::zova_statement>,
    inner: &SharedDatabaseInner,
    index: usize,
    value: &[u8],
) -> Result<()> {
    let request = zova_sys::zova_statement_bind_blob_request {
        statement: raw.as_ptr(),
        index: checked_parameter_index(index)?,
        data: value.as_ptr(),
        len: value.len(),
    };
    inner.status_locked(unsafe { zova_sys::zova_statement_bind_blob(&request) })
}

fn statement_step(
    raw: NonNull<zova_sys::zova_statement>,
    inner: &SharedDatabaseInner,
) -> Result<Step> {
    let mut result = 0;
    let request = zova_sys::zova_statement_step_request {
        statement: raw.as_ptr(),
        out_result: &mut result,
    };
    inner.status_locked(unsafe { zova_sys::zova_statement_step(&request) })?;
    Step::from_raw(result)
}

fn statement_reset(
    raw: NonNull<zova_sys::zova_statement>,
    inner: &SharedDatabaseInner,
) -> Result<()> {
    inner.status_locked(unsafe { zova_sys::zova_statement_reset(raw.as_ptr()) })
}

fn statement_clear_bindings(
    raw: NonNull<zova_sys::zova_statement>,
    inner: &SharedDatabaseInner,
) -> Result<()> {
    inner.status_locked(unsafe { zova_sys::zova_statement_clear_bindings(raw.as_ptr()) })
}

fn statement_column_count(
    raw: NonNull<zova_sys::zova_statement>,
    inner: &SharedDatabaseInner,
) -> Result<usize> {
    let mut count = 0;
    let request = zova_sys::zova_statement_column_count_request {
        statement: raw.as_ptr(),
        out_count: &mut count,
    };
    inner.status_locked(unsafe { zova_sys::zova_statement_column_count(&request) })?;
    Ok(count as usize)
}

fn statement_column_name(
    raw: NonNull<zova_sys::zova_statement>,
    inner: &SharedDatabaseInner,
    index: usize,
) -> Result<String> {
    let mut text = zova_sys::zova_text {
        data: ptr::null_mut(),
        len: 0,
    };
    let request = zova_sys::zova_statement_column_name_request {
        statement: raw.as_ptr(),
        index: checked_index(index)?,
        out_name: &mut text,
    };
    inner.status_locked(unsafe { zova_sys::zova_statement_column_name(&request) })?;
    let bytes = unsafe { std::slice::from_raw_parts(text.data.cast::<u8>(), text.len) };
    let value = String::from_utf8(bytes.to_vec()).map_err(|_| Error::InvalidUtf8Text);
    unsafe {
        zova_sys::zova_text_free(&mut text);
    }
    value
}

fn statement_column_type(
    raw: NonNull<zova_sys::zova_statement>,
    inner: &SharedDatabaseInner,
    index: usize,
) -> Result<ColumnType> {
    let mut value = 0;
    let request = zova_sys::zova_statement_column_type_request {
        statement: raw.as_ptr(),
        index: checked_index(index)?,
        out_type: &mut value,
    };
    inner.status_locked(unsafe { zova_sys::zova_statement_column_type(&request) })?;
    ColumnType::from_raw(value)
}

fn statement_column_i64(
    raw: NonNull<zova_sys::zova_statement>,
    inner: &SharedDatabaseInner,
    index: usize,
) -> Result<i64> {
    let mut value = 0;
    let request = zova_sys::zova_statement_column_int64_request {
        statement: raw.as_ptr(),
        index: checked_index(index)?,
        out_value: &mut value,
    };
    inner.status_locked(unsafe { zova_sys::zova_statement_column_int64(&request) })?;
    Ok(value)
}

fn statement_column_f64(
    raw: NonNull<zova_sys::zova_statement>,
    inner: &SharedDatabaseInner,
    index: usize,
) -> Result<f64> {
    let mut value = 0.0;
    let request = zova_sys::zova_statement_column_double_request {
        statement: raw.as_ptr(),
        index: checked_index(index)?,
        out_value: &mut value,
    };
    inner.status_locked(unsafe { zova_sys::zova_statement_column_double(&request) })?;
    Ok(value)
}

fn statement_column_text(
    raw: NonNull<zova_sys::zova_statement>,
    inner: &SharedDatabaseInner,
    index: usize,
) -> Result<Option<String>> {
    let mut text = zova_sys::zova_text {
        data: ptr::null_mut(),
        len: 0,
    };
    let request = zova_sys::zova_statement_column_text_request {
        statement: raw.as_ptr(),
        index: checked_index(index)?,
        out_text: &mut text,
    };
    inner.status_locked(unsafe { zova_sys::zova_statement_column_text(&request) })?;
    if text.data.is_null() {
        return Ok(None);
    }
    let bytes = unsafe { std::slice::from_raw_parts(text.data.cast::<u8>(), text.len) };
    let value = String::from_utf8(bytes.to_vec()).map_err(|_| Error::InvalidUtf8Text);
    unsafe {
        zova_sys::zova_text_free(&mut text);
    }
    value.map(Some)
}

fn statement_column_blob(
    raw: NonNull<zova_sys::zova_statement>,
    inner: &SharedDatabaseInner,
    index: usize,
) -> Result<Option<Vec<u8>>> {
    let mut buffer = zova_sys::zova_buffer {
        data: ptr::null_mut(),
        len: 0,
    };
    let request = zova_sys::zova_statement_column_blob_request {
        statement: raw.as_ptr(),
        index: checked_index(index)?,
        out_buffer: &mut buffer,
    };
    inner.status_locked(unsafe { zova_sys::zova_statement_column_blob(&request) })?;
    if buffer.data.is_null() {
        return match statement_column_type(raw, inner, index)? {
            ColumnType::Null => Ok(None),
            ColumnType::Blob => Ok(Some(Vec::new())),
            _ => Ok(None),
        };
    }
    let bytes = unsafe { std::slice::from_raw_parts(buffer.data, buffer.len) };
    let value = bytes.to_vec();
    unsafe {
        zova_sys::zova_buffer_free(&mut buffer);
    }
    Ok(Some(value))
}

fn checked_index(index: usize) -> Result<i32> {
    i32::try_from(index).map_err(|_| Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None))
}

fn checked_parameter_index(index: usize) -> Result<i32> {
    if index == 0 {
        return Err(Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None));
    }
    checked_index(index)
}
