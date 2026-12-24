//! Several writers on a CWAL set (#315): a caller's `begin` is optimistic and
//! fails with `Conflict` when another writer got there first, `begin_immediate`
//! reserves every member, Zova calls on disjoint members commit at once, and a
//! set takes at most 64 read-write handles, pooled or not.

use std::path::PathBuf;
use std::thread;
use std::time::{Duration, Instant};
use zova::{
    create_store, CommitProtocol, CreateOptions, Database, OpenOptions, Pool, PoolOptions,
    SharedDatabase, Status, Step, StoreRole, VectorCollectionOptions, VectorElementType,
    VectorMetric, VectorValues,
};

fn temp_dir(name: &str) -> PathBuf {
    let mut path = std::env::temp_dir();
    path.push(format!(
        "zova-rust-writers-{}-{}-{name}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir_all(&path).unwrap();
    path
}

/// A CWAL set of a main file with table `t` and a vector store with
/// collection `v`, or `None` on a library without CWAL.
fn cwal_set(name: &str) -> Option<PathBuf> {
    let dir = temp_dir(name);
    let main = dir.join("main.zova");
    let vectors = dir.join("vectors.zova");
    create_store(StoreRole::Vector, &vectors).unwrap();
    let mut db = Database::create_with_options(
        &main,
        CreateOptions {
            commit_protocol: CommitProtocol::PlainWal,
            ..CreateOptions::default()
        },
    )
    .unwrap();
    db.bind_store(StoreRole::Vector, &vectors).unwrap();
    db.exec("create table t(x)").unwrap();
    db.create_vector_collection(
        "v",
        VectorCollectionOptions {
            dimensions: 2,
            metric: VectorMetric::L2,
            element_type: VectorElementType::F32,
        },
    )
    .unwrap();
    match db.set_commit_protocol(CommitProtocol::Cwal) {
        Ok(()) => Some(main),
        Err(err) if err.status() == Some(Status::UnsupportedZovaVersion) => {
            assert_ne!(
                std::env::var("ZOVA_REQUIRE_CWAL").as_deref(),
                Ok("1"),
                "ZOVA_REQUIRE_CWAL=1, but the native library was built without CWAL"
            );
            None
        }
        Err(err) => panic!("switch to CWAL: {err}"),
    }
}

fn open(path: &PathBuf, busy_timeout_ms: u32) -> Database {
    Database::open_with_options(
        path,
        OpenOptions {
            busy_timeout_ms,
            ..OpenOptions::default()
        },
    )
    .unwrap()
}

fn status<T: std::fmt::Debug>(result: zova::Result<T>) -> Option<Status> {
    result.unwrap_err().status()
}

fn count(db: &mut Database, sql: &str) -> i64 {
    let mut statement = db.prepare(sql).unwrap();
    assert_eq!(statement.step().unwrap(), Step::Row);
    statement.column_i64(0).unwrap()
}

fn put_vector(db: &mut Database, id: &str) -> zova::Result<()> {
    db.put_vector("v", id, VectorValues::F32(&[1.0, 2.0]))
}

#[test]
fn writers_on_disjoint_members_commit_while_another_holds_a_member() {
    let Some(path) = cwal_set("disjoint") else {
        return;
    };
    let mut a = open(&path, 50);
    let mut b = open(&path, 50);
    a.begin().unwrap();
    a.exec("insert into t values (1)").unwrap();
    // `a` holds the main member; `b` commits on the vector store meanwhile.
    for i in 0..5 {
        put_vector(&mut b, &format!("held-{i}")).unwrap();
    }
    a.rollback().unwrap();

    let threads: Vec<_> = [false, true]
        .into_iter()
        .map(|vectors| {
            let path = path.clone();
            thread::spawn(move || {
                let mut db = open(&path, 50);
                for i in 0..50 {
                    if vectors {
                        put_vector(&mut db, &i.to_string()).unwrap();
                    } else {
                        db.kv_put(b"ns", i.to_string().as_bytes(), b"v").unwrap();
                    }
                }
            })
        })
        .collect();
    for thread in threads {
        thread.join().unwrap();
    }
    assert_eq!(a.kv_count(b"ns").unwrap(), 50);
}

#[test]
fn a_forced_conflict_returns_conflict_until_the_rollback() {
    let Some(path) = cwal_set("conflict") else {
        return;
    };
    let mut a = open(&path, 0);
    let mut b = open(&path, 0);
    a.begin().unwrap();
    b.begin().unwrap();
    a.exec("insert into t values (1)").unwrap();
    a.commit().unwrap();
    assert_eq!(
        status(b.exec("insert into t values (2)")),
        Some(Status::Conflict)
    );
    assert_eq!(status(b.exec("select 1")), Some(Status::Conflict));
    assert_eq!(status(b.commit()), Some(Status::Conflict));
    b.rollback().unwrap();
    b.exec("insert into t values (2)").unwrap();
    assert_eq!(count(&mut b, "select count(*) from t"), 2);
}

#[test]
fn begin_immediate_makes_another_writer_wait_then_fail_with_busy() {
    let Some(path) = cwal_set("immediate") else {
        return;
    };
    let mut a = open(&path, 0);
    let mut b = open(&path, 50);
    a.begin_immediate().unwrap();
    let start = Instant::now();
    assert_eq!(status(b.begin_immediate()), Some(Status::Busy));
    assert!(start.elapsed() >= Duration::from_millis(40));
    assert_eq!(status(put_vector(&mut b, "b")), Some(Status::Busy));
    a.exec("insert into t values (1)").unwrap();
    a.commit().unwrap();
    put_vector(&mut b, "b").unwrap();
}

#[test]
fn the_65th_read_write_handle_returns_busy() {
    let Some(path) = cwal_set("limit") else {
        return;
    };
    let writers: Vec<Database> = (0..64).map(|_| open(&path, 0)).collect();
    let err = Database::open_with_options(&path, OpenOptions::default()).unwrap_err();
    assert_eq!(err.status(), Some(Status::Busy));
    assert!(err.to_string().contains("64"), "{err}");
    let reader = Database::open_with_options(
        &path,
        OpenOptions {
            read_only: true,
            ..OpenOptions::default()
        },
    );
    assert!(reader.is_ok());
    drop(writers);
    open(&path, 0);
}

#[test]
fn pool_writers_begin_optimistically_and_write_disjoint_members_in_parallel() {
    let Some(path) = cwal_set("pool") else { return };
    let options = PoolOptions {
        reader_count: 1,
        writer_count: 2,
        busy_timeout_ms: 50,
        ..PoolOptions::default()
    };
    let pool = Pool::open(&path, options).unwrap();
    assert_eq!(pool.writer_count(), 2);
    {
        let mut w1 = pool.writer(Some(Duration::ZERO)).unwrap();
        let mut w2 = pool.writer(Some(Duration::ZERO)).unwrap();
        assert_eq!(
            pool.writer(Some(Duration::ZERO)).unwrap_err().status(),
            Some(Status::Busy)
        );
        w1.begin().unwrap();
        w2.begin().unwrap();
        w1.exec("insert into t values (1)").unwrap();
        w1.commit().unwrap();
        assert_eq!(
            status(w2.exec("insert into t values (2)")),
            Some(Status::Conflict)
        );
        w2.rollback().unwrap();
    }

    let threads: Vec<_> = [false, true]
        .into_iter()
        .map(|vectors| {
            let pool = pool.clone();
            thread::spawn(move || {
                let mut db = pool.writer(Some(Duration::from_secs(5))).unwrap();
                for i in 0..50 {
                    if vectors {
                        put_vector(&mut db, &i.to_string()).unwrap();
                    } else {
                        db.kv_put(b"ns", i.to_string().as_bytes(), b"v").unwrap();
                    }
                }
            })
        })
        .collect();
    for thread in threads {
        thread.join().unwrap();
    }
    let mut reader = pool.reader(Some(Duration::ZERO)).unwrap();
    assert_eq!(reader.kv_count(b"ns").unwrap(), 50);
    assert_eq!(count(&mut reader, "select count(*) from t"), 1);
}

#[test]
fn a_plain_wal_pool_keeps_one_writer() {
    let dir = temp_dir("plain-pool");
    let path = dir.join("main.zova");
    drop(
        Database::create_with_options(
            &path,
            CreateOptions {
                commit_protocol: CommitProtocol::PlainWal,
                ..CreateOptions::default()
            },
        )
        .unwrap(),
    );
    for writer_count in [2, 65] {
        let err = Pool::open(
            &path,
            PoolOptions {
                writer_count,
                ..PoolOptions::default()
            },
        )
        .unwrap_err();
        assert_eq!(err.status(), Some(Status::InvalidArgument));
    }
    let pool = Pool::open(&path, PoolOptions::default()).unwrap();
    assert_eq!(pool.writer_count(), 1);
}

/// A write with rows left keeps its member and is saved at its end, and a
/// write beside an open query is saved at once (#657, #658).
#[test]
fn statements_that_overlap_on_a_shared_handle_lose_no_write() {
    let Some(path) = cwal_set("overlap") else {
        return;
    };
    let options = OpenOptions {
        busy_timeout_ms: 50,
        ..OpenOptions::default()
    };
    let a = SharedDatabase::open_with_options(&path, options).unwrap();
    let mut b = open(&path, 50);
    let shared_count = |sql: &str| {
        let mut statement = a.prepare(sql).unwrap();
        assert_eq!(statement.step().unwrap(), Step::Row);
        statement.column_i64(0).unwrap()
    };
    let mut write = a
        .prepare("insert into t values (1), (2) returning x")
        .unwrap();
    assert_eq!(write.step().unwrap(), Step::Row);
    assert_eq!(shared_count("select count(*) from t"), 2);
    assert_eq!(
        status(b.exec("insert into t values (9)")),
        Some(Status::Busy)
    );
    assert_eq!(write.step().unwrap(), Step::Row);
    assert_eq!(write.step().unwrap(), Step::Done);
    drop(write);
    b.exec("insert into t values (3)").unwrap();

    let mut query = a.prepare("select x from t").unwrap();
    assert_eq!(query.step().unwrap(), Step::Row);
    a.exec("insert into t values (4)").unwrap();
    assert_eq!(count(&mut b, "select count(*) from t"), 4);
    put_vector(&mut b, "beside").unwrap();
    drop(query);
    assert_eq!(count(&mut b, "select count(*) from t"), 4);
}

/// A statement refused as busy keeps its bindings and its error, runs again
/// from its start, and takes no later write with it (#688).
#[test]
fn a_refused_statement_runs_again_and_loses_no_write() {
    let Some(path) = cwal_set("refused") else {
        return;
    };
    let options = OpenOptions {
        busy_timeout_ms: 50,
        ..OpenOptions::default()
    };
    let a = SharedDatabase::open_with_options(&path, options).unwrap();
    let mut b = open(&path, 50);
    let mut refused = a
        .prepare("insert into t values (?), (?) returning x")
        .unwrap();
    refused.bind_i64(1, 7).unwrap();
    refused.bind_i64(2, 8).unwrap();
    b.exec("begin immediate").unwrap();
    let error = refused.step().unwrap_err();
    assert_eq!(error.status(), Some(Status::Busy));
    assert!(error.to_string().contains("database is locked"), "{error}");
    b.exec("commit").unwrap();
    a.exec("insert into t values (9)").unwrap();
    assert_eq!(count(&mut b, "select count(*) from t where x = 9"), 1);
    for want in [7, 8] {
        assert_eq!(refused.step().unwrap(), Step::Row);
        assert_eq!(refused.column_i64(0).unwrap(), want);
    }
    assert_eq!(refused.step().unwrap(), Step::Done);
    b.exec("begin immediate").unwrap();
    assert_eq!(status(refused.step()), Some(Status::Busy));
    b.exec("commit").unwrap();
    refused.reset().unwrap();
    drop(refused);
    assert_eq!(count(&mut b, "select count(*) from t"), 3);
}
