use std::sync::{Arc, Barrier};
use std::thread;
use std::time::{Duration, Instant};
use zova::{
    Database, JournalMode, ObjectCompression, Pool, PoolOptions, SqlFunctionFlags,
    SqlFunctionResult, SqlValue, Status, Step,
};

fn temp_path(name: &str) -> String {
    let mut path = std::env::temp_dir();
    path.push(format!(
        "zova-rust-pool-{}-{}-{name}.zova",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    let _ = std::fs::remove_file(&path);
    path.to_str().unwrap().to_owned()
}

/// A WAL database with one `records` row.
fn wal_database(name: &str) -> String {
    let path = temp_path(name);
    let mut db = Database::create(&path).unwrap();
    db.set_journal_mode(JournalMode::Wal).unwrap();
    db.exec("create table records(id integer primary key, body text not null)")
        .unwrap();
    db.exec("insert into records(body) values ('seed')")
        .unwrap();
    path
}

fn count(db: &mut Database) -> i64 {
    let mut statement = db.prepare("select count(*) from records").unwrap();
    assert_eq!(statement.step().unwrap(), Step::Row);
    statement.column_i64(0).unwrap()
}

fn assert_send_sync<T: Send + Sync>() {}

#[test]
fn pool_is_send_sync_and_readers_run_in_parallel_with_an_open_write() {
    assert_send_sync::<Pool>();
    let path = wal_database("parallel");
    let pool = Pool::open(
        &path,
        PoolOptions {
            reader_count: 3,
            ..PoolOptions::default()
        },
    )
    .unwrap();
    assert_eq!(pool.reader_count(), 3);

    let mut writer = pool.writer(Some(Duration::ZERO)).unwrap();
    writer.begin().unwrap();
    writer
        .exec("insert into records(body) values ('uncommitted')")
        .unwrap();

    // Three threads hold the three readers at once, and each sees the last
    // committed state while the write transaction stays open.
    let barrier = Arc::new(Barrier::new(3));
    let workers: Vec<_> = (0..3)
        .map(|_| {
            let pool = pool.clone();
            let barrier = Arc::clone(&barrier);
            thread::spawn(move || {
                let mut reader = pool.reader(Some(Duration::from_secs(5))).unwrap();
                barrier.wait();
                let seen = count(&mut reader);
                barrier.wait();
                seen
            })
        })
        .collect();
    for worker in workers {
        assert_eq!(worker.join().unwrap(), 1);
    }

    writer.commit().unwrap();
    drop(writer);
    let mut reader = pool.reader(None).unwrap();
    assert_eq!(count(&mut reader), 2);
    let error = reader
        .exec("insert into records(body) values ('no')")
        .unwrap_err();
    assert_eq!(error.status(), Some(Status::ReadOnly));
    drop(reader);
    drop(pool);
    let _ = std::fs::remove_file(path);
}

#[test]
fn pool_checkout_times_out_and_waits_for_a_returned_handle() {
    let path = wal_database("timeout");
    let pool = Pool::open(
        &path,
        PoolOptions {
            reader_count: 1,
            ..PoolOptions::default()
        },
    )
    .unwrap();

    let held = pool.reader(Some(Duration::ZERO)).unwrap();
    let error = pool.reader(Some(Duration::ZERO)).unwrap_err();
    assert_eq!(error.status(), Some(Status::Busy));
    let start = Instant::now();
    let error = pool.reader(Some(Duration::from_millis(50))).unwrap_err();
    assert_eq!(error.status(), Some(Status::Busy));
    assert!(start.elapsed() >= Duration::from_millis(40));

    let writer = pool.writer(None).unwrap();
    assert_eq!(
        pool.writer(Some(Duration::from_millis(10)))
            .unwrap_err()
            .status(),
        Some(Status::Busy)
    );
    drop(writer);

    let waiter = {
        let pool = pool.clone();
        thread::spawn(move || {
            let reader = pool.reader(None).unwrap();
            drop(reader);
        })
    };
    thread::sleep(Duration::from_millis(30));
    assert!(!waiter.is_finished());
    drop(held);
    waiter.join().unwrap();
    drop(pool);
    let _ = std::fs::remove_file(path);
}

#[test]
fn pool_handle_returns_after_its_children_and_rolls_back_open_work() {
    let path = wal_database("children");
    let pool = Pool::open(
        &path,
        PoolOptions {
            reader_count: 1,
            ..PoolOptions::default()
        },
    )
    .unwrap();

    // An owned statement keeps the writer checked out after the guard drops.
    let mut writer = pool.writer(None).unwrap();
    writer.begin().unwrap();
    writer
        .exec("insert into records(body) values ('abandoned')")
        .unwrap();
    let statement = writer
        .prepare_owned("select count(*) from records")
        .unwrap();
    drop(writer);
    assert_eq!(
        pool.writer(Some(Duration::ZERO)).unwrap_err().status(),
        Some(Status::Busy)
    );
    drop(statement);

    // Back in the pool; the abandoned transaction was rolled back.
    let mut writer = pool.writer(Some(Duration::ZERO)).unwrap();
    assert_eq!(count(&mut writer), 1);
    drop(writer);

    // The pool stays open while a handle is out, even after the last clone.
    let mut reader = pool.reader(None).unwrap();
    drop(pool);
    assert_eq!(count(&mut reader), 1);
    drop(reader);
    let _ = std::fs::remove_file(path);
}

#[test]
fn pool_functions_and_compression_apply_to_every_handle() {
    let path = wal_database("functions");
    let pool = Pool::open(
        &path,
        PoolOptions {
            reader_count: 2,
            busy_timeout_ms: 250,
            ..PoolOptions::default()
        },
    )
    .unwrap();

    pool.register_function(
        "pool_double",
        1,
        SqlFunctionFlags {
            deterministic: true,
            ..SqlFunctionFlags::default()
        },
        |args| match args {
            [SqlValue::Integer(value)] => SqlFunctionResult::Integer(value * 2),
            _ => SqlFunctionResult::Error("pool_double needs an integer".to_owned()),
        },
    )
    .unwrap();
    let duplicate = pool
        .register_function("pool_double", 1, SqlFunctionFlags::default(), |_| {
            SqlFunctionResult::Null
        })
        .unwrap_err();
    assert_eq!(duplicate.status(), Some(Status::InvalidArgument));

    // Two readers call the function on two threads at once.
    let barrier = Arc::new(Barrier::new(2));
    let workers: Vec<_> = (0..2i64)
        .map(|index| {
            let pool = pool.clone();
            let barrier = Arc::clone(&barrier);
            thread::spawn(move || {
                let mut reader = pool.reader(None).unwrap();
                barrier.wait();
                let mut total = 0;
                for value in 0..200i64 {
                    let mut statement = reader.prepare("select pool_double(?1)").unwrap();
                    statement.bind_i64(1, value + index).unwrap();
                    assert_eq!(statement.step().unwrap(), Step::Row);
                    total += statement.column_i64(0).unwrap();
                }
                total
            })
        })
        .collect();
    let totals: Vec<i64> = workers.into_iter().map(|w| w.join().unwrap()).collect();
    assert_eq!(totals, vec![39800, 40200]);

    let reader = pool.reader(None).unwrap();
    assert_eq!(
        pool.set_object_compression(ObjectCompression::Lz4)
            .unwrap_err()
            .status(),
        Some(Status::Misuse)
    );
    drop(reader);
    pool.set_object_compression(ObjectCompression::Lz4).unwrap();
    let mut writer = pool.writer(None).unwrap();
    let id = writer.put_object(&[7u8; 4096]).unwrap();
    assert_eq!(writer.get_object(id).unwrap(), vec![7u8; 4096]);
    drop(writer);
    drop(pool);
    let _ = std::fs::remove_file(path);
}

#[test]
fn pool_refuses_in_memory_databases_and_too_many_readers() {
    let error = Pool::open(":memory:", PoolOptions::default()).unwrap_err();
    assert_eq!(error.status(), Some(Status::InvalidArgument));
    let path = wal_database("refused");
    let error = Pool::open(
        &path,
        PoolOptions {
            reader_count: 65,
            ..PoolOptions::default()
        },
    )
    .unwrap_err();
    assert_eq!(error.status(), Some(Status::InvalidArgument));
    let pool = Pool::open(&path, PoolOptions::default()).unwrap();
    assert_eq!(pool.reader_count(), 4);
    drop(pool);
    let _ = std::fs::remove_file(path);
}

#[test]
fn notifications_committed_on_the_writer_reach_pool_and_reader_subscriptions() {
    let path = wal_database("notify");
    let pool = Pool::open(
        &path,
        PoolOptions {
            reader_count: 1,
            ..Default::default()
        },
    )
    .unwrap();
    let mut pool_sub = pool.listen("records").unwrap();
    assert!(pool.listen("_zova_reserved").is_err());

    // A pool subscription can wait on another thread.
    let receiver = thread::spawn(move || {
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            if let Some(note) = pool_sub.try_receive().unwrap() {
                return note;
            }
            assert!(Instant::now() < deadline, "no notification arrived");
            thread::sleep(Duration::from_millis(1));
        }
    });

    let mut reader = pool.reader(None).unwrap();
    let mut reader_sub = reader.listen("records").unwrap();
    {
        let mut writer = pool.writer(None).unwrap();
        writer.begin().unwrap();
        writer
            .exec("insert into records(body) values ('announced')")
            .unwrap();
        writer.notify("records", "inserted").unwrap();
        assert_eq!(reader_sub.try_receive().unwrap(), None);
        writer.commit().unwrap();
    }
    let note = receiver.join().unwrap();
    assert_eq!(note.payload, "inserted");
    assert_eq!(reader_sub.try_receive().unwrap().unwrap(), note);
    drop(reader_sub);
    drop(reader);
}

#[test]
fn has_changed_sees_commits_from_other_handles() {
    let path = wal_database("changed");
    let pool = Pool::open(
        &path,
        PoolOptions {
            reader_count: 1,
            ..Default::default()
        },
    )
    .unwrap();
    let mut reader = pool.reader(None).unwrap();
    assert!(reader.has_changed().unwrap());
    assert!(!reader.has_changed().unwrap());
    pool.writer(None)
        .unwrap()
        .exec("insert into records(body) values ('changed')")
        .unwrap();
    assert!(reader.has_changed().unwrap());
    assert!(!reader.has_changed().unwrap());

    let shared = zova::SharedDatabase::open(&path).unwrap();
    assert!(shared.has_changed().unwrap());
    assert!(!shared.has_changed().unwrap());
}
