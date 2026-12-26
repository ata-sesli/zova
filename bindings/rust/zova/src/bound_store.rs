//! Bound stores: separate store files that hold a main database's objects,
//! vectors or graphs, several of each kind.
//!
//! Each store has a name, unique within its kind, that matches
//! `[a-z][a-z0-9_]{0,31}`; the calls without a name use the store named
//! `default`. While no store of a kind is bound, that kind's data lives in the
//! main database; once one is, the calls of that kind on a [`Database`] go to
//! its `default` store ([`crate::Status::BoundStoreNotFound`] when it has
//! none), and [`Database::store_view`] reaches the others.

use crate::database::{cstring, empty_message, path_to_cstring, take_message};
use crate::error::{Error, Result};
use crate::extension::string_from_parts;
use crate::store_view::StoreView;
use crate::Database;
use std::ffi::CString;
use std::path::{Path, PathBuf};
use std::ptr::{self, NonNull};

/// Kind of a bound store.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum StoreRole {
    Object,
    Vector,
    Graph,
}

/// The kind of a bound store; the same type as [`StoreRole`].
pub type StoreKind = StoreRole;

/// Name of the store that calls naming no store use.
pub const DEFAULT_STORE_NAME: &str = "default";

impl StoreRole {
    pub(crate) fn code(self) -> u32 {
        match self {
            Self::Object => zova_sys::ZOVA_PROGRESS_MEMBER_OBJECT_STORE,
            Self::Vector => zova_sys::ZOVA_PROGRESS_MEMBER_VECTOR_STORE,
            Self::Graph => zova_sys::ZOVA_PROGRESS_MEMBER_GRAPH_STORE,
        }
    }

    pub(crate) fn from_code(code: u32) -> Result<Self> {
        match code {
            zova_sys::ZOVA_PROGRESS_MEMBER_OBJECT_STORE => Ok(Self::Object),
            zova_sys::ZOVA_PROGRESS_MEMBER_VECTOR_STORE => Ok(Self::Vector),
            zova_sys::ZOVA_PROGRESS_MEMBER_GRAPH_STORE => Ok(Self::Graph),
            _ => Err(Error::unknown_code("store kind", code)),
        }
    }
}

/// One bound store, from [`Database::list_stores`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoreEntry {
    pub role: StoreRole,
    pub name: String,
    /// The store's slot, from 1 to 30.
    pub slot: u32,
    /// The path as recorded at bind time.
    pub path: PathBuf,
}

fn store_name(name: &str) -> Result<CString> {
    cstring(name, "store name")
}

/// The store bound for one role, from [`Database::bound_store`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BoundStoreInfo {
    /// The path as recorded at bind time; a relative path resolves against
    /// the opening process's current directory.
    pub path: PathBuf,
    pub store_id: String,
    pub bound_set_id: String,
    pub epoch: u64,
}

/// Rows [`Database::split_store`] moved into the new store. Only the counts
/// of the split role are set.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct SplitStoreCounts {
    pub objects: u64,
    pub chunks: u64,
    pub manifest_rows: u64,
    pub vector_collections: u64,
    pub vectors: u64,
    pub graphs: u64,
    pub nodes: u64,
    pub edges: u64,
}

/// Create an empty store file for `role` at `path`, which must end in `.zova`
/// and must not exist ([`crate::Status::DestinationExists`]).
pub fn create_store(role: StoreRole, path: impl AsRef<Path>) -> Result<()> {
    let path = path_to_cstring(path.as_ref())?;
    let mut message = empty_message();
    let request = zova_sys::zova_database_create_store_request {
        path: path.as_ptr(),
        member: role.code(),
        out_error_message: &mut message,
    };
    // SAFETY: the request and message outlive the synchronous call.
    let status = unsafe { zova_sys::zova_database_create_store(&request) };
    if status == zova_sys::ZOVA_OK {
        return Ok(());
    }
    Err(Error::from_status(status, take_message(&mut message)))
}

/// The new file of a bound store, for [`relocate_stores`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StoreMove<'a> {
    pub role: StoreRole,
    /// [`DEFAULT_STORE_NAME`] for the store that calls naming no store use.
    pub name: &'a str,
    /// Recorded as given.
    pub path: &'a Path,
}

