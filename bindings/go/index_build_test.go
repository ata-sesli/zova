package zova

import (
	"errors"
	"fmt"
	"reflect"
	"strings"
	"testing"
)

func fillIndexBuildTable(t *testing.T, db *DB, rows, distinct int) {
	t.Helper()
	must(t, db.Exec(fmt.Sprintf(
		"create table t(id integer primary key, v integer); "+
			"with recursive s(i) as (select 1 union all select i + 1 from s where i < %d) "+
			"insert into t select i, i %% %d from s", rows, distinct)))
}

func TestIndexBuildStatusesHaveTheirStableValuesAndNames(t *testing.T) {
	for _, entry := range []struct {
		status Status
		code   int
		name   string
	}{
		{StatusIndexChanged, 120, "ZOVA_INDEX_CHANGED"},
		{StatusIndexBuildExpired, 121, "ZOVA_INDEX_BUILD_EXPIRED"},
		{StatusIndexExists, 122, "ZOVA_INDEX_EXISTS"},
	} {
		if int(entry.status) != entry.code {
			t.Fatalf("%s: got %d, want %d", entry.name, entry.status, entry.code)
		}
		if got := StatusName(entry.status); got != entry.name {
			t.Fatalf("status %d name: got %q, want %q", entry.status, got, entry.name)
		}
	}
}

func TestIndexBuildStepsResumesAndCloseNeverCancels(t *testing.T) {
	path := tempZovaPath(t, "index-build")
	db, err := Create(path)
	must(t, err)
	defer db.Close()
	fillIndexBuildTable(t, db, 10000, 97)

	build, err := db.StartIndexBuild("create index ix on t(v)", IndexBuildOptions{})
	must(t, err)
	done, err := build.Step()
	must(t, err)
	if done {
		t.Fatal("one step built the whole index")
	}
	progress, err := build.Progress()
	must(t, err)
	if progress.Phase != IndexBuildBuilding || progress.RunTotal != 10000 || progress.RunDone == 0 || progress.RunDone >= 10000 {
		t.Fatalf("progress %#v", progress)
	}
	must(t, build.Close())
	wantStatus(t, build.Close(), StatusMisuse, "close twice")
	_, err = build.Step()
	wantStatus(t, err, StatusMisuse, "step after close")

	status, found, err := db.IndexBuildStatus("ix")
	must(t, err)
	if !found || status.State != IndexBuildIncomplete || status.Table != "t" || status.Unique || status.Batches != 1 ||
		!status.HasIndex || !strings.Contains(status.IndexSQL, " WHERE ") {
		t.Fatalf("status %#v found=%v", status, found)
	}
	if _, found, err := db.IndexBuildStatus("nothing"); err != nil || found {
		t.Fatalf("missing build: found=%v err=%v", found, err)
	}
	_, err = db.StartIndexBuild("create index ix on t(id)", IndexBuildOptions{})
	wantStatus(t, err, StatusIndexExists, "name in use")
	none, err := db.StartIndexBuild("create index if not exists ix on t(id)", IndexBuildOptions{})
	must(t, err)
	if none != nil {
		t.Fatal("IF NOT EXISTS returned a build")
	}

	// Another handle reads the durable status; a live build at Close is
	// released, never cancelled.
	reader, err := Open(path)
	must(t, err)
	defer reader.Close()
	builds, err := reader.IndexBuilds()
	must(t, err)
	if len(builds) != 1 {
		t.Fatalf("builds %#v", builds)
	}
	build, err = db.ResumeIndexBuild("ix", IndexBuildOptions{})
	must(t, err)
	must(t, build.Run())
	progress, err = build.Progress()
	must(t, err)
	if progress.Phase != IndexBuildDone {
		t.Fatalf("phase %d", progress.Phase)
	}
	builds, err = reader.IndexBuilds()
	must(t, err)
	if len(builds) != 0 {
		t.Fatalf("builds after done %#v", builds)
	}

	other, err := db.StartIndexBuild("create index iy on t(v)", IndexBuildOptions{})
	must(t, err)
	_, err = other.Step()
	must(t, err)
	must(t, db.Close())
	_, err = other.Step()
	wantStatus(t, err, StatusMisuse, "step after the database closed")
	if _, found, err := reader.IndexBuildStatus("iy"); err != nil || !found {
		t.Fatalf("closing the database cancelled the build: found=%v err=%v", found, err)
	}
}

