//! Prepared transactions (2.0 alpha surface, #410): a participant's side of
//! a two-phase commit run by an external coordinator, on a CWAL set.
//!
//! [`Database::begin_preparable`] starts a transaction that declares the
//! members it reads and writes; [`Database::prepare_transaction`] makes its
//! changes durable but invisible under a coordinator-chosen [`PreparedXid`]
//! and ends it. Any writer handle of the set, in any process and also after
//! a crash, then resolves it with [`Database::resolve_prepared`].
//!
//! A failed prepare was rolled back. [`Status::InvalidArgument`],
//! [`Status::Misuse`], [`Status::ReadOnly`], [`Status::Busy`],
//! [`Status::Conflict`], [`Status::PreparedIdInUse`],
//! [`Status::PrepareReplicated`] and [`Status::ReplicationStandby`] mean
//! nothing was prepared ([`is_definitely_not_prepared`]). Any other error
//! may follow a prepare that became durable: ask
//! [`Database::prepared_outcome`] (from a new handle if this one reports
//! [`Status::CommitSetBroken`]) and resolve a prepared one as the
//! coordinator decides. Ending the local transaction never means that no
//! durable prepare exists.
//!
//! While a prepared transaction holds a member:
//! - A prepared-member write refusal returns ZOVA_BUSY immediately,
//!   regardless of the configured busy timeout.
//! - The transaction remains open and may continue operating on other
//!   members, subject to normal isolation checks.
//! - Retrying the refused write inside the same OCC transaction is not a
//!   valid retry strategy: it returns Busy while the hold exists and
//!   Conflict after resolution.
//! - To perform that write, the caller must restart the transaction after
//!   resolution.
//! - A prepare-time read-hold refusal is different: it rolls back the
//!   transaction and constitutes an immediate no vote.
//!
//! A prepared transaction's commit delivers no notifications; its durable
//! effects, change tracking included, apply with its commit. Ids are never
//! reused, also not after [`Database::forget_prepared`]. A file-level copy
//! of a set with prepared transactions refuses read-write opens until they
//! are resolved on the original installation. Replication-enabled sets and
//! standbys refuse prepared transactions.
//!
//! Only native libraries for Linux and macOS support prepared transactions;
//! others fail with [`Status::UnsupportedZovaVersion`].

use crate::bound_store::StoreKind;
use crate::database::cstring;
use crate::error::{Error, Result, Status};
use crate::sized::struct_size;
use crate::Database;
use std::ffi::CString;
use std::ptr;

/// A prepared transaction's 128-bit id, chosen by its coordinator. Never all
/// zero, and never reused.
pub type PreparedXid = [u8; 16];

/// A member of a set that a preparable transaction declares.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum PreparedMember {
    /// The main database.
    Main,
    /// The bound store `name` of `kind`.
    Store { kind: StoreKind, name: String },
}

/// The members a preparable transaction reads and writes. A member it
/// writes is read too. At least one write.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PreparableScope {
    pub reads: Vec<PreparedMember>,
    pub writes: Vec<PreparedMember>,
}

/// A coordinator's decision.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum PreparedDecision {
    Commit,
    Abort,
}

/// A prepared transaction's outcome.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum PreparedOutcome {
    /// Neither held nor recorded: never prepared, a prepare that failed
    /// before it was durable, or a forgotten outcome.
    Unknown,
    /// Held with no outcome recorded: in doubt until resolved.
    Prepared,
    Committed,
    Aborted,
}

/// What [`Database::resolve_prepared`] recorded: the outcome after the
/// call, and whether this call recorded it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct PreparedResolution {
    pub outcome: PreparedOutcome,
    pub recorded: bool,
}

/// An outstanding prepared transaction, from
/// [`Database::prepared_transactions`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct PreparedTransaction {
    pub xid: PreparedXid,
    /// False: prepared on another installation of the set (a file-level
    /// copy), which alone can resolve it.
    pub installed: bool,
}

/// Whether a failed [`Database::prepare_transaction`] means that nothing
/// was prepared. When false, the transaction may be prepared: ask
/// [`Database::prepared_outcome`]. It speaks only about the attempt that
/// returned `error`: repeating an uncertain prepare returns
/// [`Status::Misuse`], although the first attempt may be durable. Pass it
/// no other call's error: [`Status::Busy`] from
/// [`Database::prepared_outcome`] is not a no vote.
pub fn is_definitely_not_prepared(error: &Error) -> bool {
    matches!(
        error.status(),
        Some(
            Status::InvalidArgument
                | Status::Misuse
                | Status::ReadOnly
                | Status::Busy
                | Status::Conflict
                | Status::PreparedIdInUse
                | Status::PrepareReplicated
                | Status::ReplicationStandby
        )
    )
}

