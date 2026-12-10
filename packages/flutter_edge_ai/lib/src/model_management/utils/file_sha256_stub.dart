/// The web has no file path to read: core checks no installed file there.
Future<String> sha256OfFile(String path) =>
    throw UnsupportedError('Installed files are not hashed on the web.');
