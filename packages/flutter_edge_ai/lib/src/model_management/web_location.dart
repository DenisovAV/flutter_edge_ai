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

  /// Throws [FormatException] for anything this release does not write.
  factory WebLocation.parse(String text) {
    try {
      return _parse(text);
    } on ArgumentError {
      // A malformed percent-escape.
      throw FormatException('not a web location', text);
    }
  }

  static WebLocation _parse(String text) {
    if (text == 'none') return const WebNoLocation();
    if (text.startsWith('opfs:')) {
      final name = Uri.decodeComponent(text.substring(5));
      if (name.isEmpty) throw FormatException('empty OPFS name', text);
      return WebOpfsLocation(name);
    }
    if (text.startsWith('cache:')) {
      final parts = text.substring(6).split('|');
      if (parts.length == 2 && parts.every((p) => p.isNotEmpty)) {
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

/// A Cache API entry: [key] in the cache [cacheName].
final class WebCacheLocation extends WebLocation {
  const WebCacheLocation(this.cacheName, this.key);

  final String cacheName;
  final String key;

  @override
  String encode() =>
      'cache:${Uri.encodeComponent(cacheName)}|${Uri.encodeComponent(key)}';
}

/// A file at the root of the page's OPFS.
final class WebOpfsLocation extends WebLocation {
  const WebOpfsLocation(this.name);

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
