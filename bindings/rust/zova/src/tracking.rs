//! Change tracking (#413): a net-change log of the keys a table of `main`
//! changed, by revision, read by named consumers in pages and acknowledged
//! by them. See `docs/change-tracking.md`.
//!
//! Every handle except a replication standby tracks the writes it makes; a
//! plain SQLite connection cannot write a tracked table.

use crate::database::cstring;
use crate::error::{Error, Result};
use crate::sized::{read_element, struct_size};
use crate::Database;
use std::ffi::CStr;
use std::ptr;

/// Budgets that bound a tracked table's retained history. Past a budget the
/// oldest revisions are dropped and the consumers that still need them
/// expire; past a hard limit (a multiple of the budgets) writes to the table
/// fail with [`crate::Status::TrackingBackpressure`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct TrackingBudgets {
    /// Retained log rows (changed keys); must be above 0.
    pub keys: u64,
    /// Retained logical bytes; must be above 0.
    pub bytes: u64,
    /// Hard limit on retained history, in budgets; 0 selects 2.
    pub retained_multiplier: u32,
    /// Hard limit on reclaimable history, in budgets; 0 selects 1.
    pub reclaimable_multiplier: u32,
}

impl TrackingBudgets {
    fn to_raw(self) -> zova_sys::zova_tracking_budgets {
        zova_sys::zova_tracking_budgets {
            keys: self.keys,
            bytes: self.bytes,
            retained_multiplier: self.retained_multiplier,
            reclaimable_multiplier: self.reclaimable_multiplier,
        }
    }

    fn from_raw(raw: &zova_sys::zova_tracking_budgets) -> Self {
        Self {
            keys: raw.keys,
            bytes: raw.bytes,
            retained_multiplier: raw.retained_multiplier,
            reclaimable_multiplier: raw.reclaimable_multiplier,
        }
    }
}

/// When a consumer expires on its own. 0 means no limit.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct TrackingConsumerOptions {
    /// Expire when the head is more than this many revisions past the
    /// consumer's acknowledged revision.
    pub lag_limit: i64,
    /// Expire when the last acknowledgement (or the registration) is older
    /// than this, by the wall clock. Clock jumps move lease expiry only.
    pub lease_ms: i64,
}

/// Why a consumer expired.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum TrackingExpiry {
    KeyBudget,
    ByteBudget,
    LagLimit,
    Lease,
    /// A code this binding does not know, from a newer native library: the
    /// consumer expired.
    Unknown(u32),
}

impl TrackingExpiry {
    fn from_raw(code: u32) -> Option<Self> {
        match code {
            zova_sys::ZOVA_TRACKING_EXPIRY_KEY_BUDGET => Some(Self::KeyBudget),
            zova_sys::ZOVA_TRACKING_EXPIRY_BYTE_BUDGET => Some(Self::ByteBudget),
            zova_sys::ZOVA_TRACKING_EXPIRY_LAG_LIMIT => Some(Self::LagLimit),
            zova_sys::ZOVA_TRACKING_EXPIRY_LEASE => Some(Self::Lease),
            zova_sys::ZOVA_TRACKING_EXPIRY_NONE => None,
            _ => Some(Self::Unknown(code)),
        }
    }
}

/// A key or row value.
#[derive(Debug, Clone, PartialEq)]
pub enum TrackingValue {
    Null,
    Integer(i64),
    Float(f64),
    Text(String),
    Blob(Vec<u8>),
}

/// What a page says about the row a changed key names, as of the page's
/// snapshot.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub enum TrackingRow {
    /// The page was read with `keys_only`.
    NotRead,
    /// The row's values, in the page's column order.
    Present(Vec<TrackingValue>),
    /// No row has the key.
    Deleted,
}

/// One changed key at the revision of its latest change.
#[derive(Debug, Clone, PartialEq)]
pub struct TrackingEntry {
    pub revision: i64,
    /// The rowid, or the PRIMARY KEY columns in order.
    pub key: Vec<TrackingValue>,
    pub row: TrackingRow,
}

