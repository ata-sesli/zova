use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};
use zova::{
    CommitProtocol, CommitToken, CreateOptions, Database, Producer, ProducerOptions,
    ReplicationOptions, ReplicationPolicy, Standby, StandbyPosition, Status,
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
        ..ReplicationOptions::default()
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

#[test]
fn producer_cuts_envelopes_and_remint_starts_a_new_history() {
    let path = temp_path("producer");
    let mut db = Database::create_with_options(
        &path,
        CreateOptions {
            commit_protocol: CommitProtocol::PlainWal,
            ..CreateOptions::default()
        },
    )
    .unwrap();
    // Any handle reports a status; a set without replication is not enabled.
    let status = db.replication_status().unwrap();
    assert!(!status.enabled);
    assert_eq!(status.history_id, "");
    match db.set_commit_protocol(CommitProtocol::Cwal) {
        Err(err) if err.status() == Some(Status::UnsupportedZovaVersion) => {
            fail_if_cwal_required();
            return;
        }
        other => other.unwrap(),
    }
    db.exec("create table rows(x); insert into rows values (1)")
        .unwrap();
    db.enable_replication(ReplicationOptions {
        min_cut_interval_ms: 5,
        ..ReplicationOptions::default()
    })
    .unwrap();
    db.set_replication_options(ReplicationOptions {
        policy: ReplicationPolicy::Retain,
        min_cut_interval_ms: 5,
        ..ReplicationOptions::default()
    })
    .unwrap();
    let status = db.replication_status().unwrap();
    assert!(status.enabled && !status.producer_running && status.invalidation.is_none());
    let start = db.history_position().unwrap();
    assert_eq!(start.history_id, status.history_id);
    assert_eq!(start.k, 0);
    assert_eq!(
        db.read_envelope(&start.history_id, 1).unwrap_err().status(),
        Some(Status::ReplicationEnvelopeNotReady)
    );
    assert_eq!(
        db.read_envelope("short", 1).unwrap_err().status(),
        Some(Status::InvalidArgument)
    );

    let producer = Arc::new(
        Producer::open(
            &path,
            ProducerOptions {
                min_cut_interval_ms: 5,
            },
        )
        .unwrap(),
    );
    assert_eq!(
        Producer::open(&path, ProducerOptions::default())
            .err()
            .and_then(|e| e.status()),
        Some(Status::Busy)
    );
    assert!(db.replication_status().unwrap().producer_running);
    let runner = {
        let producer = Arc::clone(&producer);
        std::thread::spawn(move || producer.run())
    };
    db.exec("insert into rows values (2)").unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    while db.history_position().unwrap().k == 0 && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(10));
    }
    producer.stop();
    runner.join().unwrap().unwrap();
    drop(producer);
    let cut = db.history_position().unwrap();
    assert!(cut.k >= 1);
    for k in 1..=cut.k {
        assert!(!db.read_envelope(&cut.history_id, k).unwrap().is_empty());
    }

    db.remint_history().unwrap();
    let status = db.replication_status().unwrap();
    assert_ne!(status.history_id, start.history_id);
    assert_eq!(status.last_k, 0);
    assert!(status.invalidation.is_none());
    assert_eq!(
        db.read_envelope(&start.history_id, 1).unwrap_err().status(),
        Some(Status::ReplicationHistoryMismatch)
    );
}

#[test]
fn commit_tokens_round_trip_and_name_the_history() {
    assert_eq!(
        CommitToken::from_bytes(&[0; CommitToken::LEN])
            .unwrap_err()
            .status(),
        Some(Status::InvalidArgument)
    );
    assert_eq!(
        CommitToken::from_bytes(&[1; 3]).unwrap_err().status(),
        Some(Status::InvalidArgument)
    );
    let path = temp_path("token");
    let mut db = Database::create_with_options(
        &path,
        CreateOptions {
            commit_protocol: CommitProtocol::PlainWal,
            ..CreateOptions::default()
        },
    )
    .unwrap();
    match db.set_commit_protocol(CommitProtocol::Cwal) {
        Err(err) if err.status() == Some(Status::UnsupportedZovaVersion) => {
            fail_if_cwal_required();
            return;
        }
        other => other.unwrap(),
    }
    db.exec("create table rows(x)").unwrap();
    assert_eq!(
        db.commit_token().unwrap_err().status(),
        Some(Status::Misuse)
    );
    db.enable_replication(ReplicationOptions::default())
        .unwrap();
    let token = db.commit_token().unwrap();
    let position = token.position().unwrap();
    // The enable's reopen adopted the new history in main's first commit
    // (#402), not yet cut: the token names the next envelope, k 1.
    let history = db.history_position().unwrap();
    assert_eq!(position.history_id, history.history_id);
    assert_eq!((history.k, position.k), (0, 1));
    let bytes = token.to_bytes();
    assert_eq!(bytes.len(), CommitToken::LEN);
    assert_eq!(CommitToken::from_bytes(&bytes).unwrap(), token);
    let mut reserved = bytes;
    reserved[CommitToken::LEN - 1] = 1;
    assert_eq!(
        CommitToken::from_bytes(&reserved).unwrap_err().status(),
        Some(Status::InvalidArgument)
    );
    // A commit the producer has not cut yet needs the next envelope.
    db.exec("insert into rows values (1)").unwrap();
    assert_eq!(db.commit_token().unwrap().position().unwrap().k, 1);
    db.exec("begin; insert into rows values (2)").unwrap();
    assert_eq!(
        db.commit_token().unwrap_err().status(),
        Some(Status::ObjectTransactionActive)
    );
    db.exec("commit").unwrap();
}

