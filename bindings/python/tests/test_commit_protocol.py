import os
import subprocess
import sys

import pytest

import zova


def test_a_1x_database_is_refused_with_migration_required(tmp_path):
    import shutil

    fixture = os.path.join(os.path.dirname(__file__), "..", "..", "..", "tests", "fixtures", "format-15.zova")
    path = str(tmp_path / "format-15.zova")
    shutil.copyfile(fixture, path)
    with open(path, "rb") as f:
        before = f.read()
    error = _expect_status(lambda: zova.Database.open(path), "ZOVA_MIGRATION_REQUIRED")
    assert "this database was created by Zova 1.x; run `zova migrate`" in str(error)
    with open(path, "rb") as f:
        assert f.read() == before


def test_checkpoint_reports_wal_frames(tmp_path):
    with zova.Database.create_memory() as db:
        (member,) = db.checkpoint()
        assert (member.member, member.wal_frames, member.busy) == ("main", 0, False)

    with zova.Database.create(str(tmp_path / "checkpoint.zova")) as db:
        db.exec("create table rows(x); insert into rows values(1)")
        (member,) = db.checkpoint("passive")
        assert isinstance(member, zova.CheckpointedMember)
        assert member.wal_frames > 0
        assert member.checkpointed_frames == member.wal_frames
        assert "journal_mode" not in repr(member)
        assert db.checkpoint("truncate")[0].wal_frames == 0
        with pytest.raises(ValueError):
            db.checkpoint("sometimes")


def _count(db, sql):
    with db.prepare(sql) as stmt:
        assert stmt.step() == zova.Step.ROW
        return stmt.column_int(0)


def _expect_status(run, status_name):
    with pytest.raises(zova.ZovaError) as exc:
        run()
    assert exc.value.status_name == status_name
    return exc.value


def test_cwal_reports_member_owned_and_needs_repair_by_name(tmp_path):
    path = str(tmp_path / "owned.zova")
    alias = str(tmp_path / "alias.zova")
    zova.Database.create(path).close()
    # A member with a second hard link is refused while the link exists.
    os.link(path, alias)
    error = _expect_status(lambda: zova.Database.open(path), "ZOVA_MEMBER_OWNED")
    assert error.status == 41
    assert "hard link" in str(error)
    os.unlink(alias)
    # The CWAL flag in the header without CWAL's marker tables. Written from
    # another process: a CWAL member must not be opened with Python's sqlite3
    # in this one.
    subprocess.run(
        [sys.executable, "-c", (
            "import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); "
            "c.execute('drop table _zova_cwal_marker'); c.commit(); "
            "c.execute('pragma wal_checkpoint(truncate)'); c.close()"
        ), path],
        check=True,
    )
    error = _expect_status(lambda: zova.Database.open(path), "ZOVA_COMMIT_SET_NEEDS_REPAIR")
    assert error.status == 40
    assert "zova salvage" in str(error)
    _expect_status(lambda: zova.Database.open(path, read_only=True), "ZOVA_COMMIT_SET_NEEDS_REPAIR")


def _bound_object_set(tmp_path):
    main = str(tmp_path / "main.zova")
    store = str(tmp_path / "objects.zova")
    zova.create_store("object", store)
    with zova.Database.create(main) as db:
        db.bind_store("object", store)
    return main, store


def test_cwal_commits_a_transaction_across_main_and_a_bound_store(tmp_path):
    path, store = _bound_object_set(tmp_path)
    with zova.Database.open(path) as db:
        assert [m.member for m in db.checkpoint()] == ["main", "object_store"]
        # The set admits several writers, and changes its members while
        # another handle has it open; that handle sees each change.
        with zova.Database.open(path) as other:
            assert db.bound_store("object").path == store
            db.unbind_store("object")
            assert other.bound_store("object") is None
            db.bind_store("object", store)
            assert other.bound_store("object").path == store
        # A split with a read-only handle open: at its next read, the reader
        # sees the new store and the object moved into it.
        split = str(tmp_path / "objects-split.zova")
        with zova.Database.open(path, read_only=True) as reader:
            db.unbind_store("object")
            assert reader.bound_store("object") is None
            moved = db.put_object(b"moved by the split")
            assert db.split_store("object", split).objects == 1
            assert reader.bound_store("object").path == split
            assert reader.has_object(moved)
        db.exec("create table rows(x)")
        db.begin()
        db.exec("insert into rows values (1)")
        kept = db.put_object(b"committed with the row")
        db.commit()
        db.begin()
        db.exec("insert into rows values (2)")
        lost = db.put_object(b"rolled back with the row")
        db.rollback()
        with zova.Database.open(path, read_only=True) as reader:
            assert _count(reader, "select count(*) from rows") == 1
            assert reader.get_object(kept) == b"committed with the row"
            assert not reader.has_object(lost)
    with zova.Database.open(path) as db:
        assert _count(db, "select count(*) from rows") == 1
        assert db.has_object(kept)


def test_cwal_refuses_a_read_write_open_past_the_writer_slot_limit(tmp_path):
    # A CWAL set admits 64 read-write handles; the next read-write open is
    # ZOVA_BUSY with the writer-slot message, and a read-only open works.
    path = str(tmp_path / "writers.zova")
    writers = [zova.Database.create(path)]
    try:
        while len(writers) < 64:
            writers.append(zova.Database.open(path))
        error = _expect_status(lambda: zova.Database.open(path), "ZOVA_BUSY")
        assert "writer slot is taken" in str(error)
        with zova.Database.open(path, read_only=True):
            pass
    finally:
        for writer in writers:
            writer.close()