/// Save the new paths of bound stores whose files were moved or renamed, so
/// that the CWAL set whose main file is `path` opens again. `moves` must have
/// every store that is missing, and no other handle may have the set open
/// ([`crate::Status::Busy`] after `busy_timeout_ms`). No file is moved, copied
/// or deleted; a store's `-wal` file, if it has one, must be beside its new
/// file. A second call with the same moves changes nothing.
///
/// The present path of a store accepts a file that was changed or replaced
/// outside Zova. Every such store must be in `moves`, and none may have a WAL
/// with commits beside it: otherwise [`crate::Status::CommitSetNeedsRepair`],
/// whose message says what to do.
///
/// Returns the indexes of the `moves` whose file nothing shows to be the
/// newest copy of its store. An older copy that only commits of that store
/// alone followed is not refused, and those commits are then missing.
///
/// Fails with [`crate::Status::BoundStoreInvalid`] when a file is not the
/// store the set has bound, [`crate::Status::BoundStoreExists`] when another
/// copy is at the recorded path, [`crate::Status::CommitSetNeedsRepair`] when
/// commits were left behind there, a crash interrupted a commit or a file is
/// an older copy, [`crate::Status::ReplicationStandby`] for a standby, and
/// [`crate::Status::MigrationRequired`] for a set that does not use CWAL.
pub fn relocate_stores(
    path: impl AsRef<Path>,
    moves: &[StoreMove<'_>],
    busy_timeout_ms: u32,
) -> Result<Vec<usize>> {
    let path = path_to_cstring(path.as_ref())?;
    let strings = moves
        .iter()
        .map(|item| Ok((store_name(item.name)?, path_to_cstring(item.path)?)))
        .collect::<Result<Vec<_>>>()?;
    let raw: Vec<_> = moves
        .iter()
        .zip(&strings)
        .map(|(item, (name, path))| zova_sys::zova_store_move {
            member: item.role.code(),
            name: name.as_ptr(),
            path: path.as_ptr(),
        })
        .collect();
    let mut unproven = 0u32;
    let mut message = empty_message();
    let request = zova_sys::zova_database_relocate_stores_request {
        path: path.as_ptr(),
        moves: raw.as_ptr(),
        moves_len: raw.len(),
        busy_timeout_ms,
        out_unproven: &mut unproven,
        out_error_message: &mut message,
    };
    // SAFETY: the request, the moves and their strings outlive the synchronous call.
    let status = unsafe { zova_sys::zova_database_relocate_stores(&request) };
    if status != zova_sys::ZOVA_OK {
        return Err(Error::from_status(status, take_message(&mut message)));
    }
    Ok((0..moves.len())
        .filter(|i| unproven >> i & 1 != 0)
        .collect())
}

impl Database {
    /// Bind the store file at `path` for `role`, or replace the store already
    /// bound for it. The path is recorded as given. A first bind fails with
    /// [`crate::Status::BoundStoreExists`] while this database still holds data
    /// of that role; [`Database::split_store`] moves it instead.
    ///
    /// Bind, split and unbind need a read-write handle
    /// ([`crate::Status::ReadOnly`]) outside a transaction
    /// ([`crate::Status::ObjectTransactionActive`]), under either commit
    /// protocol, with or without replication.
    /// Changing the object store also needs no live object writers or readers
    /// on the handle ([`crate::Status::Misuse`]).
    pub fn bind_store(&mut self, role: StoreRole, path: impl AsRef<Path>) -> Result<()> {
        let db = self.raw_ptr();
        bind_store_raw(db, |status| self.status(status), role, path.as_ref())
    }

    /// Create a store file at `path`, move this database's data of `role`
    /// into it in one transaction, and bind it. Fails with
    /// [`crate::Status::BoundStoreExists`] when `role` is already bound.
    pub fn split_store(
        &mut self,
        role: StoreRole,
        path: impl AsRef<Path>,
    ) -> Result<SplitStoreCounts> {
        let db = self.raw_ptr();
        split_store_raw(db, |status| self.status(status), role, path.as_ref())
    }

    /// Remove the binding of `role` ([`crate::Status::BoundStoreNotFound`]
    /// when there is none). The store file is left as it is.
    pub fn unbind_store(&mut self, role: StoreRole) -> Result<()> {
        let db = self.raw_ptr();
        unbind_store_raw(db, |status| self.status(status), role)
    }

    /// The store bound for `role`, or `None`.
    pub fn bound_store(&mut self, role: StoreRole) -> Result<Option<BoundStoreInfo>> {
        let db = self.raw_ptr();
        bound_store_raw(db, |status| self.status(status), role)
    }

    /// Bind the store file at `path` as the store `name` of `role`. Fails
    /// with [`crate::Status::BoundStoreExists`] when that store, or that
    /// file, is already bound, and, for the first store of a kind, while this
    /// database still holds data of that kind;
    /// [`crate::Status::BoundStoreLimit`] when 30 stores are bound; and
    /// [`crate::Status::InvalidArgument`] for an invalid name.
    pub fn bind_named_store(
        &mut self,
        role: StoreRole,
        name: &str,
        path: impl AsRef<Path>,
    ) -> Result<()> {
        let name = store_name(name)?;
        let db = self.raw_ptr();
        bind_named_store_raw(
            db,
            |status| self.status(status),
            role,
            Some(&name),
            path.as_ref(),
        )
    }

    /// [`Database::split_store`] into a store named `name`.
    pub fn split_named_store(
        &mut self,
        role: StoreRole,
        name: &str,
        path: impl AsRef<Path>,
    ) -> Result<SplitStoreCounts> {
        let name = store_name(name)?;
        let db = self.raw_ptr();
        split_named_store_raw(
            db,
            |status| self.status(status),
            role,
            Some(&name),
            path.as_ref(),
        )
    }

    /// Remove the binding of the store `name` of `role`.
    pub fn unbind_named_store(&mut self, role: StoreRole, name: &str) -> Result<()> {
        let name = store_name(name)?;
        let db = self.raw_ptr();
        unbind_named_store_raw(db, |status| self.status(status), role, Some(&name))
    }

    /// The store `name` of `role`, or `None`.
    pub fn named_store(&mut self, role: StoreRole, name: &str) -> Result<Option<BoundStoreInfo>> {
        let name = store_name(name)?;
        let db = self.raw_ptr();
        bound_named_store_raw(db, |status| self.status(status), role, Some(&name))
    }

    /// Every bound store, ordered by slot, read from one snapshot.
    pub fn list_stores(&mut self) -> Result<Vec<StoreEntry>> {
        let db = self.raw_ptr();
        list_stores_raw(db, |status| self.status(status))
    }

    /// A view of the bound store `name` of `kind`, borrowing this database;
    /// see [`StoreView`]. Fails with [`crate::Status::BoundStoreNotFound`]
    /// when no such store is bound.
    pub fn store_view(&self, kind: StoreKind, name: &str) -> Result<StoreView<'_>> {
        let name = store_name(name)?;
        let db = self.inner.raw_ptr();
        let mut view = ptr::null_mut();
        // SAFETY: name and view outlive the synchronous call.
        let code = unsafe {
            zova_sys::zova_database_store_view(db, kind.code(), name.as_ptr(), &mut view)
        };
        crate::database::db_status(db, code)?;
        let raw = NonNull::new(view)
            .ok_or_else(|| Error::from_status(zova_sys::ZOVA_INVALID_ARGUMENT, None))?;
        Ok(StoreView::new(
            Database::from_store_view(raw, self.inner.clone()),
            kind,
        ))
    }
}

