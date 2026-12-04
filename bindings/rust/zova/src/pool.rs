//! Writers and read-only readers on one database file, shared by threads.
//!
//! [`Pool`] is `Send + Sync`: clone it into any number of threads. A thread
//! checks out a handle with [`Pool::reader`] or [`Pool::writer`] and gets a
//! guard that derefs to [`Database`]. The handle goes back to the pool when
//! the guard and every child handle made from it (statements, readers,
//! subscriptions) are dropped; a transaction still open then is rolled back.
//! Guards are not `Send`: a handle stays on the thread that checked it out.

use crate::database::cstring;
use crate::database::{open_pool_raw, ExtensionOptions, LinkedPlugin};
use crate::error::{Error, Result};
use crate::notification::{empty_notification, take_notification, Notification};
use crate::object::ObjectCompression;
use crate::sql_function::{
    register_pool_function_raw, SqlFunctionFlags, SqlFunctionResult, SqlValue,
};
use crate::Database;
use std::fmt;
use std::ops::{Deref, DerefMut};
use std::path::Path;
use std::ptr::{self, NonNull};
use std::sync::Arc;
use std::time::Duration;

/// Options applied to every handle of a [`Pool`].
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct PoolOptions {
    /// Number of read-only reader handles, fixed for the life of the pool.
    /// 0 selects 4; at most 64.
    pub reader_count: u32,
    /// Number of writer handles, fixed for the life of the pool. 0 selects 1;
    /// at most 64. More than one needs a CWAL database: on plain WAL the pool
    /// open fails with [`Status::InvalidArgument`](crate::Status::InvalidArgument).
    pub writer_count: u32,
    /// Open every handle, the writer included, read-only.
    pub read_only: bool,
    /// SQLite busy timeout of every handle in milliseconds; 0 selects 5000.
    pub busy_timeout_ms: u32,
}

impl PoolOptions {
    fn flags(self) -> u32 {
        if self.read_only {
            zova_sys::ZOVA_OPEN_READ_ONLY
        } else {
            0
        }
    }
}

/// Writer handles and read-only reader handles on one database file.
///
/// Every handle is opened from the same path, options, extensions and
/// plugins. On plain WAL there is one writer, and its `begin` starts an
/// immediate transaction. On CWAL a writer's `begin` is optimistic: it
/// waits for nothing, and when another writer committed a change the
/// transaction read or wrote first, a statement or the commit fails with
/// [`Status::Conflict`](crate::Status::Conflict) until the transaction is
/// rolled back; `begin_immediate` reserves every member instead. The pool
/// closes when the last clone and the last checked-out handle are dropped.
#[derive(Clone)]
pub struct Pool {
    inner: Arc<PoolInner>,
}

pub(crate) struct PoolInner {
    raw: NonNull<zova_sys::zova_pool>,
}

// SAFETY: the native pool synchronizes checkout and release internally, and
// its pool-wide calls refuse to run while any handle is checked out.
unsafe impl Send for PoolInner {}
unsafe impl Sync for PoolInner {}

impl PoolInner {
    /// Hand a checked-out handle back. Called once, when its last Rust
    /// reference drops.
    pub(crate) fn release(&self, db: *mut zova_sys::zova_database) {
        let request = zova_sys::zova_pool_release_request {
            pool: self.raw.as_ptr(),
            db,
        };
        unsafe {
            let _ = zova_sys::zova_pool_release(&request);
        }
    }
}

impl Drop for PoolInner {
    fn drop(&mut self) {
        // Every checked-out handle holds an `Arc` of this value, so all are
        // back and the close cannot be refused.
        unsafe {
            let _ = zova_sys::zova_pool_close(self.raw.as_ptr());
        }
    }
}

impl Pool {
    /// Open a pool on an existing database file. In-memory databases are
    /// refused: they belong to one connection.
    pub fn open(path: impl AsRef<Path>, options: PoolOptions) -> Result<Self> {
        Self::open_with_plugins(path, options, &ExtensionOptions::default(), &[])
    }

    /// [`open`](Self::open) with selected, previously trusted native bundles.
    pub fn open_with_extensions(
        path: impl AsRef<Path>,
        options: PoolOptions,
        extensions: &ExtensionOptions,
    ) -> Result<Self> {
        Self::open_with_plugins(path, options, extensions, &[])
    }

