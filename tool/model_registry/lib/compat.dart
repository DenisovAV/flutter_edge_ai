// What `release-check litertlm_dart` asks before a litertlm_dart is
// published alone: does every published package that depends on it
// (flutter_edge_ai_litertlm, flutter_edge_ai_speech) and whose constraint
// allows it still resolve, analyze and pass its tests against it? From
// adapter 1.23.1 (`^0.20.1+1`) a published adapter takes every later 0.20.x,
// speech takes every 0.20.1+N, and both read litertlm_dart's libraries, so a
// release that breaks one breaks every app on it (only a retraction within 7
// days undoes a publish). The archives ship no tests: they come from the
// commit that first set that version on main (its publish commit), whose
// lib/ must be byte for byte what pub.dev serves.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';

import 'pub_dev.dart';

/// Runs [executable] with [arguments] in [workingDirectory]. Tests pass a
/// fake; the default is [runWithTimeout].
typedef CompatRunner =
    Future<ProcessResult> Function(
      String executable,
      List<String> arguments,
      String workingDirectory,
    );

/// [Process.start] with a deadline: past [timeout] the process is killed and
/// the result is exit code 124 with what it printed so far, never a hang.
Future<ProcessResult> runWithTimeout(
  String executable,
  List<String> arguments,
  String workingDirectory, {
  Duration timeout = const Duration(minutes: 30),
}) async {
  final process = await Process.start(
    executable,
    arguments,
    workingDirectory: workingDirectory,
  );
  final out = StringBuffer();
  final err = StringBuffer();
  final reading = [
    process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .forEach(out.write),
    process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .forEach(err.write),
  ];
  int code;
  try {
    code = await process.exitCode.timeout(timeout);
  } on TimeoutException {
    // The runner, not only the wrapper: flutter test's workers and Chrome
    // outlive a killed `flutter` and keep their memory.
    await killProcessTree(process.pid);
    await process.exitCode.timeout(
      const Duration(seconds: 30),
      onTimeout: () => -1,
    );
    code = 124;
    err.write(
      '\ntimed out after $timeout: $executable and its children killed',
    );
  }
  await Future.wait(
    reading,
  ).timeout(const Duration(seconds: 10), onTimeout: () => const []);
  return ProcessResult(process.pid, code, '$out', '$err');
}

