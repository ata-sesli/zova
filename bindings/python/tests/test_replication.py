import os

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
