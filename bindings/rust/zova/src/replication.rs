//! Replication of a CWAL database set (2.0 alpha surface): enabling and
//! disabling it on a source, and a [`Standby`] that receives and applies
//! envelopes. Zova provides local primitives only; shipping envelopes
//! between processes or hosts is the caller's.
//!
//! Only native libraries for Linux and macOS support replication; others
//! fail with [`crate::Status::UnsupportedZovaVersion`].

use crate::database::{empty_message, path_to_cstring, take_message};
use crate::error::{Error, Result};
use crate::Database;
use std::path::Path;
use std::ptr::{self, NonNull};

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

/// Options for [`Database::enable_replication`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct ReplicationOptions {
    pub policy: ReplicationPolicy,
    /// Copy lag limit in bytes; 0 selects the default limit.
    pub copy_lag_limit_bytes: u64,
    /// Retention limit in bytes; 0 selects the default limit.
    pub retention_limit_bytes: u64,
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
        let bytes: Vec<u8> = raw.history_id.iter().map(|&c| c as u8).collect();
        Self {
            history_id: String::from_utf8_lossy(&bytes).into_owned(),
            k: raw.k,
        }
    }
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
            policy: self.policy.code(),
            min_cut_interval_ms: 0,
            copy_lag_limit_bytes: self.copy_lag_limit_bytes,
            retention_limit_bytes: self.retention_limit_bytes,
        }
    }
}

impl Database {
    /// Enable replication on the CWAL set this handle has open: switch it to
    /// the `cwal-2-repl` commit protocol with a new history id, then open it
    /// again through this handle. The preconditions are those of
    /// [`Database::set_commit_protocol`]: a read-write handle on a file,
    /// outside a transaction, no other handle on the set, and no live child
    /// handles or registered SQL functions ([`crate::Status::Misuse`]). A
    /// plain WAL set fails with [`crate::Status::Misuse`] (enable CWAL first).
    /// An enabled set is left as it is.
    pub fn enable_replication(&mut self, options: ReplicationOptions) -> Result<()> {
        let request = zova_sys::zova_database_enable_replication_request {
            db: self.raw_ptr(),
            options: options.to_raw(),
        };
        // SAFETY: the request outlives the synchronous call.
        self.status(unsafe { zova_sys::zova_database_enable_replication(&request) })
    }

    /// Disable replication: discard the history, remove the protection of the
    /// member files and return the set to `cwal-2`, with the preconditions of
    /// [`Database::enable_replication`]. A CWAL set without replication is
    /// left as it is.
    pub fn disable_replication(&mut self) -> Result<()> {
        let db = self.raw_ptr();
        // SAFETY: the handle stays valid for the synchronous call.
        self.status(unsafe { zova_sys::zova_database_disable_replication(db) })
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
pub struct Standby {
    raw: NonNull<zova_sys::zova_standby>,
}

// SAFETY: the native handle serializes its calls with its own mutex.
unsafe impl Send for Standby {}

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
    /// received envelopes. A missing or invalid sidecar fails with
    /// [`crate::Status::ReplicationNeedsBootstrap`].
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
    pub fn receive(&mut self, envelope: &[u8]) -> Result<()> {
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
    pub fn apply(&mut self, max_envelopes: u64) -> Result<u64> {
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
    pub fn positions(&mut self) -> Result<StandbyPositions> {
        let empty = zova_sys::zova_replication_position {
            history_id: [0; zova_sys::ZOVA_REPLICATION_HISTORY_ID_LEN],
            k: 0,
        };
        let mut received = empty;
        let mut applied = empty;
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
