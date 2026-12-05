package zova

import (
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"testing"
)

// #296: a read-write open of a main file this process cannot write is a
// read-only handle, with no status, and writes fail with StatusReadOnly.
func TestReadWriteOpenOfAMainFileItCannotWriteIsReadOnly(t *testing.T) {
	path := filepath.Join(t.TempDir(), "main.zova")
	db, err := Create(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := db.Exec("create table t(x); insert into t values (1)"); err != nil {
		t.Fatal(err)
	}
	if readOnly, err := db.IsReadOnly(); err != nil || readOnly {
		t.Fatalf("IsReadOnly on a created database = %v, %v; want false", readOnly, err)
	}
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}

	reader, err := OpenWithOptions(path, OpenOptions{ReadOnly: true})
	if err != nil {
		t.Fatal(err)
	}
	if readOnly, err := reader.IsReadOnly(); err != nil || !readOnly {
		t.Fatalf("IsReadOnly on a read-only open = %v, %v; want true", readOnly, err)
	}
	reader.Close()

	// The Windows location check is #304.
	if runtime.GOOS == "windows" {
		t.Skip("Windows does not classify a read-only main file yet (#304)")
	}
	if err := os.Chmod(path, 0o444); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod(path, 0o644)
	// Permissions are no barrier to root.
	if file, err := os.OpenFile(path, os.O_WRONLY, 0); err == nil {
		file.Close()
		t.Skip("running as root")
	}
	db, err = Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if readOnly, err := db.IsReadOnly(); err != nil || !readOnly {
		t.Fatalf("IsReadOnly after the downgrade = %v, %v; want true", readOnly, err)
	}
	var zerr *Error
	if err := db.Exec("insert into t values (2)"); !errors.As(err, &zerr) || zerr.Status != StatusReadOnly {
		t.Fatalf("write on the read-only handle: got %v, want %s", err, StatusName(StatusReadOnly))
	}
}
