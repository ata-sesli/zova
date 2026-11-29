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
