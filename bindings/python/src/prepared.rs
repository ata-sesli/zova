//! Prepared transactions (2.0 alpha surface, #410). See
//! `Database.begin_preparable` and docs/concurrency.md, "Prepared
//! transactions".

use pyo3::exceptions::PyValueError;
use pyo3::prelude::*;
use pyo3::types::PyBytes;

pub(crate) fn xid(bytes: &[u8]) -> PyResult<zova_rust::PreparedXid> {
    bytes
        .try_into()
        .map_err(|_| PyValueError::new_err("a prepared-transaction id is 16 bytes"))
}

pub(crate) fn decision(value: &str) -> PyResult<zova_rust::Decision> {
    match value {
        "commit" => Ok(zova_rust::Decision::Commit),
        "abort" => Ok(zova_rust::Decision::Abort),
        _ => Err(PyValueError::new_err(
            "decision must be 'commit' or 'abort'",
        )),
    }
}

pub(crate) fn outcome_name(outcome: zova_rust::PreparedOutcome) -> &'static str {
    match outcome {
        zova_rust::PreparedOutcome::Prepared => "prepared",
        zova_rust::PreparedOutcome::Committed => "committed",
        zova_rust::PreparedOutcome::Aborted => "aborted",
        _ => "unknown",
    }
}

/// A member: "main", or a `(kind, name)` tuple for a bound store, kind
/// "object", "vector" or "graph".
pub(crate) fn member(value: &Bound<'_, PyAny>) -> PyResult<zova_rust::PreparedMember> {
    if let Ok(text) = value.extract::<String>() {
        if text == "main" {
            return Ok(zova_rust::PreparedMember::Main);
        }
        return Err(PyValueError::new_err(
            "a member is 'main' or a (kind, name) tuple",
        ));
    }
    let (kind, name): (String, String) = value
        .extract()
        .map_err(|_| PyValueError::new_err("a member is 'main' or a (kind, name) tuple"))?;
    Ok(zova_rust::PreparedMember::Store {
        kind: crate::database::parse_store_role(&kind)?,
        name,
    })
}

/// What `Database.resolve_prepared` recorded: `outcome` ("unknown",
/// "prepared", "committed" or "aborted") after the call, and whether this
/// call `recorded` it.
#[pyclass(name = "PreparedResolution", frozen, skip_from_py_object)]
pub(crate) struct PyPreparedResolution {
    #[pyo3(get)]
    outcome: &'static str,
    #[pyo3(get)]
    recorded: bool,
}

#[pymethods]
impl PyPreparedResolution {
    fn __repr__(&self) -> String {
        format!(
            "PreparedResolution(outcome='{}', recorded={})",
            self.outcome,
            if self.recorded { "True" } else { "False" }
        )
    }
}

impl From<zova_rust::Resolution> for PyPreparedResolution {
    fn from(resolution: zova_rust::Resolution) -> Self {
        Self {
            outcome: outcome_name(resolution.outcome),
            recorded: resolution.recorded,
        }
    }
}

/// An outstanding prepared transaction, from
/// `Database.prepared_transactions()`. `installed` is False for one
/// prepared on another installation of the set (a file-level copy), which
/// alone can resolve it.
#[pyclass(name = "PreparedTransaction", frozen, skip_from_py_object)]
pub(crate) struct PyPreparedTransaction {
    xid: [u8; 16],
    #[pyo3(get)]
    installed: bool,
}

#[pymethods]
impl PyPreparedTransaction {
    #[getter]
    fn xid<'py>(&self, py: Python<'py>) -> Bound<'py, PyBytes> {
        PyBytes::new(py, &self.xid)
    }

    fn __repr__(&self) -> String {
        let hex: String = self.xid.iter().map(|b| format!("{b:02x}")).collect();
        format!(
            "PreparedTransaction(xid='{hex}', installed={})",
            if self.installed { "True" } else { "False" }
        )
    }
}

impl From<zova_rust::PreparedTransaction> for PyPreparedTransaction {
    fn from(entry: zova_rust::PreparedTransaction) -> Self {
        Self {
            xid: entry.xid,
            installed: entry.installed,
        }
    }
}

/// Whether a `ZovaError` raised by `Database.prepare_transaction` means
/// that nothing was prepared. When False, the transaction may be prepared:
/// ask `Database.prepared_outcome`. It speaks only about the attempt that
/// raised the error: repeating an uncertain prepare raises `ZOVA_MISUSE`,
/// although the first attempt may be durable. Pass it no other call's
/// error: `ZOVA_BUSY` from `Database.prepared_outcome` is not a no vote.
#[pyfunction]
pub(crate) fn is_definitely_not_prepared(error: &Bound<'_, PyAny>) -> bool {
    let Ok(status) = error.getattr("status").and_then(|s| s.extract::<i32>()) else {
        return false;
    };
    matches!(
        zova_rust::Status::from_raw(status),
        zova_rust::Status::InvalidArgument
            | zova_rust::Status::Misuse
            | zova_rust::Status::ReadOnly
            | zova_rust::Status::Busy
            | zova_rust::Status::Conflict
            | zova_rust::Status::PreparedIdInUse
            | zova_rust::Status::PrepareReplicated
            | zova_rust::Status::ReplicationStandby
    )
}
