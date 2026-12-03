//! Store views: one bound store's calls, by kind.
//!
//! [`Database::store_view`] gives a [`StoreView`] of one bound store. Its
//! [`objects`](StoreView::objects), [`vectors`](StoreView::vectors) or
//! [`graphs`](StoreView::graphs) gives a typed view with only that kind's
//! calls; asking for another kind fails with [`Status::Misuse`]. Each call
//! does what the [`Database`] call of the same name does, on the view's store.

use crate::bound_store::StoreKind;
use crate::error::{Error, Result, Status};
use crate::{
    Database, GraphDegreeOptions, GraphEdge, GraphEdgeInput, GraphEdgePayloadReplacement,
    GraphFreshEdgeInput, GraphFreshEdgePayloadInput, GraphFreshKeys, GraphFreshNodeInput,
    GraphInfo, GraphKeyedDegreeOptions, GraphKeyedEdge, GraphKeyedNeighbor, GraphKeyedNode,
    GraphNeighbor, GraphNeighborsOptions, GraphNode, GraphNodeInput, GraphScanOptions,
    GraphScanPage, GraphWalkDirectionOptions, GraphWalkItem, GraphWalkOptions, GraphWalkProfile,
    ObjectChunkId, ObjectCompression, ObjectId, ObjectManifest, ObjectManifestChunk,
    ObjectPutOptions, ObjectReader, ObjectSeekableReader, ObjectWriter, OwnedObjectReader,
    OwnedObjectSeekableReader, OwnedObjectWriter, Vector, VectorCollectionInfo,
    VectorCollectionOptions, VectorInput, VectorMultiI8SearchOptions, VectorSearchResult,
    VectorValues,
};
use std::marker::PhantomData;

/// One bound store of a database, from [`Database::store_view`]. It borrows
/// the database and shares its connection. [`objects`](Self::objects),
/// [`vectors`](Self::vectors) or [`graphs`](Self::graphs), whichever matches
/// the store's kind, gives that kind's calls; the others fail with
/// [`Status::Misuse`]. The transaction calls act on the database, so one
/// transaction can span main and several stores. Calls fail with
/// [`Status::BoundStoreNotFound`] once the store is unbound.
pub struct StoreView<'db> {
    db: Database,
    kind: StoreKind,
    _database: PhantomData<&'db Database>,
}

impl<'db> StoreView<'db> {
    pub(crate) fn new(db: Database, kind: StoreKind) -> Self {
        Self {
            db,
            kind,
            _database: PhantomData,
        }
    }

    /// The store's kind.
    pub fn kind(&self) -> StoreKind {
        self.kind
    }

    /// The object calls of an object store.
    pub fn objects(&mut self) -> Result<ObjectStoreView<'_>> {
        self.expect(StoreKind::Object)?;
        Ok(ObjectStoreView { db: &mut self.db })
    }

    /// The vector calls of a vector store.
    pub fn vectors(&mut self) -> Result<VectorStoreView<'_>> {
        self.expect(StoreKind::Vector)?;
        Ok(VectorStoreView { db: &mut self.db })
    }

    /// The graph calls of a graph store.
    pub fn graphs(&mut self) -> Result<GraphStoreView<'_>> {
        self.expect(StoreKind::Graph)?;
        Ok(GraphStoreView { db: &mut self.db })
    }

    /// [`Database::begin`] on the database.
    pub fn begin(&mut self) -> Result<()> {
        self.db.begin()
    }

    /// [`Database::begin_immediate`] on the database.
    pub fn begin_immediate(&mut self) -> Result<()> {
        self.db.begin_immediate()
    }

    /// [`Database::commit`] on the database.
    pub fn commit(&mut self) -> Result<()> {
        self.db.commit()
    }

    /// [`Database::rollback`] on the database.
    pub fn rollback(&mut self) -> Result<()> {
        self.db.rollback()
    }

    /// The view as an owned [`Database`] handle that keeps the database open,
    /// for language wrappers that cannot hold a borrow. Calls of another kind
    /// on it fail with [`Status::Misuse`].
    #[doc(hidden)]
    pub fn into_database(self) -> Database {
        self.db
    }

    fn expect(&self, kind: StoreKind) -> Result<()> {
        if self.kind == kind {
            return Ok(());
        }
        Err(Error::from_status(
            Status::Misuse.raw(),
            Some(format!("the view is of a {} store", kind_name(self.kind))),
        ))
    }
}

