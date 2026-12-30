package zova

/*
#include <stdlib.h>
#include <string.h>
#include "zova.h"
*/
import "C"

import (
	"errors"
	"unsafe"
)

// Prepared transactions (2.0 alpha surface, #410): a participant's side of a
// two-phase commit run by an external coordinator, on a CWAL set.
//
// BeginPreparable starts a transaction that declares the members it reads
// and writes; PrepareTransaction makes its changes durable but invisible
// under a coordinator-chosen PreparedXID and ends it. Any writer handle of
// the set, in any process and also after a crash, then resolves it with
// ResolvePrepared.
//
// While a query is open on the handle, a prepare fails with
// StatusObjectTransactionActive: nothing was prepared or changed, and the
// transaction is still open. End the query (a statement that has not returned
// its last row, RETURNING rows that are not all read, an object reader) and
// prepare again, or roll back.
//
// Any other failed prepare was rolled back. StatusInvalidArgument, StatusMisuse,
// StatusReadOnly, StatusBusy, StatusConflict, StatusPreparedIDInUse and
// StatusReplicationStandby mean nothing was prepared (IsDefinitelyNotPrepared). Any other error may follow a prepare
// that became durable: ask PreparedOutcome (from a new handle if this one
// reports StatusCommitSetBroken) and resolve a prepared one as the
// coordinator decides. Ending the local transaction never means that no
// durable prepare exists.
//
// A prepared transaction holds every member it declared, for reading or
// writing. While it holds a member:
//   - A prepared-member write refusal returns ZOVA_BUSY immediately,
//     regardless of the configured busy timeout.
//   - The transaction remains open and may continue operating on other
//     members, subject to normal isolation checks.
//   - Retrying the refused write inside the same OCC transaction is not a
//     valid retry strategy: it returns Busy while the hold exists and
//     Conflict after resolution.
//   - To perform that write, the caller must restart the transaction after
//     resolution.
//   - A prepare-time read-hold refusal is different: it rolls back the
//     transaction and constitutes an immediate no vote.
//
// A prepared transaction's commit delivers no notifications; its durable
// effects, change tracking included, apply with its commit. Ids are never
// reused, also not after ForgetPrepared. A file-level copy of a set with
// prepared transactions refuses read-write opens until they are resolved on
// the original installation. Standbys refuse prepared transactions
// (StatusReplicationStandby).

// PreparedXID is a prepared transaction's 128-bit id, chosen by its
// coordinator. Never all zero, and never reused.
type PreparedXID [16]byte

// PreparedMember is a member a preparable transaction declares: Main, or
// the bound store Name of Kind.
type PreparedMember struct {
	Main bool
	Kind StoreKind
	Name string
}

// PreparedMain is the main database as a PreparedMember.
var PreparedMain = PreparedMember{Main: true}

// PreparedStore is the bound store name of kind as a PreparedMember; an
// empty name is DefaultStoreName.
func PreparedStore(kind StoreKind, name string) PreparedMember {
	return PreparedMember{Kind: kind, Name: name}
}

// PreparableScope lists the members a preparable transaction reads and
// writes. A member it writes is read too. At least one write.
type PreparableScope struct {
	Reads  []PreparedMember
	Writes []PreparedMember
}

// PreparedDecision is a coordinator's decision.
type PreparedDecision uint32

const (
	PreparedCommit PreparedDecision = C.ZOVA_PREPARED_COMMIT
	PreparedAbort  PreparedDecision = C.ZOVA_PREPARED_ABORT
)

// PreparedOutcome is a prepared transaction's outcome. Unknown: never
// prepared, a prepare that failed before it was durable, or a forgotten
// outcome; Prepared: in doubt until resolved.
type PreparedOutcome uint32

const (
	PreparedOutcomeUnknown   PreparedOutcome = C.ZOVA_PREPARED_OUTCOME_UNKNOWN
	PreparedOutcomePrepared  PreparedOutcome = C.ZOVA_PREPARED_OUTCOME_PREPARED
	PreparedOutcomeCommitted PreparedOutcome = C.ZOVA_PREPARED_OUTCOME_COMMITTED
	PreparedOutcomeAborted   PreparedOutcome = C.ZOVA_PREPARED_OUTCOME_ABORTED
)

