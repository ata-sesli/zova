package zova

import (
	"reflect"
	"testing"
)

var testTrackingBudgets = TrackingBudgets{Keys: 1000, Bytes: 1 << 20}

func TestTrackingStatusesHaveTheirStableValuesAndNames(t *testing.T) {
	for _, entry := range []struct {
		status Status
		code   int
		name   string
	}{
		{StatusTrackingBackpressure, 113, "ZOVA_TRACKING_BACKPRESSURE"},
		{StatusTrackingExpired, 114, "ZOVA_TRACKING_EXPIRED"},
		{StatusTrackingIncarnationChanged, 115, "ZOVA_TRACKING_INCARNATION_CHANGED"},
		{StatusTrackingNotTracked, 116, "ZOVA_TRACKING_NOT_TRACKED"},
		{StatusTrackingAlreadyTracked, 117, "ZOVA_TRACKING_ALREADY_TRACKED"},
		{StatusTrackingConsumerNotFound, 118, "ZOVA_TRACKING_CONSUMER_NOT_FOUND"},
		{StatusTrackingOrphaned, 119, "ZOVA_TRACKING_ORPHANED"},
	} {
		if int(entry.status) != entry.code {
			t.Fatalf("%s: got %d, want %d", entry.name, entry.status, entry.code)
		}
		if got := StatusName(entry.status); got != entry.name {
			t.Fatalf("status %d name: got %q, want %q", entry.status, got, entry.name)
		}
	}
}

func TestTrackingPagesAcknowledgeASafeBoundary(t *testing.T) {
	db, err := CreateMemory()
	must(t, err)
	defer db.Close()
	must(t, db.Exec("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)"))
	must(t, db.TrackTable("t", testTrackingBudgets))
	wantStatus(t, db.TrackTable("t", testTrackingBudgets), StatusTrackingAlreadyTracked, "track twice")
	unread, err := db.TrackingStatus("t", false)
	must(t, err)
	if len(unread.Consumers) != 0 {
		t.Fatalf("consumers before any registered: %#v", unread.Consumers)
	}
	revision, err := db.RegisterTrackingConsumer("t", "c", TrackingConsumerOptions{})
	must(t, err)
	if revision != 0 {
		t.Fatalf("registered at %d, want 0", revision)
	}
	must(t, db.Exec("INSERT INTO t(id, v) VALUES (1, 'a'), (2, 'b')"))
	must(t, db.Exec("DELETE FROM t WHERE id = 1"))
	must(t, db.Exec("INSERT INTO t(id, v) VALUES (3, 'c')"))

	first, err := db.ReadTrackingPage("t", "c", nil, TrackingReadOptions{Limit: 2})
	must(t, err)
	if !reflect.DeepEqual(first.Columns, []string{"id", "v"}) {
		t.Fatalf("columns %v", first.Columns)
	}
	want := []TrackingEntry{
		{Revision: 1, Key: []any{int64(2)}, RowState: TrackingRowPresent, Row: []any{int64(2), "b"}},
		{Revision: 2, Key: []any{int64(1)}, RowState: TrackingRowDeleted},
	}
	if !reflect.DeepEqual(first.Entries, want) {
		t.Fatalf("entries %#v", first.Entries)
	}
	if first.AckRevision != 2 || first.Head != 3 || first.ReachedHead {
		t.Fatalf("page bounds ack %d head %d reached %v", first.AckRevision, first.Head, first.ReachedHead)
	}

	second, err := db.ReadTrackingPage("t", "c", first.Cursor, TrackingReadOptions{KeysOnly: true})
	must(t, err)
	if len(second.Entries) != 1 || second.Entries[0].RowState != TrackingRowNotRead || !second.ReachedHead || second.AckRevision != 3 {
		t.Fatalf("second page %#v", second)
	}
	wantStatus(t, db.AcknowledgeTracking("t", "c", 4), StatusInvalidArgument, "ack past head")
	must(t, db.AcknowledgeTracking("t", "c", second.AckRevision))

	status, err := db.TrackingStatus("t", false)
	must(t, err)
	if status.Table != "t" || status.Orphaned || status.Head != 3 || status.PhysicalPages != -1 {
		t.Fatalf("status %#v", status)
	}
	if status.Budgets != (TrackingBudgets{Keys: 1000, Bytes: 1 << 20, RetainedMultiplier: 2, ReclaimableMultiplier: 1}) {
		t.Fatalf("budgets %#v", status.Budgets)
	}
	if !reflect.DeepEqual(status.Consumers, []TrackingConsumerStatus{{Name: "c", Revision: 3}}) {
		t.Fatalf("consumers %#v", status.Consumers)
	}
	pages, err := db.TrackingStatus("t", true)
	must(t, err)
	if pages.PhysicalPages <= 0 {
		t.Fatalf("physical pages %d", pages.PhysicalPages)
	}
}

