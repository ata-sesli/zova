import os
import runpy
from pathlib import Path

import pytest

import zova


def _status(call):
    with pytest.raises(zova.ZovaError) as exc:
        call()
    return exc.value.status_name


def test_create_bind_unbind_and_report_an_object_store(tmp_path):
    main = str(tmp_path / "main.zova")
    store = str(tmp_path / "objects.zova")
    vectors = str(tmp_path / "vectors.zova")

    assert _status(lambda: zova.create_store("object", str(tmp_path / "x.db"))) == "ZOVA_NOT_ZOVA_PATH"
    zova.create_store("object", store)
    assert _status(lambda: zova.create_store("object", store)) == "ZOVA_DESTINATION_EXISTS"
    zova.create_store("vector", vectors)
    with pytest.raises(ValueError):
        zova.create_store("table", str(tmp_path / "t.zova"))

    with zova.Database.create(main) as db:
        assert db.bound_store("object") is None
        assert _status(lambda: db.bind_store("object", vectors)) == "ZOVA_NOT_ZOVA_DATABASE"

        db.bind_store("object", store)
        object_id = db.put_object(b"bound bytes")
        info = db.bound_store("object")
        assert isinstance(info, zova.BoundStoreInfo)
        assert info.path == store
        assert len(info.store_id) == 64
        assert len(info.bound_set_id) == 64
        assert "BoundStoreInfo(path=" in repr(info)

        writer = db.object_writer()
        assert _status(lambda: db.unbind_store("object")) == "ZOVA_MISUSE"
        writer.cancel()

        db.begin()
        assert _status(lambda: db.unbind_store("object")) == "ZOVA_OBJECT_TRANSACTION_ACTIVE"
        db.rollback()

        db.unbind_store("object")
        assert not db.has_object(object_id)
        assert _status(lambda: db.unbind_store("object")) == "ZOVA_BOUND_STORE_NOT_FOUND"
        db.bind_store("object", store)
        assert db.get_object(object_id) == b"bound bytes"

    with zova.Database.open(main, read_only=True) as reader:
        assert reader.bound_store("object").path == store
        assert _status(lambda: reader.unbind_store("object")) == "ZOVA_READ_ONLY"


def test_split_moves_objects_into_a_new_store(tmp_path):
    main = str(tmp_path / "main.zova")
    store = str(tmp_path / "objects.zova")
    with zova.Database.create(main) as db:
        object_id = db.put_object(b"moved")
        counts = db.split_store("object", store)
        assert isinstance(counts, zova.SplitStoreCounts)
        assert counts.objects == 1
        assert counts.chunks >= 1
        assert (counts.vectors, counts.nodes, counts.edges) == (0, 0, 0)
        assert db.bound_store("object").path == store
        assert db.get_object(object_id) == b"moved"
        again = str(tmp_path / "again.zova")
        assert _status(lambda: db.split_store("object", again)) == "ZOVA_BOUND_STORE_EXISTS"


def test_named_stores_are_listed_and_reached_through_store_views(tmp_path):
    main = str(tmp_path / "main.zova")
    objects_a = str(tmp_path / "objects-a.zova")
    objects_b = str(tmp_path / "objects-b.zova")
    graphs = str(tmp_path / "graphs.zova")
    zova.create_store("object", objects_a)
    zova.create_store("object", objects_b)
    zova.create_store("graph", graphs)

    with zova.Database.create(main) as db:
        assert _status(lambda: db.bind_store("object", objects_a, name="Bad-Name")) == "ZOVA_INVALID_ARGUMENT"
        db.bind_store("object", objects_a, name="images")
        db.bind_store("object", objects_b)
        db.bind_store("graph", graphs, name="social")
        assert _status(lambda: db.bind_store("object", objects_b, name="images")) == "ZOVA_BOUND_STORE_EXISTS"

        stores = db.list_stores()
        assert [(s.role, s.name, s.slot, s.path) for s in stores] == [
            ("object", "images", 1, objects_a),
            ("object", "default", 2, objects_b),
            ("graph", "social", 3, graphs),
        ]
        assert isinstance(stores[0], zova.StoreEntry)
        assert "StoreEntry(role='object'" in repr(stores[0])
        # The slot tells the two object stores apart in per-member results.
        for members in (db.checkpoint(), db.reclaim_space()):
            assert [(m.member, m.slot) for m in members] == [
                ("main", 0),
                ("object_store", 1),
                ("object_store", 2),
                ("graph_store", 3),
            ]
            assert "member='object_store', slot=2," in repr(members[2])
        assert db.bound_store("object", name="images").path == objects_a

        images = db.store("objects", "images")
        in_images = images.put_object(b"image bytes")
        in_default = db.put_object(b"default bytes")
        assert not db.has_object(in_images)
        assert not images.has_object(in_default)
        assert images.has_object(in_images)

        assert isinstance(images, zova.ObjectStoreView)
        assert images.kind == "objects"
        assert _status(lambda: db.create_graph("g")) == "ZOVA_BOUND_STORE_NOT_FOUND"
        # A view has only its kind's calls.
        for name in ("create_graph", "put_vector", "exec", "kv_put", "store"):
            assert not hasattr(images, name)
        assert "put_object" in dir(images)
        assert "create_graph" not in dir(images)

        images.begin()
        rolled_back = images.put_object(b"rolled back")
        db.rollback()
        assert not images.has_object(rolled_back)

        social = db.store("graphs", "social")
        assert isinstance(social, zova.GraphStoreView)
        social.create_graph("g")
        assert not hasattr(social, "put_object")
        assert _status(lambda: db.store("graphs", "missing")) == "ZOVA_BOUND_STORE_NOT_FOUND"
        images.close()
        db.unbind_store("graph", name="social")
        assert _status(lambda: social.create_graph("h")) == "ZOVA_BOUND_STORE_NOT_FOUND"
        social.close()


