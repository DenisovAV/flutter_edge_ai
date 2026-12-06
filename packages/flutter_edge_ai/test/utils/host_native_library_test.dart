// The host lookup tries what the build hooks bundle first. The hooks whose
// caches it reads (flutter_edge_ai_sqlite's vec0 among them) take a local
// native/<x>/prebuilt/<host>/ before their download cache, so a host test (flutter test outside an app)
// must too. With the cache first, a library rebuilt into prebuilt/ was
// registered by the hook while the host tests loaded the older cached one.
@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:flutter_edge_ai/engine_io.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('env override, then the local paths walked up, then the cache', () {
    final candidates = hostNativeLibraryCandidates(
      libFileName: 'libX.dylib',
      envOverride: '/env/libX.dylib',
      cacheNamespace: 'x_ns',
      relativePaths: ['native/x/prebuilt/libX.dylib'],
      walkUpLevels: 3,
    );
    final cache =
        '${hostNativeCacheBase()!}/x_ns/${hostNativeDirName()!}'
        '/libX.dylib';
    final local = [
      for (final (i, c) in candidates.indexed)
        if (c.endsWith('/native/x/prebuilt/libX.dylib')) i,
    ];
    expect(candidates.first, '/env/libX.dylib');
    expect(local, [1, 2, 3]);
    expect(candidates.last, cache, reason: 'the cache comes last');
    expect(candidates, hasLength(5));
  });

  test('without relative paths: env override, then the cache', () {
    final candidates = hostNativeLibraryCandidates(
      libFileName: 'libX.so',
      envOverride: '/env/libX.so',
    );
    expect(candidates, [
      '/env/libX.so',
      '${hostNativeCacheBase()!}/${hostNativeDirName()!}/libX.so',
    ]);
  });

  test('an empty env override is not a candidate', () {
    final candidates = hostNativeLibraryCandidates(
      libFileName: 'libX.so',
      envOverride: '',
      relativePaths: ['a/libX.so'],
      walkUpLevels: 1,
    );
    expect(candidates, hasLength(2));
    expect(candidates.first, endsWith('/a/libX.so'));
  });

  test(
    'the walk stops at the workspace root, not in an enclosing checkout',
    () {
      final tmp = Directory.systemTemp.createTempSync('host_lib_');
      final cwd = Directory.current;
      addTearDown(() {
        Directory.current = cwd;
        tmp.deleteSync(recursive: true);
      });
      // outer/ is a checkout with a worktree nested inside it at outer/wt/.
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
      Directory.current = pkg;

      final candidates = hostNativeLibraryCandidates(
        libFileName: 'libX.so',
        relativePaths: ['native/libX.so'],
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
