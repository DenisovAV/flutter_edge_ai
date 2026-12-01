/// The v2 root: the directory every new installation of 2.9.0 goes under,
/// as `installs/<installationId>/` (design 4.6). Created in 2.9.0's first
/// PR; nothing is written into it until PR M and PR 8b.
abstract interface class V2Root {
  /// Creates the root and its `installs/` directory, and on iOS and macOS
  /// sets the backup exclusion on the root. Throws [V2RootException] when it
  /// cannot (before the first unlock, no storage).
  Future<void> open();

  /// The root's absolute path, once [open] has completed; a [StateError]
  /// before, or after an [open] that failed.
  String get path;
}

/// The v2 root could not be opened.
final class V2RootException implements Exception {
  V2RootException(this.message, {this.cause});

  final String message;
  final Object? cause;

  @override
  String toString() =>
      'V2RootException: $message${cause == null ? '' : ' ($cause)'}';
}
