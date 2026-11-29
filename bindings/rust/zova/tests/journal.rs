use std::path::PathBuf;
use zova::{
    create_store, CheckpointMode, CommitProtocol, Database, JournalMode, OpenOptions,
    ProgressMember, SharedDatabase, Status, Step, StoreRole,
};

fn temp_path(name: &str) -> PathBuf {
    let mut path = std::env::temp_dir();
    path.push(format!(
        "zova-rust-journal-{}-{}-{name}.zova",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    let _ = std::fs::remove_file(&path);
    path
}

/// Fails a CWAL test that found a library built without CWAL when
/// `ZOVA_REQUIRE_CWAL=1`, so that its early return cannot pass unnoticed.
fn fail_if_cwal_required() {
    assert!(
        std::env::var("ZOVA_REQUIRE_CWAL").as_deref() != Ok("1"),
        "ZOVA_REQUIRE_CWAL=1, but the native library was built without -Dexperimental-cwal"
    );
}

fn remove_set(path: &PathBuf) {
    for suffix in ["", "-wal", "-shm", "-journal"] {
        let mut name = path.clone().into_os_string();
        name.push(suffix);
        let _ = std::fs::remove_file(name);
    }
}

#[test]
fn set_journal_mode_switches_and_reports_the_set() {
    let path = temp_path("switch");
    {
        let mut db = Database::create(&path).unwrap();
        let modes = db.journal_modes().unwrap();
        assert_eq!(modes.len(), 1);
        assert_eq!(modes[0].member, ProgressMember::Main);
        assert_eq!(modes[0].journal_mode, JournalMode::Delete);

        let modes = db.set_journal_mode(JournalMode::Wal).unwrap();
        assert_eq!(modes[0].journal_mode, JournalMode::Wal);
        assert_eq!(JournalMode::Wal.name(), "wal");

        let err = db.set_journal_mode(JournalMode::Off).unwrap_err();
        assert_eq!(err.status(), Some(Status::InvalidArgument));

        db.begin().unwrap();
        let err = db.set_journal_mode(JournalMode::Delete).unwrap_err();
        assert_eq!(err.status(), Some(Status::ObjectTransactionActive));
        db.rollback().unwrap();
    }
    {
        // WAL is stored in the file.
        let shared = SharedDatabase::open(&path).unwrap();
        assert_eq!(
            shared.journal_modes().unwrap()[0].journal_mode,
            JournalMode::Wal
        );
        let modes = shared.set_journal_mode(JournalMode::Delete).unwrap();
        assert_eq!(modes[0].journal_mode, JournalMode::Delete);
    }
    {
        let mut reader = Database::open_with_options(
            &path,
            OpenOptions {
                read_only: true,
                ..OpenOptions::default()
            },
        )
        .unwrap();
        let err = reader.set_journal_mode(JournalMode::Wal).unwrap_err();
        assert_eq!(err.status(), Some(Status::ReadOnly));
    }
    remove_set(&path);
}

#[test]
fn checkpoint_reports_wal_frames() {
    let path = temp_path("checkpoint");
    let mut db = Database::create(&path).unwrap();
    let rollback = db.checkpoint(CheckpointMode::default()).unwrap();
    assert_eq!(rollback[0].journal_mode, JournalMode::Delete);
    assert_eq!(rollback[0].wal_frames, 0);

    db.set_journal_mode(JournalMode::Wal).unwrap();
    db.exec("create table rows(x); insert into rows values(1)")
        .unwrap();
    let passive = db.checkpoint(CheckpointMode::Passive).unwrap();
    assert_eq!(passive.len(), 1);
    assert!(!passive[0].busy);
    assert!(passive[0].wal_frames > 0);
    assert_eq!(passive[0].wal_frames, passive[0].checkpointed_frames);

    let truncated = db.checkpoint(CheckpointMode::Truncate).unwrap();
    assert_eq!(truncated[0].wal_frames, 0);
    drop(db);
    remove_set(&path);
}

#[test]
fn in_memory_databases_keep_memory_mode() {
    let mut db = Database::create_memory().unwrap();
    assert_eq!(
        db.journal_modes().unwrap()[0].journal_mode,
        JournalMode::Memory
    );
    let err = db.set_journal_mode(JournalMode::Wal).unwrap_err();
    assert_eq!(err.status(), Some(Status::InvalidArgument));
}

/// Runs against any native library: one built without `-Dexperimental-cwal`
/// refuses both protocols, and a CWAL build switches a WAL set and back.
#[test]
fn set_commit_protocol_switches_a_wal_set_or_reports_an_unsupported_library() {
    assert_eq!(CommitProtocol::default(), CommitProtocol::None);
    assert_eq!(CommitProtocol::None.name(), "none");
    assert_eq!(CommitProtocol::Cwal.name(), "cwal");
    assert_eq!(
        Status::from_raw(zova_sys::ZOVA_MEMBER_OWNED),
        Status::MemberOwned
    );
    for status in [
        Status::CommitSetBroken,
        Status::CommitSetNeedsRepair,
        Status::MemberOwned,
    ] {
        assert_eq!(Status::from_raw(status.raw()), status);
    }
    assert_eq!(Status::CommitSetBroken.name(), "ZOVA_COMMIT_SET_BROKEN");
    assert_eq!(
        Status::CommitSetNeedsRepair.name(),
        "ZOVA_COMMIT_SET_NEEDS_REPAIR"
    );

    let dir = temp_path("commit-protocol-dir");
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("set.zova");
    {
        let mut db = Database::create(&path).unwrap();
        match db.set_commit_protocol(CommitProtocol::Cwal) {
            Err(err) if err.status() == Some(Status::UnsupportedZovaVersion) => {
                let err = db.set_commit_protocol(CommitProtocol::None).unwrap_err();
                assert_eq!(err.status(), Some(Status::UnsupportedZovaVersion));
                drop(db);
                std::fs::remove_dir_all(&dir).unwrap();
                fail_if_cwal_required();
                return;
            }
            // CWAL needs every member in WAL mode.
            Err(err) => assert_eq!(err.status(), Some(Status::Misuse)),
            Ok(()) => panic!("a rollback-journal set switched to CWAL"),
        }
        db.set_commit_protocol(CommitProtocol::None).unwrap();
        db.set_journal_mode(JournalMode::Wal).unwrap();
        db.exec("create table rows(x); insert into rows values (1)")
            .unwrap();

        db.begin().unwrap();
        let err = db.set_commit_protocol(CommitProtocol::Cwal).unwrap_err();
        assert_eq!(err.status(), Some(Status::ObjectTransactionActive));
        db.rollback().unwrap();

        db.set_commit_protocol(CommitProtocol::Cwal).unwrap();
        let err = Database::open(&path).unwrap_err();
        assert_eq!(err.status(), Some(Status::Busy));
        {
            let reader = Database::open_with_options(
                &path,
                OpenOptions {
                    read_only: true,
                    busy_timeout_ms: 0,
                },
            )
            .unwrap();
            drop(reader);
        }
        db.exec("insert into rows values (2)").unwrap();
        db.set_commit_protocol(CommitProtocol::None).unwrap();
    }
    {
        // A plain set again: two read-write handles open side by side.
        let shared = SharedDatabase::open(&path).unwrap();
        let mut second = Database::open(&path).unwrap();
        second.exec("insert into rows values (3)").unwrap();
        drop(second);
        shared.set_commit_protocol(CommitProtocol::Cwal).unwrap();
        shared.set_commit_protocol(CommitProtocol::None).unwrap();
    }
    std::fs::remove_dir_all(&dir).unwrap();
}

fn count(db: &mut Database, sql: &str) -> i64 {
    let mut statement = db.prepare(sql).unwrap();
    assert_eq!(statement.step().unwrap(), Step::Row);
    statement.column_i64(0).unwrap()
}

/// Skips on a native library built without `-Dexperimental-cwal`.
#[test]
fn cwal_commits_a_transaction_across_main_and_a_bound_store() {
    let dir = temp_path("cwal-bound-dir");
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("main.zova");
    let store = dir.join("objects.zova");
    create_store(StoreRole::Object, &store).unwrap();
    Database::create(&path)
        .unwrap()
        .bind_store(StoreRole::Object, &store)
        .unwrap();
    let (kept, lost);
    {
        let mut db = Database::open(&path).unwrap();
        let members: Vec<_> = db
            .set_journal_mode(JournalMode::Wal)
            .unwrap()
            .iter()
            .map(|mode| mode.member)
            .collect();
        assert_eq!(members, [ProgressMember::Main, ProgressMember::ObjectStore]);
        match db.set_commit_protocol(CommitProtocol::Cwal) {
            Err(err) if err.status() == Some(Status::UnsupportedZovaVersion) => {
                drop(db);
                std::fs::remove_dir_all(&dir).unwrap();
                fail_if_cwal_required();
                return;
            }
            result => result.unwrap(),
        }
        // The set has one writer, and its bindings stay fixed while CWAL is on.
        let err = Database::open(&path).unwrap_err();
        assert_eq!(err.status(), Some(Status::Busy));
        assert_eq!(
            db.bound_store(StoreRole::Object).unwrap().unwrap().path,
            store
        );
        let err = db.unbind_store(StoreRole::Object).unwrap_err();
        assert_eq!(err.status(), Some(Status::Misuse));

        db.exec("create table rows(x)").unwrap();
        db.begin().unwrap();
        db.exec("insert into rows values (1)").unwrap();
        kept = db.put_object(b"committed with the row").unwrap();
        db.commit().unwrap();
        db.begin().unwrap();
        db.exec("insert into rows values (2)").unwrap();
        lost = db.put_object(b"rolled back with the row").unwrap();
        db.rollback().unwrap();
        {
            let mut reader = Database::open_with_options(
                &path,
                OpenOptions {
                    read_only: true,
                    busy_timeout_ms: 0,
                },
            )
            .unwrap();
            assert_eq!(count(&mut reader, "select count(*) from rows"), 1);
            assert_eq!(reader.get_object(kept).unwrap(), b"committed with the row");
            assert!(!reader.has_object(lost).unwrap());
        }
        db.set_commit_protocol(CommitProtocol::None).unwrap();
    }
    let mut db = Database::open(&path).unwrap();
    assert_eq!(count(&mut db, "select count(*) from rows"), 1);
    assert!(db.has_object(kept).unwrap());
    drop(db);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn a_write_from_a_stale_wal_view_reports_busy_snapshot() {
    let path = temp_path("busy-snapshot");
    {
        let mut writer = Database::create(&path).unwrap();
        writer
            .exec("pragma journal_mode=wal; create table t(x integer)")
            .unwrap();
        let mut stale = Database::open(&path).unwrap();

        stale.begin().unwrap();
        stale.exec("select count(*) from t").unwrap();
        writer.exec("insert into t values (1)").unwrap();
        let err = stale.exec("insert into t values (2)").unwrap_err();
        assert_eq!(err.status(), Some(Status::BusySnapshot));
        assert_eq!(Status::BusySnapshot.raw(), 19);
        assert_eq!(Status::BusySnapshot.name(), "ZOVA_BUSY_SNAPSHOT");

        // The transaction stays open; rolling back and running again works.
        stale.rollback().unwrap();
        stale.exec("insert into t values (2)").unwrap();
    }
    remove_set(&path);
}
