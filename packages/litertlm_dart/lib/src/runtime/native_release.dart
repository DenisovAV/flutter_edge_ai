// The native release this package's hook fetches: the one place the version
// is written. The hook pins the archives' SHA256s against it; the host-side
// dev lookup (runtime/host_native_library.dart) finds the hook's cache by it.

/// The `native-v*` release suffix built from LiteRT-LM `v0.21.0`
/// (`a38b9962f8f24a65b23d2d870770e43d7da2c8f6`).
const liteRtLmNativeVersion = '0.21.0';

/// The GitHub release tag the archives come from.
const liteRtLmNativeReleaseTag = 'native-v$liteRtLmNativeVersion';
