//! `Pool`: writers and read-only readers shared by Python threads.

use crate::database::PyDatabase;
use crate::error::{closed_error, zova_error};
use crate::extension::{linked_plugins, PyLinkedPlugin};
use crate::notification::PyPoolSubscription;
use crate::sql_function;
use pyo3::exceptions::PyValueError;
use pyo3::prelude::*;
use pyo3::types::PyAny;
use std::sync::Mutex;
use std::time::Duration;

/// Run `f` with the GIL released, so other threads run Python and SQL.
///
/// `f` may capture `!Send` handles. That is sound here: `detach` runs `f`
/// on this thread before returning, and the handles belong to unsendable
/// classes, which no other thread can use meanwhile.
pub(crate) fn without_gil<T>(py: Python<'_>, f: impl FnOnce() -> T) -> T {
    struct AssertSend<V>(V);
    // SAFETY: see the function comment; the value never leaves this thread.
    unsafe impl<V> Send for AssertSend<V> {}
    impl<V> AssertSend<V> {
        fn into_inner(self) -> V {
            self.0
        }
    }
    let job = AssertSend(f);
    py.detach(move || AssertSend(job.into_inner()()))
        .into_inner()
}

/// Writers (one on plain WAL, up to 64 on CWAL) and read-only readers on
/// one database file.
///
/// The pool is safe to share between threads. `reader()` and `writer()`
/// check out a handle as a `Database` that belongs to the calling thread
/// until it is closed; closing it, or leaving its `with` block, hands it
/// back and rolls back a transaction still open on it.
#[pyclass(name = "Pool", frozen)]
pub(crate) struct PyPool {
    inner: Mutex<Option<zova_rust::Pool>>,
}

impl PyPool {
    fn pool(&self) -> PyResult<zova_rust::Pool> {
        self.inner
            .lock()
            .map_err(|_| closed_error("pool"))?
            .clone()
            .ok_or_else(|| closed_error("pool"))
    }
}

fn checkout_timeout(timeout: Option<f64>) -> PyResult<Option<Duration>> {
    timeout
        .map(|seconds| {
            Duration::try_from_secs_f64(seconds).map_err(|_| {
                PyValueError::new_err("timeout must be a non-negative number of seconds")
            })
        })
        .transpose()
}

#[pymethods]
impl PyPool {
    /// Open a pool on an existing database file. `reader_count` 0 selects 4
    /// (at most 64); `writer_count` 0 selects 1 (at most 64; more than one
    /// needs CWAL); `busy_timeout_ms` 0 selects 5000. Bundles and plugins
    /// load once for every handle. In-memory databases are refused.
    #[staticmethod]
    #[pyo3(signature = (path, *, reader_count = 0, read_only = false, busy_timeout_ms = 0, extension_bundles = None, trust_store_path = None, plugins = None, writer_count = 0))]
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn open(
        path: &str,
        reader_count: u32,
        read_only: bool,
        busy_timeout_ms: u32,
        extension_bundles: Option<Vec<String>>,
        trust_store_path: Option<String>,
        plugins: Option<Vec<PyRef<'_, PyLinkedPlugin>>>,
        writer_count: u32,
    ) -> PyResult<Self> {
        let options = zova_rust::PoolOptions {
            reader_count,
            writer_count,
            read_only,
            busy_timeout_ms,
        };
        let extensions = zova_rust::ExtensionOptions {
            bundle_paths: extension_bundles
                .unwrap_or_default()
                .into_iter()
                .map(Into::into)
                .collect(),
            trust_store_path: trust_store_path.map(Into::into),
        };
        let pool = zova_rust::Pool::open_with_plugins(
            path,
            options,
            &extensions,
            &linked_plugins(plugins),
        )
        .map_err(zova_error)?;
        Ok(Self {
            inner: Mutex::new(Some(pool)),
        })
    }

    /// Number of reader handles.
    #[getter]
    pub(crate) fn reader_count(&self) -> PyResult<u32> {
        Ok(self.pool()?.reader_count())
    }

    /// Number of writer handles.
    #[getter]
    pub(crate) fn writer_count(&self) -> PyResult<u32> {
        Ok(self.pool()?.writer_count())
    }

    /// Check out a free reader, waiting up to `timeout` seconds (None: until
    /// one is free). Raises `ZovaError` with status `BUSY` on timeout. The
    /// wait releases the GIL.
    #[pyo3(signature = (timeout = None))]
    pub(crate) fn reader(&self, py: Python<'_>, timeout: Option<f64>) -> PyResult<PyDatabase> {
        let pool = self.pool()?;
        let timeout = checkout_timeout(timeout)?;
        let reader = without_gil(py, || pool.reader(timeout)).map_err(zova_error)?;
        Ok(PyDatabase::pooled(reader.into_database()))
    }

    /// Check out a free writer, waiting like `reader()`. On CWAL a writer's
    /// `begin()` is optimistic: a conflicting transaction raises `ZovaError`
    /// with status `CONFLICT` until it is rolled back.
    #[pyo3(signature = (timeout = None))]
    pub(crate) fn writer(&self, py: Python<'_>, timeout: Option<f64>) -> PyResult<PyDatabase> {
        let pool = self.pool()?;
        let timeout = checkout_timeout(timeout)?;
        let writer = without_gil(py, || pool.writer(timeout)).map_err(zova_error)?;
        Ok(PyDatabase::pooled(writer.into_database()))
    }

    /// Subscribe to notifications committed on any handle of the pool.
    /// Every subscription of the pool, on any handle, receives them after
    /// the publishing transaction commits.
    pub(crate) fn listen(&self, channel: &str) -> PyResult<PyPoolSubscription> {
        let subscription = self.pool()?.listen(channel).map_err(zova_error)?;
        Ok(PyPoolSubscription {
            inner: Mutex::new(Some(subscription)),
        })
    }

    /// Register a scalar SQL function on every handle, under the rules of
    /// `Database.register_function`. Raises `ZovaError` with status `MISUSE`
    /// while any handle is checked out.
    #[pyo3(signature = (name, arity, function, *, deterministic = false, direct_only = false, innocuous = false))]
    pub(crate) fn register_function(
        &self,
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
        self.pool()?
            .register_function(name, arity, flags, move |args| {
                sql_function::call(&function, args)
            })
            .map_err(zova_error)
    }

    /// Select object compression on every handle (the native code of
    /// `ObjectCompression`). Raises `ZovaError` with status `MISUSE` while
    /// any handle is checked out.
    pub(crate) fn set_object_compression(&self, compression: i32) -> PyResult<()> {
        let compression = crate::database::object_compression(compression)?;
        self.pool()?
            .set_object_compression(compression)
            .map_err(zova_error)
    }

    /// Drop this object's reference to the pool. The handles close once
    /// every checked-out handle has been returned as well.
    pub(crate) fn close(&self) {
        if let Ok(mut inner) = self.inner.lock() {
            inner.take();
        }
    }

    pub(crate) fn __enter__(slf: Py<Self>) -> Py<Self> {
        slf
    }

    pub(crate) fn __exit__(
        &self,
        _exc_type: Option<&Bound<'_, PyAny>>,
        _exc_value: Option<&Bound<'_, PyAny>>,
        _traceback: Option<&Bound<'_, PyAny>>,
    ) -> bool {
        self.close();
        false
    }
}
