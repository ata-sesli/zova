use crate::error::{closed_error, zova_error};
use crate::extension::{
    linked_plugins, py_extension_info, py_extension_infos, PyExtensionInfo, PyLinkedPlugin,
};
use crate::fresh_build::PyFreshBuild;
use crate::graph::{
    direction_from_i32, edge_input_from_py, edge_inputs_from_py, neighbors_options_from_py,
    node_input_from_py, node_inputs_from_py, py_graph_edge, py_graph_info, py_graph_neighbors,
    py_graph_node, py_graph_walk, walk_options_from_py, PyGraphEdge, PyGraphInfo, PyGraphNeighbor,
    PyGraphNode, PyGraphWalkItem,
};
use crate::graph_keyed::{
    fresh_edge_payload_refs, fresh_edge_refs, fresh_edges_from_py, fresh_node_refs,
    fresh_nodes_from_py, py_keyed_edge, py_keyed_neighbors, py_keyed_node, py_scan_page,
    py_walk_profile, walk_direction_options_from_py, PyGraphKeyedEdge, PyGraphKeyedNeighbor,
    PyGraphKeyedNode, PyGraphScanPage, PyGraphWalkProfile,
};
use crate::names;
use crate::notification::PySubscription;
use crate::object::{
    chunk_id_from_py, manifest_chunks_from_py, object_id_from_py, put_options_from_py, PyObjectId,
    PyObjectManifest, PyObjectReader, PyObjectWriter,
};
use crate::pool::without_gil;
use crate::progress::ProgressHandler;
use crate::sql_function;
use crate::statement::PyStatement;
use crate::vector::{
    candidate_refs, collection_options_from_py, py_collection_info, py_search_results, py_vector,
    vector_input_refs, vector_inputs_from_py, vector_values_from_py, PyVector,
    PyVectorCollectionInfo, PyVectorSearchResult,
};
use pyo3::exceptions::PyValueError;
use pyo3::prelude::*;
use pyo3::types::{PyAny, PyBytes};

#[pyclass(name = "Database", unsendable)]
pub(crate) struct PyDatabase {
    inner: Option<zova_rust::Database>,
    /// Set on handles checked out of a `Pool`: `exec` and statement steps
    /// release the GIL so other threads run SQL on other pool handles.
    release_gil: bool,
}

fn extension_options(
    bundles: Option<Vec<String>>,
    trust_store_path: Option<String>,
) -> zova_rust::ExtensionOptions {
    zova_rust::ExtensionOptions {
        bundle_paths: bundles
            .unwrap_or_default()
            .into_iter()
            .map(Into::into)
            .collect(),
        trust_store_path: trust_store_path.map(Into::into),
    }
}

/// Map the native compression code used by the Python wrapper.
pub(crate) fn object_compression(compression: i32) -> PyResult<zova_rust::ObjectCompression> {
    match compression {
        0 => Ok(zova_rust::ObjectCompression::None),
        1 => Ok(zova_rust::ObjectCompression::Lz4),
        other => Err(PyValueError::new_err(format!(
            "unknown object compression: {other}"
        ))),
    }
}

#[pyclass(name = "SavepointContext", unsendable)]
pub(crate) struct PySavepointContext {
    database: Py<PyDatabase>,
    name: String,
    active: bool,
    /// Whether the savepoint started its transaction.
    owned: bool,
}

#[pymethods]
impl PyDatabase {
    /// Create a new `.zova` file. `plugins` adds `LinkedPlugin` descriptors
    /// to the selected bundles. `page_size` sets SQLite's page size in bytes.
    /// It cannot be combined with bundles, a trust store, or plugins.
    #[staticmethod]
    #[pyo3(signature = (path, *, extension_bundles = None, trust_store_path = None, plugins = None, page_size = None))]
    pub(crate) fn create(
        path: &str,
        extension_bundles: Option<Vec<String>>,
        trust_store_path: Option<String>,
        plugins: Option<Vec<PyRef<'_, PyLinkedPlugin>>>,
        page_size: Option<u32>,
    ) -> PyResult<Self> {
        if let Some(page_size) = page_size {
            if extension_bundles.is_some() || trust_store_path.is_some() || plugins.is_some() {
                return Err(PyValueError::new_err(
                    "page_size cannot be combined with extension_bundles, trust_store_path, or plugins",
                ));
            }
            let options = zova_rust::CreateOptions { page_size };
            return Ok(Self {
                release_gil: false,
                inner: Some(
                    zova_rust::Database::create_with_options(path, options).map_err(zova_error)?,
                ),
            });
        }
        let extensions = extension_options(extension_bundles, trust_store_path);
        let database = match plugins {
            Some(plugins) => zova_rust::Database::create_with_plugins(
                path,
                &extensions,
                &linked_plugins(Some(plugins)),
            ),
            None => zova_rust::Database::create_with_extensions(path, &extensions),
        };
        Ok(Self {
            release_gil: false,
            inner: Some(database.map_err(zova_error)?),
        })
    }

    /// Create a new fully initialized volatile in-memory database.
    ///
    /// The database never creates database, WAL, or journal files, is isolated
    /// from every other in-memory database, and is reclaimed when closed.
    #[staticmethod]
    pub(crate) fn create_memory() -> PyResult<Self> {
        Ok(Self {
            release_gil: false,
            inner: Some(zova_rust::Database::create_memory().map_err(zova_error)?),
        })
    }

    /// Open an existing `.zova` file. `plugins` adds `LinkedPlugin`
    /// descriptors to the selected bundles.
    #[staticmethod]
    #[pyo3(signature = (path, *, read_only = false, busy_timeout_ms = 0, extension_bundles = None, trust_store_path = None, plugins = None))]
    pub(crate) fn open(
        path: &str,
        read_only: bool,
        busy_timeout_ms: u32,
        extension_bundles: Option<Vec<String>>,
        trust_store_path: Option<String>,
        plugins: Option<Vec<PyRef<'_, PyLinkedPlugin>>>,
    ) -> PyResult<Self> {
        let extensions = extension_options(extension_bundles, trust_store_path);
        let options = zova_rust::OpenOptions {
            read_only,
            busy_timeout_ms,
        };
        let database = match plugins {
            Some(plugins) => zova_rust::Database::open_with_plugins(
                path,
                options,
                &extensions,
                &linked_plugins(Some(plugins)),
            ),
            None => zova_rust::Database::open_with_extensions(path, options, &extensions),
        };
        Ok(Self {
            release_gil: false,
            inner: Some(database.map_err(zova_error)?),
        })
    }

    /// Open for `extension_upgrade` and `extension_rebuild`. Extension hooks
    /// are not run at open, so this succeeds when an installed extension's
    /// code is missing or outdated. Other arguments follow `open`.
    #[staticmethod]
    #[pyo3(signature = (path, *, read_only = false, busy_timeout_ms = 0, extension_bundles = None, trust_store_path = None, plugins = None))]
    pub(crate) fn open_for_extension_upgrade(
        path: &str,
        read_only: bool,
        busy_timeout_ms: u32,
        extension_bundles: Option<Vec<String>>,
        trust_store_path: Option<String>,
        plugins: Option<Vec<PyRef<'_, PyLinkedPlugin>>>,
    ) -> PyResult<Self> {
        let extensions = extension_options(extension_bundles, trust_store_path);
        let options = zova_rust::OpenOptions {
            read_only,
            busy_timeout_ms,
        };
        let database = match plugins {
            Some(plugins) => zova_rust::Database::open_for_extension_upgrade_with_plugins(
                path,
                options,
                &extensions,
                &linked_plugins(Some(plugins)),
            ),
            None => zova_rust::Database::open_for_extension_upgrade(path, options, &extensions),
        };
        Ok(Self {
            release_gil: false,
            inner: Some(database.map_err(zova_error)?),
        })
    }

    pub(crate) fn close(&mut self) {
        self.inner.take();
    }

    pub(crate) fn exec(&mut self, py: Python<'_>, sql: &str) -> PyResult<()> {
        let release_gil = self.release_gil;
        let db = self.db_mut()?;
        if release_gil {
            without_gil(py, || db.exec(sql)).map_err(zova_error)
        } else {
            db.exec(sql).map_err(zova_error)
        }
    }

    pub(crate) fn prepare(&mut self, sql: &str) -> PyResult<PyStatement> {
        let release_gil = self.release_gil;
        let statement = self.db_mut()?.prepare_owned(sql).map_err(zova_error)?;
        Ok(PyStatement::new(statement, release_gil))
    }

    pub(crate) fn begin(&mut self) -> PyResult<()> {
        self.db_mut()?.begin().map_err(zova_error)
    }

    pub(crate) fn begin_immediate(&mut self) -> PyResult<()> {
        self.db_mut()?.begin_immediate().map_err(zova_error)
    }

    pub(crate) fn commit(&mut self) -> PyResult<()> {
        self.db_mut()?.commit().map_err(zova_error)
    }

    pub(crate) fn rollback(&mut self) -> PyResult<()> {
        self.db_mut()?.rollback().map_err(zova_error)
    }

    pub(crate) fn savepoint(&mut self, name: &str) -> PyResult<()> {
        self.db_mut()?.savepoint(name).map_err(zova_error)
    }

    pub(crate) fn rollback_to_savepoint(&mut self, name: &str) -> PyResult<()> {
        self.db_mut()?
            .rollback_to_savepoint(name)
            .map_err(zova_error)
    }

    pub(crate) fn release_savepoint(&mut self, name: &str) -> PyResult<()> {
        self.db_mut()?.release_savepoint(name).map_err(zova_error)
    }

    pub(crate) fn savepoint_context(slf: Py<Self>, name: &str) -> PySavepointContext {
        PySavepointContext {
            database: slf,
            name: name.to_owned(),
            active: false,
            owned: false,
        }
    }

    pub(crate) fn notify(&mut self, channel: &str, payload: &str) -> PyResult<()> {
        self.db_mut()?.notify(channel, payload).map_err(zova_error)
    }

    pub(crate) fn listen(&mut self, channel: &str) -> PyResult<PySubscription> {
        Ok(PySubscription {
            inner: Some(self.db_mut()?.listen(channel).map_err(zova_error)?),
        })
    }

    pub(crate) fn install_extension(&mut self, name: &str) -> PyResult<()> {
        self.db_mut()?.install_extension(name).map_err(zova_error)
    }

    pub(crate) fn list_extensions(&mut self) -> PyResult<Vec<PyExtensionInfo>> {
        Ok(py_extension_infos(
            self.db_mut()?.list_extensions().map_err(zova_error)?,
        ))
    }

    pub(crate) fn extension_info(&mut self, name: &str) -> PyResult<PyExtensionInfo> {
        Ok(py_extension_info(
            self.db_mut()?.extension_info(name).map_err(zova_error)?,
        ))
    }

    pub(crate) fn check_extension(&mut self, name: &str) -> PyResult<()> {
        self.db_mut()?.check_extension(name).map_err(zova_error)
    }

    pub(crate) fn check_extensions(&mut self) -> PyResult<()> {
        self.db_mut()?.check_extensions().map_err(zova_error)
    }

    pub(crate) fn drop_extension(&mut self, name: &str) -> PyResult<()> {
        self.db_mut()?.drop_extension(name).map_err(zova_error)
    }

    pub(crate) fn vacuum(&mut self) -> PyResult<()> {
        self.db_mut()?.vacuum().map_err(zova_error)
    }

    /// `progress`, when given, is called with a `Progress` event on this
    /// thread. An exception it raises cancels the backup, which leaves no
    /// destination, and propagates. It must not use this database.
    ///
    /// `store_files` copies every bound store into its own file beside the
    /// destination, so each store file keeps every table in it. Without it,
    /// a set whose stores are all named `default` is copied into one file,
    /// and the copy fails when a store file holds a table Zova does not own.
    ///
    /// Fails with `ZOVA_BUSY`, and writes no file, while a query is open that
    /// was open when this handle prepared a transaction, or that began
    /// beside it: it reads rows that are not decided yet.
    #[pyo3(signature = (destination, *, verify = true, progress = None, store_files = false))]
    pub(crate) fn backup_to(
        &mut self,
        destination: &str,
        verify: bool,
        progress: Option<Py<PyAny>>,
        store_files: bool,
    ) -> PyResult<()> {
        let options = zova_rust::BackupOptions {
            verify,
            store_files,
        };
        let db = self.db_mut()?;
        match progress {
            None => db.backup_to(destination, options).map_err(zova_error),
            Some(callback) => {
                let mut handler = ProgressHandler::new(callback);
                let result =
                    db.backup_to_with_progress(destination, options, |event| handler.call(event));
                handler.finish(result)
            }
        }
    }

    /// `progress` and `store_files` work as in `backup_to`, and so does
    /// `ZOVA_BUSY`. Into one file it also fails so, on every handle, while a
    /// prepared transaction holds the main file.
    #[pyo3(signature = (destination, *, verify = true, progress = None, store_files = false))]
    pub(crate) fn compact_to(
        &mut self,
        destination: &str,
        verify: bool,
        progress: Option<Py<PyAny>>,
        store_files: bool,
    ) -> PyResult<()> {
        let options = zova_rust::CompactOptions {
            verify,
            store_files,
        };
        let db = self.db_mut()?;
        match progress {
            None => db.compact_to(destination, options).map_err(zova_error),
            Some(callback) => {
                let mut handler = ProgressHandler::new(callback);
                let result =
                    db.compact_to_with_progress(destination, options, |event| handler.call(event));
                handler.finish(result)
            }
        }
    }

