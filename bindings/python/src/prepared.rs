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

pub(crate) fn decision(value: &str) -> PyResult<zova_rust::PreparedDecision> {
    match value {
        "commit" => Ok(zova_rust::PreparedDecision::Commit),
        "abort" => Ok(zova_rust::PreparedDecision::Abort),
        _ => Err(PyValueError::new_err(
            "decision must be 'commit' or 'abort'",
        )),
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

/// The replication token of a prepare or a resolution that succeeded.
/// `state` is one of:
///
/// - "not_replicated": the set has no source history. It never replicated,
///   stopped, or was promoted and not enabled again. There is nothing to
///   wait for.
/// - "available": `token`, a `CommitToken`, covers the operation: wait for it
///   with `Standby.wait`, or compare its position. It alone proves no
///   standby receipt and no durability on the source: the envelope it names
///   may not exist yet.
/// - "unavailable": the set replicates, but no token can be shown to cover
///   the operation. Not a failure or an abort, and no statement about
///   replication: the call's own result stands. `Database.commit_token()`
///   says why, or gives a token later.
///
/// `token` is None unless `state` is "available".
#[pyclass(name = "PreparedToken", frozen, skip_from_py_object)]
#[derive(Clone)]
pub(crate) struct PyPreparedToken {
    inner: zova_rust::PreparedToken,
}

#[pymethods]
impl PyPreparedToken {
    #[getter]
    fn state(&self) -> &'static str {
        self.inner.name()
    }

    #[getter]
    fn token(&self) -> Option<crate::replication::PyCommitToken> {
        self.inner.token().map(Into::into)
    }

    fn __repr__(&self) -> String {
        format!("PreparedToken(state='{}')", self.inner.name())
    }
}

impl From<zova_rust::PreparedToken> for PyPreparedToken {
    fn from(inner: zova_rust::PreparedToken) -> Self {
        Self { inner }
    }
}

/// What `Database.resolve_prepared` recorded: `outcome` ("unknown",
/// "prepared", "committed" or "aborted") after the call, whether this call
/// `recorded` it, and the `token` that covers it, a `PreparedToken`. A
/// retry's token may be lower than the first call's, or in a newer history.
/// An unknown id leaves nothing to cover: its state is "unavailable", or
/// "not_replicated" without a history.
#[pyclass(name = "PreparedResolution", frozen, skip_from_py_object)]
pub(crate) struct PyPreparedResolution {
    #[pyo3(get)]
    outcome: &'static str,
    #[pyo3(get)]
    recorded: bool,
    #[pyo3(get)]
    token: PyPreparedToken,
}

#[pymethods]
impl PyPreparedResolution {
    fn __repr__(&self) -> String {
        format!(
            "PreparedResolution(outcome='{}', recorded={}, token={})",
            self.outcome,
            if self.recorded { "True" } else { "False" },
            self.token.__repr__()
        )
    }
}

impl From<zova_rust::PreparedResolution> for PyPreparedResolution {
    fn from(resolution: zova_rust::PreparedResolution) -> Self {
        Self {
            outcome: resolution.outcome.name(),
            recorded: resolution.recorded,
            token: resolution.token.into(),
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
/// that nothing was prepared. `ZOVA_OBJECT_TRANSACTION_ACTIVE` also means
/// that the transaction is still open: end the open query and prepare again,
/// or roll back. When False, the transaction may be prepared:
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
            | zova_rust::Status::ObjectTransactionActive
            | zova_rust::Status::PreparedIdInUse
            | zova_rust::Status::ReplicationStandby
    )
}
