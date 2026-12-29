package zova

import (
	"path/filepath"
	"testing"
	"time"
)

func TestPreparedStatusesHaveTheirStableValuesAndNames(t *testing.T) {
	for _, entry := range []struct {
		status Status
		code   int
		name   string
	}{
		{StatusPreparedIDInUse, 110, "ZOVA_PREPARED_ID_IN_USE"},
		{StatusPreparedMemberChanged, 111, "ZOVA_PREPARED_MEMBER_CHANGED"},
	} {
		if int(entry.status) != entry.code {
			t.Fatalf("%s: got %d, want %d", entry.name, entry.status, entry.code)
		}
		if got := StatusName(entry.status); got != entry.name {
			t.Fatalf("status %d name: got %q, want %q", entry.status, got, entry.name)
		}
	}
}

func TestPreparedTransactionsRoundTripAndBusyPoints(t *testing.T) {
	path := tempZovaPath(t, "prepared")
	db, err := Create(path)
	must(t, err)
	defer db.Close()
	must(t, db.SetBusyTimeout(5000))
	must(t, db.Exec("create table t(x)"))
	scope := PreparableScope{Writes: []PreparedMember{PreparedMain}}
	must(t, db.BeginPreparable(scope))
	must(t, db.Exec("insert into t values (1)"))
	xid := PreparedXID{0x51, 0x51, 0x51, 0x51, 0x51, 0x51, 0x51, 0x51, 0x51, 0x51, 0x51, 0x51, 0x51, 0x51, 0x51, 0x51}
	token, err := db.PrepareTransaction(xid)
	must(t, err)
	if token != (PreparedToken{State: PreparedTokenNotReplicated}) {
		t.Fatalf("token of a set without replication: %+v", token)
	}
	if got := queryInt(t, db, "select count(*) from t"); got != 0 {
		t.Fatalf("a prepared row is visible: %d", got)
	}
	outcome, err := db.PreparedOutcome(xid)
	must(t, err)
	if outcome != PreparedOutcomePrepared {
		t.Fatalf("outcome: got %d", outcome)
	}
	listed, err := db.PreparedTransactions()
	must(t, err)
	if len(listed) != 1 || listed[0].XID != xid || !listed[0].Installed {
		t.Fatalf("listed: %+v", listed)
	}

	// A held member: Busy at once; a retry in the same transaction is Busy,
	// then Conflict after resolution.
	other, err := OpenWithOptions(path, OpenOptions{BusyTimeoutMS: 5000})
	must(t, err)
	defer other.Close()
	must(t, other.Begin())
	started := time.Now()
	wantStatus(t, other.Exec("insert into t values (9)"), StatusBusy, "a write to a held member")
	if time.Since(started) > 2*time.Second {
		t.Fatalf("the refusal waited %v", time.Since(started))
	}
	wantStatus(t, other.Exec("insert into t values (9)"), StatusBusy, "a retry while held")
	_, err = db.ForgetPrepared(xid)
	wantStatus(t, err, StatusBusy, "forget while held")

	resolution, err := db.ResolvePrepared(xid, PreparedCommit)
	must(t, err)
	if resolution != (PreparedResolution{Outcome: PreparedOutcomeCommitted, Recorded: true}) {
		t.Fatalf("resolution: %+v", resolution)
	}
	resolution, err = db.ResolvePrepared(xid, PreparedAbort)
	must(t, err)
	if resolution != (PreparedResolution{Outcome: PreparedOutcomeCommitted, Recorded: false}) {
		t.Fatalf("opposite retry: %+v", resolution)
	}
	wantStatus(t, other.Exec("insert into t values (9)"), StatusConflict, "a retry after resolution")
	must(t, other.Rollback())
	must(t, other.Exec("insert into t values (9)"))
	if got := queryInt(t, db, "select count(*) from t"); got != 2 {
		t.Fatalf("rows: %d", got)
	}

	// A recorded id is in use: nothing prepared.
	must(t, db.BeginPreparable(scope))
	must(t, db.Exec("insert into t values (2)"))
	_, err = db.PrepareTransaction(xid)
	wantStatus(t, err, StatusPreparedIDInUse, "a reused id")
	if !IsDefinitelyNotPrepared(err) {
		t.Fatalf("a reused id may be prepared")
	}
	forgotten, err := db.ForgetPrepared(xid)
	must(t, err)
	if !forgotten {
		t.Fatalf("nothing forgotten")
	}
	outcome, err = db.PreparedOutcome(xid)
	must(t, err)
	if outcome != PreparedOutcomeUnknown {
		t.Fatalf("outcome after forget: %d", outcome)
	}
	_, err = db.PreparedOutcome(PreparedXID{})
	wantStatus(t, err, StatusInvalidArgument, "an all-zero id")
	must(t, other.Close())

	// Resolved before the set replicated: its retry then has a token of the
	// new history. An unknown id has none.
	earlier := PreparedXID{0x52}
	must(t, db.BeginPreparable(scope))
	must(t, db.Exec("insert into t values (3)"))
	_, err = db.PrepareTransaction(earlier)
	must(t, err)
	_, err = db.ResolvePrepared(earlier, PreparedCommit)
	must(t, err)
	must(t, db.EnableReplication(ReplicationOptions{}))
	resolution, err = db.ResolvePrepared(earlier, PreparedAbort)
	must(t, err)
	if resolution.Outcome != PreparedOutcomeCommitted || resolution.Recorded || resolution.Token.State != PreparedTokenAvailable {
		t.Fatalf("a retry on a replicating set: %+v", resolution)
	}
	covered, err := resolution.Token.Token.Position()
	must(t, err)
	source, err := db.HistoryPosition()
	must(t, err)
	if covered.HistoryID != source.HistoryID {
		t.Fatalf("token history: got %q, want %q", covered.HistoryID, source.HistoryID)
	}
	resolution, err = db.ResolvePrepared(xid, PreparedAbort)
	must(t, err)
	if resolution != (PreparedResolution{Outcome: PreparedOutcomeUnknown, Token: PreparedToken{State: PreparedTokenUnavailable}}) {
		t.Fatalf("an unknown id on a replicating set: %+v", resolution)
	}

	// A prepare on the replicating set has a token too.
	replicated := PreparedXID{0x53}
	must(t, db.BeginPreparable(scope))
	must(t, db.Exec("insert into t values (4)"))
	token, err = db.PrepareTransaction(replicated)
	must(t, err)
	if token.State != PreparedTokenAvailable {
		t.Fatalf("a prepare on a replicating set: %+v", token)
	}
	// A standby lists it, as the promoted set would.
	dir := t.TempDir()
	bootstrap, standbyPath := filepath.Join(dir, "bootstrap"), filepath.Join(dir, "standby.zova")
	_, err = db.ExportBootstrap(bootstrap, "")
	must(t, err)
	must(t, CreateStandby(standbyPath, bootstrap))
	standby, err := OpenStandby(standbyPath)
	must(t, err)
	open, err := standby.OpenPreparedXIDs()
	must(t, err)
	if len(open) != 1 || open[0] != replicated {
		t.Fatalf("open prepared ids: %v", open)
	}
	must(t, standby.Close())
	resolution, err = db.ResolvePrepared(replicated, PreparedAbort)
	must(t, err)
	if resolution.Outcome != PreparedOutcomeAborted || !resolution.Recorded || resolution.Token.State != PreparedTokenAvailable {
		t.Fatalf("resolved on a replicating set: %+v", resolution)
	}
}

