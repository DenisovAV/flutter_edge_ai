// Install storage v2 under a real death of the app process (design 7.0,
// 7.3, 10.3; release device session, plan section 0).
//
// One binary, two phases, one process each, driven by
// tool/process_death/run.sh. The phase and the kill point are read at run
// time from the host's server (tool/process_death/serve.py, `/__control`),
// so both phases run the same build; `--dart-define=PHASE=… KILL_AT=…`
// overrides it for a run by hand. MODEL_BASE is the server's URL as the
// device reaches it.
// - write: initializes core, removes what an earlier round left of this
//   test's models, leaves a marker file in the app's support directory,
//   installs from the server and parks at the kill point, printing
//   `FEA_KILL_READY <point>`; it never ends on its own.
// - verify: a fresh start. It first checks that the marker and the store's
//   `fea_v2_*` keys are there (a wiped app or another container is caught),
//   then `initialize()` runs core's start (decision F, the active-model
//   restore, the recovery sweep), and each check prints one
//   `FEA_CHECK <name> PASS|FAIL|INFO <detail>` line; any FAIL fails the test.
//
// Kill points (KILL_AT) and their seams:
// - download: one install per role, each mid-transfer; a multi-file role
//   (embedding, STT, TTS, image generator, custom) past its earlier files.
//   Seam: the server reports the files it holds (`/__stalled`).
// - after_publish: every install returned.
// - before_manifest: the inference install parked right before its
//   manifest's write reaches the platform (the "lost manifest write").
// - during_takeover: a 2.9 install from the same source as a 2.8 record
//   takes its file over; parked right after the manifest write, before the
//   2.8 file moves into the v2 root.
// - takeover_before_forget: the same install, parked after the move, right
//   before the 2.8 record's removal reaches the platform.
// - during_activation: every role installed inactive, then the inference
//   activation parked right after its first identity write.
// - during_removal: every role installed, then the inference uninstall
//   parked right after its manifest's removal, before its bytes go.
// The store seams wrap SharedPreferences' platform store (a plugin seam,
// no core hook): a write is held before it reaches the platform, or after
// it returned.
//
// No setUp/setUpAll: everything that can fail runs inside the test body.
// ignore_for_file: experimental_member_use — the decision, image generation
// and custom roles are experimental, and this test installs one of each

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart'
    show FileDownloader;
import 'package:flutter_edge_ai/engine.dart'
    show
        DecisionModelProvider,
        ImageGeneratorProvider,
        InstallationFiles,
        RuntimeConfig;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
// ignore: implementation_imports — the downloader's answer for a kept part, as the recovery asks it
import 'package:flutter_edge_ai/src/di/platform/mobile_service_factory.dart'
    show downloaderHoldsPart;
// ignore: implementation_imports — where core writes its 2.8 copy of a name
import 'package:flutter_edge_ai/src/di/service_registry.dart';
// ignore: implementation_imports — reads the stored manifests the kill left
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_install_state_store.dart';
// ignore: implementation_imports — writes the 2.8 record a takeover takes over
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_model_repository.dart';
// ignore: implementation_imports — the manifests' shape
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
// ignore: implementation_imports — reads the stored manifests the kill left
import 'package:flutter_edge_ai/src/model_management/storage/manifest_store.dart';
// ignore: implementation_imports — the install root and its layout
import 'package:flutter_edge_ai/src/model_management/v2/v2_root.dart'
    show installationDirName, openV2Root, v2FilePath, v2InstallsDir;
// ignore: implementation_imports — the task id a part is downloaded under
import 'package:flutter_edge_ai/src/mobile/smart_downloader.dart'
    show SmartDownloader;
// ignore: implementation_imports — the 2.8 record's type
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:shared_preferences_platform_interface/types.dart';

const _base = String.fromEnvironment(
  'MODEL_BASE',
  defaultValue: 'http://127.0.0.1:18765',
);

const _points = {
  'download',
  'after_publish',
  'before_manifest',
  'during_takeover',
  'takeover_before_forget',
  'during_activation',
  'during_removal',
};

/// Every name this test installs starts with it; nothing else is touched.
const _prefix = 'pdeath';

/// The 2.8 copy the takeover points install over.
const _takeName = 'pdeath_take.task';

/// The roles with an active slot.
const _slotRoles = [
  ModelManagementType.inference,
  ModelManagementType.embedding,
  ModelManagementType.stt,
  ModelManagementType.tts,
  ModelManagementType.decision,
  ModelManagementType.imageGen,
];

/// The files the server holds at the download point: each role's file that
/// stalls (a multi-file role's earlier files are served whole).
const _stalledAtDownload = {
  'pdeath_inf.task',
  'pdeath_emb_tok.json',
  'pdeath_stt_tok.json',
  'matcha_decoder_fp16.tflite',
  'pdeath_dec.bin',
  'pdeath_img_b.bin',
  'pdeath_custom_b.bin',
};

/// The platform's SharedPreferences key prefix.
const _prefsPrefix = 'flutter.';
const _manifestKey = '${_prefsPrefix}fea_v2_inst_';

late String _phase;
late String _point;
late String _variant;

