//! Online index builds (#419): build an index of a table of `main` in
//! bounded batches while writers keep committing. See
//! `docs/online-index.md`.
//!
//! An [`IndexBuild`] runs one execution of a build. Dropping it releases the
//! handle only: the build's durable state stays, and
//! [`Database::resume_index_build`] continues it later, from this or another
//! process. Cancelling is explicit.

use crate::database::{cstring, db_status, DatabaseInner};
use crate::error::{Error, Result};
use crate::sized::{read_element, struct_size};
use crate::tracking::TrackingBudgets;
use crate::Database;
use std::ffi::CStr;
use std::marker::PhantomData;
use std::os::raw::c_char;
use std::ptr::{self, NonNull};
use std::rc::Rc;

/// Options for a build's steps. 0 selects the default.
///
/// ```
/// let options = zova::IndexBuildOptions::default().batch_budget_us(20_000);
/// ```
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[non_exhaustive]
pub struct IndexBuildOptions {
    /// Target writer exclusion per batch, in microseconds; 0 selects 40000.
    pub batch_budget_us: u32,
    /// Most of the wall-clock time a step may hold writers out, 1 to 100;
    /// 0 selects 50.
    pub max_duty_percent: u32,
    /// Snapshots per execution; 0 selects 8.
    pub max_snapshots: u32,
    /// Budgets for the table's tracking, when the build starts it. `keys` 0
    /// selects the default budgets.
    pub budgets: TrackingBudgets,
}

impl IndexBuildOptions {
    /// Set [`Self::batch_budget_us`](#structfield.batch_budget_us).
    pub fn batch_budget_us(mut self, value: u32) -> Self {
        self.batch_budget_us = value;
        self
    }

    /// Set [`Self::max_duty_percent`](#structfield.max_duty_percent).
    pub fn max_duty_percent(mut self, value: u32) -> Self {
        self.max_duty_percent = value;
        self
    }

    /// Set [`Self::max_snapshots`](#structfield.max_snapshots).
    pub fn max_snapshots(mut self, value: u32) -> Self {
        self.max_snapshots = value;
        self
    }

    /// Set [`Self::budgets`](#structfield.budgets).
    pub fn budgets(mut self, value: TrackingBudgets) -> Self {
        self.budgets = value;
        self
    }

    pub(crate) fn to_raw(self) -> zova_sys::zova_index_build_options {
        zova_sys::zova_index_build_options {
            struct_size: struct_size::<zova_sys::zova_index_build_options>(),
            batch_budget_us: self.batch_budget_us,
            max_duty_percent: self.max_duty_percent,
            max_snapshots: self.max_snapshots,
            budgets: zova_sys::zova_tracking_budgets {
                keys: self.budgets.keys,
                bytes: self.budgets.bytes,
                retained_multiplier: self.budgets.retained_multiplier,
                reclaimable_multiplier: self.budgets.reclaimable_multiplier,
            },
        }
    }
}

/// Where a unique build found the duplicate key that refused it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum IndexViolationAt {
    /// The start's first snapshot; nothing was left.
    Early,
    /// The scan of the complete index.
    Scan,
    /// A row changed after the scan.
    Late,
    /// A code this binding does not know, from a newer native library.
    Unknown(u32),
}

/// The duplicate key that refused a unique build: one SQL literal per key
/// column.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IndexBuildViolation {
    pub at: IndexViolationAt,
    pub key: Vec<String>,
}

/// What a build's handle is doing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum IndexBuildPhase {
    /// Batches from the snapshot run and the writers' backlog.
    Building,
    /// A unique build validates the complete index.
    Validating,
    /// Declared complete; the build's state goes.
    Finishing,
    /// Entries, then the index and the build's state go.
    Cancelling,
    /// Built, or cancelled.
    Done,
    /// A code this binding does not know, from a newer native library.
    Unknown(u32),
}

impl IndexBuildPhase {
    fn from_raw(code: u32) -> Self {
        match code {
            zova_sys::ZOVA_INDEX_BUILD_BUILDING => Self::Building,
            zova_sys::ZOVA_INDEX_BUILD_VALIDATING => Self::Validating,
            zova_sys::ZOVA_INDEX_BUILD_FINISHING => Self::Finishing,
            zova_sys::ZOVA_INDEX_BUILD_CANCELLING => Self::Cancelling,
            zova_sys::ZOVA_INDEX_BUILD_DONE => Self::Done,
            _ => Self::Unknown(code),
        }
    }
}

