package zova

import (
	"path/filepath"
	"strings"
	"testing"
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
