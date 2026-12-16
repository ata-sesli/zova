use crate::database::cstring;
use crate::error::{Error, Result};
use crate::Database;
use std::os::raw::c_char;
use std::ptr;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VectorMetric {
    Cosine,
    L2,
    Dot,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VectorElementType {
    F32,
    F16,
    I8,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VectorCollectionOptions {
    pub dimensions: u32,
    pub metric: VectorMetric,
    pub element_type: VectorElementType,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Vector {
    pub id: String,
    pub values: VectorValuesOwned,
}

#[derive(Debug, Clone, PartialEq)]
pub enum VectorValuesOwned {
    F32(Vec<f32>),
    F16(Vec<u16>),
    I8(Vec<i8>),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VectorCollectionInfo {
    pub name: String,
    pub dimensions: u32,
    pub metric: VectorMetric,
    pub element_type: VectorElementType,
    pub vector_count: u64,
}

#[derive(Debug, Clone, Copy)]
pub struct VectorInput<'a> {
    pub id: &'a str,
    pub values: VectorValues<'a>,
}

#[derive(Debug, Clone, Copy)]
pub enum VectorValues<'a> {
    F32(&'a [f32]),
    F16(&'a [u16]),
    I8(&'a [i8]),
}

#[derive(Debug, Clone, PartialEq)]
pub struct VectorSearchResult {
    pub id: String,
    pub distance: f64,
}

/// Query strategy for [`Database::search_vectors_multi_i8`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VectorMultiI8SearchMode {
    /// Score every candidate against every query row.
    GlobalMinCosine,
    /// Shortlist with one query row, then score the shortlist with all rows.
    CbmPrefilterMinCosine,
}

/// How per-query cosine distances combine into one score per vector.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VectorMultiI8Aggregation {
    MinCosine,
}

/// Raw-i8 cosine search with `query_count` contiguous query rows of
/// `dimensions` values each. Empty `candidate_ids` searches the collection.
#[derive(Debug, Clone, Copy)]
pub struct VectorMultiI8SearchOptions<'a> {
    pub collection_name: &'a str,
    pub query_values: &'a [i8],
    pub query_count: usize,
    pub dimensions: usize,
    pub candidate_ids: &'a [&'a str],
    pub mode: VectorMultiI8SearchMode,
    pub aggregation: VectorMultiI8Aggregation,
    pub prefilter_query_index: usize,
    pub prefilter_limit: usize,
    pub limit: usize,
}

impl Database {
    pub fn search_vectors_multi_i8(
        &mut self,
        options: VectorMultiI8SearchOptions<'_>,
    ) -> Result<Vec<VectorSearchResult>> {
        let db = self.raw_ptr();
        search_vectors_multi_i8_raw(db, |status| self.status(status), options)
    }

    pub fn create_vector_collection(
        &mut self,
        name: &str,
        options: VectorCollectionOptions,
    ) -> Result<()> {
        let name = cstring(name, "vector collection name")?;
        let request = zova_sys::zova_vector_collection_create_request {
            db: self.raw_ptr(),
            name: name.as_ptr(),
            options: zova_sys::zova_vector_collection_options {
                dimensions: options.dimensions,
                metric: options.metric.to_c(),
                element_type: options.element_type.to_c(),
            },
        };
        self.status(unsafe { zova_sys::zova_vector_collection_create(&request) })
    }

    pub fn has_vector_collection(&mut self, name: &str) -> Result<bool> {
        let name = cstring(name, "vector collection name")?;
        let mut exists = 0;
        let request = zova_sys::zova_vector_collection_exists_request {
            db: self.raw_ptr(),
            name: name.as_ptr(),
            out_exists: &mut exists,
        };
        self.status(unsafe { zova_sys::zova_vector_collection_exists(&request) })?;
        Ok(exists != 0)
    }

    pub fn vector_collection_info(&mut self, name: &str) -> Result<VectorCollectionInfo> {
        let name = cstring(name, "vector collection name")?;
        let mut info = empty_collection_info();
        let request = zova_sys::zova_vector_collection_info_get_request {
            db: self.raw_ptr(),
            name: name.as_ptr(),
            out_info: &mut info,
        };
        self.status(unsafe { zova_sys::zova_vector_collection_info_get(&request) })?;
        take_collection_info(&mut info)
    }

    pub fn list_vector_collections(&mut self) -> Result<Vec<VectorCollectionInfo>> {
        let mut list = zova_sys::zova_vector_collection_list {
            items: ptr::null_mut(),
            len: 0,
        };
        let request = zova_sys::zova_vector_collections_list_request {
            db: self.raw_ptr(),
            out_list: &mut list,
        };
        self.status(unsafe { zova_sys::zova_vector_collections_list(&request) })?;
        take_collection_list(&mut list)
    }

    pub fn delete_vector_collection(&mut self, name: &str) -> Result<()> {
        let name = cstring(name, "vector collection name")?;
        let request = zova_sys::zova_vector_collection_delete_request {
            db: self.raw_ptr(),
            name: name.as_ptr(),
        };
        self.status(unsafe { zova_sys::zova_vector_collection_delete(&request) })
    }

    pub fn put_vector(
        &mut self,
        collection_name: &str,
        vector_id: &str,
        values: VectorValues<'_>,
    ) -> Result<()> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let vector_id = cstring(vector_id, "vector id")?;
        let request = zova_sys::zova_vector_put_request {
            db: self.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            vector_id: vector_id.as_ptr(),
            values: values.to_c(),
        };
        self.status(unsafe { zova_sys::zova_vector_put(&request) })
    }

    pub fn put_vectors(
        &mut self,
        collection_name: &str,
        vectors: &[VectorInput<'_>],
    ) -> Result<()> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let (ids, inputs) = vector_inputs(vectors)?;
        let request = zova_sys::zova_vector_put_many_request {
            db: self.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            vectors: if inputs.is_empty() {
                ptr::null()
            } else {
                inputs.as_ptr()
            },
            vectors_len: inputs.len(),
        };
        let result = self.status(unsafe { zova_sys::zova_vector_put_many(&request) });
        drop(ids);
        result
    }

    pub fn get_vector(&mut self, collection_name: &str, vector_id: &str) -> Result<Vector> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let vector_id = cstring(vector_id, "vector id")?;
        let mut vector = empty_vector();
        let request = zova_sys::zova_vector_get_request {
            db: self.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            vector_id: vector_id.as_ptr(),
            out_vector: &mut vector,
        };
        self.status(unsafe { zova_sys::zova_vector_get(&request) })?;
        take_vector(&mut vector)
    }

    pub fn has_vector(&mut self, collection_name: &str, vector_id: &str) -> Result<bool> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let vector_id = cstring(vector_id, "vector id")?;
        let mut exists = 0;
        let request = zova_sys::zova_vector_exists_request {
            db: self.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            vector_id: vector_id.as_ptr(),
            out_exists: &mut exists,
        };
        self.status(unsafe { zova_sys::zova_vector_exists(&request) })?;
        Ok(exists != 0)
    }

    pub fn delete_vector(&mut self, collection_name: &str, vector_id: &str) -> Result<()> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let vector_id = cstring(vector_id, "vector id")?;
        let request = zova_sys::zova_vector_delete_request {
            db: self.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            vector_id: vector_id.as_ptr(),
        };
        self.status(unsafe { zova_sys::zova_vector_delete(&request) })
    }

    pub fn delete_vectors(&mut self, collection_name: &str, vector_ids: &[&str]) -> Result<()> {
        let db = self.raw_ptr();
        delete_vectors_raw(
            db,
            |status| self.status(status),
            collection_name,
            vector_ids,
        )
    }

    pub fn search_vectors(
        &mut self,
        collection_name: &str,
        query: VectorValues<'_>,
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let mut results = empty_search_results();
        let request = zova_sys::zova_vector_search_request {
            db: self.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            query: query.to_c(),
            limit,
            out_results: &mut results,
        };
        self.status(unsafe { zova_sys::zova_vector_search(&request) })?;
        take_search_results(&mut results)
    }

    pub fn search_vectors_in(
        &mut self,
        collection_name: &str,
        query: VectorValues<'_>,
        candidate_ids: &[&str],
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let (candidates, candidate_ptrs) = candidate_ptrs(candidate_ids)?;
        let mut results = empty_search_results();
        let request = zova_sys::zova_vector_search_in_request {
            db: self.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            query: query.to_c(),
            candidate_ids: if candidate_ptrs.is_empty() {
                ptr::null()
            } else {
                candidate_ptrs.as_ptr()
            },
            candidate_count: candidate_ptrs.len(),
            limit,
            out_results: &mut results,
        };
        let status = self.status(unsafe { zova_sys::zova_vector_search_in(&request) });
        drop(candidates);
        status?;
        take_search_results(&mut results)
    }

    pub fn search_vectors_within(
        &mut self,
        collection_name: &str,
        query: VectorValues<'_>,
        max_distance: f64,
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let mut results = empty_search_results();
        let request = zova_sys::zova_vector_search_within_request {
            db: self.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            query: query.to_c(),
            max_distance,
            limit,
            out_results: &mut results,
        };
        self.status(unsafe { zova_sys::zova_vector_search_within(&request) })?;
        take_search_results(&mut results)
    }

    pub fn search_vectors_in_within(
        &mut self,
        collection_name: &str,
        query: VectorValues<'_>,
        candidate_ids: &[&str],
        max_distance: f64,
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let (candidates, candidate_ptrs) = candidate_ptrs(candidate_ids)?;
        let mut results = empty_search_results();
        let request = zova_sys::zova_vector_search_in_within_request {
            db: self.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            query: query.to_c(),
            candidate_ids: if candidate_ptrs.is_empty() {
                ptr::null()
            } else {
                candidate_ptrs.as_ptr()
            },
            candidate_count: candidate_ptrs.len(),
            max_distance,
            limit,
            out_results: &mut results,
        };
        let status = self.status(unsafe { zova_sys::zova_vector_search_in_within(&request) });
        drop(candidates);
        status?;
        take_search_results(&mut results)
    }

    pub fn search_vectors_by_id(
        &mut self,
        collection_name: &str,
        source_vector_id: &str,
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let source_vector_id = cstring(source_vector_id, "source vector id")?;
        let mut results = empty_search_results();
        let request = zova_sys::zova_vector_search_by_id_request {
            db: self.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            source_vector_id: source_vector_id.as_ptr(),
            limit,
            out_results: &mut results,
        };
        self.status(unsafe { zova_sys::zova_vector_search_by_id(&request) })?;
        take_search_results(&mut results)
    }

    pub fn search_vectors_by_id_in(
        &mut self,
        collection_name: &str,
        source_vector_id: &str,
        candidate_ids: &[&str],
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let source_vector_id = cstring(source_vector_id, "source vector id")?;
        let (candidates, candidate_ptrs) = candidate_ptrs(candidate_ids)?;
        let mut results = empty_search_results();
        let request = zova_sys::zova_vector_search_by_id_in_request {
            db: self.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            source_vector_id: source_vector_id.as_ptr(),
            candidate_ids: if candidate_ptrs.is_empty() {
                ptr::null()
            } else {
                candidate_ptrs.as_ptr()
            },
            candidate_count: candidate_ptrs.len(),
            limit,
            out_results: &mut results,
        };
        let status = self.status(unsafe { zova_sys::zova_vector_search_by_id_in(&request) });
        drop(candidates);
        status?;
        take_search_results(&mut results)
    }

    pub fn search_vectors_by_id_within(
        &mut self,
        collection_name: &str,
        source_vector_id: &str,
        max_distance: f64,
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let source_vector_id = cstring(source_vector_id, "source vector id")?;
        let mut results = empty_search_results();
        let request = zova_sys::zova_vector_search_by_id_within_request {
            db: self.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            source_vector_id: source_vector_id.as_ptr(),
            max_distance,
            limit,
            out_results: &mut results,
        };
        self.status(unsafe { zova_sys::zova_vector_search_by_id_within(&request) })?;
        take_search_results(&mut results)
    }

    pub fn search_vectors_by_id_in_within(
        &mut self,
        collection_name: &str,
        source_vector_id: &str,
        candidate_ids: &[&str],
        max_distance: f64,
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        let collection_name = cstring(collection_name, "vector collection name")?;
        let source_vector_id = cstring(source_vector_id, "source vector id")?;
        let (candidates, candidate_ptrs) = candidate_ptrs(candidate_ids)?;
        let mut results = empty_search_results();
        let request = zova_sys::zova_vector_search_by_id_in_within_request {
            db: self.raw_ptr(),
            collection_name: collection_name.as_ptr(),
            source_vector_id: source_vector_id.as_ptr(),
            candidate_ids: if candidate_ptrs.is_empty() {
                ptr::null()
            } else {
                candidate_ptrs.as_ptr()
            },
            candidate_count: candidate_ptrs.len(),
            max_distance,
            limit,
            out_results: &mut results,
        };
        let status = self.status(unsafe { zova_sys::zova_vector_search_by_id_in_within(&request) });
        drop(candidates);
        status?;
        take_search_results(&mut results)
    }
}

