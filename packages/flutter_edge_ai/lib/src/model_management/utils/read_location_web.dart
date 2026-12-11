import 'dart:typed_data';

import 'package:flutter_edge_ai/src/model_management/installation_files.dart'
    show FileUrls;
import 'package:flutter_edge_ai/src/infrastructure/web_js_interop.dart'
    show readWebFileBytes, webFileUrls;

/// The bytes at an installed web file's location (a download's URL, a
/// bundled path, or `opfs://<name>`), read through the browser; a failure
/// is a [StateError] naming it.
Future<Uint8List> readLocation(String location) => readWebFileBytes(location);

/// For one lease's files: a URL `fetch` loads for each location, freed by
/// its `release`.
FileUrls? locationUrls() => webFileUrls();
