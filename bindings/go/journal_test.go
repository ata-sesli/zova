package zova

import (
	"os"
	"path/filepath"
	"testing"
)

// failIfCWALRequired fails a CWAL test that found a library built without
// CWAL when ZOVA_REQUIRE_CWAL=1, instead of letting it return or skip.
func failIfCWALRequired(t *testing.T) {
	t.Helper()
	if os.Getenv("ZOVA_REQUIRE_CWAL") == "1" {
		t.Fatal("ZOVA_REQUIRE_CWAL=1, but the native library was built without -Dexperimental-cwal")
	}
}

func TestSetJournalModeSwitchesAndReportsTheSet(t *testing.T) {
	path := tempZovaPath(t, "journal")
	db, err := Create(path)
	must(t, err)

	modes, err := db.JournalModes()
	must(t, err)
	if len(modes) != 1 || modes[0].Member != ProgressMemberMain || modes[0].JournalMode != JournalModeDelete {
		t.Fatalf("initial modes: got %+v", modes)
	}
	modes, err = db.SetJournalMode(JournalModeWAL)
	must(t, err)
	if modes[0].JournalMode != JournalModeWAL {
		t.Fatalf("switch to WAL: got %+v", modes)
	}
	if _, err := db.SetJournalMode(JournalModeOff); !errorStatusIs(err, StatusInvalidArgument) {
		t.Fatalf("journal mode off: got %v", err)
	}
	must(t, db.Begin())
	if _, err := db.SetJournalMode(JournalModeDelete); !errorStatusIs(err, StatusObjectTransactionActive) {
		t.Fatalf("switch in transaction: got %v", err)
	}
	if _, err := db.Checkpoint(CheckpointPassive); !errorStatusIs(err, StatusObjectTransactionActive) {
		t.Fatalf("checkpoint in transaction: got %v", err)
	}
	must(t, db.Rollback())

	must(t, db.Exec("create table rows(x); insert into rows values(1)"))
	members, err := db.Checkpoint(CheckpointPassive)
	must(t, err)
	if len(members) != 1 || members[0].JournalMode != JournalModeWAL || members[0].Busy ||
		members[0].WALFrames == 0 || members[0].WALFrames != members[0].CheckpointedFrames {
		t.Fatalf("passive checkpoint: got %+v", members)
	}
	members, err = db.Checkpoint(CheckpointTruncate)
	must(t, err)
	if members[0].WALFrames != 0 {
		t.Fatalf("truncate checkpoint: got %+v", members)
	}
	must(t, db.Close())

	// WAL is stored in the file.
	reopened, err := Open(path)
	must(t, err)
	defer reopened.Close()
	modes, err = reopened.JournalModes()
	must(t, err)
	if modes[0].JournalMode != JournalModeWAL {
		t.Fatalf("reopened modes: got %+v", modes)
	}
	modes, err = reopened.SetJournalMode(JournalModeDelete)
	must(t, err)
	if modes[0].JournalMode != JournalModeDelete {
		t.Fatalf("switch back: got %+v", modes)
	}
}

func TestInMemoryDatabaseKeepsMemoryJournalMode(t *testing.T) {
	db, err := CreateMemory()
	must(t, err)
	defer db.Close()
	modes, err := db.JournalModes()
	must(t, err)
	if len(modes) != 1 || modes[0].JournalMode != JournalModeMemory {
		t.Fatalf("memory modes: got %+v", modes)
	}
	if _, err := db.SetJournalMode(JournalModeWAL); !errorStatusIs(err, StatusInvalidArgument) {
		t.Fatalf("memory to WAL: got %v", err)
	}
}

func TestSetCommitProtocolSwitchesAWALSetOrReportsAnUnsupportedLibrary(t *testing.T) {
	for status, name := range map[Status]string{
		StatusCommitSetBroken:      "ZOVA_COMMIT_SET_BROKEN",
		StatusCommitSetNeedsRepair: "ZOVA_COMMIT_SET_NEEDS_REPAIR",
		StatusMemberOwned:          "ZOVA_MEMBER_OWNED",
	} {
		if got := StatusName(status); got != name {
			t.Fatalf("status %d name: got %q, want %q", status, got, name)
		}
	}

	path := tempZovaPath(t, "commit-protocol")
	db, err := Create(path)
	must(t, err)
	defer db.Close()
	if err := db.SetCommitProtocol(CommitProtocol(2)); !errorStatusIs(err, StatusInvalidArgument) {
		t.Fatalf("unknown protocol: got %v", err)
	}

	err = db.SetCommitProtocol(CommitProtocolCWAL)
	if errorStatusIs(err, StatusUnsupportedZovaVersion) {
		// A library built without -Dexperimental-cwal refuses either protocol.
		if err := db.SetCommitProtocol(CommitProtocolNone); !errorStatusIs(err, StatusUnsupportedZovaVersion) {
			t.Fatalf("none on an unsupported library: got %v", err)
		}
		failIfCWALRequired(t)
		return
	}
	if !errorStatusIs(err, StatusMisuse) {
		t.Fatalf("CWAL outside WAL mode: got %v", err)
	}

	_, err = db.SetJournalMode(JournalModeWAL)
	must(t, err)
	must(t, db.Exec("create table rows(x)"))
	must(t, db.Begin())
	if err := db.SetCommitProtocol(CommitProtocolCWAL); !errorStatusIs(err, StatusObjectTransactionActive) {
		t.Fatalf("switch in transaction: got %v", err)
	}
	must(t, db.Rollback())
	must(t, db.SetCommitProtocol(CommitProtocolCWAL))
	must(t, db.SetCommitProtocol(CommitProtocolCWAL))

	if second, err := Open(path); !errorStatusIs(err, StatusBusy) {
		if second != nil {
			second.Close()
		}
		t.Fatalf("second writer: got %v", err)
	}
	reader, err := OpenWithOptions(path, OpenOptions{ReadOnly: true})
	must(t, err)
	if err := reader.SetCommitProtocol(CommitProtocolNone); !errorStatusIs(err, StatusReadOnly) {
		t.Fatalf("switch on a reader: got %v", err)
	}
	must(t, reader.Close())

	must(t, db.Exec("insert into rows values(1)"))
	must(t, db.SetCommitProtocol(CommitProtocolNone))
	must(t, db.Exec("insert into rows values(2)"))
}

