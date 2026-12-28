//! Replication of a CWAL database set (2.0 alpha surface): enabling,
//! configuring and reading the history on a source, a [`Producer`] that cuts
//! commits into envelopes, and a [`Standby`] that receives and applies them. Zova provides local primitives only; shipping envelopes
//! between processes or hosts is the caller's.

use crate::database::{cstring, empty_message, path_to_cstring, take_message};
use crate::error::{Error, Result};
use crate::object::{empty_buffer, take_buffer};
use crate::prepared::PreparedXid;
use crate::sized::struct_size;
use crate::Database;
use std::path::Path;
use std::ptr::{self, NonNull};
use std::time::Duration;

/// What a replication-enabled source does when a standby falls behind its
/// limits.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
#[non_exhaustive]
pub enum ReplicationPolicy {
    /// Invalidate the history: standbys must be created again from a
    /// bootstrap.
    #[default]
    Invalidate,
    /// Keep the history and let it grow.
    Retain,
    /// Refuse writes with [`crate::Status::ReplicationBackpressure`] until the
    /// producer catches up.
    Backpressure,
}

impl ReplicationPolicy {
    fn code(self) -> u32 {
        match self {
            Self::Invalidate => zova_sys::ZOVA_REPLICATION_POLICY_INVALIDATE,
            Self::Retain => zova_sys::ZOVA_REPLICATION_POLICY_RETAIN,
            Self::Backpressure => zova_sys::ZOVA_REPLICATION_POLICY_BACKPRESSURE,
        }
    }
}

/// Options for [`Database::enable_replication`] and
/// [`Database::set_replication_options`].
///
/// ```
/// let options = zova::ReplicationOptions::default().min_cut_interval_ms(10);
/// ```
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
#[non_exhaustive]
pub struct ReplicationOptions {
    pub policy: ReplicationPolicy,
    /// Copy lag limit in bytes; 0 selects the default limit.
    pub copy_lag_limit_bytes: u64,
    /// Retention limit in bytes; 0 selects the default limit.
    pub retention_limit_bytes: u64,
    /// The producer's minimum time between cuts in milliseconds; commits
    /// within it share one envelope. 0 selects the default (50 ms).
    pub min_cut_interval_ms: u32,
}

impl ReplicationOptions {
    /// Set [`Self::policy`](#structfield.policy).
    pub fn policy(mut self, value: ReplicationPolicy) -> Self {
        self.policy = value;
        self
    }

    /// Set [`Self::copy_lag_limit_bytes`](#structfield.copy_lag_limit_bytes).
    pub fn copy_lag_limit_bytes(mut self, value: u64) -> Self {
        self.copy_lag_limit_bytes = value;
        self
    }

    /// Set [`Self::retention_limit_bytes`](#structfield.retention_limit_bytes).
    pub fn retention_limit_bytes(mut self, value: u64) -> Self {
        self.retention_limit_bytes = value;
        self
    }

    /// Set [`Self::min_cut_interval_ms`](#structfield.min_cut_interval_ms).
    pub fn min_cut_interval_ms(mut self, value: u32) -> Self {
        self.min_cut_interval_ms = value;
        self
    }
}

/// Why a replication history was invalidated.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum InvalidationReason {
    /// The copy lag reached its limit under [`ReplicationPolicy::Invalidate`].
    CopyLag,
    /// The retained history reached its limit.
    Retention,
    /// A change to a member file that did not go through Zova.
    Discontinuity,
    /// [`Database::remint_history`] gave up a valid history.
    Manual,
    /// A code this binding does not know, from a newer native library.
    Unknown(u32),
}

impl InvalidationReason {
    /// The reason of an invalidated history. "None" is no reason here, so
    /// its code stays visible too.
    fn from_raw(code: u32) -> Self {
        match code {
            zova_sys::ZOVA_REPLICATION_REASON_COPY_LAG => Self::CopyLag,
            zova_sys::ZOVA_REPLICATION_REASON_RETENTION => Self::Retention,
            zova_sys::ZOVA_REPLICATION_REASON_DISCONTINUITY => Self::Discontinuity,
            zova_sys::ZOVA_REPLICATION_REASON_MANUAL => Self::Manual,
            _ => Self::Unknown(code),
        }
    }
}

/// The replication status of a set, from [`Database::replication_status`].
#[derive(Debug, Clone, PartialEq, Eq, Hash, Default)]
#[non_exhaustive]
pub struct ReplicationStatus {
    /// Whether the set is replication-enabled. When false, every other field
    /// is empty or zero.
    pub enabled: bool,
    /// The history id as 32 lowercase hexadecimal characters.
    pub history_id: String,
    /// The last envelope durable in the history; 0 before the first cut.
    pub last_k: u64,
    /// Committed bytes not yet copied into the history.
    pub copy_lag_bytes: u64,
    /// Bytes the history retains.
    pub retained_bytes: u64,
    /// Whether a producer holds the set's producer lease.
    pub producer_running: bool,
    /// Set once the history is invalidated: why, the last valid envelope,
    /// and when (Unix milliseconds, one-second precision).
    pub invalidation: Option<Invalidation>,
    /// Main has not adopted `history_id` yet. Replication state is
    /// node-local: an enable or a re-mint names the new history in the
    /// node state, and main adopts it later in a commit of its own that
    /// never waits (a busy main or a prepared transaction holding it
    /// defers it).
    pub history_adoption_pending: bool,
    /// Main's own history id, `None` when it has none; equal to
    /// `history_id` once adopted.
    pub main_history_id: Option<String>,
    /// Store slots whose file the node state routes elsewhere than main's
    /// binding row, until main adopts the path.
    pub path_adoption_pending: u32,
    /// Prepared transactions open, neither committed nor aborted, in the
    /// history at `last_k` (at most 8); not how many are held now, which
    /// [`Database::prepared_transactions`] lists.
    pub open_prepared_records: u32,
    /// Prepare files of resolved transactions that wait to be removed.
    pub retired_prepared_sidecars: u32,
}

