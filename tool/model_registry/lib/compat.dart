// What `release-check litertlm_dart` asks before a litertlm_dart is
// published alone: does every flutter_edge_ai_litertlm on pub.dev whose
// constraint allows it still resolve, analyze and pass its tests against it?
// From adapter 1.23.1 (`^0.20.1+1`) a published adapter takes every later
// 0.20.x, and it reads litertlm_dart's internal libraries, so a release that
// breaks it breaks every app on it (only a retraction within 7 days undoes a
// publish). The adapter's archive ships no tests: they come from the commit
// that first set that version on main, its publish commit.

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';

import 'pub_dev.dart';

/// Runs [executable] with [arguments] in [workingDirectory]. Tests pass a
/// fake; the default is [Process.run].
typedef CompatRunner =
    Future<ProcessResult> Function(
      String executable,
      List<String> arguments,
      String workingDirectory,
    );

Future<ProcessResult> _processRun(
  String executable,
  List<String> arguments,
  String workingDirectory,
) => Process.run(executable, arguments, workingDirectory: workingDirectory);

/// The published adapter versions (not retracted) whose litertlm_dart
/// constraint allows [runtime], from pub.dev's package JSON [packageJson].
List<String> adaptersAllowing(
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

/// The result of [publishedAdapterCompat]: the adapter versions checked and
/// what failed (empty when every one passed).
typedef CompatResult = ({List<String> checked, List<String> problems});

/// Resolves, analyzes and tests every adapter on pub.dev that allows the
/// workspace's committed litertlm_dart ([runtimeVersion]) against it, in a
/// fresh directory under [scratch] that is deleted afterwards. A step that
/// cannot run (network, git, a missing publish commit) is a problem, never a
/// pass.
Future<CompatResult> publishedAdapterCompat({
  required String repoRoot,
  required String runtimeVersion,
  required Directory scratch,
  Uri? base,
  CompatRunner run = _processRun,
  String flutter = 'flutter',
  String dart = 'dart',
  String git = 'git',
  Duration timeout = const Duration(minutes: 2),
}) async {
  final problems = <String>[];
  final List<String> versions;
  try {
    versions = adaptersAllowing(
      await _getJson(
        (base ?? Uri.parse('https://pub.dev')).resolve(
          '/api/packages/$adapterPackage',
        ),
        timeout,
      ),
      Version.parse(runtimeVersion),
    );
  } on Object catch (e) {
    return (
      checked: const <String>[],
      problems: ['pub.dev could not be read for $adapterPackage: $e'],
    );
  }
  if (versions.isEmpty) return (checked: const <String>[], problems: problems);

  final work = scratch.createTempSync('adapter_compat_');
  try {
    Future<bool> step(String what, String exe, List<String> args, String cwd) =>
        _step(run, problems, what, exe, args, cwd);

    // The committed litertlm_dart, outside the workspace: a path dependency
    // on a member with `resolution: workspace` does not resolve.
    final runtimeTar = p.join(work.path, 'runtime.tar');
    if (!await step('git archive of litertlm_dart', git, [
      'archive',
      '--format=tar',
      '-o',
      runtimeTar,
      'HEAD',
      'packages/$runtimePackage',
    ], repoRoot)) {
      return (checked: const <String>[], problems: problems);
    }
    final runtimeDir = p.join(work.path, 'runtime');
    Directory(runtimeDir).createSync();
    if (!await step('unpacking litertlm_dart', 'tar', [
      '-xf',
      runtimeTar,
      '-C',
      runtimeDir,
    ], work.path)) {
      return (checked: const <String>[], problems: problems);
    }
    final runtimePackageDir = p.join(runtimeDir, 'packages', runtimePackage);
    _dropWorkspaceResolution(File(p.join(runtimePackageDir, 'pubspec.yaml')));

    final checked = <String>[];
    for (final version in versions) {
      final label =
          '$adapterPackage $version against $runtimePackage '
          '$runtimeVersion';
      final before = problems.length;
      if (!await step('$label: dart pub unpack', dart, [
        'pub',
        'unpack',
        '$adapterPackage@$version',
        '--no-resolve',
        '--output=${work.path}',
      ], work.path)) {
        continue;
      }
      final adapterDir = p.join(work.path, '$adapterPackage-$version');
      // The published pubspec keeps the workspace's `resolution: workspace`.
      _dropWorkspaceResolution(File(p.join(adapterDir, 'pubspec.yaml')));
      final overrides = File(p.join(adapterDir, 'pubspec_overrides.yaml'));
      String override(String package, String path) =>
          '  $package:\n    path: ${jsonEncode(path)}\n';
      // 1. The published lib, its dependencies from pub.dev, against the
      // workspace litertlm_dart: what an app on that adapter compiles.
      overrides.writeAsStringSync(
        'dependency_overrides:\n${override(runtimePackage, runtimePackageDir)}',
      );
      if (!await step('$label: flutter pub get', flutter, [
            'pub',
            'get',
          ], adapterDir) ||
          !await step('$label: flutter analyze lib', flutter, [
            'analyze',
            '--no-fatal-infos',
            'lib',
          ], adapterDir)) {
        continue;
      }
      // 2. Its tests, run where they were written: the adapter, core and
      // model_registry of its publish commit (the tests read core's example
      // assets, the registry and litertlm_dart's sources by relative path,
      // and may use core not yet on pub.dev), with the workspace
      // litertlm_dart beside them.
      final commit = await publishCommit(run, git, repoRoot, version);
      if (commit == null) {
        problems.add(
          '$label: no commit on main sets version $version in '
          'packages/$adapterPackage/pubspec.yaml, so its tests cannot be run',
        );
        continue;
      }
      final atCommit = p.join(work.path, 'at-$version');
      final atCommitTar = '$atCommit.tar';
      Directory(atCommit).createSync();
      if (!await step('$label: git archive at $commit', git, [
            'archive',
            '--format=tar',
            '-o',
            atCommitTar,
            commit,
            'packages/$adapterPackage',
            'packages/flutter_edge_ai',
            'model_registry',
          ], repoRoot) ||
          !await step('$label: unpacking $commit', 'tar', [
            '-xf',
            atCommitTar,
            '-C',
            atCommit,
          ], work.path) ||
          !await step('$label: the workspace litertlm_dart beside it', 'tar', [
            '-xf',
            runtimeTar,
            '-C',
            atCommit,
          ], work.path)) {
        continue;
      }
      final packages = p.join(atCommit, 'packages');
      final testedAdapter = p.join(packages, adapterPackage);
      if (!Directory(p.join(testedAdapter, 'test')).existsSync() ||
          !Directory(p.join(packages, 'flutter_edge_ai')).existsSync()) {
        problems.add('$label: no test/ or core at $commit');
        continue;
      }
      for (final package in [
        adapterPackage,
        'flutter_edge_ai',
        runtimePackage,
      ]) {
        _dropWorkspaceResolution(
          File(p.join(packages, package, 'pubspec.yaml')),
        );
      }
      File(p.join(testedAdapter, 'pubspec_overrides.yaml')).writeAsStringSync(
        'dependency_overrides:\n'
        '${override(runtimePackage, p.join(packages, runtimePackage))}'
        '${override('flutter_edge_ai', p.join(packages, 'flutter_edge_ai'))}',
      );
      if (await step('$label: flutter pub get at $commit', flutter, [
            'pub',
            'get',
          ], testedAdapter) &&
          await step('$label: flutter test', flutter, [
            'test',
          ], testedAdapter) &&
          problems.length == before) {
        checked.add(version);
      }
    }
    return (checked: checked, problems: problems);
  } finally {
    work.deleteSync(recursive: true);
  }
}

/// The oldest commit on HEAD's first-parent history whose adapter pubspec
/// says `version: [version]`: the commit it was published from. Null when
/// none does or git cannot answer.
Future<String?> publishCommit(
  CompatRunner run,
  String git,
  String repoRoot,
  String version,
) async {
  final pubspec = 'packages/$adapterPackage/pubspec.yaml';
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
  } on ProcessException catch (e) {
    problems.add('$what could not run: ${e.message}');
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

void _dropWorkspaceResolution(File pubspec) {
  if (!pubspec.existsSync()) return;
  pubspec.writeAsStringSync(
    pubspec
        .readAsLinesSync()
        .where((l) => l.trim() != 'resolution: workspace')
        .join('\n'),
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
