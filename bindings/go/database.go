package zova

/*
#include <stdlib.h>
#include "zova.h"
*/
import "C"

import (
	"sync"
	"unsafe"
)

// DB owns one Zova database handle.
//
// DB serializes calls with an internal mutex. Open multiple DB handles to the
// same file for parallel work and let SQLite locking decide concurrency.
type DB struct {
	mu         sync.Mutex
	ptr        *C.zova_database
	closed     bool
	statements map[*Stmt]struct{}
	writers    map[*ObjectWriter]struct{}
	readers    map[*ObjectReader]struct{}
	subs       map[*Subscription]struct{}

	// seekableReaders is created lazily by DB.ObjectSeekableReader.
	seekableReaders map[*ObjectSeekableReader]struct{}
	// freshBuilds is created lazily by DB.BeginFreshBuild.
	freshBuilds map[*FreshBuild]struct{}
	// indexBuilds is created lazily by the online index build calls.
	indexBuilds map[*IndexBuild]struct{}

	// pool is set for a handle checked out of a Pool: Close hands it back
	// and returns its token to poolTokens.
	pool       *Pool
	poolTokens chan struct{}

	// parent is set for a store view (DB.StoreView); views holds a handle's
	// open views, closed with it. Locks go parent first, then view.
	parent *DB
	views  map[*DB]struct{}
}

// OpenOptions controls optional behavior for opening an existing .zova file.
type OpenOptions struct {
	ReadOnly      bool
	BusyTimeoutMS uint32
}

// BackupOptions controls backup behavior.
//
// The zero value verifies the copied destination after backup. Set NoVerify to
// skip that validation.
type BackupOptions struct {
	NoVerify bool
	// StoreFiles copies every bound store into its own file beside the
	// destination, "<stem>.<kind>s.<name>.zova", so each store file keeps
	// every table in it. Without it, a set whose stores are all named
	// "default" is copied into one file, and the copy fails with
	// StatusMisuse when a store file holds a table Zova does not own.
	StoreFiles bool
}

// CompactOptions controls compact-copy behavior.
//
// The zero value verifies the compact destination after copying. Set NoVerify
// to skip that validation.
type CompactOptions struct {
	NoVerify bool
	// StoreFiles copies every bound store into its own file beside the
	// destination, "<stem>.<kind>s.<name>.zova", so each store file keeps
	// every table in it. Without it, a set whose stores are all named
	// "default" is copied into one file, and the copy fails with
	// StatusMisuse when a store file holds a table Zova does not own.
	StoreFiles bool
}

// RestoreOptions controls restore behavior.
//
// The zero value verifies the restored destination after copying. Set NoVerify
// to skip that validation.
type RestoreOptions struct {
	NoVerify bool
	// StoreFiles copies every bound store into its own file beside the
	// destination, "<stem>.<kind>s.<name>.zova", so each store file keeps
	// every table in it. Without it, a set whose stores are all named
	// "default" is copied into one file, and the copy fails with
	// StatusMisuse when a store file holds a table Zova does not own.
	// RestoreBackupToMemory holds every store inline and fails with
	// StatusInvalidArgument when it is set.
	StoreFiles bool
}

// MigrateOptions controls storage-format migration behavior.
//
// The zero value verifies the migrated destination after copying and writes a
// CWAL set. Set NoVerify to skip that validation, and CommitProtocol to
// CommitProtocolPlainWAL for a plain-WAL set. A native library without CWAL
// writes plain WAL either way.
type MigrateOptions struct {
	NoVerify bool
	// CommitProtocol of the migrated set; zero means CommitProtocolCWAL.
	CommitProtocol CommitProtocol
}

// FormatInfo reports storage-format facts about a .zova file without opening
// or mutating it.
type FormatInfo struct {
	FormatVersion uint32
	Compatibility FormatCompatibility
}

