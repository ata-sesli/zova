import os
import subprocess
import sys

import pytest

import zova


def test_create_makes_a_cwal_set_by_default_and_plain_wal_on_request(tmp_path):
    default_path = str(tmp_path / "default.zova")
    plain_path = str(tmp_path / "plain.zova")
    with zova.Database.create(default_path) as db:
        default_protocol = db.commit_protocol
        db.kv_put(b"n", b"k", b"v")
    if default_protocol == "plain_wal":
        # Only a native library without CWAL creates plain WAL by default.
        _fail_if_cwal_required()
    else:
        assert default_protocol == "cwal"
    with zova.Database.create(plain_path, commit_protocol="plain_wal") as db:
        assert db.commit_protocol == "plain_wal"
    with zova.Database.open(default_path) as db:
        assert db.commit_protocol == default_protocol
        assert db.kv_get(b"n", b"k") == b"v"
    with zova.Database.open(plain_path) as db:
        assert db.commit_protocol == "plain_wal"
    with pytest.raises(ValueError):
        zova.Database.create(str(tmp_path / "bogus.zova"), commit_protocol="bogus")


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
    with zova.Database.create(str(tmp_path / "checkpoint.zova"), commit_protocol="plain_wal") as db:
        db.exec("pragma journal_mode=delete")
        (member,) = db.checkpoint()
        assert (member.member, member.wal_frames, member.busy) == ("main", 0, False)

        db.exec("pragma journal_mode=wal")
        db.exec("create table rows(x); insert into rows values(1)")
        (member,) = db.checkpoint("passive")
        assert isinstance(member, zova.CheckpointedMember)
        assert member.wal_frames > 0
        assert member.checkpointed_frames == member.wal_frames
        assert "journal_mode" not in repr(member)
        assert db.checkpoint("truncate")[0].wal_frames == 0
        with pytest.raises(ValueError):
            db.checkpoint("sometimes")


def test_a_set_outside_cwal_reports_plain_wal(tmp_path):
    assert not hasattr(zova, "JournalModeMember")
    with zova.Database.create_memory() as db:
        assert db.commit_protocol == "plain_wal"
        assert not hasattr(db, "set_journal_mode")
        assert not hasattr(db, "journal_modes")
        with pytest.raises(ValueError):
            db.set_commit_protocol("none")
        # An in-memory database cannot change its protocol.
        with pytest.raises(zova.ZovaError) as exc:
            db.set_commit_protocol("cwal")
        assert exc.value.status_name in ("ZOVA_MISUSE", "ZOVA_UNSUPPORTED_ZOVA_VERSION")
        if exc.value.status_name == "ZOVA_MISUSE":
            assert "in-memory" in str(exc.value)
    path = str(tmp_path / "plain.zova")
    with zova.Database.create(path, commit_protocol="plain_wal") as db:
        assert db.commit_protocol == "plain_wal"
    with zova.Database.open(path, read_only=True) as reader:
        assert reader.commit_protocol == "plain_wal"


def test_set_commit_protocol_switches_a_set_or_reports_an_unsupported_library(tmp_path):
    path = str(tmp_path / "protocol.zova")
    with zova.Database.create(path) as db:
        with pytest.raises(ValueError):
            db.set_commit_protocol("bogus")
        try:
            db.set_commit_protocol("cwal")
        except zova.ZovaError as error:
            assert error.status_name == "ZOVA_UNSUPPORTED_ZOVA_VERSION"
            # A native library built without CWAL.
            with pytest.raises(zova.ZovaError) as exc:
                db.set_commit_protocol("plain_wal")
            assert exc.value.status_name == "ZOVA_UNSUPPORTED_ZOVA_VERSION"
            _fail_if_cwal_required()
            return

        # CWAL switched every member to WAL mode itself.
        assert db.commit_protocol == "cwal"
        db.exec("create table rows(x)")
        # A CWAL set admits several writers.
        zova.Database.open(path).close()
        db.set_commit_protocol("plain_wal")
        assert db.commit_protocol == "plain_wal"
        # Members stay in WAL mode after switching back.
        assert _count(db, "select count(*) from pragma_journal_mode where journal_mode = 'wal'") == 1


