package zova

/*
#include <stdlib.h>
#include "zova.h"
*/
import "C"

import "unsafe"

// StoreRole names the data a bound store holds for a main database.
type StoreRole uint32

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

// BindStore binds the store file at path for role, or replaces the store
// already bound for it. The path is recorded as given. A first bind fails with
// StatusBoundStoreExists while the main database still holds data of that
// role; SplitStore moves it instead.
//
// BindStore, SplitStore and UnbindStore need a read-write handle
// (StatusReadOnly) outside a transaction (StatusObjectTransactionActive) on a
// set whose commit protocol is CommitProtocolPlainWAL (StatusMisuse). Changing the
// object store also needs no open object writers or readers (StatusMisuse).
func (db *DB) BindStore(role StoreRole, path string) error {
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
		}
		return statusFromDB(db, C.zova_database_bind_store(&request))
	})
}

// SplitStore creates a store file at path, moves the main database's data of
// role into it in one transaction, and binds it. It fails with
// StatusBoundStoreExists when role is already bound.
func (db *DB) SplitStore(role StoreRole, path string) (SplitStoreCounts, error) {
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

// UnbindStore removes the binding of role (StatusBoundStoreNotFound when there
// is none). The store file is left as it is.
func (db *DB) UnbindStore(role StoreRole) error {
	return db.withLock(func() error {
		request := C.zova_database_unbind_store_request{
			db:     db.ptr,
			member: C.uint32_t(role),
		}
		return statusFromDB(db, C.zova_database_unbind_store(&request))
	})
}

// BoundStore reports the store bound for role, or nil when there is none.
func (db *DB) BoundStore(role StoreRole) (*BoundStoreInfo, error) {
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
