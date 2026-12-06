// `release-check litertlm_dart`: the evidence it needs (runtimeUnverified)
// and the published-adapter check (publishedAdapterCompat), with a fake
// process runner and a local stand-in for pub.dev.
import 'dart:convert';
import 'dart:io';

import 'package:model_registry/compat.dart';
import 'package:model_registry/evidence.dart';
import 'package:model_registry/pub_dev.dart';
import 'package:model_registry/release.dart';
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:test/test.dart';

const _cell = (
  package: adapterPackage,
  what: 'the default model',
  variant: 'gemma/generic',
  host: 'macos_arm64',
  backend: 'cpu',
);

EvidenceRun _run({
  String runtime = '0.9.0+2',
  String native = 'mac-sha',
  String adapter = '1.3.1',
  String backend = 'cpu',
}) => EvidenceRun(
  file: 'run.json',
  date: '2026-12-06',
  host: 'macos_arm64',
  device: 'Test Mac',
  commit: 'c' * 40,
  packages: {adapterPackage: adapter, runtimePackage: runtime},
  native: native,
  logSha256: 'd' * 64,
  logUrl: null,
  cells: {
    'gemma/generic': {
      backend: ['text'],
    },
  },
);

List<CriticalCell> _unverified(
  List<EvidenceRun> evidence, {
  String? atCommit = '0.9.0+2',
}) => runtimeUnverified(
  runtimeAt: (commit) => commit == 'c' * 40 ? atCommit : null,
  evidence: evidence,
  natives: {'macos_arm64': 'mac-sha'},
  shipped: {adapterPackage: '1.3.0'},
  critical: [_cell],
  version: '0.9.0+2',
);