def test_one_transaction_spans_main_and_two_vector_stores(tmp_path):
    main = str(tmp_path / "main.zova")
    images_path = str(tmp_path / "vectors-images.zova")
    text_path = str(tmp_path / "vectors-text.zova")
    zova.create_store("vector", images_path)
    zova.create_store("vector", text_path)

    with zova.Database.create(main) as db:
        db.bind_store("vector", images_path, name="images")
        db.bind_store("vector", text_path, name="text")
        db.exec("create table notes(body text)")
        images = db.store("vectors", "images")
        text = db.store("vectors", "text")
        assert isinstance(images, zova.VectorStoreView)
        assert not hasattr(images, "put_object")
        options = zova.VectorCollectionOptions(2, zova.VectorMetric.L2, zova.VectorElementType.F32)
        images.create_vector_collection("c", options)
        text.create_vector_collection("c", options)

        def write(vector_id):
            db.exec(f"insert into notes values ('{vector_id}')")
            images.put_vector("c", vector_id, zova.VectorElementType.F32, [1.0, 2.0])
            text.put_vector("c", vector_id, zova.VectorElementType.F32, [1.0, 2.0])

        def present(vector_id):
            with db.prepare(f"select count(*) from notes where body = '{vector_id}'") as count:
                count.step()
                notes = count.column_int(0)
            return (notes == 1, images.has_vector("c", vector_id), text.has_vector("c", vector_id))

        images.begin()
        write("kept")
        text.commit()
        assert present("kept") == (True, True, True)

        db.begin()
        write("dropped")
        images.rollback()
        assert present("dropped") == (False, False, False)
        images.close()
        text.close()


def test_a_bind_with_every_slot_taken_fails_with_bound_store_limit(tmp_path):
    stores = [str(tmp_path / f"s{index}.zova") for index in range(31)]
    for store in stores:
        zova.create_store("object", store)
    with zova.Database.create(str(tmp_path / "main.zova")) as db:
        for index, store in enumerate(stores[:30]):
            db.bind_store("object", store, name=f"s{index}")
        with pytest.raises(zova.ZovaError) as exc:
            db.bind_store("object", stores[30], name="s30")
        assert exc.value.status_name == "ZOVA_BOUND_STORE_LIMIT"
        assert "30 stores" in str(exc.value)


def test_store_files_keeps_an_application_table_in_an_all_default_set(tmp_path):
    # An all-default set copies into one file, which would drop a table Zova
    # does not own in a store file: the copy refuses it, and store_files
    # copies each store into its own file instead (#574).
    main = str(tmp_path / "main.zova")
    vectors = str(tmp_path / "vectors.zova")
    inline = str(tmp_path / "inline.zova")
    backup = str(tmp_path / "backup.zova")
    compact = str(tmp_path / "compact.zova")
    restored = str(tmp_path / "restored.zova")
    zova.create_store("vector", vectors)
    with zova.Database.create(main) as db:
        db.bind_store("vector", vectors)
        db.exec("create table vector_store.ledger (request integer primary key)")
        db.exec("insert into vector_store.ledger values (5), (6)")

        with pytest.raises(zova.ZovaError) as exc:
            db.backup_to(inline)
        assert exc.value.status_name == "ZOVA_MISUSE"
        assert "ledger" in str(exc.value)
        assert _status(lambda: db.compact_to(inline)) == "ZOVA_MISUSE"
        assert not (tmp_path / "inline.zova").exists()

        db.backup_to(backup, store_files=True)
        db.compact_to(compact, store_files=True)

    assert _status(lambda: zova.restore_backup(backup, inline)) == "ZOVA_MISUSE"
    assert not (tmp_path / "inline.zova").exists()
    zova.restore_backup(backup, restored, store_files=True)
    assert _status(lambda: zova.restore_backup_to_memory(backup)) == "ZOVA_MISUSE"

    for name in ("backup", "compact", "restored"):
        assert (tmp_path / f"{name}.vectors.default.zova").exists()
        with zova.Database.open(str(tmp_path / f"{name}.zova")) as copy:
            with copy.prepare("select sum(request) from vector_store.ledger") as stmt:
                assert stmt.step() == zova.Step.ROW
                assert stmt.column_int(0) == 11


