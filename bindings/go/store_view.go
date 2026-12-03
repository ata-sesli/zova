package zova

// The per-kind store views. Each method does what the DB method of the same
// name does, on the view's store.

// PutObject calls DB.PutObject on this store.
func (v *ObjectStoreView) PutObject(bytes []byte) (ObjectID, error) {
	return v.db.PutObject(bytes)
}

// PutObjectWithOptions calls DB.PutObjectWithOptions on this store.
func (v *ObjectStoreView) PutObjectWithOptions(bytes []byte, options ObjectPutOptions) (ObjectID, error) {
	return v.db.PutObjectWithOptions(bytes, options)
}

// SetObjectCompression calls DB.SetObjectCompression on this store.
func (v *ObjectStoreView) SetObjectCompression(compression ObjectCompression) error {
	return v.db.SetObjectCompression(compression)
}

// GetObject calls DB.GetObject on this store.
func (v *ObjectStoreView) GetObject(id ObjectID) ([]byte, error) {
	return v.db.GetObject(id)
}

// ReadObjectRange calls DB.ReadObjectRange on this store.
func (v *ObjectStoreView) ReadObjectRange(id ObjectID, offset uint64, buffer []byte) (int, error) {
	return v.db.ReadObjectRange(id, offset, buffer)
}

// HasObject calls DB.HasObject on this store.
func (v *ObjectStoreView) HasObject(id ObjectID) (bool, error) {
	return v.db.HasObject(id)
}

// ObjectSize calls DB.ObjectSize on this store.
func (v *ObjectStoreView) ObjectSize(id ObjectID) (uint64, error) {
	return v.db.ObjectSize(id)
}

// ObjectChunkCount calls DB.ObjectChunkCount on this store.
func (v *ObjectStoreView) ObjectChunkCount(id ObjectID) (uint64, error) {
	return v.db.ObjectChunkCount(id)
}

// DeleteObject calls DB.DeleteObject on this store.
func (v *ObjectStoreView) DeleteObject(id ObjectID) error {
	return v.db.DeleteObject(id)
}

// ObjectManifest calls DB.ObjectManifest on this store.
func (v *ObjectStoreView) ObjectManifest(id ObjectID) (ObjectManifest, error) {
	return v.db.ObjectManifest(id)
}

// GetObjectChunk calls DB.GetObjectChunk on this store.
func (v *ObjectStoreView) GetObjectChunk(hash ObjectChunkID) ([]byte, error) {
	return v.db.GetObjectChunk(hash)
}

// HasObjectChunk calls DB.HasObjectChunk on this store.
func (v *ObjectStoreView) HasObjectChunk(hash ObjectChunkID) (bool, error) {
	return v.db.HasObjectChunk(hash)
}

// PutObjectChunk calls DB.PutObjectChunk on this store.
func (v *ObjectStoreView) PutObjectChunk(hash ObjectChunkID, bytes []byte) error {
	return v.db.PutObjectChunk(hash, bytes)
}

// PutObjectChunkWithOptions calls DB.PutObjectChunkWithOptions on this store.
func (v *ObjectStoreView) PutObjectChunkWithOptions(hash ObjectChunkID, bytes []byte, options ObjectPutOptions) error {
	return v.db.PutObjectChunkWithOptions(hash, bytes, options)
}

// DeleteObjectChunk calls DB.DeleteObjectChunk on this store.
func (v *ObjectStoreView) DeleteObjectChunk(hash ObjectChunkID) (bool, error) {
	return v.db.DeleteObjectChunk(hash)
}

// AssembleObjectFromChunks calls DB.AssembleObjectFromChunks on this store.
func (v *ObjectStoreView) AssembleObjectFromChunks(id ObjectID, sizeBytes uint64, chunks []ObjectChunk) error {
	return v.db.AssembleObjectFromChunks(id, sizeBytes, chunks)
}

