// What the website shows: for every variant, on every host and backend, a
// status and how it is known. Written to website/web/models.json (the data)
// and website/content/docs/registry.md (the page).
//
// A cell's status comes from, in order:
// - a release withholding the variant or the backend: broken, with its issue;
// - the package's own answer (model_registry/snapshots/<package>.json, what
//   its catalog test recorded): a backend it does not run there is refused
//   (an NPU build on its vendor's platform, a backend it rules out) or n/a;
// - documented_claims.yaml: documented or broken, with the source;
// - otherwise untested.
// Nothing here is verified: that status comes only from recorded runs.

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:yaml/yaml.dart';

import 'check.dart';
import 'dart_names.dart';
import 'evidence.dart';
import 'pub_dev.dart';
import 'target.dart';

const backends = ['gpu', 'cpu', 'npu'];

/// Where a vendor's NPUs are: the hosts on which a build for it is refused,
/// rather than n/a, when the package does not run it.
const _vendorHosts = {
  'qualcomm': {'android_arm64', 'linux_arm64'},
  'google-tensor': {'android_arm64'},
  'mediatek': {'android_arm64'},
  'intel': {'windows_x64'},
};

/// Where an NPU vendor compiles a generic build (one compiled for no NPU) on
/// the device, by host: NVIDIA TensorRT-RTX on Linux x64 and Windows x64
/// (`nvidia_npu`). A generic build's NPU cell there is that vendor's.
const _onDeviceCompileVendor = {'linux_x64': 'nvidia', 'windows_x64': 'nvidia'};

/// What such a cell says. No speed: the TensorRT for RTX SLA (§2.13)
/// restricts disclosing NVIDIA benchmark data, so the site shows none.
const _onDeviceCompileNote = {'nvidia': 'NVIDIA, on-device compile'};

/// The models table's column of such a cell, apart from the NPU column a
/// vendor's NPU build fills on the same host (Intel on Windows x64).
const _onDeviceCompileLabel = {'nvidia': 'NVIDIA'};

/// [cell] with [note] in front of its own note.
Cell _withNote(Cell cell, String note) => Cell(
  cell.status,
  source: cell.source,
  note: cell.note == null ? note : '$note; ${cell.note}',
  issue: cell.issue,
  refusedBy: cell.refusedBy,
  log: cell.log,
);

typedef Host = ({String id, String label});

typedef Claim = ({
  String what,
  List<String> variants,
  List<String> hosts,
  List<String> backends,
  String status,
  String source,
  String? issue,

  /// The litertlm_dart release a broken native claim was made on: evidence
  /// on an earlier release of its line no longer contradicts it
  /// ([checkEvidence]). Optional; null keeps every run a conflict.
  String? litertlmDart,
});

/// What is known about one variant on one host and backend.
final class Cell {
  const Cell(
    this.status, {
    this.source,
    this.note,
    this.issue,
    this.refusedBy,
    this.log,
  });

  /// verified, stale, documented, untested, refused or broken.
  final String status;

  /// Where the status comes from: a pull request, a docs line, or a run
  /// under evidence/.
  final String? source;

  /// What is broken, for a broken cell; the device, date and version, for a
  /// verified or stale one.
  final String? note;
  final String? issue;

  /// The package version that does not run it, for a refused cell.
  final String? refusedBy;

  /// The run's published log, for a verified or stale cell.
  final String? log;

  Map<String, Object?> toJson() => {
    'status': status,
    if (source != null) 'source': source,
    if (note != null) 'note': note,
    if (issue != null) 'issue': issue,
    if (refusedBy != null) 'refused_by': refusedBy,
    if (log != null) 'log': log,
  };
}

/// A claim's source: a pull request, or a line of a docs page.
final _prSource = RegExp(r'^PR #(\d+)\b(.*)$');

///
/// A docs line is pinned to a commit, so editing the page later does not
/// move what the claim points at: `website/content/docs/<page>.md@<commit>:`
/// and a line or a range of lines.
final _docSource = RegExp(
  r'^(website/content/docs/[a-z0-9-]+\.md)@([0-9a-f]{40}):(\d+)(?:-(\d+))?$',
);

const _repoUrl = 'https://github.com/DenisovAV/flutter_edge_ai';

/// The site's inputs, read once.
final class SiteInputs {
  SiteInputs._(
    this.repoRoot,
    this.hosts,
    this.claims,
    this.snapshots,
    this.versions,
    this.evidence,
    this.pin,
  ) : natives = pin == null
          ? {
              for (final h in hosts)
                if (nativeKey(repoRoot, h.id, versions) case final key?)
                  h.id: key,
            }
          : {
              for (final h in hosts)
                if (pin.nativeFor(h.id) case final key?) h.id: key,
            },
      unreleased = {...?pin?.unreleasedCatalogs},
      workspaceRuntime = workspaceLitertlmDart(repoRoot);

  final String repoRoot;

  final List<Host> hosts;
  final List<Claim> claims;

  /// Package → variant id → host → backends it runs there.
  final Map<String, Map<String, Map<String, List<String>>>> snapshots;

  /// Package → version, from its pubspec: core and the packages with a
  /// snapshot.
  final Map<String, String> versions;

  /// The recorded runs, oldest first.
  final List<EvidenceRun> evidence;

  /// What pub.dev ships ([pinFile]); null only where the repository has no
  /// packages (a fixture registry), and then the workspace stands for it.
  final PubDevPin? pin;

  /// Host → the native build an app gets from pub.dev ([PubDevPin.nativeFor]),
  /// which a run must have passed on to count as verified when the
  /// compatibility line does not decide ([ranOnShippedLine]).
  final Map<String, String> natives;

  /// Package → the version on pub.dev ([pin]), else the workspace's (a
  /// native run counts whatever version of its package it ran with,
  /// [countsFor]).
  Map<String, String> get shipped => {
    for (final MapEntry(:key, :value) in versions.entries)
      if (!unreleased.contains(key)) key: value,
    ...?pin?.packages,
  };

  /// Catalog packages whose catalog pub.dev does not ship yet
  /// (`unreleased_catalogs` in [pinFile]). Their models stay off the site
  /// until the release commit pins the package.
  final Set<String> unreleased;

  /// What the workspace's litertlm_dart names ([workspaceLitertlmDart]),
  /// read once.
  final ({String version, String? tag, Map<String, String> archives})?
  workspaceRuntime;

  /// The package versions `registry.dart evidence` records for a run: core,
  /// the packages with a catalog and the workspace's litertlm_dart, whose
  /// version names the engine and compatibility line the run ran on
  /// ([ranOnShippedLine]).
  Map<String, String> get recordedVersions => {
    ...versions,
    if (workspaceRuntime case final ws?) 'litertlm_dart': ws.version,
  };

