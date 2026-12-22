import 'dart:convert';
import 'dart:io';

import 'package:model_registry/check.dart';
import 'package:model_registry/evidence.dart';
import 'package:model_registry/pub_dev.dart' show webBuildKey;
import 'package:model_registry/release.dart';
import 'package:model_registry/site.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const _hosts = '''
- id: android_arm64
  label: Android
- id: macos_arm64
  label: macOS
- id: linux_arm64
  label: Linux arm64
- id: web
  label: Web
''';

Map<String, Object?> _file(String path) => {
  'repo': 'litert-community/example',
  'revision': '0123456789abcdef0123456789abcdef01234567',
  'path': path,
  'sha256': 'a' * 64,
  'size': 1000000,
};

/// One LLM: a generic build, a web export, a Qualcomm build, a MediaTek
/// build, a build withheld from the release, a withheld web export, a build
/// whose GPU is withheld, and a GPU_ARTISAN build.
Entry _llm() => Entry('models/tiny.yaml', {
  'id': 'tiny',
  'kind': 'llm',
  'package': 'flutter_edge_ai_litertlm',
  'display_name': 'Tiny',
  'license': 'apache-2.0',
  'variants': [
    {'slug': 'generic', 'file': _file('tiny.litertlm')},
    {'slug': 'web', 'web_bundle': true, 'file': _file('tiny-web.litertlm')},
    {
      'slug': 'npu-sm8750',
      'npu': {'vendor': 'qualcomm', 'soc': 'SM8750'},
      'file': _file('tiny_sm8750.litertlm'),
    },
    {
      'slug': 'npu-mt6993',
      'npu': {'vendor': 'mediatek', 'soc': 'mt6993'},
      'file': _file('tiny_mt6993.litertlm'),
    },
    {
      'slug': 'old',
      'withhold': {'reason': 'Fails to load.', 'issue': 'https://x/1'},
      'file': _file('tiny-old.litertlm'),
    },
    {
      'slug': 'web-old',
      'web_bundle': true,
      'withhold': {'reason': 'Fails on WebGPU.', 'issue': 'https://x/4'},
      'file': _file('tiny-web-old.litertlm'),
    },
    {
      'slug': 'npu-sm8650',
      'npu': {'vendor': 'qualcomm', 'soc': 'SM8650'},
      'withhold_backends': {
        'npu': {'reason': 'Drops prefill chunks.', 'issue': 'https://x/5'},
        // An NPU build never runs on the GPU: no GPU cell for it.
        'gpu': {'reason': 'Not an NPU problem.', 'issue': 'https://x/6'},
      },
      'file': _file('tiny_sm8650.litertlm'),
    },
    {
      'slug': 'cpu-only',
      'withhold_backends': {
        'gpu': {'reason': 'Emits <pad>.', 'issue': 'https://x/2'},
      },
      'file': _file('tiny-cpu.litertlm'),
    },
    {'slug': 'gpu', 'gpu_artisan': true, 'file': _file('tiny-gpu.litertlm')},
  ],
});

/// What the package's catalog test records for [_llm]: the generic build on
/// every native host's CPU and GPU, the web export on the web, the Qualcomm
/// build on the NPU, and the MediaTek build nowhere.
const _snapshot = {
  'package': 'flutter_edge_ai_litertlm',
  'backends_here': {
    'tiny/generic': {
      'android_arm64': ['cpu', 'gpu'],
      'macos_arm64': ['cpu', 'gpu'],
      'linux_arm64': ['cpu', 'gpu'],
      'web': <String>[],
    },
    'tiny/web': {
      'android_arm64': <String>[],
      'macos_arm64': <String>[],
      'linux_arm64': <String>[],
      'web': ['gpu'],
    },
    'tiny/npu-sm8750': {
      'android_arm64': ['npu'],
      'macos_arm64': <String>[],
      'linux_arm64': ['npu'],
      'web': <String>[],
    },
    'tiny/npu-sm8650': {
      'android_arm64': <String>[],
      'macos_arm64': <String>[],
      'linux_arm64': <String>[],
      'web': <String>[],
    },
    'tiny/npu-mt6993': {
      'android_arm64': <String>[],
      'macos_arm64': <String>[],
      'linux_arm64': <String>[],
      'web': <String>[],
    },
    'tiny/cpu-only': {
      'android_arm64': ['cpu'],
      'macos_arm64': ['cpu'],
      'linux_arm64': ['cpu'],
      'web': <String>[],
    },
    'tiny/gpu': {
      'android_arm64': <String>[],
      'macos_arm64': ['gpu'],
      'linux_arm64': <String>[],
      'web': <String>[],
    },
  },
};

const _docClaim = '''
- what: Tiny on the GPU
  variants: [tiny/generic]
  hosts: [macos_arm64]
  backends: [gpu]
  status: documented
  source: website/content/docs/models.md@COMMIT:3
''';

/// A git repo in a temp dir: model_registry/ with [claims], and a committed
/// three-line docs page the claims cite at that commit (COMMIT in [claims];
/// SIDE is a commit outside HEAD's history).
/// Returns the inputs and the commit.
(SiteInputs, String) _repo(
  String claims,
  List<Problem> problems, {
  String hosts = _hosts,
  Map<String, Object?> snapshot = _snapshot,
  List<Map<String, Object?>> evidence = const [],
  bool linuxArm64Archive = true,
  bool hook = true,
  String? pin,
  bool withoutPin = false,
  String adapterVersion = '1.16.1',
  Map<String, String> extraFiles = const {},
}) {
  final root = Directory.systemTemp.createTempSync('site_test');
  addTearDown(() => root.deleteSync(recursive: true));
  void write(String path, String content) => File(p.join(root.path, path))
    ..createSync(recursive: true)
    ..writeAsStringSync(content);
  String git(List<String> args) {
    final r = Process.runSync('git', [
      '-c',
      'user.name=test',
      '-c',
      'user.email=test@example.com',
      ...args,
    ], workingDirectory: root.path);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    return (r.stdout as String).trim();
  }

  write('website/content/docs/models.md', '---\ntitle: Models\n---\n');
  write('website/content/docs/later.md', '---\ntitle: Later\n---\n');
  git(['init', '-q']);
  git(['add', 'website/content/docs/models.md']);
  git(['commit', '-q', '-m', 'docs']);
  final commit = git(['rev-parse', 'HEAD']);
  // A commit that has the page but is not in HEAD's history, like a branch
  // that was never merged.
  final side = git(['commit-tree', 'HEAD^{tree}', '-p', 'HEAD', '-m', 'side']);
  write('model_registry/hosts.yaml', hosts);
  write(
    'model_registry/documented_claims.yaml',
    claims.replaceAll('SIDE', side).replaceAll('COMMIT', commit),
  );
  write(
    'model_registry/snapshots/flutter_edge_ai_litertlm.json',
    jsonEncode(snapshot),
  );
  write(
    'packages/flutter_edge_ai_litertlm/pubspec.yaml',
    'name: flutter_edge_ai_litertlm\nversion: $adapterVersion\n',
  );
  if (!withoutPin) write('model_registry/pub_dev.yaml', pin ?? _pin);
  extraFiles.forEach(write);
  // The web build key names the workspace litertlm_dart; a version the pin
  // does not name keeps the pin's archive checks out of these tests.
  // Skipped when a test writes any litertlm_dart file (its pubspec,
  // native_release.dart or hook), so the test's own files stand.
  if (hook &&
      !extraFiles.keys.any((k) => k.startsWith('packages/litertlm_dart/'))) {
    _workspaceRuntime('0.0.9', '0.0.9').forEach(write);
  }
  if (hook)
    write(
      'packages/litertlm_dart/hook/build.dart',
      "  checksums: {\n"
          "    'litertlm-macos_arm64.tar.gz':\n        '$_macNative',\n"
          "    'litertlm-android_arm64.tar.gz':\n        '${'b' * 64}',\n"
          "    'litertlm-ios_arm64.tar.gz':\n        '${'c' * 64}',\n"
          "    'litertlm-windows_x86_64.tar.gz':\n        '${'d' * 64}',\n"
          "    'litertlm-linux_x86_64.tar.gz':\n        '${'e' * 64}',\n"
          "${linuxArm64Archive ? "    'litertlm-linux_arm64.tar.gz':\n        '${'f' * 64}',\n" : ''}"
          '  },\n',
    );
  for (final (i, run) in evidence.indexed) {
    write('model_registry/evidence/run$i.json', jsonEncode(run));
  }
  final inputs = SiteInputs.read(
    Directory(p.join(root.path, 'model_registry')),
    problems,
  );
  return (inputs, commit);
}

SiteInputs _inputs(
  String claims,
  List<Problem> problems, {
  Map<String, Object?> snapshot = _snapshot,
  List<Map<String, Object?>> evidence = const [],
  String? pin,
}) => _repo(
  claims,
  problems,
  snapshot: snapshot,
  evidence: evidence,
  pin: pin,
).$1;

/// The fixture's pub.dev pin: the adapter at 1.16.1 on the fixture hook's
/// archives.
final _pin = _pinYaml();

String _pinYaml({
  String adapter = '1.16.1',
  String litertlmDart = '0.1.0',
  String? macos,
}) =>
    '''
packages:
  flutter_edge_ai_litertlm: $adapter
litertlm_dart: $litertlmDart
native_release: native-v${litertlmDart.split('+').first}
archives:
  android_arm64: ${'b' * 64}
  macos_arm64: ${macos ?? _macNative}
  linux_arm64: ${'f' * 64}
