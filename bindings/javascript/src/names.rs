//! Names of the native library's codes, shared by every Zova binding.

/// The name of a code this package does not know, from a newer native
/// library. It keeps the number.
pub(crate) fn unknown_name(code: impl std::fmt::Display) -> String {
    format!("unknown({code})")
}

pub(crate) fn progress_phase(phase: zova::ProgressPhase) -> String {
    match phase {
        zova::ProgressPhase::Copy => "copy",
        zova::ProgressPhase::Migrate => "migrate",
        zova::ProgressPhase::Verify => "verify",
        zova::ProgressPhase::Publish => "publish",
        zova::ProgressPhase::Unknown(code) => return unknown_name(code),
        other => return unknown_name(format_args!("{other:?}")),
    }
    .to_owned()
}

pub(crate) fn progress_member(member: zova::ProgressMember) -> String {
    match member {
        zova::ProgressMember::Main => "main",
        zova::ProgressMember::ObjectStore => "object_store",
        zova::ProgressMember::VectorStore => "vector_store",
        zova::ProgressMember::GraphStore => "graph_store",
        zova::ProgressMember::Unknown(code) => return unknown_name(code),
        other => return unknown_name(format_args!("{other:?}")),
    }
    .to_owned()
}

pub(crate) fn auto_vacuum(mode: zova::AutoVacuum) -> String {
    match mode {
        zova::AutoVacuum::None => "none",
        zova::AutoVacuum::Full => "full",
        zova::AutoVacuum::Incremental => "incremental",
        zova::AutoVacuum::Unknown(code) => return unknown_name(code),
        other => return unknown_name(format_args!("{other:?}")),
    }
    .to_owned()
}

pub(crate) fn index_violation_at(at: zova::IndexViolationAt) -> String {
    match at {
        zova::IndexViolationAt::Early => "early",
        zova::IndexViolationAt::Scan => "scan",
        zova::IndexViolationAt::Late => "late",
        zova::IndexViolationAt::Unknown(code) => return unknown_name(code),
        other => return unknown_name(format_args!("{other:?}")),
    }
    .to_owned()
}

pub(crate) fn index_build_phase(phase: zova::IndexBuildPhase) -> String {
    match phase {
        zova::IndexBuildPhase::Building => "building",
        zova::IndexBuildPhase::Validating => "validating",
        zova::IndexBuildPhase::Finishing => "finishing",
        zova::IndexBuildPhase::Cancelling => "cancelling",
        zova::IndexBuildPhase::Done => "done",
        zova::IndexBuildPhase::Unknown(code) => return unknown_name(code),
        other => return unknown_name(format_args!("{other:?}")),
    }
    .to_owned()
}

pub(crate) fn index_build_state(state: zova::IndexBuildState) -> String {
    match state {
        zova::IndexBuildState::Incomplete => "incomplete",
        zova::IndexBuildState::AwaitingValidation => "awaiting_validation",
        zova::IndexBuildState::Declared => "declared",
        zova::IndexBuildState::CancelInterrupted => "cancel_interrupted",
        zova::IndexBuildState::IndexMissing => "index_missing",
        zova::IndexBuildState::IndexChanged => "index_changed",
        zova::IndexBuildState::Unknown(code) => return unknown_name(code),
        other => return unknown_name(format_args!("{other:?}")),
    }
    .to_owned()
}

pub(crate) fn tracking_expiry(expiry: zova::TrackingExpiry) -> String {
    match expiry {
        zova::TrackingExpiry::KeyBudget => "key_budget",
        zova::TrackingExpiry::ByteBudget => "byte_budget",
        zova::TrackingExpiry::LagLimit => "lag_limit",
        zova::TrackingExpiry::Lease => "lease",
        zova::TrackingExpiry::Unknown(code) => return unknown_name(code),
        other => return unknown_name(format_args!("{other:?}")),
    }
    .to_owned()
}

