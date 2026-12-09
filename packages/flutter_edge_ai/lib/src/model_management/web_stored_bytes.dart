import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_edge_ai/flutter_edge_ai.dart'
    show FlutterEdgeAiPlugin, ModelFile;
import 'package:flutter_edge_ai/src/api/install_expectations.dart'
    show activeModelsOf;
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/lifecycle/web_locks.dart'
    show WebLockHold, acquireWebLock, webLocksAvailable;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/domain/web_storage_mode.dart';
import 'package:flutter_edge_ai/src/infrastructure/url_utils.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_download_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_file_system_service.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/web_location.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart'
    show ModelInfo, ModelRepository;
import 'package:flutter_edge_ai/src/infrastructure/web_cache_service.dart';

/// Deletes the bytes the web install of the file [id] from [source] stored
/// ([_ownedBytesOf]): what [id]'s record says it stored (B124), whatever
/// the page's mode is now, or for a record without a location (2.8's, or a
/// record already gone) what #909's search finds. Called by an uninstall
/// after the model reading the file is closed and before its record is
/// deleted, so a failure leaves the uninstall retryable; the record may
/// already be gone, when another model's uninstall kept the bytes for this
/// one.
///
/// A cache entry stays while something else uses it ([_cacheKeyInUse]): an
/// installed file not in [removing] (the file names this uninstall
/// deletes), or one of [readers] (the active models this uninstall leaves
/// active). Nothing goes when a reader reads [id] itself.
Future<void> deleteWebStoredBytes(
  String id,
  ModelSource source, {
  required Set<String> removing,
  required Iterable<ModelSpec> readers,
}) async {
  final registry = ServiceRegistry.instance;
  // A page that stores nothing keeps its records in memory (the registry's
  // in-memory repository), so it sees only records of its own, which name
  // nothing stored: there is nothing to delete.
  if (registry.webStorageMode == WebStorageMode.none) return;
  final download = _webDownloadFor('the web uninstall of $id');

  final read = [for (final model in readers) ...model.files];
  if (read.any((file) => file.filename == id)) return;

  final record = await registry.modelRepository.loadModel(id);
  final owned = _ownedBytesOf(
    id,
    record?.source ?? source,
    record?.webLocation,
    next: 'uninstall it with the release that installed it',
  );
  if (owned.cacheKey case final key?
      when !await _cacheKeyInUse(key, except: removing, readFiles: read)) {
    await _unlessBeingStored(
      _cacheLockName(key),
      () => download.cacheService.deleteEntry(key),
    );
  }
  if (owned.opfsName case final name?) {
    await _unlessBeingStored(_opfsLockName(name), () async {
      await _deleteOpfsFile(name, recorded: owned.recorded);
      return true;
    });
  }
}

/// What the install of the file [id] from [source] stored, by its record's
/// [webLocation] (B124), else by #909's search: its source's entry in
/// core's Cache API cache ([_cacheKeyOf]), and for a network source an
/// OPFS file under [id] (a root file name), looked for whatever the page's
/// mode is now.
/// [recorded] when the location says so: then an OPFS refusal is no proof
/// the file is gone.
///
/// One rule for an uninstall, a replacement and the shared-bytes question.
/// A location this release does not keep (another cache, text it does not
/// write) throws [StateError], whose message ends with [next], before
/// anything changes.
({String? cacheKey, String? opfsName, bool recorded}) _ownedBytesOf(
  String id,
  ModelSource source,
  String? webLocation, {
  required String next,
}) {
  if (webLocation == null) {
    return (
      cacheKey: _cacheKeyOf(source),
      // An OPFS root file only: a name with a `/` (a directory model's
      // file) can never have been streamed there.
      opfsName: source is NetworkSource && !id.contains('/') ? id : null,
      recorded: false,
    );
  }
  final WebLocation location;
  try {
    location = WebLocation.parse(webLocation);
  } on FormatException {
    throw StateError(
      'The web record of $id keeps a location this release does not know '
      '($webLocation); $next.',
    );
  }
  return switch (location) {
    WebNoLocation() => (cacheKey: null, opfsName: null, recorded: true),
    WebOpfsLocation(:final name) => (
      cacheKey: null,
      opfsName: name,
      recorded: true,
    ),
    WebCacheLocation(:final cacheName, :final key)
        when cacheName == WebCacheService.cacheName =>
      (cacheKey: key, opfsName: null, recorded: true),
    WebCacheLocation(:final cacheName) => throw StateError(
      'The web record of $id keeps its bytes in the cache $cacheName, which '
      'this release does not keep; $next.',
    ),
  };
}

