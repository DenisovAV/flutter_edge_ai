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
  identity: const {'name': 'e'},
  installedAt: DateTime.utc(2026, 12, 1, 8),
  files: [
    ManifestFile(
      path: 'e.tflite',
      role: 'model',
      required: true,
      source: {'type': 'network', 'url': 'https://h/e.tflite'},
      artifact: 'v2:3fa1c09be2d4417a/e.tflite',
      sizeBytes: 123,
      sha256:
          'abababababababababababababababababababababababababababababababab',
    ),
    ManifestFile(
      path: 'e__tok.model',
      role: 'tokenizer',
      required: true,
      source: {'type': 'asset', 'path': 'assets/tok.model'},
      artifact: 'v2:3fa1c09be2d4417a/e__tok.model',
      sizeBytes: 9,
    ),
  ],
  catalog: null,
);

void main() {
  // Windows' naming rules, whatever the host: what most refusals below
  // check. Off Windows the rule is the test at the end of 'grammar'.
  setUpAll(() => debugWindowsPaths = true);
  tearDownAll(() => debugWindowsPaths = null);

  test('round trip keeps every field, and the optional ones stay out '
      'when unset', () {
    final manifest = _manifest();
    final stored = classifyManifest(_id, manifest.encode());
    expect(stored, isA<OwnManifest>());
    final back = (stored as OwnManifest).manifest;
    expect(back.encode(), manifest.encode());
    final json = jsonDecode(manifest.encode()) as Map<String, dynamic>;
    expect(json['schema'], 1);
    expect(json['installedAt'], '2026-12-01T08:00:00.000Z');
    final tokenizer = (json['files'] as List)[1] as Map<String, dynamic>;
    expect(tokenizer.keys, isNot(contains('sha256')));
  });

  test('item 63: the value types cannot be changed through what they were '
      'built from or what they give out', () {
    final source = <String, Object?>{'type': 'network', 'url': 'https://h/e'};
    final identity = <String, Object?>{'name': 'e'};
    final file = ManifestFile(
      path: 'e.tflite',
      role: 'model',
      required: true,
      source: source,
      artifact: 'v2:3fa1c09be2d4417a/e.tflite',
      sizeBytes: 1,
    );
    final manifest = InstallationManifest(
      installationId: _id,
      role: 'embedding',
      displayName: 'e',
      state: InstallationState.installed,
      rev: 1,
      identity: identity,
      installedAt: DateTime.utc(2026),
      files: [file],
      catalog: null,
    );
    source['url'] = 'https://other/e';
    identity['name'] = 'other';
    expect(file.source['url'], 'https://h/e');
    expect(manifest.identity!['name'], 'e');
    expect(() => file.source['url'] = 'x', throwsUnsupportedError);
    expect(() => manifest.identity!['name'] = 'x', throwsUnsupportedError);
    final foreign = ForeignManifest(_id, '{}', artifacts: ['v2:a']);
    expect(() => foreign.artifacts.add('x'), throwsUnsupportedError);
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
        'v2:3fa1c09be2d4417a/e.tflite',
        'v2:3fa1c09be2d4417a/e__tok.model',
      ]);
      expect(stored.raw, raw);
    });

    test('an unknown role with the shared shape is foreign', () {
      const id = 'hologram:3fa1c09be2d4417a';
      final raw = jsonEncode({
        ...json(),
        'installationId': id,
        'role': 'hologram',
      });
      final stored = classifyManifest(id, raw);
      expect(stored, isA<ForeignManifest>());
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
                  'artifact': 'v2:3fa1c09be2d4417a/../x',
                },
              ],
            },
          ),
          (
            'a v2: key under another installation\'s id (item 61)',
            (j) => {
              ...j,
              'files': [
                {
                  ...(j['files'] as List).first as Map,
                  'artifact': 'v2:0123456789abcdef/e.tflite',
                },
              ],
            },
          ),
          ('a rev that is not an int', (j) => {...j, 'rev': '3'}),
          (
            'an unknown state of schema 1',
            (j) => {...j, 'state': 'installing'},
          ),
          // The listing's state, and one no release has (#975 panel F7).
          ('the state legacy', (j) => {...j, 'state': 'legacy'}),
          ('the state removing', (j) => {...j, 'state': 'removing'}),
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

    test('item 77: an app: key is a kind PR 1 does not read: the manifest '
        'is foreign, kept', () {
      final raw = jsonEncode({
        ...json(),
        'files': [
          {
            ...(json()['files'] as List).first as Map,
            'artifact': 'app:/data/user/0/dev.app/files/m.task',
          },
        ],
      });
      expect(classifyManifest(_id, raw), isA<ForeignManifest>());
    });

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

    test('item 60: a later schema is foreign on what protection needs only: '
        'its own rules for rev, paths, roles and kinds are its own', () {
      final raw = jsonEncode({
        ...json(),
        'schema': 2,
        'rev': '7',
        'role': 'hologram',
        'installationId': 'hologram:3fa1c09be2d4417a',
        'files': [
          {'path': '../elsewhere', 'artifact': 'v2:3fa1c09be2d4417a/../x'},
          {'artifact': 'blob:sha256/abc'},
        ],
      });
      final stored = classifyManifest('hologram:3fa1c09be2d4417a', raw);
      expect(stored, isA<ForeignManifest>());
      expect((stored as ForeignManifest).artifacts, [
        'v2:3fa1c09be2d4417a/../x',
        'blob:sha256/abc',
      ]);
    });

    for (final (name, mutate)
        in <(String, Map<String, dynamic> Function(Map<String, dynamic>))>[
          (
            'an id not of the id shape',
            (j) => {...j, 'installationId': 'embedding:XYZ'},
          ),
          ('an id whose prefix is not its role', (j) => {...j, 'role': 'stt'}),
          (
            'an artifact not of the <kind>:<value> form',
            (j) => {
              ...j,
              'files': [
                {'artifact': 'nokind'},
              ],
            },
          ),
          ('a schema that is not an int', (j) => {...j, 'schema': '2'}),
        ]) {
      test('item 60: corrupt, even at a later schema: $name', () {
        final raw = jsonEncode(mutate({...json(), 'schema': 2}));
        final id = (jsonDecode(raw) as Map)['installationId'] as String;
        expect(classifyManifest(id, raw), isA<CorruptManifest>());
      });
    }

    test('item 64: a negative size, a sha256 that is not 64 lowercase hex '
        'and a number written with a fraction or an exponent are corrupt', () {
      Map<String, dynamic> withFirst(Map<String, Object?> change) => {
        ...json(),
        'files': [
          {...(json()['files'] as List).first as Map, ...change},
        ],
      };
      for (final (field, value) in [
        ('sizeBytes', withFirst({'sizeBytes': -1})),
        ('sha256', withFirst({'sha256': 'AB' * 32})),
        ('sha256', withFirst({'sha256': 'ab'})),
      ]) {
        final stored = classifyManifest(_id, jsonEncode(value));
        expect(
          (stored as CorruptManifest).reason,
          'schema 1: files[0].$field',
          reason: '$value',
        );
      }
      // 1.0 is the int 1 under dart2js and a double on the VM: the text
      // decides, alike on every platform.
      for (final raw in [
        jsonEncode(json()).replaceFirst('"rev":3', '"rev":3.0'),
        jsonEncode(json()).replaceFirst('"rev":3', '"rev":3e0'),
      ]) {
        expect(raw, isNot(jsonEncode(json())));
        expect(classifyManifest(_id, raw), isA<CorruptManifest>(), reason: raw);
      }
      // A string may hold anything.
      expect(
        classifyManifest(
          _id,
          jsonEncode({...json(), 'displayName': '1.5e3 true'}),
        ),
        isA<OwnManifest>(),
      );
    });

    test('item 63: a corrupt manifest names the field that failed', () {
      for (final (field, mutate)
          in <(String, Map<String, dynamic> Function(Map<String, dynamic>))>[
            ('rev', (j) => {...j, 'rev': '3'}),
            ('state', (j) => {...j, 'state': 'installing'}),
            (
              'files[0].path (segment "..": "." or "..")',
              (j) => {
                ...j,
                'files': [
                  {...(j['files'] as List).first as Map, 'path': '../x'},
                ],
              },
            ),
            (
              'files[1].path (twice)',
              (j) => {
                ...j,
                'files': [
                  (j['files'] as List).first,
                  (j['files'] as List).first,
                ],
              },
            ),
          ]) {
        final stored = classifyManifest(_id, jsonEncode(mutate(json())));
        expect(
          (stored as CorruptManifest).reason,
          'schema 1: $field',
          reason: field,
        );
      }
    });

    test('item 68: a schema written 2.0 or 2e0 is corrupt on every '
        'platform (dart2js reads it as the int 2); a later schema\'s own '
        'fractions elsewhere stay its own', () {
      for (final written in ['2.0', '2e0', '2E0', '1.0']) {
        final raw = jsonEncode({
          ...json(),
          'schema': 2,
        }).replaceFirst('"schema":2', '"schema":$written');
        expect(raw, contains('"schema":$written'));
        expect(classifyManifest(_id, raw), isA<CorruptManifest>(), reason: raw);
      }
      final later = jsonEncode({...json(), 'schema': 2, 'weight': 0.5});
      expect(classifyManifest(_id, later), isA<ForeignManifest>());
    });

    test('item 69: a shape failure names its field', () {
      for (final (field, mutate)
          in <(String, Map<String, dynamic> Function(Map<String, dynamic>))>[
            ('schema', (j) => {...j, 'schema': '1'}),
            ('installationId', (j) => {...j, 'installationId': 'x'}),
            ('role', (j) => {...j, 'role': 7}),
            ('files', (j) => {...j, 'files': 'none'}),
            (
              'files[0].artifact',
              (j) => {
                ...j,
                'files': [
                  {'artifact': 'nokind'},
                ],
              },
            ),
          ]) {
        final raw = jsonEncode(mutate(json()));
        final stored = classifyManifest(_id, raw);
        expect(
          (stored as CorruptManifest).reason,
          'shape: $field',
          reason: field,
        );
      }
    });

    test('item 83: installedAt is the UTC Z form with milliseconds, so it '
        'reads back byte for byte on every compiler', () {
      for (final bad in [
        '2026-12-01T10:00:00.000+02:00',
        '2026-12-01T08:00:00.000',
        '2026-12-01',
        '2026-12-01T08:00:00Z',
        '2026-12-01T08:00:00.000123Z',
        '2026-13-01T08:00:00.000Z',
        '2026-12-01 08:00:00.000Z',
      ]) {
        final stored = classifyManifest(
          _id,
          jsonEncode({...json(), 'installedAt': bad}),
        );
        expect(stored, isA<CorruptManifest>(), reason: bad);
        expect(
          (stored as CorruptManifest).reason,
          startsWith('schema 1: installedAt ('),
          reason: bad,
        );
      }
      final good = jsonEncode(json());
      final own = classifyManifest(_id, good) as OwnManifest;
      expect(own.manifest.encode(), good);
    });

    test('item 83: a time with microseconds is written to the millisecond', () {
      final manifest = InstallationManifest(
        installationId: _id,
        role: 'embedding',
        displayName: 'e',
        state: InstallationState.installed,
        rev: 1,
        identity: null,
        installedAt: DateTime.utc(2026, 12, 1, 8, 0, 0, 1, 999),
        files: const [],
        catalog: null,
      );
      expect(manifest.toJson()['installedAt'], '2026-12-01T08:00:00.001Z');
    });

    test('item 72: a repeated top-level schema key is corrupt', () {
      final raw = jsonEncode(json()).replaceFirst('{', '{"schema":2,');
      expect(RegExp('"schema"').allMatches(raw), hasLength(2));
      expect(classifyManifest(_id, raw), isA<CorruptManifest>());
      // A schema key nested deeper is not the manifest's.
      final nested = jsonEncode({
        ...json(),
        'identity': {'schema': 9},
      });
      expect(classifyManifest(_id, nested), isA<OwnManifest>());
    });

    test('item 75: a schema key written with an escape is the same key', () {
      final escaped = jsonEncode(
        json(),
      ).replaceFirst('"schema":1', r'"sch\u0065ma":1');
      expect(escaped, contains(r'sch\u0065ma'));
      expect(classifyManifest(_id, escaped), isA<OwnManifest>());
      final twice = jsonEncode(json()).replaceFirst('{', r'{"sch\u0065ma":2,');
      expect(classifyManifest(_id, twice), isA<CorruptManifest>());
    });

    test('item 78: every number in schema 1 is an integer of at most 15 '
        'digits, on every compiler', () {
      for (final (from, to) in [
        ('"sizeBytes":123', '"sizeBytes":100000000000000000000'),
        ('"sizeBytes":123', '"sizeBytes":1000000000000000'),
        ('"rev":3', '"rev":3.0'),
        ('"identity":{"name":"e"}', '"identity":{"name":"e","t":1.0}'),
        ('"identity":{"name":"e"}', '"identity":{"name":"e","t":1e3}'),
        // item 84: the VM reads -0 as the int 0; no compiler may differ.
        ('"rev":3', '"rev":-0'),
        ('"identity":{"name":"e"}', '"identity":{"name":"e","t":-0}'),
      ]) {
        final raw = jsonEncode(json()).replaceFirst(from, to);
        expect(raw, contains(to));
        expect(classifyManifest(_id, raw), isA<CorruptManifest>(), reason: to);
      }
    });

    test('item 78: a double in identity or source is refused when the '
        'manifest is built', () {
      expect(
        () => InstallationManifest(
          installationId: _id,
          role: 'embedding',
          displayName: 'e',
          state: InstallationState.installed,
          rev: 1,
          identity: const {'t': 1.5},
          installedAt: DateTime.utc(2026),
          files: const [],
          catalog: null,
        ),
        throwsArgumentError,
      );
      expect(
        () => ManifestFile(
          path: 'e.tflite',
          role: 'model',
          required: true,
          source: const {
            'type': 'network',
            'n': [1.5],
          },
          artifact: 'v2:3fa1c09be2d4417a/e.tflite',
          sizeBytes: 1,
        ),
        throwsArgumentError,
      );
    });

    test('item 85: a number refusal names its key path, its token and why', () {
      for (final (from, to, reason) in [
        (
          '"sizeBytes":123',
          '"sizeBytes":100000000000000000000',
          'files[0].sizeBytes (100000000000000000000: more than 15 digits)',
        ),
        ('"rev":3', '"rev":3.0', "rev (3.0: has '.')"),
        ('"rev":3', '"rev":-0', 'rev (-0: is -0)'),
        (
          '"identity":{"name":"e"}',
          '"identity":{"name":"e","t":1e3}',
          "identity.t (1e3: has 'e')",
        ),
        (
          '"identity":{"name":"e"}',
          '"identity":{"name":"e","l":[1,2.5]}',
          "identity.l[1] (2.5: has '.')",
        ),
        (
          '"identity":{"name":"e"}',
          '"identity":{"name":"e","\\u0074":1.5}',
          "identity.t (1.5: has '.')",
        ),
      ]) {
        final raw = jsonEncode(json()).replaceFirst(from, to);
        expect(raw, contains(to));
        expect(
          (classifyManifest(_id, raw) as CorruptManifest).reason,
          'schema 1: $reason',
          reason: to,
        );
      }
    });

    test('item 85: a path or artifact refusal says why', () {
      Map<String, dynamic> withFirst(Map<String, Object?> change) => {
        ...json(),
        'files': [
          {...(json()['files'] as List).first as Map, ...change},
        ],
      };
      for (final (change, reason) in [
        ({'path': '../x'}, 'files[0].path (segment "..": "." or "..")'),
        (
          {'path': 'CON.json'},
          'files[0].path (segment "CON.json": reserved device name)',
        ),
        (
          {'path': 'a /b'},
          'files[0].path (segment "a ": trailing dot or space)',
        ),
        (
          {'path': 'a|b'},
          'files[0].path (segment "a|b": invalid character "|")',
        ),
        ({'path': '/x'}, 'files[0].path (absolute)'),
        (
          {'artifact': 'v2:3fa1c09be2d4417a/nul'},
          'files[0].artifact (path: segment "nul": reserved device name)',
        ),
        (
          {'artifact': 'v2:3FA1/x'},
          'files[0].artifact (no 16 hex installation digest)',
        ),
      ]) {
        expect(
          (classifyManifest(_id, jsonEncode(withFirst(change)))
                  as CorruptManifest)
              .reason,
          'schema 1: $reason',
          reason: '$change',
        );
      }
      expect(relativePathProblem('a/b.task'), isNull);
      expect(relativePathProblem(''), 'empty');
      expect(relativePathProblem(r'a\b'), 'a backslash');
      expect(relativePathProblem('a//b'), 'segment "": empty');
      expect(relativePathProblem('a\u0000b'), 'a control character U+0000');
    });

    test('item 86: control characters and CONIN\$/CONOUT\$ are refused', () {
      expect(relativePathProblem('a\u0001b'), 'a control character U+0001');
      expect(relativePathProblem('a\tb'), 'a control character U+0009');
      expect(relativePathProblem('a\u001fb'), 'a control character U+001F');
      expect(relativePathProblem('a\u0020b'), isNull);
      for (final device in [
        'CONIN\$',
        'conout\$',
        'CONIN\$.txt',
        'd/CONOUT\$',
      ]) {
        expect(
          relativePathProblem(device),
          endsWith('reserved device name'),
          reason: device,
        );
      }
      expect(relativePathProblem('CONIN'), isNull);
      expect(relativePathProblem('CONOUT\$x'), isNull);
    });

    test('item 85: an installedAt refusal says why', () {
      for (final (bad, why) in [
        ('2026-12-01T10:00:00.000+02:00', 'not UTC: an offset or a local time'),
        ('2026-12-01T08:00:00.000', 'not UTC: an offset or a local time'),
        ('2026-12-01', 'not a date and time'),
        ('2026-12-01 08:00:00.000Z', 'not a date and time'),
        ('2026-12-01T08:00:00Z', 'not to the millisecond'),
        ('2026-12-01T08:00:00.000123Z', 'not to the millisecond'),
        ('2026-13-01T08:00:00.000Z', 'not a real date'),
      ]) {
        expect(
          (classifyManifest(_id, jsonEncode({...json(), 'installedAt': bad}))
                  as CorruptManifest)
              .reason,
          'schema 1: installedAt ($why)',
          reason: bad,
        );
      }
    });

    test('item 85: the constructor refusal names the key path and applies '
        'the 15-digit cap', () {
      InstallationManifest withIdentity(Map<String, Object?> identity) =>
          InstallationManifest(
            installationId: _id,
            role: 'embedding',
            displayName: 'e',
            state: InstallationState.installed,
            rev: 1,
            identity: identity,
            installedAt: DateTime.utc(2026),
            files: const [],
            catalog: null,
          );
      expect(
        () => withIdentity(const {'big': 1000000000000000}),
        throwsA(
          isA<ArgumentError>()
              .having((e) => e.name, 'name', 'identity.big')
              .having((e) => e.message, 'message', 'more than 15 digits'),
        ),
      );
      expect(
        () => withIdentity(const {'big': -999999999999999}),
        returnsNormally,
      );
      expect(
        () => ManifestFile(
          path: 'e.tflite',
          role: 'model',
          required: true,
          source: const {
            'type': 'network',
            'n': [1, 1.5],
          },
          artifact: 'v2:3fa1c09be2d4417a/e.tflite',
          sizeBytes: 1,
        ),
        throwsA(
          isA<ArgumentError>()
              .having((e) => e.name, 'name', 'source.n[1]')
              .having(
                (e) => e.message,
                'message',
                'schema 1 holds integers only',
              ),
        ),
      );
    });

    test('item 87: an integral double in identity, per compiler: refused '
        'where it is a double, written as an integer where it is an int', () {
      InstallationManifest build() => InstallationManifest(
        installationId: _id,
        role: 'embedding',
        displayName: 'e',
        state: InstallationState.installed,
        rev: 1,
        identity: const {'t': 1.0},
        installedAt: DateTime.utc(2026),
        files: const [],
        catalog: null,
      );
      // dart2js: 1.0 is the int 1. The VM and dart2wasm: a double.
      if (identical(1.0, 1)) {
        final raw = build().encode();
        expect(raw, contains('"t":1}'));
        expect(classifyManifest(_id, raw), isA<OwnManifest>());
      } else {
        expect(
          build,
          throwsA(
            isA<ArgumentError>().having((e) => e.name, 'name', 'identity.t'),
          ),
        );
      }
    });

    test('item 73: a schema of more than 15 digits is corrupt (dart2js reads '
        'it as an int it cannot hold exactly)', () {
      for (final digits in ['1000000000000000', '100000000000000000000']) {
        final raw = jsonEncode({
          ...json(),
          'schema': 2,
        }).replaceFirst('"schema":2', '"schema":$digits');
        expect(classifyManifest(_id, raw), isA<CorruptManifest>(), reason: raw);
      }
      final fifteen = jsonEncode({
        ...json(),
        'schema': 2,
      }).replaceFirst('"schema":2', '"schema":100000000000000');
      expect(classifyManifest(_id, fifteen), isA<ForeignManifest>());
    });

    test('item 82: a schema written -0 is corrupt on every compiler', () {
      final raw = jsonEncode({
        ...json(),
        'schema': 7,
      }).replaceFirst('"schema":7', '"schema":-0');
      expect(classifyManifest(_id, raw), isA<CorruptManifest>());
    });

    test('item 82: the number scanner skips a string holding an escaped '
        'quote and digits', () {
      // Read as numbers, `1.5` and `2e3` would make the manifest corrupt;
      // and a scanner ending the string at the escaped quote would see them.
      final raw = jsonEncode({...json(), 'displayName': r'a\"1.5 "2e3'});
      expect(raw, contains(r'a\\\"1.5 \"2e3'));
      expect(classifyManifest(_id, raw), isA<OwnManifest>());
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
    test('off Windows a name Windows cannot hold is held (a manifest never '
        'leaves its device); what no platform holds is refused', () {
      debugWindowsPaths = false;
      addTearDown(() => debugWindowsPaths = true);
      for (final name in [
        'gemma:2b.litertlm',
        'a?b',
        'CON',
        'nul.txt',
        'trailing.',
        'dir/x|y',
      ]) {
        expect(relativePathProblem(name), isNull, reason: name);
      }
      for (final (bad, why) in [
        ('', 'empty'),
        ('/a', 'absolute'),
        (r'a\b', 'a backslash'),
        ('a\u0001b', 'a control character U+0001'),
        ('a/../b', 'segment "..": "." or ".."'),
        ('a//b', 'segment "": empty'),
      ]) {
        expect(relativePathProblem(bad), why, reason: bad);
      }
      debugWindowsPaths = true;
      expect(
        relativePathProblem('gemma:2b.litertlm'),
        'segment "gemma:2b.litertlm": invalid character ":"',
      );
    });

    test('safe relative paths', () {
      for (final good in [
        'a',
        'a/b.json',
        'dir/genai_config.json',
        // Names that only start like a device name (item 80).
        'CONFIG.json',
        'console.log',
        'com10.txt',
        'nul_x',
        'a.b',
      ]) {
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
        // Names Windows cannot hold (item 80).
        'a:b',
        'dir/a:b',
        for (final c in ['*', '?', '"', '<', '>', '|']) 'a${c}b',
        'CON',
        'con.txt',
        'dir/Nul',
        'AUX.json',
        'prn',
        'COM1',
        'lpt9.bin',
        'a.',
        'a ',
        'dir./b',
        'b /c',
      ]) {
        expect(isSafeRelativePath(bad), isFalse, reason: bad);
      }
    });

    test('artifact keys', () {
      for (final good in [
        'v2:0123456789abcdef/m.task',
        'v2:0123456789abcdef/dir/m.onnx',
      ]) {
        expect(isArtifactKey(good), isTrue, reason: good);
      }
      for (final bad in [
        'v2:notanid/m.task',
        'v2:0123456789abcdef/../m',
        // A role in a path segment: Windows refuses `:` there.
        'v2:inference:0123456789abcdef/m.task',
        // Kinds later PRs add (`app:` with PR 2c); this release reads none.
        'app:/data/m.task',
        'legacy:m.task',
        'cache:c|k',
        'opfs:m.task',
        'none:0123456789abcdef/m.task',
        'bundle:m.task',
        'zip:x',
        'v2:',
      ]) {
        expect(isArtifactKey(bad), isFalse, reason: bad);
      }
    });
  });

  group('ManifestStore', () {
    late InMemoryInstallStateStore state;
    late ManifestStore store;
    setUp(() {
      state = InMemoryInstallStateStore();
      store = ManifestStore(state);
    });

    test('stores each manifest under inst_<id>', () async {
      await store.put(_manifest());
      expect(state.snapshot.keys, ['inst_$_id']);
      expect(await store.read(_id), isA<OwnManifest>());
      await store.delete(_id);
      expect(await store.read(_id), isNull);
    });

    test('put refuses, before any write, a manifest that would read back '
        'as anything but its own', () async {
      final bad = InstallationManifest(
        installationId: _id,
        role: 'embedding',
        displayName: 'e',
        state: InstallationState.installed,
        rev: 1,
        identity: null,
        installedAt: DateTime.utc(2026),
        files: [
          ManifestFile(
            path: 'x.task',
            role: 'model',
            required: true,
            source: {'type': 'file', 'path': 'assets/x.task'},
            artifact: 'app:assets/x.task',
            sizeBytes: 1,
          ),
        ],
        catalog: null,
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

    test('item 85: put names why a manifest would not read back', () async {
      final bad = InstallationManifest(
        installationId: _id,
        role: 'embedding',
        displayName: 'e',
        state: InstallationState.installed,
        rev: 1,
        identity: null,
        installedAt: DateTime.utc(2026),
        files: [
          ManifestFile(
            path: 'CON',
            role: 'model',
            required: true,
            source: const {'type': 'network', 'url': 'https://h/c'},
            artifact: 'v2:3fa1c09be2d4417a/CON',
            sizeBytes: 1,
          ),
        ],
        catalog: null,
      );
      await expectLater(
        store.put(bad),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.message,
            'message',
            contains('files[0].path (segment "CON": reserved device name)'),
          ),
        ),
      );
      expect(state.snapshot, isEmpty);
    });

    test('item 60: put and delete refuse a key that holds a foreign '
        'manifest; it stays byte for byte', () async {
      final foreign = jsonEncode({
        ...jsonDecode(_manifest().encode()) as Map,
        'schema': 2,
      });
      await state.put('inst_$_id', foreign);
      await expectLater(store.put(_manifest()), throwsStateError);
      await expectLater(store.delete(_id), throwsStateError);
      expect(state.snapshot['inst_$_id'], foreign);
    });

    test('readAll classifies every manifest', () async {
      await store.put(_manifest());
      await state.put('inst_stt:0000000000000001', 'not json');
      await state.put(
        'inst_hologram:0000000000000002',
        jsonEncode({
          ...jsonDecode(_manifest(id: 'hologram:0000000000000002').encode())
              as Map,
          'role': 'hologram',
        }),
      );
      final all = await store.readAll();
      // By key: embedding, hologram, stt.
      expect(all, [
        isA<OwnManifest>(),
        isA<ForeignManifest>(),
        isA<CorruptManifest>(),
      ]);
    });
  });
}
