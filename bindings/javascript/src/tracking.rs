//! Change tracking (#413): native objects and the synchronous calls.

use napi::bindgen_prelude::{BigInt, Either4, Uint8Array};
use napi::Result;
use napi_derive::napi;

use crate::database::NativeDatabase;
use crate::error::{invalid_argument_error, zova_error};
use crate::names;

/// A key or row value: null, a 64-bit integer, a float, text or bytes.
pub type NativeTrackingValue = Option<Either4<BigInt, f64, String, Uint8Array>>;

/// Budgets that bound a tracked table's retained history.
#[napi(object)]
pub struct NativeTrackingBudgets {
    /// Retained log rows (changed keys); above 0.
    pub keys: f64,
    /// Retained logical bytes; above 0.
    pub bytes: f64,
    /// Hard limit on retained history, in budgets; 0 or unset selects 2.
    pub retained_multiplier: Option<u32>,
    /// Hard limit on reclaimable history, in budgets; 0 or unset selects 1.
    pub reclaimable_multiplier: Option<u32>,
}

/// When a consumer expires on its own; 0 or unset means no limit.
#[napi(object)]
pub struct NativeTrackingConsumerOptions {
    /// Revisions the head may run past the consumer's acknowledged revision.
    pub lag_limit: Option<f64>,
    /// Wall-clock milliseconds since the last acknowledgement.
    pub lease_ms: Option<f64>,
}

#[napi(object)]
pub struct NativeTrackingReadOptions {
    /// Entries per page; 0 or unset selects 1000.
    pub limit: Option<u32>,
    /// Read no rows.
    pub keys_only: Option<bool>,
}

#[napi(object)]
pub struct NativeTrackingEntry {
    pub revision: f64,
    #[napi(ts_type = "Array<bigint | number | string | Uint8Array | null>")]
    pub key: Vec<NativeTrackingValue>,
    /// The row's values in the page's column order; null when the row is
    /// deleted or the page was read keys-only.
    #[napi(ts_type = "Array<bigint | number | string | Uint8Array | null> | null")]
    pub row: Option<Vec<NativeTrackingValue>>,
    pub deleted: bool,
}

#[napi(object)]
pub struct NativeTrackingPage {
    pub entries: Vec<NativeTrackingEntry>,
    pub columns: Vec<String>,
    pub cursor: Uint8Array,
    pub ack_revision: f64,
    pub head: f64,
    pub reached_head: bool,
}

#[napi(object)]
pub struct NativeTrackingConsumerStatus {
    pub name: String,
    pub revision: f64,
    pub lag: f64,
    #[napi(
        ts_type = "\"key_budget\" | \"byte_budget\" | \"lag_limit\" | \"lease\" | `unknown(${number})` | null"
    )]
    pub expiry: Option<String>,
    pub stale: bool,
}

#[napi(object)]
pub struct NativeTrackingStatus {
    pub id: f64,
    /// Null once the table was dropped.
    pub table: Option<String>,
    pub incarnation: f64,
    pub head: f64,
    pub floor: f64,
    pub rows_retained: f64,
    pub bytes_retained: f64,
    pub rows_reclaimable: f64,
    pub bytes_reclaimable: f64,
    pub budgets: NativeTrackingBudgets,
    pub enforcement_behind: bool,
    pub oversized_revision: bool,
    pub refused: f64,
    /// Null unless asked for.
    pub physical_pages: Option<f64>,
    pub consumers: Vec<NativeTrackingConsumerStatus>,
}

fn whole(value: f64, name: &str) -> Result<i64> {
    if value >= 0.0 && value.fract() == 0.0 && value <= 9_007_199_254_740_991.0 {
        Ok(value as i64)
    } else {
        Err(invalid_argument_error(format!(
            "{name} must be a non-negative safe integer"
        )))
    }
}

