//! `NativePool`: writers and readers, used from libuv worker threads.
//!
//! Pool handles are not `Send`, so every task checks out, uses and returns
//! its handle inside one `compute` call on one worker thread. The
//! TypeScript `AsyncPool` keeps writer tasks in order when the pool has one
//! writer; reader tasks, and writer tasks of a pool with several writers,
//! run side by side on different handles.

use std::sync::Mutex;

use napi::bindgen_prelude::{AsyncTask, BigInt, Either3, Either5, Null, Uint8Array};
use napi::{Env, Result, Task};
use napi_derive::napi;

use crate::database::NativeExtensionOptions;
use crate::error::{invalid_argument_error, misuse_error, zova_error};
use crate::subscription::NativeSubscription;

#[napi(object)]
#[derive(Default)]
pub struct NativePoolOptions {
    pub reader_count: Option<u32>,
    pub writer_count: Option<u32>,
    pub read_only: Option<bool>,
    pub busy_timeout_ms: Option<u32>,
    pub extensions: Option<NativeExtensionOptions>,
}

#[napi]
pub struct NativePool {
    pool: Mutex<Option<zova::Pool>>,
}

impl NativePool {
    fn pool(&self) -> Result<zova::Pool> {
        self.pool
            .lock()
            .map_err(|_| misuse_error("pool is closed"))?
            .clone()
            .ok_or_else(|| misuse_error("pool is closed"))
    }

    fn task(&self, kind: PoolTaskKind) -> Result<AsyncTask<PoolTask>> {
        Ok(AsyncTask::new(PoolTask {
            pool: self.pool()?,
            kind: Some(kind),
        }))
    }
}

/// A SQL value passed to or returned by `asyncQuery`: integers are bigint,
/// floats are number.
pub type NativeSqlValue = Either5<Null, BigInt, f64, String, Uint8Array>;

#[napi]
impl NativePool {
    #[napi(factory)]
    pub fn open(path: String, options: Option<NativePoolOptions>) -> Result<Self> {
        let options = options.unwrap_or_default();
        let selection = NativeExtensionOptions::selection(options.extensions)?;
        let pool = zova::Pool::open_with_plugins(
            path,
            zova::PoolOptions {
                reader_count: options.reader_count.unwrap_or(0),
                writer_count: options.writer_count.unwrap_or(0),
                read_only: options.read_only.unwrap_or(false),
                busy_timeout_ms: options.busy_timeout_ms.unwrap_or(0),
            },
            &selection.options,
            &selection.plugins,
        )
        .map_err(zova_error)?;
        Ok(Self {
            pool: Mutex::new(Some(pool)),
        })
    }

    #[napi(getter)]
    pub fn reader_count(&self) -> Result<u32> {
        Ok(self.pool()?.reader_count())
    }

    #[napi(getter)]
    pub fn writer_count(&self) -> Result<u32> {
        Ok(self.pool()?.writer_count())
    }

    /// Subscribe to notifications committed on any handle of the pool. The
    /// subscription keeps the native pool open until it is closed.
    #[napi]
    pub fn listen(&self, channel: String) -> Result<NativeSubscription> {
        let subscription = self.pool()?.listen(&channel).map_err(zova_error)?;
        Ok(NativeSubscription::pool(subscription))
    }

    /// Drop this object's reference; the native pool closes once every task
    /// that holds it has finished.
    #[napi]
    pub fn close(&self) {
        if let Ok(mut pool) = self.pool.lock() {
            pool.take();
        }
    }

    #[napi(ts_return_type = "Promise<void>")]
    pub fn async_exec(&self, sql: String) -> Result<AsyncTask<PoolTask>> {
        self.task(PoolTaskKind::Exec(sql))
    }

    #[napi(ts_return_type = "Promise<Array<Array<null | bigint | number | string | Uint8Array>>>")]
    pub fn async_query(
        &self,
        sql: String,
        #[napi(ts_arg_type = "Array<null | bigint | number | string | Uint8Array>")] params: Vec<
            NativeSqlValue,
        >,
    ) -> Result<AsyncTask<PoolTask>> {
        let params = params
            .into_iter()
            .map(|value| {
                Ok(match value {
                    Either5::A(_) => Cell::Null,
                    Either5::B(value) => {
                        let (value, lossless) = value.get_i64();
                        if !lossless {
                            return Err(invalid_argument_error(
                                "integer must fit in a signed 64-bit value",
                            ));
                        }
                        Cell::Integer(value)
                    }
                    Either5::C(value) => Cell::Float(value),
                    Either5::D(value) => Cell::Text(value),
                    Either5::E(value) => Cell::Blob(value.to_vec()),
                })
            })
            .collect::<Result<Vec<_>>>()?;
        self.task(PoolTaskKind::Query { sql, params })
    }

