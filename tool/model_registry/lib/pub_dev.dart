// What an app gets from pub.dev today: the catalog packages' published
// versions and the native build they bundle (model_registry/pub_dev.yaml).
//
// The site describes what a user installs, not the workspace: a cell is
// verified when a run passed on the compatibility line of the published
// litertlm_dart (its major.minor, e.g. 0.20.x; see `ranOnShippedLine`).
// flutter_edge_ai_litertlm depends on litertlm_dart (exactly up to 1.23.0,
// `^0.20.1+1` from 1.23.1), an app resolves the newest litertlm_dart that
// constraint allows, and litertlm_dart's hook names one native release and one
// archive per host, so the published adapter and the newest litertlm_dart it
// allows decide the native build. The pin is committed, so
// `generate` and `check` never reach the network; `registry.dart pin
// <package>` moves it in a release commit, and `registry.dart pub-check`
// (network, opt-in) compares it with what pub.dev serves.

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:yaml/yaml.dart';

import 'check.dart';

const pinFile = 'pub_dev.yaml';

/// The package that depends on litertlm_dart, and so the native build.
const adapterPackage = 'flutter_edge_ai_litertlm';

/// The LiteRT-LM runtime the adapter depends on. Not a catalog package: its
/// version is [PubDevPin.litertlmDart], and `pin litertlm_dart` moves it for
/// a release of litertlm_dart alone.
const runtimePackage = 'litertlm_dart';

/// The litertlm_dart constraint in [pubspec]'s dependencies, or null when it
/// is missing or not a version constraint.
VersionConstraint? litertlmDartConstraint(Map<Object?, Object?> pubspec) =>
    dependencyConstraint((pubspec['dependencies'] as Map?)?[runtimePackage]);

/// The version constraint of one pubspec dependency: its string, or the
/// `version` of a hosted map (`{hosted: ..., version: ...}` or a bare
/// `{version: ...}`). Null for any other form (a git, path or sdk map, even
/// with a `version`; a map without one) or one that does not parse.
VersionConstraint? dependencyConstraint(Object? dep) {
  final text = switch (dep) {
    final String s => s,
    final Map m
        when m['version'] is String &&
            !m.containsKey('git') &&
            !m.containsKey('path') &&
            !m.containsKey('sdk') =>
      m['version'] as String,
    _ => null,
  };
  if (text == null) return null;
  try {
    return VersionConstraint.parse(text);
  } on FormatException {
    return null;
  }
}

/// Whether [pubspec] lists litertlm_dart among its dependencies.
bool dependsOnLitertlmDart(Map<Object?, Object?> pubspec) =>
    (pubspec['dependencies'] as Map?)?.containsKey(runtimePackage) ?? false;

/// The LiteRT-LM archive each native host loads, as named in
/// packages/litertlm_dart/hook/build.dart. The speech package loads the same
/// libraries.
const hostArchives = {
  'android_arm64': 'litertlm-android_arm64.tar.gz',
  'ios_arm64': 'litertlm-ios_arm64.tar.gz',
  'macos_arm64': 'litertlm-macos_arm64.tar.gz',
  'windows_x64': 'litertlm-windows_x86_64.tar.gz',
  'linux_x64': 'litertlm-linux_x86_64.tar.gz',
  'linux_arm64': 'litertlm-linux_arm64.tar.gz',
};

final _sha256 = RegExp(r'^[0-9a-f]{64}$');

/// What a web run ran against: the adapter version and the litertlm_dart
/// version, whose web runtime and JavaScript pins ride with them.
String webBuildKey(String adapter, String litertlmDart) =>
    '$adapterPackage@$adapter+$runtimePackage@$litertlmDart';

/// A litertlm_dart version as its releases name them: the upstream
/// LiteRT-LM version, then `+N` for a later release on it.
final litertlmDartVersion = RegExp(r'^\d+\.\d+\.\d+(\+\d+)?$');

/// The upstream LiteRT-LM version a litertlm_dart [version] runs: the
/// version without its `+N` build suffix.
String engineVersion(String version) => version.split('+').first;

