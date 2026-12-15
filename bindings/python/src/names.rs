//! Names of the native library's codes, shared by every Zova binding.

/// The name of a code this package does not know, from a newer native
/// library. It keeps the number.
pub(crate) fn unknown_name(code: impl std::fmt::Display) -> String {
    format!("unknown({code})")
}

pub(crate) fn progress_phase(phase: zova_rust::ProgressPhase) -> String {
    match phase {
        zova_rust::ProgressPhase::Copy => "copy",
        zova_rust::ProgressPhase::Migrate => "migrate",
        zova_rust::ProgressPhase::Verify => "verify",
        zova_rust::ProgressPhase::Publish => "publish",
        zova_rust::ProgressPhase::Unknown(code) => return unknown_name(code),
        other => return unknown_name(format_args!("{other:?}")),
    }
    .to_owned()
}

pub(crate) fn progress_member(member: zova_rust::ProgressMember) -> String {
    match member {
        zova_rust::ProgressMember::Main => "main",
        zova_rust::ProgressMember::ObjectStore => "object_store",
        zova_rust::ProgressMember::VectorStore => "vector_store",
        zova_rust::ProgressMember::GraphStore => "graph_store",
        zova_rust::ProgressMember::Unknown(code) => return unknown_name(code),
        other => return unknown_name(format_args!("{other:?}")),
    }
    .to_owned()
}

pub(crate) fn auto_vacuum(mode: zova_rust::AutoVacuum) -> String {
    match mode {
        zova_rust::AutoVacuum::None => "none",
        zova_rust::AutoVacuum::Full => "full",
        zova_rust::AutoVacuum::Incremental => "incremental",
        zova_rust::AutoVacuum::Unknown(code) => return unknown_name(code),
        other => return unknown_name(format_args!("{other:?}")),
    }
    .to_owned()
}

pub(crate) fn index_violation_at(at: zova_rust::IndexViolationAt) -> String {
    match at {
        zova_rust::IndexViolationAt::Early => "early",
        zova_rust::IndexViolationAt::Scan => "scan",
        zova_rust::IndexViolationAt::Late => "late",
        zova_rust::IndexViolationAt::Unknown(code) => return unknown_name(code),
        other => return unknown_name(format_args!("{other:?}")),
    }
    .to_owned()
}

pub(crate) fn index_build_phase(phase: zova_rust::IndexBuildPhase) -> String {
    match phase {
        zova_rust::IndexBuildPhase::Building => "building",
        zova_rust::IndexBuildPhase::Validating => "validating",
        zova_rust::IndexBuildPhase::Finishing => "finishing",
        zova_rust::IndexBuildPhase::Cancelling => "cancelling",
        zova_rust::IndexBuildPhase::Done => "done",
        zova_rust::IndexBuildPhase::Unknown(code) => return unknown_name(code),
        other => return unknown_name(format_args!("{other:?}")),
    }
    .to_owned()
}

pub(crate) fn index_build_state(state: zova_rust::IndexBuildState) -> String {
    match state {
        zova_rust::IndexBuildState::Incomplete => "incomplete",
        zova_rust::IndexBuildState::AwaitingValidation => "awaiting_validation",
        zova_rust::IndexBuildState::Declared => "declared",
        zova_rust::IndexBuildState::CancelInterrupted => "cancel_interrupted",
        zova_rust::IndexBuildState::IndexMissing => "index_missing",
        zova_rust::IndexBuildState::IndexChanged => "index_changed",
        zova_rust::IndexBuildState::Unknown(code) => return unknown_name(code),
        other => return unknown_name(format_args!("{other:?}")),
    }
    .to_owned()
}

pub(crate) fn tracking_expiry(expiry: zova_rust::TrackingExpiry) -> String {
    match expiry {
        zova_rust::TrackingExpiry::KeyBudget => "key_budget",
        zova_rust::TrackingExpiry::ByteBudget => "byte_budget",
        zova_rust::TrackingExpiry::LagLimit => "lag_limit",
        zova_rust::TrackingExpiry::Lease => "lease",
        zova_rust::TrackingExpiry::Unknown(code) => return unknown_name(code),
        other => return unknown_name(format_args!("{other:?}")),
    }
    .to_owned()
}

