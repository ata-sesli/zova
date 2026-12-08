use std::sync::Mutex;

use napi::bindgen_prelude::Uint8Array;
use napi::Result;
use napi_derive::napi;

use crate::error::{invalid_argument_error, misuse_error, zova_error};

/// Options for `enableReplication`. A byte limit of 0 or unset selects the default limit.
#[napi(object)]
pub struct NativeReplicationOptions {
    /// `"invalidate"` (the default), `"retain"` or `"backpressure"`.
    #[napi(ts_type = "\"invalidate\" | \"retain\" | \"backpressure\"")]
    pub policy: Option<String>,
    pub copy_lag_limit_bytes: Option<f64>,
    pub retention_limit_bytes: Option<f64>,
}

pub(crate) fn replication_options(
    options: Option<NativeReplicationOptions>,
) -> Result<zova::ReplicationOptions> {
    let Some(options) = options else {
        return Ok(zova::ReplicationOptions::default());
    };
    Ok(zova::ReplicationOptions {
        policy: match options.policy.as_deref() {
            None | Some("invalidate") => zova::ReplicationPolicy::Invalidate,
            Some("retain") => zova::ReplicationPolicy::Retain,
            Some("backpressure") => zova::ReplicationPolicy::Backpressure,
            Some(_) => {
                return Err(invalid_argument_error(
                    "replication policy must be \"invalidate\", \"retain\" or \"backpressure\"",
                ))
            }
        },
        copy_lag_limit_bytes: byte_limit(options.copy_lag_limit_bytes, "copyLagLimitBytes")?,
        retention_limit_bytes: byte_limit(options.retention_limit_bytes, "retentionLimitBytes")?,
    })
}

fn byte_limit(value: Option<f64>, name: &str) -> Result<u64> {
    match value {
        None => Ok(0),
        Some(value) if value >= 0.0 && value.fract() == 0.0 && value <= 9_007_199_254_740_991.0 => {
            Ok(value as u64)
        }
        Some(_) => Err(invalid_argument_error(format!(
            "{name} must be a non-negative safe integer"
        ))),
    }
}

/// A replication position: the history id as 32 lowercase hex characters
/// and the number of commits in that history (`k`).
#[napi(object)]
pub struct NativeReplicationPosition {
    pub history_id: String,
    pub k: f64,
}

impl From<zova::ReplicationPosition> for NativeReplicationPosition {
    fn from(position: zova::ReplicationPosition) -> Self {
        Self {
            history_id: position.history_id,
            k: position.k as f64,
        }
    }
}

#[napi(object)]
pub struct NativeStandbyPositions {
    pub received: NativeReplicationPosition,
    pub applied: NativeReplicationPosition,
}

#[napi(js_name = "NativeStandby")]
pub struct NativeStandby {
    standby: Mutex<Option<zova::Standby>>,
}

#[napi]
impl NativeStandby {
    #[napi]
    pub fn create(path: String, bootstrap_dir: String) -> Result<()> {
        zova::Standby::create(path, bootstrap_dir).map_err(zova_error)
    }

    #[napi(factory)]
    pub fn open(path: String) -> Result<Self> {
        Ok(Self {
            standby: Mutex::new(Some(zova::Standby::open(path).map_err(zova_error)?)),
        })
    }

    #[napi]
    pub fn receive(&self, envelope: Uint8Array) -> Result<()> {
        self.with(|standby| standby.receive(&envelope))
    }

    #[napi]
    pub fn apply(&self, max_envelopes: Option<f64>) -> Result<f64> {
        let max_envelopes = match max_envelopes {
            None => 0,
            Some(value)
                if value >= 0.0 && value.fract() == 0.0 && value <= 9_007_199_254_740_991.0 =>
            {
                value as u64
            }
            Some(_) => {
                return Err(invalid_argument_error(
                    "maxEnvelopes must be a non-negative safe integer",
                ))
            }
        };
        self.with(|standby| standby.apply(max_envelopes))
            .map(|applied| applied as f64)
    }

    #[napi]
    pub fn positions(&self) -> Result<NativeStandbyPositions> {
        let positions = self.with(|standby| standby.positions())?;
        Ok(NativeStandbyPositions {
            received: positions.received.into(),
            applied: positions.applied.into(),
        })
    }

    #[napi]
    pub fn close(&self) {
        if let Ok(mut standby) = self.standby.lock() {
            standby.take();
        }
    }
}

impl NativeStandby {
    fn with<T>(&self, run: impl FnOnce(&mut zova::Standby) -> zova::Result<T>) -> Result<T> {
        let mut standby = self
            .standby
            .lock()
            .map_err(|_| misuse_error("standby lock is poisoned"))?;
        let standby = standby
            .as_mut()
            .ok_or_else(|| misuse_error("standby is closed"))?;
        run(standby).map_err(zova_error)
    }
}
