use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use pyo3::exceptions::PyValueError;
use pyo3::prelude::*;
use pyo3::types::PyBytes;

use crate::error::{closed_error, zova_error};
use crate::names;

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
    Ok(zova_rust::ReplicationOptions::default()
        .policy(parse_replication_policy(policy)?)
        .copy_lag_limit_bytes(copy_lag_limit_bytes)
        .retention_limit_bytes(retention_limit_bytes)
        .min_cut_interval_ms(min_cut_interval_ms))
}

/// The replication status of a set, from `Database.replication_status()`.
/// On a set without replication `enabled` is False, `history_id` is empty
/// and the numbers are 0. `invalidation_reason` is None, or "copy_lag",
/// "retention", "discontinuity" or "manual" once the history is invalidated;
/// `invalidation_time_ms` is Unix milliseconds with one-second precision.
/// `history_adoption_pending` is True until main adopts `history_id` (a
/// commit that never waits; a busy main or a prepared transaction holding
/// it defers it); `main_history_id` is main's own id, None when it has none.
/// `path_adoption_pending` is a mask of store slots whose file the node
/// state routes elsewhere than main's binding row. `open_prepared_records`
/// is how many prepared transactions are open, neither committed nor aborted,
/// in the history at `last_k` (at most 8); not how many are held now, which
/// `Database.prepared_transactions()` lists. `retired_prepared_sidecars` is
/// how many prepare files of resolved transactions wait to be removed.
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
    invalidation_reason: Option<String>,
    #[pyo3(get)]
    invalidation_last_valid_k: u64,
    #[pyo3(get)]
    invalidation_time_ms: i64,
    #[pyo3(get)]
    history_adoption_pending: bool,
    #[pyo3(get)]
    main_history_id: Option<String>,
    #[pyo3(get)]
    path_adoption_pending: u32,
    #[pyo3(get)]
    open_prepared_records: u32,
    #[pyo3(get)]
    retired_prepared_sidecars: u32,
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
            invalidation_reason: invalidation.map(|i| names::invalidation_reason(i.reason)),
            invalidation_last_valid_k: invalidation.map_or(0, |i| i.last_valid_k),
            invalidation_time_ms: invalidation.map_or(0, |i| i.time_ms),
            history_adoption_pending: status.history_adoption_pending,
            main_history_id: status.main_history_id,
            path_adoption_pending: status.path_adoption_pending,
            open_prepared_records: status.open_prepared_records,
            retired_prepared_sidecars: status.retired_prepared_sidecars,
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
/// characters, and the last envelope number in it (`k`), 0 at its start.
#[pyclass(name = "ReplicationPosition", frozen, skip_from_py_object)]
pub(crate) struct PyReplicationPosition {
    #[pyo3(get)]
    history_id: String,
    #[pyo3(get)]
    k: u64,
}

#[pymethods]
impl PyReplicationPosition {
    /// A position from its parts, such as a standby's positions sent from
    /// another process for `Database.acknowledge`.
    #[new]
    fn new(history_id: String, k: u64) -> Self {
        Self { history_id, k }
    }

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

impl From<&PyReplicationPosition> for zova_rust::ReplicationPosition {
    fn from(position: &PyReplicationPosition) -> Self {
        Self {
            history_id: position.history_id.clone(),
            k: position.k,
        }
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

/// Alpha: a commit token: the cut of a source history that holds every
/// commit finished on the set before `Database.commit_token()` returned it,
/// on any handle. `bytes(token)` is portable: store it or send it to another
/// process or machine, rebuild it with `CommitToken.from_bytes`, and wait on
/// it with `Standby.wait` on any standby of the same history.
#[pyclass(name = "CommitToken", frozen, skip_from_py_object)]
pub(crate) struct PyCommitToken {
    inner: zova_rust::CommitToken,
}

#[pymethods]
impl PyCommitToken {
    /// A token from its 64 portable bytes. Raises `ZOVA_INVALID_ARGUMENT`
    /// for a wrong length, an unknown version or nonzero reserved bytes.
    #[staticmethod]
    fn from_bytes(data: &[u8]) -> PyResult<Self> {
        Ok(Self {
            inner: zova_rust::CommitToken::from_bytes(data).map_err(zova_error)?,
        })
    }

    /// The history and cut the token names as a `ReplicationPosition`;
    /// `k` 0 means no replication envelope is needed yet.
    fn position(&self) -> PyResult<PyReplicationPosition> {
        Ok(self.inner.position().map_err(zova_error)?.into())
    }

    fn __bytes__<'py>(&self, py: Python<'py>) -> Bound<'py, PyBytes> {
        PyBytes::new(py, &self.inner.to_bytes())
    }

