// Shared by the train-side harness suites. No setUp anywhere: every check runs
// inside a test body, so a failing precondition is a failing test.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_edge_ai/engine_io.dart';
import 'package:flutter_edge_ai_rag/flutter_edge_ai_rag.dart';
import 'package:flutter_edge_ai_sqlite/flutter_edge_ai_sqlite.dart';
import 'package:path/path.dart' as p;

/// The profile every harness store is bound to: the published side asks for
/// exactly this id and dimension, so only the document modality can make it
/// refuse.
final compatProfile = EmbeddingProfile(id: 'compat-v1', dimension: 4);

const compatDocuments = [
  ('doc-a', 'alpha', <double>[1, 0, 0, 0]),
  ('doc-b', 'beta', <double>[0, 1, 0, 0]),
];

/// One store the train writes: `(backend, name, documents, documentCount)`.
typedef CompatStore = ({
  String backend,
  String name,
  EmbeddingModality documents,
  int documentCount,
});

const List<CompatStore> compatStores = [
  (
    backend: 'sqlite',
    name: 'text',
    documents: EmbeddingModality.text,
    documentCount: 2,
  ),
  (
    backend: 'sqlite',
    name: 'image',
    documents: EmbeddingModality.image,
    documentCount: 2,
  ),
  (
    backend: 'sqlite',
    name: 'image_empty',
    documents: EmbeddingModality.image,
    documentCount: 0,
  ),
  (
    backend: 'sqlite',
    name: 'audio',
    documents: EmbeddingModality.audio,
    documentCount: 2,
  ),
  (
    backend: 'qdrant',
    name: 'text',
    documents: EmbeddingModality.text,
    documentCount: 2,
  ),
  (
    backend: 'qdrant',
    name: 'image',
    documents: EmbeddingModality.image,
    documentCount: 2,
  ),
  (
    backend: 'qdrant',
    name: 'image_empty',
    documents: EmbeddingModality.image,
    documentCount: 0,
  ),
  (
    backend: 'qdrant',
    name: 'audio',
    documents: EmbeddingModality.audio,
    documentCount: 2,
  ),
];

/// SQLite stores the train writes with a text index
/// (`VectorStoreSpec.enableTextSearch`), which the published releases then
/// write to without one: `edit` takes an upsert, a remove and an add, `clear`
/// a clear and a re-add of the same ids and count with new content.
const textSearchStores = ['edit', 'clear'];

String textSearchLocation(String root, String name) =>
    p.join(root, 'sqlite_text_search_$name.db');

/// Qdrant stores the train writes with a text index. The published release
/// (flutter_edge_ai_qdrant 2.0.1, engine 0.8) only reads `read` and writes to
/// `write`. The move to qdrant_edge 0.9 is one-way: after a published write,
/// the train must fail loudly on that store, not answer from it.
const qdrantDowngradeStores = ['read', 'write'];

String qdrantDowngradeLocation(String root, String name) =>
    p.join(root, 'qdrant_text_search_$name');

/// sqlite: a database file; qdrant: a directory.
String locationOf(String root, CompatStore store) => store.backend == 'sqlite'
    ? p.join(root, 'sqlite_${store.name}.db')
    : p.join(root, 'qdrant_${store.name}');

/// What the published side reads: one JSON object per store.
Map<String, Object> manifestEntry(String root, CompatStore store) => {
  'backend': store.backend,
  'name': store.name,
  'location': locationOf(root, store),
  'profileId': compatProfile.id,
  'dimension': compatProfile.dimension,
  'documents': store.documents.name,
  'documentCount': store.documentCount,
};

File manifestFile(String root) => File(p.join(root, 'manifest.json'));

void writeManifest(String root) => manifestFile(root).writeAsStringSync(
  const JsonEncoder.withIndent(
    '  ',
  ).convert([for (final store in compatStores) manifestEntry(root, store)]),
);

/// Points the train's SQLite store at the vec0 loadable its hook registers:
/// `$VEC0_DYLIB`, then this checkout's local
/// `packages/flutter_edge_ai_sqlite/native/sqlite_vec/prebuilt/`, then the
/// download cache, through core's `hostNativeLibraryCandidates` (the order
/// flutter_edge_ai_sqlite's hook/build.dart takes them in).
void useHostVec0() {
  final lib = hostNativeLibraryFileName('vec0');
  final host = hostNativeDirName();
  final candidates = hostNativeLibraryCandidates(
    libFileName: lib,
    envOverride: Platform.environment['VEC0_DYLIB'],
    cacheNamespace: 'sqlite_vec',
    relativePaths: [
      if (host != null)
        'packages/flutter_edge_ai_sqlite/native/sqlite_vec/prebuilt/$host/$lib',
    ],
  );
  final path = firstExistingPath(candidates);
  if (path == null) {
    throw StateError(
      'vec0 loadable not found; looked in ${candidates.join(', ')} '
      '(cwd: ${Directory.current.path}). Set VEC0_DYLIB.',
    );
  }
  final cache = hostNativeCacheBase();
  final env = Platform.environment['VEC0_DYLIB'];
  final fromEnv =
      env != null && env.isNotEmpty && File(env).absolute.path == path;
  if (!fromEnv && (cache == null || !path.startsWith(cache))) {
    // As the hook says when it bundles one: the release pin is bypassed.
    stderr.writeln('useHostVec0: using LOCAL prebuilt $path');
  }
  // ignore: invalid_use_of_visible_for_testing_member
  SqliteVectorStore.debugOverrideDylibPath = path;
}

String requireEnv(String name) {
  final value = Platform.environment[name];
  if (value == null || value.isEmpty) {
    throw StateError('Set $name (see tool/rag_store_compat/README.md).');
  }
  return value;
}