''';

/// A workspace litertlm_dart at [version] whose native release is
/// native-v[tag].
Map<String, String> _workspaceRuntime(String version, String tag) => {
  'packages/litertlm_dart/pubspec.yaml':
      'name: litertlm_dart\nversion: $version\n',
  'packages/litertlm_dart/lib/src/runtime/native_release.dart':
      "const liteRtLmNativeVersion = '$tag';\n",
};

/// The fixture hook's macOS archive.
final _macNative = 'a' * 64;

/// One evidence file: a macOS run of the fixture's native build and package
/// version, unless told otherwise.
Map<String, Object?> _run({
  String host = 'macos_arm64',
  String? native,
  String version = '1.16.1',
  String? litertlmDart,
  String date = '2026-10-20',
  int schema = 2,
  Map<String, Object?> cells = const {
    'tiny/generic': {
      'gpu': ['text'],
    },
  },
}) => {
  'schema_version': schema,
  'date': date,
  'host': host,
  'device': 'Test Mac',
  'commit': 'c' * 40,
  'packages': {
    'flutter_edge_ai_litertlm': version,
    'litertlm_dart': ?litertlmDart,
  },
  'native': native ?? _macNative,
  'log_sha256': 'd' * 64,
  'log_url': null,
  'cells': cells,
};

/// The claim problems, with the fixture's commit written as COMMIT.
List<String> _claimProblems(String claims) {
  final problems = <Problem>[];
  final (inputs, commit) = _repo(claims, problems);
  checkClaims(inputs, [_llm()], problems);
  return [
    for (final problem in problems)
      problem.message.replaceAll(commit, 'COMMIT'),
  ];
}

/// variant → host → backend → status, n/a cells left out.
Map<String, Map<String, Map<String, String>>> _statuses(
  String claims, {
  List<Map<String, Object?>> evidence = const [],
}) {
  final problems = <Problem>[];
  final all = cells(_inputs(claims, problems, evidence: evidence), [_llm()]);
  expect(problems, isEmpty);
  return {
    for (final MapEntry(key: id, value: hosts) in all.entries)
      id: {
        for (final MapEntry(key: h, value: byBackend) in hosts.entries)
          h: {
            for (final MapEntry(key: b, value: c) in byBackend.entries)
              b: c.status,
          },
      },
  };
}

void main() {
  group('inputs that would render a wrong page are problems', () {
    test('a snapshot with no answer for a host of hosts.yaml', () {
      final problems = <Problem>[];
      final backends = {
        for (final MapEntry(:key, :value)
            in (_snapshot['backends_here']! as Map<String, Object?>).entries)
          key: {...(value! as Map<String, Object?>)}..remove('linux_arm64'),
      };
      _repo(
        '[]',
        problems,
        snapshot: {..._snapshot, 'backends_here': backends},
      );
      expect(
        problems.map((x) => '$x'),
        contains(contains('linux_arm64: no answer for this host')),
      );
    });

    test('a registry variant its package snapshot does not answer for', () {
      final problems = <Problem>[];
      final backends = {
        ...(_snapshot['backends_here']! as Map<String, Object?>),
      }..remove('tiny/cpu-only');
      final (inputs, _) = _repo(
        '[]',
        problems,
        snapshot: {..._snapshot, 'backends_here': backends},
      );
      checkClaims(inputs, [_llm()], problems);
      expect(
        problems.map((x) => '$x'),
        contains(contains('tiny/cpu-only: no answer for this variant')),
      );
    });

    test('a package with no snapshot at all', () {
      final problems = <Problem>[];
      final (inputs, _) = _repo('[]', problems);
      final other = Entry('models/other.yaml', {
        ..._llm().data,
        'id': 'other',
        'package': 'flutter_edge_ai_other',
      });
      checkClaims(inputs, [_llm(), other], problems);
      expect(
        problems.map((x) => '$x'),
        contains(
          'snapshots/flutter_edge_ai_other.json: -: missing: its cells would '
          'read refused. Run the package\'s catalog test with UPDATE_GOLDENS=1',
        ),
      );
    });

    test('one variant without an answer for a host', () {
      final problems = <Problem>[];
      final backends = {
        ...(_snapshot['backends_here']! as Map<String, Object?>),
        'tiny/generic': {
          ...((_snapshot['backends_here']! as Map)['tiny/generic']! as Map),
        }..remove('web'),
      };
      _repo(
        '[]',
        problems,
        snapshot: {..._snapshot, 'backends_here': backends},
      );
      expect(
        problems.map((x) => '$x'),
        contains(contains('tiny/generic.web: no answer for this host')),
      );
    });

    test('a hook that is gone', () {
      final problems = <Problem>[];
      _repo('[]', problems, hook: false);
      expect(
        problems.map((x) => '$x'),
        contains(contains('hook/build.dart: -: missing')),
      );
    });

    test('a host whose native archive the hook does not name', () {
      final problems = <Problem>[];
      _repo('[]', problems, linuxArm64Archive: false);
      expect(
        problems.map((x) => '$x'),
        contains(contains('linux_arm64: the native build it runs cannot be')),
      );
    });
  });

  group('cells', () {
    test('what the package runs is untested until a claim says more', () {
      final s = _statuses(_docClaim);
      expect(s['tiny/generic']!['macos_arm64'], {
        'gpu': 'documented',
        'cpu': 'untested',
      });
      expect(s['tiny/generic']!['android_arm64'], {
        'gpu': 'untested',
        'cpu': 'untested',
      });
    });

    test('a native build has no web cell, a web export no native one', () {
      final s = _statuses('[]');
      expect(s['tiny/generic']!.keys, isNot(contains('web')));
      expect(s['tiny/web'], {
        'web': {'gpu': 'untested'},
      });
    });

    test('an NPU build lives only on its vendor platforms', () {
      final s = _statuses('[]');
      expect(s['tiny/npu-sm8750'], {
        'android_arm64': {'npu': 'untested'},
        'linux_arm64': {'npu': 'untested'},
      });
    });

    test('an NPU build the package does not run is refused there', () {
      final s = _statuses('[]');
      expect(s['tiny/npu-mt6993'], {
        'android_arm64': {'npu': 'refused'},
      });
    });

    test('a withheld build says so wherever it would run', () {
      final s = _statuses('[]');
      expect(s['tiny/old']!.keys, [
        'android_arm64',
        'macos_arm64',
        'linux_arm64',
      ]);
      for (final byBackend in s['tiny/old']!.values) {
        expect(byBackend, {'gpu': 'withheld', 'cpu': 'withheld'});
      }
    });

    test('a withheld web export says so on the web only', () {
      expect(_statuses('[]')['tiny/web-old'], {
        'web': {'gpu': 'withheld'},
      });
    });

    test('an NPU build withheld from its NPU is broken on its vendor\'s hosts '
        'only', () {
      final s = _statuses('[]');
      expect(s['tiny/npu-sm8650'], {
        'android_arm64': {'npu': 'broken'},
        'linux_arm64': {'npu': 'broken'},
      });
    });

    test('a withheld backend is broken, the rest of the build is not', () {
      final s = _statuses('[]');
      expect(s['tiny/cpu-only']!.keys, isNot(contains('web')));
      expect(s['tiny/cpu-only']!['android_arm64'], {
        'gpu': 'broken',
        'cpu': 'untested',
      });
    });

    test('a broken claim carries what is broken and its issue', () {
      final problems = <Problem>[];
      final all = cells(
        _inputs('''
- what: Tiny crashes on the NPU
  variants: [tiny/npu-sm8750]
  hosts: [android_arm64]
  backends: [npu]
  status: broken
  source: "PR #1"
  issue: https://x/3
