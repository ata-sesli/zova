# Named bound stores

A Zova database can keep its objects, vectors and graphs in files of their own,
called **bound stores**, next to the main file. One database can have up to 30
of them, several of the same kind, each under a name. This page explains names,
where data lives, and how to reach one store.
[Optional Bound Stores](../README.md#optional-bound-object-vector-and-graph-stores)
in the README covers creating, splitting, moving and copying store files, and
[Bound stores](concurrency.md#bound-stores) covers transactions across them.

## Names

- A name has 1 to 32 characters of `a-z`, `0-9` and `_`, and starts with a
  letter. Any other name is an invalid argument.
- A name belongs to one kind: an object store and a vector store can both be
  called `images`.
- A call or command that gives no name means the store named `default`.
- Binding a kind and name that are already bound fails with
  `ZOVA_BOUND_STORE_EXISTS`. Unbind the store first.
- The name of a store does not come from its file. The file's own name must end in
  `.zova`; any other path fails with `ZOVA_NOT_ZOVA_PATH`.

## Where data lives

For each kind (objects, vectors, graphs) separately:

| Bound stores of the kind | A call on the database that names no store |
| --- | --- |
| None | uses the main file |
| One is named `default` | uses the `default` store |
| Only others | fails with `ZOVA_BOUND_STORE_NOT_FOUND` |

Every store other than `default` is reached through a **store view**. Key-value
entries always stay in the main file, and so do SQL tables, unless you create
one with a store's [schema name](#sql); see
[Saving a large table](saving-a-large-table.md).

The first store of a kind cannot be bound while the main file holds data of that
kind, because the data would no longer be visible. `split` creates the store and
moves the data into it instead.

## Store views

A view has the ordinary calls of one kind and applies them to one store. It uses
the database's own connection, so a transaction begun on the database covers the
writes of all its views. After the store is unbound, calls through its view fail
with `ZOVA_BOUND_STORE_NOT_FOUND`.

These examples bind a vector store as `images` and write one vector to it. The
store file was created before, with `zova vector-store create images.zova` or
the binding's create-store call.

### Zig

```zig
try db.bindNamedStore(.vector, "images", "/data/images.zova");
const images = try (try db.storeView(.vector, "images")).vectors();
try images.createVectorCollection("photos", .{ .dimensions = 2, .metric = .l2 });
try images.putVector("photos", "cat", .{ .f32 = &.{ 1.0, 0.0 } });
```

### C

```c
zova_database_bind_store_request bind = {
    .db = db,
    .member = ZOVA_PROGRESS_MEMBER_VECTOR_STORE,
    .path = "/data/images.zova",
    .name = "images", /* NULL means "default" */
};
zova_status status = zova_database_bind_store(&bind);

zova_database *images = NULL;
status = zova_database_store_view(db, ZOVA_PROGRESS_MEMBER_VECTOR_STORE, "images", &images);
/* pass images as the db of the vector calls */
zova_database_store_view_free(images); /* never zova_database_close */
```

### Rust

```rust
db.bind_named_store(StoreRole::Vector, "images", "/data/images.zova")?;
let mut view = db.store_view(StoreKind::Vector, "images")?;
let mut images = view.vectors()?;
images.create_vector_collection(
    "photos",
    VectorCollectionOptions {
        dimensions: 2,
        element_type: VectorElementType::F32,
        metric: VectorMetric::L2,
    },
)?;
images.put_vector("photos", "cat", VectorValues::F32(&[1.0, 0.0]))?;
```

### Python

```python
db.bind_store("vector", "/data/images.zova", name="images")
images = db.store("vectors", "images")
images.create_vector_collection(
    "photos",
    zova.VectorCollectionOptions(2, zova.VectorMetric.L2, zova.VectorElementType.F32),
)
images.put_vector("photos", "cat", zova.VectorElementType.F32, [1.0, 0.0])
```

### Go

```go
if err := db.BindNamedStore(zova.StoreRoleVector, "images", "/data/images.zova"); err != nil {
    return err
}
view, err := db.StoreView(zova.StoreRoleVector, "images")
if err != nil {
    return err
}
images, err := view.Vectors()
if err != nil {
    return err
}
err = images.CreateVectorCollection("photos", zova.VectorCollectionOptions{
    Dimensions:  2,
    ElementType: zova.VectorElementTypeF32,
    Metric:      zova.VectorMetricL2,
})
if err != nil {
    return err
}
return images.PutVector("photos", "cat", zova.VectorValues{
    ElementType: zova.VectorElementTypeF32,
    F32:         []float32{1, 0},
})
```

### JavaScript and TypeScript

```typescript
db.bindStore("vector", "/data/images.zova", "images");
const images = db.store("vectors", "images");
images.createVectorCollection("photos", { dimensions: 2, elementType: "f32", metric: "l2" });
images.putVector("photos", "cat", new Float32Array([1, 0]));
```

The browser package has no bound stores.

## Listing stores

| Surface | Every store | One store |
| --- | --- | --- |
| CLI | `zova info` | `zova vector-store info --name images main.zova` |
| Zig | `Database.listStores` | `Database.namedStoreInfo` |
| C | `zova_database_list_stores` | `zova_database_bound_store_info` |
| Rust | `list_stores` | `named_store` |
| Python | `list_stores()` | `bound_store(kind, name=...)` |
| Go | `ListStores` | `NamedStore` |
| JavaScript | `listStores()` | `boundStore(role, name)` |

Each entry has the store's kind, name, slot and path. The slot is a number from
1 to 30 that the store keeps while it is bound.

## CLI options

- `bind`, `unbind`, `info` and `split` take `--name <name>`.
- The commands that read objects, vectors and graphs (`objects`, `object`,
  `chunks`, `chunk`, `vectors`, `vector-collection`, `graphs`, `graph`,
  `graph-node`, `graph-neighbors`, `graph-walk`) take `--store <name>`.

```sh
zova vector-store bind --name images main.zova images.zova
zova vectors --store images main.zova
```

## SQL

SQLite attaches each store under a schema name:

| Store | Schema |
| --- | --- |
| `default` | `object_store`, `vector_store`, `graph_store` |
| any other | `object_store_<name>`, `vector_store_<name>`, `graph_store_<name>` |

Use these names for a `PRAGMA` on one store, for
[a table of your own in a store](saving-a-large-table.md), or to find the store in an error
message. The `_zova_*` tables inside are private.

The SQL helpers for vectors and graphs choose a store through their `store`
column, or a last argument of `zova_vector_distance`:

```sql
select vector_id, distance
from zova_vector_search
where collection = 'photos' and query_vector = ?1 and top_k = 10
  and store = 'images';

select node_id
from zova_graph_neighbors
where graph_name = 'g' and source_node_id = 'a' and direction = 'outgoing'
  and "limit" = 10 and store = 'social';

select zova_vector_distance('photos', 'cat', ?1, 'images');
```

Without `store` they follow the table under
[Where data lives](#where-data-lives). An unknown store is an SQL error.

## The limit of 30

SQLite can attach a fixed number of files to one connection, and Zova's builds
allow 30. Binding one more fails with `ZOVA_BOUND_STORE_LIMIT` and changes
nothing; unbind a store first. Every handle opens every store, so opening takes
longer with each one.
