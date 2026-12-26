//! WAL checkpoint calls over a whole database set.

use crate::progress::ProgressMember;

/// SQLite WAL checkpoint mode for [`crate::Database::checkpoint`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
#[non_exhaustive]
pub enum CheckpointMode {
    /// Copy as many frames as possible without waiting for readers or writers.
    #[default]
    Passive,
    /// Wait for writers, then copy every frame unless a reader still needs one.
    Full,
    /// As `Full`, then wait for readers so the next writer restarts the WAL.
    Restart,
    /// As `Restart`, then truncate the WAL file to zero bytes.
    Truncate,
}

impl CheckpointMode {
    pub(crate) fn code(self) -> u32 {
        match self {
            Self::Passive => zova_sys::ZOVA_CHECKPOINT_PASSIVE,
            Self::Full => zova_sys::ZOVA_CHECKPOINT_FULL,
            Self::Restart => zova_sys::ZOVA_CHECKPOINT_RESTART,
            Self::Truncate => zova_sys::ZOVA_CHECKPOINT_TRUNCATE,
        }
    }
}

/// What [`crate::Database::checkpoint`] did for one member file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CheckpointedMember {
    pub member: ProgressMember,
    /// The bound store's slot, or 0 for the main database.
    pub slot: u32,
    /// The checkpoint could not finish because another handle held a lock.
    pub busy: bool,
    /// Frames in the WAL file after the checkpoint; 0 when not in WAL mode.
    pub wal_frames: u64,
    /// Frames now copied into the database file; 0 when not in WAL mode.
    pub checkpointed_frames: u64,
}

pub(crate) fn checkpointed_members(
    raw: &zova_sys::zova_checkpoint_result,
) -> Vec<CheckpointedMember> {
    let count = raw.member_count.min(raw.members.len());
    raw.members[..count]
        .iter()
        .map(|entry| CheckpointedMember {
            member: ProgressMember::from_raw(entry.member),
            slot: entry.slot,
            busy: entry.busy != 0,
            wal_frames: entry.wal_frames,
            checkpointed_frames: entry.checkpointed_frames,
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The checkpoint already ran, so a member of an unknown kind is
    /// reported, neither dropped nor an error.
    #[test]
    fn a_checkpointed_member_of_an_unknown_kind_is_reported() {
        // SAFETY: the result holds integers only.
        let mut raw: zova_sys::zova_checkpoint_result = unsafe { std::mem::zeroed() };
        raw.member_count = 3;
        for (index, code) in [1, 77, 4].into_iter().enumerate() {
            raw.members[index].member = code;
            raw.members[index].slot = index as u32;
            raw.members[index].wal_frames = 9;
        }
        let members = checkpointed_members(&raw);
        assert_eq!(
            members
                .iter()
                .map(|m| (m.member, m.slot))
                .collect::<Vec<_>>(),
            [
                (ProgressMember::Main, 0),
                (ProgressMember::Unknown(77), 1),
                (ProgressMember::GraphStore, 2),
            ]
        );
        assert!(members.iter().all(|m| m.wal_frames == 9));
    }
}
