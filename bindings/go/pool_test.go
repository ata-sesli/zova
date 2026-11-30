package zova

import (
	"context"
	"errors"
	"sync"
	"testing"
	"time"
)

// walPoolDatabase creates a WAL database with one records row.
func walPoolDatabase(t *testing.T, name string) string {
	t.Helper()
	path := tempZovaPath(t, name)
	db, err := Create(path)
	must(t, err)
	_, err = db.SetJournalMode(JournalModeWAL)
	must(t, err)
	must(t, db.Exec("create table records(id integer primary key, body text not null)"))
	must(t, db.Exec("insert into records(body) values ('seed')"))
	must(t, db.Close())
	return path
}

// countRecords is safe to call from any goroutine.
func countRecords(db *DB) (int64, error) {
	stmt, err := db.Prepare("select count(*) from records")
	if err != nil {
		return 0, err
	}
	defer stmt.Close()
	if _, err := stmt.Step(); err != nil {
		return 0, err
	}
	return stmt.ColumnInt64(0)
}

func TestPoolReadersRunInParallelWithAnOpenWrite(t *testing.T) {
	pool, err := OpenPool(walPoolDatabase(t, "parallel"), PoolOptions{ReaderCount: 3})
	must(t, err)
	defer pool.Close()
	if pool.ReaderCount() != 3 {
		t.Fatalf("ReaderCount = %d, want 3", pool.ReaderCount())
	}
	ctx := context.Background()

	writer, err := pool.Writer(ctx)
	must(t, err)
	must(t, writer.Begin())
	must(t, writer.Exec("insert into records(body) values ('uncommitted')"))

	// Three goroutines hold the three readers at once while the write
	// transaction stays open; each sees the last committed state.
	var ready sync.WaitGroup
	ready.Add(3)
	release := make(chan struct{})
	results := make(chan error, 3)
	for i := 0; i < 3; i++ {
		go func() {
			reader, err := pool.Reader(ctx)
			if err != nil {
				ready.Done()
				results <- err
				return
			}
			defer reader.Close()
			ready.Done()
			<-release
			count, err := countRecords(reader)
			if err == nil && count != 1 {
				err = errors.New("reader saw uncommitted rows")
			}
			results <- err
		}()
	}
	ready.Wait()
	close(release)
	for i := 0; i < 3; i++ {
		must(t, <-results)
	}

	must(t, writer.Commit())
	must(t, writer.Close())
	reader, err := pool.Reader(ctx)
	must(t, err)
	if count := scalarInt(t, reader, "select count(*) from records"); count != 2 {
		t.Fatalf("count = %d, want 2", count)
	}
	if err := reader.Exec("insert into records(body) values ('no')"); !errorStatusIs(err, StatusReadOnly) {
		t.Fatalf("reader write error = %v, want read-only", err)
	}
	must(t, reader.Close())
}

func TestPoolCheckoutHonorsContext(t *testing.T) {
	pool, err := OpenPool(walPoolDatabase(t, "context"), PoolOptions{ReaderCount: 1})
	must(t, err)
	defer pool.Close()

	held, err := pool.Reader(context.Background())
	must(t, err)
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	start := time.Now()
	if _, err := pool.Reader(ctx); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("Reader error = %v, want deadline exceeded", err)
	}
	if elapsed := time.Since(start); elapsed < 40*time.Millisecond {
		t.Fatalf("Reader returned after %v, want about 50ms", elapsed)
	}
	cancelled, cancelNow := context.WithCancel(context.Background())
	cancelNow()
	if _, err := pool.Writer(cancelled); !errors.Is(err, context.Canceled) {
		t.Fatalf("Writer error = %v, want canceled", err)
	}

	// A waiting checkout gets the reader once it is closed back.
	got := make(chan error, 1)
	go func() {
		reader, err := pool.Reader(context.Background())
		if err == nil {
			err = reader.Close()
		}
		got <- err
	}()
	select {
	case err := <-got:
		t.Fatalf("checkout finished before the reader was returned: %v", err)
	case <-time.After(30 * time.Millisecond):
	}
	must(t, held.Close())
	must(t, <-got)
}

func TestPoolCloseRefusesCheckedOutHandlesAndRollsBack(t *testing.T) {
	pool, err := OpenPool(walPoolDatabase(t, "close"), PoolOptions{ReaderCount: 1})
	must(t, err)
	ctx := context.Background()

	writer, err := pool.Writer(ctx)
	must(t, err)
	must(t, writer.Begin())
	must(t, writer.Exec("insert into records(body) values ('abandoned')"))
	if err := pool.Close(); !errorStatusIs(err, StatusMisuse) {
		t.Fatalf("Close error = %v, want misuse", err)
	}
	if err := pool.SetObjectCompression(ObjectCompressionLZ4); !errorStatusIs(err, StatusMisuse) {
		t.Fatalf("SetObjectCompression error = %v, want misuse", err)
	}
	// An open statement is finalized when the handle is closed back.
	_, err = writer.Prepare("select 1")
	must(t, err)
	must(t, writer.Close())
	if err := writer.Exec("select 1"); !errorStatusIs(err, StatusMisuse) {
		t.Fatalf("Exec after Close error = %v, want misuse", err)
	}

	writer, err = pool.Writer(ctx)
	must(t, err)
	if count := scalarInt(t, writer, "select count(*) from records"); count != 1 {
		t.Fatalf("count = %d, want 1 after rollback", count)
	}
	must(t, writer.Close())
	must(t, pool.SetObjectCompression(ObjectCompressionLZ4))

	must(t, pool.Close())
}

