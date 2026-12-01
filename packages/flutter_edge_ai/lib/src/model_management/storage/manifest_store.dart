import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';

/// The manifests, over [InstallStateStore] (design 5.1).
abstract interface class InstallationManifestStore {
  /// Every stored manifest: own, foreign and corrupt.
  Future<List<StoredManifest>> readAll();

  Future<StoredManifest?> read(String installationId);

  /// Stores [manifest] in one write.
  Future<void> put(InstallationManifest manifest);

  Future<void> delete(String installationId);

  /// Removes [corrupt], only when it still holds the value it was read with.
  Future<void> deleteCorrupt(CorruptManifest corrupt);

  Future<StoreMarker?> readMarker();

  Future<void> writeMarker(StoreMarker marker);
}

/// [InstallationManifestStore] over an [InstallStateStore]: each manifest
/// under `inst_<installationId>`, the marker under `store`.
final class InstallStateManifestStore implements InstallationManifestStore {
  InstallStateManifestStore(this._store);

  final InstallStateStore _store;

  static const String _prefix = 'inst_';
  static const String _markerKey = 'store';

  static String _key(String installationId) => '$_prefix$installationId';

  @override
  Future<List<StoredManifest>> readAll() async {
    final entries = await _store.readPrefix(_prefix);
    final keys = entries.keys.toList()..sort();
    return [
      for (final key in keys)
        classifyManifest(key.substring(_prefix.length), entries[key]!),
    ];
  }

  @override
  Future<StoredManifest?> read(String installationId) async {
    final raw = await _store.read(_key(installationId));
    return raw == null ? null : classifyManifest(installationId, raw);
  }

  /// Refuses, before any write, a manifest this release would read back as
  /// anything but its own: a write that the next read deletes as corrupt
  /// and adopts again would loop.
  @override
  Future<void> put(InstallationManifest manifest) async {
    final raw = manifest.encode();
    final back = classifyManifest(manifest.installationId, raw);
    if (back is! OwnManifest) {
      throw ArgumentError.value(
        manifest.installationId,
        'manifest',
        'would not read back as a manifest of this release '
            '(${back is CorruptManifest ? back.reason : 'foreign'}); files '
            '${manifest.files.map((f) => '${f.path} -> ${f.artifact}').join(', ')}',
      );
    }
    await _store.put(_key(manifest.installationId), raw);
  }

  @override
  Future<void> delete(String installationId) =>
      _store.remove(_key(installationId));

  @override
  Future<void> deleteCorrupt(CorruptManifest corrupt) async {
    final key = _key(corrupt.installationId);
    if (await _store.read(key) == corrupt.raw) await _store.remove(key);
  }

  @override
  Future<StoreMarker?> readMarker() async =>
      StoreMarker.tryDecode(await _store.read(_markerKey));

  @override
  Future<void> writeMarker(StoreMarker marker) =>
      _store.put(_markerKey, marker.encode());
}
