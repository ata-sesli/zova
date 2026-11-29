//! Bound stores: separate store files that hold a main database's objects,
//! vectors or graphs.

use crate::database::{empty_message, path_to_cstring, take_message};
use crate::error::{Error, Result};
use crate::extension::string_from_parts;
use crate::Database;
use std::path::{Path, PathBuf};
use std::ptr;

/// Role of a bound store.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum StoreRole {
    Object,
    Vector,
    Graph,
}

impl StoreRole {
    pub(crate) fn code(self) -> u32 {
        match self {
            Self::Object => zova_sys::ZOVA_PROGRESS_MEMBER_OBJECT_STORE,
            Self::Vector => zova_sys::ZOVA_PROGRESS_MEMBER_VECTOR_STORE,
            Self::Graph => zova_sys::ZOVA_PROGRESS_MEMBER_GRAPH_STORE,
        }
    }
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

impl Database {
    /// Bind the store file at `path` for `role`, or replace the store already
    /// bound for it. The path is recorded as given. A first bind fails with
    /// [`crate::Status::BoundStoreExists`] while this database still holds data
    /// of that role; [`Database::split_store`] moves it instead.
    ///
    /// Bind, split and unbind need a read-write handle
    /// ([`crate::Status::ReadOnly`]) outside a transaction
    /// ([`crate::Status::ObjectTransactionActive`]) on a set whose commit
    /// protocol is none ([`crate::Status::Misuse`]). Changing the object store
    /// also needs no live object writers or readers on the handle
    /// ([`crate::Status::Misuse`]).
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
}

pub(crate) fn bind_store_raw(
    db: *mut zova_sys::zova_database,
    status: impl FnOnce(i32) -> Result<()>,
    role: StoreRole,
    path: &Path,
) -> Result<()> {
    let path = path_to_cstring(path)?;
    let request = zova_sys::zova_database_bind_store_request {
        db,
        member: role.code(),
        path: path.as_ptr(),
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
    let path = path_to_cstring(path)?;
    let mut out = zova_sys::zova_split_store_result::default();
    let request = zova_sys::zova_database_split_store_request {
        db,
        member: role.code(),
        path: path.as_ptr(),
        out_result: &mut out,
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
    let request = zova_sys::zova_database_unbind_store_request {
        db,
        member: role.code(),
    };
    // SAFETY: the request outlives the synchronous call.
    status(unsafe { zova_sys::zova_database_unbind_store(&request) })
}

pub(crate) fn bound_store_raw(
    db: *mut zova_sys::zova_database,
    status: impl FnOnce(i32) -> Result<()>,
    role: StoreRole,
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
