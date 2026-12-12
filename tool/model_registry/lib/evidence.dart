// Evidence: what a recorded run proved, and against which native build.
//
// An integration test that passed prints one line per check:
//
//   FEA_EVIDENCE v2 {"variant": "...", "host": "...", "backend": "...", "check": "..."}
//
// `backend` is the backend that ran the check's part of the model: the vision
// or audio encoder's own for a `vision` or `audio` check. A v1 line named the
// text model's backend for those too (a GPU run recorded GPU audio while the
// audio encoder ran on the CPU), so v1 lines are refused, and a schema 1 file
// counts no `vision` or `audio` check.
//
// (packages/flutter_edge_ai/example/integration_test/registry_evidence.dart).
// `registry.dart evidence` reads a run's log and writes one
// model_registry/evidence/<date>_<host>_<device>.json. A cell is verified
// while what the run ran is what the packages ship for that host (natively
// the litertlm_dart compatibility line, major.minor; on the web the adapter
// and litertlm_dart versions), and stale after it moves (site.dart,
// `ranOnShippedLine`).

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'check.dart';
import 'pub_dev.dart';

const evidencePrefix = 'FEA_EVIDENCE v2 ';

const _v1Prefix = 'FEA_EVIDENCE v1 ';

/// The checks a v1 line or a schema 1 file recorded under the text model's
/// backend instead of their encoder's.
const _towerChecks = {'vision', 'audio'};

/// How a web line names its build: the catalog URL, pinned to a Hugging Face
/// commit, that `installModelFromCatalog` installed. No file is hashed on the
/// web (the bytes live in the browser's storage, and a multi-GB hash there is
/// not practical), so a web line and a web run say so, and neither is
/// accepted for a native host, where the file's sha256 names the build.
const webFileCheck = 'catalog_url';

/// Whether [host] is the web, whose runs carry [webFileCheck].
bool isWebHost(String host) => host == 'web';

/// The NPU vendors an evidence line or file may name (`npu_vendor`), in the
/// registry's spelling. A generic build's NPU cell names one: it ran on a
/// vendor that compiles a generic build on the device (NVIDIA TensorRT-RTX);
/// an NPU build's vendor is its `target`, and a line for it needs none.
const knownNpuVendors = {
  'qualcomm',
  'google-tensor',
  'mediatek',
  'intel',
  'apple-core-ai',
  'nvidia',
};

/// The evidence file schema [runFromLines] writes.
const evidenceSchemaVersion = 2;

/// What a run of [host] ran against: the sha256 of the host's native archive
/// in the workspace's litertlm_dart hook, or on the web [webBuildKey] of the
/// adapter and litertlm_dart versions. Null when the hook does not
/// name an archive for [host]. The site judges runs against the published
/// build (pub_dev.dart), natively by its compatibility line when the run
/// recorded litertlm_dart.
String? nativeKey(String repoRoot, String host, Map<String, String> versions) {
  if (host == 'web') {
    final v = versions[adapterPackage];
    final lt = workspaceLitertlmDart(repoRoot)?.version;
    return v == null || lt == null ? null : webBuildKey(v, lt);
  }
  final hook = File(
    p.join(repoRoot, 'packages', 'litertlm_dart', 'hook', 'build.dart'),
  );
  if (!hook.existsSync()) return null;
  return hookArchives(hook.readAsStringSync())[host];
}

/// The local prebuilt directory litertlm_dart's hook would bundle on [host]
/// instead of the release archive, when it holds any file; else null. Such a
/// run did not run the archive [nativeKey] names, and the directory is
/// gitignored, so no uncommitted-code check sees it.
String? localPrebuiltFor(String repoRoot, String host) {
  final archive = hostArchives[host];
  if (archive == null) return null;
  final dirName = archive
      .replaceFirst('litertlm-', '')
      .replaceFirst('.tar.gz', '');
  final dir = Directory(
    p.join(
      repoRoot,
      'packages',
      'litertlm_dart',
      'native',
      'litert_lm',
      'prebuilt',
      dirName,
    ),
  );
  if (!dir.existsSync()) return null;
  return dir.listSync().whereType<File>().isEmpty ? null : dir.path;
}