    /// [`open`](Self::open) with selected bundles plus plugins linked into
    /// this process. Bundles load once and serve every handle.
    pub fn open_with_plugins(
        path: impl AsRef<Path>,
        options: PoolOptions,
        extensions: &ExtensionOptions,
        plugins: &[LinkedPlugin],
    ) -> Result<Self> {
        let raw = open_pool_raw(
            path.as_ref(),
            options.flags(),
            options.reader_count,
            options.writer_count,
            options.busy_timeout_ms,
            extensions,
            plugins,
        )?;
        let raw = NonNull::new(raw)
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None))?;
        Ok(Self {
            inner: Arc::new(PoolInner { raw }),
        })
    }

    /// Number of reader handles.
    pub fn reader_count(&self) -> u32 {
        let mut count = 0;
        unsafe {
            let _ = zova_sys::zova_pool_reader_count(self.raw(), &mut count);
        }
        count
    }

    /// Number of writer handles.
    pub fn writer_count(&self) -> u32 {
        let mut count = 0;
        unsafe {
            let _ = zova_sys::zova_pool_writer_count(self.raw(), &mut count);
        }
        count
    }

    /// Check out a free reader, waiting up to `timeout` (`None`: until one is
    /// free; `Some(Duration::ZERO)`: not at all). Fails with
    /// [`Status::Busy`](crate::Status::Busy) when none frees in time.
    pub fn reader(&self, timeout: Option<Duration>) -> Result<PoolReader> {
        let db = self.acquire(timeout, zova_sys::zova_pool_acquire_reader)?;
        Ok(PoolReader { db })
    }

    /// Check out a free writer, waiting up to `timeout` like
    /// [`reader`](Self::reader).
    pub fn writer(&self, timeout: Option<Duration>) -> Result<PoolWriter> {
        let db = self.acquire(timeout, zova_sys::zova_pool_acquire_writer)?;
        Ok(PoolWriter { db })
    }

    fn acquire(
        &self,
        timeout: Option<Duration>,
        acquire: unsafe extern "C" fn(*const zova_sys::zova_pool_acquire_request) -> i32,
    ) -> Result<Database> {
        let mut db = ptr::null_mut();
        let request = zova_sys::zova_pool_acquire_request {
            pool: self.raw(),
            timeout_ms: timeout_ms(timeout),
            out_db: &mut db,
        };
        let status = unsafe { acquire(&request) };
        if status == zova_sys::ZOVA_BUSY {
            return Err(Error::from_status(
                status,
                Some("no pool handle became free before the timeout".to_owned()),
            ));
        }
        if status != zova_sys::ZOVA_OK {
            return Err(Error::from_status(status, None));
        }
        let raw = NonNull::new(db)
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None))?;
        Ok(Database::from_pool_handle(raw, Arc::clone(&self.inner)))
    }

    /// Register a scalar SQL function on every handle, under the same rules as
    /// [`Database::register_function`]. Handles may call `function` at the
    /// same time from different threads. Fails with
    /// [`Status::Misuse`](crate::Status::Misuse) while any handle is checked
    /// out.
    pub fn register_function<F>(
        &self,
        name: &str,
        arity: i32,
        flags: SqlFunctionFlags,
        function: F,
    ) -> Result<()>
    where
        F: Fn(&[SqlValue<'_>]) -> SqlFunctionResult + Send + Sync + 'static,
    {
        let status = register_pool_function_raw(self.raw(), name, arity, flags, function)?;
        self.status(status)
    }

    /// Select object compression on every handle. Fails with
    /// [`Status::Misuse`](crate::Status::Misuse) while any handle is checked
    /// out.
    pub fn set_object_compression(&self, compression: ObjectCompression) -> Result<()> {
        let request = zova_sys::zova_pool_set_object_compression_request {
            pool: self.raw(),
            compression: compression.to_raw(),
        };
        let status = unsafe { zova_sys::zova_pool_set_object_compression(&request) };
        self.status(status)
    }

    /// Subscribe to notifications committed on any handle of the pool,
    /// without checking a handle out. The pool stays open while the
    /// subscription lives.
    pub fn listen(&self, channel: &str) -> Result<PoolSubscription> {
        let channel = cstring(channel, "notification channel")?;
        let mut subscription = ptr::null_mut();
        let request = zova_sys::zova_pool_listen_request {
            pool: self.raw(),
            channel: channel.as_ptr(),
            out_subscription: &mut subscription,
        };
        let status = unsafe { zova_sys::zova_pool_listen(&request) };
        if status != zova_sys::ZOVA_OK {
            return Err(Error::from_status(status, None));
        }
        let raw = NonNull::new(subscription)
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_MISUSE, None))?;
        Ok(PoolSubscription {
            raw: Some(raw),
            _pool: self.inner.clone(),
        })
    }

    fn status(&self, status: i32) -> Result<()> {
        match status {
            zova_sys::ZOVA_OK => Ok(()),
            zova_sys::ZOVA_MISUSE => Err(Error::from_status(
                status,
                Some("every pool handle must be back in the pool".to_owned()),
            )),
            _ => Err(Error::from_status(status, None)),
        }
    }

    fn raw(&self) -> *mut zova_sys::zova_pool {
        self.inner.raw.as_ptr()
    }
}

