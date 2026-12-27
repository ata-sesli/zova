mod database;
mod error;
mod extension;
mod fresh_build;
mod graph;
mod graph_keyed;
mod index_build;
mod names;
mod notification;
mod object;
mod pool;
mod prepared;
mod progress;
mod replication;
mod sql_function;
mod statement;
mod store_view;
mod tracking;
mod vector;

use database::{
    convert_sqlite_to_zova, create_store, drop_lost_stores, migrate_database, probe_format,
    relocate_stores, restore_backup, restore_backup_to_memory, PyBoundStoreInfo,
    PyCheckpointedMember, PyDatabase, PyFormatInfo, PyReclaimedMember, PySavepointContext,
    PySplitStoreCounts, PyStoreEntry,
};
use error::{ClosedHandleError, UnknownCodeError, ZovaError};
use extension::{
    trust_extension_bundle, untrust_extension_bundle, verify_extension_bundle, PyExtensionInfo,
    PyLinkedPlugin,
};
use fresh_build::{PyFreshBuild, PyFreshBuildProfile, PyFreshBuildResult};
use graph::{
    PyGraphEdge, PyGraphEdgeInput, PyGraphInfo, PyGraphNeighbor, PyGraphNeighborsOptions,
    PyGraphNode, PyGraphNodeInput, PyGraphWalkItem, PyGraphWalkOptions,
};
use graph_keyed::{
    PyGraphFreshEdgeInput, PyGraphFreshNodeInput, PyGraphKeyedEdge, PyGraphKeyedNeighbor,
    PyGraphKeyedNode, PyGraphScanPage, PyGraphWalkDirectionOptions, PyGraphWalkProfile,
};
use notification::{PyNotification, PyPoolSubscription, PySubscription};
use object::{
    object_chunk_id, object_id, PyObjectChunkId, PyObjectId, PyObjectManifest,
    PyObjectManifestChunk, PyObjectPutOptions, PyObjectReader, PyObjectSeekableReader,
    PyObjectWriter,
};
use pool::PyPool;
use progress::PyProgress;
use pyo3::prelude::*;
use replication::{
    PyCommitToken, PyProducer, PyReplicationPosition, PyReplicationStatus, PyStandby,
};
use statement::PyStatement;
use tracking::{PyTrackingConsumerStatus, PyTrackingEntry, PyTrackingPage, PyTrackingStatus};
use vector::{
    encode_f32_le, PyVector, PyVectorCollectionInfo, PyVectorCollectionOptions, PyVectorInput,
    PyVectorSearchResult,
};

