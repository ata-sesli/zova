package zova

/*
#include <stdlib.h>
#include "zova.h"
*/
import "C"

import "unsafe"

// StoreRole names the data a bound store holds for a main database.
//
// A main database can bind up to 30 stores, several of each role. Each store
// has a name, unique within its role, matching [a-z][a-z0-9_]{0,31}; the
// methods without a name use the store named DefaultStoreName. While no store
// of a role is bound, that role's data lives in the main database; once one is,
// the calls of that role on the DB go to its default store
// (StatusBoundStoreNotFound when it has none), and StoreView reaches the
// others.
type StoreRole uint32

// StoreKind is the kind of a bound store; the same type as StoreRole.
type StoreKind = StoreRole

// DefaultStoreName names the store that calls naming no store use.
const DefaultStoreName = "default"

const (
	StoreRoleObject StoreRole = C.ZOVA_PROGRESS_MEMBER_OBJECT_STORE
	StoreRoleVector StoreRole = C.ZOVA_PROGRESS_MEMBER_VECTOR_STORE
	StoreRoleGraph  StoreRole = C.ZOVA_PROGRESS_MEMBER_GRAPH_STORE
)

// BoundStoreInfo describes the store bound for one role. Path is recorded as
// given at bind time, so a relative path resolves against the opening
// process's current directory.
type BoundStoreInfo struct {
	Path       string
	StoreID    string
	BoundSetID string
	Epoch      uint64
}

// StoreEntry describes one bound store, from ListStores or DropLostStores.
type StoreEntry struct {
	Role StoreRole
	Name string
	// Slot is the store's slot, from 1 to 30.
	Slot uint32
	// Path is recorded as given at bind time.
	Path string
}

// SplitStoreCounts reports the rows SplitStore moved into the new store. Only
// the counts of the split role are set.
type SplitStoreCounts struct {
	Objects           uint64
	Chunks            uint64
	ManifestRows      uint64
	VectorCollections uint64
	Vectors           uint64
	Graphs            uint64
	Nodes             uint64
	Edges             uint64
}

// CreateStore creates an empty store file for role at path, which must end in
// .zova and must not exist (StatusDestinationExists).
func CreateStore(role StoreRole, path string) error {
	cPath, err := cString("store path", path)
	if err != nil {
		return err
	}
	defer freeCString(cPath)

	message := newCMessage()
	defer freeCMessage(message)
	request := C.zova_database_create_store_request{
		path:              cPath,
		member:            C.uint32_t(role),
		out_error_message: message,
	}
	status := C.zova_database_create_store(&request)
	return statusWithMessage(status, takeMessage(message))
}

// StoreMove is the new file of a bound store, for RelocateStores.
type StoreMove struct {
	Role StoreRole
	// Name is the store's name. Empty means DefaultStoreName.
	Name string
	// Path is recorded as given.
	Path string
}

