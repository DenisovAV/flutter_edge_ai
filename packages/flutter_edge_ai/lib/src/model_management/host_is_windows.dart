/// Whether the process runs on Windows: never on the web.
library;

export 'host_is_windows_web.dart'
    if (dart.library.io) 'host_is_windows_io.dart';
