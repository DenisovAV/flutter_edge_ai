import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// App code calling the experimental refs with no ignore.
const _appCode = '''
import 'package:genkit_flutter_edge_ai/genkit_flutter_edge_ai.dart';

final imageRef = flutterEdgeAi.imageGenerator();
final deciderRef = flutterEdgeAi.decider('route');
''';

/// The Flutter SDK running this test: `FLUTTER_ROOT` when the tool sets it,
/// else the SDK `flutter_tester` (`Platform.resolvedExecutable`) belongs to,
/// `<sdk>/bin/cache/artifacts/engine/<platform>/flutter_tester`.
Directory _flutterRoot() {
  final env = Platform.environment['FLUTTER_ROOT'];
  if (env != null && env.isNotEmpty) return Directory(env);
  var dir = File(Platform.resolvedExecutable).parent;
  for (var i = 0; i < 5; i++) {
    dir = dir.parent;
  }
  return dir;
}

/// Decision 3: `@experimental` on the image generation and decider refs
/// reaches an app: analyzing code that calls them, with no ignore, reports
/// `experimental_member_use` at each call. The app is its own package under
/// the system temp directory (the analyzer does not report the diagnostic
/// inside the package that declares the member, and a file in the working
/// tree would break a parallel `flutter analyze`), resolved offline against
/// this checkout's packages, and deleted afterwards.
void main() {
  test(
    'calling imageGenerator() and decider() is experimental_member_use',
    () async {
      final root = _flutterRoot();
      final flutter = '${root.path}/bin/flutter';
      final dart = '${root.path}/bin/dart';
      expect(File(dart).existsSync(), isTrue, reason: 'no SDK at $root');
      // ignore: avoid_print
      print(
        'SDK used: ${root.path} (FLUTTER_ROOT='
        '${Platform.environment['FLUTTER_ROOT']}, '
        'resolvedExecutable=${Platform.resolvedExecutable})',
      );

      // example/ -> the package and its workspace siblings.
      final package = Directory.current.parent.absolute;
      final packages = package.parent;
      final overrides = [
        for (final name in [
          'genkit_flutter_edge_ai',
          'genkit_hybrid',
          'flutter_edge_ai',
        ])
          '  $name:\n    path: ${packages.path}/$name',
      ].join('\n');

      final app = await Directory.systemTemp.createTemp('experimental_refs_');
      try {
        await File('${app.path}/pubspec.yaml').writeAsString('''
name: experimental_refs_check
publish_to: none
environment:
  sdk: '>=3.12.0 <4.0.0'
dependencies:
  flutter:
    sdk: flutter
  genkit_flutter_edge_ai:
    path: ${package.path}
dependency_overrides:
$overrides
''');
        await Directory('${app.path}/lib').create();
        await File('${app.path}/lib/app.dart').writeAsString(_appCode);

        final get = await Process.run(flutter, [
          'pub',
          'get',
          '--offline',
        ], workingDirectory: app.path);
        expect(get.exitCode, 0, reason: '${get.stdout}${get.stderr}');

        final result = await Process.run(dart, [
          'analyze',
          '--format=machine',
          'lib',
        ], workingDirectory: app.path);
        final output = '${result.stdout}${result.stderr}';
        final hits = output
            .split('\n')
            .where((line) => line.contains('EXPERIMENTAL_MEMBER_USE'))
            .toList();
        expect(hits, hasLength(2), reason: output);
      } finally {
        await app.delete(recursive: true);
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
