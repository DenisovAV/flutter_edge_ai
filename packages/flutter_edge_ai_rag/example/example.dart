// ignore_for_file: avoid_print
import 'dart:math' as math;

import 'package:flutter_edge_ai_rag/flutter_edge_ai_rag.dart';

/// Registers a vector-store provider, opens a [RagIndex] with an embedder,
/// adds documents and searches them.
///
/// The store and the embedder are in-memory stand-ins, so the example needs
/// no model and no native code; it still runs under Flutter (`flutter test`
/// or an app), because `flutter_edge_ai` imports `dart:ui`.
///
/// In an app the provider comes from `flutter_edge_ai_sqlite`,
/// `flutter_edge_ai_qdrant` or `flutter_edge_ai_any`, and the embedder is
/// `FlutterEdgeAiActiveEmbedder.forActiveModel(namespace: ...)`: call
/// `FlutterEdgeAi.initialize(...)` with an embedding backend and install the
/// model with `FlutterEdgeAi.installEmbedder()` before `open`. The index
/// borrows the embedder, so dispose the index first.
Future<void> main() async {
  final rag = FlutterEdgeAiRag(providers: [_MemoryStoreProvider()]);

  final spec = VectorStoreSpec(providerId: 'memory', location: 'knowledge');
  if (!rag.canOpen(spec)) {
    throw UnsupportedError(
      'No provider can open "${spec.location}" with "${spec.providerId}"',
    );
  }

  final index = await rag.open(spec: spec, embedder: _WordHashEmbedder());
  try {
    await index.add(
      id: 'flutter',
      document: EmbeddingInput.text('Flutter builds apps for six platforms.'),
    );
    await index.add(
      id: 'gemma',
      document: EmbeddingInput.text('Gemma models run on the device.'),
    );

    final hits = await index.search(
      query: EmbeddingInput.text('Which models run on the device?'),
      topK: 1,
    );
    for (final hit in hits) {
      print('${hit.id}: ${hit.content} (${hit.similarity.toStringAsFixed(2)})');
    }
  } finally {
    await index.dispose();
  }
}

/// A toy embedder: each ASCII word (`[a-z0-9]+`) is hashed into one of
/// [_dimension] buckets and the counts are normalised. It only shows the
/// [RagEmbedder] contract; its vectors carry no meaning beyond shared words.
final class _WordHashEmbedder implements RagEmbedder {
  static const _dimension = 16;

  @override
  Future<EmbeddingProfile> resolveProfile() async =>
      EmbeddingProfile(id: 'example-word-hash-v1', dimension: _dimension);

  @override
  Set<EmbeddingModality> get modalities => const {EmbeddingModality.text};

  @override
  Future<List<double>> embedDocument(EmbeddingInput document) async =>
      _embed(document);

  @override
  Future<List<double>> embedQuery(
    EmbeddingInput query, {
    required EmbeddingModality documentModality,
  }) async => _embed(query);

  static List<double> _embed(EmbeddingInput input) {
    final text = input.text;
    if (text == null) {
      throw ArgumentError.value(input, 'input', 'this embedder reads text');
    }
    final vector = List<double>.filled(_dimension, 0);
    for (final word in text.toLowerCase().split(RegExp(r'[^a-z0-9]+'))) {
      if (word.isEmpty) continue;
      vector[_stableHash(word) % _dimension] += 1;
    }
    final norm = math.sqrt(vector.fold<double>(0, (sum, v) => sum + v * v));
    if (norm == 0) {
      // A zero vector would rank as a plausible hit for every query.
      throw ArgumentError.value(
        text,
        'input',
        'has no ASCII word, which is all this toy embedder reads',
      );
    }
    return [for (final v in vector) v / norm];
  }

  /// 32-bit FNV-1a over the code units, so a word lands in the same bucket on
  /// every run (unlike `String.hashCode`). The multiply by 0x01000193 is split
  /// into `x * 0x193 + (x << 24)` so no intermediate exceeds 2^53: on the web
  /// integers are doubles, and a full product would lose its low bits.
  static int _stableHash(String word) {
    var hash = 0x811c9dc5;
    for (final unit in word.codeUnits) {
      final x = hash ^ unit;
      hash = (x * 0x193 + ((x << 24) & 0xffffffff)) & 0xffffffff;
    }
    return hash;
  }
}

