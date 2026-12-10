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

/// The critical cells of [packages] that are not verified, with their
/// status: one package for `release-check <package>`, the packages that run
/// litertlm_dart for `release-check litertlm_dart` (released alone, it
/// reaches every app on a published adapter). Verified is the site's rule
/// ([ranOnShippedLine]).
List<(CriticalCell, String)> unverified(
  SiteInputs inputs,
  List<Entry> entries,
  List<CriticalCell> critical,
  Set<String> packages,
) {
  if (packages.isEmpty) throw ArgumentError.value(packages, 'packages');
  final all = cells(inputs, entries);
  return [
    for (final c in critical)
      if (packages.contains(c.package))
        if (all[c.variant]?[c.host]?[c.backend]?.status case final s
            when s != 'verified')
          (c, s ?? 'n/a'),
  ];
}

/// A verified critical cell with checks no run of the archive pub.dev ships
/// for its host passed: those [checks], and the [runs] of other archives
/// that passed them.
typedef OnOtherBytes = ({
  CriticalCell cell,
  Set<String> checks,
  List<EvidenceRun> runs,
});

/// The critical cells of [packages] the site shows verified ([cells]) with a
/// check that only runs of another native archive than the one pub.dev ships
/// for the host ([SiteInputs.natives]) passed: the compatibility line rule
/// ([ranOnShippedLine]) holds a run across native rebuilds, and a release
/// says which checks it takes on that rule rather than on its own bytes. A
/// host with no shipped archive is left out (`check` refuses such a pin).
List<OnOtherBytes> onOtherBytes(
  SiteInputs inputs,
  List<Entry> entries,
  List<CriticalCell> critical,
  Set<String> packages,
) {
  if (packages.isEmpty) throw ArgumentError.value(packages, 'packages');
  final all = cells(inputs, entries);
  final out = <OnOtherBytes>[];
  for (final c in critical) {
    if (!packages.contains(c.package)) continue;
    final shipped = inputs.natives[c.host];
    if (shipped == null) continue;
    if (all[c.variant]?[c.host]?[c.backend]?.status != 'verified') continue;
    final counting = [
      for (final run in inputs.evidence)
        if (run.host == c.host &&
            (run.cells[c.variant]?.containsKey(c.backend) ?? false) &&
            countsFor(inputs, run, c.package))
          run,
    ];
    Set<String> checksOf(EvidenceRun run) =>
        run.cells[c.variant]![c.backend]!.toSet();
    final onShipped = {
      for (final run in counting)
        if (run.native == shipped) ...checksOf(run),
    };
    final elsewhere = [
      for (final run in counting)
        if (run.native != shipped && !checksOf(run).every(onShipped.contains))
          run,
    ];
    if (elsewhere.isEmpty) continue;
    out.add((
      cell: c,
      checks: {
        for (final run in elsewhere) ...checksOf(run).difference(onShipped),
      },
      runs: elsewhere,
    ));
  }
  return out;
}

/// A verified cell with checks that passed only on runs whose litertlm_dart
/// names another upstream engine than the one pub.dev ships: those [checks]
/// and those [runs].
typedef OnOtherEngine = ({
  String package,
  String variant,
  String host,
  String backend,
  Set<String> checks,
  List<EvidenceRun> runs,
});

