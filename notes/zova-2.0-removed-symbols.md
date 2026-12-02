# Zova 2.0: removed and renamed symbols

This note lists every public symbol that Zova 2.0 removes or renames, for the
2.0 release notes and migration guide (#306). Each section names the issue
that made the change. There are no deprecated aliases: code that uses a
removed symbol no longer compiles or links.

## #292: journal-mode API removed, plain WAL named `plain_wal`

A database set no longer offers a journal-mode choice. Its commit protocol is
either the cross-file commit protocol (CWAL) or plain WAL, set with
`setCommitProtocol` and reported by a new `commitProtocol` getter in every
native surface. Switching to CWAL now puts every member in WAL mode itself, so
it no longer needs a journal-mode call first. The browser package keeps its
internal journal mode and exposes neither call.

### Zig (`zova` package)

| Removed or changed | Replacement |
| --- | --- |
| `JournalMode` (`delete`, `truncate`, `persist`, `memory`, `wal`, `off`) | none |
| `JournalModeMember` | none |
| `JournalModeReport` (with `members()` and `uniform()`) | none |
| `Database.setJournalMode` | `Database.setCommitProtocol(.cwal)` switches every member to WAL |
| `Database.journalModes` | `Database.commitProtocol` |
| `CreateOptions.journal_mode` | none |
| `CheckpointedMember.journal_mode` | none |
| `Database.CommitProtocol.none` | `Database.CommitProtocol.plain_wal` |

### C ABI (`include/zova.h`)

| Removed or changed | Replacement |
| --- | --- |
| `zova_journal_mode` and `ZOVA_JOURNAL_MODE_DELETE`, `_TRUNCATE`, `_PERSIST`, `_MEMORY`, `_WAL`, `_OFF` | none |
| `ZOVA_JOURNAL_MAX_MEMBERS` | `ZOVA_CHECKPOINT_MAX_MEMBERS` (same value, 4) |
| `zova_journal_mode_member` | none |
| `zova_journal_mode_report` | none |
| `zova_database_set_journal_mode_request`, `zova_database_set_journal_mode` | `zova_database_set_commit_protocol` with `ZOVA_COMMIT_PROTOCOL_CWAL` |
| `zova_database_journal_modes_request`, `zova_database_journal_modes` | `zova_database_commit_protocol(zova_database *db, zova_commit_protocol *out)` |
| `zova_checkpointed_member.journal_mode` | none; the struct is now `{member, busy, wal_frames, checkpointed_frames}`, 24 bytes instead of 32 |
| `ZOVA_COMMIT_PROTOCOL_NONE = 0` | `ZOVA_COMMIT_PROTOCOL_PLAIN_WAL = 2` |

`ZOVA_COMMIT_PROTOCOL_CWAL` stays 1. `zova_database_set_commit_protocol` now
returns `ZOVA_MISUSE` for 0 and every other undefined value (1.x returned
`ZOVA_INVALID_ARGUMENT` for undefined values and accepted 0 as NONE).

### Rust (`zova`, `zova-sys`)

| Removed or changed | Replacement |
| --- | --- |
| `zova::JournalMode` | none |
| `zova::JournalModeMember` | none |
| `Database::set_journal_mode`, `SharedDatabase::set_journal_mode` | `set_commit_protocol(CommitProtocol::Cwal)` |
| `Database::journal_modes`, `SharedDatabase::journal_modes` | `commit_protocol() -> Result<CommitProtocol>` |
| `CheckpointedMember::journal_mode` | none |
| `CommitProtocol::None` (and its `Default` impl) | `CommitProtocol::PlainWal`; `CommitProtocol` has no default |
| `CommitProtocol::name()` returning `"none"` | returns `"plain_wal"` |
| `zova_sys`: every C symbol in the C ABI table above | as above |

### Python (`zova`)

| Removed or changed | Replacement |
| --- | --- |
| `zova.JournalModeMember` | none |
| `Database.set_journal_mode` | `Database.set_commit_protocol("cwal")` |
| `Database.journal_modes` | `Database.commit_protocol` property (`"cwal"` or `"plain_wal"`) |
| `CheckpointedMember.journal_mode` | none |
| `set_commit_protocol("none")` | `set_commit_protocol("plain_wal")`; `"none"` raises `ValueError` |

### Go (`zova`)

| Removed or changed | Replacement |
| --- | --- |
| `JournalMode` and `JournalModeDelete`, `JournalModeTruncate`, `JournalModePersist`, `JournalModeMemory`, `JournalModeWAL`, `JournalModeOff` | none |
| `JournalModeMember` | none |
| `(*DB).SetJournalMode` | `(*DB).SetCommitProtocol(CommitProtocolCWAL)` |
| `(*DB).JournalModes` | `(*DB).CommitProtocol() (CommitProtocol, error)` |
| `CheckpointedMember.JournalMode` | none |
| `CommitProtocolNone` | `CommitProtocolPlainWAL`; the zero value of `CommitProtocol` is no longer a protocol |

### JavaScript and TypeScript (`@zova/...` Node package)

| Removed or changed | Replacement |
| --- | --- |
| `JournalModeName`, `JournalModeMember` types | none |
| `Database.setJournalMode`, `AsyncDatabase.setJournalMode` | `setCommitProtocol("cwal")` |
| `Database.journalModes`, `AsyncDatabase.journalModes` | `commitProtocol()` (`"cwal"` or `"plain_wal"`), on both classes |
| `CheckpointedMember.journalMode` | none |
| `CommitProtocolName` value `"none"` | `"plain_wal"` |

### CLI (`zova info`, `zova stats`, `zova doctor`)

| Removed or changed | Replacement |
| --- | --- |
| text `journal_modes: main=... ...` and `journal_modes_uniform: ...` (info, doctor) | info: `commit_protocol: cwal` or `commit_protocol: plain_wal` |
| JSON `"journal_modes": {"uniform": ..., "members": [...]}` (info, doctor) | info: `"commit_protocol": "cwal"` or `"plain_wal"` |
| text `journal_bytes` and JSON `files.journal_bytes` (info, stats) | none; `wal_bytes` stays |

The `wal_bound_set` warning key stays.