impl VectorMetric {
    pub(crate) fn to_c(self) -> i32 {
        match self {
            Self::Cosine => zova_sys::ZOVA_VECTOR_METRIC_COSINE,
            Self::L2 => zova_sys::ZOVA_VECTOR_METRIC_L2,
            Self::Dot => zova_sys::ZOVA_VECTOR_METRIC_DOT,
        }
    }

    pub(crate) fn from_c(metric: i32) -> Result<Self> {
        match metric {
            zova_sys::ZOVA_VECTOR_METRIC_COSINE => Ok(Self::Cosine),
            zova_sys::ZOVA_VECTOR_METRIC_L2 => Ok(Self::L2),
            zova_sys::ZOVA_VECTOR_METRIC_DOT => Ok(Self::Dot),
            _ => Err(Error::unknown_code("vector metric", metric)),
        }
    }
}

impl VectorElementType {
    pub(crate) fn to_c(self) -> i32 {
        match self {
            Self::F32 => zova_sys::ZOVA_VECTOR_ELEMENT_TYPE_F32,
            Self::F16 => zova_sys::ZOVA_VECTOR_ELEMENT_TYPE_F16,
            Self::I8 => zova_sys::ZOVA_VECTOR_ELEMENT_TYPE_I8,
        }
    }

    pub(crate) fn from_c(element_type: i32) -> Result<Self> {
        match element_type {
            zova_sys::ZOVA_VECTOR_ELEMENT_TYPE_F32 => Ok(Self::F32),
            zova_sys::ZOVA_VECTOR_ELEMENT_TYPE_F16 => Ok(Self::F16),
            zova_sys::ZOVA_VECTOR_ELEMENT_TYPE_I8 => Ok(Self::I8),
            _ => Err(Error::unknown_code("vector element type", element_type)),
        }
    }
}

