package zova

/*
#include <stdlib.h>
#include <string.h>
#include "zova.h"
*/
import "C"

import (
	"sync"
	"unsafe"
)

// ReplicationPolicy is what a replication-enabled source does when a standby
// falls behind its limits. The zero value is ReplicationPolicyInvalidate.
type ReplicationPolicy uint32

const (
	// ReplicationPolicyInvalidate invalidates the history: standbys must be
	// created again from a bootstrap.
	ReplicationPolicyInvalidate ReplicationPolicy = C.ZOVA_REPLICATION_POLICY_INVALIDATE
	// ReplicationPolicyRetain keeps the history and lets it grow.
	ReplicationPolicyRetain ReplicationPolicy = C.ZOVA_REPLICATION_POLICY_RETAIN
	// ReplicationPolicyBackpressure refuses writes with
	// StatusReplicationBackpressure until the producer catches up.
	ReplicationPolicyBackpressure ReplicationPolicy = C.ZOVA_REPLICATION_POLICY_BACKPRESSURE
)

// ReplicationOptions are the options of EnableReplication. The zero value
// selects the invalidate policy and the default limits.
type ReplicationOptions struct {
	// Policy 0 selects ReplicationPolicyInvalidate.
	Policy ReplicationPolicy
	// CopyLagLimitBytes 0 selects the default limit.
	CopyLagLimitBytes uint64
	// RetentionLimitBytes 0 selects the default limit.
	RetentionLimitBytes uint64
}

// ReplicationPosition is envelope K of a replication history.
type ReplicationPosition struct {
	// HistoryID is 32 lowercase hexadecimal characters.
	HistoryID string
	// K is the last envelope number; 0 at the start of a history.
	K uint64
}

// StandbyPositions are a standby's received and applied positions.
type StandbyPositions struct {
	// Received: every envelope through here is durable in the standby's store.
	Received ReplicationPosition
	// Applied: every envelope through here is applied.
	Applied ReplicationPosition
}

// EnableReplication switches the CWAL set this handle has open to replication
// (commit protocol cwal-2-repl) with a new history id, then opens it again
// through the same handle. The preconditions are those of SetCommitProtocol;
// a plain WAL set fails with StatusMisuse (enable CWAL first). An enabled set
// is left as it is. Only libraries for Linux and macOS support it; others fail
// with StatusUnsupportedZovaVersion.
func (db *DB) EnableReplication(options ReplicationOptions) error {
	return db.withLock(func() error {
		request := C.zova_database_enable_replication_request{
			db: db.ptr,
			options: C.zova_replication_options{
				policy:                C.uint32_t(options.Policy),
				copy_lag_limit_bytes:  C.uint64_t(options.CopyLagLimitBytes),
				retention_limit_bytes: C.uint64_t(options.RetentionLimitBytes),
			},
		}
		return statusFromDB(db, C.zova_database_enable_replication(&request))
	})
}

// DisableReplication discards the history, removes the protection of the
// member files and returns the set to cwal-2, with the preconditions of
// EnableReplication. A CWAL set without replication is left as it is.
func (db *DB) DisableReplication() error {
	return db.withLock(func() error {
		return statusFromDB(db, C.zova_database_disable_replication(db.ptr))
	})
}

// Standby is a replication standby: a replica of a replication-enabled set,
// written only through this handle. Ordinary handles open its main path
// read-only; a read-write open fails with StatusReplicationStandby. One
// handle per standby (StatusBusy). After an error from Receive or Apply other
// than the replication statuses they document, close the handle and open the
// standby again. A Standby is safe for concurrent use.
type Standby struct {
	mu  sync.Mutex
	ptr *C.zova_standby
}

// CreateStandby creates a standby at path from a bootstrap directory: a
// position file and <slot>.zova for each member at that position. path, its
// -wal and -shm, and <path>-standby must not exist (StatusDestinationExists).
// A missing or invalid bootstrap fails with StatusReplicationNeedsBootstrap
// or StatusReplicationEnvelopeCorrupt.
func CreateStandby(path, bootstrapDir string) error {
	cPath, err := cString("standby path", path)
	if err != nil {
		return err
	}
	defer freeCString(cPath)
	cBootstrap, err := cString("bootstrap directory", bootstrapDir)
	if err != nil {
		return err
	}
	defer freeCString(cBootstrap)
	message := newCMessage()
	defer freeCMessage(message)
	request := C.zova_standby_create_request{
		path:              cPath,
		bootstrap_dir:     cBootstrap,
		out_error_message: message,
	}
	if status := C.zova_standby_create(&request); status != C.ZOVA_OK {
		return statusWithMessage(status, takeMessage(message))
	}
	return nil
}

