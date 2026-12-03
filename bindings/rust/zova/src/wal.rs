//! WAL checkpoint and commit protocol calls over a whole database set.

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

/// Commit protocol of a database set, for [`crate::Database::commit_protocol`]
/// and [`crate::Database::set_commit_protocol`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum CommitProtocol {
    /// Experimental cross-file commit protocol (CWAL). Needs a native library
    /// for Linux or macOS.
    Cwal,
    /// Each member commits on its own SQLite WAL; a transaction that writes
    /// several members is not atomic across them after a crash.
    PlainWal,
}

impl CommitProtocol {
    /// Stable machine-readable name shared by every Zova binding.
    pub fn name(self) -> &'static str {
        match self {
            Self::Cwal => "cwal",
            Self::PlainWal => "plain_wal",
        }
    }

    pub(crate) fn code(self) -> u32 {
        match self {
            Self::Cwal => zova_sys::ZOVA_COMMIT_PROTOCOL_CWAL,
            Self::PlainWal => zova_sys::ZOVA_COMMIT_PROTOCOL_PLAIN_WAL,
        }
    }

    fn from_code(code: u32) -> Option<Self> {
        match code {
            zova_sys::ZOVA_COMMIT_PROTOCOL_CWAL => Some(Self::Cwal),
            zova_sys::ZOVA_COMMIT_PROTOCOL_PLAIN_WAL => Some(Self::PlainWal),
            _ => None,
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

/// The protocol the native library reported, or an error naming a code this
/// binding does not know.
pub(crate) fn commit_protocol_from_code(code: u32) -> crate::Result<CommitProtocol> {
    CommitProtocol::from_code(code).ok_or_else(|| {
        crate::Error::from_status(
            zova_sys::ZOVA_UNSUPPORTED_ZOVA_VERSION,
            Some(format!(
                "unknown commit protocol {code} from the native library"
            )),
        )
    })
}

fn member_from_code(code: u32) -> Option<ProgressMember> {
    match code {
        zova_sys::ZOVA_PROGRESS_MEMBER_MAIN => Some(ProgressMember::Main),
        zova_sys::ZOVA_PROGRESS_MEMBER_OBJECT_STORE => Some(ProgressMember::ObjectStore),
        zova_sys::ZOVA_PROGRESS_MEMBER_VECTOR_STORE => Some(ProgressMember::VectorStore),
        zova_sys::ZOVA_PROGRESS_MEMBER_GRAPH_STORE => Some(ProgressMember::GraphStore),
        _ => None,
    }
}

pub(crate) fn checkpointed_members(
    raw: &zova_sys::zova_checkpoint_result,
) -> Vec<CheckpointedMember> {
    let count = raw.member_count.min(raw.members.len());
    raw.members[..count]
        .iter()
        .filter_map(|entry| {
            Some(CheckpointedMember {
                member: member_from_code(entry.member)?,
                slot: entry.slot,
                busy: entry.busy != 0,
                wal_frames: entry.wal_frames,
                checkpointed_frames: entry.checkpointed_frames,
            })
        })
        .collect()
}