// RelocateStores saves the new paths of bound stores whose files were moved or
// renamed, so that the CWAL set whose main file is path opens again. moves must
// have every store that is missing, and no other handle may have the set open
// (StatusBusy after busyTimeoutMS). No file is moved, copied or deleted; a
// store's -wal file, or -zwal with replication enabled, must be beside its new
// file if it has one. A second call with the same moves changes nothing.
//
// The present path of a store accepts a file that was changed or replaced
// outside Zova. Every such store must be in moves, and none may have a WAL
// with commits beside it: StatusCommitSetNeedsRepair otherwise, whose
// message says what to do.
//
// It returns the indexes of the moves whose file nothing shows to be the newest
// copy of its store. An older copy that only commits of that store alone
// followed is not refused, and those commits are then missing.
//
// It fails with StatusBoundStoreInvalid when a file is not the store the set
// has bound, StatusBoundStoreExists when another copy is at the recorded path,
// StatusCommitSetNeedsRepair when commits were left behind there, a crash
// interrupted a commit or a file is an older copy, StatusReplicationStandby for
// a standby, and StatusMigrationRequired for a set that does not use CWAL.
func RelocateStores(path string, moves []StoreMove, busyTimeoutMS uint32) ([]int, error) {
	cPath, err := cString("database path", path)
	if err != nil {
		return nil, err
	}
	defer freeCString(cPath)
	cMoves, freeMoves, err := newCMoves(moves)
	if err != nil {
		return nil, err
	}
	defer freeMoves()

	message := newCMessage()
	defer freeCMessage(message)
	unproven := (*C.uint32_t)(C.calloc(1, C.sizeof_uint32_t))
	defer C.free(unsafe.Pointer(unproven))
	request := C.zova_database_relocate_stores_request{
		path:              cPath,
		moves:             cMoves,
		moves_len:         C.size_t(len(moves)),
		busy_timeout_ms:   C.uint32_t(busyTimeoutMS),
		out_unproven:      unproven,
		out_error_message: message,
	}
	status := C.zova_database_relocate_stores(&request)
	if err := statusWithMessage(status, takeMessage(message)); err != nil {
		return nil, err
	}
	return unprovenIndexes(moves, unproven), nil
}

// newCMoves copies moves into C memory, the array too: it holds pointers to C
// strings. free frees all of it.
func newCMoves(moves []StoreMove) (cMoves *C.zova_store_move, free func(), err error) {
	size := C.size_t(max(len(moves), 1)) * C.sizeof_zova_store_move
	cMoves = (*C.zova_store_move)(C.calloc(1, size))
	targets := unsafe.Slice(cMoves, len(moves))
	free = func() {
		for i := range targets {
			freeCString(targets[i].name)
			freeCString(targets[i].path)
		}
		C.free(unsafe.Pointer(cMoves))
	}
	for i := range moves {
		targets[i].member = C.uint32_t(moves[i].Role)
		if moves[i].Name != "" {
			if targets[i].name, err = cString("store name", moves[i].Name); err != nil {
				free()
				return nil, nil, err
			}
		}
		if targets[i].path, err = cString("store path", moves[i].Path); err != nil {
			free()
			return nil, nil, err
		}
	}
	return cMoves, free, nil
}

func unprovenIndexes(moves []StoreMove, unproven *C.uint32_t) []int {
	var indexes []int
	for i := range moves {
		if uint32(*unproven)>>i&1 != 0 {
			indexes = append(indexes, i)
		}
	}
	return indexes
}

// LostStore names a bound store whose file is lost, for DropLostStores.
type LostStore struct {
	Role StoreRole
	// Name is the store's name. Empty means DefaultStoreName.
	Name string
}

// DropLostStoresOptions are the options of DropLostStores.
type DropLostStoresOptions struct {
	// ConfirmDataLoss must be true: all data of the stores is given up for
	// good.
	ConfirmDataLoss bool
	// BusyTimeoutMS is how long to wait until no other handle has the set open.
	BusyTimeoutMS uint32
	// Prepared has the coordinator's decision for each prepared transaction
	// that is in the way.
	Prepared []PreparedChoice
	// Moves has the present files of stores that are not lost but were moved,
	// renamed or changed outside Zova, under the rules of RelocateStores.
	Moves []StoreMove
}

// PreparedChoice is the coordinator's decision for one prepared transaction.
type PreparedChoice struct {
	XID      PreparedXID
	Decision PreparedDecision
}

// DroppedStores is the result of DropLostStores.
type DroppedStores struct {
	// Stores has the removed stores with their recorded paths.
	Stores []StoreEntry
	// Unproven has the indexes of the Moves whose file nothing shows to be the
	// newest copy of its store, as from RelocateStores.
	Unproven []int
}