// ProbeFormat probes a .zova file's storage format without opening or
// mutating it.
//
// The probe never requires an open database handle and never writes to the
// probed file.
func ProbeFormat(path string) (FormatInfo, error) {
	cPath, err := cString("path", path)
	if err != nil {
		return FormatInfo{}, err
	}
	defer freeCString(cPath)

	outInfo := (*C.zova_database_format_info)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_database_format_info{}))))
	defer C.free(unsafe.Pointer(outInfo))
	message := newCMessage()
	defer freeCMessage(message)
	request := C.zova_database_probe_format_request{
		path:              cPath,
		out_info:          outInfo,
		out_error_message: message,
	}
	status := C.zova_database_probe_format(&request)
	if status != C.ZOVA_OK {
		return FormatInfo{}, statusWithMessage(status, takeMessage(message))
	}
	compatibility, err := decodeFormatCompatibility(int(outInfo.compatibility))
	if err != nil {
		return FormatInfo{}, err
	}
	return FormatInfo{
		FormatVersion: uint32(outInfo.format_version),
		Compatibility: compatibility,
	}, nil
}

// MigrateDatabase migrates a .zova file forward to this release's storage
// format.
//
// Migration is explicit, copy-forward, and source-preserving: the source file
// is never mutated, the destination must not already exist, and any failure
// removes attempted output. The zero-value options verify the migrated
// destination after the copy.
func MigrateDatabase(source, destination string, options ...MigrateOptions) error {
	option, err := singleMigrateOptions(options)
	if err != nil {
		return err
	}
	flags, err := migrateFlags(option)
	if err != nil {
		return err
	}
	cSource, err := cString("source path", source)
	if err != nil {
		return err
	}
	defer freeCString(cSource)

	cDestination, err := cString("destination path", destination)
	if err != nil {
		return err
	}
	defer freeCString(cDestination)

	message := newCMessage()
	defer freeCMessage(message)
	request := C.zova_database_migrate_request{
		source_path:       cSource,
		destination_path:  cDestination,
		flags:             flags,
		out_error_message: message,
	}
	status := C.zova_database_migrate(&request)
	return statusWithMessage(status, takeMessage(message))
}

// Create creates a new .zova database.
func Create(path string) (*DB, error) {
	return openOrCreate(path, true)
}

// CreateMemory creates a new fully initialized volatile in-memory database.
//
// The database never creates database, WAL, or journal files, is isolated from
// every other in-memory database, and is reclaimed when closed.
func CreateMemory() (*DB, error) {
	outRaw := (**C.zova_database)(C.calloc(1, C.size_t(unsafe.Sizeof(uintptr(0)))))
	defer C.free(unsafe.Pointer(outRaw))
	message := newCMessage()
	defer freeCMessage(message)
	request := C.zova_database_create_memory_request{
		out_db:            outRaw,
		out_error_message: message,
	}
	status := C.zova_database_create_memory(&request)
	if status != C.ZOVA_OK {
		return nil, statusWithMessage(status, takeMessage(message))
	}
	raw := *outRaw
	if raw == nil {
		return nil, newError(StatusInvalidArgument, "Zova returned a nil database handle")
	}
	return &DB{
		ptr:        raw,
		statements: make(map[*Stmt]struct{}),
		writers:    make(map[*ObjectWriter]struct{}),
		readers:    make(map[*ObjectReader]struct{}),
		subs:       make(map[*Subscription]struct{}),
	}, nil
}

// Open opens an existing .zova database.
func Open(path string) (*DB, error) {
	return openOrCreate(path, false)
}

// OpenWithOptions opens an existing .zova database with explicit options.
func OpenWithOptions(path string, options OpenOptions) (*DB, error) {
	return openWithOptions(path, options)
}

// ConvertSqliteToZova converts an existing SQLite database into a new .zova file.
func ConvertSqliteToZova(source, destination string) error {
	cSource, err := cString("source path", source)
	if err != nil {
		return err
	}
	defer freeCString(cSource)

	cDestination, err := cString("destination path", destination)
	if err != nil {
		return err
	}
	defer freeCString(cDestination)

	message := newCMessage()
	defer freeCMessage(message)
	request := C.zova_convert_sqlite_to_zova_request{
		source_path:       cSource,
		dest_path:         cDestination,
		out_error_message: message,
	}
	status := C.zova_convert_sqlite_to_zova(&request)
	return statusWithMessage(status, takeMessage(message))
}