/// One evidence file: a run on one host.
final class EvidenceRun {
  EvidenceRun({
    required this.file,
    required this.date,
    required this.host,
    required this.device,
    required this.commit,
    required this.packages,
    required this.native,
    required this.logSha256,
    required this.logUrl,
    this.logLocation,
    this.fileCheck,
    required this.cells,
    this.npuVendors = const {},
    this.schemaVersion = evidenceSchemaVersion,
  });

  /// 2, or 1 for a file written before vision and audio checks named their
  /// encoder's backend; [cells] of a schema 1 file hold no such check.
  final int schemaVersion;

  /// The file's name under evidence/.
  final String file;
  final String date;
  final String host;
  final String device;
  final String commit;

  /// Package → version at [commit].
  final Map<String, String> packages;

  /// [nativeKey] at [commit].
  final String native;
  final String? logSha256;
  final String? logUrl;

  /// Where an unavailable log is retained. Null when [logSha256] identifies
  /// the imported log bytes.
  final String? logLocation;

  /// [webFileCheck] for a web run, whose lines name no file hash; null for a
  /// native run, whose lines name the file by its sha256.
  final String? fileCheck;

  /// Variant id → backend → the checks that passed.
  final Map<String, Map<String, List<String>>> cells;

  /// Variant id → the NPU vendor its `npu` cell ran on, for
  /// the lines that named one (`npu_vendor`, [knownNpuVendors]). Empty in a file written before
  /// the field, whose NPU cells are NPU builds on their target's vendor.
  final Map<String, String> npuVendors;

  Map<String, Object?> toJson() => {
    'schema_version': schemaVersion,
    'date': date,
    'host': host,
    'device': device,
    'commit': commit,
    'packages': packages,
    'native': native,
    'log_sha256': logSha256,
    'log_url': logUrl,
    if (logLocation != null) 'log_location': logLocation,
    if (fileCheck != null) 'file_check': fileCheck,
    if (npuVendors.isNotEmpty)
      'npu_vendors': {
        for (final k in npuVendors.keys.toList()..sort()) k: npuVendors[k],
      },
    'cells': {
      for (final MapEntry(key: v, value: byBackend)
          in (cells.entries.toList()..sort((a, b) => a.key.compareTo(b.key))))
        v: {
          for (final MapEntry(key: b, value: checks) in byBackend.entries)
            b: (checks.toSet().toList()..sort()),
        },
    },
  };

