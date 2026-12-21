use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use napi::bindgen_prelude::AsyncTask;
use napi::bindgen_prelude::Uint8Array;
use napi::{Env, Result, Task};
use napi_derive::napi;

use crate::error::{invalid_argument_error, misuse_error, zova_error};
use crate::names;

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
    let policy = match options.policy.as_deref() {
        None | Some("invalidate") => zova::ReplicationPolicy::Invalidate,
        Some("retain") => zova::ReplicationPolicy::Retain,
        Some("backpressure") => zova::ReplicationPolicy::Backpressure,
        Some(_) => {
            return Err(invalid_argument_error(
                "replication policy must be \"invalidate\", \"retain\" or \"backpressure\"",
            ))
        }
    };
    Ok(zova::ReplicationOptions::default()
        .policy(policy)
        .copy_lag_limit_bytes(byte_limit(
            options.copy_lag_limit_bytes,
            "copyLagLimitBytes",
        )?)
        .retention_limit_bytes(byte_limit(
            options.retention_limit_bytes,
            "retentionLimitBytes",
        )?)
        .min_cut_interval_ms(interval_ms(options.min_cut_interval_ms)?))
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
        ts_type = "\"copy_lag\" | \"retention\" | \"discontinuity\" | \"manual\" | `unknown(${number})`"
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
    pub history_adoption_pending: bool,
    pub main_history_id: Option<String>,
    pub path_adoption_pending: u32,
    pub open_prepared_records: u32,
    pub retired_prepared_sidecars: u32,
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
            history_adoption_pending: status.history_adoption_pending,
            main_history_id: status.main_history_id,
            path_adoption_pending: status.path_adoption_pending,
            open_prepared_records: status.open_prepared_records,
            retired_prepared_sidecars: status.retired_prepared_sidecars,
            invalidation: status.invalidation.map(|i| NativeReplicationInvalidation {
                reason: names::invalidation_reason(i.reason),
                last_valid_k: i.last_valid_k as f64,
                time_ms: i.time_ms as f64,
            }),
        }
    }
}

impl TryFrom<NativeReplicationPosition> for zova::ReplicationPosition {
    type Error = napi::Error;

    fn try_from(position: NativeReplicationPosition) -> Result<Self> {
        Ok(Self {
            k: envelope_k(position.k)?,
            history_id: position.history_id,
        })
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
/// and the last envelope number in that history (`k`), 0 at its start.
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

/// The history and cut a commit token names; throws `ZOVA_INVALID_ARGUMENT`
/// for anything but a valid token.
#[cfg_attr(test, allow(dead_code))]
#[napi]
pub fn commit_token_position(token: Uint8Array) -> Result<NativeReplicationPosition> {
    Ok(parse_token(&token)?.position().map_err(zova_error)?.into())
}

fn parse_token(token: &[u8]) -> Result<zova::CommitToken> {
    zova::CommitToken::from_bytes(token).map_err(zova_error)
}

/// How long one native wait runs before a wait checks whether the standby
/// was closed, so `close` and `promote` never wait longer than this.
const WAIT_SLICE: Duration = Duration::from_millis(50);

#[napi(js_name = "NativeStandby")]
pub struct NativeStandby {
    standby: Mutex<Option<Arc<zova::Standby>>>,
    closed: Arc<AtomicBool>,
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
            standby: Mutex::new(Some(Arc::new(
                zova::Standby::open(path).map_err(zova_error)?,
            ))),
            closed: Arc::new(AtomicBool::new(false)),
        })
    }

    #[napi]
    pub fn receive(&self, envelope: Uint8Array) -> Result<()> {
        self.standby()?.receive(&envelope).map_err(zova_error)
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
        self.standby()?
            .apply(max_envelopes)
            .map(|applied| applied as f64)
            .map_err(zova_error)
    }

    #[napi]
    pub fn positions(&self) -> Result<NativeStandbyPositions> {
        let positions = self.standby()?.positions().map_err(zova_error)?;
        Ok(NativeStandbyPositions {
            received: positions.received.into(),
            applied: positions.applied.into(),
        })
    }

    #[napi]
    pub fn open_prepared_records(&self) -> Result<u32> {
        self.standby()?.open_prepared_records().map_err(zova_error)
    }

    #[napi]
    pub fn open_prepared_xids(&self) -> Result<Vec<Uint8Array>> {
        let xids = self.standby()?.open_prepared_xids().map_err(zova_error)?;
        Ok(xids
            .into_iter()
            .map(|xid| Uint8Array::new(xid.to_vec()))
            .collect())
    }

    /// Waits on the worker thread pool until `which` (`"received"` or
    /// `"applied"`) reaches the token, or `timeoutMs` passes (unset waits
    /// without limit); resolves to whether it was reached.
    #[napi(ts_return_type = "Promise<boolean>")]
    pub fn wait(
        &self,
        token: Uint8Array,
        which: String,
        timeout_ms: Option<f64>,
    ) -> Result<AsyncTask<StandbyWaitTask>> {
        let which = match which.as_str() {
            "received" => zova::StandbyPosition::Received,
            "applied" => zova::StandbyPosition::Applied,
            _ => {
                return Err(invalid_argument_error(
                    "which must be \"received\" or \"applied\"",
                ))
            }
        };
        let deadline = match timeout_ms {
            None => None,
            Some(ms) if ms.is_finite() && ms >= 0.0 => {
                Some(Instant::now() + Duration::from_secs_f64(ms.min(1e12) / 1000.0))
            }
            Some(_) => {
                return Err(invalid_argument_error(
                    "timeoutMs must be a non-negative number",
                ))
            }
        };
        Ok(AsyncTask::new(StandbyWaitTask {
            standby: Some(self.standby()?),
            closed: Arc::clone(&self.closed),
            token: parse_token(&token)?,
            which,
            deadline,
        }))
    }

    /// Promotes the standby and closes it whatever the result.
    #[napi]
    pub fn promote(&self) -> Result<NativeReplicationPosition> {
        let standby = self
            .release()
            .ok_or_else(|| misuse_error("standby is closed"))?;
        Ok(standby.promote().map_err(zova_error)?.into())
    }

    #[napi]
    pub fn close(&self) {
        drop(self.release());
    }
}