impl VectorValues<'_> {
    pub(crate) fn to_c(self) -> zova_sys::zova_vector_values {
        match self {
            VectorValues::F32(values) => zova_sys::zova_vector_values {
                element_type: VectorElementType::F32.to_c(),
                f32_values: values_ptr(values),
                f16_values: ptr::null(),
                i8_values: ptr::null(),
                values_len: values.len(),
            },
            VectorValues::F16(values) => zova_sys::zova_vector_values {
                element_type: VectorElementType::F16.to_c(),
                f32_values: ptr::null(),
                f16_values: u16_values_ptr(values),
                i8_values: ptr::null(),
                values_len: values.len(),
            },
            VectorValues::I8(values) => zova_sys::zova_vector_values {
                element_type: VectorElementType::I8.to_c(),
                f32_values: ptr::null(),
                f16_values: ptr::null(),
                i8_values: i8_values_ptr(values),
                values_len: values.len(),
            },
        }
    }
}

pub(crate) fn values_ptr(values: &[f32]) -> *const f32 {
    if values.is_empty() {
        ptr::null()
    } else {
        values.as_ptr()
    }
}

pub(crate) fn u16_values_ptr(values: &[u16]) -> *const u16 {
    if values.is_empty() {
        ptr::null()
    } else {
        values.as_ptr()
    }
}