/// In-process progress of a handle; nothing here is stored.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub struct IndexBuildProgress {
    pub phase: IndexBuildPhase,
    pub unique: bool,
    /// Entries of the current snapshot run appended so far.
    pub run_done: u64,
    /// Entries of the current snapshot run.
    pub run_total: u64,
    pub batches: u64,
    pub snapshots: u64,
    pub backlog_entries: u64,
    pub cancel_entries: u64,
}

/// A build's durable state.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum IndexBuildState {
    /// Partial coverage; resume continues.
    Incomplete,
    /// Complete coverage, uniqueness to validate; resume validates.
    AwaitingValidation,
    /// Declared complete; resume removes the build's state.
    Declared,
    /// A cancellation stopped; cancel continues it.
    CancelInterrupted,
    /// No index of the build's name; cancel removes the rest.
    IndexMissing,
    /// Not the build's index; resume and cancel refuse.
    IndexChanged,
    /// A code this binding does not know, from a newer native library.
    Unknown(u32),
}

impl IndexBuildState {
    fn from_raw(code: u32) -> Self {
        match code {
            zova_sys::ZOVA_INDEX_BUILD_INCOMPLETE => Self::Incomplete,
            zova_sys::ZOVA_INDEX_BUILD_AWAITING_VALIDATION => Self::AwaitingValidation,
            zova_sys::ZOVA_INDEX_BUILD_DECLARED => Self::Declared,
            zova_sys::ZOVA_INDEX_BUILD_CANCEL_INTERRUPTED => Self::CancelInterrupted,
            zova_sys::ZOVA_INDEX_BUILD_INDEX_MISSING => Self::IndexMissing,
            zova_sys::ZOVA_INDEX_BUILD_INDEX_CHANGED => Self::IndexChanged,
            _ => Self::Unknown(code),
        }
    }
}

/// A build's durable status: what any handle or process sees.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct IndexBuildStatus {
    pub name: String,
    pub table: String,
    /// The statement the build declares when complete.
    pub target_sql: String,
    /// The index's stored statement (its coverage while incomplete); `None`
    /// with no index.
    pub index_sql: Option<String>,
    pub state: IndexBuildState,
    pub unique: bool,
    /// Committed batches, over every execution.
    pub batches: i64,
}

type Check<'a> = &'a mut dyn FnMut(i32) -> Result<()>;

unsafe fn text(raw: *const c_char) -> Option<String> {
    if raw.is_null() {
        None
    } else {
        Some(CStr::from_ptr(raw).to_string_lossy().into_owned())
    }
}

fn empty_violation() -> zova_sys::zova_index_build_violation {
    zova_sys::zova_index_build_violation {
        at: zova_sys::ZOVA_INDEX_VIOLATION_NONE,
        reserved0: 0,
        key: ptr::null(),
        key_len: 0,
        internal: ptr::null_mut(),
    }
}

/// Copy and free a violation the ABI filled.
fn take_violation(raw: &mut zova_sys::zova_index_build_violation) -> Option<IndexBuildViolation> {
    let at = match raw.at {
        zova_sys::ZOVA_INDEX_VIOLATION_NONE => None,
        zova_sys::ZOVA_INDEX_VIOLATION_EARLY => Some(IndexViolationAt::Early),
        zova_sys::ZOVA_INDEX_VIOLATION_SCAN => Some(IndexViolationAt::Scan),
        zova_sys::ZOVA_INDEX_VIOLATION_LATE => Some(IndexViolationAt::Late),
        code => Some(IndexViolationAt::Unknown(code)),
    };
    // SAFETY: the ABI filled key_len strings, valid until freed below.
    let key = unsafe {
        if raw.key.is_null() {
            Vec::new()
        } else {
            std::slice::from_raw_parts(raw.key, raw.key_len)
                .iter()
                .map(|&literal| text(literal).unwrap_or_default())
                .collect()
        }
    };
    // SAFETY: freed once; free accepts an empty violation.
    unsafe { zova_sys::zova_index_build_violation_free(raw) };
    at.map(|at| IndexBuildViolation { at, key })
}