    /// Release free pages of incremental auto-vacuum member files in place,
    /// each step in its own short write transaction of at most `step_pages`
    /// pages. `max_pages` bounds the pages released by the call; 0 releases
    /// every free page. Returns one `ReclaimedMember` per member file: the
    /// main database, then each attached object, vector, and graph store.
    /// Raises `ZovaError` with `ZOVA_OBJECT_TRANSACTION_ACTIVE` inside an
    /// explicit transaction.
    #[pyo3(signature = (*, max_pages = 0, step_pages = 1024))]
    pub(crate) fn reclaim_space(
        &mut self,
        max_pages: u64,
        step_pages: u32,
    ) -> PyResult<Vec<PyReclaimedMember>> {
        let members = self
            .db_mut()?
            .reclaim_space(zova_rust::ReclaimOptions {
                max_pages,
                step_pages,
            })
            .map_err(zova_error)?;
        Ok(members.into_iter().map(PyReclaimedMember::from).collect())
    }

    /// Run a WAL checkpoint ("passive", "full", "restart" or "truncate") on
    /// every member. Members not in WAL mode report zero frames. Raises
    /// `ZovaError` with `ZOVA_OBJECT_TRANSACTION_ACTIVE` inside a transaction.
    #[pyo3(signature = (mode = "passive"))]
    pub(crate) fn checkpoint(&mut self, mode: &str) -> PyResult<Vec<PyCheckpointedMember>> {
        let mode = match mode {
            "passive" => zova_rust::CheckpointMode::Passive,
            "full" => zova_rust::CheckpointMode::Full,
            "restart" => zova_rust::CheckpointMode::Restart,
            "truncate" => zova_rust::CheckpointMode::Truncate,
            _ => {
                return Err(PyValueError::new_err(
                    "checkpoint mode must be 'passive', 'full', 'restart' or 'truncate'",
                ))
            }
        };
        let members = self.db_mut()?.checkpoint(mode).map_err(zova_error)?;
        Ok(members
            .into_iter()
            .map(PyCheckpointedMember::from)
            .collect())
    }

    /// True when this handle cannot write: it was opened read-only, or a
    /// read-write open found the database on read-only media, in a
    /// directory this process cannot write in, or with its main file not
    /// writable, and opened it read-only. Writes then raise `ZovaError` with
    /// status `ZOVA_READ_ONLY`.
    #[getter]
    pub(crate) fn is_read_only(&mut self) -> PyResult<bool> {
        self.db_mut()?.is_read_only().map_err(zova_error)
    }

    /// Alpha: enable replication on this CWAL set, so its commits are
    /// recorded in a replication history a standby can follow. `policy` is
    /// "invalidate" (the default), "retain" or "backpressure"; a byte limit
    /// of 0 selects the default limit. A set already replicating is left as it is and
    /// keeps its options.
    ///
    /// It needs a read-write handle on a file (`ZOVA_MISUSE` for an in-memory
    /// database), outside a transaction (`ZOVA_OBJECT_TRANSACTION_ACTIVE`).
    /// Enabling it reopens the set, so it also needs no open statements,
    /// object readers or writers, subscriptions, or registered SQL functions
    /// on this handle (`ZOVA_MISUSE`), and no other handle on the set
    /// (`ZOVA_BUSY`).
    ///
    /// Outstanding prepared transactions stay prepared and held, and resolve
    /// in the new history. If the members of one are no longer what it
    /// prepared, this raises `ZOVA_PREPARED_MEMBER_CHANGED` and changes
    /// nothing.
    ///
    /// `min_cut_interval_ms` is the producer's minimum time between cuts
    /// (0: the default, 50 ms); commits within it share one envelope.
    #[pyo3(signature = (*, policy = "invalidate", copy_lag_limit_bytes = 0, retention_limit_bytes = 0, min_cut_interval_ms = 0))]
    pub(crate) fn enable_replication(
        &mut self,
        policy: &str,
        copy_lag_limit_bytes: u64,
        retention_limit_bytes: u64,
        min_cut_interval_ms: u32,
    ) -> PyResult<()> {
        let options = crate::replication::replication_options(
            policy,
            copy_lag_limit_bytes,
            retention_limit_bytes,
            min_cut_interval_ms,
        )?;
        self.db_mut()?
            .enable_replication(options)
            .map_err(zova_error)
    }

    /// Alpha: replace the policy and limits of this replication-enabled set,
    /// with the arguments of `enable_replication`. Every handle of the set
    /// applies them from its next write or checkpoint. A set without
    /// replication raises `ZOVA_MISUSE`.
    #[pyo3(signature = (*, policy = "invalidate", copy_lag_limit_bytes = 0, retention_limit_bytes = 0, min_cut_interval_ms = 0))]
    pub(crate) fn set_replication_options(
        &mut self,
        policy: &str,
        copy_lag_limit_bytes: u64,
        retention_limit_bytes: u64,
        min_cut_interval_ms: u32,
    ) -> PyResult<()> {
        let options = crate::replication::replication_options(
            policy,
            copy_lag_limit_bytes,
            retention_limit_bytes,
            min_cut_interval_ms,
        )?;
        self.db_mut()?
            .set_replication_options(options)
            .map_err(zova_error)
    }

    /// Track `table` (a table of main, by its current name): record the keys
    /// its writes change, by revision, for named consumers. `keys` and
    /// `bytes` bound the retained history (both above 0); writes past the
    /// hard limit (a multiple of the budgets; 0 selects 2 and 1) raise
    /// `ZOVA_TRACKING_BACKPRESSURE`. Raises `ZOVA_TRACKING_ALREADY_TRACKED`.
    #[pyo3(signature = (table, *, keys, bytes, retained_multiplier = 0, reclaimable_multiplier = 0))]
    pub(crate) fn track_table(
        &mut self,
        table: &str,
        keys: u64,
        bytes: u64,
        retained_multiplier: u32,
        reclaimable_multiplier: u32,
    ) -> PyResult<()> {
        let budgets = zova_rust::TrackingBudgets {
            keys,
            bytes,
            retained_multiplier,
            reclaimable_multiplier,
        };
        self.db_mut()?
            .track_table(table, budgets)
            .map_err(zova_error)
    }

    /// Stop tracking `table` and drop its history. A dropped (orphaned)
    /// table is untracked by the name it was tracked under.
    pub(crate) fn untrack_table(&mut self, table: &str) -> PyResult<()> {
        self.db_mut()?.untrack_table(table).map_err(zova_error)
    }

    /// Replace a tracked table's budgets; they apply at once.
    #[pyo3(signature = (table, *, keys, bytes, retained_multiplier = 0, reclaimable_multiplier = 0))]
    pub(crate) fn set_tracking_budgets(
        &mut self,
        table: &str,
        keys: u64,
        bytes: u64,
        retained_multiplier: u32,
        reclaimable_multiplier: u32,
    ) -> PyResult<()> {
        let budgets = zova_rust::TrackingBudgets {
            keys,
            bytes,
            retained_multiplier,
            reclaimable_multiplier,
        };
        self.db_mut()?
            .set_tracking_budgets(table, budgets)
            .map_err(zova_error)
    }

    /// Register `consumer` (or register it again) at the head and return the
    /// revision after which it reads. `lag_limit` (revisions) and `lease_ms`
    /// (wall-clock milliseconds since the last acknowledgement) expire it; 0
    /// means no limit. Registering again replaces the options, clears an
    /// expiry and invalidates its earlier cursors.
    #[pyo3(signature = (table, consumer, *, lag_limit = 0, lease_ms = 0))]
    pub(crate) fn register_tracking_consumer(
        &mut self,
        table: &str,
        consumer: &str,
        lag_limit: i64,
        lease_ms: i64,
    ) -> PyResult<i64> {
        self.db_mut()?
            .register_tracking_consumer(
                table,
                consumer,
                zova_rust::TrackingConsumerOptions {
                    lag_limit,
                    lease_ms,
                },
            )
            .map_err(zova_error)
    }

    pub(crate) fn unregister_tracking_consumer(
        &mut self,
        table: &str,
        consumer: &str,
    ) -> PyResult<()> {
        self.db_mut()?
            .unregister_tracking_consumer(table, consumer)
            .map_err(zova_error)
    }

    /// Why `consumer` expired: None while it is live, or "key_budget",
    /// "byte_budget", "lag_limit" or "lease".
    pub(crate) fn tracking_consumer_expiry(
        &mut self,
        table: &str,
        consumer: &str,
    ) -> PyResult<Option<String>> {
        Ok(crate::tracking::expiry_name(
            self.db_mut()?
                .tracking_consumer_expiry(table, consumer)
                .map_err(zova_error)?,
        ))
    }

    /// Read the changes after `cursor` (None: after the consumer's
    /// acknowledged revision) as a `TrackingPage`, in one snapshot: the open
    /// transaction's, or a read transaction of its own. `limit` 0 selects
    /// 1000 entries; `keys_only` reads no rows. In an open transaction that
    /// changed tracked rows, a failure such as a disk error can end that
    /// transaction: then every call raises `ZOVA_CONFLICT` until `rollback`.
    #[pyo3(signature = (table, consumer, cursor = None, *, limit = 0, keys_only = false))]
    pub(crate) fn read_tracking_page(
        &mut self,
        py: Python<'_>,
        table: &str,
        consumer: &str,
        cursor: Option<&[u8]>,
        limit: u32,
        keys_only: bool,
    ) -> PyResult<crate::tracking::PyTrackingPage> {
        let page = self
            .db_mut()?
            .read_tracking_page(
                table,
                consumer,
                cursor,
                zova_rust::TrackingReadOptions { limit, keys_only },
            )
            .map_err(zova_error)?;
        crate::tracking::PyTrackingPage::from_page(py, page)
    }

    /// `consumer` applied every change through `revision` (at most the head).
    pub(crate) fn acknowledge_tracking(
        &mut self,
        table: &str,
        consumer: &str,
        revision: i64,
    ) -> PyResult<()> {
        self.db_mut()?
            .acknowledge_tracking(table, consumer, revision)
            .map_err(zova_error)
    }

    /// One bounded maintenance transaction; True while work remains.
    pub(crate) fn maintain_tracking(&mut self, table: &str) -> PyResult<bool> {
        self.db_mut()?.maintain_tracking(table).map_err(zova_error)
    }

    /// Drop the table's history and start a new incarnation; consumers and
    /// cursors from before must register again.
    pub(crate) fn reset_tracking(&mut self, table: &str) -> PyResult<()> {
        self.db_mut()?.reset_tracking(table).map_err(zova_error)
    }

    /// The table's tracking state as a `TrackingStatus`. `physical_pages`
    /// walks the history's pages.
    #[pyo3(signature = (table, *, physical_pages = false))]
    pub(crate) fn tracking_status(
        &mut self,
        py: Python<'_>,
        table: &str,
        physical_pages: bool,
    ) -> PyResult<crate::tracking::PyTrackingStatus> {
        let status = self
            .db_mut()?
            .tracking_status(table, physical_pages)
            .map_err(zova_error)?;
        crate::tracking::PyTrackingStatus::from_status(py, status)
    }

    /// Start building the index of `sql`, one CREATE [UNIQUE] INDEX
    /// statement on a table of main, outside a transaction. Returns an
    /// `IndexBuild`, or None for IF NOT EXISTS when the index exists; a name
    /// in use raises ZOVA_INDEX_EXISTS. A unique build refused at its start
    /// raises ZOVA_CONSTRAINT with the key in the exception's `violation`
    /// (an `IndexBuildViolation`); nothing is left. Options of 0 select the
    /// defaults: `batch_budget_us` 40000, `max_duty_percent` 50,
    /// `max_snapshots` 8, and `keys`/`bytes` the default tracking budgets
    /// when the build starts the table's tracking, with the multipliers of
    /// `track_table`.
    #[pyo3(signature = (sql, *, batch_budget_us = 0, max_duty_percent = 0, max_snapshots = 0, keys = 0, bytes = 0, retained_multiplier = 0, reclaimable_multiplier = 0))]
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn start_index_build(
        &mut self,
        py: Python<'_>,
        sql: &str,
        batch_budget_us: u32,
        max_duty_percent: u32,
        max_snapshots: u32,
        keys: u64,
        bytes: u64,
        retained_multiplier: u32,
        reclaimable_multiplier: u32,
    ) -> PyResult<Option<crate::index_build::PyIndexBuild>> {
        let options = crate::index_build::options(batch_budget_us, max_duty_percent, max_snapshots)
            .budgets(zova_rust::TrackingBudgets {
                keys,
                bytes,
                retained_multiplier,
                reclaimable_multiplier,
            });
        let mut violation = None;
        match self
            .db_mut()?
            .start_index_build_reporting(sql, options, &mut violation)
        {
            Ok(build) => Ok(build.map(crate::index_build::PyIndexBuild::new)),
            Err(err) => {
                let err = zova_error(err);
                if let Some(violation) = violation {
                    let violation =
                        crate::index_build::PyIndexBuildViolation::from_violation(py, violation)?;
                    err.value(py).setattr("violation", violation)?;
                }
                Err(err)
            }
        }
    }

