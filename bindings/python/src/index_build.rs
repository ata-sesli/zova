//! Online index builds (#419): build handles, progress, violations and
//! durable status as Python objects.

use crate::error::{closed_error, zova_error};
use crate::pool::without_gil;
use pyo3::prelude::*;
use pyo3::types::PyTuple;

pub(crate) fn options(
    batch_budget_us: u32,
    max_duty_percent: u32,
    max_snapshots: u32,
    keys: u64,
    bytes: u64,
) -> zova_rust::IndexBuildOptions {
    zova_rust::IndexBuildOptions::default()
        .batch_budget_us(batch_budget_us)
        .max_duty_percent(max_duty_percent)
        .max_snapshots(max_snapshots)
        .budgets(zova_rust::TrackingBudgets {
            keys,
            bytes,
            retained_multiplier: 0,
            reclaimable_multiplier: 0,
        })
}

/// The duplicate key that refused a unique build. `at` is "early" (the
/// start's first snapshot; nothing was left), "scan" (the scan of the
/// complete index) or "late" (a row changed after the scan); `key` is a
/// tuple of SQL literals, one per key column.
#[pyclass(name = "IndexBuildViolation", frozen, skip_from_py_object)]
pub(crate) struct PyIndexBuildViolation {
    #[pyo3(get)]
    at: &'static str,
    #[pyo3(get)]
    key: Py<PyTuple>,
}

#[pymethods]
impl PyIndexBuildViolation {
    fn __repr__(&self, py: Python<'_>) -> String {
        format!(
            "IndexBuildViolation(at={:?}, key={})",
            self.at,
            self.key
                .bind(py)
                .repr()
                .map(|r| r.to_string())
                .unwrap_or_default()
        )
    }
}

impl PyIndexBuildViolation {
    pub(crate) fn from_violation(
        py: Python<'_>,
        violation: zova_rust::IndexBuildViolation,
    ) -> PyResult<Self> {
        Ok(Self {
            at: match violation.at {
                zova_rust::IndexViolationAt::Early => "early",
                zova_rust::IndexViolationAt::Scan => "scan",
                zova_rust::IndexViolationAt::Late => "late",
                _ => "unknown",
            },
            key: PyTuple::new(py, violation.key)?.unbind(),
        })
    }
}

/// A handle's in-process progress; nothing here is stored. `phase` is
/// "building", "validating", "finishing", "cancelling" or "done";
/// `run_done` of `run_total` entries of the current snapshot run are
/// appended.
#[pyclass(name = "IndexBuildProgress", frozen, skip_from_py_object)]
pub(crate) struct PyIndexBuildProgress {
    #[pyo3(get)]
    phase: &'static str,
    #[pyo3(get)]
    unique: bool,
    #[pyo3(get)]
    run_done: u64,
    #[pyo3(get)]
    run_total: u64,
    #[pyo3(get)]
    batches: u64,
    #[pyo3(get)]
    snapshots: u64,
    #[pyo3(get)]
    backlog_entries: u64,
    #[pyo3(get)]
    cancel_entries: u64,
}

#[pymethods]
impl PyIndexBuildProgress {
    fn __repr__(&self) -> String {
        format!(
            "IndexBuildProgress(phase={:?}, run_done={}, run_total={}, batches={})",
            self.phase, self.run_done, self.run_total, self.batches
        )
    }
}

/// A build's durable status: what any handle or process sees. `state` is
/// "incomplete", "awaiting_validation", "declared", "cancel_interrupted",
/// "index_missing" or "index_changed". `index_sql` is the index's stored
/// statement (its coverage while incomplete), None with no index.
#[pyclass(name = "IndexBuildStatus", frozen, skip_from_py_object)]
pub(crate) struct PyIndexBuildStatus {
    #[pyo3(get)]
    name: String,
    #[pyo3(get)]
    table: String,
    #[pyo3(get)]
    target_sql: String,
    #[pyo3(get)]
    index_sql: Option<String>,
    #[pyo3(get)]
    state: &'static str,
    #[pyo3(get)]
    unique: bool,
    #[pyo3(get)]
    batches: i64,
}

#[pymethods]
impl PyIndexBuildStatus {
    fn __repr__(&self) -> String {
        format!(
            "IndexBuildStatus(name={:?}, table={:?}, state={:?}, batches={})",
            self.name, self.table, self.state, self.batches
        )
    }
}

