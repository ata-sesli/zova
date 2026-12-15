use std::path::PathBuf;
use zova::{
    is_definitely_not_prepared, CommitProtocol, Database, OpenOptions, PreparableScope,
    PreparedDecision, PreparedMember, PreparedOutcome, PreparedToken, ReplicationOptions, Standby,
    Status,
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

fn fail_if_cwal_required() {
    assert!(
        std::env::var("ZOVA_REQUIRE_CWAL").as_deref() != Ok("1"),
        "ZOVA_REQUIRE_CWAL=1, but the native library was built without CWAL"
    );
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
        (Status::PrepareReplicated, 112, "ZOVA_PREPARE_REPLICATED"),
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
    // A build without CWAL (Windows) creates a plain WAL set and refuses
    // to switch it.
    match db.set_commit_protocol(CommitProtocol::Cwal) {
        Err(err) if err.status() == Some(Status::UnsupportedZovaVersion) => {
            fail_if_cwal_required();
            return;
        }
        other => other.unwrap(),
    }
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

    // A replication-enabled set refuses.
    assert_eq!(
        db.begin_preparable(&main_scope()).unwrap_err().status(),
        Some(Status::PrepareReplicated)
    );
}

/// A package build refuses prepared transactions on a replication-enabled
/// set and a standby, and an enable over an outstanding prepare, whatever
/// the environment says (#416): the engine's test-only bypass is not in it.
#[test]
fn replicated_prepares_stay_refused_with_every_bypass_candidate_set() {
    // Nextest runs each test in a process of its own.
    std::env::set_var("CWAL_MUTATE", "prep-replicated-ok");
    for name in [
        "REPLICATED_PREPARES_BYPASS",
        "CWAL_REPLICATED_PREPARES_BYPASS",
        "ZOVA_REPLICATED_PREPARES_BYPASS",
    ] {
        std::env::set_var(name, "1");
    }
    let path = temp_path("exposure");
    let mut db = Database::create(&path).unwrap();
    db.exec("create table t(x)").unwrap();
    match db.begin_preparable(&main_scope()) {
        // A build without CWAL (Windows) refuses prepared transactions.
        Err(err) if err.status() == Some(Status::UnsupportedZovaVersion) => {
            fail_if_cwal_required();
            return;
        }
        other => other.unwrap(),
    }
    db.exec("insert into t values (1)").unwrap();
    let xid = [0x51; 16];
    db.prepare_transaction(&xid).unwrap();
    assert_eq!(
        db.enable_replication(ReplicationOptions::default())
            .unwrap_err()
            .status(),
        Some(Status::Misuse)
    );
    db.resolve_prepared(&xid, PreparedDecision::Commit).unwrap();
    db.enable_replication(ReplicationOptions::default())
        .unwrap();
    assert_eq!(
        db.begin_preparable(&main_scope()).unwrap_err().status(),
        Some(Status::PrepareReplicated)
    );

    let bootstrap = temp_path("exposure-bootstrap");
    let standby_path = temp_path("exposure-standby");
    db.export_bootstrap(&bootstrap, None).unwrap();
    Standby::create(&standby_path, &bootstrap).unwrap();
    let standby = Standby::open(&standby_path).unwrap();
    assert_eq!(standby.open_prepared_records().unwrap(), 0);
    drop(standby);
    let status = db.replication_status().unwrap();
    assert_eq!(status.open_prepared_records, 0);
    assert_eq!(status.retired_prepared_sidecars, 0);
    let mut reader = Database::open_with_options(
        &standby_path,
        OpenOptions {
            read_only: true,
            ..OpenOptions::default()
        },
    )
    .unwrap();
    assert_eq!(
        reader.begin_preparable(&main_scope()).unwrap_err().status(),
        Some(Status::ReplicationStandby)
    );
}
