import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_edge_ai/src/infrastructure/checked_prefs_writes.dart';
import 'package:flutter_edge_ai/src/model_management/utils/local_file.dart'
    show bundledResourcesAreCopies;
import 'package:flutter_edge_ai/src/services/model_repository.dart';

/// Model repository using SharedPreferences for persistence
///
/// Features:
/// - Stores model metadata as JSON
/// - Key format: 'model_{modelId}'
/// - Index key: 'model_index' (list of all model IDs)
/// - Atomic operations with transaction-like updates
///
/// A foreign record — a later release's, see [ModelInfo.isForeignRecord] — is
/// kept as it is: [loadModel] returns null for it and [listInstalled] leaves
/// it out, but it stays stored and indexed, [saveModel] refuses to replace it
/// and [deleteModel] leaves it, and [listUnknownRecordFileNames] names its
/// files so cleanup keeps them. Only a corrupt record (see [loadModel]) is
/// removed.
class SharedPreferencesModelRepository implements ModelRepository {
  static const String _keyPrefix = 'model_';
  static const String _indexKey = 'model_index';

  final Future<SharedPreferences> Function() _prefsProvider;

  SharedPreferencesModelRepository({
    Future<SharedPreferences> Function()? prefsProvider,
  }) : _prefsProvider = prefsProvider ?? SharedPreferences.getInstance;

  @override
  Future<void> saveModel(ModelInfo info) async {
    final prefs = await _prefsProvider();

    // Save model metadata
    final key = _makeKey(info.id);
    final existing = _foreignRecord(info.id, prefs.getString(key));
    if (existing != null) {
      throw StateError(
        '${info.id} is recorded by a later release as ${existing['type']}; '
        'this release does not replace that record.',
      );
    }
    final json = jsonEncode(info.toJson());
    await checkedSetString(prefs, key, json);

    // Update index
    await _addToIndex(prefs, info.id);
  }

  @override
  Future<ModelInfo?> loadModel(String id) async {
    final prefs = await _prefsProvider();
    final key = _makeKey(id);
    final json = prefs.getString(key);

    if (json == null) return null;

    try {
      final map = jsonDecode(json) as Map<String, dynamic>;
      return ModelInfo.fromJson(map);
    } catch (e) {
      // A later release's record: not a model of this release, and not ours
      // to delete.
      if (_foreignRecord(id, json) != null) return null;
      // Corrupt: not JSON, not an object, an `id` that is not its key, a
      // field of the shape every record shares missing or of the wrong type
      // (whatever its type), or a known type and source that fail to read.
      // Remove it.
      await checkedRemove(prefs, key);
      await _removeFromIndex(prefs, id);
      return null;
    }
  }

  @override
  Future<void> deleteModel(String id) async {
    final prefs = await _prefsProvider();
    final key = _makeKey(id);

    // A later release's record stays: this release cannot have installed it.
    if (_foreignRecord(id, prefs.getString(key)) != null) return;

    await checkedRemove(prefs, key);
    await _removeFromIndex(prefs, id);
  }

  @override
  Future<List<ModelInfo>> listInstalled() async {
    final prefs = await _prefsProvider();
    final index = await _getIndex(prefs);

    final models = <ModelInfo>[];
    for (final id in index) {
      final model = await loadModel(id);
      if (model != null) {
        models.add(model);
      }
    }

    return models;
  }

  @override
  Future<bool> isInstalled(String id) async {
    final prefs = await _prefsProvider();
    final json = prefs.getString(_makeKey(id));
    // A later release's record is no model this release can activate: an
    // activation or a restore that asked would open its file.
    return json != null && _foreignRecord(id, json) == null;
  }

  @override
  Future<List<String>> listUnknownRecordFileNames() async {
    final prefs = await _prefsProvider();
    final names = <String>{};
    for (final id in await _getIndex(prefs)) {
      final record = _foreignRecord(id, prefs.getString(_makeKey(id)));
      if (record == null) continue;
      names.add(id);
      _collectNames(record, names);
    }
    return names.toList();
  }

  @override
  Future<List<String>> listUnknownRecordOwnedFileNames() async {
    final prefs = await _prefsProvider();
    final names = <String>{};
    for (final id in await _getIndex(prefs)) {
      final record = _foreignRecord(id, prefs.getString(_makeKey(id)));
      if (record == null) continue;
      names.add(id);
      switch (record['source']) {
        case {'type': 'file', 'path': final String file}:
          names.add(file);
        // Android reads a bundled source's copy at <storage>/<resourceName>;
        // the iOS bundle is read in place and owns nothing in storage.
        case {'type': 'bundled', 'resourceName': final String resource}
            when bundledResourcesAreCopies:
          names.add(resource);
        // A source type this release does not know may read a file under a
        // field of its own: every string in it but its type is owned.
        case {'type': final String type} && final Map<String, dynamic> source
            when !ModelInfo.isKnownSourceType(type):
          for (final MapEntry(:key, :value) in source.entries) {
            if (key != 'type') _collectNames(value, names);
          }
      }
    }
    return names.toList();
  }

  @override
  Future<bool> isUnknownRecord(String id) async {
    final prefs = await _prefsProvider();
    return _foreignRecord(id, prefs.getString(_makeKey(id))) != null;
  }

  /// The decoded record when [json], stored under [id], is foreign
  /// ([ModelInfo.isForeignRecord]); else null (no record, one of this
  /// release, or corrupt).
  static Map<String, dynamic>? _foreignRecord(String id, String? json) {
    if (json == null) return null;
    try {
      final decoded = jsonDecode(json);
      if (decoded is Map<String, dynamic> &&
          ModelInfo.isForeignRecord(decoded, id)) {
        return decoded;
      }
    } on FormatException {
      // Not JSON: corrupt, not foreign.
    }
    return null;
  }

  /// Adds every non-empty string in [value], at any depth and as written: a
  /// later release may name its files in fields this release has never seen,
  /// and a name inside a directory (`model/future.bin`) must keep its
  /// directory.
  static void _collectNames(Object? value, Set<String> names) {
    switch (value) {
      case String():
        if (value.isNotEmpty) names.add(value);
      case Map():
        for (final v in value.values) {
          _collectNames(v, names);
        }
      case List():
        for (final v in value) {
          _collectNames(v, names);
        }
    }
  }

  /// Creates storage key for model ID
  String _makeKey(String id) => '$_keyPrefix$id';

  /// Gets list of all model IDs from index
  Future<List<String>> _getIndex(SharedPreferences prefs) async {
    final json = prefs.getString(_indexKey);
    if (json == null) return [];

    try {
      final list = jsonDecode(json) as List<dynamic>;
      return list.cast<String>();
    } catch (e) {
      // Corrupted index, reset
      await checkedRemove(prefs, _indexKey);
      return [];
    }
  }

  /// Adds model ID to index
  Future<void> _addToIndex(SharedPreferences prefs, String id) async {
    final index = await _getIndex(prefs);

    if (!index.contains(id)) {
      index.add(id);
      final json = jsonEncode(index);
      await checkedSetString(prefs, _indexKey, json);
    }
  }

  /// Removes model ID from index
  Future<void> _removeFromIndex(SharedPreferences prefs, String id) async {
    final index = await _getIndex(prefs);

    if (index.remove(id)) {
      final json = jsonEncode(index);
      await checkedSetString(prefs, _indexKey, json);
    }
  }
}
