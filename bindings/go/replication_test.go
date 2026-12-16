package zova

import (
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestReplicationStatusesHaveTheirStableValuesAndNames(t *testing.T) {
	for _, entry := range []struct {
		status Status
		code   int
		name   string
	}{
		{StatusReplicationBackpressure, 100, "ZOVA_REPLICATION_BACKPRESSURE"},
		{StatusReplicationHistoryInvalidated, 101, "ZOVA_REPLICATION_HISTORY_INVALIDATED"},
		{StatusReplicationHistoryUnavailable, 102, "ZOVA_REPLICATION_HISTORY_UNAVAILABLE"},
		{StatusReplicationHistoryDiscontinuity, 103, "ZOVA_REPLICATION_HISTORY_DISCONTINUITY"},
		{StatusReplicationHistoryMismatch, 104, "ZOVA_REPLICATION_HISTORY_MISMATCH"},
		{StatusReplicationEnvelopeNotReady, 105, "ZOVA_REPLICATION_ENVELOPE_NOT_READY"},
		{StatusReplicationEnvelopeOutOfOrder, 106, "ZOVA_REPLICATION_ENVELOPE_OUT_OF_ORDER"},
		{StatusReplicationNeedsBootstrap, 107, "ZOVA_REPLICATION_NEEDS_BOOTSTRAP"},
		{StatusReplicationStandby, 108, "ZOVA_REPLICATION_STANDBY"},
		{StatusReplicationEnvelopeCorrupt, 109, "ZOVA_REPLICATION_ENVELOPE_CORRUPT"},
	} {
		if int(entry.status) != entry.code {
			t.Fatalf("%s: got %d, want %d", entry.name, entry.status, entry.code)
		}
		if got := StatusName(entry.status); got != entry.name {
			t.Fatalf("status %d name: got %q, want %q", entry.status, got, entry.name)
		}
	}
}

func TestEnableAndDisableReplicationOnACWALSet(t *testing.T) {
	path := tempZovaPath(t, "replication")
	db, err := CreateWithOptions(path, CreateOptions{CommitProtocol: CommitProtocolPlainWAL})
	must(t, err)
	defer db.Close()
	// Replication needs CWAL; a plain WAL set refuses it.
	err = db.EnableReplication(ReplicationOptions{})
	if errorStatusIs(err, StatusUnsupportedZovaVersion) {
		failIfCWALRequired(t)
		return
	}
	wantStatus(t, err, StatusMisuse, "enable on a plain WAL set")
	wantStatus(t, db.DisableReplication(), StatusMisuse, "disable on a plain WAL set")
	err = db.SetCommitProtocol(CommitProtocolCWAL)
	if errorStatusIs(err, StatusUnsupportedZovaVersion) {
		failIfCWALRequired(t)
		return
	}
	must(t, err)
	must(t, db.Exec("create table rows(x); insert into rows values (1)"))
	must(t, db.DisableReplication())
	wantStatus(t, db.EnableReplication(ReplicationOptions{Policy: 9}), StatusInvalidArgument, "an unknown policy")
	must(t, db.EnableReplication(ReplicationOptions{Policy: ReplicationPolicyRetain, CopyLagLimitBytes: 1 << 20}))
	// An enabled set is left as it is, and stays writable.
	must(t, db.EnableReplication(ReplicationOptions{}))
	must(t, db.Exec("insert into rows values (2)"))
	must(t, db.DisableReplication())
	protocol, err := db.CommitProtocol()
	must(t, err)
	if protocol != CommitProtocolCWAL {
		t.Fatalf("protocol after disable: got %v", protocol)
	}
}

func TestAStandbyWithoutABootstrapNeedsOne(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "standby.zova")
	_, err := OpenStandby(path)
	if errorStatusIs(err, StatusUnsupportedZovaVersion) {
		failIfCWALRequired(t)
		return
	}
	wantStatus(t, err, StatusReplicationNeedsBootstrap, "open a standby that does not exist")
	err = CreateStandby(path, filepath.Join(dir, "missing"))
	wantStatus(t, err, StatusReplicationNeedsBootstrap, "create from a missing bootstrap")
	if !strings.Contains(err.Error(), "bootstrap") {
		t.Fatalf("message: %v", err)
	}
	var closed *Standby
	if err := closed.Receive([]byte("x")); !errorStatusIs(err, StatusMisuse) {
		t.Fatalf("receive on a nil standby: %v", err)
	}
}

