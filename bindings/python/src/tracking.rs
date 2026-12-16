//! Change tracking (#413): pages, entries and status as Python objects.

use pyo3::prelude::*;
use pyo3::types::{PyBytes, PyFloat, PyInt, PyString, PyTuple};

use crate::error::zova_error;
use crate::names;

fn value_to_py(py: Python<'_>, value: &zova_rust::TrackingValue) -> Py<PyAny> {
    match value {
        zova_rust::TrackingValue::Null => py.None(),
        zova_rust::TrackingValue::Integer(v) => PyInt::new(py, *v).into_any().unbind(),
        zova_rust::TrackingValue::Float(v) => PyFloat::new(py, *v).into_any().unbind(),
        zova_rust::TrackingValue::Text(v) => PyString::new(py, v).into_any().unbind(),
        zova_rust::TrackingValue::Blob(v) => PyBytes::new(py, v).into_any().unbind(),
    }
}

fn values_to_py(py: Python<'_>, values: &[zova_rust::TrackingValue]) -> PyResult<Py<PyTuple>> {
    Ok(PyTuple::new(py, values.iter().map(|v| value_to_py(py, v)))?.unbind())
}

pub(crate) fn expiry_name(expiry: Option<zova_rust::TrackingExpiry>) -> Option<String> {
    expiry.map(names::tracking_expiry)
}

/// One changed key at the revision of its latest change. `key` is a tuple
/// (the rowid, or the PRIMARY KEY columns in order). `row` is a tuple of the
/// row's values in the page's column order, or None when the row is deleted
/// (`deleted` is True) or the page was read with `keys_only`.
#[pyclass(name = "TrackingEntry", frozen, skip_from_py_object)]
pub(crate) struct PyTrackingEntry {
    #[pyo3(get)]
    revision: i64,
    #[pyo3(get)]
    key: Py<PyTuple>,
    #[pyo3(get)]
    row: Option<Py<PyTuple>>,
    #[pyo3(get)]
    deleted: bool,
}

#[pymethods]
impl PyTrackingEntry {
    fn __repr__(&self) -> String {
        format!(
            "TrackingEntry(revision={}, deleted={})",
            self.revision,
            if self.deleted { "True" } else { "False" }
        )
    }
}

/// A page of changes read in one snapshot, from
/// `Database.read_tracking_page`. Every change through `ack_revision` is in
/// this page or an earlier one of the sequence: acknowledge it once they are
/// applied. `cursor` (opaque bytes) resumes after the page.
#[pyclass(name = "TrackingPage", frozen, skip_from_py_object)]
pub(crate) struct PyTrackingPage {
    #[pyo3(get)]
    entries: Vec<Py<PyTrackingEntry>>,
    #[pyo3(get)]
    columns: Vec<String>,
    #[pyo3(get)]
    cursor: Py<PyBytes>,
    #[pyo3(get)]
    ack_revision: i64,
    #[pyo3(get)]
    head: i64,
    #[pyo3(get)]
    reached_head: bool,
}

#[pymethods]
impl PyTrackingPage {
    fn __repr__(&self) -> String {
        format!(
            "TrackingPage(entries={}, ack_revision={}, head={}, reached_head={})",
            self.entries.len(),
            self.ack_revision,
            self.head,
            if self.reached_head { "True" } else { "False" }
        )
    }
}

impl PyTrackingPage {
    pub(crate) fn from_page(py: Python<'_>, page: zova_rust::TrackingPage) -> PyResult<Self> {
        let mut entries = Vec::with_capacity(page.entries.len());
        for entry in &page.entries {
            let (row, deleted) = match &entry.row {
                zova_rust::TrackingRow::Present(values) => (Some(values_to_py(py, values)?), false),
                zova_rust::TrackingRow::Deleted => (None, true),
                zova_rust::TrackingRow::NotRead => (None, false),
                // A state this binding was not updated for; it has no number.
                _ => {
                    return Err(zova_error(zova_rust::Error::UnknownCode {
                        what: "tracking row state",
                        code: -1,
                    }))
                }
            };
            entries.push(Py::new(
                py,
                PyTrackingEntry {
                    revision: entry.revision,
                    key: values_to_py(py, &entry.key)?,
                    row,
                    deleted,
                },
            )?);
        }
        Ok(Self {
            entries,
            columns: page.columns,
            cursor: PyBytes::new(py, &page.cursor).unbind(),
            ack_revision: page.ack_revision,
            head: page.head,
            reached_head: page.reached_head,
        })
    }
}