    /// Continue the build of index `name` that an earlier execution left.
    #[pyo3(signature = (name, *, batch_budget_us = 0, max_duty_percent = 0, max_snapshots = 0))]
    pub(crate) fn resume_index_build(
        &mut self,
        name: &str,
        batch_budget_us: u32,
        max_duty_percent: u32,
        max_snapshots: u32,
    ) -> PyResult<crate::index_build::PyIndexBuild> {
        let options = crate::index_build::options(batch_budget_us, max_duty_percent, max_snapshots);
        self.db_mut()?
            .resume_index_build(name, options)
            .map(crate::index_build::PyIndexBuild::new)
            .map_err(zova_error)
    }

    /// Cancel the build of index `name`, or continue its interrupted
    /// cancellation; the returned handle's steps do the work.
    #[pyo3(signature = (name, *, batch_budget_us = 0, max_duty_percent = 0, max_snapshots = 0))]
    pub(crate) fn cancel_index_build(
        &mut self,
        name: &str,
        batch_budget_us: u32,
        max_duty_percent: u32,
        max_snapshots: u32,
    ) -> PyResult<crate::index_build::PyIndexBuild> {
        let options = crate::index_build::options(batch_budget_us, max_duty_percent, max_snapshots);
        self.db_mut()?
            .cancel_index_build(name, options)
            .map(crate::index_build::PyIndexBuild::new)
            .map_err(zova_error)
    }

    /// The durable status of the build of index `name` as an
    /// `IndexBuildStatus`, or None.
    pub(crate) fn index_build_status(
        &mut self,
        name: &str,
    ) -> PyResult<Option<crate::index_build::PyIndexBuildStatus>> {
        Ok(self
            .db_mut()?
            .index_build_status(name)
            .map_err(zova_error)?
            .map(crate::index_build::PyIndexBuildStatus::from_status))
    }

    /// Every build's durable status, by name.
    pub(crate) fn index_builds(&mut self) -> PyResult<Vec<crate::index_build::PyIndexBuildStatus>> {
        Ok(self
            .db_mut()?
            .index_builds()
            .map_err(zova_error)?
            .into_iter()
            .map(crate::index_build::PyIndexBuildStatus::from_status)
            .collect())
    }

    /// Alpha: the replication status of this set as a `ReplicationStatus`;
    /// `enabled` is False on a set without replication.
    pub(crate) fn replication_status(
        &mut self,
    ) -> PyResult<crate::replication::PyReplicationStatus> {
        Ok(self
            .db_mut()?
            .replication_status()
            .map_err(zova_error)?
            .into())
    }

    /// Alpha: give up the current history and start a new one with a new
    /// history id. The way out of `ZOVA_REPLICATION_HISTORY_DISCONTINUITY`
    /// and of an invalidation. Existing standbys must be created again from
    /// a bootstrap. Needs no other handle or producer on the set
    /// (`ZOVA_BUSY`). A query still open from before this handle prepared a
    /// transaction gives `ZOVA_BUSY` too: end it and call again.
    /// Outstanding prepared transactions stay prepared and
    /// held, and resolve in the new history; one whose members no longer
    /// match fails it with `ZOVA_PREPARED_MEMBER_CHANGED` before anything
    /// changes.
    pub(crate) fn remint_history(&mut self) -> PyResult<()> {
        self.db_mut()?.remint_history().map_err(zova_error)
    }

    /// Alpha: the history id and the last cut as a `ReplicationPosition`
    /// (`k` 0 before the first cut).
    pub(crate) fn history_position(
        &mut self,
    ) -> PyResult<crate::replication::PyReplicationPosition> {
        Ok(self
            .db_mut()?
            .history_position()
            .map_err(zova_error)?
            .into())
    }

    /// Alpha: a `CommitToken` for every commit finished on the set so far,
    /// and every prepare and resolution of a prepared transaction, on any
    /// handle. Adds no work to commits; a read-only handle may take one.
    /// `ZOVA_BUSY` is rare: another process stopped in the middle of a
    /// commit. Ask again. Raises `ZOVA_OBJECT_TRANSACTION_ACTIVE` inside an open
    /// transaction, `ZOVA_MISUSE` on a set without replication, and `ZOVA_REPLICATION_HISTORY_INVALIDATED` or
    /// `ZOVA_REPLICATION_HISTORY_DISCONTINUITY` on an invalidated history.
    pub(crate) fn commit_token(&mut self) -> PyResult<crate::replication::PyCommitToken> {
        Ok(self.db_mut()?.commit_token().map_err(zova_error)?.into())
    }

    /// Alpha (#410): start a transaction that `prepare_transaction` can
    /// prepare. `writes` (at least one) and `reads` list its members:
    /// "main", or a `(kind, name)` tuple for a bound store. A member it
    /// writes is read too. It waits up to the busy timeout for its members
    /// and never raises `ZOVA_CONFLICT`; `commit` and `rollback` end it as
    /// usual. Raises `ZOVA_MISUSE` on a set without CWAL and
    /// `ZOVA_REPLICATION_STANDBY` on a standby.
    ///
    /// A prepared transaction holds every member it declared, for reading or
    /// writing. While it holds a member:
    /// - A prepared-member write refusal returns ZOVA_BUSY immediately,
    ///   regardless of the configured busy timeout.
    /// - The transaction remains open and may continue operating on other
    ///   members, subject to normal isolation checks.
    /// - Retrying the refused write inside the same OCC transaction is not a
    ///   valid retry strategy: it returns Busy while the hold exists and
    ///   Conflict after resolution.
    /// - To perform that write, the caller must restart the transaction
    ///   after resolution.
    /// - A prepare-time read-hold refusal is different: it rolls back the
    ///   transaction and constitutes an immediate no vote.
    #[pyo3(signature = (writes, reads = None))]
    pub(crate) fn begin_preparable(
        &mut self,
        writes: Vec<Bound<'_, PyAny>>,
        reads: Option<Vec<Bound<'_, PyAny>>>,
    ) -> PyResult<()> {
        let scope = zova_rust::PreparableScope {
            reads: reads
                .unwrap_or_default()
                .iter()
                .map(crate::prepared::member)
                .collect::<PyResult<_>>()?,
            writes: writes
                .iter()
                .map(crate::prepared::member)
                .collect::<PyResult<_>>()?,
        };
        self.db_mut()?.begin_preparable(&scope).map_err(zova_error)
    }

    /// Alpha (#410): prepare the open preparable transaction as `xid` (16
    /// bytes, chosen by the coordinator, never all zero, never reused). The
    /// transaction ends whatever the result, with one exception: an `xid`
    /// that is not 16 bytes raises `ValueError` before the native call.
    /// Nothing was prepared and the transaction is still open: roll it back.
    /// `is_definitely_not_prepared` returns False for that `ValueError`.
    ///
    /// On success its changes are durable but invisible, and every member it
    /// declared, for reading or writing, is held until `resolve_prepared`,
    /// from any writer handle in any process, also after a crash. Its notifications are discarded; its durable effects,
    /// change tracking included, apply with its commit. An error for which
    /// `is_definitely_not_prepared` is False may follow a prepare that
    /// became durable: ask `prepared_outcome(xid)` (from a new handle after
    /// `ZOVA_COMMIT_SET_BROKEN`) and resolve a prepared one.
    ///
    /// Returns the prepare's replication token, a `PreparedToken`. A prepare
    /// never fails because of its token. `UnknownCodeError` means that a
    /// newer native library returned a token state this binding does not
    /// know: the transaction is prepared.
    pub(crate) fn prepare_transaction(
        &mut self,
        xid: &[u8],
    ) -> PyResult<crate::prepared::PyPreparedToken> {
        let xid = crate::prepared::xid(xid)?;
        Ok(self
            .db_mut()?
            .prepare_transaction(&xid)
            .map_err(zova_error)?
            .into())
    }

    /// Alpha (#410): record `decision` ("commit" or "abort") for `xid` and
    /// release its holds; returns a `PreparedResolution`. A retry returns
    /// the recorded outcome with `recorded` False, also after the other
    /// decision. An unknown id records nothing. Either decision may raise:
    ///
    /// - `ZOVA_PREPARED_MEMBER_CHANGED`: an invariant violation, not a
    ///   retryable conflict. Nothing was applied and the transaction stays
    ///   prepared and held. An abort raises it only if the first member the
    ///   transaction writes, which records the abort, is another store.
    /// - `ZOVA_COMMIT_SET_NEEDS_REPAIR`: the prepare file of `xid` is
    ///   damaged, or gone with no outcome recorded. The transaction stays
    ///   prepared and held until the file is restored.
    /// - `ZOVA_BUSY`: a prepare under `xid` is still running, or ended during
    ///   the call, or another transaction held a member this call needs past
    ///   the busy timeout. This call recorded nothing. Retry; it never proves
    ///   an outcome.
    /// - `ZOVA_CANT_OPEN`, `ZOVA_SQLITE_ERROR`, `ZOVA_COMMIT_SET_BROKEN` or
    ///   another status not named here: the decision may already be recorded.
    ///   Retry with the same decision, or ask `prepared_outcome`, from a new
    ///   handle after `ZOVA_COMMIT_SET_BROKEN`.
    ///
    /// `UnknownCodeError` means that a newer native library returned
    /// a code this binding does not know: the call completed. Ask
    /// `prepared_outcome`.
    pub(crate) fn resolve_prepared(
        &mut self,
        xid: &[u8],
        decision: &str,
    ) -> PyResult<crate::prepared::PyPreparedResolution> {
        let xid = crate::prepared::xid(xid)?;
        let decision = crate::prepared::decision(decision)?;
        Ok(self
            .db_mut()?
            .resolve_prepared(&xid, decision)
            .map_err(zova_error)?
            .into())
    }