impl PreparedOutcome {
    /// The outcome the native library reported, or an error naming a code
    /// this binding does not know: never [`Self::Unknown`], which a
    /// coordinator reads as "not prepared".
    fn from_raw(code: u32) -> Result<Self> {
        match code {
            zova_sys::ZOVA_PREPARED_OUTCOME_UNKNOWN => Ok(Self::Unknown),
            zova_sys::ZOVA_PREPARED_OUTCOME_PREPARED => Ok(Self::Prepared),
            zova_sys::ZOVA_PREPARED_OUTCOME_COMMITTED => Ok(Self::Committed),
            zova_sys::ZOVA_PREPARED_OUTCOME_ABORTED => Ok(Self::Aborted),
            _ => Err(Error::unknown_code("prepared outcome", code)),
        }
    }

    /// Stable machine-readable name shared by every Zova binding.
    pub fn name(self) -> &'static str {
        match self {
            Self::Unknown => "unknown",
            Self::Prepared => "prepared",
            Self::Committed => "committed",
            Self::Aborted => "aborted",
        }
    }
}

fn raw_xid(xid: &PreparedXid) -> zova_sys::zova_prepared_xid {
    zova_sys::zova_prepared_xid { bytes: *xid }
}

fn raw_members(
    members: &[PreparedMember],
    names: &mut Vec<CString>,
) -> Result<Vec<zova_sys::zova_prepared_member>> {
    let mut raw = Vec::with_capacity(members.len());
    for member in members {
        raw.push(match member {
            PreparedMember::Main => zova_sys::zova_prepared_member {
                member: zova_sys::ZOVA_PROGRESS_MEMBER_MAIN,
                name: ptr::null(),
            },
            PreparedMember::Store { kind, name } => {
                let name = cstring(name, "store name")?;
                let pointer = name.as_ptr();
                names.push(name);
                zova_sys::zova_prepared_member {
                    member: kind.code(),
                    name: pointer,
                }
            }
        });
    }
    Ok(raw)
}

impl Database {
    /// Start a transaction that [`Database::prepare_transaction`] can
    /// prepare, declaring the members it reads and writes. It waits up to
    /// the busy timeout for them and never ends in [`Status::Conflict`];
    /// a call that reaches a member outside `scope` fails.
    /// [`Database::commit`] and [`Database::rollback`] end it as usual.
    pub fn begin_preparable(&mut self, scope: &PreparableScope) -> Result<()> {
        let db = self.raw_ptr();
        raw_begin_preparable(db, scope, |status| self.status(status))
    }

    /// Prepare the open preparable transaction as `xid`; the transaction
    /// ends whatever the result. See the module documentation for which
    /// errors mean that nothing was prepared.
    pub fn prepare_transaction(&mut self, xid: &PreparedXid) -> Result<()> {
        let db = self.raw_ptr();
        raw_prepare_transaction(db, xid, |status| self.status(status))
    }

    /// Record `decision` for `xid` and release its holds. A retry returns
    /// the recorded outcome with `recorded` false, also after the other
    /// decision. An unknown id records nothing. A commit may fail with
    /// [`Status::PreparedMemberChanged`]: an invariant violation, not a
    /// retryable conflict; nothing was applied and the transaction stays
    /// prepared.
    ///
    /// Either decision may fail with:
    /// - [`Status::CantOpen`]: the prepare file of `xid` cannot be read now.
    ///   The transaction stays prepared and held. Retry.
    /// - [`Status::CommitSetNeedsRepair`]: that file is damaged, or gone with
    ///   no outcome recorded. The transaction stays prepared and held until
    ///   the file is restored.
    /// - [`Status::Busy`]: a prepare under `xid` is still running, or ended
    ///   during the call. Nothing changed. Retry; it never proves an outcome.
    pub fn resolve_prepared(
        &mut self,
        xid: &PreparedXid,
        decision: PreparedDecision,
    ) -> Result<PreparedResolution> {
        let db = self.raw_ptr();
        raw_resolve_prepared(db, xid, decision, |status| self.status(status))
    }

    /// The outcome of `xid`. A read-only handle may ask.
    ///
    /// [`Status::Busy`] means that there is no answer yet, and is neither
    /// vote: a prepare under this id is still running, or its process died
    /// before it finished and this handle could not recover it. A writer
    /// handle recovers it, waiting up to its busy timeout; a read-only
    /// handle never does. Ask again, from a writer handle.
    pub fn prepared_outcome(&mut self, xid: &PreparedXid) -> Result<PreparedOutcome> {
        let db = self.raw_ptr();
        raw_prepared_outcome(db, xid, |status| self.status(status))
    }

    /// Delete the recorded outcome of `xid`; true when there was one.
    /// [`Status::Busy`] while `xid` is held: an unresolved prepared
    /// transaction is never discarded. The id must still never be reused.
    pub fn forget_prepared(&mut self, xid: &PreparedXid) -> Result<bool> {
        let db = self.raw_ptr();
        raw_forget_prepared(db, xid, |status| self.status(status))
    }

    /// The outstanding prepared transactions of the set: the ids a
    /// recovering coordinator resolves.
    pub fn prepared_transactions(&mut self) -> Result<Vec<PreparedTransaction>> {
        let db = self.raw_ptr();
        raw_prepared_transactions(db, |status| self.status(status))
    }
}

