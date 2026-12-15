package zova

/*
#include <stdlib.h>
#include "zova.h"
*/
import "C"

import "unsafe"

// TrackingBudgets bound a tracked table's retained history. Past a budget the
// oldest revisions are dropped and the consumers that still need them expire;
// past a hard limit (a multiple of the budgets) writes to the table fail with
// StatusTrackingBackpressure.
type TrackingBudgets struct {
	// Keys is the retained log rows (changed keys); above 0.
	Keys uint64
	// Bytes is the retained logical bytes; above 0.
	Bytes uint64
	// RetainedMultiplier is the hard limit on retained history, in budgets;
	// 0 selects 2.
	RetainedMultiplier uint32
	// ReclaimableMultiplier is the hard limit on reclaimable history, in
	// budgets; 0 selects 1.
	ReclaimableMultiplier uint32
}

func (budgets TrackingBudgets) toC() C.zova_tracking_budgets {
	return C.zova_tracking_budgets{
		keys:                   C.uint64_t(budgets.Keys),
		bytes:                  C.uint64_t(budgets.Bytes),
		retained_multiplier:    C.uint32_t(budgets.RetainedMultiplier),
		reclaimable_multiplier: C.uint32_t(budgets.ReclaimableMultiplier),
	}
}

// TrackingConsumerOptions say when a consumer expires on its own; 0 means no
// limit.
type TrackingConsumerOptions struct {
	// LagLimit: revisions the head may run past the acknowledged revision.
	LagLimit int64
	// LeaseMs: wall-clock milliseconds since the last acknowledgement.
	LeaseMs int64
}

// TrackingExpiry is why a consumer expired.
type TrackingExpiry uint32

const (
	TrackingExpiryNone       TrackingExpiry = C.ZOVA_TRACKING_EXPIRY_NONE
	TrackingExpiryKeyBudget  TrackingExpiry = C.ZOVA_TRACKING_EXPIRY_KEY_BUDGET
	TrackingExpiryByteBudget TrackingExpiry = C.ZOVA_TRACKING_EXPIRY_BYTE_BUDGET
	TrackingExpiryLagLimit   TrackingExpiry = C.ZOVA_TRACKING_EXPIRY_LAG_LIMIT
	TrackingExpiryLease      TrackingExpiry = C.ZOVA_TRACKING_EXPIRY_LEASE
)

// TrackingReadOptions shape a page. Limit 0 selects 1000 entries.
type TrackingReadOptions struct {
	Limit    uint32
	KeysOnly bool
}

// TrackingRowState says what a page entry holds for its row.
type TrackingRowState uint32

const (
	// TrackingRowNotRead: the page was read keys-only.
	TrackingRowNotRead TrackingRowState = C.ZOVA_TRACKING_ROW_NOT_READ
	TrackingRowPresent TrackingRowState = C.ZOVA_TRACKING_ROW_PRESENT
	TrackingRowDeleted TrackingRowState = C.ZOVA_TRACKING_ROW_DELETED
)

// TrackingEntry is one changed key at the revision of its latest change.
// Values are nil, int64, float64, string or []byte.
type TrackingEntry struct {
	Revision int64
	// Key is the rowid, or the PRIMARY KEY columns in order.
	Key      []any
	RowState TrackingRowState
	// Row holds the row in the page's column order when RowState is
	// TrackingRowPresent.
	Row []any
}

// TrackingPage is a page of changes read in one snapshot. Every change
// through AckRevision is in this page or an earlier one of the sequence:
// acknowledge it once they are applied. Cursor resumes after the page; a
// cursor from before an untrack and track, a reset or a new registration of
// the consumer fails with StatusTrackingIncarnationChanged.
type TrackingPage struct {
	Entries     []TrackingEntry
	Columns     []string
	Cursor      []byte
	AckRevision int64
	Head        int64
	ReachedHead bool
}

// TrackingConsumerStatus is one consumer's state.
type TrackingConsumerStatus struct {
	Name string
	// Revision is the acknowledged revision; Lag is Head - Revision.
	Revision int64
	Lag      int64
	Expiry   TrackingExpiry
	// Stale: registered before the last reset.
	Stale bool
}

