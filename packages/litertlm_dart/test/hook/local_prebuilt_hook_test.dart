// hook/build.dart itself, run in a child process for a Linux x64 build of a
// package root with and without a local prebuilt override, its download
// cache seeded under a HOME of the test's own and every proxy pointed at a
// closed port, so the hook cannot download: what the build watches decides
// whether an override added later reaches the app, and an override that
// exists without every library fails the build.
@TestOn('vm')
// Above the 2-minute kill in _runHook, so the kill, not the test runner's
// default 30 s, ends a hung hook.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:code_assets/code_assets.dart';

import 'package:hooks/hooks.dart';
import 'package:litertlm_dart/src/runtime/native_release.dart';
import 'package:test/test.dart';

const _package = 'litertlm_dart';

/// What a Linux x64 build takes from a local override, in the order the hook
/// names them: what the release archive holds.
const _libraries = [
  'libLiteRtLm.so',
  'libStreamProxy.so',
  'libLiteRtWebGpuAccelerator.so',
  'libLiteRt.so',
  'libwebgpu_dawn.so',
];

/// The pinned release for Linux x64 in the download cache under [home]: the
/// hook takes the cache on libLiteRtLm's presence.
List<File> _seedCache(Directory home) {
  final cache =
      '${_userCache(home)}/litertlm_dart/native/$liteRtLmNativeReleaseTag';
  return [
    File('$cache/linux_x86_64/libLiteRtLm.so')
      ..createSync(recursive: true)
      ..writeAsStringSync('the pinned release'),
  ];
}

void main() {
  late Directory tmp;
  late Directory home;
  late Directory packageRoot;
  late List<File> cached;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('litertlm_hook_override');
    home = Directory('${tmp.path}/home')..createSync();
    packageRoot = Directory('${tmp.path}/package')..createSync();
    // A clean clone: native/litert_lm/ is there, the gitignored prebuilt/ is not.
    Directory(
      '${packageRoot.path}/native/litert_lm',
    ).createSync(recursive: true);
    cached = _seedCache(home);
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Directory override() =>
      Directory('${packageRoot.path}/native/litert_lm/prebuilt/linux_x86_64');

  test('no override: the cache is bundled and the nearest existing level of '
      'where one would go is watched', () async {
    final run = await _runHook(tmp, home, packageRoot);
    expect(run.exitCode, 0, reason: run.stderr);
    expect(run.dependencies, containsAll([for (final f in cached) f.uri]));
    expect(
      run.dependencies,
      contains(Directory('${packageRoot.path}/native/litert_lm').uri),
    );
  });

  test('an override without every library fails the build, naming the '
      'directory and what it lacks', () async {
    File('${override().path}/libLiteRtLm.dylib')
      ..createSync(recursive: true)
      ..writeAsStringSync('misnamed');
    final run = await _runHook(tmp, home, packageRoot);
    expect(run.exitCode, isNot(0));
    expect(
      run.stderr,
      contains(
        'error: litertlm_dart: the local prebuilt override '
        '${override().uri.toFilePath()} lacks ${_libraries.join(', ')}. Add the missing '
        'files, or remove the directory.',
      ),
    );
  });

  test('an override with libLiteRtLm but not every other library a Linux '
      'build takes from it fails the build, naming them', () async {
    for (final name in ['libLiteRtLm.so', 'libLiteRt.so']) {
      File('${override().path}/$name')
        ..createSync(recursive: true)
        ..writeAsStringSync('a local build');
    }
    final run = await _runHook(tmp, home, packageRoot);
    expect(run.exitCode, isNot(0));
    expect(
      run.stderr,
      contains(
        'error: litertlm_dart: the local prebuilt override '
        '${override().uri.toFilePath()} lacks libStreamProxy.so, '
        'libLiteRtWebGpuAccelerator.so, libwebgpu_dawn.so. Add the missing '
        'files, or remove the directory.',
      ),
    );
  });

  test('a complete override is bundled', () async {
    final local = [
      for (final name in _libraries)
        File('${override().path}/$name')
          ..createSync(recursive: true)
          ..writeAsStringSync('a local build'),
    ];
    final run = await _runHook(tmp, home, packageRoot);
    expect(run.exitCode, 0, reason: run.stderr);
    expect(run.dependencies, containsAll([for (final f in local) f.uri]));
    for (final f in cached) {
      expect(run.dependencies, isNot(contains(f.uri)));
    }
    expect(
      run.stderr,
      contains(
        'litertlm_dart: using the local prebuilt override '
        '${override().uri.toFilePath()} instead of the pinned release',
      ),
    );
  });

  test(
    'a file where the override directory should be fails the build',
    () async {
      File(override().path)
        ..createSync(recursive: true)
        ..writeAsStringSync('not a directory');
      final run = await _runHook(tmp, home, packageRoot);
      expect(run.exitCode, isNot(0));
      expect(
        run.stderr,
        contains(
          'error: litertlm_dart: the local prebuilt override '
          '${File(override().path).uri.toFilePath()} is not a '
          'directory. Remove it.',
        ),
      );
    },
  );

  test('the hook cannot download here: with no cache and no override the '
      'build fails', () async {
    Directory(_userCache(home)).deleteSync(recursive: true);
    final run = await _runHook(tmp, home, packageRoot);
    expect(run.exitCode, isNot(0));
    expect(run.stderr, contains('127.0.0.1'));
  });
}

