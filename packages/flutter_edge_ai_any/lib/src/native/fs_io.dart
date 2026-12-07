// The few file-system facts the provider needs, on dart:io.
import 'dart:io';

/// Whether this process runs on Android.
bool get hostIsAndroid => Platform.isAndroid;

/// [path] made absolute, without `.`/`..` segments.
String absolutePath(String path) {
  final p = File(path).absolute.uri.normalizePath().toFilePath();
  return p.length > 1 && p.endsWith(Platform.pathSeparator)
      ? p.substring(0, p.length - 1)
      : p;
}

void ensureDirectory(String path) =>
    Directory(path).createSync(recursive: true);

bool fileExists(String path) => File(path).existsSync();

/// Deletes [path] and everything below it; absent is fine.
void deleteDirectory(String path) {
  final d = Directory(path);
  if (d.existsSync()) d.deleteSync(recursive: true);
}
