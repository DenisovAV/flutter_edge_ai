// The model registry tool. Run from tool/model_registry:
//
//   dart run bin/registry.dart check
//   dart run bin/registry.dart generate
//   dart run bin/registry.dart evidence --device "<device>" <log>...
//   dart run bin/registry.dart live
//   dart run bin/registry.dart freeze <package>
//   dart run bin/registry.dart release-check <package>
//   dart run bin/registry.dart pin <package>
//   dart run bin/registry.dart pub-check
//
// `check` validates model_registry/ (the repo root's) and that every
// generated file is what `generate` would write; it exits 1 on any problem.
// `generate` writes the generated files. `evidence` turns the log of an
// integration run into model_registry/evidence/<date>_<host>_<device>.json.
// `live` asks Hugging Face for every pinned file (HF_TOKEN for gated ones)
// and exits 1 when one is missing or differs. `freeze` writes the frozen
// fields a release of <package> ships (published/<package>/<version>.json);
// `release-check` says whether <package> may be published (`release-check
// litertlm_dart`: see _releaseCheckRuntime): the registry and
// every generated file are current, the frozen fields are written, and its
// cells in release_critical.yaml are verified. `pin` records in
// model_registry/pub_dev.yaml that <package> ships at its workspace version
// (for flutter_edge_ai_litertlm also the workspace litertlm_dart, which every
// pinned package depending on it must allow, and its native build; `pin
// litertlm_dart` moves only those, for a litertlm_dart released alone); the
// site judges evidence against that file.
// `pub-check` compares the file with pub.dev (network).
// See ../../model_registry/README.md.

import 'dart:convert';
import 'dart:io';

import 'package:model_registry/check.dart';
import 'package:model_registry/compat.dart';
import 'package:model_registry/evidence.dart';
import 'package:model_registry/generate.dart';
import 'package:model_registry/live.dart';
import 'package:model_registry/pub_dev.dart';
import 'package:model_registry/release.dart';
import 'package:model_registry/site.dart';
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:yaml/yaml.dart';

Future<void> main(List<String> args) async {
  try {
    await _main(args);
  } on ProcessException catch (e) {
    // git (or another tool) could not run: its error, not a stack trace.
    stderr.writeln('${e.executable} could not run: ${e.message}');
    exit(1);
  }
}

