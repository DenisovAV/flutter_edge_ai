/// [zlibCompress]: a zlib stream of the bytes: dart:io's deflate natively,
/// stored blocks on the web.
library;

export 'zlib_compress_io.dart'
    if (dart.library.js_interop) 'zlib_compress_web.dart';