pub(crate) fn i8_values_ptr(values: &[i8]) -> *const i8 {
    if values.is_empty() {
        ptr::null()
    } else {
        values.as_ptr()
    }
}

pub(crate) fn search_vectors_multi_i8_raw(
    db: *mut zova_sys::zova_database,
    status: impl FnOnce(i32) -> Result<()>,
    options: VectorMultiI8SearchOptions<'_>,
) -> Result<Vec<VectorSearchResult>> {
    let collection_name = cstring(options.collection_name, "vector collection name")?;
    let (_candidates, candidate_ptrs) = candidate_ptrs(options.candidate_ids)?;
    let mut results = empty_search_results();
    let request = zova_sys::zova_vector_search_multi_i8_request {
        db,
        collection_name: collection_name.as_ptr(),
        query_values: if options.query_values.is_empty() {
            ptr::null()
        } else {
            options.query_values.as_ptr()
        },
        query_values_len: options.query_values.len(),
        query_count: options.query_count,
        dimensions: options.dimensions,
        candidate_ids: if candidate_ptrs.is_empty() {
            ptr::null()
        } else {
            candidate_ptrs.as_ptr()
        },
        candidate_count: candidate_ptrs.len(),
        mode: match options.mode {
            VectorMultiI8SearchMode::GlobalMinCosine => {
                zova_sys::ZOVA_VECTOR_MULTI_I8_SEARCH_GLOBAL_MIN_COSINE
            }
            VectorMultiI8SearchMode::CbmPrefilterMinCosine => {
                zova_sys::ZOVA_VECTOR_MULTI_I8_SEARCH_CBM_PREFILTER_MIN_COSINE
            }
        },
        aggregation: match options.aggregation {
            VectorMultiI8Aggregation::MinCosine => {
                zova_sys::ZOVA_VECTOR_MULTI_I8_AGGREGATION_MIN_COSINE
            }
        },
        prefilter_query_index: options.prefilter_query_index,
        prefilter_limit: options.prefilter_limit,
        limit: options.limit,
        out_results: &mut results,
    };
    status(unsafe { zova_sys::zova_vector_search_multi_i8(&request) })?;
    take_search_results(&mut results)
}