def test_relocate_stores_opens_a_set_whose_store_file_was_moved(tmp_path):
    main = str(tmp_path / "main.zova")
    old = str(tmp_path / "images.zova")
    new = str(tmp_path / "moved.zova")
    zova.create_store("object", old)
    with zova.Database.create(main) as db:
        db.bind_store("object", old, name="images")
    os.rename(old, new)
    assert _status(lambda: zova.Database.open(main)) == "ZOVA_NOT_ZOVA_DATABASE"

    assert _status(lambda: zova.relocate_stores(main, [("object", "other", new)])) == "ZOVA_BOUND_STORE_NOT_FOUND"
    assert _status(lambda: zova.relocate_stores(main, [])) == "ZOVA_INVALID_ARGUMENT"
    with pytest.raises(ValueError):
        zova.relocate_stores(main, [("table", "images", new)])
    assert zova.relocate_stores(main, [("object", "images", new)]) == []
    with zova.Database.open(main) as db:
        assert db.bound_store("object", name="images").path == new

    # Another modification time than the last close recorded.
    os.utime(new, (1, 1))
    os.rename(new, old)
    assert zova.relocate_stores(main, [("object", "images", old)], busy_timeout_ms=10) == [0]


def test_drop_lost_stores_opens_a_set_without_the_lost_store(tmp_path):
    main = str(tmp_path / "main.zova")
    images = str(tmp_path / "images.zova")
    vectors = str(tmp_path / "vectors.zova")
    zova.create_store("object", images)
    zova.create_store("vector", vectors)
    with zova.Database.create(main) as db:
        db.bind_store("object", images, name="images")
        db.bind_store("vector", vectors)

    def drop(stores=(("object", "images"),), **options):
        return zova.drop_lost_stores(main, list(stores), **options)

    assert _status(lambda: drop(confirm_data_loss=True)) == "ZOVA_BOUND_STORE_EXISTS"
    os.remove(images)
    assert _status(lambda: zova.Database.open(main)) == "ZOVA_NOT_ZOVA_DATABASE"
    assert _status(drop) == "ZOVA_INVALID_ARGUMENT"
    assert _status(lambda: drop([], confirm_data_loss=True)) == "ZOVA_INVALID_ARGUMENT"
    with pytest.raises(ValueError):
        drop([("table", "images")], confirm_data_loss=True)
    dropped, unproven = drop(confirm_data_loss=True, busy_timeout_ms=10)
    assert unproven == []
    assert [(store.role, store.name, store.path) for store in dropped] == [("object", "images", images)]
    assert _status(lambda: drop(confirm_data_loss=True)) == "ZOVA_BOUND_STORE_NOT_FOUND"
    with zova.Database.open(main) as db:
        assert [store.path for store in db.list_stores()] == [vectors]


def test_drop_lost_stores_resolves_a_prepared_transaction_and_moves_a_store(tmp_path):
    main = str(tmp_path / "main.zova")
    images = str(tmp_path / "images.zova")
    vectors = str(tmp_path / "vectors.zova")
    moved = str(tmp_path / "moved.zova")
    zova.create_store("object", images)
    zova.create_store("vector", vectors)
    xid = b"\x07" * 16
    with zova.Database.create(main) as db:
        db.bind_store("object", images)
        db.bind_store("vector", vectors)
        db.begin_preparable(writes=["main"])
        db.exec("create table prepared(v)")
        db.prepare_transaction(xid)
    os.remove(images)
    os.rename(vectors, moved)

    def drop(**options):
        lost = [("object", "default")]
        moves = [("vector", "default", moved)]
        return zova.drop_lost_stores(main, lost, confirm_data_loss=True, moves=moves, **options)

    assert _status(drop) == "ZOVA_BUSY"
    with pytest.raises(ValueError):
        drop(prepared=[(xid, "maybe")])
    dropped, unproven = drop(prepared=[(xid, "commit")])
    assert [store.path for store in dropped] == [images]
    assert unproven == []
    with zova.Database.open(main) as db:
        assert [store.path for store in db.list_stores()] == [moved]
        assert db.prepared_outcome(xid) == "committed"
        db.exec("insert into prepared values(1)")


def test_the_example_of_saving_a_large_table_runs(capsys):
    example = Path(__file__).parents[1] / "examples" / "saving_a_large_table.py"
    runpy.run_path(str(example), run_name="__main__")
    assert capsys.readouterr().out == "['product 1', 'product 4', 'product 7']\n" * 3