func TestCWALCommitsATransactionAcrossMainAndABoundStore(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "main.zova")
	store := filepath.Join(dir, "objects.zova")
	must(t, CreateStore(StoreRoleObject, store))
	setup, err := Create(path)
	must(t, err)
	must(t, setup.BindStore(StoreRoleObject, store))
	must(t, setup.Close())

	db, err := Open(path)
	must(t, err)
	defer db.Close()
	modes, err := db.SetJournalMode(JournalModeWAL)
	must(t, err)
	if len(modes) != 2 || modes[0].Member != ProgressMemberMain || modes[1].Member != ProgressMemberObjectStore {
		t.Fatalf("set members: got %+v", modes)
	}
	err = db.SetCommitProtocol(CommitProtocolCWAL)
	if errorStatusIs(err, StatusUnsupportedZovaVersion) {
		failIfCWALRequired(t)
		t.Skip("the native library was built without -Dexperimental-cwal")
	}
	must(t, err)
	// The set has one writer, and its bindings stay fixed while CWAL is on.
	if second, err := Open(path); !errorStatusIs(err, StatusBusy) {
		if second != nil {
			second.Close()
		}
		t.Fatalf("second writer: got %v", err)
	}
	info, err := db.BoundStore(StoreRoleObject)
	must(t, err)
	if info == nil || info.Path != store {
		t.Fatalf("bound info under CWAL: got %+v", info)
	}
	if err := db.UnbindStore(StoreRoleObject); !errorStatusIs(err, StatusMisuse) {
		t.Fatalf("unbind under CWAL: got %v", err)
	}

	must(t, db.Exec("create table rows(x)"))
	must(t, db.Begin())
	must(t, db.Exec("insert into rows values (1)"))
	kept, err := db.PutObject([]byte("committed with the row"))
	must(t, err)
	must(t, db.Commit())
	must(t, db.Begin())
	must(t, db.Exec("insert into rows values (2)"))
	lost, err := db.PutObject([]byte("rolled back with the row"))
	must(t, err)
	must(t, db.Rollback())

	reader, err := OpenWithOptions(path, OpenOptions{ReadOnly: true})
	must(t, err)
	if got := queryInt(t, reader, "select count(*) from rows"); got != 1 {
		t.Fatalf("reader rows: got %d", got)
	}
	if has, err := reader.HasObject(kept); err != nil || !has {
		t.Fatalf("reader kept object: has=%v err=%v", has, err)
	}
	if has, err := reader.HasObject(lost); err != nil || has {
		t.Fatalf("reader rolled-back object: has=%v err=%v", has, err)
	}
	must(t, reader.Close())

	must(t, db.SetCommitProtocol(CommitProtocolNone))
	// A plain set again: a second read-write handle opens.
	second, err := Open(path)
	must(t, err)
	must(t, second.Close())
}

func TestWriteFromStaleWALViewReportsBusySnapshot(t *testing.T) {
	path := tempZovaPath(t, "busy-snapshot")
	writer, err := Create(path)
	must(t, err)
	defer writer.Close()
	must(t, writer.Exec("pragma journal_mode=wal; create table t(x integer)"))
	stale, err := Open(path)
	must(t, err)
	defer stale.Close()

	must(t, stale.Begin())
	must(t, stale.Exec("select count(*) from t"))
	must(t, writer.Exec("insert into t values (1)"))
	if err := stale.Exec("insert into t values (2)"); !errorStatusIs(err, StatusBusySnapshot) {
		t.Fatalf("stale write: got %v", err)
	}
	// The transaction stays open; rolling back and running again works.
	must(t, stale.Rollback())
	must(t, stale.Exec("insert into t values (2)"))
}
