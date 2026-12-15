import subprocess
import sys
import textwrap

import pytest

import zova


def _expect_status(run, status_name):
    with pytest.raises(zova.ZovaError) as exc:
        run()
    assert exc.value.status_name == status_name
    return exc.value


def test_pages_carry_rows_deletions_and_a_safe_acknowledgement(tmp_path):
    with zova.Database.create(str(tmp_path / "t.zova")) as db:
        db.exec("create table t(id integer primary key, v text)")
        db.track_table("t", keys=1000, bytes=1 << 20)
        _expect_status(lambda: db.track_table("t", keys=1000, bytes=1 << 20), "ZOVA_TRACKING_ALREADY_TRACKED")
        assert db.tracking_status("t").consumers == []
        assert db.register_tracking_consumer("t", "c") == 0
        db.exec("insert into t values (1, 'one'), (2, 'two')")
        db.exec("delete from t where id = 2")

        page = db.read_tracking_page("t", "c")
        assert page.columns == ["id", "v"]
        assert [(e.revision, e.key, e.row, e.deleted) for e in page.entries] == [
            (1, (1,), (1, "one"), False),
            (2, (2,), None, True),
        ]
        assert page.reached_head and page.ack_revision == 2 and page.head == 2
        assert db.read_tracking_page("t", "c", page.cursor).entries == []
        _expect_status(lambda: db.acknowledge_tracking("t", "c", 3), "ZOVA_INVALID_ARGUMENT")
        db.acknowledge_tracking("t", "c", page.ack_revision)

        keys = db.read_tracking_page("t", "c", limit=10, keys_only=True)
        assert keys.entries == []
        status = db.tracking_status("t", physical_pages=True)
        assert status.table == "t" and status.head == 2 and status.key_budget == 1000
        assert status.physical_pages > 0
        assert [(c.name, c.revision, c.expiry) for c in status.consumers] == [("c", 2, None)]
        assert db.tracking_status("t").physical_pages is None


def test_stale_cursors_expiry_and_orphans_raise_their_statuses(tmp_path):
    with zova.Database.create(str(tmp_path / "t.zova")) as db:
        db.exec("create table t(id integer primary key, v)")
        db.track_table("t", keys=1000, bytes=1 << 20)
        db.register_tracking_consumer("t", "c")
        db.exec("insert into t values (1, 0)")
        cursor = db.read_tracking_page("t", "c").cursor
        db.register_tracking_consumer("t", "c")
        _expect_status(lambda: db.read_tracking_page("t", "c", cursor), "ZOVA_TRACKING_INCARNATION_CHANGED")

        db.register_tracking_consumer("t", "c", lag_limit=1)
        db.exec("insert into t values (2, 0)")
        db.exec("insert into t values (3, 0)")
        while db.maintain_tracking("t"):
            pass
        assert db.tracking_consumer_expiry("t", "c") == "lag_limit"
        _expect_status(lambda: db.read_tracking_page("t", "c"), "ZOVA_TRACKING_EXPIRED")
        db.unregister_tracking_consumer("t", "c")
        _expect_status(lambda: db.unregister_tracking_consumer("t", "c"), "ZOVA_TRACKING_CONSUMER_NOT_FOUND")

        db.register_tracking_consumer("t", "d")
        db.reset_tracking("t")
        _expect_status(lambda: db.read_tracking_page("t", "d"), "ZOVA_TRACKING_INCARNATION_CHANGED")
        db.set_tracking_budgets("t", keys=10, bytes=1 << 20)
        # A stale or expired consumer reports that before the table's state.
        db.register_tracking_consumer("t", "o")
        db.exec("drop table t")
        _expect_status(lambda: db.read_tracking_page("t", "o"), "ZOVA_TRACKING_ORPHANED")
        _expect_status(lambda: db.read_tracking_page("t", "d"), "ZOVA_TRACKING_INCARNATION_CHANGED")
        assert db.tracking_status("t").table is None
        db.untrack_table("t")
        _expect_status(lambda: db.untrack_table("t"), "ZOVA_TRACKING_NOT_TRACKED")


def test_a_process_open_before_tracking_records_its_writes(tmp_path):
    """Another process opens the database before the table is tracked and
    writes after it is; its handle adopts the tracking at that write."""
    path = str(tmp_path / "t.zova")
    with zova.Database.create(path) as db:
        db.exec("create table t(id integer primary key, v)")

    writer = subprocess.Popen(
        [
            sys.executable,
            "-c",
            textwrap.dedent(
                """
                import sys, zova
                with zova.Database.open(sys.argv[1]) as db:
                    db.exec("insert into t values (1, 0)")
                    print("open", flush=True)
                    sys.stdin.readline()
                    db.exec("insert into t values (2, 0)")
                    print("wrote", flush=True)
                """
            ),
            path,
        ],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        text=True,
    )
    try:
        assert writer.stdout.readline().strip() == "open"
        with zova.Database.open(path) as db:
            db.track_table("t", keys=1000, bytes=1 << 20)
            db.register_tracking_consumer("t", "c")
            writer.stdin.write("go\n")
            writer.stdin.flush()
            assert writer.stdout.readline().strip() == "wrote"
            page = db.read_tracking_page("t", "c")
            assert [e.key for e in page.entries] == [(2,)]
    finally:
        writer.stdin.close()
        assert writer.wait(timeout=60) == 0
