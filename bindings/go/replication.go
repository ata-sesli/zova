package zova

/*
#include <stdlib.h>
#include <string.h>
#include "zova.h"
*/
import "C"

import (
	"sync"
	"time"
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

// toC returns the options in C memory, which the caller frees.
func (options ReplicationOptions) toC() *C.zova_replication_options {
	out := (*C.zova_replication_options)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_replication_options{}))))
	*out = C.zova_replication_options{
		struct_size:           C.uint32_t(unsafe.Sizeof(*out)),
		policy:                C.uint32_t(options.Policy),
		min_cut_interval_ms:   C.uint32_t(options.MinCutIntervalMs),
		copy_lag_limit_bytes:  C.uint64_t(options.CopyLagLimitBytes),
		retention_limit_bytes: C.uint64_t(options.RetentionLimitBytes),
	}
	return out
}

// InvalidationReason says why a replication history was invalidated. A value
// that is none of the constants comes from a newer native library.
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
	// HistoryAdoptionPending: main has not adopted HistoryID yet.
	// Replication state is node-local: an enable or a re-mint names the new
	// history in the node state, and main adopts it later in a commit of its
	// own that never waits (a busy main or a prepared transaction holding it
	// defers it).
	HistoryAdoptionPending bool
	// MainHistoryID is main's own history id, "" when it has none; equal to
	// HistoryID once adopted.
	MainHistoryID string
	// PathAdoptionPending is a mask of store slots whose file the node state
	// routes elsewhere than main's binding row, until main adopts the path.
	PathAdoptionPending uint32
	// OpenPreparedRecords is how many prepared transactions are open, neither
	// committed nor aborted, in the history at LastK (at most 8); not how many
	// are held now, which DB.PreparedTransactions lists.
	OpenPreparedRecords uint32
	// RetiredPreparedSidecars is how many prepare files of resolved
	// transactions wait to be removed.
	RetiredPreparedSidecars uint32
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
// with a new history id, recorded in the set's node-local state, then opens it
// again through the same handle. Main adopts the history id later in a commit
// of its own that never waits (ReplicationStatus.HistoryAdoptionPending).
//
// It needs a read-write handle on a file (StatusReadOnly, StatusMisuse for an
// in-memory database), outside a transaction (StatusObjectTransactionActive),
// no other handle on the set (StatusBusy), and no open statements, object
// writers or readers, subscriptions, fresh build or registered SQL functions
// on this handle (StatusMisuse). Outstanding prepared transactions stay
// prepared and held, and resolve in the new history; if the members of one are
// no longer what it prepared, the call fails with StatusPreparedMemberChanged
// and changes nothing. An enabled set is left as it is.
func (db *DB) EnableReplication(options ReplicationOptions) error {
	cOptions := options.toC()
	defer C.free(unsafe.Pointer(cOptions))
	return db.withLock(func() error {
		request := C.zova_database_enable_replication_request{db: db.ptr, options: cOptions}
		return statusFromDB(db, C.zova_database_enable_replication(&request))
	})
}

// DisableReplication discards the history, removes the protection of the
// member files and returns the set to cwal-2, with the preconditions of
// EnableReplication; StatusBusy while a prepared transaction is outstanding. A
// CWAL set without replication is left as it is.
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
	cOptions := options.toC()
	defer C.free(unsafe.Pointer(cOptions))
	return db.withLock(func() error {
		request := C.zova_database_set_replication_options_request{db: db.ptr, options: cOptions}
		return statusFromDB(db, C.zova_database_set_replication_options(&request))
	})
}

