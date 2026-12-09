import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/domain/web_storage_mode.dart';
import 'package:flutter_edge_ai/src/infrastructure/url_utils.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_download_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_file_system_service.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/web_location.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_cache_service.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart'
    show ModelInfo;

/// Deletes the bytes the web install of the file [id] from [source] stored.
/// When [id]'s record keeps where they are (B124), exactly that goes,
/// whatever the page's mode is now: its Cache API entry, or its OPFS file
/// (gone when not found; any other failure, a SecurityError included,
/// throws), or nothing. A record without one (2.8's, or a record already
/// gone) is searched for as before: its Cache API entry (`WebStorageMode.cacheApi`,
/// and an asset or bundled file in any mode that caches) and its OPFS file
/// (a network file installed under `WebStorageMode.streaming`), looked for
/// whatever the page's mode is now; a SecurityError there counts as no
/// OPFS file. Called by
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

  final records = registry.modelRepository;
  Future<bool> shared(String key) async {
    for (final file in read) {
      // Where the reader's bytes are: its record's location, else its
      // source's key.
      final record = await records.loadModel(file.filename);
      final readKey = record == null
          ? _cacheKeyOf(file.source)
          : _storedKeyOf(record);
      if (readKey == key) return true;
    }
    return (await records.listInstalled()).any(
      (other) => !removing.contains(other.id) && _storedKeyOf(other) == key,
    );
  }

  final record = await records.loadModel(id);
  if (_recordedLocationOf(record) case final location?) {
    switch (location) {
      case WebNoLocation():
        return;
      case WebOpfsLocation(:final name):
        await _deleteOpfsFile(name, recorded: true);
      case WebCacheLocation(:final cacheName, :final key):
        if (cacheName != WebCacheService.cacheName) {
          throw StateError(
            'The web uninstall of $id: its bytes are in the cache '
            '$cacheName, which this release does not keep.',
          );
        }
        if (!await shared(key)) await download.cacheService.deleteEntry(key);
    }
    return;
  }

  final key = _cacheKeyOf(source);
  if (key != null && !await shared(key)) {
    await download.cacheService.deleteEntry(key);
  }

  // A streaming install keeps a network file in OPFS under its file name.
  if (source is NetworkSource) await _deleteOpfsFile(id, recorded: false);
}

/// Where [record]'s install stored its bytes, when it keeps that; null for
/// no record or one without a location. A location this release does not
/// write throws [StateError]: the uninstall keeps the record.
WebLocation? _recordedLocationOf(ModelInfo? record) {
  final text = record?.webLocation;
  if (text == null) return null;
  try {
    return WebLocation.parse(text);
  } on FormatException {
    throw StateError(
      'The web record of ${record!.id} keeps a location this release does '
      'not know: $text',
    );
  }
}

/// The key in core's Cache API cache [record]'s bytes are stored under:
/// its recorded entry, none for another recorded location (another cache's
/// entry included), else its source's key.
String? _storedKeyOf(ModelInfo record) {
  final text = record.webLocation;
  if (text == null) return _cacheKeyOf(record.source);
  return switch (WebLocation.tryParse(text)) {
    WebCacheLocation(:final cacheName, :final key)
        when cacheName == WebCacheService.cacheName =>
      key,
    _ => null,
  };
}

/// Before a streaming install downloads [filename] from [source]: unless
/// the record under that name names this same source, deletes that record,
/// then the OPFS file under the name. The download keeps an OPFS file
/// already there (`isModelCached`), so it would otherwise take another
/// source's bytes, or the empty file a failed download leaves (the helper
/// writes through `createWritable`, whose swap file is dropped on failure,
/// and the file it created stays), for this source's. A record is written
/// only once its download completes, so a file no record names is no
/// completed install. The record goes first, so a delete that fails part-way
/// never leaves a record over a missing file, and a download that then fails
/// leaves the name uninstalled. A [cancelToken] already cancelled deletes
/// nothing. The Cache API keys its entries by URL, so a page that does not
/// stream downloads the new source anyway.
Future<void> clearReplacedWebOpfsFile(
  String filename,
  NetworkSource source, {
  CancelToken? cancelToken,
}) async {
  final registry = ServiceRegistry.instance;
  final download = registry.downloadService;
  if (registry.webStorageMode != WebStorageMode.streaming ||
      download is! WebDownloadService ||
      download.opfsService == null) {
    return;
  }
  final record = await registry.modelRepository.loadModel(filename);
  if (record?.source case NetworkSource(
    :final url,
  ) when UrlUtils.normalizeUrl(url) == UrlUtils.normalizeUrl(source.url)) {
    return;
  }
  cancelToken?.throwIfCancelled();
  if (record != null) await registry.modelRepository.deleteModel(filename);
  // The URL that named the old file goes with it.
  if (registry.fileSystemService case final WebFileSystemService files) {
    files.unregisterUrl(filename);
  }
  await _deleteOpfsFile(filename, recorded: false);
}