func TestAPrepareBesideAnOpenQueryChangesNothing(t *testing.T) {
	db, err := Create(tempZovaPath(t, "open-query"))
	must(t, err)
	defer db.Close()
	must(t, db.Exec("create table t(x)"))
	id, err := db.PutObject(make([]byte, 100))
	must(t, err)
	xid := PreparedXID{0x57}
	refused := func() {
		t.Helper()
		_, err := db.PrepareTransaction(xid)
		wantStatus(t, err, StatusObjectTransactionActive, "a prepare beside an open query")
		if !IsDefinitelyNotPrepared(err) {
			t.Fatalf("the refused transaction may be prepared")
		}
		listed, err := db.PreparedTransactions()
		must(t, err)
		if len(listed) != 0 {
			t.Fatalf("listed: %+v", listed)
		}
	}
	scope := PreparableScope{Writes: []PreparedMember{PreparedMain}}
	must(t, db.BeginPreparable(scope))
	must(t, db.Exec("insert into t values (1), (2)"))
	for _, sql := range []string{"select x from t", "insert into t values (3), (4) returning x"} {
		query, err := db.Prepare(sql)
		must(t, err)
		_, err = query.Step()
		must(t, err)
		refused()
		must(t, query.Close())
	}
	reader, err := db.ObjectReader(id)
	must(t, err)
	refused()
	must(t, reader.Close())
	// The transaction went on, and is prepared now.
	if got := queryInt(t, db, "select count(*) from t"); got != 4 {
		t.Fatalf("rows after the refusals: %d", got)
	}
	_, err = db.PrepareTransaction(xid)
	must(t, err)
	_, err = db.ResolvePrepared(xid, PreparedCommit)
	must(t, err)

	// Or it is rolled back.
	xid = PreparedXID{0x58}
	must(t, db.BeginPreparable(scope))
	must(t, db.Exec("delete from t"))
	query, err := db.Prepare("select 1")
	must(t, err)
	_, err = query.Step()
	must(t, err)
	refused()
	must(t, db.Rollback())
	must(t, query.Close())
	if got := queryInt(t, db, "select count(*) from t"); got != 4 {
		t.Fatalf("rows at the end: %d", got)
	}
}
