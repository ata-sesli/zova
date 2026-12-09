use std::sync::{Arc, Mutex};

use napi::bindgen_prelude::AsyncTask;
use napi::bindgen_prelude::Uint8Array;
use napi::{Env, Result, Task};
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
    /// The producer's minimum time between cuts in milliseconds; 0 or unset
    /// selects the default (50 ms).
    pub min_cut_interval_ms: Option<f64>,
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
        min_cut_interval_ms: interval_ms(options.min_cut_interval_ms)?,
    })
}

fn interval_ms(value: Option<f64>) -> Result<u32> {
    match value {
        None => Ok(0),
        Some(value) if value >= 0.0 && value.fract() == 0.0 && value <= u32::MAX as f64 => {
            Ok(value as u32)
        }
        Some(_) => Err(invalid_argument_error(
            "minCutIntervalMs must be a non-negative 32-bit integer",
        )),
    }
}

/// Why a replication history was invalidated.
#[napi(object)]
pub struct NativeReplicationInvalidation {
    #[napi(
        ts_type = "\"copy_lag\" | \"retention\" | \"discontinuity\" | \"manual\" | \"unknown\""
    )]
    pub reason: String,
    pub last_valid_k: f64,
    /// Unix milliseconds, one-second precision.
    pub time_ms: f64,
}

#[napi(object)]
pub struct NativeReplicationStatus {
    pub enabled: bool,
    pub history_id: String,
    pub last_k: f64,
    pub copy_lag_bytes: f64,
    pub retained_bytes: f64,
    pub producer_running: bool,
    pub invalidation: Option<NativeReplicationInvalidation>,
}

impl From<zova::ReplicationStatus> for NativeReplicationStatus {
    fn from(status: zova::ReplicationStatus) -> Self {
        Self {
            enabled: status.enabled,
            history_id: status.history_id,
            last_k: status.last_k as f64,
            copy_lag_bytes: status.copy_lag_bytes as f64,
            retained_bytes: status.retained_bytes as f64,
            producer_running: status.producer_running,
            invalidation: status.invalidation.map(|i| NativeReplicationInvalidation {
                reason: match i.reason {
                    Some(zova::InvalidationReason::CopyLag) => "copy_lag",
                    Some(zova::InvalidationReason::Retention) => "retention",
                    Some(zova::InvalidationReason::Discontinuity) => "discontinuity",
                    Some(zova::InvalidationReason::Manual) => "manual",
                    _ => "unknown",
                }
                .to_owned(),
                last_valid_k: i.last_valid_k as f64,
                time_ms: i.time_ms as f64,
            }),
        }
    }
}

pub(crate) fn envelope_k(value: f64) -> Result<u64> {
    if value >= 0.0 && value.fract() == 0.0 && value <= 9_007_199_254_740_991.0 {
        Ok(value as u64)
    } else {
        Err(invalid_argument_error(
            "k must be a non-negative safe integer",
        ))
    }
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

#[napi(js_name = "NativeProducer")]
pub struct NativeProducer {
    producer: Mutex<Option<Arc<zova::Producer>>>,
}

#[napi]
impl NativeProducer {
    #[napi(factory)]
    pub fn open(path: String, min_cut_interval_ms: Option<f64>) -> Result<Self> {
        let producer = zova::Producer::open(
            path,
            zova::ProducerOptions {
                min_cut_interval_ms: interval_ms(min_cut_interval_ms)?,
            },
        )
        .map_err(zova_error)?;
        Ok(Self {
            producer: Mutex::new(Some(Arc::new(producer))),
        })
    }

    /// Runs the producer on the worker thread pool until `stop` or `close`.
    #[napi(ts_return_type = "Promise<void>")]
    pub fn run(&self) -> Result<AsyncTask<ProducerRunTask>> {
        Ok(AsyncTask::new(ProducerRunTask {
            producer: self.producer()?,
        }))
    }

    #[napi]
    pub fn stop(&self) -> Result<()> {
        self.producer()?.stop();
        Ok(())
    }

    #[napi]
    pub fn close(&self) {
        let producer = match self.producer.lock() {
            Ok(mut producer) => producer.take(),
            Err(poisoned) => poisoned.into_inner().take(),
        };
        if let Some(producer) = producer {
            producer.stop();
        }
    }
}

impl NativeProducer {
    fn producer(&self) -> Result<Arc<zova::Producer>> {
        self.producer
            .lock()
            .map_err(|_| misuse_error("producer lock is poisoned"))?
            .clone()
            .ok_or_else(|| misuse_error("producer is closed"))
    }
}

pub struct ProducerRunTask {
    producer: Arc<zova::Producer>,
}

impl Task for ProducerRunTask {
    type Output = ();
    type JsValue = ();

    fn compute(&mut self) -> Result<Self::Output> {
        self.producer.run().map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, _: Self::Output) -> Result<Self::JsValue> {
        Ok(())
    }
}
