// hook/build.dart itself, run in a child process for a Linux x64 build of a
// package root with and without a local prebuilt override, its download
// cache seeded under a HOME of the test's own: what the build watches decides
// whether an override added or completed later reaches the app, and what it
// says is how a developer learns an override was passed over.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks/hooks.dart';

import '../../hook/build.dart' show hookLibraries;

final _bundle = hookLibraries(OS.linux, Architecture.x64)!;

void main() {
  late Directory tmp;
  late Directory home;
  late Directory packageRoot;
  late List<File> cached;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('onnx_hook_override');
    home = Directory('${tmp.path}/home')..createSync();
    packageRoot = Directory('${tmp.path}/package')..createSync();
    // A clean clone: native/onnx_genai/ is there, the gitignored prebuilt/
    // is not.
    Directory(
      '${packageRoot.path}/native/onnx_genai',
    ).createSync(recursive: true);
    final cache =
        '${_userCache(home)}/flutter_gemma/native/onnx_genai/'
        '${_bundle.dirName}/${_bundle.cacheVersion}';
    cached = [
      for (final name in _bundle.files)
        File('$cache/$name')
          ..createSync(recursive: true)
          ..writeAsStringSync('the pinned release'),
    ];
    File(
      '$cache/.version',
    ).writeAsStringSync(jsonEncode({'version': _bundle.cacheVersion}));
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Directory override() => Directory(
    '${packageRoot.path}/native/onnx_genai/prebuilt/${_bundle.dirName}',
  );

  test('no override: the cache is bundled and the nearest existing level of '
      'where one would go is watched', () async {
    final run = await _runHook(tmp, home, packageRoot);
    expect(run.dependencies, containsAll([for (final f in cached) f.uri]));
    expect(
      run.dependencies,
      contains(Directory('${packageRoot.path}/native/onnx_genai').uri),
    );
    expect(run.stderr, isNot(contains('NOT used')));
  });

  test(
    'an override with one library misnamed: the cache is bundled, the '
    'override itself is watched, and the build names the missing file',
    () async {
      final [ort, genai] = _bundle.files;
      override().createSync(recursive: true);
      File('${override().path}/$ort').writeAsStringSync('a local build');
      File('${override().path}/$genai.bak').writeAsStringSync('misnamed');
      final run = await _runHook(tmp, home, packageRoot);
      expect(run.dependencies, containsAll([for (final f in cached) f.uri]));
      expect(run.dependencies, contains(override().uri));
      expect(
        run.stderr,
        contains(
          'flutter_edge_ai_onnx: the local prebuilt ${override().uri.toFilePath()} '
          'is NOT used: it lacks $genai (it holds '
          '${([ort, '$genai.bak']..sort()).join(', ')}).',
        ),
      );
    },
  );

  test('a complete override is bundled', () async {
    final local = [
      for (final name in _bundle.files)
        File('${override().path}/$name')
          ..createSync(recursive: true)
          ..writeAsStringSync('a local build'),
    ];
    final run = await _runHook(tmp, home, packageRoot);
    expect(run.dependencies, containsAll([for (final f in local) f.uri]));
    for (final f in cached) {
      expect(run.dependencies, isNot(contains(f.uri)));
    }
    expect(run.stderr, isNot(contains('NOT used')));
  });
}

/// The per-user cache directory the hook resolves under [home].
String _userCache(Directory home) => Platform.isWindows
    ? '${home.path}\\AppData\\Local'
    : Platform.isMacOS
    ? '${home.path}/Library/Caches'
    : '${home.path}/.cache';

/// The Dart that runs the hook: `flutter test` runs in flutter_tester, so the
/// SDK of the Flutter running it.
String _dart() {
  final root = Platform.environment['FLUTTER_ROOT'];
  if (root == null) return Platform.resolvedExecutable;
  return '$root/bin/cache/dart-sdk/bin/dart${Platform.isWindows ? '.exe' : ''}';
}

Future<({List<Uri> dependencies, String stderr})> _runHook(
  Directory tmp,
  Directory home,
  Directory packageRoot,
) async {
  final work = Directory('${tmp.path}/run')..createSync();
  final input =
      (BuildInputBuilder()
            ..setupShared(
              packageRoot: packageRoot.uri,
              packageName: 'flutter_edge_ai_onnx',
              outputFile: work.uri.resolve('output.json'),
              outputDirectoryShared: work.uri.resolve('shared/'),
            )
            ..setupBuildInput()
            ..config.setupBuild(linkingEnabled: false)
            ..addExtension(
              CodeAssetExtension(
                targetOS: OS.linux,
                targetArchitecture: Architecture.x64,
                linkModePreference: LinkModePreference.dynamic,
              ),
            ))
          .build();
  final inputFile = File('${work.path}/input.json')
    ..writeAsStringSync(jsonEncode(input.json));
  final result = await Process.run(_dart(), [
    File('hook/build.dart').absolute.path,
    '--config=${inputFile.path}',
  ], environment: _homeEnvironment(home));
  expect(result.exitCode, 0, reason: '${result.stderr}');
  final output = BuildOutput(
    jsonDecode(File.fromUri(input.outputFile).readAsStringSync())
        as Map<String, Object?>,
  );
  work.deleteSync(recursive: true);
  // The hook names an override's files as `<dir>/` + `/<name>`; the double
  // slash is the same file.
  return (
    dependencies: [
      for (final uri in output.dependencies)
        uri.replace(path: uri.path.replaceAll(RegExp('/+'), '/')),
    ],
    stderr: '${result.stderr}',
  );
}

Map<String, String> _homeEnvironment(Directory home) => {
  'HOME': home.path,
  'USERPROFILE': home.path,
  'LOCALAPPDATA': '${home.path}\\AppData\\Local',
};