/// One consumer in a `TrackingStatus`. `expiry` is None while it is live, or
/// "key_budget", "byte_budget", "lag_limit" or "lease".
#[pyclass(name = "TrackingConsumerStatus", frozen, skip_from_py_object)]
pub(crate) struct PyTrackingConsumerStatus {
    #[pyo3(get)]
    name: String,
    #[pyo3(get)]
    revision: i64,
    #[pyo3(get)]
    lag: i64,
    #[pyo3(get)]
    expiry: Option<String>,
    #[pyo3(get)]
    stale: bool,
}

#[pymethods]
impl PyTrackingConsumerStatus {
    fn __repr__(&self) -> String {
        format!(
            "TrackingConsumerStatus(name='{}', revision={}, lag={})",
            self.name, self.revision, self.lag
        )
    }
}

/// A tracked table's state, from `Database.tracking_status`. `table` is
/// None once the table was dropped; `physical_pages` is None unless asked
/// for.
#[pyclass(name = "TrackingStatus", frozen, skip_from_py_object)]
pub(crate) struct PyTrackingStatus {
    #[pyo3(get)]
    id: i64,
    #[pyo3(get)]
    table: Option<String>,
    #[pyo3(get)]
    incarnation: i64,
    #[pyo3(get)]
    head: i64,
    #[pyo3(get)]
    floor: i64,
    #[pyo3(get)]
    rows_retained: i64,
    #[pyo3(get)]
    bytes_retained: i64,
    #[pyo3(get)]
    rows_reclaimable: i64,
    #[pyo3(get)]
    bytes_reclaimable: i64,
    #[pyo3(get)]
    key_budget: u64,
    #[pyo3(get)]
    byte_budget: u64,
    #[pyo3(get)]
    retained_multiplier: u32,
    #[pyo3(get)]
    reclaimable_multiplier: u32,
    #[pyo3(get)]
    enforcement_behind: bool,
    #[pyo3(get)]
    oversized_revision: bool,
    #[pyo3(get)]
    refused: u64,
    #[pyo3(get)]
    physical_pages: Option<i64>,
    #[pyo3(get)]
    consumers: Vec<Py<PyTrackingConsumerStatus>>,
}

#[pymethods]
impl PyTrackingStatus {
    fn __repr__(&self) -> String {
        format!(
            "TrackingStatus(table={:?}, head={}, floor={}, consumers={})",
            self.table,
            self.head,
            self.floor,
            self.consumers.len()
        )
    }
}

impl PyTrackingStatus {
    pub(crate) fn from_status(py: Python<'_>, status: zova_rust::TrackingStatus) -> PyResult<Self> {
        let consumers = status
            .consumers
            .into_iter()
            .map(|c| {
                Py::new(
                    py,
                    PyTrackingConsumerStatus {
                        name: c.name,
                        revision: c.revision,
                        lag: c.lag,
                        expiry: expiry_name(c.expiry),
                        stale: c.stale,
                    },
                )
            })
            .collect::<PyResult<_>>()?;
        Ok(Self {
            id: status.id,
            table: status.table,
            incarnation: status.incarnation,
            head: status.head,
            floor: status.floor,
            rows_retained: status.rows_retained,
            bytes_retained: status.bytes_retained,
            rows_reclaimable: status.rows_reclaimable,
            bytes_reclaimable: status.bytes_reclaimable,
            key_budget: status.budgets.keys,
            byte_budget: status.budgets.bytes,
            retained_multiplier: status.budgets.retained_multiplier,
            reclaimable_multiplier: status.budgets.reclaimable_multiplier,
            enforcement_behind: status.enforcement_behind,
            oversized_revision: status.oversized_revision,
            refused: status.refused,
            physical_pages: status.physical_pages,
            consumers,
        })
    }
}
