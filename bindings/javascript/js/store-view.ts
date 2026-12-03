import type { Database } from "./database.js";

/**
 * Store views: `Database.store(kind, name)` returns one of these, with only
 * that kind's calls. Each call does what the `Database` call of the same
 * name does, on the view's store.
 */

/** Calls shared by every store view. */
abstract class StoreViewBase {
  /** @internal */
  protected readonly database: Database;

  /** @internal */
  constructor(database: Database) {
    this.database = database;
  }

  /** `Database.begin` on the database the view belongs to. */
  begin(): void {
    this.database.begin();
  }

  /** `Database.beginImmediate` on the database the view belongs to. */
  beginImmediate(): void {
    this.database.beginImmediate();
  }

  /** `Database.commit` on the database the view belongs to. */
  commit(): void {
    this.database.commit();
  }

  /** `Database.rollback` on the database the view belongs to. */
  rollback(): void {
    this.database.rollback();
  }

  /** Release the view; the database stays open until its own `close`. */
  close(): void {
    this.database.close();
  }
}

/** The object calls of one bound object store, from `Database.store("objects", name)`. */
export class ObjectStoreView extends StoreViewBase {
  readonly kind = "objects" as const;

  /** `Database.setObjectCompression` on this store. */
  setObjectCompression(...args: Parameters<Database["setObjectCompression"]>): ReturnType<Database["setObjectCompression"]> {
    return this.database.setObjectCompression(...args);
  }

  /** `Database.putObject` on this store. */
  putObject(...args: Parameters<Database["putObject"]>): ReturnType<Database["putObject"]> {
    return this.database.putObject(...args);
  }

  /** `Database.putObjectWithOptions` on this store. */
  putObjectWithOptions(...args: Parameters<Database["putObjectWithOptions"]>): ReturnType<Database["putObjectWithOptions"]> {
    return this.database.putObjectWithOptions(...args);
  }

  /** `Database.getObject` on this store. */
  getObject(...args: Parameters<Database["getObject"]>): ReturnType<Database["getObject"]> {
    return this.database.getObject(...args);
  }

  /** `Database.readObjectRange` on this store. */
  readObjectRange(...args: Parameters<Database["readObjectRange"]>): ReturnType<Database["readObjectRange"]> {
    return this.database.readObjectRange(...args);
  }

  /** `Database.hasObject` on this store. */
  hasObject(...args: Parameters<Database["hasObject"]>): ReturnType<Database["hasObject"]> {
    return this.database.hasObject(...args);
  }

  /** `Database.objectSize` on this store. */
  objectSize(...args: Parameters<Database["objectSize"]>): ReturnType<Database["objectSize"]> {
    return this.database.objectSize(...args);
  }

  /** `Database.objectChunkCount` on this store. */
  objectChunkCount(...args: Parameters<Database["objectChunkCount"]>): ReturnType<Database["objectChunkCount"]> {
    return this.database.objectChunkCount(...args);
  }

  /** `Database.deleteObject` on this store. */
  deleteObject(...args: Parameters<Database["deleteObject"]>): ReturnType<Database["deleteObject"]> {
    return this.database.deleteObject(...args);
  }

  /** `Database.objectManifest` on this store. */
  objectManifest(...args: Parameters<Database["objectManifest"]>): ReturnType<Database["objectManifest"]> {
    return this.database.objectManifest(...args);
  }

  /** `Database.getObjectChunk` on this store. */
  getObjectChunk(...args: Parameters<Database["getObjectChunk"]>): ReturnType<Database["getObjectChunk"]> {
    return this.database.getObjectChunk(...args);
  }

  /** `Database.hasObjectChunk` on this store. */
  hasObjectChunk(...args: Parameters<Database["hasObjectChunk"]>): ReturnType<Database["hasObjectChunk"]> {
    return this.database.hasObjectChunk(...args);
  }

  /** `Database.putObjectChunk` on this store. */
  putObjectChunk(...args: Parameters<Database["putObjectChunk"]>): ReturnType<Database["putObjectChunk"]> {
    return this.database.putObjectChunk(...args);
  }

  /** `Database.putObjectChunkWithOptions` on this store. */
  putObjectChunkWithOptions(...args: Parameters<Database["putObjectChunkWithOptions"]>): ReturnType<Database["putObjectChunkWithOptions"]> {
    return this.database.putObjectChunkWithOptions(...args);
  }

  /** `Database.deleteObjectChunk` on this store. */
  deleteObjectChunk(...args: Parameters<Database["deleteObjectChunk"]>): ReturnType<Database["deleteObjectChunk"]> {
    return this.database.deleteObjectChunk(...args);
  }

