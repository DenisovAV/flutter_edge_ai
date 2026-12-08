import 'dart:io';

import 'package:flutter_edge_ai_onnx/src/hook/local_prebuilt.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;
  late Directory cache;

  setUp(() {
    root = Directory.systemTemp.createTempSync('onnx_local_prebuilt');
    cache = Directory('${root.path}/cache')..createSync();
  });
  tearDown(() => root.deleteSync(recursive: true));

  Uri packageRoot() => Uri.directory(root.path);

  test('a build without an override still watches where one would go', () {
    // A clean clone: no native/onnx_genai/prebuilt/ at all.
    expect(
      localPrebuiltDependency(packageRoot(), 'android_arm64', cache.uri),
      Directory(root.path).uri,
    );
    Directory(
      '${root.path}/native/onnx_genai/prebuilt',
    ).createSync(recursive: true);
    expect(
      localPrebuiltDependency(packageRoot(), 'android_arm64', cache.uri),
      Directory('${root.path}/native/onnx_genai/prebuilt').uri,
    );
  });

  test('an override that exists is watched by its own path, unless the '
      'build already took its libraries from it', () {
    final override = localPrebuiltCandidate(packageRoot(), 'android_arm64')
      ..createSync(recursive: true);
    expect(
      localPrebuiltDependency(packageRoot(), 'android_arm64', cache.uri),
      override.uri,
    );
    expect(
      localPrebuiltDependency(packageRoot(), 'android_arm64', override.uri),
      isNull,
    );
  });
}