pub(crate) fn raw_start(
    db: *mut zova_sys::zova_database,
    sql: &str,
    options: IndexBuildOptions,
    violation: Option<&mut Option<IndexBuildViolation>>,
    check: Check<'_>,
) -> Result<Option<NonNull<zova_sys::zova_index_build>>> {
    let sql = cstring(sql, "sql")?;
    let options = options.to_raw();
    let mut build = ptr::null_mut();
    let mut raw_violation = empty_violation();
    let request = zova_sys::zova_database_start_index_build_request {
        db,
        sql: sql.as_ptr(),
        options: &options,
        out_build: &mut build,
        out_violation: if violation.is_some() {
            &mut raw_violation
        } else {
            ptr::null_mut()
        },
    };
    // SAFETY: the request and outputs outlive the synchronous call.
    let result = check(unsafe { zova_sys::zova_database_start_index_build(&request) });
    if let Some(out) = violation {
        *out = take_violation(&mut raw_violation);
    }
    result?;
    Ok(NonNull::new(build))
}

pub(crate) fn raw_open(
    db: *mut zova_sys::zova_database,
    name: &str,
    options: IndexBuildOptions,
    cancel: bool,
    check: Check<'_>,
) -> Result<NonNull<zova_sys::zova_index_build>> {
    let name = cstring(name, "index name")?;
    let options = options.to_raw();
    let mut build = ptr::null_mut();
    let request = zova_sys::zova_database_index_build_request {
        db,
        name: name.as_ptr(),
        options: &options,
        out_build: &mut build,
    };
    // SAFETY: the request and output outlive the synchronous call.
    check(unsafe {
        if cancel {
            zova_sys::zova_database_cancel_index_build(&request)
        } else {
            zova_sys::zova_database_resume_index_build(&request)
        }
    })?;
    NonNull::new(build).ok_or_else(|| Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None))
}

pub(crate) fn raw_list(
    db: *mut zova_sys::zova_database,
    name: Option<&str>,
    check: Check<'_>,
) -> Result<Vec<IndexBuildStatus>> {
    let name = name.map(|name| cstring(name, "index name")).transpose()?;
    let mut list = zova_sys::zova_index_build_list {
        builds: ptr::null(),
        len: 0,
        internal: ptr::null_mut(),
    };
    let request = zova_sys::zova_database_list_index_builds_request {
        db,
        name: name.as_ref().map_or(ptr::null(), |name| name.as_ptr()),
        out_list: &mut list,
    };
    // SAFETY: the request and output outlive the synchronous call.
    check(unsafe { zova_sys::zova_database_list_index_builds(&request) })?;
    // SAFETY: the list is valid until freed below.
    let builds = unsafe {
        if list.builds.is_null() {
            Vec::new()
        } else {
            std::slice::from_raw_parts(list.builds, list.len)
                .iter()
                .map(|&status| read_element(status))
                .map(|status| IndexBuildStatus {
                    name: text(status.name).unwrap_or_default(),
                    table: text(status.table).unwrap_or_default(),
                    target_sql: text(status.target_sql).unwrap_or_default(),
                    index_sql: text(status.index_sql),
                    state: IndexBuildState::from_raw(status.state),
                    unique: status.unique != 0,
                    batches: status.batches,
                })
                .collect()
        }
    };
    // SAFETY: the list came from the call above and is freed once.
    unsafe { zova_sys::zova_index_build_list_free(&mut list) };
    Ok(builds)
}

/// The native handle and the calls on it, shared by [`IndexBuild`] and
/// [`crate::SharedIndexBuild`]; `check` reads the database's last error.
pub(crate) struct RawIndexBuild {
    raw: Option<NonNull<zova_sys::zova_index_build>>,
}

// SAFETY: the native handle may be used from any thread; every call takes
// the database's lock, and the wrappers serialize calls on one handle.
unsafe impl Send for RawIndexBuild {}

impl RawIndexBuild {
    pub(crate) fn new(raw: NonNull<zova_sys::zova_index_build>) -> Self {
        Self { raw: Some(raw) }
    }

    fn ptr(&self) -> *mut zova_sys::zova_index_build {
        self.raw.map_or(ptr::null_mut(), NonNull::as_ptr)
    }

    pub(crate) fn step(&mut self, check: Check<'_>) -> Result<bool> {
        let mut done = 0u8;
        // SAFETY: the handle is live until destroy; done outlives the call.
        check(unsafe { zova_sys::zova_index_build_step(self.ptr(), &mut done) })?;
        Ok(done != 0)
    }

    pub(crate) fn cancel(&mut self, check: Check<'_>) -> Result<()> {
        // SAFETY: the handle is live until destroy.
        check(unsafe { zova_sys::zova_index_build_cancel(self.ptr()) })
    }