// DropLostStores removes bound stores whose files are lost from the CWAL set
// whose main file is path, so that the set opens again without them. All data
// of the stores is given up for good, so the call fails with
// StatusInvalidArgument unless ConfirmDataLoss is set. A backup made before the
// loss is better; a file that was only moved needs RelocateStores instead.
//
// stores must have every store that has no file, and no other handle may have
// the set open (StatusBusy). A store that was only moved goes into Moves, and
// its new path is saved in the same commit. The stores go in one commit: a call
// that ended before it can be made again, and after it fails with
// StatusBoundStoreNotFound. References to the stores elsewhere in the set stay,
// and past commits that also wrote them are no longer whole.
//
// Prepared must have a decision for each prepared transaction that wrote a lost
// store, holds main, or holds a store whose newest commit over several files
// wrote a lost store; otherwise the call fails with StatusBusy and names them.
// The same commit carries the decisions out. Of a committed transaction it
// keeps only what that wrote outside the lost stores.
//
// It fails with StatusBoundStoreExists when a file is at a store's recorded
// path, StatusInvalidArgument for a decision against the recorded outcome or
// for an unknown transaction, StatusCommitSetNeedsRepair when a crash
// interrupted a commit that a store in Moves lacks and its file could be an
// older copy, StatusReplicationStandby for a standby, and
// StatusMigrationRequired for a set that does not use CWAL. The history of a
// replication source is interrupted and must be minted again, also when the
// call fails while it removes the stores, but not when it is refused.
func DropLostStores(path string, stores []LostStore, options DropLostStoresOptions) (DroppedStores, error) {
	var dropped DroppedStores
	cPath, err := cString("database path", path)
	if err != nil {
		return dropped, err
	}
	defer freeCString(cPath)

	// The array holds pointers to C strings, so it is in C memory as well.
	size := C.size_t(max(len(stores), 1)) * C.sizeof_zova_lost_store
	cStores := (*C.zova_lost_store)(C.calloc(1, size))
	defer C.free(unsafe.Pointer(cStores))
	for i := range stores {
		target := &unsafe.Slice(cStores, len(stores))[i]
		target.member = C.uint32_t(stores[i].Role)
		if stores[i].Name != "" {
			if target.name, err = cString("store name", stores[i].Name); err != nil {
				return dropped, err
			}
			defer freeCString(target.name)
		}
	}
	cMoves, freeMoves, err := newCMoves(options.Moves)
	if err != nil {
		return dropped, err
	}
	defer freeMoves()
	size = C.size_t(max(len(options.Prepared), 1)) * C.sizeof_zova_prepared_choice
	cPrepared := (*C.zova_prepared_choice)(C.calloc(1, size))
	defer C.free(unsafe.Pointer(cPrepared))
	for i, choice := range options.Prepared {
		target := &unsafe.Slice(cPrepared, len(options.Prepared))[i]
		*(*PreparedXID)(unsafe.Pointer(&target.xid)) = choice.XID
		target.decision = C.uint32_t(choice.Decision)
	}

	message := newCMessage()
	defer freeCMessage(message)
	list := newCStoreList()
	defer freeCStoreList(list)
	unproven := (*C.uint32_t)(C.calloc(1, C.sizeof_uint32_t))
	defer C.free(unsafe.Pointer(unproven))
	request := C.zova_database_drop_lost_stores_request{
		path:              cPath,
		stores:            cStores,
		stores_len:        C.size_t(len(stores)),
		busy_timeout_ms:   C.uint32_t(options.BusyTimeoutMS),
		prepared:          cPrepared,
		prepared_len:      C.size_t(len(options.Prepared)),
		moves:             cMoves,
		moves_len:         C.size_t(len(options.Moves)),
		out_list:          list,
		out_unproven:      unproven,
		out_error_message: message,
	}
	if options.ConfirmDataLoss {
		request.confirm_data_loss = 1
	}
	status := C.zova_database_drop_lost_stores(&request)
	if err := statusWithMessage(status, takeMessage(message)); err != nil {
		return dropped, err
	}
	dropped.Stores, err = storeEntries(list)
	dropped.Unproven = unprovenIndexes(options.Moves, unproven)
	return dropped, err
}