void _line(String text) {
  // One line per event, for the host to read.
  // ignore: avoid_print
  print(text);
}

final class _FakeDecisionProvider extends DecisionModelProvider {
  const _FakeDecisionProvider();

  @override
  String get name => 'process-death-fake-decision';

  @override
  bool canHandle(DecisionModelSpec spec) => spec.name.startsWith(_prefix);

  @override
  DecisionModelDescription describe(DecisionModelSpec spec) =>
      DecisionModelDescription(
        questionTypes: {DeciderQuestionType.choice},
        maxInputTokens: 512,
        backends: {PreferredBackend.cpu},
      );

  @override
  Future<DecisionModel> createModel(
    DecisionModelSpec spec,
    InstallationFiles files,
    RuntimeConfig config,
  ) => throw UnsupportedError('the process-death test loads no model');
}

final class _FakeImageGenProvider extends ImageGeneratorProvider {
  const _FakeImageGenProvider();

  @override
  String get name => 'process-death-fake-image-gen';

  @override
  bool canHandle(ImageGenModelSpec spec) => spec.name.startsWith(_prefix);

  @override
  Future<ImageGenerator> createModel(
    ImageGenModelSpec spec,
    InstallationFiles files,
    RuntimeConfig config,
  ) => throw UnsupportedError('the process-death test loads no model');
}

/// SharedPreferences' platform store with one write that, once [arm]ed,
/// never returns: held before it reaches the platform, or after the
/// platform returned. It records the write it holds in [_parkedFile] (read
/// back by verify as the point's evidence), then prints `FEA_KILL_READY`.
final class _ParkingStore extends SharedPreferencesStorePlatform {
  _ParkingStore(this._inner);

  final SharedPreferencesStorePlatform _inner;
  ({String op, bool Function(String key) matches, bool after})? _rule;
  bool _parked = false;
  File? _parkedFile;

  void arm(
    String op,
    bool Function(String key) matches, {
    required bool after,
    required File record,
  }) {
    _rule = (op: op, matches: matches, after: after);
    _parkedFile = record;
  }

  Future<bool> _write(
    String op,
    String key,
    Future<bool> Function() write,
  ) async {
    final rule = _rule;
    if (rule == null || _parked || rule.op != op || !rule.matches(key)) {
      return write();
    }
    _parked = true;
    if (rule.after) await write();
    final where = rule.after ? 'after' : 'before';
    _parkedFile?.writeAsStringSync('$op $key $where', flush: true);
    _line(
      'FEA_PARKED $op $key ${rule.after ? 'after' : 'before'} it reached the '
      'platform',
    );
    _line('FEA_KILL_READY $_point');
    return Completer<bool>().future;
  }

  @override
  Future<bool> remove(String key) =>
      _write('remove', key, () => _inner.remove(key));

  @override
  Future<bool> setValue(String valueType, String key, Object value) =>
      _write('set', key, () => _inner.setValue(valueType, key, value));

  @override
  Future<bool> clear() => _inner.clear();

  @override
  Future<bool> clearWithParameters(ClearParameters parameters) =>
      _inner.clearWithParameters(parameters);

  @override
  Future<Map<String, Object>> getAll() => _inner.getAll();

  @override
  Future<Map<String, Object>> getAllWithParameters(
    GetAllParameters parameters,
  ) => _inner.getAllWithParameters(parameters);
}

Future<void> _initialize() => FlutterEdgeAi.initialize(
  decisionModels: const [_FakeDecisionProvider()],
  imageGenerators: const [_FakeImageGenProvider()],
);

/// The URL of [name] served whole (`ok`) or held after half its bytes
/// (`stall`, until the host releases it).
String _url(String name, {bool stall = false}) =>
    '$_base/${stall ? 'stall' : 'ok'}/$name';

bool _ours(InstallationInfo i) =>
    i.displayName.startsWith(_prefix) ||
    i.files.any((f) => f.startsWith(_prefix));

Future<Object?> _server(String path) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(Uri.parse('$_base$path'));
    final response = await request.close();
    return jsonDecode(await response.transform(utf8.decoder).join());
  } finally {
    client.close(force: true);
  }
}

/// The phase, point and variant: dart-defines when given, else the host's.
Future<void> _readControl() async {
  const phase = String.fromEnvironment('PHASE');
  if (phase.isNotEmpty) {
    _phase = phase;
    _point = const String.fromEnvironment('KILL_AT');
    _variant = const String.fromEnvironment('VARIANT');
  } else {
    final control = (await _server('/__control'))! as Map<String, dynamic>;
    _phase = control['phase'] as String;
    _point = control['point'] as String;
    _variant = (control['variant'] as String?) ?? '';
  }
  expect(_points, contains(_point), reason: 'the kill point');
}

Future<File> _marker() async => File(
  p.join((await getApplicationSupportDirectory()).path, 'pdeath_marker'),
);

/// The store write the write phase held at its kill point, if any.
Future<File> _parkedRecord() async => File(
  p.join((await getApplicationSupportDirectory()).path, 'pdeath_parked'),
);

Future<void> _printWhere() async {
  final support = (await getApplicationSupportDirectory()).path;
  _line('FEA_CONTAINER $support');
  _line('FEA_SENTINEL ${(await _marker()).path}');
}

