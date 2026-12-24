use crate::error::{Error, Result};
use crate::kv::{
    kv_clear_namespace_raw, kv_compare_and_delete_raw, kv_compare_and_put_raw, kv_count_raw,
    kv_delete_many_raw, kv_delete_raw, kv_get_many_raw, kv_get_raw, kv_put_if_absent_raw,
    kv_put_many_raw, kv_put_raw, kv_scan_raw, KvEntry, KvScanOptions, KvScanPage,
};
use crate::notification::{listen_raw, notify_raw, Subscription};
use crate::pool::PoolInner;
use crate::progress::{Progress, ProgressBridge, ProgressMember};
use crate::statement::{OwnedStatement, Statement};
use crate::wal::{checkpointed_members, CheckpointMode, CheckpointedMember, CommitProtocol};
use std::ffi::{c_char, CStr, CString};
use std::fmt;
use std::marker::PhantomData;
use std::ops::ControlFlow;
use std::panic::{catch_unwind, resume_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::ptr::{self, NonNull};
use std::rc::Rc;
use std::sync::Arc;

pub struct Database {
    pub(crate) inner: Rc<DatabaseInner>,
}

#[cfg(test)]
#[path = "plugin_operation_tests.rs"]
mod plugin_operation_tests;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct OpenOptions {
    pub read_only: bool,
    pub busy_timeout_ms: u32,
}

/// Explicit native-code selection. Bundles must already be trusted; opening
/// never grants trust or loads executable paths from database metadata.
/// Each bundle must match the host OS/architecture and runtime dependencies.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ExtensionOptions {
    pub bundle_paths: Vec<PathBuf>,
    /// None selects the existing default trust store.
    pub trust_store_path: Option<PathBuf>,
}

/// Settings applied when a new database file is created.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CreateOptions {
    /// SQLite page size in bytes; 0 keeps SQLite's default.
    pub page_size: u32,
    /// Commit protocol of the new database. The default,
    /// [`CommitProtocol::Cwal`], creates a one-member CWAL set and needs a
    /// native library for Linux or macOS; elsewhere, and for `:memory:`, the
    /// database is plain WAL.
    pub commit_protocol: CommitProtocol,
}

impl Default for CreateOptions {
    fn default() -> Self {
        Self {
            page_size: 0,
            commit_protocol: CommitProtocol::Cwal,
        }
    }
}

/// A C-v1 plugin descriptor linked into the host process.
///
/// Linked plugins need no `.zovaext` bundle and no trust record: the host
/// vouches for code it links. They compose with the bundled registry and any
/// selected bundles exactly as bundle plugins do.
#[derive(Clone, Copy)]
pub struct LinkedPlugin {
    descriptor: &'static zova_sys::plugin::zova_plugin_descriptor_v1,
}

impl LinkedPlugin {
    /// Wrap a statically allocated descriptor.
    ///
    /// # Safety
    ///
    /// The descriptor and everything it points to must satisfy the
    /// `zova_plugin.h` contract: valid NUL-terminated metadata strings, and
    /// hooks that are safe to call on any thread that uses a database handle
    /// opened with this plugin.
    pub const unsafe fn new(
        descriptor: &'static zova_sys::plugin::zova_plugin_descriptor_v1,
    ) -> Self {
        Self { descriptor }
    }
}

// Safety: the descriptor is 'static and immutable; `LinkedPlugin::new` makes
// the caller vouch that its hooks are safe to call from any thread.
unsafe impl Send for LinkedPlugin {}
unsafe impl Sync for LinkedPlugin {}

