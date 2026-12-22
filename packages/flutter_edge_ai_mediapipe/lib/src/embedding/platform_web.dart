// Web arm: images become a `blob:` URL (revoked in `finally`), and a model
// path core registered (`opfs://…`) becomes a URL `fetch()` can open.

import 'dart:js_interop';
import 'dart:typed_data' show Uint8List;

import 'package:flutter_edge_ai/engine_web.dart' show resolveWebModelUrl;

import 'image_staging.dart';

@JS('Blob')
extension type _Blob._(JSObject _) implements JSObject {
  external factory _Blob(JSArray<JSAny> parts, _BlobOptions options);
}

extension type _BlobOptions._(JSObject _) implements JSObject {
  external factory _BlobOptions({String type});
}

@JS('URL.createObjectURL')
external JSString _createObjectUrl(JSAny blob);

@JS('URL.revokeObjectURL')
external void _revokeObjectUrl(JSString url);

/// The platform's [ImageStaging]: a `blob:` URL, revoked in `finally`.
final class PlatformImageStaging implements ImageStaging {
  const PlatformImageStaging();

  @override
  Future<T> withLocation<T>(
    Uint8List bytes,
    String extension,
    Future<T> Function(String location) use,
  ) async {
    final blob = _Blob(
      // A copy: core hands over an unmodifiable view, which DDC's `toJS`
      // refuses (it needs a NativeUint8List).
      [Uint8List.fromList(bytes).toJS].toJS,
      _BlobOptions(type: 'image/$extension'),
    );
    final url = _createObjectUrl(blob);
    try {
      return await use(url.toDart);
    } finally {
      _revokeObjectUrl(url);
    }
  }
}

/// `opfs://<file>` becomes a `blob:` URL of that file; any other path is
/// returned as it is.
Future<String> resolveModelLocation(String modelPath) =>
    resolveWebModelUrl(modelPath);

/// Revokes the `blob:` URL [resolveModelLocation] made, never a path core
/// registered.
void releaseModelLocation(String modelPath, String location) {
  if (location != modelPath && location.startsWith('blob:')) {
    _revokeObjectUrl(location.toJS);
  }
}
