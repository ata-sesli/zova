package zova

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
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

func TestRelocateStoresOpensASetWhoseStoreFileWasMoved(t *testing.T) {
	dir := t.TempDir()
	main := filepath.Join(dir, "main.zova")
	oldPath := filepath.Join(dir, "images.zova")
	newPath := filepath.Join(dir, "moved.zova")
	must(t, CreateStore(StoreRoleObject, oldPath))
	db, err := Create(main)
	must(t, err)
	must(t, db.BindNamedStore(StoreRoleObject, "images", oldPath))
	must(t, db.Close())
	must(t, os.Rename(oldPath, newPath))
	if _, err := Open(main); !errorStatusIs(err, StatusNotZovaDatabase) {
		t.Fatalf("open a set whose store moved: got %v", err)
	}

	if _, err := RelocateStores(main, []StoreMove{{Role: StoreRoleObject, Path: newPath}}, 0); !errorStatusIs(err, StatusBoundStoreNotFound) {
		t.Fatalf("relocate a store that is not bound: got %v", err)
	}
	if _, err := RelocateStores(main, nil, 0); !errorStatusIs(err, StatusInvalidArgument) {
		t.Fatalf("relocate no store: got %v", err)
	}
	unproven, err := RelocateStores(main, []StoreMove{{StoreRoleObject, "images", newPath}}, 0)
	must(t, err)
	if len(unproven) != 0 {
		t.Fatalf("a renamed store of a closed set: got unproven %v", unproven)
	}
	db, err = Open(main)
	must(t, err)
	info, err := db.NamedStore(StoreRoleObject, "images")
	must(t, err)
	if info == nil || info.Path != newPath {
		t.Fatalf("info of the relocated store: got %+v", info)
	}
	must(t, db.Close())

	// Another modification time than the last close recorded.
	must(t, os.Chtimes(newPath, time.Unix(1, 0), time.Unix(1, 0)))
	must(t, os.Rename(newPath, oldPath))
	unproven, err = RelocateStores(main, []StoreMove{{StoreRoleObject, "images", oldPath}}, 10)
	must(t, err)
	if !slices.Equal(unproven, []int{0}) {
		t.Fatalf("a changed file: got unproven %v", unproven)
	}
}

func TestDropLostStoresOpensASetWithoutTheLostStore(t *testing.T) {
	dir := t.TempDir()
	main := filepath.Join(dir, "main.zova")
	images := filepath.Join(dir, "images.zova")
	vectors := filepath.Join(dir, "vectors.zova")
	must(t, CreateStore(StoreRoleObject, images))
	must(t, CreateStore(StoreRoleVector, vectors))
	db, err := Create(main)
	must(t, err)
	must(t, db.BindNamedStore(StoreRoleObject, "images", images))
	must(t, db.BindStore(StoreRoleVector, vectors))
	must(t, db.Close())

	lost := []LostStore{{StoreRoleObject, "images"}}
	confirmed := DropLostStoresOptions{ConfirmDataLoss: true}
	if _, err := DropLostStores(main, lost, confirmed); !errorStatusIs(err, StatusBoundStoreExists) {
		t.Fatalf("drop a store that is there: got %v", err)
	}
	must(t, os.Remove(images))
	if _, err := Open(main); !errorStatusIs(err, StatusNotZovaDatabase) {
		t.Fatalf("open a set whose store is lost: got %v", err)
	}
	if _, err := DropLostStores(main, lost, DropLostStoresOptions{}); !errorStatusIs(err, StatusInvalidArgument) {
		t.Fatalf("drop without a confirmation: got %v", err)
	}
	if _, err := DropLostStores(main, nil, confirmed); !errorStatusIs(err, StatusInvalidArgument) {
		t.Fatalf("drop no store: got %v", err)
	}
	if _, err := DropLostStores(main, append(lost, LostStore{Role: StoreRoleObject}), confirmed); !errorStatusIs(err, StatusBoundStoreNotFound) {
		t.Fatalf("drop a store that is not bound: got %v", err)
	}
	dropped, err := DropLostStores(main, lost, confirmed)
	must(t, err)
	if len(dropped.Stores) != 1 || dropped.Stores[0].Role != StoreRoleObject || dropped.Stores[0].Name != "images" || dropped.Stores[0].Path != images {
		t.Fatalf("dropped stores: got %+v", dropped)
	}
	if _, err := DropLostStores(main, lost, confirmed); !errorStatusIs(err, StatusBoundStoreNotFound) {
		t.Fatalf("drop the store again: got %v", err)
	}
	db, err = Open(main)
	must(t, err)
	defer db.Close()
	left, err := db.ListStores()
	must(t, err)
	if len(left) != 1 || left[0].Path != vectors {
		t.Fatalf("stores that are left: got %+v", left)
	}
}

