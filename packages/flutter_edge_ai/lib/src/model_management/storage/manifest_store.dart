import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';

/// The manifests, over an [InstallStateStore] (design 5.1): each manifest
/// under `inst_<installationId>`.
final class ManifestStore {
  ManifestStore(this._store);

  final InstallStateStore _store;

  static const String _prefix = 'inst_';

  static String _key(String installationId) => '$_prefix$installationId';

  /// Every stored manifest: own, foreign and corrupt.
  Future<List<StoredManifest>> readAll() async {
    final entries = await _store.readPrefix(_prefix);
    final keys = entries.keys.toList()..sort();
    return [
      for (final key in keys)
        classifyManifest(key.substring(_prefix.length), entries[key]!),
    ];
  }

  Future<StoredManifest?> read(String installationId) async {
    final raw = await _store.read(_key(installationId));
    return raw == null ? null : classifyManifest(installationId, raw);
  }

  /// Refuses, before any write, a manifest this release would read back as
  /// anything but its own (what it writes, it reads), and a key that holds a
  /// later release's manifest, which stays byte for byte (4.7).
  Future<void> put(InstallationManifest manifest) async {
    await _refuseForeign(manifest.installationId, 'put');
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

  /// Refuses a key that holds a later release's manifest, as [put] does.
  Future<void> delete(String installationId) async {
    await _refuseForeign(installationId, 'delete');
    await _store.remove(_key(installationId));
  }

  Future<void> _refuseForeign(String installationId, String operation) async {
    if (await read(installationId) is ForeignManifest) {
      throw StateError(
        'Cannot $operation $installationId: it holds a later release\'s '
        'manifest, which this release keeps as it is.',
      );
    }
  }
}