    /// Alpha (#410): the outcome of `xid`: "unknown", "prepared" (in
    /// doubt), "committed" or "aborted". A read-only handle may ask.
    ///
    /// `ZOVA_BUSY` means that there is no answer yet, and is neither vote: a
    /// prepare under this id is still running, or its process died before it
    /// finished and this handle could not recover it. A writer handle
    /// recovers it, waiting up to its busy timeout; a read-only handle never
    /// does. Ask again, from a writer handle.
    pub(crate) fn prepared_outcome(&mut self, xid: &[u8]) -> PyResult<&'static str> {
        let xid = crate::prepared::xid(xid)?;
        let outcome = self.db_mut()?.prepared_outcome(&xid).map_err(zova_error)?;
        Ok(outcome.name())
    }

    /// Alpha (#410): delete the recorded outcome of `xid`; True when there
    /// was one. Raises `ZOVA_BUSY` while `xid` is held: an unresolved
    /// prepared transaction is never discarded. The id must still never be
    /// reused.
    ///
    /// On a set that replicates, neither call it nor let the coordinator
    /// forget its decision before every standby that may be promoted has
    /// received the resolution's token: one promoted without the resolution
    /// still has `xid` prepared. Without a token, see "With replication" in
    /// docs/concurrency.md.
    pub(crate) fn forget_prepared(&mut self, xid: &[u8]) -> PyResult<bool> {
        let xid = crate::prepared::xid(xid)?;
        self.db_mut()?.forget_prepared(&xid).map_err(zova_error)
    }

    /// Alpha (#410): the outstanding prepared transactions of the set, as
    /// `PreparedTransaction` values: the ids a recovering coordinator
    /// resolves.
    pub(crate) fn prepared_transactions(
        &mut self,
    ) -> PyResult<Vec<crate::prepared::PyPreparedTransaction>> {
        Ok(self
            .db_mut()?
            .prepared_transactions()
            .map_err(zova_error)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    /// Alpha: envelope `k` of history `history_id` as bytes, to ship to a
    /// standby. Raises `ZOVA_REPLICATION_ENVELOPE_NOT_READY` before it is
    /// cut, `ZOVA_REPLICATION_HISTORY_UNAVAILABLE` once it is no longer
    /// retained and `ZOVA_REPLICATION_HISTORY_MISMATCH` for another history.
    pub(crate) fn read_envelope<'py>(
        &mut self,
        py: Python<'py>,
        history_id: &str,
        k: u64,
    ) -> PyResult<Bound<'py, PyBytes>> {
        let data = self
            .db_mut()?
            .read_envelope(history_id, k)
            .map_err(zova_error)?;
        Ok(PyBytes::new(py, &data))
    }

    /// Alpha: write a bootstrap of the live set to `dest_dir`, a directory
    /// that must not exist yet, and return its cut as a
    /// `ReplicationPosition`; `Standby.create` starts a standby from it.
    /// Other handles keep committing meanwhile. `standby_name` (1 to 64
    /// bytes) also registers that standby for retention at the cut;
    /// without one, register it with `acknowledge` before a later cut starts
    /// a new segment. Needs a read-write handle (`ZOVA_READ_ONLY`) outside a
    /// transaction (`ZOVA_OBJECT_TRANSACTION_ACTIVE`), on a set with
    /// replication (`ZOVA_MISUSE`).
    #[pyo3(signature = (dest_dir, standby_name = None))]
    pub(crate) fn export_bootstrap(
        &mut self,
        dest_dir: &str,
        standby_name: Option<&str>,
    ) -> PyResult<crate::replication::PyReplicationPosition> {
        Ok(self
            .db_mut()?
            .export_bootstrap(dest_dir, standby_name)
            .map_err(zova_error)?
            .into())
    }

    /// Alpha: report that standby `standby_name` received every envelope
    /// through `received` and applied every one through `applied`, both
    /// `ReplicationPosition`s. The history keeps every envelope after the
    /// lowest received position (or export registration) of its registered
    /// standbys, up to the retention limit under the set's policy. Positions
    /// only advance; the first acknowledgement of a new name registers it
    /// (at most 32). Raises `ZOVA_REPLICATION_HISTORY_MISMATCH` for another
    /// history, `ZOVA_REPLICATION_HISTORY_UNAVAILABLE` for a standby that
    /// retention expired, and `ZOVA_INVALID_ARGUMENT` for a position past
    /// the last cut, `applied` past `received`, a bad name or a 33rd name.
    pub(crate) fn acknowledge(
        &mut self,
        standby_name: &str,
        received: PyRef<'_, crate::replication::PyReplicationPosition>,
        applied: PyRef<'_, crate::replication::PyReplicationPosition>,
    ) -> PyResult<()> {
        self.db_mut()?
            .acknowledge(standby_name, &(&*received).into(), &(&*applied).into())
            .map_err(zova_error)
    }

    /// Alpha: stop retaining history for standby `standby_name`; segments
    /// only it held are reclaimed. An unknown name is not an error.
    pub(crate) fn forget_standby(&mut self, standby_name: &str) -> PyResult<()> {
        self.db_mut()?
            .forget_standby(standby_name)
            .map_err(zova_error)
    }

    /// Alpha: stop replicating this CWAL set. The set stays CWAL; a set
    /// that is not replicating is left as it is. The same handle rules as
    /// `enable_replication` apply, and it raises `ZOVA_BUSY` while a prepared
    /// transaction is outstanding.
    pub(crate) fn disable_replication(&mut self) -> PyResult<()> {
        self.db_mut()?.disable_replication().map_err(zova_error)
    }

    /// Bind the store file at `path` as the store `name` (default
    /// "default") of `role` ("object", "vector" or "graph"). The path is
    /// recorded as given. Raises `ZOVA_BOUND_STORE_EXISTS` when that store, or
    /// that file, is already bound, and, for the first store of a role, while
    /// this database still holds data of that role (`split_store` moves it
    /// instead); `ZOVA_BOUND_STORE_LIMIT` when 30 stores are bound; and
    /// `ZOVA_INVALID_ARGUMENT` for a name that does not match
    /// `[a-z][a-z0-9_]{0,31}`.
    ///
    /// Bind, split and unbind need a read-write handle (`ZOVA_READ_ONLY`)
    /// outside a transaction (`ZOVA_OBJECT_TRANSACTION_ACTIVE`), under either
    /// commit protocol, on a set without replication (`ZOVA_MISUSE`). Changing
    /// an object store also needs no open object writers or readers
    /// (`ZOVA_MISUSE`).
    #[pyo3(signature = (role, path, name = None))]
    pub(crate) fn bind_store(
        &mut self,
        role: &str,
        path: &str,
        name: Option<&str>,
    ) -> PyResult<()> {
        let role = parse_store_role(role)?;
        let db = self.db_mut()?;
        match name {
            Some(name) => db.bind_named_store(role, name, path),
            None => db.bind_store(role, path),
        }
        .map_err(zova_error)
    }

    /// Create a store file at `path`, move this database's data of `role`
    /// into it in one transaction, and bind it as the store `name` (default
    /// "default"). Raises `ZOVA_BOUND_STORE_EXISTS` when `role` already has a
    /// store.
    #[pyo3(signature = (role, path, name = None))]
    pub(crate) fn split_store(
        &mut self,
        role: &str,
        path: &str,
        name: Option<&str>,
    ) -> PyResult<PySplitStoreCounts> {
        let role = parse_store_role(role)?;
        let db = self.db_mut()?;
        let counts = match name {
            Some(name) => db.split_named_store(role, name, path),
            None => db.split_store(role, path),
        }
        .map_err(zova_error)?;
        Ok(PySplitStoreCounts::from(counts))
    }

    /// Remove the binding of the store `name` (default "default") of `role`
    /// (`ZOVA_BOUND_STORE_NOT_FOUND` when there is none). The store file is
    /// left as it is.
    #[pyo3(signature = (role, name = None))]
    pub(crate) fn unbind_store(&mut self, role: &str, name: Option<&str>) -> PyResult<()> {
        let role = parse_store_role(role)?;
        let db = self.db_mut()?;
        match name {
            Some(name) => db.unbind_named_store(role, name),
            None => db.unbind_store(role),
        }
        .map_err(zova_error)
    }

    /// The store `name` (default "default") of `role`, or `None`.
    #[pyo3(signature = (role, name = None))]
    pub(crate) fn bound_store(
        &mut self,
        role: &str,
        name: Option<&str>,
    ) -> PyResult<Option<PyBoundStoreInfo>> {
        let role = parse_store_role(role)?;
        let db = self.db_mut()?;
        let info = match name {
            Some(name) => db.named_store(role, name),
            None => db.bound_store(role),
        }
        .map_err(zova_error)?;
        Ok(info.map(PyBoundStoreInfo::from))
    }

    /// Every bound store, ordered by slot, read from one snapshot.
    pub(crate) fn list_stores(&mut self) -> PyResult<Vec<PyStoreEntry>> {
        let stores = self.db_mut()?.list_stores().map_err(zova_error)?;
        Ok(stores.into_iter().map(PyStoreEntry::from).collect())
    }

    /// A view of the bound store `name` of `kind` ("objects", "vectors" or
    /// "graphs"; the singular names work too): an `ObjectStoreView`,
    /// `VectorStoreView` or `GraphStoreView` with only that kind's calls. It
    /// shares this database's connection; its transaction calls act on this
    /// database. Calls raise `ZOVA_BOUND_STORE_NOT_FOUND` once the store is
    /// unbound. The view keeps this database open until it is closed.
    pub(crate) fn store(&mut self, py: Python<'_>, kind: &str, name: &str) -> PyResult<Py<PyAny>> {
        let kind = parse_store_role(kind)?;
        let view = self.db_mut()?.store_view(kind, name).map_err(zova_error)?;
        let view = PyDatabase {
            inner: Some(view.into_database()),
            release_gil: false,
        };
        crate::store_view::store_view(py, kind, view)
    }

    pub(crate) fn set_busy_timeout(&mut self, milliseconds: u32) -> PyResult<()> {
        self.db_mut()?
            .set_busy_timeout(milliseconds)
            .map_err(zova_error)
    }

    pub(crate) fn last_insert_rowid(&mut self) -> PyResult<i64> {
        self.db_mut()?.last_insert_rowid().map_err(zova_error)
    }

    pub(crate) fn changes(&mut self) -> PyResult<i64> {
        self.db_mut()?.changes().map_err(zova_error)
    }

    pub(crate) fn total_changes(&mut self) -> PyResult<i64> {
        self.db_mut()?.total_changes().map_err(zova_error)
    }

    /// Whether any member of this set (main and bound stores) changed since
    /// the previous call on this handle, through this handle, another handle
    /// or another process. The first call returns True.
    pub(crate) fn has_changed(&mut self) -> PyResult<bool> {
        self.db_mut()?.has_changed().map_err(zova_error)
    }

    /// Select chunk compression for objects written through this handle:
    /// 0 stores chunks uncompressed, 1 stores LZ4 when that is smaller.
    pub(crate) fn set_object_compression(&mut self, compression: i32) -> PyResult<()> {
        let compression = object_compression(compression)?;
        self.db_mut()?
            .set_object_compression(compression)
            .map_err(zova_error)
    }

    pub(crate) fn put_object(&mut self, data: Vec<u8>) -> PyResult<PyObjectId> {
        Ok(PyObjectId::from_rust(
            self.db_mut()?.put_object(&data).map_err(zova_error)?,
        ))
    }

    pub(crate) fn put_object_with_options(
        &mut self,
        data: Vec<u8>,
        options: &Bound<'_, PyAny>,
    ) -> PyResult<PyObjectId> {
        let options = put_options_from_py(options)?;
        Ok(PyObjectId::from_rust(
            self.db_mut()?
                .put_object_with_options(&data, options)
                .map_err(zova_error)?,
        ))
    }

    pub(crate) fn get_object<'py>(
        &mut self,
        py: Python<'py>,
        id: &Bound<'_, PyAny>,
    ) -> PyResult<Bound<'py, PyBytes>> {
        let id = object_id_from_py(id)?;
        let data = self.db_mut()?.get_object(id).map_err(zova_error)?;
        Ok(PyBytes::new(py, &data))
    }

    pub(crate) fn read_object_range<'py>(
        &mut self,
        py: Python<'py>,
        id: &Bound<'_, PyAny>,
        offset: u64,
        size: usize,
    ) -> PyResult<Bound<'py, PyBytes>> {
        let id = object_id_from_py(id)?;
        let mut buffer = vec![0; size];
        let copied = self
            .db_mut()?
            .read_object_range(id, offset, &mut buffer)
            .map_err(zova_error)?;
        buffer.truncate(copied);
        Ok(PyBytes::new(py, &buffer))
    }

    pub(crate) fn has_object(&mut self, id: &Bound<'_, PyAny>) -> PyResult<bool> {
        let id = object_id_from_py(id)?;
        self.db_mut()?.has_object(id).map_err(zova_error)
    }

    pub(crate) fn object_size(&mut self, id: &Bound<'_, PyAny>) -> PyResult<u64> {
        let id = object_id_from_py(id)?;
        self.db_mut()?.object_size(id).map_err(zova_error)
    }

    pub(crate) fn object_chunk_count(&mut self, id: &Bound<'_, PyAny>) -> PyResult<u64> {
        let id = object_id_from_py(id)?;
        self.db_mut()?.object_chunk_count(id).map_err(zova_error)
    }

    pub(crate) fn delete_object(&mut self, id: &Bound<'_, PyAny>) -> PyResult<()> {
        let id = object_id_from_py(id)?;
        self.db_mut()?.delete_object(id).map_err(zova_error)
    }

    pub(crate) fn object_manifest(&mut self, id: &Bound<'_, PyAny>) -> PyResult<PyObjectManifest> {
        let id = object_id_from_py(id)?;
        let manifest = self.db_mut()?.object_manifest(id).map_err(zova_error)?;
        Ok(PyObjectManifest::from_rust(manifest))
    }

    pub(crate) fn get_object_chunk<'py>(
        &mut self,
        py: Python<'py>,
        hash: &Bound<'_, PyAny>,
    ) -> PyResult<Bound<'py, PyBytes>> {
        let hash = chunk_id_from_py(hash)?;
        let data = self.db_mut()?.get_object_chunk(hash).map_err(zova_error)?;
        Ok(PyBytes::new(py, &data))
    }

    pub(crate) fn has_object_chunk(&mut self, hash: &Bound<'_, PyAny>) -> PyResult<bool> {
        let hash = chunk_id_from_py(hash)?;
        self.db_mut()?.has_object_chunk(hash).map_err(zova_error)
    }

    pub(crate) fn put_object_chunk(
        &mut self,
        expected_hash: &Bound<'_, PyAny>,
        data: Vec<u8>,
    ) -> PyResult<()> {
        let expected_hash = chunk_id_from_py(expected_hash)?;
        self.db_mut()?
            .put_object_chunk(expected_hash, &data)
            .map_err(zova_error)
    }

    pub(crate) fn put_object_chunk_with_options(
        &mut self,
        expected_hash: &Bound<'_, PyAny>,
        data: Vec<u8>,
        options: &Bound<'_, PyAny>,
    ) -> PyResult<()> {
        let expected_hash = chunk_id_from_py(expected_hash)?;
        let options = put_options_from_py(options)?;
        self.db_mut()?
            .put_object_chunk_with_options(expected_hash, &data, options)
            .map_err(zova_error)
    }

    pub(crate) fn delete_object_chunk(&mut self, hash: &Bound<'_, PyAny>) -> PyResult<bool> {
        let hash = chunk_id_from_py(hash)?;
        self.db_mut()?.delete_object_chunk(hash).map_err(zova_error)
    }

    pub(crate) fn assemble_object_from_chunks(
        &mut self,
        id: &Bound<'_, PyAny>,
        size_bytes: u64,
        chunks: &Bound<'_, PyAny>,
    ) -> PyResult<()> {
        let id = object_id_from_py(id)?;
        let chunks = manifest_chunks_from_py(chunks)?;
        self.db_mut()?
            .assemble_object_from_chunks(id, size_bytes, &chunks)
            .map_err(zova_error)
    }

    pub(crate) fn assemble_object_from_chunks_with_options(
        &mut self,
        id: &Bound<'_, PyAny>,
        size_bytes: u64,
        chunks: &Bound<'_, PyAny>,
        options: &Bound<'_, PyAny>,
    ) -> PyResult<()> {
        let id = object_id_from_py(id)?;
        let chunks = manifest_chunks_from_py(chunks)?;
        let options = put_options_from_py(options)?;
        self.db_mut()?
            .assemble_object_from_chunks_with_options(id, size_bytes, &chunks, options)
            .map_err(zova_error)
    }

    pub(crate) fn object_writer(&mut self) -> PyResult<PyObjectWriter> {
        Ok(PyObjectWriter {
            inner: Some(self.db_mut()?.object_writer_owned().map_err(zova_error)?),
        })
    }

    pub(crate) fn object_writer_with_options(
        &mut self,
        options: &Bound<'_, PyAny>,
    ) -> PyResult<PyObjectWriter> {
        let options = put_options_from_py(options)?;
        Ok(PyObjectWriter {
            inner: Some(
                self.db_mut()?
                    .object_writer_owned_with_options(options)
                    .map_err(zova_error)?,
            ),
        })
    }

    pub(crate) fn object_reader(&mut self, id: &Bound<'_, PyAny>) -> PyResult<PyObjectReader> {
        let id = object_id_from_py(id)?;
        Ok(PyObjectReader {
            inner: Some(self.db_mut()?.object_reader_owned(id).map_err(zova_error)?),
        })
    }

    pub(crate) fn object_seekable_reader(
        &mut self,
        id: &Bound<'_, PyAny>,
    ) -> PyResult<crate::object::PyObjectSeekableReader> {
        let id = object_id_from_py(id)?;
        Ok(crate::object::PyObjectSeekableReader {
            inner: Some(
                self.db_mut()?
                    .object_seekable_reader_owned(id)
                    .map_err(zova_error)?,
            ),
        })
    }

    pub(crate) fn create_vector_collection(
        &mut self,
        name: &str,
        options: &Bound<'_, PyAny>,
    ) -> PyResult<()> {
        let options = collection_options_from_py(options)?;
        self.db_mut()?
            .create_vector_collection(name, options)
            .map_err(zova_error)
    }

    pub(crate) fn has_vector_collection(&mut self, name: &str) -> PyResult<bool> {
        self.db_mut()?
            .has_vector_collection(name)
            .map_err(zova_error)
    }

    pub(crate) fn vector_collection_info(
        &mut self,
        name: &str,
    ) -> PyResult<PyVectorCollectionInfo> {
        let info = self
            .db_mut()?
            .vector_collection_info(name)
            .map_err(zova_error)?;
        Ok(py_collection_info(info))
    }

    pub(crate) fn list_vector_collections(&mut self) -> PyResult<Vec<PyVectorCollectionInfo>> {
        let collections = self
            .db_mut()?
            .list_vector_collections()
            .map_err(zova_error)?;
        Ok(collections.into_iter().map(py_collection_info).collect())
    }

    pub(crate) fn delete_vector_collection(&mut self, name: &str) -> PyResult<()> {
        self.db_mut()?
            .delete_vector_collection(name)
            .map_err(zova_error)
    }

    pub(crate) fn put_vector(
        &mut self,
        collection_name: &str,
        vector_id: &str,
        element_type: i32,
        values: &Bound<'_, PyAny>,
    ) -> PyResult<()> {
        let values = vector_values_from_py(element_type, values)?;
        self.db_mut()?
            .put_vector(collection_name, vector_id, values.as_rust())
            .map_err(zova_error)
    }

    pub(crate) fn put_vectors(
        &mut self,
        collection_name: &str,
        vectors: &Bound<'_, PyAny>,
    ) -> PyResult<()> {
        let owned = vector_inputs_from_py(vectors)?;
        let refs = vector_input_refs(&owned);
        self.db_mut()?
            .put_vectors(collection_name, &refs)
            .map_err(zova_error)
    }

    pub(crate) fn get_vector(
        &mut self,
        collection_name: &str,
        vector_id: &str,
    ) -> PyResult<PyVector> {
        let vector = self
            .db_mut()?
            .get_vector(collection_name, vector_id)
            .map_err(zova_error)?;
        Ok(py_vector(vector))
    }

    pub(crate) fn has_vector(&mut self, collection_name: &str, vector_id: &str) -> PyResult<bool> {
        self.db_mut()?
            .has_vector(collection_name, vector_id)
            .map_err(zova_error)
    }

    pub(crate) fn delete_vector(&mut self, collection_name: &str, vector_id: &str) -> PyResult<()> {
        self.db_mut()?
            .delete_vector(collection_name, vector_id)
            .map_err(zova_error)
    }

    pub(crate) fn search_vectors(
        &mut self,
        collection_name: &str,
        element_type: i32,
        query: &Bound<'_, PyAny>,
        limit: usize,
    ) -> PyResult<Vec<PyVectorSearchResult>> {
        let query = vector_values_from_py(element_type, query)?;
        let results = self
            .db_mut()?
            .search_vectors(collection_name, query.as_rust(), limit)
            .map_err(zova_error)?;
        Ok(py_search_results(results))
    }

    pub(crate) fn search_vectors_in(
        &mut self,
        collection_name: &str,
        element_type: i32,
        query: &Bound<'_, PyAny>,
        candidate_ids: Vec<String>,
        limit: usize,
    ) -> PyResult<Vec<PyVectorSearchResult>> {
        let query = vector_values_from_py(element_type, query)?;
        let candidates = candidate_refs(&candidate_ids);
        let results = self
            .db_mut()?
            .search_vectors_in(collection_name, query.as_rust(), &candidates, limit)
            .map_err(zova_error)?;
        Ok(py_search_results(results))
    }

    pub(crate) fn search_vectors_within(
        &mut self,
        collection_name: &str,
        element_type: i32,
        query: &Bound<'_, PyAny>,
        max_distance: f64,
        limit: usize,
    ) -> PyResult<Vec<PyVectorSearchResult>> {
        let query = vector_values_from_py(element_type, query)?;
        let results = self
            .db_mut()?
            .search_vectors_within(collection_name, query.as_rust(), max_distance, limit)
            .map_err(zova_error)?;
        Ok(py_search_results(results))
    }

    pub(crate) fn search_vectors_in_within(
        &mut self,
        collection_name: &str,
        element_type: i32,
        query: &Bound<'_, PyAny>,
        candidate_ids: Vec<String>,
        max_distance: f64,
        limit: usize,
    ) -> PyResult<Vec<PyVectorSearchResult>> {
        let query = vector_values_from_py(element_type, query)?;
        let candidates = candidate_refs(&candidate_ids);
        let results = self
            .db_mut()?
            .search_vectors_in_within(
                collection_name,
                query.as_rust(),
                &candidates,
                max_distance,
                limit,
            )
            .map_err(zova_error)?;
        Ok(py_search_results(results))
    }

    pub(crate) fn search_vectors_by_id(
        &mut self,
        collection_name: &str,
        source_vector_id: &str,
        limit: usize,
    ) -> PyResult<Vec<PyVectorSearchResult>> {
        let results = self
            .db_mut()?
            .search_vectors_by_id(collection_name, source_vector_id, limit)
            .map_err(zova_error)?;
        Ok(py_search_results(results))
    }

    pub(crate) fn search_vectors_by_id_in(
        &mut self,
        collection_name: &str,
        source_vector_id: &str,
        candidate_ids: Vec<String>,
        limit: usize,
    ) -> PyResult<Vec<PyVectorSearchResult>> {
        let candidates = candidate_refs(&candidate_ids);
        let results = self
            .db_mut()?
            .search_vectors_by_id_in(collection_name, source_vector_id, &candidates, limit)
            .map_err(zova_error)?;
        Ok(py_search_results(results))
    }

    pub(crate) fn search_vectors_by_id_within(
        &mut self,
        collection_name: &str,
        source_vector_id: &str,
        max_distance: f64,
        limit: usize,
    ) -> PyResult<Vec<PyVectorSearchResult>> {
        let results = self
            .db_mut()?
            .search_vectors_by_id_within(collection_name, source_vector_id, max_distance, limit)
            .map_err(zova_error)?;
        Ok(py_search_results(results))
    }

    pub(crate) fn search_vectors_by_id_in_within(
        &mut self,
        collection_name: &str,
        source_vector_id: &str,
        candidate_ids: Vec<String>,
        max_distance: f64,
        limit: usize,
    ) -> PyResult<Vec<PyVectorSearchResult>> {
        let candidates = candidate_refs(&candidate_ids);
        let results = self
            .db_mut()?
            .search_vectors_by_id_in_within(
                collection_name,
                source_vector_id,
                &candidates,
                max_distance,
                limit,
            )
            .map_err(zova_error)?;
        Ok(py_search_results(results))
    }

    pub(crate) fn create_graph(&mut self, name: &str) -> PyResult<()> {
        self.db_mut()?.create_graph(name).map_err(zova_error)
    }

    pub(crate) fn has_graph(&mut self, name: &str) -> PyResult<bool> {
        self.db_mut()?.has_graph(name).map_err(zova_error)
    }

    pub(crate) fn graph_info(&mut self, name: &str) -> PyResult<PyGraphInfo> {
        let info = self.db_mut()?.graph_info(name).map_err(zova_error)?;
        Ok(py_graph_info(info))
    }

    pub(crate) fn list_graphs(&mut self) -> PyResult<Vec<PyGraphInfo>> {
        let graphs = self.db_mut()?.list_graphs().map_err(zova_error)?;
        Ok(graphs.into_iter().map(py_graph_info).collect())
    }

    pub(crate) fn delete_graph(&mut self, name: &str) -> PyResult<()> {
        self.db_mut()?.delete_graph(name).map_err(zova_error)
    }

    pub(crate) fn put_graph_node(&mut self, input: &Bound<'_, PyAny>) -> PyResult<()> {
        let input = node_input_from_py(input)?;
        self.db_mut()?
            .put_graph_node(input.as_rust())
            .map_err(zova_error)
    }

    pub(crate) fn get_graph_node(
        &mut self,
        graph_name: &str,
        node_id: &str,
    ) -> PyResult<PyGraphNode> {
        let node = self
            .db_mut()?
            .get_graph_node(graph_name, node_id)
            .map_err(zova_error)?;
        Ok(py_graph_node(node))
    }

    pub(crate) fn has_graph_node(&mut self, graph_name: &str, node_id: &str) -> PyResult<bool> {
        self.db_mut()?
            .has_graph_node(graph_name, node_id)
            .map_err(zova_error)
    }

    pub(crate) fn delete_graph_node(&mut self, graph_name: &str, node_id: &str) -> PyResult<()> {
        self.db_mut()?
            .delete_graph_node(graph_name, node_id)
            .map_err(zova_error)
    }

    pub(crate) fn put_graph_edge(&mut self, input: &Bound<'_, PyAny>) -> PyResult<()> {
        let input = edge_input_from_py(input)?;
        self.db_mut()?
            .put_graph_edge(input.as_rust())
            .map_err(zova_error)
    }

    pub(crate) fn get_graph_edge(
        &mut self,
        graph_name: &str,
        from_node_id: &str,
        edge_type: &str,
        to_node_id: &str,
    ) -> PyResult<PyGraphEdge> {
        let edge = self
            .db_mut()?
            .get_graph_edge(graph_name, from_node_id, edge_type, to_node_id)
            .map_err(zova_error)?;
        Ok(py_graph_edge(edge))
    }

    pub(crate) fn has_graph_edge(
        &mut self,
        graph_name: &str,
        from_node_id: &str,
        edge_type: &str,
        to_node_id: &str,
    ) -> PyResult<bool> {
        self.db_mut()?
            .has_graph_edge(graph_name, from_node_id, edge_type, to_node_id)
            .map_err(zova_error)
    }

    pub(crate) fn delete_graph_edge(&mut self, input: &Bound<'_, PyAny>) -> PyResult<()> {
        let input = edge_input_from_py(input)?;
        self.db_mut()?
            .delete_graph_edge(input.as_rust())
            .map_err(zova_error)
    }

    pub(crate) fn graph_neighbors(
        &mut self,
        options: &Bound<'_, PyAny>,
    ) -> PyResult<Vec<PyGraphNeighbor>> {
        let options = neighbors_options_from_py(options)?;
        let neighbors = self
            .db_mut()?
            .graph_neighbors(options.as_rust())
            .map_err(zova_error)?;
        Ok(py_graph_neighbors(neighbors))
    }

    pub(crate) fn graph_walk(
        &mut self,
        options: &Bound<'_, PyAny>,
    ) -> PyResult<Vec<PyGraphWalkItem>> {
        let options = walk_options_from_py(options)?;
        let items = self
            .db_mut()?
            .graph_walk(options.as_rust())
            .map_err(zova_error)?;
        Ok(py_graph_walk(items))
    }

    /// Upgrade an installed extension to the linked or bundled code's newer
    /// version. Open the database with `open_for_extension_upgrade` first.
    pub(crate) fn extension_upgrade(&mut self, name: &str) -> PyResult<()> {
        self.db_mut()?.extension_upgrade(name).map_err(zova_error)
    }

    /// Rebuild an extension's derived storage at its installed version.
    pub(crate) fn extension_rebuild(&mut self, name: &str) -> PyResult<()> {
        self.db_mut()?.extension_rebuild(name).map_err(zova_error)
    }

    /// Insert or replace `GraphNodeInput` values atomically.
    pub(crate) fn put_graph_nodes(&mut self, inputs: &Bound<'_, PyAny>) -> PyResult<()> {
        let owned = node_inputs_from_py(inputs)?;
        let refs = owned
            .iter()
            .map(|input| input.as_rust())
            .collect::<Vec<_>>();
        self.db_mut()?.put_graph_nodes(&refs).map_err(zova_error)
    }

    /// Insert `GraphEdgeInput` values atomically.
    pub(crate) fn put_graph_edges(&mut self, inputs: &Bound<'_, PyAny>) -> PyResult<()> {
        let owned = edge_inputs_from_py(inputs)?;
        let refs = owned
            .iter()
            .map(|input| input.as_rust())
            .collect::<Vec<_>>();
        self.db_mut()?.put_graph_edges(&refs).map_err(zova_error)
    }

    /// Delete nodes and their incident edges atomically.
    pub(crate) fn delete_graph_nodes(
        &mut self,
        graph_name: &str,
        node_ids: Vec<String>,
    ) -> PyResult<()> {
        let refs = node_ids.iter().map(String::as_str).collect::<Vec<_>>();
        self.db_mut()?
            .delete_graph_nodes(graph_name, &refs)
            .map_err(zova_error)
    }

    /// Delete `GraphEdgeInput` edges atomically.
    pub(crate) fn delete_graph_edges(&mut self, inputs: &Bound<'_, PyAny>) -> PyResult<()> {
        let owned = edge_inputs_from_py(inputs)?;
        let refs = owned
            .iter()
            .map(|input| input.as_rust())
            .collect::<Vec<_>>();
        self.db_mut()?.delete_graph_edges(&refs).map_err(zova_error)
    }

    /// Count a node's edges in `direction`, optionally of one edge type.
    #[pyo3(signature = (graph_name, node_id, direction, edge_type = None))]
    pub(crate) fn graph_degree(
        &mut self,
        graph_name: &str,
        node_id: &str,
        direction: i32,
        edge_type: Option<String>,
    ) -> PyResult<u64> {
        let options = zova_rust::GraphDegreeOptions {
            graph_name,
            node_id,
            direction: direction_from_i32(direction)?,
            edge_type: edge_type.as_deref(),
        };
        self.db_mut()?.graph_degree(options).map_err(zova_error)
    }

    /// Insert or replace nodes atomically; returns their keys in input order.
    pub(crate) fn put_graph_nodes_keyed(
        &mut self,
        inputs: &Bound<'_, PyAny>,
    ) -> PyResult<Vec<i64>> {
        let owned = node_inputs_from_py(inputs)?;
        let refs = owned
            .iter()
            .map(|input| input.as_rust())
            .collect::<Vec<_>>();
        self.db_mut()?
            .put_graph_nodes_keyed(&refs)
            .map_err(zova_error)
    }

    /// Insert edges atomically; returns their keys in input order.
    pub(crate) fn put_graph_edges_keyed(
        &mut self,
        inputs: &Bound<'_, PyAny>,
    ) -> PyResult<Vec<i64>> {
        let owned = edge_inputs_from_py(inputs)?;
        let refs = owned
            .iter()
            .map(|input| input.as_rust())
            .collect::<Vec<_>>();
        self.db_mut()?
            .put_graph_edges_keyed(&refs)
            .map_err(zova_error)
    }

    /// Nodes by key, aligned with `node_keys`; missing keys yield None.
    pub(crate) fn get_graph_nodes_keyed(
        &mut self,
        graph_name: &str,
        node_keys: Vec<i64>,
    ) -> PyResult<Vec<Option<PyGraphKeyedNode>>> {
        let nodes = self
            .db_mut()?
            .get_graph_nodes_keyed(graph_name, &node_keys)
            .map_err(zova_error)?;
        Ok(nodes
            .into_iter()
            .map(|node| node.map(py_keyed_node))
            .collect())
    }

    /// Edges by key, aligned with `edge_keys`; missing keys yield None.
    pub(crate) fn get_graph_edges_keyed(
        &mut self,
        graph_name: &str,
        edge_keys: Vec<i64>,
    ) -> PyResult<Vec<Option<PyGraphKeyedEdge>>> {
        let edges = self
            .db_mut()?
            .get_graph_edges_keyed(graph_name, &edge_keys)
            .map_err(zova_error)?;
        Ok(edges
            .into_iter()
            .map(|edge| edge.map(py_keyed_edge))
            .collect())
    }

    /// `graph_neighbors` with edge and neighbor keys.
    pub(crate) fn graph_neighbors_keyed(
        &mut self,
        options: &Bound<'_, PyAny>,
    ) -> PyResult<Vec<PyGraphKeyedNeighbor>> {
        let options = neighbors_options_from_py(options)?;
        let neighbors = self
            .db_mut()?
            .graph_neighbors_keyed(options.as_rust())
            .map_err(zova_error)?;
        Ok(py_keyed_neighbors(neighbors))
    }

    /// Degrees aligned with `node_keys`.
    #[pyo3(signature = (graph_name, node_keys, direction, edge_type = None))]
    pub(crate) fn graph_degrees_keyed(
        &mut self,
        graph_name: &str,
        node_keys: Vec<i64>,
        direction: i32,
        edge_type: Option<String>,
    ) -> PyResult<Vec<u64>> {
        let options = zova_rust::GraphKeyedDegreeOptions {
            graph_name,
            node_keys: &node_keys,
            direction: direction_from_i32(direction)?,
            edge_type: edge_type.as_deref(),
        };
        self.db_mut()?
            .graph_degrees_keyed(options)
            .map_err(zova_error)
    }

    /// Edge payloads aligned with `edge_keys`. A missing edge yields None and
    /// an edge without a payload yields empty bytes.
    pub(crate) fn get_graph_edge_payloads<'py>(
        &mut self,
        py: Python<'py>,
        graph_name: &str,
        edge_keys: Vec<i64>,
    ) -> PyResult<Vec<Option<Bound<'py, PyBytes>>>> {
        let payloads = self
            .db_mut()?
            .get_graph_edge_payloads(graph_name, &edge_keys)
            .map_err(zova_error)?;
        Ok(payloads
            .into_iter()
            .map(|payload| payload.map(|payload| PyBytes::new(py, &payload)))
            .collect())
    }

    /// Replace edge payloads atomically from `(edge_key, payload)` pairs.
    pub(crate) fn replace_graph_edge_payloads(
        &mut self,
        graph_name: &str,
        replacements: Vec<(i64, Vec<u8>)>,
    ) -> PyResult<()> {
        let refs = replacements
            .iter()
            .map(
                |(edge_key, payload)| zova_rust::GraphEdgePayloadReplacement {
                    edge_key: *edge_key,
                    payload,
                },
            )
            .collect::<Vec<_>>();
        self.db_mut()?
            .replace_graph_edge_payloads(graph_name, &refs)
            .map_err(zova_error)
    }

    /// Page through nodes and edges in creation order. Each cursor is a
    /// `(created_order, key)` pair taken from the last item of the previous
    /// page; `(0, 0)` starts from the beginning.
    #[pyo3(signature = (graph_name, *, node_limit, edge_limit, node_after = (0, 0), edge_after = (0, 0)))]
    pub(crate) fn graph_scan(
        &mut self,
        graph_name: &str,
        node_limit: usize,
        edge_limit: usize,
        node_after: (i64, i64),
        edge_after: (i64, i64),
    ) -> PyResult<PyGraphScanPage> {
        let options = zova_rust::GraphScanOptions {
            graph_name,
            node_after: zova_rust::GraphScanCursor {
                created_order: node_after.0,
                key: node_after.1,
            },
            edge_after: zova_rust::GraphScanCursor {
                created_order: edge_after.0,
                key: edge_after.1,
            },
            node_limit,
            edge_limit,
        };
        let page = self.db_mut()?.graph_scan(options).map_err(zova_error)?;
        Ok(py_scan_page(page))
    }

    /// Directional bounded breadth-first walk from `GraphWalkDirectionOptions`.
    /// The start node is returned at depth 0 and counts toward `limit`.
    pub(crate) fn graph_walk_direction(
        &mut self,
        options: &Bound<'_, PyAny>,
    ) -> PyResult<Vec<PyGraphWalkItem>> {
        let options = walk_direction_options_from_py(options)?;
        let items = self
            .db_mut()?
            .graph_walk_direction(options.as_rust()?)
            .map_err(zova_error)?;
        Ok(py_graph_walk(items))
    }

    /// `graph_walk_direction` plus a `GraphWalkProfile`.
    pub(crate) fn graph_walk_direction_profiled(
        &mut self,
        options: &Bound<'_, PyAny>,
    ) -> PyResult<(Vec<PyGraphWalkItem>, PyGraphWalkProfile)> {
        let options = walk_direction_options_from_py(options)?;
        let (items, profile) = self
            .db_mut()?
            .graph_walk_direction_profiled(options.as_rust()?)
            .map_err(zova_error)?;
        Ok((py_graph_walk(items), py_walk_profile(profile)))
    }

    /// Build one graph into an empty graph store, normalizing the input.
    /// Returns `(node_keys, edge_keys)`.
    pub(crate) fn build_fresh_graph_keyed(
        &mut self,
        graph_name: &str,
        nodes: &Bound<'_, PyAny>,
        edges: &Bound<'_, PyAny>,
    ) -> PyResult<(Vec<i64>, Vec<i64>)> {
        let nodes = fresh_nodes_from_py(nodes)?;
        let edges = fresh_edges_from_py(edges)?;
        let keys = self
            .db_mut()?
            .build_fresh_graph_keyed(
                graph_name,
                &fresh_node_refs(&nodes)?,
                &fresh_edge_refs(&edges)?,
            )
            .map_err(zova_error)?;
        Ok((keys.node_keys, keys.edge_keys))
    }

    /// Trusted build: nodes must be unique final-order rows and edges
    /// deduplicated final-order topology. Violations fail atomically.
    pub(crate) fn build_fresh_graph_prepared_keyed(
        &mut self,
        graph_name: &str,
        nodes: &Bound<'_, PyAny>,
        edges: &Bound<'_, PyAny>,
    ) -> PyResult<(Vec<i64>, Vec<i64>)> {
        let nodes = fresh_nodes_from_py(nodes)?;
        let edges = fresh_edges_from_py(edges)?;
        let keys = self
            .db_mut()?
            .build_fresh_graph_prepared_keyed(
                graph_name,
                &fresh_node_refs(&nodes)?,
                &fresh_edge_refs(&edges)?,
            )
            .map_err(zova_error)?;
        Ok((keys.node_keys, keys.edge_keys))
    }

    /// `build_fresh_graph_prepared_keyed` with edge payloads.
    pub(crate) fn build_fresh_graph_prepared_keyed_with_payloads(
        &mut self,
        graph_name: &str,
        nodes: &Bound<'_, PyAny>,
        edges: &Bound<'_, PyAny>,
    ) -> PyResult<(Vec<i64>, Vec<i64>)> {
        let nodes = fresh_nodes_from_py(nodes)?;
        let edges = fresh_edges_from_py(edges)?;
        let keys = self
            .db_mut()?
            .build_fresh_graph_prepared_keyed_with_payloads(
                graph_name,
                &fresh_node_refs(&nodes)?,
                &fresh_edge_payload_refs(&edges),
            )
            .map_err(zova_error)?;
        Ok((keys.node_keys, keys.edge_keys))
    }

    /// Delete vectors atomically. Missing ids are ignored.
    pub(crate) fn delete_vectors(
        &mut self,
        collection_name: &str,
        vector_ids: Vec<String>,
    ) -> PyResult<()> {
        let refs = candidate_refs(&vector_ids);
        self.db_mut()?
            .delete_vectors(collection_name, &refs)
            .map_err(zova_error)
    }

    /// Raw-i8 cosine search with `query_count` contiguous query rows of
    /// `dimensions` values each in `query_values`. Each vector is scored by
    /// its least similar query row. `mode` and `aggregation` take
    /// `VectorMultiI8SearchMode` and `VectorMultiI8Aggregation` values. Empty
    /// `candidate_ids` searches the whole collection.
    #[pyo3(signature = (collection_name, query_values, query_count, dimensions, *, limit, candidate_ids = Vec::new(), mode = 0, aggregation = 0, prefilter_query_index = 0, prefilter_limit = 0))]
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn search_vectors_multi_i8(
        &mut self,
        collection_name: &str,
        query_values: Vec<i8>,
        query_count: usize,
        dimensions: usize,
        limit: usize,
        candidate_ids: Vec<String>,
        mode: i32,
        aggregation: i32,
        prefilter_query_index: usize,
        prefilter_limit: usize,
    ) -> PyResult<Vec<PyVectorSearchResult>> {
        let mode = match mode {
            0 => zova_rust::VectorMultiI8SearchMode::GlobalMinCosine,
            1 => zova_rust::VectorMultiI8SearchMode::CbmPrefilterMinCosine,
            _ => {
                return Err(PyValueError::new_err(format!(
                    "invalid multi-i8 search mode {mode}; expected 0 or 1"
                )))
            }
        };
        let aggregation = match aggregation {
            0 => zova_rust::VectorMultiI8Aggregation::MinCosine,
            _ => {
                return Err(PyValueError::new_err(format!(
                    "invalid multi-i8 aggregation {aggregation}; expected 0"
                )))
            }
        };
        let candidates = candidate_refs(&candidate_ids);
        let results = self
            .db_mut()?
            .search_vectors_multi_i8(zova_rust::VectorMultiI8SearchOptions {
                collection_name,
                query_values: &query_values,
                query_count,
                dimensions,
                candidate_ids: &candidates,
                mode,
                aggregation,
                prefilter_query_index,
                prefilter_limit,
                limit,
            })
            .map_err(zova_error)?;
        Ok(py_search_results(results))
    }

    /// Start a `FreshBuild` session. Requires `PRAGMA foreign_keys=ON`, empty
    /// object, vector, and graph stores, and no live statements or writers.
    pub(crate) fn begin_fresh_build(&mut self) -> PyResult<PyFreshBuild> {
        let build = self
            .db_mut()?
            .begin_fresh_build_owned()
            .map_err(zova_error)?;
        Ok(PyFreshBuild::new(build))
    }

    /// Register a scalar SQL function on this connection.
    ///
    /// `name` is an ASCII identifier of 1-64 bytes without a `zova_` or
    /// `_zova_` prefix; `arity` is -1 for any argument count or 0-127. A name
    /// and arity pair can be registered once per connection. `function`
    /// receives None, int, float, str, or bytes arguments and returns one of
    /// those types. An exception, or another return type, fails the SQL
    /// statement with its message. The function runs while the connection is
    /// busy and must not use this database or its statements, readers, or
    /// writers; doing so deadlocks.
    #[pyo3(signature = (name, arity, function, *, deterministic = false, direct_only = false, innocuous = false))]
    pub(crate) fn register_function(
        &mut self,
        name: &str,
        arity: i32,
        function: Py<PyAny>,
        deterministic: bool,
        direct_only: bool,
        innocuous: bool,
    ) -> PyResult<()> {
        let flags = zova_rust::SqlFunctionFlags {
            deterministic,
            direct_only,
            innocuous,
        };
        self.db_mut()?
            .register_function(name, arity, flags, move |args| {
                sql_function::call(&function, args)
            })
            .map_err(zova_error)
    }

    pub(crate) fn __enter__(slf: PyRefMut<'_, Self>) -> PyRefMut<'_, Self> {
        slf
    }

    pub(crate) fn kv_get<'py>(
        &mut self,
        py: Python<'py>,
        namespace: Vec<u8>,
        key: Vec<u8>,
    ) -> PyResult<Option<Bound<'py, PyBytes>>> {
        match self
            .db_mut()?
            .kv_get(&namespace, &key)
            .map_err(zova_error)?
        {
            Some(value) => Ok(Some(PyBytes::new(py, &value))),
            None => Ok(None),
        }
    }

    #[pyo3(signature = (namespace, keys))]
    pub(crate) fn kv_get_many<'py>(
        &mut self,
        py: Python<'py>,
        namespace: Vec<u8>,
        keys: Vec<Vec<u8>>,
    ) -> PyResult<Vec<Option<Bound<'py, PyBytes>>>> {
        let key_refs: Vec<&[u8]> = keys.iter().map(|key| key.as_slice()).collect();
        let values = self
            .db_mut()?
            .kv_get_many(&namespace, &key_refs)
            .map_err(zova_error)?;
        Ok(values
            .into_iter()
            .map(|value| value.map(|value| PyBytes::new(py, &value)))
            .collect())
    }

    pub(crate) fn kv_put(
        &mut self,
        namespace: Vec<u8>,
        key: Vec<u8>,
        value: Vec<u8>,
    ) -> PyResult<()> {
        self.db_mut()?
            .kv_put(&namespace, &key, &value)
            .map_err(zova_error)
    }

    #[pyo3(signature = (namespace, entries))]
    pub(crate) fn kv_put_many(
        &mut self,
        namespace: Vec<u8>,
        entries: Vec<(Vec<u8>, Vec<u8>)>,
    ) -> PyResult<()> {
        let rust_entries: Vec<zova_rust::KvEntry> = entries
            .iter()
            .map(|(key, value)| zova_rust::KvEntry::new(key, value))
            .collect();
        self.db_mut()?
            .kv_put_many(&namespace, &rust_entries)
            .map_err(zova_error)
    }

    pub(crate) fn kv_delete(&mut self, namespace: Vec<u8>, key: Vec<u8>) -> PyResult<()> {
        self.db_mut()?
            .kv_delete(&namespace, &key)
            .map_err(zova_error)
    }

    #[pyo3(signature = (namespace, keys))]
    pub(crate) fn kv_delete_many(
        &mut self,
        namespace: Vec<u8>,
        keys: Vec<Vec<u8>>,
    ) -> PyResult<()> {
        let key_refs: Vec<&[u8]> = keys.iter().map(|key| key.as_slice()).collect();
        self.db_mut()?
            .kv_delete_many(&namespace, &key_refs)
            .map_err(zova_error)
    }

    pub(crate) fn kv_count(&mut self, namespace: Vec<u8>) -> PyResult<u64> {
        self.db_mut()?.kv_count(&namespace).map_err(zova_error)
    }

    pub(crate) fn kv_clear_namespace(&mut self, namespace: Vec<u8>) -> PyResult<()> {
        self.db_mut()?
            .kv_clear_namespace(&namespace)
            .map_err(zova_error)
    }

    /// Return one page of a namespace in ascending key byte order as
    /// `(entries, has_more)`, where entries is a list of `(key, value)` pairs.
    ///
    /// Keys compare as raw bytes: a shorter key sorts before every longer key
    /// it prefixes. `start` is inclusive, `end` exclusive, and `after` skips
    /// through the given key; pass the last returned key as `after` to
    /// continue. Every value is `b""` when `keys_only` is true.
    #[pyo3(signature = (namespace, *, limit, prefix = Vec::new(), start = None, end = None, after = None, keys_only = false))]
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn kv_scan<'py>(
        &mut self,
        py: Python<'py>,
        namespace: Vec<u8>,
        limit: usize,
        prefix: Vec<u8>,
        start: Option<Vec<u8>>,
        end: Option<Vec<u8>>,
        after: Option<Vec<u8>>,
        keys_only: bool,
    ) -> PyResult<(Vec<(Bound<'py, PyBytes>, Bound<'py, PyBytes>)>, bool)> {
        let page = self
            .db_mut()?
            .kv_scan(
                &namespace,
                &zova_rust::KvScanOptions {
                    prefix: &prefix,
                    start: start.as_deref(),
                    end: end.as_deref(),
                    after: after.as_deref(),
                    limit,
                    keys_only,
                },
            )
            .map_err(zova_error)?;
        let entries = page
            .entries
            .iter()
            .map(|entry| (PyBytes::new(py, &entry.key), PyBytes::new(py, &entry.value)))
            .collect();
        Ok((entries, page.has_more))
    }

    /// Insert one entry only when its key is absent. Returns whether it was written.
    pub(crate) fn kv_put_if_absent(
        &mut self,
        namespace: Vec<u8>,
        key: Vec<u8>,
        value: Vec<u8>,
    ) -> PyResult<bool> {
        self.db_mut()?
            .kv_put_if_absent(&namespace, &key, &value)
            .map_err(zova_error)
    }

    /// Replace one value only when the current value equals `expected` byte
    /// for byte. A missing key never matches. Returns whether it was written.
    pub(crate) fn kv_compare_and_put(
        &mut self,
        namespace: Vec<u8>,
        key: Vec<u8>,
        expected: Vec<u8>,
        value: Vec<u8>,
    ) -> PyResult<bool> {
        self.db_mut()?
            .kv_compare_and_put(&namespace, &key, &expected, &value)
            .map_err(zova_error)
    }

    /// Delete one entry only when its current value equals `expected` byte
    /// for byte. A missing key never matches. Returns whether it was deleted.
    pub(crate) fn kv_compare_and_delete(
        &mut self,
        namespace: Vec<u8>,
        key: Vec<u8>,
        expected: Vec<u8>,
    ) -> PyResult<bool> {
        self.db_mut()?
            .kv_compare_and_delete(&namespace, &key, &expected)
            .map_err(zova_error)
    }

    pub(crate) fn __exit__(
        &mut self,
        _exc_type: Option<&Bound<'_, PyAny>>,
        _exc_value: Option<&Bound<'_, PyAny>>,
        _traceback: Option<&Bound<'_, PyAny>>,
    ) -> bool {
        self.close();
        false
    }
}