// TrackingStatus is a tracked table's state, read in one transaction.
type TrackingStatus struct {
	// ID is for diagnostics: a new id after untrack and track.
	ID int64
	// Table is empty once the table was dropped (Orphaned).
	Table             string
	Orphaned          bool
	Incarnation       int64
	Head              int64
	Floor             int64
	RowsRetained      int64
	BytesRetained     int64
	RowsReclaimable   int64
	BytesReclaimable  int64
	Budgets           TrackingBudgets
	EnforcementBehind bool
	OversizedRevision bool
	// Refused counts writes refused by backpressure on this handle.
	Refused uint64
	// PhysicalPages is -1 unless requested.
	PhysicalPages int64
	Consumers     []TrackingConsumerStatus
}

func trackingValues(raw *C.zova_sql_value, length C.size_t) []any {
	if length == 0 || raw == nil {
		return []any{}
	}
	values := make([]any, int(length))
	for i, value := range unsafe.Slice(raw, int(length)) {
		switch value.value_type {
		case C.ZOVA_SQL_VALUE_INTEGER:
			values[i] = int64(value.int64_value)
		case C.ZOVA_SQL_VALUE_FLOAT:
			values[i] = float64(value.double_value)
		case C.ZOVA_SQL_VALUE_TEXT:
			values[i] = C.GoStringN((*C.char)(value.data), C.int(value.data_len))
		case C.ZOVA_SQL_VALUE_BLOB:
			values[i] = C.GoBytes(value.data, C.int(value.data_len))
		default:
			values[i] = nil
		}
	}
	return values
}

func (db *DB) trackingTableCall(table string, call func(*C.char) C.zova_status) error {
	cTable, err := cString("table", table)
	if err != nil {
		return err
	}
	defer freeCString(cTable)
	return db.withLock(func() error { return statusFromDB(db, call(cTable)) })
}

func (db *DB) trackingConsumerCall(table, consumer string, call func(*C.char, *C.char) C.zova_status) error {
	cConsumer, err := cString("consumer", consumer)
	if err != nil {
		return err
	}
	defer freeCString(cConsumer)
	return db.trackingTableCall(table, func(cTable *C.char) C.zova_status { return call(cTable, cConsumer) })
}

// TrackTable starts tracking table, a table of main named by its current
// name: its writes record the keys they change, by revision, for named
// consumers. A tracked table fails with StatusTrackingAlreadyTracked. Every
// handle except a replication standby records its writes; a plain SQLite
// connection cannot write a tracked table.
func (db *DB) TrackTable(table string, budgets TrackingBudgets) error {
	return db.trackingTableCall(table, func(cTable *C.char) C.zova_status {
		request := C.zova_database_tracking_budgets_request{db: db.ptr, table: cTable, budgets: budgets.toC()}
		return C.zova_database_track_table(&request)
	})
}

// UntrackTable stops tracking table and drops its history. An orphaned table
// goes by the name it was tracked under.
func (db *DB) UntrackTable(table string) error {
	return db.trackingTableCall(table, func(cTable *C.char) C.zova_status {
		return C.zova_database_untrack_table(db.ptr, cTable)
	})
}

// SetTrackingBudgets replaces a tracked table's budgets; they apply at once.
func (db *DB) SetTrackingBudgets(table string, budgets TrackingBudgets) error {
	return db.trackingTableCall(table, func(cTable *C.char) C.zova_status {
		request := C.zova_database_tracking_budgets_request{db: db.ptr, table: cTable, budgets: budgets.toC()}
		return C.zova_database_set_tracking_budgets(&request)
	})
}

