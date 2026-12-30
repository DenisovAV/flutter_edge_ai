/// Mobile-platform service factory.
/// This file is only compiled on iOS/Android platforms.
/// Uses background_downloader for model downloads.
library;

import 'dart:async';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/model_source.dart';
import '../../handlers/network_source_handler.dart';
import '../../infrastructure/shared_preferences_install_state_store.dart';
import '../../lifecycle/lifecycle_lane.dart';
import '../../mobile/smart_downloader.dart';
import '../../model_management/install_rule.dart' show coreCopyLocation;
import '../service_registry.dart';
import '../../model_management/v2/asset_fetch.dart';
import '../../model_management/v2/native_v2_storage.dart';
import '../../model_management/v2/v2_install.dart' show LegacyCopy;
import '../../model_management/v2/v2_root.dart';
import '../../model_management/v2/v2_storage.dart';
import '../../services/asset_loader.dart';
import '../../services/model_repository.dart';
import '../../domain/web_storage_mode.dart';
import '../../infrastructure/background_completed_downloads.dart';
import '../../infrastructure/background_downloader_service.dart';
import '../../infrastructure/http_remote_size_probe.dart';
import '../../services/completed_downloads.dart';
import '../../services/download_service.dart';
import '../../services/file_system_service.dart';
import '../../services/remote_size_probe.dart';
import '../../utils/edge_ai_log.dart' show warnInRelease;

/// Creates the default DownloadService for mobile platforms
///
/// Mobile platforms use BackgroundDownloaderService which handles
/// actual file downloads using native platform APIs.
///
/// Parameters are ignored on mobile (web-only), but included for
/// interface compatibility with web_service_factory.
DownloadService createDownloadService(
  FileSystemService fileSystem,
  WebStorageMode webStorageMode,
  SharedPreferences prefs,
) {
  // All parameters ignored - mobile uses BackgroundDownloaderService standalone
  return BackgroundDownloaderService();
}

/// Creates the default [RemoteSizeProbe]: HEAD requests over `dart:io`.
RemoteSizeProbe createRemoteSizeProbe() => HttpRemoteSizeProbe();

/// Downloads that finished while the app was closed (#873), for core's own
/// [BackgroundDownloaderService]. Returned on every `dart:io` platform; only
/// on Android does it find any — elsewhere its answer is always null (the
/// platform check is in `SmartDownloader.debugCompletedWhileAway`).
CompletedDownloads? createCompletedDownloads() =>
    const BackgroundCompletedDownloads();

/// Install storage v2 over the 2.8 records in [legacy]: network files
/// through [network], assets through [assetLoader]. With core's own
/// downloader ([coreDownloader]) the recovery at start replays the
/// downloads that finished while the app was closed (Android) and keeps the
/// parts a live task or a held completion is for; with an injected
/// download service it knows of neither.
V2Storage? createV2Storage({
  required ModelRepository legacy,
  required LifecycleLane lane,
  required NetworkSourceHandler network,
  required AssetLoader assetLoader,
  required FileSystemService fileSystem,
  required bool coreDownloader,
}) {
  final store = SharedPreferencesInstallStateStore();
  // A completion kept for the next install outlives the isolate (#873): the
  // next start's replay restores it, and the sweep keeps its part.
  if (coreDownloader && Platform.isAndroid) {
    SmartDownloader.backgroundCompletions.attachStore(store);
  }
  return NativeV2Storage(
    store: store,
    legacy: legacy,
    lane: lane,
    openRoot: openV2Root,
    fetch: (source, part, {cancelToken, onProgress}) => switch (source) {
      NetworkSource() => network.fetchTo(
        source,
        part,
        cancelToken: cancelToken,
        onProgress: onProgress,
      ),
      AssetSource() => fetchAssetTo(
        source,
        part,
        assetLoader: assetLoader,
        fileSystem: fileSystem,
        onProgress: onProgress,
        cancelToken: cancelToken,
      ),
      BundledSource() || FileSource() => throw ArgumentError.value(
        source,
        'source',
        'not installed by install storage v2 in this release',
      ),
    },
    replay: () async =>
        !coreDownloader ||
        !Platform.isAndroid ||
        await SmartDownloader.backgroundCompletions.reconcile(),
    partIsHeld: (part) async => !coreDownloader
        ? false
        : await downloaderHoldsPart(
            part,
            taskIdFor: SmartDownloader.taskIdFor,
            holds: SmartDownloader.backgroundCompletions.holds,
            taskForId: FileDownloader().taskForId,
          ),
    forgetLegacy: (name) => forgetLegacyName(legacy, name),
    legacyCopy: (name) => legacyCopyOf(legacy, name),
  );
}