#[pymodule]
fn _native(py: Python<'_>, m: &Bound<'_, PyModule>) -> PyResult<()> {
    m.add("ZovaError", py.get_type::<ZovaError>())?;
    m.add("UnknownCodeError", py.get_type::<UnknownCodeError>())?;
    m.add("ClosedHandleError", py.get_type::<ClosedHandleError>())?;
    m.add_class::<PyDatabase>()?;
    m.add_class::<store_view::PyObjectStoreView>()?;
    m.add_class::<store_view::PyVectorStoreView>()?;
    m.add_class::<store_view::PyGraphStoreView>()?;
    m.add_class::<PyPool>()?;
    m.add_class::<PySavepointContext>()?;
    m.add_class::<PyNotification>()?;
    m.add_class::<PySubscription>()?;
    m.add_class::<PyPoolSubscription>()?;
    m.add_class::<PyStatement>()?;
    m.add_class::<PyObjectId>()?;
    m.add_class::<PyObjectChunkId>()?;
    m.add_class::<PyObjectManifestChunk>()?;
    m.add_class::<PyObjectManifest>()?;
    m.add_class::<PyObjectPutOptions>()?;
    m.add_class::<PyObjectReader>()?;
    m.add_class::<PyObjectSeekableReader>()?;
    m.add_class::<PyObjectWriter>()?;
    m.add_class::<PyVectorCollectionOptions>()?;
    m.add_class::<PyVectorCollectionInfo>()?;
    m.add_class::<PyVector>()?;
    m.add_class::<PyVectorInput>()?;
    m.add_class::<PyVectorSearchResult>()?;
    m.add_class::<PyExtensionInfo>()?;
    m.add_class::<PyFormatInfo>()?;
    m.add_class::<PyProgress>()?;
    m.add_class::<PyReclaimedMember>()?;
    m.add_class::<PyCheckpointedMember>()?;
    m.add_class::<PyBoundStoreInfo>()?;
    m.add_class::<PySplitStoreCounts>()?;
    m.add_class::<PyStoreEntry>()?;
    m.add_class::<PyGraphInfo>()?;
    m.add_class::<PyGraphNodeInput>()?;
    m.add_class::<PyGraphNode>()?;
    m.add_class::<PyGraphEdgeInput>()?;
    m.add_class::<PyGraphEdge>()?;
    m.add_class::<PyGraphNeighborsOptions>()?;
    m.add_class::<PyGraphNeighbor>()?;
    m.add_class::<PyGraphWalkOptions>()?;
    m.add_class::<PyGraphWalkItem>()?;
    m.add_class::<PyGraphKeyedNode>()?;
    m.add_class::<PyGraphKeyedEdge>()?;
    m.add_class::<PyGraphKeyedNeighbor>()?;
    m.add_class::<PyGraphScanPage>()?;
    m.add_class::<PyGraphWalkDirectionOptions>()?;
    m.add_class::<PyGraphWalkProfile>()?;
    m.add_class::<PyGraphFreshNodeInput>()?;
    m.add_class::<PyGraphFreshEdgeInput>()?;
    m.add_class::<PyFreshBuild>()?;
    m.add_class::<PyFreshBuildProfile>()?;
    m.add_class::<PyFreshBuildResult>()?;
    m.add_class::<PyLinkedPlugin>()?;
    m.add_class::<PyReplicationPosition>()?;
    m.add_class::<PyCommitToken>()?;
    m.add_class::<PyStandby>()?;
    m.add_class::<PyTrackingConsumerStatus>()?;
    m.add_class::<PyTrackingEntry>()?;
    m.add_class::<PyTrackingPage>()?;
    m.add_class::<PyTrackingStatus>()?;
    m.add_class::<index_build::PyIndexBuild>()?;
    m.add_class::<index_build::PyIndexBuildProgress>()?;
    m.add_class::<index_build::PyIndexBuildStatus>()?;
    m.add_class::<index_build::PyIndexBuildViolation>()?;
    m.add_class::<PyProducer>()?;
    m.add_class::<PyReplicationStatus>()?;
    m.add_class::<prepared::PyPreparedResolution>()?;
    m.add_class::<prepared::PyPreparedToken>()?;
    m.add_class::<prepared::PyPreparedTransaction>()?;
    m.add_function(wrap_pyfunction!(prepared::is_definitely_not_prepared, m)?)?;
    m.add_function(wrap_pyfunction!(convert_sqlite_to_zova, m)?)?;
    m.add_function(wrap_pyfunction!(create_store, m)?)?;
    m.add_function(wrap_pyfunction!(relocate_stores, m)?)?;
    m.add_function(wrap_pyfunction!(drop_lost_stores, m)?)?;
    m.add_function(wrap_pyfunction!(restore_backup, m)?)?;
    m.add_function(wrap_pyfunction!(restore_backup_to_memory, m)?)?;
    m.add_function(wrap_pyfunction!(probe_format, m)?)?;
    m.add_function(wrap_pyfunction!(migrate_database, m)?)?;
    m.add_function(wrap_pyfunction!(object_id, m)?)?;
    m.add_function(wrap_pyfunction!(object_chunk_id, m)?)?;
    m.add_function(wrap_pyfunction!(encode_f32_le, m)?)?;
    m.add_function(wrap_pyfunction!(verify_extension_bundle, m)?)?;
    m.add_function(wrap_pyfunction!(trust_extension_bundle, m)?)?;
    m.add_function(wrap_pyfunction!(untrust_extension_bundle, m)?)?;
    m.add_function(wrap_pyfunction!(abi_version, m)?)?;
    m.add_function(wrap_pyfunction!(abi_version_string, m)?)?;
    Ok(())
}

/// The C ABI version as `(major, minor, patch)`.
#[pyfunction]
fn abi_version() -> (u32, u32, u32) {
    let version = zova_rust::abi_version();
    (version.major, version.minor, version.patch)
}

/// The C ABI version string.
#[pyfunction]
fn abi_version_string() -> &'static str {
    zova_rust::abi_version_string()
}