func TestTrackingRefusesStaleCursorsAndReportsExpiry(t *testing.T) {
	db, err := CreateMemory()
	must(t, err)
	defer db.Close()
	must(t, db.Exec("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)"))
	must(t, db.TrackTable("t", testTrackingBudgets))
	_, err = db.RegisterTrackingConsumer("t", "c", TrackingConsumerOptions{})
	must(t, err)
	must(t, db.Exec("INSERT INTO t(id, v) VALUES (1, 'a')"))
	page, err := db.ReadTrackingPage("t", "c", nil, TrackingReadOptions{})
	must(t, err)

	_, err = db.RegisterTrackingConsumer("t", "c", TrackingConsumerOptions{})
	must(t, err)
	_, err = db.ReadTrackingPage("t", "c", page.Cursor, TrackingReadOptions{})
	wantStatus(t, err, StatusTrackingIncarnationChanged, "cursor after re-registration")
	page, err = db.ReadTrackingPage("t", "c", nil, TrackingReadOptions{})
	must(t, err)
	must(t, db.ResetTracking("t"))
	_, err = db.ReadTrackingPage("t", "c", page.Cursor, TrackingReadOptions{})
	wantStatus(t, err, StatusTrackingIncarnationChanged, "cursor after reset")

	_, err = db.RegisterTrackingConsumer("t", "c", TrackingConsumerOptions{LagLimit: 1})
	must(t, err)
	// Two revisions: lag 2 exceeds the limit.
	must(t, db.Exec("INSERT INTO t(id, v) VALUES (2, 'b')"))
	must(t, db.Exec("INSERT INTO t(id, v) VALUES (3, 'c')"))
	for {
		more, err := db.MaintainTracking("t")
		must(t, err)
		if !more {
			break
		}
	}
	expiry, err := db.TrackingConsumerExpiry("t", "c")
	must(t, err)
	if expiry != TrackingExpiryLagLimit {
		t.Fatalf("expiry %d", expiry)
	}
	_, err = db.ReadTrackingPage("t", "c", nil, TrackingReadOptions{})
	wantStatus(t, err, StatusTrackingExpired, "read after expiry")

	must(t, db.UnregisterTrackingConsumer("t", "c"))
	_, err = db.ReadTrackingPage("t", "c", nil, TrackingReadOptions{})
	wantStatus(t, err, StatusTrackingConsumerNotFound, "read after unregister")
	_, err = db.RegisterTrackingConsumer("t", "c", TrackingConsumerOptions{LagLimit: -1})
	wantStatus(t, err, StatusInvalidArgument, "negative lag limit")

	must(t, db.SetTrackingBudgets("t", TrackingBudgets{Keys: 1, Bytes: 1 << 20, RetainedMultiplier: 1}))
	_, err = db.RegisterTrackingConsumer("t", "d", TrackingConsumerOptions{})
	must(t, err)
	// A write is refused when the history is already past a hard limit as
	// it starts. Each commit reclaims a bounded number of rows, so one large
	// transaction leaves the table past the limit; one-row writes would
	// instead expire d by the key budget and reclaim its history as they go.
	must(t, db.Exec("WITH RECURSIVE n(i) AS (SELECT 10 UNION ALL SELECT i + 1 FROM n WHERE i < 5009) INSERT INTO t(id) SELECT i FROM n"))
	refused := db.Exec("INSERT INTO t(id) VALUES (9000)")
	wantStatus(t, refused, StatusTrackingBackpressure, "write past the hard limit")
	if got := queryInt(t, db, "SELECT count(*) FROM t WHERE id = 9000"); got != 0 {
		t.Fatalf("refused write left %d rows", got)
	}
	if status, err := db.TrackingStatus("t", false); err != nil || status.Refused == 0 {
		t.Fatalf("refused count: %v %#v", err, status)
	}

	// d may have expired past the key budget; an expired consumer reports
	// its expiry before the table's state.
	_, err = db.RegisterTrackingConsumer("t", "o", TrackingConsumerOptions{})
	must(t, err)
	must(t, db.Exec("DROP TABLE t"))
	_, err = db.ReadTrackingPage("t", "o", nil, TrackingReadOptions{})
	wantStatus(t, err, StatusTrackingOrphaned, "read an orphaned table")
	status, err := db.TrackingStatus("t", false)
	must(t, err)
	if !status.Orphaned || status.Table != "" {
		t.Fatalf("orphaned status %#v", status)
	}
	must(t, db.UntrackTable("t"))
	_, err = db.TrackingStatus("t", false)
	wantStatus(t, err, StatusTrackingNotTracked, "status after untrack")
}

func TestTrackingRecordsWritesOfAHandleOpenedBeforeTracking(t *testing.T) {
	path := tempZovaPath(t, "tracking")
	first, err := Create(path)
	must(t, err)
	defer first.Close()
	second, err := Open(path)
	must(t, err)
	defer second.Close()
	must(t, first.Exec("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)"))
	must(t, first.TrackTable("t", testTrackingBudgets))
	_, err = first.RegisterTrackingConsumer("t", "c", TrackingConsumerOptions{})
	must(t, err)
	must(t, second.Exec("INSERT INTO t(id, v) VALUES (7, 'x')"))
	page, err := first.ReadTrackingPage("t", "c", nil, TrackingReadOptions{})
	must(t, err)
	if len(page.Entries) != 1 || !reflect.DeepEqual(page.Entries[0].Key, []any{int64(7)}) {
		t.Fatalf("entries %#v", page.Entries)
	}
}
