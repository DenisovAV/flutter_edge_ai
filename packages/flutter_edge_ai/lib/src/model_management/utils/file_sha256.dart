/// [sha256OfFile]: natively the file's SHA-256; on the web, where core
/// checks no installed file (the browser keeps them), it is never called.
export 'file_sha256_io.dart'
    if (dart.library.js_interop) 'file_sha256_stub.dart';