/// Hands out a fresh store on every open. Stores opened on one location share
/// that location's in-memory contents, as a real provider's stores share what
/// it keeps at that location.
final class _MemoryStoreProvider implements VectorStoreProvider {
  final Map<String, _Location> _locations = {};

  @override
  String get id => 'memory';

  @override
  String get name => 'In-memory example store';

  @override
  int get priority => 0;

  /// This store does not filter, so a spec that declares filter fields is
  /// refused here, at open, not at its first filtered search.
  @override
  bool canHandle(VectorStoreSpec spec) => spec.filterSchema.fields.isEmpty;

  @override
  Future<VectorStoreRepository> createStore(VectorStoreSpec spec) async =>
      _MemoryStore(_locations.putIfAbsent(spec.location, _Location.new));
}

/// What one location holds: its binding and its documents.
final class _Location {
  final Map<String, ({String content, List<double> vector, String? metadata})>
  documents = {};
  VectorStoreBinding? binding;
}

/// A brute-force cosine store. It persists nothing and supports no filters.
final class _MemoryStore extends VectorStoreRepository {
  _MemoryStore(this._location);

  final _Location _location;
  FilterSchema _schema = FilterSchema.empty;
  bool _initialized = false;

  @override
  bool get isInitialized => _initialized;

  @override
  FilterSchema get filterSchema => _schema;

  @override
  void configure(FilterSchema schema) => _schema = schema;

  @override
  Future<void> initialize(String location) async => _initialized = true;

  @override
  Future<VectorStoreBinding?> readBinding() async => _location.binding;

  @override
  Future<void> bind(VectorStoreBinding binding) async {
    final existing = _location.binding;
    if (existing != null && existing != binding) {
      throw VectorStoreException('This location is bound to $existing.');
    }
    _location.binding = binding;
  }

  @override
  Future<void> addDocument({
    required String id,
    required String content,
    required List<double> embedding,
    String? metadata,
  }) async => _location.documents[id] = (
    content: content,
    vector: List.unmodifiable(embedding),
    metadata: metadata,
  );

  @override
  Future<void> removeDocument({required String id}) async =>
      _location.documents.remove(id);

  @override
  Future<List<RetrievalResult>> searchSimilar({
    required List<double> queryEmbedding,
    required int topK,
    double threshold = 0.0,
    Filter? filter,
  }) async {
    if (filter != null) {
      throw UnsupportedError('The example store does not filter.');
    }
    final results =
        [
            for (final MapEntry(key: id, value: doc)
                in _location.documents.entries)
              RetrievalResult(
                id: id,
                content: doc.content,
                similarity: _cosine(queryEmbedding, doc.vector),
                metadata: doc.metadata,
              ),
          ].where((r) => r.similarity >= threshold).toList()
          ..sort((a, b) => b.similarity.compareTo(a.similarity));
    return results.take(topK).toList();
  }

  @override
  Future<VectorStoreStats> getStats() async => VectorStoreStats(
    documentCount: _location.documents.length,
    // The dimension of what is stored, not of the binding: the orchestrator
    // compares the two to detect a store written in another space.
    vectorDimension: _location.documents.values.firstOrNull?.vector.length ?? 0,
  );

  @override
  Future<void> clear() async => _location.documents.clear();

  @override
  Future<void> flush() async {}

  @override
  Future<void> close() async => _initialized = false;

  static double _cosine(List<double> a, List<double> b) {
    var dot = 0.0, normA = 0.0, normB = 0.0;
    for (var i = 0; i < a.length; i++) {
      dot += a[i] * b[i];
      normA += a[i] * a[i];
      normB += b[i] * b[i];
    }
    if (normA == 0 || normB == 0) return 0;
    return dot / math.sqrt(normA * normB);
  }
}
