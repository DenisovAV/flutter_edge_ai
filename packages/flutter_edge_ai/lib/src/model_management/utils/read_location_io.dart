import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/src/model_management/installation_files.dart'
    show FileUrls;

/// The bytes of the file at [path].
Future<Uint8List> readLocation(String path) => File(path).readAsBytes();

/// Natively a location is a path: `InstallationFiles.url` makes its `file:`
/// URI itself.
FileUrls? locationUrls() => null;
