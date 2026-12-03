//! Store views: `Database.store(kind, name)` returns one of these, with only
//! that kind's calls plus the transaction calls, which act on the database.

use crate::database::PyDatabase;
use pyo3::exceptions::PyAttributeError;
use pyo3::prelude::*;

const TRANSACTION_METHODS: &[&str] = &["begin", "begin_immediate", "commit", "rollback"];

const OBJECT_METHODS: &[&str] = &[
    "set_object_compression",
    "put_object",
    "put_object_with_options",
    "get_object",
    "read_object_range",
    "has_object",
    "object_size",
    "object_chunk_count",
    "delete_object",
    "object_manifest",
    "get_object_chunk",
    "has_object_chunk",
    "put_object_chunk",
    "put_object_chunk_with_options",
    "delete_object_chunk",
    "assemble_object_from_chunks",
    "assemble_object_from_chunks_with_options",
    "object_writer",
    "object_writer_with_options",
    "object_reader",
    "object_seekable_reader",
];

const VECTOR_METHODS: &[&str] = &[
    "create_vector_collection",
    "has_vector_collection",
    "vector_collection_info",
    "list_vector_collections",
    "delete_vector_collection",
    "put_vector",
    "put_vectors",
    "get_vector",
    "has_vector",
    "delete_vector",
    "delete_vectors",
    "search_vectors",
    "search_vectors_in",
    "search_vectors_within",
    "search_vectors_in_within",
    "search_vectors_by_id",
    "search_vectors_by_id_in",
    "search_vectors_by_id_within",
    "search_vectors_by_id_in_within",
    "search_vectors_multi_i8",
];

const GRAPH_METHODS: &[&str] = &[
    "create_graph",
    "has_graph",
    "graph_info",
    "list_graphs",
    "delete_graph",
    "put_graph_node",
    "put_graph_nodes",
    "get_graph_node",
    "has_graph_node",
    "delete_graph_node",
    "delete_graph_nodes",
    "put_graph_edge",
    "put_graph_edges",
    "get_graph_edge",
    "has_graph_edge",
    "delete_graph_edge",
    "delete_graph_edges",
    "graph_degree",
    "graph_neighbors",
    "graph_walk",
    "put_graph_nodes_keyed",
    "put_graph_edges_keyed",
    "get_graph_nodes_keyed",
    "get_graph_edges_keyed",
    "graph_neighbors_keyed",
    "graph_degrees_keyed",
    "get_graph_edge_payloads",
    "replace_graph_edge_payloads",
    "graph_scan",
    "graph_walk_direction",
    "graph_walk_direction_profiled",
    "build_fresh_graph_keyed",
    "build_fresh_graph_prepared_keyed",
    "build_fresh_graph_prepared_keyed_with_payloads",
];

fn forward(
    py: Python<'_>,
    view: &Py<PyDatabase>,
    class: &str,
    methods: &[&str],
    name: &str,
) -> PyResult<Py<PyAny>> {
    if methods.contains(&name) || TRANSACTION_METHODS.contains(&name) {
        return Ok(view.bind(py).getattr(name)?.unbind());
    }
    Err(PyAttributeError::new_err(format!(
        "'{class}' object has no attribute '{name}'"
    )))
}

fn names(methods: &[&'static str]) -> Vec<&'static str> {
    let mut names = vec!["kind", "close"];
    names.extend_from_slice(TRANSACTION_METHODS);
    names.extend_from_slice(methods);
    names
}

macro_rules! store_view_class {
    ($rust:ident, $class:literal, $kind:literal, $methods:ident) => {
        /// One bound store's calls of one kind, from `Database.store`. Calls
        /// of other kinds do not exist on it; `begin`, `begin_immediate`,
        /// `commit` and `rollback` act on the database. Calls raise
        /// `ZOVA_BOUND_STORE_NOT_FOUND` once the store is unbound. The view
        /// keeps the database open until it is closed.
        #[pyclass(name = $class, unsendable)]
        pub(crate) struct $rust {
            view: Py<PyDatabase>,
        }

        #[pymethods]
        impl $rust {
            /// The store's kind.
            #[getter]
            fn kind(&self) -> &'static str {
                $kind
            }

            /// Release the view.
            fn close(&self, py: Python<'_>) {
                self.view.borrow_mut(py).close();
            }

            fn __enter__(slf: PyRef<'_, Self>) -> PyRef<'_, Self> {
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

            fn __getattr__(&self, py: Python<'_>, name: &str) -> PyResult<Py<PyAny>> {
                forward(py, &self.view, $class, $methods, name)
            }

            fn __dir__(&self) -> Vec<&'static str> {
                names($methods)
            }
        }
    };
}

store_view_class!(
    PyObjectStoreView,
    "ObjectStoreView",
    "objects",
    OBJECT_METHODS
);
store_view_class!(
    PyVectorStoreView,
    "VectorStoreView",
    "vectors",
    VECTOR_METHODS
);
store_view_class!(PyGraphStoreView, "GraphStoreView", "graphs", GRAPH_METHODS);

/// Wrap a view database in the class of its kind.
pub(crate) fn store_view(
    py: Python<'_>,
    kind: zova_rust::StoreKind,
    view: PyDatabase,
) -> PyResult<Py<PyAny>> {
    let view = Py::new(py, view)?;
    Ok(match kind {
        zova_rust::StoreKind::Object => Py::new(py, PyObjectStoreView { view })?.into_any(),
        zova_rust::StoreKind::Vector => Py::new(py, PyVectorStoreView { view })?.into_any(),
        zova_rust::StoreKind::Graph => Py::new(py, PyGraphStoreView { view })?.into_any(),
    })
}