impl fmt::Debug for Pool {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Pool")
            .field("reader_count", &self.reader_count())
            .field("writer_count", &self.writer_count())
            .finish_non_exhaustive()
    }
}

fn timeout_ms(timeout: Option<Duration>) -> u32 {
    match timeout {
        None => zova_sys::ZOVA_POOL_WAIT_FOREVER,
        // Round up so a sub-millisecond timeout still waits, and stay below
        // the wait-forever sentinel.
        Some(timeout) => {
            let ms = timeout.as_nanos().div_ceil(1_000_000);
            ms.min(u128::from(zova_sys::ZOVA_POOL_WAIT_FOREVER - 1)) as u32
        }
    }
}

/// A reader checked out of a [`Pool`]; derefs to a read-only [`Database`].
pub struct PoolReader {
    db: Database,
}

/// The writer checked out of a [`Pool`]; derefs to [`Database`].
pub struct PoolWriter {
    db: Database,
}

macro_rules! guard_deref {
    ($guard:ident) => {
        impl $guard {
            /// Unwrap the handle. It still goes back to the pool, not closed,
            /// when the returned `Database` and its children are dropped.
            pub fn into_database(self) -> Database {
                self.db
            }
        }

        impl Deref for $guard {
            type Target = Database;
            fn deref(&self) -> &Database {
                &self.db
            }
        }

        impl DerefMut for $guard {
            fn deref_mut(&mut self) -> &mut Database {
                &mut self.db
            }
        }

        impl fmt::Debug for $guard {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.debug_struct(stringify!($guard)).finish_non_exhaustive()
            }
        }
    };
}

guard_deref!(PoolReader);
guard_deref!(PoolWriter);

/// A subscription to notifications committed on any handle of a [`Pool`].
///
/// Unlike a subscription made on a checked-out handle, it keeps no handle
/// out and may move between threads. Each subscription queues at most 1024
/// notifications; older ones are dropped and counted in `dropped_before`.
pub struct PoolSubscription {
    raw: Option<NonNull<zova_sys::zova_subscription>>,
    _pool: Arc<PoolInner>,
}

// SAFETY: the native pool subscription set is locked internally, and the
// methods take `&mut self`, so one thread uses the handle at a time.
unsafe impl Send for PoolSubscription {}

impl PoolSubscription {
    pub fn try_receive(&mut self) -> Result<Option<Notification>> {
        let raw = self
            .raw
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_MISUSE, None))?;
        let mut notification = empty_notification();
        let mut has_notification = 0;
        let request = zova_sys::zova_subscription_try_receive_request {
            subscription: raw.as_ptr(),
            out_notification: &mut notification,
            out_has_notification: &mut has_notification,
        };
        let status = unsafe { zova_sys::zova_subscription_try_receive(&request) };
        if status != zova_sys::ZOVA_OK {
            return Err(Error::from_status(status, None));
        }
        if has_notification == 0 {
            return Ok(None);
        }
        Ok(Some(take_notification(&mut notification)?))
    }

    pub fn close(&mut self) -> Result<()> {
        if let Some(raw) = self.raw.take() {
            let status = unsafe { zova_sys::zova_subscription_close(raw.as_ptr()) };
            if status != zova_sys::ZOVA_OK {
                return Err(Error::from_status(status, None));
            }
        }
        Ok(())
    }
}

impl Drop for PoolSubscription {
    fn drop(&mut self) {
        let _ = self.close();
    }
}

impl fmt::Debug for PoolSubscription {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PoolSubscription")
            .field("closed", &self.raw.is_none())
            .finish()
    }
}