/// The compatibility line of a litertlm_dart [version]: its major.minor, the
/// upstream minor, not pub's caret range (`0.20` for 0.20.1+1 and 0.20.2).
/// No release on a line breaks its Dart API or what a published adapter
/// uses, so a native run on one release of the line holds for every other;
/// which cells a release really changes is the release review's decision.
/// Not the native tag's engine ([tagIsOnEngine]). Null for a version that is
/// not [litertlmDartVersion] (`0.21.0-dev.1`): it is on no line.
String? compatibilityLine(String version) =>
    litertlmDartVersion.hasMatch(version)
    ? engineVersion(version).split('.').take(2).join('.')
    : null;

/// Whether the native release [tag] is built on the engine litertlm_dart
/// [version] names: `native-v<engine>`, or a rebuild `native-v<engine>-<x>`
/// (`0.20.1+1` on `native-v0.20.1-a`).
bool tagIsOnEngine(String? tag, String version) =>
    tag != null &&
    RegExp(
      '^native-v${RegExp.escape(engineVersion(version))}(-[a-z])?\$',
    ).hasMatch(tag);

/// Host → archive sha256 named by a litertlm_dart hook's source.
Map<String, String> hookArchives(String hookSource) => {
  for (final MapEntry(key: host, value: archive) in hostArchives.entries)
    if (RegExp(
          "'${RegExp.escape(archive)}':\\s*'([0-9a-f]{64})'",
        ).firstMatch(hookSource)
        case final m?)
      host: m.group(1)!,
};

/// The native release tag a litertlm_dart native_release.dart names.
String? nativeReleaseTag(String source) => switch (RegExp(
  r"liteRtLmNativeVersion\s*=\s*'([^']+)'",
).firstMatch(source)) {
  final m? => 'native-v${m.group(1)}',
  null => null,
};

/// model_registry/pub_dev.yaml.
final class PubDevPin {
  PubDevPin({
    required this.packages,
    required this.litertlmDart,
    required this.nativeRelease,
    required this.archives,
    this.unreleasedCatalogs = const {},
  });

  /// Catalog package → its version on pub.dev.
  final Map<String, String> packages;

  /// Catalog packages whose catalog pub.dev does not ship yet: they have no
  /// pin and their models stay off the site. Declared by hand when a package
  /// first gets a catalog; `pin <package>` removes the package at its
  /// release.
  final Set<String> unreleasedCatalogs;

  /// The litertlm_dart version an app resolves with the published adapter:
  /// the newest on pub.dev its constraint allows.
  final String litertlmDart;

  /// That litertlm_dart's native release tag.
  final String nativeRelease;

  /// Host → the sha256 of the archive that litertlm_dart's hook downloads.
  final Map<String, String> archives;

  /// Host → the native build an app bundles there: the archive's sha256, or
  /// on the web [webBuildKey] of the adapter and litertlm_dart versions (the
  /// web runtime and its `@litert-lm/core` pin live in litertlm_dart, which
  /// the adapter no longer pins exactly).
  String? nativeFor(String host) => host == 'web'
      ? switch (packages[adapterPackage]) {
          final v? => webBuildKey(v, litertlmDart),
          null => null,
        }
      : archives[host];

  String toYaml() {
    final out = StringBuffer()
      ..writeln('# What an app that resolves the catalog packages from pub.dev')
      ..writeln('# bundles today. The site (registry.md, models.json) counts a')
      ..writeln('# run as verified only on this litertlm_dart compatibility')
      ..writeln('# line (its major.minor; on the web, this exact adapter and')
      ..writeln('# litertlm_dart). Written by')
      ..writeln('# `dart run bin/registry.dart pin')
      ..writeln('# <package>` in the release commit of that package; never by')
      ..writeln(
        '# hand. `dart run bin/registry.dart pub-check` compares it with',
      )
      ..writeln('# pub.dev. See README.md, "What pub.dev ships".')
      ..writeln('packages:');
    for (final k in packages.keys.toList()..sort()) {
      out.writeln('  $k: ${packages[k]}');
    }
    if (unreleasedCatalogs.isNotEmpty) {
      out
        ..writeln(
          '# A catalog package listed here has a catalog pub.dev does '
          'not ship yet: it has',
        )
        ..writeln(
          '# no pin and its models stay off the site. `pin <package>` '
          'removes it.',
        )
        ..writeln('unreleased_catalogs:');
      for (final k in unreleasedCatalogs.toList()..sort()) {
        out.writeln('  - $k');
      }
    }
    out
      ..writeln('litertlm_dart: $litertlmDart')
      ..writeln('native_release: $nativeRelease')
      ..writeln('archives:');
    for (final h in archives.keys.toList()..sort()) {
      out.writeln('  $h: ${archives[h]}');
    }
    return '$out';
  }
}