impl PyDatabase {
    /// Wrap a handle checked out of a pool.
    pub(crate) fn pooled(database: zova_rust::Database) -> Self {
        Self {
            inner: Some(database),
            release_gil: true,
        }
    }

    /// See `Database::undo_savepoint`.
    fn undo_savepoint(&mut self, name: &str, owned: bool) -> PyResult<()> {
        self.db_mut()?
            .undo_savepoint(name, owned)
            .map_err(zova_error)
    }

    pub(crate) fn db_mut(&mut self) -> PyResult<&mut zova_rust::Database> {
        self.inner.as_mut().ok_or_else(|| closed_error("database"))
    }
}

#[pymethods]
impl PySavepointContext {
    pub(crate) fn __enter__(&mut self, py: Python<'_>) -> PyResult<Py<PyDatabase>> {
        let mut database = self.database.borrow_mut(py);
        self.owned = !database.db_mut()?.in_transaction().map_err(zova_error)?;
        database.savepoint(&self.name)?;
        drop(database);
        self.active = true;
        Ok(self.database.clone_ref(py))
    }

    pub(crate) fn __exit__(
        &mut self,
        py: Python<'_>,
        exc_type: Option<&Bound<'_, PyAny>>,
        _exc_value: Option<&Bound<'_, PyAny>>,
        _traceback: Option<&Bound<'_, PyAny>>,
    ) -> PyResult<bool> {
        if !self.active {
            return Ok(false);
        }
        self.active = false;

        let mut database = self.database.borrow_mut(py);
        if exc_type.is_some() {
            database.undo_savepoint(&self.name, self.owned)?;
            return Ok(false);
        }
        if let Err(error) = database.release_savepoint(&self.name) {
            // The release can be a commit, and one that fails leaves the
            // savepoint open.
            let _ = database.undo_savepoint(&self.name, self.owned);
            return Err(error);
        }
        Ok(false)
    }
}