/// An invalidation recorded in a [`ReplicationStatus`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct Invalidation {
    pub reason: InvalidationReason,
    pub last_valid_k: u64,
    pub time_ms: i64,
}

impl ReplicationStatus {
    fn from_raw(raw: &zova_sys::zova_replication_status) -> Self {
        if raw.enabled == 0 {
            return Self::default();
        }
        let invalidation = (raw.invalidated != 0).then(|| Invalidation {
            reason: InvalidationReason::from_raw(raw.invalidation_reason),
            last_valid_k: raw.invalidation_last_valid_k,
            time_ms: raw.invalidation_time_ms,
        });
        Self {
            enabled: true,
            history_id: history_id_string(&raw.history_id),
            last_k: raw.last_k,
            copy_lag_bytes: raw.copy_lag_bytes,
            retained_bytes: raw.retained_bytes,
            producer_running: raw.producer_running != 0,
            invalidation,
            history_adoption_pending: raw.history_adoption_pending != 0,
            main_history_id: (raw.has_main_history_id != 0)
                .then(|| history_id_string(&raw.main_history_id)),
            path_adoption_pending: raw.path_adoption_pending,
            open_prepared_records: raw.open_prepared_records,
            retired_prepared_sidecars: raw.retired_prepared_sidecars,
        }
    }
}

fn history_id_string(
    raw: &[std::os::raw::c_char; zova_sys::ZOVA_REPLICATION_HISTORY_ID_LEN],
) -> String {
    let bytes: Vec<u8> = raw.iter().map(|&c| c as u8).collect();
    String::from_utf8_lossy(&bytes).into_owned()
}

fn empty_position() -> zova_sys::zova_replication_position {
    zova_sys::zova_replication_position {
        history_id: [0; zova_sys::ZOVA_REPLICATION_HISTORY_ID_LEN],
        k: 0,
    }
}

/// A position in a replication history: envelope `k` of `history_id`.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ReplicationPosition {
    /// The history id as 32 lowercase hexadecimal characters.
    pub history_id: String,
    /// The last envelope number; 0 at the start of a history.
    pub k: u64,
}

impl ReplicationPosition {
    fn from_raw(raw: &zova_sys::zova_replication_position) -> Self {
        Self {
            history_id: history_id_string(&raw.history_id),
            k: raw.k,
        }
    }

    fn to_raw(&self) -> Result<zova_sys::zova_replication_position> {
        Ok(zova_sys::zova_replication_position {
            history_id: history_id_raw(&self.history_id)?,
            k: self.k,
        })
    }
}

/// `history_id` as the ABI's 32 characters; [`crate::Status::InvalidArgument`]
/// for any other length (the native call checks that they are hexadecimal).
fn history_id_raw(
    history_id: &str,
) -> Result<[std::os::raw::c_char; zova_sys::ZOVA_REPLICATION_HISTORY_ID_LEN]> {
    let mut id = [0 as std::os::raw::c_char; zova_sys::ZOVA_REPLICATION_HISTORY_ID_LEN];
    if history_id.len() != id.len() {
        return Err(Error::from_status(
            zova_sys::ZOVA_INVALID_ARGUMENT,
            Some("history_id must be 32 hexadecimal characters".into()),
        ));
    }
    for (dst, src) in id.iter_mut().zip(history_id.bytes()) {
        *dst = src as std::os::raw::c_char;
    }
    Ok(id)
}

/// A commit token: the cut of a source history that holds every commit
/// finished on the set before [`Database::commit_token`] returned it, on any
/// handle. Its [`CommitToken::to_bytes`] form is portable: store it or send
/// it to another process or machine, and wait on it with
/// [`Standby::wait`] on any standby of the same history.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct CommitToken {
    bytes: [u8; zova_sys::ZOVA_REPLICATION_TOKEN_LEN],
}

impl CommitToken {
    /// The length of [`CommitToken::to_bytes`].
    pub const LEN: usize = zova_sys::ZOVA_REPLICATION_TOKEN_LEN;

    /// The token's portable bytes.
    pub fn to_bytes(&self) -> [u8; Self::LEN] {
        self.bytes
    }