// AssembleObjectFromChunksWithOptions calls DB.AssembleObjectFromChunksWithOptions on this store.
func (v *ObjectStoreView) AssembleObjectFromChunksWithOptions(id ObjectID, sizeBytes uint64, chunks []ObjectChunk, options ObjectPutOptions) error {
	return v.db.AssembleObjectFromChunksWithOptions(id, sizeBytes, chunks, options)
}

// ObjectWriter calls DB.ObjectWriter on this store.
func (v *ObjectStoreView) ObjectWriter() (*ObjectWriter, error) {
	return v.db.ObjectWriter()
}

// ObjectWriterWithOptions calls DB.ObjectWriterWithOptions on this store.
func (v *ObjectStoreView) ObjectWriterWithOptions(options ObjectPutOptions) (*ObjectWriter, error) {
	return v.db.ObjectWriterWithOptions(options)
}

// ObjectReader calls DB.ObjectReader on this store.
func (v *ObjectStoreView) ObjectReader(id ObjectID) (*ObjectReader, error) {
	return v.db.ObjectReader(id)
}

// ObjectSeekableReader calls DB.ObjectSeekableReader on this store.
func (v *ObjectStoreView) ObjectSeekableReader(id ObjectID) (*ObjectSeekableReader, error) {
	return v.db.ObjectSeekableReader(id)
}

// CreateVectorCollection calls DB.CreateVectorCollection on this store.
func (v *VectorStoreView) CreateVectorCollection(name string, options VectorCollectionOptions) error {
	return v.db.CreateVectorCollection(name, options)
}

// HasVectorCollection calls DB.HasVectorCollection on this store.
func (v *VectorStoreView) HasVectorCollection(name string) (bool, error) {
	return v.db.HasVectorCollection(name)
}

// VectorCollectionInfo calls DB.VectorCollectionInfo on this store.
func (v *VectorStoreView) VectorCollectionInfo(name string) (VectorCollectionInfo, error) {
	return v.db.VectorCollectionInfo(name)
}

// ListVectorCollections calls DB.ListVectorCollections on this store.
func (v *VectorStoreView) ListVectorCollections() ([]VectorCollectionInfo, error) {
	return v.db.ListVectorCollections()
}

// DeleteVectorCollection calls DB.DeleteVectorCollection on this store.
func (v *VectorStoreView) DeleteVectorCollection(name string) error {
	return v.db.DeleteVectorCollection(name)
}

// PutVector calls DB.PutVector on this store.
func (v *VectorStoreView) PutVector(collectionName, vectorID string, values VectorValues) error {
	return v.db.PutVector(collectionName, vectorID, values)
}

// PutVectors calls DB.PutVectors on this store.
func (v *VectorStoreView) PutVectors(collectionName string, vectors []VectorInput) error {
	return v.db.PutVectors(collectionName, vectors)
}

// GetVector calls DB.GetVector on this store.
func (v *VectorStoreView) GetVector(collectionName, vectorID string) (Vector, error) {
	return v.db.GetVector(collectionName, vectorID)
}

// HasVector calls DB.HasVector on this store.
func (v *VectorStoreView) HasVector(collectionName, vectorID string) (bool, error) {
	return v.db.HasVector(collectionName, vectorID)
}

// DeleteVector calls DB.DeleteVector on this store.
func (v *VectorStoreView) DeleteVector(collectionName, vectorID string) error {
	return v.db.DeleteVector(collectionName, vectorID)
}

// SearchVectors calls DB.SearchVectors on this store.
func (v *VectorStoreView) SearchVectors(collectionName string, query VectorValues, limit int) ([]VectorSearchResult, error) {
	return v.db.SearchVectors(collectionName, query, limit)
}

// SearchVectorsIn calls DB.SearchVectorsIn on this store.
func (v *VectorStoreView) SearchVectorsIn(collectionName string, query VectorValues, candidateIDs []string, limit int) ([]VectorSearchResult, error) {
	return v.db.SearchVectorsIn(collectionName, query, candidateIDs, limit)
}

