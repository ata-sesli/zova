use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};
use zova::{
    is_definitely_not_prepared, Database, OpenOptions, PreparableScope, PreparedDecision,
    PreparedMember, PreparedOutcome, PreparedToken, Producer, ProducerOptions, ReplicationOptions,
    SharedDatabase, Standby, StandbyPosition, Status, Step,
};

fn temp_path(name: &str) -> PathBuf {
    let mut path = std::env::temp_dir();
    path.push(format!(
        "zova-rust-prepared-{}-{}-{name}.zova",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    path
}

fn main_scope() -> PreparableScope {
    PreparableScope {
        reads: Vec::new(),
        writes: vec![PreparedMember::Main],
    }
}

fn count(db: &mut Database) -> i64 {
    let mut stmt = db.prepare("select count(*) from t").unwrap();
    stmt.step().unwrap();
    stmt.column_i64(0).unwrap()
}

#[test]
fn prepared_statuses_have_their_stable_values_and_names() {
    for (status, code, name) in [
        (Status::PreparedIdInUse, 110, "ZOVA_PREPARED_ID_IN_USE"),
        (
            Status::PreparedMemberChanged,
            111,
            "ZOVA_PREPARED_MEMBER_CHANGED",
        ),
    ] {
        assert_eq!(status.raw(), code);
        assert_eq!(Status::from_raw(code), status);
        assert_eq!(status.name(), name);
    }
}

#[test]
fn prepare_resolve_forget_and_the_busy_points() {
    let path = temp_path("round-trip");
    let mut db = Database::create(&path).unwrap();
    db.set_busy_timeout(5000).unwrap();
    db.exec("create table t(x)").unwrap();
    let xid = [0x51u8; 16];
    db.begin_preparable(&main_scope()).unwrap();
    db.exec("insert into t values (1)").unwrap();
    assert_eq!(
        db.prepare_transaction(&xid).unwrap(),
        PreparedToken::NotReplicated
    );
    assert_eq!(count(&mut db), 0);
    assert_eq!(
        db.prepared_outcome(&xid).unwrap(),
        PreparedOutcome::Prepared
    );
    let listed = db.prepared_transactions().unwrap();
    assert_eq!(listed.len(), 1);
    assert_eq!(listed[0].xid, xid);
    assert!(listed[0].installed);

    // A held member: Busy at once; the transaction stays open; a retry in
    // it is Busy, then Conflict after resolution.
    let mut other = Database::open_with_options(
        &path,
        OpenOptions {
            busy_timeout_ms: 5000,
            ..OpenOptions::default()
        },
    )
    .unwrap();
    other.begin().unwrap();
    let started = std::time::Instant::now();
    let err = other.exec("insert into t values (9)").unwrap_err();
    assert_eq!(err.status(), Some(Status::Busy));
    assert!(started.elapsed() < std::time::Duration::from_secs(2));
    assert_eq!(
        other.exec("insert into t values (9)").unwrap_err().status(),
        Some(Status::Busy)
    );
    // Never forgotten while held.
    assert_eq!(
        db.forget_prepared(&xid).unwrap_err().status(),
        Some(Status::Busy)
    );

    let resolution = db.resolve_prepared(&xid, PreparedDecision::Commit).unwrap();
    assert_eq!(resolution.outcome, PreparedOutcome::Committed);
    assert!(resolution.recorded);
    assert_eq!(resolution.token, PreparedToken::NotReplicated);
    // The opposite decision returns the recorded outcome.
    let resolution = db.resolve_prepared(&xid, PreparedDecision::Abort).unwrap();
    assert_eq!(resolution.outcome, PreparedOutcome::Committed);
    assert!(!resolution.recorded);
    assert_eq!(
        other.exec("insert into t values (9)").unwrap_err().status(),
        Some(Status::Conflict)
    );
    other.rollback().unwrap();
    other.exec("insert into t values (9)").unwrap();
    assert_eq!(count(&mut db), 2);

    // A recorded id is in use: nothing prepared.
    db.begin_preparable(&main_scope()).unwrap();
    db.exec("insert into t values (2)").unwrap();
    let err = db.prepare_transaction(&xid).unwrap_err();
    assert_eq!(err.status(), Some(Status::PreparedIdInUse));
    assert!(is_definitely_not_prepared(&err));

    assert!(db.forget_prepared(&xid).unwrap());
    assert!(!db.forget_prepared(&xid).unwrap());
    assert_eq!(db.prepared_outcome(&xid).unwrap(), PreparedOutcome::Unknown);
    assert_eq!(
        db.prepared_outcome(&[0; 16]).unwrap_err().status(),
        Some(Status::InvalidArgument)
    );
    drop(other);

    // Resolved before the set replicated: its retry then has a token of the
    // new history. An unknown id has none.
    let earlier = [0x52u8; 16];
    db.begin_preparable(&main_scope()).unwrap();
    db.exec("insert into t values (3)").unwrap();
    db.prepare_transaction(&earlier).unwrap();
    db.resolve_prepared(&earlier, PreparedDecision::Commit)
        .unwrap();
    db.enable_replication(ReplicationOptions::default())
        .unwrap();
    let retry = db
        .resolve_prepared(&earlier, PreparedDecision::Abort)
        .unwrap();
    assert_eq!(retry.outcome, PreparedOutcome::Committed);
    assert!(!retry.recorded);
    assert_eq!(
        retry
            .token
            .token()
            .expect("an available token")
            .position()
            .unwrap()
            .history_id,
        db.history_position().unwrap().history_id
    );
    let unknown = db.resolve_prepared(&xid, PreparedDecision::Abort).unwrap();
    assert_eq!(unknown.outcome, PreparedOutcome::Unknown);
    assert_eq!(unknown.token, PreparedToken::Unavailable);

    // A prepare on the replicating set has a token too.
    let replicated = [0x53u8; 16];
    db.begin_preparable(&main_scope()).unwrap();
    db.exec("insert into t values (4)").unwrap();
    let token = db.prepare_transaction(&replicated).unwrap();
    assert!(token.token().is_some());
    let resolved = db
        .resolve_prepared(&replicated, PreparedDecision::Abort)
        .unwrap();
    assert_eq!(resolved.outcome, PreparedOutcome::Aborted);
    assert!(resolved.recorded);
    assert!(resolved.token.token().is_some());
}

/// Run a producer until the source's history has `open` prepared records,
/// then ship every envelope after `from` and apply it. Returns the last one.
fn cut_and_ship(
    path: &std::path::Path,
    db: &mut Database,
    standby: &Standby,
    from: u64,
    open: u32,
) -> u64 {
    let producer = Arc::new(
        Producer::open(
            path,
            ProducerOptions {
                min_cut_interval_ms: 5,
            },
        )
        .unwrap(),
    );
    let runner = {
        let producer = Arc::clone(&producer);
        std::thread::spawn(move || producer.run())
    };
    let deadline = Instant::now() + Duration::from_secs(5);
    while db.replication_status().unwrap().open_prepared_records != open
        && Instant::now() < deadline
    {
        std::thread::sleep(Duration::from_millis(10));
    }
    producer.stop();
    runner.join().unwrap().unwrap();
    assert_eq!(db.replication_status().unwrap().open_prepared_records, open);
    let last = db.history_position().unwrap();
    assert!(last.k > from);
    for k in from + 1..=last.k {
        standby
            .receive(&db.read_envelope(&last.history_id, k).unwrap())
            .unwrap();
    }
    standby.apply(0).unwrap();
    last.k
}

/// Prepared transactions with replication through this package (#418): an
/// enable over an outstanding prepare, a prepare and its resolution on the
/// replicating set, and a standby that follows both and refuses its own.
#[test]
fn prepares_replicate_and_a_standby_refuses_them() {
    let path = temp_path("replicated");
    let mut db = Database::create(&path).unwrap();
    db.exec("create table t(x)").unwrap();
    db.begin_preparable(&main_scope()).unwrap();
    db.exec("insert into t values (1)").unwrap();
    let earlier = [0x51; 16];
    assert_eq!(
        db.prepare_transaction(&earlier).unwrap(),
        PreparedToken::NotReplicated
    );

    // The enable keeps it prepared; it resolves in the new history.
    db.enable_replication(ReplicationOptions::default().min_cut_interval_ms(5))
        .unwrap();
    assert_eq!(
        db.prepared_outcome(&earlier).unwrap(),
        PreparedOutcome::Prepared
    );
    assert_eq!(count(&mut db), 0);
    let resolved = db
        .resolve_prepared(&earlier, PreparedDecision::Commit)
        .unwrap();
    assert_eq!(resolved.outcome, PreparedOutcome::Committed);
    assert!(resolved.recorded);
    let history = db.history_position().unwrap().history_id;
    let token = resolved.token.token().expect("an available token");
    assert_eq!(token.position().unwrap().history_id, history);
    assert_eq!(count(&mut db), 1);

    let bootstrap = temp_path("replicated-bootstrap");
    let standby_path = temp_path("replicated-standby");
    let exported = db.export_bootstrap(&bootstrap, Some("s1")).unwrap();
    Standby::create(&standby_path, &bootstrap).unwrap();
    let standby = Standby::open(&standby_path).unwrap();
    assert_eq!(standby.open_prepared_records().unwrap(), 0);
    assert!(standby.open_prepared_xids().unwrap().is_empty());

    // Prepared on the source: a token of its own, and one open record on
    // both sides once it is cut and shipped.
    let xid = [0x52; 16];
    db.begin_preparable(&main_scope()).unwrap();
    db.exec("insert into t values (2)").unwrap();
    let prepared = db.prepare_transaction(&xid).unwrap();
    let token = prepared.token().expect("an available token");
    assert_eq!(token.position().unwrap().history_id, history);
    let shipped = cut_and_ship(&path, &mut db, &standby, exported.k, 1);
    assert_eq!(standby.open_prepared_records().unwrap(), 1);
    assert_eq!(standby.open_prepared_xids().unwrap(), [xid]);
    assert!(standby
        .wait(&token, StandbyPosition::Applied, Some(Duration::ZERO))
        .unwrap());

    // Refused while it is outstanding, which changes nothing.
    assert_eq!(
        db.disable_replication().unwrap_err().status(),
        Some(Status::Busy)
    );
    assert_eq!(
        db.prepared_outcome(&xid).unwrap(),
        PreparedOutcome::Prepared
    );

    // A standby refuses a prepare of its own.
    drop(standby);
    let mut reader = Database::open_with_options(
        &standby_path,
        OpenOptions {
            read_only: true,
            ..OpenOptions::default()
        },
    )
    .unwrap();
    let refused = reader.begin_preparable(&main_scope()).unwrap_err();
    assert_eq!(refused.status(), Some(Status::ReplicationStandby));
    assert!(is_definitely_not_prepared(&refused));
    assert_eq!(count(&mut reader), 1);
    drop(reader);

    let resolved = db.resolve_prepared(&xid, PreparedDecision::Commit).unwrap();
    assert_eq!(resolved.outcome, PreparedOutcome::Committed);
    let token = resolved.token.token().expect("an available token");
    let standby = Standby::open(&standby_path).unwrap();
    cut_and_ship(&path, &mut db, &standby, shipped, 0);
    assert_eq!(standby.open_prepared_records().unwrap(), 0);
    assert!(standby.open_prepared_xids().unwrap().is_empty());
    assert!(standby
        .wait(&token, StandbyPosition::Applied, Some(Duration::ZERO))
        .unwrap());
    drop(standby);
    let mut reader = Database::open_with_options(
        &standby_path,
        OpenOptions {
            read_only: true,
            ..OpenOptions::default()
        },
    )
    .unwrap();
    assert_eq!(count(&mut reader), 2);
}

#[test]
fn a_remint_keeps_an_outstanding_prepare() {
    let path = temp_path("remint");
    let mut db = Database::create(&path).unwrap();
    db.exec("create table t(x)").unwrap();
    db.enable_replication(ReplicationOptions::default())
        .unwrap();
    let xid = [0x53; 16];
    db.begin_preparable(&main_scope()).unwrap();
    db.exec("insert into t values (1)").unwrap();
    db.prepare_transaction(&xid).unwrap();

    // The re-mint (#489) keeps the prepare, its hold and its vote.
    db.remint_history().unwrap();
    assert_eq!(
        db.prepared_outcome(&xid).unwrap(),
        PreparedOutcome::Prepared
    );
    assert_eq!(
        db.exec("insert into t values (2)").unwrap_err().status(),
        Some(Status::Busy)
    );
    let resolved = db.resolve_prepared(&xid, PreparedDecision::Commit).unwrap();
    assert!(resolved.recorded);
    assert_eq!(resolved.outcome, PreparedOutcome::Committed);
    assert_eq!(count(&mut db), 1);
}

#[test]
fn a_prepare_beside_an_open_query_changes_nothing() {
    let path = temp_path("open-query");
    let mut db = Database::create(&path).unwrap();
    db.exec("create table t(x)").unwrap();
    let id = db.put_object(&[7; 100]).unwrap();
    let refused = |db: &mut Database| {
        let err = db.prepare_transaction(&[0x57; 16]).unwrap_err();
        assert_eq!(err.status(), Some(Status::ObjectTransactionActive));
        assert!(is_definitely_not_prepared(&err));
        assert!(db.prepared_transactions().unwrap().is_empty());
    };
    db.begin_preparable(&main_scope()).unwrap();
    db.exec("insert into t values (1), (2)").unwrap();
    let mut query = db.prepare_owned("select x from t").unwrap();
    assert_eq!(query.step().unwrap(), Step::Row);
    refused(&mut db);
    query.reset().unwrap();
    let mut returning = db
        .prepare_owned("insert into t values (3), (4) returning x")
        .unwrap();
    assert_eq!(returning.step().unwrap(), Step::Row);
    refused(&mut db);
    drop(returning);
    let reader = db.object_reader_owned(id).unwrap();
    refused(&mut db);
    drop(reader);
    // The transaction went on, and is prepared now.
    assert_eq!(count(&mut db), 4);
    db.prepare_transaction(&[0x57; 16]).unwrap();
    assert_eq!(count(&mut db), 0);
    db.resolve_prepared(&[0x57; 16], PreparedDecision::Commit)
        .unwrap();
    assert_eq!(count(&mut db), 4);

    // Or it is rolled back, on a shared handle too.
    drop(query);
    drop(db);
    let db = SharedDatabase::open(&path).unwrap();
    db.begin_preparable(&main_scope()).unwrap();
    db.exec("delete from t").unwrap();
    let mut query = db.prepare("select 1").unwrap();
    assert_eq!(query.step().unwrap(), Step::Row);
    let err = db.prepare_transaction(&[0x58; 16]).unwrap_err();
    assert_eq!(err.status(), Some(Status::ObjectTransactionActive));
    db.rollback().unwrap();
    drop(query);
    let mut rows = db.prepare("select count(*) from t").unwrap();
    rows.step().unwrap();
    assert_eq!(rows.column_i64(0).unwrap(), 4);
}
