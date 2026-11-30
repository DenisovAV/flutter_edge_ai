// The web shares SharedPreferencesModelRepository with native, and its
// cleanupStorage deletes nothing, so a foreign record (a later release's, see
// ModelInfo.isForeignRecord) needs to survive the repository: not loaded, not
// deleted, not rewritten.
@TestOn('browser')
library;

import 'dart:convert';

import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_model_repository.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const id = 'future-image.bin';
  final record = jsonEncode({
    'id': id,
    'source': {'type': 'network', 'url': 'https://example.com/$id'},
    'installedAt': '2026-12-01T10:00:00.000',
    'sizeBytes': 2048,
    'type': 'ModelType.imageGen',
    'hasLoraWeights': false,
  });

  late SharedPreferences prefs;
  late SharedPreferencesModelRepository repository;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    await prefs.setString('model_$id', record);
    await prefs.setString('model_index', jsonEncode([id]));
    repository = SharedPreferencesModelRepository();
  });

  test('is not loaded or listed, and stays stored and indexed', () async {
    expect(await repository.loadModel(id), isNull);
    expect(await repository.listInstalled(), isEmpty);
    expect(prefs.getString('model_$id'), record);
    expect(prefs.getString('model_index'), jsonEncode([id]));
    expect(await repository.listUnknownRecordFileNames(), contains(id));
    expect(await repository.isUnknownRecord(id), isTrue);
    // No model of this release to activate or restore.
    expect(await repository.isInstalled(id), isFalse);
  });

  test('a known type with an unknown source type is kept too', () async {
    final other = jsonEncode({
      'id': 'other.bin',
      'source': {'type': 'teleport'},
      'installedAt': '2026-12-01T10:00:00.000',
      'sizeBytes': 1,
      'type': 'ModelType.inference',
      'hasLoraWeights': false,
    });
    await prefs.setString('model_other.bin', other);
    await prefs.setString('model_index', jsonEncode([id, 'other.bin']));

    expect(await repository.loadModel('other.bin'), isNull);
    expect(prefs.getString('model_other.bin'), other);
    expect(await repository.isUnknownRecord('other.bin'), isTrue);
  });

  test('is neither rewritten nor deleted', () async {
    await expectLater(
      repository.saveModel(
        ModelInfo(
          id: id,
          source: ModelSource.network('https://example.com/other.bin'),
          installedAt: DateTime(2026),
          sizeBytes: 1,
          type: ModelType.inference,
          hasLoraWeights: false,
        ),
      ),
      throwsA(isA<StateError>()),
    );
    await repository.deleteModel(id);
    expect(prefs.getString('model_$id'), record);
  });
}
