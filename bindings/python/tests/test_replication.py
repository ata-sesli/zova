import os
import threading
import time

import pytest

import zova


def _fail_if_cwal_required():
    if os.environ.get("ZOVA_REQUIRE_CWAL") == "1":
        pytest.fail("ZOVA_REQUIRE_CWAL=1, but the native library was built without CWAL")


def _expect_status(run, status_name):
    with pytest.raises(zova.ZovaError) as exc:
        run()
    assert exc.value.status_name == status_name
    return exc.value


def test_enable_and_disable_replication_on_a_cwal_set(tmp_path):
    path = str(tmp_path / "replication.zova")
    with zova.Database.create(path, commit_protocol="plain_wal") as db:
        try:
            db.enable_replication()
        except zova.ZovaError as error:
            if error.status_name == "ZOVA_UNSUPPORTED_ZOVA_VERSION":
                _fail_if_cwal_required()
                return
            # Replication needs CWAL; a plain WAL set refuses it.
            assert error.status_name == "ZOVA_MISUSE"
        _expect_status(db.disable_replication, "ZOVA_MISUSE")
        db.set_commit_protocol("cwal")
        db.exec("create table rows(x); insert into rows values (1)")
        db.disable_replication()
        with pytest.raises(ValueError):
            db.enable_replication(policy="bogus")
        db.enable_replication(policy="retain", copy_lag_limit_bytes=1 << 20)
        # An enabled set is left as it is, and stays writable.
        db.enable_replication()
        db.exec("insert into rows values (2)")
        db.disable_replication()
        assert db.commit_protocol == "cwal"


def test_a_standby_without_a_bootstrap_needs_one(tmp_path):
    path = str(tmp_path / "standby.zova")
    try:
        zova.Standby.open(path)
    except zova.ZovaError as error:
        if error.status_name == "ZOVA_UNSUPPORTED_ZOVA_VERSION":
            _fail_if_cwal_required()
            return
        assert error.status_name == "ZOVA_REPLICATION_NEEDS_BOOTSTRAP"
    else:
        pytest.fail("opening a standby that does not exist succeeded")
    error = _expect_status(
        lambda: zova.Standby.create(path, str(tmp_path / "missing")),
        "ZOVA_REPLICATION_NEEDS_BOOTSTRAP",
    )
    assert error.status == 107


def test_producer_cuts_envelopes_and_remint_starts_a_new_history(tmp_path):
    path = str(tmp_path / "producer.zova")
    with zova.Database.create(path, commit_protocol="plain_wal") as db:
        # Any handle reports a status; a set without replication is not enabled.
        status = db.replication_status()
        assert not status.enabled and status.history_id == ""
        try:
            db.set_commit_protocol("cwal")
        except zova.ZovaError as error:
            if error.status_name == "ZOVA_UNSUPPORTED_ZOVA_VERSION":
                _fail_if_cwal_required()
                return
            raise
        db.exec("create table rows(x); insert into rows values (1)")
        _expect_status(db.set_replication_options, "ZOVA_MISUSE")
        db.enable_replication(min_cut_interval_ms=5)
        db.set_replication_options(policy="retain", min_cut_interval_ms=5)
        status = db.replication_status()
        assert status.enabled and not status.producer_running and not status.invalidated
        assert status.invalidation_reason is None
        start = db.history_position()
        assert start.history_id == status.history_id and start.k == 0
        _expect_status(
            lambda: db.read_envelope(start.history_id, 1),
            "ZOVA_REPLICATION_ENVELOPE_NOT_READY",
        )
        _expect_status(lambda: db.read_envelope("short", 1), "ZOVA_INVALID_ARGUMENT")

        with zova.Producer.open(path, min_cut_interval_ms=5) as producer:
            _expect_status(lambda: zova.Producer.open(path), "ZOVA_BUSY")
            assert db.replication_status().producer_running
            errors = []
            runner = threading.Thread(
                target=lambda: _record(errors, producer.run), daemon=True
            )
            runner.start()
            db.exec("insert into rows values (2)")
            deadline = time.monotonic() + 5
            while db.history_position().k == 0 and time.monotonic() < deadline:
                time.sleep(0.01)
            producer.stop()
            runner.join(5)
            assert not runner.is_alive() and errors == []
        cut = db.history_position()
        assert cut.k >= 1
        for k in range(1, cut.k + 1):
            assert len(db.read_envelope(cut.history_id, k)) > 0

        db.remint_history()
        status = db.replication_status()
        assert status.history_id != start.history_id and status.last_k == 0
        _expect_status(
            lambda: db.read_envelope(start.history_id, 1),
            "ZOVA_REPLICATION_HISTORY_MISMATCH",
        )


def _record(errors, run):
    try:
        run()
    except Exception as error:  # noqa: BLE001 - reported by the test
        errors.append(error)


