use pyo3::exceptions::{PyException, PyRuntimeError, PyValueError};
use pyo3::prelude::*;
use pyo3::{create_exception, PyTypeInfo};

create_exception!(zova._native, ZovaError, PyException);
create_exception!(
    zova._native,
    UnknownCodeError,
    ZovaError,
    "The native call completed, but its result holds a code this package does \
     not know, from a newer native library. What the call changed stays \
     changed. `what` names the kind of code and `code` is the number; `status` \
     is 0 and `status_name` \"ZOVA_UNKNOWN_CODE\"."
);
create_exception!(zova._native, ClosedHandleError, PyRuntimeError);

pub(crate) fn closed_error(kind: &str) -> PyErr {
    ClosedHandleError::new_err(format!("{kind} is closed"))
}

pub(crate) fn zova_error(err: zova_rust::Error) -> PyErr {
    match &err {
        zova_rust::Error::Zova {
            status,
            status_name,
            message,
        } => Python::attach(|py| {
            let display = err.to_string();
            let exc = match ZovaError::type_object(py).call1((display.clone(),)) {
                Ok(exc) => exc,
                Err(_) => return ZovaError::new_err(display),
            };
            let _ = exc.setattr("status", status.raw());
            let _ = exc.setattr("status_name", status_name.clone());
            let _ = exc.setattr("message", message.clone());
            PyErr::from_value(exc)
        }),
        // Not a ValueError: the call completed.
        zova_rust::Error::UnknownCode { what, code } => Python::attach(|py| {
            let display = err.to_string();
            let exc = match UnknownCodeError::type_object(py).call1((display.clone(),)) {
                Ok(exc) => exc,
                Err(_) => return UnknownCodeError::new_err(display),
            };
            let _ = exc.setattr("status", 0);
            let _ = exc.setattr("status_name", "ZOVA_UNKNOWN_CODE");
            let _ = exc.setattr("message", display);
            let _ = exc.setattr("what", *what);
            let _ = exc.setattr("code", *code);
            PyErr::from_value(exc)
        }),
        // A value the binding refused before the native call.
        _ => PyValueError::new_err(err.to_string()),
    }
}