def _fail_if_cwal_required():
    """Fail instead of returning or skipping on a library without CWAL when
    ZOVA_REQUIRE_CWAL=1."""
    if os.environ.get("ZOVA_REQUIRE_CWAL") == "1":
        pytest.fail("ZOVA_REQUIRE_CWAL=1, but the native library was built without CWAL")


def _enable_cwal_or_skip(db):
    try:
        db.set_commit_protocol("cwal")
    except zova.ZovaError as error:
        if error.status_name == "ZOVA_UNSUPPORTED_ZOVA_VERSION":
            _fail_if_cwal_required()
            pytest.skip("the native library was built without CWAL")
        raise


def _count(db, sql):
    with db.prepare(sql) as stmt:
        assert stmt.step() == zova.Step.ROW
        return stmt.column_int(0)


def _expect_status(run, status_name):
    with pytest.raises(zova.ZovaError) as exc:
        run()
    assert exc.value.status_name == status_name
    return exc.value


def test_cwal_set_has_writers_and_readers_and_switches_back(tmp_path):
    path = str(tmp_path / "fresh.zova")
    with zova.Database.create(path) as db:
        # Right after create, with nothing written yet.
        _enable_cwal_or_skip(db)
        db.exec("create table rows(x); insert into rows values (1)")
        zova.Database.open(path).close()
        with zova.Database.open(path, read_only=True) as reader:
            assert _count(reader, "select count(*) from rows") == 1
            _expect_status(lambda: reader.exec("insert into rows values (2)"), "ZOVA_READ_ONLY")
            # Switching back needs the set to itself.
            _expect_status(lambda: db.set_commit_protocol("plain_wal"), "ZOVA_BUSY")
        db.set_commit_protocol("plain_wal")
        db.exec("insert into rows values (2)")
    # A plain set again: two read-write handles side by side.
    with zova.Database.open(path) as first, zova.Database.open(path) as second:
        second.exec("insert into rows values (3)")
        assert _count(first, "select count(*) from rows") == 3


def test_cwal_reports_member_owned_and_needs_repair_by_name(tmp_path):
    path = str(tmp_path / "owned.zova")
    alias = str(tmp_path / "alias.zova")
    with zova.Database.create(path) as db:
        _enable_cwal_or_skip(db)
    # A member with a second hard link is refused while the link exists.
    os.link(path, alias)
    error = _expect_status(lambda: zova.Database.open(path), "ZOVA_MEMBER_OWNED")
    assert error.status == 41
    assert "hard link" in str(error)
    os.unlink(alias)
    with zova.Database.open(path) as db:
        db.set_commit_protocol("plain_wal")

    # The CWAL flag in the header without CWAL's marker tables. Written from
    # another process: a CWAL member must not be opened with Python's sqlite3
    # in this one.
    subprocess.run(
        [sys.executable, "-c", (
            "import sqlite3, sys; c = sqlite3.connect(sys.argv[1]); "
            "c.execute('pragma application_id = 1514362673'); "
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
    # Bound before the switch; the set changes its members live below.
    with zova.Database.create(main, commit_protocol="plain_wal") as db:
        db.bind_store("object", store)
    return main, store


def test_cwal_commits_a_transaction_across_main_and_a_bound_store(tmp_path):
    path, store = _bound_object_set(tmp_path)
    with zova.Database.open(path) as db:
        assert [m.member for m in db.checkpoint()] == ["main", "object_store"]
        _enable_cwal_or_skip(db)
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
        db.set_commit_protocol("plain_wal")
    with zova.Database.open(path) as db:
        assert _count(db, "select count(*) from rows") == 1
        assert db.has_object(kept)


def test_cwal_refuses_a_read_write_open_past_the_writer_slot_limit(tmp_path):
    # A CWAL set admits 64 read-write handles; the next read-write open is
    # ZOVA_BUSY with the writer-slot message, and a read-only open works.
    path = str(tmp_path / "writers.zova")
    writers = [zova.Database.create(path)]
    try:
        if writers[0].commit_protocol != "cwal":
            _fail_if_cwal_required()
            pytest.skip("the native library was built without CWAL")
        while len(writers) < 64:
            writers.append(zova.Database.open(path))
        error = _expect_status(lambda: zova.Database.open(path), "ZOVA_BUSY")
        assert "writer slot is taken" in str(error)
        with zova.Database.open(path, read_only=True):
            pass
    finally:
        for writer in writers:
            writer.close()