#[pyfunction]
pub(crate) fn convert_sqlite_to_zova(source: &str, destination: &str) -> PyResult<()> {
    zova_rust::Database::convert_sqlite_to_zova(source, destination).map_err(zova_error)
}

/// `store_files` works as in `Database.backup_to`.
#[pyfunction]
#[pyo3(signature = (source, destination, *, verify = true, store_files = false))]
pub(crate) fn restore_backup(
    source: &str,
    destination: &str,
    verify: bool,
    store_files: bool,
) -> PyResult<()> {
    let options = zova_rust::RestoreOptions {
        verify,
        store_files,
    };
    zova_rust::restore_backup(source, destination, options).map_err(zova_error)
}

/// Create an empty store file for `role` ("object", "vector" or "graph") at
/// `path`, which must end in `.zova` and must not exist.
#[pyfunction]
pub(crate) fn create_store(role: &str, path: &str) -> PyResult<()> {
    zova_rust::create_store(parse_store_role(role)?, path).map_err(zova_error)
}

/// Save the new paths of bound stores whose files were moved or renamed, so
/// that the CWAL set whose main file is `path` opens again. `moves` has a
/// `(role, name, path)` tuple for every store that is missing, and no other
/// handle may have the set open (`ZOVA_BUSY` after `busy_timeout_ms`). No file
/// is moved, copied or deleted; a store's `-wal` and `-zwal` files, those of the
/// two that it has, must be beside its new file. A second call with the same
/// moves changes nothing.
///
/// The present path of a store accepts a file that was changed or replaced
/// outside Zova. Every such store must be in `moves`, and none may have a WAL
/// with commits beside it: `ZOVA_COMMIT_SET_NEEDS_REPAIR` otherwise, whose
/// message says what to do.
///
/// Returns the indexes of the moves whose file nothing shows to be the newest
/// copy of its store. An older copy that only commits of that store alone
/// followed is not refused, and those commits are then missing.
#[pyfunction]
#[pyo3(signature = (path, moves, *, busy_timeout_ms = 0))]
pub(crate) fn relocate_stores(
    path: &str,
    moves: Vec<(String, String, String)>,
    busy_timeout_ms: u32,
) -> PyResult<Vec<usize>> {
    zova_rust::relocate_stores(path, &parse_moves(&moves)?, busy_timeout_ms).map_err(zova_error)
}

