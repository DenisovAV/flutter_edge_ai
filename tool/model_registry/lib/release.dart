// What a release of a package needs from the registry: its critical cells
// verified (release_critical.yaml), and a published snapshot of the frozen
// fields it ships (published/<package>/<version>.json), which `check` holds
// every later registry change to.

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'check.dart';
import 'evidence.dart';
import 'pub_dev.dart';
import 'site.dart';

typedef CriticalCell = ({
  String package,
  String what,
  String variant,
  String host,
  String backend,
});

/// release_critical.yaml, one cell per variant × host × backend.
List<CriticalCell> readCritical(Directory registryDir, List<Problem> problems) {
  const name = 'release_critical.yaml';
  final file = File(p.join(registryDir.path, name));
  if (!file.existsSync()) {
    problems.add(Problem(name, '-', 'missing'));
    return const [];
  }
  final Object? doc;
  try {
    doc = loadYaml(file.readAsStringSync());
  } on YamlException catch (e) {
    problems.add(Problem(name, '-', 'not YAML: ${e.message}'));
    return const [];
  }
  if (doc is! YamlMap) {
    problems.add(Problem(name, '-', 'a map of package to its cells'));
    return const [];
  }
  final out = <CriticalCell>[];
  for (final MapEntry(key: package, value: groups) in doc.entries) {
    if (groups is! YamlList) {
      problems.add(Problem(name, '$package', 'a list of cell groups'));
      continue;
    }
    for (final (i, g) in groups.indexed) {
      if (g case {
        'what': final String what,
        'variants': final YamlList variants,
        'hosts': final YamlList hosts,
        'backends': final YamlList backends,
      }) {
        for (final v in variants) {
          for (final h in hosts) {
            for (final b in backends) {
              out.add((
                package: '$package',
                what: what,
                variant: '$v',
                host: '$h',
                backend: '$b',
              ));
            }
          }
        }
      } else {
        problems.add(
          Problem(
            name,
            '$package[$i]',
            'needs what, variants, hosts, backends',
          ),
        );
      }
    }
  }
  return out;
}

/// Problems with the critical cells: a variant that does not exist, belongs
/// to another package or is withheld, and a cell its package does not run.
void checkCritical(
  SiteInputs inputs,
  List<Entry> entries,
  List<CriticalCell> critical,
  List<Problem> problems,
) {
  final variants = variantsById(entries);
  for (final c in critical) {
    void error(String m) => problems.add(
      Problem('release_critical.yaml', '${c.package} ${c.variant}', m),
    );
    final found = variants[c.variant];
    if (found == null) {
      error('no variant "${c.variant}"');
      continue;
    }
    final (entry, variant) = found;
    if (entry.data['package'] != c.package) {
      error('"${c.variant}" belongs to ${entry.data['package']}');
      continue;
    }
    if (variant['withhold'] != null) {
      error('"${c.variant}" is withheld from the catalog');
      continue;
    }
    final runs = inputs.snapshots[c.package]?[c.variant] ?? const {};
    if (!(runs[c.host] ?? const []).contains(c.backend)) {
      error('the package does not run it on ${c.host} ${c.backend}');
    }
  }
}

/// The critical cells of [package] that are not verified, with their status.
List<(CriticalCell, String)> unverified(
  SiteInputs inputs,
  List<Entry> entries,
  List<CriticalCell> critical,
  String package,
) {
  final all = cells(inputs, entries);
  return [
    for (final c in critical)
      if (c.package == package)
        if (all[c.variant]?[c.host]?[c.backend]?.status case final s
            when s != 'verified')
          (c, s ?? 'n/a'),
  ];
}

/// The frozen fields [package] ships at [version]: every variant its catalog
/// offers.
Map<String, Object?> freezeSnapshot(
  List<Entry> entries,
  String package,
  String version,
) => {
  'package': package,
  'version': version,
  'variants': {
    for (final e in entries)
      if (e.data['package'] == package)
        for (final v in (e.data['variants'] as List? ?? const []))
          if (v case final Map<String, Object?> variant
              when variant['withhold'] == null)
            '${e.id}/${variant['slug']}': frozenValues(variant),
  },
};