// RegisterTrackingConsumer registers consumer (or registers it again) at the
// head and returns the revision after which it reads. Registering again
// replaces the options, clears an expiry and invalidates earlier cursors.
func (db *DB) RegisterTrackingConsumer(table, consumer string, options TrackingConsumerOptions) (int64, error) {
	out := (*C.int64_t)(C.calloc(1, C.size_t(unsafe.Sizeof(C.int64_t(0)))))
	defer C.free(unsafe.Pointer(out))
	err := db.trackingConsumerCall(table, consumer, func(cTable, cConsumer *C.char) C.zova_status {
		request := C.zova_database_register_tracking_consumer_request{
			db:       db.ptr,
			table:    cTable,
			consumer: cConsumer,
			options: C.zova_tracking_consumer_options{
				lag_limit: C.int64_t(options.LagLimit),
				lease_ms:  C.int64_t(options.LeaseMs),
			},
			out_revision: out,
		}
		return C.zova_database_register_tracking_consumer(&request)
	})
	if err != nil {
		return 0, err
	}
	return int64(*out), nil
}

// UnregisterTrackingConsumer removes consumer.
func (db *DB) UnregisterTrackingConsumer(table, consumer string) error {
	return db.trackingConsumerCall(table, consumer, func(cTable, cConsumer *C.char) C.zova_status {
		request := C.zova_database_tracking_consumer_request{db: db.ptr, table: cTable, consumer: cConsumer}
		return C.zova_database_unregister_tracking_consumer(&request)
	})
}

// TrackingConsumerExpiry returns why consumer expired, or TrackingExpiryNone
// while it is live.
func (db *DB) TrackingConsumerExpiry(table, consumer string) (TrackingExpiry, error) {
	out := (*C.uint32_t)(C.calloc(1, C.size_t(unsafe.Sizeof(C.uint32_t(0)))))
	defer C.free(unsafe.Pointer(out))
	err := db.trackingConsumerCall(table, consumer, func(cTable, cConsumer *C.char) C.zova_status {
		request := C.zova_database_tracking_consumer_expiry_request{
			db: db.ptr, table: cTable, consumer: cConsumer, out_expiry: out,
		}
		return C.zova_database_tracking_consumer_expiry(&request)
	})
	if err != nil {
		return TrackingExpiryNone, err
	}
	return TrackingExpiry(*out), nil
}

// ReadTrackingPage reads the changes after cursor (nil: after the consumer's
// acknowledged revision) in one snapshot: the open transaction's, or a read
// transaction of its own.
func (db *DB) ReadTrackingPage(table, consumer string, cursor []byte, options TrackingReadOptions) (TrackingPage, error) {
	var page TrackingPage
	var cCursor *C.uint8_t
	if len(cursor) > 0 {
		cCursor = (*C.uint8_t)(C.CBytes(cursor))
		defer C.free(unsafe.Pointer(cCursor))
	}
	out := (*C.zova_tracking_page)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_tracking_page{}))))
	defer C.free(unsafe.Pointer(out))
	err := db.trackingConsumerCall(table, consumer, func(cTable, cConsumer *C.char) C.zova_status {
		var keysOnly C.uint8_t
		if options.KeysOnly {
			keysOnly = 1
		}
		request := C.zova_database_read_tracking_page_request{
			db:         db.ptr,
			table:      cTable,
			consumer:   cConsumer,
			cursor:     cCursor,
			cursor_len: C.size_t(len(cursor)),
			limit:      C.uint32_t(options.Limit),
			keys_only:  keysOnly,
			out_page:   out,
		}
		return C.zova_database_read_tracking_page(&request)
	})
	if err != nil {
		return page, err
	}
	defer C.zova_tracking_page_free(out)
	page = TrackingPage{
		Entries:     make([]TrackingEntry, int(out.len)),
		Columns:     make([]string, int(out.column_count)),
		Cursor:      C.GoBytes(unsafe.Pointer(out.cursor), C.int(out.cursor_len)),
		AckRevision: int64(out.ack_revision),
		Head:        int64(out.head),
		ReachedHead: out.reached_head != 0,
	}
	if out.column_count > 0 {
		for i, column := range unsafe.Slice(out.columns, int(out.column_count)) {
			page.Columns[i] = C.GoString(column)
		}
	}
	if out.len > 0 {
		for i, entry := range unsafe.Slice(out.entries, int(out.len)) {
			page.Entries[i] = TrackingEntry{
				Revision: int64(entry.revision),
				Key:      trackingValues(entry.key, entry.key_len),
				RowState: TrackingRowState(entry.row_state),
			}
			if page.Entries[i].RowState == TrackingRowPresent {
				page.Entries[i].Row = trackingValues(entry.row, out.column_count)
			}
		}
	}
	return page, nil
}