''', problems),
        [_llm()],
      );
      final cell = all['tiny/npu-sm8750']!['android_arm64']!['npu']!;
      expect(cell.toJson(), {
        'status': 'broken',
        'source': 'PR #1',
        'note': 'Tiny crashes on the NPU',
        'issue': 'https://x/3',
      });
    });
  });

  group('each claim rule fails its own fixture', () {
    final cases = {
      'no variant': (
        _docClaim.replaceFirst('tiny/generic', 'tiny/nope'),
        'no variant "tiny/nope"',
      ),
      'unknown host': (
        _docClaim.replaceFirst('[macos_arm64]', '[ios_arm64]'),
        'unknown host "ios_arm64"',
      ),
      'unknown backend': (
        _docClaim.replaceFirst('[gpu]', '[tpu]'),
        'unknown backend "tpu"',
      ),
      'a cell the package does not run': (
        _docClaim.replaceFirst('[gpu]', '[npu]'),
        'the package does not run "tiny/generic" on macos_arm64 npu',
      ),
      'a withheld variant': (
        _docClaim.replaceFirst('tiny/generic', 'tiny/old'),
        '"tiny/old" is withheld from the catalog; its cells say why',
      ),
      'a bad status': (
        _docClaim.replaceFirst('documented', 'verified'),
        'status must be documented or broken',
      ),
      'a source YAML cut at " #"': (
        _docClaim.replaceFirst(
          'website/content/docs/models.md@COMMIT:3',
          'PR #688, device matrix',
        ),
        'the source is "PR #<n> ..." or '
            '"website/content/docs/<page>.md@<commit>:<line>[-<line>]"; quote '
            'it, since " #" starts a YAML comment',
      ),
      'a docs line not pinned to a commit': (
        _docClaim.replaceFirst('models.md@COMMIT:3', 'models.md:3'),
        'the source is "PR #<n> ..." or '
            '"website/content/docs/<page>.md@<commit>:<line>[-<line>]"; quote '
            'it, since " #" starts a YAML comment',
      ),
      'a docs range past the end': (
        _docClaim.replaceFirst('models.md@COMMIT:3', 'models.md@COMMIT:2-4'),
        'website/content/docs/models.md has 3 lines at COMMIT',
      ),
      'a range that runs backwards': (
        _docClaim.replaceFirst('models.md@COMMIT:3', 'models.md@COMMIT:3-2'),
        'the range 3-2 runs backwards',
      ),
      'a page the commit does not have': (
        _docClaim.replaceFirst('models.md@COMMIT', 'later.md@COMMIT'),
        "website/content/docs/later.md is not at COMMIT in this checkout's "
            'history',
      ),
      'a commit outside the history': (
        _docClaim.replaceFirst('COMMIT', 'SIDE'),
        'SIDE',
      ),
      'a commit that does not exist': (
        _docClaim.replaceFirst('COMMIT', 'f' * 40),
        "website/content/docs/models.md is not at ${'f' * 40} in this "
            "checkout's history",
      ),
      'a broken claim without an issue': (
        _docClaim.replaceFirst('documented', 'broken'),
        'a broken claim links its issue',
      ),
      'a litertlm_dart version on no line': (
        _docClaim.replaceFirst(
          '  source:',
          '  litertlm_dart: 0.21.0-dev.1\n  source:',
        ),
        'litertlm_dart: "0.21.0-dev.1" is not <major>.<minor>.<patch>[+N]',
      ),
    };
    for (final MapEntry(key: name, value: (claims, message)) in cases.entries) {
      if (message == 'SIDE') {
        test(name, () {
          final problems = _claimProblems(claims);
          expect(problems, hasLength(1));
          expect(problems.single, contains("in this checkout's history"));
          expect(problems.single, isNot(contains('COMMIT')));
        });
        continue;
      }
      test(name, () => expect(_claimProblems(claims), [message]));
    }

    test('the fixture itself passes', () {
      expect(_claimProblems(_docClaim), isEmpty);
    });
  });

  group('generated blocks', () {
    const doc =
        'before\n<!-- registry:x -->\nold\n<!-- /registry:x -->\nafter\n';

    test('a block replaces what is between its markers', () {
      expect(
        spliceBlock(doc, 'x', 'new'),
        'before\n<!-- registry:x -->\n\nnew\n<!-- /registry:x -->\nafter\n',
      );
    });

    test('a page without the markers, or with two, is not spliced', () {
      expect(spliceBlock('before\n', 'x', 'new'), isNull);
      expect(spliceBlock('$doc$doc', 'x', 'new'), isNull);
      expect(spliceBlock('<!-- registry:x -->\n$doc', 'x', 'new'), isNull);
      expect(
        spliceBlock('<!-- /registry:x -->\n<!-- registry:x -->\n', 'x', 'new'),
        isNull,
      );
    });

    test('check names a page that lost its markers', () {
      final problems = <Problem>[];
      checkBlocks(_inputs('[]', problems), problems);
      expect(
        [for (final problem in problems) '$problem'],
        [
          'website/content/docs/models.md: -: needs one '
              '"<!-- registry:llm-platforms -->" and, after it, one '
              '"<!-- /registry:llm-platforms -->"',
        ],
      );
    });

    /// The summary row's cells, by host label.
    Map<String, String> row(String block) {
      final lines = block
          .split('\n')
          .where((l) => l.startsWith('| ['))
          .toList();
      expect(lines, hasLength(1));
      final cells = lines.single.split(' | ');
      return {
        for (final (i, h) in ['Android', 'macOS', 'Linux arm64', 'Web'].indexed)
          h: cells[2 + i],
      };
    }

    test('a summary cell shows each backend at its best build', () {
      final problems = <Problem>[];
      final cells = row(
        llmPlatformsBlock(_inputs(_docClaim, problems), [_llm()]),
      );
      // GPU: generic untested beats old and cpu-only broken. NPU: the
      // Qualcomm build untested beats the MediaTek one refused.
      expect(cells['Android'], 'GPU&nbsp;⚪ CPU&nbsp;⚪ NPU&nbsp;⚪');
      expect(cells['macOS'], 'GPU&nbsp;📝 CPU&nbsp;⚪');
      expect(cells['Web'], 'GPU&nbsp;⚪');
    });

    test('a backend refused on every build is left out of the summary', () {
      final problems = <Problem>[];
      final snapshot =
          jsonDecode(jsonEncode(_snapshot)) as Map<String, Object?>;
      ((snapshot['backends_here']! as Map)['tiny/npu-sm8750']!
              as Map)['android_arm64'] =
          <String>[];
      // Without the NPU build that is broken there (a status of its own).
      final llm = _llm();
      final refusedOnly = Entry(llm.file, {
        ...llm.data,
        'variants': [
          for (final v in llm.data['variants']! as List)
            if ((v as Map)['slug'] != 'npu-sm8650') v,
        ],
      });
      final cells = row(
        llmPlatformsBlock(_inputs('[]', problems, snapshot: snapshot), [
          refusedOnly,
        ]),
      );
      expect(cells['Android'], 'GPU&nbsp;⚪ CPU&nbsp;⚪');
    });
  });

  group('target', () {
    const needs = 'Needs `hooks: user_defines: litertlm_dart:';

    test('models.json carries each build\'s target and user_define', () {
      final problems = <Problem>[];
      final json =
          jsonDecode(modelsJson(_inputs('[]', problems), [_llm()]))
              as Map<String, Object?>;
      // 2: `target` and `user_define` replaced `npu`.
      expect(json['schema_version'], 2);
      final variants = {
        for (final v
            in ((json['models']! as List).single as Map)['variants'] as List)
          (v as Map)['slug']: v,
      };
      Object? field(String slug, String key) => variants[slug]![key];
      expect(field('generic', 'target'), 'generic');
      expect(variants['generic']!.containsKey('user_define'), isFalse);
      expect(field('gpu', 'target'), {
        'gpu': {'runtime': 'artisan'},
      });
      expect(field('gpu', 'user_define'), 'gpu_artisan');
      expect(field('npu-sm8750', 'target'), {
        'npu': {'vendor': 'qualcomm', 'soc': 'SM8750'},
      });
      expect(field('npu-sm8750', 'user_define'), 'qualcomm_npu');
      expect(field('npu-mt6993', 'user_define'), 'mediatek_npu');
      // `target` replaces the old `npu` field.
      expect(variants.values.where((v) => v.containsKey('npu')), isEmpty);
    });

    test('a build that needs a user_define says so in its snippet, '
        'without backticks', () {
      final e = _llm();
      expect(
        installSnippet(e, 'gpu', userDefine: 'gpu_artisan'),
        endsWith(
          ' // Needs hooks: user_defines: litertlm_dart: gpu_artisan: true',
        ),
      );
      expect(installSnippet(e, 'generic'), isNot(contains('//')));
    });

    test('only a build that is offered and runs somewhere needs a define', () {
      final problems = <Problem>[];
      final all = cells(_inputs('[]', problems), [_llm()]);
      String? define(String slug) => offeredUserDefine(
        (_llm().data['variants']! as List)
            .cast<Map<String, Object?>>()
            .firstWhere((v) => v['slug'] == slug),
        all['tiny/$slug']!,
      );
      expect(define('gpu'), 'gpu_artisan');
      expect(define('npu-sm8750'), 'qualcomm_npu');
      // Refused on every host: the package runs it nowhere.
      expect(define('npu-mt6993'), isNull);
      expect(define('generic'), isNull);
      // Withheld: offered nowhere, though its cells would run.
      expect(
        offeredUserDefine({
          'gpu_artisan': true,
          'withhold': {'reason': 'x', 'issue': 'https://x/9'},
        }, all['tiny/gpu']!),
        isNull,
      );
    });

    test('the card names the user_define and the GPU runtime', () {
      final problems = <Problem>[];
      final page = registryPage(_inputs('[]', problems), [_llm()]);
      expect(
        page,
        contains(
          '<div><dt>setup</dt><dd>Needs <code>hooks: user_defines: '
          'litertlm_dart: gpu_artisan: true</code></dd></div>',
        ),
      );
      expect(page, contains('<span class="rg-tag">GPU_ARTISAN</span>'));
      expect(
        '<dt>setup</dt>'.allMatches(page),
        hasLength(3),
        reason:
            'gpu, npu-sm8750 and npu-sm8650; npu-mt6993 is refused '
            'everywhere',
      );
      expect(
        page,
        contains(
          'install();'
          ' // Needs hooks: user_defines: litertlm_dart: gpu_artisan: true'
          '</code>',
        ),
      );
      expect(page, isNot(contains('mediatek_npu')));
    });

    test('the models page lists the builds that need a user_define', () {
      final problems = <Problem>[];
      final block = llmPlatformsBlock(_inputs('[]', problems), [_llm()]);
      final listed = block
          .split('\n')
          .where((l) => l.startsWith('- ['))
          .toList();
      expect(listed, [
        '- [Tiny](/docs/registry#tiny) `npu-sm8750`: $needs qualcomm_npu: true`',
        '- [Tiny](/docs/registry#tiny) `npu-sm8650`: $needs qualcomm_npu: true`',
        '- [Tiny](/docs/registry#tiny) `gpu`: $needs gpu_artisan: true`',
      ]);
    });
  });

  group('evidence', () {
    String macGpu(
      List<Map<String, Object?>> evidence, {
      String claims = '[]',
    }) => _statuses(
      claims,
      evidence: evidence,
    )['tiny/generic']!['macos_arm64']!['gpu']!;

    test('a run on the native build shipped now verifies its cell', () {
      expect(macGpu([_run()]), 'verified');
      expect(macGpu([_run(version: '1.16.0')]), 'verified');
    });

    test('a run on another native build is stale; on another minor version '
        'of the package, on the same engine, verified', () {
      expect(macGpu([_run(native: 'e' * 64)]), 'stale');
      expect(macGpu([_run(version: '1.15.0')]), 'verified');
      expect(
        macGpu([_run(native: 'e' * 64), _run(date: '2026-01-01')]),
        'verified',
      );
    });

    test('the native build judged is the pinned pub.dev one, not the hook', () {
      String status(String pin, List<Map<String, Object?>> runs) {
        final problems = <Problem>[];
        final all = cells(_repo('[]', problems, pin: pin, evidence: runs).$1, [
          _llm(),
        ]);
        expect(problems, isEmpty);
        return all['tiny/generic']!['macos_arm64']!['gpu']!.status;
      }

      // The hook (the workspace) moved to 'a' * 64; pub.dev still ships
      // 'e' * 64: a run on the workspace's build is stale, one on pub.dev's
      // verified.
      final published = _pinYaml(macos: 'e' * 64);
      expect(status(published, [_run()]), 'stale');
      expect(status(published, [_run(native: 'e' * 64)]), 'verified');
      expect(
        status(published, [_run(native: 'e' * 64, date: '2026-01-01'), _run()]),
        'verified',
      );
    });

    group('a run holds within one compatibility line (major.minor)', () {
      // pub.dev ships litertlm_dart [pinned] with [macos] as its macOS
      // archive; [run] is the one recorded run.
      Cell cell(
        String pinned,
        Map<String, Object?> run, {
        String? macos,
        String adapter = '1.16.1',
        String host = 'macos_arm64',
      }) {
        final problems = <Problem>[];
        final all = cells(
          _repo(
            '[]',
            problems,
            pin: _pinYaml(
              adapter: adapter,
              litertlmDart: pinned,
              macos: macos ?? 'e' * 64,
            ),
            evidence: [run],
          ).$1,
          [_llm()],
        );
        expect(problems, isEmpty);
        return all['tiny/generic']![host]!['gpu']!;
      }

      String status(String pinned, Map<String, Object?> run, {String? macos}) =>
          cell(pinned, run, macos: macos).status;

      test('a rebuild of the same engine (new archive bytes) holds', () {
        expect(status('0.1.0+1', _run(litertlmDart: '0.1.0')), 'verified');
        expect(status('0.1.0+2', _run(litertlmDart: '0.1.0+1')), 'verified');
        expect(status('0.1.0+1', _run(litertlmDart: '0.1.0+1')), 'verified');
      });

      test('a run newer than the shipped release does not count', () {
        expect(status('0.1.0', _run(litertlmDart: '0.1.0+1')), 'stale');
        expect(status('0.1.0+1', _run(litertlmDart: '0.1.0+2')), 'stale');
        expect(status('0.20.1+1', _run(litertlmDart: '0.20.2')), 'stale');
        // +N is compared as a number, as pub does.
        expect(status('0.20.1+10', _run(litertlmDart: '0.20.1+9')), 'verified');
        expect(status('0.20.1+9', _run(litertlmDart: '0.20.1+10')), 'stale');
      });

      test(
        'another engine on the same line holds: 0.20.1+1 verifies 0.20.2',
        () {
          expect(status('0.20.2', _run(litertlmDart: '0.20.1+1')), 'verified');
          // The note names the run's own litertlm_dart, not the pin's.
          expect(
            cell('0.20.2', _run(litertlmDart: '0.20.1+1')).note,
            contains('litertlm_dart 0.20.1+1'),
          );
          expect(status('0.20.2+3', _run(litertlmDart: '0.20.0')), 'verified');
          expect(status('0.20.2', _run(litertlmDart: '0.20.2')), 'verified');
          // Newer than the pin: what pub.dev ships never ran it.
          expect(status('0.20.1', _run(litertlmDart: '0.20.2')), 'stale');
          expect(status('0.1.1', _run(litertlmDart: '0.1.0')), 'verified');
        },
      );

      test('another line is stale: 0.19.1 does not verify 0.20.x', () {
        for (final pinned in ['0.20.0', '0.20.1+1', '0.20.2']) {
          expect(
            status(pinned, _run(litertlmDart: '0.19.1+4')),
            'stale',
            reason: pinned,
          );
        }
        expect(status('0.20.2', _run(litertlmDart: '0.19.1')), 'stale');
        expect(status('0.21.0', _run(litertlmDart: '0.20.2')), 'stale');
      });

      test('a version on no line counts on no line: the archive decides', () {
        expect(status('0.21.0', _run(litertlmDart: '0.21.0-dev.1')), 'stale');
        expect(status('0.20.1+1', _run(litertlmDart: '0.21.0')), 'stale');
        // No litertlm_dart recorded, same line, another archive.
        expect(status('0.20.1+1', _run()), 'stale');
        expect(
          status(
            '0.21.0',
            _run(litertlmDart: '0.21.0-dev.1'),
            macos: _macNative,
          ),
          'verified',
        );
      });

      test('a workspace version on no line counts nothing by line', () {
        final problems = <Problem>[];
        final inputs = _repo(
          '[]',
          problems,
          withoutPin: true,
          evidence: [_run(litertlmDart: '0.20.1+1', native: '9' * 64)],
          extraFiles: _workspaceRuntime('0.20.2-dev.1', '0.20.2'),
        ).$1;
        expect(inputs.workspaceRuntime?.version, '0.20.2-dev.1');
        expect(
          cells(inputs, [
            _llm(),
          ])['tiny/generic']!['macos_arm64']!['gpu']!.status,
          'stale',
        );
      });

      test('another line is stale, even on the same bytes', () {
        for (final pinned in ['0.2.0', '1.1.0', '1.0.0']) {
          expect(
            status(pinned, _run(litertlmDart: '0.1.0'), macos: _macNative),
            'stale',
            reason: pinned,
          );
        }
      });

      test("the package's own minor version does not decide", () {
        expect(
          status('0.1.0+1', _run(litertlmDart: '0.1.0', version: '1.15.0')),
          'verified',
        );
      });

      test('a run that recorded no litertlm_dart: the archive decides', () {
        expect(status('0.1.0+1', _run()), 'stale');
        expect(status('0.1.0+1', _run(native: 'e' * 64)), 'verified');
      });

      test('the web keeps its exact build: the adapter and the litertlm_dart '
          "an app resolves, not litertlm_dart's engine version", () {
        Map<String, Object?> web(String adapter, String litertlmDart) => {
          ..._run(
            host: 'web',
            native: webBuildKey(adapter, litertlmDart),
            litertlmDart: litertlmDart,
            cells: const {
              'tiny/web': {
                'gpu': ['text'],
              },
            },
          ),
          'file_check': webFileCheck,
        };
        String webStatus(
          String adapter,
          String litertlmDart,
          Map<String, Object?> run,
        ) {
          final problems = <Problem>[];
          final all = cells(
            _repo(
              '[]',
              problems,
              pin: _pinYaml(adapter: adapter, litertlmDart: litertlmDart),
              evidence: [run],
            ).$1,
            [_llm()],
          );
          expect(problems, isEmpty);
          return all['tiny/web']!['web']!['gpu']!.status;
        }

        expect(
          webStatus('1.16.1', '0.1.0', web('1.16.1', '0.1.0')),
          'verified',
        );
        // Same litertlm_dart, an adapter patch that moved its JavaScript.
        expect(webStatus('1.16.2', '0.1.0', web('1.16.1', '0.1.0')), 'stale');
        // Same adapter and compatibility line, a litertlm_dart release that may
        // move the page's @litert-lm/core pin, which lives in litertlm_dart.
        expect(webStatus('1.16.1', '0.1.0+1', web('1.16.1', '0.1.0')), 'stale');
      });

      test('the note says what ran: an archive no release here names '
          'gets no tag', () {
        expect(
          cell('0.1.0+1', _run(litertlmDart: '0.1.0', native: '9' * 64)).note,
          'Test Mac, 2026-10-20, litertlm_dart 0.1.0',
        );
      });

      test('with no pin, the workspace litertlm_dart is what ships', () {
        final problems = <Problem>[];
        final inputs = _repo(
          '[]',
          problems,
          withoutPin: true,
          evidence: [_run(litertlmDart: '0.1.0', native: '9' * 64)],
          extraFiles: _workspaceRuntime('0.1.0+3', '0.1.0-b'),
        ).$1;
        expect(
          [for (final x in problems) '$x'],
          [contains('pub_dev.yaml: -: missing')],
        );
        expect(inputs.workspaceRuntime?.version, '0.1.0+3');
        expect(
          cells(inputs, [
            _llm(),
          ])['tiny/generic']!['macos_arm64']!['gpu']!.status,
          'verified',
        );
      });
    });

    test('a workspace litertlm_dart with no version is none; a pin with a '
        'malformed one is refused', () {
      final problems = <Problem>[];
      final inputs = _repo(
        '[]',
        problems,
        extraFiles: {
          'packages/litertlm_dart/pubspec.yaml': 'name: litertlm_dart\n',
        },
      ).$1;
      // The web build is the adapter with the litertlm_dart an app resolves
      // (webBuildKey): without a litertlm_dart version it has no name.
      expect(problems.map((x) => '$x'), [
        'hosts.yaml: web: the build it runs cannot be named: the adapter or '
            'the workspace litertlm_dart has no version, and the web build '
            'is named by both; every run there would read as stale',
      ]);
      expect(inputs.workspaceRuntime, isNull);
      expect(inputs.recordedVersions.containsKey('litertlm_dart'), isFalse);
      for (final malformed in ['0.20', "'^0.1.0'", "'0.1.0-dev'"]) {
        final bad = <Problem>[];
        _repo('[]', bad, pin: _pinYaml(litertlmDart: malformed));
        expect(
          bad.map((x) => '$x'),
          contains(contains('litertlm_dart: a version')),
          reason: malformed,
        );
      }
    });

    test('evidence records the workspace litertlm_dart; a malformed one '
        'is refused', () {
      final problems = <Problem>[];
      final inputs = _repo(
        '[]',
        problems,
        extraFiles: _workspaceRuntime('0.1.0+1', '0.1.0-a'),
      ).$1;
      expect(problems, isEmpty);
      expect(inputs.recordedVersions['litertlm_dart'], '0.1.0+1');
      expect(
        inputs.recordedVersions['flutter_edge_ai_litertlm'],
        inputs.versions['flutter_edge_ai_litertlm'],
      );
      final bad = <Problem>[];
      checkEvidence(
        inputs,
        [_llm()],
        bad,
        runs: [
          EvidenceRun.fromJson(
            'bad.json',
            _run(litertlmDart: '0.1.0-dev'),
            fail,
          )!,
        ],
      );
      expect(bad.map((x) => '$x'), [
        contains('packages.litertlm_dart: "0.1.0-dev"'),
      ]);
    });

    test("evidence refuses a workspace litertlm_dart that is not on its "
        "native release's engine: a hook moved without a bump", () {
      String? refusal(Map<String, String> files) {
        final found = <Problem>[];
        final inputs = _repo('[]', found, extraFiles: files).$1;
        expect(found, isEmpty);
        return inputs.evidenceRefusal('macos_arm64');
      }

      // Versions other than the pinned 0.1.0, so checkPin stays out of it;
      // and `check` itself does not refuse (expect(found, isEmpty)).
      expect(refusal(_workspaceRuntime('0.1.0+1', '0.1.0')), isNull);
      expect(refusal(_workspaceRuntime('0.1.0+4', '0.1.0-a')), isNull);
      expect(
        refusal(_workspaceRuntime('0.1.0+1', '0.2.0')),
        contains(
          'litertlm_dart 0.1.0+1 in the workspace, but its native '
          'release is native-v0.2.0',
        ),
      );
      expect(
        refusal(_workspaceRuntime('0.1.0+1', '0.1.0-ab')),
        contains('its native release is native-v0.1.0-ab:'),
      );
      expect(
        refusal(_workspaceRuntime('0.1.0+1', '0.1.1')),
        contains('its native release is native-v0.1.1:'),
      );
      // A hook whose native release cannot be read names no engine.
      expect(
        refusal({
          'packages/litertlm_dart/pubspec.yaml':
              'name: litertlm_dart\nversion: 0.1.0+1\n',
        }),
        contains('its native release is not named'),
      );
      // The fixture's own workspace litertlm_dart, on its engine.
      expect(refusal(const {}), isNull);
      // A web run is judged by the adapter version, not the native build.
      final found = <Problem>[];
      expect(
        _repo(
          '[]',
          found,
          extraFiles: _workspaceRuntime('0.1.0+1', '0.2.0'),
        ).$1.evidenceRefusal('web'),
        isNull,
      );
    });

    test("a web cell's note names the adapter and litertlm_dart, which "
        'decide it', () {
      final problems = <Problem>[];
      final note = cells(
        _repo(
          '[]',
          problems,
          evidence: [
            {
              ..._run(
                host: 'web',
                native: webBuildKey('1.16.1', '0.1.0'),
                litertlmDart: '0.1.0',
                cells: const {
                  'tiny/web': {
                    'gpu': ['text'],
                  },
                },
              ),
              'file_check': webFileCheck,
            },
          ],
        ).$1,
        [_llm()],
      )['tiny/web']!['web']!['gpu']!.note;
      expect(problems, isEmpty);
      expect(
        note,
        'Test Mac, 2026-10-20, flutter_edge_ai_litertlm 1.16.1, '
        'litertlm_dart 0.1.0',
      );
    });

    test("a cell's note names the run's litertlm_dart and its native "
        'release when the run recorded litertlm_dart, else the package', () {
      Cell cell(List<Map<String, Object?>> runs) {
        final problems = <Problem>[];
        final all = cells(
          _repo('[]', problems, pin: _pinYaml(), evidence: runs).$1,
          [_llm()],
        );
        return all['tiny/generic']!['macos_arm64']!['gpu']!;
      }

      expect(
        cell([_run(litertlmDart: '0.1.0')]).note,
        'Test Mac, 2026-10-20, litertlm_dart 0.1.0, native-v0.1.0',
      );
      // A native build no release names: the release is left out.
      expect(
        cell([_run(litertlmDart: '0.2.0', native: '9' * 64)]).note,
        'Test Mac, 2026-10-20, litertlm_dart 0.2.0',
      );
      expect(
        cell([_run()]).note,
        'Test Mac, 2026-10-20, flutter_edge_ai_litertlm 1.16.1',
      );
    });

    test("a run's package version does not decide, the pinned or the "
        "workspace's", () {
      String status({required String workspace, required String run}) {
        final problems = <Problem>[];
        final all = cells(
          _repo(
            '[]',
            problems,
            adapterVersion: workspace,
            evidence: [_run(version: run)],
          ).$1,
          [_llm()],
        );
        expect(problems, isEmpty);
        return all['tiny/generic']!['macos_arm64']!['gpu']!.status;
      }

      // The workspace bumped to 1.17.0 ahead of its release, pub.dev ships
      // 1.16.1: a run on the same engine verifies with either.
      expect(status(workspace: '1.17.0', run: '1.16.0'), 'verified');
      expect(status(workspace: '1.17.0', run: '1.17.0'), 'verified');
    });

    test('a repository with packages needs the pin', () {
      final problems = <Problem>[];
      _repo('[]', problems, withoutPin: true);
      expect(
        problems.map((x) => '$x'),
        contains(contains('pub_dev.yaml: -: missing')),
      );
    });

    group('a catalog package pub.dev does not ship yet', () {
      const files = {
        'model_registry/snapshots/flutter_edge_ai_mediapipe.json':
            '{"package":"flutter_edge_ai_mediapipe","backends_here":'
            '{"unreleased-model/generic":{"android_arm64":["cpu"],'
            '"macos_arm64":["cpu"],"linux_arm64":[],"web":[]}}}',
        'packages/flutter_edge_ai_mediapipe/pubspec.yaml':
            'name: flutter_edge_ai_mediapipe\nversion: 1.3.3\n',
        // A normal in-progress section changes nothing: only the pin file
        // says a catalog is unreleased.
        'packages/flutter_edge_ai_mediapipe/CHANGELOG.md':
            '## Unreleased\n- x\n\n## 1.3.3\n- y\n',
      };
      final listed = _pin.replaceFirst(
        'packages:\n',
        'unreleased_catalogs:\n  - flutter_edge_ai_mediapipe\npackages:\n',
      );

      test('listed in the pin file it needs no pin and is not shipped', () {
        final problems = <Problem>[];
        final inputs = _repo('[]', problems, pin: listed, extraFiles: files).$1;
        expect(problems.map((x) => '$x'), isEmpty);
        expect(
          inputs.shipped.keys,
          isNot(contains('flutter_edge_ai_mediapipe')),
        );
        expect(inputs.unreleased, {'flutter_edge_ai_mediapipe'});
      });

      test('its models are left off the generated site', () {
        final problems = <Problem>[];
        final inputs = _repo('[]', problems, pin: listed, extraFiles: files).$1;
        final unreleasedModel = Entry('models/unreleased-model.yaml', {
          'id': 'unreleased-model',
          'kind': 'embedder',
          'package': 'flutter_edge_ai_mediapipe',
          'display_name': 'Unreleased model',
          'license': 'apache-2.0',
          'variants': [
            {'slug': 'generic', 'file': _file('u.tflite')},
          ],
        });
        final out = {
          for (final f in generateSite(inputs, [_llm(), unreleasedModel]))
            f.path: f.content,
        };
        expect(out['website/web/models.json'], contains('"tiny"'));
        expect(
          out['website/web/models.json'],
          isNot(contains('unreleased-model')),
        );
        expect(
          out['website/content/docs/registry.md'],
          isNot(contains('unreleased-model')),
        );
      });

      test('not listed, a missing pin is a problem whatever the CHANGELOG '
          'says', () {
        final problems = <Problem>[];
        _repo('[]', problems, extraFiles: files);
        expect(
          problems.map((x) => '$x'),
          contains(contains('flutter_edge_ai_mediapipe ships a catalog')),
        );
      });

      test('listed and pinned is a problem', () {
        final problems = <Problem>[];
        _repo(
          '[]',
          problems,
          pin: listed.replaceFirst(
            'packages:\n',
            'packages:\n  flutter_edge_ai_mediapipe: 1.3.3\n',
          ),
          extraFiles: files,
        );
        expect(
          problems.map((x) => '$x'),
          contains(contains('flutter_edge_ai_mediapipe is pinned')),
        );
      });

      test('listed with no catalog is a problem', () {
        final problems = <Problem>[];
        _repo(
          '[]',
          problems,
          pin: _pin.replaceFirst(
            'packages:\n',
            'unreleased_catalogs:\n  - flutter_edge_ai_nothing\npackages:\n',
          ),
        );
        expect(
          problems.map((x) => '$x'),
          contains(contains('flutter_edge_ai_nothing has no catalog')),
        );
      });
    });

    test('a pin with no archive for a host makes it stale everywhere', () {
      final problems = <Problem>[];
      _repo(
        '[]',
        problems,
        pin: _pin.replaceFirst(RegExp(r'  linux_arm64: f+\n'), ''),
      );
      expect(
        problems.map((x) => '$x'),
        contains(contains('no native build for host linux_arm64')),
      );
    });

    test('a pin that disagrees with the same litertlm_dart version', () {
      final problems = <Problem>[];
      _repo(
        '[]',
        problems,
        pin: _pinYaml(macos: 'e' * 64),
        extraFiles: {
          'packages/litertlm_dart/pubspec.yaml':
              'name: litertlm_dart\nversion: 0.1.0\n',
          'packages/litertlm_dart/lib/src/runtime/native_release.dart':
              "const liteRtLmNativeVersion = '0.1.0';\n",
        },
      );
      expect(
        problems.map((x) => '$x'),
        contains(contains('archives.macos_arm64: differs from litertlm_dart')),
      );
    });

    test('a run outranks a documented claim', () {
      expect(macGpu([_run()], claims: _docClaim), 'verified');
    });

    test('a verified cell is the best in the summary', () {
      final problems = <Problem>[];
      final block = llmPlatformsBlock(
        _inputs('[]', problems, evidence: [_run()]),
        [_llm()],
      );
      expect(block, contains('GPU&nbsp;✅'));
    });

    List<String> evidenceProblems(
      List<Map<String, Object?>> evidence, {
      String claims = '[]',
    }) {
      final problems = <Problem>[];
      final inputs = _inputs(claims, problems, evidence: evidence);
      checkEvidence(inputs, [_llm()], problems);
      return [for (final problem in problems) problem.message];
    }

    test('check: the fixture run passes', () {
      expect(evidenceProblems([_run()]), isEmpty);
    });

    test('check: a cell the package does not run', () {
      expect(
        evidenceProblems([
          _run(
            cells: const {
              'tiny/generic': {
                'npu': ['text'],
              },
            },
          ),
        ]),
        ['the package does not run "tiny/generic" on macos_arm64 npu'],
      );
    });

    test('check: a withheld variant, an unknown variant, an unknown host', () {
      expect(
        evidenceProblems([
          _run(
            cells: const {
              'tiny/old': {
                'gpu': ['text'],
              },
              'tiny/nope': {
                'gpu': ['text'],
              },
            },
          ),
          _run(host: 'windows_arm64'),
        ]),
        [
          '"tiny/old" is withheld from the catalog',
          'no variant "tiny/nope"',
          'unknown host "windows_arm64"',
        ],
      );
    });

    test('check: a pass where a claim says broken', () {
      final broken = _docClaim
          .replaceFirst('documented', 'broken')
          .replaceFirst('  source:', '  issue: https://x/5\n  source:');
      // Until it is settled, the site keeps the warning.
      expect(macGpu([_run()], claims: broken), 'broken');
      expect(evidenceProblems([_run()], claims: broken), [
        '"tiny/generic" passed on macos_arm64 gpu, which '
            'documented_claims.yaml says is broken; settle which is right',
      ]);
    });

    test('a broken claim made on a later release of the line wins over '
        'earlier evidence; same, newer or no version keeps the conflict', () {
      String broken(String? version) => _docClaim
          .replaceFirst('documented', 'broken')
          .replaceFirst(
            '  source:',
            '  issue: https://x/5\n'
                '${version == null ? '' : '  litertlm_dart: $version\n'}'
                '  source:',
          );
      const conflict =
          '"tiny/generic" passed on macos_arm64 gpu, which '
          'documented_claims.yaml says is broken; settle which is right';
      // Earlier on the line: the claim stands, no conflict, the cell broken.
      for (final ran in ['0.1.0', '0.1.0+3']) {
        final run = _run(litertlmDart: ran);
        expect(
          evidenceProblems([run], claims: broken('0.1.1')),
          isEmpty,
          reason: ran,
        );
        expect(macGpu([run], claims: broken('0.1.1')), 'broken');
      }
      expect(
        evidenceProblems([
          _run(litertlmDart: '0.1.0'),
        ], claims: broken('0.1.0+1')),
        isEmpty,
      );
      // The same release, a newer one, another line, no version on either
      // side: still a conflict.
      for (final (claim, ran) in [
        ('0.1.0', '0.1.0'),
        ('0.1.0', '0.1.0+1'),
        ('0.2.0', '0.1.0'),
        (null, '0.1.0'),
        ('0.1.1', null),
      ]) {
        expect(
          evidenceProblems([_run(litertlmDart: ran)], claims: broken(claim)),
          [conflict],
          reason: '$claim $ran',
        );
      }
    });

    test('check: a malformed file', () {
      final run = _run()
        ..remove('commit')
        ..['extra'] = 1;
      expect(evidenceProblems([run]), [
        'unknown key "extra"',
        'commit: required',
      ]);
    });

    test('an unavailable log hash names where the logs are retained', () {
      final problems = <Problem>[];
      final run = EvidenceRun.fromJson('f.json', {
        ..._run(),
        'log_sha256': null,
        'log_location': "Logs retained on Sasha's MacBook",
      }, (m) => problems.add(Problem('f', '-', m)));
      expect(problems, isEmpty);
      expect(run!.logSha256, isNull);
      expect(run.logLocation, "Logs retained on Sasha's MacBook");
      expect(run.toJson()['log_sha256'], isNull);

      final missingLocation = <Problem>[];
      EvidenceRun.fromJson('f.json', {
        ..._run(),
        'log_sha256': null,
      }, (m) => missingLocation.add(Problem('f', '-', m)));
      expect(
        missingLocation.map((p) => p.message),
        contains('log_location is required when log_sha256 is unavailable'),
      );
    });

    test('a log: lines anywhere in it, logcat prefixes, bad lines named', () {
      final errors = <String>[];
      final lines = parseEvidenceLog(
        'noise\n'
        'I/flutter (123): FEA_EVIDENCE v2 {"variant":"a/b","host":"android_arm64",'
        '"backend":"gpu","check":"text"}\n'
        'FEA_EVIDENCE v2 {"variant":"a/b"}\n'
        'FEA_EVIDENCE v2 not json\n'
        'FEA_EVIDENCE_SKIP {"file":"x"}\n',
        (line, m) => errors.add('$line: $m'),
      );
      expect(lines, hasLength(1));
      expect(lines.single.host, 'android_arm64');
      expect(errors, hasLength(2));
      expect(errors.first, startsWith('3: needs variant'));
      expect(errors.last, startsWith('4: not JSON'));
    });

    test('a v1 line is refused: it named the text model\'s backend for the '
        'encoders', () {
      final errors = <String>[];
      final lines = parseEvidenceLog(
        'FEA_EVIDENCE v1 {"variant":"a/b","host":"macos_arm64",'
        '"backend":"gpu","check":"audio"}\n',
        (line, m) => errors.add('$line: $m'),
      );
      expect(lines, isEmpty);
      expect(errors.single, contains('v1 line'));
    });

    test('a schema 1 file counts no vision or audio check', () {
      final problems = <Problem>[];
      final run = EvidenceRun.fromJson(
        'f.json',
        _run(
          schema: 1,
          cells: const {
            'tiny/generic': {
              'cpu': ['text'],
              'gpu': ['audio', 'text', 'vision'],
            },
            'tiny/audio-only': {
              'gpu': ['audio'],
            },
          },
        ),
        (m) => problems.add(Problem('f', '-', m)),
      )!;
      expect(problems, isEmpty);
      expect(run.cells, {
        'tiny/generic': {
          'cpu': ['text'],
          'gpu': ['text'],
        },
      });
      expect(run.toJson()['schema_version'], 1);
      final v2 = EvidenceRun.fromJson(
        'f.json',
        _run(
          cells: const {
            'tiny/generic': {
              'cpu': ['audio'],
            },
          },
        ),
        (m) => problems.add(Problem('f', '-', m)),
      )!;
      expect(v2.cells['tiny/generic'], {
        'cpu': ['audio'],
      });
    });

    test('a run is one host, on a device, with a native build', () {
      EvidenceLine line(
        String host, {
        bool simulator = false,
        String? pinnedBy,
      }) => (
        variant: 'tiny/generic',
        host: host,
        backend: 'gpu',
        check: 'text',
        simulator: simulator,
        pinnedBy: pinnedBy,
        npuVendor: null,
        process: null,
      );
      String? why(List<EvidenceLine> lines, {String? native = 'n'}) {
        String? error;
        runFromLines(
          lines,
          file: 'f.json',
          date: '2026-10-20',
          device: 'd',
          commit: 'c' * 40,
          packages: const {},
          native: native,
          logSha256: 'd' * 64,
          logUrl: null,
          error: (m) => error = m,
        );
        return error;
      }

      expect(why([]), contains('no "FEA_EVIDENCE v2 " line'));
      expect(
        why([line('macos_arm64'), line('ios_arm64')]),
        contains('one run is one host'),
      );
      expect(why([line('ios_arm64', simulator: true)]), contains('simulator'));
      expect(why([line('macos_arm64')], native: null), contains('no native'));
      expect(why([line('macos_arm64')]), isNull);
    });

    test('a web run names its builds by the pinned catalog URL, and only a '
        'web run does', () {
      EvidenceLine line(String host, String? pinnedBy) => (
        variant: 'tiny/web',
        host: host,
        backend: 'gpu',
        check: 'text',
        simulator: false,
        pinnedBy: pinnedBy,
        npuVendor: null,
        process: null,
      );
      EvidenceRun? run(List<EvidenceLine> lines, List<String> errors) =>
          runFromLines(
            lines,
            file: 'f.json',
            date: '2026-11-30',
            device: 'd',
            commit: 'c' * 40,
            packages: const {},
            native: 'n',
            logSha256: 'd' * 64,
            logUrl: null,
            error: errors.add,
          );

      final errors = <String>[];
      final web = run([line('web', webFileCheck)], errors)!;
      expect(errors, isEmpty);
      expect(web.toJson()['file_check'], webFileCheck);

      expect(run([line('web', null)], errors), isNull);
      expect(errors.last, contains('a web line must say'));
      expect(run([line('macos_arm64', webFileCheck)], errors), isNull);
      expect(errors.last, contains('never by a URL'));
      final native = run([line('macos_arm64', null)], errors)!;
      expect(native.toJson().containsKey('file_check'), isFalse);
    });

    test('a web evidence file must say file_check, a native one must not', () {
      List<String> problems(Map<String, Object?> json) {
        final found = <String>[];
        EvidenceRun.fromJson('f.json', json, found.add);
        return found;
      }

      expect(
        problems({..._run(), 'host': 'web'}),
        contains(contains('a web run must say')),
      );
      expect(
        problems({..._run(), 'host': 'web', 'file_check': webFileCheck}),
        isEmpty,
      );
      expect(
        problems({..._run(), 'file_check': webFileCheck}),
        contains(contains('only a web run names one')),
      );
      // Malformed, not a string: reported, never a TypeError.
      expect(
        problems({..._run(), 'host': 'web', 'file_check': 1}),
        contains(contains('a web run must say')),
      );
      expect(
        problems({..._run(), 'file_check': 1}),
        contains(contains('only a web run names one')),
      );
    });

    test('a log line carries pinned_by when it has one', () {
      final lines = parseEvidenceLog(
        'FEA_EVIDENCE v2 {"variant":"a/web","host":"web","backend":"gpu",'
        '"check":"text","pinned_by":"catalog_url"}\n',
        (_, m) => fail(m),
      );
      expect(lines.single.pinnedBy, webFileCheck);
    });

    test('a pinned_by that is not a string is an error, on any host', () {
      final errors = <String>[];
      final lines = parseEvidenceLog(
        'FEA_EVIDENCE v2 {"variant":"a/web","host":"web","backend":"gpu",'
        '"check":"text","pinned_by":1}\n'
        'FEA_EVIDENCE v2 {"variant":"a/b","host":"macos_arm64",'
        '"backend":"gpu","check":"text","pinned_by":null}\n',
        (line, m) => errors.add('$line: $m'),
      );
      expect(lines, isEmpty);
      expect(errors, [
        '1: pinned_by must be a string, not 1',
        '2: pinned_by must be a string, not null',
      ]);
    });
  });

  group(
    'a generic build on an NPU that compiles it on the device (NVIDIA)',
    () {
      const hosts = '''