void main() {
  group('runtimeUnverified', () {
    test('a run on the litertlm_dart being released counts', () {
      expect(_unverified([_run()]), isEmpty);
    });

    test('a run whose commit has another litertlm_dart does not (a version '
        'typed into an older run)', () {
      expect(_unverified([_run()], atCommit: '0.9.0+1'), [_cell]);
      expect(_unverified([_run()], atCommit: null), [_cell]);
    });

    test('a run on the previous litertlm_dart does not, even on the same '
        'native build', () {
      expect(_unverified([_run(runtime: '0.9.0+1')]), [_cell]);
    });

    test('another native build, another minor or another backend does not', () {
      expect(_unverified([_run(native: 'other')]), [_cell]);
      expect(_unverified([_run(adapter: '1.4.0')]), [_cell]);
      expect(_unverified([_run(backend: 'gpu')]), [_cell]);
      expect(_unverified([]), [_cell]);
    });
  });

  group('waiveRuntimeCells', () {
    ({
      List<RuntimeWaiver> waived,
      List<String> problems,
      List<CriticalCell> left,
    })
    waive(
      List<EvidenceRun> evidence, {
      String tag = 'native-v0.9.0',
      String atCommit = '0.9.0+1',
    }) => waiveRuntimeCells(
      cells: [_cell],
      evidence: evidence,
      shipped: {adapterPackage: '1.3.0'},
      acceptFrom: '0.9.0+1',
      family: 'native-v0.9.0',
      runtimeAt: (commit) => atCommit,
      nativeTagAt: (commit) => tag,
    );

    test('a run on the accepted version and native family waives the cell', () {
      final result = waive([_run(runtime: '0.9.0+1', native: 'old-sha')]);
      expect(result.waived.single.cell, _cell);
      expect(result.waived.single.tag, 'native-v0.9.0');
      expect(result.problems, isEmpty);
      expect(result.left, isEmpty);
      // A rebuild of the same upstream version is the same family.
      expect(
        waive([_run(runtime: '0.9.0+1')], tag: 'native-v0.9.0-a').waived,
        hasLength(1),
      );
    });

    test('another native family is a problem, not a waiver', () {
      final result = waive([_run(runtime: '0.9.0+1')], tag: 'native-v0.8.0');
      expect(result.waived, isEmpty);
      expect(result.problems.single, contains('native-v0.8.0'));
      expect(result.problems.single, contains('not the native-v0.9.0 family'));
    });

    test('no run on the accepted version leaves the cell', () {
      final result = waive([_run(runtime: '0.9.0')]);
      expect(result.waived, isEmpty);
      expect(result.left, [_cell]);
      expect(waive([_run(runtime: '0.9.0+1', adapter: '1.4.0')]).left, [_cell]);
      // The file says the accepted version, its commit another one.
      expect(waive([_run(runtime: '0.9.0+1')], atCommit: '0.9.0').left, [
        _cell,
      ]);
    });

    test('nativeFamily drops a rebuild letter only', () {
      expect(nativeFamily('native-v0.20.1-a'), 'native-v0.20.1');
      expect(nativeFamily('native-v0.20.1'), 'native-v0.20.1');
      expect(nativeFamily('native-v0.19.1-d'), 'native-v0.19.1');
    });
  });

  group('localPrebuiltFor', () {
    test('a local prebuilt for the run\'s host is reported', () {
      final root = Directory.systemTemp.createTempSync('prebuilt_');
      addTearDown(() => root.deleteSync(recursive: true));
      final dir = Directory(
        p.join(root.path, 'packages/litertlm_dart/native/litert_lm/prebuilt'),
      );
      expect(localPrebuiltFor(root.path, 'macos_arm64'), isNull);
      Directory(p.join(dir.path, 'macos_arm64')).createSync(recursive: true);
      expect(localPrebuiltFor(root.path, 'macos_arm64'), isNull);
      File(p.join(dir.path, 'macos_arm64', 'libLiteRtLm.dylib')).createSync();
      expect(localPrebuiltFor(root.path, 'macos_arm64'), isNotNull);
      expect(localPrebuiltFor(root.path, 'linux_x64'), isNull);
      File(
        p.join(dir.path, 'linux_x86_64', 'libLiteRtLm.so'),
      ).createSync(recursive: true);
      expect(localPrebuiltFor(root.path, 'linux_x64'), isNotNull);
    });
  });

  group('runWithTimeout', () {
    test('past the deadline the process and its children are killed', () async {
      if (Platform.isWindows) return;
      // A sandbox that hides the process list (pgrep exits 2 or more) cannot
      // find the children: nothing to measure there.
      if ((await Process.run('pgrep', ['-P', '1'])).exitCode > 1) {
        markTestSkipped('pgrep cannot list processes here');
        return;
      }
      final dir = Directory.systemTemp.createTempSync('kill_tree');
      addTearDown(() => dir.deleteSync(recursive: true));
      final pidFile = p.join(dir.path, 'child.pid');
      final sw = Stopwatch()..start();
      final result = await runWithTimeout(
        'sh',
        ['-c', 'sleep 600 & echo \$! > $pidFile; wait'],
        dir.path,
        timeout: const Duration(seconds: 2),
      );
      expect(result.exitCode, 124);
      expect(sw.elapsed, lessThan(const Duration(seconds: 60)));
      final child = int.parse(File(pidFile).readAsStringSync().trim());
      final alive = await Process.run('kill', ['-0', '$child']);
      expect(alive.exitCode, isNot(0), reason: 'the child sleep survived');
    });
  });

  group('versionsAllowing', () {
    test('takes the non-retracted versions whose constraint allows it', () {
      Map<String, Object?> v(String version, Object? dep, {bool r = false}) => {
        'version': version,
        'retracted': r,
        'pubspec': {
          'dependencies': {runtimePackage: dep},
        },
      };
      expect(
        versionsAllowing({
          'versions': [
            v('1.0.0', '0.9.0'),
            v('1.1.0', '^0.9.0'),
            v('1.2.0', {'hosted': 'https://pub.dev', 'version': '^0.9.0'}),
            v('1.3.0', '^0.9.0', r: true),
            v('1.4.0', {'path': '../x', 'version': '^0.9.0'}),
            v('1.5.0', '^0.10.0'),
          ],
        }, Version.parse('0.9.0+2')),
        ['1.1.0', '1.2.0'],
      );
    });
  });

  group('libDifference and browserTestFiles', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('libdiff'));
    tearDown(() => dir.deleteSync(recursive: true));
    void write(String path, String text) => File(p.join(dir.path, path))
      ..createSync(recursive: true)
      ..writeAsStringSync(text);

    test('same files, same bytes: null; else the first difference', () {
      write('a/lib/x.dart', 'one');
      write('b/lib/x.dart', 'one');
      expect(
        libDifference(p.join(dir.path, 'a/lib'), p.join(dir.path, 'b/lib')),
        isNull,
      );
      write('b/lib/x.dart', 'two');
      expect(
        libDifference(p.join(dir.path, 'a/lib'), p.join(dir.path, 'b/lib')),
        'x.dart differs',
      );
      write('b/lib/x.dart', 'one');
      write('b/lib/y.dart', 'y');
      expect(
        libDifference(p.join(dir.path, 'a/lib'), p.join(dir.path, 'b/lib')),
        'y.dart only on one side',
      );
      expect(
        libDifference(p.join(dir.path, 'none1'), p.join(dir.path, 'none2')),
        isNotNull,
      );
    });

    test('browser suites are the files marked browser or chrome', () {
      write('test/a_test.dart', "@TestOn('browser')\nlibrary;");
      write('test/web/b_test.dart', "@TestOn('chrome')\nlibrary;");
      write('test/c_test.dart', "@TestOn('vm')\nlibrary;");
      write('test/d_support.dart', "@TestOn('browser')");
      expect(
        [
          for (final f in browserTestFiles(Directory(p.join(dir.path, 'test'))))
            p.relative(f, from: dir.path),
        ],
        ['test/a_test.dart', 'test/web/b_test.dart'],
      );
    });
  });

  group('publishCommit on a real repository', () {
    late Directory repo;
    String git(List<String> args) {
      final r = Process.runSync('git', args, workingDirectory: repo.path);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      return '${r.stdout}'.trim();
    }

    String commitVersion(String v) {
      File(p.join(repo.path, 'packages', adapterPackage, 'pubspec.yaml'))
        ..createSync(recursive: true)
        ..writeAsStringSync('name: a\nversion: $v\n');
      git(['add', '.']);
      git(['-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-qm', v]);
      return git(['rev-parse', 'HEAD']);
    }

    setUp(() {
      repo = Directory.systemTemp.createTempSync('publish_commit');
      git(['init', '-q']);
    });
    tearDown(() => repo.deleteSync(recursive: true));

    Future<String?> find(String v) => publishCommit(
      (exe, args, cwd) => Process.run(exe, args, workingDirectory: cwd),
      'git',
      repo.path,
      adapterPackage,
      v,
    );

    test('the oldest commit that set the version, + included', () async {
      commitVersion('1.0.0');
      final set = commitVersion('1.0.0+1');
      commitVersion('1.0.1');
      expect(await find('1.0.0+1'), set);
      expect(await find('1.0.0'), isNotNull);
      expect(await find('1.0.0+2'), isNull);
    });
  });

  group('publishedConsumerCompat', () {
    late HttpServer server;
    late List<Map<String, Object?>> versions;
    late Directory scratch;
    late List<String> calls;
    late Map<String, int> failing;
    late String? publishCommitOf;
    late int port;
    late List<String> overrides;
    late String commitLib;
    late bool browserSuite;

    setUp(() async {
      scratch = Directory.systemTemp.createTempSync('compat_test');
      calls = [];
      failing = {};
      publishCommitOf = 'abc123';
      commitLib = 'published lib';
      browserSuite = false;
      versions = [
        {
          'version': '1.3.0',
          'pubspec': {
            'dependencies': {runtimePackage: '0.9.0+1'},
          },
        },
        {
          'version': '1.3.1',
          'pubspec': {
            'dependencies': {runtimePackage: '^0.9.0+1'},
          },
        },
      ];
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      port = server.port;
      overrides = [];
      server.listen((req) {
        if (req.uri.path == '/api/packages/$adapterPackage') {
          req.response
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'versions': versions}))
            ..close();
        } else {
          req.response
            ..statusCode = 404
            ..close();
        }
      });
    });
    tearDown(() async {
      await server.close(force: true);
      scratch.deleteSync(recursive: true);
    });

    void write(String path, String text) => File(path)
      ..createSync(recursive: true)
      ..writeAsStringSync(text);

    /// Stands in for git, tar, dart and flutter: records each call, makes
    /// the files the real tools would, and fails the step [failing] names.
    Future<ProcessResult> fake(
      String exe,
      List<String> args,
      String cwd,
    ) async {
      final call = '$exe ${args.join(' ')}';
      calls.add(call);
      for (final MapEntry(key: step, value: code) in failing.entries) {
        if (call.contains(step)) return ProcessResult(0, code, '', 'boom');
      }
      if (call == 'flutter pub get --no-example') {
        // The package's pubspec, its overrides, then each overridden
        // package's pubspec.
        final o = File(
          p.join(cwd, 'pubspec_overrides.yaml'),
        ).readAsStringSync();
        overrides
          ..add(File(p.join(cwd, 'pubspec.yaml')).readAsStringSync())
          ..add(o);
        for (final m in RegExp(r'path: (".*")').allMatches(o)) {
          final path = jsonDecode(m.group(1)!) as String;
          overrides.add(File(p.join(path, 'pubspec.yaml')).readAsStringSync());
        }
      }
      if (exe == 'git' && args.first == 'log') {
        return ProcessResult(0, 0, '${publishCommitOf ?? ''}\n', '');
      }
      if (exe == 'git' && args.first == 'show') {
        final version = (args[1].contains('abc123')) ? '1.3.1' : '?';
        return ProcessResult(0, 0, 'name: x\nversion: $version\n', '');
      }
      if (exe == 'tar') {
        final into = args[3];
        if (args[1].endsWith('runtime.tar')) {
          write(
            p.join(into, 'packages', runtimePackage, 'pubspec.yaml'),
            'name: x\nresolution: workspace\n',
          );
        } else {
          final pkg = p.join(into, 'packages', adapterPackage);
          write(p.join(pkg, 'test', 'a_test.dart'), "@TestOn('vm')");
          if (browserSuite) {
            write(
              p.join(pkg, 'test', 'web', 'b_test.dart'),
              "@TestOn('browser')",
            );
          }
          write(p.join(pkg, 'lib', 'a.dart'), commitLib);
          write(
            p.join(pkg, 'pubspec.yaml'),
            'name: a\nresolution: workspace # yes\n',
          );
          write(
            p.join(into, 'packages', 'flutter_edge_ai', 'pubspec.yaml'),
            'name: flutter_edge_ai\nresolution: workspace\n',
          );
        }
      }
      if (args.length > 1 && args[1] == 'unpack') {
        final out = args
            .firstWhere((a) => a.startsWith('--output='))
            .substring(9);
        final version = args[2].split('@').last;
        final dir = p.join(out, '$adapterPackage-$version');
        write(p.join(dir, 'pubspec.yaml'), 'name: a\nresolution: workspace\n');
        write(p.join(dir, 'lib', 'a.dart'), 'published lib');
      }
      return ProcessResult(0, 0, '', '');
    }

    Future<CompatResult> check({Map<String, String> expected = const {}}) =>
        publishedConsumerCompat(
          repoRoot: scratch.path,
          runtimeVersion: '0.9.0+2',
          scratch: scratch,
          consumers: const [
            (package: adapterPackage, siblings: ['flutter_edge_ai']),
          ],
          expected: expected,
          base: Uri.parse('http://127.0.0.1:$port'),
          run: fake,
        );

    test('the allowed version resolves, analyzes and tests against the '
        'workspace runtime, with the tests of its publish commit', () async {
      final result = await check();
      expect(result.problems, isEmpty);
      expect(result.checked, ['$adapterPackage 1.3.1']);
      expect(
        calls,
        contains(contains('dart pub unpack $adapterPackage@1.3.1')),
      );
      expect(calls, isNot(contains(contains('$adapterPackage@1.3.0'))));
      expect(
        calls,
        contains(
          contains(
            'abc123 packages/$adapterPackage packages/flutter_edge_ai model_registry',
          ),
        ),
      );
      // lib analyzed with pub.dev's core, before the tests' core is wired in.
      final analyze = calls.indexOf('flutter analyze --no-fatal-infos lib');
      expect(
        analyze,
        greaterThan(calls.indexOf('flutter pub get --no-example')),
      );
      expect(
        calls.lastIndexOf('flutter pub get --no-example'),
        greaterThan(analyze),
      );
      expect(
        calls.indexOf('flutter test'),
        greaterThan(calls.lastIndexOf('flutter pub get --no-example')),
      );
      expect(calls, isNot(contains(contains('--platform chrome'))));
      // First pub get: workspace resolution gone, only litertlm_dart
      // overridden.
      expect(overrides[0], isNot(contains('resolution:')));
      expect(overrides[1], contains('$runtimePackage:'));
      expect(overrides[1], isNot(contains('flutter_edge_ai:')));
      expect(overrides[2], isNot(contains('resolution:')));
      // Second, in the publish commit's tree: its siblings too, and no
      // workspace resolution left (a commented one included).
      expect(overrides[3], isNot(contains('resolution:')));
      expect(overrides[4], contains('flutter_edge_ai:'));
      expect(overrides[4], contains('$runtimePackage:'));
      expect(overrides[5], isNot(contains('resolution:')));
      expect(overrides[6], isNot(contains('resolution:')));
    });

    test('browser suites run under dart2js and dart2wasm', () async {
      browserSuite = true;
      final result = await check();
      expect(result.problems, isEmpty);
      expect(
        calls,
        contains('flutter test --platform chrome test/web/b_test.dart'),
      );
      expect(
        calls,
        contains('flutter test --platform chrome --wasm test/web/b_test.dart'),
      );
      failing = {'--wasm': 1};
      expect((await check()).problems.single, contains('--wasm failed'));
    });

    test('a lib at the publish commit that is not pub.dev\'s is a problem, '
        'and its tests are not run', () async {
      commitLib = 'another lib';
      final result = await check();
      expect(result.checked, isEmpty);
      expect(result.problems.single, contains('a.dart differs'));
      expect(calls, isNot(contains('flutter test')));
    });

    test('a failing analyze or test is a problem', () async {
      failing = {'flutter analyze': 3};
      var result = await check();
      expect(result.checked, isEmpty);
      expect(result.problems.single, contains('flutter analyze lib failed'));
      failing = {'flutter test': 1};
      result = await check();
      expect(result.problems.single, contains('flutter test failed'));
    });

    test('no publish commit is a problem, not a pass', () async {
      publishCommitOf = null;
      final result = await check();
      expect(result.checked, isEmpty);
      expect(result.problems.single, contains('no commit on main'));
    });

    test('no allowed version: nothing to check', () async {
      versions.removeLast();
      final result = await check();
      expect(result.checked, isEmpty);
      expect(result.problems, isEmpty);
      expect(calls, isEmpty);
    });

    test('an expected version pub.dev lists but does not show allowing it '
        'is a problem', () async {
      versions.last['pubspec'] = <String, Object?>{};
      final result = await check(expected: {adapterPackage: '1.3.1'});
      expect(result.problems.single, contains('nothing of it was checked'));
      // Not listed yet (released together): no problem.
      expect(
        (await check(expected: {adapterPackage: '9.9.9'})).problems,
        isEmpty,
      );
    });

    test('pub.dev data without a versions list is a problem', () async {
      final saved = versions;
      server.close(force: true);
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      port = server.port;
      server.listen((req) {
        req.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'name': adapterPackage, 'versions': null}))
          ..close();
      });
      final result = await check();
      expect(result.problems.single, contains('no versions list'));
      versions = saved;
    });

    test('pub.dev that cannot be read is a problem', () async {
      await server.close(force: true);
      final result = await check();
      expect(result.problems.single, contains('could not be read'));
    });
  });
}
