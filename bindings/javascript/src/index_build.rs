//! Online index builds (#419): build handles, progress, violations and
//! durable status.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};

use napi::bindgen_prelude::AsyncTask;
use napi::{Env, Result, Task};
use napi_derive::napi;

use crate::database::{DatabaseState, NativeDatabase};
use crate::error::{interrupted_error, misuse_error, zova_error};
use crate::progress::NativeCancelToken;
use crate::tracking::NativeTrackingBudgets;

/// Options of 0 or unset select the defaults: `batchBudgetUs` 40000,
/// `maxDutyPercent` 50, `maxSnapshots` 8, and the default tracking budgets
/// when the build starts the table's tracking.
#[napi(object)]
#[derive(Default)]
pub struct NativeIndexBuildOptions {
    pub batch_budget_us: Option<u32>,
    pub max_duty_percent: Option<u32>,
    pub max_snapshots: Option<u32>,
    pub budgets: Option<NativeTrackingBudgets>,
}

fn options(options: Option<NativeIndexBuildOptions>) -> Result<zova::IndexBuildOptions> {
    let options = options.unwrap_or_default();
    let budgets = match options.budgets {
        Some(budgets) => crate::tracking::budgets(budgets)?,
        None => zova::TrackingBudgets::default(),
    };
    Ok(zova::IndexBuildOptions::default()
        .batch_budget_us(options.batch_budget_us.unwrap_or(0))
        .max_duty_percent(options.max_duty_percent.unwrap_or(0))
        .max_snapshots(options.max_snapshots.unwrap_or(0))
        .budgets(budgets))
}

/// The duplicate key that refused a unique build. `at` is "early", "scan"
/// or "late"; `key` holds one SQL literal per key column.
#[napi(object)]
pub struct NativeIndexBuildViolation {
    pub at: String,
    pub key: Vec<String>,
}

impl From<zova::IndexBuildViolation> for NativeIndexBuildViolation {
    fn from(violation: zova::IndexBuildViolation) -> Self {
        let at = match violation.at {
            zova::IndexViolationAt::Early => "early",
            zova::IndexViolationAt::Scan => "scan",
            zova::IndexViolationAt::Late => "late",
            _ => "unknown",
        };
        Self {
            at: at.to_owned(),
            key: violation.key,
        }
    }
}

#[napi(object)]
pub struct NativeIndexBuildProgress {
    pub phase: String,
    pub unique: bool,
    pub run_done: f64,
    pub run_total: f64,
    pub batches: f64,
    pub snapshots: f64,
    pub backlog_entries: f64,
    pub cancel_entries: f64,
}

impl From<zova::IndexBuildProgress> for NativeIndexBuildProgress {
    fn from(progress: zova::IndexBuildProgress) -> Self {
        let phase = match progress.phase {
            zova::IndexBuildPhase::Building => "building",
            zova::IndexBuildPhase::Validating => "validating",
            zova::IndexBuildPhase::Finishing => "finishing",
            zova::IndexBuildPhase::Cancelling => "cancelling",
            zova::IndexBuildPhase::Done => "done",
            _ => "unknown",
        };
        Self {
            phase: phase.to_owned(),
            unique: progress.unique,
            run_done: progress.run_done as f64,
            run_total: progress.run_total as f64,
            batches: progress.batches as f64,
            snapshots: progress.snapshots as f64,
            backlog_entries: progress.backlog_entries as f64,
            cancel_entries: progress.cancel_entries as f64,
        }
    }
}

#[napi(object)]
pub struct NativeIndexBuildStatus {
    pub name: String,
    pub table: String,
    pub target_sql: String,
    pub index_sql: Option<String>,
    pub state: String,
    pub unique: bool,
    pub batches: f64,
}

impl From<zova::IndexBuildStatus> for NativeIndexBuildStatus {
    fn from(status: zova::IndexBuildStatus) -> Self {
        let state = match status.state {
            zova::IndexBuildState::Incomplete => "incomplete",
            zova::IndexBuildState::AwaitingValidation => "awaiting_validation",
            zova::IndexBuildState::Declared => "declared",
            zova::IndexBuildState::CancelInterrupted => "cancel_interrupted",
            zova::IndexBuildState::IndexMissing => "index_missing",
            zova::IndexBuildState::IndexChanged => "index_changed",
            _ => "unknown",
        };
        Self {
            name: status.name,
            table: status.table,
            target_sql: status.target_sql,
            index_sql: status.index_sql,
            state: state.to_owned(),
            unique: status.unique,
            batches: status.batches as f64,
        }
    }
}

