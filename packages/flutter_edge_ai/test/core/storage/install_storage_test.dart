// Install storage v2, PR 1 (design 10.1, 10.3, 18.1, 18.2): migration
// (adoption in place) at the first start, reconciliation at every start, the
// bookkeeping hooks every mutation runs, crash points at every store write of
// migration and of each hook, and the strict test mode.
//
// Run: flutter test test/core/storage/install_storage_test.dart

import 'dart:async';
import 'dart:convert';

import 'package:fake_async/fake_async.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/infrastructure/bookkept_model_repository.dart';
import 'package:flutter_edge_ai/src/infrastructure/in_memory_model_repository.dart';
import 'package:flutter_edge_ai/src/infrastructure/legacy_artifact_locator.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_model_repository.dart';
import 'package:flutter_edge_ai/src/model.dart';
import 'package:flutter_edge_ai/src/model_management/install_storage.dart';
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart';
import 'package:flutter_edge_ai/src/model_management/lifecycle_lane.dart';
import 'package:flutter_edge_ai/src/model_management/manifest_builders.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/storage/artifacts.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart' as repo;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/failing_install_state_store.dart';

const _size = 100;

/// Files at artifact keys, with their sizes; any other key probes absent,
/// or unknown when [unknown] says so.
final class _Bytes implements ArtifactBytes {
  final Map<String, int> files = {};
  final Set<String> unknown = {};

  @override
  Future<void> settle(String key) async {}

  @override
  Future<ArtifactProbe> probe(String key) async {
    if (unknown.contains(key)) return ArtifactProbe.unknown;
    final size = files[key];
    return size == null
        ? ArtifactProbe.absent
        : ArtifactProbe(ArtifactPresence.present, sizeBytes: size);
  }
}

