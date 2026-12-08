use std::path::PathBuf;
use zova::{
    CommitProtocol, CreateOptions, Database, ReplicationOptions, ReplicationPolicy, Standby, Status,
};

fn temp_path(name: &str) -> PathBuf {
    let mut path = std::env::temp_dir();
    path.push(format!(
        "zova-rust-replication-{}-{}-{name}.zova",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    path
}

/// Fails a CWAL test that found a library built without CWAL when
/// `ZOVA_REQUIRE_CWAL=1`, so that its early return cannot pass unnoticed.
fn fail_if_cwal_required() {
    assert!(
        std::env::var("ZOVA_REQUIRE_CWAL").as_deref() != Ok("1"),
        "ZOVA_REQUIRE_CWAL=1, but the native library was built without CWAL"
    );
}

#[test]
fn replication_statuses_have_their_stable_values_and_names() {
    for (status, code, name) in [
        (
            Status::ReplicationBackpressure,
            100,
            "ZOVA_REPLICATION_BACKPRESSURE",
        ),
        (
            Status::ReplicationHistoryInvalidated,
            101,
            "ZOVA_REPLICATION_HISTORY_INVALIDATED",
        ),
        (
            Status::ReplicationHistoryUnavailable,
            102,
            "ZOVA_REPLICATION_HISTORY_UNAVAILABLE",
        ),
        (
            Status::ReplicationHistoryDiscontinuity,
            103,
            "ZOVA_REPLICATION_HISTORY_DISCONTINUITY",
        ),
        (
            Status::ReplicationHistoryMismatch,
            104,
            "ZOVA_REPLICATION_HISTORY_MISMATCH",
        ),
        (
            Status::ReplicationEnvelopeNotReady,
            105,
            "ZOVA_REPLICATION_ENVELOPE_NOT_READY",
        ),
        (
            Status::ReplicationEnvelopeOutOfOrder,
            106,
            "ZOVA_REPLICATION_ENVELOPE_OUT_OF_ORDER",
        ),
        (
            Status::ReplicationNeedsBootstrap,
            107,
            "ZOVA_REPLICATION_NEEDS_BOOTSTRAP",
        ),
        (Status::ReplicationStandby, 108, "ZOVA_REPLICATION_STANDBY"),
        (
            Status::ReplicationEnvelopeCorrupt,
            109,
            "ZOVA_REPLICATION_ENVELOPE_CORRUPT",
        ),
    ] {
        assert_eq!(status.raw(), code);
        assert_eq!(Status::from_raw(code), status);
        assert_eq!(status.name(), name);
    }
}

#[test]
fn enable_and_disable_replication_on_a_cwal_set() {
    let path = temp_path("enable");
    let mut db = Database::create_with_options(
        &path,
        CreateOptions {
            commit_protocol: CommitProtocol::PlainWal,
            ..CreateOptions::default()
        },
    )
    .unwrap();
    let plain = db.enable_replication(ReplicationOptions::default());
    if plain.as_ref().err().and_then(|e| e.status()) == Some(Status::UnsupportedZovaVersion) {
        fail_if_cwal_required();
        return;
    }
    // A plain WAL set: enable CWAL first.
    assert_eq!(plain.unwrap_err().status(), Some(Status::Misuse));

    db.set_commit_protocol(CommitProtocol::Cwal).unwrap();
    db.exec("create table rows(x); insert into rows values (1)")
        .unwrap();
    db.disable_replication().unwrap();
    db.enable_replication(ReplicationOptions {
        policy: ReplicationPolicy::Retain,
        copy_lag_limit_bytes: 1 << 20,
        retention_limit_bytes: 0,
    })
    .unwrap();
    // An enabled set is left as it is, and stays writable.
    db.enable_replication(ReplicationOptions::default())
        .unwrap();
    db.exec("insert into rows values (2)").unwrap();
    db.disable_replication().unwrap();
    assert_eq!(db.commit_protocol().unwrap(), CommitProtocol::Cwal);
    db.exec("insert into rows values (3)").unwrap();
}

#[test]
fn a_standby_without_a_bootstrap_needs_one() {
    let path = temp_path("standby");
    let missing = temp_path("no-bootstrap");
    match Standby::open(&path) {
        Err(err) if err.status() == Some(Status::UnsupportedZovaVersion) => {
            fail_if_cwal_required();
            return;
        }
        Err(err) => assert_eq!(err.status(), Some(Status::ReplicationNeedsBootstrap)),
        Ok(_) => panic!("opened a standby that does not exist"),
    }
    let err = Standby::create(&path, &missing).unwrap_err();
    assert_eq!(err.status(), Some(Status::ReplicationNeedsBootstrap));
    assert!(
        matches!(err, zova::Error::Zova { message: Some(ref m), .. } if m.contains("bootstrap"))
    );
}