// RestoreBackup copies a backup .zova file into a new destination .zova file.
func RestoreBackup(source, destination string, options ...RestoreOptions) error {
	option, err := singleRestoreOptions(options)
	if err != nil {
		return err
	}
	cSource, err := cString("source path", source)
	if err != nil {
		return err
	}
	defer freeCString(cSource)

	cDestination, err := cString("destination path", destination)
	if err != nil {
		return err
	}
	defer freeCString(cDestination)

	message := newCMessage()
	defer freeCMessage(message)
	request := C.zova_database_restore_request{
		source_path:       cSource,
		destination_path:  cDestination,
		flags:             restoreFlags(option),
		out_error_message: message,
	}
	status := C.zova_database_restore(&request)
	return statusWithMessage(status, takeMessage(message))
}

// RestoreBackupToMemory restores a backup .zova file into a new volatile
// in-memory database.
//
// The returned database owns the source's schema and data entirely in memory
// and never creates database, WAL, or journal files.
func RestoreBackupToMemory(source string, options ...RestoreOptions) (*DB, error) {
	option, err := singleRestoreOptions(options)
	if err != nil {
		return nil, err
	}
	cSource, err := cString("source path", source)
	if err != nil {
		return nil, err
	}
	defer freeCString(cSource)

	outRaw := (**C.zova_database)(C.calloc(1, C.size_t(unsafe.Sizeof(uintptr(0)))))
	defer C.free(unsafe.Pointer(outRaw))
	message := newCMessage()
	defer freeCMessage(message)
	request := C.zova_database_restore_to_memory_request{
		source_path:       cSource,
		flags:             restoreFlags(option),
		out_db:            outRaw,
		out_error_message: message,
	}
	status := C.zova_database_restore_to_memory(&request)
	if status != C.ZOVA_OK {
		return nil, statusWithMessage(status, takeMessage(message))
	}
	raw := *outRaw
	if raw == nil {
		return nil, newError(StatusInvalidArgument, "Zova returned a nil database handle")
	}
	return &DB{
		ptr:        raw,
		statements: make(map[*Stmt]struct{}),
		writers:    make(map[*ObjectWriter]struct{}),
		readers:    make(map[*ObjectReader]struct{}),
		subs:       make(map[*Subscription]struct{}),
	}, nil
}

func openOrCreate(path string, create bool) (*DB, error) {
	cPath, err := cString("path", path)
	if err != nil {
		return nil, err
	}
	defer freeCString(cPath)

	outRaw := (**C.zova_database)(C.calloc(1, C.size_t(unsafe.Sizeof(uintptr(0)))))
	defer C.free(unsafe.Pointer(outRaw))
	message := newCMessage()
	defer freeCMessage(message)
	request := C.zova_database_open_request{
		path:              cPath,
		out_db:            outRaw,
		out_error_message: message,
	}

	var status C.zova_status
	if create {
		status = C.zova_database_create(&request)
	} else {
		status = C.zova_database_open(&request)
	}
	if status != C.ZOVA_OK {
		return nil, statusWithMessage(status, takeMessage(message))
	}
	raw := *outRaw
	if raw == nil {
		return nil, newError(StatusInvalidArgument, "Zova returned a nil database handle")
	}
	return &DB{
		ptr:        raw,
		statements: make(map[*Stmt]struct{}),
		writers:    make(map[*ObjectWriter]struct{}),
		readers:    make(map[*ObjectReader]struct{}),
		subs:       make(map[*Subscription]struct{}),
	}, nil
}

func openWithOptions(path string, options OpenOptions) (*DB, error) {
	cPath, err := cString("path", path)
	if err != nil {
		return nil, err
	}
	defer freeCString(cPath)

	outRaw := (**C.zova_database)(C.calloc(1, C.size_t(unsafe.Sizeof(uintptr(0)))))
	defer C.free(unsafe.Pointer(outRaw))
	message := newCMessage()
	defer freeCMessage(message)
	var flags C.uint32_t
	if options.ReadOnly {
		flags = C.ZOVA_OPEN_READ_ONLY
	}
	request := C.zova_database_open_options_request{
		path:              cPath,
		flags:             flags,
		busy_timeout_ms:   C.uint32_t(options.BusyTimeoutMS),
		out_db:            outRaw,
		out_error_message: message,
	}

	status := C.zova_database_open_with_options(&request)
	if status != C.ZOVA_OK {
		return nil, statusWithMessage(status, takeMessage(message))
	}
	raw := *outRaw
	if raw == nil {
		return nil, newError(StatusInvalidArgument, "Zova returned a nil database handle")
	}
	return &DB{
		ptr:        raw,
		statements: make(map[*Stmt]struct{}),
		writers:    make(map[*ObjectWriter]struct{}),
		readers:    make(map[*ObjectReader]struct{}),
		subs:       make(map[*Subscription]struct{}),
	}, nil
}