Future<void> _main(List<String> args) async {
  final command = args.isEmpty ? null : args.first;
  const commands = {
    'check',
    'generate',
    'evidence',
    'live',
    'freeze',
    'release-check',
    'pin',
    'pub-check',
  };
  if (!commands.contains(command)) {
    stderr.writeln(
      'usage: dart run bin/registry.dart check|generate|live [--registry <dir>]\n'
      '       dart run bin/registry.dart freeze|release-check|pin <package>\n'
      '       dart run bin/registry.dart release-check litertlm_dart '
      '--scratch <dir> [--accept-evidence-from <version> --reason <why>]\n'
      '       dart run bin/registry.dart pub-check\n'
      '       dart run bin/registry.dart evidence --device <device> '
      '[--log-url <url>] [--date <yyyy-mm-dd>] [--allow-dirty] '
      '[--allow-local-prebuilt] <log>...',
    );
    exit(64);
  }
  String? option(String name) {
    final at = args.indexOf(name);
    return at >= 0 && at + 1 < args.length ? args[at + 1] : null;
  }

  // freeze and release-check name a package: without one, the usage, before
  // anything the registry says.
  if ((command == 'freeze' || command == 'release-check' || command == 'pin') &&
      (args.length < 2 || args[1].startsWith('--'))) {
    stderr.writeln('$command needs a package: $command <package>');
    exit(64);
  }
  final registry = Directory(option('--registry') ?? _defaultRegistry());
  final repoRoot = p.dirname(p.absolute(registry.path));
  // Before the rest of the registry is read: pin is how a stale pin is fixed,
  // and pub-check asks pub.dev, not the registry.
  if (command == 'pin') exit(_pin(registry, repoRoot, args[1]));
  if (command == 'pub-check') exit(await _pubCheck(registry));
  final result = checkRegistry(registry);
  final site = SiteInputs.read(registry, result.problems);
  checkClaims(site, result.entries, result.problems);
  checkBlocks(site, result.problems);
  checkEvidence(site, result.entries, result.problems);
  final critical = readCritical(registry, result.problems);
  checkCritical(site, result.entries, critical, result.problems);
  // The release in progress: see releaseGate.
  final gate = releaseGate(
    command!,
    result.problems,
    site.versions,
    package: args.length > 1 && !args[1].startsWith('--') ? args[1] : null,
    everCommitted: (file) => everCommitted(
      repoRoot,
      p.join(p.relative(p.absolute(registry.path), from: repoRoot), file),
    ),
  );
  for (final problem in gate.pending) {
    stdout.writeln(
      'pending until `registry.dart freeze ${problem.awaitsFreeze!.$1}`: '
      '$problem',
    );
  }
  result.problems
    ..clear()
    ..addAll(gate.blocking);
  if (command == 'evidence') {
    exit(_evidence(args, option, registry, repoRoot, site, result));
  }
  if (command == 'live') {
    exit(await _live(result));
  }
  for (final problem in result.problems) {
    stdout.writeln(problem);
  }
  if (result.problems.isNotEmpty) {
    stdout.writeln('${result.problems.length} problem(s)');
    exit(1);
  }

  final stale = await _generated(
    registry,
    repoRoot,
    site,
    result,
    write: command == 'generate',
  );
  if (command == 'release-check' &&
      args.length > 1 &&
      args[1] == runtimePackage) {
    exit(
      await _releaseCheckRuntime(
        registry,
        repoRoot,
        site,
        critical,
        stale,
        scratch: option('--scratch'),
        acceptEvidenceFrom: option('--accept-evidence-from'),
        acceptReason: option('--reason'),
      ),
    );
  }
  if (command == 'freeze' || command == 'release-check') {
    final package = args.length > 1 && !args[1].startsWith('--')
        ? args[1]
        : null;
    final version = site.versions[package];
    // A package with no catalog (core) has nothing to freeze.
    if (package == null ||
        version == null ||
        !site.snapshots.containsKey(package)) {
      stderr.writeln(
        '$command needs a package with a snapshot: '
        '${site.snapshots.keys.join(', ')}',
      );
      exit(64);
    }
    final snapshot = freezeJson(
      freezeSnapshot(result.entries, package, version),
    );
    final published = publishedFile(registry, package, version);
    if (command == 'freeze') {
      published
        ..createSync(recursive: true)
        ..writeAsStringSync(snapshot);
      stdout.writeln('wrote ${p.relative(published.path, from: repoRoot)}');
      exit(0);
    }
    final reasons = <String>[
      for (final path in uncommittedUnder(repoRoot, [
        'model_registry',
        'tool/model_registry',
        'packages/$package',
      ]))
        '$path is not committed: the check would not stand for HEAD',
      if (stale > 0) '$stale generated file(s) not current',
      if (site.pin?.packages[package] != version)
        'model_registry/$pinFile names $package '
            '${site.pin?.packages[package]}, not $version: run '
            '`dart run bin/registry.dart pin $package`, then generate',
      if (!published.existsSync() || published.readAsStringSync() != snapshot)
        '${p.relative(published.path, from: repoRoot)} is not what '
            '`dart run bin/registry.dart freeze $package` writes',
      for (final (c, status) in unverified(
        site,
        result.entries,
        critical,
        package,
      ))
        '${c.variant} on ${c.host} ${c.backend} is $status, not verified '
            '(${c.what})',
    ];
    if (reasons.isEmpty) {
      stdout.writeln('$package $version: ready to publish');
      exit(0);
    }
    reasons.forEach(stdout.writeln);
    stdout.writeln(
      '$package $version: ${reasons.length} reason(s) not to publish',
    );
    exit(1);
  }
  if (stale > 0) exit(1);
  final pending = {for (final x in gate.pending) x.awaitsFreeze!.$1};
  stdout.writeln(
    '${result.entries.length} models, ${result.variantCount} variants: '
    '${pending.isEmpty ? 'ok' : 'ok but for the freeze of ${pending.join(', ')}'}',
  );
}