/// A page of changes, read in one snapshot.
#[derive(Debug, Clone, PartialEq)]
pub struct TrackingPage {
    pub entries: Vec<TrackingEntry>,
    pub columns: Vec<String>,
    /// Opaque; resumes after this page. Bound to the table's tracking, its
    /// history and the consumer's registration.
    pub cursor: Vec<u8>,
    /// Every change through this revision is in this page or an earlier one
    /// of the sequence: acknowledge it once they are applied.
    pub ack_revision: i64,
    pub head: i64,
    /// No entry follows in the snapshot.
    pub reached_head: bool,
}

/// Options for [`Database::read_tracking_page`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct TrackingReadOptions {
    /// Entries per page; 0 selects 1000.
    pub limit: u32,
    /// Read no rows.
    pub keys_only: bool,
}

/// One consumer in [`TrackingStatus`].
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct TrackingConsumerStatus {
    pub name: String,
    /// The acknowledged revision.
    pub revision: i64,
    pub lag: i64,
    pub expiry: Option<TrackingExpiry>,
    /// Registered before the last reset.
    pub stale: bool,
}

/// A tracked table's state.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct TrackingStatus {
    /// For diagnostics: a new id after untrack and track.
    pub id: i64,
    /// `None` when the table was dropped (orphaned).
    pub table: Option<String>,
    pub incarnation: i64,
    pub head: i64,
    pub floor: i64,
    pub rows_retained: i64,
    pub bytes_retained: i64,
    pub rows_reclaimable: i64,
    pub bytes_reclaimable: i64,
    pub budgets: TrackingBudgets,
    pub enforcement_behind: bool,
    pub oversized_revision: bool,
    /// Writes refused by backpressure on this handle.
    pub refused: u64,
    /// The history's pages, when asked for.
    pub physical_pages: Option<i64>,
    pub consumers: Vec<TrackingConsumerStatus>,
}

type Check<'a> = &'a mut dyn FnMut(i32) -> Result<()>;

pub(crate) fn raw_track_table(
    db: *mut zova_sys::zova_database,
    table: &str,
    budgets: TrackingBudgets,
    set: bool,
    check: Check<'_>,
) -> Result<()> {
    let table = cstring(table, "table")?;
    let request = zova_sys::zova_database_tracking_budgets_request {
        db,
        table: table.as_ptr(),
        budgets: budgets.to_raw(),
    };
    // SAFETY: the request outlives the synchronous call.
    check(unsafe {
        if set {
            zova_sys::zova_database_set_tracking_budgets(&request)
        } else {
            zova_sys::zova_database_track_table(&request)
        }
    })
}

pub(crate) fn raw_table_call(
    db: *mut zova_sys::zova_database,
    table: &str,
    call: unsafe extern "C" fn(*mut zova_sys::zova_database, *const std::os::raw::c_char) -> i32,
    check: Check<'_>,
) -> Result<()> {
    let table = cstring(table, "table")?;
    // SAFETY: the handle and the string stay valid for the synchronous call.
    check(unsafe { call(db, table.as_ptr()) })
}

pub(crate) fn raw_register(
    db: *mut zova_sys::zova_database,
    table: &str,
    consumer: &str,
    options: TrackingConsumerOptions,
    check: Check<'_>,
) -> Result<i64> {
    let table = cstring(table, "table")?;
    let consumer = cstring(consumer, "consumer")?;
    let mut revision = 0i64;
    let request = zova_sys::zova_database_register_tracking_consumer_request {
        db,
        table: table.as_ptr(),
        consumer: consumer.as_ptr(),
        options: zova_sys::zova_tracking_consumer_options {
            lag_limit: options.lag_limit,
            lease_ms: options.lease_ms,
        },
        out_revision: &mut revision,
    };
    // SAFETY: the request and output outlive the synchronous call.
    check(unsafe { zova_sys::zova_database_register_tracking_consumer(&request) })?;
    Ok(revision)
}

pub(crate) fn raw_unregister(
    db: *mut zova_sys::zova_database,
    table: &str,
    consumer: &str,
    check: Check<'_>,
) -> Result<()> {
    let table = cstring(table, "table")?;
    let consumer = cstring(consumer, "consumer")?;
    let request = zova_sys::zova_database_tracking_consumer_request {
        db,
        table: table.as_ptr(),
        consumer: consumer.as_ptr(),
    };
    // SAFETY: the request outlives the synchronous call.
    check(unsafe { zova_sys::zova_database_unregister_tracking_consumer(&request) })
}