  /** `Database.assembleObjectFromChunks` on this store. */
  assembleObjectFromChunks(...args: Parameters<Database["assembleObjectFromChunks"]>): ReturnType<Database["assembleObjectFromChunks"]> {
    return this.database.assembleObjectFromChunks(...args);
  }

  /** `Database.assembleObjectFromChunksWithOptions` on this store. */
  assembleObjectFromChunksWithOptions(...args: Parameters<Database["assembleObjectFromChunksWithOptions"]>): ReturnType<Database["assembleObjectFromChunksWithOptions"]> {
    return this.database.assembleObjectFromChunksWithOptions(...args);
  }

  /** `Database.objectWriter` on this store. */
  objectWriter(...args: Parameters<Database["objectWriter"]>): ReturnType<Database["objectWriter"]> {
    return this.database.objectWriter(...args);
  }

  /** `Database.objectWriterWithOptions` on this store. */
  objectWriterWithOptions(...args: Parameters<Database["objectWriterWithOptions"]>): ReturnType<Database["objectWriterWithOptions"]> {
    return this.database.objectWriterWithOptions(...args);
  }

  /** `Database.objectReader` on this store. */
  objectReader(...args: Parameters<Database["objectReader"]>): ReturnType<Database["objectReader"]> {
    return this.database.objectReader(...args);
  }

  /** `Database.objectSeekableReader` on this store. */
  objectSeekableReader(...args: Parameters<Database["objectSeekableReader"]>): ReturnType<Database["objectSeekableReader"]> {
    return this.database.objectSeekableReader(...args);
  }
}

/** The vector calls of one bound vector store, from `Database.store("vectors", name)`. */
export class VectorStoreView extends StoreViewBase {
  readonly kind = "vectors" as const;

  /** `Database.createVectorCollection` on this store. */
  createVectorCollection(...args: Parameters<Database["createVectorCollection"]>): ReturnType<Database["createVectorCollection"]> {
    return this.database.createVectorCollection(...args);
  }

  /** `Database.hasVectorCollection` on this store. */
  hasVectorCollection(...args: Parameters<Database["hasVectorCollection"]>): ReturnType<Database["hasVectorCollection"]> {
    return this.database.hasVectorCollection(...args);
  }

  /** `Database.vectorCollectionInfo` on this store. */
  vectorCollectionInfo(...args: Parameters<Database["vectorCollectionInfo"]>): ReturnType<Database["vectorCollectionInfo"]> {
    return this.database.vectorCollectionInfo(...args);
  }

  /** `Database.listVectorCollections` on this store. */
  listVectorCollections(...args: Parameters<Database["listVectorCollections"]>): ReturnType<Database["listVectorCollections"]> {
    return this.database.listVectorCollections(...args);
  }

  /** `Database.deleteVectorCollection` on this store. */
  deleteVectorCollection(...args: Parameters<Database["deleteVectorCollection"]>): ReturnType<Database["deleteVectorCollection"]> {
    return this.database.deleteVectorCollection(...args);
  }

  /** `Database.putVector` on this store. */
  putVector(...args: Parameters<Database["putVector"]>): ReturnType<Database["putVector"]> {
    return this.database.putVector(...args);
  }

  /** `Database.putVectors` on this store. */
  putVectors(...args: Parameters<Database["putVectors"]>): ReturnType<Database["putVectors"]> {
    return this.database.putVectors(...args);
  }

  /** `Database.getVector` on this store. */
  getVector(...args: Parameters<Database["getVector"]>): ReturnType<Database["getVector"]> {
    return this.database.getVector(...args);
  }

  /** `Database.hasVector` on this store. */
  hasVector(...args: Parameters<Database["hasVector"]>): ReturnType<Database["hasVector"]> {
    return this.database.hasVector(...args);
  }

  /** `Database.deleteVector` on this store. */
  deleteVector(...args: Parameters<Database["deleteVector"]>): ReturnType<Database["deleteVector"]> {
    return this.database.deleteVector(...args);
  }

  /** `Database.deleteVectors` on this store. */
  deleteVectors(...args: Parameters<Database["deleteVectors"]>): ReturnType<Database["deleteVectors"]> {
    return this.database.deleteVectors(...args);
  }

  /** `Database.searchVectors` on this store. */
  searchVectors(...args: Parameters<Database["searchVectors"]>): ReturnType<Database["searchVectors"]> {
    return this.database.searchVectors(...args);
  }

  /** `Database.searchVectorsMultiI8` on this store. */
  searchVectorsMultiI8(...args: Parameters<Database["searchVectorsMultiI8"]>): ReturnType<Database["searchVectorsMultiI8"]> {
    return this.database.searchVectorsMultiI8(...args);
  }