/// Writes ([write]) or compares every generated file; returns how many are
/// not current.
Future<int> _generated(
  Directory registry,
  String repoRoot,
  SiteInputs site,
  CheckResult result, {
  required bool write,
}) async {
  var stale = 0;
  for (final file in [
    ...generateAll(registry, result.entries),
    ...generateSite(site, result.entries),
  ]) {
    final target = File(p.join(repoRoot, file.path));
    final content = file.path.endsWith('.dart')
        ? await formatDart(file.content)
        : file.content;
    final current = target.existsSync() ? target.readAsStringSync() : null;
    if (current == content) continue;
    if (write) {
      target
        ..createSync(recursive: true)
        ..writeAsStringSync(content);
      stdout.writeln('wrote ${file.path}');
    } else {
      stale++;
      stdout.writeln(
        '${file.path}: ${current == null ? 'missing' : 'stale'}; run '
        '`dart run bin/registry.dart generate`',
      );
    }
  }
  return stale;
}

/// `evidence`: one run's log into one evidence file. Exit code.
int _evidence(
  List<String> args,
  String? Function(String) option,
  Directory registry,
  String repoRoot,
  SiteInputs site,
  CheckResult result,
) {
  if (result.problems.isNotEmpty) {
    result.problems.forEach(stdout.writeln);
    stdout.writeln('fix the registry first');
    return 1;
  }
  const valued = {'--device', '--log-url', '--date', '--registry'};
  final logs = <String>[];
  for (var i = 1; i < args.length; i++) {
    if (valued.contains(args[i])) {
      i++;
    } else if (!args[i].startsWith('--')) {
      logs.add(args[i]);
    }
  }
  final device = option('--device');
  if (device == null || logs.isEmpty) {
    stderr.writeln('evidence needs --device and at least one log');
    return 64;
  }
  String git(List<String> a) {
    final r = Process.runSync('git', a, workingDirectory: repoRoot);
    if (r.exitCode != 0) throw StateError('git ${a.join(' ')}: ${r.stderr}');
    return (r.stdout as String).trim();
  }

  // What ran is what the packages' code is at HEAD: an edit to it that is not
  // committed makes the commit a false record.
  final dirty = uncommittedPackageCode(repoRoot);
  if (dirty.isNotEmpty && !args.contains('--allow-dirty')) {
    stderr.writeln(
      'uncommitted changes under packages/; commit them first:\n'
      '${dirty.join('\n')}',
    );
    return 1;
  }
  final bytes = <int>[];
  final lines = <EvidenceLine>[];
  final problems = <String>[];
  for (final log in logs) {
    final text = File(log).readAsStringSync();
    bytes.addAll(utf8.encode(text));
    lines.addAll(
      parseEvidenceLog(text, (line, m) => problems.add('$log:$line: $m')),
    );
  }
  final date =
      option('--date') ??
      DateTime.now().toUtc().toIso8601String().substring(0, 10);
  final host = lines.isEmpty ? 'none' : lines.first.host;
  // The hook bundles a local prebuilt ahead of the release archive, and
  // nativeKey records the archive: a run on a local build would be recorded
  // as the release's.
  if (localPrebuiltFor(repoRoot, host) case final local?
      when !args.contains('--allow-local-prebuilt')) {
    stderr.writeln(
      'a local prebuilt is in $local: the hook bundled it instead of the '
      'release archive the evidence would name. Remove it and run again, or '
      'pass --allow-local-prebuilt if it is byte for byte that archive',
    );
    return 1;
  }
  final slug = device
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-|-$'), '');
  var name = '${date}_${host}_$slug.json';
  for (
    var n = 2;
    File(p.join(registry.path, 'evidence', name)).existsSync();
    n++
  ) {
    name = '${date}_${host}_$slug-$n.json';
  }
  final run = runFromLines(
    lines,
    file: name,
    date: date,
    device: device,
    commit: git(['rev-parse', 'HEAD']),
    // litertlm_dart too: `release-check litertlm_dart` counts only runs on
    // the version it releases, checked against the run's commit.
    packages: {
      ...site.versions,
      if (workspaceLitertlmDart(repoRoot)?.version case final v?)
        runtimePackage: v,
    },
    native: nativeKey(repoRoot, host, site.versions),
    logSha256: sha256Hex(bytes),
    logUrl: option('--log-url'),
    error: problems.add,
  );
  if (run != null) {
    final found = <Problem>[];
    checkEvidence(site, result.entries, found, runs: [run]);
    problems.addAll(found.map((f) => '$f'));
  }
  if (problems.isNotEmpty || run == null) {
    problems.forEach(stdout.writeln);
    stdout.writeln('nothing written');
    return 1;
  }
  final out = File(p.join(registry.path, 'evidence', name))
    ..createSync(recursive: true)
    ..writeAsStringSync(
      '${const JsonEncoder.withIndent('  ').convert(run.toJson())}\n',
    );
  final cells = run.cells.values.fold(0, (n, b) => n + b.length);
  stdout.writeln(
    'wrote ${p.relative(out.path, from: repoRoot)}: $cells cell(s) on '
    '${run.host}; run `dart run bin/registry.dart generate`',
  );
  return 0;
}