  static EvidenceRun? fromJson(
    String file,
    Object? json,
    void Function(String) error,
  ) {
    if (json is! Map<String, Object?>) {
      error('not a JSON object');
      return null;
    }
    const keys = {
      'schema_version',
      'date',
      'host',
      'device',
      'commit',
      'packages',
      'native',
      'log_sha256',
      'log_url',
      'log_location',
      'file_check',
      'cells',
      'npu_vendors',
    };
    for (final k in json.keys) {
      if (!keys.contains(k)) error('unknown key "$k"');
    }
    String? str(String key, RegExp? pattern) {
      final v = json[key];
      if (v is! String || (pattern != null && !pattern.hasMatch(v))) {
        error('$key: ${v is String ? 'malformed "$v"' : 'required'}');
        return null;
      }
      return v;
    }

    final schema = json['schema_version'];
    if (schema != 1 && schema != evidenceSchemaVersion) {
      error('schema_version must be 1 or $evidenceSchemaVersion');
    }
    final date = str('date', RegExp(r'^\d{4}-\d{2}-\d{2}$'));
    final host = str('host', null);
    final device = str('device', RegExp(r'\S'));
    final commit = str('commit', RegExp(r'^[0-9a-f]{40}$'));
    final native = str('native', null);
    final rawLogSha = json['log_sha256'];
    String? logSha;
    if (!json.containsKey('log_sha256')) {
      error('log_sha256: required');
    } else if (rawLogSha != null) {
      if (rawLogSha is String &&
          RegExp(r'^[0-9a-f]{64}$').hasMatch(rawLogSha)) {
        logSha = rawLogSha;
      } else {
        error(
          'log_sha256: ${rawLogSha is String ? 'malformed "$rawLogSha"' : 'must be null or a sha256'}',
        );
      }
    }
    final logUrl = json['log_url'];
    if (logUrl != null &&
        (logUrl is! String || !logUrl.startsWith('https://'))) {
      error('log_url must be null or an https URL');
    }
    final rawLogLocation = json['log_location'];
    String? logLocation;
    if (rawLogLocation != null) {
      if (rawLogLocation is String && rawLogLocation.trim().isNotEmpty) {
        logLocation = rawLogLocation;
      } else {
        error('log_location must be null or a non-empty string');
      }
    }
    if (rawLogSha == null && logLocation == null) {
      error('log_location is required when log_sha256 is unavailable');
    }
    final rawFileCheck = json['file_check'];
    if (host != null) {
      if (isWebHost(host) && rawFileCheck != webFileCheck) {
        error('file_check: a web run must say "$webFileCheck"');
      } else if (!isWebHost(host) && rawFileCheck != null) {
        error('file_check: only a web run names one; $host hashes its files');
      }
    }
    final packages = json['packages'];
    if (packages is! Map<String, Object?> ||
        packages.values.any((v) => v is! String)) {
      error('packages: a map of package to version');
    }
    final cells = <String, Map<String, List<String>>>{};
    final rawCells = json['cells'];
    if (rawCells is! Map<String, Object?> || rawCells.isEmpty) {
      error('cells: a non-empty map of variant to backend to checks');
    } else {
      for (final MapEntry(key: v, value: byBackend) in rawCells.entries) {
        if (byBackend is! Map<String, Object?>) {
          error('cells.$v: a map of backend to checks');
          continue;
        }
        cells[v] = {
          for (final MapEntry(key: b, value: checks) in byBackend.entries)
            if (checks is List &&
                checks.isNotEmpty &&
                checks.every((c) => c is String))
              b: checks.cast<String>().toList()
            else
              b: () {
                error('cells.$v.$b: a non-empty list of check names');
                return const <String>[];
              }(),
        };
      }
    }
    final vendors = <String, String>{};
    final rawVendors = json['npu_vendors'];
    if (rawVendors != null) {
      if (rawVendors is! Map<String, Object?>) {
        error('npu_vendors: a map of variant to NPU vendor');
      } else {
        for (final MapEntry(key: v, value: vendor) in rawVendors.entries) {
          if (vendor is! String || !knownNpuVendors.contains(vendor)) {
            error(
              'npu_vendors.$v: ${jsonEncode(vendor)} is not one of '
              '${knownNpuVendors.join(', ')}',
            );
          } else if (!(cells[v]?.containsKey('npu') ?? false)) {
            error('npu_vendors.$v: the run has no npu cell for it');
          } else {
            vendors[v] = vendor;
          }
        }
      }
    }
    if ([date, host, device, commit, native].contains(null) ||
        packages is! Map<String, Object?>) {
      return null;
    }
    if (schema == 1) {
      // Recorded under the text model's backend, which need not be the
      // encoder's: counted for nothing.
      for (final byBackend in cells.values) {
        for (final checks in byBackend.values) {
          checks.removeWhere(_towerChecks.contains);
        }
        byBackend.removeWhere((_, checks) => checks.isEmpty);
      }
      cells.removeWhere((_, byBackend) => byBackend.isEmpty);
    }
    return EvidenceRun(
      schemaVersion: schema == 1 ? 1 : evidenceSchemaVersion,
      file: file,
      date: date!,
      host: host!,
      device: device!,
      commit: commit!,
      packages: packages.cast<String, String>(),
      native: native!,
      logSha256: logSha,
      logUrl: logUrl as String?,
      logLocation: logLocation,
      fileCheck: rawFileCheck is String ? rawFileCheck : null,
      cells: cells,
      npuVendors: vendors,
    );
  }
}