/// The per-user cache directory the hook resolves under [home].
String _userCache(Directory home) => Platform.isWindows
    ? '${home.path}\\AppData\\Local'
    : Platform.isMacOS
    ? '${home.path}/Library/Caches'
    : '${home.path}/.cache';

/// The Dart that runs the hook: the Flutter SDK's under `flutter test`
/// (flutter_tester cannot run a script), else the Dart running the tests.
String _dart() {
  final root = Platform.environment['FLUTTER_ROOT'];
  if (root != null) {
    return '$root/bin/cache/dart-sdk/bin/dart${Platform.isWindows ? '.exe' : ''}';
  }
  final self = Platform.resolvedExecutable;
  if (File(self).uri.pathSegments.last.startsWith('dart')) return self;
  throw StateError('no Dart to run the hook with: set FLUTTER_ROOT');
}

/// The hook's own environment: HOME (and the Windows equivalents) at [home],
/// and every proxy at a closed port, so a download fails at once.
Map<String, String> _hookEnvironment(Directory home) => {
  'HOME': home.path,
  'USERPROFILE': home.path,
  'LOCALAPPDATA': '${home.path}\\AppData\\Local',
  for (final key in ['HTTP_PROXY', 'HTTPS_PROXY', 'http_proxy', 'https_proxy'])
    key: 'http://127.0.0.1:9',
  'NO_PROXY': '',
  'no_proxy': '',
};

/// This package's hook/build.dart: found through the package config, or,
/// in flutter_tester, which resolves no package URI, in the working
/// directory, which `flutter test` sets to the package root.
Future<String> _hookScript() async {
  Uri? lib;
  try {
    lib = await Isolate.resolvePackageUri(Uri.parse('package:$_package/'));
  } on UnsupportedError {
    lib = null;
  }
  final script = lib == null
      ? File('hook/build.dart').absolute
      : File.fromUri(lib.resolve('../hook/build.dart'));
  if (!script.existsSync()) {
    throw StateError('${script.path} not found: run from the package root');
  }
  return script.path;
}

Future<({int exitCode, List<Uri> dependencies, String stderr})> _runHook(
  Directory tmp,
  Directory home,
  Directory packageRoot,
) async {
  final work = Directory('${tmp.path}/run')..createSync();
  final input =
      (BuildInputBuilder()
            ..setupShared(
              packageRoot: packageRoot.uri,
              packageName: _package,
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
  final process = await Process.start(_dart(), [
    await _hookScript(),
    '--config=${inputFile.path}',
  ], environment: _hookEnvironment(home));
  // Killed when the test ends however it ends, before its files are deleted.
  addTearDown(() async {
    process.kill(ProcessSignal.sigkill);
    await process.exitCode;
  });
  final stdoutText = process.stdout.transform(utf8.decoder).join();
  final stderrText = process.stderr.transform(utf8.decoder).join();
  final exitCode = await process.exitCode.timeout(
    const Duration(minutes: 2),
    onTimeout: () {
      process.kill(ProcessSignal.sigkill);
      throw TimeoutException('the hook ran for more than 2 minutes');
    },
  );
  await stdoutText;
  final stderr = await stderrText;
  final outputFile = File.fromUri(input.outputFile);
  final dependencies = exitCode == 0 && outputFile.existsSync()
      ? BuildOutput(
          jsonDecode(outputFile.readAsStringSync()) as Map<String, Object?>,
        ).dependencies
      : const <Uri>[];
  work.deleteSync(recursive: true);
  return (exitCode: exitCode, dependencies: dependencies, stderr: stderr);
}