/// `release-check litertlm_dart`: whether litertlm_dart may be published
/// alone. It reaches every app on a published adapter without an adapter
/// release, so: nothing uncommitted, the generated files current, the pin
/// naming the workspace litertlm_dart and its native build (`pin
/// litertlm_dart`), every critical cell run on that litertlm_dart, and every
/// published adapter that allows it resolving, analyzing and passing its
/// tests against it (network). Exit code.
Future<int> _releaseCheckRuntime(
  Directory registry,
  String repoRoot,
  SiteInputs site,
  List<CriticalCell> critical,
  int stale, {
  String? scratch,
  String? acceptEvidenceFrom,
  String? acceptReason,
}) async {
  if (acceptEvidenceFrom != null &&
      (acceptReason == null || acceptReason.trim().isEmpty)) {
    stderr.writeln('--accept-evidence-from needs --reason "<why>"');
    return 64;
  }
  // The compat run unpacks, resolves, builds and tests whole packages: a
  // disk with room, chosen on purpose, and outside this checkout (inside it
  // their host tests would walk up to this checkout's prebuilt).
  if (scratch == null) {
    stderr.writeln(
      'release-check litertlm_dart needs --scratch <dir> on a disk with room '
      '(the compat run builds and tests whole packages there)',
    );
    return 64;
  }
  final scratchPath = p.normalize(p.absolute(scratch));
  final root = p.normalize(p.absolute(repoRoot));
  if (p.equals(root, scratchPath) || p.isWithin(root, scratchPath)) {
    stderr.writeln('--scratch must be outside the repository: $scratchPath');
    return 64;
  }
  final ws = workspaceLitertlmDart(repoRoot);
  if (ws == null) {
    stderr.writeln('the workspace has no packages/$runtimePackage');
    return 64;
  }
  final version = ws.version;
  final pin = site.pin;
  final unverified = runtimeUnverified(
    runtimeAt: (commit) => _runtimeAt(repoRoot, commit),
    evidence: site.evidence,
    natives: site.natives,
    shipped: site.shipped,
    critical: critical,
    version: version,
  );
  // An explicit, recorded waiver: the cells with no run on this
  // litertlm_dart stand on runs of [acceptEvidenceFrom] from the same native
  // build family, each one listed.
  if (acceptEvidenceFrom != null && ws.tag == null) {
    stdout.writeln(
      '--accept-evidence-from ignored: the workspace litertlm_dart names no '
      'native release, so no native family to accept evidence from',
    );
  }
  final waiver = acceptEvidenceFrom == null || ws.tag == null
      ? (waived: <RuntimeWaiver>[], problems: <String>[], left: unverified)
      : waiveRuntimeCells(
          cells: unverified,
          evidence: site.evidence,
          shipped: site.shipped,
          acceptFrom: acceptEvidenceFrom,
          family: nativeFamily(ws.tag!),
          runtimeAt: (commit) => _runtimeAt(repoRoot, commit),
          nativeTagAt: (commit) => _nativeTagAt(repoRoot, commit),
        );
  final left = waiver.left;
  if (waiver.waived.isNotEmpty) {
    stdout.writeln(
      'Waived on $runtimePackage $acceptEvidenceFrom evidence '
      '(--accept-evidence-from, ${nativeFamily(ws.tag!)} family; this '
      'release ships ${ws.tag}, and a run on another tag of the family ran '
      'other native bytes): $acceptReason',
    );
  }
  for (final w in waiver.waived) {
    stdout.writeln(
      '  WAIVED ${w.cell.variant} on ${w.cell.host} ${w.cell.backend} '
      '(${w.cell.package}): evidence/${w.run.file}, ${w.tag}',
    );
  }
  final reasons = <String>[
    for (final path in uncommittedUnder(repoRoot, [
      'model_registry',
      'tool/model_registry',
      'packages/$runtimePackage',
    ]))
      '$path is not committed: the check would not stand for HEAD',
    if (stale > 0) '$stale generated file(s) not current',
    if (pin == null)
      'no model_registry/$pinFile'
    else if (pin.litertlmDart != version ||
        pin.nativeRelease != ws.tag ||
        !_sameArchives(pin.archives, ws.archives))
      'model_registry/$pinFile names $runtimePackage ${pin.litertlmDart} '
          '(${pin.nativeRelease}), not $version (${ws.tag}): run `dart run '
          'bin/registry.dart pin $runtimePackage`, then generate',
    for (final c in left)
      '${c.variant} on ${c.host} ${c.backend} (${c.package}) has no run on '
          '$runtimePackage $version and the native build pub.dev bundles '
          '(${c.what})',
    ...waiver.problems,
  ];
  // A pinned consumer that pub.dev lists and whose workspace constraint (at
  // its pinned version) allows this litertlm_dart must be checked: pub.dev
  // data that hides it is a reason, not an empty pass.
  final expected = <String, String>{
    for (final c in runtimeConsumers)
      if (pin?.packages[c.package] case final pinned?)
        if (_workspaceAllows(repoRoot, c.package, pinned, version))
          c.package: pinned,
  };
  final scratchDir = Directory(scratchPath)..createSync(recursive: true);
  final compat = await publishedConsumerCompat(
    repoRoot: repoRoot,
    runtimeVersion: version,
    scratch: scratchDir,
    expected: expected,
  );
  reasons.addAll(compat.problems);
  stdout.writeln(
    compat.checked.isEmpty
        ? 'no published package that allows $runtimePackage $version was '
              'checked against it'
        : 'checked against $runtimePackage $version: '
              '${compat.checked.join(', ')}',
  );
  if (reasons.isEmpty) {
    stdout.writeln(
      waiver.waived.isEmpty
          ? '$runtimePackage $version: ready to publish'
          : '$runtimePackage $version: ready to publish, '
                '${waiver.waived.length} cell(s) waived on $runtimePackage '
                '$acceptEvidenceFrom evidence: $acceptReason',
    );
    return 0;
  }
  reasons.forEach(stdout.writeln);
  stdout.writeln(
    '$runtimePackage $version: ${reasons.length} reason(s) not to publish',
  );
  return 1;
}

