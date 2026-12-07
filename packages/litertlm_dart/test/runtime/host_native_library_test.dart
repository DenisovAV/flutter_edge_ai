// The host lookup tries what the build hook bundles first: hook/build.dart
// takes a local native/litert_lm/prebuilt/<host>/ before its download cache,
// so a host test (flutter test or dart test outside an app) must too. With
// the cache first, a rebuilt archive dropped into prebuilt/ under the same
// release tag was bundled by the hook while host tests loaded the old cached
// dylib: an int8 STT GPU check ran against the published bytes (2026-12-06).
@TestOn('mac-os || linux')
library;

import 'dart:io';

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
      walkUpLevels: 2,
    );
    final cacheBase = hostNativeCacheBase()!;
    expect(candidates.first, '/env/libX.dylib');
    final cache = candidates.indexWhere((c) => c.startsWith(cacheBase));
    final local = [
      for (final (i, c) in candidates.indexed)
        if (c.endsWith('native/prebuilt/libX.dylib')) i,
    ];
    // Two levels from any working directory below the workspace root.
    expect(local, hasLength(2));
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

  test(
    'the walk stops at the workspace root, not in an enclosing checkout',
    () {
      // A worktree nested inside another checkout: the outer checkout's
      // prebuilt is not what this one's hook bundles.
      final tmp = Directory.systemTemp.createTempSync('host_lib_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final outer = Directory('${tmp.path}/outer')..createSync();
      File(
        '${outer.path}/pubspec.yaml',
      ).writeAsStringSync('name: root\nworkspace:\n  - packages/p\n');
      final wt = Directory('${outer.path}/wt')..createSync();
      File(
        '${wt.path}/pubspec.yaml',
      ).writeAsStringSync('name: root\nworkspace:\n  - packages/p\n');
      final pkg = Directory('${wt.path}/packages/p')
        ..createSync(recursive: true);
      File('${pkg.path}/pubspec.yaml').writeAsStringSync('name: p\n');
      // Not Directory.current: it is process-wide, and dart test runs other
      // files' tests, which read relative paths, at the same time.
      final candidates = hostNativeLibraryCandidates(
        libFileName: 'libX.so',
        relativePaths: ['native/libX.so'],
        from: pkg,
      );
      final roots = [
        for (final c in candidates)
          if (c.endsWith('/native/libX.so'))
            Directory(
              c.substring(0, c.length - '/native/libX.so'.length),
            ).resolveSymbolicLinksSync(),
      ];
      expect(roots, [
        pkg.resolveSymbolicLinksSync(),
        Directory('${wt.path}/packages').resolveSymbolicLinksSync(),
        wt.resolveSymbolicLinksSync(),
      ]);
    },
  );
}