pub(crate) fn bind_store_raw(
    db: *mut zova_sys::zova_database,
    status: impl FnOnce(i32) -> Result<()>,
    role: StoreRole,
    path: &Path,
) -> Result<()> {
    bind_named_store_raw(db, status, role, None, path)
}

pub(crate) fn bind_named_store_raw(
    db: *mut zova_sys::zova_database,
    status: impl FnOnce(i32) -> Result<()>,
    role: StoreRole,
    name: Option<&CString>,
    path: &Path,
) -> Result<()> {
    let path = path_to_cstring(path)?;
    let request = zova_sys::zova_database_bind_store_request {
        db,
        member: role.code(),
        path: path.as_ptr(),
        name: name.map_or(ptr::null(), |name| name.as_ptr()),
    };
    // SAFETY: the request outlives the synchronous call.
    status(unsafe { zova_sys::zova_database_bind_store(&request) })
}

pub(crate) fn split_store_raw(
    db: *mut zova_sys::zova_database,
    status: impl FnOnce(i32) -> Result<()>,
    role: StoreRole,
    path: &Path,
) -> Result<SplitStoreCounts> {
    split_named_store_raw(db, status, role, None, path)
}

pub(crate) fn split_named_store_raw(
    db: *mut zova_sys::zova_database,
    status: impl FnOnce(i32) -> Result<()>,
    role: StoreRole,
    name: Option<&CString>,
    path: &Path,
) -> Result<SplitStoreCounts> {
    let path = path_to_cstring(path)?;
    let mut out = zova_sys::zova_split_store_result::default();
    let request = zova_sys::zova_database_split_store_request {
        db,
        member: role.code(),
        path: path.as_ptr(),
        out_result: &mut out,
        name: name.map_or(ptr::null(), |name| name.as_ptr()),
    };
    // SAFETY: the request and result outlive the synchronous call.
    status(unsafe { zova_sys::zova_database_split_store(&request) })?;
    Ok(SplitStoreCounts {
        objects: out.objects,
        chunks: out.chunks,
        manifest_rows: out.manifest_rows,
        vector_collections: out.vector_collections,
        vectors: out.vectors,
        graphs: out.graphs,
        nodes: out.nodes,
        edges: out.edges,
    })
}

