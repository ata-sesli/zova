//! Progress reporting for backup, compact, and migrate.

use std::any::Any;
use std::ops::ControlFlow;
use std::os::raw::c_void;
use std::panic::{catch_unwind, resume_unwind, AssertUnwindSafe};

use crate::error::Result;

/// The stage an operation is in. The phase fixes the unit of
/// [`Progress::done`] and [`Progress::total`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum ProgressPhase {
    /// Copying one member file. Units: SQLite pages of the source member.
    Copy,
    /// Migrating one staged member to the current format. Units: format steps.
    Migrate,
    /// Checking the copied set. Units: stored objects, chunks, vectors, and KV
    /// entries.
    Verify,
    /// Publishing migrated member files. Units: files.
    Publish,
    /// A code this binding does not know, from a newer native library.
    Unknown(u32),
}

impl ProgressPhase {
    fn from_raw(code: u32) -> Self {
        match code {
            zova_sys::ZOVA_PROGRESS_COPY => Self::Copy,
            zova_sys::ZOVA_PROGRESS_MIGRATE => Self::Migrate,
            zova_sys::ZOVA_PROGRESS_VERIFY => Self::Verify,
            zova_sys::ZOVA_PROGRESS_PUBLISH => Self::Publish,
            _ => Self::Unknown(code),
        }
    }
}

/// The member file a copy or migrate event refers to.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum ProgressMember {
    Main,
    ObjectStore,
    VectorStore,
    GraphStore,
    /// A code this binding does not know, from a newer native library.
    Unknown(u32),
}

impl ProgressMember {
    pub(crate) fn from_raw(code: u32) -> Self {
        match code {
            zova_sys::ZOVA_PROGRESS_MEMBER_MAIN => Self::Main,
            zova_sys::ZOVA_PROGRESS_MEMBER_OBJECT_STORE => Self::ObjectStore,
            zova_sys::ZOVA_PROGRESS_MEMBER_VECTOR_STORE => Self::VectorStore,
            zova_sys::ZOVA_PROGRESS_MEMBER_GRAPH_STORE => Self::GraphStore,
            _ => Self::Unknown(code),
        }
    }
}

/// One progress event. Events for one phase, member and slot keep `total`
/// fixed, never decrease `done`, and end with `done == total`. `member` is
/// `None` for [`ProgressPhase::Verify`] and [`ProgressPhase::Publish`], which
/// cover the whole set.
///
/// Zova forwards the first event of each phase, member and slot,
/// whole-percent changes, and the event that completes the group.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Progress {
    pub phase: ProgressPhase,
    pub member: Option<ProgressMember>,
    /// The bound store's slot ([`crate::Database::list_stores`]), which tells
    /// apart several stores of one kind; 0 for the main database and for the
    /// whole-set phases. A migrated store reports the slot the migrated set
    /// gives it.
    pub slot: u32,
    pub done: u64,
    pub total: u64,
}

impl Progress {
    fn from_raw(raw: &zova_sys::zova_progress) -> Self {
        Self {
            phase: ProgressPhase::from_raw(raw.phase),
            member: (raw.member != zova_sys::ZOVA_PROGRESS_MEMBER_NONE)
                .then(|| ProgressMember::from_raw(raw.member)),
            slot: raw.slot,
            done: raw.done,
            total: raw.total,
        }
    }
}

/// Owns the caller's closure for one synchronous C call.
///
/// Returning [`ControlFlow::Break`] cancels the operation, which then fails
/// with [`crate::Status::Interrupted`]. A panic in the closure also cancels;
/// it is caught at the FFI boundary and resumed once the C call returns.
pub(crate) struct ProgressBridge<'a> {
    callback: &'a mut dyn FnMut(Progress) -> ControlFlow<()>,
    panic: Option<Box<dyn Any + Send>>,
}

impl<'a> ProgressBridge<'a> {
    pub(crate) fn new(callback: &'a mut dyn FnMut(Progress) -> ControlFlow<()>) -> Self {
        Self {
            callback,
            panic: None,
        }
    }

    pub(crate) fn callback(&self) -> zova_sys::zova_progress_fn {
        Some(trampoline)
    }

    /// The `progress_user_data` pointer; valid while `self` is not moved.
    pub(crate) fn user_data(&mut self) -> *mut c_void {
        (self as *mut Self).cast()
    }

    pub(crate) fn finish<T>(self, result: Result<T>) -> Result<T> {
        if let Some(payload) = self.panic {
            resume_unwind(payload);
        }
        result
    }
}

unsafe extern "C" fn trampoline(
    user_data: *mut c_void,
    progress: *const zova_sys::zova_progress,
) -> i32 {
    // SAFETY: user_data is the ProgressBridge passed with this callback, and
    // it outlives the synchronous call that invokes the trampoline.
    let bridge = unsafe { &mut *user_data.cast::<ProgressBridge<'_>>() };
    if bridge.panic.is_some() {
        return 1;
    }
    // SAFETY: Zova passes a valid event pointer for the duration of the call.
    let Some(progress) = (unsafe { progress.as_ref() }).map(Progress::from_raw) else {
        return 0;
    };
    match catch_unwind(AssertUnwindSafe(|| (bridge.callback)(progress))) {
        Ok(ControlFlow::Continue(())) => 0,
        Ok(ControlFlow::Break(())) => 1,
        Err(payload) => {
            bridge.panic = Some(payload);
            1
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn progress(phase: u32, member: u32) -> Progress {
        Progress::from_raw(&zova_sys::zova_progress {
            phase,
            member,
            done: 1,
            total: 2,
            slot: 3,
        })
    }

    #[test]
    fn progress_codes_decode_and_unknown_ones_keep_their_number() {
        for (code, phase) in [
            (0, ProgressPhase::Copy),
            (1, ProgressPhase::Migrate),
            (2, ProgressPhase::Verify),
            (3, ProgressPhase::Publish),
            (77, ProgressPhase::Unknown(77)),
        ] {
            assert_eq!(progress(code, 1).phase, phase);
        }
        for (code, member) in [
            (0, None),
            (1, Some(ProgressMember::Main)),
            (2, Some(ProgressMember::ObjectStore)),
            (3, Some(ProgressMember::VectorStore)),
            (4, Some(ProgressMember::GraphStore)),
            (77, Some(ProgressMember::Unknown(77))),
        ] {
            assert_eq!(progress(0, code).member, member);
        }
    }

    #[test]
    fn an_event_with_unknown_codes_reaches_the_callback() {
        let mut seen = Vec::new();
        let mut callback = |event: Progress| {
            seen.push(event);
            ControlFlow::Break(())
        };
        let mut bridge = ProgressBridge::new(&mut callback);
        let raw = zova_sys::zova_progress {
            phase: 77,
            member: 78,
            done: 1,
            total: 2,
            slot: 3,
        };
        // SAFETY: the bridge and the event outlive the call.
        let stop = unsafe { trampoline(bridge.user_data(), &raw) };
        assert_eq!(stop, 1);
        assert_eq!(seen.len(), 1);
        assert_eq!(seen[0].phase, ProgressPhase::Unknown(77));
        assert_eq!(seen[0].member, Some(ProgressMember::Unknown(78)));
    }
}
