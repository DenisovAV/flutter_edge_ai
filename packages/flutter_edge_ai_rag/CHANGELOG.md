## 1.3.2
- `RagIndex.add` and `search` refuse an `EmbeddingInput` with its own `visionTokensPerImage`.

## 1.3.1
- Require `flutter_edge_ai` ^2.5.5 (lower-bound fix).

## 1.3.0
- `RagIndex.removeWhere(filter)`: remove documents by metadata filter, returns the count (#860).

## 1.2.0
- Text and hybrid (RRF) search: `searchText`, `searchHybrid`, `VectorStoreSpec.enableTextSearch`.

## 1.1.2
- README: current package versions.

## 1.1.1
- README: image and audio indexes with FlutterEdgeAiActiveEmbedder.

## 1.1.0
- **Breaking:** `RagIndex.add`/`search` take `EmbeddingInput`; `VectorStoreSpec.documents` binds one modality.
- Require `flutter_edge_ai` ^2.3.0.

## 1.0.1
- README: storage packages at ^2.0.1; SQLite needs Flutter 3.47.

## 1.0.0
- Add pluggable RAG indexes with independent embedding and storage lifecycles.