impl PyIndexBuildStatus {
    pub(crate) fn from_status(status: zova_rust::IndexBuildStatus) -> Self {
        Self {
            name: status.name,
            table: status.table,
            target_sql: status.target_sql,
            index_sql: status.index_sql,
            state: match status.state {
                zova_rust::IndexBuildState::Incomplete => "incomplete",
                zova_rust::IndexBuildState::AwaitingValidation => "awaiting_validation",
                zova_rust::IndexBuildState::Declared => "declared",
                zova_rust::IndexBuildState::CancelInterrupted => "cancel_interrupted",
                zova_rust::IndexBuildState::IndexMissing => "index_missing",
                zova_rust::IndexBuildState::IndexChanged => "index_changed",
                _ => "unknown",
            },
            unique: status.unique,
            batches: status.batches,
        }
    }
}

/// One execution of an online index build, from
/// `Database.start_index_build`, `resume_index_build` or
/// `cancel_index_build`. Closing it (or leaving its `with` block) releases
/// the handle only: the build's durable state stays, and
/// `Database.resume_index_build` continues it later. Cancelling is explicit.
#[pyclass(name = "IndexBuild", unsendable)]
pub(crate) struct PyIndexBuild {
    inner: Option<zova_rust::IndexBuild>,
}

impl PyIndexBuild {
    pub(crate) fn new(build: zova_rust::IndexBuild) -> Self {
        Self { inner: Some(build) }
    }

    fn build_mut(&mut self) -> PyResult<&mut zova_rust::IndexBuild> {
        self.inner
            .as_mut()
            .ok_or_else(|| closed_error("index build"))
    }
}

#[pymethods]
impl PyIndexBuild {
    /// One bounded step (a batch, a validation slice or a cleanup
    /// transaction), with the GIL released. True when the build, or its
    /// cancellation, is done. A unique build that finds a duplicate key
    /// raises ZOVA_CONSTRAINT after removing the index and its state;
    /// `violation()` names the key.
    fn step(&mut self, py: Python<'_>) -> PyResult<bool> {
        let build = self.build_mut()?;
        without_gil(py, || build.step()).map_err(zova_error)
    }

    /// Step until done, with the GIL released during each step. Signals are
    /// checked between steps: KeyboardInterrupt leaves the build at a step
    /// boundary, resumable.
    fn run(&mut self, py: Python<'_>) -> PyResult<()> {
        loop {
            let build = self.build_mut()?;
            if without_gil(py, || build.step()).map_err(zova_error)? {
                return Ok(());
            }
            py.check_signals()?;
        }
    }

    /// Cancel the build: later steps remove the index and the build's state,
    /// a batch at a time.
    fn cancel(&mut self) -> PyResult<()> {
        self.build_mut()?.cancel().map_err(zova_error)
    }

    fn progress(&mut self) -> PyResult<PyIndexBuildProgress> {
        let progress = self.build_mut()?.progress().map_err(zova_error)?;
        Ok(PyIndexBuildProgress {
            phase: match progress.phase {
                zova_rust::IndexBuildPhase::Building => "building",
                zova_rust::IndexBuildPhase::Validating => "validating",
                zova_rust::IndexBuildPhase::Finishing => "finishing",
                zova_rust::IndexBuildPhase::Cancelling => "cancelling",
                zova_rust::IndexBuildPhase::Done => "done",
                _ => "unknown",
            },
            unique: progress.unique,
            run_done: progress.run_done,
            run_total: progress.run_total,
            batches: progress.batches,
            snapshots: progress.snapshots,
            backlog_entries: progress.backlog_entries,
            cancel_entries: progress.cancel_entries,
        })
    }

    /// The duplicate key that refused a unique build, or None.
    fn violation(&mut self, py: Python<'_>) -> PyResult<Option<PyIndexBuildViolation>> {
        self.build_mut()?
            .violation()
            .map_err(zova_error)?
            .map(|violation| PyIndexBuildViolation::from_violation(py, violation))
            .transpose()
    }

    /// Release the handle; never cancels the build. Closing twice is a no-op.
    fn close(&mut self) {
        self.inner = None;
    }

    #[getter]
    fn closed(&self) -> bool {
        self.inner.is_none()
    }

    fn __enter__(slf: PyRef<'_, Self>) -> PyRef<'_, Self> {
        slf
    }

    fn __exit__(
        &mut self,
        _exc_type: Option<&Bound<'_, PyAny>>,
        _exc: Option<&Bound<'_, PyAny>>,
        _traceback: Option<&Bound<'_, PyAny>>,
    ) -> bool {
        self.close();
        false
    }
}
