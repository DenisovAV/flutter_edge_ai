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

List<CriticalCell> _unverified(List<EvidenceRun> evidence) => runtimeUnverified(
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

  group('adaptersAllowing', () {
    test('takes the non-retracted versions whose constraint allows it', () {
      Map<String, Object?> v(String version, Object? dep, {bool r = false}) => {
        'version': version,
        'retracted': r,
        'pubspec': {
          'dependencies': {runtimePackage: dep},
        },
      };
      expect(
        adaptersAllowing({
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

  group('publishedAdapterCompat', () {
    late HttpServer server;
    late List<Map<String, Object?>> versions;
    late Directory scratch;
    late List<String> calls;
    late Map<String, int> failing;
    late String? publishCommitOf;
    late int port;
    late List<String> overrides;

    setUp(() async {
      scratch = Directory.systemTemp.createTempSync('compat_test');
      calls = [];
      failing = {};
      publishCommitOf = 'abc123';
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

    /// Stands in for git, tar and flutter: records each call, makes the
    /// files the real tools would, and fails the step [failing] names.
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
      if (call == 'flutter pub get') {
        // The adapter's pubspec, its overrides, then each overridden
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
          File(p.join(into, 'packages', runtimePackage, 'pubspec.yaml'))
            ..createSync(recursive: true)
            ..writeAsStringSync('name: x\nresolution: workspace\n');
        } else {
          File(
            p.join(into, 'packages', adapterPackage, 'test', 'a_test.dart'),
          ).createSync(recursive: true);
          File(p.join(into, 'packages', adapterPackage, 'pubspec.yaml'))
            ..createSync(recursive: true)
            ..writeAsStringSync('name: a\nresolution: workspace\n');
          File(p.join(into, 'packages', 'flutter_edge_ai', 'pubspec.yaml'))
            ..createSync(recursive: true)
            ..writeAsStringSync(
              'name: flutter_edge_ai\nresolution: workspace\n',
            );
        }
      }
      if (args.length > 1 && args[1] == 'unpack') {
        final out = args
            .firstWhere((a) => a.startsWith('--output='))
            .substring(9);
        final version = args[2].split('@').last;
        File(p.join(out, '$adapterPackage-$version', 'pubspec.yaml'))
          ..createSync(recursive: true)
          ..writeAsStringSync('name: a\nresolution: workspace\n');
      }
      return ProcessResult(0, 0, '', '');
    }

    Future<CompatResult> check() => publishedAdapterCompat(
      repoRoot: scratch.path,
      runtimeVersion: '0.9.0+2',
      scratch: scratch,
      base: Uri.parse('http://127.0.0.1:$port'),
      run: fake,
    );

    test('the allowed adapter resolves, analyzes and tests against the '
        'workspace runtime, with the tests of its publish commit', () async {
      final result = await check();
      expect(result.problems, isEmpty);
      expect(result.checked, ['1.3.1']);
      expect(
        calls,
        contains(contains('dart pub unpack $adapterPackage@1.3.1')),
      );
      expect(calls, isNot(contains(contains('$adapterPackage@1.3.0'))));
      expect(calls, contains(contains('archive --format=tar -o')));
      expect(
        calls,
        contains(
          contains(
            'abc123 packages/$adapterPackage packages/flutter_edge_ai '
            'model_registry',
          ),
        ),
      );
      // lib analyzed with pub.dev's core, before the tests' core is wired in.
      final analyze = calls.indexOf('flutter analyze --no-fatal-infos lib');
      final test = calls.indexOf('flutter test');
      expect(analyze, greaterThan(calls.indexOf('flutter pub get')));
      expect(test, greaterThan(calls.lastIndexOf('flutter pub get')));
      expect(calls.lastIndexOf('flutter pub get'), greaterThan(analyze));
      // First pub get: the adapter without workspace resolution, only
      // litertlm_dart overridden, its pubspec without workspace resolution.
      expect(overrides[0], isNot(contains('resolution: workspace')));
      expect(overrides[1], contains('$runtimePackage:'));
      expect(overrides[1], isNot(contains('flutter_edge_ai:')));
      expect(overrides[2], isNot(contains('resolution: workspace')));
      // Second, in the publish commit's tree: core from it too, and no
      // workspace resolution left in any of the three.
      expect(overrides[3], isNot(contains('resolution: workspace')));
      expect(overrides[4], contains('flutter_edge_ai:'));
      expect(overrides[4], contains('$runtimePackage:'));
      expect(overrides[5], isNot(contains('resolution: workspace')));
      expect(overrides[6], isNot(contains('resolution: workspace')));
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

    test('no allowed adapter: nothing to check', () async {
      versions.removeLast();
      final result = await check();
      expect(result.checked, isEmpty);
      expect(result.problems, isEmpty);
      expect(calls, isEmpty);
    });

    test('pub.dev that cannot be read is a problem', () async {
      await server.close(force: true);
      final result = await check();
      expect(result.problems.single, contains('could not be read'));
    });
  });
}