/// Terminates [pid] and every process below it: SIGTERM to the children
/// first (deepest first), then [pid]; SIGKILL to whatever is still there
/// after [grace]. On Windows `taskkill /T /F`.
Future<void> killProcessTree(
  int pid, {
  Duration grace = const Duration(seconds: 10),
}) async {
  if (Platform.isWindows) {
    await Process.run('taskkill', ['/T', '/F', '/PID', '$pid']);
    return;
  }
  // pgrep missing or refused: the tree cannot be listed, so at least [pid]
  // goes, and the caller hears why.
  Future<List<int>> descendants(int of) async {
    final ProcessResult r;
    try {
      r = await Process.run('pgrep', ['-P', '$of']);
    } on ProcessException catch (e) {
      stderr.writeln('pgrep could not run (${e.message}): only $pid killed');
      return const [];
    }
    final children = [
      for (final line in '${r.stdout}'.split('\n'))
        if (int.tryParse(line.trim()) case final c?) c,
    ];
    return [
      for (final c in children) ...[...await descendants(c), c],
    ];
  }

  Future<List<int>> alive(Iterable<int> pids) async => [
    for (final pid in pids)
      if ((await Process.run('kill', ['-0', '$pid'])).exitCode == 0) pid,
  ];

  Future<bool> gone(List<int> tree, Duration within) async {
    final deadline = DateTime.now().add(within);
    while (true) {
      if ((await alive(tree)).isEmpty) return true;
      if (!DateTime.now().isBefore(deadline)) return false;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  final tree = [...await descendants(pid), pid];
  for (final each in tree) {
    Process.killPid(each, ProcessSignal.sigterm);
  }
  if (await gone(tree, grace)) return;
  // Listed again: children started after the first listing (a test runner's
  // workers, a browser's renderers) get the SIGKILL too; only those alive.
  final again = {
    ...tree,
    for (final each in await alive(tree)) ...await descendants(each),
  };
  for (final each in await alive(again)) {
    Process.killPid(each, ProcessSignal.sigkill);
  }
  await gone([...again], const Duration(seconds: 5));
}

/// A published package that depends on litertlm_dart, and the packages of
/// this repository its tests need beside it at its publish commit (taken
/// from that commit and put in as path overrides).
typedef RuntimeConsumer = ({String package, List<String> siblings});

/// The published packages a litertlm_dart release reaches.
const runtimeConsumers = <RuntimeConsumer>[
  (package: adapterPackage, siblings: ['flutter_edge_ai']),
  (
    package: 'flutter_edge_ai_speech',
    siblings: ['flutter_edge_ai', adapterPackage],
  ),
];

/// The versions in pub.dev's package JSON [packageJson] (not retracted)
/// whose litertlm_dart constraint allows [runtime].
List<String> versionsAllowing(
  Map<String, Object?> packageJson,
  Version runtime,
) => [
  for (final v in (packageJson['versions'] as List?) ?? const [])
    if (v is Map && v['retracted'] != true)
      if (dependencyConstraint(
            ((v['pubspec'] as Map?)?['dependencies'] as Map?)?[runtimePackage],
          )
          case final c? when c.allows(runtime))
        v['version']! as String,
];

/// The result of [publishedConsumerCompat]: the `package version` pairs
/// checked and what failed (empty when every one passed).
typedef CompatResult = ({List<String> checked, List<String> problems});

/// Resolves, analyzes and tests every version on pub.dev of each of
/// [consumers] whose constraint allows the workspace's committed
/// litertlm_dart ([runtimeVersion]), against it, in a directory under
/// [scratch] deleted afterwards. [expected] names versions (package →
/// version) that must be among them when pub.dev lists them, so data that
/// hides one (a changed JSON shape) is a problem, not an empty pass. A step
/// that cannot run (network, git, a missing publish commit) is a problem,
/// never a pass.
Future<CompatResult> publishedConsumerCompat({
  required String repoRoot,
  required String runtimeVersion,
  required Directory scratch,
  List<RuntimeConsumer> consumers = runtimeConsumers,
  Map<String, String> expected = const {},
  Uri? base,
  CompatRunner run = runWithTimeout,
  String flutter = 'flutter',
  String dart = 'dart',
  String git = 'git',
  Duration timeout = const Duration(minutes: 2),
}) async {
  final problems = <String>[];
  final checked = <String>[];
  final runtime = Version.parse(runtimeVersion);
  final todo = <(RuntimeConsumer, String)>[];
  for (final consumer in consumers) {
    final Map<String, Object?> json;
    try {
      json = await _getJson(
        (base ?? Uri.parse('https://pub.dev')).resolve(
          '/api/packages/${consumer.package}',
        ),
        timeout,
      );
    } on Object catch (e) {
      problems.add('pub.dev could not be read for ${consumer.package}: $e');
      continue;
    }
    if (json['versions'] is! List) {
      problems.add(
        'pub.dev\'s data for ${consumer.package} has no versions list: '
        'nothing of it could be checked',
      );
      continue;
    }
    final allowing = versionsAllowing(json, runtime);
    final listed = {
      for (final v in (json['versions'] as List?) ?? const [])
        if (v is Map) v['version'],
    };
    if (expected[consumer.package] case final want?
        when listed.contains(want) && !allowing.contains(want)) {
      problems.add(
        '${consumer.package} $want is on pub.dev and its workspace '
        'constraint allows $runtimePackage $runtimeVersion, but pub.dev\'s '
        'data does not: nothing of it was checked',
      );
    }
    for (final version in allowing) {
      todo.add((consumer, version));
    }
  }
  if (todo.isEmpty) return (checked: checked, problems: problems);

  final work = scratch.createTempSync('runtime_compat_');
  try {
    Future<bool> step(String what, String exe, List<String> args, String cwd) =>
        _step(run, problems, what, exe, args, cwd);

    // The committed litertlm_dart, outside the workspace: a path dependency
    // on a member with `resolution: workspace` does not resolve.
    final runtimeTar = p.join(work.path, 'runtime.tar');
    final runtimeDir = p.join(work.path, 'runtime');
    Directory(runtimeDir).createSync();
    if (!await step('git archive of $runtimePackage', git, [
          'archive',
          '--format=tar',
          '-o',
          runtimeTar,
          'HEAD',
          'packages/$runtimePackage',
        ], repoRoot) ||
        !await step('unpacking $runtimePackage', 'tar', [
          '-xf',
          runtimeTar,
          '-C',
          runtimeDir,
        ], work.path)) {
      return (checked: checked, problems: problems);
    }
    final runtimePackageDir = p.join(runtimeDir, 'packages', runtimePackage);
    _dropWorkspaceResolution(File(p.join(runtimePackageDir, 'pubspec.yaml')));

    String override(String package, String path) =>
        '  $package:\n    path: ${jsonEncode(path)}\n';

    for (final (consumer, version) in todo) {
      final package = consumer.package;
      final label = '$package $version against $runtimePackage $runtimeVersion';
      final before = problems.length;
      final unpackTo = p.join(work.path, 'pub-$package');
      Directory(unpackTo).createSync(recursive: true);
      if (!await step('$label: dart pub unpack', dart, [
        'pub',
        'unpack',
        '$package@$version',
        '--no-resolve',
        '--output=$unpackTo',
      ], work.path)) {
        continue;
      }
      // `--no-example` throughout: an example/ resolves its own siblings by
      // path. 1. The published lib, its other dependencies from pub.dev, against
      // the workspace litertlm_dart: what an app on it compiles.
      final published = p.join(unpackTo, '$package-$version');
      _dropWorkspaceResolution(File(p.join(published, 'pubspec.yaml')));
      File(p.join(published, 'pubspec_overrides.yaml')).writeAsStringSync(
        'dependency_overrides:\n'
        '${override(runtimePackage, runtimePackageDir)}',
      );
      if (!await step('$label: flutter pub get', flutter, [
            'pub',
            'get',
            '--no-example',
          ], published) ||
          !await step('$label: flutter analyze lib', flutter, [
            'analyze',
            '--no-fatal-infos',
            'lib',
          ], published)) {
        continue;
      }
      // 2. Its tests, where they were written: its publish commit's package
      // (whose lib/ must be pub.dev's), its siblings and model_registry
      // (the tests read them by relative path, and may use core not yet on
      // pub.dev), with the workspace litertlm_dart beside them.
      final commit = await publishCommit(run, git, repoRoot, package, version);
      if (commit == null) {
        problems.add(
          '$label: no commit on main sets version $version in '
          'packages/$package/pubspec.yaml, so its tests cannot be run',
        );
        continue;
      }
      final atCommit = p.join(work.path, 'at-$package-$version');
      Directory(atCommit).createSync();
      if (!await step('$label: git archive at $commit', git, [
            'archive',
            '--format=tar',
            '-o',
            '$atCommit.tar',
            commit,
            'packages/$package',
            for (final s in consumer.siblings) 'packages/$s',
            'model_registry',
          ], repoRoot) ||
          !await step('$label: unpacking $commit', 'tar', [
            '-xf',
            '$atCommit.tar',
            '-C',
            atCommit,
          ], work.path) ||
          !await step(
            '$label: the workspace $runtimePackage beside it',
            'tar',
            ['-xf', runtimeTar, '-C', atCommit],
            work.path,
          )) {
        continue;
      }
      final packages = p.join(atCommit, 'packages');
      final tested = p.join(packages, package);
      final differs = libDifference(
        p.join(published, 'lib'),
        p.join(tested, 'lib'),
      );
      if (differs != null) {
        problems.add(
          '$label: lib/ at $commit is not what pub.dev serves ($differs), so '
          'its tests there would not test the published code',
        );
        continue;
      }
      if (!Directory(p.join(tested, 'test')).existsSync()) {
        problems.add('$label: no test/ at $commit');
        continue;
      }
      for (final s in [package, ...consumer.siblings, runtimePackage]) {
        _dropWorkspaceResolution(File(p.join(packages, s, 'pubspec.yaml')));
      }
      File(p.join(tested, 'pubspec_overrides.yaml')).writeAsStringSync(
        'dependency_overrides:\n'
        '${override(runtimePackage, p.join(packages, runtimePackage))}'
        '${[for (final s in consumer.siblings) override(s, p.join(packages, s))].join()}',
      );
      if (!await step('$label: flutter pub get at $commit', flutter, [
            'pub',
            'get',
            '--no-example',
          ], tested) ||
          !await step('$label: flutter test', flutter, ['test'], tested)) {
        continue;
      }
      // Its browser suites, under dart2js and dart2wasm, as
      // tool/test_all.sh runs them: `flutter test` alone skips them.
      final browser = browserTestFiles(Directory(p.join(tested, 'test')));
      if (browser.isNotEmpty) {
        final files = [for (final f in browser) p.relative(f, from: tested)];
        if (!await step('$label: flutter test --platform chrome', flutter, [
              'test',
              '--platform',
              'chrome',
              ...files,
            ], tested) ||
            !await step(
              '$label: flutter test --platform chrome --wasm',
              flutter,
              ['test', '--platform', 'chrome', '--wasm', ...files],
              tested,
            )) {
          continue;
        }
      }
      if (problems.length == before) checked.add('$package $version');
    }
    return (checked: checked, problems: problems);
  } finally {
    try {
      work.deleteSync(recursive: true);
    } on FileSystemException catch (e) {
      // A process that outlived its step can still be writing there.
      stderr.writeln('could not delete ${work.path}: ${e.message}');
    }
  }
}

/// The test files under [test] marked `@TestOn('browser')` or
/// `@TestOn('chrome')`, as tool/test_all.sh finds them.
List<String> browserTestFiles(Directory test) => [
  for (final f in test.listSync(recursive: true).whereType<File>())
    if (f.path.endsWith('_test.dart') &&
        RegExp(r"@TestOn\('(browser|chrome)'\)").hasMatch(f.readAsStringSync()))
      f.path,
]..sort();

/// Null when the two lib/ trees hold the same files with the same bytes,
/// else the first difference found.
String? libDifference(String a, String b) {
  Map<String, File> files(String root) => {
    if (Directory(root).existsSync())
      for (final f in Directory(
        root,
      ).listSync(recursive: true).whereType<File>())
        p.relative(f.path, from: root): f,
  };
  final left = files(a);
  final right = files(b);
  if (left.isEmpty && right.isEmpty) return 'no lib/ on either side';
  for (final name in {...left.keys, ...right.keys}.toList()..sort()) {
    final x = left[name];
    final y = right[name];
    if (x == null || y == null) return '$name only on one side';
    final bx = x.readAsBytesSync();
    final by = y.readAsBytesSync();
    if (bx.length != by.length) return '$name differs';
    for (var i = 0; i < bx.length; i++) {
      if (bx[i] != by[i]) return '$name differs';
    }
  }
  return null;
}

/// The oldest commit on HEAD's first-parent history whose
/// packages/[package]/pubspec.yaml says `version: [version]`: the commit it
/// was published from (the caller checks its lib/ against pub.dev's). Null
/// when none does or git cannot answer.
Future<String?> publishCommit(
  CompatRunner run,
  String git,
  String repoRoot,
  String package,
  String version,
) async {
  final pubspec = 'packages/$package/pubspec.yaml';
  final ProcessResult log;
  try {
    log = await run(git, [
      'log',
      '--first-parent',
      '--reverse',
      '--format=%H',
      '-G',
      '^version: ${RegExp.escape(version)}\$',
      'HEAD',
      '--',
      pubspec,
    ], repoRoot);
  } on ProcessException {
    return null;
  }
  if (log.exitCode != 0) return null;
  for (final commit in '${log.stdout}'.split('\n')) {
    final c = commit.trim();
    if (c.isEmpty) continue;
    final show = await run(git, ['show', '$c:$pubspec'], repoRoot);
    if (show.exitCode == 0 &&
        RegExp(
          '^version: ${RegExp.escape(version)}\$',
          multiLine: true,
        ).hasMatch('${show.stdout}')) {
      return c;
    }
  }
  return null;
}

Future<bool> _step(
  CompatRunner run,
  List<String> problems,
  String what,
  String executable,
  List<String> arguments,
  String workingDirectory,
) async {
  final ProcessResult result;
  try {
    result = await run(executable, arguments, workingDirectory);
  } on Object catch (e) {
    problems.add('$what could not run: $e');
    return false;
  }
  if (result.exitCode == 0) return true;
  final output = '${result.stdout}\n${result.stderr}'.trim().split('\n');
  final tail = output.skip(output.length > 20 ? output.length - 20 : 0);
  problems.add(
    '$what failed (exit ${result.exitCode}):\n  ${tail.join('\n  ')}',
  );
  return false;
}

/// Drops `resolution: workspace` (with or without a comment after it).
void _dropWorkspaceResolution(File pubspec) {
  if (!pubspec.existsSync()) return;
  final resolution = RegExp(r'^resolution:\s*workspace\b');
  pubspec.writeAsStringSync(
    '${pubspec.readAsLinesSync().where((l) => !resolution.hasMatch(l.trim())).join('\n')}\n',
  );
}

Future<Map<String, Object?>> _getJson(Uri uri, Duration timeout) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
  try {
    final req = await client.getUrl(uri).timeout(timeout);
    final res = await req.close().timeout(timeout);
    final body = await res.transform(utf8.decoder).join().timeout(timeout);
    if (res.statusCode != 200) {
      throw HttpException('${res.statusCode} for $uri');
    }
    return jsonDecode(body) as Map<String, Object?>;
  } finally {
    client.close(force: true);
  }
}
