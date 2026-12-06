// The host lookup tries what the build hook bundles first: hook/build.dart
// takes a local native/litert_lm/prebuilt/<host>/ before its download cache,
// so a host test (flutter test or dart test outside an app) must too. With
// the cache first, a rebuilt archive dropped into prebuilt/ under the same
// release tag was bundled by the hook while host tests loaded the old cached
// dylib: an int8 STT GPU check ran against the published bytes (2026-12-06).
@TestOn('mac-os || linux')
library;

import 'package:litertlm_dart/src/ffi/litert_bindings.dart';
import 'package:litertlm_dart/src/runtime/host_native_library.dart';
import 'package:test/test.dart';

void main() {
  test('env override, then the local prebuilt walked up, then the cache', () {
    final candidates = hostNativeLibraryCandidates(
      libFileName: 'libX.dylib',
      envOverride: '/env/libX.dylib',
      cacheNamespace: 'native-v9',
      relativePaths: ['native/prebuilt/libX.dylib'],
      walkUpLevels: 3,
    );
    final cacheBase = hostNativeCacheBase()!;
    expect(candidates.first, '/env/libX.dylib');
    final cache = candidates.indexWhere((c) => c.startsWith(cacheBase));
    final local = [
      for (final (i, c) in candidates.indexed)
        if (c.endsWith('native/prebuilt/libX.dylib')) i,
    ];
    expect(local, hasLength(3));
    expect(cache, candidates.length - 1, reason: 'the cache comes last');
    expect(local.every((i) => i > 0 && i < cache), isTrue);
  });

  test('the LiteRT C API loader tries the prebuilt before the cache', () {
    final candidates = liteRtLmHostLibraryCandidates();
    final cacheBase = hostNativeCacheBase()!;
    final cache = candidates.indexWhere((c) => c.startsWith(cacheBase));
    final prebuilt = candidates.indexWhere(
      (c) => c.contains('native/litert_lm/prebuilt/'),
    );
    expect(cache, isNot(-1));
    expect(prebuilt, isNot(-1));
    expect(prebuilt, lessThan(cache));
  });
}
