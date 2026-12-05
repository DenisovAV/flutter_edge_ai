// The hook's cache is checked against the pinned archive digest, not only
// the version marker: a target directory extracted from another archive of
// the same version is fetched again.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../hook/build.dart'
    show archiveDigestFileName, cacheMatchesPin, placeExtraction;

void main() {
  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('any_hook_cache');
    File('${dir.path}/libany_shim.dylib').writeAsStringSync('an older 0.3.0');
  });
  tearDown(() => dir.deleteSync(recursive: true));

  const pin = 'aaaa';

  test('no digest file (an extraction older than the check): stale', () {
    expect(cacheMatchesPin(dir, pin), isFalse);
  });

  test('another archive\'s digest: stale', () {
    File('${dir.path}/$archiveDigestFileName').writeAsStringSync('bbbb');
    expect(cacheMatchesPin(dir, pin), isFalse);
  });

  test('the pinned digest: served from the cache', () {
    File('${dir.path}/$archiveDigestFileName').writeAsStringSync('$pin\n');
    expect(cacheMatchesPin(dir, pin), isTrue);
  });

  test('no pin for the target: never served from the cache', () {
    File('${dir.path}/$archiveDigestFileName').writeAsStringSync(pin);
    expect(cacheMatchesPin(dir, null), isFalse);
  });

  group('placeExtraction', () {
    late Directory root;
    late Directory tmp;
    late Directory target;
    bool hasLib(Directory d) =>
        File('${d.path}/libany_shim.dylib').existsSync();
    setUp(() {
      root = Directory.systemTemp.createTempSync('any_hook_place');
      tmp = Directory('${root.path}/.tmp')..createSync();
      File('${tmp.path}/libany_shim.dylib').writeAsStringSync('new');
      File('${tmp.path}/$archiveDigestFileName').writeAsStringSync(pin);
      target = Directory('${root.path}/macos_arm64');
    });
    tearDown(() => root.deleteSync(recursive: true));

    test('an empty target gets the extraction', () {
      placeExtraction(tmp, target, pin, hasLib);
      expect(
        File('${target.path}/libany_shim.dylib').readAsStringSync(),
        'new',
      );
    });

    test('a target another run filled from the pinned archive is kept', () {
      target.createSync();
      final theirs = File('${target.path}/libany_shim.dylib')
        ..writeAsStringSync('theirs');
      File('${target.path}/$archiveDigestFileName').writeAsStringSync(pin);
      placeExtraction(tmp, target, pin, hasLib);
      expect(theirs.readAsStringSync(), 'theirs');
    });

    test('a stale target is replaced', () {
      target.createSync();
      File('${target.path}/libany_shim.dylib').writeAsStringSync('old');
      File('${target.path}/$archiveDigestFileName').writeAsStringSync('bbbb');
      placeExtraction(tmp, target, pin, hasLib);
      expect(
        File('${target.path}/libany_shim.dylib').readAsStringSync(),
        'new',
      );
    });
  });
}
