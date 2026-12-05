package zova

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// failIfCWALRequired fails a CWAL test that found a library built without
// CWAL when ZOVA_REQUIRE_CWAL=1, instead of letting it return or skip.
func failIfCWALRequired(t *testing.T) {
	t.Helper()
	if os.Getenv("ZOVA_REQUIRE_CWAL") == "1" {
		t.Fatal("ZOVA_REQUIRE_CWAL=1, but the native library was built without CWAL")
	}
}

// createPlain creates a plain WAL database at path.
func createPlain(t *testing.T, path string) *DB {
	t.Helper()
	db, err := CreateWithOptions(path, CreateOptions{CommitProtocol: CommitProtocolPlainWAL})
	must(t, err)
	return db
}

func TestCreateMakesACWALSetByDefaultAndPlainWALOnRequest(t *testing.T) {
	defaultPath := tempZovaPath(t, "create-default")
	db, err := Create(defaultPath)
	must(t, err)
	must(t, db.KvPut([]byte("n"), []byte("k"), []byte("v")))
	defaultProtocol, err := db.CommitProtocol()
	must(t, err)
	must(t, db.Close())
	if defaultProtocol == CommitProtocolPlainWAL {
		// Only a native library without CWAL creates plain WAL by default.
		failIfCWALRequired(t)
	} else if defaultProtocol != CommitProtocolCWAL {
		t.Fatalf("default protocol: got %v", defaultProtocol)
	}

	plainPath := tempZovaPath(t, "create-plain")
	must(t, createPlain(t, plainPath).Close())

	for path, want := range map[string]CommitProtocol{defaultPath: defaultProtocol, plainPath: CommitProtocolPlainWAL} {
		reopened, err := Open(path)
		must(t, err)
		protocol, err := reopened.CommitProtocol()
		must(t, err)
		must(t, reopened.Close())
		if protocol != want {
			t.Fatalf("%s: got %v, want %v", path, protocol, want)
		}
	}

	// An undefined protocol is refused, and no file is created.
	bogus := tempZovaPath(t, "create-bogus")
	if _, err := CreateWithOptions(bogus, CreateOptions{CommitProtocol: 3}); !errorStatusIs(err, StatusInvalidArgument) {
		t.Fatalf("undefined protocol: got %v", err)
	}
	if _, err := os.Stat(bogus); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("undefined protocol left a file: %v", err)
	}
}

func TestA1xDatabaseIsRefusedWithMigrationRequired(t *testing.T) {
	source, err := os.ReadFile(filepath.Join("..", "..", "tests", "fixtures", "format-15.zova"))
	must(t, err)
	path := tempZovaPath(t, "format-15")
	must(t, os.WriteFile(path, source, 0o644))
	_, err = Open(path)
	if !errorStatusIs(err, StatusMigrationRequired) ||
		!strings.Contains(err.Error(), "this database was created by Zova 1.x; run `zova migrate`") {
		t.Fatalf("1.x open: got %v", err)
	}
	after, err := os.ReadFile(path)
	must(t, err)
	if string(after) != string(source) {
		t.Fatal("a refused open changed the 1.x database")
	}
}

func TestCheckpointReportsWALFrames(t *testing.T) {
	db := createPlain(t, tempZovaPath(t, "checkpoint"))
	defer db.Close()
	must(t, db.Exec("pragma journal_mode=delete"))

	members, err := db.Checkpoint(CheckpointPassive)
	must(t, err)
	if len(members) != 1 || members[0].Member != ProgressMemberMain || members[0].WALFrames != 0 {
		t.Fatalf("checkpoint outside WAL mode: got %+v", members)
	}
	must(t, db.Exec("pragma journal_mode=wal"))
	must(t, db.Begin())
	if _, err := db.Checkpoint(CheckpointPassive); !errorStatusIs(err, StatusObjectTransactionActive) {
		t.Fatalf("checkpoint in transaction: got %v", err)
	}
	must(t, db.Rollback())

	must(t, db.Exec("create table rows(x); insert into rows values(1)"))
	members, err = db.Checkpoint(CheckpointPassive)
	must(t, err)
	if len(members) != 1 || members[0].Busy ||
		members[0].WALFrames == 0 || members[0].WALFrames != members[0].CheckpointedFrames {
		t.Fatalf("passive checkpoint: got %+v", members)
	}
	members, err = db.Checkpoint(CheckpointTruncate)
	must(t, err)
	if members[0].WALFrames != 0 {
		t.Fatalf("truncate checkpoint: got %+v", members)
	}
}

