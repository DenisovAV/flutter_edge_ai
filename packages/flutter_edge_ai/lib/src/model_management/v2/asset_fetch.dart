/// An asset's bytes into an install storage v2 part (native only).
library;

import 'dart:io';

import 'package:flutter/services.dart' show MissingPluginException;
import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/handlers/fetched_file.dart';
import 'package:flutter_edge_ai/src/handlers/source_handler.dart'
    show assertInstalledFilePresent;
import 'package:flutter_edge_ai/src/infrastructure/flutter_asset_loader.dart';
import 'package:flutter_edge_ai/src/model_management/cancel_token.dart';
import 'package:flutter_edge_ai/src/services/asset_loader.dart';
import 'package:flutter_edge_ai/src/services/file_system_service.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart' show warnInRelease;
import 'package:path/path.dart' as path;

/// Writes [source]'s bytes to [targetPath] and records nothing.
///
/// A large asset is streamed by the native copy, which writes only under the
/// app's documents directory: it is copied to a temporary name there, then
/// moved to [targetPath]; the call deletes the temporary file on every
/// path it returns or throws through. A process killed during the copy
/// leaves it (`.fea_v2_*` in the documents directory): a known limit.
/// Without the native side the asset is read through the Flutter bundle.
/// [onProgress] gets percentages, 100 last; [cancelToken] is checked before
/// and after the copy, which itself cannot be stopped.
Future<FetchedFile> fetchAssetTo(
  AssetSource source,
  String targetPath, {
  required AssetLoader assetLoader,
  required FileSystemService fileSystem,
  void Function(int percent)? onProgress,
  CancelToken? cancelToken,
}) async {
  cancelToken?.throwIfCancelled();
  var written = false;
  if (assetLoader case final FlutterAssetLoader loader
      when loader.copiesIntoModelDirectory) {
    // Unique per installation file: the installation directory's digest and
    // the part's name.
    final temporary =
        '.fea_v2_${path.basename(path.dirname(targetPath))}_'
        '${path.basename(targetPath)}';
    final temporaryPath = await fileSystem.getWriteTargetPath(temporary);
    try {
      await for (final progress in loader.copyAssetToFileWithProgress(
        source.pathForLookupKey,
        temporary,
      )) {
        onProgress?.call(progress);
      }
      cancelToken?.throwIfCancelled();
      await _move(temporaryPath, targetPath);
      written = true;
    } on MissingPluginException {
      // No native side: read through the Flutter bundle below.
    } finally {
      // Outside installs/, where no sweep looks.
      try {
        final left = File(temporaryPath);
        if (await left.exists()) await left.delete();
      } on FileSystemException catch (e) {
        warnInRelease('Install storage: $temporaryPath was not deleted ($e).');
      }
    }
  }
  if (!written) {
    final bytes = await assetLoader.loadAsset(source.normalizedPath);
    await fileSystem.writeFile(targetPath, bytes);
    onProgress?.call(100);
  }
  final sizeBytes = await fileSystem.getFileSize(targetPath);
  assertInstalledFilePresent(sizeBytes, targetPath);
  return FetchedFile(sizeBytes);
}

/// A rename, or a copy and a delete across volumes.
Future<void> _move(String from, String to) async {
  final file = File(from);
  try {
    await file.rename(to);
  } on FileSystemException {
    await file.copy(to);
    await file.delete();
  }
}