pub(crate) fn invalidation_reason(reason: zova_rust::InvalidationReason) -> String {
    match reason {
        zova_rust::InvalidationReason::CopyLag => "copy_lag",
        zova_rust::InvalidationReason::Retention => "retention",
        zova_rust::InvalidationReason::Discontinuity => "discontinuity",
        zova_rust::InvalidationReason::Manual => "manual",
        zova_rust::InvalidationReason::Unknown(code) => return unknown_name(code),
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
            (zova_rust::ProgressPhase::Copy, "copy"),
            (zova_rust::ProgressPhase::Migrate, "migrate"),
            (zova_rust::ProgressPhase::Verify, "verify"),
            (zova_rust::ProgressPhase::Publish, "publish"),
            (zova_rust::ProgressPhase::Unknown(77), "unknown(77)"),
        ] {
            assert_eq!(progress_phase(value), name);
        }
        for (value, name) in [
            (zova_rust::ProgressMember::Main, "main"),
            (zova_rust::ProgressMember::ObjectStore, "object_store"),
            (zova_rust::ProgressMember::VectorStore, "vector_store"),
            (zova_rust::ProgressMember::GraphStore, "graph_store"),
            (zova_rust::ProgressMember::Unknown(77), "unknown(77)"),
        ] {
            assert_eq!(progress_member(value), name);
        }
        for (value, name) in [
            (zova_rust::AutoVacuum::None, "none"),
            (zova_rust::AutoVacuum::Full, "full"),
            (zova_rust::AutoVacuum::Incremental, "incremental"),
            (zova_rust::AutoVacuum::Unknown(77), "unknown(77)"),
        ] {
            assert_eq!(auto_vacuum(value), name);
        }
        for (value, name) in [
            (zova_rust::IndexViolationAt::Early, "early"),
            (zova_rust::IndexViolationAt::Scan, "scan"),
            (zova_rust::IndexViolationAt::Late, "late"),
            (zova_rust::IndexViolationAt::Unknown(77), "unknown(77)"),
        ] {
            assert_eq!(index_violation_at(value), name);
        }
        for (value, name) in [
            (zova_rust::IndexBuildPhase::Building, "building"),
            (zova_rust::IndexBuildPhase::Validating, "validating"),
            (zova_rust::IndexBuildPhase::Finishing, "finishing"),
            (zova_rust::IndexBuildPhase::Cancelling, "cancelling"),
            (zova_rust::IndexBuildPhase::Done, "done"),
            (zova_rust::IndexBuildPhase::Unknown(77), "unknown(77)"),
        ] {
            assert_eq!(index_build_phase(value), name);
        }
        for (value, name) in [
            (zova_rust::IndexBuildState::Incomplete, "incomplete"),
            (
                zova_rust::IndexBuildState::AwaitingValidation,
                "awaiting_validation",
            ),
            (zova_rust::IndexBuildState::Declared, "declared"),
            (
                zova_rust::IndexBuildState::CancelInterrupted,
                "cancel_interrupted",
            ),
            (zova_rust::IndexBuildState::IndexMissing, "index_missing"),
            (zova_rust::IndexBuildState::IndexChanged, "index_changed"),
            (zova_rust::IndexBuildState::Unknown(77), "unknown(77)"),
        ] {
            assert_eq!(index_build_state(value), name);
        }
        for (value, name) in [
            (zova_rust::TrackingExpiry::KeyBudget, "key_budget"),
            (zova_rust::TrackingExpiry::ByteBudget, "byte_budget"),
            (zova_rust::TrackingExpiry::LagLimit, "lag_limit"),
            (zova_rust::TrackingExpiry::Lease, "lease"),
            (zova_rust::TrackingExpiry::Unknown(77), "unknown(77)"),
        ] {
            assert_eq!(tracking_expiry(value), name);
        }
        for (value, name) in [
            (zova_rust::InvalidationReason::CopyLag, "copy_lag"),
            (zova_rust::InvalidationReason::Retention, "retention"),
            (
                zova_rust::InvalidationReason::Discontinuity,
                "discontinuity",
            ),
            (zova_rust::InvalidationReason::Manual, "manual"),
            (zova_rust::InvalidationReason::Unknown(77), "unknown(77)"),
        ] {
            assert_eq!(invalidation_reason(value), name);
        }
    }
}
