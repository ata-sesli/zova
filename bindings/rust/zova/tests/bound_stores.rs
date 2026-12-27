use std::path::PathBuf;
use zova::{
    create_store, drop_lost_stores, relocate_stores, restore_backup, restore_backup_to_memory,
    BackupOptions, CompactOptions, Database, DropLostStoresOptions, LostStore, OpenOptions,
    PreparableScope, PreparedDecision, PreparedMember, PreparedOutcome, RestoreOptions,
    SharedDatabase, SplitStoreCounts, Status, Step, StoreEntry, StoreKind, StoreMove, StoreRole,
    VectorCollectionOptions, VectorElementType, VectorMetric, VectorValues, DEFAULT_STORE_NAME,
};

fn temp_dir(name: &str) -> PathBuf {
    let mut path = std::env::temp_dir();
    path.push(format!(
        "zova-rust-bound-{}-{}-{name}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    std::fs::create_dir_all(&path).unwrap();
    path
}

#[test]
fn create_bind_unbind_and_report_an_object_store() {
    let dir = temp_dir("object");
    let main = dir.join("main.zova");
    let store = dir.join("objects.zova");

    let err = create_store(StoreRole::Object, dir.join("objects.db")).unwrap_err();
    assert_eq!(err.status(), Some(Status::NotZovaPath));
    create_store(StoreRole::Object, &store).unwrap();
    let err = create_store(StoreRole::Object, &store).unwrap_err();
    assert_eq!(err.status(), Some(Status::DestinationExists));
    assert!(matches!(
        err,
        zova::Error::Zova {
            message: Some(_),
            ..
        }
    ));
    let vectors = dir.join("vectors.zova");
    create_store(StoreRole::Vector, &vectors).unwrap();

    let mut db = Database::create(&main).unwrap();
    assert_eq!(db.bound_store(StoreRole::Object).unwrap(), None);
    // A store of another role is refused.
    let err = db.bind_store(StoreRole::Object, &vectors).unwrap_err();
    assert_eq!(err.status(), Some(Status::NotZovaDatabase));

    db.bind_store(StoreRole::Object, &store).unwrap();
    let id = db.put_object(b"bound bytes").unwrap();
    let info = db.bound_store(StoreRole::Object).unwrap().unwrap();
    assert_eq!(info.path, store);
    assert_eq!(info.store_id.len(), 64);
    assert_eq!(info.bound_set_id.len(), 64);

    db.begin().unwrap();
    let err = db.unbind_store(StoreRole::Object).unwrap_err();
    assert_eq!(err.status(), Some(Status::ObjectTransactionActive));
    db.rollback().unwrap();

    db.unbind_store(StoreRole::Object).unwrap();
    let err = db.get_object(id).unwrap_err();
    assert_eq!(err.status(), Some(Status::ObjectNotFound));
    let err = db.unbind_store(StoreRole::Object).unwrap_err();
    assert_eq!(err.status(), Some(Status::BoundStoreNotFound));
    db.bind_store(StoreRole::Object, &store).unwrap();
    assert_eq!(db.get_object(id).unwrap(), b"bound bytes");
    drop(db);

    let mut reader = Database::open_with_options(
        &main,
        OpenOptions {
            read_only: true,
            busy_timeout_ms: 0,
        },
    )
    .unwrap();
    assert_eq!(
        reader.bound_store(StoreRole::Object).unwrap().unwrap().path,
        store
    );
    let err = reader.unbind_store(StoreRole::Object).unwrap_err();
    assert_eq!(err.status(), Some(Status::ReadOnly));
    drop(reader);

    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn relocate_stores_opens_a_set_whose_store_file_was_moved() {
    let dir = temp_dir("relocate");
    let main = dir.join("main.zova");
    let old = dir.join("images.zova");
    let new = dir.join("moved.zova");
    create_store(StoreRole::Object, &old).unwrap();
    let mut db = Database::create(&main).unwrap();
    db.bind_named_store(StoreRole::Object, "images", &old)
        .unwrap();
    drop(db);
    std::fs::rename(&old, &new).unwrap();
    let err = Database::open(&main).err().unwrap();
    assert_eq!(err.status(), Some(Status::NotZovaDatabase));

    let moved = StoreMove {
        role: StoreRole::Object,
        name: "images",
        path: &new,
    };
    let wrong = StoreMove {
        name: "other",
        ..moved
    };
    let err = relocate_stores(&main, &[wrong], 0).unwrap_err();
    assert_eq!(err.status(), Some(Status::BoundStoreNotFound));
    let err = relocate_stores(&main, &[], 0).unwrap_err();
    assert_eq!(err.status(), Some(Status::InvalidArgument));
    assert_eq!(relocate_stores(&main, &[moved], 0).unwrap(), [0usize; 0]);

    let mut db = Database::open(&main).unwrap();
    let info = db.named_store(StoreRole::Object, "images").unwrap();
    assert_eq!(info.unwrap().path, new);
    drop(db);
    // Another modification time than the last close recorded.
    let file = std::fs::File::options().write(true).open(&new).unwrap();
    file.set_modified(std::time::UNIX_EPOCH).unwrap();
    drop(file);
    std::fs::rename(&new, &old).unwrap();
    let back = StoreMove {
        path: &old,
        ..moved
    };
    assert_eq!(relocate_stores(&main, &[back], 0).unwrap(), [0]);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn drop_lost_stores_opens_a_set_without_the_lost_store() {
    let dir = temp_dir("drop-lost");
    let main = dir.join("main.zova");
    let images = dir.join("images.zova");
    let vectors = dir.join("vectors.zova");
    create_store(StoreRole::Object, &images).unwrap();
    create_store(StoreRole::Vector, &vectors).unwrap();
    let mut db = Database::create(&main).unwrap();
    db.bind_named_store(StoreRole::Object, "images", &images)
        .unwrap();
    db.bind_store(StoreRole::Vector, &vectors).unwrap();
    drop(db);

    let lost = LostStore {
        role: StoreRole::Object,
        name: "images",
    };
    let confirmed = DropLostStoresOptions {
        confirm_data_loss: true,
        ..Default::default()
    };
    let err = drop_lost_stores(&main, &[lost], confirmed).unwrap_err();
    assert_eq!(err.status(), Some(Status::BoundStoreExists));
    std::fs::remove_file(&images).unwrap();
    let err = Database::open(&main).err().unwrap();
    assert_eq!(err.status(), Some(Status::NotZovaDatabase));

    let err = drop_lost_stores(&main, &[lost], Default::default()).unwrap_err();
    assert_eq!(err.status(), Some(Status::InvalidArgument));
    let err = drop_lost_stores(&main, &[], confirmed).unwrap_err();
    assert_eq!(err.status(), Some(Status::InvalidArgument));
    let dropped = drop_lost_stores(&main, &[lost], confirmed).unwrap();
    assert_eq!(dropped.unproven, []);
    assert_eq!(dropped.stores.len(), 1);
    assert_eq!(dropped.stores[0].role, StoreRole::Object);
    assert_eq!(dropped.stores[0].name, "images");
    assert_eq!(dropped.stores[0].path, images);
    let err = drop_lost_stores(&main, &[lost], confirmed).unwrap_err();
    assert_eq!(err.status(), Some(Status::BoundStoreNotFound));

    let mut db = Database::open(&main).unwrap();
    let left = db.list_stores().unwrap();
    assert_eq!(left.len(), 1);
    assert_eq!(left[0].path, vectors);
    drop(db);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn drop_lost_stores_resolves_a_prepared_transaction_and_moves_a_store() {
    let dir = temp_dir("drop-lost-options");
    let main = dir.join("main.zova");
    let images = dir.join("images.zova");
    let vectors = dir.join("vectors.zova");
    let moved = dir.join("moved.zova");
    create_store(StoreRole::Object, &images).unwrap();
    create_store(StoreRole::Vector, &vectors).unwrap();
    let mut db = Database::create(&main).unwrap();
    db.exec("create table t(v)").unwrap();
    db.bind_store(StoreRole::Object, &images).unwrap();
    db.bind_store(StoreRole::Vector, &vectors).unwrap();
    db.begin_preparable(&PreparableScope {
        reads: vec![],
        writes: vec![PreparedMember::Main],
    })
    .unwrap();
    db.exec("insert into t values(1)").unwrap();
    let xid = [7; 16];
    db.prepare_transaction(&xid).unwrap();
    drop(db);
    std::fs::remove_file(&images).unwrap();
    std::fs::rename(&vectors, &moved).unwrap();

    let lost = LostStore {
        role: StoreRole::Object,
        name: DEFAULT_STORE_NAME,
    };
    let moves = [StoreMove {
        role: StoreRole::Vector,
        name: DEFAULT_STORE_NAME,
        path: &moved,
    }];
    let mut options = DropLostStoresOptions {
        confirm_data_loss: true,
        moves: &moves,
        ..Default::default()
    };
    let err = drop_lost_stores(&main, &[lost], options).unwrap_err();
    assert_eq!(err.status(), Some(Status::Busy));
    let decided = [(xid, PreparedDecision::Commit)];
    options.prepared = &decided;
    let dropped = drop_lost_stores(&main, &[lost], options).unwrap();
    assert_eq!(dropped.stores.len(), 1);
    assert_eq!(dropped.unproven, []);

    let mut db = Database::open(&main).unwrap();
    assert_eq!(db.list_stores().unwrap()[0].path, moved);
    assert_eq!(
        db.prepared_outcome(&xid).unwrap(),
        PreparedOutcome::Committed
    );
    let mut rows = db.prepare("select count(*) from t").unwrap();
    assert_eq!(rows.step().unwrap(), Step::Row);
    assert_eq!(rows.column_i64(0).unwrap(), 1);
    drop(rows);
    drop(db);
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn split_moves_vectors_into_a_new_store() {
    let dir = temp_dir("split");
    let main = dir.join("main.zova");
    let store = dir.join("vectors.zova");

    let mut db = Database::create(&main).unwrap();
    db.create_vector_collection(
        "docs",
        VectorCollectionOptions {
            dimensions: 2,
            metric: VectorMetric::L2,
            element_type: VectorElementType::F32,
        },
    )
    .unwrap();
    db.put_vector("docs", "a", VectorValues::F32(&[1.0, 0.0]))
        .unwrap();

    let counts = db.split_store(StoreRole::Vector, &store).unwrap();
    assert_eq!(
        counts,
        SplitStoreCounts {
            vector_collections: 1,
            vectors: 1,
            ..SplitStoreCounts::default()
        }
    );
    assert_eq!(
        db.bound_store(StoreRole::Vector).unwrap().unwrap().path,
        store
    );
    assert!(db.has_vector_collection("docs").unwrap());
    let err = db
        .split_store(StoreRole::Vector, dir.join("again.zova"))
        .unwrap_err();
    assert_eq!(err.status(), Some(Status::BoundStoreExists));
    drop(db);

    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn shared_handles_manage_graph_stores() {
    let dir = temp_dir("shared");
    let main = dir.join("main.zova");
    let store = dir.join("graphs.zova");
    create_store(StoreRole::Graph, &store).unwrap();

    let db = SharedDatabase::create(&main).unwrap();
    // A live object writer keeps the object store from changing.
    let writer = db.object_writer().unwrap();
    let err = db
        .split_store(StoreRole::Object, dir.join("objects.zova"))
        .unwrap_err();
    assert_eq!(err.status(), Some(Status::Misuse));
    drop(writer);
    db.bind_store(StoreRole::Graph, &store).unwrap();
    assert_eq!(
        db.bound_store(StoreRole::Graph).unwrap().unwrap().path,
        store
    );
    db.unbind_store(StoreRole::Graph).unwrap();
    assert_eq!(db.bound_store(StoreRole::Graph).unwrap(), None);
    let counts = db
        .split_store(StoreRole::Graph, dir.join("split.zova"))
        .unwrap();
    assert_eq!(counts, SplitStoreCounts::default());
    drop(db);

    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn named_stores_are_listed_and_reached_through_views() {
    let dir = temp_dir("named");
    let mut db = Database::create(dir.join("main.zova")).unwrap();
    let objects_a = dir.join("objects-a.zova");
    let objects_b = dir.join("objects-b.zova");
    let graphs = dir.join("graphs.zova");
    create_store(StoreRole::Object, &objects_a).unwrap();
    create_store(StoreRole::Object, &objects_b).unwrap();
    create_store(StoreRole::Graph, &graphs).unwrap();

    let err = db
        .bind_named_store(StoreRole::Object, "Bad-Name", &objects_a)
        .unwrap_err();
    assert_eq!(err.status(), Some(Status::InvalidArgument));
    db.bind_named_store(StoreRole::Object, "images", &objects_a)
        .unwrap();
    db.bind_store(StoreRole::Object, &objects_b).unwrap();
    db.bind_named_store(StoreRole::Graph, "social", &graphs)
        .unwrap();
    let err = db
        .bind_named_store(StoreRole::Object, "images", &objects_b)
        .unwrap_err();
    assert_eq!(err.status(), Some(Status::BoundStoreExists));

    assert_eq!(
        db.list_stores().unwrap(),
        vec![
            StoreEntry {
                role: StoreRole::Object,
                name: "images".into(),
                slot: 1,
                path: objects_a.clone(),
            },
            StoreEntry {
                role: StoreRole::Object,
                name: zova::DEFAULT_STORE_NAME.into(),
                slot: 2,
                path: objects_b.clone(),
            },
            StoreEntry {
                role: StoreRole::Graph,
                name: "social".into(),
                slot: 3,
                path: graphs.clone(),
            },
        ]
    );
    let info = db
        .named_store(StoreRole::Object, "images")
        .unwrap()
        .unwrap();
    assert_eq!(info.path, objects_a);

    let mut images = db.store_view(StoreKind::Object, "images").unwrap();
    assert_eq!(images.kind(), StoreKind::Object);
    let in_images = images
        .objects()
        .unwrap()
        .put_object(b"image bytes")
        .unwrap();
    assert!(images.objects().unwrap().has_object(in_images).unwrap());
    drop(images);
    let in_default = db.put_object(b"default bytes").unwrap();
    assert!(!db.has_object(in_images).unwrap());
    let mut images = db.store_view(StoreKind::Object, "images").unwrap();
    assert!(!images.objects().unwrap().has_object(in_default).unwrap());

    // A view gives only its store's kind of calls.
    let err = images.graphs().unwrap_err();
    assert_eq!(err.status(), Some(Status::Misuse));
    let err = images.vectors().unwrap_err();
    assert_eq!(err.status(), Some(Status::Misuse));

    // Transaction calls on a view act on the database.
    images.begin().unwrap();
    let rolled_back = images
        .objects()
        .unwrap()
        .put_object(b"rolled back")
        .unwrap();
    images.rollback().unwrap();
    assert!(!images.objects().unwrap().has_object(rolled_back).unwrap());
    drop(images);

    // The graph kind has no default store.
    let err = db.create_graph("g").unwrap_err();
    assert_eq!(err.status(), Some(Status::BoundStoreNotFound));
    let err = db.store_view(StoreKind::Graph, "missing").unwrap_err();
    assert_eq!(err.status(), Some(Status::BoundStoreNotFound));
    let mut social = db.store_view(StoreKind::Graph, "social").unwrap();
    social.graphs().unwrap().create_graph("g").unwrap();
    let err = social.objects().unwrap_err();
    assert_eq!(err.status(), Some(Status::Misuse));
    drop(social);

    db.unbind_named_store(StoreRole::Graph, "social").unwrap();
    let err = db.store_view(StoreKind::Graph, "social").unwrap_err();
    assert_eq!(err.status(), Some(Status::BoundStoreNotFound));
    drop(db);

    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn a_view_fails_after_its_store_is_unbound() {
    let dir = temp_dir("unbound-view");
    let graphs = dir.join("graphs.zova");
    create_store(StoreRole::Graph, &graphs).unwrap();
    // A borrowed view keeps its database from unbinding; a shared view does not.
    let db = SharedDatabase::create(dir.join("main.zova")).unwrap();
    db.bind_named_store(StoreRole::Graph, "social", &graphs)
        .unwrap();
    let social = db.store_view(StoreKind::Graph, "social").unwrap();
    social.create_graph("g").unwrap();
    db.unbind_named_store(StoreRole::Graph, "social").unwrap();
    let err = social.create_graph("h").unwrap_err();
    assert_eq!(err.status(), Some(Status::BoundStoreNotFound));
    drop(db);
    // The view keeps the shared handle open.
    let err = social.create_graph("h").unwrap_err();
    assert_eq!(err.status(), Some(Status::BoundStoreNotFound));
    drop(social);

    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn a_bind_with_every_slot_taken_fails_with_bound_store_limit() {
    let dir = temp_dir("slot-limit");
    let mut db = Database::create(dir.join("main.zova")).unwrap();
    for index in 0..31 {
        create_store(StoreRole::Object, dir.join(format!("s{index}.zova"))).unwrap();
    }
    for index in 0..30 {
        db.bind_named_store(
            StoreRole::Object,
            &format!("s{index}"),
            dir.join(format!("s{index}.zova")),
        )
        .unwrap();
    }
    let err = db
        .bind_named_store(StoreRole::Object, "s30", dir.join("s30.zova"))
        .unwrap_err();
    assert_eq!(err.status(), Some(Status::BoundStoreLimit));
    assert!(err.to_string().contains("30 stores"), "{err}");
    drop(db);

    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn one_transaction_spans_main_and_two_vector_stores() {
    let dir = temp_dir("view-transaction");
    let images = dir.join("vectors-images.zova");
    let text = dir.join("vectors-text.zova");
    create_store(StoreRole::Vector, &images).unwrap();
    create_store(StoreRole::Vector, &text).unwrap();
    let mut db = Database::create(dir.join("main.zova")).unwrap();
    db.bind_named_store(StoreRole::Vector, "images", &images)
        .unwrap();
    db.bind_named_store(StoreRole::Vector, "text", &text)
        .unwrap();
    db.exec("create table notes(body text)").unwrap();
    let options = VectorCollectionOptions {
        dimensions: 2,
        element_type: VectorElementType::F32,
        metric: VectorMetric::L2,
    };
    {
        let mut images = db.store_view(StoreKind::Vector, "images").unwrap();
        let mut text = db.store_view(StoreKind::Vector, "text").unwrap();
        images
            .vectors()
            .unwrap()
            .create_vector_collection("c", options)
            .unwrap();
        text.vectors()
            .unwrap()
            .create_vector_collection("c", options)
            .unwrap();
    }

    let write = |db: &mut Database, id: &str| {
        db.exec(&format!("insert into notes values ('{id}')"))
            .unwrap();
        let mut images = db.store_view(StoreKind::Vector, "images").unwrap();
        let mut text = db.store_view(StoreKind::Vector, "text").unwrap();
        let values = VectorValues::F32(&[1.0, 2.0]);
        images
            .vectors()
            .unwrap()
            .put_vector("c", id, values)
            .unwrap();
        text.vectors().unwrap().put_vector("c", id, values).unwrap();
    };
    let present = |db: &mut Database, id: &str| {
        let mut count = db
            .prepare(&format!("select count(*) from notes where body = '{id}'"))
            .unwrap();
        assert_eq!(count.step().unwrap(), Step::Row);
        let notes = count.column_i64(0).unwrap();
        drop(count);
        let mut images = db.store_view(StoreKind::Vector, "images").unwrap();
        let mut text = db.store_view(StoreKind::Vector, "text").unwrap();
        let in_images = images.vectors().unwrap().has_vector("c", id).unwrap();
        let in_text = text.vectors().unwrap().has_vector("c", id).unwrap();
        (notes == 1, in_images, in_text)
    };

    db.begin().unwrap();
    write(&mut db, "kept");
    db.commit().unwrap();
    assert_eq!(present(&mut db, "kept"), (true, true, true));

    db.begin().unwrap();
    write(&mut db, "dropped");
    db.rollback().unwrap();
    assert_eq!(present(&mut db, "dropped"), (false, false, false));
    drop(db);

    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn shared_handles_reach_named_stores_through_views() {
    let dir = temp_dir("shared-named");
    let vectors = dir.join("vectors-images.zova");
    create_store(StoreRole::Vector, &vectors).unwrap();

    let db = SharedDatabase::create(dir.join("main.zova")).unwrap();
    db.bind_named_store(StoreRole::Vector, "images", &vectors)
        .unwrap();
    assert_eq!(
        db.named_store(StoreRole::Vector, "images")
            .unwrap()
            .unwrap()
            .path,
        vectors
    );
    assert_eq!(db.list_stores().unwrap().len(), 1);
    let options = VectorCollectionOptions {
        dimensions: 2,
        element_type: VectorElementType::F32,
        metric: VectorMetric::L2,
    };
    // No default vector store: unnamed vector calls have nowhere to go.
    let err = db.create_vector_collection("c", options).unwrap_err();
    assert_eq!(err.status(), Some(Status::BoundStoreNotFound));

    let images = db.store_view(StoreKind::Vector, "images").unwrap();
    let worker = {
        let images = images.clone();
        std::thread::spawn(move || images.create_vector_collection("c", options))
    };
    worker.join().unwrap().unwrap();
    images
        .put_vector("c", "a", VectorValues::F32(&[1.0, 2.0]))
        .unwrap();
    let err = images.exec("select 1").unwrap_err();
    assert_eq!(err.status(), Some(Status::Misuse));

    drop(db);
    // The view keeps the shared handle open.
    assert_eq!(images.get_vector("c", "a").unwrap().id, "a");
    drop(images);

    std::fs::remove_dir_all(&dir).unwrap();
}

fn ledger_rows(path: &std::path::Path) -> i64 {
    let mut db = Database::open(path).unwrap();
    let mut statement = db
        .prepare("select sum(request) from vector_store.ledger")
        .unwrap();
    assert_eq!(statement.step().unwrap(), Step::Row);
    statement.column_i64(0).unwrap()
}

/// An all-`default` set whose store file holds an application table: the
/// single-file copy refuses with `Misuse` naming the store and table, and
/// `store_files` keeps the table (#574).
#[test]
fn store_files_keeps_an_application_table_in_an_all_default_set() {
    let dir = temp_dir("store-files");
    let main = dir.join("main.zova");
    let vectors = dir.join("vectors.zova");
    let inline = dir.join("inline.zova");
    let backup = dir.join("backup.zova");
    let compact = dir.join("compact.zova");
    let restored = dir.join("restored.zova");
    create_store(StoreRole::Vector, &vectors).unwrap();
    let mut db = Database::create(&main).unwrap();
    db.bind_store(StoreRole::Vector, &vectors).unwrap();
    db.exec("create table vector_store.ledger (request integer primary key)")
        .unwrap();
    db.exec("insert into vector_store.ledger values (3), (4)")
        .unwrap();

    let err = db.backup_to(&inline, BackupOptions::default()).unwrap_err();
    assert_eq!(err.status(), Some(Status::Misuse));
    match &err {
        zova::Error::Zova {
            message: Some(message),
            ..
        } => assert!(message.contains("ledger"), "{message}"),
        other => panic!("unexpected error {other:?}"),
    }
    let err = db
        .compact_to(&inline, CompactOptions::default())
        .unwrap_err();
    assert_eq!(err.status(), Some(Status::Misuse));
    assert!(!inline.exists());

    db.backup_to(
        &backup,
        BackupOptions {
            store_files: true,
            ..BackupOptions::default()
        },
    )
    .unwrap();
    db.compact_to(
        &compact,
        CompactOptions {
            store_files: true,
            ..CompactOptions::default()
        },
    )
    .unwrap();
    let err = restore_backup(&backup, &inline, RestoreOptions::default()).unwrap_err();
    assert_eq!(err.status(), Some(Status::Misuse));
    assert!(!inline.exists());
    restore_backup(
        &backup,
        &restored,
        RestoreOptions {
            store_files: true,
            ..RestoreOptions::default()
        },
    )
    .unwrap();
    let err = restore_backup_to_memory(&backup, RestoreOptions::default()).unwrap_err();
    assert_eq!(err.status(), Some(Status::Misuse));
    let err = restore_backup_to_memory(
        &backup,
        RestoreOptions {
            store_files: true,
            ..RestoreOptions::default()
        },
    )
    .unwrap_err();
    assert_eq!(err.status(), Some(Status::InvalidArgument));

    for copy in [&backup, &compact, &restored] {
        let stem = copy.to_str().unwrap().strip_suffix(".zova").unwrap();
        assert!(std::path::Path::new(&format!("{stem}.vectors.default.zova")).exists());
        assert_eq!(ledger_rows(copy), 7);
    }
    drop(db);
    let _ = std::fs::remove_dir_all(dir);
}