    pub(crate) fn progress(&mut self, check: Check<'_>) -> Result<IndexBuildProgress> {
        let mut raw = zova_sys::zova_index_build_progress {
            struct_size: struct_size::<zova_sys::zova_index_build_progress>(),
            ..Default::default()
        };
        // SAFETY: the handle is live until destroy; raw outlives the call.
        check(unsafe { zova_sys::zova_index_build_get_progress(self.ptr(), &mut raw) })?;
        Ok(IndexBuildProgress {
            phase: IndexBuildPhase::from_raw(raw.phase),
            unique: raw.unique != 0,
            run_done: raw.run_done,
            run_total: raw.run_total,
            batches: raw.batches,
            snapshots: raw.snapshots,
            backlog_entries: raw.backlog_entries,
            cancel_entries: raw.cancel_entries,
        })
    }

    pub(crate) fn violation(&mut self, check: Check<'_>) -> Result<Option<IndexBuildViolation>> {
        let mut raw = empty_violation();
        // SAFETY: the handle is live until destroy; raw outlives the call.
        check(unsafe { zova_sys::zova_index_build_get_violation(self.ptr(), &mut raw) })?;
        Ok(take_violation(&mut raw))
    }

    /// Release the handle; the build's durable state stays.
    pub(crate) fn destroy(&mut self) {
        if let Some(raw) = self.raw.take() {
            // SAFETY: destroyed once.
            unsafe {
                let _ = zova_sys::zova_index_build_destroy(raw.as_ptr());
            }
        }
    }
}

impl Drop for RawIndexBuild {
    fn drop(&mut self) {
        self.destroy();
    }
}

/// One execution of an online index build. It keeps the database handle
/// open until it is dropped; dropping it never cancels the build.
pub struct IndexBuild {
    // Declared first so the native handle is destroyed before the database
    // reference is released.
    raw: RawIndexBuild,
    db: *mut zova_sys::zova_database,
    _database: Rc<DatabaseInner>,
    _not_send_sync: PhantomData<Rc<()>>,
}

impl IndexBuild {
    fn new(database: &Database, raw: NonNull<zova_sys::zova_index_build>) -> Self {
        Self {
            raw: RawIndexBuild::new(raw),
            db: database.inner.raw_ptr(),
            _database: database.inner.clone(),
            _not_send_sync: PhantomData,
        }
    }

    /// One bounded step: a batch, a validation slice, or a cleanup
    /// transaction. Returns true when the build (or its cancellation) is
    /// done. A unique build that finds a duplicate key fails with
    /// [`crate::Status::Constraint`] after removing the index and its state;
    /// [`Self::violation`] names the key.
    pub fn step(&mut self) -> Result<bool> {
        let db = self.db;
        self.raw.step(&mut |status| db_status(db, status))
    }

    /// Step until done.
    pub fn run(&mut self) -> Result<()> {
        while !self.step()? {}
        Ok(())
    }

    /// Cancel the build: later steps remove the index and the build's state,
    /// a batch at a time.
    pub fn cancel(&mut self) -> Result<()> {
        let db = self.db;
        self.raw.cancel(&mut |status| db_status(db, status))
    }

    pub fn progress(&mut self) -> Result<IndexBuildProgress> {
        let db = self.db;
        self.raw.progress(&mut |status| db_status(db, status))
    }

    /// The duplicate key that refused a unique build, if one did.
    pub fn violation(&mut self) -> Result<Option<IndexBuildViolation>> {
        let db = self.db;
        self.raw.violation(&mut |status| db_status(db, status))
    }
}

impl std::fmt::Debug for IndexBuild {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("IndexBuild").finish_non_exhaustive()
    }
}

impl Database {
    /// Start building the index of `sql`, one `CREATE [UNIQUE] INDEX`
    /// statement on a table of `main`, outside a transaction. Returns `None`
    /// for `IF NOT EXISTS` when the index exists; a name in use fails with
    /// [`crate::Status::IndexExists`]. Nothing is built until the handle
    /// steps.
    pub fn start_index_build(
        &mut self,
        sql: &str,
        options: IndexBuildOptions,
    ) -> Result<Option<IndexBuild>> {
        self.start_index_build_inner(sql, options, None)
    }

    /// [`Self::start_index_build`], and `violation` receives the duplicate
    /// key when a unique build is refused at its start
    /// ([`crate::Status::Constraint`]; nothing is left).
    pub fn start_index_build_reporting(
        &mut self,
        sql: &str,
        options: IndexBuildOptions,
        violation: &mut Option<IndexBuildViolation>,
    ) -> Result<Option<IndexBuild>> {
        self.start_index_build_inner(sql, options, Some(violation))
    }

