import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';

/// In-memory implementation of ModelRepository
///
/// This repository stores model metadata in memory only.
/// Data is lost when:
/// - Dart VM restarts (hot restart in dev mode)
/// - Page reloads (production)
/// - Application terminates
///
/// Use cases:
/// - Web platform with enableCache=false (ephemeral models)
/// - Testing (fast, no I/O)
/// - Temporary model installations
///
/// Lifecycle:
/// - enableCache=false: metadata lives only during current session
/// - After reload: all metadata is lost, models must be re-downloaded
/// - Matches blob URL lifecycle (memory-only)
///
/// Platform: All platforms (but primarily for web with cache disabled)
class InMemoryModelRepository implements ModelRepository {
  final Map<String, ModelInfo> _models = {};

  @override
  Future<void> saveModel(ModelInfo info) async {
    if (info.id.isEmpty) {
      throw ArgumentError('Model ID cannot be empty');
    }
    edgeAiLog('[InMemoryModelRepository] 💾 Saving model: ${info.id}');
    _models[info.id] = info;
  }

  @override
  Future<ModelInfo?> loadModel(String id) async {
    if (id.isEmpty) {
      throw ArgumentError('Model ID cannot be empty');
    }
    final model = _models[id];
    edgeAiLog(
      '[InMemoryModelRepository] ${model != null ? "✅ Loaded" : "❌ Not found"}: $id',
    );
    return model;
  }

  @override
  Future<void> deleteModel(String id) async {
    if (id.isEmpty) {
      throw ArgumentError('Model ID cannot be empty');
    }
    final existed = _models.remove(id) != null;
    edgeAiLog(
      '[InMemoryModelRepository] ${existed ? "🗑️  Deleted" : "⚠️  Not found"}: $id',
    );
  }

  @override
  Future<List<ModelInfo>> listInstalled() async {
    final models = _models.values.toList();
    edgeAiLog(
      '[InMemoryModelRepository] 📋 Listing ${models.length} installed models',
    );
    return models;
  }

  /// Holds only [ModelInfo]s of this release, so no record of an unknown type.
  @override
  Future<List<String>> listUnknownRecordFileNames() async => const [];

  @override
  Future<List<String>> listUnknownRecordOwnedFileNames() async => const [];

  @override
  Future<bool> isUnknownRecord(String id) async => false;

  @override
  Future<bool> isInstalled(String id) async {
    if (id.isEmpty) {
      throw ArgumentError('Model ID cannot be empty');
    }
    final installed = _models.containsKey(id);
    edgeAiLog(
      '[InMemoryModelRepository] ${installed ? "✅" : "❌"} isInstalled($id): $installed',
    );
    return installed;
  }

  /// Clears all stored metadata
  ///
  /// Useful for testing or manual cleanup.
  /// Not part of ModelRepository interface.
  void clear() {
    final count = _models.length;
    _models.clear();
    edgeAiLog('[InMemoryModelRepository] 🧹 Cleared $count models from memory');
  }

  /// Gets the current number of installed models
  ///
  /// Useful for debugging or telemetry.
  /// Not part of ModelRepository interface.
  int get count => _models.length;
}