pub(crate) fn unbind_store_raw(
    db: *mut zova_sys::zova_database,
    status: impl FnOnce(i32) -> Result<()>,
    role: StoreRole,
) -> Result<()> {
    unbind_named_store_raw(db, status, role, None)
}

pub(crate) fn unbind_named_store_raw(
    db: *mut zova_sys::zova_database,
    status: impl FnOnce(i32) -> Result<()>,
    role: StoreRole,
    name: Option<&CString>,
) -> Result<()> {
    let request = zova_sys::zova_database_unbind_store_request {
        db,
        member: role.code(),
        name: name.map_or(ptr::null(), |name| name.as_ptr()),
    };
    // SAFETY: the request outlives the synchronous call.
    status(unsafe { zova_sys::zova_database_unbind_store(&request) })
}

pub(crate) fn bound_store_raw(
    db: *mut zova_sys::zova_database,
    status: impl FnOnce(i32) -> Result<()>,
    role: StoreRole,
) -> Result<Option<BoundStoreInfo>> {
    bound_named_store_raw(db, status, role, None)
}

pub(crate) fn bound_named_store_raw(
    db: *mut zova_sys::zova_database,
    status: impl FnOnce(i32) -> Result<()>,
    role: StoreRole,
    name: Option<&CString>,
) -> Result<Option<BoundStoreInfo>> {
    let mut info = zova_sys::zova_bound_store_info {
        path: ptr::null_mut(),
        path_len: 0,
        store_id: ptr::null_mut(),
        store_id_len: 0,
        bound_set_id: ptr::null_mut(),
        bound_set_id_len: 0,
        epoch: 0,
    };
    let request = zova_sys::zova_database_bound_store_info_request {
        db,
        member: role.code(),
        out_info: &mut info,
        name: name.map_or(ptr::null(), |name| name.as_ptr()),
    };
    // SAFETY: the request and info outlive the synchronous call.
    let code = unsafe { zova_sys::zova_database_bound_store_info(&request) };
    if code == zova_sys::ZOVA_BOUND_STORE_NOT_FOUND {
        return Ok(None);
    }
    status(code)?;
    let out = (|| {
        Ok(BoundStoreInfo {
            path: PathBuf::from(string_from_parts(info.path, info.path_len)?),
            store_id: string_from_parts(info.store_id, info.store_id_len)?,
            bound_set_id: string_from_parts(info.bound_set_id, info.bound_set_id_len)?,
            epoch: info.epoch,
        })
    })();
    // SAFETY: info was filled by the call above and is freed once.
    unsafe { zova_sys::zova_bound_store_info_free(&mut info) };
    out.map(Some)
}

pub(crate) fn list_stores_raw(
    db: *mut zova_sys::zova_database,
    status: impl FnOnce(i32) -> Result<()>,
) -> Result<Vec<StoreEntry>> {
    let mut list = zova_sys::zova_store_list {
        items: ptr::null_mut(),
        len: 0,
    };
    let request = zova_sys::zova_database_list_stores_request {
        db,
        out_list: &mut list,
    };
    // SAFETY: the request and list outlive the synchronous call.
    status(unsafe { zova_sys::zova_database_list_stores(&request) })?;
    let out = (|| {
        let items: &[zova_sys::zova_store_info] = if list.items.is_null() {
            &[]
        } else {
            // SAFETY: the call filled `len` entries at `items`.
            unsafe { std::slice::from_raw_parts(list.items, list.len) }
        };
        items
            .iter()
            .map(|item| {
                Ok(StoreEntry {
                    role: StoreRole::from_code(item.member)?,
                    name: string_from_parts(item.name, item.name_len)?,
                    slot: item.slot,
                    path: PathBuf::from(string_from_parts(item.path, item.path_len)?),
                })
            })
            .collect::<Result<Vec<_>>>()
    })();
    // SAFETY: list was filled by the call above and is freed once.
    unsafe { zova_sys::zova_store_list_free(&mut list) };
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn store_kinds_decode_and_an_unknown_one_is_an_error() {
        for role in [StoreRole::Object, StoreRole::Vector, StoreRole::Graph] {
            assert_eq!(StoreRole::from_code(role.code()), Ok(role));
        }
        for code in [0, 1, 77] {
            assert_eq!(
                StoreRole::from_code(code),
                Err(Error::unknown_code("store kind", code))
            );
        }
    }
}
