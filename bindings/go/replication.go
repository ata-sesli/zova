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

// ReplicationOptions are the options of EnableReplication and
// SetReplicationOptions. The zero value selects the invalidate policy and the
// default limits.
type ReplicationOptions struct {
	// Policy 0 selects ReplicationPolicyInvalidate.
	Policy ReplicationPolicy
	// CopyLagLimitBytes 0 selects the default limit.
	CopyLagLimitBytes uint64
	// RetentionLimitBytes 0 selects the default limit.
	RetentionLimitBytes uint64
	// MinCutIntervalMs is the producer's minimum time between cuts in
	// milliseconds; commits within it share one envelope. 0 selects the
	// default (50 ms).
	MinCutIntervalMs uint32
}

func (options ReplicationOptions) toC() C.zova_replication_options {
	return C.zova_replication_options{
		policy:                C.uint32_t(options.Policy),
		min_cut_interval_ms:   C.uint32_t(options.MinCutIntervalMs),
		copy_lag_limit_bytes:  C.uint64_t(options.CopyLagLimitBytes),
		retention_limit_bytes: C.uint64_t(options.RetentionLimitBytes),
	}
}

// InvalidationReason says why a replication history was invalidated.
type InvalidationReason uint32

const (
	// InvalidationReasonNone: the history is not invalidated.
	InvalidationReasonNone InvalidationReason = C.ZOVA_REPLICATION_REASON_NONE
	// InvalidationReasonCopyLag: the copy lag reached its limit under
	// ReplicationPolicyInvalidate.
	InvalidationReasonCopyLag InvalidationReason = C.ZOVA_REPLICATION_REASON_COPY_LAG
	// InvalidationReasonRetention: the retained history reached its limit.
	InvalidationReasonRetention InvalidationReason = C.ZOVA_REPLICATION_REASON_RETENTION
	// InvalidationReasonDiscontinuity: a member file changed outside Zova.
	InvalidationReasonDiscontinuity InvalidationReason = C.ZOVA_REPLICATION_REASON_DISCONTINUITY
	// InvalidationReasonManual: RemintHistory gave up a valid history.
	InvalidationReasonManual InvalidationReason = C.ZOVA_REPLICATION_REASON_MANUAL
)

// ReplicationStatus is the replication status of a set. On a set without
// replication Enabled is false and every other field is zero.
type ReplicationStatus struct {
	Enabled bool
	// HistoryID is 32 lowercase hexadecimal characters ("" when not enabled).
	HistoryID string
	// LastK is the last envelope durable in the history; 0 before the first
	// cut.
	LastK uint64
	// CopyLagBytes are committed bytes not yet copied into the history.
	CopyLagBytes uint64
	// RetainedBytes are the bytes the history retains.
	RetainedBytes uint64
	// ProducerRunning: a producer holds the set's producer lease.
	ProducerRunning bool
	// Invalidated, with the reason, the last valid envelope and the time of
	// the invalidation in Unix milliseconds (one-second precision).
	Invalidated            bool
	InvalidationReason     InvalidationReason
	InvalidationLastValidK uint64
	InvalidationTimeMs     int64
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
			db:      db.ptr,
			options: options.toC(),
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

// SetReplicationOptions replaces the policy and limits of the
// replication-enabled set this handle has open, durably; every handle of the
// set applies them from its next write or checkpoint. A set without
// replication fails with StatusMisuse.
func (db *DB) SetReplicationOptions(options ReplicationOptions) error {
	return db.withLock(func() error {
		request := C.zova_database_set_replication_options_request{db: db.ptr, options: options.toC()}
		return statusFromDB(db, C.zova_database_set_replication_options(&request))
	})
}

// ReplicationStatus returns the replication status of the set this handle has
// open.
func (db *DB) ReplicationStatus() (ReplicationStatus, error) {
	var status ReplicationStatus
	err := db.withLock(func() error {
		out := (*C.zova_replication_status)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_replication_status{}))))
		defer C.free(unsafe.Pointer(out))
		request := C.zova_database_replication_status_request{db: db.ptr, out_status: out}
		if err := statusFromDB(db, C.zova_database_replication_status(&request)); err != nil {
			return err
		}
		if out.enabled == 0 {
			return nil
		}
		status = ReplicationStatus{
			Enabled:                true,
			HistoryID:              C.GoStringN(&out.history_id[0], C.ZOVA_REPLICATION_HISTORY_ID_LEN),
			LastK:                  uint64(out.last_k),
			CopyLagBytes:           uint64(out.copy_lag_bytes),
			RetainedBytes:          uint64(out.retained_bytes),
			ProducerRunning:        out.producer_running != 0,
			Invalidated:            out.invalidated != 0,
			InvalidationReason:     InvalidationReason(out.invalidation_reason),
			InvalidationLastValidK: uint64(out.invalidation_last_valid_k),
			InvalidationTimeMs:     int64(out.invalidation_time_ms),
		}
		return nil
	})
	return status, err
}

// RemintHistory gives up the current history and starts a new one with a new
// history id. It is the way out of StatusReplicationHistoryDiscontinuity and
// of an invalidation; a valid history is given up too (reason
// InvalidationReasonManual). Existing standbys cannot continue against the new
// history and must be created again from a bootstrap. It needs a read-write
// handle outside a transaction, and no other handle or producer on the set
// (StatusBusy).
func (db *DB) RemintHistory() error {
	return db.withLock(func() error {
		return statusFromDB(db, C.zova_database_remint_history(db.ptr))
	})
}