fn kind_name(kind: StoreKind) -> &'static str {
    match kind {
        StoreKind::Object => "object",
        StoreKind::Vector => "vector",
        StoreKind::Graph => "graph",
    }
}

impl std::fmt::Debug for StoreView<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("StoreView")
            .field("kind", &self.kind)
            .finish_non_exhaustive()
    }
}

/// The object calls of an object store, from [`StoreView::objects`].
pub struct ObjectStoreView<'v> {
    db: &'v mut Database,
}

impl std::fmt::Debug for ObjectStoreView<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ObjectStoreView").finish_non_exhaustive()
    }
}

/// The vector calls of a vector store, from [`StoreView::vectors`].
pub struct VectorStoreView<'v> {
    db: &'v mut Database,
}

impl std::fmt::Debug for VectorStoreView<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("VectorStoreView").finish_non_exhaustive()
    }
}

/// The graph calls of a graph store, from [`StoreView::graphs`].
pub struct GraphStoreView<'v> {
    db: &'v mut Database,
}

impl std::fmt::Debug for GraphStoreView<'_> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("GraphStoreView").finish_non_exhaustive()
    }
}

impl ObjectStoreView<'_> {
    /// [`Database::set_object_compression`] on this store.
    pub fn set_object_compression(&mut self, compression: ObjectCompression) -> Result<()> {
        self.db.set_object_compression(compression)
    }

    /// [`Database::put_object`] on this store.
    pub fn put_object(&mut self, bytes: &[u8]) -> Result<ObjectId> {
        self.db.put_object(bytes)
    }

    /// [`Database::put_object_with_options`] on this store.
    pub fn put_object_with_options(
        &mut self,
        bytes: &[u8],
        options: ObjectPutOptions,
    ) -> Result<ObjectId> {
        self.db.put_object_with_options(bytes, options)
    }

    /// [`Database::get_object`] on this store.
    pub fn get_object(&mut self, id: ObjectId) -> Result<Vec<u8>> {
        self.db.get_object(id)
    }

    /// [`Database::read_object_range`] on this store.
    pub fn read_object_range(
        &mut self,
        id: ObjectId,
        offset: u64,
        buffer: &mut [u8],
    ) -> Result<usize> {
        self.db.read_object_range(id, offset, buffer)
    }

    /// [`Database::has_object`] on this store.
    pub fn has_object(&mut self, id: ObjectId) -> Result<bool> {
        self.db.has_object(id)
    }

    /// [`Database::object_size`] on this store.
    pub fn object_size(&mut self, id: ObjectId) -> Result<u64> {
        self.db.object_size(id)
    }

    /// [`Database::object_chunk_count`] on this store.
    pub fn object_chunk_count(&mut self, id: ObjectId) -> Result<u64> {
        self.db.object_chunk_count(id)
    }

    /// [`Database::delete_object`] on this store.
    pub fn delete_object(&mut self, id: ObjectId) -> Result<()> {
        self.db.delete_object(id)
    }

    /// [`Database::object_manifest`] on this store.
    pub fn object_manifest(&mut self, id: ObjectId) -> Result<ObjectManifest> {
        self.db.object_manifest(id)
    }

    /// [`Database::get_object_chunk`] on this store.
    pub fn get_object_chunk(&mut self, hash: ObjectChunkId) -> Result<Vec<u8>> {
        self.db.get_object_chunk(hash)
    }

    /// [`Database::has_object_chunk`] on this store.
    pub fn has_object_chunk(&mut self, hash: ObjectChunkId) -> Result<bool> {
        self.db.has_object_chunk(hash)
    }

    /// [`Database::put_object_chunk`] on this store.
    pub fn put_object_chunk(&mut self, expected_hash: ObjectChunkId, bytes: &[u8]) -> Result<()> {
        self.db.put_object_chunk(expected_hash, bytes)
    }

    /// [`Database::put_object_chunk_with_options`] on this store.
    pub fn put_object_chunk_with_options(
        &mut self,
        expected_hash: ObjectChunkId,
        bytes: &[u8],
        options: ObjectPutOptions,
    ) -> Result<()> {
        self.db
            .put_object_chunk_with_options(expected_hash, bytes, options)
    }

    /// [`Database::delete_object_chunk`] on this store.
    pub fn delete_object_chunk(&mut self, hash: ObjectChunkId) -> Result<bool> {
        self.db.delete_object_chunk(hash)
    }

    /// [`Database::assemble_object_from_chunks`] on this store.
    pub fn assemble_object_from_chunks(
        &mut self,
        id: ObjectId,
        size_bytes: u64,
        chunks: &[ObjectManifestChunk],
    ) -> Result<()> {
        self.db.assemble_object_from_chunks(id, size_bytes, chunks)
    }

    /// [`Database::assemble_object_from_chunks_with_options`] on this store.
    pub fn assemble_object_from_chunks_with_options(
        &mut self,
        id: ObjectId,
        size_bytes: u64,
        chunks: &[ObjectManifestChunk],
        options: ObjectPutOptions,
    ) -> Result<()> {
        self.db
            .assemble_object_from_chunks_with_options(id, size_bytes, chunks, options)
    }

    /// [`Database::object_writer`] on this store.
    pub fn object_writer(&mut self) -> Result<ObjectWriter<'_>> {
        self.db.object_writer()
    }

    /// [`Database::object_writer_with_options`] on this store.
    pub fn object_writer_with_options(
        &mut self,
        options: ObjectPutOptions,
    ) -> Result<ObjectWriter<'_>> {
        self.db.object_writer_with_options(options)
    }

    /// [`Database::object_writer_owned`] on this store.
    pub fn object_writer_owned(&mut self) -> Result<OwnedObjectWriter> {
        self.db.object_writer_owned()
    }

    /// [`Database::object_writer_owned_with_options`] on this store.
    pub fn object_writer_owned_with_options(
        &mut self,
        options: ObjectPutOptions,
    ) -> Result<OwnedObjectWriter> {
        self.db.object_writer_owned_with_options(options)
    }

    /// [`Database::object_reader`] on this store.
    pub fn object_reader(&mut self, id: ObjectId) -> Result<ObjectReader<'_>> {
        self.db.object_reader(id)
    }

    /// [`Database::object_seekable_reader`] on this store.
    pub fn object_seekable_reader(&mut self, id: ObjectId) -> Result<ObjectSeekableReader<'_>> {
        self.db.object_seekable_reader(id)
    }

    /// [`Database::object_seekable_reader_owned`] on this store.
    pub fn object_seekable_reader_owned(
        &mut self,
        id: ObjectId,
    ) -> Result<OwnedObjectSeekableReader> {
        self.db.object_seekable_reader_owned(id)
    }

    /// [`Database::object_reader_owned`] on this store.
    pub fn object_reader_owned(&mut self, id: ObjectId) -> Result<OwnedObjectReader> {
        self.db.object_reader_owned(id)
    }
}

