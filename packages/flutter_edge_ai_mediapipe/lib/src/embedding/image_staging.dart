import 'dart:typed_data' show Uint8List;

/// Hands an encoded image to Google's own loader, which decodes it (EXIF
/// orientation included) from a location: a temporary file natively, a
/// `blob:` URL on the web. The location is released when [use] ends, on
/// every path.
abstract interface class ImageStaging {
  Future<T> withLocation<T>(
    Uint8List bytes,
    String extension,
    Future<T> Function(String location) use,
  );
}