// ReplicationStatus returns the replication status of the set this handle has
// open.
func (db *DB) ReplicationStatus() (ReplicationStatus, error) {
	var status ReplicationStatus
	err := db.withLock(func() error {
		out := (*C.zova_replication_status)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_replication_status{}))))
		out.struct_size = C.uint32_t(unsafe.Sizeof(*out))
		defer C.free(unsafe.Pointer(out))
		request := C.zova_database_replication_status_request{db: db.ptr, out_status: out}
		if err := statusFromDB(db, C.zova_database_replication_status(&request)); err != nil {
			return err
		}
		if out.enabled == 0 {
			return nil
		}
		status = ReplicationStatus{
			Enabled:                 true,
			HistoryID:               C.GoStringN(&out.history_id[0], C.ZOVA_REPLICATION_HISTORY_ID_LEN),
			LastK:                   uint64(out.last_k),
			CopyLagBytes:            uint64(out.copy_lag_bytes),
			RetainedBytes:           uint64(out.retained_bytes),
			ProducerRunning:         out.producer_running != 0,
			Invalidated:             out.invalidated != 0,
			InvalidationReason:      InvalidationReason(out.invalidation_reason),
			InvalidationLastValidK:  uint64(out.invalidation_last_valid_k),
			InvalidationTimeMs:      int64(out.invalidation_time_ms),
			HistoryAdoptionPending:  out.history_adoption_pending != 0,
			PathAdoptionPending:     uint32(out.path_adoption_pending),
			OpenPreparedRecords:     uint32(out.open_prepared_records),
			RetiredPreparedSidecars: uint32(out.retired_prepared_sidecars),
		}
		if out.has_main_history_id != 0 {
			status.MainHistoryID = C.GoStringN(&out.main_history_id[0], C.ZOVA_REPLICATION_HISTORY_ID_LEN)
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
// handle outside a transaction and no other handle or producer on the set
// (StatusBusy). A query still open from before this handle prepared a
// transaction gives StatusBusy too: close it and call again. Outstanding
// prepared transactions stay prepared and held, and resolve in the new
// history; one whose members no longer match fails it with
// StatusPreparedMemberChanged before anything changes.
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

// CommitToken is the cut of a source history that holds every commit
// finished on the set before DB.CommitToken returned it, on any handle. Its
// bytes are portable: store them or send them to another process or
// machine, and wait on them with Standby.Wait on any standby of the same
// history.
type CommitToken [CommitTokenLen]byte

// CommitTokenLen is the length of a CommitToken.
const CommitTokenLen = C.ZOVA_REPLICATION_TOKEN_LEN

// CommitTokenFromBytes returns the token in b. A wrong length, an unknown
// version or nonzero reserved bytes fail with StatusInvalidArgument.
func CommitTokenFromBytes(b []byte) (CommitToken, error) {
	var token CommitToken
	if len(b) != CommitTokenLen {
		return token, newError(StatusInvalidArgument, "a commit token is 64 bytes")
	}
	copy(token[:], b)
	if _, err := token.Position(); err != nil {
		return CommitToken{}, err
	}
	return token, nil
}

// Position returns the history and cut the token names. K 0 means no
// replication envelope is needed yet.
func (t CommitToken) Position() (ReplicationPosition, error) {
	raw := t.toC()
	defer C.free(unsafe.Pointer(raw))
	out := (*C.zova_replication_position)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_replication_position{}))))
	defer C.free(unsafe.Pointer(out))
	if status := C.zova_replication_token_position(raw, out); status != C.ZOVA_OK {
		return ReplicationPosition{}, statusWithMessage(status, "not a valid commit token")
	}
	return positionFromC(out), nil
}

// toC copies the token into C memory, which the caller frees.
func (t CommitToken) toC() *C.zova_replication_token {
	raw := (*C.zova_replication_token)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_replication_token{}))))
	C.memcpy(unsafe.Pointer(&raw.bytes[0]), unsafe.Pointer(&t[0]), CommitTokenLen)
	return raw
}

// CommitToken returns a token for every commit finished on the set so far,
// and every prepare and resolution of a prepared transaction, on any handle.
// It adds no work to commits, and a read-only handle may take one.
// StatusBusy is rare: another process stopped in the middle of a commit. Ask
// again. Inside an open transaction it fails with StatusObjectTransactionActive;
// on a set without replication with StatusMisuse; on an invalidated history with
// StatusReplicationHistoryInvalidated or
// StatusReplicationHistoryDiscontinuity.
func (db *DB) CommitToken() (CommitToken, error) {
	var token CommitToken
	err := db.withLock(func() error {
		out := (*C.zova_replication_token)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_replication_token{}))))
		defer C.free(unsafe.Pointer(out))
		if err := statusFromDB(db, C.zova_database_commit_token(db.ptr, out)); err != nil {
			return err
		}
		C.memcpy(unsafe.Pointer(&token[0]), unsafe.Pointer(&out.bytes[0]), CommitTokenLen)
		return nil
	})
	return token, err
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
		// An envelope holds one cut's pages, so it can exceed 2 GiB, the
		// most C.GoBytes copies.
		envelope = append([]byte{}, unsafe.Slice((*byte)(unsafe.Pointer(buffer.data)), int(buffer.len))...)
		return nil
	})
	return envelope, err
}