pub(crate) fn raw_expiry(
    db: *mut zova_sys::zova_database,
    table: &str,
    consumer: &str,
    check: Check<'_>,
) -> Result<Option<TrackingExpiry>> {
    let table = cstring(table, "table")?;
    let consumer = cstring(consumer, "consumer")?;
    let mut expiry = 0u32;
    let request = zova_sys::zova_database_tracking_consumer_expiry_request {
        db,
        table: table.as_ptr(),
        consumer: consumer.as_ptr(),
        out_expiry: &mut expiry,
    };
    // SAFETY: the request and output outlive the synchronous call.
    check(unsafe { zova_sys::zova_database_tracking_consumer_expiry(&request) })?;
    Ok(TrackingExpiry::from_raw(expiry))
}

unsafe fn bytes<'a>(data: *const u8, len: usize) -> &'a [u8] {
    if data.is_null() || len == 0 {
        &[]
    } else {
        std::slice::from_raw_parts(data, len)
    }
}

unsafe fn values(raw: *const zova_sys::zova_sql_value, len: usize) -> Result<Vec<TrackingValue>> {
    if raw.is_null() || len == 0 {
        return Ok(Vec::new());
    }
    std::slice::from_raw_parts(raw, len)
        .iter()
        .map(|value| {
            let data = bytes(value.data.cast::<u8>(), value.data_len);
            Ok(match value.value_type {
                zova_sys::ZOVA_SQL_VALUE_INTEGER => TrackingValue::Integer(value.int64_value),
                zova_sys::ZOVA_SQL_VALUE_FLOAT => TrackingValue::Float(value.double_value),
                zova_sys::ZOVA_SQL_VALUE_TEXT => TrackingValue::Text(
                    String::from_utf8(data.to_vec()).map_err(|_| Error::InvalidUtf8Text)?,
                ),
                zova_sys::ZOVA_SQL_VALUE_BLOB => TrackingValue::Blob(data.to_vec()),
                zova_sys::ZOVA_SQL_VALUE_NULL => TrackingValue::Null,
                code => return Err(Error::unknown_code("SQL value type", code)),
            })
        })
        .collect()
}

unsafe fn text(raw: *const std::os::raw::c_char) -> Option<String> {
    if raw.is_null() {
        None
    } else {
        Some(CStr::from_ptr(raw).to_string_lossy().into_owned())
    }
}

unsafe fn page_from_raw(raw: &zova_sys::zova_tracking_page) -> Result<TrackingPage> {
    let mut entries = Vec::with_capacity(raw.len);
    if !raw.entries.is_null() {
        for entry in std::slice::from_raw_parts(raw.entries, raw.len) {
            let row = match entry.row_state {
                zova_sys::ZOVA_TRACKING_ROW_PRESENT => {
                    TrackingRow::Present(values(entry.row, raw.column_count)?)
                }
                zova_sys::ZOVA_TRACKING_ROW_DELETED => TrackingRow::Deleted,
                zova_sys::ZOVA_TRACKING_ROW_NOT_READ => TrackingRow::NotRead,
                code => return Err(Error::unknown_code("tracking row state", code)),
            };
            entries.push(TrackingEntry {
                revision: entry.revision,
                key: values(entry.key, entry.key_len)?,
                row,
            });
        }
    }
    let columns = if raw.columns.is_null() {
        Vec::new()
    } else {
        std::slice::from_raw_parts(raw.columns, raw.column_count)
            .iter()
            .map(|name| text(*name).unwrap_or_default())
            .collect()
    };
    Ok(TrackingPage {
        entries,
        columns,
        cursor: bytes(raw.cursor, raw.cursor_len).to_vec(),
        ack_revision: raw.ack_revision,
        head: raw.head,
        reached_head: raw.reached_head != 0,
    })
}

fn empty_page() -> zova_sys::zova_tracking_page {
    zova_sys::zova_tracking_page {
        entries: ptr::null(),
        len: 0,
        columns: ptr::null(),
        column_count: 0,
        cursor: ptr::null(),
        cursor_len: 0,
        ack_revision: 0,
        head: 0,
        reached_head: 0,
        internal: ptr::null_mut(),
    }
}