// SearchVectorsWithin calls DB.SearchVectorsWithin on this store.
func (v *VectorStoreView) SearchVectorsWithin(collectionName string, query VectorValues, maxDistance float64, limit int) ([]VectorSearchResult, error) {
	return v.db.SearchVectorsWithin(collectionName, query, maxDistance, limit)
}

// SearchVectorsInWithin calls DB.SearchVectorsInWithin on this store.
func (v *VectorStoreView) SearchVectorsInWithin(collectionName string, query VectorValues, candidateIDs []string, maxDistance float64, limit int) ([]VectorSearchResult, error) {
	return v.db.SearchVectorsInWithin(collectionName, query, candidateIDs, maxDistance, limit)
}

// SearchVectorsByID calls DB.SearchVectorsByID on this store.
func (v *VectorStoreView) SearchVectorsByID(collectionName, sourceVectorID string, limit int) ([]VectorSearchResult, error) {
	return v.db.SearchVectorsByID(collectionName, sourceVectorID, limit)
}

// SearchVectorsByIDIn calls DB.SearchVectorsByIDIn on this store.
func (v *VectorStoreView) SearchVectorsByIDIn(collectionName, sourceVectorID string, candidateIDs []string, limit int) ([]VectorSearchResult, error) {
	return v.db.SearchVectorsByIDIn(collectionName, sourceVectorID, candidateIDs, limit)
}

// SearchVectorsByIDWithin calls DB.SearchVectorsByIDWithin on this store.
func (v *VectorStoreView) SearchVectorsByIDWithin(collectionName, sourceVectorID string, maxDistance float64, limit int) ([]VectorSearchResult, error) {
	return v.db.SearchVectorsByIDWithin(collectionName, sourceVectorID, maxDistance, limit)
}

// SearchVectorsByIDInWithin calls DB.SearchVectorsByIDInWithin on this store.
func (v *VectorStoreView) SearchVectorsByIDInWithin(collectionName, sourceVectorID string, candidateIDs []string, maxDistance float64, limit int) ([]VectorSearchResult, error) {
	return v.db.SearchVectorsByIDInWithin(collectionName, sourceVectorID, candidateIDs, maxDistance, limit)
}

// SearchVectorsMultiI8 calls DB.SearchVectorsMultiI8 on this store.
func (v *VectorStoreView) SearchVectorsMultiI8(collectionName string, options VectorMultiI8SearchOptions) ([]VectorSearchResult, error) {
	return v.db.SearchVectorsMultiI8(collectionName, options)
}

// DeleteVectors calls DB.DeleteVectors on this store.
func (v *VectorStoreView) DeleteVectors(collectionName string, vectorIDs []string) error {
	return v.db.DeleteVectors(collectionName, vectorIDs)
}

// CreateGraph calls DB.CreateGraph on this store.
func (v *GraphStoreView) CreateGraph(name string) error {
	return v.db.CreateGraph(name)
}

// HasGraph calls DB.HasGraph on this store.
func (v *GraphStoreView) HasGraph(name string) (bool, error) {
	return v.db.HasGraph(name)
}

// GraphInfo calls DB.GraphInfo on this store.
func (v *GraphStoreView) GraphInfo(name string) (GraphInfo, error) {
	return v.db.GraphInfo(name)
}

// ListGraphs calls DB.ListGraphs on this store.
func (v *GraphStoreView) ListGraphs() ([]GraphInfo, error) {
	return v.db.ListGraphs()
}

// DeleteGraph calls DB.DeleteGraph on this store.
func (v *GraphStoreView) DeleteGraph(name string) error {
	return v.db.DeleteGraph(name)
}

// PutGraphNode calls DB.PutGraphNode on this store.
func (v *GraphStoreView) PutGraphNode(input GraphNodeInput) error {
	return v.db.PutGraphNode(input)
}

