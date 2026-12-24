"""Several writers on a CWAL set (#315): a caller's begin() is optimistic and
raises CONFLICT when another writer got there first, begin_immediate()
reserves every member, Zova calls on disjoint members commit at once, and a
set takes at most 64 read-write handles, pooled or not."""

import os
import threading
import time

import pytest

import zova


def _status(call):
    with pytest.raises(zova.ZovaError) as exc:
        call()
    return exc.value


def _count(db, sql):
    with db.prepare(sql) as stmt:
        assert stmt.step() == zova.Step.ROW
        return stmt.column_int(0)


def _put_vector(db, vector_id):
    db.put_vector("v", vector_id, zova.VectorElementType.F32, [1.0, 2.0])


@pytest.fixture
def cwal_set(tmp_path):
    """A main file with table t bound to a vector store with collection v,
    switched to CWAL."""
    main = str(tmp_path / "main.zova")
    vectors = str(tmp_path / "vectors.zova")
    zova.create_store("vector", vectors)
    with zova.Database.create(main, commit_protocol="plain_wal") as db:
        db.bind_store("vector", vectors)
        db.exec("create table t(x)")
        db.create_vector_collection("v", zova.VectorCollectionOptions(2, zova.VectorMetric.L2, zova.VectorElementType.F32))
        try:
            db.set_commit_protocol("cwal")
        except zova.ZovaError as error:
            if error.status_name == "ZOVA_UNSUPPORTED_ZOVA_VERSION":
                if os.environ.get("ZOVA_REQUIRE_CWAL") == "1":
                    pytest.fail("ZOVA_REQUIRE_CWAL=1, but the native library was built without CWAL")
                pytest.skip("the native library was built without CWAL")
            raise
    return main


def _write_disjoint(open_kv, open_vectors):
    """Write 50 KV entries and 50 vectors from two threads."""
    errors = []

    def run(open_db, vectors):
        try:
            with open_db() as db:
                for i in range(50):
                    if vectors:
                        _put_vector(db, str(i))
                    else:
                        db.kv_put(b"ns", str(i).encode(), b"v")
        except Exception as error:  # noqa: BLE001 - reported below
            errors.append(error)

    threads = [threading.Thread(target=run, args=(open_kv, False)), threading.Thread(target=run, args=(open_vectors, True))]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    assert errors == []


def test_writers_on_disjoint_members_commit_while_another_holds_a_member(cwal_set):
    with zova.Database.open(cwal_set, busy_timeout_ms=50) as a, zova.Database.open(cwal_set, busy_timeout_ms=50) as b:
        a.begin()
        a.exec("insert into t values (1)")
        # a holds the main member; b commits on the vector store meanwhile.
        for i in range(5):
            _put_vector(b, f"held-{i}")
        a.rollback()

        def open_db():
            return zova.Database.open(cwal_set, busy_timeout_ms=50)

        _write_disjoint(open_db, open_db)
        assert a.kv_count(b"ns") == 50


def test_a_forced_conflict_raises_conflict_until_the_rollback(cwal_set):
    with zova.Database.open(cwal_set) as a, zova.Database.open(cwal_set) as b:
        a.begin()
        b.begin()
        a.exec("insert into t values (1)")
        a.commit()
        assert _status(lambda: b.exec("insert into t values (2)")).status_name == "ZOVA_CONFLICT"
        assert _status(lambda: b.exec("select 1")).status_name == "ZOVA_CONFLICT"
        assert _status(b.commit).status_name == "ZOVA_CONFLICT"
        b.rollback()
        b.exec("insert into t values (2)")
        assert _count(b, "select count(*) from t") == 2


def test_begin_immediate_makes_another_writer_wait_then_raise_busy(cwal_set):
    with zova.Database.open(cwal_set) as a, zova.Database.open(cwal_set, busy_timeout_ms=50) as b:
        a.begin_immediate()
        start = time.monotonic()
        assert _status(b.begin_immediate).status_name == "ZOVA_BUSY"
        assert time.monotonic() - start >= 0.04
        assert _status(lambda: _put_vector(b, "b")).status_name == "ZOVA_BUSY"
        a.exec("insert into t values (1)")
        a.commit()
        _put_vector(b, "b")


def test_the_65th_read_write_handle_raises_busy(cwal_set):
    writers = [zova.Database.open(cwal_set) for _ in range(64)]
    try:
        error = _status(lambda: zova.Database.open(cwal_set))
        assert error.status_name == "ZOVA_BUSY"
        assert "64" in str(error)
        with zova.Database.open(cwal_set, read_only=True):
            pass
    finally:
        for db in writers:
            db.close()
    with zova.Database.open(cwal_set):
        pass


