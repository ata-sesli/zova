package zova

import (
	"bytes"
	"compress/gzip"
	"encoding/base64"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

func tempZovaPath(t *testing.T, name string) string {
	t.Helper()
	return filepath.Join(t.TempDir(), name+".zova")
}

func TestSQLiteCapabilities(t *testing.T) {
	db, err := Create(tempZovaPath(t, "capabilities"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	sql, err := os.ReadFile("../../tests/sqlite_capabilities.sql")
	if err != nil {
		t.Fatal(err)
	}
	if err := db.Exec(string(sql)); err != nil {
		t.Fatal(err)
	}
}

func TestABIVersionAndStatusNames(t *testing.T) {
	major, minor, patch := ABIVersionNumbers()
	if major != 2 || minor != 0 || patch != 0 {
		t.Fatalf("unexpected ABI version: %d.%d.%d", major, minor, patch)
	}
	if got := ABIVersion(); got != "2.0.0-alpha.1" {
		t.Fatalf("unexpected ABI version string: %q", got)
	}
	if got := StatusName(StatusOK); got != "ZOVA_OK" {
		t.Fatalf("unexpected OK status name: %q", got)
	}
	if got := StatusName(StatusExtensionUnavailable); got != "ZOVA_EXTENSION_UNAVAILABLE" {
		t.Fatalf("unexpected extension status name: %q", got)
	}
}

func TestCreateOpenExecAndPreparedStatements(t *testing.T) {
	path := tempZovaPath(t, "records")
	db, err := Create(path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	if err := db.Exec(`create table records(
		id integer primary key,
		name text not null,
		score real not null,
		note text,
		data blob,
		empty_text text not null,
		empty_blob blob not null
	)`); err != nil {
		t.Fatal(err)
	}

	insert, err := db.Prepare(`insert into records(
		id, name, score, note, data, empty_text, empty_blob
	) values (:id, :name, ?3, ?4, ?5, ?6, ?7)`)
	if err != nil {
		t.Fatal(err)
	}
	defer insert.Close()

	if count, err := insert.ParameterCount(); err != nil || count != 7 {
		t.Fatalf("parameter count = %d, %v", count, err)
	}
	if index, err := insert.ParameterIndex(":name"); err != nil || index != 2 {
		t.Fatalf("parameter index = %d, %v", index, err)
	}
	if index, err := insert.ParameterIndex(":missing"); err != nil || index != 0 {
		t.Fatalf("missing parameter index = %d, %v", index, err)
	}

	must(t, insert.BindInt64(1, 7))
	must(t, insert.BindText(2, "hello"))
	must(t, insert.BindFloat64(3, 3.5))
	must(t, insert.BindNull(4))
	must(t, insert.BindBlob(5, []byte{0, 1, 2, 3}))
	must(t, insert.BindText(6, ""))
	must(t, insert.BindBlob(7, []byte{}))
	if step, err := insert.Step(); err != nil || step != StepDone {
		t.Fatalf("insert step = %v, %v", step, err)
	}
	if rowid, err := db.LastInsertRowID(); err != nil || rowid != 7 {
		t.Fatalf("last insert rowid = %d, %v", rowid, err)
	}
	if changes, err := db.Changes(); err != nil || changes != 1 {
		t.Fatalf("changes = %d, %v", changes, err)
	}
	if total, err := db.TotalChanges(); err != nil || total < 1 {
		t.Fatalf("total changes = %d, %v", total, err)
	}
	must(t, insert.Close())

	query, err := db.Prepare(`select id, name, score, note, data, empty_text, empty_blob from records where id = ?1`)
	if err != nil {
		t.Fatal(err)
	}
	defer query.Close()
	must(t, query.BindInt64(1, 7))
	if step, err := query.Step(); err != nil || step != StepRow {
		t.Fatalf("query step = %v, %v", step, err)
	}
	if count, err := query.ColumnCount(); err != nil || count != 7 {
		t.Fatalf("column count = %d, %v", count, err)
	}
	if column, err := query.ColumnName(0); err != nil || column != "id" {
		t.Fatalf("column 0 name = %q, %v", column, err)
	}
	if column, err := query.ColumnName(1); err != nil || column != "name" {
		t.Fatalf("column 1 name = %q, %v", column, err)
	}
	if typ, err := query.ColumnType(3); err != nil || typ != ColumnNull {
		t.Fatalf("note type = %v, %v", typ, err)
	}
	if id, err := query.ColumnInt64(0); err != nil || id != 7 {
		t.Fatalf("id = %d, %v", id, err)
	}
	if name, ok, err := query.ColumnText(1); err != nil || !ok || name != "hello" {
		t.Fatalf("name = %q %v, %v", name, ok, err)
	}
	if score, err := query.ColumnFloat64(2); err != nil || score != 3.5 {
		t.Fatalf("score = %f, %v", score, err)
	}
	if note, ok, err := query.ColumnText(3); err != nil || ok || note != "" {
		t.Fatalf("note = %q %v, %v", note, ok, err)
	}
	if data, ok, err := query.ColumnBlob(4); err != nil || !ok || !bytes.Equal(data, []byte{0, 1, 2, 3}) {
		t.Fatalf("data = %v %v, %v", data, ok, err)
	}
	if text, ok, err := query.ColumnText(5); err != nil || !ok || text != "" {
		t.Fatalf("empty text = %q %v, %v", text, ok, err)
	}
	if blob, ok, err := query.ColumnBlob(6); err != nil || !ok || len(blob) != 0 {
		t.Fatalf("empty blob = %v %v, %v", blob, ok, err)
	}
	if step, err := query.Step(); err != nil || step != StepDone {
		t.Fatalf("done step = %v, %v", step, err)
	}
}

func TestBundledTrgmExtensionSQLSurfaceWorksAfterReopen(t *testing.T) {
	path := tempZovaPath(t, "trgm")
	{
		db, err := Create(path)
		if err != nil {
			t.Fatal(err)
		}
		installTrgmFixture(t, db)
		must(t, db.Close())
	}

	db, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	create, err := db.Prepare("select zova_trgm_create_index('messages')")
	if err != nil {
		t.Fatal(err)
	}
	if step, err := create.Step(); err != nil || step != StepRow {
		t.Fatalf("create index step = %v, %v", step, err)
	}
	must(t, create.Close())

	put, err := db.Prepare("select zova_trgm_put('messages', ?1, 'record', 'messages', ?2, ?3)")
	if err != nil {
		t.Fatal(err)
	}
	must(t, put.BindText(1, "message:123"))
	must(t, put.BindText(2, "123"))
	must(t, put.BindText(3, "attachment upload failed"))
	if step, err := put.Step(); err != nil || step != StepRow {
		t.Fatalf("put step = %v, %v", step, err)
	}
	must(t, put.Close())

	search, err := db.Prepare(`
		select document_id, score
		from zova_trgm_search
		where index_name = 'messages'
		  and query = ?1
		  and "limit" = 1
		order by rank`)
	if err != nil {
		t.Fatal(err)
	}
	defer search.Close()
	must(t, search.BindText(1, "attachement failed"))
	if step, err := search.Step(); err != nil || step != StepRow {
		t.Fatalf("search step = %v, %v", step, err)
	}
	documentID, ok, err := search.ColumnText(0)
	if err != nil || !ok || documentID != "message:123" {
		t.Fatalf("document_id = %q, %v, %v", documentID, ok, err)
	}
	score, err := search.ColumnFloat64(1)
	if err != nil || score <= 0.20 {
		t.Fatalf("score = %f, %v", score, err)
	}
}

func installTrgmFixture(t *testing.T, db *DB) {
	t.Helper()
	must(t, db.Exec(`insert into _zova_extensions
		(name, version, storage_prefix, zova_abi_min, capabilities, required, installed_at_unix, manifest_json)
		values ('trgm', '0.1.0', '_zova_ext_trgm_', '0.21.0', 'sql,trgm', 1, 0,
		        '{"extension":"trgm","version":"0.1.0"}')`))
	must(t, db.Exec(`create table _zova_ext_trgm_meta (key text primary key, value text not null)`))
	must(t, db.Exec(`insert into _zova_ext_trgm_meta (key, value)
		values ('schema_version', '1'), ('extension_version', '0.1.0')`))
	must(t, db.Exec(`create table _zova_ext_trgm_indexes (
		name text primary key,
		created_order integer not null unique
	)`))
	must(t, db.Exec(`create table _zova_ext_trgm_documents (
		index_name text not null,
		document_id text not null,
		target_type text not null,
		target_namespace text,
		target_ref text,
		normalized_len integer not null,
		text_hash blob not null check (length(text_hash) = 32),
		term_count integer not null,
		updated_at_unix integer not null,
		primary key (index_name, document_id)
	)`))
	must(t, db.Exec(`create table _zova_ext_trgm_terms (
		index_name text not null,
		term blob not null check (length(term) = 3),
		document_count integer not null,
		primary key (index_name, term)
	)`))
	must(t, db.Exec(`create table _zova_ext_trgm_postings (
		index_name text not null,
		term blob not null check (length(term) = 3),
		document_id text not null,
		count integer not null,
		primary key (index_name, term, document_id)
	)`))
}

func TestResetClearBindingsTransactionsVacuumAndMultipleHandles(t *testing.T) {
	path := tempZovaPath(t, "lifecycle")
	db, err := Create(path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	must(t, db.Exec("create table items(id integer primary key, body text not null)"))

	stmt, err := db.Prepare("select ?1")
	if err != nil {
		t.Fatal(err)
	}
	defer stmt.Close()
	must(t, stmt.BindText(1, "sticky"))
	assertSingleText(t, stmt, "sticky", true)
	must(t, stmt.Reset())
	assertSingleText(t, stmt, "sticky", true)
	must(t, stmt.Reset())
	must(t, stmt.ClearBindings())
	assertSingleText(t, stmt, "", false)
	must(t, stmt.Close())

	must(t, db.Begin())
	must(t, db.Exec("insert into items(body) values ('rolled back')"))
	must(t, db.Rollback())
	if got := scalarInt(t, db, "select count(*) from items"); got != 0 {
		t.Fatalf("rollback count = %d", got)
	}

	must(t, db.BeginImmediate())
	must(t, db.Exec("insert into items(body) values ('committed')"))
	must(t, db.Commit())
	if got := scalarInt(t, db, "select count(*) from items"); got != 1 {
		t.Fatalf("commit count = %d", got)
	}

	must(t, db.BeginImmediate())
	must(t, db.Exec("insert into items(body) values ('outer')"))
	must(t, db.Savepoint("sp_vectors"))
	must(t, db.Exec("insert into items(body) values ('rolled back')"))
	// A synchronous object put joins the savepoint; the streaming writer is
	// what still rejects an active caller transaction.
	spObject, err := db.PutObject([]byte("rolled back with the savepoint"))
	must(t, err)
	if exists, err := db.HasObject(spObject); err != nil || !exists {
		t.Fatalf("object inside savepoint exists = %v, %v", exists, err)
	}
	must(t, db.CreateVectorCollection("temporary_vectors", VectorCollectionOptions{
		Dimensions:  2,
		Metric:      VectorMetricL2,
		ElementType: VectorElementTypeF32,
	}))
	must(t, db.PutVector("temporary_vectors", "v1", VectorValues{ElementType: VectorElementTypeF32, F32: []float32{1, 2}}))
	must(t, db.RollbackToSavepoint("sp_vectors"))
	must(t, db.ReleaseSavepoint("sp_vectors"))
	if exists, err := db.HasVectorCollection("temporary_vectors"); err != nil || exists {
		t.Fatalf("temporary vector collection exists = %v, %v", exists, err)
	}
	if exists, err := db.HasObject(spObject); err != nil || exists {
		t.Fatalf("object rolled back with savepoint exists = %v, %v", exists, err)
	}

	must(t, db.Savepoint("sp_release"))
	must(t, db.Exec("insert into items(body) values ('kept by savepoint')"))
	must(t, db.ReleaseSavepoint("sp_release"))
	must(t, db.Commit())
	if got := scalarInt(t, db, "select count(*) from items where body != 'rolled back'"); got != 3 {
		t.Fatalf("savepoint count = %d", got)
	}
	if err := db.Savepoint("bad name"); !errorStatusIs(err, StatusInvalidArgument) {
		t.Fatalf("invalid savepoint error = %v, want StatusInvalidArgument", err)
	}
	if err := db.ReleaseSavepoint("missing_sp"); err == nil || !strings.Contains(err.Error(), "no such savepoint") {
		t.Fatalf("missing savepoint error = %v, want useful diagnostic", err)
	}

	must(t, db.WithSavepoint("sp_scoped_keep", func(db *DB) error {
		return db.Exec("insert into items(body) values ('kept scoped')")
	}))
	err = db.WithSavepoint("sp_scoped_fail", func(db *DB) error {
		must(t, db.Exec("insert into items(body) values ('rolled back scoped')"))
		return db.Exec("select * from missing_table")
	})
	if err == nil {
		t.Fatalf("WithSavepoint failure = nil, want error")
	}
	invoked := false
	if err := db.WithSavepoint("bad name", func(db *DB) error {
		invoked = true
		return db.Exec("insert into items(body) values ('not invoked')")
	}); !errorStatusIs(err, StatusInvalidArgument) {
		t.Fatalf("invalid WithSavepoint error = %v, want StatusInvalidArgument", err)
	}
	if invoked {
		t.Fatalf("WithSavepoint invoked callback for invalid name")
	}
	must(t, db.WithSavepoint("sp_outer", func(db *DB) error {
		must(t, db.Exec("insert into items(body) values ('outer scoped')"))
		return db.WithSavepoint("sp_inner", func(db *DB) error {
			return db.Exec("insert into items(body) values ('inner scoped')")
		})
	}))
	if got := scalarInt(t, db, "select count(*) from items where body in ('kept scoped', 'outer scoped', 'inner scoped')"); got != 3 {
		t.Fatalf("WithSavepoint kept count = %d", got)
	}
	if got := scalarInt(t, db, "select count(*) from items where body like '%rolled back%' or body = 'not invoked'"); got != 0 {
		t.Fatalf("WithSavepoint rolled back count = %d", got)
	}

	must(t, db.Vacuum())

	second, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer second.Close()
	if got := scalarInt(t, second, "select count(*) from items"); got != 6 {
		t.Fatalf("second handle count = %d", got)
	}

	readonly, err := OpenWithOptions(path, OpenOptions{ReadOnly: true, BusyTimeoutMS: 1})
	if err != nil {
		t.Fatal(err)
	}
	defer readonly.Close()
	must(t, readonly.SetBusyTimeout(0))
	must(t, readonly.SetBusyTimeout(2))
	if got := scalarInt(t, readonly, "select count(*) from items"); got != 6 {
		t.Fatalf("readonly count = %d", got)
	}
	err = readonly.Exec("insert into items(body) values ('blocked')")
	if !errorStatusIs(err, StatusReadOnly) {
		t.Fatalf("readonly write error = %v, want StatusReadOnly", err)
	}
}

func TestBackupCompactAndRestore(t *testing.T) {
	source := tempZovaPath(t, "ops-source")
	backup := tempZovaPath(t, "ops-backup")
	compact := tempZovaPath(t, "ops-compact")
	restored := tempZovaPath(t, "ops-restored")
	noVerify := tempZovaPath(t, "ops-no-verify")
	db, err := Create(source)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	must(t, db.Exec("create table records(id integer primary key, body text not null)"))
	must(t, db.Exec("insert into records(body) values ('kept')"))
	objectID, err := db.PutObject([]byte("go operational object bytes"))
	if err != nil {
		t.Fatal(err)
	}
	must(t, db.CreateVectorCollection("chunks", VectorCollectionOptions{
		Dimensions:  2,
		Metric:      VectorMetricL2,
		ElementType: VectorElementTypeF32,
	}))
	must(t, db.PutVector("chunks", "near", VectorValues{ElementType: VectorElementTypeF32, F32: []float32{0, 0}}))
	must(t, db.PutVector("chunks", "far", VectorValues{ElementType: VectorElementTypeF32, F32: []float32{10, 0}}))

	must(t, db.BackupTo(backup))
	must(t, db.CompactTo(compact))
	must(t, db.BackupTo(noVerify, BackupOptions{NoVerify: true}))
	if err := db.BackupTo(backup); !errorStatusIs(err, StatusDestinationExists) {
		t.Fatalf("backup destination conflict = %v, want StatusDestinationExists", err)
	}
	if err := db.CompactTo("bad-destination.db"); !errorStatusIs(err, StatusNotZovaPath) {
		t.Fatalf("compact bad destination = %v, want StatusNotZovaPath", err)
	}
	if err := db.BackupTo(tempZovaPath(t, "too-many-options"), BackupOptions{}, BackupOptions{}); !errorStatusIs(err, StatusInvalidArgument) {
		t.Fatalf("too many backup options = %v, want StatusInvalidArgument", err)
	}

	must(t, RestoreBackup(backup, restored))
	if err := RestoreBackup("bad-source.db", tempZovaPath(t, "bad-restore")); !errorStatusIs(err, StatusNotZovaPath) {
		t.Fatalf("restore bad source = %v, want StatusNotZovaPath", err)
	}

	for _, path := range []string{backup, compact, restored, noVerify} {
		verifyOperationalCopy(t, path, objectID)
	}
}

func TestCreateMemoryAndRestoreBackupToMemory(t *testing.T) {
	source := tempZovaPath(t, "memory-source")
	backup := tempZovaPath(t, "memory-backup")
	{
		db, err := Create(source)
		if err != nil {
			t.Fatal(err)
		}
		must(t, db.Exec("create table payload(id integer primary key, body text not null)"))
		must(t, db.Exec("insert into payload(body) values ('from file')"))
		must(t, db.Close())
	}

	restored, err := RestoreBackupToMemory(source)
	if err != nil {
		t.Fatal(err)
	}
	defer restored.Close()
	if got := scalarInt(t, restored, "select count(*) from payload"); got != 1 {
		t.Fatalf("restored memory row count = %d", got)
	}

	memory, err := CreateMemory()
	if err != nil {
		t.Fatal(err)
	}
	must(t, memory.Exec("create table memory_rows(id integer primary key, body text not null)"))
	must(t, memory.Exec("insert into memory_rows(body) values ('volatile only')"))
	must(t, memory.BackupTo(backup))
	must(t, memory.Close())

	other, err := CreateMemory()
	if err != nil {
		t.Fatal(err)
	}
	defer other.Close()
	if err := other.Exec("select * from memory_rows"); !errorStatusIs(err, StatusSQLiteError) {
		t.Fatalf("isolated memory exec = %v, want StatusSQLiteError", err)
	}

	file, err := Open(backup)
	if err != nil {
		t.Fatal(err)
	}
	must(t, file.Close())
	verifyMemoryBackup(t, backup)

	roundTrip, err := RestoreBackupToMemory(backup, RestoreOptions{NoVerify: true})
	if err != nil {
		t.Fatal(err)
	}
	defer roundTrip.Close()
	if got := scalarInt(t, roundTrip, "select count(*) from memory_rows"); got != 1 {
		t.Fatalf("round-trip memory row count = %d", got)
	}
}

func verifyMemoryBackup(t *testing.T, path string) {
	t.Helper()
	db, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if got := scalarInt(t, db, "select count(*) from memory_rows"); got != 1 {
		t.Fatalf("backup memory row count = %d", got)
	}
}

func TestConversionInteriorNULAndUseAfterClose(t *testing.T) {
	dir := t.TempDir()
	source := filepath.Join(dir, "source.db")
	destination := filepath.Join(dir, "converted.zova")
	createPlainSQLite(t, source)

	if err := ConvertSqliteToZova(source, destination); err != nil {
		t.Fatal(err)
	}
	db, err := Open(destination)
	if err != nil {
		t.Fatal(err)
	}
	if got := scalarInt(t, db, "select count(*) from source_rows"); got != 1 {
		t.Fatalf("converted row count = %d", got)
	}
	stmt, err := db.Prepare("select body from source_rows where id = 1")
	if err != nil {
		t.Fatal(err)
	}
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}
	if err := db.Exec("select 1"); err == nil {
		t.Fatal("Exec after Close returned nil error")
	}
	if _, err := stmt.Step(); err == nil {
		t.Fatal("Step after DB Close returned nil error")
	}

	if _, err := Create("bad\x00path.zova"); err == nil {
		t.Fatal("Create accepted path with NUL")
	}

	db2, err := Create(filepath.Join(dir, "nul.zova"))
	if err != nil {
		t.Fatal(err)
	}
	defer db2.Close()
	if err := db2.Exec("select '\x00'"); err == nil {
		t.Fatal("Exec accepted SQL with NUL")
	}
}

func verifyOperationalCopy(t *testing.T, path string, objectID ObjectID) {
	t.Helper()
	db, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	if got := scalarInt(t, db, "select count(*) from records where body = 'kept'"); got != 1 {
		t.Fatalf("%s record count = %d", path, got)
	}
	object, err := db.GetObject(objectID)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(object, []byte("go operational object bytes")) {
		t.Fatalf("%s object mismatch", path)
	}
	results, err := db.SearchVectors("chunks", VectorValues{ElementType: VectorElementTypeF32, F32: []float32{0, 0}}, 2)
	if err != nil {
		t.Fatal(err)
	}
	if len(results) == 0 || results[0].ID != "near" {
		t.Fatalf("%s vector results = %#v", path, results)
	}

	stmt, err := db.Prepare("select zova_vector_distance('chunks', 'near', ?1)")
	if err != nil {
		t.Fatal(err)
	}
	defer stmt.Close()
	must(t, stmt.BindBlob(1, EncodeVectorBlob([]float32{0, 0})))
	if step, err := stmt.Step(); err != nil || step != StepRow {
		t.Fatalf("distance step = %v, %v", step, err)
	}
	if distance, err := stmt.ColumnFloat64(0); err != nil || distance != 0 {
		t.Fatalf("distance = %f, %v", distance, err)
	}
}

func TestConcurrentOneDBCallsAndCopiedDiagnostics(t *testing.T) {
	db, err := Create(tempZovaPath(t, "concurrent"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	must(t, db.Exec("create table events(id integer primary key, worker integer not null, seq integer not null)"))

	const workerCount = 6
	const insertsPerWorker = 12
	errs := make(chan error, workerCount)
	var wg sync.WaitGroup
	for worker := 0; worker < workerCount; worker++ {
		worker := worker
		wg.Add(1)
		go func() {
			defer wg.Done()
			for seq := 0; seq < insertsPerWorker; seq++ {
				if err := db.Exec(fmt.Sprintf(
					"insert into events(worker, seq) values (%d, %d)",
					worker,
					seq,
				)); err != nil {
					errs <- err
					return
				}
			}
		}()
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		if err != nil {
			t.Fatal(err)
		}
	}
	if got := scalarInt(t, db, "select count(*) from events"); got != workerCount*insertsPerWorker {
		t.Fatalf("concurrent insert count = %d", got)
	}

	stmt, err := db.Prepare("select id as event_id, worker from events")
	if err != nil {
		t.Fatal(err)
	}
	defer stmt.Close()

	errs = make(chan error, workerCount)
	for worker := 0; worker < workerCount; worker++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := 0; i < 50; i++ {
				count, err := stmt.ColumnCount()
				if err != nil {
					errs <- err
					return
				}
				if count != 2 {
					errs <- fmt.Errorf("column count = %d", count)
					return
				}
				name, err := stmt.ColumnName(0)
				if err != nil {
					errs <- err
					return
				}
				if name != "event_id" {
					errs <- fmt.Errorf("column name = %q", name)
					return
				}
			}
		}()
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		if err != nil {
			t.Fatal(err)
		}
	}

	err = db.Exec("select * from no_such_table")
	if err == nil {
		t.Fatal("missing table query succeeded")
	}
	copied := err.Error()
	if !strings.Contains(copied, "no_such_table") {
		t.Fatalf("diagnostic = %q", copied)
	}
	must(t, db.Exec("create table after_error(id integer)"))
	if !strings.Contains(err.Error(), "no_such_table") {
		t.Fatalf("diagnostic was not copied: %q", err.Error())
	}
}

func assertSingleText(t *testing.T, stmt *Stmt, want string, wantOK bool) {
	t.Helper()
	step, err := stmt.Step()
	if err != nil {
		t.Fatal(err)
	}
	if step != StepRow {
		t.Fatalf("step = %v, want row", step)
	}
	got, ok, err := stmt.ColumnText(0)
	if err != nil {
		t.Fatal(err)
	}
	if got != want || ok != wantOK {
		t.Fatalf("text = %q %v, want %q %v", got, ok, want, wantOK)
	}
	step, err = stmt.Step()
	if err != nil {
		t.Fatal(err)
	}
	if step != StepDone {
		t.Fatalf("step = %v, want done", step)
	}
}

func TestWithSavepointUndoesAFailedReleaseAndAPanic(t *testing.T) {
	path := tempZovaPath(t, "savepoint-release.zova")
	db, err := Create(path)
	must(t, err)
	defer db.Close()
	must(t, db.Exec("pragma foreign_keys = on"))
	must(t, db.Exec("create table parent(id integer primary key)"))
	must(t, db.Exec("create table child(parent integer references parent(id) deferrable initially deferred)"))

	// The release is the commit, and the foreign key fails it.
	err = db.WithSavepoint("sp", func(db *DB) error {
		return db.Exec("insert into child(parent) values (99)")
	})
	if !errorStatusIs(err, StatusConstraint) {
		t.Fatalf("failed release = %v, want StatusConstraint", err)
	}
	must(t, db.Exec("insert into parent(id) values (1)"))

	func() {
		defer func() {
			if value := recover(); value != "inside the savepoint" {
				t.Fatalf("recovered %v", value)
			}
		}()
		_ = db.WithSavepoint("sp", func(db *DB) error {
			must(t, db.Exec("insert into parent(id) values (2)"))
			panic("inside the savepoint")
		})
	}()
	must(t, db.Exec("insert into parent(id) values (3)"))

	// Another handle sees both later writes and nothing of the two calls.
	other, err := Open(path)
	must(t, err)
	defer other.Close()
	if got := scalarInt(t, other, "select group_concat(id, '') from parent"); got != 13 {
		t.Fatalf("parents = %d, want 1 and 3", got)
	}
	if got := scalarInt(t, other, "select count(*) from child"); got != 0 {
		t.Fatalf("children = %d", got)
	}
}

func TestWithSavepointEndsTheTransactionItStarted(t *testing.T) {
	path := tempZovaPath(t, "savepoint-owned.zova")
	db, err := Create(path)
	must(t, err)
	defer db.Close()
	must(t, db.Exec("create table t(v integer)"))
	other, err := Open(path)
	must(t, err)
	defer other.Close()

	// SQLite releases no savepoint while a write still runs.
	for _, fail := range []bool{false, true} {
		var running *Stmt
		err = db.WithSavepoint("sp", func(db *DB) error {
			var err error
			running, err = db.Prepare("insert into t values (7), (8) returning v")
			must(t, err)
			_, err = running.Step()
			must(t, err)
			if fail {
				return newError(StatusInvalidArgument, "callback")
			}
			return nil
		})
		if err == nil {
			t.Fatal("the release succeeded beside a running write")
		}
		must(t, running.Close())
		must(t, db.Exec("insert into t values (1)"))
	}
	if got := scalarInt(t, other, "select group_concat(v, '') from t"); got != 11 {
		t.Fatalf("rows = %d, want the two later writes", got)
	}

	protocol, err := db.CommitProtocol()
	must(t, err)
	if protocol != CommitProtocolCWAL {
		failIfCWALRequired(t)
		return
	}
	conflict := func(db *DB) error {
		scalarInt(t, db, "select count(*) from t")
		must(t, other.Exec("insert into t values (2)"))
		return db.Exec("insert into t values (100)")
	}
	wantStatus(t, db.WithSavepoint("sp", conflict), StatusConflict, "the helper")
	must(t, db.Exec("insert into t values (3)"))
	if got := scalarInt(t, other, "select group_concat(v, '') from t"); got != 1123 {
		t.Fatalf("rows = %d, want 1123", got)
	}

	// The caller's transaction waits for the caller's rollback.
	must(t, db.Begin())
	wantStatus(t, db.WithSavepoint("sp", conflict), StatusConflict, "the helper in a transaction")
	wantStatus(t, db.Exec("insert into t values (100)"), StatusConflict, "a write before the rollback")
	must(t, db.Rollback())
	must(t, db.Exec("insert into t values (4)"))
}

func scalarInt(t *testing.T, db *DB, sql string) int64 {
	t.Helper()
	stmt, err := db.Prepare(sql)
	if err != nil {
		t.Fatal(err)
	}
	defer stmt.Close()
	step, err := stmt.Step()
	if err != nil {
		t.Fatal(err)
	}
	if step != StepRow {
		t.Fatalf("step = %v, want row", step)
	}
	value, err := stmt.ColumnInt64(0)
	if err != nil {
		t.Fatal(err)
	}
	return value
}

func createPlainSQLite(t *testing.T, path string) {
	t.Helper()
	const fixture = "" +
		"H4sIAAAAAAAC/+3XOwrCQBAG4NkoWPloxHYgjYLYeAGjpLPx0UvUjSwmrm42aEoPId7J03gEIyqKjb38H/PDDDMXmMloqKzk" +
		"UJs4sNylGglBPWYicp55EXmKX/MvDnVOl/L9uHqmvAAAAAAAAADgbSVKDdcVx7oN5pFMdGoWcmb0PvloncHY96Y+T73+0OeP" +
		"RVMtWW2sXEnDW6PiwGS8llmb53qZsZUHyxudJ42i1uM3v1JeAAAAAAAAAPAnKqJAbmh0zMkuUlbeAKwNvTMAIAAA"
	compressed, err := base64.StdEncoding.DecodeString(fixture)
	if err != nil {
		t.Fatal(err)
	}
	reader, err := gzip.NewReader(bytes.NewReader(compressed))
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()
	data, err := io.ReadAll(reader)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, data, 0o600); err != nil {
		t.Fatal(err)
	}
}

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func Example() {
	path := filepath.Join(os.TempDir(), "zova-go-example.zova")
	_ = os.Remove(path)
	db, err := Create(path)
	if err != nil {
		panic(err)
	}
	defer db.Close()
	defer os.Remove(path)

	if err := db.Exec("create table notes(id integer primary key, body text not null)"); err != nil {
		panic(err)
	}
	insert, err := db.Prepare("insert into notes(body) values (?1)")
	if err != nil {
		panic(err)
	}
	defer insert.Close()
	if err := insert.BindText(1, "hello from Go"); err != nil {
		panic(err)
	}
	step, err := insert.Step()
	if err != nil {
		panic(err)
	}
	fmt.Println(step == StepDone)
	// Output: true
}
