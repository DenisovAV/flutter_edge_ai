// Native arm of the connector's embedding platform seam: images go to a
// temporary file, the model path is already a file path.

import 'dart:io' show Directory, File;
import 'dart:typed_data' show Uint8List;

import 'image_staging.dart';

/// The platform's [ImageStaging]: a temporary file, deleted in `finally`.
final class PlatformImageStaging implements ImageStaging {
  const PlatformImageStaging();

  @override
  Future<T> withLocation<T>(
    Uint8List bytes,
    String extension,
    Future<T> Function(String location) use,
  ) async {
    final dir = await Directory.systemTemp.createTemp('fea_mp_img_');
    try {
      final file = File('${dir.path}/image.$extension');
      await file.writeAsBytes(bytes, flush: true);
      return await use(file.path);
    } finally {
      try {
        await dir.delete(recursive: true);
      } on Object {
        // A leftover temp directory is the OS's to clean; it must not turn a
        // finished embedding into a failure.
      }
    }
  }
}

/// A native model path is the location.
Future<String> resolveModelLocation(String modelPath) async => modelPath;

/// Nothing to release natively.
void releaseModelLocation(String modelPath, String location) {}
