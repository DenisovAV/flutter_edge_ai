// flutter_edge_ai_any on a device: an AnySyncAccount, a location, and the
// AnyVectorStoreProvider through FlutterEdgeAiRag.open, over the app's own
// libany_shim (the Native Assets hook's archive, or a local
// native/any_shim/prebuilt/<target>/). One device, p2p off, a nodeconf
// whose nodes are unreachable: everything runs offline.
//
// Everything that can fail runs inside the test body (no setUp), so a
// failure is a failed test on every runner.
//
// Run: flutter test integration_test/any_vectors_test.dart -d <device>
//
// Every public type of flutter_edge_ai_any is @experimental.
// ignore_for_file: experimental_member_use
library;

import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_edge_ai_any/flutter_edge_ai_any.dart';
import 'package:flutter_edge_ai_rag/flutter_edge_ai_rag.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

/// A deterministic embedder: one dimension per keyword, normalized. Enough
/// to tell the documents apart without a model.
final class _KeywordEmbedder implements RagEmbedder {
  static const _words = ['rocket', 'bread', 'ocean', 'forest'];
  static final profile = EmbeddingProfile(
    id: 'any-device-keywords-v1',
    dimension: _words.length,
  );

  @override
  Future<EmbeddingProfile> resolveProfile() async => profile;

  @override
  Set<EmbeddingModality> get modalities => {EmbeddingModality.text};

  @override
  Future<List<double>> embedDocument(EmbeddingInput document) async =>
      _embed(document.text!);

  @override
  Future<List<double>> embedQuery(
    EmbeddingInput query, {
    required EmbeddingModality documentModality,
  }) async => _embed(query.text!);

  static List<double> _embed(String text) {
    final lower = text.toLowerCase();
    final v = [for (final w in _words) lower.contains(w) ? 1.0 : 0.0];
    final norm = math.sqrt(v.fold<double>(0, (s, x) => s + x * x));
    if (norm == 0) return List.filled(_words.length, 0.5);
    return [for (final x in v) x / norm];
  }
}

/// A nodeconf whose nodes are all unreachable (127.0.0.1:9), the one the
/// package's own tests use (native/any_shim/testdata/nodeconf-dead.yml).
const _deadNodeConf = '''
id: 64384a038e697b7fce2f447e
networkId: N4N1wDHFpFpovXBqdbq2TDXE9tXdXbtV1eTJFpKJW4YeaJqR
fileNetworkId: N94J2dKztjLWR3RM3nkmWg7Qp1KgCL49qKKgJ8XSyD3LpfBN
nodes:
- peerId: 12D3KooWKLCajM89S8unbt3tgGbRLgmiWnFZT3adn9A5pQciBSLa
  addresses:
  - 127.0.0.1:9
  types:
  - coordinator
- peerId: 12D3KooWKnXTtbveMDUFfeSqR5dt9a4JW66tZQXG7C7PdDh3vqGu
  addresses:
  - 127.0.0.1:9
  types:
  - tree
- peerId: 12D3KooWKgVN2kW8xw5Uvm2sLUnkeUNQYAvcWvF58maTzev7FjPi
  addresses:
  - 127.0.0.1:9
  types:
  - tree
- peerId: 12D3KooWCUPYuMnQhu9yREJgQyjcz8zWY83rZGmDLwb9YR6QkbZX
  addresses:
  - 127.0.0.1:9
  types:
  - tree
- peerId: 12D3KooWALugeH6MKUszcqczFTdHjL22YvGW3wsRDHkb6C2Pgtgk
  addresses:
  - 127.0.0.1:9
  types:
  - file
- peerId: 12D3KooWCZ6ECPTSNz5ibuVg2qNYfkV6VFDkAqDRXMJcDfBiMsMK
  addresses:
  - 127.0.0.1:9
  types:
  - fileV2
- peerId: 12D3KooWNT4hbNKXeFuDtdQ13ZbhQ1oJJ2AVWgAQVRrCj6Zb5wxk
  addresses:
  - 127.0.0.1:9
  types:
  - consensus
- peerId: 12D3KooWJBKizwWxARVadgUcpXa4TthFTtKJQYECGFFrfpqyZ3t9
  addresses:
  - 127.0.0.1:9
  types:
  - paymentProcessingNode
creationTime: '2023-04-13T20:29:23+02:00'
''';