// Close closes the database handle and finalizes any open statements owned by it.
// For a handle checked out of a Pool, Close hands the handle back to the pool
// instead, rolling back a transaction still open on it.
func (db *DB) Close() error {
	if db == nil {
		return closedError("database")
	}
	if db.parent != nil {
		return db.closeView()
	}
	db.mu.Lock()
	defer db.mu.Unlock()

	if db.closed {
		return closedError("database")
	}

	for view := range db.views {
		view.mu.Lock()
		view.closeViewLocked()
		view.mu.Unlock()
		delete(db.views, view)
	}
	db.releaseLocked()

	var status C.zova_status
	if db.pool != nil {
		status = db.pool.release(db.ptr, db.poolTokens)
	} else {
		status = C.zova_database_close(db.ptr)
	}
	db.ptr = nil
	db.closed = true
	return statusWithMessage(status, "")
}

// closeView closes a store view: its parent's lock first, then its own.
func (db *DB) closeView() error {
	parent := db.parent
	parent.mu.Lock()
	defer parent.mu.Unlock()
	db.mu.Lock()
	defer db.mu.Unlock()
	if db.closed {
		return closedError("database")
	}
	db.closeViewLocked()
	delete(parent.views, db)
	return nil
}

func (db *DB) closeViewLocked() {
	if db.closed {
		return
	}
	db.releaseLocked()
	C.zova_database_store_view_free(db.ptr)
	db.ptr = nil
	db.closed = true
}

// releaseLocked destroys the statements, object writers and readers, fresh
// builds and subscriptions opened through db.
func (db *DB) releaseLocked() {
	for build := range db.freshBuilds {
		build.destroyLocked(db)
	}
	for build := range db.indexBuilds {
		_ = build.destroyLocked(db)
	}
	for stmt := range db.statements {
		if !stmt.closed && stmt.ptr != nil {
			_ = C.zova_statement_finalize(stmt.ptr)
			stmt.ptr = nil
			stmt.closed = true
		}
		delete(db.statements, stmt)
	}
	for writer := range db.writers {
		if !writer.closed && writer.ptr != nil {
			_ = C.zova_object_writer_destroy(writer.ptr)
			writer.ptr = nil
			writer.closed = true
		}
		delete(db.writers, writer)
	}
	for reader := range db.readers {
		if !reader.closed && reader.ptr != nil {
			raw := (**C.zova_object_reader)(C.malloc(C.size_t(unsafe.Sizeof(uintptr(0)))))
			if raw != nil {
				*raw = reader.ptr
				request := C.zova_object_reader_destroy_request{reader: raw}
				_ = C.zova_object_reader_destroy(&request)
				C.free(unsafe.Pointer(raw))
			}
			reader.ptr = nil
			reader.closed = true
		}
		delete(db.readers, reader)
	}
	for reader := range db.seekableReaders {
		if !reader.closed && reader.ptr != nil {
			_ = reader.destroyLocked(db)
			reader.ptr = nil
			reader.closed = true
		}
		delete(db.seekableReaders, reader)
	}
	for sub := range db.subs {
		if !sub.closed && sub.ptr != nil {
			_ = C.zova_subscription_close(sub.ptr)
			sub.ptr = nil
			sub.closed = true
		}
		delete(db.subs, sub)
	}
}

// Exec executes SQL through the Zova database handle.
func (db *DB) Exec(sql string) error {
	cSQL, err := cString("sql", sql)
	if err != nil {
		return err
	}
	defer freeCString(cSQL)

	return db.withLock(func() error {
		request := C.zova_database_exec_request{
			db:  db.ptr,
			sql: cSQL,
		}
		return statusFromDB(db, C.zova_database_exec(&request))
	})
}

