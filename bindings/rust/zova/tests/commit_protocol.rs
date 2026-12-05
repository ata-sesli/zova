use std::path::PathBuf;
use zova::{
    create_store, CheckpointMode, CommitProtocol, CreateOptions, Database, OpenOptions,
    ProgressMember, SharedDatabase, Status, Step, StoreRole,
};

fn temp_path(name: &str) -> PathBuf {
    let mut path = std::env::temp_dir();
    path.push(format!(
        "zova-rust-commit-protocol-{}-{}-{name}.zova",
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
        "ZOVA_REQUIRE_CWAL=1, but the native library was built without CWAL"
    );
}

fn remove_set(path: &PathBuf) {
    for suffix in ["", "-wal", "-shm", "-journal"] {
        let mut name = path.clone().into_os_string();
        name.push(suffix);
        let _ = std::fs::remove_file(name);
    }
}

fn create_plain(path: &PathBuf) -> Database {
    Database::create_with_options(
        path,
        CreateOptions {
            commit_protocol: CommitProtocol::PlainWal,
            ..CreateOptions::default()
        },
    )
    .unwrap()
}

#[test]
fn create_makes_a_cwal_set_by_default_and_plain_wal_on_request() {
    assert_eq!(
        CreateOptions::default().commit_protocol,
        CommitProtocol::Cwal
    );
    let default_path = temp_path("create-default");
    let plain_path = temp_path("create-plain");
    let default_protocol = {
        let mut db = Database::create(&default_path).unwrap();
        db.kv_put(b"n", b"k", b"v").unwrap();
        db.commit_protocol().unwrap()
    };
    if default_protocol == CommitProtocol::PlainWal {
        // Only a native library without CWAL creates plain WAL by default.
        fail_if_cwal_required();
    }
    {
        let mut db = create_plain(&plain_path);
        assert_eq!(db.commit_protocol().unwrap(), CommitProtocol::PlainWal);
    }
    let mut reopened = Database::open(&default_path).unwrap();
    assert_eq!(reopened.commit_protocol().unwrap(), default_protocol);
    assert_eq!(
        reopened.kv_get(b"n", b"k").unwrap().as_deref(),
        Some(&b"v"[..])
    );
    drop(reopened);
    let mut reopened = Database::open(&plain_path).unwrap();
    assert_eq!(
        reopened.commit_protocol().unwrap(),
        CommitProtocol::PlainWal
    );
    drop(reopened);
    remove_set(&default_path);
    remove_set(&plain_path);
}

#[test]
fn a_1x_database_is_refused_with_migration_required_and_left_unchanged() {
    // format-9 is the 1.x fixture the packaged crate carries.
    let mut fixture = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let packaged = fixture.join("tests/fixtures/format-9.zova");
    if packaged.is_file() {
        fixture = packaged;
    } else {
        fixture.push("../../../tests/fixtures/format-9.zova");
    }
    let path = temp_path("format-9");
    std::fs::copy(&fixture, &path).unwrap();
    let before = std::fs::read(&path).unwrap();
    let err = Database::open(&path).err().expect("a 1.x database opened");
    assert_eq!(err.status(), Some(Status::MigrationRequired));
    assert!(
        err.to_string()
            .contains("this database was created by Zova 1.x; run `zova migrate`"),
        "{err}"
    );
    assert_eq!(std::fs::read(&path).unwrap(), before);
    remove_set(&path);
}

#[test]
fn checkpoint_reports_wal_frames() {
    let path = temp_path("checkpoint");
    let mut db = create_plain(&path);
    db.exec("pragma journal_mode=delete").unwrap();
    let rollback = db.checkpoint(CheckpointMode::default()).unwrap();
    assert_eq!(rollback[0].member, ProgressMember::Main);
    assert_eq!(rollback[0].wal_frames, 0);

    db.exec("pragma journal_mode=wal").unwrap();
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
fn a_set_outside_cwal_reports_plain_wal() {
    assert_eq!(CommitProtocol::Cwal.name(), "cwal");
    assert_eq!(CommitProtocol::PlainWal.name(), "plain_wal");

    let mut memory = Database::create_memory().unwrap();
    assert_eq!(memory.commit_protocol().unwrap(), CommitProtocol::PlainWal);
    // An in-memory database cannot change its protocol.
    match memory.set_commit_protocol(CommitProtocol::Cwal) {
        Err(err) if err.status() == Some(Status::UnsupportedZovaVersion) => {}
        Err(err) => {
            assert_eq!(err.status(), Some(Status::Misuse));
            assert!(err.to_string().contains("in-memory"), "{err}");
        }
        Ok(()) => panic!("an in-memory database switched to CWAL"),
    }

    let path = temp_path("plain");
    {
        let mut db = create_plain(&path);
        assert_eq!(db.commit_protocol().unwrap(), CommitProtocol::PlainWal);
        let shared = SharedDatabase::open(&path).unwrap();
        assert_eq!(shared.commit_protocol().unwrap(), CommitProtocol::PlainWal);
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
        assert_eq!(reader.commit_protocol().unwrap(), CommitProtocol::PlainWal);
    }
    remove_set(&path);
}

/// Runs against any native library: one built without CWAL
/// refuses both protocols, and a CWAL build switches a set and back.
#[test]
fn set_commit_protocol_switches_a_set_or_reports_an_unsupported_library() {
    assert_eq!(
        Status::from_raw(zova_sys::ZOVA_MEMBER_OWNED),
        Status::MemberOwned
    );
    for status in [
        Status::CommitSetBroken,
        Status::CommitSetNeedsRepair,
        Status::MemberOwned,
        Status::UnsupportedFilesystem,
        Status::Conflict,
    ] {
        assert_eq!(Status::from_raw(status.raw()), status);
    }
    assert_eq!(Status::UnsupportedFilesystem.raw(), 42);
    assert_eq!(Status::Conflict.raw(), 43);
    assert_eq!(Status::Conflict.name(), "ZOVA_CONFLICT");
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
                let err = db
                    .set_commit_protocol(CommitProtocol::PlainWal)
                    .unwrap_err();
                assert_eq!(err.status(), Some(Status::UnsupportedZovaVersion));
                drop(db);
                std::fs::remove_dir_all(&dir).unwrap();
                fail_if_cwal_required();
                return;
            }
            // CWAL switches every member to WAL mode itself.
            result => result.unwrap(),
        }
        assert_eq!(db.commit_protocol().unwrap(), CommitProtocol::Cwal);
        db.set_commit_protocol(CommitProtocol::PlainWal).unwrap();
        assert_eq!(db.commit_protocol().unwrap(), CommitProtocol::PlainWal);
        // Switching back to plain WAL keeps every member in WAL mode.
        assert_eq!(
            count(
                &mut db,
                "select count(*) from pragma_journal_mode where journal_mode = 'wal'"
            ),
            1
        );
        // Asking for the protocol the set already has changes nothing.
        db.set_commit_protocol(CommitProtocol::PlainWal).unwrap();
        db.exec("create table rows(x); insert into rows values (1)")
            .unwrap();

        db.begin().unwrap();
        let err = db.set_commit_protocol(CommitProtocol::Cwal).unwrap_err();
        assert_eq!(err.status(), Some(Status::ObjectTransactionActive));
        db.rollback().unwrap();

        db.set_commit_protocol(CommitProtocol::Cwal).unwrap();
        // A CWAL set admits several writers.
        drop(Database::open(&path).unwrap());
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
        db.set_commit_protocol(CommitProtocol::PlainWal).unwrap();
    }
    {
        // A plain set again: two read-write handles open side by side.
        let shared = SharedDatabase::open(&path).unwrap();
        let mut second = Database::open(&path).unwrap();
        second.exec("insert into rows values (3)").unwrap();
        drop(second);
        shared.set_commit_protocol(CommitProtocol::Cwal).unwrap();
        assert_eq!(shared.commit_protocol().unwrap(), CommitProtocol::Cwal);
        shared
            .set_commit_protocol(CommitProtocol::PlainWal)
            .unwrap();
        assert_eq!(shared.commit_protocol().unwrap(), CommitProtocol::PlainWal);
    }
    std::fs::remove_dir_all(&dir).unwrap();
}