/// Whether [key] in core's Cache API cache is used by something else than
/// the records named in [except]: a file of [readFiles] (active models),
/// by its record's location, else by its source; an installed record; or a
/// later release's record that mentions it (its source or location; such a
/// record is not listed, and this release keeps what it names). A record
/// whose location this release cannot read may store anywhere, so it counts
/// as using [key]: bytes stay rather than going from under it.
Future<bool> _cacheKeyInUse(
  String key, {
  required Set<String> except,
  required Iterable<ModelFile> readFiles,
}) async {
  final records = ServiceRegistry.instance.modelRepository;
  for (final name in await records.listUnknownRecordFileNames()) {
    if (name == key || UrlUtils.normalizeUrl(name) == key) return true;
    // Its recorded location, in the form this release writes.
    if (WebLocation.tryParse(name) case WebCacheLocation(
      :final cacheName,
      key: final stored,
    ) when cacheName == WebCacheService.cacheName && stored == key) {
      return true;
    }
  }
  for (final file in readFiles) {
    final record = await records.loadModel(file.filename);
    if (_storesUnder(record?.webLocation, record?.source ?? file.source, key)) {
      return true;
    }
  }
  return (await records.listInstalled()).any(
    (other) =>
        !except.contains(other.id) &&
        _storesUnder(other.webLocation, other.source, key),
  );
}

/// Whether a record with [webLocation] (null: its [source]'s search) may
/// store its bytes under [key] in core's cache.
bool _storesUnder(String? webLocation, ModelSource source, String key) {
  if (webLocation == null) return _cacheKeyOf(source) == key;
  return switch (WebLocation.tryParse(webLocation)) {
    null => true,
    WebCacheLocation(:final cacheName, key: final stored) =>
      cacheName == WebCacheService.cacheName && stored == key,
    _ => false,
  };
}

/// Core's web download service, which the web registry always builds;
/// another one throws [StateError] naming [what], before anything changes.
WebDownloadService _webDownloadFor(String what) {
  final download = ServiceRegistry.instance.downloadService;
  if (download is! WebDownloadService) {
    throw StateError(
      '$what needs core\'s web download service, not '
      '${download.runtimeType}.',
    );
  }
  return download;
}

/// Before a streaming install downloads [filename] from [source]: unless
/// the record under that name names this same source, deletes that record,
/// then the OPFS file under the name. The download keeps an OPFS file
/// already there (`isModelCached`), so it would otherwise take another
/// source's bytes, or the empty file a failed download leaves (the helper
/// writes through `createWritable`, whose swap file is dropped on failure,
/// and the file it created stays), for this source's. A record is written
/// only once its download completes, so a file no record names is no
/// completed install. For a record without a location (2.8's) the record
/// goes first, so a delete that fails part-way never leaves a record over a
/// missing file; a record that keeps this file (B124) loses the file first,
/// and a failure keeps the record. A download that then fails leaves the
/// name uninstalled. A [cancelToken] already cancelled deletes
/// nothing. The Cache API keys its entries by URL, so a page that does not
/// stream downloads the new source anyway.
///
/// It runs after [clearReplacedWebBytes], which leaves an OPFS file under
/// the name to it when the record keeps it there.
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
  // A record that keeps this very file as its bytes (B124): a refusal is no
  // proof the file is gone, so the file goes first and a failure keeps the
  // record, as [clearReplacedWebBytes] does.
  final recorded = _isOpfsFile(record?.webLocation, filename);
  if (recorded) await _deleteOpfsFile(filename, recorded: true);
  if (record != null) await registry.modelRepository.deleteModel(filename);
  // The URL that named the old file goes with it.
  if (registry.fileSystemService case final WebFileSystemService files) {
    files.unregisterUrl(filename);
  }
  if (!recorded) await _deleteOpfsFile(filename, recorded: false);
}

