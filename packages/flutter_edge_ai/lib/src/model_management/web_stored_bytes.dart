import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_edge_ai/flutter_edge_ai.dart'
    show FlutterEdgeAiPlugin, ModelFile;
import 'package:flutter_edge_ai/src/api/install_expectations.dart'
    show activeModelsOf;
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/lifecycle/web_locks.dart'
    show WebLockHold, acquireWebLock, tryAcquireWebLock, webLocksAvailable;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/domain/web_storage_mode.dart';
import 'package:flutter_edge_ai/src/infrastructure/url_utils.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_download_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_file_system_service.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/model_leases.dart';
import 'package:flutter_edge_ai/src/model_management/web_location.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart'
    show ModelInfo, ModelRepository;
import 'package:flutter_edge_ai/src/domain/cache_metadata.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_cache_interop.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_cache_service.dart';
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';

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
/// active). Nothing goes when a reader reads [id] itself. With Web Locks,
/// bytes an install (in this tab or another) stores now stay too
/// ([_unlessBeingStored]); the record still goes.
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
      what: 'uninstalling $id',
    );
  }
  if (owned.opfsName case final name?) {
    await _unlessBeingStored(
      _opfsLockName(name),
      () async {
        await _deleteOpfsFile(name, recorded: owned.recorded);
        return true;
      },
      what: 'uninstalling $id',
      say: true,
    );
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
/// the records named in [except] ([_cacheUse]): then its bytes stay. A
/// record whose location this release cannot read may store anywhere, so it
/// counts as using [key] (said in release builds, naming it).
Future<bool> _cacheKeyInUse(
  String key, {
  required Set<String> except,
  required Iterable<ModelFile> readFiles,
}) async {
  final use = await _cacheUse(except: except, readFiles: readFiles);
  if (use.unreadable case final id?) {
    _warnUnreadable(id);
    return true;
  }
  return use.keys.contains(_canonicalCacheKey(key));
}

/// The entries of core's cache the records this tab has read store under
/// ([_canonicalCacheKey]), but those in [except]:
/// - every stored `model_` record, not only those the record index lists (a
///   lost index entry must never become deleted bytes), and the
///   repository's own (a page that keeps its records in memory);
/// - a later release's record, or one that does not read: every text it
///   mentions (its source, its location);
/// - the files of [readFiles] (active models), by their record, else their
///   source.
///
/// [unreadable] names a record whose location this release cannot read:
/// it may store anywhere. This is this tab's view, the preferences reloaded:
/// localStorage still reaches another tab late (the experiment lost writes;
/// it gave no bound on the delay), so a record another tab wrote that moment
/// may be missing, and installs and uninstalls are one tab's at a
/// time on the web. One window stays open for the start clean-up: another
/// tab adopting an unrecorded old entry (a cache hit) and recording it just
/// before this tab's clean-up reads; the freshness guard
/// ([_storedRecently], the clean-up's and the eviction's only) does not
/// cover it: a cache hit writes no new time on the entry.
Future<({Set<String> keys, String? unreadable})> _cacheUse({
  Set<String> except = const {},
  Iterable<ModelFile> readFiles = const [],
}) async {
  final keys = <String>{};
  String? unreadable;
  void storedBy(String id, String? webLocation, ModelSource source) {
    if (webLocation == null) {
      if (_cacheKeyOf(source) case final key?) {
        keys.add(_canonicalCacheKey(key));
      }
      return;
    }
    switch (WebLocation.tryParse(webLocation)) {
      case null:
        unreadable ??= id;
      case WebCacheLocation(:final cacheName, :final key)
          when cacheName == WebCacheService.cacheName:
        keys.add(_canonicalCacheKey(key));
      case _:
        break;
    }
  }

  void mentioned(String text) {
    keys.add(_canonicalCacheKey(text));
    if (WebLocation.tryParse(text) case WebCacheLocation(:final key)) {
      keys.add(_canonicalCacheKey(key));
    }
  }

  final prefs = await _reloadedPreferences();
  for (final name in prefs.getKeys()) {
    if (!name.startsWith(_recordPrefix) || name == _recordIndex) continue;
    final id = name.substring(_recordPrefix.length);
    if (except.contains(id)) continue;
    final text = prefs.get(name);
    try {
      final record = ModelInfo.fromJson(
        jsonDecode(text! as String) as Map<String, dynamic>,
      );
      storedBy(id, record.webLocation, record.source);
    } catch (_) {
      for (final mention in _textsIn(text)) {
        mentioned(mention);
      }
    }
  }
  final records = ServiceRegistry.instance.modelRepository;
  // A page that stores nothing keeps its records in memory, not in the
  // preferences.
  if (ServiceRegistry.instance.webStorageMode == WebStorageMode.none) {
    for (final record in await records.listInstalled()) {
      if (!except.contains(record.id)) {
        storedBy(record.id, record.webLocation, record.source);
      }
    }
  }
  for (final file in readFiles) {
    final record = await records.loadModel(file.filename);
    storedBy(file.filename, record?.webLocation, record?.source ?? file.source);
  }
  return (keys: keys, unreadable: unreadable);
}

/// This tab's SharedPreferences, reloaded from localStorage first: a copy a
/// tab reads once never sees another tab's later writes, and a delete
/// decides from the most this tab can see (localStorage still reaches it
/// late, see `web_locks.dart`).
///
/// The reload replaces the shared instance's copy after it has read
/// localStorage, so a set or remove of this tab landing in between (a cache
/// entry's metadata, the restore's re-key) is in localStorage but no longer
/// in this tab's copy until the next reload, and a read-modify-write of the
/// record index from that copy could drop it. Kept: a read that leaves the
/// instance alone needs its prefix, which `SharedPreferences.setPrefix`
/// keeps private.
Future<SharedPreferences> _reloadedPreferences() async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  return prefs;
}

