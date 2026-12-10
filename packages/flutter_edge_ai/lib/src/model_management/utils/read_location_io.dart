import 'dart:io';
import 'dart:typed_data';

/// The bytes of the file at [path].
Future<Uint8List> readLocation(String path) => File(path).readAsBytes();

/// Natively a location is a path: `InstallationFiles.url` makes its `file:`
/// URI itself.
Future<Uri> Function(String location)? locationUrls() => null;
