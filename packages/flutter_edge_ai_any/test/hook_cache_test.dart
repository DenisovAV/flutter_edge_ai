// The hook's cache is checked against the pinned archive digest, not only
// the version marker: a target directory extracted from another archive of
// the same version is fetched again.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../hook/build.dart' show archiveDigestFileName, cacheMatchesPin;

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
}
