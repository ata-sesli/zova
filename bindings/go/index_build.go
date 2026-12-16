package zova

/*
#include <stdlib.h>
#include "zova.h"
*/
import "C"

import "unsafe"

// IndexBuildOptions shape an online index build's steps; 0 selects the
// default.
type IndexBuildOptions struct {
	// BatchBudgetUs is the target writer exclusion per batch; 0 selects 40000.
	BatchBudgetUs uint32
	// MaxDutyPercent is the most of the wall-clock time a step may hold
	// writers out, 1 to 100; 0 selects 50.
	MaxDutyPercent uint32
	// MaxSnapshots per execution; 0 selects 8.
	MaxSnapshots uint32
	// Budgets apply when the build starts the table's tracking; Keys 0
	// selects the default budgets.
	Budgets TrackingBudgets
}

func (options IndexBuildOptions) toC() C.zova_index_build_options {
	return C.zova_index_build_options{
		struct_size:      C.uint32_t(unsafe.Sizeof(C.zova_index_build_options{})),
		batch_budget_us:  C.uint32_t(options.BatchBudgetUs),
		max_duty_percent: C.uint32_t(options.MaxDutyPercent),
		max_snapshots:    C.uint32_t(options.MaxSnapshots),
		budgets:          options.Budgets.toC(),
	}
}

// IndexViolationAt says where a unique build found the duplicate key. A value
// that is none of the constants comes from a newer native library.
type IndexViolationAt uint32

const (
	IndexViolationNone IndexViolationAt = C.ZOVA_INDEX_VIOLATION_NONE
	// IndexViolationEarly: the start's first snapshot; nothing was left.
	IndexViolationEarly IndexViolationAt = C.ZOVA_INDEX_VIOLATION_EARLY
	// IndexViolationScan: the scan of the complete index.
	IndexViolationScan IndexViolationAt = C.ZOVA_INDEX_VIOLATION_SCAN
	// IndexViolationLate: a row changed after the scan.
	IndexViolationLate IndexViolationAt = C.ZOVA_INDEX_VIOLATION_LATE
)

// IndexBuildViolation is the duplicate key that refused a unique build: one
// SQL literal per key column.
type IndexBuildViolation struct {
	At  IndexViolationAt
	Key []string
}

// IndexBuildRefusedError is returned by DB.StartIndexBuild when a unique
// build finds duplicate keys at its start (StatusConstraint). Nothing is
// left. It unwraps to the *Error.
type IndexBuildRefusedError struct {
	Err       *Error
	Violation IndexBuildViolation
}

func (e *IndexBuildRefusedError) Error() string { return e.Err.Error() }

func (e *IndexBuildRefusedError) Unwrap() error { return e.Err }

// IndexBuildPhase is what a build's handle is doing. A value that is none of
// the constants comes from a newer native library.
type IndexBuildPhase uint32

const (
	// IndexBuildBuilding: batches from the snapshot run and the writers'
	// backlog.
	IndexBuildBuilding IndexBuildPhase = C.ZOVA_INDEX_BUILD_BUILDING
	// IndexBuildValidating: a unique build validates the complete index.
	IndexBuildValidating IndexBuildPhase = C.ZOVA_INDEX_BUILD_VALIDATING
	// IndexBuildFinishing: declared complete; the build's state goes.
	IndexBuildFinishing IndexBuildPhase = C.ZOVA_INDEX_BUILD_FINISHING
	// IndexBuildCancelling: entries, then the index and the state go.
	IndexBuildCancelling IndexBuildPhase = C.ZOVA_INDEX_BUILD_CANCELLING
	// IndexBuildDone: built, or cancelled.
	IndexBuildDone IndexBuildPhase = C.ZOVA_INDEX_BUILD_DONE
)