// Prepare prepares SQL for repeated execution.
func (db *DB) Prepare(sql string) (*Stmt, error) {
	cSQL, err := cString("sql", sql)
	if err != nil {
		return nil, err
	}
	defer freeCString(cSQL)

	var stmt *Stmt
	err = db.withLock(func() error {
		outRaw := (**C.zova_statement)(C.calloc(1, C.size_t(unsafe.Sizeof(uintptr(0)))))
		defer C.free(unsafe.Pointer(outRaw))
		request := C.zova_database_prepare_request{
			db:            db.ptr,
			sql:           cSQL,
			out_statement: outRaw,
		}
		if err := statusFromDB(db, C.zova_database_prepare(&request)); err != nil {
			return err
		}
		raw := *outRaw
		if raw == nil {
			return newError(StatusInvalidArgument, "Zova returned a nil statement handle")
		}
		stmt = &Stmt{db: db, ptr: raw}
		db.statements[stmt] = struct{}{}
		return nil
	})
	return stmt, err
}

// Begin starts a deferred transaction.
func (db *DB) Begin() error {
	return db.simple(func(request *C.zova_database_simple_request) C.zova_status {
		return C.zova_database_begin(request)
	})
}

// BeginImmediate starts an immediate transaction.
func (db *DB) BeginImmediate() error {
	return db.simple(func(request *C.zova_database_simple_request) C.zova_status {
		return C.zova_database_begin_immediate(request)
	})
}

// Commit commits the active transaction.
func (db *DB) Commit() error {
	return db.simple(func(request *C.zova_database_simple_request) C.zova_status {
		return C.zova_database_commit(request)
	})
}

// Rollback rolls back the active transaction.
func (db *DB) Rollback() error {
	return db.simple(func(request *C.zova_database_simple_request) C.zova_status {
		return C.zova_database_rollback(request)
	})
}

// Savepoint creates a named SQLite savepoint.
//
// Names must be ASCII identifiers: 1-64 bytes, first byte [A-Za-z_],
// remaining bytes [A-Za-z0-9_], and no case-insensitive _zova_ prefix.
func (db *DB) Savepoint(name string) error {
	return db.savepoint(name, func(request *C.zova_database_savepoint_request) C.zova_status {
		return C.zova_database_savepoint(request)
	})
}

// RollbackToSavepoint rolls back changes made after a named savepoint.
//
// SQLite keeps the savepoint active after ROLLBACK TO; call ReleaseSavepoint
// when the checkpoint should be removed.
func (db *DB) RollbackToSavepoint(name string) error {
	return db.savepoint(name, func(request *C.zova_database_savepoint_request) C.zova_status {
		return C.zova_database_rollback_to_savepoint(request)
	})
}

// ReleaseSavepoint releases a named SQLite savepoint.
func (db *DB) ReleaseSavepoint(name string) error {
	return db.savepoint(name, func(request *C.zova_database_savepoint_request) C.zova_status {
		return C.zova_database_release_savepoint(request)
	})
}

// WithSavepoint runs fn inside a named SQLite savepoint.
//
// The helper releases the savepoint when fn succeeds. If fn returns an error,
// the helper rolls back to the savepoint, releases it, and then returns the
// original error unless cleanup itself fails. A release that fails, such as a
// commit that breaks a deferred foreign key, is undone in the same way, and its
// error is returned. A panic in fn is undone too, and continues. The callback is
// not invoked when the savepoint name is invalid. No transaction this call
// started stays open or, after StatusConflict, blocks the handle; one the caller
// opened does.
func (db *DB) WithSavepoint(name string, fn func(*DB) error) error {
	if fn == nil {
		return newError(StatusInvalidArgument, "WithSavepoint callback is nil")
	}
	open, err := db.inTransaction()
	if err != nil {
		return err
	}
	if err := db.Savepoint(name); err != nil {
		return err
	}
	returned := false
	defer func() {
		if !returned {
			_ = db.undoSavepoint(name, !open)
		}
	}()
	err = fn(db)
	returned = true
	if err != nil {
		if undoErr := db.undoSavepoint(name, !open); undoErr != nil {
			return undoErr
		}
		return err
	}
	if err := db.ReleaseSavepoint(name); err != nil {
		_ = db.undoSavepoint(name, !open)
		return err
	}
	return nil
}

// undoSavepoint undoes the savepoint and everything after it. If the savepoint
// started its transaction (owned), it ends that too: a write left running
// blocks every release, and a conflict waits for a rollback.
func (db *DB) undoSavepoint(name string, owned bool) error {
	undoErr := db.RollbackToSavepoint(name)
	if undoErr == nil {
		undoErr = db.ReleaseSavepoint(name)
	}
	if owned {
		open, err := db.inTransaction()
		if err != nil {
			return err
		}
		if open {
			return db.Rollback()
		}
	}
	return undoErr
}

