// Install storage v2, PR 1: the process-death test. See ../README.md.
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/infrastructure/in_memory_model_repository.dart';
import 'package:flutter_edge_ai/src/infrastructure/io_v2_root.dart';
import 'package:flutter_edge_ai/src/infrastructure/platform_file_system_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_install_state_store.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_model_repository.dart';
import 'package:flutter_edge_ai/src/model_management/active_embedding_identity.dart';
import 'package:flutter_edge_ai/src/model_management/active_identity_store.dart';
import 'package:flutter_edge_ai/src/model_management/install_storage.dart';
import 'package:flutter_edge_ai/src/model_management/lifecycle_lane.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _phase = String.fromEnvironment('PD_PHASE');
const _killAt = int.fromEnvironment('PD_KILL_AT', defaultValue: 3);

/// `migration`: the kill falls in the first-start migration. `hook`: the
/// migration completes, then the kill falls in the manifest write that
/// follows a record write (bookkeeping of an install).
const _scenario = String.fromEnvironment(
  'PD_SCENARIO',
  defaultValue: 'migration',
);

final _a = InferenceModelSpec(
  name: 'a',
  modelSource: NetworkSource('https://h/a.task'),
  loraSource: NetworkSource('https://h/lora.bin'),
  modelType: ModelType.gemmaIt,
);
final _b = InferenceModelSpec(
  name: 'b',
  modelSource: NetworkSource('https://h/b.task'),
  modelType: ModelType.general,
);
final _e = EmbeddingModelSpec(
  name: 'e',
  modelSource: NetworkSource('https://h/e.tflite'),
  tokenizerSource: NetworkSource('https://h/sentencepiece.model'),
);
final _w = SttModelSpec(
  name: 'w',
  modelSource: NetworkSource('https://h/w.tflite'),
  tokenizerSource: NetworkSource('https://h/w.json'),
  sttModelType: SttModelType.whisper,
);

const _fileSize = 2 * 1024 * 1024;

Future<File> _hostFile(String name) async =>
    File('${(await getApplicationSupportDirectory()).path}/$name');

/// Sends SIGKILL to this process right before its [killAt]-th write since
/// it was [armed], and logs every key it writes (flushed) before writing it.
final class _KillingStore implements InstallStateStore {
  _KillingStore(this.inner, this.killAt, this.log, {this.armed = true});
  final InstallStateStore inner;
  final int killAt;
  final File log;
  bool armed;
  int writes = 0;

  Future<void> _before(String key) async {
    if (armed && ++writes == killAt) {
      debugPrint('PD killing at write $writes ($key)');
      Process.killPid(pid, ProcessSignal.sigkill);
      // Not reached.
      sleep(const Duration(seconds: 10));
    }
    await log.writeAsString('$key\n', mode: FileMode.append, flush: true);
  }

  @override
  Future<void> open() => inner.open();
  @override
  Future<String?> read(String key) => inner.read(key);
  @override
  Future<Map<String, String>> readPrefix(String prefix) =>
      inner.readPrefix(prefix);
  @override
  Future<void> put(String key, String value) async {
    await _before(key);
    await inner.put(key, value);
  }

  @override
  Future<void> remove(String key) async {
    await _before(key);
    await inner.remove(key);
  }

  @override
  Future<void> barrier() => inner.barrier();
}

/// What a 2.8 app leaves: a record and a file per installed file, and the
/// active identities.
Future<void> _seed28() async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.clear();
  final records = SharedPreferencesModelRepository();
  for (final (spec, type) in [
    (_a, repo.ModelType.inference),
    (_b, repo.ModelType.inference),
    (_e, repo.ModelType.embedding),
    (_w, repo.ModelType.stt),
  ]) {
    for (final file in spec.files) {
      await _writeModelFile(file.filename);
      await records.saveModel(_recordOf(file.filename, file.source, type));
    }
  }
  await ActiveIdentityStore.write(
    prefs,
    ActiveIdentityKind.inference,
    activeIdentityFieldsOf(_b),
  );
  await ActiveIdentityStore.write(
    prefs,
    ActiveIdentityKind.stt,
    activeIdentityFieldsOf(_w),
  );
  await const SharedPreferencesActiveEmbeddingIdentityPersistence().write(
    ActiveEmbeddingIdentityRecord.fromSpec(_e).encode(),
  );
}

repo.ModelInfo _recordOf(String id, ModelSource source, repo.ModelType type) =>
    repo.ModelInfo(
      id: id,
      source: source,
      installedAt: DateTime.utc(2026, 11, 20),
      sizeBytes: _fileSize,
      type: type,
      hasLoraWeights: false,
    );