/// Whether packages/[package] in the workspace is at [version] and its
/// litertlm_dart constraint allows [runtime].
bool _workspaceAllows(
  String repoRoot,
  String package,
  String version,
  String runtime,
) {
  final file = File(p.join(repoRoot, 'packages', package, 'pubspec.yaml'));
  if (!file.existsSync()) return false;
  final yaml = loadYaml(file.readAsStringSync()) as Map;
  if ('${yaml['version']}' != version) return false;
  return litertlmDartConstraint(yaml)?.allows(Version.parse(runtime)) ?? false;
}

/// The native release tag litertlm_dart names at [commit]; null when git
/// cannot say.
String? _nativeTagAt(String repoRoot, String commit) {
  final show = Process.runSync('git', [
    'show',
    '$commit:packages/$runtimePackage/lib/src/runtime/native_release.dart',
  ], workingDirectory: repoRoot);
  return show.exitCode == 0 ? nativeReleaseTag('${show.stdout}') : null;
}

/// The litertlm_dart version at [commit], from its pubspec; null when git
/// cannot say.
final _runtimeAtCache = <String, String?>{};
String? _runtimeAt(String repoRoot, String commit) =>
    _runtimeAtCache.putIfAbsent(commit, () {
      final show = Process.runSync('git', [
        'show',
        '$commit:packages/$runtimePackage/pubspec.yaml',
      ], workingDirectory: repoRoot);
      if (show.exitCode != 0) return null;
      return RegExp(
        r'^version:\s*(\S+)',
        multiLine: true,
      ).firstMatch('${show.stdout}')?.group(1);
    });