pub(crate) fn raw_read_page(
    db: *mut zova_sys::zova_database,
    table: &str,
    consumer: &str,
    cursor: Option<&[u8]>,
    options: TrackingReadOptions,
    check: Check<'_>,
) -> Result<TrackingPage> {
    let table = cstring(table, "table")?;
    let consumer = cstring(consumer, "consumer")?;
    let mut raw = empty_page();
    let request = zova_sys::zova_database_read_tracking_page_request {
        db,
        table: table.as_ptr(),
        consumer: consumer.as_ptr(),
        cursor: cursor.map_or(ptr::null(), <[u8]>::as_ptr),
        cursor_len: cursor.map_or(0, <[u8]>::len),
        limit: options.limit,
        keys_only: u8::from(options.keys_only),
        out_page: &mut raw,
    };
    // SAFETY: the request and output outlive the synchronous call.
    check(unsafe { zova_sys::zova_database_read_tracking_page(&request) })?;
    // SAFETY: the page is valid until freed below.
    let page = unsafe { page_from_raw(&raw) };
    // SAFETY: the page came from the read above and is freed once.
    unsafe { zova_sys::zova_tracking_page_free(&mut raw) };
    page
}

pub(crate) fn raw_acknowledge(
    db: *mut zova_sys::zova_database,
    table: &str,
    consumer: &str,
    revision: i64,
    check: Check<'_>,
) -> Result<()> {
    let table = cstring(table, "table")?;
    let consumer = cstring(consumer, "consumer")?;
    let request = zova_sys::zova_database_acknowledge_tracking_request {
        db,
        table: table.as_ptr(),
        consumer: consumer.as_ptr(),
        revision,
    };
    // SAFETY: the request outlives the synchronous call.
    check(unsafe { zova_sys::zova_database_acknowledge_tracking(&request) })
}

pub(crate) fn raw_maintain(
    db: *mut zova_sys::zova_database,
    table: &str,
    check: Check<'_>,
) -> Result<bool> {
    let table = cstring(table, "table")?;
    let mut more = 0u8;
    let request = zova_sys::zova_database_maintain_tracking_request {
        db,
        table: table.as_ptr(),
        out_more: &mut more,
    };
    // SAFETY: the request and output outlive the synchronous call.
    check(unsafe { zova_sys::zova_database_maintain_tracking(&request) })?;
    Ok(more != 0)
}

pub(crate) fn raw_status(
    db: *mut zova_sys::zova_database,
    table: &str,
    physical_pages: bool,
    check: Check<'_>,
) -> Result<TrackingStatus> {
    let table = cstring(table, "table")?;
    let mut raw = zova_sys::zova_tracking_status {
        struct_size: struct_size::<zova_sys::zova_tracking_status>(),
        enforcement_behind: 0,
        oversized_revision: 0,
        reserved0: [0; 2],
        id: 0,
        table: ptr::null(),
        incarnation: 0,
        head: 0,
        floor: 0,
        rows_retained: 0,
        bytes_retained: 0,
        rows_reclaimable: 0,
        bytes_reclaimable: 0,
        budgets: zova_sys::zova_tracking_budgets::default(),
        refused: 0,
        physical_pages: -1,
        consumers: ptr::null(),
        consumer_count: 0,
        internal: ptr::null_mut(),
    };
    let request = zova_sys::zova_database_tracking_status_request {
        db,
        table: table.as_ptr(),
        physical_pages: u8::from(physical_pages),
        out_status: &mut raw,
    };
    // SAFETY: the request and output outlive the synchronous call.
    check(unsafe { zova_sys::zova_database_tracking_status(&request) })?;
    // SAFETY: the status is valid until freed below.
    let status = unsafe {
        let consumers = if raw.consumers.is_null() {
            Vec::new()
        } else {
            std::slice::from_raw_parts(raw.consumers, raw.consumer_count)
                .iter()
                .map(|&consumer| read_element(consumer))
                .map(|consumer| TrackingConsumerStatus {
                    name: text(consumer.name).unwrap_or_default(),
                    revision: consumer.revision,
                    lag: consumer.lag,
                    expiry: TrackingExpiry::from_raw(consumer.expiry),
                    stale: consumer.stale != 0,
                })
                .collect()
        };
        TrackingStatus {
            id: raw.id,
            table: text(raw.table),
            incarnation: raw.incarnation,
            head: raw.head,
            floor: raw.floor,
            rows_retained: raw.rows_retained,
            bytes_retained: raw.bytes_retained,
            rows_reclaimable: raw.rows_reclaimable,
            bytes_reclaimable: raw.bytes_reclaimable,
            budgets: TrackingBudgets::from_raw(&raw.budgets),
            enforcement_behind: raw.enforcement_behind != 0,
            oversized_revision: raw.oversized_revision != 0,
            refused: raw.refused,
            physical_pages: (raw.physical_pages >= 0).then_some(raw.physical_pages),
            consumers,
        }
    };
    // SAFETY: the status came from the call above and is freed once.
    unsafe { zova_sys::zova_tracking_status_free(&mut raw) };
    Ok(status)
}