  static SiteInputs read(Directory registryDir, List<Problem> problems) {
    List<Object?> list(String name) {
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
      if (doc is! YamlList) {
        problems.add(Problem(name, '-', 'not a list'));
        return const [];
      }
      return [for (final item in doc) _plain(item)];
    }

    final hosts = <Host>[];
    for (final (i, h) in list('hosts.yaml').indexed) {
      if (h case {'id': final String id, 'label': final String label}) {
        if (hosts.any((x) => x.id == id)) {
          problems.add(Problem('hosts.yaml', '[$i]', 'duplicate id "$id"'));
        }
        hosts.add((id: id, label: label));
      } else {
        problems.add(Problem('hosts.yaml', '[$i]', 'needs id and label'));
      }
    }
    final claims = <Claim>[];
    for (final (i, c) in list('documented_claims.yaml').indexed) {
      if (c is! Map<String, Object?>) {
        problems.add(
          Problem('documented_claims.yaml', '[$i]', 'not a mapping'),
        );
        continue;
      }
      List<String> strings(String key) => [
        for (final x in (c[key] as List? ?? const [])) '$x',
      ];
      claims.add((
        what: '${c['what'] ?? ''}',
        variants: strings('variants'),
        hosts: strings('hosts'),
        backends: strings('backends'),
        status: '${c['status'] ?? ''}',
        source: '${c['source'] ?? ''}',
        issue: c['issue'] as String?,
        litertlmDart: switch (c['litertlm_dart']) {
          null => null,
          final v => '$v',
        },
      ));
    }
    final snapshots = <String, Map<String, Map<String, List<String>>>>{};
    final snapshotDir = Directory(p.join(registryDir.path, 'snapshots'));
    if (snapshotDir.existsSync()) {
      // Sorted: the listing order is the file system's (arbitrary on Linux),
      // and the snapshots' order reaches the generated pages.
      final files = snapshotDir.listSync().whereType<File>().toList()
        ..sort((a, b) => a.path.compareTo(b.path));
      for (final file in files) {
        if (!file.path.endsWith('.json')) continue;
        final json =
            jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
        snapshots[json['package']! as String] = {
          for (final MapEntry(key: id, value: hosts)
              in (json['backends_here']! as Map<String, Object?>).entries)
            id: {
              for (final MapEntry(key: host, value: list)
                  in (hosts! as Map<String, Object?>).entries)
                host: (list! as List).cast<String>(),
            },
        };
      }
    }
    final repoRoot = p.dirname(p.absolute(registryDir.path));
    final versions = <String, String>{};
    for (final package in ['flutter_edge_ai', ...snapshots.keys]) {
      final pubspec = File(
        p.join(repoRoot, 'packages', package, 'pubspec.yaml'),
      );
      if (pubspec.existsSync()) {
        final yaml = loadYaml(pubspec.readAsStringSync()) as YamlMap;
        versions[package] = '${yaml['version']}';
      }
    }
    final hasPackages = Directory(p.join(repoRoot, 'packages')).existsSync();
    final pin =
        hasPackages || File(p.join(registryDir.path, pinFile)).existsSync()
        ? readPin(registryDir, problems)
        : null;
    if (pin != null) {
      checkPin(
        pin,
        repoRoot,
        [for (final h in hosts) h.id],
        snapshots.keys,
        problems,
      );
    }
    final inputs = SiteInputs._(
      repoRoot,
      hosts,
      claims,
      snapshots,
      versions,
      readEvidence(registryDir, problems),
      pin,
    );
    // A host a snapshot does not answer for would show as refused, and one
    // whose native build cannot be named would make every run there stale:
    // both are problems, not a page that says something else.
    for (final MapEntry(key: package, value: byVariant) in snapshots.entries) {
      if (byVariant.isEmpty) {
        problems.add(
          Problem(
            'snapshots/$package.json',
            '-',
            'answers for no variant; run the package\'s catalog test with '
                'UPDATE_GOLDENS=1',
          ),
        );
      }
      // Each variant answers for every host: one left out would show as
      // refused there.
      for (final MapEntry(key: variant, value: hostsOf) in byVariant.entries) {
        for (final host in hosts) {
          if (!hostsOf.containsKey(host.id)) {
            problems.add(
              Problem(
                'snapshots/$package.json',
                '$variant.${host.id}',
                'no answer for this host of hosts.yaml; run the package\'s '
                    'catalog test with UPDATE_GOLDENS=1',
              ),
            );
          }
        }
      }
    }
    final hook = File(
      p.join(repoRoot, 'packages', 'litertlm_dart', 'hook', 'build.dart'),
    );
    if (!hook.existsSync() &&
        Directory(p.join(repoRoot, 'packages')).existsSync()) {
      problems.add(
        Problem(
          p.relative(hook.path, from: repoRoot),
          '-',
          'missing: the native build of every host is named from it',
        ),
      );
    } else if (hook.existsSync()) {
      for (final host in hosts) {
        if (nativeKey(repoRoot, host.id, versions) == null) {
          problems.add(
            Problem(
              'hosts.yaml',
              host.id,
              isWebHost(host.id)
                  ? 'the build it runs cannot be named: the adapter or the '
                        'workspace litertlm_dart has no version, and the web '
                        'build is named by both; every run there would read '
                        'as stale'
                  : 'the native build it runs cannot be named from the hook: '
                        'every run there would read as stale',
            ),
          );
        }
      }
    }
    return inputs;
  }

  /// Why `registry.dart evidence` must not record a run on [host], or null.
  /// The engine version a run records is the workspace litertlm_dart's
  /// ([recordedVersions]): it must be the one its hook's native release is
  /// built on, or a run on a hook moved to a new engine before the version
  /// bump would count for the old line. `check` does not raise this (it
  /// refuses a moved hook only through checkPin, while the workspace version
  /// is the pinned one), so a native pull request whose version already
  /// differs from the pin stays green. A web run is judged by its exact
  /// build ([ranOnShippedLine]), so it is never refused here.
  String? evidenceRefusal(String host) {
    final ws = workspaceRuntime;
    if (ws == null || isWebHost(host)) return null;
    if (tagIsOnEngine(ws.tag, ws.version)) return null;
    return 'litertlm_dart ${ws.version} in the workspace, but its native '
        'release is ${ws.tag ?? 'not named'}: bump the version with the native '
        'build, before any device run';
  }

  final _pages = <String, List<String>?>{};

  /// The lines of [path] at [commit]; null when the commit is not in this
  /// checkout's history or does not have the file.
  List<String>? pageAt(String commit, String path) =>
      _pages.putIfAbsent('$commit:$path', () {
        final ancestor = Process.runSync('git', [
          'merge-base',
          '--is-ancestor',
          commit,
          'HEAD',
        ], workingDirectory: repoRoot);
        if (ancestor.exitCode != 0) return null;
        final show = Process.runSync('git', [
          'show',
          '$commit:$path',
        ], workingDirectory: repoRoot);
        if (show.exitCode != 0) return null;
        return const LineSplitter().convert(show.stdout as String);
      });

  /// A page's frontmatter title at [commit].
  String pageTitle(String commit, String path) {
    for (final line in pageAt(commit, path) ?? const <String>[]) {
      if (line.startsWith('title: ')) return line.substring(7).trim();
    }
    return p.basenameWithoutExtension(path);
  }
}

Object? _plain(Object? node) => switch (node) {
  YamlMap m => {for (final e in m.entries) e.key.toString(): _plain(e.value)},
  YamlList l => [for (final v in l) _plain(v)],
  _ => node,
};

/// Every variant id with its entry and variant, in registry order.
Map<String, (Entry, Map<String, Object?>)> variantsById(List<Entry> entries) =>
    {
      for (final e in entries)
        for (final v in (e.data['variants'] as List? ?? const []))
          if (v case final Map<String, Object?> variant)
            '${e.id}/${variant['slug']}': (e, variant),
    };