pub(crate) fn invalidation_reason(reason: zova::InvalidationReason) -> String {
    match reason {
        zova::InvalidationReason::CopyLag => "copy_lag",
        zova::InvalidationReason::Retention => "retention",
        zova::InvalidationReason::Discontinuity => "discontinuity",
        zova::InvalidationReason::Manual => "manual",
        zova::InvalidationReason::Unknown(code) => return unknown_name(code),
        other => return unknown_name(format_args!("{other:?}")),
    }
    .to_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn codes_keep_their_names_and_unknown_ones_their_number() {
        for (value, name) in [
            (zova::ProgressPhase::Copy, "copy"),
            (zova::ProgressPhase::Migrate, "migrate"),
            (zova::ProgressPhase::Verify, "verify"),
            (zova::ProgressPhase::Publish, "publish"),
            (zova::ProgressPhase::Unknown(77), "unknown(77)"),
        ] {
            assert_eq!(progress_phase(value), name);
        }
        for (value, name) in [
            (zova::ProgressMember::Main, "main"),
            (zova::ProgressMember::ObjectStore, "object_store"),
            (zova::ProgressMember::VectorStore, "vector_store"),
            (zova::ProgressMember::GraphStore, "graph_store"),
            (zova::ProgressMember::Unknown(77), "unknown(77)"),
        ] {
            assert_eq!(progress_member(value), name);
        }
        for (value, name) in [
            (zova::AutoVacuum::None, "none"),
            (zova::AutoVacuum::Full, "full"),
            (zova::AutoVacuum::Incremental, "incremental"),
            (zova::AutoVacuum::Unknown(77), "unknown(77)"),
        ] {
            assert_eq!(auto_vacuum(value), name);
        }
        for (value, name) in [
            (zova::IndexViolationAt::Early, "early"),
            (zova::IndexViolationAt::Scan, "scan"),
            (zova::IndexViolationAt::Late, "late"),
            (zova::IndexViolationAt::Unknown(77), "unknown(77)"),
        ] {
            assert_eq!(index_violation_at(value), name);
        }
        for (value, name) in [
            (zova::IndexBuildPhase::Building, "building"),
            (zova::IndexBuildPhase::Validating, "validating"),
            (zova::IndexBuildPhase::Finishing, "finishing"),
            (zova::IndexBuildPhase::Cancelling, "cancelling"),
            (zova::IndexBuildPhase::Done, "done"),
            (zova::IndexBuildPhase::Unknown(77), "unknown(77)"),
        ] {
            assert_eq!(index_build_phase(value), name);
        }
        for (value, name) in [
            (zova::IndexBuildState::Incomplete, "incomplete"),
            (
                zova::IndexBuildState::AwaitingValidation,
                "awaiting_validation",
            ),
            (zova::IndexBuildState::Declared, "declared"),
            (
                zova::IndexBuildState::CancelInterrupted,
                "cancel_interrupted",
            ),
            (zova::IndexBuildState::IndexMissing, "index_missing"),
            (zova::IndexBuildState::IndexChanged, "index_changed"),
            (zova::IndexBuildState::Unknown(77), "unknown(77)"),
        ] {
            assert_eq!(index_build_state(value), name);
        }
        for (value, name) in [
            (zova::TrackingExpiry::KeyBudget, "key_budget"),
            (zova::TrackingExpiry::ByteBudget, "byte_budget"),
            (zova::TrackingExpiry::LagLimit, "lag_limit"),
            (zova::TrackingExpiry::Lease, "lease"),
            (zova::TrackingExpiry::Unknown(77), "unknown(77)"),
        ] {
            assert_eq!(tracking_expiry(value), name);
        }
        for (value, name) in [
            (zova::InvalidationReason::CopyLag, "copy_lag"),
            (zova::InvalidationReason::Retention, "retention"),
            (zova::InvalidationReason::Discontinuity, "discontinuity"),
            (zova::InvalidationReason::Manual, "manual"),
            (zova::InvalidationReason::Unknown(77), "unknown(77)"),
        ] {
            assert_eq!(invalidation_reason(value), name);
        }
    }
}