impl fmt::Debug for LinkedPlugin {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let name = if self.descriptor.name.is_null() {
            None
        } else {
            Some(unsafe { CStr::from_ptr(self.descriptor.name) }.to_string_lossy())
        };
        f.debug_struct("LinkedPlugin").field("name", &name).finish()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BackupOptions {
    pub verify: bool,
    /// Copy every bound store into its own file beside the destination, as
    /// a set with a store not named `default` is copied, so each store file
    /// keeps every table in it. Without it, a set whose stores are all named
    /// `default` is copied into one file, and the copy fails with
    /// [`crate::Status::Misuse`] when a store file holds a table Zova does
    /// not own.
    pub store_files: bool,
}

impl Default for BackupOptions {
    fn default() -> Self {
        Self {
            verify: true,
            store_files: false,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CompactOptions {
    pub verify: bool,
    /// Copy every bound store into its own file beside the destination, as
    /// a set with a store not named `default` is copied, so each store file
    /// keeps every table in it. Without it, a set whose stores are all named
    /// `default` is copied into one file, and the copy fails with
    /// [`crate::Status::Misuse`] when a store file holds a table Zova does
    /// not own.
    pub store_files: bool,
}

impl Default for CompactOptions {
    fn default() -> Self {
        Self {
            verify: true,
            store_files: false,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RestoreOptions {
    pub verify: bool,
    /// Copy every bound store into its own file beside the destination, as
    /// a set with a store not named `default` is copied, so each store file
    /// keeps every table in it. Without it, a set whose stores are all named
    /// `default` is copied into one file, and the copy fails with
    /// [`crate::Status::Misuse`] when a store file holds a table Zova does
    /// not own.
    ///
    /// [`restore_backup_to_memory`] holds every store inline and fails with
    /// [`crate::Status::InvalidArgument`] when this is set.
    pub store_files: bool,
}

impl Default for RestoreOptions {
    fn default() -> Self {
        Self {
            verify: true,
            store_files: false,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MigrateOptions {
    pub verify: bool,
    /// Commit protocol of the migrated set. The default,
    /// [`CommitProtocol::Cwal`], needs a native library for Linux or macOS;
    /// elsewhere the destination is written in plain WAL.
    pub commit_protocol: CommitProtocol,
}

impl Default for MigrateOptions {
    fn default() -> Self {
        Self {
            verify: true,
            commit_protocol: CommitProtocol::Cwal,
        }
    }
}

/// Compatibility class assigned to a Zova storage format version.
///
/// `Current` marks this release's storage format, `Migratable` marks an older
/// format this release can migrate forward, `UnsupportedLegacy` marks formats
/// older than the earliest migratable format, and `UnsupportedFuture` marks
/// formats newer than this release.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[non_exhaustive]
pub enum FormatCompatibility {
    Current,
    Migratable,
    UnsupportedLegacy,
    UnsupportedFuture,
}

impl FormatCompatibility {
    pub(crate) fn from_raw(code: i32) -> Result<Self> {
        match code {
            zova_sys::ZOVA_FORMAT_CURRENT => Ok(Self::Current),
            zova_sys::ZOVA_FORMAT_MIGRATABLE => Ok(Self::Migratable),
            zova_sys::ZOVA_FORMAT_UNSUPPORTED_LEGACY => Ok(Self::UnsupportedLegacy),
            zova_sys::ZOVA_FORMAT_UNSUPPORTED_FUTURE => Ok(Self::UnsupportedFuture),
            _ => Err(Error::unknown_code("format compatibility", code)),
        }
    }

    /// Stable machine-readable name shared by every Zova binding.
    pub fn name(self) -> &'static str {
        match self {
            Self::Current => "current",
            Self::Migratable => "migratable",
            Self::UnsupportedLegacy => "unsupported_legacy",
            Self::UnsupportedFuture => "unsupported_future",
        }
    }
}

/// Storage-format facts about a `.zova` file, reported without opening or
/// mutating the file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FormatInfo {
    pub format_version: u32,
    pub compatibility: FormatCompatibility,
}

/// Options for [`Database::reclaim_space`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ReclaimOptions {
    /// Most pages released by the call across every member; 0 releases every
    /// free page.
    pub max_pages: u64,
    /// Pages released per write transaction, so other writers can run in
    /// between. 0 selects the default of 1024.
    pub step_pages: u32,
}

impl Default for ReclaimOptions {
    fn default() -> Self {
        Self {
            max_pages: 0,
            step_pages: 1024,
        }
    }
}

/// SQLite `auto_vacuum` mode of one member file.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum AutoVacuum {
    None,
    Full,
    Incremental,
    /// A code this binding does not know, from a newer native library.
    Unknown(u32),
}

impl AutoVacuum {
    fn from_raw(code: u32) -> Self {
        match code {
            zova_sys::ZOVA_AUTO_VACUUM_NONE => Self::None,
            zova_sys::ZOVA_AUTO_VACUUM_FULL => Self::Full,
            zova_sys::ZOVA_AUTO_VACUUM_INCREMENTAL => Self::Incremental,
            _ => Self::Unknown(code),
        }
    }

    /// Stable machine-readable name shared by every Zova binding; "unknown"
    /// for [`Self::Unknown`].
    pub fn name(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Full => "full",
            Self::Incremental => "incremental",
            Self::Unknown(_) => "unknown",
        }
    }
}

/// What [`Database::reclaim_space`] did for one member file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ReclaimedMember {
    pub member: ProgressMember,
    /// The bound store's slot, or 0 for the main database.
    pub slot: u32,
    pub auto_vacuum: AutoVacuum,
    pub page_size: u32,
    /// Free pages released back to the filesystem by this call.
    pub pages_released: u64,
    /// Free pages still inside the file. When `auto_vacuum` is
    /// [`AutoVacuum::None`], only a compact copy drops them.
    pub free_pages_left: u64,
}

pub(crate) fn reclaim_request(
    db: *mut zova_sys::zova_database,
    options: ReclaimOptions,
    out: &mut zova_sys::zova_reclaim_result,
) -> zova_sys::zova_database_reclaim_request {
    zova_sys::zova_database_reclaim_request {
        db,
        max_pages: options.max_pages,
        step_pages: options.step_pages,
        out_result: out,
    }
}

pub(crate) fn reclaimed_members(raw: &zova_sys::zova_reclaim_result) -> Vec<ReclaimedMember> {
    let count = raw.member_count.min(raw.members.len());
    raw.members[..count]
        .iter()
        .map(|entry| ReclaimedMember {
            member: ProgressMember::from_raw(entry.member),
            slot: entry.slot,
            auto_vacuum: AutoVacuum::from_raw(entry.auto_vacuum),
            page_size: entry.page_size,
            pages_released: entry.pages_released,
            free_pages_left: entry.free_pages_left,
        })
        .collect()
}

/// C strings for one synchronous extension-selecting request. The pointers
/// returned by the accessors stay valid while this value is alive.
struct ExtensionCArgs {
    _bundles: Vec<CString>,
    pointers: Vec<*const c_char>,
    trust: Option<CString>,
}

impl ExtensionCArgs {
    fn new(extensions: &ExtensionOptions) -> Result<Self> {
        let bundles = extensions
            .bundle_paths
            .iter()
            .map(|p| path_to_cstring(p))
            .collect::<Result<Vec<_>>>()?;
        let pointers = bundles.iter().map(|p| p.as_ptr()).collect::<Vec<_>>();
        let trust = extensions
            .trust_store_path
            .as_deref()
            .map(path_to_cstring)
            .transpose()?;
        Ok(Self {
            _bundles: bundles,
            pointers,
            trust,
        })
    }

    fn bundle_paths(&self) -> *const *const c_char {
        if self.pointers.is_empty() {
            ptr::null()
        } else {
            self.pointers.as_ptr()
        }
    }

    fn bundle_count(&self) -> usize {
        self.pointers.len()
    }

    fn trust_store_path(&self) -> *const c_char {
        self.trust.as_ref().map_or(ptr::null(), |p| p.as_ptr())
    }
}

/// Synchronous C request shared by both safe handle types. The C handle owns
/// its registry/libraries after success, never these temporary C strings.
/// Which native open entry point a request uses.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum OpenMode {
    Create,
    Open,
    /// Extension-maintenance open that skips installed hooks.
    ExtensionUpgrade,
}

fn open_flags(options: OpenOptions) -> u32 {
    if options.read_only {
        zova_sys::ZOVA_OPEN_READ_ONLY
    } else {
        0
    }
}

pub(crate) fn open_with_extensions_raw(
    path: &Path,
    mode: OpenMode,
    options: OpenOptions,
    extensions: &ExtensionOptions,
) -> Result<*mut zova_sys::zova_database> {
    let path = path_to_cstring(path)?;
    let extension_args = ExtensionCArgs::new(extensions)?;
    let mut db = ptr::null_mut();
    let mut message = empty_message();
    let request = zova_sys::zova_database_open_extensions_request {
        path: path.as_ptr(),
        flags: open_flags(options),
        busy_timeout_ms: options.busy_timeout_ms,
        extension_bundle_paths: extension_args.bundle_paths(),
        extension_bundle_count: extension_args.bundle_count(),
        trust_store_path: extension_args.trust_store_path(),
        out_db: &mut db,
        out_error_message: &mut message,
    };
    // SAFETY: all inputs and outputs stay live throughout the synchronous call.
    let status = unsafe {
        match mode {
            OpenMode::Create => zova_sys::zova_database_create_with_extensions(&request),
            OpenMode::Open => zova_sys::zova_database_open_with_extensions(&request),
            OpenMode::ExtensionUpgrade => {
                zova_sys::zova_database_open_for_extension_upgrade(&request)
            }
        }
    };
    if status != zova_sys::ZOVA_OK {
        return Err(Error::from_status(status, take_message(&mut message)));
    }
    Ok(db)
}

/// [`open_with_extensions_raw`] that also composes host-linked plugins.
pub(crate) fn open_with_plugins_raw(
    path: &Path,
    mode: OpenMode,
    options: OpenOptions,
    extensions: &ExtensionOptions,
    plugins: &[LinkedPlugin],
) -> Result<*mut zova_sys::zova_database> {
    let path = path_to_cstring(path)?;
    let extension_args = ExtensionCArgs::new(extensions)?;
    let plugin_ptrs = plugin_pointers(plugins);
    let mut db = ptr::null_mut();
    let mut message = empty_message();
    let request = zova_sys::zova_database_open_plugins_request {
        path: path.as_ptr(),
        flags: open_flags(options),
        busy_timeout_ms: options.busy_timeout_ms,
        extension_bundle_paths: extension_args.bundle_paths(),
        extension_bundle_count: extension_args.bundle_count(),
        trust_store_path: extension_args.trust_store_path(),
        plugins: slice_or_null(&plugin_ptrs),
        plugin_count: plugin_ptrs.len(),
        out_db: &mut db,
        out_error_message: &mut message,
    };
    // SAFETY: all inputs and outputs stay live throughout the synchronous call;
    // `LinkedPlugin` descriptors are 'static, so they outlive the handle.
    let status = unsafe {
        match mode {
            OpenMode::Create => zova_sys::zova_database_create_with_plugins(&request),
            OpenMode::Open => zova_sys::zova_database_open_with_plugins(&request),
            OpenMode::ExtensionUpgrade => {
                zova_sys::zova_database_open_for_extension_upgrade_with_plugins(&request)
            }
        }
    };
    if status != zova_sys::ZOVA_OK {
        return Err(Error::from_status(status, take_message(&mut message)));
    }
    Ok(db)
}

/// Open a pool through [`ExtensionCArgs`] and the plugin list, the same
/// selection the single-handle open helpers use.
pub(crate) fn open_pool_raw(
    path: &Path,
    flags: u32,
    reader_count: u32,
    writer_count: u32,
    busy_timeout_ms: u32,
    extensions: &ExtensionOptions,
    plugins: &[LinkedPlugin],
) -> Result<*mut zova_sys::zova_pool> {
    let path = path_to_cstring(path)?;
    let extension_args = ExtensionCArgs::new(extensions)?;
    let plugin_ptrs = plugin_pointers(plugins);
    let mut pool = ptr::null_mut();
    let mut message = empty_message();
    let request = zova_sys::zova_pool_open_request {
        path: path.as_ptr(),
        flags,
        reader_count,
        busy_timeout_ms,
        extension_bundle_paths: extension_args.bundle_paths(),
        extension_bundle_count: extension_args.bundle_count(),
        trust_store_path: extension_args.trust_store_path(),
        plugins: slice_or_null(&plugin_ptrs),
        plugin_count: plugin_ptrs.len(),
        out_pool: &mut pool,
        out_error_message: &mut message,
        writer_count,
    };
    // SAFETY: all inputs and outputs stay live throughout the synchronous call;
    // `LinkedPlugin` descriptors are 'static, so they outlive the pool.
    let status = unsafe { zova_sys::zova_pool_open(&request) };
    if status != zova_sys::ZOVA_OK {
        return Err(Error::from_status(status, take_message(&mut message)));
    }
    Ok(pool)
}

pub(crate) fn create_with_options_raw(
    path: &Path,
    options: CreateOptions,
) -> Result<*mut zova_sys::zova_database> {
    let path = path_to_cstring(path)?;
    let mut db = ptr::null_mut();
    let mut message = empty_message();
    let request = zova_sys::zova_database_create_options_request {
        path: path.as_ptr(),
        page_size: options.page_size,
        out_db: &mut db,
        out_error_message: &mut message,
        commit_protocol: options.commit_protocol.code(),
    };
    let status = unsafe { zova_sys::zova_database_create_with_options(&request) };
    if status != zova_sys::ZOVA_OK {
        return Err(Error::from_status(status, take_message(&mut message)));
    }
    Ok(db)
}

type PluginDescriptor = zova_sys::plugin::zova_plugin_descriptor_v1;

fn plugin_pointers(plugins: &[LinkedPlugin]) -> Vec<*const PluginDescriptor> {
    plugins
        .iter()
        .map(|plugin| plugin.descriptor as *const PluginDescriptor)
        .collect()
}

fn slice_or_null<T>(values: &[T]) -> *const T {
    if values.is_empty() {
        ptr::null()
    } else {
        values.as_ptr()
    }
}

pub(crate) struct DatabaseInner {
    raw: NonNull<zova_sys::zova_database>,
    /// Set for a handle checked out of a [`Pool`](crate::Pool): dropping the
    /// last reference hands it back instead of closing it, and keeps the pool
    /// open until then.
    pool: Option<Arc<PoolInner>>,
    /// Set for a store view ([`Database::store_view`]): the parent handle,
    /// kept open until the view is freed.
    parent: Option<Rc<DatabaseInner>>,
    _not_send_sync: PhantomData<Rc<()>>,
}

impl Database {
    pub fn create(path: impl AsRef<Path>) -> Result<Self> {
        Self::open_or_create(path, true)
    }

    /// Create with explicitly selected, previously trusted native bundles.
    pub fn create_with_extensions(
        path: impl AsRef<Path>,
        extensions: &ExtensionOptions,
    ) -> Result<Self> {
        Self::with_extensions(path.as_ref(), true, OpenOptions::default(), extensions)
    }

    /// Open with explicitly selected native bundles. Child handles retain the
    /// connection and its libraries; no caller input is retained by native code.
    pub fn open_with_extensions(
        path: impl AsRef<Path>,
        options: OpenOptions,
        extensions: &ExtensionOptions,
    ) -> Result<Self> {
        Self::with_extensions(path.as_ref(), false, options, extensions)
    }

    fn with_extensions(
        path: &Path,
        create: bool,
        options: OpenOptions,
        extensions: &ExtensionOptions,
    ) -> Result<Self> {
        let mode = if create {
            OpenMode::Create
        } else {
            OpenMode::Open
        };
        Self::from_raw(open_with_extensions_raw(path, mode, options, extensions)?)
    }

    /// Create a new database with creation-time settings such as page size.
    pub fn create_with_options(path: impl AsRef<Path>, options: CreateOptions) -> Result<Self> {
        Self::from_raw(create_with_options_raw(path.as_ref(), options)?)
    }

    /// Create with selected bundles plus plugins linked into this process.
    pub fn create_with_plugins(
        path: impl AsRef<Path>,
        extensions: &ExtensionOptions,
        plugins: &[LinkedPlugin],
    ) -> Result<Self> {
        Self::from_raw(open_with_plugins_raw(
            path.as_ref(),
            OpenMode::Create,
            OpenOptions::default(),
            extensions,
            plugins,
        )?)
    }

    /// Open with selected bundles plus plugins linked into this process.
    pub fn open_with_plugins(
        path: impl AsRef<Path>,
        options: OpenOptions,
        extensions: &ExtensionOptions,
        plugins: &[LinkedPlugin],
    ) -> Result<Self> {
        Self::from_raw(open_with_plugins_raw(
            path.as_ref(),
            OpenMode::Open,
            options,
            extensions,
            plugins,
        )?)
    }

    /// Open for extension maintenance without running installed hooks.
    ///
    /// Use it to [`upgrade`](Self::extension_upgrade) or
    /// [`rebuild`](Self::extension_rebuild) an extension, then close and
    /// reopen normally before application use. `options.read_only` must be
    /// false.
    pub fn open_for_extension_upgrade(
        path: impl AsRef<Path>,
        options: OpenOptions,
        extensions: &ExtensionOptions,
    ) -> Result<Self> {
        Self::from_raw(open_with_extensions_raw(
            path.as_ref(),
            OpenMode::ExtensionUpgrade,
            options,
            extensions,
        )?)
    }

    /// [`open_for_extension_upgrade`](Self::open_for_extension_upgrade) with
    /// plugins linked into this process.
    pub fn open_for_extension_upgrade_with_plugins(
        path: impl AsRef<Path>,
        options: OpenOptions,
        extensions: &ExtensionOptions,
        plugins: &[LinkedPlugin],
    ) -> Result<Self> {
        Self::from_raw(open_with_plugins_raw(
            path.as_ref(),
            OpenMode::ExtensionUpgrade,
            options,
            extensions,
            plugins,
        )?)
    }

    /// Wrap a handle checked out of `pool`.
    pub(crate) fn from_pool_handle(
        raw: NonNull<zova_sys::zova_database>,
        pool: Arc<PoolInner>,
    ) -> Self {
        Self {
            inner: Rc::new(DatabaseInner {
                raw,
                pool: Some(pool),
                parent: None,
                _not_send_sync: PhantomData,
            }),
        }
    }

    /// Wrap a store view of `parent`.
    pub(crate) fn from_store_view(
        raw: NonNull<zova_sys::zova_database>,
        parent: Rc<DatabaseInner>,
    ) -> Self {
        Self {
            inner: Rc::new(DatabaseInner {
                raw,
                pool: None,
                parent: Some(parent),
                _not_send_sync: PhantomData,
            }),
        }
    }

    fn from_raw(db: *mut zova_sys::zova_database) -> Result<Self> {
        let raw = NonNull::new(db)
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None))?;
        Ok(Self {
            inner: Rc::new(DatabaseInner {
                raw,
                _not_send_sync: PhantomData,
                pool: None,
                parent: None,
            }),
        })
    }