impl VectorStoreView<'_> {
    /// [`Database::search_vectors_multi_i8`] on this store.
    pub fn search_vectors_multi_i8(
        &mut self,
        options: VectorMultiI8SearchOptions<'_>,
    ) -> Result<Vec<VectorSearchResult>> {
        self.db.search_vectors_multi_i8(options)
    }

    /// [`Database::create_vector_collection`] on this store.
    pub fn create_vector_collection(
        &mut self,
        name: &str,
        options: VectorCollectionOptions,
    ) -> Result<()> {
        self.db.create_vector_collection(name, options)
    }

    /// [`Database::has_vector_collection`] on this store.
    pub fn has_vector_collection(&mut self, name: &str) -> Result<bool> {
        self.db.has_vector_collection(name)
    }

    /// [`Database::vector_collection_info`] on this store.
    pub fn vector_collection_info(&mut self, name: &str) -> Result<VectorCollectionInfo> {
        self.db.vector_collection_info(name)
    }

    /// [`Database::list_vector_collections`] on this store.
    pub fn list_vector_collections(&mut self) -> Result<Vec<VectorCollectionInfo>> {
        self.db.list_vector_collections()
    }

    /// [`Database::delete_vector_collection`] on this store.
    pub fn delete_vector_collection(&mut self, name: &str) -> Result<()> {
        self.db.delete_vector_collection(name)
    }

    /// [`Database::put_vector`] on this store.
    pub fn put_vector(
        &mut self,
        collection_name: &str,
        vector_id: &str,
        values: VectorValues<'_>,
    ) -> Result<()> {
        self.db.put_vector(collection_name, vector_id, values)
    }

    /// [`Database::put_vectors`] on this store.
    pub fn put_vectors(
        &mut self,
        collection_name: &str,
        vectors: &[VectorInput<'_>],
    ) -> Result<()> {
        self.db.put_vectors(collection_name, vectors)
    }

    /// [`Database::get_vector`] on this store.
    pub fn get_vector(&mut self, collection_name: &str, vector_id: &str) -> Result<Vector> {
        self.db.get_vector(collection_name, vector_id)
    }

    /// [`Database::has_vector`] on this store.
    pub fn has_vector(&mut self, collection_name: &str, vector_id: &str) -> Result<bool> {
        self.db.has_vector(collection_name, vector_id)
    }

    /// [`Database::delete_vector`] on this store.
    pub fn delete_vector(&mut self, collection_name: &str, vector_id: &str) -> Result<()> {
        self.db.delete_vector(collection_name, vector_id)
    }

    /// [`Database::delete_vectors`] on this store.
    pub fn delete_vectors(&mut self, collection_name: &str, vector_ids: &[&str]) -> Result<()> {
        self.db.delete_vectors(collection_name, vector_ids)
    }

    /// [`Database::search_vectors`] on this store.
    pub fn search_vectors(
        &mut self,
        collection_name: &str,
        query: VectorValues<'_>,
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        self.db.search_vectors(collection_name, query, limit)
    }

    /// [`Database::search_vectors_in`] on this store.
    pub fn search_vectors_in(
        &mut self,
        collection_name: &str,
        query: VectorValues<'_>,
        candidate_ids: &[&str],
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        self.db
            .search_vectors_in(collection_name, query, candidate_ids, limit)
    }

    /// [`Database::search_vectors_within`] on this store.
    pub fn search_vectors_within(
        &mut self,
        collection_name: &str,
        query: VectorValues<'_>,
        max_distance: f64,
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        self.db
            .search_vectors_within(collection_name, query, max_distance, limit)
    }

    /// [`Database::search_vectors_in_within`] on this store.
    pub fn search_vectors_in_within(
        &mut self,
        collection_name: &str,
        query: VectorValues<'_>,
        candidate_ids: &[&str],
        max_distance: f64,
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        self.db
            .search_vectors_in_within(collection_name, query, candidate_ids, max_distance, limit)
    }

    /// [`Database::search_vectors_by_id`] on this store.
    pub fn search_vectors_by_id(
        &mut self,
        collection_name: &str,
        source_vector_id: &str,
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        self.db
            .search_vectors_by_id(collection_name, source_vector_id, limit)
    }

    /// [`Database::search_vectors_by_id_in`] on this store.
    pub fn search_vectors_by_id_in(
        &mut self,
        collection_name: &str,
        source_vector_id: &str,
        candidate_ids: &[&str],
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        self.db
            .search_vectors_by_id_in(collection_name, source_vector_id, candidate_ids, limit)
    }

    /// [`Database::search_vectors_by_id_within`] on this store.
    pub fn search_vectors_by_id_within(
        &mut self,
        collection_name: &str,
        source_vector_id: &str,
        max_distance: f64,
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        self.db
            .search_vectors_by_id_within(collection_name, source_vector_id, max_distance, limit)
    }

    /// [`Database::search_vectors_by_id_in_within`] on this store.
    pub fn search_vectors_by_id_in_within(
        &mut self,
        collection_name: &str,
        source_vector_id: &str,
        candidate_ids: &[&str],
        max_distance: f64,
        limit: usize,
    ) -> Result<Vec<VectorSearchResult>> {
        self.db.search_vectors_by_id_in_within(
            collection_name,
            source_vector_id,
            candidate_ids,
            max_distance,
            limit,
        )
    }
}

