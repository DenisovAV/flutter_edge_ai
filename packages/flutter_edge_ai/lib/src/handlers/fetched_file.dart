/// A file a handler has written to the path it was given, not yet recorded
/// as installed (install storage v2 records it in a manifest).
final class FetchedFile {
  FetchedFile(this.sizeBytes, {Future<void> Function()? recorded})
    : _recorded = recorded;

  /// The size of the file written.
  final int sizeBytes;

  final Future<void> Function()? _recorded;

  /// Tells the handler the file is now recorded: a download that finished
  /// while the app was closed (#873) and was used instead of downloading is
  /// used up. Called once the manifest naming the file is written.
  Future<void> recorded() async => _recorded?.call();
}