    /// Create a new fully initialized volatile in-memory database.
    ///
    /// The database never creates database, WAL, or journal files, is isolated
    /// from every other in-memory database, and is reclaimed when dropped.
    pub fn create_memory() -> Result<Self> {
        let mut db = ptr::null_mut();
        let mut message = empty_message();
        let request = zova_sys::zova_database_create_memory_request {
            out_db: &mut db,
            out_error_message: &mut message,
        };
        let status = unsafe { zova_sys::zova_database_create_memory(&request) };
        if status != zova_sys::ZOVA_OK {
            return Err(Error::from_status(status, take_message(&mut message)));
        }
        let raw = NonNull::new(db)
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None))?;
        Ok(Self {
            inner: Rc::new(DatabaseInner {
                raw,
                _not_send_sync: PhantomData,
                pool: None,
                parent: None,
            }),
        })
    }

    pub fn open(path: impl AsRef<Path>) -> Result<Self> {
        Self::open_or_create(path, false)
    }

    pub fn open_with_options(path: impl AsRef<Path>, options: OpenOptions) -> Result<Self> {
        let path = path_to_cstring(path.as_ref())?;
        let mut db = ptr::null_mut();
        let mut message = empty_message();
        let flags = if options.read_only {
            zova_sys::ZOVA_OPEN_READ_ONLY
        } else {
            0
        };
        let request = zova_sys::zova_database_open_options_request {
            path: path.as_ptr(),
            flags,
            busy_timeout_ms: options.busy_timeout_ms,
            out_db: &mut db,
            out_error_message: &mut message,
        };
        let status = unsafe { zova_sys::zova_database_open_with_options(&request) };
        if status != zova_sys::ZOVA_OK {
            return Err(Error::from_status(status, take_message(&mut message)));
        }
        let raw = NonNull::new(db)
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None))?;
        Ok(Self {
            inner: Rc::new(DatabaseInner {
                raw,
                _not_send_sync: PhantomData,
                pool: None,
                parent: None,
            }),
        })
    }

    pub fn convert_sqlite_to_zova(
        source: impl AsRef<Path>,
        destination: impl AsRef<Path>,
    ) -> Result<()> {
        let source = path_to_cstring(source.as_ref())?;
        let destination = path_to_cstring(destination.as_ref())?;
        let mut message = empty_message();
        let request = zova_sys::zova_convert_sqlite_to_zova_request {
            source_path: source.as_ptr(),
            dest_path: destination.as_ptr(),
            out_error_message: &mut message,
        };
        let status = unsafe { zova_sys::zova_convert_sqlite_to_zova(&request) };
        if status == zova_sys::ZOVA_OK {
            return Ok(());
        }
        Err(Error::from_status(status, take_message(&mut message)))
    }

    pub fn backup_to(
        &mut self,
        destination: impl AsRef<Path>,
        options: BackupOptions,
    ) -> Result<()> {
        let destination = path_to_cstring(destination.as_ref())?;
        let request = zova_sys::zova_database_backup_request {
            db: self.raw_ptr(),
            destination_path: destination.as_ptr(),
            flags: backup_flags(options),
        };
        self.status(unsafe { zova_sys::zova_database_backup(&request) })
    }

    pub fn compact_to(
        &mut self,
        destination: impl AsRef<Path>,
        options: CompactOptions,
    ) -> Result<()> {
        let destination = path_to_cstring(destination.as_ref())?;
        let request = zova_sys::zova_database_compact_request {
            db: self.raw_ptr(),
            destination_path: destination.as_ptr(),
            flags: compact_flags(options),
        };
        self.status(unsafe { zova_sys::zova_database_compact(&request) })
    }

    /// [`Database::backup_to`] that reports [`Progress`] to `progress`.
    ///
    /// The closure runs on the calling thread while the call holds the
    /// handle. Returning [`ControlFlow::Break`] cancels the backup: it fails
    /// with [`crate::Status::Interrupted`] and leaves no destination.
    pub fn backup_to_with_progress(
        &mut self,
        destination: impl AsRef<Path>,
        options: BackupOptions,
        mut progress: impl FnMut(Progress) -> ControlFlow<()>,
    ) -> Result<()> {
        let destination = path_to_cstring(destination.as_ref())?;
        let mut bridge = ProgressBridge::new(&mut progress);
        let request = zova_sys::zova_database_backup_progress_request {
            db: self.raw_ptr(),
            destination_path: destination.as_ptr(),
            flags: backup_flags(options),
            progress: bridge.callback(),
            progress_user_data: bridge.user_data(),
        };
        // SAFETY: the request, path, and bridge outlive the synchronous call.
        let status = unsafe { zova_sys::zova_database_backup_with_progress(&request) };
        let result = self.status(status);
        bridge.finish(result)
    }

    /// [`Database::compact_to`] that reports [`Progress`] to `progress`;
    /// cancellation works as in [`Database::backup_to_with_progress`].
    pub fn compact_to_with_progress(
        &mut self,
        destination: impl AsRef<Path>,
        options: CompactOptions,
        mut progress: impl FnMut(Progress) -> ControlFlow<()>,
    ) -> Result<()> {
        let destination = path_to_cstring(destination.as_ref())?;
        let mut bridge = ProgressBridge::new(&mut progress);
        let request = zova_sys::zova_database_compact_progress_request {
            db: self.raw_ptr(),
            destination_path: destination.as_ptr(),
            flags: compact_flags(options),
            progress: bridge.callback(),
            progress_user_data: bridge.user_data(),
        };
        // SAFETY: the request, path, and bridge outlive the synchronous call.
        let status = unsafe { zova_sys::zova_database_compact_with_progress(&request) };
        let result = self.status(status);
        bridge.finish(result)
    }

    /// Release free pages of incremental auto-vacuum member files in place.
    ///
    /// Each step is its own short write transaction. Members are reported in
    /// a fixed order: the main database, then each attached object, vector,
    /// and graph store. A member whose `auto_vacuum` is [`AutoVacuum::None`]
    /// releases nothing; [`Database::compact_to`] writes a copy without its
    /// free pages. Fails with [`crate::Status::ObjectTransactionActive`]
    /// inside an explicit transaction; open object readers are allowed.
    pub fn reclaim_space(&mut self, options: ReclaimOptions) -> Result<Vec<ReclaimedMember>> {
        let mut out = zova_sys::zova_reclaim_result::default();
        let request = reclaim_request(self.raw_ptr(), options, &mut out);
        // SAFETY: the request and result outlive the synchronous call.
        self.status(unsafe { zova_sys::zova_database_reclaim(&request) })?;
        Ok(reclaimed_members(&out))
    }

    /// Run a WAL checkpoint on every member: the main database first, then
    /// each attached object, vector and graph store. Members not in WAL mode report zero frames; a member another
    /// handle kept from finishing reports `busy`. Fails with
    /// [`crate::Status::ObjectTransactionActive`] inside a transaction.
    pub fn checkpoint(&mut self, mode: CheckpointMode) -> Result<Vec<CheckpointedMember>> {
        let mut out = zova_sys::zova_checkpoint_result::default();
        let request = zova_sys::zova_database_checkpoint_request {
            db: self.raw_ptr(),
            mode: mode.code(),
            out_result: &mut out,
        };
        // SAFETY: the request and result outlive the synchronous call.
        self.status(unsafe { zova_sys::zova_database_checkpoint(&request) })?;
        Ok(checkpointed_members(&out))
    }

    /// Commit protocol of this database set: [`CommitProtocol::Cwal`] when the
    /// set uses the cross-file commit protocol, otherwise
    /// [`CommitProtocol::PlainWal`].
    pub fn commit_protocol(&mut self) -> Result<CommitProtocol> {
        let mut code = 0;
        let db = self.raw_ptr();
        // SAFETY: `code` outlives the synchronous call.
        self.status(unsafe { zova_sys::zova_database_commit_protocol(db, &mut code) })?;
        CommitProtocol::from_code(code)
    }

    /// Whether this handle cannot write: it was opened read-only, or a
    /// read-write open found the database on read-only media, in a directory
    /// this process cannot write in, or with its main file not writable,
    /// and opened it read-only. Writes then fail with
    /// [`Status::ReadOnly`](crate::Status::ReadOnly).
    pub fn is_read_only(&mut self) -> Result<bool> {
        let mut out = 0u8;
        let db = self.raw_ptr();
        // SAFETY: `out` outlives the synchronous call.
        self.status(unsafe { zova_sys::zova_database_is_read_only(db, &mut out) })?;
        Ok(out != 0)
    }

    /// Experimental: switch this database set (the main database and each
    /// attached bound store) to `protocol`, then open it again through this
    /// handle. A set already in `protocol` is left as it is.
    /// [`CommitProtocol::Cwal`] first switches every member to WAL mode;
    /// [`CommitProtocol::PlainWal`] leaves every member in WAL mode.
    ///
    /// It needs a
    /// read-write handle on a file ([`crate::Status::Misuse`] for an in-memory
    /// database), outside a transaction ([`crate::Status::ObjectTransactionActive`]),
    /// with no other handle on the set ([`crate::Status::Busy`]), and with no
    /// live statements, object readers or writers, subscriptions, or
    /// registered SQL functions on this handle ([`crate::Status::Misuse`]):
    /// register SQL functions after switching. A replication-enabled set stays
    /// in CWAL ([`crate::Status::Misuse`]): disable replication first. A busy
    /// timeout set after open returns to the value the handle was opened with.
    ///
    /// A CWAL set is detected at open. It admits 64 read-write handles at once
    /// (the next read-write open fails with [`crate::Status::Busy`]), and
    /// read-only opens are unlimited. Do not open its member files with another SQLite library in
    /// the same process: closing that connection releases this process's
    /// POSIX locks on the file.
    pub fn set_commit_protocol(&mut self, protocol: CommitProtocol) -> Result<()> {
        let request = zova_sys::zova_database_set_commit_protocol_request {
            db: self.raw_ptr(),
            protocol: protocol.code(),
        };
        // SAFETY: the request outlives the synchronous call.
        self.status(unsafe { zova_sys::zova_database_set_commit_protocol(&request) })
    }

    pub fn exec(&mut self, sql: &str) -> Result<()> {
        let sql = cstring(sql, "sql")?;
        let request = zova_sys::zova_database_exec_request {
            db: self.raw_ptr(),
            sql: sql.as_ptr(),
        };
        self.status(unsafe { zova_sys::zova_database_exec(&request) })
    }

    pub fn prepare(&mut self, sql: &str) -> Result<Statement<'_>> {
        let sql = cstring(sql, "sql")?;
        let mut statement = ptr::null_mut();
        let request = zova_sys::zova_database_prepare_request {
            db: self.raw_ptr(),
            sql: sql.as_ptr(),
            out_statement: &mut statement,
        };
        self.status(unsafe { zova_sys::zova_database_prepare(&request) })?;
        let raw = NonNull::new(statement)
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None))?;
        Ok(Statement::new(raw, self.raw_ptr()))
    }

    pub fn prepare_owned(&mut self, sql: &str) -> Result<OwnedStatement> {
        let sql = cstring(sql, "sql")?;
        let mut statement = ptr::null_mut();
        let request = zova_sys::zova_database_prepare_request {
            db: self.raw_ptr(),
            sql: sql.as_ptr(),
            out_statement: &mut statement,
        };
        self.status(unsafe { zova_sys::zova_database_prepare(&request) })?;
        let raw = NonNull::new(statement)
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None))?;
        Ok(OwnedStatement::new(raw, self.inner.clone()))
    }

    /// Get one key-value entry. Returns `Ok(None)` when the key is absent.
    pub fn kv_get(&mut self, namespace: &[u8], key: &[u8]) -> Result<Option<Vec<u8>>> {
        let db = self.raw_ptr();
        let status = |status| self.status(status);
        kv_get_raw(db, status, namespace, key)
    }

    /// Get several key-value entries, preserving input order and duplicates.
    /// Missing keys map to `None`.
    pub fn kv_get_many(
        &mut self,
        namespace: &[u8],
        keys: &[&[u8]],
    ) -> Result<Vec<Option<Vec<u8>>>> {
        let db = self.raw_ptr();
        let status = |status| self.status(status);
        kv_get_many_raw(db, status, namespace, keys)
    }

    /// Insert or replace one key-value entry.
    pub fn kv_put(&mut self, namespace: &[u8], key: &[u8], value: &[u8]) -> Result<()> {
        let db = self.raw_ptr();
        let status = |status| self.status(status);
        kv_put_raw(db, status, namespace, key, value)
    }

    /// Insert or replace several key-value entries in one atomic operation.
    pub fn kv_put_many(&mut self, namespace: &[u8], entries: &[KvEntry<'_>]) -> Result<()> {
        let db = self.raw_ptr();
        let status = |status| self.status(status);
        kv_put_many_raw(db, status, namespace, entries)
    }

    /// Delete one key-value entry. Deleting a missing key is not an error.
    pub fn kv_delete(&mut self, namespace: &[u8], key: &[u8]) -> Result<()> {
        let db = self.raw_ptr();
        let status = |status| self.status(status);
        kv_delete_raw(db, status, namespace, key)
    }

    /// Delete several key-value entries in one atomic operation. Missing keys
    /// are ignored.
    pub fn kv_delete_many(&mut self, namespace: &[u8], keys: &[&[u8]]) -> Result<()> {
        let db = self.raw_ptr();
        let status = |status| self.status(status);
        kv_delete_many_raw(db, status, namespace, keys)
    }

    /// Count entries in a namespace.
    pub fn kv_count(&mut self, namespace: &[u8]) -> Result<u64> {
        let db = self.raw_ptr();
        let status = |status| self.status(status);
        kv_count_raw(db, status, namespace)
    }

    /// Delete every entry in a namespace. An empty namespace is not an error.
    pub fn kv_clear_namespace(&mut self, namespace: &[u8]) -> Result<()> {
        let db = self.raw_ptr();
        let status = |status| self.status(status);
        kv_clear_namespace_raw(db, status, namespace)
    }

    /// Return one page of a namespace in ascending key byte order.
    pub fn kv_scan(&mut self, namespace: &[u8], options: &KvScanOptions<'_>) -> Result<KvScanPage> {
        let db = self.raw_ptr();
        let status = |status| self.status(status);
        kv_scan_raw(db, status, namespace, options)
    }

    /// Insert one entry only when its key is absent. Returns whether it was written.
    pub fn kv_put_if_absent(&mut self, namespace: &[u8], key: &[u8], value: &[u8]) -> Result<bool> {
        let db = self.raw_ptr();
        let status = |status| self.status(status);
        kv_put_if_absent_raw(db, status, namespace, key, value)
    }

    /// Replace one value only when the current value equals `expected` byte
    /// for byte. A missing key never matches. Returns whether it was written.
    pub fn kv_compare_and_put(
        &mut self,
        namespace: &[u8],
        key: &[u8],
        expected: &[u8],
        value: &[u8],
    ) -> Result<bool> {
        let db = self.raw_ptr();
        let status = |status| self.status(status);
        kv_compare_and_put_raw(db, status, namespace, key, expected, value)
    }

    /// Delete one entry only when its current value equals `expected` byte
    /// for byte. A missing key never matches. Returns whether it was deleted.
    pub fn kv_compare_and_delete(
        &mut self,
        namespace: &[u8],
        key: &[u8],
        expected: &[u8],
    ) -> Result<bool> {
        let db = self.raw_ptr();
        let status = |status| self.status(status);
        kv_compare_and_delete_raw(db, status, namespace, key, expected)
    }

    pub fn begin(&mut self) -> Result<()> {
        self.simple(zova_sys::zova_database_begin)
    }

    pub fn begin_immediate(&mut self) -> Result<()> {
        self.simple(zova_sys::zova_database_begin_immediate)
    }

    pub fn commit(&mut self) -> Result<()> {
        self.simple(zova_sys::zova_database_commit)
    }

    pub fn rollback(&mut self) -> Result<()> {
        self.simple(zova_sys::zova_database_rollback)
    }

    pub fn savepoint(&mut self, name: &str) -> Result<()> {
        self.savepoint_call(name, zova_sys::zova_database_savepoint)
    }

    pub fn rollback_to_savepoint(&mut self, name: &str) -> Result<()> {
        self.savepoint_call(name, zova_sys::zova_database_rollback_to_savepoint)
    }

    pub fn release_savepoint(&mut self, name: &str) -> Result<()> {
        self.savepoint_call(name, zova_sys::zova_database_release_savepoint)
    }

    /// Run `f` inside one named savepoint.
    ///
    /// An `Err` from `f` rolls back to the savepoint and releases it. So does a
    /// release that fails, such as a commit that breaks a deferred foreign key,
    /// whose error is returned, and a panic in `f`, which then continues. No
    /// transaction this call started stays open or, after a `Conflict`, blocks
    /// the handle; one the caller opened does.
    pub fn with_savepoint<T>(
        &mut self,
        name: &str,
        f: impl FnOnce(&mut Database) -> Result<T>,
    ) -> Result<T> {
        let owned = !self.in_transaction()?;
        self.savepoint(name)?;
        let result = match catch_unwind(AssertUnwindSafe(|| f(self))) {
            Ok(result) => result,
            Err(panic) => {
                let _ = self.undo_savepoint(name, owned);
                resume_unwind(panic);
            }
        };
        match result {
            Ok(value) => {
                if let Err(error) = self.release_savepoint(name) {
                    let _ = self.undo_savepoint(name, owned);
                    return Err(error);
                }
                Ok(value)
            }
            Err(error) => {
                self.undo_savepoint(name, owned)?;
                Err(error)
            }
        }
    }

    pub fn notify(&mut self, channel: &str, payload: &str) -> Result<()> {
        notify_raw(self.raw_ptr(), channel, payload)
    }

    pub fn listen(&mut self, channel: &str) -> Result<Subscription> {
        let raw = listen_raw(self.raw_ptr(), channel)?;
        Ok(Subscription::new(raw, self.inner.clone()))
    }

    pub fn vacuum(&mut self) -> Result<()> {
        self.simple(zova_sys::zova_database_vacuum)
    }

    pub fn set_busy_timeout(&mut self, milliseconds: u32) -> Result<()> {
        let request = zova_sys::zova_database_busy_timeout_request {
            db: self.raw_ptr(),
            milliseconds,
        };
        self.status(unsafe { zova_sys::zova_database_set_busy_timeout(&request) })
    }

    pub fn last_insert_rowid(&mut self) -> Result<i64> {
        let mut rowid = 0;
        let request = zova_sys::zova_database_last_insert_rowid_request {
            db: self.raw_ptr(),
            out_rowid: &mut rowid,
        };
        self.status(unsafe { zova_sys::zova_database_last_insert_rowid(&request) })?;
        Ok(rowid)
    }

    pub fn changes(&mut self) -> Result<i64> {
        let mut changes = 0;
        let request = zova_sys::zova_database_changes_request {
            db: self.raw_ptr(),
            out_changes: &mut changes,
        };
        self.status(unsafe { zova_sys::zova_database_changes(&request) })?;
        Ok(changes)
    }

    pub fn total_changes(&mut self) -> Result<i64> {
        let mut total_changes = 0;
        let request = zova_sys::zova_database_total_changes_request {
            db: self.raw_ptr(),
            out_total_changes: &mut total_changes,
        };
        self.status(unsafe { zova_sys::zova_database_total_changes(&request) })?;
        Ok(total_changes)
    }

    /// Whether a transaction the caller started is open, or blocks the handle
    /// after a `Conflict` until its rollback. For the bindings built on this
    /// crate.
    #[doc(hidden)]
    pub fn in_transaction(&mut self) -> Result<bool> {
        let mut open = 0;
        let request = zova_sys::zova_database_in_transaction_request {
            db: self.raw_ptr(),
            out_open: &mut open,
        };
        self.status(unsafe { zova_sys::zova_database_in_transaction(&request) })?;
        Ok(open != 0)
    }

    /// Undo the savepoint `name` and everything after it. If the savepoint
    /// started its transaction (`owned`), end that too: a write left running
    /// blocks every release, and a `Conflict` waits for a rollback.
    #[doc(hidden)]
    pub fn undo_savepoint(&mut self, name: &str, owned: bool) -> Result<()> {
        let undone = self
            .rollback_to_savepoint(name)
            .and_then(|()| self.release_savepoint(name));
        if owned && self.in_transaction()? {
            return self.rollback();
        }
        undone
    }

    /// Whether any member of this set (main and bound stores) changed since
    /// the previous call on this handle: a commit through this handle,
    /// another handle, or another process. The first call reports `true`.
    /// Inside a transaction, commits by others show up after it ends.
    pub fn has_changed(&mut self) -> Result<bool> {
        let mut changed = 0;
        let request = zova_sys::zova_database_has_changed_request {
            db: self.raw_ptr(),
            out_changed: &mut changed,
        };
        self.status(unsafe { zova_sys::zova_database_has_changed(&request) })?;
        Ok(changed != 0)
    }

    fn open_or_create(path: impl AsRef<Path>, create: bool) -> Result<Self> {
        let path = path_to_cstring(path.as_ref())?;
        let mut db = ptr::null_mut();
        let mut message = empty_message();
        let request = zova_sys::zova_database_open_request {
            path: path.as_ptr(),
            out_db: &mut db,
            out_error_message: &mut message,
        };
        let status = unsafe {
            if create {
                zova_sys::zova_database_create(&request)
            } else {
                zova_sys::zova_database_open(&request)
            }
        };
        if status != zova_sys::ZOVA_OK {
            return Err(Error::from_status(status, take_message(&mut message)));
        }
        let raw = NonNull::new(db)
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None))?;
        Ok(Self {
            inner: Rc::new(DatabaseInner {
                raw,
                _not_send_sync: PhantomData,
                pool: None,
                parent: None,
            }),
        })
    }

    fn simple(
        &mut self,
        function: unsafe extern "C" fn(
            *const zova_sys::zova_database_simple_request,
        ) -> zova_sys::zova_status,
    ) -> Result<()> {
        let request = zova_sys::zova_database_simple_request { db: self.raw_ptr() };
        self.status(unsafe { function(&request) })
    }

    fn savepoint_call(
        &mut self,
        name: &str,
        function: unsafe extern "C" fn(
            *const zova_sys::zova_database_savepoint_request,
        ) -> zova_sys::zova_status,
    ) -> Result<()> {
        let name = cstring(name, "savepoint name")?;
        let request = zova_sys::zova_database_savepoint_request {
            db: self.raw_ptr(),
            name: name.as_ptr(),
        };
        self.status(unsafe { function(&request) })
    }

    pub(crate) fn status(&mut self, status: i32) -> Result<()> {
        db_status(self.raw_ptr(), status)
    }

    pub(crate) fn raw_ptr(&mut self) -> *mut zova_sys::zova_database {
        self.inner.raw_ptr()
    }
}