// PreparedTokenState says whether a prepare or a resolution that succeeded
// came with a replication token.
type PreparedTokenState uint32

const (
	// PreparedTokenNotReplicated: the set has no source history. It never
	// replicated, stopped, or was promoted and not enabled again. There is
	// nothing to wait for.
	PreparedTokenNotReplicated PreparedTokenState = C.ZOVA_PREPARED_TOKEN_NOT_REPLICATED
	// PreparedTokenAvailable: the token covers the operation: wait for it
	// with Standby.Wait, or compare its position. It alone proves no standby
	// receipt and no durability on the source: the envelope it names may not
	// exist yet.
	PreparedTokenAvailable PreparedTokenState = C.ZOVA_PREPARED_TOKEN_AVAILABLE
	// PreparedTokenUnavailable: the set replicates, but no token can be shown
	// to cover the operation. Not a failure or an abort, and no statement
	// about replication: the call's own result stands. DB.CommitToken says
	// why, or gives a token later.
	PreparedTokenUnavailable PreparedTokenState = C.ZOVA_PREPARED_TOKEN_UNAVAILABLE
)

// PreparedToken is the replication token of a prepare or a resolution that
// succeeded. Token is set only when State is PreparedTokenAvailable. One
// returned with an error means nothing.
type PreparedToken struct {
	State PreparedTokenState
	Token CommitToken
}

func preparedTokenFromC(state C.uint32_t, raw *C.zova_replication_token) (PreparedToken, error) {
	// With an error the state must not read as "not replicated".
	token := PreparedToken{State: PreparedTokenUnavailable}
	known, err := decodePreparedTokenState(uint32(state))
	if err != nil {
		return token, err
	}
	token.State = known
	if known == PreparedTokenAvailable {
		C.memcpy(unsafe.Pointer(&token.Token[0]), unsafe.Pointer(&raw.bytes[0]), CommitTokenLen)
	}
	return token, nil
}

// PreparedResolution is what ResolvePrepared recorded: the outcome after
// the call, whether this call recorded it, and the token that covers it. A
// retry's token may be lower than the first call's, or in a newer history.
// An unknown id leaves nothing to cover: PreparedTokenUnavailable, or
// PreparedTokenNotReplicated without a history.
type PreparedResolution struct {
	Outcome  PreparedOutcome
	Recorded bool
	Token    PreparedToken
}

// PreparedTransaction is an outstanding prepared transaction. Installed is
// false for one prepared on another installation of the set (a file-level
// copy), which alone can resolve it.
type PreparedTransaction struct {
	XID       PreparedXID
	Installed bool
}

// IsDefinitelyNotPrepared reports whether a PrepareTransaction error means
// that nothing was prepared. StatusObjectTransactionActive also means that the
// transaction is still open: end the open query and prepare again, or roll
// back. When false, the transaction may be prepared:
// ask PreparedOutcome. It speaks only about the attempt that returned err:
// repeating an uncertain prepare returns StatusMisuse, although the first
// attempt may be durable. Pass it no other call's error: StatusBusy from
// DB.PreparedOutcome is not a no vote.
func IsDefinitelyNotPrepared(err error) bool {
	var zerr *Error
	if !errors.As(err, &zerr) {
		return false
	}
	switch zerr.Status {
	case StatusInvalidArgument, StatusMisuse, StatusReadOnly, StatusBusy, StatusConflict,
		StatusObjectTransactionActive, StatusPreparedIDInUse, StatusReplicationStandby:
		return true
	}
	return false
}

func (a *cArena) preparedMembers(members []PreparedMember) (*C.zova_prepared_member, error) {
	ptr := a.alloc(len(members), unsafe.Sizeof(C.zova_prepared_member{}))
	if ptr == nil {
		return nil, nil
	}
	slots := unsafe.Slice((*C.zova_prepared_member)(ptr), len(members))
	for i, member := range members {
		if member.Main {
			slots[i].member = C.ZOVA_PROGRESS_MEMBER_MAIN
			continue
		}
		slots[i].member = C.uint32_t(member.Kind)
		if member.Name != "" {
			name, err := a.str("store name", member.Name)
			if err != nil {
				return nil, err
			}
			slots[i].name = name
		}
	}
	return (*C.zova_prepared_member)(ptr), nil
}