pub(crate) fn budgets(budgets: NativeTrackingBudgets) -> Result<zova::TrackingBudgets> {
    Ok(zova::TrackingBudgets {
        keys: whole(budgets.keys, "keys")? as u64,
        bytes: whole(budgets.bytes, "bytes")? as u64,
        retained_multiplier: budgets.retained_multiplier.unwrap_or(0),
        reclaimable_multiplier: budgets.reclaimable_multiplier.unwrap_or(0),
    })
}

pub(crate) fn consumer_options(
    options: Option<NativeTrackingConsumerOptions>,
) -> Result<zova::TrackingConsumerOptions> {
    let Some(options) = options else {
        return Ok(zova::TrackingConsumerOptions::default());
    };
    Ok(zova::TrackingConsumerOptions {
        lag_limit: whole(options.lag_limit.unwrap_or(0.0), "lagLimit")?,
        lease_ms: whole(options.lease_ms.unwrap_or(0.0), "leaseMs")?,
    })
}

pub(crate) fn read_options(
    options: Option<NativeTrackingReadOptions>,
) -> zova::TrackingReadOptions {
    options.map_or_else(zova::TrackingReadOptions::default, |o| {
        zova::TrackingReadOptions {
            limit: o.limit.unwrap_or(0),
            keys_only: o.keys_only.unwrap_or(false),
        }
    })
}

pub(crate) fn revision(value: f64) -> Result<i64> {
    if value.fract() == 0.0 && value.abs() <= 9_007_199_254_740_991.0 {
        Ok(value as i64)
    } else {
        Err(invalid_argument_error("revision must be a safe integer"))
    }
}

pub(crate) fn expiry_name(expiry: Option<zova::TrackingExpiry>) -> Option<String> {
    expiry.map(names::tracking_expiry)
}

fn value(value: zova::TrackingValue) -> NativeTrackingValue {
    match value {
        zova::TrackingValue::Null => None,
        zova::TrackingValue::Integer(v) => Some(Either4::A(BigInt::from(v))),
        zova::TrackingValue::Float(v) => Some(Either4::B(v)),
        zova::TrackingValue::Text(v) => Some(Either4::C(v)),
        zova::TrackingValue::Blob(v) => Some(Either4::D(Uint8Array::new(v))),
    }
}

impl TryFrom<zova::TrackingPage> for NativeTrackingPage {
    type Error = napi::Error;

    fn try_from(page: zova::TrackingPage) -> Result<Self> {
        Ok(Self {
            entries: page
                .entries
                .into_iter()
                .map(|entry| {
                    let (row, deleted) = match entry.row {
                        zova::TrackingRow::Present(values) => {
                            (Some(values.into_iter().map(value).collect()), false)
                        }
                        zova::TrackingRow::Deleted => (None, true),
                        zova::TrackingRow::NotRead => (None, false),
                        // A state this binding was not updated for; it has no number.
                        _ => {
                            return Err(zova_error(zova::Error::UnknownCode {
                                what: "tracking row state",
                                code: -1,
                            }))
                        }
                    };
                    Ok(NativeTrackingEntry {
                        revision: entry.revision as f64,
                        key: entry.key.into_iter().map(value).collect(),
                        row,
                        deleted,
                    })
                })
                .collect::<Result<_>>()?,
            columns: page.columns,
            cursor: Uint8Array::new(page.cursor),
            ack_revision: page.ack_revision as f64,
            head: page.head as f64,
            reached_head: page.reached_head,
        })
    }
}

impl From<zova::TrackingStatus> for NativeTrackingStatus {
    fn from(status: zova::TrackingStatus) -> Self {
        Self {
            id: status.id as f64,
            table: status.table,
            incarnation: status.incarnation as f64,
            head: status.head as f64,
            floor: status.floor as f64,
            rows_retained: status.rows_retained as f64,
            bytes_retained: status.bytes_retained as f64,
            rows_reclaimable: status.rows_reclaimable as f64,
            bytes_reclaimable: status.bytes_reclaimable as f64,
            budgets: NativeTrackingBudgets {
                keys: status.budgets.keys as f64,
                bytes: status.budgets.bytes as f64,
                retained_multiplier: Some(status.budgets.retained_multiplier),
                reclaimable_multiplier: Some(status.budgets.reclaimable_multiplier),
            },
            enforcement_behind: status.enforcement_behind,
            oversized_revision: status.oversized_revision,
            refused: status.refused as f64,
            physical_pages: status.physical_pages.map(|p| p as f64),
            consumers: status
                .consumers
                .into_iter()
                .map(|c| NativeTrackingConsumerStatus {
                    name: c.name,
                    revision: c.revision as f64,
                    lag: c.lag as f64,
                    expiry: expiry_name(c.expiry),
                    stale: c.stale,
                })
                .collect(),
        }
    }
}