  /** `Database.searchVectorsById` on this store. */
  searchVectorsById(...args: Parameters<Database["searchVectorsById"]>): ReturnType<Database["searchVectorsById"]> {
    return this.database.searchVectorsById(...args);
  }
}

/** The graph calls of one bound graph store, from `Database.store("graphs", name)`. */
export class GraphStoreView extends StoreViewBase {
  readonly kind = "graphs" as const;

  /** `Database.createGraph` on this store. */
  createGraph(...args: Parameters<Database["createGraph"]>): ReturnType<Database["createGraph"]> {
    return this.database.createGraph(...args);
  }

  /** `Database.hasGraph` on this store. */
  hasGraph(...args: Parameters<Database["hasGraph"]>): ReturnType<Database["hasGraph"]> {
    return this.database.hasGraph(...args);
  }

  /** `Database.graphInfo` on this store. */
  graphInfo(...args: Parameters<Database["graphInfo"]>): ReturnType<Database["graphInfo"]> {
    return this.database.graphInfo(...args);
  }

  /** `Database.listGraphs` on this store. */
  listGraphs(...args: Parameters<Database["listGraphs"]>): ReturnType<Database["listGraphs"]> {
    return this.database.listGraphs(...args);
  }

  /** `Database.deleteGraph` on this store. */
  deleteGraph(...args: Parameters<Database["deleteGraph"]>): ReturnType<Database["deleteGraph"]> {
    return this.database.deleteGraph(...args);
  }

  /** `Database.putGraphNode` on this store. */
  putGraphNode(...args: Parameters<Database["putGraphNode"]>): ReturnType<Database["putGraphNode"]> {
    return this.database.putGraphNode(...args);
  }

  /** `Database.putGraphNodes` on this store. */
  putGraphNodes(...args: Parameters<Database["putGraphNodes"]>): ReturnType<Database["putGraphNodes"]> {
    return this.database.putGraphNodes(...args);
  }

  /** `Database.getGraphNode` on this store. */
  getGraphNode(...args: Parameters<Database["getGraphNode"]>): ReturnType<Database["getGraphNode"]> {
    return this.database.getGraphNode(...args);
  }

  /** `Database.hasGraphNode` on this store. */
  hasGraphNode(...args: Parameters<Database["hasGraphNode"]>): ReturnType<Database["hasGraphNode"]> {
    return this.database.hasGraphNode(...args);
  }

  /** `Database.deleteGraphNode` on this store. */
  deleteGraphNode(...args: Parameters<Database["deleteGraphNode"]>): ReturnType<Database["deleteGraphNode"]> {
    return this.database.deleteGraphNode(...args);
  }

  /** `Database.deleteGraphNodes` on this store. */
  deleteGraphNodes(...args: Parameters<Database["deleteGraphNodes"]>): ReturnType<Database["deleteGraphNodes"]> {
    return this.database.deleteGraphNodes(...args);
  }

  /** `Database.putGraphEdge` on this store. */
  putGraphEdge(...args: Parameters<Database["putGraphEdge"]>): ReturnType<Database["putGraphEdge"]> {
    return this.database.putGraphEdge(...args);
  }

  /** `Database.putGraphEdges` on this store. */
  putGraphEdges(...args: Parameters<Database["putGraphEdges"]>): ReturnType<Database["putGraphEdges"]> {
    return this.database.putGraphEdges(...args);
  }

  /** `Database.getGraphEdge` on this store. */
  getGraphEdge(...args: Parameters<Database["getGraphEdge"]>): ReturnType<Database["getGraphEdge"]> {
    return this.database.getGraphEdge(...args);
  }

  /** `Database.hasGraphEdge` on this store. */
  hasGraphEdge(...args: Parameters<Database["hasGraphEdge"]>): ReturnType<Database["hasGraphEdge"]> {
    return this.database.hasGraphEdge(...args);
  }

  /** `Database.deleteGraphEdge` on this store. */
  deleteGraphEdge(...args: Parameters<Database["deleteGraphEdge"]>): ReturnType<Database["deleteGraphEdge"]> {
    return this.database.deleteGraphEdge(...args);
  }

  /** `Database.deleteGraphEdges` on this store. */
  deleteGraphEdges(...args: Parameters<Database["deleteGraphEdges"]>): ReturnType<Database["deleteGraphEdges"]> {
    return this.database.deleteGraphEdges(...args);
  }

  /** `Database.graphNeighbors` on this store. */
  graphNeighbors(...args: Parameters<Database["graphNeighbors"]>): ReturnType<Database["graphNeighbors"]> {
    return this.database.graphNeighbors(...args);
  }