func (a *cArena) preparedXID(xid PreparedXID) *C.zova_prepared_xid {
	ptr := (*C.zova_prepared_xid)(a.alloc(1, unsafe.Sizeof(C.zova_prepared_xid{})))
	C.memcpy(unsafe.Pointer(&ptr.bytes[0]), unsafe.Pointer(&xid[0]), C.size_t(len(xid)))
	return ptr
}

// BeginPreparable starts a transaction that PrepareTransaction can prepare,
// declaring the members it reads and writes. It waits up to the busy
// timeout for them and never ends in StatusConflict; a call that reaches a
// member outside scope fails. Commit and Rollback end it as usual.
func (db *DB) BeginPreparable(scope PreparableScope) error {
	return db.withLock(func() error {
		var arena cArena
		defer arena.free()
		reads, err := arena.preparedMembers(scope.Reads)
		if err != nil {
			return err
		}
		writes, err := arena.preparedMembers(scope.Writes)
		if err != nil {
			return err
		}
		request := (*C.zova_database_begin_preparable_request)(arena.alloc(1, unsafe.Sizeof(C.zova_database_begin_preparable_request{})))
		request.db = db.ptr
		request.reads = reads
		request.read_count = C.size_t(len(scope.Reads))
		request.writes = writes
		request.write_count = C.size_t(len(scope.Writes))
		return statusFromDB(db, C.zova_database_begin_preparable(request))
	})
}

// PrepareTransaction prepares the open preparable transaction as xid. The
// transaction ends whatever the result, except for
// StatusObjectTransactionActive: a query is open on this handle, nothing
// changed, and the call can be repeated once the query has ended. See
// IsDefinitelyNotPrepared.
//
// It returns the prepare's replication token. A prepare never fails because
// of its token. An *UnknownCodeError means that a newer native library
// returned a token state this binding does not know: the transaction is
// prepared.
func (db *DB) PrepareTransaction(xid PreparedXID) (PreparedToken, error) {
	token := PreparedToken{State: PreparedTokenUnavailable}
	err := db.withLock(func() error {
		var arena cArena
		defer arena.free()
		raw := (*C.zova_replication_token)(arena.alloc(1, unsafe.Sizeof(C.zova_replication_token{})))
		state := (*C.uint32_t)(arena.alloc(1, unsafe.Sizeof(C.uint32_t(0))))
		if err := statusFromDB(db, C.zova_database_prepare_transaction(db.ptr, arena.preparedXID(xid), raw, state)); err != nil {
			return err
		}
		var err error
		token, err = preparedTokenFromC(*state, raw)
		return err
	})
	return token, err
}

// ResolvePrepared records decision for xid and releases its holds. A retry
// returns the recorded outcome with Recorded false, also after the other
// decision. An unknown id records nothing.
//
// Either decision may fail with:
//   - StatusPreparedMemberChanged: an invariant violation, not a retryable
//     conflict. Nothing was applied and the transaction stays prepared and
//     held. An abort fails with it only if the first member the transaction
//     writes, which records the abort, is another store.
//   - StatusCommitSetNeedsRepair: the prepare file of xid is damaged, or gone
//     with no outcome recorded. The transaction stays prepared and held until
//     the file is restored.
//   - StatusBusy: a prepare under xid is still running, or ended during the
//     call, or another transaction held a member this call needs past the
//     busy timeout. This call recorded nothing. Retry; it never proves an
//     outcome.
//   - StatusCantOpen, StatusSQLiteError, StatusCommitSetBroken or another
//     status not named here: the decision may already be recorded. Retry with
//     the same decision, or ask PreparedOutcome, from a new handle after
//     StatusCommitSetBroken.
//
// An *UnknownCodeError means that a newer native library returned a code this
// binding does not know: the call completed. Ask PreparedOutcome. The
// resolution returned with an error means nothing.
func (db *DB) ResolvePrepared(xid PreparedXID, decision PreparedDecision) (PreparedResolution, error) {
	resolution := PreparedResolution{Token: PreparedToken{State: PreparedTokenUnavailable}}
	err := db.withLock(func() error {
		var arena cArena
		defer arena.free()
		out := (*C.zova_prepared_resolution)(arena.alloc(1, unsafe.Sizeof(C.zova_prepared_resolution{})))
		out.struct_size = C.uint32_t(unsafe.Sizeof(*out))
		if err := statusFromDB(db, C.zova_database_resolve_prepared(db.ptr, arena.preparedXID(xid), C.uint32_t(decision), out)); err != nil {
			return err
		}
		outcome, err := decodePreparedOutcome(uint32(out.outcome))
		if err != nil {
			return err
		}
		token, err := preparedTokenFromC(out.token_state, &out.token)
		if err != nil {
			return err
		}
		resolution = PreparedResolution{Outcome: outcome, Recorded: out.recorded != 0, Token: token}
		return nil
	})
	return resolution, err
}

