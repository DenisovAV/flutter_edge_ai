// Install storage v2, PR 1 (design 10.1, 10.3, 18.1, 18.2): migration
// (adoption in place) at the first start, reconciliation at every start, the
// bookkeeping hooks every mutation runs, crash points at every store write,
// and the strict test mode.
//
// Run: flutter test test/core/storage/install_storage_test.dart

import 'dart:convert';

import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/infrastructure/in_memory_model_repository.dart';
import 'package:flutter_edge_ai/src/infrastructure/legacy_artifact_locator.dart';
import 'package:flutter_edge_ai/src/model.dart';
import 'package:flutter_edge_ai/src/model_management/install_storage.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/lifecycle_lane.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/storage/artifacts.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;
import 'package:flutter_test/flutter_test.dart';

import '../../support/failing_install_state_store.dart';

/// Bytes present at the artifact keys in [present].
final class _Bytes implements ArtifactBytes {
  final Set<String> present = {};

  @override
  Future<void> settle(String key) async {}

  @override
  Future<ArtifactPresence> probe(String key) async => present.contains(key)
      ? ArtifactPresence.present
      : ArtifactPresence.absent;
}

repo.ModelInfo _record(
  String id,
  ModelSource source, {
  repo.ModelType type = repo.ModelType.inference,
  int size = 100,
  DateTime? at,
}) => repo.ModelInfo(
  id: id,
  source: source,
  installedAt: at ?? DateTime.utc(2026, 11),
  sizeBytes: size,
  type: type,
  hasLoraWeights: false,
);

final _gemma = InferenceModelSpec(
  name: 'gemma',
  modelSource: NetworkSource('https://h/gemma.task'),
  loraSource: NetworkSource('https://h/lora.bin'),
  modelType: ModelType.gemmaIt,
);

final _embedder = EmbeddingModelSpec(
  name: 'b',
  modelSource: NetworkSource('https://h/b.tflite'),
  tokenizerSource: NetworkSource('https://h/tok.model'),
);

final _stt = SttModelSpec(
  name: 'w',
  modelSource: NetworkSource('https://h/w.tflite'),
  tokenizerSource: NetworkSource('https://h/w.json'),
  sttModelType: SttModelType.whisper,
);

final _tts = TtsModelSpec(
  name: 'm',
  sources: [
    NetworkSource('https://h/m/model.tflite'),
    NetworkSource('https://h/m/config.json'),
  ],
  ttsModelType: TtsModelType.matcha,
);

repo.ModelType _type(ModelSpec spec) =>
    repo.ModelType.values.byName(spec.type.name);

/// The records a 2.8 install of [spec] leaves.
List<repo.ModelInfo> _recordsOf(ModelSpec spec) => [
  for (final file in spec.files)
    _record(file.filename, file.source, type: _type(spec)),
];