/// Every cell of [packages] the site shows verified ([cells]), critical or
/// not, with a check that passed only on runs whose recorded litertlm_dart is
/// on another upstream engine ([engineVersion]) than the shipped one: the
/// compatibility line rule ([ranOnShippedLine]) holds a run across engines
/// of one line, and a release on a new engine lists what it takes on that
/// rule. Informational: the release review (AGENTS.md Rule 8) decides which
/// to run again. A run that recorded no litertlm_dart counts only on the
/// shipped archive, so it stands for the shipped engine.
List<OnOtherEngine> onOtherEngine(
  SiteInputs inputs,
  List<Entry> entries,
  Set<String> packages,
) {
  if (packages.isEmpty) throw ArgumentError.value(packages, 'packages');
  final shipped = inputs.pin?.litertlmDart ?? inputs.workspaceRuntime?.version;
  if (shipped == null) return const [];
  final engine = engineVersion(shipped);
  final all = cells(inputs, entries);
  final out = <OnOtherEngine>[];
  for (final MapEntry(key: id, value: (entry, _)) in variantsById(
    entries,
  ).entries) {
    final package = '${entry.data['package']}';
    if (!packages.contains(package)) continue;
    for (final MapEntry(key: host, value: byBackend)
        in (all[id] ?? const <String, Map<String, Cell>>{}).entries) {
      if (isWebHost(host)) continue;
      for (final MapEntry(key: backend, value: cell) in byBackend.entries) {
        if (cell.status != 'verified') continue;
        final counting = [
          for (final run in inputs.evidence)
            if (run.host == host &&
                (run.cells[id]?.containsKey(backend) ?? false) &&
                countsFor(inputs, run, package))
              run,
        ];
        Set<String> checksOf(EvidenceRun run) =>
            run.cells[id]![backend]!.toSet();
        bool onOther(EvidenceRun run) => switch (run.packages[runtimePackage]) {
          final v? => engineVersion(v) != engine,
          null => false,
        };
        final onShipped = {
          for (final run in counting)
            if (!onOther(run)) ...checksOf(run),
        };
        final elsewhere = [
          for (final run in counting)
            if (onOther(run) && !checksOf(run).every(onShipped.contains)) run,
        ];
        if (elsewhere.isEmpty) continue;
        out.add((
          package: package,
          variant: id,
          host: host,
          backend: backend,
          checks: {
            for (final run in elsewhere) ...checksOf(run).difference(onShipped),
          },
          runs: elsewhere,
        ));
      }
    }
  }
  return out;
}

/// One `release-check` line for [o]: the cell, the checks, and the runs on
/// other engines that passed them.
String otherEngineLine(OnOtherEngine o) =>
    'ON OTHER ENGINE ${o.variant} on ${o.host} ${o.backend} (${o.package}): '
    '${(o.checks.toList()..sort()).join(', ')} passed on '
    '${o.runs.map((r) => 'evidence/${r.file} ($runtimePackage '
        '${r.packages[runtimePackage]})').join(', ')}';

/// Why `release-check litertlm_dart` cannot vouch for the critical cells of
/// a package outside [judged]: its workspace pubspec depends on
/// litertlm_dart (its cells would be skipped without a word), or there is no
/// pubspec to tell. Empty when every such package is judged or does not run
/// litertlm_dart.
List<String> unjudgedRuntimeUsers(
  String repoRoot,
  List<CriticalCell> critical,
  Set<String> judged,
) {
  final out = <String>[];
  for (final package in {for (final c in critical) c.package}) {
    if (judged.contains(package)) continue;
    final path = p.join('packages', package, 'pubspec.yaml');
    final file = File(p.join(repoRoot, path));
    if (!file.existsSync()) {
      out.add(
        '$package has critical cells but no $path: cannot tell whether it '
        'runs $runtimePackage',
      );
    } else if (loadYaml(file.readAsStringSync()) case final Map yaml
        when dependsOnLitertlmDart(yaml)) {
      out.add(
        '$package has critical cells and depends on $runtimePackage, but '
        'release-check $runtimePackage does not judge it: add it to '
        'runtimeConsumers (lib/compat.dart)',
      );
    }
  }
  return out;
}

/// One `release-check` line for [o]: the cell, the checks, the shipped
/// native release, and the runs of other archives that passed them.
String otherBytesLine(SiteInputs inputs, OnOtherBytes o) {
  final c = o.cell;
  final shipped = inputs.pin?.nativeRelease ?? 'the workspace hook';
  return 'ON OTHER BYTES ${c.variant} on ${c.host} ${c.backend} '
      '(${c.package}): ${(o.checks.toList()..sort()).join(', ')} not run on '
      'the archive of $shipped; passed on '
      '${o.runs.map((r) => 'evidence/${r.file} ($runtimePackage '
          '${r.packages[runtimePackage] ?? 'not recorded'})').join(', ')}';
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
