use std::path::PathBuf;
use zova::{
    create_store, Database, OpenOptions, SharedDatabase, SplitStoreCounts, Status, StoreRole,
    VectorCollectionOptions, VectorElementType, VectorMetric, VectorValues,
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
