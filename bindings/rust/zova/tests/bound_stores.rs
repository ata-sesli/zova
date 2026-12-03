use std::path::PathBuf;
use zova::{
    create_store, Database, OpenOptions, SharedDatabase, SplitStoreCounts, Status, StoreEntry,
    StoreKind, StoreRole, VectorCollectionOptions, VectorElementType, VectorMetric, VectorValues,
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
    let in_images = images.put_object(b"image bytes").unwrap();
    let in_default = db.put_object(b"default bytes").unwrap();
    assert!(!db.has_object(in_images).unwrap());
    assert!(!images.has_object(in_default).unwrap());
    assert!(images.has_object(in_images).unwrap());

    // The graph kind has no default store, and a view rejects other kinds.
    let err = db.create_graph("g").unwrap_err();
    assert_eq!(err.status(), Some(Status::BoundStoreNotFound));
    let err = images.create_graph("g").unwrap_err();
    assert_eq!(err.status(), Some(Status::Misuse));
    let err = images.exec("select 1").unwrap_err();
    assert_eq!(err.status(), Some(Status::Misuse));

    // Transaction calls on a view act on the parent.
    images.begin().unwrap();
    let rolled_back = images.put_object(b"rolled back").unwrap();
    db.rollback().unwrap();
    assert!(!images.has_object(rolled_back).unwrap());

    let mut social = db.store_view(StoreKind::Graph, "social").unwrap();
    social.create_graph("g").unwrap();
    let err = db.store_view(StoreKind::Graph, "missing").unwrap_err();
    assert_eq!(err.status(), Some(Status::BoundStoreNotFound));

    drop(images);
    db.unbind_named_store(StoreRole::Graph, "social").unwrap();
    let err = social.create_graph("h").unwrap_err();
    assert_eq!(err.status(), Some(Status::BoundStoreNotFound));
    // A view keeps its parent open.
    drop(db);
    let err = social.create_graph("h").unwrap_err();
    assert_eq!(err.status(), Some(Status::BoundStoreNotFound));
    drop(social);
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