    /// A token from its portable bytes. An unknown version or nonzero
    /// reserved bytes fail with [`crate::Status::InvalidArgument`].
    pub fn from_bytes(bytes: &[u8]) -> Result<Self> {
        let bytes: [u8; Self::LEN] = bytes.try_into().map_err(|_| {
            Error::from_status(
                zova_sys::ZOVA_INVALID_ARGUMENT,
                Some(format!("a commit token is {} bytes", Self::LEN)),
            )
        })?;
        let token = Self { bytes };
        token.position()?;
        Ok(token)
    }

    /// The history and cut the token names. `k` 0 means no replication
    /// envelope is needed yet.
    pub fn position(&self) -> Result<ReplicationPosition> {
        let mut raw = empty_position();
        // SAFETY: the token and output outlive the synchronous call.
        let token = self.raw();
        let status = unsafe { zova_sys::zova_replication_token_position(&token, &mut raw) };
        if status != zova_sys::ZOVA_OK {
            return Err(Error::from_status(
                status,
                Some("not a valid commit token".into()),
            ));
        }
        Ok(ReplicationPosition::from_raw(&raw))
    }

    pub(crate) fn from_raw(raw: zova_sys::zova_replication_token) -> Self {
        Self { bytes: raw.bytes }
    }

    fn raw(&self) -> zova_sys::zova_replication_token {
        zova_sys::zova_replication_token { bytes: self.bytes }
    }
}

/// Which position of a [`Standby`] [`Standby::wait`] waits for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum StandbyPosition {
    /// The envelope is durable in the standby's store.
    Received,
    /// The envelope is applied: readers of the standby see it.
    Applied,
}

/// The received and applied positions of a [`Standby`].
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct StandbyPositions {
    /// Every envelope through here is durable in the standby's store.
    pub received: ReplicationPosition,
    /// Every envelope through here is applied.
    pub applied: ReplicationPosition,
}

impl ReplicationOptions {
    pub(crate) fn to_raw(self) -> zova_sys::zova_replication_options {
        zova_sys::zova_replication_options {
            struct_size: struct_size::<zova_sys::zova_replication_options>(),
            policy: self.policy.code(),
            min_cut_interval_ms: self.min_cut_interval_ms,
            reserved0: 0,
            copy_lag_limit_bytes: self.copy_lag_limit_bytes,
            retention_limit_bytes: self.retention_limit_bytes,
        }
    }
}

impl Database {
    /// Enable replication on the CWAL set this handle has open with a new
    /// history id, recorded in the set's node-local state, then open it
    /// again through this handle. Main adopts the history id later in a
    /// commit of its own that never waits
    /// ([`ReplicationStatus::history_adoption_pending`]). It needs a
    /// read-write handle on a file ([`crate::Status::Misuse`] for an in-memory
    /// database), outside a transaction
    /// ([`crate::Status::ObjectTransactionActive`]), no other handle on the
    /// set ([`crate::Status::Busy`]), and no live child handles or registered
    /// SQL functions ([`crate::Status::Misuse`]).
    /// Outstanding prepared transactions stay prepared and held, and resolve
    /// in the new history; if the members of one are no longer what it
    /// prepared, the call fails with
    /// [`crate::Status::PreparedMemberChanged`] and changes nothing. If this
    /// process cannot write a file or directory of the set, the call fails
    /// with [`crate::Status::ReadOnly`], names it in the message and changes
    /// nothing. An enabled set is left as it is.
    pub fn enable_replication(&mut self, options: ReplicationOptions) -> Result<()> {
        let options = options.to_raw();
        let request = zova_sys::zova_database_enable_replication_request {
            db: self.raw_ptr(),
            options: &options,
        };
        // SAFETY: the request and options outlive the synchronous call.
        self.status(unsafe { zova_sys::zova_database_enable_replication(&request) })
    }

    /// Disable replication: discard the history, remove the protection of the
    /// member files and return the set to `cwal-2`, with the preconditions of
    /// [`Database::enable_replication`]; [`crate::Status::Busy`] while a
    /// prepared transaction is outstanding, and [`crate::Status::ReadOnly`]
    /// as for the enable. A CWAL set without replication
    /// is left as it is.
    pub fn disable_replication(&mut self) -> Result<()> {
        let db = self.raw_ptr();
        // SAFETY: the handle stays valid for the synchronous call.
        self.status(unsafe { zova_sys::zova_database_disable_replication(db) })
    }

    /// Replace the policy and limits of the replication-enabled set this
    /// handle has open, durably; every handle of the set applies them from
    /// its next write or checkpoint. A set without replication fails with
    /// [`crate::Status::Misuse`].
    pub fn set_replication_options(&mut self, options: ReplicationOptions) -> Result<()> {
        let db = self.raw_ptr();
        raw_set_replication_options(db, options, |status| self.status(status))
    }

    /// The replication status of the set this handle has open. On a set
    /// without replication, `enabled` is false.
    pub fn replication_status(&mut self) -> Result<ReplicationStatus> {
        let db = self.raw_ptr();
        raw_replication_status(db, |status| self.status(status))
    }