// ---------------------------------------------------------------------------
// Backup exclusion (iOS): NSURLIsExcludedFromBackupKey is stored as this
// extended attribute; read through getxattr(2).
// ---------------------------------------------------------------------------

typedef _GetxattrC =
    IntPtr Function(
      Pointer<Uint8> path,
      Pointer<Uint8> name,
      Pointer<Void> value,
      IntPtr size,
      Uint32 position,
      Int32 options,
    );
typedef _GetxattrD =
    int Function(Pointer<Uint8>, Pointer<Uint8>, Pointer<Void>, int, int, int);

/// Whether [path] carries the backup-exclusion attribute; null off Apple.
bool? _backupExcluded(String path) {
  if (!Platform.isIOS && !Platform.isMacOS) return null;
  final libc = DynamicLibrary.process();
  final malloc = libc
      .lookupFunction<
        Pointer<Uint8> Function(IntPtr),
        Pointer<Uint8> Function(int)
      >('malloc');
  final free = libc
      .lookupFunction<
        Void Function(Pointer<Uint8>),
        void Function(Pointer<Uint8>)
      >('free');
  final getxattr = libc.lookupFunction<_GetxattrC, _GetxattrD>('getxattr');
  Pointer<Uint8> cString(String s) {
    final bytes = utf8.encode(s);
    final ptr = malloc(bytes.length + 1);
    ptr.asTypedList(bytes.length + 1)
      ..setAll(0, bytes)
      ..[bytes.length] = 0;
    return ptr;
  }

  final cPath = cString(path);
  final cName = cString('com.apple.metadata:com_apple_backup_excludeItem');
  try {
    return getxattr(cPath, cName, nullptr, 0, 0, 0) >= 0;
  } finally {
    free(cPath);
    free(cName);
  }
}

/// Prints the backup-exclusion flag of the root and each installation
/// directory; on iOS a directory without it is listed in the result.
Future<List<String>> _reportBackupFlags(String root, String when) async {
  if (!Platform.isIOS && !Platform.isMacOS) return const [];
  final unflagged = <String>[];
  void one(String path) {
    final flagged = _backupExcluded(path);
    _line('FEA_BACKUP_FLAG $when $path ${flagged == true ? 'set' : 'not set'}');
    if (flagged != true) unflagged.add(path);
  }

  one(root);
  final installs = Directory(p.join(root, v2InstallsDir));
  if (await installs.exists()) {
    await for (final d in installs.list()) {
      if (d is Directory) one(d.path);
    }
  }
  return unflagged;
}

// ---------------------------------------------------------------------------
// Phase write
// ---------------------------------------------------------------------------

/// One install per role, each returning its installation id. [stall] holds
/// the file of each that [_stalledAtDownload] names.
List<(ModelManagementType, Future<String> Function())> _installs({
  required bool stall,
  required bool activate,
}) {
  String url(String name) =>
      _url(name, stall: stall && _stalledAtDownload.contains(name));
  final ttsBase = stall ? '$_base/stall-tts' : '$_base/ok';
  return [
    (
      ModelManagementType.inference,
      () async =>
          (await FlutterEdgeAi.installModel(
                modelType: ModelType.gemmaIt,
                fileType: ModelFileType.task,
              ).fromNetwork(url('pdeath_inf.task')).install(activate: activate))
              .installationId,
    ),
    (
      ModelManagementType.embedding,
      () async =>
          (await FlutterEdgeAi.installEmbedder()
                  .modelFromNetwork(url('pdeath_emb.tflite'))
                  .tokenizerFromNetwork(url('pdeath_emb_tok.json'))
                  .install(activate: activate))
              .installationId,
    ),
    (
      ModelManagementType.stt,
      () async =>
          (await FlutterEdgeAi.installStt()
                  .ofType(SttModelType.moonshine)
                  .modelFromNetwork(url('pdeath_stt.tflite'))
                  .tokenizerFromNetwork(url('pdeath_stt_tok.json'))
                  .install(activate: activate))
              .installationId,
    ),
    (
      ModelManagementType.tts,
      () async =>
          (await FlutterEdgeAi.installTts()
                  .fromNetwork(ttsBase)
                  .ofType(TtsModelType.matcha)
                  .named('pdeath_tts')
                  .install(activate: activate))
              .installationId,
    ),
    (
      ModelManagementType.decision,
      () async =>
          (await FlutterEdgeAi.installDecisionModel()
                  .fromNetwork(url('pdeath_dec.bin'))
                  .install(activate: activate))
              .installationId,
    ),
    (
      ModelManagementType.imageGen,
      () async =>
          (await FlutterEdgeAi.installImageGenerator()
                  .fromNetwork(url('pdeath_img_a.bin'))
                  .fromNetwork(url('pdeath_img_b.bin'))
                  .install(activate: activate))
              .installationId,
    ),
    (
      ModelManagementType.custom,
      () async =>
          (await FlutterEdgeAi.installCustomModel(name: 'pdeath_custom')
                  .fromNetwork(url('pdeath_custom_a.bin'))
                  .fromNetwork(url('pdeath_custom_b.bin'))
                  .install())
              .installationId,
    ),
  ];
}