// inTransaction reports whether a transaction the caller started is open, or
// blocks the handle after a conflict until its rollback.
func (db *DB) inTransaction() (bool, error) {
	value := (*C.uint8_t)(C.calloc(1, C.size_t(unsafe.Sizeof(C.uint8_t(0)))))
	defer C.free(unsafe.Pointer(value))
	err := db.withLock(func() error {
		request := C.zova_database_in_transaction_request{
			db:       db.ptr,
			out_open: value,
		}
		return statusFromDB(db, C.zova_database_in_transaction(&request))
	})
	return *value != 0, err
}

// Vacuum runs an explicit in-place SQLite VACUUM.
func (db *DB) Vacuum() error {
	return db.simple(func(request *C.zova_database_simple_request) C.zova_status {
		return C.zova_database_vacuum(request)
	})
}

// BackupTo creates a faithful snapshot copy at destination.
func (db *DB) BackupTo(destination string, options ...BackupOptions) error {
	option, err := singleBackupOptions(options)
	if err != nil {
		return err
	}
	cDestination, err := cString("destination path", destination)
	if err != nil {
		return err
	}
	defer freeCString(cDestination)

	return db.withLock(func() error {
		request := C.zova_database_backup_request{
			db:               db.ptr,
			destination_path: cDestination,
			flags:            backupFlags(option),
		}
		return statusFromDB(db, C.zova_database_backup(&request))
	})
}

// CompactTo creates a compact, space-reclaiming copy at destination.
func (db *DB) CompactTo(destination string, options ...CompactOptions) error {
	option, err := singleCompactOptions(options)
	if err != nil {
		return err
	}
	cDestination, err := cString("destination path", destination)
	if err != nil {
		return err
	}
	defer freeCString(cDestination)

	return db.withLock(func() error {
		request := C.zova_database_compact_request{
			db:               db.ptr,
			destination_path: cDestination,
			flags:            compactFlags(option),
		}
		return statusFromDB(db, C.zova_database_compact(&request))
	})
}

// SetBusyTimeout sets SQLite's busy timeout for this database handle.
func (db *DB) SetBusyTimeout(milliseconds uint32) error {
	return db.withLock(func() error {
		request := C.zova_database_busy_timeout_request{
			db:           db.ptr,
			milliseconds: C.uint32_t(milliseconds),
		}
		return statusFromDB(db, C.zova_database_set_busy_timeout(&request))
	})
}

// LastInsertRowID returns SQLite's last insert rowid for this database handle.
func (db *DB) LastInsertRowID() (int64, error) {
	value := (*C.int64_t)(C.calloc(1, C.size_t(unsafe.Sizeof(C.int64_t(0)))))
	defer C.free(unsafe.Pointer(value))
	err := db.withLock(func() error {
		request := C.zova_database_last_insert_rowid_request{
			db:        db.ptr,
			out_rowid: value,
		}
		return statusFromDB(db, C.zova_database_last_insert_rowid(&request))
	})
	return int64(*value), err
}

// Changes returns rows changed by the most recent INSERT, UPDATE, or DELETE.
func (db *DB) Changes() (int64, error) {
	value := (*C.int64_t)(C.calloc(1, C.size_t(unsafe.Sizeof(C.int64_t(0)))))
	defer C.free(unsafe.Pointer(value))
	err := db.withLock(func() error {
		request := C.zova_database_changes_request{
			db:          db.ptr,
			out_changes: value,
		}
		return statusFromDB(db, C.zova_database_changes(&request))
	})
	return int64(*value), err
}

// TotalChanges returns all rows changed by INSERT, UPDATE, or DELETE on this handle.
func (db *DB) TotalChanges() (int64, error) {
	value := (*C.int64_t)(C.calloc(1, C.size_t(unsafe.Sizeof(C.int64_t(0)))))
	defer C.free(unsafe.Pointer(value))
	err := db.withLock(func() error {
		request := C.zova_database_total_changes_request{
			db:                db.ptr,
			out_total_changes: value,
		}
		return statusFromDB(db, C.zova_database_total_changes(&request))
	})
	return int64(*value), err
}