pub(crate) fn candidate_ptrs(
    candidate_ids: &[&str],
) -> Result<(Vec<std::ffi::CString>, Vec<*const c_char>)> {
    let candidates = candidate_ids
        .iter()
        .map(|id| cstring(id, "vector id"))
        .collect::<Result<Vec<_>>>()?;
    let pointers = candidates.iter().map(|id| id.as_ptr()).collect();
    Ok((candidates, pointers))
}

pub(crate) fn delete_vectors_raw(
    db: *mut zova_sys::zova_database,
    status: impl FnOnce(i32) -> Result<()>,
    collection_name: &str,
    vector_ids: &[&str],
) -> Result<()> {
    let collection_name = cstring(collection_name, "vector collection name")?;
    let (vector_ids, vector_id_ptrs) = candidate_ptrs(vector_ids)?;
    let request = zova_sys::zova_vector_delete_many_request {
        db,
        collection_name: collection_name.as_ptr(),
        vector_ids: if vector_id_ptrs.is_empty() {
            ptr::null()
        } else {
            vector_id_ptrs.as_ptr()
        },
        vector_count: vector_id_ptrs.len(),
    };
    let result = status(unsafe { zova_sys::zova_vector_delete_many(&request) });
    drop(vector_ids);
    result
}

pub(crate) fn vector_inputs(
    vectors: &[VectorInput<'_>],
) -> Result<(Vec<std::ffi::CString>, Vec<zova_sys::zova_vector_input>)> {
    let ids = vectors
        .iter()
        .map(|vector| cstring(vector.id, "vector id"))
        .collect::<Result<Vec<_>>>()?;
    let inputs = vectors
        .iter()
        .zip(ids.iter())
        .map(|(vector, id)| zova_sys::zova_vector_input {
            id: id.as_ptr(),
            values: vector.values.to_c(),
        })
        .collect();
    Ok((ids, inputs))
}

pub(crate) fn empty_vector() -> zova_sys::zova_vector {
    zova_sys::zova_vector {
        id: ptr::null_mut(),
        id_len: 0,
        element_type: zova_sys::ZOVA_VECTOR_ELEMENT_TYPE_F32,
        f32_values: ptr::null_mut(),
        f16_values: ptr::null_mut(),
        i8_values: ptr::null_mut(),
        values_len: 0,
    }
}

pub(crate) fn empty_search_results() -> zova_sys::zova_vector_search_results {
    zova_sys::zova_vector_search_results {
        items: ptr::null_mut(),
        len: 0,
    }
}

pub(crate) fn empty_collection_info() -> zova_sys::zova_vector_collection_info {
    zova_sys::zova_vector_collection_info {
        name: ptr::null_mut(),
        name_len: 0,
        dimensions: 0,
        metric: 0,
        element_type: zova_sys::ZOVA_VECTOR_ELEMENT_TYPE_F32,
        vector_count: 0,
    }
}

fn string_from_parts(data: *const c_char, len: usize) -> Result<String> {
    if data.is_null() {
        return Ok(String::new());
    }
    let bytes = unsafe { std::slice::from_raw_parts(data.cast::<u8>(), len) };
    String::from_utf8(bytes.to_vec()).map_err(|_| Error::InvalidUtf8Text)
}

pub(crate) fn take_vector(vector: &mut zova_sys::zova_vector) -> Result<Vector> {
    let id = string_from_parts(vector.id, vector.id_len);
    let values =
        VectorElementType::from_c(vector.element_type).map(|element_type| match element_type {
            VectorElementType::F32 => {
                let values = if vector.f32_values.is_null() || vector.values_len == 0 {
                    Vec::new()
                } else {
                    unsafe { std::slice::from_raw_parts(vector.f32_values, vector.values_len) }
                        .to_vec()
                };
                VectorValuesOwned::F32(values)
            }
            VectorElementType::F16 => {
                let values = if vector.f16_values.is_null() || vector.values_len == 0 {
                    Vec::new()
                } else {
                    unsafe { std::slice::from_raw_parts(vector.f16_values, vector.values_len) }
                        .to_vec()
                };
                VectorValuesOwned::F16(values)
            }
            VectorElementType::I8 => {
                let values = if vector.i8_values.is_null() || vector.values_len == 0 {
                    Vec::new()
                } else {
                    unsafe { std::slice::from_raw_parts(vector.i8_values, vector.values_len) }
                        .to_vec()
                };
                VectorValuesOwned::I8(values)
            }
        });
    unsafe {
        zova_sys::zova_vector_free(vector);
    }
    Ok(Vector {
        id: id?,
        values: values?,
    })
}

pub(crate) fn take_search_results(
    results: &mut zova_sys::zova_vector_search_results,
) -> Result<Vec<VectorSearchResult>> {
    let items = if results.items.is_null() || results.len == 0 {
        Ok(Vec::new())
    } else {
        unsafe { std::slice::from_raw_parts(results.items, results.len) }
            .iter()
            .map(|item| {
                Ok(VectorSearchResult {
                    id: string_from_parts(item.id, item.id_len)?,
                    distance: item.distance,
                })
            })
            .collect()
    };
    unsafe {
        zova_sys::zova_vector_search_results_free(results);
    }
    items
}

fn collection_info(info: &zova_sys::zova_vector_collection_info) -> Result<VectorCollectionInfo> {
    Ok(VectorCollectionInfo {
        name: string_from_parts(info.name, info.name_len)?,
        dimensions: info.dimensions,
        metric: VectorMetric::from_c(info.metric)?,
        element_type: VectorElementType::from_c(info.element_type)?,
        vector_count: info.vector_count,
    })
}

pub(crate) fn take_collection_info(
    info: &mut zova_sys::zova_vector_collection_info,
) -> Result<VectorCollectionInfo> {
    let out = collection_info(info);
    unsafe {
        zova_sys::zova_vector_collection_info_free(info);
    }
    out
}

pub(crate) fn take_collection_list(
    list: &mut zova_sys::zova_vector_collection_list,
) -> Result<Vec<VectorCollectionInfo>> {
    let items = if list.items.is_null() || list.len == 0 {
        Ok(Vec::new())
    } else {
        unsafe { std::slice::from_raw_parts(list.items, list.len) }
            .iter()
            .map(collection_info)
            .collect()
    };
    unsafe {
        zova_sys::zova_vector_collection_list_free(list);
    }
    items
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn vector_codes_decode_and_unknown_ones_are_errors() {
        for (code, metric) in [
            (0, VectorMetric::Cosine),
            (1, VectorMetric::L2),
            (2, VectorMetric::Dot),
        ] {
            assert_eq!(VectorMetric::from_c(code), Ok(metric));
        }
        assert_eq!(
            VectorMetric::from_c(77),
            Err(Error::unknown_code("vector metric", 77))
        );
        for (code, element_type) in [
            (0, VectorElementType::F32),
            (1, VectorElementType::F16),
            (2, VectorElementType::I8),
        ] {
            assert_eq!(VectorElementType::from_c(code), Ok(element_type));
        }
        assert_eq!(
            VectorElementType::from_c(77),
            Err(Error::unknown_code("vector element type", 77))
        );
    }

    /// An entry with an unknown code fails its list: the list never gets
    /// shorter.
    #[test]
    fn a_collection_with_an_unknown_code_fails_the_list() {
        let mut items = [0, 77].map(|metric| zova_sys::zova_vector_collection_info {
            name: std::ptr::null_mut(),
            name_len: 0,
            dimensions: 3,
            metric,
            element_type: 0,
            vector_count: 0,
        });
        let infos: Result<Vec<_>> = items.iter().map(collection_info).collect();
        assert_eq!(infos, Err(Error::unknown_code("vector metric", 77)));
        items[1].metric = 2;
        let infos: Result<Vec<_>> = items.iter().map(collection_info).collect();
        assert_eq!(infos.unwrap().len(), 2);
    }
}
