import pytest

import zova


# Native results cannot hold an unknown code here; src/names.rs and the Rust
# crate inject them. This is how such an error looks to a coordinator.
def _unknown_code():
    error = zova.UnknownCodeError("unknown prepared outcome code 77")
    error.status = 0
    error.status_name = "ZOVA_UNKNOWN_CODE"
    error.what = "prepared outcome"
    error.code = 77
    return error


def test_an_unknown_code_is_an_error_of_its_own():
    with pytest.raises(zova.ZovaError) as caught:
        raise _unknown_code()
    assert not isinstance(caught.value, ValueError)
    assert not zova.is_definitely_not_prepared(caught.value)


def test_an_unknown_status_is_not_a_no_vote():
    error = zova.ZovaError("details")
    error.status = 999
    assert not zova.is_definitely_not_prepared(error)