impl NativeStandby {
    fn standby(&self) -> Result<Arc<zova::Standby>> {
        if self.closed.load(Ordering::Acquire) {
            return Err(misuse_error("standby is closed"));
        }
        self.standby
            .lock()
            .map_err(|_| misuse_error("standby lock is poisoned"))?
            .clone()
            .ok_or_else(|| misuse_error("standby is closed"))
    }

    /// Refuse new calls and return the handle once no wait holds it; waits
    /// leave within one slice.
    fn release(&self) -> Option<zova::Standby> {
        self.closed.store(true, Ordering::Release);
        let mut standby = match self.standby.lock() {
            Ok(mut standby) => standby.take(),
            Err(poisoned) => poisoned.into_inner().take(),
        }?;
        loop {
            match Arc::try_unwrap(standby) {
                Ok(standby) => return Some(standby),
                Err(shared) => {
                    standby = shared;
                    std::thread::sleep(Duration::from_millis(1));
                }
            }
        }
    }
}

pub struct StandbyWaitTask {
    /// Taken by `compute`, so the handle is let go on the worker thread: a
    /// finished task is dropped on the JS thread, which `close` blocks.
    standby: Option<Arc<zova::Standby>>,
    closed: Arc<AtomicBool>,
    token: zova::CommitToken,
    which: zova::StandbyPosition,
    deadline: Option<Instant>,
}

impl Task for StandbyWaitTask {
    type Output = bool;
    type JsValue = bool;

    fn compute(&mut self) -> Result<Self::Output> {
        let standby = self
            .standby
            .take()
            .ok_or_else(|| misuse_error("standby is closed"))?;
        loop {
            if self.closed.load(Ordering::Acquire) {
                return Err(misuse_error("standby is closed"));
            }
            let slice = match self.deadline {
                None => WAIT_SLICE,
                Some(d) => WAIT_SLICE.min(d.saturating_duration_since(Instant::now())),
            };
            if standby
                .wait(&self.token, self.which, Some(slice))
                .map_err(zova_error)?
            {
                return Ok(true);
            }
            if self.deadline.is_some_and(|d| Instant::now() >= d) {
                return Ok(false);
            }
        }
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(output)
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