impl GraphStoreView<'_> {
    /// [`Database::create_graph`] on this store.
    pub fn create_graph(&mut self, name: &str) -> Result<()> {
        self.db.create_graph(name)
    }

    /// [`Database::has_graph`] on this store.
    pub fn has_graph(&mut self, name: &str) -> Result<bool> {
        self.db.has_graph(name)
    }

    /// [`Database::graph_info`] on this store.
    pub fn graph_info(&mut self, name: &str) -> Result<GraphInfo> {
        self.db.graph_info(name)
    }

    /// [`Database::list_graphs`] on this store.
    pub fn list_graphs(&mut self) -> Result<Vec<GraphInfo>> {
        self.db.list_graphs()
    }

    /// [`Database::delete_graph`] on this store.
    pub fn delete_graph(&mut self, name: &str) -> Result<()> {
        self.db.delete_graph(name)
    }

    /// [`Database::put_graph_node`] on this store.
    pub fn put_graph_node(&mut self, input: GraphNodeInput<'_>) -> Result<()> {
        self.db.put_graph_node(input)
    }

    /// [`Database::put_graph_nodes`] on this store.
    pub fn put_graph_nodes(&mut self, inputs: &[GraphNodeInput<'_>]) -> Result<()> {
        self.db.put_graph_nodes(inputs)
    }

    /// [`Database::get_graph_node`] on this store.
    pub fn get_graph_node(&mut self, graph_name: &str, node_id: &str) -> Result<GraphNode> {
        self.db.get_graph_node(graph_name, node_id)
    }

    /// [`Database::has_graph_node`] on this store.
    pub fn has_graph_node(&mut self, graph_name: &str, node_id: &str) -> Result<bool> {
        self.db.has_graph_node(graph_name, node_id)
    }

    /// [`Database::delete_graph_node`] on this store.
    pub fn delete_graph_node(&mut self, graph_name: &str, node_id: &str) -> Result<()> {
        self.db.delete_graph_node(graph_name, node_id)
    }

    /// [`Database::delete_graph_nodes`] on this store.
    pub fn delete_graph_nodes(&mut self, graph_name: &str, node_ids: &[&str]) -> Result<()> {
        self.db.delete_graph_nodes(graph_name, node_ids)
    }

    /// [`Database::put_graph_edge`] on this store.
    pub fn put_graph_edge(&mut self, input: GraphEdgeInput<'_>) -> Result<()> {
        self.db.put_graph_edge(input)
    }

    /// [`Database::put_graph_edges`] on this store.
    pub fn put_graph_edges(&mut self, inputs: &[GraphEdgeInput<'_>]) -> Result<()> {
        self.db.put_graph_edges(inputs)
    }

    /// [`Database::get_graph_edge`] on this store.
    pub fn get_graph_edge(
        &mut self,
        graph_name: &str,
        from_node_id: &str,
        edge_type: &str,
        to_node_id: &str,
    ) -> Result<GraphEdge> {
        self.db
            .get_graph_edge(graph_name, from_node_id, edge_type, to_node_id)
    }

    /// [`Database::has_graph_edge`] on this store.
    pub fn has_graph_edge(
        &mut self,
        graph_name: &str,
        from_node_id: &str,
        edge_type: &str,
        to_node_id: &str,
    ) -> Result<bool> {
        self.db
            .has_graph_edge(graph_name, from_node_id, edge_type, to_node_id)
    }

    /// [`Database::delete_graph_edge`] on this store.
    pub fn delete_graph_edge(&mut self, input: GraphEdgeInput<'_>) -> Result<()> {
        self.db.delete_graph_edge(input)
    }

    /// [`Database::delete_graph_edges`] on this store.
    pub fn delete_graph_edges(&mut self, inputs: &[GraphEdgeInput<'_>]) -> Result<()> {
        self.db.delete_graph_edges(inputs)
    }

    /// [`Database::graph_degree`] on this store.
    pub fn graph_degree(&mut self, options: GraphDegreeOptions<'_>) -> Result<u64> {
        self.db.graph_degree(options)
    }

    /// [`Database::graph_neighbors`] on this store.
    pub fn graph_neighbors(
        &mut self,
        options: GraphNeighborsOptions<'_>,
    ) -> Result<Vec<GraphNeighbor>> {
        self.db.graph_neighbors(options)
    }

    /// [`Database::graph_walk`] on this store.
    pub fn graph_walk(&mut self, options: GraphWalkOptions<'_>) -> Result<Vec<GraphWalkItem>> {
        self.db.graph_walk(options)
    }

    /// [`Database::put_graph_nodes_keyed`] on this store.
    pub fn put_graph_nodes_keyed(&mut self, inputs: &[GraphNodeInput<'_>]) -> Result<Vec<i64>> {
        self.db.put_graph_nodes_keyed(inputs)
    }

    /// [`Database::put_graph_edges_keyed`] on this store.
    pub fn put_graph_edges_keyed(&mut self, inputs: &[GraphEdgeInput<'_>]) -> Result<Vec<i64>> {
        self.db.put_graph_edges_keyed(inputs)
    }

    /// [`Database::get_graph_nodes_keyed`] on this store.
    pub fn get_graph_nodes_keyed(
        &mut self,
        graph_name: &str,
        node_keys: &[i64],
    ) -> Result<Vec<Option<GraphKeyedNode>>> {
        self.db.get_graph_nodes_keyed(graph_name, node_keys)
    }

    /// [`Database::get_graph_edges_keyed`] on this store.
    pub fn get_graph_edges_keyed(
        &mut self,
        graph_name: &str,
        edge_keys: &[i64],
    ) -> Result<Vec<Option<GraphKeyedEdge>>> {
        self.db.get_graph_edges_keyed(graph_name, edge_keys)
    }

    /// [`Database::graph_neighbors_keyed`] on this store.
    pub fn graph_neighbors_keyed(
        &mut self,
        options: GraphNeighborsOptions<'_>,
    ) -> Result<Vec<GraphKeyedNeighbor>> {
        self.db.graph_neighbors_keyed(options)
    }

    /// [`Database::graph_degrees_keyed`] on this store.
    pub fn graph_degrees_keyed(
        &mut self,
        options: GraphKeyedDegreeOptions<'_>,
    ) -> Result<Vec<u64>> {
        self.db.graph_degrees_keyed(options)
    }

    /// [`Database::get_graph_edge_payloads`] on this store.
    pub fn get_graph_edge_payloads(
        &mut self,
        graph_name: &str,
        edge_keys: &[i64],
    ) -> Result<Vec<Option<Vec<u8>>>> {
        self.db.get_graph_edge_payloads(graph_name, edge_keys)
    }

    /// [`Database::replace_graph_edge_payloads`] on this store.
    pub fn replace_graph_edge_payloads(
        &mut self,
        graph_name: &str,
        replacements: &[GraphEdgePayloadReplacement<'_>],
    ) -> Result<()> {
        self.db
            .replace_graph_edge_payloads(graph_name, replacements)
    }

    /// [`Database::graph_scan`] on this store.
    pub fn graph_scan(&mut self, options: GraphScanOptions<'_>) -> Result<GraphScanPage> {
        self.db.graph_scan(options)
    }

    /// [`Database::graph_walk_direction`] on this store.
    pub fn graph_walk_direction(
        &mut self,
        options: GraphWalkDirectionOptions<'_>,
    ) -> Result<Vec<GraphWalkItem>> {
        self.db.graph_walk_direction(options)
    }

    /// [`Database::graph_walk_direction_profiled`] on this store.
    pub fn graph_walk_direction_profiled(
        &mut self,
        options: GraphWalkDirectionOptions<'_>,
    ) -> Result<(Vec<GraphWalkItem>, GraphWalkProfile)> {
        self.db.graph_walk_direction_profiled(options)
    }

    /// [`Database::build_fresh_graph_keyed`] on this store.
    pub fn build_fresh_graph_keyed(
        &mut self,
        graph_name: &str,
        nodes: &[GraphFreshNodeInput<'_>],
        edges: &[GraphFreshEdgeInput<'_>],
    ) -> Result<GraphFreshKeys> {
        self.db.build_fresh_graph_keyed(graph_name, nodes, edges)
    }

    /// [`Database::build_fresh_graph_prepared_keyed`] on this store.
    pub fn build_fresh_graph_prepared_keyed(
        &mut self,
        graph_name: &str,
        nodes: &[GraphFreshNodeInput<'_>],
        edges: &[GraphFreshEdgeInput<'_>],
    ) -> Result<GraphFreshKeys> {
        self.db
            .build_fresh_graph_prepared_keyed(graph_name, nodes, edges)
    }

    /// [`Database::build_fresh_graph_prepared_keyed_with_payloads`] on this store.
    pub fn build_fresh_graph_prepared_keyed_with_payloads(
        &mut self,
        graph_name: &str,
        nodes: &[GraphFreshNodeInput<'_>],
        edges: &[GraphFreshEdgePayloadInput<'_>],
    ) -> Result<GraphFreshKeys> {
        self.db
            .build_fresh_graph_prepared_keyed_with_payloads(graph_name, nodes, edges)
    }
}