// OpenStandby opens the standby at path, running replica recovery and the
// redo of received envelopes. A missing or invalid sidecar fails with
// StatusReplicationNeedsBootstrap.
func OpenStandby(path string) (*Standby, error) {
	cPath, err := cString("standby path", path)
	if err != nil {
		return nil, err
	}
	defer freeCString(cPath)
	message := newCMessage()
	defer freeCMessage(message)
	out := (**C.zova_standby)(C.calloc(1, C.size_t(unsafe.Sizeof((*C.zova_standby)(nil)))))
	defer C.free(unsafe.Pointer(out))
	request := C.zova_standby_open_request{
		path:              cPath,
		out_standby:       out,
		out_error_message: message,
	}
	if status := C.zova_standby_open(&request); status != C.ZOVA_OK {
		return nil, statusWithMessage(status, takeMessage(message))
	}
	return &Standby{ptr: *out}, nil
}

// Close closes the standby handle. Closing it again returns nil.
func (s *Standby) Close() error {
	if s == nil {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ptr == nil {
		return nil
	}
	status := C.zova_standby_close(s.ptr)
	s.ptr = nil
	if status != C.ZOVA_OK {
		return statusWithMessage(status, "")
	}
	return nil
}

func (s *Standby) withLock(fn func() error) error {
	if s == nil {
		return closedError("standby")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ptr == nil {
		return closedError("standby")
	}
	return fn()
}

// Receive makes one envelope durable and advances the received position.
// Envelopes must arrive in order: a gap fails with
// StatusReplicationEnvelopeOutOfOrder, another history with
// StatusReplicationHistoryMismatch, invalid bytes with
// StatusReplicationEnvelopeCorrupt. A repeat of a received envelope changes
// nothing.
func (s *Standby) Receive(envelope []byte) error {
	return s.withLock(func() error {
		var data unsafe.Pointer
		if len(envelope) != 0 {
			data = C.CBytes(envelope)
			defer C.free(data)
		}
		message := newCMessage()
		defer freeCMessage(message)
		request := C.zova_standby_receive_request{
			standby:           s.ptr,
			data:              (*C.uint8_t)(data),
			len:               C.size_t(len(envelope)),
			out_error_message: message,
		}
		if status := C.zova_standby_receive(&request); status != C.ZOVA_OK {
			return statusWithMessage(status, takeMessage(message))
		}
		return nil
	})
}

// Apply applies up to maxEnvelopes received envelopes in order, each
// atomically; 0 applies every received envelope. It returns how many it
// applied.
func (s *Standby) Apply(maxEnvelopes uint64) (uint64, error) {
	var applied uint64
	err := s.withLock(func() error {
		message := newCMessage()
		defer freeCMessage(message)
		out := (*C.uint64_t)(C.calloc(1, C.size_t(unsafe.Sizeof(C.uint64_t(0)))))
		defer C.free(unsafe.Pointer(out))
		request := C.zova_standby_apply_request{
			standby:           s.ptr,
			max_envelopes:     C.uint64_t(maxEnvelopes),
			out_applied:       out,
			out_error_message: message,
		}
		if status := C.zova_standby_apply(&request); status != C.ZOVA_OK {
			return statusWithMessage(status, takeMessage(message))
		}
		applied = uint64(*out)
		return nil
	})
	return applied, err
}

// Positions returns the received and applied positions.
func (s *Standby) Positions() (StandbyPositions, error) {
	var positions StandbyPositions
	err := s.withLock(func() error {
		var received, applied C.zova_replication_position
		if status := C.zova_standby_positions(s.ptr, &received, &applied); status != C.ZOVA_OK {
			return statusWithMessage(status, "")
		}
		positions.Received = positionFromC(&received)
		positions.Applied = positionFromC(&applied)
		return nil
	})
	return positions, err
}

func positionFromC(position *C.zova_replication_position) ReplicationPosition {
	return ReplicationPosition{
		HistoryID: C.GoStringN(&position.history_id[0], C.ZOVA_REPLICATION_HISTORY_ID_LEN),
		K:         uint64(position.k),
	}
}