/// Every run under `<registry>/evidence/`, oldest first.
List<EvidenceRun> readEvidence(Directory registryDir, List<Problem> problems) {
  final dir = Directory(p.join(registryDir.path, 'evidence'));
  if (!dir.existsSync()) return const [];
  final files =
      dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.json'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  final runs = <EvidenceRun>[];
  for (final f in files) {
    final name = p.basename(f.path);
    void error(String m) => problems.add(Problem('evidence/$name', '-', m));
    Object? json;
    try {
      json = jsonDecode(f.readAsStringSync());
    } on FormatException catch (e) {
      error('not JSON: ${e.message}');
      continue;
    }
    final run = EvidenceRun.fromJson(name, json, error);
    if (run != null) runs.add(run);
  }
  return runs;
}

/// What one log line says passed.
typedef EvidenceLine = ({
  String variant,
  String host,
  String backend,
  String check,
  bool simulator,

  /// [webFileCheck] when the line says its build is named by a pinned
  /// catalog URL, not by a file hash.
  String? pinnedBy,

  /// The NPU vendor an `npu` line ran on ([knownNpuVendors]), when it names one.
  String? npuVendor,

  /// The id of the process that printed the line, when it says
  /// ([npuVendorConflict]). One evidence run is one host, not one process:
  /// `registry.dart evidence` takes several logs, and one `flutter test`
  /// log may hold several app launches.
  int? process,
});

/// The FEA_EVIDENCE lines of [log]; a malformed one is reported by line.
List<EvidenceLine> parseEvidenceLog(
  String log,
  void Function(int line, String message) error,
) {
  final out = <EvidenceLine>[];
  final lines = const LineSplitter().convert(log);
  for (final (i, line) in lines.indexed) {
    if (line.contains(_v1Prefix)) {
      error(
        i + 1,
        'a v1 line, which recorded vision and audio under the text model\'s '
        'backend; run again with the current registry_evidence.dart',
      );
      continue;
    }
    final at = line.indexOf(evidencePrefix);
    if (at < 0) continue;
    Object? json;
    try {
      json = jsonDecode(line.substring(at + evidencePrefix.length).trim());
    } on FormatException catch (e) {
      error(i + 1, 'not JSON: ${e.message}');
      continue;
    }
    if (json case {
      'variant': final String variant,
      'host': final String host,
      'backend': final String backend,
      'check': final String check,
    }) {
      final pinnedBy = json['pinned_by'];
      if (json.containsKey('pinned_by') && pinnedBy is! String) {
        // Read as absent, it would pass on a native host and fail on the web
        // for the wrong reason; malformed is its own error on either.
        error(i + 1, 'pinned_by must be a string, not ${jsonEncode(pinnedBy)}');
        continue;
      }
      final process = json['process'];
      if (json.containsKey('process') && process is! int) {
        error(i + 1, 'process must be an integer, not ${jsonEncode(process)}');
        continue;
      }
      final npuVendor = json['npu_vendor'];
      if (json.containsKey('npu_vendor')) {
        if (npuVendor is! String) {
          error(
            i + 1,
            'npu_vendor must be a string, not ${jsonEncode(npuVendor)}',
          );
          continue;
        }
        if (backend != 'npu') {
          error(i + 1, 'npu_vendor only on an npu line, not on $backend');
          continue;
        }
        if (!knownNpuVendors.contains(npuVendor)) {
          error(
            i + 1,
            'npu_vendor "$npuVendor" is not one of ${knownNpuVendors.join(', ')}',
          );
          continue;
        }
      }
      out.add((
        variant: variant,
        host: host,
        backend: backend,
        check: check,
        simulator: json['simulator'] == true,
        pinnedBy: pinnedBy as String?,
        npuVendor: npuVendor as String?,
        process: process as int?,
      ));
    } else {
      error(i + 1, 'needs variant, host, backend and check');
    }
  }
  return out;
}