    /// Give up the current history and start a new one with a new history
    /// id. The way out of [`crate::Status::ReplicationHistoryDiscontinuity`]
    /// and of an invalidation; a valid history is given up too (reason
    /// [`InvalidationReason::Manual`]). Existing standbys cannot continue
    /// against the new history and must be created again from a bootstrap.
    /// Needs a read-write handle outside a transaction and no other handle
    /// or producer on the set ([`crate::Status::Busy`]). A query still open
    /// from before this handle prepared a transaction gives `Busy` too: end it
    /// and call again. Outstanding prepared
    /// transactions stay prepared and held, and resolve in the new history;
    /// one whose members no longer match fails it with
    /// [`crate::Status::PreparedMemberChanged`] before anything changes.
    pub fn remint_history(&mut self) -> Result<()> {
        let db = self.raw_ptr();
        // SAFETY: the handle stays valid for the synchronous call.
        self.status(unsafe { zova_sys::zova_database_remint_history(db) })
    }

    /// The history id and the last cut (`k` 0 before the first). A set
    /// without replication fails with [`crate::Status::Misuse`].
    pub fn history_position(&mut self) -> Result<ReplicationPosition> {
        let db = self.raw_ptr();
        raw_history_position(db, |status| self.status(status))
    }

    /// A [`CommitToken`] for every commit finished on the set so far, and
    /// every prepare and resolution of a prepared transaction, on any
    /// handle. Adds no work to commits; a read-only handle may take one.
    /// [`crate::Status::Busy`] is rare: another process stopped in the
    /// middle of a commit. Ask again.
    /// Inside an open transaction, fails with
    /// [`crate::Status::ObjectTransactionActive`]; on a set without
    /// replication with [`crate::Status::Misuse`]; on an invalidated history with
    /// [`crate::Status::ReplicationHistoryInvalidated`] or
    /// [`crate::Status::ReplicationHistoryDiscontinuity`].
    pub fn commit_token(&mut self) -> Result<CommitToken> {
        let db = self.raw_ptr();
        raw_commit_token(db, |status| self.status(status))
    }

    /// Envelope `k` of history `history_id`: opaque bytes to ship to a
    /// standby. Not cut yet: [`crate::Status::ReplicationEnvelopeNotReady`];
    /// no longer retained: [`crate::Status::ReplicationHistoryUnavailable`];
    /// another history: [`crate::Status::ReplicationHistoryMismatch`]; an
    /// invalidated history: [`crate::Status::ReplicationHistoryInvalidated`]
    /// or [`crate::Status::ReplicationHistoryDiscontinuity`]. `history_id`
    /// must be 32 hexadecimal characters ([`crate::Status::InvalidArgument`]).
    pub fn read_envelope(&mut self, history_id: &str, k: u64) -> Result<Vec<u8>> {
        let db = self.raw_ptr();
        raw_read_envelope(db, history_id, k, |status| self.status(status))
    }

    /// Write a bootstrap of the live set to `dest_dir`, a directory that
    /// must not exist yet: the files [`Standby::create`] starts a standby
    /// from, at the returned cut of the current history. Other handles keep
    /// committing meanwhile. With `standby_name` (1 to 64 bytes) the export
    /// also registers that standby for retention at the cut, so the history
    /// keeps every envelope after it until the standby acknowledges or is
    /// forgotten; without one, register it with [`Database::acknowledge`]
    /// before a later cut starts a new segment. After an error the files it
    /// wrote are removed. Needs a read-write handle
    /// ([`crate::Status::ReadOnly`]) outside a transaction
    /// ([`crate::Status::ObjectTransactionActive`]), on a set with
    /// replication ([`crate::Status::Misuse`]).
    pub fn export_bootstrap(
        &mut self,
        dest_dir: impl AsRef<Path>,
        standby_name: Option<&str>,
    ) -> Result<ReplicationPosition> {
        let db = self.raw_ptr();
        raw_export_bootstrap(db, dest_dir.as_ref(), standby_name, |status| {
            self.status(status)
        })
    }

    /// Report that standby `standby_name` (1 to 64 bytes) received every
    /// envelope through `received` and applied every one through `applied`.
    /// The history keeps every envelope after the lowest received position
    /// (or export registration) of its registered standbys, up to the
    /// retention limit under the set's policy. Positions only advance; the
    /// first acknowledgement of a new name registers it (at most 32).
    /// Another history: [`crate::Status::ReplicationHistoryMismatch`]; a
    /// standby that retention expired, or a position whose next envelope is
    /// gone: [`crate::Status::ReplicationHistoryUnavailable`] (bootstrap it
    /// again, or [`Database::forget_standby`]); a position past the last
    /// cut, `applied` past `received`, a bad name or a 33rd name:
    /// [`crate::Status::InvalidArgument`]. Needs a read-write handle outside
    /// a transaction.
    pub fn acknowledge(
        &mut self,
        standby_name: &str,
        received: &ReplicationPosition,
        applied: &ReplicationPosition,
    ) -> Result<()> {
        let db = self.raw_ptr();
        raw_acknowledge(db, standby_name, received, applied, |status| {
            self.status(status)
        })
    }

