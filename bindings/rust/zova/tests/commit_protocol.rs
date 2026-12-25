use std::path::PathBuf;
use zova::{
    create_store, CheckpointMode, Database, OpenOptions, ProgressMember, SharedDatabase, Status,
    Step, StoreRole,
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

fn remove_set(path: &PathBuf) {
    for suffix in ["", "-wal", "-shm", "-journal"] {
        let mut name = path.clone().into_os_string();
        name.push(suffix);
        let _ = std::fs::remove_file(name);
    }
}

/// The 1.x fixture the packaged crate carries.
fn format_9_fixture() -> PathBuf {
    let mut fixture = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let packaged = fixture.join("tests/fixtures/format-9.zova");
    if packaged.is_file() {
        return packaged;
    }
    fixture.push("../../../tests/fixtures/format-9.zova");
    fixture
}

#[test]
fn a_1x_database_is_refused_with_migration_required_and_left_unchanged() {
    let path = temp_path("format-9");
    std::fs::copy(format_9_fixture(), &path).unwrap();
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
    let mut memory = Database::create_memory().unwrap();
    let rollback = memory.checkpoint(CheckpointMode::default()).unwrap();
    assert_eq!(rollback[0].member, ProgressMember::Main);
    assert_eq!(rollback[0].wal_frames, 0);

    let path = temp_path("checkpoint");
    let mut db = Database::create(&path).unwrap();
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
fn commit_set_statuses_have_their_stable_values_and_names() {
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
    assert_eq!(Status::BusySnapshot.raw(), 19);
    assert_eq!(Status::BusySnapshot.name(), "ZOVA_BUSY_SNAPSHOT");
}

/// Opens `path` and expects `status` with Zova's message for it.
#[cfg(unix)]
fn expect_open_status(path: &std::path::Path, status: Status, text: &str) {
    let err = Database::open(path).unwrap_err();
    assert_eq!(err.status(), Some(status));
    assert!(err.to_string().contains(text), "{err}");
}

#[cfg(unix)]
#[test]
fn cwal_reports_member_owned_and_needs_repair_with_messages() {
    let dir = temp_path("cwal-statuses-dir");
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("owned.zova");
    drop(Database::create(&path).unwrap());
    // A member with a second hard link is refused while the link exists.
    let alias = dir.join("alias.zova");
    std::fs::hard_link(&path, &alias).unwrap();
    expect_open_status(&path, Status::MemberOwned, "hard link");
    std::fs::remove_file(&alias).unwrap();

    // The CWAL flag in the header without CWAL's marker tables: a 1.x file
    // with CWAL's application id, in WAL mode.
    std::fs::copy(format_9_fixture(), &path).unwrap();
    {
        use std::os::unix::fs::FileExt;
        let file = std::fs::OpenOptions::new().write(true).open(&path).unwrap();
        file.write_all_at(&[2, 2], 18).unwrap();
        file.write_all_at(&1_514_362_673u32.to_be_bytes(), 68)
            .unwrap();
    }
    expect_open_status(&path, Status::CommitSetNeedsRepair, "zova salvage");
    std::fs::remove_dir_all(&dir).unwrap();
}

/// A CWAL set admits 64 read-write handles; the next read-write open fails
/// with Busy and the writer-slot message, and a read-only open still works.
#[test]
fn cwal_refuses_a_read_write_open_past_the_writer_slot_limit() {
    let path = temp_path("cwal-writer-limit");
    let mut writers = vec![Database::create(&path).unwrap()];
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
            .checkpoint(CheckpointMode::Passive)
            .unwrap()
            .iter()
            .map(|entry| entry.member)
            .collect();
        assert_eq!(members, [ProgressMember::Main, ProgressMember::ObjectStore]);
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
    }
    let mut db = Database::open(&path).unwrap();
    assert_eq!(count(&mut db, "select count(*) from rows"), 1);
    assert!(db.has_object(kept).unwrap());
    drop(db);
    std::fs::remove_dir_all(&dir).unwrap();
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
