// hook/build.dart itself, run in a child process for a Linux x64 build of a
// package root with and without a local prebuilt override, its download
// cache seeded under a HOME of the test's own and every proxy pointed at a
// closed port, so the hook cannot download: what the build watches decides
// whether an override added later reaches the app, and an override that
// exists without every library fails the build. The macOS tests cover signing
// for both an override and the release from the normal download cache.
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
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks/hooks.dart';

import '../../hook/build.dart' show targetLibraries;

const _package = 'flutter_edge_ai_onnx';

final _libraries = targetLibraries(OS.linux, Architecture.x64)!;

/// The pinned release for Linux x64 in the download cache under [home].
List<File> _seedCache(Directory home) {
  final cache =
      '${_userCache(home)}/flutter_gemma/native/onnx_genai/'
      '${_libraries.cacheSubdirectory}';
  File('$cache/${_libraries.marker.fileName}')
    ..createSync(recursive: true)
    ..writeAsStringSync(_libraries.marker.contents);
  return [
    for (final name in _libraries.files)
      File('$cache/$name')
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
    tmp = Directory.systemTemp.createTempSync('onnx_hook_override');
    home = Directory('${tmp.path}/home')..createSync();
    packageRoot = Directory('${tmp.path}/package')..createSync();
    // A clean clone: native/onnx_genai/ is there, the gitignored prebuilt/ is not.
    Directory(
      '${packageRoot.path}/native/onnx_genai',
    ).createSync(recursive: true);
    cached = _seedCache(home);
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Directory override() => Directory(
    '${packageRoot.path}/native/onnx_genai/prebuilt/${_libraries.dirName}',
  );

  test('no override: the cache is bundled and the nearest existing level of '
      'where one would go is watched', () async {
    final run = await _runHook(tmp, home, packageRoot);
    expect(run.exitCode, 0, reason: run.stderr);
    expect(run.dependencies, containsAll([for (final f in cached) f.uri]));
    expect(
      run.dependencies,
      contains(Directory('${packageRoot.path}/native/onnx_genai').uri),
    );
  });

  test('an override without every library fails the build, naming the '
      'directory and what it lacks', () async {
    final [ort, genai] = _libraries.files;
    File('${override().path}/$ort')
      ..createSync(recursive: true)
      ..writeAsStringSync('a local build');
    File('${override().path}/$genai.bak').writeAsStringSync('misnamed');
    final run = await _runHook(tmp, home, packageRoot);
    expect(run.exitCode, isNot(0));
    expect(
      run.stderr,
      contains(
        'error: flutter_edge_ai_onnx: the local prebuilt override '
        '${override().uri.toFilePath()} lacks ${_libraries.files.last}. Add the missing '
        'files, or remove the directory.',
      ),
    );
  });

  test('a complete override is bundled', () async {
    final local = [
      for (final name in _libraries.files)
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
        'flutter_edge_ai_onnx: using the local prebuilt override '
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
          'error: flutter_edge_ai_onnx: the local prebuilt override '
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

  test('Flutter can re-sign the pinned macOS libraries', () async {
    final result = await _runHook(
      tmp,
      home,
      packageRoot,
      os: OS.macOS,
      usePinnedCache: true,
    );
    expect(result.exitCode, 0, reason: result.stderr);
    expect(
      result.assets.map((file) => file.uri.pathSegments.last),
      unorderedEquals(['libonnxruntime.dylib', 'libonnxruntime-genai.dylib']),
    );

    final stagedDirectory = tmp.uri.resolve('shared/');
    for (final library in result.assets) {
      expect(library.uri.path, startsWith(stagedDirectory.path));
      final stagedSignature = _signature(library);
      _run('xcrun', ['codesign', '--force', '--sign', '-', library.path]);
      _codesign(['--verify', '--strict', library.path]);
      // Some macOS versions allow replacing the vendor signature directly.
      expect(stagedSignature, contains('Signature=adhoc'));
    }
  }, skip: Platform.isMacOS ? false : 'needs codesign');

  group('macOS build', skip: Platform.isMacOS ? false : 'needs codesign', () {
    final libraries = targetLibraries(OS.macOS, Architecture.arm64)!;
    late List<File> sources;
    late Directory bin;

    setUp(() {
      sources = [
        for (final name in libraries.files)
          File(
            '${packageRoot.path}/native/onnx_genai/prebuilt/${libraries.dirName}/$name',
          )..createSync(recursive: true),
      ];
      for (final source in sources) {
        _buildVendorSigned(source, returns: 1);
      }
      bin = Directory('${tmp.path}/bin')..createSync();
    });

    Future<_HookRun> run() => _runHook(
      tmp,
      home,
      packageRoot,
      os: OS.macOS,
      environment: {'PATH': '${bin.path}:${Platform.environment['PATH']}'},
    );

    // Stands in for the refusal of a mismatched secure timestamp, which only
    // a Developer ID signature can have: no signature may be replaced.
    void refuseToReplaceSignatures() => _writeCodesign(bin, r'''
for file; do :; done
case " $* " in *" --sign "*)
  if /usr/bin/codesign -d "$file" 2>/dev/null; then
    echo "$file: timestamps differ by 181 seconds" >&2
    exit 1
  fi
esac
exec /usr/bin/codesign "$@"
''');

    test('the staged libraries are ad-hoc signed without replacing the '
        'vendor signature, and the sources are untouched', () async {
      refuseToReplaceSignatures();
      final before = [for (final f in sources) f.readAsBytesSync()];
      final result = await run();
      expect(result.exitCode, 0, reason: result.stderr);
      expect(
        [for (final f in result.assets) f.uri.pathSegments.last],
        ['libonnxruntime.dylib', 'libonnxruntime-genai.dylib'],
      );
      for (final staged in result.assets) {
        final name = staged.uri.pathSegments.last.replaceFirst('.dylib', '');
        final signature = _signature(staged);
        expect(signature, contains('Signature=adhoc'));
        expect(signature, contains('Identifier=$name\n'));
        _codesign(['--verify', '--strict', staged.path]);
      }
      expect([for (final f in sources) f.readAsBytesSync()], before);
      expect(
        result.dependencies,
        containsAll([for (final f in sources) f.uri]),
      );
    });

    test('a second run rewrites only a library whose source changed', () async {
      final first = await run();
      expect(first.exitCode, 0, reason: first.stderr);
      final [ort, genai] = first.assets;
      final past = DateTime(2001);
      for (final f in first.assets) {
        f.setLastModifiedSync(past);
      }
      _buildVendorSigned(sources.last, returns: 2);
      final second = await run();
      expect(second.exitCode, 0, reason: second.stderr);
      expect(ort.lastModifiedSync(), past);
      expect(genai.lastModifiedSync(), isNot(past));
      expect(
        [for (final f in ort.parent.listSync()) f.uri.pathSegments.last],
        unorderedEquals(['libonnxruntime.dylib', 'libonnxruntime-genai.dylib']),
      );
    });

    test('a codesign failure fails the build', () async {
      _writeCodesign(bin, 'echo "no luck" >&2\nexit 3\n');
      final result = await run();
      expect(result.exitCode, isNot(0));
      expect(
        result.stderr,
        allOf(
          contains('codesign --remove-signature'),
          contains('exit code 3: no luck'),
        ),
      );
      expect(
        Directory.fromUri(tmp.uri.resolve('shared/'))
            .listSync(recursive: true)
            .where((file) => file.path.endsWith('.signing')),
        isEmpty,
      );
    });
  });
}

/// A `codesign` in [bin] that runs the shell script [body].
void _writeCodesign(Directory bin, String body) {
  final script = File('${bin.path}/codesign')
    ..writeAsStringSync('#!/bin/sh\n$body');
  _run('chmod', ['+x', script.path]);
}

/// Builds an arm64 library at [library], signed under an identifier that is
/// not its name, like a vendor's.
void _buildVendorSigned(File library, {required int returns}) {
  final source = File('${library.path}.c')
    ..writeAsStringSync('int f(void) { return $returns; }');
  _run('clang', [
    '-dynamiclib',
    '-arch',
    'arm64',
    source.path,
    '-o',
    library.path,
  ]);
  source.deleteSync();
  _codesign(['--force', '--sign', '-', '--identifier', 'vendor', library.path]);
}

/// What codesign says about the signature of [library].
String _signature(File library) => _codesign(['-dvv', library.path]);

String _codesign(List<String> arguments) =>
    _run('/usr/bin/codesign', arguments);

String _run(String executable, List<String> arguments) {
  final result = Process.runSync(executable, arguments);
  if (result.exitCode != 0) {
    throw StateError('$executable $arguments: ${result.stderr}');
  }
  return '${result.stderr}';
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

typedef _HookRun = ({
  int exitCode,
  List<Uri> dependencies,
  List<File> assets,
  String stderr,
});

Future<_HookRun> _runHook(
  Directory tmp,
  Directory home,
  Directory packageRoot, {
  OS os = OS.linux,
  bool usePinnedCache = false,
  Map<String, String> environment = const {},
}) async {
  final work = Directory('${tmp.path}/run')..createSync();
  final input =
      (BuildInputBuilder()
            ..setupShared(
              packageRoot: packageRoot.uri,
              packageName: _package,
              outputFile: work.uri.resolve('output.json'),
              outputDirectoryShared: tmp.uri.resolve('shared/'),
            )
            ..setupBuildInput()
            ..config.setupBuild(linkingEnabled: false)
            ..addExtension(
              CodeAssetExtension(
                targetOS: os,
                targetArchitecture: os == OS.macOS
                    ? Architecture.arm64
                    : Architecture.x64,
                linkModePreference: LinkModePreference.dynamic,
                macOS: os == OS.macOS
                    ? MacOSCodeConfig(targetVersion: 13)
                    : null,
              ),
            ))
          .build();
  final inputFile = File('${work.path}/input.json')
    ..writeAsStringSync(jsonEncode(input.json));
  final process = await Process.start(
    _dart(),
    [await _hookScript(), '--config=${inputFile.path}'],
    environment: {
      if (!usePinnedCache) ..._hookEnvironment(home),
      ...environment,
    },
  );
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
  final output = exitCode == 0 && outputFile.existsSync()
      ? BuildOutput(
          jsonDecode(outputFile.readAsStringSync()) as Map<String, Object?>,
        )
      : null;
  work.deleteSync(recursive: true);
  return (
    exitCode: exitCode,
    dependencies: output?.dependencies ?? const <Uri>[],
    assets: [
      for (final asset in output?.assets.code ?? const <CodeAsset>[])
        File.fromUri(asset.file!),
    ],
    stderr: stderr,
  );
}