/// Problems with the claims: unknown variants, hosts or backends, a missing
/// source or issue, and a claim on a cell the package does not run. Also a
/// variant its package's snapshot does not answer for: its cells would read
/// refused.
void checkClaims(
  SiteInputs inputs,
  List<Entry> entries,
  List<Problem> problems,
) {
  final variants = variantsById(entries);
  final unanswered = <String>{};
  for (final MapEntry(key: id, value: (entry, variant)) in variants.entries) {
    final package = '${entry.data['package']}';
    final snapshot = inputs.snapshots[package];
    if (variant['withhold'] != null) continue;
    if (snapshot == null) {
      // No snapshot at all: every cell of the package would read refused.
      if (unanswered.add(package)) {
        problems.add(
          Problem(
            'snapshots/$package.json',
            '-',
            'missing: its cells would read refused. Run the package\'s '
                'catalog test with UPDATE_GOLDENS=1',
          ),
        );
      }
      continue;
    }
    if (!snapshot.containsKey(id)) {
      problems.add(
        Problem(
          'snapshots/$package.json',
          id,
          'no answer for this variant of the registry; its cells would read '
              'refused. Run the package\'s catalog test with UPDATE_GOLDENS=1',
        ),
      );
    }
  }
  final hostIds = {for (final h in inputs.hosts) h.id};
  for (final (i, c) in inputs.claims.indexed) {
    void error(String message) => problems.add(
      Problem('documented_claims.yaml', '[$i] ${c.what}', message),
    );
    if (c.status != 'documented' && c.status != 'broken') {
      error('status must be documented or broken');
    }
    if (_docSource.firstMatch(c.source) case final m?) {
      final (path, commit) = (m.group(1)!, m.group(2)!);
      final from = int.parse(m.group(3)!);
      final to = int.parse(m.group(4) ?? m.group(3)!);
      final lines = inputs.pageAt(commit, path);
      if (lines == null) {
        error('$path is not at $commit in this checkout\'s history');
      } else if (from > to) {
        error('the range $from-$to runs backwards');
      } else if (to > lines.length) {
        error('$path has ${lines.length} lines at $commit');
      }
    } else if (!_prSource.hasMatch(c.source)) {
      error(
        'the source is "PR #<n> ..." or '
        '"website/content/docs/<page>.md@<commit>:<line>[-<line>]"; quote it, '
        'since " #" starts a YAML comment',
      );
    }
    if (c.status == 'broken' &&
        (c.issue == null || !c.issue!.startsWith('https://'))) {
      error('a broken claim links its issue');
    }
    if (c.litertlmDart case final v? when !litertlmDartVersion.hasMatch(v)) {
      error('litertlm_dart: "$v" is not <major>.<minor>.<patch>[+N]');
    }
    for (final h in c.hosts) {
      if (!hostIds.contains(h)) error('unknown host "$h"');
    }
    for (final b in c.backends) {
      if (!backends.contains(b)) error('unknown backend "$b"');
    }
    for (final id in c.variants) {
      final found = variants[id];
      if (found == null) {
        error('no variant "$id"');
        continue;
      }
      final (entry, variant) = found;
      if (variant['withhold'] != null) {
        error('"$id" is withheld from the catalog; its cells say why');
        continue;
      }
      final runs = inputs.snapshots['${entry.data['package']}']?[id];
      if (runs == null) {
        error('"$id" is not in the package snapshot; run the catalog test');
        continue;
      }
      for (final h in c.hosts.where(hostIds.contains)) {
        for (final b in c.backends.where(backends.contains)) {
          if (!(runs[h] ?? const []).contains(b)) {
            error('the package does not run "$id" on $h $b');
          }
        }
      }
    }
  }
}

/// The status of every cell of every variant: variant id → host → backend.
Map<String, Map<String, Map<String, Cell>>> cells(
  SiteInputs inputs,
  List<Entry> entries,
) {
  final claimed = <(String, String, String), Claim>{};
  for (final c in inputs.claims) {
    for (final v in c.variants) {
      for (final h in c.hosts) {
        for (final b in c.backends) {
          claimed[(v, h, b)] = c;
        }
      }
    }
  }
  final out = <String, Map<String, Map<String, Cell>>>{};
  for (final MapEntry(key: id, value: (entry, v)) in variantsById(
    entries,
  ).entries) {
    final package = '${entry.data['package']}';
    final refusedBy = '$package ${inputs.versions[package] ?? ''}'.trim();
    final runs = inputs.snapshots[package]?[id] ?? const {};
    final withhold = v['withhold'] as Map<String, Object?>?;
    final withheldBackends =
        (v['withhold_backends'] as Map<String, Object?>?) ?? const {};
    final npu = v['npu'] as Map<String, Object?>?;
    final web = v['web_bundle'] == true;
    final natural = npu == null ? null : _vendorHosts[npu['vendor']];
    final row = <String, Map<String, Cell>>{};
    for (final host in inputs.hosts) {
      final h = host.id;
      final hostCells = <String, Cell>{};
      for (final b in backends) {
        Cell? cell;
        if (withhold != null) {
          // Withheld: every cell the build would run on says why.
          final wouldRun = npu != null
              ? b == 'npu' && (natural?.contains(h) ?? false)
              : web
              ? h == 'web' && b == 'gpu'
              : h != 'web' &&
                    (b != 'npu' || _onDeviceCompileVendor.containsKey(h));
          if (wouldRun) {
            cell = Cell(
              'withheld',
              note: '${withhold['reason']}',
              issue: withhold['issue'] as String?,
            );
          }
        } else if ((runs[h] ?? const []).contains(b)) {
          final claim = claimed[(id, h, b)];
          cell = claim?.status == 'broken'
              ? Cell(
                  'broken',
                  source: claim!.source,
                  note: claim.what,
                  issue: claim.issue,
                )
              : _proven(inputs, id, package, h, b) ??
                    (claim == null
                        ? const Cell('untested')
                        : Cell(claim.status, source: claim.source));
          // A generic build on the NPU: the vendor that compiles it on the
          // device there.
          if (npu == null && !web && b == 'npu' && cell.status != 'broken') {
            if (_onDeviceCompileNote[_onDeviceCompileVendor[h]]
                case final note?) {
              cell = _withNote(cell, note);
            }
          }
        } else if (withheldBackends[b] case final Map<String, Object?> w
            when h != 'web' &&
                // An NPU build is broken on its vendor's NPU only; elsewhere,
                // and on another backend, it is a combination that does not
                // exist.
                (npu == null ||
                    (b == 'npu' && (natural?.contains(h) ?? false)))) {
          cell = Cell(
            'broken',
            note: '${w['reason']}',
            issue: w['issue'] as String?,
          );
        } else if (npu != null) {
          if (b == 'npu' && (natural?.contains(h) ?? false)) {
            cell = Cell('refused', refusedBy: refusedBy);
          }
        } else if (!web && h != 'web' && b != 'npu') {
          cell = Cell('refused', refusedBy: refusedBy);
        }
        if (cell != null) hostCells[b] = cell;
      }
      if (hostCells.isNotEmpty) row[h] = hostCells;
    }
    out[id] = row;
  }
  return out;
}

/// The cell's status from recorded runs: verified when a run passed on the
/// litertlm_dart compatibility line the packages on pub.dev run on [host]
/// ([ranOnShippedLine]), whichever version of the variant's own package it
/// ran with, stale when every such run predates that. Null when nothing was
/// recorded.
Cell? _proven(
  SiteInputs inputs,
  String id,
  String package,
  String host,
  String backend,
) {
  final passed = [
    for (final run in inputs.evidence)
      if (run.host == host && (run.cells[id]?.containsKey(backend) ?? false))
        run,
  ]..sort((a, b) => b.date.compareTo(a.date));
  if (passed.isEmpty) return null;
  bool current(EvidenceRun run) => countsFor(inputs, run, package);
  final run = passed.firstWhere(current, orElse: () => passed.first);
  return Cell(
    current(run) ? 'verified' : 'stale',
    source: 'evidence/${run.file}',
    note: runNote(inputs, run, package),
    log: run.logUrl,
  );
}

/// Whether [run] verifies a cell of [package]: it ran on the engine line
/// pub.dev ships ([ranOnShippedLine]). Evidence holds within one engine
/// line: a minor move of [package] itself (an adapter 1.23 to 1.24) leaves
/// its cells verified; what such a release changes is its release review's
/// to judge, as for a rebuild on the line. On the web [ranOnShippedLine]
/// keeps the exact build ([webBuildKey]), the adapter's version included.
bool countsFor(SiteInputs inputs, EvidenceRun run, String package) =>
    ranOnShippedLine(inputs, run);