// AcknowledgeTracking records that consumer applied every change through
// revision, at most the head.
func (db *DB) AcknowledgeTracking(table, consumer string, revision int64) error {
	return db.trackingConsumerCall(table, consumer, func(cTable, cConsumer *C.char) C.zova_status {
		request := C.zova_database_acknowledge_tracking_request{
			db: db.ptr, table: cTable, consumer: cConsumer, revision: C.int64_t(revision),
		}
		return C.zova_database_acknowledge_tracking(&request)
	})
}

// MaintainTracking runs one bounded maintenance transaction and reports
// whether work remains.
func (db *DB) MaintainTracking(table string) (bool, error) {
	out := (*C.uint8_t)(C.calloc(1, 1))
	defer C.free(unsafe.Pointer(out))
	err := db.trackingTableCall(table, func(cTable *C.char) C.zova_status {
		request := C.zova_database_maintain_tracking_request{db: db.ptr, table: cTable, out_more: out}
		return C.zova_database_maintain_tracking(&request)
	})
	return err == nil && *out != 0, err
}

// ResetTracking drops the table's history and starts a new incarnation.
func (db *DB) ResetTracking(table string) error {
	return db.trackingTableCall(table, func(cTable *C.char) C.zova_status {
		return C.zova_database_reset_tracking(db.ptr, cTable)
	})
}

// TrackingStatus returns the table's tracking state; physicalPages counts the
// history's pages.
func (db *DB) TrackingStatus(table string, physicalPages bool) (TrackingStatus, error) {
	var status TrackingStatus
	out := (*C.zova_tracking_status)(C.calloc(1, C.size_t(unsafe.Sizeof(C.zova_tracking_status{}))))
	out.struct_size = C.uint32_t(unsafe.Sizeof(*out))
	defer C.free(unsafe.Pointer(out))
	err := db.trackingTableCall(table, func(cTable *C.char) C.zova_status {
		var pages C.uint8_t
		if physicalPages {
			pages = 1
		}
		request := C.zova_database_tracking_status_request{db: db.ptr, table: cTable, physical_pages: pages, out_status: out}
		return C.zova_database_tracking_status(&request)
	})
	if err != nil {
		return status, err
	}
	defer C.zova_tracking_status_free(out)
	status = TrackingStatus{
		ID:                int64(out.id),
		Orphaned:          out.table == nil,
		Incarnation:       int64(out.incarnation),
		Head:              int64(out.head),
		Floor:             int64(out.floor),
		RowsRetained:      int64(out.rows_retained),
		BytesRetained:     int64(out.bytes_retained),
		RowsReclaimable:   int64(out.rows_reclaimable),
		BytesReclaimable:  int64(out.bytes_reclaimable),
		EnforcementBehind: out.enforcement_behind != 0,
		OversizedRevision: out.oversized_revision != 0,
		Refused:           uint64(out.refused),
		PhysicalPages:     int64(out.physical_pages),
		Budgets: TrackingBudgets{
			Keys:                  uint64(out.budgets.keys),
			Bytes:                 uint64(out.budgets.bytes),
			RetainedMultiplier:    uint32(out.budgets.retained_multiplier),
			ReclaimableMultiplier: uint32(out.budgets.reclaimable_multiplier),
		},
		Consumers: make([]TrackingConsumerStatus, int(out.consumer_count)),
	}
	if out.table != nil {
		status.Table = C.GoString(out.table)
	}
	if out.consumer_count > 0 {
		for i, element := range unsafe.Slice(out.consumers, int(out.consumer_count)) {
			consumer := readElement(element)
			status.Consumers[i] = TrackingConsumerStatus{
				Name:     C.GoString(consumer.name),
				Revision: int64(consumer.revision),
				Lag:      int64(consumer.lag),
				Expiry:   TrackingExpiry(consumer.expiry),
				Stale:    consumer.stale != 0,
			}
		}
	}
	return status, nil
}
