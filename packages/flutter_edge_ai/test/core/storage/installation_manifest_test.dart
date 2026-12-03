// The manifest schema (design 4.4), the classifier of 4.7 (own, foreign,
// corrupt), the path and artifact-key grammar (4.2), and the manifest store
// over InstallStateStore (5.1).
//
// Run: flutter test test/core/storage/installation_manifest_test.dart

import 'dart:convert';

import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/storage/manifest_store.dart';
import 'package:flutter_test/flutter_test.dart';

const _id = 'embedding:3fa1c09be2d4417a';

InstallationManifest _manifest({
  String id = _id,
  InstallationState state = InstallationState.installed,
}) => InstallationManifest(
  installationId: id,
  role: id.substring(0, id.indexOf(':')),
  displayName: 'e',
  state: state,
  rev: 3,
  catalog: const CatalogPin(name: 'flutter_edge_ai_litertlm', variant: 'eg2'),
  identity: const {'name': 'e'},
  installedAt: DateTime.utc(2026, 12, 1, 8),
  files: const [
    ManifestFile(
      path: 'e.tflite',
      role: 'model',
      required: true,
      source: {'type': 'network', 'url': 'https://h/e.tflite'},
      artifact: 'legacy:e.tflite',
      sizeBytes: 123,
      sha256: 'ab',
      record: {
        'id': 'e.tflite',
        'source': {'type': 'network', 'url': 'https://h/e.tflite'},
        'installedAt': '2026-11-01T00:00:00.000Z',
        'sizeBytes': 123,
        'type': 'ModelType.embedding',
        'hasLoraWeights': false,
      },
    ),
    ManifestFile(
      path: 'e__tok.model',
      role: 'tokenizer',
      required: true,
      source: {'type': 'asset', 'path': 'assets/tok.model'},
      artifact: 'legacy:e__tok.model',
      sizeBytes: 9,
    ),
  ],
);

