use std::sync::Arc;

use napi::bindgen_prelude::{
    AsyncTask, BigInt, Either3, Either4, Float32Array, Int8Array, ToNapiValue, TypeName,
    Uint16Array, Uint8Array,
};
use napi::{Env, Result, Task};
use napi_derive::napi;

use crate::database::{
    migrate_options, native_kv_scan_page, parse_checkpoint_mode, parse_commit_protocol,
    reclaim_options, DatabaseState, ExtensionSelection, NativeCheckpointedMember, NativeDatabase,
    NativeExtensionOptions, NativeFormatInfo, NativeKvEntry, NativeKvScanOptions, NativeKvScanPage,
    NativeReclaimedMember, OwnedKvScanOptions,
};
use crate::error::zova_error;
use crate::graph::{
    target_type, NativeGraphEdgeInput, NativeGraphNodeInput, NativeGraphWalkItem,
    NativeGraphWalkOptions,
};
use crate::prepared::{NativePreparedResolution, NativePreparedTransaction};
use crate::progress::{NativeCancelToken, ProgressFunction, TaskProgress};
use crate::replication::{
    NativeReplicationOptions, NativeReplicationPosition, NativeReplicationStatus,
};
use crate::subscription::NativeSubscription;
use crate::tracking::{
    NativeTrackingBudgets, NativeTrackingConsumerOptions, NativeTrackingPage,
    NativeTrackingReadOptions, NativeTrackingStatus,
};
use crate::vector::{native_search_results, NativeVectorInput, NativeVectorSearchResult};

#[cfg_attr(test, allow(dead_code))]
pub struct RestoreTask {
    source: String,
    destination: String,
    verify: bool,
    store_files: bool,
}

impl Task for RestoreTask {
    type Output = ();
    type JsValue = ();

    fn compute(&mut self) -> Result<Self::Output> {
        zova::restore_backup(
            &self.source,
            &self.destination,
            zova::RestoreOptions {
                verify: self.verify,
                store_files: self.store_files,
            },
        )
        .map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, _: Self::Output) -> Result<Self::JsValue> {
        Ok(())
    }
}

#[cfg_attr(test, allow(dead_code))]
pub struct RestoreToMemoryTask {
    source: String,
    verify: bool,
}

impl Task for RestoreToMemoryTask {
    type Output = zova::SharedDatabase;
    type JsValue = NativeDatabase;

    fn compute(&mut self) -> Result<Self::Output> {
        zova::SharedDatabase::restore_backup_to_memory(
            &self.source,
            zova::RestoreOptions {
                verify: self.verify,
                ..Default::default()
            },
        )
        .map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(NativeDatabase {
            state: Arc::new(DatabaseState::new(output)),
        })
    }
}

struct DatabaseTaskState {
    database: zova::SharedDatabase,
    state: Arc<DatabaseState>,
}

impl DatabaseTaskState {
    fn new(database: &NativeDatabase) -> Result<Self> {
        Ok(Self {
            database: database.state.register_child()?,
            state: database.state.clone(),
        })
    }

    fn finish(self) {
        self.state.child_closed();
    }
}

type TrackingCall<O> = Box<dyn FnOnce(&zova::SharedDatabase) -> zova::Result<O> + Send>;

/// One change-tracking call on the worker thread pool; `convert` makes its
/// result a JavaScript value on the main thread.
pub struct TrackingTask<O: Send + 'static, J> {
    state: Option<DatabaseTaskState>,
    call: Option<TrackingCall<O>>,
    convert: fn(O) -> Result<J>,
}

impl<O: Send + 'static, J: ToNapiValue + TypeName> TrackingTask<O, J> {
    fn new(
        database: &NativeDatabase,
        call: impl FnOnce(&zova::SharedDatabase) -> zova::Result<O> + Send + 'static,
        convert: fn(O) -> Result<J>,
    ) -> Result<AsyncTask<Self>> {
        Ok(AsyncTask::new(Self {
            state: Some(DatabaseTaskState::new(database)?),
            call: Some(Box::new(call)),
            convert,
        }))
    }
}

