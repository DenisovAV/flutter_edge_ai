// The imageGen role's spec and active identity record (install storage v2,
// PR 11; design 12.3).
import 'dart:convert';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/model_management/active_image_gen_identity.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const host = 'https://example.com';
  final checkpoint = ImageGenModelFile(
    source: ModelSource.network('$host/sd_turbo.gguf'),
    role: const ModelFileRole('checkpoint'),
  );
  final taesd = ImageGenModelFile(
    source: ModelSource.network('$host/taesd.gguf'),
  );

  group('ImageGenModelSpec', () {
    test('names at least one file', () {
      expect(
        () => ImageGenModelSpec(name: 'none', files: const []),
        throwsArgumentError,
      );
    });

    test('names each file once', () {
      expect(
        () => ImageGenModelSpec(name: 'twice', files: [checkpoint, checkpoint]),
        throwsArgumentError,
      );
    });

    test('a file\'s role is neither empty nor the reserved `auto`', () {
      for (final role in ['', ' ', 'auto']) {
        expect(
          () => ImageGenModelFile(
            source: ModelSource.network('$host/x.gguf'),
            role: ModelFileRole(role),
          ),
          // The role's own assert in debug builds, the spec's check in all.
          throwsA(anyOf(isA<ArgumentError>(), isA<AssertionError>())),
          reason: role,
        );
      }
    });

    test('keeps its files in order, with their roles', () {
      final spec = ImageGenModelSpec(name: 'sd', files: [checkpoint, taesd]);
      expect(spec.type, ModelManagementType.imageGen);
      expect(
        [for (final f in spec.files) f.filename],
        ['sd_turbo.gguf', 'taesd.gguf'],
      );
      expect(
        [for (final f in spec.files) f.role],
        [const ModelFileRole('checkpoint'), null],
      );
    });
  });

  group('ActiveImageGenIdentityRecord', () {
    final spec = ImageGenModelSpec(
      name: 'sd',
      files: [checkpoint, taesd],
      variantId: 'v',
      catalogName: 'c',
    );

    test('a model the 2.8 path installed records each file', () {
      final encoded = ActiveImageGenIdentityRecord.fromSpec(spec).encode();
      final record = ActiveImageGenIdentityRecord.tryDecode(encoded)!;
      expect(record.name, 'sd');
      expect(record.installationId, isNull);
      expect(record.variantId, 'v');
      expect(record.catalogName, 'c');
      expect(
        [for (final f in record.files) f.filename],
        ['sd_turbo.gguf', 'taesd.gguf'],
      );
      expect(
        [for (final f in record.files) f.source],
        [checkpoint.source, taesd.source],
      );
      expect(
        [for (final f in record.files) f.role],
        [const ModelFileRole('checkpoint'), null],
      );
    });

    test('an installation is recorded by its id alone', () {
      final encoded = ActiveImageGenIdentityRecord.fromSpec(
        spec,
        installationId: 'imageGen:0123456789abcdef',
      ).encode();
      expect(jsonDecode(encoded), isNot(contains('files')));
      final record = ActiveImageGenIdentityRecord.tryDecode(encoded)!;
      expect(record.installationId, 'imageGen:0123456789abcdef');
      expect(record.files, isEmpty);
    });

    for (final (why, value) in [
      ('not JSON', '{'),
      ('another schema', jsonEncode({'schemaVersion': 2, 'name': 'sd'})),
      ('no name', jsonEncode({'schemaVersion': 1, 'files': []})),
      (
        'neither an installation nor files',
        jsonEncode({'schemaVersion': 1, 'name': 'sd'}),
      ),
      (
        'an unsafe file name',
        jsonEncode({
          'schemaVersion': 1,
          'name': 'sd',
          'files': [
            {'filename': '../x', 'source': checkpoint.source.encode()},
          ],
        }),
      ),
      (
        'a source it cannot decode',
        jsonEncode({
          'schemaVersion': 1,
          'name': 'sd',
          'files': [
            {'filename': 'x.gguf', 'source': 'nonsense'},
          ],
        }),
      ),
    ]) {
      test('a record with $why is refused, saying why', () {
        final (:record, :rejection) = ActiveImageGenIdentityRecord.decode(
          value,
        );
        expect(record, isNull);
        expect(rejection, isNotNull);
      });
    }

    test('nothing stored is neither a record nor a rejection', () {
      final (:record, :rejection) = ActiveImageGenIdentityRecord.decode(null);
      expect(record, isNull);
      expect(rejection, isNull);
    });
  });
}