// BindStore binds the store file at path as the default store of role. The
// path is recorded as given. It fails with StatusBoundStoreExists when that
// store, or that file, is already bound, and, for the first store of a role,
// while the main database still holds data of that role (SplitStore moves it
// instead); and with StatusBoundStoreLimit when 30 stores are bound.
//
// BindStore, SplitStore and UnbindStore need a read-write handle
// (StatusReadOnly) outside a transaction (StatusObjectTransactionActive),
// under either commit protocol, with or without replication.
// Changing an object store also needs no open object writers or readers
// (StatusMisuse).
func (db *DB) BindStore(role StoreRole, path string) error {
	return db.bindStore(role, nil, path)
}

// BindNamedStore is BindStore for the store name of role. An invalid name
// fails with StatusInvalidArgument.
func (db *DB) BindNamedStore(role StoreRole, name, path string) error {
	cName, err := cString("store name", name)
	if err != nil {
		return err
	}
	defer freeCString(cName)
	return db.bindStore(role, cName, path)
}

func (db *DB) bindStore(role StoreRole, name *C.char, path string) error {
	cPath, err := cString("store path", path)
	if err != nil {
		return err
	}
	defer freeCString(cPath)

	return db.withLock(func() error {
		request := C.zova_database_bind_store_request{
			db:     db.ptr,
			member: C.uint32_t(role),
			path:   cPath,
			name:   name,
		}
		return statusFromDB(db, C.zova_database_bind_store(&request))
	})
}

// SplitStore creates a store file at path, moves the main database's data of
// role into it in one transaction, and binds it as the default store of role.
// It fails with StatusBoundStoreExists when role already has a store.
func (db *DB) SplitStore(role StoreRole, path string) (SplitStoreCounts, error) {
	return db.splitStore(role, nil, path)
}

// SplitNamedStore is SplitStore into a store named name.
func (db *DB) SplitNamedStore(role StoreRole, name, path string) (SplitStoreCounts, error) {
	cName, err := cString("store name", name)
	if err != nil {
		return SplitStoreCounts{}, err
	}
	defer freeCString(cName)
	return db.splitStore(role, cName, path)
}

func (db *DB) splitStore(role StoreRole, name *C.char, path string) (SplitStoreCounts, error) {
	cPath, err := cString("store path", path)
	if err != nil {
		return SplitStoreCounts{}, err
	}
	defer freeCString(cPath)

	// The result lives in C memory: cgo rejects a request holding a Go pointer.
	result := (*C.zova_split_store_result)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_split_store_result{}))))
	defer C.free(unsafe.Pointer(result))
	err = db.withLock(func() error {
		request := C.zova_database_split_store_request{
			db:         db.ptr,
			member:     C.uint32_t(role),
			path:       cPath,
			out_result: result,
			name:       name,
		}
		return statusFromDB(db, C.zova_database_split_store(&request))
	})
	if err != nil {
		return SplitStoreCounts{}, err
	}
	return SplitStoreCounts{
		Objects:           uint64(result.objects),
		Chunks:            uint64(result.chunks),
		ManifestRows:      uint64(result.manifest_rows),
		VectorCollections: uint64(result.vector_collections),
		Vectors:           uint64(result.vectors),
		Graphs:            uint64(result.graphs),
		Nodes:             uint64(result.nodes),
		Edges:             uint64(result.edges),
	}, nil
}

// UnbindStore removes the binding of the default store of role
// (StatusBoundStoreNotFound when there is none). The store file is left as it
// is.
func (db *DB) UnbindStore(role StoreRole) error {
	return db.unbindStore(role, nil)
}

// UnbindNamedStore is UnbindStore for the store name of role.
func (db *DB) UnbindNamedStore(role StoreRole, name string) error {
	cName, err := cString("store name", name)
	if err != nil {
		return err
	}
	defer freeCString(cName)
	return db.unbindStore(role, cName)
}