/// Before a web install stores [filename]'s bytes at [location]: when the
/// record under that name keeps its bytes elsewhere (installed in another
/// storage mode, or from another cache key), deletes that record, then
/// those bytes, unless another installed record stores its bytes there too.
/// The new install would otherwise put its record over the old one and
/// leave the old bytes with no record naming them. A record without a
/// location (2.8's) has its bytes searched for as its uninstall does: its
/// source's cache entry, and an OPFS file under the name of a network
/// source, unless the new install stores there itself (an OPFS file under
/// the name is [clearReplacedWebOpfsFile]'s).
///
/// Everything is checked before anything changes: a location this release
/// does not keep (another cache name) throws, and the record stays. The
/// record goes first, as [clearReplacedWebOpfsFile] does: a delete that
/// fails part-way never leaves a record over missing bytes, and an install
/// that then fails leaves the name uninstalled. A [cancelToken] already
/// cancelled deletes nothing.
Future<void> clearReplacedWebBytes(
  String filename,
  String location, {
  CancelToken? cancelToken,
}) async {
  final registry = ServiceRegistry.instance;
  final records = registry.modelRepository;
  final record = await records.loadModel(filename);
  if (record == null) return;
  final recorded = _recordedLocationOf(record);
  if (recorded?.encode() == location) return;
  // A 2.8 record under a name the new install streams into OPFS, with an
  // OPFS file there: that file may be this very source's, which the
  // download keeps, and [clearReplacedWebOpfsFile]
  // tells by the record's source; its record stays for that. With no file
  // there, the record's bytes can only be its cache entry, searched for
  // below.
  if (recorded == null &&
      location == WebOpfsLocation(filename).encode() &&
      await _opfsHoldsFile(filename)) {
    return;
  }

  // What goes: a cache key, and the OPFS file to look for or delete.
  final String? cacheKey;
  final String? opfsName;
  final bool opfsRecorded;
  switch (recorded) {
    case null:
      final key = _cacheKeyOf(record.source);
      cacheKey =
          key != null &&
              WebCacheLocation(WebCacheService.cacheName, key).encode() !=
                  location
          ? key
          : null;
      opfsName = record.source is NetworkSource ? filename : null;
      opfsRecorded = false;
    case WebNoLocation():
      (cacheKey, opfsName, opfsRecorded) = (null, null, false);
    case WebOpfsLocation(:final name):
      (cacheKey, opfsName, opfsRecorded) = (null, name, true);
    case WebCacheLocation(:final cacheName, :final key):
      if (cacheName != WebCacheService.cacheName) {
        throw StateError(
          'The installed $filename keeps its bytes in the cache $cacheName, '
          'which this release does not keep; uninstall it with the release '
          'that installed it.',
        );
      }
      (cacheKey, opfsName, opfsRecorded) = (key, null, false);
  }
  final download = registry.downloadService;
  if (cacheKey != null && download is! WebDownloadService) {
    throw StateError(
      'The replaced web install of $filename needs core\'s web download '
      'service, not ${download.runtimeType}.',
    );
  }

  cancelToken?.throwIfCancelled();
  await records.deleteModel(filename);
  if (registry.fileSystemService case final WebFileSystemService files) {
    files.unregisterUrl(filename);
  }
  if (cacheKey != null &&
      !(await records.listInstalled()).any(
        (other) => _storedKeyOf(other) == cacheKey,
      )) {
    await (download as WebDownloadService).cacheService.deleteEntry(cacheKey);
  }
  if (opfsName != null) {
    await _deleteOpfsFile(opfsName, recorded: opfsRecorded);
  }
}

/// Whether the root of the page's OPFS has the file [name]: false only
/// when it answers NotFoundError (or the page has no OPFS); any other
/// failure throws, so a lookup that cannot tell changes nothing.
Future<bool> _opfsHoldsFile(String name) async {
  final storage = _storage;
  if (storage == null || !storage.has('getDirectory')) return false;
  final opened = await _settle(storage.getDirectory());
  if (opened.error case final error?) {
    throw StateError('OPFS could not be opened to look for $name: $error');
  }
  final found = await _settle(
    (opened.value! as _Directory).getFileHandle(name.toJS),
  );
  if (found.error case final error?) {
    if (error.name == 'NotFoundError') return false;
    throw StateError('OPFS could not be read for $name: $error');
  }
  return true;
}

/// Whether another installed record than [id] stores its bytes under
/// [source]'s cache key: then an uninstall of [id] leaves them, and only
/// its record goes (two records naming one file, as for the app's own file
/// natively).
Future<bool> webStoredBytesSharedByAnother(
  String id,
  ModelSource source,
) async {
  final records = ServiceRegistry.instance.modelRepository;
  final record = await records.loadModel(id);
  final key = record == null ? _cacheKeyOf(source) : _storedKeyOf(record);
  if (key == null) return false;
  return (await records.listInstalled()).any(
    (other) => other.id != id && _storedKeyOf(other) == key,
  );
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
  external JSPromise<JSAny?> getFileHandle(JSString name);
}

/// Deletes [name] from the root of the page's OPFS, where
/// `opfs_helper.js` writes it, through OPFS itself rather than the helper,
/// which a page in another mode may not load and which reads every error as
/// "not there". The file is absent when the page has no
/// `navigator.storage.getDirectory`, or `removeEntry` answers NotFoundError;
/// also when `getDirectory()` rejects with SecurityError, unless the record
/// keeps this file as where its bytes are ([recorded]): then that throws,
/// as every other failure does, so the uninstall keeps the record and can be
/// retried.
///
/// A SecurityError is a storage-policy refusal for the whole context (a
/// private window, site data blocked, a sandboxed iframe), not a passing
/// failure: such a context cannot hold an OPFS file this page wrote. A
/// private window has storage of its own, and with site data blocked the
/// records core keeps in localStorage are unreadable too. This is read from
/// how browsers describe the refusal, not measured; Firefox and Safari were
/// not run. Recording where an install stored its bytes is left to the
/// install-storage design that follows.
Future<void> _deleteOpfsFile(String name, {required bool recorded}) async {
  final storage = _storage;
  if (storage == null || !storage.has('getDirectory')) return;
  final opened = await _settle(storage.getDirectory());
  if (opened.error case final error?) {
    if (error.name == 'SecurityError' && !recorded) return;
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