- id: macos_arm64
  label: macOS
- id: linux_x64
  label: Linux x64
- id: windows_x64
  label: Windows
- id: linux_arm64
  label: Linux arm64
''';
      const snapshot = {
        'package': 'flutter_edge_ai_litertlm',
        'backends_here': {
          'tiny/generic': {
            'macos_arm64': ['cpu', 'gpu'],
            'linux_x64': ['cpu', 'gpu', 'npu'],
            'windows_x64': ['cpu', 'gpu', 'npu'],
            'linux_arm64': ['cpu', 'gpu'],
          },
          'tiny/npu-sm8750': {
            'macos_arm64': <String>[],
            'linux_x64': <String>[],
            'windows_x64': <String>[],
            'linux_arm64': ['npu'],
          },
          'tiny/old': {
            'macos_arm64': <String>[],
            'linux_x64': <String>[],
            'windows_x64': <String>[],
            'linux_arm64': <String>[],
          },
        },
      };
      Entry llm() => Entry('models/tiny.yaml', {
        'id': 'tiny',
        'kind': 'llm',
        'package': 'flutter_edge_ai_litertlm',
        'display_name': 'Tiny',
        'license': 'apache-2.0',
        'variants': [
          {'slug': 'generic', 'file': _file('tiny.litertlm')},
          {
            'slug': 'npu-sm8750',
            'npu': {'vendor': 'qualcomm', 'soc': 'SM8750'},
            'file': _file('tiny_sm8750.litertlm'),
          },
          {
            'slug': 'old',
            'withhold': {'reason': 'Fails to load.', 'issue': 'https://x/1'},
            'file': _file('tiny-old.litertlm'),
          },
        ],
      });
      SiteInputs inputs(
        List<Problem> problems, {
        List<Map<String, Object?>> evidence = const [],
        String claims = '[]',
      }) => _repo(
        claims,
        problems,
        hosts: hosts,
        snapshot: snapshot,
        evidence: evidence,
        pin: '${_pin}  linux_x64: ${'e' * 64}\n  windows_x64: ${'d' * 64}\n',
      ).$1;

      test('the NPU cell of a generic build on Linux x64 and Windows x64 is '
          'untested, NVIDIA, on-device compile; no other cell says so', () {
        final problems = <Problem>[];
        final all = cells(inputs(problems), [llm()]);
        expect(problems, isEmpty);
        for (final host in ['linux_x64', 'windows_x64']) {
          expect(all['tiny/generic']![host]!['npu']!.toJson(), {
            'status': 'untested',
            'note': 'NVIDIA, on-device compile',
          }, reason: host);
          expect(all['tiny/generic']![host]!['gpu']!.note, isNull);
        }
        expect(
          all['tiny/generic']!['macos_arm64']!.containsKey('npu'),
          isFalse,
        );
      });

      test('one process, one NPU vendor: npu lines of one process whose '
          'vendors (named, else the build\'s target) differ are refused; '
          'lines of separate processes, or naming none, are not', () {
        EvidenceLine line(String variant, {String? vendor, int? process}) => (
          variant: variant,
          host: 'windows_x64',
          backend: 'npu',
          check: 'text',
          simulator: false,
          pinnedBy: null,
          npuVendor: vendor,
          process: process,
        );
        String? target(String variant) =>
            variant == 'tiny/npu-ptl' ? 'intel' : null;
        expect(
          npuVendorConflict([
            line('tiny/generic', vendor: 'nvidia', process: 7),
            line('tiny/npu-ptl', process: 7),
          ], target),
          allOf(contains('process 7'), contains('intel'), contains('nvidia')),
        );
        expect(
          npuVendorConflict([
            line('tiny/generic', vendor: 'nvidia', process: 7),
            line('tiny/npu-ptl', process: 8),
          ], target),
          isNull,
        );
        expect(
          npuVendorConflict([
            line('tiny/generic', vendor: 'nvidia'),
            line('tiny/npu-ptl'),
          ], target),
          isNull,
        );
        final errors = <String>[];
        final lines = parseEvidenceLog(
          'FEA_EVIDENCE v2 {"variant":"a/b","host":"windows_x64",'
          '"backend":"npu","check":"text","process":42}\n'
          'FEA_EVIDENCE v2 {"variant":"a/b","host":"windows_x64",'
          '"backend":"npu","check":"text","process":"x"}\n',
          (line, m) => errors.add('$line: $m'),
        );
        expect(lines.single.process, 42);
        expect(errors.single, startsWith('2: process must be an integer'));
      });

      test('the models table shows the NVIDIA NPU apart from a vendor\'s NPU '
          'build, and lists nvidia_npu among the user_defines', () {
        final problems = <Problem>[];
        final block = llmPlatformsBlock(inputs(problems), [llm()]);
        final linuxArm64 = block
            .split('\n')
            .firstWhere((l) => l.startsWith('| [Tiny]'));
        expect(linuxArm64, contains('NVIDIA&nbsp;'));
        // Linux arm64's Qualcomm build is its NPU column, not NVIDIA's.
        expect(
          RegExp('NVIDIA&nbsp;').allMatches(linuxArm64).length,
          2,
          reason: 'Linux x64 and Windows x64 only',
        );
        expect(block, contains('nvidia_npu: true'));
      });

      test('the registry page shows the note', () {
        final problems = <Problem>[];
        final page = registryPage(inputs(problems), [llm()]);
        expect(page, contains('NVIDIA, on-device compile'));
      });

      test('a withheld generic build says so on the NVIDIA NPU cells too', () {
        final problems = <Problem>[];
        final all = cells(inputs(problems), [llm()]);
        for (final host in ['linux_x64', 'windows_x64']) {
          expect(
            all['tiny/old']![host]!['npu']?.status,
            'withheld',
            reason: host,
          );
        }
        expect(all['tiny/old']!['macos_arm64']!.containsKey('npu'), isFalse);
        expect(all['tiny/old']!['linux_arm64']!.containsKey('npu'), isFalse);
      });

      test('a broken claim on the NVIDIA cell stays broken, without the '
          'NVIDIA note', () {
        final problems = <Problem>[];
        final all = cells(
          inputs(
            problems,
            claims: '''