/// Whether [run] ran on the litertlm_dart compatibility line the packages on
/// pub.dev run on its host. A native run that recorded litertlm_dart holds
/// for every later or equal release on the same line ([compatibilityLine],
/// major.minor: 0.20.1+1 for 0.20.2), whichever archive bytes each
/// bundles; which cells a release on the line really changes, and so must
/// run again, is decided in its release review, not here (`release-check`
/// lists the candidates: ON OTHER BYTES, ON OTHER ENGINE). A run on a
/// release newer than the shipped one (0.20.2 for 0.20.1+1, `+N` compared
/// as pub does) does not count: what pub.dev ships never ran it. A version
/// on no line (`0.21.0-dev.1`), on either side, counts as no recorded
/// version. A run that recorded none (an older
/// schema) holds only on the archive pub.dev ships ([SiteInputs.natives]),
/// and so does a web run, on its exact build ([webBuildKey]: the adapter and
/// the litertlm_dart an app resolves): the web runs `@litert-lm/core`, pinned
/// in litertlm_dart, and the adapter's LiteRT.js, not the native engine.
/// The one rule the site and `release-check` judge evidence by.
bool ranOnShippedLine(SiteInputs inputs, EvidenceRun run) {
  final runtime = run.packages['litertlm_dart'];
  final shipped = inputs.pin?.litertlmDart ?? inputs.workspaceRuntime?.version;
  final line = runtime == null ? null : compatibilityLine(runtime);
  if (line == null ||
      shipped == null ||
      compatibilityLine(shipped) == null ||
      isWebHost(run.host)) {
    return run.native == inputs.natives[run.host];
  }
  return line == compatibilityLine(shipped) &&
      Version.parse(runtime!) <= Version.parse(shipped);
}

/// What a cell's note says a [run] ran: its device and date, then the
/// runtime it ran on — the run's litertlm_dart and the native release whose
/// archive it ran, when the run recorded litertlm_dart — else [package] at
/// the version the run recorded. A native build no release names (pub.dev's
/// or the workspace's) is left out rather than guessed.
String runNote(SiteInputs inputs, EvidenceRun run, String package) {
  final runtime = run.packages['litertlm_dart'];
  if (runtime == null) {
    return '${run.device}, ${run.date}, $package ${run.packages[package]}';
  }
  // The web is judged by its exact build (ranOnShippedLine): name both.
  if (isWebHost(run.host)) {
    return '${run.device}, ${run.date}, $package ${run.packages[package]}, '
        'litertlm_dart $runtime';
  }
  final pin = inputs.pin;
  final workspace = inputs.workspaceRuntime;
  final tag = pin != null && pin.nativeFor(run.host) == run.native
      ? pin.nativeRelease
      : workspace != null && workspace.archives[run.host] == run.native
      ? workspace.tag
      : null;
  return '${run.device}, ${run.date}, litertlm_dart $runtime'
      '${tag == null ? '' : ', $tag'}';
}

/// Problems with the recorded runs: an unknown host, a variant that does not
/// exist or is withheld, a cell the package's snapshot does not run, or a
/// cell a broken claim says fails.
///
/// [runs] defaults to the recorded ones; `registry.dart evidence` passes the
/// run it is about to write.
void checkEvidence(
  SiteInputs inputs,
  List<Entry> entries,
  List<Problem> problems, {
  List<EvidenceRun>? runs,
}) {
  final variants = variantsById(entries);
  final hostIds = {for (final h in inputs.hosts) h.id};
  final broken = <(String, String, String), List<String?>>{};
  for (final c in inputs.claims) {
    if (c.status != 'broken') continue;
    for (final v in c.variants) {
      for (final h in c.hosts) {
        for (final b in c.backends) {
          (broken[(v, h, b)] ??= []).add(c.litertlmDart);
        }
      }
    }
  }
  for (final run in runs ?? inputs.evidence) {
    _checkRun(inputs, variants, hostIds, broken, run, problems);
  }
}

/// [checkEvidence] for one run.
void _checkRun(
  SiteInputs inputs,
  Map<String, (Entry, Map<String, Object?>)> variants,
  Set<String> hostIds,
  Map<(String, String, String), List<String?>> broken,
  EvidenceRun run,
  List<Problem> problems,
) {
  void error(String m) => problems.add(Problem('evidence/${run.file}', '-', m));
  if (!hostIds.contains(run.host)) {
    error('unknown host "${run.host}"');
    return;
  }
  // Checked here, not when the file is read: `evidence` checks the run it is
  // about to write through this too, so a workspace on a version the site
  // cannot compare is refused before a file exists.
  if (run.packages['litertlm_dart'] case final v?
      when !litertlmDartVersion.hasMatch(v)) {
    error('packages.litertlm_dart: "$v" is not <major>.<minor>.<patch>[+N]');
  }
  for (final MapEntry(key: id, value: byBackend) in run.cells.entries) {
    final found = variants[id];
    if (found == null) {
      error('no variant "$id"');
      continue;
    }
    final (entry, variant) = found;
    if (variant['withhold'] != null) {
      error('"$id" is withheld from the catalog');
      continue;
    }
    final runs = inputs.snapshots['${entry.data['package']}']?[id] ?? const {};
    final target = variant['npu'] as Map<String, Object?>?;
    final vendor = run.npuVendors[id];
    if (byBackend.containsKey('npu') &&
        (runs[run.host] ?? const []).contains('npu')) {
      if (target == null && vendor == null) {
        error(
          '"$id" passed on ${run.host} npu, a generic build, but the run '
          'names no npu_vendor for it',
        );
      } else if (target == null && vendor != _onDeviceCompileVendor[run.host]) {
        error(
          '"$id" passed on ${run.host} npu on $vendor, which does not compile '
          'a generic build on the device there',
        );
      } else if (target != null &&
          vendor != null &&
          vendor != target['vendor']) {
        error('"$id" is built for ${target['vendor']}, the run names $vendor');
      }
    }
    for (final b in byBackend.keys) {
      if (!(runs[run.host] ?? const []).contains(b)) {
        error('the package does not run "$id" on ${run.host} $b');
      } else if (broken[(id, run.host, b)] case final claims?
          when !claims.every((c) => _supersedes(c, run))) {
        error(
          '"$id" passed on ${run.host} $b, which documented_claims.yaml '
          'says is broken; settle which is right',
        );
      }
    }
  }
}

/// Whether a broken claim made on litertlm_dart [claim] supersedes [run]: a
/// native run that recorded an earlier release of the claim's compatibility
/// line. The claim reports what that line does now; the run, what it did
/// before. A claim with no version, a web run, a run on the claim's release
/// or a newer one, or another line keeps the conflict.
bool _supersedes(String? claim, EvidenceRun run) {
  final ran = run.packages['litertlm_dart'];
  if (claim == null || ran == null || isWebHost(run.host)) return false;
  final line = compatibilityLine(claim);
  if (line == null || line != compatibilityLine(ran)) return false;
  return Version.parse(ran) < Version.parse(claim);
}

/// website/web/models.json.
String modelsJson(SiteInputs inputs, List<Entry> entries) {
  final all = cells(inputs, entries);
  Map<String, Object?> artifact(Map<String, Object?> a) => {
    'repo': a['repo'],
    'revision': a['revision'],
    'path': a['path'],
    'sha256': a['sha256'],
    'size': a['size'],
    'url': _url(a),
    if (a['gated'] != null) 'gated': a['gated'],
  };
  final json = {
    // 2: `target` and `user_define` replaced `npu`.
    'schema_version': 2,
    'packages': {
      for (final MapEntry(:key, :value) in inputs.shipped.entries) key: value,
    },
    if (inputs.pin != null) 'native_release': inputs.pin!.nativeRelease,
    'hosts': [
      for (final h in inputs.hosts) {'id': h.id, 'label': h.label},
    ],
    'statuses': _legend.map((k, v) => MapEntry(k, v.$2)),
    'models': [
      for (final e in entries)
        {
          'id': e.id,
          'kind': e.data['kind'],
          'package': e.data['package'],
          'display_name': e.data['display_name'],
          'family': e.data['family'],
          'arch_class': e.data['arch_class'],
          'license': e.data['license'],
          'license_url': e.data['license_url'],
          'variants': [
            for (final v
                in (e.data['variants']! as List).cast<Map<String, Object?>>())
              {
                'id': '${e.id}/${v['slug']}',
                'slug': v['slug'],
                if (v['file'] case final Map<String, Object?> f)
                  'file': artifact(f),
                if (v['tokenizer'] case final Map<String, Object?> t)
                  'tokenizer': artifact(t),
                if (v['files'] case final List files)
                  'files': [
                    for (final f in files.cast<Map<String, Object?>>())
                      artifact(f),
                  ],
                'target': targetOf(v),
                if (userDefineOf(v) case final define?) 'user_define': define,
                if (v['web_bundle'] == true) 'web_bundle': true,
                if (v['fixed_max_tokens'] != null)
                  'fixed_max_tokens': v['fixed_max_tokens'],
                'cells': {
                  for (final MapEntry(key: h, value: byBackend)
                      in all['${e.id}/${v['slug']}']!.entries)
                    h: {
                      for (final MapEntry(key: b, value: c)
                          in byBackend.entries)
                        b: c.toJson(),
                    },
                },
              },
          ],
        },
    ],
  };
  return '${const JsonEncoder.withIndent(' ').convert(json)}\n';
}

