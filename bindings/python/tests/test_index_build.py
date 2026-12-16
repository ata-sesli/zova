import signal
import threading
import time

import pytest

import zova


def _expect_status(run, status_name):
    with pytest.raises(zova.ZovaError) as exc:
        run()
    assert exc.value.status_name == status_name
    return exc.value


def _fill(db, rows, distinct):
    db.exec(
        "create table t(id integer primary key, v integer); "
        f"with recursive s(i) as (select 1 union all select i + 1 from s where i < {rows}) "
        f"insert into t select i, i % {distinct} from s"
    )


def test_a_build_steps_resumes_and_close_never_cancels(tmp_path):
    path = str(tmp_path / "t.zova")
    with zova.Database.create(path) as db:
        _fill(db, 10_000, 97)
        with db.start_index_build("create index ix on t(v)") as build:
            assert build.step() is False
            progress = build.progress()
            assert progress.phase == "building" and progress.run_total == 10_000
            assert 0 < progress.run_done < 10_000
            assert build.violation() is None
        assert build.closed
        with pytest.raises(zova.ClosedHandleError):
            build.step()

        status = db.index_build_status("ix")
        assert (status.table, status.state, status.unique, status.batches) == ("t", "incomplete", False, 1)
        assert " WHERE " in status.index_sql
        assert db.index_build_status("nothing") is None
        _expect_status(lambda: db.start_index_build("create index ix on t(id)"), "ZOVA_INDEX_EXISTS")
        assert db.start_index_build("create index if not exists ix on t(id)") is None

        with zova.Database.open(path) as reader:
            assert [b.name for b in reader.index_builds()] == ["ix"]
            build = db.resume_index_build("ix")
            build.run()
            assert build.progress().phase == "done"
            build.close()
            build.close()
            assert reader.index_builds() == []

        # A build outlives the database's close and still steps.
        build = db.start_index_build("create index iy on t(v)")
    build.run()
    build.close()


def test_refusals_name_the_key():
    with zova.Database.create_memory() as db:
        _fill(db, 100, 50)
        _expect_status(lambda: db.start_index_build("create index ix on t(v)", max_duty_percent=101), "ZOVA_INVALID_ARGUMENT")
        _expect_status(lambda: db.resume_index_build("ix"), "ZOVA_INVALID_ARGUMENT")
        exc = _expect_status(lambda: db.start_index_build("create unique index ux on t(v)"), "ZOVA_CONSTRAINT")
        assert (exc.violation.at, exc.violation.key) == ("early", ("0",))
        assert db.index_builds() == []


def test_a_late_duplicate_cancel_and_a_dropped_index():
    with zova.Database.create_memory() as db:
        _fill(db, 10_000, 10_000)
        build = db.start_index_build("create unique index ux on t(v)")
        build.step()
        db.exec("update t set v = 5 where id = 1")
        with pytest.raises(zova.ZovaError) as exc:
            while not build.step():
                pass
        assert exc.value.status_name == "ZOVA_CONSTRAINT"
        violation = build.violation()
        assert violation.at in ("scan", "late") and violation.key == ("5",)
        build.close()

        build = db.start_index_build("create index iy on t(v)")
        build.step()
        build.cancel()
        build.run()
        assert build.progress().cancel_entries > 0
        build.close()

        build = db.start_index_build("create index iy on t(v)")
        build.step()
        db.exec("drop index iy")
        _expect_status(build.step, "ZOVA_INDEX_CHANGED")
        build.close()
        status = db.index_build_status("iy")
        assert status.state == "index_missing" and status.index_sql is None
        db.cancel_index_build("iy").run()
        assert db.index_builds() == []


def test_run_stops_at_a_step_boundary_on_keyboard_interrupt(tmp_path):
    path = str(tmp_path / "t.zova")
    with zova.Database.create(path) as db:
        _fill(db, 300_000, 997)
        build = db.start_index_build("create index ix on t(v)", batch_budget_us=1000)
        sent = threading.Event()

        def interrupt_once():
            # One SIGINT, once a batch is committed: `run` is stepping.
            # Not os.kill, which terminates the process on Windows.
            with zova.Database.open(path) as watcher:
                for _ in range(5000):
                    status = watcher.index_build_status("ix")
                    if status is not None and status.batches > 0:
                        signal.raise_signal(signal.SIGINT)
                        sent.set()
                        return
                    time.sleep(0.001)

        previous = signal.signal(signal.SIGINT, signal.default_int_handler)
        sender = threading.Thread(target=interrupt_once)
        try:
            sender.start()
            with pytest.raises(KeyboardInterrupt):
                build.run()
            sender.join()
        finally:
            signal.signal(signal.SIGINT, previous)
        assert sent.is_set()

        # The build is resumable, from this handle or a new one.
        assert build.progress().phase == "building"
        build.close()
        assert db.index_build_status("ix").state == "incomplete"
        build = db.resume_index_build("ix")
        build.run()
        build.close()
        assert db.index_builds() == []


def test_a_build_starts_the_tracking_with_the_given_budgets(tmp_path):
    with zova.Database.create(str(tmp_path / "t.zova")) as db:
        _fill(db, 100, 97)
        build = db.start_index_build(
            "create index ix on t(v)",
            keys=500_000,
            bytes=1 << 30,
            retained_multiplier=5,
            reclaimable_multiplier=3,
        )
        status = db.tracking_status("t")
        assert (status.key_budget, status.byte_budget) == (500_000, 1 << 30)
        assert (status.retained_multiplier, status.reclaimable_multiplier) == (5, 3)
        build.run()
        build.close()
