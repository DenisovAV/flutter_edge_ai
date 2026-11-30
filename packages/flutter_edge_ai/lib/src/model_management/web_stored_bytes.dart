import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/domain/web_storage_mode.dart';
import 'package:flutter_edge_ai/src/infrastructure/url_utils.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_download_service.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';

/// Deletes the bytes the web install of [record] stored: its Cache API entry
/// (`WebStorageMode.cacheApi`, and an asset or bundled file in any mode that
/// caches) and its OPFS file (`WebStorageMode.streaming`). Called by an
/// uninstall after the model reading the file is closed and before
/// [record] is deleted, so a failure leaves the uninstall retryable.
///
/// Bytes stay when something still reads them: an installed file not in
/// [removing] (the record ids this uninstall deletes) stored under the same
/// cache key, or one of [readers] (the active models this uninstall leaves
/// active) with a file of that name or cache key. Under
/// `WebStorageMode.none` nothing is stored, and nothing is deleted: a cache
/// entry such a page reads belongs to an install made in another mode.
Future<void> deleteWebStoredBytes(
  ModelInfo record, {
  required Set<String> removing,
  required Iterable<ModelSpec> readers,
}) async {
  final registry = ServiceRegistry.instance;
  if (registry.webStorageMode == WebStorageMode.none) return;
  final download = registry.downloadService;
  if (download is! WebDownloadService) return;

  final read = [for (final model in readers) ...model.files];
  if (read.any((file) => file.filename == record.id)) return;

  final key = _cacheKeyOf(record.source);
  if (key != null) {
    final shared =
        read.any((file) => _cacheKeyOf(file.source) == key) ||
        (await registry.modelRepository.listInstalled()).any(
          (other) =>
              !removing.contains(other.id) && _cacheKeyOf(other.source) == key,
        );
    if (!shared) await download.cacheService.deleteEntry(key);
  }

  // A streaming install keeps a network file in OPFS under its record id.
  final opfs = download.opfsService;
  if (opfs == null || record.source is! NetworkSource) return;
  final stored = await opfs.isModelCached(record.id);
  // The analyzer reads the OPFS stub, whose methods return `Never`.
  // ignore: dead_code
  if (stored) await opfs.deleteModel(record.id);
}

/// The key a web install of [source] stores its bytes under in the Cache
/// API, as the source handlers pass it; null for a source that stores none
/// (a file the app serves itself).
String? _cacheKeyOf(ModelSource source) => switch (source) {
  NetworkSource(:final url) => UrlUtils.normalizeUrl(url),
  AssetSource(:final normalizedPath) => normalizedPath,
  BundledSource(:final resourceName) => resourceName,
  FileSource() => null,
};
