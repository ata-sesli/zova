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
        assert token.position() == db.history_position()
        assert token.position().k == 0
        data = bytes(token)
        assert len(data) == 64
        assert zova.CommitToken.from_bytes(data) == token
        assert "k=0" in repr(token)
        reserved = bytearray(data)
        reserved[-1] = 1
        _expect_status(lambda: zova.CommitToken.from_bytes(bytes(reserved)), "ZOVA_INVALID_ARGUMENT")
        # A commit the producer has not cut yet needs the next envelope.
        db.exec("insert into rows values (1)")
        assert db.commit_token().position().k == 1
        db.exec("begin; insert into rows values (2)")
        _expect_status(db.commit_token, "ZOVA_MISUSE")
        db.exec("commit")