    /// Stop retaining history for standby `standby_name`; segments only it
    /// held are reclaimed. An unknown name is not an error. Needs a
    /// read-write handle outside a transaction.
    pub fn forget_standby(&mut self, standby_name: &str) -> Result<()> {
        let db = self.raw_ptr();
        raw_forget_standby(db, standby_name, |status| self.status(status))
    }
}

// The calls behind the `Database` and `SharedDatabase` methods: `check`
// turns the native status into a result with the handle's error message.

pub(crate) fn raw_set_replication_options(
    db: *mut zova_sys::zova_database,
    options: ReplicationOptions,
    check: impl FnOnce(i32) -> Result<()>,
) -> Result<()> {
    let options = options.to_raw();
    let request = zova_sys::zova_database_set_replication_options_request {
        db,
        options: &options,
    };
    // SAFETY: the request and options outlive the synchronous call.
    check(unsafe { zova_sys::zova_database_set_replication_options(&request) })
}

pub(crate) fn raw_replication_status(
    db: *mut zova_sys::zova_database,
    check: impl FnOnce(i32) -> Result<()>,
) -> Result<ReplicationStatus> {
    let mut raw = zova_sys::zova_replication_status {
        struct_size: struct_size::<zova_sys::zova_replication_status>(),
        enabled: 0,
        producer_running: 0,
        invalidated: 0,
        reserved0: 0,
        invalidation_reason: 0,
        reserved1: 0,
        history_id: [0; zova_sys::ZOVA_REPLICATION_HISTORY_ID_LEN],
        last_k: 0,
        copy_lag_bytes: 0,
        retained_bytes: 0,
        invalidation_last_valid_k: 0,
        invalidation_time_ms: 0,
        history_adoption_pending: 0,
        has_main_history_id: 0,
        reserved2: [0; 2],
        path_adoption_pending: 0,
        main_history_id: [0; zova_sys::ZOVA_REPLICATION_HISTORY_ID_LEN],
        open_prepared_records: 0,
        retired_prepared_sidecars: 0,
    };
    let request = zova_sys::zova_database_replication_status_request {
        db,
        out_status: &mut raw,
    };
    // SAFETY: the request and output outlive the synchronous call.
    check(unsafe { zova_sys::zova_database_replication_status(&request) })?;
    Ok(ReplicationStatus::from_raw(&raw))
}

pub(crate) fn raw_history_position(
    db: *mut zova_sys::zova_database,
    check: impl FnOnce(i32) -> Result<()>,
) -> Result<ReplicationPosition> {
    let mut raw = empty_position();
    // SAFETY: the output outlives the synchronous call.
    check(unsafe { zova_sys::zova_database_history_position(db, &mut raw) })?;
    Ok(ReplicationPosition::from_raw(&raw))
}

pub(crate) fn raw_commit_token(
    db: *mut zova_sys::zova_database,
    check: impl FnOnce(i32) -> Result<()>,
) -> Result<CommitToken> {
    let mut raw = zova_sys::zova_replication_token {
        bytes: [0; zova_sys::ZOVA_REPLICATION_TOKEN_LEN],
    };
    // SAFETY: the output outlives the synchronous call.
    check(unsafe { zova_sys::zova_database_commit_token(db, &mut raw) })?;
    Ok(CommitToken::from_raw(raw))
}

pub(crate) fn raw_export_bootstrap(
    db: *mut zova_sys::zova_database,
    dest_dir: &Path,
    standby_name: Option<&str>,
    check: impl FnOnce(i32) -> Result<()>,
) -> Result<ReplicationPosition> {
    let dest_dir = path_to_cstring(dest_dir)?;
    let name = standby_name
        .map(|name| cstring(name, "standby name"))
        .transpose()?;
    let mut raw = empty_position();
    let request = zova_sys::zova_database_export_bootstrap_request {
        db,
        dest_dir: dest_dir.as_ptr(),
        standby_name: name.as_ref().map_or(ptr::null(), |name| name.as_ptr()),
        out_position: &mut raw,
    };
    // SAFETY: the request, strings and output outlive the synchronous call.
    check(unsafe { zova_sys::zova_database_export_bootstrap(&request) })?;
    Ok(ReplicationPosition::from_raw(&raw))
}

pub(crate) fn raw_acknowledge(
    db: *mut zova_sys::zova_database,
    standby_name: &str,
    received: &ReplicationPosition,
    applied: &ReplicationPosition,
    check: impl FnOnce(i32) -> Result<()>,
) -> Result<()> {
    let name = cstring(standby_name, "standby name")?;
    let request = zova_sys::zova_database_acknowledge_standby_request {
        db,
        standby_name: name.as_ptr(),
        received: received.to_raw()?,
        applied: applied.to_raw()?,
    };
    // SAFETY: the request and name outlive the synchronous call.
    check(unsafe { zova_sys::zova_database_acknowledge_standby(&request) })
}

pub(crate) fn raw_forget_standby(
    db: *mut zova_sys::zova_database,
    standby_name: &str,
    check: impl FnOnce(i32) -> Result<()>,
) -> Result<()> {
    let name = cstring(standby_name, "standby name")?;
    // SAFETY: the name outlives the synchronous call.
    check(unsafe { zova_sys::zova_database_forget_standby(db, name.as_ptr()) })
}