pub(crate) fn raw_begin_preparable(
    db: *mut zova_sys::zova_database,
    scope: &PreparableScope,
    check: impl FnOnce(i32) -> Result<()>,
) -> Result<()> {
    let mut names = Vec::new();
    let reads = raw_members(&scope.reads, &mut names)?;
    let writes = raw_members(&scope.writes, &mut names)?;
    let request = zova_sys::zova_database_begin_preparable_request {
        db,
        reads: reads.as_ptr(),
        read_count: reads.len(),
        writes: writes.as_ptr(),
        write_count: writes.len(),
    };
    // SAFETY: the request, its member arrays and names outlive the
    // synchronous call.
    check(unsafe { zova_sys::zova_database_begin_preparable(&request) })
}

pub(crate) fn raw_prepare_transaction(
    db: *mut zova_sys::zova_database,
    xid: &PreparedXid,
    check: impl FnOnce(i32) -> Result<()>,
) -> Result<()> {
    let raw = raw_xid(xid);
    // SAFETY: the id outlives the synchronous call.
    check(unsafe { zova_sys::zova_database_prepare_transaction(db, &raw) })
}

pub(crate) fn raw_resolve_prepared(
    db: *mut zova_sys::zova_database,
    xid: &PreparedXid,
    decision: PreparedDecision,
    check: impl FnOnce(i32) -> Result<()>,
) -> Result<PreparedResolution> {
    let raw = raw_xid(xid);
    let code = match decision {
        PreparedDecision::Commit => zova_sys::ZOVA_PREPARED_COMMIT,
        PreparedDecision::Abort => zova_sys::ZOVA_PREPARED_ABORT,
    };
    let mut out = zova_sys::zova_prepared_resolution {
        struct_size: struct_size::<zova_sys::zova_prepared_resolution>(),
        ..Default::default()
    };
    // SAFETY: the id and the output outlive the synchronous call.
    check(unsafe { zova_sys::zova_database_resolve_prepared(db, &raw, code, &mut out) })?;
    Ok(PreparedResolution {
        outcome: PreparedOutcome::from_raw(out.outcome)?,
        recorded: out.recorded != 0,
    })
}

pub(crate) fn raw_prepared_outcome(
    db: *mut zova_sys::zova_database,
    xid: &PreparedXid,
    check: impl FnOnce(i32) -> Result<()>,
) -> Result<PreparedOutcome> {
    let raw = raw_xid(xid);
    let mut out = zova_sys::ZOVA_PREPARED_OUTCOME_UNKNOWN;
    // SAFETY: the id and the output outlive the synchronous call.
    check(unsafe { zova_sys::zova_database_prepared_outcome(db, &raw, &mut out) })?;
    PreparedOutcome::from_raw(out)
}

pub(crate) fn raw_forget_prepared(
    db: *mut zova_sys::zova_database,
    xid: &PreparedXid,
    check: impl FnOnce(i32) -> Result<()>,
) -> Result<bool> {
    let raw = raw_xid(xid);
    let mut out = 0;
    // SAFETY: the id and the output outlive the synchronous call.
    check(unsafe { zova_sys::zova_database_forget_prepared(db, &raw, &mut out) })?;
    Ok(out != 0)
}

pub(crate) fn raw_prepared_transactions(
    db: *mut zova_sys::zova_database,
    mut check: impl FnMut(i32) -> Result<()>,
) -> Result<Vec<PreparedTransaction>> {
    loop {
        let mut count = 0usize;
        // SAFETY: capacity 0 with a null array only counts.
        check(unsafe {
            zova_sys::zova_database_prepared_list(db, ptr::null_mut(), 0, &mut count)
        })?;
        let empty = zova_sys::zova_prepared_transaction {
            xid: zova_sys::zova_prepared_xid { bytes: [0; 16] },
            installed: 0,
        };
        let mut raw = vec![empty; count];
        let mut total = 0usize;
        // SAFETY: the array has `count` elements and outlives the call.
        check(unsafe {
            zova_sys::zova_database_prepared_list(db, raw.as_mut_ptr(), count, &mut total)
        })?;
        // A prepare between the two calls: list again.
        if total > count {
            continue;
        }
        raw.truncate(total);
        return Ok(raw
            .into_iter()
            .map(|entry| PreparedTransaction {
                xid: entry.xid.bytes,
                installed: entry.installed != 0,
            })
            .collect());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_unknown_outcome_code_is_an_error() {
        for (code, outcome, name) in [
            (0, PreparedOutcome::Unknown, "unknown"),
            (1, PreparedOutcome::Prepared, "prepared"),
            (2, PreparedOutcome::Committed, "committed"),
            (3, PreparedOutcome::Aborted, "aborted"),
        ] {
            assert_eq!(PreparedOutcome::from_raw(code).unwrap(), outcome);
            assert_eq!(outcome.name(), name);
        }
        for code in [4, u32::MAX] {
            let error = PreparedOutcome::from_raw(code).unwrap_err();
            assert_eq!(error, Error::unknown_code("prepared outcome", code));
            assert_eq!(error.status(), None);
            assert!(!is_definitely_not_prepared(&error));
        }
    }
}
