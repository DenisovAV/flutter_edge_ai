import 'dart:js_interop';
import 'dart:typed_data';

/// The bytes at [url] (a `blob:` URL or the download's), read through the
/// browser.
Future<Uint8List> readLocation(String url) async {
  final response = await _fetch(url).toDart;
  if (!response.ok) {
    throw StateError('Reading $url failed: HTTP ${response.status}.');
  }
  return (await response.arrayBuffer().toDart).toDart.asUint8List();
}

@JS('fetch')
external JSPromise<_FetchResponse> _fetch(String url);

extension type _FetchResponse._(JSObject _) implements JSObject {
  external bool get ok;
  external int get status;
  external JSPromise<JSArrayBuffer> arrayBuffer();
}