String _url(Map<String, Object?> a) =>
    'https://huggingface.co/${a['repo']}/resolve/${a['revision']}/'
    '${'${a['path']}'.split('/').map(Uri.encodeComponent).join('/')}';

/// Status → (mark, meaning).
const _legend = {
  'verified': (
    '✅',
    'Passed on that host and backend on the litertlm_dart compatibility line (major.minor) of the packages on pub.dev (on the web, the adapter and litertlm_dart versions)',
  ),
  'stale': (
    '🕓',
    'Passed there on another litertlm_dart line, native build or package version (on the web, another adapter or litertlm_dart version); not run on the one on pub.dev',
  ),
  'documented': (
    '📝',
    'Documented as working; not yet re-run with a recorded log',
  ),
  'untested': ('⚪', 'The package runs it there; nobody has recorded a run'),
  'refused': ('⛔', 'This version of the package does not run it there'),
  'withheld': ('⏸️', 'Left out of the catalog; the note says why'),
  'broken': ('❌', 'Known not to work there; see the issue'),
};

const _kindTitles = {
  'llm': 'Language models',
  'embedder': 'Embedding models',
  'stt': 'Speech to text',
  'tts': 'Text to speech',
};

/// Status → its glyph in the Status filter; the pills draw the same glyphs
/// from the stylesheet (website/lib/registry/registry_styles.dart).
const _glyph = {
  'verified': '✓',
  'stale': '◷',
  'documented': '✎',
  'untested': '○',
  'withheld': '‖',
  'broken': '✕',
  'refused': '–',
};

/// What a model can do, in the order of the page's "Can do" filter.
const _capabilities = {
  'text': 'Text',
  'vision': 'Vision',
  'audio': 'Audio',
  'tools': 'Tools',
  'thinking': 'Thinking',
  'embedding': 'Embedding',
  'speech': 'Speech',
};

const _vendorNames = {
  'qualcomm': 'Qualcomm',
  'google-tensor': 'Google Tensor',
  'mediatek': 'MediaTek',
  'intel': 'Intel',
};

/// What variant [v] of [e] can do: an LLM's capabilities (a variant may
/// override them), an embedder's modalities, or speech.
List<String> _capabilitiesOf(Entry e, Map<String, Object?> v) {
  final out = <String>{};
  switch (e.data['kind']) {
    case 'llm':
      final c = {
        ...?(e.data['capabilities'] as Map?)?.cast<String, Object?>(),
        ...?(v['capabilities'] as Map?)?.cast<String, Object?>(),
      };
      out.add('text');
      if (c['image'] == true) out.add('vision');
      if (c['audio'] == true) out.add('audio');
      if (c['function_calls'] == true) out.add('tools');
      if (c['thinking'] == true) out.add('thinking');
    case 'embedder':
      final modalities = (e.data['modalities'] as List?) ?? const [];
      out.add('embedding');
      if (modalities.contains('text')) out.add('text');
      if (modalities.contains('image')) out.add('vision');
      if (modalities.contains('audio')) out.add('audio');
    default:
      out.add('speech');
  }
  return [
    for (final c in _capabilities.keys)
      if (out.contains(c)) c,
  ];
}

/// The line that installs variant [slug] of [e] from its package's catalog.
///
/// [userDefine], the build's [offeredUserDefine], goes in a trailing comment,
/// so the copied line carries it.
String installSnippet(Entry e, String slug, {String? userDefine}) {
  final ref = '${dartMemberName(e.id)}.${dartMemberName(slug)}';
  final needs = switch (userDefine) {
    final define? => ' // ${needsUserDefine(define, code: false)}',
    null => '',
  };
  return '${_installCall(e, ref)}$needs';
}

/// The `litertlm_dart` user_define the site tells an app to set for [v]:
/// its [userDefineOf], for a build that is offered (not withheld) and runs
/// somewhere ([byHost], its cells, has one that is not refused). A build
/// refused everywhere needs nothing.
String? offeredUserDefine(
  Map<String, Object?> v,
  Map<String, Map<String, Cell>> byHost,
) {
  if (v['withhold'] != null) return null;
  final runs = byHost.values.any(
    (byBackend) => byBackend.values.any((c) => c.status != 'refused'),
  );
  return runs ? userDefineOf(v) : null;
}

String _installCall(Entry e, String ref) {
  return switch (e.data['kind']) {
    'llm' =>
      'await FlutterEdgeAi.installModelFromCatalog(LiteRtLmModels.$ref).install();',
    'embedder' =>
      'await FlutterEdgeAi.installEmbedder().fromCatalog('
          '${e.data['package'] == 'flutter_edge_ai_mediapipe' ? 'MediaPipeEmbedders' : 'LiteRtEmbedders'}'
          '.$ref).install();',
    'stt' =>
      'await FlutterEdgeAi.installStt().fromCatalog(LiteRtSpeechModels.$ref).install();',
    _ =>
      'await FlutterEdgeAi.installTts().fromCatalog(LiteRtSpeechModels.$ref).install();',
  };
}

/// [needsUserDefine] as HTML: the define in `<code>`.
String _needsHtml(String define) => _h(
  needsUserDefine(define),
).replaceFirstMapped(RegExp('`([^`]*)`'), (m) => '<code>${m[1]}</code>');

/// [text] escaped for HTML text and double-quoted attribute values.
String _h(Object? text) => '$text'
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');

/// A status pill: the backend (or the status itself). The stylesheet
/// draws the status glyph beside the colour, so the page reads without
/// colour; a backend pill spells the status out for screen readers.
String _pill(String status, [String? backend]) => backend == null
    ? '<span class="rg-p rg-$status">$status</span>'
    : '<span class="rg-p rg-$status">${backend.toUpperCase()}<i> $status</i></span>';