def test_commit_tokens_round_trip_and_name_the_history(tmp_path):
    with pytest.raises(zova.ZovaError) as exc:
        zova.CommitToken.from_bytes(bytes(64))
    assert exc.value.status_name == "ZOVA_INVALID_ARGUMENT"
    with pytest.raises(zova.ZovaError):
        zova.CommitToken.from_bytes(b"short")
    path = str(tmp_path / "token.zova")
    with zova.Database.create(path, commit_protocol="plain_wal") as db:
        try:
            db.set_commit_protocol("cwal")
        except zova.ZovaError as error:
            if error.status_name == "ZOVA_UNSUPPORTED_ZOVA_VERSION":
                _fail_if_cwal_required()
                return
            raise
        db.exec("create table rows(x)")
        _expect_status(db.commit_token, "ZOVA_MISUSE")
        db.enable_replication()
        token = db.commit_token()
        # The enable's reopen adopted the new history in main's first
        # commit (#402), not yet cut: the token names the next envelope, k 1.
        history = db.history_position()
        assert token.position().history_id == history.history_id
        assert (history.k, token.position().k) == (0, 1)
        data = bytes(token)
        assert len(data) == 64
        assert zova.CommitToken.from_bytes(data) == token
        assert "k=1" in repr(token)
        reserved = bytearray(data)
        reserved[-1] = 1
        _expect_status(lambda: zova.CommitToken.from_bytes(bytes(reserved)), "ZOVA_INVALID_ARGUMENT")
        # A commit the producer has not cut yet needs the next envelope.
        db.exec("insert into rows values (1)")
        assert db.commit_token().position().k == 1
        db.exec("begin; insert into rows values (2)")
        _expect_status(db.commit_token, "ZOVA_OBJECT_TRANSACTION_ACTIVE")
        db.exec("commit")


def test_export_ship_wait_acknowledge_and_promote(tmp_path):
    path = str(tmp_path / "source.zova")
    bootstrap = str(tmp_path / "bootstrap")
    standby_path = str(tmp_path / "standby.zova")
    with zova.Database.create(path, commit_protocol="plain_wal") as db:
        try:
            db.set_commit_protocol("cwal")
        except zova.ZovaError as error:
            if error.status_name == "ZOVA_UNSUPPORTED_ZOVA_VERSION":
                _fail_if_cwal_required()
                return
            raise
        db.exec("create table rows(x); insert into rows values (1)")
        _expect_status(lambda: db.export_bootstrap(bootstrap), "ZOVA_MISUSE")
        db.enable_replication(min_cut_interval_ms=5)
        exported = db.export_bootstrap(bootstrap, "s1")
        assert exported == db.history_position()
        zova.Standby.create(standby_path, bootstrap)
        standby = zova.Standby.open(standby_path)

        # A commit after the export, its token, and the producer's cut of it.
        db.exec("insert into rows values (2)")
        token = db.commit_token()
        assert not standby.wait(token, "received", timeout=0)
        with zova.Producer.open(path, min_cut_interval_ms=5) as producer:
            errors = []
            runner = threading.Thread(target=lambda: _record(errors, producer.run), daemon=True)
            runner.start()
            deadline = time.monotonic() + 5
            while db.history_position().k <= exported.k and time.monotonic() < deadline:
                time.sleep(0.01)
            producer.stop()
            runner.join(5)
            assert not runner.is_alive() and errors == []
        last = db.history_position()
        assert last.k > exported.k

        # Another thread waits for the apply while this one ships.
        results = []
        waiter = threading.Thread(
            target=lambda: results.append(standby.wait(token, "applied", timeout=10)), daemon=True
        )
        waiter.start()
        for k in range(exported.k + 1, last.k + 1):
            standby.receive(db.read_envelope(last.history_id, k))
        standby.apply(0)
        waiter.join(10)
        assert results == [True]

        received, applied = standby.positions()
        assert applied == last
        db.acknowledge("s1", received, applied)
        behind = zova.ReplicationPosition(received.history_id, received.k - 1)
        _expect_status(lambda: db.acknowledge("s1", behind, applied), "ZOVA_INVALID_ARGUMENT")
        _expect_status(
            lambda: db.acknowledge("s1", zova.ReplicationPosition("short", 1), applied),
            "ZOVA_INVALID_ARGUMENT",
        )
        db.forget_standby("s1")
        db.forget_standby("never-registered")

        # A wait blocked when the standby closes raises ZOVA_MISUSE.
        db.exec("insert into rows values (3)")
        later = db.commit_token()
        errors = []
        blocked = threading.Thread(target=lambda: _record(errors, lambda: standby.wait(later)), daemon=True)
        blocked.start()
        time.sleep(0.02)
        standby.close()
        blocked.join(5)
        assert not blocked.is_alive()
        assert [e.status_name for e in errors] == ["ZOVA_MISUSE"]

        # A standby refuses prepared transactions.
        with zova.Database.open(standby_path, read_only=True) as reader:
            with pytest.raises(zova.ZovaError) as refused:
                reader.begin_preparable(["main"])
            assert refused.value.status_name == "ZOVA_REPLICATION_STANDBY"
            assert zova.is_definitely_not_prepared(refused.value)

        promoted = zova.Standby.open(standby_path).promote()
        assert promoted == last
    with zova.Database.open(standby_path) as writer:
        writer.exec("insert into rows values (4)")