repo.ModelInfo _record(
  String id,
  ModelSource source, {
  repo.ModelType type = repo.ModelType.inference,
  int size = _size,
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

final _tts = TtsModelSpec.fromManifest(
  name: 'm',
  ttsModelType: TtsModelType.matcha,
  sourceFor: (file) => NetworkSource('https://h/matcha/$file'),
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

  InstallStorage storage([
    InstallStateStore? store,
    repo.ModelRepository? withRecords,
  ]) => InstallStorage(
    store: store ?? state,
    records: withRecords ?? records,
    locator: LegacyArtifactLocator.native(
      bundledResourcesAreCopies: () => false,
    ),
    bytes: bytes,
    lane: LifecycleLane(),
  )..activeSpecs = () => actives;

  /// What a 2.8 install of [spec] leaves: records and files, no manifest.
  Future<void> install28(ModelSpec spec) async {
    for (final r in _recordsOf(spec)) {
      await records.saveModel(r);
      bytes.files['legacy:${r.id}'] = r.sizeBytes;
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
    InstallStorageTestMode.strict = true;
  });

  tearDown(() => InstallStorageTestMode.strict = true);

  group('migration (10.1)', () {
    test('exact manifests for the active models, with the id a fresh install '
        'gives, legacy ones for every other record, then the marker', () async {
      for (final spec in [_gemma, _embedder, _stt, _tts]) {
        await install28(spec);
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
        expect(m.identity, ManifestBuilder.identityOf(spec));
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
      expect(legacy.single.identity, isNull);
      // Q4: the LoRA of the active model is held for old.task, which may
      // have used it before 2.9.0.
      final holder = all.values.singleWhere((m) => m.legacyHolderFor != null);
      expect(holder.files.single.path, 'gemma__lora.bin');
      expect(holder.legacyHolderFor, [legacy.single.installationId]);
      final marker = (await s.manifests.readMarker())!;
      expect((marker.schema, marker.steps), (1, migrationSteps));
      expect(s.started, isTrue);
    });

    test(
      'the manifest identity holds no source: paths, family, file type',
      () async {
        expect(ManifestBuilder.identityOf(_gemma), {
          'family': 'gemmaIt',
          'fileType': 'task',
          'model': 'gemma.task',
          'lora': 'gemma__lora.bin',
        });
        expect(ManifestBuilder.identityOf(_embedder), {
          'model': 'b.tflite',
          'tokenizer': 'b__tok.model',
          'modelFilenameExplicit': false,
          'tokenizerFilenameExplicit': false,
        });
        expect(ManifestBuilder.identityOf(_stt), {
          'family': 'whisper',
          'model': 'w.tflite',
          'tokenizer': 'w__w.json',
        });
        expect(ManifestBuilder.identityOf(_tts), {
          'family': 'matcha',
          'name': 'm',
        });
      },
    );

    test('a spec restored through FileSources has the id and the identity '
        'of the one that installed it: no rewrite at the next start', () async {
      await install28(_tts);
      actives = [_tts];
      await storage().startUp();
      final before = Map.of(state.snapshot);
      // MobileModelManager._restoreActiveTtsModel reads every file through
      // a FileSource at its installed path.
      final restored = TtsModelSpec.fromManifest(
        name: 'm',
        ttsModelType: TtsModelType.matcha,
        sourceFor: (file) => FileSource('/storage/root/$file'),
      );
      actives = [restored];
      final s = storage();
      expect(await s.startUp(), isEmpty);
      expect(state.snapshot, before);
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

    test('a second start finds nothing and writes nothing', () async {
      await install28(_embedder);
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

    test('a marker of fewer steps runs the migration again (holders); one of '
        'every step does not', () async {
      await install28(_embedder);
      await records.saveModel(
        _record(
          'a.tflite',
          NetworkSource('https://h/a.tflite'),
          type: repo.ModelType.embedding,
        ),
      );
      actives = [_embedder];
      await state.put('store', jsonEncode({'schema': 1, 'steps': 0}));
      await storage().startUp();
      expect(
        (await manifests(
          storage(),
        )).values.where((m) => m.legacyHolderFor != null),
        hasLength(1),
      );
      expect(jsonDecode(state.snapshot['store']!)['steps'], migrationSteps);
    });

    test(
      'a kill at any store write converges at the next start on what an '
      'uninterrupted migration writes, and the marker is written last',
      () async {
        await install28(_gemma);
        await install28(_embedder);
        await records.saveModel(
          _record(
            'a.tflite',
            NetworkSource('https://h/a.tflite'),
            type: repo.ModelType.embedding,
          ),
        );
        for (final name in ['genai_config.json', 'model.onnx']) {
          await records.saveModel(
            _record('phi/$name', NetworkSource('https://h/phi/$name')),
          );
        }
        actives = [_gemma, _embedder];
        final reference = InMemoryInstallStateStore();
        final counting = FailingInstallStateStore(reference);
        await storage(counting).startUp();
        final total = counting.writes;
        expect(total, greaterThan(4));
        expect(reference.snapshot.keys.last, 'store');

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
            '{"schema":2,"installationId":"decision:0000000000000001","role":"decision","rev":1,"files":[{"path":"l.task","role":"model","artifact":"v2:0000000000000001/l.task"}],"future":true}';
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

    test('outside strict mode one item that fails does not stop the pass: '
        'no marker, a finding, and the next start finishes', () async {
      InstallStorageTestMode.strict = false;
      await install28(_embedder);
      await records.saveModel(
        _record('old.task', NetworkSource('https://h/old.task')),
      );
      actives = [_embedder];
      // The 1st write fails: one item; the others go on.
      final failing = FailingInstallStateStore(state, failAtWrite: 1);
      final findings = await storage(failing).startUp();
      expect(
        findings.map((f) => f.kind),
        contains(ReconcileFindingKind.itemFailed),
      );
      expect(state.snapshot.containsKey('store'), isFalse);
      expect(
        state.snapshot.keys.where((k) => k.startsWith('inst_')),
        isNotEmpty,
      );
      InstallStorageTestMode.strict = true;
      await storage().startUp();
      expect(state.snapshot.containsKey('store'), isTrue);
    });
    test('item 32: a marker that cannot be written is one failed item: the '
        'session is not degraded, and the next start writes it', () async {
      InstallStorageTestMode.strict = false;
      await install28(_embedder);
      actives = [_embedder];
      final reference = InMemoryInstallStateStore();
      final counting = FailingInstallStateStore(reference);
      await storage(counting).startUp();
      // The marker is the migration's last write.
      final failing = FailingInstallStateStore(
        state,
        failAtWrite: counting.writes,
      );
      final s = storage(failing);
      final findings = await s.startUp();
      expect(findings.where((f) => f.kind == ReconcileFindingKind.itemFailed), [
        isA<ReconcileFinding>().having((f) => f.subject, 'subject', 'marker'),
      ]);
      expect(s.degraded, isFalse);
      expect(state.snapshot.containsKey('store'), isFalse);
      InstallStorageTestMode.strict = true;
      await storage().startUp();
      expect(state.snapshot, reference.snapshot);
    });

    test('item 32: exactIdOf is null when another writer rewrote a file of '
        'the spec from another source', () async {
      await install28(_embedder);
      final s = storage();
      await s.startUp();
      expect(await s.exactIdOf(_embedder), isNotNull);
      final tokenizer = _embedder.files.last.filename;
      await records.saveModel(
        _record(
          tokenizer,
          NetworkSource('https://other/tok.model'),
          type: repo.ModelType.embedding,
        ),
      );
      expect(await s.exactIdOf(_embedder), isNull);
    });

    test('item 36: with a record gone, exactIdOf takes the one damaged exact '
        'manifest of the spec\'s identity holding only its files from their '
        'sources; another source or two candidates give null', () async {
      await install28(_stt);
      actives = [_stt];
      final s = storage();
      await s.startUp();
      final exact = (await manifests(s)).values.single;
      final kept = BookkeptModelRepository(records, s);
      final tokenizer = _stt.files.last.filename;
      final model = _stt.files.first.filename;
      await kept.deleteModel(tokenizer);
      expect(await s.exactIdOf(_stt), exact.installationId);

      // A second manifest of the same identity: no candidate is taken.
      final twin = InstallationManifest.tryParse({
        ...(await manifests(s))[exact.installationId]!.toJson(),
        'installationId': 'stt:00000000000000ff',
      }, 'stt:00000000000000ff')!;
      await s.manifests.put(twin);
      expect(await s.exactIdOf(_stt), isNull);
      await s.manifests.delete(twin.installationId);
      expect(await s.exactIdOf(_stt), exact.installationId);

      // Its record gone too: the image the manifest keeps of it decides.
      final live = (await records.loadModel(model))!;
      await records.deleteModel(model);
      expect(await s.exactIdOf(_stt), exact.installationId);
      final damaged = (await manifests(s))[exact.installationId]!;
      await s.manifests.put(
        damaged.copyWith(
          rev: damaged.rev + 1,
          files: [
            for (final f in damaged.files)
              f.copyWith(
                record: {
                  ...f.record!,
                  'source': {'type': 'network', 'url': 'https://other/w'},
                },
              ),
          ],
        ),
      );
      expect(await s.exactIdOf(_stt), isNull);
      await s.manifests.put(damaged.copyWith(rev: damaged.rev + 2));
      await records.saveModel(live);

      // The file it still names, rewritten from another source: not this
      // spec's manifest any more.
      await records.saveModel(
        _record(
          model,
          NetworkSource('https://other/w.tflite'),
          type: repo.ModelType.stt,
        ),
      );
      expect(await s.exactIdOf(_stt), isNull);
    });

    test('item 48: a record image that does not read back is said and taken '
        'as not the spec\'s; a strict test fails on it', () {
      const file = ManifestFile(
        path: 'x.task',
        role: 'model',
        required: true,
        source: {'type': 'network', 'url': 'https://h/x.task'},
        artifact: 'legacy:x.task',
        sizeBytes: 1,
        record: {'id': 'x.task', 'source': 7},
      );
      expect(() => InstallStorage.debugImageRecord(file), throwsA(anything));
      InstallStorageTestMode.strict = false;
      final said = <String>[];
      final print = debugPrint;
      debugPrint = (message, {wrapWidth}) => said.add(message ?? '');
      try {
        expect(InstallStorage.debugImageRecord(file), isNull);
      } finally {
        debugPrint = print;
      }
      expect(said.single, contains('record image of x.task'));
    });

    test('item 25: adoption is one item per record and per directory: one '
        'orphan whose write fails holds back no other, and a retry '
        'converges', () async {
      InstallStorageTestMode.strict = false;
      for (final id in ['a.task', 'b.task', 'd/x', 'd/y']) {
        await records.saveModel(_record(id, NetworkSource('https://h/$id')));
      }
      // Count the writes of a clean pass, then fail the first adoption's.
      final reference = InMemoryInstallStateStore();
      final counting = FailingInstallStateStore(reference);
      await storage(counting).startUp();
      final adoptions = reference.snapshot.keys
          .where((k) => k.startsWith('inst_'))
          .length;
      expect(adoptions, 3);
      final failing = FailingInstallStateStore(state, failAtWrite: 1);
      final findings = await storage(failing).startUp();
      expect(
        findings.where((f) => f.kind == ReconcileFindingKind.itemFailed),
        hasLength(1),
      );
      // The two other adoptions were written.
      expect(
        state.snapshot.keys.where((k) => k.startsWith('inst_')),
        hasLength(adoptions - 1),
      );
      expect(state.snapshot.containsKey('store'), isFalse);
      InstallStorageTestMode.strict = true;
      await storage().startUp();
      expect(state.snapshot, reference.snapshot);
    });
  });

  group('reconciliation (10.3)', () {
    late InstallStorage s;
    Future<InstallationManifest> only(String role) async => (await manifests(
      s,
    )).values.singleWhere((m) => m.role == role && m.legacyHolderFor == null);

    setUp(() async {
      await install28(_embedder);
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
      expect(findings.map((f) => f.kind), [ReconcileFindingKind.recordDrift]);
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

    test('a record rewritten at another size damages the manifest', () async {
      final modelFile = _embedder.files.first.filename;
      await records.saveModel(
        _record(
          modelFile,
          _embedder.modelSource,
          type: repo.ModelType.embedding,
          size: _size + 1,
        ),
      );
      final findings = await storage().startUp();
      expect(
        findings.map((f) => f.kind),
        contains(ReconcileFindingKind.fingerprintFailed),
      );
      expect(
        (await manifests(
          s,
        )).values.any((m) => m.state == InstallationState.damaged),
        isTrue,
      );
    });

    group('a lost record is rebuilt only for core\'s own file, there, at the '
        "image's size (10.3 as changed in PR 1)", () {
      late String modelFile;
      late Map<String, dynamic> before;
      setUp(() async {
        modelFile = _embedder.files.first.filename;
        before = (await records.loadModel(modelFile))!.toJson();
        await records.deleteModel(modelFile);
      });

      test('legacy:, present, same size: rebuilt', () async {
        final findings = await storage().startUp();
        expect(findings.map((f) => f.kind), [
          ReconcileFindingKind.recordRebuilt,
        ]);
        expect((await records.loadModel(modelFile))!.toJson(), before);
        expect((await only('embedding')).state, InstallationState.installed);
      });

      for (final (name, change) in <(String, void Function(String key))>[
        ('another size', (key) => bytes.files[key] = _size + 1),
        ('a probe that cannot tell', (key) => bytes.unknown.add(key)),
        ('absent', (key) => bytes.files.remove(key)),
      ]) {
        test('$name: detached, no record written', () async {
          change('legacy:$modelFile');
          final findings = await storage().startUp();
          expect(
            findings.map((f) => f.kind),
            containsAll([
              ReconcileFindingKind.referenceFailed,
              ReconcileFindingKind.manifestDamaged,
            ]),
          );
          expect(await records.loadModel(modelFile), isNull);
          expect((await only('embedding')).state, InstallationState.damaged);
        });
      }

      test('on Windows (a shared legacy root): never rebuilt', () async {
        final windows = InstallStorage(
          store: state,
          records: records,
          locator: LegacyArtifactLocator.native(
            bundledResourcesAreCopies: () => false,
          ),
          bytes: bytes,
          lane: LifecycleLane(),
          rebuildLegacyRecords: false,
        );
        await windows.startUp();
        expect(await records.loadModel(modelFile), isNull);
      });
    });

    test('a fromFile (app:) record lost is never rebuilt: the app\'s file '
        'stays, its install does not come back', () async {
      final app = InferenceModelSpec(
        name: 'own',
        modelSource: FileSource('/data/app/own.task'),
        modelType: ModelType.general,
      );
      await records.saveModel(
        _record('own.task', FileSource('/data/app/own.task')),
      );
      bytes.files['app:/data/app/own.task'] = _size;
      actives = [app];
      await storage().startUp();
      actives = [];
      await records.deleteModel('own.task');
      await storage().startUp();
      expect(await records.loadModel('own.task'), isNull);
      expect(
        (await manifests(s)).values.where((m) => m.role == 'inference'),
        isEmpty,
      );
    });

    test('a record and bytes 2.8 uninstalled while downgraded: the manifest '
        'is deleted', () async {
      for (final file in _embedder.files) {
        await records.deleteModel(file.filename);
        bytes.files.remove('legacy:${file.filename}');
      }
      await storage().startUp();
      expect(await manifests(s), isEmpty);
    });

    test('a required file gone damages, an optional one is dropped', () async {
      await install28(_gemma);
      actives = [_gemma];
      await storage().startUp();
      actives = [];
      final lora = _gemma.files[1].filename;
      await records.deleteModel(lora);
      bytes.files.remove('legacy:$lora');
      await storage().startUp();
      final g = await only('inference');
      expect(g.state, InstallationState.installed);
      expect(g.files.map((f) => f.path), [_gemma.files.first.filename]);

      final tok = _embedder.files[1].filename;
      await records.deleteModel(tok);
      bytes.files.remove('legacy:$tok');
      await storage().startUp();
      final e = await only('embedding');
      expect(e.state, InstallationState.damaged);
      expect(e.files.map((f) => f.path), [_embedder.files.first.filename]);
    });

    test('a record a later release wrote over an adopted file: the reference '
        'is detached, the foreign record kept byte for byte', () async {
      SharedPreferences.setMockInitialValues({});
      final prefsRecords = SharedPreferencesModelRepository();
      final x = _record('x.task', NetworkSource('https://h/x.task'));
      await prefsRecords.saveModel(x);
      bytes.files['legacy:x.task'] = _size;
      state = InMemoryInstallStateStore();
      await storage(state, prefsRecords).startUp();
      expect(await manifests(storage(state, prefsRecords)), hasLength(1));
      const foreign =
          '{"id":"x.task","type":"ModelType.imageGen","installedAt":"2027-01-01T00:00:00.000","sizeBytes":1,"hasLoraWeights":false,"source":{"type":"network","url":"https://h/f"}}';
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('model_x.task', foreign);
      await storage(state, prefsRecords).startUp();
      expect(await manifests(storage(state, prefsRecords)), isEmpty);
      expect(prefs.getString('model_x.task'), foreign);
    });
  });

  group('bookkeeping hooks', () {
    late InstallStorage s;
    late BookkeptModelRepository kept;
    setUp(() async {
      s = storage();
      await s.startUp();
      kept = BookkeptModelRepository(records, s);
    });

    Future<void> hookedInstall(ModelSpec spec) async {
      for (final r in _recordsOf(spec)) {
        await kept.saveModel(r);
        bytes.files['legacy:${r.id}'] = r.sizeBytes;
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

    test('removing a spec drops its manifest by its exact id; a file another '
        'manifest uses stays referenced', () async {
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
      final id = await s.exactIdOf(_embedder);
      // The embedder's uninstall keeps the file the LLM reads.
      await kept.deleteModel(_embedder.files[1].filename);
      await s.recordRemoved(id, _embedder);
      final all = (await manifests(s)).values.toList();
      expect(all.single.role, 'inference');
      expect(await s.check(), isEmpty);
    });

    test('a record deleted by name: every manifest loses it first', () async {
      await hookedInstall(_gemma);
      actives = [_gemma];
      await s.recordActivated(_gemma);
      await kept.deleteModel(_gemma.files[1].filename);
      final g = (await manifests(s)).values.single;
      expect(g.files.map((f) => f.path), [_gemma.files.first.filename]);
      expect(g.state, InstallationState.installed);
      await kept.deleteModel(_gemma.files.first.filename);
      expect(await manifests(s), isEmpty);
    });

    test('item 4: a manifest write that fails stops the record deletion, '
        'which can be retried', () async {
      await hookedInstall(_gemma);
      final failing = FailingInstallStateStore(state);
      final s2 = storage(failing);
      await s2.startUp();
      final kept2 = BookkeptModelRepository(records, s2);
      failing.failAtWrite = failing.writes + 1;
      await expectLater(
        kept2.deleteModel(_gemma.files.first.filename),
        throwsA(isA<InstallStateWriteException>()),
      );
      expect(await records.loadModel(_gemma.files.first.filename), isNotNull);
      await kept2.deleteModel(_gemma.files.first.filename);
      expect(await records.loadModel(_gemma.files.first.filename), isNull);
      expect(await s2.check(), isEmpty);
    });

    test('item 16: a damaged directory manifest takes its member back; one '
        'directory never has two owners', () async {
      for (final name in ['a', 'b', 'c']) {
        await kept.saveModel(
          _record('d/$name', NetworkSource('https://h/d/$name')),
        );
      }
      expect((await manifests(s)).values.single.files, hasLength(3));
      await kept.deleteModel('d/b');
      final damaged = (await manifests(s)).values.single;
      expect(damaged.state, InstallationState.damaged);
      expect(damaged.files, hasLength(2));
      await kept.saveModel(_record('d/b', NetworkSource('https://h/d/b')));
      final all = (await manifests(s)).values.toList();
      expect(all, hasLength(1));
      expect(all.single.ownsDirectory, 'd');
      expect(all.single.files, hasLength(3));
      expect(all.single.state, InstallationState.legacy);
      expect(await s.check(), isEmpty);
    });

    test('item 29: a member back under a damaged EXACT directory manifest: '
        'the active model\'s manifest takes it back; another one\'s is '
        'adopted alone. The directory keeps one owner', () async {
      final phi = InferenceModelSpec(
        name: 'phi',
        modelSource: NetworkSource('https://h/phi/genai_config.json'),
        modelType: ModelType.general,
        fileType: ModelFileType.onnx,
        directoryFiles: [
          for (final leaf in ['genai_config.json', 'model.onnx', 'tok.json'])
            DirectoryBundleFile.member(
              modelId: 'phi',
              bareName: leaf,
              primaryName: 'genai_config.json',
              source: NetworkSource('https://h/phi/$leaf'),
            ),
        ],
      );
      await hookedInstall(phi);
      actives = [phi];
      await s.recordActivated(phi);
      final exact = (await manifests(s)).values.single;
      expect(exact.adopted, isFalse);
      expect(exact.ownsDirectory, 'phi');
      final member = _record(
        'phi/model.onnx',
        NetworkSource('https://h/phi/model.onnx'),
      );

      // Active: the exact manifest takes the member back.
      await kept.deleteModel(member.id);
      expect(
        (await manifests(s))[exact.installationId]!.state,
        InstallationState.damaged,
      );
      await kept.saveModel(member);
      var all = (await manifests(s)).values.toList();
      expect(all, hasLength(1));
      expect(all.single.installationId, exact.installationId);
      expect(all.single.state, InstallationState.installed);
      expect(all.single.files, hasLength(3));
      expect(await s.check(), isEmpty);

      // Not active: adopted alone, never a second owner of the directory.
      actives = [];
      await kept.deleteModel(member.id);
      await kept.saveModel(member);
      all = (await manifests(s)).values.toList();
      expect(all, hasLength(2));
      expect(all.where((m) => m.ownsDirectory == 'phi'), hasLength(1));
      final adopted = all.singleWhere((m) => m.adopted);
      expect(adopted.files.single.path, member.id);
      expect(await s.check(), isEmpty);

      // The same at a start: reconciliation adopts it alone too.
      await records.deleteModel(member.id);
      await s.manifests.delete(adopted.installationId);
      await records.saveModel(member);
      final s2 = storage();
      await s2.startUp();
      expect(
        (await manifests(s2)).values.where((m) => m.ownsDirectory == 'phi'),
        hasLength(1),
      );
      expect(await s2.check(), isEmpty);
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

    test('strict mode: a verify before any start fails', () async {
      await expectLater(
        storage(InMemoryInstallStateStore()).verify('x'),
        throwsStateError,
      );
    });

    test('the hooks wait for a start in flight, and skip before any', () async {
      final store = _GatedStore();
      final fresh = storage(store);
      await fresh.recordSaved(
        _record('x.task', NetworkSource('https://h/x.task')),
      );
      expect(fresh.started, isFalse);
      // The start has read the records and waits at its marker write; a
      // record written now reaches only the hook, which must wait for the
      // start, not drop.
      final starting = fresh.startUp();
      await store.atMarker.future;
      final y = _record('y.task', NetworkSource('https://h/y.task'));
      await records.saveModel(y);
      final hook = fresh.recordSaved(y);
      store.release.complete();
      await Future.wait([starting, hook]);
      expect(await fresh.check(), isEmpty);
    });
  });

  test('a start made inside a fake-async zone that is then left still lets '
      'the hooks of another caller run (a widget test that ends)', () async {
    final s = storage();
    fakeAsync((async) {
      unawaited(s.startUp());
      async.flushMicrotasks();
    });
    // A second start answers the first one's findings, from any zone.
    await s.startUp().timeout(const Duration(seconds: 2));
    await s
        .recordSaved(_record('x.task', NetworkSource('https://h/x.task')))
        .timeout(const Duration(seconds: 2));
    await records.saveModel(
      _record('x.task', NetworkSource('https://h/x.task')),
    );
    expect(await s.check().timeout(const Duration(seconds: 2)), isEmpty);
  });

  group('outside strict mode', () {
    setUp(() => InstallStorageTestMode.strict = false);

    test('item 7: what removes or brings back something is said in every '
        'build, with its id; a failed step with its stack trace; an adoption '
        'is not said', () async {
      final said = <String>[];
      final print = debugPrint;
      debugPrint = (message, {wrapWidth}) => said.add(message ?? '');
      addTearDown(() => debugPrint = print);
      List<String> notices() => [
        for (final m in said)
          if (m.startsWith('flutter_edge_ai: ')) m,
      ];

      await install28(_embedder);
      await storage().startUp();
      final adopted = (await manifests(storage())).keys.toSet();
      expect(notices(), isEmpty);

      actives = [_embedder];
      await storage().startUp();
      expect(notices(), [
        for (final id in adopted)
          'flutter_edge_ai: install storage: legacySuperseded $id',
      ]);

      // A record image that follows a same-source rewrite is not said.
      said.clear();
      await records.saveModel(
        _record(
          _embedder.files.first.filename,
          _embedder.modelSource,
          type: repo.ModelType.embedding,
          at: DateTime.utc(2027),
        ),
      );
      expect((await storage().startUp()).map((f) => f.kind), [
        ReconcileFindingKind.recordDrift,
      ]);
      expect(notices(), isEmpty);

      said.clear();
      final failing = FailingInstallStateStore(state);
      final s = storage(failing);
      await s.startUp();
      failing.failAtWrite = failing.writes + 1;
      await s.recordSaved(_record('x.task', NetworkSource('https://h/x.task')));
      final failed = notices().single;
      expect(failed, startsWith('flutter_edge_ai: install bookkeeping '));
      expect(failed, contains('recordSaved'));
      expect(failed, contains('#0 '));
    });

    test('a hook whose write fails does not fail the caller; the next start '
        'reconciles', () async {
      final failing = FailingInstallStateStore(state);
      final s = storage(failing);
      await s.startUp();
      failing.failAtWrite = failing.writes + 1;
      await s.recordSaved(_record('x.task', NetworkSource('https://h/x.task')));
      await records.saveModel(
        _record('x.task', NetworkSource('https://h/x.task')),
      );
      InstallStorageTestMode.strict = true;
      await storage().startUp();
      expect(await storage().check(), isEmpty);
    });

    test('a startup that fails: degraded for the session, started once, the '
        'hooks skip it, and initialize is not failed', () async {
      final broken = _BrokenStore();
      final s = storage(broken);
      expect(await s.startUp(), isEmpty);
      expect((s.degraded, s.started, s.startAttempted), (true, false, true));
      expect(await s.startUp(), isEmpty);
      expect(broken.opens, 1);
      await s.recordSaved(_record('x.task', NetworkSource('https://h/x.task')));
      await s.recordDeleting('x.task');
    });
  });

  group('kill points in every hook (item 21)', () {
    // Each scenario runs over records and a storage that already started.
    // Uninterrupted, then restarted, it gives the reference snapshot. With
    // the n-th store write failing, then retried (as an app retries an
    // install or uninstall) and restarted, it must give the same.
    final scenarios =
        <
          String,
          Future<void> Function(BookkeptModelRepository, InstallStorage)
        >{
          'install with LoRA, then activation': (kept, s) async {
            for (final r in _recordsOf(_gemma)) {
              await kept.saveModel(r);
            }
            await s.recordActivated(_gemma);
          },
          'activation over legacy manifests': (kept, s) async {
            await s.recordActivated(_embedder);
          },
          'a directory member added': (kept, s) async {
            await kept.saveModel(
              _record('d/c', NetworkSource('https://h/d/c')),
            );
          },
          'uninstall keeping a shared file': (kept, s) async {
            final id = await s.exactIdOf(_embedder);
            if (await records.isInstalled(_embedder.files[1].filename)) {
              await kept.deleteModel(_embedder.files[1].filename);
            }
            await s.recordRemoved(id, _embedder);
          },
        };

    Future<(Map<String, repo.ModelInfo>, Map<String, String>)> prepare() async {
      // State before each scenario: an embedder adopted as legacy, its file
      // shared with an active LLM, a directory of two members.
      records = InMemoryModelRepository();
      state = InMemoryInstallStateStore();
      for (final spec in [_embedder]) {
        await install28(spec);
      }
      for (final name in ['a', 'b']) {
        await records.saveModel(
          _record('d/$name', NetworkSource('https://h/d/$name')),
        );
      }
      for (final r in _recordsOf(_gemma)) {
        bytes.files['legacy:${r.id}'] = r.sizeBytes;
      }
      final shared = InferenceModelSpec(
        name: 'shared',
        modelSource: _embedder.modelSource,
        modelType: ModelType.general,
      );
      actives = [shared];
      await storage().startUp();
      return (
        {for (final r in await records.listInstalled()) r.id: r},
        Map.of(state.snapshot),
      );
    }

    for (final MapEntry(key: name, value: scenario) in scenarios.entries) {
      test(name, () async {
        final (recordsBefore, before) = await prepare();
        final activesBefore = List.of(actives);
        Future<void> reset() async {
          records = InMemoryModelRepository();
          for (final r in recordsBefore.values) {
            await records.saveModel(r);
          }
          state = InMemoryInstallStateStore(before);
          actives = List.of(activesBefore);
        }

        await reset();
        final counting = FailingInstallStateStore(state);
        final s0 = storage(counting);
        await s0.startUp();
        final startWrites = counting.writes;
        await scenario(BookkeptModelRepository(records, s0), s0);
        final total = counting.writes - startWrites;
        if (name.startsWith('activation')) actives = [...actives, _embedder];
        await storage().startUp();
        final reference = Map.of(state.snapshot);
        expect(total, greaterThan(0), reason: 'the scenario writes');

        for (var n = 1; n <= total; n++) {
          await reset();
          InstallStorageTestMode.strict = false;
          final failing = FailingInstallStateStore(state);
          final s = storage(failing);
          await s.startUp();
          failing.failAtWrite = failing.writes + n;
          try {
            await scenario(BookkeptModelRepository(records, s), s);
          } on InstallStateWriteException {
            // A record deletion stopped by its manifest write.
          }
          failing.failAtWrite = null;
          await scenario(BookkeptModelRepository(records, s), s);
          InstallStorageTestMode.strict = true;
          if (name.startsWith('activation')) {
            actives = [...activesBefore, _embedder];
          }
          await storage().startUp();
          expect(state.snapshot, reference, reason: 'write $n failed');
        }
      });
    }
  });

  test('the fea_v2_ namespace with 10 installs (design C8; measured)', () async {
    final store = InMemoryInstallStateStore();
    final s = storage(store);
    await s.startUp();
    final kept = BookkeptModelRepository(records, s);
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
      for (final r in _recordsOf(spec)) {
        await kept.saveModel(r);
      }
      actives = [spec];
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

/// A store whose open fails.
final class _BrokenStore implements InstallStateStore {
  int opens = 0;

  @override
  Future<void> open() async {
    opens++;
    throw StateError('unreadable');
  }

  @override
  Future<String?> read(String key) async => null;
  @override
  Future<Map<String, String>> readPrefix(String prefix) async => {};
  @override
  Future<void> put(String key, String value) async {}
  @override
  Future<void> remove(String key) async {}
  @override
  Future<void> barrier() async {}
}

/// An in-memory store whose marker write waits for [release].
final class _GatedStore implements InstallStateStore {
  final inner = InMemoryInstallStateStore();
  final atMarker = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> open() => inner.open();
  @override
  Future<String?> read(String key) => inner.read(key);
  @override
  Future<Map<String, String>> readPrefix(String prefix) =>
      inner.readPrefix(prefix);
  @override
  Future<void> put(String key, String value) async {
    if (key == 'store') {
      atMarker.complete();
      await release.future;
    }
    await inner.put(key, value);
  }

  @override
  Future<void> remove(String key) => inner.remove(key);
  @override
  Future<void> barrier() async {}
}