impl<O: Send + 'static, J: ToNapiValue + TypeName> Task for TrackingTask<O, J> {
    type Output = O;
    type JsValue = J;

    fn compute(&mut self) -> Result<Self::Output> {
        let database = &self.state.as_ref().expect("task state").database;
        (self.call.take().expect("task call"))(database).map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        (self.convert)(output)
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

fn unit(value: ()) -> Result<()> {
    Ok(value)
}

pub struct ExecTask {
    state: Option<DatabaseTaskState>,
    sql: String,
}

impl Task for ExecTask {
    type Output = ();
    type JsValue = ();

    fn compute(&mut self) -> Result<Self::Output> {
        self.state
            .as_ref()
            .expect("task state")
            .database
            .exec(&self.sql)
            .map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, _: Self::Output) -> Result<Self::JsValue> {
        Ok(())
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

pub struct IsReadOnlyTask {
    state: Option<DatabaseTaskState>,
}

impl Task for IsReadOnlyTask {
    type Output = bool;
    type JsValue = bool;

    fn compute(&mut self) -> Result<Self::Output> {
        let database = &self.state.as_ref().expect("task state").database;
        database.is_read_only().map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(output)
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

pub struct CommitProtocolTask {
    state: Option<DatabaseTaskState>,
    /// `None` reports the protocol; `Some` switches the set to it first.
    protocol: Option<zova::CommitProtocol>,
}

impl Task for CommitProtocolTask {
    type Output = zova::CommitProtocol;
    type JsValue = String;

    fn compute(&mut self) -> Result<Self::Output> {
        let database = &self.state.as_ref().expect("task state").database;
        if let Some(protocol) = self.protocol {
            database.set_commit_protocol(protocol).map_err(zova_error)?;
        }
        database.commit_protocol().map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(output.name().to_owned())
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

pub struct ReplicationTask {
    state: Option<DatabaseTaskState>,
    op: ReplicationOp,
}

enum ReplicationOp {
    Enable(zova::ReplicationOptions),
    Disable,
    SetOptions(zova::ReplicationOptions),
    Remint,
}

impl Task for ReplicationTask {
    type Output = ();
    type JsValue = ();

    fn compute(&mut self) -> Result<Self::Output> {
        let database = &self.state.as_ref().expect("task state").database;
        match self.op {
            ReplicationOp::Enable(options) => database.enable_replication(options),
            ReplicationOp::Disable => database.disable_replication(),
            ReplicationOp::SetOptions(options) => database.set_replication_options(options),
            ReplicationOp::Remint => database.remint_history(),
        }
        .map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, _: Self::Output) -> Result<Self::JsValue> {
        Ok(())
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

pub struct PreparedTask {
    state: Option<DatabaseTaskState>,
    xid: zova::PreparedXid,
    op: PreparedOp,
}

enum PreparedOp {
    Resolve(zova::PreparedDecision),
    Outcome,
    Forget,
    List,
}

pub enum PreparedOutput {
    Resolution(zova::PreparedResolution),
    Outcome(zova::PreparedOutcome),
    Forgotten(bool),
    List(Vec<zova::PreparedTransaction>),
}

impl Task for PreparedTask {
    type Output = PreparedOutput;
    type JsValue = Either4<NativePreparedResolution, String, bool, Vec<NativePreparedTransaction>>;

    fn compute(&mut self) -> Result<Self::Output> {
        let database = &self.state.as_ref().expect("task state").database;
        match self.op {
            PreparedOp::Resolve(decision) => database
                .resolve_prepared(&self.xid, decision)
                .map(PreparedOutput::Resolution),
            PreparedOp::Outcome => database
                .prepared_outcome(&self.xid)
                .map(PreparedOutput::Outcome),
            PreparedOp::Forget => database
                .forget_prepared(&self.xid)
                .map(PreparedOutput::Forgotten),
            PreparedOp::List => database.prepared_transactions().map(PreparedOutput::List),
        }
        .map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(match output {
            PreparedOutput::Resolution(resolution) => Either4::A(resolution.into()),
            PreparedOutput::Outcome(outcome) => Either4::B(outcome.name().to_owned()),
            PreparedOutput::Forgotten(forgotten) => Either4::C(forgotten),
            PreparedOutput::List(entries) => {
                Either4::D(entries.into_iter().map(Into::into).collect())
            }
        })
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

pub struct ReplicationStatusTask {
    state: Option<DatabaseTaskState>,
}

impl Task for ReplicationStatusTask {
    type Output = zova::ReplicationStatus;
    type JsValue = NativeReplicationStatus;

    fn compute(&mut self) -> Result<Self::Output> {
        let database = &self.state.as_ref().expect("task state").database;
        database.replication_status().map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(output.into())
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

pub struct CommitTokenTask {
    state: Option<DatabaseTaskState>,
}

impl Task for CommitTokenTask {
    type Output = zova::CommitToken;
    type JsValue = Uint8Array;

    fn compute(&mut self) -> Result<Self::Output> {
        let database = &self.state.as_ref().expect("task state").database;
        database.commit_token().map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(Uint8Array::new(output.to_bytes().to_vec()))
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

pub struct HistoryPositionTask {
    state: Option<DatabaseTaskState>,
}

impl Task for HistoryPositionTask {
    type Output = zova::ReplicationPosition;
    type JsValue = NativeReplicationPosition;

    fn compute(&mut self) -> Result<Self::Output> {
        let database = &self.state.as_ref().expect("task state").database;
        database.history_position().map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(output.into())
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

pub struct ExportBootstrapTask {
    state: Option<DatabaseTaskState>,
    dest_dir: String,
    standby_name: Option<String>,
}

impl Task for ExportBootstrapTask {
    type Output = zova::ReplicationPosition;
    type JsValue = NativeReplicationPosition;

    fn compute(&mut self) -> Result<Self::Output> {
        let database = &self.state.as_ref().expect("task state").database;
        database
            .export_bootstrap(&self.dest_dir, self.standby_name.as_deref())
            .map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(output.into())
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

pub struct AcknowledgeTask {
    state: Option<DatabaseTaskState>,
    standby_name: String,
    received: zova::ReplicationPosition,
    applied: zova::ReplicationPosition,
}

impl Task for AcknowledgeTask {
    type Output = ();
    type JsValue = ();

    fn compute(&mut self) -> Result<Self::Output> {
        let database = &self.state.as_ref().expect("task state").database;
        database
            .acknowledge(&self.standby_name, &self.received, &self.applied)
            .map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(output)
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

pub struct ForgetStandbyTask {
    state: Option<DatabaseTaskState>,
    standby_name: String,
}

impl Task for ForgetStandbyTask {
    type Output = ();
    type JsValue = ();

    fn compute(&mut self) -> Result<Self::Output> {
        let database = &self.state.as_ref().expect("task state").database;
        database
            .forget_standby(&self.standby_name)
            .map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(output)
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

pub struct ReadEnvelopeTask {
    state: Option<DatabaseTaskState>,
    history_id: String,
    k: u64,
}

impl Task for ReadEnvelopeTask {
    type Output = Vec<u8>;
    type JsValue = Uint8Array;

    fn compute(&mut self) -> Result<Self::Output> {
        let database = &self.state.as_ref().expect("task state").database;
        database
            .read_envelope(&self.history_id, self.k)
            .map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(Uint8Array::new(output))
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

pub struct ReclaimTask {
    state: Option<DatabaseTaskState>,
    options: zova::ReclaimOptions,
}

impl Task for ReclaimTask {
    type Output = Vec<zova::ReclaimedMember>;
    type JsValue = Vec<NativeReclaimedMember>;

    fn compute(&mut self) -> Result<Self::Output> {
        self.state
            .as_ref()
            .expect("task state")
            .database
            .reclaim_space(self.options)
            .map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(output
            .into_iter()
            .map(NativeReclaimedMember::from)
            .collect())
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

pub struct CheckpointTask {
    state: Option<DatabaseTaskState>,
    mode: zova::CheckpointMode,
}

impl Task for CheckpointTask {
    type Output = Vec<zova::CheckpointedMember>;
    type JsValue = Vec<NativeCheckpointedMember>;

    fn compute(&mut self) -> Result<Self::Output> {
        self.state
            .as_ref()
            .expect("task state")
            .database
            .checkpoint(self.mode)
            .map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(output
            .into_iter()
            .map(NativeCheckpointedMember::from)
            .collect())
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

enum FileTaskKind {
    Backup,
    Compact,
}

pub struct FileTask {
    state: Option<DatabaseTaskState>,
    destination: String,
    verify: bool,
    store_files: bool,
    kind: FileTaskKind,
    progress: TaskProgress,
}

impl Task for FileTask {
    type Output = ();
    type JsValue = ();

    fn compute(&mut self) -> Result<Self::Output> {
        let database = &self.state.as_ref().expect("task state").database;
        let progress = &self.progress;
        let result = match (&self.kind, progress.is_active()) {
            (FileTaskKind::Backup, false) => database.backup_to(
                &self.destination,
                zova::BackupOptions {
                    verify: self.verify,
                    store_files: self.store_files,
                },
            ),
            (FileTaskKind::Backup, true) => database.backup_to_with_progress(
                &self.destination,
                zova::BackupOptions {
                    verify: self.verify,
                    store_files: self.store_files,
                },
                |event| progress.report(event),
            ),
            (FileTaskKind::Compact, false) => database.compact_to(
                &self.destination,
                zova::CompactOptions {
                    verify: self.verify,
                    store_files: self.store_files,
                },
            ),
            (FileTaskKind::Compact, true) => database.compact_to_with_progress(
                &self.destination,
                zova::CompactOptions {
                    verify: self.verify,
                    store_files: self.store_files,
                },
                |event| progress.report(event),
            ),
        };
        progress.finish();
        result.map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, _: Self::Output) -> Result<Self::JsValue> {
        Ok(())
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

enum ObjectTaskKind {
    Put(Vec<u8>),
    Get(zova::ObjectId),
}

pub struct ObjectTask {
    state: Option<DatabaseTaskState>,
    kind: ObjectTaskKind,
}

enum OwnedVectorValues {
    F32(Vec<f32>),
    F16(Vec<u16>),
    I8(Vec<i8>),
}

impl OwnedVectorValues {
    fn from_native(values: Either3<Float32Array, Uint16Array, Int8Array>) -> Self {
        match values {
            Either3::A(values) => Self::F32(values.to_vec()),
            Either3::B(values) => Self::F16(values.to_vec()),
            Either3::C(values) => Self::I8(values.to_vec()),
        }
    }

    fn borrowed(&self) -> zova::VectorValues<'_> {
        match self {
            Self::F32(values) => zova::VectorValues::F32(values),
            Self::F16(values) => zova::VectorValues::F16(values),
            Self::I8(values) => zova::VectorValues::I8(values),
        }
    }
}

struct OwnedVectorInput {
    id: String,
    values: OwnedVectorValues,
}

pub struct VectorPutTask {
    state: Option<DatabaseTaskState>,
    collection_name: String,
    vectors: Vec<OwnedVectorInput>,
}

impl Task for VectorPutTask {
    type Output = ();
    type JsValue = ();

    fn compute(&mut self) -> Result<Self::Output> {
        let vectors = self
            .vectors
            .iter()
            .map(|vector| zova::VectorInput {
                id: &vector.id,
                values: vector.values.borrowed(),
            })
            .collect::<Vec<_>>();
        self.state
            .as_ref()
            .expect("task state")
            .database
            .put_vectors(&self.collection_name, &vectors)
            .map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, _: Self::Output) -> Result<Self::JsValue> {
        Ok(())
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

pub struct VectorSearchTask {
    state: Option<DatabaseTaskState>,
    collection_name: String,
    query: OwnedVectorValues,
    candidate_ids: Option<Vec<String>>,
    max_distance: Option<f64>,
    limit: usize,
}

impl Task for VectorSearchTask {
    type Output = Vec<zova::VectorSearchResult>;
    type JsValue = Vec<NativeVectorSearchResult>;

    fn compute(&mut self) -> Result<Self::Output> {
        let candidates = self
            .candidate_ids
            .as_ref()
            .map(|items| items.iter().map(String::as_str).collect::<Vec<_>>());
        let database = &self.state.as_ref().expect("task state").database;
        match (candidates.as_deref(), self.max_distance) {
            (None, None) => {
                database.search_vectors(&self.collection_name, self.query.borrowed(), self.limit)
            }
            (Some(candidates), None) => database.search_vectors_in(
                &self.collection_name,
                self.query.borrowed(),
                candidates,
                self.limit,
            ),
            (None, Some(distance)) => database.search_vectors_within(
                &self.collection_name,
                self.query.borrowed(),
                distance,
                self.limit,
            ),
            (Some(candidates), Some(distance)) => database.search_vectors_in_within(
                &self.collection_name,
                self.query.borrowed(),
                candidates,
                distance,
                self.limit,
            ),
        }
        .map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(native_search_results(output))
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

struct OwnedGraphNodeInput {
    graph_name: String,
    node_id: String,
    kind: String,
    target_type: zova::GraphTargetType,
    target_namespace: Option<String>,
    target_ref: Option<String>,
}

struct OwnedGraphEdgeInput {
    graph_name: String,
    from_node_id: String,
    edge_type: String,
    to_node_id: String,
}

enum GraphBatchKind {
    Nodes(Vec<OwnedGraphNodeInput>),
    Edges(Vec<OwnedGraphEdgeInput>),
}

pub struct GraphBatchTask {
    state: Option<DatabaseTaskState>,
    kind: GraphBatchKind,
}

impl Task for GraphBatchTask {
    type Output = ();
    type JsValue = ();

    fn compute(&mut self) -> Result<Self::Output> {
        let database = &self.state.as_ref().expect("task state").database;
        match &self.kind {
            GraphBatchKind::Nodes(inputs) => {
                let inputs = inputs
                    .iter()
                    .map(|input| zova::GraphNodeInput {
                        graph_name: &input.graph_name,
                        node_id: &input.node_id,
                        kind: &input.kind,
                        target_type: input.target_type,
                        target_namespace: input.target_namespace.as_deref(),
                        target_ref: input.target_ref.as_deref(),
                    })
                    .collect::<Vec<_>>();
                database.put_graph_nodes(&inputs)
            }
            GraphBatchKind::Edges(inputs) => {
                let inputs = inputs
                    .iter()
                    .map(|input| zova::GraphEdgeInput {
                        graph_name: &input.graph_name,
                        from_node_id: &input.from_node_id,
                        edge_type: &input.edge_type,
                        to_node_id: &input.to_node_id,
                    })
                    .collect::<Vec<_>>();
                database.put_graph_edges(&inputs)
            }
        }
        .map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, _: Self::Output) -> Result<Self::JsValue> {
        Ok(())
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

pub struct GraphWalkTask {
    state: Option<DatabaseTaskState>,
    options: NativeGraphWalkOptions,
}

impl Task for GraphWalkTask {
    type Output = Vec<zova::GraphWalkItem>;
    type JsValue = Vec<NativeGraphWalkItem>;

    fn compute(&mut self) -> Result<Self::Output> {
        self.state
            .as_ref()
            .expect("task state")
            .database
            .graph_walk(zova::GraphWalkOptions {
                graph_name: &self.options.graph_name,
                start_node_id: &self.options.start_node_id,
                edge_type: self.options.edge_type.as_deref(),
                max_depth: self.options.max_depth,
                limit: self.options.limit as usize,
            })
            .map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(output
            .into_iter()
            .map(|item| NativeGraphWalkItem {
                node_id: item.node_id,
                kind: item.kind,
                depth: item.depth,
                predecessor_node_id: item.predecessor_node_id,
                edge_type: item.edge_type,
            })
            .collect())
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

impl Task for ObjectTask {
    type Output = Vec<u8>;
    type JsValue = Uint8Array;

    fn compute(&mut self) -> Result<Self::Output> {
        let database = &self.state.as_ref().expect("task state").database;
        match &self.kind {
            ObjectTaskKind::Put(bytes) => database
                .put_object(bytes)
                .map(|id| id.into_bytes().to_vec())
                .map_err(zova_error),
            ObjectTaskKind::Get(id) => database.get_object(*id).map_err(zova_error),
        }
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(Uint8Array::new(output))
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

enum KvTaskKind {
    Get(Vec<u8>, Vec<u8>),
    GetMany(Vec<u8>, Vec<Vec<u8>>),
    Put(Vec<u8>, Vec<u8>, Vec<u8>),
    PutMany(Vec<u8>, Vec<(Vec<u8>, Vec<u8>)>),
    Delete(Vec<u8>, Vec<u8>),
    DeleteMany(Vec<u8>, Vec<Vec<u8>>),
    Count(Vec<u8>),
    ClearNamespace(Vec<u8>),
    Scan(Vec<u8>, OwnedKvScanOptions),
    PutIfAbsent(Vec<u8>, Vec<u8>, Vec<u8>),
    CompareAndPut(Vec<u8>, Vec<u8>, Vec<u8>, Vec<u8>),
    CompareAndDelete(Vec<u8>, Vec<u8>, Vec<u8>),
}

pub enum KvTaskOutput {
    Void,
    Get(Option<Vec<u8>>),
    Many(Vec<Option<Vec<u8>>>),
    Count(u64),
    Scan(zova::KvScanPage),
    Applied(bool),
}

pub struct KvTask {
    state: Option<DatabaseTaskState>,
    kind: KvTaskKind,
}

impl Task for KvTask {
    type Output = KvTaskOutput;
    type JsValue = KvTaskValue;

    fn compute(&mut self) -> Result<Self::Output> {
        let database = &self.state.as_ref().expect("task state").database;
        match &self.kind {
            KvTaskKind::Get(namespace, key) => database
                .kv_get(namespace, key)
                .map(KvTaskOutput::Get)
                .map_err(zova_error),
            KvTaskKind::GetMany(namespace, keys) => {
                let key_refs: Vec<&[u8]> = keys.iter().map(|key| key.as_slice()).collect();
                database
                    .kv_get_many(namespace, &key_refs)
                    .map(KvTaskOutput::Many)
                    .map_err(zova_error)
            }
            KvTaskKind::Put(namespace, key, value) => database
                .kv_put(namespace, key, value)
                .map(|()| KvTaskOutput::Void)
                .map_err(zova_error),
            KvTaskKind::PutMany(namespace, entries) => {
                let entries = entries
                    .iter()
                    .map(|(key, value)| zova::KvEntry {
                        key: key.as_slice(),
                        value: value.as_slice(),
                    })
                    .collect::<Vec<_>>();
                database
                    .kv_put_many(namespace, &entries)
                    .map(|()| KvTaskOutput::Void)
                    .map_err(zova_error)
            }
            KvTaskKind::Delete(namespace, key) => database
                .kv_delete(namespace, key)
                .map(|()| KvTaskOutput::Void)
                .map_err(zova_error),
            KvTaskKind::DeleteMany(namespace, keys) => {
                let key_refs: Vec<&[u8]> = keys.iter().map(|key| key.as_slice()).collect();
                database
                    .kv_delete_many(namespace, &key_refs)
                    .map(|()| KvTaskOutput::Void)
                    .map_err(zova_error)
            }
            KvTaskKind::Count(namespace) => database
                .kv_count(namespace)
                .map(KvTaskOutput::Count)
                .map_err(zova_error),
            KvTaskKind::ClearNamespace(namespace) => database
                .kv_clear_namespace(namespace)
                .map(|()| KvTaskOutput::Void)
                .map_err(zova_error),
            KvTaskKind::Scan(namespace, options) => options
                .scan(database, namespace)
                .map(KvTaskOutput::Scan)
                .map_err(zova_error),
            KvTaskKind::PutIfAbsent(namespace, key, value) => database
                .kv_put_if_absent(namespace, key, value)
                .map(KvTaskOutput::Applied)
                .map_err(zova_error),
            KvTaskKind::CompareAndPut(namespace, key, expected, value) => database
                .kv_compare_and_put(namespace, key, expected, value)
                .map(KvTaskOutput::Applied)
                .map_err(zova_error),
            KvTaskKind::CompareAndDelete(namespace, key, expected) => database
                .kv_compare_and_delete(namespace, key, expected)
                .map(KvTaskOutput::Applied)
                .map_err(zova_error),
        }
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(match output {
            KvTaskOutput::Void => KvTaskValue {
                kind: "void".into(),
                value: None,
                values: None,
                count: None,
                page: None,
                applied: None,
            },
            KvTaskOutput::Get(value) => KvTaskValue {
                kind: "get".into(),
                value: value.map(|value| Uint8Array::new(value)),
                values: None,
                count: None,
                page: None,
                applied: None,
            },
            KvTaskOutput::Many(values) => KvTaskValue {
                kind: "many".into(),
                value: None,
                values: Some(
                    values
                        .into_iter()
                        .map(|value| value.map(|value| Uint8Array::new(value)))
                        .collect(),
                ),
                count: None,
                page: None,
                applied: None,
            },
            KvTaskOutput::Count(count) => KvTaskValue {
                kind: "count".into(),
                value: None,
                values: None,
                count: Some(BigInt::from(count)),
                page: None,
                applied: None,
            },
            KvTaskOutput::Scan(page) => KvTaskValue {
                kind: "scan".into(),
                value: None,
                values: None,
                count: None,
                page: Some(native_kv_scan_page(page)),
                applied: None,
            },
            KvTaskOutput::Applied(applied) => KvTaskValue {
                kind: "applied".into(),
                value: None,
                values: None,
                count: None,
                page: None,
                applied: Some(applied),
            },
        })
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

#[napi(object)]
pub struct KvTaskValue {
    pub kind: String,
    pub value: Option<Uint8Array>,
    pub values: Option<Vec<Option<Uint8Array>>>,
    pub count: Option<BigInt>,
    pub page: Option<NativeKvScanPage>,
    pub applied: Option<bool>,
}

#[cfg_attr(test, allow(dead_code))]
pub struct ProbeFormatTask {
    path: String,
}

impl Task for ProbeFormatTask {
    type Output = zova::FormatInfo;
    type JsValue = NativeFormatInfo;

    fn compute(&mut self) -> Result<Self::Output> {
        zova::probe_format(&self.path).map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(NativeFormatInfo {
            format_version: output.format_version,
            compatibility: output.compatibility.name().to_owned(),
        })
    }
}

#[cfg_attr(test, allow(dead_code))]
pub struct MigrateTask {
    source: String,
    destination: String,
    options: Result<zova::MigrateOptions>,
    extensions: Result<ExtensionSelection>,
    progress: TaskProgress,
}

impl Task for MigrateTask {
    type Output = ();
    type JsValue = ();

    fn compute(&mut self) -> Result<Self::Output> {
        let progress = &self.progress;
        let options = match std::mem::replace(
            &mut self.options,
            Err(napi::Error::from_reason("migration already ran")),
        ) {
            Ok(options) => options,
            Err(error) => {
                progress.finish();
                return Err(error);
            }
        };
        let extensions = match std::mem::replace(
            &mut self.extensions,
            Err(napi::Error::from_reason("migration already ran")),
        ) {
            Ok(extensions) => extensions,
            Err(error) => {
                progress.finish();
                return Err(error);
            }
        };
        let result = if progress.is_active() {
            zova::migrate_database_with_plugins_and_progress(
                &self.source,
                &self.destination,
                options,
                &extensions.options,
                &extensions.plugins,
                |event| progress.report(event),
            )
        } else {
            zova::migrate_database_with_plugins(
                &self.source,
                &self.destination,
                options,
                &extensions.options,
                &extensions.plugins,
            )
        };
        progress.finish();
        result.map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, _: Self::Output) -> Result<Self::JsValue> {
        Ok(())
    }
}

#[napi(ts_return_type = "Promise<NativeFormatInfo>")]
#[cfg_attr(test, allow(dead_code))]
pub fn async_probe_format(path: String) -> AsyncTask<ProbeFormatTask> {
    AsyncTask::new(ProbeFormatTask { path })
}

#[napi(ts_return_type = "Promise<void>")]
#[cfg_attr(test, allow(dead_code))]
pub fn async_migrate_database(
    source: String,
    destination: String,
    verify: Option<bool>,
    extensions: Option<NativeExtensionOptions>,
    #[napi(ts_arg_type = "(progress: NativeProgress | null) => void")] progress: Option<
        ProgressFunction,
    >,
    cancel: Option<&NativeCancelToken>,
    commit_protocol: Option<String>,
) -> AsyncTask<MigrateTask> {
    AsyncTask::new(MigrateTask {
        source,
        destination,
        options: migrate_options(verify, commit_protocol),
        extensions: NativeExtensionOptions::selection(extensions),
        progress: TaskProgress::new(progress, cancel),
    })
}

#[napi(ts_return_type = "Promise<void>")]
#[cfg_attr(test, allow(dead_code))]
pub fn async_restore_backup(
    source: String,
    destination: String,
    verify: Option<bool>,
    store_files: Option<bool>,
) -> AsyncTask<RestoreTask> {
    AsyncTask::new(RestoreTask {
        source,
        destination,
        verify: verify.unwrap_or(true),
        store_files: store_files.unwrap_or(false),
    })
}

#[napi(ts_return_type = "Promise<NativeDatabase>")]
#[cfg_attr(test, allow(dead_code))]
pub fn async_restore_backup_to_memory(
    source: String,
    verify: Option<bool>,
) -> AsyncTask<RestoreToMemoryTask> {
    AsyncTask::new(RestoreToMemoryTask {
        source,
        verify: verify.unwrap_or(true),
    })
}

#[napi]
impl NativeDatabase {
    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_exec(&self, sql: String) -> Result<AsyncTask<ExecTask>> {
        Ok(AsyncTask::new(ExecTask {
            state: Some(DatabaseTaskState::new(self)?),
            sql,
        }))
    }

    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_backup_to(
        &self,
        destination: String,
        verify: Option<bool>,
        #[napi(ts_arg_type = "(progress: NativeProgress | null) => void")] progress: Option<
            ProgressFunction,
        >,
        cancel: Option<&NativeCancelToken>,
        store_files: Option<bool>,
    ) -> Result<AsyncTask<FileTask>> {
        Ok(AsyncTask::new(FileTask {
            state: Some(DatabaseTaskState::new(self)?),
            destination,
            verify: verify.unwrap_or(true),
            store_files: store_files.unwrap_or(false),
            kind: FileTaskKind::Backup,
            progress: TaskProgress::new(progress, cancel),
        }))
    }

    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_compact_to(
        &self,
        destination: String,
        verify: Option<bool>,
        #[napi(ts_arg_type = "(progress: NativeProgress | null) => void")] progress: Option<
            ProgressFunction,
        >,
        cancel: Option<&NativeCancelToken>,
        store_files: Option<bool>,
    ) -> Result<AsyncTask<FileTask>> {
        Ok(AsyncTask::new(FileTask {
            state: Some(DatabaseTaskState::new(self)?),
            destination,
            verify: verify.unwrap_or(true),
            store_files: store_files.unwrap_or(false),
            kind: FileTaskKind::Compact,
            progress: TaskProgress::new(progress, cancel),
        }))
    }

    #[napi(ts_return_type = "Promise<Array<NativeReclaimedMember>>")]
    pub fn async_reclaim_space(
        &self,
        max_pages: Option<f64>,
        step_pages: Option<u32>,
    ) -> Result<AsyncTask<ReclaimTask>> {
        Ok(AsyncTask::new(ReclaimTask {
            options: reclaim_options(max_pages, step_pages)?,
            state: Some(DatabaseTaskState::new(self)?),
        }))
    }

    #[napi(ts_return_type = "Promise<boolean>")]
    pub fn async_is_read_only(&self) -> Result<AsyncTask<IsReadOnlyTask>> {
        Ok(AsyncTask::new(IsReadOnlyTask {
            state: Some(DatabaseTaskState::new(self)?),
        }))
    }

    #[napi(ts_return_type = "Promise<\"cwal\" | \"plain_wal\">")]
    pub fn async_commit_protocol(&self) -> Result<AsyncTask<CommitProtocolTask>> {
        Ok(AsyncTask::new(CommitProtocolTask {
            protocol: None,
            state: Some(DatabaseTaskState::new(self)?),
        }))
    }

    /// Resolves to the protocol now in effect.
    #[napi(ts_return_type = "Promise<\"cwal\" | \"plain_wal\">")]
    pub fn async_set_commit_protocol(
        &self,
        protocol: String,
    ) -> Result<AsyncTask<CommitProtocolTask>> {
        Ok(AsyncTask::new(CommitProtocolTask {
            protocol: Some(parse_commit_protocol(&protocol)?),
            state: Some(DatabaseTaskState::new(self)?),
        }))
    }

    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_enable_replication(
        &self,
        options: Option<crate::replication::NativeReplicationOptions>,
    ) -> Result<AsyncTask<ReplicationTask>> {
        Ok(AsyncTask::new(ReplicationTask {
            op: ReplicationOp::Enable(crate::replication::replication_options(options)?),
            state: Some(DatabaseTaskState::new(self)?),
        }))
    }

    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_disable_replication(&self) -> Result<AsyncTask<ReplicationTask>> {
        Ok(AsyncTask::new(ReplicationTask {
            op: ReplicationOp::Disable,
            state: Some(DatabaseTaskState::new(self)?),
        }))
    }

    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_set_replication_options(
        &self,
        options: Option<NativeReplicationOptions>,
    ) -> Result<AsyncTask<ReplicationTask>> {
        Ok(AsyncTask::new(ReplicationTask {
            op: ReplicationOp::SetOptions(crate::replication::replication_options(options)?),
            state: Some(DatabaseTaskState::new(self)?),
        }))
    }

    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_remint_history(&self) -> Result<AsyncTask<ReplicationTask>> {
        Ok(AsyncTask::new(ReplicationTask {
            op: ReplicationOp::Remint,
            state: Some(DatabaseTaskState::new(self)?),
        }))
    }

    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_track_table(
        &self,
        table: String,
        budgets: NativeTrackingBudgets,
    ) -> Result<AsyncTask<TrackingTask<(), ()>>> {
        let budgets = crate::tracking::budgets(budgets)?;
        TrackingTask::new(self, move |db| db.track_table(&table, budgets), unit)
    }

    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_untrack_table(&self, table: String) -> Result<AsyncTask<TrackingTask<(), ()>>> {
        TrackingTask::new(self, move |db| db.untrack_table(&table), unit)
    }

    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_set_tracking_budgets(
        &self,
        table: String,
        budgets: NativeTrackingBudgets,
    ) -> Result<AsyncTask<TrackingTask<(), ()>>> {
        let budgets = crate::tracking::budgets(budgets)?;
        TrackingTask::new(
            self,
            move |db| db.set_tracking_budgets(&table, budgets),
            unit,
        )
    }

    #[napi(ts_return_type = "Promise<number>")]
    pub fn async_register_tracking_consumer(
        &self,
        table: String,
        consumer: String,
        options: Option<NativeTrackingConsumerOptions>,
    ) -> Result<AsyncTask<TrackingTask<i64, f64>>> {
        let options = crate::tracking::consumer_options(options)?;
        TrackingTask::new(
            self,
            move |db| db.register_tracking_consumer(&table, &consumer, options),
            |revision| Ok(revision as f64),
        )
    }

    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_unregister_tracking_consumer(
        &self,
        table: String,
        consumer: String,
    ) -> Result<AsyncTask<TrackingTask<(), ()>>> {
        TrackingTask::new(
            self,
            move |db| db.unregister_tracking_consumer(&table, &consumer),
            unit,
        )
    }

    #[napi(
        ts_return_type = "Promise<\"key_budget\" | \"byte_budget\" | \"lag_limit\" | \"lease\" | `unknown(${number})` | null>"
    )]
    pub fn async_tracking_consumer_expiry(
        &self,
        table: String,
        consumer: String,
    ) -> Result<AsyncTask<TrackingTask<Option<zova::TrackingExpiry>, Option<String>>>> {
        TrackingTask::new(
            self,
            move |db| db.tracking_consumer_expiry(&table, &consumer),
            |expiry| Ok(crate::tracking::expiry_name(expiry)),
        )
    }

    #[napi(ts_return_type = "Promise<NativeTrackingPage>")]
    pub fn async_read_tracking_page(
        &self,
        table: String,
        consumer: String,
        cursor: Option<Uint8Array>,
        options: Option<NativeTrackingReadOptions>,
    ) -> Result<AsyncTask<TrackingTask<zova::TrackingPage, NativeTrackingPage>>> {
        let cursor = cursor.map(|c| c.to_vec());
        let options = crate::tracking::read_options(options);
        TrackingTask::new(
            self,
            move |db| db.read_tracking_page(&table, &consumer, cursor.as_deref(), options),
            NativeTrackingPage::try_from,
        )
    }

    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_acknowledge_tracking(
        &self,
        table: String,
        consumer: String,
        revision: f64,
    ) -> Result<AsyncTask<TrackingTask<(), ()>>> {
        let revision = crate::tracking::revision(revision)?;
        TrackingTask::new(
            self,
            move |db| db.acknowledge_tracking(&table, &consumer, revision),
            unit,
        )
    }

    #[napi(ts_return_type = "Promise<boolean>")]
    pub fn async_maintain_tracking(
        &self,
        table: String,
    ) -> Result<AsyncTask<TrackingTask<bool, bool>>> {
        TrackingTask::new(
            self,
            move |db| db.maintain_tracking(&table),
            |more| Ok(more),
        )
    }

    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_reset_tracking(&self, table: String) -> Result<AsyncTask<TrackingTask<(), ()>>> {
        TrackingTask::new(self, move |db| db.reset_tracking(&table), unit)
    }

    #[napi(ts_return_type = "Promise<NativeTrackingStatus>")]
    pub fn async_tracking_status(
        &self,
        table: String,
        physical_pages: Option<bool>,
    ) -> Result<AsyncTask<TrackingTask<zova::TrackingStatus, NativeTrackingStatus>>> {
        let physical_pages = physical_pages.unwrap_or(false);
        TrackingTask::new(
            self,
            move |db| db.tracking_status(&table, physical_pages),
            |status| Ok(status.into()),
        )
    }

    #[napi(ts_return_type = "Promise<NativeReplicationStatus>")]
    pub fn async_replication_status(&self) -> Result<AsyncTask<ReplicationStatusTask>> {
        Ok(AsyncTask::new(ReplicationStatusTask {
            state: Some(DatabaseTaskState::new(self)?),
        }))
    }

    #[napi(ts_return_type = "Promise<Uint8Array>")]
    pub fn async_commit_token(&self) -> Result<AsyncTask<CommitTokenTask>> {
        Ok(AsyncTask::new(CommitTokenTask {
            state: Some(DatabaseTaskState::new(self)?),
        }))
    }

    #[napi(ts_return_type = "Promise<NativePreparedResolution>")]
    pub fn async_resolve_prepared(
        &self,
        xid: Uint8Array,
        decision: String,
    ) -> Result<AsyncTask<PreparedTask>> {
        Ok(AsyncTask::new(PreparedTask {
            xid: crate::prepared::xid(&xid)?,
            op: PreparedOp::Resolve(crate::prepared::decision(&decision)?),
            state: Some(DatabaseTaskState::new(self)?),
        }))
    }

    #[napi(ts_return_type = "Promise<string>")]
    pub fn async_prepared_outcome(&self, xid: Uint8Array) -> Result<AsyncTask<PreparedTask>> {
        Ok(AsyncTask::new(PreparedTask {
            xid: crate::prepared::xid(&xid)?,
            op: PreparedOp::Outcome,
            state: Some(DatabaseTaskState::new(self)?),
        }))
    }

    #[napi(ts_return_type = "Promise<boolean>")]
    pub fn async_forget_prepared(&self, xid: Uint8Array) -> Result<AsyncTask<PreparedTask>> {
        Ok(AsyncTask::new(PreparedTask {
            xid: crate::prepared::xid(&xid)?,
            op: PreparedOp::Forget,
            state: Some(DatabaseTaskState::new(self)?),
        }))
    }

    #[napi(ts_return_type = "Promise<Array<NativePreparedTransaction>>")]
    pub fn async_prepared_transactions(&self) -> Result<AsyncTask<PreparedTask>> {
        Ok(AsyncTask::new(PreparedTask {
            xid: [0; 16],
            op: PreparedOp::List,
            state: Some(DatabaseTaskState::new(self)?),
        }))
    }

    #[napi(ts_return_type = "Promise<NativeReplicationPosition>")]
    pub fn async_history_position(&self) -> Result<AsyncTask<HistoryPositionTask>> {
        Ok(AsyncTask::new(HistoryPositionTask {
            state: Some(DatabaseTaskState::new(self)?),
        }))
    }

    #[napi(ts_return_type = "Promise<Uint8Array>")]
    pub fn async_read_envelope(
        &self,
        history_id: String,
        k: f64,
    ) -> Result<AsyncTask<ReadEnvelopeTask>> {
        Ok(AsyncTask::new(ReadEnvelopeTask {
            k: crate::replication::envelope_k(k)?,
            history_id,
            state: Some(DatabaseTaskState::new(self)?),
        }))
    }

    #[napi(ts_return_type = "Promise<NativeReplicationPosition>")]
    pub fn async_export_bootstrap(
        &self,
        dest_dir: String,
        standby_name: Option<String>,
    ) -> Result<AsyncTask<ExportBootstrapTask>> {
        Ok(AsyncTask::new(ExportBootstrapTask {
            dest_dir,
            standby_name,
            state: Some(DatabaseTaskState::new(self)?),
        }))
    }

    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_acknowledge(
        &self,
        standby_name: String,
        received: NativeReplicationPosition,
        applied: NativeReplicationPosition,
    ) -> Result<AsyncTask<AcknowledgeTask>> {
        Ok(AsyncTask::new(AcknowledgeTask {
            standby_name,
            received: received.try_into()?,
            applied: applied.try_into()?,
            state: Some(DatabaseTaskState::new(self)?),
        }))
    }

    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_forget_standby(
        &self,
        standby_name: String,
    ) -> Result<AsyncTask<ForgetStandbyTask>> {
        Ok(AsyncTask::new(ForgetStandbyTask {
            standby_name,
            state: Some(DatabaseTaskState::new(self)?),
        }))
    }

    #[napi(ts_return_type = "Promise<Array<NativeCheckpointedMember>>")]
    pub fn async_checkpoint(&self, mode: Option<String>) -> Result<AsyncTask<CheckpointTask>> {
        Ok(AsyncTask::new(CheckpointTask {
            mode: parse_checkpoint_mode(mode.as_deref())?,
            state: Some(DatabaseTaskState::new(self)?),
        }))
    }

    #[napi(ts_return_type = "Promise<Uint8Array>")]
    pub fn async_put_object(&self, data: Uint8Array) -> Result<AsyncTask<ObjectTask>> {
        Ok(AsyncTask::new(ObjectTask {
            state: Some(DatabaseTaskState::new(self)?),
            kind: ObjectTaskKind::Put(data.to_vec()),
        }))
    }

    #[napi(ts_return_type = "Promise<Uint8Array>")]
    pub fn async_get_object(&self, id: Uint8Array) -> Result<AsyncTask<ObjectTask>> {
        let id = zova::ObjectId::try_from(id.as_ref()).map_err(zova_error)?;
        Ok(AsyncTask::new(ObjectTask {
            state: Some(DatabaseTaskState::new(self)?),
            kind: ObjectTaskKind::Get(id),
        }))
    }

    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_put_vectors(
        &self,
        collection_name: String,
        vectors: Vec<NativeVectorInput>,
    ) -> Result<AsyncTask<VectorPutTask>> {
        let vectors = vectors
            .into_iter()
            .map(|vector| OwnedVectorInput {
                id: vector.id,
                values: OwnedVectorValues::from_native(vector.values),
            })
            .collect();
        Ok(AsyncTask::new(VectorPutTask {
            state: Some(DatabaseTaskState::new(self)?),
            collection_name,
            vectors,
        }))
    }

    #[napi(ts_return_type = "Promise<Array<NativeVectorSearchResult>>")]
    pub fn async_search_vectors(
        &self,
        collection_name: String,
        query: Either3<Float32Array, Uint16Array, Int8Array>,
        candidate_ids: Option<Vec<String>>,
        max_distance: Option<f64>,
        limit: u32,
    ) -> Result<AsyncTask<VectorSearchTask>> {
        Ok(AsyncTask::new(VectorSearchTask {
            state: Some(DatabaseTaskState::new(self)?),
            collection_name,
            query: OwnedVectorValues::from_native(query),
            candidate_ids,
            max_distance,
            limit: limit as usize,
        }))
    }

    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_put_graph_nodes(
        &self,
        inputs: Vec<NativeGraphNodeInput>,
    ) -> Result<AsyncTask<GraphBatchTask>> {
        let inputs = inputs
            .into_iter()
            .map(|input| {
                Ok(OwnedGraphNodeInput {
                    graph_name: input.graph_name,
                    node_id: input.node_id,
                    kind: input.kind,
                    target_type: target_type(&input.target_type)?,
                    target_namespace: input.target_namespace,
                    target_ref: input.target_ref,
                })
            })
            .collect::<Result<Vec<_>>>()?;
        Ok(AsyncTask::new(GraphBatchTask {
            state: Some(DatabaseTaskState::new(self)?),
            kind: GraphBatchKind::Nodes(inputs),
        }))
    }

    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_put_graph_edges(
        &self,
        inputs: Vec<NativeGraphEdgeInput>,
    ) -> Result<AsyncTask<GraphBatchTask>> {
        let inputs = inputs
            .into_iter()
            .map(|input| OwnedGraphEdgeInput {
                graph_name: input.graph_name,
                from_node_id: input.from_node_id,
                edge_type: input.edge_type,
                to_node_id: input.to_node_id,
            })
            .collect();
        Ok(AsyncTask::new(GraphBatchTask {
            state: Some(DatabaseTaskState::new(self)?),
            kind: GraphBatchKind::Edges(inputs),
        }))
    }

    #[napi(ts_return_type = "Promise<Array<NativeGraphWalkItem>>")]
    pub fn async_graph_walk(
        &self,
        options: NativeGraphWalkOptions,
    ) -> Result<AsyncTask<GraphWalkTask>> {
        Ok(AsyncTask::new(GraphWalkTask {
            state: Some(DatabaseTaskState::new(self)?),
            options,
        }))
    }

    #[napi(ts_return_type = "Promise<KvTaskValue>")]
    pub fn async_kv_get(
        &self,
        namespace: Uint8Array,
        key: Uint8Array,
    ) -> Result<AsyncTask<KvTask>> {
        Ok(AsyncTask::new(KvTask {
            state: Some(DatabaseTaskState::new(self)?),
            kind: KvTaskKind::Get(namespace.to_vec(), key.to_vec()),
        }))
    }

    #[napi(ts_return_type = "Promise<KvTaskValue>")]
    pub fn async_kv_get_many(
        &self,
        namespace: Uint8Array,
        keys: Vec<Uint8Array>,
    ) -> Result<AsyncTask<KvTask>> {
        Ok(AsyncTask::new(KvTask {
            state: Some(DatabaseTaskState::new(self)?),
            kind: KvTaskKind::GetMany(
                namespace.to_vec(),
                keys.into_iter().map(|key| key.to_vec()).collect(),
            ),
        }))
    }

    #[napi(ts_return_type = "Promise<KvTaskValue>")]
    pub fn async_kv_put(
        &self,
        namespace: Uint8Array,
        key: Uint8Array,
        value: Uint8Array,
    ) -> Result<AsyncTask<KvTask>> {
        Ok(AsyncTask::new(KvTask {
            state: Some(DatabaseTaskState::new(self)?),
            kind: KvTaskKind::Put(namespace.to_vec(), key.to_vec(), value.to_vec()),
        }))
    }

    #[napi(ts_return_type = "Promise<KvTaskValue>")]
    pub fn async_kv_put_many(
        &self,
        namespace: Uint8Array,
        entries: Vec<NativeKvEntry>,
    ) -> Result<AsyncTask<KvTask>> {
        Ok(AsyncTask::new(KvTask {
            state: Some(DatabaseTaskState::new(self)?),
            kind: KvTaskKind::PutMany(
                namespace.to_vec(),
                entries
                    .into_iter()
                    .map(|entry| (entry.key.to_vec(), entry.value.to_vec()))
                    .collect(),
            ),
        }))
    }

    #[napi(ts_return_type = "Promise<KvTaskValue>")]
    pub fn async_kv_delete(
        &self,
        namespace: Uint8Array,
        key: Uint8Array,
    ) -> Result<AsyncTask<KvTask>> {
        Ok(AsyncTask::new(KvTask {
            state: Some(DatabaseTaskState::new(self)?),
            kind: KvTaskKind::Delete(namespace.to_vec(), key.to_vec()),
        }))
    }

    #[napi(ts_return_type = "Promise<KvTaskValue>")]
    pub fn async_kv_delete_many(
        &self,
        namespace: Uint8Array,
        keys: Vec<Uint8Array>,
    ) -> Result<AsyncTask<KvTask>> {
        Ok(AsyncTask::new(KvTask {
            state: Some(DatabaseTaskState::new(self)?),
            kind: KvTaskKind::DeleteMany(
                namespace.to_vec(),
                keys.into_iter().map(|key| key.to_vec()).collect(),
            ),
        }))
    }

    #[napi(ts_return_type = "Promise<KvTaskValue>")]
    pub fn async_kv_count(&self, namespace: Uint8Array) -> Result<AsyncTask<KvTask>> {
        Ok(AsyncTask::new(KvTask {
            state: Some(DatabaseTaskState::new(self)?),
            kind: KvTaskKind::Count(namespace.to_vec()),
        }))
    }

    #[napi(ts_return_type = "Promise<KvTaskValue>")]
    pub fn async_kv_clear_namespace(&self, namespace: Uint8Array) -> Result<AsyncTask<KvTask>> {
        Ok(AsyncTask::new(KvTask {
            state: Some(DatabaseTaskState::new(self)?),
            kind: KvTaskKind::ClearNamespace(namespace.to_vec()),
        }))
    }

    #[napi(ts_return_type = "Promise<KvTaskValue>")]
    pub fn async_kv_scan(
        &self,
        namespace: Uint8Array,
        options: NativeKvScanOptions,
    ) -> Result<AsyncTask<KvTask>> {
        let options = OwnedKvScanOptions::new(options)?;
        Ok(AsyncTask::new(KvTask {
            state: Some(DatabaseTaskState::new(self)?),
            kind: KvTaskKind::Scan(namespace.to_vec(), options),
        }))
    }

    #[napi(ts_return_type = "Promise<KvTaskValue>")]
    pub fn async_kv_put_if_absent(
        &self,
        namespace: Uint8Array,
        key: Uint8Array,
        value: Uint8Array,
    ) -> Result<AsyncTask<KvTask>> {
        Ok(AsyncTask::new(KvTask {
            state: Some(DatabaseTaskState::new(self)?),
            kind: KvTaskKind::PutIfAbsent(namespace.to_vec(), key.to_vec(), value.to_vec()),
        }))
    }

    #[napi(ts_return_type = "Promise<KvTaskValue>")]
    pub fn async_kv_compare_and_put(
        &self,
        namespace: Uint8Array,
        key: Uint8Array,
        expected: Uint8Array,
        value: Uint8Array,
    ) -> Result<AsyncTask<KvTask>> {
        Ok(AsyncTask::new(KvTask {
            state: Some(DatabaseTaskState::new(self)?),
            kind: KvTaskKind::CompareAndPut(
                namespace.to_vec(),
                key.to_vec(),
                expected.to_vec(),
                value.to_vec(),
            ),
        }))
    }

    #[napi(ts_return_type = "Promise<KvTaskValue>")]
    pub fn async_kv_compare_and_delete(
        &self,
        namespace: Uint8Array,
        key: Uint8Array,
        expected: Uint8Array,
    ) -> Result<AsyncTask<KvTask>> {
        Ok(AsyncTask::new(KvTask {
            state: Some(DatabaseTaskState::new(self)?),
            kind: KvTaskKind::CompareAndDelete(namespace.to_vec(), key.to_vec(), expected.to_vec()),
        }))
    }

    #[napi(ts_return_type = "Promise<NativeSubscription>")]
    pub fn async_listen(&self, channel: String) -> Result<AsyncTask<ListenTask>> {
        Ok(AsyncTask::new(ListenTask {
            state: self.state.clone(),
            channel,
        }))
    }

    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_set_object_compression(
        &self,
        compression: String,
    ) -> Result<AsyncTask<SetObjectCompressionTask>> {
        let compression = crate::object::object_compression(&compression)?;
        Ok(AsyncTask::new(SetObjectCompressionTask {
            state: Some(DatabaseTaskState::new(self)?),
            compression,
        }))
    }

    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_notify(&self, channel: String, payload: String) -> Result<AsyncTask<NotifyTask>> {
        Ok(AsyncTask::new(NotifyTask {
            state: Some(DatabaseTaskState::new(self)?),
            channel,
            payload,
        }))
    }
}

pub struct ListenTask {
    state: Arc<DatabaseState>,
    channel: String,
}

impl Task for ListenTask {
    type Output = NativeSubscription;
    type JsValue = NativeSubscription;

    fn compute(&mut self) -> Result<Self::Output> {
        let database = self.state.register_child()?;
        match database.listen(&self.channel) {
            Ok(subscription) => Ok(NativeSubscription::new(subscription, self.state.clone())),
            Err(error) => {
                self.state.child_closed();
                Err(zova_error(error))
            }
        }
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(output)
    }
}

pub struct SetObjectCompressionTask {
    state: Option<DatabaseTaskState>,
    compression: zova::ObjectCompression,
}

impl Task for SetObjectCompressionTask {
    type Output = ();
    type JsValue = ();

    fn compute(&mut self) -> Result<Self::Output> {
        let database = &self.state.as_ref().expect("task state").database;
        database
            .set_object_compression(self.compression)
            .map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, _: Self::Output) -> Result<Self::JsValue> {
        Ok(())
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}

pub struct NotifyTask {
    state: Option<DatabaseTaskState>,
    channel: String,
    payload: String,
}

impl Task for NotifyTask {
    type Output = ();
    type JsValue = ();

    fn compute(&mut self) -> Result<Self::Output> {
        let database = &self.state.as_ref().expect("task state").database;
        database
            .notify(&self.channel, &self.payload)
            .map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, _: Self::Output) -> Result<Self::JsValue> {
        Ok(())
    }

    fn finally(mut self, _: Env) -> Result<()> {
        self.state.take().expect("task state").finish();
        Ok(())
    }
}
