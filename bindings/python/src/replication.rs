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