// HasChanged reports whether any member of this set (main and bound stores)
// changed since the previous call on this handle: a commit through this
// handle, another handle, or another process. The first call reports true.
// Inside a transaction, commits by others show up after it ends.
func (db *DB) HasChanged() (bool, error) {
	value := (*C.uint8_t)(C.calloc(1, 1))
	defer C.free(unsafe.Pointer(value))
	err := db.withLock(func() error {
		request := C.zova_database_has_changed_request{db: db.ptr, out_changed: value}
		return statusFromDB(db, C.zova_database_has_changed(&request))
	})
	return *value != 0, err
}

func (db *DB) simple(function func(*C.zova_database_simple_request) C.zova_status) error {
	return db.withLock(func() error {
		request := C.zova_database_simple_request{db: db.ptr}
		return statusFromDB(db, function(&request))
	})
}

func (db *DB) savepoint(name string, function func(*C.zova_database_savepoint_request) C.zova_status) error {
	cName, err := cString("savepoint name", name)
	if err != nil {
		return err
	}
	defer freeCString(cName)

	return db.withLock(func() error {
		request := C.zova_database_savepoint_request{
			db:   db.ptr,
			name: cName,
		}
		return statusFromDB(db, function(&request))
	})
}

func (db *DB) withLock(fn func() error) error {
	if db == nil {
		return closedError("database")
	}
	db.mu.Lock()
	defer db.mu.Unlock()
	if db.closed || db.ptr == nil {
		return closedError("database")
	}
	return fn()
}

func singleBackupOptions(options []BackupOptions) (BackupOptions, error) {
	if len(options) > 1 {
		return BackupOptions{}, newError(StatusInvalidArgument, "BackupTo accepts at most one options value")
	}
	if len(options) == 0 {
		return BackupOptions{}, nil
	}
	return options[0], nil
}

func singleCompactOptions(options []CompactOptions) (CompactOptions, error) {
	if len(options) > 1 {
		return CompactOptions{}, newError(StatusInvalidArgument, "CompactTo accepts at most one options value")
	}
	if len(options) == 0 {
		return CompactOptions{}, nil
	}
	return options[0], nil
}

func singleRestoreOptions(options []RestoreOptions) (RestoreOptions, error) {
	if len(options) > 1 {
		return RestoreOptions{}, newError(StatusInvalidArgument, "RestoreBackup accepts at most one options value")
	}
	if len(options) == 0 {
		return RestoreOptions{}, nil
	}
	return options[0], nil
}

func singleMigrateOptions(options []MigrateOptions) (MigrateOptions, error) {
	if len(options) > 1 {
		return MigrateOptions{}, newError(StatusInvalidArgument, "MigrateDatabase accepts at most one options value")
	}
	if len(options) == 0 {
		return MigrateOptions{}, nil
	}
	return options[0], nil
}

func backupFlags(options BackupOptions) C.uint32_t {
	var flags C.uint32_t
	if options.NoVerify {
		flags |= C.ZOVA_BACKUP_NO_VERIFY
	}
	if options.StoreFiles {
		flags |= C.ZOVA_BACKUP_STORE_FILES
	}
	return flags
}

func compactFlags(options CompactOptions) C.uint32_t {
	var flags C.uint32_t
	if options.NoVerify {
		flags |= C.ZOVA_COMPACT_NO_VERIFY
	}
	if options.StoreFiles {
		flags |= C.ZOVA_COMPACT_STORE_FILES
	}
	return flags
}

func restoreFlags(options RestoreOptions) C.uint32_t {
	var flags C.uint32_t
	if options.NoVerify {
		flags |= C.ZOVA_RESTORE_NO_VERIFY
	}
	if options.StoreFiles {
		flags |= C.ZOVA_RESTORE_STORE_FILES
	}
	return flags
}

func migrateFlags(options MigrateOptions) (C.uint32_t, error) {
	var flags C.uint32_t
	if options.NoVerify {
		flags |= C.ZOVA_MIGRATE_NO_VERIFY
	}
	switch options.CommitProtocol {
	case 0, CommitProtocolCWAL:
	case CommitProtocolPlainWAL:
		flags |= C.ZOVA_MIGRATE_PLAIN_WAL
	default:
		return 0, newError(StatusInvalidArgument, "MigrateOptions.CommitProtocol must be CommitProtocolCWAL or CommitProtocolPlainWAL")
	}
	return flags, nil
}
