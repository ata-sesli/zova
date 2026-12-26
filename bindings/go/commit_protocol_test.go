package zova

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// copyFormat15 writes the 1.x fixture to path and returns its bytes.
func copyFormat15(t *testing.T, path string) []byte {
	t.Helper()
	source, err := os.ReadFile(filepath.Join("..", "..", "tests", "fixtures", "format-15.zova"))
	must(t, err)
	must(t, os.WriteFile(path, source, 0o644))
	return source
}

func TestA1xDatabaseIsRefusedWithMigrationRequired(t *testing.T) {
	path := tempZovaPath(t, "format-15")
	source := copyFormat15(t, path)
	_, err := Open(path)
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
	memory, err := CreateMemory()
	must(t, err)
	defer memory.Close()
	members, err := memory.Checkpoint(CheckpointPassive)
	must(t, err)
	if len(members) != 1 || members[0].Member != ProgressMemberMain || members[0].WALFrames != 0 {
		t.Fatalf("checkpoint outside WAL mode: got %+v", members)
	}
	db, err := Create(tempZovaPath(t, "checkpoint"))
	must(t, err)
	defer db.Close()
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

func TestCommitSetStatusNames(t *testing.T) {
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
	members, err := db.Checkpoint(CheckpointPassive)
	must(t, err)
	if len(members) != 2 || members[0].Member != ProgressMemberMain || members[1].Member != ProgressMemberObjectStore {
		t.Fatalf("set members: got %+v", members)
	}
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
	must(t, db.Close())

	// A member with a second hard link is refused while the link exists.
	alias := filepath.Join(dir, "alias.zova")
	must(t, os.Link(path, alias))
	expectOpenStatus(t, path, StatusMemberOwned, "hard link")
	must(t, os.Remove(alias))

	// The CWAL flag in the header without CWAL's marker tables: a 1.x file
	// with CWAL's application id, in WAL mode.
	copyFormat15(t, path)
	file, err := os.OpenFile(path, os.O_WRONLY, 0)
	must(t, err)
	_, err = file.WriteAt([]byte{2, 2}, 18)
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