impl DatabaseInner {
    pub(crate) fn raw_ptr(&self) -> *mut zova_sys::zova_database {
        self.raw.as_ptr()
    }
}

impl Drop for DatabaseInner {
    fn drop(&mut self) {
        if self.parent.is_some() {
            // SAFETY: a view is freed once; its parent stays open until the
            // `parent` reference drops after this.
            unsafe { zova_sys::zova_database_store_view_free(self.raw.as_ptr()) };
            return;
        }
        match &self.pool {
            // Child handles keep this value alive, so none is live here and
            // the release cannot be refused.
            Some(pool) => pool.release(self.raw.as_ptr()),
            None => unsafe {
                let _ = zova_sys::zova_database_close(self.raw.as_ptr());
            },
        }
    }
}

impl fmt::Debug for Database {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Database").finish_non_exhaustive()
    }
}

pub(crate) fn db_status(db: *mut zova_sys::zova_database, status: i32) -> Result<()> {
    if status == zova_sys::ZOVA_OK {
        return Ok(());
    }
    let message = unsafe {
        let ptr = zova_sys::zova_database_last_error_message(db);
        if ptr.is_null() {
            None
        } else {
            Some(CStr::from_ptr(ptr).to_string_lossy().into_owned())
        }
    };
    Err(Error::from_status(status, message))
}