/// website/content/docs/registry.md.
///
/// The page is one HTML block, rendered on the server: every model, build
/// and cell is in it, so it reads in full without JavaScript. The
/// `RegistryFilters` island (website/lib/registry/) only shows the toolbar,
/// which starts `hidden`, and hides what a search or a filter leaves out.
/// The block has no blank line: one would end markdown's HTML block.
String registryPage(SiteInputs inputs, List<Entry> entries) {
  final all = cells(inputs, entries);
  final counts = {for (final s in _rank) s: 0};
  var builds = 0;
  for (final byHost in all.values) {
    builds++;
    for (final byBackend in byHost.values) {
      for (final c in byBackend.values) {
        counts[c.status] = counts[c.status]! + 1;
      }
    }
  }
  final html = <String>[];
  void w(String line) => html.add(line);

  final pinned = [
    for (final MapEntry(:key, :value) in inputs.shipped.entries)
      '<code>${_h(key)}</code> ${_h(value)}',
  ].join(', ');
  // The platform columns of the matrices and the build rows: one per host.
  w('<div class="rg" style="--rg-hosts: ${inputs.hosts.length}">');
  w(
    '<p class="rg-lead">Install any build by name, with no URL to copy. '
    'The same data is in <a href="/models.json">models.json</a>.</p>',
  );
  w(
    '<p class="rg-stats"><span><b>${entries.length}</b> models</span>'
    '<span><b>$builds</b> builds</span>'
    // Statuses are per platform and backend, not per build.
    '<span><b>${counts['verified']}</b> verified cells</span>'
    '<span><b>${counts['documented']}</b> documented cells</span>'
    '<span class="rg-pin">As on pub.dev: $pinned'
    '${inputs.pin == null ? '' : ' · <code>${_h(inputs.pin!.nativeRelease)}</code>'}'
    '</span></p>',
  );
  // The toolbar: hidden until the island shows it.
  String chips(String group, Iterable<(String, String)> items) => [
    for (final (value, label) in items)
      '<button type="button" class="rg-chip" data-group="$group" '
          'data-value="${_h(value)}" aria-pressed="false">$label</button>',
  ].join();
  w('<div class="rg-toolbar" id="rg-toolbar" hidden>');
  w(
    '<div class="rg-search"><input id="rg-q" type="search" '
    'placeholder="Search models, families, files (gemma, sm8750, whisper…)" '
    'aria-label="Search models, families and files">'
    '<span class="rg-count" id="rg-count" aria-live="polite"></span>'
    '<button type="button" class="rg-ftoggle" id="rg-ftoggle" '
    'aria-expanded="false" aria-controls="rg-filters">Filters</button></div>',
  );
  w('<div class="rg-filters" id="rg-filters">');
  w(
    '<div class="rg-fg"><span class="rg-fl">Platform</span>'
    '${chips('host', [for (final h in inputs.hosts) (h.id, _h(h.label))])}</div>',
  );
  w(
    '<div class="rg-fg"><span class="rg-fl">Backend</span>'
    '${chips('backend', [for (final b in backends) (b, b.toUpperCase())])}</div>',
  );
  w(
    '<div class="rg-fg"><span class="rg-fl">Can do</span>'
    '${chips('cap', [for (final MapEntry(:key, :value) in _capabilities.entries) (key, value)])}</div>',
  );
  w(
    '<div class="rg-fg"><span class="rg-fl">Status</span>'
    '${chips('status', [for (final s in _rank) (s, '${_glyph[s]} $s')])}</div>',
  );
  w('</div>');
  w(
    '<button type="button" class="rg-reset" id="rg-reset" hidden>Clear filters</button>',
  );
  w('</div>');
  w('<RegistryFilters></RegistryFilters>');
  // The legend.
  w(
    '<details class="rg-legend"><summary><span class="rg-lp">'
    '${[for (final s in _rank) _pill(s)].join()}</span>'
    '<span class="rg-lq">What they mean</span></summary><dl>',
  );
  for (final s in _rank) {
    w('<div><dt>${_pill(s)}</dt><dd>${_h(_legend[s]!.$2)}</dd></div>');
  }
  w(
    '</dl><p>No pill: the combination does not exist (a build compiled for '
    'one NPU on another platform, a web export on a phone, a native build on '
    'the web).</p></details>',
  );
  w(
    '<p class="rg-empty" id="rg-empty" hidden>No build matches. '
    '<button type="button" class="rg-linkbtn" data-reset>Clear filters</button></p>',
  );
  for (final MapEntry(key: kind, value: title) in _kindTitles.entries) {
    final models = [
      for (final e in entries)
        if (e.data['kind'] == kind) e,
    ];
    if (models.isEmpty) continue;
    // The heading ids are the ones the markdown headings had.
    final sectionId = title.toLowerCase().replaceAll(' ', '-');
    w('<section class="rg-kind" data-kind="$kind">');
    w(
      '<h2 id="$sectionId">$title</h2>'
      '<p class="rg-kcount">${models.length} '
      'model${models.length == 1 ? '' : 's'}</p>',
    );
    for (final e in models) {
      _modelCard(w, inputs, e, all);
    }
    w('</section>');
  }
  w('</div>');
  return [
    '---',
    'title: Model Registry',
    'description: Every LiteRT model build flutter_edge_ai runs, pinned to '
        'its Hugging Face commit, with where it runs and how that is known.',
    'meta:',
    '  - property: og:image',
    '    content: https://flutteredge.ai/images/og-image.png',
    '---',
    '',
    '<!-- GENERATED by tool/model_registry from model_registry/. Do not '
        'edit: change the registry and generate again. -->',
    '',
    ...html,
    '',
  ].join('\n');
}

void _modelCard(
  void Function(String) w,
  SiteInputs inputs,
  Entry e,
  Map<String, Map<String, Map<String, Cell>>> all,
) {
  final variants = (e.data['variants']! as List).cast<Map<String, Object?>>();
  List<Map<String, Object?>> filesOf(Map<String, Object?> v) =>
      v['files'] != null
      ? (v['files']! as List).cast<Map<String, Object?>>()
      : [v['file']! as Map<String, Object?>];
  int sizeOf(Map<String, Object?> v) =>
      filesOf(v).fold(0, (s, f) => s + (f['size']! as int));
  final caps = <String>{for (final v in variants) ..._capabilitiesOf(e, v)};
  final modelCaps = [
    for (final c in _capabilities.keys)
      if (caps.contains(c)) c,
  ];
  final offered = [
    for (final v in variants)
      if (v['withhold'] == null) sizeOf(v),
  ]..sort();
  final sizes = offered.isEmpty
      ? ''
      : offered.first == offered.last
      ? _size(offered.first)
      : '${_size(offered.first)} – ${_size(offered.last)}';
  final first = filesOf(variants.first).first;
  final search = [
    e.data['display_name'],
    e.id,
    e.data['family'],
    e.data['arch_class'],
  ].join(' ').toLowerCase();
  w(
    '<article class="rg-model" data-caps="${modelCaps.join(' ')}" '
    'data-search="${_h(search)}">',
  );
  // The heading carries the registry id, which the models page links to;
  // the markdown page this replaced also had the display name's heading
  // anchor, kept so links to it still land here.
  final legacy = legacyAnchor('${e.data['display_name']}');
  w(
    '<header class="rg-mh"><div class="rg-mt">'
    '${legacy == e.id ? '' : '<span class="rg-alias" id="${_h(legacy)}"></span>'}'
    '<h3 id="${_h(e.id)}">${_h(e.data['display_name'])}</h3>'
    '<p class="rg-meta"><code>${_h(e.id)}</code>'
    '<span>${_h(e.data['family'])}</span>'
    '<a href="${_h(e.data['license_url'])}">${_h(e.data['license'])}</a>'
    '<a href="https://huggingface.co/${_h(first['repo'])}">Hugging Face ↗</a>'
    '${sizes.isEmpty ? '' : '<span>$sizes</span>'}</p></div>'
    '<p class="rg-caps">${[for (final c in modelCaps) '<span class="rg-cap">${_capabilities[c]}</span>'].join()}</p>'
    '</header>',
  );
  // The overview: per host and backend, the best status over the builds.
  w(
    '<div class="rg-matrix" role="table" aria-label="Best status of ${_h(e.data['display_name'])} per platform and backend">',
  );
  for (final host in inputs.hosts) {
    final pills = <String>[];
    for (final b in backends) {
      final statuses = [
        for (final v in variants)
          if (all['${e.id}/${v['slug']}']![host.id]?[b] case final c?) c.status,
      ];
      if (statuses.isEmpty) continue;
      statuses.sort((x, y) => _rank.indexOf(x) - _rank.indexOf(y));
      pills.add(_pill(statuses.first, b));
    }
    w(
      '<div class="rg-mc" role="row" data-host="${host.id}">'
      '<span class="rg-mhost" role="rowheader">${_h(host.label)}</span>'
      '<span class="rg-mp" role="cell">'
      '${pills.isEmpty ? '<span class="rg-none">—</span>' : pills.join()}'
      '</span></div>',
    );
  }
  w('</div>');
  w(
    '<div class="rg-builds"><div class="rg-bh">'
    '<span>${variants.length} build${variants.length == 1 ? '' : 's'} '
    '<span class="rg-shown"></span></span>'
    '<span class="rg-strip rg-strip-h" aria-hidden="true">'
    '${[for (final h in inputs.hosts) '<span data-host="${h.id}">${_h(h.label)}</span>'].join()}'
    '</span></div>',
  );
  for (final v in variants) {
    _buildRow(w, inputs, e, v, filesOf(v), sizeOf(v), all);
  }
  w('</div></article>');
}