// GetGraphNode calls DB.GetGraphNode on this store.
func (v *GraphStoreView) GetGraphNode(graphName, nodeID string) (GraphNode, error) {
	return v.db.GetGraphNode(graphName, nodeID)
}

// HasGraphNode calls DB.HasGraphNode on this store.
func (v *GraphStoreView) HasGraphNode(graphName, nodeID string) (bool, error) {
	return v.db.HasGraphNode(graphName, nodeID)
}

// DeleteGraphNode calls DB.DeleteGraphNode on this store.
func (v *GraphStoreView) DeleteGraphNode(graphName, nodeID string) error {
	return v.db.DeleteGraphNode(graphName, nodeID)
}

// PutGraphEdge calls DB.PutGraphEdge on this store.
func (v *GraphStoreView) PutGraphEdge(input GraphEdgeInput) error {
	return v.db.PutGraphEdge(input)
}

// GetGraphEdge calls DB.GetGraphEdge on this store.
func (v *GraphStoreView) GetGraphEdge(graphName, fromNodeID, edgeType, toNodeID string) (GraphEdge, error) {
	return v.db.GetGraphEdge(graphName, fromNodeID, edgeType, toNodeID)
}

// HasGraphEdge calls DB.HasGraphEdge on this store.
func (v *GraphStoreView) HasGraphEdge(graphName, fromNodeID, edgeType, toNodeID string) (bool, error) {
	return v.db.HasGraphEdge(graphName, fromNodeID, edgeType, toNodeID)
}

// DeleteGraphEdge calls DB.DeleteGraphEdge on this store.
func (v *GraphStoreView) DeleteGraphEdge(input GraphEdgeInput) error {
	return v.db.DeleteGraphEdge(input)
}

// GraphNeighbors calls DB.GraphNeighbors on this store.
func (v *GraphStoreView) GraphNeighbors(options GraphNeighborsOptions) ([]GraphNeighbor, error) {
	return v.db.GraphNeighbors(options)
}

// GraphWalk calls DB.GraphWalk on this store.
func (v *GraphStoreView) GraphWalk(options GraphWalkOptions) ([]GraphWalkItem, error) {
	return v.db.GraphWalk(options)
}

// PutGraphNodes calls DB.PutGraphNodes on this store.
func (v *GraphStoreView) PutGraphNodes(inputs []GraphNodeInput) error {
	return v.db.PutGraphNodes(inputs)
}

// PutGraphEdges calls DB.PutGraphEdges on this store.
func (v *GraphStoreView) PutGraphEdges(inputs []GraphEdgeInput) error {
	return v.db.PutGraphEdges(inputs)
}

// DeleteGraphNodes calls DB.DeleteGraphNodes on this store.
func (v *GraphStoreView) DeleteGraphNodes(graphName string, nodeIDs []string) error {
	return v.db.DeleteGraphNodes(graphName, nodeIDs)
}

// DeleteGraphEdges calls DB.DeleteGraphEdges on this store.
func (v *GraphStoreView) DeleteGraphEdges(inputs []GraphEdgeInput) error {
	return v.db.DeleteGraphEdges(inputs)
}

// GraphDegree calls DB.GraphDegree on this store.
func (v *GraphStoreView) GraphDegree(options GraphDegreeOptions) (uint64, error) {
	return v.db.GraphDegree(options)
}

// PutGraphNodesKeyed calls DB.PutGraphNodesKeyed on this store.
func (v *GraphStoreView) PutGraphNodesKeyed(inputs []GraphNodeInput) ([]int64, error) {
	return v.db.PutGraphNodesKeyed(inputs)
}

// PutGraphEdgesKeyed calls DB.PutGraphEdgesKeyed on this store.
func (v *GraphStoreView) PutGraphEdgesKeyed(inputs []GraphEdgeInput) ([]int64, error) {
	return v.db.PutGraphEdgesKeyed(inputs)
}