// IndexBuildProgress is a handle's in-process progress; nothing here is
// stored. RunDone of RunTotal entries of the current snapshot run are
// appended.
type IndexBuildProgress struct {
	Phase          IndexBuildPhase
	Unique         bool
	RunDone        uint64
	RunTotal       uint64
	Batches        uint64
	Snapshots      uint64
	BacklogEntries uint64
	CancelEntries  uint64
}

// IndexBuildState is a build's durable state. A value that is none of the
// constants comes from a newer native library.
type IndexBuildState uint32

const (
	// IndexBuildIncomplete: partial coverage; resume continues.
	IndexBuildIncomplete IndexBuildState = C.ZOVA_INDEX_BUILD_INCOMPLETE
	// IndexBuildAwaitingValidation: complete coverage, uniqueness to validate.
	IndexBuildAwaitingValidation IndexBuildState = C.ZOVA_INDEX_BUILD_AWAITING_VALIDATION
	// IndexBuildDeclared: declared complete; resume removes the build's state.
	IndexBuildDeclared IndexBuildState = C.ZOVA_INDEX_BUILD_DECLARED
	// IndexBuildCancelInterrupted: a cancellation stopped; cancel continues it.
	IndexBuildCancelInterrupted IndexBuildState = C.ZOVA_INDEX_BUILD_CANCEL_INTERRUPTED
	// IndexBuildIndexMissing: no index of the name; cancel removes the rest.
	IndexBuildIndexMissing IndexBuildState = C.ZOVA_INDEX_BUILD_INDEX_MISSING
	// IndexBuildIndexChanged: not the build's index; resume and cancel refuse.
	IndexBuildIndexChanged IndexBuildState = C.ZOVA_INDEX_BUILD_INDEX_CHANGED
)

// IndexBuildStatus is a build's durable status: what any handle or process
// sees. IndexSQL is the index's stored statement (its coverage while
// incomplete), empty with no index (HasIndex false).
type IndexBuildStatus struct {
	Name      string
	Table     string
	TargetSQL string
	IndexSQL  string
	HasIndex  bool
	State     IndexBuildState
	Unique    bool
	// Batches committed, over every execution.
	Batches int64
}

// IndexBuild is one execution of an online index build. Close releases the
// handle only: the build's durable state stays, and DB.ResumeIndexBuild
// continues it later. DB.Close releases open builds the same way.
type IndexBuild struct {
	db  *DB
	ptr *C.zova_index_build
}

func takeViolation(raw *C.zova_index_build_violation) IndexBuildViolation {
	violation := IndexBuildViolation{At: IndexViolationAt(raw.at), Key: []string{}}
	if raw.key != nil && raw.key_len > 0 {
		for _, literal := range unsafe.Slice(raw.key, int(raw.key_len)) {
			violation.Key = append(violation.Key, C.GoString(literal))
		}
	}
	C.zova_index_build_violation_free(raw)
	return violation
}

func (db *DB) trackIndexBuild(raw *C.zova_index_build) *IndexBuild {
	build := &IndexBuild{db: db, ptr: raw}
	if db.indexBuilds == nil {
		db.indexBuilds = make(map[*IndexBuild]struct{})
	}
	db.indexBuilds[build] = struct{}{}
	return build
}

// StartIndexBuild starts building the index of sql, one CREATE [UNIQUE]
// INDEX statement on a table of main, outside a transaction. It returns nil
// for IF NOT EXISTS when the index exists; a name in use fails with
// StatusIndexExists. A unique build refused at its start returns an
// *IndexBuildRefusedError naming the key. Nothing is built until the handle
// steps.
func (db *DB) StartIndexBuild(sql string, options IndexBuildOptions) (*IndexBuild, error) {
	cSQL, err := cString("sql", sql)
	if err != nil {
		return nil, err
	}
	defer freeCString(cSQL)
	cOptions := (*C.zova_index_build_options)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_index_build_options{}))))
	defer C.free(unsafe.Pointer(cOptions))
	*cOptions = options.toC()
	out := (**C.zova_index_build)(C.calloc(1, C.size_t(unsafe.Sizeof(uintptr(0)))))
	defer C.free(unsafe.Pointer(out))
	violation := (*C.zova_index_build_violation)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_index_build_violation{}))))
	defer C.free(unsafe.Pointer(violation))
	var build *IndexBuild
	err = db.withLock(func() error {
		request := C.zova_database_start_index_build_request{
			db: db.ptr, sql: cSQL, options: cOptions, out_build: out, out_violation: violation,
		}
		status := C.zova_database_start_index_build(&request)
		if err := statusFromDB(db, status); err != nil {
			refused := takeViolation(violation)
			if refused.At != IndexViolationNone {
				return &IndexBuildRefusedError{Err: err.(*Error), Violation: refused}
			}
			return err
		}
		if *out != nil {
			build = db.trackIndexBuild(*out)
		}
		return nil
	})
	return build, err
}