/// [pinFile] under [registryDir], or null with a problem.
PubDevPin? readPin(Directory registryDir, List<Problem> problems) {
  final file = File(p.join(registryDir.path, pinFile));
  void error(String where, String m) =>
      problems.add(Problem(pinFile, where, m));
  if (!file.existsSync()) {
    error('-', 'missing: the site judges evidence against it');
    return null;
  }
  final Object? raw;
  try {
    raw = loadYaml(file.readAsStringSync());
  } on YamlException catch (e) {
    error('-', 'not YAML: ${e.message}');
    return null;
  }
  if (raw is! YamlMap) {
    error('-', 'not a mapping');
    return null;
  }
  final YamlMap doc = raw;
  for (final k in doc.keys) {
    if (!const {
      'packages',
      'litertlm_dart',
      'native_release',
      'archives',
      'unreleased_catalogs',
    }.contains(k)) {
      error('$k', 'unknown key');
    }
  }
  Map<String, String>? strings(String name, {RegExp? values}) {
    final v = doc[name];
    if (v is! YamlMap || v.isEmpty) {
      error(name, 'a non-empty map');
      return null;
    }
    final out = <String, String>{};
    for (final MapEntry(:key, :value) in v.entries) {
      if (values != null && !values.hasMatch('$value')) {
        error('$name.$key', 'malformed "$value"');
      }
      out['$key'] = '$value';
    }
    return out;
  }

  final packages = strings('packages');
  final unreleasedRaw = doc['unreleased_catalogs'];
  final unreleased = <String>{};
  if (unreleasedRaw != null) {
    if (unreleasedRaw is! YamlList) {
      error('unreleased_catalogs', 'a list of package names');
    } else {
      for (final v in unreleasedRaw) {
        unreleased.add('$v');
      }
    }
  }
  final archives = strings('archives', values: _sha256);
  final litertlmDart = doc['litertlm_dart'];
  final tag = doc['native_release'];
  if (litertlmDart is! String || !litertlmDartVersion.hasMatch(litertlmDart)) {
    error('litertlm_dart', 'a version, <major>.<minor>.<patch>[+N]');
  }
  if (tag is! String || !tag.startsWith('native-v')) {
    error('native_release', 'a native-v<version> tag');
  }
  if (litertlmDart is String &&
      tag is String &&
      litertlmDartVersion.hasMatch(litertlmDart) &&
      !tagIsOnEngine(tag, litertlmDart)) {
    // litertlm_dart's version names the engine its native build runs: a pin
    // whose native build is another engine names runs by one they never had.
    error(
      'native_release',
      '$tag is not litertlm_dart $litertlmDart\'s engine',
    );
  }
  if (packages != null && !packages.containsKey(adapterPackage)) {
    error('packages', 'needs $adapterPackage: it pins the native build');
  }
  if (packages == null ||
      archives == null ||
      litertlmDart is! String ||
      !litertlmDartVersion.hasMatch(litertlmDart) ||
      tag is! String) {
    return null;
  }
  return PubDevPin(
    packages: packages,
    litertlmDart: litertlmDart,
    nativeRelease: tag,
    archives: archives,
    unreleasedCatalogs: unreleased,
  );
}

/// What the workspace's litertlm_dart names: its version, native tag and
/// archives. Null when the workspace has no litertlm_dart or its pubspec
/// names no version.
({String version, String? tag, Map<String, String> archives})?
workspaceLitertlmDart(String repoRoot) {
  final dir = p.join(repoRoot, 'packages', 'litertlm_dart');
  final pubspec = File(p.join(dir, 'pubspec.yaml'));
  final hook = File(p.join(dir, 'hook', 'build.dart'));
  if (!pubspec.existsSync() || !hook.existsSync()) return null;
  final release = File(
    p.join(dir, 'lib', 'src', 'runtime', 'native_release.dart'),
  );
  final version = (loadYaml(pubspec.readAsStringSync()) as YamlMap)['version'];
  if (version == null) return null;
  return (
    version: '$version',
    tag: release.existsSync()
        ? nativeReleaseTag(release.readAsStringSync())
        : null,
    archives: hookArchives(hook.readAsStringSync()),
  );
}