/// Before a web install stores [filename]'s bytes at [location]: when the
/// record under that name stored its bytes elsewhere ([_ownedBytesOf]:
/// installed in another storage mode, or from another cache key), deletes
/// those bytes (its cache entry, unless something else uses it
/// ([_cacheKeyInUse]); its OPFS file), then the record. The new install would otherwise put its record over the old
/// one and leave the old bytes with no record naming them.
///
/// Everything is checked before anything changes: a location this release
/// does not keep throws, and the record stays. The bytes go before the
/// record, so a delete that fails keeps the record (the model stays
/// installed, and the next install or uninstall tries again); a page closed
/// between the two leaves a record over missing bytes, which the next
/// install of the name replaces. This runs before the download, not after
/// it (Q3's new-first order is install storage v2's, which the web does not
/// use yet): an install that then fails leaves the name uninstalled.
///
/// A 2.8 record under a name the new install streams into OPFS, with an
/// OPFS file there, keeps its record and that file for
/// [clearReplacedWebOpfsFile], which runs next and tells by the record's
/// source whether the file is this very source's; only its cache entry
/// goes here. One lane step ([LifecycleLane.runOrJoin]), so an uninstall
/// is ordered with it. A [cancelToken] already cancelled deletes nothing.
Future<void> clearReplacedWebBytes(
  String filename,
  String location, {
  CancelToken? cancelToken,
}) => ServiceRegistry.instance.lifecycleLane.runOrJoin(() async {
  final registry = ServiceRegistry.instance;
  final records = registry.modelRepository;
  final record = await records.loadModel(filename);
  if (record == null || record.webLocation == location) return;
  final readFiles = [
    for (final model in activeModelsOf(
      FlutterEdgeAiPlugin.instance.modelManager,
    ))
      for (final file in model.files)
        if (file.filename != filename) file,
  ];

  if (record.webLocation == null &&
      _isOpfsFile(location, filename) &&
      await _opfsHoldsFile(filename)) {
    final key = _cacheKeyOf(record.source);
    if (key != null &&
        !await _cacheKeyInUse(key, except: {filename}, readFiles: readFiles)) {
      final download = _webDownloadFor('replacing the installed $filename');
      cancelToken?.throwIfCancelled();
      await _unlessBeingStored(
        _cacheLockName(key),
        () => download.cacheService.deleteEntry(key),
      );
    }
    return;
  }

  final owned = _ownedBytesOf(
    filename,
    record.source,
    record.webLocation,
    next:
        'uninstall it with the release that installed it, then install '
        'it again',
  );
  // What the new install stores itself stays.
  final stays = WebLocation.parse(location);
  final cacheKey = switch (stays) {
    WebCacheLocation(:final key) when key == owned.cacheKey => null,
    _ => owned.cacheKey,
  };
  final opfsName = switch (stays) {
    WebOpfsLocation(:final name) when name == owned.opfsName => null,
    _ => owned.opfsName,
  };
  final download = cacheKey == null
      ? null
      : _webDownloadFor('replacing the installed $filename');

  cancelToken?.throwIfCancelled();
  // A 2.8 record names both a cache entry and an OPFS file; its bytes are
  // in one of them, so once one went the model may be gone.
  var deletedPart = false;
  try {
    if (cacheKey != null &&
        !await _cacheKeyInUse(
          cacheKey,
          except: {filename},
          readFiles: readFiles,
        )) {
      deletedPart = await _unlessBeingStored(
        _cacheLockName(cacheKey),
        () => download!.cacheService.deleteEntry(cacheKey),
      );
    }
    if (opfsName != null) {
      await _unlessBeingStored(_opfsLockName(opfsName), () async {
        await _deleteOpfsFile(opfsName, recorded: owned.recorded);
        return true;
      });
    }
  } catch (e) {
    throw StateError(
      deletedPart
          ? 'Replacing the installed $filename failed after part of its '
                'stored bytes were deleted ($e). Its record stays; installing '
                'it again tries again.'
          : 'Replacing the installed $filename failed: its stored bytes '
                'could not be deleted ($e). It stays installed; installing it '
                'again tries again.',
    );
  }
  await records.deleteModel(filename);
  if (registry.fileSystemService case final WebFileSystemService files) {
    files.unregisterUrl(filename);
  }
  edgeAiLog(
    'Web install: the earlier $filename (${record.webLocation ?? 'a 2.8 '
            'record'}) was freed for its replacement.',
  );
});

/// Whether the location [text] is the OPFS file [name]. Parsed, not built:
/// a name no OPFS root file can have (a path) is simply not one.
bool _isOpfsFile(String? text, String name) =>
    text != null &&
    switch (WebLocation.tryParse(text)) {
      WebOpfsLocation(name: final stored) => stored == name,
      _ => false,
    };