func TestASetOutsideCWALReportsPlainWAL(t *testing.T) {
	if CommitProtocolCWAL.String() != "cwal" || CommitProtocolPlainWAL.String() != "plain_wal" {
		t.Fatalf("protocol names: %q %q", CommitProtocolCWAL, CommitProtocolPlainWAL)
	}
	memory, err := CreateMemory()
	must(t, err)
	defer memory.Close()
	protocol, err := memory.CommitProtocol()
	must(t, err)
	if protocol != CommitProtocolPlainWAL {
		t.Fatalf("in-memory protocol: got %v", protocol)
	}
	// An in-memory database cannot change its protocol.
	err = memory.SetCommitProtocol(CommitProtocolCWAL)
	if !errorStatusIs(err, StatusUnsupportedZovaVersion) {
		if !errorStatusIs(err, StatusMisuse) || !strings.Contains(err.Error(), "in-memory") {
			t.Fatalf("in-memory to CWAL: got %v", err)
		}
	}

	path := tempZovaPath(t, "plain")
	db := createPlain(t, path)
	protocol, err = db.CommitProtocol()
	must(t, err)
	if protocol != CommitProtocolPlainWAL {
		t.Fatalf("file protocol: got %v", protocol)
	}
	// 0 and other undefined values are not protocols.
	for _, undefined := range []CommitProtocol{0, 3} {
		err := db.SetCommitProtocol(undefined)
		if !errorStatusIs(err, StatusMisuse) || !strings.Contains(err.Error(), "unknown commit protocol") {
			t.Fatalf("undefined protocol %d: got %v", undefined, err)
		}
	}
	must(t, db.Close())
	reader, err := OpenWithOptions(path, OpenOptions{ReadOnly: true})
	must(t, err)
	defer reader.Close()
	protocol, err = reader.CommitProtocol()
	must(t, err)
	if protocol != CommitProtocolPlainWAL {
		t.Fatalf("reader protocol: got %v", protocol)
	}
}

