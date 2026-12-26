package zova

/*
#include <stdlib.h>
#include "zova.h"
*/
import "C"

import "unsafe"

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
