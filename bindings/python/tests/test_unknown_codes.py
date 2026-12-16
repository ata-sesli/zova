import pytest

import zova


# Native results cannot hold an unknown code here; src/names.rs and the Rust
# crate inject them. This is how such an error looks to a coordinator.
def _unknown_code(what):
    error = zova.UnknownCodeError(f"unknown {what} code 77")
    error.status = 0
    error.status_name = "ZOVA_UNKNOWN_CODE"
    error.what = what
    error.code = 77
    return error


# After either one the transaction may be prepared: never a no vote.
@pytest.mark.parametrize("what", ["prepared outcome", "prepared token state"])
def test_an_unknown_code_is_an_error_of_its_own(what):
    with pytest.raises(zova.ZovaError) as caught:
        raise _unknown_code(what)
    assert not isinstance(caught.value, ValueError)
    assert not zova.is_definitely_not_prepared(caught.value)


def test_an_unknown_status_is_not_a_no_vote():
    error = zova.ZovaError("details")
    error.status = 999
    assert not zova.is_definitely_not_prepared(error)