func (db *DB) openIndexBuild(name string, options IndexBuildOptions, cancel bool) (*IndexBuild, error) {
	cName, err := cString("index name", name)
	if err != nil {
		return nil, err
	}
	defer freeCString(cName)
	cOptions := (*C.zova_index_build_options)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_index_build_options{}))))
	defer C.free(unsafe.Pointer(cOptions))
	*cOptions = options.toC()
	out := (**C.zova_index_build)(C.calloc(1, C.size_t(unsafe.Sizeof(uintptr(0)))))
	defer C.free(unsafe.Pointer(out))
	var build *IndexBuild
	err = db.withLock(func() error {
		request := C.zova_database_index_build_request{db: db.ptr, name: cName, options: cOptions, out_build: out}
		var status C.zova_status
		if cancel {
			status = C.zova_database_cancel_index_build(&request)
		} else {
			status = C.zova_database_resume_index_build(&request)
		}
		if err := statusFromDB(db, status); err != nil {
			return err
		}
		if *out == nil {
			return newError(StatusMisuse, "Zova returned a nil index build handle")
		}
		build = db.trackIndexBuild(*out)
		return nil
	})
	return build, err
}

// ResumeIndexBuild continues the build of index name that an earlier
// execution left.
func (db *DB) ResumeIndexBuild(name string, options IndexBuildOptions) (*IndexBuild, error) {
	return db.openIndexBuild(name, options, false)
}

// CancelIndexBuild cancels the build of index name, or continues its
// interrupted cancellation; the handle's steps do the work.
func (db *DB) CancelIndexBuild(name string, options IndexBuildOptions) (*IndexBuild, error) {
	return db.openIndexBuild(name, options, true)
}

func (db *DB) listIndexBuilds(name *string) ([]IndexBuildStatus, error) {
	var cName *C.char
	if name != nil {
		var err error
		if cName, err = cString("index name", *name); err != nil {
			return nil, err
		}
		defer freeCString(cName)
	}
	out := (*C.zova_index_build_list)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_index_build_list{}))))
	defer C.free(unsafe.Pointer(out))
	err := db.withLock(func() error {
		request := C.zova_database_list_index_builds_request{db: db.ptr, name: cName, out_list: out}
		return statusFromDB(db, C.zova_database_list_index_builds(&request))
	})
	if err != nil {
		return nil, err
	}
	defer C.zova_index_build_list_free(out)
	builds := make([]IndexBuildStatus, 0, int(out.len))
	if out.len > 0 {
		for _, element := range unsafe.Slice(out.builds, int(out.len)) {
			raw := readElement(element)
			status := IndexBuildStatus{
				Name:      C.GoString(raw.name),
				Table:     C.GoString(raw.table),
				TargetSQL: C.GoString(raw.target_sql),
				HasIndex:  raw.index_sql != nil,
				State:     IndexBuildState(raw.state),
				Unique:    raw.unique != 0,
				Batches:   int64(raw.batches),
			}
			if raw.index_sql != nil {
				status.IndexSQL = C.GoString(raw.index_sql)
			}
			builds = append(builds, status)
		}
	}
	return builds, nil
}