/// Core's 2.8 copy of [name] in [legacy] (never an app's `fromFile` file)
/// and its record's source, when it is there at the recorded size and no
/// other 2.8 record's copy is that file; null otherwise. What an install of
/// the same source takes over instead of downloading (PR 2c). On Windows,
/// where core's 2.8 directory is shared by every app (r21), it is not
/// movable: the install downloads, but it is still known as the active
/// model's file.
@visibleForTesting
Future<LegacyCopy?> legacyCopyOf(
  ModelRepository legacy,
  String name, {
  @visibleForTesting bool? windows,
}) async {
  final record = await legacy.loadModel(name);
  if (record == null) return null;
  final path = await _legacyCopyPath(record);
  if (path == null || await _sharedCopy(legacy, name, path)) return null;
  final file = File(path);
  if (!await file.exists() || await file.length() != record.sizeBytes) {
    return null;
  }
  return (
    path: path,
    source: record.source,
    role: record.type.name,
    movable: !(windows ?? Platform.isWindows),
  );
}

/// Where core wrote its 2.8 copy of [record]: never the pre-0.15.1
/// Documents fallback a read of the name may take on desktop (a folder
/// other apps share); null for an app's `fromFile` file.
Future<String?> _legacyCopyPath(ModelInfo record) async =>
    switch (record.source) {
      FileSource() => null,
      BundledSource() => coreCopyLocation(record),
      _ => ServiceRegistry.instance.fileSystemService.getWriteTargetPath(
        record.id,
      ),
    };

/// Whether another 2.8 record of [legacy] than [name] has its copy at
/// [path] (an Android bundled resource named as a download).
Future<bool> _sharedCopy(
  ModelRepository legacy,
  String name,
  String path,
) async {
  for (final other in await legacy.listInstalled()) {
    if (other.id != name &&
        other.source is! FileSource &&
        await _legacyCopyPath(other) == path) {
      return true;
    }
  }
  return false;
}

/// Forgets the 2.8 record [name] in [legacy] with core's copy under it (an
/// app's `fromFile` file stays, and what its install registered goes), as
/// an uninstall of that file does; nothing without a record. The copy
/// stays when another 2.8 record's copy is that file (a bundled resource
/// named as a download), and on Windows, where core's 2.8 directory is
/// shared by every app (r21). A copy that cannot be deleted (Windows keeps
/// an open file) is said in release builds, and its record goes all the
/// same: the name is install storage v2's now.
@visibleForTesting
Future<void> forgetLegacyName(
  ModelRepository legacy,
  String name, {
  @visibleForTesting bool? windows,
}) async {
  final record = await legacy.loadModel(name);
  if (record == null) return;
  if (record.source is! FileSource && !(windows ?? Platform.isWindows)) {
    final path = await _legacyCopyPath(record);
    if (path != null && !await _sharedCopy(legacy, name, path)) {
      try {
        final file = File(path);
        if (await file.exists()) await file.delete();
      } on FileSystemException catch (e) {
        warnInRelease(
          'Install storage: $path, the earlier copy of $name, could not be '
          'deleted ($e).',
        );
      }
    }
  }
  final protected = ServiceRegistry.instance.protectedFilesRegistry;
  await protected.unprotect(name);
  await protected.unregisterExternalPath(name);
  await legacy.deleteModel(name);
}

/// Whether core's downloader holds the part at [part]: a completion of its
/// task kept for the next install ([holds]), or a task the downloader still
/// has ([taskForId]). Null when the downloader does not answer within
/// [timeout], or fails to (its task store, the task id's path): the
/// recovery then keeps the part and asks no more.
@visibleForTesting
Future<bool?> downloaderHoldsPart(
  String part, {
  required Future<String> Function(String partPath) taskIdFor,
  required bool Function(String taskId) holds,
  required Future<Object?> Function(String taskId) taskForId,
  Duration timeout = const Duration(seconds: 5),
}) async {
  try {
    final taskId = await taskIdFor(part).timeout(timeout);
    if (holds(taskId)) return true;
    return await taskForId(taskId).timeout(timeout) != null;
  } on Object catch (e, st) {
    if (e is! TimeoutException) {
      warnInRelease(
        'Install storage: the downloader could not say if it '
        'holds $part ($e).',
        st,
      );
    }
    return null;
  }
}