#[test]
fn a_standby_is_shared_between_threads() {
    fn assert_send_sync<T: Send + Sync>() {}
    assert_send_sync::<Standby>();
}

#[test]
fn export_ship_wait_acknowledge_and_promote() {
    let path = temp_path("source");
    let bootstrap = temp_path("bootstrap");
    let standby_path = temp_path("standby");
    let mut db = Database::create_with_options(
        &path,
        CreateOptions {
            commit_protocol: CommitProtocol::PlainWal,
            ..CreateOptions::default()
        },
    )
    .unwrap();
    match db.set_commit_protocol(CommitProtocol::Cwal) {
        Err(err) if err.status() == Some(Status::UnsupportedZovaVersion) => {
            fail_if_cwal_required();
            return;
        }
        other => other.unwrap(),
    }
    db.exec("create table rows(x); insert into rows values (1)")
        .unwrap();
    assert_eq!(
        db.export_bootstrap(&bootstrap, None).unwrap_err().status(),
        Some(Status::Misuse)
    );
    db.enable_replication(ReplicationOptions {
        min_cut_interval_ms: 5,
        ..ReplicationOptions::default()
    })
    .unwrap();
    assert_eq!(
        db.export_bootstrap(&bootstrap, Some("a\0b"))
            .unwrap_err()
            .status(),
        None
    );
    let exported = db.export_bootstrap(&bootstrap, Some("s1")).unwrap();
    assert_eq!(exported, db.history_position().unwrap());
    Standby::create(&standby_path, &bootstrap).unwrap();
    let standby = Standby::open(&standby_path).unwrap();

    // A commit after the export, its token, and the producer's cut of it.
    db.exec("insert into rows values (2)").unwrap();
    let token = db.commit_token().unwrap();
    assert_eq!(token.position().unwrap().k, exported.k + 1);
    assert!(!standby
        .wait(&token, StandbyPosition::Received, Some(Duration::ZERO))
        .unwrap());
    let producer = Arc::new(
        Producer::open(
            &path,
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
    while db.history_position().unwrap().k < exported.k + 1 && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(10));
    }
    producer.stop();
    runner.join().unwrap().unwrap();
    drop(producer);
    let last = db.history_position().unwrap();
    assert!(last.k > exported.k);

    // Another thread waits for the apply while this one ships.
    let standby = Arc::new(standby);
    let waiter = {
        let standby = Arc::clone(&standby);
        std::thread::spawn(move || {
            standby.wait(
                &token,
                StandbyPosition::Applied,
                Some(Duration::from_secs(10)),
            )
        })
    };
    for k in exported.k + 1..=last.k {
        standby
            .receive(&db.read_envelope(&last.history_id, k).unwrap())
            .unwrap();
    }
    assert!(standby
        .wait(&token, StandbyPosition::Received, None)
        .unwrap());
    standby.apply(0).unwrap();
    assert!(waiter.join().unwrap().unwrap());

    let positions = standby.positions().unwrap();
    assert_eq!(positions.applied, last);
    assert_eq!(
        db.acknowledge("s1", &positions.received, &positions.applied)
            .map_err(|e| e.status()),
        Ok(())
    );
    let mut behind = positions.received.clone();
    behind.k -= 1;
    assert_eq!(
        db.acknowledge("s1", &behind, &positions.applied)
            .unwrap_err()
            .status(),
        Some(Status::InvalidArgument)
    );
    let mut other = positions.received.clone();
    other.history_id.replace_range(
        0..1,
        if other.history_id.starts_with('a') {
            "b"
        } else {
            "a"
        },
    );
    assert_eq!(
        db.acknowledge("s1", &other, &other).unwrap_err().status(),
        Some(Status::ReplicationHistoryMismatch)
    );
    let short_id = zova::ReplicationPosition {
        history_id: "short".into(),
        k: 1,
    };
    assert_eq!(
        db.acknowledge("s1", &short_id, &positions.applied)
            .unwrap_err()
            .status(),
        Some(Status::InvalidArgument)
    );
    db.forget_standby("s1").unwrap();
    db.forget_standby("never-registered").unwrap();

    let standby = Arc::try_unwrap(standby).ok().unwrap();
    assert_eq!(standby.promote().unwrap(), last);
    let mut promoted = Database::open(&standby_path).unwrap();
    promoted.exec("insert into rows values (3)").unwrap();
}
