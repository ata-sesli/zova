import threading
import time

import pytest

import zova


def scalar(db, sql):
    statement = db.prepare(sql)
    try:
        assert statement.step() == zova.Step.ROW
        return statement.column_int(0)
    finally:
        statement.close()


@pytest.fixture
def wal_path(tmp_path):
    path = str(tmp_path / "pool.zova")
    # A new database is in WAL mode already.
    with zova.Database.create(path) as db:
        db.exec("create table records(id integer primary key, body text not null)")
        db.exec("insert into records(body) values ('seed')")
    return path


def test_readers_run_in_threads_while_the_writer_holds_a_transaction(wal_path):
    with zova.Pool.open(wal_path, reader_count=3) as pool:
        assert pool.reader_count == 3
        writer = pool.writer()
        writer.begin()
        writer.exec("insert into records(body) values ('pending')")

        # All three readers are checked out at once, each on its own thread,
        # and see the state before the open write.
        barrier = threading.Barrier(3)
        counts = []
        errors = []

        def read():
            try:
                with pool.reader(timeout=5) as reader:
                    barrier.wait(timeout=5)
                    counts.append(scalar(reader, "select count(*) from records"))
            except Exception as error:  # pragma: no cover - reported below
                errors.append(error)

        threads = [threading.Thread(target=read) for _ in range(3)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        assert errors == []
        assert counts == [1, 1, 1]

        with pool.reader() as reader:
            with pytest.raises(zova.ZovaError) as exc:
                reader.exec("insert into records(body) values ('refused')")
            assert exc.value.status_name == "ZOVA_READ_ONLY"

        writer.commit()
        writer.close()
        with pool.reader() as reader:
            assert scalar(reader, "select count(*) from records") == 2


def test_a_long_query_releases_the_gil(wal_path):
    with zova.Pool.open(wal_path, reader_count=1) as pool:
        stepping = threading.Event()
        stepped = threading.Event()
        query = {}

        def long_read():
            with pool.reader() as reader:
                statement = reader.prepare(
                    "with recursive n(x) as (select 1 union all select x + 1 from n"
                    " where x < 3000000) select count(*) from n"
                )
                try:
                    query["start"] = time.perf_counter()
                    stepping.set()
                    assert statement.step() == zova.Step.ROW
                    query["end"] = time.perf_counter()
                    stepped.set()
                    query["count"] = statement.column_int(0)
                finally:
                    statement.close()

        thread = threading.Thread(target=long_read)
        thread.start()
        assert stepping.wait(timeout=60)
        # This thread runs Python, and commits once, until the query has
        # stepped. With the GIL held through step(), it could run only after
        # step() returned, and its span would be a few milliseconds of a
        # query that takes hundreds. The ordering of the commit and the
        # query's end is not asserted: the commit's fsync can outlast the
        # query on a slow disk.
        first = time.perf_counter()
        with pool.writer() as writer:
            writer.exec("insert into records(body) values ('during')")
        last = time.perf_counter()
        while not stepped.is_set() and thread.is_alive():
            last = time.perf_counter()
        thread.join()
        assert query["count"] == 3000000
        assert (last - first) > 0.5 * (query["end"] - query["start"])
        with pool.reader() as reader:
            assert scalar(reader, "select count(*) from records where body = 'during'") == 1


def test_checkout_timeout_raises_busy_and_waiters_get_returned_handles(wal_path):
    with zova.Pool.open(wal_path, reader_count=1) as pool:
        writer = pool.writer()
        with pytest.raises(zova.ZovaError) as exc:
            pool.writer(timeout=0.01)
        assert exc.value.status_name == "ZOVA_BUSY"
        with pytest.raises(ValueError):
            pool.reader(timeout=-1)

        # A checked-out Database belongs to its thread, so the waiter closes
        # the handle it gets.
        got = []

        def wait_for_writer():
            with pool.writer(timeout=5) as handle:
                got.append(scalar(handle, "select count(*) from records"))

        waiter = threading.Thread(target=wait_for_writer)
        waiter.start()
        time.sleep(0.05)
        writer.close()
        waiter.join()
        assert got == [1]


def test_returning_a_handle_rolls_back_and_pool_wide_settings_need_every_handle(wal_path):
    with zova.Pool.open(wal_path, reader_count=1) as pool:
        with pool.writer() as writer:
            writer.begin()
            writer.exec("insert into records(body) values ('abandoned')")
        with pool.reader() as reader:
            assert scalar(reader, "select count(*) from records") == 1

        reader = pool.reader()
        with pytest.raises(zova.ZovaError) as exc:
            pool.set_object_compression(zova.ObjectCompression.LZ4)
        assert exc.value.status_name == "ZOVA_MISUSE"
        with pytest.raises(zova.ZovaError) as exc:
            pool.register_function("twice", 1, lambda value: value * 2)
        assert exc.value.status_name == "ZOVA_MISUSE"
        reader.close()

        pool.set_object_compression(zova.ObjectCompression.LZ4)
        with pool.writer() as writer:
            object_id = writer.put_object(b"pool object " * 100)
        with pool.reader() as reader:
            assert reader.get_object(object_id) == b"pool object " * 100


def test_pool_functions_run_on_every_handle_from_several_threads(wal_path):
    with zova.Pool.open(wal_path, reader_count=4) as pool:
        pool.register_function("twice", 1, lambda value: value * 2, deterministic=True)
        totals = []

        def read(offset):
            with pool.reader(timeout=5) as reader:
                for value in range(50):
                    totals.append(scalar(reader, f"select twice({offset + value})"))

        threads = [threading.Thread(target=read, args=(offset,)) for offset in (0, 100, 200, 300)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        assert sum(totals) == 2 * sum(o + v for o in (0, 100, 200, 300) for v in range(50))
        with pool.writer() as writer:
            assert scalar(writer, "select twice(21)") == 42


def test_refusals_and_close(wal_path):
    with pytest.raises(zova.ZovaError):
        zova.Pool.open(":memory:")
    with pytest.raises(zova.ZovaError):
        zova.Pool.open(wal_path, reader_count=65)
    pool = zova.Pool.open(wal_path)
    assert pool.reader_count == 4
    # A handle checked out before close stays usable; the native pool closes
    # once it is returned.
    reader = pool.reader()
    pool.close()
    assert scalar(reader, "select count(*) from records") == 1
    reader.close()
    with pytest.raises(zova.ClosedHandleError):
        pool.reader()


def test_pool_subscriptions_receive_commits_from_any_handle_on_any_thread(wal_path):
    with zova.Pool.open(wal_path, reader_count=1) as pool:
        with pool.listen("records") as pool_sub:
            with pytest.raises(zova.ZovaError):
                pool.listen("_zova_reserved")
            with pool.reader() as reader, reader.listen("records") as reader_sub:
                with pool.writer() as writer:
                    writer.begin()
                    writer.exec("insert into records(body) values ('announced')")
                    writer.notify("records", "inserted")
                    assert pool_sub.try_receive() is None
                    writer.commit()

                # The pool subscription is shared with another thread.
                received = []
                thread = threading.Thread(target=lambda: received.append(pool_sub.try_receive()))
                thread.start()
                thread.join(timeout=5)
                (note,) = received
                assert note.payload == "inserted"
                assert reader_sub.try_receive().sequence == note.sequence
        with pytest.raises(zova.ClosedHandleError):
            pool_sub.try_receive()


def test_has_changed_sees_commits_from_other_handles(wal_path):
    with zova.Pool.open(wal_path, reader_count=1) as pool, pool.reader() as reader:
        assert reader.has_changed() is True
        assert reader.has_changed() is False
        with zova.Database.open(wal_path) as other:
            other.exec("insert into records(body) values ('changed')")
        assert reader.has_changed() is True
        assert reader.has_changed() is False
