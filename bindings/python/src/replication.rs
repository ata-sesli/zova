use std::sync::{Arc, Mutex};

use pyo3::exceptions::PyValueError;
use pyo3::prelude::*;

use crate::error::{closed_error, zova_error};

pub(crate) fn parse_replication_policy(policy: &str) -> PyResult<zova_rust::ReplicationPolicy> {
    match policy {
        "invalidate" => Ok(zova_rust::ReplicationPolicy::Invalidate),
        "retain" => Ok(zova_rust::ReplicationPolicy::Retain),
        "backpressure" => Ok(zova_rust::ReplicationPolicy::Backpressure),
        _ => Err(PyValueError::new_err(
            "replication policy must be 'invalidate', 'retain' or 'backpressure'",
        )),
    }
}

pub(crate) fn replication_options(
    policy: &str,
    copy_lag_limit_bytes: u64,
    retention_limit_bytes: u64,
    min_cut_interval_ms: u32,
) -> PyResult<zova_rust::ReplicationOptions> {
    Ok(zova_rust::ReplicationOptions {
        policy: parse_replication_policy(policy)?,
        copy_lag_limit_bytes,
        retention_limit_bytes,
        min_cut_interval_ms,
    })
}

/// The replication status of a set, from `Database.replication_status()`.
/// On a set without replication `enabled` is False, `history_id` is empty
/// and the numbers are 0. `invalidation_reason` is None, or "copy_lag",
/// "retention", "discontinuity" or "manual" once the history is invalidated;
/// `invalidation_time_ms` is Unix milliseconds with one-second precision.
#[pyclass(name = "ReplicationStatus", frozen, skip_from_py_object)]
pub(crate) struct PyReplicationStatus {
    #[pyo3(get)]
    enabled: bool,
    #[pyo3(get)]
    history_id: String,
    #[pyo3(get)]
    last_k: u64,
    #[pyo3(get)]
    copy_lag_bytes: u64,
    #[pyo3(get)]
    retained_bytes: u64,
    #[pyo3(get)]
    producer_running: bool,
    #[pyo3(get)]
    invalidated: bool,
    #[pyo3(get)]
    invalidation_reason: Option<&'static str>,
    #[pyo3(get)]
    invalidation_last_valid_k: u64,
    #[pyo3(get)]
    invalidation_time_ms: i64,
}

#[pymethods]
impl PyReplicationStatus {
    fn __repr__(&self) -> String {
        format!(
            "ReplicationStatus(enabled={}, history_id='{}', last_k={}, invalidated={})",
            if self.enabled { "True" } else { "False" },
            self.history_id,
            self.last_k,
            if self.invalidated { "True" } else { "False" },
        )
    }
}

impl From<zova_rust::ReplicationStatus> for PyReplicationStatus {
    fn from(status: zova_rust::ReplicationStatus) -> Self {
        let invalidation = status.invalidation;
        Self {
            enabled: status.enabled,
            history_id: status.history_id,
            last_k: status.last_k,
            copy_lag_bytes: status.copy_lag_bytes,
            retained_bytes: status.retained_bytes,
            producer_running: status.producer_running,
            invalidated: invalidation.is_some(),
            invalidation_reason: invalidation.map(|i| match i.reason {
                Some(zova_rust::InvalidationReason::CopyLag) => "copy_lag",
                Some(zova_rust::InvalidationReason::Retention) => "retention",
                Some(zova_rust::InvalidationReason::Discontinuity) => "discontinuity",
                Some(zova_rust::InvalidationReason::Manual) => "manual",
                _ => "unknown",
            }),
            invalidation_last_valid_k: invalidation.map_or(0, |i| i.last_valid_k),
            invalidation_time_ms: invalidation.map_or(0, |i| i.time_ms),
        }
    }
}

/// Alpha: the producer of a replication-enabled set. It cuts every new
/// commit into envelopes, which `Database.read_envelope` returns. One
/// producer per set (`ZOVA_BUSY`). `run()` blocks without holding the GIL
/// until `stop()` or `close()` from another thread; it raises
/// `ZOVA_REPLICATION_HISTORY_INVALIDATED` or
/// `ZOVA_REPLICATION_HISTORY_DISCONTINUITY` once the history is invalidated.
#[pyclass(name = "Producer", frozen)]
pub(crate) struct PyProducer {
    inner: Mutex<Option<Arc<zova_rust::Producer>>>,
}

#[pymethods]
impl PyProducer {
    /// Open the replication-enabled set at `path` as its producer.
    /// `min_cut_interval_ms` overrides the set's minimum time between cuts
    /// (0: the set's).
    #[staticmethod]
    #[pyo3(signature = (path, *, min_cut_interval_ms = 0))]
    fn open(path: &str, min_cut_interval_ms: u32) -> PyResult<Self> {
        let producer = zova_rust::Producer::open(
            path,
            zova_rust::ProducerOptions {
                min_cut_interval_ms,
            },
        )
        .map_err(zova_error)?;
        Ok(Self {
            inner: Mutex::new(Some(Arc::new(producer))),
        })
    }