void main() {
  test('round trip keeps every field, and the optional ones stay out '
      'when unset', () {
    final manifest = _manifest();
    final stored = classifyManifest(_id, manifest.encode());
    expect(stored, isA<OwnManifest>());
    final back = (stored as OwnManifest).manifest;
    expect(back.encode(), manifest.encode());
    final json = jsonDecode(manifest.encode()) as Map<String, dynamic>;
    expect(json.keys, isNot(contains('publishedBy')));
    expect(json.keys, isNot(contains('ownsDirectory')));
    expect(json.keys, isNot(contains('legacyHolderFor')));
    expect(json['schema'], 1);
    expect(json['installedAt'], '2026-12-01T08:00:00.000Z');
    final tokenizer = (json['files'] as List)[1] as Map<String, dynamic>;
    expect(tokenizer.keys, isNot(contains('sha256')));
    expect(tokenizer.keys, isNot(contains('record')));
  });

  group('classifier', () {
    Map<String, dynamic> json() =>
        jsonDecode(_manifest().encode()) as Map<String, dynamic>;

    test('an unknown schema with the shared shape is foreign, with its '
        'artifacts', () {
      final raw = jsonEncode({...json(), 'schema': 2, 'newField': true});
      final stored = classifyManifest(_id, raw);
      expect(stored, isA<ForeignManifest>());
      expect((stored as ForeignManifest).artifacts, [
        'legacy:e.tflite',
        'legacy:e__tok.model',
      ]);
      expect(stored.raw, raw);
    });

    test('an unknown role with the shared shape is foreign', () {
      const id = 'decision:3fa1c09be2d4417a';
      final raw = jsonEncode({
        ...json(),
        'installationId': id,
        'role': 'decision',
        'ownsDirectory': 'laya',
      });
      final stored = classifyManifest(id, raw);
      expect(stored, isA<ForeignManifest>());
      expect((stored as ForeignManifest).ownsDirectory, 'laya');
    });

    for (final (name, mutate)
        in <(String, Map<String, dynamic> Function(Map<String, dynamic>))>[
          (
            'not stored under its own id',
            (j) => {...j, 'installationId': 'embedding:0000000000000000'},
          ),
          (
            'a path with ..',
            (j) => {
              ...j,
              'files': [
                {...(j['files'] as List).first as Map, 'path': '../x'},
              ],
            },
          ),
          (
            'an absolute path',
            (j) => {
              ...j,
              'files': [
                {...(j['files'] as List).first as Map, 'path': '/etc/x'},
              ],
            },
          ),
          (
            'an artifact key of no shape',
            (j) => {
              ...j,
              'files': [
                {...(j['files'] as List).first as Map, 'artifact': 'no key'},
              ],
            },
          ),
          (
            'a known kind breaking its grammar',
            (j) => {
              ...j,
              'files': [
                {
                  ...(j['files'] as List).first as Map,
                  'artifact': 'legacy:../x',
                },
              ],
            },
          ),
          (
            'a cache key whose escape is not UTF-8',
            (j) => {
              ...j,
              'files': [
                {
                  ...(j['files'] as List).first as Map,
                  'artifact': 'cache:c|%FF',
                },
              ],
            },
          ),
          ('a rev that is not an int', (j) => {...j, 'rev': '3'}),
          (
            'an unknown state of schema 1',
            (j) => {...j, 'state': 'installing'},
          ),
          (
            'two files at one path',
            (j) => {
              ...j,
              'files': [(j['files'] as List).first, (j['files'] as List).first],
            },
          ),
          ('an id of another role', (j) => {...j, 'role': 'stt'}),
        ]) {
      test('corrupt: $name', () {
        expect(
          classifyManifest(_id, jsonEncode(mutate(json()))),
          isA<CorruptManifest>(),
        );
      });
    }

    test('an artifact of a kind this release does not read keeps the '
        'manifest foreign, not corrupt', () {
      final raw = jsonEncode({
        ...json(),
        'files': [
          {
            ...(json()['files'] as List).first as Map,
            'artifact': 'blob:sha256/abc',
          },
        ],
      });
      expect(classifyManifest(_id, raw), isA<ForeignManifest>());
    });

    test('corrupt: a record image this release cannot read back', () {
      final file = Map<String, dynamic>.of(
        (json()['files'] as List).first as Map<String, dynamic>,
      );
      file['record'] = {'id': 'e.tflite', 'type': 'ModelType.embedding'};
      expect(
        classifyManifest(
          _id,
          jsonEncode({
            ...json(),
            'files': [file],
          }),
        ),
        isA<CorruptManifest>(),
      );
    });

    test('a schema-1 manifest whose record image is of a later release '
        '(source type future) is foreign, kept byte for byte', () {
      final file = Map<String, dynamic>.of(
        (json()['files'] as List).first as Map<String, dynamic>,
      );
      file['record'] = {
        ...file['record'] as Map<String, dynamic>,
        'source': {'type': 'future', 'blob': 'sha256/abc'},
      };
      final raw = jsonEncode({
        ...json(),
        'files': [file],
      });
      final stored = classifyManifest(_id, raw);
      expect(stored, isA<ForeignManifest>());
      expect(stored.raw, raw);
    });

    for (final schema in [0, -1]) {
      test('corrupt: schema $schema, which no release wrote', () {
        expect(
          classifyManifest(_id, jsonEncode({...json(), 'schema': schema})),
          isA<CorruptManifest>(),
        );
      });
    }

    test('corrupt: not JSON, not an object', () {
      expect(classifyManifest(_id, '{'), isA<CorruptManifest>());
      expect(classifyManifest(_id, '[]'), isA<CorruptManifest>());
    });
  });

  group('grammar', () {
    test('safe relative paths', () {
      for (final good in ['a', 'a/b.json', 'dir/genai_config.json']) {
        expect(isSafeRelativePath(good), isTrue, reason: good);
      }
      for (final bad in [
        '',
        '/a',
        'a//b',
        './a',
        'a/..',
        r'a\b',
        'C:/a',
        'a\u0000',
      ]) {
        expect(isSafeRelativePath(bad), isFalse, reason: bad);
      }
    });

    test('artifact keys', () {
      for (final good in [
        'v2:0123456789abcdef/m.task',
        'none:0123456789abcdef/m.task',
        r'app:\\server\share\m.task',
        r'app:\\?\C:\m.task',
        'cache:flutter_gemma_models|https%3A%2F%2Fh%2Fm.task%3Fa%3D1',
        'legacy:dir/m.onnx',
        'bundle:m.task',
        'app:/data/m.task',
        r'app:C:\Users\me\m.task',
        'app:https://host/m.task',
        'cache:flutter_gemma_models|https://h/m.task',
        'opfs:m.task',
      ]) {
        expect(isArtifactKey(good), isTrue, reason: good);
      }
      for (final bad in [
        'v2:notanid/m.task',
        'v2:0123456789abcdef/../m',
        // A role in a path segment: Windows refuses `:` there.
        'v2:inference:0123456789abcdef/m.task',
        'cache:c|a|b',
        // Not UTF-8 once decoded: FormatException, never a throw out of here.
        'cache:c|%FF',
        'legacy:/abs',
        'app:relative',
        'cache:nokey',
        'cache:|k',
        'zip:x',
        'legacy:',
      ]) {
        expect(isArtifactKey(bad), isFalse, reason: bad);
      }
    });
  });

  group('InstallStateManifestStore', () {
    late InMemoryInstallStateStore state;
    late InstallStateManifestStore store;
    setUp(() {
      state = InMemoryInstallStateStore();
      store = InstallStateManifestStore(state);
    });

    test(
      'stores each manifest under inst_<id>, the marker under store',
      () async {
        await store.put(_manifest());
        await store.writeMarker(const StoreMarker(schema: 1));
        expect(state.snapshot.keys, unorderedEquals(['inst_$_id', 'store']));
        expect(state.snapshot['store'], '{"schema":1}');
        expect((await store.readMarker())!.schema, 1);
        expect(await store.read(_id), isA<OwnManifest>());
        await store.delete(_id);
        expect(await store.read(_id), isNull);
      },
    );

    test('put refuses, before any write, a manifest that would read back '
        'as anything but its own', () async {
      final bad = InstallationManifest(
        installationId: _id,
        role: 'embedding',
        displayName: 'e',
        state: InstallationState.legacy,
        rev: 1,
        identity: null,
        installedAt: DateTime.utc(2026),
        files: const [
          ManifestFile(
            path: 'x.task',
            role: 'model',
            required: true,
            source: {'type': 'file', 'path': 'assets/x.task'},
            artifact: 'app:assets/x.task',
            sizeBytes: 1,
          ),
        ],
      );
      await expectLater(
        store.put(bad),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('x.task -> app:assets/x.task'),
          ),
        ),
      );
      expect(state.snapshot, isEmpty);
    });

    test('readAll classifies every manifest; deleteCorrupt removes only the '
        'value it read', () async {
      await store.put(_manifest());
      await state.put('inst_stt:0000000000000001', 'not json');
      await state.put(
        'inst_decision:0000000000000002',
        jsonEncode({
          ...jsonDecode(_manifest(id: 'decision:0000000000000002').encode())
              as Map,
          'role': 'decision',
        }),
      );
      final all = await store.readAll();
      expect(all.map((m) => m.runtimeType.toString()), [
        'ForeignManifest',
        'OwnManifest',
        'CorruptManifest',
      ]);
      final corrupt = all.whereType<CorruptManifest>().single;
      await state.put('inst_stt:0000000000000001', 'rewritten');
      await store.deleteCorrupt(corrupt);
      expect(await state.read('inst_stt:0000000000000001'), 'rewritten');
      await state.put('inst_stt:0000000000000001', 'not json');
      await store.deleteCorrupt(corrupt);
      expect(await state.read('inst_stt:0000000000000001'), isNull);
    });
  });
}
