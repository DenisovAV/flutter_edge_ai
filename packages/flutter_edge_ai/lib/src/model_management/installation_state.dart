/// What state an installation is in (design 4.4), as
/// `FlutterEdgeAi.listInstallations` reports it and its manifest records it.
enum InstallationState {
  /// Installed by this release: ready to be made active.
  installed,

  /// Installed by an earlier release of the app, which core reads by its
  /// install records: listed and uninstallable by its id, not made active
  /// by it.
  legacy,

  /// A file it needs is missing or changed: listed and uninstallable, never
  /// made active; installing it again repairs it.
  damaged,

  /// Being uninstalled.
  removing,
}