/// The Web Lock an install holds on the cache entry [key] while it stores
/// it: the key as the page resolves it, so a relative asset key and the
/// absolute URL the Cache API lists name one lock.
String _cacheLockName(String key) =>
    'fea_store:cache:${_absoluteCacheKey(key) ?? key}';

/// The Web Lock an install holds on the OPFS file [name] while it writes it.
String _opfsLockName(String name) => 'fea_store:opfs:$name';

/// [key] as the Cache API lists it: the browser's own URL for it, resolved
/// against the page (a non-ASCII host in punycode, the path as the browser
/// spells it), not `dart:core`'s; null for text that is no URL (a later
/// release's record mentions all kinds).
String? _absoluteCacheKey(String key) {
  try {
    return _Url(key.toJS, _baseUri).href.toDart;
  } catch (_) {
    return null;
  }
}

@JS('document.baseURI')
external JSString get _baseUri;

@JS('URL')
extension type _Url._(JSObject _) implements JSObject {
  external factory _Url(JSString url, JSString base);
  external JSString get href;
}

/// Held by a web install from before it frees a replaced location until its
/// record is written (or it fails): the lock named by where it stores
/// ([location], `WebLocation`'s text), so an uninstall, another install's
/// replacement or the sweep, in this tab or another, leaves those bytes
/// alone ([_unlessBeingStored]). A cache entry is held shared (two installs
/// of one URL store the same bytes); an OPFS file exclusively, and a second
/// writer is refused. `none` holds nothing (null).
Future<WebLockHold?> holdStoreLocation(String location, String filename) async {
  switch (WebLocation.parse(location)) {
    case WebNoLocation():
      return null;
    case WebCacheLocation(:final key):
      return acquireWebLock(_cacheLockName(key), shared: true);
    case WebOpfsLocation(:final name):
      final hold = await acquireWebLock(_opfsLockName(name), ifAvailable: true);
      if (hold == null) {
        throw StateError(
          '$filename is being installed by another call or another tab of '
          'the app; install it again once that ends.',
        );
      }
      return hold;
  }
}

/// Runs [delete] of the bytes the Web Lock [lockName] names, holding it,
/// unless an install (in this tab or another) holds it because it is storing
/// there now: then nothing is deleted, and false is returned. That install
/// records those bytes. Returns what [delete] returns. Without
/// `navigator.locks` nothing can tell, and [delete] runs (the browsers
/// before Web Locks keep main's behaviour, said once at start).
Future<bool> _unlessBeingStored(
  String lockName,
  Future<bool> Function() delete,
) async {
  final hold = await acquireWebLock(lockName, ifAvailable: true);
  if (hold == null) {
    edgeAiLog('Web install storage: $lockName is being stored; kept.');
    return false;
  }
  try {
    return await delete();
  } finally {
    await hold.release();
  }
}

/// The key in core's cache [record]'s bytes are under: its recorded entry,
/// none for another recorded location, else its source's (2.8's search).
String? _recordCacheKey(ModelInfo record) {
  final text = record.webLocation;
  if (text == null) return _cacheKeyOf(record.source);
  return switch (WebLocation.tryParse(text)) {
    WebCacheLocation(:final cacheName, :final key)
        when cacheName == WebCacheService.cacheName =>
      key,
    _ => null,
  };
}

/// The cache keys something keeps, as the Cache API lists them
/// ([_absoluteCacheKey]): every record's ([_recordCacheKey]), the keys a later
/// release's record mentions, and the active models' files'. Null when a
/// record keeps a location this release cannot read: it may store anywhere,
/// so nothing may go.
Future<Set<String>?> _keptCacheKeys() async {
  final records = ServiceRegistry.instance.modelRepository;
  final kept = <String>{};
  for (final record in await records.listInstalled()) {
    final text = record.webLocation;
    if (text != null && WebLocation.tryParse(text) == null) return null;
    if (_recordCacheKey(record) case final key?) {
      kept.add(_absoluteCacheKey(key) ?? key);
    }
  }
  for (final name in await records.listUnknownRecordFileNames()) {
    kept.addAll([
      ?_absoluteCacheKey(name),
      ?_absoluteCacheKey(UrlUtils.normalizeUrl(name)),
    ]);
    if (WebLocation.tryParse(name) case WebCacheLocation(:final key)) {
      kept.add(_absoluteCacheKey(key) ?? key);
    }
  }
  for (final model in activeModelsOf(
    FlutterEdgeAiPlugin.instance.modelManager,
  )) {
    for (final file in model.files) {
      final record = await records.loadModel(file.filename);
      final key = record == null
          ? _cacheKeyOf(file.source)
          : _recordCacheKey(record);
      if (key != null) kept.add(_absoluteCacheKey(key) ?? key);
    }
  }
  return kept;
}

