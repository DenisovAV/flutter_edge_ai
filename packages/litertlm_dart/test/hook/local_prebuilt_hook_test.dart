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
import 'package:hooks/hooks.dart';
import 'package:litertlm_dart/src/runtime/native_release.dart';
import 'package:test/test.dart';

const _target = 'linux_x86_64';
const _library = 'libLiteRtLm.so';

void main() {
  late Directory tmp;
  late Directory home;
  late Directory packageRoot;
  late File cached;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('litertlm_hook_override');
    home = Directory('${tmp.path}/home')..createSync();
    packageRoot = Directory('${tmp.path}/package')..createSync();
    // A clean clone: native/litert_lm/ holds the build scripts, and the
    // gitignored prebuilt/ is not there.
    Directory(
      '${packageRoot.path}/native/litert_lm',
    ).createSync(recursive: true);
    final cache =
        '${_userCache(home)}/litertlm_dart/native/$liteRtLmNativeReleaseTag';
    cached = File('$cache/$_target/$_library')
      ..createSync(recursive: true)
      ..writeAsStringSync('the pinned release');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Directory override() =>
      Directory('${packageRoot.path}/native/litert_lm/prebuilt/$_target');

  test('no override: the cache is bundled and the nearest existing level of '
      'where one would go is watched', () async {
    final run = await _runHook(tmp, home, packageRoot);
    expect(run.dependencies, contains(cached.uri));
    expect(
      run.dependencies,
      contains(Directory('${packageRoot.path}/native/litert_lm').uri),
    );
    expect(run.stderr, isNot(contains('NOT used')));
  });

  test('an override without the library: the cache is bundled, the override '
      'itself is watched, and the build names the missing file', () async {
    override().createSync(recursive: true);
    File('${override().path}/libLiteRtLm.dylib').writeAsStringSync('misnamed');
    final run = await _runHook(tmp, home, packageRoot);
    expect(run.dependencies, contains(cached.uri));
    expect(run.dependencies, contains(override().uri));
    expect(
      run.stderr,
      contains(
        'litertlm_dart: the local prebuilt ${override().uri.toFilePath()} '
        'is NOT used: it lacks $_library (it holds libLiteRtLm.dylib).',
      ),
    );
  });

  test('a complete override is bundled', () async {
    final local = [
      for (final name in [_library, ..._companions])
        File('${override().path}/$name')
          ..createSync(recursive: true)
          ..writeAsStringSync('a local build'),
    ];
    final run = await _runHook(tmp, home, packageRoot);
    expect(run.dependencies, containsAll([for (final f in local) f.uri]));
    expect(run.dependencies, isNot(contains(cached.uri)));
    expect(run.stderr, isNot(contains('NOT used')));
    expect(run.stderr, isNot(contains('lacks')));
  });

  test('an override with libLiteRtLm but not every library the release '
      'archive holds is bundled, and the build names what it lacks', () async {
    final local = File('${override().path}/$_library')
      ..createSync(recursive: true)
      ..writeAsStringSync('a local build');
    File('${override().path}/libLiteRt.so').writeAsStringSync('a local build');
    final run = await _runHook(tmp, home, packageRoot);
    expect(run.dependencies, contains(local.uri));
    expect(run.dependencies, isNot(contains(cached.uri)));
    expect(
      run.stderr,
      contains(
        'litertlm_dart: the local prebuilt ${override().uri.toFilePath()} '
        'lacks libStreamProxy.so, libLiteRtWebGpuAccelerator.so, '
        'libwebgpu_dawn.so, which the release archive for $_target holds; '
        'the app is built without them.',
      ),
    );
  });
}

/// What the Linux x64 release archive holds besides libLiteRtLm (see
/// verify_tarball_manifest.sh's REQUIRED).
const _companions = [
  'libStreamProxy.so',
  'libLiteRtWebGpuAccelerator.so',
  'libLiteRt.so',
  'libwebgpu_dawn.so',
];

/// The per-user cache directory the hook resolves under [home].
String _userCache(Directory home) => Platform.isWindows
    ? '${home.path}\\AppData\\Local'
    : Platform.isMacOS
    ? '${home.path}/Library/Caches'
    : '${home.path}/.cache';

/// The Dart that runs the hook: the SDK of the Flutter running the tests, or
/// the Dart running them.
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
              packageName: 'litertlm_dart',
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
