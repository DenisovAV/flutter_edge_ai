import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// A response read no further than a limit, so a store page or a file in a
/// submitted repository cannot make the function hold an arbitrary body.
class Fetched {
  Fetched(this.statusCode, this.headers, this.bytes);

  final int statusCode;

  /// Header names in lower case, as `package:http` gives them.
  final Map<String, String> headers;

  final Uint8List bytes;

  String get body => utf8.decode(bytes, allowMalformed: true);
}

/// The body was longer than the caller allows.
class BodyTooLargeException implements Exception {
  BodyTooLargeException(this.uri, this.maxBytes);

  final Uri uri;

  final int maxBytes;

  @override
  String toString() => 'BodyTooLargeException: $uri sent more than $maxBytes bytes';
}

/// GETs [uri] and reads at most [maxBytes] of its body; a longer one is a
/// [BodyTooLargeException]. With [readBody] false the body is not read at
/// all (a check that needs only the status).
Future<Fetched> fetch(
  http.Client client,
  Uri uri, {
  Map<String, String> headers = const {},
  required int maxBytes,
  bool readBody = true,
}) async {
  final response = await client.send(http.Request('GET', uri)..headers.addAll(headers));
  if (!readBody) {
    await response.stream.listen(null).cancel();
    return Fetched(response.statusCode, response.headers, Uint8List(0));
  }
  if ((response.contentLength ?? 0) > maxBytes) {
    await response.stream.listen(null).cancel();
    throw BodyTooLargeException(uri, maxBytes);
  }
  final body = BytesBuilder(copy: false);
  // Checked before a chunk is kept, so one large chunk is never buffered;
  // throwing inside the loop cancels the subscription, so the rest of the
  // body is never read.
  await for (final chunk in response.stream) {
    if (body.length + chunk.length > maxBytes) throw BodyTooLargeException(uri, maxBytes);
    body.add(chunk);
  }
  return Fetched(response.statusCode, response.headers, body.takeBytes());
}

/// The largest JSON answer or store page read from an API.
const maxApiBytes = 8 * 1024 * 1024;

/// The largest pubspec.yaml read from a submitted repository.
const maxPubspecBytes = 256 * 1024;
