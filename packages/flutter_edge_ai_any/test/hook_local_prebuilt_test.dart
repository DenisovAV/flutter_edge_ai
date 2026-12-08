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

import '../hook/build.dart'
    show archiveDigestFileName, cacheMarker, pinnedArchiveSha256;

const _target = 'linux_x86_64';
const _library = 'libany_shim.so';

void main() {
  late Directory tmp;
  late Directory home;
  late Directory packageRoot;
  late File cached;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('any_hook_override');
    home = Directory('${tmp.path}/home')..createSync();
    packageRoot = Directory('${tmp.path}/package')..createSync();
    // A clean clone: native/any_shim/ holds the build scripts, and the
    // gitignored prebuilt/ is not there.
    Directory(
      '${packageRoot.path}/native/any_shim',
    ).createSync(recursive: true);
    final cache = '${_userCache(home)}/flutter_gemma/native/any_shim';
    cached = File('$cache/$_target/$_library')
      ..createSync(recursive: true)
      ..writeAsStringSync('the pinned release');
    File(
      '$cache/$_target/$archiveDigestFileName',
    ).writeAsStringSync(pinnedArchiveSha256(_target)!);
    File(
      '$cache/${cacheMarker.fileName}',
    ).writeAsStringSync(cacheMarker.version);
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Directory override() =>
      Directory('${packageRoot.path}/native/any_shim/prebuilt/$_target');

  test('no override: the cache is bundled and the nearest existing level of '
      'where one would go is watched', () async {
    final run = await _runHook(tmp, home, packageRoot);
    expect(run.dependencies, contains(cached.uri));
    expect(
      run.dependencies,
      contains(Directory('${packageRoot.path}/native/any_shim').uri),
    );
    expect(run.stderr, isNot(contains('NOT used')));
  });

  test('an override without the library: the cache is bundled, the override '
      'itself is watched, and the build names the missing file', () async {
    override().createSync(recursive: true);
    File('${override().path}/any_shim.so').writeAsStringSync('misnamed');
    final run = await _runHook(tmp, home, packageRoot);
    expect(run.dependencies, contains(cached.uri));
    expect(run.dependencies, contains(override().uri));
    expect(
      run.stderr,
      contains(
        'flutter_edge_ai_any: the local prebuilt ${override().uri.toFilePath()} '
        'is NOT used: it lacks $_library (it holds any_shim.so).',
      ),
    );
  });

  test('a complete override is bundled', () async {
    final local = File('${override().path}/$_library')
      ..createSync(recursive: true)
      ..writeAsStringSync('a local build');
    final run = await _runHook(tmp, home, packageRoot);
    expect(run.dependencies, contains(local.uri));
    expect(run.dependencies, isNot(contains(cached.uri)));
    expect(run.stderr, contains('using LOCAL prebuilt for $_target'));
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
              packageName: 'flutter_edge_ai_any',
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
  return (dependencies: output.dependencies, stderr: '${result.stderr}');
}

Map<String, String> _homeEnvironment(Directory home) => {
  'HOME': home.path,
  'USERPROFILE': home.path,
  'LOCALAPPDATA': '${home.path}\\AppData\\Local',
};