void main() {
  late InMemoryModelRepository records;
  late InMemoryInstallStateStore state;
  late _Bytes bytes;
  late List<ModelSpec> actives;

  InstallStorage storage([InstallStateStore? store]) => InstallStorage(
    store: store ?? state,
    records: records,
    locator: LegacyArtifactLocator.native(
      bundledResourcesAreCopies: () => false,
    ),
    bytes: bytes,
    lane: LifecycleLane(),
  )..activeSpecs = () => actives;

  Future<void> install(ModelSpec spec) async {
    for (final r in _recordsOf(spec)) {
      await records.saveModel(r);
      bytes.present.add('legacy:${r.id}');
    }
  }

  Future<Map<String, InstallationManifest>> manifests(InstallStorage s) async =>
      {
        for (final stored in await s.manifests.readAll())
          if (stored case OwnManifest(:final manifest))
            manifest.installationId: manifest,
      };

  setUp(() {
    records = InMemoryModelRepository();
    state = InMemoryInstallStateStore();
    bytes = _Bytes();
    actives = [];
    InstallStorageTestMode.strict = false;
  });

  tearDown(() => InstallStorageTestMode.strict = false);

  group('migration (10.1)', () {
    test('exact manifests for the active models, with the id a fresh install '
        'gives, legacy ones for every other record, then the marker', () async {
      for (final spec in [_gemma, _embedder, _stt, _tts]) {
        await install(spec);
      }
      await records.saveModel(
        _record('old.task', NetworkSource('https://h/old.task')),
      );
      actives = [_gemma, _embedder, _stt, _tts];
      final s = storage();
      final findings = await s.startUp();
      expect(findings, isNotEmpty);
      final all = await manifests(s);
      final byRecords = {
        for (final r in await records.listInstalled()) r.id: r,
      };
      for (final spec in actives) {
        final id = s.builder.exactId(spec, byRecords)!;
        final m = all[id]!;
        expect(m.state, InstallationState.installed);
        expect(m.role, spec.type.name);
        expect(m.displayName, spec.name);
        expect(m.files.map((f) => f.path), spec.files.map((f) => f.filename));
        for (final f in m.files) {
          expect(f.artifact, 'legacy:${f.path}');
          expect(f.record, jsonDecode(jsonEncode(byRecords[f.path]!.toJson())));
        }
      }
      final gemma = all[s.builder.exactId(_gemma, byRecords)]!;
      expect(gemma.files.map((f) => (f.role, f.required)), [
        ('model', true),
        ('lora', false),
      ]);
      final legacy = all.values.where(
        (m) => m.state == InstallationState.legacy && m.legacyHolderFor == null,
      );
      expect(legacy.map((m) => m.displayName), ['old.task']);
      // Q4: the LoRA of the active model is held for old.task, which may
      // have used it before 2.9.0.
      final holder = all.values.singleWhere((m) => m.legacyHolderFor != null);
      expect(holder.files.single.path, 'gemma__lora.bin');
      expect(holder.legacyHolderFor, [legacy.single.installationId]);
      expect(legacy.single.identity, isNull);
      expect(await s.manifests.readMarker(), isNotNull);
      expect(s.started, isTrue);
    });

    test(
      'ORT-GenAI members: one legacy manifest per directory, which owns it',
      () async {
        for (final name in [
          'genai_config.json',
          'model.onnx',
          'tokenizer.json',
        ]) {
          await records.saveModel(
            _record('phi/$name', NetworkSource('https://h/phi/$name')),
          );
        }
        final s = storage();
        await s.startUp();
        final all = (await manifests(s)).values.toList();
        expect(all, hasLength(1));
        expect(all.single.ownsDirectory, 'phi');
        expect(all.single.displayName, 'phi');
        expect(all.single.files.map((f) => f.role).toSet(), {'member'});
        expect(all.single.files, hasLength(3));
      },
    );

    test('Q4: the active embedder\'s tokenizer gets a legacy holder for the '
        'other embedders adopted as legacy', () async {
      await install(_embedder);
      await records.saveModel(
        _record(
          'a.tflite',
          NetworkSource('https://h/a.tflite'),
          type: repo.ModelType.embedding,
        ),
      );
      actives = [_embedder];
      final s = storage();
      await s.startUp();
      final all = (await manifests(s)).values.toList();
      final holder = all.singleWhere((m) => m.legacyHolderFor != null);
      final siblings = all.where(
        (m) => m.state == InstallationState.legacy && m.legacyHolderFor == null,
      );
      expect(holder.files.single.path, _embedder.files[1].filename);
      expect(holder.legacyHolderFor, [siblings.single.installationId]);
    });

    test('a second start finds nothing and writes nothing', () async {
      await install(_embedder);
      await records.saveModel(
        _record('old.task', NetworkSource('https://h/old.task')),
      );
      actives = [_embedder];
      await storage().startUp();
      final before = Map.of(state.snapshot);
      final again = await storage().startUp();
      expect(again, isEmpty);
      expect(state.snapshot, before);
    });

    test(
      'a kill at any store write converges at the next start on what an '
      'uninterrupted migration writes, and the marker is written last',
      () async {
        await install(_gemma);
        await install(_embedder);
        await records.saveModel(
          _record(
            'a.tflite',
            NetworkSource('https://h/a.tflite'),
            type: repo.ModelType.embedding,
          ),
        );
        for (final r in [
          _record(
            'phi/genai_config.json',
            NetworkSource('https://h/phi/genai_config.json'),
          ),
          _record('phi/model.onnx', NetworkSource('https://h/phi/model.onnx')),
        ]) {
          await records.saveModel(r);
        }
        actives = [_gemma, _embedder];
        final reference = InMemoryInstallStateStore();
        final counting = FailingInstallStateStore(reference);
        await storage(counting).startUp();
        final total = counting.writes;
        expect(total, greaterThan(4));
        expect(reference.snapshot.keys.last, 'store');

        InstallStorageTestMode.strict = true;
        for (var n = 1; n <= total; n++) {
          state = InMemoryInstallStateStore();
          final failing = FailingInstallStateStore(state, failAtWrite: n);
          await expectLater(
            storage(failing).startUp(),
            throwsA(isA<InstallStateWriteException>()),
            reason: 'write $n',
          );
          expect(
            state.snapshot.containsKey('store'),
            isFalse,
            reason: 'write $n',
          );
          await storage().startUp();
          expect(
            state.snapshot,
            reference.snapshot,
            reason: 'killed at write $n',
          );
        }
      },
    );

    test(
      'a foreign manifest is kept byte for byte, a corrupt one removed',
      () async {
        const foreignRaw =
            '{"schema":2,"installationId":"decision:0000000000000001","role":"decision","rev":1,"files":[{"path":"l.task","role":"model","artifact":"v2:decision:0000000000000001/l.task"}],"future":true}';
        await state.put('inst_decision:0000000000000001', foreignRaw);
        await state.put('inst_stt:0000000000000002', '{oops');
        final s = storage();
        await s.startUp();
        expect(state.snapshot['inst_decision:0000000000000001'], foreignRaw);
        expect(
          state.snapshot.containsKey('inst_stt:0000000000000002'),
          isFalse,
        );
      },
    );
  });

  group('reconciliation (10.3)', () {
    late InstallStorage s;
    Future<InstallationManifest> only(String role) async => (await manifests(
      s,
    )).values.singleWhere((m) => m.role == role && m.legacyHolderFor == null);

    setUp(() async {
      await install(_embedder);
      actives = [_embedder];
      s = storage();
      await s.startUp();
      actives = [];
    });

    test('a same-source rewrite holds; the record image follows', () async {
      final modelFile = _embedder.files.first.filename;
      await records.saveModel(
        _record(
          modelFile,
          _embedder.modelSource,
          type: repo.ModelType.embedding,
          at: DateTime.utc(2027),
        ),
      );
      final findings = await storage().startUp();
      expect(findings.map((f) => f.kind), ['recordDrift']);
      final m = await only('embedding');
      expect(m.state, InstallationState.installed);
      expect(m.files.first.record!['installedAt'], startsWith('2027'));
    });

    test('a record written from another source damages the manifest and is '
        'adopted on its own', () async {
      final modelFile = _embedder.files.first.filename;
      await records.saveModel(
        _record(
          modelFile,
          NetworkSource('https://other/b.tflite'),
          type: repo.ModelType.embedding,
        ),
      );
      await storage().startUp();
      final all = (await manifests(s)).values.toList();
      final damaged = all.singleWhere(
        (m) => m.state == InstallationState.damaged,
      );
      expect(damaged.files.map((f) => f.path), [_embedder.files[1].filename]);
      final adopted = all.singleWhere(
        (m) => m.state == InstallationState.legacy,
      );
      expect(adopted.files.single.source['url'], 'https://other/b.tflite');
    });

    test(
      'a lost record whose bytes are there is rebuilt from its image',
      () async {
        final modelFile = _embedder.files.first.filename;
        final before = (await records.loadModel(modelFile))!.toJson();
        await records.deleteModel(modelFile);
        final findings = await storage().startUp();
        expect(findings.map((f) => f.kind), ['recordRebuilt']);
        expect((await records.loadModel(modelFile))!.toJson(), before);
        expect((await only('embedding')).state, InstallationState.installed);
      },
    );

    test('a record and bytes 2.8 uninstalled while downgraded: the manifest '
        'is deleted', () async {
      for (final file in _embedder.files) {
        await records.deleteModel(file.filename);
        bytes.present.remove('legacy:${file.filename}');
      }
      await storage().startUp();
      expect(await manifests(s), isEmpty);
    });

    test('a required file gone damages, an optional one is dropped', () async {
      await install(_gemma);
      actives = [_gemma];
      await storage().startUp();
      actives = [];
      final lora = _gemma.files[1].filename;
      await records.deleteModel(lora);
      bytes.present.remove('legacy:$lora');
      await storage().startUp();
      final g = await only('inference');
      expect(g.state, InstallationState.installed);
      expect(g.files.map((f) => f.path), [_gemma.files.first.filename]);

      final tok = _embedder.files[1].filename;
      await records.deleteModel(tok);
      bytes.present.remove('legacy:$tok');
      await storage().startUp();
      final e = await only('embedding');
      expect(e.state, InstallationState.damaged);
      expect(e.files.map((f) => f.path), [_embedder.files.first.filename]);
    });
  });

  group('bookkeeping hooks', () {
    late InstallStorage s;
    setUp(() async {
      s = storage();
      await s.startUp();
      InstallStorageTestMode.strict = true;
    });

    Future<void> hookedInstall(ModelSpec spec) async {
      for (final r in _recordsOf(spec)) {
        await records.saveModel(r);
        bytes.present.add('legacy:${r.id}');
        await s.recordSaved(r);
      }
    }

    test('an install and its activation leave one exact manifest, nothing to '
        'reconcile', () async {
      await hookedInstall(_embedder);
      expect((await manifests(s)).values.map((m) => m.state).toSet(), {
        InstallationState.legacy,
      });
      actives = [_embedder];
      await s.recordActivated(_embedder);
      final all = (await manifests(s)).values.toList();
      expect(all.single.state, InstallationState.installed);
      expect(await s.check(), isEmpty);
    });

    test('removing a spec drops its manifest; a file another manifest uses '
        'stays referenced', () async {
      final shared = InferenceModelSpec(
        name: 'b-as-llm',
        modelSource: _embedder.modelSource,
        modelType: ModelType.general,
      );
      await hookedInstall(_embedder);
      actives = [_embedder];
      await s.recordActivated(_embedder);
      await s.recordActivated(shared);
      actives = [shared];
      // The embedder's uninstall keeps the file the LLM reads.
      final tok = _embedder.files[1].filename;
      await records.deleteModel(tok);
      await s.recordDeleted(tok);
      await s.recordRemoved(_embedder);
      final all = (await manifests(s)).values.toList();
      expect(all.single.role, 'inference');
      expect(await s.check(), isEmpty);
    });

    test('a record deleted by name: every manifest loses it', () async {
      await hookedInstall(_gemma);
      actives = [_gemma];
      await s.recordActivated(_gemma);
      final lora = _gemma.files[1].filename;
      await records.deleteModel(lora);
      await s.recordDeleted(lora);
      final g = (await manifests(s)).values.single;
      expect(g.files.map((f) => f.path), [_gemma.files.first.filename]);
      expect(g.state, InstallationState.installed);
      final model = _gemma.files.first.filename;
      await records.deleteModel(model);
      await s.recordDeleted(model);
      expect(await manifests(s), isEmpty);
    });

    test(
      'strict mode: a record written past the hooks fails the check',
      () async {
        await records.saveModel(
          _record('sneaky.task', NetworkSource('https://h/s.task')),
        );
        await expectLater(s.verify('test'), throwsStateError);
      },
    );

    test('the hooks wait for startUp', () async {
      final fresh = storage(InMemoryInstallStateStore());
      await fresh.recordSaved(
        _record('x.task', NetworkSource('https://h/x.task')),
      );
      expect(fresh.started, isFalse);
    });
  });

  test('the fea_v2_ namespace with 10 installs (design C8; measured)', () async {
    final store = InMemoryInstallStateStore();
    final s = storage(store);
    for (var i = 0; i < 10; i++) {
      final spec = EmbeddingModelSpec(
        name: 'embedder-$i',
        modelSource: NetworkSource(
          'https://huggingface.co/litert-community/embeddinggemma-300m/resolve/main/embeddinggemma-300M_seq1024_mixed-precision-$i.tflite',
        ),
        tokenizerSource: NetworkSource(
          'https://huggingface.co/litert-community/embeddinggemma-300m/resolve/main/sentencepiece.model',
        ),
      );
      await install(spec);
      actives = [spec];
      await s.startUp();
      await s.recordActivated(spec);
    }
    final units = store.snapshot.entries.fold<int>(
      0,
      (sum, e) =>
          sum + installStateNamespace.length + e.key.length + e.value.length,
    );
    // ignore: avoid_print
    print(
      'fea_v2_ namespace with 10 installs: $units UTF-16 code units, '
      '${store.snapshot.length} keys',
    );
    expect(
      store.snapshot.keys.where((k) => k.startsWith('inst_')),
      hasLength(10),
    );
    expect(units, lessThan(maxNamespaceLength ~/ 50));
  });
}
