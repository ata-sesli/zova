package zova

import (
	"context"
	"fmt"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

// cwalSet creates a CWAL set of a main file with table t and a vector store
// with collection v. It skips the test on a library without CWAL.
func cwalSet(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	main := filepath.Join(dir, "main.zova")
	vectors := filepath.Join(dir, "vectors.zova")
	must(t, CreateStore(StoreRoleVector, vectors))
	db := createPlain(t, main)
	defer db.Close()
	must(t, db.BindStore(StoreRoleVector, vectors))
	must(t, db.Exec("create table t(x)"))
	must(t, db.CreateVectorCollection("v", VectorCollectionOptions{Dimensions: 2, Metric: VectorMetricL2, ElementType: VectorElementTypeF32}))
	if err := db.SetCommitProtocol(CommitProtocolCWAL); errorStatusIs(err, StatusUnsupportedZovaVersion) {
		failIfCWALRequired(t)
		t.Skip("the native library was built without CWAL")
	} else {
		must(t, err)
	}
	return main
}

func openWriter(t *testing.T, path string, busyTimeoutMS uint32) *DB {
	t.Helper()
	db, err := OpenWithOptions(path, OpenOptions{BusyTimeoutMS: busyTimeoutMS})
	must(t, err)
	t.Cleanup(func() { db.Close() })
	return db
}

func putVector(db *DB, id string) error {
	return db.PutVector("v", id, VectorValues{ElementType: VectorElementTypeF32, F32: []float32{1, 2}})
}

func wantStatus(t *testing.T, err error, status Status, what string) {
	t.Helper()
	if !errorStatusIs(err, status) {
		t.Fatalf("%s: got %v, want %s", what, err, StatusName(status))
	}
}

func TestWritersOnDisjointMembersCommitWhileAnotherHoldsAMember(t *testing.T) {
	path := cwalSet(t)
	a := openWriter(t, path, 50)
	b := openWriter(t, path, 50)
	must(t, a.Begin())
	must(t, a.Exec("insert into t values (1)"))
	// a holds the main member; b commits on the vector store meanwhile.
	for i := 0; i < 5; i++ {
		must(t, putVector(b, fmt.Sprintf("held-%d", i)))
	}
	must(t, a.Rollback())

	var wg sync.WaitGroup
	errs := make(chan error, 2)
	for _, vectors := range []bool{false, true} {
		wg.Add(1)
		go func(vectors bool) {
			defer wg.Done()
			db, err := OpenWithOptions(path, OpenOptions{BusyTimeoutMS: 50})
			if err != nil {
				errs <- err
				return
			}
			defer db.Close()
			for i := 0; i < 50; i++ {
				if vectors {
					err = putVector(db, fmt.Sprint(i))
				} else {
					err = db.KvPut([]byte("ns"), []byte(fmt.Sprint(i)), []byte("v"))
				}
				if err != nil {
					errs <- err
					return
				}
			}
		}(vectors)
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatal(err)
	}
	if n, err := a.KvCount([]byte("ns")); err != nil || n != 50 {
		t.Fatalf("KvCount = %d, %v; want 50", n, err)
	}
}

func TestAForcedConflictReturnsConflictUntilTheRollback(t *testing.T) {
	path := cwalSet(t)
	a := openWriter(t, path, 0)
	b := openWriter(t, path, 0)
	must(t, a.Begin())
	must(t, b.Begin())
	must(t, a.Exec("insert into t values (1)"))
	must(t, a.Commit())
	wantStatus(t, b.Exec("insert into t values (2)"), StatusConflict, "write after another writer's commit")
	wantStatus(t, b.Exec("select 1"), StatusConflict, "statement after a conflict")
	wantStatus(t, b.Commit(), StatusConflict, "commit after a conflict")
	must(t, b.Rollback())
	must(t, b.Exec("insert into t values (2)"))
	if got := queryInt(t, b, "select count(*) from t"); got != 2 {
		t.Fatalf("rows = %d, want 2", got)
	}
}

func TestBeginImmediateMakesAnotherWriterWaitThenFailWithBusy(t *testing.T) {
	path := cwalSet(t)
	a := openWriter(t, path, 0)
	b := openWriter(t, path, 50)
	must(t, a.BeginImmediate())
	start := time.Now()
	wantStatus(t, b.BeginImmediate(), StatusBusy, "second immediate transaction")
	if elapsed := time.Since(start); elapsed < 40*time.Millisecond {
		t.Fatalf("the second writer gave up after %v, before its busy timeout", elapsed)
	}
	wantStatus(t, putVector(b, "b"), StatusBusy, "a Zova call under an immediate transaction")
	must(t, a.Exec("insert into t values (1)"))
	must(t, a.Commit())
	must(t, putVector(b, "b"))
}

func TestThe65thReadWriteHandleReturnsBusy(t *testing.T) {
	path := cwalSet(t)
	writers := make([]*DB, 0, 64)
	for i := 0; i < 64; i++ {
		db, err := Open(path)
		must(t, err)
		writers = append(writers, db)
	}
	_, err := OpenWithOptions(path, OpenOptions{})
	wantStatus(t, err, StatusBusy, "the 65th read-write handle")
	if !strings.Contains(err.Error(), "64") {
		t.Fatalf("the refusal does not name the limit: %v", err)
	}
	reader, err := OpenWithOptions(path, OpenOptions{ReadOnly: true})
	must(t, err)
	must(t, reader.Close())
	for _, db := range writers {
		must(t, db.Close())
	}
	db, err := Open(path)
	must(t, err)
	must(t, db.Close())
}

func TestPoolWritersBeginOptimisticallyAndWriteDisjointMembersInParallel(t *testing.T) {
	path := cwalSet(t)
	pool, err := OpenPool(path, PoolOptions{ReaderCount: 1, WriterCount: 2, BusyTimeoutMS: 50})
	must(t, err)
	defer pool.Close()
	if pool.WriterCount() != 2 {
		t.Fatalf("WriterCount = %d, want 2", pool.WriterCount())
	}
	ctx := context.Background()
	w1, err := pool.Writer(ctx)
	must(t, err)
	w2, err := pool.Writer(ctx)
	must(t, err)
	short, cancel := context.WithTimeout(ctx, 10*time.Millisecond)
	if _, err := pool.Writer(short); err == nil {
		t.Fatal("a third writer was checked out of a pool of two")
	}
	cancel()
	must(t, w1.Begin())
	must(t, w2.Begin())
	must(t, w1.Exec("insert into t values (1)"))
	must(t, w1.Commit())
	wantStatus(t, w2.Exec("insert into t values (2)"), StatusConflict, "the second pool writer")
	must(t, w2.Rollback())
	must(t, w1.Close())
	must(t, w2.Close())

	var wg sync.WaitGroup
	errs := make(chan error, 2)
	for _, vectors := range []bool{false, true} {
		wg.Add(1)
		go func(vectors bool) {
			defer wg.Done()
			db, err := pool.Writer(ctx)
			if err != nil {
				errs <- err
				return
			}
			defer db.Close()
			for i := 0; i < 50; i++ {
				if vectors {
					err = putVector(db, fmt.Sprint(i))
				} else {
					err = db.KvPut([]byte("ns"), []byte(fmt.Sprint(i)), []byte("v"))
				}
				if err != nil {
					errs <- err
					return
				}
			}
		}(vectors)
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatal(err)
	}
	reader, err := pool.Reader(ctx)
	must(t, err)
	defer reader.Close()
	if n, err := reader.KvCount([]byte("ns")); err != nil || n != 50 {
		t.Fatalf("KvCount = %d, %v; want 50", n, err)
	}
}

func TestAPlainWALPoolKeepsOneWriter(t *testing.T) {
	path := tempZovaPath(t, "plain-pool")
	must(t, createPlain(t, path).Close())
	for _, writers := range []uint32{2, 65} {
		_, err := OpenPool(path, PoolOptions{WriterCount: writers})
		wantStatus(t, err, StatusInvalidArgument, fmt.Sprintf("a plain WAL pool of %d writers", writers))
	}
	pool, err := OpenPool(path, PoolOptions{})
	must(t, err)
	defer pool.Close()
	if pool.WriterCount() != 1 {
		t.Fatalf("WriterCount = %d, want 1", pool.WriterCount())
	}
}

// A write with rows left keeps its member and is saved at its end, and a
// write beside an open query is saved at once (#657, #658).
func TestStatementsThatOverlapOnAHandleLoseNoWrite(t *testing.T) {
	path := cwalSet(t)
	a := openWriter(t, path, 50)
	b := openWriter(t, path, 50)
	step := func(stmt *Stmt, want Step) {
		t.Helper()
		if got, err := stmt.Step(); err != nil || got != want {
			t.Fatalf("Step = %v, %v; want %v", got, err, want)
		}
	}
	write, err := a.Prepare("insert into t values (1), (2) returning x")
	must(t, err)
	step(write, StepRow)
	if got := queryInt(t, a, "select count(*) from t"); got != 2 {
		t.Fatalf("rows on the writing handle = %d, want 2", got)
	}
	wantStatus(t, b.Exec("insert into t values (9)"), StatusBusy, "a write beside another handle's open write")
	step(write, StepRow)
	step(write, StepDone)
	must(t, write.Close())
	must(t, b.Exec("insert into t values (3)"))

	query, err := a.Prepare("select x from t")
	must(t, err)
	step(query, StepRow)
	must(t, a.Exec("insert into t values (4)"))
	if got := queryInt(t, b, "select count(*) from t"); got != 4 {
		t.Fatalf("rows while the query is open = %d, want 4", got)
	}
	must(t, putVector(b, "beside"))
	must(t, query.Close())
	if got := queryInt(t, b, "select count(*) from t"); got != 4 {
		t.Fatalf("rows = %d, want 4", got)
	}

	// Closing a write early saves it, or says that it did not.
	write, err = a.Prepare("insert into t select count(*) from t returning x")
	must(t, err)
	step(write, StepRow)
	must(t, write.Close())
	if got := queryInt(t, b, "select count(*) from t"); got != 5 {
		t.Fatalf("rows after an early close = %d, want 5", got)
	}

	must(t, a.Exec("pragma foreign_keys = on; create table p(a primary key); create table c(a references p deferrable initially deferred)"))
	write, err = a.Prepare("insert into c values (1), (2) returning a")
	must(t, err)
	step(write, StepRow)
	wantStatus(t, write.Close(), StatusConstraint, "closing a write that breaks a foreign key")
	if err := write.Close(); err == nil {
		t.Fatal("the statement is still open after a failed close")
	}
	if got := queryInt(t, a, "select count(*) from c"); got != 0 {
		t.Fatalf("rows = %d, want 0", got)
	}
}

// A statement refused as busy keeps its bindings and its error, runs again
// from its start, and takes no later write with it (#688).
func TestARefusedStatementRunsAgainAndLosesNoWrite(t *testing.T) {
	path := cwalSet(t)
	a := openWriter(t, path, 50)
	b := openWriter(t, path, 50)
	refused, err := a.Prepare("insert into t values (?), (?) returning x")
	must(t, err)
	must(t, refused.BindInt64(1, 7))
	must(t, refused.BindInt64(2, 8))
	must(t, b.BeginImmediate())
	_, err = refused.Step()
	wantStatus(t, err, StatusBusy, "a write beside another handle's transaction")
	if !strings.Contains(err.Error(), "database is locked") {
		t.Fatalf("error = %q, want SQLite's message", err)
	}
	must(t, b.Commit())
	must(t, a.Exec("insert into t values (9)"))
	if got := queryInt(t, b, "select count(*) from t where x = 9"); got != 1 {
		t.Fatalf("rows written after the refused statement = %d, want 1", got)
	}
	for _, want := range []int64{7, 8} {
		if step, err := refused.Step(); err != nil || step != StepRow {
			t.Fatalf("Step = %v, %v; want a row", step, err)
		}
		if got, err := refused.ColumnInt64(0); err != nil || got != want {
			t.Fatalf("x = %d, %v; want %d", got, err, want)
		}
	}
	if step, err := refused.Step(); err != nil || step != StepDone {
		t.Fatalf("Step = %v, %v; want done", step, err)
	}
	must(t, b.BeginImmediate())
	_, err = refused.Step()
	wantStatus(t, err, StatusBusy, "a second refusal")
	must(t, b.Commit())
	must(t, refused.Reset())
	must(t, refused.Close())
	if got := queryInt(t, b, "select count(*) from t"); got != 3 {
		t.Fatalf("rows = %d, want 3", got)
	}
}
