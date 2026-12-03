import hashlib
import os
from pathlib import Path

import pytest

import zova

FIXTURES = Path(__file__).resolve().parents[3] / "tests" / "fixtures"
FORMAT_9_FIXTURE = FIXTURES / "format-9.zova"
FORMAT_9_SHA256 = "6d7371d9c9d45c07c568989c738f83ec9fae7470ab3c73523bdf6ab71387bc11"


def copy_fixture(tmp_path, name="migrate-source.zova"):
    source = tmp_path / name
    source.write_bytes(FORMAT_9_FIXTURE.read_bytes())
    return source


def test_fixture_matches_released_hash():
    digest = hashlib.sha256(FORMAT_9_FIXTURE.read_bytes()).hexdigest()
    assert digest == FORMAT_9_SHA256


def test_probe_format_classifies_formats(tmp_path):
    source = copy_fixture(tmp_path)
    before = source.read_bytes()

    info = zova.probe_format(str(source))
    assert info.format_version == 9
    assert info.compatibility is zova.FormatCompatibility.MIGRATABLE
    assert info.compatibility.name_value == "migratable"

    current = tmp_path / "current.zova"
    with zova.Database.create(str(current)) as db:
        db.exec("create table t(id integer)")
    info = zova.probe_format(str(current))
    assert info.format_version == 16
    assert info.compatibility is zova.FormatCompatibility.CURRENT
    assert info.compatibility.name_value == "current"

    assert source.read_bytes() == before


def test_probe_format_rejects_non_zova_paths(tmp_path):
    path = tmp_path / "not-zova.txt"
    path.write_bytes(b"not a zova file")
    with pytest.raises(zova.ZovaError) as exc:
        zova.probe_format(str(path))
    assert exc.value.status_name == "ZOVA_NOT_ZOVA_PATH"


def test_migrate_fixture_forward_and_reopen(tmp_path):
    source = copy_fixture(tmp_path)
    destination = tmp_path / "migrate-destination.zova"
    before = source.read_bytes()

    zova.migrate_database(str(source), str(destination))

    info = zova.probe_format(str(destination))
    assert info.format_version == 16
    assert info.compatibility is zova.FormatCompatibility.CURRENT
    assert source.read_bytes() == before

    with zova.Database.open(str(destination)) as db:
        with db.prepare("select count(*) from user_documents") as stmt:
            assert stmt.step() == zova.Step.ROW
            assert stmt.column_int(0) == 3
            assert stmt.step() == zova.Step.DONE
        with db.prepare("select value from user_settings where key = 'theme'") as stmt:
            assert stmt.step() == zova.Step.ROW
            assert stmt.column_text(0) == "dark;light\nwith\ndelimiter"
            assert stmt.step() == zova.Step.DONE
        db.exec("create table post_migration(id integer primary key, note text)")
        db.exec("insert into post_migration(note) values ('hello')")


def test_migrate_no_verify_flag(tmp_path):
    source = copy_fixture(tmp_path)
    destination = tmp_path / "migrate-no-verify.zova"

    zova.migrate_database(str(source), str(destination), verify=False)
    info = zova.probe_format(str(destination))
    assert info.format_version == 16
    assert info.compatibility is zova.FormatCompatibility.CURRENT


def test_migrate_failure_statuses(tmp_path):
    source = copy_fixture(tmp_path)
    destination = tmp_path / "migrate-fail-destination.zova"
    destination.write_bytes(b"occupied")

    with pytest.raises(zova.ZovaError) as exc:
        zova.migrate_database(str(source), str(destination))
    assert exc.value.status_name == "ZOVA_DESTINATION_EXISTS"

    with pytest.raises(zova.ZovaError) as exc:
        zova.migrate_database(str(tmp_path / "missing.zova"), str(destination))
    assert exc.value.status_name == "ZOVA_CANT_OPEN"


def test_public_format_surface_is_coherent():
    # The advertised names must all resolve on the package itself.
    assert zova.FormatInfo is not None
    assert callable(zova.probe_format)
    assert callable(zova.migrate_database)

    # `from zova import *` must succeed and expose every __all__ entry.
    namespace = {}
    exec("from zova import *", namespace)
    for name in zova.__all__:
        assert name in namespace, f"__all__ entry {name!r} is not importable"
        assert getattr(zova, name) is namespace[name]

    # The probe result type carries the public enum, not a raw code or string.
    field = zova.FormatInfo.__dataclass_fields__["compatibility"]
    assert field.type is zova.FormatCompatibility


def test_migrate_current_format_reports_no_migration_path(tmp_path):
    current = tmp_path / "current-source.zova"
    destination = tmp_path / "current-destination.zova"
    with zova.Database.create(str(current)) as db:
        db.exec("create table t(id integer)")

    with pytest.raises(zova.ZovaError) as exc:
        zova.migrate_database(str(current), str(destination))
    assert exc.value.status_name == "ZOVA_NO_MIGRATION_PATH"
    assert "already a Zova 2 database" in str(exc.value)
    assert not destination.exists()


def test_migrate_with_empty_extension_options_matches_plain_migrate(tmp_path):
    source = copy_fixture(tmp_path)
    destination = tmp_path / "migrate-ext-empty.zova"
    before = source.read_bytes()

    zova.migrate_database(
        str(source), str(destination), extension_bundles=[], trust_store_path=None
    )

    info = zova.probe_format(str(destination))
    assert info.format_version == 16
    assert info.compatibility is zova.FormatCompatibility.CURRENT
    assert source.read_bytes() == before


def test_migrate_with_unloadable_bundle_fails_without_output(tmp_path):
    source = copy_fixture(tmp_path)
    destination = tmp_path / "migrate-ext-missing.zova"
    trust_store = tmp_path / "trust.json"

    with pytest.raises(zova.ZovaError):
        zova.migrate_database(
            str(source),
            str(destination),
            extension_bundles=[str(tmp_path / "missing.zovaext")],
            trust_store_path=str(trust_store),
        )
    assert not destination.exists()
    assert not trust_store.exists()
    assert sorted(p.name for p in tmp_path.iterdir()) == ["migrate-source.zova"]


def test_migrate_selects_the_destination_commit_protocol(tmp_path):
    source = copy_fixture(tmp_path)

    plain = tmp_path / "plain.zova"
    zova.migrate_database(str(source), str(plain), commit_protocol="plain_wal")
    with zova.Database.open(str(plain)) as db:
        assert db.commit_protocol == "plain_wal"

    default = tmp_path / "default.zova"
    zova.migrate_database(str(source), str(default))
    with zova.Database.open(str(default)) as db:
        # CWAL, or plain WAL from a native library built without CWAL.
        assert db.commit_protocol in ("cwal", "plain_wal")
        if os.environ.get("ZOVA_REQUIRE_CWAL") == "1":
            assert db.commit_protocol == "cwal"

    with pytest.raises(ValueError):
        zova.migrate_database(str(source), str(tmp_path / "bogus.zova"), commit_protocol="bogus")
    assert not (tmp_path / "bogus.zova").exists()