  /** `Database.graphDegree` on this store. */
  graphDegree(...args: Parameters<Database["graphDegree"]>): ReturnType<Database["graphDegree"]> {
    return this.database.graphDegree(...args);
  }

  /** `Database.graphWalk` on this store. */
  graphWalk(...args: Parameters<Database["graphWalk"]>): ReturnType<Database["graphWalk"]> {
    return this.database.graphWalk(...args);
  }

  /** `Database.putGraphNodesKeyed` on this store. */
  putGraphNodesKeyed(...args: Parameters<Database["putGraphNodesKeyed"]>): ReturnType<Database["putGraphNodesKeyed"]> {
    return this.database.putGraphNodesKeyed(...args);
  }

  /** `Database.putGraphEdgesKeyed` on this store. */
  putGraphEdgesKeyed(...args: Parameters<Database["putGraphEdgesKeyed"]>): ReturnType<Database["putGraphEdgesKeyed"]> {
    return this.database.putGraphEdgesKeyed(...args);
  }

  /** `Database.getGraphNodesKeyed` on this store. */
  getGraphNodesKeyed(...args: Parameters<Database["getGraphNodesKeyed"]>): ReturnType<Database["getGraphNodesKeyed"]> {
    return this.database.getGraphNodesKeyed(...args);
  }

  /** `Database.getGraphEdgesKeyed` on this store. */
  getGraphEdgesKeyed(...args: Parameters<Database["getGraphEdgesKeyed"]>): ReturnType<Database["getGraphEdgesKeyed"]> {
    return this.database.getGraphEdgesKeyed(...args);
  }

  /** `Database.graphNeighborsKeyed` on this store. */
  graphNeighborsKeyed(...args: Parameters<Database["graphNeighborsKeyed"]>): ReturnType<Database["graphNeighborsKeyed"]> {
    return this.database.graphNeighborsKeyed(...args);
  }

  /** `Database.graphDegreesKeyed` on this store. */
  graphDegreesKeyed(...args: Parameters<Database["graphDegreesKeyed"]>): ReturnType<Database["graphDegreesKeyed"]> {
    return this.database.graphDegreesKeyed(...args);
  }

  /** `Database.getGraphEdgePayloads` on this store. */
  getGraphEdgePayloads(...args: Parameters<Database["getGraphEdgePayloads"]>): ReturnType<Database["getGraphEdgePayloads"]> {
    return this.database.getGraphEdgePayloads(...args);
  }

  /** `Database.replaceGraphEdgePayloads` on this store. */
  replaceGraphEdgePayloads(...args: Parameters<Database["replaceGraphEdgePayloads"]>): ReturnType<Database["replaceGraphEdgePayloads"]> {
    return this.database.replaceGraphEdgePayloads(...args);
  }

  /** `Database.graphScan` on this store. */
  graphScan(...args: Parameters<Database["graphScan"]>): ReturnType<Database["graphScan"]> {
    return this.database.graphScan(...args);
  }

  /** `Database.graphWalkDirection` on this store. */
  graphWalkDirection(...args: Parameters<Database["graphWalkDirection"]>): ReturnType<Database["graphWalkDirection"]> {
    return this.database.graphWalkDirection(...args);
  }

  /** `Database.graphWalkDirectionProfiled` on this store. */
  graphWalkDirectionProfiled(...args: Parameters<Database["graphWalkDirectionProfiled"]>): ReturnType<Database["graphWalkDirectionProfiled"]> {
    return this.database.graphWalkDirectionProfiled(...args);
  }

  /** `Database.buildFreshGraphKeyed` on this store. */
  buildFreshGraphKeyed(...args: Parameters<Database["buildFreshGraphKeyed"]>): ReturnType<Database["buildFreshGraphKeyed"]> {
    return this.database.buildFreshGraphKeyed(...args);
  }

  /** `Database.buildFreshGraphPreparedKeyed` on this store. */
  buildFreshGraphPreparedKeyed(...args: Parameters<Database["buildFreshGraphPreparedKeyed"]>): ReturnType<Database["buildFreshGraphPreparedKeyed"]> {
    return this.database.buildFreshGraphPreparedKeyed(...args);
  }

  /** `Database.buildFreshGraphPreparedKeyedWithPayloads` on this store. */
  buildFreshGraphPreparedKeyedWithPayloads(...args: Parameters<Database["buildFreshGraphPreparedKeyedWithPayloads"]>): ReturnType<Database["buildFreshGraphPreparedKeyedWithPayloads"]> {
    return this.database.buildFreshGraphPreparedKeyedWithPayloads(...args);
  }
}

/** A view of one bound store, of any kind. */
export type StoreView = ObjectStoreView | VectorStoreView | GraphStoreView;
