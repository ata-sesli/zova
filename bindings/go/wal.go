package zova

/*
#include <stdlib.h>
#include "zova.h"
*/
import "C"

import (
	"fmt"
	"unsafe"
)

// CheckpointMode is the SQLite WAL checkpoint mode for Checkpoint. The zero
// value is CheckpointPassive.
type CheckpointMode uint32

const (
	// CheckpointPassive copies as many frames as possible without waiting.
	CheckpointPassive CheckpointMode = C.ZOVA_CHECKPOINT_PASSIVE
	// CheckpointFull waits for writers, then copies every frame unless a
	// reader still needs one.
	CheckpointFull CheckpointMode = C.ZOVA_CHECKPOINT_FULL
	// CheckpointRestart also waits for readers so the next writer restarts
	// the WAL.
	CheckpointRestart CheckpointMode = C.ZOVA_CHECKPOINT_RESTART
	// CheckpointTruncate also truncates the WAL file to zero bytes.
	CheckpointTruncate CheckpointMode = C.ZOVA_CHECKPOINT_TRUNCATE
)

// CommitProtocol is how a database set commits a transaction that writes
// more than one member file. The zero value is not a protocol: SetCommitProtocol
// refuses it with StatusMisuse.
type CommitProtocol uint32

const (
	// CommitProtocolCWAL is the cross-file commit protocol: a
	// transaction that writes several members commits atomically across
	// them.
	CommitProtocolCWAL CommitProtocol = C.ZOVA_COMMIT_PROTOCOL_CWAL
	// CommitProtocolPlainWAL commits each member file on its own SQLite WAL.
	CommitProtocolPlainWAL CommitProtocol = C.ZOVA_COMMIT_PROTOCOL_PLAIN_WAL
)

// String returns the name shared by every Zova binding: "cwal" or
// "plain_wal", or "unknown(N)" for a value that is neither.
func (protocol CommitProtocol) String() string {
	switch protocol {
	case CommitProtocolCWAL:
		return "cwal"
	case CommitProtocolPlainWAL:
		return "plain_wal"
	default:
		return fmt.Sprintf("unknown(%d)", uint32(protocol))
	}
}

// CheckpointedMember reports what Checkpoint did for one member file.
type CheckpointedMember struct {
	Member ProgressMember
	// Slot is the bound store's slot (ListStores), or 0 for the main
	// database.
	Slot uint32
	// Busy is true when another handle kept the checkpoint from finishing.
	Busy bool
	// WALFrames is the number of frames in the WAL file after the
	// checkpoint; 0 when the member is not in WAL mode.
	WALFrames uint64
	// CheckpointedFrames is the number of frames now copied into the
	// database file; 0 when the member is not in WAL mode.
	CheckpointedFrames uint64
}

// Checkpoint runs a WAL checkpoint on every member: the main database
// first, then each attached object, vector and graph store. Members not in WAL mode report zero frames. It fails with
// StatusObjectTransactionActive inside a transaction.
func (db *DB) Checkpoint(mode CheckpointMode) ([]CheckpointedMember, error) {
	// The result lives in C memory: cgo rejects a request holding a Go pointer.
	result := (*C.zova_checkpoint_result)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_checkpoint_result{}))))
	defer C.free(unsafe.Pointer(result))
	err := db.withLock(func() error {
		request := C.zova_database_checkpoint_request{
			db:         db.ptr,
			mode:       C.uint32_t(mode),
			out_result: result,
		}
		return statusFromDB(db, C.zova_database_checkpoint(&request))
	})
	if err != nil {
		return nil, err
	}
	count := int(result.member_count)
	if count > len(result.members) {
		count = len(result.members)
	}
	members := make([]CheckpointedMember, count)
	for i := range members {
		entry := result.members[i]
		members[i] = CheckpointedMember{
			Member:             ProgressMember(entry.member),
			Slot:               uint32(entry.slot),
			Busy:               entry.busy != 0,
			WALFrames:          uint64(entry.wal_frames),
			CheckpointedFrames: uint64(entry.checkpointed_frames),
		}
	}
	return members, nil
}

// CommitProtocol reports the commit protocol of the set this handle has
// open: CommitProtocolCWAL when it uses the cross-file commit protocol,
// otherwise CommitProtocolPlainWAL.
func (db *DB) CommitProtocol() (CommitProtocol, error) {
	var out C.zova_commit_protocol
	err := db.withLock(func() error {
		return statusFromDB(db, C.zova_database_commit_protocol(db.ptr, &out))
	})
	if err != nil {
		return 0, err
	}
	return decodeCommitProtocol(uint32(out))
}

// IsReadOnly reports whether this handle cannot write: it was opened
// read-only, or a read-write open found the database on read-only media, in
// a directory this process cannot write in, or with its main file not
// writable, and opened it read-only. Writes then fail with StatusReadOnly.
func (db *DB) IsReadOnly() (bool, error) {
	var out C.uint8_t
	err := db.withLock(func() error {
		return statusFromDB(db, C.zova_database_is_read_only(db.ptr, &out))
	})
	if err != nil {
		return false, err
	}
	return out != 0, nil
}

// SetCommitProtocol switches the set this handle has open to protocol, then
// opens it again through the same handle. Only libraries for
// Linux and macOS support it; others (Windows) fail with
// StatusUnsupportedZovaVersion for either protocol. A set already in protocol
// returns nil without any change. CommitProtocolCWAL first switches every
// member to WAL mode; CommitProtocolPlainWAL leaves every member in WAL mode.
// Any other value fails with StatusMisuse.
//
// It needs a read-write handle on a file (StatusReadOnly, StatusMisuse for an
// in-memory database), outside a transaction (StatusObjectTransactionActive),
// no other handle on the set (StatusBusy), and
// no open statements, object writers or readers, subscriptions, fresh build or
// registered SQL functions on this handle (StatusMisuse): register SQL
// functions after switching. A replication-enabled set stays in CWAL
// (StatusMisuse): disable replication first. A busy timeout set after open
// returns to the value the handle was opened with.
//
// With CWAL, a transaction that writes several members commits atomically
// across them, and one read sees every member at one commit. Open detects a
// CWAL set, so opening it needs no option. It admits 64 read-write handles at
// once (the next read-write open fails with StatusBusy), and read-only opens
// are unlimited.
// Do not open a member file with another SQLite library in the same process:
// closing that connection releases this process's POSIX locks on the file,
// including CWAL's. A call that needs a member fenced by a failed cross-file
// commit, when recovery could not clear the fence, fails with
// StatusCommitSetBroken (roll back and retry; the next transaction recovers
// it), a set that cannot be repaired safely with StatusCommitSetNeedsRepair, and a
// member file that another open set owns with StatusMemberOwned.
func (db *DB) SetCommitProtocol(protocol CommitProtocol) error {
	return db.withLock(func() error {
		request := C.zova_database_set_commit_protocol_request{
			db:       db.ptr,
			protocol: C.uint32_t(protocol),
		}
		return statusFromDB(db, C.zova_database_set_commit_protocol(&request))
	})
}