void _buildRow(
  void Function(String) w,
  SiteInputs inputs,
  Entry e,
  Map<String, Object?> v,
  List<Map<String, Object?>> files,
  int size,
  Map<String, Map<String, Map<String, Cell>>> all,
) {
  final slug = v['slug']! as String;
  final byHost = all['${e.id}/$slug']!;
  final withheld = v['withhold'] != null;
  final tokens = [
    for (final MapEntry(key: h, value: byBackend) in byHost.entries)
      for (final MapEntry(key: b, value: c) in byBackend.entries)
        '$h:$b:${c.status}',
  ];
  final search = [
    slug,
    for (final f in files) ...[f['path'], f['repo']],
  ].join(' ').toLowerCase();
  final tags = <String>[
    if (v['npu'] case final Map npu)
      '<span class="rg-tag">NPU · ${_h(_vendorNames[npu['vendor']] ?? npu['vendor'])} '
          '${_h('${npu['soc']}'.replaceFirst('Tensor_', '').replaceAll('_', ' '))}</span>',
    if (v['gpu_artisan'] == true) '<span class="rg-tag">GPU_ARTISAN</span>',
    if (v['web_bundle'] == true) '<span class="rg-tag">Web export</span>',
    if (v['fixed_max_tokens'] != null)
      '<span class="rg-tag">context ${v['fixed_max_tokens']}</span>',
    if (withheld) '<span class="rg-tag rg-tag-w">withheld</span>',
    if (v['deprecated'] != null && !withheld)
      '<span class="rg-tag rg-tag-w">deprecated</span>',
  ];
  // The per-host strip: every backend of this build, in the header's
  // columns. A host with no cell stays blank.
  final statuses = {
    for (final byBackend in byHost.values)
      for (final c in byBackend.values) c.status,
  };
  final String strip;
  if (statuses.length == 1 && statuses.single == 'withheld') {
    strip =
        '<span class="rg-sc rg-sc-all">${_pill('withheld')}'
        '<span class="rg-dim">on every platform it would run on</span></span>';
  } else {
    strip = [
      for (final host in inputs.hosts)
        if (byHost[host.id] case final byBackend? when byBackend.isNotEmpty)
          '<span class="rg-sc" data-host="${host.id}">'
              '<span class="rg-sh">${_h(host.label)}</span>'
              '${[for (final b in backends)
                if (byBackend[b] case final c?) _pill(c.status, b)].join()}'
              '</span>'
        else
          '<span class="rg-sc rg-sc-empty" data-host="${host.id}"></span>',
    ].join();
  }
  w(
    '<details class="rg-v${withheld ? ' rg-v-w' : ''}" data-variant="${_h('${e.id}/$slug')}" '
    'data-cells="${tokens.join(' ')}" data-search="${_h(search)}" '
    'data-caps="${_capabilitiesOf(e, v).join(' ')}">'
    '<summary><span class="rg-vs"><span class="rg-slug">${_h(slug)}</span>'
    '<span class="rg-size">${_size(size)}</span>${tags.join()}</span>'
    '<span class="rg-strip">$strip</span></summary>',
  );
  w('<div class="rg-vb">');
  if (!withheld) {
    final snippet = _h(
      installSnippet(e, slug, userDefine: offeredUserDefine(v, byHost)),
    );
    w(
      '<div class="rg-snip"><code>$snippet</code>'
      '<button type="button" class="rg-copy" data-copy="$snippet" hidden>Copy</button></div>',
    );
  }
  w('<dl class="rg-facts">');
  final tokenizer = v['tokenizer'] as Map<String, Object?>?;
  // Every artifact with its own provenance: a bundle's files, and a
  // tokenizer, may come from other repositories and commits.
  for (final (role, f) in [
    for (final f in files) ('file', f),
    if (tokenizer != null) ('tokenizer', tokenizer),
  ]) {
    w(
      '<div><dt>$role</dt><dd><a href="https://huggingface.co/${_h(f['repo'])}'
      '/blob/${f['revision']}/${_h(f['path'])}">${_h(f['path'])}</a> '
      '<span class="rg-dim">${_artifactSize(f['size']! as int)}'
      '${f['gated'] != null ? ' · gated' : ''}</span>'
      '<span class="rg-prov"><a href="https://huggingface.co/${_h(f['repo'])}'
      '/tree/${f['revision']}">${_h(f['repo'])}</a> at '
      '<code>${f['revision']}</code></span>'
      '<span class="rg-prov">sha256 <code class="rg-hash">${f['sha256']}</code></span>'
      '</dd></div>',
    );
  }
  if (v['npu'] case final Map npu) {
    w(
      '<div><dt>NPU</dt><dd>${_h(_vendorNames[npu['vendor']] ?? npu['vendor'])}, '
      '<code>${_h(npu['soc'])}</code></dd></div>',
    );
  }
  if (v['gpu_artisan'] == true) {
    w(
      '<div><dt>GPU</dt><dd>GPU_ARTISAN: Google\'s prebuilt LiteRT-LM '
      'library, the GPU only</dd></div>',
    );
  }
  if (offeredUserDefine(v, byHost) case final define?) {
    w('<div><dt>setup</dt><dd>${_needsHtml(define)}</dd></div>');
  }
  if (v['fixed_max_tokens'] != null) {
    w(
      '<div><dt>context</dt><dd>${v['fixed_max_tokens']} tokens, '
      'compiled into the build</dd></div>',
    );
  }
  final refusedBy = {
    for (final byBackend in byHost.values)
      for (final c in byBackend.values)
        if (c.status == 'refused' && c.refusedBy != null) c.refusedBy!,
  };
  if (refusedBy.isNotEmpty) {
    w('<div><dt>refused by</dt><dd>${_h(refusedBy.join(', '))}</dd></div>');
  }
  w('</dl>');
  // What is known, by cell; one line for the cells that share it.
  final notes = <(String, String), List<String>>{};
  for (final host in inputs.hosts) {
    for (final b in backends) {
      final c = byHost[host.id]?[b];
      if (c == null ||
          (c.status == 'untested' && c.note == null) ||
          c.status == 'refused') {
        continue;
      }
      final text = [
        if (c.note != null) _h(c.note!.replaceFirst(RegExp(r'\.$'), '')),
        if (c.source != null) _sourceHtml(inputs, c.source!),
        if (c.log != null) '<a href="${_h(c.log)}">log</a>',
        if (c.issue != null) '<a href="${_h(c.issue)}">issue</a>',
      ].join(' · ');
      notes
          .putIfAbsent((c.status, text), () => [])
          .add('${host.label} ${b.toUpperCase()}');
    }
  }
  if (notes.isNotEmpty) {
    w('<ul class="rg-notes">');
    for (final MapEntry(key: (status, text), value: where) in notes.entries) {
      w(
        '<li>${_pill(status)}<span class="rg-where">${_h(where.join(', '))}</span>'
        '<span class="rg-nt">$text</span></li>',
      );
    }
    w('</ul>');
  }
  w('</div></details>');
}

