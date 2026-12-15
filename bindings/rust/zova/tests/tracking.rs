use std::path::PathBuf;
use zova::{
    Database, SharedDatabase, Status, TrackingBudgets, TrackingConsumerOptions, TrackingExpiry,
    TrackingReadOptions, TrackingRow, TrackingValue,
};

fn temp_path(name: &str) -> PathBuf {
    let mut path = std::env::temp_dir();
    path.push(format!(
        "zova-rust-tracking-{}-{}-{name}.zova",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    path
}

const BUDGETS: TrackingBudgets = TrackingBudgets {
    keys: 1000,
    bytes: 1 << 20,
    retained_multiplier: 0,
    reclaimable_multiplier: 0,
};

fn status_of<T: std::fmt::Debug>(result: zova::Result<T>) -> Option<Status> {
    result.unwrap_err().status()
}

#[test]
fn tracking_statuses_have_their_stable_values_and_names() {
    for (status, code, name) in [
        (
            Status::TrackingBackpressure,
            113,
            "ZOVA_TRACKING_BACKPRESSURE",
        ),
        (Status::TrackingExpired, 114, "ZOVA_TRACKING_EXPIRED"),
        (
            Status::TrackingIncarnationChanged,
            115,
            "ZOVA_TRACKING_INCARNATION_CHANGED",
        ),
        (Status::TrackingNotTracked, 116, "ZOVA_TRACKING_NOT_TRACKED"),
        (
            Status::TrackingAlreadyTracked,
            117,
            "ZOVA_TRACKING_ALREADY_TRACKED",
        ),
        (
            Status::TrackingConsumerNotFound,
            118,
            "ZOVA_TRACKING_CONSUMER_NOT_FOUND",
        ),
        (Status::TrackingOrphaned, 119, "ZOVA_TRACKING_ORPHANED"),
    ] {
        assert_eq!(status.raw(), code);
        assert_eq!(Status::from_raw(code), status);
        assert_eq!(status.name(), name);
    }
}

#[test]
fn pages_carry_rows_and_deletions_and_acknowledgements_move_the_consumer() {
    let mut db = Database::create_memory().unwrap();
    db.exec(
        "create table t(id integer primary key, v text); create table u(id integer primary key)",
    )
    .unwrap();
    db.track_table("t", BUDGETS).unwrap();
    assert_eq!(
        status_of(db.track_table("t", BUDGETS)),
        Some(Status::TrackingAlreadyTracked)
    );
    assert_eq!(
        status_of(db.untrack_table("u")),
        Some(Status::TrackingNotTracked)
    );
    assert!(db.tracking_status("t", false).unwrap().consumers.is_empty());
    assert_eq!(
        db.register_tracking_consumer("t", "c", TrackingConsumerOptions::default())
            .unwrap(),
        0
    );
    db.exec("insert into t values (1, 'one'), (2, 'two')")
        .unwrap();
    db.exec("delete from t where id = 2").unwrap();

    let page = db
        .read_tracking_page("t", "c", None, TrackingReadOptions::default())
        .unwrap();
    assert_eq!(page.columns, ["id", "v"]);
    assert_eq!(page.entries.len(), 2);
    assert_eq!(page.entries[0].revision, 1);
    assert_eq!(page.entries[0].key, [TrackingValue::Integer(1)]);
    assert_eq!(
        page.entries[0].row,
        TrackingRow::Present(vec![
            TrackingValue::Integer(1),
            TrackingValue::Text("one".into())
        ])
    );
    assert_eq!(page.entries[1].row, TrackingRow::Deleted);
    assert!(page.reached_head);
    assert_eq!((page.ack_revision, page.head), (2, 2));

    let next = db
        .read_tracking_page("t", "c", Some(&page.cursor), TrackingReadOptions::default())
        .unwrap();
    assert!(next.entries.is_empty());
    assert_eq!(
        status_of(db.acknowledge_tracking("t", "c", 3)),
        Some(Status::InvalidArgument)
    );
    db.acknowledge_tracking("t", "c", page.ack_revision)
        .unwrap();

    // A safe boundary: a page of one revision's keys is cut before it.
    db.exec("insert into t values (10, 'a'), (11, 'b'), (12, 'c')")
        .unwrap();
    let cut = db
        .read_tracking_page(
            "t",
            "c",
            None,
            TrackingReadOptions {
                limit: 2,
                keys_only: true,
            },
        )
        .unwrap();
    assert_eq!(cut.entries.len(), 2);
    assert_eq!(cut.entries[0].row, TrackingRow::NotRead);
    assert!(!cut.reached_head);
    assert_eq!(cut.ack_revision, 2);

    let status = db.tracking_status("t", true).unwrap();
    assert_eq!(status.table.as_deref(), Some("t"));
    assert_eq!(status.head, 3);
    assert_eq!(status.budgets.keys, 1000);
    assert!(status.physical_pages.unwrap() > 0);
    assert_eq!(status.consumers.len(), 1);
    assert_eq!(status.consumers[0].revision, 2);
    assert_eq!(db.tracking_status("t", false).unwrap().physical_pages, None);
}

#[test]
fn stale_cursors_expiry_and_orphans_have_their_own_statuses() {
    let mut db = Database::create_memory().unwrap();
    db.exec("create table t(id integer primary key, v)")
        .unwrap();
    db.track_table("t", BUDGETS).unwrap();
    db.register_tracking_consumer("t", "c", TrackingConsumerOptions::default())
        .unwrap();
    db.exec("insert into t values (1, 0)").unwrap();
    let page = db
        .read_tracking_page("t", "c", None, TrackingReadOptions::default())
        .unwrap();
    // Registering again invalidates the consumer's cursors; so does a reset.
    db.register_tracking_consumer("t", "c", TrackingConsumerOptions::default())
        .unwrap();
    assert_eq!(
        status_of(db.read_tracking_page(
            "t",
            "c",
            Some(&page.cursor),
            TrackingReadOptions::default()
        )),
        Some(Status::TrackingIncarnationChanged)
    );
    db.reset_tracking("t").unwrap();
    assert_eq!(
        status_of(db.read_tracking_page("t", "c", None, TrackingReadOptions::default())),
        Some(Status::TrackingIncarnationChanged)
    );

    db.register_tracking_consumer(
        "t",
        "c",
        TrackingConsumerOptions {
            lag_limit: 1,
            lease_ms: 0,
        },
    )
    .unwrap();
    db.exec("insert into t values (2, 0)").unwrap();
    db.exec("insert into t values (3, 0)").unwrap();
    while db.maintain_tracking("t").unwrap() {}
    assert_eq!(
        db.tracking_consumer_expiry("t", "c").unwrap(),
        Some(TrackingExpiry::LagLimit)
    );
    assert_eq!(
        status_of(db.read_tracking_page("t", "c", None, TrackingReadOptions::default())),
        Some(Status::TrackingExpired)
    );
    db.unregister_tracking_consumer("t", "c").unwrap();
    assert_eq!(
        status_of(db.unregister_tracking_consumer("t", "c")),
        Some(Status::TrackingConsumerNotFound)
    );

    db.register_tracking_consumer("t", "d", TrackingConsumerOptions::default())
        .unwrap();
    db.exec("drop table t").unwrap();
    assert_eq!(
        status_of(db.read_tracking_page("t", "d", None, TrackingReadOptions::default())),
        Some(Status::TrackingOrphaned)
    );
    assert_eq!(db.tracking_status("t", false).unwrap().table, None);
    db.untrack_table("t").unwrap();
}

#[test]
fn a_handle_open_before_tracking_records_its_writes() {
    let path = temp_path("adopt");
    let mut first = Database::create(&path).unwrap();
    first
        .exec("create table t(id integer primary key, v)")
        .unwrap();
    let mut second = Database::open(&path).unwrap();
    second.exec("insert into t values (1, 0)").unwrap();

    first.track_table("t", BUDGETS).unwrap();
    first
        .register_tracking_consumer("t", "c", TrackingConsumerOptions::default())
        .unwrap();
    second.exec("insert into t values (2, 0)").unwrap();

    let page = first
        .read_tracking_page("t", "c", None, TrackingReadOptions::default())
        .unwrap();
    assert_eq!(page.entries.len(), 1);
    assert_eq!(page.entries[0].key, [TrackingValue::Integer(2)]);
    drop(second);
    drop(first);
    let _ = std::fs::remove_file(&path);
}

#[test]
fn a_shared_handle_tracks_and_reads() {
    let path = temp_path("shared");
    let db = SharedDatabase::create(&path).unwrap();
    db.exec("create table t(k text primary key, v) without rowid")
        .unwrap();
    db.track_table("t", BUDGETS).unwrap();
    db.set_tracking_budgets(
        "t",
        TrackingBudgets {
            keys: 10,
            ..BUDGETS
        },
    )
    .unwrap();
    db.register_tracking_consumer("t", "c", TrackingConsumerOptions::default())
        .unwrap();
    db.exec("insert into t values ('a', 1)").unwrap();
    let page = db
        .read_tracking_page("t", "c", None, TrackingReadOptions::default())
        .unwrap();
    assert_eq!(page.entries[0].key, [TrackingValue::Text("a".into())]);
    db.acknowledge_tracking("t", "c", page.ack_revision)
        .unwrap();
    assert!(!db.maintain_tracking("t").unwrap());
    assert_eq!(db.tracking_consumer_expiry("t", "c").unwrap(), None);
    assert_eq!(db.tracking_status("t", false).unwrap().budgets.keys, 10);
    db.unregister_tracking_consumer("t", "c").unwrap();
    db.reset_tracking("t").unwrap();
    db.untrack_table("t").unwrap();
    drop(db);
    let _ = std::fs::remove_file(&path);
}