func (db *DB) unbindStore(role StoreRole, name *C.char) error {
	return db.withLock(func() error {
		request := C.zova_database_unbind_store_request{
			db:     db.ptr,
			member: C.uint32_t(role),
			name:   name,
		}
		return statusFromDB(db, C.zova_database_unbind_store(&request))
	})
}

// BoundStore reports the default store of role, or nil when there is none.
func (db *DB) BoundStore(role StoreRole) (*BoundStoreInfo, error) {
	return db.boundStore(role, nil)
}

// NamedStore reports the store name of role, or nil when there is none.
func (db *DB) NamedStore(role StoreRole, name string) (*BoundStoreInfo, error) {
	cName, err := cString("store name", name)
	if err != nil {
		return nil, err
	}
	defer freeCString(cName)
	return db.boundStore(role, cName)
}

func (db *DB) boundStore(role StoreRole, name *C.char) (*BoundStoreInfo, error) {
	info := (*C.zova_bound_store_info)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_bound_store_info{}))))
	defer func() {
		C.zova_bound_store_info_free(info)
		C.free(unsafe.Pointer(info))
	}()
	found := false
	err := db.withLock(func() error {
		request := C.zova_database_bound_store_info_request{
			db:       db.ptr,
			member:   C.uint32_t(role),
			out_info: info,
			name:     name,
		}
		status := C.zova_database_bound_store_info(&request)
		if status == C.ZOVA_BOUND_STORE_NOT_FOUND {
			return nil
		}
		found = true
		return statusFromDB(db, status)
	})
	if err != nil || !found {
		return nil, err
	}
	return &BoundStoreInfo{
		Path:       cStringN(info.path, info.path_len),
		StoreID:    cStringN(info.store_id, info.store_id_len),
		BoundSetID: cStringN(info.bound_set_id, info.bound_set_id_len),
		Epoch:      uint64(info.epoch),
	}, nil
}

// ListStores reports every bound store, ordered by slot, read from one
// snapshot.
func (db *DB) ListStores() ([]StoreEntry, error) {
	list := newCStoreList()
	defer freeCStoreList(list)
	err := db.withLock(func() error {
		request := C.zova_database_list_stores_request{
			db:       db.ptr,
			out_list: list,
		}
		return statusFromDB(db, C.zova_database_list_stores(&request))
	})
	if err != nil {
		return nil, err
	}
	return storeEntries(list)
}

func newCStoreList() *C.zova_store_list {
	return (*C.zova_store_list)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_store_list{}))))
}

func freeCStoreList(list *C.zova_store_list) {
	C.zova_store_list_free(list)
	C.free(unsafe.Pointer(list))
}

func storeEntries(list *C.zova_store_list) ([]StoreEntry, error) {
	if list.len == 0 {
		return []StoreEntry{}, nil
	}
	items := unsafe.Slice(list.items, int(list.len))
	stores := make([]StoreEntry, len(items))
	for i := range items {
		role, err := decodeStoreRole(uint32(items[i].member))
		if err != nil {
			return nil, err
		}
		stores[i] = StoreEntry{
			Role: role,
			Name: cStringN(items[i].name, items[i].name_len),
			Slot: uint32(items[i].slot),
			Path: cStringN(items[i].path, items[i].path_len),
		}
	}
	return stores, nil
}

// StoreView is one bound store of a database, from DB.StoreView. Objects,
// Vectors or Graphs, whichever matches the store's kind, gives that kind's
// calls; the others fail with StatusMisuse. The view shares its database's
// connection, and its transaction calls act on that database, so one
// transaction can span main and several stores. Calls fail with
// StatusBoundStoreNotFound once the store is unbound. Close the view when
// done; closing the database closes its views.
type StoreView struct {
	db   *DB
	kind StoreKind
}