/// Why [lines] cannot be one run's: one process whose `npu` lines ran on
/// more than one NPU vendor, each line's vendor being the one it names, else
/// its build's target vendor ([targetVendor]; null for a generic build).
/// LiteRT's NPU dispatch is process-wide (the first vendor loaded wins), so
/// such a process ran at least one of them on the wrong vendor. Lines that
/// name no process (written before the field) and lines of different
/// processes are not compared: a run may join several processes. Null when
/// nothing conflicts.
String? npuVendorConflict(
  List<EvidenceLine> lines,
  String? Function(String variant) targetVendor,
) {
  final byProcess = <int, Map<String, String>>{};
  for (final l in lines) {
    final process = l.process;
    if (l.backend != 'npu' || process == null) continue;
    final vendor = l.npuVendor ?? targetVendor(l.variant);
    if (vendor == null) continue;
    byProcess.putIfAbsent(process, () => {})[vendor] = l.variant;
  }
  for (final MapEntry(key: process, value: vendors) in byProcess.entries) {
    if (vendors.length > 1) {
      return 'process $process ran npu lines on '
          '${[for (final MapEntry(:key, :value) in vendors.entries) '$key ($value)'].join(' and ')}; '
          "LiteRT's NPU dispatch is process-wide, so one of them did not run "
          'on its vendor. Run them in separate processes';
    }
  }
  return null;
}

/// sha256 of [bytes], hex.
String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

/// Turns the evidence lines of one run into a run, or reports why not: lines
/// from more than one host, a simulator, or no lines at all.
EvidenceRun? runFromLines(
  List<EvidenceLine> lines, {
  required String file,
  required String date,
  required String device,
  required String commit,
  required Map<String, String> packages,
  required String? native,
  required String logSha256,
  required String? logUrl,
  required void Function(String) error,
}) {
  if (lines.isEmpty) {
    error('no "$evidencePrefix" line in the log');
    return null;
  }
  final hosts = {for (final l in lines) l.host};
  if (hosts.length != 1) {
    error('one run is one host; the log has ${hosts.join(', ')}');
    return null;
  }
  if (lines.any((l) => l.simulator)) {
    error('a simulator is not the host it reports; run on the device');
    return null;
  }
  final web = isWebHost(hosts.single);
  if (web && lines.any((l) => l.pinnedBy != webFileCheck)) {
    error(
      'a web line must say "pinned_by":"$webFileCheck": the web hashes no '
      'file, so only a pinned catalog install names its build',
    );
    return null;
  }
  if (!web && lines.any((l) => l.pinnedBy != null)) {
    error(
      'a ${hosts.single} line says "pinned_by": a native run names its '
      'build by the file\'s sha256, never by a URL',
    );
    return null;
  }
  if (native == null) {
    error('no native build named for host ${hosts.single}');
    return null;
  }
  final cells = <String, Map<String, List<String>>>{};
  final vendors = <String, String>{};
  for (final l in lines) {
    (cells.putIfAbsent(l.variant, () => {}).putIfAbsent(l.backend, () => []))
        .add(l.check);
    if (l.npuVendor case final vendor?) {
      if (vendors[l.variant] case final other? when other != vendor) {
        error(
          '${l.variant}: two NPU vendors in one run ($other, $vendor); one '
          'process uses one NPU vendor',
        );
        return null;
      }
      vendors[l.variant] = vendor;
    }
  }
  return EvidenceRun(
    file: file,
    date: date,
    host: hosts.single,
    device: device,
    commit: commit,
    packages: packages,
    native: native,
    logSha256: logSha256,
    logUrl: logUrl,
    fileCheck: web ? webFileCheck : null,
    cells: cells,
    npuVendors: vendors,
  );
}