impl Database {
    /// Track a table of `main` by its current name.
    pub fn track_table(&mut self, table: &str, budgets: TrackingBudgets) -> Result<()> {
        let db = self.raw_ptr();
        raw_track_table(db, table, budgets, false, &mut |status| self.status(status))
    }

    /// Stop tracking a table and drop its history. An orphaned table is
    /// untracked by the name it was tracked under.
    pub fn untrack_table(&mut self, table: &str) -> Result<()> {
        let db = self.raw_ptr();
        raw_table_call(
            db,
            table,
            zova_sys::zova_database_untrack_table,
            &mut |status| self.status(status),
        )
    }

    /// Replace a tracked table's budgets; they apply at once.
    pub fn set_tracking_budgets(&mut self, table: &str, budgets: TrackingBudgets) -> Result<()> {
        let db = self.raw_ptr();
        raw_track_table(db, table, budgets, true, &mut |status| self.status(status))
    }

    /// Register a consumer, or register it again, at the head. Returns the
    /// revision after which it reads. Registering again replaces the
    /// options, clears an expiry and invalidates its earlier cursors.
    pub fn register_tracking_consumer(
        &mut self,
        table: &str,
        consumer: &str,
        options: TrackingConsumerOptions,
    ) -> Result<i64> {
        let db = self.raw_ptr();
        raw_register(db, table, consumer, options, &mut |status| {
            self.status(status)
        })
    }

    pub fn unregister_tracking_consumer(&mut self, table: &str, consumer: &str) -> Result<()> {
        let db = self.raw_ptr();
        raw_unregister(db, table, consumer, &mut |status| self.status(status))
    }

    /// Why the consumer expired, or `None` while it is live.
    pub fn tracking_consumer_expiry(
        &mut self,
        table: &str,
        consumer: &str,
    ) -> Result<Option<TrackingExpiry>> {
        let db = self.raw_ptr();
        raw_expiry(db, table, consumer, &mut |status| self.status(status))
    }

    /// Read the changes after `cursor` (`None`: after the consumer's
    /// acknowledged revision), in one snapshot: the open transaction's, or a
    /// read transaction of its own. In an open transaction that changed
    /// tracked rows, a failure such as a disk error can end that transaction:
    /// then every call returns `Conflict` until `rollback`.
    pub fn read_tracking_page(
        &mut self,
        table: &str,
        consumer: &str,
        cursor: Option<&[u8]>,
        options: TrackingReadOptions,
    ) -> Result<TrackingPage> {
        let db = self.raw_ptr();
        raw_read_page(db, table, consumer, cursor, options, &mut |status| {
            self.status(status)
        })
    }

    /// The consumer applied every change through `revision` (at most the
    /// head).
    pub fn acknowledge_tracking(
        &mut self,
        table: &str,
        consumer: &str,
        revision: i64,
    ) -> Result<()> {
        let db = self.raw_ptr();
        raw_acknowledge(db, table, consumer, revision, &mut |status| {
            self.status(status)
        })
    }

    /// One bounded maintenance transaction; true while work remains.
    pub fn maintain_tracking(&mut self, table: &str) -> Result<bool> {
        let db = self.raw_ptr();
        raw_maintain(db, table, &mut |status| self.status(status))
    }