- what: Tiny answers nothing on TensorRT-RTX
  variants: [tiny/generic]
  hosts: [linux_x64]
  backends: [npu]
  status: broken
  source: "PR #1"
  issue: https://x/9
''',
          ),
          [llm()],
        );
        final cell = all['tiny/generic']!['linux_x64']!['npu']!;
        expect(cell.status, 'broken');
        expect(cell.note, 'Tiny answers nothing on TensorRT-RTX');
      });

      test('a log line names its NPU vendor; only on the NPU, only a known '
          'one, only a string', () {
        final errors = <String>[];
        final lines = parseEvidenceLog(
          'FEA_EVIDENCE v2 {"variant":"tiny/generic","host":"linux_x64",'
          '"backend":"npu","check":"text","npu_vendor":"nvidia"}\n'
          'FEA_EVIDENCE v2 {"variant":"tiny/generic","host":"linux_x64",'
          '"backend":"gpu","check":"text","npu_vendor":"nvidia"}\n'
          'FEA_EVIDENCE v2 {"variant":"tiny/generic","host":"linux_x64",'
          '"backend":"npu","check":"text","npu_vendor":"acme"}\n'
          'FEA_EVIDENCE v2 {"variant":"tiny/generic","host":"linux_x64",'
          '"backend":"npu","check":"text","npu_vendor":1}\n'
          'FEA_EVIDENCE v2 {"variant":"tiny/generic","host":"linux_x64",'
          '"backend":"gpu","check":"text"}\n',
          (line, m) => errors.add('$line: $m'),
        );
        expect(lines.map((l) => l.npuVendor), ['nvidia', null]);
        expect(errors, [
          startsWith('2: npu_vendor only on an npu line'),
          startsWith('3: npu_vendor "acme" is not one of'),
          startsWith('4: npu_vendor must be a string'),
        ]);
      });

      test('a run records the vendor per variant, refuses two for one', () {
        EvidenceLine line(String? vendor) => (
          variant: 'tiny/generic',
          host: 'linux_x64',
          backend: 'npu',
          check: 'text',
          simulator: false,
          pinnedBy: null,
          npuVendor: vendor,
          process: null,
        );
        final errors = <String>[];
        EvidenceRun? run(List<EvidenceLine> lines) => runFromLines(
          lines,
          file: 'f.json',
          date: '2026-12-07',
          device: 'd',
          commit: 'c' * 40,
          packages: const {},
          native: 'n',
          logSha256: 'd' * 64,
          logUrl: null,
          error: errors.add,
        );
        final one = run([line('nvidia')])!;
        expect(one.npuVendors, {'tiny/generic': 'nvidia'});
        expect(one.toJson()['npu_vendors'], {'tiny/generic': 'nvidia'});
        expect(run([line('nvidia'), line('intel')]), isNull);
        expect(errors.last, contains('two NPU vendors'));
        // A file without the field reads as before: no vendor named.
        final old = EvidenceRun.fromJson('f.json', _run(), (m) => fail(m))!;
        expect(old.npuVendors, isEmpty);
        expect(old.toJson().containsKey('npu_vendors'), isFalse);
      });

      test('an evidence file\'s npu_vendors: known vendors of variants with '
          'an NPU cell', () {
        List<String> problems(Object? vendors) {
          final found = <String>[];
          EvidenceRun.fromJson('f.json', {
            ..._run(
              host: 'linux_x64',
              cells: const {
                'tiny/generic': {
                  'npu': ['text'],
                },
              },
            ),
            'npu_vendors': vendors,
          }, found.add);
          return found;
        }

        expect(problems({'tiny/generic': 'nvidia'}), isEmpty);
        expect(
          problems({'tiny/generic': 'acme'}),
          contains(contains('npu_vendors.tiny/generic')),
        );
        expect(
          problems({'tiny/other': 'nvidia'}),
          contains(contains('no npu cell')),
        );
        expect(problems(3), contains(contains('npu_vendors: a map')));
      });

      test('a generic build\'s NPU run must name a vendor that compiles on the '
          'device there; it then reads NVIDIA, on-device compile', () {
        Map<String, Object?> nvidiaRun({Object? vendors}) => {
          ..._run(
            host: 'linux_x64',
            native: 'e' * 64,
            litertlmDart: '0.1.0',
            cells: const {
              'tiny/generic': {
                'npu': ['text'],
              },
            },
          ),
          'npu_vendors': ?vendors,
        };
        List<String> problemsOf(Map<String, Object?> run) {
          final problems = <Problem>[];
          final i = inputs(problems, evidence: [run]);
          checkEvidence(i, [llm()], problems);
          return [for (final p in problems) p.message];
        }

        expect(
          problemsOf(nvidiaRun(vendors: {'tiny/generic': 'nvidia'})),
          isEmpty,
        );
        expect(
          problemsOf(nvidiaRun()),
          contains(contains('names no npu_vendor')),
        );
        // An NPU build's run that names another vendor than its target.
        expect(
          problemsOf({
            ..._run(
              host: 'linux_arm64',
              native: 'f' * 64,
              litertlmDart: '0.1.0',
              cells: const {
                'tiny/npu-sm8750': {
                  'npu': ['text'],
                },
              },
            ),
            'npu_vendors': {'tiny/npu-sm8750': 'nvidia'},
          }),
          contains(contains('is built for qualcomm, the run names nvidia')),
        );
        expect(
          problemsOf(nvidiaRun(vendors: {'tiny/generic': 'intel'})),
          contains(contains('does not compile a generic build')),
        );
        final problems = <Problem>[];
        final all = cells(
          inputs(
            problems,
            evidence: [
              nvidiaRun(vendors: {'tiny/generic': 'nvidia'}),
            ],
          ),
          [llm()],
        );
        final cell = all['tiny/generic']!['linux_x64']!['npu']!;
        expect(cell.status, 'verified');
        expect(cell.note, startsWith('NVIDIA, on-device compile; '));
      });
    },
  );

  group('release', () {
    List<CriticalCell> critical(String yaml, List<Problem> problems) {
      final dir = Directory.systemTemp.createTempSync('release_test');
      addTearDown(() => dir.deleteSync(recursive: true));
      File(p.join(dir.path, 'release_critical.yaml')).writeAsStringSync(yaml);
      return readCritical(dir, problems);
    }

    const yaml = '''