    fn __eq__(&self, other: &Self) -> bool {
        self.inner == other.inner
    }

    fn __repr__(&self) -> String {
        match self.inner.position() {
            Ok(p) => format!("CommitToken(history_id='{}', k={})", p.history_id, p.k),
            Err(_) => "CommitToken(<invalid>)".into(),
        }
    }
}

impl From<zova_rust::CommitToken> for PyCommitToken {
    fn from(inner: zova_rust::CommitToken) -> Self {
        Self { inner }
    }
}

/// How long one native wait runs before `wait()` checks whether the
/// standby was closed, so `close()` and `promote()` never wait longer than
/// this for a blocked `wait()`.
const WAIT_SLICE: Duration = Duration::from_millis(50);

/// Alpha: a replication standby. It receives envelopes from a primary and
/// applies them in order. Open the standby database itself read-only with
/// `Database.open(path, read_only=True)`; a read-write open raises
/// `ZOVA_REPLICATION_STANDBY`. Any thread may call `wait()` while another
/// receives and applies; each call releases the GIL.
#[pyclass(name = "Standby", frozen)]
pub(crate) struct PyStandby {
    inner: Mutex<Option<Arc<zova_rust::Standby>>>,
    closed: AtomicBool,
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
            inner: Mutex::new(Some(Arc::new(
                zova_rust::Standby::open(path).map_err(zova_error)?,
            ))),
            closed: AtomicBool::new(false),
        })
    }

    /// Store one envelope received from the primary. A damaged envelope
    /// raises `ZOVA_REPLICATION_ENVELOPE_CORRUPT`.
    fn receive(&self, py: Python<'_>, envelope: &[u8]) -> PyResult<()> {
        let standby = self.standby()?;
        py.detach(|| standby.receive(envelope)).map_err(zova_error)
    }

    /// Apply up to `max_envelopes` received envelopes (0 for all) and
    /// return how many were applied.
    #[pyo3(signature = (max_envelopes = 0))]
    fn apply(&self, py: Python<'_>, max_envelopes: u64) -> PyResult<u64> {
        let standby = self.standby()?;
        py.detach(|| standby.apply(max_envelopes))
            .map_err(zova_error)
    }

    /// The `(received, applied)` positions as `ReplicationPosition`s.
    fn positions(&self) -> PyResult<(PyReplicationPosition, PyReplicationPosition)> {
        let positions = self.standby()?.positions().map_err(zova_error)?;
        Ok((positions.received.into(), positions.applied.into()))
    }

    /// How many prepared transactions are open, neither committed nor
    /// aborted, in the history at the applied position (at most 8): those
    /// that a promotion there leaves in doubt.
    fn open_prepared_records(&self) -> PyResult<u32> {
        self.standby()?.open_prepared_records().map_err(zova_error)
    }

    /// The ids (16 bytes each) of the prepared transactions
    /// `open_prepared_records` counts, ascending. Envelopes received but not
    /// applied do not count, and `promote` applies them first. The list does
    /// not show that every vote reached the standby: compare its received
    /// position with the prepares' tokens before a promotion.
    fn open_prepared_xids<'py>(&self, py: Python<'py>) -> PyResult<Vec<Bound<'py, PyBytes>>> {
        let xids = self.standby()?.open_prepared_xids().map_err(zova_error)?;
        Ok(xids.iter().map(|xid| PyBytes::new(py, xid)).collect())
    }

    /// Wait until the standby's `which` position (`"received"` or
    /// `"applied"`) reaches `token`, or `timeout` seconds pass (None waits
    /// without limit; 0 checks once). Returns whether it was reached.
    /// Raises `ZOVA_REPLICATION_HISTORY_MISMATCH` for a token of another
    /// history, and `ZOVA_MISUSE` when the standby is closed or promoted
    /// while it waits.
    #[pyo3(signature = (token, which = "applied", timeout = None))]
    fn wait(
        &self,
        py: Python<'_>,
        token: &PyCommitToken,
        which: &str,
        timeout: Option<f64>,
    ) -> PyResult<bool> {
        let which = match which {
            "received" => zova_rust::StandbyPosition::Received,
            "applied" => zova_rust::StandbyPosition::Applied,
            _ => {
                return Err(PyValueError::new_err(
                    "which must be 'received' or 'applied'",
                ))
            }
        };
        let deadline = match timeout {
            None => None,
            Some(t) if t.is_finite() && t >= 0.0 => {
                Some(Instant::now() + Duration::from_secs_f64(t.min(1e9)))
            }
            Some(_) => {
                return Err(PyValueError::new_err(
                    "timeout must be a non-negative number",
                ))
            }
        };
        let standby = self.standby()?;
        let token = token.inner;
        py.detach(|| loop {
            // As when the native close ends a blocked wait: ZOVA_MISUSE.
            if self.closed.load(Ordering::Acquire) {
                return Err(zova_error(zova_rust::Error::Zova {
                    status: zova_rust::Status::Misuse,
                    status_name: zova_rust::Status::Misuse.name(),
                    message: Some("standby is closed".into()),
                }));
            }
            let slice = match deadline {
                None => WAIT_SLICE,
                Some(d) => WAIT_SLICE.min(d.saturating_duration_since(Instant::now())),
            };
            if standby
                .wait(&token, which, Some(slice))
                .map_err(zova_error)?
            {
                return Ok(true);
            }
            if deadline.is_some_and(|d| Instant::now() >= d) {
                return Ok(false);
            }
        })
    }

    /// Apply every received envelope, then turn the standby into an
    /// ordinary writable CWAL set at its path, and return the last applied
    /// position of the history it followed as a `ReplicationPosition`. The
    /// promoted set does not replicate: `Database.enable_replication()` on
    /// it mints a new history. Closes the standby whatever the result.
    /// Raises `ZOVA_BUSY` while a reader has the standby open (nothing
    /// changes) and `ZOVA_DESTINATION_EXISTS` if `<path>-stores` exists.
    /// After a crash or another error, open the standby and promote again;
    /// if `open` raises `ZOVA_REPLICATION_NEEDS_BOOTSTRAP`, the set is
    /// already promoted. While a promotion runs, `open` raises `ZOVA_BUSY`.
    /// After an interrupted one a read-only open of the set raises
    /// `ZOVA_COMMIT_SET_NEEDS_REPAIR`, whose message says how to finish it.
    fn promote(&self, py: Python<'_>) -> PyResult<PyReplicationPosition> {
        let standby = self.release(py).ok_or_else(|| closed_error("standby"))?;
        Ok(py.detach(|| standby.promote()).map_err(zova_error)?.into())
    }

    /// Close the standby; a blocked `wait()` raises `ZOVA_MISUSE`.
    fn close(&self, py: Python<'_>) {
        drop(self.release(py));
    }

    fn __enter__(slf: Py<Self>) -> Py<Self> {
        slf
    }

    fn __exit__(
        &self,
        py: Python<'_>,
        _exc_type: Option<&Bound<'_, PyAny>>,
        _exc_value: Option<&Bound<'_, PyAny>>,
        _traceback: Option<&Bound<'_, PyAny>>,
    ) -> bool {
        self.close(py);
        false
    }
}

impl PyStandby {
    fn standby(&self) -> PyResult<Arc<zova_rust::Standby>> {
        if self.closed.load(Ordering::Acquire) {
            return Err(closed_error("standby"));
        }
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
            .ok_or_else(|| closed_error("standby"))
    }

    /// Refuse new calls and return the handle once no other call holds it:
    /// receive and apply finish, and waits leave within one slice.
    fn release(&self, py: Python<'_>) -> Option<zova_rust::Standby> {
        self.closed.store(true, Ordering::Release);
        let mut standby = self
            .inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take()?;
        py.detach(|| loop {
            match Arc::try_unwrap(standby) {
                Ok(standby) => return Some(standby),
                Err(shared) => {
                    standby = shared;
                    std::thread::sleep(Duration::from_millis(1));
                }
            }
        })
    }
}