// GetGraphNodesKeyed calls DB.GetGraphNodesKeyed on this store.
func (v *GraphStoreView) GetGraphNodesKeyed(graphName string, keys []int64) ([]*GraphKeyedNode, error) {
	return v.db.GetGraphNodesKeyed(graphName, keys)
}

// GetGraphEdgesKeyed calls DB.GetGraphEdgesKeyed on this store.
func (v *GraphStoreView) GetGraphEdgesKeyed(graphName string, keys []int64) ([]*GraphKeyedEdge, error) {
	return v.db.GetGraphEdgesKeyed(graphName, keys)
}

// GraphNeighborsKeyed calls DB.GraphNeighborsKeyed on this store.
func (v *GraphStoreView) GraphNeighborsKeyed(options GraphNeighborsOptions) ([]GraphKeyedNeighbor, error) {
	return v.db.GraphNeighborsKeyed(options)
}

// GraphDegreesKeyed calls DB.GraphDegreesKeyed on this store.
func (v *GraphStoreView) GraphDegreesKeyed(options GraphKeyedDegreeOptions) ([]uint64, error) {
	return v.db.GraphDegreesKeyed(options)
}

// GetGraphEdgePayloads calls DB.GetGraphEdgePayloads on this store.
func (v *GraphStoreView) GetGraphEdgePayloads(graphName string, keys []int64) ([][]byte, error) {
	return v.db.GetGraphEdgePayloads(graphName, keys)
}

// ReplaceGraphEdgePayloads calls DB.ReplaceGraphEdgePayloads on this store.
func (v *GraphStoreView) ReplaceGraphEdgePayloads(graphName string, replacements []GraphEdgePayloadReplacement) error {
	return v.db.ReplaceGraphEdgePayloads(graphName, replacements)
}

// GraphScan calls DB.GraphScan on this store.
func (v *GraphStoreView) GraphScan(options GraphScanOptions) (GraphScanPage, error) {
	return v.db.GraphScan(options)
}

// GraphWalkDirection calls DB.GraphWalkDirection on this store.
func (v *GraphStoreView) GraphWalkDirection(options GraphWalkDirectionOptions) ([]GraphWalkItem, error) {
	return v.db.GraphWalkDirection(options)
}

// GraphWalkDirectionProfiled calls DB.GraphWalkDirectionProfiled on this store.
func (v *GraphStoreView) GraphWalkDirectionProfiled(options GraphWalkDirectionOptions) ([]GraphWalkItem, GraphWalkProfile, error) {
	return v.db.GraphWalkDirectionProfiled(options)
}

// BuildFreshGraphKeyed calls DB.BuildFreshGraphKeyed on this store.
func (v *GraphStoreView) BuildFreshGraphKeyed(graphName string, nodes []GraphFreshNodeInput, edges []GraphFreshEdgeInput) (GraphFreshKeys, error) {
	return v.db.BuildFreshGraphKeyed(graphName, nodes, edges)
}

// BuildFreshGraphPreparedKeyed calls DB.BuildFreshGraphPreparedKeyed on this store.
func (v *GraphStoreView) BuildFreshGraphPreparedKeyed(graphName string, nodes []GraphFreshNodeInput, edges []GraphFreshEdgeInput) (GraphFreshKeys, error) {
	return v.db.BuildFreshGraphPreparedKeyed(graphName, nodes, edges)
}

// BuildFreshGraphPreparedKeyedWithPayloads calls DB.BuildFreshGraphPreparedKeyedWithPayloads on this store.
func (v *GraphStoreView) BuildFreshGraphPreparedKeyedWithPayloads(graphName string, nodes []GraphFreshNodeInput, edges []GraphFreshEdgePayloadInput) (GraphFreshKeys, error) {
	return v.db.BuildFreshGraphPreparedKeyedWithPayloads(graphName, nodes, edges)
}