flutter_edge_ai_litertlm:
  - what: the default
    variants: [tiny/generic]
    hosts: [macos_arm64, android_arm64]
    backends: [gpu]
''';

    test('groups expand to cells; a malformed group is named', () {
      final problems = <Problem>[];
      final cells = critical(
        '$yaml  - what: no hosts\n    variants: [tiny/generic]\n',
        problems,
      );
      expect(
        [for (final c in cells) '${c.variant} ${c.host} ${c.backend}'],
        ['tiny/generic macos_arm64 gpu', 'tiny/generic android_arm64 gpu'],
      );
      expect(
        [for (final x in problems) x.message],
        ['needs what, variants, hosts, backends'],
      );
    });

    test('check: another package, a withheld variant, a cell not run', () {
      final problems = <Problem>[];
      final cells = critical('''
flutter_edge_ai_speech:
  - what: wrong package
    variants: [tiny/generic]
    hosts: [macos_arm64]
    backends: [gpu]
flutter_edge_ai_litertlm:
  - what: withheld
    variants: [tiny/old]
    hosts: [macos_arm64]
    backends: [gpu]
  - what: not run
    variants: [tiny/generic]
    hosts: [macos_arm64]
    backends: [npu]
''', problems);
      checkCritical(_inputs('[]', problems), [_llm()], cells, problems);
      expect(
        [for (final x in problems) x.message],
        [
          '"tiny/generic" belongs to flutter_edge_ai_litertlm',
          '"tiny/old" is withheld from the catalog',
          'the package does not run it on macos_arm64 npu',
        ],
      );
    });

    test('a release waits for every critical cell to be verified', () {
      final problems = <Problem>[];
      final cells = critical(yaml, problems);
      String missing(List<Map<String, Object?>> evidence) => [
        for (final (c, status) in unverified(
          _inputs('[]', problems, evidence: evidence),
          [_llm()],
          cells,
          {'flutter_edge_ai_litertlm'},
        ))
          '${c.host} $status',
      ].join(', ');
      expect(missing([]), 'macos_arm64 untested, android_arm64 untested');
      expect(missing([_run()]), 'android_arm64 untested');
      expect(
        missing([_run(native: 'e' * 64)]),
        'macos_arm64 stale, android_arm64 untested',
      );
      // Another archive of the pinned compatibility line holds.
      expect(
        missing([_run(native: 'e' * 64, litertlmDart: '0.1.0')]),
        'android_arm64 untested',
      );
      expect(problems, isEmpty);
    });

    test('release-check litertlm_dart waits for the critical cells of the '
        'packages it names, judged by compatibility line', () {
      final problems = <Problem>[];
      // The fixture's one variant, listed as the adapter's, speech's and a
      // package that does not run litertlm_dart: status is per cell.
      final cells = [
        for (final package in [
          'flutter_edge_ai_litertlm',
          'flutter_edge_ai_speech',
          'flutter_edge_ai_onnx',
        ])
          (
            package: package,
            what: 'the default',
            variant: 'tiny/generic',
            host: 'macos_arm64',
            backend: 'gpu',
          ),
      ];
      String missing(List<Map<String, Object?>> evidence) => [
        for (final (c, status) in unverified(
          _inputs(
            '[]',
            problems,
            evidence: evidence,
            pin: _pinYaml(litertlmDart: '0.1.2'),
          ),
          [_llm()],
          cells,
          {'flutter_edge_ai_litertlm', 'flutter_edge_ai_speech'},
        ))
          '${c.package} $status',
      ].join(', ');
      expect(
        missing([]),
        'flutter_edge_ai_litertlm untested, flutter_edge_ai_speech untested',
      );
      // A run on an earlier release of the same compatibility line, or on
      // the released one, stands for the litertlm_dart released; a later
      // release or another line does not.
      expect(missing([_run(native: 'e' * 64, litertlmDart: '0.1.0+3')]), '');
      expect(missing([_run(native: 'e' * 64, litertlmDart: '0.1.2')]), '');
      expect(
        missing([_run(native: 'e' * 64, litertlmDart: '0.1.3')]),
        'flutter_edge_ai_litertlm stale, flutter_edge_ai_speech stale',
      );
      expect(
        missing([_run(native: 'e' * 64, litertlmDart: '0.2.0')]),
        'flutter_edge_ai_litertlm stale, flutter_edge_ai_speech stale',
      );
      expect(problems, isEmpty);
    });

    test('a verified cell whose checks passed only on another engine of the '
        'line is listed ON OTHER ENGINE, critical or not', () {
      final problems = <Problem>[];
      final shipped = _pinYaml(litertlmDart: '0.1.2');
      List<String> other(List<Map<String, Object?>> evidence) => [
        for (final o in onOtherEngine(
          _inputs('[]', problems, evidence: evidence, pin: shipped),
          [_llm()],
          {'flutter_edge_ai_litertlm'},
        ))
          otherEngineLine(o).replaceAll(RegExp(r'evidence/run\d+\.json'), 'F'),
      ];
      // The pin ships litertlm_dart 0.1.2: a run on it, on any archive,
      // stands; a run that recorded none stands on its archive.
      expect(other([_run(litertlmDart: '0.1.2')]), isEmpty);
      expect(other([_run(litertlmDart: '0.1.2', native: 'e' * 64)]), isEmpty);
      expect(other([_run()]), isEmpty);
      // Only 0.1.1 (another engine of the line) ran: listed, still verified.
      expect(other([_run(litertlmDart: '0.1.1', native: 'e' * 64)]), [
        'ON OTHER ENGINE tiny/generic on macos_arm64 gpu '
            '(flutter_edge_ai_litertlm): text passed on F (litertlm_dart 0.1.1)',
      ]);
      // The shipped engine passed the same check too: nothing to list.
      expect(
        other([
          _run(litertlmDart: '0.1.1', native: 'e' * 64),
          _run(litertlmDart: '0.1.2'),
        ]),
        isEmpty,
      );
      // Another line, or a later release, is stale, not verified: not listed.
      expect(other([_run(litertlmDart: '0.2.0', native: 'e' * 64)]), isEmpty);
      expect(other([_run(litertlmDart: '0.1.3', native: 'e' * 64)]), isEmpty);
      // Another package is not judged.
      expect(
        onOtherEngine(
          _inputs(
            '[]',
            problems,
            evidence: [_run(litertlmDart: '0.1.1', native: 'e' * 64)],
            pin: shipped,
          ),
          [_llm()],
          {'flutter_edge_ai_speech'},
        ),
        isEmpty,
      );
      expect(problems, isEmpty);
    });

    test('a verified cell is listed with the checks no run of the shipped '
        'archive passed, and the runs that did', () {
      final problems = <Problem>[];
      // The adapter's macOS gpu cell, the same cell on cpu, and the gpu cell
      // listed as speech's: only the named packages are judged.
      final cells = [
        for (final (package, backend) in [
          ('flutter_edge_ai_litertlm', 'gpu'),
          ('flutter_edge_ai_litertlm', 'cpu'),
          ('flutter_edge_ai_speech', 'gpu'),
        ])
          (
            package: package,
            what: 'the default',
            variant: 'tiny/generic',
            host: 'macos_arm64',
            backend: backend,
          ),
      ];
      Map<String, Object?> run({
        String? native,
        String version = '1.16.1',
        Map<String, Object?> checks = const {
          'gpu': ['text'],
        },
      }) => _run(
        native: native,
        version: version,
        litertlmDart: '0.1.0',
        cells: {'tiny/generic': checks},
      );
      List<String> other(
        List<Map<String, Object?>> evidence, {
        String claims = '[]',
      }) => [
        for (final o in onOtherBytes(
          _inputs(claims, problems, evidence: evidence),
          [_llm()],
          cells,
          {'flutter_edge_ai_litertlm'},
        ))
          '${o.cell.backend} ${o.checks.join('+')}: '
              '${o.runs.map((r) => r.native.substring(0, 1)).join(' ')}',
      ];
      // The shipped archive (the pin's macOS one) ran: nothing to list.
      expect(other([run()]), isEmpty);
      // Only another archive of the line ran: listed with its run.
      expect(other([run(native: 'e' * 64)]), ['gpu text: e']);
      final inputs = _inputs('[]', problems, evidence: [run(native: 'e' * 64)]);
      final listed = onOtherBytes(
        inputs,
        [_llm()],
        cells,
        {'flutter_edge_ai_litertlm'},
      ).single;
      expect(
        otherBytesLine(inputs, listed),
        'ON OTHER BYTES tiny/generic on macos_arm64 gpu '
        '(flutter_edge_ai_litertlm): text not run on the archive of '
        'native-v0.1.0; passed on evidence/${listed.runs.single.file} '
        '(litertlm_dart 0.1.0)',
      );
      // Both archives passed the same check: the shipped one stands.
      expect(other([run(), run(native: 'e' * 64)]), isEmpty);
      // The shipped archive passed one check, another archive a second one.
      expect(
        other([
          run(
            checks: {
              'gpu': ['text'],
            },
          ),
          run(
            native: 'e' * 64,
            checks: {
              'gpu': ['text', 'vision'],
            },
          ),
        ]),
        ['gpu vision: e'],
      );
      // Another backend's run on the shipped archive does not stand for it.
      expect(
        other([
          run(
            checks: {
              'cpu': ['text'],
            },
          ),
          run(native: 'e' * 64),
        ]),
        ['gpu text: e'],
      );
      // Not verified (another line): unverified's business, not listed here.
      expect(other([_run(native: 'e' * 64, litertlmDart: '0.2.0')]), isEmpty);
      // Another adapter minor on the same line verifies, so its other bytes
      // are listed.
      expect(other([run(native: 'e' * 64, version: '1.15.0')]), [
        'gpu text: e',
      ]);
      // A broken claim overrides the runs: the cell is not verified.
      expect(
        other(
          [run(native: 'e' * 64)],
          claims: '''
