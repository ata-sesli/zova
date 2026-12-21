import os
import time

import pytest

import zova


def _expect_status(run, status_name):
    with pytest.raises(zova.ZovaError) as exc:
        run()
    assert exc.value.status_name == status_name
    return exc.value


def _count(db):
    with db.prepare("select count(*) from t") as count:
        count.step()
        return count.column_int(0)


def test_prepared_transaction_round_trip_and_busy_points(tmp_path):
    path = str(tmp_path / "prepared.zova")
    with zova.Database.create(path) as db:
        db.set_busy_timeout(5000)
        db.exec("create table t(x)")
        # A build without CWAL (Windows) creates a plain WAL set and
        # refuses to switch it.
        try:
            db.set_commit_protocol("cwal")
        except zova.ZovaError as error:
            if error.status_name == "ZOVA_UNSUPPORTED_ZOVA_VERSION":
                assert os.environ.get("ZOVA_REQUIRE_CWAL") != "1"
                return
            raise
        db.begin_preparable(["main"])
        db.exec("insert into t values (1)")
        xid = bytes([0x51]) * 16
        token = db.prepare_transaction(xid)
        assert (token.state, token.token) == ("not_replicated", None)
        assert _count(db) == 0
        assert db.prepared_outcome(xid) == "prepared"
        listed = db.prepared_transactions()
        assert [(entry.xid, entry.installed) for entry in listed] == [(xid, True)]

        with zova.Database.open(path) as other:
            other.set_busy_timeout(5000)
            other.begin()
            # A held-member write refusal is immediate, despite the timeout,
            # and leaves the transaction open.
            started = time.monotonic()
            _expect_status(lambda: other.exec("insert into t values (9)"), "ZOVA_BUSY")
            assert time.monotonic() - started < 2
            _expect_status(lambda: other.exec("insert into t values (9)"), "ZOVA_BUSY")
            _expect_status(lambda: db.forget_prepared(xid), "ZOVA_BUSY")

            first = db.resolve_prepared(xid, "commit")
            assert (first.outcome, first.recorded) == ("committed", True)
            assert (first.token.state, first.token.token) == ("not_replicated", None)
            retry = db.resolve_prepared(xid, "abort")
            assert (retry.outcome, retry.recorded) == ("committed", False)
            # After resolution the same OCC transaction conflicts; a new one
            # succeeds.
            _expect_status(lambda: other.exec("insert into t values (9)"), "ZOVA_CONFLICT")
            other.rollback()
            other.exec("insert into t values (9)")
        assert _count(db) == 2

        db.begin_preparable(writes=["main"])
        db.exec("insert into t values (2)")
        reused = _expect_status(lambda: db.prepare_transaction(xid), "ZOVA_PREPARED_ID_IN_USE")
        assert zova.is_definitely_not_prepared(reused)
        assert db.forget_prepared(xid)
        assert db.prepared_outcome(xid) == "unknown"
        _expect_status(lambda: db.prepared_outcome(bytes(16)), "ZOVA_INVALID_ARGUMENT")
        with pytest.raises(ValueError):
            db.prepared_outcome(b"short")
        with pytest.raises(ValueError):
            db.resolve_prepared(xid, "maybe")
        with pytest.raises(ValueError):
            db.begin_preparable(["nowhere"])

        # An id that is not 16 bytes is refused before the native call:
        # nothing was prepared, and the transaction is still open.
        for wrong in (b"", bytes([0x54]) * 15, bytes([0x54]) * 17):
            db.begin_preparable(["main"])
            db.exec("insert into t values (5)")
            with pytest.raises(ValueError) as refused:
                db.prepare_transaction(wrong)
            assert not zova.is_definitely_not_prepared(refused.value)
            assert _count(db) == 3
            assert db.prepared_transactions() == []
            db.rollback()
            assert _count(db) == 2

        # Resolved before the set replicated: its retry then has a token of
        # the new history. An unknown id has none.
        earlier = bytes([0x52]) * 16
        db.begin_preparable(["main"])
        db.exec("insert into t values (3)")
        db.prepare_transaction(earlier)
        db.resolve_prepared(earlier, "commit")
        db.enable_replication()
        retry = db.resolve_prepared(earlier, "abort")
        assert (retry.outcome, retry.recorded) == ("committed", False)
        assert retry.token.state == "available"
        assert retry.token.token.position().history_id == db.history_position().history_id
        unknown = db.resolve_prepared(xid, "abort")
        assert (unknown.outcome, unknown.recorded) == ("unknown", False)
        assert (unknown.token.state, unknown.token.token) == ("unavailable", None)

        # A prepare on the replicating set has a token too.
        replicated = bytes([0x53]) * 16
        db.begin_preparable(["main"])
        db.exec("insert into t values (4)")
        assert db.prepare_transaction(replicated).state == "available"
        # A standby lists it, as the promoted set would.
        bootstrap = str(tmp_path / "bootstrap")
        standby_path = str(tmp_path / "standby.zova")
        db.export_bootstrap(bootstrap)
        zova.Standby.create(standby_path, bootstrap)
        standby = zova.Standby.open(standby_path)
        assert standby.open_prepared_xids() == [replicated]
        standby.close()
        resolved = db.resolve_prepared(replicated, "abort")
        assert (resolved.outcome, resolved.recorded) == ("aborted", True)
        assert resolved.token.state == "available"