/// A build shared by its handle and a running `asyncRun`.
pub struct BuildCell {
    build: Mutex<Option<zova::SharedIndexBuild>>,
    /// Held by the one caller next in line for `build`. The mutex is not
    /// fair: without this, `asyncRun` would beat every waiting call to the
    /// next step.
    turn: Mutex<()>,
}

type SharedBuild = Arc<BuildCell>;

fn lock(cell: &BuildCell) -> MutexGuard<'_, Option<zova::SharedIndexBuild>> {
    let _turn = cell
        .turn
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    cell.build
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// One execution of an online index build. It counts as a live child of its
/// database, which cannot close until the build is closed. Closing releases
/// the handle only; the build's durable state stays for a later resume.
#[napi(js_name = "NativeIndexBuild")]
pub struct NativeIndexBuild {
    build: SharedBuild,
    database: Arc<DatabaseState>,
}

impl NativeIndexBuild {
    fn with<T>(&self, f: impl FnOnce(&mut zova::SharedIndexBuild) -> zova::Result<T>) -> Result<T> {
        let mut build = lock(&self.build);
        let build = build
            .as_mut()
            .ok_or_else(|| misuse_error("index build is closed"))?;
        f(build).map_err(zova_error)
    }

    fn release(&self) {
        if lock(&self.build).take().is_some() {
            self.database.child_closed();
        }
    }
}

impl Drop for NativeIndexBuild {
    fn drop(&mut self) {
        self.release();
    }
}

#[napi]
impl NativeIndexBuild {
    #[napi]
    pub fn step(&self) -> Result<bool> {
        self.with(|build| build.step())
    }

    #[napi]
    pub fn cancel(&self) -> Result<()> {
        self.with(|build| build.cancel())
    }

    #[napi]
    pub fn progress(&self) -> Result<NativeIndexBuildProgress> {
        self.with(|build| build.progress()).map(Into::into)
    }

    #[napi]
    pub fn violation(&self) -> Result<Option<NativeIndexBuildViolation>> {
        Ok(self.with(|build| build.violation())?.map(Into::into))
    }

    /// Step until done on the worker thread pool, one step per lock: a call
    /// waiting for the build or its database runs before the next step. Aborting `cancel` stops at
    /// the next step boundary with `ZOVA_INTERRUPTED`; the build stays
    /// resumable.
    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_run(&self, cancel: Option<&NativeCancelToken>) -> AsyncTask<IndexBuildRunTask> {
        AsyncTask::new(IndexBuildRunTask {
            build: self.build.clone(),
            cancelled: cancel.map(NativeCancelToken::flag),
        })
    }

    #[napi]
    pub fn close(&self) {
        self.release();
    }

    #[napi(getter)]
    pub fn closed(&self) -> bool {
        lock(&self.build).is_none()
    }
}

pub struct IndexBuildRunTask {
    build: SharedBuild,
    cancelled: Option<Arc<AtomicBool>>,
}

impl Task for IndexBuildRunTask {
    type Output = ();
    type JsValue = ();

    fn compute(&mut self) -> Result<()> {
        loop {
            if self
                .cancelled
                .as_ref()
                .is_some_and(|cancelled| cancelled.load(Ordering::SeqCst))
            {
                return Err(interrupted_error(
                    "index build run was aborted at a step boundary; the build is resumable",
                ));
            }
            let mut build = lock(&self.build);
            let build = build
                .as_mut()
                .ok_or_else(|| misuse_error("index build is closed"))?;
            if build.step().map_err(zova_error)? {
                return Ok(());
            }
        }
    }

    fn resolve(&mut self, _: Env, _: ()) -> Result<()> {
        Ok(())
    }
}

enum Open {
    Start(String),
    Resume(String),
    Cancel(String),
}

/// Start, resume or cancel a build of `database`, already registered as a
/// child of `state`; releases the registration unless a handle results. A
/// unique build refused at its start leaves its violation in `state` for
/// `takeIndexBuildRefusal`.
fn open(
    state: &Arc<DatabaseState>,
    database: &zova::SharedDatabase,
    open: &Open,
    options: zova::IndexBuildOptions,
) -> Result<Option<SharedBuild>> {
    let result = match open {
        Open::Start(sql) => {
            let mut violation = None;
            let result = database.start_index_build_reporting(sql, options, &mut violation);
            state.set_index_build_refusal(violation);
            result
        }
        Open::Resume(name) => database.resume_index_build(name, options).map(Some),
        Open::Cancel(name) => database.cancel_index_build(name, options).map(Some),
    };
    match result {
        Ok(Some(build)) => Ok(Some(Arc::new(BuildCell {
            build: Mutex::new(Some(build)),
            turn: Mutex::new(()),
        }))),
        Ok(None) => {
            state.child_closed();
            Ok(None)
        }
        Err(error) => {
            state.child_closed();
            Err(zova_error(error))
        }
    }
}