func TestDropLostStoresResolvesAPreparedTransactionAndMovesAStore(t *testing.T) {
	dir := t.TempDir()
	main := filepath.Join(dir, "main.zova")
	images := filepath.Join(dir, "images.zova")
	vectors := filepath.Join(dir, "vectors.zova")
	moved := filepath.Join(dir, "moved.zova")
	must(t, CreateStore(StoreRoleObject, images))
	must(t, CreateStore(StoreRoleVector, vectors))
	db, err := Create(main)
	must(t, err)
	must(t, db.BindStore(StoreRoleObject, images))
	must(t, db.BindStore(StoreRoleVector, vectors))
	must(t, db.BeginPreparable(PreparableScope{Writes: []PreparedMember{PreparedMain}}))
	must(t, db.Exec("create table prepared(v)"))
	xid := PreparedXID{7}
	_, err = db.PrepareTransaction(xid)
	must(t, err)
	must(t, db.Close())
	must(t, os.Remove(images))
	must(t, os.Rename(vectors, moved))

	lost := []LostStore{{Role: StoreRoleObject}}
	options := DropLostStoresOptions{ConfirmDataLoss: true, Moves: []StoreMove{{Role: StoreRoleVector, Path: moved}}}
	if _, err := DropLostStores(main, lost, options); !errorStatusIs(err, StatusBusy) {
		t.Fatalf("drop beside an undecided prepared transaction: got %v", err)
	}
	options.Prepared = []PreparedChoice{{xid, PreparedCommit}}
	dropped, err := DropLostStores(main, lost, options)
	must(t, err)
	if len(dropped.Stores) != 1 || len(dropped.Unproven) != 0 {
		t.Fatalf("dropped stores: got %+v", dropped)
	}
	db, err = Open(main)
	must(t, err)
	defer db.Close()
	left, err := db.ListStores()
	must(t, err)
	if len(left) != 1 || left[0].Path != moved {
		t.Fatalf("stores that are left: got %+v", left)
	}
	outcome, err := db.PreparedOutcome(xid)
	must(t, err)
	if outcome != PreparedOutcomeCommitted {
		t.Fatalf("outcome: got %v", outcome)
	}
	must(t, db.Exec("insert into prepared values(1)"))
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
	// The slot tells the two object stores apart in per-member results.
	type slot struct {
		member ProgressMember
		slot   uint32
	}
	want := []slot{{ProgressMemberMain, 0}, {ProgressMemberObjectStore, 1}, {ProgressMemberObjectStore, 2}, {ProgressMemberGraphStore, 3}}
	checkpointed, err := db.Checkpoint(CheckpointPassive)
	must(t, err)
	reclaimed, err := db.ReclaimSpace()
	must(t, err)
	var fromCheckpoint, fromReclaim []slot
	for _, member := range checkpointed {
		fromCheckpoint = append(fromCheckpoint, slot{member.Member, member.Slot})
	}
	for _, member := range reclaimed {
		fromReclaim = append(fromReclaim, slot{member.Member, member.Slot})
	}
	if !slices.Equal(fromCheckpoint, want) || !slices.Equal(fromReclaim, want) {
		t.Fatalf("member slots: checkpoint %+v, reclaim %+v", fromCheckpoint, fromReclaim)
	}
	info, err := db.NamedStore(StoreRoleObject, "images")
	must(t, err)
	if info == nil || info.Path != objectsA {
		t.Fatalf("named store info: got %+v", info)
	}

	imagesView, err := db.StoreView(StoreRoleObject, "images")
	must(t, err)
	if imagesView.Kind() != StoreRoleObject {
		t.Fatalf("view kind: %v", imagesView.Kind())
	}
	images, err := imagesView.Objects()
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

	// The graph kind has no default store, and a view gives only its kind.
	if err := db.CreateGraph("g"); !errorStatusIs(err, StatusBoundStoreNotFound) {
		t.Fatalf("graph call with no default graph store: got %v", err)
	}
	if _, err := imagesView.Graphs(); !errorStatusIs(err, StatusMisuse) {
		t.Fatalf("graph calls of an object view: got %v", err)
	}
	if _, err := imagesView.Vectors(); !errorStatusIs(err, StatusMisuse) {
		t.Fatalf("vector calls of an object view: got %v", err)
	}

	// Transaction calls on a view act on the parent.
	must(t, imagesView.Begin())
	rolledBack, err := images.PutObject([]byte("rolled back"))
	must(t, err)
	must(t, db.Rollback())
	if has, err := images.HasObject(rolledBack); err != nil || has {
		t.Fatalf("object written in a rolled-back transaction: %v %v", has, err)
	}

	socialView, err := db.StoreView(StoreRoleGraph, "social")
	must(t, err)
	social, err := socialView.Graphs()
	must(t, err)
	must(t, social.CreateGraph("g"))
	if _, err := socialView.Objects(); !errorStatusIs(err, StatusMisuse) {
		t.Fatalf("object calls of a graph view: got %v", err)
	}
	if _, err := db.StoreView(StoreRoleGraph, "missing"); !errorStatusIs(err, StatusBoundStoreNotFound) {
		t.Fatalf("view of a missing store: got %v", err)
	}

	must(t, imagesView.Close())
	if err := imagesView.Close(); err == nil {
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

func TestOneTransactionSpansMainAndTwoVectorStores(t *testing.T) {
	dir := t.TempDir()
	imagesPath := filepath.Join(dir, "vectors-images.zova")
	textPath := filepath.Join(dir, "vectors-text.zova")
	must(t, CreateStore(StoreRoleVector, imagesPath))
	must(t, CreateStore(StoreRoleVector, textPath))
	db, err := Create(filepath.Join(dir, "main.zova"))
	must(t, err)
	defer db.Close()
	must(t, db.BindNamedStore(StoreRoleVector, "images", imagesPath))
	must(t, db.BindNamedStore(StoreRoleVector, "text", textPath))
	must(t, db.Exec("create table notes(body text)"))

	vectors := func(name string) *VectorStoreView {
		view, err := db.StoreView(StoreRoleVector, name)
		must(t, err)
		vectors, err := view.Vectors()
		must(t, err)
		return vectors
	}
	images, text := vectors("images"), vectors("text")
	options := VectorCollectionOptions{Dimensions: 2, ElementType: VectorElementTypeF32, Metric: VectorMetricL2}
	must(t, images.CreateVectorCollection("c", options))
	must(t, text.CreateVectorCollection("c", options))

	write := func(id string) {
		must(t, db.Exec("insert into notes values ('"+id+"')"))
		must(t, images.PutVector("c", id, VectorValues{ElementType: VectorElementTypeF32, F32: []float32{1, 2}}))
		must(t, text.PutVector("c", id, VectorValues{ElementType: VectorElementTypeF32, F32: []float32{1, 2}}))
	}
	present := func(id string) [3]bool {
		stmt, err := db.Prepare("select count(*) from notes where body = '" + id + "'")
		must(t, err)
		defer stmt.Close()
		if _, err := stmt.Step(); err != nil {
			t.Fatal(err)
		}
		notes, err := stmt.ColumnInt64(0)
		must(t, err)
		inImages, err := images.HasVector("c", id)
		must(t, err)
		inText, err := text.HasVector("c", id)
		must(t, err)
		return [3]bool{notes == 1, inImages, inText}
	}

	must(t, db.Begin())
	write("kept")
	must(t, db.Commit())
	if got := present("kept"); got != [3]bool{true, true, true} {
		t.Fatalf("committed writes: %v", got)
	}
	must(t, db.Begin())
	write("dropped")
	must(t, db.Rollback())
	if got := present("dropped"); got != [3]bool{false, false, false} {
		t.Fatalf("rolled-back writes: %v", got)
	}
}

func TestBindWithEverySlotTakenFailsWithBoundStoreLimit(t *testing.T) {
	dir := t.TempDir()
	db, err := Create(filepath.Join(dir, "main.zova"))
	must(t, err)
	defer db.Close()
	store := func(index int) string { return filepath.Join(dir, fmt.Sprintf("s%d.zova", index)) }
	for index := 0; index <= 30; index++ {
		must(t, CreateStore(StoreRoleObject, store(index)))
	}
	for index := 0; index < 30; index++ {
		must(t, db.BindNamedStore(StoreRoleObject, fmt.Sprintf("s%d", index), store(index)))
	}
	err = db.BindNamedStore(StoreRoleObject, "s30", store(30))
	var zerr *Error
	if !errors.As(err, &zerr) || zerr.Status != StatusBoundStoreLimit || !strings.Contains(zerr.Message, "30 stores") {
		t.Fatalf("31st bind: got %v, want ZOVA_BOUND_STORE_LIMIT", err)
	}
}

// An all-default set copies into one file, which would drop a table Zova does
// not own in a store file: the copy refuses it with StatusMisuse, and
// StoreFiles copies each store into its own file instead (#574).
func TestStoreFilesKeepsAnApplicationTableInAnAllDefaultSet(t *testing.T) {
	dir := t.TempDir()
	main := filepath.Join(dir, "main.zova")
	vectors := filepath.Join(dir, "vectors.zova")
	inline := filepath.Join(dir, "inline.zova")
	must(t, CreateStore(StoreRoleVector, vectors))
	db, err := Create(main)
	must(t, err)
	must(t, db.BindStore(StoreRoleVector, vectors))
	must(t, db.Exec("create table vector_store.ledger (request integer primary key)"))
	must(t, db.Exec("insert into vector_store.ledger values (1), (2)"))

	err = db.BackupTo(inline)
	if !errorStatusIs(err, StatusMisuse) || !strings.Contains(err.Error(), "ledger") {
		t.Fatalf("inline backup: got %v", err)
	}
	if err := db.CompactTo(inline); !errorStatusIs(err, StatusMisuse) {
		t.Fatalf("inline compact: got %v", err)
	}
	must(t, db.BackupTo(filepath.Join(dir, "backup.zova"), BackupOptions{StoreFiles: true}))
	must(t, db.CompactTo(filepath.Join(dir, "compact.zova"), CompactOptions{StoreFiles: true}))
	must(t, db.BackupToWithProgress(filepath.Join(dir, "progress.zova"), BackupOptions{StoreFiles: true}, nil))
	must(t, db.Close())

	backup := filepath.Join(dir, "backup.zova")
	if err := RestoreBackup(backup, inline); !errorStatusIs(err, StatusMisuse) {
		t.Fatalf("inline restore: got %v", err)
	}
	must(t, RestoreBackup(backup, filepath.Join(dir, "restored.zova"), RestoreOptions{StoreFiles: true}))
	if _, err := RestoreBackupToMemory(backup); !errorStatusIs(err, StatusMisuse) {
		t.Fatalf("in-memory restore: got %v", err)
	}
	if _, err := RestoreBackupToMemory(backup, RestoreOptions{StoreFiles: true}); !errorStatusIs(err, StatusInvalidArgument) {
		t.Fatalf("in-memory restore with StoreFiles: got %v", err)
	}

	for _, name := range []string{"backup", "compact", "progress", "restored"} {
		copy, err := Open(filepath.Join(dir, name+".zova"))
		must(t, err)
		if got := scalarInt(t, copy, "select sum(request) from vector_store.ledger"); got != 3 {
			t.Fatalf("%s ledger: got %d", name, got)
		}
		must(t, copy.Close())
	}
}
