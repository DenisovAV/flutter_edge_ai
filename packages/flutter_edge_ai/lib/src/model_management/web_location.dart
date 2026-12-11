/// Where a web install stored a file's bytes, recorded with its record
/// (`location` in the record's JSON, design 11, B124) so its uninstall
/// deletes exactly that, whatever the page's storage mode is then.
///
/// - `cache:<cache name>|<key>`: a Cache API entry, each part
///   percent-encoded;
/// - `opfs:<name>`: a file at the root of the page's OPFS, percent-encoded;
/// - `none`: nothing stored (a page with caching off).
sealed class WebLocation {
  const WebLocation();

  /// The location [text] encodes. Only the text [encode] writes is read, so
  /// two texts of one location never differ; anything else (another form,
  /// a later release's) throws [FormatException].
  factory WebLocation.parse(String text) {
    final WebLocation location;
    try {
      location = _read(text);
    } on ArgumentError {
      // A malformed percent-escape, or a field the constructors refuse.
      throw FormatException('not a web location', text);
    }
    if (location.encode() != text) {
      throw FormatException('not a web location', text);
    }
    return location;
  }

  static WebLocation _read(String text) {
    if (text == 'none') return const WebNoLocation();
    if (text.startsWith('opfs:')) {
      return WebOpfsLocation(Uri.decodeComponent(text.substring(5)));
    }
    if (text.startsWith('cache:')) {
      final parts = text.substring(6).split('|');
      if (parts.length == 2) {
        return WebCacheLocation(
          Uri.decodeComponent(parts[0]),
          Uri.decodeComponent(parts[1]),
        );
      }
    }
    throw FormatException('not a web location', text);
  }

  /// [WebLocation.parse], or null for text this release does not write.
  static WebLocation? tryParse(String text) {
    try {
      return WebLocation.parse(text);
    } on FormatException {
      return null;
    }
  }

  /// The text stored in the record.
  String encode();
}

/// A Cache API entry: [key] in the cache [cacheName], neither empty.
final class WebCacheLocation extends WebLocation {
  WebCacheLocation(this.cacheName, this.key) {
    if (cacheName.isEmpty) {
      throw ArgumentError.value(cacheName, 'cacheName', 'is empty');
    }
    if (key.isEmpty) throw ArgumentError.value(key, 'key', 'is empty');
  }

  final String cacheName;
  final String key;

  @override
  String encode() =>
      'cache:${Uri.encodeComponent(cacheName)}|${Uri.encodeComponent(key)}';
}

/// The OPFS root file name a record named [name] streams to: [name] with
/// `%` and `/` escaped (a custom model's files are recorded as
/// `custom.<model>/<file>`), one-to-one, so distinct names never share a
/// file. A name without either is itself.
String opfsFileNameOf(String name) =>
    name.replaceAll('%', '%25').replaceAll('/', '%2F');

/// A file at the root of the page's OPFS: [name] is not empty and has no
/// `/` (a root entry; a path in a directory is not one this release
/// writes or deletes).
final class WebOpfsLocation extends WebLocation {
  WebOpfsLocation(this.name) {
    if (name.isEmpty || name.contains('/')) {
      throw ArgumentError.value(name, 'name', 'is not an OPFS root file name');
    }
  }

  final String name;

  @override
  String encode() => 'opfs:${Uri.encodeComponent(name)}';
}

/// Nothing stored.
final class WebNoLocation extends WebLocation {
  const WebNoLocation();

  @override
  String encode() => 'none';
}