pub(crate) fn raw_read_envelope(
    db: *mut zova_sys::zova_database,
    history_id: &str,
    k: u64,
    check: impl FnOnce(i32) -> Result<()>,
) -> Result<Vec<u8>> {
    let id = history_id_raw(history_id)?;
    let mut buffer = empty_buffer();
    let request = zova_sys::zova_database_read_envelope_request {
        db,
        history_id: id,
        k,
        out_buffer: &mut buffer,
    };
    // SAFETY: the request and buffer outlive the synchronous call.
    check(unsafe { zova_sys::zova_database_read_envelope(&request) })?;
    Ok(take_buffer(&mut buffer))
}

/// Options for [`Producer::open`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct ProducerOptions {
    /// The minimum time between cuts for this producer in milliseconds,
    /// overriding the set's value; 0 uses the set's.
    pub min_cut_interval_ms: u32,
}

/// The producer of a replication-enabled set: it cuts every new commit into
/// envelopes of the set's history, which [`Database::read_envelope`] returns.
/// One producer per set ([`crate::Status::Busy`]); the lease of a producer
/// that died is taken over by the next [`Producer::open`].
///
/// [`Producer::run`] blocks; call [`Producer::stop`] from another thread
/// (share the producer with [`std::sync::Arc`]) to make it return. The
/// producer keeps the set open, so enabling, disabling or reminting waits
/// until it is dropped.
pub struct Producer {
    raw: NonNull<zova_sys::zova_producer>,
}

// SAFETY: `run` and `stop` may run concurrently on different threads; the
// native handle refuses a second `run` and a close during `run`.
unsafe impl Send for Producer {}
unsafe impl Sync for Producer {}

impl Producer {
    /// Open the replication-enabled set at `path` as its producer, with a
    /// read-write handle of its own. A set without replication fails with
    /// [`crate::Status::Misuse`].
    pub fn open(path: impl AsRef<Path>, options: ProducerOptions) -> Result<Self> {
        let path = path_to_cstring(path.as_ref())?;
        let mut message = empty_message();
        let mut raw = ptr::null_mut();
        let request = zova_sys::zova_producer_open_request {
            path: path.as_ptr(),
            min_cut_interval_ms: options.min_cut_interval_ms,
            out_producer: &mut raw,
            out_error_message: &mut message,
        };
        // SAFETY: the request, output and message outlive the synchronous call.
        let status = unsafe { zova_sys::zova_producer_open(&request) };
        check(status, &mut message)?;
        let raw = NonNull::new(raw).ok_or_else(|| {
            Error::from_status(
                zova_sys::ZOVA_OUT_OF_MEMORY,
                Some("zova_producer_open returned no handle".into()),
            )
        })?;
        Ok(Self { raw })
    }

    /// Cut commits into envelopes until [`Producer::stop`], then return
    /// `Ok(())`. Fails with [`crate::Status::ReplicationHistoryInvalidated`]
    /// or [`crate::Status::ReplicationHistoryDiscontinuity`] once the history
    /// is invalidated, or with the error of a failed cut. A second
    /// concurrent `run` fails with [`crate::Status::Misuse`].
    pub fn run(&self) -> Result<()> {
        let mut message = empty_message();
        let request = zova_sys::zova_producer_run_request {
            producer: self.raw.as_ptr(),
            out_error_message: &mut message,
        };
        // SAFETY: the request and message outlive the call, and the handle
        // stays valid while `self` is borrowed.
        let status = unsafe { zova_sys::zova_producer_run(&request) };
        check(status, &mut message)
    }

    /// Make [`Producer::run`] return; also before it starts. Safe from any
    /// thread.
    pub fn stop(&self) {
        // SAFETY: the handle stays valid while `self` is borrowed.
        unsafe {
            zova_sys::zova_producer_stop(self.raw.as_ptr());
        }
    }
}

impl Drop for Producer {
    fn drop(&mut self) {
        // SAFETY: no `run` can be active while the producer is dropped; the
        // handle is closed exactly once.
        unsafe {
            zova_sys::zova_producer_close(self.raw.as_ptr());
        }
    }
}

/// A replication standby: a replica of a replication-enabled set, written
/// only through this handle. Ordinary [`Database`] handles open its main path
/// read-only; a read-write open fails with
/// [`crate::Status::ReplicationStandby`].
///
/// One handle per standby ([`crate::Status::Busy`]). After an error from
/// [`Standby::receive`] or [`Standby::apply`] other than the replication
/// statuses they document, drop the handle and open the standby again.
///
/// The handle may be shared between threads: [`Standby::wait`] runs while
/// another thread receives and applies.
pub struct Standby {
    raw: NonNull<zova_sys::zova_standby>,
}

// SAFETY: the native handle serializes receive, apply and positions with
// its own mutex, and waits use a separate lock; it is closed only by drop
// or `promote`, which take the handle by value.
unsafe impl Send for Standby {}
unsafe impl Sync for Standby {}