/// The keys `SharedPreferencesModelRepository` stores records under.
const _recordPrefix = 'model_';
const _recordIndex = 'model_index';

/// Every text in a stored value, JSON or not.
Iterable<String> _textsIn(Object? value) sync* {
  if (value is String) {
    yield value;
    Object? decoded;
    try {
      decoded = jsonDecode(value);
    } catch (_) {
      return;
    }
    if (decoded is! String) yield* _textsIn(decoded);
  } else if (value is Map) {
    for (final v in value.values) {
      yield* _textsIn(v);
    }
  } else if (value is List) {
    for (final v in value) {
      yield* _textsIn(v);
    }
  }
}

final _warnedUnreadable = <String>{};

/// Says once per page, in release builds, that the record [id] keeps a
/// location this release cannot read, so no cache entry is deleted.
void _warnUnreadable(String id) {
  if (!_warnedUnreadable.add(id)) return;
  warnInRelease(
    'Web install storage: the record of $id keeps a location this release '
    'cannot read, so no cache entry is deleted while it is installed; '
    'uninstall it with the release that installed it.',
  );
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
/// the name to it when the record keeps it there. One lane step, so an
/// uninstall in this tab is ordered with it.
Future<void> clearReplacedWebOpfsFile(
  String filename,
  NetworkSource source, {
  CancelToken? cancelToken,
}) => ServiceRegistry.instance.lifecycleLane.runOrJoin(() async {
  ModelLeases.refuse(records: [filename], what: 'Replacing $filename');
  final registry = ServiceRegistry.instance;
  final download = registry.downloadService;
  if (registry.webStorageMode != WebStorageMode.streaming ||
      download is! WebDownloadService ||
      download.opfsService == null) {
    return;
  }
  final record = await registry.modelRepository.loadModel(filename);
  if (record?.source case NetworkSource(:final url)
      when UrlUtils.normalizeUrl(url) == UrlUtils.normalizeUrl(source.url)) {
    return;
  }
  cancelToken?.throwIfCancelled();
  // A record that keeps this very file as its bytes (B124): a refusal is no
  // proof the file is gone, so the file goes first and a failure keeps the
  // record, as [clearReplacedWebBytes] does.
  // The file the download writes: the name flattened for the OPFS root.
  final opfsName = opfsFileNameOf(filename);
  final recorded = _isOpfsFile(record?.webLocation, opfsName);
  if (recorded) await _deleteOpfsFile(opfsName, recorded: true);
  if (record != null) await registry.modelRepository.deleteModel(filename);
  // The URL that named the old file goes with it.
  if (registry.fileSystemService case final WebFileSystemService files) {
    files.unregisterUrl(filename);
  }
  if (!recorded) await _deleteOpfsFile(opfsName, recorded: false);
});

/// Before a web install stores [filename]'s bytes at [location]: when the
/// record under that name stored its bytes elsewhere ([_ownedBytesOf]:
/// installed in another storage mode, or from another cache key), deletes
/// those bytes (its cache entry, unless something else uses it
/// ([_cacheKeyInUse]); its OPFS file), then the record. Bytes an install
/// stores now stay ([_unlessBeingStored]), and the record still goes. The
/// new install would otherwise put its record over the old one and leave
/// the old bytes with no record naming them.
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
  // Bytes a lease holds are not replaced (design 6.2): asked in this lane
  // step, as a lease is taken in one.
  ModelLeases.refuse(records: [filename], what: 'Replacing $filename');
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
      _isOpfsFile(location, opfsFileNameOf(filename)) &&
      await _opfsHoldsFile(opfsFileNameOf(filename))) {
    final key = _cacheKeyOf(record.source);
    if (key != null &&
        !await _cacheKeyInUse(key, except: {filename}, readFiles: readFiles)) {
      final download = _webDownloadFor('replacing the installed $filename');
      cancelToken?.throwIfCancelled();
      await _unlessBeingStored(
        _cacheLockName(key),
        () => download.cacheService.deleteEntry(key),
        what: 'replacing the installed $filename',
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
        what: 'replacing the installed $filename',
      );
    }
    if (opfsName != null) {
      await _unlessBeingStored(
        _opfsLockName(opfsName),
        () async {
          await _deleteOpfsFile(opfsName, recorded: owned.recorded);
          return true;
        },
        what: 'replacing the installed $filename',
        say: true,
      );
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

/// The name of the Web Lock an install holds on [location] while it stores
/// bytes there, and every delete there probes first. A format two builds of
/// the app in two tabs must agree on, so it does not change between
/// releases:
/// - `fea_store:cache:<key>` for a Cache API entry: the key as the browser
///   resolves it against the page ([_canonicalCacheKey]); the cache name is
///   left out, as core stores in one cache;
/// - `fea_store:opfs:<name>` for an OPFS root file.
///
/// `none` names no lock ([ArgumentError]).
String webStoreLockName(WebLocation location) => switch (location) {
  WebCacheLocation(:final key) => 'fea_store:cache:${_canonicalCacheKey(key)}',
  WebOpfsLocation(:final name) => 'fea_store:opfs:$name',
  WebNoLocation() => throw ArgumentError.value(
    location.encode(),
    'location',
    'stores nothing, so names no lock',
  ),
};

String _cacheLockName(String key) =>
    webStoreLockName(WebCacheLocation(WebCacheService.cacheName, key));

String _opfsLockName(String name) => webStoreLockName(WebOpfsLocation(name));

/// The one spelling of a key of core's cache: normalized as the handlers
/// store it ([UrlUtils.normalizeUrl]), then as the browser resolves it
/// against the page (`new URL(key, document.baseURI).href`: a host outside
/// ASCII in punycode, the path as the browser spells it), which is how the
/// Cache API lists its entries. The text as it is when the browser cannot
/// resolve it.
String _canonicalCacheKey(String key) {
  final normalized = UrlUtils.normalizeUrl(key);
  try {
    return _Url(normalized.toJS, _baseUri).href.toDart;
  } catch (_) {
    return normalized;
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
/// record is written (or it fails): the lock [webStoreLockName] names, so an
/// uninstall, another install's replacement or the start clean-up, in this
/// tab or another, leaves those bytes alone ([_unlessBeingStored]). A cache
/// entry is held shared (two installs of one URL store the same bytes); with
/// Web Locks an OPFS file is held exclusively, and an install that cannot
/// have it is refused. `none` holds nothing (null).
Future<WebLockHold?> holdStoreLocation(String location, String filename) async {
  final what = 'installing $filename';
  switch (WebLocation.parse(location)) {
    case WebNoLocation():
      return null;
    case WebCacheLocation(:final key):
      return acquireWebLock(_cacheLockName(key), what: what, shared: true);
    case WebOpfsLocation(:final name):
      final hold = await tryAcquireWebLock(_opfsLockName(name), what: what);
      if (hold == null) {
        throw StateError(
          '$filename is being installed or deleted by another call or another '
          'tab of the app; install it again once that ends.',
        );
      }
      return hold;
  }
}

/// Runs [delete] of the bytes the Web Lock [lockName] names, holding it,
/// unless an install (in this tab or another) holds it because it is storing
/// there now: then nothing is deleted, and false is returned; that install
/// records those bytes. Said in release builds when [say] (an OPFS file,
/// which no other record shares). Returns what [delete] returns. Without
/// `navigator.locks` nothing can tell, and [delete] runs.
Future<bool> _unlessBeingStored(
  String lockName,
  Future<bool> Function() delete, {
  required String what,
  bool say = false,
}) async {
  final hold = await tryAcquireWebLock(lockName, what: what);
  if (hold == null) {
    final kept =
        'Web install storage: $what kept the bytes of $lockName: '
        'another call or tab is storing them now.';
    say ? warnInRelease(kept) : edgeAiLog(kept);
    return false;
  }
  try {
    return await delete();
  } finally {
    await hold.release();
  }
}

/// The cache entries something keeps, in [_canonicalCacheKey]'s spelling:
/// every record's ([_cacheUse]) and the active models' files'. Null when a
/// record keeps a location this release cannot read (said in release
/// builds): it may store anywhere, so nothing may go.
Future<Set<String>?> _keptCacheKeys() async {
  final use = await _cacheUse(
    readFiles: [
      for (final model in activeModelsOf(
        FlutterEdgeAiPlugin.instance.modelManager,
      ))
        ...model.files,
    ],
  );
  if (use.unreadable case final id?) {
    _warnUnreadable(id);
    return null;
  }
  return use.keys;
}

/// The start clean-up and the quota eviction keep an entry stored within
/// this ([_storedRecently]).
const _freshEntryAge = Duration(hours: 1);

/// Whether the entry [key] of core's cache was stored within
/// [_freshEntryAge], read once its owner lock is held. By the time on the
/// entry itself ([WebCacheInterop.storedAtHeader]), which every tab sees as
/// soon as it is stored (measured, Chrome 158), so an entry another tab
/// stored again stays though this tab still sees its old metadata. That
/// time is when the write started: a download longer than the hour reads as
/// old once stored. An entry without it (a release before it) is decided by
/// [metadata], this tab's view of it: none visible (another tab may be
/// storing it, its metadata not here yet) or any of it fresh (a tab of a
/// release before Web Locks, which holds no lock) is recent; so an entry
/// with neither stays until an uninstall or a replacement of its model
/// deletes it. A time in the future (a clock set back since) keeps the
/// entry until an hour after the clock passes it. A Cache API error throws.
Future<bool> _storedRecently(
  String key, [
  Iterable<CacheMetadata>? metadata,
]) async {
  final now = DateTime.now();
  final storedAt = await _storedAtStrict(WebCacheService.cacheName, key);
  if (storedAt != null) return now.difference(storedAt) < _freshEntryAge;
  if (metadata == null) return false;
  return metadata.isEmpty ||
      metadata.any((m) => now.difference(m.timestamp) < _freshEntryAge);
}

/// The time [WebCacheInterop.storedAtHeader] on the entry [key] of the cache
/// [name]: null for an entry without one (or with one that does not read)
/// and for no entry. A refusal throws.
Future<DateTime?> _storedAtStrict(String name, String key) async {
  final caches = _caches;
  if (caches == null) {
    throw StateError('This page has no Cache API to read $name.');
  }
  final opened = await _settle(caches.open(name.toJS));
  if (opened.error case final error?) {
    throw StateError('The cache $name could not be opened: $error');
  }
  final matched = await _settle((opened.value! as _Cache).match(key.toJS));
  if (matched.error case final error?) {
    throw StateError('The entry $key of $name could not be read: $error');
  }
  final response = matched.value as _Response?;
  final text = response?.headers.get(WebCacheInterop.storedAtHeader.toJS);
  final millis = text == null ? null : int.tryParse(text.toDart);
  return millis == null ? null : DateTime.fromMillisecondsSinceEpoch(millis);
}

/// At web start, after `initialize` (never inside it: the restore it waits
/// for can run a lane step that waits for it): says once, in release
/// builds, when the page has no Web Locks, then runs [sweepWebStoredBytes].
/// Never throws: a failure is said in release builds.
Future<void> startWebStoredBytes() async {
  if (ServiceRegistry.instance.webStorageMode == WebStorageMode.none) return;
  if (!webLocksAvailable) {
    warnInRelease(
      'This page has no Web Locks (an older browser, or a page not served '
      'over HTTPS): an uninstall cannot see another tab storing the same '
      'model, and the start clean-up of unrecorded downloads is off. '
      'Install and uninstall models from one tab at a time.',
    );
    return;
  }
  try {
    await sweepWebStoredBytes();
  } catch (e) {
    warnInRelease('Web install storage: the start clean-up failed: $e');
  }
}

/// The web half of recovery (PR W), as one lane step: deletes the entries of
/// core's cache that nothing keeps ([_keptCacheKeys]), that no install
/// stores now ([_unlessBeingStored]) and that were not stored recently
/// ([_storedRecently]): bytes an install stored and never recorded (the page
/// closed first), with their metadata. Never an OPFS file: the OPFS root is
/// the origin's, and other libraries keep files there. Off on a page that
/// stores nothing, and without `navigator.locks` (another tab's install
/// cannot be seen then). Decides from this tab's records ([_cacheUse]). A
/// Cache API error throws.
Future<void> sweepWebStoredBytes() async {
  final registry = ServiceRegistry.instance;
  if (registry.webStorageMode == WebStorageMode.none || !webLocksAvailable) {
    return;
  }
  await registry.lifecycleLane.runOrJoin(() async {
    final cache = _webDownloadFor('the web start clean-up').cacheService;
    final kept = await _keptCacheKeys();
    if (kept == null) return;
    final metadata = await _cacheMetadata();
    for (final entry in await _listCacheStrict(WebCacheService.cacheName)) {
      final key = _canonicalCacheKey(entry);
      if (kept.contains(key)) continue;
      final described = [
        for (final meta in metadata)
          if (_canonicalCacheKey(meta.cacheKey) == key) meta,
      ];
      final deleted = await _unlessBeingStored(
        _cacheLockName(entry),
        // Read under the lock: an install that stored the entry again has
        // released it by now, and its time is on the entry.
        () async =>
            !await _storedRecently(entry, described) &&
            await cache.deleteEntry(entry),
        what: 'the start clean-up',
      );
      if (deleted) {
        for (final meta in described) {
          await cache.forgetMetadata(meta.url);
        }
      }
    }
  });
}

/// The metadata of core's cache entries, from the reloaded preferences.
Future<List<CacheMetadata>> _cacheMetadata() async {
  final prefs = await _reloadedPreferences();
  return [
    for (final name in prefs.getKeys())
      if (name.startsWith(PreferencesKeys.webCacheMetadataPrefix))
        ?_metadataOf(prefs.get(name)),
  ];
}

CacheMetadata? _metadataOf(Object? value) {
  try {
    final json = value is String ? jsonDecode(value) : value;
    return CacheMetadata.fromJson((json as Map).cast<String, dynamic>());
  } catch (_) {
    return null;
  }
}

/// The URLs of the entries of the cache [name], as the Cache API lists them.
/// A refusal throws.
Future<List<String>> _listCacheStrict(String name) async {
  final caches = _caches;
  if (caches == null) {
    throw StateError('This page has no Cache API to list $name.');
  }
  final opened = await _settle(caches.open(name.toJS));
  if (opened.error case final error?) {
    throw StateError('The cache $name could not be opened: $error');
  }
  final listed = await _settle((opened.value! as _Cache).keys());
  if (listed.error case final error?) {
    throw StateError('The cache $name could not be listed: $error');
  }
  return [
    for (final request in (listed.value! as JSArray<_Request>).toDart)
      request.url.toDart,
  ];
}

@JS('caches')
external _CacheStorage? get _caches;

extension type _CacheStorage._(JSObject _) implements JSObject {
  external JSPromise<JSAny?> open(JSString name);
}

extension type _Cache._(JSObject _) implements JSObject {
  external JSPromise<JSAny?> keys();
  external JSPromise<JSAny?> match(JSString key);
}

extension type _Response._(JSObject _) implements JSObject {
  external _Headers get headers;
}

extension type _Headers._(JSObject _) implements JSObject {
  external JSString? get(JSString name);
}

extension type _Request._(JSObject _) implements JSObject {
  external JSString get url;
}

/// For the cache's own eviction of old entries: runs [delete] of the entry
/// [key] only when nothing keeps it ([_keptCacheKeys], from this tab's
/// records), no install stores there now and the time on the entry itself
/// is not within the hour ([_storedRecently]; its metadata, which chose it,
/// may be another download's); returns whether it ran.
Future<bool> deleteCacheEntryUnlessKept(
  String key,
  Future<void> Function() delete,
) async {
  final kept = await _keptCacheKeys();
  if (kept == null || kept.contains(_canonicalCacheKey(key))) return false;
  return _unlessBeingStored(_cacheLockName(key), () async {
    if (await _storedRecently(key)) return false;
    await delete();
    return true;
  }, what: 'the cache eviction');
}

/// Writes [record], the web install's, as one lane step
/// ([LifecycleLane.runOrJoin]), so an uninstall of the name is ordered with
/// it and with [clearReplacedWebBytes].
Future<void> saveWebRecord(ModelRepository repository, ModelInfo record) =>
    ServiceRegistry.instance.lifecycleLane.runOrJoin(
      () => repository.saveModel(record),
    );

/// Whether an OPFS file of [size] bytes (null: none) is the whole file of
/// a record of [recordedSize]: not empty (`opfs_helper.js` creates the file
/// before its body arrives, and Chrome writes the body to it only when the
/// download ends), and of the recorded size when the record has one (a
/// record that predates it keeps -1).
bool opfsFileIsWhole(int? size, int recordedSize) =>
    size != null && size > 0 && (recordedSize <= 0 || size == recordedSize);

/// The size the record of a file just stored at [location] keeps: the
/// OPFS file's, read now, for an OPFS location; -1 (not known) for any
/// other. A file not there throws a [StateError], as does a read that fails
/// ([opfsFileSizeOf]): a record is never written without its size.
Future<int> webRecordSizeOf(String location) async {
  if (WebLocation.tryParse(location) case WebOpfsLocation(:final name)) {
    return await opfsFileSizeOf(name) ??
        (throw StateError('The OPFS file $name was stored but is not there.'));
  }
  return -1;
}

/// Whether [record] keeps the bytes of [url]: a network source of the same
/// URL, its query and a trailing slash aside, as the Cache API keys compare
/// ([UrlUtils.normalizeUrl]).
bool webRecordIsOf(ModelInfo record, String url) => switch (record.source) {
  NetworkSource(url: final recorded) =>
    UrlUtils.normalizeUrl(recorded) == UrlUtils.normalizeUrl(url),
  _ => false,
};

/// What [record] was installed from, for a message ([webUrlForMessage]).
String webRecordSourceOf(ModelInfo record) => switch (record.source) {
  NetworkSource(:final url) => webUrlForMessage(url),
  final other => '${other.runtimeType}',
};

/// [url] as a message may show it: without its user info, query and
/// fragment, which can carry a credential or a signature.
String webUrlForMessage(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || !uri.hasScheme) return '(a URL that does not parse)';
  return Uri(
    scheme: uri.scheme,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: uri.path,
  ).toString();
}

/// Undoes a store at [location] for [filename] whose record could not be
/// written: the URL the download registered goes, and the OPFS file it
/// wrote is deleted. The caller holds the location's store lock. A failure
/// to delete is added to [error], which is thrown.
Future<Never> dropUnrecordedWebBytes(
  String filename,
  String location,
  Object error,
  StackTrace stack,
) async {
  if (ServiceRegistry.instance.fileSystemService
      case final WebFileSystemService files) {
    files.unregisterUrl(filename);
  }
  var left = '';
  try {
    await dropUnfinishedWebBytes(location);
  } catch (dropped) {
    left = ' $dropped';
  }
  Error.throwWithStackTrace(
    left.isEmpty
        ? error
        : StateError('$error; the file it stored is left:$left'),
    stack,
  );
}

/// The size of the OPFS file [name], read through OPFS itself rather than
/// `opfs_helper.js`, which reads every error as "not there". Null when OPFS
/// answers NotFoundError, and on a page that stores no download in OPFS:
/// only [WebStorageMode.streaming] has an OPFS service, cacheApi and none
/// have none. Any other failure throws a [StateError] naming the file, so a
/// read that cannot tell deletes and downloads nothing.
Future<int?> opfsFileSizeOf(String name) async {
  if (_webDownloadFor('the OPFS file $name').opfsService == null) return null;
  final storage = _storage;
  if (storage == null || !storage.has('getDirectory')) {
    throw StateError('The OPFS file $name could not be read: no OPFS.');
  }
  final opened = await _settle(storage.getDirectory());
  if (opened.error case final error?) {
    throw StateError('OPFS could not be opened to read $name: $error');
  }
  final found = await _settle(
    (opened.value! as _Directory).getFileHandle(name.toJS),
  );
  if (found.error case final error?) {
    if (error.name == 'NotFoundError') return null;
    throw StateError('OPFS could not be read for $name: $error');
  }
  final file = await _settle((found.value! as _FileHandle).getFile());
  if (file.error case final error?) {
    if (error.name == 'NotFoundError') return null;
    throw StateError('The OPFS file $name could not be read: $error');
  }
  return (file.value! as _File).size.toDartInt;
}

/// Deletes the OPFS file at [location], when it is one, that is not whole
/// or that a download which did not finish may have left; the caller holds
/// its store lock ([holdStoreLocation]). A failure throws the
/// [StateError] of [_deleteOpfsFile], naming the file: the download would
/// otherwise find the file there and take it as stored.
Future<void> dropUnfinishedWebBytes(String location) async {
  if (WebLocation.tryParse(location) case WebOpfsLocation(:final name)) {
    await _deleteOpfsFile(name, recorded: true);
  }
}

/// The record [id] as stored now, read in one lane step
/// ([LifecycleLane.runOrJoin]) with the preferences reloaded
/// ([_reloadedPreferences]), so another tab's install or uninstall is seen;
/// a page in [WebStorageMode.none] keeps its records in memory only.
Future<ModelInfo?> currentWebRecord(String id) =>
    ServiceRegistry.instance.lifecycleLane.runOrJoin(() => _currentRecord(id));

Future<ModelInfo?> _currentRecord(String id) async {
  final registry = ServiceRegistry.instance;
  if (registry.webStorageMode != WebStorageMode.none) {
    await _reloadedPreferences();
  }
  return registry.modelRepository.loadModel(id);
}

/// Whether [now] is still the record [before] of bytes at [location]: the
/// same network source URL and the same location.
bool webRecordStands(ModelInfo before, ModelInfo? now, String location) {
  final url = switch (before.source) {
    NetworkSource(:final url) => url,
    _ => null,
  };
  return now != null &&
      now.webLocation == location &&
      now.source is NetworkSource &&
      (now.source as NetworkSource).url == url;
}

/// Whether the record [before] still stands, as the record of
/// [before.id]'s bytes at [location], after they were downloaded again
/// under its store lock: read again in one lane step, the preferences
/// reloaded so another tab's uninstall or install is seen
/// ([_reloadedPreferences]). The same source URL and location keep the new
/// copy, and the record is written again with its size
/// ([webRecordSizeOf]); anything else (no record, another source or
/// location) does not.
Future<bool> keepRestoredWebBytes(ModelInfo before, String location) =>
    ServiceRegistry.instance.lifecycleLane.runOrJoin(() async {
      final registry = ServiceRegistry.instance;
      final now = await _currentRecord(before.id);
      if (now == null || !webRecordStands(before, now, location)) {
        return false;
      }
      final size = await webRecordSizeOf(location);
      if (size != now.sizeBytes) {
        await registry.modelRepository.saveModel(
          ModelInfo(
            id: now.id,
            source: now.source,
            installedAt: now.installedAt,
            sizeBytes: size,
            type: now.type,
            hasLoraWeights: now.hasLoraWeights,
            webLocation: now.webLocation,
          ),
        );
      }
      return true;
    });

/// Deletes the bytes at [location] that a download stored again for a
/// record that was then uninstalled or replaced ([keepRestoredWebBytes]),
/// unless a record names them now: a cache entry another record uses
/// ([_cacheKeyInUse]), an OPFS file a record keeps. The caller holds the
/// location's store lock, so an install storing there waits for this.
Future<void> freeUnownedWebBytes(String location) async {
  final registry = ServiceRegistry.instance;
  if (registry.webStorageMode == WebStorageMode.none) return;
  switch (WebLocation.tryParse(location)) {
    case WebCacheLocation(:final key)
        when !await _cacheKeyInUse(key, except: const {}, readFiles: const []):
      await _webDownloadFor('the clean-up of $key').cacheService
          .deleteEntry(key);
    case WebOpfsLocation(:final name) when !await _opfsNameInUse(location):
      await _deleteOpfsFile(name, recorded: true);
    case _:
      break;
  }
}

/// Whether a stored record keeps its bytes at the OPFS [location], the
/// preferences reloaded; a record that does not read counts as keeping it.
Future<bool> _opfsNameInUse(String location) async {
  final prefs = await _reloadedPreferences();
  for (final key in prefs.getKeys()) {
    if (!key.startsWith(_recordPrefix) || key == _recordIndex) continue;
    try {
      final record = ModelInfo.fromJson(
        jsonDecode(prefs.get(key)! as String) as Map<String, dynamic>,
      );
      if (record.webLocation == location) return true;
    } catch (_) {
      return true;
    }
  }
  return false;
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

extension type _FileHandle._(JSObject _) implements JSObject {
  external JSPromise<JSAny?> getFile();
}

extension type _File._(JSObject _) implements JSObject {
  external JSNumber get size;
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