final _schema = FilterSchema(
  fields: [FilterField(name: 'source', type: FilterFieldType.string)],
);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('one device: write, search, remove, reopen, delete location', (
    tester,
  ) async {
    final root = Directory(
      '${(await getApplicationSupportDirectory()).path}/'
      'any_it_${DateTime.now().microsecondsSinceEpoch}',
    );
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final mnemonic = await AnySyncAccount.newMnemonic();
    final deviceKey = await AnySyncAccount.newDeviceKey();
    Future<AnySyncAccount> openAccount() => AnySyncAccount.open(
      dataDirectory: '${root.path}/sdk',
      indexDirectory: '${root.path}/index',
      mnemonic: mnemonic,
      deviceKey: deviceKey,
      nodeConfYaml: _deadNodeConf,
      p2p: const AnySyncP2p.disabled(),
    );
    Future<RagIndex> openIndex(AnySyncAccount account, AnySyncLocation loc) =>
        FlutterEdgeAiRag(providers: [AnyVectorStoreProvider(account)]).open(
          spec: VectorStoreSpec(
            providerId: AnyVectorStoreProvider.providerId,
            location: loc.value,
            filterSchema: _schema,
            enableTextSearch: true,
          ),
          embedder: _KeywordEmbedder(),
        );

    // --- First open: a space, a location, documents.
    var account = await openAccount();
    // Closed even when an expect below fails (close is idempotent; the
    // closure closes whichever account the test holds last).
    addTearDown(() => account.close());
    final space = await account.createSpace('device-test');
    final loc = AnySyncLocation(spaceId: space.id, indexName: 'notes');
    var index = await openIndex(account, loc);
    // Disposes whichever index the test holds last (dispose is idempotent).
    addTearDown(() => index.dispose());

    await index.add(
      id: 'rocket',
      document: EmbeddingInput.text('A rocket burns fuel'),
      metadata: '{"source":"a.md"}',
    );
    await index.add(
      id: 'bread',
      document: EmbeddingInput.text('Sourdough bread needs a starter'),
      metadata: '{"source":"a.md"}',
    );
    await index.add(
      id: 'ocean',
      document: EmbeddingInput.text('The ocean is deep'),
      metadata: '{"source":"b.md"}',
    );
    await index.addVector(
      id: 'forest',
      embedding: [0, 0, 0, 1],
      content: 'An old forest',
      metadata: '{"source":"b.md"}',
    );

    var hits = await index.search(query: EmbeddingInput.text('rocket'));
    expect(hits.first.id, 'rocket');
    expect(hits.first.content, 'A rocket burns fuel');
    expect(hits.first.metadata, '{"source":"a.md"}');
    hits = await index.search(
      query: EmbeddingInput.text('ocean'),
      filter: Filter(
        must: [FieldEquals(key: 'source', value: 'a.md')],
      ),
      threshold: -1,
      topK: 10,
    );
    expect(hits.map((h) => h.id).toSet(), {'rocket', 'bread'});
    expect((await index.searchText(text: 'sourdough')).map((h) => h.id), [
      'bread',
    ]);
    final hybrid = await index.searchHybrid(text: 'forest');
    expect(hybrid.first.id, 'forest');

    var status = await account.locationStatus(loc);
    expect(status.documents, 4);
    expect(status.vectors, 4);
    expect(status.textOnly, 0);
    expect(status.firstPullPending, isFalse);
    expect(status.conflict, isNull);
    expect(status.lastFollowerError, isNull);
    final manifest = status.manifest;
    expect(manifest, isNotNull);
    expect(manifest!.textSearch, isTrue);
    expect(manifest.documents, EmbeddingModality.text);
    expect(manifest.profiles.map((p) => (p.id, p.dimension)), [
      (_KeywordEmbedder.profile.id, _KeywordEmbedder.profile.dimension),
    ]);
    expect(manifest.fields, [(name: 'source', type: 'string')]);

    // remove: gone from both legs.
    await index.remove(id: 'bread');
    expect(await index.searchText(text: 'sourdough'), isEmpty);
    hits = await index.search(
      query: EmbeddingInput.text('bread'),
      threshold: -1,
      topK: 10,
    );
    expect(hits.map((h) => h.id), isNot(contains('bread')));

    // The store does not implement removeWhere: refused, nothing removed.
    await expectLater(
      index.removeWhere(
        Filter(
          must: [FieldEquals(key: 'source', value: 'b.md')],
        ),
      ),
      throwsUnsupportedError,
    );
    expect((await index.stats()).documentCount, 3);

    await index.dispose();
    await account.close();

    // --- Reopen the same directories: the space and the rows are there.
    account = await openAccount();
    final spaces = await account.spaces();
    expect(spaces.spaces.map((s) => s.id), contains(space.id));
    index = await openIndex(account, loc);
    expect((await index.stats()).documentCount, 3);
    hits = await index.search(query: EmbeddingInput.text('ocean'));
    expect(hits.first.id, 'ocean');
    expect((await index.searchText(text: 'sourdough')), isEmpty);
    status = await account.locationStatus(loc);
    expect(status.documents, 3);
    expect(status.firstPullPending, isFalse);
    await index.dispose();

    // --- deleteLocation: everything this device has, then the manifest
    // and the local files. This device created the space and never met a
    // peer, so it counts as converged.
    final deletion = await account.deleteLocation(loc);
    // ignore: avoid_print — the counts are the run's record
    print('any_vectors_test: $deletion');
    expect(deletion.complete, isTrue, reason: '$deletion');
    expect(deletion.reachedPeer, isTrue, reason: '$deletion');
    expect(deletion.failed, 0, reason: '$deletion');
    expect(deletion.firstFailure, isNull);
    expect(deletion.notHere, 0, reason: '$deletion');
    // The three documents left and the manifest.
    expect(deletion.deleted, 4, reason: '$deletion');

    // Opening the location again starts empty (and publishes a new
    // manifest).
    index = await openIndex(account, loc);
    expect((await index.stats()).documentCount, 0);
    status = await account.locationStatus(loc);
    expect(status.documents, 0);
    expect(status.manifest, isNotNull, reason: 'the open published it again');
    expect(
      await index.search(
        query: EmbeddingInput.text('ocean'),
        threshold: -1,
        topK: 10,
      ),
      isEmpty,
    );
    await index.dispose();
    await account.close();
  }, timeout: const Timeout(Duration(minutes: 5)));
}