/// A cell's source as HTML: a pull request, a docs line pinned to a commit,
/// or a recorded run.
String _sourceHtml(SiteInputs inputs, String source) {
  if (_prSource.firstMatch(source) case final pr?) {
    final n = pr.group(1);
    return '<a href="$_repoUrl/pull/$n">PR #$n</a>${_h(pr.group(2))}';
  }
  if (_docSource.firstMatch(source) case final doc?) {
    final (path, commit) = (doc.group(1)!, doc.group(2)!);
    final lines = doc.group(4) == null
        ? 'L${doc.group(3)}'
        : 'L${doc.group(3)}-L${doc.group(4)}';
    return 'the ${_h(inputs.pageTitle(commit, path))} page '
        '(<a href="$_repoUrl/blob/$commit/$path#$lines">at ${commit.substring(0, 7)}</a>)';
  }
  if (source.startsWith('evidence/')) {
    return '<a href="$_repoUrl/blob/main/model_registry/${_h(source)}">'
        '${_h(p.basename(source))}</a>';
  }
  return _h(source);
}

/// The id markdown gave a heading with [text] (package:markdown's
/// `generateAnchorHash`), which the registry page's model headings had.
String legacyAnchor(String text) => text
    .toLowerCase()
    .trim()
    .replaceAll(RegExp(r'[^a-z0-9 _-]'), '')
    .replaceAll(RegExp(r'\s'), '-');

/// An artifact's size; a config or a tokenizer is often under a megabyte.
String _artifactSize(int bytes) =>
    bytes >= 1000 * 1000 ? _size(bytes) : '${(bytes / 1e3).ceil()} KB';

String _size(int bytes) => bytes >= 1000 * 1000 * 1000
    ? '${(bytes / 1e9).toStringAsFixed(2)} GB'
    : '${(bytes / 1e6).round()} MB';

/// The marker pair that fences a generated block inside a hand-written page.
({String begin, String end}) _markers(String name) =>
    (begin: '<!-- registry:$name -->', end: '<!-- /registry:$name -->');

/// The pages that carry a generated block, and the block's name.
const _blocks = {'website/content/docs/models.md': 'llm-platforms'};

/// [doc] with the block [name] replaced by [block]; null when [doc] does not
/// have the markers, once each and in order.
String? spliceBlock(String doc, String name, String block) {
  final (:begin, :end) = _markers(name);
  final at = doc.indexOf(begin);
  final to = doc.indexOf(end);
  if (at < 0 ||
      to < at ||
      doc.indexOf(begin, at + 1) >= 0 ||
      doc.indexOf(end, to + 1) >= 0) {
    return null;
  }
  return '${doc.substring(0, at + begin.length)}\n\n$block\n'
      '${doc.substring(to)}';
}

/// Problems with the pages that carry a generated block: a missing page or
/// missing markers.
void checkBlocks(SiteInputs inputs, List<Problem> problems) {
  for (final MapEntry(key: path, value: name) in _blocks.entries) {
    final file = File(p.join(inputs.repoRoot, path));
    if (!file.existsSync()) {
      problems.add(Problem(path, '-', 'missing; it carries the $name block'));
    } else if (spliceBlock(file.readAsStringSync(), name, '') == null) {
      final (:begin, :end) = _markers(name);
      problems.add(
        Problem(path, '-', 'needs one "$begin" and, after it, one "$end"'),
      );
    }
  }
}

/// The best status first: a summary cell shows the best a model has.
const _rank = [
  'verified',
  'stale',
  'documented',
  'untested',
  'withheld',
  'broken',
  'refused',
];

/// The models page's platform table: one row per language model, and per
/// host the best status each backend has over the model's builds. A backend
/// that is only refused there is left out.
String llmPlatformsBlock(SiteInputs inputs, List<Entry> entries) {
  final all = cells(inputs, entries);
  final out = StringBuffer()
    ..writeln(
      '<!-- GENERATED by tool/model_registry from model_registry/. Edit the '
      'registry, not this table. -->',
    )
    ..writeln()
    ..writeln(
      '| Model | Size | ${inputs.hosts.map((h) => h.label).join(' | ')} '
      '| HF token |',
    )
    ..writeln('|---|---|${inputs.hosts.map((_) => ':---:').join('|')}|:---:|');
  for (final e in entries) {
    if (e.data['kind'] != 'llm') continue;
    final variants = (e.data['variants']! as List).cast<Map<String, Object?>>();
    final sizes = [
      for (final v in variants)
        if (v['npu'] == null && v['withhold'] == null)
          (v['file']! as Map<String, Object?>)['size']! as int,
    ]..sort();
    final size = sizes.isEmpty
        ? ''
        : sizes.first == sizes.last
        ? _size(sizes.first)
        : '${_size(sizes.first).split(' ').first}–${_size(sizes.last)}';
    final gated = variants.any(
      (v) => (v['file']! as Map<String, Object?>)['gated'] != null,
    );
    final row = StringBuffer(
      '| [${e.data['display_name']}](/docs/registry#${e.id}) '
      '| ${size.replaceAll(' ', '&nbsp;')} |',
    );
    for (final host in inputs.hosts) {
      final best = <String, String>{};
      for (final v in variants) {
        final byBackend = all['${e.id}/${v['slug']}']![host.id] ?? const {};
        for (final MapEntry(key: b, value: c) in byBackend.entries) {
          // A generic build's NPU there is another vendor's than an NPU
          // build's (NVIDIA's on-device compile, Intel's NPU on Windows
          // x64): its own column, never merged into one status.
          final key =
              b == 'npu' &&
                  v['npu'] == null &&
                  _onDeviceCompileVendor[host.id] != null
              ? _onDeviceCompileVendor[host.id]!
              : b;
          final was = best[key];
          if (was == null || _rank.indexOf(c.status) < _rank.indexOf(was)) {
            best[key] = c.status;
          }
        }
      }
      final parts = [
        for (final b in [...backends, ..._onDeviceCompileLabel.keys])
          if (best[b] case final status? when status != 'refused')
            '${_onDeviceCompileLabel[b] ?? b.toUpperCase()}'
                '&nbsp;${_legend[status]!.$1}',
      ];
      row.write(' ${parts.join(' ')} |');
    }
    row.write(' ${gated ? 'yes' : 'no'} |');
    out.writeln(row);
  }
  // The builds an app must opt into in its pubspec.
  final needs = [
    for (final e in entries)
      if (e.data['kind'] == 'llm')
        for (final v
            in (e.data['variants']! as List).cast<Map<String, Object?>>())
          if (offeredUserDefine(v, all['${e.id}/${v['slug']}']!)
              case final define?)
            '- [${e.data['display_name']}](/docs/registry#${e.id}) '
                '`${v['slug']}`: ${needsUserDefine(define)}',
  ];
  final onDevice = {
    for (final row in all.values)
      for (final MapEntry(key: host, value: byBackend) in row.entries)
        if (byBackend.containsKey('npu'))
          if (_onDeviceCompileVendor[host] case final vendor?) vendor,
  };
  if (onDevice.contains('nvidia')) {
    needs.add(
      '- Every generic build on the NVIDIA column (an NVIDIA RTX GPU through '
      'TensorRT-RTX, which compiles it on the device at its first load; '
      'Linux x64 and Windows x64): ${needsUserDefine('nvidia_npu')}',
    );
  }
  if (needs.isNotEmpty) {
    out
      ..writeln()
      ..writeln('Builds that need a `litertlm_dart` user_define:')
      ..writeln()
      ..writeAll(needs, '\n')
      ..writeln();
  }
  return out.toString().trimRight();
}

/// The website's generated files: the registry page, its data, and the
/// generated blocks of the hand-written pages.
List<({String path, String content})> generateSite(
  SiteInputs inputs,
  List<Entry> allEntries,
) {
  final entries = [
    for (final e in allEntries)
      if (!inputs.unreleased.contains('${e.data['package']}')) e,
  ];
  return [
    (path: 'website/web/models.json', content: modelsJson(inputs, entries)),
    (
      path: 'website/content/docs/registry.md',
      content: registryPage(inputs, entries),
    ),
    for (final MapEntry(key: path, value: name) in _blocks.entries)
      if (File(p.join(inputs.repoRoot, path)) case final file
          when file.existsSync())
        if (spliceBlock(
              file.readAsStringSync(),
              name,
              llmPlatformsBlock(inputs, entries),
            )
            case final content?)
          (path: path, content: content),
  ];
}
