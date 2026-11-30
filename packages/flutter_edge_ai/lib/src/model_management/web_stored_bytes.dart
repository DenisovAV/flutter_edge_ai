import 'dart:async';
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
  // The web registry builds its source handlers on WebDownloadService, and
  // its initialize fails with any other; reaching here with another keeps
  // the record rather than deleting it with its bytes left behind.
  if (download is! WebDownloadService) {
    throw StateError(
      'The web uninstall of $id needs core\'s web download service, not '
      '${download.runtimeType}.',
    );
  }

  final read = [for (final model in readers) ...model.files];
  if (read.any((file) => file.filename == id)) return;

  final key = _cacheKeyOf(source);
  // Whether the Cache API held this file's own copy, read before it is
  // deleted: an entry no other installed file or reader uses, so a cacheApi
  // install of this file stored it. An entry under a shared key may be
  // another file's (the same URL installed under another name, in another
  // mode) and proves nothing about this one.
  var ownCacheEntry = false;
  if (key != null) {
    final shared =
        read.any((file) => _cacheKeyOf(file.source) == key) ||
        (await registry.modelRepository.listInstalled()).any(
          (other) =>
              !removing.contains(other.id) && _cacheKeyOf(other.source) == key,
        );
    if (!shared) {
      ownCacheEntry = await download.cacheService.hasEntry(key);
      await download.cacheService.deleteEntry(key);
    }
  }

  // A streaming install keeps a network file in OPFS under its file name.
  if (source is NetworkSource) {
    await _deleteOpfsFile(id, ownCacheEntry: ownCacheEntry);
  }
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
/// "not there". The file is absent when the page has no
/// `navigator.storage.getDirectory`, or `removeEntry` answers NotFoundError.
///
/// A SecurityError from `getDirectory()` is the user agent refusing the
/// context storage. It is "no file" only when [ownCacheEntry] (the Cache
/// API, read strictly in this uninstall, held this file's own copy): its
/// bytes came from a cacheApi install, and the Cache API answering shows
/// storage is not refused; OPFS alone is, as in a private window that
/// offers no OPFS. Any other SecurityError may follow a streaming install
/// that wrote the file before storage was refused, so it throws like every
/// other failure, and the uninstall keeps the record and can be retried.
/// Which storage held a file is not recorded, so a file whose URL another
/// installed file shares cannot be uninstalled on such a page until the
/// other goes: it throws, and nothing is orphaned.
Future<void> _deleteOpfsFile(String name, {required bool ownCacheEntry}) async {
  final storage = _storage;
  if (storage == null || !storage.has('getDirectory')) return;
  final opened = await _settle(storage.getDirectory());
  if (opened.error case final error?) {
    if (ownCacheEntry && error.name == 'SecurityError') return;
    throw StateError('OPFS could not be opened to delete $name: $error');
  }
  final removed = await _settle(
    (opened.value! as _Directory).removeEntry(name.toJS),
  );
  if (removed.error case final error?) {
    if (error.name == 'NotFoundError') return;
    throw StateError('The OPFS file $name could not be deleted: $error');
  }
}

/// A rejected promise's reason: a DOMException's `name` and `message`.
final class _Rejection {
  const _Rejection(this.name, this.message);
  final String? name;
  final String message;

  @override
  String toString() => name == null ? message : '$name: $message';
}

/// Waits for [promise] and returns its value or its rejection, read on the
/// JavaScript side: the reason's `name` is read as a property, the same
/// under dart2js and dart2wasm, rather than from how a caught error prints.
Future<({JSAny? value, _Rejection? error})> _settle(JSPromise<JSAny?> promise) {
  final done = Completer<({JSAny? value, _Rejection? error})>();
  promise.callMethod<JSAny?>(
    'then'.toJS,
    ((JSAny? value) => done.complete((value: value, error: null))).toJS,
    ((JSAny? reason) => done.complete((
      value: null,
      error: _rejectionOf(reason),
    ))).toJS,
  );
  return done.future;
}

_Rejection _rejectionOf(JSAny? reason) {
  if (reason == null || !reason.isA<JSObject>()) {
    return _Rejection(null, '${reason?.dartify()}');
  }
  final object = reason as JSObject;
  String? text(String key) {
    final value = object.getProperty<JSAny?>(key.toJS);
    return value != null && value.isA<JSString>()
        ? (value as JSString).toDart
        : null;
  }

  return _Rejection(text('name'), text('message') ?? '$reason');
}