/// Problems with [pin] that need no network: a host it names no archive for,
/// a package with a catalog it leaves out, and, when the workspace's
/// litertlm_dart is the pinned version, any tag or archive that differs from
/// the workspace's (the hook moved without a version bump, or a hand edit).
void checkPin(
  PubDevPin pin,
  String repoRoot,
  Iterable<String> hosts,
  Iterable<String> catalogPackages,
  List<Problem> problems,
) {
  void error(String where, String m) =>
      problems.add(Problem(pinFile, where, m));
  for (final h in hosts) {
    if (pin.nativeFor(h) == null) {
      error(
        'archives',
        'no native build for host $h: every run there would '
            'read as stale',
      );
    }
  }
  for (final package in catalogPackages) {
    final pinned = pin.packages.containsKey(package);
    final unreleased = pin.unreleasedCatalogs.contains(package);
    if (!pinned && !unreleased) {
      error('packages', '$package ships a catalog and has no version here');
    }
    if (pinned && unreleased) {
      error(
        'unreleased_catalogs',
        '$package is pinned, so its catalog is released: remove it here',
      );
    }
  }
  for (final package in pin.unreleasedCatalogs) {
    if (!catalogPackages.contains(package)) {
      error('unreleased_catalogs', '$package has no catalog');
    }
  }
  final ws = workspaceLitertlmDart(repoRoot);
  if (ws == null || ws.version != pin.litertlmDart) return;
  if (ws.tag != pin.nativeRelease) {
    error(
      'native_release',
      '${pin.nativeRelease}, but litertlm_dart '
          '${ws.version} in the workspace names ${ws.tag}',
    );
  }
  for (final MapEntry(key: host, value: sha) in pin.archives.entries) {
    if (ws.archives[host] != sha) {
      error(
        'archives.$host',
        'differs from litertlm_dart ${ws.version}\'s '
            'hook (${ws.archives[host]})',
      );
    }
  }
}

/// The pin after a release of [package] at the workspace's version. For the
/// adapter, also the workspace's litertlm_dart and its native build; for
/// litertlm_dart released alone ([runtimePackage]), the same, refused unless
/// the workspace adapter is the pinned (published) one. Every pinned package
/// that depends on litertlm_dart must allow the workspace's version, else an
/// app with that package resolves another build. Throws [StateError] naming
/// what is wrong.
PubDevPin movePin(PubDevPin? pin, String repoRoot, String package) {
  if (package == runtimePackage) {
    if (pin == null) {
      throw StateError('no $pinFile yet: pin $adapterPackage first');
    }
    final pinned = pin.packages[adapterPackage];
    final workspace = _pubspec(repoRoot, adapterPackage)['version'];
    if (pinned == null || '$workspace' != pinned) {
      throw StateError(
        '$pinFile names $adapterPackage ${pinned ?? 'no version'}, the '
        'workspace has $workspace: its litertlm_dart constraint is not the '
        "published one's. Release and pin the adapter instead",
      );
    }
    return _withWorkspaceRuntime(
      pin.packages,
      repoRoot,
      pin.unreleasedCatalogs,
    );
  }
  final yaml = _pubspec(repoRoot, package);
  final packages = {...?pin?.packages, package: '${yaml['version']}'};
  // Pinning a package is its release: its catalog is no longer unreleased.
  final unreleased = {...?pin?.unreleasedCatalogs}..remove(package);
  if (package != adapterPackage) {
    if (pin == null) {
      throw StateError('no $pinFile yet: pin $adapterPackage first');
    }
    _checkRuntimeAllowed(packages, repoRoot, pin.litertlmDart);
    return PubDevPin(
      packages: packages,
      litertlmDart: pin.litertlmDart,
      nativeRelease: pin.nativeRelease,
      archives: pin.archives,
      unreleasedCatalogs: unreleased,
    );
  }
  return _withWorkspaceRuntime(packages, repoRoot, unreleased);
}

YamlMap _pubspec(String repoRoot, String package) {
  final file = File(p.join(repoRoot, 'packages', package, 'pubspec.yaml'));
  if (!file.existsSync()) throw StateError('no packages/$package');
  return loadYaml(file.readAsStringSync()) as YamlMap;
}

