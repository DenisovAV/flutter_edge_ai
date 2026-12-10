/// What state an installation is in (design 4.4), as
/// `FlutterEdgeAi.listInstallations` reports it and its manifest records it.
enum InstallationState {
  /// Installed by this release: ready to be made active.
  installed,

  /// A model with no installation of its own, one entry per file, read
  /// from its install record: installed by an earlier release of the app,
  /// with `fromFile` or `fromBundled`, or on the web. Its id uninstalls that
  /// file; it is not made active by it.
  legacy,

  /// A file it needs is gone (`uninstallModel` of that file): listed and
  /// uninstallable, never made active; installing it again repairs it.
  damaged,

  /// Being uninstalled.
  removing,
}