bool _sameArchives(Map<String, String> a, Map<String, String> b) =>
    a.length == b.length && a.entries.every((e) => b[e.key] == e.value);

/// `pin`: [pinFile] moved to [package]'s workspace version. Exit code.
int _pin(Directory registry, String repoRoot, String package) {
  final problems = <Problem>[];
  final file = File(p.join(registry.path, pinFile));
  final old = file.existsSync() ? readPin(registry, problems) : null;
  if (problems.isNotEmpty) {
    problems.forEach(stdout.writeln);
    return 1;
  }
  final PubDevPin pin;
  try {
    pin = movePin(old, repoRoot, package);
  } on StateError catch (e) {
    stderr.writeln(e.message);
    return 1;
  }
  file.writeAsStringSync(pin.toYaml());
  final moved = package == runtimePackage
      ? ''
      : '$package ${pin.packages[package]}, ';
  stdout.writeln(
    'wrote model_registry/$pinFile: ${moved}litertlm_dart '
    '${pin.litertlmDart}, ${pin.nativeRelease}; run '
    '`dart run bin/registry.dart generate`',
  );
  return 0;
}

/// `pub-check`: [pinFile] against pub.dev. Exit code.
Future<int> _pubCheck(Directory registry) async {
  final problems = <Problem>[];
  final pin = readPin(registry, problems);
  if (pin == null) {
    problems.forEach(stdout.writeln);
    return 1;
  }
  final List<String> diffs;
  try {
    diffs = await pubCheck(pin);
  } on IOException catch (e) {
    stdout.writeln('pub.dev could not be read: $e');
    return 1;
  }
  diffs.forEach(stdout.writeln);
  if (diffs.isNotEmpty) {
    stdout.writeln(
      '$pinFile disagrees with pub.dev: the release that published the '
      'newer version did not run `registry.dart pin`',
    );
    return 1;
  }
  stdout.writeln(
    '$pinFile matches pub.dev: '
    '${pin.packages.entries.map((e) => '${e.key} ${e.value}').join(', ')}, '
    'litertlm_dart ${pin.litertlmDart}, ${pin.nativeRelease}',
  );
  return 0;
}

/// `live`: every pinned file against Hugging Face. Exit code.
Future<int> _live(CheckResult result) async {
  if (result.problems.isNotEmpty) {
    result.problems.forEach(stdout.writeln);
    return 1;
  }
  final artifacts = liveArtifacts([
    for (final e in result.entries)
      for (final v in (e.data['variants'] as List? ?? const []))
        if (v case final Map<String, Object?> variant) variant,
  ]);
  final token = Platform.environment['HF_TOKEN'];
  final results = await checkLive(
    artifacts,
    token: token == null || token.isEmpty ? null : token,
  );
  final summary = liveSummary(results);
  stdout.write(summary);
  final out = Platform.environment['GITHUB_STEP_SUMMARY'];
  if (out != null && out.isNotEmpty) {
    File(out).writeAsStringSync(summary, mode: FileMode.append);
  }
  // A file not checked (noAccess) fails as one that is wrong does.
  return liveFailed(results) ? 1 : 0;
}

/// model_registry/ at the repo root, two levels above this package.
String _defaultRegistry() {
  final package = p.dirname(p.dirname(p.fromUri(Platform.script)));
  return p.normalize(p.join(package, '..', '..', 'model_registry'));
}