func TestSetCommitProtocolSwitchesASetOrReportsAnUnsupportedLibrary(t *testing.T) {
	for status, name := range map[Status]string{
		StatusCommitSetBroken:       "ZOVA_COMMIT_SET_BROKEN",
		StatusCommitSetNeedsRepair:  "ZOVA_COMMIT_SET_NEEDS_REPAIR",
		StatusMemberOwned:           "ZOVA_MEMBER_OWNED",
		StatusUnsupportedFilesystem: "ZOVA_UNSUPPORTED_FILESYSTEM",
		StatusConflict:              "ZOVA_CONFLICT",
	} {
		if got := StatusName(status); got != name {
			t.Fatalf("status %d name: got %q, want %q", status, got, name)
		}
	}

	path := tempZovaPath(t, "commit-protocol")
	db, err := Create(path)
	must(t, err)
	defer db.Close()
	err = db.SetCommitProtocol(CommitProtocolCWAL)
	if errorStatusIs(err, StatusUnsupportedZovaVersion) {
		// A library built without CWAL refuses either protocol.
		if err := db.SetCommitProtocol(CommitProtocolPlainWAL); !errorStatusIs(err, StatusUnsupportedZovaVersion) {
			t.Fatalf("plain WAL on an unsupported library: got %v", err)
		}
		failIfCWALRequired(t)
		return
	}
	// CWAL switches every member to WAL mode itself.
	must(t, err)
	if protocol, err := db.CommitProtocol(); err != nil || protocol != CommitProtocolCWAL {
		t.Fatalf("protocol after switch: got %v, %v", protocol, err)
	}
	must(t, db.SetCommitProtocol(CommitProtocolPlainWAL))
	if got := queryInt(t, db, "select count(*) from pragma_journal_mode where journal_mode = 'wal'"); got != 1 {
		t.Fatalf("plain WAL keeps WAL mode: got %d", got)
	}
	must(t, db.SetCommitProtocol(CommitProtocolPlainWAL))
	must(t, db.Exec("create table rows(x)"))
	must(t, db.Begin())
	if err := db.SetCommitProtocol(CommitProtocolCWAL); !errorStatusIs(err, StatusObjectTransactionActive) {
		t.Fatalf("switch in transaction: got %v", err)
	}
	must(t, db.Rollback())
	must(t, db.SetCommitProtocol(CommitProtocolCWAL))
	must(t, db.SetCommitProtocol(CommitProtocolCWAL))

	// A CWAL set admits several writers.
	second, err := Open(path)
	must(t, err)
	must(t, second.Close())
	reader, err := OpenWithOptions(path, OpenOptions{ReadOnly: true})
	must(t, err)
	if err := reader.SetCommitProtocol(CommitProtocolPlainWAL); !errorStatusIs(err, StatusReadOnly) {
		t.Fatalf("switch on a reader: got %v", err)
	}
	must(t, reader.Close())

	must(t, db.Exec("insert into rows values(1)"))
	must(t, db.SetCommitProtocol(CommitProtocolPlainWAL))
	must(t, db.Exec("insert into rows values(2)"))
}

func TestCWALCommitsATransactionAcrossMainAndABoundStore(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "main.zova")
	store := filepath.Join(dir, "objects.zova")
	must(t, CreateStore(StoreRoleObject, store))
	// Bound before the switch; the set changes its members live below.
	setup := createPlain(t, path)
	must(t, setup.BindStore(StoreRoleObject, store))
	must(t, setup.Close())

	db, err := Open(path)
	must(t, err)
	defer db.Close()
	members, err := db.Checkpoint(CheckpointPassive)
	must(t, err)
	if len(members) != 2 || members[0].Member != ProgressMemberMain || members[1].Member != ProgressMemberObjectStore {
		t.Fatalf("set members: got %+v", members)
	}
	err = db.SetCommitProtocol(CommitProtocolCWAL)
	if errorStatusIs(err, StatusUnsupportedZovaVersion) {
		failIfCWALRequired(t)
		t.Skip("the native library was built without CWAL")
	}
	must(t, err)
	// The set admits several writers, and changes its members while
	// another handle has it open; that handle sees each change.
	second, err := Open(path)
	must(t, err)
	info, err := db.BoundStore(StoreRoleObject)
	must(t, err)
	if info == nil || info.Path != store {
		t.Fatalf("bound info under CWAL: got %+v", info)
	}
	must(t, db.UnbindStore(StoreRoleObject))
	info, err = second.BoundStore(StoreRoleObject)
	must(t, err)
	if info != nil {
		t.Fatalf("bound info after a live unbind: got %+v", info)
	}
	must(t, db.BindStore(StoreRoleObject, store))
	info, err = second.BoundStore(StoreRoleObject)
	must(t, err)
	if info == nil || info.Path != store {
		t.Fatalf("bound info after a live bind: got %+v", info)
	}
	must(t, second.Close())
	// A split with a read-only handle open: at its next read, the reader
	// sees the new store and the object moved into it.
	split := filepath.Join(dir, "objects-split.zova")
	splitReader, err := OpenWithOptions(path, OpenOptions{ReadOnly: true})
	must(t, err)
	must(t, db.UnbindStore(StoreRoleObject))
	info, err = splitReader.BoundStore(StoreRoleObject)
	must(t, err)
	if info != nil {
		t.Fatalf("reader's bound info after a live unbind: got %+v", info)
	}
	moved, err := db.PutObject([]byte("moved by the split"))
	must(t, err)
	counts, err := db.SplitStore(StoreRoleObject, split)
	must(t, err)
	if counts.Objects != 1 {
		t.Fatalf("split counts: got %+v", counts)
	}
	info, err = splitReader.BoundStore(StoreRoleObject)
	must(t, err)
	if info == nil || info.Path != split {
		t.Fatalf("reader's bound info after a live split: got %+v", info)
	}
	if has, err := splitReader.HasObject(moved); err != nil || !has {
		t.Fatalf("reader's moved object: has=%v err=%v", has, err)
	}
	must(t, splitReader.Close())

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

	must(t, db.SetCommitProtocol(CommitProtocolPlainWAL))
	// A plain set again: a second read-write handle opens.
	second, err = Open(path)
	must(t, err)
	must(t, second.Close())
}