impl Standby {
    /// Create a standby at `path` from a bootstrap directory: a `position`
    /// file and `<slot>.zova` for each member at that position. `path`, its
    /// `-wal` and `-shm`, and `<path>-standby` must not exist
    /// ([`crate::Status::DestinationExists`]). A missing or invalid bootstrap
    /// fails with [`crate::Status::ReplicationNeedsBootstrap`] or
    /// [`crate::Status::ReplicationEnvelopeCorrupt`].
    pub fn create(path: impl AsRef<Path>, bootstrap_dir: impl AsRef<Path>) -> Result<()> {
        let path = path_to_cstring(path.as_ref())?;
        let bootstrap_dir = path_to_cstring(bootstrap_dir.as_ref())?;
        let mut message = empty_message();
        let request = zova_sys::zova_standby_create_request {
            path: path.as_ptr(),
            bootstrap_dir: bootstrap_dir.as_ptr(),
            out_error_message: &mut message,
        };
        // SAFETY: the request and message outlive the synchronous call.
        let status = unsafe { zova_sys::zova_standby_create(&request) };
        check(status, &mut message)
    }

    /// Open the standby at `path`, running replica recovery and the redo of
    /// received envelopes. Fails with [`crate::Status::Busy`] while another
    /// handle has the standby open or promotes it. A missing or invalid
    /// sidecar fails with [`crate::Status::ReplicationNeedsBootstrap`].
    pub fn open(path: impl AsRef<Path>) -> Result<Self> {
        let path = path_to_cstring(path.as_ref())?;
        let mut message = empty_message();
        let mut raw = ptr::null_mut();
        let request = zova_sys::zova_standby_open_request {
            path: path.as_ptr(),
            out_standby: &mut raw,
            out_error_message: &mut message,
        };
        // SAFETY: the request, output and message outlive the synchronous call.
        let status = unsafe { zova_sys::zova_standby_open(&request) };
        check(status, &mut message)?;
        let raw = NonNull::new(raw).ok_or_else(|| {
            Error::from_status(
                zova_sys::ZOVA_OUT_OF_MEMORY,
                Some("zova_standby_open returned no handle".into()),
            )
        })?;
        Ok(Self { raw })
    }

    /// Make one envelope durable and advance the received position.
    /// Envelopes must arrive in order: a gap fails with
    /// [`crate::Status::ReplicationEnvelopeOutOfOrder`], another history with
    /// [`crate::Status::ReplicationHistoryMismatch`], invalid bytes with
    /// [`crate::Status::ReplicationEnvelopeCorrupt`]. A repeat of a received
    /// envelope changes nothing.
    pub fn receive(&self, envelope: &[u8]) -> Result<()> {
        let mut message = empty_message();
        let request = zova_sys::zova_standby_receive_request {
            standby: self.raw.as_ptr(),
            data: envelope.as_ptr(),
            len: envelope.len(),
            out_error_message: &mut message,
        };
        // SAFETY: the request, envelope and message outlive the synchronous call.
        let status = unsafe { zova_sys::zova_standby_receive(&request) };
        check(status, &mut message)
    }

    /// Apply up to `max_envelopes` received envelopes in order, each
    /// atomically; 0 applies every received envelope. Returns how many it
    /// applied.
    pub fn apply(&self, max_envelopes: u64) -> Result<u64> {
        let mut message = empty_message();
        let mut applied = 0u64;
        let request = zova_sys::zova_standby_apply_request {
            standby: self.raw.as_ptr(),
            max_envelopes,
            out_applied: &mut applied,
            out_error_message: &mut message,
        };
        // SAFETY: the request, output and message outlive the synchronous call.
        let status = unsafe { zova_sys::zova_standby_apply(&request) };
        check(status, &mut message)?;
        Ok(applied)
    }

    /// The received and applied positions.
    pub fn positions(&self) -> Result<StandbyPositions> {
        let mut received = empty_position();
        let mut applied = empty_position();
        // SAFETY: both outputs outlive the synchronous call.
        let status = unsafe {
            zova_sys::zova_standby_positions(self.raw.as_ptr(), &mut received, &mut applied)
        };
        check(status, &mut empty_message())?;
        Ok(StandbyPositions {
            received: ReplicationPosition::from_raw(&received),
            applied: ReplicationPosition::from_raw(&applied),
        })
    }

    /// How many prepared transactions are open, neither committed nor
    /// aborted, in the history at the applied position (at most 8): those
    /// that a promotion there leaves in doubt.
    pub fn open_prepared_records(&self) -> Result<u32> {
        let mut count = 0;
        // SAFETY: the output outlives the synchronous call.
        let status =
            unsafe { zova_sys::zova_standby_open_prepared_records(self.raw.as_ptr(), &mut count) };
        check(status, &mut empty_message())?;
        Ok(count)
    }