// ObjectStoreView has the object calls of one object store, from
// StoreView.Objects.
type ObjectStoreView struct{ db *DB }

// VectorStoreView has the vector calls of one vector store, from
// StoreView.Vectors.
type VectorStoreView struct{ db *DB }

// GraphStoreView has the graph calls of one graph store, from
// StoreView.Graphs.
type GraphStoreView struct{ db *DB }

// StoreView returns a view of the bound store name of kind
// (StatusBoundStoreNotFound when there is none); see StoreView.
func (db *DB) StoreView(kind StoreKind, name string) (*StoreView, error) {
	view, err := db.storeView(kind, name)
	if err != nil {
		return nil, err
	}
	return &StoreView{db: view, kind: kind}, nil
}

// Kind returns the kind of the view's store.
func (v *StoreView) Kind() StoreKind { return v.kind }

// Objects returns the object calls of an object store.
func (v *StoreView) Objects() (*ObjectStoreView, error) {
	if err := v.expect(StoreRoleObject); err != nil {
		return nil, err
	}
	return &ObjectStoreView{db: v.db}, nil
}

// Vectors returns the vector calls of a vector store.
func (v *StoreView) Vectors() (*VectorStoreView, error) {
	if err := v.expect(StoreRoleVector); err != nil {
		return nil, err
	}
	return &VectorStoreView{db: v.db}, nil
}

// Graphs returns the graph calls of a graph store.
func (v *StoreView) Graphs() (*GraphStoreView, error) {
	if err := v.expect(StoreRoleGraph); err != nil {
		return nil, err
	}
	return &GraphStoreView{db: v.db}, nil
}

// Begin calls DB.Begin on the view's database.
func (v *StoreView) Begin() error { return v.db.Begin() }

// BeginImmediate calls DB.BeginImmediate on the view's database.
func (v *StoreView) BeginImmediate() error { return v.db.BeginImmediate() }

// Commit calls DB.Commit on the view's database.
func (v *StoreView) Commit() error { return v.db.Commit() }

// Rollback calls DB.Rollback on the view's database.
func (v *StoreView) Rollback() error { return v.db.Rollback() }

// Close releases the view. The database stays open.
func (v *StoreView) Close() error { return v.db.Close() }

func (v *StoreView) expect(kind StoreKind) error {
	if v.kind == kind {
		return nil
	}
	return statusWithMessage(C.ZOVA_MISUSE, "the view is of another store kind")
}

// storeView opens the C view handle as a DB that StoreView wraps.
func (db *DB) storeView(kind StoreKind, name string) (*DB, error) {
	cName, err := cString("store name", name)
	if err != nil {
		return nil, err
	}
	defer freeCString(cName)

	if db == nil {
		return nil, closedError("database")
	}
	db.mu.Lock()
	defer db.mu.Unlock()
	if db.closed || db.ptr == nil {
		return nil, closedError("database")
	}
	if db.parent != nil {
		return nil, statusWithMessage(C.ZOVA_MISUSE, "a store view has no store views")
	}
	out := (**C.zova_database)(C.malloc(C.size_t(unsafe.Sizeof(uintptr(0)))))
	if out == nil {
		return nil, statusWithMessage(C.ZOVA_OUT_OF_MEMORY, "")
	}
	defer C.free(unsafe.Pointer(out))
	*out = nil
	if err := statusFromDB(db, C.zova_database_store_view(db.ptr, C.uint32_t(kind), cName, out)); err != nil {
		return nil, err
	}
	view := &DB{
		ptr:        *out,
		parent:     db,
		statements: make(map[*Stmt]struct{}),
		writers:    make(map[*ObjectWriter]struct{}),
		readers:    make(map[*ObjectReader]struct{}),
		subs:       make(map[*Subscription]struct{}),
	}
	if db.views == nil {
		db.views = make(map[*DB]struct{})
	}
	db.views[view] = struct{}{}
	return view, nil
}