// ExportBootstrap writes a bootstrap of the live set to destDir, a directory
// that must not exist yet: the files CreateStandby starts a standby from, at
// the returned cut of the current history. Other handles keep committing
// meanwhile. A non-empty standbyName (1 to 64 bytes) also registers that
// standby for retention at the cut, so the history keeps every envelope after
// it until the standby acknowledges or is forgotten; with an empty name,
// register it with Acknowledge before a later cut starts a new segment. After
// an error the files it wrote are removed. It needs a read-write handle
// (StatusReadOnly) outside a transaction (StatusObjectTransactionActive), on a
// set with replication (StatusMisuse).
func (db *DB) ExportBootstrap(destDir, standbyName string) (ReplicationPosition, error) {
	var position ReplicationPosition
	err := db.withLock(func() error {
		dir, err := cString("destination directory", destDir)
		if err != nil {
			return err
		}
		defer freeCString(dir)
		out := (*C.zova_replication_position)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_replication_position{}))))
		defer C.free(unsafe.Pointer(out))
		request := C.zova_database_export_bootstrap_request{db: db.ptr, dest_dir: dir, out_position: out}
		if standbyName != "" {
			name, err := cString("standby name", standbyName)
			if err != nil {
				return err
			}
			defer freeCString(name)
			request.standby_name = name
		}
		if err := statusFromDB(db, C.zova_database_export_bootstrap(&request)); err != nil {
			return err
		}
		position = positionFromC(out)
		return nil
	})
	return position, err
}

// Acknowledge reports that standby standbyName (1 to 64 bytes) received every
// envelope through received and applied every one through applied. The
// history keeps every envelope after the lowest received position (or export
// registration) of its registered standbys, up to the retention limit under
// the set's policy. Positions only advance; the first acknowledgement of a new
// name registers it (at most 32). Another history:
// StatusReplicationHistoryMismatch; a standby that retention expired, or a
// position whose next envelope is gone: StatusReplicationHistoryUnavailable
// (bootstrap it again, or ForgetStandby); a position past the last cut,
// applied past received, a bad name or a 33rd name: StatusInvalidArgument. It
// needs a read-write handle outside a transaction.
func (db *DB) Acknowledge(standbyName string, received, applied ReplicationPosition) error {
	if len(received.HistoryID) != C.ZOVA_REPLICATION_HISTORY_ID_LEN || len(applied.HistoryID) != C.ZOVA_REPLICATION_HISTORY_ID_LEN {
		return statusWithMessage(C.ZOVA_INVALID_ARGUMENT, "history id must be 32 hexadecimal characters")
	}
	return db.withLock(func() error {
		name, err := cString("standby name", standbyName)
		if err != nil {
			return err
		}
		defer freeCString(name)
		request := C.zova_database_acknowledge_standby_request{db: db.ptr, standby_name: name, received: positionToC(received), applied: positionToC(applied)}
		return statusFromDB(db, C.zova_database_acknowledge_standby(&request))
	})
}