Future<String> _installTake() async => (await FlutterEdgeAi.installModel(
  modelType: ModelType.gemmaIt,
  fileType: ModelFileType.task,
).fromNetwork(_url(_takeName)).install()).installationId;

/// Uninstalls [i] through its role's call.
Future<void> _uninstall(InstallationInfo i) => switch (i.role) {
  ModelManagementType.inference => FlutterEdgeAi.uninstallModel(
    i.installationId,
  ),
  ModelManagementType.embedding => FlutterEdgeAi.uninstallEmbedder(
    i.installationId,
  ),
  ModelManagementType.stt => FlutterEdgeAi.uninstallStt(i.installationId),
  ModelManagementType.tts => FlutterEdgeAi.uninstallTts(i.installationId),
  ModelManagementType.decision => FlutterEdgeAi.uninstallDecisionModel(
    i.installationId,
  ),
  ModelManagementType.imageGen => FlutterEdgeAi.uninstallImageGenerator(
    i.installationId,
  ),
  ModelManagementType.custom => FlutterEdgeAi.uninstallCustomModel(
    i.displayName,
  ),
};

/// Removes what an earlier round left of this test's models, so each round
/// starts from none: a download point's parts the downloader still holds
/// (published by installing them again, served whole), then each listed
/// installation, 2.8 entries included.
Future<void> _cleanUp() async {
  // Only when a directory under the root has no manifest (a download
  // point's parts): installing again is what publishes, and so frees, them.
  final root = await openV2Root();
  final named = {
    for (final m in await _stored()) installationDirName(m.installationId),
  };
  final unnamed = (await _tree(root)).keys.where((d) => !named.contains(d));
  if (unnamed.isNotEmpty) await _drainLeftovers();
  for (var pass = 0; pass < 3; pass++) {
    final left = [
      for (final i in await FlutterEdgeAi.listInstallations())
        if (_ours(i)) i,
    ];
    if (left.isEmpty) return;
    for (final i in left) {
      await _uninstall(i);
    }
  }
  final left = [
    for (final i in await FlutterEdgeAi.listInstallations())
      if (_ours(i)) i,
  ];
  expect(left, isEmpty, reason: 'an earlier round left these');
}

/// Installs the download point's models again, served whole, so the parts
/// an earlier round left are published (and then uninstalled).
Future<void> _drainLeftovers() async {
  await _server('/__release');
  try {
    for (final (role, install) in _installs(stall: true, activate: false)) {
      try {
        await install().timeout(_installLimit);
      } on Object catch (e) {
        // Said; the round goes on (verify's download_reinstall_completes is
        // the check of this path).
        _line('FEA_WRITE cleanup install of ${role.name} failed: $e');
      }
    }
  } finally {
    await _server('/__hold');
  }
}

/// Core's 2.8 copy of [_takeName], as a 2.8 network install leaves it: the
/// file at the path 2.8 writes it to, and its record.
Future<void> _write28Copy() async {
  final path = await ServiceRegistry.instance.fileSystemService
      .getWriteTargetPath(_takeName);
  final file = File(path);
  await file.parent.create(recursive: true);
  // The size the server serves the name at; the content is not compared.
  await file.writeAsBytes(List<int>.filled(2 * 1024 * 1024 + 123, 7));
  await SharedPreferencesModelRepository().saveModel(
    repo.ModelInfo(
      id: _takeName,
      source: NetworkSource(_url(_takeName)),
      installedAt: DateTime.now(),
      sizeBytes: await file.length(),
      type: repo.ModelType.inference,
      hasLoraWeights: false,
    ),
  );
  _line('FEA_WRITE 2.8 copy of $_takeName at $path');
}