/// Opens `path` and expects `status` with Zova's message for it.
#[cfg(unix)]
fn expect_open_status(path: &std::path::Path, status: Status, text: &str) {
    let err = Database::open(path).unwrap_err();
    assert_eq!(err.status(), Some(status));
    assert!(err.to_string().contains(text), "{err}");
}

/// Skips on a native library built without CWAL. CWAL is not offered on
/// Windows.
#[cfg(unix)]
#[test]
fn cwal_reports_member_owned_and_needs_repair_with_messages() {
    let dir = temp_path("cwal-statuses-dir");
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("owned.zova");
    {
        let mut db = Database::create(&path).unwrap();
        match db.set_commit_protocol(CommitProtocol::Cwal) {
            Err(err) if err.status() == Some(Status::UnsupportedZovaVersion) => {
                drop(db);
                std::fs::remove_dir_all(&dir).unwrap();
                fail_if_cwal_required();
                return;
            }
            result => result.unwrap(),
        }
    }
    // A member with a second hard link is refused while the link exists.
    let alias = dir.join("alias.zova");
    std::fs::hard_link(&path, &alias).unwrap();
    expect_open_status(&path, Status::MemberOwned, "hard link");
    std::fs::remove_file(&alias).unwrap();

    // The CWAL flag in the header without CWAL's marker tables.
    {
        let mut db = Database::open(&path).unwrap();
        db.set_commit_protocol(CommitProtocol::PlainWal).unwrap();
        db.checkpoint(CheckpointMode::Truncate).unwrap();
    }
    {
        use std::os::unix::fs::FileExt;
        let file = std::fs::OpenOptions::new().write(true).open(&path).unwrap();
        file.write_all_at(&1_514_362_673u32.to_be_bytes(), 68)
            .unwrap();
    }
    expect_open_status(&path, Status::CommitSetNeedsRepair, "zova salvage");
    std::fs::remove_dir_all(&dir).unwrap();
}