// IndexBuildStatus returns the durable status of the build of index name;
// found is false when there is none.
func (db *DB) IndexBuildStatus(name string) (status IndexBuildStatus, found bool, err error) {
	builds, err := db.listIndexBuilds(&name)
	if err != nil || len(builds) == 0 {
		return IndexBuildStatus{}, false, err
	}
	return builds[0], true, nil
}

// IndexBuilds returns every build's durable status, by name.
func (db *DB) IndexBuilds() ([]IndexBuildStatus, error) {
	return db.listIndexBuilds(nil)
}

func (b *IndexBuild) withLock(fn func(*DB) error) error {
	if b == nil || b.db == nil {
		return closedError("index build")
	}
	return b.db.withLock(func() error {
		if b.ptr == nil {
			return closedError("index build")
		}
		return fn(b.db)
	})
}

// Step runs one bounded step: a batch, a validation slice, or a cleanup
// transaction, holding the DB's lock. It reports true when the build (or
// its cancellation) is done. A unique build that finds a duplicate key
// fails with StatusConstraint after removing the index and its state;
// Violation names the key.
func (b *IndexBuild) Step() (bool, error) {
	out := (*C.uint8_t)(C.calloc(1, 1))
	defer C.free(unsafe.Pointer(out))
	err := b.withLock(func(db *DB) error {
		return statusFromDB(db, C.zova_index_build_step(b.ptr, out))
	})
	return err == nil && *out != 0, err
}

// Run steps until done, releasing the DB's lock between steps.
func (b *IndexBuild) Run() error {
	for {
		done, err := b.Step()
		if err != nil || done {
			return err
		}
	}
}

// Cancel cancels the build: later steps remove the index and the build's
// state, a batch at a time.
func (b *IndexBuild) Cancel() error {
	return b.withLock(func(db *DB) error {
		return statusFromDB(db, C.zova_index_build_cancel(b.ptr))
	})
}

// Progress returns the handle's in-process progress.
func (b *IndexBuild) Progress() (IndexBuildProgress, error) {
	out := (*C.zova_index_build_progress)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_index_build_progress{}))))
	out.struct_size = C.uint32_t(unsafe.Sizeof(*out))
	defer C.free(unsafe.Pointer(out))
	err := b.withLock(func(db *DB) error {
		return statusFromDB(db, C.zova_index_build_get_progress(b.ptr, out))
	})
	if err != nil {
		return IndexBuildProgress{}, err
	}
	return IndexBuildProgress{
		Phase:          IndexBuildPhase(out.phase),
		Unique:         out.unique != 0,
		RunDone:        uint64(out.run_done),
		RunTotal:       uint64(out.run_total),
		Batches:        uint64(out.batches),
		Snapshots:      uint64(out.snapshots),
		BacklogEntries: uint64(out.backlog_entries),
		CancelEntries:  uint64(out.cancel_entries),
	}, nil
}

// Violation returns the duplicate key that refused a unique build; At is
// IndexViolationNone when none did.
func (b *IndexBuild) Violation() (IndexBuildViolation, error) {
	out := (*C.zova_index_build_violation)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_index_build_violation{}))))
	defer C.free(unsafe.Pointer(out))
	var violation IndexBuildViolation
	err := b.withLock(func(db *DB) error {
		if err := statusFromDB(db, C.zova_index_build_get_violation(b.ptr, out)); err != nil {
			return err
		}
		violation = takeViolation(out)
		return nil
	})
	return violation, err
}

// Close releases the handle; it never cancels the build.
func (b *IndexBuild) Close() error {
	return b.withLock(func(db *DB) error {
		return b.destroyLocked(db)
	})
}

func (b *IndexBuild) destroyLocked(db *DB) error {
	status := C.zova_index_build_destroy(b.ptr)
	b.ptr = nil
	delete(db.indexBuilds, b)
	return statusFromDB(db, status)
}