fn parse_moves(moves: &[(String, String, String)]) -> PyResult<Vec<zova_rust::StoreMove<'_>>> {
    moves
        .iter()
        .map(|(role, name, path)| {
            Ok(zova_rust::StoreMove {
                role: parse_store_role(role)?,
                name,
                path: path.as_ref(),
            })
        })
        .collect()
}

/// Remove bound stores whose files are lost from the CWAL set whose main file
/// is `path`, so that the set opens again without them. ALL DATA OF THE STORES
/// IS GIVEN UP FOR GOOD: the call raises `ZOVA_INVALID_ARGUMENT` unless
/// `confirm_data_loss` is true. A backup made before the loss is better; a
/// file that was only moved needs `relocate_stores` instead.
///
/// `stores` has a `(role, name)` tuple for every store that has no file, and no
/// other handle may have the set open (`ZOVA_BUSY`). A store that is not lost
/// but was moved, renamed or changed outside Zova goes into `moves`, under the
/// rules of `relocate_stores`, and its new path is saved in the same commit. The
/// stores go in one commit: a call that ended before it can be made again, and
/// after it raises `ZOVA_BOUND_STORE_NOT_FOUND`. References to the stores
/// elsewhere in the set stay, and past commits that also wrote them are no
/// longer whole. The history of a replication source is interrupted and must be
/// minted again, also when the call fails while it removes the stores, but not
/// when it is refused.
///
/// `prepared` must have an `(xid, decision)` tuple, the decision "commit" or
/// "abort", for each prepared transaction that wrote a lost store, holds main,
/// or holds a store whose newest commit over several files wrote a lost store;
/// otherwise the call raises `ZOVA_BUSY` and names them. The same commit carries
/// the decisions out. Of a committed transaction it keeps only what that wrote
/// outside the lost stores.
///
/// Returns `(stores, unproven)`: the removed stores as `StoreEntry` values with
/// their recorded paths, and the indexes of the `moves` whose file nothing shows
/// to be the newest copy of its store, as from `relocate_stores`.
///
/// Raises `ZOVA_BOUND_STORE_EXISTS` when a file is at a store's recorded path,
/// `ZOVA_INVALID_ARGUMENT` for a decision against the recorded outcome or for an
/// unknown transaction, and `ZOVA_COMMIT_SET_NEEDS_REPAIR` when a crash
/// interrupted a commit that a store in `moves` lacks and its file could be an
/// older copy.
#[pyfunction]
#[pyo3(signature = (path, stores, *, confirm_data_loss = false, busy_timeout_ms = 0, prepared = Vec::new(), moves = Vec::new()))]
pub(crate) fn drop_lost_stores(
    path: &str,
    stores: Vec<(String, String)>,
    confirm_data_loss: bool,
    busy_timeout_ms: u32,
    prepared: Vec<(Vec<u8>, String)>,
    moves: Vec<(String, String, String)>,
) -> PyResult<(Vec<PyStoreEntry>, Vec<usize>)> {
    let stores = stores
        .iter()
        .map(|(role, name)| {
            Ok(zova_rust::LostStore {
                role: parse_store_role(role)?,
                name,
            })
        })
        .collect::<PyResult<Vec<_>>>()?;
    let prepared = prepared
        .iter()
        .map(|(xid, decision)| {
            Ok((
                crate::prepared::xid(xid)?,
                crate::prepared::decision(decision)?,
            ))
        })
        .collect::<PyResult<Vec<_>>>()?;
    let options = zova_rust::DropLostStoresOptions {
        confirm_data_loss,
        busy_timeout_ms,
        prepared: &prepared,
        moves: &parse_moves(&moves)?,
    };
    let dropped = zova_rust::drop_lost_stores(path, &stores, options).map_err(zova_error)?;
    let stores = dropped.stores.into_iter().map(PyStoreEntry::from).collect();
    Ok((stores, dropped.unproven))
}