/// A CWAL set admits 64 read-write handles; the next read-write open fails
/// with Busy and the writer-slot message, and a read-only open still works.
/// Skips on a native library built without CWAL.
#[test]
fn cwal_refuses_a_read_write_open_past_the_writer_slot_limit() {
    let path = temp_path("cwal-writer-limit");
    let mut writers = vec![Database::create(&path).unwrap()];
    if writers[0].commit_protocol().unwrap() != CommitProtocol::Cwal {
        drop(writers);
        remove_set(&path);
        fail_if_cwal_required();
        return;
    }
    for _ in 1..64 {
        writers.push(Database::open(&path).unwrap());
    }
    let err = Database::open(&path).unwrap_err();
    assert_eq!(err.status(), Some(Status::Busy));
    assert!(err.to_string().contains("writer slot is taken"), "{err}");
    Database::open_with_options(
        &path,
        OpenOptions {
            read_only: true,
            ..OpenOptions::default()
        },
    )
    .unwrap();
    drop(writers);
    remove_set(&path);
}

fn count(db: &mut Database, sql: &str) -> i64 {
    let mut statement = db.prepare(sql).unwrap();
    assert_eq!(statement.step().unwrap(), Step::Row);
    statement.column_i64(0).unwrap()
}

/// Skips on a native library built without CWAL.
#[test]
fn cwal_commits_a_transaction_across_main_and_a_bound_store() {
    let dir = temp_path("cwal-bound-dir");
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("main.zova");
    let store = dir.join("objects.zova");
    create_store(StoreRole::Object, &store).unwrap();
    // Bound before the switch; the set changes its members live below.
    create_plain(&path)
        .bind_store(StoreRole::Object, &store)
        .unwrap();
    let (kept, lost);
    {
        let mut db = Database::open(&path).unwrap();
        let members: Vec<_> = db
            .checkpoint(CheckpointMode::Passive)
            .unwrap()
            .iter()
            .map(|entry| entry.member)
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
        // The set admits several writers, and changes its members while
        // another handle has it open; that handle sees each change.
        {
            let mut other = Database::open(&path).unwrap();
            assert_eq!(
                db.bound_store(StoreRole::Object).unwrap().unwrap().path,
                store
            );
            db.unbind_store(StoreRole::Object).unwrap();
            assert!(other.bound_store(StoreRole::Object).unwrap().is_none());
            db.bind_store(StoreRole::Object, &store).unwrap();
            assert_eq!(
                other.bound_store(StoreRole::Object).unwrap().unwrap().path,
                store
            );
        }
        // A split with a read-only handle open: at its next read, the
        // reader sees the new store and the object moved into it.
        let split = dir.join("objects-split.zova");
        {
            let mut reader = Database::open_with_options(
                &path,
                OpenOptions {
                    read_only: true,
                    busy_timeout_ms: 0,
                },
            )
            .unwrap();
            db.unbind_store(StoreRole::Object).unwrap();
            assert!(reader.bound_store(StoreRole::Object).unwrap().is_none());
            let moved = db.put_object(b"moved by the split").unwrap();
            let counts = db.split_store(StoreRole::Object, &split).unwrap();
            assert_eq!(counts.objects, 1);
            assert_eq!(
                reader.bound_store(StoreRole::Object).unwrap().unwrap().path,
                split
            );
            assert!(reader.has_object(moved).unwrap());
        }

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
        db.set_commit_protocol(CommitProtocol::PlainWal).unwrap();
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
        let mut writer = create_plain(&path);
        writer.exec("create table t(x integer)").unwrap();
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

/// #296: a read-write open of a main file this process cannot write is a
/// read-only handle, with no status, and writes fail with `ReadOnly`.
#[cfg(unix)]
#[test]
fn a_read_write_open_of_a_main_file_it_cannot_write_is_read_only() {
    use std::os::unix::fs::PermissionsExt;
    let dir = temp_path("read-only-main-dir");
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("main.zova");
    {
        let mut db = Database::create(&path).unwrap();
        db.exec("create table t(x); insert into t values (1)")
            .unwrap();
        assert!(!db.is_read_only().unwrap());
    }
    {
        let db = SharedDatabase::open_with_options(
            &path,
            OpenOptions {
                read_only: true,
                ..OpenOptions::default()
            },
        )
        .unwrap();
        assert!(db.is_read_only().unwrap());
    }
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o444)).unwrap();
    // Permissions are no barrier to root.
    if std::fs::OpenOptions::new().write(true).open(&path).is_err() {
        let mut db = Database::open(&path).unwrap();
        assert!(db.is_read_only().unwrap());
        let err = db.exec("insert into t values (2)").unwrap_err();
        assert_eq!(err.status(), Some(Status::ReadOnly));
    }
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
    std::fs::remove_dir_all(&dir).unwrap();
}