// HistoryPosition returns the history id and the last cut (K 0 before the
// first). A set without replication fails with StatusMisuse.
func (db *DB) HistoryPosition() (ReplicationPosition, error) {
	var position ReplicationPosition
	err := db.withLock(func() error {
		out := (*C.zova_replication_position)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_replication_position{}))))
		defer C.free(unsafe.Pointer(out))
		if err := statusFromDB(db, C.zova_database_history_position(db.ptr, out)); err != nil {
			return err
		}
		position = positionFromC(out)
		return nil
	})
	return position, err
}

// ReadEnvelope returns envelope k of history historyID: opaque bytes to ship
// to a standby. Not cut yet: StatusReplicationEnvelopeNotReady; no longer
// retained: StatusReplicationHistoryUnavailable; another history:
// StatusReplicationHistoryMismatch; an invalidated history:
// StatusReplicationHistoryInvalidated or StatusReplicationHistoryDiscontinuity.
// historyID must be 32 hexadecimal characters (StatusInvalidArgument).
func (db *DB) ReadEnvelope(historyID string, k uint64) ([]byte, error) {
	if len(historyID) != C.ZOVA_REPLICATION_HISTORY_ID_LEN {
		return nil, statusWithMessage(C.ZOVA_INVALID_ARGUMENT, "history id must be 32 hexadecimal characters")
	}
	var envelope []byte
	err := db.withLock(func() error {
		buffer := newCBuffer()
		defer freeCBuffer(buffer)
		request := C.zova_database_read_envelope_request{db: db.ptr, k: C.uint64_t(k), out_buffer: buffer}
		for i := 0; i < len(historyID); i++ {
			request.history_id[i] = C.char(historyID[i])
		}
		if err := statusFromDB(db, C.zova_database_read_envelope(&request)); err != nil {
			return err
		}
		envelope = C.GoBytes(unsafe.Pointer(buffer.data), C.int(buffer.len))
		return nil
	})
	return envelope, err
}

// ProducerOptions are the options of OpenProducer.
type ProducerOptions struct {
	// MinCutIntervalMs overrides the set's minimum time between cuts for this
	// producer; 0 uses the set's.
	MinCutIntervalMs uint32
}

// Producer is the producer of a replication-enabled set: it cuts every new
// commit into envelopes of the set's history, which ReadEnvelope returns. One
// producer per set (StatusBusy); the lease of a producer that died is taken
// over by the next OpenProducer. Run blocks until Stop; Stop and Close are
// safe from other goroutines. The producer keeps the set open, so enabling,
// disabling or reminting waits until it is closed.
type Producer struct {
	// Run holds mu shared for its whole call, like Stop; Close takes it
	// exclusively, after stopping Run.
	mu  sync.RWMutex
	ptr *C.zova_producer
}

// OpenProducer opens the replication-enabled set at path as its producer, with
// a read-write handle of its own. A set without replication fails with
// StatusMisuse.
func OpenProducer(path string, options ProducerOptions) (*Producer, error) {
	cPath, err := cString("database path", path)
	if err != nil {
		return nil, err
	}
	defer freeCString(cPath)
	message := newCMessage()
	defer freeCMessage(message)
	out := (**C.zova_producer)(C.calloc(1, C.size_t(unsafe.Sizeof((*C.zova_producer)(nil)))))
	defer C.free(unsafe.Pointer(out))
	request := C.zova_producer_open_request{
		path:                cPath,
		min_cut_interval_ms: C.uint32_t(options.MinCutIntervalMs),
		out_producer:        out,
		out_error_message:   message,
	}
	if status := C.zova_producer_open(&request); status != C.ZOVA_OK {
		return nil, statusWithMessage(status, takeMessage(message))
	}
	return &Producer{ptr: *out}, nil
}

// Run cuts commits into envelopes until Stop or Close, then returns nil. It
// fails with StatusReplicationHistoryInvalidated or
// StatusReplicationHistoryDiscontinuity once the history is invalidated, or
// with the error of a failed cut. A second concurrent Run fails with
// StatusMisuse.
func (p *Producer) Run() error {
	if p == nil {
		return closedError("producer")
	}
	p.mu.RLock()
	defer p.mu.RUnlock()
	if p.ptr == nil {
		return closedError("producer")
	}
	if status := C.zova_producer_run(p.ptr); status != C.ZOVA_OK {
		return statusWithMessage(status, "")
	}
	return nil
}

// Stop makes Run return; also before it starts.
func (p *Producer) Stop() {
	if p == nil {
		return
	}
	p.mu.RLock()
	defer p.mu.RUnlock()
	if p.ptr != nil {
		C.zova_producer_stop(p.ptr)
	}
}

// Close stops Run, waits for it to return, then releases the producer lease
// and closes the handle. Closing it again returns nil.
func (p *Producer) Close() error {
	if p == nil {
		return nil
	}
	p.Stop()
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.ptr == nil {
		return nil
	}
	status := C.zova_producer_close(p.ptr)
	p.ptr = nil
	if status != C.ZOVA_OK {
		return statusWithMessage(status, "")
	}
	return nil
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
