import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/domain/web_storage_mode.dart';
import 'package:flutter_edge_ai/src/infrastructure/url_utils.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_download_service.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';

/// Deletes the bytes the web install of the file [id] from [source] stored:
/// its Cache API entry (`WebStorageMode.cacheApi`, and an asset or bundled
/// file in any mode that caches) and its OPFS file (a network file installed
/// under `WebStorageMode.streaming`). The OPFS file is looked for whatever
/// the page's mode is now: the records outlive a change of mode. Called by
/// an uninstall after the model reading the file is closed and before its
/// record is deleted, so a failure leaves the uninstall retryable; the
/// record may already be gone, when another model's uninstall kept the
/// bytes for this one.
///
/// Bytes stay when something still reads them: an installed file not in
/// [removing] (the file names this uninstall deletes) stored under the same
/// cache key, or one of [readers] (the active models this uninstall leaves
/// active) with a file of that name or cache key. Under
/// `WebStorageMode.none` nothing is stored, and nothing is deleted: a cache
/// entry such a page reads belongs to an install made in another mode.
Future<void> deleteWebStoredBytes(
  String id,
  ModelSource source, {
  required Set<String> removing,
  required Iterable<ModelSpec> readers,
}) async {
  final registry = ServiceRegistry.instance;
  if (registry.webStorageMode == WebStorageMode.none) return;
  final download = registry.downloadService;
  if (download is! WebDownloadService) return;

  final read = [for (final model in readers) ...model.files];
  if (read.any((file) => file.filename == id)) return;

  final key = _cacheKeyOf(source);
  if (key != null) {
    final shared =
        read.any((file) => _cacheKeyOf(file.source) == key) ||
        (await registry.modelRepository.listInstalled()).any(
          (other) =>
              !removing.contains(other.id) && _cacheKeyOf(other.source) == key,
        );
    if (!shared) await download.cacheService.deleteEntry(key);
  }

  // A streaming install keeps a network file in OPFS under its file name.
  if (source is NetworkSource) await _deleteOpfsFile(id);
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

@JS('navigator.storage')
external _StorageManager? get _storage;

extension type _StorageManager._(JSObject _) implements JSObject {
  external JSPromise<_Directory> getDirectory();
}

extension type _Directory._(JSObject _) implements JSObject {
  external JSPromise<JSAny?> removeEntry(JSString name);
}

/// Deletes [name] from the root of the page's OPFS, where
/// `opfs_helper.js` writes it, through OPFS itself rather than the helper,
/// which a page in another mode may not load and which reads every error as
/// "not there". Only a page that cannot have an OPFS file has none to
/// delete: one without `navigator.storage.getDirectory`, or one whose
/// `getDirectory()` rejects with SecurityError. The File System Standard
/// rejects with SecurityError exactly when it cannot obtain the context's
/// local storage bottle (https://fs.spec.whatwg.org/, `getDirectory()` step
/// 2): the user agent gives this context no storage, so no install in it
/// could have written there, and the records it reads are its own. No file
/// (NotFoundError) is no error either. Any other failure throws, so the
/// uninstall keeps the record and can be retried.
Future<void> _deleteOpfsFile(String name) async {
  final storage = _storage;
  if (storage == null || !storage.has('getDirectory')) return;
  final _Directory root;
  try {
    root = await storage.getDirectory().toDart;
  } catch (e) {
    if ('$e'.contains('SecurityError')) return;
    throw StateError('OPFS could not be opened to delete $name: $e');
  }
  try {
    await root.removeEntry(name.toJS).toDart;
  } catch (e) {
    if ('$e'.contains('NotFoundError')) return;
    throw StateError('The OPFS file $name could not be deleted: $e');
  }
}