pub(crate) fn parse_store_role(role: &str) -> PyResult<zova_rust::StoreRole> {
    match role {
        "object" | "objects" => Ok(zova_rust::StoreRole::Object),
        "vector" | "vectors" => Ok(zova_rust::StoreRole::Vector),
        "graph" | "graphs" => Ok(zova_rust::StoreRole::Graph),
        _ => Err(PyValueError::new_err(
            "store role must be 'object', 'vector' or 'graph'",
        )),
    }
}

fn store_role_name(role: zova_rust::StoreRole) -> &'static str {
    match role {
        zova_rust::StoreRole::Object => "object",
        zova_rust::StoreRole::Vector => "vector",
        zova_rust::StoreRole::Graph => "graph",
    }
}

/// One bound store, from `Database.list_stores`. `role` is "object",
/// "vector" or "graph"; `slot` runs from 1 to 30; `path` is recorded as
/// given at bind time.
#[pyclass(name = "StoreEntry", frozen, skip_from_py_object)]
pub(crate) struct PyStoreEntry {
    #[pyo3(get)]
    role: &'static str,
    #[pyo3(get)]
    name: String,
    #[pyo3(get)]
    slot: u32,
    #[pyo3(get)]
    path: String,
}

#[pymethods]
impl PyStoreEntry {
    fn __repr__(&self) -> String {
        format!(
            "StoreEntry(role='{}', name='{}', slot={}, path='{}')",
            self.role, self.name, self.slot, self.path
        )
    }
}

impl From<zova_rust::StoreEntry> for PyStoreEntry {
    fn from(entry: zova_rust::StoreEntry) -> Self {
        Self {
            role: store_role_name(entry.role),
            name: entry.name,
            slot: entry.slot,
            path: entry.path.to_string_lossy().into_owned(),
        }
    }
}

/// The store bound for one role, from `Database.bound_store`. `path` is
/// recorded as given at bind time.
#[pyclass(name = "BoundStoreInfo", frozen, skip_from_py_object)]
pub(crate) struct PyBoundStoreInfo {
    #[pyo3(get)]
    path: String,
    #[pyo3(get)]
    store_id: String,
    #[pyo3(get)]
    bound_set_id: String,
    #[pyo3(get)]
    epoch: u64,
}

#[pymethods]
impl PyBoundStoreInfo {
    fn __repr__(&self) -> String {
        format!(
            "BoundStoreInfo(path='{}', store_id='{}', bound_set_id='{}', epoch={})",
            self.path, self.store_id, self.bound_set_id, self.epoch
        )
    }
}

impl From<zova_rust::BoundStoreInfo> for PyBoundStoreInfo {
    fn from(info: zova_rust::BoundStoreInfo) -> Self {
        Self {
            path: info.path.to_string_lossy().into_owned(),
            store_id: info.store_id,
            bound_set_id: info.bound_set_id,
            epoch: info.epoch,
        }
    }
}

/// Rows `Database.split_store` moved into the new store. Only the counts of
/// the split role are set.
#[pyclass(name = "SplitStoreCounts", frozen, skip_from_py_object)]
pub(crate) struct PySplitStoreCounts {
    #[pyo3(get)]
    objects: u64,
    #[pyo3(get)]
    chunks: u64,
    #[pyo3(get)]
    manifest_rows: u64,
    #[pyo3(get)]
    vector_collections: u64,
    #[pyo3(get)]
    vectors: u64,
    #[pyo3(get)]
    graphs: u64,
    #[pyo3(get)]
    nodes: u64,
    #[pyo3(get)]
    edges: u64,
}

#[pymethods]
impl PySplitStoreCounts {
    fn __repr__(&self) -> String {
        format!(
            "SplitStoreCounts(objects={}, chunks={}, manifest_rows={}, \
             vector_collections={}, vectors={}, graphs={}, nodes={}, edges={})",
            self.objects,
            self.chunks,
            self.manifest_rows,
            self.vector_collections,
            self.vectors,
            self.graphs,
            self.nodes,
            self.edges
        )
    }
}

impl From<zova_rust::SplitStoreCounts> for PySplitStoreCounts {
    fn from(counts: zova_rust::SplitStoreCounts) -> Self {
        Self {
            objects: counts.objects,
            chunks: counts.chunks,
            manifest_rows: counts.manifest_rows,
            vector_collections: counts.vector_collections,
            vectors: counts.vectors,
            graphs: counts.graphs,
            nodes: counts.nodes,
            edges: counts.edges,
        }
    }
}

/// What `Database.reclaim_space` did for one member file.
///
/// `member` is "main", "object_store", "vector_store", or "graph_store", and
/// `slot` the bound store's slot (`list_stores`), 0 for the main database.
/// `auto_vacuum` is "none", "full", or "incremental". When it is "none", the
/// member releases nothing and only `compact_to` drops its free pages.
#[pyclass(name = "ReclaimedMember", frozen, skip_from_py_object)]
pub(crate) struct PyReclaimedMember {
    #[pyo3(get)]
    member: String,
    #[pyo3(get)]
    slot: u32,
    #[pyo3(get)]
    auto_vacuum: String,
    #[pyo3(get)]
    page_size: u32,
    #[pyo3(get)]
    pages_released: u64,
    #[pyo3(get)]
    free_pages_left: u64,
}

#[pymethods]
impl PyReclaimedMember {
    fn __repr__(&self) -> String {
        format!(
            "ReclaimedMember(member='{}', slot={}, auto_vacuum='{}', page_size={}, \
             pages_released={}, free_pages_left={})",
            self.member,
            self.slot,
            self.auto_vacuum,
            self.page_size,
            self.pages_released,
            self.free_pages_left
        )
    }
}

impl From<zova_rust::ReclaimedMember> for PyReclaimedMember {
    fn from(member: zova_rust::ReclaimedMember) -> Self {
        Self {
            member: names::progress_member(member.member),
            slot: member.slot,
            auto_vacuum: names::auto_vacuum(member.auto_vacuum),
            page_size: member.page_size,
            pages_released: member.pages_released,
            free_pages_left: member.free_pages_left,
        }
    }
}

/// What `Database.checkpoint` did for one member file. `slot` is the bound
/// store's slot, 0 for the main database. `busy` is true when
/// another handle kept the checkpoint from finishing; the frame counts are 0
/// when the member is not in WAL mode.
#[pyclass(name = "CheckpointedMember", frozen, skip_from_py_object)]
pub(crate) struct PyCheckpointedMember {
    #[pyo3(get)]
    member: String,
    #[pyo3(get)]
    slot: u32,
    #[pyo3(get)]
    busy: bool,
    #[pyo3(get)]
    wal_frames: u64,
    #[pyo3(get)]
    checkpointed_frames: u64,
}

#[pymethods]
impl PyCheckpointedMember {
    fn __repr__(&self) -> String {
        format!(
            "CheckpointedMember(member='{}', slot={}, busy={}, wal_frames={}, checkpointed_frames={})",
            self.member,
            self.slot,
            if self.busy { "True" } else { "False" },
            self.wal_frames,
            self.checkpointed_frames
        )
    }
}

impl From<zova_rust::CheckpointedMember> for PyCheckpointedMember {
    fn from(member: zova_rust::CheckpointedMember) -> Self {
        Self {
            member: names::progress_member(member.member),
            slot: member.slot,
            busy: member.busy,
            wal_frames: member.wal_frames,
            checkpointed_frames: member.checkpointed_frames,
        }
    }
}

/// Storage-format facts about a `.zova` file, reported without opening or
/// mutating the file.
///
/// `compatibility` is the raw C ABI `zova_format_compatibility` code; the
/// public Python `zova.probe_format` wrapper converts it into the
/// `FormatCompatibility` enum.
#[pyclass(name = "FormatInfo", frozen, skip_from_py_object)]
#[derive(Clone)]
pub(crate) struct PyFormatInfo {
    #[pyo3(get)]
    format_version: u32,
    #[pyo3(get)]
    compatibility: i32,
}

/// Probe a `.zova` file's storage format without opening or mutating it.
///
/// The probe never requires an open database handle and never writes to the
/// probed file.
#[pyfunction]
pub(crate) fn probe_format(path: &str) -> PyResult<PyFormatInfo> {
    let info = zova_rust::probe_format(path).map_err(zova_error)?;
    Ok(PyFormatInfo {
        format_version: info.format_version,
        compatibility: info.compatibility as i32,
    })
}

/// Migrate a `.zova` file forward to this release's storage format.
///
/// Migration is explicit, copy-forward, and source-preserving: the source file
/// is never mutated, the destination must not already exist, and any failure
/// removes attempted output. When `verify` is true (the default), the migrated
/// destination is verified after the copy. A database with a non-bundled
/// extension installed needs that extension's trusted bundle in
/// `extension_bundles` or its `LinkedPlugin` in `plugins`, exactly as
/// `Database.open` does.
///
/// `progress`, when given, is called with a `Progress` event on this thread.
/// An exception it raises cancels the migration, which leaves the source
/// unchanged and creates no destination, and propagates.
#[pyfunction]
#[pyo3(signature = (source, destination, *, verify = true, extension_bundles = None, trust_store_path = None, progress = None, plugins = None))]
#[allow(clippy::too_many_arguments)]
pub(crate) fn migrate_database(
    source: &str,
    destination: &str,
    verify: bool,
    extension_bundles: Option<Vec<String>>,
    trust_store_path: Option<String>,
    progress: Option<Py<PyAny>>,
    plugins: Option<Vec<PyRef<'_, PyLinkedPlugin>>>,
) -> PyResult<()> {
    let extensions = extension_options(extension_bundles, trust_store_path);
    let options = zova_rust::MigrateOptions { verify };
    let plugins = plugins.map(|plugins| linked_plugins(Some(plugins)));
    match (progress, plugins) {
        (None, None) => {
            zova_rust::migrate_database_with_extensions(source, destination, options, &extensions)
                .map_err(zova_error)
        }
        (None, Some(plugins)) => zova_rust::migrate_database_with_plugins(
            source,
            destination,
            options,
            &extensions,
            &plugins,
        )
        .map_err(zova_error),
        (Some(callback), plugins) => {
            let mut handler = ProgressHandler::new(callback);
            let result = match plugins {
                None => zova_rust::migrate_database_with_progress(
                    source,
                    destination,
                    options,
                    &extensions,
                    |event| handler.call(event),
                ),
                Some(plugins) => zova_rust::migrate_database_with_plugins_and_progress(
                    source,
                    destination,
                    options,
                    &extensions,
                    &plugins,
                    |event| handler.call(event),
                ),
            };
            handler.finish(result)
        }
    }
}

/// Restore a valid `.zova` backup file into a new volatile in-memory database.
///
/// The returned database owns the source's schema and data entirely in memory
/// and never creates database, WAL, or journal files.
#[pyfunction]
#[pyo3(signature = (source, *, verify = true))]
pub(crate) fn restore_backup_to_memory(source: &str, verify: bool) -> PyResult<PyDatabase> {
    let database = zova_rust::restore_backup_to_memory(
        source,
        zova_rust::RestoreOptions {
            verify,
            ..Default::default()
        },
    )
    .map_err(zova_error)?;
    Ok(PyDatabase {
        release_gil: false,
        inner: Some(database),
    })
}