    #[napi(ts_return_type = "Promise<Uint8Array>")]
    pub fn async_put_object(&self, data: Uint8Array) -> Result<AsyncTask<PoolTask>> {
        self.task(PoolTaskKind::PutObject(data.to_vec()))
    }

    #[napi(ts_return_type = "Promise<Uint8Array>")]
    pub fn async_get_object(&self, id: Uint8Array) -> Result<AsyncTask<PoolTask>> {
        let id = zova::ObjectId::try_from(id.as_ref()).map_err(zova_error)?;
        self.task(PoolTaskKind::GetObject(id))
    }
}

/// An owned SQL value that crosses to and from the worker thread.
pub enum Cell {
    Null,
    Integer(i64),
    Float(f64),
    Text(String),
    Blob(Vec<u8>),
}

pub enum PoolTaskKind {
    Exec(String),
    Query { sql: String, params: Vec<Cell> },
    PutObject(Vec<u8>),
    GetObject(zova::ObjectId),
}

pub enum PoolOutput {
    None,
    Rows(Vec<Vec<Cell>>),
    Bytes(Vec<u8>),
}

pub struct PoolTask {
    pool: zova::Pool,
    kind: Option<PoolTaskKind>,
}

fn query(db: &mut zova::Database, sql: &str, params: &[Cell]) -> zova::Result<Vec<Vec<Cell>>> {
    let mut statement = db.prepare(sql)?;
    for (offset, param) in params.iter().enumerate() {
        let index = offset + 1;
        match param {
            Cell::Null => statement.bind_null(index)?,
            Cell::Integer(value) => statement.bind_i64(index, *value)?,
            Cell::Float(value) => statement.bind_f64(index, *value)?,
            Cell::Text(value) => statement.bind_text(index, value)?,
            Cell::Blob(value) => statement.bind_blob(index, value)?,
        }
    }
    let columns = statement.column_count()?;
    let mut rows = Vec::new();
    while statement.step()? == zova::Step::Row {
        let mut row = Vec::with_capacity(columns);
        for index in 0..columns {
            row.push(match statement.column_type(index)? {
                zova::ColumnType::Null => Cell::Null,
                zova::ColumnType::Integer => Cell::Integer(statement.column_i64(index)?),
                zova::ColumnType::Float => Cell::Float(statement.column_f64(index)?),
                zova::ColumnType::Text => {
                    Cell::Text(statement.column_text(index)?.unwrap_or_default())
                }
                zova::ColumnType::Blob => {
                    Cell::Blob(statement.column_blob(index)?.unwrap_or_default())
                }
            });
        }
        rows.push(row);
    }
    Ok(rows)
}

impl Task for PoolTask {
    type Output = PoolOutput;
    type JsValue = Either3<(), Vec<Vec<NativeSqlValue>>, Uint8Array>;

    fn compute(&mut self) -> Result<Self::Output> {
        // Each arm checks out its handle and drops it before returning, on
        // this worker thread.
        let output = match self.kind.take().expect("task kind") {
            PoolTaskKind::Exec(sql) => {
                let mut writer = self.pool.writer(None).map_err(zova_error)?;
                writer.exec(&sql).map(|()| PoolOutput::None)
            }
            PoolTaskKind::Query { sql, params } => {
                let mut reader = self.pool.reader(None).map_err(zova_error)?;
                query(&mut reader, &sql, &params).map(PoolOutput::Rows)
            }
            PoolTaskKind::PutObject(data) => {
                let mut writer = self.pool.writer(None).map_err(zova_error)?;
                writer
                    .put_object(&data)
                    .map(|id| PoolOutput::Bytes(id.into_bytes().to_vec()))
            }
            PoolTaskKind::GetObject(id) => {
                let mut reader = self.pool.reader(None).map_err(zova_error)?;
                reader.get_object(id).map(PoolOutput::Bytes)
            }
        };
        output.map_err(zova_error)
    }

    fn resolve(&mut self, _: Env, output: Self::Output) -> Result<Self::JsValue> {
        Ok(match output {
            PoolOutput::None => Either3::A(()),
            PoolOutput::Rows(rows) => Either3::B(
                rows.into_iter()
                    .map(|row| {
                        row.into_iter()
                            .map(|cell| match cell {
                                Cell::Null => Either5::A(Null),
                                Cell::Integer(value) => Either5::B(BigInt::from(value)),
                                Cell::Float(value) => Either5::C(value),
                                Cell::Text(value) => Either5::D(value),
                                Cell::Blob(value) => Either5::E(value.into()),
                            })
                            .collect()
                    })
                    .collect(),
            ),
            PoolOutput::Bytes(bytes) => Either3::C(bytes.into()),
        })
    }
}