// PreparedOutcome returns the outcome of xid. A read-only handle may ask.
//
// StatusBusy means that there is no answer yet, and is neither vote: a
// prepare under this id is still running, or its process died before it
// finished and this handle could not recover it. A writer handle recovers
// it, waiting up to its busy timeout; a read-only handle never does. Ask
// again, from a writer handle. The outcome returned with an error means
// nothing.
func (db *DB) PreparedOutcome(xid PreparedXID) (PreparedOutcome, error) {
	outcome := PreparedOutcomeUnknown
	err := db.withLock(func() error {
		var arena cArena
		defer arena.free()
		out := (*C.uint32_t)(arena.alloc(1, unsafe.Sizeof(C.uint32_t(0))))
		if err := statusFromDB(db, C.zova_database_prepared_outcome(db.ptr, arena.preparedXID(xid), out)); err != nil {
			return err
		}
		var err error
		outcome, err = decodePreparedOutcome(uint32(*out))
		return err
	})
	return outcome, err
}

// ForgetPrepared deletes the recorded outcome of xid; true when there was
// one. StatusBusy while xid is held: an unresolved prepared transaction is
// never discarded. The id must still never be reused.
//
// On a set that replicates, neither call it nor let the coordinator forget
// its decision before every standby that may be promoted has received the
// resolution's token: one promoted without the resolution still has xid
// prepared. Without a token, see "With replication" in docs/concurrency.md.
func (db *DB) ForgetPrepared(xid PreparedXID) (bool, error) {
	forgotten := false
	err := db.withLock(func() error {
		var arena cArena
		defer arena.free()
		out := (*C.uint8_t)(arena.alloc(1, 1))
		if err := statusFromDB(db, C.zova_database_forget_prepared(db.ptr, arena.preparedXID(xid), out)); err != nil {
			return err
		}
		forgotten = *out != 0
		return nil
	})
	return forgotten, err
}

// PreparedTransactions returns the outstanding prepared transactions of the
// set: the ids a recovering coordinator resolves.
func (db *DB) PreparedTransactions() ([]PreparedTransaction, error) {
	var result []PreparedTransaction
	err := db.withLock(func() error {
		var arena cArena
		defer arena.free()
		count := (*C.size_t)(arena.alloc(1, unsafe.Sizeof(C.size_t(0))))
		for {
			if err := statusFromDB(db, C.zova_database_prepared_list(db.ptr, nil, 0, count)); err != nil {
				return err
			}
			capacity := int(*count)
			if capacity == 0 {
				result = nil
				return nil
			}
			entries := (*C.zova_prepared_transaction)(arena.alloc(capacity, unsafe.Sizeof(C.zova_prepared_transaction{})))
			if err := statusFromDB(db, C.zova_database_prepared_list(db.ptr, entries, C.size_t(capacity), count)); err != nil {
				return err
			}
			// A prepare between the two calls: list again.
			if int(*count) > capacity {
				continue
			}
			slots := unsafe.Slice(entries, int(*count))
			result = make([]PreparedTransaction, len(slots))
			for i, entry := range slots {
				C.memcpy(unsafe.Pointer(&result[i].XID[0]), unsafe.Pointer(&entry.xid.bytes[0]), 16)
				result[i].Installed = entry.installed != 0
			}
			return nil
		}
	})
	return result, err
}