#[napi]
impl NativeDatabase {
    #[napi]
    pub fn track_table(&self, table: String, budgets: NativeTrackingBudgets) -> Result<()> {
        let budgets = self::budgets(budgets)?;
        self.state
            .database()?
            .track_table(&table, budgets)
            .map_err(zova_error)
    }

    #[napi]
    pub fn untrack_table(&self, table: String) -> Result<()> {
        self.state
            .database()?
            .untrack_table(&table)
            .map_err(zova_error)
    }

    #[napi]
    pub fn set_tracking_budgets(
        &self,
        table: String,
        budgets: NativeTrackingBudgets,
    ) -> Result<()> {
        let budgets = self::budgets(budgets)?;
        self.state
            .database()?
            .set_tracking_budgets(&table, budgets)
            .map_err(zova_error)
    }

    #[napi]
    pub fn register_tracking_consumer(
        &self,
        table: String,
        consumer: String,
        options: Option<NativeTrackingConsumerOptions>,
    ) -> Result<f64> {
        let options = consumer_options(options)?;
        Ok(self
            .state
            .database()?
            .register_tracking_consumer(&table, &consumer, options)
            .map_err(zova_error)? as f64)
    }

    #[napi]
    pub fn unregister_tracking_consumer(&self, table: String, consumer: String) -> Result<()> {
        self.state
            .database()?
            .unregister_tracking_consumer(&table, &consumer)
            .map_err(zova_error)
    }

    #[napi(
        ts_return_type = "\"key_budget\" | \"byte_budget\" | \"lag_limit\" | \"lease\" | `unknown(${number})` | null"
    )]
    pub fn tracking_consumer_expiry(
        &self,
        table: String,
        consumer: String,
    ) -> Result<Option<String>> {
        Ok(expiry_name(
            self.state
                .database()?
                .tracking_consumer_expiry(&table, &consumer)
                .map_err(zova_error)?,
        ))
    }

    #[napi]
    pub fn read_tracking_page(
        &self,
        table: String,
        consumer: String,
        cursor: Option<Uint8Array>,
        options: Option<NativeTrackingReadOptions>,
    ) -> Result<NativeTrackingPage> {
        self.state
            .database()?
            .read_tracking_page(&table, &consumer, cursor.as_deref(), read_options(options))
            .map_err(zova_error)?
            .try_into()
    }

    #[napi]
    pub fn acknowledge_tracking(
        &self,
        table: String,
        consumer: String,
        revision: f64,
    ) -> Result<()> {
        let revision = self::revision(revision)?;
        self.state
            .database()?
            .acknowledge_tracking(&table, &consumer, revision)
            .map_err(zova_error)
    }

    #[napi]
    pub fn maintain_tracking(&self, table: String) -> Result<bool> {
        self.state
            .database()?
            .maintain_tracking(&table)
            .map_err(zova_error)
    }

    #[napi]
    pub fn reset_tracking(&self, table: String) -> Result<()> {
        self.state
            .database()?
            .reset_tracking(&table)
            .map_err(zova_error)
    }

    #[napi]
    pub fn tracking_status(
        &self,
        table: String,
        physical_pages: Option<bool>,
    ) -> Result<NativeTrackingStatus> {
        Ok(self
            .state
            .database()?
            .tracking_status(&table, physical_pages.unwrap_or(false))
            .map_err(zova_error)?
            .into())
    }
}
