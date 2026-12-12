/// [readLocation]: the bytes at a file's location as core resolves it:
/// natively a path, on the web the URL the browser serves it at.
library;

export 'read_location_io.dart'
    if (dart.library.js_interop) 'read_location_web.dart';
