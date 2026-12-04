import os
import sys

import pytest

import zova


def test_a_read_write_open_of_a_main_file_it_cannot_write_is_read_only(tmp_path):
    """#296: no status for the downgrade; writes raise ZOVA_READ_ONLY."""
    path = str(tmp_path / "main.zova")
    with zova.Database.create(path) as db:
        db.exec("create table t(x)")
        db.exec("insert into t values (1)")
        assert db.is_read_only is False
    with zova.Database.open(path, read_only=True) as db:
        assert db.is_read_only is True

    if sys.platform == "win32":
        pytest.skip("Windows does not classify a read-only main file yet (#304)")
    os.chmod(path, 0o444)
    try:
        # Permissions are no barrier to root.
        try:
            open(path, "r+b").close()
            pytest.skip("running as root")
        except PermissionError:
            pass
        with zova.Database.open(path) as db:
            assert db.is_read_only is True
            with pytest.raises(zova.ZovaError) as exc:
                db.exec("insert into t values (2)")
            assert exc.value.status_name == "ZOVA_READ_ONLY"
    finally:
        os.chmod(path, 0o644)