pub(crate) fn cstring(value: &str, context: &'static str) -> Result<CString> {
    CString::new(value).map_err(|_| Error::InteriorNul { context })
}

pub(crate) fn path_to_cstring(path: &Path) -> Result<CString> {
    let value = path.to_str().ok_or(Error::NonUtf8Path)?;
    cstring(value, "path")
}

pub fn restore_backup(
    source: impl AsRef<Path>,
    destination: impl AsRef<Path>,
    options: RestoreOptions,
) -> Result<()> {
    let source = path_to_cstring(source.as_ref())?;
    let destination = path_to_cstring(destination.as_ref())?;
    let mut message = empty_message();
    let request = zova_sys::zova_database_restore_request {
        source_path: source.as_ptr(),
        destination_path: destination.as_ptr(),
        flags: restore_flags(options),
        out_error_message: &mut message,
    };
    let status = unsafe { zova_sys::zova_database_restore(&request) };
    if status == zova_sys::ZOVA_OK {
        return Ok(());
    }
    Err(Error::from_status(status, take_message(&mut message)))
}

/// Restore a valid `.zova` backup file into a new volatile in-memory database.
///
/// The returned database owns the source's schema and data entirely in memory
/// and never creates database, WAL, or journal files.
pub fn restore_backup_to_memory(
    source: impl AsRef<Path>,
    options: RestoreOptions,
) -> Result<Database> {
    let source = path_to_cstring(source.as_ref())?;
    let mut db = ptr::null_mut();
    let mut message = empty_message();
    let request = zova_sys::zova_database_restore_to_memory_request {
        source_path: source.as_ptr(),
        flags: restore_flags(options),
        out_db: &mut db,
        out_error_message: &mut message,
    };
    let status = unsafe { zova_sys::zova_database_restore_to_memory(&request) };
    if status != zova_sys::ZOVA_OK {
        return Err(Error::from_status(status, take_message(&mut message)));
    }
    let raw = NonNull::new(db)
        .ok_or_else(|| Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None))?;
    Ok(Database {
        inner: Rc::new(DatabaseInner {
            raw,
            _not_send_sync: PhantomData,
            pool: None,
            parent: None,
        }),
    })
}

