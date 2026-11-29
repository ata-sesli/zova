package zova

import (
	"path/filepath"
	"testing"
)

func TestBoundStoreCreateBindUnbindAndInfo(t *testing.T) {
	dir := t.TempDir()
	main := filepath.Join(dir, "main.zova")
	store := filepath.Join(dir, "objects.zova")
	vectors := filepath.Join(dir, "vectors.zova")

	if err := CreateStore(StoreRoleObject, filepath.Join(dir, "objects.db")); !errorStatusIs(err, StatusNotZovaPath) {
		t.Fatalf("create with a non-.zova path: got %v", err)
	}
	must(t, CreateStore(StoreRoleObject, store))
	if err := CreateStore(StoreRoleObject, store); !errorStatusIs(err, StatusDestinationExists) {
		t.Fatalf("create over an existing file: got %v", err)
	}
	must(t, CreateStore(StoreRoleVector, vectors))
	if err := CreateStore(StoreRole(1), filepath.Join(dir, "main-role.zova")); !errorStatusIs(err, StatusInvalidArgument) {
		t.Fatalf("create with the main member: got %v", err)
	}

	db, err := Create(main)
	must(t, err)
	info, err := db.BoundStore(StoreRoleObject)
	must(t, err)
	if info != nil {
		t.Fatalf("unbound role: got %+v", info)
	}
	if err := db.BindStore(StoreRoleObject, vectors); !errorStatusIs(err, StatusNotZovaDatabase) {
		t.Fatalf("bind a store of another role: got %v", err)
	}

	must(t, db.BindStore(StoreRoleObject, store))
	id, err := db.PutObject([]byte("bound bytes"))
	must(t, err)
	info, err = db.BoundStore(StoreRoleObject)
	must(t, err)
	if info == nil || info.Path != store || len(info.StoreID) != 64 || len(info.BoundSetID) != 64 {
		t.Fatalf("bound info: got %+v", info)
	}

	writer, err := db.ObjectWriter()
	must(t, err)
	if err := db.UnbindStore(StoreRoleObject); !errorStatusIs(err, StatusMisuse) {
		t.Fatalf("unbind with a live object writer: got %v", err)
	}
	must(t, writer.Cancel())

	must(t, db.Begin())
	if err := db.UnbindStore(StoreRoleObject); !errorStatusIs(err, StatusObjectTransactionActive) {
		t.Fatalf("unbind in a transaction: got %v", err)
	}
	must(t, db.Rollback())

	must(t, db.UnbindStore(StoreRoleObject))
	if has, err := db.HasObject(id); err != nil || has {
		t.Fatalf("object after unbind: has=%v err=%v", has, err)
	}
	if err := db.UnbindStore(StoreRoleObject); !errorStatusIs(err, StatusBoundStoreNotFound) {
		t.Fatalf("unbind twice: got %v", err)
	}
	must(t, db.BindStore(StoreRoleObject, store))
	if has, err := db.HasObject(id); err != nil || !has {
		t.Fatalf("object after rebind: has=%v err=%v", has, err)
	}
	must(t, db.Close())

	reader, err := OpenWithOptions(main, OpenOptions{ReadOnly: true})
	must(t, err)
	defer reader.Close()
	info, err = reader.BoundStore(StoreRoleObject)
	must(t, err)
	if info == nil || info.Path != store {
		t.Fatalf("read-only info: got %+v", info)
	}
	if err := reader.UnbindStore(StoreRoleObject); !errorStatusIs(err, StatusReadOnly) {
		t.Fatalf("unbind on a read-only handle: got %v", err)
	}
}

func TestSplitStoreMovesObjects(t *testing.T) {
	dir := t.TempDir()
	db, err := Create(filepath.Join(dir, "main.zova"))
	must(t, err)
	defer db.Close()
	id, err := db.PutObject([]byte("moved"))
	must(t, err)

	store := filepath.Join(dir, "objects.zova")
	counts, err := db.SplitStore(StoreRoleObject, store)
	must(t, err)
	if counts.Objects != 1 || counts.Chunks == 0 || counts.Vectors != 0 || counts.Nodes != 0 {
		t.Fatalf("split counts: got %+v", counts)
	}
	if has, err := db.HasObject(id); err != nil || !has {
		t.Fatalf("object after split: has=%v err=%v", has, err)
	}
	if _, err := db.SplitStore(StoreRoleObject, filepath.Join(dir, "again.zova")); !errorStatusIs(err, StatusBoundStoreExists) {
		t.Fatalf("split an already bound role: got %v", err)
	}
	info, err := db.BoundStore(StoreRoleObject)
	must(t, err)
	if info == nil || info.Path != store {
		t.Fatalf("info after split: got %+v", info)
	}
}