    fn start_index_build_inner(
        &mut self,
        sql: &str,
        options: IndexBuildOptions,
        violation: Option<&mut Option<IndexBuildViolation>>,
    ) -> Result<Option<IndexBuild>> {
        let db = self.raw_ptr();
        let raw = raw_start(db, sql, options, violation, &mut |status| {
            self.status(status)
        })?;
        Ok(raw.map(|raw| IndexBuild::new(self, raw)))
    }

    /// Continue the build of index `name` that an earlier execution left.
    pub fn resume_index_build(
        &mut self,
        name: &str,
        options: IndexBuildOptions,
    ) -> Result<IndexBuild> {
        let db = self.raw_ptr();
        let raw = raw_open(db, name, options, false, &mut |status| self.status(status))?;
        Ok(IndexBuild::new(self, raw))
    }

    /// Cancel the build of index `name`, or continue its interrupted
    /// cancellation; the handle's steps do the work.
    pub fn cancel_index_build(
        &mut self,
        name: &str,
        options: IndexBuildOptions,
    ) -> Result<IndexBuild> {
        let db = self.raw_ptr();
        let raw = raw_open(db, name, options, true, &mut |status| self.status(status))?;
        Ok(IndexBuild::new(self, raw))
    }

    /// The durable status of the build of index `name`, if there is one.
    pub fn index_build_status(&mut self, name: &str) -> Result<Option<IndexBuildStatus>> {
        let db = self.raw_ptr();
        Ok(raw_list(db, Some(name), &mut |status| self.status(status))?
            .into_iter()
            .next())
    }

    /// Every build's durable status, by name.
    pub fn index_builds(&mut self) -> Result<Vec<IndexBuildStatus>> {
        let db = self.raw_ptr();
        raw_list(db, None, &mut |status| self.status(status))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn phase_and_state_codes_decode_and_unknown_ones_keep_their_number() {
        for (code, phase) in [
            (
                zova_sys::ZOVA_INDEX_BUILD_BUILDING,
                IndexBuildPhase::Building,
            ),
            (
                zova_sys::ZOVA_INDEX_BUILD_VALIDATING,
                IndexBuildPhase::Validating,
            ),
            (
                zova_sys::ZOVA_INDEX_BUILD_FINISHING,
                IndexBuildPhase::Finishing,
            ),
            (
                zova_sys::ZOVA_INDEX_BUILD_CANCELLING,
                IndexBuildPhase::Cancelling,
            ),
            (zova_sys::ZOVA_INDEX_BUILD_DONE, IndexBuildPhase::Done),
            (99, IndexBuildPhase::Unknown(99)),
        ] {
            assert_eq!(IndexBuildPhase::from_raw(code), phase);
        }
        for (code, state) in [
            (
                zova_sys::ZOVA_INDEX_BUILD_INCOMPLETE,
                IndexBuildState::Incomplete,
            ),
            (
                zova_sys::ZOVA_INDEX_BUILD_AWAITING_VALIDATION,
                IndexBuildState::AwaitingValidation,
            ),
            (
                zova_sys::ZOVA_INDEX_BUILD_DECLARED,
                IndexBuildState::Declared,
            ),
            (
                zova_sys::ZOVA_INDEX_BUILD_CANCEL_INTERRUPTED,
                IndexBuildState::CancelInterrupted,
            ),
            (
                zova_sys::ZOVA_INDEX_BUILD_INDEX_MISSING,
                IndexBuildState::IndexMissing,
            ),
            (
                zova_sys::ZOVA_INDEX_BUILD_INDEX_CHANGED,
                IndexBuildState::IndexChanged,
            ),
            (99, IndexBuildState::Unknown(99)),
        ] {
            assert_eq!(IndexBuildState::from_raw(code), state);
        }
    }

    #[test]
    fn a_violation_of_an_unknown_kind_is_still_a_violation() {
        for (code, at) in [
            (0, None),
            (1, Some(IndexViolationAt::Early)),
            (2, Some(IndexViolationAt::Scan)),
            (3, Some(IndexViolationAt::Late)),
            (99, Some(IndexViolationAt::Unknown(99))),
        ] {
            let key = [c"7".as_ptr()];
            let mut raw = empty_violation();
            raw.at = code;
            raw.key = key.as_ptr();
            raw.key_len = 1;
            let violation = take_violation(&mut raw);
            assert_eq!(violation.as_ref().map(|v| v.at), at);
            if let Some(violation) = violation {
                assert_eq!(violation.key, ["7"]);
            }
        }
    }
}
