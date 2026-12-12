// The native release this package's hook fetches: the one place the version
// is written. The hook pins the archives' SHA256s against it; the host-side
// dev lookup (runtime/host_native_library.dart) finds the hook's cache by it.

/// The `native-v*` release suffix: a pre-release built from LiteRT-LM main
/// 9fb36391, the tree of upstream's 0.21.0-nightly.20261211 (before 0.21.0 is
/// tagged; the date is the nightly's).
const liteRtLmNativeVersion = '0.21.0-dev.20261211';

/// The GitHub release tag the archives come from.
const liteRtLmNativeReleaseTag = 'native-v$liteRtLmNativeVersion';