func TestProducerCutsEnvelopesAndRemintStartsANewHistory(t *testing.T) {
	path := tempZovaPath(t, "producer")
	db, err := CreateWithOptions(path, CreateOptions{CommitProtocol: CommitProtocolPlainWAL})
	must(t, err)
	defer db.Close()
	// Any handle reports a status; a set without replication is not enabled.
	status, err := db.ReplicationStatus()
	must(t, err)
	if status.Enabled || status.HistoryID != "" {
		t.Fatalf("status of a plain set: %+v", status)
	}
	err = db.SetCommitProtocol(CommitProtocolCWAL)
	if errorStatusIs(err, StatusUnsupportedZovaVersion) {
		failIfCWALRequired(t)
		return
	}
	must(t, err)
	must(t, db.Exec("create table rows(x); insert into rows values (1)"))
	wantStatus(t, db.SetReplicationOptions(ReplicationOptions{}), StatusMisuse, "options without replication")
	must(t, db.EnableReplication(ReplicationOptions{MinCutIntervalMs: 5}))
	must(t, db.SetReplicationOptions(ReplicationOptions{Policy: ReplicationPolicyRetain, MinCutIntervalMs: 5}))
	status, err = db.ReplicationStatus()
	must(t, err)
	if !status.Enabled || status.ProducerRunning || status.Invalidated || len(status.HistoryID) != 32 {
		t.Fatalf("status after enable: %+v", status)
	}
	start, err := db.HistoryPosition()
	must(t, err)
	if start.HistoryID != status.HistoryID || start.K != 0 {
		t.Fatalf("position after enable: %+v", start)
	}
	_, err = db.ReadEnvelope(start.HistoryID, 1)
	wantStatus(t, err, StatusReplicationEnvelopeNotReady, "an envelope not cut yet")
	_, err = db.ReadEnvelope("short", 1)
	wantStatus(t, err, StatusInvalidArgument, "a short history id")

	producer, err := OpenProducer(path, ProducerOptions{MinCutIntervalMs: 5})
	must(t, err)
	defer producer.Close()
	_, err = OpenProducer(path, ProducerOptions{})
	wantStatus(t, err, StatusBusy, "a second producer")
	status, err = db.ReplicationStatus()
	must(t, err)
	if !status.ProducerRunning {
		t.Fatalf("status with a producer: %+v", status)
	}
	done := make(chan error, 1)
	go func() { done <- producer.Run() }()
	must(t, db.Exec("insert into rows values (2)"))
	deadline := time.Now().Add(5 * time.Second)
	for {
		position, err := db.HistoryPosition()
		must(t, err)
		if position.K > 0 || time.Now().After(deadline) {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	must(t, producer.Close())
	must(t, <-done)
	cut, err := db.HistoryPosition()
	must(t, err)
	if cut.K == 0 {
		t.Fatal("the producer cut nothing")
	}
	for k := uint64(1); k <= cut.K; k++ {
		envelope, err := db.ReadEnvelope(cut.HistoryID, k)
		must(t, err)
		if len(envelope) == 0 {
			t.Fatalf("envelope %d is empty", k)
		}
	}

	must(t, db.RemintHistory())
	status, err = db.ReplicationStatus()
	must(t, err)
	if status.HistoryID == start.HistoryID || status.LastK != 0 || status.Invalidated {
		t.Fatalf("status after remint: %+v", status)
	}
	_, err = db.ReadEnvelope(start.HistoryID, 1)
	wantStatus(t, err, StatusReplicationHistoryMismatch, "the old history")
}

func TestCommitTokensRoundTripAndNameTheHistory(t *testing.T) {
	_, err := CommitTokenFromBytes(make([]byte, CommitTokenLen))
	wantStatus(t, err, StatusInvalidArgument, "an all-zero token")
	_, err = CommitTokenFromBytes([]byte{1, 2, 3})
	wantStatus(t, err, StatusInvalidArgument, "a short token")
	var closed *Standby
	if _, err := closed.Wait(CommitToken{}, StandbyApplied, 0); !errorStatusIs(err, StatusMisuse) {
		t.Fatalf("wait on a nil standby: %v", err)
	}
	if _, err := closed.Promote(); !errorStatusIs(err, StatusMisuse) {
		t.Fatalf("promote a nil standby: %v", err)
	}

	path := tempZovaPath(t, "token")
	db, err := CreateWithOptions(path, CreateOptions{CommitProtocol: CommitProtocolPlainWAL})
	must(t, err)
	defer db.Close()
	err = db.SetCommitProtocol(CommitProtocolCWAL)
	if errorStatusIs(err, StatusUnsupportedZovaVersion) {
		failIfCWALRequired(t)
		return
	}
	must(t, err)
	must(t, db.Exec("create table rows(x)"))
	_, err = db.CommitToken()
	wantStatus(t, err, StatusMisuse, "a token without replication")
	must(t, db.EnableReplication(ReplicationOptions{}))
	token, err := db.CommitToken()
	must(t, err)
	position, err := token.Position()
	must(t, err)
	history, err := db.HistoryPosition()
	must(t, err)
	// The enable's reopen adopted the new history in main's first commit
	// (#402), not yet cut: the token names the next envelope, K 1.
	if position.HistoryID != history.HistoryID || history.K != 0 || position.K != 1 {
		t.Fatalf("token position %+v, history %+v", position, history)
	}
	again, err := CommitTokenFromBytes(token[:])
	must(t, err)
	if again != token {
		t.Fatal("a token does not round-trip through its bytes")
	}
	reserved := token
	reserved[CommitTokenLen-1] = 1
	_, err = CommitTokenFromBytes(reserved[:])
	wantStatus(t, err, StatusInvalidArgument, "nonzero reserved bytes")
	// A commit the producer has not cut yet needs the next envelope.
	must(t, db.Exec("insert into rows values (1)"))
	token, err = db.CommitToken()
	must(t, err)
	position, err = token.Position()
	must(t, err)
	if position.K != 1 {
		t.Fatalf("token after a commit: %+v", position)
	}
	must(t, db.Exec("begin; insert into rows values (2)"))
	_, err = db.CommitToken()
	wantStatus(t, err, StatusObjectTransactionActive, "a token inside a transaction")
	must(t, db.Exec("commit"))
}

func TestExportShipWaitAcknowledgeAndPromote(t *testing.T) {
	path := tempZovaPath(t, "source")
	bootstrap := tempZovaPath(t, "bootstrap")
	standbyPath := tempZovaPath(t, "standby")
	db, err := CreateWithOptions(path, CreateOptions{CommitProtocol: CommitProtocolPlainWAL})
	must(t, err)
	defer db.Close()
	err = db.SetCommitProtocol(CommitProtocolCWAL)
	if errorStatusIs(err, StatusUnsupportedZovaVersion) {
		failIfCWALRequired(t)
		return
	}
	must(t, err)
	must(t, db.Exec("create table rows(x); insert into rows values (1)"))
	_, err = db.ExportBootstrap(bootstrap, "")
	wantStatus(t, err, StatusMisuse, "an export without replication")
	// C would read these up to the NUL: another directory or standby.
	zeros := ReplicationPosition{HistoryID: strings.Repeat("0", 32)}
	_, err = db.ExportBootstrap(bootstrap+"\x00x", "")
	wantStatus(t, err, StatusInvalidArgument, "a NUL in the directory")
	_, err = db.ExportBootstrap(bootstrap, "s1\x00x")
	wantStatus(t, err, StatusInvalidArgument, "a NUL in the exported standby's name")
	wantStatus(t, db.Acknowledge("s1\x00x", zeros, zeros), StatusInvalidArgument, "a NUL in an acknowledgement's name")
	wantStatus(t, db.ForgetStandby("s1\x00x"), StatusInvalidArgument, "a NUL in a forgotten name")
	must(t, db.EnableReplication(ReplicationOptions{MinCutIntervalMs: 5}))
	exported, err := db.ExportBootstrap(bootstrap, "s1")
	must(t, err)
	must(t, CreateStandby(standbyPath, bootstrap))
	standby, err := OpenStandby(standbyPath)
	must(t, err)

	// A commit after the export, its token, and the producer's cut of it.
	must(t, db.Exec("insert into rows values (2)"))
	token, err := db.CommitToken()
	must(t, err)
	reached, err := standby.Wait(token, StandbyReceived, 0)
	must(t, err)
	if reached {
		t.Fatal("a standby reached a token before receiving anything")
	}
	producer, err := OpenProducer(path, ProducerOptions{MinCutIntervalMs: 5})
	must(t, err)
	done := make(chan error, 1)
	go func() { done <- producer.Run() }()
	deadline := time.Now().Add(5 * time.Second)
	for {
		position, err := db.HistoryPosition()
		must(t, err)
		if position.K > exported.K || time.Now().After(deadline) {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	producer.Stop()
	must(t, <-done)
	must(t, producer.Close())
	last, err := db.HistoryPosition()
	must(t, err)
	if last.K <= exported.K {
		t.Fatal("the producer cut nothing after the export")
	}

	// Another goroutine waits for the apply while this one ships.
	type result struct {
		reached bool
		err     error
	}
	applied := make(chan result, 1)
	go func() {
		reached, err := standby.Wait(token, StandbyApplied, 10*time.Second)
		applied <- result{reached, err}
	}()
	for k := exported.K + 1; k <= last.K; k++ {
		envelope, err := db.ReadEnvelope(last.HistoryID, k)
		must(t, err)
		must(t, standby.Receive(envelope))
	}
	_, err = standby.Apply(0)
	must(t, err)
	if r := <-applied; r.err != nil || !r.reached {
		t.Fatalf("wait for the apply: %v %v", r.reached, r.err)
	}

	open, err := standby.OpenPreparedRecords()
	must(t, err)
	if open != 0 {
		t.Fatalf("open prepared records %d", open)
	}
	positions, err := standby.Positions()
	must(t, err)
	if positions.Applied != last {
		t.Fatalf("applied %+v, want %+v", positions.Applied, last)
	}
	must(t, db.Acknowledge("s1", positions.Received, positions.Applied))
	behind := positions.Received
	behind.K--
	wantStatus(t, db.Acknowledge("s1", behind, positions.Applied), StatusInvalidArgument, "applied past received")
	wantStatus(t, db.Acknowledge("s1", ReplicationPosition{HistoryID: "short", K: 1}, positions.Applied), StatusInvalidArgument, "a short history id")
	must(t, db.ForgetStandby("s1"))
	must(t, db.ForgetStandby("never-registered"))

	// A wait blocked when the standby closes ends with StatusMisuse.
	must(t, db.Exec("insert into rows values (3)"))
	later, err := db.CommitToken()
	must(t, err)
	closed := make(chan result, 1)
	go func() {
		reached, err := standby.Wait(later, StandbyApplied, -1)
		closed <- result{reached, err}
	}()
	time.Sleep(20 * time.Millisecond)
	must(t, standby.Close())
	if r := <-closed; r.reached || !errorStatusIs(r.err, StatusMisuse) {
		t.Fatalf("wait across close: %v %v", r.reached, r.err)
	}

	// A standby refuses prepared transactions.
	reader, err := OpenWithOptions(standbyPath, OpenOptions{ReadOnly: true})
	must(t, err)
	refused := reader.BeginPreparable(PreparableScope{Writes: []PreparedMember{PreparedMain}})
	wantStatus(t, refused, StatusReplicationStandby, "a prepare on a standby")
	if !IsDefinitelyNotPrepared(refused) {
		t.Fatal("a standby's refusal is a no vote")
	}
	must(t, reader.Close())

	standby, err = OpenStandby(standbyPath)
	must(t, err)
	promoted, err := standby.Promote()
	must(t, err)
	if promoted != last {
		t.Fatalf("promoted at %+v, want %+v", promoted, last)
	}
	writer, err := Open(standbyPath)
	must(t, err)
	defer writer.Close()
	must(t, writer.Exec("insert into rows values (4)"))
}
