use std::path::PathBuf;
use zova::{
    Database, IndexBuildOptions, IndexBuildPhase, IndexBuildState, IndexViolationAt,
    SharedDatabase, Status, Step,
};

fn temp_path(name: &str) -> PathBuf {
    let mut path = std::env::temp_dir();
    path.push(format!(
        "zova-rust-index-build-{}-{}-{name}.zova",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    path
}

fn status_of<T: std::fmt::Debug>(result: zova::Result<T>) -> Option<Status> {
    result.unwrap_err().status()
}

fn fill(db: &mut Database, rows: u32, distinct: u32) {
    db.exec(&format!(
        "create table t(id integer primary key, v integer); \
         with recursive s(i) as (select 1 union all select i + 1 from s where i < {rows}) \
         insert into t select i, i % {distinct} from s"
    ))
    .unwrap();
}

#[test]
fn index_build_statuses_have_their_stable_values_and_names() {
    for (status, code, name) in [
        (Status::IndexChanged, 120, "ZOVA_INDEX_CHANGED"),
        (Status::IndexBuildExpired, 121, "ZOVA_INDEX_BUILD_EXPIRED"),
        (Status::IndexExists, 122, "ZOVA_INDEX_EXISTS"),
    ] {
        assert_eq!(status.raw(), code);
        assert_eq!(Status::from_raw(code), status);
        assert_eq!(status.name(), name);
    }
}

#[test]
fn a_build_steps_reports_progress_and_resumes_after_drop() {
    let path = temp_path("resume");
    let mut db = Database::create(&path).unwrap();
    fill(&mut db, 10_000, 97);

    let mut build = db
        .start_index_build("create index ix on t(v)", IndexBuildOptions::default())
        .unwrap()
        .unwrap();
    assert!(!build.step().unwrap());
    let progress = build.progress().unwrap();
    assert_eq!(progress.phase, IndexBuildPhase::Building);
    assert_eq!(progress.run_total, 10_000);
    assert!(progress.run_done > 0 && progress.run_done < 10_000);
    assert_eq!(build.violation().unwrap(), None);

    // Dropping the handle never cancels: the build stays, incomplete.
    drop(build);
    let status = db.index_build_status("ix").unwrap().unwrap();
    assert_eq!(status.table, "t");
    assert_eq!(status.state, IndexBuildState::Incomplete);
    assert!(!status.unique);
    assert_eq!(status.batches, 1);
    assert!(status.index_sql.unwrap().contains(" WHERE "));
    assert_eq!(db.index_build_status("nothing").unwrap(), None);
    assert_eq!(
        status_of(db.start_index_build("create index ix on t(id)", IndexBuildOptions::default())),
        Some(Status::IndexExists)
    );
    assert!(db
        .start_index_build(
            "create index if not exists ix on t(id)",
            IndexBuildOptions::default()
        )
        .unwrap()
        .is_none());

    // Another handle sees the durable status; this one resumes.
    let mut reader = Database::open(&path).unwrap();
    assert_eq!(reader.index_builds().unwrap().len(), 1);
    let mut build = db
        .resume_index_build("ix", IndexBuildOptions::default())
        .unwrap();
    build.run().unwrap();
    assert_eq!(build.progress().unwrap().phase, IndexBuildPhase::Done);
    drop(build);
    assert!(db.index_builds().unwrap().is_empty());
    assert!(reader.index_builds().unwrap().is_empty());
    drop(reader);
    drop(db);
    let _ = std::fs::remove_file(&path);
}

#[test]
fn refused_and_invalid_builds_leave_nothing() {
    let mut db = Database::create_memory().unwrap();
    fill(&mut db, 100, 50);
    for (sql, options) in [
        (
            "create index tx on missing(v)",
            IndexBuildOptions::default(),
        ),
        ("select 1", IndexBuildOptions::default()),
        (
            "create index ix on t(v)",
            IndexBuildOptions {
                max_duty_percent: 101,
                ..IndexBuildOptions::default()
            },
        ),
    ] {
        assert_eq!(
            status_of(db.start_index_build(sql, options)),
            Some(Status::InvalidArgument),
            "{sql}"
        );
    }
    assert_eq!(
        status_of(db.resume_index_build("ix", IndexBuildOptions::default())),
        Some(Status::InvalidArgument)
    );

    // A unique build refused at its start names the key.
    let mut violation = None;
    let err = db
        .start_index_build_reporting(
            "create unique index ux on t(v)",
            IndexBuildOptions::default(),
            &mut violation,
        )
        .unwrap_err();
    assert_eq!(err.status(), Some(Status::Constraint));
    assert!(err.to_string().contains("unique index build was refused"));
    let violation = violation.unwrap();
    assert_eq!(violation.at, IndexViolationAt::Early);
    assert_eq!(violation.key, ["0"]);
    assert!(db.index_builds().unwrap().is_empty());
}

#[test]
fn a_late_duplicate_is_readable_after_the_refusal() {
    let mut db = Database::create_memory().unwrap();
    fill(&mut db, 10_000, 10_000);
    let mut build = db
        .start_index_build(
            "create unique index ux on t(v)",
            IndexBuildOptions::default(),
        )
        .unwrap()
        .unwrap();
    assert!(!build.step().unwrap());
    db.exec("update t set v = 5 where id = 1").unwrap();
    let err = loop {
        match build.step() {
            Ok(false) => continue,
            Ok(true) => panic!("the duplicate was not found"),
            Err(err) => break err,
        }
    };
    assert_eq!(err.status(), Some(Status::Constraint));
    let violation = build.violation().unwrap().unwrap();
    assert!(matches!(
        violation.at,
        IndexViolationAt::Scan | IndexViolationAt::Late
    ));
    assert_eq!(violation.key, ["5"]);
    drop(build);
    assert!(db.index_builds().unwrap().is_empty());
}

#[test]
fn cancel_and_index_changed() {
    let mut db = Database::create_memory().unwrap();
    fill(&mut db, 10_000, 97);
    let mut build = db
        .start_index_build("create index iy on t(v)", IndexBuildOptions::default())
        .unwrap()
        .unwrap();
    build.step().unwrap();
    build.cancel().unwrap();
    build.run().unwrap();
    assert!(build.progress().unwrap().cancel_entries > 0);
    drop(build);
    assert!(db.index_builds().unwrap().is_empty());

    let mut build = db
        .start_index_build("create index iy on t(v)", IndexBuildOptions::default())
        .unwrap()
        .unwrap();
    build.step().unwrap();
    db.exec("drop index iy").unwrap();
    assert_eq!(status_of(build.step()), Some(Status::IndexChanged));
    drop(build);
    let status = db.index_build_status("iy").unwrap().unwrap();
    assert_eq!(status.state, IndexBuildState::IndexMissing);
    assert_eq!(status.index_sql, None);
    db.cancel_index_build("iy", IndexBuildOptions::default())
        .unwrap()
        .run()
        .unwrap();
    assert!(db.index_builds().unwrap().is_empty());
}

#[test]
fn a_shared_build_steps_on_another_thread() {
    let path = temp_path("shared");
    {
        let mut db = Database::create(&path).unwrap();
        fill(&mut db, 10_000, 97);
    }
    let db = SharedDatabase::open(&path).unwrap();
    let mut build = db
        .start_index_build("create index ix on t(v)", IndexBuildOptions::default())
        .unwrap()
        .unwrap();
    let writer = db.clone();
    let worker = std::thread::spawn(move || {
        build.run().unwrap();
        build.progress().unwrap()
    });
    for i in 0..20 {
        writer
            .exec(&format!("insert into t values ({}, {i})", 20_000 + i))
            .unwrap();
    }
    assert_eq!(worker.join().unwrap().phase, IndexBuildPhase::Done);
    assert!(db.index_builds().unwrap().is_empty());
    let mut query = db
        .prepare("select count(*) from t indexed by ix where v >= 0")
        .unwrap();
    assert_eq!(query.step().unwrap(), Step::Row);
    assert_eq!(query.column_i64(0).unwrap(), 10_020);
    drop(query);
    drop(db);
    drop(writer);
    let _ = std::fs::remove_file(&path);
}

#[test]
fn a_call_on_a_running_builds_database_runs_before_the_next_step() {
    let path = temp_path("fair");
    {
        let mut db = Database::create(&path).unwrap();
        fill(&mut db, 100_000, 997);
    }
    let db = SharedDatabase::open(&path).unwrap();
    let mut build = db
        .start_index_build(
            "create index ix on t(v)",
            IndexBuildOptions {
                batch_budget_us: 1000,
                ..IndexBuildOptions::default()
            },
        )
        .unwrap()
        .unwrap();
    let worker = std::thread::spawn(move || build.run());
    // `None` once the build is done: a starved call returns only then.
    let batches = || {
        db.index_build_status("ix")
            .unwrap()
            .expect("the call waited for the whole build")
            .batches
    };
    let start = batches();
    while batches() < start + 3 {
        std::thread::yield_now();
    }
    // Each call waits for the step in progress, and one more if that step
    // ended before the call began to wait. The smallest of several waits
    // leaves out those in which this thread did not run.
    let mut fewest = i64::MAX;
    for _ in 0..5 {
        let before = batches();
        db.exec("select 1").unwrap();
        fewest = fewest.min(batches() - before);
    }
    assert!(fewest <= 4, "{fewest} batches during two calls");
    db.exec("drop index ix").unwrap();
    assert_eq!(
        status_of(worker.join().unwrap()),
        Some(Status::IndexChanged)
    );
    drop(db);
    let _ = std::fs::remove_file(&path);
}
