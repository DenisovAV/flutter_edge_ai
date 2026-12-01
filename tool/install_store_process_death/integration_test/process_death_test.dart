// Install storage v2, PR 1: the process-death test. See ../README.md.
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/infrastructure/in_memory_model_repository.dart';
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

Future<File> _killFile() async =>
    File('${(await getApplicationSupportDirectory()).path}/pd_kill_at.txt');

/// Sends SIGKILL to this process right before its [killAt]-th write.
final class _KillingStore implements InstallStateStore {
  _KillingStore(this.inner, this.killAt);
  final InstallStateStore inner;
  final int killAt;
  int writes = 0;

  void _maybeKill() {
    writes++;
    if (writes == killAt) {
      debugPrint('PD killing at write $writes');
      Process.killPid(pid, ProcessSignal.sigkill);
      // Not reached.
      sleep(const Duration(seconds: 10));
    }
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
    _maybeKill();
    await inner.put(key, value);
  }

  @override
  Future<void> remove(String key) async {
    _maybeKill();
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
  final fs = PlatformFileSystemService();
  for (final (spec, type) in [
    (_a, repo.ModelType.inference),
    (_b, repo.ModelType.inference),
    (_e, repo.ModelType.embedding),
    (_w, repo.ModelType.stt),
  ]) {
    for (final file in spec.files) {
      final path = await fs.getWriteTargetPath(file.filename);
      await File(path).create(recursive: true);
      await File(path).writeAsBytes(Uint8List(2 * 1024 * 1024));
      await records.saveModel(
        repo.ModelInfo(
          id: file.filename,
          source: file.source,
          installedAt: DateTime.utc(2026, 11, 20),
          sizeBytes: 2 * 1024 * 1024,
          type: type,
          hasLoraWeights: false,
        ),
      );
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

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  test('phase $_phase', () async {
    switch (_phase) {
      case 'kill':
        await _seed28();
        final marker = await _killFile();
        await marker.create(recursive: true);
        await marker.writeAsString('$_killAt', flush: true);
        await ServiceRegistry.initialize(
          installStateStore: _KillingStore(
            SharedPreferencesInstallStateStore(),
            _killAt,
          ),
        );
        await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
        debugPrint(
          'PD_RESULT no kill: the migration wrote fewer than '
          '$_killAt keys',
        );
      case 'verify':
        final killAt = int.parse(await (await _killFile()).readAsString());
        final prefs = await SharedPreferences.getInstance();
        await prefs.reload();
        final survived = prefs
            .getKeys()
            .where((k) => k.startsWith(installStateNamespace))
            .length;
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
          macHome: storage.builder.macHome,
          lane: LifecycleLane(),
        )..activeSpecs = storage.activeSpecs;
        await reference.startUp();
        final converged = mapEquals(actual, referenceStore.snapshot);
        final clean = (await storage.check()).isEmpty;
        if (!converged) {
          for (final key in {...actual.keys, ...referenceStore.snapshot.keys}) {
            if (actual[key] != referenceStore.snapshot[key]) {
              debugPrint(
                'PD_DIFF $key\n  actual:    ${actual[key]}\n  reference: ${referenceStore.snapshot[key]}',
              );
            }
          }
        }
        debugPrint(
          'PD_RESULT platform=${Platform.operatingSystem} killAt=$killAt '
          'acknowledged=${killAt - 1} survived=$survived '
          'converged=$converged clean=$clean keys=${actual.length}',
        );
        expect(converged, isTrue);
        expect(clean, isTrue);
        if (Platform.isAndroid) expect(survived, killAt - 1);
      default:
        fail('PD_PHASE must be kill or verify');
    }
  });
}
