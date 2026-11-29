import os
import subprocess
import sys

import pytest

import zova


def test_set_journal_mode_switches_and_reports_the_set(tmp_path):
    path = str(tmp_path / "journal.zova")
    with zova.Database.create(path) as db:
        (member,) = db.journal_modes()
        assert isinstance(member, zova.JournalModeMember)
        assert (member.member, member.journal_mode) == ("main", "delete")

        (member,) = db.set_journal_mode("wal")
        assert member.journal_mode == "wal"
        assert "journal_mode='wal'" in repr(member)

        with pytest.raises(zova.ZovaError) as exc:
            db.set_journal_mode("off")
        assert exc.value.status_name == "ZOVA_INVALID_ARGUMENT"
        with pytest.raises(ValueError):
            db.set_journal_mode("bogus")

        db.begin()
        with pytest.raises(zova.ZovaError) as exc:
            db.set_journal_mode("delete")
        assert exc.value.status_name == "ZOVA_OBJECT_TRANSACTION_ACTIVE"
        db.rollback()

    # WAL is stored in the file.
    with zova.Database.open(path) as db:
        assert db.journal_modes()[0].journal_mode == "wal"
        assert db.set_journal_mode("delete")[0].journal_mode == "delete"


def test_checkpoint_reports_wal_frames(tmp_path):
    with zova.Database.create(str(tmp_path / "checkpoint.zova")) as db:
        (member,) = db.checkpoint()
        assert (member.journal_mode, member.wal_frames, member.busy) == ("delete", 0, False)

        db.set_journal_mode("wal")
        db.exec("create table rows(x); insert into rows values(1)")
        (member,) = db.checkpoint("passive")
        assert isinstance(member, zova.CheckpointedMember)
        assert member.wal_frames > 0
        assert member.checkpointed_frames == member.wal_frames
        assert db.checkpoint("truncate")[0].wal_frames == 0
        with pytest.raises(ValueError):
            db.checkpoint("sometimes")


def test_in_memory_database_keeps_memory_mode():
    with zova.Database.create_memory() as db:
        assert db.journal_modes()[0].journal_mode == "memory"
        with pytest.raises(zova.ZovaError) as exc:
            db.set_journal_mode("wal")
        assert exc.value.status_name == "ZOVA_INVALID_ARGUMENT"


def test_set_commit_protocol_switches_a_wal_set_or_reports_an_unsupported_library(tmp_path):
    path = str(tmp_path / "protocol.zova")
    with zova.Database.create(path) as db:
        with pytest.raises(ValueError):
            db.set_commit_protocol("bogus")
        try:
            db.set_commit_protocol("cwal")
        except zova.ZovaError as error:
            if error.status_name == "ZOVA_UNSUPPORTED_ZOVA_VERSION":
                # A native library built without -Dexperimental-cwal.
                with pytest.raises(zova.ZovaError) as exc:
                    db.set_commit_protocol("none")
                assert exc.value.status_name == "ZOVA_UNSUPPORTED_ZOVA_VERSION"
                return
            # CWAL needs every member in WAL mode.
            assert error.status_name == "ZOVA_MISUSE"
        else:
            pytest.fail("a rollback-journal set switched to CWAL")

        db.set_journal_mode("wal")
        db.exec("create table rows(x)")
        db.set_commit_protocol("cwal")
        with pytest.raises(zova.ZovaError) as exc:
            zova.Database.open(path)
        assert exc.value.status_name == "ZOVA_BUSY"
        db.set_commit_protocol("none")


def _enable_cwal_or_skip(db):
    try:
        db.set_commit_protocol("cwal")
    except zova.ZovaError as error:
        if error.status_name == "ZOVA_UNSUPPORTED_ZOVA_VERSION":
            pytest.skip("the native library was built without -Dexperimental-cwal")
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


def test_cwal_set_has_one_writer_and_readers_and_switches_back(tmp_path):
    path = str(tmp_path / "fresh.zova")
    with zova.Database.create(path) as db:
        db.set_journal_mode("wal")
        # Right after the switch to WAL, with nothing written yet.
        _enable_cwal_or_skip(db)
        db.exec("create table rows(x); insert into rows values (1)")
        _expect_status(lambda: zova.Database.open(path), "ZOVA_BUSY")
        with zova.Database.open(path, read_only=True) as reader:
            assert _count(reader, "select count(*) from rows") == 1
            _expect_status(lambda: reader.exec("insert into rows values (2)"), "ZOVA_READ_ONLY")
            # Switching back needs the set to itself.
            _expect_status(lambda: db.set_commit_protocol("none"), "ZOVA_BUSY")
        db.set_commit_protocol("none")
        db.exec("insert into rows values (2)")
    # A plain set again: two read-write handles side by side.
    with zova.Database.open(path) as first, zova.Database.open(path) as second:
        second.exec("insert into rows values (3)")
        assert _count(first, "select count(*) from rows") == 3


def test_cwal_reports_member_owned_and_needs_repair_by_name(tmp_path):
    path = str(tmp_path / "owned.zova")
    alias = str(tmp_path / "alias.zova")
    with zova.Database.create(path) as db:
        db.set_journal_mode("wal")
        _enable_cwal_or_skip(db)
    # A member with a second hard link is refused while the link exists.
    os.link(path, alias)
    error = _expect_status(lambda: zova.Database.open(path), "ZOVA_MEMBER_OWNED")
    assert error.status == 41
    os.unlink(alias)
    with zova.Database.open(path) as db:
        db.set_commit_protocol("none")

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
    _expect_status(lambda: zova.Database.open(path, read_only=True), "ZOVA_COMMIT_SET_NEEDS_REPAIR")


def _bound_object_set(tmp_path):
    # Bound stores are created with the CLI; the bindings cannot bind one.
    cli = os.environ.get("ZOVA_TEST_CLI")
    if not cli:
        pytest.skip("set ZOVA_TEST_CLI to a zova CLI to create a bound object store")
    main = str(tmp_path / "main.zova")
    store = str(tmp_path / "objects.zova")
    zova.Database.create(main).close()
    subprocess.run([cli, "object-store", "create", store], check=True, capture_output=True)
    subprocess.run([cli, "object-store", "bind", main, store], check=True, capture_output=True)
    return main


def test_cwal_commits_a_transaction_across_main_and_a_bound_store(tmp_path):
    path = _bound_object_set(tmp_path)
    with zova.Database.open(path) as db:
        assert [m.member for m in db.set_journal_mode("wal")] == ["main", "object_store"]
        _enable_cwal_or_skip(db)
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
        db.set_commit_protocol("none")
    with zova.Database.open(path) as db:
        assert _count(db, "select count(*) from rows") == 1
        assert db.has_object(kept)