    /// Cut commits into envelopes until `stop()` or `close()`.
    fn run(&self, py: Python<'_>) -> PyResult<()> {
        let producer = self.producer()?;
        py.detach(move || producer.run()).map_err(zova_error)
    }

    /// Make `run()` return; also before it starts.
    fn stop(&self) -> PyResult<()> {
        self.producer()?.stop();
        Ok(())
    }

    /// Stop `run()` and release the producer once it returns.
    fn close(&self) {
        let producer = self.inner.lock().unwrap_or_else(|e| e.into_inner()).take();
        if let Some(producer) = producer {
            producer.stop();
        }
    }

    fn __enter__(slf: Py<Self>) -> Py<Self> {
        slf
    }

    fn __exit__(
        &self,
        _exc_type: Option<&Bound<'_, PyAny>>,
        _exc_value: Option<&Bound<'_, PyAny>>,
        _traceback: Option<&Bound<'_, PyAny>>,
    ) -> bool {
        self.close();
        false
    }
}

impl PyProducer {
    fn producer(&self) -> PyResult<Arc<zova_rust::Producer>> {
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
            .ok_or_else(|| closed_error("producer"))
    }
}

/// A replication position: the history it belongs to, as 32 lowercase hex
/// characters, and the number of commits applied in it (`k`).
#[pyclass(name = "ReplicationPosition", frozen, skip_from_py_object)]
pub(crate) struct PyReplicationPosition {
    #[pyo3(get)]
    history_id: String,
    #[pyo3(get)]
    k: u64,
}

#[pymethods]
impl PyReplicationPosition {
    fn __repr__(&self) -> String {
        format!(
            "ReplicationPosition(history_id='{}', k={})",
            self.history_id, self.k
        )
    }

    fn __eq__(&self, other: &Self) -> bool {
        self.history_id == other.history_id && self.k == other.k
    }
}

impl From<zova_rust::ReplicationPosition> for PyReplicationPosition {
    fn from(position: zova_rust::ReplicationPosition) -> Self {
        Self {
            history_id: position.history_id,
            k: position.k,
        }
    }
}

/// Alpha: a replication standby. It receives envelopes from a primary and
/// applies them in order. Open the standby database itself read-only with
/// `Database.open(path, read_only=True)`; a read-write open raises
/// `ZOVA_REPLICATION_STANDBY`.
#[pyclass(name = "Standby", unsendable)]
pub(crate) struct PyStandby {
    inner: Option<zova_rust::Standby>,
}

#[pymethods]
impl PyStandby {
    /// Create a standby database at `path` from the bootstrap in
    /// `bootstrap_dir`. Raises `ZOVA_DESTINATION_EXISTS` when `path` exists
    /// and `ZOVA_REPLICATION_NEEDS_BOOTSTRAP` when the bootstrap is missing.
    #[staticmethod]
    fn create(path: &str, bootstrap_dir: &str) -> PyResult<()> {
        zova_rust::Standby::create(path, bootstrap_dir).map_err(zova_error)
    }

    /// Open the standby at `path`. One handle at a time applies to a
    /// standby; a second open raises `ZOVA_BUSY`.
    #[staticmethod]
    fn open(path: &str) -> PyResult<Self> {
        Ok(Self {
            inner: Some(zova_rust::Standby::open(path).map_err(zova_error)?),
        })
    }

    /// Store one envelope received from the primary. A damaged envelope
    /// raises `ZOVA_REPLICATION_ENVELOPE_CORRUPT`.
    fn receive(&mut self, envelope: &[u8]) -> PyResult<()> {
        self.standby()?.receive(envelope).map_err(zova_error)
    }

    /// Apply up to `max_envelopes` received envelopes (0 for all) and
    /// return how many were applied.
    #[pyo3(signature = (max_envelopes = 0))]
    fn apply(&mut self, max_envelopes: u64) -> PyResult<u64> {
        self.standby()?.apply(max_envelopes).map_err(zova_error)
    }

    /// The `(received, applied)` positions as `ReplicationPosition`s.
    fn positions(&mut self) -> PyResult<(PyReplicationPosition, PyReplicationPosition)> {
        let positions = self.standby()?.positions().map_err(zova_error)?;
        Ok((positions.received.into(), positions.applied.into()))
    }

    fn close(&mut self) {
        self.inner.take();
    }

    fn __enter__(slf: Py<Self>) -> Py<Self> {
        slf
    }

    fn __exit__(
        &mut self,
        _exc_type: Option<&Bound<'_, PyAny>>,
        _exc_value: Option<&Bound<'_, PyAny>>,
        _traceback: Option<&Bound<'_, PyAny>>,
    ) -> bool {
        self.close();
        false
    }
}

impl PyStandby {
    fn standby(&mut self) -> PyResult<&mut zova_rust::Standby> {
        self.inner.as_mut().ok_or_else(|| closed_error("standby"))
    }
}
