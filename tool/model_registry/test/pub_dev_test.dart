import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:model_registry/check.dart';
import 'package:model_registry/evidence.dart';
import 'package:model_registry/pub_dev.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

String _hook(Map<String, String> archives) => [
  '  checksums: {',
  for (final MapEntry(key: host, value: sha) in archives.entries)
    "    '${hostArchives[host]}':\n        '$sha',",
  '  },',
].join('\n');

final _archives = {'macos_arm64': 'a' * 64, 'linux_x64': 'b' * 64};

/// A ustar .tar.gz of [files].
List<int> _tarGz(Map<String, String> files) {
  final out = BytesBuilder();
  for (final MapEntry(key: name, value: text) in files.entries) {
    final data = utf8.encode(text);
    final header = List<int>.filled(512, 0);
    void put(int at, String s) =>
        header.setRange(at, at + s.length, ascii.encode(s));
    put(0, name);
    put(100, '0000644');
    put(124, data.length.toRadixString(8).padLeft(11, '0'));
    put(136, '00000000000');
    header[156] = 0x30;
    put(257, 'ustar');
    header.setRange(148, 156, List.filled(8, 0x20));
    final sum = header.fold<int>(0, (a, b) => a + b);
    put(148, '${sum.toRadixString(8).padLeft(6, '0')}\u0000 ');
    out
      ..add(header)
      ..add(data)
      ..add(List.filled((512 - data.length % 512) % 512, 0));
  }
  out.add(List.filled(1024, 0));
  return gzip.encode(out.takeBytes());
}

PubDevPin _pin({String adapter = '1.2.3', Map<String, String>? archives}) =>
    PubDevPin(
      packages: {adapterPackage: adapter, 'flutter_edge_ai_speech': '0.1.0'},
      litertlmDart: '0.9.0+1',
      nativeRelease: 'native-v0.9.0-a',
      archives: archives ?? _archives,
    );