pub(crate) fn backup_flags(options: BackupOptions) -> u32 {
    let mut flags = 0;
    if !options.verify {
        flags |= zova_sys::ZOVA_BACKUP_NO_VERIFY;
    }
    if options.store_files {
        flags |= zova_sys::ZOVA_BACKUP_STORE_FILES;
    }
    flags
}

pub(crate) fn compact_flags(options: CompactOptions) -> u32 {
    let mut flags = 0;
    if !options.verify {
        flags |= zova_sys::ZOVA_COMPACT_NO_VERIFY;
    }
    if options.store_files {
        flags |= zova_sys::ZOVA_COMPACT_STORE_FILES;
    }
    flags
}

/// Probe a `.zova` file's storage format without opening or mutating it.
///
/// The probe never requires an open database handle and never writes to the
/// probed file.
pub fn probe_format(path: impl AsRef<Path>) -> Result<FormatInfo> {
    let path = path_to_cstring(path.as_ref())?;
    let mut info = zova_sys::zova_database_format_info {
        format_version: 0,
        compatibility: zova_sys::ZOVA_FORMAT_CURRENT,
    };
    let mut message = empty_message();
    let request = zova_sys::zova_database_probe_format_request {
        path: path.as_ptr(),
        out_info: &mut info,
        out_error_message: &mut message,
    };
    let status = unsafe { zova_sys::zova_database_probe_format(&request) };
    if status != zova_sys::ZOVA_OK {
        return Err(Error::from_status(status, take_message(&mut message)));
    }
    Ok(FormatInfo {
        format_version: info.format_version,
        compatibility: FormatCompatibility::from_raw(info.compatibility)?,
    })
}