func TestIndexBuildRefusalsNameTheKey(t *testing.T) {
	db, err := CreateMemory()
	must(t, err)
	defer db.Close()
	fillIndexBuildTable(t, db, 100, 50)
	_, err = db.StartIndexBuild("create index ix on t(v)", IndexBuildOptions{MaxDutyPercent: 101})
	wantStatus(t, err, StatusInvalidArgument, "duty over 100")
	_, err = db.ResumeIndexBuild("ix", IndexBuildOptions{})
	wantStatus(t, err, StatusInvalidArgument, "resume without a build")

	_, err = db.StartIndexBuild("create unique index ux on t(v)", IndexBuildOptions{})
	wantStatus(t, err, StatusConstraint, "early duplicate")
	var refused *IndexBuildRefusedError
	if !errors.As(err, &refused) {
		t.Fatalf("not an IndexBuildRefusedError: %T", err)
	}
	if !reflect.DeepEqual(refused.Violation, IndexBuildViolation{At: IndexViolationEarly, Key: []string{"0"}}) {
		t.Fatalf("violation %#v", refused.Violation)
	}
	if builds, err := db.IndexBuilds(); err != nil || len(builds) != 0 {
		t.Fatalf("refusal left %#v (%v)", builds, err)
	}
}

func TestIndexBuildLateDuplicateCancelAndIndexChanged(t *testing.T) {
	db, err := CreateMemory()
	must(t, err)
	defer db.Close()
	fillIndexBuildTable(t, db, 10000, 10000)
	build, err := db.StartIndexBuild("create unique index ux on t(v)", IndexBuildOptions{})
	must(t, err)
	_, err = build.Step()
	must(t, err)
	must(t, db.Exec("update t set v = 5 where id = 1"))
	for err == nil {
		var done bool
		done, err = build.Step()
		if done {
			t.Fatal("the duplicate was not found")
		}
	}
	wantStatus(t, err, StatusConstraint, "late duplicate")
	violation, err := build.Violation()
	must(t, err)
	if (violation.At != IndexViolationScan && violation.At != IndexViolationLate) || !reflect.DeepEqual(violation.Key, []string{"5"}) {
		t.Fatalf("violation %#v", violation)
	}
	must(t, build.Close())

	build, err = db.StartIndexBuild("create index iy on t(v)", IndexBuildOptions{})
	must(t, err)
	_, err = build.Step()
	must(t, err)
	must(t, build.Cancel())
	must(t, build.Run())
	progress, err := build.Progress()
	must(t, err)
	if progress.CancelEntries == 0 {
		t.Fatalf("progress %#v", progress)
	}
	must(t, build.Close())

	build, err = db.StartIndexBuild("create index iy on t(v)", IndexBuildOptions{})
	must(t, err)
	_, err = build.Step()
	must(t, err)
	must(t, db.Exec("drop index iy"))
	_, err = build.Step()
	wantStatus(t, err, StatusIndexChanged, "dropped index")
	must(t, build.Close())
	status, found, err := db.IndexBuildStatus("iy")
	must(t, err)
	if !found || status.State != IndexBuildIndexMissing || status.HasIndex {
		t.Fatalf("status %#v", status)
	}
	build, err = db.CancelIndexBuild("iy", IndexBuildOptions{})
	must(t, err)
	must(t, build.Run())
	must(t, build.Close())
	if builds, err := db.IndexBuilds(); err != nil || len(builds) != 0 {
		t.Fatalf("builds %#v (%v)", builds, err)
	}
}

func TestACallOnARunningBuildsDatabaseRunsBeforeTheBuildEnds(t *testing.T) {
	db, err := CreateMemory()
	must(t, err)
	defer db.Close()
	fillIndexBuildTable(t, db, 100_000, 997)
	build, err := db.StartIndexBuild("create index ix on t(v)", IndexBuildOptions{BatchBudgetUs: 1000})
	must(t, err)
	result := make(chan error, 1)
	go func() { result <- build.Run() }()
	for i := 0; i < 5; i++ {
		must(t, db.Exec("select 1"))
		progress, err := build.Progress()
		must(t, err)
		if progress.Phase != IndexBuildBuilding {
			t.Fatalf("call %d waited for the whole build", i)
		}
	}
	must(t, db.Exec("drop index ix"))
	wantStatus(t, <-result, StatusIndexChanged, "dropped index")
	must(t, build.Close())
}