    /// Drop the table's history and start a new incarnation. Consumers and
    /// cursors from before must register again.
    pub fn reset_tracking(&mut self, table: &str) -> Result<()> {
        let db = self.raw_ptr();
        raw_table_call(
            db,
            table,
            zova_sys::zova_database_reset_tracking,
            &mut |status| self.status(status),
        )
    }

    /// The table's tracking state. `physical_pages` walks the history's
    /// pages.
    pub fn tracking_status(&mut self, table: &str, physical_pages: bool) -> Result<TrackingStatus> {
        let db = self.raw_ptr();
        raw_status(db, table, physical_pages, &mut |status| self.status(status))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn expiry_codes_decode_and_an_unknown_one_is_still_expired() {
        for (code, expiry) in [
            (zova_sys::ZOVA_TRACKING_EXPIRY_NONE, None),
            (
                zova_sys::ZOVA_TRACKING_EXPIRY_KEY_BUDGET,
                Some(TrackingExpiry::KeyBudget),
            ),
            (
                zova_sys::ZOVA_TRACKING_EXPIRY_BYTE_BUDGET,
                Some(TrackingExpiry::ByteBudget),
            ),
            (
                zova_sys::ZOVA_TRACKING_EXPIRY_LAG_LIMIT,
                Some(TrackingExpiry::LagLimit),
            ),
            (
                zova_sys::ZOVA_TRACKING_EXPIRY_LEASE,
                Some(TrackingExpiry::Lease),
            ),
            (77, Some(TrackingExpiry::Unknown(77))),
        ] {
            assert_eq!(TrackingExpiry::from_raw(code), expiry);
        }
    }

    fn value(value_type: i32) -> zova_sys::zova_sql_value {
        zova_sys::zova_sql_value {
            value_type,
            int64_value: 7,
            double_value: 0.5,
            data: c"ab".as_ptr().cast(),
            data_len: 2,
        }
    }

    fn page(key: &[zova_sys::zova_sql_value], row_state: u32) -> Result<TrackingPage> {
        let row = [value(zova_sys::ZOVA_SQL_VALUE_INTEGER)];
        let columns = [c"c".as_ptr()];
        // SAFETY: zero is valid for the integers and pointers of an entry.
        let mut entry: zova_sys::zova_tracking_entry = unsafe { std::mem::zeroed() };
        entry.revision = 1;
        entry.row_state = row_state;
        entry.key = key.as_ptr();
        entry.key_len = key.len();
        entry.row = row.as_ptr();
        let mut raw = empty_page();
        raw.entries = &entry;
        raw.len = 1;
        raw.columns = columns.as_ptr();
        raw.column_count = 1;
        // SAFETY: everything the page points to outlives the call.
        unsafe { page_from_raw(&raw) }
    }

    #[test]
    fn page_codes_decode_and_unknown_ones_are_errors() {
        let key = [
            value(zova_sys::ZOVA_SQL_VALUE_NULL),
            value(zova_sys::ZOVA_SQL_VALUE_INTEGER),
            value(zova_sys::ZOVA_SQL_VALUE_FLOAT),
            value(zova_sys::ZOVA_SQL_VALUE_TEXT),
            value(zova_sys::ZOVA_SQL_VALUE_BLOB),
        ];
        for (row_state, row) in [
            (0, TrackingRow::NotRead),
            (1, TrackingRow::Present(vec![TrackingValue::Integer(7)])),
            (2, TrackingRow::Deleted),
        ] {
            let entry = page(&key, row_state).unwrap().entries.remove(0);
            assert_eq!(entry.row, row);
            assert_eq!(
                entry.key,
                [
                    TrackingValue::Null,
                    TrackingValue::Integer(7),
                    TrackingValue::Float(0.5),
                    TrackingValue::Text("ab".to_owned()),
                    TrackingValue::Blob(b"ab".to_vec()),
                ]
            );
        }
        assert_eq!(
            page(&key, 77),
            Err(Error::unknown_code("tracking row state", 77))
        );
        assert_eq!(
            page(&[value(78)], 1),
            Err(Error::unknown_code("SQL value type", 78))
        );
    }
}