/// [freezeSnapshot] as the file `freeze` writes.
String freezeJson(Map<String, Object?> snapshot) =>
    '${const JsonEncoder.withIndent('  ').convert(snapshot)}\n';

/// published/<package>/<version>.json.
File publishedFile(Directory registryDir, String package, String version) =>
    File(p.join(registryDir.path, 'published', package, '$version.json'));

/// The paths under [paths] (relative to the repository at [repoRoot]) that
/// differ from HEAD or are untracked: `release-check` passes only when none
/// does, so a pass computed on files that are then reverted never stands for
/// the commit the publish runs from. A repository git cannot read
/// is one problem, never an empty answer.
///
/// [git] names the executable; tests name one that is not there.
List<String> uncommittedUnder(
  String repoRoot,
  List<String> paths, {
  String git = 'git',
}) {
  final ProcessResult status;
  try {
    status = Process.runSync(git, [
      'status',
      '--porcelain',
      '--untracked-files=all',
      '--',
      ...paths,
      // Rewritten by any `pub get`, and not what a package ships.
      ':(exclude,glob)**/example/pubspec.lock',
    ], workingDirectory: repoRoot);
  } on ProcessException catch (e) {
    return ['git could not run: ${e.message}'];
  }
  if (status.exitCode != 0) return ['git status failed: ${status.stderr}'];
  return [
    for (final line in '${status.stdout}'.split('\n'))
      if (line.trim().isNotEmpty) line.substring(3),
  ];
}

/// Whether git has ever held [path] (relative to the repository at
/// [repoRoot]): a snapshot that was committed was shipped, not one a release
/// adds. Fails closed: when git cannot answer (no repository, an error), the
/// answer is yes, so a missing snapshot stops every command rather than being
/// written again from today's registry.
///
/// [git] names the executable; tests name one that is not there.
bool everCommitted(String repoRoot, String path, {String git = 'git'}) {
  final ProcessResult log;
  try {
    log = Process.runSync(git, [
      'log',
      '--format=%H',
      '-1',
      '--',
      path,
    ], workingDirectory: repoRoot);
  } on ProcessException catch (e) {
    stderr.writeln(
      'git could not run: ${e.message}; $path is treated as shipped',
    );
    return true;
  }
  if (log.exitCode != 0) {
    stderr.writeln(
      'git could not say whether $path was ever committed '
      '(${'${log.stderr}'.trim()}): it is treated as shipped',
    );
    return true;
  }
  return '${log.stdout}'.trim().isNotEmpty;
}

/// The packages' code that differs from HEAD or is untracked: every file
/// under any package's `lib/`, `hook/` and `native/`. What a run recorded as
/// evidence ran is the code at HEAD, so an edit not committed makes the
/// record false. Glob pathspecs: a plain `packages/*/lib` matches that path
/// alone, nothing below it. A repository git cannot read is one entry, never
/// an empty answer.
///
/// [git] names the executable; tests name one that is not there.
List<String> uncommittedPackageCode(String repoRoot, {String git = 'git'}) {
  final ProcessResult status;
  try {
    status = Process.runSync(git, [
      'status',
      '--porcelain',
      '--untracked-files=all',
      '--',
      ':(glob)packages/*/lib/**',
      ':(glob)packages/*/hook/**',
      ':(glob)packages/*/native/**',
    ], workingDirectory: repoRoot);
  } on ProcessException catch (e) {
    return ['git could not run: ${e.message}'];
  }
  if (status.exitCode != 0) return ['git status failed: ${status.stderr}'];
  return [
    for (final line in '${status.stdout}'.split('\n'))
      if (line.trim().isNotEmpty) line.substring(3),
  ];
}