func TestPoolFunctionRunsOnEveryReaderConcurrently(t *testing.T) {
	pool, err := OpenPool(walPoolDatabase(t, "function"), PoolOptions{ReaderCount: 2})
	must(t, err)
	defer pool.Close()
	must(t, pool.RegisterFunction("pool_double", 1, SQLFunctionFlags{Deterministic: true}, func(args []any) (any, error) {
		return args[0].(int64) * 2, nil
	}))
	if err := pool.RegisterFunction("pool_double", 1, SQLFunctionFlags{}, func([]any) (any, error) { return nil, nil }); !errorStatusIs(err, StatusInvalidArgument) {
		t.Fatalf("duplicate registration error = %v, want invalid argument", err)
	}

	var wg sync.WaitGroup
	totals := make([]int64, 2)
	errs := make([]error, 2)
	for i := 0; i < 2; i++ {
		wg.Add(1)
		go func(index int) {
			defer wg.Done()
			reader, err := pool.Reader(context.Background())
			if err != nil {
				errs[index] = err
				return
			}
			defer reader.Close()
			for value := int64(0); value < 200; value++ {
				stmt, err := reader.Prepare("select pool_double(?1)")
				if err != nil {
					errs[index] = err
					return
				}
				_ = stmt.BindInt64(1, value+int64(index))
				_, err = stmt.Step()
				got, _ := stmt.ColumnInt64(0)
				_ = stmt.Close()
				if err != nil {
					errs[index] = err
					return
				}
				totals[index] += got
			}
		}(i)
	}
	wg.Wait()
	must(t, errs[0])
	must(t, errs[1])
	if totals[0] != 39800 || totals[1] != 40200 {
		t.Fatalf("totals = %v, want [39800 40200]", totals)
	}
}

func TestPoolRefusesInMemoryDatabasesAndTooManyReaders(t *testing.T) {
	if _, err := OpenPool(":memory:", PoolOptions{}); !errorStatusIs(err, StatusInvalidArgument) {
		t.Fatalf("in-memory error = %v, want invalid argument", err)
	}
	path := walPoolDatabase(t, "refused")
	if _, err := OpenPool(path, PoolOptions{ReaderCount: 65}); !errorStatusIs(err, StatusInvalidArgument) {
		t.Fatalf("65 readers error = %v, want invalid argument", err)
	}
	pool, err := OpenPool(path, PoolOptions{})
	must(t, err)
	if pool.ReaderCount() != 4 {
		t.Fatalf("ReaderCount = %d, want 4", pool.ReaderCount())
	}
	must(t, pool.Close())
	if _, err := pool.Reader(context.Background()); !errorStatusIs(err, StatusMisuse) {
		t.Fatalf("Reader after Close error = %v, want misuse", err)
	}
}

func TestPoolNotificationsReachPoolAndReaderSubscriptionsAfterCommit(t *testing.T) {
	pool, err := OpenPool(walPoolDatabase(t, "notify"), PoolOptions{ReaderCount: 1})
	must(t, err)
	ctx := context.Background()
	poolSub, err := pool.Listen("records")
	must(t, err)
	if _, err := pool.Listen("_zova_reserved"); err == nil {
		t.Fatal("Listen on a reserved channel succeeded")
	}

	reader, err := pool.Reader(ctx)
	must(t, err)
	readerSub, err := reader.Listen("records")
	must(t, err)

	writer, err := pool.Writer(ctx)
	must(t, err)
	must(t, writer.Begin())
	must(t, writer.Exec("insert into records(body) values ('announced')"))
	must(t, writer.Notify("records", "inserted"))
	if note, err := poolSub.TryReceive(); err != nil || note != nil {
		t.Fatalf("before commit TryReceive = %v, %v; want nil, nil", note, err)
	}
	must(t, writer.Commit())
	must(t, writer.Close())

	// The pool subscription is received from another goroutine.
	received := make(chan *Notification, 1)
	go func() {
		note, err := poolSub.TryReceive()
		if err != nil {
			t.Error(err)
		}
		received <- note
	}()
	note := <-received
	if note == nil || note.Payload != "inserted" {
		t.Fatalf("pool subscription got %+v, want payload inserted", note)
	}
	fromReader, err := readerSub.TryReceive()
	must(t, err)
	if fromReader == nil || fromReader.Sequence != note.Sequence {
		t.Fatalf("reader subscription got %+v, want sequence %d", fromReader, note.Sequence)
	}
	must(t, readerSub.Close())
	must(t, reader.Close())

	// An open pool subscription keeps the pool open.
	if err := pool.Close(); !errorStatusIs(err, StatusMisuse) {
		t.Fatalf("Close with an open subscription = %v, want misuse", err)
	}
	must(t, poolSub.Close())
	if _, err := poolSub.TryReceive(); !errorStatusIs(err, StatusMisuse) {
		t.Fatalf("TryReceive after Close = %v, want misuse", err)
	}
	must(t, pool.Close())
}

func TestHasChangedSeesCommitsFromOtherHandles(t *testing.T) {
	path := walPoolDatabase(t, "changed")
	pool, err := OpenPool(path, PoolOptions{ReaderCount: 1})
	must(t, err)
	defer pool.Close()
	ctx := context.Background()
	reader, err := pool.Reader(ctx)
	must(t, err)
	defer reader.Close()

	check := func(want bool) {
		t.Helper()
		changed, err := reader.HasChanged()
		must(t, err)
		if changed != want {
			t.Fatalf("HasChanged = %v, want %v", changed, want)
		}
	}
	check(true)
	check(false)

	other, err := Open(path)
	must(t, err)
	must(t, other.Exec("insert into records(body) values ('changed')"))
	must(t, other.Close())
	check(true)
	check(false)
}