/// Migrate a `.zova` file forward to this release's storage format.
///
/// Migration is explicit, copy-forward, and source-preserving: the source file
/// is never mutated, the destination must not already exist, and any failure
/// removes attempted output. When `options.verify` is true (the default), the
/// migrated destination is verified after the copy.
pub fn migrate_database(
    source: impl AsRef<Path>,
    destination: impl AsRef<Path>,
    options: MigrateOptions,
) -> Result<()> {
    let source = path_to_cstring(source.as_ref())?;
    let destination = path_to_cstring(destination.as_ref())?;
    let mut message = empty_message();
    let request = zova_sys::zova_database_migrate_request {
        source_path: source.as_ptr(),
        destination_path: destination.as_ptr(),
        flags: migrate_flags(options),
        out_error_message: &mut message,
    };
    let status = unsafe { zova_sys::zova_database_migrate(&request) };
    if status == zova_sys::ZOVA_OK {
        return Ok(());
    }
    Err(Error::from_status(status, take_message(&mut message)))
}

/// `migrate_database` with explicitly selected native bundles.
///
/// Migration verifies the destination with every installed extension, so a
/// database with a non-bundled extension installed needs that extension's
/// bundle here. Bundles go through the same trust checks as
/// [`Database::open_with_extensions`]; empty options behave exactly like
/// [`migrate_database`], and any failure publishes nothing.
pub fn migrate_database_with_extensions(
    source: impl AsRef<Path>,
    destination: impl AsRef<Path>,
    options: MigrateOptions,
    extensions: &ExtensionOptions,
) -> Result<()> {
    migrate_database_with_plugins(source, destination, options, extensions, &[])
}

/// [`migrate_database_with_extensions`] that also composes plugins linked into
/// this process, for databases with a linked extension installed.
pub fn migrate_database_with_plugins(
    source: impl AsRef<Path>,
    destination: impl AsRef<Path>,
    options: MigrateOptions,
    extensions: &ExtensionOptions,
    plugins: &[LinkedPlugin],
) -> Result<()> {
    let plugin_ptrs = plugin_pointers(plugins);
    let source = path_to_cstring(source.as_ref())?;
    let destination = path_to_cstring(destination.as_ref())?;
    let extension_args = ExtensionCArgs::new(extensions)?;
    let mut message = empty_message();
    let request = zova_sys::zova_database_migrate_extensions_request {
        source_path: source.as_ptr(),
        destination_path: destination.as_ptr(),
        flags: migrate_flags(options),
        extension_bundle_paths: extension_args.bundle_paths(),
        extension_bundle_count: extension_args.bundle_count(),
        trust_store_path: extension_args.trust_store_path(),
        plugins: slice_or_null(&plugin_ptrs),
        plugin_count: plugin_ptrs.len(),
        out_error_message: &mut message,
    };
    // SAFETY: all inputs and outputs stay live throughout the synchronous call.
    let status = unsafe { zova_sys::zova_database_migrate_with_extensions(&request) };
    if status == zova_sys::ZOVA_OK {
        return Ok(());
    }
    Err(Error::from_status(status, take_message(&mut message)))
}

/// [`migrate_database_with_extensions`] that reports [`Progress`] to
/// `progress`.
///
/// The closure runs on the calling thread. Returning [`ControlFlow::Break`]
/// cancels the migration: it fails with [`crate::Status::Interrupted`], leaves
/// the source set unchanged, and creates no destination files. The last
/// [`crate::ProgressPhase::Publish`] event follows the commit, so its return
/// value is ignored.
pub fn migrate_database_with_progress(
    source: impl AsRef<Path>,
    destination: impl AsRef<Path>,
    options: MigrateOptions,
    extensions: &ExtensionOptions,
    progress: impl FnMut(Progress) -> ControlFlow<()>,
) -> Result<()> {
    migrate_database_with_plugins_and_progress(
        source,
        destination,
        options,
        extensions,
        &[],
        progress,
    )
}