- what: Tiny breaks on the GPU
  variants: [tiny/generic]
  hosts: [macos_arm64]
  backends: [gpu]
  status: broken
  source: "PR #1"
  issue: https://x/3
''',
        ),
        isEmpty,
      );
      expect(problems, isEmpty);
      expect(
        () => onOtherBytes(_inputs('[]', problems), [_llm()], cells, {}),
        throwsArgumentError,
      );
      expect(
        () => unverified(_inputs('[]', problems), [_llm()], cells, {}),
        throwsArgumentError,
      );
    });

    test('a critical package that runs litertlm_dart but is not judged by '
        'release-check litertlm_dart is named', () {
      final root = Directory.systemTemp.createTempSync('consumers');
      addTearDown(() => root.deleteSync(recursive: true));
      void pubspec(String package, {bool runtime = false}) =>
          File(p.join(root.path, 'packages', package, 'pubspec.yaml'))
            ..createSync(recursive: true)
            ..writeAsStringSync(
              'name: $package\nversion: 1.0.0\n'
              '${runtime ? 'dependencies:\n  litertlm_dart: ^0.1.0\n' : ''}',
            );
      pubspec('flutter_edge_ai_litertlm', runtime: true);
      pubspec('flutter_edge_ai_speech', runtime: true);
      pubspec('flutter_edge_ai_onnx');
      CriticalCell cell(String package) => (
        package: package,
        what: 'x',
        variant: 'tiny/generic',
        host: 'macos_arm64',
        backend: 'gpu',
      );
      final critical = [
        cell('flutter_edge_ai_litertlm'),
        cell('flutter_edge_ai_speech'),
        cell('flutter_edge_ai_onnx'),
      ];
      expect(
        unjudgedRuntimeUsers(root.path, critical, {
          'flutter_edge_ai_litertlm',
          'flutter_edge_ai_speech',
        }),
        isEmpty,
      );
      expect(
        unjudgedRuntimeUsers(root.path, critical, {'flutter_edge_ai_litertlm'}),
        [startsWith('flutter_edge_ai_speech has critical cells and depends')],
      );
      // No pubspec: it cannot be told apart, so it is named.
      expect(
        unjudgedRuntimeUsers(
          root.path,
          [...critical, cell('flutter_edge_ai_moved')],
          {'flutter_edge_ai_litertlm', 'flutter_edge_ai_speech'},
        ),
        [contains('no packages/flutter_edge_ai_moved/pubspec.yaml')],
      );
    });

    test('the frozen fields of what the catalog offers', () {
      final snapshot = freezeSnapshot(
        [_llm()],
        'flutter_edge_ai_litertlm',
        '1.16.1',
      );
      final variants = snapshot['variants']! as Map<String, Object?>;
      expect(variants.keys, isNot(contains('tiny/old')));
      expect(variants.keys, contains('tiny/generic'));
      expect(
        variants['tiny/generic'],
        frozenValues(
          (_llm().data['variants']! as List).first as Map<String, Object?>,
        ),
      );
      expect(
        freezeSnapshot(
          [_llm()],
          'flutter_edge_ai_speech',
          '0.5.10',
        )['variants'],
        isEmpty,
      );
    });
  });

  test('the repo claims pass', () {
    final registry = Directory(p.join('..', '..', 'model_registry'));
    final result = checkRegistry(registry);
    final problems = <Problem>[];
    checkClaims(SiteInputs.read(registry, problems), result.entries, problems);
    expect([for (final problem in problems) '$problem'], isEmpty);
  });
}