fn handle(state: &Arc<DatabaseState>, build: Option<SharedBuild>) -> Option<NativeIndexBuild> {
    build.map(|build| NativeIndexBuild {
        build,
        database: state.clone(),
    })
}

pub struct IndexBuildOpenTask {
    state: Arc<DatabaseState>,
    database: zova::SharedDatabase,
    open: Open,
    options: zova::IndexBuildOptions,
}

impl Task for IndexBuildOpenTask {
    type Output = Option<SharedBuild>;
    type JsValue = Option<NativeIndexBuild>;

    fn compute(&mut self) -> Result<Self::Output> {
        open(&self.state, &self.database, &self.open, self.options)
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(handle(&self.state, output))
    }
}

impl NativeDatabase {
    fn open_index_build(
        &self,
        which: Open,
        build_options: Option<NativeIndexBuildOptions>,
    ) -> Result<Option<NativeIndexBuild>> {
        let options = options(build_options)?;
        let database = self.state.register_child()?;
        let build = open(&self.state, &database, &which, options)?;
        Ok(handle(&self.state, build))
    }

    fn open_index_build_task(
        &self,
        which: Open,
        build_options: Option<NativeIndexBuildOptions>,
    ) -> Result<AsyncTask<IndexBuildOpenTask>> {
        let options = options(build_options)?;
        let database = self.state.register_child()?;
        Ok(AsyncTask::new(IndexBuildOpenTask {
            state: self.state.clone(),
            database,
            open: which,
            options,
        }))
    }
}

#[napi]
impl NativeDatabase {
    #[napi]
    pub fn start_index_build(
        &self,
        sql: String,
        options: Option<NativeIndexBuildOptions>,
    ) -> Result<Option<NativeIndexBuild>> {
        self.open_index_build(Open::Start(sql), options)
    }

    #[napi]
    pub fn resume_index_build(
        &self,
        name: String,
        options: Option<NativeIndexBuildOptions>,
    ) -> Result<NativeIndexBuild> {
        Ok(self
            .open_index_build(Open::Resume(name), options)?
            .expect("resume returns a build"))
    }

    #[napi]
    pub fn cancel_index_build(
        &self,
        name: String,
        options: Option<NativeIndexBuildOptions>,
    ) -> Result<NativeIndexBuild> {
        Ok(self
            .open_index_build(Open::Cancel(name), options)?
            .expect("cancel returns a build"))
    }

    /// The violation of the last start this database refused, once.
    #[napi]
    pub fn take_index_build_refusal(&self) -> Option<NativeIndexBuildViolation> {
        self.state.take_index_build_refusal().map(Into::into)
    }

    #[napi]
    pub fn index_build_status(&self, name: String) -> Result<Option<NativeIndexBuildStatus>> {
        Ok(self
            .state
            .database()?
            .index_build_status(&name)
            .map_err(zova_error)?
            .map(Into::into))
    }

    #[napi]
    pub fn index_builds(&self) -> Result<Vec<NativeIndexBuildStatus>> {
        Ok(self
            .state
            .database()?
            .index_builds()
            .map_err(zova_error)?
            .into_iter()
            .map(Into::into)
            .collect())
    }

    #[napi(ts_return_type = "Promise<NativeIndexBuild | null>")]
    pub fn async_start_index_build(
        &self,
        sql: String,
        options: Option<NativeIndexBuildOptions>,
    ) -> Result<AsyncTask<IndexBuildOpenTask>> {
        self.open_index_build_task(Open::Start(sql), options)
    }

    #[napi(ts_return_type = "Promise<NativeIndexBuild>")]
    pub fn async_resume_index_build(
        &self,
        name: String,
        options: Option<NativeIndexBuildOptions>,
    ) -> Result<AsyncTask<IndexBuildOpenTask>> {
        self.open_index_build_task(Open::Resume(name), options)
    }

    #[napi(ts_return_type = "Promise<NativeIndexBuild>")]
    pub fn async_cancel_index_build(
        &self,
        name: String,
        options: Option<NativeIndexBuildOptions>,
    ) -> Result<AsyncTask<IndexBuildOpenTask>> {
        self.open_index_build_task(Open::Cancel(name), options)
    }
}
