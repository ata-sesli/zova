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

func TestNamedStoresListAndViews(t *testing.T) {
	dir := t.TempDir()
	db, err := Create(filepath.Join(dir, "main.zova"))
	must(t, err)
	defer db.Close()

	objectsA := filepath.Join(dir, "objects-a.zova")
	objectsB := filepath.Join(dir, "objects-b.zova")
	graphs := filepath.Join(dir, "graphs.zova")
	must(t, CreateStore(StoreRoleObject, objectsA))
	must(t, CreateStore(StoreRoleObject, objectsB))
	must(t, CreateStore(StoreRoleGraph, graphs))

	if err := db.BindNamedStore(StoreRoleObject, "Bad-Name", objectsA); !errorStatusIs(err, StatusInvalidArgument) {
		t.Fatalf("bind with an invalid name: got %v", err)
	}
	must(t, db.BindNamedStore(StoreRoleObject, "images", objectsA))
	must(t, db.BindStore(StoreRoleObject, objectsB))
	must(t, db.BindNamedStore(StoreRoleGraph, "social", graphs))
	if err := db.BindNamedStore(StoreRoleObject, "images", objectsB); !errorStatusIs(err, StatusBoundStoreExists) {
		t.Fatalf("bind an existing name: got %v", err)
	}

	stores, err := db.ListStores()
	must(t, err)
	if len(stores) != 3 ||
		stores[0] != (StoreEntry{Role: StoreRoleObject, Name: "images", Slot: 1, Path: objectsA}) ||
		stores[1] != (StoreEntry{Role: StoreRoleObject, Name: DefaultStoreName, Slot: 2, Path: objectsB}) ||
		stores[2] != (StoreEntry{Role: StoreRoleGraph, Name: "social", Slot: 3, Path: graphs}) {
		t.Fatalf("list stores: got %+v", stores)
	}
	info, err := db.NamedStore(StoreRoleObject, "images")
	must(t, err)
	if info == nil || info.Path != objectsA {
		t.Fatalf("named store info: got %+v", info)
	}

	images, err := db.StoreView(StoreRoleObject, "images")
	must(t, err)
	inImages, err := images.PutObject([]byte("image bytes"))
	must(t, err)
	inDefault, err := db.PutObject([]byte("default bytes"))
	must(t, err)
	if has, err := db.HasObject(inImages); err != nil || has {
		t.Fatalf("default store sees the images object: %v %v", has, err)
	}
	if has, err := images.HasObject(inDefault); err != nil || has {
		t.Fatalf("images store sees the default object: %v %v", has, err)
	}
	if has, err := images.HasObject(inImages); err != nil || !has {
		t.Fatalf("images object: %v %v", has, err)
	}

	// The graph kind has no default store, and a view rejects other kinds.
	if err := db.CreateGraph("g"); !errorStatusIs(err, StatusBoundStoreNotFound) {
		t.Fatalf("graph call with no default graph store: got %v", err)
	}
	if err := images.CreateGraph("g"); !errorStatusIs(err, StatusMisuse) {
		t.Fatalf("graph call through an object view: got %v", err)
	}
	if err := images.Exec("select 1"); !errorStatusIs(err, StatusMisuse) {
		t.Fatalf("SQL through a view: got %v", err)
	}

	// Transaction calls on a view act on the parent.
	must(t, images.Begin())
	rolledBack, err := images.PutObject([]byte("rolled back"))
	must(t, err)
	must(t, db.Rollback())
	if has, err := images.HasObject(rolledBack); err != nil || has {
		t.Fatalf("object written in a rolled-back transaction: %v %v", has, err)
	}

	social, err := db.StoreView(StoreRoleGraph, "social")
	must(t, err)
	must(t, social.CreateGraph("g"))
	if _, err := db.StoreView(StoreRoleGraph, "missing"); !errorStatusIs(err, StatusBoundStoreNotFound) {
		t.Fatalf("view of a missing store: got %v", err)
	}

	must(t, images.Close())
	if err := images.Close(); err == nil {
		t.Fatal("second view close succeeded")
	}
	must(t, db.UnbindNamedStore(StoreRoleGraph, "social"))
	if err := social.CreateGraph("h"); !errorStatusIs(err, StatusBoundStoreNotFound) {
		t.Fatalf("view call after unbind: got %v", err)
	}
	// Closing the parent closes its remaining views.
	must(t, db.Close())
	if err := social.CreateGraph("h"); err == nil {
		t.Fatal("view call after parent close succeeded")
	}
}