    /// The ids of the prepared transactions [`Self::open_prepared_records`]
    /// counts, ascending. Envelopes received but not applied do not count,
    /// and [`Self::promote`] applies them first. The list does not show that
    /// every vote reached the standby: compare its received position with the
    /// prepares' tokens before a promotion.
    pub fn open_prepared_xids(&self) -> Result<Vec<PreparedXid>> {
        loop {
            let mut count = 0usize;
            // SAFETY: capacity 0 with a null array only counts.
            let status = unsafe {
                zova_sys::zova_standby_open_prepared_xids(
                    self.raw.as_ptr(),
                    ptr::null_mut(),
                    0,
                    &mut count,
                )
            };
            check(status, &mut empty_message())?;
            let mut raw = vec![zova_sys::zova_prepared_xid { bytes: [0; 16] }; count];
            let mut total = 0usize;
            // SAFETY: the array has `count` elements and outlives the call.
            let status = unsafe {
                zova_sys::zova_standby_open_prepared_xids(
                    self.raw.as_ptr(),
                    raw.as_mut_ptr(),
                    count,
                    &mut total,
                )
            };
            check(status, &mut empty_message())?;
            // An apply between the two calls: list again.
            if total > count {
                continue;
            }
            raw.truncate(total);
            return Ok(raw.into_iter().map(|xid| xid.bytes).collect());
        }
    }

    /// Wait until the standby's `which` position reaches `token`, or
    /// `timeout` passes (`None` waits without limit; zero checks once).
    /// Returns whether it was reached. A token of another history fails
    /// with [`crate::Status::ReplicationHistoryMismatch`]. Timeouts above
    /// `u32::MAX - 1` milliseconds are clamped.
    pub fn wait(
        &self,
        token: &CommitToken,
        which: StandbyPosition,
        timeout: Option<Duration>,
    ) -> Result<bool> {
        let timeout_ms = match timeout {
            None => zova_sys::ZOVA_STANDBY_WAIT_FOREVER,
            Some(t) => {
                t.as_millis()
                    .min(u128::from(zova_sys::ZOVA_STANDBY_WAIT_FOREVER - 1)) as u32
            }
        };
        let token = token.raw();
        let mut message = empty_message();
        let mut reached = 0u8;
        let request = zova_sys::zova_standby_wait_request {
            standby: self.raw.as_ptr(),
            token: &token,
            which: match which {
                StandbyPosition::Received => zova_sys::ZOVA_STANDBY_RECEIVED,
                StandbyPosition::Applied => zova_sys::ZOVA_STANDBY_APPLIED,
            },
            timeout_ms,
            out_reached: &mut reached,
            out_error_message: &mut message,
        };
        // SAFETY: the request, token, output and message outlive the call,
        // and the handle cannot be closed while `self` is borrowed.
        let status = unsafe { zova_sys::zova_standby_wait(&request) };
        check(status, &mut message)?;
        Ok(reached != 0)
    }

    /// Promote the standby: apply every received envelope, then turn it
    /// into an ordinary writable CWAL set at its path. Returns the last
    /// applied position of the history it followed. The promoted set does
    /// not replicate; [`Database::enable_replication`] on it mints a new
    /// history. Consumes the handle whatever the result.
    ///
    /// [`crate::Status::Busy`] while a reader has the standby open (nothing
    /// changes); [`crate::Status::DestinationExists`] if `<path>-stores`
    /// exists. After a crash or another error, [`Standby::open`] and promote
    /// again; if open fails with
    /// [`crate::Status::ReplicationNeedsBootstrap`], the set is already
    /// promoted. After an interrupted promotion a read-only open of the set
    /// fails with [`crate::Status::CommitSetNeedsRepair`], whose message says
    /// how to finish it.
    pub fn promote(self) -> Result<ReplicationPosition> {
        let raw = self.raw.as_ptr();
        // The native call closes and frees the handle.
        std::mem::forget(self);
        let mut message = empty_message();
        let mut position = empty_position();
        let request = zova_sys::zova_standby_promote_request {
            standby: raw,
            out_position: &mut position,
            out_error_message: &mut message,
        };
        // SAFETY: the request, output and message outlive the synchronous
        // call; the handle is not used again.
        let status = unsafe { zova_sys::zova_standby_promote(&request) };
        check(status, &mut message)?;
        Ok(ReplicationPosition::from_raw(&position))
    }
}

impl Drop for Standby {
    fn drop(&mut self) {
        // SAFETY: the handle is closed exactly once.
        unsafe {
            zova_sys::zova_standby_close(self.raw.as_ptr());
        }
    }
}

fn check(status: i32, message: &mut zova_sys::zova_message) -> Result<()> {
    if status == zova_sys::ZOVA_OK {
        return Ok(());
    }
    Err(Error::from_status(status, take_message(message)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn invalidation_reasons_decode_and_unknown_ones_keep_their_number() {
        for (code, reason) in [
            (1, InvalidationReason::CopyLag),
            (2, InvalidationReason::Retention),
            (3, InvalidationReason::Discontinuity),
            (4, InvalidationReason::Manual),
            (0, InvalidationReason::Unknown(0)),
            (77, InvalidationReason::Unknown(77)),
        ] {
            // SAFETY: the status holds integers only.
            let mut raw: zova_sys::zova_replication_status = unsafe { std::mem::zeroed() };
            raw.enabled = 1;
            raw.invalidated = 1;
            raw.invalidation_reason = code;
            let status = ReplicationStatus::from_raw(&raw);
            assert_eq!(status.invalidation.unwrap().reason, reason);
        }
    }
}