Future<void> _writeModelFile(String name) async {
  final path = await PlatformFileSystemService().getWriteTargetPath(name);
  await File(path).create(recursive: true);
  await File(path).writeAsBytes(Uint8List(_fileSize));
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  test('phase $_phase ($_scenario)', () async {
    switch (_phase) {
      case 'kill':
        await _seed28();
        final killFile = await _hostFile('pd_kill_at.txt');
        await killFile.create(recursive: true);
        await killFile.writeAsString('$_scenario $_killAt', flush: true);
        final log = await _hostFile('pd_writes.txt');
        if (await log.exists()) await log.delete();
        final store = _KillingStore(
          SharedPreferencesInstallStateStore(),
          _killAt,
          log,
          armed: _scenario == 'migration',
        );
        await ServiceRegistry.initialize(installStateStore: store);
        await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
        if (_scenario == 'hook') {
          // An install's record write, then its manifest write: the kill
          // falls between them.
          store.armed = true;
          await _writeModelFile('x.task');
          await ServiceRegistry.instance.modelRepository.saveModel(
            _recordOf(
              'x.task',
              NetworkSource('https://h/x.task'),
              repo.ModelType.inference,
            ),
          );
        }
        debugPrint(
          'PD_RESULT no kill: fewer than $_killAt writes in $_scenario',
        );
      case 'verify':
        final [scenario, killText] = (await (await _hostFile(
          'pd_kill_at.txt',
        )).readAsString()).split(' ');
        final killAt = int.parse(killText);
        final log = await _hostFile('pd_writes.txt');
        // A kill before the first write leaves no log: nothing was written.
        final written =
            (await log.exists() ? await log.readAsLines() : <String>[])
                .where((l) => l.isNotEmpty)
                .toList();
        final prefs = await SharedPreferences.getInstance();
        await prefs.reload();
        final survivors = prefs
            .getKeys()
            .where((k) => k.startsWith(installStateNamespace))
            .map((k) => k.substring(installStateNamespace.length))
            .toSet();
        // C2: what survived is exactly the writes acknowledged before the
        // kill, the earlier ones first (no later key without every earlier).
        final acknowledged = written.toSet();
        final c2 =
            survivors.length == acknowledged.length &&
            survivors.containsAll(acknowledged);
        await ServiceRegistry.initialize();
        await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
        final storage = ServiceRegistry.instance.installStorage;
        final actual = await storage.store.readPrefix('');

        final memory = InMemoryModelRepository();
        for (final record
            in await SharedPreferencesModelRepository().listInstalled()) {
          await memory.saveModel(record);
        }
        final referenceStore = InMemoryInstallStateStore();
        final reference = InstallStorage(
          store: referenceStore,
          records: memory,
          locator: storage.builder.locator,
          bytes: storage.bytes,
          macHome: () async => storage.builder.macHome,
          lane: LifecycleLane(),
        )..activeSpecs = storage.activeSpecs;
        await reference.startUp();
        final converged = mapEquals(actual, referenceStore.snapshot);
        if (!converged) {
          for (final key in {...actual.keys, ...referenceStore.snapshot.keys}) {
            if (actual[key] != referenceStore.snapshot[key]) {
              debugPrint(
                'PD_DIFF $key\n  actual:    ${actual[key]}\n'
                '  reference: ${referenceStore.snapshot[key]}',
              );
            }
          }
        }
        final clean = (await storage.check()).isEmpty;
        debugPrint('PD_ROOT ${storage.v2Root?.path}');
        debugPrint(
          'PD_RESULT platform=${Platform.operatingSystem} scenario=$scenario '
          'killAt=$killAt acknowledged=${acknowledged.length} '
          'survived=${survivors.length} c2=$c2 converged=$converged '
          'clean=$clean keys=${actual.length}',
        );
        expect(converged, isTrue);
        expect(clean, isTrue);
        if (Platform.isAndroid) expect(c2, isTrue);
      case 'cleanup':
        final prefs = await SharedPreferences.getInstance();
        await prefs.clear();
        for (final name in ['pd_kill_at.txt', 'pd_writes.txt']) {
          final file = await _hostFile(name);
          if (await file.exists()) await file.delete();
        }
        // Only what this test wrote, by name; then the directories it made,
        // when nothing else is in them.
        final fs = PlatformFileSystemService();
        for (final name in [
          for (final spec in [_a, _b, _e, _w])
            for (final file in spec.files) file.filename,
          'x.task',
        ]) {
          final file = File(await fs.getWriteTargetPath(name));
          if (await file.exists()) await file.delete();
        }
        final root = await defaultV2RootPath();
        for (final dir in [
          '$root/installs',
          root,
          await fs.getModelStorageDirectory(),
        ]) {
          final directory = Directory(dir);
          if (await directory.exists() && await directory.list().isEmpty) {
            await directory.delete();
          }
        }
        debugPrint('PD_RESULT cleaned');
      default:
        fail('PD_PHASE must be kill, verify or cleanup');
    }
  });
}