// ForgetStandby stops retaining history for standby standbyName; segments
// only it held are reclaimed. An unknown name is not an error. It needs a
// read-write handle outside a transaction.
func (db *DB) ForgetStandby(standbyName string) error {
	return db.withLock(func() error {
		name, err := cString("standby name", standbyName)
		if err != nil {
			return err
		}
		defer freeCString(name)
		return statusFromDB(db, C.zova_database_forget_standby(db.ptr, name))
	})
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
	message := newCMessage()
	defer freeCMessage(message)
	request := C.zova_producer_run_request{producer: p.ptr, out_error_message: message}
	if status := C.zova_producer_run(&request); status != C.ZOVA_OK {
		return statusWithMessage(status, takeMessage(message))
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
// standby again. A Standby is safe for concurrent use: Wait runs while
// another goroutine receives and applies.
type Standby struct {
	mu  sync.Mutex
	ptr *C.zova_standby
	// Waits in native code; Close and Promote wait for them to leave, and
	// they leave within one wait slice once closing is set.
	waiters int
	closing bool
	idle    *sync.Cond
}

// StandbyPosition selects the position Standby.Wait waits for.
type StandbyPosition uint32

const (
	// StandbyReceived: the envelope is durable in the standby's store.
	StandbyReceived StandbyPosition = C.ZOVA_STANDBY_RECEIVED
	// StandbyApplied: the envelope is applied, and readers see it.
	StandbyApplied StandbyPosition = C.ZOVA_STANDBY_APPLIED
)

// waitSlice bounds each native wait, so that Close and Promote never wait
// longer than this for a blocked Wait.
const waitSlice = 50 * time.Millisecond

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
	standby := &Standby{ptr: *out}
	standby.idle = sync.NewCond(&standby.mu)
	return standby, nil
}

// Close closes the standby handle; a blocked Wait returns an error with
// StatusMisuse. Closing it again returns nil.
func (s *Standby) Close() error {
	if s == nil {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	ptr := s.release()
	if ptr == nil {
		return nil
	}
	if status := C.zova_standby_close(ptr); status != C.ZOVA_OK {
		return statusWithMessage(status, "")
	}
	return nil
}

// release, with s.mu held, refuses new calls, waits for the waits in native
// code to leave, and returns the handle to close (nil if closed).
func (s *Standby) release() *C.zova_standby {
	if s.ptr == nil || s.closing {
		return nil
	}
	s.closing = true
	for s.waiters > 0 {
		s.idle.Wait()
	}
	ptr := s.ptr
	s.ptr = nil
	return ptr
}

func (s *Standby) withLock(fn func() error) error {
	if s == nil {
		return closedError("standby")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ptr == nil || s.closing {
		return closedError("standby")
	}
	return fn()
}

// Wait waits until the standby's which position reaches token, or timeout
// passes (a negative timeout waits without limit; zero checks once), and
// returns whether it was reached. A token of another history fails with
// StatusReplicationHistoryMismatch. A Wait blocked when the standby is
// closed or promoted returns an error with StatusMisuse.
func (s *Standby) Wait(token CommitToken, which StandbyPosition, timeout time.Duration) (bool, error) {
	if s == nil {
		return false, closedError("standby")
	}
	raw := token.toC()
	defer C.free(unsafe.Pointer(raw))
	reached := (*C.uint8_t)(C.calloc(1, 1))
	defer C.free(unsafe.Pointer(reached))
	message := newCMessage()
	defer freeCMessage(message)
	deadline := time.Now().Add(timeout)
	for {
		slice := waitSlice
		if timeout >= 0 {
			slice = min(slice, max(time.Until(deadline), 0))
		}
		s.mu.Lock()
		if s.ptr == nil || s.closing {
			s.mu.Unlock()
			return false, closedError("standby")
		}
		ptr := s.ptr
		s.waiters++
		s.mu.Unlock()
		request := C.zova_standby_wait_request{
			standby:           ptr,
			token:             raw,
			which:             C.uint32_t(which),
			timeout_ms:        C.uint32_t(slice.Milliseconds()),
			out_reached:       reached,
			out_error_message: message,
		}
		status := C.zova_standby_wait(&request)
		s.mu.Lock()
		s.waiters--
		if s.waiters == 0 {
			s.idle.Broadcast()
		}
		s.mu.Unlock()
		if status != C.ZOVA_OK {
			return false, statusWithMessage(status, takeMessage(message))
		}
		if *reached != 0 {
			return true, nil
		}
		if timeout >= 0 && !time.Now().Before(deadline) {
			return false, nil
		}
	}
}

// Promote applies every received envelope, then turns the standby into an
// ordinary writable CWAL set at its path, and returns the last applied
// position of the history it followed. The promoted set does not replicate:
// EnableReplication on it mints a new history. Promote closes the handle
// whatever the result; a blocked Wait returns an error with StatusMisuse.
//
// StatusBusy while a reader has the standby open (nothing changes);
// StatusDestinationExists if <path>-stores exists. After a crash or another
// error, open the standby and promote again; if OpenStandby fails with
// StatusReplicationNeedsBootstrap, the set is already promoted. While a
// promotion runs, OpenStandby fails with StatusBusy. After an interrupted one
// a read-only open of the set fails with StatusCommitSetNeedsRepair, whose
// message says how to finish it.
func (s *Standby) Promote() (ReplicationPosition, error) {
	if s == nil {
		return ReplicationPosition{}, closedError("standby")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	ptr := s.release()
	if ptr == nil {
		return ReplicationPosition{}, closedError("standby")
	}
	message := newCMessage()
	defer freeCMessage(message)
	out := (*C.zova_replication_position)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_replication_position{}))))
	defer C.free(unsafe.Pointer(out))
	request := C.zova_standby_promote_request{
		standby:           ptr,
		out_position:      out,
		out_error_message: message,
	}
	if status := C.zova_standby_promote(&request); status != C.ZOVA_OK {
		return ReplicationPosition{}, statusWithMessage(status, takeMessage(message))
	}
	return positionFromC(out), nil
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

// OpenPreparedRecords returns how many prepared transactions are open,
// neither committed nor aborted, in the history at the applied position (at
// most 8): those that a promotion there leaves in doubt.
func (s *Standby) OpenPreparedRecords() (uint32, error) {
	var count C.uint32_t
	err := s.withLock(func() error {
		if status := C.zova_standby_open_prepared_records(s.ptr, &count); status != C.ZOVA_OK {
			return statusWithMessage(status, "")
		}
		return nil
	})
	return uint32(count), err
}

// OpenPreparedXIDs returns the ids of the prepared transactions
// OpenPreparedRecords counts, ascending. Envelopes received but not applied
// do not count, and Promote applies them first. The list does not show that
// every vote reached the standby: compare its received position with the
// prepares' tokens before a promotion.
func (s *Standby) OpenPreparedXIDs() ([]PreparedXID, error) {
	var result []PreparedXID
	err := s.withLock(func() error {
		var arena cArena
		defer arena.free()
		count := (*C.size_t)(arena.alloc(1, unsafe.Sizeof(C.size_t(0))))
		if status := C.zova_standby_open_prepared_xids(s.ptr, nil, 0, count); status != C.ZOVA_OK {
			return statusWithMessage(status, "")
		}
		capacity := int(*count)
		if capacity == 0 {
			return nil
		}
		// The lock keeps an apply from changing the count between the calls.
		xids := (*C.zova_prepared_xid)(arena.alloc(capacity, unsafe.Sizeof(C.zova_prepared_xid{})))
		if status := C.zova_standby_open_prepared_xids(s.ptr, xids, C.size_t(capacity), count); status != C.ZOVA_OK {
			return statusWithMessage(status, "")
		}
		result = make([]PreparedXID, int(*count))
		for i, xid := range unsafe.Slice(xids, len(result)) {
			C.memcpy(unsafe.Pointer(&result[i][0]), unsafe.Pointer(&xid.bytes[0]), 16)
		}
		return nil
	})
	return result, err
}

func positionFromC(position *C.zova_replication_position) ReplicationPosition {
	return ReplicationPosition{
		HistoryID: C.GoStringN(&position.history_id[0], C.ZOVA_REPLICATION_HISTORY_ID_LEN),
		K:         uint64(position.k),
	}
}

// positionToC converts a position whose HistoryID has the ABI's length.
func positionToC(position ReplicationPosition) C.zova_replication_position {
	raw := C.zova_replication_position{k: C.uint64_t(position.K)}
	for i := 0; i < len(position.HistoryID); i++ {
		raw.history_id[i] = C.char(position.HistoryID[i])
	}
	return raw
}