/// Throws unless every package of [packages] (name → pinned version) that
/// depends on litertlm_dart allows [version]. Read from the workspace, so
/// only a package whose workspace version is the pinned one is checked: an
/// unreleased constraint says nothing about what pub.dev serves (pub-check
/// asks pub.dev itself). The adapter must depend on litertlm_dart.
void _checkRuntimeAllowed(
  Map<String, String> packages,
  String repoRoot,
  String version,
) {
  for (final MapEntry(key: package, value: pinned) in packages.entries) {
    final yaml = _pubspec(repoRoot, package);
    if ('${yaml['version']}' != pinned) continue;
    if (package != adapterPackage && !dependsOnLitertlmDart(yaml)) continue;
    final constraint = litertlmDartConstraint(yaml);
    if (constraint == null) {
      throw StateError(
        '$package has no litertlm_dart version constraint '
        '(${(yaml['dependencies'] as Map?)?[runtimePackage]})',
      );
    }
    if (!constraint.allows(Version.parse(version))) {
      throw StateError(
        '$package $pinned allows litertlm_dart $constraint, not $version: '
        'an app with it would bundle another build. Release a $package '
        'that allows it, or a litertlm_dart it allows',
      );
    }
  }
}

/// [packages] with the workspace's litertlm_dart and its native build, which
/// every pinned package depending on litertlm_dart must allow.
PubDevPin _withWorkspaceRuntime(
  Map<String, String> packages,
  String repoRoot,
  Set<String> unreleased,
) {
  final ws = workspaceLitertlmDart(repoRoot);
  if (ws == null || ws.tag == null) {
    throw StateError(
      'the workspace has no litertlm_dart with a native release',
    );
  }
  if (!litertlmDartVersion.hasMatch(ws.version)) {
    throw StateError(
      'litertlm_dart "${ws.version}" in the workspace is not '
      '<major>.<minor>.<patch>[+N]',
    );
  }
  // The engine before the constraints: a hook moved without a version bump
  // is the cause a constraint error would only hint at.
  if (!tagIsOnEngine(ws.tag, ws.version)) {
    throw StateError(
      'litertlm_dart ${ws.version} names ${ws.tag}, another engine: bump its '
      'version with the native build',
    );
  }
  _checkRuntimeAllowed(packages, repoRoot, ws.version);
  return PubDevPin(
    packages: packages,
    litertlmDart: ws.version,
    nativeRelease: ws.tag!,
    archives: ws.archives,
    unreleasedCatalogs: unreleased,
  );
}