/// The web half of recovery (PR W): at start, as one lane step, deletes the
/// entries of core's cache that nothing keeps ([_keptCacheKeys]) and no
/// install stores now ([_unlessBeingStored]): bytes an install stored and
/// never recorded (the page closed first). Never an OPFS file: the OPFS
/// root is the origin's, and other libraries keep files there. Off on a page
/// that stores nothing, and without `navigator.locks` (another tab's install
/// cannot be seen then). A Cache API error ends it, said in release builds.
Future<void> sweepWebStoredBytes() async {
  final registry = ServiceRegistry.instance;
  if (registry.webStorageMode == WebStorageMode.none || !webLocksAvailable) {
    return;
  }
  await registry.lifecycleLane.runOrJoin(() async {
    final download = _webDownloadFor('the web sweep');
    final kept = await _keptCacheKeys();
    if (kept == null) return;
    try {
      for (final entry in await download.cacheService.getCachedUrls()) {
        if (kept.contains(entry)) continue;
        await _unlessBeingStored(
          _cacheLockName(entry),
          () => download.cacheService.deleteEntry(entry),
        );
      }
    } catch (e) {
      warnInRelease('Web install storage: the start clean-up stopped: $e');
    }
  });
}

/// For the cache's own eviction of old entries: runs [delete] of the entry
/// [key] only when nothing keeps it ([_keptCacheKeys]) and no install
/// stores there now; returns whether it ran.
Future<bool> deleteCacheEntryUnlessKept(
  String key,
  Future<void> Function() delete,
) async {
  final kept = await _keptCacheKeys();
  if (kept == null || kept.contains(_absoluteCacheKey(key) ?? key)) {
    return false;
  }
  return _unlessBeingStored(_cacheLockName(key), () async {
    await delete();
    return true;
  });
}

/// Writes [record], the web install's, as one lane step
/// ([LifecycleLane.runOrJoin]), so an uninstall of the name is ordered with
/// it and with [clearReplacedWebBytes].
Future<void> saveWebRecord(ModelRepository repository, ModelInfo record) =>
    ServiceRegistry.instance.lifecycleLane.runOrJoin(
      () => repository.saveModel(record),
    );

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

/// Whether something else than the record [id] uses the cache entry the
/// install of [id] from [source] stored ([_ownedBytesOf], [_cacheKeyInUse]
/// with no reader): then an uninstall of [id] leaves the bytes, and only
/// its record goes (two records naming one file, as for the app's own file
/// natively). A location this release does not keep throws.
Future<bool> webStoredBytesSharedByAnother(
  String id,
  ModelSource source,
) async {
  final record = await ServiceRegistry.instance.modelRepository.loadModel(id);
  final owned = _ownedBytesOf(
    id,
    record?.source ?? source,
    record?.webLocation,
    next: 'uninstall it with the release that installed it',
  );
  final key = owned.cacheKey;
  return key != null &&
      await _cacheKeyInUse(key, except: {id}, readFiles: const []);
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
/// "not there". The file is gone when `removeEntry` answers NotFoundError.
///
/// When a record keeps this file as where its bytes are ([recorded], B124),
/// every other outcome throws, so the record stays and the call can be
/// made again: a page with no `navigator.storage.getDirectory`, and a
/// `getDirectory()` that rejects with SecurityError, included. For a
/// record without a location (2.8's), whose file is only searched for, those
/// two read as no OPFS file (#909): a SecurityError is a storage-policy
/// refusal for the whole context (a private window, site data blocked, a
/// sandboxed iframe), and such a context cannot hold an OPFS file this page
/// wrote. A private window has storage of its own, and with site data
/// blocked the records core keeps in localStorage are unreadable too. This
/// is read from how browsers describe the refusal, not measured; Firefox and
/// Safari were not run.
Future<void> _deleteOpfsFile(String name, {required bool recorded}) async {
  final storage = _storage;
  if (storage == null || !storage.has('getDirectory')) {
    if (!recorded) return;
    throw StateError(
      'The OPFS file $name could not be deleted: this page has no OPFS.',
    );
  }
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
    throw StateError(
      'The OPFS file $name could not be deleted: $error. Close what holds '
      'it (another tab of the app) and try again.',
    );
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