def test_pool_writers_begin_optimistically_and_write_disjoint_members_in_parallel(cwal_set):
    with zova.Pool.open(cwal_set, reader_count=1, writer_count=2, busy_timeout_ms=50) as pool:
        assert pool.writer_count == 2
        w1 = pool.writer(timeout=0)
        w2 = pool.writer(timeout=0)
        assert _status(lambda: pool.writer(timeout=0)).status_name == "ZOVA_BUSY"
        w1.begin()
        w2.begin()
        w1.exec("insert into t values (1)")
        w1.commit()
        assert _status(lambda: w2.exec("insert into t values (2)")).status_name == "ZOVA_CONFLICT"
        w2.rollback()
        w1.close()
        w2.close()

        def open_writer():
            return pool.writer(timeout=5)

        _write_disjoint(open_writer, open_writer)
        with pool.reader(timeout=0) as reader:
            assert reader.kv_count(b"ns") == 50
            assert _count(reader, "select count(*) from t") == 1


def test_a_plain_wal_pool_keeps_one_writer(tmp_path):
    path = str(tmp_path / "plain.zova")
    with zova.Database.create(path, commit_protocol="plain_wal"):
        pass
    for writers in (2, 65):
        assert _status(lambda: zova.Pool.open(path, writer_count=writers)).status_name == "ZOVA_INVALID_ARGUMENT"
    with zova.Pool.open(path) as pool:
        assert pool.writer_count == 1


def test_statements_that_overlap_on_a_handle_lose_no_write(cwal_set):
    """A write with rows left keeps its member and is saved at its end, and a
    write beside an open query is saved at once (#657, #658)."""
    with zova.Database.open(cwal_set, busy_timeout_ms=50) as a, zova.Database.open(cwal_set, busy_timeout_ms=50) as b:
        with a.prepare("insert into t values (1), (2) returning x") as write:
            assert write.step() == zova.Step.ROW
            assert _count(a, "select count(*) from t") == 2
            assert _status(lambda: b.exec("insert into t values (9)")).status_name == "ZOVA_BUSY"
            assert write.step() == zova.Step.ROW
            assert write.step() == zova.Step.DONE
        b.exec("insert into t values (3)")

        with a.prepare("select x from t") as query:
            assert query.step() == zova.Step.ROW
            a.exec("insert into t values (4)")
            assert _count(b, "select count(*) from t") == 4
            _put_vector(b, "beside")
        assert _count(b, "select count(*) from t") == 4


@pytest.mark.parametrize("protocol", ["cwal", "plain_wal"])
def test_closing_a_write_early_says_why_it_was_not_saved(cwal_set, tmp_path, protocol):
    """Closing a write with rows left commits it, and that can fail (#666)."""
    path = cwal_set
    if protocol == "plain_wal":
        path = tmp_path / "plain.zova"
        zova.Database.create(path, commit_protocol="plain_wal").close()
    with zova.Database.open(path) as db:
        db.exec(
            "pragma foreign_keys = on; create table p(a primary key);"
            " create table c(a references p deferrable initially deferred)"
        )
        broken = "insert into c values (1), (2) returning a"
        write = db.prepare(broken)
        assert write.step() == zova.Step.ROW
        assert _status(write.close).status_name == "ZOVA_CONSTRAINT"
        write.close()

        def leave_the_block():
            with db.prepare(broken) as write:
                write.step()

        assert _status(leave_the_block).status_name == "ZOVA_CONSTRAINT"
        with pytest.raises(KeyError):
            with db.prepare(broken) as write:
                write.step()
                raise KeyError
        # An error that a step or a reset returned is not raised again.
        for end in ("step", "reset"):
            write = db.prepare(broken)
            write.step()
            if end == "step":
                write.step()
            assert _status(getattr(write, end)).status_name == "ZOVA_CONSTRAINT"
            write.close()
        with db.prepare("insert into c values (null), (null) returning a") as write:
            assert write.step() == zova.Step.ROW
        assert _count(db, "select count(*) from c") == 2


def test_a_refused_statement_runs_again_and_loses_no_write(cwal_set):
    """A statement refused as busy keeps its bindings and its error, runs
    again from its start, and takes no later write with it (#688)."""
    with zova.Database.open(cwal_set, busy_timeout_ms=50) as a, zova.Database.open(cwal_set, busy_timeout_ms=50) as b:
        with a.prepare("insert into t values (?), (?) returning x") as refused:
            refused.bind_int(1, 7)
            refused.bind_int(2, 8)
            b.exec("begin immediate")
            error = _status(refused.step)
            assert error.status_name == "ZOVA_BUSY"
            assert "database is locked" in str(error)
            b.exec("commit")
            a.exec("insert into t values (9)")
            assert _count(b, "select count(*) from t where x = 9") == 1
            for want in (7, 8):
                assert refused.step() == zova.Step.ROW
                assert refused.column_int(0) == want
            assert refused.step() == zova.Step.DONE
            b.exec("begin immediate")
            assert _status(refused.step).status_name == "ZOVA_BUSY"
            b.exec("commit")
            refused.reset()
        assert _count(b, "select count(*) from t") == 3