/// `pub-check`: [pin] against pub.dev. Returns the disagreements; empty when
/// every pinned package is pub.dev's latest, the newest litertlm_dart on
/// pub.dev (not retracted) that the latest adapter allows is the pinned one
/// and every other pinned package that depends on litertlm_dart leads to the
/// same one, and that litertlm_dart's published hook names the pinned tag and
/// archives.
Future<List<String>> pubCheck(
  PubDevPin pin, {
  Uri? base,
  Duration timeout = const Duration(minutes: 2),
}) async {
  final root = base ?? Uri.parse('https://pub.dev');
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
  Future<List<int>> get(Uri uri) async {
    final req = await client.getUrl(uri).timeout(timeout);
    final res = await req.close().timeout(timeout);
    final bytes = await res
        .fold<List<int>>([], (a, b) => a..addAll(b))
        .timeout(timeout);
    if (res.statusCode != 200) {
      throw HttpException('${res.statusCode} for $uri');
    }
    return bytes;
  }

  Future<Map<String, Object?>> json(String path) async =>
      jsonDecode(utf8.decode(await get(root.resolve(path))))
          as Map<String, Object?>;

  final out = <String>[];
  final constraints = <String, VersionConstraint>{};
  try {
    for (final MapEntry(key: package, value: version) in pin.packages.entries) {
      final latest =
          (await json('/api/packages/$package'))['latest']!
              as Map<String, Object?>;
      if (latest['version'] != version) {
        out.add('$package: pinned $version, pub.dev has ${latest['version']}');
      }
      final constraint = litertlmDartConstraint(
        (latest['pubspec'] as Map?) ?? const {},
      );
      if (package == adapterPackage && constraint == null) {
        out.add(
          '$package ${latest['version']} on pub.dev has no litertlm_dart '
          'version constraint',
        );
      }
      if (constraint != null) constraints[package] = constraint;
      // An app with [package] resolves the adapter [package] allows: when
      // that is not the pinned adapter, its litertlm_dart is another one.
      final adapterDep =
          ((latest['pubspec'] as Map?)?['dependencies']
              as Map?)?[adapterPackage];
      final pinnedAdapter = pin.packages[adapterPackage];
      if (package != adapterPackage &&
          adapterDep != null &&
          pinnedAdapter != null) {
        final allowed = dependencyConstraint(adapterDep);
        if (allowed == null || !allowed.allows(Version.parse(pinnedAdapter))) {
          out.add(
            '$package ${latest['version']} on pub.dev allows $adapterPackage '
            '$adapterDep, not the pinned $pinnedAdapter: an app with it '
            'resolves another adapter and litertlm_dart',
          );
        }
      }
    }
    if (!pin.packages.containsKey(adapterPackage)) {
      out.add('$pinFile names no $adapterPackage version');
    }
    if (constraints.containsKey(adapterPackage)) {
      final versions = [
        for (final v
            in (await json('/api/packages/$runtimePackage'))['versions']!
                as List)
          if ((v as Map)['retracted'] != true)
            Version.parse(v['version']! as String),
      ];
      Version? newest(VersionConstraint c) {
        final allowed = [...versions.where(c.allows)];
        return allowed.isEmpty ? null : Version.primary(allowed);
      }

      final adapterAlone = newest(constraints[adapterPackage]!);
      if ('$adapterAlone' != pin.litertlmDart) {
        out.add(
          '$adapterPackage on pub.dev allows litertlm_dart '
          '${constraints[adapterPackage]}, whose newest on pub.dev is '
          '${adapterAlone ?? 'no published version'}; the pin says '
          '${pin.litertlmDart}',
        );
      }
      for (final MapEntry(key: package, value: c) in constraints.entries) {
        if (package == adapterPackage) continue;
        final withIt = newest(c.intersect(constraints[adapterPackage]!));
        if ('$withIt' != '$adapterAlone') {
          out.add(
            'an app with $package resolves litertlm_dart '
            '${withIt ?? 'to nothing'} (it allows $c), one without it '
            '$adapterAlone: the pin can name one build only',
          );
        }
      }
    }
    final info = await json(
      '/api/packages/litertlm_dart/versions/'
      '${Uri.encodeComponent(pin.litertlmDart)}',
    );
    final files = untarGz(await get(Uri.parse(info['archive_url']! as String)));
    final hook = files['hook/build.dart'];
    final release = files['lib/src/runtime/native_release.dart'];
    if (hook == null || release == null) {
      out.add(
        'litertlm_dart ${pin.litertlmDart} on pub.dev has no hook or '
        'native_release.dart',
      );
    } else {
      final tag = nativeReleaseTag(utf8.decode(release));
      if (tag != pin.nativeRelease) {
        out.add(
          'litertlm_dart ${pin.litertlmDart} on pub.dev names $tag, '
          'the pin says ${pin.nativeRelease}',
        );
      }
      final archives = hookArchives(utf8.decode(hook));
      for (final host in {...archives.keys, ...pin.archives.keys}) {
        if (archives[host] != pin.archives[host]) {
          out.add(
            'archives.$host: pub.dev ${archives[host]}, the pin '
            '${pin.archives[host]}',
          );
        }
      }
    }
  } finally {
    client.close(force: true);
  }
  return out;
}

/// The regular files of a .tar.gz, by path.
Map<String, List<int>> untarGz(List<int> bytes) {
  final tar = gzip.decode(bytes);
  final out = <String, List<int>>{};
  var at = 0;
  while (at + 512 <= tar.length) {
    final header = tar.sublist(at, at + 512);
    if (header.every((b) => b == 0)) break;
    String field(int from, int len) {
      final raw = header.sublist(from, from + len);
      final end = raw.indexOf(0);
      return ascii.decode(end < 0 ? raw : raw.sublist(0, end)).trim();
    }

    var name = field(0, 100);
    final prefix = field(345, 155);
    if (prefix.isNotEmpty) name = '$prefix/$name';
    final size = int.parse(
      field(124, 12).isEmpty ? '0' : field(124, 12),
      radix: 8,
    );
    final type = header[156];
    at += 512;
    if (type == 0x30 || type == 0) {
      out[name.startsWith('./') ? name.substring(2) : name] = tar.sublist(
        at,
        at + size,
      );
    }
    at += (size + 511) ~/ 512 * 512;
  }
  return out;
}