func TestWriteFromStaleWALViewReportsBusySnapshot(t *testing.T) {
	path := tempZovaPath(t, "busy-snapshot")
	writer := createPlain(t, path)
	defer writer.Close()
	must(t, writer.Exec("create table t(x integer)"))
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

// expectOpenStatus opens path and expects status with Zova's message for it.
func expectOpenStatus(t *testing.T, path string, status Status, text string) {
	t.Helper()
	db, err := Open(path)
	if err == nil {
		db.Close()
		t.Fatalf("open %s: got no error, want %s", path, StatusName(status))
	}
	var zerr *Error
	if !errors.As(err, &zerr) || zerr.Status != status || !strings.Contains(zerr.Message, text) {
		t.Fatalf("open %s: got %v, want %s with %q", path, err, StatusName(status), text)
	}
}

func TestCWALReportsMemberOwnedAndNeedsRepairWithMessages(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "owned.zova")
	db, err := Create(path)
	must(t, err)
	err = db.SetCommitProtocol(CommitProtocolCWAL)
	if errorStatusIs(err, StatusUnsupportedZovaVersion) {
		db.Close()
		failIfCWALRequired(t)
		t.Skip("the native library was built without CWAL")
	}
	must(t, err)
	must(t, db.Close())

	// A member with a second hard link is refused while the link exists.
	alias := filepath.Join(dir, "alias.zova")
	must(t, os.Link(path, alias))
	expectOpenStatus(t, path, StatusMemberOwned, "hard link")
	must(t, os.Remove(alias))

	// The CWAL flag in the header without CWAL's marker tables.
	db, err = Open(path)
	must(t, err)
	must(t, db.SetCommitProtocol(CommitProtocolPlainWAL))
	_, err = db.Checkpoint(CheckpointTruncate)
	must(t, err)
	must(t, db.Close())
	file, err := os.OpenFile(path, os.O_WRONLY, 0)
	must(t, err)
	applicationID := []byte{0x5a, 0x43, 0x57, 0x31} // 1514362673, big-endian
	_, err = file.WriteAt(applicationID, 68)
	must(t, err)
	must(t, file.Close())
	expectOpenStatus(t, path, StatusCommitSetNeedsRepair, "zova salvage")
}

// A CWAL set admits 64 read-write handles; the next read-write open fails
// with StatusBusy and the writer-slot message, and a read-only open works.
func TestCWALRefusesAReadWriteOpenPastTheWriterSlotLimit(t *testing.T) {
	path := tempZovaPath(t, "cwal-writer-limit")
	first, err := Create(path)
	must(t, err)
	writers := []*DB{first}
	defer func() {
		for _, writer := range writers {
			writer.Close()
		}
	}()
	protocol, err := first.CommitProtocol()
	must(t, err)
	if protocol != CommitProtocolCWAL {
		failIfCWALRequired(t)
		t.Skip("the native library was built without CWAL")
	}
	for len(writers) < 64 {
		writer, err := Open(path)
		must(t, err)
		writers = append(writers, writer)
	}
	expectOpenStatus(t, path, StatusBusy, "writer slot is taken")
	reader, err := OpenWithOptions(path, OpenOptions{ReadOnly: true})
	must(t, err)
	must(t, reader.Close())
}