/// The [critical] cells with no passing run on litertlm_dart [version]: a run
/// counts when it recorded that litertlm_dart, ran the native build pub.dev
/// bundles for its host ([SiteInputs.natives]) and its package at the minor
/// version pub.dev ships ([natives] and [shipped] as in [SiteInputs]), and
/// [runtimeAt] its commit says the same litertlm_dart: a version typed into
/// an older run's file does not count. A
/// litertlm_dart released alone reaches every app
/// on a published adapter, so the adapter's cells verified on the previous
/// litertlm_dart do not stand for it, even on the same native build.
List<CriticalCell> runtimeUnverified({
  required String? Function(String commit) runtimeAt,
  required List<EvidenceRun> evidence,
  required Map<String, String> natives,
  required Map<String, String> shipped,
  required List<CriticalCell> critical,
  required String version,
}) {
  String? minor(String? v) => v?.split('.').take(2).join('.');
  bool ran(CriticalCell c) => evidence.any(
    (run) =>
        run.host == c.host &&
        (run.cells[c.variant]?.containsKey(c.backend) ?? false) &&
        run.packages[runtimePackage] == version &&
        runtimeAt(run.commit) == version &&
        natives[c.host] != null &&
        run.native == natives[c.host] &&
        minor(run.packages[c.package]) == minor(shipped[c.package]),
  );
  return [
    for (final c in critical)
      if (!ran(c)) c,
  ];
}

/// The native build family of a release tag: `native-v0.20.1-a` and
/// `native-v0.20.1` are one family (rebuilds on one upstream version),
/// `native-v0.20.0` another.
String nativeFamily(String tag) => tag.replaceFirst(RegExp(r'-[a-z]$'), '');

/// A critical cell `release-check litertlm_dart --accept-evidence-from`
/// waives, with the run that stands in for it.
typedef RuntimeWaiver = ({CriticalCell cell, EvidenceRun run, String tag});

/// The explicit waiver of `release-check litertlm_dart`: each of [cells]
/// (the ones with no run on the released litertlm_dart) is waived when a run
/// passed it on litertlm_dart [acceptFrom], as its commit confirms
/// ([runtimeAt]), with its package at the minor version pub.dev ships, and on
/// a native build of the [family] stated ([nativeTagAt] the run's commit).
/// A cell whose only [acceptFrom] runs are of another family is a problem;
/// one with no [acceptFrom] run stays [left].
({List<RuntimeWaiver> waived, List<String> problems, List<CriticalCell> left})
waiveRuntimeCells({
  required List<CriticalCell> cells,
  required List<EvidenceRun> evidence,
  required Map<String, String> shipped,
  required String acceptFrom,
  required String family,
  required String? Function(String commit) runtimeAt,
  required String? Function(String commit) nativeTagAt,
}) {
  String? minor(String? v) => v?.split('.').take(2).join('.');
  final waived = <RuntimeWaiver>[];
  final problems = <String>[];
  final left = <CriticalCell>[];
  for (final c in cells) {
    final runs = [
      for (final run in evidence)
        if (run.host == c.host &&
            (run.cells[c.variant]?.containsKey(c.backend) ?? false) &&
            run.packages[runtimePackage] == acceptFrom &&
            runtimeAt(run.commit) == acceptFrom &&
            minor(run.packages[c.package]) == minor(shipped[c.package]))
          run,
    ];
    if (runs.isEmpty) {
      left.add(c);
      continue;
    }
    final inFamily = [
      for (final run in runs)
        if (nativeTagAt(run.commit) case final tag?
            when nativeFamily(tag) == family)
          (run: run, tag: tag),
    ];
    if (inFamily.isEmpty) {
      problems.add(
        '${c.variant} on ${c.host} ${c.backend}: the $runtimePackage '
        '$acceptFrom evidence is from '
        '${runs.map((r) => nativeTagAt(r.commit) ?? 'an unknown build').toSet().join(', ')}, '
        'not the $family family stated',
      );
      continue;
    }
    waived.add((cell: c, run: inFamily.last.run, tag: inFamily.last.tag));
  }
  return (waived: waived, problems: problems, left: left);
}