Future<void> _runWrite(_ParkingStore store) async {
  await _initialize();
  await _cleanUp();
  final parked = await _parkedRecord();
  if (await parked.exists()) await parked.delete();
  final marker = await _marker();
  await marker.writeAsString(
    jsonEncode({
      'point': _point,
      'variant': _variant,
      'at': '${DateTime.now()}',
    }),
  );

  final failures = <String>[];
  Future<String?> started(
    ModelManagementType role,
    Future<String> Function() install,
  ) => install()
      .timeout(_installLimit)
      .then<String?>(
        (id) => id,
        onError: (Object e, StackTrace st) {
          failures.add('${role.name}: $e');
          _line('FEA_WRITE install ${role.name} failed: $e');
          return null;
        },
      );
  Future<Map<ModelManagementType, String>> installAll({
    required bool activate,
  }) async {
    final ids = <ModelManagementType, String>{};
    for (final (role, install) in _installs(stall: false, activate: activate)) {
      if (await started(role, install) case final id?) ids[role] = id;
    }
    expect(failures, isEmpty, reason: 'an install failed before the kill');
    return ids;
  }

  switch (_point) {
    case 'download':
      for (final (role, install) in _installs(stall: true, activate: true)) {
        unawaited(started(role, install));
      }
      // Seam: the server holds every stalled file, so every install is
      // mid-transfer, each multi-file one past its earlier files.
      final deadline = DateTime.now().add(const Duration(minutes: 3));
      while (true) {
        expect(failures, isEmpty, reason: 'an install failed before the kill');
        final stalled = {
          for (final n in (await _server('/__stalled'))! as List<dynamic>)
            n as String,
        };
        if (stalled.containsAll(_stalledAtDownload)) break;
        if (DateTime.now().isAfter(deadline)) {
          fail('the server holds $stalled, not all of $_stalledAtDownload');
        }
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      _line('FEA_KILL_READY $_point');
    case 'after_publish':
      final ids = await installAll(activate: true);
      _line('FEA_WRITE installed ${ids.length} roles');
      await _reportBackupFlags(await openV2Root(), 'after_install');
      _line('FEA_KILL_READY $_point');
    case 'before_manifest':
      store.arm(
        'set',
        (k) => k.startsWith(_manifestKey),
        record: parked,
        after: false,
      );
      unawaited(
        started(
          ModelManagementType.inference,
          _installs(stall: false, activate: true).first.$2,
        ),
      );
    case 'during_takeover':
      await _write28Copy();
      store.arm(
        'set',
        (k) => k.startsWith(_manifestKey),
        record: parked,
        after: true,
      );
      unawaited(started(ModelManagementType.inference, _installTake));
    case 'takeover_before_forget':
      await _write28Copy();
      store.arm(
        'remove',
        (k) => k == '${_prefsPrefix}model_$_takeName',
        record: parked,
        after: false,
      );
      unawaited(started(ModelManagementType.inference, _installTake));
    case 'during_activation':
      final ids = await installAll(activate: false);
      store.arm(
        'set',
        (k) => !k.startsWith('${_prefsPrefix}fea_v2_'),
        record: parked,
        after: true,
      );
      unawaited(
        FlutterEdgeAi.activateModel(
          ids[ModelManagementType.inference]!,
        ).catchError((Object e) {
          _line('FEA_WRITE activate failed: $e');
        }),
      );
    case 'during_removal':
      final ids = await installAll(activate: true);
      store.arm(
        'remove',
        (k) => k.startsWith(_manifestKey),
        record: parked,
        after: true,
      );
      unawaited(
        FlutterEdgeAi.uninstallModel(
          ids[ModelManagementType.inference]!,
        ).catchError((Object e) {
          _line('FEA_WRITE uninstall failed: $e');
        }),
      );
  }
  // Never ends on its own: the host kills the process while it waits.
  await Completer<void>().future;
}

// ---------------------------------------------------------------------------
// Phase verify
// ---------------------------------------------------------------------------

final class _Checks {
  final failed = <String>[];

  void pass(String name, String detail) =>
      _line('FEA_CHECK $name PASS $detail');

  void fail(String name, String detail) {
    failed.add(name);
    _line('FEA_CHECK $name FAIL $detail');
  }

  void check(String name, bool ok, String detail) =>
      ok ? pass(name, detail) : fail(name, detail);

  void info(String name, String detail) =>
      _line('FEA_CHECK $name INFO $detail');
}

/// What is on disk under `<root>/i/`: each directory with its files,
/// relative to it, and their sizes.
Future<Map<String, Map<String, int>>> _tree(String root) async {
  final installs = Directory(p.join(root, v2InstallsDir));
  if (!await installs.exists()) return const {};
  final tree = <String, Map<String, int>>{};
  await for (final entry in installs.list()) {
    final name = p.basename(entry.path);
    tree[name] = entry is Directory
        ? {
            await for (final f in entry.list(recursive: true))
              if (f is File)
                p.relative(f.path, from: entry.path): await f.length(),
          }
        : const {'<not a directory>': -1};
  }
  return tree;
}

Future<List<StoredManifest>> _stored() =>
    ManifestStore(SharedPreferencesInstallStateStore()).readAll();

String _describe(List<StoredManifest> stored) => [
  for (final m in stored)
    switch (m) {
      OwnManifest(:final manifest) =>
        '${manifest.installationId}(${manifest.state.name},'
            '${manifest.displayName})',
      ForeignManifest() => '${m.installationId}(foreign)',
      CorruptManifest(:final reason) => '${m.installationId}(corrupt: $reason)',
    },
].join(' ');

/// Waits until core's downloader has no task left (a download the kill
/// left that resumes, finishes or fails), at most [limit]; whether it did.
Future<bool> _downloaderQuiet(Duration limit) async {
  final deadline = DateTime.now().add(limit);
  while (true) {
    final tasks = await FileDownloader().allTasks(
      group: SmartDownloader.downloadGroup,
    );
    if (tasks.isEmpty) return true;
    if (DateTime.now().isAfter(deadline)) {
      _line('FEA_STATE downloader still has ${tasks.length} task(s)');
      return false;
    }
    await Future<void>.delayed(const Duration(seconds: 1));
  }
}

Future<void> _runVerify() async {
  final checks = _Checks();

  // 0. The process the host started is the one the write phase ran in: its
  //    marker and the store's keys are there.
  final marker = await _marker();
  final markerText = await marker.exists() ? await marker.readAsString() : null;
  final written = markerText == null
      ? null
      : jsonDecode(markerText) as Map<String, dynamic>;
  checks.check(
    'marker_present',
    written != null &&
        written['point'] == _point &&
        written['variant'] == _variant,
    written == null
        ? 'no ${marker.path}'
        : '$markerText (this round: $_point/$_variant)',
  );
  final parkedFile = await _parkedRecord();
  final parkedAt = await parkedFile.exists()
      ? await parkedFile.readAsString()
      : null;
  final prefs = await SharedPreferences.getInstance();
  final v2Keys = [
    for (final k in prefs.getKeys())
      if (k.startsWith('fea_v2_')) k,
  ];
  checks.check(
    'store_keys_present',
    v2Keys.isNotEmpty,
    '${v2Keys.length} fea_v2_ key(s)',
  );

  final root = await openV2Root();
  // What the kill left, before core's start touches it.
  final before = await _stored();
  _line(
    'FEA_STATE before point=$_point variant=$_variant '
    'manifests=[${_describe(before)}] dirs=${jsonEncode(await _tree(root))}',
  );

  await _initialize();
  // Core's start: on Android the recovery runs 5 s after it, not awaited;
  // the listing's lane step queues behind a step already running.
  await FlutterEdgeAi.listInstallations();
  if (Platform.isAndroid) {
    await Future<void>.delayed(const Duration(seconds: 8));
  }
  final treeAtStart = await _tree(root);
  // `running`: the download the kill left is still held by the server; it
  // may finish only now, after core's start.
  if (_variant == 'running') await _server('/__release');
  // A download the kill left (a background session on iOS, a WorkManager
  // task on Android) resumes, finishes or fails before the assertions.
  final quiet = await _downloaderQuiet(const Duration(seconds: 30));
  checks.check(
    'downloader_settled',
    quiet,
    quiet
        ? 'no task left 30 s after the start'
        : 'tasks still running 30 s after the start',
  );
  final installations = await FlutterEdgeAi.listInstallations();
  final after = await _stored();
  final tree = await _tree(root);
  _line(
    'FEA_STATE after manifests=[${_describe(after)}] '
    'dirs=${jsonEncode(tree)} downloader=${quiet ? 'quiet' : 'busy'}',
  );

  // 1. No installed manifest without its bytes (decision F at start).
  final own = [
    for (final m in after)
      if (m case OwnManifest(:final manifest)) manifest,
  ];
  final missing = <String>[];
  for (final m in own) {
    if (m.state != InstallationState.installed) continue;
    for (final f in m.files) {
      if (!f.required) continue;
      final file = File(v2FilePath(root, m.installationId, f.path));
      final size = await file.exists() ? await file.length() : null;
      if (size != f.sizeBytes) {
        missing.add('${m.installationId}/${f.path}: $size of ${f.sizeBytes}');
      }
    }
  }
  checks.check(
    'installed_manifest_has_bytes',
    missing.isEmpty,
    missing.isEmpty ? '${own.length} manifest(s) intact' : missing.join('; '),
  );

  // 2. Journal settled: this release writes none, so no `op_` key at all.
  final ops = await SharedPreferencesInstallStateStore().readPrefix('op_');
  checks.check(
    'journal_settled',
    ops.isEmpty,
    ops.isEmpty ? 'no op_ entries' : 'left: ${ops.keys.join(', ')}',
  );

  // 3. No orphan under the root: every directory is named by a stored
  //    manifest; in an own manifest's directory every file is named; a part
  //    stays only while the downloader holds it (7.3 keep-set). A part that
  //    appeared after the start's sweep (a late move, R14) is swept at the
  //    next start: said, not failed.
  final named = {for (final m in after) installationDirName(m.installationId)};
  final ownFiles = {
    for (final m in own)
      installationDirName(m.installationId): {for (final f in m.files) f.path},
  };
  final orphans = <String>[];
  final held = <String>[];
  final late = <String>[];
  for (final MapEntry(key: dir, value: files) in tree.entries) {
    final kept = <String>{};
    for (final f in files.keys) {
      if (!f.endsWith('.part')) continue;
      final holds = await downloaderHoldsPart(
        p.join(root, v2InstallsDir, dir, f),
        taskIdFor: SmartDownloader.taskIdFor,
        holds: SmartDownloader.backgroundCompletions.holds,
        taskForId: FileDownloader().taskForId,
      );
      if (holds ?? true) {
        kept.add(f);
        held.add('$dir/$f');
      } else if (!(treeAtStart[dir]?.containsKey(f) ?? false)) {
        kept.add(f);
        late.add('$dir/$f');
      }
    }
    if (!named.contains(dir)) {
      if (kept.isEmpty) orphans.add('$dir/ (no manifest)');
      continue;
    }
    final expected = ownFiles[dir];
    for (final f in files.keys) {
      if (kept.contains(f)) continue;
      if (f.endsWith('.part') || (expected != null && !expected.contains(f))) {
        orphans.add('$dir/$f');
      }
    }
  }
  checks.check(
    'no_orphan_under_root',
    orphans.isEmpty,
    orphans.isEmpty
        ? '${tree.length} director(ies) named'
              '${held.isEmpty ? '' : '; held for the downloader: $held'}'
        : orphans.join('; '),
  );
  if (late.isNotEmpty) {
    checks.info('late_downloader_move', '$late (swept at the next start)');
  }

  // 4. Active identities: each resolves to an installed installation whose
  //    files are there, or the getter throws a StateError.
  final byRole = {
    for (final role in _slotRoles)
      role: [
        for (final i in installations)
          if (i.role == role && i.isActive) i,
      ],
  };
  for (final role in _slotRoles) {
    final ModelSpec? spec = switch (role) {
      ModelManagementType.inference => FlutterEdgeAi.activeModelSpec,
      ModelManagementType.embedding => FlutterEdgeAi.activeEmbedderSpec,
      ModelManagementType.stt => FlutterEdgeAi.activeSttSpec,
      ModelManagementType.tts => FlutterEdgeAi.activeTtsSpec,
      ModelManagementType.decision => FlutterEdgeAi.activeDecisionModelSpec,
      ModelManagementType.imageGen => FlutterEdgeAi.activeImageGeneratorSpec,
      ModelManagementType.custom => null,
    };
    final name = 'active_${role.name}';
    if (spec == null) {
      Object? thrown;
      try {
        await switch (role) {
          ModelManagementType.inference => FlutterEdgeAi.getActiveModel(),
          ModelManagementType.embedding => FlutterEdgeAi.getActiveEmbedder(),
          ModelManagementType.stt => FlutterEdgeAi.getActiveStt(),
          ModelManagementType.tts => FlutterEdgeAi.getActiveTts(),
          ModelManagementType.decision =>
            FlutterEdgeAi.getActiveDecisionModel(),
          ModelManagementType.imageGen =>
            FlutterEdgeAi.getActiveImageGenerator(),
          ModelManagementType.custom => Future<void>.value(),
        };
      } on Object catch (e) {
        thrown = e;
      }
      checks.check(
        name,
        thrown is StateError && byRole[role]!.isEmpty,
        'none active; the getter threw ${thrown.runtimeType}'
        '${byRole[role]!.isEmpty ? '' : '; listed active: ${byRole[role]}'}',
      );
      continue;
    }
    final absent = <String>[];
    for (final f in spec.files) {
      if (f.source case FileSource(:final path)) {
        if (!await File(path).exists()) absent.add(path);
      }
    }
    final active = byRole[role]!;
    checks.check(
      name,
      absent.isEmpty &&
          active.length == 1 &&
          active.single.state != InstallationState.damaged,
      '${spec.name}: listed active $active'
      '${absent.isEmpty ? '' : '; files missing: $absent'}',
    );
  }

  // 5. The listing agrees with the store: every installed entry of ours
  //    has its manifest and its directory.
  final ours = [
    for (final i in installations)
      if (_ours(i)) i,
  ];
  final incoherent = <String>[];
  for (final i in ours) {
    if (i.state == InstallationState.legacy) continue;
    if (i.state != InstallationState.installed) {
      incoherent.add('$i');
    } else if (!own.any((m) => m.installationId == i.installationId)) {
      incoherent.add('$i has no manifest');
    } else if (!tree.containsKey(installationDirName(i.installationId))) {
      incoherent.add('$i has no directory');
    }
  }
  checks.check(
    'listing_consistent',
    incoherent.isEmpty,
    incoherent.isEmpty
        ? '${ours.length} of ours listed'
        : incoherent.join('; '),
  );

  // 6. iOS: the root and every installation directory excluded from backup
  //    (4.6); macOS is not flagged, as 2.8's storage is not.
  final unflagged = await _reportBackupFlags(root, 'after_start');
  if (Platform.isIOS) {
    checks.check(
      'backup_excluded',
      unflagged.isEmpty,
      unflagged.isEmpty ? 'root and installations flagged' : '$unflagged',
    );
  }

  // 7. What the kill point leaves.
  final roles = {
    for (final i in ours)
      if (i.state == InstallationState.installed) i.role,
  };
  final apple = Platform.isIOS || Platform.isMacOS;
  switch (_point) {
    case 'download':
      checks.check(
        'point_download_nothing_published',
        roles.isEmpty,
        roles.isEmpty ? 'none of ours installed' : 'installed: $roles',
      );
      await _checkReinstall(checks, root, held);
    case 'after_publish':
      // Every install returned before the kill. A role missing here lost
      // its manifest write: a failure where the store commits before it
      // returns (Android, C1), known limit R1 on Apple (UserDefaults).
      final lost = [
        for (final role in ModelManagementType.values)
          if (!roles.contains(role)) role.name,
      ];
      if (lost.isNotEmpty && apple) {
        checks.info('point_after_publish_survived', 'R1: lost $lost');
      } else {
        checks.check(
          'point_after_publish_survived',
          lost.isEmpty,
          lost.isEmpty ? 'all ${roles.length} roles installed' : 'lost $lost',
        );
      }
    case 'before_manifest':
      checks.check(
        'point_before_manifest_not_installed',
        roles.isEmpty,
        roles.isEmpty ? 'the inference install is gone' : 'installed: $roles',
      );
    case 'during_takeover' || 'takeover_before_forget':
      await _checkTakeover(checks, root, own, ours);
    case 'during_activation':
      checks.info(
        'point_during_activation',
        'parked: ${parkedAt ?? 'nothing recorded'}; active inference at '
            'restart: '
            '${byRole[ModelManagementType.inference]!.map((i) => i.displayName)}',
      );
    case 'during_removal':
      checks.check(
        'point_during_removal_gone',
        !roles.contains(ModelManagementType.inference),
        'roles installed at restart: ${roles.map((r) => r.name).join(', ')}',
      );
  }

  // 8. A 2.8 record rebuilt from a manifest (10.3): this release keeps no
  //    record image in a manifest and adopts no 2.8 record, so there is
  //    nothing to rebuild; the takeover points check the record a manifest
  //    replaces instead.
  checks.info(
    'record_rebuild',
    'not applicable: no manifest of this release carries a 2.8 record',
  );

  if (parkedAt != null) checks.info('parked_write', parkedAt);
  await marker.delete();
  if (await parkedFile.exists()) await parkedFile.delete();
  _line('FEA_VERIFY ${checks.failed.isEmpty ? 'PASS' : 'FAIL'} $_point');
  expect(checks.failed, isEmpty, reason: 'failed checks');
}

/// The download point's last checks, the app reopened after the kill (the
/// #873 path): installing every role again completes, served whole now, and
/// a file whose part the downloader held is not downloaded again.
Future<void> _checkReinstall(
  _Checks checks,
  String root,
  List<String> held,
) async {
  // `<dir>/[<model>__]<name>.part` -> `<name>`, the name the server serves.
  final heldNames = {
    for (final h in held) p.basenameWithoutExtension(h).split('__').last,
  };
  await _server('/__release');
  final before = (await _server('/__requested'))! as Map<String, dynamic>;
  final stuck = <String>[];
  for (final (role, install) in _installs(stall: true, activate: false)) {
    try {
      await install().timeout(_installLimit);
    } on TimeoutException {
      stuck.add('${role.name}: no end after ${_installLimit.inSeconds} s');
    } on Object catch (e) {
      stuck.add('${role.name}: $e');
    }
  }
  checks.check(
    'download_reinstall_completes',
    stuck.isEmpty,
    stuck.isEmpty ? 'every role installed again' : stuck.join('; '),
  );
  final now = (await _server('/__requested'))! as Map<String, dynamic>;
  final again = [
    for (final name in heldNames)
      if ((now[name] as int? ?? 0) != (before[name] as int? ?? 0)) name,
  ];
  if (heldNames.isEmpty) {
    // `dead`: the host closed the transfers, so no part is expected.
    // `finished`/`running`: the transfer the kill left must end in a held
    // part (#873), or this check proves nothing.
    final expected = _variant == 'finished' || _variant == 'running';
    checks.check(
      'download_completion_reused',
      !expected,
      'no part held (variant $_variant)',
    );
  } else {
    checks.check(
      'download_completion_reused',
      again.isEmpty,
      again.isEmpty
          ? 'held parts used, not downloaded again: $heldNames'
          : 'downloaded again although held: $again',
    );
  }
}

/// How long one install of these small files may take before it counts as
/// stuck.
const _installLimit = Duration(seconds: 120);

/// The takeover points: the model's bytes are in exactly one place that
/// answers for the name, and no 2.8 record is left beside an installed
/// manifest of the same source.
Future<void> _checkTakeover(
  _Checks checks,
  String root,
  List<InstallationManifest> own,
  List<InstallationInfo> ours,
) async {
  final record = await SharedPreferencesModelRepository().loadModel(_takeName);
  final legacyPath = await ServiceRegistry.instance.fileSystemService
      .getWriteTargetPath(_takeName);
  final legacyFile = await File(legacyPath).exists();
  final manifest = own
      .where((m) => m.files.any((f) => f.path == _takeName))
      .firstOrNull;
  final v2File =
      manifest != null &&
      await File(v2FilePath(root, manifest.installationId, _takeName)).exists();
  _line(
    'FEA_STATE takeover record=${record != null} legacyFile=$legacyFile '
    'manifest=${manifest?.state.name} v2File=$v2File',
  );
  final listed = ours.where((i) => i.files.contains(_takeName)).toList();
  final asV2 = manifest != null && v2File;
  final as28 = record != null && legacyFile;
  checks.check(
    'point_takeover_one_copy',
    (asV2 != as28) && listed.length == 1,
    'v2=$asV2 2.8=$as28 listed=$listed',
  );
  checks.check(
    'point_takeover_record_settled',
    !(asV2 && record != null) && !(record != null && !legacyFile),
    'record=${record != null} legacyFile=$legacyFile v2=$asV2',
  );
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  // Before anything reads SharedPreferences: the write phase's seams.
  final store = _ParkingStore(SharedPreferencesStorePlatform.instance);
  SharedPreferencesStorePlatform.instance = store;

  testWidgets('install storage across a process death', (_) async {
    await _readControl();
    _line('FEA_PHASE $_phase $_point $_variant');
    await _printWhere();
    switch (_phase) {
      case 'write':
        await _runWrite(store);
      case 'verify':
        await _runVerify();
      default:
        fail('the phase must be write or verify, not "$_phase"');
    }
  }, timeout: Timeout.none);
}
