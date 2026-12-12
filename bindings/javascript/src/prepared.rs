//! Prepared transactions (2.0 alpha surface, #410).

use napi::bindgen_prelude::Uint8Array;
use napi::Result;
use napi_derive::napi;

use crate::error::invalid_argument_error;

/// A member a preparable transaction declares: `kind` "main", or "object",
/// "vector" or "graph" with the bound store's `name` (absent: "default").
#[napi(object)]
pub struct NativePreparedMember {
    pub kind: String,
    pub name: Option<String>,
}

/// What `resolvePrepared` recorded.
#[napi(object)]
pub struct NativePreparedResolution {
    pub outcome: String,
    pub recorded: bool,
}

/// An outstanding prepared transaction.
#[napi(object)]
pub struct NativePreparedTransaction {
    pub xid: Uint8Array,
    pub installed: bool,
}

pub(crate) fn xid(bytes: &Uint8Array) -> Result<zova::PreparedXid> {
    bytes
        .as_ref()
        .try_into()
        .map_err(|_| invalid_argument_error("a prepared-transaction id is 16 bytes"))
}

pub(crate) fn decision(value: &str) -> Result<zova::Decision> {
    match value {
        "commit" => Ok(zova::Decision::Commit),
        "abort" => Ok(zova::Decision::Abort),
        _ => Err(invalid_argument_error(
            "decision must be \"commit\" or \"abort\"",
        )),
    }
}

pub(crate) fn outcome_name(outcome: zova::PreparedOutcome) -> String {
    match outcome {
        zova::PreparedOutcome::Prepared => "prepared",
        zova::PreparedOutcome::Committed => "committed",
        zova::PreparedOutcome::Aborted => "aborted",
        _ => "unknown",
    }
    .to_owned()
}

pub(crate) fn members(values: Vec<NativePreparedMember>) -> Result<Vec<zova::PreparedMember>> {
    values
        .into_iter()
        .map(|member| {
            if member.kind == "main" {
                return Ok(zova::PreparedMember::Main);
            }
            Ok(zova::PreparedMember::Store {
                kind: crate::database::parse_store_role(&member.kind)?,
                name: member
                    .name
                    .unwrap_or_else(|| zova::DEFAULT_STORE_NAME.to_owned()),
            })
        })
        .collect()
}

impl From<zova::Resolution> for NativePreparedResolution {
    fn from(resolution: zova::Resolution) -> Self {
        Self {
            outcome: outcome_name(resolution.outcome),
            recorded: resolution.recorded,
        }
    }
}

impl From<zova::PreparedTransaction> for NativePreparedTransaction {
    fn from(entry: zova::PreparedTransaction) -> Self {
        Self {
            xid: Uint8Array::new(entry.xid.to_vec()),
            installed: entry.installed,
        }
    }
}
