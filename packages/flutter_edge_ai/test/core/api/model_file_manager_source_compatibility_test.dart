import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_file_manager_interface.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart' show FlutterEdgeAi;
import 'package:flutter_edge_ai/src/interface.dart' show FlutterEdgeAiPlugin;
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('legacy ModelFileManager implementer remains source-compatible', () {
    expect(_LegacyModelFileManager(), isA<ModelFileManager>());
  });

  test('openDecisionModel refuses a manager without the decision role', () {
    final previous = FlutterEdgeAiPlugin.instance;
    FlutterEdgeAiPlugin.instance = _Plugin(_LegacyModelFileManager());
    addTearDown(() => FlutterEdgeAiPlugin.instance = previous);

    expect(
      FlutterEdgeAi.openDecisionModel('any'),
      throwsA(
        isA<UnsupportedError>().having(
          (e) => e.message,
          'message',
          contains('The decision role needs core\'s model manager'),
        ),
      ),
    );
  });
}

/// A plugin whose model manager is a third party's.
final class _Plugin extends FlutterEdgeAiPlugin {
  _Plugin(this.modelManager);

  @override
  final ModelFileManager modelManager;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Compile fixture representing an existing third-party implementation.
///
/// Deliberately implements every [ModelFileManager] member. Adding a new member
/// to ModelFileManager makes this fixture fail at compile time.
final class _LegacyModelFileManager implements ModelFileManager {
  @override
  ModelSpec? get activeEmbeddingModel => null;

  @override
  ModelSpec? get activeInferenceModel => null;

  @override
  ModelSpec? get activeSttModel => null;

  @override
  ModelSpec? get activeTtsModel => null;

  @override
  Future<int> cleanupStorage() => throw UnimplementedError();

  @override
  Future<void> clearActiveEmbeddingIdentity() => throw UnimplementedError();

  @override
  Future<void> clearActiveInferenceIdentity() => throw UnimplementedError();

  @override
  Future<void> clearActiveSttIdentity() => throw UnimplementedError();

  @override
  Future<void> clearActiveTtsIdentity() => throw UnimplementedError();

  @override
  Future<void> clearModelCache() => throw UnimplementedError();

  @override
  Future<void> deleteModel(ModelSpec spec) => throw UnimplementedError();

  @override
  Future<void> downloadModel(ModelSpec spec, {String? token}) =>
      throw UnimplementedError();

  @override
  Stream<DownloadProgress> downloadModelWithProgress(
    ModelSpec spec, {
    String? token,
  }) => throw UnimplementedError();

  @override
  Future<void> ensureInitialized() => throw UnimplementedError();

  @override
  Future<void> ensureModelReadyFromSpec(ModelSpec spec) =>
      throw UnimplementedError();

  @override
  Future<Map<String, String>?> getModelFilePaths(ModelSpec spec) =>
      throw UnimplementedError();

  @override
  Future<List<OrphanedFileInfo>> getOrphanedFiles() =>
      throw UnimplementedError();

  @override
  Future<List<String>> getInstalledModels(ModelManagementType type) =>
      throw UnimplementedError();

  @override
  Future<StorageStats> getStorageInfo() => throw UnimplementedError();

  @override
  Future<Map<String, int>> getStorageStats() => throw UnimplementedError();

  @override
  Future<bool> isAnyModelInstalled(ModelManagementType type) =>
      throw UnimplementedError();

  @override
  Future<bool> isModelInstalled(ModelSpec spec) => throw UnimplementedError();

  @override
  Future<void> performCleanup() => throw UnimplementedError();

  @override
  Future<bool> validateModel(ModelSpec spec) => throw UnimplementedError();
}