void main() {
  group('the hook', () {
    test('archives and the tag are read from the sources', () {
      expect(hookArchives(_hook(_archives)), _archives);
      expect(
        nativeReleaseTag("const liteRtLmNativeVersion = '0.19.1-c';"),
        'native-v0.19.1-c',
      );
    });

    test('evidence compares the compatibility line; the tag keeps the '
        'engine', () {
      expect(compatibilityLine('0.20.1+1'), '0.20');
      expect(compatibilityLine('0.20.2'), '0.20');
      expect(compatibilityLine('0.19.1+4'), '0.19');
      expect(compatibilityLine('1.0.0'), '1.0');
      // A version litertlm_dart's releases never take is on no line.
      expect(compatibilityLine('0.21.0-dev.1'), isNull);
      expect(compatibilityLine('0.20'), isNull);
      // The native tag still follows the upstream version, not the line.
      expect(tagIsOnEngine('native-v0.20.1-a', '0.20.1+1'), isTrue);
      expect(tagIsOnEngine('native-v0.20.2', '0.20.2'), isTrue);
      expect(tagIsOnEngine('native-v0.20.1-a', '0.20.2'), isFalse);
      expect(tagIsOnEngine('native-v0.20.1-ab', '0.20.1'), isFalse);
    });

    test('the web is judged by the adapter and litertlm_dart versions', () {
      expect(
        _pin().nativeFor('web'),
        '$adapterPackage@1.2.3+litertlm_dart@0.9.0+1',
      );
      expect(_pin().nativeFor('macos_arm64'), 'a' * 64);
      expect(_pin().nativeFor('ios_arm64'), isNull);
    });
  });

  group('the file', () {
    late Directory root;
    setUp(() => root = Directory.systemTemp.createTempSync('pub_dev_test'));
    tearDown(() => root.deleteSync(recursive: true));
    void write(String path, String content) => File(p.join(root.path, path))
      ..createSync(recursive: true)
      ..writeAsStringSync(content);

    test('what toYaml writes, readPin reads', () {
      write('model_registry/$pinFile', _pin().toYaml());
      final problems = <Problem>[];
      final read = readPin(
        Directory(p.join(root.path, 'model_registry')),
        problems,
      );
      expect(problems, isEmpty);
      expect(read!.toYaml(), _pin().toYaml());
    });

    test('unreleased_catalogs round-trips and pin removes the package', () {
      final pin = PubDevPin(
        packages: {adapterPackage: '1.2.3'},
        litertlmDart: '0.9.0+1',
        nativeRelease: 'native-v0.9.0-a',
        archives: _archives,
        unreleasedCatalogs: {'flutter_edge_ai_speech'},
      );
      write('model_registry/$pinFile', pin.toYaml());
      final problems = <Problem>[];
      final read = readPin(
        Directory(p.join(root.path, 'model_registry')),
        problems,
      );
      expect(problems, isEmpty);
      expect(read!.unreleasedCatalogs, {'flutter_edge_ai_speech'});
      expect(read.toYaml(), pin.toYaml());
      expect(_pin().toYaml(), isNot(contains('unreleased_catalogs')));
    });

    test('a malformed archive and an unknown key', () {
      write(
        'model_registry/$pinFile',
        '${_pin().toYaml()}extra: 1\n'.replaceFirst('a' * 64, 'xyz'),
      );
      final problems = <Problem>[];
      readPin(Directory(p.join(root.path, 'model_registry')), problems);
      expect(problems.map((x) => '$x'), [
        contains('extra: unknown key'),
        contains('archives.macos_arm64: malformed "xyz"'),
      ]);
    });

    void workspace({
      String dep = '0.9.0+2',
      String lt = '0.9.0+2',
      String adapter = '1.3.0',
      String? speechDep,
    }) {
      write(
        'packages/$adapterPackage/pubspec.yaml',
        'name: $adapterPackage\nversion: $adapter\n'
            'dependencies:\n  litertlm_dart: $dep\n',
      );
      write(
        'packages/flutter_edge_ai_speech/pubspec.yaml',
        'name: flutter_edge_ai_speech\nversion: 0.2.0\n'
            '${speechDep == null ? '' : 'dependencies:\n  litertlm_dart: "$speechDep"\n'}',
      );
      write('packages/litertlm_dart/pubspec.yaml', 'name: x\nversion: $lt\n');
      write(
        'packages/litertlm_dart/lib/src/runtime/native_release.dart',
        "const liteRtLmNativeVersion = '0.9.0-b';\n",
      );
      write(
        'packages/litertlm_dart/hook/build.dart',
        _hook({'macos_arm64': 'c' * 64, 'linux_x64': 'd' * 64}),
      );
    }

    test('pin moves the adapter, its litertlm_dart and the native build', () {
      workspace();
      final moved = movePin(_pin(), root.path, adapterPackage);
      expect(moved.packages, {
        adapterPackage: '1.3.0',
        'flutter_edge_ai_speech': '0.1.0',
      });
      expect(moved.litertlmDart, '0.9.0+2');
      expect(moved.nativeRelease, 'native-v0.9.0-b');
      expect(moved.archives, {'macos_arm64': 'c' * 64, 'linux_x64': 'd' * 64});
    });

    test('pin refuses a litertlm_dart a pinned speech does not allow', () {
      workspace(dep: '^0.9.0', speechDep: '>=0.9.0 <0.9.0+2');
      final pin = PubDevPin(
        packages: {adapterPackage: '1.2.3', 'flutter_edge_ai_speech': '0.2.0'},
        litertlmDart: '0.9.0+1',
        nativeRelease: 'native-v0.9.0-a',
        archives: _archives,
      );
      expect(
        () => movePin(pin, root.path, adapterPackage),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('flutter_edge_ai_speech 0.2.0 allows'),
          ),
        ),
      );
      // Releasing a speech that excludes the pinned litertlm_dart is refused.
      workspace(dep: '^0.9.0', speechDep: '>=0.9.0+2 <0.10.0');
      expect(
        () => movePin(_pin(), root.path, 'flutter_edge_ai_speech'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('flutter_edge_ai_speech 0.2.0 allows litertlm_dart'),
          ),
        ),
      );
      workspace(dep: '^0.9.0', speechDep: '>=0.9.0 <0.10.0');
      expect(movePin(pin, root.path, adapterPackage).litertlmDart, '0.9.0+2');
    });

    test('pin of a package takes it off the unreleased list', () {
      workspace();
      final listed = PubDevPin(
        packages: {adapterPackage: '1.2.3'},
        litertlmDart: '0.9.0+1',
        nativeRelease: 'native-v0.9.0-a',
        archives: _archives,
        unreleasedCatalogs: {'flutter_edge_ai_speech', 'other'},
      );
      final moved = movePin(listed, root.path, 'flutter_edge_ai_speech');
      expect(moved.unreleasedCatalogs, {'other'});
      expect(moved.packages['flutter_edge_ai_speech'], '0.2.0');
      final adapter = movePin(listed, root.path, adapterPackage);
      expect(adapter.unreleasedCatalogs, {'flutter_edge_ai_speech', 'other'});
    });

    test('pin moves speech alone', () {
      workspace();
      final moved = movePin(_pin(), root.path, 'flutter_edge_ai_speech');
      expect(moved.packages['flutter_edge_ai_speech'], '0.2.0');
      expect(moved.packages[adapterPackage], '1.2.3');
      expect(moved.archives, _archives);
    });

    test('pin takes a range that allows the workspace litertlm_dart', () {
      workspace(dep: '^0.9.0');
      final moved = movePin(_pin(), root.path, adapterPackage);
      expect(moved.packages[adapterPackage], '1.3.0');
      expect(moved.litertlmDart, '0.9.0+2');
      expect(moved.nativeRelease, 'native-v0.9.0-b');
    });

    test('pin refuses a constraint the workspace litertlm_dart is not in', () {
      for (final (dep, lt) in [
        ('0.9.0+2', '0.9.0+3'),
        ('^0.8.0', '0.9.0+2'),
        ('git', '0.9.0+2'),
      ]) {
        workspace(dep: dep, lt: lt);
        expect(
          () => movePin(_pin(), root.path, adapterPackage),
          throwsA(isA<StateError>()),
          reason: '$dep with $lt',
        );
      }
    });

    test('pin moves litertlm_dart alone, within the adapter range', () {
      workspace(dep: '^0.9.0', adapter: '1.2.3');
      final moved = movePin(_pin(), root.path, 'litertlm_dart');
      expect(moved.packages, _pin().packages);
      expect(moved.litertlmDart, '0.9.0+2');
      expect(moved.nativeRelease, 'native-v0.9.0-b');
      expect(moved.archives, {'macos_arm64': 'c' * 64, 'linux_x64': 'd' * 64});
      workspace(dep: '0.9.0+1', adapter: '1.2.3');
      expect(
        () => movePin(_pin(), root.path, 'litertlm_dart'),
        throwsA(isA<StateError>()),
      );
      // The workspace adapter is ahead of the pinned one: its constraint is
      // not what pub.dev serves.
      workspace(dep: '^0.9.0');
      expect(
        () => movePin(_pin(), root.path, 'litertlm_dart'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('names $adapterPackage 1.2.3'),
          ),
        ),
      );
      expect(
        () => movePin(null, root.path, 'litertlm_dart'),
        throwsA(isA<StateError>()),
      );
    });

    test('a web run records the key the pin judges it by', () {
      workspace();
      final moved = movePin(_pin(), root.path, adapterPackage);
      expect(
        nativeKey(root.path, 'web', {adapterPackage: '1.3.0'}),
        moved.nativeFor('web'),
      );
      expect(moved.nativeFor('web'), webBuildKey('1.3.0', '0.9.0+2'));
    });

    test('pin names a malformed workspace litertlm_dart, and a moved hook '
        'before any constraint', () {
      workspace(dep: '^0.9.0', lt: '0.9');
      expect(
        () => movePin(_pin(), root.path, adapterPackage),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('litertlm_dart "0.9" in the workspace is not'),
          ),
        ),
      );
      // The adapter does not allow the workspace 0.8.0+2 and the hook moved
      // on to 0.9.0-b: the engine is named, not the constraint.
      workspace(dep: '^0.7.0', lt: '0.8.0+2');
      expect(
        () => movePin(_pin(), root.path, adapterPackage),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('another engine'),
          ),
        ),
      );
    });

    test('pin refuses a litertlm_dart whose native release is another '
        'engine; readPin refuses such a pin', () {
      workspace(dep: '0.8.0+2', lt: '0.8.0+2');
      expect(
        () => movePin(_pin(), root.path, adapterPackage),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('names native-v0.9.0-b, another engine'),
          ),
        ),
      );
      write(
        'model_registry/$pinFile',
        _pin().toYaml().replaceFirst('native-v0.9.0-a', 'native-v0.10.0'),
      );
      final problems = <Problem>[];
      readPin(Directory(p.join(root.path, 'model_registry')), problems);
      expect(problems.map((x) => '$x'), [
        contains(
          "native_release: native-v0.10.0 is not litertlm_dart 0.9.0+1's "
          'engine',
        ),
      ]);
    });
  });

  group('pub-check', () {
    late HttpServer server;
    late Map<String, Object?> adapterLatest;
    late List<int> archive;
    late List<Map<String, Object?>> runtimeVersions;
    late Map<String, Object?> speechPubspec;
    setUp(() async {
      speechPubspec = <String, Object?>{};
      runtimeVersions = [
        {'version': '0.9.0'},
        {'version': '0.9.0+1'},
        {'version': '0.10.0'},
      ];
      adapterLatest = {
        'version': '1.2.3',
        'pubspec': {
          'dependencies': {'litertlm_dart': '0.9.0+1'},
        },
      };
      archive = _tarGz({
        'hook/build.dart': _hook(_archives),
        'lib/src/runtime/native_release.dart':
            "const liteRtLmNativeVersion = '0.9.0-a';\n",
      });
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) {
        final path = Uri.decodeComponent(req.uri.path);
        void json(Object o) => req.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(o))
          ..close();
        if (path == '/api/packages/$adapterPackage') {
          json({'latest': adapterLatest});
        } else if (path == '/api/packages/flutter_edge_ai_speech') {
          json({
            'latest': {'version': '0.1.0', 'pubspec': speechPubspec},
          });
        } else if (path == '/api/packages/litertlm_dart') {
          json({'versions': runtimeVersions});
        } else if (path == '/api/packages/litertlm_dart/versions/0.9.0+1') {
          json({
            'archive_url':
                'http://127.0.0.1:${server.port}/litertlm_dart.tar.gz',
          });
        } else if (path == '/litertlm_dart.tar.gz') {
          req.response
            ..add(archive)
            ..close();
        } else {
          req.response
            ..statusCode = 404
            ..close();
        }
      });
    });
    tearDown(() => server.close(force: true));
    Uri base() => Uri.parse('http://127.0.0.1:${server.port}');

    test('a pin that matches pub.dev', () async {
      expect(await pubCheck(_pin(), base: base()), isEmpty);
    });

    test('a newer adapter on pub.dev, on another litertlm_dart', () async {
      adapterLatest = {
        'version': '1.3.0',
        'pubspec': {
          'dependencies': {'litertlm_dart': '0.9.0+2'},
        },
      };
      runtimeVersions.add({'version': '0.9.0+2'});
      expect(await pubCheck(_pin(), base: base()), [
        contains('pinned 1.2.3, pub.dev has 1.3.0'),
        contains('newest on pub.dev is 0.9.0+2; the pin says 0.9.0+1'),
      ]);
    });

    test(
      'a range: the newest litertlm_dart it allows is the pinned one',
      () async {
        adapterLatest = {
          'version': '1.2.3',
          'pubspec': {
            'dependencies': {'litertlm_dart': '^0.9.0'},
          },
        };
        expect(await pubCheck(_pin(), base: base()), isEmpty);
        runtimeVersions.add({'version': '0.9.0+2'});
        expect(await pubCheck(_pin(), base: base()), [
          contains(
            'allows litertlm_dart ^0.9.0, whose newest on pub.dev is '
            '0.9.0+2',
          ),
        ]);
        runtimeVersions.last['retracted'] = true;
        expect(await pubCheck(_pin(), base: base()), isEmpty);
      },
    );

    test('a pinned speech that resolves another litertlm_dart', () async {
      adapterLatest = {
        'version': '1.2.3',
        'pubspec': {
          'dependencies': {'litertlm_dart': '^0.9.0'},
        },
      };
      speechPubspec = {
        'dependencies': {'litertlm_dart': '>=0.9.0 <0.9.0+1'},
      };
      expect(await pubCheck(_pin(), base: base()), [
        contains(
          'an app with flutter_edge_ai_speech resolves litertlm_dart 0.9.0 ',
        ),
      ]);
      speechPubspec = {
        'dependencies': {'litertlm_dart': '>=0.9.0 <0.10.0'},
      };
      expect(await pubCheck(_pin(), base: base()), isEmpty);
    });

    test('a pinned speech that holds an older adapter', () async {
      speechPubspec = {
        'dependencies': {adapterPackage: '>=1.0.0 <1.2.3'},
      };
      expect(await pubCheck(_pin(), base: base()), [
        contains('allows $adapterPackage >=1.0.0 <1.2.3, not the pinned 1.2.3'),
      ]);
      speechPubspec = {
        'dependencies': {
          adapterPackage: {
            'hosted': 'https://pub.dev',
            'version': '>=1.0.0 <1.2.3',
          },
        },
      };
      expect(await pubCheck(_pin(), base: base()), [
        contains('not the pinned 1.2.3'),
      ]);
      speechPubspec = {
        'dependencies': {
          adapterPackage: {'hosted': 'https://pub.dev', 'version': '^1.2.0'},
        },
      };
      expect(await pubCheck(_pin(), base: base()), isEmpty);
      speechPubspec = {
        'dependencies': {
          adapterPackage: {
            'git': 'https://example.com/a.git',
            'version': '^1.2.0',
          },
        },
      };
      expect(await pubCheck(_pin(), base: base()), [
        contains('not the pinned 1.2.3'),
      ]);
      speechPubspec = {
        'dependencies': {adapterPackage: '^1.2.0'},
      };
      expect(await pubCheck(_pin(), base: base()), isEmpty);
    });

    test('archives that differ from the published hook', () async {
      expect(
        await pubCheck(
          _pin(archives: {..._archives, 'linux_x64': 'e' * 64}),
          base: base(),
        ),
        [contains('archives.linux_x64: pub.dev ${'b' * 64}')],
      );
    });
  });
}