/// [`migrate_database_with_progress`] that also composes plugins linked into
/// this process.
pub fn migrate_database_with_plugins_and_progress(
    source: impl AsRef<Path>,
    destination: impl AsRef<Path>,
    options: MigrateOptions,
    extensions: &ExtensionOptions,
    plugins: &[LinkedPlugin],
    mut progress: impl FnMut(Progress) -> ControlFlow<()>,
) -> Result<()> {
    let plugin_ptrs = plugin_pointers(plugins);
    let source = path_to_cstring(source.as_ref())?;
    let destination = path_to_cstring(destination.as_ref())?;
    let extension_args = ExtensionCArgs::new(extensions)?;
    let mut message = empty_message();
    let mut bridge = ProgressBridge::new(&mut progress);
    let request = zova_sys::zova_database_migrate_progress_request {
        source_path: source.as_ptr(),
        destination_path: destination.as_ptr(),
        flags: migrate_flags(options),
        extension_bundle_paths: extension_args.bundle_paths(),
        extension_bundle_count: extension_args.bundle_count(),
        trust_store_path: extension_args.trust_store_path(),
        plugins: slice_or_null(&plugin_ptrs),
        plugin_count: plugin_ptrs.len(),
        progress: bridge.callback(),
        progress_user_data: bridge.user_data(),
        out_error_message: &mut message,
    };
    // SAFETY: all inputs, outputs, and the bridge stay live throughout the
    // synchronous call.
    let status = unsafe { zova_sys::zova_database_migrate_with_progress(&request) };
    let result = if status == zova_sys::ZOVA_OK {
        Ok(())
    } else {
        Err(Error::from_status(status, take_message(&mut message)))
    };
    bridge.finish(result)
}

pub(crate) fn restore_flags(options: RestoreOptions) -> u32 {
    let mut flags = 0;
    if !options.verify {
        flags |= zova_sys::ZOVA_RESTORE_NO_VERIFY;
    }
    if options.store_files {
        flags |= zova_sys::ZOVA_RESTORE_STORE_FILES;
    }
    flags
}

pub(crate) fn migrate_flags(options: MigrateOptions) -> u32 {
    let mut flags = 0;
    if !options.verify {
        flags |= zova_sys::ZOVA_MIGRATE_NO_VERIFY;
    }
    if options.commit_protocol == CommitProtocol::PlainWal {
        flags |= zova_sys::ZOVA_MIGRATE_PLAIN_WAL;
    }
    flags
}

pub(crate) fn empty_message() -> zova_sys::zova_message {
    zova_sys::zova_message {
        data: ptr::null_mut(),
        len: 0,
    }
}

pub(crate) fn take_message(message: &mut zova_sys::zova_message) -> Option<String> {
    if message.data.is_null() {
        return None;
    }
    let bytes = unsafe { std::slice::from_raw_parts(message.data.cast::<u8>(), message.len) };
    let text = String::from_utf8_lossy(bytes).into_owned();
    unsafe {
        zova_sys::zova_message_free(message);
    }
    Some(text)
}

/// Numeric identity of the Zova C ABI linked into this binding.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct AbiVersion {
    pub major: u32,
    pub minor: u32,
    pub patch: u32,
}

/// Return the C ABI version reported by the linked Zova library.
pub fn abi_version() -> AbiVersion {
    unsafe {
        AbiVersion {
            major: zova_sys::zova_abi_version_major(),
            minor: zova_sys::zova_abi_version_minor(),
            patch: zova_sys::zova_abi_version_patch(),
        }
    }
}

/// Return the C ABI version string, such as `"1.6.0"`.
pub fn abi_version_string() -> &'static str {
    let value = unsafe { std::ffi::CStr::from_ptr(zova_sys::zova_abi_version_string()) };
    value.to_str().expect("Zova ABI version string is ASCII")
}

/// Load a `.zovaext` bundle's entrypoint and validate it without trusting it.
/// `None` selects Zova's default trust store.
pub fn verify_extension_bundle(
    bundle_path: impl AsRef<Path>,
    trust_store_path: Option<&Path>,
) -> Result<()> {
    extension_bundle_call(bundle_path.as_ref(), trust_store_path, |request| unsafe {
        zova_sys::zova_extension_bundle_verify(request)
    })
}

/// Record a bundle's manifest and library hash in the selected trust store.
pub fn trust_extension_bundle(
    bundle_path: impl AsRef<Path>,
    trust_store_path: Option<&Path>,
) -> Result<()> {
    extension_bundle_call(bundle_path.as_ref(), trust_store_path, |request| unsafe {
        zova_sys::zova_extension_bundle_trust(request)
    })
}

/// Remove trust records matching a bundle path or an extension name. Returns
/// whether any record was removed.
pub fn untrust_extension_bundle(identifier: &str, trust_store_path: Option<&Path>) -> Result<bool> {
    let identifier = cstring(identifier, "extension bundle identifier")?;
    let trust = trust_store_path.map(path_to_cstring).transpose()?;
    let mut removed = 0u8;
    let mut message = empty_message();
    let request = zova_sys::zova_extension_bundle_untrust_request {
        identifier: identifier.as_ptr(),
        trust_store_path: trust.as_ref().map_or(ptr::null(), |path| path.as_ptr()),
        out_removed: &mut removed,
        out_error_message: &mut message,
    };
    let status = unsafe { zova_sys::zova_extension_bundle_untrust(&request) };
    if status != zova_sys::ZOVA_OK {
        return Err(Error::from_status(status, take_message(&mut message)));
    }
    Ok(removed != 0)
}

fn extension_bundle_call(
    bundle_path: &Path,
    trust_store_path: Option<&Path>,
    call: impl FnOnce(*const zova_sys::zova_extension_bundle_request) -> i32,
) -> Result<()> {
    let bundle = path_to_cstring(bundle_path)?;
    let trust = trust_store_path.map(path_to_cstring).transpose()?;
    let mut message = empty_message();
    let request = zova_sys::zova_extension_bundle_request {
        bundle_path: bundle.as_ptr(),
        trust_store_path: trust.as_ref().map_or(ptr::null(), |path| path.as_ptr()),
        out_error_message: &mut message,
    };
    let status = call(&request);
    if status != zova_sys::ZOVA_OK {
        return Err(Error::from_status(status, take_message(&mut message)));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compatibilities_decode_and_an_unknown_one_is_an_error() {
        for (code, compatibility) in [
            (0, FormatCompatibility::Current),
            (1, FormatCompatibility::Migratable),
            (2, FormatCompatibility::UnsupportedLegacy),
            (3, FormatCompatibility::UnsupportedFuture),
        ] {
            assert_eq!(FormatCompatibility::from_raw(code), Ok(compatibility));
        }
        for code in [-1, 77] {
            assert_eq!(
                FormatCompatibility::from_raw(code),
                Err(Error::unknown_code("format compatibility", code))
            );
        }
    }

    /// The pages are already released, so a member with unknown codes is
    /// reported, neither dropped nor an error.
    #[test]
    fn a_reclaimed_member_with_unknown_codes_is_reported() {
        // SAFETY: the result holds integers only.
        let mut raw: zova_sys::zova_reclaim_result = unsafe { std::mem::zeroed() };
        let codes = [(1, 0), (2, 1), (3, 2), (4, 77), (78, 0)];
        raw.member_count = codes.len();
        for (index, (member, auto_vacuum)) in codes.into_iter().enumerate() {
            raw.members[index].member = member;
            raw.members[index].auto_vacuum = auto_vacuum;
            raw.members[index].pages_released = 9;
        }
        let members = reclaimed_members(&raw);
        assert_eq!(
            members
                .iter()
                .map(|m| (m.member, m.auto_vacuum))
                .collect::<Vec<_>>(),
            [
                (ProgressMember::Main, AutoVacuum::None),
                (ProgressMember::ObjectStore, AutoVacuum::Full),
                (ProgressMember::VectorStore, AutoVacuum::Incremental),
                (ProgressMember::GraphStore, AutoVacuum::Unknown(77)),
                (ProgressMember::Unknown(78), AutoVacuum::None),
            ]
        );
        assert!(members.iter().all(|m| m.pages_released == 9));
    }
}
